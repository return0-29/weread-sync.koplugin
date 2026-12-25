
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
local OpenChoice = require("weread_sync/open_choice")
local ShelfBooks = require("weread_sync/shelf_books")
local ShelfView = require("weread_sync/shelf_view")
local LocalShelf = require("weread_sync/local_shelf")
local SimpleUI = require("weread_sync/simpleui_bridge")
local Updater = require("weread_sync/updater")
local DataStorage = require("datastorage")

local WeReadSync = WidgetContainer:extend{
    name = "weread_sync",
}

local pending_open_sync = nil -- { file_path = string, expires_at = number }
-- NOTE: module locals do NOT survive opening a book: KOReader dofile()s
-- main.lua again for the ReaderUI instance, wiping state set from the
-- FileManager/shelf instance. The explicit-pull intent is therefore
-- persisted in settings (pending_open_sync) and read back onReaderReady.

local function pullDiag(settings, fmt, ...)
    local msg = string.format("WeReadSync PULL " .. fmt, ...)
    if settings and settings:get("diag_log", false) == true then
        logger.warn(msg)
    else
        logger.info(msg)
    end
end

local AUTO_SYNC_PROFILES = {
    conservative = {
        label = "省电（20 页 / 30 秒空闲 / 5 分钟冷却）",
        short = "省电",
        page_threshold = 20,
        idle_delay = 30,
        min_interval = 300,
    },
    standard = {
        label = "标准（8 页 / 20 秒空闲 / 3 分钟冷却）",
        short = "标准",
        page_threshold = 8,
        idle_delay = 20,
        min_interval = 180,
    },
    active = {
        label = "积极（3 页 / 10 秒空闲 / 1 分钟冷却）",
        short = "积极",
        page_threshold = 3,
        idle_delay = 10,
        min_interval = 60,
    },
}

local function getAutoSyncProfile(key)
    return AUTO_SYNC_PROFILES[tostring(key or "standard")] or AUTO_SYNC_PROFILES.standard
end

local function normalizeAutoSyncProfileKey(key)
    key = tostring(key or "standard")
    if AUTO_SYNC_PROFILES[key] then return key end
    return "standard"
end

function WeReadSync:getAutoSyncMode()
    if not self.settings or self.settings:get("auto_sync", false) ~= true then
        return "off"
    end
    return normalizeAutoSyncProfileKey(self.settings:get("auto_sync_profile", "standard"))
end

function WeReadSync:setAutoSyncMode(mode)
    if mode == "off" then
        if self.settings then
            self.settings:set("auto_sync", false)
        end
        if self.auto_sync then
            self.auto_sync:setEnabled(false)
        end
        self:showInfo(_("已关闭自动同步，仅保留手动同步。"))
        return
    end
    local norm = normalizeAutoSyncProfileKey(mode)
    local cfg = AUTO_SYNC_PROFILES[norm]
    local was_enabled = self.settings and self.settings:get("auto_sync", false) == true
    if self.settings then
        self.settings:set("auto_sync_profile", norm)
        self.settings:set("auto_sync", true)
    end
    if self.auto_sync then
        if type(self.auto_sync.configure) == "function" then
            self.auto_sync:configure({
                page_threshold = cfg.page_threshold,
                idle_delay = cfg.idle_delay,
                min_interval = cfg.min_interval,
            })
        end
        self.auto_sync:setEnabled(true)
    end
    if not was_enabled then
        self:onReaderReady()
    end
    self:showInfo(string.format(
        _("已设为「%s」档：每 %d 页、空闲 %d 秒、冷却 %d 秒。"),
        cfg.short, cfg.page_threshold, cfg.idle_delay, cfg.min_interval
    ))
end

function WeReadSync:init()
    self.sync_generation = 0
    self.book_info_cache = {}
    self.active_document_path = nil
    self.last_position_snapshot = nil
    self.settings = Settings:new()
    self.api = API:new({ settings = self.settings, timeout = 12 })
    self.web_client = WebClient:new(self.settings, { timeout = 8 })
    self.qr_login = QRLogin:new(self, self.web_client, self.settings)
    self.reader_context = ReaderContext:new(self.api, self.web_client)
    self.uploader = Uploader:new(self.reader_context, self.web_client)
    self.sync_manager = SyncManager:new(self.settings, self.reader_context, self.uploader, {
        tolerance = 0.5,
        identity = Identity,
    })
    local profile = AUTO_SYNC_PROFILES.standard
    if self.settings and type(self.settings.get) == "function" then
        local ok_p, saved_key = pcall(self.settings.get, self.settings, "auto_sync_profile", "standard")
        if ok_p then profile = getAutoSyncProfile(saved_key) end
    end
    self.auto_sync = AutoSync:new(UIManager, function(reason)
        self:syncCurrentBook({ automatic = true, reason = reason })
    end, {
        page_threshold = profile.page_threshold,
        idle_delay = profile.idle_delay,
        min_interval = profile.min_interval,
        recovery_min_interval = 30,
        is_online = function() return NetworkMgr:isOnline() end,
    })
    self.auto_sync:setEnabled(self.settings:get("auto_sync", false))

    -- OTA 自更新组件。当前版本来自 _meta.lua；plugin_path 由 pluginloader 注入
    -- 到实例（self.path）。任何一步失败都不影响插件其他功能。
    local version
    local plugin_dir = self.path
    if not plugin_dir or plugin_dir == "" then
        local info = debug and debug.getinfo and debug.getinfo(1, "S")
        if info and type(info.source) == "string" and info.source:sub(1, 1) == "@" then
            plugin_dir = info.source:sub(2):match("^(.*)/[^/]+$")
        end
    end
    if plugin_dir and plugin_dir ~= "" then
        local ok_meta, meta = pcall(dofile, plugin_dir .. "/_meta.lua")
        if ok_meta and type(meta) == "table" and meta.version then
            version = tostring(meta.version)
        end
    end
    if (not version or version == "") and type(self.version) == "string" and self.version ~= "" then
        version = self.version
    end
    self.current_version = version or "0.0.0"
    version = self.current_version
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

    local pending_notice = self.settings:get("pending_restart_notice", nil)
    if pending_notice then
        self.settings:set("pending_restart_notice", nil)
        UIManager:scheduleIn(0.6, function()
            self:showInfo(string.format(_("重启完成，当前版本 %s"), self.current_version), 2.5)
        end)
    end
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
    if not self.ui or not self.ui.document then return end
    local file_path = self.ui.document.file
    if self.sync_manager then
        self.sync_manager:noteReaderReady(file_path)
    end
    if not self.auto_sync then return end
    if self.active_document_path ~= file_path then
        self.sync_generation = self.sync_generation + 1
        self.active_document_path = file_path
        self.last_position_snapshot = nil
        self:maybePromptBinding()
    end
    self.auto_sync:setEnabled(self.settings:get("auto_sync", false) == true)

    local intent = pending_open_sync or self.settings:getPendingOpenSync()
    if intent then
        local valid, why = OpenChoice.intentValid(intent, file_path, os.time())
        pullDiag(self.settings, "open intent valid=%s why=%s file=%s",
            tostring(valid), tostring(why), tostring(file_path))
        if not valid and why ~= "path_mismatch" then
            self.settings:clearPendingOpenSync()
            pending_open_sync = nil
        end
        if valid then
        -- Explicit "打开并拉取云端进度": the cloud pull supersedes any
        -- local close checkpoint. Consume it so neither this handler
        -- nor syncCurrentBook pops the checkpoint choice dialog.
        pending_open_sync = nil
        self.settings:clearPendingOpenSync()
        self.settings:clearPendingCheckpoint(file_path)
        local resume_auto = self.settings:get("auto_sync", false) == true
        UIManager:nextTick(function()
            -- Start after reader UI settles; a dialog shown during
            -- onReaderReady can be discarded by the UI switch.
            self:startPullProgress()
            self:syncCurrentBook({
                resume_auto_sync = resume_auto,
                checkpoint_resolved = true,
                suppress_checkpoint = true,
                explicit_cloud_pull = true,
            })
        end)
        return
        end
    end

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
                if Checkpoint.decide(pending, current) == "prompt" then
                    -- Prompt at most once per book open, even if
                    -- onReaderReady fires again after "稍后决定".
                    local prompt_key = file_path .. "@"
                        .. tostring(pending.saved_at or pending.percent or "")
                    if self._checkpoint_prompt_key ~= prompt_key then
                        self._checkpoint_prompt_key = prompt_key
                        if self.settings:get("api_key", "") ~= ""
                            and NetworkMgr:isOnline() then
                            -- Genuine conflict on normal open: present
                            -- 本地进度 vs 云端进度 with clear choices
                            -- instead of checkpoint wording alone.
                            local resume_auto = self.settings:get("auto_sync", false) == true
                            UIManager:nextTick(function()
                                self:syncCurrentBook({
                                    checkpoint_deferred = true,
                                    quiet_if_same = true,
                                    resume_auto_sync = resume_auto,
                                })
                            end)
                        else
                            self:showCheckpointChoiceDialog(pending, current)
                        end
                    end
                    return
                end
                -- Trivial drift: silently keep current position.
                self.settings:clearPendingCheckpoint(file_path)
            end
        end
    end
    -- User-requested open behavior (default ON): every time a bound
    -- book opens, compare local vs cloud; on a real difference let
    -- the user choose. Runs once per document open; explicit pull
    -- above already returned, checkpoint prompt above returns too.
    if self.settings:get("open_choice_prompt", true) ~= false
        and self.settings:get("api_key", "") ~= ""
        and self.settings:getBookBinding(file_path)
        and NetworkMgr:isOnline() then
        local key = file_path .. "@" .. tostring(self.sync_generation)
        if self._open_choice_key ~= key then
            self._open_choice_key = key
            pullDiag(self.settings, "open-choice check file=%s", file_path)
            self:startAutoSyncForCurrentBook(true)
            local resume_auto = self.settings:get("auto_sync", false) == true
            UIManager:scheduleIn(0.5, function()
                if self.ui and self.ui.document
                    and self.ui.document.file == file_path then
                    self:syncCurrentBook({
                        open_choice = true,
                        quiet_if_same = true,
                        resume_auto_sync = resume_auto,
                    })
                end
            end)
            return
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

