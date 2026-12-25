-- Shared HTTP utilities for Kindle / KOReader LuaSocket compatibility.
-- Provides safe status-code checking (never compares strings to numbers)
-- and safe IPv4-first handling for plain HTTP requests without interfering
-- with TLS/SSL wrapping on HTTPS requests.
local HttpUtil = {}

function HttpUtil.isOkStatus(code)
    local n = tonumber(code)
    return n ~= nil and n >= 200 and n < 300
end

local function is_https_url(url)
    return tostring(url or ""):lower():sub(1, 8) == "https://"
end

function HttpUtil.requestIPv4(http, socketutil, req, block_timeout, total_timeout)
    local bt = tonumber(block_timeout) or 12
    local tt = total_timeout
    if tt == nil then tt = bt end

    -- Never override req.create with plain socket.tcp4 on HTTPS URLs:
    -- LuaSec/KOReader uses create() to wrap TLS, so overriding it risks
    -- breaking or bypassing SSL handshakes.
    if not is_https_url(req and req.url) then
        local ok_sock, socket = pcall(require, "socket")
        local tcp4 = ok_sock and type(socket) == "table" and type(socket.tcp4) == "function" and socket.tcp4 or nil
        if tcp4 then
            local req4 = {}
            for k, v in pairs(req) do req4[k] = v end
            req4.create = tcp4
            if socketutil and type(socketutil.set_timeout) == "function" then
                socketutil:set_timeout(bt, tt)
            end
            local ok, res, code, headers, status = pcall(http.request, req4)
            if socketutil and type(socketutil.reset_timeout) == "function" then
                socketutil:reset_timeout()
            end
            -- Only accept tcp4 result when it actually succeeded or returned a real HTTP status code.
            if ok and res and tonumber(code) ~= nil then
                return true, res, code, headers, status
            end
        end
    end

    if socketutil and type(socketutil.set_timeout) == "function" then
        socketutil:set_timeout(bt, tt)
    end
    local ok, res, code, headers, status = pcall(http.request, req)
    if socketutil and type(socketutil.reset_timeout) == "function" then
        socketutil:reset_timeout()
    end
    return ok, res, code, headers, status
end

return HttpUtil
