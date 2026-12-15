-- shelf_books spec: decoration, ordering and cover-record collection shared by
-- the plugin menu and the SimpleUI home screen module.

local saved = {}
local function stub(name, factory)
    saved[name] = { preload = package.preload[name], loaded = package.loaded[name] }
    package.preload[name] = factory
    package.loaded[name] = nil
end
local function restore()
    for name, prev in pairs(saved) do
        package.preload[name] = prev.preload
        package.loaded[name] = prev.loaded
    end
    saved = {}
end

local cached = {}
stub("weread_sync/protocol", function()
    return {
        normalize_cover_url = function(url)
            if type(url) ~= "string" then return nil end
            return (url:gsub("/t%d+_", "/t9_"):gsub("/s_", "/t9_"))
        end,
    }
end)
stub("weread_sync/cover_cache", function()
    return {
        getCachedPath = function(_, book_id) return cached[tostring(book_id)] end,
    }
end)

local ShelfBooks = require("weread_sync/shelf_books")

-- ── Decoration ─────────────────────────────────────────────────────────────
cached["B2"] = "/cache/B2.jpg"
local books = ShelfBooks.prepare{
    { book_id = "B1", title = "Beta", cover = "https://c/t5_B1.jpg",
      raw = { isTop = 1, readUpdateTime = 100 } },
    { book_id = "B2", title = "Alpha", cover = "https://c/s_B2.jpg",
      raw = { readUpdateTime = 200 } },
    { book_id = "B3", title = "Gamma", raw = { isTop = true, readUpdateTime = 300 } },
}

local by_id = {}
for _, book in ipairs(books) do by_id[book.book_id] = book end

assert(by_id.B1.is_top == true)
assert(by_id.B1.read_update_time == 100)
assert(by_id.B1.cover_url == "https://c/t9_B1.jpg")
assert(by_id.B1.cover_path == nil)
assert(by_id.B1.cover_loaded == false, "a book with a URL but no cached file is still loading")

assert(by_id.B2.is_top == false)
assert(by_id.B2.cover_url == "https://c/t9_B2.jpg")
assert(by_id.B2.cover_path == "/cache/B2.jpg")
assert(by_id.B2.cover_loaded == true)

assert(by_id.B3.is_top == true)
assert(by_id.B3.cover_url == nil)
assert(by_id.B3.cover_loaded == true, "a book without a cover URL is already settled")

-- ── Ordering: pinned first, then most recently read, then by title ─────────
assert(books[1].book_id == "B3" and books[1].is_top)
assert(books[2].book_id == "B1" and books[2].is_top)
assert(books[3].book_id == "B2")

-- Ties on both keys fall back to a case-insensitive title comparison.
local tie = ShelfBooks.prepare{
    { book_id = "X", title = "beta", raw = { readUpdateTime = 5 } },
    { book_id = "Y", title = "Alpha", raw = { readUpdateTime = 5 } },
}
assert(tie[1].book_id == "Y" and tie[2].book_id == "X")

-- A non-table argument degrades to an empty list instead of raising.
local empty = ShelfBooks.prepare(nil)
assert(type(empty) == "table" and #empty == 0)

-- ── Cover records ──────────────────────────────────────────────────────────
local records = ShelfBooks.missingCoverRecords(books, 1, 3)
assert(#records == 1, "only the book that still misses a local cover is queued")
assert(records[1].book_id == "B1")
assert(records[1].cover_url == "https://c/t9_B1.jpg")

-- A range narrower than the list is honoured (B2 already has a local cover).
assert(#ShelfBooks.missingCoverRecords(books, 3, 3) == 0)

-- ── Refresh after an async download ────────────────────────────────────────
cached["B1"] = "/cache/B1.jpg"
ShelfBooks.refreshCoverPaths(books)
assert(by_id.B1.cover_path == "/cache/B1.jpg")
assert(by_id.B1.cover_loaded == true)

restore()
print("shelf_books_spec: OK")
