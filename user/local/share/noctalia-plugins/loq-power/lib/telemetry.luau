--!nonstrict
-- Telemetry delta sampler, live graph history buffers, fan reader, and full panel snapshot builder.

local json = require("./json.luau")
local presets = require("./presets.luau")
local sys = require("./sys.luau")

local M = {}

M.HIST_MAX_SAMPLES = 24

function M.pushHist(arr, val)
    table.insert(arr, sys.clamp(val, 0.0, 1.0))
    if #arr > M.HIST_MAX_SAMPLES then
        table.remove(arr, 1)
    end
end

function M.paddedHist(arr, fallback)
    if #arr == 0 then
        local v = sys.clamp(fallback or 0.0, 0.0, 1.0)
        return { v, v }
    elseif #arr == 1 then
        return { arr[1], arr[1] }
    end
    return arr
end

function M.readFanInfo(ec)
    local dir = sys.findFanHwmonDir()
    if dir == "" then
        return nil
    end
    local f1 = sys.readNum(dir .. "/fan1_input")
    local f2 = sys.readNum(dir .. "/fan2_input")
    local t1 = sys.readNum(dir .. "/fan1_target")
    local t2 = sys.readNum(dir .. "/fan2_target")
    local div1 = sys.readNum(dir .. "/fan1_div")
    local step = (div1 and div1 >= 50 and div1 <= 500) and math.floor(div1 + 0.5) or sys.FAN_DEFAULT_STEP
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

