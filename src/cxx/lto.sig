//! @zpm/cxx: `-flto` for C++. Functions other files may call leave this one in a section `.sig_lto`
//! (src/opt/lto.sig has the format), and calls find those of other files, of C too.
//!
//! Inline functions and templates do not travel: every file that calls one has its body. Where an exported
//! function calls one, a copy goes along inside of it, or it is named if this file has it too.
//!
//! All memory is that of `Config.inlining`. When it is full, less is copied.

const std = @import("std");
const opt = @import("opt");
const base = @import("base.sig");
const module = @import("module.sig");
const inline_ = @import("inline.sig");
const lower = @import("lower.sig");

const ir = opt.ir;
const format = opt.lto;
const whole = opt.whole;
const none = base.none;
const Module = module.Module;
const Global = module.Global;
const Table = module.Table;
const Error = module.Error;

pub const Config = struct {
    /// The sections of other files, one behind the other.
    packages: []const u8 = "",
    /// The same of members of archives.
    archived: []const u8 = "",
    key: format.Key = @splat(0),
    /// Whether this file gets a section.
    write: bool = false,
};

const Pack = struct {
    symbols: []const format.Symbol,
    kinds: []const format.Kind,
    /// This file's number for each symbol: as a function to call, and behind those as an address.
    table: []u32,
};
const Entry = struct {
    pack: u32,
    body: format.Packed,
    archived: bool,
    state: enum { unknown, no, yes } = .unknown,
    /// Asks the linker for the member of the archive.
    pulled: bool = false,
    kept: whole.Kept = undefined,
};

pub const State = struct {
    config: Config = .{},
    packs: base.List(Pack) = .{ .items = &.{} },
    entries: base.List(Entry) = .{ .items = &.{} },
    /// The name of a function to its entry.
    names: ?Table = null,
};

/// Kept functions of other files have numbers behind those of this one's globals.
fn first(m: *const Module) u32 {
    return @intCast(m.globals.items.len);
}

/// Reads the packages, before the first function is made.
pub fn open(m: *Module) Error!void {
    const c = m.lto.config;
    if (!m.inl.isOn() or c.packages.len + c.archived.len == 0) return;
    const mark = m.inl.room.pos;
    list(m) catch |e| switch (e) {
        // Then nothing is known of other files.
        error.NoSpace => {
            m.inl.room.pos = mark;
            m.lto = .{ .config = c };
        },
        else => return e,
    };
}
fn wrong(m: *Module) Error {
    return m.fail(0, "the functions of other files for -flto are damaged", none);
}
fn list(m: *Module) Error!void {
    const c = m.lto.config;
    // How many there are.
    var packs: u32 = 0;
    var functions: u32 = 0;
    for ([_][]const u8{ c.packages, c.archived }) |bytes| {
        var in: format.In = .{ .bytes = bytes };
        while (format.Package.next(&in) catch return wrong(m)) |p| {
            if (!std.mem.eql(u8, &p.key, &c.key)) continue;
            packs += 1;
            var r = format.Reader.init(p) catch return wrong(m);
            while (r.symbol() catch return wrong(m)) |_| {}
            while (r.function() catch return wrong(m)) |f| {
                if (f.symbol >= r.nsymbols) return wrong(m);
                functions += 1;
            }
        }
    }
    if (functions == 0) return;
    const a = &m.inl.room;
    const x = &m.lto;
    x.packs = try .init(a, packs);
    x.entries = try .init(a, functions);
    var names: Table = try .init(a, functions);
    for ([_][]const u8{ c.packages, c.archived }, [_]bool{ false, true }) |bytes, archived| {
        // An object without a type for the name cannot ask for the member.
        if (archived and m.arch.isWasm()) continue;
        var in: format.In = .{ .bytes = bytes };
        while (format.Package.next(&in) catch return wrong(m)) |p| {
            if (!std.mem.eql(u8, &p.key, &c.key)) continue;
            var r = format.Reader.init(p) catch return wrong(m);
            const n = r.nsymbols;
            const symbols = try a.take(format.Symbol, n);
            const kinds = try a.take(format.Kind, n);
            for (symbols, kinds) |*s, *k| {
                s.* = (r.symbol() catch return wrong(m)) orelse return wrong(m);
                k.* = s.kind;
            }
            // To the functions.
            if ((r.symbol() catch return wrong(m)) != null) return wrong(m);
            const pack = try x.packs.add(.{ .symbols = symbols, .kinds = kinds, .table = try a.fill(u32, 2 * @as(usize, n), none) });
            while (r.function() catch return wrong(m)) |f| {
                if (kinds[f.symbol] != .callee) return wrong(m);
                const key = try m.u.symbols.intern(symbols[f.symbol].name);
                if (names.get(key)) |e| {
                    // Nobody knows which one the linker will take.
                    x.entries.at(e).state = .no;
                } else try names.put(key, try x.entries.add(.{ .pack = pack, .body = f, .archived = archived }));
            }
        }
    }
    x.names = names;
}

