-- 书架视图：双标签页（本地书架 / 微信读书书架），搜索融入各自书架。
--
-- 本地书架列出 KOReader 阅读历史里的本地书，用封面网格展示，
-- 顶部搜索框按书名/作者本地过滤（不发网络请求）；
-- 微信读书书架用封面网格展示云端书（仅展示，已关联的带角标），
-- 顶部搜索框走官方 Skills 接口 /store/search 搜索书城。
--
-- 所有业务动作（详情、关联、同步）都回传给 host（WeReadSync 实例），
-- 本视图只负责组织数据与渲染，不复制业务逻辑。

local Blitbuffer = require("ffi/blitbuffer")
local Button = require("ui/widget/button")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputDialog = require("ui/widget/inputdialog")
local Size = require("ui/size")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local Screen = Device.screen
local _ = require("gettext")
local logger = require("logger")

local ShelfMenu = require("weread_sync/shelf_menu")
local LocalShelf = require("weread_sync/local_shelf")
local ShelfBooks = require("weread_sync/shelf_books")
local CoverCache = require("weread_sync/cover_cache")

local ShelfView = WidgetContainer:extend{
    name = "weread_sync_shelf",
    tab = "local", -- "local" | "cloud"
}

local TAB_HEIGHT = function() return Screen:scaleBySize(44) end

-- ---------------------------------------------------------------------------
-- 数据辅助
-- ---------------------------------------------------------------------------
local function linkedBookIds(settings)
    local ids = {}
    local bindings = settings and settings:get("book_bindings", {}) or {}
    for _, binding in pairs(bindings) do
        if type(binding) == "table" and tostring(binding.book_id or "") ~= "" then
            ids[tostring(binding.book_id)] = true
        end
    end
    return ids
end

-- ---------------------------------------------------------------------------
-- 生命周期
-- ---------------------------------------------------------------------------
function ShelfView:init()
    local host = self.host
    self.settings = host.settings
    self.api = host.api
    self.closed = false
    self.cloud_books = nil
    self.cloud_error = nil
    self.cloud_busy = nil
    self.local_keyword = nil
    self.cloud_keyword = nil
    self.cloud_search_results = nil

    local screen_w = Screen:getWidth()
    local screen_h = Screen:getHeight()
    local tab_h = TAB_HEIGHT()
    self.menu_w = screen_w
    self.menu_h = screen_h - tab_h
    self.dimen = Geom:new{ x = 0, y = 0, w = screen_w, h = screen_h }

    self.menu = ShelfMenu:new{
        covers_fullscreen = false,
        width = self.menu_w,
        height = self.menu_h,
        close_callback = function() self:closeView() end,
        onMenuSelect = function(menu, book)
            self:openCloudBook(book)
        end,
    }

    self[1] = VerticalGroup:new{
        self:buildTabBar(),
        self:buildSearchBar(),
        self.menu,
    }

    -- 默认进入本地书架。
    self:switchTab("local")
end

function ShelfView:closeView()
    if self.closed then return end
    self.closed = true
    self:clearCloudBusy()
    UIManager:close(self)
end

function ShelfView:onCloseWidget()
    self.closed = true
    self:clearCloudBusy()
    UIManager:setDirty(nil, function() return "partial", self.dimen end)
end

-- ---------------------------------------------------------------------------
-- Tab 栏
-- ---------------------------------------------------------------------------
local function tabLabel(tab)
    if tab == "local" then return _("本地书架") end
    return _("微信读书书架")
end

function ShelfView:buildTabBar()
    local screen_w = Screen:getWidth()
    local tab_h = TAB_HEIGHT()
    local tab_w = math.floor(screen_w / 2)
    local group = HorizontalGroup:new{}
    local tabs = { "local", "cloud" }
    for _, tab in ipairs(tabs) do
        local active = self.tab == tab
        group[#group + 1] = Button:new{
            text = (active and "▸ " or "   ") .. tabLabel(tab),
            width = tab_w,
            height = tab_h,
            bordersize = 0,
            margin = 0,
            show_parent = self,
            callback = function() self:switchTab(tab) end,
        }
    end
    return FrameContainer:new{
        dimen = Geom:new{ w = screen_w, h = tab_h },
        padding = 0,
        bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        group,
    }
