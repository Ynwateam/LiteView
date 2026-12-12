# Reproduce the Canopy benchmark

[Results](../../docs/benchmarks.md) · [Результаты](../../docs/benchmarks.ru.md) · [Raw scores](results.txt)

Use an Apple Silicon Mac with a logged-in desktop, Metal, Xcode Command Line Tools, Homebrew under `/opt/homebrew`, Python 3 and several GB of temporary space. FFmpeg needs the libx264 encoder.

From the repository root run

```bash
brew install libusb ffmpeg
mkdir -p build
python3 -m venv build/bench-env
source build/bench-env/bin/activate
python3 -m pip install numpy scipy Pillow
bash experiments/canopy/run.sh
```

The runner prints the new output directory. Set `RUN` to that directory, then open the local comparison page.

```bash
RUN=build/bench.REPLACE_ME
ROOT="$PWD"
(cd "$RUN" && python3 "$ROOT/experiments/canopy/gallery.py")
open "$RUN/Comparison.html"
```

1. **Generate.** `sequence.py` creates three deterministic 90-frame scenes, encodes H.264, packs LV01, and retains masks and clean background plates for scoring. The player receives only LV01.
2. **Render.** `read.m` runs the actual renderer from `src/Screen.m` and the frozen Canopy 3.0 renderer from `reference/Screen.m` against the same decoded inputs. It requests every insertion and waits for Metal readback. This isolates image quality from live scheduling.
3. **Check.** The runner uses `cmp` on all three full-rate sequences. It checks the central 800 × 512 RGB readbacks. Strides of two and three produce 44 and 58 inserted frames respectively per scene. No extrapolation beyond the last complete pair.
4. **Score.** `score.py` writes per-frame counts and errors to `build/*.stats` inside the run directory and a summary to `metrics.txt`. Pool the numerator and denominator for leak rates. Average six scores for flicker. The last column of the Metal logs is GPU work time for a submission, not input-to-display latency.
5. **Inspect.** `gallery.py` embeds ten examples in an offline bilingual HTML file. It includes failures. Compare the surface, gaps and bars with the withheld image. Arrow keys move between examples.

Results may vary across devices, SDKs and encoder versions. Output directories contain large raw buffers. They are excluded from Git.
