const std = @import("std");
const testing = std.testing;
const record_log = @import("record_log.sig");
const store = @import("store.sig");
const sys = @import("sys.sig");
const text = @import("text.sig");
const support = @import("test_support.sig");

const Small = record_log.Log(16);
var log: Small = .{};
var image: [4096]u8 = undefined;
var work: [4096]u8 = undefined;
var big: [300_000]u8 = undefined;
var big2: [300_002]u8 = undefined;

const names = [_][]const u8{ "alpha", "beta", "gamma", "delta" };
const values = [_][]const u8{ "one", "", "three three three", "4" };

fn prepare(path: []const u8) ![]u8 {
    sys.removeFile(path) catch {};
    try log.open(path);
    for (names, values) |k, v| try log.append(.{ .kind = 1, .key = k, .parts = &.{v} });
    log.close();
    return sys.readFile(path, &image);
}

/// Which of the four records are readable and right.
fn intact() !u4 {
    var mask: u4 = 0;
    for (names, values, 0..) |k, v, i| {
        const e = log.find(1, k) orelse continue;
        var out: [64]u8 = undefined;
        try testing.expectEqualStrings(v, try log.read(e, &out));
        mask |= @as(u4, 1) << @intCast(i);
    }
    return mask;
}

test "record_log: cut at every byte keeps every whole record" {
    var temp: support.Temp = .{};
    try temp.init();
    defer temp.deinit();
    var pb: [sys.path_max]u8 = undefined;
    const path = temp.sub(&pb, "a.log");
    const whole = try prepare(path);
    var ends: [5]usize = .{ 0, 0, 0, 0, 0 };
    for (names, values, 1..) |k, v, i| ends[i] = ends[i - 1] + record_log.header_len + k.len + v.len;
    try testing.expectEqual(ends[4], whole.len);
    for (0..whole.len) |cut| {
        try support.overwrite(path, whole[0..cut]);
        try log.open(path);
        var want: u4 = 0;
        for (1..5) |i| if (ends[i] <= cut) {
            want |= @as(u4, 1) << @intCast(i - 1);
        };
        try testing.expectEqual(want, try intact());
        try testing.expectEqual(@as(u32, 0), log.report.damaged);
        const boundary = for (ends) |e| {
            if (e == cut) break true;
        } else false;
        try testing.expectEqual(!boundary, log.report.torn_tail);
        // Writing goes on after the cut, and survives another opening.
        try log.append(.{ .kind = 1, .key = "new", .parts = &.{"x"} });
        try log.open(path);
        try testing.expect(log.find(1, "new") != null and log.report.damaged == 0 and !log.report.torn_tail);
        log.close();
    }
}

test "record_log: any damaged byte costs one record and is reported" {
    var temp: support.Temp = .{};
    try temp.init();
    defer temp.deinit();
    var pb: [sys.path_max]u8 = undefined;
    const path = temp.sub(&pb, "a.log");
    const whole = try prepare(path);
    for (0..whole.len) |at| {
        for ([_]u8{ 0xff, 0x01 }) |flip| {
            @memcpy(work[0..whole.len], whole);
            work[at] ^= flip;
            try support.overwrite(path, work[0..whole.len]);
            try log.open(path);
            const mask = try intact();
            try testing.expectEqual(@as(u32, 3), @popCount(mask));
            try testing.expectEqual(@as(u32, 1), log.report.damaged);
            try testing.expect(log.report.first_damage.? <= at);
            try log.append(.{ .kind = 1, .key = "new", .parts = &.{"x"} });
            try log.open(path);
            try testing.expect(log.find(1, "new") != null);
            log.close();
        }
    }
    // A stretch of zeros or a missing piece in the middle.
    for ([_]usize{ 10, 60, 100 }) |at| {
        @memcpy(work[0..whole.len], whole);
        @memset(work[at..][0..30], 0);
        try support.overwrite(path, work[0..whole.len]);
        try log.open(path);
        try testing.expect(@popCount(try intact()) >= 2 and log.report.damaged >= 1);
        log.close();
        std.mem.copyForwards(u8, work[at .. whole.len - 30], whole[at + 30 ..]);
        try support.overwrite(path, work[0 .. whole.len - 30]);
        try log.open(path);
        try testing.expect(@popCount(try intact()) >= 2 and log.report.damaged >= 1);
        log.close();
    }
    // Zeros after the end (a crash after the file grew) are a torn tail.
    @memcpy(work[0..whole.len], whole);
    @memset(work[whole.len..][0..500], 0);
    try support.overwrite(path, work[0 .. whole.len + 500]);
    try log.open(path);
    try testing.expectEqual(@as(u4, 15), try intact());
    try testing.expect(log.report.torn_tail and log.report.damaged == 0);
    log.close();
}

