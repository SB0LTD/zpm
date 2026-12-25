//! Pages made by hand, whole and damaged.
const std = @import("std");
const testing = std.testing;
const document = @import("document.sig");
const page_text = @import("page_text.sig");

const Pdf = struct {
    buf: [32 * 1024]u8 = undefined,
    n: usize = 0,
    at: [32]usize = @splat(0),
    count: usize = 0,

    fn put(self: *Pdf, comptime fmt: []const u8, args: anytype) void {
        self.n += (std.fmt.bufPrint(self.buf[self.n..], fmt, args) catch unreachable).len;
    }
    fn begin(self: *Pdf) void {
        self.n = 0;
        self.count = 0;
        self.put("%PDF-1.7\n", .{});
    }
    /// Objects are numbered 1, 2, 3 in order.
    fn object(self: *Pdf, body: []const u8) void {
        self.count += 1;
        self.at[self.count] = self.n;
        self.put("{d} 0 obj\n{s}\nendobj\n", .{ self.count, body });
    }
    fn stream(self: *Pdf, dict: []const u8, data: []const u8) void {
        self.count += 1;
        self.at[self.count] = self.n;
        self.put("{d} 0 obj\n<<{s}/Length {d}>>\nstream\n{s}\nendstream\nendobj\n", .{ self.count, dict, data.len, data });
    }
    fn end(self: *Pdf, extra: []const u8) []const u8 {
        const x = self.n;
        self.put("xref\n0 {d}\n0000000000 65535 f \n", .{self.count + 1});
        for (1..self.count + 1) |i| self.put("{d:0>10} 00000 n \n", .{self.at[i]});
        self.put("trailer\n<</Size {d}/Root 1 0 R{s}>>\nstartxref\n{d}\n%%EOF\n", .{ self.count + 1, extra, x });
        return self.buf[0..self.n];
    }
};

const helvetica = "<</Type/Font/Subtype/Type1/BaseFont/Helvetica>>";

/// One page whose content is `content`; its font F1 is object 5.
fn simple(p: *Pdf, content: []const u8, font: []const u8) void {
    p.begin();
    p.object("<</Type/Catalog/Pages 2 0 R>>");
    p.object("<</Type/Pages/Kids[3 0 R]/Count 1/Resources<</Font<</F1 5 0 R>>/XObject<</Im 7 0 R/Fm 8 0 R>>>>>>");
    p.object("<</Type/Page/Parent 2 0 R/MediaBox[0 0 612 792]/Contents 4 0 R>>");
    p.stream("", content);
    p.object(font);
}

var storage: page_text.Storage(4096, 1 << 20) = undefined;
var out: [64 * 1024]u8 = undefined;
var doc: document.Document = .{};
var pdf: Pdf = .{};

fn readPage(file: []const u8, index: usize) !page_text.PageText {
    try doc.open(file, storage.documentMemory());
    var r = page_text.Reader.init(&doc, storage.textMemory());
    return r.read(index, &out);
}

fn expectText(want: []const u8, content: []const u8, font: []const u8) !void {
    simple(&pdf, content, font);
    const p = try readPage(pdf.end(""), 0);
    try testing.expectEqualStrings(want, p.text);
    try testing.expect(!doc.rebuilt);
}

test "pdf text: words, lines, paragraphs, headings" {
    try expectText("Big title\n\nHello world\nnext (line)\n\nFar below",
        \\BT /F1 20 Tf 72 700 Td (Big title) Tj ET
        \\BT /F1 10 Tf 72 660 Td [(Hel)-20(lo)-300(wor)10(ld)] TJ 0 -12 Td (next \(line\)) Tj
        \\0 -50 Td (Far below) Tj ET
    , helvetica);
    simple(&pdf, "BT /F1 20 Tf 72 700 Td (Two line) Tj 0 -24 Td (title) Tj /F1 10 Tf 0 -30 Td (body text that is longer) Tj ET", helvetica);
    const p = try readPage(pdf.end(""), 0);
    try testing.expectEqual(@as(usize, 1), p.headings.len);
    try testing.expectEqualStrings("Two line\ntitle", p.text[p.headings[0].start..p.headings[0].end]);
}

test "pdf text: differences, ligatures, overprinted bold" {
    try expectText("office \u{5d0}\u{20ac}",
        \\BT /F1 10 Tf 72 700 Td (o\001ce \002\003) Tj ET
    , "<</Type/Font/Subtype/Type1/BaseFont/Helvetica/Encoding<</BaseEncoding/WinAnsiEncoding/Differences[1/ffi/afii57664/uni20AC.alt]>>>>");
    try expectText("Bold", "BT /F1 10 Tf 72 700 Td (Bold) Tj ET BT /F1 10 Tf 72.3 700 Td (Bold) Tj ET", helvetica);
}

