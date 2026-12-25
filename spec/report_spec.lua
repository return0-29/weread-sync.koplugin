local Report = require("weread_sync/report")

local context = {
    book_id = "BOOK",
    psvts = "session",
    pclts = "session-pc",
    token = "token",
    summary = "existing cloud summary",
    chapters = {
        { chapterUid = 101, chapterIdx = 0, wordCount = 100, title = "Chapter 1" },
        { chapterUid = 102, chapterIdx = 1, wordCount = 300, title = "Chapter 2" },
    },
}
local position = {
    fraction = 0.4225,
    percent = 42.25,
}

local enter = Report.buildEnter(context, position)
local payload = Report.build(context, position, 321)

assert(payload.pr == 42)
assert(payload.c ~= nil and payload.b ~= nil)
assert(payload.rt == 321)
assert(payload.ci == 1)
assert(payload.co == 69)
assert(payload.sm == "existing cloud summa")
assert(type(payload.sg) == "string" and #payload.sg == 64)
assert(enter.rt == nil, "enter payload must not contain reading duration")
assert(enter.pr == 42 and enter.ci == 1 and enter.co == 69)
assert(type(enter.s) == "string" and enter.s ~= "")
local from_position = Report.build(context,
    { fraction = 0.4225, percent = 42.25, elapsed_seconds = 999999 })
assert(from_position.rt == 4 * 60 * 60)
-- pr prefers the local whole-book percent over the chapter-mapped
-- fraction (live drift: local 15.52% previously uploaded pr=10).
local drift = Report.build(context, {
    fraction = 0.1552, percent = 15.52,
    chapter_title = "Chapter 2", chapter_fraction = 0.01,
}, 60)
assert(drift.pr == 16, "pr must follow local percent, got " .. tostring(drift.pr))
print("report_spec: OK")

-- co prefers the exact XHTML source offset when the local chapter file
-- size matches the catalog wordCount; otherwise word estimate stands.
local src_payload = Report.build(context, {
    fraction = 0.4225, percent = 42.25,
    source_offset = 45014, source_visible_total = 302,
}, 60)
assert(src_payload.co == 45014, "co must be source offset, got " .. tostring(src_payload.co))
local mismatch = Report.build(context, {
    fraction = 0.4225, percent = 42.25,
    source_offset = 45014, source_visible_total = 9999,
}, 60)
assert(mismatch.co == 69, "size mismatch must fall back to estimate")