test "record_log: replace, delete, capacity, compaction, pasted records" {
    var temp: support.Temp = .{};
    try temp.init();
    defer temp.deinit();
    var pb: [sys.path_max]u8 = undefined;
    const path = temp.sub(&pb, "a.log");
    try log.open(path);
    support.fill(&big, 3);
    var key: [8]u8 = undefined;
    for (0..16) |i| try log.append(.{ .kind = 2, .key = try std.fmt.bufPrint(&key, "k{d}", .{i}), .parts = &.{ "v", "w" } });
    try testing.expectError(error.Full, log.append(.{ .kind = 2, .key = "more", .parts = &.{} }));
    try log.append(.{ .kind = 2, .key = "k3", .delete = true });
    try log.append(.{ .kind = 2, .key = "more", .parts = &.{ "a", &big, "b" } });
    try log.append(.{ .kind = 2, .key = "k4", .parts = &.{"new"} });
    // Same key, other kind; and another program has no access meanwhile.
    try testing.expect(log.find(1, "k4") == null);
    var second: record_log.Log(16) = .{};
    try testing.expectError(error.Busy, second.open(path));
    for (0..2) |round| {
        var out: [16]u8 = undefined;
        try testing.expect(log.find(2, "k3") == null);
        try testing.expectEqualStrings("new", try log.read(log.find(2, "k4").?, &out));
        try testing.expectEqualStrings("vw", try log.read(log.find(2, "k5").?, &out));
        const got = try log.read(log.find(2, "more").?, &big2);
        try testing.expectEqual(big.len + 2, got.len);
        try testing.expectEqualSlices(u8, &big, got[1 .. got.len - 1]);
        if (round == 0) try log.compact();
    }
    try testing.expectEqual(@as(u64, 0), log.garbage());
    // The file's own bytes stored as a value never count as records, even
    // when the record around them is damaged.
    log.close();
    const whole = try prepare(path);
    @memcpy(work[0..whole.len], whole);
    var other_path: [sys.path_max]u8 = undefined;
    const p2 = temp.sub(&other_path, "b.log");
    try log.open(p2);
    try log.append(.{ .kind = 1, .key = "first", .parts = &.{"1"} });
    try log.append(.{ .kind = 1, .key = "paste", .parts = &.{work[0..whole.len]} });
    try log.append(.{ .kind = 1, .key = "last", .parts = &.{"2"} });
    log.close();
    const b = try sys.readFile(p2, &image);
    b[54 + 20] ^= 1;
    try support.overwrite(p2, b);
    try log.open(p2);
    try testing.expectEqual(@as(usize, 2), log.live);
    try testing.expect(log.find(1, "alpha") == null and log.find(1, "last") != null);
    // Compacting a damaged file keeps the original.
    try log.compact();
    try testing.expectEqual(@as(u32, 0), log.report.damaged);
    log.close();
    var dir: sys.Dir = .{};
    try dir.open(temp.path());
    defer dir.close();
    var kept = false;
    while (try dir.next()) |e| kept = kept or std.mem.startsWith(u8, e.name, "b.log.damaged-");
    try testing.expect(kept);
}

test "record_log: interrupted compaction and newer files" {
    var temp: support.Temp = .{};
    try temp.init();
    defer temp.deinit();
    var pb: [sys.path_max]u8 = undefined;
    const path = temp.sub(&pb, "a.log");
    const whole = try prepare(path);
    // Crash while the new file was being written: the old one counts.
    try temp.write("a.log.compact", whole[0..70]);
    try log.open(path);
    try testing.expectEqual(@as(u4, 15), try intact());
    log.close();
    // Crash after the old one was put aside: the new one counts.
    try sys.removeFile(path);
    try temp.write("a.log.compact", whole);
    try log.open(path);
    try testing.expectEqual(@as(u4, 15), try intact());
    log.close();
    @memcpy(work[0..whole.len], whole);
    work[44] = 2;
    std.mem.writeInt(u32, work[4..8], std.hash.Crc32.hash(work[8..48]), .little);
    try support.overwrite(path, work[0..whole.len]);
    try testing.expectError(error.NewerFormat, log.open(path));
    try testing.expectEqualSlices(u8, work[0..whole.len], try sys.readFile(path, &image));
}

