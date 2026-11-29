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
from audio_repair.deessing import deess
from audio_repair.equalization import analyze
from audio_repair.media import probe
from audio_repair.planner import SampleRequest, build_plan


RATE = 48000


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


class AutoEqTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    def write(self, name, samples, *, rate=RATE):
        path = self.root / name
        sf.write(path, samples, rate, subtype="FLOAT")
        return path

    def test_corrects_different_persistent_colors_and_pools_channel_power(self):
        for center, change, expected in ((250, 9, -3), (3200, 9, -3), (1250, -8, 1)):
            with self.subTest(center=center, change=change):
                audio = colored_noise(12, (center, change))
                source = self.write(f"{center}.wav", np.column_stack((audio, -audio)))
                bands = analyze(source, 0, len(audio))
                self.assertEqual(len(bands), 1)
                self.assertAlmostEqual(bands[0].frequency / center, 1.0, delta=0.08)
                self.assertEqual(bands[0].gain_db, expected)

    def test_leaves_tilt_tones_silence_and_deep_cancellation_alone(self):
        for name, audio in (
            ("tilt", colored_noise(12)),
            ("tone", 0.2 * np.sin(2 * np.pi * 440 * np.arange(4 * RATE) / RATE)),
            ("silence", np.zeros(4 * RATE)),
            ("null", colored_noise(12, (1250, -28))),
        ):
            with self.subTest(name=name):
                self.assertEqual(analyze(self.write(f"{name}.wav", audio), 0, len(audio)), ())

    def test_brief_loud_color_does_not_drive_global_curve(self):
        audio = colored_noise(12)
        audio[4 * RATE:6 * RATE] = 3 * colored_noise(2, (3200, 16))
        source = self.write("crowd.wav", audio)
        self.assertEqual(analyze(source, 0, len(audio)), ())
        bands = analyze(source, 4 * RATE, 2 * RATE)
        self.assertEqual(len(bands), 1)
        self.assertAlmostEqual(bands[0].frequency, 3200, delta=100)

    def test_eq_only_renders_filter_at_original_rate_and_preserves_level_changes(self):
        audio = colored_noise(12, (250, 9))
        audio[len(audio) // 2:] *= 0.25
        source = self.write("audience.wav", np.column_stack((audio, -audio)))
        plan = build_plan(probe(source), auto_eq_only=True)
        backend = mock.Mock(side_effect=AssertionError("Apollo must be bypassed"))
        result = execution.execute(plan, backend=backend)
        backend.assert_not_called()
        self.assertIsNone(result.device)
        self.assertEqual(result.output.name, "audience.eq.flac")
        self.assertEqual(result.frames, len(audio))
        self.assertEqual(result.gain, 1)
        output, rate = sf.read(result.output, always_2d=True)
        self.assertEqual(rate, RATE)
        np.testing.assert_allclose(output[:, 0], -output[:, 1], atol=2**-23)
        dry = np.fft.rfft(audio)
        wet = np.fft.rfft(output[:, 0])
        for center, expected in ((250, -3), (4000, 0)):
            index = center * 12
            band = slice(index - 20, index + 20)
            change = 20 * np.log10(np.linalg.norm(wet[band]) / np.linalg.norm(dry[band]))
            self.assertAlmostEqual(change, expected, delta=0.1)

        def level_change(samples):
            return 20 * np.log10(np.std(samples[:5 * RATE]) / np.std(samples[7 * RATE:]))

        self.assertAlmostEqual(level_change(output[:, 0]), level_change(audio), delta=0.1)

    def test_combined_eq_analyzes_model_output(self):
        source = self.write("input.wav", colored_noise(4))

        def repair(decoded, output, device):
            rate = sf.info(decoded).samplerate
            self.assertEqual(rate, 44100)
            enhanced = colored_noise(4, (250, 9), rate=rate)
            enhanced += treble_noise(4, [(1.2, 1.3)], rate=rate)
            sf.write(output, enhanced, rate, subtype="FLOAT")
            return "test-backend"

        plan = build_plan(probe(source), auto_eq=True)
        with mock.patch("audio_repair.execution._physical_memory", return_value=64 * 2**30):
            result = execution.execute(plan, backend=repair)
        self.assertEqual(result.device, "test-backend")
        self.assertEqual(result.output.name, "input.repaired.eq.flac")
        self.assertEqual([band.frequency for band in result.eq_bands], [250.0])
        self.assertEqual(result.deess_events, 1)
        self.assertEqual(result.frames, 4 * 44100)

    def test_deesser_reduces_only_the_sibilant_band_and_keeps_stereo_linked(self):
        audio = voiced_bed(6) + treble_noise(6, [(1, 1.1), (1.95, 2.05)])
        source = self.write("voice.wav", np.column_stack((audio, -audio)))
        output = self.root / "deessed.wav"
        with contextlib.redirect_stderr(io.StringIO()), contextlib.redirect_stdout(io.StringIO()) as log:
            self.assertEqual(cli.main([str(source), "--auto-eq-only", "-o", str(output)]), 0)
        self.assertIn("De-essing reduced 2 sibilant passages.", log.getvalue())
        dry, _ = sf.read(source, dtype="float32")
        wet, rate = sf.read(output, dtype="float32")
        self.assertEqual(rate, RATE)
        self.assertEqual(wet.shape, dry.shape)
        np.testing.assert_array_equal(wet[:, 0], -wet[:, 1])
        np.testing.assert_array_equal(wet[3 * RATE:], dry[3 * RATE:])

        for start in (1.02, 1.97):
            excerpt = slice(round(start * RATE), round((start + 0.06) * RATE))
            dry_spectrum = np.fft.rfft(dry[excerpt, 0])
            wet_spectrum = np.fft.rfft(wet[excerpt, 0])
            frequencies = np.fft.rfftfreq((excerpt.stop - excerpt.start), 1 / RATE)
            for lower, upper, expected in ((5000, 9500, -3), (100, 3000, 0)):
                band = (frequencies >= lower) & (frequencies < upper)
                change = 20 * np.log10(np.linalg.norm(wet_spectrum[band]) / np.linalg.norm(dry_spectrum[band]))
                self.assertAlmostEqual(change, expected, delta=0.25)

        preview = build_plan(probe(source), auto_eq_only=True,
                             sample=SampleRequest(Fraction(7, 4), Fraction(1, 2)))
        result = execution.execute(preview)
        self.assertEqual(result.deess_events, 1)
        self.assertEqual(result.frames, RATE // 2)
        self.assertEqual(result.sample_range, (Fraction(7, 4), Fraction(9, 4)))

    def test_deesser_covers_sustained_passages_across_a_render_boundary(self):
        for start, end in ((3.3, 4.8), (3, 5)):
            with self.subTest(duration=end - start):
                audio = voiced_bed(8) + treble_noise(8, [(start, end)])
                source = self.write("sustained-voice.wav", np.column_stack((audio, -audio)))
                output = self.root / f"sustained-{end - start}.wav"
                self.assertEqual(deess(source, output, 0, len(audio)), 1)
                dry, _ = sf.read(source, dtype="float32")
                wet, rate = sf.read(output, dtype="float32")
                self.assertEqual((wet.shape, rate), (dry.shape, RATE))
                np.testing.assert_array_equal(wet[:, 0], -wet[:, 1])
                np.testing.assert_array_equal(wet[:2 * RATE], dry[:2 * RATE])
                np.testing.assert_array_equal(wet[6 * RATE:], dry[6 * RATE:])
                # The center excerpt includes the four-second render boundary.
                for time in (start + 0.15, 3.95, end - 0.25):
                    first, last = round(time * RATE), round((time + 0.1) * RATE)
                    frequencies = np.fft.rfftfreq(last - first, 1 / RATE)
                    original = np.fft.rfft(dry[first:last, 0])
                    reduced = np.fft.rfft(wet[first:last, 0])
                    for low, high, expected in ((5000, 9500, -2), (100, 3000, 0)):
                        band = (frequencies >= low) & (frequencies < high)
                        change = 20 * np.log10(np.linalg.norm(reduced[band]) / np.linalg.norm(original[band]))
                        self.assertAlmostEqual(change, expected, delta=0.2)

    def test_deesser_leaves_long_constant_brightness_and_broadband_percussion_alone(self):
        bed = voiced_bed(8)
        for name, noise in (
            ("bright-section", treble_noise(8, [(2.5, 5.6)])),
            ("cymbal-wash", treble_noise(8, [(3.3, 4.8)], band=(3500, 18000))),
        ):
            with self.subTest(name=name):
                source = self.write(f"{name}.wav", bed + noise)
                output = self.root / f"{name}-out.wav"
                self.assertEqual(deess(source, output, 0, len(bed)), 0)
                np.testing.assert_array_equal(sf.read(source)[0], sf.read(output)[0])

    def test_deesser_skips_cymbal_like_noise_sustained_treble_and_clicks(self):
        bed = voiced_bed(3)
        for name, audio in (
            ("cymbal", bed + treble_noise(3, [(1, 1.1)], band=(3500, 18000))),
            ("sustained", bed + treble_noise(3, [(0, 3)])),
            ("click", bed + treble_noise(3, [(1, 1.007)])),
            ("unvoiced", treble_noise(3, [(1, 1.1)])),
        ):
            with self.subTest(name=name):
                source = self.write(f"{name}.wav", audio)
                output = self.root / f"{name}-out.wav"
                self.assertEqual(deess(source, output, 0, len(bed)), 0)
                np.testing.assert_array_equal(sf.read(source)[0], sf.read(output)[0])

    def test_cli_preview_and_conflicting_flags(self):
        source = self.write("concert.wav", colored_noise(6, (3200, 9)))
        with contextlib.redirect_stdout(io.StringIO()) as plan, contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(cli.main([str(source), "--auto-eq-only", "--dry-run", "--verbose"]), 0)
        self.assertIn("Auto EQ only", plan.getvalue())
        self.assertIn("48000 Hz", plan.getvalue())
        self.assertNotIn("Requested device", plan.getvalue())
        with contextlib.redirect_stdout(io.StringIO()) as output, contextlib.redirect_stderr(io.StringIO()) as log:
            status = cli.main([str(source), "--auto-eq-only", "--sample", "--start", "2", "--duration", "2"])
        self.assertEqual(status, 0, log.getvalue())
        self.assertIn("Auto EQ applied 3175 Hz", output.getvalue())
        self.assertIn("Source excerpt: 2.000–4.000 s", output.getvalue())
        self.assertNotIn("Loading repair model", log.getvalue())
        info = sf.info(self.root / "concert.sample-2000-2000.eq.flac")
        self.assertEqual((info.frames, info.samplerate), (2 * RATE, RATE))
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as failure:
            cli.main([str(source), "--auto-eq", "--auto-eq-only"])
        self.assertEqual(failure.exception.code, 2)

    @unittest.skipUnless(shutil.which("ffmpeg"), "FFmpeg required")
    def test_video_and_video_preview_verify_native_timing_with_eq_applied(self):
        source = self.write("source.wav", colored_noise(4, (250, 9)) + treble_noise(4, [(1.4, 1.5)]))
        original = self.root / "concert.mov"
        subprocess.run([
            "ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc2=s=48x48:r=8:d=4",
            "-i", str(source), "-c:v", "mpeg4", "-g", "4", "-c:a", "pcm_s24le", str(original),
        ], check=True)
        media = probe(original)
        for request in (None, SampleRequest(Fraction(1), Fraction(2))):
            with self.subTest(request=request):
                plan = build_plan(media, auto_eq_only=True, sample=request, sample_video=request is not None)
                result = execution.execute(plan)
                self.assertTrue(result.eq_bands)
                self.assertEqual(result.deess_events, 1)
                expected = "concert.sample-1000-2000.eq.mkv" if request else "concert.eq.mkv"
                self.assertEqual(result.output.name, expected)
                output = probe(result.output)
                stream = next(stream for stream in output.streams if stream.kind == "audio")
                span = timeline.audio_span(output, stream)
                self.assertEqual((stream.sample_rate, span.start), (RATE, 0))
                self.assertEqual(span.frames, RATE * (2 if request else 4))
