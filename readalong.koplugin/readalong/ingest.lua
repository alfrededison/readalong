--[[
Chapter ingest queue for the open book.

Chapters are processed strictly in reading order, one request at a time,
because each chapter's prompt carries the still-open setups of the chapters
before it. With spoilers off only chapters up to the reader's position (plus
one ahead) are ingested, so unread text never leaves the device.
]]
local Async = require("readalong/async")
local Extractor = require("readalong/extractor")
local JsonUtil = require("readalong/jsonutil")
local NetworkMgr = require("ui/network/manager")
local Prompts = require("readalong/prompts")
local Provider = require("readalong/provider")
local RaUtil = require("readalong/rautil")
local Settings = require("readalong/settings")
local Store = require("readalong/store")
local UIManager = require("ui/uimanager")
local logger = require("logger")
local _ = require("readalong/i18n").gettext

local Ingest = {}
Ingest.__index = Ingest

Ingest.MAX_ATTEMPTS = 3
Ingest.MAX_OPEN_THREADS = 40
Ingest.MAX_ENTITIES = 12
Ingest.MAX_SETUPS = 5

function Ingest:new(plugin)
    local o = setmetatable({}, self)
    o.plugin = plugin
    o.state = "idle"     -- idle | running | waiting | offline | quota | auth_error
    o.rate_hits = 0
    o.last_request = 0
    o.tick_fn = function() o:tick() end
    return o
end

function Ingest:schedule(delay)
    if self.closed then return end
    if self.timer_set then UIManager:unschedule(self.tick_fn) end
    self.timer_set = true
    UIManager:scheduleIn(math.max(0, delay or 0), self.tick_fn)
end

-- Ask the queue to make progress. Cheap to call on every page turn.
function Ingest:kick(delay)
    if self.closed or self.job or self.stopped or self.held or self.timer_set then return end
    self:schedule(delay or 0)
end

function Ingest:resume()
    self.stopped = false
    self.paused_until = nil
    self.rate_hits = 0
    self.state = "idle"
    self:schedule(0)
end

function Ingest:pause()
    self.stopped = true
    self.state = "idle"
    if self.timer_set then
        UIManager:unschedule(self.tick_fn)
        self.timer_set = false
    end
end

--[[ Hand the queue over to the external ingest while it prepares and uploads:
drop the request in flight and the chapter being worked on (its finished
parts stay saved) and send nothing until release(). Unlike pause(), resume()
does not lift a hold, so no button can start the queue on chapters that are
about to be uploaded. ]]
function Ingest:hold()
    if self.job then
        self.job.cancel()
        self.job = nil
    end
    self.work = nil
    self.held = true
    self.state = "idle"
    if self.timer_set then
        UIManager:unschedule(self.tick_fn)
        self.timer_set = false
    end
end

function Ingest:release()
    self.held = false
    self:kick(0)
end

function Ingest:close()
    self.closed = true
    if self.timer_set then
        UIManager:unschedule(self.tick_fn)
        self.timer_set = false
    end
    if self.job then
        self.job.cancel()
        self.job = nil
    end
end

function Ingest:targetIdx()
    if self.plugin.book.spoil then return math.huge end
    return self.plugin:getPosition().idx + 1
end

function Ingest:nextChapter()
    local target = self:targetIdx()
    for _, ch in ipairs(Store.getChapters(self.plugin.book.hash)) do
        if ch.idx > target then return nil end
        if ch.status == "pending" then return ch end
    end
    return nil
end

function Ingest:interval()
    local rpm = tonumber(Settings:get("rpm")) or 6
    if rpm < 1 then rpm = 1 end
    return 60 / rpm
end

function Ingest:tick()
    self.timer_set = false
    if self.closed or self.job or self.stopped or self.held then return end
    if not self.plugin:isActive() then return end
    local now = os.time()
    if self.paused_until then
        if now < self.paused_until then
            self:schedule(self.paused_until - now)
            return
        end
        self.paused_until = nil
    end
    local wait = self.last_request + self:interval() - now
    if wait > 0 then
        self.state = "waiting"
        self:schedule(wait)
        return
    end
    if not self.work then
        local ch = self:nextChapter()
        if not ch then
            self.state = "idle"
            return
        end
        if not NetworkMgr:isConnected() then
            -- No timer here: the next page turn kicks the queue again.
            self.state = "offline"
            return
        end
        if not self:prepare(ch) then
            self:schedule(0)
            return
        end
    elseif not NetworkMgr:isConnected() then
        self.state = "offline"
        return
    end
    self:runPart()
