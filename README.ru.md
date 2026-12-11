# LiteView

[![Latest release](https://img.shields.io/github/v/release/Ynwateam/LiteView)](https://github.com/Ynwateam/LiteView/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/Ynwateam/LiteView/total)](https://github.com/Ynwateam/LiteView/releases)
[![macOS 13+ Apple Silicon](https://img.shields.io/badge/macOS-13.0%2B%20Apple%20Silicon-blue)](https://github.com/Ynwateam/LiteView/releases/latest)

[English](README.md) | **Русский**

Низколатентный USB-стриминг экрана и звука с **Nintendo Switch / Switch Lite** (Atmosphère) на **Mac** (Apple Silicon) с аппаратным кодированием **NVENC H.264**, аппаратным декодированием **VideoToolbox**, апскейлом **MetalFX + SMAA + RCAS**, **FrameGen 2×** и передачей геймпадов (включая гироскоп и вибрацию), клавиатуры и мыши обратно на Switch.

---

## Быстрая установка (2 минуты)

Скачайте два файла со страницы **[Releases](https://github.com/Ynwateam/LiteView/releases)**:

### 1. Mac — `LiteView-v1.2.1-macOS-arm64.dmg`
1. Откройте `.dmg` и перетащите **`LiteView.app`** в папку **«Программы» (`Applications`)**.
2. При первом запуске, если macOS заблокирует неподписанное приложение, выполните в Терминале:
   ```bash
   xattr -cr /Applications/LiteView.app
   ```

### 2. Nintendo Switch — `LiteView-v1.2.1-Switch-SD.zip`
Распакуйте архив и перенесите файлы на SD-карту одним из двух способов:

- **На Mac через Hekate (`USB Tools → SD Card`) или картридер (проще всего):**
  1. Запустите **`Install-to-Switch-SD.command`** из распакованного архива — скрипт сам найдёт SD-карту, безопасно объединит `atmosphere` и `switch/.overlays/LiteView.ovl` через `ditto` и предложит извлечь карту.
  > ⚠️ **Не нажимайте «Заменить» (Replace)** при ручном перетаскивании `atmosphere` в Finder, иначе macOS сотрёт остальное содержимое `/atmosphere` на карте. Используйте только **«Объединить» (Merge)** или скрипт `Install-to-Switch-SD.command`.
- **Через OpenMTP / DBI (MTP) или Windows:**
  1. Скопируйте папку `atmosphere` в корень SD-карты (внутри модули `4200000000004C56` и `4200000000004c57`).
  2. Скопируйте **`LiteView.ovl`** (из корня архива) в `switch/.overlays/LiteView.ovl` на SD-карте. *(Папка `.overlays` начинается с точки и по умолчанию скрыта в OpenMTP и Finder; в Finder её можно показать нажатием `⌘⇧.`, в OpenMTP — опцией «Show Hidden Files».)*

Затем перезагрузите Switch в **Atmosphère**, подключите кабель **USB-C ↔ Mac** и откройте **LiteView**.

> ⚠️ Если на Switch установлен **SysDVR**, отключите в нём USB-стриминг (например, через `ovlSysmodules`), чтобы модули не конфликтовали за USB-интерфейс.

---

## Почему LiteView, а не SysDVR?

| Возможность | SysDVR | LiteView |
|---|---|---|
| Видеопоток и разрешение | 720p30 (лимит системного рекодера) | **До 1080p60 H.264** (аппаратный `VIC` → `NVENC`) |
| Захват HOME Menu и системных апплетов | Нет | **Да** (полноценный H.264 через `liteview_vi`) |
| Чёткий Tesla-оверлей на стриме | Нет | **Да** (композитинг через VIC с билинейной фильтрацией) |
| Клиент под Apple Silicon | Кроссплатформенный (без Metal-апскейла) | **Нативный macOS Metal** (`MetalFX Spatial`, `SMAA`, `RCAS`, `OLED`) |
| Генерация кадров (30 → 60 FPS) | Нет | **FrameGen 2×** (асинхронный GPU optical flow на Apple Silicon) |
| Обратное управление с Mac | Отдельные сторонние инструменты | **Встроено**: геймпады (+ гироскоп и вибрация) + клавиатура и мышь |

---

## Возможности

- **Switch → Mac (до 1080p60 + стерео 48 кГц)**
  - Аппаратный захват через `VIC` → `NVENC` (H.264 AVCC) с минимальной нагрузкой на консоль.
  - Передача игр, **HOME Menu**, системных апплетов и **Tesla-оверлея** в общем потоке H.264.
  - USB Bulk (`2.0` / `3.0`) блоками до 256 КиБ, звук 48 кГц через `audrec` с lock-free SPSC-буфером на Mac.
- **Графика и плавность на Mac (Metal)**
  - Аппаратный декодер **VideoToolbox** + 16-битный конвейер **Metal**: `MetalFX Spatial`, `SMAA`, `RCAS`, профиль `OLED`.
  - **FrameGen 2×** (шейдерный оптический поток **Veyra Edge-Aegis** с защитой UI и краёв, асинхронно на GPU Apple Silicon).
  - На нативном входе `1920×1080` в режиме **Ultra M4** темпоральный TAA автоматически обходится (`1080p 1:1 + RCAS`) для максимальной чёткости.
  - Встроенные **PNG-скриншоты (`⌘S`)** и **запись MP4 (`⌘R`)** со звуком 48 кГц AAC (в `~/Pictures/LiteView` и `~/Movies/LiteView`).
  - Проверка обновлений **«Проверить обновления…»** прямо из меню приложения и автопереключение с Демо на Switch по USB.
- **Управление с Mac на Switch**
  - Поддержка геймпадов (включая **гироскоп/акселерометр**, **вибрацию** через CoreHaptics и настройку **мёртвой зоны стиков 5–30%**).
  - Эмуляция геймпада клавиатурой и мышью: до **3 клавиш / кнопок мыши / прокрутки колеса** на одно действие, пресеты (`ПК и мышь`, `Классика`), настройка чувствительности и инверсии оси Y мыши.

---

## Требования

- **Mac:** Apple Silicon (`arm64`), **macOS 13.0+**.
- **Switch / Switch Lite:** прошивка **Atmosphère** (проверено на HOS 20.5).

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
| Генерация кадров **FrameGen 2×** | `5` |
| Показать/скрыть **HUD (FPS и битрейт)** | `0` |
| Сохранить **PNG-скриншот** | `⌘S` |
| **Запись MP4** (видео + звук) | `⌘R` |
| Выключить/включить **звук** | `⌘M` или иконка динамика в панели |
| Нажать **Home** на Switch | `⌘⇧H` или кнопка **Домой** |
| Полный экран | `⌃⌘F` |

---

## Решение проблем (FAQ)

- **macOS пишет, что приложение повреждено / не проверено:** выполните `xattr -cr /Applications/LiteView.app`.
- **Switch не подключается или не даёт картинку:** убедитесь, что **SysDVR** (режим USB) выключен, а в `atmosphere/contents/` присутствуют обе папки (`4200000000004C56` и `4200000000004c57`) с файлами `flags/boot2.flag`.
- **Низкий FPS / JPEG вместо H.264 в играх:** проверьте, что установлен модуль `4200000000004c57` (`liteview_vi`) и консоль была перезагружена после копирования файлов.
- **Логи диагностики на SD-карте Switch:** `/config/liteview/diag.log` и `/config/liteview/vi.log`.

---

<details>
<summary><b>Сборка из исходников и упаковка релиза (для разработчиков)</b></summary>

### Зависимости на Mac
```bash
brew install libusb ffmpeg
```

### Сборка и запуск Mac-приложения
```bash
git clone https://github.com/Ynwateam/LiteView.git
cd LiteView
./build.sh
rm -rf /Applications/LiteView.app
ditto build/LiteView.app /Applications/LiteView.app
```

### Сборка Switch-компонентов
Требуется `devkitPro` (`devkitA64`, `libnx`), а для `liteview_vi` — распакованные исходники **Atmosphère 1.11.2** (см. [vi/README.txt](vi/README.txt)):
```bash
export DEVKITPRO=/opt/devkitpro

# Основной модуль (4200000000004C56) -> switch/liteview-nx.nsp
make -C switch

# Tesla-оверлей -> overlay/LiteView.ovl
make -C overlay

# Модуль liteview_vi (4200000000004c57)
python3 vi/prepare_atmosphere.py /path/to/Atmosphere-1.11.2
DEVKITPRO=/opt/devkitpro make -C /path/to/Atmosphere-1.11.2/stratosphere/liteview-vi nx_release
```

### Сборка релизного `.dmg` и `Switch-SD.zip`
```bash
chmod +x tools/package_release.sh
./tools/package_release.sh v1.2.1
```
Готовые артефакты (`LiteView-v1.2.1-macOS-arm64.dmg`, `LiteView-v1.2.1-Switch-SD.zip`, `SHA256SUMS.txt`) появятся в папке `dist/`.

### Локальные тесты на Mac
```bash
/Applications/LiteView.app/Contents/MacOS/LiteView --check resources/demo.lv
/Applications/LiteView.app/Contents/MacOS/LiteView --autotest /tmp/autotest.json
```

</details>