/// The function another file has for `sym`; `g`: what this file knows of it.
pub fn find(m: *Module, sym: u32, g: ?*const Global) ?*const whole.Kept {
    const x = &m.lto;
    const names = if (x.names) |*t| t else return null;
    if (sym >= m.syms.len or m.syms.at(sym).kind == .blob) return null;
    if (g) |y| {
        if (y.kind != .function or y.defined or y.binding != .external or y.alias != null or y.noreturn_ or y.what != .function) return null;
        if (m.u.decl(y.decl).flags.no_inline) return null;
    }
    const name = m.u.symbols.find(m.syms.at(sym).link) orelse return null;
    const i = names.get(name) orelse return null;
    const e = x.entries.at(i);
    if (e.state == .unknown) e.state = if (make(m, e, first(m) + i)) .yes else .no;
    return if (e.state == .yes) &e.kept else null;
}
fn make(m: *Module, e: *Entry, id: u32) bool {
    if (e.body.wish != .always and e.body.cost > whole.max_cost) return false;
    const p = m.lto.packs.at(e.pack);
    const a = &m.inl.room;
    const mark = a.pos;
    // The body is made where it stays: what is only for a moment is in front of it and small.
    // An instruction has a few bytes there, and here a hundred.
    const left = a.left();
    var near: base.Arena = .{ .mem = left[0..@min(left.len, (1 << 16) + 256 * e.body.body.len) & ~@as(usize, 15)], .commit = a.commit };
    var s: ir.Scratch = .{ .mem = near.rest() catch return false };
    const b = format.decode(e.body.body, &s, .int(m.wordSize()), p.kinds) catch return false;
    a.pos = std.mem.alignForward(usize, mark, 16) + s.pos;
    const n: u32 = @intCast(p.symbols.len);
    for (@constCast(b.insts)) |*i| if ((i.op == .call or i.op == .sym) and i.aux != none) {
        const y = p.symbols[i.aux];
        if (y.kind != .bytes) {
            if (globalNamed(m, y.name)) |g| {
                // A static thing of this file with the same name is another one.
                if (g.isLocal()) {
                    a.pos = mark;
                    return false;
                }
            } else if (m.arch.isWasm()) {
                // Its type is not known.
                a.pos = mark;
                return false;
            }
        }
        if (i.op == .sym) i.aux += n;
    };
    e.kept = .{ .body = b, .cost = e.body.cost, .id = id, .wish = e.body.wish };
    return true;
}
fn globalNamed(m: *Module, name: []const u8) ?*Global {
    const y = m.u.symbols.find(name) orelse return null;
    return m.globals.at(m.links.get(y) orelse return null);
}

