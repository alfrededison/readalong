--[[ Plugin-wide settings (provider, key, thresholds). Stored in settings/readalong.lua ]]
local DataStorage = require("datastorage")
local LuaSettings = require("luasettings")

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
    { id = "custom", name = "Tùy chỉnh (OpenAI-compatible)",
      base_url = "", model = "", needs_key = false },
}

Settings.DEFAULTS = {
    preset = "gemini",
    base_url = "https://generativelanguage.googleapis.com/v1beta/openai",
    api_key = "",
    model = "gemini-flash-lite-latest",
    json_mode = true,           -- send response_format = json_object
    rpm = 6,                    -- max requests per minute sent by the plugin
    short_gap_h = 8,            -- below: no brief
    long_gap_h = 72,            -- above: brief also covers previous chapters
    language = "tiếng Việt",    -- language of the AI's answers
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
    if v == nil then return self.DEFAULTS[key] end
    return v
end

function Settings:set(key, value)
    self:open()
    self.store:saveSetting(key, value)
    self.store:flush()
end

function Settings:getPreset(id)
    for _, p in ipairs(self.PRESETS) do
        if p.id == id then return p end
    end
    return self.PRESETS[#self.PRESETS]
end

function Settings:providerName()
    return self:getPreset(self:get("preset")).name
end

-- Keys are remembered per preset so switching providers does not mean retyping.
function Settings:rememberKey()
    self:open()
    local keys = self.store:readSetting("api_keys") or {}
    keys[self:get("preset")] = self:get("api_key")
    self.store:saveSetting("api_keys", keys)
    self.store:flush()
end

function Settings:applyPreset(id)
    local p = self:getPreset(id)
    self:rememberKey()
    local keys = self.store:readSetting("api_keys")
    self.store:saveSetting("preset", p.id)
    self.store:saveSetting("base_url", p.base_url)
    self.store:saveSetting("model", p.model)
    self.store:saveSetting("api_key", keys[p.id] or "")
    self.store:flush()
    return p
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
    self:rememberKey()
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
