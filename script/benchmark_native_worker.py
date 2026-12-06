"""Compare Release Swift and Python workers on matched, generated stereo PCM MOVs."""

import argparse
import ctypes
import hashlib
import json
import os
import platform
import re
import statistics
import subprocess
import sys
import tempfile
import time
import uuid
from collections import defaultdict
from pathlib import Path


def capture(*args):
    result = subprocess.run(args, text=True, capture_output=True, check=False)
    return result.stdout if result.returncode == 0 else ""


def identity(path):
    info = path.stat()
    return dict(device=info.st_dev, inode=info.st_ino, size=info.st_size, modified=info.st_mtime_ns)


def conditions():
    gpu = capture("ioreg", "-r", "-c", "IOAccelerator", "-d", "1", "-w", "0")
    loads = re.findall(r'"Device Utilization %"\s*=\s*(\d+)', gpu)
    return dict(loadAverage=os.getloadavg(), gpuPercent=[int(value) for value in loads],
                swap=capture("sysctl", "-n", "vm.swapusage").strip())


class RUsageInfo(ctypes.Structure):
    _fields_ = [("uuid", ctypes.c_uint8 * 16)] + [
        (name, ctypes.c_uint64)
        for name in ("user_time", "system_time", "pkg_idle_wkups", "interrupt_wkups", "pageins",
                     "wired_size", "resident_size", "phys_footprint", "proc_start_abstime", "proc_exit_abstime")
    ]


def process_memory(pid):
    tree = defaultdict(list)
    memory = {}
    for row in capture("ps", "-axo", "pid=,ppid=,rss=").splitlines():
        process, parent, rss = map(int, row.split())
        tree[parent].append(process)
        memory[process] = rss * 1024
    if pid not in memory:
        return None, None, None
    pending = [pid]
    total = 0
    footprint = 0
    complete = True
    while pending:
        process = pending.pop()
        total += memory[process]
        snapshot = RUsageInfo()
        if PROC_RUSAGE(process, 0, ctypes.byref(snapshot)) != 0:
            complete = False
        else:
            footprint += snapshot.phys_footprint
        pending.extend(tree[process])
    return memory[pid], total, footprint if complete else None


def run(command, source, folder, restore, auto_eq, balance):
    folder.mkdir()
    job = str(uuid.uuid4())
    request = dict(version=1, requestID=job, job=job, operation="export", source=str(source),
                   identity=identity(source), stream=1, destination=str(folder), delivery="flac",
                   recipe=dict(restore=restore, autoEQ=auto_eq, balance=balance),
                   journal=str(folder / "publication.json"))
    request_path = folder / "request.json"
    request_path.write_text(json.dumps(request))
    peaks = defaultdict(int)
    rss = footprint = None
    gpu_samples = []
    phase_peaks = defaultdict(int)
    phase_footprint = defaultdict(int)
    phase, offset = "Starting worker", 0
    before = conditions()
    started = time.monotonic()
    next_load_sample = started + 1.5
    with (folder / "events").open("w") as events, (folder / "errors").open("w") as errors:
        with subprocess.Popen(command + [str(request_path)], stdout=events, stderr=errors) as child:
            while child.poll() is None:
                paths = []
                for scratch in folder.glob(".audio-repair-*"):
                    paths.extend(scratch.glob("*"))
                total = 0
                for path in paths:
                    try:
                        size = path.stat().st_size
                    except FileNotFoundError:
                        continue
                    total += size
                    peaks[path.name] = max(peaks[path.name], size)
                peaks["total"] = max(peaks["total"], total)
                with (folder / "events").open("rb") as current:
                    current.seek(offset)
                    data = current.read(65_536)
                last = data.rfind(b"\n")
                if last >= 0:
                    offset += last + 1
                    for line in data[:last].splitlines():
                        event = json.loads(line)
                        if event["event"] == "progress":
                            phase = event.get("message", phase)
                worker_rss, resident, physical = process_memory(child.pid)
                if worker_rss is not None:
                    phase_peaks[phase] = max(phase_peaks[phase], worker_rss)
                if resident is not None:
                    rss = max(rss or 0, resident)
                if physical is not None:
                    footprint = max(footprint or 0, physical)
                    phase_footprint[phase] = max(phase_footprint[phase], physical)
                now = time.monotonic()
                if now >= next_load_sample:
                    gpu_samples.extend(conditions()["gpuPercent"])
                    next_load_sample = now + 1.5
                try:
                    child.wait(timeout=0.25)
                except subprocess.TimeoutExpired:
                    pass
    elapsed = time.monotonic() - started
    logs = [json.loads(line) for line in (folder / "events").read_text().splitlines()]
    if child.returncode or not logs or logs[-1].get("event") != "result":
        raise RuntimeError(f"{command} failed: {logs[-1:]}, {(folder / 'errors').read_text()[-4000:]}")
    receipt = logs[-1]["receipt"]
    path = Path(receipt["path"])
    checksum = hashlib.sha256()
    with path.open("rb") as file:
        for contents in iter(lambda: file.read(1_048_576), b""):
            checksum.update(contents)
    if checksum.hexdigest() != receipt["sha256"]:
        raise RuntimeError("Receipt digest did not match output")
    after = conditions()
    gpu = before["gpuPercent"] + gpu_samples + after["gpuPercent"]
    value = dict(processWallSeconds=elapsed, worker=receipt["runStats"], frames=receipt["frames"],
                 rate=receipt["rate"], stages=receipt["stages"], sha256=receipt["sha256"],
                 sampledScratchPeakBytes=peaks["total"], sampledProcessTreeRSSBytes=rss,
                 sampledProcessTreeFootprintBytes=footprint, sampledWorkerRSSByPhase=dict(phase_peaks),
                 sampledProcessTreeFootprintByPhase=dict(phase_footprint), outputBytes=path.stat().st_size,
                 gpuSamples=len(gpu), gpuMaxPercent=max(gpu) if gpu else None,
                 gpuMedianPercent=statistics.median(gpu) if gpu else None, before=before, after=after)
    return value, path