pub fn isForeign(m: *const Module, k: *const whole.Kept) bool {
    return k.id >= first(m);
}
/// This file's numbers for what `k` names.
pub fn numbers(m: *Module, k: *const whole.Kept) Error![]const u32 {
    const e = m.lto.entries.at(k.id - first(m));
    const p = m.lto.packs.at(e.pack);
    e.pulled = e.archived;
    const n = p.symbols.len;
    for (k.body.insts) |*i| {
        if ((i.op != .call and i.op != .sym) or i.aux == none or p.table[i.aux] != none) continue;
        const y = p.symbols[i.aux % n];
        const g = if (y.kind == .bytes) null else globalNamed(m, y.name);
        p.table[i.aux] = if (y.kind == .bytes)
            try m.constant(y.name, @as(u32, 1) << @intCast(y.log2_align))
        else if (i.op == .call)
            (if (g) |x| try m.calleeOf(x) else try m.symNamed(try nameOf(m, y.name), false))
        else if (g) |x|
            try m.symOf(x)
        else
            // It is in another file, and may be in a shared library.
            try m.symNamed(try nameOf(m, y.name), switch (m.format) {
                .elf => m.o.pic or m.o.pie,
                .macho => true,
                .coff => false,
            });
    }
    return p.table;
}
fn nameOf(m: *Module, name: []const u8) Error![]const u8 {
    return m.u.text(try m.u.symbols.intern(name));
}

// ---- writing ----

const Writer = struct {
    b: format.Builder,
    /// Twice a symbol of this file, plus one for its address, to the one of the package.
    known: Table,
    /// The label of a constant to its number in `Module.pool`.
    constants: Table,
};

/// Writes the section with what other files may copy, and asks for the members of archives that this one
/// has copied from.
pub fn end(m: *Module) Error!void {
    for (m.lto.entries.slice()) |*e| if (e.pulled) {
        const name = m.lto.packs.at(e.pack).symbols[e.body.symbol].name;
        try m.print("\t.globl {s}\n", .{try m.quoted(name)});
    };
    if (!m.lto.config.write or !m.inl.isOn()) return;
    write(m) catch |e| switch (e) {
        // Then other files call this one's functions as they are.
        error.NoSpace => {},
        else => return e,
    };
}
fn write(m: *Module) Error!void {
    const count = m.globals.len;
    {
        // Data of reports in functions that are only looked at here: nothing in this file names it.
        const text = if (m.out) |o| o.end else 0;
        defer if (m.out) |o| {
            o.end = text;
        };
        for (0..count) |i| {
            const g = m.globals.at(@intCast(i));
            if (!isShared(m, g) or g.seen) continue;
            g.seen = true;
            _ = try m.inl.wanted.add(@intCast(i));
            try inline_.summarize(m);
        }
    }
    const a = &m.inl.room;
    const left = a.mem.len - @min(a.mem.len, a.pos + 64);
    // Text is four times as long; what does not fit into this is a file of many small functions.
    const size = @min(left / 4, 16 << 20) & ~@as(usize, 15);
    var w: Writer = .{
        .b = .{ .symbols = .{ .mem = try a.take(u8, size) }, .functions = .{ .mem = try a.take(u8, size) } },
        .known = try .init(a, @min(1 << 17, size / 64)),
        .constants = try .init(a, @max(16, m.pool.len)),
    };
    for (m.pool.slice(), 0..) |*c, i| try w.constants.put(try m.u.symbols.intern(c.link), @intCast(i));
    for (0..count) |i| {
        const g = m.globals.at(@intCast(i));
        if (!isShared(m, g) or g.kept == none) continue;
        const k = m.inl.fns.at(g.kept);
        if (k.kept.body.insts.len == 0 or k.blobs.len != 0 or changesMore(m, &k.kept)) continue;
        share(m, &w, g, &k.kept) catch |e| switch (e) {
            // Something in it does not leave the file, or there is no more room.
            error.Unsupported, error.NoSpace => {},
            else => return e,
        };
    }
    if (w.b.nfunctions == 0) return;
    var out: format.Out = .{ .mem = try a.take(u8, w.b.symbols.n + w.b.functions.n + 100) };
    try w.b.finish(m.lto.config.key, &out);
    switch (m.format) {
        // Linkers leave these out of what they make.
        .elf => if (m.arch.isWasm()) try m.print("\t.section .sig_lto,\"\",@\n", .{}) else try m.print("\t.section .sig_lto,\"e\",{c}progbits\n", .{m.sigil()}),
        .coff => try m.print("\t.section .sig_lto,\"yn\"\n", .{}),
        .macho => try m.print("\t.section __DWARF,__sig_lto,regular,debug\n", .{}),
    }
    const text = out.slice();
    var i: usize = 0;
    while (i < text.len) : (i += 32) {
        for (text[i..@min(text.len, i + 32)], 0..) |c, k| try m.print("{s}{d}", .{ if (k == 0) "\t.byte " else ",", c });
        try m.print("\n", .{});
    }
}

