//! The interpreter against byte code written by hand. The expected values
//! are the ACPI specification's (chapter 19 for what each operator does and
//! the conversion rules, 5.3 for the search for names).

const std = @import("std");
const aml = @import("aml.sig");
const fake = @import("fake.sig");
const t = std.testing;
const word = fake.word;
const dword = fake.dword;

var nodes: [512]aml.Node = undefined;
var buckets: [256]u32 = undefined;
var heap: [32768]u8 align(16) = undefined;
var slots: [40 * aml.SLOTS_PER_CALL]aml.Value = undefined;

/// Regions that remember each access: space, address, width and value.
const World = struct {
    now: u64 = 0,
    slept: u64 = 0,
    ram: [4096]u8 = @splat(0),
    trail: [64]struct { write: bool, space: aml.Space, at: u64, bits: u8, value: u64 } = undefined,
    n: usize = 0,
    locks: u32 = 0,
    held: bool = false,
    told: [8]struct { node: aml.Id, value: u32 } = undefined,
    told_n: usize = 0,
    extra: []const u8 = &.{},

    fn me(ctx: *anyopaque) *World {
        return @ptrCast(@alignCast(ctx));
    }
    fn read(ctx: *anyopaque, space: aml.Space, at: u64, bits: u8) aml.Error!u64 {
        const w = me(ctx);
        if (space == .cmos) return error.Refused;
        if (at + bits / 8 > w.ram.len) return error.Io;
        var v: u64 = 0;
        for (0..bits / 8) |i| v |= @as(u64, w.ram[@intCast(at + i)]) << @intCast(8 * i);
        w.note(false, space, at, bits, v);
        return v;
    }
    fn write(ctx: *anyopaque, space: aml.Space, at: u64, bits: u8, v: u64) aml.Error!void {
        const w = me(ctx);
        if (at + bits / 8 > w.ram.len) return error.Io;
        for (0..bits / 8) |i| w.ram[@intCast(at + i)] = @truncate(v >> @intCast(8 * i));
        w.note(true, space, at, bits, v);
    }
    fn note(w: *World, wr: bool, space: aml.Space, at: u64, bits: u8, v: u64) void {
        if (w.n == w.trail.len) w.n = 0;
        w.trail[w.n] = .{ .write = wr, .space = space, .at = at, .bits = bits, .value = v };
        w.n += 1;
    }
    fn clock(ctx: *anyopaque) u64 {
        me(ctx).now += 1;
        return me(ctx).now;
    }
    fn sleep(ctx: *anyopaque, us: u64) void {
        me(ctx).now += us;
        me(ctx).slept += us;
    }
    fn notify(ctx: *anyopaque, node: aml.Id, v: u32) void {
        const w = me(ctx);
        w.told[w.told_n] = .{ .node = node, .value = v };
        w.told_n += 1;
    }
    fn lock(ctx: *anyopaque, take: bool) bool {
        const w = me(ctx);
        std.debug.assert(take != w.held);
        w.held = take;
        if (take) w.locks += 1;
        return true;
    }
    fn table(ctx: *anyopaque, at: u64) ?[]const u8 {
        return if (at == 0x800) me(ctx).extra else null;
    }
};

var world: World = undefined;
var vm: aml.Vm = undefined;
/// Tables stay where they were loaded from.
var tables: [4]fake.Asm = undefined;

fn boot(parts: anytype) !void {
    try bootRevision(2, parts);
}

fn bootRevision(revision: u8, parts: anytype) !void {
    world = .{};
    vm = try aml.Vm.init(.{ .nodes = &nodes, .buckets = &buckets, .heap = &heap, .slots = &slots }, .{
        .ctx = &world,
        .read = World.read,
        .write = World.write,
        .now = World.clock,
        .sleep = World.sleep,
        .notify = World.notify,
        .global_lock = World.lock,
        .table = World.table,
    });
    tables[0] = fake.Asm.begin("DSDT", revision);
    tables[0].put(parts);
    try vm.load(tables[0].table());
}

/// `Method (TEST) { Return (expression) }` after some declarations.
fn eval(before: anytype, expression: anytype) !aml.Value {
    var a = fake.Asm{};
    a.put(before);
    const m = a.method("TEST", 0);
    a.put(.{0xa4});
    a.put(expression);
    a.end(m);
    try boot(.{a.buf[0..a.n]});
    return vm.call(vm.find("\\TEST").?, &.{});
}

fn evalInt(before: anytype, expression: anytype) !u64 {
    return vm.toInt(try eval(before, expression));
}

fn expectInt(want: u64, expression: anytype) !void {
    const v = try eval(.{}, expression);
    try t.expectEqual(aml.Value.Kind.int, v.kind);
    try t.expectEqual(want, try vm.toInt(v));
}

