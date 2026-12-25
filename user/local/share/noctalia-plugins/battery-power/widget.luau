-- Unified Battery & Power Draw Widget v2 for Noctalia (Lenovo LOQ 15IRX10)
-- Reads sysfs directly (zero subprocesses, zero D-Bus wakeups, never wakes dGPU).
-- Supports both ACAD (mains) and USB-C PD, shows % + live W + conservation mode.

local BAT_DIR = "/sys/class/power_supply/BAT1"
local ACAD_PATH = "/sys/class/power_supply/ACAD/online"
local USBC_PATHS = {
    "/sys/class/power_supply/ucsi-source-psy-USBC000:001/online",
    "/sys/class/power_supply/ucsi-source-psy-USBC000:002/online",
}
local TICK_ACTIVE_MS = 10000
local TICK_IDLE_AC_MS = 20000

local lastInterval = nil
local lastVisible = nil
local lastGlyph = nil
local lastText = nil
local lastTooltip = nil
local lastColor = nil

local function setIntervalCached(ms)
    if lastInterval ~= ms then
        lastInterval = ms
        noctalia.setUpdateInterval(ms)
    end
end

local function setWidgetCached(visible, glyph, text, tooltip, color)
    if visible ~= nil and lastVisible ~= visible then
        lastVisible = visible
        barWidget.setVisible(visible)
    end
    if glyph ~= nil and lastGlyph ~= glyph then
        lastGlyph = glyph
        barWidget.setGlyph(glyph)
    end
    if text ~= nil and lastText ~= text then
        lastText = text
        barWidget.setText(text)
    end
    if tooltip ~= nil and lastTooltip ~= tooltip then
        lastTooltip = tooltip
        barWidget.setTooltip(tooltip)
    end
    if color ~= nil and lastColor ~= color then
        lastColor = color
        barWidget.setGlyphColor(color)
    end
end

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

local function readWatts()
    local powerUw = readNum(BAT_DIR .. "/power_now")
    if powerUw then
        return math.abs(powerUw) / 1000000.0
    end
    local currentUa = readNum(BAT_DIR .. "/current_now")
    local voltageUv = readNum(BAT_DIR .. "/voltage_now")
    if currentUa and voltageUv then
        return math.abs(currentUa * voltageUv) / 1000000000000.0
    end
    return nil
end

local function formatDuration(hours)
    if not hours or hours <= 0 or hours > 99 then
        return nil
    end
    local totalMinutes = math.floor(hours * 60 + 0.5)
    local h = math.floor(totalMinutes / 60)
    local m = totalMinutes % 60
    if h > 0 then
        return string.format("~%dч %02dм", h, m)
    end
    return string.format("~%dм", m)
end

local function pickBatteryGlyph(pct, status, chargeType)
    if status == "Charging" then
        return "battery-charging"
    end
    if status ~= "Discharging" then
        if chargeType:find("%[Long_Life%]") then
            return "battery-eco"
        end
        return "plug"
    end
    if not pct then
        return "battery"
    end
    if pct >= 80 then
        return "battery-4"
    elseif pct >= 55 then
        return "battery-3"
    elseif pct >= 25 then
        return "battery-2"
    elseif pct >= 12 then
        return "battery-1"
    end
    return "battery-exclamation"
end

local function pickChargeModeLabel(raw)
    if raw:find("%[Long_Life%]") then
        return "Conservation (~80%)"
    elseif raw:find("%[Fast%]") then
        return "Fast (100%)"
    elseif raw:find("%[Standard%]") then
        return "Standard (100%)"
    end
    return raw ~= "" and raw or "N/A"
end

local function isUsbcOnline()
    for _, p in ipairs(USBC_PATHS) do
        if readSys(p) == "1" then
            return true
        end
    end
    return false
end

function update()
    local acMains = (readSys(ACAD_PATH) == "1")
    local acUsbc = isUsbcOnline()
    local onAc = acMains or acUsbc

    local status = readSys(BAT_DIR .. "/status")
    local chargeTypes = readSys(BAT_DIR .. "/charge_types")
    local capacity = readNum(BAT_DIR .. "/capacity")
    local energyNow = readNum(BAT_DIR .. "/energy_now")
    local energyFull = readNum(BAT_DIR .. "/energy_full")
    local voltageUv = readNum(BAT_DIR .. "/voltage_now")
    local watts = readWatts()

    local pct = capacity and math.floor(capacity + 0.5) or nil
    local pctStr = pct and string.format("%d%%", pct) or "--%"
    local discharging = (status == "Discharging") or (not onAc)
    local charging = (status == "Charging")

    local waitingChargeStart = onAc
        and not discharging
        and not charging
        and not chargeTypes:find("%[Long_Life%]")
        and pct ~= nil
        and pct < 95

    setIntervalCached(
        waitingChargeStart and 2000 or ((discharging or charging) and TICK_ACTIVE_MS or TICK_IDLE_AC_MS)
    )

    local text = pctStr
    local color = "on_surface"
    if discharging then
        if watts and watts > 0.05 then
            text = string.format("%s · %.1fW", pctStr, watts)
        end
        if pct and pct <= 15 then
            color = "error"
        elseif pct and pct <= 30 then
            color = "tertiary"
        else
            color = "secondary"
        end
    elseif charging then
        if watts and watts > 0.5 then
            text = string.format("%s · +%.0fW", pctStr, watts)
        end
        color = "primary"
    else
        color = chargeTypes:find("%[Long_Life%]") and "secondary" or "on_surface"
    end

    local sourceLabel = acMains and "Сеть (ACAD)" or (acUsbc and "USB-C PD" or "Батарея")
    local lines = {
        string.format("Питание: %s (%s)", sourceLabel, status ~= "" and status or "N/A"),
    }
    if pct then
        if energyNow and energyFull then
            table.insert(
                lines,
                string.format("Заряд: %d%% (%.1f / %.1f Вт·ч)", pct, energyNow / 1000000.0, energyFull / 1000000.0)
            )
        else
            table.insert(lines, string.format("Заряд: %d%%", pct))
        end
    end
    if watts and watts > 0.05 then
        local verb = charging and "Зарядка" or "Потребление"
        table.insert(lines, string.format("%s: %.1f Вт", verb, watts))
    end
    if discharging and energyNow and watts and watts >= 0.2 then
        local rem = formatDuration((energyNow / 1000000.0) / watts)
        if rem then
            table.insert(lines, "Осталось: " .. rem)
        end
    elseif charging and energyNow and energyFull and watts and watts >= 0.5 and energyFull > energyNow then
        local rem = formatDuration(((energyFull - energyNow) / 1000000.0) / watts)
        if rem then
            table.insert(lines, "До 100%: " .. rem)
        end
    end
    table.insert(lines, "Режим АКБ: " .. pickChargeModeLabel(chargeTypes))
    if voltageUv then
        table.insert(lines, string.format("Напряжение: %.2f В", voltageUv / 1000000.0))
    end
    table.insert(lines, "ЛКМ — открыть панель LOQ Power")

    local glyph = pickBatteryGlyph(pct, status, chargeTypes)
    setWidgetCached(true, glyph, text, table.concat(lines, "\n"), color)
end

function onIpc(event, _payload)
    if event == "refresh" then
        update()
    end
end

function onClick()
    noctalia.togglePanel("local/loq-power:panel")
end