end

-- Extract the chapter and set up the work item. Returns false when the
-- chapter needed no request (too short) and was closed right away.
function Ingest:prepare(ch)
    local text, offsets = Extractor.chapterText(self.plugin.ui.document, ch)
    if #RaUtil.trim(text) < Extractor.MIN_CHAPTER_BYTES then
        Store.saveChapterResult(self.plugin.book.hash, ch.idx, "done", "")
        self.plugin:onChapterIngested(ch.idx)
        return false
    end
    local max_bytes = tonumber(Settings:get("max_chapter_bytes")) or 60000
    local parts = Extractor.splitText(text, max_bytes)
    self.work = {
        ch = ch,
        text = text,
        offsets = offsets,
        parts = parts,
        max_bytes = max_bytes,
        part_i = 1,
        summaries = {},
        strict = nil,   -- nil | "json" | "script": why the next request is a retry
    }
    local saved = Ingest.savedPartial(self.plugin.book.hash, ch.idx, text, parts, max_bytes)
    if saved then
        self.work.part_i = saved.done + 1
        self.work.summaries = saved.summaries
    end
    return true
end

-- The parts a previous session already paid for, as long as the chapter is
-- still split the same way; nil otherwise.
function Ingest.savedPartial(hash, idx, text, parts, max_bytes)
    local saved = Store.getPartial(hash, idx)
    if saved and saved.parts == #parts and saved.bytes == #text and saved.max_bytes == max_bytes
        and type(saved.summaries) == "table" and tonumber(saved.done)
        and saved.done >= 1 and saved.done < #parts and #saved.summaries == saved.done then
        return saved
    end
    return nil
end