/// Only what has one definition in the whole program.
fn isShared(m: *Module, g: *const Global) bool {
    // The key of a package says what the processor of the file has.
    return g.binding == .external and g.what == .function and m.u.funcOf(g.decl).target == none and inline_.leavesOut(m, g) == 0 and inline_.isEligible(m, g);
}

/// Whether `k` changes more registers than any call may here. Calls count as what they may change; where a
/// copy ends up they are looked at again.
fn changesMore(m: *const Module, k: *const whole.Kept) bool {
    const own = lower.clobbers(m.abi);
    const gp = if (m.cpu) |c| c.clobbers.gp else own.gp;
    const sse = if (m.cpu) |c| c.clobbers.sse else own.sse;
    return ((k.gp & ~gp) | (k.sse & ~sse)) != 0;
}

/// Copies of what has no name outside, for `share`.
const Host = struct {
    m: *Module,
    foreign: bool = false,

    pub fn find(h: *Host, sym: u32) ir.Error!?*const whole.Kept {
        const m = h.m;
        const g = inline_.globalOf(m, sym) orelse return null;
        if (g.kept == none or (g.binding != .local and g.binding != .once)) return null;
        const x = m.inl.fns.at(g.kept);
        if (x.kept.body.insts.len == 0 or x.blobs.len != 0 or changesMore(m, &x.kept)) return null;
        if (x.kept.wish != .always and (!m.o.inlining or x.leaves_out != 0)) return null;
        if (m.x86_all.lacks(x.x86) != null) return null;
        return &x.kept;
    }
    pub fn isQuiet(_: *Host, _: u32) bool {
        return false;
    }
    pub fn symbols(h: *Host, _: *const whole.Kept) ir.Error![]const u32 {
        return inline_.numbersOfAll(h.m);
    }
    pub fn took(_: *Host, _: *const whole.Kept) void {}
};

