"""CLI argument parser and command dispatcher for loq-power."""

from __future__ import annotations

import argparse
import sys
from pathlib import Path

from .constants import ATTR_MAP, BAT_DIR, NVIDIA_POWERD_DROPIN, NVIDIA_POWERD_SERVICE
from .cpu import get_cores_status, set_cores_mode, set_rapl, unclamp_freqs_if_turbo_on
from .hw import (
    apply_r8169_aspm,
    apply_xhci_ltr,
    cmd_hw_bench,
    cmd_s70,
    format_r8169_status,
    format_s70_status,
    read_xhci_ltr_line,
)
from .modes import (
    cmd_mode,
    cmd_sync,
    cmd_tdp_apply,
    cmd_tdp_delete,
    cmd_tdp_save,
    cmd_tdp_set,
    cmd_tdp_stock,
)
from .notify import push_noctalia_refresh
from .platform import (
    cmd_fan,
    cmd_ui,
    find_platform_profile_dir,
    set_battery_mode,
    set_ec_profile,
    set_nvidia_powerd,
)
from .state import get_all_tdp_presets, get_last_tdp_preset, set_last_tdp_preset, sync_lock, update_state
from .status import cmd_gpu_status, cmd_status
from .sysfs import ensure_root, format_power_source, get_service_state, is_on_ac, read_text
from .watch import cmd_watch


