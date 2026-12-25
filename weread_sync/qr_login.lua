local HttpUtil = require("weread_sync/http_util")
-- Unified WeRead authorization: QR login with an isolated temporary Cookie jar.
-- One scan authenticates the Web Reader session (wr_vid / wr_skey / wr_rt) and
-- then exchanges that session for the official Skills API Key (wrk-...).
local QRMessage = require("ui/widget/qrmessage")
local InputDialog = require("ui/widget/inputdialog")
local InfoMessage = require("ui/widget/infomessage")
local UIManager = require("ui/uimanager")
local Device = require("device")
local _ = require("gettext")
local Cookie = require("weread_sync/cookie")
local Protocol = require("weread_sync/protocol")
local Crypto = require("weread_sync/crypto")

local ok_json, json = pcall(require, "json")
if not ok_json then ok_json, json = pcall(require, "rapidjson") end

local QRLogin = {}
QRLogin.__index = QRLogin

local BASE = "https://weread.qq.com"
local SKILLS_PAGE = BASE .. "/r/weread-skills"
local LOGIN_UID = BASE .. "/api/auth/getLoginUid"
local LOGIN_INFO = BASE .. "/api/auth/getLoginInfo"
-- Official Skills page endpoint that returns the wrk- prefixed API Key for the
-- currently authenticated Web Reader session. We call it, never build a key.
local SKILL_API_KEY = BASE .. "/api/skills/apikeyGet"
local SESSION_SECONDS = 300

local function decode(text)
    if not ok_json then error("JSON module unavailable") end
    if json.decode then return json.decode(text) end
    return json:decode(text)
end

local function encode_error(err)
    return tostring(err or "Unknown error"):gsub("[%c]+", " "):sub(1, 240)
end

-- The Skills page returns the key in the "apikey" field (see the official
-- /api/skills/apikeyGet contract). Accept a few casing variants defensively,
-- but never fabricate a key: only a non-empty wrk- string is trusted.
local function extract_api_key(data)
    if type(data) ~= "table" then return nil end
    local key = data.apikey or data.apiKey or data.api_key
    if type(key) ~= "string" or key == "" then return nil end
    key = key:gsub("^%s+", ""):gsub("%s+$", "")
    if not key:match("^wrk%-%S") then return nil end
    return key
end

function QRLogin:new(host, client, settings)
    return setmetatable({
        host = host,
        client = client,
        settings = settings,
        generation = 0,
        started_at = nil,
        uid = nil,
        login_cookies = nil,
        qr_dialog = nil,
        otp_dialog = nil,
        busy = false,
        programmatic_close = false,
    }, self)
end

function QRLogin:_message(message)
    -- 扫码登录过程中的瞬时提示：2 秒后自动消失，避免长时间遮挡二维码。
    self.host:showInfo(message, 2)
end

function QRLogin:cancel()
    self.generation = self.generation + 1
    self.uid = nil
    self.login_cookies = nil
    self.started_at = nil
    self.busy = false
    if self.qr_dialog then
        local dialog = self.qr_dialog
        self.qr_dialog = nil
        self.programmatic_close = true
        UIManager:close(dialog)
        self.programmatic_close = false
    end
    if self.otp_dialog then
        local dialog = self.otp_dialog
        self.otp_dialog = nil
        UIManager:close(dialog)
    end
end

function QRLogin:_request_json(url, options, generation, callback)
    options = options or {}
    options.cookie_jar = self.login_cookies
    options.persist_cookies = false
    self.client:requestAsync(url, options, function(body, err, code, _headers, _final_url, cookies)
        if generation ~= self.generation then return end
        if type(cookies) == "table" then self.login_cookies = cookies end
        if not body then
            callback(nil, err or ("HTTP " .. tostring(code)))
            return
        end
        if not HttpUtil.isOkStatus(code) then
            callback(nil, "HTTP " .. tostring(code))
            return
        end
        local ok, data = pcall(decode, body)
        if not ok or type(data) ~= "table" then
            callback(nil, "Invalid JSON response")
            return
        end
        callback(data)
    end)