fn expectBytes(kind: aml.Value.Kind, want: []const u8, expression: anytype) !void {
    const v = try eval(.{}, expression);
    try t.expectEqual(kind, v.kind);
    try t.expectEqualSlices(u8, want, vm.bytes(v));
}

const ONES = std.math.maxInt(u64);
fn str(comptime s: []const u8) []const u8 {
    return "\x0d" ++ s ++ "\x00";
}
fn buf(comptime b: []const u8) []const u8 {
    return &[_]u8{ 0x11, b.len + 3, 0x0a, b.len } ++ b;
}

test "arithmetic and logic" {
    try expectInt(0, .{0x00});
    try expectInt(1, .{0x01});
    try expectInt(ONES, .{0xff});
    try expectInt(0x1234, .{&word(0x1234)});
    try expectInt(0x89abcdef, .{&dword(0x89abcdef)});
    try expectInt(0x1122334455667788, .{ 0x0e, "\x88\x77\x66\x55\x44\x33\x22\x11" });
    try expectInt(5, .{ 0x72, 0x0a, 2, 0x0a, 3, 0 });
    try expectInt(0, .{ 0x72, 0xff, 0x01, 0 }); // wraps
    try expectInt(ONES, .{ 0x74, 0x00, 0x01, 0 });
    try expectInt(42, .{ 0x77, 0x0a, 6, 0x0a, 7, 0 });
    try expectInt(0x100, .{ 0x79, 0x01, 0x0a, 8, 0 });
    try expectInt(0, .{ 0x79, 0x01, 0x0a, 64, 0 }); // all shifted out
    try expectInt(0x0f, .{ 0x7a, 0x0a, 0xf0, 0x0a, 4, 0 });
    try expectInt(0x30, .{ 0x7b, 0x0a, 0xf0, 0x0a, 0x33, 0 });
    try expectInt(~@as(u64, 0x30), .{ 0x7c, 0x0a, 0xf0, 0x0a, 0x33, 0 });
    try expectInt(0xf3, .{ 0x7d, 0x0a, 0xf0, 0x0a, 0x33, 0 });
    try expectInt(~@as(u64, 0xf3), .{ 0x7e, 0x0a, 0xf0, 0x0a, 0x33, 0 });
    try expectInt(0xc3, .{ 0x7f, 0x0a, 0xf0, 0x0a, 0x33, 0 });
    try expectInt(3, .{ 0x85, 0x0a, 13, 0x0a, 5, 0 });
    try expectInt(2, .{ 0x78, 0x0a, 13, 0x0a, 5, 0, 0 });
    // (the remainder, through a local: 3 * 16 + 2)
    var a = fake.Asm{};
    const m = a.method("TEST", 0);
    a.put(.{ 0x78, 0x0a, 13, 0x0a, 5, 0x60, 0x61, 0xa4, 0x72, 0x77, 0x60, 0x0a, 16, 0, 0x61, 0 });
    a.end(m);
    try boot(.{a.buf[0..a.n]});
    try t.expectEqual(@as(u64, 0x32), try vm.callInt(vm.find("TEST").?, &.{}));
    try expectInt(~@as(u64, 5), .{ 0x80, 0x0a, 5, 0 });
    // The highest and lowest set bit, counted from 1; 0 for none.
    try expectInt(8, .{ 0x81, 0x0a, 0x90, 0 });
    try expectInt(5, .{ 0x82, 0x0a, 0x90, 0 });
    try expectInt(0, .{ 0x81, 0x00, 0 });
    try expectInt(0, .{ 0x82, 0x00, 0 });
    try expectInt(1234, .{ 0x5b, 0x28, &word(0x1234), 0 }); // FromBCD
    try expectInt(0x1234, .{ 0x5b, 0x29, &word(1234), 0 }); // ToBCD
    // True is all ones.
    try expectInt(ONES, .{ 0x90, 0x0a, 2, 0x0a, 4 });
    try expectInt(0, .{ 0x90, 0x0a, 2, 0x00 });
    try expectInt(ONES, .{ 0x91, 0x00, 0x0a, 4 });
    try expectInt(0, .{ 0x92, 0x0a, 7 });
    try expectInt(ONES, .{ 0x93, 0x0a, 7, 0x0a, 7 });
    try expectInt(ONES, .{ 0x94, 0x0a, 8, 0x0a, 7 });
    try expectInt(0, .{ 0x95, 0x0a, 8, 0x0a, 7 });
    try expectInt(ONES, .{ 0x92, 0x95, 0x0a, 8, 0x0a, 7 }); // >=
}

test "a DSDT of revision 1 has 32-bit integers" {
    var a = fake.Asm{};
    const m = a.method("TEST", 0);
    a.put(.{ 0xa4, 0x72, 0xff, 0x0a, 3, 0 });
    a.end(m);
    try bootRevision(1, .{a.buf[0..a.n]});
    try t.expectEqual(@as(u64, 2), try vm.callInt(vm.find("\\TEST").?, &.{}));
}

