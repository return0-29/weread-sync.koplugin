-- Reader context coordinator.
-- Official Gateway supplies book metadata, chapter catalog and cloud position.
-- Web Reader HTML is used only for session-bound report credentials.
local Protocol = require("weread_sync/protocol")
local ReaderState = require("weread_sync/reader_state")
local HttpUtil = require("weread_sync/http_util")

local ok_json, json = pcall(require, "json")
if not ok_json then ok_json, json = pcall(require, "rapidjson") end

local ReaderContext = {}
ReaderContext.__index = ReaderContext

local function decode_json(text)
    if not ok_json then error("JSON module unavailable") end
    if json.decode then return json.decode(text) end
    return json:decode(text)
end

local function find_chapter(chapters, chapter_uid)
    if chapter_uid == nil then return nil end
    for _, chapter in ipairs(chapters or {}) do
        if tostring(chapter.chapterUid or "") == tostring(chapter_uid)
            and tonumber(chapter.wordCount or 0) > 0 and tostring(chapter.title or "") ~= "封面" then
            return chapter
        end
    end
    return nil
end

local function first_readable(chapters)
    for _, chapter in ipairs(chapters or {}) do
        if tonumber(chapter.wordCount or 0) > 0
            and tostring(chapter.title or "") ~= "封面" then
            return chapter
        end
    end
    return nil
end

function ReaderContext:new(api, web_client)
    return setmetatable({
        api = assert(api, "official Gateway API is required"),
        web_client = assert(web_client, "Web Reader client is required"),
    }, self)
end

-- Official-only path. This is sufficient for pulling cloud progress and
-- remains usable even when the user has not signed in to the Web Reader.
function ReaderContext:fetchCloud(book_id, callback)
    book_id = tostring(book_id or "")
    if book_id == "" then
        callback(nil, "missing_book_id")
        return
    end

    self.api:getChapterInfoAsync(book_id, function(catalog, catalog_err)
        if catalog and catalog.book_id ~= nil and tostring(catalog.book_id) ~= book_id then
            callback(nil, "gateway_chapter_catalog_book_id_mismatch")
            return
        end
        self.api:getProgressAsync(book_id, function(progress, progress_err)
            if not catalog and not progress then
                callback(nil, "official_gateway_failed: chapterinfo="
                    .. tostring(catalog_err) .. "; getprogress=" .. tostring(progress_err))
                return
            end

            local chapters = catalog and catalog.chapters or {}
            local chapter = find_chapter(chapters, progress and progress.chapter_uid)
            if not chapter then chapter = first_readable(chapters) end

            callback({
                book_id = book_id,
                reader_url = Protocol.reader_url(book_id),
                chapters = chapters,
                chapter_sync_key = catalog and catalog.sync_key or nil,
                chapter_update_time = catalog and catalog.chapter_update_time or nil,
                percent = progress and progress.percent or nil,
                progress = progress and progress.percent or nil,
                chapter_uid = progress and progress.chapter_uid
                    or (chapter and chapter.chapterUid) or nil,
                chapter_idx = progress and progress.chapter_idx
                    or (chapter and tonumber(chapter.chapterIdx)) or nil,
                chapter_offset = progress and progress.chapter_offset or 0,
                summary = progress and progress.summary or "",
                update_time = progress and progress.update_time or nil,
                chapter_title = chapter and chapter.title or nil,
                cloud_progress_available = progress ~= nil,
                source = "official_gateway",
                fetched_at = os.time(),
            }, nil, {
                chapter_catalog_error = catalog and nil or catalog_err,
                progress_error = progress and nil or progress_err,
            })
        end)
    end)
end

function ReaderContext:fetch(book_id, callback)
    return self:fetchAsync(book_id, callback)
end

