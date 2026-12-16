-- 书架视图：双标签页（本地书架 / 微信读书书架），搜索融入各自书架。
--
-- 本地书架列出 KOReader 阅读历史里的本地书，用封面网格展示，
-- 顶部搜索框按书名/作者本地过滤（不发网络请求）；
-- 微信读书书架用封面网格展示云端书（仅展示，已关联的带角标），
-- 顶部搜索框只在本账号书架内按书名/作者过滤（不发书城搜索请求）。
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
local InputText = require("ui/widget/inputtext")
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
-- 搜索条 FrameContainer 的实际占位高度，须与 buildSearchBar 保持一致。
-- init 用它扣减 menu 高度，否则外层 VerticalGroup 会超出屏幕，导致
-- 最后一行封面与底部翻页栏被裁掉。
local SEARCH_HEIGHT = function()
    local bar_h = Screen:scaleBySize(44)
    local pad = Screen:scaleBySize(6)
    return bar_h + 2 * pad + Screen:scaleBySize(6)
end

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

    local screen_w = Screen:getWidth()
    local screen_h = Screen:getHeight()
    local tab_h = TAB_HEIGHT()
    local search_h = SEARCH_HEIGHT()
    self.menu_w = screen_w
    -- 顶部 tab 栏 + 搜索条都占位，menu 高度必须把两者都扣掉，
    -- 否则网格最后一行和底部翻页栏会被挤出屏幕。
    self.menu_h = screen_h - tab_h - search_h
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

    -- 顶部区域只创建一次并长期复用。此前每次搜索都整块重建 self[1]，
    -- 旧的 InputText 连同它弹出的软键盘残留于 UIManager 栈顶，吞掉后续
    -- 所有触摸事件（翻页/点书/清除都点不动，表现为「卡死」）。
    self.tab_buttons = {}
    local tab_bar = self:buildTabBar()
    local search_bar = self:buildSearchBar()
    self[1] = VerticalGroup:new{
        tab_bar,
        search_bar,
        self.menu,
    }

    -- 默认进入本地书架。
    self:switchTab("local")
end

-- 收起软键盘并让输入框失焦。搜索/关闭时调用，防止键盘 widget 残留在
-- UIManager 栈顶拦截翻页、点书、清除等所有触摸事件。
function ShelfView:dismissKeyboard()
    if not self.search_input then return end
    pcall(function()
        if self.search_input:isKeyboardVisible() then
            self.search_input:onCloseKeyboard()
        end
    end)
    pcall(function() self.search_input:unfocus() end)
end

function ShelfView:closeView()
    if self.closed then return end
    self.closed = true
    self:dismissKeyboard()
    self:clearCloudBusy()
    UIManager:close(self)
end

