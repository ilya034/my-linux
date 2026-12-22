--!nonstrict
-- LOQ Power & TDP Bar Widget for Noctalia (Lenovo LOQ 15IRX10)
-- Zero-fork sysfs + runtime state reader with instant IPC push refresh (`onIpc("refresh")`).
-- LMB: toggle interactive LOQ Power & Telemetry dashboard panel
-- RMB: cycle top-level mode (low -> balanced -> performance)

local json = require("./lib/json.luau")
local sys = require("./lib/sys.luau")

local TICK_AC_MS = 15000
local TICK_BAT_MS = 25000

local widgetCache = sys.createBarWidgetCache(true)
local switchInFlight = false
local currentDisplayedMode = "balanced"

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

local NEXT_MODE = {
    ["low"] = "balanced",
    ["balanced"] = "performance",
    ["performance"] = "low",
}

local function resolveTdpStyle(key)
    if not key or key == "" then
        return nil
    end
    if TDP_UI[key] then
        return TDP_UI[key]
    end
    local short = (#key > 6) and key:sub(1, 6) or key
    return {
        glyph = "adjustments",
        text = short,
        label = "Custom · " .. key,
        color = "tertiary",
    }
end

function update()
    local onAc = sys.isOnAc()
    widgetCache.setInterval(onAc and TICK_AC_MS or TICK_BAT_MS)

    local stateObj = json.decode(noctalia.readFile(sys.STATE_FILE) or "") or {}
    local cfgObj = json.decode(noctalia.readFile(sys.CONFIG_FILE) or "") or {}
    local ec = sys.readSys(sys.findEcProfilePath())

    local stateMode = type(stateObj.mode) == "string" and stateObj.mode or nil
    local stateTdp = type(stateObj.tdp) == "string" and stateObj.tdp or nil
    local mode, tdp = sys.resolveModeAndTdp(ec, stateMode, stateTdp, onAc)
    local fnqTdp = type(cfgObj.fnq_custom_tdp) == "string" and cfgObj.fnq_custom_tdp or "game-cool"

    local style = resolveTdpStyle(tdp) or MODE_UI[mode] or MODE_UI["balanced"]
    currentDisplayedMode = mode

    local lines = {
        "Режим: " .. style.label,
        string.format("EC Lenovo: %s  (Fn+Q custom → %s)", ec ~= "" and ec or "N/A", fnqTdp),
        "Intel RAPL: " .. sys.readRaplStr(false),
    }
    if ec == "custom" then
        local wmiPl1 = sys.readSys(sys.WMI_DIR .. "/ppt_pl1_spl/current_value")
        local wmiPl2 = sys.readSys(sys.WMI_DIR .. "/ppt_pl2_sppt/current_value")
        local wmiCpuT = sys.readSys(sys.WMI_DIR .. "/cpu_temp/current_value")
        local wmiGpu = sys.readSys(sys.WMI_DIR .. "/gpu_nv_ctgp/current_value")
        local wmiPpab = sys.readSys(sys.WMI_DIR .. "/gpu_nv_ppab/current_value")
        local wmiGpuT = sys.readSys(sys.WMI_DIR .. "/gpu_temp/current_value")
        if wmiPl1 ~= "" and wmiGpu ~= "" then
            local cpuT = wmiCpuT ~= "" and string.format(" (%s°C)", wmiCpuT) or ""
            local gpuWmi = wmiPpab ~= "" and string.format("%s+%sW", wmiGpu, wmiPpab) or (wmiGpu .. "W")
            local gpuT = wmiGpuT ~= "" and string.format(" (%s°C)", wmiGpuT) or ""
            table.insert(lines, string.format("WMI: CPU %s/%sW%s | GPU %s%s", wmiPl1, wmiPl2, cpuT, gpuWmi, gpuT))
        end
    end
    table.insert(lines, "ЛКМ — панель управления | ПКМ — следующий режим")

    widgetCache.setWidget(style.glyph, style.text, table.concat(lines, "\n"), style.color)
end

local function applyOptimisticStyle(key)
    local style = MODE_UI[key] or resolveTdpStyle(key)
    if not style then
        return
    end
    currentDisplayedMode = MODE_UI[key] and key or "performance"
    widgetCache.setWidget(style.glyph, style.text, nil, style.color)
end

function onIpc(event, payload)
    if event == "set" and payload then
        applyOptimisticStyle(sys.trim(tostring(payload)))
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
    local nxt = NEXT_MODE[currentDisplayedMode] or "balanced"
    applyOptimisticStyle(nxt)
    noctalia.runAsync("loq-power mode " .. nxt, function(res)
        switchInFlight = false
        if res and res.exitCode ~= 0 then
            update()
        end
    end)
end
