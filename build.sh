#!/bin/zsh
# Builds Vinyl.app.
#   ./build.sh             native build            -> build/Vinyl.app
#   ./build.sh install     native build, then copy to /Applications and launch
#   ./build.sh universal   Apple Silicon + Intel   -> build/Vinyl.app (used for releases)
# Set VINYL_BUILD_DIR to place the signed app outside a synced workspace.
set -euo pipefail
cd "${0:A:h}"
MODE="${1:-}"
BUILD_DIR="${VINYL_BUILD_DIR:-$PWD/build}"
BUILD_DIR="${BUILD_DIR:A}"

# Command Line Tools 27 ships a macOS 27 SDK whose SwiftUI @State macro plugin
# is only in full Xcode. Its bundled macOS 26 SDK still uses the property wrapper.
SWIFT_BUILD_OPTIONS=()
DEVELOPER_PATH="$(xcode-select -p)"
if [[ "$DEVELOPER_PATH" == */CommandLineTools && -z "${SDKROOT:-}" ]]; then
  SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version)"
  COMPAT_SDK="$DEVELOPER_PATH/SDKs/MacOSX26.sdk"
  if (( ${SDK_VERSION%%.*} >= 27 )) && [[ -d "$COMPAT_SDK" && ! -f "$DEVELOPER_PATH/usr/lib/swift/host/plugins/libSwiftUIMacros.dylib" ]]; then
    SWIFT_BUILD_OPTIONS=(--build-system native --sdk "$COMPAT_SDK")
  fi
fi

if [[ "$MODE" == "universal" ]]; then
  swift build -c release "${SWIFT_BUILD_OPTIONS[@]}" --triple arm64-apple-macosx14.0
  swift build -c release "${SWIFT_BUILD_OPTIONS[@]}" --triple x86_64-apple-macosx14.0
  ARM_BIN="$(swift build -c release "${SWIFT_BUILD_OPTIONS[@]}" --triple arm64-apple-macosx14.0 --show-bin-path)"
  INTEL_BIN="$(swift build -c release "${SWIFT_BUILD_OPTIONS[@]}" --triple x86_64-apple-macosx14.0 --show-bin-path)"
  mkdir -p "$BUILD_DIR"
  lipo -create "$ARM_BIN/Vinyl" "$INTEL_BIN/Vinyl" -output "$BUILD_DIR/Vinyl-bin"
  TOOL="$ARM_BIN/Vinyl"
  [[ "$(uname -m)" == "x86_64" ]] && TOOL="$INTEL_BIN/Vinyl"
else
  swift build -c release "${SWIFT_BUILD_OPTIONS[@]}"
  BIN="$(swift build -c release "${SWIFT_BUILD_OPTIONS[@]}" --show-bin-path)"
  TOOL="$BIN/Vinyl"
  mkdir -p "$BUILD_DIR"
  cp "$TOOL" "$BUILD_DIR/Vinyl-bin"
fi

APP="$BUILD_DIR/Vinyl.app"
ICONSET="$BUILD_DIR/AppIcon.iconset"
rm -rf "$APP" "$ICONSET"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
mv "$BUILD_DIR/Vinyl-bin" "$APP/Contents/MacOS/Vinyl"
cp Resources/Info.plist "$APP/Contents/Info.plist"

# Now Playing helper: loaded into /usr/bin/perl, see Helper/NowPlayingAdapter.m.
clang -dynamiclib -fobjc-arc -O2 -arch arm64 -arch x86_64 -mmacosx-version-min=14.0 \
  -framework Foundation -framework AppKit \
  Helper/NowPlayingAdapter.m -o "$APP/Contents/Frameworks/libVinylNowPlaying.dylib"
cp Helper/run-adapter.pl "$APP/Contents/Resources/run-adapter.pl"
codesign --force --sign - "$APP/Contents/Frameworks/libVinylNowPlaying.dylib"

"$TOOL" --render-icon "$ICONSET"
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

codesign --force --sign - "$APP"
echo "Built $APP"

if [[ "$MODE" == "install" ]]; then
  pkill -x Vinyl 2>/dev/null && sleep 1 || true
  rm -rf /Applications/Vinyl.app
  cp -R "$APP" /Applications/Vinyl.app
  open /Applications/Vinyl.app
  echo "Installed to /Applications/Vinyl.app"
fi
