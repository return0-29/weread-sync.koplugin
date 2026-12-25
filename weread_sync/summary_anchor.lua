-- Anchor cloud position on the getprogress `summary` sentence.
--
-- Verified against a real record (2026-12-24): the gateway `progress`
-- percent can be 0 (unmaintained) while chapter coordinates are real, and
-- `chapterOffset` is a raw XHTML source offset, not a visible-word offset
-- (source/visible ratio ~1.50 in the tested book). The summary sentence is
-- literal book text at the cloud position, so searching it in the local
-- document gives the true position without either broken unit.
local Anchor = {}

local function utf8_prefix(text, max_chars)
    local index = 1
    local count = 0
    while index <= #text and count < max_chars do
        local first = text:byte(index)
        local width = 1
        if first >= 0xf0 then width = 4
        elseif first >= 0xe0 then width = 3
        elseif first >= 0xc0 then width = 2 end
        index = index + width
        count = count + 1
    end
    return text:sub(1, index - 1)
end

-- Search strings to try, longest first. The full summary may span a
-- paragraph break in the local edition; shorter prefixes still anchor
-- uniquely in practice, and choose() disambiguates multiple hits.
function Anchor.candidates(summary)
    local text = tostring(summary or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if text == "" then return {} end
    local out, seen = {}, {}
    for _, candidate in ipairs({ text, utf8_prefix(text, 20), utf8_prefix(text, 12) }) do
        if candidate ~= "" and not seen[candidate] then
            seen[candidate] = true
            out[#out + 1] = candidate
        end
    end
    return out
end

-- Pick the hit whose page fraction is closest to the reference fraction
-- (coordinate-mapped or gateway percent). Ties go to the earlier page.
function Anchor.choose(hits, reference_fraction)
    if type(hits) ~= "table" or #hits == 0 then return nil end
    local reference = tonumber(reference_fraction)
    local best, best_distance
    for _, hit in ipairs(hits) do
        local fraction = tonumber(hit.fraction)
        if fraction then
            local distance = reference and math.abs(fraction - reference) or 0
            if not best or distance < best_distance
                or (distance == best_distance
                    and (tonumber(hit.page) or math.huge) < (tonumber(best.page) or math.huge)) then
                best, best_distance = hit, distance
            end
        end
    end
    return best
end

-- Search the summary in the open document. Returns
-- { xpointer, page, fraction, percent, matched_text, hit_count } or nil.
function Anchor.find(ui, summary, reference_fraction)
    if not ui or not ui.document then return nil, "no_open_document" end
    local document = ui.document
    if type(document.findAllText) ~= "function" then
        return nil, "find_all_text_unavailable"
    end
    local total_pages
    if type(document.getPageCount) == "function" then
        local ok, value = pcall(document.getPageCount, document)
        if ok then total_pages = tonumber(value) end
    end
    if not total_pages or total_pages <= 0 then
        return nil, "page_count_unavailable"
    end

    for _, candidate in ipairs(Anchor.candidates(summary)) do
        local ok, results = pcall(document.findAllText, document,
            candidate, false, 0, 50, false, nil)
        if ok and type(results) == "table" and #results > 0 then
            local hits = {}
            for _, item in ipairs(results) do
                local xpointer = item.start or item.xpointer
                local page
                if type(xpointer) == "number" then
                    page = xpointer
                elseif xpointer ~= nil
                    and type(document.getPageFromXPointer) == "function" then
                    local ok_page, value = pcall(
                        document.getPageFromXPointer, document, xpointer)
                    if ok_page then page = tonumber(value) end
                end
                if page and page >= 1 then
                    -- Finer than page/total (0.20% steps at 496 pages):
                    -- crengine layout position over total document height,
                    -- the same ratio ReaderRolling:getLastPercent uses.
                    local fraction = page / total_pages
                    local pos, doc_height
                    if xpointer ~= nil
                        and type(document.getPosFromXPointer) == "function"
                        and type(document.info) == "table" then
                        doc_height = tonumber(document.info.doc_height)
                        local ok_pos, pos_y = pcall(
                            document.getPosFromXPointer, document, xpointer)
                        if ok_pos then pos = tonumber(pos_y) end
                        if pos and doc_height and doc_height > 0 then
                            fraction = pos / doc_height
                        end
                    end
                    hits[#hits + 1] = {
                        xpointer = xpointer,
                        page = page,
                        pos = pos,
                        doc_height = doc_height,
                        fraction = math.max(0, math.min(1, fraction)),
                    }
                end
            end
            local best = Anchor.choose(hits, reference_fraction)
            if best then
                best.percent = best.fraction * 100
                best.matched_text = candidate
                best.hit_count = #hits
                best.source = "summary_anchor"
                return best
            end
        end
    end
    return nil, "summary_not_found"
end

return Anchor
