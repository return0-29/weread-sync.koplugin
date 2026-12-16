-- Module spec: the two SimpleUI home screen modules build widgets, expose
-- the documented descriptor fields, and route taps back into the plugin.

local saved = {}
local function stub(name, factory)
    saved[name] = { preload = package.preload[name], loaded = package.loaded[name] }
    package.preload[name] = factory
    package.loaded[name] = nil
end
local function restore()
    for name, prev in pairs(saved) do
        package.preload[name] = prev.preload
        package.loaded[name] = prev.loaded
    end
    saved = {}
end

-- ── KOReader stubs ─────────────────────────────────────────────────────────
local Screen = {
    scaleBySize = function(_, n) return n end,
    getWidth = function() return 600 end,
    getHeight = function() return 800 end,
}

local function widget_class()
    local W = {}
    function W:new(opts)
        opts = opts or {}
        if type(opts.dimen) ~= "table" then
            opts.dimen = { w = opts.width or 0, h = opts.height or 0 }
        end
        opts.getSize = function() return { w = opts.dimen.w or 0, h = opts.dimen.h or 0 } end
        opts.free = function() end
        return opts
    end
    return W
end

stub("logger", function()
    return { warn = function() end, err = function() end, dbg = function() end }
end)
stub("gettext", function() return function(text) return text end end)
stub("device", function() return { screen = Screen } end)
stub("ffi/blitbuffer", function()
    return {
        COLOR_BLACK = 4, COLOR_WHITE = 2, COLOR_LIGHT_GRAY = 1, COLOR_DARK_GRAY = 3,
        gray = function(value) return value end,
    }
end)
stub("ui/font", function()
    return { getFace = function(_, name, size) return { name = name, size = size } end }
end)
stub("ui/geometry", function() return { new = function(_, opts) return opts end } end)
stub("ui/gesturerange", function() return { new = function(_, opts) return opts end } end)
stub("ui/size", function()
    return {
        border = { default = 1, thin = 1 },
        span = { horizontal_default = 8 },
        padding = { fullscreen = 8 },
    }
end)
for _, name in ipairs({
    "ui/widget/container/centercontainer",
    "ui/widget/container/framecontainer",
    "ui/widget/container/inputcontainer",
    "ui/widget/horizontalgroup",
    "ui/widget/horizontalspan",
    "ui/widget/verticalgroup",
    "ui/widget/verticalspan",
    "ui/widget/imagewidget",
    "ui/widget/textboxwidget",
    "ui/widget/textwidget",
}) do
    stub(name, widget_class)
end
stub("ui/network/manager", function()
    return { isOnline = function() return true end }
end)

-- ── SimpleUI stubs ─────────────────────────────────────────────────────────
local settings_values = {}
stub("infra/sui_store", function()
    return {
        readSetting = function(_, key) return settings_values[key] end,
        saveSetting = function(_, key, value) settings_values[key] = value end,
    }
end)
stub("infra/sui_core", function()
    return {
        PAD = 14,
        PAD2 = 8,
        CLR_TEXT_SUB = 3,
        makeColoredText = function(opts) return opts end,
        Notify = { toast = function() end },
    }
end)
stub("features/sui_style", function()
    return {
        FS_TITLE = 22, FS_SUBTITLE = 20, FS_BODY = 18, FS_DETAIL = 15,
        FS_CAPTION = 12, FS_ICON = 30,
        FACE_REGULAR = "cfont", FACE_BOLD = "tfont",
        COLOR = { text_primary = 4, text_dim = 3, surface = 2, surface_gray = 1 },
    }
end)
stub("features/sui_module_chrome", function()
    return { PLAIN_INK = { blk = 4, sub = 3 }, NO_CHROME = {} }
end)
stub("infra/sui_config", function()
    return {
        getModuleScale = function() return 1 end,
        invalidateTabsCache = function() end,
        makeLabelToggleItem = function(mod_id)
            return { text = "Show section label", _mod_id = mod_id }
        end,
    }
end)

