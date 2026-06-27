--[[
api_helpers.lua
Handles:
  - Google Gemini API calls to auto-fill book metadata
  - Open Library cover search (free, no key required)
  - HTTP download helper

Open Library usage guidelines require identifying your application
with a User-Agent header and contact email. We ask the user for
their email once and include it in every Open Library request.
See: https://openlibrary.org/developers/api
--]]

local JSON         = require("json")
local socket_url   = require("socket.url")

local API = {}

-- The calling module (main.lua) sets these before making OL requests
API.ol_user_email = ""

local PLUGIN_VERSION = "1.0"

local function shell_escape(s)
    return "'" .. s:gsub("'", "'\\''") .. "'"
end

-- Build the User-Agent string per Open Library guidelines:
-- "AppName/version (contact@email.com)"
local function ol_user_agent()
    local email = API.ol_user_email ~= "" and API.ol_user_email or "unknown"
    return "KOReader-BookMetaPlugin/" .. PLUGIN_VERSION .. " (" .. email .. ")"
end

-- Parse the HTTP status code from a curl -D header dump file.
-- With -L (follow redirects), the file contains headers for every hop;
-- we take the LAST "HTTP/x.x NNN" line so we see the final response code.
-- Returns a 3-character string, e.g. "200", "404", or "000" on failure.
local function parse_status_from_headers(hdr_file)
    local f = io.open(hdr_file, "r")
    if not f then return "000" end
    local code = "000"
    for line in f:lines() do
        -- Matches "HTTP/1.0 200 OK", "HTTP/1.1 404 Not Found", "HTTP/2 200", etc.
        -- The \r at end of line (curl writes CRLF headers) is handled by the pattern.
        local c = line:match("^HTTP/%S+%s+(%d%d%d)")
        if c then code = c end
    end
    f:close()
    return code
end

-- Generic HTTP/HTTPS GET using curl.
-- Uses -D (dump response headers to file) to capture the HTTP status code
-- without any shell I/O redirection, which is unreliable on embedded devices
-- (busybox sh, toybox, etc.) running under os.execute().
-- Returns body string, err, http_code
local function http_get(url, headers)
    headers = headers or {}
    local tmp_body = os.tmpname()
    local tmp_hdrs = os.tmpname()
    local header_args = ""
    for k, v in pairs(headers) do
        header_args = header_args .. " -H " .. shell_escape(k .. ": " .. v)
    end
    local cmd = "curl -s -L --max-time 30"
        .. " -D " .. shell_escape(tmp_hdrs)
        .. " --output " .. shell_escape(tmp_body)
        .. header_args
        .. " " .. shell_escape(url)
    local ok = os.execute(cmd)
    local http_code = parse_status_from_headers(tmp_hdrs)
    os.remove(tmp_hdrs)
    if ok ~= 0 and ok ~= true then
        os.remove(tmp_body)
        return nil, "curl failed (network/TLS error, HTTP " .. http_code .. ")", http_code
    end
    local f = io.open(tmp_body, "rb")
    if not f then return nil, "no output", http_code end
    local body = f:read("*a"); f:close()
    os.remove(tmp_body)
    if http_code:sub(1, 1) ~= "2" then
        return nil, "HTTP " .. http_code, http_code
    end
    return body, nil, http_code
end

-- GET with Open Library's required User-Agent + email identification
local function ol_get(url)
    return http_get(url, {
        ["User-Agent"] = ol_user_agent(),
    })
end

-- HTTP POST (for Gemini JSON requests).
-- Also uses -D for status code capture — no shell redirection needed.
-- Returns body, err, http_code
local function http_post_json(url, payload_table, headers)
    headers = headers or {}
    headers["Content-Type"] = "application/json"
    local tmp_in   = os.tmpname()
    local tmp_out  = os.tmpname()
    local tmp_hdrs = os.tmpname()
    local fi = io.open(tmp_in, "w")
    fi:write(JSON.encode(payload_table)); fi:close()
    local header_args = ""
    for k, v in pairs(headers) do
        header_args = header_args .. " -H " .. shell_escape(k .. ": " .. v)
    end
    local cmd = "curl -s -L --max-time 30 -X POST"
        .. " --data-binary @" .. shell_escape(tmp_in)
        .. header_args
        .. " -D " .. shell_escape(tmp_hdrs)
        .. " --output " .. shell_escape(tmp_out)
        .. " " .. shell_escape(url)
    local ok = os.execute(cmd)
    os.remove(tmp_in)
    local http_code = parse_status_from_headers(tmp_hdrs)
    os.remove(tmp_hdrs)
    if ok ~= 0 and ok ~= true then
        os.remove(tmp_out)
        return nil, "curl POST failed (HTTP " .. http_code .. ")", http_code
    end
    local f = io.open(tmp_out, "rb")
    if not f then return nil, "no output", http_code end
    local body = f:read("*a"); f:close()
    os.remove(tmp_out)
    return body, nil, http_code
