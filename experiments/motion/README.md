# Camera pan benchmark

Use the [Canopy test environment](../canopy/README.md) on an Apple Silicon Mac with the standard Hiragino Sans GB system font. Run `bash experiments/motion/run.sh` from the repository root.

The runner creates a new scratch directory, renders the procedural scenes, builds two Metal clients and feeds each the same 181 LV01 frames per scene. It reads RGB through a pipe, checks all sampled originals for equality and scores only the 180 intermediate frames. No clean image, mask or motion vector is supplied to the renderer. The reference renderer is the published v3.0.0-canopy source. The timing override in the harness requests every insertion, so this measures image quality independently of playback pacing.

[Method and results](../../docs/benchmarks.md) · [Методика и результаты](../../docs/benchmarks.ru.md)
