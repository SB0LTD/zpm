//! Any supported file to a `Doc`: finds out what the file is, reads it, and
//! says plainly when it cannot. Content decides before the name does: a PDF
//! called .txt is read as a PDF.
const std = @import("std");
const pdf = @import("pdf_render");
const document = @import("doc.sig");
const charset = @import("charset.sig");
const zip = @import("zip.sig");
const office = @import("office.sig");
const html = @import("html.sig");
const plain = @import("plain.sig");
const books = @import("books.sig");

pub const Format = enum(u8) {
    text, markdown, html, csv, tsv, json, jsonl, code, pdf, docx, pptx, xlsx, _,

    // Not fields: a switch over the ones above stays complete without them.
    pub const epub: Format = @enumFromInt(12);
    pub const odt: Format = @enumFromInt(13);
    pub const ods: Format = @enumFromInt(14);
    pub const odp: Format = @enumFromInt(15);
    pub const rtf: Format = @enumFromInt(16);
    pub const mail: Format = @enumFromInt(17);
    /// Known only by the words that the program found for them.
    pub const picture: Format = @enumFromInt(18);
    pub const film: Format = @enumFromInt(19);
};

pub const Error = document.Error || charset.Error || zip.Error || office.Error || books.Error || error{
    /// A known kind of file that this program does not read.
    UnsupportedFormat,
    /// Holds keys and passwords by custom, such as .env.
    SecretFile,
    /// Needs a password.
    Encrypted,
    Damaged,
    /// No text at all, only pictures.
    OnlyScans,
    /// Text whose fonts do not say which letters they show.
    Unreadable,
    NoText,
    /// A picture or a film, and nobody there who could look at it.
    NotSeen,
    TooLarge,
    TooMuchWork,
    Cancelled,
};

/// One sentence for the user.
pub fn explain(err: Error) []const u8 {
    return switch (err) {
        error.TextFull, error.TooManyBlocks, error.TooManyStrings => "The document has more text than fits.",
        error.TooManyPages => "The document has too many pages.",
        error.NotText => "This is not a text file.",
        error.UnsupportedEncoding => "The text uses a character set that is not supported. Save it as UTF-8 and try again.",
        error.NotZip, error.ZipDamaged, error.MissingPart, error.Damaged => "The file is damaged or incomplete.",
        error.ZipEncrypted, error.Encrypted => "The file is protected with a password and cannot be read.",
        error.ZipMethod => "The file is compressed in a way that is not supported.",
        error.ZipTooLarge, error.BufferTooSmall, error.TooLarge => "The file unpacks to more than is allowed.",
        error.TooManyEntries => "The file contains too many parts.",
        error.UnsupportedFormat => "This kind of file is not supported.",
        error.SecretFile => "Files that hold keys or passwords are not read.",
        error.OnlyScans => "The document contains only pictures of pages. Reading them needs character recognition.",
        error.Unreadable => "The document does not say which letters its fonts show, so its text cannot be read.",
        error.NoText => "The document contains no text.",
        error.NotSeen => "Nobody could look at this picture or film.",
        error.TooMuchWork => "The file takes too much work to read and may be made to do so.",
        error.Cancelled => "Stopped.",
    };
}

/// Memory for reading; `scratch` holds unpacked parts and converted text.
pub const Work = struct {
    scratch: []u8,
    pdf_document: pdf.document.Memory,
    pdf_text: pdf.page_text.Memory,
};

pub fn Storage(comptime scratch_bytes: usize, comptime pdf_objects: usize, comptime pdf_bytes: usize) type {
    return struct {
        scratch: [scratch_bytes]u8,
        pdf: pdf.page_text.Storage(pdf_objects, pdf_bytes),

        pub fn work(self: *@This()) Work {
            return .{ .scratch = &self.scratch, .pdf_document = self.pdf.documentMemory(), .pdf_text = self.pdf.textMemory() };
        }
    };
}

pub const Options = struct {
    /// The user's choice when the guess was wrong.
    charset: ?charset.Charset = null,
    /// Called as pages are read; false stops the work.
    progress: ?Progress = null,
    /// What a ZIP based file may unpack to in all.
    unpack_limit: u64 = 1 << 30,
    /// The file `bytes` came from, for `sight`.
    path: []const u8 = "",
    sight: ?Sight = null,
    /// `bytes` are words about a file of this kind, written as Markdown.
    told: ?Format = null,
};

