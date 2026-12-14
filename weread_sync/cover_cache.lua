-- Downloads official WeRead shelf cover thumbnails into KOReader's cache.
-- Cover requests are unauthenticated and run in a subprocess so slow networks
-- never block the reader UI. Invalid or oversized images are discarded.
local CoverCache = {}

local MAX_IMAGE_BYTES = 2 * 1024 * 1024
local TIMEOUT_SECONDS = 7
local EXTENSIONS = { "jpg", "png", "webp", "gif" }

local function safe_id(book_id)
    local value = tostring(book_id or "")
    if value == "" or not value:match("^[%w_-]+$") then return nil end
    return value
end

local function path_for(cache_dir, book_id, extension)
    local id = safe_id(book_id)
    if not id then return nil end
    return cache_dir .. "/" .. id .. "." .. extension
end

local function exists(path)
    local file = io.open(path, "rb")
    if not file then return false end
    file:close()
    return true
end

function CoverCache:getCachedPath(book_id)
    local DataStorage = require("datastorage")
    local cache_dir = DataStorage:getDataDir() .. "/cache/weread_covers"
    for _, extension in ipairs(EXTENSIONS) do
        local path = path_for(cache_dir, book_id, extension)
        if path and exists(path) then return path end
    end
end

local function image_extension(data)
    if data:sub(1, 3) == "\255\216\255" then return "jpg" end
    if data:sub(1, 8) == "\137PNG\r\n\26\n" then return "png" end
    if data:sub(1, 4) == "GIF8" then return "gif" end
    if data:sub(1, 4) == "RIFF" and data:sub(9, 12) == "WEBP" then return "webp" end
end

local function download_one(http, socketutil, cache_dir, book_id, url)
    if type(url) ~= "string" or not url:match("^https://") then return nil end
    local response, size = {}, 0
    local function sink(chunk)
        if not chunk then return 1 end
        size = size + #chunk
        if size > MAX_IMAGE_BYTES then return nil, "cover_too_large" end
        response[#response + 1] = chunk
        return 1
    end

    socketutil:set_timeout(TIMEOUT_SECONDS, TIMEOUT_SECONDS)
    local ok, success, code = pcall(http.request, {
        url = url,
        method = "GET",
        headers = {
            ["Accept"] = "image/avif,image/webp,image/apng,image/*,*/*;q=0.8",
            ["User-Agent"] = "KOReader-WeReadSync/0.1",
        },
        sink = sink,
        redirect = false,
    })
    socketutil:reset_timeout()
    local status = tonumber(code)
    if not ok or not success or not status or status < 200 or status >= 300 then
        return nil
    end

    local data = table.concat(response)
    local extension = image_extension(data)
    if not extension then return nil end
    local path = path_for(cache_dir, book_id, extension)
    if not path then return nil end

    local temporary = path .. ".tmp"
    local file = io.open(temporary, "wb")
    if not file then return nil end
    local write_ok = file:write(data)
    file:close()
    if not write_ok then
        os.remove(temporary)
        return nil
    end
    local rename_ok = os.rename(temporary, path)
    if not rename_ok then
        os.remove(temporary)
        return nil
    end
    return extension
end

-- records: ordered list of { book_id = string, cover_url = string }.
-- callback receives a map of book_id -> local image path. Missing covers and
-- network failures are non-fatal and simply do not appear in the map.
function CoverCache:downloadAsync(records, callback)
    local DataStorage = require("datastorage")
    local FFIUtil = require("ffi/util")
    local UIManager = require("ui/uimanager")
    local cache_dir = DataStorage:getDataDir() .. "/cache/weread_covers"
    local work, seen = {}, {}

    for _, record in ipairs(records or {}) do
        local id = safe_id(record.book_id)
        if id and not seen[id] and not self:getCachedPath(record.book_id)
            and type(record.cover_url) == "string" and record.cover_url:match("^https://") then
            seen[id] = true
            work[#work + 1] = {
                book_id = tostring(record.book_id),
                cover_url = record.cover_url,
            }
        end
    end
    if #work == 0 then callback({}); return end

    local pid, read_fd = FFIUtil.runInSubProcess(function(_, write_fd)
        local packet = {}
        local ok = pcall(function()
            local http = require("socket.http")
            local socketutil = require("socketutil")
            local util = require("util")
            assert(util.makePath(cache_dir))
            for index, record in ipairs(work) do
                local extension = download_one(http, socketutil, cache_dir,
                    record.book_id, record.cover_url)
                if extension then packet[#packet + 1] = index .. "\t" .. extension end
            end
        end)
        if not ok then packet = {} end
        FFIUtil.writeToFD(write_fd, table.concat(packet, "\n"), true)
    end, true)

    if not pid then callback({}); return nil end
    UIManager:preventStandby()
    local function poll()
        if not FFIUtil.isSubProcessDone(pid) then
            UIManager:scheduleIn(0.15, poll)
            return
        end
        UIManager:allowStandby()
        local raw = FFIUtil.readAllFromFD(read_fd) or ""
        local paths = {}
        for index, extension in raw:gmatch("(%d+)\t([%a]+)") do
            local record = work[tonumber(index)]
            local path = record and path_for(cache_dir, record.book_id, extension)
            if path then paths[record.book_id] = path end
        end
        callback(paths)
    end
    UIManager:scheduleIn(0.15, poll)
    return pid
end

return CoverCache
