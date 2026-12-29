//! Writes PDBs and reads them back with a reader that shares only the numbers with the writer.

const std = @import("std");
const pdb = @import("pdb.sig");
const cv = pdb.cv;
const msf = pdb.msf;
const S = cv.S;
const LF = cv.LF;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Reads streams of a file.
const Reader = struct {
    file: []const u8,
    count: u32,

    fn word(r: *const Reader, at: usize) u32 {
        return cv.get(u32, r.file, at);
    }
    fn open(file: []const u8) !Reader {
        try expectEqualStrings(msf.magic, file[0..32]);
        var r: Reader = .{ .file = file, .count = 0 };
        try expectEqual(4096, r.word(32));
        try expect(r.word(36) == 1 or r.word(36) == 2);
        try expectEqual(file.len, @as(usize, r.word(40)) * 4096);
        r.count = r.directory(0);
        return r;
    }
    /// The `i`th number of the directory.
    fn directory(r: *const Reader, i: usize) u32 {
        const map = @as(usize, r.word(52)) * 4096;
        const block = r.word(map + 4 * (i / 1024));
        return r.word(@as(usize, block) * 4096 + 4 * (i % 1024));
    }
    fn size(r: *const Reader, i: usize) u32 {
        return r.directory(1 + i);
    }
    fn stream(r: *const Reader, i: usize, to: []u8) ![]u8 {
        try expect(i < r.count);
        var at: usize = 1 + r.count;
        for (0..i) |j| at += (r.size(j) + 4095) / 4096;
        const len = r.size(i);
        var n: usize = 0;
        while (n < len) : (at += 1) {
            const block = r.directory(at);
            // Neither the header nor a map of free blocks, and marked as used.
            try expect(block != 0 and block % 4096 != 1 and block % 4096 != 2);
            const map = (@as(usize, block / 32768) * 4096 + r.word(36)) * 4096;
            try expect(r.file[map + (block % 32768) / 8] & (@as(u8, 1) << @intCast(block % 8)) == 0);
            const now = @min(len - n, 4096);
            @memcpy(to[n..][0..now], r.file[@as(usize, block) * 4096 ..][0..now]);
            n += now;
        }
        return to[0..len];
    }
};

/// The name in a symbol index, found as debuggers do: by its hash. `index`: from its header on.
fn lookup(index: []const u8, symbols: []const u8, name: []const u8) !?[]const u8 {
    try expectEqual(0xffff_ffff, cv.get(u32, index, 0));
    try expectEqual(0xeffe_0000 + 19990810, cv.get(u32, index, 4));
    const rows = index[16..][0..cv.get(u32, index, 8)];
    const buckets = index[16 + rows.len ..][0..cv.get(u32, index, 12)];
    const bucket = pdb.hash.string(name) % 4096;
    const bit = @as(u32, 1) << @intCast(bucket % 32);
    if (cv.get(u32, buckets, 4 * (bucket / 32)) & bit == 0) return null;
    var before: usize = 0;
    for (0..bucket) |b| {
        if (cv.get(u32, buckets, 4 * (b / 32)) & (@as(u32, 1) << @intCast(b % 32)) != 0) before += 1;
    }
    const heads = buckets[129 * 4 ..];
    const first = cv.get(u32, heads, 4 * before) / 12;
    const last = if (4 * (before + 1) < heads.len) cv.get(u32, heads, 4 * (before + 1)) / 12 else rows.len / 8;
    for (first..last) |i| {
        const record = pdb.gsi.recordAt(symbols, cv.get(u32, rows, 8 * i) - 1);
        if (std.mem.eql(u8, pdb.gsi.nameOf(record).?, name)) return record;
    }
    return null;
}

const Memory = struct {
    types: [64 << 10]u8 = undefined,
    ids: [16 << 10]u8 = undefined,
    starts: [2][2048]u32 = undefined,
    hashes: [2][2048]u32 = undefined,
    slots: [2][4096]u32 = undefined,
    names: [1024]u8 = undefined,
    name_slots: [32]u32 = undefined,

    fn tables(m: *Memory) [2]pdb.Table {
        return .{
            .init(&m.types, &m.starts[0], &m.hashes[0], &m.slots[0]),
            .init(&m.ids, &m.starts[1], &m.hashes[1], &m.slots[1]),
        };
    }
};

