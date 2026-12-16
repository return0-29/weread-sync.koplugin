-- SimpleUI 首页模块：微信读书同步状态。
--
-- 一组可点击的状态行：Skill API Key、Web Reader 登录、自动检查开关、
-- 已绑定书籍数量，以及（阅读中）当前书籍的绑定情况。点击直接触发插件
-- 原有动作，不复制任何业务逻辑。

local CenterContainer = require("ui/widget/container/centercontainer")
local Device          = require("device")
local Geom            = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan  = require("ui/widget/horizontalspan")
local VerticalGroup   = require("ui/widget/verticalgroup")
local VerticalSpan    = require("ui/widget/verticalspan")
local Screen          = Device.screen
local _               = require("gettext")
local logger          = require("logger")

local Cookie  = require("weread_sync/cookie")
local Bridge  = require("weread_sync/simpleui_bridge")
local Widgets = require("weread_sync/simpleui_widgets")

local MODULE_ID = "weread_status"

local ROW_H = Screen:scaleBySize(34)
local ROW_GAP = Screen:scaleBySize(2)
local COL_GAP = Screen:scaleBySize(8)
local LEFT_RATIO = 0.58
local NOTICE_H = Screen:scaleBySize(72)

-- ---------------------------------------------------------------------------
-- 状态行
-- ---------------------------------------------------------------------------
local function countBindings(settings)
    local ok, bindings = pcall(settings.get, settings, "book_bindings", {})
    if not ok or type(bindings) ~= "table" then return 0 end
    local count = 0
    for _ in pairs(bindings) do count = count + 1 end
    return count
end

local function collectRows()
    local host = Bridge.host{ prefer = "fm" } or Bridge.host{ prefer = "reader" }
    if not host or type(host.settings) ~= "table" then return nil end
    local settings = host.settings
    local rows = {}

    local ok_key, api_key = pcall(settings.get, settings, "api_key", "")
    local has_key = ok_key and type(api_key) == "string" and api_key ~= ""
    rows[#rows + 1] = {
        title = _("Skill API Key"),
        value = has_key and _("已设置") or _("未设置"),
        run = function()
            if has_key then
                return Bridge.call("configureApiKey", { prefer = "fm" })
            end
            return Bridge.call("connectWeRead", { prefer = "fm" })
        end,
    }

    local ok_cookie, cookies = pcall(settings.getWebCookies, settings)
    local logged_in = ok_cookie and Cookie.hasLogin(cookies)
    rows[#rows + 1] = {
        title = _("Web Reader 登录"),
        value = logged_in and _("已登录") or _("未登录"),
        run = function() return Bridge.call("showWebSessionStatus", { prefer = "fm" }) end,
    }

    local ok_auto, auto = pcall(settings.get, settings, "auto_sync", false)
    local auto_on = ok_auto and auto == true
    rows[#rows + 1] = {
        title = _("自动检查并提示同步"),
        value = auto_on and _("已开启") or _("已关闭"),
        run = function() return Bridge.toggleAutoSync() end,
    }

    rows[#rows + 1] = {
        title = _("已绑定书籍"),
        value = string.format(_("%d 本"), countBindings(settings)),
        run = function() return Bridge.call("showBookShelf", { prefer = "fm" }) end,
    }

    local reader = Bridge.readerHost()
    if reader then
        local ok_pos, binding = pcall(function()
            return reader.settings:getBookBinding(reader.ui.document.file)
        end)
        local bound = ok_pos and type(binding) == "table" and binding or nil
        rows[#rows + 1] = {
            title = _("当前书籍"),
            value = bound and tostring(bound.title or bound.book_id or _("已绑定")) or _("未绑定"),
            run = function()
                local ok, err = pcall(reader.syncCurrentBook, reader)
                if not ok then return false, err end
                return true
            end,
        }
    end

    return rows
end

local function signature(rows)
    if not rows then return "no_host" end
    local parts = {}
    for index, row in ipairs(rows) do
        parts[index] = tostring(row.title) .. "=" .. tostring(row.value)
    end
    return table.concat(parts, "|")
end