/// Eyes that the program lends: words for what is only a picture. What they
/// return holds until the next call. Null: it was not looked at. Empty: there
/// is nothing to read.
pub const Sight = struct {
    ctx: *anyopaque,
    /// Read pages that have no text of their own.
    scans: bool = true,
    /// Describe pictures that stand in a document.
    figures: bool = false,
    /// Page `number` (from 1) of the PDF at `path`.
    page: *const fn (ctx: *anyopaque, path: []const u8, number: u32, what: What) error{Cancelled}!?[]const u8,
    /// A PNG or JPEG out of the document at `path`.
    picture: *const fn (ctx: *anyopaque, path: []const u8, name: []const u8, bytes: []const u8) error{Cancelled}!?[]const u8,

    pub const What = enum { scan, figures };
};

pub const Progress = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, done: u32, total: u32) bool,
};

const code_types = " c h cc cpp cxx hpp hh cs java kt kts swift go rs zig sig zon py pyi rb php pl pm lua r jl m mm js mjs cjs ts tsx jsx vue svelte css scss less sql sh bash zsh fish ps1 psm1 bat cmd asm s v sv vhd dart scala clj cljs ex exs erl hs ml mli fs fsx vb pas f f90 toml yaml yml ini cfg conf properties gradle cmake mk make dockerfile proto graphql tf nix tex bib diff patch xml xsd xsl svg rss atom plist ipynb ";
const closed_types = " doc xls ppt dot xlt pps mobi pages numbers key msg one vsd pub png jpg jpeg gif webp bmp tif tiff heic ico mp3 wav flac ogg m4a mp4 mov webm mkv avi zip rar 7z gz tar exe dll so bin iso gguf safetensors onnx db sqlite ";
const secret_names = [_][]const u8{ ".env", ".netrc", ".pgpass", ".npmrc", ".pypirc", "id_rsa", "id_dsa", "id_ecdsa", "id_ed25519", "credentials" };
const secret_types = " pem key pfx p12 kdbx keystore jks ";

pub fn extension(name: []const u8) []const u8 {
    const slash = if (std.mem.findLastAny(u8, name, "/\\")) |s| s + 1 else 0;
    const base = name[slash..];
    const dot = std.mem.findScalarLast(u8, base, '.') orelse return "";
    return base[dot + 1 ..];
}

fn listed(list: []const u8, ext: []const u8) bool {
    var buf: [16]u8 = undefined;
    if (ext.len == 0 or ext.len > 14) return false;
    buf[0] = ' ';
    const low = loweredInto(buf[1..], ext);
    buf[low.len + 1] = ' ';
    return std.mem.find(u8, list, buf[0 .. low.len + 2]) != null;
}

pub fn isSecret(name: []const u8) bool {
    const slash = if (std.mem.findLastAny(u8, name, "/\\")) |s| s + 1 else 0;
    const base = name[slash..];
    for (secret_names) |s| if (std.ascii.eqlIgnoreCase(base, s)) return true;
    return std.ascii.startsWithIgnoreCase(base, ".env.") or listed(secret_types, extension(base));
}

/// Whether a file of this name is worth opening; `null` when only its content
/// can tell.
pub fn formatOfName(name: []const u8) Error!?Format {
    if (isSecret(name)) return error.SecretFile;
    const ext = extension(name);
    const map = .{
        .{ " md markdown mdx mdown rst ", Format.markdown }, .{ " htm html xhtml ", Format.html }, .{ " csv ", Format.csv },
        .{ " tsv tab ", Format.tsv },                        .{ " json geojson ", Format.json },   .{ " jsonl ndjson ", Format.jsonl },
        .{ " txt text log srt vtt ", Format.text },          .{ " pdf ", Format.pdf },             .{ " docx docm dotx dotm ", Format.docx },
        .{ " pptx pptm potx ppsx ", Format.pptx },           .{ " xlsx xlsm xltx ", Format.xlsx },
        .{ " epub ", Format.epub },                          .{ " odt ott ", Format.odt },       .{ " ods ots ", Format.ods },
        .{ " odp otp ", Format.odp },                        .{ " rtf ", Format.rtf },                .{ " eml mht mhtml ", Format.mail },
    };
    inline for (map) |m| if (listed(m[0], ext)) return m[1];
    if (listed(code_types, ext)) return .code;
    if (listed(closed_types, ext)) return error.UnsupportedFormat;
    return null;
}

