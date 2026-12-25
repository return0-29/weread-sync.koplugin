-- Menu directional sync entries + dispatch wiring (source-level).
local function read(path)
    local f = assert(io.open(path, "r"))
    local body = f:read("*a"); f:close(); return body
end
local main = read("main.lua")
assert(main:find('text = _("sync：本地→云端")', 1, true), "upload menu entry")
assert(main:find('text = _("sync：云端→本地")', 1, true), "download menu entry")
assert(not main:find('text = _("手动同步当前书籍")', 1, true),
    "old manual-sync menu entry must be gone")
assert(main:find('self:syncDirection("upload")', 1, true))
assert(main:find('self:syncDirection("download")', 1, true))
assert(main:find("function WeReadSync:syncDirection(direction)", 1, true))
assert(main:find("force_upload = true", 1, true), "upload dispatch")
assert(main:find("explicit_cloud_pull = true", 1, true), "download dispatch")
assert(main:find("本地进度已同步到云端", 1, true), "upload success toast")
local bridge = read("weread_sync/simpleui_bridge.lua")
assert(bridge:find('"weread_sync_upload"', 1, true))
assert(bridge:find('"weread_sync_download"', 1, true))
assert(bridge:find('host.syncDirection, host, "upload"', 1, true))
assert(bridge:find('host.syncDirection, host, "download"', 1, true))
assert(not bridge:find('"weread_sync_now"', 1, true), "old quick action gone")
print("menu_sync_spec: OK")