def _add_wmi_limit_args(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("--pl1", type=int, help="CPU sustained PL1 (50..85 W)")
    parser.add_argument("--pl2", type=int, help="CPU short-term PL2 (60..157 W)")
    parser.add_argument("--cl", type=int, help="CPU cross-loading limit w/ GPU (20..70 W)")
    parser.add_argument("--tau", type=int, help="CPU PL1 tau window (20..160 s)")
    parser.add_argument("--cpu-temp", dest="cpu_temp", type=int, help="CPU thermal throttling limit (85..100 °C)")
    parser.add_argument("--gpu", type=int, help="NVIDIA GPU cTGP base (45..100 W)")
    parser.add_argument("--ppab", type=int, help="NVIDIA GPU Dynamic Boost PPAB (10..15 W)")
    parser.add_argument("--gpu-temp", dest="gpu_temp", type=int, help="GPU thermal throttling limit (75..87 °C)")
    parser.add_argument("--gpu-cpu-boost", dest="gpu_cpu_boost", type=int, help="GPU->CPU boost (0..15 W)")
    parser.add_argument("--ac-offset", dest="ac_offset", type=int, help="GPU AC baseline offset (10..50 W)")


def build_parser() -> argparse.ArgumentParser:
    prog = Path(sys.argv[0]).name or "loq-power"
    parser = argparse.ArgumentParser(
        prog=prog,
        description="Unified layered power manager for Lenovo LOQ 15IRX10.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=(
            "Examples:\n"
            "  loq-power status                  # Full overview (rootless, no-wake)\n"
            "  loq-power mode low                # Switch to low (EC low-power + E-cores + RAPL 12/20W + 60Hz)\n"
            "  loq-power mode balanced           # Switch to balanced (AC default, 4.9 GHz, powerd OFF, 144Hz)\n"
            "  loq-power mode performance        # Switch to performance (EC performance, powerd ON on AC)\n"
            "  loq-power mode cycle              # Cycle low -> balanced -> performance (rootless)\n"
            "  loq-power tdp list                # List custom AC TDP/TGP presets\n"
            "  loq-power tdp apply game-cool     # Apply custom TDP preset (EC custom + WMI limits)\n"
            "  loq-power tdp stock               # Reset custom TDP back to stock EC profile\n"
            "  loq-power tdp set --pl1 60 --gpu 95 --ppab 15 --cpu-temp 85\n"
            "  loq-power tdp rapl 20 35          # Set Intel RAPL PL1/PL2 manually\n"
            "  loq-power fan 3500                # Set both fans to 3500 RPM (auto | <rpm> [<rpm2>])\n"
            "  loq-power cpu cores ecores        # Pin user.slice to E-cores only (all|ecores|2p8e)\n"
            "  loq-power gpu powerd on           # Manage nvidia-powerd manually\n"
            "  loq-power ui low                  # Override Hyprland/PipeWire UI (auto|low|full)\n"
            "  loq-power hw s70 status           # Inspect S70 BLADE sleep & UDisks2 state\n"
            "  loq-power battery full            # Temporarily charge to 100% (conservation|full|fast)\n"
        ),
    )
    sub = parser.add_subparsers(
        dest="cmd",
        metavar="{status,mode,tdp,ec,fan,cpu,gpu,ui,hw,battery,watch}",
    )

    sub.add_parser("status", help="Show unified status across all categories (rootless, no-wake)")

    p_mode = sub.add_parser("mode", help="Get or switch top-level mode: low | balanced | performance | cycle")
    p_mode.add_argument(
        "target",
        nargs="?",
        choices=["low", "balanced", "performance", "cycle", "power-saver", "bal", "perf"],
        help="Target mode or 'cycle' (omit to print current mode)",
    )
    p_mode.add_argument("--no-notify", action="store_true", help="Do not send desktop notification")

    p_tdp = sub.add_parser("tdp", help="Manage custom TDP/TGP WMI presets & Intel RAPL limits")
    tdp_sub = p_tdp.add_subparsers(dest="tdp_cmd")
    tdp_sub.add_parser("list", help="List available custom TDP presets (built-in + user-saved)")
    p_tdp_apply = tdp_sub.add_parser("apply", help="Apply a custom TDP/TGP preset (switches EC -> custom)")
    p_tdp_apply.add_argument("name", help="Preset name (see 'loq-power tdp list')")
    p_tdp_apply.add_argument("--no-notify", action="store_true")
    p_tdp_stock = tdp_sub.add_parser("stock", help="Reset custom TDP back to stock EC profile of current mode")
    p_tdp_stock.add_argument("--no-notify", action="store_true")
    p_tdp_def = tdp_sub.add_parser("default", help="Get or set the preset auto-applied when Fn+Q enters custom")
    p_tdp_def.add_argument("name", nargs="?", help="Preset name (omit to print current default)")

    p_tdp_set = tdp_sub.add_parser("set", help="Set custom Lenovo WMI CPU/GPU TDP & thermal limits live")
    _add_wmi_limit_args(p_tdp_set)
    p_tdp_set.add_argument("--powerd", choices=["on", "off"], help="Optionally set nvidia-powerd on/off")
    p_tdp_set.add_argument("--no-notify", action="store_true", help="Do not show center OSD (for live UI sliders)")

    p_tdp_save = tdp_sub.add_parser("save", help="Create or update a custom TDP/TGP/thermal preset")
    p_tdp_save.add_argument("name", help="Preset name (a-z, 0-9, '-', '_', max 20 chars)")
    p_tdp_save.add_argument("--from-current", action="store_true", help="Capture current live WMI values as base")
    _add_wmi_limit_args(p_tdp_save)
    p_tdp_save.add_argument("--powerd", choices=["on", "off"], help="Set nvidia-powerd state for this preset")
    p_tdp_save.add_argument("--desc", help="Optional human-readable description")
    p_tdp_save.add_argument("--apply", action="store_true", help="Immediately apply preset after saving")
    p_tdp_save.add_argument("--no-notify", action="store_true")

    p_tdp_del = tdp_sub.add_parser("delete", help="Delete a user preset or reset an overridden built-in preset")
    p_tdp_del.add_argument("name", help="Preset name to delete or restore")

    p_tdp_rapl = tdp_sub.add_parser("rapl", help="Set Intel RAPL CPU package PL1 [PL2] in Watts (MSR + MMIO)")
    p_tdp_rapl.add_argument("pl1", type=int, help="PL1 in Watts (10..125)")
    p_tdp_rapl.add_argument("pl2", type=int, nargs="?", help="Optional PL2 in Watts (pl1..165)")

    p_ec = sub.add_parser("ec", help="Direct Lenovo EC platform_profile control (low-level, like Fn+Q)")
    p_ec.add_argument(
        "action",
        nargs="?",
        default="status",
        choices=["status", "low-power", "balanced", "performance", "max-power", "custom"],
    )

    p_fan = sub.add_parser("fan", help="Inspect or set Lenovo fan RPM via lenovo_wmi_other hwmon")
    p_fan.add_argument(
        "targets",
        nargs="*",
        help="status | auto | <rpm> | <rpm1> <rpm2> (safe range 1500..6000 RPM, step 100)",
    )

    p_cpu = sub.add_parser("cpu", help="CPU core pinning (user.slice) and frequency unclamp")
    cpu_sub = p_cpu.add_subparsers(dest="cpu_cmd")
    p_cpu_cores = cpu_sub.add_parser("cores", help="Get or set user.slice AllowedCPUs")
    p_cpu_cores.add_argument("mode", nargs="?", choices=["all", "ecores", "2p8e"])
    cpu_sub.add_parser("unclamp", help="Force-unclamp intel_pstate scaling_max_freq up to turbo max")

    p_gpu = sub.add_parser("gpu", help="NVIDIA RTX 5060 RTD3 inspection (no-wake) & nvidia-powerd")
    gpu_sub = p_gpu.add_subparsers(dest="gpu_cmd")
    p_gpu_st = gpu_sub.add_parser("status", help="Inspect PCIe D3cold chain & processes holding dGPU")
    p_gpu_st.add_argument("-a", "--all", action="store_true", help="Also inspect root-owned processes (uses sudo)")
    p_gpu_pd = gpu_sub.add_parser("powerd", help="Manage nvidia-powerd.service (45W VBIOS cap lift)")
    p_gpu_pd.add_argument("action", nargs="?", default="status", choices=["status", "on", "off"])

    p_ui = sub.add_parser("ui", help="Hyprland refresh/visuals & PipeWire quantum (hypr-power-mode)")
    p_ui.add_argument("action", nargs="?", default="status", choices=["status", "auto", "low", "full", "ac", "bat"])

    p_hw = sub.add_parser("hw", help="Hardware hygiene fixes (r8169 ASPM, XHCI LTR, S70 BLADE, sync)")
    hw_sub = p_hw.add_subparsers(dest="hw_cmd")
    p_hw_sync = hw_sub.add_parser("sync", help="Re-apply hardware sync for active/specified mode")
    p_hw_sync.add_argument(
        "target", nargs="?", default="auto", choices=["auto", "low", "balanced", "performance", "ac", "bat"]
    )
    p_hw_sync.add_argument("-q", "--quiet", action="store_true")
    p_hw_sync.add_argument(
        "--no-s70-reset",
        action="store_true",
        help="Only sleep S70 if udisks2 is active (used by udev AC/BAT hook)",
    )
    p_hw_r8169 = hw_sub.add_parser("r8169", help="Enforce PCIe ASPM L1/L1.1/L1.2 on Realtek r8169")
    p_hw_r8169.add_argument("-q", "--quiet", action="store_true")
    p_hw_ltr = hw_sub.add_parser("xhci-ltr", help="Control Intel PMC PMC0:XHCI LTR_IGNORE")
    p_hw_ltr.add_argument("action", nargs="?", default="status", choices=["status", "auto", "ignore", "restore"])
    p_hw_s70 = hw_sub.add_parser("s70", help="Manage S70 BLADE SSD PS4 sleep & UDisks2 auto-stop")
    p_hw_s70.add_argument("action", nargs="?", default="status", choices=["status", "sleep", "wake"])
    p_hw_s70.add_argument("-f", "--force", action="store_true", help="Stop udisks2 even if a GUI file manager is open")
    hw_sub.add_parser("on-ac", help="Exit 0 if on AC/USB-C PD power, 1 if on battery (useful in scripts)")
    p_hw_bench = hw_sub.add_parser(
        "bench", help="Sample Package C-states (PC2..PC10), RAPL & BAT1 draw over N seconds"
    )
    p_hw_bench.add_argument(
        "seconds", nargs="?", type=int, default=5, help="Sample duration in seconds (1..60, default 5)"
    )

    p_bat = sub.add_parser("battery", help="Get or set Lenovo battery charge mode (charge_types)")
    p_bat.add_argument("mode", nargs="?", default="status", choices=["status", "conservation", "full", "fast"])

    sub.add_parser("watch", help="Run zero-polling D-Bus + Fn+Q EC + UDisks2 daemon (loq-power.service)")
    return parser


