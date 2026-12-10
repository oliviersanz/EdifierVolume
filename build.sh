#!/bin/bash
# Builds Edifier Volume for Apple silicon and Intel Macs (macOS 13 or later).
#
#   ./build.sh          build, install into ~/Applications and launch the app
#   ./build.sh --zip    build and create dist/EdifierVolume.zip, ready to share
#
# Requires Apple's command line developer tools (xcode-select --install).
set -euo pipefail
cd "$(dirname "$0")"

APP=build/EdifierVolume.app
rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Info.plist "$APP/Contents/Info.plist"
cp -R Resources/*.lproj "$APP/Contents/Resources/"

for arch in arm64 x86_64; do
    swiftc -O -target "$arch-apple-macos13.0" main.swift -o "build/EdifierVolume-$arch"
done
lipo -create build/EdifierVolume-arm64 build/EdifierVolume-x86_64 -output "$APP/Contents/MacOS/EdifierVolume"
codesign -s - --force "$APP"

if [[ "${1:-}" == "--zip" ]]; then
    rm -rf dist
    mkdir -p dist/EdifierVolume
    cp -R "$APP" dist/EdifierVolume/
    cp README.txt dist/EdifierVolume/
    ditto -c -k --norsrc --noextattr --noacl --keepParent dist/EdifierVolume dist/EdifierVolume.zip
    rm -rf dist/EdifierVolume
    echo "Created: dist/EdifierVolume.zip"
    exit 0
fi

mkdir -p ~/Applications
pkill -x EdifierVolume 2>/dev/null && sleep 1 || true
rm -rf ~/Applications/EdifierVolume.app
cp -R "$APP" ~/Applications/
echo "Installed: ~/Applications/EdifierVolume.app"
open ~/Applications/EdifierVolume.app
