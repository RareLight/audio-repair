"""Run with AUDIO_REPAIR_NATIVE_WORKER set to the built Swift executable."""

import hashlib
import json
import os
import signal
import subprocess
import tempfile
import time
import unittest
import uuid
from pathlib import Path
from unittest import mock

import numpy as np
import soundfile as sf

WORKER = os.environ.get("AUDIO_REPAIR_NATIVE_WORKER")
RATE = 48_000
NORMAL_TOLERANCE = 2e-6


DURATION = 18


def pa_mix(*, bias=0, movement=None, lag=0):
    rng = np.random.default_rng(182)
    count = RATE * DURATION
    frequencies = np.fft.rfftfreq(count, 1 / RATE)
    channels = rng.standard_normal((3, count))
    shape = (np.maximum(frequencies, 200) / 200) ** -0.5
    shared = 0.14 * np.fft.irfft(np.fft.rfft(channels[0]) * shape)
    level = bias
    if movement is not None:
        times, shifts = movement
        level = bias + np.interp(np.arange(count) / RATE, times, shifts)
    right = np.r_[np.zeros(lag), shared[:count - lag]]
    return np.column_stack((shared * 10 ** (level / 20), right)) + 0.003 * channels[1:].T


def colored_noise(seconds, *corrections, rate=RATE):
    noise = np.random.default_rng(821).normal(size=rate * seconds)
    frequencies = np.fft.rfftfreq(len(noise), 1 / rate).clip(min=35)
    pink = np.fft.rfft(noise) / np.sqrt(frequencies)
    response = sum(db * np.exp(-0.5 * (np.log2(frequencies / center) / 0.33) ** 2)
                   for center, db in corrections)
    audio = np.fft.irfft(pink * 10 ** (response / 20))
    return 0.07 * audio / audio.std()