def _handle_tdp(args: argparse.Namespace) -> None:
    all_presets = get_all_tdp_presets()
    if not args.tdp_cmd or args.tdp_cmd == "list":
        fnq_def = get_last_tdp_preset()
        print("Custom TDP/TGP presets (`loq-power tdp apply <name>`):")
        for name, cfg in all_presets.items():
            tags: list[str] = []
            if cfg.get("overridden"):
                tags.append("edited")
            elif not cfg.get("builtin"):
                tags.append("custom")
            if name == fnq_def:
                tags.append("Fn+Q custom")
            tag_str = f"  [{', '.join(tags)}]" if tags else ""
            print(f"  {name:<14} : {cfg['desc']}{tag_str}")
        print("\nOther commands:")
        print("  stock          : Reset custom TDP back to stock EC profile of current mode")
        print("  default [name] : Show/set preset auto-applied on Fn+Q -> custom")
        print("  set ...        : Set custom WMI limits live (e.g. --pl1 60 --cpu-temp 88 --gpu 95)")
        print("  save <name>... : Create/update a custom preset (--from-current, --apply)")
        print("  delete <name>  : Delete a custom preset (or restore overridden built-in)")
        print("  rapl PL1 [PL2] : Set Intel RAPL package limits in Watts")
        return

    if args.tdp_cmd == "default" and not args.name:
        fnq_def = get_last_tdp_preset()
        print(f"Fn+Q custom preset : {fnq_def} ({all_presets[fnq_def]['desc']})")
        return

    ensure_root()
    if args.tdp_cmd == "apply":
        cmd_tdp_apply(args.name, notify=not args.no_notify)
    elif args.tdp_cmd == "stock":
        cmd_tdp_stock(notify=not args.no_notify)
    elif args.tdp_cmd == "default":
        if args.name not in all_presets:
            sys.exit(f"Error: unknown preset '{args.name}'. Available: {', '.join(all_presets.keys())}")
        set_last_tdp_preset(args.name)
        print(f"[OK] Fn+Q custom preset -> {args.name} ({all_presets[args.name]['desc']})")
        push_noctalia_refresh()
    elif args.tdp_cmd == "set":
        vals = {k: getattr(args, k) for k in ATTR_MAP if getattr(args, k) is not None}
        powerd_opt = None if args.powerd is None else (args.powerd == "on")
        if not vals and powerd_opt is None:
            sys.exit(
                "Specify at least one limit, e.g.: "
                "loq-power tdp set --pl1 65 --pl2 110 --gpu 95 --ppab 15 --cpu-temp 88"
            )
        cmd_tdp_set(vals, powerd=powerd_opt, notify=not args.no_notify)
    elif args.tdp_cmd == "save":
        vals = {k: getattr(args, k) for k in ATTR_MAP if getattr(args, k) is not None}
        powerd_opt = None if args.powerd is None else (args.powerd == "on")
        cmd_tdp_save(
            args.name,
            overrides=vals,
            from_current=args.from_current,
            powerd=powerd_opt,
            desc=args.desc,
            apply_now=args.apply,
            notify=not args.no_notify,
        )
    elif args.tdp_cmd == "delete":
        cmd_tdp_delete(args.name)
    elif args.tdp_cmd == "rapl":
        with sync_lock():
            set_rapl(args.pl1, args.pl2)
            update_state(rapl_override=[args.pl1, args.pl2])
        push_noctalia_refresh()


