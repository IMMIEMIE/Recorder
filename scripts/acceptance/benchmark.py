"""Optional provider benchmark and strictly allow-listed device log importer."""
import json
import math
import os
from pathlib import Path
import re
import tempfile

import corpus
from report import coverage, digest, distribution

MAX_AUDIO_SECONDS = 300


def edits(expected, actual):
    """Word/character edit distance using a single previous row."""
    prev = list(range(len(actual) + 1))
    for i, left in enumerate(expected, 1):
        row = [i]
        for j, right in enumerate(actual, 1):
            row.append(min(row[-1]+1, prev[j]+1, prev[j-1] + (left != right)))
        prev = row
    return prev[-1]


def quality(manifest, sample, mode, voice):
    turns, rows = manifest["turns"], sample["rows"]
    if not rows or not any(r.get("final") is not None for r in rows):
        raise ValueError("no finalized translations")
    stats = {}
    # Keep missing and extra words when scoring a service that merges or splits turns.
    for name, pattern in [("wer_en", r"[a-z]+"), ("cer_zh", r"[\u3400-\u9fff]")]:
        ref = re.findall(pattern, " ".join(t["source"] for t in turns).lower())
        heard = re.findall(pattern, " ".join(r["source"] for r in rows).lower())
        if ref:
            stats[name] = round(edits(ref, heard) / len(ref), 4)

    def align(ms):
        if ms is None:
            return None
        i = min(range(len(turns)), key=lambda k: abs(turns[k]["start"] - ms))
        return i if turns[i]["start"] - 750 <= ms <= turns[i]["end"] + 250 else None

    aligned = [(align(r.get("at")), r) for r in rows]
    stats["unmatched_rows"] = sum(i is None for i, _ in aligned)
    hits = 0
    for i, turn in enumerate(turns):
        translations = " ".join(r["translation"].lower() for j, r in aligned if i == j)
        hits += turn["keyword"].lower() in translations
    stats["keyword_hit_pct"] = round(hits * 100 / len(turns), 2)
    for name, field in [("first", "start"), ("final", "end")]:
        stats.update(distribution(name, [r[name] - turns[i][field] for i, r in aligned
                                         if i is not None and name in r]))
    if not voice:
        return stats
    played, received, reasons = {}, {}, {}
    stats.update(interrupted=0, unmatched_audio=0, wrong_direction=0)
    for clip in sample["clips"]:
        i = align(clip.get("at"))
        if i is None:
            stats["unmatched_audio"] += 1
            continue
        if mode == "dialogue" and clip["lane"] != int(turns[i]["target"] == "en"):
            stats["wrong_direction"] += int("play" in clip)
            continue
        received.setdefault(i, clip["audio"])
        if "play" in clip:
            played.setdefault(i, clip["play"])
            stats["interrupted"] += int(clip["interrupted"])
    for i, t in enumerate(turns):
        if i not in received:
            reasons[i] = "no_audio"
        elif mode == "dialogue" and received[i] - t["end"] > 5000:
            reasons[i] = "expired"
        elif mode == "dialogue" and any(j > i and at <= received[i] for j, at in played.items()):
            reasons[i] = "superseded"
    stats.update(coverage(range(len(turns)), played, reasons))
    stats.update(distribution("arrival", [at - turns[i]["end"] for i, at in received.items()]))
    stats.update(distribution("play", [at - turns[i]["end"] for i, at in played.items()]))
    if "peak" in sample:
        stats["max_pending"] = sample["peak"]
    return stats


