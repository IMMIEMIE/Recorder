"""Compile shared capture timelines into transport events. All times are integer ms."""
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
FIXTURES = ROOT / "tests/acceptance"
SOURCES = {
    "A": ("今天下午在车站见面", "今天下午在车站见面", "See you at the station this afternoon"),
    "B": ("Please check the ticket", "请检查车票", "Please check the ticket"),
    "mixed": ("这个 API 的延迟太高了", "这个 API 的延迟太高了", "The API is too slow"),
    "unknown": ("42", "四十二", "forty-two"),
    "third": ("今日は駅で会いましょう", "今天在车站见", "See you at the station"),
}


def scenarios(platform, selected=None):
    plans = json.loads((FIXTURES / "scenarios.json").read_text())
    result = []
    for name, plan in plans.items():
        if selected and selected not in (name, name.split("-")[0]):
            continue
        if plan.get("platform", platform) != platform:
            continue
        series = plan.get("series", {})
        turns = []
        for i in range(series.get("count", 0)):
            start = i * series["interval"]
            turns.append(dict(start=start, end=start + 300, clip=series["clip"],
                              arrival=series.get("arrival", start + 300)))
        turns += plan["turns"]
        voice = plan.get("voice", True)
        events = plan.get("events", [])
        eligible = []
        for n, turn in enumerate(turns, 1):
            side = turn.get("side", "A")
            turn["words"] = SOURCES[side]
            turn["receiver"] = {"A": 1, "mixed": 1, "B": 0}.get(side, -1)
            turn.setdefault("clip", 200)
            finish = turn["end"]
            for lane in range(2):
                events.append([finish + lane * turn.get("laneGap", 0), "text", n, lane])
                if "finalAt" in turn:
                    events.append([turn["finalAt"], "final", n, lane])
            if voice and not turn.get("draft"):
                if turn["receiver"] >= 0:
                    eligible.append(n)
                for lane in range(2):
                    events.append([turn.get("arrival", finish), "clip", n, lane])
                    if turn.get("duplicate"):
                        events.append([turn.get("arrival", finish) + 50, "clip", n, lane])
        events.sort(key=lambda e: e[0])
        result.append(dict(name=name, voice=voice, turns=turns, events=events, eligible=eligible,
                           expect=eligible if plan["expect"] == "all" else plan["expect"]))
    if not result:
        raise ValueError("unknown scenario for this platform")
    return result