-- ---------------------------------------------------------------------------
-- 构建
-- ---------------------------------------------------------------------------
local function buildRow(row, w, index, ctx)
    local ink = Bridge.ink(ctx)
    local style = Bridge.textStyle()
    local left_w = math.max(Screen:scaleBySize(80), math.floor(w * LEFT_RATIO))
    local right_w = math.max(Screen:scaleBySize(40), w - left_w - COL_GAP)

    local left = CenterContainer:new{
        dimen = Geom:new{ w = left_w, h = ROW_H },
        Bridge.makeText{
            text = row.title,
            face = Bridge.face(style.FS_BODY),
            fgcolor = ink.blk,
            max_width = left_w,
            alignment = "left",
        },
    }
    local right = CenterContainer:new{
        dimen = Geom:new{ w = right_w, h = ROW_H },
        Bridge.makeText{
            text = row.value,
            face = Bridge.face(style.FS_DETAIL),
            fgcolor = ink.sub,
            max_width = right_w,
            alignment = "right",
        },
    }
    local content = HorizontalGroup:new{
        align = "center",
        left,
        HorizontalSpan:new{ width = COL_GAP },
        right,
    }
    return Widgets.tappable(content, w, ROW_H, "TapWereadStatus" .. index, function()
        local ok, err = row.run()
        if not ok then
            logger.warn("weread_sync: simpleui status action failed", tostring(err))
            Bridge.notify(nil, _("微信读书插件当前不可用：") .. tostring(err))
        end
        Bridge.refreshScreens()
    end)
end

local function buildWidget(w, ctx)
    local rows = collectRows()
    local sig = signature(rows)

    if not rows then
        return Widgets.stamp(Widgets.notice(w, NOTICE_H, {
            { text = _("微信读书插件未加载") },
        }, nil, ctx), sig)
    end

    local group = VerticalGroup:new{ align = "left" }
    local stops = {}
    local height = 0
    for index, row in ipairs(rows) do
        if index > 1 then
            group[#group + 1] = VerticalSpan:new{ width = ROW_GAP }
            height = height + ROW_GAP
        end
        local widget = buildRow(row, w, index, ctx)
        group[#group + 1] = widget
        stops[#stops + 1] = { id = index, widget = widget }
        height = height + ROW_H
    end
    if ctx and ctx.kbStops then ctx.kbStops(MODULE_ID, stops) end

    return Widgets.stamp(group, sig)
end

-- ---------------------------------------------------------------------------
-- 模块描述符
-- ---------------------------------------------------------------------------
local M = {}

M.id          = MODULE_ID
M.name        = _("微信读书同步状态")
M.label       = _("微信读书同步状态")
M.category    = "shortcuts"
M.enabled_key = MODULE_ID .. "_enabled"
M.default_on  = false

function M.build(w, ctx)
    local ok, widget = pcall(buildWidget, w, ctx)
    if not ok then
        logger.warn("weread_sync: simpleui status module build failed", tostring(widget))
        return nil
    end
    return widget
end

--- Only consulted by SimpleUI releases before 3.2.
function M.getHeight(ctx)
    local rows = collectRows()
    local count = rows and #rows or 1
    return count * ROW_H + math.max(0, count - 1) * ROW_GAP
end

function M.onResume(content)
    local sig = signature(collectRows())
    if type(content) == "table" and content._weread_sig == sig then return false end
    return "rebuild"
end

function M.getMenuItems(ctx_menu)
    ctx_menu = ctx_menu or {}
    local refresh = ctx_menu.refresh
    local _lc = ctx_menu._ or _

    local items = {}

    items[#items + 1] = {
        text = _lc("打开微信读书书架"),
        callback = function() Bridge.call("showBookShelf", { prefer = "fm" }) end,
    }

    items[#items + 1] = {
        text = _lc("扫码连接微信读书"),
        callback = function() Bridge.call("connectWeRead", { prefer = "fm" }) end,
    }

    items[#items + 1] = {
        text = _lc("手动设置 Skill API Key"),
        callback = function() Bridge.call("configureApiKey", { prefer = "fm" }) end,
    }

    local Config = Bridge.config()
    if Config and type(Config.makeLabelToggleItem) == "function" then
        local ok, item = pcall(Config.makeLabelToggleItem, MODULE_ID, refresh, _lc)
        if ok and item then items[#items + 1] = item end
    end

    return items
end

return M
