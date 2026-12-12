# my-linux — Lenovo LOQ 15IRX10 (CachyOS + Hyprland + Noctalia)

Конфиги, скрипты, плагины Noctalia и документация по управлению питанием (`loq-power`) и оптимизации энергопотребления на **Lenovo LOQ 15IRX10** (Intel Core i7-13650HX + NVIDIA RTX 5060 Mobile).

## Структура

- `docs/`
  - [`loq-power-architecture.md`](docs/loq-power-architecture.md) — архитектура `loq-power`, CLI-шпаргалка, демоны (`loq-power watch`, `hypr-power-mode`), кастомизация и плагины Noctalia.
  - [`loq-power-reference.md`](docs/loq-power-reference.md) — сводка системных оптимизаций (BIOS, Limine, `modprobe.d`, TLP, C-states/PC8, NVMe, сон/гибернация, замеры ватт).
- `loq-power/` — исходники и установщики (`~/.local/share/loq-power-setup/`): `loq-power`, `install-unified-loq-power.sh`, `install-stage2-kernel.sh`, `install-swap-tuning.sh`, `verify-stage2.sh`, `check-undervolt.sh` и базовые конфиги.
- `system/` — снапшот системных файлов из `/etc/` и `/usr/lib/systemd/system-sleep/` (`tlp.d`, `modprobe.d`, `udev/rules.d`, `systemd`, `sysctl.d`, `scx_loader.toml`, `NetworkManager/dispatcher.d`, `intel-undervolt.conf`).
- `user/` — пользовательские скрипты, плагины и конфиги:
  - `user/local/bin/` — `hypr-power-mode`, `prime-run`.
  - `user/local/share/noctalia-plugins/` — плагины `loq-power`, `smart-gpu`, `battery-power`.
  - `user/config/` — `noctalia/config.toml`, `systemd/user/hypr-power-mode.service`, `uwsm/env*`, `hypr/hypridle.conf`.
