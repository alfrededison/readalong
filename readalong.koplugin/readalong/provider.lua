--[[
OpenAI-compatible chat completions client.

Split in three so the slow part can run in a forked subprocess:
  buildRequest()  -> plain table (parent)
  perform()       -> does the HTTP call, returns a JSON string (child)
  parse()         -> classifies the outcome (parent)
]]
local JsonUtil = require("readalong/jsonutil")
local _ = require("readalong/i18n").gettext

local Provider = {}

Provider.BLOCK_TIMEOUT = 60
Provider.TOTAL_TIMEOUT = 240

function Provider.buildRequest(settings, messages, opts)
    opts = opts or {}
    local base_url = settings:get("base_url"):gsub("/+$", "")
    local payload = {
        model = settings:get("model"),
        messages = messages,
    }
    if opts.json and settings:get("json_mode") then
        payload.response_format = { type = "json_object" }
    end
    local body = JsonUtil.encode(payload)
    local headers = {
        ["Content-Type"] = "application/json",
        ["Accept"] = "application/json",
        ["Content-Length"] = tostring(#body),
    }
    local key = settings:get("api_key")
    if key and key ~= "" then
        headers["Authorization"] = "Bearer " .. key
    end
    return {
        url = base_url .. "/chat/completions",
        headers = headers,
        body = body,
        used_json_mode = payload.response_format ~= nil,
    }
end

-- GET <base_url>/models, for the model picker.
function Provider.buildModelsRequest(settings)
    local headers = { ["Accept"] = "application/json" }
    local key = settings:get("api_key")
    if key and key ~= "" then
        headers["Authorization"] = "Bearer " .. key
    end
    return { url = settings:get("base_url"):gsub("/+$", "") .. "/models", method = "GET", headers = headers }
end

-- Model ids of an OpenAI-style model list ({data = {{id = ...}, ...}}), in
-- the order given: a provider puts the newest or the best first.
function Provider.modelIds(data)
    local ids, seen = {}, {}
    if type(data) == "table" and type(data.data) == "table" then
        for _, m in ipairs(data.data) do
            if type(m) == "table" and type(m.id) == "string" and m.id ~= "" and not seen[m.id] then
                seen[m.id] = true
                ids[#ids + 1] = m.id
            end
        end
    end
    return ids
end

--[[ Outcome of buildModelsRequest: { ok, ids } or a parse() failure. ]]
function Provider.parseModels(raw)
    local res = JsonUtil.decode(raw)
    if type(res) ~= "table" or tonumber(res.code) ~= 200 then
        return Provider.parse(raw)
    end
    local ids = Provider.modelIds(JsonUtil.decode(res.body))
    if #ids == 0 then
        return { ok = false, kind = "bad_response", message = _("Nhà cung cấp không trả danh sách model.") }
    end
    return { ok = true, ids = ids }
end

-- Runs in the subprocess (or inline in blocking mode). Never throws.
function Provider.perform(req)
    local ok, out = pcall(function()
        local ltn12 = require("ltn12")
        local socket = require("socket")
        local socketutil = require("socketutil")
        local requester
        if req.url:match("^https://") then
            requester = require("ssl.https")
        else
            requester = require("socket.http")
        end
        local sink = {}
        socketutil:set_timeout(Provider.BLOCK_TIMEOUT, Provider.TOTAL_TIMEOUT)
        local code, headers, status = socket.skip(1, requester.request{
            url = req.url,
            method = req.method or "POST",
            headers = req.headers,
            source = req.body and ltn12.source.string(req.body) or nil,
            sink = ltn12.sink.table(sink),
        })
        socketutil:reset_timeout()
        if headers == nil then
            return { network_error = tostring(code or status or "unknown") }
        end
        return {
            code = tonumber(code),
            body = table.concat(sink),
            retry_after = tonumber(headers["retry-after"]),
        }
    end)
    if not ok then
        out = { network_error = tostring(out) }
    end
    return JsonUtil.encode(out) or '{"network_error":"encode failed"}'
end

function Provider.errorMessage(body)
    local data = JsonUtil.decode(body)
    if type(data) == "table" then
        -- Gemini's compat endpoint may wrap the error object in an array.
        if data[1] and type(data[1]) == "table" then data = data[1] end
        local err = data.error
        if type(err) == "table" and type(err.message) == "string" then
            return err.message
        elseif type(err) == "string" then
            return err
        elseif type(data.message) == "string" then
            return data.message
        end
    end
    if type(body) == "string" and body ~= "" then
        return body:sub(1, 300)
    end
    return ""
end

local function messageText(message)
    if type(message) ~= "table" then return nil end
    local content = message.content
    if type(content) == "string" then return content end
    if type(content) == "table" then
        local parts = {}
        for _, part in ipairs(content) do
            if type(part) == "table" and type(part.text) == "string" then
                parts[#parts + 1] = part.text
            end
        end
        if #parts > 0 then return table.concat(parts) end
    end
    return nil
end

--[[ Returns { ok, text, usage = {input, output}, kind, message, retry_after }
kind is one of: network, auth, rate, transient, bad_request, bad_response ]]
function Provider.parse(raw)
    local res = JsonUtil.decode(raw)
    if not res then
        return { ok = false, kind = "network", message = _("Không nhận được phản hồi.") }
    end
    if res.network_error then
        return { ok = false, kind = "network", message = res.network_error }
    end
    local code = tonumber(res.code) or 0
    if code == 200 then
        local data = JsonUtil.decode(res.body)
        if type(data) == "table" and data.error ~= nil and data.choices == nil then
            -- An error after a 200 was already sent: the readalong server does
            -- this when its engine fails late (error.type rate/auth/busy/error),
            -- some proxies when the upstream fails. Treat it like the status it
            -- could not send, not as a bad answer that uses up an attempt.
            local t = type(data.error) == "table" and data.error.type
            local kind = (t == "rate" and "rate") or (t == "auth" and "auth") or "transient"
            return { ok = false, kind = kind, message = Provider.errorMessage(res.body) }
        end
        local text = data and data.choices and data.choices[1]
            and messageText(data.choices[1].message)
        if not text or text == "" then
            return { ok = false, kind = "bad_response",
                     message = _("Phản hồi không có nội dung.") }
        end
        local usage = { input = 0, output = 0 }
        if type(data.usage) == "table" then
            usage.input = tonumber(data.usage.prompt_tokens) or 0
            usage.output = tonumber(data.usage.completion_tokens) or 0
        end
        return { ok = true, text = text, usage = usage }
    end
    local message = Provider.errorMessage(res.body)
    local kind
    if code == 401 or code == 402 or code == 403 then
        kind = "auth"
    elseif code == 429 then
        kind = "rate"
    elseif code == 400 or code == 404 or code == 413 or code == 422 then
        kind = "bad_request"
    else
        kind = "transient"
    end
    return { ok = false, kind = kind, code = code, message = message,
             retry_after = tonumber(res.retry_after) }
end

return Provider
