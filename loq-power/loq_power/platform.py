"""TLP control, Lenovo EC/WMI/Fans, nvidia-powerd, battery charge mode, and UI proxy."""

from __future__ import annotations

import glob
import os
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path
from typing import Any

from .constants import (
    ATTR_MAP,
    BAT_DIR,
    FAN_MAX_SAFE_RPM,
    FAN_MIN_SAFE_RPM,
    MODE_ORDER,
    NVIDIA_POWERD_DROPIN,
    NVIDIA_POWERD_SERVICE,
    PRESET_WMI_KEYS,
    TLP_LOCK_FILE,
    TLP_TO_MODE,
    WMI_OTHER_DIR,
)
from .notify import push_noctalia_refresh
from .state import load_state, mark_ec_echo, sync_lock, update_state
from .sysfs import (
    ensure_root,
    get_service_state,
    is_on_ac,
    iter_proc_comms,
    read_text,
    read_tlp_profile,
    run_cmd,
    write_text,
)


# ---------------------------------------------------------------------------
# TLP Profile Control
# ---------------------------------------------------------------------------

def is_tlp_running() -> bool:
    if TLP_LOCK_FILE.exists():
        return True
    return any(comm == "tlp" for _, comm in iter_proc_comms())


def wait_for_tlp_settle(timeout_s: float = 2.5) -> None:
    deadline = time.monotonic() + timeout_s
    spawn_deadline = min(deadline, time.monotonic() + 0.12)
    while not is_tlp_running() and time.monotonic() < spawn_deadline:
        time.sleep(0.02)
    while time.monotonic() < deadline and is_tlp_running():
        time.sleep(0.03)


def set_tlp_profile(profile: str, wait_settle: bool = True, quiet: bool = False) -> bool:
    cur = read_tlp_profile()
    if cur == profile:
        if not quiet:
            print(f"[OK] TLP profile already {profile}")
        return False
    if shutil.which("tlpctl"):
        res = run_cmd(["tlpctl", "set", profile], timeout=10.0)
        if res.returncode == 0:
            if not quiet:
                print(f"[OK] TLP profile (tlpctl) -> {profile}")
            if wait_settle:
                wait_for_tlp_settle()
            return True
        if not quiet:
            print(f"[WARN] tlpctl set {profile} failed ({res.stderr.strip()}), trying tlp CLI...", file=sys.stderr)
    if shutil.which("tlp"):
        res = run_cmd(["tlp", profile], timeout=15.0)
        if res.returncode == 0:
            if not quiet:
                print(f"[OK] TLP profile (tlp) -> {profile}")
            return True
    return False


def read_current_mode() -> str:
    tlp_prof = read_tlp_profile()
    if tlp_prof in TLP_TO_MODE:
        return TLP_TO_MODE[tlp_prof]
    state_mode = load_state().get("mode")
    if state_mode in MODE_ORDER:
        return str(state_mode)
    return "balanced" if is_on_ac() else "low"


# ---------------------------------------------------------------------------
# nvidia-powerd Control
# ---------------------------------------------------------------------------

def set_nvidia_powerd(enable: bool, quiet: bool = False, allow_on_battery: bool = False) -> None:
    """Start or stop nvidia-powerd.service (lifts RTX 5060 Mobile 45 W VBIOS cap to cTGP).

    Automatic mode/TDP calls never start nvidia-powerd on battery to avoid ~1.4% CPU drain.
    """
    if not shutil.which("systemctl"):
        return
    if enable and not allow_on_battery and not is_on_ac():
        enable = False
    state = get_service_state(NVIDIA_POWERD_SERVICE)
    if enable:
        if not NVIDIA_POWERD_DROPIN.exists() and not quiet:
            print(
                f"[WARN] {NVIDIA_POWERD_DROPIN} missing: nvidia-powerd AutoFL may clamp CPU scaling_max_freq!",
                file=sys.stderr,
            )
        if state != "active":
            res = run_cmd(["systemctl", "start", NVIDIA_POWERD_SERVICE], timeout=10.0)
            if res.returncode == 0:
                update_state(powerd=True)
                if not quiet:
                    print("[OK] nvidia-powerd.service -> started (GPU cTGP > 45 W unlocked)")
            elif not quiet:
                print(f"[WARN] Failed to start {NVIDIA_POWERD_SERVICE}: {res.stderr.strip()}", file=sys.stderr)
        else:
            update_state(powerd=True)
            if not quiet:
                print("[OK] nvidia-powerd.service already active (GPU cTGP > 45 W unlocked)")
    else:
        if state == "active":
            res = run_cmd(["systemctl", "stop", NVIDIA_POWERD_SERVICE], timeout=10.0)
            if res.returncode == 0:
                update_state(powerd=False)
                if not quiet:
                    print("[OK] nvidia-powerd.service -> stopped (0% background CPU)")
            elif not quiet:
                print(f"[WARN] Failed to stop {NVIDIA_POWERD_SERVICE}: {res.stderr.strip()}", file=sys.stderr)
        else:
            update_state(powerd=False)


