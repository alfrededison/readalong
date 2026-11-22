--[[
Turns a reflowable book (EPUB, FB2, MOBI… anything crengine opens) into
chapters and text. Chapter boundaries are xpointers, which stay valid when the
font size changes; page numbers are only ever computed at runtime.
]]
local RaUtil = require("readalong/rautil")
local logger = require("logger")

local Extractor = {}

Extractor.MIN_CHAPTER_PAGES = 3   -- merge TOC entries shorter than this
Extractor.FALLBACK_PAGES = 20     -- chunk size for books without a usable TOC
Extractor.MIN_CHAPTER_BYTES = 400 -- shorter chapters are skipped (title pages…)

function Extractor.isSupported(ui)
    return ui and ui.rolling ~= nil and ui.document ~= nil
        and ui.document.getTextFromXPointers ~= nil
end

local function tocEntries(ui)
    local toc
    local ok = pcall(function()
        ui.toc:fillToc()
        toc = ui.toc.toc
    end)
    if not ok or type(toc) ~= "table" then
        ok, toc = pcall(function() return ui.document:getToc() end)
        if not ok then toc = nil end
    end
    return toc or {}
end

--[[ Returns a list of { idx, title, start_xp, end_xp }.
end_xp == "" means "until the end of the book". ]]
function Extractor.buildChapters(ui)
    local doc = ui.document
    local page_count = doc:getPageCount()
    local starts = {}
    local seen = {}
    for _, item in ipairs(tocEntries(ui)) do
        local xp = item.xpointer
        if type(xp) == "string" and xp ~= "" and not seen[xp] then
            seen[xp] = true
            local page = tonumber(item.page) or doc:getPageFromXPointer(xp) or 1
            starts[#starts + 1] = { title = RaUtil.trim(item.title or ""), xp = xp, page = page }
        end
    end
    table.sort(starts, function(a, b) return a.page < b.page end)

    -- Merge consecutive TOC entries until a group spans enough pages to be
    -- worth a request of its own.
    local merged = {}
    local cur
    for i, s in ipairs(starts) do
        if not cur then
            cur = { title = s.title, xp = s.xp, page = s.page }
        end
        local next_start = starts[i + 1]
        local next_page = next_start and next_start.page or (page_count + 1)
        if not next_start or (next_page - cur.page) >= Extractor.MIN_CHAPTER_PAGES then
            merged[#merged + 1] = cur
            cur = nil
        end
    end

    if #merged < 2 then
        -- No usable table of contents: cut the book in fixed page runs.
        merged = {}
        local page = 1
        while page <= page_count do
            local ok, xp = pcall(function() return doc:getPageXPointer(page) end)
            if ok and type(xp) == "string" and xp ~= "" then
                merged[#merged + 1] = {
                    title = string.format("Phần %d", #merged + 1), xp = xp, page = page,
                }
            end
            page = page + Extractor.FALLBACK_PAGES
        end
    end

    local chapters = {}
    for i, m in ipairs(merged) do
        chapters[#chapters + 1] = {
            idx = i,
            title = m.title ~= "" and m.title or string.format("Chương %d", i),
            start_xp = m.xp,
            end_xp = merged[i + 1] and merged[i + 1].xp or "",
        }
    end
    return chapters
end

--[[ crengine has no "end of document" xpointer. The start of the last page
would drop that page's text, so we ask for the text range of the last page as
drawn on screen and take its end, then restore the reading position. ]]
function Extractor.documentEnd(doc)
    local page_count = doc:getPageCount()
    local fallback
    pcall(function() fallback = doc:getPageXPointer(page_count) end)
    local end_xp
    local saved
    pcall(function() saved = doc:getXPointer() end)
    local ok = pcall(function()
        local Screen = require("device").screen
        doc:gotoPage(page_count)
        local range = doc:getTextFromPositions({ x = 0, y = 0 },
            { x = Screen:getWidth(), y = Screen:getHeight() }, true)
        end_xp = range and range.pos1
    end)
    if saved then
        pcall(function() doc:gotoXPointer(saved) end)
    end
    if ok and type(end_xp) == "string" and end_xp ~= "" then
        local ordered
        pcall(function() ordered = doc:compareXPointers(fallback, end_xp) end)
        if fallback == nil or ordered == 1 then
            return end_xp
        end
    end
    return fallback
end

function Extractor.textBetween(doc, start_xp, end_xp)
    if not start_xp or start_xp == "" or not end_xp or end_xp == "" then return "" end
    local ok, text = pcall(function()
        return doc:getTextFromXPointers(start_xp, end_xp)
    end)
    if not ok then
        logger.warn("ReadAlong: text extraction failed", text)
        return ""
    end
    return text or ""
end

function Extractor.chapterText(doc, chapter)
    local end_xp = chapter.end_xp
    if not end_xp or end_xp == "" then
        end_xp = Extractor.documentEnd(doc)
    end
    return Extractor.textBetween(doc, chapter.start_xp, end_xp)
end

--[[ Split text into parts of at most max_bytes, cutting at paragraph breaks
when possible, then at spaces, and never inside a UTF-8 character. ]]
function Extractor.splitText(text, max_bytes)
    local parts = {}
    local pos, len = 1, #text
    while pos <= len do
        if len - pos + 1 <= max_bytes then
            parts[#parts + 1] = text:sub(pos)
            break
        end
        local limit = pos + max_bytes - 1
        local cut
        -- Look for the last newline in the second half of the window.
        local half = pos + math.floor(max_bytes / 2)
        for i = limit, half, -1 do
            if text:byte(i) == 10 then cut = i break end
        end
        if not cut then
            for i = limit, half, -1 do
                if text:byte(i) == 32 then cut = i break end
            end
        end
        if not cut then
            cut = limit
            while cut > pos do
                local b = text:byte(cut + 1)
                if b and b >= 0x80 and b <= 0xBF then cut = cut - 1 else break end
            end
        end
        parts[#parts + 1] = text:sub(pos, cut)
        pos = cut + 1
    end
    return parts
end

-- Remove surrounding quotation marks. Done with whole strings, not a
-- character class: Lua patterns are byte-based and a class holding multi-byte
-- quote marks would also eat the tail bytes of Vietnamese letters.
local QUOTE_MARKS = { '"', "'", "“", "”", "‘", "’", "«", "»", "…" }
local function stripQuotes(s)
    local changed = true
    while changed do
        changed = false
        for _, q in ipairs(QUOTE_MARKS) do
            if #s > #q and s:sub(1, #q) == q then
                s = RaUtil.trim(s:sub(#q + 1))
                changed = true
            end
            if #s > #q and s:sub(-#q) == q then
                s = RaUtil.trim(s:sub(1, #s - #q))
                changed = true
            end
        end
    end
    return s
end

--[[ Where in the chapter does this quote sit? Returns a fraction in [0, 1),
or nil when the quote cannot be found. Tries the exact quote, then a
whitespace-insensitive match on its first words. ]]
function Extractor.locate(text, quote)
    if type(quote) ~= "string" or type(text) ~= "string" or #text == 0 then return nil end
    quote = stripQuotes(RaUtil.trim(quote))
    if #quote < 4 then return nil end
    local at = text:find(quote, 1, true)
    if not at then
        -- First ~6 words, tolerant to line breaks and repeated spaces.
        local words = {}
        for w in quote:gmatch("%S+") do
            words[#words + 1] = w:gsub("[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0")
            if #words >= 6 then break end
        end
        if #words >= 3 then
            local ok, found = pcall(string.find, text, table.concat(words, "%s+"))
            if ok then at = found end
        end
    end
    if not at then return nil end
    return math.min((at - 1) / #text, 0.999)
end

return Extractor
