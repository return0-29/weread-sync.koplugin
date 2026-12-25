-- Shelf book normalisation shared by the plugin menu and the SimpleUI module.
-- Kept in one place so both surfaces sort and decorate books identically.
local Protocol = require("weread_sync/protocol")
local CoverCache = require("weread_sync/cover_cache")

local ShelfBooks = {}

--- Decorates and sorts a raw shelf list in place.
-- Adds is_top / read_update_time / cover_url / raw_cover_url / cover_path / cover_loaded
-- and orders pinned books first, then most recently read, then by title.
function ShelfBooks.prepare(books)
    books = type(books) == "table" and books or {}
    for _, book in ipairs(books) do
        local raw = type(book.raw) == "table" and book.raw or {}
        book.is_top = raw.isTop == true or tonumber(raw.isTop) == 1
        book.read_update_time = tonumber(raw.readUpdateTime) or tonumber(raw.updateTime) or 0
        book.raw_cover_url = type(book.cover) == "string" and book.cover ~= "" and book.cover or nil
        book.cover_url = Protocol.normalize_cover_url(book.raw_cover_url)
        local cache_ok, path = pcall(CoverCache.getCachedPath, CoverCache, book.book_id)
        if cache_ok then book.cover_path = path end
        book.cover_loaded = book.cover_path ~= nil or (not book.cover_url and not book.raw_cover_url)
    end
    table.sort(books, function(a, b)
        if a.is_top ~= b.is_top then return a.is_top end
        if a.read_update_time ~= b.read_update_time then
            return a.read_update_time > b.read_update_time
        end
        return tostring(a.title):lower() < tostring(b.title):lower()
    end)
    return books
end

--- Re-reads the local cover cache for books that already carry a cover URL.
function ShelfBooks.refreshCoverPaths(books)
    for _, book in ipairs(books or {}) do
        local key = book.book_id or book.local_cover_key
        if key then
            local cache_ok, path = pcall(CoverCache.getCachedPath, CoverCache, key)
            if cache_ok and path then
                book.cover_path = path
                book.cover_loaded = true
            end
        end
    end
    return books
end

--- Cover download records for the books that still miss a local cover.
function ShelfBooks.missingCoverRecords(books, first, last)
    local records = {}
    for index = first or 1, last or #(books or {}) do
        local book = books[index]
        if book and not book.cover_path and not book.cover_loaded and (book.cover_url or book.raw_cover_url) then
            records[#records + 1] = {
                book_id = tostring(book.book_id),
                cover_url = book.cover_url,
                raw_cover_url = book.raw_cover_url,
            }
        end
    end
    return records
end

--- Decorates local-shelf books for the cover grid.
-- Local books reuse the cloud cover cache keyed by book_id when linked,
-- and fall back to a cached cover extracted from the local file when needed.
function ShelfBooks.decorateLocal(books)
    books = type(books) == "table" and books or {}
    for _, book in ipairs(books) do
        book.is_top = false
        book.category = ""
        book.local_cover_key = CoverCache.keyForLocalFile(book.file_path)
        if book.linked and book.binding then
            book.author = tostring(book.binding.author or "")
            book.raw_cover_url = type(book.binding.cover) == "string" and book.binding.cover ~= "" and book.binding.cover or nil
            book.cover_url = Protocol.normalize_cover_url(book.raw_cover_url)
            local cache_ok, path = pcall(CoverCache.getCachedPath, CoverCache, book.book_id)
            if cache_ok and path then
                book.cover_path = path
            elseif book.local_cover_key then
                local lok, lpath = pcall(CoverCache.getCachedPath, CoverCache, book.local_cover_key)
                if lok and lpath then book.cover_path = lpath end
            end
            book.cover_loaded = book.cover_path ~= nil or (not book.cover_url and not book.raw_cover_url)
        else
            book.author = ""
            book.raw_cover_url = nil
            book.cover_url = nil
            book.cover_path = nil
            if book.local_cover_key then
                local lok, lpath = pcall(CoverCache.getCachedPath, CoverCache, book.local_cover_key)
                if lok and lpath then book.cover_path = lpath end
            end
            book.cover_loaded = true
        end
    end
    table.sort(books, function(a, b)
        if a.linked ~= b.linked then return a.linked end
        return (a.last_read_time or 0) > (b.last_read_time or 0)
    end)
    return books
end

--- Filters local-shelf books by a keyword (title / author, case-insensitive).
function ShelfBooks.filterLocal(books, keyword)
    keyword = tostring(keyword or ""):gsub("^%s+", ""):gsub("%s+$", ""):lower()
    if keyword == "" then return books end
    local out = {}
    for _, book in ipairs(books or {}) do
        local title = tostring(book.title or ""):lower()
        local author = tostring((book.binding and book.binding.author) or book.author or ""):lower()
        if title:find(keyword, 1, true)
            or (author ~= "" and author:find(keyword, 1, true)) then
            out[#out + 1] = book
        end
    end
    return out
end

--- Filters the account's own WeRead shelf books by a keyword.
function ShelfBooks.filterCloud(books, keyword)
    keyword = tostring(keyword or ""):gsub("^%s+", ""):gsub("%s+$", ""):lower()
    if keyword == "" then return books end
    local out = {}
    for _, book in ipairs(books or {}) do
        local title = tostring(book.title or ""):lower()
        local author = tostring(book.author or ""):lower()
        if title:find(keyword, 1, true)
            or (author ~= "" and author:find(keyword, 1, true)) then
            out[#out + 1] = book
        end
    end
    return out
end

return ShelfBooks
