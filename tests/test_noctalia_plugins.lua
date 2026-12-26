-- Behavioral Lua 5.1 test harness for all Noctalia plugins (local/loq-power, local/smart-gpu, local/battery-power).
-- Simulates Noctalia's isolated VM, lexical relative `require("./...")`, `noctalia.*`, `ui.*`, `panel.*`, and `barWidget.*`.

local REPO = arg[1] or "."
local PLUGINS_DIR = REPO .. "/user/local/share/noctalia-plugins"

local function dirname(path)
    return path:match("^(.*)/[^/]+$") or "."
end

local function normalizePath(path)
    local parts = {}
    for part in path:gmatch("[^/]+") do
        if part == ".." then
            table.remove(parts)
        elseif part ~= "." then
            table.insert(parts, part)
        end
    end
    local prefix = (path:sub(1, 1) == "/") and "/" or ""
    return prefix .. table.concat(parts, "/")
end

local function makeMockUi()
    local u = {}
    for _, name in ipairs({ "row", "column", "label", "glyph", "button", "segmented", "slider", "toggle", "separator", "input", "ring", "graph", "progress" }) do
        u[name] = function(props, children)
            return { kind = name, props = props or {}, children = children or {} }
        end
    end
    return u
end

local function loadPluginScript(entryPath, files, envVars)
    local ranCmds = {}
    local renderedTrees = {}
    local toggledPanels = {}
    local widgetState = { visible = nil, glyph = nil, text = nil, tooltip = nil, color = nil, glyphColor = nil, interval = nil }
    local wantsTicks = false
    local moduleCache = {}

    local env = {}
    setmetatable(env, { __index = _G })

    env.ui = makeMockUi()
    env.barWidget = {
        setVisible = function(v) widgetState.visible = v end,
        setGlyph = function(v) widgetState.glyph = v end,
        setText = function(v) widgetState.text = v end,
        setTooltip = function(v) widgetState.tooltip = v end,
        setColor = function(v) widgetState.color = v end,
        setGlyphColor = function(v) widgetState.glyphColor = v end,
    }
    env.panel = {
        render = function(tree) table.insert(renderedTrees, tree) end,
        setWantsSecondTicks = function(v) wantsTicks = v end,
    }
    env.noctalia = {
        readFile = function(p) return files[p] end,
        setUpdateInterval = function(ms) widgetState.interval = ms end,
        togglePanel = function(id) table.insert(toggledPanels, id) end,
        getenv = function(k) return envVars and envVars[k] or nil end,
        runAsync = function(cmd, cb)
            table.insert(ranCmds, { cmd = cmd, cb = cb })
        end,
    }

    local function makeRequire(currentDir)
        return function(rel)
            assert(
                (rel:sub(1, 2) == "./" or rel:sub(1, 3) == "../") and rel:sub(-5) == ".luau",
                "Noctalia require rule violated: " .. tostring(rel)
            )
            local resolved = normalizePath(currentDir .. "/" .. rel)
            if moduleCache[resolved] ~= nil then
                return moduleCache[resolved]
            end
            local fn, err = loadfile(resolved)
            assert(fn, "Failed to load module " .. resolved .. ": " .. tostring(err))
            local modEnv = setmetatable({ require = makeRequire(dirname(resolved)) }, { __index = env })
            setfenv(fn, modEnv)
            local res = fn()
            moduleCache[resolved] = res
            return res
        end
    end

    env.require = makeRequire(dirname(entryPath))
    local fn, err = loadfile(entryPath)
    assert(fn, "Failed to load entry " .. entryPath .. ": " .. tostring(err))
    setfenv(fn, env)
    fn()

    return {
        env = env,
        ranCmds = ranCmds,
        renderedTrees = renderedTrees,
        toggledPanels = toggledPanels,
        widgetState = widgetState,
        getWantsTicks = function() return wantsTicks end,
    }
end

