"""CPU frequency unclamping, core pinning (user.slice), and Intel RAPL (MSR + MMIO)."""

from __future__ import annotations

import glob
import re
import shutil
import sys
import time
from pathlib import Path

from .constants import INTEL_PSTATE, RAPL_MMIO, RAPL_PKG, STOCK_RAPL_FALLBACK
from .state import load_state, update_state
from .sysfs import read_text, read_tlp_profile, run_cmd, write_text


# ---------------------------------------------------------------------------
# cpufreq Turbo Unclamp
# ---------------------------------------------------------------------------

def _sorted_cpufreq_policies() -> list[Path]:
    policies = [Path(p) for p in glob.glob("/sys/devices/system/cpu/cpufreq/policy*")]

    def _key(p: Path) -> int:
        m = re.search(r"(\d+)$", p.name)
        return int(m.group(1)) if m else 9999

    return sorted(policies, key=_key)


def _clamped_policies(policies: list[Path]) -> list[tuple[Path, str, str]]:
    clamped: list[tuple[Path, str, str]] = []
    for p in policies:
        max_f = read_text(p / "cpuinfo_max_freq", "")
        cur_max = read_text(p / "scaling_max_freq", "")
        if max_f.isdigit() and cur_max.isdigit() and int(cur_max) < int(max_f):
            clamped.append((p, max_f, cur_max))
    return clamped


def unclamp_freqs_if_turbo_on(quiet: bool = False, wait_for_turbo: bool = False) -> bool:
    """Fix kernel 7.3 intel_pstate quirk & TLP D-Bus race where scaling_max_freq stays latched at 2.6/1.9GHz."""
    if wait_for_turbo:
        deadline = time.monotonic() + 1.5
        while time.monotonic() < deadline:
            no_turbo = read_text(INTEL_PSTATE / "no_turbo")
            max_pct = read_text(INTEL_PSTATE / "max_perf_pct", "0")
            if no_turbo == "0" and max_pct.isdigit() and int(max_pct) >= 90:
                break
            if read_tlp_profile() == "power-saver":
                return False
            time.sleep(0.1)

    if read_text(INTEL_PSTATE / "no_turbo") != "0":
        return False

    policies = _sorted_cpufreq_policies()
    if not policies:
        return False

    remaining = _clamped_policies(policies)
    if not remaining:
        return False

    changed = False
    backoffs = (0.15, 0.25, 0.4, 0.6, 1.0)
    for attempt in range(len(backoffs) + 1):
        if read_text(INTEL_PSTATE / "no_turbo") != "0":
            return False

        if attempt == 2:
            max_pct = read_text(INTEL_PSTATE / "max_perf_pct", "0")
            if max_pct.isdigit() and int(max_pct) >= 90:
                try:
                    write_text(INTEL_PSTATE / "no_turbo", "1")
                    time.sleep(0.05)
                    write_text(INTEL_PSTATE / "no_turbo", "0")
                    time.sleep(0.05)
                except OSError:
                    pass

        for p, max_f, _ in remaining:
            try:
                write_text(p / "scaling_max_freq", max_f)
                changed = True
            except OSError:
                pass

        remaining = _clamped_policies(policies)
        if not remaining:
            break
        if attempt < len(backoffs):
            time.sleep(backoffs[attempt])

    if not quiet:
        p0 = read_text(Path("/sys/devices/system/cpu/cpufreq/policy0/scaling_max_freq"))
        p4 = read_text(Path("/sys/devices/system/cpu/cpufreq/policy4/scaling_max_freq"))
        e12 = read_text(Path("/sys/devices/system/cpu/cpufreq/policy12/scaling_max_freq"))
        if not remaining and changed:
            print(f"[OK] Unclamped scaling_max_freq -> P0={p0} / P4={p4} / E12={e12} kHz")
        elif remaining:
            print(
                f"[WARN] scaling_max_freq still clamped ({len(remaining)}/{len(policies)} policies): "
                f"P0={p0} / P4={p4} / E12={e12} kHz",
                file=sys.stderr,
            )
    return changed and not remaining


# ---------------------------------------------------------------------------
# Hybrid Core Pinning (user.slice AllowedCPUs)
# ---------------------------------------------------------------------------

def expand_cpu_list(spec: str) -> list[int]:
    cpus: list[int] = []
    for part in spec.split(","):
        part = part.strip()
        if not part:
            continue
        if "-" in part:
            a, b = part.split("-", 1)
            cpus.extend(range(int(a), int(b) + 1))
        else:
            cpus.append(int(part))
    return sorted(set(cpus))


