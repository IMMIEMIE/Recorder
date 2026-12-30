#!/usr/bin/env python3
"""Run the same acceptance checks locally and in CI. Cloud access is opt-in."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

from report import digest, metadata, old_engine, score, write_report
from scenarios import FIXTURES, ROOT, scenarios

COMMAND = "python3 scripts/acceptance/run.py"


def replay(platform, request, temp):
    source, output = temp / "input.json", temp / "output.json"
    source.write_text(json.dumps(request))
    env = dict(os.environ, ACCEPTANCE_INPUT=str(source), ACCEPTANCE_OUTPUT=str(output))
    if platform == "ios":
        command = [sys.executable, "ios/Tests/run_engine_tests.py", "--acceptance", source, output]
    else:
        command = ["android/gradlew", "-p", "android", "-q", "--max-workers=2",
                   "-PcoreOnly=true", ":core:acceptanceReplay"]
        if env.get("GRADLE_OFFLINE") == "1":
            command.append("--offline")
    if "cloud" not in request:
        env.pop("LIVETRANSLATE_API_KEY", None)
    subprocess.run(command, env=env, cwd=ROOT, check=True, timeout=300)
    return json.loads(output.read_text())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("stage", choices=["offline", "cloud", "device"])
    parser.add_argument("--platform", choices=["android", "ios"], default="android")
    parser.add_argument("--scenario", help="Q1 … Q6 or an individual case, e.g. Q2-late")
    parser.add_argument("--strict", action="store_true", help="Never allow v0.9.5 known failures")
    parser.add_argument("--out", type=Path)
    parser.add_argument("--baseline", type=Path)
    parser.add_argument("--provider", choices=["qwen", "soniox"], default="qwen")
    parser.add_argument("--corpus", choices=["fast", "turns", "overlap"], default="fast")
    parser.add_argument("--repeats", type=int, choices=[1, 2], default=1)
    parser.add_argument("--mode", choices=["single", "dialogue"], default="dialogue")
    parser.add_argument("--allow-billing", action="store_true")
    parser.add_argument("--device-log", type=Path)
    parser.add_argument("--package", type=Path)
    args = parser.parse_args()
    stage, platform = args.stage, args.platform
    out = args.out or ROOT / ".build" / "acceptance" / stage / platform
    baseline = args.baseline or FIXTURES / "baselines" / stage / f"{platform}.json"
    results = []
    conditions = metadata(stage, platform)
    command = f"{COMMAND} {stage} --platform {platform}"
    incomplete = False
    package_hash = None
    try:
        if stage == "offline":
            command += " --scenario {case}" + (" --strict" if args.strict else "")
            plans = scenarios(platform, args.scenario)
            conditions.update(network="local", provider="mock", model="scripted",
                              corpus=digest(FIXTURES / "scenarios.json"), route="virtual", repeats=1)
            with tempfile.TemporaryDirectory() as directory:
                traces = replay(platform, {"cases": plans}, Path(directory))
                if len(plans) != len(traces):
                    raise ValueError("incomplete replay")
                for plan, trace in zip(plans, traces):
                    row = score(plan, trace, not args.strict and old_engine(platform, plan["name"]))
                    results.append(row)
                    if row["problems"]:
                        print(row["state"], row["case"], row["problems"])
        elif stage == "cloud":
            from benchmark import cloud
            command += f" --provider {args.provider} --mode {args.mode} --corpus {args.corpus} --repeats {args.repeats}"
            incomplete = cloud(args, conditions, results, replay)
        else:
            from benchmark import device
            command += " --package <candidate> --device-log <local-log.json>"
            if not args.package or not args.device_log:
                raise ValueError("missing package or log")
            package_hash = digest(args.package)
            incomplete = device(args, conditions, results)
    except (OSError, ValueError, TypeError, KeyError, IndexError, subprocess.SubprocessError, AssertionError) as exc:
        # Do not put the provider error, input paths or environment into public artifacts.
        results.append(dict(case="runner", state="fail", metrics={}, problems=[(type(exc).__name__, 0)]))
        print("Acceptance runner failed:", type(exc).__name__, file=sys.stderr)
        incomplete = True
    return write_report(out, conditions, results, command, baseline, package_hash) or (2 if incomplete else 0)


if __name__ == "__main__":
    sys.exit(main())
