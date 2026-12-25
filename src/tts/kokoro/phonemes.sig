//! Phonemes as Kokoro numbers them: one byte each, the model's token itself.
//! Everything between the lexicon and the network handles these bytes, never
//! UTF-8.
const std = @import("std");

/// The code point of each token (config.json's "vocab"); 0 where there is none.
pub const SYMBOLS = symbols: {
    var all: [178]u21 = @splat(0);
    for ([_]struct { u8, u21 }{
        .{ 1, ';' },     .{ 2, ':' },      .{ 3, ',' },      .{ 4, '.' },      .{ 5, '!' },      .{ 6, '?' },
        .{ 9, 0x2014 },  .{ 10, 0x2026 },  .{ 11, '"' },     .{ 12, '(' },     .{ 13, ')' },     .{ 14, 0x201c },
        .{ 15, 0x201d }, .{ 16, 0x20 },    .{ 17, 0x303 },   .{ 18, 0x2a3 },   .{ 19, 0x2a5 },   .{ 20, 0x2a6 },
        .{ 21, 0x2a8 },  .{ 22, 0x1d5d },  .{ 23, 0xab67 },  .{ 24, 'A' },     .{ 25, 'I' },     .{ 31, 'O' },
        .{ 33, 'Q' },    .{ 35, 'S' },     .{ 36, 'T' },     .{ 39, 'W' },     .{ 41, 'Y' },     .{ 42, 0x1d4a },
        .{ 43, 'a' },    .{ 44, 'b' },     .{ 45, 'c' },     .{ 46, 'd' },     .{ 47, 'e' },     .{ 48, 'f' },
        .{ 50, 'h' },    .{ 51, 'i' },     .{ 52, 'j' },     .{ 53, 'k' },     .{ 54, 'l' },     .{ 55, 'm' },
        .{ 56, 'n' },    .{ 57, 'o' },     .{ 58, 'p' },     .{ 59, 'q' },     .{ 60, 'r' },     .{ 61, 's' },
        .{ 62, 't' },    .{ 63, 'u' },     .{ 64, 'v' },     .{ 65, 'w' },     .{ 66, 'x' },     .{ 67, 'y' },
        .{ 68, 'z' },    .{ 69, 0x251 },   .{ 70, 0x250 },   .{ 71, 0x252 },   .{ 72, 0xe6 },    .{ 75, 0x3b2 },
        .{ 76, 0x254 },  .{ 77, 0x255 },   .{ 78, 0xe7 },    .{ 80, 0x256 },   .{ 81, 0xf0 },    .{ 82, 0x2a4 },
        .{ 83, 0x259 },  .{ 85, 0x25a },   .{ 86, 0x25b },   .{ 87, 0x25c },   .{ 90, 0x25f },   .{ 92, 0x261 },
        .{ 99, 0x265 },  .{ 101, 0x268 },  .{ 102, 0x26a },  .{ 103, 0x29d },  .{ 110, 0x26f },  .{ 111, 0x270 },
        .{ 112, 0x14b }, .{ 113, 0x273 },  .{ 114, 0x272 },  .{ 115, 0x274 },  .{ 116, 0xf8 },   .{ 118, 0x278 },
        .{ 119, 0x3b8 }, .{ 120, 0x153 },  .{ 123, 0x279 },  .{ 125, 0x27e },  .{ 126, 0x27b },  .{ 128, 0x281 },
        .{ 129, 0x27d }, .{ 130, 0x282 },  .{ 131, 0x283 },  .{ 132, 0x288 },  .{ 133, 0x2a7 },  .{ 135, 0x28a },
        .{ 136, 0x28b }, .{ 138, 0x28c },  .{ 139, 0x263 },  .{ 140, 0x264 },  .{ 142, 0x3c7 },  .{ 143, 0x28e },
        .{ 147, 0x292 }, .{ 148, 0x294 },  .{ 156, 0x2c8 },  .{ 157, 0x2cc },  .{ 158, 0x2d0 },  .{ 162, 0x2b0 },
        .{ 164, 0x2b2 }, .{ 169, 0x2193 }, .{ 171, 0x2192 }, .{ 172, 0x2197 }, .{ 173, 0x2198 }, .{ 177, 0x1d7b },
    }) |pair| all[pair[0]] = pair[1];
    break :symbols all;
};

/// The token of a symbol; a compile error when there is none.
pub inline fn of(comptime symbol: u21) u8 {
    return comptime number(symbol) orelse unreachable;
}

pub fn number(symbol: u21) ?u8 {
    for (SYMBOLS, 0..) |s, i| if (s == symbol and s != 0) return @intCast(i);
    return null;
}

/// Tokens of a UTF-8 phoneme string. `out` may be `text`'s own memory.
/// Null for a symbol the model has no token for, or when `out` is full.
pub fn parse(text: []const u8, out: []u8) ?[]u8 {
    var at: usize = 0;
    var count: usize = 0;
    while (at < text.len) {
        const size = std.unicode.utf8ByteSequenceLength(text[at]) catch return null;
        if (size > text.len - at or count == out.len) return null;
        const symbol = std.unicode.utf8Decode(text[at..][0..size]) catch return null;
        at += size;
        out[count] = number(symbol) orelse return null;
        count += 1;
    }
    return out[0..count];
}

/// Tokens of a literal, at compile time.
pub inline fn literal(comptime text: []const u8) []const u8 {
    return comptime tokens: {
        @setEvalBranchQuota(100_000);
        var out: [text.len]u8 = undefined;
        const got = parse(text, &out) orelse unreachable;
        const kept = got[0..got.len].*;
        break :tokens &kept;
    };
}

/// UTF-8 of tokens, for logs and tests. Stops when `out` is full.
pub fn print(tokens: []const u8, out: []u8) []const u8 {
    var used: usize = 0;
    for (tokens) |token| {
        if (token >= SYMBOLS.len or SYMBOLS[token] == 0) continue;
        if (out.len - used < 4) break;
        used += std.unicode.utf8Encode(SYMBOLS[token], out[used..]) catch 0;
    }
    return out[0..used];
}
