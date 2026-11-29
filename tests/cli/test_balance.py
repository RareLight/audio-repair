import contextlib
import io
import shutil
import subprocess
import tempfile
import unittest
from fractions import Fraction
from pathlib import Path
from unittest import mock

import numpy as np
import soundfile as sf

from audio_repair import cli, execution, timeline
from audio_repair.balance import estimate_balance, render_balance
from audio_repair.media import RepairError, probe
from audio_repair.planner import SampleRequest, build_plan


RATE = 48000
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


class BalanceTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    def write(self, samples, name="concert.wav"):
        path = self.root / name
        sf.write(path, samples, RATE, subtype="FLOAT")
        return path

    def test_pa_like_returning_shift_preserves_existing_bias_and_channel_timing(self):
        movement = ((0, 4, 5, 11, 12, DURATION), (0, 0, 2.6, 2.6, 0, 0))
        source = self.write(pa_mix(bias=1.2, movement=movement, lag=30))
        curve = estimate_balance(source, RATE * DURATION)
        output = self.root / "balanced.wav"
        render_balance(source, output, curve)
        dry, _ = sf.read(source, dtype="float32")
        wet, rate = sf.read(output, dtype="float32")
        self.assertEqual((wet.shape, rate), (dry.shape, RATE))
        np.testing.assert_array_equal(wet[:, 1], dry[:, 1])
        np.testing.assert_array_equal(wet[15 * RATE:], dry[15 * RATE:])
        active = slice(7 * RATE, 9 * RATE)
        trim = 20 * np.log10(np.linalg.norm(dry[active, 0]) / np.linalg.norm(wet[active, 0]))
        difference = 20 * np.log10(np.linalg.norm(wet[active, 0]) / np.linalg.norm(wet[active, 1]))
        self.assertAlmostEqual(trim, 2.6, delta=0.15)
        self.assertAlmostEqual(difference, 1.2, delta=0.15)

    def test_reference_unifies_fixed_bias_and_persistent_movement_under_one_cap(self):
        movement = ((0, 6, 7, DURATION), (0, 0, 2.5, 2.5))
        path = self.write(pa_mix(bias=1.5, movement=movement))
        frames = RATE * DURATION
        self.assertEqual(estimate_balance(path, frames).peak(0, frames), 0)
        curve = estimate_balance(path, frames, (path, RATE, 4 * RATE))
        self.assertTrue(curve.reference_used)
        self.assertAlmostEqual(curve.fixed_db, 1.5, delta=0.1)
        corrections = np.interp([3 * RATE, 12 * RATE, frames - 1], curve.centers, curve.correction_db)
        np.testing.assert_allclose(corrections, [1.5, 3.0, 3.0], atol=0.1)

    def test_balance_renders_after_apollo_and_before_eq(self):
        source = self.write(pa_mix(bias=2))
        plan = build_plan(probe(source), auto_eq=True, balance=True,
                          balance_reference=SampleRequest(Fraction(1), Fraction(4)))

        def repair(input_path, output_path, device):
            shutil.copyfile(input_path, output_path)
            return "test-backend"

        with (mock.patch.object(execution, "_physical_memory", return_value=64 * 2**30),
              mock.patch.object(execution, "estimate_balance", wraps=estimate_balance) as estimate,
              mock.patch.object(execution, "render_balance", wraps=render_balance) as render,
              mock.patch.object(execution, "analyze", wraps=execution.analyze) as eq):
            result = execution.execute(plan, backend=repair)
        self.assertEqual(estimate.call_args.args[0].name, "decoded.wav")
        self.assertEqual(render.call_args.args[0].name, "repaired.wav")
        self.assertEqual(eq.call_args.args[0].name, "balanced.wav")
        self.assertEqual(result.output.name, "concert.repaired.eq.balance.flac")
        self.assertEqual(result.frames, 44100 * DURATION)

    def test_skips_frequency_specific_and_incoherent_changes(self):
        shared = pa_mix()[:, 0]
        tone = np.fft.rfft(shared)
        frequencies = np.fft.rfftfreq(len(shared), 1 / RATE)
        band = np.fft.irfft(tone * ((frequencies >= 1000) & (frequencies < 2000)))
        start, end = 5 * RATE, 12 * RATE
        for name, changed in (("different_color", band), ("uncorrelated", np.roll(shared, 9 * RATE))):
            with self.subTest(name=name):
                left = shared.copy()
                left[start:end] += changed[start:end] * 1.4
                source = self.write(np.column_stack((left, shared)), f"{name}.wav")
                curve = estimate_balance(source, len(shared))
                self.assertEqual(curve.peak(0, len(shared)), 0)

    def test_cli_uses_reference_outside_preview_and_numbers_outputs(self):
        source = self.write(pa_mix(bias=-2))
        argv = [str(source), "--balance", "--balance-reference", "1", "5", "--auto-eq-only",
                "--sample", "--start", "8", "--duration", "3"]
        with contextlib.redirect_stdout(io.StringIO()) as log, contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(cli.main(argv), 0)
            self.assertEqual(cli.main(argv), 0)
        self.assertIn("Reference trim: 2.00 dB on the right channel.", log.getvalue())
        self.assertIn("Source excerpt: 8.000–11.000 s", log.getvalue())
        output = self.root / "concert.sample-8000-3000.eq.balance-2.flac"
        audio, rate = sf.read(output, always_2d=True)
        self.assertEqual((len(audio), rate), (3 * RATE, RATE))
        difference = 20 * np.log10(np.linalg.norm(audio[:, 0]) / np.linalg.norm(audio[:, 1]))
        self.assertAlmostEqual(difference, 0, delta=0.1)

    def test_mono_and_unavailable_reference_are_handled_explicitly(self):
        source = self.write(pa_mix()[:, 0])
        media = probe(source)
        plan = build_plan(media, auto_eq_only=True, balance=True)
        result = execution.execute(plan)
        self.assertEqual(result.balance_peak_db, 0)
        reference = SampleRequest(Fraction(16), Fraction(4))
        with self.assertRaisesRegex(RepairError, "requires --balance and stereo"):
            build_plan(media, balance=True, balance_reference=reference)
        stereo = self.write(pa_mix(), "stereo.wav")
        plan = build_plan(probe(stereo), auto_eq_only=True, balance=True, balance_reference=reference)
        with self.assertRaisesRegex(RepairError, "balance reference is not fully contained"):
            execution.execute(plan)
        self.assertFalse(plan.output.exists())

    @unittest.skipUnless(shutil.which("ffmpeg"), "FFmpeg required")
    def test_video_remux_keeps_audio_frame_count_after_balance(self):
        source = self.write(pa_mix(bias=2))
        video = self.root / "concert.mov"
        subprocess.run([
            "ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc2=s=48x48:r=8:d=18",
            "-i", str(source), "-c:v", "mpeg4", "-g", "4", "-c:a", "pcm_s24le", str(video),
        ], check=True)
        source_media = probe(video)
        preview = SampleRequest(Fraction(8), Fraction(3))
        for sample, name, seconds in (
            (None, "concert.eq.balance.mkv", DURATION),
            (preview, "concert.sample-8000-3000.eq.balance.mkv", 3),
        ):
            with self.subTest(sample=sample):
                plan = build_plan(source_media, auto_eq_only=True, balance=True,
                                  balance_reference=SampleRequest(Fraction(1), Fraction(4)),
                                  sample=sample, sample_video=sample is not None)
                result = execution.execute(plan)
                self.assertEqual(result.output.name, name)
                self.assertAlmostEqual(result.balance_peak_db, 2, delta=0.1)
                media = probe(result.output)
                output = next(stream for stream in media.streams if stream.kind == "audio")
                span = timeline.audio_span(media, output)
                self.assertEqual((output.sample_rate, span.start, span.frames), (RATE, 0, seconds * RATE))
