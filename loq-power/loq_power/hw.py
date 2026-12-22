"""Always-on hardware hygiene: r8169 ASPM, PMC0:XHCI LTR, S70 BLADE NVMe/UDisks2, and C-state bench."""

from __future__ import annotations

import re
import shutil
import struct
import sys
import time
from pathlib import Path

from .constants import (
    BAT_DIR,
    GVFS_UDISKS_SERVICE,
    PMC_DIR,
    R8169_ASPM_ATTRS,
    RAPL_PKG,
    UDISKS_DEST,
    UDISKS_GUI_CLIENTS,
    UDISKS_SERVICE,
)
from .notify import run_in_user_sessions
from .sysfs import (
    ensure_root,
    find_igpu_drm_dir,
    format_power_source,
    is_on_ac,
    iter_proc_comms,
    read_text,
    run_cmd,
    write_text,
)

# ---------------------------------------------------------------------------
# Realtek RTL8168H (r8169) ASPM & D3cold Guard
# ---------------------------------------------------------------------------

def find_r8168_devs() -> list[Path]:
    devs: list[Path] = []
    for d in sorted(Path("/sys/bus/pci/devices").glob("*")):
        if read_text(d / "vendor", "") == "0x10ec" and read_text(d / "device", "") == "0x8168":
            devs.append(d)
    return devs


def apply_r8169_aspm(quiet: bool = False) -> None:
    devs = find_r8168_devs()
    for d in devs:
        # Prevent RTL8168H (XID 541) from entering D3cold: waking from D3cold
        # on LOQ 15IRX10 leaves the PHY wedged (-110 ETIMEDOUT, NO-CARRIER).
        # D3hot + ASPM L1/L1.1/L1.2 still allows CPU PC6/PC8.
        d3cold = d / "d3cold_allowed"
        if d3cold.exists():
            try:
                write_text(d3cold, "0")
            except OSError:
                pass
        for attr in R8169_ASPM_ATTRS:
            f = d / "link" / attr
            if f.exists():
                try:
                    write_text(f, "1")
                except OSError:
                    pass
    if not quiet and devs:
        print(f"[OK] r8169 ASPM L1/L1.1/L1.2 (d3cold=0) enforced on {', '.join(d.name for d in devs)}")


def format_r8169_status() -> str:
    devs = find_r8168_devs()
    if not devs:
        return "not found"
    parts: list[str] = []
    for d in devs:
        st = read_text(d / "power_state")
        rt = read_text(d / "power/runtime_status")
        d3c = read_text(d / "d3cold_allowed")
        l1 = read_text(d / "link/l1_aspm")
        l11 = read_text(d / "link/l1_1_aspm")
        l12 = read_text(d / "link/l1_2_aspm")
        parts.append(f"{d.name} state={st} rt={rt} d3cold={d3c} L1={l1} L1.1={l11} L1.2={l12}")
    return "; ".join(parts)


# ---------------------------------------------------------------------------
# Intel PMC PMC0:XHCI LTR_IGNORE
# ---------------------------------------------------------------------------

def read_xhci_ltr_line() -> tuple[str | None, str | None, str]:
    ltr_show = PMC_DIR / "ltr_show"
    try:
        for line in ltr_show.read_text().splitlines():
            cols = line.split()
            if len(cols) >= 2 and cols[1] == "PMC0:XHCI":
                m = re.search(r"LTR_IGNORE:\s*([01])", line)
                return cols[0], (m.group(1) if m else None), line.strip()
    except OSError:
        return None, None, "unreadable (needs root / debugfs)"
    return None, None, "PMC0:XHCI not found"


def apply_xhci_ltr(action: str, quiet: bool = False) -> None:
    target = ("restore" if is_on_ac() else "ignore") if action == "auto" else action
    idx, cur, _ = read_xhci_ltr_line()
    if idx is None:
        return
    try:
        if target == "ignore" and cur != "1":
            write_text(PMC_DIR / "ltr_ignore", idx)
            if not quiet:
                print(f"[OK] PMC0:XHCI (idx {idx}) LTR_IGNORE -> 1")
        elif target == "restore" and cur != "0":
            write_text(PMC_DIR / "ltr_restore", idx)
            if not quiet:
                print(f"[OK] PMC0:XHCI (idx {idx}) LTR_IGNORE -> 0")
    except OSError as exc:
        if not quiet:
            print(f"[WARN] PMC0:XHCI LTR update failed: {exc}", file=sys.stderr)


# ---------------------------------------------------------------------------
# ADATA XPG GAMMIX S70 BLADE (InnoGrit IG5236) NVMe PS4 & UDisks2 Stack
# ---------------------------------------------------------------------------

