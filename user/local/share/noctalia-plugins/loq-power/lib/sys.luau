--!nonstrict
-- Shared sysfs/procfs readers, path discovery, and bar-widget caching helpers
-- for local/loq-power (status widget, cpu widget, and interactive panel).

local M = {}

M.STATE_FILE = "/run/loq-power/state.json"
M.CONFIG_FILE = "/var/lib/loq-power/config.json"
M.RAPL_PL1 = "/sys/class/powercap/intel-rapl:0/constraint_0_power_limit_uw"
M.RAPL_PL2 = "/sys/class/powercap/intel-rapl:0/constraint_1_power_limit_uw"
M.RAPL_PKG_ENERGY = "/sys/class/powercap/intel-rapl:0/energy_uj"
M.RAPL_PKG_MAX = "/sys/class/powercap/intel-rapl:0/max_energy_range_uj"
M.RAPL_IGPU_ENERGY = "/sys/class/powercap/intel-rapl:0/intel-rapl:0:1/energy_uj"
M.RAPL_IGPU_MAX = "/sys/class/powercap/intel-rapl:0/intel-rapl:0:1/max_energy_range_uj"
M.WMI_DIR = "/sys/class/firmware-attributes/lenovo-wmi-other-0/attributes"
M.BAT_DIR = "/sys/class/power_supply/BAT1"
M.ACAD_PATH = "/sys/class/power_supply/ACAD/online"
M.USBC_PATHS = {
    "/sys/class/power_supply/ucsi-source-psy-USBC000:001/online",
    "/sys/class/power_supply/ucsi-source-psy-USBC000:002/online",
}
M.DGPU_PCI = "/sys/bus/pci/devices/0000:01:00.0"
M.CPU_EPP = "/sys/devices/system/cpu/cpu0/cpufreq/energy_performance_preference"
M.NO_TURBO = "/sys/devices/system/cpu/intel_pstate/no_turbo"

M.FAN_MIN_RPM = 1500
M.FAN_MAX_RPM = 6000
M.FAN_DEFAULT_STEP = 100

M.EC_TO_MODE = {
    ["low-power"] = "low",
    ["balanced"] = "balanced",
    ["performance"] = "performance",
    ["max-power"] = "performance",
}

local ecProfilePath = nil
local coretempPath = nil
local fanHwmonDir = nil
local igpuDir = nil

function M.trim(s)
    if not s then
        return ""
    end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

function M.parseBool(val)
    if type(val) == "boolean" then
        return val
    end
    if type(val) == "number" then
        return val ~= 0
    end
    local s = M.trim(tostring(val or "")):lower()
    return s == "true" or s == "1" or s == "on" or s == "yes"
end

function M.clamp(v, lo, hi)
    if v < lo then
        return lo
    end
    if v > hi then
        return hi
    end
    return v
end

function M.roundStep(v, step)
    local st = (step and step > 0) and step or M.FAN_DEFAULT_STEP
    return math.floor((v / st) + 0.5) * st
end

function M.readSys(path)
    return M.trim(noctalia.readFile(path))
end

function M.readNum(path)
    local s = M.readSys(path)
    if s == "" then
        return nil
    end
    return tonumber(s)
end

function M.getRuntimeDir()
    if noctalia and noctalia.getenv then
        local envDir = noctalia.getenv("XDG_RUNTIME_DIR")
        if envDir and envDir ~= "" then
            return envDir
        end
    end
    return "/run/user/1000"
end

function M.isUsbcOnline()
    for _, p in ipairs(M.USBC_PATHS) do
        if M.readSys(p) == "1" then
            return true
        end
    end
    return false
end

function M.isOnAc()
    return M.readSys(M.ACAD_PATH) == "1" or M.isUsbcOnline()
end

function M.findEcProfilePath()
    if ecProfilePath ~= nil then
        return ecProfilePath
    end
    for i = 0, 3 do
        local base = "/sys/class/platform-profile/platform-profile-" .. tostring(i)
        if M.readSys(base .. "/name") == "lenovo-wmi-gamezone" then
            ecProfilePath = base .. "/profile"
            return ecProfilePath
        end
    end
    ecProfilePath = "/sys/class/platform-profile/platform-profile-0/profile"
    return ecProfilePath
end

function M.findCoretempPath()
    if coretempPath ~= nil then
        return coretempPath
    end
    -- Scan only hwmon `name` files (never reads NVMe temp1_input so S70 stays asleep)
    for i = 0, 14 do
        local base = "/sys/class/hwmon/hwmon" .. tostring(i)
        if M.readSys(base .. "/name") == "coretemp" then
            coretempPath = base .. "/temp1_input"
            return coretempPath
        end
    end
    coretempPath = ""
    return ""
end

function M.readCpuTempC()
    local p = M.findCoretempPath()
    if p == "" then
        return nil
    end
    local milli = M.readNum(p)
    if not milli then
        return nil
    end
    return math.floor(milli / 1000.0 + 0.5)
end

