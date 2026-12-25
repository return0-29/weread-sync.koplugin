-- Build signed Web Reader upload payloads from a verified context and a
-- local reading position. Uses TOC chapter alignment when available and
-- falls back to whole-book /book/chapterinfo word counts.
local Protocol = require("weread_sync/protocol")
local PositionMapper = require("weread_sync/position_mapper")
local Report = {}

local function map_position(context, position)
    assert(type(context) == "table", "reader context required")
    assert(type(position) == "table", "local position required")
    assert(context.book_id, "book identity missing")
    assert(context.psvts and context.psvts ~= "", "reader psvts missing")

    local fraction = tonumber(position.fraction)
    if not fraction and position.percent ~= nil then
        fraction = tonumber(position.percent) / 100
    end
    local mapped, map_err = PositionMapper.localToRemote(context.chapters, fraction, position)
    assert(mapped, "cannot map local position: " .. tostring(map_err))
    -- Prefer a real snippet from the current local page if available.
    local summary = position.summary
    if (not summary or summary == "") and position.snippet and position.snippet ~= "" then
        summary = position.snippet
    end
    mapped.summary = tostring(summary or context.summary or "")
    -- co unit: WeRead chapterOffset is a raw XHTML source offset, not a
    -- word count. When the local EPUB chapter file was matched (its
    -- non-whitespace visible length agrees with the catalog wordCount),
    -- upload the exact source offset of the current page snippet.
    mapped.co_source = "word_estimate"
    local src = tonumber(position.source_offset)
    local vis_total = tonumber(position.source_visible_total)
    local words = tonumber(mapped.chapter_words)
    if src and src >= 0 and vis_total and words and words > 0
        and math.abs(vis_total - words) / words < 0.03 then
        mapped.chapter_offset = math.floor(src)
        mapped.co_source = "source_offset"
    elseif src then
        local ok_l, logger = pcall(require, "logger")
        if ok_l and logger and logger.warn then
            logger.warn("weread_sync: source offset rejected, chapter size"
                .. " mismatch visible=" .. tostring(vis_total)
                .. " catalog_words=" .. tostring(words)
                .. "; falling back to word-count estimate")
        end
    end
    return mapped
end

local MAX_READING_SECONDS = 4 * 60 * 60

local function sanitize_elapsed(value)
    local elapsed = math.floor(tonumber(value) or 0)
    if elapsed < 0 then return 0 end
    return math.min(elapsed, MAX_READING_SECONDS)
end

local function common_options(context, mapped, elapsed_seconds, position)
    -- pr must be the whole-book percent the user sees locally. The
    -- chapter-mapped fraction can drift several points (live test:
    -- local 15.52% uploaded pr=10, which the gateway then stored as
    -- progress=10), so prefer the local position percent.
    local progress = mapped.percent
    local local_percent = position and tonumber(position.percent)
    if local_percent then
        progress = math.max(0, math.min(100, math.floor(local_percent + 0.5)))
    end
    return {
        book_id = context.book_id,
        chapter_uid = mapped.chapter_uid,
        chapter_idx = mapped.chapter_idx,
        chapter_offset = mapped.chapter_offset,
        progress = progress,
        summary = mapped.summary,
        app_id = context.app_id,
        psvts = context.psvts,
        pclts = context.pclts,
        token = context.token,
        elapsed_seconds = sanitize_elapsed(elapsed_seconds),
    }
end

function Report.buildEnter(context, position, elapsed_seconds)
    local mapped = map_position(context, position)
    -- Enter payload carries no rt by protocol design.
    return Protocol.make_enter_read_payload(common_options(context, mapped, elapsed_seconds, position))
end

function Report.build(context, position, elapsed_seconds)
    local mapped = map_position(context, position)
    if elapsed_seconds == nil then elapsed_seconds = position.elapsed_seconds end
    return Protocol.make_read_payload(common_options(context, mapped, elapsed_seconds, position))
end

return Report