def compare_outputs(first, second, rate, seconds):
    import numpy as np
    import soundfile as sf

    details = []
    with sf.SoundFile(first) as a, sf.SoundFile(second) as b:
        if (a.frames, a.samplerate, a.channels) != (rate * seconds, rate, 2) or (
            b.frames, b.samplerate, b.channels
        ) != (a.frames, a.samplerate, a.channels):
            raise RuntimeError("Output shape differs")
        for at in sorted({0, 7, seconds // 2, seconds - 1}):
            a.seek(at * rate)
            b.seek(at * rate)
            x = a.read(rate, dtype="float32")
            y = b.read(rate, dtype="float32")
            details.append(dict(at=at, peakAbsoluteDifference=float(np.max(np.abs(x - y)))))
    return details


def main():
    global PROC_RUSAGE
    PROC_RUSAGE = ctypes.CDLL("/usr/lib/libproc.dylib").proc_pid_rusage
    PROC_RUSAGE.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_void_p]
    PROC_RUSAGE.restype = ctypes.c_int
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("worker", type=Path)
    parser.add_argument("fixture", type=Path, help="An 18-second stereo WAV with a returning shift")
    parser.add_argument("report", type=Path)
    parser.add_argument("--seconds", type=int, default=90)
    parser.add_argument("--rate", type=int, default=48_000)
    parser.add_argument("--pairs", type=int, default=3)
    parser.add_argument("--auto-eq", action="store_true")
    parser.add_argument("--swift-first", action="store_true")
    parser.add_argument("--swift-only", action="store_true", help="measure a follow-up Swift iteration on the same fixture")
    args = parser.parse_args()
    if args.seconds < 8 or args.pairs < 1 or args.rate < 1:
        parser.error("require at least eight seconds, a positive rate, and one pair")
    args.report.parent.mkdir(parents=True, exist_ok=True)
    commands = dict(swift=[str(args.worker.resolve())], python=[sys.executable, "-m", "audio_repair.app_worker"])
    report = dict(workerSHA256=hashlib.sha256(args.worker.read_bytes()).hexdigest(),
                  machine=platform.platform(), hardware=capture("sysctl", "-n", "machdep.cpu.brand_string").strip(),
                  ramBytes=capture("sysctl", "-n", "hw.memsize").strip(), python=sys.version,
                  ffmpeg=capture("ffmpeg", "-version").splitlines()[:3], seconds=args.seconds, rate=args.rate,
                  recipe=dict(restore=False, autoEQ=args.auto_eq, balance=True), pairs=[],
                  sampling="Scratch, process-tree RSS and physical footprint sampled approximately every 0.25 seconds. GPU utilization sampled approximately every 1.5 seconds.")
    with tempfile.TemporaryDirectory(dir=args.report.parent) as working:
        folder = Path(working)
        source = folder / "show.mov"
        subprocess.run([
            "ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i", "color=s=32x32:r=1",
            "-stream_loop", "-1", "-i", str(args.fixture.resolve()), "-t", str(args.seconds),
            "-map", "0:v:0", "-map", "1:a:0", "-c:v", "mpeg4", "-c:a", "pcm_f32le",
            "-ar", str(args.rate), str(source),
        ], check=True)
        for pair in range(args.pairs):
            before = identity(source)
            order = ("python", "swift") if pair % 2 == int(args.swift_first) else ("swift", "python")
            if args.swift_only:
                order = ("swift",)
            measured, outputs = {}, {}
            for engine in order:
                run_name = folder / f"{engine}-{pair}"
                measured[engine], outputs[engine] = run(commands[engine], source, run_name, False, args.auto_eq, True)
                print(f"{engine} {pair + 1}/{args.pairs}: {measured[engine]['processWallSeconds']:.2f}s", flush=True)
            comparison = (compare_outputs(outputs["python"], outputs["swift"], args.rate, args.seconds)
                          if not args.swift_only else [])
            if identity(source) != before:
                raise RuntimeError("Source changed during measurement")
            report["pairs"].append(dict(order=order, measurements=measured, sampleComparisons=comparison))
            for output in outputs.values():
                output.unlink()
            for engine in order:
                report.setdefault("medianWallSeconds", {})[engine] = statistics.median(
                    item["measurements"][engine]["processWallSeconds"] for item in report["pairs"]
                )
            args.report.write_text(json.dumps(report, indent=2) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
