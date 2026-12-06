"""Versioned local transport for the macOS app. The human CLI stays independent."""

import contextlib
import fcntl
import hashlib
import json
import os
import resource
import shutil
import stat
import sys
import tempfile
from dataclasses import asdict, replace
from fractions import Fraction
from pathlib import Path
from time import monotonic

from .media import RepairError, probe, require_tools, validate_video_streams
from .planner import DefaultOutput, SampleRequest, build_plan
from .timeline import _first_frame_pts, audio_span, require_aligned_audio_starts

VERSION = 1
MAX_EVENT = 256 * 1024
MAX_CHAPTERS = 512
OUTPUT = sys.stdout


def time(value):
    return {"numerator": value.numerator, "denominator": value.denominator}


def read_time(record):
    return Fraction(record["numerator"], record["denominator"])


def identity(path):
    status = path.stat()
    if not stat.S_ISREG(status.st_mode):
        raise RepairError("Expected a regular local file")
    return {"device": status.st_dev, "inode": status.st_ino,
            "size": status.st_size, "modified": status.st_mtime_ns}


def file_digest(path):
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest() if hasattr(hashlib, "file_digest") else _digest(file)


def _digest(file):
    digest = hashlib.sha256()
    for block in iter(lambda: file.read(1024 * 1024), b""):
        digest.update(block)
    return digest.hexdigest()


def sync_directory(path):
    with contextlib.ExitStack() as stack:
        descriptor = os.open(path, os.O_RDONLY)
        stack.callback(os.close, descriptor)
        os.fsync(descriptor)


def atomic_json(path, record):
    temporary = path.with_suffix(".tmp")
    with temporary.open("w") as file:
        json.dump(record, file, allow_nan=False)
        file.flush()
        os.fsync(file.fileno())
    temporary.replace(path)
    sync_directory(path.parent)


class Events:
    def __init__(self, request_id):
        self.request_id = request_id

    def __call__(self, event, **fields):
        line = json.dumps(dict(version=VERSION, requestID=self.request_id, event=event, **fields),
                          allow_nan=False, ensure_ascii=True)
        if len(line) >= MAX_EVENT:
            raise RepairError("Worker response exceeds its size limit")
        print(line, file=OUTPUT, flush=True)


def stereo(media):
    return [stream for stream in media.streams
            if stream.kind == "audio" and stream.channels == 2 and stream.sample_rate]


def selected(media, index):
    stream = next((track for track in stereo(media) if track.index == index), None)
    if stream is None:
        raise RepairError("The selected stereo track is unavailable")
    return stream


def inspect(request, emit):
    source = Path(request["source"])
    inspected_identity = identity(source)
    media = probe(source)
    tracks = stereo(media)
    video = any(stream.kind == "video" and "attached_pic" not in stream.dispositions
                for stream in media.streams)
    video_issue = None
    if video:
        try:
            validate_video_streams(media)
            require_aligned_audio_starts(media)
        except RepairError as error:
            video_issue = str(error)
    results = []
    for track in tracks[:64]:
        try:
            origin = _first_frame_pts(media, track)
        except RepairError:
            continue
        duration = track.duration
        if duration is None and media.duration is not None:
            duration = max(Fraction(0), media.start + media.duration - origin)
        chapters = []
        for chapter in media.chapters[:MAX_CHAPTERS]:
            try:
                start = Fraction(chapter["start"]) * Fraction(chapter["time_base"]) - origin
            except (KeyError, ValueError, TypeError, ZeroDivisionError):
                continue
            if start >= 0 and (duration is None or start < duration):
                title = chapter.get("tags", {}).get("title", "")
                chapters.append(dict(start=time(start), title=str(title)[:96]))
        results.append(dict(index=track.index, codec=track.codec, rate=track.sample_rate,
                            title=track.tags.get("title", track.tags.get("language", ""))[:120],
                            default="default" in track.dispositions, origin=time(origin),
                            duration=time(duration) if duration is not None else None, chapters=chapters))
    # Keep inventory within the event limit even with many tracks and chapters.
    chapter_budget = MAX_CHAPTERS
    for track in results:
        track["chapters"] = track["chapters"][:chapter_budget]
        chapter_budget -= len(track["chapters"])
    if identity(media.path) != inspected_identity:
        raise RepairError("The recording changed during inspection")
    emit("result", inspection=dict(identity=inspected_identity, tracks=results,
                                   video=video, videoIssue=video_issue,
                                   hasAudio=any(stream.kind == "audio" for stream in media.streams)))


def source_for(request):
    path = Path(request["source"])
    if identity(path) != request["identity"]:
        raise RepairError("The original recording has changed. Import it again to use this version.")
    media = probe(path)
    track = selected(media, request["stream"])
    origin = _first_frame_pts(media, track)
    return media, track, origin


