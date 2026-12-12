[![LiteView · FrameGen 3.0 | Watch the 30 and 60 fps comparison](docs/assets/motion.jpg)](https://github.com/Ynwateam/LiteView/releases/download/v3.0.0-motion/LiteView-Canopy-Motion-Wide.mp4)

**English** · [Русский](README.ru.md)　 |　 [Download Motion](https://github.com/Ynwateam/LiteView/releases/tag/v3.0.0-motion) · [Stable release](https://github.com/Ynwateam/LiteView/releases/tag/v1.2.1) · [Benchmarks](docs/benchmarks.md) · [Build](docs/build.md)

# LiteView

Play your Nintendo Switch or Switch Lite on an Apple Silicon Mac over a USB data cable. LiteView carries video and stereo sound to the Mac and sends controller, keyboard and mouse input back to the console. It requires **Atmosphère** on the Switch. You can try the Mac renderer offline with the built-in demos.

| Get started | Download | What you need |
|---|---|---|
| **FrameGen 3.0 · Motion** · Mac preview | [Apple Silicon DMG](https://github.com/Ynwateam/LiteView/releases/download/v3.0.0-motion/LiteView-v3.0.0-motion-macOS-arm64.dmg) | macOS 26+ recommended for this build. Installs alongside LiteView. |
| **Switch modules and overlay** | [Switch SD kit · v1.2.1](https://github.com/Ynwateam/LiteView/releases/download/v1.2.1/LiteView-v1.2.1-Switch-SD.zip) | Required for live USB. Keep your existing v1.2.1 modules. |
| **Stable Mac client** | [v1.2.1 DMG](https://github.com/Ynwateam/LiteView/releases/download/v1.2.1/LiteView-v1.2.1-macOS-arm64.dmg) | Previous release for Apple Silicon, macOS 13+. |

## Try Motion in a minute

1. Drag **LiteView FG 3.0 Canopy Motion** from the disk image to Applications. This preview is ad hoc signed and has no Apple notarization. [Verify the download](docs/build.md#verify-the-download) before opening it.
2. Select **Source → Demo · Dusk** and **Source → Demo input rate → 30 fps**. Press `5` to compare with frame generation off and on. Press `0` to see the rates.
3. Switch to **Forest** at **20 fps**. Watch the outline of the moving subject, the thin bars and the grass during direction changes. The demo rate setting only affects demos.

## Three camera pans in 24 seconds

**[Watch in 1080p60](https://github.com/Ynwateam/LiteView/releases/download/v3.0.0-motion/LiteView-Canopy-Motion-Wide.mp4)　·　[Vertical video](https://github.com/Ynwateam/LiteView/releases/download/v3.0.0-motion/LiteView-Canopy-Motion-Telegram.mp4)　·　[How we tested](docs/benchmarks.md)**

Watch the cables between rooftops in **Neon**, the lookout tower in **Sunset** and the pagoda windows in **Sakura**. The left panel holds each original for two display intervals. The right panel fills the gap with a frame generated on the Mac. In portrait, the originals are on top. Each scene ends with a half-speed segment.

**Motion** checks whether neighboring details move together. When both frames support the same shift, the renderer moves those details as a unit. Across 540 intermediate frames from these three pans, mean color error fell **18.4%** relative to the first Canopy release. [Per-scene scores and separate silhouette tests](docs/benchmarks.md)

## Two separate controls for clarity and motion

- **LiteView TSR** combines detail from successive frames when scaling up in Ultra M4. Find it under **View → Ultra · LiteView TSR (upscaling)**. Selecting it enables AA and switches off Apple Video SR. The MetalFX spatial pass remains part of the pipeline.
- **FrameGen 3.0 Hybrid** estimates camera and object motion, checks visibility and synthesizes intermediate views on the Mac. It can add up to two frames between inputs. Turn compensation, foreground protection, crosshair protection and latency priority are separate controls in **View**.
- **Read the HUD carefully.** A 30 fps input can produce about 60 displayed frames per second. The game still updates at the console rate. A 720p input scaled to 1080p is still a 720p stream.

## Set up live USB

1. Back up your SD card. Extract the **Switch SD kit**. On a Mac, mount the card in a reader or in Hekate under **USB Tools → SD Card**. Run `Install-to-Switch-SD.command` from the extracted kit. **Merge existing folders** if copying manually. Replacing the Atmosphère directory can remove other modules.
2. For a manual install, merge `atmosphere/` into the SD root and copy `LiteView.ovl` to `switch/.overlays/LiteView.ovl`. In Finder, `⌘⇧.` shows hidden folders. Eject the card before leaving USB storage mode.
3. Boot Atmosphère. In the LiteView Tesla overlay enable **Stream to Mac**. Connect a data-capable USB cable and choose **Source → USB** in one Mac client. Close the other viewer first if you have two builds open.

The existing console setup was tested on HOS 20.5. Motion changes the Mac client only. Its release tests used local playback on a Mac. Live USB with this specific build still needs verification.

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
