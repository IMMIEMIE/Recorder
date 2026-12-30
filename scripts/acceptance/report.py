"""Report only anonymous timing and counters. Never embed transcripts or process output."""
from collections import Counter
from hashlib import sha256
import json
import math
from pathlib import Path
import subprocess

from scenarios import ROOT


def digest(path):
    return sha256(Path(path).read_bytes()).hexdigest()


# Only the exact pre-#91 source AND exact observed symptoms may be classified as
# pending. New failures (including completely silent output) are always blocking.
V095 = {
    "android": ("android/core/src/main/kotlin/com/localrecorder/live/DialogueTranscript.kt",
                "d6a2b45e10061e5ff042e5f9399491cd3ea0e576375e826b67864bd3c52621ee"),
    "ios": ("ios/Shengjian/Engine/DialogueTurns.swift",
            "56fcd489acb8396ba87e05cda9080cddd198af7e67a97779b012a5e959036301"),
}
KNOWN = {
    "Q1-burst": (list(range(1, 13)), ["late"] * 11 + ["burst_overflow"]),
    "Q2-late": ([2, 1], ["late", "backwards", "unexpected"]),
    "Q2-boundary": ([1, 2, 3], ["late", "unexpected"]),
    "Q3-voice": ([2], ["waiting"]),
    "Q3-silent": ([], ["waiting", "waiting"]),
    "Q4-write": ([], ["missing"]),
    "Q4-timeout": ([1], ["missing"]),
    "Q5-duplex": ([1], ["speakerSilent"]),
}


def old_engine(platform, name):
    if name == "Q5-duplex":
        if platform != "android":
            return False
        source = ROOT / "android/core/src/main/kotlin/com/localrecorder/live/ConversationSession.kt"
        microphone = ROOT / "android/app/src/main/java/com/localrecorder/shengjian/MicrophoneSource.kt"
        return ("if (speaker.gate) ByteArray(pcm.size)" in source.read_text() and
                digest(microphone) == "ea78b4d4a2997d44945ad1fd60bd13e881908ef5174fb6ba541231f209289fa3")
    path, expected = V095[platform]
    return digest(ROOT / path) == expected


def distribution(prefix, values):
    result = {prefix + "_n": len(values)}
    if values:
        ordered = sorted(values)
        for pct in (50, 95, 100):
            key = "max" if pct == 100 else f"p{pct}"
            result[f"{prefix}_{key}_ms"] = ordered[math.ceil(len(values)*pct/100) - 1]
    return result


def coverage(eligible, played, reasons):
    started = set(eligible).intersection(played)
    counts = Counter(reasons.get(n, "unexplained") for n in set(eligible) - started)
    metrics = {"expected": len(eligible), "played": len(started)}
    for key in ("no_audio", "expired", "evicted", "superseded", "write_failed", "unexplained"):
        metrics[key] = counts[key]
    if eligible:
        metrics["play_pct"] = round(100 * len(started) / len(eligible), 2)
        skipped = counts["expired"] + counts["evicted"] + counts["superseded"]
        metrics["skip_pct"] = round(100 * skipped / len(eligible), 2)
    return metrics


