--!nonstrict
-- Main tab ("Управление"): sensor strip, mode & TDP preset tiles, WMI summary,
-- fan 100 RPM control card, display refresh selector, and 80% Eco battery toggle.

local presets = require("./presets.luau")
local sys = require("./sys.luau")
local uiCommon = require("./ui_common.luau")

local M = {}

function M.mainFocusLayout(s)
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

function M.mainRowColCount(s, row)
    if row == 1 then
        return 3
    end
    local pStart = (row - 2) * 3 + 1
    if pStart >= 1 and pStart <= #s.presets then
        return math.min(3, #s.presets - pStart + 1)
    end
    return 1
end

function M.syncMainFocusToActive(s, st)
    if s.tdp and s.tdp ~= "custom" then
        for i, p in ipairs(s.presets) do
            if p.name == s.tdp then
                st.kbMainRow = 2 + math.floor((i - 1) / 3)
                st.kbMainCol = ((i - 1) % 3) + 1
                return
            end
        end
    end
    st.kbMainRow = 1
    if s.mode == "low" then
        st.kbMainCol = 1
    elseif s.mode == "performance" then
        st.kbMainCol = 3
    else
        st.kbMainCol = 2
    end
end

function M.effectiveFanRpm(fanInfo, fanDraftRpm)
    local step = (fanInfo and fanInfo.step) or sys.FAN_DEFAULT_STEP
    if fanDraftRpm ~= nil then
        return sys.clamp(sys.roundStep(fanDraftRpm, step), sys.FAN_MIN_RPM, sys.FAN_MAX_RPM)
    end
    if fanInfo and fanInfo.manualTarget and fanInfo.manualTarget > 0 then
        return sys.clamp(sys.roundStep(fanInfo.manualTarget, step), sys.FAN_MIN_RPM, sys.FAN_MAX_RPM)
    end
    if fanInfo and fanInfo.f1 and fanInfo.f1 >= sys.FAN_MIN_RPM then
        return sys.clamp(sys.roundStep(fanInfo.f1, step), sys.FAN_MIN_RPM, sys.FAN_MAX_RPM)
    end
    return 2500
end

local function buildProfileTile(glyph, title, sub, active, onClickFn, focused)
    local fill = active and "primary" or "surface_container"
    local fg = active and "on_primary" or "on_surface"
    local subFg = active and "on_primary" or "on_surface_variant"
    local borderCol = active and "primary" or uiCommon.CARD_BORDER
    local borderW = 1
    if focused then
        borderCol = "secondary"
        borderW = 2
        if not active then
            fill = "secondary_container"
            fg = "on_secondary_container"
            subFg = "on_secondary_container"
        end
    end
    return ui.column({
        fill = fill,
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

local function buildTilesGrid(s, st)
    local function isTileFocused(r, c)
        return st.kbActive and st.activeTab == "main" and st.kbMainRow == r and st.kbMainCol == c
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
                local sub = presets.formatPresetTileSub(p, s.wmi.bounds)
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
                variant = isCustom and "primary" or "default",
                onClick = "onTabTune",
            }),
        }
        if isCustom then
            table.insert(
                btnRow,
                ui.button({
                    text = "Сток",
                    controlSize = "sm",
                    variant = "default",
                    onClick = "onTdpStock",
                })
            )
        end

        table.insert(
            rows,
            ui.column({
                fill = "surface_container",
                border = (isCustom and s.wmi.tempCustomLowered) and "tertiary/0.55" or uiCommon.CARD_BORDER,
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

local function buildFanCard(s, fanDraftRpm, focused)
    local fi = s.fanInfo
    if not fi then
        return nil
    end

    local f1Str = fi.f1 and tostring(math.floor(fi.f1 + 0.5)) or "?"
    local f2Str = fi.f2 and tostring(math.floor(fi.f2 + 0.5)) or "?"
    local isManual = (fanDraftRpm ~= nil) or (fi.manualTarget ~= nil)
    local sliderVal = M.effectiveFanRpm(fi, fanDraftRpm)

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
                            variant = (not isManual) and "primary" or "default",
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
                    variant = "outline",
                    onClick = "onFanStepDown",
                }),
                ui.slider({
                    min = sys.FAN_MIN_RPM,
                    max = sys.FAN_MAX_RPM,
                    step = fi.step or sys.FAN_DEFAULT_STEP,
                    value = sliderVal,
                    controlSize = "sm",
                    flexGrow = 1,
                    onChange = "onFanSliderChange",
                    onDragEnd = "onFanSliderCommit",
                }),
                ui.button({
                    text = "+",
                    controlSize = "sm",
                    variant = "outline",
                    onClick = "onFanStepUp",
                }),
            })
        )
        table.insert(
            children,
            ui.row({ justify = "space_between", align = "center" }, {
                ui.label({ text = tostring(sys.FAN_MIN_RPM), fontSize = 10, color = "on_surface_variant" }),
                ui.label({
                    text = string.format("шаг %d RPM · клик или колесо", fi.step or sys.FAN_DEFAULT_STEP),
                    fontSize = 10,
                    color = "on_surface_variant",
                }),
                ui.label({ text = tostring(sys.FAN_MAX_RPM), fontSize = 10, color = "on_surface_variant" }),
            })
        )
    end

    return ui.column({
        fill = "surface_container",
        border = focused and "secondary" or uiCommon.CARD_BORDER,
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
        uiRowProps.fill = "secondary_container"
        uiRowProps.border = "secondary"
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
        batRowProps.fill = "secondary_container"
        batRowProps.border = "secondary"
        batRowProps.borderWidth = 1
    end

    return ui.column({
        fill = "surface_container",
        border = uiCommon.CARD_BORDER,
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
                ui.glyph({ name = "device-desktop", color = uiFocused and "on_secondary_container" or "on_surface_variant", size = 15 }),
                ui.label({ text = "Экран", fontSize = 12, fontWeight = "semibold", color = uiFocused and "on_secondary_container" or "on_surface" }),
            }),
            uiCommon.buildSegmentedControl({
                { label = "Auto", value = "auto" },
                { label = "60Hz", value = "low" },
                { label = "144Hz", value = "full" },
            }, s.uiOv, "onUiChange", 1),
        }),
        ui.separator({ thickness = 1 }),
        ui.row(batRowProps, {
            ui.row({ gap = 6, align = "center" }, {
                ui.glyph({
                    name = s.isConservation and "battery-eco" or "battery-charging",
                    color = batFocused and "on_secondary_container" or (s.isConservation and "primary" or "on_surface_variant"),
                    size = 15,
                }),
                ui.column({ gap = 1 }, {
                    ui.label({ text = "Лимит заряда 80%", fontSize = 12, fontWeight = "semibold", color = batFocused and "on_secondary_container" or "on_surface" }),
                    ui.label({
                        text = s.isConservation and "Eco (Long Life активен)" or "Выкл · зарядка до 100%",
                        fontSize = 10,
                        color = batFocused and "on_secondary_container" or "on_surface_variant",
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

function M.buildMainTab(s, st)
    local layout = M.mainFocusLayout(s)
    local cpuT = s.cpuTemp and (tostring(s.cpuTemp) .. "°") or "--°"
    local gpuT = (s.dgpuActive and s.onAc and s.gpu) and (tostring(s.gpu.temp) .. "°") or (s.dgpuActive and s.dgpuState or "D3cold")
    local ramP = s.mem and (tostring(math.floor(s.mem.ratio * 100 + 0.5)) .. "%") or "--%"
    local fanR = (s.fanInfo and s.fanInfo.f1) and (tostring(math.floor(s.fanInfo.f1 + 0.5)) .. " RPM") or "-- RPM"

    local statusStrip = ui.row({
        fill = "surface_container_low",
        border = uiCommon.CARD_BORDER,
        borderWidth = 1,
        radius = 9,
        paddingH = 12,
        paddingV = 6,
        justify = "space_between",
        align = "center",
    }, {
        ui.label({ text = "CPU " .. cpuT, fontSize = 11, fontWeight = "semibold", color = uiCommon.tempColor(s.cpuTemp) }),
        ui.label({ text = "GPU " .. gpuT, fontSize = 11, fontWeight = "semibold", color = (s.gpu and uiCommon.tempColor(s.gpu.temp)) or "on_surface_variant" }),
        ui.label({ text = "RAM " .. ramP, fontSize = 11, fontWeight = "semibold", color = "on_surface" }),
        ui.label({ text = "Кулеры " .. fanR, fontSize = 11, color = "on_surface_variant" }),
        ui.label({ text = "RAPL " .. s.raplStr, fontSize = 11, color = "on_surface_variant" }),
    })

    local rightColChildren = {}
    local fanFocused = st.kbActive and (layout.fanRow ~= nil) and (st.kbMainRow == layout.fanRow)
    local fanCard = buildFanCard(s, st.fanDraftRpm, fanFocused)
    if fanCard then
        table.insert(rightColChildren, fanCard)
    end
    local uiFocused = st.kbActive and (st.kbMainRow == layout.uiRow)
    local batFocused = st.kbActive and (st.kbMainRow == layout.batRow)
    table.insert(rightColChildren, buildSystemControlsCard(s, uiFocused, batFocused))

    return {
        statusStrip,
        ui.row({ gap = 8, align = "stretch" }, {
            buildTilesGrid(s, st),
            ui.column({ gap = 8, width = 290 }, rightColChildren),
        }),
    }
end

return M
