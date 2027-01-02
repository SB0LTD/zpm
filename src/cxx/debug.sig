//! @zpm/cxx: what a debugger wants to know, as DWARF 4 or 5 in assembly text: the functions of the file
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
//! blocks of a function that have variables stand in it, with the ranges of their code. In optimized
//! code for x86-64 and ARM64 the optimizer says where a variable is, now here and now there; for the
//! other processors only those have a place there that still live in memory.
//!
//! For Windows the same becomes CodeView: debug_codeview.sig.

const std = @import("std");
const ir = @import("opt").ir;
const pdb = @import("pdb");
const base = @import("base.sig");
const types = @import("types.sig");
const blocks_ = @import("blocks.sig");
const unit = @import("unit.sig");
const Special = @import("special.sig").Special;
const lambda = @import("lambda.sig");
const layout = @import("layout.sig");
const vtable = @import("vtable.sig");
const module = @import("module.sig");
const lower = @import("lower.sig");
const wasm_calls = @import("wasm_calls.sig");
const debug_codeview = @import("debug_codeview.sig");

const none = base.none;
const Error = lower.Error;
const Type = types.Type;
const Module = module.Module;
const dwarf = pdb.dwarf;
const At = dwarf.At;
const Entry = dwarf.Entry;
const Expression = dwarf.Expression;
/// The code from a label on, and the block it belongs to.
pub const Mark = pdb.model.Mark;

pub const Place = struct { file: u32, line: u32 };

pub const Config = struct {
    /// Types and variables too, not only functions.
    types: bool = true,
    /// CodeView, for this kind of processor; null: DWARF.
    codeview: ?pdb.cv.Cpu = null,
    /// Of CodeView: who made this, and what `.cv_file` called the files, from number 1 on.
    producer: []const u8 = "Sig",
    producer_version: [4]u16 = @splat(0),
    files: ?*const fn (ctx: *anyopaque) []const []const u8 = null,
    /// Of DWARF: 4 or 5.
    version: u16 = 4,
    /// Where the compiler was started.
    directory: []const u8 = "",
    /// The entries go to sections for a file of their own.
    split: ?dwarf.Split = null,
    ctx: *anyopaque,
    /// The number `.file` gave the file a position is in, and the line; null: it is in none.
    place: *const fn (ctx: *anyopaque, loc: u32) Error!?Place,
};

pub const Item = struct {
    kind: enum { function, variable },
    decl: u32,
    /// Of the code of a coroutine: the function that the program has. `decl` is none.
    body_of: u32 = none,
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
    /// Its blocks in `blocks`, and the symbol of the section others may have too.
    first_block: u32 = 0,
    blocks: u32 = 0,
    group: []const u8 = "",
    frame_size: ?Frame = null,
};
/// What the prologue of a function makes, in bytes.
pub const Frame = struct { size: u32, saved: u32, reg: u32 };

