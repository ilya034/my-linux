#!/usr/bin/env bash
# Unified idempotent installer for Lenovo LOQ 15IRX10 (CachyOS + Hyprland + Noctalia)
# Single source of truth: installs directly from loq-power/, system/, and user/.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIMINE_DEF="/etc/default/limine"

DO_POWER=0
DO_KERNEL=0
DO_SWAP=0
DO_SYSTEM=0
DO_USER=0
NEED_INITRAMFS=0

usage() {
    cat <<'EOF'
Usage: ./install.sh [--all | --power | --kernel | --swap | --system | --user]

Components (may be combined; defaults to --power if none given):
  --all      Install everything (power + kernel + swap + system + user)
  --power    Install loq-power CLI/daemon, TLP config, nvidia-powerd drop-in,
             udev/sleep/NM hooks, and passwordless sudoers
  --kernel   Install modprobe.d (i915, nvidia, lenovo-wmi-fans, blacklist xe),
             GPU udev symlinks, and Limine cpuidle param (rebuilds initramfs)
  --swap     Install sysctl swap tuning, zram mask, runtime zswap shrinker=N,
             and Limine zswap/resume_offset check (rebuilds initramfs)
  --system   Install scx_loader, logind lid policy, sleep hibernate delay,
             and intel-undervolt.conf (disabled by default)
  --user     Install user scripts, systemd user unit, hypridle, uwsm env,
             Noctalia config & plugins (rootless if run alone)
  -h, --help Show this help
EOF
}

if [[ $# -eq 0 ]]; then
    DO_POWER=1
fi

while [[ $# -gt 0 ]]; do
    case "$1" in
        --all)
            DO_POWER=1; DO_KERNEL=1; DO_SWAP=1; DO_SYSTEM=1; DO_USER=1 ;;
        --power)  DO_POWER=1 ;;
        --kernel) DO_KERNEL=1 ;;
        --swap)   DO_SWAP=1 ;;
        --system) DO_SYSTEM=1 ;;
        --user)   DO_USER=1 ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
    shift
done

NEED_ROOT=$(( DO_POWER || DO_KERNEL || DO_SWAP || DO_SYSTEM ))
if [[ $NEED_ROOT -eq 1 && $EUID -ne 0 ]]; then
    REEXEC_ARGS=()
    (( DO_POWER ))  && REEXEC_ARGS+=(--power)
    (( DO_KERNEL )) && REEXEC_ARGS+=(--kernel)
    (( DO_SWAP ))   && REEXEC_ARGS+=(--swap)
    (( DO_SYSTEM )) && REEXEC_ARGS+=(--system)
    (( DO_USER ))   && REEXEC_ARGS+=(--user)
    exec sudo "$0" "${REEXEC_ARGS[@]}"
fi

USER_NAME="${SUDO_USER:-${USER:-ilay034}}"
USER_HOME="$(getent passwd "$USER_NAME" | cut -d: -f6)"
if [[ -z "$USER_HOME" || ! -d "$USER_HOME" ]]; then
    echo "[ERROR] Cannot resolve home directory for user '$USER_NAME'" >&2
    exit 1
fi

backup_limine_once() {
    if [[ -f "$LIMINE_DEF" && ! -f "${LIMINE_DEF}.bak-loq" ]]; then
        cp -a "$LIMINE_DEF" "${LIMINE_DEF}.bak-loq"
        echo "    Backup saved to ${LIMINE_DEF}.bak-loq"
    fi
}

