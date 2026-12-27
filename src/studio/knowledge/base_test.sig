const std = @import("std");
const testing = std.testing;
const services = @import("studio_services");
const document = @import("doc.sig");
const extract = @import("extract.sig");
const chunking = @import("chunk.sig");
const search = @import("search.sig");
const base = @import("base.sig");
const folders = @import("folders.sig");
const sys = services.sys;
const Temp = @import("test_support.sig").Temp;

const Kb = base.Base(.{ .max_documents = 64, .max_passages = 1024, .terms = 8192, .term_bytes = 1 << 16, .postings = 1 << 16 });

const Mem = struct {
    var kb: Kb = undefined;
    var file: [1 << 18]u8 = undefined;
    var doc: document.Storage(1 << 18, 4096, 64) = undefined;
    var work: extract.Storage(1 << 19, 4096, 1 << 18) = undefined;
    var chunks: [1024]chunking.Chunk = undefined;
    var vectors: [1024 * 4]f32 = undefined;
    var present: [1024]bool = undefined;

    fn buffers() base.Buffers {
        return .{ .file = &file, .doc = doc.memory(), .work = work.work(), .chunks = &chunks };
    }
};

fn expectFound(kb: *Kb, question: []const u8, name: []const u8) !base.Result {
    var out: [5]base.Result = undefined;
    const r = try kb.search(question, .{}, &.{}, &out);
    try testing.expect(r.items.len > 0);
    var buf: [8192]u8 = undefined;
    const p = try kb.passage(r.items[0].citation, &buf);
    try testing.expectEqualStrings(name, p.name);
    return r.items[0];
}

fn expectNothing(kb: *Kb, question: []const u8) !void {
    var out: [5]base.Result = undefined;
    try testing.expectEqual(@as(usize, 0), (try kb.search(question, .{}, &.{}, &out)).items.len);
}

const pdf =
    \\%PDF-1.4
    \\1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj
    \\2 0 obj<</Type/Pages/Kids[3 0 R 5 0 R]/Resources<</Font<</F 7 0 R>>>>>>endobj
    \\3 0 obj<</Type/Page/Contents 4 0 R>>endobj
    \\4 0 obj<<>>stream
    \\BT /F 10 Tf 50 700 Td (The first page is about apples) Tj ET
    \\endstream endobj
    \\5 0 obj<</Type/Page/Contents 6 0 R>>endobj
    \\6 0 obj<<>>stream
    \\BT /F 20 Tf 50 700 Td (Oranges) Tj /F 10 Tf 0 -40 Td (Here the tangerines are discussed) Tj ET
    \\endstream endobj
    \\7 0 obj<</Type/Font/Subtype/Type1/BaseFont/Helvetica>>endobj
    \\trailer<</Root 1 0 R>>
;