/// Read `bytes` into `doc`, which starts empty.
pub fn read(name: []const u8, bytes: []const u8, options: Options, work: Work, doc: *document.Doc) Error!Format {
    if (isSecret(name)) return error.SecretFile;
    if (options.told) |format| {
        try doc.put(bytes);
        try plain.readMarkdown(doc);
        try finish(doc);
        return format;
    }
    if (std.mem.find(u8, bytes[0..@min(bytes.len, 1024)], "%PDF-") != null) {
        try readPdf(bytes, options, work, doc);
        return .pdf;
    }
    if (std.mem.startsWith(u8, bytes, "\xD0\xCF\x11\xE0\xA1\xB1\x1A\xE1")) {
        // The old container: also what holds a new file with a password.
        const mark = "E\x00n\x00c\x00r\x00y\x00p\x00t\x00e\x00d\x00P\x00a\x00c\x00k\x00a\x00g\x00e\x00";
        return if (std.mem.find(u8, bytes, mark) != null) error.Encrypted else error.UnsupportedFormat;
    }
    if (std.mem.startsWith(u8, bytes, "PK\x03\x04")) {
        var a = try zip.Archive.open(bytes, options.unpack_limit);
        const kind = office.kindOf(&a) orelse {
            const other = books.kindOf(&a) orelse return error.UnsupportedFormat;
            try books.read(other, &a, work.scratch, doc);
            try figures(&a, options, work.scratch, doc);
            try finish(doc);
            return switch (other) {
                .epub => .epub,
                .odt => .odt,
                .ods => .ods,
                .odp => .odp,
            };
        };
        try office.read(kind, &a, work.scratch, doc);
        try figures(&a, options, work.scratch, doc);
        try finish(doc);
        return switch (kind) {
            .docx => .docx,
            .pptx => .pptx,
            .xlsx => .xlsx,
        };
    }
    var format = (try formatOfName(name)) orelse Format.text;
    switch (format) {
        .pdf, .docx, .pptx, .xlsx, .epub, .odt, .ods, .odp => return error.Damaged,
        .mail => {
            try books.readMail(bytes, work.scratch, doc);
            try finish(doc);
            return .mail;
        },
        .rtf => if (!std.mem.startsWith(u8, bytes, "{\\rtf")) {
            format = .text;
        },
        else => {},
    }
    if (std.mem.startsWith(u8, bytes, "{\\rtf")) {
        try books.readRtf(bytes, doc);
        try finish(doc);
        return .rtf;
    }
    const start = std.mem.trimStart(u8, bytes[0..@min(bytes.len, 512)], " \t\r\n\xEF\xBB\xBF");
    if (format == .text and (std.ascii.startsWithIgnoreCase(start, "<!doctype html") or std.ascii.startsWithIgnoreCase(start, "<html"))) format = .html;
    const named: ?charset.Charset = if (format == .html) (if (html.namedCharset(bytes)) |n| charset.byName(n) else null) else null;
    if (format == .html) {
        const r = try charset.decode(bytes, named, options.charset, work.scratch);
        note(doc, r);
        try html.read(r.text, doc);
        try finish(doc);
        return format;
    }
    // The text as it is, with blocks laid over it.
    const r = try charset.decode(bytes, named, options.charset, doc.mem.text);
    note(doc, r);
    if (r.text.ptr != doc.mem.text.ptr) {
        try doc.put(r.text);
    } else doc.len = r.text.len;
    switch (format) {
        .markdown => try plain.readMarkdown(doc),
        .csv => try plain.readTable(doc, separator(doc.text())),
        .tsv => try plain.readTable(doc, '\t'),
        .json => try plain.readJson(doc),
        .jsonl => try plain.readJsonLines(doc),
        .code => try plain.readCode(doc),
        else => try plain.readText(doc),
    }
    try finish(doc);
    return format;
}

