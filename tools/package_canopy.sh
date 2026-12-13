#!/bin/bash
# Mac-only release. Keep the stable Switch kit and existing dist files intact.
set -euo pipefail
cd "$(dirname "$0")/.."
dest=dist/LiteView-v3.0.0-steady-macOS-arm64.dmg
mkdir -p build dist
if [[ -e "$dest" ]]; then echo "Already exists: $dest" >&2; exit 1; fi
app="${1:-build/LiteView.app}"
if [[ $# -eq 0 ]]; then ./build.sh; fi
codesign --verify --deep --strict "$app"
cmp Info.plist "$app/Contents/Info.plist"
"$app/Contents/MacOS/LiteView" --check resources/demo.lv
stage=$(mktemp -d "$PWD/build/dmg.XXXXXX")
ditto --noextattr --norsrc "$app" "$stage/LiteView FG 3.0 Steady 3008.app"
ln -s /Applications "$stage/Applications"
cat > "$stage/Read Me.txt" <<'TXT'
LiteView  /  FrameGen 3.0 Steady 3008
Apple Silicon · macOS 26+ · Mac preview

Drag LiteView FG 3.0 Steady 3008 to Applications.
Try Source → Demo · Dusk, then Source → Demo input rate → 30 fps.
Press 5 to compare frame generation and 0 to see the rates.
For live USB, use the Switch kit from the v1.2.1 release.
This build has an ad hoc signature and is not notarized.

Перетащите приложение в «Программы». Предыдущую версию можно оставить.
Откройте «Источник» → «Демо · Сумерки» и выберите вход 30 к/с.
Клавиша 5 переключает генерацию кадров, 0 показывает статистику.
Для USB используйте пакет Switch из релиза v1.2.1.
Локальная подпись ad hoc, без нотариального заверения Apple.

https://github.com/Ynwateam/LiteView
TXT
hdiutil create -volname "LiteView Steady" -srcfolder "$stage" -format UDZO "$dest"
hdiutil verify "$dest"
