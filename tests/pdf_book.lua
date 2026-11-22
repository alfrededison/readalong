-- Runs the whole plugin on a real PDF: chapter list from its outline, text
-- from its pages, ingest, thread placement, anti-spoiler filtering and the
-- resume brief. Requests go to a mock model, or to a real provider when
-- run_tests.py found READALONG_* settings (py_live).
package.path = PLUGIN .. "/?.lua;" .. TESTDIR .. "/?.lua;" .. package.path
dofile(TESTDIR .. "/stubs.lua")

local Extractor = require("readalong/extractor")
local Provider = require("readalong/provider")
local Resume = require("readalong/resume")
local Store = require("readalong/store")
local RaUtil = require("readalong/rautil")

local live = py_live ~= nil
local shown = installUiStubs()

-- KOReader's PdfDocument, backed by PyMuPDF.
local doc = {
    file = py_pdf.path,
    getPageCount = function() return py_pdf.page_count end,
    getPageTextBoxes = function(_, p) return py_pdf.page_boxes(p) end,
}
local toc = {}
for i = 1, #py_pdf.toc do
    local e = py_pdf.toc[i]
    toc[#toc + 1] = { title = e.title, page = e.page, depth = e.depth }
end
local current_page
local events = {}
local ui = {
    paging = {}, document = doc,
    toc = { fillToc = function() end, toc = toc },
    menu = { registerToMainMenu = function() end },
    doc_settings = { readSetting = function() return "pdf-under-test" end },
    doc_props = { display_title = "PDF under test" },
    link = { addCurrentLocationToStack = function() end },
    getCurrentPage = function() return current_page end,
    handleEvent = function(_, ev) events[#events + 1] = ev end,
}

-- 1. Format and chapters -----------------------------------------------------------
check(Extractor.isSupported(ui), "pdf supported")
check(Extractor.isPaged(ui), "pdf is paged")
check(Extractor.hasTextLayer(doc), "pdf has a text layer")

local chapters = Extractor.buildChapters(ui)
check(#chapters >= 2, "chapters built (" .. #chapters .. ")")
print(string.format("\n%d pages, %d outline entries -> %d chapters", py_pdf.page_count, #toc, #chapters))
print(string.format("%-4s %-55s %9s %8s %5s", "idx", "title", "pages", "bytes", "parts"))
local total_bytes = 0
for _, ch in ipairs(chapters) do
    local text, offsets = Extractor.chapterText(doc, ch)
    local first = Extractor.xpPage(ch.start_xp)
    local last = first + #offsets - 2
    total_bytes = total_bytes + #text
    print(string.format("%-4d %-55s %4d-%-4d %8d %5d", ch.idx, RaUtil.truncate(ch.title, 52),
        first, last, #text, #Extractor.splitText(text, 60000)))
    check(offsets[#offsets] == #text + 1, "offsets cover chapter " .. ch.idx)
end
local estimate = Extractor.bookBytes(doc, chapters)
print(string.format("text: %d bytes read, %d estimated from samples", total_bytes, estimate))
check(math.abs(estimate - total_bytes) < total_bytes * 0.5, "size estimate within 50%")

-- Pick the reading position: about the middle of the 5th chapter.
local reading = chapters[math.min(5, #chapters)]
local r_first = Extractor.xpPage(reading.start_xp)
local r_last = (Extractor.xpPage(reading.end_xp) or py_pdf.page_count + 1) - 1
current_page = math.floor((r_first + r_last) / 2)

-- 2. Mock model: quotes a line from the middle of each part ---------------------------
local requests = {}
local expected_page = {}   -- setup text -> page holding its quote
local page_text_cache = {}
local function pageText(p)
    page_text_cache[p] = page_text_cache[p] or Extractor.pageText(doc, p)
    return page_text_cache[p]
end
local function pageOf(line)
    for p = 1, py_pdf.page_count do
        if pageText(p):find(line, 1, true) then return p end
    end
end

local function mockReply(body)
    local user = body.messages[2].content
    local part = user:match("<<<\n(.*)\n>>>")
    if not part then -- resume brief: plain text
        return "TRƯỚC ĐÓ\nBản nhắc lại thử.\nCHƯƠNG ĐANG ĐỌC\n…\nCẦN NHỚ\n…"
    end
    local lines = {}
    for l in part:gmatch("[^\n]+") do
        local n = select(2, l:gsub("%S+", ""))
        if n >= 8 then lines[#lines + 1] = l end
    end
    local reply = { summary = "Tóm tắt thử " .. #requests, entities = {}, setups = {}, payoffs = {} }
    if #lines > 0 then
        local line = lines[math.max(1, math.floor(#lines * 0.6))]
        local words = {}
        for w in line:gmatch("%S+") do words[#words + 1] = w if #words == 10 then break end end
        local quote = table.concat(words, " ")
        local text = "Điểm để ngỏ " .. #requests
        expected_page[text] = pageOf(quote)
        reply.setups[1] = { text = text, quote = quote }
    end
    local open_id = user:match("thread_id (%d+):")
    if open_id then
        reply.payoffs[1] = { thread_id = tonumber(open_id), text = "Giải đáp thử", quote = "không có trong sách" }
    end
    return json.encode(reply)
end

Provider.perform = function(req)
    local body = json.decode(req.body)
    requests[#requests + 1] = req.body
    if live then return py_live.post(req.url, req.headers, req.body) end
    return json.encode{ code = 200, body = json.encode{
        choices = { { message = { content = mockReply(body) } } },
        usage = { prompt_tokens = math.floor(#req.body / 4), completion_tokens = 200 } } }
end

-- 3. Open the book, enable it without spoilers, let the queue run ------------------------
local ReadAlong = dofile(PLUGIN .. "/main.lua")
settings_data = {
    base_url = live and py_live.base_url or "http://mock.test/v1",
    model = live and py_live.model or "mock",
    api_key = live and py_live.api_key or "",
    preset = "custom", rpm = 6, use_subprocess = false, json_mode = true,
    ask_new_book = true, auto_brief = true, notify_threads = true,
    short_gap_h = 8, long_gap_h = 72, language = "tiếng Việt", max_chapter_bytes = 60000,
}
local plugin = ReadAlong:new(pluginAttrs(ui))
plugin:setupBook()
eq(plugin.unsupported, nil, "pdf not flagged unsupported")
eq(shown[#shown].kind, "buttondialog", "asked whether to use the plugin")
shown[#shown].buttons[1][1].callback() -- on, no spoilers
check(plugin.active, "plugin active")

local pos = plugin:getPosition()
eq(pos.idx, reading.idx, "reading position chapter")
eq(plugin:posToPage(pos.pos), current_page, "position round trip")
print(string.format("\nreading page %d = chapter %d (%s), frac %.2f",
    current_page, pos.idx, reading.title, pos.frac))

runUntil(clock + 6 * 3600)
local stored = Store.getChapters("pdf-under-test")
local done, failed = 0, 0
for _, ch in ipairs(stored) do
    if ch.status == "done" then done = done + 1 end
    if ch.status == "failed" then failed = failed + 1 end
    if ch.idx <= pos.idx + 1 then
        check(ch.status == "done", "chapter " .. ch.idx .. " ingested (" .. ch.status .. ")")
    else
        eq(ch.status, "pending", "chapter " .. ch.idx .. " left alone (spoilers off)")
    end
end
print(string.format("ingest: %d requests, %d chapters done, %d failed; %s",
    #requests, done, failed, plugin.ingest:statusText()))

-- Anti-spoiler: no line from past chapter idx+1 left the device.
local after = stored[pos.idx + 2]
if after then
    local first = Extractor.xpPage(after.start_xp)
    local leaked = 0
    for p = first, math.min(first + 9, py_pdf.page_count) do
        for l in pageText(p):gmatch("[^\n]+") do
            if select(2, l:gsub("%S+", "")) >= 8 then
                for _, body in ipairs(requests) do
                    if body:find(json.encode(l):sub(2, -2), 1, true) then leaked = leaked + 1 end
                end
            end
        end
    end
    eq(leaked, 0, "no text from unread chapters was sent")
end

-- 4. Threads land on the page of their quote --------------------------------------------
local threads = Store.getThreads("pdf-under-test")
plugin:onChapterIngested()
print(string.format("threads: %d", #threads))
for _, t in ipairs(threads) do
    local page = plugin:posToPage(t.setup_pos)
    local want = expected_page[t.setup_text]
    if live then
        print(string.format("  p.%-4d %s %s", page, t.status == "resolved" and "[đã giải đáp]" or "[mở]",
            RaUtil.truncate(t.setup_text, 120)))
    elseif want then
        eq(page, want, "thread '" .. t.setup_text .. "' on its quote's page")
    end
end
if not live then check(#threads > 0, "threads recorded") end

-- 5. Resume brief: current chapter up to this page, nothing after ---------------------------
local messages = Resume.build(plugin, "long", 4 * 86400)
check(messages ~= nil, "brief prompt built")
local prompt = messages[2].content
local function aLine(p)
    for l in pageText(p):gmatch("[^\n]+") do
        if select(2, l:gsub("%S+", "")) >= 8 then return l end
    end
end
local here_line, next_line = aLine(current_page), aLine(current_page + 1)
if here_line then check(prompt:find(here_line, 1, true) ~= nil, "brief includes the current page") end
if next_line then check(prompt:find(next_line, 1, true) == nil, "brief stops at the current page") end
print(string.format("brief prompt: %d bytes", #prompt))

if live then
    clock = clock + 100 * 3600
    plugin:maybeBrief(plugin.book.last_closed_at or (clock - 100 * 3600))
    plugin:showBrief("long", 100 * 3600, false)
    runUntil(clock + 5)
    local last = shown[#shown]
    if last.kind == "textviewer" then
        print("\n--- brief from " .. py_live.model .. " ---\n" .. last.text .. "\n---")
    else
        print("brief not shown: " .. tostring(last.text))
    end
    for _, ch in ipairs(Store.getChapters("pdf-under-test")) do
        if ch.status == "done" and ch.summary ~= "" then
            print(string.format("\n[%d] %s\n%s", ch.idx, ch.title, RaUtil.truncate(ch.summary, 600)))
        end
    end
end

plugin:onCloseDocument()
Store.deleteBookData("pdf-under-test")
print(string.format("\n%d passed, %d failed", passed, failures))
return failures == 0