# ---------------------------------------------------------------------------
# Lenovo EC platform_profile & WMI Firmware Attributes
# ---------------------------------------------------------------------------

def find_platform_profile_dir() -> Path | None:
    candidates = sorted(glob.glob("/sys/class/platform-profile/platform-profile-*"))
    for c in candidates:
        p = Path(c)
        if read_text(p / "name") == "lenovo-wmi-gamezone":
            return p
    return Path(candidates[0]) if candidates else None


def get_wmi_attr_info(attr_name: str) -> dict[str, object]:
    d = WMI_OTHER_DIR / attr_name
    return {
        "exists": d.is_dir(),
        "cur": read_text(d / "current_value"),
        "min": read_text(d / "min_value"),
        "max": read_text(d / "max_value"),
        "def": read_text(d / "default_value"),
    }


def set_ec_profile(profile_name: str, quiet: bool = False) -> None:
    pdir = find_platform_profile_dir()
    if not pdir:
        sys.exit("Error: /sys/class/platform-profile not found.")
    choices = read_text(pdir / "choices").split()
    if profile_name not in choices:
        sys.exit(f"Error: EC profile '{profile_name}' not in available choices: {', '.join(choices)}")
    mark_ec_echo(profile_name, 2.0, replace=True)
    write_text(pdir / "profile", profile_name)
    if not quiet:
        print(f"[OK] Lenovo EC profile ({read_text(pdir / 'name')}) -> {profile_name}")


def sync_ec_profile_safe(profile_name: str, quiet: bool = False) -> None:
    """Write Lenovo EC platform_profile if needed, never aborting the watch daemon on firmware refusal."""
    pdir = find_platform_profile_dir()
    if not pdir:
        return
    cur = read_text(pdir / "profile", "")
    if cur == profile_name:
        return
    choices = read_text(pdir / "choices", "").split()
    if choices and profile_name not in choices:
        return
    mark_ec_echo(profile_name, 2.5, replace=True)
    try:
        write_text(pdir / "profile", profile_name)
        if not quiet:
            print(f"[OK] Lenovo EC profile ({read_text(pdir / 'name')}) -> {profile_name}")
    except OSError as exc:
        if not quiet:
            print(f"[WARN] Lenovo EC profile -> {profile_name} skipped ({exc})", file=sys.stderr)


def read_current_wmi_values() -> dict[str, int]:
    """Read current live WMI values (falling back to default_value) for preset-managed keys."""
    vals: dict[str, int] = {}
    if not WMI_OTHER_DIR.is_dir():
        return vals
    for key in PRESET_WMI_KEYS:
        attr_name, _ = ATTR_MAP[key]
        info = get_wmi_attr_info(attr_name)
        if not info["exists"]:
            continue
        raw = str(info["cur"])
        if not raw.lstrip("-").isdigit():
            raw = str(info["def"])
        if raw.lstrip("-").isdigit():
            vals[key] = int(raw)
    return vals


def validate_wmi_values(values: dict[str, int]) -> None:
    if not WMI_OTHER_DIR.is_dir():
        return
    for key, val in values.items():
        attr_name, _ = ATTR_MAP[key]
        info = get_wmi_attr_info(attr_name)
        if not info["exists"]:
            continue
        min_v = int(str(info["min"]))
        max_v = int(str(info["max"]))
        if not (min_v <= val <= max_v):
            sys.exit(f"Error: {key} ({attr_name})={val} out of range [{min_v}..{max_v}]")


def set_wmi_values(values: dict[str, int], quiet: bool = False) -> None:
    if not WMI_OTHER_DIR.is_dir():
        sys.exit("Error: lenovo-wmi-other-0 firmware attributes not found.")
    validate_wmi_values(values)
    pdir = find_platform_profile_dir()
    if pdir and read_text(pdir / "profile") != "custom":
        set_ec_profile("custom", quiet=quiet)
    for key, val in values.items():
        attr_name, label = ATTR_MAP[key]
        info = get_wmi_attr_info(attr_name)
        if not info["exists"]:
            if not quiet:
                print(f"[WARN] Attribute {attr_name} not available on this firmware, skipping.")
            continue
        write_text(WMI_OTHER_DIR / attr_name / "current_value", str(val))
        new_val = read_text(WMI_OTHER_DIR / attr_name / "current_value")
        if not quiet:
            print(f"[OK] {label}: {new_val} (range {info['min']}..{info['max']})")


