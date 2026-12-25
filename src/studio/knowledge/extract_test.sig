const std = @import("std");
const testing = std.testing;
const document = @import("doc.sig");
const extract = @import("extract.sig");
const zip = @import("zip.sig");

var out: document.Storage(1 << 20, 4096, 64) = undefined;
var work: extract.Storage(1 << 20, 4096, 1 << 20) = undefined;
var file_buf: [64 * 1024]u8 = undefined;

fn read(name: []const u8, bytes: []const u8) !document.Doc {
    var d = document.Doc.init(out.memory());
    _ = try extract.read(name, bytes, .{}, work.work(), &d);
    return d;
}

fn expectKinds(d: *const document.Doc, want: []const document.Kind) !void {
    try testing.expectEqual(want.len, d.blocks().len);
    for (want, d.blocks()) |k, b| try testing.expectEqual(k, b.kind);
}

const Part = struct { []const u8, []const u8 };

fn package(parts: []const Part) ![]const u8 {
    var w: zip.Writer = .{ .buf = &file_buf };
    for (parts) |p| try w.add(p[0], p[1]);
    return w.finish();
}

test "extract: Word" {
    const file = try package(&.{
        .{ "word/styles.xml", "<w:styles><w:style w:styleId=\"a1\"><w:name w:val=\"heading 1\"/></w:style><w:style w:styleId=\"x\"><w:basedOn w:val=\"a1\"/><w:pPr><w:outlineLvl w:val=\"1\"/></w:pPr></w:style></w:styles>" },
        .{
            "word/document.xml",
            \\<w:document><w:body><w:p><w:pPr><w:pStyle w:val="a1"/></w:pPr><w:r><w:t>Head</w:t></w:r></w:p>
            \\<w:p><w:r><w:t xml:space="preserve">One &amp; </w:t></w:r><w:del><w:r><w:t>gone</w:t></w:r></w:del><w:r><w:t>two</w:t><w:tab/><w:t>three</w:t><w:br/><w:t>line</w:t></w:r></w:p>
            \\<w:p><w:pPr><w:pStyle w:val="x"/></w:pPr><w:r><w:t>Sub</w:t></w:r></w:p>
            \\<w:p><w:pPr><w:numPr><w:ilvl w:val="0"/></w:numPr></w:pPr><w:r><w:t>item</w:t></w:r></w:p>
            \\<w:tbl><w:tr><w:tc><w:p><w:r><w:t>a</w:t></w:r></w:p><w:p><w:r><w:t>b</w:t></w:r></w:p></w:tc><w:tc><w:p/></w:tc><w:tc><w:p><w:r><w:t>c</w:t></w:r></w:p></w:tc></w:tr></w:tbl>
            \\<w:p><mc:AlternateContent><mc:Choice><w:t>box</w:t></mc:Choice><mc:Fallback><w:t>box</w:t></mc:Fallback></mc:AlternateContent></w:p></w:body></w:document>
        },
        .{ "word/footnotes.xml", "<w:footnotes><w:footnote><w:p><w:r><w:t>note 1</w:t></w:r></w:p></w:footnote></w:footnotes>" },
    });
    const d = try read("a.docx", file);
    try testing.expectEqualStrings("Head\n\nOne & two\tthree\nline\n\nSub\n\nitem\n\na b |  | c\n\nbox\n\nnote 1", d.text());
    try expectKinds(&d, &.{ .heading, .paragraph, .heading, .list_item, .table_row, .paragraph, .note });
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("Head > Sub", d.path(d.blocks()[3].section, &buf));
    try testing.expectEqualStrings("Head", d.title());
}

test "extract: PowerPoint" {
    const d = try read("a.pptx", try package(&.{
        .{ "ppt/presentation.xml", "<p:presentation><p:sldIdLst><p:sldId id=\"256\" r:id=\"r2\"/><p:sldId id=\"257\" r:id=\"r1\"/></p:sldIdLst></p:presentation>" },
        .{ "ppt/_rels/presentation.xml.rels", "<Relationships><Relationship Id=\"r1\" Type=\"t/slide\" Target=\"slides/slide1.xml\"/><Relationship Id=\"r2\" Type=\"t/slide\" Target=\"/ppt/slides/slide2.xml\"/></Relationships>" },
        .{ "ppt/slides/slide1.xml", "<p:sld><p:sp><p:nvPr><p:ph type=\"sldNum\"/></p:nvPr><a:p><a:t>7</a:t></a:p></p:sp></p:sld>" },
        .{ "ppt/slides/slide2.xml", "<p:sld><p:sp><p:nvPr><p:ph type=\"title\"/></p:nvPr><a:p><a:r><a:t>Title</a:t></a:r></a:p></p:sp><p:sp><a:p><a:t>body</a:t></a:p></p:sp></p:sld>" },
        .{ "ppt/slides/_rels/slide2.xml.rels", "<Relationships><Relationship Id=\"x\" Type=\"t/notesSlide\" Target=\"../notesSlides/n.xml\"/></Relationships>" },
        .{ "ppt/notesSlides/n.xml", "<p:notes><p:sp><p:ph type=\"body\"/><a:p><a:t>say this</a:t></a:p></p:sp></p:notes>" },
    }));
    try testing.expectEqualStrings("Title\n\nbody\n\nsay this\n\n", d.text());
    try expectKinds(&d, &.{ .heading, .paragraph, .note });
    try testing.expectEqual(@as(usize, 2), d.pages().len);
    try testing.expectEqual(document.PageStatus.empty, d.pages()[1].status);
}

