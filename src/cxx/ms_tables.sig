//! @zpm/cxx: the static data of classes and types as Visual C++ has them: tables of virtual functions
//! (`??_7`) with what dynamic_cast wants to know in front of them, tables of virtual bases (`??_8`),
//! type_info (`??_R0`) and the descriptions of classes (`??_R1` to `??_R4`).
//!
//! Every file that needs one has it, and the linker keeps one: there is no function that says where
//! they are. Numbers in the descriptions have 32 bits; addresses there count from the start of the
//! program where addresses have 64.

const std = @import("std");
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const layout = @import("layout.sig");
const mangle = @import("mangle.sig");
const convert_ = @import("convert.sig");
const module = @import("module.sig");
const ms_layout = @import("ms_layout.sig");
const ms_vtable = @import("ms_vtable.sig");
const ms_mangle = @import("ms_mangle.sig");
const ms_eh = @import("ms_eh.sig");

const none = base.none;
const Error = module.Error;
const Type = types.Type;
const Module = module.Module;
const Global = module.Global;

// ---- which there are ----

/// What a name of `w` is, or one of our own for what only this file sees.
fn linkOf(m: *Module, local: bool, what: []const u8, name: base.Error![]const u8) Error![]const u8 {
    const text = name catch |e| {
        if (e == error.NoSpace or !local) return e;
        return m.own(what);
    };
    const link = try m.kept(text);
    return if (local and m.links.get(try m.u.symbols.intern(link)) != null) m.own(what) else link;
}
fn mangler(m: *Module) ms_mangle.Mangler {
    return .init(m.u, m.name_buf);
}

/// The table that pointer number `index` of class `d` leads to (`ms_vtable.pointers`), or for
/// `.locator` what its first word does.
pub fn tableOf(m: *Module, d: u32, what: ms_mangle.Mangler.Table, index: u32, path: []const u32) Error!*Global {
    const kind: module.What = switch (what) {
        .vftable => .vftable,
        .vbtable => .vbtable,
        .locator => .locator,
    };
    const key = Module.keyOf(kind, d, index);
    if (m.known.get(key)) |g| return m.globals.at(g);
    const local = m.isInternal(d, 0);
    var w = mangler(m);
    if (local) m.u.log.quiet += 1;
    const link = linkOf(m, local, "table", w.table(what, d, path));
    if (local) m.u.log.quiet -= 1;
    return m.add(key, .{ .link = try link, .name = "", .kind = .variable, .what = kind, .decl = d, .n = index, .binding = if (local) .local else .once, .defined = true });
}

/// The std::type_info of a type; const and volatile do not count.
pub fn descriptorOf(m: *Module, of: Type) Error!*Global {
    const u = m.u;
    const ty = try u.types.withoutCv(try u.types.plain(of));
    const key = Module.keyOf(.type_info, ty.id, 0);
    if (m.known.get(key)) |g| return m.globals.at(g);
    _ = try convert_.needClass(m.p, ty, 0);
    const local = m.typeInternal(ty, 0);
    var w = mangler(m);
    if (local) u.log.quiet += 1;
    const link = linkOf(m, local, "type", w.typeDescriptor(ty));
    if (local) u.log.quiet -= 1;
    return m.add(key, .{ .link = try link, .name = "", .kind = .variable, .what = .type_info, .ty = ty, .binding = if (local) .local else .once, .defined = true });
}

/// `??_R3` and `??_R2` of class `d`.
fn describedBy(m: *Module, what: module.What, d: u32) Error!*Global {
    const key = Module.keyOf(what, d, 0);
    if (m.known.get(key)) |g| return m.globals.at(g);
    const local = m.isInternal(d, 0);
    var w = mangler(m);
    if (local) m.u.log.quiet += 1;
    const link = linkOf(m, local, "class", if (what == .hierarchy) w.hierarchy(d) else w.baseArray(d));
    if (local) m.u.log.quiet -= 1;
    return m.add(key, .{ .link = try link, .name = "", .kind = .variable, .what = what, .decl = d, .binding = if (local) .local else .once, .defined = true });
}
/// `??_R1`: base number `n` of class `d`, 0: itself. Two classes may say the same of a base.
fn baseOf(m: *Module, d: u32, n: u32, x: *const Base) Error!*Global {
    const key = Module.keyOf(.base_descriptor, d, n);
    if (m.known.get(key)) |g| return m.globals.at(g);
    const local = m.isInternal(d, 0) or m.isInternal(x.class, 0);
    var w = mangler(m);
    if (local) m.u.log.quiet += 1;
    const link = linkOf(m, local, "base", w.baseDescriptor(x.class, x.at, x.vbptr, x.entry, x.flags));
    if (local) m.u.log.quiet -= 1;
    const name = try link;
    if (m.links.get(try m.u.symbols.intern(name))) |g| {
        try m.known.put(key, g);
        return m.globals.at(g);
    }
    return m.add(key, .{ .link = name, .name = "", .kind = .variable, .what = .base_descriptor, .decl = d, .n = n, .binding = if (local) .local else .once, .defined = true });
}

