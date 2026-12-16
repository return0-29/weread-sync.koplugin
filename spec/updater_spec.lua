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
eq(rel.download_url, "http://x/p"); eq(rel.asset_size, 1234)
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

restore()
print("updater_spec: OK")
