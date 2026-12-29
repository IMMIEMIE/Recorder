#!/bin/bash
# Build the pinned MLX sources for the application's macOS 14 deployment target.
set -euo pipefail
cd "$(dirname "$0")/.."
source_file=".build/checkouts/mlx-swift/Source/MLX/Logging.swift"
if [[ ! -f "$source_file" ]]; then
  swift package resolve
fi

# Xcode 27.3 marks Logger.isEnabled(type:) as macOS 26.4+. Guard MLX 0.32.2's
# optional fast path via a compiler overlay, leaving SwiftPM's checkout untouched.
overlay="$PWD/.build/mlx-compat/overlay.json"
python3 - "$source_file" "$overlay" <<'PY'
import json
import sys
from pathlib import Path

source, overlay = (Path(arg).resolve() for arg in sys.argv[1:])
text = source.read_text()
old = 'if logger.isEnabled(type: level) {'
if text.count(old) != 1:
    raise SystemExit("Recheck the MLX Logger compatibility overlay after changing mlx-swift.")
patched = text.replace(old, 'if #available(macOS 26.4, *), !logger.isEnabled(type: level) { return }\n            do {')
overlay.parent.mkdir(parents=True, exist_ok=True)
replacement = overlay.with_name("Logging.swift")
mapping = {"version": 0, "use-external-names": False, "roots": [
    {"type": "file", "name": str(source), "external-contents": str(replacement)}
]}
for path, content in [(replacement, patched), (overlay, json.dumps(mapping))]:
    if not path.exists() or path.read_text() != content:
        path.write_text(content)
PY
swift build --build-system native -c release --disable-sandbox --product "$1" \
  -Xswiftc -vfsoverlay -Xswiftc "$overlay"
