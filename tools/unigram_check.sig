//! Our pieces beside those of the SentencePiece library:
//!
//!   unigram_check MODEL.model PIECES.bin
//!
//! PIECES.bin holds for each text its length, its bytes, the count of its
//! pieces and the pieces, all numbers of 32 bits.
const std = @import("std");
const unigram = @import("unigram");
const process = @import("sig_process");

const Static = struct {
    var argv: [1 << 10]u8 = undefined;
    var model: [8 << 20]u8 = undefined;
    var texts: [8 << 20]u8 = undefined;
    var tokenizer: unigram.Tokenizer = undefined;
    var work: unigram.Workspace = undefined;
    var out: [4096]u32 = undefined;
};

pub fn main(init: std.process.Init) !u8 {
    var arguments = process.Argv_Iterator.init(init.minimal.args.vector, &Static.argv);
    _ = try arguments.next();
    const cwd = std.Io.Dir.cwd();
    try Static.tokenizer.init(try cwd.readFile(init.io, (try arguments.next()) orelse return error.MissingFile, &Static.model));
    var rest: []const u8 = try cwd.readFile(init.io, (try arguments.next()) orelse return error.MissingFile, &Static.texts);
    var all: u32 = 0;
    var good: u32 = 0;
    while (rest.len != 0) : (all += 1) {
        const len = std.mem.readInt(u32, rest[0..4], .little);
        const text = rest[4..][0..len];
        const count = std.mem.readInt(u32, rest[4 + len ..][0..4], .little);
        const want = rest[8 + len ..][0 .. count * 4];
        rest = rest[8 + len + count * 4 ..];
        const got = Static.tokenizer.encode(&Static.work, text, &Static.out);
        if (std.mem.eql(u8, std.mem.sliceAsBytes(Static.out[0..got.count]), want)) good += 1 else if (all - good <= 6) {
            std.debug.print("other: {s}\n  ours {any}\n  want", .{ text[0..@min(len, 80)], Static.out[0..@min(got.count, 16)] });
            for (0..@min(count, 16)) |i| std.debug.print(" {d}", .{std.mem.readInt(u32, want[i * 4 ..][0..4], .little)});
            std.debug.print("\n", .{});
        }
    }
    std.debug.print("{d} of {d} texts the same\n", .{ good, all });
    return @intFromBool(all == 0 or good != all);
}
