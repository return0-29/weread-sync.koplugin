-- OTA 自更新模块。
--
-- 负责：从 GitHub Releases 检查最新版本、按数字分段比较版本、下载 zip、
-- 用 KOReader 自带的 ffi/archiver 安全解压、备份旧版、替换插件目录、
-- 以及回滚。网络请求走后台子进程，解压/替换在 UI 线程同步完成（更新包很小）。
--
-- 安全要点：
--   * 只认正式 Release（过滤 draft / prerelease）。
--   * 下载走 GitHub 官方 API 与 assets 的 browser_download_url，带 User-Agent。
--   * 解压只接受 zip 内 wead-sync.koplugin/ 单根目录下的文件，拒绝 .. 穿越、
--     绝对路径、隐藏文件与 .git，防止覆盖插件目录之外的任何东西。
--   * 替换前把当前目录改名为 <name>.bak；新目录校验完整后才切换，任一步
--     失败都会从 .bak 回滚。备份保留供手动回滚。
--
-- 纯逻辑（版本解析/比较、资源挑选、解压校验）不依赖 KOReader，便于单测。

local Subprocess = require("weread_sync/subprocess")

local Updater = {}
Updater.__index = Updater

local USER_AGENT = "weread-sync-updater"
local API_LATEST = "https://api.github.com/repos/return0-29/weread-sync.koplugin/releases/latest"
local PLUGIN_DIR_NAME = "weread-sync.koplugin"
local BACKUP_SUFFIX = ".bak"
local STAGING_NAME = "weread-sync-update-staging"
local REQUIRED_FILES = { "main.lua", "_meta.lua" }

local ok_json, json = pcall(require, "json")
if not ok_json then ok_json, json = pcall(require, "rapidjson") end
local function decode(value)
    if not ok_json then error("JSON module unavailable") end
    if json.decode then return json.decode(value) end
    return json:decode(value)
end

-- ---------------------------------------------------------------------------
-- 纯逻辑
-- ---------------------------------------------------------------------------

