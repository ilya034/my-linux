--!nonstrict
-- LOQ Power & Telemetry Interactive Popup Panel for Noctalia
-- Updates ONLY while open (0 background wakeups when closed).
-- 100% RTD3-safe: never wakes RTX 5060 (D3cold) or S70 BLADE NVMe.

local STATE_FILE = "/run/loq-power/state.json"
local CONFIG_FILE = "/var/lib/loq-power/config.json"
local RUNTIME_DIR = "/run/user/1000" -- Noctalia Luau sandbox has no os.getenv; adjust if UID != 1000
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

local isOpen = false
local coretempPath = nil
local igpuDir = nil
local ecProfilePath = nil
local gpuPollInFlight = false
local gpuStats = nil
local gpuTick = 0
local lastGpuPollTick = -10
local gpuCooldownTicks = 4 -- adaptive backoff: 1 tick (~3s) under load, 4 ticks (~12s) idle for RTD3 D3cold
local statusNote = nil
local openTicks = 0
local openSession = 0
local nativeTicksWorking = false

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
end

local function sampleCounters()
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
                lastCpuPct = math.floor(math.max(0, math.min(100, (busy / dTotal) * 100.0)) + 0.5)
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
                    lastIgpuPct = math.floor(math.max(0.0, math.min(100.0, activeRatio * 100.0)) + 0.5)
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
        ratio = math.min(1.0, math.max(0.0, usedKb / totalKb)),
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
                        gpuCooldownTicks = 1 -- ~3s under load
                    else
                        gpuCooldownTicks = 4 -- ~12s idle window so RTX 5060 can enter D3cold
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

