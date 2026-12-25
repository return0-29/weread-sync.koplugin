-- SimpleUI 集成桥接层。
--
-- 设计原则：全程 pcall。SimpleUI 未安装、版本不匹配、注册失败时静默降级，
-- 绝不影响本插件原有的菜单与同步功能。
--
-- 负责四件事：
--   1. 探测 SimpleUI（兼容 2.5 之前的扁平布局与之后的分目录布局）；
--   2. 解析本插件的"活"实例（FileManager / ReaderUI 上的挂载点）；
--   3. 向 SimpleUI 注册快捷动作（features/sui_quickactions）与首页模块
--      （modules/moduleregistry）；
--   4. 维护首页"微信读书书架"模块所需的异步书架数据与封面缓存。

local logger = require("logger")
local _ = require("gettext")

local Bridge = {}

-- ---------------------------------------------------------------------------
-- SimpleUI 模块路径探测
-- ---------------------------------------------------------------------------
-- SimpleUI 2.5 把内部文件从插件根目录挪进了主题目录，3.0 又新增了
-- features/dialogs、modules/reading_stats、screens/insights。这里按
-- "新布局优先、旧布局兜底"的顺序逐个 pcall require，命中即停。
local PATHS = {
    registry = { "modules/moduleregistry", "desktop_modules/moduleregistry",
                 "modules/sui_moduleregistry" },
    qa       = { "features/sui_quickactions", "sui_quickactions" },
    store    = { "infra/sui_store", "sui_store" },
    core     = { "infra/sui_core", "sui_core" },
    style    = { "features/sui_style", "sui_style" },
    chrome   = { "features/sui_module_chrome", "sui_module_chrome" },
    config   = { "infra/sui_config", "sui_config" },
    engine   = { "engines/sui_screen_engine", "sui_screen_engine" },
}

local _resolved = {}

-- 只缓存命中结果：SimpleUI 可能在本次调用之后才加载完成，负缓存会让
-- 后续重试永远失败。
local function resolve(key)
    local cached = _resolved[key]
    if cached then return cached end
    for _, name in ipairs(PATHS[key] or {}) do
        local ok, mod = pcall(require, name)
        if ok and type(mod) == "table" then
            _resolved[key] = mod
            return mod
        end
    end
    return nil
end

function Bridge.registry() return resolve("registry") end
function Bridge.quickactions() return resolve("qa") end
function Bridge.store() return resolve("store") end
function Bridge.core() return resolve("core") end
function Bridge.style() return resolve("style") end
function Bridge.chrome() return resolve("chrome") end
function Bridge.config() return resolve("config") end
function Bridge.engine() return resolve("engine") end

--- True when SimpleUI is installed and exposes at least one integration point.
function Bridge.isAvailable()
    local Registry = Bridge.registry()
    local QA = Bridge.quickactions()
    return (Registry ~= nil and type(Registry.register) == "function")
        or (QA ~= nil and type(QA.register) == "function")
end

-- ---------------------------------------------------------------------------
-- 设置读写（优先走 SimpleUI 自己的存储，缺失时退化为进程内表）
-- ---------------------------------------------------------------------------
local _fallback_settings = {}

function Bridge.readSetting(key, default)
    local Store = Bridge.store()
    if Store and type(Store.readSetting) == "function" then
        local ok, value = pcall(Store.readSetting, Store, key)
        if ok then
            if value == nil then return default end
            return value
        end
    end
    local value = _fallback_settings[key]
    if value == nil then return default end
    return value
end

function Bridge.saveSetting(key, value)
    local Store = Bridge.store()
    if Store and type(Store.saveSetting) == "function" then
        local ok = pcall(Store.saveSetting, Store, key, value)
        if ok then return true end
    end
    _fallback_settings[key] = value
    return false
end

-- ---------------------------------------------------------------------------
-- 插件实例解析
-- ---------------------------------------------------------------------------
-- KOReader 的 PluginLoader 把实例挂到 ui[插件目录名] 上，并把 ui_module.name
-- 改成 "filemanager"..name / "reader"..name；loaded_plugins[name] 则可能被
-- 后创建的上下文覆盖成过期实例。因此这里直接扫 live 的 FM / ReaderUI，
-- PluginLoader 只作兜底。
local NAME_KEYS = { "weread-sync", "weread_sync" }

local function isHost(candidate)
    return type(candidate) == "table"
        and type(candidate.showBookShelf) == "function"
        and type(candidate.syncCurrentBook) == "function"
        and type(candidate.settings) == "table"
end

