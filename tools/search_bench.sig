//! Measures the search in files of the studio's tools: how many files and
//! bytes, how long, and whether it got through.
//!
//!   search-bench FOLDER WORD [THREADS]
//!
//! Run it twice: the first time Windows reads the files from the disk. The
//! answer is printed as the model gets it.
const std = @import("std");
const tools = @import("studio_tools");

var files: tools.files.Files = .{};
var words: [3][1024]u8 = undefined;
var lens: [3]usize = @splat(0);

/// Windows gives one line: words by blanks, "one word" in quotes.
fn split(line: []const u16) usize {
    var n: usize = 0;
    var inside = false;
    var quoted = false;
    var skipped = false;
    for (line) |unit| {
        if (unit == 0) break;
        if (unit == '"') {
            quoted = !quoted;
            inside = true;
            continue;
        }
        if (!quoted and (unit == ' ' or unit == '\t')) {
            if (inside and !skipped) skipped = true else if (inside) n += 1;
            inside = false;
            if (n == words.len) return n;
            continue;
        }
        inside = true;
        // The first word is the program.
        if (!skipped) continue;
        const room = words[n][lens[n]..];
        if (room.len < 4) return 0;
        lens[n] += std.unicode.utf8Encode(unit, room) catch return 0;
    }
    return if (inside and skipped) n + 1 else n;
}

pub fn main(init: std.process.Init) void {
    const n = split(init.minimal.args.vector);
    if (n < 2) return std.debug.print("search-bench FOLDER WORD [THREADS]\n", .{});
    const folder = words[0][0..lens[0]];
    const threads = if (n > 2) std.fmt.parseInt(usize, words[2][0..lens[2]], 10) catch 0 else 0;
    files.shares.add(0, folder, false) catch |err| return std.debug.print("{s}: {s}\n", .{ folder, tools.paths.explain(err) });
    const got = files.searchWith(0, ".", words[1][0..lens[1]], "", .{ .threads = threads }) catch |err| return std.debug.print("{s}\n", .{tools.paths.explain(err)});
    const s = files.searched;
    std.debug.print("{s}\n---\n{d} files, {d} bytes, {d} ms, {d} threads, answer of {d} bytes, {s}\n", .{ got, s.files, s.bytes, s.ms, s.threads, got.len, if (s.complete) "got through" else "did not get through" });
}
