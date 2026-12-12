#!/usr/bin/env bash
# Swap & zswap tuning for Lenovo LOQ 15IRX10 (32 GiB RAM + zswap + Btrfs /swap/swapfile)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIMINE_DEF="/etc/default/limine"

if [[ $EUID -ne 0 ]]; then
    exec sudo "$0" "$@"
fi

echo "==> [1/5] Installing /etc/sysctl.d/99-loq-swap.conf..."
install -Dm644 "$SCRIPT_DIR/99-loq-swap.conf" /etc/sysctl.d/99-loq-swap.conf
sysctl -p /etc/sysctl.d/99-loq-swap.conf

echo "==> [2/5] Disabling zswap shrinker at runtime..."
if [[ -w /sys/module/zswap/parameters/shrinker_enabled ]]; then
    echo N > /sys/module/zswap/parameters/shrinker_enabled
fi
echo "    shrinker_enabled=$(cat /sys/module/zswap/parameters/shrinker_enabled)"

echo "==> [3/5] Updating $LIMINE_DEF (zswap.shrinker_enabled=0)..."
if [[ ! -f "${LIMINE_DEF}.bak-swap" ]]; then
    cp -a "$LIMINE_DEF" "${LIMINE_DEF}.bak-swap"
    echo "    Backup saved to ${LIMINE_DEF}.bak-swap"
fi

if grep -q 'zswap\.shrinker_enabled=1' "$LIMINE_DEF"; then
    sed -i 's/zswap\.shrinker_enabled=1/zswap.shrinker_enabled=0/g' "$LIMINE_DEF"
    echo "    Changed zswap.shrinker_enabled=1 -> zswap.shrinker_enabled=0"
elif grep -q 'zswap\.shrinker_enabled=0' "$LIMINE_DEF"; then
    echo "    zswap.shrinker_enabled=0 is already set"
else
    printf '\n# Swap tuning: keep cold swap pages in zswap RAM pool instead of flushing to SSD\nKERNEL_CMDLINE[default]+=" zswap.shrinker_enabled=0"\n' >> "$LIMINE_DEF"
    echo "    Appended zswap.shrinker_enabled=0"
fi

echo "==> [4/5] Verifying Btrfs swapfile resume_offset..."
if [[ -f /swap/swapfile ]]; then
    ACTUAL_OFFSET="$(btrfs inspect-internal map-swapfile -r /swap/swapfile)"
    CONFIG_OFFSET="$(grep -oE 'resume_offset=[0-9]+' "$LIMINE_DEF" | head -n1 | cut -d= -f2 || true)"
    echo "    actual=/swap/swapfile offset: $ACTUAL_OFFSET"
    echo "    limine resume_offset:         ${CONFIG_OFFSET:-<unset>}"
    if [[ -n "$CONFIG_OFFSET" && "$ACTUAL_OFFSET" != "$CONFIG_OFFSET" ]]; then
        echo "    WARNING: resume_offset mismatch! Updating $LIMINE_DEF..."
        sed -i "s/resume_offset=${CONFIG_OFFSET}/resume_offset=${ACTUAL_OFFSET}/g" "$LIMINE_DEF"
    fi
else
    echo "    WARNING: /swap/swapfile not found"
fi

echo ""
echo "--- Current $LIMINE_DEF ---"
cat "$LIMINE_DEF"
echo "---------------------------"

echo "==> [5/5] Updating Limine boot entries..."
limine-mkinitcpio

echo ""
echo "Done! Live sysctl & zswap shrinker are already active; Limine entries updated for next boot."