def _handle_ec(args: argparse.Namespace) -> None:
    pdir = find_platform_profile_dir()
    if args.action == "status":
        if not pdir:
            print("Lenovo EC platform_profile: not found")
        else:
            print(f"Driver  : {read_text(pdir / 'name')}")
            print(f"Profile : {read_text(pdir / 'profile')}")
            print(f"Choices : {read_text(pdir / 'choices')}")
        return
    ensure_root()
    set_ec_profile(args.action)


def _handle_cpu(args: argparse.Namespace) -> None:
    if not args.cpu_cmd:
        print(f"User CPU set : {get_cores_status()}")
        p0 = read_text(Path("/sys/devices/system/cpu/cpufreq/policy0/scaling_max_freq"))
        p4 = read_text(Path("/sys/devices/system/cpu/cpufreq/policy4/scaling_max_freq"))
        e12 = read_text(Path("/sys/devices/system/cpu/cpufreq/policy12/scaling_max_freq"))
        print(f"scaling_max  : P0={p0} | P4={p4} | E12={e12} kHz")
        return
    if args.cpu_cmd == "cores":
        if not args.mode:
            print(f"User CPU set : {get_cores_status()}")
            return
        ensure_root()
        set_cores_mode(args.mode)
    elif args.cpu_cmd == "unclamp":
        ensure_root()
        if not unclamp_freqs_if_turbo_on(quiet=False, wait_for_turbo=False):
            print("[OK] scaling_max_freq already unclamped (or Turbo is OFF).")