function M.createTracker()
    local cpuSampler = sys.createCpuUsageSampler()
    local tracker = {
        lastCpuPct = nil,
        prevUptimeMs = nil,
        prevRc6Ms = nil,
        lastIgpuPct = nil,
        prevPkgUj = nil,
        prevIgpuUj = nil,
        lastPkgWatts = nil,
        lastIgpuWatts = nil,
        histCpuTemp = {},
        histGpuTemp = {},
        histCpuWatts = {},
    }

    function tracker.reset()
        cpuSampler.reset()
        tracker.lastCpuPct = nil
        tracker.prevUptimeMs = nil
        tracker.prevRc6Ms = nil
        tracker.lastIgpuPct = nil
        tracker.prevPkgUj = nil
        tracker.prevIgpuUj = nil
        tracker.lastPkgWatts = nil
        tracker.lastIgpuWatts = nil
        tracker.histCpuTemp = {}
        tracker.histGpuTemp = {}
        tracker.histCpuWatts = {}
    end

    function tracker.sample(recordHistory, gpuStats)
        tracker.lastCpuPct = cpuSampler.sample()

        -- iGPU RC6 busyness % + RAPL package / iGPU watts
        local nowMs = sys.readUptimeMs()
        local dir = sys.findIgpuDir()
        local rc6 = (dir ~= "") and sys.readNum(dir .. "/gt/gt0/rc6_residency_ms") or nil
        local pkgUj = sys.readNum(sys.RAPL_PKG_ENERGY)
        local igpuUj = sys.readNum(sys.RAPL_IGPU_ENERGY)

        if nowMs and tracker.prevUptimeMs ~= nil then
            local dtMs = nowMs - tracker.prevUptimeMs
            if dtMs >= 100 then
                if rc6 and tracker.prevRc6Ms ~= nil then
                    local dRc6 = rc6 - tracker.prevRc6Ms
                    if dRc6 >= 0 then
                        local activeRatio = 1.0 - (dRc6 / dtMs)
                        tracker.lastIgpuPct = math.floor(sys.clamp(activeRatio * 100.0, 0.0, 100.0) + 0.5)
                    end
                end
                local dtSec = dtMs / 1000.0
                if pkgUj and tracker.prevPkgUj ~= nil then
                    local dPkg = pkgUj - tracker.prevPkgUj
                    if dPkg < 0 then
                        local maxR = sys.readNum(sys.RAPL_PKG_MAX)
                        if maxR then
                            dPkg = dPkg + maxR
                        end
                    end
                    if dPkg >= 0 then
                        tracker.lastPkgWatts = (dPkg / 1000000.0) / dtSec
                    end
                end
                if igpuUj and tracker.prevIgpuUj ~= nil then
                    local dIgpu = igpuUj - tracker.prevIgpuUj
                    if dIgpu < 0 then
                        local maxR = sys.readNum(sys.RAPL_IGPU_MAX)
                        if maxR then
                            dIgpu = dIgpu + maxR
                        end
                    end
                    if dIgpu >= 0 then
                        tracker.lastIgpuWatts = (dIgpu / 1000000.0) / dtSec
                    end
                end
            end
        end

        if nowMs then
            tracker.prevUptimeMs = nowMs
        end
        if rc6 then
            tracker.prevRc6Ms = rc6
        end
        if pkgUj then
            tracker.prevPkgUj = pkgUj
        end
        if igpuUj then
            tracker.prevIgpuUj = igpuUj
        end

        if recordHistory then
            local cpuT = sys.readCpuTempC()
            if cpuT then
                M.pushHist(tracker.histCpuTemp, (cpuT - 25.0) / 75.0)
            end
            if tracker.lastPkgWatts then
                M.pushHist(tracker.histCpuWatts, tracker.lastPkgWatts / 120.0)
            end
            if gpuStats and gpuStats.temp then
                M.pushHist(tracker.histGpuTemp, (gpuStats.temp - 25.0) / 75.0)
            elseif #tracker.histGpuTemp > 0 then
                M.pushHist(tracker.histGpuTemp, 0.0)
            end
        end
    end

    function tracker.readSnapshot(opt, gpuStats)
        local acMains = sys.readSys(sys.ACAD_PATH) == "1"
        local acUsbc = sys.isUsbcOnline()
        local onAc = acMains or acUsbc
        local srcShort = acMains and "AC" or (acUsbc and "USB-C" or "BAT")
        local srcFull = acMains and "AC (ACAD)" or (acUsbc and "USB-C PD" or "Батарея")

        local stateObj = json.decode(noctalia.readFile(sys.STATE_FILE) or "") or {}
        local cfgObj = json.decode(noctalia.readFile(sys.CONFIG_FILE) or "") or {}

        local ec = sys.readSys(sys.findEcProfilePath())
        local stateMode = type(stateObj.mode) == "string" and stateObj.mode or nil
        local stateTdp = type(stateObj.tdp) == "string" and stateObj.tdp or nil
        local mode, tdp = sys.resolveModeAndTdp(ec, stateMode, stateTdp, onAc)
        local fnqTdp = type(cfgObj.fnq_custom_tdp) == "string" and cfgObj.fnq_custom_tdp or "game-cool"

        local nowMs = sys.readUptimeMs() or 0
        if opt.mode then
            if nowMs < opt.mode.untilMs then
                mode = opt.mode.value
            else
                opt.mode = nil
            end
        end
        if opt.tdp then
            if nowMs < opt.tdp.untilMs then
                tdp = opt.tdp.value
            else
                opt.tdp = nil
            end
        end

        local effectiveEc = ec
        if opt.tdp and nowMs < opt.tdp.untilMs then
            effectiveEc = opt.tdp.value and "custom" or (mode == "low" and "low-power" or mode)
        end

        local presetList, presetsByName = presets.buildPresetsList(cfgObj)

        local cpuTemp = sys.readCpuTempC()
        local turboOn = sys.readSys(sys.NO_TURBO) == "0"
        local raplStr = sys.readRaplStr(true)
        local wmi = presets.readWmiInfo(effectiveEc, nowMs, opt.wmi)

        local powerdOn
        if type(stateObj.powerd) == "boolean" then
            powerdOn = stateObj.powerd
        elseif tdp and presetsByName[tdp] then
            powerdOn = presetsByName[tdp].powerd and onAc
        else
            powerdOn = (mode == "performance") and onAc
        end
        if opt.powerd then
            if nowMs < opt.powerd.untilMs then
                powerdOn = opt.powerd.value
            else
                opt.powerd = nil
            end
        end

        local dir = sys.findIgpuDir()
        local igpuAct = (dir ~= "") and sys.readNum(dir .. "/gt_act_freq_mhz") or nil
        local igpuCur = (dir ~= "") and sys.readNum(dir .. "/gt_cur_freq_mhz") or nil
        local igpuMax = (dir ~= "") and sys.readSys(dir .. "/gt_max_freq_mhz") or ""
        local slpcRaw = (dir ~= "") and sys.readSys(dir .. "/gt/gt0/slpc_power_profile") or ""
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

        local dgpuRt = sys.readSys(sys.DGPU_PCI .. "/power/runtime_status")
        local dgpuState = sys.readSys(sys.DGPU_PCI .. "/power_state")
        local dgpuActive = (dgpuRt ~= "suspended")

        local fanInfo = M.readFanInfo(effectiveEc)
        local mem = sys.readMemInfo()
        local cap = sys.readNum(sys.BAT_DIR .. "/capacity")
        local batStatus = sys.readSys(sys.BAT_DIR .. "/status")
        local batWatts = sys.readBatteryWatts()
        local chargeTypes = sys.readSys(sys.BAT_DIR .. "/charge_types")
        local isConservation = chargeTypes:find("%[Long_Life%]") ~= nil
        local uiOv = sys.readUiOverride()

        if opt.ui then
            if nowMs < opt.ui.untilMs then
                uiOv = opt.ui.value
            else
                opt.ui = nil
            end
        end
        if opt.bat then
            if nowMs < opt.bat.untilMs then
                isConservation = opt.bat.value
            else
                opt.bat = nil
            end
        end
        if opt.fan then
            if nowMs < opt.fan.untilMs then
                if fanInfo then
                    fanInfo.manualTarget = opt.fan.value
                end
            else
                opt.fan = nil
            end
        end

        return {
            onAc = onAc,
            srcShort = srcShort,
            srcFull = srcFull,
            ec = effectiveEc,
            mode = mode,
            tdp = tdp,
            fnqTdp = fnqTdp,
            presets = presetList,
            presetsByName = presetsByName,
            cpuTemp = cpuTemp,
            cpuPct = tracker.lastCpuPct,
            pkgWatts = tracker.lastPkgWatts,
            turboOn = turboOn,
            raplStr = raplStr,
            wmi = wmi,
            powerdOn = powerdOn,
            igpuPct = tracker.lastIgpuPct,
            igpuWatts = tracker.lastIgpuWatts,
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

    return tracker
end

return M