function ReaderContext:fetchAsync(book_id, callback)
    book_id = tostring(book_id or "")
    assert(book_id ~= "", "book_id is required")
    assert(type(callback) == "function", "callback is required")

    self.api:getBookInfoAsync(book_id, function(book_info, info_err)
        if not book_info then
            callback(nil, "official_bookinfo_failed: " .. tostring(info_err))
            return
        end
        local book_record = type(book_info.book) == "table" and book_info.book or book_info
        local info_book_id = book_record.bookId or book_record.book_id
        if info_book_id ~= nil and tostring(info_book_id) ~= book_id then
            callback(nil, "gateway_book_info_id_mismatch")
            return
        end

        self.api:getChapterInfoAsync(book_id, function(catalog, catalog_err)
            if not catalog then
                callback(nil, "official_chapterinfo_failed: " .. tostring(catalog_err))
                return
            end
            if catalog.book_id ~= nil and tostring(catalog.book_id) ~= book_id then
                callback(nil, "gateway_chapter_catalog_book_id_mismatch")
                return
            end
            if type(catalog.chapters) ~= "table" or #catalog.chapters == 0 then
                callback(nil, "official_chapterinfo_empty")
                return
            end

            self.api:getProgressAsync(book_id, function(progress, progress_err)
                -- A newly added book may not have a cloud progress record yet.
                -- That must not block a first upload from the local reader.
                local cloud_progress_available = progress ~= nil
                progress = progress or {
                    percent = 0,
                    chapter_uid = nil,
                    chapter_idx = nil,
                    chapter_offset = 0,
                    summary = "",
                }

                local chapter = find_chapter(catalog.chapters, progress.chapter_uid)
                local chapter_uid = progress.chapter_uid
                if not chapter then
                    chapter = first_readable(catalog.chapters)
                    chapter_uid = chapter and chapter.chapterUid or nil
                end
                if not chapter then
                    callback(nil, "no_readable_chapter")
                    return
                end

                -- Match upstream's canonical reader URL. Do not fetch book text.
                local reader_url = Protocol.reader_url(book_id)
                self.web_client:requestAsync(reader_url, {
                    method = "GET",
                    accept = "text/html,application/xhtml+xml,*/*",
                    referer = "https://weread.qq.com/",
                    timeout = 8,
                    follow_redirects = true,
                }, function(html, request_err, code)
                    if not html or not HttpUtil.isOkStatus(code) then
                        callback(nil, "reader_page_failed: "
                            .. tostring(request_err or ("HTTP " .. tostring(code))))
                        return
                    end

                    local state, state_err = ReaderState.extract(html, decode_json)
                    if not state then
                        callback(nil, "reader_state_failed: " .. tostring(state_err))
                        return
                    end
                    local sb_id = state.book_id ~= nil and tostring(state.book_id) or ""
                    if sb_id ~= "" and sb_id ~= book_id and sb_id ~= Protocol.e(book_id) then
                        local gw_title = tostring(book_record.title or book_record.bookName or ""):gsub("^%s+", ""):gsub("%s+$", ""):lower()
                        local rd_title = tostring(state.title or ""):gsub("^%s+", ""):gsub("%s+$", ""):lower()
                        if gw_title == "" or rd_title == "" or gw_title ~= rd_title then
                            callback(nil, "reader_book_id_mismatch")
                            return
                        end
                    end

                    -- Cloud position is authoritative from Gateway. Only the
                    -- session signing fields come from the Web Reader bootstrap.
                    local context = {
                        book_id = book_id,
                        title = book_record.title or state.title,
                        author = book_record.author or state.author,
                        reader_url = reader_url,
                        app_id = Protocol.web_app_id(),
                        psvts = state.psvts,
                        pclts = state.pclts,
                        token = state.token,
                        chapters = catalog.chapters,
                        chapter_uid = chapter_uid,
                        chapter_idx = tonumber(chapter.chapterIdx)
                            or tonumber(progress.chapter_idx) or 0,
                        chapter_offset = tonumber(progress.chapter_offset) or 0,
                        progress = tonumber(progress.percent) or 0,
                        percent = tonumber(progress.percent) or 0,
                        cloud_progress_available = cloud_progress_available,
                        progress_error = cloud_progress_available and nil or progress_err,
                        chapter_title = chapter.title,
                        summary = progress.summary or "",
                        update_time = progress.update_time,
                        fetched_at = os.time(),
                        source = {
                            book_info = "official_gateway",
                            catalog = "official_gateway",
                            progress = cloud_progress_available
                                and "official_gateway" or "not_available",
                            session = "web_reader",
                        },
                    }

                    if context.chapter_uid == nil or context.psvts == "" then
                        callback(nil, "reader_context_incomplete")
                        return
                    end
                    callback(context)
                end)
            end)
        end)
    end)
end

return ReaderContext
