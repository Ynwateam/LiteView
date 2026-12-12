#!/bin/bash
# Mac-only release. Keep the stable Switch kit and existing dist files intact.
set -euo pipefail
cd "$(dirname "$0")/.."
dest=dist/LiteView-v3.0.0-motion-macOS-arm64.dmg
mkdir -p build dist
if [[ -e "$dest" ]]; then echo "Already exists: $dest" >&2; exit 1; fi
./build.sh
codesign --verify --deep --strict build/LiteView.app
stage=$(mktemp -d "$PWD/build/dmg.XXXXXX")
ditto --noextattr --norsrc build/LiteView.app "$stage/LiteView FG 3.0 Canopy Motion.app"
ln -s /Applications "$stage/Applications"
cat > "$stage/Read Me.txt" <<'TXT'
LiteView  /  FrameGen 3.0 Canopy Motion
Apple Silicon · macOS 26+ · Mac preview

Drag LiteView FG 3.0 Canopy Motion to Applications.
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
hdiutil create -volname "LiteView Motion" -srcfolder "$stage" -format UDZO "$dest"
hdiutil verify "$dest"