end

function ShelfView:rebuildTopBar()
    -- 重建顶部区域（tab 栏 + 搜索条）。简单起见，替换 self[1]。
    local group = VerticalGroup:new{
        self:buildTabBar(),
        self:buildSearchBar(),
        self.menu,
    }
    self[1] = group
    UIManager:setDirty(self, function() return "ui", self.dimen end)
end

-- ---------------------------------------------------------------------------
-- Tab 切换
-- ---------------------------------------------------------------------------
function ShelfView:switchTab(tab)
    if self.closed then return end
    self.tab = tab
    if tab == "local" then
        self.menu.title = _("本地书架")
        self:showLocalShelf()
    else
        self.menu.title = _("微信读书书架")
        if self.cloud_keyword then
            if self.cloud_search_results then
                self:renderSearchResults(self.cloud_keyword, self.cloud_search_results)
            else
                self:runCloudSearch(self.cloud_keyword)
            end
        else
            self:showCloudShelf()
        end
    end
    self:rebuildTopBar()
end

-- ---------------------------------------------------------------------------
-- 本地书架
-- ---------------------------------------------------------------------------
function ShelfView:showLocalShelf()
    local books = LocalShelf.enumerate(self.settings)
    if #books == 0 then
        self.menu:showList({
            { text = _("还没有本地阅读记录"), select_enabled = false, dim = true },
            { text = _("在 KOReader 中打开任意书籍后，它会出现在这里"), select_enabled = false, dim = true },
        })
        return
    end
    -- 顶部搜索框只过滤本地书（书名/作者），不发网络请求。
    books = ShelfBooks.filterLocal(books, self.local_keyword)
    if #books == 0 then
        self.menu:showList({
            { text = string.format(_("没有找到与「%s」匹配的本地书"), tostring(self.local_keyword or "")), select_enabled = false, dim = true },
            { text = _("轻触上方搜索框可清除关键词"), select_enabled = false, dim = true },
        })
        return
    end
    -- 本地书架同样用封面网格展示；已关联的书复用云端封面缓存
    --（同一 book_id 只存一份缩略图，本地与云端共用）。
    ShelfBooks.decorateLocal(books)
    self.menu:showGrid(books, function(menu, book)
        self:openLocalBook(book)
    end)
    self:requestCovers(books, "local")
end

function ShelfView:openLocalBook(book)
    if book.linked then
        self:callHost("showLocalBookMenu", book)
    else
        self:callHost("promptBindLocalBook", book)
    end
end

-- ---------------------------------------------------------------------------
-- 微信读书书架（仅展示）
-- ---------------------------------------------------------------------------
function ShelfView:showCloudShelf()
    if self.cloud_books then
        self:renderCloudShelf(self.cloud_books)
        return
    end
    self.menu:showList({
        { text = _("正在获取微信读书书架……"), select_enabled = false, dim = true },
    })
    if self.cloud_loading then return end
    self.cloud_loading = true
    -- 首次拉取云端书架耗时较长：弹一个带动画的进度条，避免用户误以为卡住。
    self:showCloudBusy()

    local started, start_err = pcall(self.api.getShelfAsync, self.api, function(shelf, err)
        self.cloud_loading = false
        self:clearCloudBusy()
        if self.closed then return end
        if not shelf then
            self.cloud_error = err
            self.menu:showList({
                { text = _("读取微信读书书架失败"), select_enabled = false },
                { text = tostring(err or ""), select_enabled = false, dim = true },
                {
                    text = _("轻触重试"),
                    callback = function()
                        self.cloud_books = nil
                        self:showCloudShelf()
                    end,
                },
            })
            return
        end
        self.cloud_error = nil
        self.cloud_books = shelf
        self:renderCloudShelf(shelf)
    end)
    if not started then
        self.cloud_loading = false
        self:clearCloudBusy()
        logger.warn("weread_sync: shelf view cloud load failed to start", tostring(start_err))
    end
