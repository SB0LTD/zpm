//! @zpm/cxx: the static data of classes with virtual functions and of types: vtables, VTTs, type
//! information and its names (Itanium C++ ABI, sections 2.5, 2.6 and 2.9), and which file has them.
//! vtable.sig says what is in a vtable.

const std = @import("std");
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const layout = @import("layout.sig");
const constant_ = @import("constant.sig");
const convert_ = @import("convert.sig");
const mangle = @import("mangle.sig");
const vtable = @import("vtable.sig");
const module = @import("module.sig");
const wasm_calls = @import("wasm_calls.sig");
const ms_tables = @import("ms_tables.sig");

const none = base.none;
const Error = module.Error;
const Type = types.Type;
const Module = module.Module;
const Global = module.Global;
const Special = mangle.Mangler.Special;

// ---- which there are ----

const Where = struct { binding: Global.Binding, defined: bool = true };

/// The file with the class's key function has its tables; without one, every file that needs them.
fn whereOf(m: *Module, d: u32) Error!Where {
    if (m.isInternal(d, 0)) return .{ .binding = .local };
    if (m.isTemplated(d) or m.insideFunction(d)) return .{ .binding = .once };
    const f = vtable.keyFunction(m.u, d);
    if (f == none) return .{ .binding = .once };
    // Every file that has the inline function has the tables too.
    if (m.u.funcOf(f).inline_later and try m.hasBody(f)) return .{ .binding = .once };
    return .{ .binding = .external, .defined = try m.hasBody(f) };
}

fn linkFor(m: *Module, what: Special, ty: Type, local: bool) Error![]const u8 {
    var w: mangle.Mangler = .init(m.u, m.name_buf);
    if (!local) return m.kept(try w.ofType(what, ty));
    // Types only this file sees may have no name in the ABI.
    m.u.log.quiet += 1;
    defer m.u.log.quiet -= 1;
    const name = w.ofType(what, ty) catch |e| return if (e == error.NoSpace) e else m.own(@tagName(what));
    const link = try m.kept(name);
    return if (m.links.get(try m.u.symbols.intern(link)) != null) m.own(@tagName(what)) else link;
}

pub fn vtableOf(m: *Module, d: u32) Error!*Global {
    const key = Module.keyOf(.vtable, d, 0);
    if (m.known.get(key)) |g| return m.globals.at(g);
    const w = try whereOf(m, d);
    return m.add(key, .{ .link = try linkFor(m, .vtable, m.u.decl(d).ty, w.binding == .local), .name = "", .kind = .variable, .what = .vtable, .decl = d, .binding = w.binding, .defined = w.defined });
}

pub fn vttOf(m: *Module, d: u32) Error!*Global {
    const key = Module.keyOf(.vtt, d, 0);
    if (m.known.get(key)) |g| return m.globals.at(g);
    const w = try whereOf(m, d);
    return m.add(key, .{ .link = try linkFor(m, .vtt, m.u.decl(d).ty, w.binding == .local), .name = "", .kind = .variable, .what = .vtt, .decl = d, .binding = w.binding, .defined = w.defined });
}

/// The vtables of `d` while its base `x` is made: the `n`th of them.
fn constructionOf(m: *Module, d: u32, n: u32, x: *const vtable.Sub) Error!*Global {
    const key = Module.keyOf(.construction, d, n);
    if (m.known.get(key)) |g| return m.globals.at(g);
    const w = try whereOf(m, d);
    const link = blk: {
        if (w.binding == .local) break :blk try m.own("construction");
        var name: mangle.Mangler = .init(m.u, m.name_buf);
        break :blk try m.kept(try name.ofConstruction(m.u.decl(d).ty, x.at, m.u.decl(x.class).ty));
    };
    return m.add(key, .{ .link = link, .name = "", .kind = .variable, .what = .construction, .decl = d, .sub = x.class, .at = x.at, .is_virtual = x.is_virtual, .binding = w.binding, .defined = true });
}

