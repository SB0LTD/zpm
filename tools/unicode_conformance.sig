//! Runs src/core/unicode/unicode.sig against the Unicode Character
//! Database's own test files: GraphemeBreakTest.txt and NormalizationTest.txt
//! (16.0.0, from https://www.unicode.org/Public/16.0.0/ucd/), in a directory
//! given as the argument. Prints each file's passes and failures; exits 1 on
//! any failure.
//!   sig build-exe -Municode=src/core/unicode/unicode.sig --dep unicode \
//!     -Mroot=tools/unicode_conformance.sig && ./unicode_conformance UCD-DIR
const std = @import("std");
const unicode = @import("unicode");

var file_buf: [4 << 20]u8 = undefined;

const linux = std.os.linux;

fn readFile(dir: []const u8, name: []const u8) ![]const u8 {
    var path: [1024]u8 = undefined;
    const len = (try std.fmt.bufPrint(path[0 .. path.len - 1], "{s}/{s}", .{ dir, name })).len;
    path[len] = 0;
    const full: [*:0]const u8 = path[0..len :0];
    const fd: isize = @bitCast(linux.open(full, .{ .ACCMODE = .RDONLY }, 0));
    if (fd < 0) return error.CannotOpen;
    defer _ = linux.close(@intCast(fd));
    var n: usize = 0;
    while (n < file_buf.len) {
        const r: isize = @bitCast(linux.read(@intCast(fd), file_buf[n..].ptr, file_buf.len - n));
        if (r < 0) return error.CannotRead;
        if (r == 0) break;
        n += @intCast(r);
    }
    return file_buf[0..n];
}

fn hexScalars(field: []const u8, out: []u8) usize {
    var len: usize = 0;
    var it = std.mem.tokenizeScalar(u8, field, ' ');
    var bytes: [4]u8 = undefined;
    while (it.next()) |h| {
        const cp: u21 = @intCast(std.fmt.parseInt(u32, h, 16) catch unreachable);
        const k = unicode.encode(cp, &bytes);
        @memcpy(out[len..][0..k], bytes[0..k]);
        len += k;
    }
    return len;
}

fn graphemes(dir: []const u8) !bool {
    const data = try readFile(dir, "GraphemeBreakTest.txt");
    var pass: usize = 0;
    var fail: usize = 0;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len], " \t\r");
        if (line.len == 0) continue;
        var text: [256]u8 = undefined;
        var len: usize = 0;
        var want: [64]usize = undefined;
        var nwant: usize = 0;
        var it = std.mem.tokenizeAny(u8, line, " \t");
        while (it.next()) |tok| {
            if (std.mem.eql(u8, tok, "\u{F7}")) {
                if (len > 0) {
                    want[nwant] = len;
                    nwant += 1;
                }
            } else if (std.mem.eql(u8, tok, "\u{D7}")) {
                continue;
            } else {
                len += hexScalars(tok, text[len..]);
            }
        }
        var ok = true;
        var at: usize = 0;
        var k: usize = 0;
        while (at < len) : (k += 1) {
            at = unicode.nextBoundary(text[0..len], at);
            if (k >= nwant or want[k] != at) {
                ok = false;
                break;
            }
        }
        if (ok and k != nwant) ok = false;
        if (ok) pass += 1 else {
            fail += 1;
            if (fail <= 10) std.debug.print("grapheme FAIL: {s}\n", .{line});
        }
    }
    std.debug.print("GraphemeBreakTest: {d} passed, {d} failed\n", .{ pass, fail });
    return fail == 0;
}

fn normalization(dir: []const u8) !bool {
    const data = try readFile(dir, "NormalizationTest.txt");
    var pass: usize = 0;
    var fail: usize = 0;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len], " \t\r");
        if (line.len == 0 or line[0] == '@') continue;
        var cols: [5][128]u8 = undefined;
        var lens: [5]usize = undefined;
        var fields = std.mem.splitScalar(u8, line, ';');
        for (0..5) |c| lens[c] = hexScalars(fields.next().?, &cols[c]);
        // NFC: c2 == toNFC(c1..c3), c4 == toNFC(c4, c5); NFD: c3 == toNFD(c1..c3), c5 == toNFD(c4, c5)
        const checks = [_]struct { src: usize, want: usize, form: unicode.Form }{
            .{ .src = 0, .want = 1, .form = .nfc }, .{ .src = 1, .want = 1, .form = .nfc }, .{ .src = 2, .want = 1, .form = .nfc },
            .{ .src = 3, .want = 3, .form = .nfc }, .{ .src = 4, .want = 3, .form = .nfc },
            .{ .src = 0, .want = 2, .form = .nfd }, .{ .src = 1, .want = 2, .form = .nfd }, .{ .src = 2, .want = 2, .form = .nfd },
            .{ .src = 3, .want = 4, .form = .nfd }, .{ .src = 4, .want = 4, .form = .nfd },
        };
        var ok = true;
        var out: [256]u8 = undefined;
        for (checks) |c| {
            const n = unicode.normalize(cols[c.src][0..lens[c.src]], c.form, &out) orelse 0;
            if (!std.mem.eql(u8, out[0..n], cols[c.want][0..lens[c.want]])) ok = false;
        }
        // canonical comparison: c1, c2, c3 equivalent; c4 == c5
        if (unicode.compareCanonical(cols[0][0..lens[0]], cols[2][0..lens[2]]) != .eq) ok = false;
        if (unicode.compareCanonical(cols[3][0..lens[3]], cols[4][0..lens[4]]) != .eq) ok = false;
        if (unicode.isNfc(cols[1][0..lens[1]]) != true) ok = false;
        if (ok) pass += 1 else {
            fail += 1;
            if (fail <= 10) std.debug.print("normalization FAIL: {s}\n", .{line});
        }
    }
    std.debug.print("NormalizationTest: {d} passed, {d} failed\n", .{ pass, fail });
    return fail == 0;
}

pub fn main(init: std.process.Init) void {
    const argv = init.minimal.args.vector;
    if (argv.len < 2) {
        std.debug.print("usage: unicode_conformance UCD-DIR\n", .{});
        linux.exit(2);
    }
    const dir = std.mem.span(argv[1]);
    const a = graphemes(dir) catch |e| {
        std.debug.print("GraphemeBreakTest.txt: {s}\n", .{@errorName(e)});
        linux.exit(2);
    };
    const b = normalization(dir) catch |e| {
        std.debug.print("NormalizationTest.txt: {s}\n", .{@errorName(e)});
        linux.exit(2);
    };
    linux.exit(if (a and b) 0 else 1);
}
