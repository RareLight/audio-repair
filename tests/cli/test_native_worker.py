"""Run with AUDIO_REPAIR_NATIVE_WORKER set to the built Swift executable."""

import json
import os
import signal
import subprocess
import sys
import tempfile
import time
import unittest
import uuid
from pathlib import Path
from unittest import mock

import numpy as np
import soundfile as sf

from audio_repair.app_worker import file_digest
from tests.cli.test_balance import DURATION, pa_mix
from tests.cli.test_equalization import colored_noise, treble_noise, voiced_bed


WORKER = os.environ.get("AUDIO_REPAIR_NATIVE_WORKER")
RATE = 48_000
NORMAL_TOLERANCE = 2e-6


def clock(seconds):
    return dict(numerator=round(seconds * 1_000_000), denominator=1_000_000)


def passage(start, length):
    return dict(start=clock(start), duration=clock(length))


def recipe(*, restore=False, auto_eq=False, balance=False, stem=None):
    result = dict(restore=restore, autoEQ=auto_eq, balance=balance)
    if stem is not None:
        result["stemBalance"] = dict(stem=stem, gainDB=-6)
    return result


@unittest.skipUnless(WORKER, "build the Swift worker and set AUDIO_REPAIR_NATIVE_WORKER")
class NativeWorkerTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)

    def request(self, operation, *, native=True, failure=None, **fields):
        request = dict(version=1, operation=operation, requestID=str(uuid.uuid4()), **fields)
        path = self.root / "request.json"
        path.write_text(json.dumps(request))
        env = dict(os.environ, HF_HUB_OFFLINE="1")
        if native:
            # Apollo inference and conventional repairs run without the Python adapter.
            env.update(AUDIO_REPAIR_APOLLO_PYTHON="/unavailable-apollo", PYTHONPATH="/unavailable-workspace")
            if not fields.get("recipe", {}).get("restore"):
                env["AUDIO_REPAIR_APOLLO_MODELS"] = "/unavailable-models"
            if not fields.get("recipe", {}).get("stemBalance"):
                env["AUDIO_REPAIR_DEMUCS"] = "/unavailable-demucs"
        run = subprocess.run(
            [WORKER, str(path)] if native else [sys.executable, "-m", "audio_repair.app_worker", str(path)],
            capture_output=True, text=True, env=env, check=False, timeout=240,
        )
        events = [json.loads(line) for line in run.stdout.splitlines()]
        self.assertTrue(events, run.stderr)
        self.assertTrue(all(e["requestID"].upper() == request["requestID"].upper() for e in events))
        if failure:
            self.assertNotEqual(run.returncode, 0)
            self.assertEqual(events[-1]["event"], "error", events)
            self.assertIn(failure, events[-1]["message"])
        else:
            self.assertEqual(events[-1]["event"], "result", (events[-1], run.stderr))
            self.assertEqual(run.returncode, 0)
        return events

    def stereo(self, source, native=True):
        inspection = self.request("inspect", native=native, source=str(source))[-1]["inspection"]
        return dict(source=str(source), identity=inspection["identity"], stream=inspection["tracks"][0]["index"])

    def render(self, selected, settings, *, native, label, reference=None, interval=None):
        folder = self.root / label
        folder.mkdir()
        args = dict(selected, recipe=settings, destination=str(folder), job=str(uuid.uuid4()),
                    journal=str(folder / "publication.json"), delivery="wav")
        if reference:
            args["reference"] = reference
        if interval:
            events = self.request("preview", native=native, **args, passage=interval, cache=str(folder))
            self.assertEqual([item["event"] for item in events if item["event"] in ("original", "preview")],
                             ["original", "preview"])
            return events[-1]["stages"], folder / "preview.wav"
        result = self.request("export", native=native, **args)[-1]["receipt"]
        return result["stages"], Path(result["path"])

    def equivalent(self, py, swift, tolerance=NORMAL_TOLERANCE):
        py_stage, py_path = py
        swift_stage, swift_path = swift
        for key in ("restore", "autoEQ", "deessing", "deessEvents", "balance", "balanceReferenceUsed"):
            self.assertEqual(swift_stage[key], py_stage[key], (key, py_stage, swift_stage))
        self.assertAlmostEqual(py_stage["balancePeakDB"], swift_stage["balancePeakDB"], delta=2e-5)
        self.assertEqual(len(py_stage["bands"]), len(swift_stage["bands"]))
        for old, new in zip(py_stage["bands"], swift_stage["bands"]):
            for key in ("frequency", "gain_db", "q"):
                self.assertAlmostEqual(old[key], new[key], delta=1e-7)
        a, rate = sf.read(py_path, dtype="float32")
        b, swift_rate = sf.read(swift_path, dtype="float32")
        self.assertEqual(rate, swift_rate)
        np.testing.assert_allclose(a, b, rtol=0, atol=tolerance)
        return b

    def test_media_tool_inherits_request_group(self):
        source = self.root / "source.wav"
        source.touch()
        marker = self.root / "probe-pid"
        fake = self.root / "ffprobe"
        fake.write_text('#!/bin/sh\nprintf "%s" "$$" > "$PROBE_MARKER"\nexec /bin/sleep 30\n')
        fake.chmod(0o700)
        path = self.root / "request.json"
        path.write_text(json.dumps(dict(version=1, operation="inspect", requestID=str(uuid.uuid4()),
                                        source=str(source))))
        env = dict(os.environ, AUDIO_REPAIR_MEDIA_TOOLS=str(self.root), PROBE_MARKER=str(marker))
        with subprocess.Popen([WORKER, str(path)], env=env, start_new_session=True,
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) as worker:
            try:
                deadline = time.monotonic() + 5
                while time.monotonic() < deadline:
                    if marker.is_file() and marker.stat().st_size > 0:
                        break
                    time.sleep(0.01)
                child = int(marker.read_text())
                self.assertEqual(os.getpgid(child), worker.pid)
                os.killpg(worker.pid, signal.SIGTERM)
                self.assertEqual(worker.wait(timeout=5), -signal.SIGTERM)
            finally:
                if worker.poll() is None:
                    os.killpg(worker.pid, signal.SIGKILL)

    def test_balance_anchors_and_lag(self):
        source = self.root / "returning.wav"
        movement = ((0, 4, 5, 11, 12, DURATION), (0, 0, 2.6, 2.6, 0, 0))
        raw = pa_mix(bias=1.2, movement=movement, lag=30).astype("float32")
        sf.write(source, raw, RATE, subtype="FLOAT")
        settings = recipe(balance=True)
        selected = self.stereo(source)
        py = self.render(selected, settings, native=False, label="balance-reference")
        swift = self.render(selected, settings, native=True, label="balance-swift")
        wet = self.equivalent(py, swift)
        np.testing.assert_array_equal(wet[:, 1], raw[:, 1])
        np.testing.assert_array_equal(wet[15 * RATE:], raw[15 * RATE:])
        self.assertEqual(swift[0]["balance"], "applied")

    def test_reference_trim_on_44100_and_96000_grids(self):
        for rate in (44_100, 96_000):
            with self.subTest(rate=rate):
                source = self.root / f"reference-{rate}.wav"
                audio = np.random.default_rng(63).normal(0, 0.06, size=9 * rate)
                sf.write(source, np.column_stack((audio, audio * 1.32)), rate, subtype="FLOAT")
                settings = recipe(balance=True)
                selected = self.stereo(source)
                ref = passage(0, 4)
                interval = passage(5.17, 2.23)
                py = self.render(selected, settings, native=False, label=f"reference-py-{rate}",
                                 reference=ref, interval=interval)
                swift = self.render(selected, settings, native=True, label=f"reference-swift-{rate}",
                                    reference=ref, interval=interval)
                self.equivalent(py, swift)
                self.assertTrue(swift[0]["balanceReferenceUsed"])
                wet, _ = sf.read(swift[1])
                self.assertAlmostEqual(20 * np.log10(np.linalg.norm(wet[:, 0]) / np.linalg.norm(wet[:, 1])),
                                       0, delta=0.02)

    def test_eq_and_deess_across_blocks(self):
        for index, audio in enumerate((
            colored_noise(12, (250, 9), (3200, 9)),
            voiced_bed(12) + treble_noise(12, [(1, 1.1), (3.95, 4.10), (6.8, 7.4)]),
        )):
            with self.subTest(index=index):
                source = self.root / f"eq-{index}.wav"
                sf.write(source, np.column_stack((audio, -audio)), RATE, subtype="FLOAT")
                settings = recipe(auto_eq=True)
                selected = self.stereo(source)
                py = self.render(selected, settings, native=False, label=f"eq-reference-{index}")
                swift = self.render(selected, settings, native=True, label=f"eq-swift-{index}")
                wet = self.equivalent(py, swift, tolerance=1e-5)
                np.testing.assert_array_equal(wet[:, 0], -wet[:, 1])
                if index == 0:
                    self.assertTrue(swift[0]["bands"])
                else:
                    self.assertEqual(swift[0]["deessEvents"], 3)

    def test_repair_strength_is_bounded_and_keeps_regular_parity(self):
        source = self.root / "strength.wav"
        audio = colored_noise(12, (250, 12), (3200, 12))
        sf.write(source, np.column_stack((audio * 1.85, audio)), RATE, subtype="FLOAT")
        selected = self.stereo(source)
        defaults = recipe(balance=True, auto_eq=True)
        interval = passage(4, 5)
        trims, cuts = [], []
        for step in range(5):
            settings = dict(defaults, balanceStrength=step, autoEQStrength=step)
            stages, path = self.render(selected, settings, native=True, label=f"strength-{step}",
                                       reference=passage(0, 4), interval=interval)
            trims.append(stages["balancePeakDB"])
            cuts.append(max(-band["gain_db"] for band in stages["bands"]))
            self.assertTrue(all(band["gain_db"] <= 1 for band in stages["bands"]))
            if step == 2:
                default_stages, default_path = self.render(selected, defaults, native=True, label="regular",
                                                           reference=passage(0, 4), interval=interval)
                self.assertEqual(stages, default_stages)
                np.testing.assert_array_equal(sf.read(path)[0], sf.read(default_path)[0])
        self.assertEqual(trims, sorted(trims))
        self.assertEqual(cuts, sorted(cuts))
        self.assertGreater(trims[-1], trims[0])
        self.assertGreater(cuts[-1], cuts[0])
        self.assertLessEqual(trims[-1], 5)
        self.assertLessEqual(cuts[-1], 5)

        sibilance = self.root / "sibilance.wav"
        dry = voiced_bed(12) + treble_noise(12, [(1, 1.1), (3.95, 4.10), (6.8, 7.4)])
        sf.write(sibilance, np.column_stack((dry, dry)), RATE, subtype="FLOAT")
        selected = self.stereo(sibilance)
        levels = []
        for step in (0, 2, 4):
            stages, path = self.render(selected, dict(recipe(auto_eq=True), autoEQStrength=step), native=True,
                                       label=f"sibilance-{step}")
            wet, rate = sf.read(path)
            self.assertEqual(rate, RATE)
            self.assertEqual(wet.shape, (len(dry), 2))
            self.assertGreater(stages["deessEvents"], 0)
            event = wet[RATE:round(1.1 * RATE), 0]
            levels.append(np.linalg.norm(np.diff(event)))
        self.assertGreater(levels[0], levels[1])
        self.assertGreater(levels[1], levels[2])

    def test_visualization_is_preview_only_and_reports_progress(self):
        from struct import unpack

        source = self.root / "visual.wav"
        audio = colored_noise(9, (250, 12), (3200, 12))
        sf.write(source, np.column_stack((audio, -audio)), RATE, subtype="FLOAT")
        selection = self.stereo(source)
        rendered = self.root / "rendered"
        rendered.mkdir()
        events = self.request("preview", **selection, recipe=recipe(auto_eq=True), passage=passage(2, 5),
                              cache=str(rendered))
        takes = {event["event"]: event["take"] for event in events if event["event"] in ("original", "preview")}
        self.assertEqual(takes["original"]["frames"], takes["preview"]["frames"])

        self.request("visualize", **selection, passage=passage(0, 9), cache=str(rendered), visualization="waveform",
                     failure="invalid response")

        for mode, height in [("waveform", 336), ("spectrogram", 464)]:
            images = {}
            for name in ("original", "preview"):
                cache = self.root / f"{mode}-{name}"
                cache.mkdir()
                events = self.request("visualize", visualizationTake=takes[name], cache=str(cache), visualization=mode)
                progress = [event["fraction"] for event in events if event["event"] == "progress"]
                self.assertGreater(len(progress), 1)
                self.assertEqual(progress, sorted(set(progress)))
                self.assertAlmostEqual(progress[-1], 0.9)
                image = (cache / "timeline.png").read_bytes()
                self.assertEqual(image[:8], b"\x89PNG\r\n\x1a\n")
                self.assertEqual(unpack(">II", image[16:24]), (12_288, height))
                images[name] = image
            self.assertNotEqual(images["original"], images["preview"])

    def test_movie_preview_publication_recovery_and_finished(self):
        source = self.root / "show.mov"
        audio = self.root / "show.wav"
        sound = colored_noise(9, (250, 9))
        sf.write(audio, np.column_stack((sound * 1.26, sound)), RATE, subtype="FLOAT")
        subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc2=s=32x32:r=4:d=9",
                        "-i", str(audio), "-c:v", "mpeg4", "-c:a", "pcm_s24le", str(source)], check=True)
        initial = file_digest(source)
        settings = recipe(auto_eq=True, balance=True)
        selected = self.stereo(source)
        interval = passage(5, 3)
        reference = passage(0, 4)
        py = self.render(selected, settings, native=False, label="movie-reference", reference=reference, interval=interval)
        swift = self.render(selected, settings, native=True, label="movie-swift", reference=reference, interval=interval)
        self.equivalent(py, swift)
        job = str(uuid.uuid4())
        journal = self.root / "publication.json"
        base = self.root / "show.eq.balance.mkv"
        base.write_bytes(b"existing")
        result = self.request("export", **selected, delivery="mkv", job=job, journal=str(journal),
                              recipe=settings, reference=reference)[-1]["receipt"]
        self.assertEqual(Path(result["path"]).name, "show.eq.balance-2.mkv")
        self.assertEqual(base.read_bytes(), b"existing")
        self.assertEqual(file_digest(source), initial)
        self.assertEqual(result["runStats"]["engine"], "swift-v2")
        self.assertEqual((result["rate"], result["frames"]), (RATE, 9 * RATE))
        record = json.loads(journal.read_text())
        record.pop("committed")
        journal.write_text(json.dumps(record))
        recovered = self.request("recover", job=job, attempt=record["attempt"], journal=str(journal))[-1]["receipt"]
        self.assertEqual(recovered, result)
        cache = self.root / "compare"
        cache.mkdir()
        for start in (0, 4, 8):
            listen = self.request("listen", **selected, receipt=result, passage=passage(start, 1),
                                  cache=str(cache), measure=True)[-1]
            self.assertTrue(listen["aligned"])
            self.assertEqual(listen["candidate"]["frames"], RATE)

        def prepare(receipt=result, **options):
            return self.request("listen", **selected, receipt=receipt, passage=passage(4, 1),
                                cache=str(cache), **options)[-1]

        unaligned = prepare(dict(result, aligned=False))
        self.assertFalse(unaligned["aligned"])
        self.assertIn("original", unaligned)
        self.assertIn("candidate", unaligned)
        self.assertNotIn("candidate", prepare(side="original"))
        self.assertNotIn("original", prepare(side="finished"))

        output = Path(result["path"])
        moved_output = output.with_name("moved-output.mkv")
        output.rename(moved_output)
        original_only = prepare()
        self.assertFalse(original_only["aligned"])
        self.assertIn("original", original_only)
        self.assertIn("finishedIssue", original_only)
        self.assertNotIn("candidate", original_only)
        self.assertTrue(prepare(dict(result, path=str(moved_output)))["aligned"])
        moved_output.rename(output)

        source.rename(source.with_name("moved-show.mov"))
        finished_only = prepare()
        self.assertFalse(finished_only["aligned"])
        self.assertIn("candidate", finished_only)
        self.assertIn("originalIssue", finished_only)
        self.assertNotIn("original", finished_only)

    def test_missing_apollo_only_blocks_restore(self):
        source = self.root / "listen.wav"
        sf.write(source, np.zeros((RATE, 2)), RATE, subtype="FLOAT")
        selected = self.stereo(source)
        cache = self.root / "takes"
        cache.mkdir()
        with mock.patch.dict(os.environ, {"AUDIO_REPAIR_APOLLO_MODELS": "/unavailable-models"}):
            listen = self.request("listen", **selected, passage=passage(0, 0.5), cache=str(cache))[-1]
            self.assertEqual(listen["original"]["frames"], RATE // 2)
            self.request("preview", **selected, recipe=recipe(restore=True), passage=passage(0, 0.5),
                         cache=str(cache), failure="Restore requires the Apollo Core ML model files")

    def test_stem_balance_reports_unavailable_runtime_without_blocking_listening(self):
        source = self.root / "listen.wav"
        sf.write(source, np.zeros((RATE, 2)), RATE, subtype="FLOAT")
        selected = self.stereo(source)
        for engine, expected in ((True, "requires the Demucs assets"), (False, "requires the Swift worker")):
            cache = self.root / f"takes-{engine}"
            cache.mkdir()
            with mock.patch.dict(os.environ, {"AUDIO_REPAIR_DEMUCS": "/unavailable-demucs"}):
                listened = self.request("listen", **selected, native=engine, passage=passage(0, 0.5), cache=str(cache))[-1]
                self.assertEqual(listened["original"]["frames"], RATE // 2)
                self.request("preview", **selected, native=engine, recipe=recipe(stem="vocals"),
                             passage=passage(0, 0.5), cache=str(cache), failure=expected)

    @unittest.skipUnless(os.environ.get("AUDIO_REPAIR_DEMUCS"), "configure the Demucs assets")
    def test_demucs_keeps_source_bandwidth_and_preview_grid(self):
        rate = 96_000
        count = rate * 2 + 317
        t = np.arange(count) / rate
        treble = np.sin(2 * np.pi * 29_000 * t)
        voiced = (0.12 * np.sin(2 * np.pi * 256 * t) + 0.04 * np.sin(2 * np.pi * 512 * t)) * np.sin(np.pi * t / t[-1]) ** 2
        dry = np.column_stack((voiced + 0.025 * treble, 0.8 * voiced - 0.020 * treble)).astype("float32")
        source = self.root / "wide.wav"
        sf.write(source, dry, rate, subtype="FLOAT")
        selected = self.stereo(source)
        settings = recipe(stem="vocals")
        stages, output = self.render(selected, settings, native=True, label="stem-export")
        after, output_rate = sf.read(output, dtype="float32")
        self.assertEqual((output_rate, after.shape), (rate, (count, 2)))
        self.assertEqual(stages["stemBalance"], dict(gains=dict(vocals=-6)))
        self.assertEqual(stages["processingOrder"], ["stemBalance"])
        delta = after - dry
        # Demucs need only make a measurable estimate on this synthetic tone mix.
        self.assertGreater(float(np.sqrt(np.mean(delta ** 2))), NORMAL_TOLERANCE)
        # The stem estimate was bandwidth-limited. The original 29 kHz component survives the remix.
        self.assertLess(float(np.max(np.abs(treble @ delta / (treble @ treble)))), 1e-5)
        preview = self.render(selected, settings, native=True, label="stem-preview", interval=passage(0, 3))
        self.equivalent((stages, output), preview)

        gains = dict(vocals=-6, drums=4, bass=-2, other=3)
        expected = after.copy()
        for stem, gain in list(gains.items())[1:]:
            single = dict(recipe(), stemBalance=dict(gains={stem: gain}))
            _, path = self.render(selected, single, native=True, label=f"stem-{stem}")
            expected += sf.read(path, dtype="float32")[0] - dry

        model = Path(os.environ["AUDIO_REPAIR_DEMUCS"]).resolve()
        instrumented = self.root / "instrumented-demucs"
        instrumented.mkdir()
        for name in ("weights", "mlx-swift_Cmlx.bundle"):
            (instrumented / name).symlink_to(model / name)
        executable = instrumented / "demucs-mlx-swift"
        executable.write_text('#!/bin/sh\nprintf "run\\n" >> "$DEMUCS_TEST_CALLS"\nexec "$DEMUCS_TEST_HELPER" "$@"\n')
        executable.chmod(0o700)
        invocations = self.root / "demucs-calls"
        with mock.patch.dict(os.environ, dict(AUDIO_REPAIR_DEMUCS=str(instrumented), DEMUCS_TEST_CALLS=str(invocations),
                                             DEMUCS_TEST_HELPER=str(model / executable.name))):
            full = dict(recipe(), stemBalance=dict(gains=gains))
            multi, path = self.render(selected, full, native=True, label="multiple-stems")
        self.assertEqual(invocations.read_text().splitlines(), ["run"])
        self.assertEqual(multi["stemBalance"], full["stemBalance"])
        samples, actual_rate = sf.read(path, dtype="float32")
        self.assertEqual((samples.shape, actual_rate), (dry.shape, rate))
        np.testing.assert_allclose(samples, expected, rtol=0, atol=NORMAL_TOLERANCE)

    @unittest.skipUnless(os.environ.get("AUDIO_REPAIR_DEMUCS") and os.environ.get("AUDIO_REPAIR_APOLLO_MODELS"),
                         "configure Demucs and Apollo assets")
    def test_all_repairs_follow_the_native_pipeline_order(self):
        frames = 44_100 * 8 + 323
        t = np.arange(frames) / 44_100
        audio = np.sin(2 * np.pi * 256 * t) * (0.09 + 0.03 * np.sin(2 * np.pi * 1.2 * t))
        source = self.root / "pipeline.wav"
        sf.write(source, np.column_stack((audio, audio * 0.86)), 44_100, subtype="FLOAT")
        settings = dict(recipe(restore=True, balance=True, auto_eq=True), stemBalance=dict(gains=dict(drums=-6, bass=3)))
        stage, output = self.render(self.stereo(source), settings,
                                    native=True, label="all-repairs")
        self.assertEqual(sf.info(output).frames, frames)
        self.assertEqual(stage["processingOrder"], ["restore", "stemBalance", "balance", "autoEQ"])
        self.assertEqual(stage["device"], "Core ML")

    @unittest.skipUnless(os.environ.get("AUDIO_REPAIR_APOLLO_MODELS"), "configure the Apollo Core ML model assets")
    def test_apollo_real_model_matches_reference_across_a_seam(self):
        source = self.root / "apollo.wav"
        rate = 44_100
        t = np.arange(rate * 8 + 323) / rate
        voiced = 0.10 * np.sin(t * (2 * np.pi * 330)) + 0.027 * np.sin(t * (2 * np.pi * 999))
        audio = voiced + np.random.default_rng(9).normal(0, 0.002, size=t.size)
        sf.write(source, np.column_stack((audio, audio * 0.9)), rate, subtype="FLOAT")
        settings = recipe(restore=True)
        selected = self.stereo(source)
        py = self.render(selected, settings, native=False, label="apollo-reference")
        swift = self.render(selected, settings, native=True, label="apollo-swift")
        self.assertEqual(swift[0]["device"], "Core ML")
        self.equivalent(py, swift, tolerance=2e-6)

    @unittest.skipUnless(os.environ.get("AUDIO_REPAIR_APOLLO_MODELS"), "configure the Apollo Core ML model assets")
    def test_apollo_short_preview_and_export_share_the_source_grid(self):
        rate = 44_100
        for count in (442, rate // 2 + 17, 6 * rate, 6 * rate + 1):
            with self.subTest(frames=count):
                source = self.root / f"short-{count}.wav"
                t = np.arange(count) / rate
                audio = np.column_stack((0.14 * np.sin(2 * np.pi * 440 * t), 0.09 * np.cos(2 * np.pi * 313 * t)))
                sf.write(source, audio, rate, subtype="FLOAT")
                selected = self.stereo(source)
                settings = recipe(restore=True)
                stages, exported = self.render(selected, settings, native=True, label=f"export-{count}")
                self.assertEqual(stages["device"], "Core ML")
                self.assertEqual(sf.info(exported).frames, count)
                if count == rate // 2 + 17:
                    reference = self.render(selected, settings, native=False, label="reference-short")
                    self.equivalent(reference, (stages, exported))
                    # Keep the whole short file in the preview, including its non-hop-aligned tail.
                    preview = self.render(selected, settings, native=True, label="preview-short", interval=passage(0, 1))
                    self.assertEqual(preview[0]["device"], "Core ML")
                    self.assertEqual(sf.info(preview[1]).frames, count)
                    self.equivalent((stages, exported), preview)

    def test_aac_tail_audio_and_stereo_inventory(self):
        source = self.root / "aac.mp4"
        audio = self.root / "input.wav"
        raw = np.random.default_rng(21).normal(0, 0.08, size=(5 * RATE + 567, 2))
        sf.write(audio, raw, RATE, subtype="FLOAT")
        subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-i", str(audio), "-c:a", "aac", str(source)], check=True)
        selected = self.stereo(source)
        settings = recipe(balance=True)
        py = self.render(selected, settings, native=False, label="aac-reference")
        swift = self.render(selected, settings, native=True, label="aac-swift")
        self.equivalent(py, swift)
        self.assertEqual(sf.info(swift[1]).frames, sf.info(py[1]).frames)

    def test_preserves_vfr_companions_and_chapters(self):
        audio = self.root / "stereo.wav"
        samples = np.random.default_rng(88).normal(0, 0.06, size=(RATE * 5, 2))
        sf.write(audio, samples, RATE, subtype="PCM_24")
        subtitles = self.root / "words.srt"
        subtitles.write_text("1\n00:00:01,200 --> 00:00:02,350\nfirst\n\n2\n00:00:04,000 --> 00:00:04,800\nlast\n")
        chapters = self.root / "chapters.txt"
        chapters.write_text(";FFMETADATA1\ntitle=Concert\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=0\nEND=4999\ntitle=Opening\n")
        attachment = self.root / "test.ttf"
        attachment.write_bytes(b"Fixture payload for a copied Matroska attachment")
        source = self.root / "streams.mkv"
        subprocess.run([
            "ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc2=s=32x32:r=12:d=5",
            "-i", str(audio), "-i", str(subtitles), "-f", "ffmetadata", "-i", str(chapters),
            "-map", "0:v:0", "-map", "1:a:0", "-map", "1:a:0", "-map", "2:s:0",
            "-map_metadata", "3", "-map_chapters", "3", "-vf", r"select=not(eq(mod(n\,4)\,1))", "-fps_mode", "vfr",
            "-c:v", "libx264", "-threads:v", "1", "-c:a", "pcm_s24le", "-c:s", "srt", "-attach", str(attachment),
            "-metadata:s:t:0", "mimetype=application/x-truetype-font", "-metadata:s:a:1", "language=eng",
            "-metadata:s:a:1", "title=Companion", str(source),
        ], check=True)
        selected = self.stereo(source)
        journal = self.root / "publication.json"
        wet = self.request("export", **selected, delivery="mkv", job=str(uuid.uuid4()), journal=str(journal),
                           recipe=recipe(balance=True))[-1]["receipt"]
        self.assertEqual(wet["frames"], RATE * 5)
        result = self.request("inspect", source=wet["path"])[-1]["inspection"]
        self.assertEqual(len(result["tracks"]), 2)
        self.assertEqual(result["tracks"][1]["title"], "Companion")
        self.assertEqual(result["tracks"][0]["chapters"][0]["title"], "Opening")

    def test_recovers_legacy_flac_and_refuses_overwrite(self):
        audio = self.root / "headroom.wav"
        t = np.arange(RATE * 3) / RATE
        samples = 1.2 * np.sin(2 * np.pi * 440 * t)
        sf.write(audio, np.column_stack((samples, samples)), RATE, subtype="FLOAT")
        selected = self.stereo(audio)
        journal = self.root / "publication.json"
        settings = dict(selected, recipe=recipe(balance=True), delivery="flac", job=str(uuid.uuid4()), journal=str(journal))
        self.request("export", **settings, allowAttenuation=False, failure="attenuation")
        self.request("export", **settings, output=str(audio), failure="extension")
        prior = self.request("export", native=False, **settings)[-1]["receipt"]
        record = json.loads(journal.read_text())
        resumed = self.request("recover", job=settings["job"], attempt=record["attempt"], journal=str(journal))[-1]["receipt"]
        self.assertEqual(prior["sha256"], resumed["sha256"])
        self.assertLess(resumed["gain"], 1)
        self.request("export", **settings, output=prior["path"], failure="already exists")
        stale = dict(selected)
        stale["identity"] = dict(stale["identity"], size=1)
        self.request("export", **dict(settings, **stale), failure="changed")
        self.request("export", **dict(settings, recipe=recipe()), failure="Choose a repair")