local function compact_position(position)
    if type(position) ~= "table" then return nil end
    return {
        fraction = tonumber(position.fraction),
        percent = tonumber(position.percent),
        current_page = tonumber(position.current_page),
        total_pages = tonumber(position.total_pages),
        file_path = position.file_path,
        chapter_title = position.chapter_title,
        chapter_start_page = tonumber(position.chapter_start_page),
        chapter_end_page = tonumber(position.chapter_end_page),
        chapter_fraction = tonumber(position.chapter_fraction),
        snippet = position.snippet,
        elapsed_seconds = tonumber(position.elapsed_seconds),
    }
end

function WeReadSync:enqueuePendingUpload(book_id, title, position)
    book_id = tostring(book_id or "")
    if book_id == "" or type(position) ~= "table" then return end
    local snap = compact_position(position)
    if not snap then return end
    self.settings:update("pending_uploads", function(q)
        q[book_id] = {
            book_id = book_id,
            title = tostring(title or book_id),
            position = snap,
            saved_at = os.time(),
        }
    end)
end

function WeReadSync:removePendingUpload(book_id)
    book_id = tostring(book_id or "")
    if book_id == "" then return end
    self.settings:update("pending_uploads", function(q)
        q[book_id] = nil
    end)
end

function WeReadSync:recordLastSync(action, percent)
    self.settings:set("last_sync", {
        action = action,
        percent = tonumber(percent),
        at = os.time(),
    })
end

function WeReadSync:lastSyncText()
    local last = self.settings:get("last_sync", nil)
    if type(last) ~= "table" or not tonumber(last.at) then
        return _("上次同步：暂无记录")
    end
    local action_text = last.action == "uploaded" and _("已上传")
        or last.action == "downloaded" and _("已拉取") or tostring(last.action or "")
    return string.format(_("上次同步：%s %s %.2f%%"),
        os.date("%m-%d %H:%M", tonumber(last.at)), action_text,
        tonumber(last.percent) or 0)
end

function WeReadSync:recordLastSyncedPosition(book_id, position)
    book_id = tostring(book_id or "")
    if book_id == "" or type(position) ~= "table" then return end
    local percent = tonumber(position.percent)
    if not percent then return end
    self.settings:update("last_synced_positions", function(m)
        m[book_id] = {
            percent = percent,
            page = tonumber(position.page),
            saved_at = os.time(),
        }
    end)
end

function WeReadSync:hasProgressChangedSinceLastRecord(book_id, position)
    book_id = tostring(book_id or "")
    if book_id == "" or type(position) ~= "table" then return false end
    local cur_pct = tonumber(position.percent)
    local cur_page = tonumber(position.page)
    if not cur_pct then return false end

    local q = self.settings:get("pending_uploads", {})
    if type(q) == "table" and type(q[book_id]) == "table" and type(q[book_id].position) == "table" then
        local q_pct = tonumber(q[book_id].position.percent)
        local q_page = tonumber(q[book_id].position.page)
        if q_pct and math.abs(cur_pct - q_pct) <= 0.05 and (not cur_page or not q_page or cur_page == q_page) then
            return false
        end
    end

    local synced = self.settings:get("last_synced_positions", {})
    if type(synced) == "table" and type(synced[book_id]) == "table" then
        local s_pct = tonumber(synced[book_id].percent)
        local s_page = tonumber(synced[book_id].page)
        if s_pct and math.abs(cur_pct - s_pct) <= 0.05 and (not cur_page or not s_page or cur_page == s_page) then
            return false
        end
    end

    return true
end