test "strings, buffers and conversions" {
    try expectBytes(.str, "abc", .{str("abc")});
    try expectInt(ONES, .{ 0x93, str("abc"), str("abc") });
    try expectInt(ONES, .{ 0x95, str("abc"), str("abd") });
    try expectInt(ONES, .{ 0x94, str("abcd"), str("abc") });
    try expectBytes(.buf, "\x01\x02\x00\x00", .{ 0x11, 5, 0x0a, 4, 1, 2 }); // the rest zero
    try expectBytes(.str, "abcd", .{ 0x73, str("ab"), str("cd"), 0 });
    try expectBytes(.str, "ab000000000000001F", .{ 0x73, str("ab"), 0x0a, 0x1f, 0 });
    try expectBytes(.buf, "\x01\x02\x03", .{ 0x73, buf("\x01"), buf("\x02\x03"), 0 });
    try expectBytes(.buf, "\x01" ++ "\x00" ** 7 ++ "\x02" ++ "\x00" ** 7, .{ 0x73, 0x01, 0x0a, 2, 0 });
    try expectInt(3, .{ 0x74, 0x0a, 5, buf("\x02\x00"), 0 });
    try expectInt(0x22, .{ 0x99, str("0x22"), 0 }); // ToInteger
    try expectInt(22, .{ 0x99, str("22"), 0 });
    try expectInt(0x0201, .{ 0x99, buf("\x01\x02"), 0 });
    try expectBytes(.str, "31", .{ 0x97, 0x0a, 31, 0 });
    try expectBytes(.str, "1,10,255", .{ 0x97, buf("\x01\x0a\xff"), 0 });
    try expectBytes(.str, "0x01,0x0A", .{ 0x98, buf("\x01\x0a"), 0 });
    try expectBytes(.buf, "ab\x00", .{ 0x96, str("ab"), 0 });
    try expectBytes(.str, "ab", .{ 0x9c, buf("ab\x00cd"), 0xff, 0 });
    try expectBytes(.str, "abc", .{ 0x9c, buf("abcde"), 0x0a, 3, 0 });
    try expectBytes(.str, "bcd", .{ 0x9e, str("abcde"), 0x01, 0x0a, 3, 0 }); // Mid
    try expectBytes(.buf, "\x03", .{ 0x9e, buf("\x01\x02\x03"), 0x0a, 2, 0x0a, 9, 0 });
    try expectBytes(.str, "", .{ 0x9e, str("abc"), 0x0a, 9, 0x01, 0 });
    // Two resource templates: one end tag stays.
    try expectBytes(.buf, "\x22\x10\x00\x23\x01\x00\x01\x79\x00", .{ 0x84, buf("\x22\x10\x00\x79\x00"), buf("\x23\x01\x00\x01\x79\x00"), 0 });
}

test "packages, Index, DerefOf, Match and SizeOf" {
    // Five elements, three given, the rest without a value.
    const pkg = "\x08PKG_\x12\x0a\x05\x0a\x05\x0a\x09" ++ "\x0dhi\x00";
    try t.expectEqual(@as(u64, 5), try evalInt(.{pkg}, .{ 0x87, "PKG_" }));
    try t.expectEqual(@as(u64, 9), try evalInt(.{pkg}, .{ 0x83, 0x88, "PKG_", 0x01, 0 }));
    try t.expectEqualSlices(u8, "hi", vm.bytes(try eval(.{pkg}, .{ 0x83, 0x88, "PKG_", 0x0a, 2, 0 })));
    try t.expectError(error.Range, eval(.{pkg}, .{ 0x83, 0x88, "PKG_", 0x0a, 5, 0 }));

    // Match: equal to 9; over 5 and not under 9; none.
    const nums = "\x08PKG_\x12\x08\x03\x0a\x05\x0a\x09\x0a\x0c";
    try t.expectEqual(@as(u64, 1), try evalInt(.{nums}, .{ 0x89, "PKG_", 1, 0x0a, 9, 0, 0, 0 }));
    try t.expectEqual(@as(u64, 2), try evalInt(.{nums}, .{ 0x89, "PKG_", 5, 0x0a, 5, 5, 0x0a, 9, 0 }));
    try t.expectEqual(@as(u64, ONES), try evalInt(.{nums}, .{ 0x89, "PKG_", 1, 0x0a, 77, 0, 0, 0 }));

    // A store through an index changes the named package; the copy of it in
    // a local stays.
    var a = fake.Asm{};
    a.put(.{nums});
    const m = a.method("TEST", 0);
    a.put(.{ 0x70, "PKG_", 0x60 });
    a.put(.{ 0x70, 0x0a, 0x63, 0x88, "PKG_", 0x00, 0 });
    a.put(.{ 0xa4, 0x72, 0x77, 0x83, 0x88, "PKG_", 0x00, 0, &word(0x100), 0, 0x83, 0x88, 0x60, 0x00, 0, 0 });
    a.end(m);
    try boot(.{a.buf[0..a.n]});
    try t.expectEqual(@as(u64, 0x6305), try vm.callInt(vm.find("\\TEST").?, &.{}));
    // A byte of a buffer.
    try t.expectEqual(@as(u64, 0x33), try evalInt(.{ "\x08BUF_", buf("\x11\x22\x33") }, .{ 0x83, 0x88, "BUF_", 0x0a, 2, 0 }));
}