test "extract: Excel" {
    const d = try read("a.xlsx", try package(&.{
        .{ "xl/workbook.xml", "<workbook><sheets><sheet name=\"Q1 &amp; Q2\" sheetId=\"1\" r:id=\"r1\"/></sheets></workbook>" },
        .{ "xl/_rels/workbook.xml.rels", "<Relationships><Relationship Id=\"r1\" Target=\"worksheets/sheet1.xml\"/></Relationships>" },
        .{ "xl/styles.xml", "<styleSheet><numFmts><numFmt numFmtId=\"164\" formatCode=\"0&quot; days&quot;\"/></numFmts><cellXfs><xf numFmtId=\"0\"/><xf numFmtId=\"14\"/><xf numFmtId=\"164\"/></cellXfs></styleSheet>" },
        .{ "xl/sharedStrings.xml", "<sst><si><t>name</t></si><si><r><t>two </t></r><r><t>runs</t></r><rPh sb=\"0\"><t>no</t></rPh></si></sst>" },
        .{ "xl/worksheets/sheet1.xml", "<worksheet><sheetData><row r=\"1\"><c r=\"A1\" t=\"s\"><v>0</v></c><c r=\"C1\" t=\"s\"><v>1</v></c></row><row r=\"2\"><c r=\"A2\" s=\"1\"><v>45351</v></c><c r=\"B2\" s=\"2\"><f>1+1</f><v>2</v></c><c r=\"C2\" t=\"b\"><v>1</v></c><c r=\"D2\" t=\"inlineStr\"><is><t>in</t></is></c></row><row/></sheetData></worksheet>" },
    }));
    try testing.expectEqualStrings("Q1 & Q2\n\nname |  | two runs\n2024-02-29 | 2 | TRUE | in", d.text());
    try testing.expectEqual(document.Unit.sheet, d.unit);
}

test "extract: text files keep their positions" {
    const md = "---\na: 1\n---\n# One #\ntext\nmore\n\nTwo\n---\n- a\n- b\n\n```c\n# no heading\n\nx\n```\n| a | b |\n> q\n";
    var d = try read("a.md", md);
    try testing.expectEqualStrings(md, d.text());
    try expectKinds(&d, &.{ .heading, .paragraph, .heading, .list_item, .list_item, .code, .table_row, .quote });
    try testing.expectEqualStrings("One", d.text()[d.blocks()[0].start..d.blocks()[0].end]);
    try testing.expectEqualStrings("```c\n# no heading\n\nx\n```", d.text()[d.blocks()[5].start..d.blocks()[5].end]);
    d = try read("a.csv", "a;b\r\n\"x\n\"\"y\";2\r\n\r\n3;4");
    try expectKinds(&d, &.{ .table_row, .table_row, .table_row });
    try testing.expectEqualStrings("\"x\n\"\"y\";2", d.text()[d.blocks()[1].start..d.blocks()[1].end]);
    d = try read("a.json", "{\"a\": [1, 2], \"b\": \"x\"}");
    try testing.expectEqualStrings("\"b\": \"x\"", d.text()[d.blocks()[1].start..d.blocks()[1].end]);
    d = try read("a.jsonl", "{\"a\":1}\n{bad\n");
    try testing.expect(d.notes.invalid_parts);
    d = try read("a.py", "import x\n\ndef f():\n    a\n\n    b\n\nclass C:\n    pass\n");
    try testing.expectEqual(@as(usize, 3), d.blocks().len);
    // Hebrew in the old Windows set, named only by the page.
    d = try read("a.html", "<meta charset=windows-1255><p>\xF9\xEC\xE5\xED</p>");
    try testing.expectEqualStrings("\u{5e9}\u{5dc}\u{5d5}\u{5dd}", d.text());
}

