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
local payload = Report.build(context, position)

assert(payload.pr == 42)
assert(payload.c ~= nil and payload.b ~= nil)
assert(payload.rt == 0)
assert(payload.ci == 1)
assert(payload.co == 69)
assert(payload.sm == "existing cloud summa")
assert(type(payload.sg) == "string" and #payload.sg == 64)
assert(enter.rt == nil, "enter payload must not contain reading duration")
assert(enter.pr == 42 and enter.ci == 1 and enter.co == 69)
assert(type(enter.s) == "string" and enter.s ~= "")
print("report_spec: OK")