# ---------------------------------------------------------------------------
# Lenovo WMI Fans (lenovo_wmi_other hwmon)
# ---------------------------------------------------------------------------

def find_fan_hwmon_dir() -> Path | None:
    """Locate lenovo_wmi_other hwmon directory (never reads NVMe/GPU sensors)."""
    hwmon_root = Path("/sys/class/hwmon")
    if not hwmon_root.is_dir():
        return None
    for entry in sorted(hwmon_root.glob("hwmon*")):
        if read_text(entry / "name", "") == "lenovo_wmi_other":
            return entry
    return None


def _fan_indices(hwmon_dir: Path) -> list[int]:
    indices: list[int] = []
    for p in hwmon_dir.glob("fan*_input"):
        m = re.match(r"^fan(\d+)_input$", p.name)
        if m:
            indices.append(int(m.group(1)))
    return sorted(indices)


def read_fan_status() -> dict[str, Any]:
    hwmon_dir = find_fan_hwmon_dir()
    if not hwmon_dir:
        return {"available": False, "writable": False, "hwmon": None, "fans": []}
    fans: list[dict[str, Any]] = []
    writable = False
    for idx in _fan_indices(hwmon_dir):
        in_raw = read_text(hwmon_dir / f"fan{idx}_input", "")
        div_raw = read_text(hwmon_dir / f"fan{idx}_div", "")
        tgt_path = hwmon_dir / f"fan{idx}_target"
        tgt_raw = read_text(tgt_path, "") if tgt_path.exists() else ""
        if tgt_path.exists():
            writable = True
        fans.append({
            "index": idx,
            "rpm": int(in_raw) if in_raw.isdigit() else None,
            "div": int(div_raw) if div_raw.isdigit() else 100,
            "target": int(tgt_raw) if tgt_raw.isdigit() else None,
        })
    return {
        "available": bool(fans),
        "writable": writable,
        "hwmon": hwmon_dir,
        "fans": fans,
    }


def format_fan_summary(ec_prof: str | None = None) -> str:
    info = read_fan_status()
    if not info["available"]:
        return "N/A (load lenovo_wmi_other with expose_all_fans=1 relax_fan_constraint=1)"
    rpm_parts = [
        f"Fan{f['index']}={f['rpm'] if f['rpm'] is not None else '?'} RPM"
        for f in info["fans"]
    ]
    if ec_prof is None:
        pdir = find_platform_profile_dir()
        ec_prof = read_text(pdir / "profile", "") if pdir else ""
    targets = [f["target"] for f in info["fans"] if f["target"] is not None]
    if not info["writable"]:
        mode_tag = "read-only (set relax_fan_constraint=1)"
    elif ec_prof != "custom" or not targets or any(t == 0 for t in targets):
        mode_tag = "auto"
    else:
        uniq = sorted(set(targets))
        mode_tag = (
            f"manual target {uniq[0]} RPM"
            if len(uniq) == 1
            else f"manual target {'/'.join(str(t) for t in targets)} RPM"
        )
    return f"{' | '.join(rpm_parts)}  ({mode_tag})"


def reset_fans_auto(quiet: bool = False) -> bool:
    """Write 0 only to non-zero fanX_target files so EC & hwmon stay synced without redundant WMI resets."""
    info = read_fan_status()
    if not info["available"] or not info["writable"]:
        return False
    hwmon_dir: Path = info["hwmon"]
    wrote = False
    for f in info["fans"]:
        if f["target"] == 0:
            continue
        tgt_path = hwmon_dir / f"fan{f['index']}_target"
        if tgt_path.exists():
            try:
                write_text(tgt_path, "0")
                wrote = True
            except OSError:
                pass
    if not quiet:
        if wrote:
            print("[OK] Lenovo fans -> auto (fan1_target=0, fan2_target=0)")
        else:
            print("[OK] Lenovo fans already auto (fan1_target=0, fan2_target=0)")
    return wrote