/// The function that moves `this` or the result and calls `s.f`.
fn thunkOf(m: *Module, s: *const ms_vtable.Slot, v: mangle.Variant) Error!*Global {
    const f = (try m.functionOf(s.f, v)).*;
    const local = f.binding == .local;
    const link = if (local)
        try m.kept(try m.fmtText("thunk.{d}.{d}.{d}.{d}.{d}.{d}.{d}.{d}.{d}", .{ s.f, @backingInt(v), s.this.fixed, s.this.vtordisp, s.this.vbptr, s.this.entry, s.result.fixed, s.result.vbptr, s.result.entry }))
    else blk: {
        var w = mangler(m);
        break :blk try m.kept(try w.thunk(s.f, v, s.this, if (s.covariant) s.as else none));
    };
    if (m.links.get(try m.u.symbols.intern(link))) |g| return m.globals.at(g);
    const n = try m.ms_slots.add(s.*);
    return m.add(Module.keyOf(.thunk, s.f, m.globals.len), .{ .link = link, .name = "", .kind = .function, .what = .thunk, .decl = s.f, .variant = v, .n = n, .binding = if (local) .local else .once, .defined = true });
}

// ---- writing them ----

/// Words and addresses in a row.
pub const Out = struct {
    m: *Module,
    bytes: []u8,
    relocs: base.List(module.Reloc),
    n: usize = 0,

    /// `words`: how many there are, of 32 bits or addresses.
    pub fn init(m: *Module, a: *base.Arena, words: usize) Error!Out {
        return .{ .m = m, .bytes = try a.fill(u8, words * m.wordSize(), 0), .relocs = try .init(a, words * m.wordSize() / 4) };
    }
    pub fn int(o: *Out, x: i64) void {
        o.m.writeWord(o.bytes[o.n..][0..4], x);
        o.n += 4;
    }
    pub fn word(o: *Out, x: i64) void {
        const n = o.m.wordSize();
        o.m.writeWord(o.bytes[o.n..][0..n], x);
        o.n += n;
    }
    pub fn link(o: *Out, name: []const u8) Error!void {
        _ = try o.relocs.add(.{ .at = o.n, .link = name, .add = 0 });
        o.n += o.m.wordSize();
    }
    pub fn global(o: *Out, g: *Global) Error!void {
        try o.m.need(g);
        return o.link(g.link);
    }
    /// An address in 32 bits.
    pub fn short(o: *Out, g: *Global) Error!void {
        try o.m.need(g);
        return o.shortLink(g.link);
    }
    pub fn shortLink(o: *Out, name: []const u8) Error!void {
        _ = try o.relocs.add(.{ .at = o.n, .link = name, .add = 0, .short = true });
        o.n += 4;
    }
    pub fn object(o: *const Out, g: *const Global) module.Object {
        return .{ .g = g, .link = g.link, .size = o.n, .kind = .relro, .alignment = 4, .bytes = o.bytes[0..o.n], .relocs = o.relocs.slice() };
    }
};

/// Gives the backend the table, type information or description `g`.
pub fn write(m: *Module, g: *const Global, backend: anytype) Error!void {
    var a: base.Arena = .{ .mem = m.mem };
    const o = switch (g.what) {
        .vftable => return functions(m, &a, g, backend),
        .vbtable => try places(m, &a, g),
        .type_info => {
            const o = try descriptor(m, &a, g.ty);
            var x = o.object(g);
            x.kind = .data;
            x.alignment = m.wordSize();
            return backend.object(m, &x);
        },
        .locator => try locator(m, &a, g),
        .hierarchy => try hierarchy(m, &a, g.decl),
        .base_array => try array(m, &a, g.decl),
        .base_descriptor => try oneBase(m, &a, g.decl, g.n),
        .handler, .throw_info, .catchables, .catchable => try ms_eh.write(m, &a, g),
        else => return error.Unsupported,
    };
    var x = o.object(g);
    if (o.relocs.len == 0) x.kind = .rodata;
    return backend.object(m, &x);
}

