local Mapper = require("weread_sync/position_mapper")

local chapters = {
    { chapterUid = 11, chapterIdx = 0, wordCount = 100, title = "第一章" },
    { chapterUid = 12, chapterIdx = 1, wordCount = 300, title = "第二章" },
    { chapterUid = 13, chapterIdx = 2, wordCount = 100, title = "第三章" },
}

local first, first_err = Mapper.localToRemote(chapters, 0)
assert(first, tostring(first_err))
assert(first.chapter_uid == "11" and first.chapter_offset == 0) -- uid kept as string

local middle = assert(Mapper.localToRemote(chapters, 0.5))
assert(middle.chapter_uid == "12")
assert(middle.chapter_idx == 1)
assert(middle.chapter_offset == 150)
assert(middle.percent == 50)

local last = assert(Mapper.localToRemote(chapters, 1))
assert(last.chapter_uid == "13" and last.chapter_offset == 100)

local with_cover = {
    { chapterUid = 10, chapterIdx = 0, wordCount = 50, title = "封面" },
    { chapterUid = 11, chapterIdx = 1, wordCount = 100, title = "第一章" },
    { chapterUid = 12, chapterIdx = 2, wordCount = 100, title = "第二章" },
}
local after_cover = assert(Mapper.localToRemote(with_cover, 0))
assert(after_cover.chapter_uid == "11", "cover must not distort book progress mapping")

local missing, missing_err = Mapper.localToRemote({}, 0.5)
assert(missing == nil and missing_err == "chapter_catalog_empty")

-- Reverse mapping uses chapter coordinates rather than rounded whole-book percent.
local remote = assert(Mapper.remoteToLocal(chapters, {
    chapter_uid = 12,
    chapter_idx = 1,
    chapter_offset = 75,
}))
assert(math.abs(remote.fraction - 0.35) < 0.000001)
assert(remote.source == "chapter_coordinates")

-- UID is preferred; chapter index is a fallback when UID is absent or unknown.
local by_index = assert(Mapper.remoteToLocal(chapters, {
    chapter_uid = "unknown",
    chapter_idx = 2,
    chapter_offset = 25,
}))
assert(math.abs(by_index.fraction - 0.85) < 0.000001)

local unknown = Mapper.remoteToLocal(chapters, {
    chapter_uid = "unknown", chapter_idx = 99, chapter_offset = 10,
})
assert(unknown == nil)

print("position_mapper_spec: OK")
