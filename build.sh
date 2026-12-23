#!/bin/bash
# Builds SleepControl.app from Swift sources and installs it to ~/Applications.
# No Xcode project, no dependencies. Rerun after editing SleepControl.swift.
set -euo pipefail

SRC_DIR="$(cd "$(dirname "$0")" && pwd)"
APP="$SRC_DIR/build/SleepControl.app"
DEST="$HOME/Applications"

# swiftc otherwise targets the SDK's own OS version, which would refuse to launch on
# anything older than the machine that built it. Pin it, and ship both slices so the
# app runs on Intel Macs as well as Apple silicon.
DEPLOYMENT_TARGET=15.0
ARCHS="arm64 x86_64"

echo "==> Compiling (macOS $DEPLOYMENT_TARGET, $ARCHS)"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
SLICES=$(mktemp -d)
trap 'rm -rf "$SLICES"' EXIT
for arch in $ARCHS; do
    swiftc -O -parse-as-library \
        -target "${arch}-apple-macos${DEPLOYMENT_TARGET}" \
        -o "$SLICES/SleepControl-$arch" \
        "$SRC_DIR/SleepControl.swift" "$SRC_DIR/TimerProfile.swift"
done
lipo -create -output "$APP/Contents/MacOS/SleepControl" \
    $(for arch in $ARCHS; do echo "$SLICES/SleepControl-$arch"; done)

echo "==> Assembling bundle"
cp "$SRC_DIR/Info.plist" "$APP/Contents/Info.plist"
# Dock icon (.icns) plus the two menu bar template images.
for res in SleepControl.icns MenuBarZ.png MenuBarZSlash.png; do
    [ -f "$SRC_DIR/$res" ] && cp "$SRC_DIR/$res" "$APP/Contents/Resources/$res"
done

echo "==> Signing (ad-hoc)"
codesign --force --sign - "$APP"

# Package or test without quitting or replacing the installed copy.
if [[ "${1:-}" == "--build-only" ]]; then
    echo "==> Done: $APP"
    exit 0
fi

echo "==> Installing to $DEST"
mkdir -p "$DEST"
# Quit a running copy so the binary can be replaced cleanly.
pkill -f "SleepControl.app/Contents/MacOS/SleepControl" 2>/dev/null || true
rm -rf "$DEST/SleepControl.app"
cp -R "$APP" "$DEST/SleepControl.app"

# Drop the staging bundle: leaving it on disk registers a second app with the same
# bundle ID, and LaunchServices can then resolve the icon (or the login item) to it.
rm -rf "$SRC_DIR/build"

echo "==> Done: $DEST/SleepControl.app"
echo "    Launch with: open '$DEST/SleepControl.app'"
