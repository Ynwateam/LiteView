# Steady · FrameGen 3.0, build 3008

Run `bash experiments/steady/run.sh` from the Mac checkout containing commit `b85a515`. Dependencies include Apple clang, a working Metal session, Homebrew FFmpeg and libusb under /opt/homebrew, Python 3.10+, NumPy, SciPy, Pillow and macOS Arial Bold. Results go to a fresh directory under build. Leave several GB free for fixtures. Keep the final score files and logs. The large RGB crops can be regenerated.

## What is compared

The harness runs the real Metal path with deterministic PTS, using every second or third input to synthesize the missing frames. The offline GPU time estimate passed to scheduling is zero so that adaptive skipping cannot hide a failure. Window playback is a separate measurement. The score is on 8-bit RGB after the renderer, before display compositing.

- Nine LV01 fixtures, each 90 frames at 60 Hz. Each scene yields 44 missing frames at stride 2 and 58 at stride 3, with no extrapolation beyond the final pair. The central 960×800 crop is measured against a stride-1 Motion run. The two tolerance scores count pixels where **all three** channel errors are at most 10 or 20 levels. The paired resampling unit is a whole scene. The confidence interval describes this suite only.
- On grove, dusk and canyon the renderer also saves a background plate and foreground mask. The interior excludes a four-pixel boundary. Count a leak if the reference and background differ by at least 40 levels, the interpolation misses by more than 30 and it is closer to the background. The denominator counts distinguishable pixels only. Thin structures use their own mask. This is a colour-based proxy.
- Skyline and tower exercise narrow curved wires, reticle, subtitles and direction changes. Wire loss means local contrast falls below 45% of a visible reference segment. Search within two pixels of the analytic curve. Reticle and subtitle coordinates are used only by the external scorer.
- Three separate 1080p pans use an independent procedural reference. The scorer compares 540 synthetic views and checks the matching original centre crops for equality. Contrast flicker measures changes in the error of local green-channel gradients against the reference. The pan and gameplay scores use different crops and must be reported separately.

## Acceptance

The gate has 158 individual limits. Tolerances are fixed engineering margins in gate.py. They are separate from the confidence interval and do not bound GPU time. A failure exits nonzero. No tolerance was relaxed to accept the foreground test. For timing, alternate the baseline and client in ABBA order, running each with `--autotest <unique.json> --replay900 resources/grove.lv --quick` and `--autotest <unique.json> --replay720 resources/dusk.lv --demo20 --quick`. Use the full-run meanFps, original and generated counts, gaps, discardedFG and runP50Ms, not the last two seconds.