fn share(m: *Module, w: *Writer, g: *const Global, k: *const whole.Kept) Error!void {
    const b = k.body;
    if (!isName(g.link)) return error.Unsupported;
    const insts: u32 = @intCast(2 * b.insts.len + 6000);
    var s: ir.Scratch = .{ .mem = m.mem };
    var f: ir.Func = try .init(&s, .{ .insts = insts, .blocks = insts / 4 + @as(u32, @intCast(b.blocks.len)), .extra = insts + @as(u32, @intCast(b.extra.len)), .slots = insts / 4 + @as(u32, @intCast(b.slots.len)) });
    @memcpy(f.insts[0..b.insts.len], b.insts);
    @memcpy(f.blocks[0..b.blocks.len], b.blocks);
    @memcpy(f.extra[0..b.extra.len], b.extra);
    @memcpy(f.slots[0..b.slots.len], b.slots);
    f.n = @intCast(b.insts.len);
    f.nb = @intCast(b.blocks.len);
    f.ne = @intCast(b.extra.len);
    f.ns = @intCast(b.slots.len);
    f.ptr = .int(m.wordSize());
    f.big = m.u.target.isBig();
    f.strict = m.o.strict_align;
    f.tables = m.knowsTables();
    f.has_call = true;
    var host: Host = .{ .m = m };
    try whole.run(&f, &s, k.id, .{ .small = m.o.small, .growth = 3000 }, &host);
    const n = m.syms.len;
    const table = try s.fill(u32, 2 * @as(usize, n), none);
    for (f.insts[0..f.n]) |*i| {
        // The type of a call by address has a number of this file.
        if (i.op == .call and i.block != none and i.aux == none and m.arch.isWasm()) return error.Unsupported;
        if ((i.op != .call and i.op != .sym) or i.aux == none or i.block == none) continue;
        const is_address = i.op == .sym;
        table[i.aux + if (is_address) n else 0] = try symbolOf(m, w, i.aux, is_address);
        if (is_address) i.aux += n;
    }
    const name = try add(w, (1 << 40) | @as(u64, m.indexOf(g)), .{ .kind = .callee, .name = g.link });
    const mark = w.b.functions.n;
    errdefer w.b.functions.n = mark;
    var cost: u32 = k.cost;
    if (f.n != b.insts.len and k.wish != .always) {
        // It has grown.
        cost = try costOf(&f, &s);
        if (cost > whole.max_cost) return;
    }
    try w.b.function(&s, name, &.{ .body = opt.inliner.body(&f), .cost = cost, .id = 0, .wish = k.wish }, f.ptr, table);
}
/// `whole.cost` of `f` after the passes, which work on a copy.
fn costOf(f: *const ir.Func, s: *ir.Scratch) Error!u32 {
    const mark = s.pos;
    defer s.pos = mark;
    const n = f.n;
    var g: ir.Func = try .init(s, .{ .insts = 2 * n + 4000, .blocks = f.nb + n / 2 + 1000, .extra = 2 * f.ne + n + 4000, .slots = f.ns + 1000 });
    @memcpy(g.insts[0..n], f.insts[0..n]);
    @memcpy(g.blocks[0..f.nb], f.blocks[0..f.nb]);
    @memcpy(g.extra[0..f.ne], f.extra[0..f.ne]);
    @memcpy(g.slots[0..f.ns], f.slots[0..f.ns]);
    g.n = n;
    g.nb = f.nb;
    g.ne = f.ne;
    g.ns = f.ns;
    g.ptr = f.ptr;
    g.big = f.big;
    g.strict = f.strict;
    g.tables = f.tables;
    g.apart = false;
    g.has_call = true;
    try opt.optimize(&g, s, .{ .tables = g.tables });
    return whole.cost(&g);
}

fn isName(x: []const u8) bool {
    if (x.len == 0) return false;
    for (x) |c| if (c < ' ' or c == '"' or c == '\\' or c == 0x7f) return false;
    return true;
}
/// The package's symbol for one of this file.
fn symbolOf(m: *Module, w: *Writer, sym: u32, is_address: bool) Error!u32 {
    const key = 2 * @as(u64, sym) + @intFromBool(is_address);
    if (w.known.get(key)) |x| return x;
    const y = m.syms.at(sym);
    if (y.kind == .blob or !isName(y.link)) return error.Unsupported;
    if (w.constants.get(try m.u.symbols.intern(y.link))) |i| {
        const c = m.pool.at(i);
        if (!is_address or !std.math.isPowerOfTwo(c.alignment) or c.alignment > 4096) return error.Unsupported;
        return add(w, key, .{ .kind = .bytes, .log2_align = @intCast(@ctz(c.alignment)), .name = c.bytes });
    }
    // Labels of this file.
    if (std.mem.startsWith(u8, y.link, ".L") or (m.format == .macho and y.link[0] == 'L')) return error.Unsupported;
    if (globalNamed(m, y.link)) |g| switch (g.binding) {
        .local => return error.Unsupported,
        // This file has it only when something in it is left that names it.
        .once => if (!g.needed or g.thread_local) return error.Unsupported,
        .weak => if (!g.defined or g.thread_local) return error.Unsupported,
        .external => if (g.thread_local or g.alias != null) return error.Unsupported,
    };
    return add(w, key, .{ .kind = if (is_address) .address else .callee, .name = y.link });
}
fn add(w: *Writer, key: u64, x: format.Symbol) Error!u32 {
    if (w.known.get(key)) |n| return n;
    const n = try w.b.symbol(x);
    try w.known.put(key, n);
    return n;
}
