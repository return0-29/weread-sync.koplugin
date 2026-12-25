local Checkpoint = require("weread_sync/checkpoint")

local position = {
    file_path = "D:/books/test.epub",
    fraction = 0.725,
    percent = 72.5,
    current_page = 145,
    total_pages = 200,
}
local binding = { book_id = "BOOK-1" }
local identity = { size = 4096, quick_sha256 = "quick-hash" }
local record, err = Checkpoint.create(position, binding, identity)
assert(record, err)
assert(record.book_id == "BOOK-1")
assert(record.fraction == 0.725 and record.percent == 72.5)
assert(record.file_size == 4096 and record.file_quick_sha256 == "quick-hash")

local valid, match_err = Checkpoint.matches(record, position.file_path, binding, identity)
assert(valid, match_err)
assert(not Checkpoint.matches(record, "D:/books/other.epub", binding, identity))
assert(not Checkpoint.matches(record, position.file_path, { book_id = "BOOK-2" }, identity))
assert(not Checkpoint.matches(record, position.file_path, binding, {
    size = 4096, quick_sha256 = "changed-hash",
}))
assert(not Checkpoint.matches(record, position.file_path, binding, {
    size = 8192, quick_sha256 = "quick-hash",
}))

assert(Checkpoint.needsRestore(record, { percent = 70 }))
assert(not Checkpoint.needsRestore(record, { percent = 72.495 }))
assert(not Checkpoint.needsRestore(record, { percent = 72.5 }))
assert(not Checkpoint.needsRestore(record, nil))
assert(Checkpoint.create(position, binding, nil) == nil)
assert(Checkpoint.create({ file_path = "", fraction = 0.5, percent = 50 }, binding, identity) == nil)

-- Regression (v1.3.3): brief local open at book start (0.20%) then reopen
-- at 0.51% must not prompt; explicit cloud pull wins unconditionally.
local brief = { percent = 0.20, current_page = 1, total_pages = 496 }
local reopened = { percent = 0.51, current_page = 3, total_pages = 496 }
assert(not Checkpoint.shouldPrompt(brief, reopened))
assert(Checkpoint.decide(brief, reopened) == "clear_silent")
assert(Checkpoint.decide(brief, reopened,
    { explicit_cloud_pull = true }) == "suppress_pull")

-- Explicit pull suppresses even a large checkpoint (cloud 17% case and
-- beyond): no prompt, no blocking, regardless of difference size.
local large = { percent = 50, current_page = 248, total_pages = 496 }
assert(Checkpoint.shouldPrompt(large, reopened))
assert(Checkpoint.decide(large, reopened,
    { explicit_cloud_pull = true }) == "suppress_pull")
assert(Checkpoint.decide(large, reopened,
    { suppress_checkpoint = true }) == "suppress_pull")
assert(Checkpoint.decide(large, reopened) == "prompt")

-- Threshold boundaries: >2 points or >5 pages prompts; at/below does not.
assert(not Checkpoint.shouldPrompt(
    { percent = 10, current_page = 50 }, { percent = 12, current_page = 55 }))
assert(Checkpoint.shouldPrompt(
    { percent = 10, current_page = 50 }, { percent = 12.01, current_page = 55 }))
assert(Checkpoint.shouldPrompt(
    { percent = 10, current_page = 50 }, { percent = 11, current_page = 56 }))
assert(not Checkpoint.needsRestore(brief, reopened))
assert(Checkpoint.needsRestore(large, reopened))

-- Source-level regression: both explicit-pull entry points in main.lua
-- must pass suppress_checkpoint, and the old 0.01 tolerance is gone.
local main_file = assert(io.open("main.lua", "r"))
local main_src = main_file:read("*a")
main_file:close()
local _, suppress_count = main_src:gsub("suppress_checkpoint = true", "")
assert(suppress_count >= 2, "explicit pull paths must suppress checkpoint")
assert(not main_src:find("needsRestore%(pending, current, 0%.01%)"),
    "trivial-drift tolerance must not return")

-- Close-book design: latest progress silently uploads when bound,
-- online and logged in; otherwise queue offline with checkpoint as
-- fallback only. Unbound books do nothing.
assert(Checkpoint.closeAction({ bound = true, online = true,
    logged_in = true }) == "silent_upload")
assert(Checkpoint.closeAction({ bound = true, online = false,
    logged_in = true }) == "queue_offline")
assert(Checkpoint.closeAction({ bound = true, online = true,
    logged_in = false }) == "queue_offline")
assert(Checkpoint.closeAction({ bound = false, online = true,
    logged_in = true }) == "none")
assert(Checkpoint.closeAction(nil) == "none")
-- Source regression: close upload is silent (no prompt dialog) and the
-- checkpoint is refreshed on every close, not kept stale.
assert(main_src:find("silentUploadOnClose", 1, true))
assert(not main_src:find("promptUploadOnClose", 1, true))
assert(not main_src:find("not self.settings:getPendingCheckpoint(path)", 1, true),
    "stale checkpoint must be overwritten on close")

-- Fallback acceptance: genuine conflict on normal open presents
-- local vs cloud; checkpoint wording alone must not appear.
assert(main_src:find("本地进度：%.2f%%", 1, true))
assert(main_src:find("云端进度：%.2f%%", 1, true))
assert(main_src:find("使用云端进度", 1, true))
assert(main_src:find("使用本地进度", 1, true))
assert(main_src:find("checkpoint_deferred", 1, true))
assert(not main_src:find("发现上次关闭书籍时保存的进度", 1, true))

-- explicit pull auto-resolves use_cloud without a choice dialog
assert(main_src:find('options.explicit_cloud_pull and snapshot.cloud_progress_available', 1, true))
assert(main_src:find('"use_cloud"', 1, true))
print("checkpoint_spec: OK")
