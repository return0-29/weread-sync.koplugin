-- QR login spec: the unified authorization flow.
--
-- Covers the safety-critical part of the flow: only the official
-- /api/skills/apikeyGet response may produce a Skill API Key, it must carry
-- the wrk- prefix, and it must never be derived from Web Reader cookies.

local saved = {}
local function stub(name, factory)
    saved[name] = { preload = package.preload[name], loaded = package.loaded[name] }
    package.preload[name] = factory
    package.loaded[name] = nil
end
local function restore()
    for name, prev in pairs(saved) do
        package.preload[name] = prev.preload
        package.loaded[name] = prev.loaded
    end
    saved = {}
end

stub("logger", function() return { warn = function() end, err = function() end } end)
stub("gettext", function() return function(text) return text end end)
stub("ui/uimanager", function()
    return {
        scheduleIn = function() end,
        show = function() end,
        close = function() end,
    }
end)
stub("ui/widget/qrmessage", function() return { new = function(_, opts) return opts end } end)
stub("ui/widget/infomessage", function() return { new = function(_, opts) return opts end } end)
stub("ui/widget/inputdialog", function()
    return { new = function(_, opts) return setmetatable(opts, { __index = {
        getInputText = function() return "" end,
        onShowKeyboard = function() end,
    } }) end }
end)
stub("device", function() return { screen = { getWidth = function() return 600 end, getHeight = function() return 800 end } } end)

-- The JSON module is provided by the test runtime (KOReader / Fengari), exactly
-- like the other specs. Do not stub it: qr_login falls back to rapidjson when
-- json is unavailable, so a correct decoder must come from the environment.

local QRLogin = require("weread_sync/qr_login")

-- ── API Key extraction: never fabricate, never reuse cookies ───────────────
assert(QRLogin.extract_api_key(nil) == nil)
assert(QRLogin.extract_api_key("not a table") == nil)
assert(QRLogin.extract_api_key({}) == nil)
assert(QRLogin.extract_api_key({ isEmpty = true }) == nil)
assert(QRLogin.extract_api_key({ apikey = "" }) == nil)
assert(QRLogin.extract_api_key({ apikey = "not-a-key" }) == nil)
assert(QRLogin.extract_api_key({ apikey = "wr_vid=12345" }) == nil)
assert(QRLogin.extract_api_key({ apikey = "wrk-" }) == nil)
assert(QRLogin.extract_api_key({ apikey = " wrk-ABC123 " }) == "wrk-ABC123")
assert(QRLogin.extract_api_key({ apikey = "wrk-NVbXuyyHTDaMjpfT5UbjdFAA" })
    == "wrk-NVbXuyyHTDaMjpfT5UbjdFAA")

-- ── Unified completion: Web Reader cookies + Skill API Key + shelf check ────
local settings_data = {}
local settings = {
    get = function(_, key, default) return settings_data[key] or default end,
    set = function(_, key, value) settings_data[key] = value end,
    setApiKey = function(_, key) settings_data.api_key = key end,
    setWebCookies = function(_, cookies) settings_data.web_cookies = cookies end,
    getWebCookies = function() return settings_data.web_cookies or {} end,
}

local requests = {}
local client = {
    requestAsync = function(_, url, options, callback)
        requests[#requests + 1] = { url = url, options = options }
        if url:find("/api/skills/apikeyGet", 1, true) then
            callback('{"apikey":"wrk-TESTKEY123"}', nil, 200, {}, url, options.cookie_jar)
        else
            callback("{}", nil, 200, {}, url, options.cookie_jar)
        end
    end,
}

local shelf_checked = false
local host = {
    showInfo = function() end,
    api = {
        getShelfAsync = function(_, callback)
            shelf_checked = true
            callback({ books = {} })
        end,
    },
}

local login = QRLogin:new(host, client, settings)
login.generation = 1
login.login_cookies = { wr_fp = "fp" }

local result = {
    webLoginVid = "100000001",
    accessToken = "skey-value",
    refreshToken = "refresh-value",
}
login:_complete(result, 1)

assert(settings_data.web_cookies.wr_vid == "100000001")
assert(settings_data.web_cookies.wr_skey == "skey-value")
assert(settings_data.api_key == "wrk-TESTKEY123")
assert(shelf_checked == true)
assert(#requests == 1)
assert(requests[1].url == "https://weread.qq.com/api/skills/apikeyGet")
assert(requests[1].options.headers["x-vid"] == "100000001")
assert(requests[1].options.headers["x-skey"] == "skey-value")

-- A missing key from the endpoint must not invent one from the cookies.
settings_data = {}
requests = {}
local login2 = QRLogin:new(host, { requestAsync = function(_, url, _, callback)
    callback('{"isEmpty":true}', nil, 200, {}, url, {})
end }, settings)
login2.generation = 1
login2.login_cookies = { wr_fp = "fp", wr_vid = "v", wr_skey = "s" }
login2:_complete(result, 1)
assert(settings_data.api_key == nil, "a cookie must never be reused as an API Key")

-- ── 扫码提示带 2 秒超时，自动消失 ──────────────────────────────────────
local infos = {}
local host2 = {
    showInfo = function(_, message, timeout)
        infos[#infos + 1] = { message = message, timeout = timeout }
    end,
}
local login3 = QRLogin:new(host2, client, settings)
login3:_message("测试提示")
assert(#infos == 1)
assert(infos[1].message == "测试提示")
assert(infos[1].timeout == 2, "扫码登录提示应在 2 秒后自动消失")

print("qr_login_spec: OK")
restore()
