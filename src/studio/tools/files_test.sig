//! Attacks on the file tools, on real files in a temp folder.
const std = @import("std");
const services = @import("studio_services");
const support = @import("test_support.sig");
const paths = @import("paths.sig");
const files = @import("files.sig");
const child = @import("child.sig");
const sys = services.sys;
const testing = std.testing;

extern "kernel32" fn SetFileAttributesW([*:0]const u16, u32) callconv(.winapi) c_int;

var f: files.Files = .{};

fn fresh(temp: *support.Temp) !void {
    try temp.init();
    f.shares.len = 0;
    f.shares.guarded_len = 0;
    f.undo_len = 0;
    try temp.folder("work");
    var buf: [sys.path_max]u8 = undefined;
    try f.setUndoFolder(temp.sub(&buf, "app\\undo"));
    try f.shares.add(1, temp.sub(&buf, "work"), true);
}

/// Run a cmd line with the temp folder as the current one.
fn cmd(temp: *const support.Temp, line: []const u8) !void {
    var c: child.Child = .{};
    var root: [260]u8 = undefined;
    const windows = sys.env("SystemRoot", &root).?;
    var program: [300]u8 = undefined;
    try c.start(.{ .program = try std.fmt.bufPrint(&program, "{s}\\System32\\cmd.exe", .{windows}), .args = &.{ "/d", "/c" }, .raw_tail = line, .directory = temp.path() });
    defer c.close();
    try testing.expect(c.waitExit(10_000));
}

test "files: names that mean something else are refused" {
    var temp: support.Temp = .{};
    try fresh(&temp);
    defer temp.deinit();
    try temp.write("work\\a.txt", "inside");
    try temp.write("secret.txt", "outside");
    try temp.write("work-2\\b.txt", "neighbour");
    var abs: [sys.path_max]u8 = undefined;
    const bad = [_]struct { []const u8, anyerror }{
        .{ "..\\secret.txt", error.Outside },
        .{ "x\\..\\..\\secret.txt", error.Outside },
        .{ "../secret.txt", error.Outside },
        .{ "a.txt:stream", error.BadName },
        .{ "a.txt::$DATA", error.BadName },
        .{ "a.txt.", error.BadName },
        .{ "a.txt ", error.BadName },
        .{ ".. \\secret.txt", error.BadName },
        .{ "NUL", error.BadName },
        .{ "con.txt", error.BadName },
        .{ "sub\\COM1 .log", error.BadName },
        .{ "lpt\u{b2}", error.BadName },
        .{ "\\\\?\\C:\\Windows\\win.ini", error.Outside },
        .{ "\\\\.\\pipe\\x", error.Outside },
        .{ "\\\\localhost\\c$\\Windows\\win.ini", error.Outside },
        .{ "//server/share", error.Outside },
        .{ "\\Windows\\win.ini", error.Outside },
        .{ "C:win.ini", error.BadName },
        .{ "C:\\Windows\\win.ini", error.Outside },
        .{ "a\x00.txt", error.BadName },
        .{ "", error.BadName },
        .{ "a?.txt", error.BadName },
    };
    for (bad) |b| {
        errdefer std.debug.print("{s}\n", .{b[0]});
        try testing.expectError(b[1], f.bytes(1, b[0]));
        try testing.expect(std.meta.isError(f.prepareWrite(1, b[0], "x")));
    }
    // The neighbour whose name only begins the same.
    try testing.expectError(error.Outside, f.bytes(1, temp.sub(&abs, "work-2\\b.txt")));
    // Another chat sees nothing.
    try testing.expectError(error.Outside, f.bytes(2, "a.txt"));
    // Case and slashes are only spelling.
    try testing.expectEqualStrings("inside", try f.bytes(1, "sub/..\\A.TXT"));
    try testing.expectEqualStrings("inside", try f.bytes(1, temp.sub(&abs, "WORK\\a.txt")));
    var real: [sys.path_max]u8 = undefined;
    try testing.expect(std.mem.endsWith(u8, try f.where(1, "A.TXT", .read, &real), "\\work\\a.txt"));
    try testing.expect(std.mem.endsWith(u8, try f.where(1, "NEW\\Deep\\x.txt", .write, &real), "\\work\\NEW\\Deep\\x.txt"));
}

