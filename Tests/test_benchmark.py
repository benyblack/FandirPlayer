import base64
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch, Mock

from Benchmark.device import decode_result
from Benchmark.emby import movies
from Benchmark.interruption import check
from Scripts.benchmark import ENGINES, run, schedule
from Scripts.report import report, summarize


class BenchTests(unittest.TestCase):
    def test_device_console_ignores_unrelated_output(self):
        message = b'FPRESULT:' + base64.b64encode(b'{"status":"played"}')
        self.assertEqual(decode_result(b"warning\r\n\x1b[0m" + message + b"\r\n"), {"status": "played"})
        with self.assertRaises(RuntimeError):
            decode_result(b"noise " + message)

    def test_outage_requires_recovery(self):
        row = dict(status="stalled", motionMs=200, clockMs=150, observedMs=5200,
                   lastVideoMs=5160, lastClockMs=5190, longestClockGapMs=2100, rebuffers=1)
        check(row, 4)
        for key in ["lastVideoMs", "lastClockMs", "rebuffers", "longestClockGapMs"]:
            with self.assertRaises(ValueError):
                check(dict(row, **{key: 0}), 4)
        check(dict(row, status="played", rebuffers=0, longestClockGapMs=50), 1)
        with self.assertRaises(ValueError):
            check(row, 1)

    def test_order_balanced_across_inputs_and_rounds(self):
        plan = list(schedule(["a", "b", "c"], 3))
        self.assertEqual(len(plan), 27)
        for i in range(3):
            for src in "abc":
                self.assertEqual(sorted([e for _, s, e in plan if s == src][i::3]), sorted(ENGINES))
            for n in range(1, 4):
                self.assertEqual(sorted([e for r, _, e in plan if r == n][i::3]), sorted(ENGINES))

    def test_repeat_order_for_subset(self):
        plan = list(schedule(["a", "b", "c"], 3))
        subset = list(schedule(["b", "c"], 2, first=2, offset=1))
        self.assertEqual(subset, [x for x in plan if x[0] != 1 and x[1] != "a"])

    def test_first_round_and_repeats_are_separate(self):
        data = [dict(id="abc", name="News", format="hls", engine=e, status="played",
                     round=n, revision="a", tvOS="27", watch=5, timeout=10,
                     pictureMs=n * 100, motionMs=n * 100 + 50, clockMs=n * 100 + 100)
                for e in ENGINES for n in (1, 2)]
        html = report(data)
        self.assertIn("1/1 · 100 ms", html)
        self.assertIn("2 matched trials", html)
        self.assertIn("VLC · 150 ms", html)
        self.assertIn("2/2 · 150 ms", html)
        data[-1]["status"] = "timeout"
        self.assertIn("1/2 · 100 ms", report(data))

    def test_only_successes_used_for_timing(self):
        self.assertEqual(summarize([dict(status="failed", pictureMs=100),
                                    dict(status="played", pictureMs=300),
                                    dict(status="played", pictureMs=500)]), "2/3 · 400 ms")

    def test_report_validates_and_escapes(self):
        trials = [dict(id="abc", name="<script>alert(0)</script>", format="hls", engine=e,
                       status="timeout", round=1, revision="a", tvOS="27", watch=5, timeout=10)
                  for e in ENGINES]
        with self.assertRaises(ValueError):
            report(trials[:-1])
        with self.assertRaises(ValueError):
            report(trials + trials[:1])
        self.assertNotIn("<script>", report(trials))
        trials[0]["watch"] = 15
        with self.assertRaises(ValueError):
            report(trials)

    @patch("Benchmark.emby.build_opener")
    def test_original_media_only(self, opener):
        media = dict(Container="mkv", Id="123", MediaStreams=[])
        movie = dict(Id="5", Name="Demo", MediaSources=[media])
        def response():
            return io.BytesIO(json.dumps({"Items": [movie]}).encode())
        opener.return_value.open.side_effect = lambda *a, **k: response()
        key = Mock()
        key.read_text.return_value = "secret"
        row = movies("https://test.invalid/emby", key, ["Demo@mkv"])[0]
        self.assertIn("Static=true", row["url"])
        self.assertIn("MediaSourceId=123", row["url"])
        self.assertNotIn("secret", row["description"])
        movie["MediaSources"].append(media)
        with self.assertRaises(ValueError):
            movies("https://test.invalid/emby", key, ["Demo@mkv"])

    @patch("Scripts.benchmark.sim")
    def test_input_removed_on_launch_failure(self, sim):
        sim.side_effect = [RuntimeError(), None]
        with tempfile.TemporaryDirectory() as d:
            folder = Path(d)
            with self.assertRaises(RuntimeError):
                run("tv", folder, {"url": "https://test.invalid/?key=secret"}, "vlc", Mock(timeout=5, watch=2))
            self.assertEqual(list(folder.iterdir()), [])
            self.assertNotIn("secret", str(sim.call_args_list))
