//! @zpm/cxx: what a debugger wants to know, as DWARF 4 in assembly text: the functions of the file
//! with their code, their parameters and variables with the places those have in the frame, the
//! variables of the program, and every type they lead to. The lines come from the backend, which
//! writes `.loc` for each instruction (`ir.Inst.loc`); the assembler makes their table.
//!
//! The backend calls `Debug.function` when the code of a function is written, `Module` calls
//! `Debug.variable` for each variable and `Debug.write` at the end. Until then only names and
//! numbers are kept.
//!
//! What stands in a namespace gets that namespace around it, each time anew: debuggers put those of
//! the same name together. A class inside of another is written next to it, as `Outer::Inner`. Only
//! members whose code is in this file are listed in a class, besides its bases and fields. The
//! variables of all blocks of a function stand in one list. In optimized code only those have a
//! place that still live in memory.

const std = @import("std");
const ir = @import("opt").ir;
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const lambda = @import("lambda.sig");
const layout = @import("layout.sig");
const vtable = @import("vtable.sig");
const module = @import("module.sig");
const lower = @import("lower.sig");
const wasm_calls = @import("wasm_calls.sig");

const none = base.none;
const Error = lower.Error;
const Type = types.Type;
const Module = module.Module;

pub const Place = struct { file: u32, line: u32 };

pub const Config = struct {
    /// Types and variables too, not only functions.
    types: bool = true,
    ctx: *anyopaque,
    /// The number `.file` gave the file a position is in, and the line; null: it is in none.
    place: *const fn (ctx: *anyopaque, loc: u32) Error!?Place,
};

const Item = struct {
    kind: enum { function, variable },
    decl: u32,
    link: []const u8,
    external: bool,
    /// Of a function: labels, and its variables in `locals`.
    start: []const u8 = "",
    end: []const u8 = "",
    first: u32 = 0,
    count: u32 = 0,
    /// WebAssembly: the local that the places of its variables count from.
    frame: u32 = none,
    /// Next one that is a member of the same class.
    next: u32 = none,
    thread_local: bool = false,
};

const Local = struct {
    /// none: `this`.
    decl: u32,
    how: How,
    from: ir.Anchor = .{},

    const How = enum {
        gone,
        there,
        /// There is its address.
        behind,
    };
};

// Numbers of DWARF.
const Tag = enum(u8) {
    array = 0x01,
    enumeration = 0x04,
    parameter = 0x05,
    member = 0x0d,
    pointer = 0x0f,
    reference = 0x10,
    compile_unit = 0x11,
    structure = 0x13,
    subroutine = 0x15,
    @"union" = 0x17,
    unspecified_parameters = 0x18,
    inheritance = 0x1c,
    member_pointer = 0x1f,
    subrange = 0x21,
    base = 0x24,
    constant = 0x26,
    enumerator = 0x28,
    subprogram = 0x2e,
    variable = 0x34,
    @"volatile" = 0x35,
    namespace = 0x39,
    unspecified = 0x3b,
    rvalue_reference = 0x42,
    atomic = 0x47,
};
const At = enum(u16) {
    location = 0x02,
    name = 0x03,
    byte_size = 0x0b,
    bit_size = 0x0d,
    stmt_list = 0x10,
    low_pc = 0x11,
    high_pc = 0x12,
    language = 0x13,
    const_value = 0x1c,
    containing_type = 0x1d,
    accessibility = 0x32,
    artificial = 0x34,
    count = 0x37,
    data_member_location = 0x38,
    decl_file = 0x3a,
    decl_line = 0x3b,
    declaration = 0x3c,
    encoding = 0x3e,
    external = 0x3f,
    frame_base = 0x40,
    specification = 0x47,
    type = 0x49,
    virtuality = 0x4c,
    ranges = 0x55,
    data_bit_offset = 0x6b,
    enum_class = 0x6d,
    linkage_name = 0x6e,
    export_symbols = 0x89,
    vector = 0x2107,
};
const op_addr = 0x03;
const op_deref = 0x06;
const op_consts = 0x11;
const op_dup = 0x12;
const op_fbreg = 0x91;
const op_stack_value = 0x9f;
/// Followed by 0 and the number of a local.
const op_wasm_location = 0xed;
const op_plus = 0x22;
const op_breg = 0x70;
const op_call_frame_cfa = 0x9c;

const Expression = struct {
    bytes: [32]u8 = undefined,
    len: u8 = 0,
    /// The address of this follows.
    link: ?[]const u8 = null,

    fn byte(x: *Expression, b: u8) void {
        x.bytes[x.len] = b;
        x.len += 1;
    }
    fn signed(x: *Expression, value: i64) void {
        var v = value;
        while (true) {
            const low: u8 = @intCast(v & 0x7f);
            v >>= 7;
            const last = (v == 0 and low & 0x40 == 0) or (v == -1 and low & 0x40 != 0);
            x.byte(if (last) low else low | 0x80);
            if (last) return;
        }
    }
    /// No register that anything counts from has a number above 31.
    fn at(from: ir.Anchor) Expression {
        var x: Expression = .{};
        x.byte(op_breg + @as(u8, @intCast(from.reg)));
        x.signed(from.off);
        return x;
    }
};

