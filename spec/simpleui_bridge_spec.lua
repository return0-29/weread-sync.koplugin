-- Bridge spec: SimpleUI probing, registration, host resolution and the
-- asynchronous shelf state machine. Everything SimpleUI-side is stubbed.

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

local scheduled = {}
local notifications = {}

stub("logger", function()
    return { warn = function() end, err = function() end, dbg = function() end }
end)
stub("gettext", function() return function(text) return text end end)
stub("ui/uimanager", function()
    return {
        scheduleIn = function(_, delay, fn) scheduled[#scheduled + 1] = { delay = delay, fn = fn } end,
        show = function() end,
    }
end)
stub("ui/widget/infomessage", function()
    return { new = function(_, opts) return opts end }
end)

-- ── Scenario 1: SimpleUI not installed ─────────────────────────────────────
local Bridge = require("weread_sync/simpleui_bridge")
assert(Bridge.isAvailable() == false)
assert(Bridge.setup(1) == false)
assert(#scheduled == 1, "a retry must be scheduled when SimpleUI is missing")
assert(scheduled[1].delay == 0.5)

-- Running the retry still must not raise, and must schedule the next attempt.
scheduled[1].fn()
assert(#scheduled == 2)
assert(scheduled[2].delay == 1.5)

-- ── Scenario 2: SimpleUI present ───────────────────────────────────────────
local qa_by_id, qa_order = {}, {}
local modules_registered = {}
local refresh_calls = 0
local settings_values = {}

local QA = {
    register = function(descriptor)
        assert(type(descriptor.id) == "string" and descriptor.id ~= "")
        assert(type(descriptor.execute) == "function")
        assert(descriptor.kind == "dialog" or descriptor.kind == "toggle"
            or descriptor.kind == "navigate")
        assert(type(descriptor.label) == "string" and descriptor.label ~= "")
        assert(type(descriptor.icon) == "string" and descriptor.icon ~= "")
        if not qa_by_id[descriptor.id] then qa_order[#qa_order + 1] = descriptor.id end
        qa_by_id[descriptor.id] = descriptor
    end,
}
local Registry = {
    register = function(mod)
        assert(type(mod.id) == "string" and mod.id ~= "")
        modules_registered[mod.id] = mod
    end,
}
local Engine = {
    refreshAllLiveImmediate = function(keep_cache)
        assert(keep_cache == false, "module registration must drop the screen cache")
        refresh_calls = refresh_calls + 1
    end,
}
local Store = {
    readSetting = function(_, key) return settings_values[key] end,
    saveSetting = function(_, key, value) settings_values[key] = value end,
}
local Core = {
    Notify = { toast = function(text) notifications[#notifications + 1] = text end },
    makeColoredText = function(opts) return opts end,
    PAD = 14,
}

stub("modules/moduleregistry", function() return Registry end)
stub("features/sui_quickactions", function() return QA end)
stub("engines/sui_screen_engine", function() return Engine end)
stub("infra/sui_store", function() return Store end)
stub("infra/sui_core", function() return Core end)
stub("infra/sui_config", function()
    return { invalidateTabsCache = function() end, getModuleScale = function() return 1 end }
end)
stub("weread_sync/simpleui_module_shelf", function() return { id = "weread_shelf" } end)
stub("weread_sync/simpleui_module_status", function() return { id = "weread_status" } end)
stub("weread_sync/shelf_books", function()
    return {
        prepare = function(books) return books end,
        refreshCoverPaths = function(books) return books end,
        missingCoverRecords = function() return {} end,
    }
end)
stub("weread_sync/cover_cache", function()
    return { downloadAsync = function(_, _, callback) callback({}) end }
end)

package.loaded["weread_sync/simpleui_bridge"] = nil
Bridge = require("weread_sync/simpleui_bridge")

assert(Bridge.isAvailable() == true)
assert(Bridge.setup(1) == true)

-- All menu actions are exposed as quick actions.
local expected_ids = {
    "weread_shelf", "weread_sync_upload", "weread_sync_download",
    "weread_auto_sync", "weread_api_key",
    "weread_qr_login", "weread_web_status", "weread_unbind",
    "weread_local_progress",
}
for _, id in ipairs(expected_ids) do
    assert(qa_by_id[id], "missing quick action: " .. id)
end
assert(#qa_order == #expected_ids)
assert(modules_registered["weread_shelf"] and modules_registered["weread_status"])
assert(refresh_calls >= 1, "live screens must be refreshed after registering")

-- Re-registering is idempotent (QA.register replaces by id).
assert(Bridge.setup(1) == true)
assert(#qa_order == #expected_ids)

-- ── Host resolution ────────────────────────────────────────────────────────
assert(Bridge.host() == nil)

local calls = {}
local host = {
    settings = {
        get = function(_, key, default)
            if settings_values["host_" .. key] == nil then return default end
            return settings_values["host_" .. key]
        end,
        set = function(_, key, value) settings_values["host_" .. key] = value end,
        getWebCookies = function() return {} end,
    },
    api = {
        getShelfAsync = function(_, callback)
            calls.shelf = (calls.shelf or 0) + 1
            callback({ books = { { book_id = "B1", title = "A" }, { book_id = "B2", title = "B" } } })
        end,
    },
    auto_sync = { setEnabled = function() end },
    showBookShelf = function() calls.shelf_menu = (calls.shelf_menu or 0) + 1 end,
    showBookDetails = function() end,
    syncCurrentBook = function() calls.sync = (calls.sync or 0) + 1 end,
    syncDirection = function(_, direction)
        calls["sync_" .. tostring(direction)] =
            (calls["sync_" .. tostring(direction)] or 0) + 1
    end,
    configureApiKey = function() calls.api_key = (calls.api_key or 0) + 1 end,
    connectWeRead = function() calls.connect = (calls.connect or 0) + 1 end,
    showWebSessionStatus = function() end,
    showLocalProgress = function() end,
    unbindCurrentBook = function() end,
    showInfo = function() end,
    onReaderReady = function() end,
}
local fm = { [1] = host }
package.loaded["apps/filemanager/filemanager"] = { instance = fm }

assert(Bridge.host{ prefer = "fm" } == host)
assert(Bridge.host() == host)
-- No ReaderUI instance, so nothing that needs an open document is available.
assert(Bridge.readerHost() == nil)

-- ── Quick action execution ─────────────────────────────────────────────────
qa_by_id["weread_shelf"].execute({})
assert(calls.shelf_menu == 1)
qa_by_id["weread_api_key"].execute({})
assert(calls.api_key == 1)
qa_by_id["weread_qr_login"].execute({})
assert(calls.connect == 1, "the scan action must route through the unified connectWeRead entry")

-- Actions that need a document report the reason instead of raising.
local before = #notifications
assert(qa_by_id["weread_sync_upload"].label == "sync：本地→云端")
assert(qa_by_id["weread_sync_download"].label == "sync：云端→本地")
qa_by_id["weread_sync_upload"].execute({})
assert(calls.sync_upload == nil)
assert(#notifications == before + 1)
assert(notifications[#notifications]:find("no_open_document", 1, true))

-- The auto-sync state hook dims the action while there is no reader.
assert(qa_by_id["weread_auto_sync"].is_active("weread_auto_sync") == false)

-- ── Shelf state machine ────────────────────────────────────────────────────
Bridge.resetShelf()
Bridge.ensureShelf(false)
assert(Bridge.shelfState().status == "no_api_key")

settings_values["host_api_key"] = "secret"
Bridge.ensureShelf(true)
local state = Bridge.shelfState()
assert(state.status == "ready")
assert(#state.books == 2)
assert(state.loading == false)
assert(calls.shelf == 1)

-- A fresh cache is reused instead of hitting the Gateway again.
Bridge.ensureShelf(false)
assert(calls.shelf == 1)

-- A forced refresh bypasses the TTL.
Bridge.ensureShelf(true)
assert(calls.shelf == 2)

-- A failing Gateway surfaces as an error state, not an exception.
host.api.getShelfAsync = function(_, callback) callback(nil, "network_error") end
Bridge.ensureShelf(true)
assert(Bridge.shelfState().status == "error")
assert(Bridge.shelfState().error == "network_error")

-- A Gateway that throws synchronously is caught too.
host.api.getShelfAsync = function() error("boom") end
Bridge.ensureShelf(true)
assert(Bridge.shelfState().status == "error")
assert(Bridge.shelfState().loading == false)

-- An empty shelf is reported as empty rather than as an error.
host.api.getShelfAsync = function(_, callback) callback({ books = {} }) end
Bridge.ensureShelf(true)
assert(Bridge.shelfState().status == "empty")

-- ── Settings fallback ──────────────────────────────────────────────────────
assert(Bridge.readSetting("missing_key", "fallback") == "fallback")
Bridge.saveSetting("some_key", 7)
assert(Bridge.readSetting("some_key", nil) == 7)

package.loaded["apps/filemanager/filemanager"] = nil
restore()
print("simpleui_bridge_spec: OK")
