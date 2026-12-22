--!nonstrict
-- Shared UI primitives for the LOQ Power panel (header, segmented controls, KV rows, rings).

local presets = require("./presets.luau")
local sys = require("./sys.luau")

local M = {}

M.CARD_BORDER = "outline_variant/0.55"

function M.tempColor(t)
    if not t then
        return "on_surface_variant"
    end
    if t >= 85 then
        return "error"
    end
    if t >= 72 then
        return "tertiary"
    end
    return "on_surface"
end

function M.buildSegmentedRow(items, activeVal, compact, inRow, equalWidth)
    local padV = compact and 5 or 7
    local padH = (equalWidth == false) and 10 or 6
    local fontSz = compact and 11 or 12
    local glyphSz = compact and 12 or 14
    local segChildren = {}
    for _, item in ipairs(items) do
        local active = (item.value == activeVal)
        local fg = active and "on_primary" or "on_surface_variant"
        local inner = {}
        if item.glyph then
            table.insert(inner, ui.glyph({ name = item.glyph, color = fg, size = glyphSz }))
        end
        table.insert(
            inner,
            ui.label({
                text = item.label,
                fontSize = fontSz,
                fontWeight = active and "bold" or "semibold",
                color = fg,
            })
        )
        local segProps = {
            radius = 7,
            paddingH = padH,
            paddingV = padV,
            gap = 5,
            align = "center",
            justify = "center",
            onClick = item.onClick,
        }
        if equalWidth ~= false then
            segProps.flexGrow = 1
        end
        if active then
            segProps.fill = "primary"
        end
        table.insert(segChildren, ui.row(segProps, inner))
    end
    local trackProps = {
        fill = "surface_container_low",
        border = "outline_variant/0.45",
        borderWidth = 1,
        radius = 10,
        padding = 3,
        gap = 3,
    }
    if inRow then
        trackProps.flexGrow = 1
    end
    return ui.row(trackProps, segChildren)
end

function M.buildHeader(s, activeTab, statusNote)
    local badgeText, badgeGlyph, badgeColor = presets.profileBadgeMeta(s.mode, s.tdp)
    local capStr = s.cap and string.format("%d%%", math.floor(s.cap + 0.5)) or "--%"
    local batPillText = (s.batWatts and s.batWatts > 0.15)
            and string.format("%s · %s · %.1fW", s.srcShort, capStr, s.batWatts)
        or string.format("%s · %s", s.srcShort, capStr)

    return ui.row({ justify = "space_between", align = "center", gap = 8 }, {
        ui.row({ gap = 7, align = "center" }, {
            ui.row({
                fill = "primary/0.16",
                radius = 9,
                paddingH = 7,
                paddingV = 7,
                align = "center",
                justify = "center",
            }, {
                ui.glyph({ name = badgeGlyph, color = badgeColor, size = 16 }),
            }),
            ui.column({ gap = 1 }, {
                ui.row({ gap = 5, align = "center" }, {
                    ui.label({ text = "LOQ", fontSize = 14, fontWeight = "bold", color = "on_surface" }),
                    ui.row({
                        fill = "surface_container_high",
                        radius = 999,
                        paddingH = 6,
                        paddingV = 1,
                        align = "center",
                    }, {
                        ui.label({ text = badgeText, fontSize = 10, fontWeight = "semibold", color = badgeColor }),
                    }),
                }),
                ui.label({
                    text = statusNote or ("EC: " .. (s.ec ~= "" and s.ec or "N/A")),
                    fontSize = 10,
                    color = statusNote and "tertiary" or "on_surface_variant",
                }),
            }),
        }),
        M.buildSegmentedRow({
            { label = "Управление", value = "main", glyph = "settings", onClick = "onTabMain" },
            { label = "Тюнинг", value = "tune", glyph = "adjustments-horizontal", onClick = "onTabTune" },
            { label = "Монитор", value = "monitor", glyph = "activity", onClick = "onTabMonitor" },
        }, activeTab, true, false, false),
        ui.row({
            fill = "surface_container",
            border = M.CARD_BORDER,
            borderWidth = 1,
            radius = 999,
            paddingH = 8,
            paddingV = 5,
            gap = 4,
            align = "center",
        }, {
            ui.glyph({
                name = s.onAc and "bolt" or "battery",
                color = s.onAc and "primary" or "tertiary",
                size = 12,
            }),
            ui.label({ text = batPillText, fontSize = 10, fontWeight = "semibold", color = "on_surface" }),
        }),
    })
end

function M.buildKvRow(k, v, vColor)
    return ui.row({ justify = "space_between", align = "center", gap = 8 }, {
        ui.label({ text = k, fontSize = 11, color = "on_surface_variant" }),
        ui.label({ text = v, fontSize = 11, fontWeight = "semibold", color = vColor or "on_surface" }),
    })
end

function M.buildRingMetric(title, valueText, subText, progress, fillColor)
    return ui.column({
        fill = "surface_container",
        border = M.CARD_BORDER,
        borderWidth = 1,
        radius = 12,
        paddingH = 6,
        paddingV = 8,
        gap = 5,
        align = "center",
        flexGrow = 1,
    }, {
        ui.label({ text = title, fontSize = 10, fontWeight = "bold", color = "on_surface_variant" }),
        ui.ring({
            progress = sys.clamp(progress or 0.0, 0.0, 1.0),
            fill = fillColor or "primary",
            track = "surface_container_highest",
            thickness = 5,
            width = 44,
            height = 44,
        }),
        ui.label({ text = valueText, fontSize = 12, fontWeight = "bold", color = "on_surface" }),
        ui.label({ text = subText, fontSize = 9, color = "on_surface_variant" }),
    })
end

return M