end

-- Download a file from URL to a destination path.
-- Uses -D for status code — no shell redirection.
-- Returns true or nil, err
function API.downloadFile(url, dest_path, headers)
    headers = headers or {}
    local tmp_hdrs = os.tmpname()
    local header_args = ""
    for k, v in pairs(headers) do
        header_args = header_args .. " -H " .. shell_escape(k .. ": " .. v)
    end
    local cmd = "curl -s -L --max-time 60"
        .. " -D " .. shell_escape(tmp_hdrs)
        .. " --output " .. shell_escape(dest_path)
        .. header_args
        .. " " .. shell_escape(url)
    local ok = os.execute(cmd)
    local http_code = parse_status_from_headers(tmp_hdrs)
    os.remove(tmp_hdrs)
    if ok ~= 0 and ok ~= true then
        return nil, "Download failed (network/TLS error, HTTP " .. http_code .. ")"
    end
    if http_code:sub(1, 1) ~= "2" then
        os.remove(dest_path)
        return nil, "HTTP " .. http_code
    end
    local f = io.open(dest_path, "rb")
    if not f then return nil, "File not saved" end
    f:close()
    return true
end

-- ── Gemini API ────────────────────────────────────────────────────────────────

local GEMINI_MODELS = {
    "gemini-3.5-flash",
    "gemini-2.5-flash",
    "gemini-3.1-flash-lite",
}

-- Ask Gemini to return book metadata as JSON given a title/author hint.
-- api_key: user's Gemini API key string
-- query:   e.g. "Harry Potter and the Sorcerer's Stone by J.K. Rowling"
-- Returns: table with fields matching our meta struct, or nil, err
function API.geminiGetMetadata(api_key, query)
    if not api_key or api_key == "" then return nil, "No Gemini API key set" end

    local prompt = [[You are a book metadata database. You should ONLY return information about things you are absolutly CERTAIN that you know about. If given book tittle is in language different than English, generate every json field data in that language. DO NOT HALLUCINATE! DO NOT include spoilers in book descriptions! Given a book title and/or author, return ONLY a valid JSON object (no markdown, no explanation) with these exact keys:
{
  "title": "...",
  "authors": "First Last",
  "series": "Series Name or empty string",
  "series_index": "1 or empty string",
  "description": "Plot summary, 2-10 sentences",
  "publisher": "Publisher name or empty string",
  "pubdate": "YYYY or YYYY-MM-DD or empty string",
  "language": "en or ISO 639-1 code",
  "tags": "comma-separated genres, e.g.: Fantasy, Adventure, Young Adult"
}
Book query: ]] .. query

    local payload = {
        contents = {
            { parts = { { text = prompt } } }
        },
        generationConfig = {
            temperature = 0.1,
            maxOutputTokens = 512,
            responseMimeType = "application/json",
        }
    }

    local last_err = ""
    for _, model in ipairs(GEMINI_MODELS) do
        local url = "https://generativelanguage.googleapis.com/v1beta/models/" .. model .. ":generateContent?key=" .. api_key
        local body, err, http_code = http_post_json(url, payload)

        if not body then
            last_err = "HTTP " .. http_code .. " " .. (err or "unknown")
            -- curl/network error: try next model if there is one
        elseif body:sub(1, 1) == "<" then
            -- HTML response (404 model not found, etc.)
            local title = body:match("<title>([^<]+)</title>") or "Unknown"
            last_err = "HTTP " .. http_code .. " " .. title
            -- try next model
        else
            local ok, response = pcall(JSON.decode, body)
            if ok and response then
                -- Check API-level error
                if response.error then
                    local msg = response.error.message or "unknown"
                    msg = msg:match("^([^%.]+)%.?") or msg
                    last_err = msg
                    -- model-specific error (e.g. not found): try next
                else
                    -- Extract text from response
                    local text = ""
                    if response.candidates and response.candidates[1]
                       and response.candidates[1].content
                       and response.candidates[1].content.parts then
                        text = response.candidates[1].content.parts[1].text or ""
                    end

                    if text == "" then
                        last_err = "Empty response"
                        -- try next model
                    else
                        -- Strip markdown fences and trim
                        text = text:gsub("```[jJ][sS][oO][nN]%s*", ""):gsub("```", ""):match("^%s*(.-)%s*$") or text

                        -- Try parsing the whole text as JSON first
                        local ok2, meta = pcall(JSON.decode, text)
                        if ok2 and type(meta) == "table" then
                            return meta
                        end

                        -- Fallback: extract the outermost { } block
                        local brace_start = text:find("{")
                        local brace_end   = text:match(".*()}")
                        if brace_start and brace_end then
                            local extracted = text:sub(brace_start, brace_end)
                            ok2, meta = pcall(JSON.decode, extracted)
                            if ok2 and type(meta) == "table" then
                                return meta
                            end
                        end

                        last_err = "Bad JSON"
                    end
                end
            else
                -- Response body is not valid JSON
                -- Could be HTML from captive portal, proxy, etc.
                last_err = "HTTP " .. http_code .. " non-JSON"
            end
        end
    end

    return nil, last_err
