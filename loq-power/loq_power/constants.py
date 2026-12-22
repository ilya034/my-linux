"""Constants, sysfs paths, mode/TDP/WMI specs, and thresholds for loq-power."""

from __future__ import annotations

import re
from pathlib import Path
from typing import Any

# ---------------------------------------------------------------------------
# Entrypoint, sysfs, runtime state & service paths
# ---------------------------------------------------------------------------

INSTALLED_BIN = Path("/usr/local/bin/loq-power")

POWER_SUPPLY_DIR = Path("/sys/class/power_supply")
WMI_OTHER_DIR = Path("/sys/class/firmware-attributes/lenovo-wmi-other-0/attributes")
RAPL_PKG = Path("/sys/class/powercap/intel-rapl:0")
RAPL_MMIO = Path("/sys/class/powercap/intel-rapl-mmio:0")
BAT_DIR = Path("/sys/class/power_supply/BAT1")
DGPU_PCI = Path("/sys/bus/pci/devices/0000:01:00.0")
CPU0_FREQ = Path("/sys/devices/system/cpu/cpu0/cpufreq")
INTEL_PSTATE = Path("/sys/devices/system/cpu/intel_pstate")
PMC_DIR = Path("/sys/kernel/debug/pmc_core")

STATE_DIR = Path("/run/loq-power")
STATE_FILE = STATE_DIR / "state.json"
LOCK_FILE = STATE_DIR / "sync.lock"
SUPPRESS_FILE = STATE_DIR / "watch.suppress"
EC_ECHO_FILE = STATE_DIR / "ec.echo"

CONFIG_DIR = Path("/var/lib/loq-power")
CONFIG_FILE = CONFIG_DIR / "config.json"
DEFAULT_FNQ_TDP = "game-cool"
EC_DEBOUNCE_S = 0.15

OSD_ICONS = {
    "low": "leaf",
    "balanced": "bolt",
    "performance": "flame",
    "game-cool": "device-gamepad-2",
    "max": "rocket",
    "cpu-max": "cpu",
    "custom": "adjustments",
}

DBUS_DEST = "org.freedesktop.UPower.PowerProfiles"
DBUS_PATH = "/org/freedesktop/UPower/PowerProfiles"
UDISKS_DEST = "org.freedesktop.UDisks2"
UDISKS_SERVICE = "udisks2.service"
GVFS_UDISKS_SERVICE = "gvfs-udisks2-volume-monitor.service"
NVIDIA_POWERD_SERVICE = "nvidia-powerd.service"
NVIDIA_POWERD_DROPIN = Path("/etc/systemd/system/nvidia-powerd.service.d/10-no-cpufreq-write.conf")
TLP_LOCK_FILE = Path("/run/tlp/lock_tlp")

UDISKS_GUI_CLIENTS = (
    "nautilus",
    "dolphin",
    "thunar",
    "nemo",
    "pcmanfm",
    "pcmanfm-qt",
    "caja",
    "cosmic-files",
    "gparted",
    "gpartedbin",
    "gnome-disks",
    "baobab",
    "kde-partitionmanager",
)

S70_AUTO_SLEEP_DELAY_S = 12.0
S70_POLL_INTERVAL_S = 5.0
S70_CIRCUIT_WINDOW_S = 90.0
S70_CIRCUIT_MAX_ATTEMPTS = 3
S70_CIRCUIT_BACKOFF_S = 300.0

R8169_ASPM_ATTRS = ("l1_aspm", "l1_1_aspm", "l1_2_aspm", "l1_1_pcipm", "l1_2_pcipm")

# ---------------------------------------------------------------------------
# Mode & TDP definitions
# ---------------------------------------------------------------------------

MODE_ORDER = ("low", "balanced", "performance")

MODE_ALIASES = {
    "low": "low",
    "power-saver": "low",
    "low-power": "low",
    "eco": "low",
    "quiet": "low",
    "balanced": "balanced",
    "bal": "balanced",
    "performance": "performance",
    "perf": "performance",
}

MODE_TO_TLP = {
    "low": "power-saver",
    "balanced": "balanced",
    "performance": "performance",
}