function WeReadSync:flushPendingUploads(silent)
    local q = self.settings:get("pending_uploads", {})
    if type(q) ~= "table" then return end
    local items = {}
    for _, item in pairs(q) do
        if type(item) == "table" and tostring(item.book_id or "") ~= "" and type(item.position) == "table" then
            items[#items + 1] = item
        end
    end
    if #items == 0 then
        if not silent then self:showInfo(_("没有待补传的离线进度。")) end
        return
    end
    if not NetworkMgr:isOnline() then
        if not silent then
            NetworkMgr:promptWifiOn()
            self:showInfo(_("当前未连接网络，请联网后再补传。"))
        end
        return
    end
    if not Cookie.hasLogin(self.settings:getWebCookies()) then
        if not silent then self:showInfo(_("请先完成 Web Reader 扫码登录再补传进度。")) end
        return
    end
    if self.uploader and self.uploader.busy then
        if not silent then self:showInfo(_("当前有上传任务正在进行，请稍后再补传。")) end
        return
    end

    local busy = not silent and self:showBusyDialog(_("正在补传进度"), string.format(_("共 %d 本待上传……"), #items)) or nil
    local ok_count, fail_count = 0, 0
    local idx = 0
    local function next_item()
        idx = idx + 1
        local item = items[idx]
        if not item then
            if busy then busy.close() end
            if not silent then
                self:showInfo(string.format(_("离线进度补传完成：成功 %d 本，失败 %d 本。"), ok_count, fail_count))
            end
            return
        end
        local started = pcall(self.uploader.upload, self.uploader, item.book_id, item.position, function(result, err)
            if result then
                ok_count = ok_count + 1
                self:removePendingUpload(item.book_id)
                self:recordLastSyncedPosition(item.book_id, item.position)
                self:recordLastSync("uploaded",
                    tonumber(result.progress) or tonumber(item.position.percent))
                if item.position.file_path then
                    self.settings:clearPendingCheckpoint(item.position.file_path)
                end
            elseif err == "upload_busy" then
                if busy then busy.close() end
                if not silent then self:showInfo(_("当前有上传任务正在进行，请稍后再补传。")) end
                return
            else
                fail_count = fail_count + 1
            end
            next_item()
        end)
        if not started then
            fail_count = fail_count + 1
            next_item()
        end
    end
    next_item()
end

function WeReadSync:checkPendingUploads(manual)
    local q = self.settings:get("pending_uploads", {})
    local count = 0
    if type(q) == "table" then
        for _, item in pairs(q) do
            if type(item) == "table" and tostring(item.book_id or "") ~= "" then
                count = count + 1
            end
        end
    end
    if count == 0 then
        if manual then self:showInfo(_("没有待补传的离线进度。")) end
        return
    end
    if manual then
        self:flushPendingUploads()
        return
    end
    -- Background: silently flush when possible, never pop a dialog.
    if NetworkMgr:isOnline() and Cookie.hasLogin(self.settings:getWebCookies()) then
        self:flushPendingUploads(true)
    end
end

-- On book close the latest local progress syncs to cloud silently:
-- no dialog. The checkpoint written in onCloseDocument is only a
-- fallback; it is cleared on successful upload and kept (with the
-- pending-upload queue) when the upload fails.
function WeReadSync:silentUploadOnClose(title, book_id, position, uploader, settings)
    if not uploader or not position or tostring(book_id or "") == "" then
        self:enqueuePendingUpload(book_id, title, position)
        return
    end
    local percent = tonumber(position.percent) or ((tonumber(position.fraction) or 0) * 100)
    local elapsed = self.sync_manager
        and self.sync_manager:elapsedReadingSeconds(position.file_path) or 0
    position.elapsed_seconds = elapsed
    local started, start_err = pcall(uploader.upload, uploader, book_id, position,
        function(result, err)
            if not result then
                logger.warn("WeReadSync: close upload failed, queued",
                    tostring(book_id), tostring(err))
                self:enqueuePendingUpload(book_id, title, position)
                return
            end
            self:removePendingUpload(book_id)
            self:recordLastSyncedPosition(book_id, position)
            self:recordLastSync("uploaded", tonumber(result.progress) or percent)
            if position.file_path then
                self.settings:clearPendingCheckpoint(position.file_path)
            end
        end, { elapsed_seconds = elapsed })
    if not started then
        logger.warn("WeReadSync: close upload failed to start", tostring(start_err))
        self:enqueuePendingUpload(book_id, title, position)
    end
end

function WeReadSync:onCloseDocument()
    local path = (self.ui and self.ui.document and self.ui.document.file) or self.active_document_path
    local position = Position.fromUI(self.ui)
    if not position and self.last_position_snapshot
        and self.last_position_snapshot.file_path == path then
        position = self.last_position_snapshot
    end
    local binding = path and self.settings:getBookBinding(path) or nil
    -- Always refresh the fallback checkpoint to the latest close
    -- position; a stale checkpoint from a brief earlier open must
    -- never survive and fight a later pull.
    if path and position then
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
    if path and position and type(binding) == "table" and tostring(binding.book_id or "") ~= "" then
        local book_id = tostring(binding.book_id)
        local title = tostring(binding.title or path:gsub(".*/", ""):gsub("%.[^%.]*$", ""))
        local action = Checkpoint.closeAction({
            bound = true,
            online = NetworkMgr:isOnline(),
            logged_in = Cookie.hasLogin(self.settings:getWebCookies()),
        })
        if action == "silent_upload" then
            local uploader = self.uploader
            local settings = self.settings
            UIManager:nextTick(function()
                self:silentUploadOnClose(title, book_id, position, uploader, settings)
            end)
        else
            -- 离线或未登录时不弹窗，静默写入待补传队列，checkpoint 作兜底
            self:enqueuePendingUpload(book_id, title, position)
        end
    end
    self:closeBottomHint()
    self.sync_generation = (self.sync_generation or 0) + 1
    self.active_document_path = nil
    self.last_position_snapshot = nil
    if self.auto_sync then self.auto_sync:onCloseDocument() end
end
function WeReadSync:onSuspend()
    -- B2: 休眠前静默检查，仅当当前已绑定书籍进度相对上次记录/同步有变化时才写入待补传队列
    pcall(function()
        local path = (self.ui and self.ui.document and self.ui.document.file) or self.active_document_path
        if not path or path == "" then return end
        local binding = self.settings and self.settings:getBookBinding(path) or nil
        if type(binding) ~= "table" or tostring(binding.book_id or "") == "" then return end
        local position = Position.fromUI(self.ui)
        if not position and self.last_position_snapshot
            and self.last_position_snapshot.file_path == path then
            position = self.last_position_snapshot
        end
        if not position then return end
        local book_id = tostring(binding.book_id)
        if not self:hasProgressChangedSinceLastRecord(book_id, position) then return end
        local title = tostring(binding.title or path:gsub(".*/", ""):gsub("%.[^%.]*$", ""))
        self:enqueuePendingUpload(book_id, title, position)
    end)
    if self.auto_sync then self.auto_sync:onSuspend() end
end

function WeReadSync:onResume()
    if self.auto_sync then self.auto_sync:onResume() end
end

function WeReadSync:onNetworkConnected()
    if self.auto_sync then self.auto_sync:onNetworkConnected() end
    local auto_handling = self.auto_sync and self.auto_sync.enabled and self.active_document_path ~= nil
    if not auto_handling then
        UIManager:nextTick(function()
            pcall(self.checkPendingUploads, self, false)
        end)
    end
end

function WeReadSync:onNetworkDisconnecting()
    if self.auto_sync then self.auto_sync:onNetworkDisconnecting() end
end

function WeReadSync:onCloseWidget()
    self:closeBottomHint()
    self.sync_generation = (self.sync_generation or 0) + 1
    self.active_document_path = nil
    self._pending_upload_dialog_open = false
    if self.auto_sync then self.auto_sync:onCloseWidget() end
end

function WeReadSync:showInfo(message, timeout)
    local msg = InfoMessage:new{ text = message, timeout = timeout or 2.5 }
    local original_on_close = msg.onCloseWidget
    msg.onCloseWidget = function(widget)
        if original_on_close then original_on_close(widget) end
        UIManager:nextTick(function()
            pcall(UIManager.setDirty, UIManager, "all", "full")
        end)
    end
    UIManager:show(msg)
    return msg
end

function WeReadSync:closeBottomHint()
    if self._bottom_hint_timer then
        pcall(UIManager.unschedule, UIManager, self._bottom_hint_timer)
        self._bottom_hint_timer = nil
    end
    local widget = self._bottom_hint_widget
    local dimen = self._bottom_hint_dimen
    self._bottom_hint_widget = nil
    self._bottom_hint_dimen = nil
    if widget then
        pcall(UIManager.close, UIManager, widget)
        if dimen then
            UIManager:nextTick(function()
                pcall(UIManager.setDirty, UIManager, nil, "partial", dimen)
            end)
        end
    end
end

-- 阅读页底部居中轻量小字提示：无大框、无图标、不遮挡正文，消失时仅局部刷新。
function WeReadSync:showBottomHint(text, timeout)
    self:closeBottomHint()
    local ok, widget, dimen = pcall(function()
        local Blitbuffer = require("ffi/blitbuffer")
        local BottomContainer = require("ui/widget/container/bottomcontainer")
        local FrameContainer = require("ui/widget/container/framecontainer")
        local TextWidget = require("ui/widget/textwidget")
        local VerticalGroup = require("ui/widget/verticalgroup")
        local VerticalSpan = require("ui/widget/verticalspan")
        local Geom = require("ui/geometry")

        local screen_w = Screen:getWidth()
        local screen_h = Screen:getHeight()
        local bottom_offset = Screen:scaleBySize(34)
        local pad_h = Screen:scaleBySize(10)
        local pad_v = Screen:scaleBySize(3)
        local tw = TextWidget:new{
            text = tostring(text or ""),
            face = Font:getFace("smallinfofont"),
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
            max_width = math.floor(screen_w * 0.72),
        }
        local box = FrameContainer:new{
            background = Blitbuffer.COLOR_WHITE,
            bordersize = 0,
            padding_left = pad_h,
            padding_right = pad_h,
            padding_top = pad_v,
            padding_bottom = pad_v,
            tw,
        }
        local box_size = box:getSize()
        local w = BottomContainer:new{
            dimen = Geom:new{ x = 0, y = 0, w = screen_w, h = screen_h },
            VerticalGroup:new{
                align = "center",
                box,
                VerticalSpan:new{ width = bottom_offset },
            },
        }
        local region = Geom:new{
            x = math.max(0, math.floor((screen_w - box_size.w) / 2) - 4),
            y = math.max(0, screen_h - bottom_offset - box_size.h - 4),
            w = math.min(screen_w, box_size.w + 8),
            h = math.min(screen_h, box_size.h + 8),
        }
        return w, region
    end)
    if not ok or not widget then return nil end
    self._bottom_hint_widget = widget
    self._bottom_hint_dimen = dimen
    pcall(UIManager.show, UIManager, widget)
    if dimen then
        pcall(UIManager.setDirty, UIManager, widget, "ui", dimen)
    end
    if timeout and timeout > 0 then
        local timer
        timer = function()
            if self._bottom_hint_timer == timer then
                self._bottom_hint_timer = nil
            end
            if self._bottom_hint_widget == widget then
                self:closeBottomHint()
            end
        end
        self._bottom_hint_timer = timer
        UIManager:scheduleIn(timeout, timer)
    end
    return widget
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

-- Pull progress indicator: visible from tap until anchor landing.
-- The pull itself can take a while on Kindle (open + paginate + fetch
-- + anchor search); without feedback users think nothing happened.
function WeReadSync:startPullProgress()
    pullDiag(self.settings, "pull progress start busy=%s",
        tostring(self._pull_busy ~= nil))
    if self._pull_busy then return end
    self._pull_busy = self:showBusyDialog(
        _("正在拉取云端进度"), _("正在定位云端阅读位置，请稍候……"))
    local token = {}
    self._pull_busy_token = token
    UIManager:scheduleIn(60, function()
        if self._pull_busy_token == token and self._pull_busy then
            self:stopPullProgress(nil, _("拉取超时"))
        end
    end)
end

function WeReadSync:stopPullProgress(success_percent, err)
    pullDiag(self.settings, "pull progress stop success=%s err=%s",
        tostring(success_percent), tostring(err))
    local busy = self._pull_busy
    self._pull_busy = nil
    self._pull_busy_token = nil
    if busy then busy.close() end
    if success_percent ~= nil then
        self:showInfo(string.format(
            _("✓ 已拉取到云端进度 %.2f%%"), tonumber(success_percent) or 0), 2.5)
    elseif err ~= nil then
        self:showInfo(string.format(
            _("拉取云端进度失败：%s"), tostring(err)), 4)
    end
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
                    pcall(SimpleUI.resetShelf)
                    pcall(SimpleUI.refreshScreens)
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
    self.active_shelf_view = view
    UIManager:show(view)
end

-- 绑定状态变化后刷新正在显示的本地书架标签（已关联/未关联）。
function WeReadSync:refreshActiveLocalShelf()
    local view = self.active_shelf_view
    if view and not view.closed
        and type(view.refreshLocalShelfIfVisible) == "function" then
        pcall(view.refreshLocalShelfIfVisible, view)
    end
end

function WeReadSync:findBoundFileForBookId(book_id)
    book_id = tostring(book_id or "")
    if book_id == "" then return nil end
    local bindings = self.settings:get("book_bindings", {})
    if type(bindings) ~= "table" then return nil end
    for file_path, binding in pairs(bindings) do
        if type(binding) == "table" and tostring(binding.book_id or "") == book_id then
            return file_path, binding
        end
    end
    return nil
end

function WeReadSync:openLinkedBookAndSync(file_path)
    if type(file_path) ~= "string" or file_path == "" then
        self:showInfo(_("无法确定要打开的本地书籍路径。"))
        return
    end
    local f = io.open(file_path, "rb")
    if not f then
        self:showInfo(_("找不到本地书籍文件，可能已被移动或删除：") .. file_path)
        return
    end
    f:close()

    if self.active_shelf_view and not self.active_shelf_view.closed then
        pcall(self.active_shelf_view.closeView, self.active_shelf_view)
        self.active_shelf_view = nil
    end

    local ReaderUI = require("apps/reader/readerui")
    local active_rui = ReaderUI.instance
    if active_rui and active_rui.document and active_rui.document.file == file_path then
        local active_plugin = active_rui.weread_sync or self
        -- Explicit cloud pull supersedes the local checkpoint.
        if active_plugin.settings then
            active_plugin.settings:clearPendingCheckpoint(file_path)
        end
        active_plugin:startPullProgress()
        UIManager:nextTick(function()
            active_plugin:syncCurrentBook({
                checkpoint_resolved = true,
                suppress_checkpoint = true,
                explicit_cloud_pull = true,
            })
        end)
        return
    end

    pending_open_sync = {
        file_path = file_path,
        -- Slow e-ink devices can take a while to open a book; keep the
        -- explicit-pull intent alive long enough to reach onReaderReady.
        expires_at = os.time() + 300,
    }
    -- Persist: ReaderUI reloads this module via dofile(), so the
    -- in-memory copy above is gone by onReaderReady on Kindle.
    self.settings:setPendingOpenSync(pending_open_sync)
    pullDiag(self.settings, "open-and-pull requested file=%s", file_path)
    -- Immediate tap feedback; the progress dialog takes over once the
    -- reader is ready (widgets do not survive the UI switch).
    self:showInfo(_("正在拉取云端进度，正在打开书籍……"), 2)
    local ok, err = pcall(ReaderUI.showReader, ReaderUI, file_path)
    if not ok then
        pending_open_sync = nil
        self.settings:clearPendingOpenSync()
        logger.err("WeReadSync: failed to open reader", tostring(err))
        self:showInfo(_("无法打开书籍：") .. tostring(err))
    end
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
        local rating = tonumber(record.newRating)
        if rating then
            details[#details + 1] = _("评分：") .. string.format("%.1f", rating / 10)
        end
        local detail_text = table.concat(details, "\n")
        if detail_text ~= "" then detail_text = detail_text .. "\n\n" end
        detail_text = detail_text .. intro

        local position = Position.fromUI(self.ui)
        local current_binding = position and position.file_path
            and self.settings:getBookBinding(position.file_path)
        local bound_file_path = self:findBoundFileForBookId(book_id)
        local dialog
        local buttons = {}
        if bound_file_path then
            buttons[#buttons + 1] = {{
                text = _("打开书籍"),
                callback = function()
                    UIManager:close(dialog)
                    self:openLinkedBookAndSync(bound_file_path)
                end,
            }}
        end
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
        -- 正文仅用文字、不嵌封面缩略图，规避 Android 端 native 渲染崩溃。
        local width = math.max(Screen:scaleBySize(120),
            math.min(Screen:getWidth() - Screen:scaleBySize(80), Screen:scaleBySize(560)))
        if type(dialog.getAddedWidgetAvailableWidth) == "function" then
            local ok_w, avail_w = pcall(dialog.getAddedWidgetAvailableWidth, dialog)
            if ok_w and tonumber(avail_w) and tonumber(avail_w) > Screen:scaleBySize(120) then
                width = tonumber(avail_w)
            end
        end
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
            self:refreshActiveLocalShelf()
            if NetworkMgr:isOnline() and self.settings:get("api_key", "") ~= "" then
                self:showInfo(string.format(_("已关联《%s》，正在检查云端进度……"), title), 1.5)
                UIManager:nextTick(function()
                    self:syncCurrentBook()
                end)
            else
                self:showInfo(string.format(_("已关联当前本地书籍。\n书名：%s\n作者：%s"),
                    title, author ~= "" and author or _("未知")))
            end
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
            self:refreshActiveLocalShelf()
            local dialog
            dialog = ButtonDialog:new{
                title = string.format(_("已关联《%s》\n作者：%s\n\n是否立即打开并检查云端进度？"),
                    title, author ~= "" and author or _("未知")),
                buttons = {
                    {{
                        text = _("打开并检查云端进度"),
                        callback = function()
                            UIManager:close(dialog)
                            self:openLinkedBookAndSync(file_path)
                        end,
                    }},
                    {{
                        text = _("稍后再说"),
                        callback = function()
                            UIManager:close(dialog)
                        end,
                    }},
                },
            }
            UIManager:show(dialog)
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
                text = _("打开书籍"),
                callback = function()
                    UIManager:close(dialog)
                    self:openLinkedBookAndSync(local_book.file_path)
                end,
            }},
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
                    self:refreshActiveLocalShelf()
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
                local progress_text
                if context.cloud_progress_available then
                    local raw_pct = tonumber(context.percent) or 0
                    if raw_pct < 1 and type(context.chapters) == "table" and #context.chapters > 0 then
                        local ok_pm, PositionMapper = pcall(require, "weread_sync/position_mapper")
                        if ok_pm and PositionMapper and type(PositionMapper.remoteToLocal) == "function" then
                            local ok_m, mapped = pcall(PositionMapper.remoteToLocal, context.chapters, {
                                chapter_uid = context.chapter_uid,
                                chapter_idx = context.chapter_idx,
                                chapter_offset = context.chapter_offset,
                            })
                            if ok_m and type(mapped) == "table" and tonumber(mapped.percent) and mapped.percent >= 1 then
                                progress_text = string.format(_("约 %.0f%%（接口返回 %.0f%%，按章节推算）"), mapped.percent, raw_pct)
                            end
                        end
                    end
                    if not progress_text then
                        progress_text = string.format("%.0f%%", raw_pct)
                    end
                else
                    progress_text = _("暂无阅读进度")
                end
                local chapter_text = context.chapter_title
                    or tostring(context.chapter_uid or _("未知"))
                local bound_path
                local bindings = self.settings and self.settings:get("book_bindings", {}) or {}
                if type(bindings) == "table" then
                    for fp, b in pairs(bindings) do
                        if type(b) == "table" and tostring(b.book_id or "") == book_id then
                            bound_path = fp
                            break
                        end
                    end
                end
                local msg = string.format(
                    _("《%s》\n云端进度：%s\n当前章节：%s\n目录章节：%d 章"),
                    tostring(context.title or title or book.title or book_id),
                    progress_text,
                    chapter_text,
                    #(context.chapters or {})
                )
                local buttons = {}
                if bound_path and context.cloud_progress_available then
                    local dialog
                    buttons[#buttons + 1] = {{
                        text = _("打开并拉取云端进度"),
                        callback = function()
                            UIManager:close(dialog)
                            self:openLinkedBookAndSync(bound_path)
                        end,
                    }}
                    buttons[#buttons + 1] = {{
                        text = _("关闭"),
                        callback = function()
                            UIManager:close(dialog)
                        end,
                    }}
                    dialog = ButtonDialog:new{
                        title = msg,
                        buttons = buttons,
                    }
                    UIManager:show(dialog)
                else
                    self:showInfo(msg)
                end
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
                    self:refreshActiveLocalShelf()
                    pcall(SimpleUI.refreshScreens)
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
            _("本地进度不一致。\n上次关闭时本地进度：%.2f%%\n当前本地进度：%.2f%%\n请选择保留哪一个本地位置。"),
            checkpoint.percent,
            current_position and current_position.percent or 0
        ),
        buttons = {
            {{ text = string.format(_("恢复上次关闭时本地进度（%.2f%%）"), checkpoint.percent),
                callback = function() finish_choice("restore") end }},
            {{ text = string.format(_("保留当前本地进度（%.2f%%）"),
                current_position and current_position.percent or 0),
                callback = function() finish_choice("keep") end }},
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
                if self._pull_busy then
                    self:stopPullProgress(nil, tostring(err))
                else
                    self:showInfo(_("同步操作失败：") .. tostring(err))
                end
            elseif result.action == "uploaded" then
                if snapshot.file_path then
                    self.settings:clearPendingCheckpoint(snapshot.file_path)
                end
                self:recordLastSync("uploaded", result.percent)
                self:removePendingUpload(result.book_id or snapshot.book_id)
                self:recordLastSyncedPosition(result.book_id or snapshot.book_id, snapshot.local_position)
                self:showInfo(string.format(
                    _("已选择本地进度，微信读书已接受上报。\n本地进度：%.2f%%\n阅读时长 rt：%d 秒"),
                    result.percent, result.rt or 0
                ))
            elseif result.action == "downloaded" then
                if snapshot.file_path then
                    self.settings:clearPendingCheckpoint(snapshot.file_path)
                end
                self:recordLastSync("downloaded", result.percent)
                local jumped_pos = Position.fromUI(self.ui)
                if not jumped_pos and result.percent then
                    jumped_pos = { percent = tonumber(result.percent) }
                end
                if jumped_pos then
                    self:recordLastSyncedPosition(result.book_id or snapshot.book_id, jumped_pos)
                end
                self:removePendingUpload(result.book_id or snapshot.book_id)
                -- progress dialog dismisses + success toast in
                -- verifyPullLanding once the jump actually lands
                self:verifyPullLanding(snapshot, snapshot.file_path)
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
        elseif choice == "use_cloud" then
            self:startPullProgress()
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
            _("本地与云端进度不一致，请选择。\n本地进度：%.2f%%\n云端进度：%.2f%%\n差值（云端−本地）：%+.2f 个百分点"),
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

-- After a cloud pull jump, verify the document actually moved. Slow
-- e-ink pagination can swallow GotoLink/GotoPercent issued too early;
-- retry the jump a few times, then toast the reason instead of
-- silently leaving the reader on page 1.
function WeReadSync:verifyPullLanding(snapshot, request_path, attempt)
    attempt = attempt or 1
    local cloud_pct = tonumber(snapshot.cloud_position_percent
        or snapshot.cloud_percent)
    UIManager:scheduleIn(0.8, function()
        if not self.ui or not self.ui.document
            or self.ui.document.file ~= request_path then return end
        local pos = Position.fromUI(self.ui)
        local current_pct = pos and pos.percent
        pullDiag(self.settings,
            "landing check attempt=%d current=%s cloud=%s page=%s",
            attempt, tostring(current_pct), tostring(cloud_pct),
            tostring(pos and pos.current_page))
        if OpenChoice.landed(current_pct, cloud_pct) then
            self:stopPullProgress(cloud_pct)
            return
        end
        if attempt >= 4 then
            self:stopPullProgress(nil, string.format(
                _("未生效（当前 %.2f%%，云端 %.2f%%），请点「sync：云端→本地」重试"),
                tonumber(current_pct) or 0, tonumber(cloud_pct) or 0))
            return
        end
        -- Retry: anchor xpointer first, then fraction, then page.
        local jumped = false
        if snapshot.cloud_anchor and snapshot.cloud_anchor.xpointer then
            jumped = Position.gotoXPointer(self.ui,
                snapshot.cloud_anchor.xpointer) == true
        end
        if not jumped and snapshot.cloud_fraction then
            jumped = Position.gotoFraction(self.ui,
                snapshot.cloud_fraction) == true
        end
        if not jumped and snapshot.cloud_target_page then
            Position.gotoPage(self.ui, snapshot.cloud_target_page)
        end
        self:verifyPullLanding(snapshot, request_path, attempt + 1)
    end)
end

--- Explicit directional sync from menu / SimpleUI quick actions.
--- direction: "upload" (本地→云端) or "download" (云端→本地).
--- Direct action, no direction-choice dialog.
function WeReadSync:syncDirection(direction)
    if not self.ui or not self.ui.document then
        self:showInfo(_("请先打开一本书，再同步进度。"))
        return false
    end
    if direction == "download" then
        self:startPullProgress()
        self:syncCurrentBook({ explicit_cloud_pull = true })
        return true
    elseif direction == "upload" then
        self:syncCurrentBook({ force_upload = true, suppress_checkpoint = true })
        return true
    end
    return false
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
    if pending_checkpoint then
        local decision = Checkpoint.decide(pending_checkpoint, nil, options)
        if options.checkpoint_deferred then
            -- Already decided to present local vs cloud; keep the
            -- checkpoint until the user actually chooses.
        elseif options.checkpoint_resolved or decision == "suppress_pull" then
            -- Explicit cloud pull (or a checkpoint choice already made):
            -- consume the checkpoint and proceed straight to sync/pull.
            self.settings:clearPendingCheckpoint(request_path)
        else
            local current, position_err = Position.fromUI(self.ui)
            if not current then
                if not automatic then
                    self:showInfo(_("无法读取当前阅读位置：") .. tostring(position_err))
                end
                return
            end
            if Checkpoint.decide(pending_checkpoint, current, options) == "prompt" then
                if not automatic
                    and self.settings:get("api_key", "") ~= ""
                    and NetworkMgr:isOnline() then
                    -- Fall through to the local-vs-cloud choice dialog
                    -- below; checkpoint cleared only on actual choice.
                elseif not automatic then
                    self:showCheckpointChoiceDialog(pending_checkpoint, current, function()
                        self:syncCurrentBook({
                            checkpoint_resolved = true,
                            resume_auto_sync = self.settings:get("auto_sync", false) == true,
                        })
                    end)
                    return
                else
                    return
                end
            elseif Checkpoint.decide(pending_checkpoint, current, options) ~= "prompt" then
                -- Trivial drift: silently clear and continue syncing.
                self.settings:clearPendingCheckpoint(request_path)
            end
        end
    end
    if self.settings:get("api_key", "") == "" then
        if not automatic then self:showInfo(_("请先「扫码连接微信读书」获取 Skill API Key。")) end
        resumeAutoSyncAfterCheckpoint()
        return
    end
    if not NetworkMgr:isOnline() then
        if not automatic then
            NetworkMgr:promptWifiOn()
            self:showInfo(_("当前未连接网络，请先连接 Wi-Fi 后再同步。"))
        end
        resumeAutoSyncAfterCheckpoint()
        return
    end
    -- A checkpoint choice resumes the explicit manual sync. Reattach automatic
    -- page tracking without scheduling a duplicate initial cloud inspection.
    resumeAutoSyncAfterCheckpoint()
    local busy
    if not automatic and not options.explicit_cloud_pull
        and not options.open_choice then
        if options.force_upload then
            busy = self:showBusyDialog(_("正在上传本地进度"), _("正在同步到微信读书……"))
        else
            busy = self:showBusyDialog(_("正在同步当前书籍"), _("正在检查绑定与云端进度……"))
        end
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
            local err_text = tostring(err or "")
            if (options.explicit_cloud_pull or options.open_choice)
                and err_text:find("busy", 1, true)
                and (options.retry_count or 0) < 3 then
                pullDiag(self.settings, "inspect busy, retry %d",
                    (options.retry_count or 0) + 1)
                local retry_options = {}
                for k, v in pairs(options) do retry_options[k] = v end
                retry_options.retry_count = (options.retry_count or 0) + 1
                UIManager:scheduleIn(2, function()
                    if self.ui and self.ui.document
                        and self.ui.document.file == request_path then
                        self:syncCurrentBook(retry_options)
                    end
                end)
                return
            end
            if options.force_upload then
            -- Explicit "sync：本地→云端": local wins unconditionally.
            if not Cookie.hasLogin(self.settings:getWebCookies()) then
                self:showInfo(_("上传本地进度需要先完成 Web Reader 扫码登录。"))
                resumeAutoSyncAfterCheckpoint()
                return
            end
            local up_busy = self:showBusyDialog(_("正在上传本地进度"), _("正在同步到微信读书……"))
            local ok_res = pcall(self.sync_manager.resolve,
                self.sync_manager, self.ui, snapshot, "use_local",
                function(res, res_err)
                    if up_busy then up_busy.close() end
                    if res and res.action == "uploaded" then
                        self.settings:clearPendingCheckpoint(request_path)
                        self:removePendingUpload(res.book_id or snapshot.book_id)
                        self:recordLastSync("uploaded", res.percent)
                        self:recordLastSyncedPosition(
                            res.book_id or snapshot.book_id,
                            snapshot.local_position)
                        self:showInfo(string.format(
                            _("本地进度已同步到云端 %.2f%%"),
                            tonumber(res.percent)
                                or snapshot.local_position.percent))
                    else
                        self:showInfo(string.format(
                            _("上传失败：%s"), tostring(res_err or "unknown")))
                    end
                    resumeAutoSyncAfterCheckpoint()
                end)
            if not ok_res then
                if up_busy then up_busy.close() end
                self:showInfo(_("上传失败，请重试。"))
                resumeAutoSyncAfterCheckpoint()
            end
            return
        end
        if options.open_choice then
                pullDiag(self.settings, "open-choice inspect failed: %s",
                    err_text)
                resumeAutoSyncAfterCheckpoint()
                return
            end
            if options.explicit_cloud_pull then
                self:stopPullProgress(nil, tostring(err or "unknown"))
            elseif not automatic then
                local err_str = tostring(err or "")
                if err_str:find("network_error", 1, true)
                    or err_str:find("wantread", 1, true)
                    or err_str:find("name resolution", 1, true) then
                    self:showInfo(_("网络连接失败或超时（请确认 Kindle Wi-Fi 已连接并可正常上网）：\n") .. err_str)
                else
                    self:showInfo(_("同步检查失败：") .. err_str)
                end
            end
            resumeAutoSyncAfterCheckpoint()
            return
        end
        if snapshot.status == "unbound" then
            if options.explicit_cloud_pull then
                self:stopPullProgress(nil, _("当前书籍尚未关联"))
            elseif not automatic then self:showInfo(_("当前本地书籍尚未关联微信读书书籍，请到书架里选择并关联。")) end
            resumeAutoSyncAfterCheckpoint()
            return
        end
        if snapshot.status == "file_changed" then
            if options.explicit_cloud_pull then
                self:stopPullProgress(nil, _("书籍文件已变化，请重新绑定"))
            elseif not automatic then
                self:showInfo(_("检测到当前路径下的书籍文件内容与绑定时不同。为防止把进度同步到错误书籍，请重新绑定当前文件。"))
            end
            resumeAutoSyncAfterCheckpoint()
            return
        end
        if snapshot.status == "same" then
            if options.force_upload then
                self:showInfo(string.format(
                    _("本地进度已同步到云端 %.2f%%"),
                    snapshot.local_position.percent))
            elseif options.explicit_cloud_pull then
                self:stopPullProgress(
                    snapshot.cloud_position_percent or snapshot.cloud_percent)
            elseif not automatic and not options.quiet_if_same then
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
        if options.explicit_cloud_pull and snapshot.cloud_progress_available then
            -- User already chose "打开并拉取云端进度": cloud wins
            -- unconditionally, no choice dialog, land on the anchor.
            pullDiag(self.settings,
                "explicit pull resolve cloud=%s local=%s source=%s anchor_page=%s",
                tostring(snapshot.cloud_position_percent),
                tostring(snapshot.local_position
                    and snapshot.local_position.percent),
                tostring(snapshot.cloud_position_source),
                tostring(snapshot.cloud_anchor
                    and snapshot.cloud_anchor.page))
            local ok_res = pcall(self.sync_manager.resolve,
                self.sync_manager, self.ui, snapshot, "use_cloud",
                function(res, res_err)
                    if res and res.action == "downloaded" then
                        self:verifyPullLanding(snapshot, request_path)
                        self.settings:clearPendingCheckpoint(request_path)
                        self:removePendingUpload(res.book_id or snapshot.book_id)
                        self:recordLastSync("downloaded", res.percent)
                        local jumped = Position.fromUI(self.ui)
                        if jumped then
                            self:recordLastSyncedPosition(
                                res.book_id or snapshot.book_id, jumped)
                        end
                        -- success toast comes from verifyPullLanding
                    else
                        pullDiag(self.settings, "explicit pull failed: %s",
                            tostring(res_err))
                        self:stopPullProgress(nil, string.format(
                            _("%s，请重试 sync：云端→本地"),
                            tostring(res_err or "unknown")))
                    end
                    resumeAutoSyncAfterCheckpoint()
                end)
            if not ok_res then
                self:stopPullProgress(nil, _("请重试 sync：云端→本地"))
                resumeAutoSyncAfterCheckpoint()
            end
            return
        end
        if options.open_choice then
            local cloud_pct = tonumber(snapshot.cloud_position_percent
                or snapshot.cloud_percent)
            local local_pct = tonumber(snapshot.local_position
                and snapshot.local_position.percent)
            local decision = snapshot.cloud_progress_available
                and OpenChoice.decide(local_pct, cloud_pct) or "quiet"
            pullDiag(self.settings,
                "open-choice local=%s cloud=%s decision=%s",
                tostring(local_pct), tostring(cloud_pct), decision)
            if decision == "prompt" then
                self:showSyncChoiceDialog(snapshot,
                    resumeAutoSyncAfterCheckpoint)
            else
                resumeAutoSyncAfterCheckpoint()
            end
            return
        end
        if automatic then
            -- 自动模式绝不弹框：
            -- 1. 本地领先或云端无进度时，静默上传（仅底部小字提示进度）
            -- 2. 云端领先时，不覆盖云端，仅底部轻提示（需跳转时用手动同步）
            local is_cloud_missing = snapshot.status == "cloud_missing"
            local local_ahead = is_cloud_missing or (tonumber(snapshot.delta) or 0) < 0
            local cloud_pct = tonumber(snapshot.cloud_position_percent or snapshot.cloud_percent)
            local local_pct = tonumber(snapshot.local_position and snapshot.local_position.percent) or 0
            if not local_ahead then
                if options.reason == "reader_ready" or (cloud_pct and cloud_pct >= 1 and local_pct < 1) then
                    self:showSyncChoiceDialog(snapshot, resumeAutoSyncAfterCheckpoint)
                    return
                end
                if cloud_pct then
                    self:showBottomHint(string.format(_("↓ 云端已至 %.1f%%"), cloud_pct), 2.5)
                end
                resumeAutoSyncAfterCheckpoint()
                return
            end
            local title = tostring(
                (snapshot.binding and snapshot.binding.title)
                or (snapshot.file_path and snapshot.file_path:gsub(".*/", ""):gsub("%.[^%.]*$", ""))
                or snapshot.book_id
            )
            if not Cookie.hasLogin(self.settings:getWebCookies()) then
                self:enqueuePendingUpload(snapshot.book_id, title, snapshot.local_position)
                resumeAutoSyncAfterCheckpoint()
                return
            end
            if self.uploader and self.uploader.busy then
                resumeAutoSyncAfterCheckpoint()
                return
            end
            self:showBottomHint(string.format(_("↑ 同步 %.1f%%"), local_pct), 0)
            local ok_res = pcall(self.sync_manager.resolve, self.sync_manager, self.ui, snapshot, "use_local", function(res)
                if request_generation ~= (self.sync_generation or 0)
                    or not self.ui or not self.ui.document
                    or self.ui.document.file ~= request_path then
                    self:closeBottomHint()
                    return
                end
                if res and res.action == "uploaded" then
                    self:removePendingUpload(res.book_id or snapshot.book_id)
                    self:recordLastSyncedPosition(res.book_id or snapshot.book_id, snapshot.local_position)
                    self:showBottomHint(string.format(_("✓ 已同步 %.1f%%"), tonumber(res.percent) or local_pct), 2.0)
                else
                    self:enqueuePendingUpload(snapshot.book_id, title, snapshot.local_position)
                    self:showBottomHint(_("! 同步失败，已存离线"), 2.5)
                end
                resumeAutoSyncAfterCheckpoint()
            end)
            if not ok_res then
                self:enqueuePendingUpload(snapshot.book_id, title, snapshot.local_position)
                self:showBottomHint(_("! 同步失败，已存离线"), 2.5)
                resumeAutoSyncAfterCheckpoint()
            end
            return
        end
        -- 手动同步仍弹出选择框由用户确认。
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
        busy = self:showBusyDialog(_("检查更新"), _("正在连接更新服务器获取最新版本……"))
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

local function read_file_size(path)
    if not path or path == "" then return 0 end
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok_lfs and lfs then
        local size = lfs.attributes(path, "size")
        if type(size) == "number" and size >= 0 then
            return size
        end
    end
    local f = io.open(path, "rb")
    if not f then return 0 end
    local size = f:seek("end") or 0
    f:close()
    return size
end

local function format_bytes(bytes)
    bytes = math.max(0, tonumber(bytes) or 0)
    if bytes >= 1024 * 1024 then
        return string.format("%.2f MB", bytes / (1024 * 1024))
    elseif bytes >= 1024 then
        return string.format("%.1f KB", bytes / 1024)
    end
    return string.format("%d B", math.floor(bytes))
end

-- 下载更新包进度弹窗：每 0.4 秒轮询临时 zip 大小，实时显示百分比进度条。
function WeReadSync:showDownloadProgressDialog(title, asset_name, dest_path, total_size)
    total_size = tonumber(total_size) or 0
    local ok_widgets, CenterContainer, FrameContainer, VerticalGroup, VerticalSpan, TextWidget, ProgressWidget, Blitbuffer, Size =
        pcall(function()
            return require("ui/widget/container/centercontainer"),
                require("ui/widget/container/framecontainer"),
                require("ui/widget/verticalgroup"),
                require("ui/widget/verticalspan"),
                require("ui/widget/textwidget"),
                require("ui/widget/progresswidget"),
                require("ffi/blitbuffer"),
                require("ui/size")
        end)
    if not ok_widgets then
        return self:showBusyDialog(title, _("正在下载 ") .. tostring(asset_name or ""))
    end

    local closed = false
    local content_w = math.min(math.floor(Screen:getWidth() * 0.78), Screen:scaleBySize(460))
    local bar_w = content_w - Screen:scaleBySize(36)
    local bar_h = Screen:scaleBySize(22)

    local status_text = TextWidget:new{
        text = total_size > 0
            and string.format("0%% (%s / %s)", format_bytes(0), format_bytes(total_size))
            or _("正在连接并下载……"),
        face = Font:getFace("smallinfofont"),
        max_width = bar_w,
    }
    local bar = ProgressWidget:new{
        width = bar_w,
        height = bar_h,
        percentage = 0,
        ticks = nil,
        last = nil,
    }
    local dialog = CenterContainer:new{
        dimen = Screen:getSize(),
        FrameContainer:new{
            background = Blitbuffer.COLOR_WHITE,
            bordersize = Size.border.window,
            radius = Size.radius.window,
            padding = Size.padding.large,
            width = content_w,
            VerticalGroup:new{
                align = "center",
                TextWidget:new{
                    text = title or _("下载更新包"),
                    face = Font:getFace("cfont", 22),
                    max_width = bar_w,
                },
                VerticalSpan:new{ width = Size.span.vertical_default },
                TextWidget:new{
                    text = tostring(asset_name or ""),
                    face = Font:getFace("smallinfofont"),
                    max_width = bar_w,
                },
                VerticalSpan:new{ width = Size.span.vertical_default },
                bar,
                VerticalSpan:new{ width = Size.span.vertical_default },
                status_text,
            },
        },
    }

    UIManager:show(dialog)

    local last_pct = -1
    local last_downloaded = -1
    local indet_pct = 8
    local indet_dir = 1
    local function poll()
        if closed then return end
        local downloaded = read_file_size(dest_path)
        local pct
        local label
        if total_size > 0 then
            pct = math.min(99, math.max(0, math.floor(downloaded * 100 / total_size)))
            label = string.format("%d%% (%s / %s)", pct, format_bytes(downloaded), format_bytes(total_size))
        else
            indet_pct = indet_pct + indet_dir * 12
            if indet_pct >= 90 then
                indet_pct = 90
                indet_dir = -1
            elseif indet_pct <= 8 then
                indet_pct = 8
                indet_dir = 1
            end
            pct = indet_pct
            if downloaded > 0 then
                label = string.format(_("已下载 %s"), format_bytes(downloaded))
            else
                label = _("正在连接并下载……")
            end
        end
        if pct ~= last_pct or downloaded ~= last_downloaded then
            last_pct = pct
            last_downloaded = downloaded
            pcall(bar.setPercentage, bar, pct / 100)
            pcall(status_text.setText, status_text, label)
            pcall(UIManager.setDirty, UIManager, dialog, "ui")
        end
        UIManager:scheduleIn(0.4, poll)
    end
    UIManager:scheduleIn(0.4, poll)

    return {
        finish = function()
            if closed then return end
            closed = true
            if total_size > 0 then
                pcall(bar.setPercentage, bar, 1)
                pcall(status_text.setText, status_text,
                    string.format("100%% (%s / %s)", format_bytes(total_size), format_bytes(total_size)))
                pcall(UIManager.setDirty, UIManager, dialog, "ui")
            end
            pcall(UIManager.close, UIManager, dialog)
        end,
        close = function()
            if closed then return end
            closed = true
            pcall(UIManager.close, UIManager, dialog)
        end,
    }
end

-- 下载 zip 并安装，完成后提示重启 KOReader 生效。
function WeReadSync:downloadAndInstall(result)
    if not result.download_url or result.download_url == "" then
        self:showInfo(_("该版本没有可下载的插件包，请前往发布页手动下载。"))
        return
    end
    local dest = self.updater.data_dir .. "/weread-sync-update-" .. result.version .. ".zip"
    local busy = self:showDownloadProgressDialog(_("下载更新包"), result.asset_name, dest, result.asset_size)
    local started, start_err = pcall(self.updater.downloadAsync, self.updater,
        result.download_urls or result.download_url, dest, function(zip_path, err)
        if busy then
            if zip_path and busy.finish then
                busy.finish()
            else
                busy.close()
            end
        end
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
            self.settings:set("pending_restart_notice", tostring(result.version or true))
            self:showRestartPrompt()
        end)
    end, result.sha256)
    if not started then
        if busy then busy.close() end
        self:showInfo(_("无法开始下载：") .. tostring(start_err))
    end