def cloud(args, conditions, results, replay):
    if args.platform != "android" or (args.mode == "single" and args.corpus != "fast"):
        raise ValueError("JVM single lane is English to Chinese only")
    seconds = 75 * (2 if args.mode == "dialogue" else 1) * args.repeats
    if args.repeats not in (1, 2) or seconds > MAX_AUDIO_SECONDS:
        raise ValueError("audio budget exceeded")
    print(f"Audio budget: {seconds} lane-seconds including observation time", flush=True)
    conditions.update(provider=args.provider, network="live", route="simulated-headphones", mode=args.mode,
                      repeats=args.repeats, corpus=args.corpus, audio_seconds=seconds, classifier="script-only")
    if not args.allow_billing or not os.getenv("LIVETRANSLATE_API_KEY", "").strip():
        reason = "billing_not_enabled" if not args.allow_billing else "missing_credential"
        results.append(dict(case="cloud", state="pending", metrics={}, problems=[(reason, 0)]))
        return True
    info, wav = corpus.load(args.corpus)
    conditions.update(sha256=info["sha256"], corpus_version=info["version"])
    request = dict(provider=args.provider, mode=args.mode, wav=str(wav), approved=True)
    for n in range(1, args.repeats + 1):
        with tempfile.TemporaryDirectory() as folder:
            sample = replay("android", {"cloud": request}, Path(folder))
        conditions["model"] = sample["model"]
        if "error" in sample:
            results.append(dict(case=f"run-{n}", state="fail", metrics={}, problems=[(sample["error"], 0)]))
            return True
        speech = args.provider == "qwen"
        stats = quality(info, sample, args.mode, speech)
        issues = []
        if speech and not stats["played"]:
            issues.append(("no_playback", 0))
        if stats.get("wrong_direction"):
            issues.append(("wrong_direction", stats["wrong_direction"]))
        results.append(dict(case=f"run-{n}", state="fail" if issues else "pass", metrics=stats, problems=issues))
        if not speech:
            results.append(dict(case=f"playback-{n}", state="na", metrics={}))
    return False


# No free-form notes, device IDs, service endpoints, key material or recordings go into reports.
CHECKS = {
    "A": ("recognition", "recording"),
    "B": ("both_captions", "waiting"),
    "C": ("order", "duplex"),
    "D": ("no_echo", "recording"),
    "E": ("recovery", "no_stale"),
    "F": ("interjection", "no_echo", "recording"),
    "route": ("wired", "bluetooth"),
    "system": ("system_audio", "mixed_audio"),
}
MEASURES = {"level_change_db", "recovery_ms", "interjections_lost", "unexpected_silence_ms",
            "backwards", "echo_loops", "waiting", "delay_ms", "jitter_ms"}
BLOCKING = {"interjections_lost", "unexpected_silence_ms", "backwards", "echo_loops", "waiting"}


def device(args, conditions, results):
    log = json.loads(args.device_log.read_text())
    for key in ("device_class", "system_version", "provider", "model", "corpus_version", "network_profile"):
        if not re.fullmatch(r"[\w.-]{1,48}", log[key]) or log[key].startswith("replace-"):
            raise ValueError("invalid device metadata")
        conditions[key] = log[key]
    if log["platform"] != args.platform or digest(args.package) != log["package_sha256"]:
        raise ValueError("package mismatch")
    for case, keys in CHECKS.items():
        if case == "system" and args.platform == "ios":
            results.append(dict(case=case, state="na", metrics={}))
            continue
        entry = log["checks"].get(case, {})
        stats = entry.get("metrics", {})
        if not all(k in MEASURES and type(v) in (int, float) and math.isfinite(v)
                   and (k == "level_change_db" or v >= 0) for k, v in stats.items()):
            raise ValueError("invalid measurement")
        issues = [(k, 0) for k in keys if entry.get(k) is False]
        issues += [(k, 0) for k in BLOCKING if stats.get(k, 0) > 0]
        done = all(entry.get(k) is True for k in keys)
        if case == "E":
            done &= {"delay_ms", "jitter_ms", "recovery_ms"} <= stats.keys()
        if case == "F":
            done &= "interjections_lost" in stats
        results.append(dict(case=case, state="fail" if issues else "pass" if done else "pending",
                            metrics=stats, problems=issues))
    return any(r["state"] == "pending" for r in results)