test "ObjectType and CondRefOf" {
    const names = .{ "\x08INT_\x01", "\x08STR_\x0dA\x00", "\x08BUF_\x11\x03\x0a\x01", "\x08PKG_\x12\x02\x00", "\x5b\x01MTX_\x00", "\x5b\x02EVT_", "\x5b\x82\x05DEV_", "\x5b\x80REG_\x00\x00\x0a\x10", "\x5b\x81\x0bREG_\x01FLD_\x08", "\x14\x06MET_\x00" };
    // (the specification's table of ObjectType's values, 1 to 10)
    inline for (.{ "INT_", "STR_", "BUF_", "PKG_", "FLD_", "DEV_", "EVT_", "MET_", "MTX_", "REG_" }, 1..) |n, want| {
        try t.expectEqual(@as(u64, want), try evalInt(names, .{ 0x8e, n }));
    }
    try t.expectEqual(@as(u64, ONES), try evalInt(names, .{ 0x5b, 0x12, "INT_", 0 }));
    try t.expectEqual(@as(u64, 0), try evalInt(names, .{ 0x5b, 0x12, "NONE", 0 }));
}

test "control flow, arguments, references, recursion, and what never ends" {
    var a = fake.Asm{};
    // SUM (n): the odd numbers up to n, with Continue and Break.
    var m = a.method("SUM_", 1);
    a.put(.{ 0x70, 0x00, 0x60, 0x70, 0x00, 0x61 });
    const w = a.open(&.{0xa2});
    a.put(.{ 0x01, 0x75, 0x60 }); // While (One) { Local0++
    var i = a.open(&.{0xa0});
    a.put(.{ 0x94, 0x60, 0x68, 0xa5 }); // If (Local0 > Arg0) Break
    a.end(i);
    i = a.open(&.{0xa0});
    a.put(.{ 0x92, 0x7b, 0x60, 0x01, 0, 0x9f }); // If (!(Local0 & 1)) Continue
    a.end(i);
    a.put(.{ 0x72, 0x61, 0x60, 0x61 });
    a.end(w);
    a.put(.{ 0xa4, 0x61 });
    a.end(m);
    // FACT (n): If (n < 2) 1 Else n * FACT (n - 1)
    m = a.method("FACT", 1);
    i = a.open(&.{0xa0});
    a.put(.{ 0x95, 0x68, 0x0a, 2, 0xa4, 0x01 });
    a.end(i);
    i = a.open(&.{0xa1});
    a.put(.{ 0xa4, 0x77, 0x68, "FACT", 0x74, 0x68, 0x01, 0, 0 });
    a.end(i);
    a.end(m);
    // SETA (reference): writes through what RefOf gave.
    m = a.method("SETA", 1);
    a.put(.{ 0x70, 0x0a, 0x55, 0x68 });
    a.end(m);
    m = a.method("REFS", 0);
    a.put(.{ 0x70, 0x00, 0x60, "SETA", 0x71, 0x60, 0xa4, 0x60 });
    a.end(m);
    // Without a reference the caller's value stays.
    m = a.method("VALS", 0);
    a.put(.{ 0x70, 0x01, 0x60, "SETA", 0x60, 0xa4, 0x60 });
    a.end(m);
    m = a.method("HANG", 0);
    a.put(.{ 0xa2, 0x02, 0x01 }); // While (One) {}
    a.end(m);
    m = a.method("DEEP", 0);
    a.put(.{ 0xa4, "DEEP" });
    a.end(m);
    m = a.method("WAIT", 0);
    a.put(.{ 0xa2, 0x07, 0x01, 0x5b, 0x22, &word(1000) }); // Sleep (1000), for ever
    a.end(m);
    try boot(.{a.buf[0..a.n]});
    try t.expectEqual(@as(u64, 1 + 3 + 5 + 7 + 9), try vm.callInt(vm.find("SUM_").?, &.{.integer(10)}));
    try t.expectEqual(@as(u64, 120), try vm.callInt(vm.find("FACT").?, &.{.integer(5)}));
    try t.expectEqual(@as(u64, 0x55), try vm.callInt(vm.find("REFS").?, &.{}));
    try t.expectEqual(@as(u64, 1), try vm.callInt(vm.find("VALS").?, &.{}));
    // What cannot end is ended, and the interpreter goes on.
    try t.expectError(error.Steps, vm.call(vm.find("HANG").?, &.{}));
    try t.expectError(error.Depth, vm.call(vm.find("DEEP").?, &.{}));
    const from = world.now;
    try t.expectError(error.Timeout, vm.call(vm.find("WAIT").?, &.{}));
    try t.expect(world.now - from < 15_000_000);
    try t.expectEqual(@as(u64, 6), try vm.callInt(vm.find("FACT").?, &.{.integer(3)}));
}

