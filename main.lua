
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local InfoMessage = require("ui/widget/infomessage")
local ButtonDialog = require("ui/widget/buttondialog")
local InputDialog = require("ui/widget/inputdialog")
local UIManager = require("ui/uimanager")
local NetworkMgr = require("ui/network/manager")
local _ = require("gettext")
local logger = require("logger")
local Menu = require("ui/widget/menu")
local ImageWidget = require("ui/widget/imagewidget")
local Screen = require("device").screen
local Size = require("ui/size")
local Settings = require("weread_sync/settings")
local API = require("weread_sync/api")
local Protocol = require("weread_sync/protocol")
local CoverCache = require("weread_sync/cover_cache")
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

local WeReadSync = WidgetContainer:extend{
    name = "weread_sync",
}

function WeReadSync:init()
    self.sync_generation = 0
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
end

function WeReadSync:startAutoSyncForCurrentBook()
    if not self.auto_sync or not self.ui or not self.ui.document then return end
    local enabled = self.settings:get("auto_sync", false) == true
    self.auto_sync:setEnabled(enabled)
    if not enabled then return end
    local page
    if type(self.ui.getCurrentPage) == "function" then
        local ok, value = pcall(self.ui.getCurrentPage, self.ui)
        if ok then page = value end
    end
    self.auto_sync:onReaderReady(self.ui.document.file, page)
end

function WeReadSync:onReaderReady()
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

