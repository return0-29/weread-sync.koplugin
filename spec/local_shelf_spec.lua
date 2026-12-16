-- local_shelf spec: enumerate local books from KOReader ReadHistory and
-- mark binding status.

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

stub("readhistory", function()
    return {
        hist = {
            { time = 300, file = "/books/a.epub", text = "a.epub", dim = false },
            { time = 200, file = "/books/b.pdf",  text = "b.pdf",  dim = false },
            { time = 100, file = "/books/gone.epub", text = "gone.epub", dim = true },
        },
    }
end)

local LocalShelf = require("weread_sync/local_shelf")

local bindings = {
    ["/books/a.epub"] = { book_id = "B1", title = "三体", author = "刘慈欣" },
}
local settings = {
    getBookBinding = function(_, path) return bindings[path] end,
}

local books = LocalShelf.enumerate(settings)
assert(#books == 2, "deleted file is filtered out, got " .. #books)

local by_path = {}
for _, b in ipairs(books) do by_path[b.file_path] = b end

assert(by_path["/books/a.epub"].linked == true)
assert(by_path["/books/a.epub"].book_id == "B1")
assert(by_path["/books/a.epub"].title == "三体", "linked books show the cloud title")
assert(by_path["/books/b.pdf"].linked == false)
assert(by_path["/books/b.pdf"].book_id == nil)
assert(by_path["/books/b.pdf"].title == "b", "unlinked books show the file name without extension")

-- group
local linked, unlinked = LocalShelf.group(books)
assert(#linked == 1 and #unlinked == 1)
assert(linked[1].file_path == "/books/a.epub")
assert(unlinked[1].file_path == "/books/b.pdf")

-- findBinding
assert(LocalShelf.findBinding(books, "/books/a.epub").book_id == "B1")
assert(LocalShelf.findBinding(books, "/books/nope.epub") == nil)
assert(LocalShelf.findBinding(books, nil) == nil)

-- no settings -> everything unlinked, but still enumerated
local books2 = LocalShelf.enumerate(nil)
assert(#books2 == 2)
assert(books2[1].linked == false)

-- group tolerates nil
local l2, u2 = LocalShelf.group(nil)
assert(type(l2) == "table" and type(u2) == "table" and #l2 == 0 and #u2 == 0)

restore()
print("local_shelf_spec: OK")