test "names made in a method end with it" {
    // (Switch, as compilers write it, makes one)
    var a = fake.Asm{};
    const m = a.method("TEST", 1);
    a.put(.{ 0x08, "_T_0", 0x00, 0x5b, 0x01, "MTXL", 0x00, 0x70, 0x68, "_T_0" });
    const i = a.open(&.{0xa0});
    a.put(.{ 0x93, "_T_0", 0x0a, 4, 0xa4, 0x0a, 44 });
    a.end(i);
    a.put(.{ 0xa4, "_T_0" });
    a.end(m);
    try boot(.{a.buf[0..a.n]});
    const before = vm.count;
    for (0..2000) |_| {
        try t.expectEqual(@as(u64, 44), try vm.callInt(vm.find("TEST").?, &.{.integer(4)}));
        try t.expectEqual(@as(u64, 3), try vm.callInt(vm.find("TEST").?, &.{.integer(3)}));
    }
    try t.expectEqual(before, vm.count);
}

test "names are searched upwards, a path with more than one segment is not" {
    var a = fake.Asm{};
    a.put(.{"\x08OUTR\x0a\x07"});
    const s = a.open(&.{0x10}); // Scope (\_SB)
    a.put(.{"\\_SB_"});
    const d = a.open(&.{ 0x5b, 0x82 });
    a.put(.{ "DEV0", "\x08INNR\x0a\x08" });
    inline for (.{
        .{ "UP__", "OUTR" },
        .{ "PRNT", "^^^OUTR" },
        .{ "MULT", "\\\x2f\x03_SB_DEV0INNR" },
        .{ "MISS", "\x2eDEV0OUTR" },
    }) |x| {
        const m = a.method(x[0], 0);
        a.put(.{ 0xa4, x[1] });
        a.end(m);
    }
    a.end(d);
    a.end(s);
    try boot(.{a.buf[0..a.n]});
    try t.expectEqual(@as(u64, 7), try vm.callInt(vm.find("\\_SB.DEV0.UP__").?, &.{}));
    try t.expectEqual(@as(u64, 7), try vm.callInt(vm.find("\\_SB.DEV0.PRNT").?, &.{}));
    try t.expectEqual(@as(u64, 8), try vm.callInt(vm.find("\\_SB.DEV0.MULT").?, &.{}));
    try t.expectError(error.NotFound, vm.call(vm.find("\\_SB.DEV0.MISS").?, &.{}));
    var b: [32]u8 = undefined;
    try t.expectEqualStrings("\\_SB.DEV0.INNR", vm.pathText(vm.find("\\_SB.DEV0.INNR").?, &b));
}

/// Region (SystemIO, 0x100, 0x20) with a field list, and TEST.
fn fields(flags: u8, list: anytype, before: anytype, body: anytype) !u64 {
    var a = fake.Asm{};
    a.put(.{ "\x5b\x80REG_\x01", &word(0x100), 0x0a, 0x20 });
    const f = a.open(&.{ 0x5b, 0x81 });
    a.put(.{ "REG_", flags });
    inline for (list) |u| if (u[0].len == 0) a.gap(u[1]) else a.unit(u[0], u[1]);
    a.end(f);
    a.put(before);
    const m = a.method("TEST", 0);
    a.put(body);
    a.end(m);
    try boot(.{a.buf[0..a.n]});
    for (0..0x40) |i| world.ram[0x100 + i] = @truncate(0x10 + i);
    return vm.callInt(vm.find("TEST").?, &.{});
}