const cid_font = "<</Type/Font/Subtype/Type0/BaseFont/X/Encoding/Identity-H/ToUnicode 6 0 R/DescendantFonts[<</Type/Font/Subtype/CIDFontType2/DW 500/W[40 41 250]>>]>>";
const hebrew_map =
    \\begincmap 1 begincodespacerange <0000> <FFFF> endcodespacerange
    \\2 beginbfrange <0001> <001B> <05D0> <0020> <007E> <0020> endbfrange
    \\2 beginbfchar <0080> <D83DDE00> <0081> <05B8> endbfchar
;

/// `seen` as it stands on the paper from left to right, in this font's codes.
fn drawn(seen: []const u8, buf: []u8) []const u8 {
    var n: usize = 0;
    var it = std.unicode.Utf8View.initUnchecked(seen).iterator();
    while (it.nextCodepoint()) |cp| {
        const code: u32 = switch (cp) {
            0x5D0...0x5EA => cp - 0x5D0 + 1,
            0x1F600 => 0x80,
            0x5B8 => 0x81,
            else => cp,
        };
        n += (std.fmt.bufPrint(buf[n..], "{X:0>4}", .{code}) catch unreachable).len;
    }
    return buf[0..n];
}

fn expectHebrew(want: []const u8, seen: []const u8) !void {
    var hex: [512]u8 = undefined;
    var content: [600]u8 = undefined;
    try expectContent(want, try std.fmt.bufPrint(&content, "BT /F1 10 Tf 72 700 Td <{s}> Tj ET", .{drawn(seen, &hex)}));
}

fn expectContent(want: []const u8, content: []const u8) !void {
    simple(&pdf, content, cid_font);
    pdf.stream("", hebrew_map);
    const p = try readPage(pdf.end(""), 0);
    try testing.expectEqualStrings(want, p.text);
}

test "pdf text: Hebrew drawn left to right comes out in reading order" {
    // Letters named one by one so that no editor turns them around.
    const shalom = "\u{5e9}\u{5dc}\u{5d5}\u{5dd}";
    const molahs = "\u{5dd}\u{5d5}\u{5dc}\u{5e9}";
    try expectHebrew(shalom, molahs);
    try expectHebrew(shalom ++ " 12 (" ++ shalom ++ ")", "(" ++ molahs ++ ") 12 " ++ molahs);
    try expectHebrew(shalom ++ " ab cd 1.25 " ++ shalom, molahs ++ " ab cd 1.25 " ++ molahs);
    try expectHebrew(shalom ++ " 50% \u{1F600}", "\u{1F600} 50% " ++ molahs);
    // Mostly English: the line runs from the left, the Hebrew in it is turned.
    try expectHebrew("the word " ++ shalom ++ " " ++ shalom ++ " here", "the word " ++ molahs ++ " " ++ molahs ++ " here");
    // Drawn letter by letter from the right, with a vowel over the second.
    try expectContent("\u{5e9}\u{5dc}\u{5b8}\u{5dd}", "BT /F1 10 Tf 90 700 Td <001A> Tj -5 0 Td <000D> Tj 0.5 0 Td <0081> Tj -5.5 0 Td <000E> Tj ET");
}

test "pdf text: forms, ActualText, turned text" {
    pdf.begin();
    pdf.object("<</Type/Catalog/Pages 2 0 R>>");
    pdf.object("<</Type/Pages/Kids[3 0 R]>>");
    pdf.object("<</Type/Page/Contents[4 0 R 4 0 R]/Resources<</XObject<</A 6 0 R>>>>>>");
    pdf.stream("", "q 1 0 0 1 0 -20 cm /A Do Q");
    pdf.object(helvetica);
    // The form draws itself as well: that must end.
    pdf.stream("/Type/XObject/Subtype/Form/Resources<</Font<</F1 5 0 R>>/XObject<</A 6 0 R>>>>", "BT /F1 10 Tf 9 90 Td /Span<</ActualText(said)>>BDC (xx) Tj (yy) Tj EMC ( end) Tj ET /A Do");
    const p = try readPage(pdf.end(""), 0);
    try testing.expectEqualStrings("said end", p.text);
    try expectText("up and\nup", "BT /F1 10 Tf 0 1 -1 0 300 100 Tm (up) Tj ( and) Tj 0 -12 Td (up) Tj ET", helvetica);
}

