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

return ShelfBooks