test "field units: widths, straddling, update rules, the lock" {
    const list = .{ .{ "AAA_", 8 }, .{ "NIB0", 4 }, .{ "MID_", 8 }, .{ "NIB1", 4 }, .{ "WRD_", 16 }, .{ "", 8 }, .{ "LNG_", 32 } };
    // ByteAcc, Preserve, over 10 11 12 13 14 15 16 17 18 19
    try t.expectEqual(@as(u64, 0x10), try fields(0x01, list, .{}, .{ 0xa4, "AAA_" }));
    try t.expectEqual(@as(usize, 1), world.n);
    try t.expectEqual(@as(u8, 8), world.trail[0].bits);
    try t.expectEqual(aml.Space.io, world.trail[0].space);
    try t.expectEqual(@as(u64, 0x21), try fields(0x01, list, .{}, .{ 0xa4, "MID_" }));
    try t.expectEqual(@as(usize, 2), world.n);
    try t.expectEqual(@as(u64, 0x1413), try fields(0x01, list, .{}, .{ 0xa4, "WRD_" }));
    try t.expectEqual(@as(u64, 0x19181716), try fields(0x01, list, .{}, .{ 0xa4, "LNG_" }));
    // Preserve reads first and keeps the neighbours.
    _ = try fields(0x01, list, .{}, .{ 0x70, 0x0a, 0xab, "MID_", 0xa4, 0x00 });
    try t.expectEqualSlices(u8, "\x10\xb1\x1a\x13", world.ram[0x100..0x104]);
    // WriteAsOnes and WriteAsZeros do not read.
    _ = try fields(0x21, list, .{}, .{ 0x70, 0x00, "NIB0", 0xa4, 0x00 });
    try t.expectEqual(@as(usize, 1), world.n);
    try t.expectEqual(@as(u8, 0xf0), world.ram[0x101]);
    _ = try fields(0x41, list, .{}, .{ 0x70, 0x0a, 5, "NIB0", 0xa4, 0x00 });
    try t.expectEqual(@as(u8, 0x05), world.ram[0x101]);
    // WordAcc and DWordAcc use their own widths, aligned.
    try t.expectEqual(@as(u64, 0x21), try fields(0x02, list, .{}, .{ 0xa4, "MID_" }));
    try t.expectEqual(@as(u64, 0x100), world.trail[0].at);
    try t.expectEqual(@as(u8, 16), world.trail[0].bits);
    try t.expectEqual(@as(u64, 0x19181716), try fields(0x03, list, .{}, .{ 0xa4, "LNG_" }));
    try t.expectEqual(@as(usize, 2), world.n);
    try t.expectEqual(@as(u8, 32), world.trail[1].bits);
    try t.expectEqual(@as(u64, 0x10), try fields(0x11, list, .{}, .{ 0xa4, "AAA_" }));
    try t.expectEqual(@as(u32, 1), world.locks);
    try t.expect(!world.held);
    // Past the region's end.
    try t.expectError(error.Range, fields(0x01, .{ .{ "", 0x100 }, .{ "OUT_", 8 } }, .{}, .{ 0xa4, "OUT_" }));
    // A unit wider than an integer is a buffer.
    _ = try fields(0x01, .{.{ "BIG_", 80 }}, .{}, .{ 0xa4, 0x00 });
    try t.expectEqualSlices(u8, "\x10\x11\x12\x13\x14\x15\x16\x17\x18\x19", vm.bytes(try vm.call(vm.find("BIG_").?, &.{})));
}

test "index and bank fields" {
    const pair = .{ .{ "IDX_", 8 }, .{ "DAT_", 8 } };
    var x = fake.Asm{};
    var f = x.open(&.{ 0x5b, 0x86 });
    x.put(.{ "IDX_DAT_", 0x01 });
    x.gap(0x200); // Offset (0x40)
    x.unit("IFA_", 8);
    x.unit("IFB_", 16);
    x.end(f);
    _ = try fields(0x01, pair, .{x.buf[0..x.n]}, .{ 0x70, 0x0a, 0x77, "IFA_", 0xa4, "IFB_" });
    // The index goes out before each byte of data.
    const w = world.trail[0..world.n];
    try t.expectEqual(@as(usize, 6), w.len);
    for ([_]u64{ 0x100, 0x101, 0x100, 0x101, 0x100, 0x101 }, w) |at, e| try t.expectEqual(at, e.at);
    for ([_]bool{ true, true, true, false, true, false }, w) |wr, e| try t.expectEqual(wr, e.write);
    try t.expectEqual(@as(u64, 0x40), w[0].value);
    try t.expectEqual(@as(u64, 0x77), w[1].value);
    try t.expectEqual(@as(u64, 0x41), w[2].value);
    try t.expectEqual(@as(u64, 0x42), w[4].value);

    // BankField (REG_, IDX_, 3, ByteAcc) { Offset (2), BNK_, 8 }
    x = .{};
    f = x.open(&.{ 0x5b, 0x87 });
    x.put(.{ "REG_IDX_", 0x0a, 3, 0x01 });
    x.gap(16);
    x.unit("BNK_", 8);
    x.end(f);
    try t.expectEqual(@as(u64, 0x12), try fields(0x01, pair, .{x.buf[0..x.n]}, .{ 0xa4, "BNK_" }));
    try t.expectEqual(@as(usize, 2), world.n);
    try t.expect(world.trail[0].write and world.trail[0].at == 0x100 and world.trail[0].value == 3);
    try t.expectEqual(@as(u64, 0x102), world.trail[1].at);
}

