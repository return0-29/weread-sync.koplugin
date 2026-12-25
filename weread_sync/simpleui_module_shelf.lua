-- SimpleUI 首页模块：微信读书书架。
--
-- 渲染一行封面卡片，点击进入插件原有的书籍详情（host:showBookDetails），
-- 详情里可以查看云端进度、绑定到当前本地书籍。
--
-- 书架数据是异步的（官方 Gateway 走子进程），所以模块只渲染桥接层缓存里
-- 的数据；请求完成或封面下载完成时由 Bridge.refreshScreens() 触发整页重建。

local Blitbuffer      = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device          = require("device")
local FrameContainer  = require("ui/widget/container/framecontainer")
local Geom            = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan  = require("ui/widget/horizontalspan")
local ImageWidget     = require("ui/widget/imagewidget")
local Size            = require("ui/size")
local TextBoxWidget   = require("ui/widget/textboxwidget")
local VerticalGroup   = require("ui/widget/verticalgroup")
local VerticalSpan    = require("ui/widget/verticalspan")
local Screen          = Device.screen
local _               = require("gettext")
local logger          = require("logger")

local Bridge  = require("weread_sync/simpleui_bridge")
local Widgets = require("weread_sync/simpleui_widgets")

local MODULE_ID = "weread_shelf"

local DEFAULT_COUNT = 4
local MIN_COUNT, MAX_COUNT = 1, 8
local COVER_RATIO = 1.45
local NOTICE_H = Screen:scaleBySize(72)

-- ---------------------------------------------------------------------------
-- 设置
-- ---------------------------------------------------------------------------
local function countKey(pfx)
    return (pfx or "simpleui_hs_") .. MODULE_ID .. "_count"
end

local function getCount(pfx)
    local value = tonumber(Bridge.readSetting(countKey(pfx), DEFAULT_COUNT))
    if not value then return DEFAULT_COUNT end
    return math.max(MIN_COUNT, math.min(MAX_COUNT, math.floor(value)))
end

local function setCount(pfx, value)
    Bridge.saveSetting(countKey(pfx), math.max(MIN_COUNT, math.min(MAX_COUNT, value)))
end

-- ---------------------------------------------------------------------------
-- 布局
-- ---------------------------------------------------------------------------
local function dims(w, ctx)
    local style = Bridge.textStyle()
    local scale = Bridge.moduleScale(MODULE_ID, ctx and ctx.pfx)
    local lf = (ctx and (ctx.column_factor or ctx.landscape_factor)) or 1
    local count = getCount(ctx and ctx.pfx)
    local gap = Screen:scaleBySize(10)
    local cell_w = math.max(Screen:scaleBySize(40),
        math.floor((w - gap * (count - 1)) / count))
    local cover_w = math.max(Screen:scaleBySize(36), cell_w - Screen:scaleBySize(4))
    local cover_h = math.floor(cover_w * COVER_RATIO)
    local title_fs = math.max(8, math.floor(style.FS_DETAIL * scale * lf))
    local title_h = math.max(Screen:scaleBySize(30), math.floor(title_fs * 2.4))
    local title_gap = Screen:scaleBySize(4)
    return {
        count = count,
        gap = gap,
        cell_w = cell_w,
        cover_w = cover_w,
        cover_h = cover_h,
        title_fs = title_fs,
        title_h = title_h,
        title_gap = title_gap,
        cell_h = cover_h + title_gap + title_h,
    }
end

