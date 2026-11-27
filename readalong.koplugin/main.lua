--[[--
Đọc cùng AI (ReadAlong): an AI reading companion for KOReader.

You keep reading; the assistant recaps where you left off, reminds you of
earlier setups when their payoff arrives, and (only if you allow spoilers)
explains "more on this later" passages right away. Bring your own API key.

All of the plugin's own modules are required here at load time: KOReader only
has the plugin directory on package.path while the plugin is being loaded.

@module koplugin.ReadAlong
--]]--

local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local Event = require("ui/event")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local Menu = require("ui/widget/menu")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local NetworkMgr = require("ui/network/manager")
local Notification = require("ui/widget/notification")
local TextViewer = require("ui/widget/textviewer")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")
local util = require("util")

local Async = require("readalong/async")
local Extractor = require("readalong/extractor")
local I18n = require("readalong/i18n")
local Ingest = require("readalong/ingest")
local Prompts = require("readalong/prompts")
local Provider = require("readalong/provider")
local RaUtil = require("readalong/rautil")
local Remote = require("readalong/remote")
local Resume = require("readalong/resume")
local Settings = require("readalong/settings")
local Store = require("readalong/store")
local Threads = require("readalong/threads")
local _ = I18n.gettext

local ReadAlong = WidgetContainer:extend{
    name = "readalong",
    is_doc_only = true,
}

-- keys.env (written by install.py) is imported when KOReader loads this file
-- at startup: being doc-only, the plugin itself only exists once a book is open.
do
    local dir = debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$")
    if dir then
        local keys_env = dir .. "/keys.env"
        local imported, err = Settings:importKeys(keys_env)
        if imported > 0 then logger.info("ReadAlong: imported", imported, "API keys from keys.env") end
        if err then logger.warn("ReadAlong: cannot delete", keys_env, err) end
    end
end

function ReadAlong:init()
    Settings:open()
    local ok, err = pcall(Store.init)
    self.db_ok = ok
    if not ok then
        logger.err("ReadAlong: cannot open database:", err)
    end
    self.alerted = {}
    self.notified = {}
    self.after_page_turn = function() self:afterPageTurn() end
    self.ui.menu:registerToMainMenu(self)
end

-- Small UI helpers ----------------------------------------------------------

function ReadAlong:info(text, timeout)
    UIManager:show(InfoMessage:new{ text = text, timeout = timeout })
end

