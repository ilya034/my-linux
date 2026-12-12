-- Smart Hybrid GPU Monitor v3 for Lenovo LOQ 15IRX10 (Intel UHD iGPU + NVIDIA RTX 5060)
-- RTD3-aware (NEVER wakes a sleeping dGPU from D3cold):
--   1. Reads PCI runtime_status, iGPU freqs & AC/USB-C PD state via sysfs (zero forks)
--   2. When RTX 5060 is in D3cold: shows compact muted icon (0 redraws), tooltip shows
--      Intel iGPU live/max frequency + RTX 5060 D3cold status
--   3. On battery when dGPU active: shows "dGPU", skips NVML so dGPU can sleep asap
--   4. On AC when dGPU active: shows "<temp>° · <vram>G", tooltip includes RTX 5060 + Intel iGPU

local PCI_DEV = "/sys/bus/pci/devices/0000:01:00.0"
local AC_PATHS = {
    "/sys/class/power_supply/ACAD/online",
    "/sys/class/power_supply/ucsi-source-psy-USBC000:001/online",
    "/sys/class/power_supply/ucsi-source-psy-USBC000:002/online",
}
local TICK_AC_ACTIVE_MS = 3000
local TICK_AC_SLEEP_MS = 8000
local TICK_BAT_ACTIVE_MS = 5000
local TICK_BAT_SLEEP_MS = 15000
local TICK_INIT_MS = 600
local WAKE_GRACE_MS = 3500 -- ignore transient ACPI/Fn+Q wakes before polling NVML or expanding badge

local igpuDir = nil
local prevUptimeMs = nil
local prevRc6Ms = nil
local lastIgpuPct = nil

local tick = 0
local lastPollTick = -1
local pollCooldownTicks = 4
local pollInFlight = false
local activeSinceMs = nil
local lastTemp = nil
local lastUtil = nil
local lastPower = nil
local lastVramUsed = nil
local lastVramTotal = nil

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

local function isOnAc()
    for _, p in ipairs(AC_PATHS) do
        if readSys(p) == "1" then
            return true
        end
    end
    return false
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

local function sampleIgpuPct(dir)
    if dir == "" then
        return lastIgpuPct
    end
    local rc6 = tonumber(readSys(dir .. "/gt/gt0/rc6_residency_ms"))
    local nowMs = readUptimeMs()
    if rc6 and nowMs then
        if prevUptimeMs ~= nil and prevRc6Ms ~= nil then
            local dtMs = nowMs - prevUptimeMs
            local dRc6 = rc6 - prevRc6Ms
            if dtMs >= 100 and dRc6 >= 0 then
                local activeRatio = 1.0 - (dRc6 / dtMs)
                lastIgpuPct = math.floor(math.max(0.0, math.min(100.0, activeRatio * 100.0)) + 0.5)
            end
        end
        prevUptimeMs = nowMs
        prevRc6Ms = rc6
    end
    return lastIgpuPct
end

local function readIgpuLine(igpuPct)
    local dir = findIgpuDir()
    if dir == "" then
        return "Intel UHD iGPU: активна"
    end
    local act = tonumber(readSys(dir .. "/gt_act_freq_mhz"))
    local cur = tonumber(readSys(dir .. "/gt_cur_freq_mhz"))
    local maxF = readSys(dir .. "/gt_max_freq_mhz")
    local pctStr = igpuPct and string.format("%d%%", igpuPct) or "--%"
    if act and maxF ~= "" then
        if act == 0 then
            local curStr = cur and tostring(cur) or "?"
            return string.format("Intel UHD iGPU: %s | RC6 (%s/%s MHz)", pctStr, curStr, maxF)
        end
        return string.format("Intel UHD iGPU: %s | %d / %s MHz", pctStr, act, maxF)
    end
    return string.format("Intel UHD iGPU: %s", pctStr)
end

local function buildActiveAcTooltip(igpuPct)
    local pwrTxt = lastPower and string.format("%.1f W", lastPower) or "N/A"
    local lines = {
        string.format("RTX 5060: %d°C | %d%% | %s (AC)", lastTemp, lastUtil or 0, pwrTxt),
    }
    if lastVramUsed and lastVramTotal and lastVramTotal > 0 then
        local pct = math.floor((lastVramUsed / lastVramTotal) * 100 + 0.5)
        table.insert(
            lines,
            string.format("VRAM: %.1f / %.1f GiB (%d%%)", lastVramUsed / 1024.0, lastVramTotal / 1024.0, pct)
        )
    end
    table.insert(lines, readIgpuLine(igpuPct))
    table.insert(lines, "ЛКМ — открыть панель LOQ Power")
    return table.concat(lines, "\n")
end

local function formatBarText(temp, vramUsedMiB)
    if temp and vramUsedMiB then
        return string.format("%d° · %.1fG", temp, vramUsedMiB / 1024.0)
    elseif temp then
        return string.format("%d°", temp)
    end
    return "dGPU"
end

