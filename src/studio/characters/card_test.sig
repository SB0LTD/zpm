const std = @import("std");
const testing = std.testing;
const know = @import("studio_knowledge");
const card = @import("card.sig");
const Card = card.Card;

const S = struct {
    var mem: [256 * 1024]u8 = undefined;
    var mem2: [256 * 1024]u8 = undefined;
    var scratch: [64 * 1024]u8 = undefined;
    var out: [128 * 1024]u8 = undefined;
    var c: Card = .{};
    var c2: Card = .{};
};

/// One red dot.
pub const dot = blk: {
    @setEvalBranchQuota(20_000);
    break :blk "\x89PNG\r\n\x1a\n" ++ chunk("IHDR", "\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00") ++ chunk("tEXt", "parameters\x00secret prompt") ++ chunk("IDAT", "\x78\x01\x01\x04\x00\xfb\xff\x00\xff\x00\x00\x03\x01\x01\x00") ++ chunk("IEND", "");
};

fn chunk(comptime kind: []const u8, comptime data: []const u8) []const u8 {
    comptime {
        var len: [4]u8 = undefined;
        std.mem.writeInt(u32, &len, data.len, .big);
        var crc: [4]u8 = undefined;
        std.mem.writeInt(u32, &crc, std.hash.Crc32.hash(kind ++ data), .big);
        const l = len;
        const x = crc;
        return &l ++ kind ++ data ++ &x;
    }
}

const v2 =
    \\{"spec":"chara_card_v2","spec_version":"2.0","odd_top":[1,{"x":null}],"data":{"name":"\u05e0\u05d5\u05e2\u05d4","description":"{{char}} \"d\"","personality":"p","scenario":"s","first_mes":"Hi","mes_example":"<START>","creator_notes":"n","system_prompt":"{{original}} more","post_history_instructions":"","alternate_greetings":["a","b"],"tags":["t1"],"creator":"me","character_version":"1.0","odd":{"deep":[1.50,"\u00e9"]},
    \\"extensions":{"talkativeness":"0.8","depth_prompt":{"prompt":"note","depth":2,"role":"user"},"other/app":{"k":1}},"character_book":{"entries":[],"odd_book":7}}}
;

fn expectSame(a: *const Card, b: *const Card) !void {
    inline for (@typeInfo(card.Field).@"enum".field_names) |f| try testing.expectEqualStrings(a.get(@field(card.Field, f)), b.get(@field(card.Field, f)));
    inline for (@typeInfo(card.List).@"enum".field_names) |f| {
        const l = @field(card.List, f);
        try testing.expectEqual(a.list(l).len, b.list(l).len);
        for (a.list(l), b.list(l)) |x, y| try testing.expectEqualStrings(x, y);
    }
    try testing.expectEqual(a.talkativeness, b.talkativeness);
    try testing.expectEqualStrings(a.note.text, b.note.text);
    try testing.expectEqualStrings(a.book, b.book);
}

test "card: read, write and read, unknown parts stay" {
    const r = try card.read(v2, &S.mem, &S.c);
    try testing.expectEqual(card.Container.json, r.container);
    const c = &S.c;
    try testing.expectEqualStrings("\u{5e0}\u{5d5}\u{5e2}\u{5d4}", c.get(.name));
    try testing.expectEqual(@as(f32, 0.8), c.talkativeness);
    try testing.expect(c.note.depth == 2 and c.note.role == .user);
    try testing.expectEqual(@as(usize, 2), c.list(.alternate_greetings).len);
    for ([_]card.Version{ .v2, .v3 }) |v| {
        var w: std.Io.Writer = .fixed(&S.out);
        try card.writeJson(c, v, &w);
        const text = w.buffered();
        try testing.expect(know.json_value.valid(text));
        for ([_][]const u8{ "\"odd_top\":[1,{\"x\":null}]", "\"odd\":{\"deep\":[1.50,\"\\u00e9\"]}", "\"other/app\":{\"k\":1}", "\"odd_book\":7" }) |s| try testing.expect(std.mem.find(u8, text, s) != null);
        _ = try card.read(text, &S.mem2, &S.c2);
        try testing.expectEqual(v, S.c2.version);
        try expectSame(c, &S.c2);
    }
    // Edits replace only what was edited.
    try c.set(.description, "new \n");
    try c.setList(.tags, &.{ "x", "y" });
    c.setExtras(0.25, .{ .text = "other" });
    var w: std.Io.Writer = .fixed(&S.out);
    try card.writeJson(c, .v3, &w);
    _ = try card.read(w.buffered(), &S.mem2, &S.c2);
    try testing.expectEqualStrings("new \n", S.c2.get(.description));
    try testing.expectEqualStrings("y", S.c2.list(.tags)[1]);
    try testing.expectEqual(@as(f32, 0.25), S.c2.talkativeness);
    try testing.expect(std.mem.find(u8, w.buffered(), "\"other/app\":{\"k\":1}") != null);
}

