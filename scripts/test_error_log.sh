#!/bin/bash
# The local error log (docs/ERROR-LOG.md): redaction against tests/fixtures/error_log/ (shared with
# Android's :core:test), the readable report, retention with a virtual clock, size caps and file modes.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/feature-tests
swiftc -parse-as-library -module-cache-path "$PWD/.build/module-cache" \
  Sources/Recorder/ErrorLog.swift tests/ErrorLogTests.swift \
  -o .build/feature-tests/error-log-tests
.build/feature-tests/error-log-tests