const S = store.Store(.{ .entries = 64, .messages = 64 });
var db: S = .{};
var arena_buf: [64 * 1024]u8 = undefined;

test "store: settings, chats, messages, restart" {
    var temp: support.Temp = .{};
    try temp.init();
    defer temp.deinit();
    var arena: text.Arena = .{ .buf = &arena_buf };
    _ = try db.open(temp.path());
    defer db.close();
    try db.put(.setting, "theme", "dark");
    try db.put(.setting, "theme", "light");
    try db.put(.model_settings, "o/r:Q4", "{\"context\":8192}");
    const a = try db.createChat(.{ .id = 0, .title = "First \"chat\"\n\xD7\xA9", .model = "m1", .extra = "{\"x\":1}" });
    const b = try db.createChat(.{ .id = 0, .title = "Second", .project = "p" });
    const m1 = try db.addMessage(a, .{ .role = .user, .content = "Hello World" });
    const m2 = try db.addMessage(a, .{ .role = .assistant, .parent = m1, .model = "m2", .meta = "{\"tps\":9}", .content = "Hi \xD7\xA9\xD7\x9C\xD7\x95\xD7\x9D" });
    _ = try db.addMessage(b, .{ .role = .user, .content = "nothing here" });
    try db.replaceMessage(a, .{ .id = m1, .role = .user, .content = "Hello again" });
    db.close();

    const report = try db.open(temp.path());
    try testing.expectEqual(@as(u32, 0), report.main.damaged + report.recovered_chats + report.unreadable_chats);
    var out: [64]u8 = undefined;
    try testing.expectEqualStrings("light", (try db.get(.setting, "theme", &out)).?);
    try testing.expect(try db.get(.setting, "none", &out) == null);
    var chats: [4]store.Chat = undefined;
    var list = try db.listChats(.{}, 0, &chats, &arena);
    try testing.expectEqual(@as(usize, 2), list.total);
    try testing.expectEqual(a, list.rows[0].id);
    try testing.expectEqualStrings("First \"chat\"\n\xD7\xA9", list.rows[0].title);
    try testing.expectEqualStrings("m2", list.rows[0].model);
    try testing.expectEqualStrings("{\"x\":1}", list.rows[0].extra);
    try testing.expectEqual(@as(u32, 2), list.rows[0].messages);
    list = try db.listChats(.{ .title = "SEC", .project = "p" }, 0, &chats, &arena);
    try testing.expectEqual(b, list.rows[0].id);
    var c = list.rows[0];
    c.pinned = true;
    c.messages = 99;
    try db.updateChat(c);
    list = try db.listChats(.{}, 0, &chats, &arena);
    try testing.expectEqual(b, list.rows[0].id);
    try testing.expectEqual(@as(u32, 1), list.rows[0].messages);

    var msgs: [8]store.Message = undefined;
    const got = try db.readMessages(a, 0, &msgs, &arena);
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqualStrings("Hello again", got[0].content);
    try testing.expectEqual(m2, got[1].id);
    try testing.expectEqual(m1, got[1].parent);
    try testing.expectEqualStrings("{\"tps\":9}", got[1].meta);
    try testing.expectEqual(@as(usize, 1), (try db.readMessages(a, 1, &msgs, &arena)).len);
    var tiny: text.Arena = .{ .buf = arena_buf[0..8] };
    try testing.expectError(error.TextFull, db.readMessages(a, 0, &msgs, &tiny));

    const f = try db.forkChat(a, m1, &big);
    try testing.expectEqual(@as(usize, 1), try db.countMessages(f));
    try testing.expectEqual(a, (try db.getChat(f, &arena)).forked_from);
    try testing.expectEqual(m1 + 1, try db.addMessage(f, .{ .role = .user, .content = "other way" }));

    try db.deleteMessage(a, m1);
    try testing.expectEqual(@as(usize, 1), try db.countMessages(a));
    try db.deleteChat(a);
    try testing.expectError(error.NotFound, db.getChat(a, &arena));
    try testing.expectError(error.NotFound, db.addMessage(a, .{ .role = .user }));
    try testing.expectEqual(@as(usize, 2), (try db.listChats(.{}, 0, &chats, &arena)).total);
}

