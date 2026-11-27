--[[ Plugin-wide settings (provider, key, thresholds). Stored in settings/readalong.lua ]]
local DataStorage = require("datastorage")
local I18n = require("readalong/i18n")
local LuaSettings = require("luasettings")
local _ = I18n.gettext

local Settings = {}

Settings.PRESETS = {
    { id = "gemini", name = "Google Gemini",
      base_url = "https://generativelanguage.googleapis.com/v1beta/openai",
      model = "gemini-flash-lite-latest", needs_key = true,
      note = "Gói miễn phí: Google có thể dùng nội dung gửi lên để cải thiện sản phẩm." },
    { id = "openrouter", name = "OpenRouter",
      base_url = "https://openrouter.ai/api/v1", model = "", needs_key = true },
    { id = "anthropic", name = "Claude (Anthropic)",
      base_url = "https://api.anthropic.com/v1", model = "claude-haiku-5-5", needs_key = true },
    { id = "openai", name = "OpenAI",
      base_url = "https://api.openai.com/v1", model = "", needs_key = true },
    { id = "deepseek", name = "DeepSeek",
      base_url = "https://api.deepseek.com/v1", model = "deepseek-chat", needs_key = true },
    { id = "ollama", name = "Ollama (máy trong nhà)",
      base_url = "http://192.168.1.10:11434/v1", model = "qwen3:8b", needs_key = false,
      note = "Sửa địa chỉ IP thành máy đang chạy Ollama. Nhớ tăng num_ctx trên máy đó." },
}
-- Providers the user adds ("Thêm nhà cung cấp tùy chỉnh") are kept in the
-- custom_providers setting as { id, name }; see Settings:customProviders().
-- Built-in names and notes are msgids: show them through Settings.displayName
-- and gettext.

