local Protocol = require("weread_sync/protocol")

local payload = Protocol.make_read_payload({
    book_id = "123456",
    chapter_uid = "0",
    chapter_idx = 0,
    chapter_offset = 0,
    progress = 25,
    summary = "测试",
    elapsed_seconds = 754,
    now = 1700000000,
    ts = 1700000000000,
    rn = 1,
    token = "test-token",
})

assert(payload.rt == 754, "real elapsed reading time must pass through")
assert(payload.pr == 25, "progress should be preserved")
assert(payload.b and payload.c and payload.s, "signed payload fields are required")
assert(payload.sg and #payload.sg == 64, "SHA-256 report signature is required")


local capped = Protocol.make_read_payload({
    book_id = "123456", chapter_uid = "0", chapter_idx = 0,
    chapter_offset = 0, progress = 25, summary = "测试",
    elapsed_seconds = 999999, now = 1700000000,
    ts = 1700000000000, rn = 1, token = "test-token",
})
assert(capped.rt == 4 * 60 * 60, "reading time is capped at 4 hours")

print("protocol_spec: OK")
