--[[
Book Metadata Editor (bookmeta.koplugin)
main.lua

Allows editing and persisting book metadata (title, author, series,
description, cover, etc.) directly into the EPUB or PDF file.
Optionally fetches metadata and covers automatically via:
  - Google Gemini API (metadata)
  - Open Library (covers, free)

Author: Generated for KOReader 2026.03+
--]]

local Blitbuffer      = require("ffi/blitbuffer")
local ButtonDialog    = require("ui/widget/buttondialog")
local ButtonTable     = require("ui/widget/buttontable")
local CenterContainer = require("ui/widget/container/centercontainer")
local ConfirmBox      = require("ui/widget/confirmbox")
local DataStorage     = require("datastorage")
local Device          = require("device")
local Screen          = Device.screen
local FFIUtil         = require("ffi/util")
local FrameContainer  = require("ui/widget/container/framecontainer")
local Geom            = require("ui/geometry")
local ImageViewer     = require("ui/widget/imageviewer")
local ImageWidget     = require("ui/widget/imagewidget")
local InfoMessage     = require("ui/widget/infomessage")
local InputDialog     = require("ui/widget/inputdialog")
local LuaSettings     = require("luasettings")
local NetworkMgr      = require("ui/network/manager")
local Notification    = require("ui/widget/notification")
local PathChooser     = require("ui/widget/pathchooser")
local Size            = require("ui/size")
local UIManager       = require("ui/uimanager")
local VerticalGroup   = require("ui/widget/verticalgroup")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local lfs             = require("libs/libkoreader-lfs")
local _               = require("gettext")

local EpubMeta  = require("epub_meta")
local PdfMeta   = require("pdf_meta")
local API       = require("api_helpers")

-- ── Settings storage ──────────────────────────────────────────────────────────

local settings_path = FFIUtil.joinPath(DataStorage:getSettingsDir(), "bookmeta.lua")
local BookMetaSettings = LuaSettings:open(settings_path)

local function getSetting(key, default)
    return BookMetaSettings:readSetting(key) or default
end
local function setSetting(key, val)
    BookMetaSettings:saveSetting(key, val)
    BookMetaSettings:flush()
end

-- ── Plugin definition ─────────────────────────────────────────────────────────

local BookMeta = WidgetContainer:extend{
    name          = "bookmeta",
    is_doc_only   = true,   -- only show in reader (when a book is open)
}

function BookMeta:init()
    self.ui.menu:registerToMainMenu(self)
end

-- ── Helpers ───────────────────────────────────────────────────────────────────

function BookMeta:getFilepath()
    if self.ui and self.ui.document then
        return self.ui.document.file
    end
    return nil
end

function BookMeta:getBackend()
    local fp = self:getFilepath()
    if not fp then return nil, nil end
    local ext = fp:match("%.([^%.]+)$") or ""
    ext = ext:lower()
    if ext == "epub" then
        return EpubMeta, fp
    elseif ext == "pdf" then
        return PdfMeta, fp
    else
        return nil, fp
    end
end

function BookMeta:showError(msg)
    UIManager:show(InfoMessage:new{ text = msg, timeout = 5 })
end

function BookMeta:showInfo(msg, timeout)
    UIManager:show(Notification:new{ text = msg, timeout = timeout or 3 })
end

function BookMeta:busy(msg, fn)
    local spinner = InfoMessage:new{ text = msg or _("Working…"), no_close_button = true }
    UIManager:show(spinner)
    UIManager:forceRePaint()
    local ok, err = pcall(fn)
    UIManager:close(spinner)
    if not ok then
        self:showError(_("Error: ") .. tostring(err))
    end
end

-- ── Main entry point ──────────────────────────────────────────────────────────

function BookMeta:showMain()
    local backend, filepath = self:getBackend()
    if not backend then
        self:showError(_("This file format is not supported.\nOnly EPUB and PDF are supported."))
        return
    end

    local meta
    self:busy(_("Reading metadata…"), function()
        meta = backend.read(filepath)
    end)
    if not meta then
        self:showError(_("Could not read metadata from this file."))
        return
    end

    self._current_meta    = meta
    self._current_backend = backend
    self._current_filepath = filepath
    self._pending_cover   = nil   -- path to a local file to use as new cover

    self:showEditorDialog(meta)
end

-- ── Field-list editor (avoids expanding MultiInputDialog) ──────────────────────

