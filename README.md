# LiteView

Низколатентный USB-стриминг экрана и звука с **Nintendo Switch / Switch Lite** (Atmosphère) на **Mac** с аппаратным кодированием **NVENC H.264**, аппаратным декодированием **VideoToolbox** и апскейлом **MetalFX + SMAA + RCAS** на Apple Silicon, а также передачей геймпадов, клавиатуры и мыши обратно на Switch.

---

## Возможности

- **Switch → Mac (видео до 1080p60 + звук 48 кГц)**
  - Аппаратный захват через `VIC` → `NVENC` (H.264 AVCC) без нагрузки на GPU-шейдеры игры.
  - Передача по USB Bulk (`2.0` / `3.0`) блоками до 256 КиБ, нулевое лишнее копирование в DMA-слотах.
  - Стереозвук 48 кГц через `audrec` с lock-free SPSC-буфером на Mac (без задержек и мьютексов в аудиопотоке).
- **Mac-клиент**
  - Аппаратный декодер **VideoToolbox** + асинхронный конвейер **Metal** (`16-bit`, `MetalFX Spatial`, `SMAA`, `RCAS`, профиль `OLED`).
  - На нативном входе `1920×1080` в режиме **Ultra M4** темпоральный TAA автоматически обходится (`1080p 1:1 + RCAS`) для максимальной чёткости.
  - Автопереключение с Демо на Switch при подключении USB-кабеля.
- **Управление с Mac на Switch**
  - Передача подключённых к Mac геймпадов + эмуляция контроллера клавиатурой и мышью.
  - Переназначаемое управление: до **3 клавиш / кнопок мыши / прокрутки колеса** на одно действие Switch, пресеты (`ПК и мышь` с `Enter / E → A` и `Классика`), настройка чувствительности и инверсии оси Y мыши, интерактивная схема геймпада.

---

## Требования

### Mac
- Apple Silicon (`arm64`), **macOS 26.0+** (для сборки из исходников нужен **Xcode Command Line Tools** и **Homebrew**).
- Пакеты для сборки:
  ```bash
  brew install libusb
  ```

### Nintendo Switch / Switch Lite
- Прошивка **Atmosphère** (проверено на HOS 20.5).
- Отключённый **SysDVR** (если установлен — отключите USB-стрим SysDVR, чтобы модули не конфликтовали за USB-интерфейс).
- Для сборки Switch-части: `devkitPro` (`devkitA64`, `libnx`), а для сборки `liteview_vi` — распакованные исходники **Atmosphère 1.11.2**.

---

## Быстрая установка

### 1. Установка на Mac

**Вариант А — готовое приложение (из GitHub Releases):**
1. Скачайте `LiteView-Mac.zip` из раздела **Releases** репозитория.
2. Распакуйте и перетащите `LiteView.app` в папку **«Программы» (`/Applications`)**.
3. Если macOS заблокирует неподписанное приложение из интернета, снимите карантин в Терминале:
   ```bash
   xattr -cr /Applications/LiteView.app
   ```

**Вариант Б — сборка из исходников:**
```bash
git clone https://github.com/Ynwateam/LiteView.git
cd LiteView
brew install libusb
./build.sh
rm -rf /Applications/LiteView.app
ditto build/LiteView.app /Applications/LiteView.app
```

---

### 2. Установка на Nintendo Switch (SD-карта)

На Switch работают два системных модуля и (опционально) Tesla-оверлей:
- **`4200000000004C56` (`liteview-nx`)** — основной USB-стример, аудио и приём управления.
- **`4200000000004c57` (`liteview_vi`)** — перехватчик `vi:u` / `nvdrv` для плавного захвата игр в **H.264 до 60 к/с** (без него игры будут захватываться медленнее через JPEG-скриншоты меню).
- **`LiteView.ovl`** — оверлей для меню Tesla (переключение разрешения/битрейта стрима).

#### Шаги на SD-карте Switch (через Hekate → USB Tools → SD Card или картридер):
1. Скопируйте модуль `liteview-nx` на SD-карту:
   - В папку `/atmosphere/contents/4200000000004C56/exefs.nsp` (из `switch/liteview-nx.nsp` или `dist/LiteView-Switch-SD.zip`).
   - Убедитесь, что внутри лежит пустой файл автозапуска `/atmosphere/contents/4200000000004C56/flags/boot2.flag` и `toolbox.json`.
2. Установите модуль `liteview_vi` в `/atmosphere/contents/4200000000004c57/` (`exefs.nsp`, `toolbox.json`, `flags/boot2.flag`).
   > ⚠️ **Важно:** если на карте не установлен `4200000000004c57`, в играх вместо H.264 будет работать резервный JPEG-захват (~14 к/с).
3. Скопируйте Tesla-оверлей [LiteView.ovl](overlay/LiteView.ovl) в `/switch/.overlays/LiteView.ovl` (по желанию).
4. При использовании записи на старых режимах можно добавить параметры `[am.debug]` из `dist/switch-sd/system_settings_liteview.ini` в `/atmosphere/config/system_settings.ini`.
5. Перезагрузите Switch в Atmosphère, подключите кабель **USB-C ↔ Mac** и запустите игру.

---

## Сборка Switch-компонентов из исходников

```bash
export DEVKITPRO=/opt/devkitpro

# Основной модуль (4200000000004C56) -> switch/liteview-nx.nsp
make -C switch

# Tesla-оверлей -> overlay/LiteView.ovl
make -C overlay
```

Сборка `liteview_vi` (`4200000000004c57`) требует распакованного дерева Atmosphère `1.11.2` (см. [vi/README.txt](vi/README.txt)):
```bash
python3 vi/prepare_atmosphere.py /path/to/Atmosphere-1.11.2
DEVKITPRO=/opt/devkitpro make -C /path/to/Atmosphere-1.11.2/stratosphere/liteview-vi nx_release
```

---

## Управление и горячие клавиши (Mac)

| Действие | Клавиша / кнопка |
|---|---|
| Захватить клавиатуру и мышь для Switch | **Клик по экрану игры** или `⌘⇧I` / кнопка **Кл./Мышь** |
| Вернуть курсор на Mac | `Esc` |
| Настроить клавиши, мышь и геймпад | Кнопка **Управление** в панели окна |
| Режим **Оригинал** / **Ultra M4** | `1` / `2` |
| Профиль **OLED Цвета** | `3` |
| Сглаживание **SMAA** | `4` |
| Показать/скрыть **HUD (FPS и битрейт)** | `0` |
| Выключить/включить **звук** | `⌘M` или иконка динамика в панели |
| Нажать **Home** на Switch | `⌘⇧H` или кнопка **Домой** |
| Полный экран | `⌃⌘F` |

---

## Проверка и диагностика

- Проверка локального декодирования демо-потока на Mac:
  ```bash
  /Applications/LiteView.app/Contents/MacOS/LiteView --check resources/demo.lv
  ```
- Бенчмарк Metal-рендера на Mac:
  ```bash
  /Applications/LiteView.app/Contents/MacOS/LiteView --autotest /tmp/autotest.json
  ```
- Логи модулей на SD-карте Switch пишутся в `/config/liteview/diag.log` и `/config/liteview/vi.log`.