/// The function that moves `this` or the result and calls `s.f`. It is where that is.
pub fn thunkOf(m: *Module, s: *const vtable.Slot) Error!*Global {
    const f = (try m.functionOf(s.f, s.variant)).*;
    const link = blk: {
        if (f.binding == .local) {
            const r: vtable.Adjust = s.result orelse .{};
            break :blk try m.kept(try m.fmtText("thunk.{d}.{s}.{d}.{d}.{d}.{d}.{d}", .{ s.f, @tagName(s.variant), s.this.fixed, s.this.vcall, @intFromBool(s.result != null), r.fixed, r.vcall }));
        }
        var w: mangle.Mangler = .init(m.u, m.name_buf);
        break :blk try m.kept(try w.thunk(s.f, s.variant, s.this, s.result));
    };
    if (m.links.get(try m.u.symbols.intern(link))) |g| return m.globals.at(g);
    return m.add(Module.keyOf(.thunk, s.f, m.globals.len), .{
        .link = link,
        .name = "",
        .kind = .function,
        .what = .thunk,
        .decl = s.f,
        .variant = s.variant,
        .this = s.this,
        .result = s.result,
        .binding = f.binding,
        .defined = f.defined,
    });
}

/// What has to be there because virtual function `f`, which other files can see, is here.
pub fn needWith(m: *Module, f: u32) Error!void {
    const u = m.u;
    const mark = m.work.pos;
    defer m.work.pos = mark;
    const list = try vtable.thunks(m.p, &m.work, f);
    for (list.slice()) |*s| try m.need(try thunkOf(m, s));
    const d = u.memberOf(f).?;
    if (m.isTemplated(d) or vtable.keyFunction(u, d) != f or u.funcOf(f).inline_later) return;
    try m.need(try vtableOf(m, d));
    if (u.classOf(d).nvbases != 0) try m.need(try vttOf(m, d));
    if (!std.mem.eql(u8, u.text(u.decl(d).name), "__fundamental_type_info")) return;
    // The library itself: it has the information of all types without classes.
    m.fundamentals = true;
    for (std.enums.values(types.Kind)) |k| {
        const ty = Type.basic(k);
        if (!isBasic(k)) continue;
        try provide(m, ty);
        try provide(m, try u.types.pointer(ty));
        try provide(m, try u.types.pointer(try u.types.withCv(ty, true, false)));
    }
}
fn provide(m: *Module, ty: Type) Error!void {
    const g = try infoOf(m, ty);
    if (!g.defined) {
        // Somebody may have asked for it before it was known that it is here.
        g.defined = true;
        g.needed = false;
    }
    try m.need(g);
}

// ---- type information ----

fn isBasic(k: types.Kind) bool {
    return @backingInt(k) <= @backingInt(types.Kind.nullptr);
}
/// Of these the C++ library has the information.
fn isFundamental(m: *const Module, ty: Type) bool {
    const t = &m.u.types;
    if (isBasic(t.kind(ty))) return true;
    if (t.kind(ty) != .pointer) return false;
    const to = t.pointee(ty);
    return isBasic(t.kind(to)) and !to.is_volatile and !to.is_restrict;
}
/// Whether the type names a class nothing is known of: then other files know more.
fn isIncomplete(m: *const Module, ty: Type) bool {
    const t = &m.u.types;
    return switch (t.kind(ty)) {
        .record => !m.u.classOf(m.u.classType(ty).?).complete,
        .pointer => isIncomplete(m, t.pointee(ty)),
        .member_ptr => isIncomplete(m, t.memberClass(ty)) or isIncomplete(m, t.node(ty).a),
        else => false,
    };
}

