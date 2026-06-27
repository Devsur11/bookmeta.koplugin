local _ = require("gettext")
return {
    name = "bookmeta",
    fullname = _("Book Metadata Editor"),
    description = _([[Edit and persist book metadata (title, author, series, cover, etc.) directly into the EPUB or PDF file. Optionally fetch metadata automatically using the Google Gemini API.]]),
    is_doc_only = true,
}
