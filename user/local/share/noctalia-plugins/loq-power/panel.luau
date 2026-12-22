--!nonstrict
-- LOQ Power & Telemetry Interactive Popup Panel for Noctalia (v2.1)
-- Three-tab Quick-Settings design:
--   - "Управление": compact live status strip, Stock EC + dynamic Custom TDP preset tiles,
--                   active WMI power & thermal limits strip, 100 RPM fan slider + Auto,
--                   display refresh selector, and 80% Eco battery conservation toggle.
--   - "Тюнинг":     real-time Lenovo WMI sliders (CPU PL1/PL2/CL/Temp, GPU cTGP/PPAB/Temp),
--                   nvidia-powerd toggle, and custom preset creator/editor/deleter (+ Fn+Q bind).
--   - "Монитор":    3 circular gauges (ui.ring), live dual-series history graph (ui.graph),
--                   and full RTD3-safe hardware telemetry table (RAPL, WMI power & temps, iGPU, RTX 5060, fans, RAM/Swap).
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
local MAX_PRESET_SLOTS = 15
local CARD_BORDER = "outline_variant/0.55"

local WMI_SPECS = {
    {
        key = "pl1",
        attr = "ppt_pl1_spl",
        flag = "--pl1",
        label = "PL1 (длительный)",
        unit = "W",
        group = "cpu",
        minDef = 50,
        maxDef = 85,
        defVal = 55,
        step = 1,
        btnStep = 5,
    },
    {
        key = "pl2",
        attr = "ppt_pl2_sppt",
        flag = "--pl2",
        label = "PL2 (короткий)",
        unit = "W",
        group = "cpu",
        minDef = 60,
        maxDef = 157,
        defVal = 125,
        step = 1,
        btnStep = 5,
    },
    {
        key = "cl",
        attr = "ppt_cpu_cl",
        flag = "--cl",
        label = "Cross-Load (с GPU)",
        unit = "W",
        group = "cpu",
        minDef = 20,
        maxDef = 70,
        defVal = 50,
        step = 1,
        btnStep = 5,
    },
    {
        key = "tau",
        attr = "ppt_pl1_tau",
        flag = "--tau",
        label = "Буст PL2 (Tau)",
        unit = "с",
        group = "cpu",
        minDef = 20,
        maxDef = 160,
        defVal = 56,
        step = 1,
        btnStep = 4,
    },
    {
        key = "cpu_temp",
        attr = "cpu_temp",
        flag = "--cpu-temp",
        label = "Макс. темп. CPU",
        unit = "°C",
        group = "cpu",
        minDef = 85,
        maxDef = 100,
        defVal = 97,
        step = 1,
        btnStep = 1,
    },
    {
        key = "gpu",
        attr = "gpu_nv_ctgp",
        flag = "--gpu",
        label = "GPU cTGP (база)",
        unit = "W",
        group = "gpu",
        minDef = 45,
        maxDef = 100,
        defVal = 55,
        step = 1,
        btnStep = 5,
    },
    {
        key = "ppab",
        attr = "gpu_nv_ppab",
        flag = "--ppab",
        label = "Dynamic Boost (PPAB)",
        unit = "W",
        group = "gpu",
        minDef = 10,
        maxDef = 15,
        defVal = 15,
        step = 1,
        btnStep = 1,
    },
    {
        key = "gpu_temp",
        attr = "gpu_temp",
        flag = "--gpu-temp",
        label = "Макс. темп. GPU",
        unit = "°C",
        group = "gpu",
        minDef = 75,
        maxDef = 87,
        defVal = 87,
        step = 1,
        btnStep = 1,
    },
}

local WMI_SPEC_BY_KEY = {}
for _, spec in ipairs(WMI_SPECS) do
    WMI_SPEC_BY_KEY[spec.key] = spec
end

local BUILTIN_PRESETS_ORDER = { "game-cool", "max", "cpu-max" }
local BUILTIN_PRESETS = {
    ["game-cool"] = {
        label = "Game-Cool",
        glyph = "device-gamepad-2",
        wmi = { pl1 = 55, pl2 = 85, cl = 45, tau = 56, cpu_temp = 97, gpu = 95, ppab = 15, gpu_temp = 87 },
        powerd = true,
    },
    ["max"] = {
        label = "Max",
        glyph = "rocket",
        wmi = { pl1 = 85, pl2 = 157, cl = 65, tau = 56, cpu_temp = 97, gpu = 100, ppab = 15, gpu_temp = 87 },
        powerd = true,
    },
    ["cpu-max"] = {
        label = "CPU-Max",
        glyph = "cpu",
        wmi = { pl1 = 85, pl2 = 145, cl = 70, tau = 56, cpu_temp = 97, gpu = 50, ppab = 10, gpu_temp = 87 },
        powerd = false,
    },
}

local RESERVED_PRESET_NAMES = {
    stock = true,
    custom = true,
    low = true,
    balanced = true,
    performance = true,
    auto = true,
    default = true,
    list = true,
    apply = true,
    set = true,
    save = true,
    delete = true,
    rapl = true,
}

-- Runtime state
local isOpen = false
local coretempPath = nil
local fanHwmonDir = nil
local igpuDir = nil
local ecProfilePath = nil
local wmiBoundsCache = nil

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
local activeTab = "main" -- "main" | "tune" | "monitor"
local fanDraftRpm = nil
local fanStepSeq = 0
local lastFanInfo = nil
local lastSnapshot = nil

-- Live WMI tuner & preset editor state
local wmiDrafts = {}
local wmiStepSeq = {}
local optWmi = {}
local optPowerd = nil
local presetNameDraft = ""
local presetNameTouched = false
local presetInputRev = 0
local renderedPresets = {}

-- Keyboard navigation state
local kbActive = false
local kbMainRow = 1
local kbMainCol = 1
local kbTuneIdx = 1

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

-- ============================================================================
-- Helpers & Lightweight Pure-Luau JSON Decoder
-- ============================================================================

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

