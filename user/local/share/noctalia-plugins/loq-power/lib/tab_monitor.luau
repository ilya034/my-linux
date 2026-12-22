--!nonstrict
-- Monitor tab ("Монитор"): 3 ring gauges, dual-series live graph, and RTD3-safe telemetry table.

local sys = require("./sys.luau")
local telemetry = require("./telemetry.luau")
local uiCommon = require("./ui_common.luau")

local M = {}

function M.buildMonitorTab(s, tracker)
    local cpuRingProg = s.cpuTemp and sys.clamp((s.cpuTemp - 25.0) / 75.0, 0.05, 1.0) or 0.0
    local cpuVal = s.cpuTemp and (tostring(s.cpuTemp) .. "°C") or "--°"
    local cpuSub = string.format(
        "%s · %s",
        s.cpuPct and (tostring(s.cpuPct) .. "%") or "--%",
        s.pkgWatts and string.format("%.0fW", s.pkgWatts) or "--W"
    )

    local gpuRingProg = 0.0
    local gpuVal = "D3cold"
    local gpuSub = "~0 W"
    local gpuRingColor = "on_surface_variant"
    if s.dgpuActive and s.onAc and s.gpu then
        gpuVal = string.format("%d°C", s.gpu.temp)
        gpuRingColor = uiCommon.tempColor(s.gpu.temp) == "on_surface" and "tertiary" or uiCommon.tempColor(s.gpu.temp)
        if s.gpu.vramUsed and s.gpu.vramTotal and s.gpu.vramTotal > 0 then
            gpuRingProg = sys.clamp(s.gpu.vramUsed / s.gpu.vramTotal, 0.05, 1.0)
            gpuSub = string.format("VRAM %d%%", math.floor(gpuRingProg * 100 + 0.5))
        else
            gpuRingProg = sys.clamp((s.gpu.temp - 25.0) / 70.0, 0.05, 1.0)
            gpuSub = string.format("%d%% · %.0fW", s.gpu.util, s.gpu.watts or 0)
        end
    elseif s.dgpuActive and not s.onAc then
        gpuVal = s.dgpuState
        gpuSub = "NVML off"
        gpuRingProg = 0.25
        gpuRingColor = "tertiary"
    end

    local mem = s.mem
    local ramProg = mem and mem.ratio or 0.0
    local ramVal = mem and string.format("%d%%", math.floor(ramProg * 100 + 0.5)) or "--%"
    local ramSub = mem and string.format("%.1f/%.0fG", mem.usedGib, mem.totalGib) or "--"

    local ringsRow = ui.row({ gap = 8 }, {
        uiCommon.buildRingMetric(
            "CPU",
            cpuVal,
            cpuSub,
            cpuRingProg,
            uiCommon.tempColor(s.cpuTemp) == "on_surface" and "primary" or uiCommon.tempColor(s.cpuTemp)
        ),
        uiCommon.buildRingMetric("RTX 5060", gpuVal, gpuSub, gpuRingProg, gpuRingColor),
        uiCommon.buildRingMetric("RAM", ramVal, ramSub, ramProg, ramProg >= 0.85 and "error" or "secondary"),
    })

    local hasGpuSeries = s.dgpuActive and s.onAc and s.gpu ~= nil
    local g1 = telemetry.paddedHist(tracker.histCpuTemp, cpuRingProg)
    local g2
    local g2Label
    if hasGpuSeries then
        local gCur = sys.clamp((s.gpu.temp - 25.0) / 75.0, 0.0, 1.0)
        g2 = telemetry.paddedHist(tracker.histGpuTemp, gCur)
        g2Label = "● GPU °C"
    else
        local wCur = s.pkgWatts and sys.clamp(s.pkgWatts / 120.0, 0.0, 1.0) or 0.0
        g2 = telemetry.paddedHist(tracker.histCpuWatts, wCur)
        g2Label = "● CPU Вт"
    end

    local graphCard = ui.column({
        fill = "surface_container",
        border = uiCommon.CARD_BORDER,
        borderWidth = 1,
        radius = 12,
        paddingH = 12,
        paddingV = 10,
        gap = 6,
        flexGrow = 1,
        justify = "space_between",
    }, {
        ui.row({ justify = "space_between", align = "center" }, {
            ui.label({ text = "Динамика (пока открыто)", fontSize = 11, fontWeight = "bold", color = "on_surface_variant" }),
            ui.row({ gap = 8, align = "center" }, {
                ui.label({ text = "● CPU °C", fontSize = 10, fontWeight = "semibold", color = "primary" }),
                ui.label({ text = g2Label, fontSize = 10, fontWeight = "semibold", color = "tertiary" }),
            }),
        }),
        ui.graph({
            values = g1,
            values2 = g2,
            color = "primary",
            color2 = "tertiary",
            lineWidth = 2,
            fillOpacity = 0.16,
            height = 104,
        }),
    })

    local wmiTempColor = "on_surface_variant"
    if s.ec == "custom" then
        wmiTempColor = s.wmi.tempCustomLowered and "tertiary" or "primary"
    end

    local detailRows = {
        uiCommon.buildKvRow(
            "CPU",
            string.format(
                "%s · %s · %s · Turbo %s",
                s.cpuPct and (tostring(s.cpuPct) .. "%") or "--%",
                cpuVal,
                s.pkgWatts and string.format("%.1f W", s.pkgWatts) or "-- W",
                s.turboOn and "ON" or "OFF"
            ),
            uiCommon.tempColor(s.cpuTemp)
        ),
        uiCommon.buildKvRow("Intel RAPL", s.raplStr),
        uiCommon.buildKvRow("WMI Лимиты", s.wmi.powerStr, s.ec == "custom" and "primary" or "on_surface_variant"),
        uiCommon.buildKvRow("WMI Темп. лимит", s.wmi.tempStr, wmiTempColor),
        uiCommon.buildKvRow(
            "Intel iGPU",
            string.format(
                "%s · %s%s%s",
                s.igpuPct and (tostring(s.igpuPct) .. "%") or "--%",
                s.igpuFreqStr,
                s.igpuWatts and string.format(" · %.1fW", s.igpuWatts) or "",
                s.igpuProfile and (" · " .. s.igpuProfile) or ""
            ),
            "on_surface_variant"
        ),
    }

    if not s.dgpuActive then
        table.insert(detailRows, uiCommon.buildKvRow("RTX 5060", s.dgpuState .. " (спит, ~0 Вт)", "on_surface_variant"))
    elseif not s.onAc then
        table.insert(detailRows, uiCommon.buildKvRow("RTX 5060", s.dgpuState .. " (батарея, NVML off)", "tertiary"))
    elseif s.gpu then
        table.insert(
            detailRows,
            uiCommon.buildKvRow(
                "RTX 5060",
                string.format(
                    "%d°C · %d%% · %s",
                    s.gpu.temp,
                    s.gpu.util,
                    s.gpu.watts and string.format("%.1f W", s.gpu.watts) or "N/A"
                ),
                uiCommon.tempColor(s.gpu.temp)
            )
        )
        if s.gpu.vramUsed and s.gpu.vramTotal and s.gpu.vramTotal > 0 then
            local vr = sys.clamp(s.gpu.vramUsed / s.gpu.vramTotal, 0.0, 1.0)
            table.insert(
                detailRows,
                uiCommon.buildKvRow(
                    "VRAM",
                    string.format("%.1f / %.1f GiB (%d%%)", s.gpu.vramUsed / 1024.0, s.gpu.vramTotal / 1024.0, math.floor(vr * 100 + 0.5)),
                    vr >= 0.9 and "error" or "on_surface"
                )
            )
            table.insert(detailRows, ui.progress({ progress = vr, height = 4, radius = 2 }))
        end
    else
        table.insert(detailRows, uiCommon.buildKvRow("RTX 5060", s.dgpuState .. " (опрос...)", "on_surface_variant"))
    end

    if s.fanInfo then
        local f1 = s.fanInfo.f1 and tostring(math.floor(s.fanInfo.f1 + 0.5)) or "?"
        local f2 = s.fanInfo.f2 and tostring(math.floor(s.fanInfo.f2 + 0.5)) or "?"
        local fMode = s.fanInfo.manualTarget
                and (s.fanInfo.manualTarget == -1 and string.format("target %d/%d", s.fanInfo.t1 or 0, s.fanInfo.t2 or 0) or ("target " .. tostring(s.fanInfo.manualTarget)))
            or "auto"
        table.insert(
            detailRows,
            uiCommon.buildKvRow("Кулеры", string.format("%s / %s RPM · %s", f1, f2, fMode), s.fanInfo.manualTarget and "primary" or "on_surface")
        )
    end

    if mem then
        table.insert(
            detailRows,
            uiCommon.buildKvRow(
                "RAM / Swap",
                string.format("%.1f / %.1f GiB (%d%%) · Swap %.1fG", mem.usedGib, mem.totalGib, math.floor(mem.ratio * 100 + 0.5), mem.swapUsedGib)
            )
        )
        table.insert(detailRows, ui.progress({ progress = mem.ratio, height = 4, radius = 2 }))
    end

    local batDetail = string.format(
        "%s · %s%s",
        s.srcFull,
        s.cap and string.format("%d%%", math.floor(s.cap + 0.5)) or "--%",
        (s.batWatts and s.batWatts > 0.05) and string.format(" · %.1f W (%s)", s.batWatts, s.batStatus) or (" · " .. s.batStatus)
    )
    table.insert(detailRows, uiCommon.buildKvRow("Питание", batDetail, "on_surface_variant"))

    local tableCard = ui.column({
        fill = "surface_container",
        border = uiCommon.CARD_BORDER,
        borderWidth = 1,
        radius = 12,
        paddingH = 11,
        paddingV = 9,
        gap = 5,
        flexGrow = 1,
    }, detailRows)

    return ui.row({ gap = 8, align = "stretch" }, {
        ui.column({ gap = 8, width = 285 }, {
            ringsRow,
            graphCard,
        }),
        tableCard,
    })
end

return M
