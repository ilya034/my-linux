--!nonstrict
-- Real-time WMI Tuner & Custom Preset Manager tab ("Тюнинг").

local presets = require("./presets.luau")
local sys = require("./sys.luau")
local uiCommon = require("./ui_common.luau")

local M = {}

function M.getTuneFocusItems(s)
    local items = {}
    if s.wmi and s.wmi.available then
        for _, spec in ipairs(presets.WMI_SPECS) do
            if s.wmi.bounds[spec.key] and s.wmi.bounds[spec.key].exists then
                table.insert(items, spec.key)
            end
        end
        table.insert(items, "powerd")
    end
    return items
end

function M.effectiveWmiValue(s, wmiDrafts, key)
    local b = s.wmi.bounds[key]
    local raw = wmiDrafts[key]
    if raw == nil then
        raw = s.wmi.values[key]
    end
    if raw == nil then
        raw = b.def
    end
    return sys.clamp(math.floor(raw + 0.5), b.min, b.max)
end

local function buildWmiSliderRow(s, wmiDrafts, spec, focused)
    local b = s.wmi.bounds[spec.key]
    if not b or not b.exists then
        return nil
    end
    local val = M.effectiveWmiValue(s, wmiDrafts, spec.key)
    local isDraft = (wmiDrafts[spec.key] ~= nil)
    local isTemp = (spec.unit == "°C")
    local valColor = "on_surface"
    if isDraft then
        valColor = "tertiary"
    elseif s.ec == "custom" then
        valColor = (isTemp and val < b.def) and "tertiary" or "primary"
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
        rowProps.fill = "secondary_container"
        rowProps.border = "secondary"
        rowProps.borderWidth = 1
        if valColor == "on_surface_variant" or valColor == "on_surface" then
            valColor = "on_secondary_container"
        end
    end

    return ui.column(rowProps, {
        ui.row({ justify = "space_between", align = "center", gap = 4 }, {
            ui.label({ text = spec.label, fontSize = 11, fontWeight = "semibold", color = focused and "on_secondary_container" or "on_surface" }),
            ui.row({ gap = 4, align = "center" }, {
                ui.label({ text = rangeText, fontSize = 9, color = focused and "on_secondary_container" or "on_surface_variant" }),
                ui.label({ text = valText, fontSize = 11, fontWeight = "bold", color = valColor }),
            }),
        }),
        ui.row({ gap = 5, align = "center" }, {
            ui.button({
                text = "−",
                controlSize = "sm",
                variant = "outline",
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
                variant = "outline",
                onClick = "onWmiUp_" .. spec.key,
            }),
        }),
    })
end

function M.buildTuneTab(s, st)
    if not s.wmi.available then
        return ui.column({
            fill = "surface_container",
            border = uiCommon.CARD_BORDER,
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

    local activeTitle = (s.ec == "custom")
            and string.format("EC: custom · %s", s.tdp or "manual")
        or string.format("EC: %s (сток)", s.ec ~= "" and s.ec or "N/A")
    local activeSub = (s.ec == "custom")
            and "Ползунки применяют лимиты WMI в реальном времени"
        or "Изменение ползунка переключит EC в custom"

    local modeStrip = ui.row({
        fill = "surface_container_low",
        border = (s.ec == "custom") and "primary/0.45" or uiCommon.CARD_BORDER,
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
                    variant = "default",
                    onClick = "onTdpStock",
                })
            or ui.button({
                text = "Вкл. Custom",
                controlSize = "sm",
                variant = "primary",
                onClick = "onWmiApplyAll",
            }),
    })

    local tuneItems = M.getTuneFocusItems(s)
    local focusedTuneKey = (st.kbActive and st.activeTab == "tune") and tuneItems[st.kbTuneIdx] or nil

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
                color = uiCommon.tempColor(s.cpuTemp),
            }),
        }),
    }
    for _, spec in ipairs(presets.WMI_SPECS) do
        if spec.group == "cpu" then
            local row = buildWmiSliderRow(s, st.wmiDrafts, spec, focusedTuneKey == spec.key)
            if row then
                table.insert(cpuRows, row)
            end
        end
    end
    local cpuCard = ui.column({
        fill = "surface_container",
        border = uiCommon.CARD_BORDER,
        borderWidth = 1,
        radius = 12,
        paddingH = 6,
        paddingV = 8,
        gap = 4,
        flexGrow = 1,
    }, cpuRows)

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
                color = (s.gpu and uiCommon.tempColor(s.gpu.temp)) or "on_surface_variant",
            }),
        }),
    }
    for _, spec in ipairs(presets.WMI_SPECS) do
        if spec.group == "gpu" then
            local row = buildWmiSliderRow(s, st.wmiDrafts, spec, focusedTuneKey == spec.key)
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
        powerdRowProps.fill = "secondary_container"
        powerdRowProps.border = "secondary"
        powerdRowProps.borderWidth = 1
    end
    table.insert(
        gpuRows,
        ui.row(powerdRowProps, {
            ui.column({ gap = 1 }, {
                ui.label({ text = "nvidia-powerd (>45W)", fontSize = 11, fontWeight = "semibold", color = powerdFocused and "on_secondary_container" or "on_surface" }),
                ui.label({
                    text = s.powerdOn and "Активен · cTGP/Boost ON" or "Выкл · потолок 45W",
                    fontSize = 9,
                    color = powerdFocused and "on_secondary_container" or "on_surface_variant",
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
        border = uiCommon.CARD_BORDER,
        borderWidth = 1,
        radius = 12,
        paddingH = 6,
        paddingV = 8,
        gap = 4,
        flexGrow = 1,
        justify = "space_between",
    }, gpuRows)

    local cleanOk, cleanName = presets.isValidPresetName(st.presetNameDraft)
    local targetPreset = cleanOk and s.presetsByName[cleanName] or nil

    local chipItems = {}
    for i, p in ipairs(s.presets) do
        local isSelected = (cleanName == p.name) or (cleanName == "" and s.tdp == p.name)
        local isFnq = (p.name == s.fnqTdp)
        table.insert(chipItems, {
            text = isFnq and ("★ " .. p.label) or p.label,
            active = isSelected,
            onClick = "onTunePick" .. tostring(i),
        })
    end
    table.insert(chipItems, {
        text = "+ Новый",
        active = (st.presetNameDraft == ""),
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
                        variant = item.active and "primary" or "default",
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
            key = "preset_input_" .. tostring(st.presetInputRev),
            value = st.presetNameDraft,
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
                    variant = "default",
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
                    variant = "destructive",
                    onClick = "onPresetDelete",
                })
            )
        elseif targetPreset.overridden then
            table.insert(
                editorRowChildren,
                ui.button({
                    text = "Сброс",
                    controlSize = "sm",
                    variant = "default",
                    onClick = "onPresetDelete",
                })
            )
        end
    end

    local presetHint = nil
    if sys.trim(st.presetNameDraft) ~= "" and not cleanOk then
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
        border = uiCommon.CARD_BORDER,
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

return M
