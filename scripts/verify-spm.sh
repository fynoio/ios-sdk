#!/usr/bin/env bash
# Verifies the Swift Package Manager distribution of the Fyno iOS SDK:
# the package builds for iOS device and simulator.
# Suitable for CI on a macOS runner with Xcode 16+.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DD="${DERIVED_DATA:-$ROOT/.build/verify-dd}"

cd "$ROOT"
for dest in 'generic/platform=iOS' 'generic/platform=iOS Simulator'; do
  echo "==> Package: $dest"
  xcodebuild -quiet -scheme fyno -destination "$dest" -derivedDataPath "$DD" build
done

echo "✅ SPM verification passed"