def treble_noise(seconds, spans, band=(5100, 9200), rate=RATE):
    frames = seconds * rate
    noise = np.random.default_rng(91).normal(size=frames)
    frequencies = np.fft.rfftfreq(frames, 1 / rate)
    signal = np.fft.irfft(np.fft.rfft(noise) * ((frequencies >= band[0]) & (frequencies < band[1])))
    signal *= 0.09 / signal.std()
    output = np.zeros(frames)
    for start, end in spans:
        first, last = round(start * rate), round(end * rate)
        fade = min((last - first) // 2, 200)
        envelope = np.ones(last - first)
        envelope[:fade] = np.linspace(0, 1, fade)
        envelope[-fade:] = np.linspace(1, 0, fade)
        output[first:last] = signal[first:last] * envelope
    return output


def voiced_bed(seconds):
    time = np.arange(seconds * RATE) / RATE
    return (0.11 * np.sin(2 * np.pi * 210 * time) + 0.045 * np.sin(2 * np.pi * 630 * time)
            + 0.024 * np.sin(2 * np.pi * 1470 * time))


def file_digest(path):
    digest = hashlib.sha256()
    with path.open("rb") as contents:
        for block in iter(lambda: contents.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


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

    def request(self, operation, *, failure=None, **fields):
        request = dict(version=1, operation=operation, requestID=str(uuid.uuid4()), **fields)
        path = self.root / "request.json"
        path.write_text(json.dumps(request))
        env = os.environ.copy()
        if not fields.get("recipe", {}).get("restore"):
            env["AUDIO_REPAIR_APOLLO_MODELS"] = "/unavailable-models"
        if not fields.get("recipe", {}).get("stemBalance"):
            env["AUDIO_REPAIR_DEMUCS"] = "/unavailable-demucs"
        run = subprocess.run(
            [WORKER, str(path)], capture_output=True, text=True, env=env, check=False, timeout=240,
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

    def stereo(self, source):
        inspection = self.request("inspect", source=str(source))[-1]["inspection"]
        return dict(source=str(source), identity=inspection["identity"], stream=inspection["tracks"][0]["index"])

    def render(self, selected, settings, *, label, reference=None, interval=None, noise_profile=None):
        folder = self.root / label
        folder.mkdir()
        args = dict(selected, recipe=settings, destination=str(folder), job=str(uuid.uuid4()),
                    journal=str(folder / "publication.json"), delivery="wav")
        if reference:
            args["reference"] = reference
        if noise_profile:
            args["noiseProfile"] = noise_profile
        if interval:
            events = self.request("preview", **args, passage=interval, cache=str(folder))
            self.assertEqual([item["event"] for item in events if item["event"] in ("original", "preview")],
                             ["original", "preview"])
            return events[-1]["stages"], folder / "preview.wav"
        result = self.request("export", **args)[-1]["receipt"]
        return result["stages"], Path(result["path"])

    def equivalent(self, export, preview):
        export_stages, export_path = export
        preview_stages, preview_path = preview
        self.assertEqual(preview_stages, export_stages)
        a, rate = sf.read(export_path, dtype="float32")
        b, preview_rate = sf.read(preview_path, dtype="float32")
        self.assertEqual(rate, preview_rate)
        np.testing.assert_allclose(a, b, rtol=0, atol=NORMAL_TOLERANCE)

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
        swift = self.render(selected, settings, label="balance-swift")
        wet, rate = sf.read(swift[1], dtype="float32")
        self.assertEqual((rate, wet.shape), (RATE, raw.shape))
        np.testing.assert_array_equal(wet[:, 1], raw[:, 1])
        np.testing.assert_array_equal(wet[15 * RATE:], raw[15 * RATE:])
        self.assertEqual(swift[0]["balance"], "applied")
        self.assertAlmostEqual(swift[0]["balancePeakDB"], 2.60, delta=0.05)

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
                swift = self.render(selected, settings, label=f"reference-swift-{rate}",
                                    reference=ref, interval=interval)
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
                swift = self.render(selected, settings, label=f"eq-swift-{index}")
                wet, rate = sf.read(swift[1])
                self.assertEqual((rate, wet.shape), (RATE, (len(audio), 2)))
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
            stages, path = self.render(selected, settings, label=f"strength-{step}",
                                       reference=passage(0, 4), interval=interval)
            trims.append(stages["balancePeakDB"])
            cuts.append(max(-band["gain_db"] for band in stages["bands"]))
            self.assertTrue(all(band["gain_db"] <= 1 for band in stages["bands"]))
            if step == 2:
                default_stages, default_path = self.render(selected, defaults, label="regular",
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
            stages, path = self.render(selected, dict(recipe(auto_eq=True), autoEQStrength=step),
                                       label=f"sibilance-{step}")
            wet, rate = sf.read(path)
            self.assertEqual(rate, RATE)
            self.assertEqual(wet.shape, (len(dry), 2))
            self.assertGreater(stages["deessEvents"], 0)
            event = wet[RATE:round(1.1 * RATE), 0]
            levels.append(np.linalg.norm(np.diff(event)))
        self.assertGreater(levels[0], levels[1])
        self.assertGreater(levels[1], levels[2])

    def live_preview(self, selected, settings, label, *, checkpoints=True, interval=None, **options):
        folder = self.root / label
        folder.mkdir()
        if checkpoints:
            options["previewCheckpoints"] = str(self.root / "checkpoints")
        events = self.request("preview", **selected, recipe=settings, cache=str(folder),
                              passage=interval or passage(4, 5), **options)
        takes = {event["event"]: event["take"] for event in events if event["event"] in ("original", "preview")}
        for name, take in takes.items():
            if name == "original":
                self.assertEqual(take.get("loudness"), events[-1].get("originalLoudness"))
        return (events[-1]["stages"], takes, [e.get("message") for e in events if e["event"] == "progress"])

    def assert_preview_equal(self, warm, cold, *, atol=0):
        self.assertEqual(warm[0], cold[0])
        for name, left in warm[1].items():
            right = cold[1][name]
            for metric in ("start", "frames", "rate", "peak", "loudness"):
                if metric == "peak" and atol:
                    self.assertAlmostEqual(left.get(metric), right.get(metric), delta=atol)
                else:
                    self.assertEqual(left.get(metric), right.get(metric), (name, metric))
            np.testing.assert_allclose(sf.read(left["path"], dtype="float32")[0],
                                       sf.read(right["path"], dtype="float32")[0], rtol=0, atol=atol)

    def test_noise_profile_search_and_review_keep_candidates_separate_from_export(self):
        rate = 48_000
        time = np.arange(67 * rate) / rate
        source = self.root / "searchable.wav"
        dry = np.zeros((len(time), 2), dtype=np.float32)
        quiet_tone = (time >= 2) & (time < 7)
        dry[quiet_tone] = .002 * np.sin(2 * np.pi * 440 * time[quiet_tone])[:, None]
        loud = (time >= 15) & (time < 61)
        dry[loud] = .15 * np.sin(2 * np.pi * 660 * time[loud])[:, None]
        rng = np.random.default_rng(26)
        for begin, end in ((8, 12), (62, 66)):
            window = slice(begin * rate, end * rate)
            dry[window] = rng.normal(0, .004, (len(dry[window]), 2))
        sf.write(source, dry, rate, subtype="FLOAT")
        selected = self.stereo(source)
        events = self.request("findNoiseProfiles", **selected)
        self.assertGreaterEqual(sum(item["event"] == "progress" for item in events), 2)
        candidates = events[-1]["noiseProfiles"]
        self.assertEqual(len(candidates), 2)

        def seconds(time):
            return time["numerator"] / time["denominator"]

        starts = sorted(seconds(value["start"]) for value in candidates)
        self.assertTrue(8 <= starts[0] <= 10)
        self.assertTrue(62 <= starts[1] <= 64)
        self.assertTrue(all(.6 <= seconds(candidate["duration"]) <= 3 for candidate in candidates))
        output = self.root / "review"
        output.mkdir()
        review = self.request("reviewNoiseProfile", **selected, recipe=dict(recipe(), noiseReductionDB=6),
                              noiseProfile=candidates[0], passage=passage(10, 8), cache=str(output))[-1]
        samples = []
        for name in ("original", "candidate", "noiseResidue"):
            take = review[name]
            self.assertEqual(seconds(take["start"]), 10)
            self.assertEqual(take["frames"], 8 * rate)
            samples.append(sf.read(take["path"], dtype="float32")[0])
        original, wet, residue = samples
        np.testing.assert_allclose(original - wet, residue, atol=2e-7)
        self.assertGreater(np.linalg.norm(residue), 0)
        result, _ = self.render(selected, dict(recipe(), noiseReductionDB=6), label="without-confirmation")
        self.assertFalse(result["noiseProfileUsed"])

    def test_noise_profile_search_declines_silence_and_quiet_music_without_steady_noise(self):
        time = np.arange(8 * RATE) / RATE
        signal = np.where(time < 3.5, 0, .003 * np.sin(2 * np.pi * 330 * time))
        source = self.root / "no-profile.wav"
        sf.write(source, np.column_stack((signal, signal * .9)), RATE, subtype="FLOAT")
        events = self.request("findNoiseProfiles", **self.stereo(source))
        self.assertEqual(events[-1]["noiseProfiles"], [])

    def test_noise_reduction_preserves_grid_transients_and_tail(self):
        for rate in (44_100, 48_000, 96_000):
            with self.subTest(rate=rate):
                frames = 4 * rate + 71
                time = np.arange(frames) / rate
                rng = np.random.default_rng(73)
                hiss = rng.normal(0, .004, (frames, 2))
                hum = .008 * np.sin(2 * np.pi * 60 * time)
                tones = np.where(time < 1.5, 0, .075 * np.sin(2 * np.pi * 220 * time))
                dry = np.float32(hiss + hum[:, None] + tones[:, None] * [1, .7])
                transients = [rate, frames - 3]
                dry[transients, :] += [.55, .45]
                source = self.root / f"noise-{rate}.wav"
                sf.write(source, dry, rate, subtype="FLOAT")
                selected = self.stereo(source)
                settings = dict(recipe(), noiseReductionDB=6)
                interval = passage(0, 5)
                profile = passage(0, .8)
                first = self.live_preview(selected, settings, f"noise-first-{rate}", interval=interval, noiseProfile=profile)
                self.assertEqual(first[0]["processingOrder"], ["noiseReduction"])
                self.assertTrue(first[0]["noiseProfileUsed"])
                self.assertIn("Reducing steady noise", first[2])
                warm = self.live_preview(selected, settings, f"noise-warm-{rate}", interval=interval, noiseProfile=profile)
                self.assert_preview_equal(warm, first)
                self.assertNotIn("Reducing steady noise", warm[2])
                exported = self.render(selected, settings, label=f"noise-export-{rate}", noise_profile=profile)
                self.equivalent(exported, (first[0], Path(first[1]["preview"]["path"])))
                wet, actual_rate = sf.read(first[1]["preview"]["path"], dtype="float32")
                self.assertEqual((actual_rate, wet.shape), (rate, dry.shape))
                for index in transients:
                    self.assertGreater(wet[index, 0], 0.4)
                    self.assertEqual(np.argmax(np.abs(wet[index - 2:index + 3, 0])), 2)
                quiet = slice(int(.85 * rate), int(.95 * rate))
                frequencies = np.fft.rfftfreq(len(dry[quiet]), 1 / rate)
                hiss_band = frequencies > 2000
                dry_hiss = np.linalg.norm(np.fft.rfft(dry[quiet, 0])[hiss_band])
                wet_hiss = np.linalg.norm(np.fft.rfft(wet[quiet, 0])[hiss_band])
                self.assertLess(wet_hiss, .8 * dry_hiss)
                occupied = slice(2 * rate, 3 * rate)
                self.assertLess(np.sqrt(np.mean((wet[occupied] - dry[occupied]) ** 2)), .008)
                unmapped = self.live_preview(selected, settings, f"noise-built-in-{rate}", interval=interval)
                self.assertFalse(unmapped[0]["noiseProfileUsed"])
                self.assertIn("Reducing steady noise", unmapped[2])
                self.assertNotEqual(unmapped[1]["preview"]["contentID"], first[1]["preview"]["contentID"])

    def test_manual_eq_adjusts_only_the_requested_band_and_reuses_noise_reduction(self):
        time = np.arange(6 * RATE) / RATE
        tones = 0.08 * (np.sin(2 * np.pi * 200 * time) + np.sin(2 * np.pi * 1500 * time))
        source = self.root / "manual.wav"
        sf.write(source, np.column_stack((tones, tones * .8)), RATE, subtype="FLOAT")
        selected = self.stereo(source)
        band = dict(frequency=1500, gain_db=6, q=3)
        settings = dict(recipe(), noiseReductionDB=3, manualEQ=[band])
        first = self.live_preview(selected, settings, "manual-first", interval=passage(0, 6))
        self.assertEqual(first[0]["processingOrder"], ["noiseReduction", "manualEQ"])
        self.assertEqual(first[0]["manualEQ"], "applied")
        self.assertEqual(first[0]["deessing"], "off")
        self.assertEqual(first[0]["bands"], [band])
        edited = dict(settings, manualEQ=[dict(band, gain_db=-6)])
        warm = self.live_preview(selected, edited, "manual-warm", interval=passage(0, 6))
        self.assertNotIn("Reducing steady noise", warm[2])
        self.assertNotIn("Analyzing tonal balance", warm[2])
        self.assertIn("Applying parametric EQ", warm[2])
        self.assert_preview_equal(warm, self.live_preview(selected, edited, "manual-cold", checkpoints=False,
                                                          interval=passage(0, 6)))
        samples, _ = sf.read(first[1]["preview"]["path"], dtype="float32")
        kept = slice(2 * RATE, 3 * RATE)
        fft = np.abs(np.fft.rfft(samples[kept, 0]))
        self.assertAlmostEqual(20 * np.log10(fft[1500] / fft[200]), 6, delta=.1)
        automatic = self.live_preview(selected, dict(settings, autoEQ=True), "manual-automatic")
        self.assertEqual(automatic[0]["processingOrder"], ["noiseReduction", "autoEQ"])
        self.assertNotIn("manualEQ", automatic[0])
        manual_only = dict(recipe(), manualEQ=[band])
        result, path = self.render(selected, manual_only, label="manual-export")
        self.assertTrue(path.name.endswith(".eq.wav"))
        self.assertEqual(result["processingOrder"], ["manualEQ"])
        bad = self.root / "invalid-manual"
        bad.mkdir()
        self.request("preview", **selected, recipe=dict(recipe(), manualEQ=[dict(band, q=0)]),
                     passage=passage(0, 6), cache=str(bad), failure="valid Manual EQ")

    def test_live_preview_reuses_matching_dsp_and_rebuilds_invalidated_products(self):
        source = self.root / "live.wav"
        audio = colored_noise(12, (250, 12), (3200, 12))
        sf.write(source, np.column_stack((audio * 1.85, audio)), RATE, subtype="FLOAT")
        selected = self.stereo(source)
        ref = passage(0, 4)
        regular = recipe(balance=True, auto_eq=True)
        first = self.live_preview(selected, regular, "first", reference=ref)
        self.assertIn("Applying stereo balance", first[2])
        self.assertIn("Analyzing tonal balance", first[2])

        strong_eq = dict(regular, autoEQStrength=4)
        warm_eq = self.live_preview(selected, strong_eq, "warm-eq", reference=ref)
        for skipped in ("Decoding passage", "Decoding balance reference", "Analyzing stereo balance",
                        "Applying stereo balance", "Analyzing tonal balance", "Preparing original audio"):
            self.assertNotIn(skipped, warm_eq[2])
        self.assertIn("Checking for sibilance", warm_eq[2])
        self.assertEqual(first[1]["original"]["contentID"], warm_eq[1]["original"]["contentID"])
        self.assert_preview_equal(warm_eq, self.live_preview(selected, strong_eq, "cold-eq", checkpoints=False,
                                                             reference=ref))
        self.assertNotEqual(first[0]["bands"], warm_eq[0]["bands"])

        strong_balance = dict(strong_eq, balanceStrength=4)
        warm_balance = self.live_preview(selected, strong_balance, "warm-balance", reference=ref)
        self.assertNotIn("Analyzing stereo balance", warm_balance[2])
        self.assertNotIn("Analyzing balance reference", warm_balance[2])
        self.assertIn("Applying stereo balance", warm_balance[2])
        self.assertIn("Analyzing tonal balance", warm_balance[2])
        self.assert_preview_equal(warm_balance, self.live_preview(selected, strong_balance, "cold-balance",
                                                                  checkpoints=False, reference=ref))
        new_ref = self.live_preview(selected, strong_balance, "new-ref", reference=passage(1, 4))
        self.assertIn("Decoding balance reference", new_ref[2])
        self.assertNotIn("Analyzing stereo balance", new_ref[2])
        back = self.live_preview(selected, regular, "back", reference=ref)
        self.assert_preview_equal(back, first)
        self.assertEqual(back[2], [])

        bypass = self.live_preview(selected, recipe(), "bypass")
        self.assertEqual(bypass[2], [])
        self.assertEqual(bypass[1]["original"]["contentID"], bypass[1]["preview"]["contentID"])
        self.assertEqual(bypass[0]["processingOrder"], [])
        changed_rate = self.live_preview(selected, regular, "resampled", reference=ref, rate=44_100)
        self.assertNotIn("Analyzing tonal balance", changed_rate[2])
        self.assertEqual(changed_rate[1]["preview"]["rate"], 44_100)
        self.assert_preview_equal(changed_rate, self.live_preview(selected, regular, "cold-rate",
                                                                  checkpoints=False, rate=44_100, reference=ref))

        manifests = list((self.root / "checkpoints").glob("*/manifest.json"))
        decode_entry = next(path.parent for path in manifests
                            if isinstance(value := json.loads(path.read_text())["value"], dict)
                            and isinstance(value.get("metadata"), dict)
                            and (bounds := value["metadata"].get("kept")) and bounds[1] - bounds[0] == 5 * RATE)
        (decode_entry / "0").write_bytes(b"truncated")
        recovered = self.live_preview(selected, regular, "recovered", reference=ref)
        self.assertTrue({"Decoding passage", "Decoding balance reference"}.intersection(recovered[2]))
        self.assert_preview_equal(recovered, first)

        for mode in ("waveform", "spectrogram"):
            images = []
            for index, render in enumerate((first, recovered)):
                directory = self.root / f"{mode}-{index}"
                directory.mkdir()
                self.request("visualize", cache=str(directory), visualization=mode,
                             visualizationTake=render[1]["preview"])
                images.append((directory / "timeline.png").read_bytes())
            self.assertEqual(*images)

    @unittest.skipUnless(os.environ.get("AUDIO_REPAIR_DEMUCS"), "configure the Demucs assets")
    def test_live_stem_edits_reuse_separation_and_preserve_cold_mix(self):
        source = self.root / "live-stems.wav"
        audio = voiced_bed(4)
        sf.write(source, np.column_stack((audio, audio * 0.85)), 96_000, subtype="FLOAT")
        selected = self.stereo(source)
        interval = passage(0, 4)
        actual = Path(os.environ["AUDIO_REPAIR_DEMUCS"]).resolve()
        wrapper = self.root / "controlled-demucs"
        wrapper.mkdir()
        for name in ("weights", "mlx-swift_Cmlx.bundle"):
            (wrapper / name).symlink_to(actual / name)
        executable = wrapper / "demucs-mlx-swift"
        executable.write_text(
            '#!/bin/sh\nif [ -n "$PREVIEW_SUPERSEDE_FILE" ]; then touch "$PREVIEW_SUPERSEDE_FILE"; fi\n'
            'exec "$PREVIEW_DEMUCS_HELPER" "$@"\n'
        )
        executable.chmod(0o700)
        interrupted = self.root / "interrupted"
        interrupted.mkdir()
        with mock.patch.dict(os.environ, dict(AUDIO_REPAIR_DEMUCS=str(wrapper),
                                              PREVIEW_DEMUCS_HELPER=str(actual / executable.name))):
            with mock.patch.dict(os.environ, PREVIEW_SUPERSEDE_FILE=str(interrupted / "superseded")):
                events = self.request("preview", **selected, recipe=recipe(stem="vocals"), passage=interval,
                                      cache=str(interrupted), previewCheckpoints=str(self.root / "checkpoints"),
                                      failure="CancellationError")
                self.assertIn("Separating stems", [event.get("message") for event in events])
                self.assertFalse((interrupted / "preview.wav").exists())
            first = self.live_preview(selected, recipe(stem="vocals"), "stem-first", interval=interval)
            self.assertNotIn("Separating stems", first[2])
            edited = dict(recipe(), stemBalance=dict(gains=dict(vocals=-3, drums=4)))
            warm = self.live_preview(selected, edited, "stem-warm", interval=interval)
        self.assert_preview_equal(first, self.live_preview(selected, recipe(stem="vocals"), "stem-cold",
                                                           checkpoints=False, interval=interval), atol=NORMAL_TOLERANCE)
        self.assertNotIn("Separating stems", warm[2])
        self.assertNotIn("Decoding passage", warm[2])
        self.assert_preview_equal(warm, self.live_preview(selected, edited, "stem-edit-cold",
                                                          checkpoints=False, interval=interval), atol=NORMAL_TOLERANCE)
        dry = self.live_preview(selected, recipe(), "stem-bypass", interval=interval)
        self.assertIn("Decoding passage", dry[2])
        self.assertEqual(dry[0]["processingOrder"], [])

    @unittest.skipUnless(os.environ.get("AUDIO_REPAIR_APOLLO_MODELS"), "configure Apollo Core ML assets")
    def test_live_restore_checkpoint_survives_an_eq_edit(self):
        source = self.root / "live-restore.wav"
        audio = voiced_bed(2)
        sf.write(source, np.column_stack((audio, audio)), 48_000, subtype="FLOAT")
        selected = self.stereo(source)
        interval = passage(0, 2)
        first = self.live_preview(selected, recipe(restore=True), "restore-first", interval=interval)
        self.assertIn("Loading repair model", first[2])
        edited = recipe(restore=True, auto_eq=True)
        warm = self.live_preview(selected, edited, "restore-warm", interval=interval)
        self.assertNotIn("Loading repair model", warm[2])
        self.assertNotIn("Decoding passage", warm[2])
        self.assert_preview_equal(warm, self.live_preview(selected, edited, "restore-cold", checkpoints=False,
                                                         interval=interval), atol=NORMAL_TOLERANCE)
        dry = self.live_preview(selected, recipe(), "restore-bypass", interval=interval)
        self.assertIn("Decoding passage", dry[2])
        self.assertEqual(dry[1]["preview"]["rate"], 48_000)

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
        swift = self.render(selected, settings, label="movie-swift", reference=reference, interval=interval)
        self.assertEqual(sf.info(swift[1]).frames, 3 * RATE)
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
        cache = self.root / "takes"
        cache.mkdir()
        with mock.patch.dict(os.environ, {"AUDIO_REPAIR_DEMUCS": "/unavailable-demucs"}):
            listened = self.request("listen", **selected, passage=passage(0, 0.5), cache=str(cache))[-1]
            self.assertEqual(listened["original"]["frames"], RATE // 2)
            self.request("preview", **selected, recipe=recipe(stem="vocals"), passage=passage(0, 0.5),
                         cache=str(cache), failure="requires the Demucs assets")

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
        stages, output = self.render(selected, settings, label="stem-export")
        after, output_rate = sf.read(output, dtype="float32")
        self.assertEqual((output_rate, after.shape), (rate, (count, 2)))
        self.assertEqual(stages["stemBalance"], dict(gains=dict(vocals=-6)))
        self.assertEqual(stages["processingOrder"], ["stemBalance"])
        delta = after - dry
        # Demucs need only make a measurable estimate on this synthetic tone mix.
        self.assertGreater(float(np.sqrt(np.mean(delta ** 2))), NORMAL_TOLERANCE)
        # The stem estimate was bandwidth-limited. The original 29 kHz component survives the remix.
        self.assertLess(float(np.max(np.abs(treble @ delta / (treble @ treble)))), 1e-5)
        preview = self.render(selected, settings, label="stem-preview", interval=passage(0, 3))
        self.equivalent((stages, output), preview)

        gains = dict(vocals=-6, drums=4, bass=-2, other=3)
        expected = after.copy()
        for stem, gain in list(gains.items())[1:]:
            single = dict(recipe(), stemBalance=dict(gains={stem: gain}))
            _, path = self.render(selected, single, label=f"stem-{stem}")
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
            multi, path = self.render(selected, full, label="multiple-stems")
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
                                    label="all-repairs")
        self.assertEqual(sf.info(output).frames, frames)
        self.assertEqual(stage["processingOrder"], ["restore", "stemBalance", "balance", "autoEQ"])
        self.assertEqual(stage["device"], "Core ML")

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
                stages, exported = self.render(selected, settings, label=f"export-{count}")
                self.assertEqual(stages["device"], "Core ML")
                self.assertEqual(sf.info(exported).frames, count)
                if count == rate // 2 + 17:
                    # Keep the whole short file in the preview, including its non-hop-aligned tail.
                    preview = self.render(selected, settings, label="preview-short", interval=passage(0, 1))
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
        swift = self.render(selected, settings, label="aac-swift")
        decoded = self.root / "decoded.wav"
        subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-i", str(source),
                        "-c:a", "pcm_f32le", str(decoded)], check=True)
        self.assertEqual(sf.info(swift[1]).frames, sf.info(decoded).frames)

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

    def test_opt_in_rebases_audio_starts_in_preserved_mpeg2_video(self):
        audio = self.root / "stereo.wav"
        samples = np.random.default_rng(172).normal(0, 0.06, size=(RATE * 3, 2))
        sf.write(audio, samples, RATE, subtype="PCM_24")
        subtitles = self.root / "captions.srt"
        subtitles.write_text("1\n00:00:01,200 --> 00:00:02,350\nfirst\n")
        chapters = self.root / "chapters.txt"
        chapters.write_text(";FFMETADATA1\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=400\nEND=3000\ntitle=Opening\n")
        source = self.root / "DVD remux.mkv"
        subprocess.run([
            "ffmpeg", "-nostdin", "-v", "error", "-itsoffset", "0.4",
            "-f", "lavfi", "-i", "testsrc2=s=32x32:r=25:d=3",
            "-itsoffset", "0.131", "-i", str(audio), "-itsoffset", "0.755", "-i", str(audio),
            "-itsoffset", "0.267", "-i", str(audio), "-i", str(subtitles), "-f", "ffmetadata", "-i", str(chapters),
            "-map", "0:v", "-map", "1:a", "-map", "2:a", "-map", "3:a", "-map", "4:s", "-map_chapters", "5",
            "-c:v", "mpeg2video", "-bf", "2", "-c:a", "pcm_s24le", "-c:a:2", "ac3", "-c:s", "srt", str(source),
        ], check=True)
        original_hash = file_digest(source)
        inspection = self.request("inspect", source=str(source))[-1]["inspection"]
        self.assertTrue(inspection["videoStartMismatch"])
        self.assertIn("starts at a different time", inspection["videoIssue"])
        selected = self.stereo(source)
        journal = self.root / "publication.json"
        output = self.root / "corrected.mkv"
        settings = dict(selected, delivery="mkv", job=str(uuid.uuid4()), journal=str(journal),
                        output=str(output), recipe=recipe(balance=True))
        self.request("export", **settings, failure="starts at a different time")
        self.assertFalse(output.exists())
        receipt = self.request("export", **settings, repairVideoTimestamps=True)[-1]["receipt"]
        self.assertTrue(receipt["videoTimestampsRepaired"])
        self.assertEqual(receipt["frames"], RATE * 3)
        exported = self.request("inspect", source=str(output))[-1]["inspection"]
        self.assertNotIn("videoIssue", exported)
        self.assertEqual(len(exported["tracks"]), 3)
        self.assertEqual(exported["tracks"][0]["chapters"][0]["title"], "Opening")
        self.assertEqual(file_digest(source), original_hash)

        def stream_starts(path):
            probe = subprocess.check_output([
                "ffprobe", "-v", "error", "-show_entries", "stream=codec_type,start_time", "-of", "json", str(path),
            ], text=True)
            return [(stream["codec_type"], stream["start_time"]) for stream in json.loads(probe)["streams"]]

        before, after = stream_starts(source), stream_starts(output)
        self.assertEqual(before[0], ("video", "0.400000"))
        self.assertLess(float(before[1][1]), float(before[0][1]))
        self.assertGreater(float(before[2][1]), float(before[0][1]))
        self.assertEqual(after[:4], [before[0]] + [("audio", "0.400000")] * 3)
        self.assertEqual(after[4][0], "subtitle")
        subtitle_probe = [
            "ffprobe", "-v", "error", "-select_streams", "s", "-show_packets",
            "-show_entries", "packet=pts,duration", "-of", "compact",
        ]
        self.assertEqual(subprocess.check_output(subtitle_probe + [str(output)]),
                         subprocess.check_output(subtitle_probe + [str(source)]))
        finished = self.request("listen", **selected, receipt=receipt, passage=passage(0.5, 1),
                                cache=str(self.root))[-1]
        self.assertTrue(finished["aligned"])

    def test_timestamp_override_rebuilds_gaps_and_drift_on_the_sample_clock(self):
        audio = self.root / "stereo.wav"
        audio_frames = RATE * 6
        sf.write(audio, pa_mix(bias=3)[:audio_frames], RATE, subtype="PCM_24")
        commentary = self.root / "commentary.ac3"
        subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-i", str(audio), "-c:a", "ac3", str(commentary)],
                       check=True)
        clean = self.root / "clean.mkv"
        source = self.root / "discontinuous.mkv"
        subprocess.run([
            "ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc2=s=32x32:r=25:d=6",
            "-i", str(audio), "-i", str(commentary), "-map", "0:v", "-map", "1:a", "-map", "2:a", "-map", "1:a",
            "-c:v", "mpeg2video", "-bf", "2", "-c:a", "copy",
            "-metadata:s:a:1", "title=Commentary", "-metadata:s:a:2", "title=Alternate", str(clean),
        ], check=True)
        subprocess.run([
            "ffmpeg", "-nostdin", "-v", "error", "-copyts", "-i", str(clean), "-map", "0", "-c", "copy",
            "-bsf:a:0", r"setts=ts=TS+250*gte(N\,28)", "-bsf:a:1", "setts=ts=TS+floor(N/4)",
            "-avoid_negative_ts", "disabled", str(source),
        ], check=True)
        original = self.request("inspect", source=str(source))[-1]["inspection"]
        self.assertNotIn("videoIssue", original)
        settings = dict(delivery="mkv", recipe=dict(recipe(balance=True), noiseReductionDB=6),
                        reference=passage(0.25, 3.25), noiseProfile=passage(0.4, 1),
                        job=str(uuid.uuid4()), journal=str(self.root / "publication.json"))
        corrected = self.root / "corrected.mkv"
        selected = self.stereo(source)
        self.request("export", **selected, **settings, output=str(corrected), failure="discontinuous or drifting")
        self.assertFalse(corrected.exists())
        events = self.request("export", **selected, **settings, output=str(corrected), repairVideoTimestamps=True)
        repaired = events[-1]["receipt"]
        self.assertTrue(repaired["videoTimestampsRepaired"])
        self.assertFalse(repaired["aligned"])
        self.assertEqual(repaired["frames"], audio_frames)
        self.assertTrue(repaired["stages"]["balanceReferenceUsed"])
        self.assertTrue(repaired["stages"]["noiseProfileUsed"])
        progress = [e["fraction"] for e in events if e["event"] == "progress"]
        self.assertEqual(progress, sorted(progress))
        self.assertEqual((progress[0], progress[-1]), (0, 1))
        decoding = [e["fraction"] for e in events if "sample clock" in e.get("message", "")]
        self.assertGreaterEqual(len(decoding), 2)
        self.assertLess(decoding[0], decoding[-1])
        self.assertLess(decoding[-1], 1)
        expected = self.request("export", **self.stereo(clean), **settings)[-1]["receipt"]

        def audio_hash(path, stream):
            return subprocess.check_output([
                "ffmpeg", "-nostdin", "-v", "error", "-xerror", "-i", str(path), "-map", f"0:a:{stream}",
                "-af", "asettb=1/sr,asetpts=N", "-c:a", "pcm_f64le", "-f", "hash", "-hash", "sha256", "-",
            ])

        self.assertEqual(audio_hash(corrected, 0), audio_hash(expected["path"], 0))
        self.assertEqual(audio_hash(corrected, 1), audio_hash(source, 1))
        inspected = self.request("inspect", source=str(corrected))[-1]["inspection"]
        self.assertNotIn("videoIssue", inspected)
        self.assertEqual([(s["title"], s["codec"]) for s in inspected["tracks"][1:]],
                         [("Commentary", "pcm_f32le"), ("Alternate", "pcm_s24le")])
        subprocess.run([
            "ffmpeg", "-nostdin", "-v", "error", "-xerror", "-i", str(corrected), "-map", "0:v", "-map", "0:a",
            "-f", "null", "-",
        ], check=True)

    def test_timestamp_override_requires_preservable_streams(self):
        subtitles = self.root / "captions.srt"
        subtitles.write_text("1\n00:00:00,500 --> 00:00:01,500\nfirst\n")
        source = self.root / "unsupported-subtitles.mp4"
        subprocess.run([
            "ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc2=s=32x32:r=25:d=3",
            "-itsoffset", "0.25", "-f", "lavfi", "-i", "sine=sample_rate=48000:duration=3",
            "-i", str(subtitles), "-c:v", "mpeg4", "-c:a", "aac", "-ac", "2", "-c:s", "mov_text", str(source),
        ], check=True)
        self.request("export", **self.stereo(source), delivery="mkv", job=str(uuid.uuid4()),
                     journal=str(self.root / "publication.json"), recipe=recipe(balance=True),
                     repairVideoTimestamps=True, failure="cannot be safely copied to Matroska")
        self.assertFalse(list(self.root.glob("*.mkv")))

    def test_recovers_uncommitted_flac_and_refuses_overwrite(self):
        audio = self.root / "headroom.wav"
        t = np.arange(RATE * 3) / RATE
        samples = 1.2 * np.sin(2 * np.pi * 440 * t)
        sf.write(audio, np.column_stack((samples, samples)), RATE, subtype="FLOAT")
        selected = self.stereo(audio)
        journal = self.root / "publication.json"
        settings = dict(selected, recipe=recipe(balance=True), delivery="flac", job=str(uuid.uuid4()), journal=str(journal))
        self.request("export", **settings, allowAttenuation=False, failure="attenuation")
        self.request("export", **settings, output=str(audio), failure="extension")
        prior = self.request("export", **settings)[-1]["receipt"]
        record = json.loads(journal.read_text())
        record.pop("committed")
        journal.write_text(json.dumps(record))
        resumed = self.request("recover", job=settings["job"], attempt=record["attempt"], journal=str(journal))[-1]["receipt"]
        self.assertEqual(prior["sha256"], resumed["sha256"])
        self.assertLess(resumed["gain"], 1)
        self.request("export", **settings, output=prior["path"], failure="already exists")
        stale = dict(selected)
        stale["identity"] = dict(stale["identity"], size=1)
        self.request("export", **dict(settings, **stale), failure="changed")
        self.request("export", **dict(settings, recipe=recipe()), failure="Choose a repair")
