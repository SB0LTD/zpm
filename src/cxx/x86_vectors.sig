//! @zpm/cxx: vectors on an x86: whole registers instead of element by element, the
//! `__builtin_ia32_` functions that <immintrin.h> is made of, `__attribute__((target("...")))`, and
//! those built-in functions for vectors that every processor has under one name. What the
//! instructions are is said in src/opt/x86_lower.sig, which C uses too.
//!
//! What this file has no instructions for gives null, and vectors.sig goes element by element as on
//! other processors. All of it is off when `module.Config.x86` says nothing.

const std = @import("std");
const opt = @import("opt");
const base = @import("base.sig");
const lex = @import("lex.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const features = @import("features.sig");
const parser = @import("parser.sig");
const constant = @import("constant.sig");
const convert_ = @import("convert.sig");
const checks = @import("check.sig");
const exprs = @import("expr.sig");
const module = @import("module.sig");
const lower = @import("lower.sig");
const vectors = @import("vectors.sig");

const ir = opt.ir;
const x86 = opt.x86_lower;
const V = ir.V;
const Ty = ir.Ty;
const none = base.none;
const Error = lower.Error;
const Type = types.Type;
const Tree = unit.Tree;
const Kind = lex.Kind;
const Parser = parser.Parser;
const Lower = lower.Lower;
const Value = lower.Value;
const Ref = lower.Ref;
const Rep = lower.Rep;
const Vector = vectors.Vector;
const Lane = x86.Lane;
const Make = x86.For(Lower, Error);
const at = lower.at;
const i32_rep = lower.i32_rep;

pub const Set = x86.Set;

/// Whether there are registers for vectors, and we know which instructions.
pub fn on(l: *const Lower) bool {
    return isX86(l) and l.m.x86.has(.sse2);
}
fn isX86(l: *const Lower) bool {
    return l.m.arch == .x86_64 or l.m.arch == .x86;
}
fn make(l: *Lower) Make {
    return .{ .l = l, .set = l.m.x86, .long = l.m.arch == .x86_64 };
}
/// The bytes of the largest register.
fn widest(l: *const Lower) u32 {
    return if (l.m.x86.has(.avx)) 32 else 16;
}

/// An error whose text is made of several parts.
fn told(l: *Lower, loc: u32, comptime f: []const u8, args: anytype) Error {
    const text = l.format(f, args) catch |e| return e;
    const kept = l.u.symbols.intern(text) catch |e| return e;
    return l.m.fail(if (loc != 0) loc else l.loc, l.u.text(kept), none);
}

// ---- features ----

/// `__attribute__((target("a,b", "c")))` at the parenthesis: its text, or none on other processors.
pub fn readTarget(p: *Parser) base.Error!base.Sym {
    const u = p.u;
    var buf: [1024]u8 = undefined;
    var len: usize = 0;
    const where = p.loc();
    try p.expect(.l_paren);
    while (!p.at(.r_paren)) {
        if (p.eat(.comma)) {
            if (len == buf.len) return error.NoSpace;
            buf[len] = ',';
            len += 1;
            continue;
        }
        const s = u.text(p.token().sym);
        if (!p.at(.string_lit) or s.len < 2 or s[0] != '"') return p.fail("a string literal is expected here");
        const text = s[1 .. s.len - 1];
        if (text.len > buf.len - len) return error.NoSpace;
        @memcpy(buf[len..][0..text.len], text);
        len += text.len;
        p.next();
    }
    p.next();
    if (u.target.arch != .x86_64 and u.target.arch != .x86) return none;
    var wrong: []const u8 = "";
    if ((Set{}).target(buf[0..len], &wrong) == null) return p.failAt(where, "not supported: target(\"{s}\")", try u.symbols.intern(wrong));
    return u.symbols.intern(buf[0..len]);
}

/// `#pragma clang attribute`: what follows these words in it. Of the attributes only `target` matters.
pub fn region(p: *Parser, text: []const u8) base.Error!void {
    const u = p.u;
    if (u.target.arch.isBpf() and std.mem.indexOf(u8, text, "preserve_access_index") != null)
        return p.fail("relocatable access to fields (CO-RE) is not supported; define BPF_NO_PRESERVE_ACCESS_INDEX to use this kernel's own layout");
    if (u.target.arch != .x86_64 and u.target.arch != .x86) return;
    var rest = std.mem.trim(u8, text, " \t");
    // `NAME.push(...)` ends at `NAME.pop`.
    var name: base.Sym = none;
    if (std.mem.findScalar(u8, rest, '.')) |dot| {
        const word = std.mem.trimEnd(u8, rest[0..dot], " \t");
        if (std.mem.indexOfAny(u8, word, "( \t\"") == null) {
            name = try u.symbols.intern(word);
            rest = std.mem.trimStart(u8, rest[dot + 1 ..], " \t");
        }
    }
    if (std.mem.startsWith(u8, rest, "pop")) {
        var k = p.nregions;
        while (k > 0) {
            k -= 1;
            if (p.regions[k].end != none or p.regions[k].kind != .attribute or p.regions[k].name != name) continue;
            p.regions[k].end = p.pos;
            forget(p);
            return;
        }
        return p.fail("this #pragma clang attribute pop has no push");
    }
    const has = std.mem.indexOf(u8, rest, "target(") orelse std.mem.indexOf(u8, rest, "target__(");
    if (!std.mem.startsWith(u8, rest, "push")) {
        if (has != null) return p.unsupported("this form of #pragma clang attribute is not supported yet");
        return;
    }
    var target = regionOf(p);
    const applies = std.mem.indexOf(u8, rest, "apply_to") orelse rest.len;
    if (has) |at_| if (std.mem.indexOf(u8, rest[applies..], "function") != null) {
        target = try joined(p, target, rest[at_..]);
    };
    try addRegion(p, .attribute, target);
    p.regions[p.nregions - 1].name = name;
}
pub fn addRegion(p: *Parser, kind: parser.Region.Kind_, target: base.Sym) base.Error!void {
    if (p.nregions == p.regions.len) return p.unsupported("there are too many of these pragmas");
    p.regions[p.nregions] = .{ .start = p.pos, .target = target, .kind = kind };
    p.nregions += 1;
}
/// `#pragma GCC target("...")`: for the functions behind it, up to the end of the options around it.
pub fn optionRegion(p: *Parser, text: []const u8) base.Error!void {
    return addRegion(p, .option, try joined(p, regionOf(p), text));
}
/// `#pragma GCC pop_options`
pub fn endOptions(p: *Parser) void {
    var k = p.nregions;
    while (k > 0) {
        k -= 1;
        const r = &p.regions[k];
        if (r.end != none or r.kind == .attribute) continue;
        r.end = p.pos;
        if (r.kind == .push) break;
    }
    forget(p);
}
/// Those that are over and said nothing: libc++ has hundreds.
fn forget(p: *Parser) void {
    while (p.nregions != 0) {
        const r = &p.regions[p.nregions - 1];
        if (r.end == none or r.target != none) return;
        p.nregions -= 1;
    }
}
/// `target`, and the strings in the first parentheses of `rest`: those of `target(` or `__target__(`.
fn joined(p: *Parser, target: base.Sym, rest: []const u8) base.Error!base.Sym {
    const u = p.u;
    var buf: [1024]u8 = undefined;
    var len: usize = 0;
    if (target != none) {
        const outer = u.text(target);
        if (outer.len >= buf.len) return error.NoSpace;
        @memcpy(buf[0..outer.len], outer);
        len = outer.len;
    }
    var i = (std.mem.indexOfScalar(u8, rest, '(') orelse return p.fail("'(' is expected here")) + 1;
    var inside = false;
    while (i < rest.len) : (i += 1) {
        const c = rest[i];
        if (c == '"') {
            if (!inside and len != 0) {
                if (len == buf.len) return error.NoSpace;
                buf[len] = ',';
                len += 1;
            }
            inside = !inside;
        } else if (inside) {
            if (len == buf.len) return error.NoSpace;
            buf[len] = c;
            len += 1;
        } else if (c == ')') break;
    }
    var wrong: []const u8 = "";
    if ((Set{}).target(buf[0..len], &wrong) == null) return p.failAt(p.loc(), "not supported: target(\"{s}\")", try u.symbols.intern(wrong));
    return u.symbols.intern(buf[0..len]);
}
/// What the pragmas around the token at hand say, or none.
pub fn regionOf(p: *const Parser) base.Sym {
    var k = p.nregions;
    while (k > 0) {
        k -= 1;
        const r = &p.regions[k];
        if (r.start <= p.pos and p.pos < r.end) return r.target;
    }
    return none;
}

/// What the function `d` may use, if it says so itself.
pub fn setOf(m: *const module.Module, d: u32) Error!?Set {
    if (m.arch != .x86_64 and m.arch != .x86) return null;
    const text = m.u.funcOf(d).target;
    if (text == none) return null;
    var wrong: []const u8 = "";
    return m.x86_all.target(m.u.text(text), &wrong) orelse return error.Unsupported;
}

/// The function `f`, called at `loc`: one that has to be put in place must not need more than the
/// function around it has.
pub fn checkCall(l: *Lower, loc: u32, f: u32) Error!void {
    if (!l.u.decl(f).flags.always_inline) return;
    const s = try setOf(l.m, f) orelse return;
    var missing = l.m.x86.lacks(s) orelse return;
    // One that the function names itself, where there is one.
    var it = std.mem.splitScalar(u8, l.u.text(l.u.funcOf(f).target), ',');
    while (it.next()) |x| {
        const y = Set.named(std.mem.trim(u8, x, " \t")) orelse continue;
        if (l.m.x86.has(y)) continue;
        missing = y;
        break;
    }
    var buf: [96]u8 = undefined;
    const name = x86.spelled(@tagName(missing), &buf);
    return told(l, loc, "always_inline function '{s}' requires target feature '{s}', but would be inlined into function '{s}' that is compiled without support for '{s}'", .{ l.u.text(l.u.decl(f).name), name, l.g.name, name });
}

/// At the end of a function that has AVX where the others have not: their instructions would wait
/// for the upper halves of its registers.
pub fn leave(l: *Lower) Error!void {
    if (!isX86(l) or !l.m.x86.has(.avx) or l.m.x86_all.has(.avx)) return;
    // Its code may end up inside of a function that still has something there.
    if (l.g.decl != none and l.u.decl(l.g.decl).kind == .function and l.u.decl(l.g.decl).flags.always_inline) return;
    for (l.ret.slice()) |p| if (p.size > 16) return;
    // vzeroupper
    _ = try l.blob("\t.byte 0xc5, 0xf8, 0x77\n", &.{}, .{});
}

// ---- moving ----

/// The size of the largest vector in an object of this type, which is copied in such pieces.
fn grain(l: *Lower, ty: Type, depth: u32) Error!?u32 {
    if (depth > 8) return null;
    const u = l.u;
    const t = &u.types;
    switch (t.kind(ty)) {
        .vector => {
            const size = try l.sizeOf(ty);
            if (size >= 16) return @intCast(@min(size, 64));
            return if (depth == 0 and x86.whole(@intCast(size)) != null) @intCast(size) else null;
        },
        .array => return grain(l, t.node(ty).a, depth + 1),
        .record => {
            const c = u.classType(ty) orelse return null;
            _ = try l.measure(ty);
            var most: ?u32 = null;
            for (0..u.basesOf(c).len) |k| {
                const n = try grain(l, u.basesOf(c)[k].ty, depth + 1) orelse continue;
                most = @max(most orelse 0, n);
            }
            for (0..u.fieldsOf(c).len) |k| {
                const d = u.fieldsOf(c)[k];
                if (u.fieldOf(d).is_bits or t.isRef(u.decl(d).ty)) continue;
                const n = try grain(l, u.decl(d).ty, depth + 1) orelse continue;
                most = @max(most orelse 0, n);
            }
            return most;
        },
        else => return null,
    }
}
fn piece(left: u64, most: u32) Ty {
    if (left >= 32 and most >= 32) return .v4i64;
    if (left >= 16) return .v2i64;
    if (left >= 8) return .f64;
    if (left >= 4) return .f32;
    return if (left >= 2) .i16 else .i8;
}
/// Copies an object of type `ty`, of which `size` bytes count. False: `Lower.copy` is as good.
pub fn copy(l: *Lower, ty: Type, to: Ref, from: Ref, size: u64, vol: bool) Error!bool {
    if (!on(l) or l.m.o.strict_align or size > 128) return false;
    const most = @min(try grain(l, ty, 0) orelse return false, widest(l));
    var vals: [16]struct { ty: Ty, off: i64, v: V } = undefined;
    var k: usize = 0;
    var off: u64 = 0;
    while (off < size) : (k += 1) {
        if (k == vals.len) return false;
        const part = piece(size - off, most);
        vals[k] = .{ .ty = part, .off = @intCast(off), .v = try l.load(part, at(from, @intCast(off)), false) };
        off += part.size();
    }
    for (vals[0..k]) |x| try l.store(x.ty, at(to, x.off), x.v, vol);
    return true;
}
/// A vector of 0. False: `Lower.clear` is as good.
pub fn clear(l: *Lower, ty: Type, to: Ref) Error!bool {
    if (!on(l) or l.m.o.strict_align) return false;
    const size = try l.sizeOf(ty);
    if (size > 128) return false;
    const most = @min(try grain(l, ty, 0) orelse return false, widest(l));
    var off: u64 = 0;
    while (off < size) {
        const part = piece(size - off, most);
        try l.store(part, at(to, @intCast(off)), try l.con(part, 0), false);
        off += part.size();
    }
    return true;
}

/// The vector at `r` as one value.
fn value(l: *Lower, r: Ref, bytes: u32) Error!?V {
    const ty = x86.whole(bytes) orelse return null;
    if (bytes > widest(l)) return null;
    return try l.load(ty, r, false);
}
fn put(l: *Lower, v: V) Error!Value {
    const ty = l.f.typeOf(v);
    const t = try l.temp(ty.size(), 16);
    try l.store(ty, t, v, false);
    return .{ .at = t };
}

// ---- operators ----

fn laneOf(rep: Rep, size: u64) ?Lane {
    return switch (rep) {
        .int => |i| if (i.bits == i.ty.bits() and size == i.ty.size()) .{ .size = @intCast(size), .signed = i.signed } else null,
        .flt => |t| .{ .size = @intCast(t.size()), .kind = .flt },
        .half => .{ .size = 2, .kind = .half },
        else => null,
    };
}
/// `step`: how many bytes are worked on at once, of vectors that are larger than a register.
const Way = struct { e: Lane, n: u32, size: u32, step: u32 };
fn wayOf(l: *Lower, v: *const Vector) Error!?Way {
    if (!on(l) or v.bits or l.u.types.kind(v.of) == .bf16) return null;
    const e = laneOf(l.repOf(v.of), @intCast(v.size)) orelse return null;
    const size = try l.sizeOf(v.ty);
    // Three elements in the room of four.
    if (size > 256 or size != @as(u64, v.n) * e.size) return null;
    const step: u32 = if (size <= 16)
        (if (x86.whole(@intCast(size)) != null) @intCast(size) else return null)
    else if (size % 32 == 0) widest(l) else if (size % 16 == 0) 16 else return null;
    return .{ .e = e, .n = v.n, .size = @intCast(size), .step = step };
}

fn binaryOf(k: Kind) ?x86.Binary {
    return switch (k) {
        .plus => .add,
        .minus => .sub,
        .star => .mul,
        .slash => .div,
        .amp => .@"and",
        .pipe => .@"or",
        .caret => .xor,
        .less_less => .shl,
        .greater_greater => .shr,
        .equal_equal => .eq,
        .bang_equal => .ne,
        .less => .lt,
        .less_equal => .le,
        .greater => .gt,
        .greater_equal => .ge,
        else => null,
    };
}
/// `v`: the type of the operands. The elements of what a comparison gives have the same size.
pub fn binary(l: *Lower, k: Kind, x: Ref, y: Ref, v: *const Vector) Error!?Value {
    const o = binaryOf(k) orelse return null;
    const w = try wayOf(l, v) orelse return null;
    var m = make(l);
    const t = try l.temp(w.size, 16);
    var off: u32 = 0;
    while (off < w.size) : (off += w.step) {
        const a = try l.load(x86.whole(w.step).?, at(x, off), false);
        const b = try l.load(x86.whole(w.step).?, at(y, off), false);
        const r = try m.binary(o, a, b, w.e, w.step) orelse return null;
        try l.store(l.f.typeOf(r), at(t, off), r, false);
    }
    return .{ .at = t };
}
/// `x << n` and `x >> n` with one number for all elements; null if `count` is none.
pub fn shift(l: *Lower, k: Kind, x: Ref, ty: Type, count0: u32) Error!?Value {
    if (k != .less_less and k != .greater_greater) return null;
    const u = l.u;
    const v = try vectors.vectorOf(l, ty);
    const w = try wayOf(l, &v) orelse return null;
    if (w.e.kind != .int or w.e.size == 1 or (w.step == 32 and !l.m.x86.has(.avx2))) return null;
    if (k == .greater_greater and w.e.signed and w.e.size == 8) return null;
    var e = count0;
    while (u.tree(e).op == .paren) e = u.tree(e).a;
    const c = u.tree(e).*;
    if (c.op != .cast or c.category != .prvalue or @as(unit.CastKind, @fromBackingInt(c.sub)) != .implicit) return null;
    const from = u.tree(c.a).ty;
    if (u.types.kind(c.ty) != .vector or !u.types.isInteger(from)) return null;
    const n = try l.toInt(try l.expr(c.a), l.repOf(from), i32_rep.int);
    var m = make(l);
    const t = try l.temp(w.size, 16);
    var off: u32 = 0;
    while (off < w.size) : (off += w.step) {
        const a = try l.load(x86.whole(w.step).?, at(x, off), false);
        const r = try m.shift(if (k == .less_less) .shl else .shr, a, n, w.e, w.step) orelse return error.Unsupported;
        try l.store(l.f.typeOf(r), at(t, off), r, false);
    }
    return .{ .at = t };
}
/// `-x`, `~x` and `!x`.
pub fn unary(l: *Lower, k: Kind, x: Ref, v: *const Vector) Error!?Value {
    const w = try wayOf(l, v) orelse return null;
    var m = make(l);
    const t = try l.temp(w.size, 16);
    var off: u32 = 0;
    while (off < w.size) : (off += w.step) {
        const ty = x86.whole(w.step).?;
        const a = try l.load(ty, at(x, off), false);
        const r = switch (k) {
            .minus => try m.unary(.neg, a, w.e, w.step),
            .tilde => try m.unary(.not, a, w.e, w.step),
            .bang => try m.binary(.eq, a, try l.con(ty, 0), w.e, w.step),
            else => null,
        } orelse return null;
        try l.store(l.f.typeOf(r), at(t, off), r, false);
    }
    return .{ .at = t };
}
/// The number `n` in every element.
pub fn splat(l: *Lower, n: Value, v: *const Vector) Error!?Value {
    if (n != .v) return null;
    const w = try wayOf(l, v) orelse return null;
    var m = make(l);
    const all = try m.splat(n.v, w.e, @max(16, w.step));
    const r = if (w.step < 16) try m.low(all, w.step) else all;
    const t = try l.temp(w.size, 16);
    var off: u32 = 0;
    while (off < w.size) : (off += w.step) try l.store(l.f.typeOf(r), at(t, off), r, false);
    return .{ .at = t };
}
/// Every element as one of another type.
pub fn convert(l: *Lower, x: Ref, from: *const Vector, to: *const Vector) Error!?Value {
    const a = try wayOf(l, from) orelse return null;
    const b = try wayOf(l, to) orelse return null;
    if (b.size > widest(l)) return null;
    var m = make(l);
    const v = try value(l, x, a.size) orelse return null;
    return try put(l, try m.convert(v, a.n, a.e, b.e) orelse return null);
}
/// `idx`: which elements of the two; -1: any.
pub fn shuffle(l: *Lower, x: Ref, y: Ref, from: *const Vector, to: *const Vector, idx: []const i32) Error!?Value {
    const a = try wayOf(l, from) orelse return null;
    const b = try wayOf(l, to) orelse return null;
    if (a.size > widest(l) or b.size > widest(l) or idx.len != b.n) return null;
    var m = make(l);
    const v = try value(l, x, a.size) orelse return null;
    const w = try value(l, y, a.size) orelse return null;
    return try put(l, try m.shuffle(v, w, a.size, idx, a.e) orelse return null);
}
/// A vector from the trees of its first elements; the others are 0. Null: one by one.
pub fn construct(l: *Lower, v: *const Vector, items: []const u32) Error!?Value {
    const w = try wayOf(l, v) orelse return null;
    if (w.n > 64 or items.len > w.n) return null;
    var list: [64]V = undefined;
    const zero = try l.con(w.e.ty(), 0);
    for (items, list[0..items.len]) |i, *o| {
        const x = try l.expr(i);
        if (x != .v or l.f.typeOf(x.v) != w.e.ty()) return error.Unsupported;
        o.* = x.v;
    }
    const per = @max(16, w.step) / w.e.size;
    const whole = std.mem.alignForward(usize, w.n, per);
    if (whole > list.len) return error.Unsupported;
    for (list[items.len..whole]) |*x| x.* = zero;
    var m = make(l);
    const t = try l.temp(w.size, 16);
    var k: usize = 0;
    while (k < whole) : (k += per) {
        var r = try m.construct(list[k..][0..per], w.e);
        if (w.step < 16) r = try m.low(r, w.step);
        try l.store(l.f.typeOf(r), at(t, @intCast(k * w.e.size)), r, false);
    }
    return .{ .at = t };
}
/// `what`: the name behind `__builtin_reduce_`.
pub fn reduce(l: *Lower, what: []const u8, x: Ref, v: *const Vector) Error!?Value {
    const w = try wayOf(l, v) orelse return null;
    if (w.e.kind != .int or w.size < 16) return null;
    var m = make(l);
    // Whole registers first, then what is in one.
    var r = try l.load(x86.whole(w.step).?, x, false);
    var off: u32 = w.step;
    while (off < w.size) : (off += w.step) {
        r = try m.elementwise(what, &.{ r, try l.load(x86.whole(w.step).?, at(x, off), false) }, w.e, w.step) orelse return null;
    }
    return .{ .v = try m.reduce(what, r, w.e, w.step) orelse return null };
}

// ---- built-in functions: checks ----

/// The type that a signature of x86_builtins.sig speaks of.
fn typeOf(p: *Parser, s: x86.Type) base.Error!Type {
    const t = &p.u.types;
    var ty: Type = switch (s.kind) {
        .void => .basic(.void),
        .flt => .basic(if (s.size == 4) .float else .double),
        .half => .basic(.float16),
        .bf => .basic(.bf16),
        .int => switch (s.size) {
            0 => if (s.long) Type.basic(if (s.signed) .long else .ulong) else try checks.sizeType(p),
            1 => .basic(if (s.char) .char else if (s.signed) .schar else .uchar),
            2 => .basic(if (s.signed) .short else .ushort),
            4 => .basic(if (s.signed) .int else .uint),
            else => .basic(if (s.signed) .llong else .ullong),
        },
    };
    if (s.lanes != 0) ty = try t.vector(ty, s.lanes, false);
    if (s.ptr) ty = try t.pointer(if (s.to_const) try t.withCv(ty, true, false) else ty);
    return ty;
}

/// The settled call of a built-in function that this file knows, or null.
pub fn call(p: *Parser, x: *const Tree, name: base.Sym, args: []const u32) base.Error!?Tree {
    const u = p.u;
    const text = std.mem.cutPrefix(u8, u.text(name), "__builtin_") orelse return null;
    const here = u.target.arch == .x86_64 or u.target.arch == .x86;
    if (std.mem.cutPrefix(u8, text, "ia32_")) |n| {
        if (!here) return null;
        const b = x86.find(n) orelse return null;
        var out: [10]u32 = undefined;
        var sig: x86.Sig = .{ .text = b.sig };
        const result = try typeOf(p, sig.next() orelse return null);
        var k: usize = 0;
        while (sig.next()) |s| : (k += 1) {
            if (k >= args.len or k == out.len) return p.failAt(x.loc, "'{s}' has another number of arguments", name);
            out[k] = try checks.convert(p, args[k], try typeOf(p, s));
            if (s.constant) _ = try constant.integer(p, out[k]);
        }
        if (k != args.len) return p.failAt(x.loc, "'{s}' has another number of arguments", name);
        const y = try checks.builtinCall(p, x, .ia32_function, out[0..k], result);
        u.tree(y.a).b = name;
        return y;
    }
    return general(p, x, name, text, args, here);
}

/// Those that are not for one processor. `text`: the name without `__builtin_`.
fn general(p: *Parser, x: *const Tree, name: base.Sym, text: []const u8, args: []const u32, here: bool) base.Error!?Tree {
    const u = p.u;
    const t = &u.types;
    const eql = std.mem.eql;
    var out: [3]u32 = undefined;
    const n = args.len;
    var result: Type = .basic(.void);
    if (features.elementwiseArguments(text)) |want| {
        // Others go there one by one, as elements.sig has it.
        if (!here) return null;
        if (args.len != want and !(want == 2 and args.len == 1 and std.mem.endsWith(u8, text, "zg"))) return p.failAt(x.loc, "'{s}' has another number of arguments", name);
        for (args, out[0..args.len]) |a, *o| o.* = try convert_.rvalue(p, a);
        const ty = u.tree(out[0]).ty.bare();
        const is_vector = t.kind(ty) == .vector;
        const of = if (is_vector) t.node(ty).a else ty;
        if (!t.isArithmetic(of) or t.kind(of) == .bool) return p.failAt(x.loc, "'{s}' takes numbers and vectors of numbers", name);
        for (out[1..args.len]) |a| if (!u.tree(a).ty.sameBare(ty)) return p.failAt(x.loc, "the arguments of '{s}' have several types", name);
        // Single numbers have code, and values in constants, without this file.
        // So have types that fill no lane of a register.
        const has_lane = switch (t.kind(of)) {
            .float, .double => true,
            else => t.isInteger(of) and t.kind(of) != .bitint and (t.scalarSize(of) orelse return null).size <= 8,
        };
        if ((!has_lane or (!is_vector and !eql(u8, text, "elementwise_fma"))) and features.elementwise(u.text(name)) != null) return null;
        result = ty;
    } else if (eql(u8, text, "nondeterministic_value")) {
        if (n != 1) return p.failAt(x.loc, "'{s}' has another number of arguments", name);
        out[0] = args[0];
        result = u.tree(args[0]).ty.bare();
        if (t.kind(result) != .vector and !t.isArithmetic(result)) return p.failAt(x.loc, "'{s}' takes numbers and vectors of numbers", name);
    } else if (eql(u8, text, "nontemporal_load")) {
        if (n != 1) return p.failAt(x.loc, "'{s}' has another number of arguments", name);
        out[0] = try convert_.rvalue(p, args[0]);
        result = try pointee(p, out[0], name, x.loc);
    } else if (eql(u8, text, "nontemporal_store")) {
        if (n != 2) return p.failAt(x.loc, "'{s}' has another number of arguments", name);
        out[1] = try convert_.rvalue(p, args[1]);
        out[0] = try checks.convert(p, args[0], try pointee(p, out[1], name, x.loc));
    } else if (!here) {
        return null;
    } else if (eql(u8, text, "readcyclecounter") or eql(u8, text, "cpu_init")) {
        if (n != 0) return p.failAt(x.loc, "'{s}' has another number of arguments", name);
        result = .basic(if (text[0] == 'r') .ullong else .int);
    } else if (eql(u8, text, "cpu_supports") or eql(u8, text, "cpu_is")) {
        if (n != 1) return p.failAt(x.loc, "'{s}' has another number of arguments", name);
        var e = args[0];
        while (u.tree(e).op == .paren) e = u.tree(e).a;
        const s = u.tree(e).*;
        if (s.op != .string) return p.failAt(x.loc, "'{s}' takes a string literal", name);
        const word = u.strings.items[s.a..][0..s.b];
        const what = try u.symbols.intern(word);
        const k: u32 = if (text[4] == 's')
            x86.cpuBit(u.text(what)) orelse return p.failAt(x.loc, "invalid cpu feature string for builtin: \"{s}\"", what)
        else if (eql(u8, u.text(what), "intel")) 1 else if (eql(u8, u.text(what), "amd")) 2 else return p.failAt(x.loc, "not supported yet: __builtin_cpu_is with another name than \"intel\" or \"amd\", as here \"{s}\"", what);
        result = .basic(.int);
        out[0] = try exprs.integer(p, x.loc, k, result);
    } else return null;
    const y = try checks.builtinCall(p, x, .general_function, out[0..n], result);
    u.tree(y.a).b = name;
    return y;
}
fn pointee(p: *Parser, e: u32, name: base.Sym, loc: u32) base.Error!Type {
    const t = &p.u.types;
    const ty = p.u.tree(e).ty;
    if (t.kind(ty) == .pointer) {
        const of = t.pointee(ty).bare();
        if (t.kind(of) == .vector or t.isArithmetic(of)) return of;
    }
    return p.failAt(loc, "'{s}' takes a pointer to a number or vector", name);
}

// ---- built-in functions: code ----

/// `x` is the call `i` of a `__builtin_ia32_` function.
pub fn builtin(l: *Lower, i: u32, x: *const Tree) Error!Value {
    const name = l.u.text(l.u.tree(x.a).b);
    return run(l, i, x, x86.find(name["__builtin_ia32_".len..]) orelse return error.Unsupported);
}
/// `_mm_pause` and the like, which the headers only declare: `x` is the call `i` of the function `f`.
pub fn library(l: *Lower, i: u32, x: *const Tree, f: u32) Error!?Value {
    if (!on(l)) return null;
    const d = l.u.decl(f);
    if (!d.flags.c_linkage or d.flags.defined) return null;
    const b = x86.library(l.u.text(d.name)) orelse return null;
    const g = l.u.funcOf(f);
    if (g.body != none or !g.body_tokens.empty()) return null;
    return try run(l, i, x, b);
}
fn run(l: *Lower, i: u32, x: *const Tree, b: *const x86.Builtin) Error!Value {
    if (!on(l)) return l.no(i, "this built-in function needs to know what the processor has");
    if (!x86.allows(l.m.x86, b.needs)) {
        var buf: [96]u8 = undefined;
        return told(l, x.loc, "'__builtin_ia32_{s}' needs target feature {s}", .{ b.name, x86.spelled(b.needs, &buf) });
    }
    const args = l.u.list(x.b);
    var list: [10]V = undefined;
    var known: [10]?i64 = undefined;
    if (args.len > list.len) return error.Unsupported;
    var sig: x86.Sig = .{ .text = b.sig };
    const ret = sig.next() orelse return error.Unsupported;
    for (args, 0..) |a, k| {
        const t = sig.next() orelse return error.Unsupported;
        const v = try l.expr(a);
        known[k] = null;
        list[k] = if (t.lanes != 0 and !t.ptr) blk: {
            if (v != .at) return error.Unsupported;
            break :blk try value(l, v.at, t.bytes()) orelse return told(l, x.loc, "not supported yet: vectors of {d} bytes in '__builtin_ia32_{s}'", .{ t.bytes(), b.name });
        } else if (v == .v) v.v else return error.Unsupported;
        if (v == .v and t.kind == .int and !t.ptr) if (try l.m.tryValue(a)) |c| if (c == .int) {
            known[k] = @truncate(c.int);
        };
    }
    if (x.loc != 0) l.loc = x.loc;
    var m = make(l);
    const r = m.builtin(b, list[0..args.len], known[0..args.len]) catch |e| switch (e) {
        error.Unsupported => return told(l, x.loc, "not supported yet: {s} ('__builtin_ia32_{s}')", .{ m.why orelse "this built-in function", b.name }),
        else => |other| return other,
    };
    if (ret.kind == .void) return .none;
    if (r == none) return error.Unsupported;
    if (ret.lanes != 0) return put(l, r);
    if (ret.kind != .int) return .{ .v = r };
    const ty = l.f.typeOf(r);
    return l.convert(.{ .v = r }, .{ .int = .{ .ty = ty, .bits = @intCast(ty.bits()), .signed = ret.signed } }, l.repOf(x.ty));
}

/// `x` is the call `i` of a function that `general` let pass.
pub fn generalCode(l: *Lower, i: u32, x: *const Tree) Error!Value {
    const u = l.u;
    const eql = std.mem.eql;
    const args = u.list(x.b);
    const name = u.text(u.tree(x.a).b)["__builtin_".len..];
    if (std.mem.cutPrefix(u8, name, "elementwise_")) |what| return elementwise(l, i, args, x.ty, what);
    if (eql(u8, name, "nondeterministic_value")) {
        // Any value will do.
        const rep = l.repOf(x.ty);
        if (!rep.isMem()) return l.convert(.{ .v = try l.con(.i32, 0) }, i32_rep, rep);
        const t = try l.tempFor(x.ty);
        if (!try clear(l, x.ty, t)) try l.clear(t, try l.sizeOf(x.ty));
        return .{ .at = t };
    }
    if (eql(u8, name, "nontemporal_load")) {
        const v = try l.read(x.ty, .{ .p = (try l.expr(args[0])).v });
        if (v != .at) return v;
        const t = try l.tempFor(x.ty);
        try l.write(x.ty, t, v);
        return .{ .at = t };
    }
    if (eql(u8, name, "nontemporal_store")) {
        const v = try l.expr(args[0]);
        const ty = u.tree(args[0]).ty.bare();
        const to: Ref = .{ .p = (try l.expr(args[1])).v };
        if (on(l)) {
            var m = make(l);
            if (v == .at) {
                const size = try l.sizeOf(ty);
                if (size >= 16 and size <= 64 and size % 16 == 0) {
                    const step: u32 = if (size % widest(l) == 0) widest(l) else 16;
                    var off: u32 = 0;
                    while (off < size) : (off += step) _ = try m.stream(try l.addr(at(to, off)), try l.load(x86.whole(step).?, at(v.at, off), false));
                    return .none;
                }
            } else if (v == .v) {
                const t = l.f.typeOf(v.v);
                if (t == .i32 or (t == .i64 and m.long)) {
                    _ = try m.builtin(x86.find(if (t == .i32) "movnti" else "movnti64") orelse return error.Unsupported, &.{ to.p, v.v }, &.{ null, null });
                    return .none;
                }
            }
        }
        // Only a hint how to write.
        try l.write(ty, to, v);
        return .none;
    }
    if (eql(u8, name, "readcyclecounter")) return run(l, i, x, x86.find("rdtsc") orelse return error.Unsupported);
    if (!isX86(l)) return error.Unsupported;
    // Nobody has to ask before: it answers at once the second time.
    const first = try l.callNamed("__cpu_indicator_init", i32_rep, &.{}, &.{});
    if (eql(u8, name, "cpu_init")) return first;
    const is = eql(u8, name, "cpu_is");
    const c = try l.m.tryValue(args[0]) orelse return error.Unsupported;
    if (c != .int or c.int < 0 or c.int > 127) return error.Unsupported;
    const bit: u32 = @intCast(c.int);
    const more = !is and bit >= 32;
    const off: i64 = if (is) 0 else if (more) 4 * (@as(i64, bit / 32) - 1) else 12;
    const link = try l.m.linkName(if (more) "__cpu_features2" else "__cpu_model");
    const sym = try l.m.symNamed(link, l.m.format == .elf and (l.m.o.pic or l.m.o.pie));
    const v = try l.load(.i32, .{ .p = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = sym }), .off = off }, false);
    if (is) return .{ .v = try l.conv(.zext, .i32, .i8, try l.cmpc(.eq, .i32, v, bit)) };
    return .{ .v = try l.binc(.@"and", .i32, if (bit % 32 == 0) v else try l.binc(.shr, .i32, v, bit % 32), 1) };
}

