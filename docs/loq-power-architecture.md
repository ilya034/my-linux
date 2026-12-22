# Архитектура управления питанием (`loq-power`) и кастомизация Noctalia

> Сводка самих системных оптимизаций (ядро, C-states, BIOS, TLP, NVMe, замеры ватт) находится в [`loq-power-reference.md`](loq-power-reference.md).

---

## 1. Слоистая модель управления питанием

Вся логика разделена на **4 независимых слоя**, чтобы профили ОС, кастомные лимиты TDP/TGP, встроенный EC Lenovo и фоновые фиксы железа не конфликтовали между собой:

1. **Верхнеуровневый режим (`loq-power mode`)** — ровно 3 базовых режима (`low`, `balanced`, `performance`), синхронных во всех точках входа: **`Fn+Q`**, **панель/виджет Noctalia**, **`tlpctl`**, **CLI** и авто-переключение **`AC / USB-C PD ↔ BAT`**.
2. **Custom TDP / TGP (`loq-power tdp`)** — отдельный слой лимитов мощности поверх базового режима (переводит EC Lenovo в `custom`, сохраняет активный мод в `/run/loq-power/state.json`, запоминает последний выбранный пресет для `Fn+Q → custom` в `/var/lib/loq-power/config.json` и чисто сбрасывается при смене режима или питания).
3. **Прямое управление по категориям** — подкоманды `ec`, `fan`, `cpu`, `gpu`, `ui`, `hw`, `battery` для точечных действий.
4. **Фоновая гигиена железа (`loq-power watch` + хуки)** — `0 wakeups/s` в простое: `r8169 ASPM`, автосон `S70 BLADE`, авто-разжатие `scaling_max_freq`, `XHCI LTR`.

### Таблица 3 верхнеуровневых режимов

| Режим (`mode`) | TLP / Noctalia | Lenovo EC | CPU / Ядра / RAPL | Intel iGPU | `nvidia-powerd` | UI (Hyprland + PipeWire) |
|---|---|---|---|---|---|---|
| **`low`** *(авто на BAT)* | `power-saver` (`SAV`) | `low-power` | Только E-ядра (`12-19`), Turbo OFF, `max_perf=38%`, RAPL `12/20W`, `XHCI LTR=ignore` | `power_saving`, 300–500 МГц | OFF | `low`: 60 Гц, VRR=1, без blur/shadow/anim, opacity 1.0, PW `1024` |
| **`balanced`** *(авто на AC / USB-C PD)* | `balanced` (`BAL`) | `balanced` | Все 20 потоков, Turbo ON `4.7–4.9 ГГц` (+ авто-разжатие), RAPL сток | `base`, 300–1550 МГц | OFF (0% CPU) | `full`: 144 Гц, VRR=3, blur/shadow/anim ON, opacity 0.95/0.85, PW `0` |
| **`performance`** *(ручной)* | `performance` (`PRF`) | `performance` | Все 20 потоков, Turbo ON `4.7–4.9 ГГц` (+ авто-разжатие), RAPL сток | `base`, 300–1550 МГц | ON от AC / OFF на BAT | `full`: 144 Гц, VRR=3, эффекты ON, PW `0` |

### Таблица Custom TDP/TGP модов (`loq-power tdp`)

| Пресет | Назначение | WMI лимиты (EC `custom`) | `nvidia-powerd` |
|---|---|---|---|
| **`game-cool`** *(дефолт для `Fn+Q → custom`)* | Игры без перегрева CPU (AC) | CPU `55/85W`, CL `45W` · GPU `95+15W` | ON (от AC) |
| **`max`** | Максимум CPU + GPU (AC) | CPU `85/157W`, CL `65W` · GPU `100+15W` | ON (от AC) |
| **`cpu-max`** | Максимум CPU без dGPU (AC) | CPU `85/145W`, CL `70W` · GPU `50+10W` | OFF |
| **`stock`** | Сброс `custom` на стоковый EC текущего режима | Лимиты базового EC-профиля | По режиму |

