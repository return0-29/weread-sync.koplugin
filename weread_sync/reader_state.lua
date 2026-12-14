-- Parse the Web Reader bootstrap state.
-- The chapter catalog and cloud position remain sourced from the official
-- Skill Gateway. This parser only extracts session-bound reader fields.
local ReaderState = {}

local function decode_json(text, decoder)
    if type(decoder) ~= "function" then return nil end
    local ok, value = pcall(decoder, text)
    if ok and type(value) == "table" then return value end
    return nil
end

local function html_field(html, name)
    -- Narrow fallback matching the upstream parser; never execute page scripts.
    local pattern = '"' .. name .. '"%s*:%s*"([^"]*)"'
    return html:match(pattern)
end

function ReaderState.extract(html, decoder)
    if type(html) ~= "string" or html == "" then
        return nil, "empty_reader_page"
    end

    local reader
    local encoded = html:match(
        [[window%.__INITIAL_STATE__%s*=%s*(.-)%s*;%s*%(function]]
    )
    if encoded then
        local initial = decode_json(encoded, decoder)
        if type(initial) == "table" and type(initial.reader) == "table" then
            reader = initial.reader
        end
    end

    reader = type(reader) == "table" and reader or {}
    local book_info = type(reader.bookInfo) == "table" and reader.bookInfo or {}
    local current_chapter = type(reader.currentChapter) == "table"
        and reader.currentChapter or {}
    local progress = type(reader.progress) == "table" and reader.progress or {}
    local progress_book = type(progress.book) == "table" and progress.book or progress

    local state = {
        book_id = book_info.bookId or html_field(html, "bookId")
            or html:match([["bookId"%s*:%s*(%d+)]]),
        title = book_info.title or html_field(html, "title"),
        author = book_info.author or html_field(html, "author"),
        psvts = reader.psvts or html_field(html, "psvts"),
        pclts = reader.pclts or html_field(html, "pclts"),
        token = reader.token or html_field(html, "token"),
        current_chapter = current_chapter,
        progress = progress_book,
    }

    if state.psvts == nil or tostring(state.psvts) == "" then
        return nil, "reader_psvts_missing"
    end
    state.psvts = tostring(state.psvts)
    return state
end

function ReaderState.applyToBook(book, state)
    local current_chapter = state.current_chapter or {}
    local progress = state.progress or {}
    book.chapter_uid = current_chapter.chapterUid or progress.chapterUid or book.chapter_uid
    book.chapter_idx = tonumber(current_chapter.chapterIdx or progress.chapterIdx)
        or tonumber(book.chapter_idx)
    book.chapter_offset = tonumber(current_chapter.chapterOffset or progress.chapterOffset)
        or tonumber(book.chapter_offset) or 0
    book.progress = tonumber(progress.progress) or tonumber(book.progress) or 0
    book.summary = progress.summary or book.summary or ""
    return book
end

return ReaderState
