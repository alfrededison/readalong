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

-- Remove surrounding quotation marks (and a trailing or leading ellipsis),
-- trimmed. Done with whole strings, not a character class: Lua patterns are
-- byte-based and a class holding multi-byte quote marks would also eat the
-- tail bytes of Vietnamese letters.
local QUOTE_MARKS = { '"', "'", "“", "”", "‘", "’", "«", "»", "…" }
function RaUtil.stripQuotes(s)
    s = RaUtil.trim(s)
    local changed = true
    while changed do
        changed = false
        for _, q in ipairs(QUOTE_MARKS) do
            if #s >= #q and s:sub(1, #q) == q then
                s = RaUtil.trim(s:sub(#q + 1))
                changed = true
            end
            if #s >= #q and #s > 0 and s:sub(-#q) == q then
                s = RaUtil.trim(s:sub(1, #s - #q))
                changed = true
            end
        end
    end
    return s
end

-- Collapse whitespace so quotes from the model can be matched in book text.
function RaUtil.squash(s)
    return (RaUtil.trim(s):gsub("%s+", " "))
end

--[[ Stray-script detection.

Models sometimes leak characters of another script into an answer
("gợi起", "dàn nhạc管"). Books can be in any language and answers may quote
the book's own names and terms, so a run of letters is only "stray" when its
script differs from the answer's main script and the run does not appear
verbatim in the source text. Latin is never flagged: it is the usual script
for quoted names and terms, and leaks into Latin answers can't be told apart
from them anyway. ]]

-- Greek is left out on purpose: in other-language answers it is mostly
-- science notation (β, μm), not a leak.
local SCRIPT_RANGES = {
    { 0x0400, 0x052F, "cyrillic" },
    { 0x0590, 0x05FF, "hebrew" },
    { 0x0600, 0x06FF, "arabic" }, { 0x0750, 0x077F, "arabic" },
    { 0x0900, 0x097F, "devanagari" },
    { 0x0E00, 0x0E7F, "thai" },
    { 0x1100, 0x11FF, "hangul" }, { 0x3130, 0x318F, "hangul" }, { 0xAC00, 0xD7AF, "hangul" },
    { 0x2E80, 0x2FDF, "cjk" }, { 0x3040, 0x30FF, "cjk" }, { 0x3100, 0x312F, "cjk" },
    { 0x3190, 0x31FF, "cjk" }, { 0x3400, 0x4DBF, "cjk" }, { 0x4E00, 0x9FFF, "cjk" },
    { 0xF900, 0xFAFF, "cjk" }, { 0xFF66, 0xFF9F, "cjk" }, { 0x20000, 0x3FFFF, "cjk" },
}

-- Scripts written in inflected words: a quoted name may carry an ending the
-- book doesn't have (Раскольникова), so its stem is enough.
local INFLECTED = { cyrillic = true }

-- A main script that routinely mixes in another one (Korean hanja).
local COMPANION = { hangul = "cjk" }

-- Script of a code point: "latin", one of the names above, or nil for
-- digits, punctuation, symbols and marks.
local function scriptOf(cp)
    if cp < 0x80 then
        if (cp >= 0x41 and cp <= 0x5A) or (cp >= 0x61 and cp <= 0x7A) then return "latin" end
        return nil
    end
    if (cp >= 0xC0 and cp <= 0x24F and cp ~= 0xD7 and cp ~= 0xF7)
        or (cp >= 0x1E00 and cp <= 0x1EFF) then
        return "latin"
    end
    for _, r in ipairs(SCRIPT_RANGES) do
        if cp >= r[1] and cp <= r[2] then return r[3] end
    end
    return nil
end

-- Iterate a UTF-8 string as (start byte, end byte, code point).
local function utf8chars(s)
    local i, n = 1, #s
    return function()
        if i > n then return nil end
        local b = s:byte(i)
        local len, cp
        if b < 0x80 then len, cp = 1, b
        elseif b >= 0xF0 then len, cp = 4, b % 0x08
        elseif b >= 0xE0 then len, cp = 3, b % 0x10
        elseif b >= 0xC0 then len, cp = 2, b % 0x20
        else len, cp = 1, 0xFFFD end -- stray continuation byte
        for k = 1, len - 1 do
            local c = s:byte(i + k)
            if not c or c < 0x80 or c > 0xBF then len, cp = k, 0xFFFD break end
            cp = cp * 64 + (c % 0x40)
        end
        local start = i
        i = i + len
        return start, i - 1, cp
    end
end

--[[ The script most letters of text are written in. Pass the whole answer:
a short field ("与Raskolnikov的对话") can be mostly Latin names. Ties go to
the alphabetically first script so the result doesn't depend on pairs(). ]]
function RaUtil.mainScript(text)
    if type(text) ~= "string" then return nil end
    local counts = {}
    for _, _, cp in utf8chars(text) do
        local sc = scriptOf(cp)
        if sc then counts[sc] = (counts[sc] or 0) + 1 end
    end
    local main, best = nil, 0
    for sc, n in pairs(counts) do
        if n > best or (n == best and sc < main) then main, best = sc, n end
    end
    return main
end

local function inSource(run, script, source)
    if source:find(run.text, 1, true) then return true end
    if INFLECTED[script] and #run.chars >= 4 then
        local keep = math.max(3, #run.chars - 3)
        return source:find(run.text:sub(1, run.chars[keep]), 1, true) ~= nil
    end
    return false
end

--[[ Runs of letters in a non-Latin script other than the answer's main one
(main, or else the main script of text itself) that are not found in source.
Returns a list of {s, e, text}. ]]
function RaUtil.strayRuns(text, source, main)
    if type(text) ~= "string" or text == "" then return {} end
    main = main or RaUtil.mainScript(text)
    local runs = {}
    local cur
    for s, e, cp in utf8chars(text) do
        local sc = scriptOf(cp)
        if sc and sc ~= "latin" then
            if cur and cur.script == sc and cur.e == s - 1 then
                cur.e = e
            else
                cur = { s = s, e = e, script = sc, chars = {} }
                runs[#runs + 1] = cur
            end
            cur.chars[#cur.chars + 1] = e - cur.s + 1 -- byte length up to this char
        else
            cur = nil
        end
    end
    local out = {}
    for _, r in ipairs(runs) do
        if r.script ~= main and COMPANION[main] ~= r.script then
            r.text = text:sub(r.s, r.e)
            if type(source) ~= "string" or not inSource(r, r.script, source) then
                out[#out + 1] = { s = r.s, e = r.e, text = r.text }
            end
        end
    end
    return out
end

-- Remove the stray runs found by strayRuns, then the brackets, quotes and
-- spaces they leave behind.
function RaUtil.stripStray(text, source, main)
    local runs = RaUtil.strayRuns(text, source, main)
    if #runs == 0 then return text end
    for i = #runs, 1, -1 do
        text = text:sub(1, runs[i].s - 1) .. text:sub(runs[i].e + 1)
    end
    text = text:gsub("%(%s*%)", ""):gsub("“%s*”", ""):gsub("「%s*」", ""):gsub("\"%s*\"", "")
    text = text:gsub("[ \t]+([,%.;:!%?])", "%1"):gsub("[ \t][ \t]+", " ")
    return RaUtil.trim(text)
end

-- tr translates the format strings (the plugin's gettext); without it the
-- text stays Vietnamese, as the prompts are.
function RaUtil.formatDuration(seconds, tr)
    tr = tr or function(s) return s end
    seconds = math.max(0, math.floor(seconds))
    local days = math.floor(seconds / 86400)
    local hours = math.floor((seconds % 86400) / 3600)
    if days > 0 then
        return string.format(tr("%d ngày %d giờ"), days, hours)
    end
    local minutes = math.floor((seconds % 3600) / 60)
    if hours > 0 then
        return string.format(tr("%d giờ %d phút"), hours, minutes)
    end
    return string.format(tr("%d phút"), minutes)
end

return RaUtil
