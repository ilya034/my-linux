-- LOQ Power & TDP Bar Widget for Noctalia (Lenovo LOQ 15IRX10)
-- Zero-fork sysfs + runtime state reader with instant IPC push refresh (`onIpc("refresh")`).
-- LMB: toggle interactive LOQ Power & Telemetry dashboard panel
-- RMB: cycle top-level mode (low -> balanced -> performance)

local STATE_FILE = "/run/loq-power/state.json"
local CONFIG_FILE = "/var/lib/loq-power/config.json"
local RAPL_PL1 = "/sys/class/powercap/intel-rapl:0/constraint_0_power_limit_uw"
local RAPL_PL2 = "/sys/class/powercap/intel-rapl:0/constraint_1_power_limit_uw"
local WMI_DIR = "/sys/class/firmware-attributes/lenovo-wmi-other-0/attributes"
local ACAD_PATH = "/sys/class/power_supply/ACAD/online"
local USBC_PATHS = {
    "/sys/class/power_supply/ucsi-source-psy-USBC000:001/online",
    "/sys/class/power_supply/ucsi-source-psy-USBC000:002/online",
}

local TICK_AC_MS = 15000
local TICK_BAT_MS = 25000

local ecProfilePath = nil
local switchInFlight = false
local lastInterval = nil
local lastGlyph = nil
local lastText = nil
local lastTooltip = nil
local lastColor = nil
local currentDisplayedMode = "balanced"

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
        barWidget.setColor(color)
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

local function jsonString(raw, key)
    if not raw or raw == "" then
        return nil
    end
    return raw:match('"' .. key .. '"%s*:%s*"([^"]*)"')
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

local TDP_UI = {
    ["game-cool"] = { glyph = "device-gamepad-2", text = "Game", label = "Custom · game-cool", color = "tertiary" },
    ["max"] = { glyph = "rocket", text = "Max", label = "Custom · max", color = "tertiary" },
    ["cpu-max"] = { glyph = "cpu", text = "CPU+", label = "Custom · cpu-max", color = "tertiary" },
    ["custom"] = { glyph = "adjustments", text = "Cust", label = "Custom TDP", color = "tertiary" },
}

local MODE_UI = {
    ["low"] = { glyph = "leaf", text = "Low", label = "Low (Eco)", color = "secondary" },
    ["balanced"] = { glyph = "bolt", text = "Bal", label = "Balanced", color = "on_surface" },
    ["performance"] = { glyph = "flame", text = "Perf", label = "Performance", color = "primary" },
}

local EC_TO_MODE = {
    ["low-power"] = "low",
    ["balanced"] = "balanced",
    ["performance"] = "performance",
    ["max-power"] = "performance",
}

local function resolveTdpStyle(key)
    if not key or key == "" then
        return nil
    end
    if TDP_UI[key] then
        return TDP_UI[key]
    end
    local short = key
    if #short > 6 then
        short = short:sub(1, 6)
    end
    return {
        glyph = "adjustments",
        text = short,
        label = "Custom · " .. key,
        color = "tertiary",
    }
end

function update()
    local onAc = isOnAc()
    setIntervalCached(onAc and TICK_AC_MS or TICK_BAT_MS)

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

    local style = resolveTdpStyle(tdp) or MODE_UI[mode] or MODE_UI["balanced"]
    currentDisplayedMode = mode

    local pl1Uw = tonumber(readSys(RAPL_PL1))
    local pl2Uw = tonumber(readSys(RAPL_PL2))
    local raplStr = (pl1Uw and pl2Uw)
            and string.format("%d / %d W", math.floor(pl1Uw / 1000000 + 0.5), math.floor(pl2Uw / 1000000 + 0.5))
        or "N/A"

    local lines = {
        "Режим: " .. style.label,
        string.format("EC Lenovo: %s  (Fn+Q custom → %s)", ec ~= "" and ec or "N/A", fnqTdp),
        "Intel RAPL: " .. raplStr,
    }
    if ec == "custom" then
        local wmiPl1 = readSys(WMI_DIR .. "/ppt_pl1_spl/current_value")
        local wmiPl2 = readSys(WMI_DIR .. "/ppt_pl2_sppt/current_value")
        local wmiCpuT = readSys(WMI_DIR .. "/cpu_temp/current_value")
        local wmiGpu = readSys(WMI_DIR .. "/gpu_nv_ctgp/current_value")
        local wmiPpab = readSys(WMI_DIR .. "/gpu_nv_ppab/current_value")
        local wmiGpuT = readSys(WMI_DIR .. "/gpu_temp/current_value")
        if wmiPl1 ~= "" and wmiGpu ~= "" then
            local cpuT = wmiCpuT ~= "" and string.format(" (%s°C)", wmiCpuT) or ""
            local gpuWmi = wmiPpab ~= "" and string.format("%s+%sW", wmiGpu, wmiPpab) or (wmiGpu .. "W")
            local gpuT = wmiGpuT ~= "" and string.format(" (%s°C)", wmiGpuT) or ""
            table.insert(lines, string.format("WMI: CPU %s/%sW%s | GPU %s%s", wmiPl1, wmiPl2, cpuT, gpuWmi, gpuT))
        end
    end
    table.insert(lines, "ЛКМ — панель управления | ПКМ — следующий режим")

    setWidgetCached(style.glyph, style.text, table.concat(lines, "\n"), style.color)
end

local NEXT_MODE = {
    ["low"] = "balanced",
    ["balanced"] = "performance",
    ["performance"] = "low",
}

local function applyOptimisticStyle(key)
    local style = MODE_UI[key] or resolveTdpStyle(key)
    if not style then
        return
    end
    if MODE_UI[key] then
        currentDisplayedMode = key
    else
        currentDisplayedMode = "performance"
    end
    setWidgetCached(style.glyph, style.text, nil, style.color)
end

function onIpc(event, payload)
    if event == "set" and payload then
        applyOptimisticStyle(trim(tostring(payload)))
    elseif event == "refresh" then
        update()
    end
end

function onClick()
    noctalia.togglePanel("local/loq-power:panel")
end

function onRightClick()
    if switchInFlight then
        return
    end
    switchInFlight = true
    -- Update bar badge immediately (0ms perceived lag), then run mode switch async
    local nxt = NEXT_MODE[currentDisplayedMode] or "balanced"
    applyOptimisticStyle(nxt)
    noctalia.runAsync("loq-power mode " .. nxt, function(res)
        switchInFlight = false
        -- `loq-power watch` pushes `refresh` via IPC once TLP + hardware sync finish;
        -- calling update() immediately would read stale EC/state and flicker back to the old mode.
        if res and res.exitCode ~= 0 then
            update()
        end
    end)
end