local function makeBaseFiles()
    return {
        ["/sys/class/power_supply/ACAD/online"] = "1\n",
        ["/sys/class/power_supply/BAT1/capacity"] = "80\n",
        ["/sys/class/power_supply/BAT1/status"] = "Not charging\n",
        ["/sys/class/power_supply/BAT1/charge_types"] = "Fast Standard [Long_Life]\n",
        ["/sys/class/power_supply/BAT1/power_now"] = "0\n",
        ["/sys/class/power_supply/BAT1/energy_now"] = "48000000\n",
        ["/sys/class/power_supply/BAT1/energy_full"] = "60000000\n",
        ["/sys/class/power_supply/BAT1/voltage_now"] = "16200000\n",
        ["/sys/class/platform-profile/platform-profile-0/name"] = "lenovo-wmi-gamezone\n",
        ["/sys/class/platform-profile/platform-profile-0/profile"] = "balanced\n",
        ["/sys/class/hwmon/hwmon2/name"] = "coretemp\n",
        ["/sys/class/hwmon/hwmon2/temp1_input"] = "51000\n",
        ["/sys/class/hwmon/hwmon3/name"] = "lenovo_wmi_other\n",
        ["/sys/class/hwmon/hwmon3/fan1_input"] = "2200\n",
        ["/sys/class/hwmon/hwmon3/fan2_input"] = "2200\n",
        ["/sys/class/hwmon/hwmon3/fan1_target"] = "0\n",
        ["/sys/class/hwmon/hwmon3/fan2_target"] = "0\n",
        ["/sys/class/hwmon/hwmon3/fan1_div"] = "100\n",
        ["/sys/class/drm/card1/device/vendor"] = "0x8086\n",
        ["/sys/class/drm/card1/gt_act_freq_mhz"] = "400\n",
        ["/sys/class/drm/card1/gt_cur_freq_mhz"] = "400\n",
        ["/sys/class/drm/card1/gt_max_freq_mhz"] = "1550\n",
        ["/sys/class/drm/card1/gt/gt0/rc6_residency_ms"] = "10000\n",
        ["/sys/class/drm/card1/gt/gt0/slpc_power_profile"] = "[base] power_saving\n",
        ["/sys/bus/pci/devices/0000:01:00.0/power/runtime_status"] = "suspended\n",
        ["/sys/bus/pci/devices/0000:01:00.0/power_state"] = "D3cold\n",
        ["/sys/class/powercap/intel-rapl:0/constraint_0_power_limit_uw"] = "65000000\n",
        ["/sys/class/powercap/intel-rapl:0/constraint_1_power_limit_uw"] = "125000000\n",
        ["/sys/class/powercap/intel-rapl:0/energy_uj"] = "100000000\n",
        ["/sys/class/powercap/intel-rapl:0/max_energy_range_uj"] = "262143328850\n",
        ["/sys/class/powercap/intel-rapl:0/intel-rapl:0:1/energy_uj"] = "5000000\n",
        ["/sys/class/powercap/intel-rapl:0/intel-rapl:0:1/max_energy_range_uj"] = "262143328850\n",
        ["/sys/devices/system/cpu/cpu0/cpufreq/energy_performance_preference"] = "balance_performance\n",
        ["/sys/devices/system/cpu/intel_pstate/no_turbo"] = "0\n",
        ["/proc/uptime"] = "100.00 200.00\n",
        ["/proc/stat"] = "cpu  100 0 50 850 0 0 0 0 0 0\n",
        ["/proc/meminfo"] = "MemTotal:       32768000 kB\nMemAvailable:   22768000 kB\nSwapTotal:      33554432 kB\nSwapFree:       33000000 kB\n",
        ["/run/loq-power/state.json"] = '{"mode": "balanced", "powerd": false}\n',
        ["/var/lib/loq-power/config.json"] = '{"fnq_custom_tdp": "game-cool", "custom_presets": {"silent-game": {"wmi": {"pl1": 50, "pl2": 75, "cl": 40, "tau": 40, "cpu_temp": 88, "gpu": 80, "ppab": 10, "gpu_temp": 80}, "powerd": true}}}\n',
        ["/sys/class/firmware-attributes/lenovo-wmi-other-0/attributes/ppt_pl1_spl/current_value"] = "55\n",
        ["/sys/class/firmware-attributes/lenovo-wmi-other-0/attributes/ppt_pl1_spl/min_value"] = "50\n",
        ["/sys/class/firmware-attributes/lenovo-wmi-other-0/attributes/ppt_pl1_spl/max_value"] = "85\n",
        ["/sys/class/firmware-attributes/lenovo-wmi-other-0/attributes/ppt_pl1_spl/default_value"] = "55\n",
        ["/sys/class/firmware-attributes/lenovo-wmi-other-0/attributes/ppt_pl2_sppt/current_value"] = "85\n",
        ["/sys/class/firmware-attributes/lenovo-wmi-other-0/attributes/ppt_pl2_sppt/min_value"] = "60\n",
        ["/sys/class/firmware-attributes/lenovo-wmi-other-0/attributes/ppt_pl2_sppt/max_value"] = "157\n",
        ["/sys/class/firmware-attributes/lenovo-wmi-other-0/attributes/ppt_pl2_sppt/default_value"] = "125\n",
        ["/sys/class/firmware-attributes/lenovo-wmi-other-0/attributes/ppt_cpu_cl/current_value"] = "45\n",
        ["/sys/class/firmware-attributes/lenovo-wmi-other-0/attributes/ppt_cpu_cl/min_value"] = "20\n",
        ["/sys/class/firmware-attributes/lenovo-wmi-other-0/attributes/ppt_cpu_cl/max_value"] = "70\n",
        ["/sys/class/firmware-attributes/lenovo-wmi-other-0/attributes/ppt_cpu_cl/default_value"] = "50\n",
        ["/sys/class/firmware-attributes/lenovo-wmi-other-0/attributes/ppt_pl1_tau/current_value"] = "56\n",
        ["/sys/class/firmware-attributes/lenovo-wmi-other-0/attributes/ppt_pl1_tau/min_value"] = "20\n",
        ["/sys/class/firmware-attributes/lenovo-wmi-other-0/attributes/ppt_pl1_tau/max_value"] = "160\n",
        ["/sys/class/firmware-attributes/lenovo-wmi-other-0/attributes/ppt_pl1_tau/default_value"] = "56\n",
        ["/sys/class/firmware-attributes/lenovo-wmi-other-0/attributes/cpu_temp/current_value"] = "97\n",
        ["/sys/class/firmware-attributes/lenovo-wmi-other-0/attributes/cpu_temp/min_value"] = "85\n",
        ["/sys/class/firmware-attributes/lenovo-wmi-other-0/attributes/cpu_temp/max_value"] = "100\n",
        ["/sys/class/firmware-attributes/lenovo-wmi-other-0/attributes/cpu_temp/default_value"] = "97\n",
        ["/sys/class/firmware-attributes/lenovo-wmi-other-0/attributes/gpu_nv_ctgp/current_value"] = "95\n",
        ["/sys/class/firmware-attributes/lenovo-wmi-other-0/attributes/gpu_nv_ctgp/min_value"] = "45\n",
        ["/sys/class/firmware-attributes/lenovo-wmi-other-0/attributes/gpu_nv_ctgp/max_value"] = "100\n",
        ["/sys/class/firmware-attributes/lenovo-wmi-other-0/attributes/gpu_nv_ctgp/default_value"] = "55\n",
        ["/sys/class/firmware-attributes/lenovo-wmi-other-0/attributes/gpu_nv_ppab/current_value"] = "15\n",
        ["/sys/class/firmware-attributes/lenovo-wmi-other-0/attributes/gpu_nv_ppab/min_value"] = "10\n",
        ["/sys/class/firmware-attributes/lenovo-wmi-other-0/attributes/gpu_nv_ppab/max_value"] = "15\n",
        ["/sys/class/firmware-attributes/lenovo-wmi-other-0/attributes/gpu_nv_ppab/default_value"] = "15\n",
        ["/sys/class/firmware-attributes/lenovo-wmi-other-0/attributes/gpu_temp/current_value"] = "87\n",
        ["/sys/class/firmware-attributes/lenovo-wmi-other-0/attributes/gpu_temp/min_value"] = "75\n",
        ["/sys/class/firmware-attributes/lenovo-wmi-other-0/attributes/gpu_temp/max_value"] = "87\n",
        ["/sys/class/firmware-attributes/lenovo-wmi-other-0/attributes/gpu_temp/default_value"] = "87\n",
    }