/// The pictures of an office document or a book, after its text. On which
/// page they stand is not said.
fn figures(a: *zip.Archive, options: Options, scratch: []u8, doc: *document.Doc) Error!void {
    const sight = options.sight orelse return;
    if (!sight.figures) return;
    var it = a.iterator();
    while (it.next()) |e| {
        const ext = extension(e.name);
        if (e.isFolder() or !(std.ascii.eqlIgnoreCase(ext, "png") or std.ascii.eqlIgnoreCase(ext, "jpg") or std.ascii.eqlIgnoreCase(ext, "jpeg"))) continue;
        // A damaged picture is left out; the text was read.
        const bytes = a.extract(e, scratch) catch continue;
        const slash = if (std.mem.findScalarLast(u8, e.name, '/')) |s| s + 1 else 0;
        const name = e.name[slash..];
        const words = std.mem.trim(u8, try sight.picture(sight.ctx, options.path, name, bytes) orelse continue, " \r\n\t");
        if (words.len == 0) continue;
        try doc.begin(.paragraph);
        try doc.put("Picture ");
        try doc.put(name);
        try doc.put(": ");
        try doc.put(words);
        try doc.end(.paragraph, 0);
        if (doc.block_count > 0) doc.mem.blocks[doc.block_count - 1].page = document.none;
    }
}
/// Words that somebody read off a page: blocks set apart by empty lines.
fn readOff(doc: *document.Doc, words: []const u8) Error!bool {
    const from = doc.block_count;
    var it = std.mem.splitSequence(u8, words, "\n\n");
    while (it.next()) |part| {
        const p = std.mem.trim(u8, std.mem.trimStart(u8, std.mem.trim(u8, part, " \r\n\t"), "#"), " \r\n\t");
        if (p.len == 0) continue;
        try doc.begin(.paragraph);
        try doc.put(p);
        try doc.end(.paragraph, 0);
    }
    return doc.block_count > from;
}

fn note(doc: *document.Doc, r: charset.Result) void {
    doc.notes.guessed_encoding = r.guessed;
    doc.notes.replaced_characters = r.replaced > 0;
}

/// Files called .csv use semicolons where the comma is the decimal sign.
fn separator(text: []const u8) u8 {
    const line = text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len];
    var best: u8 = ',';
    var most: usize = 0;
    for ([_]u8{ ',', ';', '\t', '|' }) |c| {
        const n = std.mem.countScalar(u8, line, c);
        if (n > most) {
            most = n;
            best = c;
        }
    }
    return best;
}

fn finish(doc: *document.Doc) Error!void {
    for (doc.blocks()) |b| {
        const own = b.kind == .heading and b.page != document.none and doc.unit == .sheet;
        if (!own) break;
    } else return error.NoText;
    if (doc.title_len == 0) for (doc.blocks()[0..@min(doc.block_count, 8)]) |b| if (b.kind == .heading) {
        doc.setTitle(doc.text()[b.start..b.end]);
        break;
    };
}