const Value = union(enum) {
    flag,
    byte: u8,
    half: u16,
    number: u64,
    signed: i64,
    text: []const u8,
    /// Number of a type; declaration of a member.
    type: u32,
    member: u32,
    address: []const u8,
    /// Bytes between two labels.
    length: [2][]const u8,
    offset: []const u8,
    expression: Expression,

    fn form(v: Value) u32 {
        return switch (v) {
            .flag => 0x19,
            .byte => 0x0b,
            .half => 0x05,
            .number => 0x0f,
            .signed => 0x0d,
            .text => 0x08,
            .type, .member => 0x13,
            .address => 0x01,
            .length => 0x06,
            .offset => 0x17,
            .expression => 0x18,
        };
    }
};

/// One entry before it is written.
const Entry = struct {
    tag: Tag,
    children: bool = false,
    n: u32 = 0,
    at: [14]At = undefined,
    values: [14]Value = undefined,

    fn add(e: *Entry, a: At, v: Value) void {
        e.at[e.n] = a;
        e.values[e.n] = v;
        e.n += 1;
    }
};

pub const Debug = struct {
    c: Config,
    items: base.List(Item),
    locals: base.List(Local),
    /// Types that have a number, and the numbers.
    wanted: base.List(Type),
    numbers: module.Table,
    /// Class to its first member in `items`.
    members: module.Table,
    /// Members whose declaration is written.
    declared: module.Table,
    /// Shapes of entries: how many words follow, tag * 2 + children, pairs (attribute, form).
    shapes: base.List(u32),

    pub fn init(a: *base.Arena, c: Config, k: module.Caps) base.Error!Debug {
        return .{
            .c = c,
            .items = try .init(a, k.globals),
            .locals = try .init(a, k.syms),
            .wanted = try .init(a, k.globals),
            .numbers = try .init(a, k.globals),
            .members = try .init(a, k.globals),
            .declared = try .init(a, k.globals),
            .shapes = try .init(a, 20_000),
        };
    }

    /// The code of the function in `l` is written and stands between two labels, which stay.
    /// `keeps`: the register that has the value of the stack pointer in a function that moves
    /// that one, for backends that need one.
    pub fn function(d: *Debug, l: *lower.Lower, start: []const u8, end: []const u8, keeps: ?u32) Error!void {
        const m = l.m;
        const first = d.locals.len;
        var slots = l.f.slots_at;
        var frame = l.f.frame_at;
        if (keeps) |g| {
            // Both may be found from the stack pointer.
            if (frame.reg == slots.reg) frame.reg = g;
            slots.reg = g;
        }
        // The variables of a coroutine are in its frame, which nobody describes yet.
        const shown = d.c.types and l.g.what != .coroutine;
        if (shown and l.this_slot != none) {
            _ = try d.locals.add(slot(l, none, .there, l.this_slot, slots));
        }
        if (shown) for (m.local_list.slice()) |x| {
            const y = m.u.decl(x.decl);
            if (y.name == none or (y.kind != .variable and y.kind != .parameter)) continue;
            _ = try d.locals.add(switch (x.where) {
                .slot => |s| slot(l, x.decl, .there, s, slots),
                .pointer => |s| slot(l, x.decl, if (m.u.types.isRef(y.ty)) .there else .behind, s, slots),
                .caller => |off| .{ .decl = x.decl, .how = if (frame.reg != none) .there else .gone, .from = .{ .reg = frame.reg, .off = frame.off + off } },
            });
        };
        _ = try d.items.add(.{
            .kind = .function,
            .decl = if (l.g.what == .function) l.g.decl else none,
            .link = l.g.link,
            .external = !l.g.isLocal(),
            .start = start,
            .end = end,
            .first = first,
            .count = d.locals.len - first,
            .frame = if (isWasm(m)) slots.reg else none,
        });
    }
    fn slot(l: *const lower.Lower, decl: u32, how: Local.How, s: u32, from: ir.Anchor) Local {
        const x = &l.f.slots[s];
        if (from.reg == none or !x.used) return .{ .decl = decl, .how = .gone };
        return .{ .decl = decl, .how = how, .from = .{ .reg = from.reg, .off = from.off + x.off } };
    }
    fn isWasm(m: *const Module) bool {
        return wasm_calls.facts(m) != null;
    }

    pub fn variable(d: *Debug, g: *const module.Global) Error!void {
        if (!d.c.types or g.decl == none) return;
        _ = try d.items.add(.{ .kind = .variable, .decl = g.decl, .link = g.link, .external = !g.isLocal(), .thread_local = g.thread_local });
    }

    // ---- the sections ----

    pub fn write(d: *Debug, m: *Module) Error!void {
        const l = local(m);
        const u = m.u;
        for (d.items.slice(), 0..) |*x, i| {
            if (x.decl == none) continue;
            const c = u.memberOf(x.decl) orelse continue;
            if (d.members.get(c)) |old| x.next = old;
            try d.members.put(c, @intCast(i));
        }
        try section(m, "debug_line");
        try m.print("{s}debug_line0:\n", .{l});
        try section(m, "debug_abbrev");
        try m.print("{s}debug_abbrev0:\n", .{l});
        try section(m, "debug_ranges");
        try m.print("{s}debug_ranges0:\n", .{l});
        for (d.items.slice()) |x| if (x.kind == .function) try m.print("\t{s} {s}, {s}\n", .{ m.wordName(), x.start, x.end });
        try m.print("\t{s} 0, 0\n", .{m.wordName()});

        try section(m, "debug_info");
        try m.print("{s}debug_info0:\n\t.long {s}debug_info2-{s}debug_info1\n{s}debug_info1:\n\t.short 4\n", .{ l, l, l, l });
        try offset(m, "debug_abbrev0");
        try m.print("\t.byte {d}\n", .{m.wordSize()});
        var e: Entry = .{ .tag = .compile_unit, .children = true };
        // C++14; the later ones have no number in this version.
        e.add(.language, .{ .half = 0x21 });
        e.add(.name, .{ .text = m.path });
        e.add(.stmt_list, .{ .offset = "debug_line0" });
        e.add(.low_pc, .{ .address = "0" });
        e.add(.ranges, .{ .offset = "debug_ranges0" });
        try d.put(m, &e);
        for (d.items.slice()) |*x| {
            m.work.pos = 0;
            switch (x.kind) {
                .function => try d.functionEntry(m, x),
                .variable => try d.variableEntry(m, x),
            }
        }
        // Each may ask for more.
        var i: u32 = 0;
        while (i < d.wanted.len) : (i += 1) {
            m.work.pos = 0;
            try d.typeEntry(m, i);
        }
        try d.close(m);
        try m.print("{s}debug_info2:\n", .{l});

        try section(m, "debug_abbrev");
        var at: u32 = 0;
        var code: u32 = 1;
        while (at < d.shapes.len) : (code += 1) {
            const words = d.shapes.items[at + 1 ..][0..d.shapes.items[at]];
            at += 1 + @as(u32, @intCast(words.len));
            try m.print("\t.uleb128 {d}, {d}\n\t.byte {d}\n", .{ code, words[0] >> 1, words[0] & 1 });
            var k: usize = 1;
            while (k < words.len) : (k += 2) try m.print("\t.uleb128 {d}, {d}\n", .{ words[k], words[k + 1] });
            try m.print("\t.byte 0, 0\n", .{});
        }
        try m.print("\t.byte 0\n", .{});
    }

    fn local(m: *const Module) []const u8 {
        return if (m.format == .macho) "L" else ".L";
    }
    fn section(m: *Module, name: []const u8) Error!void {
        switch (m.format) {
            .elf => try m.print("\t.section .{s},\"\",{c}progbits\n", .{ name, m.sigil() }),
            .coff => try m.print("\t.section .{s},\"dr\"\n", .{name}),
            .macho => try m.print("\t.section __DWARF,__{s},regular,debug\n", .{name}),
        }
    }
    /// The place of `label`, which begins what this file has in its section.
    fn offset(m: *Module, label: []const u8) Error!void {
        const l = local(m);
        switch (m.format) {
            .elf => try m.print("\t.long {s}{s}\n", .{ l, label }),
            .coff => try m.print("\t.secrel32 {s}{s}\n", .{ l, label }),
            .macho => try m.print("\t.long {s}{s}-{s}{s}\n", .{ l, label, l, label }),
        }
    }
    fn string(m: *Module, text: []const u8) Error!void {
        try m.print("\t.asciz \"", .{});
        for (text) |c| switch (c) {
            '"', '\\' => try m.print("\\{c}", .{c}),
            ' '...'!', '#'...'[', ']'...'~' => try m.print("{c}", .{c}),
            else => try m.print("\\{o:0>3}", .{c}),
        };
        try m.print("\"\n", .{});
    }

    // ---- entries ----

    /// The number of the shape of `e`.
    fn shape(d: *Debug, e: *const Entry) Error!u32 {
        var words: [1 + 2 * 14]u32 = undefined;
        words[0] = (@as(u32, @backingInt(e.tag)) << 1) | @intFromBool(e.children);
        for (0..e.n) |k| {
            words[1 + 2 * k] = @backingInt(e.at[k]);
            words[2 + 2 * k] = e.values[k].form();
        }
        const want = words[0 .. 1 + 2 * e.n];
        var at: u32 = 0;
        var code: u32 = 1;
        while (at < d.shapes.len) : (code += 1) {
            const n = d.shapes.items[at];
            if (std.mem.eql(u32, d.shapes.items[at + 1 ..][0..n], want)) return code;
            at += 1 + n;
        }
        _ = try d.shapes.add(@intCast(want.len));
        _ = try d.shapes.addAll(want);
        return code;
    }
    fn put(d: *Debug, m: *Module, e: *const Entry) Error!void {
        const l = local(m);
        try m.print("\t.uleb128 {d}\n", .{try d.shape(e)});
        for (e.values[0..e.n]) |v| switch (v) {
            .flag => {},
            .byte => |x| try m.print("\t.byte {d}\n", .{x}),
            .half => |x| try m.print("\t.short {d}\n", .{x}),
            .number => |x| try m.print("\t.uleb128 {d}\n", .{x}),
            .signed => |x| try m.print("\t.sleb128 {d}\n", .{x}),
            .text => |x| try string(m, x),
            .type => |x| try m.print("\t.long {s}debug_type{d}-{s}debug_info0\n", .{ l, x, l }),
            .member => |x| try m.print("\t.long {s}debug_member{d}-{s}debug_info0\n", .{ l, x, l }),
            .address => |x| try m.print("\t{s} {s}\n", .{ m.wordName(), x }),
            .length => |x| try m.print("\t.long {s}-{s}\n", .{ x[1], x[0] }),
            .offset => |x| try offset(m, x),
            .expression => |*x| {
                try m.print("\t.uleb128 {d}\n", .{@as(u32, x.len) + if (x.link != null) m.wordSize() else 0});
                for (x.bytes[0..x.len]) |b| try m.print("\t.byte {d}\n", .{b});
                if (x.link) |link| try m.print("\t{s} {s}\n", .{ m.wordName(), try m.quoted(link) });
            },
        };
    }
    /// The end of what is inside of an entry.
    fn close(_: *Debug, m: *Module) Error!void {
        try m.print("\t.byte 0\n", .{});
    }

    /// Adds the type; `void` has no entry.
    fn typed(d: *Debug, m: *Module, e: *Entry, a: At, ty: Type) Error!void {
        if (m.u.types.kind(ty) == .void and !ty.hasCv()) return;
        e.add(a, .{ .type = try d.numberOf(ty) });
    }
    fn numberOf(d: *Debug, ty: Type) Error!u32 {
        // `restrict` is left out.
        const t: Type = .{ .id = ty.id, .is_const = ty.is_const, .is_volatile = ty.is_volatile };
        if (d.numbers.get(t.raw())) |n| return n;
        const n = try d.wanted.add(t);
        try d.numbers.put(t.raw(), n);
        return n;
    }
    fn placed(d: *Debug, e: *Entry, loc: u32) Error!void {
        if (loc == 0) return;
        const p = try d.c.place(d.c.ctx, loc) orelse return;
        e.add(.decl_file, .{ .number = p.file });
        e.add(.decl_line, .{ .number = p.line });
    }

    /// Begins the namespaces around a member of scope `s`; how many `leave` has to end.
    fn enter(d: *Debug, m: *Module, s: u32) Error!u32 {
        const u = m.u;
        var around: [40]u32 = undefined;
        var n: u32 = 0;
        var i = s;
        while (i != none and u.scope(i).kind != .global) : (i = u.scope(i).parent) {
            if (u.scope(i).kind != .namespace) continue;
            if (n == around.len) return error.NoSpace;
            around[n] = i;
            n += 1;
        }
        var k = n;
        while (k != 0) {
            k -= 1;
            const x = u.scope(around[k]);
            var e: Entry = .{ .tag = .namespace, .children = true };
            const name = u.decl(x.decl).name;
            if (name != none) e.add(.name, .{ .text = u.text(name) });
            if (x.is_inline) e.add(.export_symbols, .flag);
            try d.put(m, &e);
        }
        return n;
    }
    fn leave(d: *Debug, m: *Module, n: u32) Error!void {
        for (0..n) |_| try d.close(m);
    }

    // ---- functions and variables ----

    fn functionEntry(d: *Debug, m: *Module, x: *const Item) Error!void {
        const u = m.u;
        var e: Entry = .{ .tag = .subprogram, .children = true };
        var depth: u32 = 0;
        const class = if (x.decl != none) u.memberOf(x.decl) else null;
        if (class != null and d.c.types) {
            _ = try d.numberOf(u.decl(class.?).ty);
            e.add(.specification, .{ .member = x.decl });
        } else if (x.decl != none) {
            depth = try d.enter(m, u.decl(x.decl).scope);
            e.add(.name, .{ .text = try functionName(m, x.decl) });
            try d.placed(&e, u.decl(x.decl).loc);
            if (d.c.types) try d.typed(m, &e, .type, u.types.node(u.decl(x.decl).ty).a);
            if (x.external) e.add(.external, .flag);
        } else {
            e.add(.name, .{ .text = x.link });
            e.add(.artificial, .flag);
        }
        // On Mach-O without the underline in front, as debuggers know it.
        const link = if (m.format == .macho and std.mem.startsWith(u8, x.link, "_")) x.link[1..] else x.link;
        e.add(.linkage_name, .{ .text = link });
        e.add(.low_pc, .{ .address = x.start });
        e.add(.high_pc, .{ .length = .{ x.start, x.end } });
        var frame: Expression = .{};
        if (!isWasm(m)) frame.byte(op_call_frame_cfa) else if (x.frame != none) {
            // Five groups of seven bits: the length does not depend on the number.
            frame.byte(op_wasm_location);
            frame.byte(0);
            var n = x.frame;
            for (0..4) |_| {
                frame.byte(@as(u8, @intCast(n & 0x7f)) | 0x80);
                n >>= 7;
            }
            frame.byte(@intCast(n));
            frame.byte(op_stack_value);
        }
        if (frame.len != 0) e.add(.frame_base, .{ .expression = frame });
        try d.put(m, &e);
        for (d.locals.items[x.first..][0..x.count]) |*y| {
            const is_param = y.decl == none or u.decl(y.decl).kind == .parameter;
            var z: Entry = .{ .tag = if (is_param) .parameter else .variable };
            if (y.decl == none) {
                z.add(.name, .{ .text = "this" });
                z.add(.artificial, .flag);
                try d.typed(m, &z, .type, try thisType(m, x.decl));
            } else {
                z.add(.name, .{ .text = u.text(u.decl(y.decl).name) });
                try d.placed(&z, u.decl(y.decl).loc);
                try d.typed(m, &z, .type, u.decl(y.decl).ty);
            }
            if (y.how != .gone) {
                var p: Expression = .{};
                if (isWasm(m)) {
                    p.byte(op_fbreg);
                    p.signed(y.from.off);
                } else p = .at(y.from);
                if (y.how == .behind) p.byte(op_deref);
                z.add(.location, .{ .expression = p });
            }
            try d.put(m, &z);
        }
        try d.close(m);
        try d.leave(m, depth);
    }

    fn variableEntry(d: *Debug, m: *Module, x: *const Item) Error!void {
        const u = m.u;
        const y = u.decl(x.decl);
        if (y.name == none) return;
        var e: Entry = .{ .tag = .variable };
        var depth: u32 = 0;
        if (u.memberOf(x.decl)) |class| {
            _ = try d.numberOf(u.decl(class).ty);
            e.add(.specification, .{ .member = x.decl });
        } else {
            depth = try d.enter(m, y.scope);
            e.add(.name, .{ .text = u.text(y.name) });
            try d.placed(&e, y.loc);
            try d.typed(m, &e, .type, y.ty);
            if (x.external) e.add(.external, .flag);
        }
        // Where the variables of a thread are the assembler cannot say.
        if (!x.thread_local or !m.hasThreads()) {
            var p: Expression = .{ .link = x.link };
            p.byte(op_addr);
            e.add(.location, .{ .expression = p });
        }
        try d.put(m, &e);
        try d.leave(m, depth);
    }

    /// What `this` is in member function `f`.
    fn thisType(m: *Module, f: u32) Error!Type {
        const u = m.u;
        if (f == none) return u.types.pointer(.basic(.void));
        var t = u.decl(u.memberOf(f).?).ty;
        const cv = u.types.node(u.decl(f).ty).cv;
        t.is_const = cv & 1 != 0;
        t.is_volatile = cv & 2 != 0;
        return u.types.pointer(t);
    }

    /// The members of `class` that this file defines.
    fn membersOf(d: *Debug, m: *Module, class: u32) Error!void {
        const u = m.u;
        var i = d.members.get(class) orelse return;
        while (i != none) : (i = d.items.at(i).next) {
            const x = d.items.at(i).*;
            // Constructors come more than once.
            if (d.declared.get(x.decl) != null) continue;
            try d.declared.put(x.decl, 1);
            const y = u.decl(x.decl).*;
            try m.print("{s}debug_member{d}:\n", .{ local(m), x.decl });
            if (x.kind == .variable) {
                var e: Entry = .{ .tag = .member };
                e.add(.name, .{ .text = u.text(y.name) });
                try d.placed(&e, y.loc);
                try d.typed(m, &e, .type, y.ty);
                access(&e, u, class, y.flags.access);
                e.add(.external, .flag);
                e.add(.declaration, .flag);
                try d.put(m, &e);
                continue;
            }
            const f = u.funcOf(x.decl).*;
            var e: Entry = .{ .tag = .subprogram, .children = true };
            e.add(.name, .{ .text = try functionName(m, x.decl) });
            try d.placed(&e, y.loc);
            if (f.role != .constructor and f.role != .destructor) try d.typed(m, &e, .type, u.types.node(y.ty).a);
            access(&e, u, class, y.flags.access);
            if (f.virtual) e.add(.virtuality, .{ .byte = 1 });
            if (f.implicit) e.add(.artificial, .flag);
            e.add(.external, .flag);
            e.add(.declaration, .flag);
            try d.put(m, &e);
            if (lower.hasThis(u, x.decl)) {
                var z: Entry = .{ .tag = .parameter };
                try d.typed(m, &z, .type, try thisType(m, x.decl));
                z.add(.artificial, .flag);
                try d.put(m, &z);
            }
            try d.parametersOf(m, y.ty);
            try d.close(m);
        }
    }
    fn parametersOf(d: *Debug, m: *Module, ty: Type) Error!void {
        const t = &m.u.types;
        const n = t.params_of(ty).len;
        for (0..n) |k| {
            var e: Entry = .{ .tag = .parameter };
            try d.typed(m, &e, .type, t.params_of(ty)[k]);
            try d.put(m, &e);
        }
        if (t.funcInfo(ty).variadic) try d.put(m, &.{ .tag = .unspecified_parameters });
    }
    fn access(e: *Entry, u: *const unit.Unit, class: u32, a: unit.Access) void {
        const usual: unit.Access = if (u.classOf(class).key == .class) .private else .public;
        if (a != usual) e.add(.accessibility, .{ .byte = @as(u8, @backingInt(a)) + 1 });
    }

    // ---- types ----

    fn sizeOf(m: *Module, ty: Type) Error!?u64 {
        m.u.log.quiet += 1;
        defer m.u.log.quiet -= 1;
        const z = layout.sizeOf(m.u, ty, 0) catch |e| return if (e == error.NoSpace) e else null;
        return z.size;
    }

    fn typeEntry(d: *Debug, m: *Module, number: u32) Error!void {
        const u = m.u;
        const t = &u.types;
        const ty = d.wanted.at(number).*;
        const label = "{s}debug_type{d}:\n";
        const args = .{ local(m), number };
        if (ty.is_const or ty.is_volatile) {
            var of = ty;
            if (ty.is_const) of.is_const = false else of.is_volatile = false;
            var e: Entry = .{ .tag = if (ty.is_const) .constant else .@"volatile" };
            try d.typed(m, &e, .type, of);
            try m.print(label, args);
            return d.put(m, &e);
        }
        const n = t.node(ty).*;
        switch (n.kind) {
            .record => return d.classEntry(m, number, n.b),
            .enum_ => return d.enumEntry(m, number, n.b),
            else => {},
        }
        var e: Entry = .{ .tag = .unspecified };
        switch (n.kind) {
            .pointer, .lref, .rref => {
                e.tag = switch (n.kind) {
                    .pointer => .pointer,
                    .lref => .reference,
                    else => .rvalue_reference,
                };
                e.add(.byte_size, .{ .byte = @intCast(m.wordSize()) });
                try d.typed(m, &e, .type, n.a);
            },
            .atomic => {
                e.tag = .atomic;
                try d.typed(m, &e, .type, n.a);
            },
            .member_ptr => {
                e.tag = .member_pointer;
                try d.typed(m, &e, .type, n.a);
                try d.typed(m, &e, .containing_type, t.memberClass(ty));
            },
            .func => {
                e.tag = .subroutine;
                e.children = true;
                try d.typed(m, &e, .type, n.a);
            },
            .array, .vector => {
                e.tag = .array;
                e.children = true;
                if (n.kind == .vector) e.add(.vector, .flag);
                try d.typed(m, &e, .type, n.a);
            },
            else => {
                const how = encoding(t, ty);
                if (how) |x| if (try sizeOf(m, ty)) |size| {
                    e.tag = .base;
                    e.add(.byte_size, .{ .number = size });
                    e.add(.encoding, .{ .byte = x });
                };
                e.add(.name, .{ .text = try typeName(m, ty) });
            },
        }
        try m.print(label, args);
        try d.put(m, &e);
        if (!e.children) return;
        if (n.kind == .func) {
            try d.parametersOf(m, ty);
        } else {
            var z: Entry = .{ .tag = .subrange };
            if (n.kind == .vector) z.add(.count, .{ .number = n.b }) else if (!n.flags.unknown and !n.flags.by_expr) z.add(.count, .{ .number = t.arrayLen(ty) });
            try d.put(m, &z);
        }
        try d.close(m);
    }
    fn encoding(t: *const types.Types, ty: Type) ?u8 {
        return switch (t.kind(ty)) {
            .bool => 2,
            .complex => if (t.isFloat(t.node(ty).a)) 3 else 0x80,
            .char, .schar => if (t.isSigned(ty)) 6 else 8,
            .uchar => 8,
            .char8, .char16, .char32 => 0x10,
            else => if (t.isFloat(ty)) 4 else if (t.isInteger(ty)) (if (t.isSigned(ty)) 5 else 7) else null,
        };
    }

    fn enumEntry(d: *Debug, m: *Module, number: u32, decl: u32) Error!void {
        const u = m.u;
        const x = u.decl(decl).*;
        const depth = try d.enter(m, x.scope);
        const under: Type = if (x.a == none) .basic(.int) else .of(x.a);
        var e: Entry = .{ .tag = .enumeration, .children = true };
        if (x.name != none) e.add(.name, .{ .text = try nested(m, decl) });
        if (u.types.scalarSize(under)) |z| e.add(.byte_size, .{ .number = z.size });
        try d.typed(m, &e, .type, under);
        try d.placed(&e, x.loc);
        try m.print("{s}debug_type{d}:\n", .{ local(m), number });
        try d.put(m, &e);
        const signed = u.types.isSigned(under);
        var i = if (x.inner == none) none else u.scope(x.inner).first;
        while (i != none) : (i = u.decl(i).sibling) {
            const y = u.decl(i);
            if (y.kind != .enumerator) continue;
            const v = y.a | (@as(u64, y.b) << 32);
            var z: Entry = .{ .tag = .enumerator };
            z.add(.name, .{ .text = u.text(y.name) });
            z.add(.const_value, if (signed) .{ .signed = @bitCast(v) } else .{ .number = v });
            try d.put(m, &z);
        }
        try d.close(m);
        try d.leave(m, depth);
    }

    fn classEntry(d: *Debug, m: *Module, number: u32, decl: u32) Error!void {
        const u = m.u;
        const x = u.decl(decl).*;
        const depth = try d.enter(m, x.scope);
        const size = if (u.classOf(decl).complete) try sizeOf(m, x.ty) else null;
        const c = u.classOf(decl).*;
        var e: Entry = .{ .tag = if (c.key == .@"union") .@"union" else .structure, .children = true };
        if (x.name != none and !c.lambda) e.add(.name, .{ .text = try nested(m, decl) });
        try d.placed(&e, x.loc);
        if (size) |z| e.add(.byte_size, .{ .number = z }) else e.add(.declaration, .flag);
        try m.print("{s}debug_type{d}:\n", .{ local(m), number });
        try d.put(m, &e);
        if (size != null) {
            for (0..c.nbases) |k| {
                const b = u.basesOf(decl)[k];
                var z: Entry = .{ .tag = .inheritance };
                try d.typed(m, &z, .type, b.ty.bare());
                if (b.virtual and u.target.msvc()) {
                    // A table says where it is, whose numbers have a sign: the debugger is not told.
                    z.add(.virtuality, .{ .byte = 1 });
                } else if (b.virtual) {
                    // The vtable says where it is.
                    var p: Expression = .{};
                    p.byte(op_dup);
                    p.byte(op_deref);
                    p.byte(op_consts);
                    p.signed(try vtable.basePlace(m.p, decl, b.class));
                    p.byte(op_plus);
                    p.byte(op_deref);
                    p.byte(op_plus);
                    z.add(.data_member_location, .{ .expression = p });
                    z.add(.virtuality, .{ .byte = 1 });
                } else z.add(.data_member_location, .{ .number = b.offset });
                access(&z, u, decl, b.access);
                try d.put(m, &z);
            }
            if (c.own_vptr) {
                var z: Entry = .{ .tag = .member };
                const w = &m.work;
                const s = std.fmt.bufPrint(w.mem[w.pos..], "_vptr.{s}", .{if (x.name == none) "" else u.text(x.name)}) catch return error.NoSpace;
                w.pos += s.len;
                z.add(.name, .{ .text = s });
                try d.typed(m, &z, .type, try u.types.pointer(try u.types.pointer(try u.types.func(.basic(.int), &.{}, .{ .variadic = true }))));
                z.add(.data_member_location, .{ .number = 0 });
                z.add(.artificial, .flag);
                try d.put(m, &z);
            }
            for (0..c.nfields) |k| {
                const f = u.fieldsOf(decl)[k];
                if (!lower.isMember(u, f)) continue;
                const y = u.decl(f).*;
                const at = u.fieldOf(f).*;
                var z: Entry = .{ .tag = .member };
                // An unnamed union, a captured variable.
                const is_this = y.name == none and c.lambda and y.a == lambda.this_mark;
                const name = if (y.name != none) y.name else if (c.lambda and y.a != none and !is_this) u.decl(y.a).name else none;
                if (is_this) z.add(.name, .{ .text = "this" });
                if (name != none and !y.flags.anonymous) z.add(.name, .{ .text = u.text(name) });
                try d.placed(&z, y.loc);
                try d.typed(m, &z, .type, y.ty);
                access(&z, u, decl, y.flags.access);
                if (at.is_bits) {
                    z.add(.bit_size, .{ .number = at.bits });
                    z.add(.data_bit_offset, .{ .number = at.offset * 8 + at.bit });
                } else z.add(.data_member_location, .{ .number = at.offset });
                try d.put(m, &z);
            }
        }
        try d.membersOf(m, decl);
        try d.close(m);
        try d.leave(m, depth);
    }
};

