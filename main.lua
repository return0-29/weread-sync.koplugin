
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local InfoMessage = require("ui/widget/infomessage")
local ButtonDialog = require("ui/widget/buttondialog")
local InputDialog = require("ui/widget/inputdialog")
local ProgressbarDialog = require("ui/widget/progressbardialog")
local ScrollTextWidget = require("ui/widget/scrolltextwidget")
local Font = require("ui/font")
local Screen = require("device").screen
local UIManager = require("ui/uimanager")
local NetworkMgr = require("ui/network/manager")
local _ = require("gettext")
local logger = require("logger")
local Settings = require("weread_sync/settings")
local API = require("weread_sync/api")
local Protocol = require("weread_sync/protocol")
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
local ShelfBooks = require("weread_sync/shelf_books")
local ShelfView = require("weread_sync/shelf_view")
local LocalShelf = require("weread_sync/local_shelf")
local SimpleUI = require("weread_sync/simpleui_bridge")
local Updater = require("weread_sync/updater")
local DataStorage = require("datastorage")

local WeReadSync = WidgetContainer:extend{
    name = "weread_sync",
}

function WeReadSync:init()
    self.sync_generation = 0
    self.book_info_cache = {}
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

    -- OTA 自更新组件。当前版本来自 _meta.lua；plugin_path 由 pluginloader 注入
    -- 到实例（self.path）。任何一步失败都不影响插件其他功能。
    local version = "0.0.0"
    local ok_meta, meta = pcall(require, "_meta")
    if ok_meta and type(meta) == "table" and meta.version then
        version = tostring(meta.version)
    end
    self.current_version = version
    self.updater = Updater:new({
        current_version = version,
        plugin_path = self.path,
        data_dir = DataStorage:getDataDir(),
        timeout = 15,
    })

    self.ui.menu:registerToMainMenu(self)
    -- Optional SimpleUI integration: registers quick actions and home screen
    -- modules. Silently does nothing when SimpleUI is not installed.
    SimpleUI.attach()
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
    if not self.auto_sync or not self.ui or not self.ui.document then return end
    local file_path = self.ui.document.file
    if self.active_document_path ~= file_path then
        self.sync_generation = self.sync_generation + 1
        self.active_document_path = file_path
        self.last_position_snapshot = nil
        self:maybePromptBinding()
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