test "pdf text: a scan, an empty page and unknown letters are named" {
    pdf.begin();
    pdf.object("<</Type/Catalog/Pages 2 0 R>>");
    pdf.object("<</Type/Pages/Kids[3 0 R 5 0 R 7 0 R]>>");
    pdf.object("<</Type/Page/Contents 4 0 R/Resources<</XObject<</Im 6 0 R>>>>>>");
    pdf.stream("", "q 600 0 0 800 0 0 cm /Im Do Q");
    pdf.object("<</Type/Page>>");
    pdf.stream("/Type/XObject/Subtype/Image/Width 1/Height 1", "x");
    pdf.object("<</Type/Page/Contents 8 0 R/Resources<</Font<</F1 9 0 R>>>>>>");
    pdf.stream("", "BT /F1 9 Tf <00010002> Tj ET");
    pdf.object("<</Type/Font/Subtype/Type0/BaseFont/X/Encoding/Identity-H/DescendantFonts[<</Type/Font/Subtype/CIDFontType2>>]>>");
    const file = pdf.end("");
    try testing.expectEqual(page_text.Status.scan, (try readPage(file, 0)).status);
    try testing.expectEqual(page_text.Status.empty, (try readPage(file, 1)).status);
    const p = try readPage(file, 2);
    try testing.expectEqual(page_text.Status.unreadable, p.status);
    try testing.expectEqual(@as(u32, 2), p.unknown);
}

test "pdf text: encrypted files and files that are no PDF" {
    simple(&pdf, "", helvetica);
    try testing.expectError(error.Encrypted, doc.open(pdf.end("/Encrypt<</Filter/Standard>>"), storage.documentMemory()));
    try testing.expectError(error.NotPdf, doc.open("PK\x03\x04", storage.documentMemory()));
    try testing.expectError(error.Damaged, doc.open("%PDF-1.4\nnothing here", storage.documentMemory()));
}

test "pdf text: object streams and stream references" {
    pdf.begin();
    const packed_objects = "1 0 2 27 3 60 <</Type/Catalog/Pages 2 0 R>><</Type/Pages/Kids[3 0 R]>>     <</Type/Page/Contents 5 0 R/Resources<</Font<</F1 6 0 R>>>>>>";
    var head: [64]u8 = undefined;
    pdf.count = 3;
    pdf.stream(try std.fmt.bufPrint(&head, "/Type/ObjStm/N 3/First {d}", .{std.mem.find(u8, packed_objects, "<<").?}), packed_objects);
    pdf.stream("", "BT /F1 9 Tf (packed) Tj ET");
    pdf.object(helvetica);
    const x = pdf.n;
    var rows: [8 * 4]u8 = undefined;
    for (0..8) |i| {
        const kind: u8 = if (i == 0) 0 else if (i <= 3) 2 else 1;
        const at: usize = if (i == 0) 0 else if (i <= 3) 4 else if (i == 7) x else pdf.at[i];
        rows[i * 4 ..][0..4].* = .{ kind, @intCast(at >> 8), @intCast(at & 255), @intCast(if (kind == 2) i - 1 else 0) };
    }
    pdf.stream("/Type/XRef/Size 8/W[1 2 1]/Root 1 0 R", &rows);
    pdf.put("startxref\n{d}\n%%EOF", .{x});
    try testing.expectEqualStrings("packed", (try readPage(pdf.buf[0..pdf.n], 0)).text);
    try testing.expect(!doc.rebuilt);
    // The same with the pointer to the references broken.
    pdf.buf[pdf.n - 7] = '9';
    try testing.expectEqualStrings("packed", (try readPage(pdf.buf[0..pdf.n], 0)).text);
    try testing.expect(doc.rebuilt);
}

test "pdf text: any damage ends in an answer or an error" {
    simple(&pdf, "BT /F1 10 Tf 72 700 Td [(ab)-300(cd)] TJ T* <0102> ' /Fm Do ET", cid_font);
    pdf.stream("", hebrew_map);
    pdf.stream("/Subtype/Image", "x");
    pdf.stream("/Subtype/Form/Matrix[1 0 0 1 0 0]", "BT (x) Tj ET /Fm Do");
    const whole = pdf.end("");
    var copy: [8192]u8 = undefined;
    var random = std.Random.DefaultPrng.init(7);
    const r = random.random();
    for (0..6000) |round| {
        const file = copy[0..whole.len];
        @memcpy(file, whole);
        for (0..1 + round % 8) |_| {
            const at = r.uintLessThan(usize, file.len);
            switch (r.uintLessThan(u8, 3)) {
                0 => file[at] = r.int(u8),
                1 => file[at] = "()<>[]/%0129 R"[r.uintLessThan(usize, 14)],
                else => {
                    const from = r.uintLessThan(usize, file.len);
                    const n = @min(r.uintLessThan(usize, 40), file.len - @max(at, from));
                    std.mem.copyForwards(u8, file[at..][0..n], file[from..][0..n]);
                },
            }
        }
        const cut = if (round % 5 == 0) r.uintLessThan(usize, file.len) else file.len;
        doc.open(file[0..cut], storage.documentMemory()) catch continue;
        var reader = page_text.Reader.init(&doc, storage.textMemory());
        for (0..@min(doc.page_count, 3)) |i| {
            const p = reader.read(i, &out) catch continue;
            try testing.expect(std.unicode.utf8ValidateSlice(p.text));
        }
    }
}
