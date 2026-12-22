--!nonstrict
-- LOQ Power & Telemetry Interactive Popup Panel for Noctalia (v2.0)
-- Two-tab compact Quick-Settings design:
--   - "Управление": compact live status strip, 2x3 profile tiles (Stock EC + Custom TDP),
--                   precision 100 RPM fan slider + +/-100 debounced stepper + Auto,
--                   display refresh selector, and 80% Eco battery conservation toggle.
--   - "Монитор":    3 circular gauges (ui.ring), live dual-series history graph (ui.graph),
--                   and full RTD3-safe hardware telemetry table (RAPL, WMI, iGPU, RTX 5060, fans, RAM/Swap).
-- 0 background wakeups when closed; 100% RTD3-safe on battery (never wakes RTX 5060 or S70 NVMe).

local STATE_FILE = "/run/loq-power/state.json"
local CONFIG_FILE = "/var/lib/loq-power/config.json"
local RUNTIME_DIR = "/run/user/1000" -- Adjust if UID != 1000
local RAPL_PL1 = "/sys/class/powercap/intel-rapl:0/constraint_0_power_limit_uw"
local RAPL_PL2 = "/sys/class/powercap/intel-rapl:0/constraint_1_power_limit_uw"
local RAPL_PKG_ENERGY = "/sys/class/powercap/intel-rapl:0/energy_uj"
local RAPL_PKG_MAX = "/sys/class/powercap/intel-rapl:0/max_energy_range_uj"
local RAPL_IGPU_ENERGY = "/sys/class/powercap/intel-rapl:0/intel-rapl:0:1/energy_uj"
local RAPL_IGPU_MAX = "/sys/class/powercap/intel-rapl:0/intel-rapl:0:1/max_energy_range_uj"
local WMI_DIR = "/sys/class/firmware-attributes/lenovo-wmi-other-0/attributes"
local BAT_DIR = "/sys/class/power_supply/BAT1"
local ACAD_PATH = "/sys/class/power_supply/ACAD/online"
local USBC_PATHS = {
    "/sys/class/power_supply/ucsi-source-psy-USBC000:001/online",
    "/sys/class/power_supply/ucsi-source-psy-USBC000:002/online",
}
local DGPU_PCI = "/sys/bus/pci/devices/0000:01:00.0"
local NO_TURBO = "/sys/devices/system/cpu/intel_pstate/no_turbo"

local FAN_MIN_RPM = 1500
local FAN_MAX_RPM = 6000
local FAN_DEFAULT_STEP = 100
local HIST_MAX_SAMPLES = 24
local CARD_BORDER = "outline_variant/0.55"

-- Runtime state
local isOpen = false
local coretempPath = nil
local fanHwmonDir = nil
local igpuDir = nil
local ecProfilePath = nil

local gpuPollInFlight = false
local gpuStats = nil
local gpuTick = 0
local lastGpuPollTick = -10
local gpuCooldownTicks = 4

local statusNote = nil
local errorNote = nil
local openTicks = 0
local openSession = 0
local nativeTicksWorking = false
local cmdSeq = 0

-- UI state
local activeTab = "main" -- "main" | "monitor"
local fanDraftRpm = nil
local fanStepSeq = 0
local lastFanInfo = nil

-- Optimistic overrides (instant 0ms feedback while async backend syncs)
local optMode = nil
local optTdp = nil
local optUi = nil
local optBat = nil
local optFan = nil

-- Delta counters
local prevCpuTotal = nil
local prevCpuIdle = nil
local lastCpuPct = nil
local prevUptimeMs = nil
local prevRc6Ms = nil
local lastIgpuPct = nil
local prevPkgUj = nil
local prevIgpuUj = nil
local lastPkgWatts = nil
local lastIgpuWatts = nil

-- Live graph history (collected ONLY while panel is open, cleared on close)
local histCpuTemp = {}
local histGpuTemp = {}
local histCpuWatts = {}

-- Helpers
local function trim(s)
    if not s then
        return ""
    end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function clamp(v, lo, hi)
    if v < lo then
        return lo
    end
    if v > hi then
        return hi
    end
    return v
end

local function roundStep(v, step)
    local st = (step and step > 0) and step or FAN_DEFAULT_STEP
    return math.floor((v / st) + 0.5) * st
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

local function jsonString(raw, key)
    if not raw or raw == "" then
        return nil
    end
    return raw:match('"' .. key .. '"%s*:%s*"([^"]*)"')
end

local function isUsbcOnline()
    for _, p in ipairs(USBC_PATHS) do
        if readSys(p) == "1" then
            return true
        end
    end
    return false
end

local function isOnAc()
    return readSys(ACAD_PATH) == "1" or isUsbcOnline()
end

local function findEcProfilePath()
    if ecProfilePath ~= nil then
        return ecProfilePath
    end
    for i = 0, 3 do
        local base = "/sys/class/platform-profile/platform-profile-" .. tostring(i)
        if readSys(base .. "/name") == "lenovo-wmi-gamezone" then
            ecProfilePath = base .. "/profile"
            return ecProfilePath
        end
    end
    ecProfilePath = "/sys/class/platform-profile/platform-profile-0/profile"
    return ecProfilePath
end

local function findCoretempPath()
    if coretempPath ~= nil then
        return coretempPath
    end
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

local function findFanHwmonDir()
    if fanHwmonDir and fanHwmonDir ~= "" and readSys(fanHwmonDir .. "/name") == "lenovo_wmi_other" then
        return fanHwmonDir
    end
    for i = 0, 14 do
        local base = "/sys/class/hwmon/hwmon" .. tostring(i)
        if readSys(base .. "/name") == "lenovo_wmi_other" then
            fanHwmonDir = base
            return fanHwmonDir
        end
    end
    fanHwmonDir = ""
    return ""
end

local function readFanInfo(ec)
    local dir = findFanHwmonDir()
    if dir == "" then
        return nil
    end
    local f1 = readNum(dir .. "/fan1_input")
    local f2 = readNum(dir .. "/fan2_input")
    local t1 = readNum(dir .. "/fan1_target")
    local t2 = readNum(dir .. "/fan2_target")
    local div1 = readNum(dir .. "/fan1_div")
    local step = (div1 and div1 >= 50 and div1 <= 500) and math.floor(div1 + 0.5) or FAN_DEFAULT_STEP
    local writable = (t1 ~= nil) or (t2 ~= nil)
    local manualTarget = nil
    if writable and ec == "custom" and t1 and t1 > 0 and (not t2 or t2 > 0) then
        manualTarget = (t2 and t2 ~= t1) and -1 or t1
    end
    return {
        f1 = f1,
        f2 = f2,
        t1 = t1,
        t2 = t2,
        step = step,
        writable = writable,
        manualTarget = manualTarget,
    }
