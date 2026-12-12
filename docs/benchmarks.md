# Canopy image quality

[Русский](benchmarks.ru.md) · [Run locally](../experiments/canopy/README.md) · [Raw scores](../experiments/canopy/results.txt) · [Download comparison gallery](https://github.com/Ynwateam/LiteView/releases/download/v3.0.0-canopy/LiteView-Canopy-Comparison.zip)

**Question.** When a camera moves behind a subject, how often does the interpolator put background texture inside that subject? Both builds receive the same input. Guard is the previous internal test renderer, included here for reproduction. It is a different baseline from the v1.2.1 stable client.

The test renders three procedural clips at 60 fps. It holds out one in two or two in three frames and compares **306 insertions** against those real source frames. All six runs use the central 800 × 512 area of the 1920 × 1080 Metal output. The original 60 fps crops match byte for byte across both builds. Canyon was first inspected after the initial candidate and was subsequently used to compare variants.

| Scene | Input | Interior leak % | Thin parts % | Contrast flicker ↓ | Contrast vs. reference ≈ 1 |
|---|---:|---:|---:|---:|---:|
| Forest | 30 | 0.138 → 0.119 | 17.15 → 16.77 | 19.23 → 14.19 | 0.893 → 0.925 |
| Forest | 20 | 0.926 → 0.294 | 19.12 → 18.12 | 13.17 → 10.45 | 0.900 → 0.958 |
| Dusk | 30 | 5.531 → 0.706 | 35.62 → 25.63 | 19.54 → 11.47 | 0.876 → 0.924 |
| Dusk | 20 | 5.966 → 1.132 | 30.22 → 25.62 | 15.93 → 12.32 | 0.855 → 0.933 |
| Canyon | 30 | 2.076 → 0.173 | 33.86 → 28.69 | 19.06 → 11.16 | 0.882 → 0.931 |
| Canyon | 20 | 1.566 → 0.275 | 37.11 → 34.42 | 14.60 → 11.22 | 0.864 → 0.936 |

## How to read the scores

**Interior leaks.** Erode the subject mask by four pixels. Keep pixels whose reference and unobstructed background differ by at least 40 levels on the most different RGB channel. Count a leak if the output error exceeds 30 levels and the output is closer to the hidden background. The masks and background plates are used only for scoring. Low-contrast errors can escape this test. The pooled interior rate went from **2.428% to 0.401%** (−83.5%). The separate thin-part rate went from **28.37% to 24.69%** (−12.9%).

**Flicker.** For each background-only 32 × 32 tile, compute mean absolute horizontal and vertical luma differences. Subtract the same measurement in the reference. Measure the absolute difference between each residual and the average of its two temporal neighbors. Divide by the mean reference contrast and multiply by 100. The six-run mean went from **16.92 to 11.80** (−30.3%). Equal-contrast texture replacements can escape this metric. Background error on the worst RGB channel rose from **17.64 to 18.02**.

## Separate checks

On an earlier 12-clip regression set with 528 insertions, mean absolute RGB error rose from 7.2705 to 7.5878 (+4.4%). In the four game clips alone the increase was 0.4%. Crosshair trails became slightly stronger in two tests. Thin wires, foliage, fast camera turns and text over motion remain useful failure cases. Only the three procedural fixtures above are part of the reproducible Canopy suite.

| Mac window playback · 16 s each | Output fps | Originals | Generated | Skipped | Interval gaps | Mac p50 / p95 |
|---|---:|---:|---:|---:|---:|---:|
| Forest · 1600 × 900 at 30 | 59.32 | 481 | 472 | 1 | 11 | 73.5 / 105 ms |
| Dusk · 1280 × 720 at 20 | 58.63 | 320 | 622 | 2 | 15 | 84.5 / 96.5 ms |

These are short local playback runs on Apple Silicon. They measure neither live USB performance nor end-to-end controller latency. A live Switch run is still pending.
