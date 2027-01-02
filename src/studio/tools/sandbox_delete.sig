//! `del` for a program in the container: cmd's own asks for the root of the
//! drive, which the container may not open, and deletes nothing. listing.sig
//! puts this in its place. The studio's own program is started for it with
//! `flag`, inside the container like everything else of the run, so it can
//! delete only what the code itself may delete.
const std = @import("std");

pub const flag = "--sandbox-delete";

/// Only Windows needs it: a Mac's `rm` works in its sandbox.
const mac = @import("builtin").os.tag == .macos;

/// For the main of a program whose first argument is `flag`: names and
/// switches are read from the command line as cmd reads them.
pub fn main() u8 {
    if (mac) {
        const words = "This is only for Windows. On a Mac use rm.\n";
        _ = std.c.write(2, words, words.len);
        return 1;
    }
    const line = std.mem.sliceTo(Win.GetCommandLineW(), 0);
    const mark = std.unicode.utf8ToUtf16LeStringLiteral(flag);
    const at = std.mem.find(u16, line, mark) orelse return 1;
    return run(line[at + mark.len ..]);
}

/// 0: done, also when a name has no file. 1: something was refused, or there
/// is no name.
/// Switches: /s below too, /f read-only files too; others do nothing. A name
/// may have * and ?; a folder means the files in it.
pub fn run(line: []const u16) u8 {
    var job: Job = .{};
    var names: usize = 0;
    // The switches first: they count wherever they stand.
    var word: [path_max]u16 = undefined;
    var it: Words = .{ .line = line };
    while (it.next(&word)) |x| if (x.len > 0 and x[0] == '/') {
        for (x[0 .. x.len - 1], x[1..]) |a, b| if (a == '/') switch (b) {
            's', 'S' => job.deep = true,
            'f', 'F' => job.force = true,
            else => {},
        };
    };
    it = .{ .line = line };
    while (it.next(&word)) |x| {
        if (x.len == 0 or x[0] == '/') continue;
        names += 1;
        job.name(x);
    }
    if (it.too_long) {
        job.refused = true;
        say(&.{"A name is too long.\r\n"});
    }
    if (names == 0) {
        say(&.{"The syntax of the command is incorrect.\r\n"});
        return 1;
    }
    return @intFromBool(job.refused);
}

const path_max = 1100;

/// Cuts at blanks and at , ; = outside of quotes; quotes are left out.
const Words = struct {
    line: []const u16,
    at: usize = 0,
    too_long: bool = false,

    fn next(self: *Words, out: *[path_max]u16) ?[]u16 {
        while (self.at < self.line.len and parts(self.line[self.at])) self.at += 1;
        if (self.at == self.line.len) return null;
        var n: usize = 0;
        var quoted = false;
        while (self.at < self.line.len) : (self.at += 1) {
            const c = self.line[self.at];
            if (c == '"') {
                quoted = !quoted;
                continue;
            }
            if (!quoted and parts(c)) break;
            if (n == out.len) {
                self.too_long = true;
                continue;
            }
            out[n] = c;
            n += 1;
        }
        // Half a name must not be taken for a whole one.
        return if (self.too_long) out[0..0] else out[0..n];
    }
    fn parts(c: u16) bool {
        return c == ' ' or c == '\t' or c == ',' or c == ';' or c == '=';
    }
};