fn readPdf(bytes: []const u8, options: Options, work: Work, doc: *document.Doc) Error!void {
    var file: pdf.document.Document = .{};
    file.open(bytes, work.pdf_document) catch |err| return pdfError(err);
    var reader = pdf.page_text.Reader.init(&file, work.pdf_text);
    doc.unit = .page;
    const total: u32 = @intCast(file.page_count);
    var scans: usize = 0;
    var unreadable: usize = 0;
    for (0..file.page_count) |i| {
        if (options.progress) |p| if (!p.call(p.ctx, @intCast(i), total)) return error.Cancelled;
        try doc.beginPage();
        const base: u32 = @intCast(doc.len);
        const page = reader.read(i, doc.mem.text[doc.len..]) catch |err| switch (err) {
            // The page's text did not fit in what is left of the document.
            error.TooLarge => return if (doc.mem.text.len - doc.len < 1 << 20) error.TextFull else error.TooLarge,
            else => |e| return pdfError(e),
        };
        doc.len += page.text.len;
        if (page.guessed > 0) doc.notes.guessed_letters = true;
        if (page.damaged) doc.notes.damaged_parts = true;
        var status: document.PageStatus = switch (page.status) {
            .text => if (page.damaged) .damaged else .text,
            .empty => .empty,
            .scan => .scan,
            .unreadable => .unreadable,
        };
        if (options.sight) |sight| if (sight.scans and (status == .scan or status == .unreadable)) {
            if (try sight.page(sight.ctx, options.path, @intCast(i + 1), .scan)) |words| status = if (try readOff(doc, words)) .text else .empty;
        };
        switch (status) {
            .scan => scans += 1,
            .unreadable => unreadable += 1,
            else => {},
        }
        // Blocks: headings, and what empty lines set apart.
        var at: usize = 0;
        var next_heading: usize = 0;
        while (at < page.text.len) {
            while (next_heading < page.headings.len and page.headings[next_heading].start < at) next_heading += 1;
            if (next_heading < page.headings.len and page.headings[next_heading].start == at) {
                const h = page.headings[next_heading];
                try doc.mark(base + h.start, base + h.end, .heading, 1);
                // The size for now; levels are known when all pages are.
                doc.mem.blocks[doc.block_count - 1].level = @intFromFloat(std.math.clamp(h.size * 2, 1, 255));
                at = h.end;
            } else {
                var end = std.mem.findPos(u8, page.text, at, "\n\n") orelse page.text.len;
                if (next_heading < page.headings.len) end = @min(end, page.headings[next_heading].start);
                const body = std.mem.trimEnd(u8, page.text[at..end], "\n ");
                if (body.len > 0) try doc.mark(base + @as(u32, @intCast(at)), base + @as(u32, @intCast(at + body.len)), .paragraph, 0);
                at = end;
            }
            while (at < page.text.len and page.text[at] == '\n') at += 1;
        }
        if (options.sight) |sight| if (sight.figures and page.status == .text and page.pictures > 0) {
            if (try sight.page(sight.ctx, options.path, @intCast(i + 1), .figures)) |words| {
                const w = std.mem.trim(u8, words, " \r\n\t");
                if (w.len > 0) {
                    try doc.begin(.paragraph);
                    try doc.put("Pictures on this page: ");
                    try doc.put(w);
                    try doc.end(.paragraph, 0);
                }
            }
        };
        doc.endPage(status);
    }
    doc.notes.has_scans = scans > 0;
    doc.notes.has_unreadable_pages = unreadable > 0;
    setLevels(doc);
    if (doc.block_count == 0) return if (scans > 0) error.OnlyScans else if (unreadable > 0) error.Unreadable else error.NoText;
    // The file's own title, if it has one.
    if (file.getDict(file.trailer, "Info")) |info| {
        const t = file.get(info, "Title") catch .none;
        var buf: [512]u8 = undefined;
        if (t == .string) if (t.string.bytes(&buf)) |b| {
            var out: [1024]u8 = undefined;
            const utf16 = std.mem.startsWith(u8, b, "\xFE\xFF");
            if (charset.decode(b, null, if (utf16) .utf16be else .windows_1252, &out)) |r| doc.setTitle(r.text) else |_| {}
        };
    } else |_| {}
    try finish(doc);
}

fn pdfError(err: pdf.page_text.Error) Error {
    return switch (err) {
        error.NotPdf, error.Damaged, error.UnsupportedFilter => error.Damaged,
        error.Encrypted => error.Encrypted,
        error.TooLarge, error.TooManyObjects, error.TooManyGlyphs => error.TooLarge,
        error.TooManyPages => error.TooManyPages,
        error.TooMuchWork => error.TooMuchWork,
        error.Cancelled => error.Cancelled,
    };
}

/// The largest headings are of level 1, the next size of level 2, and so on.
fn setLevels(doc: *document.Doc) void {
    var sizes: std.StaticBitSet(256) = .empty;
    const blocks = doc.mem.blocks[0..doc.block_count];
    for (blocks) |b| if (b.kind == .heading) sizes.set(b.level);
    var level: [256]u8 = @splat(1);
    var n: u8 = 0;
    var last: usize = 1000;
    var s: usize = 256;
    while (s > 0) {
        s -= 1;
        if (!sizes.isSet(s)) continue;
        // Sizes a twentieth apart are the same.
        if (s * 20 < last * 19 and n < 6) {
            n += 1;
            last = s;
        }
        level[s] = @max(n, 1);
    }
    doc.resetSections();
    const count = doc.block_count;
    const pages = doc.page_count;
    doc.block_count = 0;
    for (0..count) |i| {
        const b = blocks[i];
        // Written over itself, one by one.
        doc.page_count = b.page + 1;
        doc.mark(b.start, b.end, b.kind, if (b.kind == .heading) level[b.level] else 0) catch unreachable;
    }
    doc.page_count = pages;
}

test {
    _ = @import("extract_test.sig");
}

fn loweredInto(to: []u8, text: []const u8) []u8 {
    for (to[0..text.len], text) |*c, x| c.* = std.ascii.toLower(x);
    return to[0..text.len];
}
