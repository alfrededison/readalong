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

function Settings:applyPreset(id)
    local p = self:getPreset(id)
    self:open()
    self.store:saveSetting("preset", p.id)
    self.store:saveSetting("base_url", p.base_url)
    self.store:saveSetting("model", p.model)
    self.store:flush()
    return p
end

function Settings:isConfigured()
    local base_url, model = self:get("base_url"), self:get("model")
    if base_url == "" or model == "" then return false end
    local p = self:getPreset(self:get("preset"))
    if p.needs_key and self:get("api_key") == "" then return false end
    return true
end

return Settings
