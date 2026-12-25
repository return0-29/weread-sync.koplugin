-- 书架视图：双标签页（本地书架 / 微信读书书架），搜索融入各自书架。
--
-- 本地书架与微信读书书架共用同一套极简白底画廊 UI（ShelfMenu），
-- 所有业务动作（详情、关联、同步、缓存、搜索、分页）保持原有逻辑不变。

local Blitbuffer = require("ffi/blitbuffer")
local Button = require("ui/widget/button")
local Device = require("device")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputDialog = require("ui/widget/inputdialog")
local Size = require("ui/size")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local Screen = Device.screen
local _ = require("gettext")
local logger = require("logger")

local ShelfMenu = require("weread_sync/shelf_menu")
local LocalShelf = require("weread_sync/local_shelf")
local ShelfBooks = require("weread_sync/shelf_books")
local CoverCache = require("weread_sync/cover_cache")
local ShelfCache = require("weread_sync/shelf_cache")

local ShelfView = InputContainer:extend{
    name = "weread_sync_shelf",
    covers_fullscreen = true,
    tab = "local", -- "local" | "cloud"
}

local function dividerHeight()
    return math.max(1, Size.line.thin or 1)
end

local function topMarginHeight()
    return Screen:scaleBySize(14)
end

local function tabBarHeight()
    return topMarginHeight() + Screen:scaleBySize(42) + Screen:scaleBySize(3) + dividerHeight()
end

-- 搜索条参考高度（实际渲染时会以 getSize().h 动态测量为准，避免底部页码被裁切）。
local function searchBarHeight()
    local bar_h = Screen:scaleBySize(40)
    local pad_v = Screen:scaleBySize(6)
    return bar_h + 2 * pad_v
end

-- ---------------------------------------------------------------------------
-- 数据辅助
-- ---------------------------------------------------------------------------
local function linkedBookIds(settings)
    local ids = {}
    local bindings = settings and settings:get("book_bindings", {}) or {}
    if type(bindings) ~= "table" then return ids end
    for _, binding in pairs(bindings) do
        if type(binding) == "table" and tostring(binding.book_id or "") ~= "" then
            ids[tostring(binding.book_id)] = true
        end
    end
    return ids
end

local function linkedFileByBookId(settings)
    local map = {}
    local bindings = settings and settings:get("book_bindings", {}) or {}
    if type(bindings) ~= "table" then return map end
    for file_path, binding in pairs(bindings) do
        if type(file_path) == "string" and file_path ~= ""
            and type(binding) == "table" and tostring(binding.book_id or "") ~= "" then
            map[tostring(binding.book_id)] = file_path
        end
    end
    return map
end

local function makeDivider(width, color)
    return FrameContainer:new{
        dimen = Geom:new{ w = width, h = dividerHeight() },
        padding = 0,
        margin = 0,
        bordersize = 0,
        background = color or Blitbuffer.COLOR_LIGHT_GRAY,
        VerticalSpan:new{ width = dividerHeight() },
    }
end