// ---- names ----

const Writer = std.Io.Writer;

fn finished(m: *Module, w: *const Writer) []const u8 {
    m.work.pos += w.end;
    return w.buffered();
}
fn room(m: *Module) Writer {
    return .fixed(m.work.mem[m.work.pos..]);
}
pub fn typeName(m: *Module, ty: Type) Error![]const u8 {
    var w = room(m);
    writeType(m.u, &w, ty, 0) catch return error.NoSpace;
    return finished(m, &w);
}
/// The name of a class or enumeration behind those of the classes it is in.
fn nested(m: *Module, d: u32) Error![]const u8 {
    var w = room(m);
    writeOwner(m.u, &w, m.u.decl(d).scope, false, 0) catch return error.NoSpace;
    writeName(m.u, &w, d, 0) catch return error.NoSpace;
    return finished(m, &w);
}
fn functionName(m: *Module, f: u32) Error![]const u8 {
    var w = room(m);
    writeFunction(m.u, &w, f) catch return error.NoSpace;
    return finished(m, &w);
}

fn writeFunction(u: *const unit.Unit, w: *Writer, f: u32) Writer.Error!void {
    switch (u.funcOf(f).role) {
        .constructor => return writeName(u, w, u.memberOf(f).?, 0),
        .destructor => {
            try w.writeByte('~');
            return writeName(u, w, u.memberOf(f).?, 0);
        },
        .conversion => {
            try w.writeAll("operator ");
            return writeType(u, w, u.types.node(u.decl(f).ty).a, 0);
        },
        else => return writeName(u, w, f, 0),
    }
}
/// Without what it is in; an instance of a template with the arguments.
fn writeName(u: *const unit.Unit, w: *Writer, d: u32, depth: u32) Writer.Error!void {
    const x = u.decl(d);
    if (x.kind == .class and u.classOf(d).lambda) return w.writeAll("(lambda)");
    try w.writeAll(if (x.name == none) "(unnamed)" else u.text(x.name));
    if (x.from == none or x.args == none or u.decl(x.from).kind != .template) return;
    try w.writeByte('<');
    var first = true;
    try writeArgs(u, w, x.args, &first, depth + 1);
    // As the compilers write it that debuggers know.
    if (w.end != 0 and w.buffer[w.end - 1] == '>') try w.writeByte(' ');
    try w.writeByte('>');
}
/// `ns::Class::`; without `spaces` only the classes.
fn writeOwner(u: *const unit.Unit, w: *Writer, s: u32, spaces: bool, depth: u32) Writer.Error!void {
    if (s == none or depth > 40) return;
    const x = u.scope(s);
    try writeOwner(u, w, x.parent, spaces, depth + 1);
    switch (x.kind) {
        .class => try writeName(u, w, x.decl, depth),
        .namespace => {
            if (!spaces) return;
            const name = u.decl(x.decl).name;
            try w.writeAll(if (name == none) "(anonymous namespace)" else u.text(name));
        },
        else => return,
    }
    try w.writeAll("::");
}
fn writeArgs(u: *const unit.Unit, w: *Writer, list: types.Args, first: *bool, depth: u32) Writer.Error!void {
    for (u.types.argsOf(list)) |a| {
        if (a.kind == .pack) {
            try writeArgs(u, w, a.x, first, depth);
            continue;
        }
        if (!first.*) try w.writeAll(", ");
        first.* = false;
        switch (a.kind) {
            .type => try writeType(u, w, a.ty, depth),
            .value => {
                const v: i128 = @bitCast(a.lo | (@as(u128, a.hi) << 64));
                if (u.types.kind(a.ty) == .bool) try w.writeAll(if (v != 0) "true" else "false") else try w.print("{d}", .{v});
            },
            .address => {
                if (a.x == none) {
                    try w.print("{d}", .{a.lo});
                    continue;
                }
                if (!u.types.isRef(a.ty) and u.types.kind(a.ty) != .record) try w.writeByte('&');
                try writeOwner(u, w, u.decl(a.x).scope, true, depth);
                try writeName(u, w, a.x, depth);
            },
            .template => {
                try writeOwner(u, w, u.decl(a.x).scope, true, depth);
                try writeName(u, w, a.x, depth);
            },
            .pack, .expr => try w.writeByte('?'),
        }
    }
}
fn writeType(u: *const unit.Unit, w: *Writer, ty: Type, depth: u32) Writer.Error!void {
    if (depth > 40) return w.writeAll("...");
    const t = &u.types;
    const n = t.node(ty);
    const behind = n.kind == .pointer or n.kind == .member_ptr;
    if (!behind) {
        if (ty.is_const) try w.writeAll("const ");
        if (ty.is_volatile) try w.writeAll("volatile ");
    }
    switch (n.kind) {
        .pointer, .lref, .rref => {
            const sign = switch (n.kind) {
                .pointer => "*",
                .lref => "&",
                else => "&&",
            };
            const k = t.kind(n.a);
            if (k == .func or k == .array) {
                try writeType(u, w, t.node(n.a).a, depth + 1);
                try w.print(" ({s})", .{sign});
                try writeTail(u, w, n.a, depth);
            } else {
                try writeType(u, w, n.a, depth + 1);
                const last = w.end != 0 and (w.buffer[w.end - 1] == '*' or w.buffer[w.end - 1] == '&');
                try w.print("{s}{s}", .{ if (last) "" else " ", sign });
            }
        },
        .member_ptr => {
            const is_func = t.kind(n.a) == .func;
            try writeType(u, w, if (is_func) t.node(n.a).a else n.a, depth + 1);
            try w.writeAll(if (is_func) " (" else " ");
            try writeType(u, w, t.memberClass(ty), depth + 1);
            try w.writeAll(if (is_func) "::*)" else "::*");
            if (is_func) try writeTail(u, w, n.a, depth);
        },
        .func, .array => {
            try writeType(u, w, n.a, depth + 1);
            try w.writeByte(' ');
            try writeTail(u, w, ty, depth);
        },
        .record, .enum_ => {
            try writeOwner(u, w, u.decl(n.b).scope, true, depth);
            try writeName(u, w, n.b, depth);
        },
        .vector => {
            try writeType(u, w, n.a, depth + 1);
            try w.print(" __vector({d})", .{n.b});
        },
        .complex => {
            try w.writeAll("complex ");
            try writeType(u, w, n.a, depth + 1);
        },
        .atomic => {
            try w.writeAll("_Atomic(");
            try writeType(u, w, n.a, depth + 1);
            try w.writeByte(')');
        },
        .bitint => try w.print("{s}_BitInt({d})", .{ if (n.flags.unsigned) "unsigned " else "", n.b }),
        else => try w.writeAll(switch (n.kind) {
            .void => "void",
            .bool => "bool",
            .char => "char",
            .schar => "signed char",
            .uchar => "unsigned char",
            .char8 => "char8_t",
            .char16 => "char16_t",
            .char32 => "char32_t",
            .wchar => "wchar_t",
            .short => "short",
            .ushort => "unsigned short",
            .int => "int",
            .uint => "unsigned int",
            .long => "long",
            .ulong => "unsigned long",
            .llong => "long long",
            .ullong => "unsigned long long",
            .int128 => "__int128",
            .uint128 => "unsigned __int128",
            .float16 => "_Float16",
            .fp16 => "__fp16",
            .bf16 => "__bf16",
            .float => "float",
            .double => "double",
            .ldouble => "long double",
            .float128 => "__float128",
            .nullptr => "decltype(nullptr)",
            else => "?",
        }),
    }
    if (behind) {
        if (ty.is_const) try w.writeAll(" const");
        if (ty.is_volatile) try w.writeAll(" volatile");
    }
}
/// What of the type of a function or array stands behind the name.
fn writeTail(u: *const unit.Unit, w: *Writer, ty: Type, depth: u32) Writer.Error!void {
    const t = &u.types;
    if (t.kind(ty) == .array) {
        const n = t.node(ty);
        return if (n.flags.unknown or n.flags.by_expr) w.writeAll("[]") else w.print("[{d}]", .{t.arrayLen(ty)});
    }
    try w.writeByte('(');
    for (t.params_of(ty), 0..) |p, k| {
        if (k != 0) try w.writeAll(", ");
        try writeType(u, w, p, depth + 1);
    }
    const f = t.funcInfo(ty);
    if (f.variadic) try w.writeAll(if (t.params_of(ty).len == 0) "..." else ", ...");
    try w.writeByte(')');
    if (f.cv & 1 != 0) try w.writeAll(" const");
    if (f.cv & 2 != 0) try w.writeAll(" volatile");
    switch (f.ref) {
        .none => {},
        .l => try w.writeAll(" &"),
        .r => try w.writeAll(" &&"),
    }
}