end

function QRLogin:start()
    self:cancel()
    local generation = self.generation
    self.started_at = os.time()

    local fingerprint = self.settings:get("web_fingerprint", "")
    if fingerprint == "" then
        fingerprint = Crypto.md5_hex(
            tostring(os.time()) .. ":" .. tostring(math.random()) .. ":" .. tostring({})
        )
        self.settings:set("web_fingerprint", fingerprint)
    end

    -- Never send the previously saved account Cookie jar during a new login.
    self.login_cookies = { wr_fp = fingerprint }
    self.client:requestAsync(SKILLS_PAGE, {
        method = "GET",
        follow_redirects = true,
        max_redirects = 5,
        referer = BASE .. "/",
        accept = "text/html,application/xhtml+xml,*/*",
        timeout = 8,
        cookie_jar = self.login_cookies,
        persist_cookies = false,
    }, function(body, err, code, _headers, _final_url, cookies)
        if generation ~= self.generation then return end
        if type(cookies) == "table" then self.login_cookies = cookies end
        if not body or not HttpUtil.isOkStatus(code) then
            self.login_cookies = nil
            self:_message(_("无法打开微信读书登录页面：") .. encode_error(err or ("HTTP " .. tostring(code))))
            return
        end
        self:_begin_uid(generation)
    end)
end

function QRLogin:_begin_uid(generation)
    self:_request_json(LOGIN_UID, {
        method = "GET",
        referer = SKILLS_PAGE,
        accept = "application/json, text/plain, */*",
        timeout = 8,
    }, generation, function(data, err)
        if not data then
            self.login_cookies = nil
            self:_message(_("获取扫码登录 UID 失败：") .. encode_error(err))
            return
        end
        if type(data.uid) ~= "string" or data.uid == "" then
            self.login_cookies = nil
            self:_message(_("微信读书没有返回有效的登录 UID。"))
            return
        end
        self.uid = data.uid
        self:_show_qr(generation)
    end)
end

function QRLogin:_show_qr(generation)
    local size = math.floor(math.min(Device.screen:getWidth(), Device.screen:getHeight()) * 0.72)
    local dialog
    dialog = QRMessage:new{
        title = _("微信读书扫码登录"),
        text = BASE .. "/web/confirm?uid=" .. Protocol.urlencode(self.uid),
        width = size,
        height = size,
        scale_factor = 0.9,
        dismiss_callback = function()
            if self.qr_dialog == dialog then self.qr_dialog = nil end
            if not self.programmatic_close and generation == self.generation then
                self:cancel()
                self:_message(_("已取消微信读书扫码登录。"))
            end
        end,
    }
    self.qr_dialog = dialog
    UIManager:show(dialog)
    local tip = InfoMessage:new{
        text = _("请用微信扫一扫二维码，然后在手机上点击「确认登录」。"),
        timeout = 2.5,
    }
    local original_tip_close = tip.onCloseWidget
    tip.onCloseWidget = function(widget)
        if original_tip_close then original_tip_close(widget) end
        UIManager:nextTick(function()
            pcall(UIManager.setDirty, UIManager, "all", "full")
        end)
    end
    UIManager:show(tip)
    UIManager:scheduleIn(0.5, function()
        if generation == self.generation then self:_poll(generation, nil) end
    end)
end

function QRLogin:_schedule_poll(generation)
    if generation ~= self.generation or not self.qr_dialog then return end
    UIManager:scheduleIn(1.5, function()
        if generation == self.generation then self:_poll(generation, nil) end
    end)
end