-- ---------------------------------------------------------------------------
-- 卡片
-- ---------------------------------------------------------------------------
local function buildCover(book, d, ink)
    if book.cover_path then
        local ok, image = pcall(function()
            return ImageWidget:new{
                file = book.cover_path,
                width = d.cover_w,
                height = d.cover_h,
                scale_factor = 0,
                original_in_nightmode = false,
            }
        end)
        if ok and image then return image end
        logger.warn("weread_sync: simpleui shelf cover is invalid", tostring(book.cover_path))
    end
    return FrameContainer:new{
        dimen = Geom:new{ w = d.cover_w, h = d.cover_h },
        padding = 0,
        bordersize = Size.border.default,
        background = Blitbuffer.COLOR_LIGHT_GRAY,
        CenterContainer:new{
            dimen = Geom:new{ w = d.cover_w, h = d.cover_h },
            Bridge.makeText{
                text = (book.cover_loaded or not book.cover_url) and _("无封面") or _("加载中"),
                face = Bridge.face(Bridge.textStyle().FS_CAPTION),
                fgcolor = ink.sub,
                max_width = math.max(1, d.cover_w - Screen:scaleBySize(8)),
                alignment = "center",
            },
        },
    }
end

local function buildCell(book, d, ink, index, on_tap)
    local title_text = (book.is_top and (_("置顶") .. " · ") or "")
        .. tostring(book.title or book.book_id or "")

    local content = VerticalGroup:new{
        align = "center",
        CenterContainer:new{
            dimen = Geom:new{ w = d.cell_w, h = d.cover_h },
            buildCover(book, d, ink),
        },
        VerticalSpan:new{ width = d.title_gap },
        CenterContainer:new{
            dimen = Geom:new{ w = d.cell_w, h = d.title_h },
            TextBoxWidget:new{
                text = title_text,
                width = d.cell_w,
                height = d.title_h,
                face = Bridge.face(d.title_fs, true),
                alignment = "center",
                height_adjust = true,
                height_overflow_show_ellipsis = true,
            },
        },
    }
    return Widgets.tappable(content, d.cell_w, d.cell_h, "TapWereadBook" .. index, on_tap)
end