test "base: add, cite, update, remove, reopen" {
    var temp: Temp = .{};
    try temp.init();
    defer temp.deinit();
    var pb: [sys.path_max]u8 = undefined;
    const path = temp.sub(&pb, "a.kb");
    const b = Mem.buffers();
    const kb = &Mem.kb;
    try kb.open(path, b);
    try kb.setInfo("Fruit", "All \"about\" fruit");
    var seen: struct {
        stages: std.EnumSet(base.Stage) = .empty,
        fn call(ctx: *anyopaque, e: base.Event) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.stages.insert(e.stage);
            return true;
        }
    } = .{};
    const small: chunking.Options = .{ .max = 100, .min = 10, .overlap = 0 };
    const added = try kb.addBytes("fruit.pdf", pdf, .{ .chunk = small, .events = .{ .ctx = &seen, .call = @TypeOf(seen).call } }, b);
    try testing.expect(added.kind == .added and added.passages == 2);
    try testing.expect(seen.stages.contains(.extracting) and seen.stages.contains(.indexing) and seen.stages.contains(.done));
    try testing.expectEqual(.duplicate, (try kb.addBytes("same.pdf", pdf, .{}, b)).kind);

    const hit = try expectFound(kb, "tangerine", "fruit.pdf");
    try testing.expectEqual(@as(?u32, 2), hit.citation.page);
    try testing.expectEqual(document.Unit.page, hit.citation.unit);
    var tb: [4096]u8 = undefined;
    const p = try kb.passage(hit.citation, &tb);
    try testing.expectEqualStrings("Oranges\n\nHere the tangerines are discussed", p.text);
    try testing.expectEqualStrings("Oranges", p.section);
    try testing.expectEqual(@as(u32, 0), hit.citation.page_start);
    try testing.expectEqual(@as(u32, @intCast(p.text.len)), hit.citation.page_end);
    try testing.expectError(error.NoEmbeddingEngine, kb.search("x", .{ .mode = .semantic }, &.{}, &.{}));
    try testing.expect(!kb.status().semantic);

    const table = try kb.addBytes("t.csv", "city,people\nRome,2873000\nOslo,709000\nQuebec,549000", .{ .chunk = .{ .max = 64, .min = 1, .overlap = 0 } }, b);
    const row = try expectFound(kb, "quebec", "t.csv");
    const cells = try kb.passage(row.citation, &tb);
    try testing.expect(std.mem.eql(u8, cells.columns, "city,people") or std.mem.startsWith(u8, cells.text, "city,people"));
    try kb.remove(table.id);

    // A file that changes keeps its id.
    try temp.write("notes.md", "# Zoo\n\nThe zebra sleeps.");
    var fb: [sys.path_max]u8 = undefined;
    const file = temp.sub(&fb, "notes.md");
    const one = try kb.addFile(file, .{}, b);
    try testing.expectEqual(.added, one.kind);
    try testing.expectEqual(.unchanged, (try kb.addFile(file, .{}, b)).kind);
    _ = try expectFound(kb, "zebras", "notes.md");
    try temp.write("notes.md", "# Zoo\n\nThe elephant bathes in the lake.");
    const two = try kb.addFile(file, .{}, b);
    try testing.expect(two.kind == .updated and two.id == one.id);
    try expectNothing(kb, "zebra");
    // Heading words count as well.
    _ = try expectFound(kb, "zoo elephant", "notes.md");
    try testing.expectError(error.NoSuchFile, kb.addFile("C:\\no\\such.txt", .{}, b));

    // All of it is there again after closing.
    kb.close();
    try kb.open(path, b);
    try testing.expectEqualStrings("All \"about\" fruit", (try kb.info(&tb)).description);
    try testing.expectEqual(@as(u32, 2), kb.status().documents);
    _ = try expectFound(kb, "elephant", "notes.md");
    try testing.expectEqual(.unchanged, (try kb.addFile(file, .{}, b)).kind);
    try testing.expectEqualStrings("# Zoo\n\nThe elephant bathes in the lake.", try kb.readText(two.id, &tb));
    try kb.remove(two.id);
    try expectNothing(kb, "elephant");
    try testing.expectError(error.NoSuchDocument, kb.remove(two.id));
    try testing.expectError(error.NoSuchDocument, kb.document_(two.id, &tb));
    kb.close();
    try kb.open(path, b);
    try testing.expectEqual(@as(u32, 1), kb.status().documents);
    try expectNothing(kb, "elephant");
    kb.close();
}

