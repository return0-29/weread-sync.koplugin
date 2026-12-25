-- KOReader local reading-position adapter.
-- Extracts whole-book percentage, chapter-level TOC range & chapter fraction,
-- and an optional short text snippet for high-precision WeRead progress sync.
local Position = {}

local function clamp(value, lo, hi)
    lo = lo or 0
    hi = hi or 1
    return math.max(lo, math.min(hi, value))
end

local function normalize_snippet(text)
    if type(text) ~= "string" then return "" end
    local s = text:gsub("[%s%p]+", "")
    return s
end

-- Extract a flat, sorted list of TOC entries with { title, start_page, end_page }.
local function extract_toc(ui, total_pages)
    if not ui or not total_pages or total_pages <= 0 then return nil end
    local raw
    if ui.document and type(ui.document.getToc) == "function" then
        local ok, toc = pcall(ui.document.getToc, ui.document)
        if ok and type(toc) == "table" and #toc > 0 then
            raw = toc
        end
    end
    if not raw and ui.toc and type(ui.toc.getTocTicksFlattened) == "function" then
        local ok, ticks = pcall(ui.toc.getTocTicksFlattened, ui.toc)
        if ok and type(ticks) == "table" and #ticks > 0 then
            raw = {}
            for _, p in ipairs(ticks) do
                local page = tonumber(p)
                if page then
                    local title = ""
                    if type(ui.toc.getTocTitleByPage) == "function" then
                        local ok_t, t = pcall(ui.toc.getTocTitleByPage, ui.toc, page)
                        if ok_t and type(t) == "string" then title = t end
                    end
                    raw[#raw + 1] = { title = title, page = page }
                end
            end
        end
    end
    if not raw or #raw == 0 then return nil end

    local entries = {}
    for _, item in ipairs(raw) do
        if type(item) == "table" then
            local page = tonumber(item.page)
            local title = tostring(item.title or "")
            if page and page >= 1 and page <= total_pages then
                entries[#entries + 1] = {
                    title = title,
                    start_page = math.floor(page),
                }
            end
        end
    end
    if #entries == 0 then return nil end

    table.sort(entries, function(a, b)
        if a.start_page ~= b.start_page then
            return a.start_page < b.start_page
        end
        return a.title < b.title
    end)

    -- Deduplicate entries starting on the exact same page (keep the first non-empty title).
    local deduped = {}
    for _, e in ipairs(entries) do
        local last = deduped[#deduped]
        if last and last.start_page == e.start_page then
            if last.title == "" and e.title ~= "" then
                last.title = e.title
            end
        else
            deduped[#deduped + 1] = e
        end
    end

    for i, e in ipairs(deduped) do
        local next_entry = deduped[i + 1]
        if next_entry then
            e.end_page = math.max(e.start_page, next_entry.start_page - 1)
        else
            e.end_page = total_pages
        end
    end
    return deduped
end

local function find_current_chapter(toc_entries, current_page)
    if type(toc_entries) ~= "table" or #toc_entries == 0 or not current_page then
        return nil
    end
    local selected
    for _, e in ipairs(toc_entries) do
        if current_page >= e.start_page then
            selected = e
        else
            break
        end
    end
    return selected
end

-- Safely read plain text of a single page across KOReader document engines.
local function get_page_text(document, page, total_pages)
    if not document or not page then return nil end
    if type(document.getPageText) == "function" then
        local ok, text = pcall(document.getPageText, document, page)
        if ok and type(text) == "string" and text ~= "" then
            return text
        end
    end
    -- Fallback for crengine / EPUB documents using XPointers.
    if type(document.getPageXPointer) == "function"
        and type(document.getTextFromXPointers) == "function" then
        local ok_s, start_xp = pcall(document.getPageXPointer, document, page)
        local ok_e, end_xp = false, nil
        if not total_pages or page < total_pages then
            ok_e, end_xp = pcall(document.getPageXPointer, document, page + 1)
        end
        if ok_s and start_xp then
            local ok_t, text = pcall(document.getTextFromXPointers, document, start_xp, ok_e and end_xp or start_xp)
            if ok_t and type(text) == "string" and text ~= "" then
                return text
            end
        end
    end
    return nil
end

local function extract_page_snippet(document, page, total_pages)
    local text = get_page_text(document, page, total_pages)
    if not text then return nil end
    local cleaned = text:gsub("^%s+", ""):gsub("%s+$", ""):gsub("%s+", " ")
    if cleaned == "" then return nil end
    -- Take up to 60 bytes (~20 CJK chars) without cutting mid-UTF-8 character.
    local ok, Protocol = pcall(require, "weread_sync/protocol")
    if ok and type(Protocol) == "table" and type(Protocol.utf8_substr) == "function" then
        return Protocol.utf8_substr(cleaned, 20)
    end
    return cleaned:sub(1, 40)
end

function Position.fromUI(ui)
    if not ui or not ui.document then
        return nil, "no_open_document"
    end
    local document = ui.document
    if type(ui.getCurrentPage) ~= "function"
        or type(document.getPageCount) ~= "function" then
        return nil, "page_position_unavailable"
    end

    local ok_page, current_page = pcall(ui.getCurrentPage, ui)
    local ok_total, total_pages = pcall(document.getPageCount, document)
    current_page = ok_page and tonumber(current_page) or nil
    total_pages = ok_total and tonumber(total_pages) or nil

    if not current_page or not total_pages or total_pages <= 0 then
        return nil, "invalid_page_position"
    end

    local fraction = clamp(current_page / total_pages, 0, 1)
    -- Finer local percent for rolling (crengine) documents: layout
    -- position of the current xpointer over total document height.
    -- Paging documents keep page/total.
    local xpointer, pos, doc_height
    if type(document.getXPointer) == "function"
        and type(document.getPosFromXPointer) == "function"
        and type(document.info) == "table" then
        doc_height = tonumber(document.info.doc_height)
        local ok_xp, xp = pcall(document.getXPointer, document)
        if ok_xp and xp ~= nil then
            xpointer = xp
            local ok_pos, pos_y = pcall(document.getPosFromXPointer, document, xp)
            if ok_pos then pos = tonumber(pos_y) end
        end
        if pos and doc_height and doc_height > 0 then
            fraction = clamp(pos / doc_height, 0, 1)
        end
    end
    local toc_entries = extract_toc(ui, total_pages)
    local chapter = find_current_chapter(toc_entries, current_page)
    local chapter_title, chapter_start_page, chapter_end_page, chapter_fraction
    if chapter then
        chapter_title = chapter.title
        chapter_start_page = chapter.start_page
        chapter_end_page = chapter.end_page
        local span = math.max(1, chapter.end_page - chapter.start_page)
        if chapter.end_page <= chapter.start_page then
            chapter_fraction = 0
        else
            chapter_fraction = clamp((current_page - chapter.start_page) / span, 0, 1)
        end
    end

    -- Exact upload offset: locate the page snippet in the local EPUB
    -- chapter XHTML and convert to WeRead's raw source offset unit.
    -- Chapter files are cached per book; failure leaves fields nil and
    -- the report layer falls back to the word-count estimate.
    local snippet = extract_page_snippet(document, current_page, total_pages)
    local source_offset, source_visible_total, source_path
    if snippet and type(document.file) == "string"
        and document.file:lower():match("%.epub$") then
        local ok_e, Epub = pcall(require, "weread_sync/epub")
        local ok_s, SourceOffset = pcall(require, "weread_sync/source_offset")
        if ok_e and ok_s then
            if Position._epub_cache_path ~= document.file then
                local ok_f, files = pcall(Epub.chapter_files, document.file)
                Position._epub_cache = ok_f and files or nil
                Position._epub_cache_path = document.file
            end
            if Position._epub_cache then
                local ok_h, hit = pcall(SourceOffset.locate,
                    Position._epub_cache, snippet)
                if ok_h and hit then
                    source_offset = hit.source_offset
                    source_visible_total = hit.visible_total
                    source_path = hit.path
                end
            end
        end
    end

    return {
        fraction = fraction,
        percent = fraction * 100,
        current_page = current_page,
        total_pages = total_pages,
        file_path = document.file,
        toc_entries = toc_entries,
        chapter_title = chapter_title,
        chapter_start_page = chapter_start_page,
        chapter_end_page = chapter_end_page,
        chapter_fraction = chapter_fraction,
        snippet = snippet,
        source_offset = source_offset,
        source_visible_total = source_visible_total,
        source_path = source_path,
        xpointer = xpointer,
        pos = pos,
        doc_height = doc_height,
    }
end

function Position.gotoFraction(ui, fraction)
    if not ui or not ui.document then
        return nil, "no_open_document"
    end
    fraction = tonumber(fraction)
    if not fraction or fraction < 0 or fraction > 1 then
        return nil, "fraction_out_of_range"
    end
    local Event = require("ui/event")
    ui:handleEvent(Event:new("GotoPercent", fraction * 100))
    return true
end

function Position.gotoXPointer(ui, xpointer)
    if not ui or not ui.document then
        return nil, "no_open_document"
    end
    if xpointer == nil or xpointer == "" then
        return nil, "xpointer_required"
    end
    local Event = require("ui/event")
    ui:handleEvent(Event:new("GotoLink", { xpointer = xpointer }))
    return true
end

function Position.gotoPage(ui, page)
    if not ui or not ui.document then
        return nil, "no_open_document"
    end
    page = tonumber(page)
    local document = ui.document
    if not page or page < 1 or type(document.getPageCount) ~= "function" then
        return nil, "invalid_page"
    end
    local ok, total_pages = pcall(document.getPageCount, document)
    total_pages = ok and tonumber(total_pages) or nil
    if not total_pages or page > total_pages then
        return nil, "page_out_of_range"
    end
    page = math.floor(page + 0.5)
    local Event = require("ui/event")
    ui:handleEvent(Event:new("GotoPage", page))
    return true
end

--- Search a small page window around target_page for the cloud summary snippet
-- so cloud-to-local jumps land on the exact page whenever possible.
function Position.gotoSummaryNearPage(ui, target_page, summary, window)
    if not ui or not ui.document then
        return nil, "no_open_document"
    end
    target_page = tonumber(target_page)
    if not target_page then
        return nil, "invalid_page"
    end
    local document = ui.document
    local ok_t, total_pages = pcall(document.getPageCount, document)
    total_pages = ok_t and tonumber(total_pages) or nil
    if not total_pages or total_pages <= 0 then
        return Position.gotoPage(ui, target_page)
    end
    target_page = clamp(math.floor(target_page + 0.5), 1, total_pages)
    local needle = normalize_snippet(summary)
    -- Only attempt window search when summary has meaningful text (>= 12 bytes, ~4+ CJK chars).
    local can_read_text = (type(document.getPageText) == "function")
        or (type(document.getPageXPointer) == "function" and type(document.getTextFromXPointers) == "function")
    if #needle >= 12 and can_read_text then
        -- Use a short prefix so minor truncation/punctuation differences still match.
        local key = needle
        local ok_p, Protocol = pcall(require, "weread_sync/protocol")
        if ok_p and type(Protocol) == "table" and type(Protocol.utf8_substr) == "function" then
            key = Protocol.utf8_substr(needle, 10)
        end
        if #key >= 9 then
            local radius = math.max(1, math.min(6, tonumber(window) or 4))
            local order = { target_page }
            for d = 1, radius do
                if target_page + d <= total_pages then order[#order + 1] = target_page + d end
                if target_page - d >= 1 then order[#order + 1] = target_page - d end
            end
            for _, p in ipairs(order) do
                local text = get_page_text(document, p, total_pages)
                if text and normalize_snippet(text):find(key, 1, true) then
                    local ok_l, logger = pcall(require, "logger")
                    if ok_l and logger and logger.dbg then
                        logger.dbg("weread_sync: summary anchor matched page", p, "target", target_page)
                    end
                    return Position.gotoPage(ui, p), nil, p
                end
            end
            local ok_l, logger = pcall(require, "logger")
            if ok_l and logger and logger.dbg then
                logger.dbg("weread_sync: summary anchor missed in window around page", target_page)
            end
        end
    end
    local ok, err = Position.gotoPage(ui, target_page)
    return ok, err, target_page
end

return Position
