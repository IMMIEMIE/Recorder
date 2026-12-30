#!/usr/bin/env python3
"""Exercise the unmodified iOS Swift engine with local WebSocket fixtures. Run on a Mac with Xcode."""
import sys
import time
import subprocess
from pathlib import Path
from contextlib import ExitStack, contextmanager
from tempfile import TemporaryDirectory


HERE = Path(__file__).resolve().parent
APP = HERE.parent / "Shengjian"


@contextmanager
def server(name, tmp):
    filename = f"mock_{name}_server.py"
    fixture = HERE.parents[1] / "tests" / filename
    if not fixture.exists():
        # Older branches contain only the Qwen fixture. The other three offline fixtures
        # are snapshots of IMMIEMIE/Recorder tests/ at commit 97decdc.
        fixture = HERE / "Fixtures" / filename
    port = tmp / f"{name}.port"
    process = subprocess.Popen([sys.executable, str(fixture), str(port)])
    try:
        # This bounds fixture startup only. Engine deadlines are unchanged.
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            if process.poll() is not None:
                raise RuntimeError(f"{name} server exited before startup")
            value = port.read_text().strip() if port.exists() else ""
            if value.isdigit() and 1 <= int(value) <= 65535:
                print(f"Ready: {name}", flush=True)
                yield value
                return
            time.sleep(0.025)
        raise TimeoutError(f"Could not start {name} server (port file: {port.exists()}, chars: {len(value)})")
    finally:
        process.terminate()
        process.wait(timeout=5)


def main():
    with TemporaryDirectory(prefix="shengjian-engine-") as directory, ExitStack() as stack:
        tmp = Path(directory)
        replay = sys.argv[1:2] == ["--acceptance"]
        binary = tmp / ("AcceptanceReplay" if replay else "EngineSmoke")
        sources = ["AcceptanceReplay.swift"] if replay else ["EngineSmoke.swift", "SessionSmoke.swift"]
        flags = []
        if replay and "dialogueSettled" in (APP / "Engine/DialogueTurns.swift").read_text():
            flags.append("-DFRESH_DIALOGUE")
        subprocess.run([
            "xcrun", "--sdk", "macosx", "swiftc", "-swift-version", "5", "-DDEBUG",
            "-module-cache-path", str(tmp / "modules"), "-o", str(binary),
            str(APP / "Localization.swift"), *sorted(map(str, (APP / "Engine").glob("*.swift"))),
            *[str(APP / "History" / f"{name}.swift") for name in ("SessionRecord", "SessionExport", "SessionLibrary")],
            *[str(APP / "Audio" / f"{name}.swift") for name in (
                "RawAudioRecorder", "SessionAudioMerger", "SessionAudioRecovery", "SessionAudioTimeline",
            )],
            *flags, *[str(HERE / name) for name in sources],
        ], check=True)
        if replay:
            subprocess.run([str(binary), *sys.argv[2:]], timeout=90, check=True)
            return
        names = ["livetranslate", "gemini_live", "volc_ast", "soniox"]
        ports = [stack.enter_context(server(name, tmp)) for name in names]
        subprocess.run([str(binary), *ports], timeout=90, check=True)


if __name__ == "__main__":
    main()
