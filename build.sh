#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
app=build/LiteView.app/Contents
usb="${LIBUSB_PREFIX:-/opt/homebrew/opt/libusb}"
ffmpeg="${FFMPEG_PREFIX:-/opt/homebrew/opt/ffmpeg}"
mkdir -p "$app"/{MacOS,Resources,Frameworks}
cp "$usb/lib/libusb-1.0.0.dylib" "$app/Frameworks/"
chmod u+w "$app/Frameworks/libusb-1.0.0.dylib"
install_name_tool -id @rpath/libusb-1.0.0.dylib "$app/Frameworks/libusb-1.0.0.dylib"
cp "$usb/COPYING" "$app/Resources/libusb-COPYING.txt"
cp resources/demo.lv resources/sight.lv resources/hud.lv resources/foreground.lv resources/slats.lv resources/grove.lv resources/dusk.lv "$app/Resources/"
cp resources/AppIcon.icns "$app/Resources/"
cp Info.plist "$app/"
xcrun clang -O2 -Wall -fobjc-arc -mmacosx-version-min=13.0 -arch arm64 src/*.m \
    -I"$usb/include/libusb-1.0" -I"$ffmpeg/include" -L"$app/Frameworks" "$app/Frameworks/libusb-1.0.0.dylib" \
    -Wl,-rpath,@executable_path/../Frameworks \
    -framework Cocoa -framework AVFoundation -framework Metal -framework MetalFX -framework VideoToolbox \
    -framework QuartzCore -framework CoreImage -framework CoreMedia -framework CoreVideo -framework ImageIO -framework UniformTypeIdentifiers \
    -framework GameController -framework CoreHaptics -framework Carbon \
    -o "$app/MacOS/LiteView"
codesign --force --sign - "$app/Frameworks/libusb-1.0.0.dylib"
codesign --force --sign - build/LiteView.app
