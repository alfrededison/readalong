--[[
External ingest ("Nạp ngoài").

The chapters still waiting are extracted and split here exactly as the local
queue would, then uploaded to an ingest server (server/readalong_server.py)
that runs the chapter chain with Claude Code, Codex or an API. The results
are pulled back whenever the reader is online and stored through the same
code as local ingest, so quotes are located in KOReader's own text.

While a job runs its chapters have status "remote", which the local queue
skips. A failed chapter comes back as "failed" (with its finished parts
saved), so "Nạp lại các chương bị lỗi" retries it through the API.
]]
local Async = require("readalong/async")
local Extractor = require("readalong/extractor")
local Ingest = require("readalong/ingest")
local JsonUtil = require("readalong/jsonutil")
local NetworkMgr = require("ui/network/manager")
local Provider = require("readalong/provider")
local RaUtil = require("readalong/rautil")
local Settings = require("readalong/settings")
local Store = require("readalong/store")
local UIManager = require("ui/uimanager")
local logger = require("logger")
local _ = require("readalong/i18n").gettext

local unpack = table.unpack or unpack

local Remote = {}
Remote.__index = Remote

Remote.POLL_RUNNING = 60    -- seconds between polls while the server works
Remote.POLL_SLOW = 300      -- while it waits on a quota or is stuck on an error
Remote.POLL_OFFLINE = 120

function Remote:new(plugin)
    local o = setmetatable({}, self)
    o.plugin = plugin
    o.state = "idle"    -- idle | preparing | uploading | polling | applying | offline | error
    o.queue = {}
    o.poll_fn = function() o:poll() end
    return o
end

-- "http://host:8787/v1/" and "http://host:8787" are the same server.
function Remote.baseUrl(url)
    return (RaUtil.trim(url or ""):gsub("/+$", ""):gsub("/v1$", ""))
end

