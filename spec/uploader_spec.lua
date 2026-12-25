local Uploader = require("weread_sync/uploader")
local json = require("json")

local function encode(value) return json.encode(value) end
local function decode(value) return json.decode(value) end

local context = {
    book_id = "BOOK-1",
    reader_url = "https://weread.qq.com/web/reader/BOOK-1",
    app_id = "test-app",
    psvts = "session-psvts",
    pclts = "session-pclts",
    token = "reader-token",
    chapters = {
        { chapterUid = 101, chapterIdx = 0, wordCount = 1000, title = "Chapter 1" },
    },
}
local position = { fraction = 0.4, percent = 40 }

local function make_client(responses)
    local client = { calls = {}, renew_calls = 0 }
    function client:requestAsync(url, options, callback)
        assert(url == "https://weread.qq.com/web/book/read")
        local payload = decode(options.body)
        self.calls[#self.calls + 1] = payload
        local response = table.remove(responses, 1)
        callback(response, nil, 200)
    end
    function client:renewCookieAsync(callback)
        self.renew_calls = self.renew_calls + 1
        callback(true)
    end
    return client
end

local function make_context(fetch)
    return { fetch = fetch or function(_, book_id, callback)
        assert(book_id == "BOOK-1")
        callback(context)
    end }
end

-- Happy path: enter-read first, then report with real elapsed time.
local client = make_client({
    '{"succ":true,"synckey":"enter"}',
    '{"succ":true,"synckey":"accepted"}',
})
local uploader = Uploader:new(make_context(), client)
local result, upload_err
assert(uploader:upload("BOOK-1", position, function(value, err)
    result, upload_err = value, err
end, { elapsed_seconds = 456 }))
assert(result, upload_err)
assert(result.accepted == true and result.rt == 456)
assert(#client.calls == 2)
assert(client.calls[1].b ~= nil and client.calls[1].ps == "session-psvts")
assert(client.calls[2].rt == 456 and client.calls[2].pr == 40)
assert(client.calls[1].rt == nil)
assert(client.calls[2].c ~= nil and client.calls[2].ci == 0)
assert(uploader.busy == false)

-- Outer synckey takes precedence over a nested data object, as upstream does.
local outer_synckey_client = make_client({
    '{"synckey":"enter","data":{"errCode":9}}',
    '{"data":{"succ":true}}',
})
local outer_result
Uploader:new(make_context(), outer_synckey_client):upload(
    "BOOK-1", position, function(value) outer_result = value end)
assert(outer_result and #outer_synckey_client.calls == 2)

-- A rejected enter-read must stop before the progress request.
local enter_reject_client = make_client({'{"errCode":1,"errMsg":"rejected"}'})
local enter_result, enter_err
local enter_uploader = Uploader:new(make_context(), enter_reject_client)
enter_uploader:upload("BOOK-1", position, function(value, err)
    enter_result, enter_err = value, err
end)
assert(enter_result == nil and enter_err:find("enter_read_rejected", 1, true))
assert(#enter_reject_client.calls == 1 and enter_uploader.busy == false)

-- A rejected progress report must never be reported as success.
local report_reject_client = make_client({
    '{"succ":true}', '{"errcode":403,"errmsg":"denied"}',
})
local report_result, report_err
local report_uploader = Uploader:new(make_context(), report_reject_client)
report_uploader:upload("BOOK-1", position, function(value, err)
    report_result, report_err = value, err
end)
assert(report_result == nil and report_err:find("progress_report_rejected", 1, true))
assert(#report_reject_client.calls == 2 and report_uploader.busy == false)

-- Reader-context failure may renew once; failed renewal ends cleanly.
local failed_renew_client = make_client({})
function failed_renew_client:renewCookieAsync(callback)
    self.renew_calls = self.renew_calls + 1
    callback(nil, "expired_session")
end
local failed_renew_context = make_context(function(_, _, callback)
    callback(nil, "reader_page_failed: expired")
end)
local renew_result, renew_err
local renew_uploader = Uploader:new(failed_renew_context, failed_renew_client)
renew_uploader:upload("BOOK-1", position, function(value, err)
    renew_result, renew_err = value, err
end)
assert(renew_result == nil and renew_err:find("cookie_renewal_failed", 1, true))
assert(failed_renew_client.renew_calls == 1 and #failed_renew_client.calls == 0)
assert(renew_uploader.busy == false)

-- Concurrent calls are rejected while the first fetch is still pending.
local pending_fetch
local delayed_context = make_context(function(_, _, callback) pending_fetch = callback end)
local delayed_client = make_client({
    '{"succ":true}', '{"succ":true}',
})
local delayed_uploader = Uploader:new(delayed_context, delayed_client)
local first_done, second_err
delayed_uploader:upload("BOOK-1", position, function(value) first_done = value end)
local accepted_second = delayed_uploader:upload("BOOK-1", position, function(_, err)
    second_err = err
end)
assert(accepted_second == false and second_err == "upload_busy")
pending_fetch(context)
assert(first_done and delayed_uploader.busy == false)
assert(#delayed_client.calls == 2)

-- Synchronous exceptions must release the busy guard and return a clear error.
local throwing_context = { fetch = function() error("context exploded") end }
local throwing_context_uploader = Uploader:new(throwing_context, make_client({}))
local thrown_context_result, thrown_context_err
throwing_context_uploader:upload("BOOK-1", position, function(value, err)
    thrown_context_result, thrown_context_err = value, err
end)
assert(thrown_context_result == nil)
assert(thrown_context_err:find("reader_context_exception", 1, true))
assert(throwing_context_uploader.busy == false)

local throwing_client = {
    requestAsync = function() error("socket unavailable") end,
    renewCookieAsync = function(_, callback) callback(true) end,
}
local throwing_request_uploader = Uploader:new(make_context(), throwing_client)
local thrown_request_result, thrown_request_err
throwing_request_uploader:upload("BOOK-1", position, function(value, err)
    thrown_request_result, thrown_request_err = value, err
end)
assert(thrown_request_result == nil)
assert(thrown_request_err:find("enter_read_request_exception", 1, true))
assert(throwing_request_uploader.busy == false)

local mismatched_context = {}
for key, value in pairs(context) do mismatched_context[key] = value end
mismatched_context.book_id = "OTHER-BOOK"
local mismatch_uploader = Uploader:new(make_context(function(_, _, callback)
    callback(mismatched_context)
end), make_client({}))
local mismatch_result, mismatch_err
mismatch_uploader:upload("BOOK-1", position, function(value, err)
    mismatch_result, mismatch_err = value, err
end)
assert(mismatch_result == nil and mismatch_err == "context_book_id_mismatch")
assert(mismatch_uploader.busy == false)

local renewal_throw_context = make_context(function(_, _, callback)
    callback(nil, "reader_page_failed: expired")
end)
local renewal_throw_client = {
    requestAsync = function() error("must not post") end,
    renewCookieAsync = function() error("renewal crashed") end,
}
local renewal_throw_uploader = Uploader:new(renewal_throw_context, renewal_throw_client)
local renewal_throw_result, renewal_throw_err
renewal_throw_uploader:upload("BOOK-1", position, function(value, err)
    renewal_throw_result, renewal_throw_err = value, err
end)
assert(renewal_throw_result == nil)
assert(renewal_throw_err:find("cookie_renewal_exception", 1, true))
assert(renewal_throw_uploader.busy == false)

print("uploader_spec: OK")