function ShelfView:onCloseWidget()
    self.closed = true
    self:dismissKeyboard()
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
    self.tab_buttons = {}
    for _, tab in ipairs(tabs) do
        local active = self.tab == tab
        local button = Button:new{
            text = (active and "▸ " or "   ") .. tabLabel(tab),
            width = tab_w,
            height = tab_h,
            bordersize = 0,
            margin = 0,
            show_parent = self,
            callback = function() self:switchTab(tab) end,
        }
        self.tab_buttons[tab] = button
        group[#group + 1] = button
    end
    return FrameContainer:new{
        dimen = Geom:new{ w = screen_w, h = tab_h },
        padding = 0,
        bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        group,
    }
end

-- 只更新顶部区域的文字状态（tab 高亮、搜索框内容、按钮文案），绝不重建
-- widget。软键盘与输入焦点因此不会被打断，也不会残留旧的 InputText。
function ShelfView:refreshTopBar()
    for tab, button in pairs(self.tab_buttons or {}) do
        local active = self.tab == tab
        pcall(button.setText, button, (active and "▸ " or "   ") .. tabLabel(tab))
    end
    local keyword = self.tab == "local" and self.local_keyword or self.cloud_keyword
    if self.search_action_btn then
        local has_keyword = keyword and keyword ~= ""
        pcall(self.search_action_btn.setText, self.search_action_btn,
            has_keyword and _("清除") or _("搜索"))
    end
    if self.search_input then
        -- 同步输入框里的文字（例如切 tab、清除关键词后）。
        pcall(self.search_input.setText, self.search_input, keyword or "")
    end
    UIManager:setDirty(self, function() return "ui", self.dimen end)
end

-- ---------------------------------------------------------------------------
-- Tab 切换
-- ---------------------------------------------------------------------------
function ShelfView:switchTab(tab)
    if self.closed then return end
    self:dismissKeyboard()
    self.tab = tab
    if tab == "local" then
        self.menu.title = _("本地书架")
        self:showLocalShelf()
    else
        self.menu.title = _("微信读书书架")
        if self.cloud_keyword then
            -- 微信读书书架搜索：只在「本账号书架」里按书名/作者过滤，
            -- 不请求整个书城，因此结果始终保留 bookId、可直接打开详情。
            self:runCloudSearch(self.cloud_keyword)
        else
            self:showCloudShelf()
        end
    end
    self:refreshTopBar()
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
    -- 先关掉可能残留的上一个进度框，避免多个模态框叠加在栈顶吞掉触摸
    -- （表现为书架「停在第一页、翻页/点书都没反应」）。
    self:clearCloudBusy()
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
    local bar_h = Screen:scaleBySize(44)
    local pad = Screen:scaleBySize(6)
    local gap = Screen:scaleBySize(8)
    local btn_w = Screen:scaleBySize(96)
    local input_w = screen_w - btn_w - gap - 2 * pad - Screen:scaleBySize(10)

    local keyword = self.tab == "local" and self.local_keyword or self.cloud_keyword
    local placeholder = self.tab == "local" and _("搜索本地书架") or _("搜索微信读书书架")

    self.search_input = InputText:new{
        parent = self,
        text = keyword or "",
        hint = placeholder,
        width = input_w,
        height = bar_h,
        margin = 0,
        padding = 0,
        face = Font:getFace("smallinfofont"),
        enter_callback = function()
            -- 搜索前先收起软键盘，避免它残留在栈顶吞掉后续触摸。
            self:dismissKeyboard()
            self:runSearch(self.search_input:getText())
        end,
    }
    self.search_input:unfocus()

    local action_btn = Button:new{
        text = (keyword and keyword ~= "") and _("清除") or _("搜索"),
        width = btn_w,
        height = bar_h,
        bordersize = 0,
        margin = 0,
        show_parent = self,
        -- 回调读实时状态，不捕获建栏那一刻的 has_keyword（那样搜索后按钮
        -- 文案会永远停在「清除」，清除/取消因此失效并卡在结果页）。
        callback = function()
            self:dismissKeyboard()
            local current = self.tab == "local" and self.local_keyword or self.cloud_keyword
            if current and current ~= "" then
                self:clearSearch()
            else
                self:runSearch(self.search_input:getText())
            end
        end,
    }
    self.search_action_btn = action_btn

    return FrameContainer:new{
        dimen = Geom:new{ w = screen_w, h = bar_h + 2 * pad + Screen:scaleBySize(6) },
        padding = pad,
        bordersize = 0,
        background = Blitbuffer.COLOR_LIGHT_GRAY,
        HorizontalGroup:new{
            align = "center",
            self.search_input,
            HorizontalSpan:new{ width = gap },
            action_btn,
        },
    }
end

function ShelfView:clearSearch()
    if self.tab == "local" then
        self.local_keyword = nil
        self:showLocalShelf()
    else
        self.cloud_keyword = nil
        self:showCloudShelf()
    end
    self:refreshTopBar()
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
    self:refreshTopBar()
end

function ShelfView:runCloudSearch(keyword)
    if self.cloud_books then
        self:renderCloudFilter(keyword)
        return
    end
    -- 书架尚未加载：先拉取本账号书架，完成后立即按关键词过滤。
    self.menu:showList({
        { text = _("正在获取微信读书书架……"), select_enabled = false, dim = true },
    })
    if self.cloud_loading then return end
    self.cloud_loading = true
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
                        self:runCloudSearch(self.cloud_keyword)
                    end,
                },
            })
            return
        end
        self.cloud_error = nil
        self.cloud_books = shelf
        if self.tab == "cloud" and self.cloud_keyword then
            self:renderCloudFilter(self.cloud_keyword)
        end
    end)
    if not started then
        self.cloud_loading = false
        self:clearCloudBusy()
        logger.warn("weread_sync: shelf view cloud search shelf load failed to start", tostring(start_err))
    end
end

function ShelfView:renderCloudFilter(keyword)
    local books = ShelfBooks.prepare(self.cloud_books and self.cloud_books.books or {})
    local matched = ShelfBooks.filterCloud(books, keyword)
    if #matched == 0 then
        self.menu:showList({
            { text = string.format(_("微信读书书架中没有与「%s」匹配的书"), keyword), select_enabled = false, dim = true },
            { text = _("轻触上方搜索框可清除关键词"), select_enabled = false, dim = true },
        })
        return
    end
    local ids = linkedBookIds(self.settings)
    for _, book in ipairs(matched) do
        book.linked = ids[tostring(book.book_id)] == true
    end
    self.menu:showGrid(matched, function(menu, book)
        self:openCloudBook(book)
    end)
    self:requestCovers(matched, "cloud", math.min(#matched, 24))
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
