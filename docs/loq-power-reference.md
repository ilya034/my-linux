# Сводка оптимизаций энергопотребления — Lenovo LOQ 15IRX10

**Железо:** Intel Core i7-13650HX (6P/12T + 8E, Raptor Lake-S/HX, HM770) + NVIDIA RTX 5060 Mobile (Blackwell) + 32 ГБ DDR5 (2×16) + `nvme0` Micron 2500 (Linux) + `nvme1` XPG GAMMIX S70 BLADE (Windows, не смонтирован) + CSOT T3 `MNF601BA1-4` (1080p 144 Гц, VRR 48–144 Гц, без PSR) + Realtek RTL8168H (`r8169`) + Realtek RTL8852BE (`rtw89_8852be`).
**ОС:** CachyOS (`7.3.8-1-cachyos`), Limine, Hyprland 0.57 (Lua) + Noctalia v5.7 + UWSM, TLP 1.11 + `tlp-pd` + `scx_lavd`.

> Подробное описание архитектуры скриптов (`loq-power`, `hypr-power-mode`), CLI-команд, `Fn+Q` и виджетов/панели Noctalia вынесено в отдельный файл: [`loq-power-architecture.md`](loq-power-architecture.md).

**Замеренный результат (на батарее, 30–40% яркости, Wi-Fi, открыты LibreWolf + AyuGram + clash-verge + agy):**
* **Итого от батареи (`BAT1`):** ~**7.0–9.1 Вт** (в спокойном простое ~`7.0–7.8 Вт`, под активным выводом в терминале ~`9.1 Вт`; до оптимизаций 11–12+ Вт; с 60 Вт·ч ≈ **6.5–8.5 ч**).
* **CPU Package (`RAPL`):** `2.0–2.3 Вт` в простое (`core = 0.34–0.39 Вт`, `gt/iGPU = 0.00 Вт`, `uncore/SA = 1.64–1.89 Вт`, упал с `4.57 Вт`).
* **Глубокие Package C-states при включённом экране:** **`PC8 ≈ 50%`**, **`PC6 ≈ 6%`** (ранее `PC6 = 0%`, `PC8 = 0%`).
* **Платформенный остаток вне CPU (`non-CPU`):** `4.5–5.5 Вт` (IPS-матрица + 2×DDR5 + HM770 PCH + VRM + Wi-Fi + 2×NVMe в `PS4`).

---

## 1. BIOS и прошивка

* **Conservation mode (TLP → `ideapad_acpi` `charge_types = Long_Life`):** ограничение заряда ~75–80% для продления ресурса АКБ (временно до 100%: `loq-power battery full` или кнопка в панели Noctalia).
* **Legion Optimization = Enabled, Undervolt Protection = Disabled:** аппаратная возможность андервольта разблокирована в BIOS (сам андервольт пока **отложен**, `intel-undervolt.service` выключен; шаблон с безопасным стартом `enable no` лежит в [`system/etc/intel-undervolt.conf`](../system/etc/intel-undervolt.conf)).

---

## 2. Ядро, загрузчик, модули и системные демоны

### `/etc/default/limine` (бэкапы: `/etc/default/limine.bak-stage2`, `/etc/default/limine.bak-swap`)
* `nowatchdog` — отключён программный/NMI watchdog (`kernel.nmi_watchdog = 0`).
* `zswap.enabled=1 zswap.compressor=zstd zswap.max_pool_percent=20 zswap.shrinker_enabled=0` — сжатый swap в RAM без принудительного вытеснения холодных страниц на SSD (`zram` отключён пустым `/etc/systemd/zram-generator.conf`).
* `resume=UUID=... resume_offset=3490332` — гибернация в Btrfs swapfile (`/swap/swapfile`, 32 GiB, `resume_offset` сверен через `btrfs inspect-internal map-swapfile`).
* `intel_idle.no_acpi=1` — на Raptor Lake-S/HX у `intel_idle` нет встроенной таблицы, поэтому запрет `_CST` переводит cpuidle на `acpi_idle` с более низкими порогами residency (`C2: 381→254 µs`, `C3/MWAIT 0x60: 3144→2096 µs`), что открывает вход в `PC6/PC8` (альтернатива с явным отключением `intel_idle` — `intel_idle.max_cstate=0`). Замерить C-states можно через `sudo loq-power hw bench`.