end

-- 1. Test local/loq-power:status (widget.luau)
do
    local files = makeBaseFiles()
    local w = loadPluginScript(PLUGINS_DIR .. "/loq-power/widget.luau", files)
    w.env.update()
    assert(w.widgetState.text == "Bal", "expected Bal, got " .. tostring(w.widgetState.text))
    assert(w.widgetState.glyph == "bolt")

    w.env.onIpc("set", "game-cool")
    assert(w.widgetState.text == "Game")

    w.env.onClick()
    assert(w.toggledPanels[1] == "local/loq-power:panel")

    w.env.onRightClick()
    assert(#w.ranCmds == 1 and w.ranCmds[1].cmd == "loq-power mode low")
    w.ranCmds[1].cb({ exitCode = 0 })

    -- Switch to custom EC and verify WMI tooltip line
    files["/sys/class/platform-profile/platform-profile-0/profile"] = "custom\n"
    files["/run/loq-power/state.json"] = '{"mode": "performance", "tdp": "silent-game"}\n'
    w.env.onIpc("refresh")
    assert(w.widgetState.text == "silent")
    assert(w.widgetState.tooltip:find("WMI: CPU 55/85W %(97°C%) | GPU 95%+15W %(87°C%)") ~= nil)
end

-- 2. Test local/loq-power:cpu (cpu.luau)
do
    local files = makeBaseFiles()
    local c = loadPluginScript(PLUGINS_DIR .. "/loq-power/cpu.luau", files)
    c.env.update()
    assert(c.widgetState.interval == 600)
    assert(c.widgetState.text:find("51°") ~= nil)

    files["/proc/stat"] = "cpu  150 0 75 900 0 0 0 0 0 0\n"
    c.env.update()
    assert(c.widgetState.interval == 4000)
    assert(c.widgetState.tooltip:find("CPU: 60%%") ~= nil)
end

-- 3. Test local/loq-power:panel (panel.luau + all lib/*.luau modules)
do
    local files = makeBaseFiles()
    local p = loadPluginScript(PLUGINS_DIR .. "/loq-power/panel.luau", files, { XDG_RUNTIME_DIR = "/run/user/1234" })
    p.env.onOpen()
    assert(p.getWantsTicks() == true)
    assert(#p.renderedTrees >= 1)

    -- Switch tabs and verify rendering of all 3 tabs
    p.env.onTabTune()
    p.env.onTabMonitor()
    p.env.onTabMain()

    -- Test keyboard navigation across tabs & controls
    p.env.onKey("Tab", true, false) -- main -> tune
    p.env.onKey("Down", true, false)
    p.env.onKey("Shift+Left", true, false)
    p.env.onKey("3", true, false) -- -> monitor
    p.env.onKey("r", true, false) -- refresh monitor
    p.env.onKey("1", true, false) -- -> main (focused on row 1, col 2 = balanced)
    p.env.onKey("Down", true, false) -- -> row 2, col 2 (max)
    p.env.onKey("Left", true, false) -- -> row 2, col 1 (game-cool)
    p.env.onKey("Return", true, false) -- apply preset 1 (game-cool)
    local foundApply = false
    for _, c in ipairs(p.ranCmds) do
        if c.cmd == "loq-power tdp apply game-cool" then
            foundApply = true
        end
    end
    assert(foundApply, "expected game-cool apply from keyboard Return on preset row")

    -- Test WMI commit enforcing PL2 >= PL1 invariant
    p.env.onWmiCommit_pl1(85)
    local foundPl1 = false
    for _, c in ipairs(p.ranCmds) do
        if c.cmd:find("loq%-power tdp set") and c.cmd:find("%-%-pl1 85") then
            foundPl1 = true
        end
    end
    assert(foundPl1, "expected WMI commit for pl1=85")

    -- Test preset save validation & command build
    p.env.onPresetNameChange("cool-render")
    p.env.onPresetSave()
    local foundSave = false
    for _, c in ipairs(p.ranCmds) do
        if c.cmd:find("^loq%-power tdp save cool%-render ") and c.cmd:find("%-%-apply") then
            foundSave = true
        end
    end
    assert(foundSave, "expected preset save command for cool-render")

    -- Test fan controls, programmatic slider onChange echo suppression, & IPC
    local function findNode(tree, pred)
        if type(tree) ~= "table" then
            return nil
        end
        if pred(tree) then
            return tree
        end
        for _, child in ipairs(tree.children or {}) do
            local found = findNode(child, pred)
            if found then
                return found
            end
        end
        return nil
    end
    local function findAutoBtn(tree)
        return findNode(tree, function(n)
            return n.kind == "button" and n.props.onClick == "onFanAuto"
        end)
    end

    -- Simulate live fan RPM changing in Auto mode and Noctalia echoing onChange(newVal)
    files["/sys/class/hwmon/hwmon3/fan1_input"] = "2400\n"
    p.env.update()
    p.env.onFanSliderChange(2400)
    local autoBtnAfterEcho = findAutoBtn(p.renderedTrees[#p.renderedTrees])
    assert(autoBtnAfterEcho and autoBtnAfterEcho.props.variant == "primary", "programmatic slider echo must not knock Auto off")

    -- Real user drag to a different RPM sets draft (Auto becomes default) and commits
    p.env.onFanSliderChange(3600)
    local autoBtnDraft = findAutoBtn(p.renderedTrees[#p.renderedTrees])
    assert(autoBtnDraft and autoBtnDraft.props.variant == "default", "manual drag must switch Auto button to default")
    p.env.onFanSliderCommit(3600)

    -- Clicking Auto resets slider back to live RPM; echo of live RPM must keep Auto primary
    p.env.onFanAuto()
    p.env.onFanSliderChange(2400)
    local autoBtnAfterReset = findAutoBtn(p.renderedTrees[#p.renderedTrees])
    assert(autoBtnAfterReset and autoBtnAfterReset.props.variant == "primary", "Auto button must stay primary after onFanAuto + slider echo")

    -- Verify Noctalia Control Center button styling & native ui.segmented controls
    local function collectNodes(tree, pred, acc)
        acc = acc or {}
        if type(tree) ~= "table" then
            return acc
        end
        if pred(tree) then
            table.insert(acc, tree)
        end
        for _, child in ipairs(tree.children or {}) do
            collectNodes(child, pred, acc)
        end
        return acc
    end

    local mainTree = p.renderedTrees[#p.renderedTrees]
    local tabSeg = findNode(mainTree, function(n)
        return n.kind == "segmented" and n.props.onChange == "onTabChange"
    end)
    assert(tabSeg and tabSeg.props.selectedIndex == 0, "main tab segmented control must use 0-based selectedIndex 0")
    local uiSeg = findNode(mainTree, function(n)
        return n.kind == "segmented" and n.props.onChange == "onUiChange"
    end)
    assert(uiSeg and uiSeg.props.selectedIndex == 0, "auto display segmented control must use 0-based selectedIndex 0")

    local mainButtons = collectNodes(mainTree, function(n) return n.kind == "button" end)
    for _, btn in ipairs(mainButtons) do
        assert(btn.props.variant ~= "secondary", "unexpected 'secondary' button variant on main tab: " .. tostring(btn.props.text))
        if btn.props.text == "−" or btn.props.text == "+" then
            assert(btn.props.variant == "outline", "stepper button must use outline variant")
        end
    end

    -- Verify keyboard focus uses Noctalia secondary role (not primary)
    p.env.onKey("Down", true, false) -- move focus to an inactive tile
    local focusedTile = findNode(p.renderedTrees[#p.renderedTrees], function(n)
        return n.kind == "column" and n.props.border == "secondary" and n.props.borderWidth == 2
    end)
    assert(focusedTile ~= nil, "keyboard focus must use secondary border ring")

    -- Test native ui.segmented callbacks (index string + value string from Noctalia C++)
    p.env.onTabChange("1", "tune")
    local tuneTabSeg = findNode(p.renderedTrees[#p.renderedTrees], function(n)
        return n.kind == "segmented" and n.props.onChange == "onTabChange"
    end)
    assert(tuneTabSeg and tuneTabSeg.props.selectedIndex == 1, "tune tab must set selectedIndex 1")

    -- Select custom preset to verify Delete button uses destructive variant and no secondary buttons exist
    p.env.onPresetNameChange("silent-game")
    local tuneTree = p.renderedTrees[#p.renderedTrees]
    local delBtn = findNode(tuneTree, function(n)
        return n.kind == "button" and n.props.onClick == "onPresetDelete"
    end)
    assert(delBtn and delBtn.props.variant == "destructive", "Delete preset button must use destructive variant")
    local tuneButtons = collectNodes(tuneTree, function(n) return n.kind == "button" end)
    for _, btn in ipairs(tuneButtons) do
        assert(btn.props.variant ~= "secondary", "unexpected 'secondary' button variant on tune tab: " .. tostring(btn.props.text))
    end

    p.env.onTabChange("0", "main")
    local function lastCmd()
        return p.ranCmds[#p.ranCmds] and p.ranCmds[#p.ranCmds].cmd or nil
    end
    p.env.onUiChange("1", "low")
    assert(lastCmd() == "loq-power ui low", "expected ui low from onUiChange, got " .. tostring(lastCmd()))
    p.env.onUiChange("2", "full")
    assert(lastCmd() == "loq-power ui full", "expected ui full from onUiChange, got " .. tostring(lastCmd()))
    p.env.onUiChange("0", "auto")
    assert(lastCmd() == "loq-power ui auto", "expected ui auto from onUiChange, got " .. tostring(lastCmd()))

    -- Test ui.toggle string payloads ("true"/"false" from Noctalia C++ Toggle) and boolean payloads (from keyboard nav)

    p.env.onBatToggle("false")
    assert(lastCmd() == "loq-power battery full", "expected battery full for string 'false', got " .. tostring(lastCmd()))
    p.env.onBatToggle("true")
    assert(lastCmd() == "loq-power battery conservation", "expected battery conservation for string 'true', got " .. tostring(lastCmd()))
    p.env.onBatToggle(false)
    assert(lastCmd() == "loq-power battery full", "expected battery full for boolean false, got " .. tostring(lastCmd()))
    p.env.onBatToggle(true)
    assert(lastCmd() == "loq-power battery conservation", "expected battery conservation for boolean true, got " .. tostring(lastCmd()))

    p.env.onPowerdToggle("true")
    assert(lastCmd() == "loq-power gpu powerd on", "expected powerd on for string 'true', got " .. tostring(lastCmd()))
    p.env.onPowerdToggle("false")
    assert(lastCmd() == "loq-power gpu powerd off", "expected powerd off for string 'false', got " .. tostring(lastCmd()))
    p.env.onPowerdToggle(true)
    assert(lastCmd() == "loq-power gpu powerd on", "expected powerd on for boolean true, got " .. tostring(lastCmd()))
    p.env.onPowerdToggle(false)
    assert(lastCmd() == "loq-power gpu powerd off", "expected powerd off for boolean false, got " .. tostring(lastCmd()))

    p.env.onIpc("set", "low")
    p.env.onIpc("refresh")
    p.env.onClose()
    assert(p.getWantsTicks() == false)
end

-- 4. Test local/smart-gpu (widget.luau)
do
    local files = makeBaseFiles()
    local g = loadPluginScript(PLUGINS_DIR .. "/smart-gpu/widget.luau", files)
    g.env.update()
    assert(g.widgetState.text == "")
    assert(g.widgetState.tooltip:find("D3cold") ~= nil)
end

-- 5. Test local/battery-power (widget.luau)
do
    local files = makeBaseFiles()
    files["/sys/class/power_supply/ACAD/online"] = "0\n"
    files["/sys/class/power_supply/BAT1/status"] = "Discharging\n"
    files["/sys/class/power_supply/BAT1/power_now"] = "8500000\n"
    local b = loadPluginScript(PLUGINS_DIR .. "/battery-power/widget.luau", files)
    b.env.update()
    assert(b.widgetState.text == "80% · 8.5W", "expected '80% · 8.5W', got " .. tostring(b.widgetState.text))
    assert(b.widgetState.tooltip:find("Осталось:") ~= nil)

    -- Transition from Long_Life to Standard while EC has not yet flipped status to Charging
    files["/sys/class/power_supply/ACAD/online"] = "1\n"
    files["/sys/class/power_supply/BAT1/capacity"] = "78\n"
    files["/sys/class/power_supply/BAT1/status"] = "Not charging\n"
    files["/sys/class/power_supply/BAT1/charge_types"] = "Fast [Standard] Long_Life\n"
    files["/sys/class/power_supply/BAT1/power_now"] = "0\n"
    b.env.onIpc("refresh")
    assert(b.widgetState.glyph == "plug", "expected plug glyph in Standard non-charging state, got " .. tostring(b.widgetState.glyph))
    assert(b.widgetState.interval == 2000, "expected fast 2s poll while waiting for charge start, got " .. tostring(b.widgetState.interval))
end

print("ALL NOCTALIA LUAU PLUGIN TESTS PASSED!")