/// The std::type_info of a type; const and volatile do not count.
pub fn infoOf(m: *Module, of: Type) Error!*Global {
    const u = m.u;
    if (u.target.msvc()) return ms_tables.descriptorOf(m, of);
    const ty = try u.types.withoutCv(try u.types.plain(of));
    const key = Module.keyOf(.type_info, ty.id, 0);
    if (m.known.get(key)) |g| return m.globals.at(g);
    var w: Where = .{ .binding = .once };
    if (isFundamental(m, ty)) {
        // `long double` and `__float128` may be one type for the ABI: then they have one of these.
        const link = try linkFor(m, .typeinfo, ty, false);
        if (m.links.get(try u.symbols.intern(link))) |g| return m.globals.at(g);
        w = .{ .binding = .external, .defined = m.fundamentals };
    } else {
        const class = try convert_.needClass(m.p, ty, 0);
        if (m.typeInternal(ty, 0) or isIncomplete(m, ty)) {
            w.binding = .local;
        } else if (class) |d| {
            if (try vtable.isDynamic(u, d)) w = try whereOf(m, d);
        }
    }
    return m.add(key, .{ .link = try linkFor(m, .typeinfo, ty, w.binding == .local), .name = "", .kind = .variable, .what = .type_info, .ty = ty, .binding = w.binding, .defined = w.defined });
}

/// Its name, a string: the mangled type.
fn nameOf(m: *Module, ty: Type) Error!*Global {
    const u = m.u;
    const key = Module.keyOf(.type_name, ty.id, 0);
    if (m.known.get(key)) |g| return m.globals.at(g);
    const info = (try infoOf(m, ty)).*;
    const local = info.binding == .local;
    const link = try linkFor(m, .typeinfo_name, ty, local);
    const prefix = if (m.isPrefixed()) "__ZTS" else "_ZTS";
    // A type without a name in the ABI has that of its symbol.
    const name = if (std.mem.startsWith(u8, link, prefix)) link[prefix.len..] else link;
    return m.add(key, .{ .link = link, .name = u.text(try u.symbols.intern(name)), .kind = .variable, .what = .type_name, .ty = ty, .binding = info.binding, .defined = true });
}

// ---- writing them ----

/// Words and addresses in a row.
const Out = struct {
    m: *Module,
    bytes: []u8,
    relocs: base.List(module.Reloc),
    n: usize = 0,

    fn init(m: *Module, a: *base.Arena, words: usize) Error!Out {
        return .{ .m = m, .bytes = try a.fill(u8, words * m.wordSize(), 0), .relocs = try .init(a, words) };
    }
    fn word(o: *Out, x: i64) void {
        const n = o.m.wordSize();
        o.m.writeWord(o.bytes[o.n..][0..n], x);
        o.n += n;
    }
    /// Two numbers of 32 bits; alone the first one, and in front of an address a gap where one is.
    fn halves(o: *Out, x: u32, y: ?u32) void {
        if (o.m.wordSize() == 8) {
            const z: u64 = y orelse 0;
            return o.word(@bitCast(if (o.m.u.target.isBig()) (@as(u64, x) << 32) | z else x | (z << 32)));
        }
        o.word(x);
        if (y) |z| o.word(z);
    }
    fn link(o: *Out, name: []const u8, add: i64) Error!void {
        _ = try o.relocs.add(.{ .at = o.n, .link = name, .add = add });
        o.n += o.m.wordSize();
    }
    fn global(o: *Out, g: *Global, add: i64) Error!void {
        try o.m.need(g);
        return o.link(g.link, add);
    }
    fn library(o: *Out, name: []const u8, add: i64) Error!void {
        const s = o.m.syms.at(try o.m.library(name)).*;
        // Those of the tables of functions end the program.
        if (std.mem.startsWith(u8, name, "__cxa_")) try wasm_calls.library(o.m, s.text, &.{}, null);
        return o.link(s.link, add);
    }
    fn object(o: *const Out, g: *const Global) module.Object {
        return .{ .g = g, .link = g.link, .size = o.n, .kind = .relro, .alignment = o.m.wordSize(), .bytes = o.bytes[0..o.n], .relocs = o.relocs.slice() };
    }
};