function WeReadSync:bindCurrentBookFromShelf(on_book_selected)
    if self.settings:get("api_key", "") == "" then
        self:showInfo(_("请先设置微信读书 Skill API Key。"))
        return
    end
    local position, position_err = Position.fromUI(self.ui)
    if not on_book_selected and (not position or type(position.file_path) ~= "string" or position.file_path == "") then
        self:showInfo(_("无法读取当前本地书籍：") .. tostring(position_err or "document_path_unavailable"))
        return
    end

    local identity
    if not on_book_selected then
        self:showInfo(_("正在计算本地书籍 SHA-256 并读取微信读书书架……"))
        local identity_err
        identity, identity_err = Identity.fromFile(position.file_path)
        if not identity then
            self:showInfo(_("无法建立本地书籍指纹：") .. tostring(identity_err))
            return
        end
    else
        self:showInfo(_("正在读取微信读书书架……"))
    end

    self.api:getShelfAsync(function(shelf, shelf_err)
        if not shelf then
            self:showInfo(_("读取微信读书书架失败：") .. tostring(shelf_err))
            return
        end
        local all_books = shelf.books or {}
        if #all_books == 0 then
            self:showInfo(_("微信读书书架没有返回可绑定的书籍记录。"))
            return
        end

        local local_title, local_author = "", ""
        local reader_ui = self.ui
        local document = reader_ui and reader_ui.document
        local props = reader_ui and reader_ui.doc_props
        if type(props) ~= "table" and document and type(document.getProps) == "function" then
            local ok, value = pcall(document.getProps, document)
            if ok and type(value) == "table" then props = value end
        end
        if type(props) == "table" then
            local_title = tostring(props.title or props.display_title or "")
            if type(props.author) == "string" then
                local_author = props.author
            elseif type(props.authors) == "string" then
                local_author = props.authors
            end
        end
        if local_title == "" and position and position.file_path then
            local_title = tostring(position.file_path):match("([^/\\]+)$") or ""
            local_title = local_title:gsub("%.[^%.]+$", "")
        end

        local function normalize_match(value)
            return tostring(value or ""):lower():gsub("[%s%p]+", "")
        end
        local normalized_title = normalize_match(local_title)
        local title_matches, author_matches = {}, {}
        if normalized_title ~= "" then
            local normalized_author = normalize_match(local_author)
            for _, book in ipairs(all_books) do
                if normalize_match(book.title) == normalized_title then
                    title_matches[#title_matches + 1] = book
                    if normalized_author ~= "" and normalize_match(book.author) == normalized_author then
                        author_matches[#author_matches + 1] = book
                    end
                end
            end
        end
        local suggested_book
        if #title_matches == 1 then
            suggested_book = title_matches[1]
        elseif #author_matches == 1 then
            suggested_book = author_matches[1]
        end

        local cover_width = Screen:scaleBySize(42)
        local cover_height = Screen:scaleBySize(58)
        local function cover_widget(path)
            if not path then return nil end
            local ok, widget = pcall(function()
                return ImageWidget:new{
                    file = path,
                    width = cover_width,
                    height = cover_height,
                    scale_factor = 0,
                    original_in_nightmode = false,
                }
            end)
            if not ok then
                logger.warn("WeReadSync: unable to create shelf cover widget", tostring(widget))
                return nil
            end
            return widget
        end
        local function cached_cover_widget(book_id)
            local ok, path = pcall(CoverCache.getCachedPath, CoverCache, book_id)
            if not ok then
                logger.warn("WeReadSync: unable to read shelf cover cache", tostring(path))
                return nil
            end
            return cover_widget(path)
        end

        local items = {}
        if suggested_book then
            items[#items + 1] = {
                text = "★ " .. suggested_book.title,
                mandatory = _("按当前本地书名匹配，请确认版本"),
                book = suggested_book,
                state = cached_cover_widget(suggested_book.book_id),
                bold = true,
            }
        end
        for _, book in ipairs(all_books) do
            items[#items + 1] = {
                text = book.title ~= "" and book.title or book.book_id,
                mandatory = book.author ~= "" and book.author or nil,
                book = book,
                state = cached_cover_widget(book.book_id),
            }
        end

        local picker
        local cover_download_running, cover_download_pending = false, false
        local requestCurrentPageCovers
        picker = Menu:new{
            title = string.format(_("微信读书书架（%d 本）"), #all_books),
            subtitle = position and _("先确认当前书名匹配项和版本；封面在后台加载")
                or _("选择目标书籍；封面在后台加载"),
            item_table = items,
            items_per_page = 8,
            covers_fullscreen = true,
            is_borderless = true,
            state_w = cover_width + Size.span.horizontal_default,
            close_callback = function() picker.closed = true end,
            onMenuSelect = function(menu, item)
                local ok, bind_err = pcall(function()
                    picker.closed = true
                    UIManager:close(menu)
                    local book = item.book
                    if on_book_selected then
                        local selected_ok, selected_err = pcall(on_book_selected, book, position)
                        if not selected_ok then
                            logger.err("WeReadSync: shelf book selection callback failed", tostring(selected_err))
                            self:showInfo(_("无法使用所选书籍：") .. tostring(selected_err))
                        end
                        return
                    end
                    self:showInfo(_("正在验证书籍并保存绑定……"))
                    self.api:getBookInfoAsync(book.book_id, function(info, info_err)
                        local callback_ok, callback_err = pcall(function()
                            if not info then
                                self:showInfo(_("书籍信息验证失败：") .. tostring(info_err))
                                return
                            end
                            local record = type(info.book) == "table" and info.book or info
                            local returned_id = record.bookId or record.book_id
                            if returned_id ~= nil and tostring(returned_id) ~= book.book_id then
                                self:showInfo(_("Gateway 返回的 bookId 不一致，未绑定。"))
                                return
                            end
                            local title = tostring(record.title or record.bookName or book.title or "")
                            local author = tostring(record.author or book.author or "")
                            local cover_url = Protocol.normalize_cover_url(record.cover or book.cover)
                            self.settings:bindBook(position.file_path, {
                                book_id = book.book_id,
                                title = title,
                                author = author,
                                cover = cover_url,
                                file_size = identity.size,
                                file_sha256 = identity.sha256,
                                file_quick_sha256 = identity.quick_sha256,
                                file_mtime = identity.mtime,
                            })
                            self:showInfo(string.format(
                                _("绑定成功。\n书名：%s\n作者：%s\nbookId：%s\n本地文件 SHA-256：已记录"),
                                title ~= "" and title or book.book_id,
                                author ~= "" and author or _("未知"),
                                book.book_id
                            ))
                        end)
                        if not callback_ok then
                            logger.err("WeReadSync: shelf bind completion failed", tostring(callback_err))
                            self:showInfo(_("绑定失败：") .. tostring(callback_err))
                        end
                    end)
                end)
                if not ok then
                    logger.err("WeReadSync: shelf bind start failed", tostring(bind_err))
                    self:showInfo(_("无法开始绑定：") .. tostring(bind_err))
                end
            end,
        }

        local function applyCoverPaths(paths)
            for _, item in ipairs(items) do
                local book_id = tostring(item.book.book_id)
                local path = paths[book_id]
                if path and not item.state then
                    item.cover_path = path
                    item.state = cover_widget(path)
                end
            end
        end

        requestCurrentPageCovers = function()
            if picker.closed then return end
            if cover_download_running then
                cover_download_pending = true
                return
            end
            local first = ((picker.page or 1) - 1) * (picker.perpage or 8) + 1
            local last = math.min(#items, first + (picker.perpage or 8) - 1)
            local records = {}
            for index = first, last do
                local item = items[index]
                if item and not item.state and item.book.cover then
                    records[#records + 1] = {
                        book_id = item.book.book_id,
                        cover_url = Protocol.normalize_cover_url(item.book.cover),
                    }
                end
            end
            if #records == 0 then return end

            cover_download_running = true
            local started, start_err = pcall(CoverCache.downloadAsync, CoverCache, records, function(paths)
                cover_download_running = false
                local ok, update_err = pcall(function()
                    if not picker.closed then
                        applyCoverPaths(paths or {})
                        picker:updateItems()
                    end
                end)
                if not ok then
                    logger.warn("WeReadSync: failed to refresh shelf cover thumbnails", tostring(update_err))
                end
                if cover_download_pending and not picker.closed then
                    cover_download_pending = false
                    local request_ok, request_err = pcall(requestCurrentPageCovers)
                    if not request_ok then
                        logger.warn("WeReadSync: unable to request next shelf cover page", tostring(request_err))
                    end
                end
            end)
            if not started then
                cover_download_running = false
                cover_download_pending = false
                logger.warn("WeReadSync: unable to start shelf cover downloads", tostring(start_err))
            end
        end

        local original_on_goto_page = picker.onGotoPage
        picker.onGotoPage = function(menu, page)
            local result = original_on_goto_page(menu, page)
            requestCurrentPageCovers()
            return result
        end
        UIManager:show(picker)
        requestCurrentPageCovers()
    end)
end

function WeReadSync:bindCurrentBook()
    self:bindCurrentBookFromShelf()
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

function WeReadSync:showCheckpointChoiceDialog(checkpoint, current_position)
    local dialog
    local file_path = checkpoint.file_path
    local generation = self.sync_generation
    local function finish_choice(choice)
        UIManager:close(dialog)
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
            self:showInfo(string.format(_("已恢复关闭书籍时的进度：%.2f%%。"), checkpoint.percent))
            self:startAutoSyncForCurrentBook()
        elseif choice == "keep" then
            self.settings:clearPendingCheckpoint(file_path)
            self:showInfo(_("已保留当前阅读位置，关闭时的进度记录已清除。"))
            self:startAutoSyncForCurrentBook()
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
function WeReadSync:showSyncChoiceDialog(snapshot)
    local dialog
    local has_web_login = Cookie.hasLogin(self.settings:getWebCookies())
    local function resolve(choice)
        UIManager:close(dialog)
        self.sync_manager:resolve(self.ui, snapshot, choice, function(result, err)
            if not result then
                self:showInfo(_("同步操作失败：") .. tostring(err))
                return
            end
            if result.action == "uploaded" then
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
    if request_path and self.settings:getPendingCheckpoint(request_path) then
        if not automatic then self:showInfo(_("请先处理上次关闭书籍时暂存的进度，再进行云端同步。")) end
        return
    end
    if self.settings:get("api_key", "") == "" then
        if not automatic then self:showInfo(_("请先设置微信读书 Skill API Key。")) end
        return
    end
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
            return
        end
        if snapshot.status == "unbound" then
            if not automatic then self:showInfo(_("当前本地书籍尚未绑定微信读书书籍，请先从微信读书书架选择并绑定。")) end
            return
        end
        if snapshot.status == "file_changed" then
            if not automatic then
                self:showInfo(_("检测到当前路径下的书籍文件内容与绑定时不同。为防止把进度同步到错误书籍，请重新绑定当前文件。"))
            end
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
            return
        end
        -- Automatic mode still requires an explicit choice whenever progress differs.
        self:showSyncChoiceDialog(snapshot)
    end)
end

function WeReadSync:testGateway()
    if self.settings:get("api_key", "") == "" then
        self:showInfo(_("请先设置微信读书 Skill API Key。"))
        return
    end
    self:showInfo(_("正在连接微信读书官方 Gateway……"))
    self.api:requestAsync("/shelf/sync", {}, function(shelf, err)
        if not shelf then
            self:showInfo(_("连接失败：") .. tostring(err))
            return
        end
        local body = shelf.data or shelf.result or shelf
        local books = type(body.books) == "table" and #body.books or 0
        local albums = type(body.albums) == "table" and #body.albums or 0
        self:showInfo(string.format(
            _("连接成功。电子书 %d 本，有声书/专辑 %d 个。"),
            books, albums
        ))
    end)
end

function WeReadSync:withSelectedBook(callback)
    if self.settings:get("api_key", "") == "" then
        self:showInfo(_("请先设置微信读书 Skill API Key。"))
        return
    end

    local position = Position.fromUI(self.ui)
    local request_path = position and position.file_path
    local request_generation = self.sync_generation or 0
    local binding = request_path and self.settings:getBookBinding(request_path)
    if binding and tostring(binding.book_id or "") ~= "" then
        if binding.file_quick_sha256 or binding.file_sha256 then
            local identity_fn = binding.file_quick_sha256 and Identity.quickFromFile or Identity.fromFile
            local ok, actual = pcall(identity_fn, request_path)
            local expected = {
                size = binding.file_size,
                quick_sha256 = binding.file_quick_sha256,
                sha256 = binding.file_sha256,
                mtime = binding.file_mtime,
            }
            if not ok or not actual or not Identity.matches(expected, actual) then
                self:showInfo(_("当前本地文件与已绑定的书籍不一致，请重新从书架选择并绑定。"))
                return
            end
        end
        local ok, err = pcall(callback, {
            book_id = tostring(binding.book_id),
            title = tostring(binding.title or ""),
            author = tostring(binding.author or ""),
            cover = binding.cover,
        }, position)
        if not ok then
            logger.err("WeReadSync: bound book action failed", tostring(err))
            self:showInfo(_("无法使用当前书籍绑定：") .. tostring(err))
        end
        return
    end

    self:bindCurrentBookFromShelf(function(book, selected_position)
        if request_generation ~= (self.sync_generation or 0)
            or (request_path and (not self.ui or not self.ui.document
                or self.ui.document.file ~= request_path)) then
            self:showInfo(_("当前书籍已切换，请重新开始操作。"))
            return
        end
        local ok, err = pcall(callback, book, selected_position or position)
        if not ok then
            logger.err("WeReadSync: selected book action failed", tostring(err))
            self:showInfo(_("无法使用所选书籍：") .. tostring(err))
        end
    end)
end

function WeReadSync:testCloudProgress()
    self:withSelectedBook(function(book)
        local book_id = tostring(book.book_id or "")
        if book_id == "" then
            self:showInfo(_("书架没有返回所选书籍的 ID。"))
            return
        end
        self:showInfo(_("正在通过官方 Gateway 读取章节目录和云端进度……"))
        local started, start_err = pcall(self.reader_context.fetchCloud,
            self.reader_context, book_id, function(context, err)
                local ok, callback_err = pcall(function()
                    if not context then
                        self:showInfo(_("官方云端读取失败：\n") .. tostring(err))
                        return
                    end
                    local progress_text = context.cloud_progress_available
                        and string.format("%.0f%%", context.percent) or _("暂无阅读进度")
                    local chapter_text = context.chapter_title
                        or tostring(context.chapter_uid or _("未知"))
                    self:showInfo(string.format(
                        _("官方接口读取成功。\n书籍：%s\n章节目录：%d 章\n云端进度：%s\n当前章节：%s\n无需 Web Reader 登录。"),
                        tostring(context.title or book.title or book_id),
                        #(context.chapters or {}),
                        progress_text,
                        chapter_text
                    ))
                end)
                if not ok then
                    logger.err("WeReadSync: cloud progress callback failed", tostring(callback_err))
                    self:showInfo(_("显示官方云端进度失败：") .. tostring(callback_err))
                end
            end)
        if not started then
            logger.err("WeReadSync: cloud progress request failed to start", tostring(start_err))
            self:showInfo(_("无法开始读取云端进度：") .. tostring(start_err))
        end
    end)
end

function WeReadSync:testReaderContext()
    if self.settings:get("api_key", "") == "" then
        self:showInfo(_("请先设置微信读书 Skill API Key。"))
        return
    end
    if not Cookie.hasLogin(self.settings:getWebCookies()) then
        self:showInfo(_("请先完成 Web Reader 扫码登录。"))
        return
    end
    self:withSelectedBook(function(book)
        local book_id = tostring(book.book_id or "")
        if book_id == "" then
            self:showInfo(_("书架没有返回所选书籍的 ID。"))
            return
        end
        self:showInfo(_("正在读取官方章节目录、云端进度和 Reader 会话信息……"))
        local started, start_err = pcall(self.reader_context.fetch,
            self.reader_context, book_id, function(context, err)
                local ok, callback_err = pcall(function()
                    if not context then
                        self:showInfo(_("Reader Context 获取失败：\n") .. tostring(err))
                        return
                    end
                    local chapter_count = #(context.chapters or {})
                    local progress_text = context.cloud_progress_available
                        and string.format("%.2f%%", context.percent) or _("不可用")
                    local chapter_text = context.chapter_title
                        or tostring(context.chapter_uid or _("未知"))
                    self:showInfo(string.format(
                        _("Reader Context 获取成功。\n书籍：%s\n章节目录：%d 章\n云端进度：%s\n当前章节：%s\npsvts：%s\n上传 token：%s"),
                        tostring(context.title or book.title or book_id),
                        chapter_count,
                        progress_text,
                        chapter_text,
                        context.psvts and _("已取得") or _("缺失"),
                        context.token and _("已取得") or _("使用协议默认值")
                    ))
                end)
                if not ok then
                    logger.err("WeReadSync: reader context callback failed", tostring(callback_err))
                    self:showInfo(_("显示 Reader Context 失败：") .. tostring(callback_err))
                end
            end)
        if not started then
            logger.err("WeReadSync: reader context request failed to start", tostring(start_err))
            self:showInfo(_("无法开始读取 Reader Context：") .. tostring(start_err))
        end
    end)
end

function WeReadSync:testProgressUpload()
    if self.settings:get("api_key", "") == "" then
        self:showInfo(_("请先设置微信读书 Skill API Key。"))
        return
    end
    if not Cookie.hasLogin(self.settings:getWebCookies()) then
        self:showInfo(_("请先完成 Web Reader 扫码登录。"))
        return
    end
    self:withSelectedBook(function(book, position)
        if not position then
            self:showInfo(_("无法读取当前本地进度；请先在 KOReader 中打开一本书。"))
            return
        end
        local book_id = tostring(book.book_id or "")
        local title = tostring(book.title or book_id)
        local author = tostring(book.author or "")
        local dialog
        dialog = ButtonDialog:new{
            title = string.format(
                _("确认将当前进度上传到这本微信读书书籍？\n书名：%s\n作者：%s\n本地进度：%.2f%%\n阅读时长 rt：0"),
                title, author ~= "" and author or _("未知"), position.percent
            ),
            buttons = {
                {{
                    text = _("确认上传"),
                    callback = function()
                        UIManager:close(dialog)
                        self:showInfo(string.format(
                            _("正在上传到《%s》：%.2f%%。阅读时长 rt 固定为 0。"),
                            title, position.percent
                        ))
                        local started, start_err = pcall(self.uploader.upload,
                            self.uploader, book_id, position, function(result, err)
                                local ok, callback_err = pcall(function()
                                    if not result then
                                        self:showInfo(_("上传失败：") .. tostring(err))
                                        return
                                    end
                                    self:showInfo(string.format(
                                        _("微信读书已接受进度上报。\n书籍：%s\n本地进度：%.2f%%\n阅读时长 rt：0"),
                                        title, result.progress or position.percent
                                    ))
                                end)
                                if not ok then
                                    logger.err("WeReadSync: progress upload callback failed", tostring(callback_err))
                                    self:showInfo(_("显示上传结果失败：") .. tostring(callback_err))
                                end
                            end)
                        if not started then
                            logger.err("WeReadSync: progress upload failed to start", tostring(start_err))
                            self:showInfo(_("无法开始上传进度：") .. tostring(start_err))
                        end
                    end,
                }},
                {{
                    text = _("取消"),
                    callback = function() UIManager:close(dialog) end,
                }},
            },
        }
        UIManager:show(dialog)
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
                text = _("测试微信读书连接"),
                callback = function() self:testGateway() end,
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
                text = _("测试官方云端进度读取"),
                callback = function() self:testCloudProgress() end,
            },
            {
                text = _("测试 Reader Context（上传准备）"),
                callback = function() self:testReaderContext() end,
            },
            {
                text = _("测试上传当前阅读进度（rt=0）"),
                callback = function() self:testProgressUpload() end,
            },
            {
                text = _("从微信读书书架选择并绑定当前书籍"),
                callback = function() self:bindCurrentBookFromShelf() end,
            },
            {
                text = _("解除当前书籍绑定"),
                callback = function() self:unbindCurrentBook() end,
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
                text = _("手动同步当前书籍"),
                callback = function() self:syncCurrentBook() end,
            },

            {
                text = _("查看当前本地进度"),
                callback = function() self:showLocalProgress() end,
            },
            {
                text = _("当前开发状态"),
                callback = function()
                    local configured = self.settings:get("api_key", "") ~= ""
                    local web_logged_in = Cookie.hasLogin(self.settings:getWebCookies())
                    self:showInfo(
                        _("已完成：官方 Gateway 读取、Reader Context、进度上传代码、书籍绑定、手动冲突处理和后台 HTTP。\n")
                        .. _("Skill API Key：") .. (configured and _("已设置") or _("未设置"))
                        .. _("\nWeb Reader：") .. (web_logged_in and _("已保存登录凭据") or _("未登录"))
                        .. _("\n尚未完成：扫码登录实机验证、真实 Reader Context/上传验证、完整身份校验和自动同步。")
                    )
                end,
            },
        },
    }
end

return WeReadSync