test "store: search over many messages in pieces" {
    var temp: support.Temp = .{};
    try temp.init();
    defer temp.deinit();
    _ = try db.open(temp.path());
    defer db.close();
    @memset(&big, 'x');
    // A match across the 64 KB window, one at the end, one replaced away.
    big[65_530..][0..12].* = "NeedleNEEDLE".*;
    const a = try db.createChat(.{ .id = 0, .title = "a" });
    const long = try db.addMessage(a, .{ .role = .user, .meta = "needle in meta only", .content = &big });
    const gone = try db.addMessage(a, .{ .role = .user, .content = "needle" });
    try db.replaceMessage(a, .{ .id = gone, .role = .user, .content = "pin", .meta = "needle" });
    const b = try db.createChat(.{ .id = 0, .title = "b", .archived = true });
    for (0..5) |_| _ = try db.addMessage(b, .{ .role = .assistant, .content = "\xD7\xA9\xD7\x9C\xD7\x95\xD7\x9D the nEEdle" });
    var cursor: store.SearchCursor = .{};
    var hits: [2]store.Hit = undefined;
    var total: usize = 0;
    var saw_long = false;
    while (!cursor.done) {
        for (try db.search("needle", &cursor, &hits, null)) |*h| {
            total += 1;
            if (h.message == long and h.chat == a) {
                saw_long = true;
                try testing.expectEqual(@as(u32, 65_530), h.offset);
            }
            try testing.expect(std.unicode.utf8ValidateSlice(h.snippet()));
            try testing.expect(text.findFold(h.snippet(), "needle") != null);
        }
    }
    try testing.expect(saw_long);
    try testing.expectEqual(@as(usize, 6), total);
    try testing.expectEqual(@as(u32, 0), cursor.skipped);
    // Several words: all in one message, in any order, wherever it is cut.
    const both = try db.addMessage(b, .{ .role = .user, .content = "Blue whales sing" });
    _ = try db.addMessage(b, .{ .role = .user, .content = "blue only" });
    cursor = .{};
    total = 0;
    while (!cursor.done) for (try db.search(" SING  blue ", &cursor, &hits, null)) |*h| {
        total += 1;
        try testing.expectEqual(both, h.message);
        try testing.expectEqual(store.Role.user, h.role);
        try testing.expectEqual(@as(u32, 0), h.offset);
    };
    try testing.expectEqual(@as(usize, 1), total);
    try testing.expectError(error.TooLarge, db.search("  ", &cursor, &hits, null));
}

test "store: crashes around deletion and lost headers" {
    var temp: support.Temp = .{};
    try temp.init();
    defer temp.deinit();
    var arena: text.Arena = .{ .buf = &arena_buf };
    _ = try db.open(temp.path());
    const a = try db.createChat(.{ .id = 0, .title = "keep me" });
    _ = try db.addMessage(a, .{ .role = .user, .content = "text" });
    const b = try db.createChat(.{ .id = 0, .title = "delete me" });
    db.close();
    // The main log is gone altogether: chats come back from their files. One
    // of them was in the middle of being deleted.
    var pb: [sys.path_max]u8 = undefined;
    var pc: [sys.path_max]u8 = undefined;
    var name: [64]u8 = undefined;
    var file: [8192]u8 = undefined;
    const from = temp.sub(&pb, try std.fmt.bufPrint(&name, "chats\\{x:0>16}.log", .{b}));
    const bytes = try sys.readFile(from, &file);
    try support.overwrite(temp.sub(&pc, try std.fmt.bufPrint(&name, "chats\\{x:0>16}.deleted", .{b})), bytes);
    try sys.removeFile(temp.sub(&pb, try std.fmt.bufPrint(&name, "chats\\{x:0>16}.log", .{b})));
    try support.overwrite(temp.sub(&pb, "main.log"), "garbage that is longer than one record header, on purpose");
    const report = try db.open(temp.path());
    defer db.close();
    try testing.expectEqual(@as(u32, 1), report.main.damaged);
    try testing.expectEqual(@as(u32, 1), report.recovered_chats);
    try testing.expectEqual(@as(u32, 1), report.finished_deletions);
    const c = try db.getChat(a, &arena);
    try testing.expectEqualStrings("keep me", c.title);
    try testing.expectEqual(@as(u32, 1), c.messages);
    try testing.expectError(error.NotFound, db.getChat(b, &arena));
}