end

local function findIgpuDir()
    if igpuDir ~= nil then
        return igpuDir
    end
    for i = 0, 3 do
        local base = "/sys/class/drm/card" .. tostring(i)
        if readSys(base .. "/device/vendor") == "0x8086" then
            igpuDir = base
            return igpuDir
        end
    end
    igpuDir = ""
    return ""
end

local function readUptimeMs()
    local raw = readSys("/proc/uptime")
    local sec = tonumber(raw:match("^([%d%.]+)"))
    return sec and (sec * 1000.0) or nil
end

local function pushHist(arr, val)
    table.insert(arr, clamp(val, 0.0, 1.0))
    if #arr > HIST_MAX_SAMPLES then
        table.remove(arr, 1)
    end
end

local function paddedHist(arr, fallback)
    if #arr == 0 then
        local v = clamp(fallback or 0.0, 0.0, 1.0)
        return { v, v }
    elseif #arr == 1 then
        return { arr[1], arr[1] }
    end
    return arr
end

local function resetDeltas()
    prevCpuTotal = nil
    prevCpuIdle = nil
    lastCpuPct = nil
    prevUptimeMs = nil
    prevRc6Ms = nil
    lastIgpuPct = nil
    prevPkgUj = nil
    prevIgpuUj = nil
    lastPkgWatts = nil
    lastIgpuWatts = nil
    openTicks = 0
    histCpuTemp = {}
    histGpuTemp = {}
    histCpuWatts = {}
end

local function sampleCounters(recordHistory)
    -- CPU usage % from /proc/stat
    local statRaw = noctalia.readFile("/proc/stat") or ""
    local line = statRaw:match("^([^\n]+)")
    if line then
        local user, nice, sys, idle, iowait, irq, softirq, steal =
            line:match("^cpu%s+(%d+)%s+(%d+)%s+(%d+)%s+(%d+)%s+(%d+)%s+(%d+)%s+(%d+)%s+(%d+)")
        if user then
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
                lastCpuPct = math.floor(clamp((busy / dTotal) * 100.0, 0, 100) + 0.5)
            end
            prevCpuTotal = total
            prevCpuIdle = idleAll
        end
    end

    -- iGPU RC6 busyness % + RAPL package / iGPU watts
    local nowMs = readUptimeMs()
    local dir = findIgpuDir()
    local rc6 = (dir ~= "") and readNum(dir .. "/gt/gt0/rc6_residency_ms") or nil
    local pkgUj = readNum(RAPL_PKG_ENERGY)
    local igpuUj = readNum(RAPL_IGPU_ENERGY)

    if nowMs and prevUptimeMs ~= nil then
        local dtMs = nowMs - prevUptimeMs
        if dtMs >= 100 then
            if rc6 and prevRc6Ms ~= nil then
                local dRc6 = rc6 - prevRc6Ms
                if dRc6 >= 0 then
                    local activeRatio = 1.0 - (dRc6 / dtMs)
                    lastIgpuPct = math.floor(clamp(activeRatio * 100.0, 0.0, 100.0) + 0.5)
                end
            end
            local dtSec = dtMs / 1000.0
            if pkgUj and prevPkgUj ~= nil then
                local dPkg = pkgUj - prevPkgUj
                if dPkg < 0 then
                    local maxR = readNum(RAPL_PKG_MAX)
                    if maxR then
                        dPkg = dPkg + maxR
                    end
                end
                if dPkg >= 0 then
                    lastPkgWatts = (dPkg / 1000000.0) / dtSec
                end
            end
            if igpuUj and prevIgpuUj ~= nil then
                local dIgpu = igpuUj - prevIgpuUj
                if dIgpu < 0 then
                    local maxR = readNum(RAPL_IGPU_MAX)
                    if maxR then
                        dIgpu = dIgpu + maxR
                    end
                end
                if dIgpu >= 0 then
                    lastIgpuWatts = (dIgpu / 1000000.0) / dtSec
                end
            end
        end
    end

    if nowMs then
        prevUptimeMs = nowMs
    end
    if rc6 then
        prevRc6Ms = rc6
    end
    if pkgUj then
        prevPkgUj = pkgUj
    end
    if igpuUj then
        prevIgpuUj = igpuUj
    end

    if recordHistory then
        local cpuT = readCpuTempC()
        if cpuT then
            pushHist(histCpuTemp, (cpuT - 25.0) / 75.0)
        end
        if lastPkgWatts then
            pushHist(histCpuWatts, lastPkgWatts / 120.0)
        end
        if gpuStats and gpuStats.temp then
            pushHist(histGpuTemp, (gpuStats.temp - 25.0) / 75.0)
        elseif #histGpuTemp > 0 then
            pushHist(histGpuTemp, 0.0)
        end
    end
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
        ratio = clamp(usedKb / totalKb, 0.0, 1.0),
        swapUsedGib = swapUsedKb / 1048576.0,
        swapTotalGib = (swapTotKb or 0) / 1048576.0,
    }
end

local function readBatteryWatts()
    local p = readNum(BAT_DIR .. "/power_now")
    if p then
        return math.abs(p) / 1000000.0
    end
    local cur = readNum(BAT_DIR .. "/current_now")
    local vol = readNum(BAT_DIR .. "/voltage_now")
    if cur and vol then
        return math.abs(cur * vol) / 1000000000000.0
    end
    return nil
end

local function readUiOverride()
    local ov = readSys(RUNTIME_DIR .. "/hypr-power-mode.override")
    if ov == "low" or ov == "full" then
        return ov
    end
    return "auto"
end

local render

local function pollNvidiaIfActiveOnAc(force)
    local rt = readSys(DGPU_PCI .. "/power/runtime_status")
    if rt == "suspended" or not isOnAc() then
        gpuStats = nil
        gpuCooldownTicks = 4
        return
    end
    if gpuPollInFlight then
        return
    end
    if not force and (gpuTick - lastGpuPollTick) < gpuCooldownTicks then
        return
    end
    gpuPollInFlight = true
    lastGpuPollTick = gpuTick
    noctalia.runAsync(
        "nvidia-smi --query-gpu=temperature.gpu,utilization.gpu,power.draw,memory.used,memory.total --format=csv,noheader,nounits",
        function(res)
            gpuPollInFlight = false
            if res and res.exitCode == 0 and res.stdout then
                local line = trim(res.stdout)
                local t, u, p, mu, mt = line:match("^([^,]+),%s*([^,]+),%s*([^,]+),%s*([^,]+),%s*(.+)$")
                if tonumber(t) then
                    local util = math.floor((tonumber(u) or 0) + 0.5)
                    local watts = tonumber(p)
                    gpuStats = {
                        temp = math.floor(tonumber(t) + 0.5),
                        util = util,
                        watts = watts,
                        vramUsed = tonumber(mu),
                        vramTotal = tonumber(mt),
                    }
                    if util >= 5 or (watts and watts >= 20) then
                        gpuCooldownTicks = 1
                    else
                        gpuCooldownTicks = 4
                    end
                    if isOpen then
                        render()
                    end
                    return
                end
            end
            gpuCooldownTicks = 4
        end
    )
