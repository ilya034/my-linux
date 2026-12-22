"""Layer 2 orchestration: unified top-level modes (`low`/`balanced`/`performance`) and custom TDP."""

from __future__ import annotations

import shutil
import subprocess
import sys

from .constants import (
    ATTR_MAP,
    DEFAULT_FNQ_TDP,
    LOW_RAPL_WATTS,
    MODE_META,
    MODE_ORDER,
    MODE_TO_EC,
    MODE_TO_TLP,
    NVIDIA_POWERD_SERVICE,
    TDP_PRESETS,
    TLP_TO_MODE,
)
from .cpu import restore_rapl_if_clamped, set_cores_mode, set_rapl, snapshot_stock_rapl_if_uncapped
from .hw import apply_r8169_aspm, apply_xhci_ltr, is_udisks2_active, sleep_unmounted_s70_ps4
from .notify import push_noctalia_mode, push_noctalia_mode_and_osd, push_noctalia_refresh, show_power_osd
from .platform import (
    find_platform_profile_dir,
    get_wmi_attr_info,
    read_current_mode,
    read_current_wmi_values,
    reset_fans_auto,
    set_ec_profile,
    set_nvidia_powerd,
    set_tlp_profile,
    set_wmi_values,
    sync_ec_profile_safe,
    validate_wmi_values,
    wait_for_tlp_settle,
)
from .state import (
    clear_watch_suppress,
    format_preset_desc,
    get_all_tdp_presets,
    load_config,
    load_state,
    mark_ec_echo,
    mark_watch_suppress,
    save_config,
    set_last_tdp_preset,
    sync_lock,
    update_state,
    validate_preset_name,
)
from .sysfs import (
    get_service_state,
    is_on_ac,
    normalize_mode,
    read_text,
    read_tlp_profile,
    resolve_entrypoint,
    run_cmd,
)


def sync_for_mode(
    mode: str,
    quiet: bool = False,
    clear_tdp: bool = True,
    sleep_s70: bool = False,
) -> None:
    """Apply complete hardware stack matching a top-level mode (`low`, `balanced`, `performance`)."""
    mode = normalize_mode(mode)
    ec_target = MODE_TO_EC[mode]
    with sync_lock():
        if mode == "low":
            snapshot_stock_rapl_if_uncapped()

        # loq-power owns Lenovo EC platform_profile (TLP has PLATFORM_PROFILE_ON_*="" );
        # switch EC immediately so the keyboard LED updates without waiting for `tlp`.
        mark_ec_echo(ec_target, 2.5, replace=True)
        sync_ec_profile_safe(ec_target, quiet=quiet)

        # Let async `tlp` finish writing pcie_aspm / cpufreq before we enforce ASPM & RAPL
        wait_for_tlp_settle(timeout_s=2.0)

        if mode == "low":
            set_cores_mode("ecores", quiet=quiet)
            set_rapl(*LOW_RAPL_WATTS, quiet=quiet)
            apply_xhci_ltr("ignore", quiet=quiet)
            want_powerd = False
        else:
            set_cores_mode("all", quiet=quiet)
            restore_rapl_if_clamped(mode, quiet=quiet)
            apply_xhci_ltr("auto", quiet=quiet)
            want_powerd = (mode == "performance")

        apply_r8169_aspm(quiet=quiet)
        reset_fans_auto(quiet=True)

        # Persist state and refresh Noctalia immediately after fast sysfs/RAPL/cores sync,
        # before potentially slower S70 sleep or systemd nvidia-powerd start/stop.
        if clear_tdp:
            update_state(mode=mode, tdp=None, tdp_desc=None, rapl_override=None, fan_target=None)
        else:
            update_state(mode=mode, fan_target=None)
        push_noctalia_refresh()

        if sleep_s70 or is_udisks2_active():
            sleep_unmounted_s70_ps4(quiet=quiet)
        set_nvidia_powerd(want_powerd, quiet=quiet)

        # Refresh short echo window after potentially slow sync/S70 reset
        mark_ec_echo(ec_target, 1.5, replace=True)


