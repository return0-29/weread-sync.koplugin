-- 插件设置读写层。数据保存在 KOReader settings 目录。
local DataStorage = require("datastorage")
local LuaSettings = require("luasettings")

local Settings = {}
Settings.__index = Settings

function Settings:new()
    local path = DataStorage:getSettingsDir() .. "/weread_sync.lua"
    local obj = setmetatable({ path = path }, self)
    obj.data = LuaSettings:open(path)
    return obj
end

function Settings:get(key, default)
    local value = self.data:readSetting(key)
    if value == nil then return default end
    return value
end

function Settings:set(key, value)
    self.data:saveSetting(key, value)
    self.data:flush()
end

function Settings:update(key, updater)
    local value = self:get(key, {})
    if type(value) ~= "table" then value = {} end
    updater(value)
    self:set(key, value)
    return value
end

function Settings:setApiKey(api_key)
    self:set("api_key", tostring(api_key or ""))
end

function Settings:setWebCookies(cookies)
    self:set("web_cookies", cookies or {})
end

function Settings:getWebCookies()
    return self:get("web_cookies", {})
end

function Settings:bindBook(file_path, book)
    assert(type(file_path) == "string" and file_path ~= "", "file_path is required")
    assert(type(book) == "table" and tostring(book.book_id or "") ~= "", "book_id is required")
    return self:update("book_bindings", function(bindings)
        bindings[file_path] = {
            book_id = tostring(book.book_id),
            title = tostring(book.title or ""),
            author = tostring(book.author or ""),
            cover = type(book.cover) == "string" and book.cover or nil,
            file_size = tonumber(book.file_size),
            file_sha256 = type(book.file_sha256) == "string" and book.file_sha256 or nil,
            file_quick_sha256 = type(book.file_quick_sha256) == "string" and book.file_quick_sha256 or nil,
            file_mtime = tonumber(book.file_mtime),
            updated_at = os.time(),
        }
    end)
end

function Settings:getBookBinding(file_path)
    local bindings = self:get("book_bindings", {})
    return type(bindings) == "table" and bindings[file_path] or nil
end

function Settings:updateBookFingerprint(file_path, identity)
    assert(type(file_path) == "string" and file_path ~= "", "file_path is required")
    assert(type(identity) == "table" and (type(identity.sha256) == "string"
        or type(identity.quick_sha256) == "string"), "identity is required")
    local updated = false
    self:update("book_bindings", function(bindings)
        local binding = bindings[file_path]
        if type(binding) == "table" then
            binding.file_size = tonumber(identity.size)
            binding.file_sha256 = identity.sha256 or binding.file_sha256
            binding.file_quick_sha256 = identity.quick_sha256 or binding.file_quick_sha256
            binding.file_mtime = tonumber(identity.mtime) or binding.file_mtime
            binding.fingerprint_updated_at = os.time()
            updated = true
        end
    end)
    return updated
end

function Settings:setPendingCheckpoint(file_path, checkpoint)
    assert(type(file_path) == "string" and file_path ~= "", "file_path is required")
    assert(type(checkpoint) == "table", "checkpoint is required")
    return self:update("pending_progress_checkpoints", function(checkpoints)
        checkpoints[file_path] = checkpoint
    end)
end

function Settings:getPendingCheckpoint(file_path)
    local checkpoints = self:get("pending_progress_checkpoints", {})
    return type(checkpoints) == "table" and checkpoints[file_path] or nil
end

function Settings:clearPendingCheckpoint(file_path)
    if type(file_path) ~= "string" or file_path == "" then return false end
    local removed = false
    self:update("pending_progress_checkpoints", function(checkpoints)
        if checkpoints[file_path] ~= nil then
            checkpoints[file_path] = nil
            removed = true
        end
    end)
    return removed
end
function Settings:unbindBook(file_path)
    local updated = self:update("book_bindings", function(bindings)
        bindings[file_path] = nil
    end)
    self:clearPendingCheckpoint(file_path)
    return updated
end
return Settings