TLP_TO_MODE = {
    "power-saver": "low",
    "balanced": "balanced",
    "performance": "performance",
}

MODE_TO_EC = {
    "low": "low-power",
    "balanced": "balanced",
    "performance": "performance",
}

EC_TO_MODE = {
    "low-power": "low",
    "balanced": "balanced",
    "performance": "performance",
    "max-power": "performance",
}

LOW_RAPL_WATTS = (12, 20)
STOCK_RAPL_FALLBACK = {
    "balanced": (65, 125),
    "performance": (95, 162),
}

MODE_META = {
    "low": (
        "Low",
        "EC low-power, E-cores (12-19), RAPL 12/20W, Turbo OFF, iGPU 500 MHz, UI 60Hz",
        "battery-level-30-symbolic",
    ),
    "balanced": (
        "Balanced",
        "EC balanced, all 20 threads, Turbo 4.7–4.9 GHz, powerd OFF, UI 144Hz",
        "power-profile-balanced-symbolic",
    ),
    "performance": (
        "Performance",
        "EC performance, all 20 threads, Turbo 4.7–4.9 GHz, powerd ON (AC), UI 144Hz",
        "power-profile-performance-symbolic",
    ),
}

ATTR_MAP = {
    "pl1": ("ppt_pl1_spl", "CPU PL1 sustained (W)"),
    "pl2": ("ppt_pl2_sppt", "CPU PL2 short-term (W)"),
    "cl": ("ppt_cpu_cl", "CPU cross-load w/ GPU (W)"),
    "tau": ("ppt_pl1_tau", "CPU PL1 tau window (s)"),
    "cpu_temp": ("cpu_temp", "CPU thermal limit (°C)"),
    "gpu": ("gpu_nv_ctgp", "GPU cTGP base (W)"),
    "ppab": ("gpu_nv_ppab", "GPU Dynamic Boost PPAB (W)"),
    "gpu_temp": ("gpu_temp", "GPU thermal limit (°C)"),
    "gpu_cpu_boost": ("gpu_nv_cpu_boost", "GPU->CPU boost (W)"),
    "ac_offset": ("gpu_nv_ac_offset", "GPU AC baseline offset (W)"),
}

FAN_MIN_SAFE_RPM = 1500
FAN_MAX_SAFE_RPM = 6000

TDP_PRESETS: dict[str, dict[str, Any]] = {
    "game-cool": {
        "desc": "Игры без перегрева CPU (CPU 55/85W, CL 45W, τ56s, 97°C | GPU 95+15W, 87°C | powerd ON)",
        "base_mode": "performance",
        "wmi": {"pl1": 55, "pl2": 85, "cl": 45, "tau": 56, "cpu_temp": 97, "gpu": 95, "ppab": 15, "gpu_temp": 87},
        "powerd": True,
    },
    "max": {
        "desc": "Максимум CPU+GPU (CPU 85/157W, CL 65W, τ56s, 97°C | GPU 100+15W, 87°C | powerd ON)",
        "base_mode": "performance",
        "wmi": {"pl1": 85, "pl2": 157, "cl": 65, "tau": 56, "cpu_temp": 97, "gpu": 100, "ppab": 15, "gpu_temp": 87},
        "powerd": True,
    },
    "cpu-max": {
        "desc": "Максимум CPU без dGPU (CPU 85/145W, CL 70W, τ56s, 97°C | GPU 50+10W, 87°C | powerd OFF)",
        "base_mode": "performance",
        "wmi": {"pl1": 85, "pl2": 145, "cl": 70, "tau": 56, "cpu_temp": 97, "gpu": 50, "ppab": 10, "gpu_temp": 87},
        "powerd": False,
    },
}

PRESET_WMI_KEYS = ("pl1", "pl2", "cl", "tau", "cpu_temp", "gpu", "ppab", "gpu_temp")
PRESET_NAME_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,19}$")
RESERVED_PRESET_NAMES = frozenset({
    "stock", "custom", "low", "balanced", "performance",
    "auto", "default", "list", "apply", "set", "save", "delete", "rapl",
})