---

## 2. Шпаргалка по CLI (`loq-power`)

```bash
# Общая диагностика (без root, 100% no-wake для RTX 5060 и S70 BLADE)
loq-power status

# Верхнеуровневый режим (без sudo, через tlpctl + мгновенный OSD и push в виджет)
loq-power mode                       # показать текущий режим и custom TDP
loq-power mode low|balanced|performance
loq-power mode cycle                 # цикл low -> balanced -> performance

# Custom TDP/TGP и Intel RAPL (без пароля через /etc/sudoers.d/loq-power)
loq-power tdp list                   # список пресетов (встроенные + пользовательские, отмечает [Fn+Q custom])
loq-power tdp apply <name>           # применить пресет (game-cool|max|cpu-max или свой)
loq-power tdp stock                  # сбросить custom обратно в сток
loq-power tdp default [<name>]       # пресет для Fn+Q -> custom (включая пользовательские)
loq-power tdp set --pl1 60 --pl2 100 --cl 45 --cpu-temp 88 --gpu 95 --ppab 15 --gpu-temp 80 [--powerd on|off] [--no-notify]
loq-power tdp save <name> [--from-current] [--pl1 ...] [--cpu-temp ...] [--gpu ...] [--gpu-temp ...] [--powerd on|off] [--apply]
loq-power tdp delete <name>          # удалить пользовательский пресет (или сбросить изменённый встроенный)
loq-power tdp rapl 20 35             # ручной Intel RAPL (MSR + MMIO)

# Управление по отдельным категориям
loq-power ec [status|low-power|balanced|performance|max-power|custom]
loq-power fan [status|auto|<rpm>|<rpm1> <rpm2>]  # обороты кулеров через lenovo_wmi_other hwmon
loq-power cpu cores [all|ecores|2p8e]
loq-power cpu unclamp                # принудительно разжать scaling_max_freq
loq-power gpu status [--all]         # PCIe D3cold цепочка + процессы на dGPU
loq-power gpu powerd [status|on|off]
loq-power ui [status|auto|low|full]  # Hyprland (60/144Hz, эффекты) + PipeWire
loq-power hw sync [auto|low|balanced|performance]
loq-power hw r8169                   # принудительный ASPM L1/L1.1/L1.2
loq-power hw xhci-ltr [status|auto|ignore|restore]
loq-power hw s70 [status|sleep|wake] [-f]
loq-power hw on-ac                   # exit 0 если AC/USB-C PD, 1 если батарея
loq-power hw bench [seconds]         # замер C-states (PC2..PC10) + RAPL + BAT1
loq-power battery [status|conservation|full|fast]
```

---

## 3. Внутреннее устройство демонов и хуков

### Системный демон `loq-power watch` (`loq-power.service`)
Работает на едином цикле `select.poll()` с **0 wakeups/s** в простое и слушает 3 источника событий:
1. **`gdbus monitor` (`org.freedesktop.UPower.PowerProfiles`, `ActiveProfile`):** реагирует на переключения из Noctalia, `tlpctl`, `loq-power mode` и авто-смену `AC ↔ BAT`.
   * **`loq-power` единолично управляет EC `platform_profile`** (в TLP выставлено `PLATFORM_PROFILE_ON_PRF/BAL/SAV=""`, чтобы перекрыть дефолты `/usr/share/tlp/defaults.conf`): при смене режима EC переключается сразу (`sync_ec_profile_safe`), не дожидаясь `tlp`, а при `balanced → custom` диод уходит напрямую в фиолетовый без красной вспышки и гонок с TLP.
   * Перед применением ASPM и RAPL ждёт `wait_for_tlp_settle()` (быстрый поллинг 20–30 мс), чтобы асинхронный `tlp` не перезатёр `r8169 L1.1/L1.2` политикой `PCIE_ASPM_ON_BAL=powersave`; `state.json` и `push_noctalia_refresh()` отправляются сразу после быстрых sysfs-правок, до более медленных `nvidia-powerd` / `S70`.
   * Все мутирующие операции (`sync`, `tdp`, `battery`) сериализованы кросс-процессным `flock` (`/run/loq-power/sync.lock`), а все внешние команды (`tlpctl`, `systemctl`, `busctl`, `nvme`) имеют таймауты, чтобы демон не зависал.
   * При выходе из `low` проверяет **оба** лимита (`PL1` и `PL2`) в **обоих** доменах (MSR `intel-rapl:0` и MMIO `intel-rapl-mmio:0`) и восстанавливает из `/run/loq-power/state.json` (`saved_rapl`), не затирая уже поднятый EC `PL1`.
   * Не дёргает `nvme reset` S70 при обычных переключениях режимов и `udev` AC↔BAT (`--no-s70-reset`) — только на старте, выходе из сна (`z99-loq-power`), явном `hw sync` или при активном `udisks2`.