def cmd_sync(target: str = "auto", quiet: bool = False, sleep_s70: bool = True) -> None:
    if target == "auto":
        tlp_prof = read_tlp_profile()
        if tlp_prof in TLP_TO_MODE:
            mode = TLP_TO_MODE[tlp_prof]
        else:
            mode = "balanced" if is_on_ac() else "low"
    elif target in ("ac", "bat"):
        mode = "balanced" if target == "ac" else "low"
    else:
        mode = normalize_mode(target)
    sync_for_mode(mode, quiet=quiet, sleep_s70=sleep_s70)


def cmd_mode(target: str | None = None, notify: bool = True) -> None:
    """Rootless top-level mode switcher (`low` / `balanced` / `performance` / `cycle`)."""
    cur_tlp = read_tlp_profile()
    cur_mode = read_current_mode()
    if target is None:
        tlp_prof = cur_tlp or "N/A"
        tdp_name = load_state().get("tdp")
        print(f"Active mode : {cur_mode} (TLP: {tlp_prof})")
        if tdp_name:
            print(f"TDP override: {tdp_name}")
        return

    if not shutil.which("tlpctl"):
        sys.exit("Error: tlpctl not found.")

    if target == "cycle":
        idx = MODE_ORDER.index(cur_mode) if cur_mode in MODE_ORDER else 0
        nxt_mode = MODE_ORDER[(idx + 1) % len(MODE_ORDER)]
    else:
        nxt_mode = normalize_mode(target)

    tlp_target = MODE_TO_TLP[nxt_mode]
    ec_dir = find_platform_profile_dir()
    ec_cur = read_text(ec_dir / "profile", "") if ec_dir else ""

    if cur_tlp == tlp_target and ec_cur != "custom":
        title, desc, icon = MODE_META[nxt_mode]
        print(f"[OK] Mode already {nxt_mode} ({desc})")
        if notify:
            show_power_osd(nxt_mode, title, desc, icon)
        push_noctalia_refresh()
        return

    title, desc, icon = MODE_META[nxt_mode]
    if notify:
        push_noctalia_mode_and_osd(nxt_mode, nxt_mode, title, desc, icon)
    else:
        push_noctalia_mode(nxt_mode)

    res = run_cmd(["tlpctl", "set", tlp_target], timeout=10.0)
    if res.returncode != 0:
        sys.exit(f"Error switching mode via tlpctl: {res.stderr.strip() or res.stdout.strip()}")

    # If user was on `performance` + custom TDP and explicitly chose `mode performance`,
    # TLP saw no change so reset custom TDP back to stock EC performance.
    if cur_tlp == tlp_target and ec_cur == "custom":
        subprocess.run([str(resolve_entrypoint()), "tdp", "stock", "--no-notify"], check=False)

    print(f"[OK] Mode -> {nxt_mode} (TLP: {tlp_target}; {desc})")
    # Only refresh immediately if TLP didn't start an async transition; otherwise `loq-power watch`
    # pushes refresh after `sync_for_mode` finishes so the bar never flickers back to the old mode.
    if cur_tlp == tlp_target:
        push_noctalia_refresh()


