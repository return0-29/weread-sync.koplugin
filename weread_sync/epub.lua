-- Minimal read-only EPUB (zip) access for chapter XHTML source lookup.
-- Only stored (0) and deflate (8) entries are supported, which covers
-- virtually all EPUBs. Deflate goes through zlib via FFI, available in
-- KOReader's LuaJIT on every platform it ships.
local Epub = {}

local function u16(s, i)
    local a, b = s:byte(i, i + 1)
    return a + b * 256
end

local function u32(s, i)
    local a, b, c, d = s:byte(i, i + 3)
    return a + b * 256 + c * 65536 + d * 16777216
end

local function read_all(path)
    local file = io.open(path, "rb")
    if not file then return nil end
    local data = file:read("*a")
    file:close()
    return data
end

local cdef_done = false
local function inflate(data, expected_size)
    local ok_ffi, ffi = pcall(require, "ffi")
    if not ok_ffi then return nil end
    local ok_z, zlib = pcall(ffi.load, "z")
    if not ok_z then
        ok_z, zlib = pcall(ffi.load, "libz.so.1")
        if not ok_z then return nil end
    end
    if not cdef_done then cdef_done = true ffi.cdef([[
        typedef struct z_stream_s {
            const unsigned char *next_in;
            unsigned int avail_in;
            unsigned long total_in;
            unsigned char *next_out;
            unsigned int avail_out;
            unsigned long total_out;
            char *msg;
            void *state;
            void *zalloc;
            void *zfree;
            void *opaque;
            int data_type;
            unsigned long adler;
            unsigned long reserved;
        } z_stream;
        int inflateInit2_(z_stream *strm, int windowBits,
            const char *version, int stream_size);
        int inflate(z_stream *strm, int flush);
        int inflateEnd(z_stream *strm);
        const char *zlibVersion(void);
    ]]) end
    local stream = ffi.new("z_stream")
    local out = ffi.new("unsigned char[?]", expected_size)
    stream.next_in = ffi.cast("const unsigned char *", data)
    stream.avail_in = #data
    stream.next_out = out
    stream.avail_out = expected_size
    local version = ffi.string(zlib.zlibVersion())
    if zlib.inflateInit2_(stream, -15, version, ffi.sizeof(stream)) ~= 0 then
        return nil
    end
    local ret = zlib.inflate(stream, 4) -- Z_FINISH
    local produced = tonumber(stream.total_out)
    zlib.inflateEnd(stream)
    if (ret ~= 0 and ret ~= 1) or produced ~= expected_size then
        return nil
    end
    return ffi.string(out, produced)
end

--- List zip entries: { {name, method, comp_size, size, local_offset} }
function Epub.entries(path)
    local data = read_all(path)
    if not data or #data < 22 then return nil, "epub_unreadable" end
    -- Find End Of Central Directory record (scan the tail comment area).
    local eocd
    for i = #data - 21, math.max(1, #data - 65557), -1 do
        if data:sub(i, i + 3) == "PK\5\6" then
            eocd = i
            break
        end
    end
    if not eocd then return nil, "epub_no_central_directory" end
    local count = u16(data, eocd + 10)
    local pos = u32(data, eocd + 16) + 1
    local entries = {}
    for _ = 1, count do
        if data:sub(pos, pos + 3) ~= "PK\1\2" then break end
        local method = u16(data, pos + 10)
        local comp_size = u32(data, pos + 20)
        local size = u32(data, pos + 24)
        local name_len = u16(data, pos + 28)
        local extra_len = u16(data, pos + 30)
        local comment_len = u16(data, pos + 32)
        local local_offset = u32(data, pos + 42)
        local name = data:sub(pos + 46, pos + 45 + name_len)
        entries[#entries + 1] = {
            name = name,
            method = method,
            comp_size = comp_size,
            size = size,
            local_offset = local_offset,
        }
        pos = pos + 46 + name_len + extra_len + comment_len
    end
    return entries, data
end

--- Read one entry's content from the raw zip bytes returned by entries().
function Epub.read_entry(data, entry)
    local pos = entry.local_offset + 1
    if data:sub(pos, pos + 3) ~= "PK\3\4" then return nil end
    local name_len = u16(data, pos + 26)
    local extra_len = u16(data, pos + 28)
    local start = pos + 30 + name_len + extra_len
    local comp = data:sub(start, start + entry.comp_size - 1)
    if entry.method == 0 then
        return comp
    elseif entry.method == 8 then
        return inflate(comp, entry.size)
    end
    return nil
end

local XHTML_EXT = { html = true, htm = true, xhtml = true, xml = false }

--- Chapter XHTML files in spine-ish (archive) order:
--- { {path=..., content=...} }. Skips huge entries defensively.
function Epub.chapter_files(path)
    local entries, data = Epub.entries(path)
    if not entries then return nil, data end
    local files = {}
    for _, entry in ipairs(entries) do
        local ext = entry.name:match("%.([%w]+)$")
        ext = ext and ext:lower() or ""
        if XHTML_EXT[ext] and entry.size > 0 and entry.size < 8 * 1024 * 1024 then
            local content = Epub.read_entry(data, entry)
            if content then
                files[#files + 1] = { path = entry.name, content = content }
            end
        end
    end
    if #files == 0 then return nil, "epub_no_chapters" end
    return files
end

return Epub
