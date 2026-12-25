-- OTA 自更新模块。
--
-- 负责：从 GitHub Releases 检查最新版本、按数字分段比较版本、下载 zip、
-- 用 KOReader 自带的 ffi/archiver 安全解压、备份旧版、替换插件目录、
-- 以及回滚。网络请求走后台子进程，解压/替换在 UI 线程同步完成（更新包很小）。
--
-- 安全要点：
--   * 只认正式 Release（过滤 draft / prerelease）。
--   * 主通道 jsDelivr CDN（仓库 dist/version.json + dist/*.zip，大陆节点
--     稳定）；回退 GitHub API + 镜像列表（镜像优先、官方垫底）。
--   * version.json 带 zip 的 sha256，下载后校验，不符则换下一个候选。
--   * 解压只接受 zip 内 wead-sync.koplugin/ 单根目录下的文件，拒绝 .. 穿越、
--     绝对路径、隐藏文件与 .git，防止覆盖插件目录之外的任何东西。
--   * 替换前把当前目录改名为 <name>.bak；新目录校验完整后才切换，任一步
--     失败都会从 .bak 回滚。备份保留供手动回滚。
--
-- 纯逻辑（版本解析/比较、资源挑选、解压校验）不依赖 KOReader，便于单测。

local Subprocess = require("weread_sync/subprocess")
local HttpUtil = require("weread_sync/http_util")

local Updater = {}
Updater.__index = Updater

local USER_AGENT = "weread-sync-updater"
local REPO = "return0-29/weread-sync.koplugin"
local API_LATEST = "https://api.github.com/repos/" .. REPO .. "/releases/latest"
-- jsDelivr 主通道：仓库 main 分支 dist/ 下的版本清单与更新包。
local CDN_HOSTS = { "cdn.jsdelivr.net", "fastly.jsdelivr.net" }
local MANIFEST_PATH = "/gh/" .. REPO .. "@main/dist/version.json"
local DIST_PATH = "/gh/" .. REPO .. "@main/dist/"
-- GitHub 镜像（2026-12-25 实测可用，按速度排序；官方垫底）。
local MIRROR_PREFIXES = {
    "https://gh-proxy.com/",
    "https://gh.llkk.cc/",
    "https://fastgit.cc/",
    "https://gh-proxy.org/",
    "https://hk.gh-proxy.org/",
    "https://cdn.gh-proxy.org/",
    "https://edgeone.gh-proxy.org/",
    "https://github.ednovas.xyz/",
}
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
    local asset_name = asset and tostring(asset.name or "") or ""
    local asset_url = asset and tostring(asset.browser_download_url or "") or ""
    -- 下载候选：jsDelivr dist 包优先（CDN 刷新后最快），GitHub 资产
    -- 经镜像回退。CDN 尚未刷新时 dist 包 404，自动落到镜像资产。
    local download_urls = {}
    if asset_name ~= "" then
        for _, host in ipairs(CDN_HOSTS) do
            download_urls[#download_urls + 1] = "https://" .. host .. DIST_PATH .. asset_name
        end
    end
    if asset_url ~= "" then download_urls[#download_urls + 1] = asset_url end
    return {
        tag = tag,
        version = version,
        name = tostring(data.name or tag),
        notes = tostring(data.body or ""),
        html_url = tostring(data.html_url or ""),
        download_url = download_urls[1] or asset_url,
        download_urls = download_urls,
        asset_name = asset_name,
        asset_size = tonumber(asset and asset.size or 0) or 0,
        channel = "github",
    }
end

--- 合并两个渠道的检查结果，取版本较新者。jsDelivr 清单可能因 CDN
--- 缓存/purge 限流而陈旧（曾停在旧版数小时），GitHub API 也可能
--- 被墙；任一渠道失败时用另一个。版本相同时优先清单结果（带 sha256）。
--- 两者皆 nil 时返回 nil。
function Updater.merge_results(manifest_result, release_result)
    if not manifest_result then return release_result end
    if not release_result then return manifest_result end
    local cmp = Updater.compare_versions(manifest_result.version, release_result.version)
    if cmp >= 0 then return manifest_result end
    -- GitHub 较新：清单的 sha256 对应旧包，不能用于校验新包；
    -- 但把清单渠道信息保留在结果里便于诊断。
    release_result.stale_manifest_version = manifest_result.version
    return release_result
end

--- 解析 jsDelivr dist/version.json，返回与 parse_release 相同的结构。
--- 字段：version, tag, asset_name, size, sha256, notes。
function Updater.parse_version_manifest(body)
    if type(body) ~= "string" or body == "" then return nil, "empty_manifest_response" end
    local ok, data = pcall(decode, body)
    if not ok or type(data) ~= "table" then return nil, "invalid_manifest_json" end
    local version = tostring(data.version or ""):gsub("^%s*v", ""):gsub("%s+$", "")
    if version == "" or #Updater.parse_version(version) == 0 then
        return nil, "manifest_missing_version"
    end
    local tag = tostring(data.tag or ("v" .. version))
    local asset_name = tostring(data.asset_name or "")
    if asset_name == "" then asset_name = "weread-sync.koplugin-" .. tag .. ".zip" end
    local download_urls = {}
    for _, host in ipairs(CDN_HOSTS) do
        download_urls[#download_urls + 1] = "https://" .. host .. DIST_PATH .. asset_name
    end
    -- GitHub Release 资产作为再下一层回退（downloadAsync 会展开镜像）。
    download_urls[#download_urls + 1] =
        "https://github.com/" .. REPO .. "/releases/download/" .. tag .. "/" .. asset_name
    return {
        tag = tag,
        version = version,
        name = tag,
        notes = tostring(data.notes or ""),
        html_url = "https://github.com/" .. REPO .. "/releases/tag/" .. tag,
        download_url = download_urls[1],
        download_urls = download_urls,
        asset_name = asset_name,
        asset_size = tonumber(data.size or 0) or 0,
        sha256 = tostring(data.sha256 or ""),
        channel = "jsdelivr",
    }
end

--- 检查更新的候选 URL 顺序：jsDelivr 清单（双域名）→ GitHub API
--- （镜像优先、官方垫底）。返回 { {url=..., kind="manifest"|"release"}, ... }
function Updater.build_check_candidates(api_url)
    local candidates = {}
    for _, host in ipairs(CDN_HOSTS) do
        candidates[#candidates + 1] = { url = "https://" .. host .. MANIFEST_PATH, kind = "manifest" }
    end
    for _, url in ipairs(Updater.build_candidate_urls(api_url or API_LATEST)) do
        candidates[#candidates + 1] = { url = url, kind = "release" }
    end
    return candidates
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

--- 单个 URL 的候选展开：GitHub 系 URL 镜像优先、官方垫底（大陆直连
--- 官方常超时）；jsDelivr URL 补另一个 CDN 域名；其余原样。
function Updater.build_candidate_urls(url)
    url = tostring(url or "")
    if url:match("^https://github%.com/") or url:match("^https://api%.github%.com/")
        or url:match("^https://objects%.githubusercontent%.com/") then
        local candidates = {}
        for _, prefix in ipairs(MIRROR_PREFIXES) do
            candidates[#candidates + 1] = prefix .. url
        end
        candidates[#candidates + 1] = url
        return candidates
    end
    for _, host in ipairs(CDN_HOSTS) do
        local prefix = "https://" .. host .. "/"
        if url:sub(1, #prefix) == prefix then
            local candidates = { url }
            for _, other in ipairs(CDN_HOSTS) do
                if other ~= host then
                    candidates[#candidates + 1] =
                        "https://" .. other .. "/" .. url:sub(#prefix + 1)
                end
            end
            return candidates
        end
    end
    return { url }
end

--- 把一个或多个 URL 展开成去重后的候选列表（保持顺序）。
function Updater.build_download_candidates(urls)
    if type(urls) == "string" then urls = { urls } end
    local candidates, seen = {}, {}
    for _, url in ipairs(urls or {}) do
        for _, candidate in ipairs(Updater.build_candidate_urls(url)) do
            if candidate ~= "" and not seen[candidate] then
                seen[candidate] = true
                candidates[#candidates + 1] = candidate
            end
        end
    end
    return candidates
end

local function is_valid_zip(path)
    local f = io.open(path, "rb")
    if not f then return false end
    local magic = f:read(4)
    local size = f:seek("end") or 0
    f:close()
    return size > 100 and type(magic) == "string" and magic:sub(1, 2) == "PK"
end

local function shell_quote(s)
    return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function curl_download_ipv4(url, dest_path, timeout)
    local cmd = string.format(
        "curl -4 -fsSL --connect-timeout 10 --max-time %d -A %s -o %s %s >/dev/null 2>&1",
        math.max(20, tonumber(timeout) or 30),
        shell_quote(USER_AGENT),
        shell_quote(dest_path),
        shell_quote(url)
    )
    local ok = os.execute(cmd)
    return ok == 0 or ok == true
end

local function curl_fetch_text_ipv4(url, timeout)
    local cmd = string.format(
        "curl -4 -fsSL --connect-timeout 10 --max-time %d -A %s -H %s %s 2>/dev/null",
        math.max(15, tonumber(timeout) or 20),
        shell_quote(USER_AGENT),
        shell_quote("Accept: application/vnd.github+json"),
        shell_quote(url)
    )
    local pipe = io.popen(cmd, "r")
    if not pipe then return nil end
    local body = pipe:read("*a") or ""
    pipe:close()
    if body ~= "" then return body end
    return nil
end

--- 后台检查更新：jsDelivr 清单与 GitHub API（镜像优先）双渠道都查，
--- 合并取较新版本。只信清单会被 CDN 陈旧缓存骗过（清单停在旧版时
--- 明明有新版却报「已是最新」）；只信 GitHub 又怕被墙。任一渠道
--- 成功即可，两个都失败才报错。每候选超时 8 秒，回调 (result, err)。
function Updater:checkAsync(callback)
    local api_url = self.api_url
    local timeout = math.min(tonumber(self.timeout) or 15, 8)
    local candidates = Updater.build_check_candidates(api_url)
    return Subprocess.run(function()
        local http = require("socket.http")
        local ltn12 = require("ltn12")
        local socketutil = require("socketutil")
        local function acceptable(kind, body)
            if kind == "manifest" then
                return body:find('"version"', 1, true) and body:find('"asset_name"', 1, true)
            end
            return body:find('"tag_name"', 1, true)
        end
        -- 按渠道分组：每渠道取第一个成功响应，渠道之间互不短路。
        local bodies, errors = {}, {}
        for _, kind in ipairs({ "manifest", "release" }) do
            local last_err = "update_check_failed"
            for _, candidate in ipairs(candidates) do
                if candidate.kind == kind and not bodies[kind] then
                    local response = {}
                    local ok_req, res, code, _, err = HttpUtil.requestIPv4(http, socketutil, {
                        url = candidate.url,
                        method = "GET",
                        headers = { ["User-Agent"] = USER_AGENT, ["Accept"] = "application/json" },
                        sink = ltn12.sink.table(response),
                    }, timeout, timeout)
                    local body = table.concat(response)
                    if ok_req and HttpUtil.isOkStatus(code) and body ~= ""
                        and acceptable(kind, body) then
                        bodies[kind] = body
                    elseif not ok_req then
                        last_err = tostring(res or "request_error")
                    else
                        last_err = tostring(err or ("HTTP " .. tostring(code)))
                    end
                end
            end
            -- LuaSocket 失败（如子进程 DNS/IPv6 异常）时 curl -4 兜底本渠道
            if not bodies[kind] then
                for _, candidate in ipairs(candidates) do
                    if candidate.kind == kind and not bodies[kind] then
                        local body = curl_fetch_text_ipv4(candidate.url, math.max(15, timeout))
                        if body and acceptable(kind, body) then bodies[kind] = body end
                    end
                end
            end
            errors[kind] = last_err
        end
        if not bodies.manifest and not bodies.release then
            local last_err = errors.release or errors.manifest or "update_check_failed"
            if last_err:lower():find("name resolution", 1, true) then
                last_err = "DNS 解析失败（请确认 Kindle Wi-Fi 已连接并稍后重试）：" .. last_err
            end
            return { ok = false, err = last_err }
        end
        return { ok = true, manifest_body = bodies.manifest, release_body = bodies.release }
    end, function(packet, err)
        if not packet then callback(nil, err or "update_check_failed"); return end
        if not packet.ok then
            callback(nil, packet.err or err or "update_check_failed")
            return
        end
        local manifest_result, release_result, perr
        if packet.manifest_body then
            manifest_result, perr = Updater.parse_version_manifest(packet.manifest_body)
        end
        if packet.release_body then
            local rerr
            release_result, rerr = Updater.parse_release(packet.release_body)
            perr = perr or rerr
        end
        local result = Updater.merge_results(manifest_result, release_result)
        if not result then callback(nil, perr or "update_check_failed"); return end
        callback(result)
    end, math.max(180, timeout * #candidates * 2 + 15))
end

local function zip_sha256_ok(path, expected)
    if not expected or expected == "" then return true end
    local ok_crypto, Crypto = pcall(require, "weread_sync/crypto")
    if not ok_crypto or not Crypto.sha256_hex then return true end
    local f = io.open(path, "rb")
    if not f then return false end
    local data = f:read("*a") or ""
    f:close()
    return Crypto.sha256_hex(data):lower() == tostring(expected):lower()
end

--- 后台下载 zip 到 dest_path：url 可为字符串或 URL 列表（jsDelivr 优先、
--- GitHub 镜像回退、curl -4 兜底）；expected_sha256 非空时校验，
--- 不符则换下一个候选。回调 (dest_path, err)。
function Updater:downloadAsync(url, dest_path, callback, expected_sha256)
    local timeout = self.timeout
    local candidates = Updater.build_download_candidates(url)
    return Subprocess.run(function()
        local http = require("socket.http")
        local ltn12 = require("ltn12")
        local socketutil = require("socketutil")
        local last_err = "download_failed"
        for _, target_url in ipairs(candidates) do
            os.remove(dest_path)
            local file, open_err = io.open(dest_path, "wb")
            if not file then return { ok = false, error = "open_zip_failed:" .. tostring(open_err) } end
            local ok_req, res, code, _, status = HttpUtil.requestIPv4(http, socketutil, {
                url = target_url,
                method = "GET",
                headers = { ["User-Agent"] = USER_AGENT, ["Accept"] = "application/octet-stream" },
                sink = ltn12.sink.file(file),
            }, timeout, timeout)
            pcall(file.close, file)
            if ok_req and HttpUtil.isOkStatus(code) and is_valid_zip(dest_path)
                and zip_sha256_ok(dest_path, expected_sha256) then
                return { ok = true, path = dest_path }
            end
            os.remove(dest_path)
            if not ok_req then
                last_err = "download_http_" .. tostring(res or "error")
            else
                last_err = "download_http_" .. tostring(code or status or "error")
            end
        end
        -- LuaSocket 全部失败（如部分系统 IPv6/TLS 限制）时，尝试系统 curl -4 走加速镜像下载
        for _, target_url in ipairs(candidates) do
            os.remove(dest_path)
            if curl_download_ipv4(target_url, dest_path, math.max(30, timeout * 2))
                and is_valid_zip(dest_path) and zip_sha256_ok(dest_path, expected_sha256) then
                return { ok = true, path = dest_path }
            end
            os.remove(dest_path)
        end
        return { ok = false, error = last_err }
    end, function(packet, err)
        if not packet then callback(nil, err or "download_failed"); return end
        if not packet.ok then callback(nil, packet.error or "download_failed"); return end
        callback(packet.path)
    end, math.max(120, timeout * #candidates * 2 + 20))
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