/// Gives the backend the vtable, VTT, type information or name `g`.
pub fn write(m: *Module, g: *const Global, backend: anytype) Error!void {
    var a: base.Arena = .{ .mem = m.mem };
    if (g.what == .type_name) {
        const bytes = try a.fill(u8, g.name.len + 1, 0);
        @memcpy(bytes[0..g.name.len], g.name);
        return backend.object(m, &module.Object{ .g = g, .link = g.link, .size = bytes.len, .kind = .rodata, .alignment = 1, .bytes = bytes });
    }
    const o = switch (g.what) {
        .vtable => try group(m, &a, &(try vtable.group(m.p, &a, g.decl)), g.decl),
        .construction => try group(m, &a, &(try vtable.construction(m.p, &a, g.decl, g.sub, g.at, g.is_virtual)), g.sub),
        .vtt => try pointerList(m, &a, g.decl),
        .type_info => try describe(m, &a, g.ty),
        else => return error.Unsupported,
    };
    return backend.object(m, &o.object(g));
}

fn group(m: *Module, a: *base.Arena, x: *const vtable.Group, d: u32) Error!Out {
    const u = m.u;
    var o: Out = try .init(m, a, x.entries.len);
    for (x.entries.slice()) |*e| switch (e.*) {
        .number => |n| o.word(n),
        .type_info => if (u.options.rtti) try o.global(try infoOf(m, u.decl(d).ty), 0) else o.word(0),
        .function => |*s| {
            const f = u.funcOf(s.f);
            if (f.pure) {
                try o.library("__cxa_pure_virtual", 0);
            } else if (f.deleted) {
                try o.library("__cxa_deleted_virtual", 0);
            } else try o.global(if (s.isDirect()) try m.functionOf(s.f, s.variant) else try thunkOf(m, s), 0);
        },
    };
    return o;
}

fn pointerList(m: *Module, a: *base.Arena, d: u32) Error!Out {
    const x = try vtable.vtt(m.p, a, d);
    var o: Out = try .init(m, a, x.list.len);
    for (x.list.slice()) |w| {
        const mark = a.pos;
        defer a.pos = mark;
        const sub: ?*const vtable.Sub = if (w.sub == none) null else x.subs.at(w.sub);
        const g = if (sub) |s| try vtable.construction(m.p, a, d, s.class, s.at, s.is_virtual) else try vtable.group(m.p, a, d);
        const point = g.pointOf(w.at) orelse return m.fail(m.u.decl(d).loc, "the vtables of '{s}' are not supported yet", m.u.decl(d).name);
        try o.global(if (sub) |s| try constructionOf(m, d, w.sub, s) else try vtableOf(m, d), point);
    }
    return o;
}

const constant_flag = 1;
const volatile_flag = 2;
const restrict_flag = 4;
const incomplete_flag = 8;
const incomplete_class_flag = 16;
const noexcept_flag = 64;

