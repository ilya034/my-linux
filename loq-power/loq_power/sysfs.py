"""Low-level sysfs, procfs, subprocess, and power-source utilities."""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
from collections.abc import Iterator
from pathlib import Path

from .constants import INSTALLED_BIN, MODE_ALIASES, MODE_ORDER, POWER_SUPPLY_DIR


def resolve_entrypoint() -> Path:
    """Resolve the CLI launcher script path (safe for sudo re-exec)."""
    argv0 = Path(sys.argv[0]).resolve()
    if argv0 == INSTALLED_BIN or argv0.name == "loq-power":
        return argv0
    return Path(__file__).resolve().parent.parent / "loq-power"


def run_cmd(cmd: list[str], timeout: float = 10.0) -> subprocess.CompletedProcess[str]:
    """Run a subprocess with a mandatory timeout so the watch daemon can never hang."""
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, check=False)
    except subprocess.TimeoutExpired:
        return subprocess.CompletedProcess(cmd, 124, "", f"timeout after {timeout:.1f}s")
    except OSError as exc:
        return subprocess.CompletedProcess(cmd, 127, "", str(exc))


def read_text(path: Path, default: str = "N/A") -> str:
    try:
        return path.read_text().strip()
    except OSError:
        return default


def write_text(path: Path, value: str) -> None:
    path.write_text(f"{value}\n")


def ensure_root() -> None:
    if os.geteuid() != 0:
        entry = resolve_entrypoint()
        if entry == INSTALLED_BIN:
            os.execvp("sudo", ["sudo", str(INSTALLED_BIN), *sys.argv[1:]])
        os.execvp("sudo", ["sudo", sys.executable, str(entry), *sys.argv[1:]])


def iter_proc_comms() -> Iterator[tuple[str, str]]:
    """Yield (pid_str, comm) for all readable processes in /proc."""
    proc_root = Path("/proc")
    if not proc_root.is_dir():
        return
    for entry in proc_root.iterdir():
        if not entry.name.isdigit():
            continue
        try:
            comm = (entry / "comm").read_text().strip()
        except OSError:
            continue
        yield entry.name, comm


def find_igpu_drm_dir() -> Path | None:
    """Dynamically locate Intel iGPU DRM sysfs node (0x8086) regardless of card0/card1 order."""
    for card in sorted(Path("/sys/class/drm").glob("card[0-9]*")):
        if "-" in card.name:
            continue
        if read_text(card / "device/vendor", "") == "0x8086":
            return card
    return None


def get_external_power_sources() -> list[tuple[str, str, bool]]:
    """Return [(name, type, online)] for all non-Battery power_supply entries (ACAD + USB-C PD)."""
    sources: list[tuple[str, str, bool]] = []
    if not POWER_SUPPLY_DIR.is_dir():
        return sources
    for entry in sorted(POWER_SUPPLY_DIR.iterdir()):
        ptype = read_text(entry / "type", "")
        if not ptype or ptype == "Battery":
            continue
        online_file = entry / "online"
        if not online_file.exists():
            continue
        sources.append((entry.name, ptype, read_text(online_file, "0") == "1"))
    return sources


def is_on_ac() -> bool:
    """True if mains adapter (ACAD) OR USB-C PD power supply is online."""
    sources = get_external_power_sources()
    if sources:
        return any(online for _, _, online in sources)
    return read_text(POWER_SUPPLY_DIR / "ACAD/online", "0") == "1"


def format_power_source() -> str:
    sources = get_external_power_sources()
    online_srcs = [f"{name} ({ptype})" for name, ptype, online in sources if online]
    if online_srcs:
        return f"AC / External ({', '.join(online_srcs)})"
    if sources:
        details = ", ".join(f"{name}=0" for name, _, _ in sources)
        return f"Battery ({details})"
    return "AC" if is_on_ac() else "Battery"


def normalize_mode(raw: str) -> str:
    m = MODE_ALIASES.get(raw.lower())
    if not m:
        sys.exit(f"Error: unknown mode '{raw}'. Choose from: {', '.join(MODE_ORDER)}")
    return m


def get_service_state(unit: str) -> str:
    if not shutil.which("systemctl"):
        return "N/A"
    res = run_cmd(["systemctl", "is-active", unit], timeout=5.0)
    return res.stdout.strip() or "inactive"


def read_tlp_profile() -> str | None:
    if not shutil.which("tlpctl"):
        return None
    res = run_cmd(["tlpctl", "get"], timeout=5.0)
    if res.returncode == 0:
        val = res.stdout.strip()
        if val:
            return val
    return None


def drain_lines(fd: int, buf: str) -> tuple[list[str], str, bool]:
    """Read all currently available bytes from a non-blocking fd and split complete lines."""
    eof = False
    chunks: list[bytes] = []
    while True:
        try:
            data = os.read(fd, 4096)
        except BlockingIOError:
            break
        if not data:
            eof = True
            break
        chunks.append(data)
    if chunks:
        buf += b"".join(chunks).decode("utf-8", errors="replace")
    if "\n" in buf:
        parts = buf.split("\n")
        return parts[:-1], parts[-1], eof
    return [], buf, eof
