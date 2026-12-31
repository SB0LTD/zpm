//! The debug information of an object file for Windows, as assembly text: `.debug$S` with the symbols
//! and lines, `.debug$T` with the types. Everything comes from a `model.Model`; the records are those
//! of `cv.sig`.
//!
//! The assembler makes what depends on code (`src/assembler/codeview.sig`): the text has `.cv_file`,
//! `.cv_func_id` and `.cv_loc` among the code, with the number of a function in `Model.functions` as
//! its id. A function the linker may drop has a `.debug$S` of its own that goes with it.
//!
//! A class is named by a forward reference wherever it is used, and written once with its members:
//! debuggers put the two together by name.

const std = @import("std");
const cv = @import("cv.sig");
const model = @import("model.sig");
const types = @import("types.sig");
const none = model.none;
const Basic = cv.Basic;

pub const Error = error{ NoSpace, TooLong, Invalid };

pub const Options = struct {
    w: *std.Io.Writer,
    cpu: cv.Cpu,
    /// What `.cv_file` gave each file; type entries name them by path. Index 0 is file 1.
    files: []const []const u8 = &.{},
    /// Room for the types. `memoryFor` is enough unless names are long; a caller tries again with
    /// more after `error.NoSpace`.
    mem: []align(16) u8,
};

pub fn memoryFor(m: *const model.Model) usize {
    var names: usize = 0;
    for (m.types) |*t| names += t.name.len + t.unique.len;
    for (m.members) |*x| names += x.name.len;
    for (m.functions) |*f| names += f.name.len + f.space.len;
    return (1 << 20) + 8 * names + 400 * (m.types.len + m.members.len + m.functions.len + m.params.len);
}

const Bump = struct {
    mem: []align(16) u8,
    pos: usize = 0,

    fn take(b: *Bump, comptime T: type, n: usize) Error![]T {
        const from = std.mem.alignForward(usize, b.pos, @alignOf(T));
        const len = std.math.mul(usize, n, @sizeOf(T)) catch return error.NoSpace;
        if (from > b.mem.len or len > b.mem.len - from) return error.NoSpace;
        b.pos = from + len;
        const p: [*]T = @ptrCast(@alignCast(b.mem.ptr + from));
        return p[0..n];
    }
};

pub fn write(m: *const model.Model, o: Options) Error!void {
    var bump: Bump = .{ .mem = o.mem };
    // Every type makes a few records at most, and so does every member function.
    const records = 5 * m.types.len + 4 * m.members.len + 4 * m.functions.len + 64;
    const known = try bump.take(u32, m.types.len);
    @memset(known, 0);
    const starts = try bump.take(u32, records);
    const hashes = try bump.take(u32, records);
    const slots = try bump.take(u32, std.math.ceilPowerOfTwo(usize, 2 * records) catch return error.NoSpace);
    const record = try bump.take(u8, cv.max_record + 16);
    // The members of one class.
    var most: usize = 0;
    for (m.types) |*t| {
        if (!t.isRecord() and t.kind != .enumeration) continue;
        most = @max(most, sizeOfMembers(m, t, 0));
    }
    const fields = try bump.take(u8, most + 64);
    const words = try bump.take(u32, 0x4000);
    const bytes = bump.mem[bump.pos..];
    var x: Writer = .{
        .m = m,
        .o = o,
        .word = if (o.cpu == .x64 or o.cpu == .arm64) 8 else 4,
        .known = known,
        .table = .init(bytes, starts, hashes, slots),
        .record = record,
        .fields = fields,
        .words = words,
    };
    try x.all();
}
/// Room for the field list of `t`: anonymous structs inside count too.
fn sizeOfMembers(m: *const model.Model, t: *const model.Type, depth: u32) usize {
    var n: usize = 0;
    for (m.members[t.first..][0..t.n]) |*y| {
        n += 40 + @min(y.name.len, cv.max_name);
        if (y.name.len == 0 and y.kind == .field and y.type != none and depth < 40 and m.types[y.type].isRecord()) n += sizeOfMembers(m, &m.types[y.type], depth + 1);
    }
    return n;
}

const Fix = struct {
    at: usize,
    what: union(enum) {
        /// Offset and section.
        address: []const u8,
        length: [2][]const u8,
    },
};