-- ---------------------------------------------------------------------------
-- 生命周期
-- ---------------------------------------------------------------------------
function ShelfView:init()
    local host = self.host
    self.settings = host and host.settings or nil
    self.api = host and host.api or nil
    self.closed = false
    self.cloud_books = nil
    self.cloud_error = nil
    self.cloud_busy = nil
    self.local_keyword = nil
    self.cloud_keyword = nil
    self.pending_covers = {}

    local screen_w = Screen:getWidth()
    local screen_h = Screen:getHeight()
    self.tab = "local"
    self.dimen = Geom:new{ x = 0, y = 0, w = screen_w, h = screen_h }

    local tab_bar = self:buildTabBar()
    local search_bar = self:buildSearchBar()
    local real_top_h = tabBarHeight() + searchBarHeight()
    local ok_th, th = pcall(function() return tab_bar:getSize().h end)
    local ok_sh, sh = pcall(function() return search_bar:getSize().h end)
    if ok_th and ok_sh and tonumber(th) and tonumber(sh) then
        real_top_h = th + sh
    end
    self.menu_w = screen_w
    self.menu_h = math.max(Screen:scaleBySize(200), screen_h - real_top_h)

    self.menu = ShelfMenu:new{
        show_parent = self,
        covers_fullscreen = false,
        is_popout = false,
        no_title = true,
        title = "",
        width = self.menu_w,
        height = self.menu_h,
        close_callback = function() self:closeView() end,
        onMenuSelect = function(menu, book)
            self:openCloudBook(book)
        end,
        on_page_change = function(page, page_num)
            self:onShelfPageChanged(page, page_num)
        end,
    }

    self[1] = VerticalGroup:new{
        tab_bar,
        search_bar,
        self.menu,
    }

    -- 顶部边缘下滑手势：不关闭当前书架（本地/微信读书通用），直接叠加弹出 KOReader 顶部菜单栏。
    local top_swipe_h = math.max(Screen:scaleBySize(120), math.floor(screen_h * 0.14))
    self.top_swipe_range = Geom:new{ x = 0, y = 0, w = screen_w, h = top_swipe_h }
    self.ges_events = self.ges_events or {}
    self.ges_events.ShelfTopSwipe = {
        GestureRange:new{
            ges = "swipe",
            range = self.top_swipe_range,
        },
    }

    -- 默认进入本地书架（init 内已构建 top bar，避免重复 rebuild）。
    self:showLocalShelf()
end

function ShelfView:openKOReaderMenu()
    local ui = self.host and self.host.ui or nil
    if ui and ui.menu and type(ui.menu.onShowMenu) == "function" then
        local ok = pcall(ui.menu.onShowMenu, ui.menu)
        if ok then return true end
    end
    local ok_ev, Event = pcall(require, "ui/event")
    if ok_ev and Event then
        UIManager:broadcastEvent(Event:new("ShowMenu"))
        return true
    end
    return false
end

function ShelfView:onShelfTopSwipe(_, ges)
    if not ges or ges.direction ~= "south" then
        return false
    end
    return self:openKOReaderMenu()
end

function ShelfView:onShowMenu()
    return self:openKOReaderMenu()
end

function ShelfView:closeView()
    if self.closed then return end
    self.closed = true
    self.pending_covers = {}
    self:clearCloudBusy()
    UIManager:close(self)
end

function ShelfView:onCloseWidget()
    self.closed = true
    self.pending_covers = {}
    self:clearCloudBusy()
    if self.host and self.host.active_shelf_view == self then
        self.host.active_shelf_view = nil
    end
    UIManager:setDirty(nil, function() return "partial", self.dimen end)
end

-- ---------------------------------------------------------------------------
-- 极简顶部 Tab 栏
-- ---------------------------------------------------------------------------
local function tabLabel(tab)
    if tab == "local" then return _("本地书架") end
    return _("微信读书书架")
end