local function parseJson(str)
    if type(str) ~= "string" or str == "" then
        return nil
    end
    local pos = 1
    local len = #str

    local function skipWs()
        while pos <= len do
            local b = string.byte(str, pos)
            if b == 32 or b == 9 or b == 10 or b == 13 then
                pos = pos + 1
            else
                break
            end
        end
    end

    local parseValue

    local function parseString()
        pos = pos + 1 -- skip opening "
        local out = {}
        while pos <= len do
            local c = string.sub(str, pos, pos)
            if c == '"' then
                pos = pos + 1
                return table.concat(out)
            elseif c == "\\" then
                pos = pos + 1
                local esc = string.sub(str, pos, pos)
                if esc == '"' or esc == "\\" or esc == "/" then
                    table.insert(out, esc)
                    pos = pos + 1
                elseif esc == "n" then
                    table.insert(out, "\n")
                    pos = pos + 1
                elseif esc == "r" then
                    table.insert(out, "\r")
                    pos = pos + 1
                elseif esc == "t" then
                    table.insert(out, "\t")
                    pos = pos + 1
                elseif esc == "b" then
                    table.insert(out, "\b")
                    pos = pos + 1
                elseif esc == "f" then
                    table.insert(out, "\f")
                    pos = pos + 1
                elseif esc == "u" then
                    local hex = string.sub(str, pos + 1, pos + 4)
                    local cp = tonumber(hex, 16)
                    if cp and cp < 128 then
                        table.insert(out, string.char(cp))
                    elseif cp == 0x00B0 then
                        table.insert(out, "°")
                    else
                        table.insert(out, "?")
                    end
                    pos = pos + 5
                else
                    pos = pos + 1
                end
            else
                table.insert(out, c)
                pos = pos + 1
            end
        end
        return nil
    end

    local function parseNumber()
        local numStr = str:match("^%-?%d+%.?%d*[eE]?[%+%-]?%d*", pos)
        if not numStr or numStr == "" then
            return nil
        end
        pos = pos + #numStr
        return tonumber(numStr)
    end

    local function parseArray()
        pos = pos + 1 -- skip [
        local arr = {}
        skipWs()
        if string.sub(str, pos, pos) == "]" then
            pos = pos + 1
            return arr
        end
        while pos <= len do
            skipWs()
            local val = parseValue()
            table.insert(arr, val)
            skipWs()
            local c = string.sub(str, pos, pos)
            if c == "," then
                pos = pos + 1
            elseif c == "]" then
                pos = pos + 1
                return arr
            else
                return nil
            end
        end
        return nil
    end

    local function parseObject()
        pos = pos + 1 -- skip {
        local obj = {}
        skipWs()
        if string.sub(str, pos, pos) == "}" then
            pos = pos + 1
            return obj
        end
        while pos <= len do
            skipWs()
            if string.sub(str, pos, pos) ~= '"' then
                return nil
            end
            local k = parseString()
            if k == nil then
                return nil
            end
            skipWs()
            if string.sub(str, pos, pos) ~= ":" then
                return nil
            end
            pos = pos + 1
            skipWs()
            obj[k] = parseValue()
            skipWs()
            local c = string.sub(str, pos, pos)
            if c == "," then
                pos = pos + 1
            elseif c == "}" then
                pos = pos + 1
                return obj
            else
                return nil
            end
        end
        return nil
    end

    parseValue = function()
        skipWs()
        if pos > len then
            return nil
        end
        local c = string.sub(str, pos, pos)
        if c == "{" then
            return parseObject()
        elseif c == "[" then
            return parseArray()
        elseif c == '"' then
            return parseString()
        elseif c == "t" and string.sub(str, pos, pos + 3) == "true" then
            pos = pos + 4
            return true
        elseif c == "f" and string.sub(str, pos, pos + 4) == "false" then
            pos = pos + 5
            return false
        elseif c == "n" and string.sub(str, pos, pos + 3) == "null" then
            pos = pos + 4
            return nil
        else
            return parseNumber()
        end
    end

    local ok, res = pcall(parseValue)
    if ok then
        return res
    end
    return nil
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

local function loadWmiBounds()
    if wmiBoundsCache ~= nil then
        return wmiBoundsCache
    end
    local bounds = {}
    local anyExists = false
    for _, spec in ipairs(WMI_SPECS) do
        local base = WMI_DIR .. "/" .. spec.attr
        local minV = readNum(base .. "/min_value")
        local maxV = readNum(base .. "/max_value")
        local defV = readNum(base .. "/default_value")
        local curV = readNum(base .. "/current_value")
        local exists = (curV ~= nil) or (minV ~= nil and maxV ~= nil)
        if exists then
            anyExists = true
        end
        bounds[spec.key] = {
            exists = exists,
            min = minV and math.floor(minV + 0.5) or spec.minDef,
            max = maxV and math.floor(maxV + 0.5) or spec.maxDef,
            def = defV and math.floor(defV + 0.5) or spec.defVal,
        }
    end
    wmiBoundsCache = {
        available = anyExists,
        bounds = bounds,
    }
    return wmiBoundsCache
end

local function readWmiInfo(ec, nowMs)
    local meta = loadWmiBounds()
    local values = {}
    for _, spec in ipairs(WMI_SPECS) do
        local b = meta.bounds[spec.key]
        local cur = readNum(WMI_DIR .. "/" .. spec.attr .. "/current_value")
        local val = cur and math.floor(cur + 0.5) or b.def
        local opt = optWmi[spec.key]
        if opt then
            if nowMs < opt.untilMs then
                val = opt.value
            else
                optWmi[spec.key] = nil
            end
        end
        values[spec.key] = val
    end

    local pl1 = values.pl1
    local pl2 = values.pl2
    local cl = values.cl
    local tau = values.tau
    local gpu = values.gpu
    local ppab = values.ppab
    local cpuTempLim = values.cpu_temp
    local gpuTempLim = values.gpu_temp
    local cpuTempDef = meta.bounds.cpu_temp.def
    local gpuTempDef = meta.bounds.gpu_temp.def

    local gpuWmi = ppab and string.format("%d+%dW", gpu or 0, ppab) or string.format("%dW", gpu or 0)
    local powerStr
    local tempStr
    local tempCustomLowered = false

    if ec == "custom" then
        local tauPart = tau and string.format(", %dс", tau) or ""
        powerStr = string.format("CPU %d/%dW (CL %dW%s) · GPU %s", pl1 or 0, pl2 or 0, cl or 0, tauPart, gpuWmi)
        tempStr = string.format("CPU %d°C · GPU %d°C", cpuTempLim or cpuTempDef, gpuTempLim or gpuTempDef)
        tempCustomLowered = (cpuTempLim and cpuTempLim < cpuTempDef) or (gpuTempLim and gpuTempLim < gpuTempDef)
    else
        powerStr = string.format("Сток EC (%s)", ec ~= "" and ec or "N/A")
        if meta.available then
            tempStr = string.format("Сток EC (в custom: %d° / %d°C)", cpuTempLim or cpuTempDef, gpuTempLim or gpuTempDef)
        else
            tempStr = "N/A"
        end
    end

    return {
        available = meta.available,
        bounds = meta.bounds,
        values = values,
        powerStr = powerStr,
        tempStr = tempStr,
        tempCustomLowered = tempCustomLowered,
    }
end

local function isValidPresetName(raw)
    local name = trim(raw):lower()
    if name == "" or #name > 20 then
        return false, name
    end
    if RESERVED_PRESET_NAMES[name] then
        return false, name
    end
    if not name:match("^[a-z0-9][a-z0-9_%-]*$") then
        return false, name
    end
    return true, name
end

local function buildPresetsList(cfgObj)
    local list = {}
    local byName = {}
    local customMap = (type(cfgObj) == "table" and type(cfgObj.custom_presets) == "table") and cfgObj.custom_presets or {}

    for _, name in ipairs(BUILTIN_PRESETS_ORDER) do
        local base = BUILTIN_PRESETS[name]
        local ov = type(customMap[name]) == "table" and customMap[name] or nil
        local wmi = {}
        for k, v in pairs(base.wmi) do
            wmi[k] = v
        end
        local powerd = base.powerd
        local overridden = false
        if ov and type(ov.wmi) == "table" then
            overridden = true
            for k, v in pairs(ov.wmi) do
                if type(v) == "number" then
                    wmi[k] = math.floor(v + 0.5)
                end
            end
            if type(ov.powerd) == "boolean" then
                powerd = ov.powerd
            end
        end
        local item = {
            name = name,
            label = base.label,
            glyph = base.glyph,
            wmi = wmi,
            powerd = powerd,
            builtin = true,
            overridden = overridden,
        }
        table.insert(list, item)
        byName[name] = item
    end

    local userNames = {}
    for name, entry in pairs(customMap) do
        if type(name) == "string" and not BUILTIN_PRESETS[name] and type(entry) == "table" and type(entry.wmi) == "table" then
            local ok = isValidPresetName(name)
            if ok then
                table.insert(userNames, name)
            end
        end
    end
    table.sort(userNames)

    for _, name in ipairs(userNames) do
        if #list >= MAX_PRESET_SLOTS then
            break
        end
        local entry = customMap[name]
        local wmi = {}
        for k, v in pairs(entry.wmi) do
            if type(v) == "number" then
                wmi[k] = math.floor(v + 0.5)
            end
        end
        local item = {
            name = name,
            label = name,
            glyph = "adjustments",
            wmi = wmi,
            powerd = (type(entry.powerd) == "boolean") and entry.powerd or ((wmi.gpu or 0) > 45),
            builtin = false,
            overridden = false,
        }
        table.insert(list, item)
        byName[name] = item
    end

    return list, byName
end

local function formatPresetTileSub(p, bounds)
    local w = p.wmi or {}
    local pl1 = w.pl1 or 55
    local pl2 = w.pl2 or 125
    local gpu = w.gpu or 55
    local ppab = w.ppab
    local ct = w.cpu_temp
    local gt = w.gpu_temp
    local ctDef = (bounds and bounds.cpu_temp and bounds.cpu_temp.def) or 97
    local gtDef = (bounds and bounds.gpu_temp and bounds.gpu_temp.def) or 87
    local customTemps = (ct and ct ~= ctDef) or (gt and gt ~= gtDef)
    if customTemps then
        return string.format("%d/%dW · %d°/%d°", pl1, pl2, ct or ctDef, gt or gtDef)
    end
    if ppab then
        return string.format("%d/%dW · %d+%d", pl1, pl2, gpu, ppab)
    end
    return string.format("%d/%dW · GPU %d", pl1, pl2, gpu)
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
    if not scope or scope == "all" or scope == "wmi" then
        optWmi = {}
    end
    if not scope or scope == "all" or scope == "powerd" then
        optPowerd = nil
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
    if patch.wmi ~= nil then
        for k, v in pairs(patch.wmi) do
            optWmi[k] = { value = v, untilMs = untilMs }
        end
    end
    if patch.powerd ~= nil then
        optPowerd = { value = patch.powerd, untilMs = untilMs }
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
        return tdp, "adjustments", "tertiary"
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

    local stateObj = parseJson(noctalia.readFile(STATE_FILE) or "") or {}
    local cfgObj = parseJson(noctalia.readFile(CONFIG_FILE) or "") or {}

    local ec = readSys(findEcProfilePath())
    local stateMode = type(stateObj.mode) == "string" and stateObj.mode or nil
    local ecMode = EC_TO_MODE[ec]
    local mode
    if ec == "custom" then
        mode = stateMode or "performance"
    elseif not onAc and stateMode == "performance" and ec == "balanced" then
        mode = "performance"
    else
        mode = ecMode or stateMode or (onAc and "balanced" or "low")
    end
    local stateTdp = type(stateObj.tdp) == "string" and stateObj.tdp or nil
    local tdp = (ec == "custom") and (stateTdp or "custom") or nil
    local fnqTdp = type(cfgObj.fnq_custom_tdp) == "string" and cfgObj.fnq_custom_tdp or "game-cool"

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

    local effectiveEc = ec
    if optTdp and nowMs < optTdp.untilMs then
        effectiveEc = optTdp.value and "custom" or (mode == "low" and "low-power" or mode)
    end

    -- Presets (built-in + custom_presets from config.json)
    local presets, presetsByName = buildPresetsList(cfgObj)

    -- CPU & RAPL & WMI
    local cpuTemp = readCpuTempC()
    local turboOn = readSys(NO_TURBO) == "0"
    local pl1Uw = readNum(RAPL_PL1)
    local pl2Uw = readNum(RAPL_PL2)
    local raplStr = (pl1Uw and pl2Uw)
            and string.format("%d/%d W", math.floor(pl1Uw / 1000000 + 0.5), math.floor(pl2Uw / 1000000 + 0.5))
        or "N/A"
    local wmi = readWmiInfo(effectiveEc, nowMs)

    -- nvidia-powerd state (zero-fork from state.json + optimistic override)
    local powerdOn
    if type(stateObj.powerd) == "boolean" then
        powerdOn = stateObj.powerd
    elseif tdp and presetsByName[tdp] then
        powerdOn = presetsByName[tdp].powerd and onAc
    else
        powerdOn = (mode == "performance") and onAc
    end
    if optPowerd then
        if nowMs < optPowerd.untilMs then
            powerdOn = optPowerd.value
        else
            optPowerd = nil
        end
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
    local fanInfo = readFanInfo(effectiveEc)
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

    local snap = {
        onAc = onAc,
        srcShort = srcShort,
        srcFull = srcFull,
        ec = effectiveEc,
        mode = mode,
        tdp = tdp,
        fnqTdp = fnqTdp,
        presets = presets,
        presetsByName = presetsByName,
        cpuTemp = cpuTemp,
        cpuPct = lastCpuPct,
        pkgWatts = lastPkgWatts,
        turboOn = turboOn,
        raplStr = raplStr,
        wmi = wmi,
        powerdOn = powerdOn,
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
    lastSnapshot = snap
    renderedPresets = presets
    return snap
end

-- ============================================================================
-- UI Building Blocks
-- ============================================================================

local function buildSegmentedRow(items, activeVal, compact, inRow, equalWidth)
    local padV = compact and 5 or 7
    local padH = (equalWidth == false) and 10 or 6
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
            paddingH = padH,
            paddingV = padV,
            gap = 5,
            align = "center",
            justify = "center",
            onClick = item.onClick,
        }
        if equalWidth ~= false then
            segProps.flexGrow = 1
        end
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

    return ui.row({ justify = "space_between", align = "center", gap = 8 }, {
        ui.row({ gap = 7, align = "center" }, {
            ui.row({
                fill = "primary/0.16",
                radius = 9,
                paddingH = 7,
                paddingV = 7,
                align = "center",
                justify = "center",
            }, {
                ui.glyph({ name = badgeGlyph, color = badgeColor, size = 16 }),
            }),
            ui.column({ gap = 1 }, {
                ui.row({ gap = 5, align = "center" }, {
                    ui.label({ text = "LOQ", fontSize = 14, fontWeight = "bold", color = "on_surface" }),
                    ui.row({
                        fill = "surface_container_high",
                        radius = 999,
                        paddingH = 6,
                        paddingV = 1,
                        align = "center",
                    }, {
                        ui.label({ text = badgeText, fontSize = 10, fontWeight = "semibold", color = badgeColor }),
                    }),
                }),
                ui.label({
                    text = statusNote or ("EC: " .. (s.ec ~= "" and s.ec or "N/A")),
                    fontSize = 10,
                    color = statusNote and "tertiary" or "on_surface_variant",
                }),
            }),
        }),
        buildSegmentedRow({
            { label = "Управление", value = "main", glyph = "settings", onClick = "onTabMain" },
            { label = "Тюнинг", value = "tune", glyph = "adjustments-horizontal", onClick = "onTabTune" },
            { label = "Монитор", value = "monitor", glyph = "activity", onClick = "onTabMonitor" },
        }, activeTab, true, false, false),
        ui.row({
            fill = "surface_container",
            border = CARD_BORDER,
            borderWidth = 1,
            radius = 999,
            paddingH = 8,
            paddingV = 5,
            gap = 4,
            align = "center",
        }, {
            ui.glyph({
                name = s.onAc and "bolt" or "battery",
                color = s.onAc and "primary" or "tertiary",
                size = 12,
            }),
            ui.label({ text = batPillText, fontSize = 10, fontWeight = "semibold", color = "on_surface" }),
        }),
    })
end

local function mainFocusLayout(s)
    local presetRows = math.max(1, math.ceil(#s.presets / 3))
    local hasFan = (s.fanInfo ~= nil and s.fanInfo.writable == true)
    local fanRow = hasFan and (2 + presetRows) or nil
    local uiRow = (fanRow or (1 + presetRows)) + 1
    local batRow = uiRow + 1
    return {
        presetRows = presetRows,
        fanRow = fanRow,
        uiRow = uiRow,
        batRow = batRow,
        totalRows = batRow,
    }
end

local function mainRowColCount(s, row)
    if row == 1 then
        return 3
    end
    local pStart = (row - 2) * 3 + 1
    if pStart >= 1 and pStart <= #s.presets then
        return math.min(3, #s.presets - pStart + 1)
    end
    return 1
end

local function syncMainFocusToActive(s)
    if s.tdp and s.tdp ~= "custom" then
        for i, p in ipairs(s.presets) do
            if p.name == s.tdp then
                kbMainRow = 2 + math.floor((i - 1) / 3)
                kbMainCol = ((i - 1) % 3) + 1
                return
            end
        end
    end
    kbMainRow = 1
    if s.mode == "low" then
        kbMainCol = 1
    elseif s.mode == "performance" then
        kbMainCol = 3
    else
        kbMainCol = 2
    end
end

local function getTuneFocusItems(s)
    local items = {}
    if s.wmi and s.wmi.available then
        for _, spec in ipairs(WMI_SPECS) do
            if s.wmi.bounds[spec.key] and s.wmi.bounds[spec.key].exists then
                table.insert(items, spec.key)
            end
        end
        table.insert(items, "powerd")
    end
    return items
end

local function buildProfileTile(glyph, title, sub, active, onClickFn, focused)
    local fg = active and "on_primary" or "on_surface"
    local subFg = active and "on_primary" or "on_surface_variant"
    local borderCol = active and "primary" or CARD_BORDER
    local borderW = 1
    if focused then
        borderCol = active and "on_surface" or "primary"
        borderW = 2
    end
    return ui.column({
        fill = active and "primary" or "surface_container",
        border = borderCol,
        borderWidth = borderW,
        radius = 10,
        paddingH = 9,
        paddingV = 8,
        gap = 3,
        flexGrow = 1,
        onClick = onClickFn,
    }, {
        ui.row({ gap = 5, align = "center" }, {
            ui.glyph({ name = glyph, color = fg, size = 14 }),
            ui.label({ text = title, fontSize = 11, fontWeight = "bold", color = fg }),
        }),
        ui.label({ text = sub, fontSize = 9, color = subFg }),
    })
end

local function buildTilesGrid(s)
    local function isTileFocused(r, c)
        return kbActive and activeTab == "main" and kbMainRow == r and kbMainCol == c
    end

    local rows = {
        ui.row({ gap = 6 }, {
            buildProfileTile("leaf", "Low", "12/20W · E-core", (s.mode == "low" and not s.tdp), "onModeLow", isTileFocused(1, 1)),
            buildProfileTile("bolt", "Balanced", "Сток · 144Hz", (s.mode == "balanced" and not s.tdp), "onModeBalanced", isTileFocused(1, 2)),
            buildProfileTile("flame", "Perf", "Турбо · powerd", (s.mode == "performance" and not s.tdp), "onModePerf", isTileFocused(1, 3)),
        }),
    }

    local count = #s.presets
    local idx = 1
    local rowNum = 2
    while idx <= count do
        local rowTiles = {}
        for j = 0, 2 do
            local pIdx = idx + j
            if pIdx <= count then
                local p = s.presets[pIdx]
                local title = (p.name == s.fnqTdp and not p.builtin) and ("★ " .. p.label) or p.label
                local sub = formatPresetTileSub(p, s.wmi.bounds)
                table.insert(
                    rowTiles,
                    buildProfileTile(
                        p.glyph,
                        title,
                        sub,
                        (s.tdp == p.name),
                        "onPresetApply" .. tostring(pIdx),
                        isTileFocused(rowNum, j + 1)
                    )
                )
            end
        end
        table.insert(rows, ui.row({ gap = 6 }, rowTiles))
        idx = idx + 3
        rowNum = rowNum + 1
    end

    if s.wmi.available then
        local isCustom = (s.ec == "custom")
        local wmiHeader = isCustom and "WMI Custom активен" or ("Сток EC (" .. (s.ec ~= "" and s.ec or "N/A") .. ")")
        local powerLine = isCustom
                and s.wmi.powerStr
            or string.format("RAPL %s · Turbo %s · Fn+Q → %s", s.raplStr, s.turboOn and "ON" or "OFF", s.fnqTdp)
        local tempLine = isCustom
                and ("Лимит темп.: " .. s.wmi.tempStr)
            or string.format(
                "WMI темп. (в custom): CPU %d°C · GPU %d°C",
                s.wmi.values.cpu_temp or s.wmi.bounds.cpu_temp.def,
                s.wmi.values.gpu_temp or s.wmi.bounds.gpu_temp.def
            )
        local tempLineColor = "on_surface_variant"
        if isCustom then
            tempLineColor = s.wmi.tempCustomLowered and "tertiary" or "primary"
        end

        local btnRow = {
            ui.button({
                text = "Тюнинг",
                controlSize = "sm",
                variant = isCustom and "primary" or "secondary",
                onClick = "onTabTune",
            }),
        }
        if isCustom then
            table.insert(
                btnRow,
                ui.button({
                    text = "Сток",
                    controlSize = "sm",
                    variant = "secondary",
                    onClick = "onTdpStock",
                })
            )
        end

        table.insert(
            rows,
            ui.column({
                fill = "surface_container",
                border = (isCustom and s.wmi.tempCustomLowered) and "tertiary/0.55" or CARD_BORDER,
                borderWidth = 1,
                radius = 12,
                paddingH = 11,
                paddingV = 9,
                gap = 5,
                flexGrow = 1,
                justify = "space_between",
            }, {
                ui.row({ justify = "space_between", align = "center", gap = 6 }, {
                    ui.row({ gap = 5, align = "center" }, {
                        ui.glyph({
                            name = "adjustments-horizontal",
                            color = isCustom and "primary" or "on_surface_variant",
                            size = 14,
                        }),
                        ui.label({
                            text = wmiHeader,
                            fontSize = 11,
                            fontWeight = "bold",
                            color = isCustom and "primary" or "on_surface",
                        }),
                    }),
                    ui.row({ gap = 4, align = "center" }, btnRow),
                }),
                ui.label({
                    text = powerLine,
                    fontSize = 10,
                    fontWeight = "semibold",
                    color = "on_surface",
                }),
                ui.label({
                    text = tempLine,
                    fontSize = 10,
                    fontWeight = "semibold",
                    color = tempLineColor,
                }),
            })
        )
    end

    return ui.column({ gap = 7, flexGrow = 1 }, rows)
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

local function buildFanCard(s, focused)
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
        ui.row({ justify = "space_between", align = "center", gap = 4 }, {
            ui.row({ gap = 5, align = "center" }, {
                ui.glyph({ name = "wind", color = isManual and "primary" or "on_surface_variant", size = 14 }),
                ui.label({ text = "Кулеры", fontSize = 11, fontWeight = "bold", color = "on_surface" }),
                ui.label({
                    text = string.format("%s/%s", f1Str, f2Str),
                    fontSize = 10,
                    color = "on_surface_variant",
                }),
            }),
            ui.row({ gap = 5, align = "center" }, {
                ui.label({ text = targetLabel, fontSize = 10, fontWeight = "semibold", color = targetColor }),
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
        border = focused and "primary" or CARD_BORDER,
        borderWidth = focused and 2 or 1,
        radius = 12,
        paddingH = 11,
        paddingV = 8,
        gap = 5,
    }, children)
end

local function buildSystemControlsCard(s, uiFocused, batFocused)
    local uiRowProps = {
        justify = "space_between",
        align = "center",
        gap = 8,
        radius = 8,
        paddingH = 4,
        paddingV = 3,
    }
    if uiFocused then
        uiRowProps.fill = "primary/0.12"
        uiRowProps.border = "primary"
        uiRowProps.borderWidth = 1
    end

    local batRowProps = {
        justify = "space_between",
        align = "center",
        gap = 8,
        radius = 8,
        paddingH = 4,
        paddingV = 3,
    }
    if batFocused then
        batRowProps.fill = "primary/0.12"
        batRowProps.border = "primary"
        batRowProps.borderWidth = 1
    end

    return ui.column({
        fill = "surface_container",
        border = CARD_BORDER,
        borderWidth = 1,
        radius = 12,
        paddingH = 7,
        paddingV = 6,
        gap = 5,
        flexGrow = 1,
        justify = "space_between",
    }, {
        ui.row(uiRowProps, {
            ui.row({ gap = 6, align = "center" }, {
                ui.glyph({ name = "device-desktop", color = uiFocused and "primary" or "on_surface_variant", size = 15 }),
                ui.label({ text = "Экран", fontSize = 12, fontWeight = "semibold", color = "on_surface" }),
            }),
            buildSegmentedRow({
                { label = "Auto", value = "auto", onClick = "onUiAuto" },
                { label = "60Hz", value = "low", onClick = "onUiLow" },
                { label = "144Hz", value = "full", onClick = "onUiFull" },
            }, s.uiOv, true, true),
        }),
        ui.separator({ thickness = 1 }),
        ui.row(batRowProps, {
            ui.row({ gap = 6, align = "center" }, {
                ui.glyph({
                    name = s.isConservation and "battery-eco" or "battery-charging",
                    color = (s.isConservation or batFocused) and "primary" or "on_surface_variant",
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

-- ============================================================================
-- Real-time WMI Tuner & Custom Preset Manager Tab ("Тюнинг")
-- ============================================================================

local function effectiveWmiValue(s, key)
    local b = s.wmi.bounds[key]
    local raw = wmiDrafts[key]
    if raw == nil then
        raw = s.wmi.values[key]
    end
    if raw == nil then
        raw = b.def
    end
    return clamp(math.floor(raw + 0.5), b.min, b.max)
end

local function buildWmiSliderRow(s, spec, focused)
    local b = s.wmi.bounds[spec.key]
    if not b or not b.exists then
        return nil
    end
    local val = effectiveWmiValue(s, spec.key)
    local isDraft = (wmiDrafts[spec.key] ~= nil)
    local isTemp = (spec.unit == "°C")
    local valColor = "on_surface"
    if isDraft then
        valColor = "tertiary"
    elseif s.ec == "custom" then
        if isTemp and val < b.def then
            valColor = "tertiary"
        else
            valColor = "primary"
        end
    else
        valColor = "on_surface_variant"
    end

    local valText = string.format("%d %s%s", val, spec.unit, isDraft and "*" or "")
    local rangeText = string.format("(%d–%d)", b.min, b.max)

    local rowProps = {
        gap = 2,
        radius = 8,
        paddingH = 5,
        paddingV = 2,
    }
    if focused then
        rowProps.fill = "primary/0.12"
        rowProps.border = "primary"
        rowProps.borderWidth = 1
    end

    return ui.column(rowProps, {
        ui.row({ justify = "space_between", align = "center", gap = 4 }, {
            ui.label({ text = spec.label, fontSize = 11, fontWeight = "semibold", color = focused and "primary" or "on_surface" }),
            ui.row({ gap = 4, align = "center" }, {
                ui.label({ text = rangeText, fontSize = 9, color = "on_surface_variant" }),
                ui.label({ text = valText, fontSize = 11, fontWeight = "bold", color = valColor }),
            }),
        }),
        ui.row({ gap = 5, align = "center" }, {
            ui.button({
                text = "−",
                controlSize = "sm",
                variant = "secondary",
                onClick = "onWmiDown_" .. spec.key,
            }),
            ui.slider({
                min = b.min,
                max = b.max,
                step = spec.step,
                value = val,
                controlSize = "sm",
                flexGrow = 1,
                onChange = "onWmiSlide_" .. spec.key,
                onDragEnd = "onWmiCommit_" .. spec.key,
            }),
            ui.button({
                text = "+",
                controlSize = "sm",
                variant = "secondary",
                onClick = "onWmiUp_" .. spec.key,
            }),
        }),
    })
end

local function buildTuneTab(s)
    if not s.wmi.available then
        return ui.column({
            fill = "surface_container",
            border = CARD_BORDER,
            borderWidth = 1,
            radius = 12,
            padding = 14,
            gap = 6,
        }, {
            ui.label({ text = "Lenovo WMI недоступен", fontSize = 13, fontWeight = "bold", color = "error" }),
            ui.label({
                text = "Не найден /sys/class/firmware-attributes/lenovo-wmi-other-0/attributes",
                fontSize = 11,
                color = "on_surface_variant",
            }),
        })
    end

    -- 1. Live EC / Custom Status Strip
    local activeTitle = (s.ec == "custom")
            and string.format("EC: custom · %s", s.tdp or "manual")
        or string.format("EC: %s (сток)", s.ec ~= "" and s.ec or "N/A")
    local activeSub = (s.ec == "custom")
            and "Ползунки применяют лимиты WMI в реальном времени"
        or "Изменение ползунка переключит EC в custom"

    local modeStrip = ui.row({
        fill = "surface_container_low",
        border = (s.ec == "custom") and "primary/0.45" or CARD_BORDER,
        borderWidth = 1,
        radius = 10,
        paddingH = 11,
        paddingV = 8,
        justify = "space_between",
        align = "center",
        gap = 8,
    }, {
        ui.column({ gap = 2, flexGrow = 1 }, {
            ui.label({
                text = activeTitle,
                fontSize = 11,
                fontWeight = "bold",
                color = (s.ec == "custom") and "primary" or "on_surface",
            }),
            ui.label({ text = activeSub, fontSize = 10, color = "on_surface_variant" }),
        }),
        (s.ec == "custom")
                and ui.button({
                    text = "В сток",
                    controlSize = "sm",
                    variant = "secondary",
                    onClick = "onTdpStock",
                })
            or ui.button({
                text = "Вкл. Custom",
                controlSize = "sm",
                variant = "primary",
                onClick = "onWmiApplyAll",
            }),
    })

    local tuneItems = getTuneFocusItems(s)
    local focusedTuneKey = (kbActive and activeTab == "tune") and tuneItems[kbTuneIdx] or nil

    -- 2. CPU WMI Sliders Card (left column)
    local cpuRows = {
        ui.row({ justify = "space_between", align = "center", paddingH = 5 }, {
            ui.row({ gap = 5, align = "center" }, {
                ui.glyph({ name = "cpu", color = "primary", size = 14 }),
                ui.label({ text = "CPU · TDP и Температура", fontSize = 11, fontWeight = "bold", color = "on_surface" }),
            }),
            ui.label({
                text = s.cpuTemp and string.format("%d°C", s.cpuTemp) or "",
                fontSize = 10,
                fontWeight = "semibold",
                color = tempColor(s.cpuTemp),
            }),
        }),
    }
    for _, spec in ipairs(WMI_SPECS) do
        if spec.group == "cpu" then
            local row = buildWmiSliderRow(s, spec, focusedTuneKey == spec.key)
            if row then
                table.insert(cpuRows, row)
            end
        end
    end
    local cpuCard = ui.column({
        fill = "surface_container",
        border = CARD_BORDER,
        borderWidth = 1,
        radius = 12,
        paddingH = 6,
        paddingV = 8,
        gap = 4,
        flexGrow = 1,
    }, cpuRows)

    -- 3. GPU WMI Sliders + powerd Card (right column)
    local gpuLiveTemp = (s.dgpuActive and s.onAc and s.gpu) and string.format("%d°C", s.gpu.temp) or s.dgpuState
    local gpuRows = {
        ui.row({ justify = "space_between", align = "center", paddingH = 5 }, {
            ui.row({ gap = 5, align = "center" }, {
                ui.glyph({ name = "flame", color = "tertiary", size = 14 }),
                ui.label({ text = "RTX 5060 · TGP и Темп.", fontSize = 11, fontWeight = "bold", color = "on_surface" }),
            }),
            ui.label({
                text = gpuLiveTemp,
                fontSize = 10,
                fontWeight = "semibold",
                color = (s.gpu and tempColor(s.gpu.temp)) or "on_surface_variant",
            }),
        }),
    }
    for _, spec in ipairs(WMI_SPECS) do
        if spec.group == "gpu" then
            local row = buildWmiSliderRow(s, spec, focusedTuneKey == spec.key)
            if row then
                table.insert(gpuRows, row)
            end
        end
    end
    table.insert(gpuRows, ui.separator({ thickness = 1 }))
    local powerdFocused = (focusedTuneKey == "powerd")
    local powerdRowProps = {
        justify = "space_between",
        align = "center",
        gap = 6,
        radius = 8,
        paddingH = 5,
        paddingV = 3,
    }
    if powerdFocused then
        powerdRowProps.fill = "primary/0.12"
        powerdRowProps.border = "primary"
        powerdRowProps.borderWidth = 1
    end
    table.insert(
        gpuRows,
        ui.row(powerdRowProps, {
            ui.column({ gap = 1 }, {
                ui.label({ text = "nvidia-powerd (>45W)", fontSize = 11, fontWeight = "semibold", color = powerdFocused and "primary" or "on_surface" }),
                ui.label({
                    text = s.powerdOn and "Активен · cTGP/Boost ON" or "Выкл · потолок 45W",
                    fontSize = 9,
                    color = "on_surface_variant",
                }),
            }),
            ui.toggle({
                checked = s.powerdOn,
                onChange = "onPowerdToggle",
            }),
        })
    )
    local gpuCard = ui.column({
        fill = "surface_container",
        border = CARD_BORDER,
        borderWidth = 1,
        radius = 12,
        paddingH = 6,
        paddingV = 8,
        gap = 4,
        flexGrow = 1,
        justify = "space_between",
    }, gpuRows)

    -- 4. Custom Presets Create / Edit / Delete Card (compact horizontal bar)
    local cleanOk, cleanName = isValidPresetName(presetNameDraft)
    local targetPreset = cleanOk and s.presetsByName[cleanName] or nil

    local chipItems = {}
    for i, p in ipairs(s.presets) do
        local isSelected = (cleanName == p.name) or (cleanName == "" and s.tdp == p.name)
        local isFnq = (p.name == s.fnqTdp)
        local chipText = isFnq and ("★ " .. p.label) or p.label
        table.insert(chipItems, {
            text = chipText,
            active = isSelected,
            onClick = "onTunePick" .. tostring(i),
        })
    end
    table.insert(chipItems, {
        text = "+ Новый",
        active = (presetNameDraft == ""),
        onClick = "onTuneNewPreset",
    })

    local chipRows = {}
    local idx = 1
    while idx <= #chipItems do
        local r = {}
        for j = 0, 4 do
            local item = chipItems[idx + j]
            if item then
                table.insert(
                    r,
                    ui.button({
                        text = item.text,
                        controlSize = "sm",
                        variant = item.active and "primary" or "secondary",
                        flexGrow = 1,
                        onClick = item.onClick,
                    })
                )
            end
        end
        table.insert(chipRows, ui.row({ gap = 5 }, r))
        idx = idx + 5
    end

    local editorRowChildren = {
        ui.input({
            key = "preset_input_" .. tostring(presetInputRev),
            value = presetNameDraft,
            placeholder = "имя пресета (напр. silent-game)",
            flexGrow = 1,
            controlSize = "sm",
            submitOnEnter = true,
            onChange = "onPresetNameChange",
            onSubmit = "onPresetSave",
        }),
        ui.button({
            text = targetPreset and "Обновить" or "Сохранить",
            controlSize = "sm",
            variant = "primary",
            onClick = "onPresetSave",
        }),
    }
    if targetPreset then
        if s.fnqTdp ~= targetPreset.name then
            table.insert(
                editorRowChildren,
                ui.button({
                    text = "На Fn+Q",
                    controlSize = "sm",
                    variant = "secondary",
                    onClick = "onPresetSetFnq",
                })
            )
        end
        if not targetPreset.builtin then
            table.insert(
                editorRowChildren,
                ui.button({
                    text = "Удалить",
                    controlSize = "sm",
                    variant = "secondary",
                    onClick = "onPresetDelete",
                })
            )
        elseif targetPreset.overridden then
            table.insert(
                editorRowChildren,
                ui.button({
                    text = "Сброс",
                    controlSize = "sm",
                    variant = "secondary",
                    onClick = "onPresetDelete",
                })
            )
        end
    end

    local presetHint = nil
    if trim(presetNameDraft) ~= "" and not cleanOk then
        presetHint = "Имя: только a-z, 0-9, '-' и '_', до 20 символов"
    end

    local presetCardChildren = {
        ui.row({ justify = "space_between", align = "center" }, {
            ui.row({ gap = 5, align = "center" }, {
                ui.glyph({ name = "adjustments", color = "primary", size = 14 }),
                ui.label({ text = "Пресеты · Создать / Изменить", fontSize = 11, fontWeight = "bold", color = "on_surface" }),
            }),
            ui.label({
                text = targetPreset
                        and ((s.fnqTdp == targetPreset.name and "★ Fn+Q · " or "") .. (targetPreset.builtin and "встроенный" or "свой"))
                    or "новый пресет",
                fontSize = 10,
                color = (targetPreset and s.fnqTdp == targetPreset.name) and "primary" or "on_surface_variant",
            }),
        }),
    }
    for _, cr in ipairs(chipRows) do
        table.insert(presetCardChildren, cr)
    end
    table.insert(presetCardChildren, ui.row({ gap = 6, align = "center" }, editorRowChildren))
    if presetHint then
        table.insert(presetCardChildren, ui.label({ text = presetHint, fontSize = 10, color = "error" }))
    end

    local presetCard = ui.column({
        fill = "surface_container",
        border = CARD_BORDER,
        borderWidth = 1,
        radius = 12,
        paddingH = 10,
        paddingV = 8,
        gap = 6,
    }, presetCardChildren)

    return ui.column({ gap = 8 }, {
        modeStrip,
        ui.row({ gap = 8, align = "stretch" }, {
            cpuCard,
            gpuCard,
        }),
        presetCard,
    })
end

-- ============================================================================
-- Monitor Tab ("Монитор")
-- ============================================================================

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
        paddingH = 6,
        paddingV = 8,
        gap = 5,
        align = "center",
        flexGrow = 1,
    }, {
        ui.label({ text = title, fontSize = 10, fontWeight = "bold", color = "on_surface_variant" }),
        ui.ring({
            progress = clamp(progress or 0.0, 0.0, 1.0),
            fill = fillColor or "primary",
            track = "surface_container_highest",
            thickness = 5,
            width = 44,
            height = 44,
        }),
        ui.label({ text = valueText, fontSize = 12, fontWeight = "bold", color = "on_surface" }),
        ui.label({ text = subText, fontSize = 9, color = "on_surface_variant" }),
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
        flexGrow = 1,
        justify = "space_between",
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
            height = 104,
        }),
    })

    local wmiTempColor = "on_surface_variant"
    if s.ec == "custom" then
        wmiTempColor = s.wmi.tempCustomLowered and "tertiary" or "primary"
    end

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
        buildKvRow("WMI Лимиты", s.wmi.powerStr, s.ec == "custom" and "primary" or "on_surface_variant"),
        buildKvRow("WMI Темп. лимит", s.wmi.tempStr, wmiTempColor),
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
        paddingH = 11,
        paddingV = 9,
        gap = 5,
        flexGrow = 1,
    }, detailRows)

    return ui.row({ gap = 8, align = "stretch" }, {
        ui.column({ gap = 8, width = 285 }, {
            ringsRow,
            graphCard,
        }),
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

    if not presetNameTouched then
        if s.tdp and s.tdp ~= "custom" and s.presetsByName[s.tdp] and presetNameDraft ~= s.tdp then
            presetNameDraft = s.tdp
            presetInputRev = presetInputRev + 1
        end
    end

    local root = {
        buildHeader(s),
    }

    if activeTab == "monitor" then
        table.insert(root, buildMonitorTab(s))
    elseif activeTab == "tune" then
        table.insert(root, buildTuneTab(s))
    else
        local layout = mainFocusLayout(s)
        local cpuT = s.cpuTemp and (tostring(s.cpuTemp) .. "°") or "--°"
        local gpuT = (s.dgpuActive and s.onAc and s.gpu) and (tostring(s.gpu.temp) .. "°") or (s.dgpuActive and s.dgpuState or "D3cold")
        local ramP = s.mem and (tostring(math.floor(s.mem.ratio * 100 + 0.5)) .. "%") or "--%"
        local fanR = (s.fanInfo and s.fanInfo.f1) and (tostring(math.floor(s.fanInfo.f1 + 0.5)) .. " RPM") or "-- RPM"
        local statusItems = {
            ui.label({ text = "CPU " .. cpuT, fontSize = 11, fontWeight = "semibold", color = tempColor(s.cpuTemp) }),
            ui.label({ text = "GPU " .. gpuT, fontSize = 11, fontWeight = "semibold", color = (s.gpu and tempColor(s.gpu.temp)) or "on_surface_variant" }),
            ui.label({ text = "RAM " .. ramP, fontSize = 11, fontWeight = "semibold", color = "on_surface" }),
            ui.label({ text = "Кулеры " .. fanR, fontSize = 11, color = "on_surface_variant" }),
            ui.label({
                text = "RAPL " .. s.raplStr,
                fontSize = 11,
                color = "on_surface_variant",
            }),
        }
        table.insert(
            root,
            ui.row({
                fill = "surface_container_low",
                border = CARD_BORDER,
                borderWidth = 1,
                radius = 9,
                paddingH = 12,
                paddingV = 6,
                justify = "space_between",
                align = "center",
            }, statusItems)
        )

        local rightColChildren = {}
        local fanFocused = kbActive and (layout.fanRow ~= nil) and (kbMainRow == layout.fanRow)
        local fanCard = buildFanCard(s, fanFocused)
        if fanCard then
            table.insert(rightColChildren, fanCard)
        end
        local uiFocused = kbActive and (kbMainRow == layout.uiRow)
        local batFocused = kbActive and (kbMainRow == layout.batRow)
        table.insert(rightColChildren, buildSystemControlsCard(s, uiFocused, batFocused))

        table.insert(
            root,
            ui.row({ gap = 8, align = "stretch" }, {
                buildTilesGrid(s),
                ui.column({ gap = 8, width = 290 }, rightColChildren),
            })
        )
    end

    if errorNote then
        table.insert(root, ui.label({ text = errorNote, fontSize = 11, color = "error" }))
    end

    local kbHint
    if activeTab == "tune" then
        kbHint = "Tab / 1–3 вкладки · ↑↓ параметр · ←→ шаг (Shift ±1) · Ctrl+S сохранить · Ctrl+R сток · Esc закрыть"
    elseif activeTab == "monitor" then
        kbHint = "Tab / 1–3 вкладки · R обновить · Esc закрыть"
    else
        kbHint = "Tab / 1–3 вкладки · ←↑↓→ / hjkl навигация · Enter выбор / Auto · Ctrl+R сток · Esc закрыть"
    end
    table.insert(
        root,
        ui.row({ justify = "center", align = "center" }, {
            ui.label({ text = kbHint, fontSize = 9, color = "on_surface_variant" }),
        })
    )

    panel.render(ui.column({ gap = 7, padding = 12 }, root))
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
    wmiDrafts = {}
    presetNameTouched = false
    kbActive = false
    kbTuneIdx = 1
    gpuTick = 0
    lastGpuPollTick = -10
    gpuCooldownTicks = 4
    resetDeltas()
    sampleCounters(true)
    setPanelTicks(true)
    pollNvidiaIfActiveOnAc(true)
    local s0 = readSnapshot()
    syncMainFocusToActive(s0)
    render()
    scheduleFallbackTick(sid, "0.4")
end

function onClose()
    isOpen = false
    openSession = openSession + 1
    fanDraftRpm = nil
    wmiDrafts = {}
    kbActive = false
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
        elseif key ~= "" then
            setOptimistic({ mode = "performance", tdp = key }, 4500)
        end
        if isOpen then
            render()
        end
    elseif event == "refresh" then
        clearOptimistic("mode")
        clearOptimistic("fan")
        clearOptimistic("wmi")
        clearOptimistic("powerd")
        fanDraftRpm = nil
        statusNote = nil
        if isOpen then
            pollNvidiaIfActiveOnAc(false)
            render()
        end
    end
end

-- ============================================================================
-- Control Callbacks: Tabs, Modes, Presets, UI, Battery
-- ============================================================================

function onTabMain()
    activeTab = "main"
    render()
end

function onTabTune()
    activeTab = "tune"
    render()
end

function onTabMonitor()
    activeTab = "monitor"
    render()
end

function onModeLow()
    wmiDrafts = {}
    runCmd("loq-power mode low", "Переключаю на Low...", { mode = "low", clearTdp = true, clearFan = true, powerd = false }, true, "mode")
end

function onModeBalanced()
    wmiDrafts = {}
    runCmd("loq-power mode balanced", "Переключаю на Balanced...", { mode = "balanced", clearTdp = true, clearFan = true, powerd = false }, true, "mode")
end

function onModePerf()
    wmiDrafts = {}
    runCmd("loq-power mode performance", "Переключаю на Performance...", { mode = "performance", clearTdp = true, clearFan = true, powerd = isOnAc() }, true, "mode")
end

function onTdpStock()
    wmiDrafts = {}
    runCmd("loq-power tdp stock", "Сбрасываю в сток EC...", { clearTdp = true, clearFan = true }, false, "mode")
end

local function applyPresetByIndex(idx)
    local p = renderedPresets[idx]
    if not p then
        return
    end
    wmiDrafts = {}
    presetNameDraft = p.name
    presetNameTouched = true
    presetInputRev = presetInputRev + 1
    runCmd(
        "loq-power tdp apply " .. p.name,
        "Применяю " .. p.name .. "...",
        { mode = "performance", tdp = p.name, wmi = p.wmi, powerd = p.powerd and isOnAc() },
        false,
        "mode"
    )
end

local function pickTunePresetByIndex(idx)
    applyPresetByIndex(idx)
end

function onPresetApply1() applyPresetByIndex(1) end
function onPresetApply2() applyPresetByIndex(2) end
function onPresetApply3() applyPresetByIndex(3) end
function onPresetApply4() applyPresetByIndex(4) end
function onPresetApply5() applyPresetByIndex(5) end
function onPresetApply6() applyPresetByIndex(6) end
function onPresetApply7() applyPresetByIndex(7) end
function onPresetApply8() applyPresetByIndex(8) end
function onPresetApply9() applyPresetByIndex(9) end
function onPresetApply10() applyPresetByIndex(10) end
function onPresetApply11() applyPresetByIndex(11) end
function onPresetApply12() applyPresetByIndex(12) end
function onPresetApply13() applyPresetByIndex(13) end
function onPresetApply14() applyPresetByIndex(14) end
function onPresetApply15() applyPresetByIndex(15) end

function onTunePick1() pickTunePresetByIndex(1) end
function onTunePick2() pickTunePresetByIndex(2) end
function onTunePick3() pickTunePresetByIndex(3) end
function onTunePick4() pickTunePresetByIndex(4) end
function onTunePick5() pickTunePresetByIndex(5) end
function onTunePick6() pickTunePresetByIndex(6) end
function onTunePick7() pickTunePresetByIndex(7) end
function onTunePick8() pickTunePresetByIndex(8) end
function onTunePick9() pickTunePresetByIndex(9) end
function onTunePick10() pickTunePresetByIndex(10) end
function onTunePick11() pickTunePresetByIndex(11) end
function onTunePick12() pickTunePresetByIndex(12) end
function onTunePick13() pickTunePresetByIndex(13) end
function onTunePick14() pickTunePresetByIndex(14) end
function onTunePick15() pickTunePresetByIndex(15) end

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

-- ============================================================================
-- Real-time WMI Tuner Callbacks
-- ============================================================================

local function commitWmiChanges(changes, noteText)
    local parts = { "loq-power", "tdp", "set" }
    local optPatchWmi = {}
    for _, spec in ipairs(WMI_SPECS) do
        local v = changes[spec.key]
        if v ~= nil then
            table.insert(parts, spec.flag)
            table.insert(parts, tostring(v))
            optPatchWmi[spec.key] = v
            wmiDrafts[spec.key] = nil
        end
    end
    if #parts <= 3 then
        return
    end
    table.insert(parts, "--no-notify")
    local patch = { tdp = "custom", wmi = optPatchWmi }
    if (changes.gpu and changes.gpu > 45) or changes.ppab ~= nil then
        if isOnAc() then
            patch.powerd = true
        end
    end
    runCmd(table.concat(parts, " "), noteText or "Применяю WMI...", patch, false, "wmi")
end

local function handleWmiSlide(key, val)
    local num = tonumber(val)
    local s = lastSnapshot
    if not num or not s or not s.wmi.bounds[key] then
        return
    end
    local b = s.wmi.bounds[key]
    wmiDrafts[key] = clamp(math.floor(num + 0.5), b.min, b.max)
    render()
end

local function handleWmiCommit(key, val)
    wmiStepSeq[key] = (wmiStepSeq[key] or 0) + 1
    local s = lastSnapshot
    if not s or not s.wmi.bounds[key] then
        return
    end
    local b = s.wmi.bounds[key]
    local num = tonumber(val) or wmiDrafts[key] or s.wmi.values[key]
    if not num then
        return
    end
    local target = clamp(math.floor(num + 0.5), b.min, b.max)
    local changes = { [key] = target }

    -- Maintain PL2 >= PL1 invariant smoothly
    if key == "pl1" then
        local curPl2 = effectiveWmiValue(s, "pl2")
        if curPl2 < target then
            changes.pl2 = clamp(target, s.wmi.bounds.pl2.min, s.wmi.bounds.pl2.max)
        end
    elseif key == "pl2" then
        local curPl1 = effectiveWmiValue(s, "pl1")
        if curPl1 > target then
            changes.pl1 = clamp(target, s.wmi.bounds.pl1.min, s.wmi.bounds.pl1.max)
        end
    end

    local spec = WMI_SPEC_BY_KEY[key]
    commitWmiChanges(changes, string.format("%s: %d %s...", spec.label, target, spec.unit))
end

local function handleWmiStep(key, delta)
    local s = lastSnapshot
    if not s or not s.wmi.bounds[key] then
        return
    end
    local b = s.wmi.bounds[key]
    local cur = effectiveWmiValue(s, key)
    local nextVal = clamp(cur + delta, b.min, b.max)
    wmiDrafts[key] = nextVal
    wmiStepSeq[key] = (wmiStepSeq[key] or 0) + 1
    local myStep = wmiStepSeq[key]
    local mySession = openSession
    render()
    noctalia.runAsync("sleep 0.28", function()
        if not isOpen or mySession ~= openSession or myStep ~= wmiStepSeq[key] then
            return
        end
        handleWmiCommit(key, nextVal)
    end)
end

function onWmiSlide_pl1(v) handleWmiSlide("pl1", v) end
function onWmiCommit_pl1(v) handleWmiCommit("pl1", v) end
function onWmiDown_pl1() handleWmiStep("pl1", -5) end
function onWmiUp_pl1() handleWmiStep("pl1", 5) end

function onWmiSlide_pl2(v) handleWmiSlide("pl2", v) end
function onWmiCommit_pl2(v) handleWmiCommit("pl2", v) end
function onWmiDown_pl2() handleWmiStep("pl2", -5) end
function onWmiUp_pl2() handleWmiStep("pl2", 5) end

function onWmiSlide_cl(v) handleWmiSlide("cl", v) end
function onWmiCommit_cl(v) handleWmiCommit("cl", v) end
function onWmiDown_cl() handleWmiStep("cl", -5) end
function onWmiUp_cl() handleWmiStep("cl", 5) end

function onWmiSlide_tau(v) handleWmiSlide("tau", v) end
function onWmiCommit_tau(v) handleWmiCommit("tau", v) end
function onWmiDown_tau() handleWmiStep("tau", -4) end
function onWmiUp_tau() handleWmiStep("tau", 4) end

function onWmiSlide_cpu_temp(v) handleWmiSlide("cpu_temp", v) end
function onWmiCommit_cpu_temp(v) handleWmiCommit("cpu_temp", v) end
function onWmiDown_cpu_temp() handleWmiStep("cpu_temp", -1) end
function onWmiUp_cpu_temp() handleWmiStep("cpu_temp", 1) end

function onWmiSlide_gpu(v) handleWmiSlide("gpu", v) end
function onWmiCommit_gpu(v) handleWmiCommit("gpu", v) end
function onWmiDown_gpu() handleWmiStep("gpu", -5) end
function onWmiUp_gpu() handleWmiStep("gpu", 5) end

function onWmiSlide_ppab(v) handleWmiSlide("ppab", v) end
function onWmiCommit_ppab(v) handleWmiCommit("ppab", v) end
function onWmiDown_ppab() handleWmiStep("ppab", -1) end
function onWmiUp_ppab() handleWmiStep("ppab", 1) end

function onWmiSlide_gpu_temp(v) handleWmiSlide("gpu_temp", v) end
function onWmiCommit_gpu_temp(v) handleWmiCommit("gpu_temp", v) end
function onWmiDown_gpu_temp() handleWmiStep("gpu_temp", -1) end
function onWmiUp_gpu_temp() handleWmiStep("gpu_temp", 1) end

function onWmiApplyAll()
    local s = lastSnapshot
    if not s or not s.wmi.available then
        return
    end
    local changes = {}
    for _, spec in ipairs(WMI_SPECS) do
        if s.wmi.bounds[spec.key].exists then
            changes[spec.key] = effectiveWmiValue(s, spec.key)
        end
    end
    commitWmiChanges(changes, "Активирую Custom WMI...")
end

function onPowerdToggle(checked)
    local on = (checked == true)
    runCmd(
        "loq-power gpu powerd " .. (on and "on" or "off"),
        on and "Запускаю nvidia-powerd..." or "Останавливаю nvidia-powerd...",
        { powerd = on },
        false,
        "powerd"
    )
end

-- ============================================================================
-- Custom Preset Editor Callbacks
-- ============================================================================

function onTuneNewPreset()
    presetNameDraft = ""
    presetNameTouched = true
    presetInputRev = presetInputRev + 1
    errorNote = nil
    render()
end

function onPresetNameChange(val)
    presetNameDraft = tostring(val or "")
    presetNameTouched = true
    errorNote = nil
    render()
end

function onPresetSave()
    local s = lastSnapshot
    if not s or not s.wmi.available then
        return
    end
    local ok, name = isValidPresetName(presetNameDraft)
    if not ok then
        errorNote = "Имя пресета: a-z, 0-9, '-' или '_' (до 20 символов, не служебное)"
        render()
        return
    end

    local parts = { "loq-power", "tdp", "save", name }
    local savedWmi = {}
    for _, spec in ipairs(WMI_SPECS) do
        if s.wmi.bounds[spec.key].exists then
            local v = effectiveWmiValue(s, spec.key)
            savedWmi[spec.key] = v
            table.insert(parts, spec.flag)
            table.insert(parts, tostring(v))
        end
    end
    table.insert(parts, "--powerd")
    table.insert(parts, s.powerdOn and "on" or "off")
    table.insert(parts, "--apply")
    table.insert(parts, "--no-notify")

    presetNameDraft = name
    presetNameTouched = true
    wmiDrafts = {}
    runCmd(
        table.concat(parts, " "),
        "Сохраняю пресет «" .. name .. "»...",
        { mode = "performance", tdp = name, wmi = savedWmi, powerd = s.powerdOn and isOnAc() },
        false,
        "mode"
    )
end

function onPresetSetFnq()
    local ok, name = isValidPresetName(presetNameDraft)
    local s = lastSnapshot
    if not ok or not s or not s.presetsByName[name] then
        return
    end
    runCmd("loq-power tdp default " .. name, "Fn+Q custom → " .. name .. "...", nil, false, "all")
end

function onPresetDelete()
    local ok, name = isValidPresetName(presetNameDraft)
    local s = lastSnapshot
    if not ok or not s then
        return
    end
    local target = s.presetsByName[name]
    if not target then
        return
    end
    if not target.builtin then
        presetNameDraft = ""
        presetNameTouched = true
        presetInputRev = presetInputRev + 1
    end
    local msg = target.builtin and ("Сбрасываю «" .. name .. "»...") or ("Удаляю «" .. name .. "»...")
    runCmd("loq-power tdp delete " .. name, msg, nil, false, "all")
end

-- ============================================================================
-- Keyboard Navigation (`onKey` via `capture_keys` + `keyboard_focus = "exclusive"`)
-- ============================================================================

local TAB_ORDER = { "main", "tune", "monitor" }
local UI_MODES = { "auto", "low", "full" }

local function stepUiOverride(cur, delta)
    local curIdx = 1
    for i, m in ipairs(UI_MODES) do
        if m == cur then
            curIdx = i
            break
        end
    end
    local nxt = UI_MODES[((curIdx - 1 + delta) % #UI_MODES) + 1]
    if nxt == "auto" then
        onUiAuto()
    elseif nxt == "low" then
        onUiLow()
    else
        onUiFull()
    end
end

function onKey(chord, pressed, repeated)
    if not pressed or not isOpen then
        return
    end
    local k = trim(tostring(chord or "")):lower()
    if k == "" then
        return
    end
    local s = lastSnapshot or readSnapshot()

    -- Tab switching (ignore key-repeat)
    if not repeated then
        if k == "1" then
            activeTab = "main"
            kbActive = true
            render()
            return
        elseif k == "2" then
            activeTab = "tune"
            kbActive = true
            render()
            return
        elseif k == "3" then
            activeTab = "monitor"
            kbActive = true
            render()
            return
        elseif k == "tab" or k == "shift+tab" or k == "iso_left_tab" or k == "shift+iso_left_tab" then
            local delta = (k == "tab") and 1 or -1
            local curIdx = 1
            for i, t in ipairs(TAB_ORDER) do
                if t == activeTab then
                    curIdx = i
                    break
                end
            end
            activeTab = TAB_ORDER[((curIdx - 1 + delta) % #TAB_ORDER) + 1]
            kbActive = true
            render()
            return
        elseif k == "ctrl+r" then
            onTdpStock()
            return
        elseif k == "ctrl+s" then
            if activeTab == "tune" then
                onPresetSave()
            end
            return
        elseif k == "r" and activeTab == "monitor" then
            pollNvidiaIfActiveOnAc(true)
            refreshTelemetryTick()
            return
        end
    end

    if activeTab == "main" then
        local layout = mainFocusLayout(s)
        if not kbActive then
            syncMainFocusToActive(s)
        end
        kbActive = true

        if k == "up" or k == "k" then
            kbMainRow = ((kbMainRow - 2) % layout.totalRows) + 1
            kbMainCol = clamp(kbMainCol, 1, mainRowColCount(s, kbMainRow))
            render()
            return
        elseif k == "down" or k == "j" then
            kbMainRow = (kbMainRow % layout.totalRows) + 1
            kbMainCol = clamp(kbMainCol, 1, mainRowColCount(s, kbMainRow))
            render()
            return
        elseif k == "left" or k == "h" or k == "minus" then
            if layout.fanRow and kbMainRow == layout.fanRow then
                onFanStepDown()
            elseif kbMainRow == layout.uiRow then
                stepUiOverride(s.uiOv, -1)
            elseif kbMainRow == layout.batRow then
                if not repeated then
                    onBatToggle(not s.isConservation)
                end
            else
                local cols = mainRowColCount(s, kbMainRow)
                kbMainCol = ((kbMainCol - 2) % cols) + 1
                render()
            end
            return
        elseif k == "right" or k == "l" or k == "equal" then
            if layout.fanRow and kbMainRow == layout.fanRow then
                onFanStepUp()
            elseif kbMainRow == layout.uiRow then
                stepUiOverride(s.uiOv, 1)
            elseif kbMainRow == layout.batRow then
                if not repeated then
                    onBatToggle(not s.isConservation)
                end
            else
                local cols = mainRowColCount(s, kbMainRow)
                kbMainCol = (kbMainCol % cols) + 1
                render()
            end
            return
        elseif (k == "return" or k == "space") and not repeated then
            if kbMainRow == 1 then
                if kbMainCol == 1 then
                    onModeLow()
                elseif kbMainCol == 2 then
                    onModeBalanced()
                else
                    onModePerf()
                end
            elseif layout.fanRow and kbMainRow == layout.fanRow then
                onFanAuto()
            elseif kbMainRow == layout.uiRow then
                stepUiOverride(s.uiOv, 1)
            elseif kbMainRow == layout.batRow then
                onBatToggle(not s.isConservation)
            else
                local pIdx = (kbMainRow - 2) * 3 + kbMainCol
                applyPresetByIndex(pIdx)
            end
            return
        end
    elseif activeTab == "tune" then
        local items = getTuneFocusItems(s)
        if #items == 0 then
            return
        end
        kbActive = true
        kbTuneIdx = clamp(kbTuneIdx, 1, #items)

        if k == "up" or k == "k" then
            kbTuneIdx = ((kbTuneIdx - 2) % #items) + 1
            render()
            return
        elseif k == "down" or k == "j" then
            kbTuneIdx = (kbTuneIdx % #items) + 1
            render()
            return
        elseif k == "left" or k == "h" or k == "minus" or k == "shift+left" then
            local key = items[kbTuneIdx]
            if key == "powerd" then
                if not repeated then
                    onPowerdToggle(not s.powerdOn)
                end
            else
                local spec = WMI_SPEC_BY_KEY[key]
                if spec then
                    local delta = (k == "shift+left") and 1 or spec.btnStep
                    handleWmiStep(key, -delta)
                end
            end
            return
        elseif k == "right" or k == "l" or k == "equal" or k == "shift+right" then
            local key = items[kbTuneIdx]
            if key == "powerd" then
                if not repeated then
                    onPowerdToggle(not s.powerdOn)
                end
            else
                local spec = WMI_SPEC_BY_KEY[key]
                if spec then
                    local delta = (k == "shift+right") and 1 or spec.btnStep
                    handleWmiStep(key, delta)
                end
            end
            return
        elseif (k == "return" or k == "space") and not repeated then
            local key = items[kbTuneIdx]
            if key == "powerd" then
                onPowerdToggle(not s.powerdOn)
            elseif s.ec ~= "custom" then
                onWmiApplyAll()
            end
            return
        end
    end
end

-- ============================================================================
-- Fan 100 RPM Precision Controls
-- ============================================================================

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