-- ── weread_sync stubs ──────────────────────────────────────────────────────
local cover_downloads = 0
stub("weread_sync/shelf_books", function()
    return {
        prepare = function(books)
            for index, book in ipairs(books) do book.cover_loaded = true end
            return books
        end,
        refreshCoverPaths = function(books) return books end,
        missingCoverRecords = function(books)
            local records = {}
            for _, book in ipairs(books) do
                records[#records + 1] = { book_id = book.book_id, cover_url = book.cover_url }
            end
            return records
        end,
    }
end)
stub("weread_sync/cover_cache", function()
    return {
        getCachedPath = function() return nil end,
        downloadAsync = function(_, _, callback)
            cover_downloads = cover_downloads + 1
            callback({})
        end,
    }
end)

-- ── Helpers ────────────────────────────────────────────────────────────────
local function collectHandlers(root, prefix, out, depth, seen)
    out = out or {}
    if type(root) ~= "table" or depth > 8 or seen[root] then return out end
    seen[root] = true
    for key, value in pairs(root) do
        if type(key) == "string" and key:sub(1, #prefix) == prefix
            and type(value) == "function" then
            out[#out + 1] = { name = key, fn = value, index = tonumber(key:match("(%d+)$")) or 0 }
        elseif type(value) == "table" then
            collectHandlers(value, prefix, out, depth + 1, seen)
        end
    end
    -- pairs() gives no order guarantee; the handlers carry their row index.
    table.sort(out, function(a, b) return a.index < b.index end)
    return out
end

local function makeSettings(values)
    return {
        get = function(_, key, default)
            if values[key] == nil then return default end
            return values[key]
        end,
        set = function(_, key, value) values[key] = value end,
        getWebCookies = function() return values.web_cookies or {} end,
        getBookBinding = function(_, path) return values.bindings and values.bindings[path] end,
    }
end

local function makeHost(values, calls)
    return {
        settings = makeSettings(values),
        api = {
            getShelfAsync = function(_, callback)
                calls.shelf = (calls.shelf or 0) + 1
                callback({ books = values.shelf_books })
            end,
        },
        auto_sync = { setEnabled = function() end },
        showBookShelf = function() calls.shelf_menu = (calls.shelf_menu or 0) + 1 end,
        showBookDetails = function(_, book) calls.details = book end,
        syncCurrentBook = function() calls.sync = (calls.sync or 0) + 1 end,
        configureApiKey = function() calls.api_key = (calls.api_key or 0) + 1 end,
        connectWeRead = function() calls.connect = (calls.connect or 0) + 1 end,
        showWebSessionStatus = function() calls.web_status = (calls.web_status or 0) + 1 end,
        showLocalProgress = function() end,
        unbindCurrentBook = function() end,
        showInfo = function(_, text) calls.info = text end,
        onReaderReady = function() end,
    }
end

local ctx = { pfx = "simpleui_hs_", landscape_factor = 1, column_factor = 1 }
local WIDTH = 560

-- ── Descriptor contract ────────────────────────────────────────────────────
local Shelf = require("weread_sync/simpleui_module_shelf")
local Status = require("weread_sync/simpleui_module_status")

assert(Shelf.id == "weread_shelf")
assert(Shelf.enabled_key == "weread_shelf_enabled")
assert(Shelf.default_on == false)
assert(Shelf.category == "books")
assert(Shelf.has_covers == true)
assert(type(Shelf.name) == "string" and Shelf.name ~= "")
assert(type(Shelf.label) == "string" and Shelf.label ~= "")
assert(type(Shelf.build) == "function")
assert(type(Shelf.getHeight) == "function")
assert(type(Shelf.getMenuItems) == "function")
assert(type(Shelf.onResume) == "function")

assert(Status.id == "weread_status")
assert(Status.enabled_key == "weread_status_enabled")
assert(Status.default_on == false)
assert(Status.category == "shortcuts")
assert(type(Status.build) == "function")

-- ── No plugin instance ─────────────────────────────────────────────────────
package.loaded["apps/filemanager/filemanager"] = nil
package.loaded["apps/reader/readerui"] = nil
local Bridge = require("weread_sync/simpleui_bridge")
Bridge.resetShelf()

local widget = Shelf.build(WIDTH, ctx)
assert(widget ~= nil, "the shelf module must still render a notice without a host")
assert(type(Shelf.getHeight(ctx)) == "number" and Shelf.getHeight(ctx) > 0)

widget = Status.build(WIDTH, ctx)
assert(widget ~= nil)
assert(type(Status.getHeight(ctx)) == "number" and Status.getHeight(ctx) > 0)

-- ── Host without an API key ────────────────────────────────────────────────
local calls = {}
local values = { shelf_books = {} }
local host = makeHost(values, calls)
package.loaded["apps/filemanager/filemanager"] = { instance = { [1] = host } }

Bridge.resetShelf()
widget = Shelf.build(WIDTH, ctx)
assert(widget ~= nil)
assert(Bridge.shelfState().status == "no_api_key")

local handlers = collectHandlers(widget, "onTap", nil, 0, {})
assert(#handlers >= 1, "the notice must be tappable")
handlers[1].fn()
assert(calls.connect == 1, "tapping the notice must start the unified scan flow")

-- ── Host with an API key ───────────────────────────────────────────────────
values.api_key = "secret"
values.shelf_books = {
    { book_id = "B1", title = "First", author = "A", cover_url = "https://x/1.jpg" },
    { book_id = "B2", title = "Second", author = "B", cover_url = "https://x/2.jpg" },
    { book_id = "B3", title = "Third", author = "C", cover_url = "https://x/3.jpg" },
    { book_id = "B4", title = "Fourth", author = "D", cover_url = "https://x/4.jpg" },
    { book_id = "B5", title = "Fifth", author = "E", cover_url = "https://x/5.jpg" },
}
Bridge.resetShelf()
widget = Shelf.build(WIDTH, ctx)
assert(widget ~= nil)
assert(Bridge.shelfState().status == "ready")
assert(cover_downloads >= 1, "missing covers must be queued for download")

handlers = collectHandlers(widget, "onTapWereadBook", nil, 0, {})
assert(#handlers == 4, "the default row shows four books, got " .. #handlers)
handlers[1].fn()
assert(calls.details and calls.details.book_id == "B1")

-- An unchanged cache must not ask for a rebuild.
assert(Shelf.onResume(widget, ctx) == false)
-- A changed cache must. (The cache is fresh, so no refetch overwrites it.)
local first_book = Bridge.shelfState().books[1]
first_book.cover_path = "/tmp/cover.jpg"
assert(Shelf.onResume(widget, ctx) == "rebuild")
first_book.cover_path = nil
assert(Shelf.onResume(widget, ctx) == false)

-- ── Shelf settings menu ────────────────────────────────────────────────────
local refreshed = 0
local items = Shelf.getMenuItems{
    pfx = "simpleui_hs_",
    _ = function(text) return text end,
    refresh = function() refreshed = refreshed + 1 end,
}
assert(type(items) == "table" and #items >= 3)
local count_menu
for _, item in ipairs(items) do
    if item.sub_item_table then count_menu = item.sub_item_table end
end
assert(count_menu and #count_menu == 8, "the row size picker offers 1..8")
assert(Shelf.getSummary("weread_shelf", "simpleui_hs_"):find("4", 1, true))
count_menu[6].callback()
assert(Shelf.getSummary("weread_shelf", "simpleui_hs_"):find("6", 1, true))
assert(refreshed >= 1)

-- The row size is honoured by the next build.
widget = Shelf.build(WIDTH, ctx)
handlers = collectHandlers(widget, "onTapWereadBook", nil, 0, {})
assert(#handlers == 5, "five books fit once the row size is raised, got " .. #handlers)

-- ── Status module ──────────────────────────────────────────────────────────
Bridge.resetShelf()
widget = Status.build(WIDTH, ctx)
handlers = collectHandlers(widget, "onTapWereadStatus", nil, 0, {})
assert(#handlers == 3, "three rows without an open document, got " .. #handlers)
assert(Status.onResume(widget) == false)

values.auto_sync = true
assert(Status.onResume(widget) == "rebuild", "a changed setting must rebuild")

-- With a document open the reader row appears and syncs the current book.
local reader_values = {
    api_key = "secret",
    shelf_books = {},
    bindings = { ["/books/x.epub"] = { book_id = "B1", title = "Bound Book" } },
}
local reader_calls = {}
local reader_host = makeHost(reader_values, reader_calls)
reader_host.ui = { document = { file = "/books/x.epub" } }
package.loaded["apps/reader/readerui"] = { instance = { [1] = reader_host } }

widget = Status.build(WIDTH, ctx)
handlers = collectHandlers(widget, "onTapWereadStatus", nil, 0, {})
assert(#handlers == 4, "four rows while reading, got " .. #handlers)
handlers[4].fn()
assert(reader_calls.sync == 1, "the current-book row must trigger a manual sync")

-- The auto-sync row toggles the setting on the reader instance.
handlers[2].fn()
assert(reader_values.auto_sync == true)
handlers[2].fn()
assert(reader_values.auto_sync == false)

package.loaded["apps/filemanager/filemanager"] = nil
package.loaded["apps/reader/readerui"] = nil
restore()
print("simpleui_modules_spec: OK")
