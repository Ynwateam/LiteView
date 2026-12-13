# FrameGen 3.0 · Steady 3008

[Русский](benchmarks.ru.md) · [Reproduce the tests](../experiments/steady/README.md) · [Per-scene scores](../experiments/steady/results/suite.txt) · [Playback runs](../experiments/steady/results/playback.txt)

## Steady compared with Motion

| Lower is better | Motion | Steady |
|---|---:|---:|
| Local contrast flicker across three pans, 540 insertions | 0.3283 | 0.1983 |
| Mean RGB error across nine scenes, 918 insertions | 9.096 | 9.077 |
| Longest detected gap in a wire | 10 px | 2 px |
| Background leakage inside moving subjects | 0.4009% | 0.3896% |
| Leakage on fine parts of moving subjects | 24.69% | 23.45% |

In local Mac replays Steady averaged 58.60 fps from 20 fps input and 59.29 fps from 30 fps input. Median time from client arrival to presentation of an original rose by about 4 ms. All 158 image quality checks passed. Thin details and moving outlines can still break up. Live USB remains unverified for this build.

The videos were captured on the preceding Steady iteration. All five measured scores for each of the 540 pan insertions matched in build 3008.

## Archive · Motion and Canopy

[Русский](benchmarks.ru.md) · [Run the pans](../experiments/motion/README.md) · [Raw scores](../experiments/motion/results.txt) · [Silhouette suite](../experiments/canopy/README.md)

## What happens between two frames?

A camera pan can move the roof, windows and pillars of a building together while the mountain behind it moves at another speed. Estimating each edge independently can make a window change width for a single frame. Motion tests several shifts across a small patch at output resolution. It checks the match at each pixel and leaves uncertain matches, text and stationary details to the existing renderer.

### Three pans · 30 → 60 fps

| Scene | Hold previous | Canopy | Motion | Reduction vs Canopy | Motion p95 |
|---|---:|---:|---:|---:|---:|
| Sunset | 5.031 | 1.836 | **1.590** | 13.4% | 1.735 |
| Neon | 7.926 | 2.673 | **2.234** | 16.4% | 2.439 |
| Sakura | 7.736 | 3.148 | **2.428** | 22.9% | 2.605 |

For each procedural scene, we give both Mac renderers the same 181 even frames in a 1920 × 1080 H.264 stream. We compare the 180 generated odd frames with independently drawn images at their actual timestamps. The score is mean absolute RGB error on a 0–255 scale, sampled every fourth pixel along each axis inside the central 1080 × 960 rectangle. Lower is better. The last column is the 95th percentile of per-frame error. The sampled originals matched byte for byte. Across 540 insertions the mean fell from 2.552 to 2.084 (18.4%). Both versions saw the same revised cable geometry. The baseline is the published v3.0.0-canopy renderer.

**Sakura windows.** For 77 visible intermediate frames, track five 200 × 24 strips with the tower. Compare each green channel sample to the mean of the two aligned originals. Mean deviation fell from 18.46 to 1.04 levels before video export. This measures local consistency. It cannot establish how accurately other games will interpolate.

### A second test · 20 and 30 fps

[Full scores](../experiments/canopy/results.txt) cover 306 insertions across Forest, Dusk and Canyon. The pooled share of detectable background leaks inside the subject remained **0.401%**. The same rate on thin parts was **24.69%** in both builds. Mean contrast flicker across six runs fell from 11.80 to 11.65. Mean worst-channel error over the scoring region rose from 14.56 to 14.62 (+0.38%). This suite measures a different kind of motion and uses a different error metric.

The mask is eroded by four pixels. We count a leak when foreground and background differ by at least 40 levels, the error exceeds 30 and the result is closer to the hidden background. Flicker compares temporal changes in local contrast against a full-rate render on 32 × 32 background tiles. Only the scorer sees the masks.

All tests used offline Metal playback with every insertion requested. Video exports use the same rendered frames for both panels at original timestamps. These results do not measure USB latency, sustained frame pacing, or game performance on the Switch.