-- A toast is a single line cut off at the screen edge: keep texts under
-- about 50 characters. timeout is in seconds (KOReader's default is 2).
function ReadAlong:toast(text, timeout)
    UIManager:show(Notification:new{ text = text, timeout = timeout })
end

-- Not named "view": KOReader sets self.view (the ReaderView), self.ui,
-- self.dialog and self.document on every plugin instance.
function ReadAlong:showText(title, text, buttons_table)
    UIManager:show(TextViewer:new{
        title = title,
        text = text,
        buttons_table = buttons_table,
        add_default_buttons = true,
    })
end

-- Show an important message at most once per session.
function ReadAlong:alert(key, text)
    if self.alerted[key] then return end
    self.alerted[key] = true
    self:info(text)
end

-- Book lifecycle ------------------------------------------------------------

function ReadAlong:onReaderReady()
    -- Let the book finish opening before we touch the database.
    UIManager:scheduleIn(1, function() self:setupBook() end)
end

function ReadAlong:bookTitle()
    local title
    pcall(function() title = self.ui.doc_props and self.ui.doc_props.display_title end)
    if type(title) ~= "string" or title == "" then
        local _path, filename = util.splitFilePathName(self.ui.document.file or "")
        title = filename or ""
    end
    return title
end

function ReadAlong:setupBook()
    self.active = false
    if not self.ui or not self.ui.document then return end
    if not self.db_ok then return end
    if not Extractor.isSupported(self.ui) then
        self.unsupported = "format"
        return
    end
    if Extractor.isPaged(self.ui) and not Extractor.hasTextLayer(self.ui.document) then
        self.unsupported = "no_text"
        return
    end
    local hash
    pcall(function() hash = self.ui.doc_settings:readSetting("partial_md5_checksum") end)
    hash = hash or util.partialMD5(self.ui.document.file)
    if not hash then return end
    self.hash = hash
    self.book = Store.getBook(hash)
    if not self.book then
        if Settings:get("ask_new_book") and Settings:isConfigured() then
            self:askNewBook()
        end
        return
    end
    if self.book.enabled then
        self:activate(true)
    end
end

function ReadAlong:activate(check_resume)
    self.chapters = Store.getChapters(self.hash)
    if #self.chapters == 0 then
        local ok, chapters = pcall(Extractor.buildChapters, self.ui)
        if not ok or #chapters == 0 then
            logger.warn("ReadAlong: cannot build chapter list", chapters)
            self:info(_("Không đọc được danh sách chương của sách này."))
            return
        end
        Store.replaceChapters(self.hash, chapters)
        self.chapters = Store.getChapters(self.hash)
    end
    self.page_cache = nil
    self.threads = Store.getThreads(self.hash)
    self.notified = {}
    if self.ingest then self.ingest:close() end
    self.ingest = Ingest:new(self)
    if self.remote then self.remote:close() end
    self.remote = Remote:new(self)
    self.active = true
    if check_resume then
        self:maybeBrief(self.book.last_closed_at)
    end
    self.ingest:kick(3)
    self.remote:start()
end

function ReadAlong:deactivate()
    self.active = false
    if self.ingest then
        self.ingest:close()
        self.ingest = nil
    end
    if self.remote then
        self.remote:close()
        self.remote = nil
    end
    if self.brief_job then
        self.brief_job.cancel()
        self.brief_job = nil
    end
    UIManager:unschedule(self.after_page_turn)
end

function ReadAlong:isActive()
    return self.active == true and self.book ~= nil and self.book.enabled
        and Settings:isConfigured()
end

function ReadAlong:saveProgress()
    if not self.active or not self.book then return end
    local ok, position = pcall(self.getPosition, self)
    if not ok then return end
    local now = os.time()
    Store.saveProgress(self.hash, position.pos, now)
    self.book.last_pos = position.pos
    self.book.last_closed_at = now
end

function ReadAlong:onCloseDocument()
    self:saveProgress()
    self:deactivate()
end

function ReadAlong:onSuspend()
    self:saveProgress()
end

function ReadAlong:onResume()
    if not self.active or not self.book then return end
    local since = self.book.last_closed_at
    UIManager:scheduleIn(2, function()
        if self.active then
            self:maybeBrief(since)
            if self.ingest then self.ingest:kick(3) end
            if self.remote then self.remote:start() end
        end
    end)
end

function ReadAlong:askNewBook()
    local dialog
    local function choose(enabled, spoil)
        UIManager:close(dialog)
        Store.createBook(self.hash, self:bookTitle(), enabled, spoil)
        self.book = Store.getBook(self.hash)
        if enabled then
            self:activate(false)
            if spoil then self:confirmFullIngest() end
        end
    end
    dialog = ButtonDialog:new{
        title = _("Đọc cùng AI cho cuốn sách này?\n\nAI sẽ nhắc lại nội dung khi bạn quay lại đọc. Văn bản sách được gửi tới nhà cung cấp AI bạn đã chọn."),
        title_align = "center",
        buttons = {
            { { text = _("Bật, không tiết lộ phần chưa đọc"), callback = function() choose(true, false) end } },
            { { text = _("Bật, cho phép nói trước nội dung"), callback = function() choose(true, true) end } },
            { { text = _("Không dùng cho sách này"), callback = function() choose(false, false) end } },
        },
    }
    UIManager:show(dialog)
end

-- Spoiler mode ingests the whole book: tell the user how much that is.
function ReadAlong:confirmFullIngest()
    local bytes = Extractor.bookBytes(self.ui.document, self.chapters)
    -- Rough: about 3 bytes per token for Vietnamese, 4 for English.
    local tokens = math.floor(bytes / 3)
    local lines = {
        string.format(_("Chế độ nói trước nội dung cần nạp cả cuốn: %d chương, khoảng %d nghìn token đầu vào (ước tính thô)."),
            #self.chapters, math.floor(tokens / 1000)),
    }
    local price_in = tonumber(Settings:get("price_in")) or 0
    if price_in > 0 then
        lines[#lines + 1] = string.format(_("Chi phí đầu vào ước tính: %.2f USD."), tokens / 1e6 * price_in)
    end
    local rpm = tonumber(Settings:get("rpm")) or 6
    lines[#lines + 1] = string.format(_("Với %d request mỗi phút, việc nạp chạy nền trong lúc bạn đọc."), rpm)
    self:info(table.concat(lines, "\n\n"))
end

-- Position ------------------------------------------------------------------

--[[ Start page of every chapter at the current font size. Recomputed when
the page count changes (font, margins, orientation…). ]]
function ReadAlong:chapterPages()
    local doc = self.ui.document
    local page_count = doc:getPageCount()
    if self.page_cache and self.page_cache.page_count == page_count then
        return self.page_cache
    end
    local cache = { page_count = page_count, starts = {} }
    for i, ch in ipairs(self.chapters) do
        cache.starts[i] = Extractor.chapterStartPage(doc, ch) or (cache.starts[i - 1] or 1)
    end
    self.page_cache = cache
    return cache
end

--[[ Returns { idx, frac, pos, page, page_span }.
pos = idx + frac is the number every anti-spoiler comparison uses.
page_span is how much of the chapter one page covers. ]]
function ReadAlong:getPosition()
    local page = tonumber(self.ui:getCurrentPage()) or 1
    local cache = self:chapterPages()
    local n = #self.chapters
    local i = 1
    for k = 1, n do
        if cache.starts[k] <= page then i = k else break end
    end
    local start = cache.starts[i] or 1
    local next_start = cache.starts[i + 1] or (cache.page_count + 1)
    local len = math.max(1, next_start - start)
    local frac = RaUtil.clamp((page - start) / len, 0, 0.999)
    local idx = self.chapters[i] and self.chapters[i].idx or 1
    return { idx = idx, frac = frac, pos = idx + frac, page = page, page_span = 1 / len }
end

function ReadAlong:posToPage(pos)
    local cache = self:chapterPages()
    local idx = math.floor(pos)
    local frac = pos - idx
    for i, ch in ipairs(self.chapters) do
        if ch.idx == idx then
            local start = cache.starts[i] or 1
            local next_start = cache.starts[i + 1] or (cache.page_count + 1)
            local len = math.max(1, next_start - start)
            return RaUtil.clamp(start + math.floor(frac * len), 1, cache.page_count)
        end
    end
    return nil
end

function ReadAlong:chapterTitle(pos)
    local idx = math.floor(pos)
    for _, ch in ipairs(self.chapters or {}) do
        if ch.idx == idx then return Extractor.displayTitle(ch.title) end
    end
    return string.format(_(Extractor.FALLBACK_CHAPTER), idx)
end

function ReadAlong:gotoPos(pos)
    local page = self:posToPage(pos)
    if not page then return end
    pcall(function() self.ui.link:addCurrentLocationToStack() end)
    self.ui:handleEvent(Event:new("GotoPage", page))
end

-- Page turns ----------------------------------------------------------------

function ReadAlong:onPageUpdate()
    if not self.active then return end
    -- Debounce: do nothing while the reader is flipping quickly.
    UIManager:unschedule(self.after_page_turn)
    UIManager:scheduleIn(1.5, self.after_page_turn)
end

function ReadAlong:pageHits()
    local position = self:getPosition()
    return Threads.onPage(self.threads or {}, position.pos,
        position.pos + position.page_span, self.book.spoil), position
end

function ReadAlong:afterPageTurn()
    if not self:isActive() then return end
    local ok, err = pcall(function()
        if Settings:get("notify_threads") then
            local hits = self:pageHits()
            for __, hit in ipairs(hits) do
                local key = hit.kind .. hit.thread.id
                if not self.notified[key] then
                    self.notified[key] = true
                    if hit.kind == "recall" then
                        self:toast(_("Trang này có lời giải đáp: xem Đọc cùng AI"), 4)
                    else
                        self:toast(_("Chỗ để ngỏ ở trang này đã có lời giải: Đọc cùng AI"), 4)
                    end
                    break -- one toast per page is plenty
                end
            end
        end
        if self.ingest then self.ingest:kick(1) end
    end)
    if not ok then logger.warn("ReadAlong: afterPageTurn failed", err) end
end

function ReadAlong:onChapterIngested()
    if not self.active then return end
    self.threads = Store.getThreads(self.hash)
end

-- The external ingest job is over: every result stored (finished = true), or
-- the server no longer has it. Chapters it did not deliver are back in the
-- local queue either way.
function ReadAlong:onRemoteEnded(finished)
    if finished then
        self:toast(_("Đã nhận xong dữ liệu nạp ngoài."), 4)
    else
        self:alert("remote_gone", _("Máy chủ nạp ngoài không còn việc nạp của sách này. Các chương chưa nhận được sẽ nạp tiếp qua nhà cung cấp API."))
    end
    if self.ingest then self.ingest:kick(1) end
end

-- Threads UI ----------------------------------------------------------------

function ReadAlong:showThread(thread, position)
    local lines = {}
    lines[#lines + 1] = _("ĐƯỢC CÀI CẮM") .. " (" .. self:chapterTitle(thread.setup_pos) .. ")"
    lines[#lines + 1] = thread.setup_text
    local can_show_payoff = thread.status == "resolved"
        and (self.book.spoil or thread.payoff_pos < position.pos + position.page_span)
    if can_show_payoff then
        lines[#lines + 1] = ""
        lines[#lines + 1] = _("ĐƯỢC GIẢI ĐÁP") .. " (" .. self:chapterTitle(thread.payoff_pos) .. ")"
        lines[#lines + 1] = thread.payoff_text
    else
        lines[#lines + 1] = ""
        lines[#lines + 1] = _("Chưa được giải đáp ở phần bạn đã đọc.")
    end
    local viewer
    local row = {
        {
            text = _("Tới chỗ cài cắm"),
            callback = function()
                UIManager:close(viewer)
                self:gotoPos(thread.setup_pos)
            end,
        },
    }
    if can_show_payoff then
        row[#row + 1] = {
            text = _("Tới chỗ giải đáp"),
            callback = function()
                UIManager:close(viewer)
                self:gotoPos(thread.payoff_pos)
            end,
        }
    end
    viewer = TextViewer:new{
        title = _("Cài cắm và giải đáp"),
        text = table.concat(lines, "\n"),
        buttons_table = { row },
        add_default_buttons = true,
    }
    UIManager:show(viewer)
end

function ReadAlong:pickThread(title, list, position)
    if #list == 1 then
        self:showThread(list[1], position)
        return
    end
    local dialog
    local buttons = {}
    for i, t in ipairs(list) do
        if i > 12 then break end
        buttons[#buttons + 1] = { {
            text = RaUtil.truncate(t.setup_text, 90),
            align = "left",
            callback = function()
                UIManager:close(dialog)
                self:showThread(t, position)
            end,
        } }
    end
    dialog = ButtonDialog:new{ title = title, title_align = "center", buttons = buttons }
    UIManager:show(dialog)
end

function ReadAlong:showPageHits()
    local hits, position = self:pageHits()
    if #hits == 0 then
        self:info(_("Trang này không có chi tiết cài cắm hay giải đáp nào được ghi nhận."), 3)
        return
    end
    local list = {}
    for _, hit in ipairs(hits) do list[#list + 1] = hit.thread end
    self:pickThread(_("Trên trang này"), list, position)
end

function ReadAlong:showOpenThreads()
    local position = self:getPosition()
    local list = Threads.openAt(self.threads or {}, position.pos + position.page_span)
    if #list == 0 then
        self:info(_("Chưa ghi nhận câu hỏi nào còn bỏ ngỏ ở phần bạn đã đọc."), 3)
        return
    end
    local lines = {}
    for i = #list, 1, -1 do
        local t = list[i]
        lines[#lines + 1] = "• " .. t.setup_text .. "  (" .. self:chapterTitle(t.setup_pos) .. ")"
    end
    self:showText(_("Còn bỏ ngỏ"), table.concat(lines, "\n\n"))
end

function ReadAlong:showResolvedThreads()
    local position = self:getPosition()
    local list = Threads.resolvedBefore(self.threads or {}, position.pos + position.page_span)
    if #list == 0 then
        self:info(_("Chưa có chi tiết nào được giải đáp ở phần bạn đã đọc."), 3)
        return
    end
    self:pickThread(_("Đã được giải đáp"), list, position)
end

-- Briefs --------------------------------------------------------------------

function ReadAlong:maybeBrief(last_time)
    if not Settings:get("auto_brief") or not self:isActive() then return end
    if not last_time or last_time == 0 then return end
    local gap = os.time() - last_time
    local short_gap = (tonumber(Settings:get("short_gap_h")) or 8) * 3600
    local long_gap = (tonumber(Settings:get("long_gap_h")) or 72) * 3600
    if gap < short_gap then return end
    self:showBrief(gap >= long_gap and "long" or "short", gap, true)
end

function ReadAlong:showBrief(mode, gap, auto)
    if self.brief_job then return end
    if not self:isActive() then
        if not auto then self:info(_("Hãy bật Đọc cùng AI cho sách này và thiết lập nhà cung cấp trước.")) end
        return
    end
    if not NetworkMgr:isConnected() then
        if auto then
            self:toast(_("Chưa có mạng nên bỏ qua bản nhắc lại."))
        else
            self:info(_("Cần kết nối mạng để tạo bản nhắc lại."))
        end
        return
    end
    local ok, messages, meta = pcall(Resume.build, self, mode, gap)
    if not ok then
        logger.warn("ReadAlong: cannot build brief", messages)
        return
    end
    if not messages then
        if not auto then self:info(_("Chưa đọc đủ để có gì nhắc lại."), 3) end
        return
    end
    local req = Provider.buildRequest(Settings, messages)
    local finished = false
    local wait
    wait = InfoMessage:new{
        text = _("Đang chuẩn bị bản nhắc lại…\n(chạm để bỏ qua)"),
        dismiss_callback = function()
            if finished then return end
            finished = true
            if self.brief_job then
                self.brief_job.cancel()
                self.brief_job = nil
            end
        end,
    }
    UIManager:show(wait)
    self.brief_job = Async.run(function()
        return Provider.perform(req)
    end, function(raw)
        self.brief_job = nil
        if finished then return end
        finished = true
        UIManager:close(wait)
        local res = Provider.parse(raw)
        if not res.ok then
            self:info(_("Không tạo được bản nhắc lại.") .. "\n\n" .. self:describeError(res))
            return
        end
        Store.addUsage(Settings:get("model"), res.usage.input, res.usage.output)
        -- No retry here (the reader is waiting): just drop leaked characters.
        local text = RaUtil.trim(RaUtil.stripStray(res.text, messages[2].content))
        if meta.missing > 0 then
            text = text .. "\n\n" .. string.format(
                _("(Còn %d chương trước chưa nạp xong nên phần nhắc lại có thể thiếu.)"), meta.missing)
        end
        Store.saveBrief(self.hash, meta.pos, text)
        self:showText(_("Trước khi đọc tiếp"), text)
    end, Settings:get("use_subprocess"))
end

function ReadAlong:describeError(res)
    local kinds = {
        network = _("Lỗi mạng."),
        auth = _("API key bị từ chối hoặc hết hạn mức."),
        rate = _("Nhà cung cấp đang giới hạn tốc độ, thử lại sau."),
        transient = _("Máy chủ của nhà cung cấp đang lỗi, thử lại sau."),
        bad_request = _("Yêu cầu bị từ chối (kiểm tra tên model và địa chỉ)."),
        bad_response = _("Phản hồi không đọc được."),
    }
    local text = kinds[res.kind] or _("Lỗi không rõ.")
    if res.code then text = text .. " (HTTP " .. tostring(res.code) .. ")" end
    if res.message and res.message ~= "" then
        text = text .. "\n" .. RaUtil.truncate(res.message, 300)
    end
    return text
end

function ReadAlong:showLastBrief()
    local brief = Store.getLastBrief(self.hash)
    if not brief then
        self:info(_("Chưa có bản nhắc lại nào cho sách này."), 3)
        return
    end
    self:showText(os.date("%d/%m/%Y %H:%M", brief.created_at), brief.text)
end

-- Settings UI ---------------------------------------------------------------

function ReadAlong:testConnection()
    if not Settings:isConfigured() then
        self:info(_("Cần nhập đủ địa chỉ, model và API key trước."))
        return
    end
    local req = Provider.buildRequest(Settings, Prompts.ping())
    local finished = false
    local job
    local wait
    wait = InfoMessage:new{
        text = _("Đang thử kết nối…"),
        dismiss_callback = function()
            if finished then return end
            finished = true
            if job then job.cancel() end
        end,
    }
    UIManager:show(wait)
    job = Async.run(function()
        return Provider.perform(req)
    end, function(raw)
        if finished then return end
        finished = true
        UIManager:close(wait)
        local res = Provider.parse(raw)
        if res.ok then
            self:info(_("Kết nối tốt. Model trả lời: ") .. RaUtil.truncate(RaUtil.trim(res.text), 80))
        else
            self:info(_("Kết nối thất bại.") .. "\n\n" .. self:describeError(res))
        end
    end, Settings:get("use_subprocess"))
end

function ReadAlong:editProvider(touchmenu_instance)
    local dialog
    dialog = MultiInputDialog:new{
        title = _("Nhà cung cấp AI"),
        fields = {
            { description = _("Địa chỉ API (OpenAI-compatible)"), text = Settings:get("base_url"),
              hint = "https://…/v1" },
            { description = _("Model"), text = Settings:get("model"), hint = _("tên model") },
            { description = _("API key (mọi key đã nhập đều lưu dạng văn bản thường trên máy)"),
              text = Settings:get("api_key"),
              hint = "sk-…" },
        },
        buttons = { {
            { text = _("Hủy"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Lưu"), is_enter_default = true, callback = function()
                local fields = dialog:getFields()
                Settings:set("base_url", RaUtil.trim(fields[1]))
                Settings:set("model", RaUtil.trim(fields[2]))
                Settings:set("api_key", RaUtil.trim(fields[3]))
                Settings:rememberProvider()
                -- Give JSON mode another chance with the new provider.
                Settings:set("json_mode", true)
                UIManager:close(dialog)
                if self.ingest then self.ingest:resume() end
                if touchmenu_instance then touchmenu_instance:updateItems() end
            end },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- Add (id nil) or change one of the user's custom providers. Saving or
-- deleting goes back up to the settings menu, whose provider list is rebuilt.
function ReadAlong:editCustomProvider(id, touchmenu_instance)
    local current = id and Settings:customFields(id) or { name = "", base_url = "", model = "", api_key = "" }
    -- A new provider becomes the active one; editing or deleting the active
    -- one changes it too. Only then is the provider in use different.
    local touches_active = id == nil or Settings:get("preset") == id
    local dialog
    local function done()
        UIManager:close(dialog)
        if touches_active then
            -- Give JSON mode another chance with the new provider.
            Settings:set("json_mode", true)
            if self.ingest then self.ingest:resume() end
        end
        if touchmenu_instance then touchmenu_instance:backToUpperMenu() end
    end
    local buttons = {
        { text = _("Hủy"), id = "close", callback = function() UIManager:close(dialog) end },
    }
    if id then
        buttons[#buttons + 1] = { text = _("Xóa"), callback = function()
            UIManager:show(ConfirmBox:new{
                text = string.format(_("Xóa nhà cung cấp \"%s\" cùng địa chỉ, model và key của nó?"), current.name),
                ok_text = _("Xóa"),
                ok_callback = function()
                    Settings:deleteCustomProvider(id)
                    done()
                end,
            })
        end }
    end
    buttons[#buttons + 1] = { text = _("Lưu"), is_enter_default = true, callback = function()
        local fields = dialog:getFields()
        Settings:saveCustomProvider(id, { name = RaUtil.trim(fields[1]), base_url = RaUtil.trim(fields[2]),
                                          model = RaUtil.trim(fields[3]), api_key = RaUtil.trim(fields[4]) })
        done()
    end }
    dialog = MultiInputDialog:new{
        title = id and _("Sửa nhà cung cấp tùy chỉnh") or _("Thêm nhà cung cấp tùy chỉnh"),
        fields = {
            { description = _("Tên hiện trong menu"), text = current.name, hint = _("Máy chủ nhà") },
            { description = _("Địa chỉ API (OpenAI-compatible)"), text = current.base_url, hint = "http://…/v1" },
            { description = _("Model"), text = current.model,
              hint = _("tên model (chọn từ danh sách được sau khi lưu)") },
            { description = _("API key (để trống nếu không cần)"), text = current.api_key, hint = "sk-…" },
        },
        buttons = { buttons },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function ReadAlong:providerMenu()
    local items = {}
    local function choose(p)
        return function(touchmenu_instance)
            Settings:applyPreset(p.id)
            Settings:set("json_mode", true)
            if p.note then self:info(_(p.note)) end
            if touchmenu_instance then touchmenu_instance:updateItems() end
        end
    end
    for __, p in ipairs(Settings.PRESETS) do
        items[#items + 1] = {
            text = Settings.displayName(p),
            radio = true,
            checked_func = function() return Settings:get("preset") == p.id end,
            callback = choose(p),
        }
    end
    items[#items].separator = true
    for __, c in ipairs(Settings:customProviders()) do
        local p = Settings:getPreset(c.id)
        items[#items + 1] = {
            text = p.name,
            radio = true,
            checked_func = function() return Settings:get("preset") == p.id end,
            callback = choose(p),
            hold_callback = function(touchmenu_instance) self:editCustomProvider(p.id, touchmenu_instance) end,
        }
    end
    items[#items + 1] = {
        text = _("Thêm nhà cung cấp tùy chỉnh…"),
        keep_menu_open = true,
        callback = function(touchmenu_instance) self:editCustomProvider(nil, touchmenu_instance) end,
        help_text = _("Một API OpenAI-compatible bất kỳ, ví dụ máy chủ nạp ngoài (địa chỉ …/v1, key là mã truy cập). Giữ tay trên một nhà cung cấp tùy chỉnh để sửa hoặc xóa."),
    }
    return items
end

-- The interface language. A change shows on the next menu that opens.
function ReadAlong:languageMenu()
    local function item(text, value)
        return {
            text = text,
            radio = true,
            checked_func = function() return Settings:get("ui_language") == value end,
            callback = function(touchmenu_instance)
                Settings:set("ui_language", value)
                if touchmenu_instance then touchmenu_instance:updateItems() end
            end,
        }
    end
    return {
        item(_("Theo ngôn ngữ của KOReader"), "auto"),
        item("Tiếng Việt", "vi"),
        item("English", "en"),
    }
end

function ReadAlong:editNumber(title, key, touchmenu_instance, min, max)
    local dialog
    dialog = InputDialog:new{
        title = title,
        input = tostring(Settings:get(key)),
        input_type = "number",
        buttons = { {
            { text = _("Hủy"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Lưu"), is_enter_default = true, callback = function()
                local value = tonumber(dialog:getInputText())
                if value then
                    Settings:set(key, RaUtil.clamp(value, min, max))
                end
                UIManager:close(dialog)
                if touchmenu_instance then touchmenu_instance:updateItems() end
            end },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function ReadAlong:editText(title, key, touchmenu_instance)
    local dialog
    dialog = InputDialog:new{
        title = title,
        input = tostring(Settings:get(key)),
        buttons = { {
            { text = _("Hủy"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Lưu"), is_enter_default = true, callback = function()
                local value = RaUtil.trim(dialog:getInputText())
                if value ~= "" then Settings:set(key, value) end
                UIManager:close(dialog)
                if touchmenu_instance then touchmenu_instance:updateItems() end
            end },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- Lists longer than this ask for a filter first (OpenRouter has hundreds).
ReadAlong.MODEL_FILTER_AT = 40

--[[ Pick a model from a list fetched from the network. opts:
  title, current (the value in use), fetch(cb) with cb(true, ids, default) or
  cb(false, message), on_pick(id), server_default (offer "" = the server's
  default), manual (offer typing a name) ]]
function ReadAlong:pickModel(opts)
    if not NetworkMgr:isConnected() then
        self:info(_("Cần kết nối mạng để lấy danh sách model."))
        return
    end
    local wait = InfoMessage:new{ text = _("Đang lấy danh sách model…") }
    UIManager:show(wait)
    opts.fetch(function(ok, ids, default)
        UIManager:close(wait)
        if not ok then
            self:info(_("Không lấy được danh sách model.") .. "\n\n" .. tostring(ids))
            return
        end
        if #ids <= ReadAlong.MODEL_FILTER_AT then
            self:showModelList(opts, ids, default)
            return
        end
        local dialog
        dialog = InputDialog:new{
            title = string.format(_("%d model. Lọc theo tên (để trống: xem tất cả)"), #ids),
            input = "",
            buttons = { {
                { text = _("Hủy"), id = "close", callback = function() UIManager:close(dialog) end },
                { text = _("Lọc"), is_enter_default = true, callback = function()
                    local query = RaUtil.trim(dialog:getInputText()):lower()
                    UIManager:close(dialog)
                    local found = {}
                    for __, id in ipairs(ids) do
                        if query == "" or id:lower():find(query, 1, true) then found[#found + 1] = id end
                    end
                    if #found == 0 and not opts.manual then
                        self:info(_("Không có model nào khớp."), 3)
                    else
                        self:showModelList(opts, found, default)
                    end
                end },
            } },
        }
        UIManager:show(dialog)
        dialog:onShowKeyboard()
    end)
end

function ReadAlong:showModelList(opts, ids, default)
    local menu
    local items = {}
    local function add(text, value, callback)
        local current = value ~= nil and value == opts.current
        items[#items + 1] = { text = text, bold = current, mandatory = current and _("đang dùng") or nil,
                              callback = callback or function() opts.on_pick(value) end }
    end
    if opts.server_default then
        add(string.format(_("Mặc định của máy chủ (%s)"), default ~= "" and default or "?"), "")
    end
    for __, id in ipairs(ids) do add(id, id) end
    if opts.manual then
        add(_("Nhập tay…"), nil, function() opts.manual() end)
    end
    menu = Menu:new{
        title = opts.title,
        item_table = items,
        covers_fullscreen = true,
        is_borderless = true,
        is_popout = false,
        close_callback = function() UIManager:close(menu) end,
    }
    UIManager:show(menu)
end

-- The provider's models (any preset: GET <base_url>/models with its key).
function ReadAlong:pickProviderModel(touchmenu_instance)
    if Settings:get("base_url") == "" then
        self:info(_("Cần nhập địa chỉ API trước."))
        return
    end
    local req = Provider.buildModelsRequest(Settings)
    self:pickModel{
        title = _("Model của nhà cung cấp"),
        current = Settings:get("model"),
        fetch = function(cb)
            Async.run(function() return Provider.perform(req) end, function(raw)
                local res = Provider.parseModels(raw)
                if res.ok then cb(true, res.ids) else cb(false, self:describeError(res)) end
            end, Settings:get("use_subprocess"))
        end,
        on_pick = function(id)
            Settings:set("model", id)
            if touchmenu_instance then touchmenu_instance:updateItems() end
        end,
    }
end

-- The external ingest server's models, "engine:model".
function ReadAlong:pickRemoteModel(touchmenu_instance)
    if Remote.baseUrl(Settings:get("remote_url")) == "" then
        self:editRemoteServer(touchmenu_instance)
        return
    end
    local function saved(value)
        Settings:set("remote_model", value)
        if touchmenu_instance then touchmenu_instance:updateItems() end
    end
    self:pickModel{
        title = _("Model nạp ngoài"),
        current = Settings:get("remote_model"),
        fetch = function(cb) Remote.models(cb) end,
        on_pick = saved,
        server_default = true,
        manual = function()
            self:editText(_("Model nạp ngoài (engine:model, ví dụ claude:sonnet)"), "remote_model", touchmenu_instance)
        end,
    }
end

function ReadAlong:showUsage()
    local months = Store.usageByMonth()
    if #months == 0 then
        self:info(_("Chưa có lượt gọi AI nào."), 3)
        return
    end
    local price_in = tonumber(Settings:get("price_in")) or 0
    local price_out = tonumber(Settings:get("price_out")) or 0
    local lines = {}
    for __, m in ipairs(months) do
        local line = string.format(_("%s: %d lượt gọi, %d token vào, %d token ra"),
            m.month, m.requests, m.tokens_in, m.tokens_out)
        if price_in > 0 or price_out > 0 then
            line = line .. string.format(_(", khoảng %.2f USD"),
                m.tokens_in / 1e6 * price_in + m.tokens_out / 1e6 * price_out)
        end
        lines[#lines + 1] = line
    end
    if price_in == 0 and price_out == 0 then
        lines[#lines + 1] = ""
        lines[#lines + 1] = _("Nhập giá token trong Cài đặt để xem chi phí ước tính.")
    end
    self:showText(_("Thống kê sử dụng"), table.concat(lines, "\n"))
end

function ReadAlong:setBookFlags(enabled, spoil)
    if not self.hash then return end
    if not self.book then
        Store.createBook(self.hash, self:bookTitle(), enabled, spoil)
    else
        Store.setBookFlags(self.hash, enabled, spoil)
    end
    self.book = Store.getBook(self.hash)
    if enabled and not self.active then
        self:activate(false)
    elseif not enabled and self.active then
        self:saveProgress()
        self:deactivate()
    elseif self.ingest then
        self.ingest:kick(1)
    end
end

function ReadAlong:ingestDialog()
    local dialog
    local paused = self.ingest and self.ingest.stopped
    local title = self.ingest and self.ingest:statusText() or ""
    local remote_line = self.remote and self.remote:statusText(true)
    if remote_line then title = title .. "\n\n" .. remote_line end
    local buttons = {
        { { text = paused and _("Tiếp tục nạp") or _("Tạm dừng nạp"), callback = function()
            UIManager:close(dialog)
            if not self.ingest then return end
            if paused then self.ingest:resume() else self.ingest:pause() end
        end } },
        { { text = _("Nạp lại các chương bị lỗi"), callback = function()
            UIManager:close(dialog)
            Store.resetFailed(self.hash)
            if self.ingest then self.ingest:resume() end
        end } },
    }
    if self.remote and Store.getRemoteJob(self.hash) then
        buttons[#buttons + 1] = { { text = _("Nhận kết quả nạp ngoài ngay"), callback = function()
            UIManager:close(dialog)
            self:pullRemote()
        end } }
        buttons[#buttons + 1] = { { text = _("Hủy nạp ngoài"), callback = function()
            UIManager:close(dialog)
            UIManager:show(ConfirmBox:new{
                text = _("Ngừng nhận kết quả từ máy chủ nạp ngoài? Các chương chưa nhận sẽ nạp tiếp qua nhà cung cấp API."),
                ok_text = _("Ngừng"),
                ok_callback = function()
                    if not self.remote then return end
                    self.remote:cancel()
                    if self.ingest then self.ingest:kick(1) end
                end,
            })
        end } }
    elseif self.remote and not self.remote:busy() then
        buttons[#buttons + 1] = { { text = _("Nạp ngoài (máy chủ riêng)…"), callback = function()
            UIManager:close(dialog)
            self:startRemote()
        end } }
    end
    buttons[#buttons + 1] = { { text = _("Xóa dữ liệu AI của sách này"), callback = function()
        UIManager:close(dialog)
        UIManager:show(ConfirmBox:new{
            text = _("Xóa tóm tắt, nhân vật và các chi tiết cài cắm đã lưu cho sách này?"),
            ok_text = _("Xóa"),
            ok_callback = function()
                if self.remote then self.remote:cancel() end
                self:deactivate()
                Store.deleteBookData(self.hash)
                self.book = nil
                self.chapters = nil
                self.threads = nil
            end,
        })
    end } }
    dialog = ButtonDialog:new{ title = title, title_align = "center", buttons = buttons }
    UIManager:show(dialog)
end

-- External ingest ("Nạp ngoài") ----------------------------------------------

-- Check the server, say what will be sent, then extract and upload.
function ReadAlong:startRemote()
    local url = Settings:get("remote_url")
    if Remote.baseUrl(url) == "" then
        self:editRemoteServer(nil, function() self:startRemote() end)
        return
    end
    if not self.remote then return end
    local count = #self.remote:pendingChapters()
    if count == 0 then
        self:info(_("Không còn chương nào chờ nạp."), 3)
        return
    end
    if not NetworkMgr:isConnected() then
        self:info(_("Cần kết nối mạng để gửi tới máy chủ nạp ngoài."))
        return
    end
    local wait = InfoMessage:new{ text = _("Đang kiểm tra máy chủ nạp ngoài…") }
    UIManager:show(wait)
    Remote.check(url, nil, function(ok, info)
        UIManager:close(wait)
        if not ok then
            self:info(_("Không dùng được máy chủ nạp ngoài.") .. "\n\n" .. info
                .. "\n\n" .. _("Kiểm tra máy chủ đang chạy và địa chỉ trong Cài đặt → Máy chủ nạp ngoài."))
            return
        end
        if not self.remote then return end
        local engine = Remote.modelName(info)
        local text = string.format(_("Gửi %d chương chưa nạp tới máy chủ %s? Máy chủ nạp bằng %s. Plugin nhận kết quả khi sách đang mở và có mạng; đóng sách thì lần mở sau nhận tiếp."),
            count, Remote.baseUrl(url), engine)
        if not self.book.spoil then
            text = text .. "\n\n" .. _("Cả phần chưa đọc cũng được gửi đi. Plugin vẫn chỉ cho bạn xem những gì đã đọc tới.")
        end
        UIManager:show(ConfirmBox:new{
            text = text,
            ok_text = _("Gửi"),
            ok_callback = function() self:sendRemote(url) end,
        })
    end)
end

function ReadAlong:sendRemote(url)
    if not self.remote then return end
    local wait = InfoMessage:new{ text = _("Đang chuẩn bị và gửi các chương…\n(có thể mất một lúc với sách dài)") }
    UIManager:show(wait)
    self.remote:send(url, function(ok, info)
        UIManager:close(wait)
        if not ok then
            self:info(_("Gửi tới máy chủ nạp ngoài thất bại.") .. "\n\n" .. tostring(info))
        elseif info == 0 then
            self:info(_("Không còn chương nào cần gửi."), 3)
        else
            self:info(string.format(_("Đã gửi %d chương. Kết quả về dần trong lúc bạn đọc; xem tiến độ ở Trạng thái nạp sách."), info))
        end
    end)
end

function ReadAlong:pullRemote()
    if not self.remote then return end
    self.remote:poll(function(ok, info)
        if ok == nil then
            self:toast(info)
        elseif not ok then
            self:info(tostring(info))
        elseif info == 0 then
            self:toast(_("Chưa có kết quả mới."))
        else
            self:toast(string.format(_("Đang nhận %d chương từ máy chủ."), info))
        end
    end)
end

-- Server address and token. after_save runs once the settings are saved.
function ReadAlong:editRemoteServer(touchmenu_instance, after_save)
    local dialog
    dialog = MultiInputDialog:new{
        title = _("Máy chủ nạp ngoài"),
        fields = {
            { description = _("Địa chỉ máy chủ (in ra khi máy chủ khởi động)"), text = Settings:get("remote_url"),
              hint = "http://192.168.1.5:8787" },
            { description = _("Mã truy cập (--token của máy chủ, để trống nếu không đặt)"),
              text = Settings:get("remote_token"), hint = "" },
        },
        buttons = { {
            { text = _("Hủy"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Thử"), callback = function()
                local fields = dialog:getFields()
                Remote.check(fields[1], RaUtil.trim(fields[2]), function(ok, info)
                    if ok then
                        self:info(_("Kết nối tốt. Máy chủ nạp bằng ") .. Remote.modelName(info), 4)
                    else
                        self:info(_("Không kết nối được.") .. "\n\n" .. info)
                    end
                end)
            end },
            { text = _("Lưu"), is_enter_default = true, callback = function()
                local fields = dialog:getFields()
                Settings:set("remote_url", Remote.baseUrl(fields[1]))
                Settings:set("remote_token", RaUtil.trim(fields[2]))
                UIManager:close(dialog)
                if touchmenu_instance then touchmenu_instance:updateItems() end
                if after_save and Remote.baseUrl(fields[1]) ~= "" then after_save() end
            end },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- Menu ----------------------------------------------------------------------

function ReadAlong:settingsMenu()
    local function toggle(text, key)
        return {
            text = text,
            checked_func = function() return Settings:get(key) == true end,
            callback = function() Settings:set(key, not Settings:get(key)) end,
        }
    end
    return {
        {
            text_func = function() return _("Chọn nhà cung cấp: ") .. Settings:providerName() end,
            sub_item_table_func = function() return self:providerMenu() end,
        },
        {
            text_func = function()
                local model = Settings:get("model")
                return _("Địa chỉ, model, API key") .. (model ~= "" and (": " .. model) or "")
            end,
            keep_menu_open = true,
            callback = function(touchmenu_instance) self:editProvider(touchmenu_instance) end,
        },
        {
            text = _("Chọn model từ danh sách"),
            keep_menu_open = true,
            callback = function(touchmenu_instance) self:pickProviderModel(touchmenu_instance) end,
        },
        {
            text = _("Thử kết nối"),
            keep_menu_open = true,
            callback = function() self:testConnection() end,
            separator = true,
        },
        {
            text_func = function()
                return string.format(_("Số request mỗi phút: %s"), tostring(Settings:get("rpm")))
            end,
            keep_menu_open = true,
            callback = function(tm) self:editNumber(_("Số request tối đa mỗi phút"), "rpm", tm, 1, 60) end,
        },
        {
            text_func = function()
                return string.format(_("Nhắc lại ngắn sau: %s giờ nghỉ"), tostring(Settings:get("short_gap_h")))
            end,
            keep_menu_open = true,
            callback = function(tm) self:editNumber(_("Số giờ nghỉ để nhắc lại chương đang đọc"), "short_gap_h", tm, 0, 720) end,
        },
        {
            text_func = function()
                return string.format(_("Nhắc lại đầy đủ sau: %s giờ nghỉ"), tostring(Settings:get("long_gap_h")))
            end,
            keep_menu_open = true,
            callback = function(tm) self:editNumber(_("Số giờ nghỉ để nhắc lại cả các chương trước"), "long_gap_h", tm, 0, 8760) end,
        },
        {
            text_func = function()
                local names = { vi = "Tiếng Việt", en = "English" }
                local choice = Settings:get("ui_language")
                return string.format(_("Ngôn ngữ giao diện (Language): %s"),
                    names[choice] or string.format(_("theo KOReader (%s)"), names[I18n.language()]))
            end,
            sub_item_table_func = function() return self:languageMenu() end,
        },
        {
            text_func = function()
                return _("Ngôn ngữ trả lời: ") .. tostring(Settings:get("language"))
            end,
            keep_menu_open = true,
            callback = function(tm) self:editText(_("AI trả lời bằng ngôn ngữ nào?"), "language", tm) end,
            help_text = _("Chưa đặt thì AI trả lời theo ngôn ngữ giao diện."),
        },
        {
            text_func = function()
                return string.format(_("Giá token vào/ra: %s / %s USD mỗi triệu"),
                    tostring(Settings:get("price_in")), tostring(Settings:get("price_out")))
            end,
            keep_menu_open = true,
            callback = function(tm)
                self:editNumber(_("Giá token đầu vào (USD mỗi triệu token)"), "price_in", tm, 0, 1000)
            end,
            hold_callback = function(tm)
                self:editNumber(_("Giá token đầu ra (USD mỗi triệu token)"), "price_out", tm, 0, 1000)
            end,
            help_text = _("Chạm để sửa giá đầu vào, giữ để sửa giá đầu ra."),
            separator = true,
        },
        {
            text_func = function()
                local url = Settings:get("remote_url")
                return _("Máy chủ nạp ngoài") .. (url ~= "" and (": " .. url) or "")
            end,
            keep_menu_open = true,
            callback = function(tm) self:editRemoteServer(tm) end,
            help_text = _("Máy chủ riêng (server/readalong_server.py) nạp sách bằng Claude Code, Codex hoặc API. Dùng nút Nạp ngoài trong Trạng thái nạp sách."),
        },
        {
            text_func = function()
                local model = Settings:get("remote_model")
                return _("Model nạp ngoài: ") .. (model ~= "" and model or _("mặc định của máy chủ"))
            end,
            keep_menu_open = true,
            callback = function(tm) self:pickRemoteModel(tm) end,
            separator = true,
        },
        toggle(_("Tự nhắc lại khi quay lại đọc"), "auto_brief"),
        toggle(_("Báo khi trang có cài cắm hoặc giải đáp"), "notify_threads"),
        toggle(_("Hỏi khi mở sách mới"), "ask_new_book"),
        toggle(_("Yêu cầu model trả JSON (response_format)"), "json_mode"),
        toggle(_("Gọi mạng trong tiến trình con (không đơ màn hình)"), "use_subprocess"),
    }
end

function ReadAlong:buildMenu()
    if self.unsupported then
        return { {
            text = self.unsupported == "no_text"
                and _("Sách này không có lớp chữ (bản scan hoặc ảnh) nên AI không đọc được")
                or _("Chưa hỗ trợ định dạng này"),
            enabled_func = function() return false end,
        } }
    end
    if not self.db_ok then
        return { {
            text = _("Không mở được cơ sở dữ liệu của plugin"),
            enabled_func = function() return false end,
        } }
    end
    local function active() return self:isActive() end
    return {
        {
            text = _("Nhắc lại đến chỗ đang đọc"),
            enabled_func = active,
            callback = function() self:showBrief("long", nil, false) end,
        },
        {
            text = _("Xem lại bản nhắc lại gần nhất"),
            enabled_func = function() return self.hash ~= nil and self.book ~= nil end,
            callback = function() self:showLastBrief() end,
        },
        {
            text = _("Trên trang này"),
            enabled_func = active,
            callback = function() self:showPageHits() end,
        },
        {
            text = _("Còn bỏ ngỏ"),
            enabled_func = active,
            callback = function() self:showOpenThreads() end,
        },
        {
            text = _("Đã được giải đáp"),
            enabled_func = active,
            callback = function() self:showResolvedThreads() end,
            separator = true,
        },
        {
            text = _("Dùng cho sách này"),
            enabled_func = function() return self.hash ~= nil end,
            checked_func = function() return self.book ~= nil and self.book.enabled end,
            callback = function()
                local enabled = not (self.book and self.book.enabled)
                if enabled and not Settings:isConfigured() then
                    self:info(_("Hãy thiết lập nhà cung cấp AI trong Cài đặt trước."))
                    return
                end
                self:setBookFlags(enabled, self.book and self.book.spoil or false)
            end,
        },
        {
            text = _("Cho phép nói trước nội dung chưa đọc"),
            enabled_func = function() return self.book ~= nil and self.book.enabled end,
            checked_func = function() return self.book ~= nil and self.book.spoil end,
            callback = function()
                local spoil = not self.book.spoil
                self:setBookFlags(true, spoil)
                if spoil and self.active then self:confirmFullIngest() end
            end,
        },
        {
            text_func = function()
                if self.active and self.ingest then return self.ingest:statusText() end
                return _("Trạng thái nạp sách")
            end,
            enabled_func = function() return self.active == true end,
            keep_menu_open = true,
            callback = function() self:ingestDialog() end,
            separator = true,
        },
        {
            text = _("Cài đặt"),
            sub_item_table_func = function() return self:settingsMenu() end,
        },
        {
            text = _("Thống kê sử dụng"),
            keep_menu_open = true,
            callback = function() self:showUsage() end,
        },
    }
end

--[[ KOReader lays out the reader menu from an order table and appends
entries it does not name to the end of their tab. Naming ours first in the
first tab ("navi": table of contents, bookmarks…) puts it one tap away. If the
user has their own reader_menu_order.lua for that tab, theirs wins and the
sorting_hint below still lands the entry in the same tab. ]]
local function placeMenuFirst()
    local ok, order = pcall(require, "ui/elements/reader_menu_order")
    if not ok or type(order) ~= "table" or type(order.navi) ~= "table" then return end
    for _, id in ipairs(order.navi) do
        if id == "readalong" then return end
    end
    table.insert(order.navi, 1, "readalong")
    table.insert(order.navi, 2, "----------------------------")
end

function ReadAlong:addToMainMenu(menu_items)
    placeMenuFirst()
    menu_items.readalong = {
        text_func = function() return _("Đọc cùng AI") end,
        sorting_hint = "navi",
        sub_item_table_func = function() return self:buildMenu() end,
    }
end

return ReadAlong
