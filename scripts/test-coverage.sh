#!/usr/bin/env bash
# Runs the package tests (Tests/fynoTests) and prints line coverage for Sources/fyno.
# Usage: scripts/test-coverage.sh ["platform=iOS Simulator,name=iPhone 17"]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/.build/coverage"
DEST="${1:-}"
if [[ -z "$DEST" ]]; then
  SIM_ID=$(xcrun simctl list devices available | grep -m1 -E "iPhone" | grep -oE "[0-9A-F-]{36}")
  DEST="platform=iOS Simulator,id=$SIM_ID"
fi
rm -rf "$OUT" && mkdir -p "$OUT"

echo "==> Package tests"
(cd "$ROOT" && xcodebuild test -quiet -scheme fyno -destination "$DEST" \
  -derivedDataPath "$OUT/pkg" -enableCodeCoverage YES)

PROF=$(find "$OUT/pkg/Build/ProfileData" -name Coverage.profdata | head -1)
BIN=$(find "$OUT/pkg/Build/Products" -path "*PackageFrameworks/fyno.framework/fyno" | head -1)

echo "==> Line coverage (Sources/fyno)"
xcrun llvm-cov report -instr-profile "$PROF" "$BIN" 2>/dev/null \
  | grep "Sources/fyno/" | sed "s#.*Sources/fyno/##" \
  | awk '{printf "  %-28s %5d lines  %4d missed  %s\n",$1,$8,$9,$10; L+=$8; M+=$9}
         END {printf "  %-28s %5d lines  %4d missed  %.1f%%\n","TOTAL",L,M,100*(L-M)/L}'