const Job = struct {
    deep: bool = false,
    force: bool = false,
    refused: bool = false,
    found: usize = 0,
    /// The folder that is being looked through, with a backslash at its end.
    path: [path_max]u16 = undefined,
    pattern: [260]u16 = undefined,
    pattern_len: usize = 0,

    fn name(self: *Job, given: []u16) void {
        for (given) |*c| if (c.* == '/') {
            c.* = '\\';
        };
        var from: [path_max + 1]u16 = undefined;
        @memcpy(from[0..given.len], given);
        from[given.len] = 0;
        // Whole, and without a limit of 260 letters. This asks no disk.
        const prefix = std.unicode.utf8ToUtf16LeStringLiteral("\\\\?\\");
        var whole: [path_max]u16 = undefined;
        const got = Win.GetFullPathNameW(@ptrCast(&from), whole.len, &whole, null);
        if (got == 0 or got + 8 > whole.len) return self.fault(given, 206);
        var n: usize = got;
        if (whole[0] == '\\') {
            @memcpy(self.path[0..n], whole[0..n]);
        } else {
            @memcpy(self.path[0..4], prefix);
            @memcpy(self.path[4..][0..n], whole[0..n]);
            n += 4;
        }
        self.path[n] = 0;
        const what = Win.GetFileAttributesW(@ptrCast(&self.path));
        if (what != none and what & folder_bit != 0) {
            if (self.path[n - 1] != '\\') {
                self.path[n] = '\\';
                n += 1;
            }
            self.path[n] = '*';
            n += 1;
        }
        const cut = (std.mem.findScalarLast(u16, self.path[0..n], '\\') orelse return self.fault(given, 123)) + 1;
        if (n - cut >= self.pattern.len or n == cut) return self.fault(given, 123);
        self.pattern_len = n - cut;
        @memcpy(self.pattern[0..self.pattern_len], self.path[cut..n]);
        self.found = 0;
        const before = self.refused;
        self.refused = false;
        self.folder(cut, 0);
        if (self.found == 0 and !self.refused) {
            var b: [3 * path_max]u8 = undefined;
            say(&.{ "Could Not Find ", text(whole[0..got], &b), "\r\n" });
        }
        self.refused = self.refused or before;
    }

    /// The files of `path[0..len]` that fit, then its folders.
    fn folder(self: *Job, len: usize, depth: usize) void {
        if (len + self.pattern_len + 1 > self.path.len) return self.fault(self.path[0..len], 206);
        var data: Found = undefined;
        @memcpy(self.path[len..][0..self.pattern_len], self.pattern[0..self.pattern_len]);
        self.path[len + self.pattern_len] = 0;
        const files = Win.FindFirstFileW(@ptrCast(&self.path), &data);
        if (files == invalid) {
            const code = Win.GetLastError();
            // (no file, no folder, no more files)
            if (code != 2 and code != 3 and code != 18) return self.fault(self.path[0..len], code);
        } else {
            defer _ = Win.FindClose(files);
            while (true) {
                if (data.attributes & folder_bit == 0) self.file(len, &data);
                if (Win.FindNextFileW(files, &data) == 0) break;
            }
        }
        if (!self.deep) return;
        if (depth == 100 or len + 2 > self.path.len) return self.fault(self.path[0..len], 206);
        self.path[len] = '*';
        self.path[len + 1] = 0;
        const folders = Win.FindFirstFileW(@ptrCast(&self.path), &data);
        if (folders == invalid) return;
        defer _ = Win.FindClose(folders);
        while (true) {
            const x = data.word();
            // A link leads out of the folder and is not followed.
            if (data.attributes & folder_bit != 0 and data.attributes & link_bit == 0 and !dots(x)) {
                if (len + x.len + 1 > self.path.len) {
                    self.fault(self.path[0..len], 206);
                } else {
                    @memcpy(self.path[len..][0..x.len], x);
                    self.path[len + x.len] = '\\';
                    self.folder(len + x.len + 1, depth + 1);
                }
            }
            if (Win.FindNextFileW(folders, &data) == 0) break;
        }
    }

    fn file(self: *Job, len: usize, data: *const Found) void {
        const x = data.word();
        self.found += 1;
        if (len + x.len + 1 > self.path.len) return self.fault(x, 206);
        @memcpy(self.path[len..][0..x.len], x);
        self.path[len + x.len] = 0;
        const path: [*:0]const u16 = @ptrCast(&self.path);
        if (self.force and data.attributes & read_only_bit != 0) _ = Win.SetFileAttributesW(path, 0x80);
        if (Win.DeleteFileW(path) == 0) self.fault(self.path[0 .. len + x.len], Win.GetLastError());
    }

    fn fault(self: *Job, path: []const u16, code: u32) void {
        self.refused = true;
        const start: usize = if (std.mem.startsWith(u16, path, std.unicode.utf8ToUtf16LeStringLiteral("\\\\?\\"))) 4 else 0;
        var b: [3 * path_max]u8 = undefined;
        var c: [40]u8 = undefined;
        say(&.{ text(path[start..], &b), "\r\n", switch (code) {
            5 => "Access is denied.",
            32 => "Another program uses the file.",
            123 => "This is no name of a file.",
            206 => "The name is too long.",
            else => std.fmt.bufPrint(&c, "Windows error {d}.", .{code}) catch unreachable,
        }, "\r\n" });
    }
};

fn dots(x: []const u16) bool {
    return x.len == 0 or (x[0] == '.' and (x.len == 1 or (x.len == 2 and x[1] == '.')));
}
fn text(x: []const u16, out: *[3 * path_max]u8) []const u8 {
    const n = std.unicode.utf16LeToUtf8(out, x) catch return "(a name that cannot be shown)";
    return out[0..n];
}
fn say(words: []const []const u8) void {
    const to = Win.GetStdHandle(@bitCast(@as(i32, -12)));
    for (words) |x| {
        var n: u32 = 0;
        _ = Win.WriteFile(to, x.ptr, @intCast(x.len), &n, null);
    }
}

