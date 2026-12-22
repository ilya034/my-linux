--!nonstrict
-- Lightweight JSON decoder: prefers host `noctalia.json.decode` when available,
-- with a pure-Luau fallback for older Noctalia builds and standalone tests.

local M = {}

local function decodePureLuau(str)
    local pos = 1
    local len = #str

    local function skipWs()
        while pos <= len do
            local b = string.byte(str, pos)
            if b == 32 or b == 9 or b == 10 or b == 13 then
                pos = pos + 1
            else
                break
            end
        end
    end

    local parseValue

    local function parseString()
        pos = pos + 1 -- skip opening "
        local out = {}
        while pos <= len do
            local c = string.sub(str, pos, pos)
            if c == '"' then
                pos = pos + 1
                return table.concat(out)
            elseif c == "\\" then
                pos = pos + 1
                local esc = string.sub(str, pos, pos)
                if esc == '"' or esc == "\\" or esc == "/" then
                    table.insert(out, esc)
                    pos = pos + 1
                elseif esc == "n" then
                    table.insert(out, "\n")
                    pos = pos + 1
                elseif esc == "r" then
                    table.insert(out, "\r")
                    pos = pos + 1
                elseif esc == "t" then
                    table.insert(out, "\t")
                    pos = pos + 1
                elseif esc == "b" then
                    table.insert(out, "\b")
                    pos = pos + 1
                elseif esc == "f" then
                    table.insert(out, "\f")
                    pos = pos + 1
                elseif esc == "u" then
                    local hex = string.sub(str, pos + 1, pos + 4)
                    local cp = tonumber(hex, 16)
                    if cp and cp < 128 then
                        table.insert(out, string.char(cp))
                    elseif cp == 0x00B0 then
                        table.insert(out, "°")
                    else
                        table.insert(out, "?")
                    end
                    pos = pos + 5
                else
                    pos = pos + 1
                end
            else
                table.insert(out, c)
                pos = pos + 1
            end
        end
        return nil
    end

    local function parseNumber()
        local numStr = str:match("^%-?%d+%.?%d*[eE]?[%+%-]?%d*", pos)
        if not numStr or numStr == "" then
            return nil
        end
        pos = pos + #numStr
        return tonumber(numStr)
    end

    local function parseArray()
        pos = pos + 1 -- skip [
        local arr = {}
        skipWs()
        if string.sub(str, pos, pos) == "]" then
            pos = pos + 1
            return arr
        end
        while pos <= len do
            skipWs()
            local val = parseValue()
            table.insert(arr, val)
            skipWs()
            local c = string.sub(str, pos, pos)
            if c == "," then
                pos = pos + 1
            elseif c == "]" then
                pos = pos + 1
                return arr
            else
                return nil
            end
        end
        return nil
    end

    local function parseObject()
        pos = pos + 1 -- skip {
        local obj = {}
        skipWs()
        if string.sub(str, pos, pos) == "}" then
            pos = pos + 1
            return obj
        end
        while pos <= len do
            skipWs()
            if string.sub(str, pos, pos) ~= '"' then
                return nil
            end
            local k = parseString()
            if k == nil then
                return nil
            end
            skipWs()
            if string.sub(str, pos, pos) ~= ":" then
                return nil
            end
            pos = pos + 1
            skipWs()
            obj[k] = parseValue()
            skipWs()
            local c = string.sub(str, pos, pos)
            if c == "," then
                pos = pos + 1
            elseif c == "}" then
                pos = pos + 1
                return obj
            else
                return nil
            end
        end
        return nil
    end

    parseValue = function()
        skipWs()
        if pos > len then
            return nil
        end
        local c = string.sub(str, pos, pos)
        if c == "{" then
            return parseObject()
        elseif c == "[" then
            return parseArray()
        elseif c == '"' then
            return parseString()
        elseif c == "t" and string.sub(str, pos, pos + 3) == "true" then
            pos = pos + 4
            return true
        elseif c == "f" and string.sub(str, pos, pos + 4) == "false" then
            pos = pos + 5
            return false
        elseif c == "n" and string.sub(str, pos, pos + 3) == "null" then
            pos = pos + 4
            return nil
        else
            return parseNumber()
        end
    end

    local ok, res = pcall(parseValue)
    if ok then
        return res
    end
    return nil
end

function M.decode(str)
    if type(str) ~= "string" or str == "" then
        return nil
    end
    if noctalia and noctalia.json and noctalia.json.decode then
        local ok, res = pcall(noctalia.json.decode, str)
        if ok and res ~= nil then
            return res
        end
    end
    return decodePureLuau(str)
end

return M
