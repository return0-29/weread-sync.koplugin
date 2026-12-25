-- Local persistent cache for WeRead cloud shelf metadata (no credentials).
-- Allows both ShelfView and SimpleUI to display the last fetched shelf
-- instantly on startup or while offline, then refresh silently when online.
local ShelfCache = {}

local ok_json, json = pcall(require, "json")
if not ok_json then ok_json, json = pcall(require, "rapidjson") end

local function encode(value)
    if not ok_json then return nil end
    if json.encode then return json.encode(value) end
    return json:encode(value)
end

local function decode(value)
    if not ok_json then return nil end
    if json.decode then return json.decode(value) end
    return json:decode(value)
end

local function cache_path()
    local ok, DataStorage = pcall(require, "datastorage")
    if not ok or type(DataStorage) ~= "table" or type(DataStorage.getDataDir) ~= "function" then
        return nil
    end
    local ok_dir, dir = pcall(DataStorage.getDataDir, DataStorage)
    if not ok_dir or type(dir) ~= "string" or dir == "" then
        return nil
    end
    return dir .. "/weread_sync_shelf_cache.json"
end

--- Load cached shelf { books = {...}, saved_at = number } or nil.
function ShelfCache.load()
    local path = cache_path()
    if not path then return nil end
    local f = io.open(path, "rb")
    if not f then return nil end
    local raw = f:read("*a")
    f:close()
    if type(raw) ~= "string" or raw == "" then return nil end
    local ok, data = pcall(decode, raw)
    if not ok or type(data) ~= "table" or type(data.books) ~= "table" then
        return nil
    end
    return {
        books = data.books,
        saved_at = tonumber(data.saved_at) or 0,
    }
end

--- Atomically save shelf metadata (only non-sensitive book fields).
function ShelfCache.save(shelf)
    if type(shelf) ~= "table" or type(shelf.books) ~= "table" then return false end
    local path = cache_path()
    if not path then return false end
    local compact_books = {}
    for _, book in ipairs(shelf.books) do
        if type(book) == "table" and tostring(book.book_id or "") ~= "" then
            compact_books[#compact_books + 1] = {
                book_id = tostring(book.book_id),
                title = tostring(book.title or ""),
                author = tostring(book.author or ""),
                cover = type(book.cover) == "string" and book.cover or nil,
                category = tostring(book.category or ""),
                is_top = book.is_top == true,
                read_update_time = tonumber(book.read_update_time) or 0,
                raw = type(book.raw) == "table" and {
                    isTop = book.raw.isTop,
                    readUpdateTime = book.raw.readUpdateTime,
                    updateTime = book.raw.updateTime,
                } or nil,
            }
        end
    end
    local body = encode({
        saved_at = os.time(),
        books = compact_books,
    })
    if type(body) ~= "string" or body == "" then return false end
    local tmp = path .. ".tmp"
    local f = io.open(tmp, "wb")
    if not f then return false end
    local ok_write = f:write(body)
    f:close()
    if not ok_write then
        os.remove(tmp)
        return false
    end
    if not os.rename(tmp, path) then
        os.remove(tmp)
        return false
    end
    return true
end

return ShelfCache