const Writer = struct {
    m: *const model.Model,
    o: Options,
    word: u8,
    /// Index of each type, or 0.
    known: []u32,
    table: types.Table,
    record: []u8,
    fields: []u8,
    words: []u32,
    label: u32 = 0,
    /// The section that is open is a new one of a group.
    apart: bool = false,

    fn print(x: *Writer, comptime fmt: []const u8, args: anytype) Error!void {
        x.o.w.print(fmt, args) catch return error.NoSpace;
    }
    fn name(x: *Writer, text: []const u8) Error!void {
        for (text) |c| switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '_', '.' => {},
            else => return x.print("\"{s}\"", .{text}),
        };
        try x.print("{s}", .{text});
    }

    fn all(x: *Writer) Error!void {
        const m = x.m;
        // Before the members of classes, which need the same memory as those of enumerations.
        for (0..m.types.len) |i| _ = try x.use(@intCast(i));
        try x.print("\t.section .debug$S,\"drD\"\n\t.p2align 2\n\t.long 4\n", .{});
        const top = try x.open(cv.Sub.symbols);
        try x.symbol(cv.compile3, .{ x.o.cpu, @as(u8, switch (m.language) {
            .c => 0,
            .cpp => 1,
        }), m.version, m.producer }, &.{});
        try x.close(top);
        for (m.functions, 0..) |*f, i| try x.function(f, @intCast(i));
        for (m.globals) |*g| {
            try x.enter(g.group);
            const s = try x.open(cv.Sub.symbols);
            try x.global(g);
            try x.close(s);
        }
        try x.enter("");
        const s = try x.open(cv.Sub.symbols);
        for (m.types, 0..) |*t, i| {
            const index = switch (t.kind) {
                .structure, .class, .@"union" => if (t.complete) try x.whole(@intCast(i)) else continue,
                .enumeration, .typedef => try x.use(@intCast(i)),
                else => continue,
            };
            // What has no name nobody looks for.
            if (t.name.len != 0) try x.symbol(cv.udt, .{ index, t.name }, &.{});
        }
        var strings: [5]u32 = undefined;
        for (&strings, [_][]const u8{ m.directory, m.producer, m.path, "", "" }) |*to, text| to.* = try x.add(cv.stringId, .{ 0, text });
        try x.symbol(cv.buildinfo, .{try x.add(cv.buildInfoId, .{@as([]const u32, &strings)})}, &.{});
        try x.close(s);
        if (x.o.files.len != 0) try x.print("\t.cv_filechecksums\n\t.cv_stringtable\n", .{});
        try x.print("\t.section .debug$T,\"drD\"\n\t.p2align 2\n\t.long 4\n", .{});
        var at: usize = 0;
        while (at < x.table.n) : (at += 4) {
            const first = at % 32 == 0;
            try x.print("{s}0x{x}{s}", .{ if (first) "\t.long " else ", ", cv.get(u32, x.table.bytes, at), if (at % 32 == 28 or at + 4 == x.table.n) "\n" else "" });
        }
    }

    // ── Sections, subsections and records ──

    /// Goes to the section for what belongs to `group`: the one of the file, or a new one.
    fn enter(x: *Writer, group: []const u8) Error!void {
        if (group.len == 0) {
            if (x.apart) try x.print("\t.section .debug$S,\"drD\"\n", .{});
            x.apart = false;
            return;
        }
        x.apart = true;
        try x.print("\t.section .debug$S,\"drD\",associative,", .{});
        try x.name(group);
        try x.print("\n\t.p2align 2\n\t.long 4\n", .{});
    }
    fn open(x: *Writer, kind: u32) Error!u32 {
        x.label += 1;
        const n = x.label;
        try x.print("\t.long {d}\n\t.long .Lcv_e{d}-.Lcv_b{d}\n.Lcv_b{d}:\n", .{ kind, n, n, n });
        return n;
    }
    fn close(x: *Writer, n: u32) Error!void {
        try x.print(".Lcv_e{d}:\n\t.p2align 2\n", .{n});
    }
    /// One symbol record. `fixes`: what only the assembler or the linker knows, in order.
    fn symbol(x: *Writer, comptime record: anytype, args: anytype, fixes: []const Fix) Error!void {
        var o: cv.Out = .init(x.record);
        try @call(.auto, record, .{&o} ++ args);
        const b = o.written();
        var at: usize = 0;
        for (fixes) |f| {
            try x.bytes(b[at..f.at]);
            switch (f.what) {
                .address => |label| {
                    try x.print("\t.secrel32 ", .{});
                    try x.name(label);
                    try x.print("\n\t.secidx ", .{});
                    try x.name(label);
                    try x.print("\n", .{});
                    at = f.at + 6;
                },
                .length => |y| {
                    try x.print("\t.long {s}-{s}\n", .{ y[1], y[0] });
                    at = f.at + 4;
                },
            }
        }
        try x.bytes(b[at..]);
    }
    fn bytes(x: *Writer, b: []const u8) Error!void {
        for (b, 0..) |c, i| try x.print("{s}{d}{s}", .{ if (i % 24 == 0) "\t.byte " else ",", c, if (i % 24 == 23 or i + 1 == b.len) "\n" else "" });
    }
    /// The index of a type or id record.
    fn add(x: *Writer, comptime record: anytype, args: anytype) Error!u32 {
        var o: cv.Out = .init(x.record);
        try @call(.auto, record, .{&o} ++ args);
        return x.table.add(o.written());
    }

    // ── Functions and variables ──

    fn function(x: *Writer, f: *const model.Function, id: u32) Error!void {
        const ty = try x.functionId(f);
        try x.enter(f.group);
        const s = try x.open(cv.Sub.symbols);
        const shown = try x.join(f.space, f.name);
        try x.symbol(cv.proc, .{cv.Proc{
            .global = f.external,
            .id = true,
            .code_size = 0,
            .debug_end = 0,
            .type = ty,
            .flags = @as(u8, if (f.optimized) cv.Proc.optimized else 0) | @as(u8, if (f.no_return) cv.Proc.no_return else 0),
            .name = shown,
        }}, &.{
            .{ .at = 16, .what = .{ .length = .{ f.start, f.end } } },
            .{ .at = 24, .what = .{ .length = .{ f.start, f.end } } },
            .{ .at = cv.Proc.offset_at, .what = .{ .address = f.start } },
        });
        if (f.frame) |y| {
            const from: cv.FrameBase = if (y.reg == x.stackPointer()) .stack else .frame;
            try x.symbol(cv.frameproc, .{cv.FrameProc{ .size = y.size, .saved_registers = y.saved, .locals = from, .params = from }}, &.{});
        }
        try x.block(f, 0, 0);
        try x.symbol(cv.end, .{cv.S.proc_id_end}, &.{});
        try x.close(s);
        try x.print("\t.cv_linetable {d}, {s}, {s}\n", .{ id, f.start, f.end });
    }
    /// By its DWARF number.
    fn stackPointer(x: *const Writer) u32 {
        return switch (x.o.cpu) {
            .x86 => 4,
            .x64 => 7,
            .arm64 => 31,
            .arm => 13,
        };
    }
    /// `space::name`, in a part of the memory for field lists: nobody uses it at the same time.
    fn join(x: *Writer, space: []const u8, last: []const u8) Error![]const u8 {
        if (space.len == 0) return last;
        const to = std.mem.sliceAsBytes(x.words);
        return std.fmt.bufPrint(to, "{s}::{s}", .{ cv.cut(space), last }) catch last;
    }

    fn functionId(x: *Writer, f: *const model.Function) Error!u32 {
        const m = x.m;
        const plain: model.Type = .{ .kind = .function };
        const t: *const model.Type = if (f.type != none) &m.types[f.type] else &plain;
        if (f.class != none) {
            const class = try x.use(f.class);
            return x.add(cv.memberFuncId, .{ class, try x.methodType(t, class, f.this, f.constructor), f.name });
        }
        const space: u32 = if (f.space.len == 0) 0 else try x.add(cv.stringId, .{ 0, f.space });
        const ty = if (f.type != none) try x.use(f.type) else try x.functionType(t);
        return x.add(cv.funcId, .{ space, ty, f.name });
    }

    fn block(x: *Writer, f: *const model.Function, scope: u32, depth: u32) Error!void {
        const m = x.m;
        const mine = m.variables[f.first..][0..f.n];
        for (mine) |*y| if (y.scope == scope) try x.variable(y);
        // Deeper than anybody looks.
        if (depth == 200) return;
        const scopes = m.scopes[f.first_scope..][0..f.scopes];
        for (scopes, 0..) |*s, i| {
            if (s.parent != scope or i == scope) continue;
            const inner: u32 = @intCast(i);
            const has = for (mine) |*y| {
                if (y.scope == inner) break true;
            } else false;
            // A record has one range only. In code that is in pieces the variables stand in the
            // block around it, as those of a block without variables of its own do.
            if (!has or s.n != 1) {
                try x.block(f, inner, depth + 1);
                continue;
            }
            const r = m.ranges[s.first];
            try x.symbol(cv.block32, .{ 0, 0, 0, "" }, &.{
                .{ .at = 12, .what = .{ .length = .{ r.start, r.end } } },
                .{ .at = cv.block_offset_at, .what = .{ .address = r.start } },
            });
            try x.block(f, inner, depth + 1);
            try x.symbol(cv.end, .{cv.S.end}, &.{});
        }
    }
    fn variable(x: *Writer, y: *const model.Variable) Error!void {
        const ty = try x.use(y.type);
        switch (y.place) {
            .static => |link| return x.symbol(cv.data32, .{ cv.S.ldata32, ty, 0, 0, y.name }, &.{.{ .at = cv.data_offset_at, .what = .{ .address = link } }}),
            .memory, .behind => |at| if (x.o.cpu.register(at.reg)) |reg| if (std.math.cast(i32, at.off)) |off| {
                // A debugger looks at what a reference refers to.
                const of = if (y.place == .behind) try x.add(cv.reference, .{ ty, x.word }) else ty;
                return x.symbol(cv.regrel32, .{ off, of, reg, y.name }, &.{});
            },
            .pieces => |v| if (try x.pieces(y, ty, v)) return,
            .gone => {},
        }
        try x.symbol(cv.local, .{ ty, @as(u16, if (y.parameter) cv.Local.param else 0) | cv.Local.optimized_out, y.name }, &.{});
    }
    /// A variable that moves; false: it is nowhere that these records can name, which are constants and
    /// addresses that no register holds.
    fn pieces(x: *Writer, y: *const model.Variable, ty: u32, v: model.Pieces) Error!bool {
        const m = x.m;
        var begun = false;
        for (m.pieces[v.first..][0..v.n]) |*p| {
            const entire = p.off == 0 and p.size >= v.size;
            if (p.start >= p.end or p.off > 0xfff or (v.behind and !entire)) continue;
            const from: struct { u16, ?i32 } = switch (p.at) {
                .register => |r| .{ x.o.cpu.part(r, p.size) orelse continue, null },
                .memory => |at| .{ x.o.cpu.register(at.reg) orelse continue, std.math.cast(i32, at.off) orelse continue },
                .value, .address, .symbol, .through => continue,
            };
            if (!begun) {
                const of = if (v.behind) try x.add(cv.reference, .{ ty, x.word }) else ty;
                try x.symbol(cv.local, .{ of, @as(u16, if (y.parameter) cv.Local.param else 0), y.name }, &.{});
                begun = true;
            }
            try x.print("\t.cv_def_range {s} {s}, ", .{ m.points[p.start].label, m.points[p.end].label });
            if (from[1]) |off| {
                // The flags of a part: that it is one, and where it begins.
                const flags: u32 = if (entire) 0 else (p.off << 4) | 1;
                try x.print("reg_rel, {d}, {d}, {d}\n", .{ from[0], flags, off });
            } else if (entire) try x.print("reg, {d}\n", .{from[0]}) else try x.print("subfield_reg, {d}, {d}\n", .{ from[0], p.off });
        }
        return begun;
    }
    fn global(x: *Writer, g: *const model.Global) Error!void {
        const kind = if (g.thread_local)
            (if (g.external) cv.S.gthread32 else cv.S.lthread32)
        else
            (if (g.external) cv.S.gdata32 else cv.S.ldata32);
        try x.symbol(cv.data32, .{ kind, try x.use(g.type), 0, 0, g.name }, &.{.{ .at = cv.data_offset_at, .what = .{ .address = g.link } }});
    }

    // ── Types ──

    /// The index of type `t`; of a class that of its forward reference.
    fn use(x: *Writer, t: u32) Error!u32 {
        if (t == none) return Basic.void_;
        if (x.known[t] == 0) x.known[t] = try x.make(&x.m.types[t]);
        return x.known[t];
    }
    fn make(x: *Writer, t: *const model.Type) Error!u32 {
        const m = x.m;
        switch (t.kind) {
            .base => return x.basic(t),
            .pointer, .reference, .rvalue_reference, .member_pointer => return x.pointer(t, false, false),
            .qualified => {
                // A pointer has it in itself.
                if (t.of != none) switch (m.types[t.of].kind) {
                    .pointer, .member_pointer => return x.pointer(&m.types[t.of], t.is_const, t.is_volatile),
                    // An array is as its elements are.
                    else => {},
                };
                return x.add(cv.modifier, .{ try x.use(t.of), t.is_const, t.is_volatile });
            },
            .atomic, .typedef => return x.use(t.of),
            .array, .vector => return x.add(cv.array, .{ try x.use(t.of), x.sizeType(), t.size, "" }),
            .function => return x.functionType(t),
            .structure, .class, .@"union" => return x.add(cv.aggregate, .{cv.Udt{
                .kind = leafOf(t),
                .property = cv.Property.forward,
                .name = nameOf(t),
                .unique = uniqueOf(t),
            }}),
            .enumeration => {
                var list: u32 = 0;
                var count: u16 = 0;
                if (t.complete) {
                    var f: cv.Fields = .init(x.fields);
                    for (m.members[t.first..][0..t.n]) |*y| try f.enumerate(switch (y.value) {
                        .u => |v| .{ .u = v },
                        .i => |v| .{ .i = v },
                    }, y.name);
                    count = f.members();
                    list = try x.finish(&f);
                }
                return x.add(cv.aggregate, .{cv.Udt{
                    .kind = cv.LF.@"enum",
                    .members = count,
                    .property = if (t.complete) 0 else cv.Property.forward,
                    .underlying = try x.use(t.of),
                    .fields = list,
                    .name = nameOf(t),
                    .unique = uniqueOf(t),
                }});
            },
        }
    }
    fn sizeType(x: *const Writer) u32 {
        return if (x.word == 8) Basic.@"u64" else Basic.ulong;
    }
    fn leafOf(t: *const model.Type) u16 {
        return switch (t.kind) {
            .class => cv.LF.class,
            .@"union" => cv.LF.@"union",
            else => cv.LF.structure,
        };
    }
    fn nameOf(t: *const model.Type) []const u8 {
        return if (t.name.len != 0) t.name else "<unnamed-tag>";
    }
    fn uniqueOf(t: *const model.Type) []const u8 {
        return t.unique;
    }
    fn basic(x: *Writer, t: *const model.Type) Error!u32 {
        const known: ?u32 = switch (t.encoding) {
            .boolean => switch (t.size) {
                1 => Basic.bool8,
                2 => 0x31,
                4 => 0x32,
                8 => 0x33,
                else => null,
            },
            .char => Basic.real_char,
            .signed_char => Basic.char,
            .unsigned_char => Basic.uchar,
            .signed => if (t.long and t.size == 4) Basic.long else Basic.integer(t.size, true),
            .unsigned => if (t.long and t.size == 4) Basic.ulong else Basic.integer(t.size, false),
            .utf => switch (t.size) {
                1 => Basic.char8,
                2 => Basic.char16,
                4 => Basic.char32,
                else => null,
            },
            .wide => if (t.size == 2) Basic.wchar else Basic.integer(t.size, true),
            .float => switch (t.size) {
                2 => Basic.@"f16",
                4 => Basic.@"f32",
                8 => Basic.@"f64",
                10, 12 => Basic.@"f80",
                16 => if (x.o.cpu == .arm64) Basic.@"f128" else Basic.@"f80",
                else => null,
            },
            .complex => switch (t.size) {
                8 => Basic.complex32,
                16 => Basic.complex64,
                24, 32 => if (x.o.cpu == .arm64) Basic.complex128 else Basic.complex80,
                else => null,
            },
            .nullptr => Basic.nullptr,
            .unknown => null,
        };
        return known orelse x.add(cv.array, .{ Basic.uchar, x.sizeType(), t.size, "" });
    }
    fn pointer(x: *Writer, t: *const model.Type, is_const: bool, is_volatile: bool) Error!u32 {
        const m = x.m;
        var p: cv.Pointer = .{
            .size = x.word,
            .is_const = is_const,
            .is_volatile = is_volatile,
            .mode = switch (t.kind) {
                .reference => .reference,
                .rvalue_reference => .rvalue_reference,
                .member_pointer => .member,
                else => .pointer,
            },
        };
        var to: u32 = undefined;
        if (t.kind == .member_pointer) {
            p.size = @intCast(@min(t.size, 63));
            p.wide = x.word == 8;
            p.class = try x.use(t.class);
            if (t.of != none and m.types[t.of].kind == .function) {
                p.mode = .member_function;
                to = try x.methodType(&m.types[t.of], p.class, none, false);
            } else to = try x.use(t.of);
        } else to = try x.use(t.of);
        return x.add(cv.anyPointer, .{ to, p });
    }
    /// The list of the parameters, and how many.
    fn parameters(x: *Writer, t: *const model.Type) Error!struct { u32, u16 } {
        const params = x.m.params[t.first..][0..t.n];
        // More than a record holds.
        if (params.len + 1 > 0x3f00) return error.TooLong;
        // Their types first: these may need the same memory.
        for (params) |p| _ = try x.use(p);
        for (params, x.words[0..params.len]) |p, *to| to.* = try x.use(p);
        var n = params.len;
        if (t.variadic) {
            // An argument without a type: more may follow.
            x.words[n] = Basic.none;
            n += 1;
        }
        return .{ try x.add(cv.list, .{ cv.LF.arglist, @as([]const u32, x.words[0..n]) }), @intCast(n) };
    }
    fn functionType(x: *Writer, t: *const model.Type) Error!u32 {
        const returns = try x.use(t.of);
        const list, const n = try x.parameters(t);
        return x.add(cv.procedure, .{ returns, n, list });
    }
    fn methodType(x: *Writer, t: *const model.Type, class: u32, this: u32, constructor: bool) Error!u32 {
        const returns = try x.use(t.of);
        const of_this = if (this == none) Basic.none else try x.use(this);
        const list, const n = try x.parameters(t);
        return x.add(cv.memberFunction, .{cv.Method{ .returns = returns, .class = class, .this = of_this, .is_constructor = constructor, .params = n, .arglist = list }});
    }

    /// The record with the members of a class.
    fn whole(x: *Writer, number: u32) Error!u32 {
        const t = &x.m.types[number];
        var f: cv.Fields = .init(x.fields);
        var property: u16 = 0;
        try x.members(number, t, &f, 0, &property, 0);
        const count = f.members();
        const list = try x.finish(&f);
        const index = try x.add(cv.aggregate, .{cv.Udt{
            .kind = leafOf(t),
            .members = count,
            .property = property,
            .fields = list,
            .size = t.size,
            .name = nameOf(t),
            .unique = uniqueOf(t),
        }});
        if (t.file != 0 and t.file <= x.o.files.len) {
            const file = try x.add(cv.stringId, .{ 0, x.o.files[t.file - 1] });
            _ = try x.add(cv.udtSourceLine, .{ index, file, t.line });
        }
        return index;
    }
    /// Those of `t`, which is class `owner` or a struct without a name inside of it.
    fn members(x: *Writer, owner: u32, t: *const model.Type, f: *cv.Fields, ahead: u64, property: *u16, depth: u32) Error!void {
        const m = x.m;
        const mine = m.members[t.first..][0..t.n];
        for (mine, 0..) |*y, i| {
            const access: cv.Access = switch (y.access) {
                .private => .private,
                .protected => .protected,
                .public => .public,
            };
            switch (y.kind) {
                .field => {
                    if (y.name.len == 0 and y.type != none and m.types[y.type].isRecord() and depth < 40) {
                        // What is in a struct without a name is in the one around it.
                        try x.members(owner, &m.types[y.type], f, ahead + y.offset, property, depth + 1);
                    } else try f.data(access, try x.use(y.type), ahead + y.offset, y.name);
                },
                .bits => {
                    if (y.bits == 0 or y.name.len == 0) continue;
                    const unit = 8 * (if (y.type != none) x.scalarSize(y.type) else 4);
                    if (unit == 0) continue;
                    const place = splitBits(y.bit, y.bits, unit) orelse continue;
                    const ty = try x.add(cv.bitfield, .{ try x.use(y.type), @as(u8, @intCast(y.bits)), place.position });
                    try f.data(access, ty, ahead + place.offset, y.name);
                },
                .base => try f.base(access, try x.use(y.type), ahead + y.offset),
                .virtual_base => {
                    const offsets = try x.add(cv.anyPointer, .{ try x.add(cv.modifier, .{ Basic.@"i32", true, false }), cv.Pointer{ .size = x.word } });
                    try f.virtualBase(access, false, try x.use(y.type), offsets, ahead + y.bit / 8, y.offset);
                },
                .static => try f.staticData(access, try x.use(y.type), y.name),
                .table => {
                    // How many functions it has only the C++ library of Microsoft wants to know.
                    const shape = try x.add(cv.tableShape, .{@as(u16, @intCast(@min(y.offset, 0xfff)))});
                    try f.virtualTable(try x.add(cv.anyPointer, .{ shape, cv.Pointer{ .size = x.word } }));
                },
                .method => {
                    if (y.constructor) property.* |= cv.Property.constructor;
                    // All of one name stand where the first one is.
                    const seen = for (mine[0..i]) |*z| {
                        if (z.kind == .method and std.mem.eql(u8, z.name, y.name)) break true;
                    } else false;
                    if (seen) continue;
                    var n: u32 = 0;
                    for (mine[i..]) |*z| n += @intFromBool(z.kind == .method and std.mem.eql(u8, z.name, y.name));
                    if (n == 1) {
                        try f.method(try x.overload(owner, y), y.name);
                        continue;
                    }
                    var o: [max_overloads]cv.Overload = undefined;
                    var k: u16 = 0;
                    for (mine[i..]) |*z| {
                        if (z.kind != .method or !std.mem.eql(u8, z.name, y.name)) continue;
                        // Nobody asks for the rest.
                        if (k == o.len) break;
                        o[k] = try x.overload(owner, z);
                        k += 1;
                    }
                    try f.methods(k, try x.add(cv.methodList, .{@as([]const cv.Overload, o[0..k])}), y.name);
                },
                .enumerator => return error.Invalid,
            }
        }
    }
    const max_overloads = 256;
    fn overload(x: *Writer, owner: u32, y: *const model.Member) Error!cv.Overload {
        const access: cv.Access = switch (y.access) {
            .private => .private,
            .protected => .protected,
            .public => .public,
        };
        const class = try x.use(owner);
        const plain: model.Type = .{ .kind = .function };
        return .{
            .attributes = cv.methodAttributes(access, if (y.static) .static else if (y.virtual) .virtual else .plain, y.artificial),
            .type = try x.methodType(if (y.type != none) &x.m.types[y.type] else &plain, class, y.this, y.constructor),
        };
    }
    fn scalarSize(x: *const Writer, t: u32) u64 {
        var i = t;
        while (i != none) {
            const y = &x.m.types[i];
            switch (y.kind) {
                .qualified, .atomic, .typedef => i = y.of,
                .enumeration => return if (y.size != 0) y.size else 4,
                else => return @min(y.size, 16),
            }
        }
        return 0;
    }
    /// Writes a list of fields and gives its index.
    fn finish(x: *Writer, f: *const cv.Fields) Error!u32 {
        if (f.count == 0) return x.add(emptyList, .{});
        var split = f.split();
        var last: ?u32 = null;
        while (true) {
            var o: cv.Out = .init(x.record);
            if (!try f.next(&split, &o, last)) return last.?;
            last = try x.table.add(o.written());
        }
    }
    fn emptyList(o: *cv.Out) cv.Error!void {
        const r = try cv.begin(o, cv.LF.fieldlist);
        try cv.endType(o, r);
    }
};