/// `-x`: x.
fn negated(l: *const Lower, i: u32) ?u32 {
    const u = l.u;
    var e = i;
    while (true) {
        const x = u.tree(e);
        switch (x.op) {
            .paren => e = x.a,
            .cast => if (x.category == .prvalue and u.tree(x.a).category == .prvalue and u.tree(x.a).ty.sameBare(x.ty)) {
                e = x.a;
            } else return null,
            .unary => return if (x.sub == @backingInt(Kind.minus)) x.a else null,
            else => return null,
        }
    }
}
fn elementwise(l: *Lower, i: u32, args: []const u32, ty: Type, what: []const u8) Error!Value {
    const no = "this built-in function is not supported yet for this type";
    if (args.len == 0 or args.len > 3) return error.Unsupported;
    const fused = std.mem.eql(u8, what, "fma") and args.len == 3 and on(l) and l.m.x86.has(.fma);
    var minus: [3]bool = @splat(false);
    var x: [3]Value = undefined;
    for (args, 0..) |a, k| {
        const inner = if (fused) negated(l, a) else null;
        minus[k] = inner != null;
        x[k] = try l.expr(inner orelse a);
    }
    var m = make(l);
    var v: [3]V = undefined;
    if (l.u.types.kind(ty) != .vector) {
        // A number.
        const e = laneOf(l.repOf(ty), try l.sizeOf(ty)) orelse return l.no(i, no);
        for (v[0..args.len], x[0..args.len]) |*a, b| a.* = b.v;
        const r = if (fused) try m.fma(v[0], v[1], v[2], minus[0] != minus[1], minus[2], e, e.size) else try one(l, &m, what, v[0..args.len], e);
        return .{ .v = r orelse return l.no(i, no) };
    }
    const c = try vectors.vectorOf(l, ty);
    const e = laneOf(l.repOf(c.of), @intCast(c.size)) orelse return l.no(i, no);
    const t = try l.tempFor(ty);
    if (try wayOf(l, &c)) |w| {
        var off: u32 = 0;
        const done = while (off < w.size) : (off += w.step) {
            for (v[0..args.len], x[0..args.len]) |*a, b| a.* = try l.load(x86.whole(w.step).?, at(b.at, off), false);
            const r = (if (fused) try m.fma(v[0], v[1], v[2], minus[0] != minus[1], minus[2], e, w.step) else try m.elementwise(what, v[0..args.len], e, w.step)) orelse break false;
            try l.store(l.f.typeOf(r), at(t, off), r, false);
        } else true;
        if (done) return .{ .at = t };
    }
    for (0..c.n) |k| {
        const off = @as(i64, @intCast(k)) * c.size;
        for (v[0..args.len], x[0..args.len], minus[0..args.len]) |*a, b, neg| {
            a.* = try l.load(e.ty(), at(b.at, off), false);
            if (neg) a.* = (try l.negate(l.repOf(c.of), .{ .v = a.* })).v;
        }
        try l.store(e.ty(), at(t, off), try one(l, &m, what, v[0..args.len], e) orelse return l.no(i, no), false);
    }
    return .{ .at = t };
}
/// One element; what the processor has no instruction for is a function of the library.
fn one(l: *Lower, m: *Make, what: []const u8, v: []const V, e: Lane) Error!?V {
    if (try m.scalar(what, v, e)) |r| return r;
    if (e.kind != .flt or v.len > 3) return null;
    const max = std.mem.startsWith(u8, what, "max");
    if (v.len == 2 and (max or std.mem.startsWith(u8, what, "min"))) {
        // As fmax and fmin have it, one that is no number loses.
        const t = e.ty();
        const wins = try l.cmp(if (max) .ugt else .ult, t, v[0], v[1]);
        const lost = try l.cmp(.ne, t, v[1], v[1]);
        return try l.sel(t, try l.bin(.@"or", .i8, wins, lost), v[0], v[1]);
    }
    const names = [_][2][]const u8{
        .{ "abs", "fabs" },
    };
    var name = what;
    for (names) |n| if (std.mem.eql(u8, n[0], what)) {
        name = n[1];
    };
    for ([_][]const u8{ "add_sat", "sub_sat", "popcount", "clzg", "ctzg", "fshl", "fshr" }) |n| if (std.mem.eql(u8, n, what)) return null;
    var x: [3]Value = undefined;
    for (x[0..v.len], v) |*a, b| a.* = .{ .v = b };
    const reps: [3]Rep = @splat(.{ .flt = e.ty() });
    return (try l.callNamed(if (e.size == 4) try l.format("{s}f", .{name}) else name, reps[0], x[0..v.len], reps[0..v.len])).v;
}

// ---- tests ----

test "how features are called in errors" {
    var buf: [96]u8 = undefined;
    try std.testing.expectEqualStrings("sse4.2", x86.spelled(@tagName(x86.Feature.sse4_2), &buf));
    try std.testing.expectEqualStrings("avx512vl,amx-tile", x86.spelled("avx512vl,amx_tile", &buf));
}