end

-- 云端书架加载进度条（复用 host 的带动画进度条，失败/关闭时自动收起）。
function ShelfView:showCloudBusy()
    self.cloud_busy = nil
    if self.host and type(self.host.showBusyDialog) == "function" then
        local ok, busy = pcall(self.host.showBusyDialog, self.host,
            _("正在获取书架"), _("正在读取微信读书书架，请稍候……"))
        if ok then self.cloud_busy = busy end
    end
end

function ShelfView:clearCloudBusy()
    if self.cloud_busy then
        pcall(self.cloud_busy.close, self.cloud_busy)
        self.cloud_busy = nil
    end
end

function ShelfView:renderCloudShelf(shelf)
    local books = ShelfBooks.prepare(shelf.books or {})
    if #books == 0 then
        self.menu:showList({
            { text = _("微信读书书架没有可显示的电子书"), select_enabled = false, dim = true },
        })
        return
    end
    local ids = linkedBookIds(self.settings)
    for _, book in ipairs(books) do
        book.linked = ids[tostring(book.book_id)] == true
    end
    self.menu:showGrid(books, function(menu, book)
        self:openCloudBook(book)
    end)
    self:requestCovers(books, "cloud", math.min(#books, 24))
end

function ShelfView:openCloudBook(book)
    self:callHost("showBookDetails", book)
end

function ShelfView:requestCovers(books, tab, limit)
    local records = ShelfBooks.missingCoverRecords(books, 1, limit or #books)
    if #records == 0 then return end
    local by_id = {}
    for _, book in ipairs(books) do by_id[tostring(book.book_id)] = book end
    local started, start_err = pcall(CoverCache.downloadAsync, CoverCache, records, function(paths)
        if self.closed then return end
        for _, record in ipairs(records) do
            local book = by_id[tostring(record.book_id)]
            if book then
                book.cover_loaded = true
                book.cover_path = paths and paths[tostring(record.book_id)] or book.cover_path
            end
        end
        if self.tab == tab then self.menu:updateItems() end
    end)
    if not started then
        logger.warn("weread_sync: shelf view cover download failed to start", tostring(start_err))
    end
end

-- ---------------------------------------------------------------------------
-- 搜索条（融入各自书架）
-- ---------------------------------------------------------------------------
function ShelfView:buildSearchBar()
    local screen_w = Screen:getWidth()
    local bar_h = Screen:scaleBySize(40)
    local keyword = self.tab == "local" and self.local_keyword or self.cloud_keyword
    local placeholder = self.tab == "local" and _("搜索本地书架") or _("搜索微信读书书架")
    local text
    if keyword and keyword ~= "" then
        text = string.format(_("搜索：%s（轻触清除）"), keyword)
    else
        text = placeholder
    end
    local bar = Button:new{
        text = text,
        width = screen_w,
        height = bar_h,
        bordersize = 0,
        margin = 0,
        show_parent = self,
        callback = function() self:onSearchBarTap() end,
    }
    return FrameContainer:new{
        dimen = Geom:new{ w = screen_w, h = bar_h },
        padding = 0,
        bordersize = 0,
        background = Blitbuffer.COLOR_LIGHT_GRAY,
        bar,
    }
end

function ShelfView:onSearchBarTap()
    if self.tab == "local" then
        if self.local_keyword and self.local_keyword ~= "" then
            self.local_keyword = nil
            self:showLocalShelf()
            self:rebuildTopBar()
        else
            self:showSearchInput()
        end
    else
        if self.cloud_keyword and self.cloud_keyword ~= "" then
            self.cloud_keyword = nil
            self.cloud_search_results = nil
            self:showCloudShelf()
            self:rebuildTopBar()
        else
            self:showSearchInput()
        end
    end
end

function ShelfView:showSearchInput()
    local title = self.tab == "local" and _("搜索本地书架") or _("搜索微信读书书架")
    local hint = self.tab == "local" and _("输入书名或作者（仅本地）") or _("输入书名或作者")
    local dialog
    dialog = InputDialog:new{
        title = title,
        input_hint = hint,
        buttons = {
            {
                {
                    text = _("取消"),
                    callback = function() UIManager:close(dialog) end,
                },
                {
                    text = _("搜索"),
                    callback = function()
                        local keyword = dialog:getInputText()
                        UIManager:close(dialog)
                        self:runSearch(keyword)
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
end

function ShelfView:runSearch(keyword)
    keyword = tostring(keyword or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if keyword == "" then
        self:callHost("showInfo", _("请输入要搜索的书名或作者"))
        return
    end
    if self.tab == "local" then
        self.local_keyword = keyword
        self:showLocalShelf()
    else
        self.cloud_keyword = keyword
        self:runCloudSearch(keyword)
    end
    self:rebuildTopBar()
end

function ShelfView:runCloudSearch(keyword)
    self.menu:showList({
        { text = string.format(_("正在搜索「%s」……"), keyword), select_enabled = false, dim = true },
    })
    local started, start_err = pcall(self.api.searchBooksAsync, self.api, keyword, {}, function(result, err)
        if self.closed or self.tab ~= "cloud" then return end
        if not result then
            self.cloud_search_results = nil
            self.menu:showList({
                { text = _("搜索服务暂时不可用"), select_enabled = false },
                { text = tostring(err or ""), select_enabled = false, dim = true },
            })
            return
        end
        self.cloud_search_results = result.books or {}
        self:renderSearchResults(keyword, self.cloud_search_results)
    end)
    if not started then
        logger.warn("weread_sync: shelf view cloud search failed to start", tostring(start_err))
    end
end

function ShelfView:renderSearchResults(keyword, books)
    if #books == 0 then
        self.menu:showList({
            { text = string.format(_("没有找到与「%s」相关的结果"), keyword), select_enabled = false, dim = true },
            { text = _("轻触上方搜索框可清除关键词"), select_enabled = false, dim = true },
        })
        return
    end
    local items = {}
    items[#items + 1] = {
        text = string.format(_("找到 %d 个结果"), #books),
        bold = true,
        select_enabled = false,
    }
    for _, book in ipairs(books) do
        local author = tostring(book.author or "")
        local rating = tonumber(book.rating)
        local mandatory = author
        if rating then
            mandatory = mandatory ~= "" and (mandatory .. " · " .. string.format("%.1f", rating / 10))
                or string.format(_("评分 %.1f"), rating / 10)
        end
        items[#items + 1] = {
            text = tostring(book.title or book.book_id or ""),
            mandatory = mandatory,
            callback = function()
                self:callHost("showBookDetails", book)
            end,
        }
    end
    self.menu:showList(items)
end

-- ---------------------------------------------------------------------------
-- host 调用（pcall 保护）
-- ---------------------------------------------------------------------------
function ShelfView:callHost(method, ...)
    local host = self.host
    if type(host) ~= "table" or type(host[method]) ~= "function" then
        if type(host) == "table" and type(host.showInfo) == "function" then
            host:showInfo(_("该操作暂不可用：") .. tostring(method))
        end
        return false
    end
    local ok, err = pcall(host[method], host, ...)
    if not ok then
        logger.warn("weread_sync: shelf view host call failed", method, tostring(err))
        if type(host.showInfo) == "function" then
            host:showInfo(_("操作失败：") .. tostring(err))
        end
    end
    return ok
end

return ShelfView
