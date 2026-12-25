-- Convert a visible-text snippet position inside an EPUB chapter XHTML
-- file into the raw source offset unit WeRead uses for chapterOffset/co.
--
-- Proven with real data (《孽子》): the cloud summary sentence sits at raw
-- XHTML source offset 45014 (UTF-16 code units) in its chapter file,
-- while only ~30k visible characters precede it. Uploading a word-count
-- estimate as `co` therefore lands the cloud position in the wrong
-- place whenever the server interprets co as a source offset.
local SourceOffset = {}

-- Number of UTF-16 code units in a UTF-8 string.
function SourceOffset.utf16_len(s)
    local n = 0
    local i = 1
    local len = #s
    while i <= len do
        local b = s:byte(i)
        if b < 0x80 then
            n = n + 1
            i = i + 1
        elseif b < 0xE0 then
            n = n + 1
            i = i + 2
        elseif b < 0xF0 then
            n = n + 1
            i = i + 3
        else
            n = n + 2 -- surrogate pair
            i = i + 4
        end
    end
    return n
end

local ENTITIES = {
    amp = "&", lt = "<", gt = ">", quot = '"', apos = "'",
    nbsp = " ", mdash = "—", ndash = "–", hellip = "…",
    ldquo = "“", rdquo = "”", lsquo = "‘", rsquo = "’",
}

local function utf8_encode(cp)
    if cp < 0x80 then
        return string.char(cp)
    elseif cp < 0x800 then
        return string.char(0xC0 + math.floor(cp / 0x40), 0x80 + cp % 0x40)
    elseif cp < 0x10000 then
        return string.char(0xE0 + math.floor(cp / 0x1000),
            0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
    else
        return string.char(0xF0 + math.floor(cp / 0x40000),
            0x80 + math.floor(cp / 0x1000) % 0x40,
            0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
    end
end

local function decode_entity(body)
    if ENTITIES[body] then return ENTITIES[body] end
    local dec = body:match("^#(%d+)$")
    if dec then return utf8_encode(tonumber(dec)) end
    local hex = body:match("^#[xX](%x+)$")
    if hex then return utf8_encode(tonumber(hex, 16)) end
    return nil
end

local function is_space_char(ch)
    return ch == " " or ch == "\t" or ch == "\n" or ch == "\r"
        or ch == "　" or ch == "\194\160"
end

-- Build the whitespace-stripped visible text of an XHTML document plus,
-- for each visible character, the raw source offset (UTF-16 code units)
-- where that character starts in the source. Head/script/style content
-- is skipped. Returns { text=..., offsets={...}, total_visible=N }.
function SourceOffset.visible_map(xhtml)
    xhtml = tostring(xhtml or "")
    local chars = {}
    local offsets = {}
    local i = 1
    local len = #xhtml
    local src = 0 -- UTF-16 offset of byte i
    local skip_tag = nil
    while i <= len do
        local b = xhtml:byte(i)
        if b == 60 then -- '<'
            local close = xhtml:find(">", i, true)
            if not close then break end
            local tag = xhtml:sub(i, close)
            local name = tag:match("^</?%s*([%a][%w]*)")
            name = name and name:lower() or ""
            if skip_tag then
                if tag:sub(2, 2) == "/" and name == skip_tag then
                    skip_tag = nil
                end
            elseif name == "head" or name == "script" or name == "style" then
                if tag:sub(2, 2) ~= "/" and tag:sub(-2) ~= "/>" then
                    skip_tag = name
                end
            end
            src = src + SourceOffset.utf16_len(tag)
            i = close + 1
        elseif b == 38 and not skip_tag then -- '&'
            local semi = xhtml:find(";", i, true)
            local decoded
            if semi and semi - i <= 12 then
                decoded = decode_entity(xhtml:sub(i + 1, semi - 1))
            end
            if decoded then
                if not is_space_char(decoded) then
                    chars[#chars + 1] = decoded
                    offsets[#offsets + 1] = src
                end
                src = src + (semi - i + 1)
                i = semi + 1
            else
                chars[#chars + 1] = "&"
                offsets[#offsets + 1] = src
                src = src + 1
                i = i + 1
            end
        else
            -- One UTF-8 character.
            local clen = b < 0x80 and 1 or b < 0xE0 and 2 or b < 0xF0 and 3 or 4
            local ch = xhtml:sub(i, i + clen - 1)
            if not skip_tag and not is_space_char(ch) then
                chars[#chars + 1] = ch
                offsets[#offsets + 1] = src
            end
            src = src + (clen == 4 and 2 or 1)
            i = i + clen
        end
    end
    return {
        text = table.concat(chars),
        offsets = offsets,
        total_visible = #chars,
        source_total = src,
    }
end

local function normalize_snippet(snippet)
    local out = {}
    local s = tostring(snippet or "")
    local i = 1
    while i <= #s do
        local b = s:byte(i)
        local clen = b < 0x80 and 1 or b < 0xE0 and 2 or b < 0xF0 and 3 or 4
        local ch = s:sub(i, i + clen - 1)
        if not is_space_char(ch) then
            out[#out + 1] = ch
        end
        i = i + clen
    end
    return table.concat(out)
end

--- Locate `snippet` (visible text, e.g. the current page's first
--- sentence) inside one chapter XHTML string.
--- Returns { source_offset, visible_offset, visible_total,
--- source_total } or nil when the snippet is too short / not found.
--- visible_offset/total count non-whitespace visible characters, the
--- same basis as the catalog wordCount (verified: 67498 vs 67508).
function SourceOffset.find(xhtml, snippet)
    local needle = normalize_snippet(snippet)
    if #needle < 12 then return nil end -- < ~4 CJK chars: not distinctive
    local map = SourceOffset.visible_map(xhtml)
    local byte_pos = map.text:find(needle, 1, true)
    if not byte_pos then return nil end
    -- Convert byte position to character index.
    local char_idx = 0
    local i = 1
    while i < byte_pos do
        local b = map.text:byte(i)
        i = i + (b < 0x80 and 1 or b < 0xE0 and 2 or b < 0xF0 and 3 or 4)
        char_idx = char_idx + 1
    end
    return {
        source_offset = map.offsets[char_idx + 1],
        visible_offset = char_idx,
        visible_total = map.total_visible,
        source_total = map.source_total,
    }
end

--- Locate a snippet across chapter files: files = { {path, content} }.
--- Returns the find() result plus .path, or nil.
function SourceOffset.locate(files, snippet)
    if type(files) ~= "table" then return nil end
    for _, file in ipairs(files) do
        if type(file) == "table" and type(file.content) == "string" then
            local hit = SourceOffset.find(file.content, snippet)
            if hit then
                hit.path = file.path
                return hit
            end
        end
    end
    return nil
end

return SourceOffset
