#!/bin/bash
# Builds "SABRO.app" (SABRO — Sample/Audio Browser) next to this script. Needs Xcode or Command Line Tools (xcode-select --install).
set -e
cd "$(dirname "$0")"
APP="SABRO.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -swift-version 5 main.swift -o "$APP/Contents/MacOS/SABRO" \
  -framework AppKit -framework AVFoundation -framework AudioToolbox
cp Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
echo "Built: $(pwd)/$APP"
