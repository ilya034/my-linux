--!nonstrict
-- LOQ Power & Telemetry Interactive Popup Panel for Noctalia (v2.1)
-- Modular orchestrator delegating sysfs, presets, telemetry, tab UIs, and keyboard nav to `./lib/*.luau`.
-- 0 background wakeups when closed; 100% RTD3-safe on battery (never wakes RTX 5060 or S70 NVMe).

local keyboard = require("./lib/keyboard.luau")
local presets = require("./lib/presets.luau")
local sys = require("./lib/sys.luau")
local tabMain = require("./lib/tab_main.luau")
local tabMonitor = require("./lib/tab_monitor.luau")
local tabTune = require("./lib/tab_tune.luau")
local telemetry = require("./lib/telemetry.luau")
local uiCommon = require("./lib/ui_common.luau")

local tracker = telemetry.createTracker()

local st = {
    isOpen = false,
    openTicks = 0,
    openSession = 0,
    nativeTicksWorking = false,
    cmdSeq = 0,
    statusNote = nil,
    errorNote = nil,

    activeTab = "main", -- "main" | "tune" | "monitor"
    fanDraftRpm = nil,
    fanStepSeq = 0,
    lastFanInfo = nil,
    lastRenderedFanSliderVal = nil,
    lastSnapshot = nil,
    renderedPresets = {},

    wmiDrafts = {},
    wmiStepSeq = {},
    lastRenderedWmiVals = {},
    presetNameDraft = "",
    presetNameTouched = false,
    presetInputRev = 0,

    kbActive = false,
    kbMainRow = 1,
    kbMainCol = 1,
    kbTuneIdx = 1,

    gpuPollInFlight = false,
    gpuStats = nil,
    gpuTick = 0,
    lastGpuPollTick = -10,
    gpuCooldownTicks = 4,

    opt = {
        mode = nil,
        tdp = nil,
        ui = nil,
        bat = nil,
        fan = nil,
        wmi = {},
        powerd = nil,
    },
}

local render

-- ============================================================================
-- Optimistic State & Async Command Execution
-- ============================================================================

local function clearOptimistic(scope)
    local opt = st.opt
    if not scope or scope == "all" or scope == "mode" then
        opt.mode = nil
        opt.tdp = nil
    end
    if not scope or scope == "all" or scope == "tdp" then
        opt.tdp = nil
    end
    if not scope or scope == "all" or scope == "ui" then
        opt.ui = nil
    end
    if not scope or scope == "all" or scope == "bat" then
        opt.bat = nil
    end
    if not scope or scope == "all" or scope == "fan" then
        opt.fan = nil
    end
    if not scope or scope == "all" or scope == "wmi" then
        opt.wmi = {}
    end
    if not scope or scope == "all" or scope == "powerd" then
        opt.powerd = nil
    end
end

local function setOptimistic(patch, ttlMs)
    if not patch then
        return
    end
    local opt = st.opt
    local nowMs = sys.readUptimeMs() or 0
    local untilMs = nowMs + (ttlMs or 4000)
    if patch.mode ~= nil then
        opt.mode = { value = patch.mode, untilMs = untilMs }
    end
    if patch.clearTdp then
        opt.tdp = { value = nil, untilMs = untilMs }
    elseif patch.tdp ~= nil then
        opt.tdp = { value = patch.tdp, untilMs = untilMs }
    end
    if patch.ui ~= nil then
        opt.ui = { value = patch.ui, untilMs = untilMs }
    end
    if patch.batEco ~= nil then
        opt.bat = { value = patch.batEco, untilMs = untilMs }
    end
    if patch.clearFan then
        opt.fan = { value = nil, untilMs = untilMs }
    elseif patch.fan ~= nil then
        opt.fan = { value = patch.fan, untilMs = untilMs }
    end
    if patch.wmi ~= nil then
        for k, v in pairs(patch.wmi) do
            opt.wmi[k] = { value = v, untilMs = untilMs }
        end
    end
    if patch.powerd ~= nil then
        opt.powerd = { value = patch.powerd, untilMs = untilMs }
    end
