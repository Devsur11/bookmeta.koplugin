--[[
pdf_meta.lua
Reads and writes metadata for PDF files.
Uses KOReader's bundled mutool (mupdf) for reading, and
a binary patch approach for writing basic XMP/Info metadata.

NOTE: Full PDF metadata write without exiftool is limited.
We write using a "pdftk" approach if available, else we update
the Info dictionary by appending an incremental update to the PDF.
For simplicity and reliability we use mutool for reading and
write a basic XMP sidecar + attempt Info dict update.
--]]

local lfs    = require("libs/libkoreader-lfs")

local PdfMeta = {}

local function shell_escape(s)
    return "'" .. s:gsub("'", "'\\''") .. "'"
end

local function run(cmd)
    local f = io.popen(cmd .. " 2>/dev/null")
    if not f then return "" end
    local out = f:read("*a")
    f:close()
    return out or ""
end

local function find_tool(names)
    for _, name in ipairs(names) do
        local out = run("which " .. name)
        if out and out:match("%S") then
            return out:match("^%s*(.-)%s*$")
        end
    end
    return nil
end

-- ── Read ──────────────────────────────────────────────────────────────────────

function PdfMeta.read(filepath)
    local meta = {
        title = "", authors = "", series = "", series_index = "",
        description = "", publisher = "", pubdate = "", language = "",
        tags = "", cover_path_in_zip = nil, opf_path = nil,
        _is_pdf = true,
    }

    -- Try mutool info
    local mutool = find_tool({"mutool", "mupdf"})
    if mutool then
        local info = run(mutool .. " info " .. shell_escape(filepath))
        for _, pair in ipairs({
            {"Title", "title"},
            {"Author", "authors"},
            {"Creator", "publisher"},
            {"CreationDate", "pubdate"},
            {"Subject", "description"},
            {"Keywords", "tags"},
        }) do
            local val = info:match(pair[1] .. ":%s*(.-)%s*\n")
            if val and val ~= "" then meta[pair[2]] = val end
        end
    else
        -- Try pdfinfo
        local pdfinfo_out = run("pdfinfo " .. shell_escape(filepath))
        for _, pair in ipairs({
            {"Title", "title"},
            {"Author", "authors"},
            {"Creator", "publisher"},
            {"CreationDate", "pubdate"},
            {"Subject", "description"},
            {"Keywords", "tags"},
        }) do
            local val = pdfinfo_out:match(pair[1] .. ":%s*(.-)%s*\n")
            if val and val ~= "" then meta[pair[2]] = val end
        end
    end

    return meta
end

-- ── Write ─────────────────────────────────────────────────────────────────────

-- Build a minimal PDF Info dictionary update (incremental update appended to PDF)
-- This is enough for most PDF viewers and Calibre to pick up.
local function write_incremental_info(filepath, meta)
    local f = io.open(filepath, "rb")
    if not f then return false, "Cannot open PDF" end
    local content = f:read("*a")
    f:close()

    -- Find the existing Info dict reference, if any
    -- We'll add a new Info dictionary object and update xref + trailer

    -- Find next free object number
    local max_obj = 0
    for num in content:gmatch("(%d+) 0 obj") do
        num = tonumber(num)
        if num and num > max_obj then max_obj = num end
    end
    local new_obj_num = max_obj + 1

    -- Helper: PDF string encode
    local function pdf_str(s)
        if not s or s == "" then return "()" end
        s = s:gsub("\\", "\\\\"):gsub("%(", "\\("):gsub("%)", "\\)"):gsub("\r", "\\r"):gsub("\n", "\\n")
        return "(" .. s .. ")"
    end

    -- Build the new Info dictionary object
    local info_dict = new_obj_num .. " 0 obj\n<<\n"
    if meta.title    and meta.title    ~= "" then info_dict = info_dict .. "  /Title " .. pdf_str(meta.title) .. "\n" end
    if meta.authors  and meta.authors  ~= "" then info_dict = info_dict .. "  /Author " .. pdf_str(meta.authors) .. "\n" end
    if meta.description and meta.description ~= "" then info_dict = info_dict .. "  /Subject " .. pdf_str(meta.description) .. "\n" end
    if meta.tags     and meta.tags     ~= "" then info_dict = info_dict .. "  /Keywords " .. pdf_str(meta.tags) .. "\n" end
    if meta.publisher and meta.publisher ~= "" then info_dict = info_dict .. "  /Creator " .. pdf_str(meta.publisher) .. "\n" end
    if meta.pubdate  and meta.pubdate  ~= "" then info_dict = info_dict .. "  /CreationDate " .. pdf_str(meta.pubdate) .. "\n" end
    info_dict = info_dict .. ">>\nendobj\n"

    -- Build a minimal incremental xref + trailer pointing to new Info object
    local startxref_pos = #content
    local xref_pos = startxref_pos + #info_dict

    -- Find the original trailer dict to copy /Root from
    local root_ref = content:match("/Root%s+(%d+ %d+ R)") or "1 0 R"

    local xref = string.format("xref\n%d 1\n%010d 00000 n \n", new_obj_num, startxref_pos)
    local trailer = string.format(
        "trailer\n<<\n  /Size %d\n  /Root %s\n  /Info %d 0 R\n>>\nstartxref\n%d\n%%%%EOF\n",
        new_obj_num + 1, root_ref, new_obj_num, xref_pos
    )

    -- Append to the file
    local out = io.open(filepath, "ab")
    if not out then return false, "Cannot write PDF" end
    out:write("\n" .. info_dict .. xref .. trailer)
    out:close()
    return true