function QRLogin:_poll(generation, otp)
    if generation ~= self.generation or self.busy then return end
    if os.time() - (self.started_at or os.time()) > SESSION_SECONDS then
        self:cancel()
        self:_message(_("二维码已过期，请重新发起扫码登录。"))
        return
    end
    self.busy = true
    local url = LOGIN_INFO .. "?uid=" .. Protocol.urlencode(self.uid) .. "&otp="
        .. Protocol.urlencode(otp or "")
    -- getLoginInfo is a long-poll endpoint: the official login page keeps the
    -- request open for up to 60 s and the server answers the moment the user
    -- confirms the scan. Polling it with a short timeout misses the result (or
    -- forces the user to re-scan), which surfaces as "nothing happens after
    -- scanning". Match the official behaviour with a long timeout.
    --
    -- long_poll disables the transport's *total* timeout: if the user takes
    -- longer than the block timeout to scan and confirm, the success response
    -- must still be delivered instead of being dropped by the sink.
    self:_request_json(url, {
        method = "GET",
        referer = SKILLS_PAGE,
        accept = "application/json, text/plain, */*",
        timeout = 60,
        long_poll = true,
    }, generation, function(data, err)
        self.busy = false
        if generation ~= self.generation then return end
        if not data then
            self:_schedule_poll(generation)
            return
        end
        -- The official front-end tests `if (B.succeed)` (truthy). WeRead's API
        -- has returned the flag as boolean true, numeric 1, and string "1"
        -- across endpoints, so accept every equivalent form instead of a
        -- strict `== true` that would silently keep polling after a success.
        local succeed = data.succeed
        if succeed == true or succeed == 1 or succeed == "1" or succeed == "true" then
            self:_complete(data, generation)
            return
        end
        local code = tostring(data.logicCode or "")
        if code == "NEED_OTP" then
            self:_show_otp(generation, nil)
        elseif code == "LOGIN_TIMEOUT" or code == "OTP_EXPIRED" then
            self:cancel()
            self:_message(_("登录凭证已过期，请重新扫码。"))
        elseif code == "OTP_NOT_MATCH" then
            self:_show_otp(generation, _("验证码不正确，请重新输入。"))
        else
            self:_schedule_poll(generation)
        end
    end)
end

function QRLogin:_show_otp(generation, error_message)
    if self.qr_dialog then
        local qr = self.qr_dialog
        self.qr_dialog = nil
        self.programmatic_close = true
        UIManager:close(qr)
        self.programmatic_close = false
    end
    local dialog
    dialog = InputDialog:new{
        title = _("微信读书验证码"),
        input = "",
        input_type = "text",
        description = (error_message and (error_message .. "\n\n") or "")
            .. _("请输入手机微信读书页面显示的四位验证码。"),
        buttons = {{
            {
                text = _("取消"),
                id = "close",
                callback = function()
                    UIManager:close(dialog)
                    self.otp_dialog = nil
                    self:cancel()
                end,
            },
            {
                text = _("验证"),
                is_enter_default = true,
                callback = function()
                    local otp = tostring(dialog:getInputText() or ""):gsub("%s+", "")
                    if not otp:match("^%d%d%d%d$") then
                        self:_message(_("验证码必须是四位数字。"))
                        return
                    end
                    UIManager:close(dialog)
                    self.otp_dialog = nil
                    self:_poll(generation, otp)
                end,
            },
        }},
    }
    self.otp_dialog = dialog
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function QRLogin:_complete(result, generation)
    if generation ~= self.generation then return end
    if self.qr_dialog then
        local qr = self.qr_dialog
        self.qr_dialog = nil
        self.programmatic_close = true
        UIManager:close(qr)
        self.programmatic_close = false
    end
    -- webLoginVid is the documented field on the QR login flow; accept the
    -- shorter `vid` alias some endpoints return so a rename never blocks login.
    local vid = tostring(result.webLoginVid or result.vid or "")
    local skey = tostring(result.accessToken or result.skey or "")
    local refresh = tostring(result.refreshToken or "")
    if vid == "" or skey == "" then
        self:cancel()
        self:_message(_("登录成功响应缺少必要的会话凭证，无法保存登录状态。"))
        return
    end

    -- Replace the old account only after the new QR session is authenticated.
    local cookies = Cookie.merge(self.login_cookies or {}, {})
    cookies.wr_vid = vid
    cookies.wr_skey = skey
    cookies.wr_ql = "0"
    if refresh ~= "" then cookies.wr_rt = Protocol.urlencode(refresh) end
    self.settings:setWebCookies(cookies)
    self.settings:set("web_account", {
        user_vid = vid,
        login_method = "qr",
        login_time = os.time(),
    })
    -- Keep the authenticated jar for the Skills API Key exchange that follows.
    self.login_cookies = cookies
    self:_fetch_skill_api_key(generation, vid, skey)
