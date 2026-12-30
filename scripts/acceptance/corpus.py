"""Generate an original, versioned test corpus locally with the same macOS tools as the WAV probe."""
import argparse
from array import array
import json
from pathlib import Path
import subprocess
import tempfile
import wave

from report import digest
from scenarios import ROOT, FIXTURES

HOME = ROOT / ".build/acceptance/corpus"
RATE = 16_000
SIZE = RATE * 60


def synthesize(phrase, language, folder):
    voice, speed = ("Samantha", "275") if language == "en" else ("Tingting", "235")
    aiff, wav = folder / "voice.aiff", folder / "voice.wav"
    subprocess.run(["say", "-v", voice, "-r", speed, "-o", aiff, phrase], check=True, timeout=15)
    subprocess.run(["afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", aiff, wav],
                   check=True, timeout=15)
    with wave.open(str(wav)) as f:
        pcm = array("h", f.readframes(f.getnframes()))
    wav.unlink()
    aiff.unlink()
    # Preserve a 25 ms margin, but remove variable TTS head and tail silence.
    voiced = [i for i, value in enumerate(pcm) if abs(value) > 150]
    if not voiced:
        raise ValueError("empty synthesized utterance")
    return pcm[max(0, voiced[0] - 400):voiced[-1] + 401]


def build(name):
    HOME.mkdir(parents=True, exist_ok=True)
    phrases = json.loads((FIXTURES / "prompts.json").read_text())
    wav = HOME / (name + ".wav")
    pcm = array("h", [0]) * SIZE
    cache, turns = {}, []
    cursor = RATE // 4
    with tempfile.TemporaryDirectory() as temp:
        for n in range(120):
            speaker = 0 if name == "fast" else n % 2
            row = phrases[(n if name == "fast" else n // 2) % len(phrases)]
            source, keyword = row[2 * speaker:2 * speaker + 2]
            lang = "en" if speaker == 0 else "zh"
            if source not in cache:
                cache[source] = synthesize(source, lang, Path(temp))
            samples = cache[source]
            end = cursor + len(samples)
            if end > SIZE:
                break
            turns.append(dict(start=cursor // 16, end=end // 16, source=source, keyword=keyword,
                              language=lang, target="zh" if lang == "en" else "en"))
            for j, sample in enumerate(samples, cursor):
                pcm[j] += sample // 2
            gap = -420 if name == "overlap" and not speaker else 100
            cursor = end + gap * 16
    with wave.open(str(wav), "wb") as f:
        f.setparams((1, 2, RATE, 0, "NONE", "not compressed"))
        f.writeframes(pcm.tobytes())
    info = dict(version=1, corpus=name, origin="original-macos-say", sha256=digest(wav), turns=turns)
    wav.with_suffix(".json").write_text(json.dumps(info, ensure_ascii=False, indent=2) + "\n")
    print(name, len(turns), "turns", info["sha256"])


def load(name):
    wav = HOME / (name + ".wav")
    info = json.loads(wav.with_suffix(".json").read_text())
    with wave.open(str(wav)) as f:
        if (f.getnchannels(), f.getsampwidth(), f.getframerate(), f.getnframes()) != (1, 2, RATE, SIZE):
            raise ValueError("expected exactly 60 s of 16 kHz mono PCM16")
    if info["corpus"] != name or info["sha256"] != digest(wav) or not info["turns"]:
        raise ValueError("invalid fixture manifest")
    return info, wav


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("name", choices=("fast", "turns", "overlap"))
    parser.add_argument("--play", action="store_true", help="play on the external source Mac only")
    args = parser.parse_args()
    if args.play:
        import time
        _, audio = load(args.name)
        print("Start capture on the test phone. Playing in 3 seconds.", flush=True)
        time.sleep(3)
        subprocess.run(["afplay", audio], check=True)
        time.sleep(15)
        print("Observation complete. Stop capture.")
    else:
        build(args.name)