end

local function runCmd(cmd, note, optPatch, keepUntilRefresh, scope)
    st.cmdSeq = st.cmdSeq + 1
    local mySeq = st.cmdSeq
    if optPatch then
        setOptimistic(optPatch, keepUntilRefresh and 4500 or 2800)
    end
    st.statusNote = note
    st.errorNote = nil
    render()
    noctalia.runAsync(cmd, function(res)
        if mySeq ~= st.cmdSeq then
            return
        end
        if res and res.exitCode ~= 0 then
            clearOptimistic(scope or "all")
            local err = sys.trim(res.stderr or res.stdout or "")
            st.statusNote = nil
            st.errorNote = "Ошибка: " .. (err ~= "" and err or ("exit " .. tostring(res.exitCode)))
        else
            st.statusNote = nil
            st.errorNote = nil
            if not keepUntilRefresh then
                clearOptimistic(scope)
            end
        end
        if st.isOpen then
            render()
        end
    end)
end

local function pollNvidiaIfActiveOnAc(force)
    local rt = sys.readSys(sys.DGPU_PCI .. "/power/runtime_status")
    if rt == "suspended" or not sys.isOnAc() then
        st.gpuStats = nil
        st.gpuCooldownTicks = 4
        return
    end
    if st.gpuPollInFlight then
        return
    end
    if not force and (st.gpuTick - st.lastGpuPollTick) < st.gpuCooldownTicks then
        return
    end
    st.gpuPollInFlight = true
    st.lastGpuPollTick = st.gpuTick
    noctalia.runAsync(
        "nvidia-smi --query-gpu=temperature.gpu,utilization.gpu,power.draw,memory.used,memory.total --format=csv,noheader,nounits",
        function(res)
            st.gpuPollInFlight = false
            if res and res.exitCode == 0 and res.stdout then
                local line = sys.trim(res.stdout)
                local t, u, p, mu, mt = line:match("^([^,]+),%s*([^,]+),%s*([^,]+),%s*([^,]+),%s*(.+)$")
                if tonumber(t) then
                    local util = math.floor((tonumber(u) or 0) + 0.5)
                    local watts = tonumber(p)
                    st.gpuStats = {
                        temp = math.floor(tonumber(t) + 0.5),
                        util = util,
                        watts = watts,
                        vramUsed = tonumber(mu),
                        vramTotal = tonumber(mt),
                    }
                    st.gpuCooldownTicks = (util >= 5 or (watts and watts >= 20)) and 1 or 4
                    if st.isOpen then
                        render()
                    end
                    return
                end
            end
            st.gpuCooldownTicks = 4
        end
    )
end

local function takeSnapshot()
    local s = tracker.readSnapshot(st.opt, st.gpuStats)
    st.lastFanInfo = s.fanInfo
    st.lastSnapshot = s
    st.renderedPresets = s.presets
    return s
end

-- ============================================================================
-- Main Render
-- ============================================================================

