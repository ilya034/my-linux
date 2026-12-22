# my-linux — Lenovo LOQ 15IRX10 (CachyOS + Hyprland + Noctalia)

Конфиги, скрипты, плагины Noctalia и документация по управлению питанием (`loq-power`) и оптимизации энергопотребления на **Lenovo LOQ 15IRX10** (Intel Core i7-13650HX + NVIDIA RTX 5060 Mobile).

## Структура

- [`install.sh`](install.sh) — единый идемпотентный установщик (`--all`, `--power`, `--kernel`, `--swap`, `--system`, `--user`). Ставит файлы напрямую из `loq-power/`, `system/` и `user/` без дубликатов.
- `docs/`
  - [`loq-power-architecture.md`](docs/loq-power-architecture.md) — архитектура `loq-power`, CLI-шпаргалка, демоны (`loq-power watch`, `hypr-power-mode`), кастомизация и плагины Noctalia.
  - [`loq-power-reference.md`](docs/loq-power-reference.md) — сводка системных оптимизаций (BIOS, Limine, `modprobe.d`, TLP, C-states/PC8, NVMe, сон/гибернация, замеры ватт).
- `loq-power/`
  - [`loq-power`](loq-power/loq-power) + `loq_power/` — модульный CLI и zero-polling демон управления питанием (`/usr/local/bin/loq-power` + `/usr/local/lib/loq-power/loq_power/`).
  - [`check-undervolt.sh`](loq-power/check-undervolt.sh) — read-only проверка разблокировки андервольта CPU (MSR `0x194` / `0x150`).
- `system/` — единственный источник правды для системных файлов (`/etc/` и `/usr/lib/systemd/system-sleep/`): `tlp.d`, `modprobe.d`, `udev/rules.d`, `systemd`, `sysctl.d`, `scx_loader.toml`, `NetworkManager/dispatcher.d`, `intel-undervolt.conf`.
- `user/` — пользовательские скрипты, плагины и конфиги:
  - `user/local/bin/` — `hypr-power-mode`, `prime-run`.
  - `user/local/share/noctalia-plugins/` — плагины `loq-power` (с общими модулями `lib/*.luau`), `smart-gpu`, `battery-power`.
  - `user/config/` — `noctalia/config.toml`, `systemd/user/hypr-power-mode.service`, `uwsm/env*`, `hypr/hypridle.conf`.
- `tests/` — автотесты Python (`unittest`) и Luau-плагинов Noctalia.

## Установка

```bash
./install.sh --power   # только loq-power, TLP, drop-in nvidia-powerd и хуки
./install.sh --user    # только пользовательские скрипты, конфиги и плагины Noctalia (без root)
./install.sh --all     # полная установка всего стека
```
