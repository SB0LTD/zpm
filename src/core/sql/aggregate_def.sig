//! User aggregates (round 2, routines lane): the pg_aggregate data of a
//! routine of kind 'a' (PostgreSQL's DefineAggregate / AggregateCreate).
//!
//! An aggregate is a pg_proc row like any routine (its arguments and
//! result type are the routine's); its pg_aggregate row is kept in the
//! routine's body as this fixed binary encoding, so aggregates take no
//! storage of their own and travel in the routine change records.
//!
//! Layout (little endian): 'A', version 1, aggkind, numdirectargs,
//! finalfunc_extra, mfinalfunc_extra, finalmodify, mfinalmodify, parallel,
//! then u32 transfn, finalfn, combinefn, serialfn, deserialfn, mtransfn,
//! minvtransfn, mfinalfn, sortop, transtype, mtranstype, i32 transtypmod,
//! transspace, mtransspace, then the initial values: a u16 length
//! (0xffff: NULL) and the text, INITCOND then MINITCOND.
const std = @import("std");

pub const Error = error{InvalidChangeRecord};

pub const no_value: u16 = 0xffff;

pub const Definition = struct {
    /// pg_aggregate.aggkind: 'n' normal, 'o' ordered-set, 'h'
    /// hypothetical-set.
    kind: u8 = 'n',
    /// aggnumdirectargs.
    direct: u8 = 0,
    final_extra: bool = false,
    mfinal_extra: bool = false,
    /// aggfinalmodify / aggmfinalmodify: 'r', 's' or 'w'.
    final_modify: u8 = 'r',
    mfinal_modify: u8 = 'r',
    /// proparallel: 's', 'r' or 'u'.
    parallel: u8 = 'u',
    transfn: u32 = 0,
    finalfn: u32 = 0,
    combinefn: u32 = 0,
    serialfn: u32 = 0,
    deserialfn: u32 = 0,
    mtransfn: u32 = 0,
    minvtransfn: u32 = 0,
    mfinalfn: u32 = 0,
    sortop: u32 = 0,
    transtype: u32 = 0,
    mtranstype: u32 = 0,
    transtypmod: i32 = -1,
    transspace: i32 = 0,
    mtransspace: i32 = 0,
    /// agginitval / aggminitval (null: SQL NULL).
    initval: ?[]const u8 = null,
    minitval: ?[]const u8 = null,
};

const header_bytes = 9 + 11 * 4 + 3 * 4;

/// The encoded size of `def`.
pub fn size(def: *const Definition) usize {
    var total: usize = header_bytes + 4;
    if (def.initval) |text| total += text.len;
    if (def.minitval) |text| total += text.len;
    return total;
}

/// Encodes `def` into `out`; null when it does not fit.
pub fn encode(def: *const Definition, out: []u8) ?usize {
    if (size(def) > out.len) return null;
    if (def.initval) |text| if (text.len >= no_value) return null;
    if (def.minitval) |text| if (text.len >= no_value) return null;
    var at: usize = 0;
    const bytes = [_]u8{ 'A', 1, def.kind, def.direct, @intFromBool(def.final_extra), @intFromBool(def.mfinal_extra), def.final_modify, def.mfinal_modify, def.parallel };
    @memcpy(out[0..bytes.len], &bytes);
    at = bytes.len;
    const words = [_]u32{ def.transfn, def.finalfn, def.combinefn, def.serialfn, def.deserialfn, def.mtransfn, def.minvtransfn, def.mfinalfn, def.sortop, def.transtype, def.mtranstype };
    for (words) |word| {
        std.mem.writeInt(u32, out[at..][0..4], word, .little);
        at += 4;
    }
    for ([_]i32{ def.transtypmod, def.transspace, def.mtransspace }) |word| {
        std.mem.writeInt(i32, out[at..][0..4], word, .little);
        at += 4;
    }
    for ([_]?[]const u8{ def.initval, def.minitval }) |value| {
        if (value) |text| {
            std.mem.writeInt(u16, out[at..][0..2], @intCast(text.len), .little);
            at += 2;
            @memcpy(out[at..][0..text.len], text);
            at += text.len;
        } else {
            std.mem.writeInt(u16, out[at..][0..2], no_value, .little);
            at += 2;
        }
    }
    return at;
}

