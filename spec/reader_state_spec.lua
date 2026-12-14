local ReaderState = require("weread_sync/reader_state")

local function decode_fixture(_text)
    return {
        reader = {
            bookInfo = { bookId = "BOOK-1", title = "Fixture Book", author = "Author" },
            currentChapter = { chapterUid = 22, chapterIdx = 1, chapterOffset = 345 },
            progress = { book = { progress = 42, summary = "fixture" } },
            psvts = "psvts-value",
            pclts = "pclts-value",
            token = "reader-token",
        },
    }
end

local html = [[
<html><script>
window.__INITIAL_STATE__ = {"reader":{}};(function(){})();
</script></html>
]]
local state, err = ReaderState.extract(html, decode_fixture)
assert(state, err)
assert(state.book_id == "BOOK-1")
assert(state.psvts == "psvts-value")
assert(state.pclts == "pclts-value")
assert(state.token == "reader-token")
assert(state.current_chapter.chapterUid == 22)
assert(state.progress.progress == 42)

local fallback = [[
<html><script>
var data = {"bookId":"12345","title":"Fallback title",
"author":"Fallback author","psvts":"fallback-psvts",
"pclts":"fallback-pclts","token":"fallback-token"};
</script></html>
]]
local fallback_state, fallback_err = ReaderState.extract(fallback, nil)
assert(fallback_state, fallback_err)
assert(fallback_state.book_id == "12345")
assert(fallback_state.title == "Fallback title")
assert(fallback_state.psvts == "fallback-psvts")
assert(fallback_state.token == "fallback-token")

local missing, missing_err = ReaderState.extract('<html>login required</html>', nil)
assert(missing == nil)
assert(missing_err == "reader_psvts_missing")

local book = {}
ReaderState.applyToBook(book, state)
assert(book.chapter_uid == 22)
assert(book.chapter_idx == 1)
assert(book.chapter_offset == 345)
assert(book.progress == 42)
assert(book.summary == "fixture")

print("reader_state_spec: OK")
