--[[
Turns a book into chapters and text.

Reflowable books (EPUB, FB2, MOBI… anything crengine opens): chapter
boundaries are xpointers, which stay valid when the font size changes; page
numbers are only ever computed at runtime.

Paged books (PDF, DjVu… with a text layer): pages never move, so boundaries
are stored as "page:N" strings in the same columns, and text comes from the
engine's per-page text boxes.
]]
local RaUtil = require("readalong/rautil")
local logger = require("logger")

local Extractor = {}

Extractor.MIN_CHAPTER_PAGES = 3   -- merge TOC entries shorter than this
Extractor.FALLBACK_PAGES = 20     -- chunk size for books without a usable TOC
Extractor.MIN_CHAPTER_BYTES = 400 -- shorter chapters are skipped (title pages…)

Extractor.TEXT_SAMPLE_PAGES = 12  -- pages probed for a text layer / size estimate

-- Paged boundaries -------------------------------------------------------------

function Extractor.pageXp(page)
    return "page:" .. tostring(page)
end

-- The page number of a "page:N" boundary, nil for an xpointer.
function Extractor.xpPage(xp)
    return type(xp) == "string" and tonumber(xp:match("^page:(%d+)$")) or nil
end

function Extractor.isPaged(ui)
    return ui ~= nil and ui.rolling == nil and ui.paging ~= nil
end

function Extractor.isSupported(ui)
    if not ui or not ui.document then return false end
    if ui.rolling ~= nil then
        return ui.document.getTextFromXPointers ~= nil
    end
    if ui.paging ~= nil then
        return ui.document.getPageTextBoxes ~= nil or ui.document.getPageText ~= nil
    end
    return false
end

-- Paged text ---------------------------------------------------------------------

-- First code point of a UTF-8 string, or nil.
local function firstCodepoint(s)
    local b1, b2, b3 = s:byte(1, 3)
    if not b1 then return nil end
    if b1 < 0x80 then return b1 end
    if b1 >= 0xC0 and b1 < 0xE0 and b2 then
        return (b1 - 0xC0) * 0x40 + (b2 - 0x80)
    end
    if b1 >= 0xE0 and b1 < 0xF0 and b2 and b3 then
        return (b1 - 0xE0) * 0x1000 + (b2 - 0x80) * 0x40 + (b3 - 0x80)
    end
    return nil
end

--[[ Lowercase Latin letter, including the accented ones Vietnamese and most
European languages use. No Unicode tables on the device, so this covers the
blocks where case is regular: Latin-1, Latin Extended-A (alternating pairs),
ơ/ư, and Latin Extended Additional (ạ…ỹ, alternating pairs). ]]
local function startsLowercase(s)
    local c = firstCodepoint(s)
    if not c then return false end
    if c >= 0x61 and c <= 0x7A then return true end
    if c >= 0xDF and c <= 0xFF then return c ~= 0xF7 end
    if c >= 0x100 and c <= 0x17F then
        -- Pairs shift by one between ĸ (0x138) and ŉ (0x149).
        if c >= 0x139 and c <= 0x148 then return c % 2 == 0 end
        return c % 2 == 1
    end
    if c == 0x1A1 or c == 0x1B0 then return true end
    if c >= 0x1EA0 and c <= 0x1EF9 then return c % 2 == 1 end
    return false
end

-- Line ends with a letter (ASCII or any multi-byte character) and a hyphen.
local function endsWithHyphenatedLetter(s)
    return s:match("[%a\128-\255]%-$") ~= nil
end

