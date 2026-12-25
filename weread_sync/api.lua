


-- Official WeRead Agent API Gateway client.
-- Prefer this authenticated, documented interface for shelf, book metadata,
-- chapter catalog, and cloud progress. It does not expose a progress-write API.
local http = require("socket.http")
local ltn12 = require("ltn12")
local socketutil = require("socketutil")
local HttpUtil = require("weread_sync/http_util")
local logger = require("logger")

local ok_json, json = pcall(require, "json")
if not ok_json then
    json = require("rapidjson")
end

local API = {}
API.__index = API

local BASE_URL = "https://i.weread.qq.com/api/agent/gateway"
-- Keep this aligned with Tencent/WeChatReading/skills/SKILL.md.
local SKILL_VERSION = "1.0.6"

local function encode(value)
    if json.encode then return json.encode(value) end
    return json:encode(value)
end

local function decode(value)
    if json.decode then return json.decode(value) end
    return json:decode(value)
end

local function response_body(result)
    if type(result) ~= "table" then return nil end
    if type(result.data) == "table" then return result.data end
    if type(result.result) == "table" then return result.result end
    return result
end

function API:new(options)
    options = options or {}
    return setmetatable({
        settings = assert(options.settings, "settings is required"),
        timeout = tonumber(options.timeout) or 12,
        latest_upgrade_info = nil,
    }, self)
end