render = function()
    if not st.isOpen then
        return
    end
    local s = takeSnapshot()

    if s.fanInfo and s.fanInfo.writable then
        st.lastRenderedFanSliderVal = tabMain.effectiveFanRpm(s.fanInfo, st.fanDraftRpm)
    else
        st.lastRenderedFanSliderVal = nil
    end
    st.lastRenderedWmiVals = {}
    if s.wmi and s.wmi.available then
        for _, spec in ipairs(presets.WMI_SPECS) do
            if s.wmi.bounds[spec.key] and s.wmi.bounds[spec.key].exists then
                st.lastRenderedWmiVals[spec.key] = tabTune.effectiveWmiValue(s, st.wmiDrafts, spec.key)
            end
        end
    end

    if not st.presetNameTouched then
        if s.tdp and s.tdp ~= "custom" and s.presetsByName[s.tdp] and st.presetNameDraft ~= s.tdp then
            st.presetNameDraft = s.tdp
            st.presetInputRev = st.presetInputRev + 1
        end
    end

    local root = {
        uiCommon.buildHeader(s, st.activeTab, st.statusNote),
    }

    if st.activeTab == "monitor" then
        table.insert(root, tabMonitor.buildMonitorTab(s, tracker))
    elseif st.activeTab == "tune" then
        table.insert(root, tabTune.buildTuneTab(s, st))
    else
        for _, child in ipairs(tabMain.buildMainTab(s, st)) do
            table.insert(root, child)
        end
    end

    if st.errorNote then
        table.insert(root, ui.label({ text = st.errorNote, fontSize = 11, color = "error" }))
    end

    local kbHint
    if st.activeTab == "tune" then
        kbHint = "Tab / 1–3 вкладки · ↑↓ параметр · ←→ шаг (Shift ±1) · Ctrl+S сохранить · Ctrl+R сток · Esc закрыть"
    elseif st.activeTab == "monitor" then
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
    tracker.sample(true, st.gpuStats)
    st.gpuTick = st.gpuTick + 1
    pollNvidiaIfActiveOnAc(false)
    render()
end

local function scheduleFallbackTick(sid, delaySec)
    noctalia.runAsync("sleep " .. delaySec, function()
        if not st.isOpen or sid ~= st.openSession or st.nativeTicksWorking then
            return
        end
        refreshTelemetryTick()
        scheduleFallbackTick(sid, sys.isOnAc() and "3" or "4")
    end)
end

function onOpen()
    st.isOpen = true
    st.openSession = st.openSession + 1
    local sid = st.openSession
    st.statusNote = nil
    st.errorNote = nil
    st.fanDraftRpm = nil
    st.wmiDrafts = {}
    st.presetNameTouched = false
    st.kbActive = false
    st.kbTuneIdx = 1
    st.openTicks = 0
    st.gpuTick = 0
    st.lastGpuPollTick = -10
    st.gpuCooldownTicks = 4
    tracker.reset()
    tracker.sample(true, st.gpuStats)
    setPanelTicks(true)
    pollNvidiaIfActiveOnAc(true)
    local s0 = takeSnapshot()
    tabMain.syncMainFocusToActive(s0, st)
    render()
    scheduleFallbackTick(sid, "0.4")
end

function onClose()
    st.isOpen = false
    st.openSession = st.openSession + 1
    st.fanDraftRpm = nil
    st.lastRenderedFanSliderVal = nil
    st.wmiDrafts = {}
    st.lastRenderedWmiVals = {}
    st.kbActive = false
    setPanelTicks(false)
end

function update()
    if not st.isOpen then
        return
    end
    st.nativeTicksWorking = true
    st.openTicks = st.openTicks + 1
    local stride = sys.isOnAc() and 3 or 4
    if st.openTicks > 1 and ((st.openTicks - 1) % stride ~= 0) then
        return
    end
    refreshTelemetryTick()
end

function onIpc(event, payload)
    if event == "set" and payload then
        local key = sys.trim(tostring(payload))
        if key == "low" or key == "balanced" or key == "performance" then
            setOptimistic({ mode = key, clearTdp = true, clearFan = true }, 4500)
        elseif key ~= "" then
            setOptimistic({ mode = "performance", tdp = key }, 4500)
        end
        if st.isOpen then
            render()
        end
    elseif event == "refresh" then
        clearOptimistic("mode")
        clearOptimistic("fan")
        clearOptimistic("wmi")
        clearOptimistic("powerd")
        clearOptimistic("bat")
        st.fanDraftRpm = nil
        st.statusNote = nil
        if st.isOpen then
            pollNvidiaIfActiveOnAc(false)
            render()
        end
    end
end

-- ============================================================================
-- Control Callbacks: Tabs, Modes, Presets, UI, Battery
-- ============================================================================