function BookMeta:showEditorDialog(meta)
    local function trunc(s, max)
        s = s or ""
        if s:len() > max then return s:sub(1, max) .. "…" end
        return s
    end

    -- Open an InputDialog for a single field, then rebuild the editor
    local function edit_field(key, title)
        local dlg
        dlg = InputDialog:new{
            title = title,
            input = meta[key] or "",
            buttons = {
                {
                    {
                        text = _("Cancel"),
                        callback = function() UIManager:close(dlg) end,
                    },
                    {
                        text = _("OK"),
                        is_enter_default = true,
                        callback = function()
                            meta[key] = dlg:getInputText()
                            UIManager:close(dlg)
                            UIManager:close(self._editor_dialog)
                            self:showEditorDialog(meta)
                        end,
                    },
                },
            },
        }
        UIManager:show(dlg)
    end

    local function field_btn(label, key, title)
        return {
            text = label .. ": " .. trunc(meta[key] or "", 45),
            callback = function() edit_field(key, title or label) end,
        }
    end

    self._editor_dialog = ButtonDialog:new{
        title = _("Book Metadata Editor"),
        buttons = {
            { field_btn(_("Title"), "title") },
            { field_btn(_("Author(s)"), "authors") },
            { field_btn(_("Series"), "series") },
            { field_btn(_("Series #"), "series_index") },
            { field_btn(_("Publisher"), "publisher") },
            { field_btn(_("Date"), "pubdate", _("Date (e.g. 2005-06-15)")) },
            { field_btn(_("Language"), "language", _("Language (e.g. en)")) },
            { field_btn(_("Tags"), "tags", _("Tags (comma-separated)")) },
            { field_btn(_("Description"), "description") },
            {
                {
                    text = _("Cover…"),
                    callback = function()
                        UIManager:close(self._editor_dialog)
                        self:showCoverMenu(meta)
                    end,
                },
            },
            {
                {
                    text = _("Auto-fill (Gemini)"),
                    callback = function()
                        UIManager:close(self._editor_dialog)
                        self:geminiAutoFill(meta)
                    end,
                },
            },
            {
                {
                    text = _("Cancel"),
                    callback = function() UIManager:close(self._editor_dialog) end,
                },
                {
                    text = _("Save"),
                    is_enter_default = true,
                    callback = function()
                        UIManager:close(self._editor_dialog)
                        self:doSave(meta)
                    end,
                },
            },
        },
    }
    UIManager:show(self._editor_dialog)
end

-- ── Save ──────────────────────────────────────────────────────────────────────

function BookMeta:doSave(meta)
    local backend  = self._current_backend
    local filepath = self._current_filepath
    local cover    = self._pending_cover

    -- Warn if we're going to modify the file the reader has open
    UIManager:show(ConfirmBox:new{
        text = _("Save metadata into the book file?\n\nThis will modify the file on disk. A backup is made automatically."),
        ok_text     = _("Save"),
        cancel_text = _("Cancel"),
        ok_callback = function()
            local ok, err
            self:busy(_("Writing metadata…"), function()
                ok, err = backend.write(filepath, meta, cover)
            end)
            -- Clean up temp cover file
            if cover and lfs.attributes(cover) then
                os.remove(cover)
            end
            self._pending_cover = nil

            if ok then
                self:showInfo(_("Metadata saved successfully!"), 4)
                -- Reload the document so KOReader picks up the new data
                self.ui:reloadDocument()
            else
                self:showError(_("Failed to save metadata:\n") .. (err or "unknown error"))
            end
        end,
    })
end

-- ── Gemini auto-fill ──────────────────────────────────────────────────────────

function BookMeta:geminiAutoFill(meta)
    if self._gemini_busy then return end
    self._gemini_busy = true

    local api_key = getSetting("gemini_api_key", "")

    if api_key == "" then
        self._gemini_busy = false
        self:askGeminiKey(function(key)
            setSetting("gemini_api_key", key)
            self:geminiAutoFill(meta)
        end, function()
            self:showEditorDialog(meta)
        end)
        return
    end

    local title  = meta.title or ""
    local author = meta.authors or ""
    local query  = title
    if author ~= "" then query = query .. " by " .. author end
    if query == "" then
        local fp = self._current_filepath or ""
        query = fp:match("([^/]+)%.[^%.]+$") or "unknown"
    end

    local notification = Notification:new{ text = _("Contacting Gemini…"), timeout = 5 }
    UIManager:show(notification)

    NetworkMgr:runWhenOnline(function()
        UIManager:close(notification)
        local new_meta, err
        self:busy(_("Asking Gemini…"), function()
            new_meta, err = API.geminiGetMetadata(api_key, query)
        end)

        self._gemini_busy = false

        if not new_meta then
            self:showError(_("Gemini error: ") .. (err or "unknown"))
            self:showEditorDialog(meta)
            return
        end

        for _, k in ipairs({"title","authors","series","series_index","description","publisher","pubdate","language","tags"}) do
            if new_meta[k] and new_meta[k] ~= "" then
                meta[k] = new_meta[k]
            end
        end

        self:showInfo(_("Metadata filled by Gemini!"), 3)
        self:showEditorDialog(meta)
    end)
