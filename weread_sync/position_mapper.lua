-- Map whole-book percentage onto WeRead's chapter-based report coordinates.
-- Word counts come from the official /book/chapterinfo response.
local Mapper = {}
local COVER_TITLE = "封面"

local function clamp(value, minimum, maximum)
    value = tonumber(value)
    if not value then return minimum end
    if value < minimum then return minimum end
    if value > maximum then return maximum end
    return value
end

function Mapper.localToRemote(chapters, fraction)
    if type(chapters) ~= "table" or #chapters == 0 then
        return nil, "chapter_catalog_empty"
    end

    fraction = tonumber(fraction)
    if not fraction then return nil, "invalid_fraction" end
    fraction = clamp(fraction, 0, 1)

    local total_words = 0
    local entries = {}
    for index, chapter in ipairs(chapters) do
        local words = math.max(0, tonumber(chapter.wordCount or chapter.word_count) or 0)
        local uid = chapter.chapterUid or chapter.chapterId or chapter.chapter_uid
        if words > 0 and uid ~= nil and tostring(chapter.title or "") ~= COVER_TITLE then
            entries[#entries + 1] = {
                chapter = chapter,
                uid = uid,
                idx = tonumber(chapter.chapterIdx or chapter.chapterIndex) or (index - 1),
                words = words,
                before = total_words,
                after = total_words + words,
            }
            total_words = total_words + words
        end
    end

    if total_words <= 0 or #entries == 0 then
        return nil, "chapter_word_counts_unavailable"
    end

    local target = fraction * total_words
    local selected
    for index, entry in ipairs(entries) do
        if target < entry.after or index == #entries then
            selected = entry
            break
        end
    end
    if not selected then return nil, "chapter_mapping_failed" end

    local offset = clamp(math.floor(target - selected.before), 0, selected.words)
    return {
        fraction = fraction,
        percent = math.floor(fraction * 100),
        chapter_uid = selected.uid,
        chapter_idx = selected.idx,
        chapter_offset = offset,
        chapter_fraction = selected.words > 0 and offset / selected.words or 0,
        summary = tostring(selected.chapter.title or ""),
        chapter_title = selected.chapter.title,
        safe = true,
    }
end

-- Convert WeRead chapter coordinates back to a whole-book fraction.
-- This is more precise than the integer percentage when the cloud response
-- includes chapterUid/chapterOffset. Percentage remains the compatibility fallback.
function Mapper.remoteToLocal(chapters, remote)
    if type(chapters) ~= "table" or #chapters == 0 then
        return nil, "chapter_catalog_empty"
    end
    if type(remote) ~= "table" then
        return nil, "remote_position_required"
    end

    local total_words = 0
    local entries = {}
    for index, chapter in ipairs(chapters) do
        local words = math.max(0, tonumber(chapter.wordCount or chapter.word_count) or 0)
        local uid = chapter.chapterUid or chapter.chapterId or chapter.chapter_uid
        local chapter_idx = tonumber(chapter.chapterIdx or chapter.chapterIndex) or (index - 1)
        if words > 0 and uid ~= nil and tostring(chapter.title or "") ~= COVER_TITLE then
            entries[#entries + 1] = {
                uid = tostring(uid),
                idx = chapter_idx,
                words = words,
                before = total_words,
            }
            total_words = total_words + words
        end
    end
    if total_words <= 0 or #entries == 0 then
        return nil, "chapter_word_counts_unavailable"
    end

    local selected
    if remote.chapter_uid ~= nil then
        for _, entry in ipairs(entries) do
            if entry.uid == tostring(remote.chapter_uid) then
                selected = entry
                break
            end
        end
    end
    if not selected and remote.chapter_idx ~= nil then
        local target_idx = tonumber(remote.chapter_idx)
        for _, entry in ipairs(entries) do
            if entry.idx == target_idx then
                selected = entry
                break
            end
        end
    end
    if not selected then
        return nil, "remote_chapter_not_found"
    end

    local offset = tonumber(remote.chapter_offset)
    if not offset then return nil, "remote_chapter_offset_missing" end
    offset = clamp(offset, 0, selected.words)
    local fraction = clamp((selected.before + offset) / total_words, 0, 1)
    return {
        fraction = fraction,
        percent = fraction * 100,
        chapter_uid = selected.uid,
        chapter_idx = selected.idx,
        chapter_offset = offset,
        source = "chapter_coordinates",
    }
end

return Mapper