def find_s70_nvme_ctrls() -> list[tuple[str, Path]]:
    """Find ADATA XPG GAMMIX S70 BLADE (1cc1:5370) NVMe controller(s) dynamically."""
    found: list[tuple[str, Path]] = []
    for ctrl in sorted(Path("/sys/class/nvme").glob("nvme*")):
        dev = ctrl / "device"
        if read_text(dev / "vendor", "") == "0x1cc1" and read_text(dev / "device", "") == "0x5370":
            found.append((ctrl.name, ctrl))
    return found


def is_nvme_ctrl_mounted(ctrl_name: str) -> bool:
    prefix = f"/dev/{ctrl_name}n"
    try:
        for line in Path("/proc/mounts").read_text().splitlines():
            if line.startswith(prefix):
                return True
    except OSError:
        return True
    return False


def is_nvme_ctrl_busy(ctrl_name: str) -> bool:
    if is_nvme_ctrl_mounted(ctrl_name):
        return True
    for blk in Path("/sys/block").glob(f"{ctrl_name}n*"):
        for holder_dir in [blk / "holders", *(p / "holders" for p in blk.glob(f"{blk.name}p*"))]:
            try:
                if holder_dir.is_dir() and any(holder_dir.iterdir()):
                    return True
            except OSError:
                return True
        inflight = read_text(blk / "inflight", "0 0").split()
        if any(x.isdigit() and int(x) > 0 for x in inflight):
            return True
    return False


def get_s70_udisks_tokens() -> list[str]:
    tokens: list[str] = []
    for _, ctrl in find_s70_nvme_ctrls():
        model = read_text(ctrl / "model", "")
        norm = re.sub(r"[^A-Za-z0-9]+", "_", model).strip("_")
        if norm and norm not in tokens:
            tokens.append(norm)
    if "S70_BLADE" not in tokens:
        tokens.append("S70_BLADE")
    return tokens


def is_udisks2_active() -> bool:
    if not shutil.which("systemctl"):
        return False
    res = run_cmd(["systemctl", "is-active", "--quiet", UDISKS_SERVICE], timeout=5.0)
    return res.returncode == 0


def find_active_udisks_gui_clients() -> list[str]:
    targets = set(UDISKS_GUI_CLIENTS)
    found = {comm for _, comm in iter_proc_comms() if comm in targets}
    return sorted(found)


def has_active_udisks_jobs() -> bool:
    if not is_udisks2_active() or not shutil.which("busctl"):
        return False
    res = run_cmd(["busctl", "tree", UDISKS_DEST, "--list"], timeout=5.0)
    if res.returncode != 0:
        return False
    return any("/org/freedesktop/UDisks2/jobs/" in line for line in res.stdout.splitlines())


def get_s70_sleep_blockers(include_gui: bool = True) -> list[str]:
    blockers: list[str] = []
    for ctrl_name, _ in find_s70_nvme_ctrls():
        if is_nvme_ctrl_busy(ctrl_name):
            blockers.append(f"{ctrl_name} busy/mounted")
    if is_udisks2_active():
        if has_active_udisks_jobs():
            blockers.append("udisks2 job active")
        if include_gui:
            clients = find_active_udisks_gui_clients()
            if clients:
                blockers.append(f"GUI client: {', '.join(clients)}")
    return blockers


def is_gvfs_udisks2_running() -> bool:
    return any(comm == "gvfs-udisks2-vo" for _, comm in iter_proc_comms())


def stop_udisks2_stack(quiet: bool = False) -> bool:
    stopped_any = False
    if is_gvfs_udisks2_running() and shutil.which("systemctl"):
        if run_in_user_sessions(["systemctl", "--user", "stop", GVFS_UDISKS_SERVICE], timeout_s=3.0):
            stopped_any = True

    if is_udisks2_active() and shutil.which("systemctl"):
        r_ud = run_cmd(["systemctl", "stop", UDISKS_SERVICE], timeout=10.0)
        if r_ud.returncode == 0:
            stopped_any = True
            deadline = time.monotonic() + 2.0
            while time.monotonic() < deadline and is_udisks2_active():
                time.sleep(0.1)
    if stopped_any and not quiet:
        st = "active" if is_udisks2_active() else "inactive"
        print(f"[OK] Stopped UDisks2/GVFS volume monitor stack (udisks2={st})")
    return not is_udisks2_active()


