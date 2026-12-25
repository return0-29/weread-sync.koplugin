-- Map local reading coordinates onto WeRead's chapter-based report coordinates
-- and back. Uses TOC chapter alignment + within-chapter fraction when available,
-- falling back smoothly to whole-book word-count percentage.
local Mapper = {}

local AUX_TITLES = {
    ["封面"] = true,
    ["扉页"] = true,
    ["版权"] = true,
    ["版权页"] = true,
    ["版权信息"] = true,
    ["目录"] = true,
    ["封底"] = true,
    ["书名页"] = true,
}

local function clamp(value, minimum, maximum)
    value = tonumber(value)
    if not value then return minimum end
    if value < minimum then return minimum end
    if value > maximum then return maximum end
    return value
end

function Mapper.normalizeTitle(title)
    local s = tostring(title or ""):lower()
    -- Remove whitespace and common punctuation / brackets for robust matching.
    s = s:gsub("[%s%p]+", "")
    s = s:gsub("　", "")
    return s
end

local function is_aux_title(title)
    local t = tostring(title or ""):gsub("^%s+", ""):gsub("%s+$", "")
    return AUX_TITLES[t] == true
end

local function build_entries(chapters)
    local total_words = 0
    local entries = {}
    for index, chapter in ipairs(chapters) do
        local words = math.max(0, tonumber(chapter.wordCount or chapter.word_count) or 0)
        local uid = chapter.chapterUid or chapter.chapterId or chapter.chapter_uid
        local title = tostring(chapter.title or "")
        if words > 0 and uid ~= nil and not is_aux_title(title) then
            entries[#entries + 1] = {
                chapter = chapter,
                uid = tostring(uid),
                title = title,
                norm_title = Mapper.normalizeTitle(title),
                idx = tonumber(chapter.chapterIdx or chapter.chapterIndex) or (index - 1),
                words = words,
                before = total_words,
                after = total_words + words,
            }
            total_words = total_words + words
        end
    end
    return entries, total_words
end

--- Match a local/remote title against a list of entries carrying `.norm_title`.
function Mapper.matchEntryByTitle(title, entries)
    local target = Mapper.normalizeTitle(title)
    if target == "" or type(entries) ~= "table" then return nil end
    -- 1. Exact normalized match.
    for _, entry in ipairs(entries) do
        if entry.norm_title == target then
            return entry
        end
    end
    -- 2. Prefix / substring match when both titles are reasonably specific (>= 4 bytes).
    if #target >= 4 then
        local best, best_diff
        for _, entry in ipairs(entries) do
            local nt = entry.norm_title
            if #nt >= 4 and (nt:find(target, 1, true) or target:find(nt, 1, true)) then
                local diff = math.abs(#nt - #target)
                if not best or diff < best_diff then
                    best = entry
                    best_diff = diff
                end
            end
        end
        if best then return best end
    end
    return nil
end

function Mapper.localToRemote(chapters, fraction, local_pos)
    if type(chapters) ~= "table" or #chapters == 0 then
        return nil, "chapter_catalog_empty"
    end

    fraction = tonumber(fraction)
    if not fraction then return nil, "invalid_fraction" end
    fraction = clamp(fraction, 0, 1)

    local entries, total_words = build_entries(chapters)
    if total_words <= 0 or #entries == 0 then
        return nil, "chapter_word_counts_unavailable"
    end

    local selected, offset, source
    -- Tier 1: Match local TOC chapter title and use within-chapter fraction.
    if type(local_pos) == "table" and local_pos.chapter_title and local_pos.chapter_fraction ~= nil then
        local matched = Mapper.matchEntryByTitle(local_pos.chapter_title, entries)
        if matched then
            selected = matched
            local ch_frac = clamp(local_pos.chapter_fraction, 0, 1)
            offset = clamp(math.floor(ch_frac * selected.words + 0.5), 0, selected.words)
            fraction = clamp((selected.before + offset) / total_words, 0, 1)
            source = "chapter_toc"
        end
    end

    -- Fallback: whole-book linear word-count mapping.
    if not selected then
        local target = fraction * total_words
        for index, entry in ipairs(entries) do
            if target < entry.after or index == #entries then
                selected = entry
                break
            end
        end
        if not selected then return nil, "chapter_mapping_failed" end
        offset = clamp(math.floor(target - selected.before + 0.5), 0, selected.words)
        source = "whole_book"
    end

    return {
        fraction = fraction,
        percent = math.floor(fraction * 100 + 0.5),
        chapter_uid = selected.uid,
        chapter_idx = selected.idx,
        chapter_offset = offset,
        chapter_fraction = selected.words > 0 and offset / selected.words or 0,
        chapter_words = selected.words,
        total_words = total_words,
        summary = tostring(selected.chapter.title or ""),
        chapter_title = selected.chapter.title,
        source = source,
        safe = true,
    }
end

-- Convert WeRead chapter coordinates back to a whole-book fraction and (when
-- local_toc + total_pages are provided) an exact local target page number.
function Mapper.remoteToLocal(chapters, remote, local_toc, total_pages)
    if type(chapters) ~= "table" or #chapters == 0 then
        return nil, "chapter_catalog_empty"
    end
    if type(remote) ~= "table" then
        return nil, "remote_position_required"
    end

    local entries, total_words = build_entries(chapters)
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
    local chapter_fraction = selected.words > 0 and (offset / selected.words) or 0
    local fraction = clamp((selected.before + offset) / total_words, 0, 1)
    local target_page
    local source = "chapter_coordinates"

    -- Tier 1: Align remote chapter title to local TOC entry and compute exact page.
    if type(local_toc) == "table" and #local_toc > 0 and selected.title ~= "" then
        local toc_candidates = {}
        for _, item in ipairs(local_toc) do
            if type(item) == "table" and item.start_page and item.end_page then
                toc_candidates[#toc_candidates + 1] = {
                    norm_title = Mapper.normalizeTitle(item.title),
                    start_page = tonumber(item.start_page),
                    end_page = tonumber(item.end_page),
                    title = item.title,
                }
            end
        end
        local local_ch = Mapper.matchEntryByTitle(selected.title, toc_candidates)
        if local_ch then
            local span = math.max(0, local_ch.end_page - local_ch.start_page)
            target_page = clamp(
                math.floor(local_ch.start_page + chapter_fraction * span + 0.5),
                local_ch.start_page,
                local_ch.end_page
            )
            local total = tonumber(total_pages)
            if total and total > 0 then
                fraction = clamp(target_page / total, 0, 1)
            end
            source = "chapter_toc_exact"
        end
    end

    return {
        fraction = fraction,
        percent = fraction * 100,
        target_page = target_page,
        chapter_uid = selected.uid,
        chapter_idx = selected.idx,
        chapter_title = selected.title,
        chapter_offset = offset,
        chapter_fraction = chapter_fraction,
        source = source,
    }
end

return Mapper