/// The unit of memory that has the bits, which begin `bit` bits into the object, and where in it they
/// are. Null: they cross its end, which only packed structs do; there is no way to say that.
fn splitBits(bit: u64, bits: u32, unit: u64) ?struct { offset: u64, position: u8 } {
    if (bits > unit) return null;
    const at = bit / unit;
    const position = bit % unit;
    if (position + bits <= unit) return .{ .offset = at * unit / 8, .position = @intCast(position) };
    if (bit % 8 + bits <= unit) return .{ .offset = bit / 8, .position = @intCast(bit % 8) };
    return null;
}

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test splitBits {
    try expectEqual(4, splitBits(35, 3, 32).?.offset);
    try expectEqual(3, splitBits(35, 3, 32).?.position);
    try expectEqual(3, splitBits(30, 8, 32).?.offset);
    try expectEqual(6, splitBits(30, 8, 32).?.position);
    try expect(splitBits(31, 32, 32) == null);
}

/// The bytes that `.byte` and `.long` with numbers make, for tests; other directives are left out.
fn bytesOf(text: []const u8, section: []const u8, out: []u8) ![]u8 {
    var n: usize = 0;
    var on = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "\t.section ")) {
            on = std.mem.startsWith(u8, line["\t.section ".len..], section);
            continue;
        }
        if (!on) continue;
        const long = std.mem.startsWith(u8, line, "\t.long ");
        if (!long and !std.mem.startsWith(u8, line, "\t.byte ")) continue;
        var parts = std.mem.splitScalar(u8, line[7..], ',');
        while (parts.next()) |part| {
            const v = std.fmt.parseInt(u32, std.mem.trim(u8, part, " "), 0) catch 0;
            const len: usize = if (long) 4 else 1;
            if (out.len - n < len) return error.NoSpace;
            if (long) std.mem.writeInt(u32, out[n..][0..4], v, .little) else out[n] = @intCast(v);
            n += len;
        }
    }
    return out[0..n];
}