test "base: full, many replacements, stopped work" {
    var temp: Temp = .{};
    try temp.init();
    defer temp.deinit();
    var pb: [sys.path_max]u8 = undefined;
    const b = Mem.buffers();
    const kb = &Mem.kb;
    try kb.open(temp.sub(&pb, "a.kb"), b);
    defer kb.close();
    const S = struct {
        var text: [120_000]u8 = undefined;
        fn stop(_: *anyopaque, e: base.Event) bool {
            return e.stage != .indexing;
        }
    };
    var random = std.Random.DefaultPrng.init(1);
    const small: chunking.Options = .{ .max = 300, .min = 100, .overlap = 0 };
    var id: ?u64 = null;
    // Far more passages in all than there is room for at once.
    for (0..40) |round| {
        for (&S.text, 0..) |*c, i| c.* = if (i % 6 == 5) ' ' else 'a' + random.random().uintLessThan(u8, 3);
        const mark = try std.fmt.bufPrint(&S.text, "marker{d} ", .{round});
        const r = try kb.addBytes("t.txt", S.text[0..30_000], .{ .chunk = small, .replace = id }, b);
        id = r.id;
        const hit = try expectFound(kb, mark, "t.txt");
        try testing.expectEqual(@as(u32, 0), hit.citation.start);
    }
    try testing.expectEqual(@as(u32, 1), kb.status().documents);
    // Too much at once: refused, and what was there still is.
    try testing.expectError(error.TooManyChunks, kb.addBytes("big.txt", &S.text, .{ .chunk = .{ .max = 64, .min = 10, .overlap = 0 } }, b));
    var byte: u8 = 0;
    try testing.expectError(error.Cancelled, kb.addBytes("x.txt", "other words", .{ .events = .{ .ctx = &byte, .call = S.stop } }, b));
    try expectNothing(kb, "other");
    var n: usize = 0;
    while (true) : (n += 1) {
        for (S.text[0..60_000], 0..) |*c, i| c.* = if (i % 9 == 8) ' ' else 'a' + random.random().uintLessThan(u8, 26);
        _ = kb.addBytes("more.txt", S.text[0..60_000], .{ .chunk = small }, b) catch |err| {
            try testing.expectEqual(error.BaseFull, err);
            break;
        };
        try testing.expect(n < 64);
    }
    try testing.expectEqual(@as(u32, @intCast(n + 1)), kb.status().documents);
    _ = try expectFound(kb, "marker39", "t.txt");
}

fn letters(_: *anyopaque, _: search.Embedder.Purpose, text: []const u8, v: []f32) error{EmbeddingFailed}!void {
    for (v, "aeio") |*x, c| x.* = @floatFromInt(1 + std.mem.countScalar(u8, text, c));
}

test "base: vectors of an engine are kept, those of another are not used" {
    var temp: Temp = .{};
    try temp.init();
    defer temp.deinit();
    var pb: [sys.path_max]u8 = undefined;
    const path = temp.sub(&pb, "a.kb");
    const b = Mem.buffers();
    const kb = &Mem.kb;
    try kb.open(path, b);
    _ = try kb.addBytes("a.txt", "aaaa bbbb", .{}, b);
    _ = try kb.addBytes("o.txt", "oooo oooo", .{}, b);
    try testing.expectError(error.NoEmbeddingEngine, kb.embedMissing(null, b));
    var ctx: u8 = 0;
    var e: search.Embedder = .{ .ctx = &ctx, .name = "one", .dimension = 4, .embed = letters };
    try kb.setEmbedder(e, &Mem.vectors, &Mem.present, b);
    try testing.expect(!kb.status().semantic);
    try kb.embedMissing(null, b);
    try testing.expectEqual(@as(u32, 2), kb.status().embedded);
    kb.close();
    try kb.open(path, b);
    try kb.setEmbedder(e, &Mem.vectors, &Mem.present, b);
    try testing.expect(kb.status().semantic);
    var v: [4]f32 = undefined;
    var out: [5]base.Result = undefined;
    // No word in common, only the letters.
    const r = try kb.search("ooo", .{}, &v, &out);
    try testing.expectEqual(search.Mode.hybrid, r.used);
    var tb: [256]u8 = undefined;
    try testing.expectEqualStrings("o.txt", (try kb.passage(r.items[0].citation, &tb)).name);
    e.name = "two";
    try kb.setEmbedder(e, &Mem.vectors, &Mem.present, b);
    try testing.expectEqual(@as(u32, 2), kb.status().stale_vectors);
    try testing.expectEqual(search.Mode.keywords, (try kb.search("oooo", .{}, &v, &out)).used);
    try kb.embedMissing(null, b);
    try testing.expectEqual(@as(u32, 0), kb.status().stale_vectors);
    kb.close();
}