def set_fans(rpm1: int, rpm2: int | None = None, quiet: bool = False) -> None:
    info = read_fan_status()
    if not info["available"]:
        sys.exit(
            "Error: lenovo_wmi_other hwmon not found.\n"
            "Load module with: sudo modprobe -r lenovo_wmi_other && "
            "sudo modprobe lenovo_wmi_other expose_all_fans=1 relax_fan_constraint=1"
        )
    if not info["writable"]:
        sys.exit(
            "Error: fan*_target attributes are missing (read-only hwmon).\n"
            "Reload lenovo_wmi_other with relax_fan_constraint=1 (see /etc/modprobe.d/lenovo-wmi-fans.conf)."
        )

    hwmon_dir: Path = info["hwmon"]
    fans = info["fans"]
    if rpm1 == 0 or rpm2 == 0:
        if rpm2 is not None and (rpm1 != 0 or rpm2 != 0):
            print("[INFO] Lenovo EC resets BOTH fans to auto when either target is 0; switching all fans to auto.")
        with sync_lock():
            reset_fans_auto(quiet=quiet)
            update_state(fan_target=None)
        push_noctalia_refresh()
        return

    targets_in = [rpm1] * len(fans) if rpm2 is None else [rpm1, rpm2]
    if len(targets_in) > len(fans):
        sys.exit(f"Error: only {len(fans)} fan channel(s) detected.")

    clamped_targets: list[int] = []
    for f, req in zip(fans, targets_in):
        div = f["div"] or 100
        if not (FAN_MIN_SAFE_RPM <= req <= FAN_MAX_SAFE_RPM):
            sys.exit(
                f"Error: target {req} RPM out of safe range [{FAN_MIN_SAFE_RPM}..{FAN_MAX_SAFE_RPM}] "
                "(use 'auto' or 0 to return to EC automatic control)."
            )
        clamped_targets.append(int(round(req / div) * div))

    with sync_lock():
        update_state(fan_target=clamped_targets)
        pdir = find_platform_profile_dir()
        if pdir and read_text(pdir / "profile") != "custom":
            set_ec_profile("custom", quiet=quiet)
        for f, tgt in zip(fans, clamped_targets):
            write_text(hwmon_dir / f"fan{f['index']}_target", str(tgt))
        mark_ec_echo("custom", 1.5, replace=True)

    if not quiet:
        summary = ", ".join(f"fan{f['index']}={tgt} RPM" for f, tgt in zip(fans, clamped_targets))
        print(f"[OK] Lenovo fans -> {summary} (EC: custom)")
    push_noctalia_refresh()


def cmd_fan(targets: list[str]) -> None:
    if not targets or targets == ["status"]:
        info = read_fan_status()
        pdir = find_platform_profile_dir()
        ec_prof = read_text(pdir / "profile") if pdir else "N/A"
        print("=== Lenovo WMI Fans (lenovo_wmi_other) ===")
        print(f"  EC profile : {ec_prof}")
        if not info["available"]:
            print("  hwmon      : not available")
            print("  Hint       : install /etc/modprobe.d/lenovo-wmi-fans.conf (expose_all_fans=1 relax_fan_constraint=1)")
            return
        print(f"  hwmon      : {info['hwmon']} ({'writable' if info['writable'] else 'read-only'})")
        for f in info["fans"]:
            rpm_s = f"{f['rpm']} RPM" if f["rpm"] is not None else "N/A"
            tgt_s = "auto (0)" if f["target"] == 0 else (f"{f['target']} RPM" if f["target"] is not None else "N/A")
            print(f"  Fan {f['index']}      : {rpm_s:<10} | target={tgt_s} | step={f['div']} RPM")
        return

    ensure_root()
    if targets[0].lower() in ("auto", "reset", "off", "0"):
        set_fans(0)
        return

    if len(targets) > 2:
        sys.exit("Usage: loq-power fan [status | auto | <rpm> | <rpm1> <rpm2>]")
    try:
        vals = [int(t) for t in targets]
    except ValueError:
        sys.exit(f"Error: invalid fan argument '{' '.join(targets)}'. Use: status | auto | <rpm> [<rpm2>]")
    set_fans(vals[0], vals[1] if len(vals) == 2 else None)


# ---------------------------------------------------------------------------
# Battery Charge Mode & UI Proxy (hypr-power-mode)
# ---------------------------------------------------------------------------

def set_battery_mode(mode: str) -> None:
    charge_types = BAT_DIR / "charge_types"
    if not charge_types.exists():
        sys.exit("Error: /sys/class/power_supply/BAT1/charge_types not found.")
    mapping = {
        "conservation": "Long_Life",
        "long_life": "Long_Life",
        "full": "Standard",
        "standard": "Standard",
        "fast": "Fast",
    }
    write_text(charge_types, mapping[mode])
    print(f"[OK] Battery charge_types -> {read_text(charge_types)}")


def find_hypr_power_mode() -> str | None:
    candidates = [
        Path.home() / ".local/bin/hypr-power-mode",
        Path("/usr/local/bin/hypr-power-mode"),
    ]
    for p in candidates:
        if p.exists() and os.access(p, os.X_OK):
            return str(p)
    return shutil.which("hypr-power-mode")


def cmd_ui(action: str) -> None:
    exe = find_hypr_power_mode()
    if not exe:
        sys.exit("Error: hypr-power-mode not found in ~/.local/bin or PATH.")
    res = subprocess.run([exe, action], check=False)
    if res.returncode != 0:
        sys.exit(res.returncode)
