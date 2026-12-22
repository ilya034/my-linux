--!nonstrict
-- WMI firmware attribute definitions, built-in & custom TDP presets, and badge metadata.

local sys = require("./sys.luau")

local M = {}

M.MAX_PRESET_SLOTS = 15

M.WMI_SPECS = {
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

M.WMI_SPEC_BY_KEY = {}
for _, spec in ipairs(M.WMI_SPECS) do
    M.WMI_SPEC_BY_KEY[spec.key] = spec
end

M.BUILTIN_PRESETS_ORDER = { "game-cool", "max", "cpu-max" }
M.BUILTIN_PRESETS = {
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

M.RESERVED_PRESET_NAMES = {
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

local wmiBoundsCache = nil

function M.loadWmiBounds()
    if wmiBoundsCache ~= nil then
        return wmiBoundsCache
    end
    local bounds = {}
    local anyExists = false
    for _, spec in ipairs(M.WMI_SPECS) do
        local base = sys.WMI_DIR .. "/" .. spec.attr
        local minV = sys.readNum(base .. "/min_value")
        local maxV = sys.readNum(base .. "/max_value")
        local defV = sys.readNum(base .. "/default_value")
        local curV = sys.readNum(base .. "/current_value")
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

function M.readWmiInfo(ec, nowMs, optWmi)
    local meta = M.loadWmiBounds()
    local values = {}
    for _, spec in ipairs(M.WMI_SPECS) do
        local b = meta.bounds[spec.key]
        local cur = sys.readNum(sys.WMI_DIR .. "/" .. spec.attr .. "/current_value")
        local val = cur and math.floor(cur + 0.5) or b.def
        local opt = optWmi and optWmi[spec.key] or nil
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

function M.isValidPresetName(raw)
    local name = sys.trim(raw):lower()
    if name == "" or #name > 20 then
        return false, name
    end
    if M.RESERVED_PRESET_NAMES[name] then
        return false, name
    end
    if not name:match("^[a-z0-9][a-z0-9_%-]*$") then
        return false, name
    end
    return true, name
end

function M.buildPresetsList(cfgObj)
    local list = {}
    local byName = {}
    local customMap = (type(cfgObj) == "table" and type(cfgObj.custom_presets) == "table") and cfgObj.custom_presets or {}

    for _, name in ipairs(M.BUILTIN_PRESETS_ORDER) do
        local base = M.BUILTIN_PRESETS[name]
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
        if type(name) == "string" and not M.BUILTIN_PRESETS[name] and type(entry) == "table" and type(entry.wmi) == "table" then
            local ok = M.isValidPresetName(name)
            if ok then
                table.insert(userNames, name)
            end
        end
    end
    table.sort(userNames)

    for _, name in ipairs(userNames) do
        if #list >= M.MAX_PRESET_SLOTS then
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

function M.formatPresetTileSub(p, bounds)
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

function M.profileBadgeMeta(mode, tdp)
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

return M
