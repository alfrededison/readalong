-- KOReader loads this file before the plugin directory is on package.path:
-- the translations are loaded by path, and the language choice is read
-- straight from the plugin's settings file.
local _ = require("gettext")
pcall(function()
    local dir = debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$")
    local I18n = dofile(dir .. "/readalong/i18n.lua")
    local DataStorage = require("datastorage")
    local LuaSettings = require("luasettings")
    local choice = LuaSettings:open(DataStorage:getSettingsDir() .. "/readalong.lua"):readSetting("ui_language")
    I18n.readChoice = function() return choice end
    _ = I18n.gettext
end)
return {
    fullname = _("Đọc cùng AI"),
    description = _([[Trợ lý đọc sách: tóm tắt khi quay lại, nhắc lại chi tiết cài cắm, giải thích chỗ "hồi sau sẽ rõ". Dùng API key của chính bạn (BYOK).]]),
}
