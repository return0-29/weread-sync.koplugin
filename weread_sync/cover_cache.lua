-- Downloads official WeRead shelf cover thumbnails into KOReader's cache.
-- Supports:
--   * Fallback candidate URLs (upgraded t9_ -> original HTTPS -> original HTTP)
--   * Safe 1-2 hop HTTP redirects
--   * Valid image magic/size checks
--   * Local EPUB/PDF embedded cover extraction fallback (cached under the same dir)
local CoverCache = {}

local MAX_IMAGE_BYTES = 2 * 1024 * 1024
local TIMEOUT_SECONDS = 7
local MAX_REDIRECTS = 2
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

local function is_valid_image_file(path)
    local file = io.open(path, "rb")
    if not file then return false end
    local head = file:read(16) or ""
    local size = file:seek("end") or 0
    file:close()
    if size < 32 or #head < 12 then return false end
    if head:sub(1, 3) == "\255\216\255" then return true end
    if head:sub(1, 8) == "\137PNG\r\n\26\n" then return true end
    if head:sub(1, 4) == "GIF8" then return true end
    if head:sub(1, 4) == "RIFF" and head:sub(9, 12) == "WEBP" then return true end
    return false
end

local function get_cache_dir()
    local DataStorage = require("datastorage")
    return DataStorage:getDataDir() .. "/cache/weread_covers"
end

-- Generate a safe cache key for local-only (unlinked) books using file path hash.
function CoverCache.keyForLocalFile(file_path)
    if type(file_path) ~= "string" or file_path == "" then return nil end
    local h = 5381
    for i = 1, #file_path do
        h = (h * 33 + file_path:byte(i)) % 4294967296
    end
    return string.format("local_%08x", h)
end

function CoverCache:getCachedPath(book_id)
    local cache_dir = get_cache_dir()
    for _, extension in ipairs(EXTENSIONS) do
        local path = path_for(cache_dir, book_id, extension)
        if path and is_valid_image_file(path) then return path end
    end
end

local function image_extension(data)
    if #data < 32 then return nil end
    if data:sub(1, 3) == "\255\216\255" then return "jpg" end
    if data:sub(1, 8) == "\137PNG\r\n\26\n" then return "png" end
    if data:sub(1, 4) == "GIF8" then return "gif" end
    if data:sub(1, 4) == "RIFF" and data:sub(9, 12) == "WEBP" then return "webp" end
end

local function resolve_redirect_url(base_url, location)
    if type(location) ~= "string" or location == "" then return nil end
    location = location:gsub("^%s+", ""):gsub("%s+$", "")
    if location:match("^https?://") then return location end
    if location:sub(1, 2) == "//" then
        local scheme = base_url:match("^(https?):") or "https"
        return scheme .. ":" .. location
    end
    local origin = base_url:match("^(https?://[^/]+)")
    if not origin then return nil end
    if location:sub(1, 1) == "/" then
        return origin .. location
    end
    local dir = base_url:match("^(https?://.*/)") or (origin .. "/")
    return dir .. location
end

local function get_header(headers, name)
    if type(headers) ~= "table" then return nil end
    local target = name:lower()
    for k, v in pairs(headers) do
        if type(k) == "string" and k:lower() == target then
            return v
        end
    end
end