local function runCmd(cmd, note)
    statusNote = note
    render()
    noctalia.runAsync(cmd, function(res)
        if res and res.exitCode ~= 0 then
            local err = trim(res.stderr or res.stdout or "")
            statusNote = "Ошибка: " .. (err ~= "" and err or ("exit " .. tostring(res.exitCode)))
        else
            statusNote = nil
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

render = function()
    if not isOpen then
        return
    end

    local acMains = readSys(ACAD_PATH) == "1"
    local acUsbc = isUsbcOnline()
    local onAc = acMains or acUsbc
    local srcLabel = acMains and "AC (ACAD)" or (acUsbc and "USB-C PD" or "Батарея")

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

    -- CPU & RAPL
    local cpuTemp = readCpuTempC()
    local turboOn = readSys(NO_TURBO) == "0"
    local pl1Uw = readNum(RAPL_PL1)
    local pl2Uw = readNum(RAPL_PL2)
    local raplStr = (pl1Uw and pl2Uw)
            and string.format("%d/%d W", math.floor(pl1Uw / 1000000 + 0.5), math.floor(pl2Uw / 1000000 + 0.5))
        or "N/A"
    local wmiLine
    if ec == "custom" then
        local wmiPl1 = readSys(WMI_DIR .. "/ppt_pl1_spl/current_value")
        local wmiPl2 = readSys(WMI_DIR .. "/ppt_pl2_sppt/current_value")
        local wmiCl = readSys(WMI_DIR .. "/ppt_cpu_cl/current_value")
        local wmiGpu = readSys(WMI_DIR .. "/gpu_nv_ctgp/current_value")
        local wmiPpab = readSys(WMI_DIR .. "/gpu_nv_ppab/current_value")
        wmiLine = string.format(
            "WMI (active): CPU %s/%sW (CL %sW)  ·  GPU %s+%sW",
            wmiPl1 ~= "" and wmiPl1 or "?",
            wmiPl2 ~= "" and wmiPl2 or "?",
            wmiCl ~= "" and wmiCl or "?",
            wmiGpu ~= "" and wmiGpu or "?",
            wmiPpab ~= "" and wmiPpab or "?"
        )
    else
        wmiLine = string.format("WMI: стоковые лимиты EC (%s)", ec ~= "" and ec or "N/A")
    end

    -- GPU (iGPU + RTX 5060 RTD3-safe)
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
    local igpuLine = string.format(
        "Intel iGPU: %s · %s%s%s",
        lastIgpuPct and string.format("%d%%", lastIgpuPct) or "--%",
        igpuFreqStr,
        lastIgpuWatts and string.format(" · %.1f W", lastIgpuWatts) or "",
        igpuProfile and (" · " .. igpuProfile) or ""
    )

    local dgpuRt = readSys(DGPU_PCI .. "/power/runtime_status")
    local dgpuState = readSys(DGPU_PCI .. "/power_state")

    local gpuLine = ""
    local vramBar = nil
    if dgpuRt == "suspended" then
        gpuLine = string.format("RTX 5060: %s (спит, ~0 Вт)", dgpuState ~= "" and dgpuState or "D3cold")
    elseif not onAc then
        gpuLine = string.format("RTX 5060: %s (активна на батарее, NVML off)", dgpuState ~= "" and dgpuState or "D0")
    elseif gpuStats then
        local wStr = gpuStats.watts and string.format("%.1f W", gpuStats.watts) or "N/A"
        gpuLine = string.format("RTX 5060: %d°C · %d%% · %s", gpuStats.temp, gpuStats.util, wStr)
        if gpuStats.vramUsed and gpuStats.vramTotal and gpuStats.vramTotal > 0 then
            local ratio = math.min(1.0, math.max(0.0, gpuStats.vramUsed / gpuStats.vramTotal))
            vramBar = ui.column({ gap = 4 }, {
                ui.label({
                    text = string.format(
                        "VRAM: %.1f / %.1f GiB (%d%%)",
                        gpuStats.vramUsed / 1024.0,
                        gpuStats.vramTotal / 1024.0,
                        math.floor(ratio * 100 + 0.5)
                    ),
                    fontSize = 12,
                    color = "on_surface_variant",
                }),
                ui.progress({ progress = ratio, height = 6, radius = 3 }),
            })
        end
    else
        gpuLine = string.format("RTX 5060: %s (активна, опрос...)", dgpuState ~= "" and dgpuState or "D0")
    end

    -- RAM & Battery
    local mem = readMemInfo()
    local cap = readNum(BAT_DIR .. "/capacity")
    local batStatus = readSys(BAT_DIR .. "/status")
    local batWatts = readBatteryWatts()
    local chargeTypes = readSys(BAT_DIR .. "/charge_types")
    local isConservation = chargeTypes:find("%[Long_Life%]") ~= nil
    local uiOv = readUiOverride()

    local batLine = string.format(
        "%s · %s%s",
        srcLabel,
        cap and string.format("%d%%", math.floor(cap + 0.5)) or "--%",
        (batWatts and batWatts > 0.05) and string.format(" · %.1f W (%s)", batWatts, batStatus) or (" · " .. batStatus)
    )

    local telemetryChildren = {
        ui.label({
            text = string.format(
                "CPU: %s · %s%s · Turbo %s · RAPL %s",
                lastCpuPct and string.format("%d%%", lastCpuPct) or "--%",
                cpuTemp and (tostring(cpuTemp) .. "°C") or "N/A",
                lastPkgWatts and string.format(" · %.1f W", lastPkgWatts) or "",
                turboOn and "ON" or "OFF",
                raplStr
            ),
            fontSize = 12,
            color = "on_surface",
        }),
        ui.label({
            text = igpuLine,
            fontSize = 12,
            color = "on_surface_variant",
        }),
        ui.label({
            text = gpuLine,
            fontSize = 12,
            color = (dgpuRt == "suspended") and "on_surface_variant" or "primary",
        }),
    }
    if vramBar then
        table.insert(telemetryChildren, vramBar)
    end
    if mem then
        table.insert(
            telemetryChildren,
            ui.column({ gap = 4 }, {
                ui.label({
                    text = string.format(
                        "RAM: %.1f / %.1f GiB (%d%%)  ·  Swap: %.1f GiB",
                        mem.usedGib,
                        mem.totalGib,
                        math.floor(mem.ratio * 100 + 0.5),
                        mem.swapUsedGib
                    ),
                    fontSize = 12,
                    color = "on_surface_variant",
                }),
                ui.progress({ progress = mem.ratio, height = 6, radius = 3 }),
            })
        )
    end

    local rootChildren = {
        -- Header
        ui.row({ gap = 8, align = "center" }, {
            ui.glyph({ name = "bolt", color = "primary", size = 18 }),
            ui.column({ gap = 2 }, {
                ui.label({ text = "Lenovo LOQ 15IRX10", fontSize = 15, fontWeight = "bold", color = "on_surface" }),
                ui.label({ text = batLine, fontSize = 12, color = "on_surface_variant" }),
            }),
        }),

        ui.separator({ thickness = 1 }),

        -- Section 1: Top-level Modes
        ui.label({
            text = string.format("Режим питания  (EC: %s)", ec ~= "" and ec or "N/A"),
            fontSize = 12,
            fontWeight = "bold",
            color = "on_surface_variant",
        }),
        ui.row({ gap = 6 }, {
            ui.button({
                text = "Low",
                glyph = "leaf",
                variant = (mode == "low" and not tdp) and "primary" or "secondary",
                onClick = "onModeLow",
            }),
            ui.button({
                text = "Balanced",
                glyph = "bolt",
                variant = (mode == "balanced" and not tdp) and "primary" or "secondary",
                onClick = "onModeBalanced",
            }),
            ui.button({
                text = "Perf",
                glyph = "flame",
                variant = (mode == "performance" and not tdp) and "primary" or "secondary",
                onClick = "onModePerf",
            }),
        }),

        -- Section 2: Custom TDP/TGP Presets
        ui.label({
            text = string.format("Custom TDP / TGP  (Fn+Q custom → %s)", fnqTdp),
            fontSize = 12,
            fontWeight = "bold",
            color = "on_surface_variant",
        }),
        ui.row({ gap = 6 }, {
            ui.button({
                text = "game-cool",
                glyph = "device-gamepad-2",
                variant = (tdp == "game-cool") and "primary" or "secondary",
                onClick = "onTdpGameCool",
            }),
            ui.button({
                text = "max",
                glyph = "rocket",
                variant = (tdp == "max") and "primary" or "secondary",
                onClick = "onTdpMax",
            }),
            ui.button({
                text = "cpu-max",
                glyph = "cpu",
                variant = (tdp == "cpu-max") and "primary" or "secondary",
                onClick = "onTdpCpuMax",
            }),
            ui.button({
                text = "stock",
                variant = (not tdp) and "secondary" or "ghost",
                onClick = "onTdpStock",
            }),
        }),
        ui.label({
            text = wmiLine,
            fontSize = 11,
            color = "on_surface_variant",
        }),

        ui.separator({ thickness = 1 }),

        -- Section 3: Live Telemetry
        ui.label({ text = "Телеметрия (RTD3-safe)", fontSize = 12, fontWeight = "bold", color = "on_surface_variant" }),
        ui.column({ fill = "surface_container", radius = 10, padding = 10, gap = 6 }, telemetryChildren),

        ui.separator({ thickness = 1 }),

        -- Section 4: UI & Battery Quick Controls
        ui.row({ gap = 6, align = "center" }, {
            ui.label({ text = "Экран:", fontSize = 12, color = "on_surface_variant" }),
            ui.button({
                text = "Auto",
                variant = (uiOv == "auto") and "primary" or "secondary",
                onClick = "onUiAuto",
            }),
            ui.button({
                text = "60Hz",
                variant = (uiOv == "low") and "primary" or "secondary",
                onClick = "onUiLow",
            }),
            ui.button({
                text = "144Hz",
                variant = (uiOv == "full") and "primary" or "secondary",
                onClick = "onUiFull",
            }),
        }),
        ui.row({ gap = 6, align = "center" }, {
            ui.label({ text = "Заряд:", fontSize = 12, color = "on_surface_variant" }),
            ui.button({
                text = "80% Eco",
                glyph = "battery-eco",
                variant = isConservation and "primary" or "secondary",
                onClick = "onBatEco",
            }),
            ui.button({
                text = "100% Full",
                glyph = "battery-charging",
                variant = (not isConservation) and "primary" or "secondary",
                onClick = "onBatFull",
            }),
        }),
    }

    if statusNote then
        table.insert(rootChildren, ui.label({ text = statusNote, fontSize = 11, color = "tertiary" }))
    end

    panel.render(ui.column({ gap = 8, padding = 14 }, rootChildren))
end

local function setPanelTicks(enabled)
    if panel and panel.setWantsSecondTicks then
        panel.setWantsSecondTicks(enabled)
    elseif noctalia and noctalia.setWantsSecondTicks then
        noctalia.setWantsSecondTicks(enabled)
    end
end

local function refreshTelemetryTick()
    sampleCounters()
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
        scheduleFallbackTick(sid, "3")
    end)