end

local function clearOptimistic(scope)
    if not scope or scope == "all" or scope == "mode" then
        optMode = nil
        optTdp = nil
    end
    if not scope or scope == "all" or scope == "tdp" then
        optTdp = nil
    end
    if not scope or scope == "all" or scope == "ui" then
        optUi = nil
    end
    if not scope or scope == "all" or scope == "bat" then
        optBat = nil
    end
    if not scope or scope == "all" or scope == "fan" then
        optFan = nil
    end
end

local function setOptimistic(patch, ttlMs)
    if not patch then
        return
    end
    local nowMs = readUptimeMs() or 0
    local untilMs = nowMs + (ttlMs or 4000)
    if patch.mode ~= nil then
        optMode = { value = patch.mode, untilMs = untilMs }
    end
    if patch.clearTdp then
        optTdp = { value = nil, untilMs = untilMs }
    elseif patch.tdp ~= nil then
        optTdp = { value = patch.tdp, untilMs = untilMs }
    end
    if patch.ui ~= nil then
        optUi = { value = patch.ui, untilMs = untilMs }
    end
    if patch.batEco ~= nil then
        optBat = { value = patch.batEco, untilMs = untilMs }
    end
    if patch.clearFan then
        optFan = { value = nil, untilMs = untilMs }
    elseif patch.fan ~= nil then
        optFan = { value = patch.fan, untilMs = untilMs }
    end
end

local function runCmd(cmd, note, optPatch, keepUntilRefresh, scope)
    cmdSeq = cmdSeq + 1
    local mySeq = cmdSeq
    if optPatch then
        setOptimistic(optPatch, keepUntilRefresh and 4500 or 2800)
    end
    statusNote = note
    errorNote = nil
    render()
    noctalia.runAsync(cmd, function(res)
        if mySeq ~= cmdSeq then
            return
        end
        if res and res.exitCode ~= 0 then
            clearOptimistic(scope or "all")
            local err = trim(res.stderr or res.stdout or "")
            statusNote = nil
            errorNote = "Ошибка: " .. (err ~= "" and err or ("exit " .. tostring(res.exitCode)))
        else
            statusNote = nil
            errorNote = nil
            if not keepUntilRefresh then
                clearOptimistic(scope)
            end
        end
        if isOpen then
            render()
        end
    end)
end

local EC_TO_MODE = {
    ["low-power"] = "low",
    ["balanced"] = "balanced",
    ["performance"] = "performance",
    ["max-power"] = "performance",
}

local function tempColor(t)
    if not t then
        return "on_surface_variant"
    end
    if t >= 85 then
        return "error"
    end
    if t >= 72 then
        return "tertiary"
    end
    return "on_surface"
end

local function profileBadgeMeta(mode, tdp)
    if tdp == "game-cool" then
        return "game-cool", "device-gamepad-2", "tertiary"
    elseif tdp == "max" then
        return "max", "rocket", "error"
    elseif tdp == "cpu-max" then
        return "cpu-max", "cpu", "tertiary"
    elseif tdp then
        return "custom", "adjustments", "tertiary"
    elseif mode == "low" then
        return "Low", "leaf", "secondary"
    elseif mode == "performance" then
        return "Perf", "flame", "primary"
    end
    return "Balanced", "bolt", "primary"
end