### `/etc/modprobe.d/`
* **`/etc/modprobe.d/nvidia-power.conf`:** `options nvidia NVreg_EnableS0ixPowerManagement=1` (RTD3 / `D3cold` и `PreserveVideoMemoryAllocations=2` активны по умолчанию).
* **`/etc/modprobe.d/i915-power.conf`:** `options i915 enable_guc=3 enable_fbc=1 enable_dc=4 edp_vswing=1`
  * GuC `70.49.4` + HuC `7.9.3` + **GuC SLPC** + RC включены (нужно для `INTEL_GPU_POWER_PROFILE_ON_SAV=power_saving`);
  * `FBC` сжимает статический экран (`Compressing: yes`); `DC3→DC5` работает при `DPMS off` (PSR матрицей аппаратно не поддерживается);
  * `edp_vswing=1` — пониженный размах напряжения eDP (200 mV вместо 400 mV).
* **`/etc/modprobe.d/loq-blacklist.conf`:** `blacklist xe` (не грузится впустую 4.7 МБ рядом с `i915`). `ahci` намеренно **не** в блэклисте — он переводит пустой SATA `00:17.0` в `D3hot suspended`.
* **`/etc/modprobe.d/lenovo-wmi-fans.conf`:** `options lenovo_wmi_other expose_all_fans=1 relax_fan_constraint=1` — открывает нативный `hwmon` кулеров (`fan1_input`/`fan2_input`, `fan1_target`/`fan2_target`, шаг 100 RPM) на BIOS `R3CN44WW` без сторонних EC-модулей. *(Особенность EC Lenovo: запись `0` в любой `fanX_target` переводит в авто сразу оба кулера; `loq-power fan` синхронно сбрасывает оба канала.)*

### Планировщик, swap и системные демоны
* **`/etc/scx_loader.toml` (`scx_loader.service`):** `scx_lavd --autopower` — складывает лёгкую нагрузку на E-ядра и следует за профилем питания.
* **`thermald.service`:** активен, управляет теплопакетом Intel.
* **`bpftune-git`:** удалён (постоянно тратил ~1.2% CPU и таймеры в фоне).
* **`nvidia-powerd.service`:** автозапуск выключен (`disable`), управляется динамически через `loq-power`:
  * В драйвере `620.85.02` его модуль `AutoFL`/`DLSteer` раз в секунду пытался зажать `scaling_max_freq` всех ядер CPU до базовых `2.6 / 1.9 ГГц` и ел ~1.4% CPU в фоне.
  * Но без `nvidia-powerd` RTX 5060 Mobile заперта в потолке VBIOS **`45 Вт`** даже при `gpu_nv_ctgp = 100`.
  * Решение: drop-in `/etc/systemd/system/nvidia-powerd.service.d/10-no-cpufreq-write.conf` (`ReadOnlyPaths=/sys/devices/system/cpu/cpufreq` + фильтр спама в `journald`), а сам демон остаётся **выключенным** на батарее, в дефолтном AC-режиме `balanced` и в `cpu-max` (0% CPU в фоне), и запускается только в `performance` на AC и игровых TDP-модах (`game-cool`, `max`).
* **`/etc/sysctl.d/99-loq-swap.conf`:** `vm.swappiness = 15`, `vm.page-cluster = 1` — перекрывает zram-дефолты CachyOS (`100` / `0`) под связку `zswap + /swap/swapfile`.
* **Btrfs (`/etc/fstab`):** `noatime,compress=zstd:1` на рабочих сабволюмах (`/@swap` без `compress` под swapfile), `/tmp` в `tmpfs`.

---

## 3. CPU, iGPU, dGPU, PCIe, USB и NVMe