2. **`POLLPRI` на `/sys/class/platform-profile/platform-profile-0/profile` (двусторонняя синхронизация `Fn+Q`):**
   * **Debounce `150 мс` (`EC_DEBOUNCE_S = 0.15`):** быстрые нажатия `Fn+Q+Q+Q` схлопываются в 1 финальный переход — промежуточные режимы (включая проход через `custom`) не запускаются.
   * **Умный фильтр эха (`/run/loq-power/ec.echo`):** хранит множество ожидаемых EC-профилей (с отдельными TTL и one-shot consume), игнорируя только эхо от `loq-power` и не теряя реальные нажатия пользователя.
   * **Пост-проверка после синка:** если `Fn+Q` нажали прямо во время применения предыдущего режима, демон перечитывает реальный EC и сразу подхватывает новое нажатие (с учётом того, что на батарее EC держит `balanced` при ОС `performance`).
   * При остановке `Fn+Q` на **`custom` (фиолетовый)** автоматически применяется последний выбранный TDP-пресет из `/var/lib/loq-power/config.json`.
   * **Мгновенная неблокирующая обратная связь в Noctalia:** демон сам находит `WAYLAND_DISPLAY` по `/run/user/<uid>/noctalia-wayland-*.sock` и неблокирующе через `setpriv` (без PAM-оверхеда `runuser`) одним вызовом шлёт `set <mode>` сразу в `:status` и `:panel` + нативный центральный OSD `noctalia msg osd-show <glyph> <label>` ещё до завершения `tlp`, а по окончании быстрой синк-фазы шлёт `refresh`.
3. **`dbus-monitor` на `org.freedesktop.UDisks2` (`NameOwnerChanged` + `SmartUpdated`):** не D-Bus-активирует выключенный `udisks2.service`; при появлении `udisks2` ждёт закрытия файловых менеджеров и завершения задач (`12 с` debounce + предохранитель от респавна), затем останавливает `gvfs-udisks2-volume-monitor` + `udisks2.service` и переводит несмонтированный `S70 BLADE` в `PS4`.

### Пользовательский демон `hypr-power-mode` (`hypr-power-mode.service`)
* Исходник: [`user/local/bin/hypr-power-mode`](../user/local/bin/hypr-power-mode), юнит: [`user/config/systemd/user/hypr-power-mode.service`](../user/config/systemd/user/hypr-power-mode.service).
* `0 wakeups/s`: слушает `gdbus monitor` (`ActiveProfile`), `udevadm monitor --subsystem-match=power_supply` (fallback с поддержкой `ACAD` + USB-C PD) и Hyprland `.socket2.sock` (`configreloaded>>`).
* Динамически читает текущий `scale` `eDP-1` из `hyprctl -j monitors` и пропускает лишний modeset `hl.monitor(...)`, если частота/разрешение уже совпадают с целевыми.
* Режимы UI: `low` (`power-saver` → 60 Гц, VRR=1, без blur/shadow/anim, opacity 1.0, PipeWire quantum `1024`) и `full` (`balanced`/`performance` → 144 Гц, VRR=3, эффекты ON, opacity `0.95/0.85`, PipeWire quantum `0`).
* Ручной override (`loq-power ui low|full`) сохраняется в `$XDG_RUNTIME_DIR/hypr-power-mode.override`, переживает reload конфига Hyprland и сбрасывается при `loq-power ui auto` или следующей смене `mode`.