fn functions(m: *Module, a: *base.Arena, g: *const Global, backend: anytype) Error!void {
    const u = m.u;
    const ps = try ms_vtable.pointers(u, a, g.decl, .vftable);
    const p = &ps[g.n];
    const slots = try ms_vtable.functions(u, a, g.decl, p);
    var o: Out = try .init(m, a, slots.len + 1);
    if (u.options.rtti) try o.global(try tableOf(m, g.decl, .locator, g.n, p.path));
    for (slots) |*s| {
        const f = u.funcOf(s.f);
        if (f.pure or f.deleted) {
            try o.link(m.syms.at(try m.library("_purecall")).link);
            continue;
        }
        const v: mangle.Variant = if (f.role == .destructor) .vector_deleting else .plain;
        try o.global(if (s.isDirect()) try m.functionOf(s.f, v) else try thunkOf(m, s, v));
    }
    var x = o.object(g);
    x.alignment = m.wordSize();
    if (u.options.rtti) x.front = m.wordSize();
    return backend.object(m, &x);
}

fn places(m: *Module, a: *base.Arena, g: *const Global) Error!Out {
    const ps = try ms_vtable.pointers(m.u, a, g.decl, .vbtable);
    const xs = try ms_vtable.displacements(m.u, a, g.decl, &ps[g.n]);
    var o: Out = try .init(m, a, xs.len);
    for (xs) |x| o.int(x);
    return o;
}

fn descriptor(m: *Module, a: *base.Arena, ty: Type) Error!Out {
    var w = mangler(m);
    const local = m.typeInternal(ty, 0);
    if (local) m.u.log.quiet += 1;
    const made = w.typeText(ty);
    if (local) m.u.log.quiet -= 1;
    const text = made catch |e| blk: {
        if (e == error.NoSpace or !local) return e;
        // A type without a name in the ABI: that of its symbol is no other's.
        break :blk (try descriptorOf(m, ty)).link;
    };
    const word = m.wordSize();
    var o: Out = try .init(m, a, 3 + text.len / word);
    try o.link(m.syms.at(try m.library("??_7type_info@@6B@")).link);
    o.word(0);
    @memcpy(o.bytes[o.n..][0..text.len], text);
    o.n += text.len + 1;
    return o;
}

fn locator(m: *Module, a: *base.Arena, g: *const Global) Error!Out {
    const u = m.u;
    const ps = try ms_vtable.pointers(u, a, g.decl, .vftable);
    const p = &ps[g.n];
    const wide = m.wordSize() == 8;
    var o: Out = try .init(m, a, 6);
    o.int(@intFromBool(wide));
    o.int(@intCast(p.at));
    // Where the vtordisp is, behind which this one lies.
    var displaced: i64 = 0;
    const c = u.classOf(g.decl).*;
    if (p.through != none) for (0..c.nvbases) |i| {
        if (u.extra.items[c.vbases + 3 * i] == p.through and (c.vtordisps >> @intCast(i)) & 1 != 0) displaced = @intCast(p.offset + 4);
    };
    o.int(displaced);
    try o.short(try descriptorOf(m, u.decl(g.decl).ty));
    try o.short(try describedBy(m, .hierarchy, g.decl));
    if (wide) try o.shortLink(g.link);
    return o;
}

/// A class in the list of a class and its bases.
pub const Base = struct {
    class: u32,
    /// How many of those behind it are its own.
    n: u32 = 0,
    /// Where it is: from the start, or from that of the virtual base that `entry` says.
    at: i32 = 0,
    vbptr: i32 = -1,
    entry: i32 = 0,
    flags: u32 = has_hierarchy,
    root: u32 = none,

    pub const not_visible = 1;
    pub const ambiguous = 2;
    const private = 4;
    const private_in_whole = 8;
    const is_virtual = 16;
    const has_hierarchy = 64;
};