end

-- After the Web Reader session is authenticated, the official Skills page
-- exposes the same wr_vid / wr_skey identity through /api/skills/apikeyGet and
-- returns the wrk- prefixed API Key. This is the programmatic equivalent of
-- clicking "获取 API Key" on https://weread.qq.com/r/weread-skills; we never
-- assemble a key from cookies or anywhere else.
function QRLogin:_fetch_skill_api_key(generation, vid, skey)
    self:_request_json(SKILL_API_KEY, {
        method = "GET",
        referer = SKILLS_PAGE,
        accept = "application/json, text/plain, */*",
        headers = {
            ["x-vid"] = vid,
            ["x-skey"] = skey,
        },
        timeout = 8,
    }, generation, function(data, err)
        if generation ~= self.generation then return end
        local api_key = extract_api_key(data)
        if not api_key then
            self:_finish(generation, nil, err or _("官方接口未返回 API Key"))
            return
        end
        self.settings:setApiKey(api_key)
        self:_verify_skill_api_key(generation)
    end)
end

-- Confirm the freshly saved Key can read the shelf (a lightweight round-trip
-- through the official Agent Gateway). Failure here does not discard the Key:
-- it is kept so the user can retry from the shelf without re-scanning.
function QRLogin:_verify_skill_api_key(generation)
    local api = self.host and self.host.api
    if type(api) ~= "table" or type(api.getShelfAsync) ~= "function" then
        self:_finish(generation, true, nil)
        return
    end
    local started, start_err = pcall(api.getShelfAsync, api, function(shelf, err)
        if generation ~= self.generation then return end
        if shelf then
            self:_finish(generation, true, nil)
        else
            self:_finish(generation, true, err or _("书架读取失败"))
        end
    end)
    if not started then
        self:_finish(generation, true, tostring(start_err))
    end
end

-- Single terminal state for the unified QR flow. It reports the Web Reader
-- session, the Skills API Key, and the shelf verification result together.
function QRLogin:_finish(generation, api_key, reason)
    if generation ~= self.generation then return end
    self.uid = nil
    self.login_cookies = nil
    self.started_at = nil

    local parts = { _("微信读书扫码登录成功。") }
    if api_key then
        parts[#parts + 1] = _("已获取并保存 Skill API Key。")
        if not reason then
            parts[#parts + 1] = _("书架读取验证通过。")
        else
            parts[#parts + 1] = _("书架验证未通过：") .. tostring(reason)
                .. _("（Key 已保存，可稍后直接打开书架重试。）")
        end
    else
        parts[#parts + 1] = _("已保存 Web Reader 登录 Cookie，支持双向进度同步。")
        parts[#parts + 1] = _("未能自动获取 Skill API Key：") .. tostring(reason)
        parts[#parts + 1] = _("请稍后在「手动设置 Skill API Key」中粘贴。")
    end
    -- 登录结果总结（多行），稍长一点但仍会自动消失，不长期占用屏幕。
    self.host:showInfo(table.concat(parts, "\n"), 2.5)
end

-- Exposed for the spec suite: the only place that decides what counts as a
-- valid API Key. It must come from the official endpoint as a wrk- string.
QRLogin.extract_api_key = extract_api_key

return QRLogin
