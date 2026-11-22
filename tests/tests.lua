-- Test suite for readalong.koplugin, run under LuaJIT with KOReader stubbed.
package.path = PLUGIN .. "/?.lua;" .. TESTDIR .. "/?.lua;" .. package.path

local failures, passed = 0, 0
local function check(cond, name)
    if cond then
        passed = passed + 1
    else
        failures = failures + 1
        print("FAIL: " .. name)
    end
end
local function eq(a, b, name)
    check(a == b, name .. " (got " .. tostring(a) .. ", want " .. tostring(b) .. ")")
end

-- Virtual clock ---------------------------------------------------------------
local clock = 1800000000
local real_time = os.time
os.time = function(t) if t then return real_time(t) end return clock end

-- KOReader stubs --------------------------------------------------------------
local json = require("json")
package.loaded["json"] = json
package.loaded["logger"] = { warn = function() end, err = function(...) print("ERR", ...) end,
                             dbg = function() end, info = function() end }
package.loaded["gettext"] = function(s) return s end
package.loaded["datastorage"] = { getSettingsDir = function() return "/tmp" end }
package.loaded["device"] = { canUseWAL = function() return false end,
                             screen = { getWidth = function() return 600 end, getHeight = function() return 800 end } }

local settings_data = {}
package.loaded["luasettings"] = {
    open = function()
        return {
            readSetting = function(_, k) return settings_data[k] end,
            saveSetting = function(_, k, v) settings_data[k] = v end,
            flush = function() end,
        }
    end,
}