def compact_cpu_list(nums: list[int]) -> str:
    ordered = sorted(set(nums))
    if not ordered:
        return ""
    ranges: list[str] = []
    start = prev = ordered[0]
    for n in ordered[1:]:
        if n == prev + 1:
            prev = n
        else:
            ranges.append(f"{start}-{prev}" if start != prev else str(start))
            start = prev = n
    ranges.append(f"{start}-{prev}" if start != prev else str(start))
    return ",".join(ranges)


def detect_cpu_sets() -> dict[str, str]:
    p_raw = read_text(Path("/sys/devices/cpu_core/cpus"), "")
    e_raw = read_text(Path("/sys/devices/cpu_atom/cpus"), "")
    if not p_raw or not e_raw:
        return {"all": "", "ecores": "12-19", "2p8e": "0,2,12-19"}

    p_cpus = expand_cpu_list(p_raw)
    e_cpus = expand_cpu_list(e_raw)

    p_phys_first: list[int] = []
    seen_p_cores: set[str] = set()
    for cpu_id in p_cpus:
        sib = read_text(Path(f"/sys/devices/system/cpu/cpu{cpu_id}/topology/thread_siblings_list"), str(cpu_id))
        if sib not in seen_p_cores:
            seen_p_cores.add(sib)
            p_phys_first.append(cpu_id)

    return {
        "all": "",
        "ecores": compact_cpu_list(e_cpus),
        "2p8e": compact_cpu_list(p_phys_first[:2] + e_cpus),
    }


def get_cores_status() -> str:
    if not shutil.which("systemctl"):
        return "N/A"
    res = run_cmd(["systemctl", "show", "-p", "AllowedCPUs", "--value", "user.slice"], timeout=5.0)
    if res.returncode != 0:
        return "N/A"
    val = res.stdout.strip()
    if not val:
        return "all (unrestricted)"
    sets = detect_cpu_sets()
    if val == sets["ecores"]:
        return f"{val} (ecores)"
    if val == sets["2p8e"]:
        return f"{val} (2p8e)"
    return val


def set_cores_mode(mode: str, quiet: bool = False) -> None:
    if not shutil.which("systemctl"):
        sys.exit("Error: systemctl not found.")
    sets = detect_cpu_sets()
    cpuset = sets[mode]
    res = run_cmd(["systemctl", "set-property", "--runtime", "user.slice", f"AllowedCPUs={cpuset}"], timeout=8.0)
    if res.returncode != 0:
        sys.exit(f"Error setting user.slice AllowedCPUs={cpuset}: {res.stderr.strip()}")
    if mode in ("all", "2p8e"):
        unclamp_freqs_if_turbo_on(quiet=quiet, wait_for_turbo=True)
    if not quiet:
        label = "all (unrestricted)" if not cpuset else f"{cpuset} ({mode})"
        print(f"[OK] user.slice AllowedCPUs -> {label}")


# ---------------------------------------------------------------------------
# Intel RAPL (MSR + MMIO)
# ---------------------------------------------------------------------------

def read_rapl_watts() -> tuple[int | None, int | None, int | None, int | None]:
    def _read_w(base: Path, fname: str) -> int | None:
        raw = read_text(base / fname, "")
        return int(raw) // 1_000_000 if raw.isdigit() else None

    p1 = _read_w(RAPL_PKG, "constraint_0_power_limit_uw")
    p2 = _read_w(RAPL_PKG, "constraint_1_power_limit_uw")
    m1 = _read_w(RAPL_MMIO, "constraint_0_power_limit_uw") if RAPL_MMIO.is_dir() else None
    m2 = _read_w(RAPL_MMIO, "constraint_1_power_limit_uw") if RAPL_MMIO.is_dir() else None
    return p1, p2, m1, m2


def snapshot_stock_rapl_if_uncapped() -> None:
    """Save current uncapped RAPL limits before entering `low` mode so exit restores cleanly."""
    p1, p2, m1, m2 = read_rapl_watts()
    if p1 is not None and p1 >= 45:
        update_state(saved_rapl={"pkg": [p1, p2], "mmio": [m1, m2]})