test "fields of buffers" {
    var a = fake.Asm{};
    a.put(.{ "\x08BUF_", buf("\x00\x00\x00\x00\x00\x00\x00\x00") });
    a.put(.{ 0x8a, "BUF_", 0x01, "DWF_" }); // CreateDWordField (BUF, 1, DWF)
    a.put(.{ 0x5b, 0x13, "BUF_", 0x0a, 44, 0x0a, 8, "BITS" }); // CreateField (BUF, 44, 8)
    const m = a.method("TEST", 0);
    a.put(.{ 0x70, &dword(0x44332211), "DWF_", 0x70, 0x0a, 0xab, "BITS", 0xa4, "DWF_" });
    a.end(m);
    const over = a.method("OVER", 0);
    a.put(.{ 0x8a, "BUF_", 0x0a, 5, "TOOF" });
    a.end(over);
    try boot(.{a.buf[0..a.n]});
    try t.expectEqual(@as(u64, 0x44332211), try vm.callInt(vm.find("TEST").?, &.{}));
    try t.expectEqualSlices(u8, "\x00\x11\x22\x33\x44\xb0\x0a\x00", vm.bytes(try vm.call(vm.find("BUF_").?, &.{})));
    try t.expectError(error.Range, vm.call(vm.find("OVER").?, &.{}));
}

test "mutexes, events, waiting, Notify and the global lock" {
    var a = fake.Asm{};
    a.put(.{ "\x5b\x01MTX_\x00", "\x5b\x02EVT_", "\x5b\x82\x05DEV_" });
    const m = a.method("TEST", 0);
    a.put(.{ 0x70, 0x5b, 0x23, "MTX_", 0xff, 0xff, 0x60 }); // Local0 = Acquire: 0, taken
    a.put(.{ 0x70, 0x5b, 0x23, "\\_GL_", 0xff, 0xff, 0x61 });
    a.put(.{ 0x5b, 0x27, "\\_GL_", 0x5b, 0x27, "MTX_" });
    a.put(.{ 0x5b, 0x24, "EVT_" }); // Signal
    a.put(.{ 0x7d, 0x60, 0x5b, 0x25, "EVT_", 0x0a, 1, 0x60 }); // Wait: 0
    a.put(.{ 0x7b, 0x5b, 0x25, "EVT_", 0x0a, 1, 0x01, 0x61 }); // again: timed out
    a.put(.{ 0x5b, 0x22, 0x0a, 5, 0x5b, 0x21, 0x0a, 50 }); // Sleep (5) Stall (50)
    a.put(.{ 0x86, "DEV_", 0x0a, 0x80 });
    a.put(.{ 0xa4, 0x72, 0x60, 0x61, 0 });
    a.end(m);
    try boot(.{a.buf[0..a.n]});
    try t.expectEqual(@as(u64, 1), try vm.callInt(vm.find("TEST").?, &.{}));
    try t.expectEqual(@as(u32, 1), world.locks);
    try t.expect(!world.held);
    try t.expect(world.slept >= 5050 and world.slept < 6000);
    try t.expectEqual(@as(usize, 1), world.told_n);
    try t.expectEqual(vm.find("DEV_").?, world.told[0].node);
    try t.expectEqual(@as(u32, 0x80), world.told[0].value);
}

test "a method that fails gives the global lock back" {
    var a = fake.Asm{};
    const m = a.method("TEST", 0);
    a.put(.{ 0x5b, 0x23, "\\_GL_", 0xff, 0xff, 0x78, 0x01, 0x00, 0, 0 }); // 1 / 0
    a.end(m);
    try boot(.{a.buf[0..a.n]});
    try t.expectError(error.DivideByZero, vm.call(vm.find("TEST").?, &.{}));
    try t.expect(!world.held);
    try t.expectEqual(error.DivideByZero, vm.fault.err.?);
}

test "_OSI and _REV" {
    try expectInt(ONES, .{ "_OSI", str("Windows 2015") });
    try expectInt(0, .{ "_OSI", str("Linux") });
    try expectInt(2, .{"_REV"});
    try expectBytes(.str, "Microsoft Windows NT", .{"_OS_"});
}