def cmd_tdp_apply(
    preset_name: str,
    notify: bool = True,
    from_fnq: bool = False,
    sleep_s70: bool = False,
) -> None:
    presets = get_all_tdp_presets()
    if preset_name not in presets:
        sys.exit(f"Error: unknown TDP preset '{preset_name}'. Available: {', '.join(presets.keys())}")
    cfg = presets[preset_name]
    base_mode = str(cfg["base_mode"])
    tlp_target = MODE_TO_TLP[base_mode]
    on_ac = is_on_ac()

    wmi_vals = dict(cfg["wmi"])
    # Ensure thermal limits & PL1 tau window are always written explicitly so manual edits don't stick
    for tkey in ("tau", "cpu_temp", "gpu_temp"):
        if tkey not in wmi_vals:
            attr_name, _ = ATTR_MAP[tkey]
            info = get_wmi_attr_info(attr_name)
            if info["exists"] and str(info["def"]).isdigit():
                wmi_vals[tkey] = int(str(info["def"]))

    if not on_ac:
        print(
            "[WARN] Running on battery: WMI AC TDP presets are designed for AC power (nvidia-powerd stays OFF).",
            file=sys.stderr,
        )

    print(f"Applying custom TDP mode '{preset_name}': {cfg['desc']}")
    with sync_lock():
        if not from_fnq:
            set_last_tdp_preset(preset_name)
        if notify:
            osd_label = f"Custom · {preset_name}" if on_ac else f"Custom · {preset_name} (BAT)"
            push_noctalia_mode_and_osd(
                preset_name, preset_name, osd_label, cfg["desc"], "power-profile-performance-symbolic"
            )
        else:
            push_noctalia_mode(preset_name)

        need_tlp_switch = read_tlp_profile() != tlp_target
        if need_tlp_switch:
            mark_watch_suppress(6.0, expected_ec=None, tlp_profile=tlp_target)
            mark_ec_echo("custom", 6.0, replace=False)
        else:
            mark_ec_echo("custom", 3.0)

        # Update state and switch EC -> custom immediately (TLP has PLATFORM_PROFILE_ON_*=""
        # so the LED goes straight to purple without a red performance flash).
        update_state(mode=base_mode, tdp=preset_name, tdp_desc=cfg["desc"], rapl_override=None)
        set_ec_profile("custom")
        set_wmi_values(wmi_vals)

        set_tlp_profile(tlp_target, wait_settle=True)

        # Ensure clean base CPU/hardware state without touching EC back away from custom
        set_cores_mode("all")
        restore_rapl_if_clamped(base_mode)
        apply_xhci_ltr("auto")
        apply_r8169_aspm()
        if sleep_s70 or is_udisks2_active():
            sleep_unmounted_s70_ps4()

        # Safety net: if an older TLP config without PLATFORM_PROFILE_ON_*="" is still installed
        pdir = find_platform_profile_dir()
        if pdir and read_text(pdir / "profile") != "custom":
            set_ec_profile("custom")
            set_wmi_values(wmi_vals)

        set_nvidia_powerd(bool(cfg.get("powerd", False)))
        if need_tlp_switch:
            mark_watch_suppress(1.5, expected_ec=None, tlp_profile=tlp_target)
        mark_ec_echo("custom", 1.5, replace=True)
    push_noctalia_refresh()


def cmd_tdp_set(
    vals: dict[str, int],
    powerd: bool | None = None,
    notify: bool = True,
) -> None:
    """Apply live manual Lenovo WMI limits (real-time tuning)."""
    validate_wmi_values(vals)
    cur_mode = read_current_mode()
    lifting_from_low = cur_mode == "low"
    target_mode = "performance" if lifting_from_low else cur_mode
    tlp_target = MODE_TO_TLP[target_mode]

    with sync_lock():
        if lifting_from_low:
            mark_watch_suppress(6.0, expected_ec=None, tlp_profile=tlp_target)
            mark_ec_echo("custom", 6.0, replace=False)
        else:
            mark_ec_echo("custom", 2.0, replace=True)

        update_state(mode=target_mode, tdp="custom", tdp_desc="manual WMI limits", rapl_override=None)
        set_ec_profile("custom")
        set_wmi_values(vals)

        if lifting_from_low:
            set_tlp_profile(tlp_target, wait_settle=True)
            set_cores_mode("all")
            restore_rapl_if_clamped(target_mode)
            apply_xhci_ltr("auto")
            apply_r8169_aspm()
            pdir = find_platform_profile_dir()
            if pdir and read_text(pdir / "profile") != "custom":
                set_ec_profile("custom")
                set_wmi_values(vals)
            mark_watch_suppress(1.5, expected_ec=None, tlp_profile=tlp_target)

        if powerd is not None:
            set_nvidia_powerd(powerd)
        elif vals.get("gpu", 0) > 45 or "ppab" in vals:
            set_nvidia_powerd(True)

        mark_ec_echo("custom", 1.5, replace=True)

    if notify:
        push_noctalia_mode_and_osd("custom", "custom", "Custom TDP", "Manual WMI limits")
    else:
        push_noctalia_mode("custom")
    push_noctalia_refresh()


