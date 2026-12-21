#!/usr/bin/env bash
# Builds fyno.xcframework (iOS device arm64 + simulator arm64/x86_64) from the
# Swift package, with library evolution enabled so it works across Swift versions.
# Output: ./fyno.xcframework (replaced in place). Requires Xcode 16+.
#
# `xcodebuild archive` of an SPM library product only emits the binary, so the
# Swift module interface, generated ObjC header and module map are copied in
# from the build products before the xcframework is created.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MODULE="fyno"
WORK="$ROOT/.build/xcframework"
OUT="$ROOT/fyno.xcframework"

cd "$ROOT"
rm -rf "$WORK"
mkdir -p "$WORK"

# $1 destination, $2 name, $3 SDK (iphoneos | iphonesimulator)
build_slice() {
  local dest="$1" name="$2" sdk="$3"
  local dd="$WORK/dd-$name"
  local archive="$WORK/$name.xcarchive"

  echo "==> Archiving $MODULE for $dest"
  xcodebuild archive -quiet \
    -scheme "$MODULE" \
    -destination "$dest" \
    -archivePath "$archive" \
    -derivedDataPath "$dd" \
    SKIP_INSTALL=NO \
    BUILD_LIBRARY_FOR_DISTRIBUTION=YES \
    ONLY_ACTIVE_ARCH=NO

  local fw="$archive/Products/usr/local/lib/$MODULE.framework"
  local inter="$dd/Build/Intermediates.noindex/ArchiveIntermediates/$MODULE"
  local swiftmodule="$inter/BuildProductsPath/Release-$sdk/$MODULE.swiftmodule"
  local objc_header="$inter/IntermediateBuildFilesPath/GeneratedModuleMaps-$sdk/$MODULE-Swift.h"

  test -f "$fw/$MODULE" || { echo "Missing binary in $fw"; exit 1; }
  test -d "$swiftmodule" || { echo "Missing $swiftmodule"; exit 1; }
  test -f "$objc_header" || { echo "Missing $objc_header"; exit 1; }

  # Swift module: ship textual interfaces only (no compiler-version-locked .swiftmodule binaries).
  mkdir -p "$fw/Modules"
  rm -rf "$fw/Modules/$MODULE.swiftmodule"
  cp -R "$swiftmodule" "$fw/Modules/"
  find "$fw/Modules/$MODULE.swiftmodule" -name '*.swiftmodule' -type f -delete
  ls "$fw/Modules/$MODULE.swiftmodule/"*.swiftinterface >/dev/null

  # ObjC headers + module map.
  mkdir -p "$fw/Headers"
  cp "$objc_header" "$fw/Headers/"
  cat > "$fw/Headers/$MODULE.h" <<EOF
#import <Foundation/Foundation.h>
#import <$MODULE/$MODULE-Swift.h>
EOF
  cat > "$fw/Modules/module.modulemap" <<EOF
framework module $MODULE {
    umbrella header "$MODULE.h"
    export *
    module * { export * }
}
EOF
}

build_slice 'generic/platform=iOS' ios iphoneos
build_slice 'generic/platform=iOS Simulator' ios-simulator iphonesimulator

args=()
for name in ios ios-simulator; do
  args+=(-framework "$WORK/$name.xcarchive/Products/usr/local/lib/$MODULE.framework")
  dsym="$WORK/$name.xcarchive/dSYMs/$MODULE.framework.dSYM"
  [ -d "$dsym" ] && args+=(-debug-symbols "$dsym")
done

rm -rf "$OUT"
xcodebuild -create-xcframework "${args[@]}" -output "$OUT"

echo "✅ Built $OUT"