fn addRecord(t: *pdb.Table, comptime write: anytype, args: anytype) !u32 {
    var buf: [1024]u8 = undefined;
    var o: cv.Out = .init(&buf);
    try @call(.auto, write, .{&o} ++ args);
    return t.add(o.written());
}

test "types are kept once and found by index" {
    var m: Memory = .{};
    var t = m.tables()[0];
    const p = try addRecord(&t, cv.pointer, .{ cv.Basic.u32, 8 });
    try expectEqual(0x1000, p);
    const pp = try addRecord(&t, cv.pointer, .{ p, 8 });
    try expectEqual(0x1001, pp);
    try expectEqual(p, try addRecord(&t, cv.pointer, .{ cv.Basic.u32, 8 }));
    try expectEqual(2, t.count);
    try expectEqual(p, cv.get(u32, t.get(pp).?, 4));
    try expectEqual(0x1_000c, cv.get(u32, t.get(pp).?, 8));
    try expectEqual(null, t.get(cv.Basic.u32));

    var more: Memory = .{};
    try t.grow(&more.types, &more.starts[0], &more.hashes[0], &more.slots[0]);
    try expectEqual(pp, try addRecord(&t, cv.pointer, .{ p, 8 }));
    try expectEqual(0x1002, try addRecord(&t, cv.array, .{ p, cv.Basic.u64, 80, "" }));
    const ref = try addRecord(&t, cv.reference, .{ cv.Basic.u32, 8 });
    try expect(ref != p);
    try expectEqual(0x0001_002c, cv.get(u32, t.get(ref).?, 8));
}

test "a full table says so" {
    var bytes: [24]u8 = undefined;
    var starts: [8]u32 = undefined;
    var hashes: [8]u32 = undefined;
    var slots: [8]u32 = undefined;
    var t: pdb.Table = .init(&bytes, &starts, &hashes, &slots);
    _ = try addRecord(&t, cv.pointer, .{ cv.Basic.uchar, 8 });
    _ = try addRecord(&t, cv.pointer, .{ cv.Basic.u16, 8 });
    try std.testing.expectError(error.NoSpace, addRecord(&t, cv.pointer, .{ cv.Basic.u32, 8 }));
    _ = try addRecord(&t, cv.pointer, .{ cv.Basic.u16, 8 });
}

test "numbers" {
    const all = [_]cv.Number{
        .{ .u = 0 },         .{ .u = 0x7fff },             .{ .u = 0x8000 },
        .{ .u = 0xffff },    .{ .u = 0x1_0000 },           .{ .u = 0xffff_ffff },
        .{ .u = 1 << 40 },   .{ .i = -1 },                 .{ .i = -128 },
        .{ .i = -129 },      .{ .i = -0x8001 },            .{ .i = -0x8000_0001 },
        .{ .u = ~@as(u64, 0) }, .{ .i = std.math.minInt(i64) },
    };
    for (all) |x| {
        var buf: [16]u8 = undefined;
        var o: cv.Out = .init(&buf);
        try cv.number(&o, x);
        try expectEqual(o.n, try cv.numberSize(o.written()));
        try std.testing.expectEqual(x, try cv.readNumber(o.written()));
    }
}

test "a long list of fields is several records" {
    const State = struct {
        var members: [200 << 10]u8 = undefined;
        var types: [256 << 10]u8 = undefined;
        var record: [cv.max_record]u8 = undefined;
    };
    var starts: [16]u32 = undefined;
    var hashes: [16]u32 = undefined;
    var slots: [32]u32 = undefined;
    var t: pdb.Table = .init(&State.types, &starts, &hashes, &slots);

    var f: cv.Fields = .init(&State.members);
    const total = 8000;
    for (0..total) |i| {
        var name: [16]u8 = undefined;
        try f.enumerate(.{ .u = i }, try std.fmt.bufPrint(&name, "value{d}", .{i}));
    }
    var split = f.split();
    var last: ?u32 = null;
    while (true) {
        var o: cv.Out = .init(&State.record);
        if (!try f.next(&split, &o, last)) break;
        last = try t.add(o.written());
    }
    try expect(t.count > 1);

    // Read: from the list on, along the links.
    var seen: usize = 0;
    var at: ?u32 = last;
    while (at) |i| {
        const record = t.get(i).?;
        try expectEqual(LF.fieldlist, cv.get(u16, record, 2));
        at = null;
        var n: usize = 4;
        while (n < record.len) {
            if (cv.get(u16, record, n) == LF.index) {
                at = cv.get(u32, record, n + 4);
                try expect(at.? < i);
                n += 8;
            } else {
                try expectEqual(LF.enumerate, cv.get(u16, record, n));
                try expectEqual(seen, (try cv.readNumber(record[n + 4 ..])).u);
                n += 4 + try cv.numberSize(record[n + 4 ..]);
                n += std.mem.sliceTo(record[n..], 0).len + 1;
                while (n % 4 != 0) : (n += 1) try expectEqual(0xf0 | (4 - n % 4), record[n]);
                seen += 1;
            }
        }
    }
    try expectEqual(total, seen);
}