test "files: links and junctions are not followed" {
    var temp: support.Temp = .{};
    try fresh(&temp);
    defer temp.deinit();
    try temp.write("private\\key.txt", "do not read");
    try cmd(&temp, "mklink /j work\\door private >nul");
    // Needs developer mode or rights; the junction is tested in any case.
    try cmd(&temp, "mklink work\\link.txt ..\\private\\key.txt >nul 2>nul");
    try testing.expectError(error.Link, f.bytes(1, "door\\key.txt"));
    try testing.expectError(error.Link, f.list(1, "door", 0));
    try testing.expectError(error.Link, f.prepareWrite(1, "door\\new.txt", "x"));
    var real: [sys.path_max]u8 = undefined;
    try testing.expectError(error.Link, f.where(1, "door\\new.txt", .write, &real));
    if (f.bytes(1, "link.txt")) |_| return error.TestUnexpectedResult else |err| try testing.expect(err == error.Link or err == error.NotFound);
    try testing.expect(std.mem.find(u8, try f.list(1, ".", 0), "door  (link, not followed)") != null);
    const found = try f.search(1, ".", "do not read", "", true, .{});
    try testing.expect(std.mem.find(u8, found, "[Nothing found]") != null);

    // A folder swapped for a junction between the check and the write.
    try temp.write("work\\sub\\a.txt", "one");
    const change = try f.prepareWrite(1, "sub\\a.txt", "two");
    try cmd(&temp, "del work\\sub\\a.txt & rd work\\sub & mklink /j work\\sub private >nul");
    try testing.expectError(error.Link, f.commit(change, 5));
    // The shared folder itself swapped.
    try cmd(&temp, "ren work old & mklink /j work private >nul");
    try testing.expectError(error.FolderChanged, f.bytes(1, "key.txt"));
}

test "files: short names lead to the real name and the app's folder is closed" {
    var temp: support.Temp = .{};
    try fresh(&temp);
    defer temp.deinit();
    var buf: [sys.path_max]u8 = undefined;
    try testing.expectError(error.Protected, f.shares.add(1, temp.sub(&buf, "app\\undo"), false));
    try testing.expectError(error.TooWide, f.shares.add(1, "C:\\", false));
    try testing.expectError(error.NotLocal, f.shares.add(1, "\\\\localhost\\c$", false));
    // Sharing a folder above it does not open it.
    try f.shares.add(3, temp.path(), true);
    try testing.expectError(error.Protected, f.list(3, "app\\undo", 0));
    try testing.expectError(error.Protected, f.list(3, "app\\UNDO", 0));
    try temp.write("work\\a long secret name.env.txt", "x");
    var real: [sys.path_max]u8 = undefined;
    // Only where the drive makes short names.
    if (f.where(1, "ALONGS~1.TXT", .read, &real)) |name| {
        if (sys.exists(temp.sub(&buf, "work\\ALONGS~1.TXT")))
            try testing.expect(std.mem.endsWith(u8, name, "\\a long secret name.env.txt"));
    } else |_| {}
}