fn modifyValid(mode: u8) bool {
    return mode == 'r' or mode == 's' or mode == 'w';
}

/// Decodes and validates an encoded definition (its texts borrow `bytes`).
pub fn decode(bytes: []const u8) Error!Definition {
    if (bytes.len < header_bytes + 4 or bytes[0] != 'A' or bytes[1] != 1) return error.InvalidChangeRecord;
    var def: Definition = .{
        .kind = bytes[2],
        .direct = bytes[3],
        .final_extra = bytes[4] == 1,
        .mfinal_extra = bytes[5] == 1,
        .final_modify = bytes[6],
        .mfinal_modify = bytes[7],
        .parallel = bytes[8],
    };
    if (def.kind != 'n' and def.kind != 'o' and def.kind != 'h') return error.InvalidChangeRecord;
    if (bytes[4] > 1 or bytes[5] > 1 or !modifyValid(def.final_modify) or !modifyValid(def.mfinal_modify)) return error.InvalidChangeRecord;
    if (def.parallel != 's' and def.parallel != 'r' and def.parallel != 'u') return error.InvalidChangeRecord;
    if (def.kind == 'n' and def.direct != 0) return error.InvalidChangeRecord;
    var at: usize = 9;
    var words: [11]u32 = undefined;
    for (&words) |*word| {
        word.* = std.mem.readInt(u32, bytes[at..][0..4], .little);
        at += 4;
    }
    def.transfn = words[0];
    def.finalfn = words[1];
    def.combinefn = words[2];
    def.serialfn = words[3];
    def.deserialfn = words[4];
    def.mtransfn = words[5];
    def.minvtransfn = words[6];
    def.mfinalfn = words[7];
    def.sortop = words[8];
    def.transtype = words[9];
    def.mtranstype = words[10];
    def.transtypmod = std.mem.readInt(i32, bytes[at..][0..4], .little);
    def.transspace = std.mem.readInt(i32, bytes[at + 4 ..][0..4], .little);
    def.mtransspace = std.mem.readInt(i32, bytes[at + 8 ..][0..4], .little);
    at += 12;
    if (def.transfn == 0 or def.transtype == 0) return error.InvalidChangeRecord;
    // The moving-aggregate functions come together (PostgreSQL's checks).
    if ((def.mtransfn == 0) != (def.mtranstype == 0) or (def.mtransfn == 0) != (def.minvtransfn == 0)) return error.InvalidChangeRecord;
    if ((def.serialfn == 0) != (def.deserialfn == 0)) return error.InvalidChangeRecord;
    for (0..2) |index| {
        if (at + 2 > bytes.len) return error.InvalidChangeRecord;
        const length = std.mem.readInt(u16, bytes[at..][0..2], .little);
        at += 2;
        var value: ?[]const u8 = null;
        if (length != no_value) {
            if (at + length > bytes.len) return error.InvalidChangeRecord;
            value = bytes[at..][0..length];
            at += length;
        }
        if (index == 0) def.initval = value else def.minitval = value;
    }
    if (at != bytes.len) return error.InvalidChangeRecord;
    return def;
}

test "aggregate definitions round-trip" {
    var buffer: [256]u8 = undefined;
    const def: Definition = .{ .transfn = 177, .transtype = 23, .initval = "0", .parallel = 's', .finalfn = 1964 };
    const length = encode(&def, &buffer).?;
    const back = try decode(buffer[0..length]);
    try std.testing.expectEqual(@as(u32, 177), back.transfn);
    try std.testing.expectEqualStrings("0", back.initval.?);
    try std.testing.expect(back.minitval == null);
    try std.testing.expectEqual(@as(u8, 's'), back.parallel);
    try std.testing.expectError(error.InvalidChangeRecord, decode(buffer[0 .. length - 1]));
}
