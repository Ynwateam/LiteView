# LiteView

[![Latest release](https://img.shields.io/github/v/release/Ynwateam/LiteView)](https://github.com/Ynwateam/LiteView/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/Ynwateam/LiteView/total)](https://github.com/Ynwateam/LiteView/releases)
[![macOS 13+ Apple Silicon](https://img.shields.io/badge/macOS-13.0%2B%20Apple%20Silicon-blue)](https://github.com/Ynwateam/LiteView/releases/latest)

**English** | [Русский](README.ru.md)

Low-latency USB video & audio streaming from **Nintendo Switch / Switch Lite** (Atmosphère) to **Mac** (Apple Silicon) with hardware **NVENC H.264** encoding, **VideoToolbox** decoding, **MetalFX + SMAA + RCAS** upscaling, **2× FrameGen**, and full **controller (gyro + rumble), keyboard, and mouse** input back to the Switch.

---

## Quick Install (2 Minutes)

Download the two release files from **[Releases](https://github.com/Ynwateam/LiteView/releases)**:

### 1. Mac — `LiteView-v1.2.1-macOS-arm64.dmg`
1. Open the `.dmg` and drag **`LiteView.app`** into **Applications**.
2. If macOS blocks the unsigned app on first launch, clear the quarantine flag in Terminal:
   ```bash
   xattr -cr /Applications/LiteView.app
   ```

### 2. Nintendo Switch — `LiteView-v1.2.1-Switch-SD.zip`
Extract the archive and copy it to your Switch SD card using either method:

- **Mac via Hekate (`USB Tools → SD Card`) or SD card reader (easiest):**
  1. Double-click **`Install-to-Switch-SD.command`** inside the extracted folder — it automatically finds your Switch SD card, safely merges `atmosphere` and `switch/.overlays/LiteView.ovl` via `ditto`, and offers to eject the card.
  > ⚠️ **Do not click "Replace"** when dragging `atmosphere` manually in Finder, or macOS will wipe existing files inside `/atmosphere`. Always choose **"Merge"** or use `Install-to-Switch-SD.command`.
- **Via OpenMTP / DBI (MTP) or Windows:**
  1. Copy the `atmosphere` folder to the root of your SD card (contains sysmodules `4200000000004C56` and `4200000000004c57`).
  2. Copy **`LiteView.ovl`** (from the archive root) into `switch/.overlays/LiteView.ovl` on your SD card. *(Folders starting with `.` like `.overlays` are hidden by default in Finder and OpenMTP; press `⌘⇧.` in Finder or enable "Show Hidden Files" in OpenMTP.)*

Reboot your Switch into **Atmosphère**, connect a **USB-C ↔ Mac** cable, and launch **LiteView**.

> ⚠️ If you have **SysDVR** installed, disable its USB streaming mode (e.g. via `ovlSysmodules`) so both sysmodules do not compete for the USB interface.

---

## Why LiteView instead of SysDVR?

| Feature | SysDVR | LiteView |
|---|---|---|
| Video stream & resolution | 720p30 (system recorder limit) | **Up to 1080p60 H.264** (`VIC` → `NVENC` hardware pipeline) |
| HOME Menu & system applets | No | **Yes** (seamless H.264 capture via `liteview_vi`) |
| Crisp Tesla overlay on stream | No | **Yes** (hardware VIC compositing with bilinear filtering) |
| Apple Silicon client | Cross-platform (no Metal pipeline) | **Native macOS Metal** (`MetalFX Spatial`, `SMAA`, `RCAS`, `OLED`) |
| Frame Generation (30 → 60 FPS) | No | **2× FrameGen** (async GPU optical flow on Apple Silicon) |
| Input back to Switch | Separate tools required | **Built-in**: controllers (+ gyro & CoreHaptics rumble) + KB/Mouse |

---

## Features

- **Switch → Mac (up to 1080p60 + 48 kHz Stereo)**
  - Hardware `VIC` → `NVENC` (H.264 AVCC) capture with minimal impact on game GPU shaders.
  - Captures games, **HOME Menu**, system applets, and **Tesla overlay** in a unified H.264 stream.
  - USB Bulk (`2.0` / `3.0`) transfers up to 256 KiB per block, plus 48 kHz `audrec` audio with a lock-free SPSC ring buffer on Mac.
- **Mac Metal Pipeline**
  - Hardware **VideoToolbox** decoding + 16-bit **Metal** post-processing: `MetalFX Spatial`, `SMAA`, `RCAS`, `OLED` color profile.
  - **2× FrameGen** (**Veyra Edge-Aegis** GPU optical flow with UI/HUD protection and edge preservation, running asynchronously on Apple Silicon).
  - Native `1920×1080` input in **Ultra M4** mode automatically bypasses temporal TAA (`1080p 1:1 + RCAS`) for razor-sharp pixels.
  - Built-in **PNG Screenshots (`⌘S`)** and **MP4 Recording (`⌘R`)** with 48 kHz AAC audio, saved to `~/Pictures/LiteView` and `~/Movies/LiteView`.
  - In-app **Check for Updates…** via GitHub Releases, plus automatic Demo-to-Switch switching on USB connect.
- **Controller, Keyboard & Mouse Input**
  - Pass-through for connected gamepads including **gyroscope/accelerometer**, **rumble** (CoreHaptics / controller haptics), and adjustable **stick deadzone (5–30%)**.
  - Keyboard & mouse controller emulation: up to **3 keys / mouse buttons / scroll wheel** bindings per Switch button, presets (`PC & Mouse`, `Classic`), adjustable mouse sensitivity and Y-axis inversion.

---

## Requirements

- **Mac:** Apple Silicon (`arm64`), **macOS 13.0+**.
- **Switch / Switch Lite:** **Atmosphère** (tested on HOS 20.5).

---

## Controls & Shortcuts (Mac)

| Action | Shortcut / Button |
|---|---|
| Capture keyboard & mouse for Switch | **Click game view** or `⌘⇧I` / **KB/Mouse** button |
| Release cursor back to Mac | `Esc` |
| Configure bindings, mouse & gamepad | **Controls** button in toolbar |
| **Original** / **Ultra M4** mode | `1` / `2` |
| **OLED Colors** profile | `3` |
| **SMAA** anti-aliasing | `4` |
| **2× FrameGen** | `5` |
| Toggle **HUD (FPS & bitrate)** | `0` |
| Save **PNG Screenshot** | `⌘S` |
| **Record MP4** (video + audio) | `⌘R` |
| Mute / unmute **audio** | `⌘M` or speaker icon |
| Press **Home** on Switch | `⌘⇧H` or **Home** button |
| Fullscreen | `⌃⌘F` |

---

## Troubleshooting (FAQ)

- **macOS says the app is damaged or unverified:** run `xattr -cr /Applications/LiteView.app`.
- **Switch won't connect or shows no video:** make sure **SysDVR** USB streaming is disabled and both `4200000000004C56` and `4200000000004c57` exist in `atmosphere/contents/` with `flags/boot2.flag`.
- **Low FPS / JPEG fallback in games:** verify `4200000000004c57` (`liteview_vi`) is installed and reboot the console.
- **Switch diagnostic logs:** `/config/liteview/diag.log` and `/config/liteview/vi.log` on the SD card.

---

<details>
<summary><b>Building from Source & Packaging Releases (Developers)</b></summary>

### Mac Dependencies
```bash
brew install libusb ffmpeg
```

### Build & Run Mac App
```bash
git clone https://github.com/Ynwateam/LiteView.git
cd LiteView
./build.sh
rm -rf /Applications/LiteView.app
ditto build/LiteView.app /Applications/LiteView.app
```

### Build Switch Components
Requires `devkitPro` (`devkitA64`, `libnx`), and for `liteview_vi`, extracted **Atmosphère 1.11.2** sources (see [vi/README.txt](vi/README.txt)):
```bash
export DEVKITPRO=/opt/devkitpro

# Main sysmodule (4200000000004C56) -> switch/liteview-nx.nsp
make -C switch

# Tesla overlay -> overlay/LiteView.ovl
make -C overlay

# liteview_vi sysmodule (4200000000004c57)
python3 vi/prepare_atmosphere.py /path/to/Atmosphere-1.11.2
DEVKITPRO=/opt/devkitpro make -C /path/to/Atmosphere-1.11.2/stratosphere/liteview-vi nx_release
```

### Package Release `.dmg` and `Switch-SD.zip`
```bash
chmod +x tools/package_release.sh
./tools/package_release.sh v1.2.1
```
Outputs `dist/LiteView-v1.2.1-macOS-arm64.dmg`, `dist/LiteView-v1.2.1-Switch-SD.zip`, and `dist/SHA256SUMS.txt`.

### Local Self-Tests on Mac
```bash
/Applications/LiteView.app/Contents/MacOS/LiteView --check resources/demo.lv
/Applications/LiteView.app/Contents/MacOS/LiteView --autotest /tmp/autotest.json
```

</details>