local function readSnapshot()
    local acMains = readSys(ACAD_PATH) == "1"
    local acUsbc = isUsbcOnline()
    local onAc = acMains or acUsbc
    local srcShort = acMains and "AC" or (acUsbc and "USB-C" or "BAT")
    local srcFull = acMains and "AC (ACAD)" or (acUsbc and "USB-C PD" or "Батарея")

    local stateRaw = noctalia.readFile(STATE_FILE) or ""
    local cfgRaw = noctalia.readFile(CONFIG_FILE) or ""
    local ec = readSys(findEcProfilePath())
    local stateMode = jsonString(stateRaw, "mode")
    local ecMode = EC_TO_MODE[ec]
    local mode
    if ec == "custom" then
        mode = stateMode or "performance"
    elseif not onAc and stateMode == "performance" and ec == "balanced" then
        mode = "performance"
    else
        mode = ecMode or stateMode or (onAc and "balanced" or "low")
    end
    local tdp = (ec == "custom") and (jsonString(stateRaw, "tdp") or "custom") or nil
    local fnqTdp = jsonString(cfgRaw, "fnq_custom_tdp") or "game-cool"

    local nowMs = readUptimeMs() or 0
    if optMode then
        if nowMs < optMode.untilMs then
            mode = optMode.value
        else
            optMode = nil
        end
    end
    if optTdp then
        if nowMs < optTdp.untilMs then
            tdp = optTdp.value
        else
            optTdp = nil
        end
    end

    -- CPU & RAPL & WMI
    local cpuTemp = readCpuTempC()
    local turboOn = readSys(NO_TURBO) == "0"
    local pl1Uw = readNum(RAPL_PL1)
    local pl2Uw = readNum(RAPL_PL2)
    local raplStr = (pl1Uw and pl2Uw)
            and string.format("%d/%d W", math.floor(pl1Uw / 1000000 + 0.5), math.floor(pl2Uw / 1000000 + 0.5))
        or "N/A"
    local wmiStr
    if ec == "custom" then
        local wmiPl1 = readSys(WMI_DIR .. "/ppt_pl1_spl/current_value")
        local wmiPl2 = readSys(WMI_DIR .. "/ppt_pl2_sppt/current_value")
        local wmiCl = readSys(WMI_DIR .. "/ppt_cpu_cl/current_value")
        local wmiGpu = readSys(WMI_DIR .. "/gpu_nv_ctgp/current_value")
        local wmiPpab = readSys(WMI_DIR .. "/gpu_nv_ppab/current_value")
        local gpuWmi = wmiPpab ~= ""
                and string.format("%s+%sW", wmiGpu ~= "" and wmiGpu or "?", wmiPpab)
            or string.format("%sW", wmiGpu ~= "" and wmiGpu or "?")
        wmiStr = string.format(
            "CPU %s/%sW (CL %sW) · GPU %s",
            wmiPl1 ~= "" and wmiPl1 or "?",
            wmiPl2 ~= "" and wmiPl2 or "?",
            wmiCl ~= "" and wmiCl or "?",
            gpuWmi
        )
    else
        wmiStr = string.format("Сток EC (%s)", ec ~= "" and ec or "N/A")
    end

    -- Intel iGPU
    local dir = findIgpuDir()
    local igpuAct = (dir ~= "") and readNum(dir .. "/gt_act_freq_mhz") or nil
    local igpuCur = (dir ~= "") and readNum(dir .. "/gt_cur_freq_mhz") or nil
    local igpuMax = (dir ~= "") and readSys(dir .. "/gt_max_freq_mhz") or ""
    local slpcRaw = (dir ~= "") and readSys(dir .. "/gt/gt0/slpc_power_profile") or ""
    local igpuProfile = slpcRaw:match("%[([^%]]+)%]")
    local igpuFreqStr
    if igpuAct and igpuMax ~= "" then
        if igpuAct == 0 then
            igpuFreqStr = string.format("RC6 (%s/%s MHz)", igpuCur and tostring(igpuCur) or "?", igpuMax)
        else
            igpuFreqStr = string.format("%d/%s MHz", igpuAct, igpuMax)
        end
    else
        igpuFreqStr = "?/? MHz"
    end

    -- RTX 5060 (RTD3-safe)
    local dgpuRt = readSys(DGPU_PCI .. "/power/runtime_status")
    local dgpuState = readSys(DGPU_PCI .. "/power_state")
    local dgpuActive = (dgpuRt ~= "suspended")

    -- Fans, RAM, Battery, UI
    local fanInfo = readFanInfo(ec)
    local mem = readMemInfo()
    local cap = readNum(BAT_DIR .. "/capacity")
    local batStatus = readSys(BAT_DIR .. "/status")
    local batWatts = readBatteryWatts()
    local chargeTypes = readSys(BAT_DIR .. "/charge_types")
    local isConservation = chargeTypes:find("%[Long_Life%]") ~= nil
    local uiOv = readUiOverride()

    if optUi then
        if nowMs < optUi.untilMs then
            uiOv = optUi.value
        else
            optUi = nil
        end
    end
    if optBat then
        if nowMs < optBat.untilMs then
            isConservation = optBat.value
        else
            optBat = nil
        end
    end
    if optFan then
        if nowMs < optFan.untilMs then
            if fanInfo then
                fanInfo.manualTarget = optFan.value
            end
        else
            optFan = nil
        end
    end

    lastFanInfo = fanInfo

    return {
        onAc = onAc,
        srcShort = srcShort,
        srcFull = srcFull,
        ec = ec,
        mode = mode,
        tdp = tdp,
        fnqTdp = fnqTdp,
        cpuTemp = cpuTemp,
        cpuPct = lastCpuPct,
        pkgWatts = lastPkgWatts,
        turboOn = turboOn,
        raplStr = raplStr,
        wmiStr = wmiStr,
        igpuPct = lastIgpuPct,
        igpuWatts = lastIgpuWatts,
        igpuFreqStr = igpuFreqStr,
        igpuProfile = igpuProfile,
        dgpuActive = dgpuActive,
        dgpuState = dgpuState ~= "" and dgpuState or (dgpuActive and "D0" or "D3cold"),
        gpu = gpuStats,
        fanInfo = fanInfo,
        mem = mem,
        cap = cap,
        batStatus = batStatus,
        batWatts = batWatts,
        isConservation = isConservation,
        uiOv = uiOv,
    }
end

-- ============================================================================
-- UI Building Blocks
-- ============================================================================

local function buildSegmentedRow(items, activeVal, compact, inRow)
    local padV = compact and 5 or 7
    local fontSz = compact and 11 or 12
    local glyphSz = compact and 12 or 14
    local segChildren = {}
    for _, item in ipairs(items) do
        local active = (item.value == activeVal)
        local fg = active and "on_primary" or "on_surface_variant"
        local inner = {}
        if item.glyph then
            table.insert(inner, ui.glyph({ name = item.glyph, color = fg, size = glyphSz }))
        end
        table.insert(
            inner,
            ui.label({
                text = item.label,
                fontSize = fontSz,
                fontWeight = active and "bold" or "semibold",
                color = fg,
            })
        )
        local segProps = {
            radius = 7,
            paddingH = 6,
            paddingV = padV,
            gap = 5,
            align = "center",
            justify = "center",
            flexGrow = 1,
            onClick = item.onClick,
        }
        if active then
            segProps.fill = "primary"
        end
        table.insert(segChildren, ui.row(segProps, inner))
    end
    local trackProps = {
        fill = "surface_container_low",
        border = "outline_variant/0.45",
        borderWidth = 1,
        radius = 10,
        padding = 3,
        gap = 3,
    }
    if inRow then
        trackProps.flexGrow = 1
    end
    return ui.row(trackProps, segChildren)
end

local function buildHeader(s)
    local badgeText, badgeGlyph, badgeColor = profileBadgeMeta(s.mode, s.tdp)
    local capStr = s.cap and string.format("%d%%", math.floor(s.cap + 0.5)) or "--%"
    local batPillText = (s.batWatts and s.batWatts > 0.15)
            and string.format("%s · %s · %.1fW", s.srcShort, capStr, s.batWatts)
        or string.format("%s · %s", s.srcShort, capStr)

    local subLine = statusNote
        or string.format(
            "EC: %s · %s",
            s.ec ~= "" and s.ec or "N/A",
            s.batStatus ~= "" and s.batStatus or s.srcFull
        )

    return ui.row({ justify = "space_between", align = "center", gap = 8 }, {
        ui.row({ gap = 10, align = "center" }, {
            ui.row({
                fill = "primary/0.16",
                radius = 10,
                paddingH = 8,
                paddingV = 8,
                align = "center",
                justify = "center",
            }, {
                ui.glyph({ name = badgeGlyph, color = badgeColor, size = 18 }),
            }),
            ui.column({ gap = 2 }, {
                ui.row({ gap = 6, align = "center" }, {
                    ui.label({ text = "LOQ 15IRX10", fontSize = 15, fontWeight = "bold", color = "on_surface" }),
                    ui.row({
                        fill = "surface_container_high",
                        radius = 999,
                        paddingH = 7,
                        paddingV = 2,
                        align = "center",
                    }, {
                        ui.label({ text = badgeText, fontSize = 10, fontWeight = "semibold", color = badgeColor }),
                    }),
                }),
                ui.label({
                    text = subLine,
                    fontSize = 11,
                    color = statusNote and "tertiary" or "on_surface_variant",
                }),
            }),
        }),
        ui.row({
            fill = "surface_container",
            border = CARD_BORDER,
            borderWidth = 1,
            radius = 999,
            paddingH = 9,
            paddingV = 5,
            gap = 5,
            align = "center",
        }, {
            ui.glyph({
                name = s.onAc and "bolt" or "battery",
                color = s.onAc and "primary" or "tertiary",
                size = 13,
            }),
            ui.label({ text = batPillText, fontSize = 11, fontWeight = "semibold", color = "on_surface" }),
        }),
    })