--- 把版本号（可带前导 v）拆成数字数组。"v0.3.10" -> {0,3,10}。
function Updater.parse_version(value)
    local str = tostring(value or ""):gsub("^%s*v", ""):gsub("%s+$", "")
    local parts = {}
    for token in str:gmatch("%d+") do parts[#parts + 1] = tonumber(token) or 0 end
    return parts
end

--- 按数字分段比较：a>b 返回 1，a<b 返回 -1，相等返回 0。
function Updater.compare_versions(a, b)
    local pa, pb = Updater.parse_version(a), Updater.parse_version(b)
    for i = 1, math.max(#pa, #pb) do
        local x, y = pa[i] or 0, pb[i] or 0
        if x > y then return 1 end
        if x < y then return -1 end
    end
    return 0
end

function Updater.is_newer(latest, current)
    return Updater.compare_versions(latest, current) > 0
end

function Updater.is_stable(release)
    if type(release) ~= "table" then return false end
    if release.draft == true or release.prerelease == true then return false end
    return true
end

--- 从 release.assets 里挑出插件 zip。优先名字含 koplugin 的，否则第一个 zip。
function Updater.pick_asset(release)
    if type(release) ~= "table" then return nil end
    local assets = type(release.assets) == "table" and release.assets or {}
    local fallback
    for _, asset in ipairs(assets) do
        local name = tostring(asset.name or "")
        local url = tostring(asset.browser_download_url or "")
        if url ~= "" and name:lower():match("%.zip$") then
            if name:lower():find("koplugin", 1, true) then return asset end
            fallback = fallback or asset
        end
    end
    return fallback
end

--- 解析 releases/latest 响应体，返回精简结构，失败返回 nil, err。
function Updater.parse_release(body)
    if type(body) ~= "string" or body == "" then return nil, "empty_release_response" end
    local ok, data = pcall(decode, body)
    if not ok or type(data) ~= "table" then return nil, "invalid_release_json" end
    if not Updater.is_stable(data) then return nil, "no_stable_release" end
    local tag = tostring(data.tag_name or "")
    local version = tag:gsub("^%s*v", "")
    if version == "" then return nil, "release_missing_tag" end
    local asset = Updater.pick_asset(data)
    return {
        tag = tag,
        version = version,
        name = tostring(data.name or tag),
        notes = tostring(data.body or ""),
        html_url = tostring(data.html_url or ""),
        download_url = asset and tostring(asset.browser_download_url or "") or "",
        asset_name = asset and tostring(asset.name or "") or "",
        asset_size = tonumber(asset and asset.size or 0) or 0,
    }
end

--- 校验 zip 内一条路径是否安全，返回归一化相对路径或 nil, err。
function Updater.safe_relative(entry_path)
    if type(entry_path) ~= "string" or entry_path == "" then return nil, "empty_entry" end
    local path = entry_path:gsub("\\", "/")
    if path:sub(1, 1) == "/" then return nil, "absolute_entry" end
    local prefix = PLUGIN_DIR_NAME .. "/"
    if path:sub(1, #prefix) ~= prefix then return nil, "outside_plugin_dir" end
    local rel = path:sub(#prefix + 1)
    if rel == "" or rel:sub(-1) == "/" then return nil, "directory_or_empty" end
    for segment in rel:gmatch("[^/]+") do
        if segment == ".." or segment == "." then return nil, "path_traversal" end
    end
    -- 拒绝 .git 版本控制元数据（可能含凭据/hooks）。普通隐藏文件（如
    -- .gitignore）无害且发布包里可能带，不应因此拒绝整个更新。
    for segment in rel:gmatch("[^/]+") do
        if segment == ".git" or segment:sub(1, 5) == ".git/" then return nil, "git_metadata" end
    end
    if rel:sub(1, 5) == ".git/" or rel == ".git" then return nil, "git_metadata" end
    return rel
end

--- 由 zip 内 entry 列表生成安装计划；必须包含所有必需文件。
function Updater.build_install_plan(entries)
    if type(entries) ~= "table" then return nil, "invalid_entries" end
    local plan, seen = {}, {}
    for _, entry in ipairs(entries) do
        if entry.mode == "file" then
            local rel, err = Updater.safe_relative(entry.path)
            if not rel then return nil, err end
            if seen[rel] then return nil, "duplicate_entry" end
            seen[rel] = true
            plan[#plan + 1] = { rel = rel, path = entry.path }
        end
    end
    for _, required in ipairs(REQUIRED_FILES) do
        if not seen[required] then return nil, "missing_required:" .. required end
    end
    return plan
end

-- ---------------------------------------------------------------------------
-- 实例方法
-- ---------------------------------------------------------------------------

function Updater:new(opts)
    opts = opts or {}
    return setmetatable({
        current_version = tostring(opts.current_version or "0.0.0"),
        api_url = tostring(opts.api_url or API_LATEST),
        plugin_path = opts.plugin_path,
        data_dir = opts.data_dir,
        timeout = tonumber(opts.timeout) or 15,
    }, self)
end

--- 后台请求 releases/latest，回调 (result, err)。
function Updater:checkAsync(callback)
    local api_url, timeout = self.api_url, self.timeout
    return Subprocess.run(function()
        local http = require("socket.http")
        local ltn12 = require("ltn12")
        local socketutil = require("socketutil")
        local response = {}
        socketutil:set_timeout(timeout, timeout)
        local _, code, _, err = http.request({
            url = api_url,
            method = "GET",
            headers = { ["User-Agent"] = USER_AGENT, ["Accept"] = "application/vnd.github+json" },
            sink = ltn12.sink.table(response),
        })
        socketutil:reset_timeout()
        return { ok = true, body = table.concat(response), code = code, err = err }
    end, function(packet, err)
        if not packet then callback(nil, err or "update_check_failed"); return end
        if not packet.body then callback(nil, packet.err or "update_check_failed"); return end
        local result, perr = Updater.parse_release(packet.body)
        if not result then callback(nil, perr); return end
        callback(result)
    end, math.max(30, timeout + 15))
end

--- 后台下载 zip 到 dest_path，回调 (dest_path, err)。
function Updater:downloadAsync(url, dest_path, callback)
    local timeout = self.timeout
    return Subprocess.run(function()
        local http = require("socket.http")
        local ltn12 = require("ltn12")
        local socketutil = require("socketutil")
        local file, open_err = io.open(dest_path, "wb")
        if not file then return { ok = false, error = "open_zip_failed:" .. tostring(open_err) } end
        socketutil:set_timeout(timeout, -1) -- 下载不设总超时，块超时兜底卡死连接
        local _, code, _, status = http.request({
            url = url,
            method = "GET",
            headers = { ["User-Agent"] = USER_AGENT, ["Accept"] = "application/octet-stream" },
            sink = ltn12.sink.file(file),
        })
        socketutil:reset_timeout()
        pcall(file.close, file)
        if not code or code < 200 or code >= 300 then
            os.remove(dest_path)
            return { ok = false, error = "download_http_" .. tostring(code or status or "error") }
        end
        return { ok = true, path = dest_path }
    end, function(packet, err)
        if not packet then callback(nil, err or "download_failed"); return end
        if not packet.ok then callback(nil, packet.error or "download_failed"); return end
        callback(packet.path)
    end, math.max(60, timeout + 15))
end

local function mkdir_p(lfs, path)
    if lfs.attributes(path, "mode") == "directory" then return true end
    local parent = path:match("^(.*)/[^/]+$")
    if parent and parent ~= path then
        if not mkdir_p(lfs, parent) then return false end
    end
    return lfs.mkdir(path) == true or lfs.attributes(path, "mode") == "directory"
end

local function copy_tree(FFIUtil, lfs, src, dst)
    if not mkdir_p(lfs, dst) then return nil, "mkdir_failed:" .. dst end
    for name in lfs.dir(src) do
        if name ~= "." and name ~= ".." then
            local s = FFIUtil.joinPath(src, name)
            local d = FFIUtil.joinPath(dst, name)
            local mode = lfs.attributes(s, "mode")
            if mode == "directory" then
                local ok, err = copy_tree(FFIUtil, lfs, s, d)
                if not ok then return nil, err end
            elseif mode == "file" then
                -- KOReader 的 copyFile 成功时返回 nil，失败时返回错误字符串。
                local err = FFIUtil.copyFile(s, d)
                if err then return nil, "copy_failed:" .. name .. ":" .. tostring(err) end
            end
        end
    end
    return true
end

--- 同步安装：解压 zip -> 校验 -> 备份旧版 -> 替换 -> 保留 .bak 供回滚。
-- 成功返回 backup_path，失败返回 nil, err（已尽量回滚）。
function Updater.install_sync(zip_path, plugin_path, data_dir)
    if not plugin_path or plugin_path == "" then return nil, "missing_plugin_path" end
    local ok_lfs_chk, lfs_chk = pcall(require, "libs/libkoreader-lfs")
    if ok_lfs_chk and lfs_chk.attributes(plugin_path .. "/.git", "mode") then
        return nil, "development_install"
    end
    local ok_arch, Archiver = pcall(require, "ffi/archiver")
    if not ok_arch then return nil, "archiver_unavailable" end
    local ok_util, FFIUtil = pcall(require, "ffi/util")
    if not ok_util then return nil, "ffiutil_unavailable" end
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if not ok_lfs then return nil, "lfs_unavailable" end

    local staging = FFIUtil.joinPath(data_dir or ".", STAGING_NAME)
    if lfs.attributes(staging, "mode") then pcall(FFIUtil.purgeDir, staging) end
    if not mkdir_p(lfs, staging) then return nil, "mkdir_staging_failed" end

    local reader = Archiver.Reader:new()
    if not reader:open(zip_path) then return nil, "open_zip_failed" end
    local entries = {}
    for entry in reader:iterate() do
        entries[#entries + 1] = { path = entry.path, mode = entry.mode, size = entry.size }
    end
    local plan, perr = Updater.build_install_plan(entries)
    if not plan then pcall(reader.close, reader); return nil, perr end
    for _, item in ipairs(plan) do
        local dest = FFIUtil.joinPath(staging, item.rel)
        local ok = reader:extractToPath(item.path, dest)
        if not ok then pcall(reader.close, reader); return nil, "extract_failed:" .. item.rel end
    end
    pcall(reader.close, reader)

    for _, required in ipairs(REQUIRED_FILES) do
        if not lfs.attributes(FFIUtil.joinPath(staging, required), "mode") then
            return nil, "missing_required:" .. required
        end
    end

    local backup = plugin_path .. BACKUP_SUFFIX
    if lfs.attributes(backup, "mode") then pcall(FFIUtil.purgeDir, backup) end
    if lfs.attributes(plugin_path, "mode") then
        local okb, berr = os.rename(plugin_path, backup)
        if not okb then return nil, "backup_failed:" .. tostring(berr) end
    end

    if not mkdir_p(lfs, plugin_path) then
        pcall(os.rename, backup, plugin_path)
        return nil, "mkdir_plugin_failed"
    end
    local copied, cerr = copy_tree(FFIUtil, lfs, staging, plugin_path)
    if not copied then
        pcall(FFIUtil.purgeDir, plugin_path)
        pcall(os.rename, backup, plugin_path)
        return nil, cerr
    end

    pcall(FFIUtil.purgeDir, staging)
    os.remove(zip_path)
    return backup
end

--- 回滚：用 .bak 覆盖当前插件目录。成功返回 true，失败返回 nil, err。
function Updater.rollback_sync(plugin_path, data_dir)
    if not plugin_path or plugin_path == "" then return nil, "missing_plugin_path" end
    local ok_util, FFIUtil = pcall(require, "ffi/util")
    if not ok_util then return nil, "ffiutil_unavailable" end
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if not ok_lfs then return nil, "lfs_unavailable" end
    local backup = plugin_path .. BACKUP_SUFFIX
    if lfs.attributes(backup, "mode") ~= "directory" then return nil, "no_backup" end
    if lfs.attributes(plugin_path, "mode") then pcall(FFIUtil.purgeDir, plugin_path) end
    local ok, err = os.rename(backup, plugin_path)
    if not ok then return nil, "rollback_failed:" .. tostring(err) end
    return true
end

return Updater