-- 打开本地书时，若该书未关联且微信读书书架里有同名书，则温和提示一次。
-- 每本书只提示一次；用户可选择「不再提示」全局关闭。
function WeReadSync:maybePromptBinding()
    if self.settings:get("api_key", "") == "" then return end
    if self.settings:get("disable_bind_prompt", false) == true then return end
    if not self.ui or not self.ui.document then return end
    local file_path = self.ui.document.file
    if type(file_path) ~= "string" or file_path == "" then return end
    if self.settings:getBookBinding(file_path) then return end

    local prompted = self.settings:get("bind_prompted_files", {})
    if type(prompted) == "table" and prompted[file_path] then return end
    self.settings:update("bind_prompted_files", function(t)
        t[file_path] = os.time()
    end)

    local title = file_path:gsub(".*/", ""):gsub("%.[^%.]*$", "")
    if title == "" then return end

    local ok, start_err = pcall(self.api.getShelfAsync, self.api, function(shelf, err)
        local cb_ok, cb_err = pcall(function()
            if not shelf then return end
            local all_books = shelf.books or {}
            local matches = {}
            local lt = title:lower()
            for _, book in ipairs(all_books) do
                local bt = tostring(book.title or ""):lower()
                if lt ~= "" and bt ~= ""
                    and (bt == lt or bt:find(lt, 1, true) or lt:find(bt, 1, true)) then
                    matches[#matches + 1] = book
                end
            end
            if #matches > 0 then
                self:showBindPromptDialog(file_path, title, matches, all_books)
            end
        end)
        if not cb_ok then
            logger.warn("WeReadSync: bind prompt check failed", tostring(cb_err))
        end
    end)
    if not ok then
        logger.warn("WeReadSync: bind prompt shelf request failed", tostring(start_err))
    end
end

-- 关联提示弹窗。
function WeReadSync:showBindPromptDialog(file_path, title, matches, all_books)
    local dialog
    dialog = ButtonDialog:new{
        title = string.format(
            _("检测到微信读书书架中有与《%s》匹配的书籍。\n是否关联以同步进度？"),
            title
        ),
        buttons = {
            {{
                text = _("关联"),
                callback = function()
                    UIManager:close(dialog)
                    self:showBindPicker({ file_path = file_path, title = title },
                        matches, all_books)
                end,
            }},
            {{
                text = _("忽略"),
                callback = function() UIManager:close(dialog) end,
            }},
            {{
                text = _("不再提示"),
                callback = function()
                    UIManager:close(dialog)
                    self.settings:set("disable_bind_prompt", true)
                end,
            }},
        },
    }
    UIManager:show(dialog)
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

function WeReadSync:showInfo(message, timeout)
    UIManager:show(InfoMessage:new{ text = message, timeout = timeout })
end

-- 显示一个带动画的忙碌进度条，用于需要等待网络的异步流程。
-- 返回 { close = function }，流程结束时务必调用 close()。
function WeReadSync:showBusyDialog(title, subtitle)
    local dialog
    local closed = false
    dialog = ProgressbarDialog:new{
        title = title or _("正在处理……"),
        subtitle = subtitle or _("请稍候"),
        progress_max = 100,
        refresh_time_seconds = 0.4,
    }
    local original_on_close = dialog.onCloseWidget
    dialog.onCloseWidget = function(widget)
        closed = true
        if original_on_close then original_on_close(widget) end
    end
    dialog:show()
    local value, direction = 8, 1
    local function animate()
        if closed or not dialog then return end
        value = value + direction * 15
        if value >= 90 then
            value = 90
            direction = -1
        elseif value <= 8 then
            value = 8
            direction = 1
        end
        pcall(dialog.reportProgress, dialog, value)
        UIManager:scheduleIn(0.2, animate)
    end
    animate()
    return {
        close = function()
            if closed then return end
            closed = true
            pcall(UIManager.close, UIManager, dialog)
        end,
    }
end

-- Unified authorization entry point: one QR scan authenticates the Web Reader
-- session and obtains the official Skills API Key. Fallback for manual pasting
-- remains available via configureApiKey.
function WeReadSync:connectWeRead()
    if self.qr_login and type(self.qr_login.start) == "function" then
        self.qr_login:start()
    else
        self:showInfo(_("扫码连接组件不可用。"))
    end
end

function WeReadSync:configureApiKey()
    local dialog
    dialog = InputDialog:new{
        title = _("手动设置 Skill API Key"),
        description = _("推荐优先使用「扫码连接微信读书」自动获取 Key。仅当扫码流程不可用时，才需要在此手动粘贴。"),
        input = self.settings:get("api_key", ""),
        input_hint = _("粘贴从微信读书 Skill 获取的 wrk- 开头的 API Key"),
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
        self:showInfo(_("请先「扫码连接微信读书」获取 Skill API Key。"))
        return
    end
    local ok, view = pcall(ShelfView.new, ShelfView, { host = self })
    if not ok or not view then
        logger.err("WeReadSync: unable to open shelf view", tostring(view))
        self:showInfo(_("无法打开书架：") .. tostring(view))
        return
    end
    UIManager:show(view)
end
function WeReadSync:showBookDetails(book)
    book = type(book) == "table" and book or {}
    local book_id = tostring(book.book_id or "")
    local book_title = tostring(book.title or "")

    -- 缺少 bookId 时，若有书名，先通过官方搜索接口补全 bookId。
    if book_id == "" then
        if book_title ~= "" then
            self:resolveBookIdByTitle(book, book_title)
            return
        end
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
        if record.newRating then
            details[#details + 1] = _("评分：") .. string.format("%.1f", tonumber(record.newRating) / 10)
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
        -- 先显示再追加正文，避免依赖尚未布局的可用宽度。
        -- 正文仅用文字、不嵌封面缩略图，规避 Android 端 native 渲染崩溃。
        UIManager:show(dialog)
        local width = math.max(Screen:scaleBySize(120),
            Screen:getWidth() - 2 * Screen:scaleBySize(24))
        local add_ok, add_err = pcall(dialog.addWidget, dialog, ScrollTextWidget:new{
            text = detail_text,
            width = width,
            height = math.min(Screen:getHeight() * 0.5, Screen:scaleBySize(440)),
            scroll_by_pan = true,
            face = Font:getFace("infofont"),
        })
        if not add_ok then
            logger.warn("WeReadSync: unable to attach book details widget", tostring(add_err))
        end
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
    local busy = self:showBusyDialog(_("正在读取书籍详情"), _("正在读取官方书籍简介……"))
    self.api:getBookInfoAsync(book_id, function(info, err)
        busy.close()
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

-- 缺少 bookId 时通过官方书城搜索按书名定位，取标题完全匹配的结果
-- （否则取第一个），补全 bookId 后继续打开详情。
function WeReadSync:resolveBookIdByTitle(book, title)
    local busy = self:showBusyDialog(_("正在查找书籍"),
        string.format(_("正在通过书名查找《%s》……"), tostring(title)))
    local started, start_err = pcall(self.api.searchBooksAsync, self.api, title,
        { scope = 10 }, function(result, err)
            busy.close()
            local ok, callback_err = pcall(function()
                if not result or type(result.books) ~= "table" or #result.books == 0 then
                    self:showInfo(_("未能通过书名找到该书，无法读取详情。"))
                    return
                end
                local matched
                local lt = tostring(title):lower()
                for _, candidate in ipairs(result.books) do
                    local ct = tostring(candidate.title or ""):lower()
                    if ct ~= "" and ct == lt then
                        matched = candidate
                        break
                    end
                end
                matched = matched or result.books[1]
                book.book_id = tostring(matched.book_id or "")
                book.title = tostring(matched.title or title)
                if not book.author or book.author == "" then
                    book.author = tostring(matched.author or "")
                end
                if book.book_id == "" then
                    self:showInfo(_("官方搜索未能返回该书 bookId，无法读取详情。"))
                    return
                end
                self:showBookDetails(book)
            end)
            if not ok then
                logger.err("WeReadSync: resolve book id failed", tostring(callback_err))
                self:showInfo(_("无法查找书籍：") .. tostring(callback_err))
            end
        end)
    if not started then
        busy.close()
        self:showInfo(_("无法开始查找书籍：") .. tostring(start_err))
    end
end

function WeReadSync:bindShelfBookToCurrentDocument(book, record)
    local position, position_err = Position.fromUI(self.ui)
    if not position or type(position.file_path) ~= "string" or position.file_path == "" then
        self:showInfo(_("请先在 KOReader 中打开要关联的本地书籍：") .. tostring(position_err or ""))
        return
    end
    local path = position.file_path
    local generation = self.sync_generation or 0
    local busy = self:showBusyDialog(_("正在关联"), _("正在计算本地书籍指纹……"))
    local started, start_err = pcall(Identity.fromFileAsync, path, function(identity, identity_err)
        busy.close()
        local ok, cb_err = pcall(function()
            if not identity then
                self:showInfo(_("无法读取本地书籍：") .. tostring(identity_err))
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
        end)
        if not ok then
            logger.err("WeReadSync: unable to finish binding", tostring(cb_err))
            self:showInfo(_("保存书籍关联失败：") .. tostring(cb_err))
        end
    end)
    if not started then
        busy.close()
        self:showInfo(_("无法开始计算指纹：") .. tostring(start_err))
    end
end

-- 绑定本地文件到云端书（用于本地书架里的未关联书，不要求该书正在打开）。
function WeReadSync:bindLocalFileToCloudBook(file_path, cloud_book)
    if type(file_path) ~= "string" or file_path == "" then
        self:showInfo(_("无法确定要关联的本地书籍。"))
        return
    end
    local book_id = tostring(cloud_book and cloud_book.book_id or "")
    if book_id == "" then
        self:showInfo(_("云端书籍缺少 bookId，无法关联。"))
        return
    end
    local busy = self:showBusyDialog(_("正在关联"), _("正在计算本地书籍指纹……"))
    local started, start_err = pcall(Identity.fromFileAsync, file_path, function(identity, identity_err)
        busy.close()
        local ok, cb_err = pcall(function()
            if not identity then
                self:showInfo(_("无法读取本地书籍：") .. tostring(identity_err))
                return
            end
            local title = tostring(cloud_book.title or book_id)
            local author = tostring(cloud_book.author or "")
            local saved, save_err = pcall(self.settings.bindBook, self.settings, file_path, {
                book_id = book_id,
                title = title,
                author = author,
                cover = Protocol.normalize_cover_url(cloud_book.cover),
                file_size = identity.size,
                file_sha256 = identity.sha256,
                file_quick_sha256 = identity.quick_sha256,
                file_mtime = identity.mtime,
            })
            if not saved then
                logger.err("WeReadSync: unable to save local binding", tostring(save_err))
                self:showInfo(_("保存书籍关联失败：") .. tostring(save_err))
                return
            end
            self:showInfo(string.format(_("已关联本地书籍。\n书名：%s\n作者：%s"),
                title, author ~= "" and author or _("未知")))
        end)
        if not ok then
            logger.err("WeReadSync: unable to finish local binding", tostring(cb_err))
            self:showInfo(_("保存书籍关联失败：") .. tostring(cb_err))
        end
    end)
    if not started then
        busy.close()
        self:showInfo(_("无法开始计算指纹：") .. tostring(start_err))
    end
end

-- 已关联本地书的操作菜单（查看云端进度 / 解除关联）。
function WeReadSync:showLocalBookMenu(local_book)
    local binding = local_book and local_book.binding
    if type(binding) ~= "table" or tostring(binding.book_id or "") == "" then
        self:showInfo(_("该本地书籍尚未关联。"))
        return
    end
    local book_id = tostring(binding.book_id)
    local title = tostring(binding.title or local_book.title or book_id)
    local dialog
    dialog = ButtonDialog:new{
        title = title,
        buttons = {
            {{
                text = _("查看云端进度"),
                callback = function()
                    UIManager:close(dialog)
                    self:showCloudProgressForBook({ book_id = book_id, title = title }, title)
                end,
            }},
            {{
                text = _("解除关联"),
                callback = function()
                    UIManager:close(dialog)
                    self.settings:unbindBook(local_book.file_path)
                    self:showInfo(_("已解除该本地书籍的关联。"))
                end,
            }},
            {{
                text = _("关闭"),
                callback = function() UIManager:close(dialog) end,
            }},
        },
    }
    UIManager:show(dialog)
end

-- 未关联本地书：拉取云端书架，按书名匹配，弹出关联选择。
function WeReadSync:promptBindLocalBook(local_book)
    local file_path = local_book and local_book.file_path
    if type(file_path) ~= "string" or file_path == "" then
        self:showInfo(_("无法确定要关联的本地书籍。"))
        return
    end
    local local_title = tostring(local_book.title or "")
    local busy = self:showBusyDialog(_("正在匹配书架"), _("正在读取微信读书书架……"))

    local started, start_err = pcall(self.api.getShelfAsync, self.api, function(shelf, err)
        busy.close()
        local ok, cb_err = pcall(function()
            if not shelf then
                self:showInfo(_("读取微信读书书架失败：") .. tostring(err))
                return
            end
            local all_books = shelf.books or {}
            local matches = {}
            local lt = local_title:lower()
            for _, book in ipairs(all_books) do
                local bt = tostring(book.title or ""):lower()
                if lt ~= "" and bt ~= ""
                    and (bt == lt or bt:find(lt, 1, true) or lt:find(bt, 1, true)) then
                    matches[#matches + 1] = book
                end
            end
            self:showBindPicker(local_book, matches, all_books)
        end)
        if not ok then
            logger.err("WeReadSync: prompt bind failed", tostring(cb_err))
        end
    end)
    if not started then
        busy.close()
        self:showInfo(_("无法开始读取书架：") .. tostring(start_err))
    end
end

-- 关联选择器：优先展示匹配项，也提供完整书架手动选择。
function WeReadSync:showBindPicker(local_book, matches, all_books)
    local file_path = local_book.file_path
    local local_title = tostring(local_book.title or "")
    local items = {}
    local chooser

    local function pick(book)
        if chooser then UIManager:close(chooser) end
        self:bindLocalFileToCloudBook(file_path, book)
    end

    if #matches > 0 then
        items[#items + 1] = {
            text = string.format(_("为「%s」找到 %d 本匹配书籍："), local_title, #matches),
            bold = true,
            select_enabled = false,
        }
        for _, book in ipairs(matches) do
            items[#items + 1] = {
                text = tostring(book.title or book.book_id),
                mandatory = tostring(book.author or ""),
                callback = function() pick(book) end,
            }
        end
    else
        items[#items + 1] = {
            text = _("未找到同名书籍，可从完整书架手动选择"),
            select_enabled = false,
            dim = true,
        }
    end

    items[#items + 1] = {
        text = _("从微信读书书架手动选择……"),
        callback = function()
            if chooser then UIManager:close(chooser) end
            self:showCloudBookPicker(file_path, all_books)
        end,
    }

    chooser = ShelfMenu:new{
        title = string.format(_("关联本地书籍「%s」"), local_title),
        close_callback = function() end,
    }
    chooser:showList(items)
    UIManager:show(chooser)
end

-- 完整云端书架手动选择。
function WeReadSync:showCloudBookPicker(file_path, books)
    local items = {}
    for _, book in ipairs(books or {}) do
        items[#items + 1] = {
            text = tostring(book.title or book.book_id),
            mandatory = tostring(book.author or ""),
            callback = function()
                self:bindLocalFileToCloudBook(file_path, book)
            end,
        }
    end
    if #items == 0 then
        self:showInfo(_("微信读书书架没有可关联的电子书。"))
        return
    end
    local chooser
    chooser = ShelfMenu:new{
        title = _("选择要关联的微信读书书籍"),
        close_callback = function() if chooser then UIManager:close(chooser) end end,
    }
    chooser:showList(items)
    UIManager:show(chooser)
end

function WeReadSync:showCloudProgressForBook(book, title)
    local book_id = tostring(book.book_id or "")
    if book_id == "" then
        self:showInfo(_("该书目缺少 bookId。"))
        return
    end
    local busy = self:showBusyDialog(_("正在读取云端进度"),
        string.format(_("正在读取《%s》……"), tostring(title or book.title or book_id)))
    local started, start_err = pcall(self.reader_context.fetchCloud,
        self.reader_context, book_id, function(context, err)
            busy.close()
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
        busy.close()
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
    local resolve_progress
    local function on_result(result, err)
        if resolve_progress then resolve_progress.close(); resolve_progress = nil end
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
        if choice == "use_local" then
            resolve_progress = self:showBusyDialog(_("正在上传本地进度"), _("正在同步到微信读书……"))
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
        if not automatic then self:showInfo(_("请先「扫码连接微信读书」获取 Skill API Key。")) end
        resumeAutoSyncAfterCheckpoint()
        return
    end
    -- A checkpoint choice resumes the explicit manual sync. Reattach automatic
    -- page tracking without scheduling a duplicate initial cloud inspection.
    resumeAutoSyncAfterCheckpoint()
    local busy
    if not automatic then
        busy = self:showBusyDialog(_("正在同步当前书籍"), _("正在检查绑定与云端进度……"))
    end
    local function inspect_done(snapshot, err)
        if busy then busy.close(); busy = nil end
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
            if not automatic then self:showInfo(_("当前本地书籍尚未关联微信读书书籍，请到书架里选择并关联。")) end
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
    end
    local ok, inspect_err = pcall(self.sync_manager.inspect, self.sync_manager, self.ui, inspect_done)
    if not ok then
        if busy then busy.close(); busy = nil end
        if not automatic then self:showInfo(_("同步检查失败：") .. tostring(inspect_err)) end
        resumeAutoSyncAfterCheckpoint()
    end
end

function WeReadSync:showWebSessionStatus()
    local cookies = self.settings:getWebCookies()
    local api_key = self.settings:get("api_key", "")
    local lines = {}
    if Cookie.hasLogin(cookies) then
        lines[#lines + 1] = _("Web Reader 登录凭据：已保存。")
    else
        lines[#lines + 1] = _("Web Reader 登录凭据：未登录。")
    end
    if api_key ~= "" then
        lines[#lines + 1] = _("Skill API Key：已保存。")
    else
        lines[#lines + 1] = _("Skill API Key：未设置。")
    end
    lines[#lines + 1] = _("推荐使用「扫码连接微信读书」，一次扫码同时完成两项授权。")
    self:showInfo(table.concat(lines, "\n"))
end

-- ---------------------------------------------------------------------------
-- OTA 自更新
-- ---------------------------------------------------------------------------

-- 检查 GitHub 上的最新正式版。results 回到 UI 线程后再决定是否提示。
function WeReadSync:checkForUpdates(manual)
    if not self.updater then
        if manual then self:showInfo(_("更新组件不可用。")) end
        return
    end
    if manual and not NetworkMgr:isOnline() then
        -- 手动检查尊重 KOReader 的联网提示流程；自动检查则静默跳过。
        NetworkMgr:promptWifiOn()
        self:showInfo(_("请联网后再检查更新。"))
        return
    end
    local busy
    if manual then
        busy = self:showBusyDialog(_("检查更新"), _("正在连接 GitHub 获取最新版本……"))
    end
    local started, start_err = pcall(self.updater.checkAsync, self.updater, function(result, err)
        if busy then busy.close() end
        if not result then
            if manual then
                self:showInfo(_("检查更新失败：") .. tostring(err))
            end
            return
        end
        self.latest_release = result
        if not Updater.is_newer(result.version, self.current_version) then
            if manual then
                self:showInfo(string.format(_("已是最新版本（%s）。"), self.current_version))
            end
            return
        end
        self:showUpdateDialog(result)
    end)
    if not started and manual then
        if busy then busy.close() end
        self:showInfo(_("无法开始检查更新：") .. tostring(start_err))
    end
end

-- 显示"发现新版本"对话框，列出版本与更新说明，用户确认后下载安装。
function WeReadSync:showUpdateDialog(result)
    local notes = result.notes or ""
    if #notes > 600 then notes = notes:sub(1, 600) .. "…" end
    local message = string.format(_("发现新版本 %s\n当前版本 %s"), result.version, self.current_version)
    if notes ~= "" then message = message .. "\n\n" .. notes end
    local dialog
    local buttons = {
        {
            {
                text = _("下载并安装"),
                callback = function()
                    UIManager:close(dialog)
                    self:downloadAndInstall(result)
                end,
            },
        },
        {
            {
                text = _("稍后"),
                callback = function() UIManager:close(dialog) end,
            },
        },
    }
    if result.html_url and result.html_url ~= "" then
        buttons[#buttons + 1] = {
            {
                text = _("打开发布页"),
                callback = function()
                    UIManager:close(dialog)
                    local ok = pcall(function()
                        local SocketUtil = require("socketutil")
                        SocketUtil:open_url(result.html_url)
                    end)
                    if not ok then self:showInfo(_("无法打开链接：") .. result.html_url) end
                end,
            },
        }
    end
    dialog = ButtonDialog:new{
        title = _("插件更新"),
        buttons = buttons,
    }
    -- 说明文字放进可滚动区域，避免长文本溢出屏幕。
    local ScrollTextWidget = require("ui/widget/scrolltextwidget")
    dialog:addWidget(ScrollTextWidget:new{
        text = message,
        width = math.max(Screen:scaleBySize(120), Screen:getWidth() - Screen:scaleBySize(140)),
        height = math.min(Screen:getHeight() * 0.5, Screen:scaleBySize(420)),
        face = Font:getFace("infofont"),
        scroll_by_pan = true,
    })
    UIManager:show(dialog)
end

-- 下载 zip 并安装，完成后提示重启 KOReader 生效。
function WeReadSync:downloadAndInstall(result)
    if not result.download_url or result.download_url == "" then
        self:showInfo(_("该版本没有可下载的插件包，请前往发布页手动下载。"))
        return
    end
    local dest = self.updater.data_dir .. "/weread-sync-update-" .. result.version .. ".zip"
    local busy = self:showBusyDialog(_("下载更新包"), _("正在下载 ") .. result.asset_name)
    local started, start_err = pcall(self.updater.downloadAsync, self.updater, result.download_url, dest, function(zip_path, err)
        if busy then busy.close() end
        if not zip_path then
            self:showInfo(_("下载更新包失败：") .. tostring(err))
            return
        end
        local install_busy = self:showBusyDialog(_("安装更新"), _("正在解压并安装，请勿中断……"))
        -- install 是本地同步操作，放到下一 tick 执行，让忙碌对话框先绘制。
        UIManager:nextTick(function()
            local backup, ierr = Updater.install_sync(zip_path, self.updater.plugin_path, self.updater.data_dir)
            if install_busy then install_busy.close() end
            if not backup then
                local msg = tostring(ierr)
                if msg == "development_install" then
                    self:showInfo(_("检测到开发版安装（含 .git），为避免覆盖工作区，未自动更新。请手动 git pull。"))
                else
                    self:showInfo(_("安装失败，已尝试回滚：") .. msg)
                end
                return
            end
            self:showRestartPrompt()
        end)
    end)
    if not started then
        if busy then busy.close() end
        self:showInfo(_("无法开始下载：") .. tostring(start_err))
    end
end

-- 安装成功后提示重启（Lua 模块有缓存，必须重启才生效）。
function WeReadSync:showRestartPrompt()
    local dialog
    dialog = ButtonDialog:new{
        title = _("更新已安装"),
        buttons = {
            {
                {
                    text = _("立即重启 KOReader"),
                    callback = function()
                        UIManager:close(dialog)
                        UIManager:restartKOReader()
                    end,
                },
            },
            {
                {
                    text = _("稍后重启"),
                    callback = function() UIManager:close(dialog) end,
                },
            },
        },
    }
    dialog:addWidget(require("ui/widget/textwidget"):new{
        text = _("插件文件已更新，需要重启 KOReader 才能加载新版本。"),
        face = Font:getFace("infofont"),
        max_width = Screen:getWidth() - Screen:scaleBySize(140),
    })
    UIManager:show(dialog)
end

-- 从 .bak 回滚到上一版本。
function WeReadSync:rollbackUpdate()
    local ok, err = Updater.rollback_sync(self.updater.plugin_path, self.updater.data_dir)
    if not ok then
        self:showInfo(_("回滚失败：") .. tostring(err))
        return
    end
    self:showRestartPrompt()
end

function WeReadSync:addToMainMenu(menu_items)
    menu_items.weread_sync = {
        text = _("微信读书进度同步"),
        sorting_hint = "tools",
        sub_item_table = {
            {
                text = _("扫码连接微信读书"),
                callback = function() self:connectWeRead() end,
            },
            {
                text = _("书架"),
                callback = function() self:showBookShelf() end,
            },
            {
                text = _("检查更新"),
                callback = function() self:checkForUpdates(true) end,
            },
            {
                text = _("回滚到上一版本"),
                callback = function() self:rollbackUpdate() end,
            },
            {
                text = _("手动设置 Skill API Key"),
                callback = function() self:configureApiKey() end,
            },
            {
                text = _("取消扫码连接"),
                callback = function()
                    self.qr_login:cancel()
                    self:showInfo(_("已取消当前扫码登录流程。"))
                end,
            },
            {
                text = _("查看登录与授权状态"),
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
