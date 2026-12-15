
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local InfoMessage = require("ui/widget/infomessage")
local ButtonDialog = require("ui/widget/buttondialog")
local InputDialog = require("ui/widget/inputdialog")
local ImageWidget = require("ui/widget/imagewidget")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local ScrollTextWidget = require("ui/widget/scrolltextwidget")
local Font = require("ui/font")
local Screen = require("device").screen
local Size = require("ui/size")
local UIManager = require("ui/uimanager")
local NetworkMgr = require("ui/network/manager")
local _ = require("gettext")
local logger = require("logger")
local Settings = require("weread_sync/settings")
local API = require("weread_sync/api")
local Protocol = require("weread_sync/protocol")
local CoverCache = require("weread_sync/cover_cache")
local ShelfMenu = require("weread_sync/shelf_menu")
local Position = require("weread_sync/position")
local Cookie = require("weread_sync/cookie")
local WebClient = require("weread_sync/web_client")
local QRLogin = require("weread_sync/qr_login")
local ReaderContext = require("weread_sync/reader_context")
local Uploader = require("weread_sync/uploader")
local SyncManager = require("weread_sync/sync_manager")
local Identity = require("weread_sync/identity")
local AutoSync = require("weread_sync/auto_sync")
local Checkpoint = require("weread_sync/checkpoint")

local BOOKSHELF_SOURCE_ID = "weread_sync"
local BOOKSHELF_REMOTE_PREFIX = "weread-sync://"

local function prepareShelfBooks(books)
    books = type(books) == "table" and books or {}
    for _, book in ipairs(books) do
        local raw = type(book.raw) == "table" and book.raw or {}
        book.is_top = raw.isTop == true or tonumber(raw.isTop) == 1
        book.read_update_time = tonumber(raw.readUpdateTime) or tonumber(raw.updateTime) or 0
        book.cover_url = Protocol.normalize_cover_url(book.cover)
        local cache_ok, path = pcall(CoverCache.getCachedPath, CoverCache, book.book_id)
        if cache_ok then book.cover_path = path end
        book.cover_loaded = book.cover_path ~= nil or not book.cover_url
    end
    table.sort(books, function(a, b)
        if a.is_top ~= b.is_top then return a.is_top end
        if a.read_update_time ~= b.read_update_time then
            return a.read_update_time > b.read_update_time
        end
        return tostring(a.title):lower() < tostring(b.title):lower()
    end)
    return books
end

local WeReadSync = WidgetContainer:extend{
    name = "weread_sync",
}

function WeReadSync:init()
    self.sync_generation = 0
    self.book_info_cache = {}
    self.bookshelf_source_books = nil
    self.bookshelf_source_by_id = {}
    self.bookshelf_source_fetching = false
    self.bookshelf_source_attempted = false
    self.bookshelf_source_error = nil
    self.bookshelf_source_callbacks = {}
    self.bookshelf_cover_requests = {}
    self.bookshelf_api = nil
    self.active_document_path = nil
    self.last_position_snapshot = nil
    self.settings = Settings:new()
    self.api = API:new({ settings = self.settings, timeout = 8 })
    self.web_client = WebClient:new(self.settings, { timeout = 8 })
    self.qr_login = QRLogin:new(self, self.web_client, self.settings)
    self.reader_context = ReaderContext:new(self.api, self.web_client)
    self.uploader = Uploader:new(self.reader_context, self.web_client)
    self.sync_manager = SyncManager:new(self.settings, self.reader_context, self.uploader, {
        tolerance = 0.5,
        identity = Identity,
    })
    self.auto_sync = AutoSync:new(UIManager, function(reason)
        self:syncCurrentBook({ automatic = true, reason = reason })
    end, {
        page_threshold = 8,
        idle_delay = 20,
        min_interval = 180,
        is_online = function() return NetworkMgr:isOnline() end,
    })
    self.auto_sync:setEnabled(self.settings:get("auto_sync", false))
    self.ui.menu:registerToMainMenu(self)
    if not self:registerBookshelfSource() then
        UIManager:nextTick(function() self:registerBookshelfSource() end)
    end
end

function WeReadSync:notifyBookshelfSourceChanged()
    local bookshelf = self.bookshelf_api
    if not bookshelf or type(bookshelf.sourceChanged) ~= "function" then return end
    local ok, err = pcall(bookshelf.sourceChanged, bookshelf, BOOKSHELF_SOURCE_ID)
    if not ok then
        logger.warn("WeReadSync: Bookshelf refresh notification failed", tostring(err))
    end
end

