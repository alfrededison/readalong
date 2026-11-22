--[[ Builds the "welcome back" brief request from stored data plus the part
of the current chapter that has been read. Everything is filtered by the
reading position before it reaches the model. ]]
local Extractor = require("readalong/extractor")
local Prompts = require("readalong/prompts")
local RaUtil = require("readalong/rautil")
local Settings = require("readalong/settings")
local Store = require("readalong/store")

local Resume = {}

Resume.MAX_READ_BYTES = 30000
Resume.MAX_PREVIOUS_BYTES = 12000

--[[ plugin: the main plugin object. mode: "short" | "long".
Returns messages, info { missing = n } or nil when there is nothing to recap. ]]
function Resume.build(plugin, mode, gap_seconds)
    local book = plugin.book
    local position = plugin:getPosition()
    local chapters = Store.getChapters(book.hash)
    local current
    for _, ch in ipairs(chapters) do
        if ch.idx == position.idx then current = ch break end
    end
    if not current then return nil end

    local doc = plugin.ui.document
    local here
    pcall(function() here = doc:getXPointer() end)
    local read_text = Extractor.textBetween(doc, current.start_xp, here)
    if #read_text > Resume.MAX_READ_BYTES then
        -- Keep the opening and the most recent pages.
        read_text = RaUtil.truncate(read_text, 6000, "\n[…]\n")
            .. RaUtil.tail(read_text, Resume.MAX_READ_BYTES - 6000)
    end

    local previous, missing = {}, 0
    for _, ch in ipairs(chapters) do
        if ch.idx < position.idx then
            if ch.status == "done" then
                if ch.summary ~= "" then
                    previous[#previous + 1] = { title = ch.title, summary = ch.summary }
                end
            else
                missing = missing + 1
            end
        end
    end
    if #RaUtil.trim(read_text) < 200 and #previous == 0 then
        return nil
    end
    -- Budget: recent chapters in full, older ones shortened.
    local budget = Resume.MAX_PREVIOUS_BYTES
    for i = #previous, 1, -1 do
        local p = previous[i]
        if budget <= 0 then
            p.summary = RaUtil.truncate(p.summary, 200)
        elseif #p.summary > budget then
            p.summary = RaUtil.truncate(p.summary, math.max(200, budget))
        end
        budget = budget - #p.summary
    end

    local entities = {}
    for _, e in ipairs(Store.getEntities(book.hash, position.idx, 12)) do
        entities[#entities + 1] = { name = e.name, note = e.notes[#e.notes].note }
    end

    local open_threads = {}
    for _, t in ipairs(Store.getThreads(book.hash)) do
        local still_open = t.status == "open" or t.payoff_pos > position.pos
        if t.setup_pos <= position.pos and still_open then
            open_threads[#open_threads + 1] = t.setup_text
        end
    end
    while #open_threads > 8 do table.remove(open_threads, 1) end

    local ahead
    if book.spoil and current.status == "done" then
        ahead = current.summary
    end

    local messages = Prompts.resume{
        mode = mode,
        book_title = book.title,
        chapter_title = current.title,
        read_text = read_text,
        previous = previous,
        entities = entities,
        open_threads = open_threads,
        ahead = ahead,
        gap_text = gap_seconds and RaUtil.formatDuration(gap_seconds) or "một thời gian",
        language = Settings:get("language"),
    }
    return messages, { missing = missing, pos = position.pos }
end

return Resume