### Карта файлов системы и установщика
* Единый источник правды — каталоги `loq-power/`, `system/` и `user/`, а установку выполняет [`install.sh`](../install.sh) (`--all`, `--power`, `--kernel`, `--swap`, `--system`, `--user`):
  * [`loq-power/loq-power`](../loq-power/loq-power) → `/usr/local/bin/loq-power` (тонкий лаунчер `python3 -I`) + `loq-power/loq_power/*.py` → `/usr/local/lib/loq-power/loq_power/` (`constants`, `sysfs`, `state`, `notify`, `hw`, `cpu`, `platform`, `modes`, `watch`, `status`, `cli`).
  * [`system/etc/tlp.d/10-loq-15irx10.conf`](../system/etc/tlp.d/10-loq-15irx10.conf) → `/etc/tlp.d/10-loq-15irx10.conf`.
  * [`system/etc/systemd/system/nvidia-powerd.service.d/10-no-cpufreq-write.conf`](../system/etc/systemd/system/nvidia-powerd.service.d/10-no-cpufreq-write.conf) → `/etc/systemd/system/nvidia-powerd.service.d/10-no-cpufreq-write.conf`.
  * [`system/etc/systemd/system/loq-power.service`](../system/etc/systemd/system/loq-power.service) (`ExecStart=/usr/local/bin/loq-power watch`, `WantedBy=multi-user.target`).
  * [`system/etc/udev/rules.d/99-loq-power.rules`](../system/etc/udev/rules.d/99-loq-power.rules) (`--unit=loq-power-hw-sync`, `hw sync auto -q --no-s70-reset`; PCI `10ec:8168` → `hw r8169 -q`).
  * [`system/usr/lib/systemd/system-sleep/z99-loq-power`](../system/usr/lib/systemd/system-sleep/z99-loq-power) (`+2s` после сна → `hw sync auto -q` с полным усыплением S70).
  * [`system/etc/NetworkManager/dispatcher.d/99-loq-power`](../system/etc/NetworkManager/dispatcher.d/99-loq-power) (смена линка Ethernet → `hw r8169 -q`).
  * `/etc/sudoers.d/loq-power` (генерируется `install.sh --power` и проверяется `visudo -cf`; разрешает без пароля `tdp *`, `fan *`, `battery *`, `cpu *`, `gpu powerd *`, `ec *`).
* Runtime-состояние и постоянный конфиг:
  * `/run/loq-power/state.json` — текущий режим, активный TDP-пресет, статус `nvidia-powerd`, снимок `saved_rapl` (`0644`, читается без `root` и из Noctalia).
  * `/var/lib/loq-power/config.json` — постоянный выбор `fnq_custom_tdp` и пользовательские/отредактированные пресеты `custom_presets` (переживает перезагрузку).
* Хоткей Hyprland (`~/.config/hypr/config/binds.lua`):
  * `SUPER + SHIFT + P` → `noctalia msg panel-toggle local/loq-power:panel` (открыть/закрыть дашборд LOQ Power; переключение режимов — на `Fn+Q` и внутри панели).

---

## 4. Кастомизация Noctalia v5.7

