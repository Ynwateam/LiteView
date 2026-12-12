#!/bin/bash
# Dependencies: Apple clang, local libusb and ffmpeg from Homebrew, numpy, scipy, Pillow.
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir -p build
work=$(mktemp -d "$PWD/build/bench.XXXXXX")
echo "Output directory $work"
for tag in previous canopy; do
  inc=src
  if [[ "$tag" == previous ]];then inc=experiments/canopy/reference;fi
  xcrun clang -O2 -fobjc-arc -I "$inc" -I src -I/opt/homebrew/opt/libusb/include/libusb-1.0 -I/opt/homebrew/opt/ffmpeg/include experiments/canopy/read.m src/{H264,Stream,AVCSoftware}.m /opt/homebrew/opt/libusb/lib/libusb-1.0.0.dylib -framework Cocoa -framework AVFoundation -framework Metal -framework MetalFX -framework VideoToolbox -framework QuartzCore -framework CoreImage -framework CoreMedia -framework CoreVideo -o "$work/$tag"
done
bench=$PWD/experiments/canopy
cd "$work"
mkdir build
python3 "$bench/sequence.py" grove dusk canyon
for clip in grove dusk canyon; do
  for tag in previous canopy; do
    for stride in 1 2 3; do
      out="build/$tag-$clip-$stride"
      "./$tag" "build/$clip.lv" "$stride" "$out.rgb" 2>"$out.log"
    done
  done
  cmp "build/previous-$clip-1.rgb" "build/canopy-$clip-1.rgb"
done
python3 "$bench/score.py" grove,dusk,canyon previous canopy | tee metrics.txt