end

function BookMeta:askGeminiKey(ok_cb, cancel_cb)
    local dlg
    dlg = InputDialog:new{
        title       = _("Gemini API Key"),
        input       = "",
        hint        = _("Paste your Google Gemini API key here"),
        description = _("Get a free key at: https://aistudio.google.com/app/apikey"),
        buttons     = {
            {
                {
                    text     = _("Cancel"),
                    callback = function()
                        UIManager:close(dlg)
                        if cancel_cb then cancel_cb() end
                    end,
                },
                {
                    text     = _("Save Key"),
                    is_enter_default = true,
                    callback = function()
                        local key = dlg:getInputText():match("^%s*(.-)%s*$")
                        UIManager:close(dlg)
                        if key ~= "" then
                            ok_cb(key)
                        else
                            if cancel_cb then cancel_cb() end
                        end
                    end,
                },
            },
        },
    }
    UIManager:show(dlg)
end

-- ── Open Library email prompt ─────────────────────────────────────────────────

function BookMeta:askOpenLibraryEmail(ok_cb, cancel_cb)
    local dlg
    dlg = InputDialog:new{
        title       = _("Open Library — Contact Email"),
        input       = "",
        hint        = _("your@email.com"),
        description = _(
            "Open Library's usage guidelines require identifying\n"
            .. "your app with a contact email in every request.\n"
            .. "This is sent only to Open Library as part of the\n"
            .. "User-Agent header. It is stored locally on your device."
        ),
        buttons = {
            {
                {
                    text     = _("Cancel"),
                    callback = function()
                        UIManager:close(dlg)
                        if cancel_cb then cancel_cb() end
                    end,
                },
                {
                    text     = _("Continue"),
                    is_enter_default = true,
                    callback = function()
                        local email = dlg:getInputText():match("^%s*(.-)%s*$")
                        UIManager:close(dlg)
                        if email ~= "" then
                            ok_cb(email)
                        else
                            if cancel_cb then cancel_cb() end
                        end
                    end,
                },
            },
        },
    }
    UIManager:show(dlg)
end



function BookMeta:showCoverMenu(meta)
    local buttons = {
        {
            {
                text     = _("Choose image from files"),
                callback = function()
                    UIManager:close(self._cover_dialog)
                    self:browseForCover(meta)
                end,
            },
        },
        {
            {
                text     = _("Search Open Library (needs Wi-Fi)"),
                callback = function()
                    UIManager:close(self._cover_dialog)
                    self:searchOpenLibraryCover(meta)
                end,
            },
        },
        {
            {
                text     = _("Preview current cover"),
                callback = function()
                    UIManager:close(self._cover_dialog)
                    self:previewCurrentCover(meta)
                end,
            },
        },
        {
            {
                text     = _("← Back to editor"),
                callback = function()
                    UIManager:close(self._cover_dialog)
                    self:showEditorDialog(meta)
                end,
            },
        },
    }

    if meta._is_pdf then
        -- PDF: no cover writing, inform user
        buttons = {
            {
                {
                    text     = _("Preview current cover (page 1)"),
                    callback = function()
                        UIManager:close(self._cover_dialog)
                        self:previewCurrentCover(meta)
                    end,
                },
            },
            {
                {
                    text     = _("Note: Cover editing not supported for PDF"),
                    enabled  = false,
                    callback = function() end,
                },
            },
            {
                {
                    text     = _("← Back to editor"),
                    callback = function()
                        UIManager:close(self._cover_dialog)
                        self:showEditorDialog(meta)
                    end,
                },
            },
        }
    end

    self._cover_dialog = ButtonDialog:new{
        title   = _("Cover Options"),
        buttons = buttons,
    }
    UIManager:show(self._cover_dialog)
end