local function scan(ui)
    if type(ui) ~= "table" then return nil end
    for _, key in ipairs(NAME_KEYS) do
        if isHost(ui[key]) then return ui[key] end
    end
    for index = 1, #ui do
        if isHost(ui[index]) then return ui[index] end
    end
    return nil
end

--- Returns the live plugin instance, or nil.
-- opts.prefer: "reader" (default) prefers the ReaderUI instance, "fm" the
-- FileManager one. Actions that need an open document should use "reader".
function Bridge.host(opts)
    opts = opts or {}
    local prefer_reader = opts.prefer ~= "fm"

    local ReaderUI = package.loaded["apps/reader/readerui"]
    local rui = ReaderUI and ReaderUI.instance
    local FileManager = package.loaded["apps/filemanager/filemanager"]
    local fm = FileManager and FileManager.instance

    -- Built explicitly: a table literal with a nil hole would stop ipairs
    -- before it reaches the instance that is actually there.
    local order = {}
    if prefer_reader then
        if rui then order[#order + 1] = rui end
        if fm then order[#order + 1] = fm end
    else
        if fm then order[#order + 1] = fm end
        if rui then order[#order + 1] = rui end
    end
    for _, ui in ipairs(order) do
        local host = scan(ui)
        if host then return host end
    end

    local ok, PluginLoader = pcall(require, "pluginloader")
    if ok and type(PluginLoader) == "table" and type(PluginLoader.getPluginInstance) == "function" then
        for _, name in ipairs(NAME_KEYS) do
            local ok2, instance = pcall(PluginLoader.getPluginInstance, PluginLoader, name)
            if ok2 and isHost(instance) then return instance end
        end
    end
    return nil
end

--- The reader-side instance, but only while a document is actually open.
function Bridge.readerHost()
    local host = Bridge.host{ prefer = "reader" }
    if host and type(host.ui) == "table" and type(host.ui.document) == "table" then
        return host
    end
    return nil
end

--- Calls a method on the live instance. Returns ok, err.
function Bridge.call(method, opts, ...)
    local host = Bridge.host(opts)
    if not host then return false, "no_host" end
    local fn = host[method]
    if type(fn) ~= "function" then return false, "no_method:" .. tostring(method) end
    local ok, err = pcall(fn, host, ...)
    if not ok then
        logger.warn("weread_sync: simpleui bridge call failed", tostring(method), tostring(err))
        return false, err
    end
    return true
end

-- ---------------------------------------------------------------------------
-- 提示
-- ---------------------------------------------------------------------------
function Bridge.notify(ctx, text)
    if ctx and type(ctx.show_unavailable) == "function" then
        local ok = pcall(ctx.show_unavailable, text)
        if ok then return end
    end
    local core = Bridge.core()
    if core and type(core.Notify) == "table" and type(core.Notify.toast) == "function" then
        local ok = pcall(core.Notify.toast, text, 2.5)
        if ok then return end
    end
    local ok_ui, UIManager = pcall(require, "ui/uimanager")
    local ok_msg, InfoMessage = pcall(require, "ui/widget/infomessage")
    if ok_ui and ok_msg then
        pcall(function()
            local msg = InfoMessage:new{ text = text, timeout = 2.5 }
            local original_on_close = msg.onCloseWidget
            msg.onCloseWidget = function(widget)
                if original_on_close then original_on_close(widget) end
                UIManager:nextTick(function()
                    pcall(UIManager.setDirty, UIManager, "all", "full")
                end)
            end
            UIManager:show(msg)
        end)
    end
end

-- ---------------------------------------------------------------------------
-- 渲染辅助
-- ---------------------------------------------------------------------------
local DEFAULT_STYLE = {
    FS_TITLE = 22, FS_SUBTITLE = 20, FS_BODY = 18, FS_DETAIL = 15,
    FS_CAPTION = 12, FS_ICON = 30,
    FACE_REGULAR = "cfont", FACE_BOLD = "tfont",
}

function Bridge.textStyle()
    local style = Bridge.style()
    if type(style) == "table" and type(style.FS_BODY) == "number" then return style end
    return DEFAULT_STYLE
end

--- Ink colours for the current module context (ctx.ink when the engine
--- provided one, else SimpleUI's plain ink, else KOReader's black/gray).
function Bridge.ink(ctx)
    if type(ctx) == "table" and type(ctx.ink) == "table" and ctx.ink.blk ~= nil then
        return ctx.ink
    end
    local Chrome = Bridge.chrome()
    if Chrome and type(Chrome.PLAIN_INK) == "table" then return Chrome.PLAIN_INK end
    local ok, Blitbuffer = pcall(require, "ffi/blitbuffer")
    if ok and Blitbuffer then
        return { blk = Blitbuffer.COLOR_BLACK, sub = Blitbuffer.COLOR_DARK_GRAY }
    end
    return { blk = nil, sub = nil }
end

function Bridge.face(size, bold)
    local style = Bridge.textStyle()
    local ok, Font = pcall(require, "ui/font")
    if not ok or not Font then return nil end
    local name = bold and style.FACE_BOLD or style.FACE_REGULAR
    local ok2, face = pcall(Font.getFace, Font, name, size)
    if ok2 and face then return face end
    local ok3, fallback = pcall(Font.getFace, Font, "infofont", size)
    if ok3 then return fallback end
    return nil
end

--- Text widget that honours fgcolor on devices where TextWidget ignores it
--- (SimpleUI wraps it in an alpha mask); plain TextWidget otherwise.
function Bridge.makeText(opts)
    local core = Bridge.core()
    if core and type(core.makeColoredText) == "function" then
        local ok, widget = pcall(core.makeColoredText, opts)
        if ok and widget then return widget end
    end
    local ok, TextWidget = pcall(require, "ui/widget/textwidget")
    if ok and TextWidget then return TextWidget:new(opts) end
    return nil
end

--- Per-module layout scale, 1 when SimpleUI's Config is unavailable.
function Bridge.moduleScale(mod_id, pfx)
    local Config = Bridge.config()
    if Config and type(Config.getModuleScale) == "function" then
        local ok, scale = pcall(Config.getModuleScale, mod_id, pfx)
        if ok and type(scale) == "number" and scale > 0 then return scale end
    end
    return 1
end

-- ---------------------------------------------------------------------------
-- 屏幕刷新
-- ---------------------------------------------------------------------------
-- 注册发生在屏幕已经渲染之后时，屏幕按 layout fingerprint 缓存了
-- _enabled_mods_cache，Registry.get() 返回 nil 的模块会让页面永久空白，
-- 所以必须清缓存并整页重建。
function Bridge.refreshScreens()
    local Config = Bridge.config()
    if Config and type(Config.invalidateTabsCache) == "function" then
        pcall(Config.invalidateTabsCache)
    end
    local QA = Bridge.quickactions()
    if QA and type(QA.invalidateCustomQACache) == "function" then
        pcall(QA.invalidateCustomQACache)
    end
    local Engine = Bridge.engine()
    if Engine and type(Engine.refreshAllLiveImmediate) == "function" then
        pcall(Engine.refreshAllLiveImmediate, false)
    end
end

-- ---------------------------------------------------------------------------
-- 书架数据（首页模块共用）
-- ---------------------------------------------------------------------------
local SHELF_TTL_SECONDS = 300
local MAX_COVER_FETCH = 24

local shelf = {
    status = "idle",   -- idle | loading | ready | empty | error | offline | no_api_key | no_host
    books = nil,
    error = nil,
    loading = false,
    fetched_at = 0,
    generation = 0,
}

function Bridge.shelfState() return shelf end

function Bridge.resetShelf()
    shelf.status = "idle"
    shelf.books = nil
    shelf.error = nil
    shelf.loading = false
    shelf.fetched_at = 0
    shelf.generation = shelf.generation + 1
end

local function downloadCovers(books)
    local ok_sb, ShelfBooks = pcall(require, "weread_sync/shelf_books")
    local ok_cc, CoverCache = pcall(require, "weread_sync/cover_cache")
    if not (ok_sb and ok_cc) then return end
    local records = ShelfBooks.missingCoverRecords(books, 1, math.min(#books, MAX_COVER_FETCH))
    if #records == 0 then return end
    local started, start_err = pcall(CoverCache.downloadAsync, CoverCache, records, function()
        ShelfBooks.refreshCoverPaths(books)
        Bridge.refreshScreens()
    end)
    if not started then
        logger.warn("weread_sync: simpleui shelf cover download failed to start", tostring(start_err))
    end
end

--- Fetches the shelf in the background unless a fresh copy is cached.
-- Never blocks: the module renders whatever the cache holds right now and
-- refreshScreens() repaints once the reply lands.
function Bridge.ensureShelf(force)
    local host = Bridge.host{ prefer = "fm" } or Bridge.host{ prefer = "reader" }
    if not host or type(host.settings) ~= "table" then
        shelf.status = "no_host"
        return
    end

    local ok_key, api_key = pcall(host.settings.get, host.settings, "api_key", "")
    if not ok_key or type(api_key) ~= "string" or api_key == "" then
        shelf.status = "no_api_key"
        shelf.books = nil
        return
    end

    if not shelf.books then
        local ok_sc, ShelfCache = pcall(require, "weread_sync/shelf_cache")
        if ok_sc and ShelfCache and type(ShelfCache.load) == "function" then
            local ok_l, cached = pcall(ShelfCache.load)
            if ok_l and cached and type(cached.books) == "table" and #cached.books > 0 then
                local ok_sb, ShelfBooks = pcall(require, "weread_sync/shelf_books")
                shelf.books = ok_sb and ShelfBooks.prepare(cached.books) or cached.books
                shelf.fetched_at = tonumber(cached.saved_at) or 0
                shelf.status = "ready"
            end
        end
    end

    if shelf.loading then return end
    if not force and shelf.books and shelf.status == "ready"
        and (os.time() - shelf.fetched_at) < SHELF_TTL_SECONDS then
        return
    end

    local ok_net, NetworkMgr = pcall(require, "ui/network/manager")
    if ok_net and NetworkMgr and type(NetworkMgr.isOnline) == "function" then
        local ok_online, online = pcall(NetworkMgr.isOnline, NetworkMgr)
        if ok_online and online == false then
            if not shelf.books then shelf.status = "offline" end
            return
        end
    end

    if type(host.api) ~= "table" or type(host.api.getShelfAsync) ~= "function" then
        shelf.status = "error"
        shelf.error = "api_unavailable"
        return
    end

    shelf.loading = true
    if not shelf.books then shelf.status = "loading" end
    shelf.generation = shelf.generation + 1
    local generation = shelf.generation

    local started, start_err = pcall(host.api.getShelfAsync, host.api, function(result, err)
        if generation ~= shelf.generation then return end
        shelf.loading = false
        if not result then
            shelf.status = "error"
            shelf.error = err
        else
            local ok_sb, ShelfBooks = pcall(require, "weread_sync/shelf_books")
            local raw = type(result.books) == "table" and result.books or {}
            shelf.books = ok_sb and ShelfBooks.prepare(raw) or raw
            shelf.error = nil
            shelf.fetched_at = os.time()
            shelf.status = #shelf.books > 0 and "ready" or "empty"
            local ok_sc, ShelfCache = pcall(require, "weread_sync/shelf_cache")
            if ok_sc and ShelfCache and type(ShelfCache.save) == "function" then
                pcall(ShelfCache.save, { books = shelf.books })
            end
            downloadCovers(shelf.books)
        end
        Bridge.refreshScreens()
    end)
    if not started then
        shelf.loading = false
        shelf.status = "error"
        shelf.error = start_err
        Bridge.refreshScreens()
    end
end

-- ---------------------------------------------------------------------------
-- 快捷动作注册
-- ---------------------------------------------------------------------------
-- SimpleUI 的插件自动发现要求顶层菜单项带 callback，或实例上有
-- onShow*/show/open/launch/onOpen 同名方法；本插件两者都没有，所以必须
-- 显式 QA.register 才能出现在导航栏 / 首页快捷动作 / Quick Settings Bar。
local function action(id, label, icon, kind, run, is_active)
    return {
        id = id,
        label = label,
        icon = icon,
        kind = kind,
        execute = function(ctx)
            local ok, err = run(ctx)
            if not ok then
                Bridge.notify(ctx, _("微信读书插件当前不可用：") .. tostring(err))
            end
        end,
        is_active = is_active,
    }
end

--- Flips the automatic check setting, mirroring the plugin menu entry.
function Bridge.toggleAutoSync()
    local host = Bridge.readerHost() or Bridge.host{ prefer = "fm" }
    if not host or type(host.settings) ~= "table" then return false, "no_host" end
    local enabled = not (host.settings:get("auto_sync", false) == true)
    host.settings:set("auto_sync", enabled)
    if host.auto_sync and type(host.auto_sync.setEnabled) == "function" then
        pcall(host.auto_sync.setEnabled, host.auto_sync, enabled)
    end
    if enabled and host.ui and host.ui.document and type(host.onReaderReady) == "function" then
        pcall(host.onReaderReady, host)
    end
    if type(host.showInfo) == "function" then
        host:showInfo(enabled
            and _("自动检查已开启：打开书籍时检查；阅读期间每 8 次翻页并空闲后检查。进度冲突仍由你选择。")
            or _("自动检查已关闭。"))
    end
    Bridge.refreshScreens()
    return true
end

local function descriptors()
    return {
        action("weread_shelf", _("书架"), "nerd:F405", "dialog", function()
            return Bridge.call("showBookShelf")
        end),
        action("weread_sync_upload", _("sync：本地→云端"), "nerd:F093", "dialog", function()
            local host = Bridge.readerHost()
            if not host then return false, "no_open_document" end
            local ok, err = pcall(host.syncDirection, host, "upload")
            if not ok then return false, err end
            return true
        end),
        action("weread_sync_download", _("sync：云端→本地"), "nerd:F019", "dialog", function()
            local host = Bridge.readerHost()
            if not host then return false, "no_open_document" end
            local ok, err = pcall(host.syncDirection, host, "download")
            if not ok then return false, err end
            return true
        end),
        action("weread_auto_sync", _("自动检查并提示同步"), "nerd:F097", "dialog", function()
            return Bridge.toggleAutoSync()
        end, function()
            local host = Bridge.host{ prefer = "reader" }
            if not host or type(host.settings) ~= "table" then return false end
            local ok, value = pcall(host.settings.get, host.settings, "auto_sync", false)
            return ok and value == true
        end),
        action("weread_api_key", _("手动设置 Skill API Key"), "nerd:F462", "dialog", function()
            return Bridge.call("configureApiKey", { prefer = "fm" })
        end),
        action("weread_qr_login", _("扫码连接微信读书"), "nerd:ECA8", "dialog", function()
            return Bridge.call("connectWeRead", { prefer = "fm" })
        end),
        action("weread_web_status", _("查看登录与授权状态"), "nerd:EB30", "dialog", function()
            return Bridge.call("showWebSessionStatus", { prefer = "fm" })
        end),
        action("weread_unbind", _("解除当前书籍绑定"), "nerd:EB24", "dialog", function()
            local host = Bridge.readerHost()
            if not host then return false, "no_open_document" end
            local ok, err = pcall(host.unbindCurrentBook, host)
            if not ok then return false, err end
            return true
        end),
        action("weread_local_progress", _("查看当前本地进度"), "nerd:E9D9", "dialog", function()
            local host = Bridge.readerHost()
            if not host then return false, "no_open_document" end
            local ok, err = pcall(host.showLocalProgress, host)
            if not ok then return false, err end
            return true
        end),
    }
end

function Bridge.registerQuickActions()
    local QA = Bridge.quickactions()
    if not QA or type(QA.register) ~= "function" then return false end
    local registered = 0
    for _, descriptor in ipairs(descriptors()) do
        local ok = pcall(QA.register, descriptor)
        if ok then registered = registered + 1 end
    end
    return registered > 0
end

-- ---------------------------------------------------------------------------
-- 首页模块注册
-- ---------------------------------------------------------------------------
local MODULE_PATHS = {
    "weread_sync/simpleui_module_shelf",
    "weread_sync/simpleui_module_status",
}

function Bridge.registerModules()
    local Registry = Bridge.registry()
    if not Registry or type(Registry.register) ~= "function" then return false end
    local registered = 0
    for _, path in ipairs(MODULE_PATHS) do
        local ok, mod = pcall(require, path)
        if ok and type(mod) == "table" and type(mod.id) == "string" then
            if pcall(Registry.register, mod) then
                registered = registered + 1
            end
        else
            logger.warn("weread_sync: simpleui module failed to load", path, tostring(mod))
        end
    end
    return registered > 0
end

-- ---------------------------------------------------------------------------
-- 装配
-- ---------------------------------------------------------------------------
local _retry_scheduled = false

local function scheduleRetries(attempt)
    if _retry_scheduled or attempt > 5 then return end
    _retry_scheduled = true
    local ok, UIManager = pcall(require, "ui/uimanager")
    if not ok or not UIManager or type(UIManager.scheduleIn) ~= "function" then
        _retry_scheduled = false
        return
    end
    local delays = { 0.5, 1.5, 3, 6, 12 }
    UIManager:scheduleIn(delays[attempt] or 12, function()
        _retry_scheduled = false
        Bridge.setup(attempt + 1)
    end)
end

--- Registers everything SimpleUI exposes. Returns true when at least one
--- integration point was wired up. Safe to call repeatedly.
function Bridge.setup(attempt)
    attempt = attempt or 1
    if not Bridge.isAvailable() then
        scheduleRetries(attempt)
        return false
    end
    local qa_ok = Bridge.registerQuickActions()
    local modules_ok = Bridge.registerModules()
    if not (qa_ok or modules_ok) then
        scheduleRetries(attempt)
        return false
    end
    Bridge.refreshScreens()
    logger.dbg("weread_sync: SimpleUI integration ready",
        "quickactions=" .. tostring(qa_ok), "modules=" .. tostring(modules_ok))
    return true
end

--- Called from the plugin's init(). Never raises.
function Bridge.attach()
    local ok, err = pcall(Bridge.setup, 1)
    if not ok then
        logger.warn("weread_sync: SimpleUI integration failed", tostring(err))
    end
end

return Bridge