function WeReadSync:registerBookshelfSource()
    local bookshelf = self.ui and self.ui.bookshelf
    if not bookshelf or type(bookshelf.registerSource) ~= "function"
        or (tonumber(bookshelf.SOURCE_API) or 0) < 1 then
        return false
    end

    local spec = {
        api = 1,
        label = function() return _("微信读书书架") end,
        available = function()
            return self.settings:get("api_key", "") ~= ""
        end,
        remote_prefix = BOOKSHELF_REMOTE_PREFIX,
        cover = function(record)
            return self:renderBookshelfCover(record)
        end,
        fetch = function(source, drill, offset, limit)
            return self:fetchBookshelfSource(source, drill, offset, limit)
        end,
        refresh = function(source, drill, done)
            self:loadBookshelfSource(true, function()
                if type(done) == "function" then done() end
            end)
        end,
        empty = function()
            if self.bookshelf_source_fetching then
                return _("正在读取微信读书书架"), _("请稍候……"), { loading = true }
            end
            if self.bookshelf_source_error then
                return _("暂时无法读取书架"), _("请检查网络和 API Key，然后下拉刷新。")
            end
            return _("微信读书书架为空"), _("当前微信读书账号没有可显示的电子书。")
        end,
        open = function(record)
            self:showBookDetails(self:bookshelfRecordToBook(record))
            return true
        end,
        info = function(record)
            self:showBookDetails(self:bookshelfRecordToBook(record))
        end,
    }

    local ok, registered, register_err = pcall(
        bookshelf.registerSource, bookshelf, BOOKSHELF_SOURCE_ID, spec)
    if not ok or not registered then
        logger.warn("WeReadSync: unable to register Bookshelf source",
            tostring(ok and register_err or registered))
        return false
    end
    self.bookshelf_api = bookshelf
    return true
end

function WeReadSync:bookshelfRecordToBook(record)
    return {
        book_id = tostring(record.weread_book_id or record.book_id or ""),
        title = tostring(record.title or ""),
        author = tostring(record.author or ""),
        category = tostring(record.category or ""),
        cover = record.cover_url or record.cover,
    }
end

function WeReadSync:renderBookshelfCover(record)
    local book_id = tostring(record.weread_book_id or record.book_id or "")
    local path = CoverCache:getCachedPath(book_id)
    if not path then return nil end

    -- Bookshelf asks for covers only for the visible page and frees the returned
    -- blitbuffer after painting. Render from our original cache file instead of
    -- handing Bookshelf a path that could create a second persistent thumbnail.
    local width = math.max(96, math.floor(Screen:getWidth() / 4))
    local height = math.floor(width * 1.45)
    local RenderImage = require("ui/renderimage")
    local ok, cover = pcall(function()
        return RenderImage:renderImageFile(path, false, width, height)
    end)
    if not ok or not cover then return nil end
    return cover, cover:getWidth(), cover:getHeight()
end

