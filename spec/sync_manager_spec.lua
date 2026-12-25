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
    function uploader:upload(book_id, position, callback, options)
        self.calls = self.calls + 1
        self.last_book_id = book_id
        self.last_position = position
        self.last_options = options
        callback({ accepted = true, rt = options and options.elapsed_seconds or 0 }, nil)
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

-- Coordinate mapping that disagrees with a maintained gateway percent
-- (chapterOffset is a source offset, not words) loses to the gateway
-- percent when no summary anchor is available.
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
assert(mapped_snapshot.cloud_position_source == "whole_book_percent")
assert(math.abs(mapped_snapshot.cloud_mapped_percent - 35) < 0.000001)
assert(math.abs(mapped_snapshot.cloud_fraction - 0.50) < 0.000001)
assert(math.abs(mapped_snapshot.delta - 7.5) < 0.000001)
local mapped_result
mapped_manager:resolve(mapped_ui, mapped_snapshot, "use_cloud", function(value) mapped_result = value end)
assert(mapped_result and math.abs(mapped_ui.last_event.value - 50) < 0.000001)

-- Choosing local calls the uploader with the same bound book and current position.
local local_result, local_err
assert(manager:resolve(ui, snapshot, "use_local", function(value, err)
    local_result, local_err = value, err
end))
assert(local_result, local_err)
assert(local_result.action == "uploaded" and local_result.rt == 0) -- no timer started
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

-- use_cloud is not vetoed by local drift during slow pagination:
-- cloud wins even if local percent moved after inspect.
ui.page = 90
local drift_result, drift_err
manager:resolve(ui, snapshot, "use_cloud", function(value, err)
    drift_result, drift_err = value, err
end)
assert(drift_result and drift_result.action == "downloaded",
    tostring(drift_err))
ui.page = 85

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


-- Gateway percent 0 with real coordinates + summary: anchor wins, never 0.
local anchor_manager = make_manager({
    percent = 0,
    cloud_progress_available = true,
    chapter_uid = 3,
    chapter_idx = 3,
    chapter_offset = 45089,
    summary = "每张桌子早坐满了人，三三两两，全是青少年的头颅。他们身上穿着",
    chapters = {
        { chapterUid = 1, chapterIdx = 1, wordCount = 1555, title = "牡丹因缘" },
        { chapterUid = 2, chapterIdx = 2, wordCount = 301, title = "第一部 放逐" },
        { chapterUid = 3, chapterIdx = 3, wordCount = 67508, title = "第二部" },
        { chapterUid = 4, chapterIdx = 4, wordCount = 48059, title = "第二部" },
        { chapterUid = 5, chapterIdx = 5, wordCount = 35935, title = "第三部" },
        { chapterUid = 6, chapterIdx = 6, wordCount = 39423, title = "第三部" },
        { chapterUid = 7, chapterIdx = 7, wordCount = 12130, title = "第四部" },
        { chapterUid = 8, chapterIdx = 8, wordCount = 4499, title = "附录" },
    },
})
local anchor_ui = make_ui("D:/books/test.epub", 1, 496)
anchor_ui.document.info = { doc_height = 100000 }
anchor_ui.document.findAllText = function(_, text)
    return { { start = { page = 79, pos = 15432 } } }
end
anchor_ui.document.getPageFromXPointer = function(_, xp) return xp.page end
anchor_ui.document.getPosFromXPointer = function(_, xp) return xp.pos, 0 end
local anchor_snapshot
anchor_manager:inspect(anchor_ui, function(value) anchor_snapshot = value end)
assert(anchor_snapshot.cloud_progress_available == true)
assert(anchor_snapshot.cloud_gateway_reliable == false)
assert(anchor_snapshot.cloud_position_source == "summary_anchor")
assert(math.abs(anchor_snapshot.cloud_mapped_percent - 22.42) < 0.01)
assert(math.abs(anchor_snapshot.cloud_position_percent - 15.432) < 0.000001)
assert(anchor_snapshot.cloud_anchor.page == 79)
local anchor_result
anchor_manager:resolve(anchor_ui, anchor_snapshot, "use_cloud",
    function(value) anchor_result = value end)
assert(anchor_result and anchor_result.action == "downloaded")
assert(anchor_ui.last_event.name == "GotoLink")
assert(anchor_ui.last_event.value.xpointer.page == 79)

-- Gateway 0 without summary: coordinate mapping is used, never 0.
local zero_manager = make_manager({
    percent = 0,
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
local zero_snapshot
zero_manager:inspect(make_ui("D:/books/test.epub", 85, 200),
    function(value) zero_snapshot = value end)
assert(zero_snapshot.cloud_position_source == "chapter_coordinates")
assert(math.abs(zero_snapshot.cloud_position_percent - 35) < 0.000001)

-- Gateway 0 with no coordinates at all is treated as no cloud record.
local empty_manager = make_manager({
    percent = 0, cloud_progress_available = true, chapters = {},
})
local empty_snapshot
empty_manager:inspect(make_ui("D:/books/test.epub", 85, 200),
    function(value) empty_snapshot = value end)
assert(empty_snapshot.status == "cloud_missing")
assert(empty_snapshot.cloud_progress_available == false)

-- Real elapsed reading time flows to the uploader and resets after upload.
local clock = 1000000
local timed_manager, _, timed_uploader = make_manager(cloud)
timed_manager.now = function() return clock end
timed_manager:noteReaderReady("D:/books/test.epub")
clock = clock + 754
local timed_ui = make_ui("D:/books/test.epub", 85, 200)
local timed_snapshot
timed_manager:inspect(timed_ui, function(value) timed_snapshot = value end)
local timed_result
timed_manager:resolve(timed_ui, timed_snapshot, "use_local",
    function(value) timed_result = value end)
assert(timed_result and timed_result.rt == 754)
assert(timed_uploader.last_options.elapsed_seconds == 754)
assert(timed_uploader.last_position.elapsed_seconds == 754)
clock = clock + 60
assert(timed_manager:elapsedReadingSeconds("D:/books/test.epub") == 60)
clock = clock + 999999
assert(timed_manager:elapsedReadingSeconds("D:/books/test.epub") == 4 * 60 * 60)

print("sync_manager_spec: OK")
