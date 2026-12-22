"""User-session IPC for Noctalia bar widgets, panel updates, and center OSD."""

from __future__ import annotations

import os
import pwd
import re
import shlex
import shutil
import subprocess
from pathlib import Path
from typing import Any

from .constants import MODE_ORDER, OSD_ICONS

_ASYNC_PROCS: list[subprocess.Popen[Any]] = []


def _detect_wayland_display(uid: str) -> str | None:
    rdir = Path(f"/run/user/{uid}")
    for sock in sorted(rdir.glob("noctalia-wayland-*.sock")):
        m = re.match(r"^noctalia-(wayland-[^./]+)\.sock$", sock.name)
        if m:
            return m.group(1)
    for sock in sorted(rdir.glob("wayland-*")):
        if not sock.name.endswith(".lock"):
            return sock.name
    return None


def _spawn_async(cmd: list[str], env: dict[str, str] | None = None) -> None:
    """Spawn a detached fire-and-forget IPC command while reaping previously finished children."""
    _ASYNC_PROCS[:] = [p for p in _ASYNC_PROCS if p.poll() is None]
    proc = subprocess.Popen(
        cmd,
        env=env,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
    )
    _ASYNC_PROCS.append(proc)


def run_in_user_sessions(cmd: list[str], timeout_s: float = 1.5, async_fire: bool = False) -> bool:
    """Run a lightweight IPC command (noctalia msg / notify-send / systemctl --user) in active user session(s)."""
    if os.geteuid() != 0:
        env = os.environ.copy()
        if not env.get("WAYLAND_DISPLAY"):
            wd = _detect_wayland_display(str(os.getuid()))
            if wd:
                env["WAYLAND_DISPLAY"] = wd
        try:
            if async_fire:
                _spawn_async(cmd, env=env)
                return True
            res = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=timeout_s, check=False)
            return res.returncode == 0
        except (OSError, subprocess.TimeoutExpired):
            return False

    setpriv_bin = shutil.which("setpriv")
    runuser_bin = shutil.which("runuser")
    if not (shutil.which("loginctl") and (setpriv_bin or runuser_bin)):
        return False
    try:
        res = subprocess.run(["loginctl", "list-users", "--no-legend"], capture_output=True, text=True, timeout=1.0)
    except (OSError, subprocess.TimeoutExpired):
        return False
    if res.returncode != 0:
        return False

    ok = False
    for line in res.stdout.splitlines():
        parts = line.split()
        if len(parts) < 2 or not parts[0].isdigit():
            continue
        uid, user = parts[0], parts[1]
        bus_path = Path(f"/run/user/{uid}/bus")
        if not bus_path.exists():
            continue
        env_args = [
            f"XDG_RUNTIME_DIR=/run/user/{uid}",
            f"DBUS_SESSION_BUS_ADDRESS=unix:path={bus_path}",
            f"USER={user}",
        ]
        wd = _detect_wayland_display(uid)
        if wd:
            env_args.append(f"WAYLAND_DISPLAY={wd}")
        full_cmd: list[str] | None = None
        if setpriv_bin:
            try:
                pw = pwd.getpwuid(int(uid))
                env_args.append(f"HOME={pw.pw_dir}")
                full_cmd = [
                    setpriv_bin,
                    f"--reuid={pw.pw_uid}",
                    f"--regid={pw.pw_gid}",
                    "--init-groups",
                    "--",
                    "env",
                    *env_args,
                    *cmd,
                ]
            except (KeyError, ValueError):
                full_cmd = None
        if full_cmd is None:
            if not runuser_bin:
                continue
            full_cmd = [runuser_bin, "-u", user, "--", "env", *env_args, *cmd]
        try:
            if async_fire:
                _spawn_async(full_cmd)
                ok = True
            else:
                r = subprocess.run(full_cmd, capture_output=True, text=True, timeout=timeout_s, check=False)
                if r.returncode == 0:
                    ok = True
        except (OSError, subprocess.TimeoutExpired):
            pass
    return ok


def push_noctalia_mode(target: str) -> None:
    """Optimistically push the new mode/TDP badge to Noctalia bar widget + open panel (non-blocking)."""
    if not shutil.which("noctalia"):
        return
    q = shlex.quote(target)
    cmd_str = (
        f"noctalia msg plugin local/loq-power:status all set {q} >/dev/null 2>&1; "
        f"noctalia msg plugin local/loq-power:panel all set {q} >/dev/null 2>&1"
    )
    run_in_user_sessions(["sh", "-c", cmd_str], timeout_s=1.0, async_fire=True)


def push_noctalia_mode_and_osd(
    target: str,
    kind: str,
    label: str,
    fallback_body: str = "",
    fallback_icon: str = "preferences-system-power",
) -> None:
    """Push optimistic bar badge + panel state + center OSD in a single non-blocking user-session IPC call."""
    if shutil.which("noctalia"):
        glyph = OSD_ICONS.get(kind, "adjustments" if kind not in MODE_ORDER else "bolt")
        q = shlex.quote(target)
        cmd_str = (
            f"noctalia msg plugin local/loq-power:status all set {q} >/dev/null 2>&1; "
            f"noctalia msg plugin local/loq-power:panel all set {q} >/dev/null 2>&1; "
            f"noctalia msg osd-show {shlex.quote(glyph)} {shlex.quote(label)} >/dev/null 2>&1"
        )
        if run_in_user_sessions(["sh", "-c", cmd_str], timeout_s=1.2, async_fire=True):
            return
    show_power_osd(kind, label, fallback_body, fallback_icon)


def push_noctalia_refresh() -> None:
    """Push instant refresh event to Noctalia widgets & panel in one non-blocking shell call."""
    if not shutil.which("noctalia"):
        return
    run_in_user_sessions(
        [
            "sh",
            "-c",
            "noctalia msg plugin local/loq-power:status all refresh >/dev/null 2>&1; "
            "noctalia msg plugin local/loq-power:panel all refresh >/dev/null 2>&1; "
            "noctalia msg plugin local/battery-power:power all refresh >/dev/null 2>&1",
        ],
        timeout_s=1.5,
        async_fire=True,
    )


def show_power_osd(
    kind: str,
    label: str,
    fallback_body: str = "",
    fallback_icon: str = "preferences-system-power",
) -> None:
    """Display native Noctalia center OSD (falls back to notify-send if Noctalia is unavailable)."""
    if shutil.which("noctalia"):
        glyph = OSD_ICONS.get(kind, "adjustments" if kind not in MODE_ORDER else "bolt")
        if run_in_user_sessions(["noctalia", "msg", "osd-show", glyph, label], timeout_s=1.2):
            return
    if shutil.which("notify-send"):
        run_in_user_sessions(
            [
                "notify-send",
                "-a", "loq-power",
                "-i", fallback_icon,
                "-t", "2200",
                "-h", "string:x-canonical-private-synchronous:loq-power",
                label,
                fallback_body,
            ],
            timeout_s=1.5,
        )
