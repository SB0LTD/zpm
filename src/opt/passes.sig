//! Names for the passes of `optimize`, so that somebody who looks for a mistake can leave one out.

const std = @import("std");

pub const Pass = enum(u5) {
    rotate,
    thread,
    @"if",
    counters,
    combine,
    dse,
    hoist,
    halves,
    shape,
    vector,
    /// Within `vector`: loops that go by pointers.
    pointers,
    dot,
    slp,
    carry,
    fuse,
    tails,
    reduce,
};

pub const Off = struct {
    bits: u32 = 0,

    pub fn has(o: Off, p: Pass) bool {
        return (o.bits >> @backingInt(p)) & 1 != 0;
    }
};

/// "slp,dse": the passes to leave out; "all": every one that has a name. null: a name nobody has.
pub fn parse(text: []const u8) ?Off {
    var off: Off = .{};
    var it = std.mem.tokenizeAny(u8, text, ", ");
    while (it.next()) |name| {
        if (std.mem.eql(u8, name, "all")) {
            off.bits = ~@as(u32, 0);
            continue;
        }
        const p = std.meta.stringToEnum(Pass, name) orelse return null;
        off.bits |= @as(u32, 1) << @backingInt(p);
    }
    return off;
}

test "passes by name" {
    try std.testing.expectEqual(@as(u32, 0), parse("").?.bits);
    const x = parse("slp,if").?;
    try std.testing.expect(x.has(.slp) and x.has(.@"if") and !x.has(.dse));
    try std.testing.expect(parse("slp,nothing") == null);
    try std.testing.expect(parse("all").?.has(.fuse));
}
