-- Compact CPU Temp + RAM Usage Bar Widget for Noctalia (Lenovo LOQ 15IRX10)
-- 100% sysfs/procfs (zero forks, never touches NVMe hwmon or wakes RTX 5060).
-- Displays: <cpu_temp>° · <ram_used>G  |  LMB: open LOQ Power & Telemetry panel.

local ACAD_PATH = "/sys/class/power_supply/ACAD/online"
local USBC_PATHS = {
    "/sys/class/power_supply/ucsi-source-psy-USBC000:001/online",
    "/sys/class/power_supply/ucsi-source-psy-USBC000:002/online",
}
local RAPL_PL1 = "/sys/class/powercap/intel-rapl:0/constraint_0_power_limit_uw"
local RAPL_PL2 = "/sys/class/powercap/intel-rapl:0/constraint_1_power_limit_uw"
local CPU_EPP = "/sys/devices/system/cpu/cpu0/cpufreq/energy_performance_preference"
local NO_TURBO = "/sys/devices/system/cpu/intel_pstate/no_turbo"

local TICK_AC_MS = 4000
local TICK_BAT_MS = 10000
local TICK_INIT_MS = 600

local coretempPath = nil
local prevCpuTotal = nil
local prevCpuIdle = nil
local lastCpuPct = nil
local lastInterval = nil
local lastGlyph = nil
local lastText = nil
local lastTooltip = nil
local lastColor = nil

local function setIntervalCached(ms)
    if lastInterval ~= ms then
        lastInterval = ms
        noctalia.setUpdateInterval(ms)
    end
end

local function setWidgetCached(glyph, text, tooltip, color)
    if glyph ~= nil and lastGlyph ~= glyph then
        lastGlyph = glyph
        barWidget.setGlyph(glyph)
    end
    if text ~= nil and lastText ~= text then
        lastText = text
        barWidget.setText(text)
    end
    if tooltip ~= nil and lastTooltip ~= tooltip then
        lastTooltip = tooltip
        barWidget.setTooltip(tooltip)
    end
    if color ~= nil and lastColor ~= color then
        lastColor = color
        barWidget.setGlyphColor(color)
    end
end

local function trim(s)
    if not s then
        return ""
    end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function readSys(path)
    return trim(noctalia.readFile(path))
end

local function readNum(path)
    local s = readSys(path)
    if s == "" then
        return nil
    end
    return tonumber(s)
end

local function isOnAc()
    if readSys(ACAD_PATH) == "1" then
        return true
    end
    for _, p in ipairs(USBC_PATHS) do
        if readSys(p) == "1" then
            return true
        end
    end
    return false
end

local function findCoretempPath()
    if coretempPath ~= nil then
        return coretempPath
    end
    -- Scan only hwmon `name` files (never reads NVMe temp1_input so S70 stays asleep)
    for i = 0, 14 do
        local base = "/sys/class/hwmon/hwmon" .. tostring(i)
        if readSys(base .. "/name") == "coretemp" then
            coretempPath = base .. "/temp1_input"
            return coretempPath
        end
    end
    coretempPath = ""
    return ""
end

local function readCpuTempC()
    local p = findCoretempPath()
    if p == "" then
        return nil
    end
    local milli = readNum(p)
    if not milli then
        return nil
    end
    return math.floor(milli / 1000.0 + 0.5)
end

local function readCpuUsagePct()
    local raw = noctalia.readFile("/proc/stat") or ""
    local line = raw:match("^([^\n]+)")
    if not line then
        return lastCpuPct
    end
    local user, nice, sys, idle, iowait, irq, softirq, steal =
        line:match("^cpu%s+(%d+)%s+(%d+)%s+(%d+)%s+(%d+)%s+(%d+)%s+(%d+)%s+(%d+)%s+(%d+)")
    if not user then
        return lastCpuPct
    end
    local idleAll = tonumber(idle) + tonumber(iowait)
    local total = tonumber(user)
        + tonumber(nice)
        + tonumber(sys)
        + idleAll
        + tonumber(irq)
        + tonumber(softirq)
        + tonumber(steal)
    if prevCpuTotal ~= nil and total > prevCpuTotal then
        local dTotal = total - prevCpuTotal
        local dIdle = idleAll - prevCpuIdle
        local busy = math.max(0, dTotal - dIdle)
        lastCpuPct = math.floor(math.max(0, math.min(100, (busy / dTotal) * 100.0)) + 0.5)
    end
    prevCpuTotal = total
    prevCpuIdle = idleAll
    return lastCpuPct
end

local function readMemInfo()
    local raw = noctalia.readFile("/proc/meminfo") or ""
    local totalKb = tonumber(raw:match("MemTotal:%s+(%d+)"))
    local availKb = tonumber(raw:match("MemAvailable:%s+(%d+)"))
    local swapTotKb = tonumber(raw:match("SwapTotal:%s+(%d+)"))
    local swapFreeKb = tonumber(raw:match("SwapFree:%s+(%d+)"))
    if not totalKb or not availKb or totalKb <= 0 then
        return nil
    end
    local usedKb = math.max(0, totalKb - availKb)
    local swapUsedKb = (swapTotKb and swapFreeKb) and math.max(0, swapTotKb - swapFreeKb) or 0
    return {
        usedGib = usedKb / 1048576.0,
        totalGib = totalKb / 1048576.0,
        pct = math.floor((usedKb / totalKb) * 100 + 0.5),
        swapUsedGib = swapUsedKb / 1048576.0,
    }
end

function update()
    local onAc = isOnAc()
    local cpuPct = readCpuUsagePct()
    if cpuPct == nil then
        setIntervalCached(TICK_INIT_MS)
    else
        setIntervalCached(onAc and TICK_AC_MS or TICK_BAT_MS)
    end

    local temp = readCpuTempC()
    local mem = readMemInfo()

    local tempStr = temp and string.format("%d°", temp) or "--°"
    local ramStr = mem and string.format("%.1fG", mem.usedGib) or "--G"
    local text = string.format("%s · %s", tempStr, ramStr)

    local color = "on_surface"
    if temp and temp >= 85 then
        color = "error"
    elseif temp and temp >= 72 then
        color = "tertiary"
    end

    local epp = readSys(CPU_EPP)
    local turboOn = readSys(NO_TURBO) == "0"
    local pl1Uw = readNum(RAPL_PL1)
    local pl2Uw = readNum(RAPL_PL2)
    local raplStr = (pl1Uw and pl2Uw)
            and string.format("%d / %d W", math.floor(pl1Uw / 1000000 + 0.5), math.floor(pl2Uw / 1000000 + 0.5))
        or "N/A"

    local cpuPctStr = cpuPct and string.format("%d%%", cpuPct) or "--%"
    local lines = {
        string.format(
            "CPU: %s | %s | Turbo %s | EPP: %s",
            cpuPctStr,
            temp and (tostring(temp) .. "°C") or "N/A",
            turboOn and "ON" or "OFF",
            epp ~= "" and epp or "N/A"
        ),
        "Intel RAPL: " .. raplStr,
    }
    if mem then
        table.insert(lines, string.format("RAM: %.1f / %.1f GiB (%d%%)", mem.usedGib, mem.totalGib, mem.pct))
        if mem.swapUsedGib >= 0.05 then
            table.insert(lines, string.format("Swap/zswap: %.1f GiB", mem.swapUsedGib))
        end
    end
    table.insert(lines, "ЛКМ — открыть панель LOQ Power")

    setWidgetCached("cpu", text, table.concat(lines, "\n"), color)
end

function onClick()
    noctalia.togglePanel("local/loq-power:panel")
end