test "a list without fields is one record" {
    var f: cv.Fields = .init(&.{});
    var split = f.split();
    var buf: [16]u8 = undefined;
    var o: cv.Out = .init(&buf);
    try expect(try f.next(&split, &o, null));
    try expectEqual(4, o.n);
    try expect(!try f.next(&split, &o, null));
}

/// The rows of an inlined function: runs the annotations.
const Rows = struct {
    bytes: []const u8,
    n: usize = 0,
    code: u32 = 0,
    line: i32 = 0,
    file: u32 = 0,

    const Row = struct { code: u32, line: i32, file: u32, len: ?u32 };

    fn packed_(r: *Rows) u32 {
        const b = r.bytes[r.n..];
        if (b[0] & 0x80 == 0) {
            r.n += 1;
            return b[0];
        }
        if (b[0] & 0x40 == 0) {
            r.n += 2;
            return (@as(u32, b[0] & 0x3f) << 8) | b[1];
        }
        r.n += 4;
        return std.mem.readInt(u32, b[0..4], .big) & 0x1fff_ffff;
    }
    fn signed(x: u32) i32 {
        const half: i32 = @intCast(x >> 1);
        return if (x & 1 != 0) -half else half;
    }
    fn next(r: *Rows) ?Row {
        while (r.n < r.bytes.len) switch (r.packed_()) {
            0 => return null,
            3 => {
                r.code += r.packed_();
                return r.row(null);
            },
            4 => {
                const len = r.packed_();
                defer r.code += len;
                return r.row(len);
            },
            5 => r.file = r.packed_(),
            6 => r.line += signed(r.packed_()),
            11 => {
                const both = r.packed_();
                r.code += both & 15;
                r.line += signed(both >> 4);
                return r.row(null);
            },
            else => unreachable,
        };
        return null;
    }
    /// With a length, it ends the row before.
    fn row(r: *const Rows, len: ?u32) Row {
        return .{ .code = r.code, .line = r.line, .file = r.file, .len = len };
    }
};

test "annotations of inlined code" {
    var buf: [128]u8 = undefined;
    var a: cv.Annotations = .init(&buf);
    try a.row(5, 0, 8);
    try a.row(9, 3, 8);
    try a.row(300, -20, 8);
    try a.close(310);
    try a.row(40_000, 700, 16);
    try a.close(40_001);

    var r: Rows = .{ .bytes = a.o.written() };
    try expectEqual(Rows.Row{ .code = 5, .line = 0, .file = 8, .len = null }, r.next().?);
    try expectEqual(Rows.Row{ .code = 9, .line = 3, .file = 8, .len = null }, r.next().?);
    try expectEqual(Rows.Row{ .code = 300, .line = -20, .file = 8, .len = null }, r.next().?);
    try expectEqual(Rows.Row{ .code = 300, .line = -20, .file = 8, .len = 10 }, r.next().?);
    try expectEqual(Rows.Row{ .code = 40_000, .line = 700, .file = 16, .len = null }, r.next().?);
    try expectEqual(Rows.Row{ .code = 40_000, .line = 700, .file = 16, .len = 1 }, r.next().?);
    try expectEqual(null, r.next());
}

test "annotations that are too long end early, with a length" {
    var buf: [100]u8 = undefined;
    var a: cv.Annotations = .init(&buf);
    for (0..100) |i| try a.row(@intCast(1000 * i), @intCast(100 * (i % 3)), 0);
    try a.close(200_000);
    try expect(a.full);
    var r: Rows = .{ .bytes = a.o.written() };
    var last: Rows.Row = undefined;
    while (r.next()) |x| last = x;
    try expectEqual(1000, last.len.?);
}

