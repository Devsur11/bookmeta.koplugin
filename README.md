# Book Metadata Editor (bookmeta.koplugin)

A [KOReader](https://koreader.rocks) plugin to read, edit, and persist book metadata directly into EPUB and PDF files.

## Features

- **Edit fields in-app**: Modify title, author, series, description, publisher, publication date, language, and tags through a simple input-dialog interface.
- **Auto-fill via Gemini**: Send a title/author query to Google's Gemini API and automatically populate all metadata fields from the JSON response.
- **Cover management**:
  - Browse the local filesystem for an image to use as a cover.
  - Search Open Library's free cover database (requires Wi-Fi) and preview/download covers.
  - Preview the book's current cover image.
- **Persist directly into the file**: Metadata is written into the EPUB's OPF XML or the PDF's Info dictionary. A backup is created automatically before writing.
- **Google Gemini integration**: Prompts the user for an API key on first use (stored locally).

## Supported Formats

| Format | Read | Write | Cover |
|--------|------|-------|-------|
| EPUB   |  OPF XML parsing |  Pure-Lua ZIP writer (no external `zip` needed) |  Supports embedded cover replacement |
| PDF    |  `mutool info` / XMP |  Info dictionary incremental update |  Not supported |

## Installation

1. Copy the `bookmeta.koplugin` folder into KOReader's `plugins/` directory.
   - **Kindle**: `mnt/us/koreader/plugins/`
   - **Kobo**: `.adds/koreader/plugins/`
   - **Other**: Check your KOReader installation path.
2. Restart KOReader.
3. Open a book, tap **Tools → Book Metadata Editor** from the top menu.

## Usage

### Basic editing
1. Open any EPUB or PDF and launch the plugin from the top menu.
2. Tap any field (Title, Author, Series, etc.) to edit it.
3. Tap **Save** to write changes back to the book file. KOReader reloads the document automatically.

### Auto-fill with Gemini
1. In the editor, tap **Auto-fill (Gemini)**.
2. If you haven't set an API key, you'll be prompted to enter one (get a free key at [aistudio.google.com/app/apikey](https://aistudio.google.com/app/apikey)).
3. The plugin sends the book's title and author to Gemini and fills in all matching fields.
4. Review the results and save.

### Changing the cover
1. In the editor, tap **Cover** to open the cover options menu.
2. **Choose image from files** - browse the local filesystem and pick a `.jpg`, `.jpeg`, or `.png`.
3. **Search Open Library** - enter a search query; results appear as a list. Tap a result to download and preview the cover. After previewing, choose "Use it" or "Back".

### Settings
The plugin stores two settings locally:
- **Gemini API key** (for auto-fill)
- **Open Library contact email** (required by Open Library's usage policy; sent in the User-Agent header)

These are accessible via **Tools → Book Metadata Editor → Settings**.

## Requirements

- KOReader 2023.06+ (uses `ImageViewer`, `PathChooser`, `NetworkMgr`, and other modern widgets).
- Network connectivity for Open Library search and Gemini auto-fill.
- A free Google Gemini API key for the auto-fill feature.

## Technical Notes

- **No external binaries**: EPUB writing uses a pure-Lua ZIP implementation (CRC-32 via nibble-XOR lookups - no bitop library needed). No `zip`, `python`, or `exiftool` required.
- **Namespaced XML**: Correctly handles both `<metadata>` and `<opf:metadata>` (and other namespace prefixes) in OPF files.
- **Self-closing tags**: Handles `<dc:subject/>` style elements inside OPF XML.
- **HTTP**: Uses KOReader's bundled `curl` for all network requests, with timeout and HTTP status code capture.
- **Cover images**: Downloaded cover images are stored as temp files and cleaned up after save or cancel.
- **Backups**: Before modifying a book file, the plugin creates a `.bak` copy alongside the original.

## License

This plugin is distributed under the same terms as KOReader itself (AGPLv3).
