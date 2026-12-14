local json = require("json")

local worker_output
local http_responses = {}
local http_requests = {}

package.preload["ltn12"] = function()
    return {
        source = {
            string = function(value)
                local sent = false
                return function()
                    if sent then return nil end
                    sent = true
                    return value
                end
            end,
        },
    }
end

package.preload["socket.http"] = function()
    return {
        request = function(request)
            http_requests[#http_requests + 1] = request
            local response = assert(table.remove(http_responses, 1), "missing mock HTTP response")
            if request.sink and response.body then request.sink(response.body) end
            return 1, response.code or 200, response.headers or {}, "OK"
        end,
    }
end

package.preload["socketutil"] = function()
    return {
        set_timeout = function() end,
        reset_timeout = function() end,
        table_sink = function(target)
            return function(chunk)
                if chunk then target[#target + 1] = chunk end
                return 1
            end
        end,
    }
end

package.preload["ffi/util"] = function()
    return {
        runInSubProcess = function(fn)
            worker_output = nil
            fn(nil, 77)
            return 123, 77
        end,
        writeToFD = function(_, value) worker_output = value end,
        isSubProcessDone = function() return true end,
        readAllFromFD = function() return worker_output end,
    }
end

package.preload["ui/uimanager"] = function()
    return {
        preventStandby = function() end,
        allowStandby = function() end,
        scheduleIn = function(_, _, callback) callback() end,
    }
end

local WebClient = require("weread_sync/web_client")

local function make_settings()
    return {
        cookies = { wr_skey = "oldSessionToken123", wr_vid = "vid-1" },
        getWebCookies = function(self) return self.cookies end,
        setWebCookies = function(self, cookies)
            local copy = {}
            for key, value in pairs(cookies or {}) do copy[key] = value end
            self.cookies = copy
        end,
    }
end

-- Successful renewal commits the staged Set-Cookie only after succ=true.
local settings = make_settings()
local client = WebClient:new(settings, { timeout = 8 })
http_responses = {{
    body = '{"succ":true}',
    headers = { ["set-cookie"] = "wr_skey=renewedToken123; Path=/; HttpOnly" },
}}
local renewal_ok, renewal_err
client:renewCookieAsync(function(ok, err)
    renewal_ok, renewal_err = ok, err
end)
assert(renewal_ok == true, tostring(renewal_err))
assert(settings.cookies.wr_skey == "renewedToken123")
assert(http_requests[1].headers.Cookie:find("wr_skey=oldSessionToken123", 1, true))

-- A rejected renewal must not persist Set-Cookie from the failed response.
local failed_settings = make_settings()
local failed_client = WebClient:new(failed_settings, { timeout = 8 })
http_responses = {{
    body = '{"succ":false,"errCode":1}',
    headers = { ["set-cookie"] = "wr_skey=mustNotBeSaved123; Path=/" },
}}
local failed_ok, failed_err
failed_client:renewCookieAsync(function(ok, err)
    failed_ok, failed_err = ok, err
end)
assert(failed_ok == nil and failed_err == "cookie_renewal_rejected")
assert(failed_settings.cookies.wr_skey == "oldSessionToken123")

print("web_client_spec: OK")
