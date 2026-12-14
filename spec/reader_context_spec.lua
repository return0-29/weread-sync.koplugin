local ReaderContext = require("weread_sync/reader_context")
local json = require("json")

local function make_api(progress, catalog_book_id, info_book_id)
    return {
        getBookInfoAsync = function(_, book_id, callback)
            callback({ bookId = info_book_id or book_id, title = "Gateway Book", author = "Gateway Author" })
        end,
        getChapterInfoAsync = function(_, book_id, callback)
            callback({
                book_id = catalog_book_id or book_id,
                chapters = {
                    { chapterUid = 100, chapterIdx = 0, title = "封面", wordCount = 50 },
                    { chapterUid = 101, chapterIdx = 1, title = "Chapter 1", wordCount = 1000 },
                    { chapterUid = 102, chapterIdx = 2, title = "Chapter 2", wordCount = 900 },
                },
                sync_key = "catalog-v1",
            })
        end,
        getProgressAsync = function(_, book_id, callback)
            callback(progress, progress and nil or "no_progress_record")
        end,
    }
end

local function make_web_client(book_id)
    return {
        requestAsync = function(_, url, options, callback)
            assert(url:find("/web/reader/", 1, true))
            assert(options.follow_redirects == true)
            local html = '<html><script>window.__INITIAL_STATE__ = '
                .. json.encode({
                    reader = {
                        bookInfo = {
                            bookId = book_id,
                            title = "Reader Book",
                            author = "Reader Author",
                        },
                        currentChapter = { chapterUid = 101, chapterIdx = 1, chapterOffset = 12 },
                        progress = { book = { progress = 12 } },
                        psvts = "psvts-fixture",
                        pclts = "pclts-fixture",
                        token = "reader-token",
                    },
                })
                .. ';(function(){})();</script></html>'
            callback(html, nil, 200, {}, url, {})
        end,
    }
end

-- Official-only path never calls the Web Reader.
local web_client_called = false
local cloud_context = ReaderContext:new(make_api({
    percent = 37,
    chapter_uid = 102,
    chapter_idx = 2,
    chapter_offset = 250,
    summary = "summary",
    update_time = 123456,
}), {
    requestAsync = function()
        web_client_called = true
        error("cloud-only path must not call Web Reader")
    end,
})
local received
cloud_context:fetchCloud("book-1", function(context, err)
    assert(context, err)
    received = context
end)
assert(received)
assert(received.percent == 37)
assert(received.chapter_uid == 102)
assert(received.chapter_title == "Chapter 2")
assert(received.cloud_progress_available == true)
assert(received.source == "official_gateway")
assert(web_client_called == false)

local no_progress
ReaderContext:new(make_api(nil), {}):fetchCloud("book-2", function(context, err)
    assert(context, err)
    no_progress = context
end)
assert(no_progress)
assert(no_progress.cloud_progress_available == false)
assert(no_progress.chapter_uid == 101, "cover must not be selected as first readable chapter")
assert(no_progress.percent == nil)

-- Full upload context combines Gateway book/catalog/progress with Web Reader session fields.
local full_context, full_err
ReaderContext:new(make_api({
    percent = 42,
    chapter_uid = 102,
    chapter_idx = 2,
    chapter_offset = 321,
    summary = "cloud summary",
    update_time = 98765,
}), make_web_client("BOOK-3")):fetch("BOOK-3", function(context, err)
    full_context, full_err = context, err
end)
assert(full_context, full_err)
assert(full_context.title == "Gateway Book")
assert(full_context.author == "Gateway Author")
assert(full_context.psvts == "psvts-fixture")
assert(full_context.pclts == "pclts-fixture")
assert(full_context.token == "reader-token")
assert(full_context.chapter_uid == 102)
assert(full_context.chapter_idx == 2)
assert(full_context.chapter_offset == 321)
assert(full_context.progress == 42)
assert(full_context.cloud_progress_available == true)

-- A mismatched Reader page must be rejected before an upload context is returned.
local mismatch_context, mismatch_err
ReaderContext:new(make_api(nil), make_web_client("WRONG-BOOK")):fetch("BOOK-4", function(context, err)
    mismatch_context, mismatch_err = context, err
end)
assert(mismatch_context == nil)
assert(mismatch_err == "reader_book_id_mismatch")

-- Gateway metadata and catalog responses must match the requested book id.
local info_mismatch, info_mismatch_err
ReaderContext:new(make_api(nil, nil, "WRONG-INFO"), make_web_client("BOOK-5")):fetch(
    "BOOK-5", function(context, err)
        info_mismatch, info_mismatch_err = context, err
    end)
assert(info_mismatch == nil and info_mismatch_err == "gateway_book_info_id_mismatch")

local catalog_mismatch, catalog_mismatch_err
ReaderContext:new(make_api(nil, "WRONG-CATALOG"), make_web_client("BOOK-6")):fetch(
    "BOOK-6", function(context, err)
        catalog_mismatch, catalog_mismatch_err = context, err
    end)
assert(catalog_mismatch == nil)
assert(catalog_mismatch_err == "gateway_chapter_catalog_book_id_mismatch")

print("reader_context_spec: OK")
