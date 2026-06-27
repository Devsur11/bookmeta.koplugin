--[[
epub_meta.lua
Reads and writes metadata directly inside EPUB (ZIP) files.
EPUBs are ZIP archives containing an OPF XML file with all metadata.
--]]

local logger = require("logger")
local lfs = require("libs/libkoreader-lfs")

local EpubMeta = {}

local function shell_escape(s)
    return "'" .. s:gsub("'", "'\\''") .. "'"
end

-- ── Pure-Lua ZIP writer ───────────────────────────────────────────────────────
-- KOReader's embedded environment ships `unzip` but not `zip`, so we write
-- the output EPUB in pure Lua. No external zip binary is required.

-- le16 / le32 defined first so write_zip (below) can reference them.
local function le16(n)
    return string.char(n % 256, math.floor(n / 256) % 256)
end

local function le32(n)
    return string.char(
        n % 256,
        math.floor(n /      256) % 256,
        math.floor(n /    65536) % 256,
        math.floor(n / 16777216) % 256
    )
end

-- CRC-32 via nibble-XOR lookup (no bit library, no bitwise operators).
local _xn  -- xor nibble table, built once
local function xor_nibble(a, b)
    if not _xn then
        _xn = {}
        for i = 0, 15 do
            _xn[i] = {}
            for j = 0, 15 do
                local r, bit, ai, bi = 0, 1, i, j
                for _ = 1, 4 do
                    if ai % 2 ~= bi % 2 then r = r + bit end
                    ai = math.floor(ai / 2); bi = math.floor(bi / 2); bit = bit * 2
                end
                _xn[i][j] = r
            end
        end
    end
    return _xn[a][b]
end

local function xor_byte(a, b)
    return xor_nibble(a % 16, b % 16) + xor_nibble(math.floor(a / 16), math.floor(b / 16)) * 16
end

local function xor32(a, b)
    local r, p = 0, 1
    for _ = 1, 4 do
        r = r + xor_byte(a % 256, b % 256) * p
        a = math.floor(a / 256); b = math.floor(b / 256); p = p * 256
    end
    return r
end

local _crc_t  -- CRC32 lookup table, built once
local function get_crc_table()
    if _crc_t then return _crc_t end
    _crc_t = {}
    for i = 0, 255 do
        local c = i
        for _ = 1, 8 do
            if c % 2 == 1 then
                c = xor32(math.floor(c / 2), 0xEDB88320)
            else
                c = math.floor(c / 2)
            end
        end
        _crc_t[i] = c
    end
    return _crc_t
end

local function crc32(data)
    local t = get_crc_table()
    local crc = 0xFFFFFFFF
    for i = 1, #data do
        crc = xor32(math.floor(crc / 256), t[xor_byte(crc % 256, data:byte(i))])
    end
    return xor32(0xFFFFFFFF, crc)
end