fn describe(m: *Module, a: *base.Arena, ty: Type) Error!Out {
    const u = m.u;
    const t = &u.types;
    const class = u.classType(ty);
    const bases: []const unit.Base = if (class) |d| (if (u.classOf(d).complete) u.basesOf(d) else &.{}) else &.{};
    var o: Out = try .init(m, a, 6 + 2 * bases.len);
    const single = class != null and bases.len == 1 and try isSingle(m, class.?);
    // The object is one of a class of the library, whose vtable begins with two other words.
    try o.library(switch (t.kind(ty)) {
        .record => if (bases.len == 0) "_ZTVN10__cxxabiv117__class_type_infoE" else if (single) "_ZTVN10__cxxabiv120__si_class_type_infoE" else "_ZTVN10__cxxabiv121__vmi_class_type_infoE",
        .pointer => "_ZTVN10__cxxabiv119__pointer_type_infoE",
        .member_ptr => "_ZTVN10__cxxabiv129__pointer_to_member_type_infoE",
        .array => "_ZTVN10__cxxabiv117__array_type_infoE",
        .func => "_ZTVN10__cxxabiv120__function_type_infoE",
        .enum_ => "_ZTVN10__cxxabiv116__enum_type_infoE",
        else => "_ZTVN10__cxxabiv123__fundamental_type_infoE",
    }, vtable.head * @as(i64, m.wordSize()));
    try o.global(try nameOf(m, ty), 0);
    switch (t.kind(ty)) {
        .pointer, .member_ptr => {
            const n = t.node(ty).a;
            var flags: u32 = 0;
            if (n.is_const) flags |= constant_flag;
            if (n.is_volatile) flags |= volatile_flag;
            if (n.is_restrict) flags |= restrict_flag;
            if (isIncomplete(m, n)) flags |= incomplete_flag;
            var to = try t.withoutCv(n);
            if (t.kind(to) == .func and t.node(to).flags.noexcept) {
                flags |= noexcept_flag;
                var how = t.funcInfo(to);
                how.noexcept = false;
                to = try t.func(t.node(to).a, t.params_of(to), how);
            }
            const member = t.kind(ty) == .member_ptr;
            if (member and isIncomplete(m, t.memberClass(ty))) flags |= incomplete_class_flag;
            o.halves(flags, null);
            try o.global(try infoOf(m, to), 0);
            if (member) try o.global(try infoOf(m, t.memberClass(ty)), 0);
        },
        .record => if (single) {
            try o.global(try infoOf(m, bases[0].ty), 0);
        } else if (bases.len != 0) {
            try layout.layOut(u, class.?);
            const mark = u.stack.len;
            defer u.stack.len = mark;
            o.halves(try repeats(u, class.?, mark), @intCast(bases.len));
            for (bases) |*b| {
                try o.global(try infoOf(m, b.ty), 0);
                // Of a virtual base: where its vtable says where it is.
                const at: i64 = if (b.virtual) try vtable.basePlace(m.p, class.?, b.class) else @intCast(b.offset);
                o.word(at * 256 + @as(i64, @intFromBool(b.virtual)) + @as(i64, if (b.access == .public) 2 else 0));
            }
        },
        else => {},
    }
    return o;
}

/// One public base that is not virtual and begins where the class does.
fn isSingle(m: *Module, d: u32) Error!bool {
    const u = m.u;
    try layout.layOut(u, d);
    const b = u.basesOf(d)[0];
    if (b.virtual or b.access != .public or b.offset != 0) return false;
    const base_has = try vtable.isDynamic(u, b.class);
    return u.classOf(b.class).empty or base_has == try vtable.isDynamic(u, d);
}

/// Whether a class is there twice (1), or a virtual base is reached on two ways (2). Pairs on
/// `Unit.stack` from `mark`: class, whether it was virtual.
fn repeats(u: *unit.Unit, d: u32, mark: u32) Error!u32 {
    var flags: u32 = 0;
    for (u.basesOf(d)) |b| {
        const kind: u32 = @intFromBool(b.virtual);
        var known = false;
        const xs = u.stack.from(mark);
        var i: usize = 0;
        while (i < xs.len) : (i += 2) if (xs[i] == b.class) {
            if (xs[i + 1] == 1 and b.virtual) flags |= 2 else flags |= 1;
            known = known or xs[i + 1] == kind;
        };
        if (!known) _ = try u.stack.addAll(&.{ b.class, kind });
        flags |= try repeats(u, b.class, mark);
    }
    return flags;
}

/// What dynamic_cast is told about the way from `to` back to its base `from`: how far that is, or
/// -1: unknown, -2: it is no public base, -3: it is one several times.
pub fn hintOf(u: *unit.Unit, from: u32, to: u32) Error!i64 {
    try layout.layOut(u, to);
    var n: u32 = 0;
    var at: u64 = 0;
    var virtual_ = false;
    publicWays(u, to, from, 0, &n, &at, &virtual_);
    if (virtual_) return -1;
    return switch (n) {
        0 => -2,
        1 => @intCast(at),
        else => -3,
    };
}
fn publicWays(u: *const unit.Unit, d: u32, to: u32, off: u64, n: *u32, at: *u64, virtual_: *bool) void {
    for (u.basesOf(d)) |b| {
        if (b.access != .public) continue;
        if (b.virtual) {
            if (b.class == to or hasBase(u, b.class, to)) virtual_.* = true;
            continue;
        }
        if (b.class == to) {
            n.* += 1;
            at.* = off + b.offset;
        } else publicWays(u, b.class, to, off + b.offset, n, at, virtual_);
    }
}
fn hasBase(u: *const unit.Unit, d: u32, to: u32) bool {
    for (u.basesOf(d)) |b| if (b.class == to or hasBase(u, b.class, to)) return true;
    return false;
}