### Конфиг, варианты и важное правило дроп-инов
* **Важно:** Noctalia подгружает **все** `*.toml` файлы из корня `~/.config/noctalia/` по алфавиту как накладываемые слои. Поэтому в корне лежит только рабочий [`user/config/noctalia/config.toml`](../user/config/noctalia/config.toml), а альтернативные варианты и бэкап хранятся в подпапке `~/.config/noctalia/variants/`:
  * `config.variant1-2capsules.toml` *(активен)* — 2 капсулы: слева `[loq_cpu | smart_gpu]`, справа `[loq_power | battery_power]`.
  * `config.variant2-minimal-panel.toml` — ультра-минимальный бар (слева только `launcher` + `clock`, справа `[loq_power | battery_power]`, вся телеметрия в выпадающей панели).
  * `config.backup-before-redesign.toml` — исходный конфиг до переделки.
* Переключение вариантов с горячей перезагрузкой:
  ```bash
  cp ~/.config/noctalia/variants/config.variant2-minimal-panel.toml ~/.config/noctalia/config.toml && noctalia msg config-reload
  cp ~/.config/noctalia/variants/config.variant1-2capsules.toml ~/.config/noctalia/config.toml && noctalia msg config-reload
  ```
* **OSD профилей питания:** в `config.toml` отключён только `[osd.kinds] power_profile = false` (громкость, яркость, Wi-Fi и т.д. работают штатно), а вместо него `loq-power` вызывает нативный центральный `noctalia msg osd-show` с точными подписями для всех 4 режимов (`Low`, `Balanced`, `Performance`, `Custom · game-cool/max/cpu-max`).

### Локальные Luau-плагины (`~/.local/share/noctalia-plugins/`, источник `local-gpu`)

Все плагины работают без пробуждения RTX 5060 из `D3cold` и без чтения NVMe `hwmon`, кэшируют состояние UI (минимум перерисовок для FBC/`PC8`) и открывают общую панель управления по ЛКМ:

1. **`local/loq-power`** (`plugin_api = 60`, [`plugin.toml`](../user/local/share/noctalia-plugins/loq-power/plugin.toml)) — 3 entry-точки с общими Luau-модулями `lib/` (`sys`, `json`, `presets`, `telemetry`, `ui_common`, `tab_main`, `tab_tune`, `tab_monitor`, `keyboard`):
   * **`status`** ([`widget.luau`](../user/local/share/noctalia-plugins/loq-power/widget.luau)):
     * Бейдж активного режима/TDP с цветом темы (`Low` / `Bal` / `Perf` / `Game` / `Max` / `CPU+`).
     * Читает `/run/loq-power/state.json` + sysfs без форков (WMI читает только в `custom`); фоновый тик 15 с (AC) / 25 с (BAT), реальные обновления приходят мгновенно по IPC (`onIpc("set", ...)` и `onIpc("refresh")`).
     * **ЛКМ** — открывает панель `local/loq-power:panel`.
     * **ПКМ** — оптимистично (0 мс задержки, с защитой от двойного клика) переключает бейдж и запускает `loq-power mode <next>`.
   * **`cpu`** ([`cpu.luau`](../user/local/share/noctalia-plugins/loq-power/cpu.luau)):
     * Объединённый блок **CPU + RAM** (`46° · 9.4G`): ищет `coretemp` по `hwmon*/name` (никогда не читает `temp1_input` NVMe) + читает `/proc/meminfo` и дельту `/proc/stat` (0 форков, тик 4 с AC / 10 с BAT).
     * Tooltip: CPU %, CPU °C, Turbo, EPP, Intel RAPL, RAM GiB/%, Swap/zswap.
   * **`panel`** ([`panel.luau`](../user/local/share/noctalia-plugins/loq-power/panel.luau)):
     * Выпадающая интерактивная панель-дашборд (`width = 680`, `height = "content"`, `max_height = 640`, `placement = "attached"`, `keyboard_focus = "exclusive"`), компактная горизонтальная 2-колоночная раскладка с 3 вкладками и полной клавиатурной навигацией (`Tab`/`1–3` вкладки, `←↑↓→`/`hjkl` навигация и слайдеры, `Shift+←/→` шаг ±1, `Enter`/`Space` выбор, `Ctrl+S` сохранить пресет, `Ctrl+R` сброс в сток, `Esc` закрыть):
       * **`Управление`:** компактная строка датчиков, плитки 3 базовых режимов (`Low`/`Balanced`/`Perf`), динамическая сетка custom TDP-пресетов (встроенные + сохранённые пользователем), активная плашка WMI-лимитов мощности и температуры (`CPU °C · GPU °C`), точный слайдер кулеров (шаг 100 RPM + `−`/`+` + `Auto`), переключатель экрана (`Auto`/`60Hz`/`144Hz`) и лимит заряда АКБ (`80% Eco`).
       * **`Тюнинг`:** реал-тайм редактирование всех WMI-лимитов (`CPU PL1/PL2/Cross-Load/Макс. темп.`, `GPU cTGP/Dynamic Boost/Макс. темп.`), тумблер `nvidia-powerd` и менеджер пользовательских пресетов (создание, обновление, сброс встроенных, удаление, привязка к `Fn+Q`).
       * **`Монитор`:** 3 кольцевых индикатора, живой двухсерийный график и таблица RTD3-safe телеметрии (CPU/RAPL, WMI лимиты мощности и **WMI лимиты температуры**, Intel iGPU, RTX 5060 `D3cold`/NVML/VRAM, кулеры, RAM/Swap, питание).
     * **Оптимистичный UI (0 мс отклика)** и **0 пробуждений в фоне** (`onOpen` → быстрый первый замер 400 мс, далее тик 3 с; `onClose` → тики остановлены).