test "files: write, edit, diff and undo" {
    var temp: support.Temp = .{};
    try fresh(&temp);
    defer temp.deinit();
    var out: [256]u8 = undefined;
    var change = try f.prepareWrite(1, "new\\deep\\a.txt", "one\ntwo\nthree\n");
    try testing.expect(change.before == null and change.added == 3);
    try testing.expect(!sys.exists(temp.sub(&out, "work\\new")));
    const made = try f.commit(change, 1000);
    try testing.expectEqualStrings("one\ntwo\nthree\n", try temp.read("work\\new\\deep\\a.txt", &out));

    change = try f.prepareEdit(1, "new\\deep\\a.txt", "[{\"old\":\"two\",\"new\":\"2\"},{\"old\":\"2\\nthree\",\"new\":\"2\\n3\"}]");
    try testing.expectEqualStrings("@@ -1,3 +1,3 @@\n one\n-two\n-three\n+2\n+3\n", change.diff);
    const edited = try f.commit(change, 2000);
    try testing.expectEqualStrings("one\n2\n3\n", try temp.read("work\\new\\deep\\a.txt", &out));
    // All or none, and only what is clear.
    try testing.expectError(error.NoMatch, f.prepareEdit(1, "new\\deep\\a.txt", "[{\"old\":\"one\",\"new\":\"1\"},{\"old\":\"gone\",\"new\":\"\"}]"));
    try testing.expectError(error.NotUnique, f.prepareEdit(1, "new\\deep\\a.txt", "[{\"old\":\"\\n\",\"new\":\" \"}]"));
    try testing.expectError(error.NoChange, f.prepareEdit(1, "new\\deep\\a.txt", "[{\"old\":\"one\",\"new\":\"one\"}]"));
    try testing.expectEqualStrings("one\n2\n3\n", try temp.read("work\\new\\deep\\a.txt", &out));

    var list: [8]files.Snapshot = undefined;
    var names: [16 << 10]u8 = undefined;
    const snaps = try f.snapshots(&list, &names);
    try testing.expectEqual(@as(usize, 2), snaps.len);
    try testing.expect(snaps[0].id == edited and snaps[1].created);
    // The older change cannot be undone before the newer one.
    try testing.expectError(error.Changed, f.undo(made));
    try f.undo(edited);
    try testing.expectEqualStrings("one\ntwo\nthree\n", try temp.read("work\\new\\deep\\a.txt", &out));
    try f.undo(made);
    try testing.expect(!sys.exists(temp.sub(&out, "work\\new\\deep\\a.txt")));
    try testing.expectError(error.NoSnapshot, f.undo(made));

    // Changed by someone else: before the write, and before the undo.
    try temp.write("work\\b.txt", "x\r\ny\r\n");
    change = try f.prepareEdit(1, "b.txt", "[{\"old\":\"x\\ny\",\"new\":\"a\\nb\"}]");
    try temp.write("work\\b.txt", "someone else");
    try testing.expectError(error.Changed, f.commit(change, 3000));
    try testing.expectEqualStrings("someone else", try temp.read("work\\b.txt", &out));
    // Sharing that ended while the question was open.
    change = try f.prepareWrite(1, "b.txt", "z");
    var other: [sys.path_max]u8 = undefined;
    _ = try f.where(1, "elsewhere.txt", .write, &other);
    f.shares.remove(1, temp.sub(&other, "work"));
    try testing.expectError(error.Outside, f.commit(change, 3500));
    try f.shares.add(1, temp.sub(&other, "work"), true);
    try temp.write("work\\b.txt", "x\r\ny\r\n");
    const id = try f.commit(try f.prepareEdit(1, "b.txt", "[{\"old\":\"x\\ny\",\"new\":\"a\\nb\"}]"), 4000);
    try testing.expectEqualStrings("a\r\nb\r\n", try temp.read("work\\b.txt", &out));
    try temp.write("work\\b.txt", "later work");
    try testing.expectError(error.Changed, f.undo(id));
    try testing.expectEqualStrings("later work", try temp.read("work\\b.txt", &out));
    // No temp file is left behind.
    try testing.expect(std.mem.find(u8, try f.list(1, ".", 0), ".studio-") == null);
    f.forgetOld(5000);
    try testing.expectEqual(@as(usize, 0), (try f.snapshots(&list, &names)).len);
}