end

local function buildProfileTile(glyph, title, sub, active, onClickFn)
    local fg = active and "on_primary" or "on_surface"
    local subFg = active and "on_primary" or "on_surface_variant"
    return ui.column({
        fill = active and "primary" or "surface_container",
        border = active and "primary" or CARD_BORDER,
        borderWidth = 1,
        radius = 12,
        paddingH = 10,
        paddingV = 9,
        gap = 4,
        flexGrow = 1,
        onClick = onClickFn,
    }, {
        ui.row({ gap = 6, align = "center" }, {
            ui.glyph({ name = glyph, color = fg, size = 15 }),
            ui.label({ text = title, fontSize = 12, fontWeight = "bold", color = fg }),
        }),
        ui.label({ text = sub, fontSize = 10, color = subFg }),
    })
end

local function buildTilesGrid(s)
    return ui.column({ gap = 8 }, {
        ui.row({ gap = 8 }, {
            buildProfileTile("leaf", "Low", "12/20W · E-cores", (s.mode == "low" and not s.tdp), "onModeLow"),
            buildProfileTile("bolt", "Balanced", "Сток EC · 144Hz", (s.mode == "balanced" and not s.tdp), "onModeBalanced"),
            buildProfileTile("flame", "Perf", "Турбо · powerd", (s.mode == "performance" and not s.tdp), "onModePerf"),
        }),
        ui.row({ gap = 8 }, {
            buildProfileTile("device-gamepad-2", "Game-Cool", "55/85W · 95+15W", (s.tdp == "game-cool"), "onTdpGameCool"),
            buildProfileTile("rocket", "Max", "85/157W · 100+15", (s.tdp == "max"), "onTdpMax"),
            buildProfileTile("cpu", "CPU-Max", "85/145W · GPU 60", (s.tdp == "cpu-max"), "onTdpCpuMax"),
        }),
    })
end

local function effectiveFanRpm(fanInfo)
    local step = (fanInfo and fanInfo.step) or FAN_DEFAULT_STEP
    if fanDraftRpm ~= nil then
        return clamp(roundStep(fanDraftRpm, step), FAN_MIN_RPM, FAN_MAX_RPM)
    end
    if fanInfo and fanInfo.manualTarget and fanInfo.manualTarget > 0 then
        return clamp(roundStep(fanInfo.manualTarget, step), FAN_MIN_RPM, FAN_MAX_RPM)
    end
    if fanInfo and fanInfo.f1 and fanInfo.f1 >= FAN_MIN_RPM then
        return clamp(roundStep(fanInfo.f1, step), FAN_MIN_RPM, FAN_MAX_RPM)
    end
    return 2500
end

local function buildFanCard(s)
    local fi = s.fanInfo
    if not fi then
        return nil
    end

    local f1Str = fi.f1 and tostring(math.floor(fi.f1 + 0.5)) or "?"
    local f2Str = fi.f2 and tostring(math.floor(fi.f2 + 0.5)) or "?"
    local isManual = (fanDraftRpm ~= nil) or (fi.manualTarget ~= nil)
    local sliderVal = effectiveFanRpm(fi)

    local targetLabel
    local targetColor = "on_surface_variant"
    if fanDraftRpm ~= nil then
        targetLabel = string.format("%d RPM*", sliderVal)
        targetColor = "tertiary"
    elseif fi.manualTarget == -1 then
        targetLabel = string.format("%d/%d RPM", fi.t1 or 0, fi.t2 or 0)
        targetColor = "primary"
    elseif fi.manualTarget then
        targetLabel = string.format("Цель %d", fi.manualTarget)
        targetColor = "primary"
    else
        targetLabel = "Auto (EC)"
    end

    local children = {
        ui.row({ justify = "space_between", align = "center", gap = 6 }, {
            ui.row({ gap = 6, align = "center" }, {
                ui.glyph({ name = "wind", color = isManual and "primary" or "on_surface_variant", size = 15 }),
                ui.label({ text = "Кулеры", fontSize = 12, fontWeight = "bold", color = "on_surface" }),
                ui.label({
                    text = string.format("%s / %s RPM", f1Str, f2Str),
                    fontSize = 11,
                    color = "on_surface_variant",
                }),
            }),
            ui.row({ gap = 6, align = "center" }, {
                ui.label({ text = targetLabel, fontSize = 11, fontWeight = "semibold", color = targetColor }),
                fi.writable
                        and ui.button({
                            text = "Auto",
                            controlSize = "sm",
                            variant = (not isManual) and "primary" or "secondary",
                            onClick = "onFanAuto",
                        })
                    or ui.label({ text = "RO", fontSize = 10, color = "on_surface_variant" }),
            }),
        }),
    }

    if fi.writable then
        table.insert(
            children,
            ui.row({ gap = 6, align = "center" }, {
                ui.button({
                    text = "−",
                    controlSize = "sm",
                    variant = "secondary",
                    onClick = "onFanStepDown",
                }),
                ui.slider({
                    min = FAN_MIN_RPM,
                    max = FAN_MAX_RPM,
                    step = fi.step or FAN_DEFAULT_STEP,
                    value = sliderVal,
                    controlSize = "sm",
                    flexGrow = 1,
                    onChange = "onFanSliderChange",
                    onDragEnd = "onFanSliderCommit",
                }),
                ui.button({
                    text = "+",
                    controlSize = "sm",
                    variant = "secondary",
                    onClick = "onFanStepUp",
                }),
            })
        )
        table.insert(
            children,
            ui.row({ justify = "space_between", align = "center" }, {
                ui.label({ text = tostring(FAN_MIN_RPM), fontSize = 10, color = "on_surface_variant" }),
                ui.label({
                    text = string.format("шаг %d RPM · клик или колесо", fi.step or FAN_DEFAULT_STEP),
                    fontSize = 10,
                    color = "on_surface_variant",
                }),
                ui.label({ text = tostring(FAN_MAX_RPM), fontSize = 10, color = "on_surface_variant" }),
            })
        )
    end

    return ui.column({
        fill = "surface_container",
        border = CARD_BORDER,
        borderWidth = 1,
        radius = 12,
        paddingH = 12,
        paddingV = 10,
        gap = 7,
    }, children)
end

