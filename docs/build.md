# Build and install LiteView

[English overview](../README.md) · [Обзор на русском](../README.ru.md) · [Source benchmark](../experiments/canopy/README.md)

## Verify the download

Download [SHA256SUMS.txt](https://github.com/Ynwateam/LiteView/releases/download/v3.0.0-canopy/SHA256SUMS.txt) and the [disk image](https://github.com/Ynwateam/LiteView/releases/download/v3.0.0-canopy/LiteView-v3.0.0-canopy-macOS-arm64.dmg) into the same folder. Run this command in that folder. It checks just the disk image, so the comparison ZIP is optional.

Скачайте файл контрольных сумм и образ в одну папку. Выполните команду в этой папке. Ожидается результат `OK`. Для проверки архива сравнений замените `dmg` на `zip`.

```bash
grep '\.dmg$' SHA256SUMS.txt | shasum -a 256 -c -
```

The preview is ad hoc signed. A matching checksum confirms the published bytes. Apple has not notarized this build. If you prefer to inspect and build the source, use the commands below.

## Apple Silicon client

Install Xcode Command Line Tools and Homebrew. The project targets macOS 13, but the libusb build in the Canopy DMG targets macOS 26. Use macOS 26 or newer for that DMG. Older systems have not been verified with this preview.

```bash
brew install libusb ffmpeg
git clone --branch v3.0.0-canopy https://github.com/Ynwateam/LiteView.git
cd LiteView
./build.sh
codesign --verify --deep --strict build/LiteView.app
build/LiteView.app/Contents/MacOS/LiteView --check resources/demo.lv
open -n build/LiteView.app --args --dusk --demo30
```

Use `--grove --demo20` to test a 900p input at 20 fps. No SD card or controller is required. Set `LIBUSB_PREFIX` and `FFMPEG_PREFIX` for custom Homebrew paths. The decoder uses VideoToolbox by default. Software fallback needs compatible FFmpeg libraries at runtime.

To create the standalone Mac disk image run `./tools/package_canopy.sh`. It builds the app, checks the signature, stages the DMG in a new directory and verifies the image. Existing images are left intact.

## Switch components

Use the [v1.2.1 Switch kit](https://github.com/Ynwateam/LiteView/releases/tag/v1.2.1) unless you are developing the Switch components. The Canopy preview changes no console code, IPC definitions or shared report headers.

For a local build install devkitPro with devkitA64 and libnx. Prepare an isolated copy of the Atmosphère 1.11.2 source tree for the VI module. Read [VI build notes](../vi/README.txt) before running the preparation script.

```bash
export DEVKITPRO=/opt/devkitpro
make -C switch
make -C overlay
python3 vi/prepare_atmosphere.py /path/to/Atmosphere-1.11.2
make -C /path/to/Atmosphere-1.11.2/stratosphere/liteview-vi nx_release
```

| Built file | SD destination |
|---|---|
| `switch/liteview-nx.nsp` | `atmosphere/contents/4200000000004C56/exefs.nsp` |
| `liteview-vi.nsp` from the Atmosphère output tree | `atmosphere/contents/4200000000004c57/exefs.nsp` |
| `overlay/LiteView.ovl` | `switch/.overlays/LiteView.ovl` |

Both modules also require an empty `flags/boot2.flag` file under their respective content directories. Back up the current files before replacing a module.

The earlier combined distribution script `tools/package_release.sh` expects all three Switch outputs and recreates the entire `dist` directory. Run it only in a disposable build directory for the matching release.
