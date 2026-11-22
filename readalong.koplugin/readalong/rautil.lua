--[[ Small pure helpers shared by the ReadAlong modules. ]]
local RaUtil = {}

function RaUtil.trim(s)
    if type(s) ~= "string" then return "" end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- Cut a UTF-8 string to at most n bytes without splitting a multi-byte char.
function RaUtil.truncate(s, n, ellipsis)
    if type(s) ~= "string" then return "" end
    if #s <= n then return s end
    local cut = n
    -- Bytes 0x80..0xBF are continuation bytes: step back to the char start.
    while cut > 0 do
        local b = s:byte(cut + 1)
        if b and b >= 0x80 and b <= 0xBF then
            cut = cut - 1
        else
            break
        end
    end
    return s:sub(1, cut) .. (ellipsis or "…")
end

-- Keep the last n bytes, again on a UTF-8 boundary.
function RaUtil.tail(s, n)
    if type(s) ~= "string" then return "" end
    if #s <= n then return s end
    local start = #s - n + 1
    while start <= #s do
        local b = s:byte(start)
        if b >= 0x80 and b <= 0xBF then
            start = start + 1
        else
            break
        end
    end
    return s:sub(start)
end

function RaUtil.clamp(x, lo, hi)
    if x < lo then return lo end
    if x > hi then return hi end
    return x
end

-- Collapse whitespace so quotes from the model can be matched in book text.
function RaUtil.squash(s)
    return (RaUtil.trim(s):gsub("%s+", " "))
end

function RaUtil.formatDuration(seconds)
    seconds = math.max(0, math.floor(seconds))
    local days = math.floor(seconds / 86400)
    local hours = math.floor((seconds % 86400) / 3600)
    if days > 0 then
        return string.format("%d ngày %d giờ", days, hours)
    end
    local minutes = math.floor((seconds % 3600) / 60)
    if hours > 0 then
        return string.format("%d giờ %d phút", hours, minutes)
    end
    return string.format("%d phút", minutes)
end

return RaUtil
