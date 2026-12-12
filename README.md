![LiteView · FrameGen 3.0 · USB, MetalFX and LiteView TSR](docs/assets/liteview.svg)

**English** · [Русский](README.ru.md)　 |　 [Download Canopy](https://github.com/Ynwateam/LiteView/releases/tag/v3.0.0-canopy) · [Stable release](https://github.com/Ynwateam/LiteView/releases/tag/v1.2.1) · [Benchmarks](docs/benchmarks.md) · [Build](docs/build.md)

# LiteView

Play your Nintendo Switch or Switch Lite on an Apple Silicon Mac over a USB data cable. LiteView carries video and stereo sound to the Mac and sends controller, keyboard and mouse input back to the console. It requires **Atmosphère** on the Switch. You can try the Mac renderer offline with the built-in demos.

| Get started | Download | What you need |
|---|---|---|
| **FrameGen 3.0 Canopy** · Mac preview | [Apple Silicon DMG](https://github.com/Ynwateam/LiteView/releases/download/v3.0.0-canopy/LiteView-v3.0.0-canopy-macOS-arm64.dmg) | macOS 26+ recommended for this build. Installs alongside LiteView. |
| **Switch modules and overlay** | [Switch SD kit · v1.2.1](https://github.com/Ynwateam/LiteView/releases/download/v1.2.1/LiteView-v1.2.1-Switch-SD.zip) | Required for live USB. Keep your existing v1.2.1 modules. |
| **Stable Mac client** | [v1.2.1 DMG](https://github.com/Ynwateam/LiteView/releases/download/v1.2.1/LiteView-v1.2.1-macOS-arm64.dmg) | Previous release for Apple Silicon, macOS 13+. |

## Try Canopy in a minute

1. Drag **LiteView FG 3.0 Hybrid Canopy** from the disk image to Applications. This preview is ad hoc signed and has no Apple notarization. [Verify the download](docs/build.md#verify-the-download) before opening it.
2. Select **Source → Demo · Dusk** and **Source → Demo input rate → 30 fps**. Press `5` to compare with frame generation off and on. Press `0` to see the rates.
3. Switch to **Forest** at **20 fps**. Watch the outline of the moving subject, the thin bars and the grass during direction changes. The demo rate setting only affects demos.

### What changes in a generated frame?

| Guard · previous test build | Canopy · same inputs | Reference · withheld frame |
|:---:|:---:|:---:|
| ![Foliage visible through the dark silhouette](docs/assets/dusk-guard-2.png) | ![Canopy preserves more of the dark surface](docs/assets/dusk-canopy-2.png) | ![The true position of the opening and the bars](docs/assets/dusk-guard-1.png) |

**Dusk, frame 83 · 30 → 60 fps.** Look at the upper part of the silhouette. Canopy rejects more of the background, but still loses detail in the opening. [Download ten offline comparisons](https://github.com/Ynwateam/LiteView/releases/download/v3.0.0-canopy/LiteView-Canopy-Comparison.zip) to inspect the full-size crops.

Across **306 synthesized frames** from three procedural scenes, the share of measurable interior pixels classified as background leaks fell from **2.43% to 0.40%**. The local contrast flicker score fell **30.3%**. Thin parts remain difficult. On an older 12-clip suite, mean RGB error increased **4.4%**. [Methods, timings and limitations →](docs/benchmarks.md)

## Two separate controls for clarity and motion

- **LiteView TSR** combines detail from successive frames when scaling up in Ultra M4. Find it under **View → Ultra · LiteView TSR (upscaling)**. Selecting it enables AA and switches off Apple Video SR. The MetalFX spatial pass remains part of the pipeline.
- **FrameGen 3.0 Hybrid** estimates camera and object motion, checks visibility and synthesizes intermediate views on the Mac. It can add up to two frames between inputs. Turn compensation, foreground protection, crosshair protection and latency priority are separate controls in **View**.
- **Read the HUD carefully.** A 30 fps input can produce about 60 displayed frames per second. The game still updates at the console rate. A 720p input scaled to 1080p is still a 720p stream.

## Set up live USB

1. Back up your SD card. Extract the **Switch SD kit**. On a Mac, mount the card in a reader or in Hekate under **USB Tools → SD Card**. Run `Install-to-Switch-SD.command` from the extracted kit. **Merge existing folders** if copying manually. Replacing the Atmosphère directory can remove other modules.
2. For a manual install, merge `atmosphere/` into the SD root and copy `LiteView.ovl` to `switch/.overlays/LiteView.ovl`. In Finder, `⌘⇧.` shows hidden folders. Eject the card before leaving USB storage mode.
3. Boot Atmosphère. In the LiteView Tesla overlay enable **Stream to Mac**. Connect a data-capable USB cable and choose **Source → USB** in one Mac client. Close the other viewer first if you have two builds open.

The existing console setup was tested on HOS 20.5. Canopy changes the Mac client only. Its release tests used local playback on a Mac. Live USB with this specific build still needs verification.

## Signal path

| Stage | Implementation |
|---|---|
| Switch | VI capture for games and HOME, Tesla compositing, VIC conversion, NVENC H.264 and 48 kHz stereo |
| USB | LV01 over bulk transfers, with input reports in the other direction |
| Mac | VideoToolbox decode, 16-bit Metal processing, SMAA, MetalFX, temporal reconstruction and sharpening |
| Controls | Remappable keyboard, mouse and gamepads, stick deadzones, motion and rumble on supported devices |
| Capture | PNG screenshots in `~/Pictures/LiteView` and MP4 recordings with audio in `~/Movies/LiteView` |

<details>
<summary><strong>Keyboard shortcuts and controller handoff</strong></summary>

| Shortcut | Action |
|---|---|
| `1` / `2` | Original / Ultra M4 |
| `3` / `4` / `5` | OLED colors / anti-aliasing / FrameGen |
| `0` | Statistics |
| `⌘⇧I` / `Esc` | Capture keyboard and mouse / release cursor |
| `⌘⇧U` / `⌘⇧H` | Return controls to Switch / HOME |
| `⌘S` / `⌘R` | Screenshot / toggle recording |
| `⌘M` / `⌃⌘F` | Mute / full screen |

A paired gamepad claims a slot on button or stick input. Use **Controls** to edit bindings or return control to the handheld.
</details>

<details>
<summary><strong>USB, JPEG fallback and troubleshooting</strong></summary>

- If the demo works but USB does not, check the cable and disable competing USB streaming in SysDVR.
- If the stream stays on JPEG, check both `atmosphere/contents/4200000000004C56` and `4200000000004c57` for `exefs.nsp` and `flags/boot2.flag`. Reboot after installation.
- Switch logs are in `config/liteview/diag.log` and `config/liteview/vi.log`. For visual bugs, include the scene, input rate, Mac model and which settings reproduce the issue. Remove personal data before sharing logs.
</details>

[Build from source](docs/build.md) · [Reproduce the benchmark](experiments/canopy/README.md) · [Report an issue](https://github.com/Ynwateam/LiteView/issues/new/choose)

Independent homebrew project. No affiliation with Nintendo or Apple.
