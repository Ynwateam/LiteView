#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir -p build
work=$(mktemp -d "$PWD/build/pan.XXXXXX")
bench="$PWD/experiments/motion"
echo "Output directory $work"
for tag in previous motion; do
  inc=src
  if [[ "$tag" == previous ]]; then inc=experiments/canopy/reference; fi
  xcrun clang -O3 -fobjc-arc -I "$inc" -I src -I/opt/homebrew/opt/libusb/include/libusb-1.0 -I/opt/homebrew/opt/ffmpeg/include "$bench/frames.m" src/{H264,Stream,AVCSoftware}.m /opt/homebrew/opt/libusb/lib/libusb-1.0.0.dylib -framework Cocoa -framework AVFoundation -framework Metal -framework MetalFX -framework VideoToolbox -framework QuartzCore -framework CoreImage -framework CoreMedia -framework CoreVideo -o "$work/$tag"
done
cd "$work"
python3 "$bench/bake.py" fuji city canyon
python3 "$bench/score.py" | tee results.txt
