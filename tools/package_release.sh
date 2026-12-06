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
cat > "$sd_stage/switch/README-overlays-hidden.txt" << 'TXT'
В этой папке находится скрытая подпапка .overlays/LiteView.ovl.
macOS Finder (без Cmd+Shift+.) и OpenMTP по умолчанию её скрывают.
Видимая копия оверлея лежит в корне архива: LiteView.ovl
TXT

# Visible copy of LiteView.ovl in archive root for OpenMTP / Finder users
cp "$OVL" "$sd_stage/LiteView.ovl"

# macOS one-click SD installer (safely merges atmosphere + switch/.overlays via ditto)
cat > "$sd_stage/Install-to-Switch-SD.command" << 'CMD'
#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

echo "=== LiteView Switch SD Installer ==="
echo ""

targets=()
for vol in /Volumes/*; do
    if [ -d "$vol/atmosphere" ]; then
        targets+=("$vol")
    fi
done

if [ "${#targets[@]}" -eq 0 ]; then
    echo "SD-карта Switch (с папкой /atmosphere) не найдена в /Volumes."
    echo "Подключите её через Hekate -> USB Tools -> SD Card или картридер и запустите снова."
    echo ""
    read -n 1 -s -r -p "Нажмите любую клавишу для выхода..."
    exit 1
fi

if [ "${#targets[@]}" -eq 1 ]; then
    SD="${targets[0]}"
else
    echo "Найдено несколько томов с /atmosphere:"
    for i in "${!targets[@]}"; do
        echo "  $((i + 1))) ${targets[$i]}"
    done
    read -r -p "Выберите номер [1]: " choice
    choice="${choice:-1}"
    SD="${targets[$((choice - 1))]}"
fi

echo "Устанавливаю LiteView на: $SD"
ditto atmosphere "$SD/atmosphere"
ditto switch "$SD/switch"

echo ""
echo "Готово! Установлены:"
echo "  - $SD/atmosphere/contents/4200000000004C56/exefs.nsp"
echo "  - $SD/atmosphere/contents/4200000000004c57/exefs.nsp"
echo "  - $SD/switch/.overlays/LiteView.ovl"
echo ""

read -r -p "Извлечь SD-карту безопасно прямо сейчас? [Y/n]: " eject_ans
if [[ ! "${eject_ans:-Y}" =~ ^[Nn]$ ]]; then
    diskutil eject "$SD"
fi

echo "Перезагрузите Switch в Atmosphère."
read -n 1 -s -r -p "Нажмите любую клавишу для закрытия окна..."
CMD
chmod +x "$sd_stage/Install-to-Switch-SD.command"

cat > "$sd_stage/README-INSTALL.txt" << 'TXT'
=== Установка на Switch с Mac ===

1) Через Hekate (USB Tools -> SD Card) или картридер (САМЫЙ ПРОСТОЙ СПОСОБ):
   - Дважды кликните Install-to-Switch-SD.command
   - Скрипт сам найдёт SD-карту и аккуратно объединит файлы (ничего лишнего не сотрёт).
   - НЕ перетаскивайте папку atmosphere в Finder с кнопкой «Заменить» (Replace)!

2) Через OpenMTP / DBI (MTP):
   - Папки с точкой (switch/.overlays) в OpenMTP и Finder по умолчанию скрыты.
   - Скопируйте папку atmosphere в корень SD-карты.
   - Файл LiteView.ovl из корня архива скопируйте на Switch в папку switch/.overlays/
     (в OpenMTP включите «Show Hidden Files» в настройках, чтобы увидеть .overlays).

3) Windows / распаковка напрямую в корень SD:
   - Скопируйте папки atmosphere и switch в корень SD-карты с заменой/слиянием.
TXT

SD_ZIP="LiteView-${VER}-Switch-SD.zip"
(cd "$sd_stage" && zip -r -X "$OLDPWD/dist/$SD_ZIP" atmosphere switch LiteView.ovl Install-to-Switch-SD.command README-INSTALL.txt >/dev/null)

# 3. Checksums
(cd dist && shasum -a 256 "$DMG_NAME" "$SD_ZIP" > SHA256SUMS.txt)
ls -lh dist/
