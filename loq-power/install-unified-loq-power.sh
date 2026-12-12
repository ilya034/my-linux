#!/usr/bin/env bash
# Installs the unified layered Lenovo LOQ 15IRX10 power stack:
#   - /etc/tlp.d/10-loq-15irx10.conf (TLP_AUTO_SWITCH=1, AC=BAL, BAT=SAV)
#   - /etc/systemd/system/nvidia-powerd.service.d/10-no-cpufreq-write.conf
#   - /usr/local/bin/loq-power (+ loq-tdp compat symlink)
#   - /etc/systemd/system/loq-power.service (D-Bus + Fn+Q EC + UDisks2 S70 watch)
#   - /etc/udev/rules.d/99-loq-power.rules (ACAD + USB-C PD + r8169 ASPM)
#   - /usr/lib/systemd/system-sleep/z99-loq-power
#   - /etc/NetworkManager/dispatcher.d/99-loq-power
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
USER_NAME="${SUDO_USER:-ilay034}"
USER_HOME=$(getent passwd "$USER_NAME" | cut -d: -f6)

if [[ $EUID -ne 0 ]]; then
    exec sudo "$0" "$@"
fi

echo "==> [1/6] Installing TLP config (AC=BAL, BAT=SAV) & nvidia-powerd drop-in..."
install -Dm644 "$SCRIPT_DIR/10-loq-15irx10.conf" /etc/tlp.d/10-loq-15irx10.conf
if [[ -f "$SCRIPT_DIR/nvidia-powerd-no-cpufreq.conf" ]]; then
    install -Dm644 "$SCRIPT_DIR/nvidia-powerd-no-cpufreq.conf" \
        /etc/systemd/system/nvidia-powerd.service.d/10-no-cpufreq-write.conf
fi

echo "==> [2/6] Installing unified /usr/local/bin/loq-power (+ loq-tdp symlink & passwordless sudoers)..."
install -Dm755 "$SCRIPT_DIR/loq-power" /usr/local/bin/loq-power
ln -sf /usr/local/bin/loq-power /usr/local/bin/loq-tdp
if [[ -n "$USER_HOME" && -d "$USER_HOME/.local/bin" ]]; then
    ln -sf /usr/local/bin/loq-power "$USER_HOME/.local/bin/loq-tdp"
    chown -h "$USER_NAME:$USER_NAME" "$USER_HOME/.local/bin/loq-tdp"
fi

SUDOERS_TMP="$(mktemp)"
cat <<EOF > "$SUDOERS_TMP"
# Allow $USER_NAME passwordless 1-click TDP, battery, CPU & powerd switching via loq-power (Noctalia / CLI)
$USER_NAME ALL=(root) NOPASSWD: /usr/local/bin/loq-power tdp *, /usr/local/bin/loq-power battery *, /usr/local/bin/loq-power cpu *, /usr/local/bin/loq-power gpu powerd *, /usr/local/bin/loq-power ec *
EOF
chmod 440 "$SUDOERS_TMP"
if visudo -cf "$SUDOERS_TMP" >/dev/null; then
    install -Dm440 "$SUDOERS_TMP" /etc/sudoers.d/loq-power
else
    rm -f "$SUDOERS_TMP"
    echo "[ERROR] Invalid sudoers syntax generated!" >&2
    exit 1
fi
rm -f "$SUDOERS_TMP"

echo "==> [3/6] Removing any old split units, udev rules, NM hook & sbin scripts..."
for svc in loq-xhci-ltr.service loq-r8169-aspm.service loq-ac-power-sync.service; do
    systemctl disable "$svc" 2>/dev/null || true
    rm -f "/etc/systemd/system/$svc"
done
rm -f /etc/udev/rules.d/99-loq-xhci-ltr.rules \
      /etc/udev/rules.d/99-r8169-aspm.rules \
      /etc/udev/rules.d/99-loq-ac-power-sync.rules \
      /etc/NetworkManager/dispatcher.d/99-loq-r8169-aspm \
      /usr/local/sbin/loq-xhci-ltr \
      /usr/local/sbin/loq-r8169-aspm \
      /usr/local/sbin/loq-ac-power-sync

echo "==> [4/6] Installing unified daemon unit, udev rule (ACAD + USB-C PD), sleep hook & NM dispatcher..."
cat <<'EOF' > /etc/systemd/system/loq-power.service
[Unit]
Description=Unified Lenovo LOQ 15IRX10 power daemon (TLP/Noctalia D-Bus + Fn+Q EC + S70 UDisks2)
After=multi-user.target tlp.service tlp-pd.service sys-kernel-debug.mount network.target
Wants=tlp-pd.service

[Service]
Type=simple
ExecStart=/usr/local/bin/loq-power watch
Restart=on-failure
RestartSec=2

[Install]
WantedBy=graphical.target
EOF
chmod 644 /etc/systemd/system/loq-power.service

cat <<'EOF' > /etc/udev/rules.d/99-loq-power.rules
# Unified Lenovo LOQ 15IRX10 power rules:
# 1. On AC / USB-C PD <-> Battery switch, run loq-power hw sync 1s after TLP finishes
ACTION=="change", SUBSYSTEM=="power_supply", ATTR{type}!="Battery", RUN+="/usr/bin/systemd-run --no-block --quiet --timer-property=AccuracySec=100ms --on-active=1s /usr/local/bin/loq-power hw sync auto -q"
# 2. Enforce ASPM L1/L1.2 when Realtek RTL8168H (r8169) appears
ACTION=="add|change", SUBSYSTEM=="pci", ATTR{vendor}=="0x10ec", ATTR{device}=="0x8168", TEST=="link/l1_aspm", RUN+="/usr/local/bin/loq-power hw r8169 -q"
EOF
chmod 644 /etc/udev/rules.d/99-loq-power.rules

cat <<'EOF' > /usr/lib/systemd/system-sleep/z99-loq-power
#!/bin/sh
# Re-apply unified loq-power hardware sync 2s after suspend/hibernate resume (after tlp resume & r8169 PHY init).
case "$1" in
    post)
        systemd-run --no-block --quiet \
            --timer-property=AccuracySec=100ms \
            --on-active=2s \
            /usr/local/bin/loq-power hw sync auto -q
        ;;
esac
EOF
chmod 755 /usr/lib/systemd/system-sleep/z99-loq-power

cat <<'EOF' > /etc/NetworkManager/dispatcher.d/99-loq-power
#!/bin/sh
# Re-apply r8169 ASPM L1/L1.2 when Realtek Ethernet link changes state
IFACE="$1"
ACTION="$2"
case "$ACTION" in
    up|down|connectivity-change)
        if [ -e "/sys/class/net/$IFACE/device/vendor" ] && \
           [ "$(cat "/sys/class/net/$IFACE/device/vendor" 2>/dev/null)" = "0x10ec" ] && \
           [ "$(cat "/sys/class/net/$IFACE/device/device" 2>/dev/null)" = "0x8168" ]; then
            /usr/local/bin/loq-power hw r8169 -q
        fi
        ;;
esac
EOF
chmod 755 /etc/NetworkManager/dispatcher.d/99-loq-power

echo "==> [5/6] Reloading udev, systemd, TLP and restarting loq-power.service..."
udevadm control --reload-rules
systemctl daemon-reload
systemctl enable --now loq-power.service
systemctl restart loq-power.service
tlp start

echo "==> [6/6] Running verification..."
sleep 1
/usr/local/bin/loq-power status
