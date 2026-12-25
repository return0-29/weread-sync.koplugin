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
        keyForLocalFile = function(file_path)
            if type(file_path) ~= "string" or file_path == "" then return nil end
            return "local:" .. file_path
        end,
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

-- ── Local shelf decoration for the cover grid ──────────────────────────────
-- A book present both locally and in the cloud shares the same book_id-keyed
-- thumbnail cache, so only one copy of the thumbnail is ever stored.
cached["CLOUD1"] = "/cache/CLOUD1.jpg"
local locals = ShelfBooks.decorateLocal{
    { file_path = "/a.epub", title = "未关联书", linked = false, book_id = nil, last_read_time = 50 },
    { file_path = "/b.epub", title = "关联书B", linked = true, book_id = "CLOUD1", last_read_time = 100,
      binding = { book_id = "CLOUD1", title = "关联书B", author = "作者B",
        cover = "https://c/t5_CLOUD1.jpg" } },
    { file_path = "/c.epub", title = "关联书C", linked = true, book_id = "CLOUD2", last_read_time = 200,
      binding = { book_id = "CLOUD2", title = "关联书C", author = "作者C",
        cover = "https://c/s_CLOUD2.jpg" } },
}

-- 排序：已关联在前，组内按最近阅读时间降序。
assert(locals[1].file_path == "/c.epub")
assert(locals[2].file_path == "/b.epub")
assert(locals[3].file_path == "/a.epub")

local a = locals[3]
assert(a.linked == false)
assert(a.cover_url == nil)
assert(a.cover_path == nil)
assert(a.cover_loaded == true, "未关联书直接显示占位封面")

local b = locals[2]
assert(b.author == "作者B")
assert(b.cover_url == "https://c/t9_CLOUD1.jpg")
assert(b.cover_path == "/cache/CLOUD1.jpg", "关联书复用 book_id 键的封面缓存")
assert(b.cover_loaded == true)

local c = locals[1]
assert(c.author == "作者C")
assert(c.cover_url == "https://c/t9_CLOUD2.jpg")
assert(c.cover_path == nil)
assert(c.cover_loaded == false, "有封面 URL 但无缓存文件时仍在加载中")

-- ── 本地书架搜索过滤（书名 / 作者，大小写不敏感）────────────────────────
-- 按书名子串匹配到一本。
local by_title = ShelfBooks.filterLocal(locals, "关联书B")
assert(#by_title == 1 and by_title[1].file_path == "/b.epub")

-- 按作者匹配可命中多本（作者B、作者C 都含「作者」）。
local by_author = ShelfBooks.filterLocal(locals, "作者")
assert(#by_author == 2)
assert(by_author[1].file_path == "/c.epub" and by_author[2].file_path == "/b.epub")

local by_unbound = ShelfBooks.filterLocal(locals, "未关联")
assert(#by_unbound == 1 and by_unbound[1].file_path == "/a.epub")

assert(#ShelfBooks.filterLocal(locals, "不存在") == 0)

-- 空关键词原样返回（不复制、不过滤）。
assert(ShelfBooks.filterLocal(locals, "") == locals)
assert(ShelfBooks.filterLocal(locals, "  ") == locals)

-- 大小写不敏感。
local en = ShelfBooks.filterLocal({
    { title = "The Three-Body Problem", binding = { author = "Cixin Liu" } },
    { title = "活着", binding = { author = "余华" } },
}, "three-body")
assert(#en == 1 and en[1].title == "The Three-Body Problem")

-- ── 微信读书书架内搜索过滤（书名 / 作者，大小写不敏感）────────────────
local cloud = {
    { book_id = "C1", title = "三体", author = "刘慈欣" },
    { book_id = "C2", title = "三体2：黑暗森林", author = "刘慈欣" },
    { book_id = "C3", title = "活着", author = "余华" },
}
local c_by_title = ShelfBooks.filterCloud(cloud, "三体")
assert(#c_by_title == 2, "书名子串命中两本")
assert(c_by_title[1].book_id == "C1")

local c_by_author = ShelfBooks.filterCloud(cloud, "刘慈欣")
assert(#c_by_author == 2, "作者命中两本")
assert(c_by_author[1].book_id == "C1")

local c_single = ShelfBooks.filterCloud(cloud, "余华")
assert(#c_single == 1 and c_single[1].book_id == "C3")

assert(#ShelfBooks.filterCloud(cloud, "不存在") == 0)

-- 空关键词原样返回（不复制、不过滤）。
assert(ShelfBooks.filterCloud(cloud, "") == cloud)
assert(ShelfBooks.filterCloud(cloud, "  ") == cloud)

-- 大小写不敏感。
local en_cloud = ShelfBooks.filterCloud({
    { book_id = "E1", title = "The Three-Body Problem", author = "Cixin Liu" },
    { book_id = "E2", title = "活着", author = "余华" },
}, "three-body")
assert(#en_cloud == 1 and en_cloud[1].book_id == "E1")

restore()
print("shelf_books_spec: OK")
