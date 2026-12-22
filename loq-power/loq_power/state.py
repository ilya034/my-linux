"""Runtime state, persistent config, cross-process locking, echo/suppress filters, and presets."""

from __future__ import annotations

import contextlib
import fcntl
import json
import os
import sys
import time
from collections.abc import Iterator
from pathlib import Path
from typing import Any

from .constants import (
    ATTR_MAP,
    CONFIG_FILE,
    DEFAULT_FNQ_TDP,
    EC_ECHO_FILE,
    LOCK_FILE,
    MODE_ORDER,
    PRESET_NAME_RE,
    RESERVED_PRESET_NAMES,
    STATE_DIR,
    STATE_FILE,
    SUPPRESS_FILE,
    TDP_PRESETS,
)

_LOCK_DEPTH = 0
_LOCK_FD: int | None = None


@contextlib.contextmanager
def sync_lock() -> Iterator[None]:
    """Re-entrant cross-process flock serializing state/hardware mutations."""
    global _LOCK_DEPTH, _LOCK_FD
    if os.geteuid() != 0:
        yield
        return
    if _LOCK_DEPTH > 0:
        _LOCK_DEPTH += 1
        try:
            yield
        finally:
            _LOCK_DEPTH -= 1
        return
    fd: int | None = None
    try:
        STATE_DIR.mkdir(parents=True, exist_ok=True)
        os.chmod(STATE_DIR, 0o755)
        fd = os.open(str(LOCK_FILE), os.O_CREAT | os.O_RDWR, 0o644)
        fcntl.flock(fd, fcntl.LOCK_EX)
        _LOCK_FD = fd
        _LOCK_DEPTH = 1
    except OSError:
        if fd is not None:
            os.close(fd)
        yield
        return
    try:
        yield
    finally:
        _LOCK_DEPTH = 0
        if _LOCK_FD is not None:
            try:
                fcntl.flock(_LOCK_FD, fcntl.LOCK_UN)
            except OSError:
                pass
            os.close(_LOCK_FD)
            _LOCK_FD = None


def atomic_write_json(path: Path, payload: dict[str, Any], *, pretty: bool = True) -> None:
    """Atomically write a JSON object with 0755 parent dir and 0644 file permissions."""
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        os.chmod(path.parent, 0o755)
        tmp = path.parent / f"{path.name}.{os.getpid()}.tmp"
        text = json.dumps(payload, indent=2, sort_keys=True) if pretty else json.dumps(payload)
        tmp.write_text(text + "\n")
        os.chmod(tmp, 0o644)
        os.replace(tmp, path)
    except OSError:
        pass


def _load_json_dict(path: Path) -> dict[str, Any]:
    try:
        data = json.loads(path.read_text())
        if isinstance(data, dict):
            return data
    except (OSError, json.JSONDecodeError):
        pass
    return {}


def load_state() -> dict[str, Any]:
    return _load_json_dict(STATE_FILE)


def save_state(state: dict[str, Any]) -> None:
    atomic_write_json(STATE_FILE, state, pretty=True)


def update_state(**updates: Any) -> dict[str, Any]:
    state = load_state()
    for k, v in updates.items():
        if v is None:
            state.pop(k, None)
        else:
            state[k] = v
    state["updated_at"] = int(time.time())
    save_state(state)
    return state


def load_config() -> dict[str, Any]:
    return _load_json_dict(CONFIG_FILE)


def save_config(cfg: dict[str, Any]) -> None:
    atomic_write_json(CONFIG_FILE, cfg, pretty=True)


# ---------------------------------------------------------------------------
# TDP Preset Definitions & Validation
# ---------------------------------------------------------------------------

def format_preset_desc(wmi: dict[str, int], powerd: bool) -> str:
    pl1 = wmi.get("pl1", "?")
    pl2 = wmi.get("pl2", "?")
    cl = wmi.get("cl", "?")
    tau = wmi.get("tau")
    ct = wmi.get("cpu_temp")
    gpu = wmi.get("gpu", "?")
    ppab = wmi.get("ppab")
    gt = wmi.get("gpu_temp")
    cpu_extra = ""
    if tau is not None:
        cpu_extra += f", τ{tau}s"
    if ct is not None:
        cpu_extra += f", {ct}°C"
    cpu_part = f"CPU {pl1}/{pl2}W, CL {cl}W{cpu_extra}"
    gpu_w = f"{gpu}+{ppab}W" if ppab is not None else f"{gpu}W"
    gpu_part = f"GPU {gpu_w}" + (f", {gt}°C" if gt is not None else "")
    return f"{cpu_part} | {gpu_part} | powerd {'ON' if powerd else 'OFF'}"


def validate_preset_name(raw: str) -> str:
    name = raw.strip().lower()
    if not name or not PRESET_NAME_RE.match(name):
        sys.exit("Error: preset name must match ^[a-z0-9][a-z0-9_-]{0,19}$ (e.g. silent-game, render_90)")
    if name in RESERVED_PRESET_NAMES:
        sys.exit(f"Error: '{name}' is a reserved name; choose another preset name.")
    return name


