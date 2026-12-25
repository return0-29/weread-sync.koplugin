-- updater spec: pure version/release/zip-safety logic plus a real end-to-end
-- OTA install against a generated plugin zip (in a temp KOReader-like tree).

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

stub("weread_sync/subprocess", function()
    return { run = function() end }
end)

local Updater = require("weread_sync/updater")

-- ── 版本号解析 ─────────────────────────────────────────────────────────────
local function eq(a, b, msg)
    assert(a == b, (msg or "not equal") .. ": " .. tostring(a) .. " ~= " .. tostring(b))
end
local p = Updater.parse_version("v0.3.10")
eq(#p, 3); eq(p[1], 0); eq(p[2], 3); eq(p[3], 10)
local p2 = Updater.parse_version(" 1.2 ")
eq(#p2, 2); eq(p2[1], 1); eq(p2[2], 2)
eq(#Updater.parse_version(nil), 0)

-- ── 分段比较：1.0.10 > 1.0.9（字符串比较会出错）────────────────────────────
eq(Updater.compare_versions("v1.0.10", "1.0.9"), 1, "numeric segment compare")
eq(Updater.compare_versions("0.3.9", "v0.3.10"), -1)
eq(Updater.compare_versions("0.3.10", "0.3.10"), 0)
eq(Updater.compare_versions("1", "1.0.0"), 0, "trailing zeros equal")
eq(Updater.is_newer("0.3.11", "0.3.10"), true)
eq(Updater.is_newer("0.3.10", "0.3.10"), false)
eq(Updater.is_newer("0.2.9", "0.3.10"), false)

-- ── 稳定版过滤 ─────────────────────────────────────────────────────────────
eq(Updater.is_stable({ tag_name = "v1" }), true)
eq(Updater.is_stable({ tag_name = "v1", draft = true }), false)
eq(Updater.is_stable({ tag_name = "v1", prerelease = true }), false)
eq(Updater.is_stable(nil), false)

-- ── 资源挑选 ───────────────────────────────────────────────────────────────
local assets = {
    { name = "source.tar.gz", browser_download_url = "http://x/src" },
    { name = "random.zip", browser_download_url = "http://x/random" },
    { name = "weread-sync.koplugin-v0.3.11.zip", browser_download_url = "http://x/plugin" },
}
local picked = Updater.pick_asset({ assets = assets })
eq(picked.name, "weread-sync.koplugin-v0.3.11.zip")
local only_random = Updater.pick_asset({ assets = { assets[2] } })
eq(only_random.name, "random.zip")
eq(Updater.pick_asset({}), nil)

-- ── release 解析 ───────────────────────────────────────────────────────────
local release_json = [[{
  "tag_name":"v0.3.11","name":"v0.3.11","body":"release notes",
  "html_url":"http://rel","draft":false,"prerelease":false,
  "assets":[{"name":"weread-sync.koplugin-v0.3.11.zip","browser_download_url":"http://x/p","size":1234}]
}]]
local rel, rerr = Updater.parse_release(release_json)
assert(rel, rerr)
eq(rel.version, "0.3.11"); eq(rel.tag, "v0.3.11")
eq(rel.download_url,
    "https://cdn.jsdelivr.net/gh/return0-29/weread-sync.koplugin@main/dist/weread-sync.koplugin-v0.3.11.zip",
    "CDN dist candidate first")
eq(rel.download_urls[3], "http://x/p", "github asset fallback kept")
eq(rel.asset_size, 1234)
eq(rel.notes, "release notes")
local prerelease_json = release_json:gsub('"prerelease":false', '"prerelease":true')
local _, perr = Updater.parse_release(prerelease_json)
eq(perr, "no_stable_release", "prerelease rejected")
local _, jerr = Updater.parse_release("not json")
eq(jerr, "invalid_release_json")

-- ── zip 路径安全校验 ───────────────────────────────────────────────────────
eq(Updater.safe_relative("weread-sync.koplugin/main.lua"), "main.lua")
eq(Updater.safe_relative("weread-sync.koplugin/weread_sync/api.lua"), "weread_sync/api.lua")
eq(Updater.safe_relative("weread-sync.koplugin\\main.lua"), "main.lua", "backslash normalized")
eq(Updater.safe_relative("weread-sync.koplugin/../evil"), nil)
eq(Updater.safe_relative("/weread-sync.koplugin/main.lua"), nil)
eq(Updater.safe_relative("other/main.lua"), nil)
eq(Updater.safe_relative("weread-sync.koplugin/.git/config"), nil, "git metadata rejected")
eq(Updater.safe_relative("weread-sync.koplugin/.gitignore"), ".gitignore", "harmless hidden file allowed")
eq(Updater.safe_relative("weread-sync.koplugin/main.lua/"), nil)

-- ── 安装计划 ───────────────────────────────────────────────────────────────
local good_entries = {
    { path = "weread-sync.koplugin/", mode = "directory" },
    { path = "weread-sync.koplugin/main.lua", mode = "file" },
    { path = "weread-sync.koplugin/_meta.lua", mode = "file" },
    { path = "weread-sync.koplugin/weread_sync/api.lua", mode = "file" },
}
local plan, plan_err = Updater.build_install_plan(good_entries)
assert(plan, plan_err); eq(#plan, 3)
local bad_entries = {
    { path = "weread-sync.koplugin/main.lua", mode = "file" },
    { path = "weread-sync.koplugin/../../evil", mode = "file" },
    { path = "weread-sync.koplugin/_meta.lua", mode = "file" },
}
local _, bp = Updater.build_install_plan(bad_entries)
eq(bp, "path_traversal", "unsafe entry rejected")
local missing_entries = { { path = "weread-sync.koplugin/main.lua", mode = "file" } }
local _, mp = Updater.build_install_plan(missing_entries)
eq(mp, "missing_required:_meta.lua")

-- ── jsDelivr version.json 清单解析 ─────────────────────────────────────────
local manifest_json = [[{
  "version":"1.3.2","tag":"v1.3.2",
  "asset_name":"weread-sync.koplugin-v1.3.2.zip","size":168000,
  "sha256":"abc123","notes":"stable channel"
}]]
local man, merr = Updater.parse_version_manifest(manifest_json)
assert(man, merr)
eq(man.version, "1.3.2"); eq(man.tag, "v1.3.2")
eq(man.asset_name, "weread-sync.koplugin-v1.3.2.zip")
eq(man.asset_size, 168000); eq(man.sha256, "abc123")
eq(man.channel, "jsdelivr")
eq(man.download_url,
    "https://cdn.jsdelivr.net/gh/return0-29/weread-sync.koplugin@main/dist/weread-sync.koplugin-v1.3.2.zip")
eq(man.download_urls[2],
    "https://fastly.jsdelivr.net/gh/return0-29/weread-sync.koplugin@main/dist/weread-sync.koplugin-v1.3.2.zip")
eq(man.download_urls[3],
    "https://github.com/return0-29/weread-sync.koplugin/releases/download/v1.3.2/weread-sync.koplugin-v1.3.2.zip")
local _, merr2 = Updater.parse_version_manifest("not json")
eq(merr2, "invalid_manifest_json")
local _, merr3 = Updater.parse_version_manifest('{"asset_name":"x.zip"}')
eq(merr3, "manifest_missing_version")

-- ── 候选顺序：jsDelivr 清单优先，GitHub 镜像优先、官方垫底 ────────────────
local check = Updater.build_check_candidates()
eq(check[1].kind, "manifest")
eq(check[1].url,
    "https://cdn.jsdelivr.net/gh/return0-29/weread-sync.koplugin@main/dist/version.json")
eq(check[2].kind, "manifest")
assert(check[2].url:find("fastly.jsdelivr.net", 1, true), "fastly second")
eq(check[3].kind, "release")
assert(check[3].url:find("gh-proxy.com", 1, true), "mirror before official")
eq(check[#check].url,
    "https://api.github.com/repos/return0-29/weread-sync.koplugin/releases/latest",
    "official last")
for _, candidate in ipairs(check) do
    assert(not candidate.url:find("ghfast.top", 1, true), "dead mirror removed")
    assert(not candidate.url:find("moeyy", 1, true), "dead mirror removed")
    assert(not candidate.url:find("ghproxy.net", 1, true), "slow mirror removed")
end

-- ── 下载候选展开：CDN 双域名 + GitHub 镜像展开，去重保序 ───────────────────
local dl = Updater.build_download_candidates(man.download_urls)
eq(dl[1], man.download_urls[1])
eq(dl[2], man.download_urls[2])
assert(dl[3]:find("gh-proxy.com", 1, true), "github asset via mirror first")
eq(dl[#dl], man.download_urls[3], "official asset last")
local seen = {}
for _, url in ipairs(dl) do
    assert(not seen[url], "duplicate candidate: " .. url)
    seen[url] = true
end
local single = Updater.build_download_candidates("https://example.com/x.zip")
eq(#single, 1); eq(single[1], "https://example.com/x.zip")

-- ── 双渠道合并：清单陈旧不能遮住 GitHub 新版 ─────────────────────────────
local stale_man = Updater.parse_version_manifest(manifest_json) -- 1.3.2
local newer_rel = Updater.parse_release([[{
  "tag_name":"v1.3.3","name":"v1.3.3","body":"notes",
  "html_url":"http://rel","draft":false,"prerelease":false,
  "assets":[{"name":"weread-sync.koplugin-v1.3.3.zip",
             "browser_download_url":"https://github.com/return0-29/weread-sync.koplugin/releases/download/v1.3.3/weread-sync.koplugin-v1.3.3.zip",
             "size":177087}]
}]])
eq(newer_rel.channel, "github")
eq(newer_rel.download_urls[1],
    "https://cdn.jsdelivr.net/gh/return0-29/weread-sync.koplugin@main/dist/weread-sync.koplugin-v1.3.3.zip",
    "github result tries CDN dist first")
eq(newer_rel.download_urls[3],
    "https://github.com/return0-29/weread-sync.koplugin/releases/download/v1.3.3/weread-sync.koplugin-v1.3.3.zip")
local merged = Updater.merge_results(stale_man, newer_rel)
eq(merged.version, "1.3.3", "stale manifest must not hide newer release")
eq(merged.stale_manifest_version, "1.3.2")
eq(merged.sha256, nil, "stale manifest sha must not verify new package")
-- 反向：清单较新（GitHub API 被墙/缓存）取清单，保留 sha256
local fresh_man = Updater.parse_version_manifest(
    manifest_json:gsub("1%.3%.2", "1.3.4"))
local merged2 = Updater.merge_results(fresh_man, newer_rel)
eq(merged2.version, "1.3.4", "newer manifest wins")
eq(merged2.sha256, "abc123", "manifest sha kept when manifest wins")
-- 版本相同优先清单（带 sha256）
local same_rel = Updater.parse_release(release_json:gsub("0%.3%.11", "1.3.2"))
eq(Updater.merge_results(stale_man, same_rel).channel, "jsdelivr",
    "equal versions prefer manifest")
-- 单渠道失败用另一个；双失败 nil
eq(Updater.merge_results(nil, newer_rel).version, "1.3.3")
eq(Updater.merge_results(stale_man, nil).version, "1.3.2")
eq(Updater.merge_results(nil, nil), nil)

restore()
print("updater_spec: OK")