local TAB_BY_INDEX = { [0] = "main", [1] = "tune", [2] = "monitor" }
local UI_BY_INDEX = { [0] = "auto", [1] = "low", [2] = "full" }

local function resolveSegmentedValue(idxOrVal, maybeVal, byIndex, validSet)
    local rawVal = (maybeVal ~= nil and tostring(maybeVal) ~= "") and sys.trim(tostring(maybeVal)) or nil
    if rawVal and validSet[rawVal] then
        return rawVal
    end
    local rawFirst = (idxOrVal ~= nil) and sys.trim(tostring(idxOrVal)) or ""
    if validSet[rawFirst] then
        return rawFirst
    end
    local num = tonumber(rawFirst)
    if num ~= nil then
        return byIndex[math.floor(num + 0.5)]
    end
    return nil
end

function onTabMain()
    st.activeTab = "main"
    render()
end

function onTabTune()
    st.activeTab = "tune"
    render()
end

function onTabMonitor()
    st.activeTab = "monitor"
    render()
end

function onTabChange(idxOrVal, maybeVal)
    local nextTab = resolveSegmentedValue(idxOrVal, maybeVal, TAB_BY_INDEX, { main = true, tune = true, monitor = true })
    if not nextTab or nextTab == st.activeTab then
        return
    end
    st.activeTab = nextTab
    render()
end

function onModeLow()
    st.wmiDrafts = {}
    runCmd("loq-power mode low", "Переключаю на Low...", { mode = "low", clearTdp = true, clearFan = true, powerd = false }, true, "mode")
end

function onModeBalanced()
    st.wmiDrafts = {}
    runCmd("loq-power mode balanced", "Переключаю на Balanced...", { mode = "balanced", clearTdp = true, clearFan = true, powerd = false }, true, "mode")
end

function onModePerf()
    st.wmiDrafts = {}
    runCmd("loq-power mode performance", "Переключаю на Performance...", { mode = "performance", clearTdp = true, clearFan = true, powerd = sys.isOnAc() }, true, "mode")
end

function onTdpStock()
    st.wmiDrafts = {}
    runCmd("loq-power tdp stock", "Сбрасываю в сток EC...", { clearTdp = true, clearFan = true }, false, "mode")
end

local function applyPresetByIndex(idx)
    local p = st.renderedPresets[idx]
    if not p then
        return
    end
    st.wmiDrafts = {}
    st.presetNameDraft = p.name
    st.presetNameTouched = true
    st.presetInputRev = st.presetInputRev + 1
    runCmd(
        "loq-power tdp apply " .. p.name,
        "Применяю " .. p.name .. "...",
        { mode = "performance", tdp = p.name, wmi = p.wmi, powerd = p.powerd and sys.isOnAc() },
        false,
        "mode"
    )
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

function onTunePick1() applyPresetByIndex(1) end
function onTunePick2() applyPresetByIndex(2) end
function onTunePick3() applyPresetByIndex(3) end
function onTunePick4() applyPresetByIndex(4) end
function onTunePick5() applyPresetByIndex(5) end
function onTunePick6() applyPresetByIndex(6) end
function onTunePick7() applyPresetByIndex(7) end
function onTunePick8() applyPresetByIndex(8) end
function onTunePick9() applyPresetByIndex(9) end
function onTunePick10() applyPresetByIndex(10) end
function onTunePick11() applyPresetByIndex(11) end
function onTunePick12() applyPresetByIndex(12) end
function onTunePick13() applyPresetByIndex(13) end
function onTunePick14() applyPresetByIndex(14) end
function onTunePick15() applyPresetByIndex(15) end

function onUiAuto()
    runCmd("loq-power ui auto", "Экран: Auto...", { ui = "auto" }, false, "ui")
end

function onUiLow()
    runCmd("loq-power ui low", "Экран: 60Hz...", { ui = "low" }, false, "ui")
end