test "card: version 1 and its older names" {
    _ = try card.read("{\"name\":\"A\",\"description\":\"d\",\"first_mes\":\"f\",\"chat\":\"file\",\"talkativeness\":1}", &S.mem, &S.c);
    try testing.expect(S.c.version == .v1 and S.c.talkativeness == 1);
    var w: std.Io.Writer = .fixed(&S.out);
    try card.writeJson(&S.c, .v3, &w);
    try testing.expect(std.mem.find(u8, w.buffered(), "\"chat\":\"file\"") != null);
    _ = try card.read(w.buffered(), &S.mem2, &S.c2);
    try expectSame(&S.c, &S.c2);
    _ = try card.read("{\"char_name\":\"B\",\"char_persona\":\"p\"}", &S.mem, &S.c);
    try testing.expectEqualStrings("p", S.c.get(.description));
}

test "card: PNG with both versions, other texts gone" {
    _ = try card.read(v2, &S.mem, &S.c);
    const file = try card.writePng(&S.c, dot, &S.scratch, &S.out);
    try testing.expect(std.mem.find(u8, file, "chara\x00") != null and std.mem.find(u8, file, "ccv3\x00") != null);
    try testing.expect(std.mem.find(u8, file, "secret prompt") == null);
    const r = try card.read(file, &S.mem2, &S.c2);
    try testing.expect(r.container == .png and S.c2.version == .v3);
    try expectSame(&S.c, &S.c2);
    // Written over a card: only the new one is in it.
    var again: [64 * 1024]u8 = undefined;
    try S.c.set(.name, "Other");
    const second = try card.writePng(&S.c, file, &S.scratch, &again);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, second, "chara\x00"));
    _ = try card.read(second, &S.mem2, &S.c2);
    try testing.expectEqualStrings("Other", S.c2.get(.name));
}

fn picture(comptime text: []const u8) []const u8 {
    return comptime "\x89PNG\r\n\x1a\n" ++ chunk("IHDR", "\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00") ++ text ++ chunk("IEND", "");
}

test "card: other text chunks, damage and claims" {
    @setEvalBranchQuota(200_000);
    // {"name":"Z"} coded, in a stored zlib stream.
    const coded = "eyJuYW1lIjoiWiJ9";
    const z = "\x78\x01\x01\x10\x00\xef\xff" ++ coded ++ "\x00\x00\x00\x00";
    for ([_][]const u8{
        comptime picture(chunk("tEXt", "Chara\x00" ++ coded)),
        comptime picture(chunk("zTXt", "chara\x00\x00" ++ z)),
        comptime picture(chunk("iTXt", "ccv3\x00\x01\x00en\x00\x00" ++ z)),
        comptime picture(chunk("iTXt", "ccv3\x00\x00\x00\x00\x00" ++ "{\"name\":\"Z\"}")),
        comptime picture(chunk("tEXt", "ccv3\x00!!!") ++ chunk("tEXt", "chara\x00" ++ coded)),
    }, 0..) |file, i| {
        _ = try card.read(file, &S.mem, &S.c);
        try testing.expectEqualStrings("Z", S.c.get(.name));
        try testing.expectEqual(i == 4, S.c.notes.older_data);
    }
    try testing.expectError(error.PlainPicture, card.read(dot, &S.mem, &S.c));
    try testing.expectError(error.DamagedCard, card.read(comptime picture(chunk("tEXt", "ccv3\x00!!!")), &S.mem, &S.c));
    try testing.expectError(error.PictureTooLarge, card.read(comptime "\x89PNG\r\n\x1a\n" ++ chunk("IHDR", "\x00\x01\x00\x00\x00\x01\x00\x00\x08\x02\x00\x00\x00") ++ chunk("IEND", ""), &S.mem, &S.c));
    try testing.expectError(error.DamagedPicture, card.read(dot[0 .. dot.len - 3], &S.mem, &S.c));
    try testing.expectError(error.LorebookOnly, card.read("{\"entries\":{\"0\":{\"key\":[\"a\"]}}}", &S.mem, &S.c));
    try testing.expectError(error.LorebookOnly, card.read("{\"spec\":\"lorebook_v3\",\"data\":{\"entries\":[]}}", &S.mem, &S.c));
    try testing.expectError(error.NoName, card.read("{\"spec\":\"chara_card_v2\",\"data\":{\"name\":\" \"}}", &S.mem, &S.c));
    try testing.expectError(error.NotACard, card.read("{\"a\":1}", &S.mem, &S.c));
    try testing.expectError(error.NotACard, card.read("hello", &S.mem, &S.c));
    try testing.expectError(error.DamagedCard, card.read("{\"name\":\"a\"", &S.mem, &S.c));
    // Long names are cut, and said to be.
    _ = try card.read("{\"name\":\"" ++ "\u{5d0}" ** 300 ++ "\"}", &S.mem, &S.c);
    try testing.expectEqual(@as(usize, 400), S.c.get(.name).len);
    try testing.expect(S.c.notes.shortened.contains(.name));
}

