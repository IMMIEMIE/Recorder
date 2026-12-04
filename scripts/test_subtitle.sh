#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export CLANG_MODULE_CACHE_PATH="$PWD/.build/clang-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build/module-cache"
mkdir -p .build/feature-tests
swiftc -parse-as-library -module-cache-path "$PWD/.build/module-cache" \
  Sources/Recorder/SubtitleCore.swift tests/SubtitleTests.swift \
  -o .build/feature-tests/subtitle-tests
.build/feature-tests/subtitle-tests