function API:request(api_name, params)
    local api_key = self.settings:get("api_key", "")
    if type(api_key) ~= "string" or api_key == "" then
        return nil, "missing_api_key"
    end

    -- Business parameters are flattened at the top level as required by the
    -- official Skill Gateway contract. Caller cannot override api_name/version.
    local payload = {
        api_name = api_name,
        skill_version = SKILL_VERSION,
    }
    for key, value in pairs(params or {}) do
        if key ~= "api_name" and key ~= "skill_version" then
            payload[key] = value
        end
    end

    local body = encode(payload)
    local function is_transient_err(msg)
        msg = tostring(msg or ""):lower()
        return msg:find("wantread", 1, true) ~= nil
            or msg:find("timeout", 1, true) ~= nil
            or msg:find("temporary failure in name resolution", 1, true) ~= nil
            or msg:find("closed", 1, true) ~= nil
    end

    local response, call_ok, success, code, headers, status
    for attempt = 1, 2 do
        response = {}
        call_ok, success, code, headers, status = HttpUtil.requestIPv4(http, socketutil, {
            url = BASE_URL,
            method = "POST",
            headers = {
                ["Authorization"] = "Bearer " .. api_key,
                ["Content-Type"] = "application/json",
                ["Accept"] = "application/json",
                ["Content-Length"] = tostring(#body),
                ["User-Agent"] = "KOReader-WeReadSync/0.1",
            },
            source = ltn12.source.string(body),
            sink = ltn12.sink.table(response),
        }, self.timeout, self.timeout)
        if call_ok and success then break end
        local raw_err = not call_ok and success or (status or code)
        if attempt == 1 and is_transient_err(raw_err) then
            local ok_sock, sock = pcall(require, "socket")
            if ok_sock and type(sock) == "table" and type(sock.sleep) == "function" then
                pcall(sock.sleep, 1)
            end
        else
            break
        end
    end

    if not call_ok then
        logger.warn("WeReadSync: Gateway transport exception", tostring(success))
        return nil, "network_error: " .. tostring(success)
    end
    if not success then
        logger.warn("WeReadSync: Gateway transport error", tostring(status or code))
        return nil, "network_error: " .. tostring(status or code)
    end
    if not HttpUtil.isOkStatus(code) then
        return nil, "http_error: " .. tostring(code or status)
    end
    code = tonumber(code)

    local raw = table.concat(response)
    local decoded_ok, result = pcall(decode, raw)
    if not decoded_ok or type(result) ~= "table" then
        return nil, "invalid_json_response"
    end

    local err_code = result.errCode
    if err_code == nil then err_code = result.errcode end
    if err_code ~= nil and tonumber(err_code) ~= 0 then
        return nil, "api_error: " .. tostring(err_code) .. " "
            .. tostring(result.errMsg or result.errmsg or "")
    end

    -- upgrade_info is explicitly non-blocking in the official 1.0.6 contract:
    -- preserve the business result and let the UI optionally notify later.
    if result.upgrade_info then
        self.latest_upgrade_info = result.upgrade_info
    end
    return result
end

function API:getShelf()
    return self:request("/shelf/sync", {})
end

local function normalize_shelf(result)
    local body = response_body(result)
    if type(body) ~= "table" or type(body.books) ~= "table" then
        return nil, "invalid_shelf_response"
    end
    local books = {}
    for _, item in ipairs(body.books) do
        if type(item) == "table" then
            local id = item.bookId or item.book_id or item.id
            if id ~= nil and tostring(id) ~= "" then
                books[#books + 1] = {
                    book_id = tostring(id),
                    title = tostring(item.title or item.bookName or item.name or ""),
                    author = tostring(item.author or item.authorName or ""),
                    cover = type(item.cover) == "string" and item.cover or nil,
                    category = tostring(item.category or item.type or ""),
                    raw = item,
                }
            end
        end
    end
    table.sort(books, function(a, b)
        local at, bt = a.title:lower(), b.title:lower()
        if at == bt then return a.book_id < b.book_id end
        return at < bt
    end)
    return { books = books, raw = result }
end

function API:getShelfAsync(callback)
    self:requestAsync("/shelf/sync", {}, function(result, err)
        if not result then callback(nil, err); return end
        local shelf, parse_err = normalize_shelf(result)
        callback(shelf, parse_err)
    end)
end

-- ---------------------------------------------------------------------------
-- 书城搜索（官方 Skills 接口 /store/search）
-- ---------------------------------------------------------------------------

--- 构造搜索请求参数。scope 默认 10（电子书）。
local function search_params(keyword, options)
    options = options or {}
    local params = {
        keyword = keyword,
        context = type(options.context) == "string" and options.context
            or ("在 KOReader 微信读书插件中搜索：" .. keyword),
        scope = tonumber(options.scope) or 10,
    }
    if tonumber(options.max_idx) then params.maxIdx = tonumber(options.max_idx) end
    if tonumber(options.count) then params.count = tonumber(options.count) end
    return params
end

--- 把 /store/search 的 V3 回包规整成统一的书对象列表。
local function normalize_search(result)
    local body = response_body(result)
    if type(body) ~= "table" then return nil, "invalid_search_response" end
    local books = {}
    for _, group in ipairs(type(body.results) == "table" and body.results or {}) do
        if type(group) == "table" and type(group.books) == "table" then
            for _, item in ipairs(group.books) do
                local bi = type(item) == "table" and type(item.bookInfo) == "table"
                    and item.bookInfo or {}
                local id = bi.bookId or bi.book_id or bi.id
                if id ~= nil and tostring(id) ~= "" then
                    books[#books + 1] = {
                        book_id = tostring(id),
                        title = tostring(bi.title or bi.bookName or ""),
                        author = tostring(bi.author or ""),
                        cover = type(bi.cover) == "string" and bi.cover or nil,
                        intro = tostring(bi.intro or ""),
                        category = tostring(bi.category or ""),
                        publisher = tostring(bi.publisher or ""),
                        rating = tonumber(item.newRating),
                        reading_count = tonumber(item.readingCount),
                        raw = bi,
                    }
                end
            end
        end
    end
    return {
        books = books,
        has_more = body.hasMore == 1 or body.hasMore == true,
        sid = body.sid,
        raw = result,
    }
end

--- 同步搜索电子书。返回 { books, has_more, sid, raw } 或 nil, err。
function API:searchBooks(keyword, options)
    if type(keyword) ~= "string" or keyword == "" then
        return nil, "keyword_required"
    end
    local result, err = self:request("/store/search", search_params(keyword, options))
    if not result then return nil, err end
    return normalize_search(result)
end

--- 异步搜索电子书（走子进程，不阻塞 UI 线程）。
function API:searchBooksAsync(keyword, options, callback)
    if type(keyword) ~= "string" or keyword == "" then
        callback(nil, "keyword_required")
        return
    end
    self:requestAsync("/store/search", search_params(keyword, options),
        function(result, err)
            if not result then callback(nil, err); return end
            local normalized, parse_err = normalize_search(result)
            callback(normalized, parse_err)
        end)
end

function API:getBookInfo(book_id)
    assert(type(book_id) == "string" and book_id ~= "", "book_id is required")
    return self:request("/book/info", { bookId = book_id })
end

function API:getChapterInfo(book_id)
    assert(type(book_id) == "string" and book_id ~= "", "book_id is required")
    local result, err = self:request("/book/chapterinfo", { bookId = book_id })
    if not result then return nil, err end
    local body = response_body(result)
    if type(body.chapters) ~= "table" then
        return nil, "invalid_chapterinfo_response"
    end
    return {
        book_id = tostring(body.bookId or book_id),
        sync_key = body.synckey,
        chapter_update_time = tonumber(body.chapterUpdateTime),
        chapters = body.chapters,
        raw = result,
    }
end

function API:getProgress(book_id)
    assert(type(book_id) == "string" and book_id ~= "", "book_id is required")
    local result, err = self:request("/book/getprogress", { bookId = book_id })
    if not result then return nil, err end
    local body = response_body(result)
    local book = type(body.book) == "table" and body.book or body
    local percent = tonumber(book.progress)
    if not percent or percent < 0 or percent > 100 then
        return nil, "invalid_progress_response"
    end
    return {
        book_id = tostring(book_id),
        percent = percent,
        fraction = percent / 100,
        chapter_uid = book.chapterUid,
        chapter_idx = tonumber(book.chapterIdx),
        chapter_offset = tonumber(book.chapterOffset) or 0,
        summary = book.summary or "",
        update_time = tonumber(book.updateTime) or tonumber(body.timestamp),
        raw = result,
    }
end


-- Run Gateway calls outside the UI thread. The parent receives only the
-- decoded response packet; API keys never enter logs or callback messages.
-- The response travels through a temporary file (see weread_sync/subprocess)
-- so a large shelf/chapter response cannot deadlock the pipe.
function API:requestAsync(api_name, params, callback)
    local Subprocess = require("weread_sync/subprocess")
    return Subprocess.run(function()
        local data, request_err = self:request(api_name, params)
        return { ok = true, data = data, error = request_err }
    end, function(packet, err)
        if not packet then
            callback(nil, err or "Gateway worker failed")
        elseif not packet.ok then
            callback(nil, packet.error or "Gateway worker failed")
        else
            callback(packet.data, packet.error)
        end
    end)
end

function API:getBookInfoAsync(book_id, callback)
    self:requestAsync("/book/info", { bookId = tostring(book_id) },
        function(result, err)
            if not result then callback(nil, err); return end
            local body = response_body(result)
            if type(body) ~= "table" then
                callback(nil, "invalid_bookinfo_response")
                return
            end
            callback(body)
        end)
end
function API:getChapterInfoAsync(book_id, callback)
    self:requestAsync("/book/chapterinfo", { bookId = tostring(book_id) },
        function(result, err)
            if not result then callback(nil, err); return end
            local body = response_body(result)
            if type(body.chapters) ~= "table" then
                callback(nil, "invalid_chapterinfo_response")
                return
            end
            callback({
                book_id = tostring(body.bookId or book_id),
                sync_key = body.synckey,
                chapter_update_time = tonumber(body.chapterUpdateTime),
                chapters = body.chapters,
                raw = result,
            })
        end)
end

function API:getProgressAsync(book_id, callback)
    self:requestAsync("/book/getprogress", { bookId = tostring(book_id) },
        function(result, err)
            if not result then callback(nil, err); return end
            local body = response_body(result)
            local book = type(body.book) == "table" and body.book or body
            local percent = tonumber(book.progress)
            if not percent or percent < 0 or percent > 100 then
                callback(nil, "invalid_progress_response")
                return
            end
            callback({
                book_id = tostring(book_id),
                percent = percent,
                fraction = percent / 100,
                chapter_uid = book.chapterUid,
                chapter_idx = tonumber(book.chapterIdx),
                chapter_offset = tonumber(book.chapterOffset) or 0,
                summary = book.summary or "",
                update_time = tonumber(book.updateTime) or tonumber(body.timestamp),
                raw = result,
            })
        end)
end

return API