fn countBases(u: *const unit.Unit, d: u32) usize {
    var n: usize = 1;
    for (u.basesOf(d)) |b| n += countBases(u, b.class);
    return n;
}
/// Class `d` and all its bases, each in front of its own.
pub fn basesOf(m: *Module, a: *base.Arena, d: u32) Error![]Base {
    const u = m.u;
    try layout.layOut(u, d);
    var list: base.List(Base) = try .init(a, countBases(u, d));
    _ = try list.add(.{ .class = d });
    try addBases(u, &list, 0);
    const all = list.slice();
    // A virtual one counts once, and those in it do.
    const seen = try a.fill(bool, all.len, false);
    var i: usize = 0;
    while (i < all.len) {
        const x = &all[i];
        const again = x.flags & Base.is_virtual != 0 and for (all[0..i], seen[0..i]) |y, s| {
            if (s and y.class == x.class and y.flags & Base.is_virtual != 0) break true;
        } else false;
        if (again) {
            i += x.n + 1;
            continue;
        }
        seen[i] = true;
        i += 1;
    }
    for (all, 0..) |*x, k| {
        var n: usize = 0;
        for (all, seen) |y, s| {
            if (s and y.class == x.class) n += 1;
        }
        if (n > 1) x.flags |= Base.ambiguous;
        if (k != 0 and x.root != none) {
            x.vbptr = @intCast(ms_layout.vbptrOffset(u, d));
            x.entry = @intCast(4 * try ms_vtable.entryOf(u, d, x.root, u.decl(d).loc));
        }
    }
    return all;
}
fn addBases(u: *unit.Unit, list: *base.List(Base), parent: u32) Error!void {
    const d = list.at(parent).class;
    for (0..u.basesOf(d).len) |i| {
        const b = u.basesOf(d)[i];
        const above = list.at(parent).*;
        var x: Base = .{ .class = b.class };
        if (b.access != .public) x.flags |= Base.private | Base.not_visible | Base.private_in_whole;
        if (b.virtual) {
            x.flags |= Base.is_virtual;
            x.root = b.class;
        } else {
            x.flags |= above.flags & (Base.not_visible | Base.private_in_whole);
            x.root = above.root;
            x.at = above.at + @as(i32, @intCast(b.offset));
        }
        const k = try list.add(x);
        try addBases(u, list, k);
        list.at(k).n = list.len - k - 1;
    }
}

fn hierarchy(m: *Module, a: *base.Arena, d: u32) Error!Out {
    const u = m.u;
    const all = try basesOf(m, a, d);
    var o: Out = try .init(m, a, 4);
    var flags: u32 = 0;
    for (all) |x| {
        if (u.basesOf(x.class).len > 1) flags |= 1;
        if (x.flags & Base.ambiguous != 0) flags |= 4;
    }
    if (flags & 1 != 0 and u.classOf(d).nvbases != 0) flags |= 2;
    o.int(0);
    o.int(flags);
    o.int(@intCast(all.len));
    try o.short(try describedBy(m, .base_array, d));
    return o;
}
fn array(m: *Module, a: *base.Arena, d: u32) Error!Out {
    const all = try basesOf(m, a, d);
    var o: Out = try .init(m, a, all.len + 1);
    for (all, 0..) |*x, i| try o.short(try baseOf(m, d, @intCast(i), x));
    o.int(0);
    return o;
}
fn oneBase(m: *Module, a: *base.Arena, d: u32, n: u32) Error!Out {
    const x = (try basesOf(m, a, d))[n];
    var o: Out = try .init(m, a, 7);
    try o.short(try descriptorOf(m, m.u.decl(x.class).ty));
    for ([_]i64{ x.n, x.at, x.vbptr, x.entry, x.flags }) |v| o.int(v);
    try o.short(try describedBy(m, .hierarchy, x.class));
    return o;
}

/// The pointers to tables in an object of class `d` at `at` of static data.
pub fn pointersIn(m: *Module, relocs: *base.List(module.Reloc), d: u32, at: u64) Error!void {
    const u = m.u;
    const mark = m.work.pos;
    defer m.work.pos = mark;
    for ([_]ms_vtable.Which{ .vftable, .vbtable }) |which| {
        for (try ms_vtable.pointers(u, &m.work, d, which), 0..) |*p, i| {
            const g = try tableOf(m, d, if (which == .vftable) .vftable else .vbtable, @intCast(i), p.path);
            try m.need(g);
            const to = at + p.at + if (which == .vbtable) @as(u64, @intCast(ms_layout.vbptrOffset(u, p.own))) else 0;
            const old = for (relocs.slice()) |r| {
                if (r.at == to) break true;
            } else false;
            if (!old) _ = try relocs.add(.{ .at = to, .link = g.link, .add = 0 });
        }
    }
}
