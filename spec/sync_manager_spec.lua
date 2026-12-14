local test_identity = {
    fromFile = function() return { size = 100, sha256 = "full-hash", quick_sha256 = "quick-hash" } end,
    quickFromFile = function() return { size = 100, quick_sha256 = "quick-hash" } end,
    matches = function(expected, actual)
        if tonumber(expected.size) ~= tonumber(actual.size) then return false end
        if expected.quick_sha256 and actual.quick_sha256 then
            return expected.quick_sha256 == actual.quick_sha256
        end
        return expected.sha256 == actual.sha256
    end,
}
local SyncManager = require("weread_sync/sync_manager")

package.preload["ui/event"] = function()
    return {
        new = function(_, name, value)
            return { name = name, value = value }
        end,
    }
end

local function make_ui(path, page, total_pages)
    local ui = {
        page = page,
        document = {
            file = path,
            getPageCount = function() return total_pages end,
        },
    }
    function ui:getCurrentPage() return self.page end
    function ui:handleEvent(event) self.last_event = event end
    return ui
end

local function make_manager(cloud_context)
    local settings = { binding = { book_id = "BOOK-1", title = "Test Book" } }
    function settings:getBookBinding(path)
        if path == "D:/books/test.epub" then return self.binding end
        return nil
    end
    local reader_context = {
        fetchCloud = function(_, book_id, callback)
            assert(book_id == "BOOK-1")
            callback(cloud_context)
        end,
    }
    local uploader = { calls = 0 }
    function uploader:upload(book_id, position, callback)
        self.calls = self.calls + 1
        self.last_book_id = book_id
        self.last_position = position
        callback({ accepted = true, rt = 0 }, nil)
        return true
    end
    return SyncManager:new(settings, reader_context, uploader, { tolerance = 0.5, identity = test_identity }),
        settings, uploader
end

local cloud = {
    percent = 50,
    cloud_progress_available = true,
    chapter_uid = 102,
}
local manager, settings, uploader = make_manager(cloud)
local ui = make_ui("D:/books/test.epub", 85, 200) -- 42.5%
local snapshot, inspect_err
manager:inspect(ui, function(value, err)
    snapshot, inspect_err = value, err
end)
assert(snapshot, inspect_err)
assert(snapshot.status == "conflict")
assert(snapshot.local_position.percent == 42.5)
assert(snapshot.cloud_percent == 50)
assert(snapshot.delta == 7.5)

-- Choosing cloud jumps by whole-book percentage.
local cloud_result, cloud_err
assert(manager:resolve(ui, snapshot, "use_cloud", function(value, err)
    cloud_result, cloud_err = value, err
end))
assert(cloud_result, cloud_err)
assert(cloud_result.action == "downloaded" and cloud_result.percent == 50)
assert(ui.last_event.name == "GotoPercent" and ui.last_event.value == 50)
assert(uploader.calls == 0)

-- When chapter coordinates are available, cloud download uses them instead
-- of the rounded whole-book percentage.
local mapped_manager = make_manager({
    percent = 50,
    cloud_progress_available = true,
    chapter_uid = 12,
    chapter_idx = 1,
    chapter_offset = 75,
    chapters = {
        { chapterUid = 11, chapterIdx = 0, wordCount = 100, title = "Chapter 1" },
        { chapterUid = 12, chapterIdx = 1, wordCount = 300, title = "Chapter 2" },
        { chapterUid = 13, chapterIdx = 2, wordCount = 100, title = "Chapter 3" },
    },
})
local mapped_ui = make_ui("D:/books/test.epub", 85, 200)
local mapped_snapshot
mapped_manager:inspect(mapped_ui, function(value) mapped_snapshot = value end)
assert(mapped_snapshot.cloud_position_source == "chapter_coordinates")
assert(math.abs(mapped_snapshot.cloud_fraction - 0.35) < 0.000001)
assert(math.abs(mapped_snapshot.cloud_position_percent - 35) < 0.000001)
assert(math.abs(mapped_snapshot.delta - (-7.5)) < 0.000001)
local mapped_result
mapped_manager:resolve(mapped_ui, mapped_snapshot, "use_cloud", function(value) mapped_result = value end)
assert(mapped_result and math.abs(mapped_ui.last_event.value - 35) < 0.000001)

-- Choosing local calls the uploader with the same bound book and current position.
local local_result, local_err
assert(manager:resolve(ui, snapshot, "use_local", function(value, err)
    local_result, local_err = value, err
end))
assert(local_result, local_err)
assert(local_result.action == "uploaded" and local_result.rt == 0)
assert(uploader.calls == 1 and uploader.last_book_id == "BOOK-1")
assert(uploader.last_position.percent == 42.5)