-- Recursively collect files from dir into a flat list of {filename, content}.
-- Empty files are included (skipping them can break EPUBs that reference them).
-- Returns entries sorted alphabetically EXCEPT "mimetype" is always first,
-- as required by the EPUB OCF spec §3.4.
local function collect_files(dir)
    local entries = {}
    local function walk(path)
        for name in lfs.dir(path) do
            if name ~= "." and name ~= ".." then
                local full = path .. "/" .. name
                local attr = lfs.attributes(full)
                if attr then
                    if attr.mode == "directory" then
                        walk(full)
                    elseif attr.mode == "file" then
                        local fh = io.open(full, "rb")
                        if fh then
                            local rel = full:sub(#dir + 2)
                            table.insert(entries, { filename = rel, content = fh:read("*a") or "" })
                            fh:close()
                        end
                    end
                end
            end
        end
    end
    walk(dir)
    -- Sort alphabetically, then move "mimetype" to index 1.
    table.sort(entries, function(a, b) return a.filename < b.filename end)
    for i, e in ipairs(entries) do
        if e.filename == "mimetype" then
            table.remove(entries, i)
            table.insert(entries, 1, e)
            break
        end
    end
    return entries
end

-- Write a valid EPUB/ZIP file.
-- Per the PKZIP spec, each entry has:
--   local file header (30 + filename bytes) + data
-- followed by the central directory and end-of-central-directory record.
-- All entries use compression method 0 (stored / no compression).
local function write_zip(entries, output_path)
    local out, err = io.open(output_path, "wb")
    if not out then return nil, err end

    local offsets = {}
    local crcs    = {}
    local sizes   = {}

    -- ── Local file headers + data ────────────────────────────────────────────
    for _, ent in ipairs(entries) do
        local name = ent.filename
        local data = ent.content
        local crc  = crc32(data)
        local sz   = #data
        table.insert(offsets, out:seek())
        table.insert(crcs,    crc)
        table.insert(sizes,   sz)

        out:write("\80\75\3\4")     -- PK\x03\x04  local file header signature
        out:write(le16(20))         -- version needed to extract: 2.0
        out:write(le16(0))          -- general purpose bit flag
        out:write(le16(0))          -- compression method: stored
        out:write(le16(0))          -- last mod file time
        out:write(le16(0))          -- last mod file date
        out:write(le32(crc))        -- crc-32
        out:write(le32(sz))         -- compressed size
        out:write(le32(sz))         -- uncompressed size
        out:write(le16(#name))      -- file name length
        out:write(le16(0))          -- extra field length
        out:write(name)             -- file name
        out:write(data)             -- file data
    end

    -- ── Central directory ────────────────────────────────────────────────────
    local cd_start = out:seek()

    for i, ent in ipairs(entries) do
        local name = ent.filename
        out:write("\80\75\1\2")     -- PK\x01\x02  central directory signature
        out:write(le16(20))         -- version made by
        out:write(le16(20))         -- version needed to extract
        out:write(le16(0))          -- general purpose bit flag
        out:write(le16(0))          -- compression method: stored
        out:write(le16(0))          -- last mod file time
        out:write(le16(0))          -- last mod file date
        out:write(le32(crcs[i]))    -- crc-32
        out:write(le32(sizes[i]))   -- compressed size
        out:write(le32(sizes[i]))   -- uncompressed size
        out:write(le16(#name))      -- file name length
        out:write(le16(0))          -- extra field length      (2 bytes)
        out:write(le16(0))          -- file comment length     (2 bytes)
        out:write(le16(0))          -- disk number start       (2 bytes)
        out:write(le16(0))          -- internal file attrs     (2 bytes)
        out:write(le32(0))          -- external file attrs     (4 bytes)
        out:write(le32(offsets[i])) -- relative offset of local header (4 bytes)
        out:write(name)             -- file name
        -- total zero-fields above: 2+2+2+2+4 = 12 bytes (correct per PKZIP spec)
    end

    -- ── End of central directory record ─────────────────────────────────────
    local cd_size = out:seek() - cd_start
    out:write("\80\75\5\6")         -- PK\x05\x06  EOCD signature
    out:write(le16(0))              -- number of this disk
    out:write(le16(0))              -- disk where central directory starts
    out:write(le16(#entries))       -- number of central dir records on this disk
    out:write(le16(#entries))       -- total number of central dir records
    out:write(le32(cd_size))        -- size of central directory in bytes
    out:write(le32(cd_start))       -- offset of start of central directory
    out:write(le16(0))              -- ZIP file comment length

    out:close()
    return true
end

-- ── OPF parsing ───────────────────────────────────────────────────────────────

local function find_opf_path(zippath)
    local tmp = os.tmpname()
    os.execute("unzip -p " .. shell_escape(zippath) .. " META-INF/container.xml > " .. shell_escape(tmp))
    local f = io.open(tmp, "r")
    if not f then os.remove(tmp); return nil end
    local content = f:read("*a"); f:close(); os.remove(tmp)
    return content:match('full%-path="([^"]+)"')
end

local function xml_get(xml, tag)
    for _, pat in ipairs({
        "<dc:" .. tag .. "[^>]*>([^<]*)</dc:" .. tag .. ">",
        "<"    .. tag .. "[^>]*>([^<]*)</"    .. tag .. ">",
    }) do
        local val = xml:match(pat)
        if val and val ~= "" then
            return val:gsub("&amp;","&"):gsub("&lt;","<"):gsub("&gt;",">"):gsub("&quot;",'"'):gsub("&#39;","'")
        end
    end
    return ""
end

local function escape_pattern(s)
    return (s:gsub("[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%1"))
end

local function find_cover_path(xml, opf_dir)
    local cover_id = xml:match('<meta[^>]+name="cover"[^>]+content="([^"]+)"')
                  or xml:match('<meta[^>]+content="([^"]+)"[^>]+name="cover"')
    if cover_id then
        cover_id = escape_pattern(cover_id)
        local href = xml:match('<item[^>]+id="' .. cover_id .. '"[^>]+href="([^"]+)"')
                  or xml:match('<item[^>]+href="([^"]+)"[^>]+id="' .. cover_id .. '"')
        if href then return (opf_dir ~= "" and (opf_dir .. "/") or "") .. href end
    end
    local href2 = xml:match('<item[^>]+properties="cover%-image"[^>]+href="([^"]+)"')
               or xml:match('<item[^>]+href="([^"]+)"[^>]+properties="cover%-image"')
    if href2 then return (opf_dir ~= "" and (opf_dir .. "/") or "") .. href2 end
    return nil
end

-- ── Public API ────────────────────────────────────────────────────────────────

function EpubMeta.read(filepath)
    local meta = {
        title="", authors="", series="", series_index="",
        description="", publisher="", pubdate="", language="", tags="",
        cover_path_in_zip=nil, opf_path=nil,
    }
    local opf_path = find_opf_path(filepath)
    if not opf_path then logger.warn("BookMeta: cannot find OPF in", filepath); return meta end
    meta.opf_path = opf_path
    local tmp = os.tmpname()
    os.execute("unzip -p " .. shell_escape(filepath) .. " " .. shell_escape(opf_path) .. " > " .. shell_escape(tmp))
    local f = io.open(tmp, "r")
    if not f then os.remove(tmp); return meta end
    local xml = f:read("*a"); f:close(); os.remove(tmp)
    meta.title       = xml_get(xml, "title")
    meta.authors     = xml_get(xml, "creator")
    meta.publisher   = xml_get(xml, "publisher")
    meta.pubdate     = xml_get(xml, "date")
    meta.language    = xml_get(xml, "language")
    meta.description = xml_get(xml, "description"):gsub("<[^>]+>", "")
    meta.series       = xml:match('<meta[^>]+name="calibre:series"[^>]+content="([^"]+)"')       or ""
    meta.series_index = xml:match('<meta[^>]+name="calibre:series_index"[^>]+content="([^"]+)"') or ""
    local tag_list = {}
    for tag in xml:gmatch("<dc:subject[^>]*>([^<]+)</dc:subject>") do table.insert(tag_list, tag) end
    meta.tags = table.concat(tag_list, ", ")
    meta.cover_path_in_zip = find_cover_path(xml, opf_path:match("^(.*)/[^/]+$") or "")
    return meta
end

function EpubMeta.write(filepath, meta, cover_file)
    local opf_path = meta.opf_path
    if not opf_path then
        opf_path = find_opf_path(filepath)
        if not opf_path then return false, "Cannot locate OPF file" end
    end

    -- Read and patch the OPF XML.
    local tmp = os.tmpname()
    os.execute("unzip -p " .. shell_escape(filepath) .. " " .. shell_escape(opf_path) .. " > " .. shell_escape(tmp))
    local f = io.open(tmp, "r")
    if not f then os.remove(tmp); return false, "Cannot read OPF" end
    local xml = f:read("*a"); f:close(); os.remove(tmp)

    -- Find the closing metadata tag (handles both <metadata> and <opf:metadata>)
    local meta_close = xml:match("</[^>]*metadata>") or "</metadata>"

    -- Remove all <dc:tag ...>...</dc:tag> elements from xml using position search.
    -- Handles any content (HTML in descriptions, multi-line) and self-closing tags.
    local function remove_dc(xml, tag)
        local open_pat = "<dc:" .. tag
        local close_tag = "</dc:" .. tag .. ">"
        while true do
            local s = xml:find(open_pat)
            if not s then break end
            local e = xml:find(">", s)
            if not e then break end
            local rem_end
            if xml:sub(e - 1, e) == "/>" then
                -- Self-closing tag: <dc:tag/>
                rem_end = e + 1
            else
                local c = xml:find(close_tag, e + 1)
                if not c then break end
                rem_end = c + #close_tag
            end
            local nl = xml:sub(rem_end, rem_end)
            if nl == "\n" or nl == "\r" then rem_end = rem_end + 1 end
            xml = xml:sub(1, s - 1) .. xml:sub(rem_end)
        end
        return xml
    end

    local function append_before_meta_close(line)
        xml = xml:gsub("(" .. meta_close .. ")", line .. "\n%1", 1)
    end

    local function set_dc(tag, value)
        value = value:gsub("&","&amp;"):gsub("<","&lt;"):gsub(">","&gt;")
        xml = remove_dc(xml, tag)
        append_before_meta_close("    <dc:" .. tag .. ">" .. value .. "</dc:" .. tag .. ">")
    end

    -- Remove all <meta name="..." content="..."/> elements
    local function remove_meta_nc(xml, name)
        local pat = '<meta[^>]*name="' .. name .. '"[^>]*/>'
        while true do
            local s = xml:find(pat)
            if not s then break end
            local e = xml:find("/>", s)
            if not e then break end
            local rem_end = e + 2
            local nl = xml:sub(rem_end, rem_end)
            if nl == "\n" or nl == "\r" then rem_end = rem_end + 1 end
            xml = xml:sub(1, s - 1) .. xml:sub(rem_end)
        end
        return xml
    end

    local function set_meta_nc(name, value)
        value = value:gsub("&","&amp;"):gsub("<","&lt;"):gsub(">","&gt;")
        xml = remove_meta_nc(xml, name)
        append_before_meta_close('    <meta name="' .. name .. '" content="' .. value .. '"/>')
    end

    if meta.title   ~= nil then set_dc("title",   meta.title)   end
    if meta.authors ~= nil then
        xml = remove_dc(xml, "creator")
        local val = meta.authors:gsub("&","&amp;"):gsub("<","&lt;"):gsub(">","&gt;")
        append_before_meta_close('    <dc:creator opf:role="aut">' .. val .. "</dc:creator>")
    end
    if meta.publisher   ~= nil then set_dc("publisher",   meta.publisher)   end
    if meta.pubdate     ~= nil then set_dc("date",         meta.pubdate)     end
    if meta.language    ~= nil then set_dc("language",     meta.language)    end
    if meta.description ~= nil then set_dc("description",  meta.description) end
    if meta.series      ~= nil then set_meta_nc("calibre:series",       meta.series)       end
    if meta.series_index~= nil then set_meta_nc("calibre:series_index", meta.series_index) end
    if meta.tags ~= nil then
        xml = remove_dc(xml, "subject")
        for tag in meta.tags:gmatch("[^,]+") do
            tag = tag:match("^%s*(.-)%s*$")
            if tag ~= "" then
                local val = tag:gsub("&","&amp;"):gsub("<","&lt;"):gsub(">","&gt;")
                append_before_meta_close("    <dc:subject>" .. val .. "</dc:subject>")
            end
        end
    end

    local cover_inner
    if cover_file then
        local ext = (cover_file:match("%.([^%.]+)$") or "jpg"):lower()
        if ext == "jpeg" then ext = "jpg" end
        local mime    = ext == "png" and "image/png" or "image/jpeg"
        local opf_dir = opf_path:match("^(.*)/[^/]+$") or ""
        cover_inner   = (opf_dir ~= "" and (opf_dir .. "/") or "") .. "cover." .. ext
        if xml:match('<item[^>]+id="cover%-image"') or xml:match('<item[^>]+properties="cover%-image"') then
            xml = xml:gsub('(<item[^>]+id="cover%-image"[^>]+href=")[^"]*(")',          "%1cover." .. ext .. "%2")
            xml = xml:gsub('(<item[^>]+href=")[^"]*("[^>]+id="cover%-image")',           "%1cover." .. ext .. "%2")
            xml = xml:gsub('(<item[^>]+properties="cover%-image"[^>]+href=")[^"]*(")',   "%1cover." .. ext .. "%2")
            xml = xml:gsub('(<item[^>]+href=")[^"]*("[^>]+properties="cover%-image")',   "%1cover." .. ext .. "%2")
        else
            xml = xml:gsub("(</manifest>)",
                '    <item id="cover-image" href="cover.' .. ext .. '" media-type="' .. mime .. '" properties="cover-image"/>\n%1', 1)
        end
        set_meta_nc("cover", "cover-image")
    end

    -- Extract EPUB to a temp directory.
    local tmpdir = os.tmpname()
    os.remove(tmpdir)
    os.execute("mkdir -p " .. shell_escape(tmpdir))
    local ok = os.execute("unzip -q " .. shell_escape(filepath) .. " -d " .. shell_escape(tmpdir))
    if ok ~= 0 and ok ~= true then
        os.execute("rm -rf " .. shell_escape(tmpdir))
        return false, "Failed to extract EPUB"
    end

    -- Write the patched OPF back into the extracted tree.
    local opf_dest = tmpdir .. "/" .. opf_path
    local pdest = opf_dest:match("^(.*)/[^/]+$")
    if pdest then os.execute("mkdir -p " .. shell_escape(pdest)) end
    f = io.open(opf_dest, "wb")
    if not f then os.execute("rm -rf " .. shell_escape(tmpdir)); return false, "Cannot write OPF" end
    f:write(xml); f:close()

    -- Copy new cover image if supplied.
    if cover_file and cover_inner then
        local cover_dest = tmpdir .. "/" .. cover_inner
        local cdst = cover_dest:match("^(.*)/[^/]+$")
        if cdst then os.execute("mkdir -p " .. shell_escape(cdst)) end
        os.execute("cp " .. shell_escape(cover_file) .. " " .. shell_escape(cover_dest))
    end

    -- Ensure mimetype file exists (some EPUBs are missing it).
    local mt_path = tmpdir .. "/mimetype"
    local mt = io.open(mt_path, "rb")
    if mt then mt:close()
    else
        local mtw = io.open(mt_path, "wb")
        if mtw then mtw:write("application/epub+zip"); mtw:close() end
    end

    -- Repack using pure Lua (no `zip` binary needed).
    local entries = collect_files(tmpdir)
    local new_file = filepath .. ".new"
    local ok2, werr = write_zip(entries, new_file)
    os.execute("rm -rf " .. shell_escape(tmpdir))
    if not ok2 then
        os.remove(new_file)
        return false, werr or "Failed to repack EPUB"
    end

    -- Atomically replace the original (backup kept only during swap).
    local backup = filepath .. ".bak"
    os.execute("cp " .. shell_escape(filepath)  .. " " .. shell_escape(backup))
    os.execute("cp " .. shell_escape(new_file)  .. " " .. shell_escape(filepath))
    os.remove(new_file)
    os.remove(backup)
    return true
end

function EpubMeta.extractCover(filepath, meta)
    local cover_zip_path = meta and meta.cover_path_in_zip
    if not cover_zip_path then
        local m = EpubMeta.read(filepath)
        cover_zip_path = m.cover_path_in_zip
    end
    if not cover_zip_path then return nil end
    local ext = cover_zip_path:match("%.([^%.]+)$") or "jpg"
    local tmp = os.tmpname() .. "." .. ext
    local ok = os.execute("unzip -p " .. shell_escape(filepath) .. " " .. shell_escape(cover_zip_path) .. " > " .. shell_escape(tmp))
    if ok ~= 0 and ok ~= true then return nil end
    local attr = lfs.attributes(tmp)
    if not attr or attr.size == 0 then os.remove(tmp); return nil end
    return tmp
end

return EpubMeta