function Ingest:openThreads()
    local open = {}
    for _, t in ipairs(Store.getThreads(self.plugin.book.hash)) do
        if t.status == "open" then open[#open + 1] = t end
    end
    -- Keep the most recent ones when there are too many.
    while #open > Ingest.MAX_OPEN_THREADS do table.remove(open, 1) end
    return open
end

function Ingest:previousSummaries(idx)
    local prev = {}
    for _, ch in ipairs(Store.getChapters(self.plugin.book.hash)) do
        if ch.idx < idx and ch.status == "done" and ch.summary ~= "" then
            prev[#prev + 1] = { title = ch.title, summary = ch.summary }
        end
    end
    while #prev > 3 do table.remove(prev, 1) end
    return prev
end

function Ingest:runPart()
    local w = self.work
    w.open_threads = self:openThreads()
    local messages = Prompts.chapter{
        title = w.ch.title,
        text = w.parts[w.part_i],
        part_i = w.part_i,
        part_n = #w.parts,
        open_threads = w.open_threads,
        previous = self:previousSummaries(w.ch.idx),
        language = Settings:get("language"),
        strict = w.strict,
        stray = w.stray,
    }
    -- Everything the model was shown: names it may legitimately quote. Not
    -- taken from a retry prompt, which itself lists the stray runs.
    if not w.strict then w.source = messages[2].content end
    local req = Provider.buildRequest(Settings, messages, { json = true })
    w.used_json_mode = req.used_json_mode
    self.last_request = os.time()
    self.state = "running"
    self.job = Async.run(function()
        return Provider.perform(req)
    end, function(raw)
        self.job = nil
        if self.closed then return end
        self:onResult(Provider.parse(raw))
    end, Settings:get("use_subprocess"))
end

function Ingest:onResult(res)
    local w = self.work
    if not w then return end
    if not res.ok then
        self:onError(res)
        return
    end
    self.rate_hits = 0
    Store.addUsage(Settings:get("model"), res.usage.input, res.usage.output)
    local data = JsonUtil.extract(res.text)
    local bad_json = not data or type(data.summary) ~= "string"
    local stray = not bad_json and Ingest.findStray(data, w.source) or {}
    if (bad_json or #stray > 0) and not w.strict then
        -- One more try with a firmer instruction.
        w.strict = bad_json and "json" or "script"
        w.stray = stray
        -- Keep a usable first answer in case the retry comes back worse.
        w.first_data = not bad_json and data or nil
        self.state = "waiting"
        self:schedule(self:interval())
        return
    end
    if bad_json and w.first_data then
        -- The "script" retry broke the JSON: the first answer, cleaned, is better.
        data = w.first_data
    elseif bad_json then
        -- Still not JSON: keep the prose as the summary, skip the rest.
        data = { summary = RaUtil.truncate(RaUtil.trim(res.text), 3000) }
    end
    Ingest.stripStray(data, w.source)
    w.strict, w.stray, w.first_data = nil, nil, nil
    self:applyPart(data)
    w.part_i = w.part_i + 1
    if w.part_i <= #w.parts then
        Store.savePartial(self.plugin.book.hash, w.ch.idx, {
            done = w.part_i - 1, parts = #w.parts, bytes = #w.text,
            max_bytes = w.max_bytes, summaries = w.summaries,
        })
        self.state = "waiting"
        self:schedule(self:interval())
        return
    end
    Store.saveChapterResult(self.plugin.book.hash, w.ch.idx, "done",
        table.concat(w.summaries, "\n\n"))
    self.work = nil
    self.state = "idle"
    self.plugin:onChapterIngested(w.ch.idx)
    self:schedule(0)
end

-- The model-written text fields of a chapter result (quotes are excluded:
-- they are copied from the book and only used to locate it).
local function eachText(data, fn)
    if type(data.summary) == "string" then data.summary = fn(data.summary) end
    for _, key in ipairs{ "entities", "setups", "payoffs" } do
        if type(data[key]) == "table" then
            for _, item in ipairs(data[key]) do
                if type(item) == "table" then
                    for _, f in ipairs{ "name", "note", "text" } do
                        if type(item[f]) == "string" then item[f] = fn(item[f]) end
                    end
                end
            end
        end
    end
end

-- Main script over all text fields: one field alone can be mostly names.
local function resultScript(data)
    local all = {}
    eachText(data, function(s) all[#all + 1] = s return s end)
    return RaUtil.mainScript(table.concat(all, " "))
end

-- Distinct stray-script runs in a result, at most 5.
function Ingest.findStray(data, source)
    local seen, out = {}, {}
    local main = resultScript(data)
    eachText(data, function(s)
        for _, r in ipairs(RaUtil.strayRuns(s, source, main)) do
            if not seen[r.text] and #out < 5 then
                seen[r.text] = true
                out[#out + 1] = r.text
            end
        end
        return s
    end)
    return out
end

function Ingest.stripStray(data, source)
    local main = resultScript(data)
    eachText(data, function(s) return RaUtil.stripStray(s, source, main) end)
end

function Ingest:applyPart(data)
    local w = self.work
    w.summaries[#w.summaries + 1] = RaUtil.trim(data.summary)
    local known = {}
    for _, t in ipairs(w.open_threads or {}) do known[t.id] = true end
    Ingest.storePart(self.plugin.book.hash, w.ch.idx, w.text, w.offsets, data, function(p)
        local id = tonumber(p.thread_id)
        if id and known[id] then
            known[id] = nil
            return id
        end
    end)
end

--[[ Store one part's entities, payoffs and setups. Shared with the external
ingest (remote.lua). resolve(payoff) returns the local id of the thread the
payoff closes, or nil to ignore it; on_setup(setup, id) is told the local id
of every setup stored. ]]
function Ingest.storePart(hash, idx, text, offsets, data, resolve, on_setup)
    if type(data.entities) == "table" then
        for i, e in ipairs(data.entities) do
            if i > Ingest.MAX_ENTITIES then break end
            -- The language rule asks for quotes around the book's own terms,
            -- so the same name comes back with and without them.
            local name = type(e) == "table" and type(e.name) == "string" and RaUtil.stripQuotes(e.name) or ""
            if name ~= "" and type(e.note) == "string" then
                Store.addEntityNote(hash, RaUtil.truncate(name, 80, ""),
                    type(e.kind) == "string" and e.kind or "", idx,
                    RaUtil.truncate(RaUtil.trim(e.note), 300))
            end
        end
    end

    -- Payoffs first, so a setup created by this same part cannot be closed
    -- by a hallucinated id.
    if type(data.payoffs) == "table" then
        for _, p in ipairs(data.payoffs) do
            if type(p) == "table" and type(p.text) == "string" and RaUtil.trim(p.text) ~= "" then
                local id = resolve(p)
                if id then
                    -- Quote not found: anchor to the chapter start rather than drop it.
                    local frac = Extractor.locate(text, p.quote, offsets) or 0
                    Store.resolveThread(hash, id, idx + frac, RaUtil.truncate(RaUtil.trim(p.text), 600))
                end
            end
        end
    end

    if type(data.setups) == "table" then
        for i, s in ipairs(data.setups) do
            if i > Ingest.MAX_SETUPS then break end
            if type(s) == "table" and type(s.text) == "string" and RaUtil.trim(s.text) ~= "" then
                local frac = Extractor.locate(text, s.quote, offsets) or 0
                local id = Store.addThread(hash, idx + frac, RaUtil.truncate(RaUtil.trim(s.text), 400))
                if on_setup then on_setup(s, id) end
            end
        end
    end
end

function Ingest:onError(res)
    local w = self.work
    local hash = self.plugin.book.hash
    logger.warn("ReadAlong ingest error:", res.kind, res.code, res.message)
    if res.kind == "auth" then
        self.stopped = true
        self.state = "auth_error"
        self.plugin:alert("auth", _("API key bị từ chối hoặc hết hạn mức. Kiểm tra lại trong Cài đặt nhà cung cấp.") .. "\n\n"
            .. (res.message or ""))
        return
    end
    if res.kind == "network" then
        self.state = "offline"
        self.paused_until = os.time() + 300
        self:schedule(300)
        return
    end
    if res.kind == "rate" or res.kind == "transient" then
        self.rate_hits = self.rate_hits + 1
        local delay = res.retry_after or math.min(900, 30 * 2 ^ (self.rate_hits - 1))
        if self.rate_hits >= 6 then
            -- Most likely a daily quota: stop hammering, try again in an hour.
            delay = 3600
        end
        -- 5xx (e.g. Gemini's 503 "high demand") is overload, not a quota.
        self.state = res.kind == "rate" and "quota" or "busy"
        self.last_error_code = res.code
        self.paused_until = os.time() + delay
        self:schedule(delay)
        return
    end
    -- bad_request / bad_response
    if res.kind == "bad_request" and w.used_json_mode and not self.tried_without_json then
        -- Some servers reject response_format: turn it off and retry once.
        self.tried_without_json = true
        Settings:set("json_mode", false)
        self.state = "waiting"
        self:schedule(self:interval())
        return
    end
    local attempts = Store.bumpAttempts(hash, w.ch.idx)
    if attempts >= Ingest.MAX_ATTEMPTS then
        Store.saveChapterResult(hash, w.ch.idx, "failed", "")
        self.work = nil
        self.plugin:onChapterIngested(w.ch.idx)
    end
    self.state = "waiting"
    self:schedule(math.max(self:interval(), 30))
end

function Ingest:statusText()
    local c = Store.chapterCounts(self.plugin.book.hash)
    local line = string.format(_("Đã nạp %d/%d chương"), c.done, c.total)
    if c.failed > 0 then line = line .. string.format(_(", %d lỗi"), c.failed) end
    if c.remote > 0 then line = line .. string.format(_(", %d đang nạp ngoài"), c.remote) end
    local w = self.work
    if w and #w.parts > 1 then
        line = line .. string.format(_(", chương “%s”: xong %d/%d phần"),
            RaUtil.truncate(Extractor.displayTitle(w.ch.title or ""), 40), w.part_i - 1, #w.parts)
    end
    local extra = {
        running = _("đang nạp…"),
        waiting = _("đang chờ lượt gửi kế tiếp"),
        offline = _("chưa có mạng"),
        quota = _("bị giới hạn tốc độ, sẽ thử lại sau"),
        busy = _("máy chủ nhà cung cấp đang quá tải, sẽ thử lại sau"),
        auth_error = _("API key bị từ chối"),
    }
    if self.stopped and self.state ~= "auth_error" then
        line = line .. _(" (đang tạm dừng)")
    elseif extra[self.state] then
        line = line .. " (" .. extra[self.state] .. ")"
        if (self.state == "quota" or self.state == "busy") and self.last_error_code then
            line = line .. string.format(" [HTTP %d]", self.last_error_code)
        end
        if self.state == "busy" and self.rate_hits >= 3 then
            line = line .. _(". Có thể đổi sang model khác trong Cài đặt nhà cung cấp")
        end
    end
    if self.paused_until and self.paused_until > os.time() then
        line = line .. _(", thử lại sau ") .. RaUtil.formatDuration(self.paused_until - os.time(), _)
    end
    return line
end

return Ingest