function M.findFanHwmonDir()
    if fanHwmonDir and fanHwmonDir ~= "" and M.readSys(fanHwmonDir .. "/name") == "lenovo_wmi_other" then
        return fanHwmonDir
    end
    for i = 0, 14 do
        local base = "/sys/class/hwmon/hwmon" .. tostring(i)
        if M.readSys(base .. "/name") == "lenovo_wmi_other" then
            fanHwmonDir = base
            return fanHwmonDir
        end
    end
    fanHwmonDir = ""
    return ""
end

function M.findIgpuDir()
    if igpuDir ~= nil then
        return igpuDir
    end
    for i = 0, 3 do
        local base = "/sys/class/drm/card" .. tostring(i)
        if M.readSys(base .. "/device/vendor") == "0x8086" then
            igpuDir = base
            return igpuDir
        end
    end
    igpuDir = ""
    return ""
end

function M.readUptimeMs()
    local raw = M.readSys("/proc/uptime")
    local sec = tonumber(raw:match("^([%d%.]+)"))
    return sec and (sec * 1000.0) or nil
end

function M.readMemInfo()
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
        ratio = M.clamp(usedKb / totalKb, 0.0, 1.0),
        pct = math.floor((usedKb / totalKb) * 100 + 0.5),
        swapUsedGib = swapUsedKb / 1048576.0,
        swapTotalGib = (swapTotKb or 0) / 1048576.0,
    }
end

function M.readBatteryWatts()
    local p = M.readNum(M.BAT_DIR .. "/power_now")
    if p then
        return math.abs(p) / 1000000.0
    end
    local cur = M.readNum(M.BAT_DIR .. "/current_now")
    local vol = M.readNum(M.BAT_DIR .. "/voltage_now")
    if cur and vol then
        return math.abs(cur * vol) / 1000000000000.0
    end
    return nil
end

function M.readRaplStr(compact)
    local pl1Uw = M.readNum(M.RAPL_PL1)
    local pl2Uw = M.readNum(M.RAPL_PL2)
    if not (pl1Uw and pl2Uw) then
        return "N/A"
    end
    local p1 = math.floor(pl1Uw / 1000000 + 0.5)
    local p2 = math.floor(pl2Uw / 1000000 + 0.5)
    return compact and string.format("%d/%d W", p1, p2) or string.format("%d / %d W", p1, p2)
end

function M.readUiOverride()
    local ov = M.readSys(M.getRuntimeDir() .. "/hypr-power-mode.override")
    if ov == "low" or ov == "full" then
        return ov
    end
    return "auto"
end

function M.resolveModeAndTdp(ec, stateMode, stateTdp, onAc)
    local ecMode = M.EC_TO_MODE[ec]
    local mode
    if ec == "custom" then
        mode = stateMode or "performance"
    elseif not onAc and stateMode == "performance" and ec == "balanced" then
        mode = "performance"
    else
        mode = ecMode or stateMode or (onAc and "balanced" or "low")
    end
    local tdp = (ec == "custom") and (stateTdp or "custom") or nil
    return mode, tdp
end

function M.createCpuUsageSampler()
    local prevTotal = nil
    local prevIdle = nil
    local lastPct = nil

    return {
        reset = function()
            prevTotal = nil
            prevIdle = nil
            lastPct = nil
        end,
        sample = function()
            local raw = noctalia.readFile("/proc/stat") or ""
            local line = raw:match("^([^\n]+)")
            if not line then
                return lastPct
            end
            local user, nice, sysT, idle, iowait, irq, softirq, steal =
                line:match("^cpu%s+(%d+)%s+(%d+)%s+(%d+)%s+(%d+)%s+(%d+)%s+(%d+)%s+(%d+)%s+(%d+)")
            if not user then
                return lastPct
            end
            local idleAll = tonumber(idle) + tonumber(iowait)
            local total = tonumber(user)
                + tonumber(nice)
                + tonumber(sysT)
                + idleAll
                + tonumber(irq)
                + tonumber(softirq)
                + tonumber(steal)
            if prevTotal ~= nil and total > prevTotal then
                local dTotal = total - prevTotal
                local dIdle = idleAll - prevIdle
                local busy = math.max(0, dTotal - dIdle)
                lastPct = math.floor(M.clamp((busy / dTotal) * 100.0, 0, 100) + 0.5)
            end
            prevTotal = total
            prevIdle = idleAll
            return lastPct
        end,
    }
end

function M.createBarWidgetCache(colorTextToo)
    local lastInterval = nil
    local lastGlyph = nil
    local lastText = nil
    local lastTooltip = nil
    local lastColor = nil

    return {
        setInterval = function(ms)
            if lastInterval ~= ms then
                lastInterval = ms
                noctalia.setUpdateInterval(ms)
            end
        end,
        setWidget = function(glyph, text, tooltip, color)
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
                if colorTextToo and barWidget.setColor then
                    barWidget.setColor(color)
                end
            end
        end,
    }
end

return M
