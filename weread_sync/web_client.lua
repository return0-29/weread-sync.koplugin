-- Minimal authenticated Web Reader transport. Separate from the read-only
-- Skill Gateway. Never log or display Cookie values.
local ltn12 = require("ltn12")
local http = require("socket.http")
local socketutil = require("socketutil")
local Cookie = require("weread_sync/cookie")
local Protocol = require("weread_sync/protocol")
local HttpUtil = require("weread_sync/http_util")

local ok_json, json = pcall(require, "json")
if not ok_json then ok_json, json = pcall(require, "rapidjson") end

local Client = {}
Client.__index = Client
local BASE = "https://weread.qq.com"

local function encode(value)
    if not ok_json then error("JSON module unavailable") end
    if json.encode then return json.encode(value) end
    return json:encode(value)
end

local function decode(value)
    if not ok_json then error("JSON module unavailable") end
    if json.decode then return json.decode(value) end
    return json:decode(value)
end

local function header(headers, name)
    for key, value in pairs(headers or {}) do
        if tostring(key):lower() == name:lower() then return value end
    end
end

local function is_weread_url(url)
    local host = tostring(url or ""):match("^https?://([^/]+)")
    if not host then return false end
    host = host:lower():gsub(":%d+$", "")
    return host == "weread.qq.com" or host:sub(-#".weread.qq.com") == ".weread.qq.com"
end
local function replace_table(target, source)
    for key in pairs(target) do target[key] = nil end
    for key, value in pairs(source or {}) do target[key] = value end
end

function Client:new(settings, options)
    options = options or {}
    return setmetatable({
        settings = settings,
        timeout = tonumber(options.timeout) or 8,
    }, self)
end

function Client:request(url, options)
    options = options or {}
    local body = options.body
    local response = {}
    local headers = {
        ["User-Agent"] = Protocol.USER_AGENT or "Mozilla/5.0",
        ["Accept"] = options.accept or "application/json, text/plain, */*",
        ["Referer"] = options.referer or BASE .. "/",
    }
    -- cookie_jar allows isolated login flows. Normal requests use the saved jar.
    local jar = options.cookie_jar or self.settings:getWebCookies()
    local cookie_header = Cookie.toHeader(jar)
    if cookie_header ~= "" and options.skip_cookie ~= true and is_weread_url(url) then
        headers.Cookie = cookie_header
    end
    if body then
        headers["Content-Type"] = options.content_type or "application/json;charset=UTF-8"
        headers["Content-Length"] = tostring(#body)
        headers.Origin = BASE
    end
    for key, value in pairs(options.headers or {}) do headers[key] = value end

    local timeout = tonumber(options.timeout) or self.timeout
    -- socketutil:set_timeout(block, total). The second argument is a *total*
    -- timeout enforced by the custom sink once the first chunk arrives: for a
    -- long-poll call (the QR login getLoginInfo the official page keeps open
    -- for up to 60 s) the user may take longer than `timeout` to scan and
    -- confirm, and the success response would then be discarded by the sink
    -- (SINK_TIMEOUT_CODE). The server never re-sends that confirmation, so the
    -- login silently stalls after a successful scan. Disable the total timeout
    -- for long-poll calls; the per-receive block timeout still bounds a stuck
    -- connection.
    local total_timeout = options.long_poll and -1 or timeout
    local ok, success, code, response_headers, status = HttpUtil.requestIPv4(http, socketutil, {
        url = url,
        method = options.method or (body and "POST" or "GET"),
        source = body and ltn12.source.string(body) or nil,
        sink = socketutil.table_sink(response),
        headers = headers,
        redirect = false,
    }, timeout, total_timeout)

    local set_cookie = header(response_headers, "set-cookie")
    if set_cookie and is_weread_url(url) then
        local updated = Cookie.mergeSetCookie(jar, set_cookie)
        if options.cookie_jar then
            replace_table(options.cookie_jar, updated)
        end
        if options.persist_cookies ~= false then
            self.settings:setWebCookies(updated)
        end
    end

    if not ok then return nil, nil, nil, tostring(success) end
    if not success then
        return nil, tonumber(code), response_headers, tostring(status or code or "network error")
    end
    return table.concat(response), tonumber(code), response_headers, status
end

function Client:requestJSON(url, options)
    local body, code, headers, err = self:request(url, options)
    if not body then return nil, err or ("HTTP " .. tostring(code)) end
    if not HttpUtil.isOkStatus(code) then
        return nil, "HTTP " .. tostring(code)
    end
    local ok, result = pcall(decode, body)
    if not ok or type(result) ~= "table" then return nil, "Invalid JSON response" end
    return result, nil, headers
end

function Client:renewCookie()
    local renewal_url = BASE .. "/web/login/renewal"
    local result, err, headers = self:requestJSON(renewal_url, {
        method = "POST",
        body = encode({ rq = "%2Fweb%2Fbook%2Fread", ql = false }),
        persist_cookies = false,
    })
    if not result then return nil, err end
    if result.succ ~= true and tonumber(result.succ) ~= 1 then
        return nil, "Cookie renewal was rejected"
    end
    local set_cookie = header(headers, "set-cookie")
    if set_cookie then
        local updated = Cookie.mergeSetCookie(self.settings:getWebCookies(), set_cookie)
        self.settings:setWebCookies(updated)
    end
    return true
end

function Client:renewCookieAsync(callback)
    -- Stage Set-Cookie changes in an isolated jar. The upstream implementation
    -- persists renewal cookies only after the response explicitly confirms succ.
    local staged_cookies = {}
    for key, value in pairs(self.settings:getWebCookies() or {}) do
        staged_cookies[key] = value
    end

    self:requestAsync(BASE .. "/web/login/renewal", {
        method = "POST",
        body = encode({ rq = "%2Fweb%2Fbook%2Fread", ql = false }),
        referer = BASE .. "/",
        cookie_jar = staged_cookies,
        persist_cookies = false,
        timeout = 8,
    }, function(raw, request_err, code, headers, final_url, renewed_cookies)
        if not raw or not HttpUtil.isOkStatus(code) then
            callback(nil, request_err or ("HTTP " .. tostring(code)))
            return
        end
        local ok, result = pcall(decode, raw)
        if not ok or type(result) ~= "table" then
            callback(nil, "invalid_cookie_renewal_response")
            return
        end
        if result.succ ~= true and tonumber(result.succ) ~= 1 then
            callback(nil, "cookie_renewal_rejected")
            return
        end
        self.settings:setWebCookies(renewed_cookies or staged_cookies)
        callback(true)
    end)
end


function Client:getReaderPage(book_id)
    local url = Protocol.reader_url(book_id)
    local body, code, _, err = self:request(url, {
        accept = "text/html,application/xhtml+xml,*/*",
        referer = BASE .. "/",
    })
    if not body then return nil, err end
    if not HttpUtil.isOkStatus(code) then return nil, "Reader page HTTP " .. tostring(code) end
    return body, url
end

function Client:getWebProgress(book_id)
    local url = BASE .. "/web/book/getProgress?bookId=" .. Protocol.urlencode(book_id)
        .. "&_=" .. tostring(os.time() * 1000)
    return self:requestJSON(url, { referer = Protocol.reader_url(book_id) })
end

function Client:reportRead(payload, reader_url)
    if type(payload) ~= "table" then return nil, "Missing report payload" end
    local safe = {}
    for key, value in pairs(payload) do safe[key] = value end
    safe.rt = math.max(0, math.min(4 * 60 * 60, math.floor(tonumber(safe.rt) or 0)))
    local result, err = self:requestJSON(BASE .. "/web/book/read", {
        method = "POST",
        body = encode(safe),
        referer = reader_url or BASE .. "/",
    })
    if not result then return nil, err end
    if result.succ == true or tonumber(result.succ) == 1 or result.synckey ~= nil then
        return result
    end
    return nil, "WeRead did not accept the reading progress report"
end

local function resolve_url(base, location)
    if type(location) ~= "string" or location == "" then return nil end
    if location:match("^https?://") then return location end
    local origin = tostring(base):match("^(https?://[^/]+)")
    if not origin then return location end
    if location:sub(1, 1) == "/" then return origin .. location end
    local directory = tostring(base):match("^(.*)/[^/]*$") or origin
    return directory .. "/" .. location
end

function Client:requestFollow(url, options, max_redirects)
    options = options or {}
    max_redirects = tonumber(max_redirects) or 5
    local current = url
    local opts = {}
    for k, v in pairs(options) do opts[k] = v end
    for _ = 0, max_redirects do
        local body, code, headers, err = self:request(current, opts)
        if not body then return nil, code, headers, err end
        local location = header(headers, "location")
        if code == 301 or code == 302 or code == 303 or code == 307 or code == 308 then
            if not location then return nil, code, headers, "Redirect response missing Location" end
            current = resolve_url(current, location)
            if code == 303 or ((code == 301 or code == 302) and opts.method == "POST") then
                opts.method, opts.body = "GET", nil
            end
            opts.referer = url
        else
            return body, code, headers, nil, current
        end
    end
    return nil, nil, nil, "Too many redirects"
end

-- Execute HTTP in a forked worker; callbacks always return on the UI thread.
-- The response body travels back through a temporary file (see
-- weread_sync/subprocess) so a large reader page cannot deadlock the pipe.
function Client:requestAsync(url, options, callback)
    local Subprocess = require("weread_sync/subprocess")
    -- The worker watchdog must outlive the socket timeout. Long-poll calls
    -- (QR login) use a much larger timeout and need a matching worker budget.
    local request_timeout = tonumber(options and options.timeout) or self.timeout
    local worker_seconds = math.max(20, request_timeout + 10)
    return Subprocess.run(function()
        local result, status, response_headers, request_error, resolved
        if options and options.follow_redirects then
            result, status, response_headers, request_error, resolved =
                self:requestFollow(url, options, options.max_redirects)
        else
            result, status, response_headers, request_error =
                self:request(url, options)
        end
        local jar = options and options.cookie_jar or self.settings:getWebCookies()
        return {
            ok = true, body = result, code = status, headers = response_headers,
            error = request_error, final_url = resolved, cookies = jar,
        }
    end, function(packet, err)
        if not packet then
            callback(nil, err or "Background request failed")
            return
        end
        if type(packet.cookies) == "table"
            and (not options or options.persist_cookies ~= false) then
            self.settings:setWebCookies(packet.cookies)
        end
        if not packet.ok then
            callback(nil, packet.error or "Background request failed")
        elseif not packet.body then
            callback(nil, packet.error or ("HTTP " .. tostring(packet.code)))
        else
            callback(packet.body, nil, packet.code, packet.headers, packet.final_url, packet.cookies)
        end
    end, worker_seconds)
end

return Client