local function buildSystemControlsCard(s)
    return ui.column({
        fill = "surface_container",
        border = CARD_BORDER,
        borderWidth = 1,
        radius = 12,
        paddingH = 12,
        paddingV = 10,
        gap = 9,
    }, {
        ui.row({ justify = "space_between", align = "center", gap = 10 }, {
            ui.row({ gap = 6, align = "center" }, {
                ui.glyph({ name = "device-desktop", color = "on_surface_variant", size = 15 }),
                ui.label({ text = "Экран", fontSize = 12, fontWeight = "semibold", color = "on_surface" }),
            }),
            buildSegmentedRow({
                { label = "Auto", value = "auto", onClick = "onUiAuto" },
                { label = "60Hz", value = "low", onClick = "onUiLow" },
                { label = "144Hz", value = "full", onClick = "onUiFull" },
            }, s.uiOv, true, true),
        }),
        ui.separator({ thickness = 1 }),
        ui.row({ justify = "space_between", align = "center", gap = 8 }, {
            ui.row({ gap = 6, align = "center" }, {
                ui.glyph({
                    name = s.isConservation and "battery-eco" or "battery-charging",
                    color = s.isConservation and "primary" or "on_surface_variant",
                    size = 15,
                }),
                ui.column({ gap = 1 }, {
                    ui.label({ text = "Лимит заряда 80%", fontSize = 12, fontWeight = "semibold", color = "on_surface" }),
                    ui.label({
                        text = s.isConservation and "Eco (Long Life активен)" or "Выкл · зарядка до 100%",
                        fontSize = 10,
                        color = "on_surface_variant",
                    }),
                }),
            }),
            ui.toggle({
                checked = s.isConservation,
                onChange = "onBatToggle",
            }),
        }),
    })
end

local function buildKvRow(k, v, vColor)
    return ui.row({ justify = "space_between", align = "center", gap = 8 }, {
        ui.label({ text = k, fontSize = 11, color = "on_surface_variant" }),
        ui.label({ text = v, fontSize = 11, fontWeight = "semibold", color = vColor or "on_surface" }),
    })
end

local function buildRingMetric(title, valueText, subText, progress, fillColor)
    return ui.column({
        fill = "surface_container",
        border = CARD_BORDER,
        borderWidth = 1,
        radius = 12,
        paddingH = 10,
        paddingV = 10,
        gap = 6,
        align = "center",
        flexGrow = 1,
    }, {
        ui.label({ text = title, fontSize = 11, fontWeight = "bold", color = "on_surface_variant" }),
        ui.ring({
            progress = clamp(progress or 0.0, 0.0, 1.0),
            fill = fillColor or "primary",
            track = "surface_container_highest",
            thickness = 5,
            width = 50,
            height = 50,
        }),
        ui.label({ text = valueText, fontSize = 14, fontWeight = "bold", color = "on_surface" }),
        ui.label({ text = subText, fontSize = 10, color = "on_surface_variant" }),
    })
end