test "base: linked folder" {
    var temp: Temp = .{};
    try temp.init();
    defer temp.deinit();
    var pb: [sys.path_max]u8 = undefined;
    const b = Mem.buffers();
    const kb = &Mem.kb;
    try kb.open(temp.sub(&pb, "a.kb"), b);
    defer kb.close();
    for ([_][2][]const u8{
        .{ "d\\one.txt", "first pineapple" },      .{ "d\\.gitignore", "*.log\nout/\n/top.txt\n" },
        .{ "d\\x.log", "noise" },                  .{ "d\\out\\a.txt", "made" },
        .{ "d\\top.txt", "ignored" },              .{ "d\\sub\\top.txt", "second mango" },
        .{ "d\\sub\\.gitignore", "!x.log\nz*\n" }, .{ "d\\sub\\x.log", "kept papaya" },
        .{ "d\\sub\\zed.txt", "gone" },            .{ "d\\.env", "KEY=1" },
        .{ "d\\node_modules\\m.js", "code" },      .{ "d\\pic.png", "x" },
        .{ "d\\copy.txt", "first pineapple" },     .{ "d\\zed.md", "third cherry" },
    }) |f| try temp.write(f[0], f[1]);
    var fb: [sys.path_max]u8 = undefined;
    var cb: [sys.path_max]u8 = undefined;
    const id = try kb.addFolder(try folders.check(temp.sub(&fb, "d"), &cb));
    var list: [16]folders.Skip = undefined;
    var names: [8192]u8 = undefined;
    var r: folders.Report = .{ .list = &list, .names = &names };
    try folders.sync(kb, id, .{}, b, &r);
    try testing.expectEqual(@as(u32, 4), r.added);
    try testing.expectEqual(@as(u32, 1), r.skipped[@backingInt(folders.Reason.secret)]);
    try testing.expectEqual(@as(u32, 1), r.skipped[@backingInt(folders.Reason.unsupported)]);
    try testing.expectEqual(@as(u32, 1), r.skipped[@backingInt(folders.Reason.duplicate)]);
    try testing.expectEqual(@as(u32, 5), r.skipped[@backingInt(folders.Reason.ignored)]);
    _ = try expectFound(kb, "papaya", "x.log");
    try expectNothing(kb, "gone noise made");

    try temp.write("d\\sub\\top.txt", "changed to lychee fruit");
    try sys.removeFile(temp.sub(&fb, "d\\zed.md"));
    r = .{};
    try folders.sync(kb, id, .{}, b, &r);
    try testing.expectEqual(@as(u32, 1), r.updated);
    try testing.expectEqual(@as(u32, 1), r.removed);
    try testing.expectEqual(@as(u32, 2), r.unchanged);
    _ = try expectFound(kb, "lychee", "top.txt");
    try expectNothing(kb, "cherry");
    var ids: [4]u64 = undefined;
    try testing.expectEqual(@as(usize, 1), (try kb.folders(&ids)).len);
    try kb.unlinkFolder(id);
    try testing.expectEqual(@as(u32, 0), kb.status().documents);
    try testing.expect(sys.exists(temp.sub(&fb, "d\\one.txt")));
}

test "base: a known document cut again in another way" {
    var temp: Temp = .{};
    try temp.init();
    defer temp.deinit();
    const b = Mem.buffers();
    const kb = &Mem.kb;
    var pb: [sys.path_max]u8 = undefined;
    try kb.open(temp.sub(&pb, "a.kb"), b);
    defer kb.close();
    try temp.write("long.txt", "The river is wide. It runs to the sea.\n\n" ** 40);
    var fb: [sys.path_max]u8 = undefined;
    const file = temp.sub(&fb, "long.txt");
    const one = try kb.addFile(file, .{ .chunk = .{ .max = 1500 } }, b);
    const two = try kb.addFile(file, .{ .chunk = .{ .max = 200, .min = 50, .overlap = 0 }, .force = true }, b);
    try testing.expect(two.kind == .updated and two.id == one.id and two.passages > one.passages * 3);
    try testing.expectEqual(@as(u32, 1), kb.status().documents);
    try testing.expectEqual(two.passages, kb.status().passages);
    _ = try expectFound(kb, "river", "long.txt");
}