function onUiFull()
    runCmd("loq-power ui full", "Экран: 144Hz...", { ui = "full" }, false, "ui")
end

function onUiChange(idxOrVal, maybeVal)
    local nextUi = resolveSegmentedValue(idxOrVal, maybeVal, UI_BY_INDEX, { auto = true, low = true, full = true })
    if not nextUi then
        return
    end
    if st.lastSnapshot and st.lastSnapshot.uiOv == nextUi then
        return
    end
    if nextUi == "auto" then
        onUiAuto()
    elseif nextUi == "low" then
        onUiLow()
    else
        onUiFull()
    end
end

function onBatToggle(checked)
    if sys.parseBool(checked) then
        runCmd("loq-power battery conservation", "Заряд: 80% Eco...", { batEco = true }, false, "bat")
    else
        runCmd("loq-power battery full", "Заряд: 100% Full...", { batEco = false }, false, "bat")
    end
end

-- ============================================================================
-- Real-time WMI Tuner & Preset Editor Callbacks
-- ============================================================================

local function commitWmiChanges(changes, noteText)
    local parts = { "loq-power", "tdp", "set" }
    local optPatchWmi = {}
    for _, spec in ipairs(presets.WMI_SPECS) do
        local v = changes[spec.key]
        if v ~= nil then
            table.insert(parts, spec.flag)
            table.insert(parts, tostring(v))
            optPatchWmi[spec.key] = v
            st.wmiDrafts[spec.key] = nil
        end
    end
    if #parts <= 3 then
        return
    end
    table.insert(parts, "--no-notify")
    local patch = { tdp = "custom", wmi = optPatchWmi }
    if (changes.gpu and changes.gpu > 45) or changes.ppab ~= nil then
        if sys.isOnAc() then
            patch.powerd = true
        end
    end
    runCmd(table.concat(parts, " "), noteText or "Применяю WMI...", patch, false, "wmi")
end

local function handleWmiSlide(key, val)
    if not st.isOpen then
        return
    end
    local num = tonumber(val)
    local s = st.lastSnapshot
    if not num or not s or not s.wmi.bounds[key] then
        return
    end
    local b = s.wmi.bounds[key]
    local nextVal = sys.clamp(math.floor(num + 0.5), b.min, b.max)
    if nextVal == st.lastRenderedWmiVals[key] then
        return
    end
    st.wmiDrafts[key] = nextVal
    render()
end

local function handleWmiCommit(key, val)
    st.wmiStepSeq[key] = (st.wmiStepSeq[key] or 0) + 1
    local s = st.lastSnapshot
    if not s or not s.wmi.bounds[key] then
        return
    end
    local b = s.wmi.bounds[key]
    local num = tonumber(val) or st.wmiDrafts[key] or s.wmi.values[key]
    if not num then
        return
    end
    local target = sys.clamp(math.floor(num + 0.5), b.min, b.max)
    local changes = { [key] = target }

    if key == "pl1" then
        local curPl2 = tabTune.effectiveWmiValue(s, st.wmiDrafts, "pl2")
        if curPl2 < target then
            changes.pl2 = sys.clamp(target, s.wmi.bounds.pl2.min, s.wmi.bounds.pl2.max)
        end
    elseif key == "pl2" then
        local curPl1 = tabTune.effectiveWmiValue(s, st.wmiDrafts, "pl1")
        if curPl1 > target then
            changes.pl1 = sys.clamp(target, s.wmi.bounds.pl1.min, s.wmi.bounds.pl1.max)
        end
    end

    local spec = presets.WMI_SPEC_BY_KEY[key]
    commitWmiChanges(changes, string.format("%s: %d %s...", spec.label, target, spec.unit))
end