def absolute_sample(media, origin, passage):
    start = read_time(passage["start"])
    duration = read_time(passage["duration"])
    if start < 0 or not 0 < duration <= 120:
        raise RepairError("Invalid listening interval")
    return SampleRequest(origin - media.start + start, duration)


def app_plan(request, media, track, origin, *, sample=None, scratch=None):
    recipe = request["recipe"]
    if any(recipe[key] and recipe.get(key + "Strength") not in (None, 2) for key in ("balance", "autoEQ")):
        raise RepairError("Adjustable repair strength requires the Swift worker.")
    if (stem_balance := recipe.get("stemBalance")) is not None:
        if not isinstance(stem_balance, dict):
            raise RepairError("Invalid Stem Balance settings.")
        gains = stem_balance.get("gains", {"legacy": stem_balance.get("gainDB", 0)})
        if not isinstance(gains, dict):
            raise RepairError("Invalid Stem Balance settings.")
        if any(gains.values()):
            raise RepairError("Stem Balance requires the Swift worker.")
    if not any(recipe[key] for key in ("restore", "autoEQ", "balance")):
        raise RepairError("Choose a repair before rendering or exporting")
    reference = (absolute_sample(media, origin, request["reference"])
                 if recipe["balance"] and request.get("reference") else None)
    delivery = request.get("delivery", "flac")
    explicit = request.get("output")
    automatic = not explicit and (request.get("destination") or delivery == "wav")
    output = (scratch / "preview.wav") if scratch is not None else Path(explicit) if explicit else None
    is_video = any(stream.kind == "video" and "attached_pic" not in stream.dispositions
                   for stream in media.streams)
    plan = build_plan(
        media, output=output, audio_only=sample is not None or (is_video and delivery != "mkv"),
        sample=replace(sample, start=max(sample.start, Fraction(0))) if sample else None,
        audio_stream_index=track.index, restore=recipe["restore"],
        auto_eq=recipe["autoEQ"], balance=recipe["balance"],
        allow_attenuation=request.get("allowAttenuation") if output is not None and delivery != "wav" and sample is None else None,
        large_files=True,
    )
    if sample is None and delivery == "mkv" and not plan.video:
        raise RepairError("Preservation delivery requires a video source")
    if reference and not 3 <= reference.duration <= 120:
        raise RepairError("A centered reference must be 3–120 seconds")
    plan = replace(plan, sample=sample, balance_reference=reference,
                   scratch_bytes=plan.scratch_bytes + (122 * plan.sample_rate * 8 if reference else 0)
                   if plan.scratch_bytes is not None else None)
    # Derive automatic names from the shared planner, including numbered alternatives.
    if automatic and sample is None:
        folder = Path(request.get("destination") or media.path.parent).resolve(strict=True)
        if not folder.is_dir():
            raise RepairError("The output folder is unavailable")
        extension = "." + delivery
        default = DefaultOutput(folder / plan.default_output.stem.name, extension)
        plan = replace(plan, output=default.available(), default_output=default,
                       artwork=() if delivery == "wav" else plan.artwork)
    if sample is None and request.get("allowAttenuation") is not None and delivery != "wav":
        plan = replace(plan, allow_attenuation=request["allowAttenuation"])
    return plan


def loudness(path):
    import re
    import subprocess

    result = subprocess.run(
        ["ffmpeg", "-nostdin", "-v", "info", "-protocol_whitelist", "file,pipe",
         "-i", str(path), "-af", "ebur128=framelog=verbose", "-f", "null", "-"],
        capture_output=True, text=True, check=False,
    )
    integrated = re.findall(r"\bI:\s*(-?\d+(?:\.\d+)?)\s+LUFS", result.stderr)
    if not result.returncode and integrated and float(integrated[-1]) > -70:
        return float(integrated[-1])
    return None


def take(path, bounds, origin_relative, directory, side, measure, rate=None):
    from .execution import _decode_wav, _info, _scan

    info = _info(path)
    if rate is not None and rate != info.samplerate:
        converted = path.with_name(f"{side}-listening-grid.wav")
        _decode_wav(["ffmpeg", "-nostdin", "-v", "error", "-xerror", "-n",
                     "-protocol_whitelist", "file,pipe", "-i", str(path),
                     "-map", "0:a:0", "-ar", str(rate)], converted)
        path = converted
        info = _info(path)
    lo, hi = _scan(path, info.frames)
    level = loudness(path) if measure and info.frames >= info.samplerate * 0.4 else None
    final = directory / f"{side}.wav"
    path.replace(final)
    return dict(path=str(final), start=time(bounds[0] - origin_relative), rate=info.samplerate,
                frames=info.frames, peak=max(abs(lo), abs(hi)), loudness=level)