test "extract: PDF pages, sections, scans" {
    const file =
        \\%PDF-1.4
        \\1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj
        \\2 0 obj<</Type/Pages/Kids[3 0 R 5 0 R]/Resources<</Font<</F 7 0 R>>/XObject<</I 8 0 R>>>>>>endobj
        \\3 0 obj<</Type/Page/Contents 4 0 R>>endobj
        \\4 0 obj<<>>stream
        \\BT /F 20 Tf 50 700 Td (Chapter) Tj /F 14 Tf 0 -40 Td (Part) Tj /F 10 Tf 0 -40 Td (Some text of the chapter) Tj 0 -12 Td (that goes on) Tj 0 -40 Td (and on) Tj ET
        \\endstream endobj
        \\5 0 obj<</Type/Page/Contents 6 0 R>>endobj
        \\6 0 obj<<>>stream
        \\/I Do
        \\endstream endobj
        \\7 0 obj<</Type/Font/Subtype/Type1/BaseFont/Helvetica>>endobj
        \\8 0 obj<</Subtype/Image>>stream
        \\x
        \\endstream endobj
        \\trailer<</Root 1 0 R/Info<</Title(My file)>>>>
    ;
    const d = try read("whatever.txt", file);
    try testing.expectEqualStrings("Chapter\n\nPart\n\nSome text of the chapter\nthat goes on\n\nand on\n\n", d.text());
    try expectKinds(&d, &.{ .heading, .heading, .paragraph, .paragraph });
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("Chapter > Part", d.path(d.blocks()[3].section, &buf));
    try testing.expectEqualStrings("My file", d.title());
    try testing.expect(d.notes.has_scans);
    try testing.expectEqual(document.PageStatus.scan, d.pages()[1].status);
}

fn expectRefused(want: extract.Error, name: []const u8, bytes: []const u8) !void {
    if (read(name, bytes)) |_| return error.WasRead else |err| try testing.expectEqual(want, err);
}

test "extract: refusals" {
    try expectRefused(error.SecretFile, "C:\\x\\.env", "A=1");
    try expectRefused(error.SecretFile, ".env.local", "A=1");
    try expectRefused(error.UnsupportedFormat, "a.rtf", "{\\rtf1");
    try expectRefused(error.UnsupportedFormat, "a.doc", "\xD0\xCF\x11\xE0\xA1\xB1\x1A\xE1 old");
    try expectRefused(error.Damaged, "a.docx", "not a zip");
    try expectRefused(error.NoText, "a.txt", " \n\n");
    try expectRefused(error.NotText, "a.txt", "\x00\x01\x02\x03\x04");
    // A sheet that claims to be larger than allowed.
    var d = document.Doc.init(out.memory());
    const file = try package(&.{.{ "word/document.xml", "<w:p><w:t>0123456789</w:t></w:p>" }});
    try testing.expectError(error.ZipTooLarge, extract.read("a.docx", file, .{ .unpack_limit = 20 }, work.work(), &d));
}

test "extract: random damage never hangs or breaks out" {
    var random = std.Random.DefaultPrng.init(11);
    const r = random.random();
    const seeds = [_]Part{
        .{ "a.html", "<h1>a</h1><table><tr><td>x<td>y</table><pre>q</pre><ul><li>&amp;<p>b</ul><title>t</title>" },
        .{ "a.md", "# a\n\n- b\n```\nx\n```\n> q\n| t |\nz\n===\n" },
        .{ "a.csv", "a,\"b\"\"\",c\r\n1,2,3\n\"x\ny\",2" },
        .{ "a.json", "[{\"a\":[1,2,{\"b\":\"\\u00e9\"}]},null,-1.5e3]" },
        .{ "word/document.xml", "<w:tbl><w:tr><w:tc><w:p><w:t>a</w:t></w:p></w:tc></w:tr></w:tbl><w:p><w:t>b</w:t></w:p>" },
    };
    for (0..15_000) |round| {
        const seed = seeds[round % seeds.len];
        var buf: [256]u8 = undefined;
        const b = buf[0..seed[1].len];
        @memcpy(b, seed[1]);
        for (0..1 + round % 6) |_| b[r.uintLessThan(usize, b.len)] = if (r.boolean()) r.int(u8) else "<>/\"'&;{}[],\n`#"[r.uintLessThan(usize, 15)];
        const name, const bytes = if (seed[0][0] == 'w') .{ "a.docx", try package(&.{.{ seed[0], b }}) } else .{ seed[0], @as([]const u8, b) };
        const d = read(name, bytes) catch continue;
        for (d.blocks()) |x| try testing.expect(x.start < x.end and x.end <= d.text().len);
    }
}