test "registers" {
    try expectEqual(334, cv.Cpu.x64.register(6)); // rbp
    try expectEqual(335, cv.Cpu.x64.register(7)); // rsp
    try expectEqual(331, cv.Cpu.x64.register(1)); // rdx
    try expectEqual(343, cv.Cpu.x64.register(15));
    try expectEqual(154, cv.Cpu.x64.register(17)); // xmm0
    try expectEqual(259, cv.Cpu.x64.register(32)); // xmm15
    try expectEqual(79, cv.Cpu.arm64.register(29)); // fp
    try expectEqual(81, cv.Cpu.arm64.register(31)); // sp
    try expectEqual(180, cv.Cpu.arm64.register(64)); // q0
    try expectEqual(null, cv.Cpu.x64.register(49));
}

test "streams go around the maps of free blocks" {
    const State = struct {
        var file: [4200 * 4096]u8 = undefined;
        var data: [4150 * 4096 - 17]u8 = undefined;
        var back: [4150 * 4096]u8 = undefined;
    };
    for (&State.data, 0..) |*b, i| b.* = @truncate(i ^ (i >> 12));
    const sizes = [_]u32{ 0, State.data.len, 5 };
    var firsts: [3]u32 = undefined;
    const l = try msf.plan(&sizes, &firsts);
    var out: std.Io.Writer = .fixed(&State.file);
    var f: msf.File = try .init(&l, &out);
    try std.testing.expectError(error.Internal, f.stream(1));
    var w = try f.stream(0);
    try w.done();
    w = try f.stream(1);
    try w.bytes(State.data[0..1000]);
    try w.bytes(State.data[1000..]);
    try w.done();
    try std.testing.expectError(error.Internal, w.bytes("x"));
    w = try f.stream(2);
    try w.bytes("hello");
    try w.done();
    try f.finish();

    try expectEqual(l.fileSize(), out.buffered().len);
    const r: Reader = try .open(out.buffered());
    try expectEqual(3, r.count);
    try expect(std.mem.eql(u8, &State.data, try r.stream(1, &State.back)));
    try expectEqualStrings("hello", try r.stream(2, &State.back));
    try expectEqual(0, (try r.stream(0, &State.back)).len);
}

/// What one test puts into an object file of its own: a function `twice` with a line in `c.h`,
/// inlined into itself, and one that is not in the image.
const ObjectFile = struct {
    t: [1024]u8 = undefined,
    s: [2048]u8 = undefined,
    tn: usize = 0,
    sn: usize = 0,

    fn make(x: *ObjectFile) !void {
        var t: cv.Out = .init(&x.t);
        try t.u32_(4);
        try cv.list(&t, LF.arglist, &.{cv.Basic.i32}); // 0x1000
        try cv.procedure(&t, cv.Basic.i32, 1, 0x1000); // 0x1001
        try cv.funcId(&t, 0, 0x1001, "twice"); // 0x1002
        try cv.pointer(&t, 0x1001, 8); // 0x1003
        x.tn = t.n;

        var s: cv.Out = .init(&x.s);
        try s.u32_(4);
        var sub = try cv.beginSub(&s, cv.Sub.symbols);
        try cv.objname(&s, "c.obj");
        for ([_]u16{ 0, 1 }) |segment| {
            try cv.proc(&s, .{
                .global = true,
                .id = true,
                .code_size = 16,
                .debug_end = 16,
                .type = 0x1002,
                .offset = 0x40,
                .segment = segment,
                .name = if (segment == 0) "gone" else "twice",
            });
            try cv.regrel32(&s, 8, 0x1003, cv.Cpu.x64.register(7).?, "f");
            try cv.inlinesite(&s, 0x1002, &.{ 3, 4, 4, 2 });
            try cv.end(&s, S.inlinesite_end);
            try cv.end(&s, S.proc_id_end);
        }
        try cv.data32(&s, S.gdata32, 0x1003, 0x10, 2, "callback");
        try cv.data32(&s, S.gdata32, 0x1003, 0x10, 0, "gone_too");
        try cv.udt(&s, cv.Basic.u32, "DWORD");
        try cv.endSub(&s, sub);
        sub = try cv.beginSub(&s, cv.Sub.strings);
        try s.bytes("\x00C:\\src\\c.h\x00C:\\src\\c.c\x00");
        try cv.endSub(&s, sub);
        sub = try cv.beginSub(&s, cv.Sub.checksums);
        try cv.fileChecksum(&s, 1, .md5, &@as([16]u8, @splat(7)));
        try cv.fileChecksum(&s, 12, .none, &.{});
        try cv.endSub(&s, sub);
        try cv.lines(&s, 0x40, 1, 16, 24, &.{ .{ .code = 0, .line = 7 }, .{ .code = 6, .line = 9 } });
        try cv.lines(&s, 0, 0, 16, 24, &.{.{ .code = 0, .line = 7 }});
        try cv.inlineeLines(&s, &.{.{ .id = 0x1002, .file = 0, .line = 3 }});
        x.sn = s.n;
    }
};