def results(plan, result):
    return dict(
        restore="applied" if plan.restore else "off", device=result.device,
        autoEQ=("applied" if result.eq_bands else "unchanged") if plan.auto_eq else "off",
        bands=[asdict(band) for band in result.eq_bands or ()],
        deessing=("unavailable" if plan.sample_rate < 24000 else
                  "applied" if result.deess_events else "unchanged") if plan.auto_eq else "off",
        deessEvents=result.deess_events,
        balance=("unavailable" if not result.balance_available else
                 "applied" if result.balance_peak_db else "unchanged") if plan.balance else "off",
        balancePeakDB=result.balance_peak_db, balanceReferenceUsed=result.balance_reference_used,
    )


def progress_callbacks(emit):
    def chunks(done, total):
        if done in (1, total) or done % max(1, total // 100) == 0:
            emit("progress", message="Restoring audio", fraction=done / total)

    return dict(progress=lambda message: emit("progress", message=message), chunk_progress=chunks)


def preview(request, emit):
    from .execution import execute

    media, track, origin = source_for(request)
    directory = Path(request["cache"])
    with tempfile.TemporaryDirectory(dir=directory, prefix="work-") as work:
        scratch = Path(work)
        sample = absolute_sample(media, origin, request["passage"])
        plan = app_plan(request, media, track, origin, sample=sample, scratch=scratch)
        callbacks = {
            "on_original": lambda path, bounds: emit(
                "original", take=take(path, bounds, origin - media.start, directory, "original", False,
                                      request.get("rate"))),
            "on_preview": lambda path, bounds: emit(
                "preview", take=take(path, bounds, origin - media.start, directory, "preview", True,
                                     request.get("rate"))),
        }
        result = execute(plan, **callbacks, **progress_callbacks(emit))
        if identity(media.path) != request["identity"]:
            raise RepairError("The original recording changed during the preview")
        emit("result", stages=results(plan, result),
             originalLoudness=loudness(directory / "original.wav"))


def prepare_listening(media, track, origin, passage, rate, scratch, side):
    from .execution import _trim, prepare_sample

    sample = absolute_sample(media, origin, passage)
    plan = build_plan(media, output=scratch / f"{side}-plan.wav", audio_only=True,
                      audio_stream_index=track.index, restore=False)
    plan = replace(plan, primary=replace(track, sample_rate=rate), sample=sample)
    # Keep AAC padding trim on the native stream grid when the listening grid differs.
    path, first, frames, bounds = prepare_sample(plan, scratch, filename=f"{side}-context.wav",
                                                native_track=track)
    final = scratch / f"{side}-take.wav"
    _trim(path, final, first, frames)
    return final, bounds


def listen(request, emit):
    directory = Path(request["cache"])
    finished = request.get("receipt")
    measure = request.get("measure", False)
    side = request.get("side")
    media, track, origin = None, None, None
    original_issue = None
    if side != "finished":
        try:
            media, track, origin = source_for(request)
        except (RepairError, OSError) as error:
            original_issue = str(error)
            if not finished:
                raise
    rate = request.get("rate") or (finished["rate"] if finished else track.sample_rate)
    original, candidate, finished_issue = None, None, None
    with tempfile.TemporaryDirectory(dir=directory, prefix="work-") as work:
        scratch = Path(work)
        if media is not None:
            try:
                path, bounds = prepare_listening(media, track, origin, request["passage"], rate, scratch, "original")
                original = take(path, bounds, origin - media.start, directory, "original", measure)
                if not finished:
                    emit("original", take=original)
            except RepairError as error:
                original_issue = str(error)
                if not finished:
                    raise
        if finished and side != "original":
            try:
                output = Path(finished["path"])
                if identity(output) != finished["identity"]:
                    raise RepairError("The finished file has changed")
                delivery = probe(output)
                stream = selected(delivery, finished["stream"])
                first = read_time(finished["origin"])
                path, bounds = prepare_listening(delivery, stream, first, request["passage"],
                                                 rate, scratch, "finished")
                candidate = take(path, bounds, first - delivery.start, directory, "finished", measure)
            except (RepairError, OSError) as error:
                finished_issue = str(error)
    if original is None and candidate is None:
        raise RepairError(original_issue or finished_issue or "No playable audio in this passage")
    alignment = bool(original and candidate and finished["aligned"] and
                     abs(read_time(original["start"]) - read_time(candidate["start"])) <=
                     read_time(finished["tolerance"]) and
                     abs(original["frames"] - candidate["frames"]) <=
                     max(1, round(read_time(finished["tolerance"]) * rate)))
    emit("result", original=original, candidate=candidate, aligned=alignment,
         originalIssue=original_issue, finishedIssue=finished_issue)


def export(request, emit):
    started = monotonic()
    from .execution import check_resources, execute, publish

    journal = Path(request["journal"])
    with (journal.parent / "lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        media, track, origin = source_for(request)
        plan = app_plan(request, media, track, origin)
        check_resources(plan)
        scratch = Path(tempfile.mkdtemp(prefix=".audio-repair-", dir=plan.output.parent))
        attempt = dict(job=request["job"], attempt=request["requestID"], scratch=str(scratch))
        try:
            atomic_json(journal, attempt)
            check = scratch / "publication-check"
            check.touch()
            try:
                os.link(check, scratch / "publication-check-link")
            except OSError as exc:
                raise RepairError("This destination does not support safe publication. Choose another folder.") from exc
            (scratch / "publication-check-link").unlink()
            check.unlink()
            emit("progress", message="Checking source timing")
            span = audio_span(media, track, trim_aac_tail=True)
            if span.start != origin:
                raise RepairError("Original audio timing changed during export")

            def publisher(staged, result):
                frames = result.frames
                if identity(media.path) != request["identity"]:
                    raise RepairError("The original recording changed during export")
                rendered = probe(staged)
                if plan.video:
                    position = sorted(stream.index for stream in media.streams).index(track.index)
                    stream = sorted(rendered.streams, key=lambda item: item.index)[position]
                else:
                    stream = stereo(rendered)[0]
                output_origin = _first_frame_pts(rendered, stream)
                tolerance = ((stream.time_base or Fraction(0)) +
                             (track.time_base or Fraction(0)) + Fraction(1, plan.sample_rate))
                aligned = abs(Fraction(frames, plan.sample_rate) - Fraction(span.frames, span.rate)) <= tolerance
                emit("progress", message="Verifying publication")
                staged_identity, digest = identity(staged), file_digest(staged)
                receipt = dict(identity=staged_identity, sha256=digest, stream=stream.index,
                               sourceStream=track.index, sourceIdentity=request["identity"],
                               sourceOrigin=time(origin), origin=time(output_origin), frames=frames,
                               rate=plan.sample_rate, gain=result.gain, aligned=aligned,
                               tolerance=time(tolerance), stages=results(plan, result))

                def before(candidate):
                    receipt["path"] = str(candidate)
                    peak_rss = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
                    # Darwin reports bytes. Linux reports KiB.
                    peak_bytes = peak_rss if sys.platform == "darwin" else peak_rss * 1024
                    receipt["runStats"] = dict(elapsedSeconds=monotonic() - started,
                                               peakWorkerRSSBytes=peak_bytes if peak_bytes > 0 else None)
                    atomic_json(journal, dict(attempt, method="link", staged=str(staged), receipt=receipt))

                output = publish(staged, plan.output, default_output=plan.default_output, before_attempt=before)
                sync_directory(output.parent)
                atomic_json(journal, dict(attempt, method="link", staged=str(staged), receipt=receipt, committed=True))
                return output

            execute(plan, workspace=scratch, source_span=span, publisher=publisher,
                    **progress_callbacks(emit))
            saved = json.loads(journal.read_text())
            emit("result", receipt=saved["receipt"])
        finally:
            shutil.rmtree(scratch, ignore_errors=True)


def recover(request, emit):
    journal = Path(request["journal"])
    with (journal.parent / "lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if not journal.exists():
            emit("result")
            return
        record = json.loads(journal.read_text())
        if record["job"] != request["job"] or record["attempt"] != request["attempt"]:
            raise RepairError("Publication journal belongs to another attempt")
        receipt = record.get("receipt")
        if receipt:
            output = Path(receipt["path"])
            staged = Path(record["staged"])
            if os.path.lexists(output):
                if (identity(output) != receipt["identity"] or
                        (staged.exists() and not output.samefile(staged)) or
                        (not record.get("committed") and file_digest(output) != receipt["sha256"])):
                    raise RepairError("Publication was interrupted and the destination could not be verified")
            elif record.get("committed"):
                raise RepairError("The previously published file is missing")
            else:
                receipt = None
        scratch = Path(record["scratch"])
        if scratch.name.startswith(".audio-repair-"):
            shutil.rmtree(scratch, ignore_errors=True)
        emit("result", receipt=receipt)


def main():
    emit = Events("")
    try:
        with Path(sys.argv[1]).open("rb") as file:
            request = json.loads(file.read(MAX_EVENT))
        emit = Events(request["requestID"])
        if request["version"] != VERSION:
            raise RepairError("Unsupported worker protocol")
        operation = request["operation"]
        if operation != "recover":
            require_tools()
        with contextlib.redirect_stdout(sys.stderr):
            {"inspect": inspect, "listen": listen, "preview": preview,
             "export": export, "recover": recover}[operation](request, emit)
        return 0
    except (RepairError, OSError, RuntimeError, ValueError, KeyError, TypeError, ImportError) as error:
        emit("error", message=str(error).splitlines()[0][:2000] if str(error) else type(error).__name__)
        return 1


if __name__ == "__main__":
    sys.exit(main())
