-- Asynchronous Web Reader progress upload pipeline.
-- Official Gateway supplies metadata, chapter catalog and cloud progress.
-- Web Reader is used only for the progress-write operation.
local Report = require("weread_sync/report")
local HttpUtil = require("weread_sync/http_util")

local ok_json, json = pcall(require, "json")
if not ok_json then json = require("rapidjson") end

local Uploader = {}
Uploader.__index = Uploader

local function encode(value)
    if json.encode then return json.encode(value) end
    return json:encode(value)
end

local function decode(value)
    if json.decode then return json.decode(value) end
    return json:decode(value)
end

-- Match the upstream response_body/response_accepted contract:
-- an outer synckey is meaningful even when a data object is also present.
local function response_body(result)
    if type(result) ~= "table" then return result end
    if result.succ ~= nil or result.synckey ~= nil then return result end
    if type(result.data) == "table" then return result.data end
    if type(result.result) == "table" then return result.result end
    return result
end

local function accepted(result)
    local body = response_body(result)
    if type(body) ~= "table" then return false end
    if body.succ == true or tonumber(body.succ) == 1 then return true end
    if body.synckey ~= nil then return true end
    local error_code = body.errCode or body.errcode or body.errorCode
        or result.errCode or result.errcode or result.errorCode
    if error_code ~= nil then return false end
    return false
end

local function retryable_context_error(err)
    err = tostring(err or "")
    return err:find("reader_page_failed", 1, true) ~= nil
        or err:find("reader_state_failed", 1, true) ~= nil
        or err:find("reader_context_incomplete", 1, true) ~= nil
        or err:find("reader_book_id_mismatch", 1, true) ~= nil
end

function Uploader:new(reader_context, web_client)
    return setmetatable({
        reader_context = assert(reader_context),
        web_client = assert(web_client),
        busy = false,
    }, self)
end

function Uploader:upload(book_id, position, callback, options)
    assert(type(callback) == "function", "callback is required")
    if self.busy then callback(nil, "upload_busy"); return false end
    book_id = tostring(book_id or "")
    if book_id == "" then callback(nil, "missing_book_id"); return false end
    if type(position) ~= "table" then
        callback(nil, "missing_local_position")
        return false
    end

    options = options or {}
    local elapsed_seconds = tonumber(options.elapsed_seconds)
    if elapsed_seconds == nil then elapsed_seconds = tonumber(position.elapsed_seconds) end
    elapsed_seconds = math.max(0, math.min(4 * 60 * 60,
        math.floor(elapsed_seconds or 0)))

    self.busy = true
    local finished = false
    local function finish(result, err)
        if finished then return end
        finished = true
        self.busy = false
        callback(result, err)
    end

    local function send_with_context(context)
        if context.book_id ~= nil and tostring(context.book_id) ~= book_id then
            finish(nil, "context_book_id_mismatch")
            return
        end

        local ok_enter, enter_payload = pcall(Report.buildEnter, context, position)
        if not ok_enter then
            finish(nil, "enter_payload_failed: " .. tostring(enter_payload))
            return
        end
        local ok_report, report_payload = pcall(Report.build, context, position, elapsed_seconds)
        if not ok_report then
            finish(nil, "report_payload_failed: " .. tostring(report_payload))
            return
        end

        local function post_payload(payload, stage, next_step)
            local request_options = {
                method = "POST",
                body = encode(payload),
                content_type = "application/json;charset=UTF-8",
                accept = "application/json, text/plain, */*",
                referer = context.reader_url,
                timeout = 8,
            }
            local function on_response(raw, request_err, code)
                if not raw or not HttpUtil.isOkStatus(code) then
                    finish(nil, stage .. "_transport_failed: "
                        .. tostring(request_err or ("HTTP " .. tostring(code))))
                    return
                end
                local ok, response = pcall(decode, raw)
                if not ok or type(response) ~= "table" then
                    finish(nil, stage .. "_invalid_json_response")
                    return
                end
                if not accepted(response) then
                    finish(nil, stage .. "_rejected")
                    return
                end
                if next_step then
                    next_step(response)
                else
                    finish({
                        accepted = true,
                        book_id = book_id,
                        response = response,
                        progress = tonumber(position.percent)
                            or (tonumber(position.fraction) or 0) * 100,
                        rt = elapsed_seconds,
                    })
                end
            end
            local ok, request_err = pcall(
                self.web_client.requestAsync,
                self.web_client,
                "https://weread.qq.com/web/book/read",
                request_options,
                on_response
            )
            if not ok then
                finish(nil, stage .. "_request_exception: " .. tostring(request_err))
            end
        end

        -- Establish the reader session first, then report progress with
        -- the real elapsed reading time. Reporting rt=0 left the server
        -- record unmaintained (progress=0) in live testing.
        post_payload(enter_payload, "enter_read", function()
            post_payload(report_payload, "progress_report", nil)
        end)
    end

    local function fetch_context(retried_after_renewal)
        local function on_context(context, context_err)
            if context then
                send_with_context(context)
                return
            end
            if not retried_after_renewal and retryable_context_error(context_err) then
                local ok, renewal_err = pcall(
                    self.web_client.renewCookieAsync,
                    self.web_client,
                    function(renewed, renewal_err)
                        if not renewed then
                            finish(nil, "reader_context_failed: " .. tostring(context_err)
                                .. "; cookie_renewal_failed: " .. tostring(renewal_err))
                            return
                        end
                        fetch_context(true)
                    end
                )
                if not ok then
                    finish(nil, "cookie_renewal_exception: " .. tostring(renewal_err))
                end
                return
            end
            finish(nil, "reader_context_failed: " .. tostring(context_err))
        end
        local ok, fetch_err = pcall(
            self.reader_context.fetch,
            self.reader_context,
            book_id,
            on_context
        )
        if not ok then
            finish(nil, "reader_context_exception: " .. tostring(fetch_err))
        end
    end

    fetch_context(false)
    return true
end

return Uploader