-- Browse local filesystem for an image file to use as cover
function BookMeta:browseForCover(meta)
    -- Use the book's own directory as a convenient starting point.
    -- Fall back to the KOReader data dir, then "/" if nothing else works.
    local start_path = "/"
    if self._current_filepath then
        start_path = self._current_filepath:match("^(.*)/[^/]+$") or "/"
    end
    if not lfs.attributes(start_path) then
        start_path = DataStorage:getDataDir() or "/"
    end
    local chooser = PathChooser:new{
        title        = _("Choose cover image"),
        path         = start_path,
        show_files   = true,
        file_filter  = function(filename)
            return filename:match("%.[jJ][pP][eE]?[gG]$")
                or filename:match("%.[pP][nN][gG]$")
        end,
        onConfirm    = function(path)
            self._pending_cover = path
            self:showInfo(_("Cover image selected."), 2)
            self:showEditorDialog(meta)
        end,
        onCancel     = function()
            self:showCoverMenu(meta)
        end,
    }
    UIManager:show(chooser)
end

-- Search Open Library for cover art
function BookMeta:searchOpenLibraryCover(meta)
    -- Ensure we have an email to identify ourselves per Open Library guidelines
    local email = getSetting("ol_email", "")
    if email == "" then
        self:askOpenLibraryEmail(function(e)
            setSetting("ol_email", e)
            API.ol_user_email = e
            self:searchOpenLibraryCover(meta)
        end, function()
            self:showCoverMenu(meta)
        end)
        return
    end
    API.ol_user_email = email

    NetworkMgr:runWhenOnline(function()
        local query = (meta.title or "") .. " " .. (meta.authors or "")
        query = query:match("^%s*(.-)%s*$")
        if query == "" then
            self:showError(_("Please fill in the title or author first."))
            self:showCoverMenu(meta)
            return
        end

        local results, err
        self:busy(_("Searching Open Library…"), function()
            results, err = API.openLibrarySearchCovers(query)
        end)

        if not results or #results == 0 then
            self:showError(_("No covers found: ") .. (err or "unknown"))
            self:showCoverMenu(meta)
            return
        end

        -- Show results as a button list
        local buttons = {}
        for i, result in ipairs(results) do
            local r = result -- capture for closure
            table.insert(buttons, {
                {
                    text     = r.label,
                    callback = function()
                        UIManager:close(self._cover_results_dialog)
                        self:downloadAndUseCover(r.url, meta)
                    end,
                },
            })
        end
        table.insert(buttons, {
            {
                text     = _("← Back"),
                callback = function()
                    UIManager:close(self._cover_results_dialog)
                    self:showCoverMenu(meta)
                end,
            },
        })

        self._cover_results_dialog = ButtonDialog:new{
            title   = _("Select a cover"),
            buttons = buttons,
        }
        UIManager:show(self._cover_results_dialog)
    end)
end

function BookMeta:downloadAndUseCover(url, meta)
    local tmp_cover, err
    self:busy(_("Downloading cover…"), function()
        tmp_cover, err = API.downloadCover(url)
    end)
    if not tmp_cover then
        self:showError(_("Cover download failed: ") .. (err or "?"))
        self:showCoverMenu(meta)
        return
    end
    self:showCoverPreview(tmp_cover, meta)
end

-- Show a non-full-screen preview of a downloaded cover, then ask to use or skip
function BookMeta:showCoverPreview(cover_path, meta)
    local viewer = ImageViewer:new{
        file     = cover_path,
        title    = _("Preview cover"),
        with_title_bar = true,
        buttons_visible = true,
    }
    -- ImageViewer does not invoke close_callback automatically; override
    -- its onClose method so the ConfirmBox is shown after the viewer closes.
    local closed = false
    local orig_onClose = viewer.onClose
    viewer.onClose = function()
        if closed then return true end
        closed = true
        -- Call original close (UIManager:close(self) + onCloseWidget)
        orig_onClose(viewer)
        -- Now ask the user what to do with this cover
        UIManager:show(ConfirmBox:new{
            text = _("Use this image as cover?"),
            ok_text = _("Use it"),
            cancel_text = _("Back"),
            ok_callback = function()
                -- Clean up any previously selected OL temp cover
                if self._pending_cover and self._pending_cover ~= cover_path then
                    local attr = lfs.attributes(self._pending_cover)
                    if attr then os.remove(self._pending_cover) end
                end
                self._pending_cover = cover_path
                self:showInfo(_("Cover selected!"), 2)
                self:showEditorDialog(meta)
            end,
            cancel_callback = function()
                os.remove(cover_path)
                self:showCoverMenu(meta)
            end,
        })
        return true
    end
    UIManager:show(viewer)