-- ---------------------------------------------------------------------------
-- 状态
-- ---------------------------------------------------------------------------
local function signature(state, pfx)
    local parts = { tostring(state.status), state.loading and "1" or "0", tostring(getCount(pfx)) }
    local books = state.books or {}
    parts[#parts + 1] = tostring(#books)
    for index = 1, math.min(#books, MAX_COUNT) do
        local book = books[index]
        parts[#parts + 1] = tostring(book.book_id) .. ":" .. (book.cover_path and "1" or "0")
    end
    return table.concat(parts, "|")
end

local function openBook(book)
    local host = Bridge.host{ prefer = "reader" } or Bridge.host{ prefer = "fm" }
    if not host then return end
    local ok, err = pcall(host.showBookDetails, host, book)
    if not ok then
        logger.warn("weread_sync: simpleui shelf cannot open book details", tostring(err))
        if type(host.showInfo) == "function" then
            pcall(host.showInfo, host, _("无法打开书籍详情：") .. tostring(err))
        end
    end
end

-- ---------------------------------------------------------------------------
-- 构建
-- ---------------------------------------------------------------------------
local function buildWidget(w, ctx)
    Bridge.ensureShelf(false)
    local state = Bridge.shelfState()
    local ink = Bridge.ink(ctx)
    local sig = signature(state, ctx and ctx.pfx)

    if state.status == "no_host" then
        return Widgets.stamp(Widgets.notice(w, NOTICE_H, {
            { text = _("微信读书插件未加载") },
        }, nil, ctx), sig)
    end

    if state.status == "no_api_key" then
        return Widgets.stamp(Widgets.notice(w, NOTICE_H, {
            { text = _("尚未连接微信读书") },
            { text = _("轻触扫码连接"), dim = true },
        }, function()
            Bridge.call("connectWeRead", { prefer = "fm" })
        end, ctx), sig)
    end

    local books = state.books
    if not books or #books == 0 then
        if state.loading or state.status == "loading" or state.status == "idle" then
            return Widgets.stamp(Widgets.notice(w, NOTICE_H, {
                { text = _("正在获取微信读书书架……") },
            }, nil, ctx), sig)
        end
        if state.status == "offline" then
            return Widgets.stamp(Widgets.notice(w, NOTICE_H, {
                { text = _("当前未连接网络") },
                { text = _("轻触重试"), dim = true },
            }, function() Bridge.ensureShelf(true) end, ctx), sig)
        end
        if state.status == "error" then
            return Widgets.stamp(Widgets.notice(w, NOTICE_H, {
                { text = _("读取微信读书书架失败") },
                { text = tostring(state.error or ""), dim = true },
                { text = _("轻触重试"), dim = true },
            }, function() Bridge.ensureShelf(true) end, ctx), sig)
        end
        return Widgets.stamp(Widgets.notice(w, NOTICE_H, {
            { text = _("微信读书书架没有可显示的电子书") },
            { text = _("轻触刷新"), dim = true },
        }, function() Bridge.ensureShelf(true) end, ctx), sig)
    end

    local d = dims(w, ctx)
    local shown = math.min(d.count, #books)
    local row = HorizontalGroup:new{ align = "top" }
    local stops = {}
    for index = 1, shown do
        local book = books[index]
        local cell = buildCell(book, d, ink, index, function() openBook(book) end)
        row[#row + 1] = cell
        stops[#stops + 1] = { id = index, widget = cell }
        if index < shown then
            row[#row + 1] = HorizontalSpan:new{ width = d.gap }
        end
    end
    if ctx and ctx.kbStops then ctx.kbStops(MODULE_ID, stops) end

    local centered = CenterContainer:new{
        dimen = Geom:new{ w = w, h = d.cell_h },
        row,
    }
    return Widgets.stamp(centered, sig)
end

-- ---------------------------------------------------------------------------
-- 模块描述符
-- ---------------------------------------------------------------------------
local M = {}

M.id          = MODULE_ID
M.name        = _("书架")
M.label       = _("书架")
M.category    = "books"
M.enabled_key = MODULE_ID .. "_enabled"
M.default_on  = false
M.has_covers  = true   -- 启用 e-ink 抖动

function M.build(w, ctx)
    local ok, widget = pcall(buildWidget, w, ctx)
    if not ok then
        logger.warn("weread_sync: simpleui shelf module build failed", tostring(widget))
        return nil
    end
    return widget
end

--- Only consulted by SimpleUI releases before 3.2; the current engine sizes
--- modules from the built widget.
function M.getHeight(ctx)
    local w = (ctx and ctx.col_w) or Screen:getWidth()
    return dims(math.max(Screen:scaleBySize(120), w), ctx).cell_h
end

function M.onResume(content, ctx)
    Bridge.ensureShelf(false)
    local sig = signature(Bridge.shelfState(), ctx and ctx.pfx)
    if type(content) == "table" and content._weread_sig == sig then return false end
    return "rebuild"
end

function M.getSummary(_mod_id, pfx)
    return string.format(_("每行 %d 本"), getCount(pfx))
end

function M.getMenuItems(ctx_menu)
    ctx_menu = ctx_menu or {}
    local refresh = ctx_menu.refresh
    local _lc = ctx_menu._ or _
    local pfx = ctx_menu.pfx or "simpleui_hs_"

    local function after_change()
        if type(refresh) == "function" then refresh() end
        Bridge.refreshScreens()
    end

    local items = {}

    items[#items + 1] = {
        text = _lc("立即刷新书架"),
        callback = function()
            Bridge.ensureShelf(true)
            after_change()
        end,
    }

    local count_items = {}
    for value = MIN_COUNT, MAX_COUNT do
        count_items[#count_items + 1] = {
            text = tostring(value),
            checked_func = function() return getCount(pfx) == value end,
            keep_menu_open = true,
            callback = function()
                setCount(pfx, value)
                after_change()
            end,
        }
    end
    items[#items + 1] = {
        text = _lc("每行显示数量"),
        sub_item_table = count_items,
    }

    items[#items + 1] = {
        text = _lc("打开书架"),
        callback = function() Bridge.call("showBookShelf", { prefer = "fm" }) end,
    }

    local Config = Bridge.config()
    if Config and type(Config.makeLabelToggleItem) == "function" then
        local ok, item = pcall(Config.makeLabelToggleItem, MODULE_ID, refresh, _lc)
        if ok and item then items[#items + 1] = item end
    end

    return items
end

return M