--[[ Text of one page from the engine's text boxes: a list of lines, each a
list of { word = … }. Words are joined with spaces, lines with newlines, and a
word hyphenated across a line break is glued back together. ]]
function Extractor.pageText(doc, page)
    local ok, boxes = pcall(function()
        if doc.getPageTextBoxes then return doc:getPageTextBoxes(page) end
        return doc:getPageText(page)
    end)
    if not ok or type(boxes) ~= "table" then return "" end
    local out = {}
    for _, line in ipairs(boxes) do
        local words = {}
        for _, w in ipairs(line) do
            if type(w) == "table" and type(w.word) == "string" and w.word ~= "" then
                words[#words + 1] = w.word
            end
        end
        if #words > 0 then
            local text = table.concat(words, " ")
            local prev = out[#out]
            if prev and endsWithHyphenatedLetter(prev) and startsLowercase(text) then
                out[#out] = prev:sub(1, -2) .. text
            else
                out[#out + 1] = text
            end
        end
    end
    return table.concat(out, "\n")
end

--[[ Text of pages first..last joined by blank lines. Also returns offsets:
offsets[k] is the byte position where page first+k-1 starts, and the last
entry is #text + 1, so the text has #offsets - 1 pages. ]]
function Extractor.pagesText(doc, first, last)
    local parts, offsets = {}, {}
    local pos = 1
    for p = first, last do
        offsets[#offsets + 1] = pos
        local t = Extractor.pageText(doc, p) .. "\n\n"
        parts[#parts + 1] = t
        pos = pos + #t
    end
    offsets[#offsets + 1] = pos
    return table.concat(parts), offsets
end

-- Pages to probe: spread evenly over the book.
local function samplePages(page_count, n)
    local pages = {}
    if page_count < 1 then return pages end
    n = math.min(n, page_count)
    for k = 1, n do
        pages[#pages + 1] = math.max(1, math.floor(k * page_count / (n + 1) + 0.5))
    end
    return pages
end

--[[ Does this paged book carry text? Scanned PDFs and comics do not, and
there is nothing to send for them. ]]
function Extractor.hasTextLayer(doc)
    local page_count = tonumber(doc:getPageCount()) or 0
    local bytes = 0
    for _, p in ipairs(samplePages(page_count, Extractor.TEXT_SAMPLE_PAGES)) do
        bytes = bytes + #RaUtil.trim(Extractor.pageText(doc, p))
        if bytes >= 200 then return true end
    end
    return false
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
    local paged = Extractor.isPaged(ui)
    local starts = {}
    local seen = {}
    for _, item in ipairs(tocEntries(ui)) do
        local xp, page
        if paged then
            page = tonumber(item.page)
            if page and page >= 1 and page <= page_count then
                xp = Extractor.pageXp(page)
            end
        else
            xp = item.xpointer
        end
        if type(xp) == "string" and xp ~= "" and not seen[xp] then
            seen[xp] = true
            page = page or tonumber(item.page) or doc:getPageFromXPointer(xp) or 1
            starts[#starts + 1] = { title = RaUtil.trim(item.title or ""), xp = xp, page = page,
                                    depth = tonumber(item.depth) or 1 }
        end
    end
    table.sort(starts, function(a, b) return a.page < b.page end)
    local multi_depth = false
    for _, s in ipairs(starts) do
        if s.depth ~= starts[1].depth then multi_depth = true break end
    end

    -- End page (exclusive) of entry i with its subsections.
    local function sectionEnd(i)
        for j = i + 1, #starts do
            if starts[j].depth <= starts[i].depth then return starts[j].page end
        end
        return page_count + 1
    end

    -- Merge consecutive TOC entries until a group spans enough pages to be
    -- worth a request of its own. In a nested TOC, an entry that is not
    -- deeper than the group's head and whose section is long enough always
    -- starts a group, so a chapter heading is not swallowed by a short entry
    -- before it (cover, part title) while its subsection takes its place.
    local merged = {}
    local cur
    for i, s in ipairs(starts) do
        local min = Extractor.MIN_CHAPTER_PAGES
        if not cur or (s.page - cur.page) >= min
            or (multi_depth and s.depth <= cur.depth and sectionEnd(i) - s.page >= min) then
            cur = { title = s.title, xp = s.xp, page = s.page, depth = s.depth }
            merged[#merged + 1] = cur
        end
    end

    if #merged < 2 then
        -- No usable table of contents: cut the book in fixed page runs.
        merged = {}
        local page = 1
        while page <= page_count do
            local ok, xp = true, Extractor.pageXp(page)
            if not paged then
                ok, xp = pcall(function() return doc:getPageXPointer(page) end)
            end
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

-- First and last page of a paged chapter.
local function chapterPageRange(doc, chapter)
    local first = Extractor.xpPage(chapter.start_xp)
    local last = Extractor.xpPage(chapter.end_xp)
    last = last and (last - 1) or (tonumber(doc:getPageCount()) or first)
    return first, math.max(first, last)
end

--[[ Returns the chapter's text, plus for paged books the page offsets (see
pagesText) used to place quotes on the right page. ]]
function Extractor.chapterText(doc, chapter)
    if Extractor.xpPage(chapter.start_xp) then
        return Extractor.pagesText(doc, chapterPageRange(doc, chapter))
    end
    local end_xp = chapter.end_xp
    if not end_xp or end_xp == "" then
        end_xp = Extractor.documentEnd(doc)
    end
    return Extractor.textBetween(doc, chapter.start_xp, end_xp)
end

-- Page where the chapter starts at the current layout.
function Extractor.chapterStartPage(doc, chapter)
    local page = Extractor.xpPage(chapter.start_xp)
    if page then return page end
    pcall(function() page = doc:getPageFromXPointer(chapter.start_xp) end)
    return tonumber(page)
end

--[[ The part of the chapter the reader has seen: from its start up to the
current position (paged: through the current page, which is on screen). ]]
function Extractor.textReadSoFar(doc, chapter, position)
    local first = Extractor.xpPage(chapter.start_xp)
    if first then
        local last = math.max(first, tonumber(position.page) or first)
        return (Extractor.pagesText(doc, first, last))
    end
    local here
    pcall(function() here = doc:getXPointer() end)
    return Extractor.textBetween(doc, chapter.start_xp, here)
end

--[[ Rough size in bytes of the text from the first chapter to the end, for
the spoiler-mode cost estimate. Paged books are sampled, not read whole. ]]
function Extractor.bookBytes(doc, chapters)
    local first = chapters[1]
    if not first then return 0 end
    local first_page = Extractor.xpPage(first.start_xp)
    if not first_page then
        return #Extractor.textBetween(doc, first.start_xp, Extractor.documentEnd(doc))
    end
    local page_count = tonumber(doc:getPageCount()) or first_page
    local span = page_count - first_page + 1
    local sample = samplePages(span, Extractor.TEXT_SAMPLE_PAGES)
    if #sample == 0 then return 0 end
    local bytes = 0
    for _, k in ipairs(sample) do
        bytes = bytes + #Extractor.pageText(doc, first_page + k - 1)
    end
    return math.floor(bytes / #sample * span)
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
whitespace-insensitive match on its first words.

With page offsets (paged books) the fraction is in pages, not bytes, so that
it maps back to the page holding the quote even when pages carry very
different amounts of text. Paged positions are only page-precise, so the
fraction points at the middle of that page. ]]
function Extractor.locate(text, quote, offsets)
    local at = Extractor.find(text, quote)
    if not at then return nil end
    if offsets and #offsets >= 2 then
        local n = #offsets - 1
        for k = 1, n do
            if at < offsets[k + 1] then
                -- Centre of the page: a fraction at the page's edge can
                -- round down to the previous page in posToPage.
                return math.min(((k - 1) + 0.5) / n, 0.999)
            end
        end
        return 0.999
    end
    return math.min((at - 1) / #text, 0.999)
end

-- Byte position of the quote in the text, or nil.
function Extractor.find(text, quote)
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
    return at
end

return Extractor