install_power() {
    echo "==> [power] Installing TLP config, nvidia-powerd drop-in, loq-power & hooks..."
    install -Dm644 "$REPO_DIR/system/etc/tlp.d/10-loq-15irx10.conf" \
        /etc/tlp.d/10-loq-15irx10.conf
    install -Dm644 "$REPO_DIR/system/etc/systemd/system/nvidia-powerd.service.d/10-no-cpufreq-write.conf" \
        /etc/systemd/system/nvidia-powerd.service.d/10-no-cpufreq-write.conf
    install -Dm755 "$REPO_DIR/loq-power/loq-power" /usr/local/bin/loq-power
    rm -rf /usr/local/lib/loq-power/loq_power
    install -dm755 /usr/local/lib/loq-power/loq_power
    local py
    for py in "$REPO_DIR"/loq-power/loq_power/*.py; do
        install -Dm644 "$py" "/usr/local/lib/loq-power/loq_power/$(basename "$py")"
    done

    install -Dm644 "$REPO_DIR/system/etc/systemd/system/loq-power.service" \
        /etc/systemd/system/loq-power.service
    install -Dm644 "$REPO_DIR/system/etc/udev/rules.d/99-loq-power.rules" \
        /etc/udev/rules.d/99-loq-power.rules
    install -Dm644 "$REPO_DIR/system/etc/tmpfiles.d/99-loq-ahci-pm.conf" \
        /etc/tmpfiles.d/99-loq-ahci-pm.conf
    systemd-tmpfiles --create /etc/tmpfiles.d/99-loq-ahci-pm.conf
    install -Dm755 "$REPO_DIR/system/usr/lib/systemd/system-sleep/z99-loq-power" \
        /usr/lib/systemd/system-sleep/z99-loq-power
    install -Dm755 "$REPO_DIR/system/etc/NetworkManager/dispatcher.d/99-loq-power" \
        /etc/NetworkManager/dispatcher.d/99-loq-power

    local sudoers_tmp
    sudoers_tmp="$(mktemp)"
    cat <<EOF > "$sudoers_tmp"
# Allow $USER_NAME passwordless 1-click TDP, fan, battery, CPU & powerd switching via loq-power (Noctalia / CLI)
$USER_NAME ALL=(root) NOPASSWD: /usr/local/bin/loq-power tdp *, /usr/local/bin/loq-power fan *, /usr/local/bin/loq-power battery *, /usr/local/bin/loq-power cpu *, /usr/local/bin/loq-power gpu powerd *, /usr/local/bin/loq-power ec *
EOF
    chmod 440 "$sudoers_tmp"
    if visudo -cf "$sudoers_tmp" >/dev/null; then
        install -Dm440 "$sudoers_tmp" /etc/sudoers.d/loq-power
    else
        rm -f "$sudoers_tmp"
        echo "[ERROR] Invalid sudoers syntax generated!" >&2
        exit 1
    fi
    rm -f "$sudoers_tmp"

    udevadm control --reload-rules
    systemctl daemon-reload
    # Run `tlp start` BEFORE restarting loq-power so loq-power syncs the final TLP profile
    # (tlp start does not emit tlp-pd D-Bus signals and resets r8169 L1.1/L1.2 ASPM).
    tlp start
    systemctl enable loq-power.service
    systemctl restart loq-power.service
}

install_kernel() {
    echo "==> [kernel] Installing modprobe.d configs, GPU udev symlinks & Limine cpuidle..."
    install -Dm644 "$REPO_DIR/system/etc/modprobe.d/i915-power.conf" \
        /etc/modprobe.d/i915-power.conf
    install -Dm644 "$REPO_DIR/system/etc/modprobe.d/nvidia-power.conf" \
        /etc/modprobe.d/nvidia-power.conf
    install -Dm644 "$REPO_DIR/system/etc/modprobe.d/loq-blacklist.conf" \
        /etc/modprobe.d/loq-blacklist.conf
    install -Dm644 "$REPO_DIR/system/etc/modprobe.d/lenovo-wmi-fans.conf" \
        /etc/modprobe.d/lenovo-wmi-fans.conf
    install -Dm644 "$REPO_DIR/system/etc/udev/rules.d/99-gpu-symlinks.rules" \
        /etc/udev/rules.d/99-gpu-symlinks.rules
    udevadm control --reload-rules

    if [[ -f "$LIMINE_DEF" ]]; then
        backup_limine_once
        if grep -qE 'intel_idle\.(no_acpi=1|max_cstate=0)' "$LIMINE_DEF"; then
            echo "    cpuidle acpi_idle param already present in $LIMINE_DEF"
        else
            printf '\n# Fall back from intel_idle to acpi_idle on Raptor Lake-HX (lower residency -> unlocks PC6/PC8)\nKERNEL_CMDLINE[default]+=" intel_idle.no_acpi=1"\n' >> "$LIMINE_DEF"
            echo "    Appended intel_idle.no_acpi=1 to $LIMINE_DEF"
        fi
    else
        echo "    [WARN] $LIMINE_DEF not found; skipping kernel cmdline update"
    fi
    NEED_INITRAMFS=1
}

install_swap() {
    echo "==> [swap] Installing sysctl swap tuning, zram mask & zswap shrinker config..."
    install -Dm644 "$REPO_DIR/system/etc/sysctl.d/99-loq-swap.conf" \
        /etc/sysctl.d/99-loq-swap.conf
    sysctl -p /etc/sysctl.d/99-loq-swap.conf

    install -Dm644 "$REPO_DIR/system/etc/systemd/zram-generator.conf" \
        /etc/systemd/zram-generator.conf

    if [[ -w /sys/module/zswap/parameters/shrinker_enabled ]]; then
        echo N > /sys/module/zswap/parameters/shrinker_enabled
        echo "    shrinker_enabled=$(cat /sys/module/zswap/parameters/shrinker_enabled)"
    fi

    if [[ -f "$LIMINE_DEF" ]]; then
        backup_limine_once
        if grep -q 'zswap\.shrinker_enabled=1' "$LIMINE_DEF"; then
            sed -i 's/zswap\.shrinker_enabled=1/zswap.shrinker_enabled=0/g' "$LIMINE_DEF"
            echo "    Changed zswap.shrinker_enabled=1 -> zswap.shrinker_enabled=0"
        elif grep -q 'zswap\.shrinker_enabled=0' "$LIMINE_DEF"; then
            echo "    zswap.shrinker_enabled=0 is already set"
        else
            printf '\n# Swap tuning: keep cold swap pages in zswap RAM pool instead of flushing to SSD\nKERNEL_CMDLINE[default]+=" zswap.shrinker_enabled=0"\n' >> "$LIMINE_DEF"
            echo "    Appended zswap.shrinker_enabled=0"
        fi

        if [[ -f /swap/swapfile ]] && command -v btrfs &>/dev/null; then
            local actual_offset config_offset
            actual_offset="$(btrfs inspect-internal map-swapfile -r /swap/swapfile)"
            config_offset="$(grep -oE 'resume_offset=[0-9]+' "$LIMINE_DEF" | head -n1 | cut -d= -f2 || true)"
            echo "    /swap/swapfile offset: $actual_offset (limine: ${config_offset:-<unset>})"
            if [[ -n "$config_offset" && "$actual_offset" != "$config_offset" ]]; then
                echo "    WARNING: resume_offset mismatch! Updating $LIMINE_DEF..."
                sed -i "s/resume_offset=${config_offset}/resume_offset=${actual_offset}/g" "$LIMINE_DEF"
            fi
        fi
        NEED_INITRAMFS=1
    fi
}

install_system() {
    echo "==> [system] Installing scx_loader, logind/sleep drop-ins & intel-undervolt.conf..."
    install -Dm644 "$REPO_DIR/system/etc/scx_loader.toml" /etc/scx_loader.toml
    install -Dm644 "$REPO_DIR/system/etc/systemd/logind.conf.d/10-lid-power.conf" \
        /etc/systemd/logind.conf.d/10-lid-power.conf
    install -Dm644 "$REPO_DIR/system/etc/systemd/sleep.conf.d/10-hibernate-delay.conf" \
        /etc/systemd/sleep.conf.d/10-hibernate-delay.conf
    if [[ -f /etc/tmpfiles.d/99-loq-hibernate.conf ]]; then
        rm -f /etc/tmpfiles.d/99-loq-hibernate.conf
        if [[ -w /sys/power/image_size ]]; then
            awk '/MemTotal/ {printf "%.0f\n", $2 * 1024 * 0.4}' /proc/meminfo > /sys/power/image_size
        fi
    fi
    install -Dm644 "$REPO_DIR/system/etc/intel-undervolt.conf" /etc/intel-undervolt.conf
    systemctl daemon-reload
}

install_user_file() {
    local mode="$1" src="$2" dst="$3"
    install -Dm"$mode" "$src" "$dst"
    if [[ $EUID -eq 0 ]]; then
        chown "$USER_NAME:$USER_NAME" "$dst"
    fi
}

install_user() {
    echo "==> [user] Installing scripts, systemd user unit, Hyprland/UWSM/Noctalia configs for $USER_NAME..."
    install_user_file 755 "$REPO_DIR/user/local/bin/hypr-power-mode" "$USER_HOME/.local/bin/hypr-power-mode"
    install_user_file 755 "$REPO_DIR/user/local/bin/prime-run" "$USER_HOME/.local/bin/prime-run"
    install_user_file 644 "$REPO_DIR/user/config/systemd/user/hypr-power-mode.service" \
        "$USER_HOME/.config/systemd/user/hypr-power-mode.service"
    install_user_file 644 "$REPO_DIR/user/config/hypr/hypridle.conf" \
        "$USER_HOME/.config/hypr/hypridle.conf"
    install_user_file 644 "$REPO_DIR/user/config/uwsm/env" "$USER_HOME/.config/uwsm/env"
    install_user_file 644 "$REPO_DIR/user/config/uwsm/env-hyprland" "$USER_HOME/.config/uwsm/env-hyprland"
    install_user_file 644 "$REPO_DIR/user/config/noctalia/config.toml" \
        "$USER_HOME/.config/noctalia/config.toml"
    install_user_file 644 "$REPO_DIR/user/config/wireplumber/wireplumber.conf.d/51-bluez-no-suspend.conf" \
        "$USER_HOME/.config/wireplumber/wireplumber.conf.d/51-bluez-no-suspend.conf"

    local f rel
    while IFS= read -r -d '' f; do
        rel="${f#"$REPO_DIR/user/local/share/noctalia-plugins/"}"
        install_user_file 644 "$f" "$USER_HOME/.local/share/noctalia-plugins/$rel"
    done < <(find "$REPO_DIR/user/local/share/noctalia-plugins" -type f \( -name '*.luau' -o -name '*.toml' \) -print0)

    if [[ $EUID -eq 0 ]]; then
        chown -R "$USER_NAME:$USER_NAME" "$USER_HOME/.local/share/noctalia-plugins"
    fi
    echo "    Note: restart user services/Noctalia if running:"
    echo "      systemctl --user daemon-reload && systemctl --user restart hypr-power-mode.service"
    echo "      noctalia msg config-reload"
}

(( DO_POWER ))  && install_power
(( DO_KERNEL )) && install_kernel
(( DO_SWAP ))   && install_swap
(( DO_SYSTEM )) && install_system
(( DO_USER ))   && install_user

if (( NEED_INITRAMFS )); then
    echo "==> Rebuilding initramfs and updating Limine entries..."
    if command -v limine-mkinitcpio &>/dev/null; then
        limine-mkinitcpio
    else
        mkinitcpio -P
    fi
fi

if (( DO_POWER )); then
    echo "==> Verification:"
    sleep 1
    /usr/local/bin/loq-power status || true
fi

echo "Done!"
