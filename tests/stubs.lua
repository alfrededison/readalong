-- KOReader stubs and test helpers shared by the suites. Loaded with dofile;
-- everything a suite needs is a global so suites can read and reset it.
package.path = PLUGIN .. "/?.lua;" .. TESTDIR .. "/?.lua;" .. package.path

failures, passed = 0, 0
function check(cond, name)
    if cond then
        passed = passed + 1
    else
        failures = failures + 1
        print("FAIL: " .. name)
    end
end
function eq(a, b, name)
    check(a == b, name .. " (got " .. tostring(a) .. ", want " .. tostring(b) .. ")")
end

-- Virtual clock ---------------------------------------------------------------
clock = 1800000000
real_time = os.time
os.time = function(t) if t then return real_time(t) end return clock end

-- KOReader stubs --------------------------------------------------------------
json = require("json")
package.loaded["json"] = json
package.loaded["logger"] = { warn = function() end, err = function(...) print("ERR", ...) end,
                             dbg = function() end, info = function() end }
package.loaded["gettext"] = function(s) return s end
-- KOReader's interface language; the plugin follows it unless told otherwise.
koreader_language = "vi"
G_reader_settings = { readSetting = function(_, k) if k == "language" then return koreader_language end end }
package.loaded["datastorage"] = { getSettingsDir = function() return "/tmp" end }
package.loaded["device"] = { canUseWAL = function() return false end,
                             screen = { getWidth = function() return 600 end, getHeight = function() return 800 end } }

settings_data = {}
package.loaded["luasettings"] = {
    open = function()
        return {
            readSetting = function(_, k) return settings_data[k] end,
            saveSetting = function(_, k, v) settings_data[k] = v end,
            delSetting = function(_, k) settings_data[k] = nil end,
            flush = function() end,
        }
    end,
}

-- Scheduler with a virtual clock.
tasks = {}
UIManager = {}
function UIManager:scheduleIn(delay, fn) tasks[#tasks + 1] = { at = clock + delay, fn = fn } end
function UIManager:nextTick(fn) self:scheduleIn(0, fn) end
function UIManager:unschedule(fn)
    for i = #tasks, 1, -1 do if tasks[i].fn == fn then table.remove(tasks, i) end end
end
function UIManager:preventStandby() end
function UIManager:allowStandby() end
function UIManager:show() end
function UIManager:close() end
package.loaded["ui/uimanager"] = UIManager
-- Run scheduled tasks until the virtual clock reaches `until_t`.
function runUntil(until_t)
    while true do
        table.sort(tasks, function(a, b) return a.at < b.at end)
        local t = tasks[1]
        if not t or t.at > until_t then break end
        table.remove(tasks, 1)
        if t.at > clock then clock = t.at end
        t.fn()
    end
    if until_t > clock then clock = until_t end
end

online = true
package.loaded["ui/network/manager"] = { isConnected = function() return online end }

-- ljsqlite3 shim over the Python sqlite3 bridge.
SQ3 = {}
function SQ3.open(path)
    local h = py_sql.open(path)
    local conn = {}
    function conn:exec(sql) py_sql.exec(h, sql) end
    function conn:rowexec(sql)
        local rows = py_sql.query(h, sql, {}, 0)
        return rows[1] and rows[1][1]
    end
    function conn:prepare(sql)
        local stmt = { args = {}, n = 0 }
        function stmt:bind(...)
            self.n = select("#", ...)
            self.args = { ... }
            self.rows = nil
            return self
        end
        function stmt:step()
            if not self.rows then
                self.rows = py_sql.query(h, sql, self.args, self.n)
                self.i = 0
            end
            self.i = self.i + 1
            return self.rows[self.i]
        end
        function stmt:clearbind() self.args = {} self.n = 0 return self end
        function stmt:reset() self.rows = nil return self end
        function stmt:close() end
        return stmt
    end
    function conn:close() py_sql.close(h) end
    return conn
end
package.loaded["lua-ljsqlite3/init"] = SQ3


-- Widgets main.lua needs. Returns the list every shown widget is appended to.
function installUiStubs()
    local shown = {}
    UIManager.show = function(_, w) shown[#shown + 1] = w end
    UIManager.close = function() end
    local function widget(kind)
        return { new = function(_, o) o = o or {} o.kind = kind
            o.onShowKeyboard = function() end
            if kind == "notification" then
                -- KOReader draws a toast on one line and cuts it at the screen
                -- edge; about 60 characters fit on a 6" screen.
                local chars = select(2, o.text:gsub("[^\128-\191]", ""))
                check(chars <= 50, "toast fits on one line (" .. chars .. " chars): " .. o.text)
            end
            return o end }
    end
    for _, name in ipairs{ "buttondialog", "confirmbox", "infomessage", "inputdialog", "menu",
                           "multiinputdialog", "notification", "textviewer" } do
        package.loaded["ui/widget/" .. name] = widget(name)
    end
    package.loaded["ui/event"] = { new = function(_, name, arg) return { name = name, arg = arg } end }
    package.loaded["ui/widget/container/widgetcontainer"] = {
        extend = function(_, o)
            o.__index = o
            o.new = function(cls, inst) inst = setmetatable(inst or {}, cls) inst:init() return inst end
            return o
        end,
    }
    package.loaded["util"] = {
        partialMD5 = function() return "md5-from-file" end,
        splitFilePathName = function(p) return "/books/", "truyen.epub" end,
    }
    return shown
end

-- ReaderUI creates plugins with these fields set (see readerui.lua); a plugin
-- method with one of these names would be shadowed on a real device.
function pluginAttrs(ui)
    return { ui = ui, view = { reader_view = true }, dialog = { reader_dialog = true },
             document = ui.document }
end
