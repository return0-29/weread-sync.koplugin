-- Run every spec with KOReader's LuaJIT and library paths:
--   KR=/path/to/koreader luajit spec/run_all.lua
-- KR is the KOReader install dir (contains luajit, common/, frontend/).
-- Optional: WEREAD_TEST_EPUB=/path/book.epub enables the real-book
-- source-offset regression in source_offset_spec.
local kr = os.getenv("KR")
if kr and kr ~= "" then
    package.path = "./?.lua;" .. kr .. "/?.lua;" .. kr .. "/common/?.lua;"
        .. kr .. "/frontend/?.lua;" .. package.path
    package.cpath = kr .. "/common/?.so;" .. kr .. "/libs/?.so;"
        .. package.cpath
else
    package.path = "./?.lua;" .. package.path
end

local specs = {}
local pipe = io.popen("ls spec/*_spec.lua 2>/dev/null")
if pipe then
    for line in pipe:lines() do
        specs[#specs + 1] = line
    end
    pipe:close()
end
table.sort(specs)

local passed, failed = 0, {}
for _, spec in ipairs(specs) do
    -- Each spec in a subprocess: several stub package.preload entries.
    local cmd = string.format("KR=%q %s spec/run_one.lua %q",
        kr or "", os.getenv("LUAJIT") or (kr and (kr .. "/luajit")) or "luajit",
        spec)
    local ok = os.execute(cmd .. " >/dev/null 2>&1")
    if ok == true or ok == 0 then
        passed = passed + 1
        print("PASS " .. spec)
    else
        failed[#failed + 1] = spec
        print("FAIL " .. spec)
    end
end
print(string.format("specs: %d passed, %d failed", passed, #failed))
os.exit(#failed == 0 and 0 or 1)