def score(plan, trace, legacy=False):
    assert plan["name"] == trace["name"]
    name, turns, eligible = plan["name"], plan["turns"], plan["eligible"]
    starts, received, reasons, problems = [], {}, {}, []
    source_at, final_at, latencies = {}, {}, []
    events = sorted(trace["events"], key=lambda e: e[0])
    metrics = {"interrupted": 0, "not_eligible": len(turns) - len(eligible)}
    times = {}
    for ms, kind, n in events:
        if kind == "audio":
            if n > 0:
                received.setdefault(n, ms)
        elif kind in ("draft", "final"):
            source_at.setdefault(n, ms)
            if kind == "final":
                final_at[n] = ms
        elif kind == "start":
            if n not in eligible:
                problems.append(("wrong_direction", n))
                continue
            if n not in received or ms < received[n] or ms < turns[n - 1]["end"] + turns[n - 1].get("laneGap", 0):
                problems.append(("premature", n))
            delay = ms - turns[n - 1]["end"]
            latencies.append(delay)
            if delay > 5000:
                problems.append(("late", n))
            if n in starts:
                problems.append(("duplicate", n))
            elif starts and n < max(starts):
                problems.append(("backwards", n))
            starts.append(n)
            times[n] = ms
        elif kind == "finish":
            if n in times and ms - times[n] != turns[n-1]["clip"]:
                problems.append(("wrong_duration", n))
        elif kind == "writeFailed" and name == "Q4-write":
            reasons[n] = "write_failed"
        elif kind == "interrupt":
            metrics["interrupted"] += 1
            if name not in ("Q4-timeout", "Q5-duplex"):
                problems.append(("cut_off", n))
        elif kind == "resumed":
            metrics["recovery_ms"] = n - next(t for t, op, *_ in plan["events"] if op == "recover")
        else:
            problems.append((kind, n))

    for n in plan["expect"]:
        if n not in starts:
            problems.append(("missing", n))
    for n in eligible:
        if n not in received:
            reasons[n] = "no_audio"
        elif received[n] - turns[n - 1]["end"] > 5000:
            reasons[n] = "expired"
        elif any(k > n and t <= received[n] for k, t in times.items()):
            reasons[n] = "superseded"
        elif name == "Q1-burst" and n < 10:
            # In this fixture all non-expired clips arrive in a single burst.
            reasons[n] = "evicted"
    if name == "Q1-burst":
        if not {10, 11}.intersection(starts):
            problems.append(("lost_latest", 11))
        if len([n for n in starts if n <= 11]) > 3:
            problems.append(("burst_overflow", 0))
    else:
        for n in set(starts) - set(plan["expect"]):
            problems.append(("unexpected", n))
    if trace["peak"] is not None:
        metrics["max_pending"] = trace["peak"]
        if trace["peak"] > 2:
            problems.append(("overflow", 0))
    elif not legacy and name == "Q1-burst":
        problems.append(("no_queue_measurement", 0))
    metrics.update(coverage(eligible, starts, reasons))
    metrics.update(distribution("first", [t - turns[n-1]["start"] for n, t in source_at.items()]))
    metrics.update(distribution("final", [t - turns[n-1]["end"] for n, t in final_at.items()]))
    metrics.update(distribution("play", latencies))
    counts = Counter(kind for kind, _ in problems)
    metrics["uplink_silent"] = counts["speakerSilent"] + counts["silent"]
    for key in ("late", "backwards", "duplicate", "wrong_direction", "waiting", "silent", "missing"):
        metrics[key] = counts[key]
    state = "fail" if problems else "pass"
    if legacy and name in KNOWN:
        ids, symptoms = KNOWN[name]
        if ids == starts and Counter(symptoms) == counts:
            state = "pending"
    return dict(case=name, state=state, metrics=metrics, problems=problems, timeline=events)


def metadata(stage, platform, **conditions):
    return dict(stage=stage, platform=platform, **conditions)


def write_report(out, conditions, results, command, baseline=None, package_hash=None):
    out = Path(out)
    out.mkdir(parents=True, exist_ok=True)
    commit = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip()
    version = (ROOT / "VERSION").read_text().strip()
    previous = {}
    reference = "首次采样或条件不匹配"
    if baseline and baseline.is_file():
        prev = json.loads(baseline.read_text())
        if prev.get("conditions") == conditions and prev.get("schema") == 1:
            previous = {r["case"]: r["metrics"] for r in prev["results"] if r["state"] in ("pass", "pending") and r["metrics"]}
            reference = prev["commit"][:12]
    labels = {"pass": "通过", "fail": "失败", "pending": "待补测", "na": "不适用"}
    counts = Counter(result["state"] for result in results)
    summary = " · ".join(f"{label} {counts[key]}" for key, label in labels.items())
    lines = [f"# Recorder {version} · {commit[:12]}", "", summary, "",
             f"对照版本 {reference}", "", "`" + json.dumps(conditions, ensure_ascii=False) + "`", "",
             "| 场景 | 结果 | 开播 / 应播 | P95 开播耗时 | 异常及轮次 |",
             "|---|---|---|---|---|"]
    detail = []
    for row in results:
        case, values = row["case"], row["metrics"]
        if case in previous and row["state"] == "pass":
            old = previous[case]
            row["delta"] = {k: round(v - old[k], 3) for k, v in values.items() if k in old}
        issue = ", ".join(f"{key}({n})" for key, n in row.get("problems", []))
        ratio = f"{values['played']}/{values['expected']}" if values.get("expected") else "—"
        lag = str(values["play_p95_ms"]) + " ms" if "play_p95_ms" in values else "—"
        lines.append(f"| {case} | {labels[row['state']]} | {ratio} | {lag} | {issue} |")
        detail += ["", f"## {case}", "", "`" + command.replace("{case}", case) + "`", ""]
        if values:
            detail += ["| 指标 | 本次 | 与基线之差 |", "|---|---|---|"]
            for k, v in sorted(values.items()):
                detail.append(f"| {k} | {v} | {row.get('delta', {}).get(k, '—')} |")
    payload = dict(schema=1, version=version, commit=commit, conditions=conditions,
                   reference=reference, counts=dict(counts), rerun=command, results=results)
    if package_hash:
        payload["package_sha256"] = package_hash
        lines[2:2] = [f"SHA-256 {package_hash}", ""]
    (out / "report.json").write_text(json.dumps(payload, ensure_ascii=False, indent=2) + "\n")
    (out / "report.md").write_text("\n".join(lines + detail) + "\n")
    print(summary, out / "report.md")
    return int(counts["fail"] > 0)