test "files: a file only for reading, a folder only for reading" {
    var temp: support.Temp = .{};
    try fresh(&temp);
    defer temp.deinit();
    var buf: [sys.path_max]u8 = undefined;
    try temp.write("ref\\a.txt", "keep");
    try f.shares.add(1, temp.sub(&buf, "ref"), false);
    try testing.expectEqualStrings("keep", try f.bytes(1, temp.sub(&buf, "ref\\a.txt")));
    try testing.expectError(error.ReadOnly, f.prepareWrite(1, temp.sub(&buf, "ref\\a.txt"), "x"));
    try temp.write("work\\r.txt", "keep");
    var wide: [sys.path_max]u16 = @splat(0);
    _ = try std.unicode.utf8ToUtf16Le(&wide, temp.sub(&buf, "work\\r.txt"));
    try testing.expect(SetFileAttributesW(@ptrCast(&wide), 1) != 0);
    try testing.expectError(error.ReadOnly, f.commit(try f.prepareWrite(1, "r.txt", "x"), 1));
    // Writing over a hard link leaves the other file alone.
    try cmd(&temp, "mklink /h work\\hard.txt ref\\a.txt >nul");
    _ = try f.commit(try f.prepareWrite(1, "hard.txt", "mine"), 1);
    var out: [16]u8 = undefined;
    try testing.expectEqualStrings("keep", try temp.read("ref\\a.txt", &out));
}

test "files: reading and searching are bounded" {
    var temp: support.Temp = .{};
    try fresh(&temp);
    defer temp.deinit();
    try temp.write("work\\a.md", "first\nTODO one\n\ntodo two\n");
    try temp.write("work\\sub\\b.txt", "x todo\n");
    try temp.write("work\\bin.dat", "todo\x00");
    try temp.write("work\\.env", "TODO=secret\n");
    try testing.expectEqualStrings("2\tTODO one\n3\t\n[More from line 4]\n", try f.read(1, "a.md", 2, 2));
    try testing.expectError(error.NotText, f.read(1, "bin.dat", 1, 10));
    const found = try f.search(1, ".", "todo", "", false, .{});
    try testing.expect(std.mem.find(u8, found, "a.md:2: TODO one\na.md:4: todo two\n") != null);
    try testing.expect(std.mem.find(u8, found, "sub\\b.txt:1: x todo") != null);
    try testing.expect(std.mem.find(u8, found, "secret") == null and std.mem.find(u8, found, "1 files or folders left out") != null);
    try testing.expect(std.mem.find(u8, try f.search(1, ".", "todo", "*.TXT", false, .{}), "a.md") == null);
    try testing.expect(std.mem.find(u8, try f.search(1, ".", "todo", "", false, .{ .hits = 1 }), "Not complete") != null);
    try testing.expect(files.like("report.final.md", "*.f*.MD") and !files.like("a.md", "?.txt"));
}

test "files: ignored and built folders are left out unless asked" {
    var temp: support.Temp = .{};
    try fresh(&temp);
    defer temp.deinit();
    try temp.write("work\\.gitignore", "*.log\n/gen/\n");
    try temp.write("work\\a.txt", "word\n");
    try temp.write("work\\b.log", "word\n");
    try temp.write("work\\gen\\c.txt", "word\n");
    try temp.write("work\\node_modules\\d.txt", "word\n");
    try temp.write("work\\sub\\.gitignore", "!keep.log\nlocal.txt\n");
    try temp.write("work\\sub\\keep.log", "word\n");
    try temp.write("work\\sub\\local.txt", "word\n");
    const has = struct {
        fn f(all: []const u8, part: []const u8) bool {
            return std.mem.find(u8, all, part) != null;
        }
    }.f;
    const some = try f.search(1, ".", "word", "", true, .{});
    try testing.expect(has(some, "a.txt:1: word") and has(some, "sub\\keep.log:1:"));
    try testing.expect(!has(some, "b.log") and !has(some, "c.txt") and !has(some, "d.txt") and !has(some, "local.txt"));
    try testing.expect(has(some, "[4 ignored or built"));
    const whole = try f.searchWith(1, ".", "word", "", .{ .all = true });
    try testing.expect(has(whole, "b.log") and has(whole, "c.txt") and has(whole, "d.txt") and has(whole, "local.txt") and !has(whole, "ignored"));
    // From a folder below the rules above hold; one that is named is open.
    const below = try f.search(1, "sub", "word", "", true, .{});
    try testing.expect(has(below, "keep.log") and !has(below, "local.txt"));
    try testing.expectEqualStrings("c.txt:1: word\n", try f.search(1, "gen", "word", "", true, .{}));
    try testing.expect(has(try f.findNames(1, "node_modules", "*", false, .{}), "d.txt"));
}