### TLP (`/etc/tlp.d/10-loq-15irx10.conf`)
* Автопереключение `TLP_AUTO_SWITCH=1`: на сети (**`AC / USB-C PD`**) по умолчанию включается тихий **`balanced`** (`BAL`), на батарее — **`low`** (`SAV`).
* **Lenovo EC `platform_profile`:** `PLATFORM_PROFILE_ON_PRF/BAL/SAV=""` (явно пустые строки для перекрытия `/usr/share/tlp/defaults.conf`) — EC-профилем управляет исключительно `loq-power`, что убирает красную вспышку диода при переходе `balanced → custom` и исключает гонки TLP ↔ `loq-power`.
* **CPU (`intel_pstate` HWP):**
  * `PRF` (`performance`): `powersave` + `EPP=performance`, `max_perf=100`, `boost=1`, `hwp_dyn_boost=1`.
  * `BAL` (`balanced`, дефолт AC): `powersave` + `EPP=balance_performance`, `max_perf=100`, `boost=1`, `hwp_dyn_boost=1`.
  * `SAV` (`low`, дефолт BAT): `powersave` + `EPP=power`, `max_perf=38`, `boost=0`, `hwp_dyn_boost=0`. Дополнительно `loq-power` пиннит `user.slice` на **E-ядра (`12-19`)** и ставит **RAPL `12/20 Вт`** (при выходе в `balanced`/`performance` RAPL MSR + MMIO автоматически восстанавливаются, а `scaling_max_freq` разжимается до `4.7–4.9 ГГц`, обходя баг `intel_pstate` в ядре 7.3).
* **Intel iGPU (автопоиск DRM `0x8086`):**
  * `PRF/BAL`: `base`, `300 / 1550 / 1550 МГц`.
  * `SAV`: `power_saving`, `300 / 500 / 500 МГц` (в простое `gt = 0.00 Вт`).
* **PCIe / Runtime PM / Сеть / Аудио / USB:**
  * `PCIE_ASPM`: `default` (PRF) / `powersave` (BAL) / `powersupersave` (SAV).
  * `RUNTIME_PM`: `auto` на всех профилях (`PRF/BAL/SAV`), при этом `RUNTIME_PM_DENYLIST="00:01.0 01:00.0 01:00.1"` держит PEG010 + RTX 5060 + её HDMI-аудио вне контроля TLP, чтобы RTX 5060 оставалась в `auto` (`D3cold`) даже на проводе.
  * `SOUND_POWER_SAVE=1` на всех профилях + `SOUND_POWER_SAVE_CONTROLLER=Y` (держит `01:00.1` NVIDIA HDMI и `00:1f.3` Intel HDA в `D3cold`/`D3hot`).
  * `WIFI_PWR_ON_SAV=on`, `WOL_DISABLE=Y`, `DEVICES_TO_DISABLE_ON_SAV_NOT_IN_USE="bluetooth"` (пустой BT гасится на батарее → `1-14` уходит в `suspended`).
  * `USB_AUTOSUSPEND=1`, `USB_EXCLUDE_AUDIO=1`, `USB_EXCLUDE_BTUSB=0`, `USB_EXCLUDE_PHONE=0`.
  * `MAX_LOST_WORK_SECS_ON_SAV=60`.

### Аппаратные фиксы C-states (автоматически поддерживаются `loq-power`)
* **Realtek RTL8168H (`r8169`):** принудительное включение `l1_aspm`, `l1_1_aspm`, `l1_2_aspm`, `l1_1_pcipm`, `l1_2_pcipm` и запрет `d3cold_allowed=0` на старте (udev), после переключений TLP, после выхода из сна и при смене Ethernet-линка (`L1/L1.2` + `D3hot` сохраняют `PC6/PC8`, а запрет `D3cold` предотвращает зависание PHY с `-110 ETIMEDOUT` / `NO-CARRIER` при пробуждении).
* **Intel PMC `PMC0:XHCI` (`LTR_IGNORE`):** на батарее и в режиме `low` включается `LTR_IGNORE=1`, чтобы USB-контроллер не держал SoC вне `PC8`.
* **Изоляция dGPU (вся сессия по умолчанию на Intel iGPU):**
  * `/etc/udev/rules.d/99-gpu-symlinks.rules` → `/dev/dri/intel-igpu`, `/dev/dri/nvidia-dgpu`.
  * `~/.config/uwsm/env` + `~/.config/uwsm/env-hyprland`: `AQ_DRM_DEVICES=/dev/dri/intel-igpu`, `VK_LOADER_DRIVERS_SELECT=*intel*`, `LIBVA_DRIVER_NAME=iHD`.
  * Запуск игр и тяжёлого софта на RTX 5060: `~/.local/bin/prime-run`.
