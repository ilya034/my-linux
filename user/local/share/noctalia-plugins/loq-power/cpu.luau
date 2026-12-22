--!nonstrict
-- Compact CPU Temp + RAM Usage Bar Widget for Noctalia (Lenovo LOQ 15IRX10)
-- 100% sysfs/procfs (zero forks, never touches NVMe hwmon or wakes RTX 5060).
-- Displays: <cpu_temp>° · <ram_used>G  |  LMB: open LOQ Power & Telemetry panel.

local sys = require("./lib/sys.luau")

local TICK_AC_MS = 4000
local TICK_BAT_MS = 10000
local TICK_INIT_MS = 600

local widgetCache = sys.createBarWidgetCache(false)
local cpuSampler = sys.createCpuUsageSampler()

function update()
    local onAc = sys.isOnAc()
    local cpuPct = cpuSampler.sample()
    widgetCache.setInterval(cpuPct == nil and TICK_INIT_MS or (onAc and TICK_AC_MS or TICK_BAT_MS))

    local temp = sys.readCpuTempC()
    local mem = sys.readMemInfo()

    local tempStr = temp and string.format("%d°", temp) or "--°"
    local ramStr = mem and string.format("%.1fG", mem.usedGib) or "--G"
    local text = string.format("%s · %s", tempStr, ramStr)

    local color = "on_surface"
    if temp and temp >= 85 then
        color = "error"
    elseif temp and temp >= 72 then
        color = "tertiary"
    end

    local epp = sys.readSys(sys.CPU_EPP)
    local turboOn = sys.readSys(sys.NO_TURBO) == "0"
    local cpuPctStr = cpuPct and string.format("%d%%", cpuPct) or "--%"
    local lines = {
        string.format(
            "CPU: %s | %s | Turbo %s | EPP: %s",
            cpuPctStr,
            temp and (tostring(temp) .. "°C") or "N/A",
            turboOn and "ON" or "OFF",
            epp ~= "" and epp or "N/A"
        ),
        "Intel RAPL: " .. sys.readRaplStr(false),
    }
    if mem then
        table.insert(lines, string.format("RAM: %.1f / %.1f GiB (%d%%)", mem.usedGib, mem.totalGib, mem.pct))
        if mem.swapUsedGib >= 0.05 then
            table.insert(lines, string.format("Swap/zswap: %.1f GiB", mem.swapUsedGib))
        end
    end
    table.insert(lines, "ЛКМ — открыть панель LOQ Power")

    widgetCache.setWidget("cpu", text, table.concat(lines, "\n"), color)
end

function onClick()
    noctalia.togglePanel("local/loq-power:panel")
end