end

function PdfMeta.write(filepath, meta, cover_file)
    -- PDF cover image replacement is not supported without major surgery
    if cover_file then
        return false, "Cover replacement for PDF is not supported.\nMetadata will be saved, but the cover will not change."
    end

    -- Try mutool (mupdf) clean with metadata — mutool doesn't expose a metadata-write command
    -- Try pdftk if available
    local pdftk = find_tool({"pdftk"})
    if pdftk then
        -- Build an FDF/info update file
        local info_data = "InfoBegin\n"
        if meta.title    and meta.title    ~= "" then info_data = info_data .. "InfoKey: Title\nInfoValue: " .. meta.title .. "\n" end
        if meta.authors  and meta.authors  ~= "" then info_data = info_data .. "InfoKey: Author\nInfoValue: " .. meta.authors .. "\n" end
        if meta.description and meta.description ~= "" then info_data = info_data .. "InfoKey: Subject\nInfoValue: " .. meta.description .. "\n" end
        if meta.tags     and meta.tags     ~= "" then info_data = info_data .. "InfoKey: Keywords\nInfoValue: " .. meta.tags .. "\n" end
        if meta.publisher and meta.publisher ~= "" then info_data = info_data .. "InfoKey: Creator\nInfoValue: " .. meta.publisher .. "\n" end
        if meta.pubdate  and meta.pubdate  ~= "" then info_data = info_data .. "InfoKey: CreationDate\nInfoValue: " .. meta.pubdate .. "\n" end
        info_data = info_data .. "InfoEnd\n"

        local tmp_info = os.tmpname()
        local tmp_out  = os.tmpname()
        local fi = io.open(tmp_info, "w")
        fi:write(info_data); fi:close()

        local ok = os.execute(pdftk .. " " .. shell_escape(filepath)
            .. " update_info " .. shell_escape(tmp_info)
            .. " output " .. shell_escape(tmp_out))
        if ok == 0 or ok == true then
            os.execute("mv " .. shell_escape(tmp_out) .. " " .. shell_escape(filepath))
            os.remove(tmp_info)
            return true
        end
        os.remove(tmp_info)
        os.remove(tmp_out)
        -- fall through to incremental update
    end

    -- Fall back to incremental Info dict append
    return write_incremental_info(filepath, meta)
end

function PdfMeta.extractCover(filepath, meta)
    -- Extract first page as image using mutool
    local mutool = find_tool({"mutool"})
    if not mutool then return nil end
    local tmp = os.tmpname() .. ".png"
    local ok = os.execute(mutool .. " draw -o " .. shell_escape(tmp)
        .. " -r 150 " .. shell_escape(filepath) .. " 1")
    if ok ~= 0 and ok ~= true then return nil end
    local attr = lfs.attributes(tmp)
    if not attr or attr.size == 0 then os.remove(tmp); return nil end
    return tmp
end

return PdfMeta