function Remote.request(method, url, path, body, token)
    local headers = { ["Accept"] = "application/json" }
    token = token or Settings:get("remote_token")
    if token and token ~= "" then headers["Authorization"] = "Bearer " .. token end
    local encoded
    if body then
        encoded = JsonUtil.encode(body)
        headers["Content-Type"] = "application/json"
        headers["Content-Length"] = tostring(#encoded)
    end
    return { url = Remote.baseUrl(url) .. path, method = method, headers = headers, body = encoded }
end

--[[ Returns { ok, data } or { ok = false, kind, code, message }, kind one of
network | auth | gone (404: the server has no such job) | server. ]]
function Remote.parse(raw)
    local res = JsonUtil.decode(raw)
    if not res then
        return { ok = false, kind = "network", message = _("Không nhận được phản hồi.") }
    end
    if res.network_error then
        return { ok = false, kind = "network", message = res.network_error }
    end
    local code = tonumber(res.code) or 0
    if code == 200 then
        local data = JsonUtil.decode(res.body)
        if type(data) ~= "table" then
            return { ok = false, kind = "server", code = code,
                     message = _("Phản hồi không phải JSON: địa chỉ này có đúng là máy chủ nạp ngoài không?") }
        end
        return { ok = true, data = data }
    end
    local kind = "server"
    if code == 401 or code == 403 then
        kind = "auth"
    elseif code == 404 then
        kind = "gone"
    end
    return { ok = false, kind = kind, code = code, message = Provider.errorMessage(res.body) }
end

function Remote.describe(res)
    local kinds = {
        network = _("Không kết nối được máy chủ nạp ngoài."),
        auth = _("Máy chủ từ chối mã truy cập (token)."),
        gone = _("Máy chủ không có việc nạp này."),
        server = _("Máy chủ nạp ngoài báo lỗi."),
    }
    local text = kinds[res.kind] or _("Lỗi không rõ.")
    if res.code and res.code ~= 200 then text = text .. " (HTTP " .. tostring(res.code) .. ")" end
    if res.message and res.message ~= "" then
        text = text .. "\n" .. RaUtil.truncate(res.message, 300)
    end
    return text
end

local function call(req, callback)
    return Async.run(function()
        return Provider.perform(req)
    end, function(raw)
        callback(Remote.parse(raw))
    end, Settings:get("use_subprocess"))
end

--[[ Ask a server who it is. callback(true, info) with info = {engine, model},
or callback(false, message). ]]
-- Servers before engine choice (API 1) ignore the model and have no model list.
Remote.MIN_API = 2
-- A msgid: shown through gettext.
Remote.TOO_OLD = "Máy chủ nạp ngoài là bản cũ, chưa cho chọn model. Hãy cập nhật server/readalong_server.py rồi chạy lại."

function Remote.check(url, token, callback)
    if Remote.baseUrl(url) == "" then
        callback(false, _("Chưa nhập địa chỉ máy chủ."))
        return
    end
    return call(Remote.request("GET", url, "/v1/health", nil, token), function(res)
        if res.ok and res.data.name == "readalong-server" then
            if (tonumber(res.data.api) or 1) < Remote.MIN_API then
                callback(false, _(Remote.TOO_OLD))
                return
            end
            callback(true, res.data)
        elseif res.ok then
            callback(false, _("Địa chỉ này trả lời nhưng không phải máy chủ nạp ngoài của plugin."))
        else
            callback(false, Remote.describe(res))
        end
    end)
end

--[[ The server's models: callback(true, ids, default) or callback(false, message). ]]
function Remote.models(callback)
    return call(Remote.request("GET", Settings:get("remote_url"), "/v1/models"), function(res)
        if not res.ok then
            callback(false, res.kind == "gone" and _(Remote.TOO_OLD) or Remote.describe(res))
            return
        end
        callback(true, Provider.modelIds(res.data), type(res.data.default) == "string" and res.data.default or "")
    end)
end

-- What the server will run: the chosen model, else its default from info.
function Remote.modelName(info)
    local model = Settings:get("remote_model") or ""
    if model ~= "" then return model end
    local default = type(info) == "table" and type(info.default) == "string" and info.default or "?"
    return default .. _(" (mặc định của máy chủ)")
end

function Remote:job()
    return Store.getRemoteJob(self.plugin.hash)
end

function Remote:busy()
    return self.state == "preparing" or self.state == "uploading"
end

-- Chapters the local queue has not done yet, in reading order.
function Remote:pendingChapters()
    local out = {}
    for _, ch in ipairs(Store.getChapters(self.plugin.hash)) do
        if ch.status == "pending" then out[#out + 1] = ch end
    end
    return out
end

-- Sending ------------------------------------------------------------------------

--[[ Extract every pending chapter, one per tick so the reader stays usable,
then upload them. The local queue is held meanwhile. done(ok, count_or_message). ]]
function Remote:send(url, done)
    if self:busy() or self:job() then
        done(false, _("Sách này đang có một việc nạp ngoài."))
        return
    end
    local plugin = self.plugin
    local hash = plugin.hash
    local ingest = plugin.ingest
    if ingest then ingest:hold() end
    local function finish(ok, info)
        self.state = "idle"
        if ingest and not ingest.closed then ingest:release() end
        done(ok, info)
    end

    local chapters = self:pendingChapters()
    local max_bytes = tonumber(Settings:get("max_chapter_bytes")) or 60000
    local items = {}
    local i = 0
    self.state = "preparing"
    self.progress = { i = 0, n = #chapters }
    local step
    step = function()
        if self.closed then return end
        i = i + 1
        local ch = chapters[i]
        if not ch then
            if #items == 0 then
                finish(true, 0)
                return
            end
            self:upload(url, items, max_bytes, finish)
            return
        end
        self.progress.i = i
        local ok, err = pcall(function()
            local text = Extractor.chapterText(plugin.ui.document, ch)
            if #RaUtil.trim(text) < Extractor.MIN_CHAPTER_BYTES then
                Store.saveChapterResult(hash, ch.idx, "done", "")
                plugin:onChapterIngested(ch.idx)
                return
            end
            local parts = Extractor.splitText(text, max_bytes)
            local item = { idx = ch.idx, title = ch.title, part_base = 0, part_n = #parts,
                           parts = parts, done_summaries = {} }
            local saved = Ingest.savedPartial(hash, ch.idx, text, parts, max_bytes)
            if saved then
                item.part_base = saved.done
                item.done_summaries = saved.summaries
                item.parts = { unpack(parts, saved.done + 1) }
            end
            items[#items + 1] = item
        end)
        if not ok then
            -- Left pending: the local queue will try it.
            logger.warn("ReadAlong: cannot extract chapter for external ingest", ch.idx, err)
        end
        UIManager:scheduleIn(0.05, step)
    end
    UIManager:scheduleIn(0, step)
end

function Remote:upload(url, items, max_bytes, finish)
    local hash = self.plugin.hash
    local open_threads, done_list = {}, {}
    for _, t in ipairs(Store.getThreads(hash)) do
        if t.status == "open" then open_threads[#open_threads + 1] = { id = t.id, text = t.setup_text } end
    end
    for _, ch in ipairs(Store.getChapters(hash)) do
        if ch.status == "done" and ch.summary ~= "" then
            done_list[#done_list + 1] = { idx = ch.idx, title = ch.title, summary = ch.summary }
        end
    end
    local body = {
        client_key = string.format("%s-%d-%d", hash, os.time(), math.random(1, 1000000)),
        book = { hash = hash, title = self.plugin:bookTitle() },
        language = Settings:get("language"),
        model = Settings:get("remote_model"),
        chapters = items,
        open_threads = open_threads,
        done = done_list,
    }
    self.state = "uploading"
    self.upload_job = call(Remote.request("POST", url, "/v1/jobs", body), function(res)
        self.upload_job = nil
        if self.closed then return end
        if not res.ok or type(res.data.job_id) ~= "string" then
            finish(false, res.ok and _("Máy chủ không trả mã việc nạp.") or Remote.describe(res))
            return
        end
        -- A chapter that stopped waiting meanwhile keeps its status; its
        -- result is skipped when it arrives.
        for _, item in ipairs(items) do
            Store.markRemote(hash, item.idx)
        end
        Store.saveRemoteJob(hash, {
            url = Remote.baseUrl(url), job_id = res.data.job_id, applied = 0, refs = {},
            max_bytes = max_bytes, status = "queued", message = "", total = #items, finished = 0,
        })
        self:schedulePoll(Remote.POLL_RUNNING)
        finish(true, #items)
    end)
end

-- Pulling results -------------------------------------------------------------------

function Remote:start()
    if self:job() then self:schedulePoll(5) end
end

function Remote:schedulePoll(delay)
    if self.closed then return end
    UIManager:unschedule(self.poll_fn)
    UIManager:scheduleIn(delay, self.poll_fn)
end

--[[ callback is for a poll the user asked for: callback(true, count of new
results), callback(false, error), or callback(nil, note) when nothing was
asked because results are already on their way or the job is over. ]]
function Remote:poll(callback)
    if self.closed then return end
    if self.poll_job or #self.queue > 0 or self.state == "applying" then
        if callback then callback(nil, _("Đang nhận kết quả, đợi một chút.")) end
        return
    end
    local job = self:job()
    if not job then
        if callback then callback(nil, _("Việc nạp ngoài đã kết thúc.")) end
        return
    end
    UIManager:unschedule(self.poll_fn)
    if not NetworkMgr:isConnected() then
        self.state = "offline"
        self:schedulePoll(Remote.POLL_OFFLINE)
        if callback then callback(false, _("Chưa có mạng.")) end
        return
    end
    self.state = "polling"
    local path = string.format("/v1/jobs/%s?after=%d", job.job_id, tonumber(job.applied) or 0)
    self.poll_job = call(Remote.request("GET", job.url, path), function(res)
        self.poll_job = nil
        if self.closed then return end
        self:onPoll(res, callback)
    end)
end

function Remote:onPoll(res, callback)
    local hash = self.plugin.hash
    local job = self:job()
    if not job then return end
    if not res.ok then
        if res.kind == "gone" then
            -- The server lost the job (wiped, or another server at this
            -- address): what it has not delivered goes back to the local queue.
            Store.releaseRemote(hash)
            Store.deleteRemoteJob(hash)
            self.state = "idle"
            self.plugin:onRemoteEnded(false)
            if callback then callback(false, Remote.describe(res)) end
            return
        end
        self.state = res.kind == "network" and "offline" or "error"
        self.last_error = Remote.describe(res)
        self:schedulePoll(res.kind == "network" and Remote.POLL_OFFLINE or Remote.POLL_SLOW)
        if callback then callback(false, self.last_error) end
        return
    end
    self.last_error = nil
    local d = res.data
    job.status = type(d.status) == "string" and d.status or job.status
    job.message = type(d.message) == "string" and d.message or ""
    job.total = tonumber(d.total) or job.total
    job.finished = tonumber(d.finished) or job.finished
    job.retry_in = tonumber(d.retry_in) or 0
    job.reason = type(d.reason) == "string" and d.reason or ""
    Store.saveRemoteJob(hash, job)
    local results = {}
    for _, r in ipairs(type(d.results) == "table" and d.results or {}) do
        if type(r) == "table" and tonumber(r.seq) and tonumber(r.seq) > (tonumber(job.applied) or 0) then
            results[#results + 1] = r
        end
    end
    table.sort(results, function(a, b) return tonumber(a.seq) < tonumber(b.seq) end)
    self.queue = results
    if callback then callback(true, #results) end
    self:drain()
end

-- Store the pulled results one per tick (each re-extracts its chapter).
function Remote:drain()
    if self.closed then return end
    local r = table.remove(self.queue, 1)
    if not r then
        self:afterDrain()
        return
    end
    self.state = "applying"
    local ok, err = pcall(self.applyResult, self, r)
    if not ok then
        logger.warn("ReadAlong: cannot store external ingest result", r.idx, err)
        self:skipResult(r)
    end
    UIManager:scheduleIn(0.2, function() self:drain() end)
end

--[[ A result that cannot be stored is not retried forever. Its chapter
becomes "failed" with the parts already stored saved as progress, so
"Nạp lại các chương bị lỗi" continues after them instead of storing them
twice. A chapter that already left "remote" is left alone. ]]
function Remote:skipResult(r)
    local hash = self.plugin.hash
    local job = self:job()
    if not job then return end
    local idx = tonumber(r.idx)
    local ch
    for _, c in ipairs(Store.getChapters(hash)) do
        if c.idx == idx then ch = c end
    end
    if ch and ch.status == "remote" then
        Store.saveChapterResult(hash, idx, "failed", "")
        local pr = job.progress
        local part_n = tonumber(r.part_n) or 0
        if type(pr) == "table" and pr.seq == r.seq and tonumber(pr.bytes)
            and type(pr.summaries) == "table" and #pr.summaries > 0 and #pr.summaries < part_n then
            Store.savePartial(hash, idx, {
                done = #pr.summaries, parts = part_n, bytes = pr.bytes,
                max_bytes = tonumber(job.max_bytes) or 60000, summaries = pr.summaries,
            })
        end
    end
    job.applied = math.max(tonumber(job.applied) or 0, tonumber(r.seq) or 0)
    job.progress = nil
    Store.saveRemoteJob(hash, job)
end

function Remote:afterDrain()
    local hash = self.plugin.hash
    local job = self:job()
    self.state = "idle"
    if not job then return end
    if job.status == "done" and (tonumber(job.finished) or 0) >= (tonumber(job.total) or 0) then
        -- Everything is here: free the server and hand leftovers back.
        call(Remote.request("DELETE", job.url, "/v1/jobs/" .. job.job_id), function() end)
        Store.releaseRemote(hash)
        Store.deleteRemoteJob(hash)
        self.plugin:onRemoteEnded(true)
        return
    end
    if job.status == "waiting" then
        self:schedulePoll(RaUtil.clamp((tonumber(job.retry_in) or 0) + 5, Remote.POLL_RUNNING, 1800))
    elseif job.status == "error" then
        self:schedulePoll(Remote.POLL_SLOW)
    else
        self:schedulePoll(Remote.POLL_RUNNING)
    end
end

--[[ Store one chapter result. Payoffs name their thread as {"client", id}
(a thread that was open when the job was sent: id is ours) or {"job", ref}
(a setup the server found earlier in this job: ref maps to our id).

The job record is saved after every part with the refs and how far this
result got (job.progress), so a failure or a restart in the middle neither
loses refs nor stores a part twice. ]]
function Remote:applyResult(r)
    local hash = self.plugin.hash
    local job = self:job()
    if not job then return end
    local idx = tonumber(r.idx)
    local ch
    for _, c in ipairs(Store.getChapters(hash)) do
        if c.idx == idx then ch = c end
    end
    if ch and ch.status == "remote" then
        local text, offsets = Extractor.chapterText(self.plugin.ui.document, ch)
        local refs = type(job.refs) == "table" and job.refs or {}
        local parts = type(r.parts) == "table" and r.parts or {}
        local pr = job.progress
        if type(pr) ~= "table" or pr.seq ~= r.seq or type(pr.summaries) ~= "table" then
            -- Summaries of parts done before the job, then the new ones as stored.
            local sent = type(r.summaries) == "table" and r.summaries or {}
            pr = { seq = r.seq, parts = 0, bytes = #text, summaries = {} }
            for k = 1, #sent - #parts do pr.summaries[k] = sent[k] end
        end
        for k = (tonumber(pr.parts) or 0) + 1, #parts do
            local data = parts[k]
            if type(data) == "table" and type(data.summary) == "string" then
                Ingest.stripStray(data, text)
                Ingest.storePart(hash, idx, text, offsets, data, function(p)
                    local t = p.thread
                    if type(t) ~= "table" then return nil end
                    if t[1] == "client" then return tonumber(t[2]) end
                    if t[1] == "job" then return refs[tostring(t[2])] end
                    return nil
                end, function(s, id)
                    if tonumber(s.ref) then refs[tostring(s.ref)] = id end
                end)
                pr.summaries[#pr.summaries + 1] = RaUtil.trim(data.summary)
            end
            pr.parts = k
            job.refs = refs
            job.progress = pr
            Store.saveRemoteJob(hash, job)
        end
        local summaries = pr.summaries
        if r.status == "done" then
            Store.saveChapterResult(hash, idx, "done", table.concat(summaries, "\n\n"))
        else
            Store.saveChapterResult(hash, idx, "failed", "")
            local part_n = tonumber(r.part_n) or 0
            if #summaries > 0 and #summaries < part_n then
                Store.savePartial(hash, idx, {
                    done = #summaries, parts = part_n, bytes = #text,
                    max_bytes = tonumber(job.max_bytes) or 60000, summaries = summaries,
                })
            end
        end
    end
    job.applied = math.max(tonumber(job.applied) or 0, tonumber(r.seq) or 0)
    job.progress = nil
    Store.saveRemoteJob(hash, job)
    if ch and ch.status == "remote" then self.plugin:onChapterIngested(idx) end
end

-- Stop using the server for this book: its chapters go back to the local queue.
function Remote:cancel()
    local hash = self.plugin.hash
    local job = self:job()
    UIManager:unschedule(self.poll_fn)
    if self.poll_job then
        self.poll_job.cancel()
        self.poll_job = nil
    end
    self.queue = {}
    self.state = "idle"
    if job then
        Store.releaseRemote(hash)
        Store.deleteRemoteJob(hash)
        call(Remote.request("DELETE", job.url, "/v1/jobs/" .. job.job_id), function() end)
    end
end

function Remote:close()
    self.closed = true
    UIManager:unschedule(self.poll_fn)
    for _, key in ipairs{ "poll_job", "upload_job" } do
        if self[key] then
            self[key].cancel()
            self[key] = nil
        end
    end
end

-- One line for the menu, more detail for the dialog.
function Remote:statusText(detailed)
    if self.state == "preparing" then
        return string.format(_("Nạp ngoài: đang chuẩn bị chương %d/%d"),
            self.progress and self.progress.i or 0, self.progress and self.progress.n or 0)
    elseif self.state == "uploading" then
        return _("Nạp ngoài: đang gửi lên máy chủ…")
    end
    local job = self:job()
    if not job then return nil end
    local line = string.format(_("Nạp ngoài: máy chủ xong %d/%d chương"),
        tonumber(job.finished) or 0, tonumber(job.total) or 0)
    local waiting = {
        rate = _("máy chủ hết hạn mức, sẽ tự thử lại"),
        busy = _("nhà cung cấp quá tải hoặc mất mạng, máy chủ sẽ tự thử lại"),
        error = _("một phần bị lỗi, máy chủ sẽ thử lại"),
    }
    local extra = {
        queued = _("đang chờ lượt"),
        running = _("đang nạp"),
        waiting = waiting[job.reason] or _("máy chủ đang chờ để thử lại"),
        error = _("máy chủ gặp lỗi, cần xem lại máy chủ"),
    }
    if self.state == "offline" then
        line = line .. _(" (chưa có mạng)")
    elseif self.state == "error" then
        line = line .. _(" (không liên lạc được máy chủ)")
    elseif self.state == "applying" then
        line = line .. _(" (đang nhận kết quả)")
    elseif extra[job.status] then
        line = line .. " (" .. extra[job.status] .. ")"
    end
    if detailed then
        if self.last_error then
            line = line .. "\n" .. self.last_error
        elseif job.message and job.message ~= "" and (job.status == "waiting" or job.status == "error") then
            line = line .. "\n" .. RaUtil.truncate(job.message, 200)
        end
    end
    return line
end

return Remote