test "files: a file written in parts" {
    var temp: support.Temp = .{};
    try fresh(&temp);
    defer temp.deinit();
    // The first part may come so too.
    var change = try f.prepareAppend(1, "new\\long.txt", "one\ntwo");
    try testing.expect(change.before == null);
    _ = try f.commit(change, 1);
    // Parts do not run into each other, and get no empty line between them.
    change = try f.prepareAppend(1, "new\\long.txt", "three\n");
    try testing.expect(change.before != null);
    const id = try f.commit(change, 2);
    _ = try f.commit(try f.prepareAppend(1, "new\\long.txt", "four"), 3);
    try testing.expectEqualStrings("one\ntwo\nthree\nfour", try f.bytes(1, "new\\long.txt"));
    try testing.expect(id != 0);
    // The line ends of the file, and only text.
    try temp.write("work\\w.txt", "a\r\nb");
    _ = try f.commit(try f.prepareAppend(1, "w.txt", "c\nd"), 4);
    try testing.expectEqualStrings("a\r\nb\r\nc\r\nd", try f.bytes(1, "w.txt"));
    try temp.write("work\\b.bin", "\x00\x01");
    try testing.expectError(error.NotText, f.prepareAppend(1, "b.bin", "c"));
    try testing.expectError(error.Outside, f.prepareAppend(1, "..\\secret.txt", "c"));
    try testing.expectError(error.NoChange, f.prepareAppend(1, "w.txt", ""));
}

test "files: lines around a hit" {
    var temp: support.Temp = .{};
    try fresh(&temp);
    defer temp.deinit();
    try temp.write("work\\a.txt", "1\n  2 hit\n3\n4\n5 hit\n6\n7\n8\n9\n10 hit");
    var r: files.Regex = .{};
    try testing.expectEqualStrings("a.txt-1- 1\na.txt:2:   2 hit\na.txt-3- 3\na.txt-4- 4\na.txt:5: 5 hit\na.txt-6- 6\n--\na.txt-9- 9\na.txt:10: 10 hit\n", try f.searchWith(1, ".", "hit", "", .{ .around = 1 }));
    try r.compile("^\\s*\\d hit$", false);
    try testing.expectEqualStrings("a.txt:2: 2 hit\na.txt:5: 5 hit\n", try f.searchWith(1, ".", "x", "", .{ .regex = &r }));
}

test "files: names are found, the newest first" {
    var temp: support.Temp = .{};
    try fresh(&temp);
    defer temp.deinit();
    // (the file system's clock is finer than this)
    for ([_][]const u8{ "work\\old.c", "work\\x\\mid.c", "work\\x\\other.h", "work\\new.c" }) |name| {
        try temp.write(name, "x");
        child.sleepMs(30);
    }
    try testing.expectEqualStrings("new.c\nx\\mid.c\nold.c\n", try f.findNames(1, ".", "*.c", false, .{}));
    try testing.expectEqualStrings("x\\other.h\nx\\mid.c\n", try f.findNames(1, ".", "x/**", false, .{}));
    try testing.expectEqualStrings("new.c\n[3 files fit; these are the newest 1]\n", try f.findNames(1, ".", "**/*.c", false, .{ .hits = 1 }));
    try testing.expectEqualStrings("[No file fits]\n", try f.findNames(1, ".", "*.py", false, .{}));
    try testing.expectError(error.BadPattern, f.findNames(1, ".", "/", false, .{}));
    try testing.expectError(error.Outside, f.findNames(1, "..", "*", false, .{}));
}

