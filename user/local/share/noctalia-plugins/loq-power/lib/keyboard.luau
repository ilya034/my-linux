--!nonstrict
-- Keyboard navigation handler (`onKey`) across all 3 tabs of the LOQ Power panel.

local presets = require("./presets.luau")
local sys = require("./sys.luau")
local tabMain = require("./tab_main.luau")
local tabTune = require("./tab_tune.luau")

local M = {}

local TAB_ORDER = { "main", "tune", "monitor" }
local UI_MODES = { "auto", "low", "full" }

local function stepUiOverride(actions, cur, delta)
    local curIdx = 1
    for i, m in ipairs(UI_MODES) do
        if m == cur then
            curIdx = i
            break
        end
    end
    local nxt = UI_MODES[((curIdx - 1 + delta) % #UI_MODES) + 1]
    if nxt == "auto" then
        actions.uiAuto()
    elseif nxt == "low" then
        actions.uiLow()
    else
        actions.uiFull()
    end
end

function M.handleKey(st, actions, chord, pressed, repeated)
    if not pressed or not st.isOpen then
        return
    end
    local k = sys.trim(tostring(chord or "")):lower()
    if k == "" then
        return
    end
    local s = st.lastSnapshot or actions.readSnapshot()

    -- Tab switching & global shortcuts (ignore key-repeat)
    if not repeated then
        if k == "1" then
            st.activeTab = "main"
            st.kbActive = true
            actions.render()
            return
        elseif k == "2" then
            st.activeTab = "tune"
            st.kbActive = true
            actions.render()
            return
        elseif k == "3" then
            st.activeTab = "monitor"
            st.kbActive = true
            actions.render()
            return
        elseif k == "tab" or k == "shift+tab" or k == "iso_left_tab" or k == "shift+iso_left_tab" then
            local delta = (k == "tab") and 1 or -1
            local curIdx = 1
            for i, t in ipairs(TAB_ORDER) do
                if t == st.activeTab then
                    curIdx = i
                    break
                end
            end
            st.activeTab = TAB_ORDER[((curIdx - 1 + delta) % #TAB_ORDER) + 1]
            st.kbActive = true
            actions.render()
            return
        elseif k == "ctrl+r" then
            actions.tdpStock()
            return
        elseif k == "ctrl+s" then
            if st.activeTab == "tune" then
                actions.presetSave()
            end
            return
        elseif k == "r" and st.activeTab == "monitor" then
            actions.refreshMonitor()
            return
        end
    end

    if st.activeTab == "main" then
        local layout = tabMain.mainFocusLayout(s)
        if not st.kbActive then
            tabMain.syncMainFocusToActive(s, st)
        end
        st.kbActive = true

        if k == "up" or k == "k" then
            st.kbMainRow = ((st.kbMainRow - 2) % layout.totalRows) + 1
            st.kbMainCol = sys.clamp(st.kbMainCol, 1, tabMain.mainRowColCount(s, st.kbMainRow))
            actions.render()
        elseif k == "down" or k == "j" then
            st.kbMainRow = (st.kbMainRow % layout.totalRows) + 1
            st.kbMainCol = sys.clamp(st.kbMainCol, 1, tabMain.mainRowColCount(s, st.kbMainRow))
            actions.render()
        elseif k == "left" or k == "h" or k == "minus" then
            if layout.fanRow and st.kbMainRow == layout.fanRow then
                actions.fanStepDown()
            elseif st.kbMainRow == layout.uiRow then
                stepUiOverride(actions, s.uiOv, -1)
            elseif st.kbMainRow == layout.batRow then
                if not repeated then
                    actions.batToggle(not s.isConservation)
                end
            else
                local cols = tabMain.mainRowColCount(s, st.kbMainRow)
                st.kbMainCol = ((st.kbMainCol - 2) % cols) + 1
                actions.render()
            end
        elseif k == "right" or k == "l" or k == "equal" then
            if layout.fanRow and st.kbMainRow == layout.fanRow then
                actions.fanStepUp()
            elseif st.kbMainRow == layout.uiRow then
                stepUiOverride(actions, s.uiOv, 1)
            elseif st.kbMainRow == layout.batRow then
                if not repeated then
                    actions.batToggle(not s.isConservation)
                end
            else
                local cols = tabMain.mainRowColCount(s, st.kbMainRow)
                st.kbMainCol = (st.kbMainCol % cols) + 1
                actions.render()
            end
        elseif (k == "return" or k == "space") and not repeated then
            if st.kbMainRow == 1 then
                if st.kbMainCol == 1 then
                    actions.modeLow()
                elseif st.kbMainCol == 2 then
                    actions.modeBalanced()
                else
                    actions.modePerf()
                end
            elseif layout.fanRow and st.kbMainRow == layout.fanRow then
                actions.fanAuto()
            elseif st.kbMainRow == layout.uiRow then
                stepUiOverride(actions, s.uiOv, 1)
            elseif st.kbMainRow == layout.batRow then
                actions.batToggle(not s.isConservation)
            else
                local pIdx = (st.kbMainRow - 2) * 3 + st.kbMainCol
                actions.applyPresetByIndex(pIdx)
            end
        end
    elseif st.activeTab == "tune" then
        local items = tabTune.getTuneFocusItems(s)
        if #items == 0 then
            return
        end
        st.kbActive = true
        st.kbTuneIdx = sys.clamp(st.kbTuneIdx, 1, #items)

        if k == "up" or k == "k" then
            st.kbTuneIdx = ((st.kbTuneIdx - 2) % #items) + 1
            actions.render()
        elseif k == "down" or k == "j" then
            st.kbTuneIdx = (st.kbTuneIdx % #items) + 1
            actions.render()
        elseif k == "left" or k == "h" or k == "minus" or k == "shift+left" then
            local key = items[st.kbTuneIdx]
            if key == "powerd" then
                if not repeated then
                    actions.powerdToggle(not s.powerdOn)
                end
            else
                local spec = presets.WMI_SPEC_BY_KEY[key]
                if spec then
                    local delta = (k == "shift+left") and 1 or spec.btnStep
                    actions.wmiStep(key, -delta)
                end
            end
        elseif k == "right" or k == "l" or k == "equal" or k == "shift+right" then
            local key = items[st.kbTuneIdx]
            if key == "powerd" then
                if not repeated then
                    actions.powerdToggle(not s.powerdOn)
                end
            else
                local spec = presets.WMI_SPEC_BY_KEY[key]
                if spec then
                    local delta = (k == "shift+right") and 1 or spec.btnStep
                    actions.wmiStep(key, delta)
                end
            end
        elseif (k == "return" or k == "space") and not repeated then
            local key = items[st.kbTuneIdx]
            if key == "powerd" then
                actions.powerdToggle(not s.powerdOn)
            elseif s.ec ~= "custom" then
                actions.wmiApplyAll()
            end
        end
    end
end

return M
