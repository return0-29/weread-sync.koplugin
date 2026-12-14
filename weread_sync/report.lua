-- Build signed Web Reader upload payloads from a verified context and a
-- local whole-book position. Chapter coordinates are mapped with official
-- /book/chapterinfo word counts. No network writes happen in this module.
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
    local mapped, map_err = PositionMapper.localToRemote(context.chapters, fraction)
    assert(mapped, "cannot map local position: " .. tostring(map_err))
    -- Preserve the actual book/session summary; do not substitute a chapter title.
    mapped.summary = tostring(position.summary or context.summary or "")
    return mapped
end

local function common_options(context, mapped)
    return {
        book_id = context.book_id,
        chapter_uid = mapped.chapter_uid,
        chapter_idx = mapped.chapter_idx,
        chapter_offset = mapped.chapter_offset,
        progress = mapped.percent,
        summary = mapped.summary,
        app_id = context.app_id,
        psvts = context.psvts,
        pclts = context.pclts,
        token = context.token,
        elapsed_seconds = 0,
    }
end

function Report.buildEnter(context, position)
    local mapped = map_position(context, position)
    return Protocol.make_enter_read_payload(common_options(context, mapped))
end

function Report.build(context, position)
    local mapped = map_position(context, position)
    return Protocol.make_read_payload(common_options(context, mapped))
end

return Report
