//! Attacks on the file tools, on real files in a temp folder.
const std = @import("std");
const builtin = @import("builtin");
const services = @import("studio_services");
const support = @import("test_support.sig");
const paths = @import("paths.sig");
const files = @import("files.sig");
const child = @import("child.sig");
const sys = services.sys;
const testing = std.testing;
const os = support.os;
const mac = builtin.os.tag == .macos;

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

test {
    _ = paths;
    _ = files;
}

/// A link to a folder: a junction on Windows.
fn door(temp: *const support.Temp, comptime at: []const u8, comptime to: []const u8) !void {
    if (!mac) return cmd(temp, "mklink /j " ++ at ++ " " ++ to ++ " >nul");
    var a: [sys.path_max + 1]u8 = @splat(0);
    var b: [sys.path_max + 1]u8 = @splat(0);
    _ = temp.sub(a[0..sys.path_max], at);
    _ = temp.sub(b[0..sys.path_max], to);
    try testing.expectEqual(@as(c_int, 0), std.c.symlink(@ptrCast(&b), @ptrCast(&a)));
}

test "files: names that mean something else are refused" {
    var temp: support.Temp = .{};
    try fresh(&temp);
    defer temp.deinit();
    try temp.write("work\\a.txt", "inside");
    try temp.write("secret.txt", "outside");
    try temp.write("work-2\\b.txt", "neighbour");
    var abs: [sys.path_max]u8 = undefined;
    const Bad = struct { []const u8, anyerror };
    // (a Mac knows no devices by name, and a file may end in a dot)
    const bad = if (mac) [_]Bad{
        .{ "../secret.txt", error.Outside },
        .{ "x/../../secret.txt", error.Outside },
        .{ "..\\secret.txt", error.Outside },
        .{ "//server/share", error.Outside },
        .{ "/etc/passwd", error.Outside },
        .{ "/private/etc/passwd", error.Outside },
        .{ "/.vol/1/2", error.Outside },
        .{ "/dev/null", error.Outside },
        .{ "C:\\Windows\\win.ini", error.Outside },
        .{ "a.txt/..namedfork/rsrc", error.BadName },
        .{ "a\x00.txt", error.BadName },
        .{ "a\x1b.txt", error.BadName },
        .{ "", error.BadName },
    } else [_]Bad{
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
    try testing.expect(std.mem.endsWith(u8, try f.where(1, "A.TXT", .read, &real), os("\\work\\a.txt")));
    try testing.expect(std.mem.endsWith(u8, try f.where(1, "NEW\\Deep\\x.txt", .write, &real), os("\\work\\NEW\\Deep\\x.txt")));
}

test "files: links and junctions are not followed" {
    var temp: support.Temp = .{};
    try fresh(&temp);
    defer temp.deinit();
    try temp.write("private\\key.txt", "do not read");
    try door(&temp, "work\\door", "private");
    // Needs developer mode or rights; the junction is tested in any case.
    if (mac) try door(&temp, "work\\link.txt", "private\\key.txt") else try cmd(&temp, "mklink work\\link.txt ..\\private\\key.txt >nul 2>nul");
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
    var buf: [sys.path_max]u8 = undefined;
    if (mac) {
        try sys.removeFile(temp.sub(&buf, "work/sub/a.txt"));
        try sys.removeEmptyDir(temp.sub(&buf, "work/sub"));
    } else try cmd(&temp, "del work\\sub\\a.txt & rd work\\sub");
    try door(&temp, "work\\sub", "private");
    try testing.expectError(error.Link, f.commit(change, 5));
    // The shared folder itself swapped.
    if (mac) {
        var old: [sys.path_max]u8 = undefined;
        try sys.moveFile(temp.sub(&buf, "work"), temp.sub(&old, "old"));
    } else try cmd(&temp, "ren work old");
    try door(&temp, "work", "private");
    try testing.expectError(error.FolderChanged, f.bytes(1, "key.txt"));
}

test "files: short names lead to the real name and the app's folder is closed" {
    var temp: support.Temp = .{};
    try fresh(&temp);
    defer temp.deinit();
    var buf: [sys.path_max]u8 = undefined;
    try testing.expectError(error.Protected, f.shares.add(1, temp.sub(&buf, "app\\undo"), false));
    try testing.expectError(error.TooWide, f.shares.add(1, if (mac) "/" else "C:\\", false));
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
    if (mac) try temp.allow("work/r.txt", 0o444) else {
        var wide: [sys.path_max]u16 = @splat(0);
        _ = try std.unicode.utf8ToUtf16Le(&wide, temp.sub(&buf, "work\\r.txt"));
        try testing.expect(SetFileAttributesW(@ptrCast(&wide), 1) != 0);
    }
    try testing.expectError(error.ReadOnly, f.commit(try f.prepareWrite(1, "r.txt", "x"), 1));
    // Writing over a hard link leaves the other file alone.
    if (mac) {
        var a: [sys.path_max + 1]u8 = @splat(0);
        var b: [sys.path_max + 1]u8 = @splat(0);
        _ = temp.sub(a[0..sys.path_max], "ref/a.txt");
        _ = temp.sub(b[0..sys.path_max], "work/hard.txt");
        try testing.expectEqual(@as(c_int, 0), std.c.link(@ptrCast(&a), @ptrCast(&b)));
    } else try cmd(&temp, "mklink /h work\\hard.txt ref\\a.txt >nul");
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
    try testing.expect(std.mem.find(u8, found, "a.md\n2: TODO one\n4: todo two\n") != null);
    try testing.expect(std.mem.find(u8, found, os("\nsub\\b.txt\n1: x todo\n")) != null);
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
    try testing.expect(has(some, "a.txt\n1: word") and has(some, os("sub\\keep.log\n1:")));
    try testing.expect(!has(some, "b.log") and !has(some, "c.txt") and !has(some, "d.txt") and !has(some, "local.txt"));
    try testing.expect(has(some, "[4 ignored or built"));
    const whole = try f.searchWith(1, ".", "word", "", .{ .all = true });
    try testing.expect(has(whole, "b.log") and has(whole, "c.txt") and has(whole, "d.txt") and has(whole, "local.txt") and !has(whole, "ignored"));
    // From a folder below the rules above hold; one that is named is open.
    const below = try f.search(1, "sub", "word", "", true, .{});
    try testing.expect(has(below, "keep.log") and !has(below, "local.txt"));
    try testing.expectEqualStrings("c.txt\n1: word\n", try f.search(1, "gen", "word", "", true, .{}));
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
    try testing.expectEqualStrings("a.txt\n1- 1\n2:   2 hit\n3- 3\n4- 4\n5: 5 hit\n6- 6\n--\n9- 9\n10: 10 hit\n", try f.searchWith(1, ".", "hit", "", .{ .around = 1 }));
    try r.compile("^\\s*\\d hit$", false);
    try testing.expectEqualStrings("a.txt\n2: 2 hit\n5: 5 hit\n", try f.searchWith(1, ".", "x", "", .{ .regex = &r }));
}

test "files: a search says little and leaves nothing out in silence" {
    var temp: support.Temp = .{};
    try fresh(&temp);
    defer temp.deinit();
    const has = struct {
        fn f(all: []const u8, part: []const u8) bool {
            return std.mem.find(u8, all, part) != null;
        }
    }.f;
    // Equal lines once, the rest of the numbers counted.
    try temp.write("work\\a.txt", "word\nother word\n  word\r\n" ++ "word\n" ** 7);
    try testing.expectEqualStrings("a.txt\n1 3 4 5 6 7 and 3 more: word\n2: other word\n", try f.search(1, ".", "word", "", true, .{}));
    // A long line around its hit, also when a rule found it.
    try temp.write("work\\a.txt", "x" ** 5000 ++ "Q7" ++ "y" ** 5000);
    var r: files.Regex = .{};
    try r.compile("Q\\d", false);
    for ([_]?*files.Regex{ null, &r }) |rule| {
        const got = try f.searchWith(1, ".", "Q7", "", .{ .regex = rule });
        try testing.expect(has(got, "Q7") and got.len < 300);
    }
    // The same lines in a copy: only its name.
    try temp.write("work\\a.txt", "one Word\n");
    try temp.write("work\\b\\a.txt", "one Word\n");
    try temp.write("work\\c\\a.txt", "one Word\nmore\n");
    try temp.write("work\\d\\a.txt", "\none Word\n");
    try testing.expectEqualStrings(os("a.txt\n1: one Word\n[The same lines in b\\a.txt, c\\a.txt]\n\nd\\a.txt\n2: one Word\n"), try f.search(1, ".", "word", "", false, .{}));
    // Not UTF-8: said, not shown. A zero byte: not text at all.
    try temp.write("work\\d\\a.txt", "word \xE9\n");
    try temp.write("work\\d\\b.dat", "word \x00");
    const odd = try f.search(1, "d", "word", "", false, .{});
    try testing.expect(has(odd, "[Nothing found]") and has(odd, "[1 files with a hit are not UTF-8"));
    // Too large for the limit.
    try testing.expect(has(try f.search(1, "b", "word", "", false, .{ .file_bytes = 5 }), "[1 files left out: larger"));
}

test "files: any number of threads gives the same answer" {
    const S = struct {
        var first: [512 << 10]u8 = undefined;
    };
    var temp: support.Temp = .{};
    try fresh(&temp);
    defer temp.deinit();
    var name: [60]u8 = undefined;
    var body: [100]u8 = undefined;
    for (0..150) |i| try temp.write(try std.fmt.bufPrint(&name, "work\\d{d}\\f{d}.txt", .{ i % 7, i }), try std.fmt.bufPrint(&body, "a\nword {d}\nb word\n", .{i / 2}));
    for ([_]files.SearchLimits{ .{}, .{ .hits = 30 }, .{ .bytes = 900 }, .{ .files = 90 } }) |limits| {
        const one = try f.searchWith(1, ".", "WORD", "", .{ .limits = limits, .threads = 1 });
        @memcpy(S.first[0..one.len], one);
        const text = S.first[0..one.len];
        try testing.expect(std.mem.find(u8, text, "word 0\n") != null);
        for (2..5) |n| for (0..3) |_| {
            try testing.expectEqualStrings(text, try f.searchWith(1, ".", "WORD", "", .{ .limits = limits, .threads = n }));
        };
    }
    // How far it got, what is missing, and what to do about it.
    const some = try f.search(1, ".", "word", "", false, .{ .files = 30 });
    try testing.expect(std.mem.startsWith(u8, some, "[Not complete: the limit of files. 30 files were looked at, as far as d"));
    try testing.expect(std.mem.find(u8, some, " Not looked into yet: d") != null and std.mem.find(u8, some, "give one folder in path") != null);
}

test "files: a stop and the time limit end a search" {
    var temp: support.Temp = .{};
    try fresh(&temp);
    defer temp.deinit();
    defer f.cancel = null;
    try temp.write("work\\a.txt", "word\n");
    var cancel: services.net_socket.Cancel = .{};
    cancel.request();
    f.cancel = &cancel;
    const got = try f.search(1, ".", "word", "", false, .{});
    try testing.expect(std.mem.startsWith(u8, got, "[Not complete: stopped by the user."));
    try testing.expect(std.mem.find(u8, got, "[Nothing found]") == null);
    try testing.expect(!f.searched.complete);
}

test "files: copies of a repository and folders with a dot come last" {
    var temp: support.Temp = .{};
    try fresh(&temp);
    defer temp.deinit();
    try temp.write("work\\.work\\z.txt", "word .work\n");
    try temp.write("work\\app\\.git\\HEAD", "word secret\n");
    try temp.write("work\\app\\a.txt", "word\n");
    var line: [sys.path_max + 100]u8 = undefined;
    var buf: [sys.path_max]u8 = undefined;
    const pointer = try std.fmt.bufPrint(&line, "gitdir: {s}/.git/worktrees/x\n", .{temp.sub(&buf, "work\\app")});
    std.mem.replaceScalar(u8, pointer, '\\', '/');
    try temp.write("work\\app-new\\.git", pointer);
    try temp.write("work\\app-new\\a.txt", "word\n");
    try temp.write("work\\app-new\\n.txt", "word new\n");
    try temp.write("work\\zoo\\q.txt", "word zoo\n");
    const whole = try f.search(1, ".", "word", "", false, .{});
    try testing.expect(std.mem.startsWith(u8, whole, os("app\\a.txt\n1: word\n[The same lines in app-new\\a.txt]\n\nzoo\\q.txt\n1: word zoo\n\n.work\\z.txt\n1: word .work\n\napp-new\\n.txt\n1: word new\n")));
    try testing.expect(std.mem.find(u8, whole, "[Copies of one repository: app, app-new]\n") != null and std.mem.find(u8, whole, "secret") == null);
    // What was put off is named when the search ends before.
    const some = try f.search(1, ".", "word", "", false, .{ .files = 2 });
    try testing.expect(std.mem.find(u8, some, os("as far as zoo\\q.txt. Not looked into yet: .work, app-new.")) != null);
    // Asked for itself, a copy is a folder like any other.
    try testing.expect(std.mem.startsWith(u8, try f.search(1, "app-new", "word", "", false, .{}), "a.txt\n1: word\n\nn.txt\n"));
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
    try testing.expectEqualStrings(os("new.c\nx\\mid.c\nold.c\n"), try f.findNames(1, ".", "*.c", false, .{}));
    try testing.expectEqualStrings(os("x\\other.h\nx\\mid.c\n"), try f.findNames(1, ".", "x/**", false, .{}));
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
