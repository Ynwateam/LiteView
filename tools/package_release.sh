#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

VER="${1:-v1.1.0}"
VI_NSP="${LITEVIEW_VI_NSP:-../Atmosphere/stratosphere/liteview-vi/out/nintendo_nx_arm64_armv8a/release/liteview-vi.nsp}"
NX_NSP="${LITEVIEW_NX_NSP:-switch/liteview-nx.nsp}"
OVL="${LITEVIEW_OVL:-overlay/LiteView.ovl}"

if [ ! -x "build/LiteView.app/Contents/MacOS/LiteView" ]; then
    ./build.sh
fi
if [ ! -f "$NX_NSP" ]; then
    echo "Missing $NX_NSP (run: make -C switch)" >&2
    exit 1
fi
if [ ! -f "$VI_NSP" ]; then
    echo "Missing $VI_NSP (set LITEVIEW_VI_NSP)" >&2
    exit 1
fi
if [ ! -f "$OVL" ]; then
    echo "Missing $OVL (run: make -C overlay)" >&2
    exit 1
fi

rm -rf dist
mkdir -p dist

dmg_stage="$(mktemp -d)"
sd_stage="$(mktemp -d)"
trap 'rm -rf "$dmg_stage" "$sd_stage"' EXIT

# 1. macOS DMG
ditto build/LiteView.app "$dmg_stage/LiteView.app"
ln -s /Applications "$dmg_stage/Applications"
cat > "$dmg_stage/Install.txt" << 'TXT'
LiteView (macOS Apple Silicon)

1. Drag LiteView.app to the Applications folder.
2. If macOS blocks the unsigned app on first launch, run in Terminal:
   xattr -cr /Applications/LiteView.app
TXT

DMG_NAME="LiteView-${VER}-macOS-arm64.dmg"
hdiutil create -volname "LiteView" -srcfolder "$dmg_stage" -ov -format UDZO "dist/$DMG_NAME" >/dev/null

# 2. Switch SD root ZIP
mkdir -p "$sd_stage/atmosphere/contents/4200000000004C56/flags"
cp "$NX_NSP" "$sd_stage/atmosphere/contents/4200000000004C56/exefs.nsp"
touch "$sd_stage/atmosphere/contents/4200000000004C56/flags/boot2.flag"
cat > "$sd_stage/atmosphere/contents/4200000000004C56/toolbox.json" << 'JSON'
{
  "name": "LiteView USB",
  "tid": "4200000000004C56",
  "requires_reboot": false
}
JSON

mkdir -p "$sd_stage/atmosphere/contents/4200000000004c57/flags"
cp "$VI_NSP" "$sd_stage/atmosphere/contents/4200000000004c57/exefs.nsp"
touch "$sd_stage/atmosphere/contents/4200000000004c57/flags/boot2.flag"
cat > "$sd_stage/atmosphere/contents/4200000000004c57/toolbox.json" << 'JSON'
{
  "name": "LiteView VI",
  "tid": "4200000000004c57",
  "requires_reboot": true
}
JSON

mkdir -p "$sd_stage/switch/.overlays"
cp "$OVL" "$sd_stage/switch/.overlays/LiteView.ovl"

SD_ZIP="LiteView-${VER}-Switch-SD.zip"
(cd "$sd_stage" && zip -r -X "$OLDPWD/dist/$SD_ZIP" atmosphere switch >/dev/null)

# 3. Checksums
(cd dist && shasum -a 256 "$DMG_NAME" "$SD_ZIP" > SHA256SUMS.txt)
ls -lh dist/