test "files: undo belongs to the chat and folder of the change" {
    var temp: support.Temp = .{};
    try fresh(&temp);
    defer temp.deinit();
    defer f.owner = null;
    var out: [256]u8 = undefined;
    var name: [sys.path_max]u8 = undefined;
    var buf: [sys.path_max]u8 = undefined;
    try temp.write("work\\sub\\a.txt", "one");
    f.shares.len = 0;
    // The same folder for every chat, as a project shares it.
    try f.shares.add(0, temp.sub(&buf, "work"), true);
    const id = try f.commit(try f.prepareWrite(7, "sub\\a.txt", "two"), 1000);
    f.owner = 9;
    try testing.expectError(error.OtherChat, f.undo(id));
    try testing.expectError(error.OtherChat, f.flip(id, 2000));
    try testing.expectError(error.OtherChat, f.look(id, &name));
    try testing.expectEqualStrings("two", try temp.read("work\\sub\\a.txt", &out));
    // Another project shares only a part of it.
    f.owner = 7;
    f.shares.len = 0;
    try f.shares.add(0, temp.sub(&buf, "work\\sub"), true);
    try testing.expectError(error.OtherFolder, f.undo(id));
    try testing.expectError(error.OtherFolder, f.flip(id, 2000));
    try testing.expect((try f.look(id, &name)).closed);
    f.shares.len = 0;
    try f.shares.add(0, temp.sub(&buf, "work"), true);
    // The chat gets another number; nobody else can take the change.
    try testing.expectError(error.OtherChat, f.adopt(id, 9, 10));
    try f.adopt(id, 7, 8);
    try testing.expectError(error.OtherChat, f.flip(id, 3000));
    f.owner = 8;
    const back = try f.flip(id, 3000);
    try testing.expectEqualStrings("one", try temp.read("work\\sub\\a.txt", &out));
    f.owner = 9;
    try testing.expectError(error.OtherChat, f.flip(back, 4000));
    f.owner = 8;
    try f.undo(back);
    try testing.expectEqualStrings("two", try temp.read("work\\sub\\a.txt", &out));
}

test "files: a change goes back and forth" {
    var temp: support.Temp = .{};
    try fresh(&temp);
    defer temp.deinit();
    var out: [256]u8 = undefined;
    var name: [sys.path_max]u8 = undefined;
    try temp.write("work\\a.txt", "one");
    const id = try f.commit(try f.prepareWrite(1, "a.txt", "two"), 1000);
    var look = try f.look(id, &name);
    try testing.expect(!look.closed and std.mem.eql(u8, &look.now.?, &look.after.?) and std.mem.eql(u8, &look.before.?, &files.digest("one")));
    const back = try f.flip(id, 2000);
    try testing.expectEqualStrings("one", try temp.read("work\\a.txt", &out));
    try testing.expectError(error.NoSnapshot, f.flip(id, 2001));
    const forth = try f.flip(back, 3000);
    try testing.expectEqualStrings("two", try temp.read("work\\a.txt", &out));
    // Someone else's work is never lost.
    try temp.write("work\\a.txt", "three");
    try testing.expectError(error.Changed, f.flip(forth, 4000));
    try testing.expectEqualStrings("three", try temp.read("work\\a.txt", &out));

    // A new file goes away and comes back.
    const made = try f.commit(try f.prepareWrite(1, "sub\\new.txt", "hello"), 5000);
    look = try f.look(made, &name);
    try testing.expect(look.before == null);
    const gone = try f.flip(made, 6000);
    try testing.expect(!sys.exists(temp.sub(&out, "work\\sub\\new.txt")));
    look = try f.look(gone, &name);
    try testing.expect(look.now == null and look.after == null and !look.closed);
    const here = try f.flip(gone, 7000);
    try testing.expectEqualStrings("hello", try temp.read("work\\sub\\new.txt", &out));
    // Where a new file stands now, the old one is not put over it.
    const again = try f.flip(here, 8000);
    try temp.write("work\\sub\\new.txt", "other");
    try testing.expectError(error.Changed, f.flip(again, 9000));
    try testing.expectEqualStrings("other", try temp.read("work\\sub\\new.txt", &out));
    // A folder that is not shared for writing any more is left alone.
    const last = try f.commit(try f.prepareWrite(1, "a.txt", "four"), 10_000);
    var buf: [sys.path_max]u8 = undefined;
    f.shares.remove(1, temp.sub(&buf, "work"));
    try testing.expect((try f.look(last, &name)).closed);
    try testing.expectError(error.Outside, f.flip(last, 11_000));
    try testing.expectEqualStrings("four", try temp.read("work\\a.txt", &out));
}