test "card: CHARX, also behind a picture" {
    const json = "{\"spec\":\"chara_card_v3\",\"spec_version\":\"3.0\",\"data\":{\"name\":\"X\",\"assets\":[{\"type\":\"icon\",\"name\":\"happy\",\"uri\":\"embeded://h.png\",\"ext\":\"png\"},{\"type\":\"icon\",\"name\":\"main\",\"uri\":\"embeded://assets/m.png\",\"ext\":\"png\"}]}}";
    const front = "\xFF\xD8\xFF\xE0 jpeg";
    @memcpy(S.out[0..front.len], front);
    var w: know.zip.Writer = .{ .buf = S.out[front.len..] };
    try w.add("card.json", json);
    try w.add("assets/m.png", dot);
    try w.add("h.png", "x");
    try w.add("../odd", "kept");
    const zipped = try w.finish();
    for ([_][]const u8{ zipped, S.out[0 .. front.len + zipped.len] }) |file| {
        const r = try card.read(file, &S.mem, &S.c);
        try testing.expect(r.container == .charx);
        try testing.expectEqualStrings(dot, r.picture);
        try S.c.set(.name, "Y");
        var again: [64 * 1024]u8 = undefined;
        const out = try card.writeCharx(&S.c, file, "", &S.scratch, &again);
        const r2 = try card.read(out, &S.mem2, &S.c2);
        try testing.expectEqualStrings("Y", S.c2.get(.name));
        try testing.expectEqualStrings(dot, r2.picture);
        const a = try know.zip.Archive.open(out, 0);
        try testing.expect(a.find("../odd") != null);
    }
    _ = try card.read(v2, &S.mem, &S.c);
    const fresh = try card.writeCharx(&S.c, null, dot, &S.scratch, &S.out);
    const r = try card.read(fresh, &S.mem2, &S.c2);
    try testing.expectEqualStrings(dot, r.picture);
    try expectSame(&S.c, &S.c2);
    try testing.expectError(error.PlainPicture, card.read("\xFF\xD8\xFF" ++ "0" ** 40, &S.mem, &S.c));
}

test "card: random damage" {
    _ = try card.read(v2, &S.mem, &S.c);
    const png = try card.writePng(&S.c, dot, &S.scratch, &S.out);
    var random = std.Random.DefaultPrng.init(4);
    const r = random.random();
    var b: [16 * 1024]u8 = undefined;
    for (0..20_000) |round| {
        const seed: []const u8 = if (round % 2 == 0) v2 else png;
        @memcpy(b[0..seed.len], seed);
        for (0..1 + round % 5) |_| b[r.uintLessThan(usize, seed.len)] = if (r.boolean()) r.int(u8) else "\"{}[],:0"[r.uintLessThan(usize, 8)];
        // Checksums right again, so that what is behind them is reached.
        if (round % 4 == 1) {
            var i: usize = 8;
            while (i + 12 <= seed.len) {
                const len = std.mem.readInt(u32, b[i..][0..4], .big);
                if (len > seed.len - i - 12) break;
                std.mem.writeInt(u32, b[i + 8 + len ..][0..4], std.hash.Crc32.hash(b[i + 4 ..][0 .. len + 4]), .big);
                i += len + 12;
            }
        }
        _ = card.read(b[0..seed.len], &S.mem2, &S.c2) catch continue;
        var w: std.Io.Writer = .fixed(&S.scratch);
        try card.writeJson(&S.c2, .v3, &w);
        try testing.expect(know.json_value.valid(w.buffered()));
    }
}