def cmd_tdp_save(
    raw_name: str,
    overrides: dict[str, int],
    from_current: bool = False,
    powerd: bool | None = None,
    desc: str | None = None,
    apply_now: bool = False,
    notify: bool = True,
) -> None:
    """Create or update a custom TDP/TGP/thermal preset in /var/lib/loq-power/config.json."""
    name = validate_preset_name(raw_name)
    all_presets = get_all_tdp_presets()
    existing = all_presets.get(name)

    if from_current or existing is None:
        wmi = read_current_wmi_values()
        if existing and not from_current:
            merged = dict(existing["wmi"])
            merged.update(wmi)
            wmi = merged
    else:
        wmi = dict(existing["wmi"])
    wmi.update(overrides)

    if not wmi:
        sys.exit("Error: no WMI limits provided or readable from sysfs.")
    if "pl1" in wmi and "pl2" in wmi and wmi["pl2"] < wmi["pl1"]:
        wmi["pl2"] = wmi["pl1"]
    validate_wmi_values(wmi)

    if powerd is not None:
        final_powerd = powerd
    elif from_current or existing is None:
        svc_active = get_service_state(NVIDIA_POWERD_SERVICE) == "active"
        final_powerd = svc_active if svc_active else (wmi.get("gpu", 0) > 45)
    else:
        final_powerd = bool(existing.get("powerd", False))

    final_desc = desc.strip() if desc and desc.strip() else format_preset_desc(wmi, final_powerd)

    with sync_lock():
        cfg = load_config()
        custom_map = cfg.get("custom_presets")
        if not isinstance(custom_map, dict):
            custom_map = {}
        custom_map[name] = {
            "base_mode": "performance",
            "wmi": wmi,
            "powerd": final_powerd,
            "desc": final_desc,
        }
        cfg["custom_presets"] = custom_map
        save_config(cfg)

    action = "Updated" if existing else "Saved"
    print(f"[OK] {action} preset '{name}': {final_desc}")

    if apply_now:
        cmd_tdp_apply(name, notify=notify)
    else:
        push_noctalia_refresh()


def cmd_tdp_delete(raw_name: str) -> None:
    """Delete a user preset or restore an overridden built-in preset to defaults."""
    name = raw_name.strip().lower()
    with sync_lock():
        cfg = load_config()
        custom_map = cfg.get("custom_presets")
        if not isinstance(custom_map, dict) or name not in custom_map:
            if name in TDP_PRESETS:
                sys.exit(f"Error: built-in preset '{name}' is already using stock defaults.")
            sys.exit(f"Error: custom preset '{name}' not found.")

        del custom_map[name]
        if custom_map:
            cfg["custom_presets"] = custom_map
        else:
            cfg.pop("custom_presets", None)

        is_builtin = name in TDP_PRESETS
        if not is_builtin:
            if cfg.get("fnq_custom_tdp") == name:
                cfg["fnq_custom_tdp"] = DEFAULT_FNQ_TDP
            if load_state().get("tdp") == name:
                update_state(tdp="custom", tdp_desc="manual WMI limits")
        save_config(cfg)

    if is_builtin:
        print(f"[OK] Restored built-in preset '{name}' to defaults")
    else:
        print(f"[OK] Deleted custom preset '{name}'")
    push_noctalia_refresh()


def cmd_tdp_stock(notify: bool = True) -> None:
    cur_mode = read_current_mode()
    ec_target = MODE_TO_EC[cur_mode]
    print(f"Resetting custom TDP -> stock '{cur_mode}' (EC: {ec_target})")
    if notify:
        title, desc, icon = MODE_META[cur_mode]
        push_noctalia_mode_and_osd(cur_mode, cur_mode, f"{title} (stock)", desc, icon)
    else:
        push_noctalia_mode(cur_mode)
    with sync_lock():
        clear_watch_suppress()
        # Clear tdp/fan_target BEFORE switching EC away from custom so `watch` treats the EC change as a self-echo
        update_state(mode=cur_mode, tdp=None, tdp_desc=None, fan_target=None)
        mark_ec_echo(ec_target, 2.0, replace=True)
        set_ec_profile(ec_target)
        sync_for_mode(cur_mode, quiet=False, clear_tdp=True, sleep_s70=False)
