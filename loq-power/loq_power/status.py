"""Rootless, 100% no-wake system status & NVIDIA RTX 5060 RTD3 diagnostics."""

from __future__ import annotations

import glob
import os
import shutil
import subprocess
from pathlib import Path

from .constants import (
    ATTR_MAP,
    BAT_DIR,
    CPU0_FREQ,
    DGPU_PCI,
    INTEL_PSTATE,
    NVIDIA_POWERD_DROPIN,
    NVIDIA_POWERD_SERVICE,
    TLP_TO_MODE,
    WMI_OTHER_DIR,
)
from .cpu import get_cores_status, read_rapl_watts
from .hw import format_r8169_status, format_s70_status, read_xhci_ltr_line
from .platform import (
    find_hypr_power_mode,
    find_platform_profile_dir,
    format_fan_summary,
    get_wmi_attr_info,
)
from .state import get_last_tdp_preset, load_state
from .sysfs import (
    ensure_root,
    find_igpu_drm_dir,
    format_power_source,
    get_service_state,
    read_text,
    read_tlp_profile,
    run_cmd,
)


def format_ms(raw: str) -> str:
    if not raw.isdigit():
        return "N/A"
    sec = int(raw) // 1000
    h, rem = divmod(sec, 3600)
    m, s = divmod(rem, 60)
    if h:
        return f"{h}h {m:02d}m {s:02d}s"
    if m:
        return f"{m}m {s:02d}s"
    return f"{s}s"


def _read_ui_summary() -> str | None:
    exe = find_hypr_power_mode()
    if not exe or os.geteuid() == 0:
        return None
    res = subprocess.run([exe, "status", "--brief"], capture_output=True, text=True)
    if res.returncode == 0 and res.stdout.strip():
        return res.stdout.strip()
    return None


def cmd_status() -> None:
    state = load_state()
    cap = read_text(BAT_DIR / "capacity")
    bstat = read_text(BAT_DIR / "status")
    ctypes = read_text(BAT_DIR / "charge_types")
    pnow_uw = read_text(BAT_DIR / "power_now", "0")
    pnow_w = f"{int(pnow_uw) / 1_000_000:.2f} W" if pnow_uw.isdigit() else "N/A"

    print("=== 1. Power & Battery ===")
    print(f"  Source        : {format_power_source()}")
    print(f"  Battery       : {cap}% ({bstat}, draw: {pnow_w})")
    print(f"  Charge mode   : {ctypes}")

    print("\n=== 2. Mode, TLP & Lenovo EC ===")
    tlp_prof = read_tlp_profile() or "N/A"
    cur_mode = TLP_TO_MODE.get(tlp_prof, state.get("mode", "N/A"))
    pdir = find_platform_profile_dir()
    ec_prof = read_text(pdir / "profile") if pdir else "N/A"
    ec_choices = read_text(pdir / "choices") if pdir else "N/A"
    ec_drv = read_text(pdir / "name") if pdir else "N/A"
    tdp_active = state.get("tdp") if ec_prof == "custom" else None
    tdp_label = (
        f"{tdp_active} ({state.get('tdp_desc', 'custom WMI')})"
        if tdp_active
        else ("custom (manual)" if ec_prof == "custom" else "stock (EC default)")
    )

    print(f"  Active mode   : {cur_mode}  (TLP/Noctalia: {tlp_prof} | AC default: balanced, BAT default: low)")
    print(f"  Custom TDP    : {tdp_label}  (Fn+Q custom -> {get_last_tdp_preset()})")
    print(f"  Lenovo EC     : {ec_prof}  (Fn+Q synced via {ec_drv}; choices: {ec_choices})")
    print(f"  Lenovo Fans   : {format_fan_summary(ec_prof)}")
    print(f"  Daemon watch  : {get_service_state('loq-power.service')}  (D-Bus + Fn+Q EC + UDisks2 S70)")

    print("\n=== 3. CPU, RAPL & Intel iGPU ===")
    epp = read_text(CPU0_FREQ / "energy_performance_preference")
    gov = read_text(CPU0_FREQ / "scaling_governor")
    no_turbo = read_text(INTEL_PSTATE / "no_turbo")
    max_pct = read_text(INTEL_PSTATE / "max_perf_pct")
    hwp_dyn = read_text(INTEL_PSTATE / "hwp_dynamic_boost")
    p0_max = read_text(Path("/sys/devices/system/cpu/cpufreq/policy0/scaling_max_freq"))
    p4_max = read_text(Path("/sys/devices/system/cpu/cpufreq/policy4/scaling_max_freq"))
    e12_max = read_text(Path("/sys/devices/system/cpu/cpufreq/policy12/scaling_max_freq"))
    print(
        f"  CPU governor  : {gov} | EPP: {epp} | max_perf: {max_pct}% | "
        f"turbo: {'OFF' if no_turbo == '1' else 'ON'} | HWP dyn boost: {hwp_dyn}"
    )
    print(f"  scaling_max   : P0={p0_max} | P4={p4_max} | E12={e12_max} kHz")
    print(f"  User CPU set  : {get_cores_status()}")

    p1, p2, m1, m2 = read_rapl_watts()
    if p1 is not None and p2 is not None:
        mmio_str = f"  (MMIO: {m1}/{m2} W)" if (m1 is not None and m2 is not None) else ""
        print(f"  Intel RAPL    : PL1 = {p1} W | PL2 = {p2} W{mmio_str}")

    igpu_drm = find_igpu_drm_dir()
    if igpu_drm:
        gmin = read_text(igpu_drm / "gt_min_freq_mhz")
        gmax = read_text(igpu_drm / "gt_max_freq_mhz")
        gbst = read_text(igpu_drm / "gt_boost_freq_mhz")
        print(f"  Intel iGPU    : {igpu_drm.name} min={gmin} | max={gmax} | boost={gbst} MHz")

    print("\n=== 4. Lenovo WMI TDP Limits (lenovo-wmi-other-0) ===")
    if WMI_OTHER_DIR.is_dir():
        for key, (attr_name, label) in ATTR_MAP.items():
            info = get_wmi_attr_info(attr_name)
            if info["exists"]:
                flag = f"--{key.replace('_', '-')}"
                print(
                    f"  {flag:<15} {label:<28} : {str(info['cur']):>4}  "
                    f"(min={info['min']}, max={info['max']}, def={info['def']})"
                )
    else:
        print("  Not available")

    print("\n=== 5. NVIDIA RTX 5060 (no-wake) ===")
    pstate = read_text(DGPU_PCI / "power_state")
    rstat = read_text(DGPU_PCI / "power/runtime_status")
    rctrl = read_text(DGPU_PCI / "power/control")
    print(f"  PCI 01:00.0   : state={pstate} | runtime_status={rstat} | control={rctrl}")
    powerd_st = get_service_state(NVIDIA_POWERD_SERVICE)
    dropin_ok = "cpufreq RO drop-in OK" if NVIDIA_POWERD_DROPIN.exists() else "WARN: no cpufreq RO drop-in"
    print(f"  nvidia-powerd : {powerd_st}  ({dropin_ok}; lifts 45 W VBIOS cap to cTGP)")

    ui_summary = _read_ui_summary()
    if ui_summary:
        print("\n=== 6. UI (Hyprland & PipeWire) ===")
        print(f"  Display/Audio : {ui_summary}")

    print("\n=== 7. Hardware Hygiene (no-wake) ===")
    print(f"  r8169 ASPM    : {format_r8169_status()}")
    print(f"  S70 BLADE SSD : {format_s70_status()}")
    _, cur_ltr, ltr_line = read_xhci_ltr_line()
    if cur_ltr is not None:
        print(f"  PMC0:XHCI LTR : LTR_IGNORE={cur_ltr}  ({ltr_line})")
    else:
        print(f"  PMC0:XHCI LTR : {ltr_line}")


