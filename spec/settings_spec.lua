local saved = {}
local storage = {
    readSetting = function(_, key) return saved[key] end,
    saveSetting = function(_, key, value) saved[key] = value end,
    flush = function() end,
}
package.preload["datastorage"] = function()
    return { getSettingsDir = function() return "/tmp" end }
end
package.preload["luasettings"] = function()
    return { open = function(_, path)
        assert(path == "/tmp/weread_sync.lua")
        return storage
    end }
end

local Settings = require("weread_sync/settings")
local settings = Settings:new()
local checkpoint = { book_id = "BOOK-1", percent = 72.5 }
settings:setPendingCheckpoint("D:/book.epub", checkpoint)
assert(settings:getPendingCheckpoint("D:/book.epub").percent == 72.5)
assert(settings:getPendingCheckpoint("D:/other.epub") == nil)
assert(settings:clearPendingCheckpoint("D:/book.epub") == true)
assert(settings:getPendingCheckpoint("D:/book.epub") == nil)
assert(settings:clearPendingCheckpoint("D:/book.epub") == false)

settings:bindBook("D:/book.epub", {
    book_id = "BOOK-1", title = "Test", cover = "https://cover.example/book.jpg",
    file_size = 100, file_quick_sha256 = "quick",
})
assert(settings:getBookBinding("D:/book.epub").cover == "https://cover.example/book.jpg")
settings:setPendingCheckpoint("D:/book.epub", checkpoint)
settings:unbindBook("D:/book.epub")
assert(settings:getBookBinding("D:/book.epub") == nil)
assert(settings:getPendingCheckpoint("D:/book.epub") == nil)

-- Pending open-sync intent persists across plugin reload.
settings:setPendingOpenSync({ file_path = "D:/book.epub", expires_at = 9999999999 })
assert(settings:getPendingOpenSync().file_path == "D:/book.epub")
assert(settings:clearPendingOpenSync() == true)
assert(settings:getPendingOpenSync() == nil)
assert(settings:clearPendingOpenSync() == false)

print("settings_spec: OK")
