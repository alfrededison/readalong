--[[ The plugin's own translations. KOReader's gettext only knows KOReader's
catalog, so the plugin carries its own: the source strings are the Vietnamese
texts, and i18n_en.lua maps each one to English.

Loaded with dofile by _meta.lua (before the plugin directory is on
package.path), so the catalog is found next to this file, not through require. ]]
local I18n = {}

local dir = debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or "."
I18n.catalogs = { en = dofile(dir .. "/i18n_en.lua") }

-- "auto" (follow KOReader), "vi" or "en". Settings points this at its
-- ui_language setting; this module does not require Settings itself.
I18n.readChoice = function() return "auto" end

-- KOReader's interface language: "vi", "en", "pt_BR"…
function I18n.koreaderLanguage()
    local lang
    pcall(function() lang = G_reader_settings:readSetting("language") end)
    return lang
end

-- "vi" or "en". Any KOReader language other than Vietnamese gets English.
function I18n.language()
    local choice = I18n.readChoice()
    if choice == "vi" or choice == "en" then return choice end
    local lang = I18n.koreaderLanguage()
    if type(lang) == "string" and lang:match("^vi") then return "vi" end
    return "en"
end

function I18n.gettext(s)
    local catalog = I18n.catalogs[I18n.language()]
    return catalog and catalog[s] or s
end

return I18n