Settings.DEFAULTS = {
    preset = "gemini",
    base_url = "https://generativelanguage.googleapis.com/v1beta/openai",
    api_key = "",
    model = "gemini-flash-lite-latest",
    json_mode = true,           -- send response_format = json_object
    rpm = 6,                    -- max requests per minute sent by the plugin
    short_gap_h = 8,            -- below: no brief
    long_gap_h = 72,            -- above: brief also covers previous chapters
    -- language (of the AI's answers): see Settings:get, it follows ui_language
    ui_language = "auto",       -- "auto" (KOReader's language), "vi" or "en"
    price_in = 0,               -- USD per 1M input tokens (0 = unknown)
    price_out = 0,              -- USD per 1M output tokens
    ask_new_book = true,
    auto_brief = true,
    notify_threads = true,
    use_subprocess = true,
    max_chapter_bytes = 60000,  -- longer chapters are sent in several parts
    remote_url = "",            -- external ingest server ("Nạp ngoài")
    remote_token = "",
    remote_model = "",          -- "engine:model" for external ingest, "" = the server's default
}

function Settings:open()
    if not self.store then
        self.store = LuaSettings:open(DataStorage:getSettingsDir() .. "/readalong.lua")
    end
    return self
end

function Settings:get(key)
    self:open()
    local v = self.store:readSetting(key)
    if v == nil then
        if key == "language" then
            return I18n.language() == "vi" and "tiếng Việt" or "English"
        end
        return self.DEFAULTS[key]
    end
    return v
end

I18n.readChoice = function() return Settings:get("ui_language") end

function Settings:set(key, value)
    self:open()
    self.store:saveSetting(key, value)
    self.store:flush()
end

-- The user's own OpenAI-compatible providers, { {id, name}, ... }. Before
-- there could be several, the one custom provider had the id "custom": it is
-- listed when it was in use or has a key.
function Settings:customProviders()
    self:open()
    local list = self.store:readSetting("custom_providers")
    if type(list) == "table" then return list end
    list = {}
    local keys = self.store:readSetting("api_keys") or {}
    if self:get("preset") == "custom" or keys.custom then
        list[1] = { id = "custom", name = _("Tùy chỉnh") }
    end
    return list
end

local function customPreset(c)
    return { id = c.id, name = c.name, base_url = "", model = "", needs_key = false, custom = true }
end

function Settings:getPreset(id)
    for _, p in ipairs(self.PRESETS) do
        if p.id == id then return p end
    end
    for _, c in ipairs(self:customProviders()) do
        if c.id == id then return customPreset(c) end
    end
    -- A provider deleted elsewhere or a setting from a newer version: treat
    -- it like a custom provider, which needs no key.
    return customPreset{ id = tostring(id), name = tostring(id) }
end

-- A built-in provider's name in the interface language; the user's own
-- providers keep the name they were given.
function Settings.displayName(p)
    return p.custom and p.name or _(p.name)
end

function Settings:providerName()
    return Settings.displayName(self:getPreset(self:get("preset")))
end

-- What sets a provider apart from its preset: only an address or model the
-- user changed is kept, so a new default in a later version still reaches
-- everyone who never touched it. nil when nothing differs.
local function stateFor(p, base_url, model)
    local entry = {}
    if base_url ~= p.base_url then entry.base_url = base_url end
    if model ~= p.model then entry.model = model end
    return next(entry) and entry or nil
end

-- Each provider keeps its key, address and model, so switching providers
-- does not mean retyping (or re-picking a model).
function Settings:rememberProvider()
    self:open()
    local id = self:get("preset")
    local keys = self.store:readSetting("api_keys") or {}
    keys[id] = self:get("api_key")
    local state = self.store:readSetting("provider_state") or {}
    state[id] = stateFor(self:getPreset(id), self:get("base_url"), self:get("model"))
    self.store:saveSetting("api_keys", keys)
    self.store:saveSetting("provider_state", state)
    self.store:flush()
end

function Settings:applyPreset(id)
    local p = self:getPreset(id)
    self:rememberProvider()
    local keys = self.store:readSetting("api_keys")
    local saved = (self.store:readSetting("provider_state") or {})[p.id] or {}
    self.store:saveSetting("preset", p.id)
    self.store:saveSetting("base_url", saved.base_url or p.base_url)
    self.store:saveSetting("model", saved.model or p.model)
    self.store:saveSetting("api_key", keys[p.id] or "")
    self.store:flush()
    return p
end

--[[ Adds (id nil) or changes a custom provider from { name, base_url, model,
api_key }. A new one becomes the active provider. Returns its id. ]]
function Settings:saveCustomProvider(id, fields)
    self:open()
    local list = self:customProviders()
    local entry
    for _, c in ipairs(list) do
        if c.id == id then entry = c end
    end
    if not entry then
        local taken = {}
        for _, c in ipairs(list) do taken[c.id] = true end
        local n = #list + 1
        while taken["custom-" .. n] do n = n + 1 end
        entry = { id = "custom-" .. n }
        list[#list + 1] = entry
    end
    -- An empty name keeps the one it had; a new provider gets a numbered one.
    if fields.name ~= "" then
        entry.name = fields.name
    elseif not entry.name then
        entry.name = _("Tùy chỉnh") .. " " .. #list
    end
    self.store:saveSetting("custom_providers", list)
    local is_new = id ~= entry.id
    if is_new then self:rememberProvider() end
    if is_new or self:get("preset") == entry.id then
        self.store:saveSetting("preset", entry.id)
        self.store:saveSetting("base_url", fields.base_url)
        self.store:saveSetting("model", fields.model)
        self.store:saveSetting("api_key", fields.api_key)
        self:rememberProvider()
    else
        local keys = self.store:readSetting("api_keys") or {}
        local state = self.store:readSetting("provider_state") or {}
        keys[entry.id] = fields.api_key
        state[entry.id] = stateFor(self:getPreset(entry.id), fields.base_url, fields.model)
        self.store:saveSetting("api_keys", keys)
        self.store:saveSetting("provider_state", state)
    end
    self.store:flush()
    return entry.id
end

-- What a custom provider holds, for its edit dialog.
function Settings:customFields(id)
    if self:get("preset") == id then
        return { name = self:getPreset(id).name, base_url = self:get("base_url"),
                 model = self:get("model"), api_key = self:get("api_key") }
    end
    local saved = (self.store:readSetting("provider_state") or {})[id] or {}
    return { name = self:getPreset(id).name, base_url = saved.base_url or "", model = saved.model or "",
             api_key = (self.store:readSetting("api_keys") or {})[id] or "" }
end

-- Deleting the active provider switches to the first built-in one.
function Settings:deleteCustomProvider(id)
    self:open()
    local list = {}
    for _, c in ipairs(self:customProviders()) do
        if c.id ~= id then list[#list + 1] = c end
    end
    self.store:saveSetting("custom_providers", list)
    if self:get("preset") == id then
        self:applyPreset(self.PRESETS[1].id)
    end
    local keys = self.store:readSetting("api_keys") or {}
    local state = self.store:readSetting("provider_state") or {}
    keys[id], state[id] = nil, nil
    self.store:saveSetting("api_keys", keys)
    self.store:saveSetting("provider_state", state)
    self.store:flush()
end

-- keys.env copied next to the plugin: variable name -> preset id.
-- install.py reads this table (keep one `NAME_API_KEY = "id",` entry per line)
-- and .env.example lists the same names; tests/test_install.py checks both.
Settings.KEY_VARS = {
    GEMINI_API_KEY = "gemini",
    OPENROUTER_API_KEY = "openrouter",
    ANTHROPIC_API_KEY = "anthropic",
    OPENAI_API_KEY = "openai",
    DEEPSEEK_API_KEY = "deepseek",
}

-- The value part of a NAME=value line, already trimmed: the text inside
-- matching quotes, or the unquoted text up to a " #" comment.
-- install.py's parse_value() follows the same rules.
function Settings.parseEnvValue(raw)
    local q = raw:sub(1, 1)
    if q == '"' or q == "'" then
        local inner = raw:match("^" .. q .. "(.-)" .. q)
        if inner then return inner end
    end
    return (raw:gsub("%s+#.*$", ""))
end

local function checksum(s)
    local h = 5381
    for i = 1, #s do h = (h * 33 + s:byte(i)) % 4294967296 end
    return h
end

-- Reads NAME=value lines into the per-preset keys, then deletes the file so a
-- key edited later in the menu is not overwritten on the next start. When the
-- file cannot be deleted, its checksum is kept so it is not imported twice.
-- Returns the number of keys imported, and an error when deleting failed.
function Settings:importKeys(path)
    local f = io.open(path, "r")
    if not f then return 0 end
    local content = f:read("*a") or ""
    f:close()
    self:open()
    local sum = checksum(content)
    if self.store:readSetting("keys_env_sum") == sum then
        local ok, err = os.remove(path)
        if ok then
            self.store:delSetting("keys_env_sum")
            self.store:flush()
        end
        return 0, not ok and err or nil
    end
    content = content:gsub("^\239\187\191", "")
    self:rememberProvider()
    local keys = self.store:readSetting("api_keys")
    local count = 0
    for line in (content .. "\n"):gmatch("([^\n]*)\n") do
        local name, raw = line:match("^%s*export%s+([%w_]+)%s*=%s*(.-)%s*$")
        if not name then name, raw = line:match("^%s*([%w_]+)%s*=%s*(.-)%s*$") end
        local id = name and self.KEY_VARS[name]
        local value = id and self.parseEnvValue(raw)
        if value and value ~= "" then
            keys[id] = value
            count = count + 1
        end
    end
    self.store:saveSetting("api_keys", keys)
    local active = keys[self:get("preset")]
    if active then self.store:saveSetting("api_key", active) end
    local ok, err = os.remove(path)
    if ok then
        self.store:delSetting("keys_env_sum")
    else
        self.store:saveSetting("keys_env_sum", sum)
    end
    self.store:flush()
    return count, not ok and err or nil
end

function Settings:isConfigured()
    local base_url, model = self:get("base_url"), self:get("model")
    if base_url == "" or model == "" then return false end
    local p = self:getPreset(self:get("preset"))
    if p.needs_key and self:get("api_key") == "" then return false end
    return true
end

return Settings