end

-- Preview the current (or pending) cover image
function BookMeta:previewCurrentCover(meta)
    local backend  = self._current_backend
    local filepath = self._current_filepath

    local cover_path = self._pending_cover

    if not cover_path then
        self:busy(_("Extracting cover…"), function()
            cover_path = backend.extractCover(filepath, meta)
        end)
    end

    if not cover_path then
        self:showError(_("No cover image found in this file."))
        self:showCoverMenu(meta)
        return
    end

    local viewer = ImageViewer:new{
        file     = cover_path,
        title    = _("Current Cover"),
        with_title_bar = true,
        buttons_visible = true,
    }
    UIManager:show(viewer)
end

-- ── Settings sub-menu (accessible from Tools > Book Metadata Editor > Settings)

function BookMeta:addToMainMenu(menu_items)
    menu_items.bookmeta = {
        text         = _("Book Metadata Editor"),
        sorting_hint = "more_tools",
        sub_item_table = {
            {
                text     = _("Edit metadata for this book"),
                callback = function() self:showMain() end,
            },
            {
                text     = _("Set Gemini API key"),
                callback = function()
                    local current = getSetting("gemini_api_key", "")
                    local dlg
                    dlg = InputDialog:new{
                        title       = _("Gemini API Key"),
                        input       = current,
                        hint        = _("Your Google Gemini API key"),
                        description = _("Get a free key at aistudio.google.com/app/apikey"),
                        buttons     = {
                            {
                                {
                                    text     = _("Cancel"),
                                    callback = function() UIManager:close(dlg) end,
                                },
                                {
                                    text     = _("Save"),
                                    is_enter_default = true,
                                    callback = function()
                                        local key = dlg:getInputText():match("^%s*(.-)%s*$")
                                        UIManager:close(dlg)
                                        setSetting("gemini_api_key", key)
                                        if key ~= "" then
                                            UIManager:show(Notification:new{
                                                text    = _("Gemini API key saved."),
                                                timeout = 3,
                                            })
                                        end
                                    end,
                                },
                            },
                        },
                    }
                    UIManager:show(dlg)
                end,
            },
            {
                text     = _("Set Open Library contact email"),
                callback = function()
                    local current = getSetting("ol_email", "")
                    local dlg
                    dlg = InputDialog:new{
                        title       = _("Open Library Contact Email"),
                        input       = current,
                        hint        = _("your@email.com"),
                        description = _("Sent to Open Library as a User-Agent identifier per their usage guidelines."),
                        buttons     = {
                            {
                                {
                                    text     = _("Cancel"),
                                    callback = function() UIManager:close(dlg) end,
                                },
                                {
                                    text     = _("Save"),
                                    is_enter_default = true,
                                    callback = function()
                                        local email = dlg:getInputText():match("^%s*(.-)%s*$")
                                        UIManager:close(dlg)
                                        setSetting("ol_email", email)
                                        API.ol_user_email = email
                                        UIManager:show(Notification:new{
                                            text    = _("Open Library email saved."),
                                            timeout = 3,
                                        })
                                    end,
                                },
                            },
                        },
                    }
                    UIManager:show(dlg)
                end,
            },
            {
                text     = _("Clear Gemini API key"),
                callback = function()
                    UIManager:show(ConfirmBox:new{
                        text        = _("Clear the saved Gemini API key?"),
                        ok_text     = _("Clear"),
                        ok_callback = function()
                            setSetting("gemini_api_key", "")
                            UIManager:show(Notification:new{
                                text    = _("Gemini API key cleared."),
                                timeout = 3,
                            })
                        end,
                    })
                end,
            },
            {
                text     = _("About Book Metadata Editor"),
                callback = function()
                    UIManager:show(InfoMessage:new{
                        text = _(
                            "Book Metadata Editor\n\n"
                            .. "Edits and persists metadata directly into your EPUB or PDF files.\n\n"
                            .. "EPUB: Full read/write (title, author, series, description, cover, tags, etc.)\n\n"
                            .. "PDF: Reads all fields; writes basic Info dict (cover change not supported for PDF).\n\n"
                            .. "Gemini AI: Auto-fills all fields from the internet. Requires a free API key.\n\n"
                            .. "Open Library: Free cover image search, no account needed.\n\n"
                            .. "The book file is modified directly so metadata is visible to all apps and KOReader extensions."
                        ),
                    })
                end,
            },
        },
    }
end

return BookMeta