local function pollNvidiaAsync()
    if pollInFlight then
        return
    end
    pollInFlight = true
    lastPollTick = tick

    noctalia.runAsync(
        "nvidia-smi --query-gpu=temperature.gpu,utilization.gpu,power.draw,memory.used,memory.total --format=csv,noheader,nounits",
        function(res)
            pollInFlight = false
            if not res or res.exitCode ~= 0 or not res.stdout then
                pollCooldownTicks = 4
                return
            end

            local line = trim(res.stdout)
            local tempStr, utilStr, pwrStr, memUsedStr, memTotStr =
                line:match("^([^,]+),%s*([^,]+),%s*([^,]+),%s*([^,]+),%s*(.+)$")
            local temp = tonumber(tempStr)
            local util = tonumber(utilStr)
            local pwr = tonumber(pwrStr)
            local memUsed = tonumber(memUsedStr)
            local memTot = tonumber(memTotStr)

            if temp then
                lastTemp = math.floor(temp + 0.5)
                lastUtil = util and math.floor(util + 0.5) or 0
                lastPower = pwr
                lastVramUsed = memUsed
                lastVramTotal = memTot

                if (lastUtil >= 5) or (lastPower and lastPower >= 20) then
                    pollCooldownTicks = 1 -- ~3s under load
                else
                    pollCooldownTicks = 4 -- ~12s idle window for RTD3 D3cold
                end

                local color = (lastTemp >= 82) and "error" or ((lastTemp >= 72) and "tertiary" or "primary")
                setWidgetCached(true, "gpu-usage", formatBarText(lastTemp, lastVramUsed), buildActiveAcTooltip(lastIgpuPct), color)
            else
                pollCooldownTicks = 4
            end
        end
    )
end

function update()
    tick = tick + 1

    local runtimeStatus = readSys(PCI_DEV .. "/power/runtime_status")
    local powerState = readSys(PCI_DEV .. "/power_state")
    local onAc = isOnAc()
    local igpuPct = sampleIgpuPct(findIgpuDir())

    -- Case 1: dGPU sleeping in D3cold -> compact icon (0 bar redraws), tooltip shows iGPU + D3cold
    if runtimeStatus == "suspended" then
        setIntervalCached(igpuPct == nil and TICK_INIT_MS or (onAc and TICK_AC_SLEEP_MS or TICK_BAT_SLEEP_MS))
        activeSinceMs = nil
        lastTemp = nil
        lastUtil = nil
        lastPower = nil
        lastVramUsed = nil
        lastVramTotal = nil
        pollCooldownTicks = 4
        local tip = table.concat({
            readIgpuLine(igpuPct),
            string.format("RTX 5060: %s (спит, ~0 Вт)", powerState ~= "" and powerState or "D3cold"),
            "ЛКМ — открыть панель LOQ Power",
        }, "\n")
        setWidgetCached(true, "gpu-usage", "", tip, "on_surface_variant")
        return
    end

    -- Case 2: dGPU active on battery -> badge without NVML poll so dGPU can sleep asap
    if not onAc then
        activeSinceMs = nil
        setIntervalCached(igpuPct == nil and TICK_INIT_MS or TICK_BAT_ACTIVE_MS)
        local tip = table.concat({
            string.format("RTX 5060: %s (активна на батарее, NVML off)", powerState ~= "" and powerState or "D0"),
            readIgpuLine(igpuPct),
            "ЛКМ — открыть панель LOQ Power",
        }, "\n")
        setWidgetCached(true, "gpu-usage", "dGPU", tip, "tertiary")
        return
    end

    -- Case 3: dGPU active on AC -> grace window first so transient Fn+Q/ACPI wakes aren't prolonged by nvidia-smi
    setIntervalCached(igpuPct == nil and TICK_INIT_MS or TICK_AC_ACTIVE_MS)
    local nowMs = prevUptimeMs or readUptimeMs()
    if activeSinceMs == nil and nowMs then
        activeSinceMs = nowMs
    end
    local awakeMs = (nowMs and activeSinceMs) and (nowMs - activeSinceMs) or WAKE_GRACE_MS
    if awakeMs < WAKE_GRACE_MS then
        local tip = table.concat({
            readIgpuLine(igpuPct),
            string.format("RTX 5060: %s (краткое пробуждение, ожидание RTD3...)", powerState ~= "" and powerState or "D0"),
            "ЛКМ — открыть панель LOQ Power",
        }, "\n")
        setWidgetCached(true, "gpu-usage", "", tip, "on_surface_variant")
        return
    end

    if lastTemp then
        local color = (lastTemp >= 82) and "error" or ((lastTemp >= 72) and "tertiary" or "primary")
        setWidgetCached(true, "gpu-usage", formatBarText(lastTemp, lastVramUsed), buildActiveAcTooltip(igpuPct), color)
    else
        local tip = table.concat({
            string.format("RTX 5060: %s (активна, опрос...)", powerState ~= "" and powerState or "D0"),
            readIgpuLine(igpuPct),
            "ЛКМ — открыть панель LOQ Power",
        }, "\n")
        setWidgetCached(true, "gpu-usage", "dGPU", tip, "primary")
    end

    if (tick - lastPollTick) >= pollCooldownTicks then
        pollNvidiaAsync()
    end
end

function onClick()
    noctalia.togglePanel("local/loq-power:panel")
end