def get_all_tdp_presets() -> dict[str, dict[str, Any]]:
    """Merge built-in TDP presets with user-created / overridden presets from config.json."""
    presets: dict[str, dict[str, Any]] = {}
    for name, base in TDP_PRESETS.items():
        presets[name] = {
            "desc": str(base["desc"]),
            "base_mode": str(base["base_mode"]),
            "wmi": dict(base["wmi"]),
            "powerd": bool(base.get("powerd", False)),
            "builtin": True,
            "overridden": False,
        }
    raw_custom = load_config().get("custom_presets")
    if isinstance(raw_custom, dict):
        for name, entry in sorted(raw_custom.items()):
            if not isinstance(name, str) or not PRESET_NAME_RE.match(name) or name in RESERVED_PRESET_NAMES:
                continue
            if not isinstance(entry, dict):
                continue
            raw_wmi = entry.get("wmi")
            if not isinstance(raw_wmi, dict):
                continue
            clean_wmi: dict[str, int] = {}
            for k, v in raw_wmi.items():
                if k in ATTR_MAP and isinstance(v, (int, float)) and not isinstance(v, bool):
                    clean_wmi[k] = int(v)
            if not clean_wmi:
                continue
            is_builtin = name in TDP_PRESETS
            powerd = bool(entry.get("powerd", clean_wmi.get("gpu", 0) > 45))
            base_mode = str(entry.get("base_mode", "performance"))
            if base_mode not in MODE_ORDER:
                base_mode = "performance"
            desc = str(entry.get("desc") or format_preset_desc(clean_wmi, powerd))
            presets[name] = {
                "desc": desc,
                "base_mode": base_mode,
                "wmi": clean_wmi,
                "powerd": powerd,
                "builtin": is_builtin,
                "overridden": is_builtin,
            }
    return presets


def get_last_tdp_preset() -> str:
    name = load_config().get("fnq_custom_tdp")
    if isinstance(name, str) and name in get_all_tdp_presets():
        return name
    return DEFAULT_FNQ_TDP


def set_last_tdp_preset(name: str) -> None:
    if name not in get_all_tdp_presets():
        return
    cfg = load_config()
    cfg["fnq_custom_tdp"] = name
    save_config(cfg)


# ---------------------------------------------------------------------------
# EC Echo & D-Bus Watch Suppression Filters
# ---------------------------------------------------------------------------

def _read_ec_echo_map() -> dict[str, float]:
    now = time.monotonic()
    profiles: dict[str, float] = {}
    try:
        data = json.loads(EC_ECHO_FILE.read_text())
        if isinstance(data, dict):
            raw_map = data.get("profiles")
            if isinstance(raw_map, dict):
                for k, v in raw_map.items():
                    if isinstance(k, str) and isinstance(v, (int, float)) and float(v) > now:
                        profiles[k] = float(v)
            elif isinstance(data.get("profile"), str) and float(data.get("until", 0.0)) > now:
                profiles[data["profile"]] = float(data["until"])
    except (OSError, ValueError, json.JSONDecodeError):
        pass
    return profiles


def mark_ec_echo(expected_ec: str, seconds: float = 2.0, replace: bool = True) -> None:
    """Ignore only the specific EC profile echo triggered by TLP/loq-power, never real user Fn+Q taps."""
    now = time.monotonic()
    profiles: dict[str, float] = {} if replace else _read_ec_echo_map()
    profiles[expected_ec] = max(profiles.get(expected_ec, 0.0), now + seconds)
    atomic_write_json(EC_ECHO_FILE, {"profiles": profiles}, pretty=False)


def is_ec_echo(ec_prof: str) -> bool:
    return ec_prof in _read_ec_echo_map()


def consume_ec_echo(ec_prof: str) -> bool:
    """One-shot consume of an expected EC echo so a quick user Fn+Q back to the same profile is never dropped."""
    profiles = _read_ec_echo_map()
    if ec_prof not in profiles:
        return False
    profiles.pop(ec_prof, None)
    try:
        if not profiles:
            EC_ECHO_FILE.unlink(missing_ok=True)
        else:
            atomic_write_json(EC_ECHO_FILE, {"profiles": profiles}, pretty=False)
    except OSError:
        pass
    return True


def mark_watch_suppress(
    seconds: float = 4.0,
    expected_ec: str | None = None,
    tlp_profile: str | None = None,
) -> None:
    """Prevent `loq-power watch` D-Bus handler from racing with explicit `tdp apply`.

    When `tlp_profile` is given, only that specific TLP ActiveProfile signal is suppressed
    so subsequent user switches to other profiles (e.g. Fn+Q custom -> low-power) are never dropped.
    """
    payload: dict[str, Any] = {"until": time.monotonic() + seconds}
    if tlp_profile:
        payload["profile"] = tlp_profile
    atomic_write_json(SUPPRESS_FILE, payload, pretty=False)
    if expected_ec:
        mark_ec_echo(expected_ec, seconds)


def clear_watch_suppress() -> None:
    try:
        SUPPRESS_FILE.unlink(missing_ok=True)
    except OSError:
        pass


def is_watch_suppressed(tlp_profile: str | None = None) -> bool:
    try:
        raw = SUPPRESS_FILE.read_text().strip()
        if raw.startswith("{"):
            data = json.loads(raw)
            if isinstance(data, dict) and time.monotonic() < float(data.get("until", 0.0)):
                sup_prof = data.get("profile")
                if sup_prof and tlp_profile:
                    return sup_prof == tlp_profile
                return True
            return False
        return time.monotonic() < float(raw)
    except (OSError, ValueError, json.JSONDecodeError):
        return False