local function build_url_candidates(cover_url, raw_cover_url)
    local list, seen = {}, {}
    local function add(u)
        if type(u) ~= "string" then return end
        u = u:gsub("^%s+", ""):gsub("%s+$", "")
        if u == "" or not u:match("^https?://") then return end
        if not seen[u] then
            seen[u] = true
            list[#list + 1] = u
        end
    end
    add(cover_url)
    if type(raw_cover_url) == "string" and raw_cover_url ~= "" then
        if raw_cover_url:match("^http://") then
            add(raw_cover_url:gsub("^http://", "https://"))
        end
        add(raw_cover_url)
    end
    return list
end

local function fetch_url(http, socketutil, url, hops)
    hops = hops or 0
    if hops > MAX_REDIRECTS then return nil end
    if type(url) ~= "string" or not url:match("^https?://") then return nil end

    local response, size = {}, 0
    local function sink(chunk)
        if not chunk then return 1 end
        size = size + #chunk
        if size > MAX_IMAGE_BYTES then return nil, "cover_too_large" end
        response[#response + 1] = chunk
        return 1
    end

    local HttpUtil = require("weread_sync/http_util")
    local ok, success, code, headers = HttpUtil.requestIPv4(http, socketutil, {
        url = url,
        method = "GET",
        headers = {
            ["Accept"] = "image/avif,image/webp,image/apng,image/*,*/*;q=0.8",
            ["User-Agent"] = "KOReader-WeReadSync/1.0",
        },
        sink = sink,
        redirect = false,
    }, TIMEOUT_SECONDS, TIMEOUT_SECONDS)

    if not ok then return nil end
    local num = tonumber(code)
    if num and (num == 301 or num == 302 or num == 303 or num == 307 or num == 308) then
        local loc = get_header(headers, "location")
        local next_url = resolve_redirect_url(url, loc)
        if next_url then
            return fetch_url(http, socketutil, next_url, hops + 1)
        end
        return nil
    end
    if not success or not HttpUtil.isOkStatus(code) then
        return nil
    end
    local data = table.concat(response)
    local ext = image_extension(data)
    if not ext then return nil end
    return data, ext
end

local function save_cover_bytes(cache_dir, book_id, data, extension)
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
    if not os.rename(temporary, path) then
        os.remove(temporary)
        return nil
    end
    return extension
end

local function download_one(http, socketutil, cache_dir, book_id, cover_url, raw_cover_url)
    local candidates = build_url_candidates(cover_url, raw_cover_url)
    for _, candidate in ipairs(candidates) do
        local data, ext = fetch_url(http, socketutil, candidate, 0)
        if data and ext then
            return save_cover_bytes(cache_dir, book_id, data, ext)
        end
    end
    return nil
end

--- Extract an embedded cover from a local book file (EPUB/PDF/etc.) and cache it.
-- Safe to call on UI thread; returns cached image path or nil.
function CoverCache:extractLocalCover(cache_key, file_path)
    if not safe_id(cache_key) or type(file_path) ~= "string" or file_path == "" then
        return nil
    end
    local existing = self:getCachedPath(cache_key)
    if existing then return existing end

    local ok_f, f = pcall(io.open, file_path, "rb")
    if not ok_f or not f then return nil end
    f:close()

    local ok_out, out_path = pcall(function()
        local util = require("util")
        local cache_dir = get_cache_dir()
        util.makePath(cache_dir)
        local dest = path_for(cache_dir, cache_key, "png")
        if not dest then return nil end

        local DocumentRegistry = require("document/documentregistry")
        local doc = DocumentRegistry:openDocument(file_path)
        if not doc then return nil end
        local bb
        local ok_img, img = pcall(function()
            if type(doc.getCoverPageImage) == "function" then
                return doc:getCoverPageImage()
            end
            return nil
        end)
        if ok_img and img then bb = img end
        if bb and type(bb.writePNG) == "function" then
            local tmp = dest .. ".tmp"
            pcall(bb.writePNG, bb, tmp)
            if is_valid_image_file(tmp) then
                os.rename(tmp, dest)
            else
                os.remove(tmp)
                dest = nil
            end
        else
            dest = nil
        end
        if bb and type(bb.free) == "function" then pcall(bb.free, bb) end
        if type(doc.close) == "function" then pcall(doc.close, doc) end
        return dest
    end)
    if ok_out and out_path and is_valid_image_file(out_path) then
        return out_path
    end
    return nil
end

-- records: ordered list of { book_id = string, cover_url = string, raw_cover_url = string? }.
-- callback receives a map of book_id -> local image path. Missing covers and
-- network failures are non-fatal and simply do not appear in the map.
function CoverCache:downloadAsync(records, callback)
    local FFIUtil = require("ffi/util")
    local UIManager = require("ui/uimanager")
    local cache_dir = get_cache_dir()
    local work, seen = {}, {}

    for _, record in ipairs(records or {}) do
        local id = safe_id(record.book_id)
        local candidates = build_url_candidates(record.cover_url, record.raw_cover_url)
        if id and not seen[id] and not self:getCachedPath(record.book_id) and #candidates > 0 then
            seen[id] = true
            work[#work + 1] = {
                book_id = tostring(record.book_id),
                cover_url = record.cover_url,
                raw_cover_url = record.raw_cover_url,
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
                    record.book_id, record.cover_url, record.raw_cover_url)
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
            if path and is_valid_image_file(path) then paths[record.book_id] = path end
        end
        callback(paths)
    end
    UIManager:scheduleIn(0.15, poll)
    return pid
end

return CoverCache