def _handle_gpu(args: argparse.Namespace) -> None:
    if not args.gpu_cmd or args.gpu_cmd == "status":
        cmd_gpu_status(all_procs=bool(getattr(args, "all", False)))
        return
    if args.gpu_cmd == "powerd":
        if args.action == "status":
            st = get_service_state(NVIDIA_POWERD_SERVICE)
            dropin = "installed" if NVIDIA_POWERD_DROPIN.exists() else "MISSING"
            print(f"nvidia-powerd : {st}")
            print(f"cpufreq dropin: {dropin} ({NVIDIA_POWERD_DROPIN})")
            print(f"Power source  : {format_power_source()}")
            return
        ensure_root()
        set_nvidia_powerd(args.action == "on", allow_on_battery=True)
        push_noctalia_refresh()


def _handle_hw(args: argparse.Namespace) -> None:
    if not args.hw_cmd:
        print(f"Power source  : {format_power_source()}")
        print(f"r8169 ASPM    : {format_r8169_status()}")
        print(f"S70 BLADE SSD : {format_s70_status()}")
        _, _, line = read_xhci_ltr_line()
        print(f"PMC0:XHCI LTR : {line}")
        return
    if args.hw_cmd == "on-ac":
        sys.exit(0 if is_on_ac() else 1)
    if args.hw_cmd == "s70":
        cmd_s70(args.action, force=args.force)
        return
    if args.hw_cmd == "xhci-ltr" and args.action == "status":
        _, _, line = read_xhci_ltr_line()
        print(f"Power source : {format_power_source()}")
        print(f"XHCI LTR     : {line}")
        return
    if args.hw_cmd == "bench":
        cmd_hw_bench(args.seconds)
        return
    ensure_root()
    if args.hw_cmd == "sync":
        cmd_sync(args.target, quiet=args.quiet, sleep_s70=not args.no_s70_reset)
    elif args.hw_cmd == "r8169":
        apply_r8169_aspm(quiet=args.quiet)
    elif args.hw_cmd == "xhci-ltr":
        apply_xhci_ltr(args.action)


def _handle_battery(args: argparse.Namespace) -> None:
    if args.mode == "status":
        cap = read_text(BAT_DIR / "capacity")
        bstat = read_text(BAT_DIR / "status")
        ctypes = read_text(BAT_DIR / "charge_types")
        print(f"Battery     : {cap}% ({bstat})")
        print(f"Charge mode : {ctypes}")
        return
    ensure_root()
    with sync_lock():
        set_battery_mode(args.mode)
    push_noctalia_refresh()


def main(argv: list[str] | None = None) -> None:
    parser = build_parser()
    args = parser.parse_args(argv)

    if not args.cmd or args.cmd == "status":
        cmd_status()
    elif args.cmd == "mode":
        cmd_mode(target=args.target, notify=not args.no_notify)
    elif args.cmd == "ui":
        cmd_ui(args.action)
    elif args.cmd == "tdp":
        _handle_tdp(args)
    elif args.cmd == "ec":
        _handle_ec(args)
    elif args.cmd == "fan":
        cmd_fan(args.targets)
    elif args.cmd == "cpu":
        _handle_cpu(args)
    elif args.cmd == "gpu":
        _handle_gpu(args)
    elif args.cmd == "hw":
        _handle_hw(args)
    elif args.cmd == "battery":
        _handle_battery(args)
    elif args.cmd == "watch":
        ensure_root()
        cmd_watch()
