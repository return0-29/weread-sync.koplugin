-- Shelf book normalisation shared by the plugin menu and the SimpleUI module.
-- Kept in one place so both surfaces sort and decorate books identically.
local Protocol = require("weread_sync/protocol")
local CoverCache = require("weread_sync/cover_cache")

local ShelfBooks = {}

--- Decorates and sorts a raw shelf list in place.
-- Adds is_top / read_update_time / cover_url / cover_path / cover_loaded and
-- orders pinned books first, then most recently read, then by title.
function ShelfBooks.prepare(books)
    books = type(books) == "table" and books or {}
    for _, book in ipairs(books) do
        local raw = type(book.raw) == "table" and book.raw or {}
        book.is_top = raw.isTop == true or tonumber(raw.isTop) == 1
        book.read_update_time = tonumber(raw.readUpdateTime) or tonumber(raw.updateTime) or 0
        book.cover_url = Protocol.normalize_cover_url(book.cover)
        local cache_ok, path = pcall(CoverCache.getCachedPath, CoverCache, book.book_id)
        if cache_ok then book.cover_path = path end
        book.cover_loaded = book.cover_path ~= nil or not book.cover_url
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
-- Used after an async cover download so a rebuild picks the files up.
function ShelfBooks.refreshCoverPaths(books)
    for _, book in ipairs(books or {}) do
        local cache_ok, path = pcall(CoverCache.getCachedPath, CoverCache, book.book_id)
        if cache_ok and path then
            book.cover_path = path
            book.cover_loaded = true
        end
    end
    return books
end

--- Cover download records for the books that still miss a local cover.
function ShelfBooks.missingCoverRecords(books, first, last)
    local records = {}
    for index = first or 1, last or #(books or {}) do
        local book = books[index]
        if book and not book.cover_path and not book.cover_loaded and book.cover_url then
            records[#records + 1] = {
                book_id = tostring(book.book_id),
                cover_url = book.cover_url,
            }
        end
    end
    return records
end

--- Decorates local-shelf books for the cover grid.
-- Local books reuse the cloud cover cache keyed by book_id, so a book present
-- both locally and in the cloud shares a single cached thumbnail. Unbound
-- books carry no cover URL and render a placeholder. Orders bound books
-- first, then by most recently read.
function ShelfBooks.decorateLocal(books)
    books = type(books) == "table" and books or {}
    for _, book in ipairs(books) do
        book.is_top = false
        book.category = ""
        if book.linked and book.binding then
            book.author = tostring(book.binding.author or "")
            book.cover_url = Protocol.normalize_cover_url(book.binding.cover)
            local cache_ok, path = pcall(CoverCache.getCachedPath, CoverCache, book.book_id)
            if cache_ok then book.cover_path = path end
            book.cover_loaded = book.cover_path ~= nil or not book.cover_url
        else
            book.author = ""
            book.cover_url = nil
            book.cover_path = nil
            book.cover_loaded = true -- no cloud cover: settle to a placeholder
        end
    end
    table.sort(books, function(a, b)
        if a.linked ~= b.linked then return a.linked end
        return (a.last_read_time or 0) > (b.last_read_time or 0)
    end)
    return books
end

--- Filters local-shelf books by a keyword (title / author, case-insensitive).
-- Returns a new list and never mutates the input.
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

--- Filters the account's own WeRead shelf books by a keyword
-- (title / author, case-insensitive). Unlike the bookstore search, this only
-- narrows the books already present in the user's shelf, so every result keeps
-- its book_id and can be opened / bound directly. Returns a new list.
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
