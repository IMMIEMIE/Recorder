import json
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import benchmark
from report import coverage, digest, distribution, score, write_report
from scenarios import FIXTURES, scenarios


class AcceptanceTests(unittest.TestCase):
    def test_normal_cannot_pass_by_dropping_all_audio(self):
        plan, = scenarios("android", "Q1-normal")
        trace = dict(name=plan["name"], peak=0, events=[])
        row = score(plan, trace, legacy=True)
        self.assertEqual(row["state"], "fail")
        self.assertIn(("missing", 101), row["problems"])
        self.assertEqual(row["metrics"]["play_pct"], 0)
        self.assertNotIn("play_p95_ms", row["metrics"])

    def test_backwards_and_late_block_precisely(self):
        plan, = scenarios("ios", "Q2-late")
        events = [[1100, "audio", 2], [1100, "start", 2], [20000, "audio", 1], [20000, "start", 1]]
        trace = dict(name=plan["name"], peak=0, events=events)
        row = score(plan, trace)
        self.assertEqual(row["state"], "fail")
        self.assertIn(("backwards", 1), row["problems"])
        self.assertIn(("late", 1), row["problems"])
        self.assertEqual(score(plan, trace, legacy=True)["state"], "pending")
        events.append([20001, "start", 1])
        self.assertEqual(score(plan, trace, legacy=True)["state"], "fail")

    def test_queue_and_duration_are_measured(self):
        plan, = scenarios("android", "Q1-burst")
        trace = dict(name=plan["name"], peak=3,
                     events=[[6800, "audio", 11], [6800, "start", 11], [6800, "finish", 11]])
        problems = score(plan, trace)["problems"]
        self.assertIn(("wrong_duration", 11), problems)
        self.assertIn(("overflow", 0), problems)
        self.assertIn(("missing", 12), problems)

    def test_coverage_and_stats(self):
        self.assertNotIn("play_pct", coverage([], [], {}))
        stats = coverage([1, 2, 3, 4], [1, 1], {2: "expired", 3: "no_audio", 4: "evicted"})
        self.assertEqual(stats["play_pct"], 25)
        self.assertEqual(stats["skip_pct"], 50)
        self.assertEqual(distribution("lag", range(1, 101))["lag_p95_ms"], 95)

    def test_unavailable_and_over_budget_never_connect(self):
        def forbidden(*_):
            self.fail("real provider requested")
        args = SimpleNamespace(platform="android", provider="qwen", mode="dialogue",
                               corpus="fast", repeats=2, allow_billing=False)
        with patch.dict("os.environ", {}, clear=True):
            for allowed, expected in [(False, "billing_not_enabled"), (True, "missing_credential")]:
                args.allow_billing = allowed
                rows = []
                self.assertTrue(benchmark.cloud(args, {}, rows, forbidden))
                self.assertEqual(rows[0]["state"], "pending")
                self.assertEqual(rows[0]["problems"][0][0], expected)
        args.repeats = 3
        with self.assertRaises(ValueError):
            benchmark.cloud(args, {}, [], forbidden)

    def test_aggregate_without_text_or_secret(self):
        manifest = dict(turns=[dict(start=50, end=500, source="road", target="zh", keyword="路")],
                        version=1, sha256="a" * 64)
        response = dict(model="m", rows=[dict(at=50, source="road", translation="道路", first=300, final=700)],
                        clips=[dict(at=50, lane=0, audio=780, play=900, interrupted=False)])
        metrics = benchmark.quality(manifest, response, "dialogue", True)
        self.assertEqual(metrics["wer_en"], 0)
        self.assertEqual(metrics["keyword_hit_pct"], 100)
        self.assertEqual(metrics["play_p95_ms"], 400)
        self.assertNotIn("road", json.dumps(metrics))
        response["clips"] = []
        args = SimpleNamespace(platform="android", provider="qwen", mode="dialogue",
                               corpus="fast", repeats=1, allow_billing=True)
        with patch.dict("os.environ", LIVETRANSLATE_API_KEY="synthetic-key"), \
                patch.object(benchmark.corpus, "load", return_value=(manifest, "mock.wav")):
            rows = []
            benchmark.cloud(args, {}, rows, lambda *_: response)
            self.assertEqual(rows[0]["state"], "fail")
            self.assertNotIn("synthetic-key", str(rows))

    def test_device_binding_and_missing_fields(self):
        with TemporaryDirectory() as tmp:
            package = Path(tmp) / "candidate.apk"
            package.write_bytes(b"fixture")
            log = json.loads((FIXTURES / "device.template.json").read_text())
            log.update(device_class="test", system_version="1", package_sha256=digest(package))
            log["checks"]["D"]["metrics"]["echo_loops"] = 1
            local = Path(tmp) / "log.json"
            local.write_text(json.dumps(log))
            args = SimpleNamespace(device_log=local, package=package, platform="android")
            results = []
            self.assertTrue(benchmark.device(args, {}, results))
            self.assertEqual(results[0]["state"], "pending")
            self.assertEqual(results[3]["state"], "fail")
            package.write_bytes(b"different")
            with self.assertRaises(ValueError):
                benchmark.device(args, {}, [])

    def test_deltas_require_same_conditions(self):
        def row(ms):
            return dict(case="test", state="pass", metrics={"lag": ms})

        with TemporaryDirectory() as tmp:
            out = Path(tmp)
            conditions = {"model": "first"}
            write_report(out, conditions, [row(250)], "replay")
            previous = out / "report.json"
            write_report(out, conditions, [row(240)], "replay", previous)
            self.assertEqual(json.loads(previous.read_text())["results"][0]["delta"], {"lag": -10})
            write_report(out, {"model": "other"}, [row(210)], "replay", previous)
            self.assertNotIn("delta", json.loads(previous.read_text())["results"][0])
