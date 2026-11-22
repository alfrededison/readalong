--[[ Tolerant JSON extraction from model output. ]]
local JSON = require("json")

local JsonUtil = {}

function JsonUtil.decode(str)
    if type(str) ~= "string" or str == "" then return nil end
    local ok, res = pcall(JSON.decode, str)
    if ok and type(res) == "table" then return res end
    return nil
end

function JsonUtil.encode(tbl)
    local ok, res = pcall(JSON.encode, tbl)
    if ok then return res end
    return nil
end

-- Models often wrap JSON in ``` fences or add a sentence around it.
-- Try the raw text, then the fenced block, then the outermost {...}.
function JsonUtil.extract(text)
    if type(text) ~= "string" then return nil end
    local res = JsonUtil.decode(text)
    if res then return res end
    local fenced = text:match("```[%w]*%s*(.-)```")
    if fenced then
        res = JsonUtil.decode(fenced)
        if res then return res end
    end
    local first = text:find("{", 1, true)
    if first then
        local last
        local pos = #text
        while pos > first do
            if text:sub(pos, pos) == "}" then last = pos break end
            pos = pos - 1
        end
        if last then
            res = JsonUtil.decode(text:sub(first, last))
            if res then return res end
        end
    end
    return nil
end

return JsonUtil