2. **`local/smart-gpu`** v3 (`plugin_api = 42`, [`widget.luau`](../user/local/share/noctalia-plugins/smart-gpu/widget.luau)):
   * Автоматически находит DRM-карту Intel (`0x8086`) и считает загрузку iGPU `%` по дельте `rc6_residency_ms` + `/proc/uptime` (0 форков).
   * В `D3cold` — компактная приглушённая иконка `gpu-usage` без текста (0 перерисовок бара), в tooltip — **живые `%` и частоты/RC6 встройки Intel UHD** + статус `RTX 5060: D3cold (спит, ~0 Вт)`.
   * При активности RTX 5060 на AC — показывает **`58° · 3.4G`** (температура + **VRAM** из одного асинхронного вызова `nvidia-smi` с адаптивным backoff 3 с / 12 с), в tooltip — RTX 5060 (`°C | % | Вт | VRAM`) + живые `%` и частоты Intel UHD iGPU.
   * На батарее NVML-опрос отключён, чтобы dGPU максимально быстро возвращалась в `D3cold`.
3. **`local/battery-power`** v2 (`plugin_api = 42`, [`widget.luau`](../user/local/share/noctalia-plugins/battery-power/widget.luau)):
   * Единый виджет `%` + `Вт` с поддержкой `ACAD` и USB-C PD (`78% · 7.4W` на батарее, `78% · +42W` при зарядке, `78%` с иконкой `battery-eco` при Conservation ~80%).
   * Обновляется также по push-событию `onIpc("refresh")` при смене режима зарядки.

### Полезные команды отладки Noctalia
```bash
# Проверка плагинов и конфигов
noctalia plugins lint ~/.local/share/noctalia-plugins/*
noctalia config validate ~/.config/noctalia/config.toml

# Перезагрузка плагина или конфига без перезапуска оболочки
noctalia msg plugins disable local/loq-power && noctalia msg plugins enable local/loq-power
noctalia msg config-reload

# Проверка IPC и логов (ошибки Luau / UI-дерева пишутся сюда)
noctalia msg plugin local/loq-power:status all refresh
tail -n 40 ~/.cache/noctalia/noctalia.log
```