function ShelfView:buildTabBar()
    local screen_w = Screen:getWidth()
    local row_h = Screen:scaleBySize(42)
    local underline_h = Screen:scaleBySize(3)
    local tab_w = math.floor(screen_w / 2)
    local group = HorizontalGroup:new{}
    local tabs = { "local", "cloud" }
    for _, tab in ipairs(tabs) do
        local active = self.tab == tab
        local btn = Button:new{
            text = tabLabel(tab),
            width = tab_w,
            height = row_h,
            bordersize = 0,
            margin = 0,
            text_font_face = "infofont",
            text_font_size = 18,
            text_font_bold = active,
            fgcolor = active and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_DARK_GRAY,
            show_parent = self,
            callback = function() self:switchTab(tab) end,
        }
        local underline = FrameContainer:new{
            dimen = Geom:new{ w = tab_w, h = underline_h },
            padding = 0,
            margin = 0,
            bordersize = 0,
            background = active and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_WHITE,
            VerticalSpan:new{ width = underline_h },
        }
        group[#group + 1] = VerticalGroup:new{ btn, underline }
    end
    local top_margin = topMarginHeight()
    return FrameContainer:new{
        dimen = Geom:new{ w = screen_w, h = top_margin + row_h + underline_h + dividerHeight() },
        padding = 0,
        margin = 0,
        bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        VerticalGroup:new{
            VerticalSpan:new{ width = top_margin },
            group,
            makeDivider(screen_w, Blitbuffer.COLOR_BLACK),
        },
    }
end

function ShelfView:rebuildTopBar()
    if self.closed or not self.menu then return end
    local tab_bar = self:buildTabBar()
    local search_bar = self:buildSearchBar()
    local ok_th, th = pcall(function() return tab_bar:getSize().h end)
    local ok_sh, sh = pcall(function() return search_bar:getSize().h end)
    if ok_th and ok_sh and tonumber(th) and tonumber(sh) then
        local screen_h = Screen:getHeight()
        local new_h = math.max(Screen:scaleBySize(200), screen_h - th - sh)
        if new_h ~= self.menu_h then
            self.menu_h = new_h
            self.menu.height = new_h
            if self.menu.dimen then self.menu.dimen.h = new_h end
        end
    end
    local group = VerticalGroup:new{
        tab_bar,
        search_bar,
        self.menu,
    }
    self[1] = group
    UIManager:setDirty(self, function() return "ui", self.dimen end)
end

-- ---------------------------------------------------------------------------
-- Tab 切换
-- ---------------------------------------------------------------------------
function ShelfView:switchTab(tab)
    if self.closed or not self.menu then return end
    self.tab = tab
    if tab == "local" then
        self:showLocalShelf()
    else
        if self.cloud_keyword then
            self:runCloudSearch(self.cloud_keyword)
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
    local ok, books = pcall(LocalShelf.enumerate, self.settings)
    if not ok or type(books) ~= "table" then books = {} end
    if #books == 0 then
        self.menu:showList({
            { text = _("还没有本地阅读记录"), select_enabled = false, dim = true },
            { text = _("在 KOReader 中打开任意书籍后，它会出现在这里"), select_enabled = false, dim = true },
        })
        return
    end
    books = ShelfBooks.filterLocal(books, self.local_keyword)
    if #books == 0 then
        self.menu:showList({
            { text = string.format(_("没有找到与「%s」匹配的本地书"), tostring(self.local_keyword or "")), select_enabled = false, dim = true },
            { text = _("轻触上方「清除」可恢复全部书架"), select_enabled = false, dim = true },
        })
        return
    end
    pcall(ShelfBooks.decorateLocal, books)
    self.menu:showGrid(books, function(menu, book)
        self:openLocalBook(book)
    end)
    self:fillLocalFallbackCovers(books, 1, math.min(#books, 12))
    self:requestCovers(books, "local", 1, math.min(#books, 24))
end

function ShelfView:openLocalBook(book)
    if not book then return end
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
    local ok_cache, cached = pcall(ShelfCache.load)
    if ok_cache and cached and type(cached.books) == "table" and #cached.books > 0 then
        self.cloud_books = cached
        self:renderCloudShelf(cached)
        if not self.cloud_loading and self.api and type(self.api.getShelfAsync) == "function" then
            self.cloud_loading = true
            local started = pcall(self.api.getShelfAsync, self.api, function(shelf, _err)
                self.cloud_loading = false
                if shelf then
                    pcall(ShelfCache.save, shelf)
                    self.cloud_books = shelf
                    if not self.closed and self.tab == "cloud" and not self.cloud_keyword then
                        self:renderCloudShelf(shelf)
                    end
                end
            end)
            if not started then self.cloud_loading = false end
        end
        return
    end
    self.menu:showList({
        { text = _("正在获取微信读书书架……"), select_enabled = false, dim = true },
    })
    if self.cloud_loading or not self.api or type(self.api.getShelfAsync) ~= "function" then return end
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
                        self:showCloudShelf()
                    end,
                },
            })
            return
        end
        self.cloud_error = nil
        self.cloud_books = shelf
        pcall(ShelfCache.save, shelf)
        self:renderCloudShelf(shelf)
    end)
    if not started then
        self.cloud_loading = false
        self:clearCloudBusy()
        logger.warn("weread_sync: shelf view cloud load failed to start", tostring(start_err))
    end
end

-- 绑定/解除绑定后由宿主调用：本地书架正在显示时立即重建列表，
-- 避免「已关联/未关联」标签停留在绑定前的快照上。
function ShelfView:refreshLocalShelfIfVisible()
    if self.closed or self.tab ~= "local" then return false end
    self:showLocalShelf()
    return true
end

function ShelfView:refreshCurrentShelf()
    if self.closed then return end
    if self.tab == "local" then
        self:showLocalShelf()
        self:rebuildTopBar()
        self:callHost("showInfo", _("已刷新本地书架。"))
        return
    end
    self:refreshCloudShelf()
end

function ShelfView:refreshCloudShelf()
    if self.closed then return end
    if self.cloud_loading then
        self:callHost("showInfo", _("正在刷新微信读书书架，请稍候……"))
        return
    end
    if not self.api or type(self.api.getShelfAsync) ~= "function" then
        self:callHost("showInfo", _("当前无法刷新微信读书书架。"))
        return
    end
    local ok_net, NetworkMgr = pcall(require, "ui/network/manager")
    if ok_net and NetworkMgr and type(NetworkMgr.isOnline) == "function" then
        local ok_on, online = pcall(NetworkMgr.isOnline, NetworkMgr)
        if ok_on and not online then
            self:callHost("showInfo", _("当前未连接网络，已保留本地缓存的书架。"))
            return
        end
    end
    self.cloud_loading = true
    self:showCloudBusy()
    local started, start_err = pcall(self.api.getShelfAsync, self.api, function(shelf, err)
        self.cloud_loading = false
        self:clearCloudBusy()
        if self.closed then return end
        if not shelf then
            self.cloud_error = err
            self:callHost("showInfo", _("刷新微信读书书架失败（已保留现有书架）：") .. tostring(err or ""))
            return
        end
        self.cloud_error = nil
        self.cloud_books = shelf
        pcall(ShelfCache.save, shelf)
        if self.tab == "cloud" then
            if self.cloud_keyword and self.cloud_keyword ~= "" then
                self:renderCloudFilter(self.cloud_keyword)
            else
                self:renderCloudShelf(shelf)
            end
        end
        local count = (type(shelf.books) == "table") and #shelf.books or 0
        self:callHost("showInfo", string.format(_("已重新拉取微信读书书架（共 %d 本）。"), count))
    end)
    if not started then
        self.cloud_loading = false
        self:clearCloudBusy()
        logger.warn("weread_sync: shelf view cloud refresh failed to start", tostring(start_err))
        self:callHost("showInfo", _("无法启动书架刷新：") .. tostring(start_err))
    end
end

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
    local books = ShelfBooks.prepare((shelf and shelf.books) or {})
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
    self:fillLocalFallbackCovers(books, 1, math.min(#books, 12))
    self:requestCovers(books, "cloud", 1, math.min(#books, 24))
end

function ShelfView:openCloudBook(book)
    if not book then return end
    self:callHost("showBookDetails", book)
end

function ShelfView:onShelfPageChanged(page, page_num)
    if self.closed or not self.menu or self.menu.view_mode ~= "grid" then return end
    local books = self.menu.item_table
    if type(books) ~= "table" or #books == 0 then return end
    local page_size = self.menu.grid_page_size or 9
    local first_idx = (page - 1) * page_size + 1
    local last_idx = math.min(#books, page * page_size)
    if first_idx <= last_idx then
        self:fillLocalFallbackCovers(books, first_idx, last_idx)
        self:requestCovers(books, self.tab, first_idx, last_idx)
    end
end

function ShelfView:fillLocalFallbackCovers(books, first_index, last_index)
    if type(books) ~= "table" or #books == 0 then return false end
    local file_map = linkedFileByBookId(self.settings)
    local updated = false
    for idx = first_index or 1, math.min(#books, last_index or #books) do
        local book = books[idx]
        if book and not book.cover_path and not book.local_cover_attempted then
            local file_path = book.file_path
            if (not file_path or file_path == "") and book.book_id then
                file_path = file_map[tostring(book.book_id)]
            end
            if file_path and file_path ~= "" then
                -- Prefer extracting immediately when cloud has no cover URL,
                -- or after a cloud download already completed without a cover.
                if (not book.cover_url and not book.raw_cover_url) or book.cover_loaded then
                    book.local_cover_attempted = true
                    local key = (book.book_id and tostring(book.book_id) ~= "" and tostring(book.book_id))
                        or book.local_cover_key
                        or CoverCache.keyForLocalFile(file_path)
                    if key then
                        local ok, path = pcall(CoverCache.extractLocalCover, CoverCache, key, file_path)
                        if ok and path then
                            book.cover_path = path
                            book.cover_loaded = true
                            updated = true
                        end
                    end
                end
            end
        end
    end
    if updated and self.menu and self.menu.view_mode == "grid" then
        self.menu:updateItems()
    end
    return updated
end

function ShelfView:requestCovers(books, tab, first_index, last_index)
    local raw_records = ShelfBooks.missingCoverRecords(books, first_index or 1, last_index or #books)
    if #raw_records == 0 then return end

    local records = {}
    for _, record in ipairs(raw_records) do
        local id = tostring(record.book_id)
        if not self.pending_covers[id] then
            self.pending_covers[id] = true
            records[#records + 1] = record
        end
    end
    if #records == 0 then return end

    local by_id = {}
    for _, book in ipairs(books) do by_id[tostring(book.book_id)] = book end
    local started, start_err = pcall(CoverCache.downloadAsync, CoverCache, records, function(paths)
        for _, record in ipairs(records) do
            self.pending_covers[tostring(record.book_id)] = nil
        end
        if self.closed then return end
        local updated = false
        for _, record in ipairs(records) do
            local id = tostring(record.book_id)
            local book = by_id[id]
            if book then
                book.cover_loaded = true
                local new_path = paths and paths[id]
                if new_path and new_path ~= book.cover_path then
                    book.cover_path = new_path
                    updated = true
                end
            end
        end
        if self.tab == tab and self.menu and self.menu.view_mode == "grid" then
            local local_updated = self:fillLocalFallbackCovers(books, first_index, last_index)
            if updated and not local_updated then
                self.menu:updateItems()
            end
        end
    end)
    if not started then
        for _, record in ipairs(records) do
            self.pending_covers[tostring(record.book_id)] = nil
        end
        logger.warn("weread_sync: shelf view cover download failed to start", tostring(start_err))
    end
end

-- ---------------------------------------------------------------------------
-- 极简搜索条（原生 InputDialog 弹窗输入，规避内嵌 InputText 卡死）
-- ---------------------------------------------------------------------------
function ShelfView:buildSearchBar()
    local screen_w = Screen:getWidth()
    local bar_h = Screen:scaleBySize(40)
    local pad_h = Screen:scaleBySize(12)
    local pad_v = Screen:scaleBySize(6)
    local gap = Screen:scaleBySize(6)
    local btn_w = Screen:scaleBySize(60)
    local refresh_w = Screen:scaleBySize(60)
    local close_w = Screen:scaleBySize(34)
    local input_w = math.max(Screen:scaleBySize(96), screen_w - btn_w - refresh_w - close_w - 3 * gap - 2 * pad_h)

    local keyword = self.tab == "local" and self.local_keyword or self.cloud_keyword
    local placeholder = self.tab == "local" and _("搜索本地书架") or _("搜索微信读书书架")
    local has_keyword = keyword and keyword ~= ""
    local display_text = has_keyword and string.format(_("搜索：%s"), keyword) or placeholder

    local search_box_btn = Button:new{
        text = display_text,
        width = input_w,
        height = bar_h,
        bordersize = Size.border.thin or 1,
        color = Blitbuffer.COLOR_LIGHT_GRAY,
        margin = 0,
        padding_h = Screen:scaleBySize(10),
        text_font_face = "smallinfofont",
        fgcolor = has_keyword and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_DARK_GRAY,
        align = "left",
        show_parent = self,
        callback = function()
            self:openSearchDialog()
        end,
    }

    local action_btn = Button:new{
        text = has_keyword and _("清除") or _("搜索"),
        width = btn_w,
        height = bar_h,
        bordersize = Size.border.thin or 1,
        color = Blitbuffer.COLOR_LIGHT_GRAY,
        margin = 0,
        text_font_face = "smallinfofont",
        fgcolor = Blitbuffer.COLOR_BLACK,
        show_parent = self,
        callback = function()
            if has_keyword then
                self:clearSearch()
            else
                self:openSearchDialog()
            end
        end,
    }

    local row = FrameContainer:new{
        dimen = Geom:new{ w = screen_w, h = bar_h + 2 * pad_v },
        padding_h = pad_h,
        padding_v = pad_v,
        margin = 0,
        bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        HorizontalGroup:new{
            align = "center",
            search_box_btn,
            HorizontalSpan:new{ width = gap },
            action_btn,
            HorizontalSpan:new{ width = gap },
            Button:new{
                text = _("刷新"),
                width = refresh_w,
                height = bar_h,
                bordersize = Size.border.thin or 1,
                color = Blitbuffer.COLOR_LIGHT_GRAY,
                margin = 0,
                text_font_face = "smallinfofont",
                fgcolor = Blitbuffer.COLOR_BLACK,
                show_parent = self,
                callback = function()
                    self:refreshCurrentShelf()
                end,
            },
            HorizontalSpan:new{ width = gap },
            Button:new{
                text = "×",
                width = close_w,
                height = bar_h,
                bordersize = 0,
                margin = 0,
                text_font_face = "infofont",
                text_font_size = 22,
                fgcolor = Blitbuffer.COLOR_DARK_GRAY,
                show_parent = self,
                callback = function()
                    self:closeView()
                end,
            },
        },
    }

    return row
end

function ShelfView:openSearchDialog()
    if self.closed then return end
    local current_keyword = self.tab == "local" and self.local_keyword or self.cloud_keyword
    local title = self.tab == "local" and _("搜索本地书架") or _("搜索微信读书书架")
    local dialog
    dialog = InputDialog:new{
        title = title,
        input = current_keyword or "",
        input_hint = _("输入书名或作者"),
        buttons = {{
            {
                text = _("取消"),
                id = "close",
                callback = function()
                    UIManager:close(dialog)
                end,
            },
            {
                text = _("清除"),
                callback = function()
                    UIManager:close(dialog)
                    self:clearSearch()
                end,
            },
            {
                text = _("搜索"),
                is_enter_default = true,
                callback = function()
                    local text = dialog:getInputText()
                    UIManager:close(dialog)
                    self:runSearch(text)
                end,
            },
        }},
    }
    UIManager:show(dialog)
    if dialog.onShowKeyboard then dialog:onShowKeyboard() end
end

function ShelfView:clearSearch()
    if self.closed then return end
    if self.tab == "local" then
        self.local_keyword = nil
        self:showLocalShelf()
    else
        self.cloud_keyword = nil
        self:showCloudShelf()
    end
    self:rebuildTopBar()
end

function ShelfView:runSearch(keyword)
    if self.closed then return end
    keyword = tostring(keyword or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if keyword == "" then
        local current_keyword = self.tab == "local" and self.local_keyword or self.cloud_keyword
        if current_keyword and current_keyword ~= "" then
            self:clearSearch()
        else
            self:callHost("showInfo", _("请输入要搜索的书名或作者"))
        end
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
    if self.cloud_books then
        self:renderCloudFilter(keyword)
        return
    end
    self.menu:showList({
        { text = _("正在获取微信读书书架……"), select_enabled = false, dim = true },
    })
    if self.cloud_loading or not self.api or type(self.api.getShelfAsync) ~= "function" then return end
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
        pcall(ShelfCache.save, shelf)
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
            { text = _("轻触上方「清除」可恢复全部书架"), select_enabled = false, dim = true },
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
    self:requestCovers(matched, "cloud", 1, math.min(#matched, 24))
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
