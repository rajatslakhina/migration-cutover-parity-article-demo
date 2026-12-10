#!/usr/bin/env bash
# Clean build with warnings as errors, the test suite, and the Simulator run, with
# commands echoed (set -x, also inside the Simulator script) and toolchain versions
# printed. Output is what the README's "Verification status" section reports.
set -euo pipefail
cd "$(dirname "$0")/.."
set -x
xcodebuild -version
swift --version
sw_vers
rm -rf .build
swift build -Xswiftc -warnings-as-errors
swift build --build-tests -Xswiftc -warnings-as-errors
swift test --no-parallel
bash -x Scripts/simulator-run.sh Debug