-- A changed file identity is rejected before any cloud request.
settings.binding = { book_id = "BOOK-1", file_size = 100, file_quick_sha256 = "original" }
local changed_identity = {
    fromFile = function() return { size = 100, sha256 = "other", quick_sha256 = "other" } end,
    quickFromFile = function() return { size = 100, quick_sha256 = "other" } end,
    matches = test_identity.matches,
}
local changed_manager = SyncManager:new(settings, {
    fetchCloud = function() error("must not fetch cloud for changed file") end,
}, uploader, { identity = changed_identity })
local changed_file_snapshot
changed_manager:inspect(ui, function(value) changed_file_snapshot = value end)
assert(changed_file_snapshot.status == "file_changed")

-- Close positions inside the configured threshold are classified as same.
local same_manager = make_manager({
    percent = 43,
    cloud_progress_available = true,
})
local same_snapshot
same_manager:inspect(ui, function(value) same_snapshot = value end)
assert(same_snapshot.status == "same" and math.abs(same_snapshot.delta - 0.5) < 0.001)

-- No cloud record is explicit and cannot be selected as a download target.
local no_cloud_manager, _, no_cloud_uploader = make_manager({
    percent = nil,
    cloud_progress_available = false,
})
local no_cloud_snapshot
no_cloud_manager:inspect(ui, function(value) no_cloud_snapshot = value end)
assert(no_cloud_snapshot.status == "cloud_missing")
local unavailable_result, unavailable_err
assert(no_cloud_manager:resolve(ui, no_cloud_snapshot, "use_cloud", function(value, err)
    unavailable_result, unavailable_err = value, err
end) == false)
assert(unavailable_result == nil and unavailable_err == "cloud_progress_unavailable")
assert(no_cloud_uploader.calls == 0)

-- A document change or page movement after inspection invalidates the snapshot.
local changed_ui = make_ui("D:/books/other.epub", 85, 200)
local changed_result, changed_err
assert(manager:resolve(changed_ui, snapshot, "use_local", function(value, err)
    changed_result, changed_err = value, err
end) == false)
assert(changed_result == nil and changed_err == "document_changed")

ui.page = 90
local stale_result, stale_err
assert(manager:resolve(ui, snapshot, "use_local", function(value, err)
    stale_result, stale_err = value, err
end) == false)
assert(stale_result == nil and stale_err == "local_position_changed")
ui.page = 85

-- A changed book binding invalidates the old snapshot.
settings.binding = { book_id = "BOOK-2" }
local binding_result, binding_err
assert(manager:resolve(ui, snapshot, "use_local", function(value, err)
    binding_result, binding_err = value, err
end) == false)
assert(binding_result == nil and binding_err == "book_binding_changed")
settings.binding = { book_id = "BOOK-1" }

-- Cancel is a no-op and unbound documents are not sent to the Gateway.
local cancel_result
manager:resolve(ui, snapshot, "cancel", function(value) cancel_result = value end)
assert(cancel_result.action == "cancelled")

local unbound_manager, _, unbound_uploader = make_manager(cloud)
local unbound_ui = make_ui("D:/books/unbound.epub", 20, 100)
local unbound_snapshot
unbound_manager:inspect(unbound_ui, function(value) unbound_snapshot = value end)
assert(unbound_snapshot.status == "unbound")
assert(unbound_uploader.calls == 0)

-- Only one cloud inspection may run per manager instance.
local pending_callback
local pending_context = {
    fetchCloud = function(_, _, callback) pending_callback = callback end,
}
local pending_manager = SyncManager:new(settings, pending_context, uploader, { identity = test_identity })
local pending_snapshot
pending_manager:inspect(ui, function(value) pending_snapshot = value end)
assert(pending_manager.busy == true)
local second_snapshot, second_err
assert(pending_manager:inspect(ui, function(value, err)
    second_snapshot, second_err = value, err
end) == false)
assert(second_snapshot == nil and second_err == "sync_inspection_busy")
pending_callback(cloud)
assert(pending_snapshot and pending_manager.busy == false)

-- Synchronous exceptions from the Gateway adapter do not leave the manager busy.
local throwing_context = {
    fetchCloud = function() error("gateway worker exploded") end,
}
local throwing_manager = SyncManager:new(settings, throwing_context, uploader, { identity = test_identity })
local thrown_snapshot, thrown_err
throwing_manager:inspect(ui, function(value, err)
    thrown_snapshot, thrown_err = value, err
end)
assert(thrown_snapshot == nil)
assert(thrown_err:find("cloud_progress_fetch_exception", 1, true))
assert(throwing_manager.busy == false)

-- A synchronous upload exception is surfaced to the caller.
local throwing_uploader = { upload = function() error("upload exploded") end }
local throwing_upload_manager = SyncManager:new(settings, {}, throwing_uploader, { identity = test_identity })
local thrown_upload_result, thrown_upload_err
throwing_upload_manager:resolve(ui, snapshot, "use_local", function(value, err)
    thrown_upload_result, thrown_upload_err = value, err
end)
assert(thrown_upload_result == nil)
assert(thrown_upload_err:find("local_upload_exception", 1, true))

print("sync_manager_spec: OK")
