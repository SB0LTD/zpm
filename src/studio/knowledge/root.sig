//! Documents as knowledge: reading files into text with positions, cutting it
//! into passages, finding passages by their words, knowledge bases on disk,
//! linked folders; and chats out of and into files. No heap; everything is
//! made for files that nobody vouches for.
pub const doc = @import("doc.sig");
pub const charset = @import("charset.sig");
pub const zip = @import("zip.sig");
pub const xml = @import("xml.sig");
pub const office = @import("office.sig");
pub const html = @import("html.sig");
pub const books = @import("books.sig");
pub const plain = @import("plain.sig");
pub const json_value = @import("json_value.sig");
pub const extract = @import("extract.sig");
pub const words = @import("words.sig");
pub const chunk = @import("chunk.sig");
pub const search = @import("search.sig");
pub const base = @import("base.sig");
pub const folders = @import("folders.sig");
pub const catalog = @import("catalog.sig");
pub const watch = @import("watch.sig");
pub const chat_parts = @import("chat_parts.sig");
pub const chat_export = @import("chat_export.sig");
pub const chat_import = @import("chat_import.sig");

test {
    _ = doc;
    _ = charset;
    _ = zip;
    _ = xml;
    _ = office;
    _ = html;
    _ = books;
    _ = plain;
    _ = json_value;
    _ = extract;
    _ = words;
    _ = chunk;
    _ = search;
    _ = base;
    _ = folders;
    _ = catalog;
    _ = watch;
    _ = chat_parts;
    _ = chat_export;
    _ = chat_import;
    _ = @import("chat_test.sig");
}