// ---- constants ----

/// The vtable pointers in the object of type `ty` at `at` of static data that has these cells.
pub fn pointersIn(m: *Module, relocs: *base.List(module.Reloc), cells: []const constant_.Cell, ty: Type, at: u64, loc: u32) Error!void {
    var x: Pointers = .{ .m = m, .relocs = relocs, .cells = cells, .loc = loc };
    return x.inObject(ty, at, false);
}

const Pointers = struct {
    m: *Module,
    relocs: *base.List(module.Reloc),
    cells: []const constant_.Cell,
    loc: u32,

    /// `shared`: in a union, where an object is only there when its cell says so.
    fn inObject(x: *Pointers, ty: Type, at: u64, shared: bool) Error!void {
        const m = x.m;
        const u = m.u;
        if (!try hasPointers(m, ty)) return;
        if (u.types.kind(ty) == .array) {
            const of = u.types.node(ty).a;
            const size = (try layout.sizeOf(u, of, x.loc)).size;
            for (0..@intCast(u.types.arrayLen(ty))) |k| try x.inObject(of, at + k * size, shared);
            return;
        }
        const d = u.classType(u.types.cvOf(ty)).?;
        if (try vtable.isDynamic(u, d)) {
            if (shared) {
                for (x.cells) |c| {
                    if (c.set and c.at == at * 8 and c.ty.sameBare(ty)) break;
                } else return;
            }
            if (u.target.msvc()) try ms_tables.pointersIn(m, x.relocs, d, at) else try x.tables(d, at);
        }
        const inside = shared or u.classOf(d).key == .@"union";
        try x.inFields(d, at, inside);
        const c = u.classOf(d).*;
        for (0..c.nvbases) |k| {
            const v = u.extra.items[c.vbases + 3 * k];
            try x.inFields(v, at + layout.virtualBase(u, d, v).?, inside);
        }
    }
    fn tables(x: *Pointers, d: u32, at: u64) Error!void {
        const m = x.m;
        const u = m.u;
        {
            const mark = m.work.pos;
            defer m.work.pos = mark;
            const g = try vtable.group(m.p, &m.work, d);
            const list_ = try vtable.pointers(m.p, &m.work, d);
            const table = try vtableOf(m, d);
            try m.need(table);
            for (list_.slice()) |y| {
                const point = g.pointOf(y.at) orelse return m.fail(x.loc, "the vtables of '{s}' are not supported yet", u.decl(d).name);
                const old = for (x.relocs.slice()) |r| {
                    if (r.at == at + y.at) break true;
                } else false;
                if (!old) _ = try x.relocs.add(.{ .at = at + y.at, .link = table.link, .add = point });
            }
        }
    }
    fn inFields(x: *Pointers, d: u32, at: u64, shared: bool) Error!void {
        const u = x.m.u;
        for (u.basesOf(d)) |b| if (!b.virtual) try x.inFields(b.class, at + b.offset, shared);
        for (u.fieldsOf(d)) |f| if (!u.fieldOf(f).is_bits and !u.types.isRef(u.decl(f).ty)) try x.inObject(u.decl(f).ty, at + u.fieldOf(f).offset, shared);
    }
};
/// Whether there is a vtable pointer in objects of this type.
fn hasPointers(m: *Module, ty: Type) Error!bool {
    const u = m.u;
    if (u.types.isRef(ty)) return false;
    const d = u.classType(u.types.cvOf(ty)) orelse return false;
    if (try vtable.isDynamic(u, d)) return true;
    for (u.basesOf(d)) |b| if (try hasPointers(m, b.ty)) return true;
    for (u.fieldsOf(d)) |f| if (try hasPointers(m, u.decl(f).ty)) return true;
    return false;
}