const none: u32 = 0xFFFFFFFF;
const read_only_bit: u32 = 0x1;
const folder_bit: u32 = 0x10;
const link_bit: u32 = 0x400;
/// WIN32_FIND_DATAW.
const Found = extern struct {
    attributes: u32,
    times: [6]u32,
    size: [2]u32,
    reserved: [2]u32,
    long: [260]u16,
    short: [14]u16,

    fn word(self: *const Found) []const u16 {
        return self.long[0 .. std.mem.findScalar(u16, &self.long, 0) orelse self.long.len];
    }
};
comptime {
    if (@sizeOf(Found) != 592) @compileError("WIN32_FIND_DATAW");
}

const invalid: *anyopaque = @ptrFromInt(std.math.maxInt(usize));
const Win = struct {
    extern "kernel32" fn GetCommandLineW() callconv(.winapi) [*:0]const u16;
    extern "kernel32" fn GetFullPathNameW([*:0]const u16, u32, [*]u16, ?*anyopaque) callconv(.winapi) u32;
    extern "kernel32" fn GetFileAttributesW([*:0]const u16) callconv(.winapi) u32;
    extern "kernel32" fn SetFileAttributesW([*:0]const u16, u32) callconv(.winapi) c_int;
    extern "kernel32" fn FindFirstFileW([*:0]const u16, *Found) callconv(.winapi) *anyopaque;
    extern "kernel32" fn FindNextFileW(*anyopaque, *Found) callconv(.winapi) c_int;
    extern "kernel32" fn FindClose(*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn DeleteFileW([*:0]const u16) callconv(.winapi) c_int;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;
    extern "kernel32" fn GetStdHandle(u32) callconv(.winapi) *anyopaque;
    extern "kernel32" fn WriteFile(*anyopaque, [*]const u8, u32, *u32, ?*anyopaque) callconv(.winapi) c_int;
};

const testing = std.testing;

test "delete: words of a command line" {
    const line = std.unicode.utf8ToUtf16LeStringLiteral(" /q  a.txt,\"b c\"\\d.txt;e");
    var it: Words = .{ .line = line };
    var word: [path_max]u16 = undefined;
    var b: [3 * path_max]u8 = undefined;
    for ([_][]const u8{ "/q", "a.txt", "b c\\d.txt", "e" }) |want| try testing.expectEqualStrings(want, text(it.next(&word).?, &b));
    try testing.expect(it.next(&word) == null);
}

test "delete: names, folders and what is below" {
    if (mac) return error.SkipZigTest;
    const support = @import("test_support.sig");
    const sys = @import("studio_services").sys;
    var tmp: support.Temp = .{};
    try tmp.init();
    defer tmp.deinit();
    const s = struct {
        fn go(root: []const u8, comptime fmt: []const u8, code: u8) !void {
            var line: [2000]u8 = undefined;
            var wide: [2000]u16 = undefined;
            const got = try std.fmt.bufPrint(&line, fmt, .{root});
            try testing.expectEqual(code, run(wide[0..try std.unicode.utf8ToUtf16Le(&wide, got)]));
        }
        fn there(root: []const u8, name: []const u8) !bool {
            var path: [sys.path_max]u8 = undefined;
            return sys.exists(try sys.join(&path, root, name));
        }
    };
    const root = tmp.path();
    var path: [sys.path_max]u8 = undefined;
    try sys.makeDirs(try sys.join(&path, root, "in one"));
    for ([_][]const u8{ "a.txt", "b.txt", "c.csv", "in one\\d.txt", "in one\\e.csv" }) |name| try tmp.write(name, "x");
    try s.go(root, " \"{s}\\a.txt\"", 0);
    try testing.expect(!try s.there(root, "a.txt") and try s.there(root, "b.txt"));
    // No such file is said and is no failure, as with cmd's own.
    try s.go(root, " \"{s}\\a.txt\"", 0);
    try s.go(root, " /s /q \"{s}\\*.txt\"", 0);
    try testing.expect(!try s.there(root, "b.txt") and !try s.there(root, "in one\\d.txt") and try s.there(root, "in one\\e.csv"));
    // A folder: its files, not itself, and nothing of the folders in it.
    try s.go(root, " \"{s}\"", 0);
    try testing.expect(!try s.there(root, "c.csv") and try s.there(root, "in one\\e.csv"));
    try testing.expectEqual(1, run(std.unicode.utf8ToUtf16LeStringLiteral(" /q")));
}
