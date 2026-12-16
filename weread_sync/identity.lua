-- File identity for local books. Full SHA-256 is calculated at bind time.
-- Subsequent sync checks use size, mtime (when LuaFileSystem is available),
-- and a SHA-256 digest of the first/last 64 KiB to avoid hashing the whole book
-- on every manual sync.
local Crypto = require("weread_sync/crypto")
local Identity = {}
local SAMPLE_SIZE = 65536

local function get_mtime(path)
    local ok, lfs = pcall(require, "lfs")
    if ok and lfs and type(lfs.attributes) == "function" then
        local attr = lfs.attributes(path)
        return attr and tonumber(attr.modification) or nil
    end
    return nil
end

function Identity.quickFromFile(path)
    if type(path) ~= "string" or path == "" then return nil, "file_path_required" end
    local file, open_err = io.open(path, "rb")
    if not file then return nil, "file_open_failed: " .. tostring(open_err) end
    local size = file:seek("end")
    if not size then file:close(); return nil, "file_size_unavailable" end
    local first_ok = file:seek("set", 0)
    if not first_ok then file:close(); return nil, "file_seek_failed" end
    local first = file:read(math.min(SAMPLE_SIZE, size)) or ""
    local last = ""
    if size > SAMPLE_SIZE then
        local last_ok = file:seek("set", math.max(0, size - SAMPLE_SIZE))
        if not last_ok then file:close(); return nil, "file_seek_failed" end
        last = file:read(SAMPLE_SIZE) or ""
    end
    file:close()
    local sample = tostring(size) .. ":" .. first .. ":" .. last
    return {
        size = size,
        quick_sha256 = Crypto.sha256_hex(sample),
        mtime = get_mtime(path),
    }
end

function Identity.fromFile(path)
    local quick, quick_err = Identity.quickFromFile(path)
    if not quick then return nil, quick_err end
    local file, open_err = io.open(path, "rb")
    if not file then return nil, "file_open_failed: " .. tostring(open_err) end
    local chunks, total = {}, 0
    while true do
        local chunk = file:read(65536)
        if not chunk then break end
        chunks[#chunks + 1] = chunk
        total = total + #chunk
    end
    file:close()
    if total ~= quick.size then return nil, "file_read_size_mismatch" end
    quick.sha256 = Crypto.sha256_hex(table.concat(chunks))
    return quick
end

-- Async variant of fromFile: runs the full-file SHA-256 in a subprocess so a
-- large book never freezes the UI thread during binding. callback(identity, err).
function Identity.fromFileAsync(path, callback)
    assert(type(callback) == "function", "callback is required")
    local Subprocess = require("weread_sync/subprocess")
    return Subprocess.run(function()
        local identity, identity_err = Identity.fromFile(path)
        if identity then
            return { ok = true, data = identity }
        end
        return { ok = true, error = identity_err or "identity_failed" }
    end, function(packet, err)
        if not packet then
            callback(nil, err or "identity_worker_failed")
        elseif not packet.ok then
            callback(nil, packet.error or "identity_worker_failed")
        elseif packet.error then
            callback(nil, packet.error)
        else
            callback(packet.data, nil)
        end
    end)
end

function Identity.matches(expected, actual)
    if type(expected) ~= "table" or type(actual) ~= "table"
        or tonumber(expected.size) ~= tonumber(actual.size) then
        return false
    end
    if expected.quick_sha256 and actual.quick_sha256 then
        if expected.quick_sha256:lower() ~= actual.quick_sha256:lower() then return false end
        if expected.mtime and actual.mtime and tonumber(expected.mtime) ~= tonumber(actual.mtime) then
            return false
        end
        return true
    end
    return type(expected.sha256) == "string"
        and expected.sha256:lower() == tostring(actual.sha256 or ""):lower()
end

return Identity