test "a program with one module of ours and one of an object file" {
    var m: Memory = .{};
    var tables = m.tables();
    const t = &tables[0];
    const ids = &tables[1];
    var names: pdb.Names = try .init(&m.names, &m.name_slots);

    // Types of ours. The pointer to `twice`'s type takes another number than in the object.
    var field_buf: [256]u8 = undefined;
    var f: cv.Fields = .init(&field_buf);
    try f.member(cv.Basic.u32, 0, "len");
    try f.member(cv.Basic.f64, 8, "value");
    var split = f.split();
    var record_buf: [256]u8 = undefined;
    var o: cv.Out = .init(&record_buf);
    try expect(try f.next(&split, &o, null));
    const fields = try t.add(o.written());
    const forward = try addRecord(t, cv.structure, .{ LF.structure, 0, cv.Property.forward, 0, 0, "app.Pair" });
    const pair = try addRecord(t, cv.structure, .{ LF.structure, f.members(), 0, fields, 16, "app.Pair" });
    const args = try addRecord(t, cv.list, .{ LF.arglist, @as([]const u32, &.{forward}) });
    const main_type = try addRecord(t, cv.procedure, .{ cv.Basic.void_, 1, args });
    const main_id = try addRecord(ids, cv.funcId, .{ 0, main_type, "app.main" });

    var symbol_buf: [2][4096]u8 = undefined;
    var globals: cv.Out = .init(&symbol_buf[0]);
    var symbols: cv.Out = .init(&symbol_buf[1]);
    try cv.objname(&symbols, "app.obj");
    try cv.compile3(&symbols, .x64, 0, .{ 0, 7, 2, 0 }, "sig");
    const main_at = symbols.n;
    try cv.proc(&symbols, .{
        .global = true,
        .code_size = 0x40,
        .debug_end = 0x40,
        .type = main_type,
        .segment = 1,
        .name = "app.main",
    });
    try cv.frameproc(&symbols, .{ .size = 32, .locals = .frame, .params = .frame });
    try cv.local(&symbols, pair, cv.Local.param, "pair");
    try cv.defrangeRegisterRel(&symbols, cv.Cpu.x64.register(6).?, -16, .{ .offset = 0, .segment = 1, .len = 0x40 });
    try cv.block32(&symbols, 8, 4, 1, "");
    try cv.end(&symbols, S.end);
    const main_end = symbols.n;
    try cv.end(&symbols, S.end);
    try cv.procref(&globals, true, @intCast(pdb.module_symbols_at + main_at), 0, "app.main");
    try cv.udt(&globals, pair, "app.Pair");

    var line_buf: [2][1024]u8 = undefined;
    var lines: cv.Out = .init(&line_buf[0]);
    const path = try names.add("C:\\src\\app.sig");
    const sub = try cv.beginSub(&lines, cv.Sub.checksums);
    try cv.fileChecksum(&lines, path, .none, &.{});
    try cv.endSub(&lines, sub);
    try cv.lines(&lines, 0, 1, 0x40, 0, &.{.{ .code = 0, .line = 12, .column = 5 }});

    // The object file.
    var file: ObjectFile = .{};
    try file.make();
    var map: [8]u32 = undefined;
    var scratch: [1024]u8 = undefined;
    const section_t = file.t[0..file.tn];
    try expectEqual(4, try pdb.merge.countTypes(section_t));
    const count = try pdb.merge.addTypes(t, ids, section_t, &map, &scratch);
    try expectEqual(4, count);
    try expect(map[3] != 0x1003);
    try expectEqual(map[1], cv.get(u32, t.get(map[3]).?, 4));
    try expectEqual(main_id + 1, map[2]);

    var object_symbols: [4096]u8 = undefined;
    var object_files: [4]u32 = undefined;
    var object: pdb.merge.Object = .{
        .ids = ids,
        .names = &names,
        .map = map[0..count],
        .module = 1,
        .symbols = .init(&object_symbols),
        .globals = &globals,
        .lines = .init(&line_buf[1]),
        .files = &object_files,
    };
    const section_s = file.s[0..file.sn];
    try object.scan(section_s);
    try object.add(section_s);
    try expectEqual(2, object.num_files);

    var stack: [8]u32 = undefined;
    try cv.linkScopes(symbols.written(), pdb.module_symbols_at, &stack);
    try cv.linkScopes(object.symbols.written(), pdb.module_symbols_at, &stack);

    const globals_end = globals.n;
    try cv.pub32(&globals, true, 0x40, 1, "twice");
    try cv.pub32(&globals, true, 0, 1, "app.main");
    try cv.pub32(&globals, false, 0x10, 2, "callback");
    var entries: [2][16]pdb.gsi.Entry = undefined;
    const guid: [16]u8 = "0123456789abcdef".*;

    var headers: [2][40]u8 = @splat(@splat(0));
    @memcpy(headers[0][0..5], ".text");
    cv.put(u32, &headers[0], 8, 0x50);
    cv.put(u32, &headers[0], 36, 0x6000_0020);
    @memcpy(headers[1][0..5], ".data");
    cv.put(u32, &headers[1], 8, 0x18);
    cv.put(u32, &headers[1], 36, 0xc000_0040);

    const program: pdb.Program = .{
        .cpu = .x64,
        .guid = guid,
        .signature = 1234,
        .types = t,
        .ids = ids,
        .names = &names,
        .modules = &.{
            .{ .name = "app", .object = "app.obj", .symbols = symbols.written(), .lines = lines.written(), .files = &.{path} },
            .{ .name = "c.obj", .object = "lib.lib", .symbols = object.symbols.written(), .lines = object.lines.written(), .files = object_files[0..object.num_files] },
        },
        .contributions = &.{
            .{ .section = 1, .offset = 0, .size = 0x40, .characteristics = 0x6000_0020, .module = 0 },
            .{ .section = 1, .offset = 0x40, .size = 0x10, .characteristics = 0x6000_0020, .module = 1 },
        },
        .section_headers = &headers,
        .symbols = globals.written(),
        .globals = try .init(globals.written(), 0, globals_end, &entries[0]),
        .publics = try .init(globals.written(), globals_end, globals.n, &entries[1]),
    };
    var sizes: [32]u32 = undefined;
    var firsts: [32]u32 = undefined;
    const l = try program.layout(&sizes, &firsts);
    const State = struct {
        var output: [64 * 4096]u8 = undefined;
    };
    var by_address: [16]u32 = undefined;
    var out: std.Io.Writer = .fixed(&State.output);
    try program.write(&l, &out, &by_address);
    try expectEqual(l.fileSize(), out.buffered().len);

    // Read all of it back.
    const r: Reader = try .open(out.buffered());
    try expectEqual(15, r.count);
    var buf: [8][8192]u8 = undefined;

    const info = try r.stream(1, &buf[0]);
    try expectEqual(20000404, cv.get(u32, info, 0));
    try expectEqual(1, cv.get(u32, info, 8));
    try expectEqualStrings(&guid, info[12..28]);
    const name_bytes = info[32..][0..cv.get(u32, info, 28)];
    const map_at = 32 + name_bytes.len;
    try expectEqual(2, cv.get(u32, info, map_at));
    try expectEqual(8, cv.get(u32, info, map_at + 4));
    try expectEqual(1, cv.get(u32, info, map_at + 8));
    try expectEqual(2, @popCount(cv.get(u32, info, map_at + 12)));
    try expectEqual(0, cv.get(u32, info, map_at + 16));
    var names_stream: u32 = 0;
    for (0..2) |i| {
        const at = cv.get(u32, info, map_at + 20 + 8 * i);
        if (std.mem.eql(u8, std.mem.sliceTo(name_bytes[at..], 0), "/names"))
            names_stream = cv.get(u32, info, map_at + 24 + 8 * i);
    }
    try expectEqual(5, names_stream);
    try expectEqual(20140508, cv.get(u32, info, info.len - 4));

    const paths = try r.stream(names_stream, &buf[1]);
    try expectEqual(0xeffe_effe, cv.get(u32, paths, 0));

    // Types: the whole one of a name, not the forward reference.
    const tpi = try r.stream(2, &buf[2]);
    try expectEqual(20040203, cv.get(u32, tpi, 0));
    try expectEqual(t.count, cv.get(u32, tpi, 12) - cv.get(u32, tpi, 8));
    try expectEqual(tpi.len - 56, cv.get(u32, tpi, 16));
    try expectEqual(6, cv.get(u16, tpi, 20));
    const type_hashes = try r.stream(6, &buf[3]);
    try expectEqual(4 * t.count + 8, type_hashes.len);
    try expectEqual(pdb.hash.string("app.Pair") % 0x3ffff, cv.get(u32, type_hashes, 4 * (pair - 0x1000)));
    try expect(cv.get(u32, type_hashes, 4 * (forward - 0x1000)) != cv.get(u32, type_hashes, 4 * (pair - 0x1000)));

    const dbi = try r.stream(3, &buf[4]);
    try expectEqual(19990903, cv.get(u32, dbi, 4));
    try expectEqual(0x8664, cv.get(u16, dbi, 58));
    const modules_size = cv.get(u32, dbi, 24);
    const contributions = dbi[64 + modules_size ..][0..cv.get(u32, dbi, 28)];
    try expectEqual(4 + 2 * 28, contributions.len);
    try expectEqual(0x40, cv.get(u32, contributions, 4 + 28 + 4));
    try expectEqual(1, cv.get(u16, contributions, 4 + 28 + 16));
    try expectEqual(22, cv.get(u32, dbi, 48));
    try expectEqual(11, cv.get(u16, dbi, dbi.len - 22 + 10));

    // The modules, one after the other.
    var at: usize = 64;
    for ([_][2][]const u8{ .{ "app", "app.obj" }, .{ "c.obj", "lib.lib" } }, 0..) |want, i| {
        try expectEqual(13 + i, cv.get(u16, dbi, at + 34));
        try expectEqual(r.size(13 + i), cv.get(u32, dbi, at + 36) + cv.get(u32, dbi, at + 44) + 4);
        try expectEqual(i + 1, cv.get(u16, dbi, at + 48));
        try expectEqualStrings(want[0], std.mem.sliceTo(dbi[at + 64 ..], 0));
        try expectEqualStrings(want[1], std.mem.sliceTo(dbi[at + 65 + want[0].len ..], 0));
        at += (64 + want[0].len + want[1].len + 2 + 3) & ~@as(usize, 3);
    }
    try expectEqual(64 + modules_size, at);

    // Symbols by name, and what they lead to.
    const all_symbols = try r.stream(10, &buf[5]);
    const global_index = try r.stream(8, &buf[6]);
    const main_ref = (try lookup(global_index, all_symbols, "app.main")).?;
    try expectEqual(S.procref, cv.get(u16, main_ref, 2));
    try expectEqual(1, cv.get(u16, main_ref, 12));
    const ours = try r.stream(13, &buf[7]);
    const main_proc = ours[cv.get(u32, main_ref, 8)..];
    try expectEqual(S.gproc32, cv.get(u16, main_proc, 2));
    try expectEqual(pdb.module_symbols_at + main_end, cv.get(u32, main_proc, 8));
    try expectEqual(S.end, cv.get(u16, ours, cv.get(u32, main_proc, 8) + 2));
    try expectEqualStrings("app.main", std.mem.sliceTo(main_proc[39..], 0));

    try expectEqual(pair, cv.get(u32, (try lookup(global_index, all_symbols, "app.Pair")).?, 4));
    try expectEqual(map[3], cv.get(u32, (try lookup(global_index, all_symbols, "callback")).?, 4));
    try expect((try lookup(global_index, all_symbols, "DWORD")) != null);
    try expectEqual(null, try lookup(global_index, all_symbols, "gone"));
    try expectEqual(null, try lookup(global_index, all_symbols, "gone_too"));

    const twice_ref = (try lookup(global_index, all_symbols, "twice")).?;
    try expectEqual(2, cv.get(u16, twice_ref, 12));
    const theirs = try r.stream(14, &buf[7]);
    const twice = theirs[cv.get(u32, twice_ref, 8)..];
    try expectEqual(S.gproc32, cv.get(u16, twice, 2));
    try expectEqual(map[1], cv.get(u32, twice, 28));
    try expectEqual(S.end, cv.get(u16, theirs, cv.get(u32, twice, 8) + 2));
    const inner = twice[@as(usize, cv.get(u16, twice, 0)) + 2 ..];
    const site = inner[@as(usize, cv.get(u16, inner, 0)) + 2 ..];
    try expectEqual(S.inlinesite, cv.get(u16, site, 2));
    try expectEqual(cv.get(u32, twice_ref, 8), cv.get(u32, site, 4));
    try expectEqual(map[2], cv.get(u32, site, 12));

    // The object's lines: the file's entry leads to its path in the PDB's names.
    var c13: []const u8 = theirs[pdb.module_symbols_at + object.symbols.n .. theirs.len - 4];
    var checksums: []const u8 = &.{};
    var fragments: usize = 0;
    while (c13.len > 0) {
        const kind = cv.get(u32, c13, 0);
        const inside = c13[8..][0..cv.get(u32, c13, 4)];
        c13 = c13[8 + inside.len ..];
        switch (kind) {
            cv.Sub.checksums => checksums = inside,
            cv.Sub.lines => {
                fragments += 1;
                try expectEqual(0x40, cv.get(u32, inside, 0));
                try expectEqual(2, cv.get(u32, inside, 16));
                try expectEqual(0x8000_0009, cv.get(u32, inside, 36));
                const name_at = cv.get(u32, checksums, cv.get(u32, inside, 12));
                try expectEqualStrings("C:\\src\\c.c", std.mem.sliceTo(paths[12 + name_at ..], 0));
            },
            cv.Sub.inlinee_lines => {
                try expectEqual(map[2], cv.get(u32, inside, 4));
                try expectEqual(3, cv.get(u32, inside, 12));
            },
            else => return error.TestUnexpectedResult,
        }
    }
    try expectEqual(1, fragments);

    // Publics: by name and by address.
    const publics = try r.stream(9, &buf[6]);
    const hashed = cv.get(u32, publics, 0);
    try expectEqual(0x40, cv.get(u32, (try lookup(publics[28..][0..hashed], all_symbols, "twice")).?, 8));
    const addresses = publics[28 + hashed ..];
    try expectEqual(12, addresses.len);
    const order = [_][]const u8{ "app.main", "twice", "callback" };
    for (order, 0..) |want, i| {
        const record = pdb.gsi.recordAt(all_symbols, cv.get(u32, addresses, 4 * i));
        try expectEqualStrings(want, pdb.gsi.nameOf(record).?);
    }

    const section_headers = try r.stream(11, &buf[6]);
    try expectEqualStrings(".data", section_headers[40..45]);
}

test "types that point ahead or to another file are refused" {
    var m: Memory = .{};
    var tables = m.tables();
    var map: [4]u32 = undefined;
    var scratch: [256]u8 = undefined;
    var buf: [256]u8 = undefined;

    var o: cv.Out = .init(&buf);
    try o.u32_(4);
    try cv.pointer(&o, 0x1001, 8);
    try std.testing.expectError(error.Invalid, pdb.merge.addTypes(&tables[0], &tables[1], o.written(), &map, &scratch));

    o = .init(&buf);
    try o.u32_(4);
    const r = try cv.begin(&o, LF.typeserver2);
    try o.zeros(24);
    try cv.endType(&o, r);
    try std.testing.expectError(error.Unsupported, pdb.merge.addTypes(&tables[0], &tables[1], o.written(), &map, &scratch));

    // Lengths beyond the end.
    for ([_][]const u8{ &.{ 4, 0, 0, 0, 0xff, 0xff, 2, 0x10 }, &.{ 4, 0, 0, 0, 1, 0, 2, 0x10 } }) |bad| {
        try std.testing.expectError(error.Invalid, pdb.merge.addTypes(&tables[0], &tables[1], bad, &map, &scratch));
    }
}
