#!/usr/bin/env bash
# Stage 2: Kernel & Intel i915 power optimizations for Lenovo LOQ 15IRX10 (Limine)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIMINE_DEF="/etc/default/limine"

if [[ $EUID -ne 0 ]]; then
    exec sudo "$0" "$@"
fi

echo "==> [1/4] Installing /etc/modprobe.d/i915-power.conf..."
install -Dm644 "$SCRIPT_DIR/i915-power.conf" /etc/modprobe.d/i915-power.conf

echo "==> [2/4] Installing /etc/modprobe.d/loq-blacklist.conf..."
install -Dm644 "$SCRIPT_DIR/loq-blacklist.conf" /etc/modprobe.d/loq-blacklist.conf

echo "==> [3/4] Adding intel_idle.no_acpi=1 to $LIMINE_DEF..."
if [[ ! -f "${LIMINE_DEF}.bak-stage2" ]]; then
    cp -a "$LIMINE_DEF" "${LIMINE_DEF}.bak-stage2"
    echo "    Backup saved to ${LIMINE_DEF}.bak-stage2"
fi

if grep -q 'intel_idle\.no_acpi=1' "$LIMINE_DEF"; then
    echo "    intel_idle.no_acpi=1 is already present in $LIMINE_DEF"
else
    printf '\n# Stage 2: Use native Intel C-state table (adds C8 & lower C10 residency vs Lenovo ACPI _CST)\nKERNEL_CMDLINE[default]+=" intel_idle.no_acpi=1"\n' >> "$LIMINE_DEF"
    echo "    Appended intel_idle.no_acpi=1"
fi

echo ""
echo "--- Current $LIMINE_DEF ---"
cat "$LIMINE_DEF"
echo "---------------------------"

echo "==> [4/4] Rebuilding initramfs and updating Limine entries..."
if command -v limine-mkinitcpio &>/dev/null; then
    limine-mkinitcpio
else
    mkinitcpio -P
fi

echo ""
echo "Done! Reboot to activate Stage 2, then run:"
echo "  sudo bash ~/.local/share/loq-power-setup/verify-stage2.sh"
echo ""
echo "Rollback hint:"
echo "  - If eDP flickers: boot with 'i915.edp_vswing=0' in Limine (press 'e'), then remove edp_vswing=1 from /etc/modprobe.d/i915-power.conf"
echo "  - Full rollback: cp /etc/default/limine.bak-stage2 /etc/default/limine && rm -f /etc/modprobe.d/i915-power.conf /etc/modprobe.d/loq-blacklist.conf && limine-mkinitcpio"
