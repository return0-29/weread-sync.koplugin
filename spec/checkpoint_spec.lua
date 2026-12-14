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

print("checkpoint_spec: OK")
