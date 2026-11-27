-- Test suite for readalong.koplugin, run under LuaJIT with KOReader stubbed.
package.path = PLUGIN .. "/?.lua;" .. TESTDIR .. "/?.lua;" .. package.path
dofile(TESTDIR .. "/stubs.lua")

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

-- 1b. Stray-script detection
do
    local vi_src = "Aomame nghe bản Sinfonietta của Janáček trong taxi."
    local runs = RaUtil.strayRuns("Bản nhạc gợi起 cho Aomame, dàn nhạc管 vang lên.", vi_src)
    eq(#runs, 2, "two leaked Han runs in a Vietnamese answer")
    eq(runs[1].text, "起", "first leaked run")
    eq(RaUtil.stripStray("Bản nhạc gợi起 cho Aomame.", vi_src), "Bản nhạc gợi cho Aomame.", "leak stripped")
    eq(#RaUtil.strayRuns("Nàng nghe “Sinfonietta” của Janáček.", vi_src), 0, "Latin terms never flagged")
    eq(#RaUtil.strayRuns("Nhân vật “青豆” ngồi trên taxi.", "青豆坐在出租车里。"), 0,
       "Han name quoted from a Chinese book is kept")
    eq(#RaUtil.strayRuns("Cô ấy nói привет rồi đi.", vi_src), 1, "Cyrillic leak flagged")
    eq(#RaUtil.strayRuns("青豆はタクシーで「Sinfonietta」を聴いた。", "Aomame listened to the Sinfonietta."), 0,
       "Japanese answer about an English book: main script is not stray")
    eq(#RaUtil.strayRuns("", vi_src), 0, "empty text")
    -- Main script comes from the whole answer, not a Latin-heavy field.
    local ru_src = "Раскольников вышел на улицу. Raskolnikov"
    eq(#RaUtil.strayRuns("与Raskolnikov的对话", ru_src, "cjk"), 0, "short Latin-heavy field in a Chinese answer")
    eq(RaUtil.mainScript("ab 你好"), RaUtil.mainScript("你好 ab"), "ties resolved the same way")
    -- Inflected quotes from the book's own script are accepted by stem.
    eq(#RaUtil.strayRuns("拉斯柯尔尼科夫（Раскольникова）离开了。", ru_src, "cjk"), 0, "Cyrillic name with a case ending")
    eq(#RaUtil.strayRuns("他说привет。", ru_src, "cjk"), 1, "Cyrillic word not in the book still flagged")
    -- Leftovers are cleaned up.
    eq(RaUtil.stripStray("Nàng gặp Alice (拉斯) ở ga , rồi đi.", vi_src), "Nàng gặp Alice ở ga, rồi đi.",
       "empty brackets and spaces removed")
    -- Greek notation and Korean hanja are not leaks.
    eq(#RaUtil.strayRuns("Hạt chứa β-carotene, kích thước 5 μm.", vi_src), 0, "Greek notation ignored")
    eq(#RaUtil.strayRuns("그는 學校에 갔다.", "He went to school."), 0, "hanja inside Korean")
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
    -- The readalong server's late failure: a 200 whose body is an error.
    local late = Provider.parse(raw{ code = 200, body = '  {"error":{"message":"claude: usage limit","type":"rate"}}' })
    check(late.kind == "rate" and late.message == "claude: usage limit" and late.code == nil, "parse late rate")
    eq(Provider.parse(raw{ code = 200, body = '{"error":{"message":"x","type":"auth"}}' }).kind, "auth", "parse late auth")
    eq(Provider.parse(raw{ code = 200, body = '{"error":{"message":"x","type":"error"}}' }).kind, "transient", "parse late error")
    eq(Provider.parse(raw{ code = 200, body = '{"error":"upstream down"}' }).kind, "transient", "parse 200 error string")
    local ml = Provider.parseModels(raw{ code = 200, body = '{"data":[{"id":"b"},{"id":"a"},{"id":"b"},{"x":1}]}' })
    check(ml.ok and #ml.ids == 2 and ml.ids[1] == "b" and ml.ids[2] == "a", "models: order kept, duplicates dropped")
    eq(Provider.parseModels(raw{ code = 401, body = '{"error":{"message":"bad key"}}' }).kind, "auth", "models: 401")
    eq(Provider.parseModels(raw{ code = 200, body = '{"data":[]}' }).kind, "bad_response", "models: empty list")
    eq(Provider.parseModels(raw{ network_error = "x" }).kind, "network", "models: no network")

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

    settings_data = { preset = "gemini", api_key = "g-key", api_keys = { openrouter = "or-key" } }
    Settings:applyPreset("openrouter")
    eq(settings_data.api_key, "or-key", "switching preset loads its stored key")
    Settings:applyPreset("deepseek")
    eq(settings_data.api_key, "", "preset without a stored key starts empty")
    Settings:applyPreset("gemini")
    eq(settings_data.api_key, "g-key", "switching back restores the earlier key")

    -- Each provider keeps its address and model too.
    settings_data = { preset = "openrouter", base_url = "https://openrouter.ai/api/v1", model = "x/y:free", api_key = "k" }
    Settings:applyPreset("ollama")
    settings_data.base_url = "http://10.0.0.5:11434/v1"
    Settings:applyPreset("openrouter")
    eq(settings_data.model, "x/y:free", "switching back restores the picked model")
    Settings:applyPreset("ollama")
    eq(settings_data.base_url, "http://10.0.0.5:11434/v1", "an edited address is kept per provider")
    Settings:applyPreset("deepseek")
    eq(settings_data.model, "deepseek-chat", "a provider never used starts from its defaults")

    -- The one custom provider of earlier versions becomes the first of the list.
    settings_data = { preset = "custom", base_url = "http://srv/v1", model = "claude:haiku", api_key = "t" }
    local customs = Settings:customProviders()
    check(#customs == 1 and customs[1].id == "custom", "custom: earlier custom provider listed")
    eq(Settings:providerName(), "Tùy chỉnh", "custom: its name")
    check(Settings:isConfigured(), "custom: configured without a key")
    settings_data = { preset = "gemini" }
    eq(#Settings:customProviders(), 0, "custom: none unless one was used")

    -- Add, switch, edit while inactive, delete.
    settings_data = { preset = "custom", base_url = "http://srv/v1", model = "claude:haiku", api_key = "t" }
    local id2 = Settings:saveCustomProvider(nil, { name = "Phòng làm việc", base_url = "http://office/v1",
                                                  model = "codex:gpt-6-luna", api_key = "o" })
    eq(id2, "custom-2", "custom: new id")
    eq(settings_data.preset, id2, "custom: a new provider becomes active")
    eq(Settings:providerName(), "Phòng làm việc", "custom: named")
    eq(settings_data.base_url, "http://office/v1", "custom: its address is in use")
    Settings:applyPreset("custom")
    eq(settings_data.base_url, "http://srv/v1", "custom: the first one kept its address")
    eq(settings_data.api_key, "t", "custom: and its key")
    Settings:saveCustomProvider(id2, { name = "Văn phòng", base_url = "http://office2/v1", model = "claude:opus", api_key = "o2" })
    eq(settings_data.preset, "custom", "custom: editing another provider does not switch")
    eq(settings_data.base_url, "http://srv/v1", "custom: nor touch the active one")
    local f2 = Settings:customFields(id2)
    check(f2.name == "Văn phòng" and f2.base_url == "http://office2/v1" and f2.model == "claude:opus"
          and f2.api_key == "o2", "custom: edited fields stored")
    Settings:applyPreset(id2)
    eq(settings_data.model, "claude:opus", "custom: switching loads the edited model")
    Settings:deleteCustomProvider(id2)
    eq(settings_data.preset, "gemini", "custom: deleting the active one falls back to the first preset")
    eq(#Settings:customProviders(), 1, "custom: deleted from the list")
    eq(settings_data.api_keys[id2], nil, "custom: its key is gone")
    eq(Settings:saveCustomProvider(nil, { name = "", base_url = "", model = "", api_key = "" }), "custom-2",
       "custom: a free id is reused")
    eq(Settings:providerName(), "Tùy chỉnh 2", "custom: unnamed one gets a default name")
    Settings:saveCustomProvider("custom-2", { name = "", base_url = "http://x/v1", model = "m", api_key = "" })
    eq(Settings:providerName(), "Tùy chỉnh 2", "custom: an emptied name keeps the old one")
    Settings:saveCustomProvider("custom-2", { name = "Nhà", base_url = "http://x/v1", model = "m", api_key = "" })
    Settings:saveCustomProvider("custom-2", { name = "", base_url = "http://x/v1", model = "m", api_key = "" })
    eq(Settings:providerName(), "Nhà", "custom: and keeps a chosen one")

    -- Deleting a provider that is not in use leaves the active one alone.
    settings_data = { preset = "custom", base_url = "http://srv/v1", model = "a", api_key = "t" }
    local inactive = Settings:saveCustomProvider(nil, { name = "B", base_url = "http://b/v1", model = "b", api_key = "kb" })
    Settings:applyPreset("custom")
    Settings:deleteCustomProvider(inactive)
    check(settings_data.preset == "custom" and settings_data.base_url == "http://srv/v1" and settings_data.api_key == "t",
          "custom: deleting another provider keeps the active one")
    check(settings_data.provider_state[inactive] == nil and settings_data.api_keys[inactive] == nil,
          "custom: its stored address, model and key are gone")
    local reused = Settings:saveCustomProvider(nil, { name = "C", base_url = "http://c/v1", model = "c", api_key = "" })
    eq(reused, inactive, "custom: the freed id is reused")
    eq(settings_data.api_key, "", "custom: without the deleted provider's key")

    -- The old custom provider, once deleted, stays deleted.
    settings_data = { preset = "gemini", api_keys = { custom = "" } }
    eq(#Settings:customProviders(), 1, "custom: an old custom provider with an empty key is listed")
    Settings:deleteCustomProvider("custom")
    eq(#Settings:customProviders(), 0, "custom: deleted")
    settings_data.api_keys = { custom = "late" }
    eq(#Settings:customProviders(), 0, "custom: not brought back by a key left over")

    -- Only what the user changed is stored: new preset defaults still arrive.
    settings_data = {} -- a fresh install: Gemini with its defaults
    Settings:applyPreset("deepseek")
    eq(settings_data.provider_state.gemini, nil, "state: an untouched provider stores nothing")
    -- A later version changes Gemini's default while the reader uses DeepSeek.
    local gemini = Settings:getPreset("gemini")
    local old_default = gemini.model
    gemini.model = "gemini-new-default"
    Settings:applyPreset("gemini")
    eq(settings_data.model, "gemini-new-default", "state: a new default model reaches an untouched provider")
    eq(settings_data.provider_state.deepseek, nil, "state: nor does one only switched through store anything")
    settings_data.model = "my-pick"
    Settings:applyPreset("deepseek")
    gemini.model = "gemini-newer-default"
    Settings:applyPreset("gemini")
    eq(settings_data.model, "my-pick", "state: a picked model is kept over a new default")
    eq(settings_data.provider_state.gemini.base_url, nil, "state: only the changed field is stored")
    gemini.model = old_default

    -- Keys from keys.env while a custom provider is active.
    local env2 = os.tmpname()
    local fe = io.open(env2, "w")
    fe:write("GEMINI_API_KEY=g9\n")
    fe:close()
    settings_data = { preset = "custom", base_url = "http://srv/v1", model = "a", api_key = "t" }
    Settings:importKeys(env2)
    check(settings_data.api_key == "t" and settings_data.api_keys.gemini == "g9" and settings_data.base_url == "http://srv/v1",
          "importKeys: an active custom provider keeps its key and address")

    local env_path = os.tmpname()
    local f = io.open(env_path, "w")
    f:write('# keys\nGEMINI_API_KEY="g-new"\nexport OPENROUTER_API_KEY=or-new\nOTHER_SECRET=x\nDEEPSEEK_API_KEY=\n')
    f:close()
    settings_data = { preset = "gemini", api_key = "g-old", api_keys = { deepseek = "ds-old" } }
    eq(Settings:importKeys(env_path), 2, "importKeys: counts known non-empty keys")
    eq(settings_data.api_key, "g-new", "importKeys: active preset gets its new key")
    eq(settings_data.api_keys.openrouter, "or-new", "importKeys: export prefix accepted")
    eq(settings_data.api_keys.deepseek, "ds-old", "importKeys: empty value keeps the stored key")
    check(io.open(env_path, "r") == nil, "importKeys: file deleted after import")
    eq(Settings:importKeys(env_path), 0, "importKeys: no file, nothing imported")

    -- BOM, CRLF and comments, on a file that cannot be deleted.
    f = io.open(env_path, "w")
    f:write("\239\187\191GEMINI_API_KEY=g2 # mine\r\nOPENROUTER_API_KEY='or-2'\r\n")
    f:close()
    local real_remove = os.remove
    os.remove = function() return nil, "read-only" end
    settings_data = { preset = "openrouter", api_key = "" }
    local n, err = Settings:importKeys(env_path)
    eq(n, 2, "importKeys: BOM and CRLF")
    eq(err, "read-only", "importKeys: delete failure reported")
    eq(settings_data.api_keys.gemini, "g2", "importKeys: trailing comment dropped")
    eq(settings_data.api_key, "or-2", "importKeys: quoted value")
    settings_data.api_key = "edited-in-menu"
    eq(Settings:importKeys(env_path), 0, "importKeys: undeletable file not imported twice")
    eq(settings_data.api_key, "edited-in-menu", "importKeys: menu edit kept")
    f = io.open(env_path, "a")
    f:write("OPENROUTER_API_KEY=or-3\n")
    f:close()
    eq(Settings:importKeys(env_path), 3, "importKeys: changed file imported again")
    os.remove = real_remove
    eq(Settings:importKeys(env_path), 0, "importKeys: unchanged file deleted once deletable")
    eq(settings_data.keys_env_sum, nil, "importKeys: checksum cleared after the delete")
    f = io.open(env_path, "w")
    f:write("GEMINI_API_KEY=g2 # mine\r\nOPENROUTER_API_KEY='or-2'\r\nOPENROUTER_API_KEY=or-3\n")
    f:close()
    eq(Settings:importKeys(env_path), 3, "importKeys: same file installed again is imported")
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

-- 6c1. Leaked foreign characters: one retry naming them; leftovers are stripped.
Store.saveChapterResult(HASH, 3, "pending", "")
requests = {}
responses = {
    chat{ summary = "Chìa khóa gợi起 nhiều điều.", entities = { { name = "Chìa khóa", kind = "other", note = "Mở rương管." } },
          setups = {}, payoffs = {} },
    chat{ summary = "Chìa khóa vẫn gợi起 nhiều điều.", entities = {}, setups = {}, payoffs = {} },
}
ingest:kick(0)
runUntil(clock + 3600)
eq(#requests, 2, "stray characters trigger one retry")
check(requests[2].messages[2].content:find("“起”", 1, true) ~= nil, "retry prompt names the leaked run")
eq(Store.getChapters(HASH)[3].summary, "Chìa khóa vẫn gợi nhiều điều.", "leak stripped after the retry")

-- A "script" retry that breaks the JSON: the first answer is kept, cleaned.
Store.saveChapterResult(HASH, 3, "pending", "")
requests = {}
responses = {
    chat{ summary = "Chìa khóa gợi起 nhiều điều.", entities = { { name = "Chìa khóa", kind = "other", note = "Mở rương." } },
          setups = {}, payoffs = {} },
    chat("Xin lỗi, tôi không trả JSON được."),
}
ingest:kick(0)
runUntil(clock + 3600)
eq(#requests, 2, "one script retry")
eq(Store.getChapters(HASH)[3].summary, "Chìa khóa gợi nhiều điều.", "first answer kept and cleaned")
local key_ent
for _, e in ipairs(Store.getEntities(HASH, 3)) do if e.name == "Chìa khóa" then key_ent = e end end
check(key_ent ~= nil, "entities of the first answer kept")

-- 6c2. A 503 "high demand" is reported as overload, not as a rate limit.
Store.saveChapterResult(HASH, 3, "pending", "")
requests = {}
responses = {
    { code = 503, body = '[{"error":{"code":503,"message":"This model is currently experiencing high demand."}}]' },
    chat{ summary = "Ổn rồi.", entities = {}, setups = {}, payoffs = {} },
}
ingest:resume()
runUntil(clock + 5)
eq(ingest.state, "busy", "503 gives busy state")
check(ingest:statusText():find("quá tải", 1, true) ~= nil, "status says overloaded")
check(ingest:statusText():find("HTTP 503", 1, true) ~= nil, "status shows the HTTP code")
check(ingest:statusText():find("giới hạn tốc độ", 1, true) == nil, "status does not claim a rate limit")
runUntil(clock + 3600)
eq(Store.getChapters(HASH)[3].status, "done", "ch3 done after the overload clears")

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

-- 6g2. A long chapter interrupted mid-way resumes after its last finished part.
Store.saveChapterResult(HASH, 1, "pending", "")
requests = {}
responses = {
    chat{ summary = "P1", entities = {}, setups = {}, payoffs = {} },
    { code = 503, body = '{"error":{"message":"high demand"}}' },
}
ingest:close()
ingest = Ingest:new(plugin)
ingest:kick(0)
runUntil(clock + 20)
eq(#requests, 2, "part 1 sent, part 2 hit the overload")
eq(ingest.state, "busy", "waiting out the overload")
check(ingest:statusText():find("xong 1/", 1, true) ~= nil, "status shows part progress")
local partial = Store.getPartial(HASH, 1)
check(partial and partial.done == 1 and partial.parts > 1, "finished part saved")
local n_parts = partial.parts
-- KOReader closes; a new session picks the chapter up again.
ingest:close()
requests = {}
responses = {}
for i = 1, 12 do
    responses[i] = chat{ summary = "Q" .. i, entities = {}, setups = {}, payoffs = {} }
end
ingest = Ingest:new(plugin)
ingest:kick(0)
runUntil(clock + 3600)
eq(#requests, n_parts - 1, "only the unfinished parts are re-sent")
check(requests[1].messages[2].content:find("đoạn 2/", 1, true) ~= nil, "resumes at part 2")
chs = Store.getChapters(HASH)
eq(chs[1].status, "done", "interrupted chapter finished")
eq(chs[1].summary:sub(1, 8), "P1\n\nQ1", "earlier part summary kept")
eq(Store.getPartial(HASH, 1), nil, "partial cleared when the chapter is done")

-- A chapter split differently (setting changed) starts over instead.
Store.saveChapterResult(HASH, 1, "pending", "")
Store.savePartial(HASH, 1, { done = 1, parts = n_parts, bytes = 1, max_bytes = 1200, summaries = { "OLD" } })
ingest:close()
requests = {}
responses = {}
for i = 1, 12 do
    responses[i] = chat{ summary = "R" .. i, entities = {}, setups = {}, payoffs = {} }
end
ingest = Ingest:new(plugin)
ingest:kick(0)
runUntil(clock + 3600)
eq(#requests, n_parts, "mismatched progress ignored")
eq(Store.getChapters(HASH)[1].summary:find("OLD", 1, true), nil, "stale summary dropped")

-- A chapter that fails mid-way keeps its progress, so "retry failed" resumes.
Store.saveChapterResult(HASH, 1, "pending", "")
Store.savePartial(HASH, 1, nil)
requests = {}
responses = {
    chat{ summary = "F1", entities = {}, setups = {}, payoffs = {} },
    { code = 400, body = '{"error":{"message":"bad"}}' },
    { code = 400, body = '{"error":{"message":"bad"}}' },
    { code = 400, body = '{"error":{"message":"bad"}}' },
}
ingest:kick(0)
runUntil(clock + 3600)
eq(Store.getChapters(HASH)[1].status, "failed", "chapter failed after max attempts")
eq((Store.getPartial(HASH, 1) or {}).done, 1, "failed chapter keeps its part progress")
Store.resetFailed(HASH)
requests = {}
responses = {}
for i = 1, 12 do
    responses[i] = chat{ summary = "G" .. i, entities = {}, setups = {}, payoffs = {} }
end
ingest:kick(0)
runUntil(clock + 3600)
eq(#requests, n_parts - 1, "retry after failure resumes at the failed part")
eq(Store.getChapters(HASH)[1].summary:sub(1, 8), "F1\n\nG1", "summary of the part before the failure kept")
eq(Store.getPartial(HASH, 1), nil, "partial cleared once done")

-- 6g3. A v1 database (no chapters.partial) is upgraded in place.
do
    local conn = SQ3.open("x")
    conn:exec("ALTER TABLE chapters DROP COLUMN partial")
    conn:close()
    Store.init()
    Store.savePartial(HASH, 2, { done = 1, parts = 2, bytes = 5, max_bytes = 9, summaries = { "x" } })
    eq(Store.getPartial(HASH, 2).done, 1, "partial column added to an old database")
    Store.savePartial(HASH, 2, nil)
    Store.init()
    eq(Store.getPartial(HASH, 2), nil, "init is idempotent")
end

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

-- 6i. The same name with and without quotes is one entity.
do
    local QH = "quotebook"
    eq(RaUtil.stripQuotes(' “Nhộng không khí” '), "Nhộng không khí", "stripQuotes: curly quotes")
    eq(RaUtil.stripQuotes('"Sinfonietta"'), "Sinfonietta", "stripQuotes: straight quotes")
    eq(RaUtil.stripQuotes("Tiếng Việt"), "Tiếng Việt", "stripQuotes: Vietnamese letters untouched")
    local text = "Tengo đọc Nhộng không khí."
    Ingest.storePart(QH, 1, text, nil, { summary = "s", entities = {
        { name = "“Nhộng không khí”", kind = "concept", note = "Bản thảo của Fukaeri." } } }, function() end)
    Ingest.storePart(QH, 2, text, nil, { summary = "s", entities = {
        { name = "Nhộng không khí", kind = "concept", note = "Tengo nhận viết lại." },
        { name = "“ ”", kind = "other", note = "rỗng" } } }, function() end)
    local ents = Store.getEntities(QH, 9)
    eq(#ents, 1, "quoted and plain name stored as one entity; empty name dropped")
    eq(ents[1].name, "Nhộng không khí", "stored without quotes")
    eq(#ents[1].notes, 2, "both notes kept")
    -- Older data stored both spellings: merged when read, notes in book order.
    Store.addEntityNote(QH, "“Người Tí Hon”", "concept", 3, "Fukaeri nói họ có thật.")
    Store.addEntityNote(QH, "Người Tí Hon", "concept", 1, "Xuất hiện trong bản thảo.")
    ents = Store.getEntities(QH, 9)
    eq(#ents, 2, "older split entity merged on read")
    eq(ents[1].name, "Người Tí Hon", "merged entity named without quotes")
    eq(ents[1].notes[1].note, "Xuất hiện trong bản thảo.", "merged notes in chapter order")
    eq(ents[1].last_seen, 3, "last seen from the merged notes")
    local early
    for _, e in ipairs(Store.getEntities(QH, 2)) do
        if e.name == "Người Tí Hon" then early = e end
    end
    eq(early and #early.notes, 1, "merged notes still filtered by position")
    Store.deleteBookData(QH)
end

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
    local shown = installUiStubs()
    -- keys.env next to main.lua is imported when KOReader loads the file.
    local keys_env = PLUGIN .. "/keys.env"
    local f = io.open(keys_env, "w")
    f:write("GEMINI_API_KEY=g-load\n")
    f:close()
    settings_data = { preset = "gemini", api_key = "" }
    local ok, load_err = pcall(dofile, PLUGIN .. "/main.lua")
    os.remove(keys_env)
    check(ok, "main: loads with a keys.env present " .. tostring(load_err))
    eq(settings_data.api_key, "g-load", "main: keys.env imported when main.lua loads")
    check(io.open(keys_env, "r") == nil, "main: keys.env deleted")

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
    local plugin = ReadAlong:new(pluginAttrs(ui))
    check(plugin.db_ok, "main: database opened")
    check(menu_host.plugin == plugin, "main: menu registered")

    -- A key saved in the provider dialog is filed under its preset.
    plugin:editProvider()
    local provider_dialog = shown[#shown]
    eq(provider_dialog.kind, "multiinputdialog", "main: provider dialog shown")
    provider_dialog.getFields = function() return { "http://ollama.test/v1", "m1", " ollama-key " } end
    provider_dialog.buttons[1][2].callback()
    Settings:applyPreset("gemini")
    Settings:applyPreset("ollama")
    eq(settings_data.api_key, "ollama-key", "main: key saved in the dialog survives a preset switch")

    -- The settings menu names the provider; custom ones are added, edited and deleted there.
    local function find(items, prefix)
        for _, it in ipairs(items) do
            local text = it.text_func and it.text_func() or it.text
            if text and text:sub(1, #prefix) == prefix then return it, text end
        end
    end
    local function buttonOf(dialog, text)
        for _, row in ipairs(dialog.buttons or {}) do
            for _, b in ipairs(row) do if b.text == text then return b end end
        end
    end
    local saved_settings = {}
    for k, v in pairs(settings_data) do saved_settings[k] = v end
    local tm = { went_up = 0, updated = 0 }
    function tm:backToUpperMenu() self.went_up = self.went_up + 1 end
    function tm:updateItems() self.updated = self.updated + 1 end
    local entry, label = find(plugin:settingsMenu(), "Chọn nhà cung cấp")
    eq(label, "Chọn nhà cung cấp: Ollama (máy trong nhà)", "main: menu names the provider")
    local items = entry.sub_item_table_func()
    find(items, "Thêm nhà cung cấp tùy chỉnh").callback(tm)
    local add = shown[#shown]
    eq(add.kind, "multiinputdialog", "main: add dialog")
    eq(#add.fields, 4, "main: name, address, model, key")
    eq(buttonOf(add, "Xóa"), nil, "main: nothing to delete yet")
    add.getFields = function() return { " Máy chủ nhà ", "http://10.0.2.2:8787/v1", "claude:sonnet", "tok" } end
    buttonOf(add, "Lưu").callback()
    eq(tm.went_up, 1, "main: back to the settings menu after saving")
    entry, label = find(plugin:settingsMenu(), "Chọn nhà cung cấp")
    eq(label, "Chọn nhà cung cấp: Máy chủ nhà", "main: the new provider is active and named")
    items = entry.sub_item_table_func()
    local home = find(items, "Máy chủ nhà")
    check(home ~= nil and home.radio and home.checked_func(), "main: listed and checked")
    find(items, "Google Gemini").callback(tm)
    eq(Settings:providerName(), "Google Gemini", "main: switching away")
    check(not home.checked_func(), "main: no longer checked")
    home.callback(tm)
    eq(settings_data.base_url, "http://10.0.2.2:8787/v1", "main: switching back restores its address")
    -- Editing a provider that is not in use leaves the JSON mode of the active one alone.
    find(items, "Google Gemini").callback(tm)
    settings_data.json_mode = false
    home.hold_callback(tm)
    shown[#shown].getFields = function() return { "Máy chủ nhà", "http://10.0.2.2:8787/v1", "claude:opus", "tok" } end
    buttonOf(shown[#shown], "Lưu").callback()
    eq(settings_data.json_mode, false, "main: editing an inactive provider keeps json_mode")
    eq(settings_data.preset, "gemini", "main: and does not switch to it")
    home.callback(tm)
    eq(settings_data.model, "claude:opus", "main: the edit is used once switched to")
    settings_data.json_mode = false
    home.hold_callback(tm)
    local edit = shown[#shown]
    eq(edit.fields[1].text, "Máy chủ nhà", "main: edit dialog filled in")
    eq(edit.fields[4].text, "tok", "main: with its key")
    edit.getFields = function() return { "Máy chủ nhà", "http://10.0.2.2:8787/v1", "claude:sonnet", "tok" } end
    buttonOf(edit, "Lưu").callback()
    eq(settings_data.json_mode, true, "main: editing the active provider retries json_mode")
    home.hold_callback(tm)
    edit = shown[#shown]
    buttonOf(edit, "Xóa").callback()
    eq(shown[#shown].kind, "confirmbox", "main: delete asks first")
    shown[#shown].ok_callback()
    eq(tm.went_up, 4, "main: back up after every save or delete")
    eq(find(plugin:settingsMenu(), "Chọn nhà cung cấp") and select(2, find(plugin:settingsMenu(), "Chọn nhà cung cấp")),
       "Chọn nhà cung cấp: Google Gemini", "main: deleting the active one switches to Gemini")
    check(find(find(plugin:settingsMenu(), "Chọn nhà cung cấp").sub_item_table_func(), "Máy chủ nhà") == nil,
          "main: gone from the list")
    for k in pairs(settings_data) do settings_data[k] = nil end
    for k, v in pairs(saved_settings) do settings_data[k] = v end
    settings_data.base_url, settings_data.model, settings_data.api_key = "http://ollama.test/v1", "m1", ""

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

    -- The entry goes first in the reader menu's first tab, once.
    local order = { navi = { "table_of_contents", "bookmarks" }, tools = { "calibre" } }
    package.loaded["ui/elements/reader_menu_order"] = order
    plugin:addToMainMenu({})
    plugin:addToMainMenu({})
    eq(order.navi[1], "readalong", "main: menu entry first in the first tab")
    eq(order.navi[2], "----------------------------", "main: separator after the entry")
    eq(order.navi[3], "table_of_contents", "main: existing entries keep their order")
    eq(#order.navi, 4, "main: entry inserted only once")
    eq(items.readalong.sorting_hint, "navi", "main: falls back to the first tab")
    package.loaded["ui/elements/reader_menu_order"] = nil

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
    -- Spoilers on: a page holding a setup that is answered later gets a toast.
    current_page = 11
    before = #shown
    plugin:afterPageTurn()
    eq(shown[before + 1] and shown[before + 1].kind, "notification", "main: toast on a setup page with spoilers on")
    check(shown[before + 1].text:find("để ngỏ", 1, true) ~= nil, "main: setup toast text")
    current_page = 16
    plugin:onPageUpdate()
    plugin:onCloseDocument()
    check(not plugin.active and plugin.ingest == nil, "main: cleaned up on close")
    runUntil(clock + 600) -- nothing left that could fire on a closed book
    Store.deleteBookData("smokebook")
end

-- 9. Paged books (PDF, DjVu) --------------------------------------------------------------
do
    -- Text boxes as MuPDF returns them: lines of { word = … }.
    local function boxes(text)
        local lines = {}
        for l in (text .. "\n"):gmatch("(.-)\n") do
            local line = {}
            for w in l:gmatch("%S+") do line[#line + 1] = { word = w, x0 = 0, y0 = 0, x1 = 1, y1 = 1 } end
            if #line > 0 then lines[#lines + 1] = line end
        end
        return lines
    end
    local page_texts = {}
    for p = 1, 30 do
        page_texts[p] = string.format("Trang %d. ", p) .. string.rep("Nội dung trang " .. p .. " khá dài. ", 10)
    end
    page_texts[12] = "Rất ngắn."
    page_texts[13] = "Đoạn đầu có từ bị ngắt dis-\ntributed qua dòng.\nCâu bí ẩn nằm ở trang mười ba.\n"
        .. string.rep("Phần còn lại của trang. ", 20)
    local pdoc = {
        file = "/books/sach.pdf",
        getPageCount = function() return 30 end,
        getPageTextBoxes = function(_, p) return boxes(page_texts[p] or "") end,
    }
    local pui = { paging = {}, document = pdoc,
        toc = { fillToc = function() end, toc = {
            { title = "Bìa", page = 1, depth = 1 },
            { title = "Chương 1", page = 3, depth = 1 },
            { title = "1.1", page = 4, depth = 2 },
            { title = "Chương 2", page = 11, depth = 1 },
            { title = "Lỗi", page = 99, depth = 1 },
            { title = "Chương 3", page = 21, depth = 1 },
        } } }
    check(Extractor.isSupported(pui), "paged: pdf supported")
    check(Extractor.isPaged(pui), "paged: detected")
    check(not Extractor.isPaged({ rolling = {}, document = {} }), "paged: epub is not paged")
    eq(Extractor.xpPage("page:12"), 12, "paged: boundary parse")
    eq(Extractor.xpPage("/body/DocFragment[2]"), nil, "paged: xpointer is not a page")
    check(Extractor.hasTextLayer(pdoc), "paged: text layer found")

    local t13 = Extractor.pageText(pdoc, 13)
    check(t13:find("distributed qua", 1, true) ~= nil, "paged: hyphenated word glued back")
    check(t13:find("dis-", 1, true) == nil, "paged: hyphen dropped")

    local text, offsets = Extractor.pagesText(pdoc, 11, 14)
    eq(#offsets, 5, "paged: one offset per page plus end")
    eq(offsets[5], #text + 1, "paged: last offset is the end")
    check(text:find("Rất ngắn.", offsets[2], true) == offsets[2], "paged: offset points at page start")
    check(text:find("Đoạn đầu", offsets[3], true) == offsets[3], "paged: offset of the next page")

    local built = Extractor.buildChapters(pui)
    eq(#built, 4, "paged: chapters from toc (short and out-of-range entries handled)")
    eq(built[2].title, "Chương 1", "paged: chapter title")
    eq(built[2].start_xp, "page:3", "paged: start boundary")
    eq(built[1].end_xp, "page:3", "paged: cover stays out of chapter 1")
    eq(built[2].end_xp, "page:11", "paged: subsection merged into chapter")
    eq(built[4].end_xp, "", "paged: last chapter to the end")
    local ch2 = { start_xp = "page:11", end_xp = "page:21" }
    local ctext, coffs = Extractor.chapterText(pdoc, ch2)
    eq(#coffs, 11, "paged: chapter spans pages 11..20")
    check(ctext:find("Trang 20.", 1, true) and not ctext:find("Trang 21.", 1, true), "paged: chapter stops before next")
    local _, last_offs = Extractor.chapterText(pdoc, { start_xp = "page:21", end_xp = "" })
    eq(#last_offs, 11, "paged: last chapter runs to the last page")

    -- Page 12 is tiny, page 13 holds the quote: the fraction must land on page 13.
    local f = Extractor.locate(ctext, "Câu bí ẩn nằm ở trang mười ba.", coffs)
    check(f and f >= 0.2 and f < 0.3, "paged: quote located by page (" .. tostring(f) .. ")")
    local byte_f = Extractor.locate(ctext, "Câu bí ẩn nằm ở trang mười ba.")
    check(byte_f and byte_f ~= f, "paged: page fraction differs from byte fraction")
    eq(Extractor.locate(ctext, "không có câu này ở đâu hết", coffs), nil, "paged: locate miss")

    -- A quote that opens a page must map back to that page, whatever the
    -- chapter index and length (floating point near page edges).
    local edge_fail = 0
    for n = 2, 60 do
        local offs, parts = {}, {}
        local at = 1
        for k = 1, n do
            offs[k] = at
            local t = "Mởđầu" .. k .. " trang có nội dung riêng.\n\n"
            parts[k] = t
            at = at + #t
        end
        offs[n + 1] = at
        local body = table.concat(parts)
        for k = 1, n do
            local fr = Extractor.locate(body, "Mởđầu" .. k .. " trang có nội dung riêng.", offs)
            for idx = 1, 40, 3 do
                local pos = idx + fr
                if math.floor((pos - idx) * n) ~= k - 1 then edge_fail = edge_fail + 1 end
            end
        end
    end
    eq(edge_fail, 0, "paged: page-start quotes map back to their page")

    -- Hyphenated words are glued back across lines, accented letters too.
    local hdoc = { getPageTextBoxes = function() return boxes(
        "Từ tiế-\nng Việt và Ngư-\nời thứ hai; bộ đi-\nều khiển; Ša-\nšo; giữ well-\nKnown hoa; số 3-\n4 trang") end }
    local ht = Extractor.pageText(hdoc, 1)
    check(ht:find("tiếng Việt", 1, true) ~= nil, "paged: vietnamese hyphen joined")
    check(ht:find("Người thứ", 1, true) ~= nil, "paged: hyphen before lowercase ơ joined")
    check(ht:find("điều khiển", 1, true) ~= nil, "paged: hyphen before lowercase ề joined")
    check(ht:find("Šašo", 1, true) ~= nil, "paged: latin extended-a lowercase joined")
    check(ht:find("well-\nKnown", 1, true) ~= nil, "paged: uppercase next line kept apart")
    check(ht:find("3-\n4", 1, true) ~= nil, "paged: digits kept apart")

    local so_far = Extractor.textReadSoFar(pdoc, ch2, { page = 13 })
    check(so_far:find("Câu bí ẩn", 1, true) and not so_far:find("Trang 14.", 1, true), "paged: read so far stops at current page")
    local est = Extractor.bookBytes(pdoc, built)
    check(est > 5000 and est < 20000, "paged: size estimate (" .. est .. ")")

    -- No TOC: fixed page runs.
    local fb = Extractor.buildChapters({ paging = {}, document = pdoc, toc = { fillToc = function() end, toc = {} } })
    eq(#fb, 2, "paged: fallback chunks")
    eq(fb[2].start_xp, "page:21", "paged: fallback boundary")

    -- Scanned book: supported format, but no text.
    local scan = { getPageCount = function() return 50 end, getPageText = function() error("no text") end }
    check(Extractor.isSupported({ paging = {}, document = scan }), "paged: scan format supported")
    check(not Extractor.hasTextLayer(scan), "paged: scan has no text layer")

    -- main.lua on a PDF.
    local ReadAlong = dofile(PLUGIN .. "/main.lua")
    local shown = {}
    UIManager.show = function(_, w) shown[#shown + 1] = w end
    local current_page = 13
    local events = {}
    local function makeUi(document)
        return {
            paging = {}, document = document, toc = pui.toc,
            menu = { registerToMainMenu = function() end },
            doc_settings = { readSetting = function() return "pdfbook" end },
            doc_props = { display_title = "Sách PDF" },
            link = { addCurrentLocationToStack = function() end },
            getCurrentPage = function() return current_page end,
            handleEvent = function(_, ev) events[#events + 1] = ev end,
        }
    end
    settings_data = { base_url = "http://ollama.test/v1", model = "m1", api_key = "", preset = "ollama",
                      rpm = 60, use_subprocess = false, ask_new_book = true, auto_brief = true,
                      notify_threads = true, short_gap_h = 8, long_gap_h = 72, language = "tiếng Việt" }

    local scan_plugin = ReadAlong:new(pluginAttrs(makeUi(scan)))
    scan_plugin:setupBook()
    eq(scan_plugin.unsupported, "no_text", "paged main: scan flagged")
    check(scan_plugin:buildMenu()[1].text:find("lớp chữ", 1, true) ~= nil, "paged main: scan menu explains why")

    local plugin = ReadAlong:new(pluginAttrs(makeUi(pdoc)))
    plugin:setupBook()
    eq(shown[#shown].kind, "buttondialog", "paged main: asks on a new pdf")
    responses = {}
    for i = 1, 4 do
        responses[i] = chat{ summary = "Tóm tắt " .. i, entities = {},
            setups = i == 3 and { { text = "Câu bí ẩn là gì?", quote = "Câu bí ẩn nằm ở trang mười ba." } } or {},
            payoffs = {} }
    end
    requests = {}
    shown[#shown].buttons[1][1].callback()
    check(plugin.active, "paged main: activated")
    eq(#plugin.chapters, 4, "paged main: chapters")
    local pos = plugin:getPosition()
    eq(pos.idx, 3, "paged main: chapter of page 13")
    eq(pos.frac, 0.2, "paged main: fraction")
    eq(plugin:posToPage(pos.pos), 13, "paged main: round trip")
    runUntil(clock + 600)
    eq(#requests, 4, "paged main: chapters 1..4 ingested (position + 1)")
    check(requests[3].messages[2].content:find("Câu bí ẩn nằm ở trang mười ba.", 1, true) ~= nil,
          "paged main: page text sent")
    eq(#plugin.threads, 1, "paged main: one thread")
    eq(plugin:posToPage(plugin.threads[1].setup_pos), 13, "paged main: setup lands on its page")
    plugin:showPageHits()
    check(shown[#shown].kind == "infomessage", "paged main: open setup alone gives no page hit")
    Store.resolveThread("pdfbook", plugin.threads[1].id, 3.21, "Lời giải ở trang 13.")
    plugin:onChapterIngested()
    plugin:showPageHits()
    eq(shown[#shown].kind, "textviewer", "paged main: payoff on this page")
    shown[#shown].buttons_table[1][1].callback()
    eq(events[#events].arg, 13, "paged main: jump to the setup page")

    local messages = Resume.build(plugin, "long", 4 * 86400)
    local prompt = messages[2].content
    check(prompt:find("Câu bí ẩn nằm ở trang mười ba.", 1, true) ~= nil, "paged main: brief has the current page")
    check(prompt:find("Trang 14.", 1, true) == nil, "paged main: brief has nothing past the current page")
    plugin:confirmFullIngest()
    eq(shown[#shown].kind, "infomessage", "paged main: cost estimate shown")
    plugin:onCloseDocument()
    Store.deleteBookData("pdfbook")
end

-- 10. External ingest ("Nạp ngoài") against a real server with a mock engine ---------------
do
    local shown = installUiStubs()
    local ReadAlong = dofile(PLUGIN .. "/main.lua")
    local Remote = require("readalong/remote")
    local H = "remotebook"
    local base_perform = Provider.perform
    local remote_requests = {}
    local api_calls = 0
    Provider.perform = function(req)
        if req.url:sub(1, #py_remote.base) == py_remote.base
            or req.url:sub(1, #py_remote2.base) == py_remote2.base then
            remote_requests[#remote_requests + 1] = { method = req.method or "POST", url = req.url, body = req.body }
            return py_remote.http(req.method or "POST", req.url, json.encode(req.headers), req.body)
        end
        api_calls = api_calls + 1
        -- The API provider stays rate limited: only the server makes progress.
        return json.encode{ code = 429, body = '{"error":{"message":"slow down"}}' }
    end
    -- Run the server until it has nothing left, jumping its clock over the
    -- pauses it takes after a failure.
    local function serverRun()
        local n = 0
        while true do
            if py_remote.step() then
                n = n + 1
            else
                py_remote.advance(4000)
                if not py_remote.step() then break end
                n = n + 1
            end
        end
        return n
    end
    local function button(dialog, text)
        for _, row in ipairs(dialog.buttons or {}) do
            for _, b in ipairs(row) do
                if b.text == text then return b end
            end
        end
    end

    local function lines(tag, n)
        local out = {}
        for i = 1, n do
            out[i] = string.format("Dòng %d của chương %s kể tiếp chuyện chiếc rương cũ trên gác.", i, tag)
        end
        return table.concat(out, "\n") .. "\n"
    end
    local texts = { x1 = lines("một", 12), x2 = lines("hai", 60), x3 = lines("ba", 12), x4 = "Hết." }
    local order = { x1 = 1, x2 = 2, x3 = 3, x4 = 4, ["end"] = 5 }
    local pages = { x1 = 1, x2 = 5, x3 = 20, x4 = 30 }
    local ui = {
        rolling = {},
        menu = { registerToMainMenu = function() end },
        doc_settings = { readSetting = function() return H end },
        doc_props = { display_title = "Sách nạp ngoài" },
        link = { addCurrentLocationToStack = function() end },
        toc = { fillToc = function() end, toc = {
            { title = "Một", xpointer = "x1", page = 1 }, { title = "Hai", xpointer = "x2", page = 5 },
            { title = "Ba", xpointer = "x3", page = 20 }, { title = "Bốn", xpointer = "x4", page = 30 },
        } },
        document = {
            file = "/books/r.epub",
            getPageCount = function() return 32 end,
            getPageFromXPointer = function(_, xp) return pages[xp] end,
            getTextFromXPointers = function(_, a, b)
                local out = {}
                for i = order[a], order[b] - 1 do out[#out + 1] = texts["x" .. i] end
                return table.concat(out)
            end,
            getXPointer = function() return "x1" end,
            getPageXPointer = function() return "end" end,
            gotoPage = function() end, gotoXPointer = function() end,
            getTextFromPositions = function() return { pos1 = "end" } end,
            compareXPointers = function() return 1 end,
        },
        getCurrentPage = function() return 2 end,
        handleEvent = function() end,
    }
    settings_data = { base_url = "http://api.test/v1", model = "m1", api_key = "", preset = "ollama",
                      rpm = 60, use_subprocess = false, ask_new_book = false, auto_brief = false,
                      notify_threads = false, language = "tiếng Việt", json_mode = true,
                      max_chapter_bytes = 2000, remote_url = "", remote_token = "tok" }

    -- Chapter 1 was ingested locally; chapter 2 stopped after its first part.
    Store.createBook(H, "Sách nạp ngoài", true, false)
    Store.replaceChapters(H, Extractor.buildChapters(ui))
    Store.saveChapterResult(H, 1, "done", "Chương một: Lan thấy cái rương.")
    local client_tid = Store.addThread(H, 1.5, "Trong rương có gì?")
    local parts2 = Extractor.splitText(texts.x2, 2000)
    check(#parts2 >= 3, "remote: chapter 2 needs several parts")
    Store.savePartial(H, 2, { done = 1, parts = #parts2, bytes = #texts.x2, max_bytes = 2000,
                              summaries = { "Phần đầu chương hai." } })

    local plugin = ReadAlong:new(pluginAttrs(ui))
    plugin:setupBook()
    runUntil(clock + 5)
    check(plugin.active, "remote: book active")
    eq(plugin.ingest.state, "quota", "remote: the API provider is stuck on a rate limit")

    -- 10a. No server yet: the button asks for one, then checks it and asks to send.
    settings_data.remote_model = "mock:x"
    plugin:ingestDialog()
    local start = button(shown[#shown], "Nạp ngoài (máy chủ riêng)…")
    check(start ~= nil, "remote: ingest dialog offers external ingest")
    start.callback()
    local server_dialog = shown[#shown]
    eq(server_dialog.kind, "multiinputdialog", "remote: asks for the server first")
    server_dialog.getFields = function() return { py_remote.base .. "/v1/", "tok" } end
    button(server_dialog, "Lưu").callback()
    eq(settings_data.remote_url, py_remote.base, "remote: /v1 and trailing slash dropped")
    runUntil(clock + 2)
    local confirm = shown[#shown]
    eq(confirm.kind, "confirmbox", "remote: confirmation after the health check")
    check(confirm.text:find("Gửi 3 chương", 1, true) ~= nil, "remote: counts pending chapters")
    check(confirm.text:find("mock:x", 1, true) ~= nil, "remote: names the chosen model")
    check(confirm.text:find("phần chưa đọc", 1, true) ~= nil, "remote: warns that unread text is sent")
    confirm.ok_callback()
    -- While chapters are prepared and uploaded, no button restarts the API queue.
    check(plugin.ingest.held, "remote: local queue held during the upload")
    local api_before = api_calls
    plugin.ingest:resume()
    plugin.ingest:kick(0)
    runUntil(clock + 5)
    eq(api_calls, api_before, "remote: nothing sent to the API while uploading")
    check(not plugin.ingest.held, "remote: hold lifted after the upload")
    check(shown[#shown].text:find("Đã gửi 2 chương", 1, true) ~= nil, "remote: tiny chapter kept local, 2 sent")
    local chs = Store.getChapters(H)
    eq(chs[2].status, "remote", "remote: ch2 handed to the server")
    eq(chs[3].status, "remote", "remote: ch3 handed to the server")
    eq(chs[4].status, "done", "remote: tiny ch4 closed locally")
    local job = Store.getRemoteJob(H)
    check(job and job.job_id, "remote: job saved")
    check(plugin.remote:statusText():find("0/2", 1, true) ~= nil, "remote: status line")
    check(plugin.ingest:statusText():find("2 đang nạp ngoài", 1, true) ~= nil, "remote: ingest status counts them")
    eq(plugin.ingest.state, "idle", "remote: local queue has nothing left")

    -- The server runs the chain: chapter 2 resumes at part 2 with the right context.
    local steps = serverRun()
    eq(steps, #parts2 - 1 + 1, "remote: one request per remaining part")
    local p1 = py_remote.prompt(1)
    check(p1:find(string.format("(đoạn 2/%d của chương)", #parts2), 1, true) ~= nil, "remote: resumes at part 2")
    check(p1:find("thread_id " .. client_tid .. ": Trong rương có gì?", 1, true) ~= nil,
          "remote: threads open on the device are in the prompt")
    check(p1:find("Chương một: Lan thấy cái rương.", 1, true) ~= nil, "remote: previous summary in the prompt")
    check(p1:find(parts2[2], 1, true) ~= nil, "remote: part text is KOReader's own")

    -- The plugin pulls and stores the results on its next poll.
    runUntil(clock + 70)
    chs = Store.getChapters(H)
    eq(chs[2].status, "done", "remote: ch2 stored")
    eq(chs[3].status, "done", "remote: ch3 stored")
    check(chs[2].summary:find("^Phần đầu chương hai%.\n\n%[mock%] Hai") ~= nil, "remote: summary keeps the local part")
    local threads = Store.getThreads(H)
    local by_id = {}
    for _, t in ipairs(threads) do by_id[t.id] = t end
    eq(by_id[client_tid].status, "resolved", "remote: payoff for a device thread")
    eq(by_id[client_tid].payoff_pos, 2, "remote: quote not found -> chapter start")
    eq(#threads, 1 + (#parts2 - 1) + 1, "remote: one setup per remote part")
    local job_resolved = 0
    for _, t in ipairs(threads) do
        if t.id ~= client_tid then
            check(t.setup_pos > 2 and t.setup_pos < 4, "remote: setup located in its chapter")
            if t.status == "resolved" then job_resolved = job_resolved + 1 end
        end
    end
    eq(job_resolved, #parts2 - 1, "remote: payoffs for setups the server found map to local threads")
    eq(Store.getRemoteJob(H), nil, "remote: job forgotten once complete")
    eq(py_remote.jobs(), 0, "remote: server job deleted")
    eq(remote_requests[#remote_requests].method, "DELETE", "remote: DELETE sent")
    eq(shown[#shown].text, "Đã nhận xong dữ liệu nạp ngoài.", "remote: completion toast")
    eq(#plugin.threads, #threads, "remote: plugin threads reloaded")

    -- 10b. A chapter that keeps failing on the server comes back failed with its
    -- finished parts saved, so the API can resume it later.
    Store.savePartial(H, 2, nil)
    Store.setChapterStatus(H, 2, "pending")
    Store.setChapterStatus(H, 3, "pending")
    local sent
    plugin.remote:send(settings_data.remote_url, function(ok, n) sent = { ok, n } end)
    runUntil(clock + 5)
    eq(sent and sent[2], 2, "remote: resend")
    local before_calls = py_remote.calls()
    check(py_remote.step(), "remote: first part ok")
    py_remote.fail("error", 3)
    check(py_remote.step(), "remote: first failure")
    check(not py_remote.step(), "remote: the server pauses before trying the part again")
    serverRun()
    eq(py_remote.calls() - before_calls, 1 + 3 + 1, "remote: 3 attempts, then the next chapter")
    plugin:pullRemote()
    runUntil(clock + 5)
    chs = Store.getChapters(H)
    eq(chs[2].status, "failed", "remote: failed chapter")
    eq(chs[3].status, "done", "remote: next chapter still done")
    local partial = Store.getPartial(H, 2)
    eq(partial and partial.done, 1, "remote: finished part saved")
    eq(partial and partial.max_bytes, 2000, "remote: saved with the split size")
    local text2 = Extractor.chapterText(ui.document, chs[2])
    check(Ingest.savedPartial(H, 2, text2, Extractor.splitText(text2, 2000), 2000) ~= nil,
          "remote: the local queue accepts the saved parts")

    -- 10c. Rate limit on the server, then the user cancels.
    Store.setChapterStatus(H, 3, "pending")
    plugin.remote:send(settings_data.remote_url, function() end)
    runUntil(clock + 5)
    py_remote.fail("rate", 1)
    py_remote.step()
    plugin:pullRemote()
    runUntil(clock + 5)
    check(plugin.remote:statusText(true):find("hết hạn mức", 1, true) ~= nil, "remote: server quota shown")
    check(plugin.remote:statusText(true):find("[mock] rate", 1, true) ~= nil, "remote: server message shown")
    -- Asking again while results are still being fetched or stored says so.
    plugin.remote.poll_job = { cancel = function() end }
    local before_note = #shown
    plugin:pullRemote()
    eq(shown[before_note + 1] and shown[before_note + 1].text, "Đang nhận kết quả, đợi một chút.",
       "remote: busy pull gives feedback")
    plugin.remote.poll_job = nil
    plugin.remote.state = "applying"
    plugin:pullRemote()
    eq(shown[#shown].text, "Đang nhận kết quả, đợi một chút.", "remote: pull while storing gives feedback")
    plugin.remote.state = "idle"
    plugin:ingestDialog()
    button(shown[#shown], "Hủy nạp ngoài").callback()
    shown[#shown].ok_callback()
    runUntil(clock + 5)
    eq(Store.getChapters(H)[3].status, "pending", "remote: cancel hands the chapter back")
    eq(Store.getRemoteJob(H), nil, "remote: cancelled job forgotten")
    eq(py_remote.jobs(), 0, "remote: cancelled on the server")

    -- 10d. The server lost the job: chapters go back to the local queue.
    plugin.remote:send(settings_data.remote_url, function() end)
    runUntil(clock + 5)
    py_remote.drop(Store.getRemoteJob(H).job_id)
    plugin:pullRemote()
    runUntil(clock + 5)
    eq(Store.getChapters(H)[3].status, "pending", "remote: lost job released")
    eq(Store.getRemoteJob(H), nil, "remote: lost job forgotten")
    plugin:pullRemote()
    eq(shown[#shown].text, "Việc nạp ngoài đã kết thúc.", "remote: pull with no job gives feedback")

    -- 10e. Wrong token and wrong address are reported.
    local msg
    Remote.check(py_remote.base, "bad", function(ok, m) msg = { ok, m } end)
    runUntil(clock + 2)
    check(msg[1] == false and msg[2]:find("token", 1, true) ~= nil, "remote: wrong token reported")
    Remote.check("", nil, function(ok, m) msg = { ok, m } end)
    eq(msg[1], false, "remote: empty address refused")
    eq(Remote.baseUrl(" http://h:1/v1/ "), "http://h:1", "remote: base url normalised")

    -- 10f. Only a chapter still waiting is handed over.
    Store.setChapterStatus(H, 4, "done")
    Store.markRemote(H, 4)
    eq(Store.getChapters(H)[4].status, "done", "remote: a finished chapter is not handed over")

    -- 10g. Storing a result fails half-way: the next attempt continues after the
    -- parts already stored, so nothing is stored twice and no ref is lost.
    local function sendAndFetch()
        plugin.remote:send(settings_data.remote_url, function() end)
        runUntil(clock + 5)
        serverRun()
        local job = Store.getRemoteJob(H)
        local raw = py_remote.http("GET", py_remote.base .. "/v1/jobs/" .. job.job_id .. "?after=0",
            json.encode{ Authorization = "Bearer tok" }, nil)
        return Remote.parse(raw).data.results
    end
    local real_store = Ingest.storePart
    local function failOn(n)
        local calls = 0
        Ingest.storePart = function(...)
            calls = calls + 1
            if calls == n then error("boom") end
            return real_store(...)
        end
    end
    Store.savePartial(H, 2, nil)
    Store.setChapterStatus(H, 2, "pending")
    Store.setChapterStatus(H, 3, "done")
    local results = sendAndFetch()
    local r1 = results[1]
    eq(r1.idx, 2, "remote: chapter 2 result")
    eq(#r1.parts, #parts2, "remote: all parts sent")
    local t0 = #Store.getThreads(H)
    failOn(2)
    check(not pcall(plugin.remote.applyResult, plugin.remote, r1), "remote: apply fails on part 2")
    local job = Store.getRemoteJob(H)
    eq(job.progress and job.progress.parts, 1, "remote: progress kept after part 1")
    eq(#Store.getThreads(H), t0 + 1, "remote: part 1 stored once")
    Ingest.storePart = real_store
    plugin.remote:applyResult(r1)
    eq(#Store.getThreads(H), t0 + #parts2, "remote: resumed apply stores each part once")
    eq(Store.getChapters(H)[2].status, "done", "remote: chapter done after the resumed apply")
    local summary2 = Store.getChapters(H)[2].summary
    eq(select(2, summary2:gsub("%[mock%]", "")), #parts2, "remote: one summary per part")
    job = Store.getRemoteJob(H)
    eq(job.progress, nil, "remote: progress cleared")
    eq(job.applied, r1.seq, "remote: result marked stored")
    plugin.remote:cancel()

    -- A result that keeps failing is skipped: the chapter fails with its stored
    -- parts saved, so the API continues after them.
    Store.setChapterStatus(H, 2, "pending")
    sendAndFetch()
    t0 = #Store.getThreads(H)
    failOn(2)
    plugin:pullRemote()
    runUntil(clock + 5)
    Ingest.storePart = real_store
    eq(Store.getChapters(H)[2].status, "failed", "remote: unstorable result -> chapter failed")
    eq(#Store.getThreads(H), t0 + 1, "remote: the part stored before the failure is kept")
    local p2 = Store.getPartial(H, 2)
    eq(p2 and p2.done, 1, "remote: stored part saved as progress")
    check(Ingest.savedPartial(H, 2, texts.x2, parts2, 2000) ~= nil, "remote: the API resumes after it")
    eq(Store.getRemoteJob(H), nil, "remote: job finished after the skip")

    -- 10h. A server in two-pass mode delivers results the plugin stores the same way.
    Store.savePartial(H, 2, nil)
    Store.setChapterStatus(H, 2, "pending")
    Store.setChapterStatus(H, 3, "pending")
    local open_before = {}
    for _, t in ipairs(Store.getThreads(H)) do
        if t.status == "open" then open_before[t.id] = true end
    end
    t0 = #Store.getThreads(H)
    local seq_url = settings_data.remote_url
    settings_data.remote_url = py_remote2.base
    plugin.remote:send(settings_data.remote_url, function() end)
    runUntil(clock + 5)
    local n2 = 0
    while py_remote2.step() do n2 = n2 + 1 end
    eq(n2, 2 * (#parts2 + 1), "remote2: two requests per part")
    plugin:pullRemote()
    runUntil(clock + 5)
    chs = Store.getChapters(H)
    eq(chs[2].status, "done", "remote2: ch2 stored")
    eq(chs[3].status, "done", "remote2: ch3 stored")
    local all = Store.getThreads(H)
    eq(#all, t0 + #parts2 + 1, "remote2: one setup per part")
    local closed_old, closed_new = 0, 0
    for _, t in ipairs(all) do
        if t.status == "resolved" then
            if open_before[t.id] then closed_old = closed_old + 1 end
            if t.id > t0 then closed_new = closed_new + 1 end
            check(t.payoff_pos >= 2 and t.payoff_pos < 4, "remote2: payoff placed in a sent chapter")
        end
    end
    check(closed_old >= 1, "remote2: payoff for a thread open on the device")
    check(closed_new >= 1, "remote2: payoff for a setup the server found")
    eq(Store.getRemoteJob(H), nil, "remote2: job finished")
    settings_data.remote_url = seq_url

    local job_posts = {}
    for _, r in ipairs(remote_requests) do
        if r.method == "POST" and r.url:find("/v1/jobs", 1, true) then job_posts[#job_posts + 1] = json.decode(r.body) end
    end
    check(#job_posts >= 1, "remote: jobs were posted")
    eq(job_posts[1].model, "mock:x", "remote: the job carries the chosen model")

    -- 10c. Model pickers: the provider's list (filtered when long) and the server's.
    local inner = Provider.perform
    local list_reqs = {}
    Provider.perform = function(req)
        if req.url == "http://api.test/v1/models" then
            list_reqs[#list_reqs + 1] = req
            local data = {}
            for i = 1, 45 do data[i] = { id = string.format("vendor/model-%02d", i) } end
            data[46] = { id = "special/Pick-me:free" }
            return json.encode{ code = 200, body = json.encode{ object = "list", data = data } }
        end
        if req.url == py_remote.base .. "/v1/models" then
            list_reqs[#list_reqs + 1] = req
            return json.encode{ code = 200, body = json.encode{ object = "list", default = "claude:sonnet",
                data = { { id = "claude:opus" }, { id = "codex:gpt-6-luna" } } } }
        end
        return inner(req)
    end
    settings_data.api_key = "k"
    plugin:pickProviderModel()
    runUntil(clock + 2)
    eq(list_reqs[1].method, "GET", "models: GET")
    eq(list_reqs[1].headers.Authorization, "Bearer k", "models: sent with the API key")
    local filter = shown[#shown]
    eq(filter.kind, "inputdialog", "models: a long list asks for a filter first")
    filter.getInputText = function() return " pick " end
    button(filter, "Lọc").callback()
    local list = shown[#shown]
    eq(list.kind, "menu", "models: list shown")
    eq(#list.item_table, 1, "models: filter ignores case")
    list.item_table[1].callback()
    eq(settings_data.model, "special/Pick-me:free", "models: picked model saved")

    settings_data.remote_model = "codex:gpt-6-luna"
    plugin:pickRemoteModel()
    runUntil(clock + 2)
    eq(list_reqs[2].headers.Authorization, "Bearer tok", "models: server asked with its token")
    list = shown[#shown]
    eq(list.kind, "menu", "server models: list shown without a filter")
    eq(#list.item_table, 4, "server models: default, two models, manual")
    eq(list.item_table[1].text, "Mặc định của máy chủ (claude:sonnet)", "server models: default first")
    check(list.item_table[3].bold and not list.item_table[2].bold, "server models: current one marked")
    eq(list.item_table[4].text, "Nhập tay…", "server models: manual entry last")
    list.item_table[2].callback()
    eq(settings_data.remote_model, "claude:opus", "server models: picked")
    list.item_table[1].callback()
    eq(settings_data.remote_model, "", "server models: default saved as empty")
    list.item_table[4].callback()
    eq(shown[#shown].kind, "inputdialog", "server models: manual entry asks for a name")

    -- A server from before engine choice: no model list, health says API 1.
    Provider.perform = function(req)
        if req.url == py_remote.base .. "/v1/models" then
            return json.encode{ code = 404, body = '{"error":{"message":"not found"}}' }
        end
        if req.url == py_remote.base .. "/v1/health" then
            return json.encode{ code = 200, body = json.encode{ name = "readalong-server", ok = true, api = 1 } }
        end
        return inner(req)
    end
    plugin:pickRemoteModel()
    runUntil(clock + 2)
    check(shown[#shown].kind == "infomessage" and shown[#shown].text:find("bản cũ", 1, true) ~= nil,
        "server models: an old server is named as such")
    local old_ok, old_msg
    Remote.check(py_remote.base, "tok", function(ok, msg) old_ok, old_msg = ok, msg end)
    runUntil(clock + 2)
    check(old_ok == false and old_msg == Remote.TOO_OLD, "remote: health of an API 1 server is refused")
    Provider.perform = inner
    settings_data.base_url = "http://down.test/v1"
    plugin:pickProviderModel()
    runUntil(clock + 2)
    check(shown[#shown].kind == "infomessage"
        and shown[#shown].text:find("Không lấy được danh sách model", 1, true) ~= nil, "models: failure shown")
    settings_data.base_url, settings_data.model = "http://api.test/v1", "m1"
    Provider.perform = inner

    plugin:onCloseDocument()
    check(plugin.remote == nil, "remote: closed with the book")
    runUntil(clock + 600)
    Store.deleteBookData(H)
    eq(Store.getRemoteJob(H), nil, "remote: deleted with the book data")
    Provider.perform = base_perform
end

-- 14. Interface language -------------------------------------------------------------
do
    local I18n = require("readalong/i18n")
    local en = I18n.catalogs.en
    local saved = settings_data
    settings_data = {}

    -- Which language: KOReader's unless the user picked one.
    for lang, want in pairs{ vi = "vi", vi_VN = "vi", en = "en", pt_BR = "en", C = "en" } do
        koreader_language = lang
        eq(I18n.language(), want, "i18n: KOReader " .. lang)
    end
    koreader_language = nil
    eq(I18n.language(), "en", "i18n: no KOReader language")
    koreader_language = "vi"
    settings_data.ui_language = "en"
    eq(I18n.language(), "en", "i18n: the plugin setting wins over KOReader's")
    eq(I18n.gettext("Cài đặt"), "Settings", "i18n: translated")
    eq(I18n.gettext("not a msgid"), "not a msgid", "i18n: unknown text kept")
    eq(Settings:get("language"), "English", "i18n: answers follow the interface by default")
    settings_data.language = "tiếng Việt"
    eq(Settings:get("language"), "tiếng Việt", "i18n: an answer language set by the user stays")
    settings_data = { ui_language = "vi" }
    eq(Settings:get("language"), "tiếng Việt", "i18n: Vietnamese interface, Vietnamese answers")
    eq(I18n.gettext("Cài đặt"), "Cài đặt", "i18n: Vietnamese is the source")

    -- Every msgid in the plugin has an English entry, every entry is still
    -- used, and both sides carry the same format directives.
    local function slurp(path)
        local f = assert(io.open(path, "r"))
        local text = f:read("*a")
        f:close()
        return text
    end
    local files = { "_meta.lua", "main.lua" }
    for _, m in ipairs{ "async", "extractor", "ingest", "jsonutil", "prompts", "provider", "rautil",
                        "remote", "resume", "settings", "store", "threads" } do
        files[#files + 1] = "readalong/" .. m .. ".lua"
    end
    local sources, msgids = {}, {}
    for _, name in ipairs(files) do
        local text = slurp(PLUGIN .. "/" .. name)
        sources[#sources + 1] = text
        local i = 1
        while true do
            local s, e = text:find('_%("', i)
            if not s then break end
            local j = e + 1
            while text:sub(j, j) ~= '"' do j = j + (text:sub(j, j) == "\\" and 2 or 1) end
            msgids[#msgids + 1] = { id = loadstring("return " .. text:sub(e, j))(), file = name }
            i = j + 1
        end
        for long in text:gmatch("_%(%[%[(.-)%]%]%)") do msgids[#msgids + 1] = { id = long, file = name } end
    end
    -- Texts translated where they are shown rather than where they are written.
    for _, p in ipairs(Settings.PRESETS) do
        if p.name:find("[\128-\255]") then msgids[#msgids + 1] = { id = p.name, file = "settings.lua" } end
        if p.note then msgids[#msgids + 1] = { id = p.note, file = "settings.lua" } end
    end
    msgids[#msgids + 1] = { id = require("readalong/remote").TOO_OLD, file = "remote.lua" }
    msgids[#msgids + 1] = { id = Extractor.FALLBACK_PART, file = "extractor.lua" }
    msgids[#msgids + 1] = { id = Extractor.FALLBACK_CHAPTER, file = "extractor.lua" }
    for _, d in ipairs{ "%d ngày %d giờ", "%d giờ %d phút", "%d phút" } do
        msgids[#msgids + 1] = { id = d, file = "rautil.lua" }
    end
    check(#msgids > 150, "i18n: msgids found (" .. #msgids .. ")")
    local function directives(s)
        local out = {}
        for d in s:gmatch("%%[%-%d%.]*[%a%%]") do out[#out + 1] = d end
        return table.concat(out, " ")
    end
    local missing = {}
    for _, m in ipairs(msgids) do
        if not en[m.id] then
            missing[#missing + 1] = m.file .. ": " .. m.id
        else
            eq(directives(en[m.id]), directives(m.id), "i18n: same format directives for " .. m.id)
        end
    end
    eq(#missing, 0, "i18n: every msgid translated\n  " .. table.concat(missing, "\n  "))
    local all = table.concat(sources, "\n")
    for id in pairs(en) do
        local literal = string.format("%q", id):gsub("\\\n", "\\n")
        check(all:find(literal, 1, true) or all:find("[[" .. id .. "]]", 1, true),
            "i18n: catalog entry still used: " .. id)
    end

    -- Toasts stay on one line in English too.
    for _, id in ipairs{ "Trang này có lời giải đáp: xem Đọc cùng AI",
                         "Chỗ để ngỏ ở trang này đã có lời giải: Đọc cùng AI",
                         "Đã nhận xong dữ liệu nạp ngoài.", "Chưa có mạng nên bỏ qua bản nhắc lại.",
                         "Chưa có kết quả mới.", "Đang nhận %d chương từ máy chủ.",
                         "Đang nhận kết quả, đợi một chút.", "Việc nạp ngoài đã kết thúc." } do
        check(#en[id] <= 50, "i18n: English toast fits on one line: " .. en[id])
    end

    -- The menus switch with the setting.
    installUiStubs()
    local ReadAlong = dofile(PLUGIN .. "/main.lua")
    local host = {}
    local plugin = ReadAlong:new(pluginAttrs{ document = {},
        menu = { registerToMainMenu = function(_, p) host.plugin = p end } })
    local function label(item) return item.text_func and item.text_func() or item.text end
    local function find(items, prefix)
        for _, it in ipairs(items) do
            local text = label(it)
            if text and text:sub(1, #prefix) == prefix then return it, text end
        end
    end
    settings_data = { ui_language = "en", preset = "ollama" }
    local menu_items = {}
    plugin:addToMainMenu(menu_items)
    eq(label(menu_items.readalong), "ReadAlong AI", "i18n: main menu entry in English")
    local _, text = find(plugin:buildMenu(), "Settings")
    eq(text, "Settings", "i18n: plugin menu in English")
    _, text = find(plugin:settingsMenu(), "Provider")
    eq(text, "Provider: Ollama (local machine)", "i18n: a built-in provider name translated")
    local lang_item
    lang_item, text = find(plugin:settingsMenu(), "Language")
    eq(text, "Language: English", "i18n: language entry names the choice")
    local choices = lang_item.sub_item_table_func()
    eq(#choices, 3, "i18n: auto, Vietnamese, English")
    local tm = { updated = 0 }
    function tm:updateItems() self.updated = self.updated + 1 end
    choices[2].callback(tm)
    eq(settings_data.ui_language, "vi", "i18n: Vietnamese picked")
    check(choices[2].checked_func() and not choices[3].checked_func(), "i18n: radio follows the setting")
    eq(label(menu_items.readalong), "Đọc cùng AI", "i18n: the entry follows without reopening")
    _, text = find(plugin:settingsMenu(), "Ngôn ngữ giao diện")
    eq(text, "Ngôn ngữ giao diện (Language): Tiếng Việt", "i18n: Vietnamese label keeps the English word")
    choices[1].callback(tm)
    koreader_language = "de"
    _, text = find(plugin:settingsMenu(), "Language")
    eq(text, "Language: follow KOReader (English)", "i18n: auto names the language it resolves to")
    eq(Settings:providerName(), "Ollama (local machine)", "i18n: provider name follows")
    settings_data.preset = "custom"
    eq(Settings:providerName(), "Custom", "i18n: the old unnamed custom provider")
    eq(RaUtil.formatDuration(2 * 3600 + 5 * 60, I18n.gettext), "2 hours 5 minutes", "i18n: durations")
    -- Fallback chapter titles are stored (and prompted) in Vietnamese, shown translated.
    eq(Extractor.displayTitle("Phần 3"), "Part 3", "i18n: fallback part title shown in English")
    eq(Extractor.displayTitle("Chương 12"), "Chapter 12", "i18n: fallback chapter title shown in English")
    eq(Extractor.displayTitle("Chương 12: Mưa"), "Chương 12: Mưa", "i18n: a real title is left alone")
    eq(string.format(Extractor.FALLBACK_PART, 3), "Phần 3", "i18n: stored title stays Vietnamese")
    eq(RaUtil.formatDuration(2 * 3600 + 5 * 60), "2 giờ 5 phút", "i18n: prompt durations stay Vietnamese")

    -- _meta.lua (loaded before the plugin is on package.path) follows the setting too.
    settings_data = { ui_language = "en" }
    eq(dofile(PLUGIN .. "/_meta.lua").fullname, "ReadAlong AI", "i18n: _meta in English")
    settings_data = { ui_language = "vi" }
    eq(dofile(PLUGIN .. "/_meta.lua").fullname, "Đọc cùng AI", "i18n: _meta in Vietnamese")

    koreader_language = "vi"
    settings_data = saved
end

print(string.format("%d passed, %d failed", passed, failures))
return failures == 0
