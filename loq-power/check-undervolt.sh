#!/usr/bin/env bash
# Read-only check for Intel 13th Gen HX undervolt readiness (Secure Boot / Lockdown,
# MSR 0x194 OC Lock, MSR 0x150 OC Mailbox voltage offsets).
set -u

if [[ $EUID -ne 0 ]]; then
    exec sudo "$0" "$@"
fi

echo "=== 1. KERNEL LOCKDOWN (SECURE BOOT) ==="
cat /sys/kernel/security/lockdown 2>/dev/null || echo "N/A"

echo ""
echo "=== 2. MSR 0x194 (OC LOCK) & MSR 0x150 (OC MAILBOX READ) ==="
modprobe msr 2>/dev/null || true
python3 - <<'PY'
import struct, time

MSR_PATH = "/dev/cpu/0/msr"

def rdmsr(reg):
    with open(MSR_PATH, "rb") as f:
        f.seek(reg)
        return struct.unpack("<Q", f.read(8))[0]

def wrmsr(reg, val):
    with open(MSR_PATH, "wb") as f:
        f.seek(reg)
        f.write(struct.pack("<Q", val))

try:
    flex = rdmsr(0x194)
    oc_lock = (flex >> 20) & 1
    oc_bins = (flex >> 17) & 0x7
    print(f"MSR 0x194 = 0x{flex:016x}")
    print(f"  OC_LOCK (bit 20) : {oc_lock} ({'LOCKED by BIOS' if oc_lock else 'UNLOCKED'})")
    print(f"  OC_BINS (19:17)  : {oc_bins} ({'Unlocked HX' if oc_bins == 7 else 'Limited'})")
except Exception as e:
    print(f"MSR 0x194 read error: {e}")

# Read-only OC Mailbox query (cmd 0x10 = Read Voltage Offset, never modifies voltage)
planes = [(0, "Core"), (1, "GPU"), (2, "Cache/Ring"), (3, "Uncore/SA"), (4, "AnalogIO")]
print("\nCurrent Voltage Offsets (OC Mailbox 0x150 read):")
for plane, name in planes:
    cmd = (1 << 63) | (plane << 40) | (0x10 << 32)
    try:
        wrmsr(0x150, cmd)
        for _ in range(20):
            res = rdmsr(0x150)
            if not (res & (1 << 63)):
                break
            time.sleep(0.001)
        status = (res >> 32) & 0xFF
        raw = (res >> 21) & 0x7FF
        if raw >= 0x400:
            raw -= 0x800
        mv = raw / 1.024
        if status != 0:
            print(f"  Plane {plane} ({name:<10}): mailbox error status=0x{status:02x} (likely Undervolt Protection ON)")
        else:
            print(f"  Plane {plane} ({name:<10}): {mv:+7.2f} mV (status=OK)")
    except PermissionError:
        print(f"  Plane {plane} ({name:<10}): PermissionError (Kernel lockdown / Secure Boot blocks MSR writes)")
        break
    except Exception as e:
        print(f"  Plane {plane} ({name:<10}): error: {e}")
PY

echo ""
echo "Note: Even if OC_LOCK=0 and read returns 0.00 mV, Intel 13th Gen HX BIOS"
echo "often has 'Undervolt Protection' enabled by default (writes of negative offsets"
echo "are silently ignored until disabled in BIOS -> Configuration -> Legion Optimization)."