def sleep_unmounted_s70_ps4(quiet: bool = False, reset: bool = True, stop_udisks: str = "if-idle") -> str:
    ctrls = find_s70_nvme_ctrls()
    if not ctrls:
        return "none"
    if not shutil.which("nvme"):
        return "failed"

    unmounted_ctrls = [(name, path) for name, path in ctrls if not is_nvme_ctrl_busy(name)]
    if not unmounted_ctrls:
        if not quiet:
            print("[SKIP] S70 BLADE is mounted/busy; leaving active.")
        return "busy"

    if is_udisks2_active():
        if stop_udisks == "if-idle":
            blockers = get_s70_sleep_blockers(include_gui=True)
            if blockers:
                if not quiet:
                    print(f"[DEFER] S70 BLADE sleep deferred ({'; '.join(blockers)})")
                return "deferred"
            stop_udisks2_stack(quiet=quiet)
        elif stop_udisks == "force":
            if has_active_udisks_jobs():
                if not quiet:
                    print("[DEFER] S70 BLADE sleep deferred (udisks2 job active)")
                return "deferred"
            stop_udisks2_stack(quiet=quiet)

    slept_any = False
    for ctrl_name, ctrl_path in unmounted_ctrls:
        dev_node = f"/dev/{ctrl_name}"
        did_reset = False
        if reset:
            r_rst = run_cmd(["nvme", "reset", dev_node], timeout=15.0)
            if r_rst.returncode == 0:
                did_reset = True
                deadline = time.monotonic() + 3.0
                while time.monotonic() < deadline:
                    if read_text(ctrl_path / "state", "") == "live":
                        break
                    time.sleep(0.1)
                if shutil.which("udevadm"):
                    run_cmd(["udevadm", "settle", "--timeout=3"], timeout=5.0)
                time.sleep(0.5)
            else:
                run_cmd(["nvme", "set-feature", dev_node, "-f", "0x02", "-V", "0"], timeout=5.0)
                time.sleep(0.5)
        res = run_cmd(["nvme", "set-feature", dev_node, "-f", "0x02", "-V", "4"], timeout=5.0)
        if res.returncode == 0:
            slept_any = True
        if not quiet:
            if res.returncode == 0:
                suffix = "NVMe reset + PS4" if did_reset else "NVMe PS4"
                print(f"[OK] {ctrl_name} (S70 BLADE, unmounted) -> {suffix}")
            else:
                print(f"[WARN] {ctrl_name} PS4 failed: {res.stderr.strip()}", file=sys.stderr)
    return "slept" if slept_any else "failed"


def wake_s70_ps0(quiet: bool = False) -> bool:
    if not shutil.which("nvme"):
        return False
    ok = False
    for ctrl_name, _ in find_s70_nvme_ctrls():
        res = run_cmd(["nvme", "set-feature", f"/dev/{ctrl_name}", "-f", "0x02", "-V", "0"], timeout=5.0)
        if res.returncode == 0:
            ok = True
            if not quiet:
                print(f"[OK] {ctrl_name} (S70 BLADE) -> NVMe PS0 (awake)")
        elif not quiet:
            print(f"[WARN] {ctrl_name} wake failed: {res.stderr.strip()}", file=sys.stderr)
    return ok


def format_s70_status() -> str:
    ctrls = find_s70_nvme_ctrls()
    if not ctrls:
        return "not found"
    ud_st = "active" if is_udisks2_active() else "inactive"
    parts: list[str] = []
    for name, ctrl in ctrls:
        mounted = "mounted" if is_nvme_ctrl_mounted(name) else ("busy" if is_nvme_ctrl_busy(name) else "unmounted")
        dev = ctrl / "device"
        st = read_text(dev / "power_state")
        l12 = read_text(dev / "link/l1_2_aspm")
        parts.append(f"{name} ({mounted}, state={st}, L1.2={l12}, udisks2={ud_st})")
    return "; ".join(parts)


def cmd_s70(action: str, force: bool = False) -> None:
    if action == "status":
        ctrls = find_s70_nvme_ctrls()
        print("=== S70 BLADE (InnoGrit IG5236) Power Status (no-wake) ===")
        if not ctrls:
            print("  Controller    : not found")
            return
        for name, ctrl in ctrls:
            dev = ctrl / "device"
            model = read_text(ctrl / "model")
            pci = dev.resolve().name if dev.exists() else "N/A"
            mounted = "mounted" if is_nvme_ctrl_mounted(name) else ("busy" if is_nvme_ctrl_busy(name) else "unmounted")
            st = read_text(dev / "power_state")
            l12 = read_text(dev / "link/l1_2_aspm")
            print(f"  Controller    : {name} ({model}, PCI {pci})")
            print(f"  State         : {mounted} | PCI={st} | L1.2={l12}")
        ud_active = is_udisks2_active()
        gui = find_active_udisks_gui_clients()
        jobs = has_active_udisks_jobs() if ud_active else False
        blockers = get_s70_sleep_blockers(include_gui=True)
        print(f"  udisks2.svc   : {'active (may wake S70!)' if ud_active else 'inactive (clean)'}")
        print(f"  GUI clients   : {', '.join(gui) if gui else 'none'}")
        print(f"  udisks2 jobs  : {'active' if jobs else 'none'}")
        print(f"  Auto-sleep    : {'blocked (' + '; '.join(blockers) + ')' if blockers else 'ready / idle'}")
        return

    ensure_root()
    if action == "sleep":
        sleep_unmounted_s70_ps4(quiet=False, reset=True, stop_udisks="force" if force else "if-idle")
    elif action == "wake":
        wake_s70_ps0(quiet=False)


