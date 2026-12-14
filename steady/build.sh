#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out="$PWD/build"
app="$out/Steady Audio.app"
binary="$app/Contents/MacOS/SteadyAudio"
assets="$app/Contents/Resources"
mkdir -p "$out" "$app/Contents/MacOS" "$assets/en.lproj" "$assets/ar.lproj"
plutil -lint Info.plist SteadyAudio.entitlements en.lproj/InfoPlist.strings ar.lproj/InfoPlist.strings
cp Info.plist "$app/Contents/Info.plist"
cp SteadyAudio.icns "$assets/SteadyAudio.icns"
for language in en ar; do
    cp "$language.lproj/InfoPlist.strings" "$assets/$language.lproj/InfoPlist.strings"
done
target="$(uname -m)-apple-macosx15.0"
xcrun clang -target "$target" -std=gnu17 -fobjc-arc -fvisibility=hidden -Wall -Wextra -O2 -c AudioBridge.m -o "$out/AudioBridge.o"
xcrun swiftc -swift-version 6 -target "$target" -O -whole-module-optimization -module-name SteadyAudio -import-objc-header AudioBridge.h ./*.swift "$out/AudioBridge.o" -framework Foundation -framework CoreAudio -framework AppKit -framework ServiceManagement -framework AudioToolbox -o "$binary"
codesign --force --sign - --timestamp=none --options runtime --entitlements SteadyAudio.entitlements "$app"
codesign --verify --deep --strict --verbose=2 "$app"
printf '%s\n' "$app"
