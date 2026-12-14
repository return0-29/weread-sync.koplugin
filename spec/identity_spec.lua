local Identity = require("weread_sync/identity")

-- Fengari's sandbox does not provide io.open; full file I/O is covered by LuaJIT.
if type(io) ~= "table" or type(io.open) ~= "function" then
    assert(Identity.matches(
        { size = 10, quick_sha256 = "same", mtime = 1 },
        { size = 10, quick_sha256 = "same", mtime = 1 }
    ))
    assert(not Identity.matches(
        { size = 10, quick_sha256 = "same" },
        { size = 10, quick_sha256 = "different" }
    ))
    print("identity_spec: OK (file I/O skipped in this runtime)")
    return
end

local path = (package.config:sub(1,1) == "/" and "/mnt/d/weread/test-runtime/identity-fixture.tmp" or "D:/weread/test-runtime/identity-fixture.tmp")
local file = assert(io.open(path, "wb"))
assert(file:write("same book content\n"))
assert(file:close())
local first = assert(Identity.fromFile(path))
assert(first.size == #"same book content\n")
assert(type(first.sha256) == "string" and #first.sha256 == 64)
assert(type(first.quick_sha256) == "string" and #first.quick_sha256 == 64)
assert(Identity.matches(first, assert(Identity.quickFromFile(path))))

file = assert(io.open(path, "wb"))
assert(file:write("changed book content\n"))
assert(file:close())
local second = assert(Identity.quickFromFile(path))
assert(not Identity.matches(first, second))

os.remove(path)
print("identity_spec: OK")