def cmd_gpu_status(all_procs: bool = False) -> None:
    if all_procs:
        ensure_root()

    print("=== PCIe Runtime PM Chain (no-wake check) ===")
    chain = [
        ("0000:00:01.0", "PEG010 Root Port"),
        ("0000:01:00.0", "RTX 5060 Mobile"),
        ("0000:01:00.1", "NVIDIA HDMI Audio"),
    ]
    dgpu_active = False
    for addr, label in chain:
        p = Path("/sys/bus/pci/devices") / addr
        state = read_text(p / "power_state")
        rstat = read_text(p / "power/runtime_status")
        ctrl = read_text(p / "power/control")
        susp = format_ms(read_text(p / "power/runtime_suspended_time"))
        act = format_ms(read_text(p / "power/runtime_active_time"))
        if addr == "0000:01:00.0" and rstat == "active":
            dgpu_active = True
        print(f"  {addr} ({label:<17}) : {state:<6} | {rstat:<9} | ctrl={ctrl:<4} | sleep={susp} / active={act}")

    psave = read_text(Path("/sys/module/snd_hda_intel/parameters/power_save"))
    pctrl = read_text(Path("/sys/module/snd_hda_intel/parameters/power_save_controller"))
    print(f"\n=== snd_hda_intel PM ===\n  power_save={psave} | power_save_controller={pctrl}")

    print("\n=== Processes Holding NVIDIA / dGPU Devices ===")
    dev_nodes = sorted(
        set(glob.glob("/dev/nvidia*"))
        | set(glob.glob("/dev/dri/by-path/pci-0000:01:00.0-*"))
    )
    if not dev_nodes:
        print("  No NVIDIA device nodes found.")
        return

    if shutil.which("fuser"):
        res = run_cmd(["fuser", "-v", *dev_nodes], timeout=5.0)
        output = (res.stderr or "").strip()
        if output:
            for line in output.splitlines():
                print(f"  {line}")
        else:
            print("  None (no visible processes holding dGPU).")
            if dgpu_active and os.geteuid() != 0:
                refcnt = read_text(Path("/sys/module/nvidia/refcnt"), "")
                holders_dir = Path("/sys/module/nvidia/holders")
                holders = len(list(holders_dir.glob("*"))) if holders_dir.is_dir() else 0
                if refcnt.isdigit() and int(refcnt) > holders:
                    hidden_fds = int(refcnt) - holders
                    suspects: list[str] = []
                    for p in Path("/proc").iterdir():
                        if not p.name.isdigit():
                            continue
                        fd_dir = p / "fd"
                        if not os.access(fd_dir, os.R_OK):
                            comm = read_text(p / "comm", "")
                            if comm in ("btop", "nvtop", "nvidia-powerd", "nvidia-persistenced"):
                                suspects.append(f"{comm} (pid {p.name})")
                    hint = f"; likely culprits: {', '.join(suspects)}" if suspects else ""
                    print(
                        f"  Note: nvidia module refcnt={refcnt} "
                        f"({hidden_fds} hidden FD(s) held by root or cap-protected apps{hint})."
                    )
                print("  Tip: run 'loq-power gpu status --all' to also inspect root & capability-protected processes.")
    else:
        print("  'fuser' not installed; cannot list processes.")