end

-- ── Open Library cover search ─────────────────────────────────────────────────

-- Search Open Library for a cover URL given a query string (title + author)
-- Returns: list of {url=..., label=...} tables, or nil, err
function API.openLibrarySearchCovers(query)
    if not query or query == "" then return nil, "Empty query" end

    -- Step 1: search for the book
    local encoded = socket_url.escape(query)
    local search_path = "/search.json?q=" .. encoded .. "&limit=5&fields=key,title,author_name,cover_i"

    -- Try HTTPS first, fall back to HTTP if SSL fails (common on embedded devices
    -- where the system curl may lack a CA bundle or have an outdated cert store).
    local body, err
    body, err = ol_get("https://openlibrary.org" .. search_path)
    if not body then
        -- Retry over plain HTTP to bypass TLS certificate issues
        body, err = ol_get("http://openlibrary.org" .. search_path)
    end
    if not body then return nil, err end

    local ok, data = pcall(JSON.decode, body)
    if not ok or not data or not data.docs then return nil, "No results" end

    local results = {}
    for _, doc in ipairs(data.docs) do
        if doc.cover_i then
            local cover_url = "https://covers.openlibrary.org/b/id/" .. doc.cover_i .. "-L.jpg"
            local label = (doc.title or "?")
            if doc.author_name and doc.author_name[1] then
                label = label .. " – " .. doc.author_name[1]
            end
            table.insert(results, { url = cover_url, label = label })
        end
        if #results >= 5 then break end
    end

    if #results == 0 then return nil, "No covers found on Open Library" end
    return results
end

-- Download a cover from a URL to a temp file, return the path or nil, err
function API.downloadCover(url)
    local ext = url:match("%.(%a+)%??") or "jpg"
    if ext ~= "jpg" and ext ~= "jpeg" and ext ~= "png" then ext = "jpg" end
    local tmp = os.tmpname() .. "." .. ext
    local email = API.ol_user_email ~= "" and API.ol_user_email or "unknown"
    local ua = "KOReader-BookMetaPlugin/" .. PLUGIN_VERSION .. " (" .. email .. ")"
    local ok, err = API.downloadFile(url, tmp, { ["User-Agent"] = ua })
    if not ok then
        -- Try HTTP fallback in case of SSL/TLS failure on embedded devices
        local http_url = url:gsub("^https://", "http://")
        if http_url ~= url then
            ok, err = API.downloadFile(http_url, tmp, { ["User-Agent"] = ua })
        end
    end
    if not ok then return nil, err end
    return tmp
end

return API