local function buildMonitorTab(s)
    local cpuRingProg = s.cpuTemp and clamp((s.cpuTemp - 25.0) / 75.0, 0.05, 1.0) or 0.0
    local cpuVal = s.cpuTemp and (tostring(s.cpuTemp) .. "°C") or "--°"
    local cpuSub = string.format(
        "%s · %s",
        s.cpuPct and (tostring(s.cpuPct) .. "%") or "--%",
        s.pkgWatts and string.format("%.0fW", s.pkgWatts) or "--W"
    )

    local gpuRingProg = 0.0
    local gpuVal = "D3cold"
    local gpuSub = "~0 W"
    local gpuRingColor = "on_surface_variant"
    if s.dgpuActive and s.onAc and s.gpu then
        gpuVal = string.format("%d°C", s.gpu.temp)
        gpuRingColor = tempColor(s.gpu.temp) == "on_surface" and "tertiary" or tempColor(s.gpu.temp)
        if s.gpu.vramUsed and s.gpu.vramTotal and s.gpu.vramTotal > 0 then
            gpuRingProg = clamp(s.gpu.vramUsed / s.gpu.vramTotal, 0.05, 1.0)
            gpuSub = string.format("VRAM %d%%", math.floor(gpuRingProg * 100 + 0.5))
        else
            gpuRingProg = clamp((s.gpu.temp - 25.0) / 70.0, 0.05, 1.0)
            gpuSub = string.format("%d%% · %.0fW", s.gpu.util, s.gpu.watts or 0)
        end
    elseif s.dgpuActive and not s.onAc then
        gpuVal = s.dgpuState
        gpuSub = "NVML off"
        gpuRingProg = 0.25
        gpuRingColor = "tertiary"
    end

    local mem = s.mem
    local ramProg = mem and mem.ratio or 0.0
    local ramVal = mem and string.format("%d%%", math.floor(ramProg * 100 + 0.5)) or "--%"
    local ramSub = mem and string.format("%.1f/%.0fG", mem.usedGib, mem.totalGib) or "--"

    local ringsRow = ui.row({ gap = 8 }, {
        buildRingMetric("CPU", cpuVal, cpuSub, cpuRingProg, tempColor(s.cpuTemp) == "on_surface" and "primary" or tempColor(s.cpuTemp)),
        buildRingMetric("RTX 5060", gpuVal, gpuSub, gpuRingProg, gpuRingColor),
        buildRingMetric("RAM", ramVal, ramSub, ramProg, ramProg >= 0.85 and "error" or "secondary"),
    })

    local hasGpuSeries = s.dgpuActive and s.onAc and s.gpu ~= nil
    local g1 = paddedHist(histCpuTemp, cpuRingProg)
    local g2
    local g2Label
    if hasGpuSeries then
        local gCur = clamp((s.gpu.temp - 25.0) / 75.0, 0.0, 1.0)
        g2 = paddedHist(histGpuTemp, gCur)
        g2Label = "● GPU °C"
    else
        local wCur = s.pkgWatts and clamp(s.pkgWatts / 120.0, 0.0, 1.0) or 0.0
        g2 = paddedHist(histCpuWatts, wCur)
        g2Label = "● CPU Вт"
    end

    local graphCard = ui.column({
        fill = "surface_container",
        border = CARD_BORDER,
        borderWidth = 1,
        radius = 12,
        paddingH = 12,
        paddingV = 10,
        gap = 6,
    }, {
        ui.row({ justify = "space_between", align = "center" }, {
            ui.label({ text = "Динамика (пока открыто)", fontSize = 11, fontWeight = "bold", color = "on_surface_variant" }),
            ui.row({ gap = 8, align = "center" }, {
                ui.label({ text = "● CPU °C", fontSize = 10, fontWeight = "semibold", color = "primary" }),
                ui.label({ text = g2Label, fontSize = 10, fontWeight = "semibold", color = "tertiary" }),
            }),
        }),
        ui.graph({
            values = g1,
            values2 = g2,
            color = "primary",
            color2 = "tertiary",
            lineWidth = 2,
            fillOpacity = 0.16,
            height = 68,
        }),
    })

    local detailRows = {
        buildKvRow(
            "CPU",
            string.format(
                "%s · %s · %s · Turbo %s",
                s.cpuPct and (tostring(s.cpuPct) .. "%") or "--%",
                cpuVal,
                s.pkgWatts and string.format("%.1f W", s.pkgWatts) or "-- W",
                s.turboOn and "ON" or "OFF"
            ),
            tempColor(s.cpuTemp)
        ),
        buildKvRow("Intel RAPL", s.raplStr),
        buildKvRow("WMI Лимиты", s.wmiStr, s.ec == "custom" and "primary" or "on_surface_variant"),
        buildKvRow(
            "Intel iGPU",
            string.format(
                "%s · %s%s%s",
                s.igpuPct and (tostring(s.igpuPct) .. "%") or "--%",
                s.igpuFreqStr,
                s.igpuWatts and string.format(" · %.1fW", s.igpuWatts) or "",
                s.igpuProfile and (" · " .. s.igpuProfile) or ""
            ),
            "on_surface_variant"
        ),
    }

    if not s.dgpuActive then
        table.insert(detailRows, buildKvRow("RTX 5060", s.dgpuState .. " (спит, ~0 Вт)", "on_surface_variant"))
    elseif not s.onAc then
        table.insert(detailRows, buildKvRow("RTX 5060", s.dgpuState .. " (батарея, NVML off)", "tertiary"))
    elseif s.gpu then
        table.insert(
            detailRows,
            buildKvRow(
                "RTX 5060",
                string.format(
                    "%d°C · %d%% · %s",
                    s.gpu.temp,
                    s.gpu.util,
                    s.gpu.watts and string.format("%.1f W", s.gpu.watts) or "N/A"
                ),
                tempColor(s.gpu.temp)
            )
        )
        if s.gpu.vramUsed and s.gpu.vramTotal and s.gpu.vramTotal > 0 then
            local vr = clamp(s.gpu.vramUsed / s.gpu.vramTotal, 0.0, 1.0)
            table.insert(
                detailRows,
                buildKvRow(
                    "VRAM",
                    string.format("%.1f / %.1f GiB (%d%%)", s.gpu.vramUsed / 1024.0, s.gpu.vramTotal / 1024.0, math.floor(vr * 100 + 0.5)),
                    vr >= 0.9 and "error" or "on_surface"
                )
            )
            table.insert(detailRows, ui.progress({ progress = vr, height = 4, radius = 2 }))
        end
    else
        table.insert(detailRows, buildKvRow("RTX 5060", s.dgpuState .. " (опрос...)", "on_surface_variant"))
    end

    if s.fanInfo then
        local f1 = s.fanInfo.f1 and tostring(math.floor(s.fanInfo.f1 + 0.5)) or "?"
        local f2 = s.fanInfo.f2 and tostring(math.floor(s.fanInfo.f2 + 0.5)) or "?"
        local fMode = s.fanInfo.manualTarget
                and (s.fanInfo.manualTarget == -1 and string.format("target %d/%d", s.fanInfo.t1 or 0, s.fanInfo.t2 or 0) or ("target " .. tostring(s.fanInfo.manualTarget)))
            or "auto"
        table.insert(detailRows, buildKvRow("Кулеры", string.format("%s / %s RPM · %s", f1, f2, fMode), s.fanInfo.manualTarget and "primary" or "on_surface"))
    end

    if mem then
        table.insert(
            detailRows,
            buildKvRow(
                "RAM / Swap",
                string.format("%.1f / %.1f GiB (%d%%) · Swap %.1fG", mem.usedGib, mem.totalGib, math.floor(mem.ratio * 100 + 0.5), mem.swapUsedGib)
            )
        )
        table.insert(detailRows, ui.progress({ progress = mem.ratio, height = 4, radius = 2 }))
    end

    local batDetail = string.format(
        "%s · %s%s",
        s.srcFull,
        s.cap and string.format("%d%%", math.floor(s.cap + 0.5)) or "--%",
        (s.batWatts and s.batWatts > 0.05) and string.format(" · %.1f W (%s)", s.batWatts, s.batStatus) or (" · " .. s.batStatus)
    )
    table.insert(detailRows, buildKvRow("Питание", batDetail, "on_surface_variant"))

    local tableCard = ui.column({
        fill = "surface_container",
        border = CARD_BORDER,
        borderWidth = 1,
        radius = 12,
        paddingH = 12,
        paddingV = 10,
        gap = 6,
    }, detailRows)

    return ui.column({ gap = 10 }, {
        ringsRow,
        graphCard,
        tableCard,
    })
end

-- ============================================================================
-- Main Render
-- ============================================================================

render = function()
    if not isOpen then
        return
    end
    local s = readSnapshot()

    local root = {
        buildHeader(s),
        buildSegmentedRow({
            { label = "Управление", value = "main", glyph = "sliders", onClick = "onTabMain" },
            { label = "Монитор", value = "monitor", glyph = "activity", onClick = "onTabMonitor" },
        }, activeTab, true, false),
    }

    if activeTab == "monitor" then
        table.insert(root, buildMonitorTab(s))
    else
        local cpuT = s.cpuTemp and (tostring(s.cpuTemp) .. "°") or "--°"
        local gpuT = (s.dgpuActive and s.onAc and s.gpu) and (tostring(s.gpu.temp) .. "°") or (s.dgpuActive and s.dgpuState or "D3cold")
        local ramP = s.mem and (tostring(math.floor(s.mem.ratio * 100 + 0.5)) .. "%") or "--%"
        local fanR = (s.fanInfo and s.fanInfo.f1) and (tostring(math.floor(s.fanInfo.f1 + 0.5)) .. " RPM") or "-- RPM"
        table.insert(
            root,
            ui.row({
                fill = "surface_container_low",
                border = CARD_BORDER,
                borderWidth = 1,
                radius = 10,
                paddingH = 12,
                paddingV = 7,
                justify = "space_between",
                align = "center",
            }, {
                ui.label({ text = "CPU " .. cpuT, fontSize = 11, fontWeight = "semibold", color = tempColor(s.cpuTemp) }),
                ui.label({ text = "GPU " .. gpuT, fontSize = 11, fontWeight = "semibold", color = (s.gpu and tempColor(s.gpu.temp)) or "on_surface_variant" }),
                ui.label({ text = "RAM " .. ramP, fontSize = 11, fontWeight = "semibold", color = "on_surface" }),
                ui.label({ text = fanR, fontSize = 11, color = "on_surface_variant" }),
            })
        )
        table.insert(root, buildTilesGrid(s))
        local fanCard = buildFanCard(s)
        if fanCard then
            table.insert(root, fanCard)
        end
        table.insert(root, buildSystemControlsCard(s))
    end

    if errorNote then
        table.insert(root, ui.label({ text = errorNote, fontSize = 11, color = "error" }))
    end

    panel.render(ui.column({ gap = 10, padding = 14 }, root))