end

-- 安装成功后提示重启（Lua 模块有缓存，必须重启才生效）。
function WeReadSync:performKOReaderRestart()
    local ok, err = pcall(function()
        if self.ui and self.ui.menu and type(self.ui.menu.exitOrRestart) == "function" then
            self.ui.menu:exitOrRestart(function()
                if type(UIManager.restartKOReader) == "function" then
                    UIManager:restartKOReader()
                end
            end)
        elseif type(UIManager.restartKOReader) == "function" then
            UIManager:restartKOReader()
        else
            local Event = require("ui/event")
            UIManager:broadcastEvent(Event:new("Restart"))
        end
    end)
    if not ok then
        logger.warn("weread_sync: restart KOReader failed", tostring(err))
        self:showInfo(_("自动重启未生效，请手动重启 KOReader。"))
    end
end

function WeReadSync:showRestartPrompt()
    local message = _("插件文件已更新，需要重启 KOReader 才能加载新版本。")
    if type(UIManager.askForRestart) == "function" then
        local ok = pcall(UIManager.askForRestart, UIManager, message)
        if ok then return end
    end
    local ConfirmBox = require("ui/widget/confirmbox")
    UIManager:show(ConfirmBox:new{
        text = message,
        ok_text = _("立即重启 KOReader"),
        cancel_text = _("稍后重启"),
        ok_callback = function()
            UIManager:nextTick(function()
                self:performKOReaderRestart()
            end)
        end,
    })
