local saved_preload, saved_loaded = {}, {}
local names = { "socket.http", "ltn12", "socketutil", "logger", "json" }
for _, name in ipairs(names) do
    saved_preload[name] = package.preload[name]
    saved_loaded[name] = package.loaded[name]
end
package.preload["socket.http"] = function() return {} end
package.preload["ltn12"] = function() return {} end
package.preload["socketutil"] = function() return {} end
package.preload["logger"] = function() return { warn = function() end } end
package.preload["json"] = function() return {} end

local API = require("weread_sync/api")
for _, name in ipairs(names) do
    package.preload[name] = saved_preload[name]
    package.loaded[name] = saved_loaded[name]
end

local settings = { get = function() return "test-key" end }
local api = API:new({ settings = settings })
api.requestAsync = function(_, api_name, params, callback)
    assert(api_name == "/shelf/sync")
    assert(type(params) == "table")
    callback({ data = { books = {
        { bookId = "B2", title = "Z Book", author = "Author Z", cover = "https://cover.example/B2.jpg" },
        { book_id = "B1", bookName = "A Book", authorName = "Author A" },
        { id = "B3", name = "M Book" },
        { title = "Missing ID" },
    } } })
end

local shelf, err
api:getShelfAsync(function(value, failure) shelf, err = value, failure end)
assert(shelf, err)
assert(#shelf.books == 3)
assert(shelf.books[1].book_id == "B1" and shelf.books[1].title == "A Book")
assert(shelf.books[2].book_id == "B3" and shelf.books[2].title == "M Book")
assert(shelf.books[3].book_id == "B2" and shelf.books[3].author == "Author Z")
assert(shelf.books[3].cover == "https://cover.example/B2.jpg")

api.requestAsync = function(_, _, _, callback) callback({ data = { shelves = {} } }) end
local invalid, invalid_err
api:getShelfAsync(function(value, failure) invalid, invalid_err = value, failure end)
assert(invalid == nil and invalid_err == "invalid_shelf_response")

print("shelf_spec: OK")