const Local = struct {
    /// none: `this`.
    decl: u32,
    how: How,
    block: u32 = 0,
    from: ir.Anchor = .{},
    /// It is, or is for `behind` its address, so many bytes after the address that is at `from`:
    /// variables of coroutines.
    after: u32 = none,
    /// Of `moving`.
    pieces: pdb.model.Pieces = .{ .first = 0, .n = 0, .size = 0 },

    const How = enum {
        gone,
        moving,
        there,
        /// There is its address.
        behind,
    };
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
    shapes: dwarf.Shapes,
    /// Of all functions; a function's own number 0 is itself.
    blocks: base.List(pdb.model.Scope),
    ranges: base.List(pdb.model.Range),
    /// Of variables that move.
    pieces: base.List(pdb.model.Piece),
    points: base.List(pdb.model.Point),
    /// What is left of it serves CodeView at the end.
    arena: *base.Arena,
    /// Lists of ranges that are written.
    lists: u32 = 0,

    pub fn init(a: *base.Arena, c: Config, k: module.Caps) base.Error!Debug {
        return .{
            .c = c,
            .arena = a,
            .items = try .init(a, k.globals),
            .locals = try .init(a, k.syms),
            .wanted = try .init(a, k.globals),
            .numbers = try .init(a, k.globals),
            .members = try .init(a, k.globals),
            .declared = try .init(a, k.globals),
            .shapes = .{ .words = try a.take(u32, 20_000) },
            .blocks = try .init(a, k.syms / 2),
            .ranges = try .init(a, k.syms),
            .pieces = try .init(a, 2 * @as(usize, k.syms)),
            .points = try .init(a, 2 * @as(usize, k.syms)),
        };
    }

    /// Before the optimizer: the variables whose places it shall note.
    pub fn follow(d: *const Debug, l: *lower.Lower) void {
        if (!d.c.types) return;
        // The others print nothing between instructions.
        l.f.vars.wanted = l.m.arch == .x86_64 or l.m.arch == .aarch64;
        const slots = l.f.slots[0..l.f.ns];
        // It has the address of the frame, where most of the others are.
        if (l.g.what == .coroutine) slots[l.co.frame].name = 1;
        if (l.this_slot != none) slots[l.this_slot].name = 1;
        for (l.m.local_list.slice()) |x| switch (x.where) {
            .slot, .pointer => |s| slots[s].name = 1,
            .caller => {},
        };
    }

    /// What a backend knows about the code of a function. Labels stay.
    pub const Code = struct {
        start: []const u8,
        end: []const u8,
        /// The register that has the value of the stack pointer in a function that moves that one,
        /// for backends that need one.
        keeps: ?u32 = null,
        /// Where the block changes, in the order of the code.
        marks: []const Mark = &.{},
        /// The points of `ir.Func.vars`.
        points: []const pdb.model.Point = &.{},
    };
    /// The code of the function in `l` is written.
    pub fn function(d: *Debug, l: *lower.Lower, code: Code) Error!void {
        const m = l.m;
        const first = d.locals.len;
        var slots = l.f.slots_at;
        var frame = l.f.frame_at;
        if (code.keeps) |g| {
            // Both may be found from the stack pointer.
            if (frame.reg == slots.reg) frame.reg = g;
            slots.reg = g;
        }
        const shown = d.c.types;
        const framed = l.g.what == .coroutine;
        const first_block = d.blocks.len;
        const all = m.blocks.slice();
        if (shown) for (all) |b| {
            _ = try d.blocks.add(.{ .parent = b.parent });
        };
        if (shown) for (d.blocks.from(first_block), 0..) |*b, i| {
            b.first = d.ranges.len;
            // The first is the function.
            if (i != 0) try pdb.model.rangesOf(d.blocks.from(first_block), @intCast(i), code.marks, code.end, Ranges{ .to = &d.ranges });
            b.n = d.ranges.len - b.first;
        };
        const first_point = d.points.len;
        if (shown) _ = try d.points.addAll(code.points);
        if (shown and l.this_slot != none) {
            _ = try d.locals.add(if (framed) try d.inFrame(l, none, .there, l.this_slot, l.co.this, slots, first_point) else try d.slot(l, none, .there, l.this_slot, slots, first_point));
        }
        if (shown) for (m.local_list.slice()) |x| {
            const y = m.u.decl(x.decl);
            // A __block variable moves: nobody describes yet where it is.
            if (y.name == none or (y.kind != .variable and y.kind != .parameter) or blocks_.isByref(m.u, x.decl)) continue;
            var place: Local = switch (x.where) {
                .slot, .pointer => |s| blk: {
                    const how: Local.How = if (x.where == .pointer and !m.u.types.isRef(y.ty)) .behind else .there;
                    break :blk if (framed) try d.inFrame(l, x.decl, how, s, x.framed, slots, first_point) else try d.slot(l, x.decl, how, s, slots, first_point);
                },
                .caller => |off| .{ .decl = x.decl, .how = if (frame.reg != none) .there else .gone, .from = .{ .reg = frame.reg, .off = frame.off + off } },
            };
            place.block = x.block;
            _ = try d.locals.add(place);
        };
        _ = try d.items.add(.{
            .kind = .function,
            .decl = if (l.g.what == .function) l.g.decl else none,
            .body_of = if (framed) l.g.decl else none,
            .link = l.g.link,
            .external = !l.g.isLocal(),
            .start = code.start,
            .end = code.end,
            .first = first,
            .count = d.locals.len - first,
            .frame = if (isWasm(m)) slots.reg else none,
            .first_block = first_block,
            .blocks = d.blocks.len - first_block,
            .group = if (l.g.selectany) l.g.link else "",
            .frame_size = if (l.f.built) |x| .{ .size = x.size, .saved = x.saved, .reg = slots.reg } else null,
        });
    }
    const Ranges = struct {
        to: *base.List(pdb.model.Range),

        pub fn add(x: Ranges, r: pdb.model.Range) Error!void {
            _ = try x.to.add(r);
        }
    };
    const Pieces = struct {
        d: *Debug,
        m: *const Module,

        pub fn add(x: Pieces, y: pdb.model.Piece) Error!void {
            _ = try x.d.pieces.add(y);
        }
        pub fn symbol(x: Pieces, s: u32) ?[]const u8 {
            const y = x.m.syms.at(s);
            return if (y.kind == .direct and y.link.len != 0) y.link else null;
        }
    };
    fn slot(d: *Debug, l: *const lower.Lower, decl: u32, how: Local.How, s: u32, from: ir.Anchor, point: u32) Error!Local {
        const x = &l.f.slots[s];
        if (x.apart) {
            const first = d.pieces.len;
            const n = try pdb.model.piecesOf(l.f, s, .{ .reg = from.reg, .off = from.off }, point, Pieces{ .d = d, .m = l.m });
            if (n == 0) return .{ .decl = decl, .how = .gone };
            return .{ .decl = decl, .how = .moving, .pieces = .{ .first = first, .n = n, .size = x.size, .behind = how == .behind } };
        }
        if (x.at != none) {
            // Another slot has its address.
            const y = &l.f.slots[x.at];
            if (from.reg == none or !y.used or how == .behind) return .{ .decl = decl, .how = .gone };
            return .{ .decl = decl, .how = .behind, .from = .{ .reg = from.reg, .off = from.off + y.off } };
        }
        if (from.reg == none or !x.used) return .{ .decl = decl, .how = .gone };
        return .{ .decl = decl, .how = how, .from = .{ .reg = from.reg, .off = from.off + x.off } };
    }
    /// The same for a coroutine: `off` bytes into its frame, or none if `s` stays where it is.
    fn inFrame(d: *Debug, l: *const lower.Lower, decl: u32, how: Local.How, s: u32, off: u32, from: ir.Anchor, point: u32) Error!Local {
        if (off == none) {
            // On the stack it is lost when the coroutine stops, and nothing says where that is.
            if (!l.f.slots[s].apart) return .{ .decl = decl, .how = .gone };
            return d.slot(l, decl, how, s, from, point);
        }
        const x = &l.f.slots[l.co.frame];
        var y = try d.slot(l, decl, how, l.co.frame, from, point);
        if (y.how == .moving) {
            // The pieces are those of the address, and are to be of what is there.
            for (d.pieces.from(y.pieces.first)) |*p| {
                const whole = p.off == 0 and p.size >= x.size;
                const old = p.at;
                p.at = switch (old) {
                    .register => |r| .{ .memory = .{ .reg = r, .off = off } },
                    .memory => |at| .{ .through = .{ .at = at, .off = off } },
                    .address => |at| .{ .memory = .{ .reg = at.reg, .off = at.off + off } },
                    // Nobody finds it there.
                    .value, .symbol, .through => {
                        p.end = p.start;
                        continue;
                    },
                };
                if (!whole) p.end = p.start;
            }
        } else if (y.how != .gone) y.after = off;
        return y;
    }
    fn isWasm(m: *const Module) bool {
        return wasm_calls.facts(m) != null;
    }

    pub fn variable(d: *Debug, g: *const module.Global) Error!void {
        if (!d.c.types or g.decl == none) return;
        _ = try d.items.add(.{ .kind = .variable, .decl = g.decl, .link = g.link, .external = !g.isLocal(), .thread_local = g.thread_local, .group = if (g.selectany) g.link else "" });
    }

    // ---- the sections ----

    pub fn write(d: *Debug, m: *Module) Error!void {
        const u = m.u;
        for (d.items.slice(), 0..) |*x, i| {
            if (x.decl == none) continue;
            const c = u.memberOf(x.decl) orelse continue;
            if (d.members.get(c)) |old| x.next = old;
            try d.members.put(c, @intCast(i));
        }
        if (d.c.codeview != null) {
            // The memory for one function is free too.
            const left = d.arena.left();
            return debug_codeview.write(d, m, if (left.len > m.mem.len) .{ .mem = left, .commit = d.arena.commit } else .{ .mem = m.mem });
        }
        var top: Entry = .{ .tag = .compile_unit, .children = true };
        top.add(.language, .{ .half = languageOf(&m.u.options, d.c.version) });
        top.add(.name, .{ .text = m.path });
        if (d.c.directory.len != 0) top.add(.comp_dir, .{ .text = d.c.directory });
        const out = try d.sink(m);
        try out.begin(&top, d.items.slice());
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
        try out.end();
    }

    fn local(m: *const Module) []const u8 {
        return if (m.format == .macho) "L" else ".L";
    }
    fn sink(d: *Debug, m: *Module) Error!dwarf.Sink {
        return .{
            .w = m.out orelse return error.Unsupported,
            .format = switch (m.format) {
                .elf => .elf,
                .coff => .coff,
                .macho => .macho,
            },
            .word = @intCast(m.wordSize()),
            .sigil = m.sigil(),
            .version = d.c.version,
            .shapes = &d.shapes,
            .split = d.c.split,
            .big = m.u.target.isBig(),
        };
    }

    // ---- entries ----

    fn put(d: *Debug, m: *Module, e: *const Entry) Error!void {
        const out = try d.sink(m);
        return out.put(e);
    }
    /// The end of what is inside of an entry.
    fn close(d: *Debug, m: *Module) Error!void {
        const out = try d.sink(m);
        return out.close();
    }

    /// Adds the type; `void` has no entry.
    fn typed(d: *Debug, m: *Module, e: *Entry, a: At, ty: Type) Error!void {
        if (m.u.types.kind(ty) == .void and !ty.hasCv()) return;
        e.add(a, .{ .type = try d.numberOf(ty) });
    }
    pub fn numberOf(d: *Debug, ty: Type) Error!u32 {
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
        } else if (x.body_of != none) {
            depth = try d.enter(m, u.decl(x.body_of).scope);
            e.add(.name, .{ .text = try functionName(m, x.body_of) });
            try d.placed(&e, u.decl(x.body_of).loc);
        } else {
            e.add(.name, .{ .text = x.link });
            e.add(.artificial, .flag);
        }
        // Without the underline in front, as debuggers know it.
        const link = if (m.isPrefixed() and std.mem.startsWith(u8, x.link, "_")) x.link[1..] else x.link;
        e.add(.linkage_name, .{ .text = link });
        e.add(.low_pc, .{ .address = x.start });
        e.add(.high_pc, .{ .length = .{ x.start, x.end } });
        if (!isWasm(m)) e.add(.frame_base, .{ .expression = .frameBase() }) else if (x.frame != none) e.add(.frame_base, .{ .expression = .wasmFrameBase(x.frame) });
        try d.put(m, &e);
        try d.block(m, x, 0, 0);
        try d.close(m);
        try d.leave(m, depth);
    }
    /// The variables of a block and the blocks inside of it.
    fn block(d: *Debug, m: *Module, x: *const Item, number: u32, depth: u32) Error!void {
        const u = m.u;
        const mine = d.locals.items[x.first..][0..x.count];
        for (mine) |*y| {
            if (y.block != number) continue;
            const is_param = y.decl == none or u.decl(y.decl).kind == .parameter;
            var z: Entry = .{ .tag = if (is_param) .parameter else .variable };
            if (y.decl == none) {
                z.add(.name, .{ .text = "this" });
                z.add(.artificial, .flag);
                try d.typed(m, &z, .type, try thisType(m, if (x.body_of != none) x.body_of else x.decl));
            } else {
                z.add(.name, .{ .text = u.text(u.decl(y.decl).name) });
                try d.placed(&z, u.decl(y.decl).loc);
                try d.typed(m, &z, .type, u.decl(y.decl).ty);
            }
            if (y.how == .moving) {
                const out = try d.sink(m);
                if (try out.moreLocations(&.{ .path = "", .pieces = d.pieces.slice(), .points = d.points.slice() }, y.pieces)) |n| z.add(.location, .{ .locations = n });
            } else if (y.how != .gone) {
                var p: Expression = if (isWasm(m)) .fromFrame(y.from.off) else .at(y.from);
                if (y.after != none) p.further(y.after);
                if (y.how == .behind) p.byte(dwarf.op_deref);
                z.add(.location, .{ .expression = p });
            }
            try d.put(m, &z);
        }
        // Deeper than anybody looks.
        if (depth == 200) return;
        const blocks = d.blocks.items[x.first_block..][0..x.blocks];
        for (blocks, 0..) |*b, i| {
            if (i == number or b.parent != number) continue;
            const inner: u32 = @intCast(i);
            const shown = for (mine) |*y| {
                if (y.block == inner) break true;
            } else false;
            // One without variables is not shown: what is in it stands in the one around.
            if (!shown) {
                try d.block(m, x, inner, depth + 1);
                continue;
            }
            // Nothing is left of its code.
            if (b.n == 0) continue;
            const ranges = d.ranges.items[b.first..][0..b.n];
            var e: Entry = .{ .tag = .lexical_block, .children = true };
            if (ranges.len == 1) {
                e.add(.low_pc, .{ .address = ranges[0].start });
                e.add(.high_pc, .{ .length = .{ ranges[0].start, ranges[0].end } });
            } else {
                d.lists += 1;
                const out = try d.sink(m);
                try out.moreRanges(d.lists, ranges);
                e.add(.ranges, .{ .ranges = d.lists });
            }
            try d.put(m, &e);
            try d.block(m, x, inner, depth + 1);
            try d.close(m);
        }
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
            p.byte(dwarf.op_addr);
            e.add(.location, .{ .expression = p });
        }
        try d.put(m, &e);
        try d.leave(m, depth);
    }

    /// What `this` is in member function `f`.
    pub fn thisType(m: *Module, f: u32) Error!Type {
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

    pub fn sizeOf(m: *Module, ty: Type) Error!?u64 {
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
            .other_pointer => {
                e.tag = .pointer;
                e.add(.byte_size, .{ .byte = @intCast(12 - m.wordSize()) });
                try d.typed(m, &e, .type, t.pointee(n.a));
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
                    p.byte(dwarf.op_dup);
                    p.byte(dwarf.op_deref);
                    p.byte(dwarf.op_consts);
                    p.signed(try vtable.basePlace(m.p, decl, b.class));
                    p.byte(dwarf.op_plus);
                    p.byte(dwarf.op_deref);
                    p.byte(dwarf.op_plus);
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

/// The number of the language. DWARF 4 has none for the later versions of C and C++, and DWARF 5
/// none for those behind C17 and C++20.
fn languageOf(o: *const @import("features.sig").Options, version: u32) u16 {
    if (o.objc) return if (o.c) 0x10 else 0x11;
    if (!o.c) return if (version < 5) 0x21 else 0x2b;
    if (o.old == .c90) return 0x01;
    if (o.old == .c99 or version < 5) return 0x0c;
    return if (o.standard < 17) 0x1d else 0x2c;
}

test "the number of the language" {
    try std.testing.expectEqual(@as(u16, 0x21), languageOf(&.{}, 4));
    try std.testing.expectEqual(@as(u16, 0x0c), languageOf(&.{ .c = true, .standard = 17 }, 4));
    try std.testing.expectEqual(@as(u16, 0x2c), languageOf(&.{ .c = true, .standard = 17 }, 5));
    try std.testing.expectEqual(@as(u16, 0x01), languageOf(&.{ .c = true, .standard = 11, .old = .c90 }, 5));
}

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

pub fn writeFunction(u: *const unit.Unit, w: *Writer, f: u32) Writer.Error!void {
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
pub fn writeName(u: *const unit.Unit, w: *Writer, d: u32, depth: u32) Writer.Error!void {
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
pub fn writeOwner(u: *const unit.Unit, w: *Writer, s: u32, spaces: bool, depth: u32) Writer.Error!void {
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
pub fn writeType(u: *const unit.Unit, w: *Writer, ty: Type, depth: u32) Writer.Error!void {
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
        .special => {
            var buf: [40]u8 = undefined;
            try w.writeAll(Special.of(n.b).name(&buf));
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