end

-- 从 .bak 回滚到上一版本。
function WeReadSync:rollbackUpdate()
    local ok, err = Updater.rollback_sync(self.updater.plugin_path, self.updater.data_dir)
    if not ok then
        self:showInfo(_("回滚失败：") .. tostring(err))
        return
    end
    self.settings:set("pending_restart_notice", "rollback")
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
                text = _("sync：本地→云端"),
                callback = function() self:syncDirection("upload") end,
            },
            {
                text = _("sync：云端→本地"),
                callback = function() self:syncDirection("download") end,
            },
            {
                text = _("补传离线进度"),
                callback = function() self:checkPendingUploads(true) end,
            },
            {
                text = _("自动同步"),
                sub_item_table = {
                    {
                        text = _("关闭（仅手动同步）"),
                        checked_func = function()
                            return self:getAutoSyncMode() == "off"
                        end,
                        callback = function()
                            self:setAutoSyncMode("off")
                        end,
                    },
                    {
                        text = _("省电（20 页 / 30 秒空闲 / 5 分钟冷却）"),
                        checked_func = function()
                            return self:getAutoSyncMode() == "conservative"
                        end,
                        callback = function()
                            self:setAutoSyncMode("conservative")
                        end,
                    },
                    {
                        text = _("标准（8 页 / 20 秒空闲 / 3 分钟冷却）"),
                        checked_func = function()
                            return self:getAutoSyncMode() == "standard"
                        end,
                        callback = function()
                            self:setAutoSyncMode("standard")
                        end,
                    },
                    {
                        text = _("积极（3 页 / 10 秒空闲 / 1 分钟冷却）"),
                        checked_func = function()
                            return self:getAutoSyncMode() == "active"
                        end,
                        callback = function()
                            self:setAutoSyncMode("active")
                        end,
                    },
                },
            },
            {
                text = _("打开书籍时选择本地/云端进度"),
                checked_func = function()
                    return self.settings:get("open_choice_prompt", true) ~= false
                end,
                callback = function()
                    local on = self.settings:get("open_choice_prompt", true) ~= false
                    self.settings:set("open_choice_prompt", not on)
                    self:showInfo(not on
                        and _("已开启：打开已绑定书籍时，本地与云端进度不一致会让你选择。")
                        or _("已关闭打开书籍时的进度选择提示。"))
                end,
            },
            {
                text = _("解除当前书籍绑定"),
                callback = function() self:unbindCurrentBook() end,
            },
            {
                text_func = function() return self:lastSyncText() end,
                callback = function() self:showInfo(self:lastSyncText()) end,
            },
            {
                text = _("诊断日志（写入 KOReader 日志）"),
                checked_func = function()
                    return self.settings:get("diag_log", false) == true
                end,
                callback = function()
                    local on = self.settings:get("diag_log", false) == true
                    self.settings:set("diag_log", not on)
                    self:showInfo(not on and _("诊断日志已开启，同步时记录原始字段。")
                        or _("诊断日志已关闭。"))
                end,
            },
            {
                text = _("查看当前本地进度"),
                callback = function() self:showLocalProgress() end,
            },
        },
    }
end
return WeReadSync