end

function onOpen()
    isOpen = true
    openSession = openSession + 1
    local sid = openSession
    statusNote = nil
    gpuTick = 0
    lastGpuPollTick = -10
    gpuCooldownTicks = 4
    resetDeltas()
    sampleCounters()
    setPanelTicks(true)
    pollNvidiaIfActiveOnAc(true)
    render()
    -- Fast 400ms first delta sample (guarantees CPU %, iGPU % & RAPL W populate even if host
    -- does not drive periodic update() ticks on [[panel]] entries; stops immediately on close).
    scheduleFallbackTick(sid, "0.4")
end

function onClose()
    isOpen = false
    openSession = openSession + 1
    setPanelTicks(false)
end

function update()
    if not isOpen then
        return
    end
    nativeTicksWorking = true
    openTicks = openTicks + 1
    -- Render immediately on the first 1s tick, then throttle refreshes to every 3 seconds.
    if openTicks > 1 and ((openTicks - 1) % 3 ~= 0) then
        return
    end
    refreshTelemetryTick()
end

function onIpc(event, _payload)
    if event == "refresh" and isOpen then
        pollNvidiaIfActiveOnAc(false)
        render()
    end
end

function onModeLow()
    runCmd("loq-power mode low", "Переключаю на Low...")
end

function onModeBalanced()
    runCmd("loq-power mode balanced", "Переключаю на Balanced...")
end

function onModePerf()
    runCmd("loq-power mode performance", "Переключаю на Performance...")
end

function onTdpGameCool()
    runCmd("loq-power tdp apply game-cool", "Применяю game-cool...")
end

function onTdpMax()
    runCmd("loq-power tdp apply max", "Применяю max...")
end

function onTdpCpuMax()
    runCmd("loq-power tdp apply cpu-max", "Применяю cpu-max...")
end

function onTdpStock()
    runCmd("loq-power tdp stock", "Сбрасываю на stock...")
end

function onUiAuto()
    runCmd("loq-power ui auto", "Экран: auto...")
end

function onUiLow()
    runCmd("loq-power ui low", "Экран: 60Hz...")
end

function onUiFull()
    runCmd("loq-power ui full", "Экран: 144Hz...")
end

function onBatEco()
    runCmd("loq-power battery conservation", "Заряд: ~80% Eco...")
end

function onBatFull()
    runCmd("loq-power battery full", "Заряд: 100% Full...")
end
