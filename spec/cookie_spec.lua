local Cookie = require("weread_sync/cookie")

local existing = {
    wr_skey = "old-token",
    wr_vid = "old-vid",
    unrelated = "must-not-leak",
}
local updated = Cookie.mergeSetCookie(existing,
    "wr_skey=renewedToken123; Path=/; HttpOnly")
assert(updated.wr_skey == "renewedToken123")
assert(updated.wr_vid == "old-vid")
assert(updated.unrelated == "must-not-leak")

local multi = Cookie.mergeSetCookie(updated, {
    "wr_rt=refreshToken456; Path=/",
    "ptcz=trackingValue; Path=/",
})
assert(multi.wr_rt == "refreshToken456")
assert(multi.ptcz == "trackingValue")
assert(Cookie.hasLogin(multi))
assert(Cookie.toHeader(multi):find("wr_skey=renewedToken123", 1, true))

local deleted = Cookie.mergeSetCookie(multi, "wr_skey=; Max-Age=0")
assert(deleted.wr_skey == nil)
assert(Cookie.hasLogin(deleted) == false)

print("cookie_spec: OK")
