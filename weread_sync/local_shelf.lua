-- 本地书架：枚举 KOReader 阅读历史里的本地书，并标记关联状态。
--
-- 数据源是 KOReader 自带的 ReadHistory（自动记录打开过的每本书），
-- 过滤掉已删除的文件（dim=true）后即得设备上的本地书；再查
-- book_bindings 即可判断每本书是否已关联到微信读书云端书。
--
-- 本模块只做纯数据整理，不碰 UI，方便单测。

local LocalShelf = {}

local function strip_extension(name)
    name = tostring(name or "")
    return (name:gsub("%.[^%.]*$", ""))
end

--- 枚举本地书。settings 为插件 Settings 实例（可传 nil 表示不查关联）。
-- 返回扁平数组，每项：
--   file_path      本地文件绝对路径
--   title          显示名（已关联取云端书名，否则取文件名去扩展名）
--   last_read_time 最近阅读时间戳（Unix 秒）
--   binding        关联记录（未关联为 nil）
--   book_id        关联的云端 bookId（未关联为 nil）
--   linked         是否已关联
function LocalShelf.enumerate(settings)
    local books = {}
    local ok, ReadHistory = pcall(require, "readhistory")
    if not (ok and type(ReadHistory) == "table" and type(ReadHistory.hist) == "table") then
        return books
    end
    for _, item in ipairs(ReadHistory.hist) do
        if type(item) == "table" and type(item.file) == "string" and item.file ~= "" then
            -- dim=true 表示文件已从设备删除，不应再出现在本地书架。
            if not item.dim then
                local binding
                if settings and type(settings.getBookBinding) == "function" then
                    local ok_bind, b = pcall(settings.getBookBinding, settings, item.file)
                    if ok_bind then binding = b end
                end
                local linked = type(binding) == "table"
                    and tostring(binding.book_id or "") ~= ""
                local book_id = linked and tostring(binding.book_id) or nil

                local title
                if linked and tostring(binding.title or "") ~= "" then
                    title = tostring(binding.title)
                else
                    title = strip_extension(item.text)
                end
                if title == "" then title = item.file end

                books[#books + 1] = {
                    file_path = item.file,
                    title = title,
                    last_read_time = tonumber(item.time) or 0,
                    binding = binding,
                    book_id = book_id,
                    linked = linked,
                }
            end
        end
    end
    return books
end

--- 把扁平本地书列表按关联状态分成两组。
-- 返回 linked, unlinked 两个数组（均保证是 table）。
function LocalShelf.group(books)
    local linked, unlinked = {}, {}
    for _, book in ipairs(books or {}) do
        if book.linked then
            linked[#linked + 1] = book
        else
            unlinked[#unlinked + 1] = book
        end
    end
    return linked, unlinked
end

--- 在本地书列表中按文件名（含扩展名）精确查找绑定记录。
-- 用于打开书时判断「是否已关联」。
function LocalShelf.findBinding(books, file_path)
    if type(file_path) ~= "string" then return nil end
    for _, book in ipairs(books or {}) do
        if book.file_path == file_path then return book end
    end
    return nil
end

return LocalShelf