test "conditional declarations, SSDTs that add to the DSDT, and Load" {
    var a = fake.Asm{};
    a.put(.{ "\x08FLAG\x01", "\x5b\x82\x05DEV_" });
    var i = a.open(&.{0xa0}); // If (FLAG) { Name (YES_, 1) }
    a.put(.{ "FLAG", "\x08YES_\x01" });
    a.end(i);
    i = a.open(&.{0xa1});
    a.put(.{"\x08NO__\x01"});
    a.end(i);
    a.put(.{ "\x5b\x80TBL_\x00", &word(0x800), 0x0a, 0x40 });
    const m = a.method("LDIT", 0);
    a.put(.{ 0x5b, 0x20, "TBL_", 0x60 });
    a.end(m);
    // Another table's method, called before that table is here.
    const u = a.method("USES", 0);
    a.put(.{ 0xa4, 0x72, "LATE", 0x0a, 3, 0x01, 0 });
    a.end(u);
    try boot(.{a.buf[0..a.n]});
    try t.expect(vm.find("YES_") != null);
    try t.expect(vm.find("NO__") == null);
    try t.expectError(error.NotFound, vm.call(vm.find("USES").?, &.{}));

    tables[1] = fake.Asm.begin("SSDT", 2);
    const s = tables[1].open(&.{0x10});
    tables[1].put(.{"\\DEV_\x08MORE\x0a\x09"});
    tables[1].end(s);
    const l = tables[1].method("LATE", 1);
    tables[1].put(.{ 0xa4, 0x77, 0x68, 0x0a, 10, 0 });
    tables[1].end(l);
    try vm.load(tables[1].table());
    try t.expectEqual(@as(u64, 9), try vm.callInt(vm.find("\\DEV_.MORE").?, &.{}));
    try t.expectEqual(@as(u64, 31), try vm.callInt(vm.find("USES").?, &.{}));

    tables[2] = fake.Asm.begin("SSDT", 2);
    tables[2].put(.{"\x08LOAD\x0a\x2a"});
    world.extra = tables[2].table();
    _ = try vm.call(vm.find("LDIT").?, &.{});
    try t.expectEqual(@as(u64, 42), try vm.callInt(vm.find("LOAD").?, &.{}));
}

test "a damaged table is refused; a bad term is passed over" {
    try boot(.{"\x08GOOD\x01"});
    tables[1] = fake.Asm.begin("SSDT", 2);
    tables[1].put(.{"\x08NAME\x01"});
    _ = tables[1].table();
    const whole = tables[1].buf[0..tables[1].n];
    whole[40] ^= 1;
    try t.expectError(error.Bad, vm.load(whole));
    whole[40] ^= 1;
    try t.expectError(error.Bad, vm.load(whole[0 .. whole.len - 1]));
    try t.expect(vm.find("NAME") == null);
    // Scope (\NONE) {...}: what is after it is still taken.
    tables[2] = fake.Asm.begin("SSDT", 2);
    const s = tables[2].open(&.{0x10});
    tables[2].put(.{"\\NONE\x08LOST\x01"});
    tables[2].end(s);
    tables[2].put(.{"\x08KEPT\x0a\x05"});
    try vm.load(tables[2].table());
    try t.expect(vm.skipped > 0);
    try t.expectEqual(@as(u64, 5), try vm.callInt(vm.find("KEPT").?, &.{}));
}

test "the heap is reused between evaluations, and full is an error" {
    var a = fake.Asm{};
    a.put(.{ "\x08KEEP", buf("\x01\x02\x03\x04") });
    var m = a.method("WORK", 0);
    a.put(.{ 0x70, 0x11, 0x04, &word(4000), 0x60, 0xa4, 0x87, 0x60 }); // Local0 = Buffer (4000) {}
    a.end(m);
    m = a.method("FILL", 0);
    a.put(.{ 0x70, str("x"), 0x60 });
    const w = a.open(&.{0xa2});
    a.put(.{ 0x01, 0x73, 0x60, 0x60, 0x60 }); // While (One) Local0 = Local0 + Local0
    a.end(w);
    a.end(m);
    try boot(.{a.buf[0..a.n]});
    for (0..200) |_| try t.expectEqual(@as(u64, 4000), try vm.callInt(vm.find("WORK").?, &.{}));
    try t.expectError(error.Memory, vm.call(vm.find("FILL").?, &.{}));
    try t.expectEqualSlices(u8, "\x01\x02\x03\x04", vm.bytes(try vm.call(vm.find("KEEP").?, &.{})));
    try t.expectEqual(@as(u64, 4000), try vm.callInt(vm.find("WORK").?, &.{}));
}

test "EISA ids" {
    try t.expectEqualStrings("PNP0C0A", &aml.eisaId(0x0a0cd041));
    try boot(.{ "\x5b\x82\x0fBAT0\x08_HID\x0c\x41\xd0\x0c\x0a", "\x5b\x82\x14AC__\x08_HID\x0dACPI0003\x00" });
    try t.expect(vm.hasId(vm.find("BAT0").?, "PNP0C0A"));
    try t.expect(vm.hasId(vm.find("AC__").?, "ACPI0003"));
    try t.expect(!vm.hasId(vm.find("AC__").?, "PNP0C0A"));
}
