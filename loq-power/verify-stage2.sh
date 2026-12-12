#!/usr/bin/env bash
# Verify Stage 2 after reboot (best run on battery, ~5s idle)
set -u

echo "=== 1. CMDLINE & CPUIDLE TABLE ==="
grep -o 'intel_idle\.[^ ]*' /proc/cmdline || echo "intel_idle param NOT in cmdline"
echo "Driver: $(cat /sys/devices/system/cpu/cpuidle/current_driver) | Governor: $(cat /sys/devices/system/cpu/cpuidle/current_governor)"
for s in /sys/devices/system/cpu/cpu0/cpuidle/state*; do
    printf "  %-7s %-10s lat=%-5s res=%-5s desc=%s\n" \
        "$(basename "$s")" "$(cat "$s/name")" "$(cat "$s/latency")" "$(cat "$s/residency")" "$(cat "$s/desc")"
done

echo ""
echo "=== 2. I915 GUC/HUC/SLPC/VSWING & XE BLACKLIST ==="
grep -H . /sys/module/i915/parameters/enable_guc /sys/module/i915/parameters/enable_fbc /sys/module/i915/parameters/enable_dc /sys/module/i915/parameters/edp_vswing 2>&1
dmesg | grep -iE "i915.*(GuC|HuC|SLPC|DMC|FBC)" | tail -n 10
lsmod | grep -q '^xe ' && echo "xe module: LOADED" || echo "xe module: not loaded (OK)"
echo "iGPU freq caps: min=$(cat /sys/class/drm/card1/gt_min_freq_mhz) max=$(cat /sys/class/drm/card1/gt_max_freq_mhz) boost=$(cat /sys/class/drm/card1/gt_boost_freq_mhz) MHz"

echo ""
echo "=== 3. R8169 ASPM & XHCI LTR ==="
/usr/local/sbin/loq-r8169-aspm status 2>&1 || true
/usr/local/sbin/loq-xhci-ltr status 2>&1 || true

echo ""
echo "=== 4. 5s IDLE SAMPLE (RAPL + PC2..PC10 + BAT1) ==="
modprobe msr 2>/dev/null || true
sleep 2
python3 - <<'PY'
import struct, time
from pathlib import Path

def rdmsr(reg, cpu=0):
    with open(f"/dev/cpu/{cpu}/msr", "rb") as f:
        f.seek(reg)
        return struct.unpack("<Q", f.read(8))[0]

def rint(p):
    try: return int(Path(p).read_text().strip())
    except Exception: return 0

regs = [("TSC", 0x10), ("PC2", 0x60D), ("PC3", 0x3F8), ("PC6", 0x3F9), ("PC7", 0x3FA), ("PC8", 0x630), ("PC9", 0x631), ("PC10", 0x632)]
t0 = {n: rdmsr(r) for n, r in regs}
p0 = rint("/sys/class/powercap/intel-rapl:0/energy_uj")
c0 = rint("/sys/class/powercap/intel-rapl:0:0/energy_uj")
u0 = rint("/sys/class/powercap/intel-rapl:0:1/energy_uj")
ts0 = time.monotonic()
time.sleep(5)
dt = time.monotonic() - ts0
t1 = {n: rdmsr(r) for n, r in regs}
p1 = rint("/sys/class/powercap/intel-rapl:0/energy_uj")
c1 = rint("/sys/class/powercap/intel-rapl:0:0/energy_uj")
u1 = rint("/sys/class/powercap/intel-rapl:0:1/energy_uj")
bat_w = rint("/sys/class/power_supply/BAT1/power_now") / 1e6
ac = Path("/sys/class/power_supply/ACAD/online").read_text().strip()
dtsc = t1["TSC"] - t0["TSC"]
print(f"ACAD={ac} | RAPL: pkg={(p1-p0)/1e6/dt:.2f}W | core={(c1-c0)/1e6/dt:.2f}W | gt={(u1-u0)/1e6/dt:.2f}W | BAT1={bat_w:.2f}W")
print("HW  : " + "  ".join(f"{n}={100.0*(t1[n]-t0[n])/dtsc:.1f}%" for n, _ in regs[1:]))
PY