test "functions, blocks, variables and types" {
    const all = [_]model.Type{
        .{ .kind = .base, .name = "int", .size = 4, .encoding = .signed }, // 0
        .{ .kind = .class, .name = "shop::Box", .size = 16, .first = 0, .n = 7, .file = 1, .line = 3 }, // 1
        .{ .kind = .pointer, .of = 1, .size = 8 }, // 2
        .{ .kind = .function, .of = 0, .first = 0, .n = 1 }, // 3
        .{ .kind = .structure, .unique = "a.cpp:1", .size = 8, .first = 7, .n = 1 }, // 4
        .{ .kind = .enumeration, .name = "Color", .of = 0, .size = 4, .first = 8, .n = 2 }, // 5
        .{ .kind = .structure, .name = "Base", .complete = false }, // 6
        .{ .kind = .qualified, .of = 2, .is_const = true }, // 7
        .{ .kind = .typedef, .name = "number", .of = 0 }, // 8
    };
    const parts = [_]model.Member{
        .{ .kind = .base, .type = 6 },
        .{ .kind = .field, .type = 4, .offset = 8 },
        .{ .kind = .bits, .name = "b", .type = 0, .offset = 12, .bit = 97, .bits = 3, .access = .private },
        .{ .kind = .method, .name = "add", .type = 3, .this = 7 },
        .{ .kind = .method, .name = "add", .type = 3, .static = true },
        .{ .kind = .method, .name = "Box", .type = 3, .this = 7, .constructor = true },
        .{ .kind = .static, .name = "made", .type = 0 },
        .{ .kind = .field, .name = "inner", .type = 0 },
        .{ .kind = .enumerator, .name = "red", .value = .{ .i = -1 } },
        .{ .kind = .enumerator, .name = "green", .value = .{ .i = 7 } },
    };
    const m: model.Model = .{
        .language = .cpp,
        .path = "a.cpp",
        .types = &all,
        .members = &parts,
        .params = &.{2},
        .functions = &.{
            .{ .name = "run", .space = "shop", .link = "?run", .external = true, .type = 3, .start = ".Lb", .end = ".Le", .frame = .{ .size = 40, .saved = 8, .reg = 7 }, .scopes = 2, .n = 4 },
            .{ .name = "add", .link = "add", .external = false, .type = 3, .class = 1, .this = 7, .start = ".Lb2", .end = ".Le2", .group = "add", .scopes = 1, .first_scope = 0 },
        },
        .scopes = &.{ .{}, .{ .parent = 0, .n = 1 } },
        .ranges = &.{.{ .start = ".L1", .end = ".L2" }},
        .variables = &.{
            .{ .name = "p", .type = 2, .parameter = true, .place = .{ .memory = .{ .reg = 7, .off = 24 } } },
            .{ .name = "i", .type = 0, .scope = 1, .place = .{ .behind = .{ .reg = 6, .off = -8 } } },
            .{ .name = "o", .type = 0, .place = .gone },
            .{ .name = "m", .type = 0, .place = .{ .pieces = .{ .first = 0, .n = 3, .size = 4 } } },
        },
        .points = &.{ .{ .label = ".L1" }, .{ .label = ".L2" } },
        .pieces = &.{
            .{ .start = 0, .end = 1, .off = 0, .size = 4, .at = .{ .register = 3 } },
            .{ .start = 0, .end = 1, .off = 2, .size = 2, .at = .{ .register = 9 } },
            .{ .start = 0, .end = 1, .off = 2, .size = 2, .at = .{ .memory = .{ .reg = 7, .off = 40 } } },
        },
        .globals = &.{.{ .name = "shop::last", .link = "last", .type = 5, .external = true }},
    };
    var text: [64 << 10]u8 = undefined;
    var w: std.Io.Writer = .fixed(&text);
    const S = struct {
        var mem: [1 << 20]u8 align(16) = undefined;
    };
    try write(&m, .{ .w = &w, .cpu = .x64, .files = &.{"C:\\a.cpp"}, .mem = &S.mem });
    for ([_][]const u8{
        "\t.section .debug$S,\"drD\",associative,add\n\t.p2align 2\n\t.long 4\n",
        "\t.cv_linetable 0, .Lb, .Le\n",
        "\t.long .L2-.L1\n\t.secrel32 .L1\n\t.secidx .L1\n",
        "\t.secrel32 last\n\t.secidx last\n",
        "\t.cv_def_range .L1 .L2, reg, 20\n\t.cv_def_range .L1 .L2, subfield_reg, 353, 2\n\t.cv_def_range .L1 .L2, reg_rel, 335, 33, 40\n",
        "\t.cv_filechecksums\n\t.cv_stringtable\n",
    }) |part| if (std.mem.indexOf(u8, w.buffered(), part) == null) {
        std.debug.print("no '{s}' in:\n{s}\n", .{ part, w.buffered() });
        return error.TestUnexpectedResult;
    };

    // Every record is whole and only names those before it.
    var buf: [16 << 10]u8 = undefined;
    const records = try bytesOf(w.buffered(), ".debug$T", &buf);
    var pos: usize = 4;
    var index: u32 = cv.first_index;
    var classes: u32 = 0;
    var fields: u32 = 0;
    while (pos < records.len) : (index += 1) {
        const record = records[pos..][0 .. @as(usize, cv.get(u16, records, pos)) + 2];
        const Before = struct {
            record: []const u8,
            index: u32,
            bad: bool = false,
            pub fn at(b: *@This(), i: usize) void {
                if (cv.get(u32, b.record, i) >= b.index) b.bad = true;
            }
        };
        var before: Before = .{ .record = record, .index = index };
        try cv.typeIndices(record, &before);
        try expect(!before.bad);
        switch (cv.get(u16, record, 2)) {
            cv.LF.class => if (cv.get(u16, record, 6) & cv.Property.forward == 0) {
                classes += 1;
                // Base, the field of the struct without a name, bits, two of `add`, Box and `made`.
                try expectEqual(7, cv.get(u16, record, 4));
                try expect(cv.get(u16, record, 6) & cv.Property.constructor != 0);
            },
            cv.LF.fieldlist => fields += 1,
            else => {},
        }
        pos += record.len;
    }
    try expectEqual(records.len, pos);
    try expectEqual(1, classes);
    try expectEqual(3, fields);
}