* **NVMe (`Micron 2500` + `S70 BLADE`):**
  * Оба диска укладываются в дефолтный APST 100 мс, `L1.2+` включён.
  * *Проблема `S70 BLADE` (InnoGrit IG5236):* SMART/hwmon-опросы (`sensors`, `smartctl`, `udisksd`) будят диск на **~+2.5–4 Вт**, причём прошивка продолжает рапортовать `PS4`, из-за чего обычный `set-feature -V 4` не срабатывает. Поэтому все наши скрипты и виджеты Noctalia никогда не читают `hwmon` NVMe, а демон `loq-power watch` автоматически ловит запуск/SMART-опросы `udisks2`, ждёт 12 с после закрытия GUI-файловых менеджеров, мягко останавливает `gvfs-udisks2-volume-monitor` + `udisks2.service` и переводит несмонтированный диск через `nvme reset + set-feature -V 4` в реальный `PS4` (20 мВт).

---

## 4. Hyprland, PipeWire, сон и приложения

* **Экран и эффекты (`hypr-power-mode`, привязаны к режиму `low` ↔ `balanced`/`performance`):**
  * В `low`: `1920x1080@60`, `misc.vrr = 1` (48–60 Гц), `blur/shadow/animations = false`, `opacity = 1.0`, PipeWire `clock.force-quantum = 1024`.
  * В `balanced`/`performance`: `1920x1080@144`, `misc.vrr = 3`, `blur/shadow/animations = true`, `opacity = 0.95/0.85`, PipeWire `clock.force-quantum = 0`.
* **`~/.config/hypr/config/misc.lua`:** `render.direct_scanout = 1` (полноэкранное видео и игры в обход композитора).
* **Сон и гибернация (`~/.config/hypr/hypridle.conf` + `sleep.conf.d` + `logind.conf.d`):**
  * 150 с → яркость 15% + гасит подсветку клавиатуры; 300 с → lock; 360 с → `dpms off`;
  * 600 с на батарее (через `loq-power hw on-ac`, проверяются и `ACAD`, и USB-C PD) → `suspend-then-hibernate` (гибернация через 30 мин);
  * 1800 с на AC / USB-C PD → `suspend`. Закрытие крышки на батарее → `suspend-then-hibernate`.
* **Noctalia:** все виджеты кэшируют состояние UI (не вызывают холостых перерисовок бара, сбивающих FBC и `PC8`), не используют встроенный `sysmon` для GPU и никогда не будят RTX 5060 из `D3cold`.
* **LibreWolf (`~/.config/librewolf/librewolf/librewolf.overrides.cfg`):** `sessionstore.interval = 120000`, `dom.min_background_timeout_value = 5000`, `tabs.unloadOnLowMemory = true`.

---

## 5. Заметки на будущее

1. **Андервольт CPU:** BIOS уже разблокирован (*Legion Optimization* ON, *Undervolt Protection* OFF), конфиг лежит в `/etc/intel-undervolt.conf`. Когда дойдут руки — прогнать стресс-тест на 4.9 ГГц от AC, включить `intel-undervolt.service` и добавить `/usr/bin/intel-undervolt apply` в `/usr/lib/systemd/system-sleep/z99-loq-power`.
2. **Фоновые процессы:**
   * Закрытие GUI-окна `clash-verge` убирает пробуждения `WebKitWebProcess` (~0.7% CPU) без отключения системного `clash-verge-service.service`.
   * `avahi-daemon.service` можно отключить, если не нужен mDNS (`.local`).
3. **На что смотреть при скачках ватт на батарее:** активный Bluetooth (`+1.5–2 Вт` при аудиопотоке), подсветка клавиатуры (`+0.6–0.8 Вт`), вкладки с анимацией/видео (`i915` > 10 IRQ/s сбивает FBC и `PC8`).