local function handleWmiStep(key, delta)
    local s = st.lastSnapshot
    if not s or not s.wmi.bounds[key] then
        return
    end
    local b = s.wmi.bounds[key]
    local cur = tabTune.effectiveWmiValue(s, st.wmiDrafts, key)
    local nextVal = sys.clamp(cur + delta, b.min, b.max)
    st.wmiDrafts[key] = nextVal
    st.wmiStepSeq[key] = (st.wmiStepSeq[key] or 0) + 1
    local myStep = st.wmiStepSeq[key]
    local mySession = st.openSession
    render()
    noctalia.runAsync("sleep 0.28", function()
        if not st.isOpen or mySession ~= st.openSession or myStep ~= st.wmiStepSeq[key] then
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
    local s = st.lastSnapshot
    if not s or not s.wmi.available then
        return
    end
    local changes = {}
    for _, spec in ipairs(presets.WMI_SPECS) do
        if s.wmi.bounds[spec.key].exists then
            changes[spec.key] = tabTune.effectiveWmiValue(s, st.wmiDrafts, spec.key)
        end
    end
    commitWmiChanges(changes, "Активирую Custom WMI...")
end

function onPowerdToggle(checked)
    local on = sys.parseBool(checked)
    runCmd(
        "loq-power gpu powerd " .. (on and "on" or "off"),
        on and "Запускаю nvidia-powerd..." or "Останавливаю nvidia-powerd...",
        { powerd = on },
        false,
        "powerd"
    )
end

function onTuneNewPreset()
    st.presetNameDraft = ""
    st.presetNameTouched = true
    st.presetInputRev = st.presetInputRev + 1
    st.errorNote = nil
    render()
end

function onPresetNameChange(val)
    st.presetNameDraft = tostring(val or "")
    st.presetNameTouched = true
    st.errorNote = nil
    render()
end

function onPresetSave()
    local s = st.lastSnapshot
    if not s or not s.wmi.available then
        return
    end
    local ok, name = presets.isValidPresetName(st.presetNameDraft)
    if not ok then
        st.errorNote = "Имя пресета: a-z, 0-9, '-' или '_' (до 20 символов, не служебное)"
        render()
        return
    end

    local parts = { "loq-power", "tdp", "save", name }
    local savedWmi = {}
    for _, spec in ipairs(presets.WMI_SPECS) do
        if s.wmi.bounds[spec.key].exists then
            local v = tabTune.effectiveWmiValue(s, st.wmiDrafts, spec.key)
            savedWmi[spec.key] = v
            table.insert(parts, spec.flag)
            table.insert(parts, tostring(v))
        end
    end
    table.insert(parts, "--powerd")
    table.insert(parts, s.powerdOn and "on" or "off")
    table.insert(parts, "--apply")
    table.insert(parts, "--no-notify")

    st.presetNameDraft = name
    st.presetNameTouched = true
    st.wmiDrafts = {}
    runCmd(
        table.concat(parts, " "),
        "Сохраняю пресет «" .. name .. "»...",
        { mode = "performance", tdp = name, wmi = savedWmi, powerd = s.powerdOn and sys.isOnAc() },
        false,
        "mode"
    )
end

function onPresetSetFnq()
    local ok, name = presets.isValidPresetName(st.presetNameDraft)
    local s = st.lastSnapshot
    if not ok or not s or not s.presetsByName[name] then
        return
    end
    runCmd("loq-power tdp default " .. name, "Fn+Q custom → " .. name .. "...", nil, false, "all")
end

function onPresetDelete()
    local ok, name = presets.isValidPresetName(st.presetNameDraft)
    local s = st.lastSnapshot
    if not ok or not s then
        return
    end
    local target = s.presetsByName[name]
    if not target then
        return
    end
    if not target.builtin then
        st.presetNameDraft = ""
        st.presetNameTouched = true
        st.presetInputRev = st.presetInputRev + 1
    end
    local msg = target.builtin and ("Сбрасываю «" .. name .. "»...") or ("Удаляю «" .. name .. "»...")
    runCmd("loq-power tdp delete " .. name, msg, nil, false, "all")
end

-- ============================================================================
-- Fan 100 RPM Precision Controls
-- ============================================================================

local function commitFanRpm(rpm)
    local step = (st.lastFanInfo and st.lastFanInfo.step) or sys.FAN_DEFAULT_STEP
    local target = sys.clamp(sys.roundStep(rpm, step), sys.FAN_MIN_RPM, sys.FAN_MAX_RPM)
    st.fanDraftRpm = nil
    runCmd(
        "loq-power fan " .. tostring(target),
        string.format("Кулеры: %d RPM...", target),
        { fan = target },
        false,
        "fan"
    )
end

function onFanAuto()
    st.fanStepSeq = st.fanStepSeq + 1
    st.fanDraftRpm = nil
    runCmd("loq-power fan auto", "Кулеры: Auto (EC)...", { clearFan = true }, false, "fan")
end

function onFanSliderChange(val)
    if not st.isOpen then
        return
    end
    local num = tonumber(val)
    if not num then
        return
    end
    local step = (st.lastFanInfo and st.lastFanInfo.step) or sys.FAN_DEFAULT_STEP
    local nextRpm = sys.clamp(sys.roundStep(num, step), sys.FAN_MIN_RPM, sys.FAN_MAX_RPM)
    -- Ignore programmatic onChange echoes fired when render() updates slider.value (e.g. live RPM in Auto mode or after Auto reset)
    if nextRpm == st.lastRenderedFanSliderVal then
        return
    end
    st.fanDraftRpm = nextRpm
    render()
end

function onFanSliderCommit(val)
    st.fanStepSeq = st.fanStepSeq + 1
    local num = tonumber(val) or st.fanDraftRpm
    if not num then
        return
    end
    commitFanRpm(num)
end

local function stepFan(delta)
    local step = (st.lastFanInfo and st.lastFanInfo.step) or sys.FAN_DEFAULT_STEP
    local base = tabMain.effectiveFanRpm(st.lastFanInfo, st.fanDraftRpm)
    local nextRpm = sys.clamp(sys.roundStep(base + delta, step), sys.FAN_MIN_RPM, sys.FAN_MAX_RPM)
    st.fanDraftRpm = nextRpm
    st.fanStepSeq = st.fanStepSeq + 1
    local myStep = st.fanStepSeq
    local mySession = st.openSession
    render()
    noctalia.runAsync("sleep 0.28", function()
        if not st.isOpen or mySession ~= st.openSession or myStep ~= st.fanStepSeq then
            return
        end
        commitFanRpm(nextRpm)
    end)
end

function onFanStepDown()
    local step = (st.lastFanInfo and st.lastFanInfo.step) or sys.FAN_DEFAULT_STEP
    stepFan(-step)
end

function onFanStepUp()
    local step = (st.lastFanInfo and st.lastFanInfo.step) or sys.FAN_DEFAULT_STEP
    stepFan(step)
end

-- ============================================================================
-- Keyboard Navigation Entrypoint
-- ============================================================================

local kbActions = {
    readSnapshot = takeSnapshot,
    render = render,
    tdpStock = onTdpStock,
    presetSave = onPresetSave,
    refreshMonitor = function()
        pollNvidiaIfActiveOnAc(true)
        refreshTelemetryTick()
    end,
    fanStepDown = onFanStepDown,
    fanStepUp = onFanStepUp,
    fanAuto = onFanAuto,
    uiAuto = onUiAuto,
    uiLow = onUiLow,
    uiFull = onUiFull,
    batToggle = onBatToggle,
    modeLow = onModeLow,
    modeBalanced = onModeBalanced,
    modePerf = onModePerf,
    applyPresetByIndex = applyPresetByIndex,
    powerdToggle = onPowerdToggle,
    wmiStep = handleWmiStep,
    wmiApplyAll = onWmiApplyAll,
}

function onKey(chord, pressed, repeated)
    keyboard.handleKey(st, kbActions, chord, pressed, repeated)
end
