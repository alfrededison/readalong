--[[
Run a slow task (an HTTP call) without freezing the reader.

The task runs in a forked subprocess and writes one string to a pipe; the
parent polls the pipe from UIManager's scheduler, so page turns keep working.
If forking is unavailable or disabled, the task runs inline (blocking).
]]
local UIManager = require("ui/uimanager")
local logger = require("logger")

local Async = {}

Async.POLL_INTERVAL = 0.5
Async.MAX_SECONDS = 300

local function collectLater(ffiutil, pid)
    local collect
    collect = function()
        if not ffiutil.isSubProcessDone(pid) then
            UIManager:scheduleIn(2, collect)
        end
    end
    UIManager:scheduleIn(2, collect)
end

-- task: function returning a string. callback(str_or_nil) runs in the parent.
-- Returns a handle with :cancel().
function Async.run(task, callback, use_subprocess)
    local handle = { done = false }
    local function finish(result)
        if handle.done then return end
        handle.done = true
        if handle.standby_prevented then
            UIManager:allowStandby()
            handle.standby_prevented = false
        end
        callback(result)
    end

    local pid, read_fd
    local ffiutil
    if use_subprocess ~= false then
        local ok
        ok, ffiutil = pcall(require, "ffi/util")
        if ok and ffiutil and ffiutil.runInSubProcess then
            pid, read_fd = ffiutil.runInSubProcess(function(_, child_write_fd)
                local ok_task, out = pcall(task)
                if not ok_task or type(out) ~= "string" then out = "" end
                ffiutil.writeToFD(child_write_fd, out, true)
            end, true)
        end
    end

    if not pid then
        if use_subprocess ~= false then
            logger.warn("ReadAlong: no subprocess, running task inline")
        end
        handle.cancel = function() handle.done = true end
        UIManager:nextTick(function()
            if handle.done then return end
            local ok_task, out = pcall(task)
            finish(ok_task and out or nil)
        end)
        return handle
    end

    UIManager:preventStandby()
    handle.standby_prevented = true
    local started = os.time()
    local poll

    handle.cancel = function()
        if handle.done then return end
        handle.done = true
        UIManager:unschedule(poll)
        if handle.standby_prevented then
            UIManager:allowStandby()
            handle.standby_prevented = false
        end
        ffiutil.terminateSubProcess(pid)
        -- Reap the child and close our end of the pipe once it is gone.
        local reap
        reap = function()
            if ffiutil.isSubProcessDone(pid) then
                ffiutil.readAllFromFD(read_fd)
            else
                UIManager:scheduleIn(2, reap)
            end
        end
        UIManager:scheduleIn(1, reap)
    end

    poll = function()
        if handle.done then return end
        local subprocess_done = ffiutil.isSubProcessDone(pid)
        local avail = tonumber(ffiutil.getNonBlockingReadSize(read_fd)) or 0
        if avail ~= 0 then
            local out = ffiutil.readAllFromFD(read_fd)
            if not subprocess_done then collectLater(ffiutil, pid) end
            finish(out)
        elseif subprocess_done then
            ffiutil.readAllFromFD(read_fd) -- closes our fd
            finish(nil)
        elseif os.time() - started > Async.MAX_SECONDS then
            handle.cancel()
            callback(nil)
        else
            UIManager:scheduleIn(Async.POLL_INTERVAL, poll)
        end
    end
    UIManager:scheduleIn(Async.POLL_INTERVAL, poll)
    return handle
end

return Async
