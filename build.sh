#!/usr/bin/env bash
# build.sh — build or repackage the Aurora player bundle.
#
# Usage:  ./build.sh [debug|release]
#   debug (default): builds with the Swift debug toolchain settings.
#   release:         optimised build.
set -euo pipefail

cd "$(dirname "$0")"

CONFIG="${1:-debug}"
swift build -c "$CONFIG"

APP="build/Aurora.app"
rm -rf "$APP"
mkdir -p build/Aurora.app/Contents/MacOS
mkdir -p build/Aurora.app/Contents/Resources

# Copy the executable into the bundle.
cp ".build/$CONFIG/Aurora" "build/Aurora.app/Contents/MacOS/Aurora"

# Bundle property list (includes CFBundleIconFile = AppIcon).
cp Resources/Info.plist "build/Aurora.app/Contents/Info.plist"

# Optional icon (ignore the failure when no icon is present yet).
if [ -f Resources/AppIcon.icns ]; then
    cp Resources/AppIcon.icns "build/Aurora.app/Contents/Resources/AppIcon.icns"
fi

# Code-sign the bundle (self-sign for local use).
codesign --force --deep --sign - "build/Aurora.app"

echo "Built build/Aurora.app (config=$CONFIG)"