def set_rapl(pl1_w: int, pl2_w: int | None = None, quiet: bool = False) -> None:
    if not RAPL_PKG.is_dir():
        if not quiet:
            sys.exit("Error: intel-rapl:0 not found.")
        return
    if not (10 <= pl1_w <= 125):
        sys.exit("Error: RAPL PL1 must be between 10 and 125 W.")
    write_text(RAPL_PKG / "constraint_0_power_limit_uw", str(pl1_w * 1_000_000))
    if RAPL_MMIO.is_dir():
        try:
            write_text(RAPL_MMIO / "constraint_0_power_limit_uw", str(pl1_w * 1_000_000))
        except OSError:
            pass
    if pl2_w is not None:
        if not (pl1_w <= pl2_w <= 165):
            sys.exit(f"Error: RAPL PL2 must be between {pl1_w} and 165 W.")
        write_text(RAPL_PKG / "constraint_1_power_limit_uw", str(pl2_w * 1_000_000))
        if RAPL_MMIO.is_dir():
            try:
                write_text(RAPL_MMIO / "constraint_1_power_limit_uw", str(pl2_w * 1_000_000))
            except OSError:
                pass
    if not quiet:
        if pl2_w is not None:
            print(f"[OK] Intel RAPL -> PL1={pl1_w} W, PL2={pl2_w} W (MSR + MMIO)")
        else:
            print(f"[OK] Intel RAPL -> PL1={pl1_w} W (MSR + MMIO)")


def restore_rapl_if_clamped(target_mode: str, quiet: bool = False) -> None:
    """Restore RAPL MSR/MMIO when leaving `low` if EC did not raise BOTH PL1 and PL2."""
    p1, p2, m1, m2 = read_rapl_watts()
    need_pkg = (p1 is not None and p1 < 45) or (p2 is not None and p2 < 45)
    need_mmio = (m1 is not None and m1 < 45) or (m2 is not None and (m2 < 45 or (m1 is not None and m2 < m1)))
    if not (need_pkg or need_mmio):
        return

    saved = load_state().get("saved_rapl")
    fb_pl1, fb_pl2 = STOCK_RAPL_FALLBACK.get(target_mode, (65, 125))
    pkg_pl1, pkg_pl2 = fb_pl1, fb_pl2
    mmio_pl1, mmio_pl2 = fb_pl1, fb_pl2

    if isinstance(saved, dict):
        pkg_vals = saved.get("pkg")
        if isinstance(pkg_vals, list) and len(pkg_vals) == 2 and isinstance(pkg_vals[0], int) and pkg_vals[0] >= 45:
            pkg_pl1 = pkg_vals[0]
            pkg_pl2 = pkg_vals[1] if isinstance(pkg_vals[1], int) and pkg_vals[1] >= max(pkg_pl1, 45) else fb_pl2
        mmio_vals = saved.get("mmio")
        if isinstance(mmio_vals, list) and len(mmio_vals) == 2 and isinstance(mmio_vals[0], int) and mmio_vals[0] >= 45:
            mmio_pl1 = mmio_vals[0]
            mmio_pl2 = mmio_vals[1] if isinstance(mmio_vals[1], int) and mmio_vals[1] >= max(mmio_pl1, 45) else fb_pl2

    # Keep EC's PL1 if EC already raised it (>=45W) for the new profile, only lifting PL2 if latched.
    if p1 is not None and p1 >= 45:
        pkg_pl1 = p1
        if pkg_pl2 < pkg_pl1:
            pkg_pl2 = max(fb_pl2, pkg_pl1)
    if m1 is not None and m1 >= 45:
        mmio_pl1 = m1
        if mmio_pl2 < mmio_pl1:
            mmio_pl2 = max(fb_pl2, mmio_pl1)

    if need_pkg and RAPL_PKG.is_dir():
        try:
            write_text(RAPL_PKG / "constraint_0_power_limit_uw", str(pkg_pl1 * 1_000_000))
            write_text(RAPL_PKG / "constraint_1_power_limit_uw", str(pkg_pl2 * 1_000_000))
        except OSError:
            pass
    if need_mmio and RAPL_MMIO.is_dir():
        try:
            write_text(RAPL_MMIO / "constraint_0_power_limit_uw", str(mmio_pl1 * 1_000_000))
            write_text(RAPL_MMIO / "constraint_1_power_limit_uw", str(mmio_pl2 * 1_000_000))
        except OSError:
            pass
    if not quiet:
        print(f"[OK] Intel RAPL restored -> MSR {pkg_pl1}/{pkg_pl2} W (MMIO {mmio_pl1}/{mmio_pl2} W)")
