-- source_offset_spec: visible snippet -> raw XHTML source offset (UTF-16
-- code units), the unit WeRead uses for chapterOffset/co.
local SourceOffset = require("weread_sync/source_offset")

-- Synthetic chapter: head/style skipped, entities decoded, tags counted
-- in the source offset but not in the visible text.
local xhtml = "<html><head><title>标题不应计入</title>"
    .. "<style>.a{color:red}</style></head><body>"
    .. "<p class=\"x\">第一段 &amp; 符号。</p>"
    .. "<p>每张桌子早坐满了人，三三两两。</p>"
    .. "</body></html>"
local hit = assert(SourceOffset.find(xhtml, "每张桌子早坐满了人"))
local expect_src = SourceOffset.utf16_len(xhtml:sub(1, xhtml:find("每张桌子", 1, true) - 1))
assert(hit.source_offset == expect_src,
    string.format("source offset %s ~= %s", hit.source_offset, expect_src))
assert(hit.visible_offset == 7, "visible chars before snippet")
assert(hit.visible_total == 7 + 15)
assert(hit.source_total == SourceOffset.utf16_len(xhtml))

-- Whitespace in the snippet does not matter.
local hit2 = assert(SourceOffset.find(xhtml, "每张桌子 早坐满了人"))
assert(hit2.source_offset == hit.source_offset)

-- Too-short or missing snippets return nil (caller falls back).
assert(SourceOffset.find(xhtml, "每张") == nil)
assert(SourceOffset.find(xhtml, "不存在的句子在这里啊") == nil)

-- UTF-16 surrogate pairs count as two code units.
assert(SourceOffset.utf16_len("a𐀀b") == 4)
assert(SourceOffset.utf16_len("中文") == 2)

-- locate() scans chapter files in order and reports the path.
local located = assert(SourceOffset.locate({
    { path = "a.html", content = "<body><p>无关内容无关内容</p></body>" },
    { path = "b.html", content = xhtml },
}, "每张桌子早坐满了人"))
assert(located.path == "b.html")

-- Real-book regression (optional): WEREAD_TEST_EPUB=/path/孽子.epub
-- Cloud summary sentence is at raw source offset 45014 in chapter file
-- text/part0000_split_008.html; catalog wordCount for that chapter is
-- 67508 and non-whitespace visible length must be within 1% of it.
local epub_path = os.getenv("WEREAD_TEST_EPUB")
if epub_path and epub_path ~= "" then
    local Epub = require("weread_sync/epub")
    local files = assert(Epub.chapter_files(epub_path))
    local real = assert(SourceOffset.locate(files, "每张桌子早坐满了人，三三两两"))
    assert(real.path == "text/part0000_split_008.html", tostring(real.path))
    assert(real.source_offset == 45014,
        "real source offset " .. tostring(real.source_offset) .. " ~= 45014")
    assert(math.abs(real.visible_total - 67508) / 67508 < 0.01,
        "visible total " .. real.visible_total .. " vs wordCount 67508")
    print("source_offset_spec: real EPUB OK, visible_total=" .. real.visible_total)
end

print("source_offset_spec: OK")