function WeReadSync:loadBookshelfSource(force, callback)
    callback = type(callback) == "function" and callback or nil
    if self.bookshelf_source_fetching then
        if callback then
            self.bookshelf_source_callbacks[#self.bookshelf_source_callbacks + 1] = callback
        end
        return
    end
    if not force and self.bookshelf_source_attempted then
        if callback then
            local ok, callback_err = pcall(callback,
                self.bookshelf_source_books, self.bookshelf_source_error)
            if not ok then logger.warn("WeReadSync: Bookshelf source callback failed", tostring(callback_err)) end
        end
        return
    end
    if self.settings:get("api_key", "") == "" then
        self.bookshelf_source_attempted = true
        self.bookshelf_source_error = "missing_api_key"
        if callback then callback(nil, self.bookshelf_source_error) end
        self:notifyBookshelfSourceChanged()
        return
    end

    self.bookshelf_source_fetching = true
    self.bookshelf_source_error = nil
    if callback then
        self.bookshelf_source_callbacks[#self.bookshelf_source_callbacks + 1] = callback
    end
    local function finish(shelf, err)
        self.bookshelf_source_fetching = false
        self.bookshelf_source_attempted = true
        if shelf then
            local books = prepareShelfBooks(shelf.books)
            self.bookshelf_source_books = books
            self.bookshelf_source_by_id = {}
            for _, book in ipairs(books) do
                self.bookshelf_source_by_id[tostring(book.book_id)] = book
            end
            self.bookshelf_source_error = nil
        else
            self.bookshelf_source_error = tostring(err or "shelf_request_failed")
        end

        local pending = self.bookshelf_source_callbacks
        self.bookshelf_source_callbacks = {}
        for _, pending_callback in ipairs(pending) do
            local callback_ok, callback_err = pcall(pending_callback,
                self.bookshelf_source_books, self.bookshelf_source_error)
            if not callback_ok then
                logger.warn("WeReadSync: Bookshelf source callback failed", tostring(callback_err))
            end
        end
        self:notifyBookshelfSourceChanged()
    end

    local ok, request_err = pcall(self.api.getShelfAsync, self.api, finish)
    if not ok then finish(nil, request_err) end
end

function WeReadSync:requestBookshelfSourceCovers(records)
    local pending = {}
    for _, record in ipairs(records) do
        local book_id = tostring(record.weread_book_id or "")
        local book = self.bookshelf_source_by_id[book_id]
        if book and not book.cover_path and not book.cover_loaded
            and book.cover_url and not self.bookshelf_cover_requests[book_id] then
            self.bookshelf_cover_requests[book_id] = true
            pending[#pending + 1] = {
                book_id = book_id,
                cover_url = book.cover_url,
            }
        end
    end
    if #pending == 0 then return end

    local ok, err = pcall(CoverCache.downloadAsync, CoverCache, pending, function(paths)
        for _, record in ipairs(pending) do
            local book_id = tostring(record.book_id)
            self.bookshelf_cover_requests[book_id] = nil
            local book = self.bookshelf_source_by_id[book_id]
            if book then
                book.cover_path = paths and paths[book_id] or nil
                book.cover_loaded = true
            end
        end
        self:notifyBookshelfSourceChanged()
    end)
    if not ok then
        logger.warn("WeReadSync: Bookshelf cover download failed to start", tostring(err))
        for _, record in ipairs(pending) do
            local book_id = tostring(record.book_id)
            self.bookshelf_cover_requests[book_id] = nil
            local book = self.bookshelf_source_by_id[book_id]
            if book then book.cover_loaded = true end
        end
        self:notifyBookshelfSourceChanged()
    end
end

function WeReadSync:fetchBookshelfSource(_, drill, offset, limit)
    if drill then return {}, 0 end
    if not self.bookshelf_source_attempted then
        self:loadBookshelfSource(false)
        return {}, nil
    end
    local books = self.bookshelf_source_books or {}
    offset = math.max(0, math.floor(tonumber(offset) or 0))
    limit = math.max(1, math.floor(tonumber(limit) or 12))
    local records = {}
    for index = offset + 1, math.min(#books, offset + limit) do
        local book = books[index]
        local record = {
            filepath = BOOKSHELF_REMOTE_PREFIX .. Protocol.urlencode(book.book_id),
            weread_book_id = tostring(book.book_id),
            title = tostring(book.title or book.book_id),
            author = tostring(book.author or ""),
            category = tostring(book.category or ""),
            cover_url = book.cover_url,
            is_top = book.is_top,
            last_read_time = book.read_update_time,
            last_opened = book.read_update_time,
        }
        records[#records + 1] = record
    end
    self:requestBookshelfSourceCovers(records)
    return records, #books
end

function WeReadSync:startAutoSyncForCurrentBook(skip_initial_check)
    if not self.auto_sync or not self.ui or not self.ui.document then return end
    local enabled = self.settings:get("auto_sync", false) == true
    self.auto_sync:setEnabled(enabled)
    if not enabled then return end
    local page
    if type(self.ui.getCurrentPage) == "function" then
        local ok, value = pcall(self.ui.getCurrentPage, self.ui)
        if ok then page = value end
    end
    self.auto_sync:onReaderReady(self.ui.document.file, page, skip_initial_check)
end

function WeReadSync:onReaderReady()
    if not self.bookshelf_api then self:registerBookshelfSource() end
    if not self.auto_sync or not self.ui or not self.ui.document then return end
    local file_path = self.ui.document.file
    if self.active_document_path ~= file_path then
        self.sync_generation = self.sync_generation + 1
        self.active_document_path = file_path
        self.last_position_snapshot = nil
    end
    self.auto_sync:setEnabled(self.settings:get("auto_sync", false) == true)

    local pending = self.settings:getPendingCheckpoint(file_path)
    if pending then
        local binding = self.settings:getBookBinding(file_path)
        if not binding then
            self.settings:clearPendingCheckpoint(file_path)
        else
            local identity_ok, identity = pcall(Identity.quickFromFile, file_path)
            -- An unreadable file is not proof that the checkpoint is stale.
            if not identity_ok or not identity then return end
            local valid = Checkpoint.matches(pending, file_path, binding, identity)
            if not valid then
                self.settings:clearPendingCheckpoint(file_path)
            else
                local current = Position.fromUI(self.ui)
                if not current then return end
                if Checkpoint.needsRestore(pending, current, 0.01) then
                    self:showCheckpointChoiceDialog(pending, current)
                    return
                end
                self.settings:clearPendingCheckpoint(file_path)
            end
        end
    end
    self:startAutoSyncForCurrentBook()
end
function WeReadSync:onPageUpdate(page)
    local position = Position.fromUI(self.ui)
    if position then self.last_position_snapshot = position end
    if self.auto_sync then self.auto_sync:onPageUpdate(page) end
end

function WeReadSync:onCloseDocument()
    local path = (self.ui and self.ui.document and self.ui.document.file) or self.active_document_path
    local position = Position.fromUI(self.ui)
    if not position and self.last_position_snapshot
        and self.last_position_snapshot.file_path == path then
        position = self.last_position_snapshot
    end
    if path and position and not self.settings:getPendingCheckpoint(path) then
        local binding = self.settings:getBookBinding(path)
        local identity
        if binding then
            local ok, value = pcall(Identity.quickFromFile, path)
            if ok then identity = value end
            if not identity and binding.file_size and binding.file_quick_sha256 then
                identity = { size = binding.file_size, quick_sha256 = binding.file_quick_sha256 }
            end
        end
        local checkpoint = Checkpoint.create(position, binding, identity)
        if checkpoint then
            self.settings:setPendingCheckpoint(path, checkpoint)
        end
    end
    self.sync_generation = (self.sync_generation or 0) + 1
    self.active_document_path = nil
    self.last_position_snapshot = nil
    if self.auto_sync then self.auto_sync:onCloseDocument() end
end
function WeReadSync:onSuspend()
    if self.auto_sync then self.auto_sync:onSuspend() end
end

function WeReadSync:onResume()
    if self.auto_sync then self.auto_sync:onResume() end
end

function WeReadSync:onNetworkConnected()
    if self.auto_sync then self.auto_sync:onNetworkConnected() end
end

function WeReadSync:onNetworkDisconnecting()
    if self.auto_sync then self.auto_sync:onNetworkDisconnecting() end
end

function WeReadSync:onCloseWidget()
    self.sync_generation = (self.sync_generation or 0) + 1
    self.active_document_path = nil
    if self.auto_sync then self.auto_sync:onCloseWidget() end
end

function WeReadSync:showInfo(message)
    UIManager:show(InfoMessage:new{ text = message })
end

function WeReadSync:configureApiKey()
    local dialog
    dialog = InputDialog:new{
        title = _("微信读书 Skill API Key"),
        input = self.settings:get("api_key", ""),
        input_hint = _("粘贴从微信读书 Skill 获取的 API Key"),
        text_type = "password",
        buttons = {{
            {
                text = _("取消"),
                id = "close",
                callback = function() UIManager:close(dialog) end,
            },
            {
                text = _("保存"),
                is_enter_default = true,
                callback = function()
                    local key = dialog:getInputText():gsub("^%s+", ""):gsub("%s+$", "")
                    self.settings:setApiKey(key)
                    UIManager:close(dialog)
                    self:showInfo(key ~= "" and _("API Key 已保存在本机。") or _("API Key 已清空。"))
                end,
            },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function WeReadSync:showLocalProgress()
    local position, err = Position.fromUI(self.ui)
    if not position then
        self:showInfo(_("无法读取本地进度：") .. tostring(err))
        return
    end
    self:showInfo(string.format(
        _("本地进度：%.2f%%\n页码：%d / %d"),
        position.percent, position.current_page, position.total_pages
    ))
end

function WeReadSync:showBookShelf()
    if self.settings:get("api_key", "") == "" then
        self:showInfo(_("请先设置微信读书 Skill API Key。"))
        return
    end
    self:showInfo(_("正在读取微信读书书架……"))
    self:registerBookshelfSource()
    self:loadBookshelfSource(true, function(books, shelf_err)
        local ok, setup_err = pcall(function()
            if not books then
                self:showInfo(_("读取微信读书书架失败：") .. tostring(shelf_err))
                return
            end
            if #books == 0 then
                self:showInfo(_("微信读书书架没有可显示的电子书。"))
                return
            end

            local picker
            local download_running, download_pending = false, false
            local requestPageCovers
            picker = ShelfMenu:new{
                title = string.format(_("微信读书书架 · %d 本"), #books),
                subtitle = _("轻触封面查看简介和书籍操作"),
                item_table = books,
                close_callback = function() picker.closed = true end,
                onMenuSelect = function(menu, book)
                    picker.closed = true
                    UIManager:close(menu)
                    local ok, detail_err = pcall(self.showBookDetails, self, book)
                    if not ok then
                        logger.err("WeReadSync: unable to open bookshelf book", tostring(detail_err))
                        self:showInfo(_("无法打开书籍详情：") .. tostring(detail_err))
                    end
                end,
            }

            local books_by_id = {}
            for _, book in ipairs(books) do
                books_by_id[tostring(book.book_id)] = book
            end

            requestPageCovers = function()
                if picker.closed then return end
                if download_running then
                    download_pending = true
                    return
                end
                local page_size = picker.grid_page_size or picker.perpage or 6
                local first = ((picker.page or 1) - 1) * page_size + 1
                local last = math.min(#books, first + page_size - 1)
                local records = {}
                for index = first, last do
                    local book = books[index]
                    if book and not book.cover_path and not book.cover_loaded and book.cover_url then
                        records[#records + 1] = {
                            book_id = book.book_id,
                            cover_url = book.cover_url,
                        }
                    end
                end
                if #records == 0 then return end

                download_running = true
                local started, start_err = pcall(CoverCache.downloadAsync,
                    CoverCache, records, function(paths)
                        download_running = false
                        local update_ok, update_err = pcall(function()
                            for _, record in ipairs(records) do
                                local book_id = tostring(record.book_id)
                                local book = books_by_id[book_id]
                                if book then
                                    book.cover_loaded = true
                                    book.cover_path = paths and paths[book_id] or book.cover_path
                                end
                            end
                            if not picker.closed then
                                picker:updateItems()
                            end
                            self:notifyBookshelfSourceChanged()
                        end)
                        if not update_ok then
                            logger.warn("WeReadSync: bookshelf cover refresh failed", tostring(update_err))
                        end
                        if download_pending and not picker.closed then
                            download_pending = false
                            local next_ok, next_err = pcall(requestPageCovers)
                            if not next_ok then
                                logger.warn("WeReadSync: next bookshelf cover request failed", tostring(next_err))
                            end
                        end
                    end)
                if not started then
                    download_running = false
                    download_pending = false
                    logger.warn("WeReadSync: bookshelf cover download failed to start", tostring(start_err))
                end
            end

            local original_on_goto_page = picker.onGotoPage
            picker.onGotoPage = function(menu, page)
                local result = original_on_goto_page(menu, page)
                requestPageCovers()
                return result
            end
            UIManager:show(picker)
            requestPageCovers()
        end)
        if not ok then
            logger.err("WeReadSync: bookshelf setup failed", tostring(setup_err))
            self:showInfo(_("无法打开微信读书书架：") .. tostring(setup_err))
        end
    end)
end

function WeReadSync:showBookDetails(book)
    local book_id = tostring(book.book_id or "")
    if book_id == "" then
        self:showInfo(_("该书目缺少 bookId，无法读取详情。"))
        return
    end

    local function displayDetails(record)
        record = type(record) == "table" and record or {}
        local title = tostring(record.title or record.bookName or book.title or book_id)
        local author = tostring(record.author or book.author or "")
        local intro = tostring(record.intro or record.description or "")
        if intro == "" then intro = _("微信读书暂未提供这本书的简介。") end

        local details = {}
        if author ~= "" then details[#details + 1] = _("作者：") .. author end
        if record.translator and tostring(record.translator) ~= "" then
            details[#details + 1] = _("译者：") .. tostring(record.translator)
        end
        if record.publisher and tostring(record.publisher) ~= "" then
            details[#details + 1] = _("出版社：") .. tostring(record.publisher)
        end
        if record.category and tostring(record.category) ~= "" then
            details[#details + 1] = _("分类：") .. tostring(record.category)
        elseif book.category and book.category ~= "" then
            details[#details + 1] = _("分类：") .. tostring(book.category)
        end
        if record.wordCount then
            details[#details + 1] = _("字数：") .. tostring(record.wordCount)
        end
        local detail_text = table.concat(details, "\n")
        if detail_text ~= "" then detail_text = detail_text .. "\n\n" end
        detail_text = detail_text .. intro

        local position = Position.fromUI(self.ui)
        local current_binding = position and position.file_path
            and self.settings:getBookBinding(position.file_path)
        local dialog
        local buttons = {}
        if position and position.file_path then
            if current_binding and tostring(current_binding.book_id or "") == book_id then
                buttons[#buttons + 1] = {{
                    text = _("同步当前本地书籍"),
                    callback = function()
                        UIManager:close(dialog)
                        self:syncCurrentBook()
                    end,
                }}
            else
                buttons[#buttons + 1] = {{
                    text = _("绑定到当前本地书籍"),
                    callback = function()
                        UIManager:close(dialog)
                        self:bindShelfBookToCurrentDocument(book, record)
                    end,
                }}
            end
        end
        buttons[#buttons + 1] = {{
            text = _("查看云端进度"),
            callback = function()
                UIManager:close(dialog)
                self:showCloudProgressForBook(book, title)
            end,
        }}
        buttons[#buttons + 1] = {{
            text = _("关闭"),
            callback = function() UIManager:close(dialog) end,
        }}

        dialog = ButtonDialog:new{
            title = title .. (author ~= "" and ("\n" .. author) or ""),
            buttons = buttons,
        }
        local available_width = dialog:getAddedWidgetAvailableWidth()
        local cover_path
        local cache_ok, cached_path = pcall(CoverCache.getCachedPath, CoverCache, book_id)
        if cache_ok then cover_path = cached_path end
        local detail_widget_added = false
        if cover_path then
            local cover_width = math.min(Screen:scaleBySize(140), math.floor(available_width * 0.34))
            local cover_height = math.floor(cover_width * 1.45)
            local cover_ok, cover = pcall(function()
                return ImageWidget:new{
                    file = cover_path,
                    width = cover_width,
                    height = cover_height,
                    scale_factor = 0,
                    original_in_nightmode = false,
                }
            end)
            if cover_ok then
                local text_width = math.max(Screen:scaleBySize(120), available_width
                    - cover_width - Size.span.horizontal_default - Screen:scaleBySize(18))
                dialog:addWidget(HorizontalGroup:new{
                    align = "top",
                    cover,
                    HorizontalSpan:new{ width = Size.span.horizontal_default },
                    ScrollTextWidget:new{
                        text = detail_text,
                        width = text_width,
                        height = math.min(Screen:getHeight() * 0.42, Screen:scaleBySize(390)),
                        scroll_by_pan = true,
                        face = Font:getFace("infofont"),
                    },
                })
                detail_widget_added = true
            else
                logger.warn("WeReadSync: cached bookshelf cover is invalid", tostring(cover))
            end
        end
        if not detail_widget_added then
            dialog:addWidget(ScrollTextWidget:new{
                text = detail_text,
                width = available_width,
                height = math.min(Screen:getHeight() * 0.48, Screen:scaleBySize(440)),
                face = Font:getFace("infofont"),
                scroll_by_pan = true,
            })
        end
        UIManager:show(dialog)
    end

    local cached = self.book_info_cache[book_id]
    if cached then
        local ok, detail_err = pcall(displayDetails, cached)
        if not ok then
            logger.err("WeReadSync: cached book detail display failed", tostring(detail_err))
            self:showInfo(_("无法显示书籍详情：") .. tostring(detail_err))
        end
        return
    end
    self:showInfo(_("正在读取官方书籍简介……"))
    self.api:getBookInfoAsync(book_id, function(info, err)
        local ok, callback_err = pcall(function()
            if not info then
                self:showInfo(_("读取书籍简介失败：") .. tostring(err))
                return
            end
            local record = type(info.book) == "table" and info.book or info
            local returned_id = record.bookId or record.book_id
            if returned_id ~= nil and tostring(returned_id) ~= book_id then
                self:showInfo(_("官方接口返回的书籍 ID 与所选书籍不一致，已取消显示。"))
                return
            end
            self.book_info_cache[book_id] = record
            displayDetails(record)
        end)
        if not ok then
            logger.err("WeReadSync: book detail display failed", tostring(callback_err))
            self:showInfo(_("无法显示书籍详情：") .. tostring(callback_err))
        end
    end)
end

function WeReadSync:bindShelfBookToCurrentDocument(book, record)
    local position, position_err = Position.fromUI(self.ui)
    if not position or type(position.file_path) ~= "string" or position.file_path == "" then
        self:showInfo(_("请先在 KOReader 中打开要关联的本地书籍：") .. tostring(position_err or ""))
        return
    end
    local path = position.file_path
    local generation = self.sync_generation or 0
    self:showInfo(_("正在计算本地书籍指纹并保存关联……"))
    local identity_ok, identity, identity_err = pcall(Identity.fromFile, path)
    if not identity_ok or not identity then
        self:showInfo(_("无法读取本地书籍：") .. tostring(identity_ok and identity_err or identity))
        return
    end
    if generation ~= (self.sync_generation or 0) or not self.ui or not self.ui.document
        or self.ui.document.file ~= path then
        self:showInfo(_("当前书籍已切换，已取消关联。"))
        return
    end

    local title = tostring(record.title or record.bookName or book.title or book.book_id)
    local author = tostring(record.author or book.author or "")
    local saved, save_err = pcall(self.settings.bindBook, self.settings, path, {
        book_id = tostring(book.book_id),
        title = title,
        author = author,
        cover = Protocol.normalize_cover_url(record.cover or book.cover),
        file_size = identity.size,
        file_sha256 = identity.sha256,
        file_quick_sha256 = identity.quick_sha256,
        file_mtime = identity.mtime,
    })
    if not saved then
        logger.err("WeReadSync: unable to save bookshelf binding", tostring(save_err))
        self:showInfo(_("保存书籍关联失败：") .. tostring(save_err))
        return
    end
    self:showInfo(string.format(_("已关联当前本地书籍。\n书名：%s\n作者：%s"),
        title, author ~= "" and author or _("未知")))
end

function WeReadSync:showCloudProgressForBook(book, title)
    local book_id = tostring(book.book_id or "")
    if book_id == "" then
        self:showInfo(_("该书目缺少 bookId。"))
        return
    end
    self:showInfo(_("正在读取《") .. tostring(title or book.title or book_id) .. _("》的云端进度……"))
    local started, start_err = pcall(self.reader_context.fetchCloud,
        self.reader_context, book_id, function(context, err)
            local ok, callback_err = pcall(function()
                if not context then
                    self:showInfo(_("读取云端进度失败：") .. tostring(err))
                    return
                end
                local progress_text = context.cloud_progress_available
                    and string.format("%.0f%%", context.percent) or _("暂无阅读进度")
                local chapter_text = context.chapter_title
                    or tostring(context.chapter_uid or _("未知"))
                self:showInfo(string.format(
                    _("《%s》\n云端进度：%s\n当前章节：%s\n目录章节：%d 章"),
                    tostring(context.title or title or book.title or book_id),
                    progress_text,
                    chapter_text,
                    #(context.chapters or {})
                ))
            end)
            if not ok then
                logger.err("WeReadSync: cloud progress display failed", tostring(callback_err))
                self:showInfo(_("无法显示云端进度：") .. tostring(callback_err))
            end
        end)
    if not started then
        logger.err("WeReadSync: cloud progress request failed to start", tostring(start_err))
        self:showInfo(_("无法开始读取云端进度：") .. tostring(start_err))
    end
end

function WeReadSync:bindCurrentBookFromShelf()
    self:showBookShelf()
end

function WeReadSync:unbindCurrentBook()
    local position, position_err = Position.fromUI(self.ui)
    if not position then
        self:showInfo(_("无法读取当前本地书籍：") .. tostring(position_err))
        return
    end
    local binding = self.settings:getBookBinding(position.file_path)
    if not binding then
        self:showInfo(_("当前本地书籍尚未绑定。"))
        return
    end

    local dialog
    dialog = ButtonDialog:new{
        title = string.format(
            _("确定解除当前书籍绑定？\n%s\nbookId：%s"),
            tostring(binding.title or position.file_path),
            tostring(binding.book_id or "")
        ),
        buttons = {
            {{
                text = _("解除绑定"),
                callback = function()
                    UIManager:close(dialog)
                    self.settings:unbindBook(position.file_path)
                    self:showInfo(_("当前本地书籍已解除绑定。"))
                end,
            }},
            {{
                text = _("取消"),
                callback = function() UIManager:close(dialog) end,
            }},
        },
    }
    UIManager:show(dialog)
end

function WeReadSync:showCheckpointChoiceDialog(checkpoint, current_position, on_resolved)
    local dialog
    local file_path = checkpoint.file_path
    local generation = self.sync_generation
    local function finish_resolved(message)
        if type(on_resolved) == "function" then
            local ok, err = pcall(on_resolved)
            if not ok then
                logger.err("WeReadSync: unable to continue after checkpoint choice", tostring(err))
                self:showInfo(_("暂存进度已处理，但无法继续同步。请重试手动同步。"))
            end
        else
            self:showInfo(message)
            self:startAutoSyncForCurrentBook()
        end
    end
    local function finish_choice(choice)
        pcall(UIManager.close, UIManager, dialog)
        if not self.ui or not self.ui.document or self.ui.document.file ~= file_path
            or self.sync_generation ~= generation then
            return
        end
        if choice == "restore" then
            local binding = self.settings:getBookBinding(file_path)
            local identity_ok, identity = pcall(Identity.quickFromFile, file_path)
            if not identity_ok or not identity then
                self:showInfo(_("暂时无法验证书籍文件，关闭时的进度记录仍会保留。"))
                return
            end
            local valid = Checkpoint.matches(checkpoint, file_path, binding, identity)
            if not valid then
                self.settings:clearPendingCheckpoint(file_path)
                self:showInfo(_("书籍文件已变化，已取消恢复旧进度。"))
                return
            end
            local current = Position.fromUI(self.ui)
            local ok, err
            if current and checkpoint.current_page and checkpoint.total_pages
                and current.total_pages == checkpoint.total_pages then
                ok, err = Position.gotoPage(self.ui, checkpoint.current_page)
            else
                ok, err = Position.gotoFraction(self.ui, checkpoint.fraction)
            end
            if not ok then
                self:showInfo(_("无法恢复关闭时的阅读位置：") .. tostring(err))
                return
            end
            self.settings:clearPendingCheckpoint(file_path)
            self.last_position_snapshot = Position.fromUI(self.ui)
            finish_resolved(string.format(_("已恢复关闭书籍时的进度：%.2f%%。"), checkpoint.percent))
        elseif choice == "keep" then
            self.settings:clearPendingCheckpoint(file_path)
            finish_resolved(_("已保留当前阅读位置，关闭时的进度记录已清除。"))
        end
        -- "later" deliberately keeps the checkpoint and postpones automatic checks
        -- until the next time this book is opened.
    end
    dialog = ButtonDialog:new{
        title = string.format(
            _("发现上次关闭书籍时保存的进度。\n关闭时：%.2f%%\n当前：%.2f%%\n请选择如何处理。"),
            checkpoint.percent,
            current_position and current_position.percent or 0
        ),
        buttons = {
            {{ text = string.format(_("恢复关闭时进度（%.2f%%）"), checkpoint.percent),
                callback = function() finish_choice("restore") end }},
            {{ text = _("保留当前进度"), callback = function() finish_choice("keep") end }},
            {{ text = _("稍后决定"), callback = function() finish_choice("later") end }},
        },
    }
    UIManager:show(dialog)
end
function WeReadSync:showSyncChoiceDialog(snapshot, on_resolved)
    local dialog
    local has_web_login = Cookie.hasLogin(self.settings:getWebCookies())
    local choice_in_progress = false
    local callback_called = false
    local resume_called = false
    local function resume_after_choice()
        if resume_called then return end
        resume_called = true
        if type(on_resolved) == "function" then
            local ok, err = pcall(on_resolved)
            if not ok then
                logger.err("WeReadSync: post-sync resume failed", tostring(err))
            end
        end
    end
    local function on_result(result, err)
        if callback_called then return end
        callback_called = true
        local ok, display_err = pcall(function()
            if not result then
                self:showInfo(_("同步操作失败：") .. tostring(err))
            elseif result.action == "uploaded" then
                self:showInfo(string.format(
                    _("已选择本地进度，微信读书已接受上报。\n本地进度：%.2f%%\n阅读时长 rt：0"),
                    result.percent
                ))
            elseif result.action == "downloaded" then
                self:showInfo(string.format(
                    _("已跳转到微信读书云端进度：%.2f%%。"),
                    result.percent
                ))
            else
                self:showInfo(_("已暂不处理，本地和云端进度均未修改。"))
            end
        end)
        if not ok then
            logger.err("WeReadSync: unable to display sync result", tostring(display_err))
        end
        resume_after_choice()
    end
    local function resolve(choice)
        if choice_in_progress then return end
        choice_in_progress = true
        pcall(UIManager.close, UIManager, dialog)
        local ui = self.ui
        if not ui or not ui.document or ui.document.file ~= snapshot.file_path then
            on_result(nil, "document_changed")
            return
        end
        local ok, started = pcall(self.sync_manager.resolve,
            self.sync_manager, ui, snapshot, choice, on_result)
        if not ok then
            on_result(nil, "sync_resolution_exception: " .. tostring(started))
        elseif started == false and not callback_called then
            on_result(nil, "sync_resolution_not_started")
        end
    end

    local buttons = {}
    if snapshot.cloud_progress_available then
        buttons[#buttons + 1] = {{
            text = string.format(_("使用云端进度（%.2f%%）"),
                snapshot.cloud_position_percent or snapshot.cloud_percent),
            callback = function() resolve("use_cloud") end,
        }}
    end
    buttons[#buttons + 1] = {{
        text = string.format(_("使用本地进度（%.2f%%）并上传"), snapshot.local_position.percent),
        enabled = has_web_login,
        callback = function() resolve("use_local") end,
    }}
    buttons[#buttons + 1] = {{
        text = _("暂不处理"),
        callback = function() resolve("cancel") end,
    }}

    local title
    if snapshot.cloud_progress_available then
        title = string.format(
            _("检测到进度差异。\n本地：%.2f%%\n云端：%.2f%%\n差值：%+.2f 个百分点"),
            snapshot.local_position.percent,
            snapshot.cloud_position_percent or snapshot.cloud_percent,
            snapshot.delta
        )
    else
        title = string.format(
            _("微信读书暂无云端阅读进度。\n当前本地进度：%.2f%%\n可选择上传本地进度。"),
            snapshot.local_position.percent
        )
    end
    if not has_web_login then
        title = title .. "\n" .. _("本地上传选项需要先完成 Web Reader 扫码登录。")
    end
    dialog = ButtonDialog:new{
        title = title,
        buttons = buttons,
    }
    UIManager:show(dialog)
end

function WeReadSync:syncCurrentBook(options)
    options = options or {}
    local automatic = options.automatic == true
    local request_generation = self.sync_generation or 0
    local request_path = self.ui and self.ui.document and self.ui.document.file
    local resume_auto_sync = options.resume_auto_sync == true
    local resumed_auto_sync = false
    local function resumeAutoSyncAfterCheckpoint()
        if resumed_auto_sync or not resume_auto_sync then return end
        resumed_auto_sync = true
        if self.ui and self.ui.document and self.ui.document.file == request_path then
            self:startAutoSyncForCurrentBook(true)
        end
    end
    local pending_checkpoint = request_path and self.settings:getPendingCheckpoint(request_path)
    if pending_checkpoint and not options.checkpoint_resolved then
        if not automatic then
            local current, position_err = Position.fromUI(self.ui)
            if not current then
                self:showInfo(_("无法读取当前阅读位置：") .. tostring(position_err))
                return
            end
            self:showCheckpointChoiceDialog(pending_checkpoint, current, function()
                self:syncCurrentBook({
                    checkpoint_resolved = true,
                    resume_auto_sync = self.settings:get("auto_sync", false) == true,
                })
            end)
        end
        return
    end
    if self.settings:get("api_key", "") == "" then
        if not automatic then self:showInfo(_("请先设置微信读书 Skill API Key。")) end
        resumeAutoSyncAfterCheckpoint()
        return
    end
    -- A checkpoint choice resumes the explicit manual sync. Reattach automatic
    -- page tracking without scheduling a duplicate initial cloud inspection.
    resumeAutoSyncAfterCheckpoint()
    if not automatic then self:showInfo(_("正在检查当前书籍绑定和云端进度……")) end
    self.sync_manager:inspect(self.ui, function(snapshot, err)
        -- Ignore replies belonging to a document that has since closed or changed.
        if request_generation ~= (self.sync_generation or 0)
            or not self.ui or not self.ui.document
            or self.ui.document.file ~= request_path then
            return
        end
        if not snapshot then
            if not automatic then self:showInfo(_("同步检查失败：") .. tostring(err)) end
            resumeAutoSyncAfterCheckpoint()
            return
        end
        if snapshot.status == "unbound" then
            if not automatic then self:showInfo(_("当前本地书籍尚未绑定微信读书书籍，请先从微信读书书架选择并绑定。")) end
            resumeAutoSyncAfterCheckpoint()
            return
        end
        if snapshot.status == "file_changed" then
            if not automatic then
                self:showInfo(_("检测到当前路径下的书籍文件内容与绑定时不同。为防止把进度同步到错误书籍，请重新绑定当前文件。"))
            end
            resumeAutoSyncAfterCheckpoint()
            return
        end
        if snapshot.status == "same" then
            if not automatic then
                self:showInfo(string.format(
                    _("本地与云端进度差异不超过 %.2f 个百分点，无需同步。\n本地：%.2f%%\n云端：%.2f%%"),
                    snapshot.tolerance,
                    snapshot.local_position.percent,
                    snapshot.cloud_position_percent or snapshot.cloud_percent
                ))
            end
            resumeAutoSyncAfterCheckpoint()
            return
        end
        -- Automatic mode still requires an explicit choice whenever progress differs.
        self:showSyncChoiceDialog(snapshot, resumeAutoSyncAfterCheckpoint)
    end)
end

function WeReadSync:showWebSessionStatus()
    local cookies = self.settings:getWebCookies()
    if Cookie.hasLogin(cookies) then
        self:showInfo(_("Web Reader 登录凭据已保存在本机。\nCookie 与 Skill API Key 分开保存。"))
    else
        self:showInfo(_("尚未完成 Web Reader 扫码登录。\nSkill API Key 不代表已登录 Web Reader。"))
    end
end

function WeReadSync:addToMainMenu(menu_items)
    menu_items.weread_sync = {
        text = _("微信读书进度同步"),
        sorting_hint = "tools",
        sub_item_table = {
            {
                text = _("设置 Skill API Key"),
                callback = function() self:configureApiKey() end,
            },
            {
                text = _("浏览微信读书书架"),
                callback = function() self:showBookShelf() end,
            },
            {
                text = _("扫码登录 Web Reader"),
                callback = function() self.qr_login:start() end,
            },
            {
                text = _("取消 Web Reader 登录"),
                callback = function()
                    self.qr_login:cancel()
                    self:showInfo(_("已取消当前扫码登录流程。"))
                end,
            },
            {
                text = _("查看 Web Reader 登录状态"),
                callback = function() self:showWebSessionStatus() end,
            },
            {
                text = _("手动同步当前书籍"),
                callback = function() self:syncCurrentBook() end,
            },
            {
                text = _("自动检查并提示同步"),
                checked_func = function() return self.settings:get("auto_sync", false) == true end,
                callback = function()
                    local enabled = not (self.settings:get("auto_sync", false) == true)
                    self.settings:set("auto_sync", enabled)
                    self.auto_sync:setEnabled(enabled)
                    if enabled then
                        self:onReaderReady()
                        self:showInfo(_("自动检查已开启：打开书籍时检查；阅读期间每 8 次翻页并空闲后检查。进度冲突仍由你选择。"))
                    else
                        self:showInfo(_("自动检查已关闭。"))
                    end
                end,
            },
            {
                text = _("解除当前书籍绑定"),
                callback = function() self:unbindCurrentBook() end,
            },
            {
                text = _("查看当前本地进度"),
                callback = function() self:showLocalProgress() end,
            },
        },
    }
end
return WeReadSync