-- Scheduler with a virtual clock.
local tasks = {}
local UIManager = {}
function UIManager:scheduleIn(delay, fn) tasks[#tasks + 1] = { at = clock + delay, fn = fn } end
function UIManager:nextTick(fn) self:scheduleIn(0, fn) end
function UIManager:unschedule(fn)
    for i = #tasks, 1, -1 do if tasks[i].fn == fn then table.remove(tasks, i) end end
end
function UIManager:preventStandby() end
function UIManager:allowStandby() end
function UIManager:show() end
function UIManager:close() end
package.loaded["ui/uimanager"] = UIManager
-- Run scheduled tasks until the virtual clock reaches `until_t`.
local function runUntil(until_t)
    while true do
        table.sort(tasks, function(a, b) return a.at < b.at end)
        local t = tasks[1]
        if not t or t.at > until_t then break end
        table.remove(tasks, 1)
        if t.at > clock then clock = t.at end
        t.fn()
    end
    if until_t > clock then clock = until_t end
end

local online = true
package.loaded["ui/network/manager"] = { isConnected = function() return online end }

-- ljsqlite3 shim over the Python sqlite3 bridge.
local SQ3 = {}
function SQ3.open(path)
    local h = py_sql.open(path)
    local conn = {}
    function conn:exec(sql) py_sql.exec(h, sql) end
    function conn:rowexec(sql)
        local rows = py_sql.query(h, sql, {}, 0)
        return rows[1] and rows[1][1]
    end
    function conn:prepare(sql)
        local stmt = { args = {}, n = 0 }
        function stmt:bind(...)
            self.n = select("#", ...)
            self.args = { ... }
            self.rows = nil
            return self
        end
        function stmt:step()
            if not self.rows then
                self.rows = py_sql.query(h, sql, self.args, self.n)
                self.i = 0
            end
            self.i = self.i + 1
            return self.rows[self.i]
        end
        function stmt:clearbind() self.args = {} self.n = 0 return self end
        function stmt:reset() self.rows = nil return self end
        function stmt:close() end
        return stmt
    end
    function conn:close() py_sql.close(h) end
    return conn
end
package.loaded["lua-ljsqlite3/init"] = SQ3

-- Modules under test ----------------------------------------------------------
local RaUtil = require("readalong/rautil")
local JsonUtil = require("readalong/jsonutil")
local Settings = require("readalong/settings")
local Provider = require("readalong/provider")
local Extractor = require("readalong/extractor")
local Prompts = require("readalong/prompts")
local Store = require("readalong/store")
local Threads = require("readalong/threads")
local Ingest = require("readalong/ingest")
local Resume = require("readalong/resume")

-- 1. RaUtil ---------------------------------------------------------------------
do
    local s = "Tiếng Việt có dấu"
    for n = 1, #s do
        local cut = RaUtil.truncate(s, n, "")
        check(#cut <= n, "truncate length " .. n)
        -- A valid cut must be a prefix that does not end inside a character.
        local nextb = s:byte(#cut + 1)
        check(not nextb or nextb < 0x80 or nextb > 0xBF, "truncate boundary " .. n)
        local tail = RaUtil.tail(s, n)
        local first = tail:byte(1)
        check(not first or first < 0x80 or first > 0xBF, "tail boundary " .. n)
    end
    eq(RaUtil.truncate("abc", 10), "abc", "truncate short")
    eq(RaUtil.trim("  x y \n"), "x y", "trim")
    eq(RaUtil.formatDuration(3 * 86400 + 2 * 3600), "3 ngày 2 giờ", "duration days")
end

-- 2. JsonUtil ---------------------------------------------------------------------
do
    eq(JsonUtil.extract('{"summary":"a"}').summary, "a", "json plain")
    eq(JsonUtil.extract('```json\n{"summary":"b"}\n```').summary, "b", "json fenced")
    eq(JsonUtil.extract('Đây là kết quả: {"summary":"c"} Hết.').summary, "c", "json embedded")
    eq(JsonUtil.extract("không phải json"), nil, "json garbage")
    eq(JsonUtil.extract(nil), nil, "json nil")
end

-- 3. Extractor (pure parts) ---------------------------------------------------------
do
    local para = string.rep("Một câu tiếng Việt khá dài để thử cắt đoạn. ", 20) .. "\n"
    local text = string.rep(para, 30)
    local parts = Extractor.splitText(text, 5000)
    check(#parts > 1, "split makes parts")
    eq(table.concat(parts), text, "split loses nothing")
    for i, p in ipairs(parts) do
        check(#p <= 5000, "part size " .. i)
        local first = p:byte(1)
        check(first < 0x80 or first > 0xBF, "part starts on a char " .. i)
    end
    local nospace = string.rep("ờ", 4000)
    local hard = Extractor.splitText(nospace, 1000)
    eq(table.concat(hard), nospace, "hard split loses nothing")
    for i, p in ipairs(hard) do
        check(#p % 3 == 0, "hard split keeps chars whole " .. i)
    end

    local chapter = "Mở đầu chương.\nÔng lão cất chiếc hộp gỗ vào\n  tủ và khóa lại. Rồi mọi chuyện tiếp diễn.\n"
        .. string.rep("x", 1000)
    local f = Extractor.locate(chapter, "“Ông lão cất chiếc hộp gỗ vào tủ và khóa lại”")
    check(f and f > 0 and f < 0.1, "locate tolerant to line break and quotes")
    eq(Extractor.locate(chapter, "câu này không có trong sách đâu nhé"), nil, "locate miss")
    eq(Extractor.locate(chapter, "ờ"), nil, "locate too short")
    local g = Extractor.locate("abc ờ ời ơi là trời ờ", "ời ơi là trời ờ")
    check(g and g > 0, "locate keeps trailing Vietnamese letter intact")
end

-- 4. Provider.parse ---------------------------------------------------------------
do
    local function raw(t) return json.encode(t) end
    local okres = Provider.parse(raw{ code = 200, body = json.encode{
        choices = { { message = { content = "xin chào" } } },
        usage = { prompt_tokens = 10, completion_tokens = 3 } } })
    check(okres.ok and okres.text == "xin chào" and okres.usage.input == 10, "parse ok")
    local parts = Provider.parse(raw{ code = 200, body = json.encode{
        choices = { { message = { content = { { type = "text", text = "a" }, { type = "text", text = "b" } } } } } } })
    eq(parts.text, "ab", "parse content parts")
    eq(Provider.parse(raw{ code = 401, body = '{"error":{"message":"bad key"}}' }).kind, "auth", "parse 401")
    eq(Provider.parse(raw{ code = 401, body = '{"error":{"message":"bad key"}}' }).message, "bad key", "parse msg")
    eq(Provider.parse(raw{ code = 429, body = '[{"error":{"message":"quota"}}]', retry_after = 12 }).retry_after, 12, "parse retry-after")
    eq(Provider.parse(raw{ code = 429, body = "" }).kind, "rate", "parse 429")
    eq(Provider.parse(raw{ code = 400, body = "{}" }).kind, "bad_request", "parse 400")
    eq(Provider.parse(raw{ code = 503, body = "oops" }).kind, "transient", "parse 503")
    eq(Provider.parse(raw{ network_error = "timeout" }).kind, "network", "parse network")
    eq(Provider.parse(nil).kind, "network", "parse nil")
    eq(Provider.parse(raw{ code = 200, body = "{}" }).kind, "bad_response", "parse empty 200")

    settings_data = { base_url = "https://example.test/v1/", model = "m1", api_key = "k", preset = "custom" }
    local req = Provider.buildRequest(Settings, { { role = "user", content = "hi" } }, { json = true })
    eq(req.url, "https://example.test/v1/chat/completions", "request url")
    eq(req.headers["Authorization"], "Bearer k", "request auth header")
    eq(req.headers["Content-Length"], tostring(#req.body), "request content-length")
    check(req.used_json_mode, "request json mode")
    settings_data.api_key = ""
    eq(Provider.buildRequest(Settings, {}, {}).headers["Authorization"], nil, "no auth header without key")
    check(Settings:isConfigured(), "custom preset configured without key")
    settings_data.preset = "gemini"
    check(not Settings:isConfigured(), "gemini needs a key")
end

-- 5. Threads ------------------------------------------------------------------------
do
    local threads = {
        { id = 1, setup_pos = 1.2, payoff_pos = 3.5, status = "resolved" },
        { id = 2, setup_pos = 3.52, payoff_pos = 7.1, status = "resolved" },
        { id = 3, setup_pos = 2.0, payoff_pos = -1, status = "open" },
    }
    local off = Threads.onPage(threads, 3.5, 3.6, false)
    eq(#off, 1, "spoil off: one hit")
    eq(off[1].kind, "recall", "spoil off: recall only")
    local on = Threads.onPage(threads, 3.5, 3.6, true)
    eq(#on, 2, "spoil on: recall + explain")
    eq(#Threads.openAt(threads, 3.6), 2, "open at 3.6: unresolved + not yet answered")
    eq(#Threads.resolvedBefore(threads, 3.6), 1, "resolved before 3.6")
end

-- 6. Store + Ingest + Resume integration -----------------------------------------------
Store.init()

-- A fake book: 4 chapters, xpointers are just "c1".."c4" and "end".
local chapter_text = {
    c1 = "Chương một. " .. string.rep("Lan tìm thấy một chiếc chìa khóa lạ dưới gốc đa. ", 30),
    c2 = "Chương hai. " .. string.rep("Lan hỏi bà về chiếc chìa khóa nhưng bà lảng đi. ", 30),
    c3 = "Chương ba. " .. string.rep("Chiếc chìa khóa mở được cái rương trên gác xép. ", 30),
    c4 = "ngắn",
}
local order = { c1 = 1, c2 = 2, c3 = 3, c4 = 4, ["end"] = 5 }
local doc = {
    getTextFromXPointers = function(_, a, b)
        if a == "c2" and b == "here" then return chapter_text.c2:sub(1, 600) end
        local out = {}
        for i = order[a], order[b] - 1 do out[#out + 1] = chapter_text["c" .. i] end
        return table.concat(out)
    end,
    getXPointer = function() return "here" end,
    getPageCount = function() return 40 end,
    getPageXPointer = function() return "end" end,
    gotoPage = function() end, gotoXPointer = function() end,
    getTextFromPositions = function() return { pos1 = "end" } end,
    compareXPointers = function() return 1 end,
}
local HASH = "testbook"
Store.createBook(HASH, "Chiếc chìa khóa", true, false)
Store.replaceChapters(HASH, {
    { idx = 1, title = "Một", start_xp = "c1", end_xp = "c2" },
    { idx = 2, title = "Hai", start_xp = "c2", end_xp = "c3" },
    { idx = 3, title = "Ba", start_xp = "c3", end_xp = "c4" },
    { idx = 4, title = "Bốn", start_xp = "c4", end_xp = "" },
})
eq(#Store.getChapters(HASH), 4, "chapters stored")

local reader_pos = { idx = 1, frac = 0.5, pos = 1.5 }
local ingested = {}
local alerts = {}
local plugin = {
    book = Store.getBook(HASH),
    ui = { document = doc },
    getPosition = function() return reader_pos end,
    isActive = function() return true end,
    onChapterIngested = function(_, idx) ingested[#ingested + 1] = idx end,
    alert = function(_, key) alerts[#alerts + 1] = key end,
}
eq(plugin.book.enabled, true, "book enabled flag")
eq(plugin.book.spoil, false, "book spoil flag")

-- Mock the network: a queue of canned responses; record every request body.
local responses, requests = {}, {}
Provider.perform = function(req)
    requests[#requests + 1] = json.decode(req.body)
    local r = table.remove(responses, 1)
    assert(r, "unexpected request")
    return json.encode(r)
end
local function chat(tbl_or_text)
    local content = type(tbl_or_text) == "table" and json.encode(tbl_or_text) or tbl_or_text
    return { code = 200, body = json.encode{
        choices = { { message = { content = content } } },
        usage = { prompt_tokens = 1000, completion_tokens = 100 } } }
end

settings_data = { base_url = "http://ollama.test/v1", model = "m1", api_key = "", preset = "ollama",
                  rpm = 6, use_subprocess = false, json_mode = true, language = "tiếng Việt" }

local ingest = Ingest:new(plugin)

-- 6a. Spoilers off, reader in chapter 1: chapters 1 and 2 only.
responses = {
    chat{ summary = "Lan tìm thấy chìa khóa.",
          entities = { { name = "Lan", kind = "character", note = "Tìm thấy chìa khóa." } },
          setups = { { text = "Chiếc chìa khóa mở cái gì?", quote = "một chiếc chìa khóa lạ dưới gốc đa" } },
          payoffs = { { thread_id = 99, text = "bịa", quote = "x" } } },
    chat{ summary = "Bà lảng tránh.", entities = { { name = "Bà", kind = "character", note = "Lảng tránh câu hỏi." } },
          setups = {}, payoffs = {} },
}
ingest:kick(0)
runUntil(clock + 3600)
eq(#requests, 2, "spoil off: only chapters up to position + 1 are sent")
local chs = Store.getChapters(HASH)
eq(chs[1].status, "done", "ch1 done")
eq(chs[2].status, "done", "ch2 done")
eq(chs[3].status, "pending", "ch3 untouched")
eq(chs[1].summary, "Lan tìm thấy chìa khóa.", "ch1 summary")
local threads = Store.getThreads(HASH)
eq(#threads, 1, "one thread created; hallucinated payoff id ignored")
eq(threads[1].status, "open", "thread open")
check(threads[1].setup_pos > 1 and threads[1].setup_pos < 1.2, "setup located near chapter start")
check(requests[2].messages[2].content:find("thread_id " .. threads[1].id, 1, true) ~= nil,
      "open thread is passed to the next chapter's prompt")
check(requests[2].messages[2].content:find("Lan tìm thấy chìa khóa.", 1, true) ~= nil,
      "previous summary passed as context")
check(requests[1].response_format ~= nil, "json mode requested")
eq(ingest.state, "idle", "queue idle after target reached")
check(requests[2] and true, "pacing respected") -- timing asserted below

-- 6b. Resume brief with spoilers off must not contain anything past the reader.
reader_pos = { idx = 2, frac = 0.3, pos = 2.3 }
-- Pretend chapter 3 was ingested ahead (as happens with the +1 lookahead).
Store.saveChapterResult(HASH, 3, "done", "BÍ MẬT: chìa khóa mở cái rương.")
Store.addEntityNote(HASH, "Cái rương", "other", 3, "BÍ MẬT nằm trên gác xép")
Store.addEntityNote(HASH, "Lan", "character", 3, "BÍ MẬT Lan mở rương")
Store.resolveThread(HASH, threads[1].id, 3.4, "BÍ MẬT mở cái rương")
local messages, meta = Resume.build(plugin, "long", 4 * 86400)
local prompt = messages[2].content
check(prompt:find("BÍ MẬT", 1, true) == nil, "spoil off: brief prompt has no future content")
check(prompt:find("Lan tìm thấy chìa khóa.", 1, true) ~= nil, "brief has previous chapter summary")
check(prompt:find("Chiếc chìa khóa mở cái gì?", 1, true) ~= nil, "brief lists the still-open setup")
check(prompt:find("Tìm thấy chìa khóa.", 1, true) ~= nil, "brief uses the latest allowed entity note")
check(prompt:find("4 ngày", 1, true) ~= nil, "brief mentions the gap")
eq(meta.missing, 0, "no missing chapters")
local short = Resume.build(plugin, "short", 9 * 3600)[2].content
check(short:find("Lan tìm thấy chìa khóa.", 1, true) == nil, "short brief skips previous chapters")
-- Spoilers on: the current chapter's full summary may be used.
plugin.book.spoil = true
local spoil_prompt = Resume.build(plugin, "long", 100)[2].content
check(spoil_prompt:find("SẮP TỚI", 1, true) ~= nil, "spoil on: ahead line requested")
plugin.book.spoil = false
Store.saveChapterResult(HASH, 3, "pending", "")

-- 6c. Error handling: rate limit backs off, then bad JSON twice falls back to prose.
requests = {}
reader_pos = { idx = 3, frac = 0.1, pos = 3.1 }
responses = {
    { code = 429, body = '{"error":{"message":"slow down"}}' },
    chat("Xin lỗi, đây là văn xuôi."),
    chat("Vẫn là văn xuôi, không phải JSON."),
}
local t0 = clock
ingest:kick(0)
runUntil(clock + 5)
eq(#requests, 1, "one request before backoff")
eq(ingest.state, "quota", "rate limited state")
runUntil(t0 + 29)
eq(#requests, 1, "still backing off before 30s")
runUntil(t0 + 3600)
eq(#requests, 3, "retried after backoff, then one strict retry")
check(requests[3].messages[2].content:find("QUAN TRỌNG", 1, true) ~= nil, "strict retry prompt")
chs = Store.getChapters(HASH)
eq(chs[3].status, "done", "ch3 done with prose fallback")
eq(chs[3].summary, "Vẫn là văn xuôi, không phải JSON.", "prose kept as summary")
eq(chs[4].status, "done", "tiny chapter closed without a request")

-- 6d. A server that rejects response_format: retried once without it.
Store.saveChapterResult(HASH, 3, "pending", "")
requests = {}
settings_data.json_mode = true
responses = {
    { code = 400, body = '{"error":{"message":"response_format unsupported"}}' },
    chat{ summary = "Rương mở ra.", entities = {}, setups = {},
          payoffs = { { thread_id = threads[1].id, text = "Chìa khóa mở cái rương.", quote = "mở được cái rương trên gác xép" } } },
}
-- Reopen the thread closed by hand in 6b.
do
    local conn = SQ3.open("x")
    conn:exec("UPDATE threads SET status='open', payoff_pos=-1, payoff_text=''")
    conn:close()
end
ingest:kick(0)
runUntil(clock + 3600)
eq(#requests, 2, "retry without json mode")
eq(requests[2].response_format, nil, "response_format dropped")
eq(settings_data.json_mode, false, "json mode switched off")
threads = Store.getThreads(HASH)
eq(threads[1].status, "resolved", "payoff resolves the open thread")
check(threads[1].payoff_pos > 3 and threads[1].payoff_pos < 4, "payoff located in chapter 3")
eq(threads[1].payoff_text, "Chìa khóa mở cái rương.", "payoff text stored")

-- 6e. Auth error stops the queue and alerts once.
Store.saveChapterResult(HASH, 3, "pending", "")
requests = {}
responses = { { code = 401, body = '{"error":{"message":"invalid key"}}' } }
ingest:kick(0)
runUntil(clock + 7200)
eq(#requests, 1, "auth error: no retries")
eq(ingest.state, "auth_error", "auth error state")
eq(alerts[1], "auth", "user alerted")
check(ingest:statusText():find("API key", 1, true) ~= nil, "status text mentions the key")

-- 6f. Offline: nothing is sent, queue reports offline; back online it resumes.
online = false
ingest:resume()
runUntil(clock + 600)
eq(#requests, 1, "offline: no request")
eq(ingest.state, "offline", "offline state")
online = true
responses = { chat{ summary = "Xong.", entities = {}, setups = {}, payoffs = {} } }
ingest:kick(0)
runUntil(clock + 600)
eq(Store.getChapters(HASH)[3].status, "done", "resumes when back online")

-- 6g. Spoilers on: the whole book is queued; long chapters are sent in parts.
Store.replaceChapters(HASH, {
    { idx = 1, title = "Một", start_xp = "c1", end_xp = "c2" },
    { idx = 2, title = "Hai", start_xp = "c2", end_xp = "c3" },
    { idx = 3, title = "Ba", start_xp = "c3", end_xp = "c4" },
})
plugin.book.spoil = true
reader_pos = { idx = 1, frac = 0, pos = 1 }
settings_data.max_chapter_bytes = 1200
requests = {}
responses = {}
for i = 1, 12 do
    responses[i] = chat{ summary = "S" .. i, entities = {}, setups = {}, payoffs = {} }
end
local start = clock
ingest:close()
ingest = Ingest:new(plugin)
ingest:kick(0)
runUntil(clock + 3600)
chs = Store.getChapters(HASH)
check(chs[1].status == "done" and chs[2].status == "done" and chs[3].status == "done", "spoil on: all chapters ingested")
check(#requests > 3, "long chapters split into several requests (" .. #requests .. ")")
check(chs[1].summary:find("S1\n\nS2", 1, true) ~= nil, "part summaries are joined")
check(requests[1].messages[2].content:find("đoạn 1/", 1, true) ~= nil, "part marker in prompt")
-- 6 requests per minute => at least 10 s apart.
check(clock - start >= (#requests - 1) * 10, "requests are paced by the rpm setting")

-- 6h. Usage and misc store functions.
local usage = Store.usageByMonth()
check(#usage == 1 and usage[1].requests > 5 and usage[1].tokens_in >= 5000, "usage aggregated")
local ents = Store.getEntities(HASH, 2)
for _, e in ipairs(ents) do
    for _, n in ipairs(e.notes) do check(n.ch <= 2, "entity notes filtered by chapter") end
end
Store.saveBrief(HASH, 2.3, "bản nhắc lại")
eq(Store.getLastBrief(HASH).text, "bản nhắc lại", "brief saved")
Store.saveProgress(HASH, 2.3, clock)
eq(Store.getBook(HASH).last_pos, 2.3, "progress saved")
local counts = Store.chapterCounts(HASH)
eq(counts.done, 3, "chapter counts")
Store.deleteBookData(HASH)
eq(Store.getBook(HASH), nil, "book data deleted")
eq(#Store.getThreads(HASH), 0, "threads deleted")

-- 7. Extractor.buildChapters with a fake TOC --------------------------------------------
do
    local toc = {
        { title = "Bìa", xpointer = "p1", page = 1 },
        { title = "Lời nói đầu", xpointer = "p2", page = 2 },
        { title = "Chương 1", xpointer = "p5", page = 5 },
        { title = "1.1", xpointer = "p6", page = 6 },
        { title = "Chương 2", xpointer = "p20", page = 20 },
        { title = "Chương 2 (trùng)", xpointer = "p20", page = 20 },
        { title = "Chương 3", xpointer = "p39", page = 39 },
    }
    local ui = {
        rolling = {},
        toc = { fillToc = function() end, toc = toc },
        document = { getPageCount = function() return 40 end, getTextFromXPointers = function() end },
    }
    check(Extractor.isSupported(ui), "rolling document supported")
    check(not Extractor.isSupported({ document = {} }), "paged document unsupported")
    local built = Extractor.buildChapters(ui)
    eq(#built, 4, "short TOC entries merged, duplicate dropped")
    eq(built[1].title, "Bìa", "merged group keeps first title")
    eq(built[1].start_xp, "p1", "group start")
    eq(built[1].end_xp, "p5", "group ends where the next starts")
    eq(built[2].title, "Chương 1", "chapter 1")
    eq(built[2].end_xp, "p20", "chapter 1 swallows its short subsection")
    eq(built[4].end_xp, "", "last chapter runs to the end")
    -- No TOC: fixed page runs.
    local ui2 = {
        rolling = {},
        toc = { fillToc = function() end, toc = {} },
        document = { getPageCount = function() return 45 end,
                     getPageXPointer = function(_, p) return "pg" .. p end },
    }
    local fb = Extractor.buildChapters(ui2)
    eq(#fb, 3, "fallback chunks")
    eq(fb[2].start_xp, "pg21", "fallback boundary")
end

-- 8. main.lua smoke test with stubbed widgets -------------------------------------------
do
    local shown = {}
    UIManager.show = function(_, w) shown[#shown + 1] = w end
    UIManager.close = function() end
    local function widget(kind)
        return { new = function(_, o) o = o or {} o.kind = kind
            o.onShowKeyboard = function() end
            return o end }
    end
    for _, name in ipairs{ "buttondialog", "confirmbox", "infomessage", "inputdialog",
                           "multiinputdialog", "notification", "textviewer" } do
        package.loaded["ui/widget/" .. name] = widget(name)
    end
    package.loaded["ui/event"] = { new = function(_, name, arg) return { name = name, arg = arg } end }
    package.loaded["ui/widget/container/widgetcontainer"] = {
        extend = function(_, o)
            o.__index = o
            o.new = function(cls, inst) inst = setmetatable(inst or {}, cls) inst:init() return inst end
            return o
        end,
    }
    package.loaded["util"] = {
        partialMD5 = function() return "md5-from-file" end,
        splitFilePathName = function(p) return "/books/", "truyen.epub" end,
    }
    local ReadAlong = dofile(PLUGIN .. "/main.lua")

    local pages = { s1 = 1, s2 = 11, s3 = 31 }
    local current_page = 16
    local events = {}
    local menu_host = {}
    local ui = {
        rolling = {},
        menu = { registerToMainMenu = function(_, p) menu_host.plugin = p end },
        doc_settings = { readSetting = function() return "smokebook" end },
        doc_props = { display_title = "Truyện thử" },
        link = { addCurrentLocationToStack = function() end },
        toc = { fillToc = function() end, toc = {
            { title = "Một", xpointer = "s1", page = 1 },
            { title = "Hai", xpointer = "s2", page = 11 },
            { title = "Ba", xpointer = "s3", page = 31 },
        } },
        document = {
            file = "/books/truyen.epub",
            getPageCount = function() return 40 end,
            getPageFromXPointer = function(_, xp) return pages[xp] end,
            getTextFromXPointers = function() return string.rep("Nội dung đã đọc của chương hai. ", 40) end,
            getXPointer = function() return "here" end,
            getPageXPointer = function() return "end" end,
            gotoPage = function() end, gotoXPointer = function() end,
            getTextFromPositions = function() return { pos1 = "end" } end,
            compareXPointers = function() return 1 end,
        },
        getCurrentPage = function() return current_page end,
        handleEvent = function(_, ev) events[#events + 1] = ev end,
    }
    settings_data = { base_url = "http://ollama.test/v1", model = "m1", api_key = "", preset = "ollama",
                      rpm = 60, use_subprocess = false, ask_new_book = true, auto_brief = true,
                      notify_threads = true, short_gap_h = 8, long_gap_h = 72, language = "tiếng Việt" }
    local plugin = ReadAlong:new{ ui = ui }
    check(plugin.db_ok, "main: database opened")
    check(menu_host.plugin == plugin, "main: menu registered")

    -- New book + configured provider => the user is asked.
    plugin:setupBook()
    eq(shown[#shown].kind, "buttondialog", "main: asks on a new book")
    eq(#shown[#shown].buttons, 3, "main: three choices")
    responses = {}
    for i = 1, 6 do responses[i] = chat{ summary = "Tóm tắt " .. i, entities = {},
        setups = { { text = "Điều bỏ ngỏ " .. i, quote = "không có trong sách" } }, payoffs = {} } end
    shown[#shown].buttons[1][1].callback() -- "on, no spoilers"
    check(plugin.active, "main: activated")
    eq(#plugin.chapters, 3, "main: chapters built from TOC")

    local pos = plugin:getPosition()
    eq(pos.idx, 2, "main: chapter index from page")
    eq(pos.frac, 0.25, "main: fraction inside chapter")
    eq(pos.page_span, 1 / 20, "main: page span")
    eq(plugin:posToPage(2.25), 16, "main: pos -> page round trip")
    eq(plugin:posToPage(3.999), 40, "main: last page")
    current_page = 1
    eq(plugin:getPosition().pos, 1, "main: first page")
    current_page = 16

    requests = {}
    runUntil(clock + 600)
    eq(#requests, 3, "main: ingest ran for chapters 1..3 (position + 1)")
    eq(#plugin.threads, 3, "main: threads reloaded after ingest")

    -- Every menu entry can be built and its dynamic parts evaluated.
    local items = {}
    plugin:addToMainMenu(items)
    local function walk(list)
        local n = 0
        for _, item in ipairs(list) do
            n = n + 1
            if item.text_func then check(type(item.text_func()) == "string", "main: text_func") end
            if item.checked_func then item.checked_func() end
            if item.enabled_func then item.enabled_func() end
            local sub = item.sub_item_table or (item.sub_item_table_func and item.sub_item_table_func())
            if sub then n = n + walk(sub) end
        end
        return n
    end
    check(walk(items.readalong.sub_item_table_func()) > 20, "main: menu tree builds")

    -- Auto brief after a long break.
    plugin:onSuspend()
    eq(Store.getBook("smokebook").last_pos, 2.25, "main: progress saved on suspend")
    clock = clock + 100 * 3600
    requests = {}
    responses = { chat("TRƯỚC ĐÓ\nBản nhắc lại.") }
    plugin:maybeBrief(plugin.book.last_closed_at)
    runUntil(clock + 5)
    eq(#requests, 1, "main: brief requested after long gap")
    check(requests[1].messages[2].content:find("CẦN NHỚ", 1, true) ~= nil, "main: long brief mode")
    eq(requests[1].response_format, nil, "main: brief is plain text")
    eq(shown[#shown].kind, "textviewer", "main: brief shown")
    check(shown[#shown].text:find("Bản nhắc lại.", 1, true) ~= nil, "main: brief text")
    eq(Store.getLastBrief("smokebook").pos, 2.25, "main: brief saved")
    -- Short gap: nothing happens.
    requests = {}
    plugin:maybeBrief(clock - 3600)
    runUntil(clock + 5)
    eq(#requests, 0, "main: no brief after a short break")

    -- Thread hint on the page where a payoff sits, and navigation.
    Store.resolveThread("smokebook", plugin.threads[1].id, 2.26, "Lời giải.")
    plugin:onChapterIngested()
    local before = #shown
    plugin:afterPageTurn()
    eq(shown[before + 1] and shown[before + 1].kind, "notification", "main: toast on payoff page")
    plugin:afterPageTurn()
    eq(#shown, before + 1, "main: toast only once")
    plugin:showPageHits()
    eq(shown[#shown].kind, "textviewer", "main: thread viewer")
    check(shown[#shown].text:find("Lời giải.", 1, true) ~= nil, "main: payoff visible once reached")
    shown[#shown].buttons_table[1][1].callback()
    eq(events[#events].name, "GotoPage", "main: jump to setup")
    eq(events[#events].arg, 1, "main: setup page")
    -- A payoff further ahead must stay hidden with spoilers off.
    Store.resolveThread("smokebook", plugin.threads[2].id, 3.5, "BÍ MẬT phía sau.")
    plugin:onChapterIngested()
    plugin:showOpenThreads()
    check(shown[#shown].text:find("Điều bỏ ngỏ 2", 1, true) ~= nil, "main: future-answered setup still listed as open")
    check(shown[#shown].text:find("BÍ MẬT", 1, true) == nil, "main: future payoff not shown")
    plugin:showThread(plugin.threads[2], plugin:getPosition())
    check(shown[#shown].text:find("BÍ MẬT", 1, true) == nil, "main: thread view hides unread payoff")
    eq(#shown[#shown].buttons_table[1], 1, "main: no jump-to-payoff button")

    -- Toggling spoilers and closing.
    plugin:setBookFlags(true, true)
    check(plugin.book.spoil, "main: spoil flag toggled")
    plugin:showThread(plugin.threads[2], plugin:getPosition())
    check(shown[#shown].text:find("BÍ MẬT", 1, true) ~= nil, "main: spoil on shows the payoff")
    plugin:onPageUpdate()
    plugin:onCloseDocument()
    check(not plugin.active and plugin.ingest == nil, "main: cleaned up on close")
    runUntil(clock + 600) -- nothing left that could fire on a closed book
    Store.deleteBookData("smokebook")
end

print(string.format("%d passed, %d failed", passed, failures))
return failures == 0
