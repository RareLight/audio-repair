import json
import os
import subprocess
import sys
import tempfile
import unittest
import uuid
from fractions import Fraction
from itertools import product
from pathlib import Path

import numpy as np
import soundfile as sf

from audio_repair import app_worker
from audio_repair.media import RepairError, probe


class AppWorkerTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    def request(self, operation, data):
        request = dict(version=1, operation=operation, requestID=str(uuid.uuid4()), **data)
        path = self.root / "request.json"
        path.write_text(json.dumps(request))
        run = subprocess.run([sys.executable, "-m", "audio_repair.app_worker", str(path)],
                             capture_output=True, text=True, check=False,
                             env=dict(os.environ, HF_HUB_OFFLINE="1"))
        events = [json.loads(line) for line in run.stdout.splitlines()]
        self.assertTrue(events, run.stderr)
        self.assertEqual([event["requestID"] for event in events], [request["requestID"]] * len(events))
        self.assertEqual(events[-1]["event"], "result", (events[-1], run.stderr))
        self.assertEqual(run.returncode, 0)
        return events

    def test_recipe_matrix(self):
        path = self.root / "song.wav"
        sf.write(path, np.zeros((9600, 2)), 96000, subtype="FLOAT")
        media = probe(path)
        for restore, eq, balance in product((False, True), repeat=3):
            with self.subTest(restore=restore, eq=eq, balance=balance):
                recipe = dict(restore=restore, autoEQ=eq, balance=balance)
                if not any(recipe.values()):
                    with self.assertRaisesRegex(RepairError, "Choose a repair"):
                        app_worker.app_plan(dict(recipe=recipe), media, media.streams[0], Fraction(0))
                    continue
                plan = app_worker.app_plan(dict(recipe=recipe), media, media.streams[0], Fraction(0))
                self.assertEqual((plan.restore, plan.auto_eq, plan.balance), (restore, eq, balance))
                self.assertEqual(plan.sample_rate, 44100 if restore else 96000)

    def test_balance_only_preview_and_export_with_reference_and_finished_playback(self):
        for rate in (48000, 96000):
            with self.subTest(rate=rate):
                case = self.root / str(rate)
                case.mkdir()
                path = case / "show.mov"
                # Broadband shared stereo audio makes the out-of-passage reference useful.
                rng = np.random.default_rng(902)
                sound = rng.normal(0, 0.08, rate * 9)
                wav = case / "input.wav"
                sf.write(wav, np.stack([sound * 1.26, sound], axis=1), rate, subtype="FLOAT")
                subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i",
                                "testsrc2=s=32x32:r=4:d=9", "-i", str(wav), "-c:v", "mpeg4",
                                "-c:a", "pcm_s24le", str(path)], check=True)
                inspection = self.request("inspect", dict(source=str(path)))[-1]["inspection"]
                self.assertIsNone(inspection["videoIssue"])
                cache = case / "preview"
                cache.mkdir()
                selected = dict(source=str(path), identity=inspection["identity"],
                                stream=inspection["tracks"][0]["index"],
                                recipe=dict(restore=False, autoEQ=False, balance=True),
                                reference=dict(start=app_worker.time(Fraction(0)),
                                               duration=app_worker.time(Fraction(4))))
                interval = dict(start=app_worker.time(Fraction(5)), duration=app_worker.time(Fraction(3)))
                preview = self.request("preview", dict(selected, cache=str(cache), passage=interval))
                self.assertLess([item["event"] for item in preview].index("original"),
                                [item["event"] for item in preview].index("preview"))
                self.assertEqual(sf.info(cache / "preview.wav").frames, 3 * rate)
                self.assertEqual(preview[-1]["stages"]["restore"], "off")
                self.assertTrue(preview[-1]["stages"]["balanceReferenceUsed"])
                attempt = case / "attempt"
                attempt.mkdir()
                media_hash = app_worker.file_digest(path)
                collision = case / "show.balance.mkv"
                collision.write_text("existing")
                result = self.request("export", dict(selected, delivery="mkv", job="show",
                                                     journal=str(attempt / "publication.json")))[-1]["receipt"]
                self.assertEqual((result["rate"], result["frames"]), (rate, 9 * rate))
                self.assertGreater(result["runStats"]["elapsedSeconds"], 0)
                self.assertGreater(result["runStats"]["peakWorkerRSSBytes"], 0)
                self.assertTrue(result["aligned"])
                self.assertEqual(Path(result["path"]).name, "show.balance-2.mkv")
                self.assertEqual(collision.read_text(), "existing")
                self.assertEqual(app_worker.file_digest(path), media_hash)
                restored = json.loads((attempt / "publication.json").read_text())
                recovered = self.request("recover", dict(job="show", attempt=restored["attempt"],
                                                         journal=str(attempt / "publication.json")))[-1]
                self.assertEqual(recovered["receipt"], result)
                playback = case / "playback"
                playback.mkdir()
                final = self.request("listen", dict(selected, receipt=recovered["receipt"], cache=str(playback),
                                                   passage=interval, measure=True))[-1]
                self.assertTrue(final["aligned"])
                self.assertEqual(final["original"]["frames"], final["candidate"]["frames"])
                self.assertEqual(final["candidate"]["frames"], 3 * rate)

    def test_post_link_recovery_requires_file_identity_and_digest(self):
        scratch = self.root / ".audio-repair-work"
        scratch.mkdir()
        staged = scratch / "staged.flac"
        staged.write_bytes(b"verified bytes")
        wrong = self.root / "show.balance.flac"
        wrong.write_bytes(b"existing")
        actual = self.root / "show.balance-2.flac"
        os.link(staged, actual)
        path = self.root / "publication.json"
        receipt = dict(path=str(actual), identity=app_worker.identity(staged), sha256=app_worker.file_digest(staged),
                       runStats=dict(elapsedSeconds=5.5, peakWorkerRSSBytes=123456))
        app_worker.atomic_json(path, dict(job="job", attempt="attempt", method="link", staged=str(staged),
                                         scratch=str(scratch), receipt=receipt))
        recovered = self.request("recover", dict(journal=str(path), job="job", attempt="attempt"))
        self.assertEqual(recovered[-1]["receipt"], receipt)
        self.assertFalse(staged.exists())
        self.assertEqual(wrong.read_bytes(), b"existing")
        actual.unlink()
        actual.write_bytes(b"different")
        with self.assertRaisesRegex(RepairError, "could not be verified"):
            app_worker.recover(dict(journal=str(path), job="job", attempt="attempt"), lambda *_, **__: None)
