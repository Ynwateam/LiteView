#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir -p build
work=$(mktemp -d "$PWD/build/steady.XXXXXX")
bench="$PWD/experiments/motion"
echo "Output directory $work"
mkdir -p "$work/reference" "$work/suite/build"
git show b85a515:src/Screen.m > "$work/reference/Screen.m"
for tag in base steady; do
  inc=src
  if [[ "$tag" == base ]]; then inc="$work/reference"; fi
  xcrun clang -O3 -fobjc-arc -I "$inc" -I src -I/opt/homebrew/opt/libusb/include/libusb-1.0 -I/opt/homebrew/opt/ffmpeg/include "$bench/frames.m" src/{H264,Stream,AVCSoftware}.m /opt/homebrew/opt/libusb/lib/libusb-1.0.0.dylib -framework Cocoa -framework AVFoundation -framework Metal -framework MetalFX -framework VideoToolbox -framework QuartzCore -framework CoreImage -framework CoreMedia -framework CoreVideo -o "$work/$tag"
  xcrun clang -O3 -fobjc-arc -I "$inc" -I src -I/opt/homebrew/opt/libusb/include/libusb-1.0 -I/opt/homebrew/opt/ffmpeg/include "$bench/../steady/read.m" src/{H264,Stream,AVCSoftware}.m /opt/homebrew/opt/libusb/lib/libusb-1.0.0.dylib -framework Cocoa -framework AVFoundation -framework Metal -framework MetalFX -framework VideoToolbox -framework QuartzCore -framework CoreImage -framework CoreMedia -framework CoreVideo -o "$work/suite/$tag"
done
root="$PWD"
cd "$work"
python3 "$bench/bake.py" fuji city canyon
tests="$bench/../steady"
python3 "$tests/compare.py" | tee results.txt
python3 "$tests/stress.py"
python3 "$bench/../canopy/sequence.py" grove dusk canyon
mkdir -p wires
for clip in sight hud slats grove dusk canyon foreground skyline tower; do
  input="$root/resources/$clip.lv"
  case "$clip" in
    skyline|tower|canyon|grove|dusk) input="build/$clip.lv" ;;
  esac
  for tag in base steady; do
    for stride in 1 2 3; do
      if [[ "$tag" = steady && "$stride" = 1 ]]; then continue; fi
      out="suite/build/$tag-$clip-$stride"
      "./suite/$tag" "$input" "$stride" "$out.rgb" 2>"$out.log"
      if [[ "$clip" = skyline || "$clip" = tower ]]; then
        out="wires/$tag-$clip-$stride"
        LV_WIRES=1 "./suite/$tag" "$input" "$stride" "$out.rgb" 2>"$out.log"
      fi
    done
  done
  python3 "$tests/pixels.py" steady "$clip"
  python3 "$tests/stats.py" "$clip" base steady | tee -a demo-results.txt
  case "$clip" in
    grove|dusk|canyon) python3 "$tests/masks.py" "$clip" base steady | tee -a masks.txt ;;
  esac
  if [[ "$clip" != skyline && "$clip" != tower ]]; then
    rm -- "suite/build/base-$clip-"{1,2,3}.rgb "suite/build/steady-$clip-"{2,3}.rgb
  fi
done
python3 "$tests/pairs.py" steady | tee pairs.txt
python3 "$tests/features.py" base steady | tee features.txt
python3 "$tests/gate.py" steady demo-results.txt -all-