# ---------------------------------------------------------------------------
# Idle C-States & RAPL Benchmark
# ---------------------------------------------------------------------------

def cmd_hw_bench(seconds: int = 5) -> None:
    """Measure idle Package C-states (PC2..PC10), Intel RAPL & BAT1 draw."""
    ensure_root()
    if seconds < 1 or seconds > 60:
        sys.exit("Error: bench duration must be between 1 and 60 seconds.")

    print("=== 1. cpuidle & i915 ===")
    drv = read_text(Path("/sys/devices/system/cpu/cpuidle/current_driver"))
    gov = read_text(Path("/sys/devices/system/cpu/cpuidle/current_governor"))
    print(f"  cpuidle       : driver={drv} | governor={gov}")
    igpu = find_igpu_drm_dir()
    if igpu:
        gmin = read_text(igpu / "gt_min_freq_mhz")
        gmax = read_text(igpu / "gt_max_freq_mhz")
        gbst = read_text(igpu / "gt_boost_freq_mhz")
        print(f"  Intel iGPU    : {igpu.name} min={gmin} | max={gmax} | boost={gbst} MHz")
    print(f"  r8169 ASPM    : {format_r8169_status()}")
    _, cur_ltr, _ = read_xhci_ltr_line()
    print(f"  PMC0:XHCI LTR : LTR_IGNORE={cur_ltr or 'N/A'}")
    print(f"  S70 BLADE SSD : {format_s70_status()}")

    print(f"\n=== 2. {seconds}s Idle Sample (RAPL + PC2..PC10 + BAT1) ===")
    run_cmd(["modprobe", "msr"], timeout=5.0)

    def rdmsr(reg: int, cpu: int = 0) -> int:
        with open(f"/dev/cpu/{cpu}/msr", "rb") as f:
            f.seek(reg)
            return int(struct.unpack("<Q", f.read(8))[0])

    def read_uj(path: Path) -> int:
        raw = read_text(path, "0")
        return int(raw) if raw.isdigit() else 0

    regs = [
        ("TSC", 0x10),
        ("PC2", 0x60D),
        ("PC3", 0x3F8),
        ("PC6", 0x3F9),
        ("PC7", 0x3FA),
        ("PC8", 0x630),
        ("PC9", 0x631),
        ("PC10", 0x632),
    ]
    time.sleep(1.5)
    try:
        t0 = {name: rdmsr(reg) for name, reg in regs}
    except OSError as exc:
        sys.exit(f"Error reading /dev/cpu/0/msr: {exc}")

    p0 = read_uj(RAPL_PKG / "energy_uj")
    c0 = read_uj(RAPL_PKG / "intel-rapl:0:0/energy_uj")
    u0 = read_uj(RAPL_PKG / "intel-rapl:0:1/energy_uj")
    ts0 = time.monotonic()
    time.sleep(seconds)
    dt = time.monotonic() - ts0
    t1 = {name: rdmsr(reg) for name, reg in regs}
    p1 = read_uj(RAPL_PKG / "energy_uj")
    c1 = read_uj(RAPL_PKG / "intel-rapl:0:0/energy_uj")
    u1 = read_uj(RAPL_PKG / "intel-rapl:0:1/energy_uj")

    def energy_delta(a: int, b: int, max_path: Path) -> int:
        d = b - a
        if d < 0:
            max_r = read_uj(max_path)
            if max_r > 0:
                d += max_r
        return max(0, d)

    pkg_w = energy_delta(p0, p1, RAPL_PKG / "max_energy_range_uj") / 1e6 / dt
    core_w = energy_delta(c0, c1, RAPL_PKG / "intel-rapl:0:0/max_energy_range_uj") / 1e6 / dt
    gt_w = energy_delta(u0, u1, RAPL_PKG / "intel-rapl:0:1/max_energy_range_uj") / 1e6 / dt
    bat_w = read_uj(BAT_DIR / "power_now") / 1e6
    dtsc = max(1, t1["TSC"] - t0["TSC"])
    print(f"  Power source  : {format_power_source()}")
    print(f"  RAPL / BAT1   : pkg={pkg_w:.2f}W | core={core_w:.2f}W | gt={gt_w:.2f}W | BAT1={bat_w:.2f}W")
    print("  C-states HW   : " + "  ".join(f"{name}={100.0 * (t1[name] - t0[name]) / dtsc:.1f}%" for name, _ in regs[1:]))
