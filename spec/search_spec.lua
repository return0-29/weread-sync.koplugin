-- search_spec: /store/search 回包规整与参数构造。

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

-- 异步版：覆盖 requestAsync，模拟官方 /store/search 回包。
api.requestAsync = function(_, api_name, params, callback)
    assert(api_name == "/store/search")
    assert(params.keyword == "三体")
    assert(params.scope == 10)
    assert(type(params.context) == "string" and params.context ~= "")
    callback({ data = {
        results = {
            {
                title = "电子书",
                scope = 17,
                books = {
                    {
                        searchIdx = 1,
                        bookInfo = { bookId = "B1", title = "三体", author = "刘慈欣",
                            cover = "https://c/B1.jpg", intro = "科幻", category = "文学" },
                        newRating = 95,
                        readingCount = 1000,
                    },
                    {
                        searchIdx = 2,
                        bookInfo = { bookId = "B2", title = "三体2", author = "刘慈欣" },
                    },
                },
            },
        },
        hasMore = 0,
        sid = "s1",
    } })
end

local result, err
api:searchBooksAsync("三体", {}, function(value, failure) result, err = value, failure end)
assert(result, err)
assert(#result.books == 2)
assert(result.books[1].book_id == "B1")
assert(result.books[1].title == "三体")
assert(result.books[1].author == "刘慈欣")
assert(result.books[1].cover == "https://c/B1.jpg")
assert(result.books[1].intro == "科幻")
assert(result.books[1].rating == 95)
assert(result.books[1].reading_count == 1000)
assert(result.books[2].book_id == "B2")
assert(result.has_more == false)
assert(result.sid == "s1")

-- 空 keyword 直接失败，不发起请求。
api:searchBooksAsync("", {}, function(value, failure) result, err = value, failure end)
assert(result == nil and err == "keyword_required")

-- 回包缺少 results：规整为空列表，而不是报错。
api.requestAsync = function(_, _, _, callback) callback({ data = { foo = 1 } }) end
api:searchBooksAsync("x", {}, function(value, failure) result, err = value, failure end)
assert(result ~= nil and err == nil)
assert(type(result.books) == "table" and #result.books == 0)

-- 同步版：覆盖 request。
api.request = function(_, api_name, params)
    assert(api_name == "/store/search")
    assert(params.keyword == "X" and params.scope == 0)
    assert(params.count == 5 and params.maxIdx == 10)
    return { data = { results = { { books = { { bookInfo = { bookId = "B9", title = "X" } } } } } } }
end
local r2, e2 = api:searchBooks("X", { scope = 0, count = 5, max_idx = 10 })
assert(r2 and e2 == nil)
assert(r2.books[1].book_id == "B9")

-- 同步版缺 keyword。
local r3, e3 = api:searchBooks(nil)
assert(r3 == nil and e3 == "keyword_required")

print("search_spec: OK")