end

-- ============================================================================
-- Lifecycle & Telemetry Ticks (0 wakeups when closed)
-- ============================================================================

local function setPanelTicks(enabled)
    if panel and panel.setWantsSecondTicks then
        panel.setWantsSecondTicks(enabled)
    elseif noctalia and noctalia.setWantsSecondTicks then
        noctalia.setWantsSecondTicks(enabled)
    end
end

local function refreshTelemetryTick()
    sampleCounters(true)
    gpuTick = gpuTick + 1
    pollNvidiaIfActiveOnAc(false)
    render()
end

local function scheduleFallbackTick(sid, delaySec)
    noctalia.runAsync("sleep " .. delaySec, function()
        if not isOpen or sid ~= openSession or nativeTicksWorking then
            return
        end
        refreshTelemetryTick()
        scheduleFallbackTick(sid, isOnAc() and "3" or "4")
    end)
end

function onOpen()
    isOpen = true
    openSession = openSession + 1
    local sid = openSession
    statusNote = nil
    errorNote = nil
    fanDraftRpm = nil
    gpuTick = 0
    lastGpuPollTick = -10
    gpuCooldownTicks = 4
    resetDeltas()
    sampleCounters(true)
    setPanelTicks(true)
    pollNvidiaIfActiveOnAc(true)
    render()
    scheduleFallbackTick(sid, "0.4")
end

function onClose()
    isOpen = false
    openSession = openSession + 1
    fanDraftRpm = nil
    setPanelTicks(false)
end

function update()
    if not isOpen then
        return
    end
    nativeTicksWorking = true
    openTicks = openTicks + 1
    local stride = isOnAc() and 3 or 4
    if openTicks > 1 and ((openTicks - 1) % stride ~= 0) then
        return
    end
    refreshTelemetryTick()
end

function onIpc(event, payload)
    if event == "set" and payload then
        local key = trim(tostring(payload))
        if key == "low" or key == "balanced" or key == "performance" then
            setOptimistic({ mode = key, clearTdp = true, clearFan = true }, 4500)
        elseif key == "game-cool" or key == "max" or key == "cpu-max" or key == "custom" then
            setOptimistic({ mode = "performance", tdp = key }, 4500)
        end
        if isOpen then
            render()
        end
    elseif event == "refresh" then
        clearOptimistic("mode")
        clearOptimistic("fan")
        fanDraftRpm = nil
        statusNote = nil
        if isOpen then
            pollNvidiaIfActiveOnAc(false)
            render()
        end
    end
end

-- ============================================================================
-- Control Callbacks
-- ============================================================================

function onTabMain()
    activeTab = "main"
    render()
end

function onTabMonitor()
    activeTab = "monitor"
    render()
end

function onModeLow()
    runCmd("loq-power mode low", "Переключаю на Low...", { mode = "low", clearTdp = true, clearFan = true }, true, "mode")
end

function onModeBalanced()
    runCmd("loq-power mode balanced", "Переключаю на Balanced...", { mode = "balanced", clearTdp = true, clearFan = true }, true, "mode")
end

function onModePerf()
    runCmd("loq-power mode performance", "Переключаю на Performance...", { mode = "performance", clearTdp = true, clearFan = true }, true, "mode")
end

function onTdpGameCool()
    runCmd("loq-power tdp apply game-cool", "Применяю game-cool...", { mode = "performance", tdp = "game-cool" }, false, "mode")
end

function onTdpMax()
    runCmd("loq-power tdp apply max", "Применяю max...", { mode = "performance", tdp = "max" }, false, "mode")
end

function onTdpCpuMax()
    runCmd("loq-power tdp apply cpu-max", "Применяю cpu-max...", { mode = "performance", tdp = "cpu-max" }, false, "mode")
end

function onUiAuto()
    runCmd("loq-power ui auto", "Экран: Auto...", { ui = "auto" }, false, "ui")
end

function onUiLow()
    runCmd("loq-power ui low", "Экран: 60Hz...", { ui = "low" }, false, "ui")
end

function onUiFull()
    runCmd("loq-power ui full", "Экран: 144Hz...", { ui = "full" }, false, "ui")
end

function onBatToggle(checked)
    if checked then
        runCmd("loq-power battery conservation", "Заряд: 80% Eco...", { batEco = true }, false, "bat")
    else
        runCmd("loq-power battery full", "Заряд: 100% Full...", { batEco = false }, false, "bat")
    end
end

-- Fan 100 RPM Precision Controls
local function commitFanRpm(rpm)
    local step = (lastFanInfo and lastFanInfo.step) or FAN_DEFAULT_STEP
    local target = clamp(roundStep(rpm, step), FAN_MIN_RPM, FAN_MAX_RPM)
    fanDraftRpm = nil
    runCmd(
        "loq-power fan " .. tostring(target),
        string.format("Кулеры: %d RPM...", target),
        { fan = target },
        false,
        "fan"
    )
end

function onFanAuto()
    fanStepSeq = fanStepSeq + 1
    fanDraftRpm = nil
    runCmd("loq-power fan auto", "Кулеры: Auto (EC)...", { clearFan = true }, false, "fan")
end

function onFanSliderChange(val)
    local num = tonumber(val)
    if not num then
        return
    end
    local step = (lastFanInfo and lastFanInfo.step) or FAN_DEFAULT_STEP
    fanDraftRpm = clamp(roundStep(num, step), FAN_MIN_RPM, FAN_MAX_RPM)
    render()
end

function onFanSliderCommit(val)
    fanStepSeq = fanStepSeq + 1
    local num = tonumber(val) or fanDraftRpm
    if not num then
        return
    end
    commitFanRpm(num)
end

local function stepFan(delta)
    local step = (lastFanInfo and lastFanInfo.step) or FAN_DEFAULT_STEP
    local base = effectiveFanRpm(lastFanInfo)
    local nextRpm = clamp(roundStep(base + delta, step), FAN_MIN_RPM, FAN_MAX_RPM)
    fanDraftRpm = nextRpm
    fanStepSeq = fanStepSeq + 1
    local myStep = fanStepSeq
    local mySession = openSession
    render()
    -- 280ms debounce: rapid +/- taps show 0ms preview and execute loq-power fan only once
    noctalia.runAsync("sleep 0.28", function()
        if not isOpen or mySession ~= openSession or myStep ~= fanStepSeq then
            return
        end
        commitFanRpm(nextRpm)
    end)
end

function onFanStepDown()
    local step = (lastFanInfo and lastFanInfo.step) or FAN_DEFAULT_STEP
    stepFan(-step)
end

function onFanStepUp()
    local step = (lastFanInfo and lastFanInfo.step) or FAN_DEFAULT_STEP
    stepFan(step)
end
