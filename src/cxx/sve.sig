//! @zpm/cxx: values in the scalable registers of ARM64 (SVE), whose size the machine decides: `svint8_t`,
//! `svbool_t`, `svfloat32x4_t`.
//!
//! The optimizer does not know such registers. A value is always in memory: a slot with room for the largest
//! registers there may be, 256 bytes each, of which only as many are used as the machine has. A predicate
//! has an eighth of that. Each function of `arm_sve.h` is a declaration whose assembly label is a recipe,
//! as in recipes.sig: it becomes one text with the loads, the instructions and the stores.
//!
//! The recipe is `sig:~`, then what is said of arguments that have to be constants (`2:1-32,3:0-270%90`)
//! and a `|`, then instructions with `;` between them. In those `%2` is the number of the register that
//! argument 2 is in, or its value if it has to be a constant, `%r` that of the result, `%2+1` one more and
//! `%2*4` four times that. The program writes the letter: `z%0.s`, `p%1/m`, `[x%2]`, `#%3`.
//! Arguments: z0 to z7, p0 to p3 and then p8 to p11, pn8 to pn11, x9 to x15 and x0 to x7. Results: z24 to z27, p4 to p7, pn12,
//! x8. For the instructions themselves: z28 to z31, p13 to p15, x16 and x17.
//!
//! Calls. The procedure call standard has such values in z0 to z7 and p0 to p3, and has the function keep
//! z8 to z23 and p4 to p15. A function of this file is made twice: its code is under the name `f.sve`, gets
//! in x9 the address of a list with the addresses of these values (the first one is that of the result) and
//! can be copied into its callers like any other; `f` itself only saves the registers, puts the arguments
//! into memory and calls it (`writeEntry`). The same entry has `aarch64_vector_pcs`, which keeps v8 to v23.
//!
//! With -msve-vector-bits, `arm_sve_vector_bits` gives a type a size: it is then a vector of GCC that travels
//! like these.
//!
//! Not done, with an error at its place: more than eight registers of a tuple as arguments, functions with
//! `...`, constructors, results of three or four floats together with such arguments, COFF.

const std = @import("std");
const opt = @import("opt");
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const module = @import("module.sig");
const lower = @import("lower.sig");
const layout = @import("layout.sig");
const recipes = @import("recipes.sig");
const registers = @import("registers.sig");
const gen_expr = @import("gen_expr.sig");
const Special = @import("special.sig").Special;
const Element = @import("special.sig").Element;
const Parser = @import("parser.sig").Parser;

const none = base.none;
const Error = lower.Error;
const Type = types.Type;
const Lower = lower.Lower;
const Module = module.Module;
const Global = module.Global;
const Ref = lower.Ref;
const Value = lower.Value;
const Loc = opt.ir.Loc;
const V = opt.ir.V;

/// Bytes of the largest register there may be.
const most = 256;

/// `ty` as such a type; null: it is another one.
pub fn of(t: *const types.Types, ty: Type) ?Special {
    if (t.kind(ty) != .special) return null;
    const s: Special = .of(t.node(ty).b);
    return if (s.family == .sve) s else null;
}
/// The same for a type that `arm_sve_vector_bits` gave a size: a vector as those of GCC, whose bytes are
/// what the registers hold, since they have this size then.
pub fn ofFixed(t: *const types.Types, n: types.Node) ?Special {
    if (n.kind != .vector) return null;
    const k: types.Types.Neon = @fromBackingInt(n.hi);
    if (k == .predicate) return .{ .family = .sve, .element = .bool };
    if (k != .scalable) return null;
    const size = t.scalarSize(n.a).?.size;
    const e: Element = switch (t.kind(n.a)) {
        .bf16 => .bfloat16,
        .fp16, .float16 => .float16,
        .float => .float32,
        .double => .float64,
        else => switch (size) {
            1 => if (t.isSigned(n.a)) .int8 else .uint8,
            2 => if (t.isSigned(n.a)) .int16 else .uint16,
            4 => if (t.isSigned(n.a)) .int32 else .uint32,
            else => if (t.isSigned(n.a)) .int64 else .uint64,
        },
    };
    return .{ .family = .sve, .element = e };
}
/// What travels in the scalable registers: both kinds.
pub fn passed(t: *const types.Types, ty: Type) ?Special {
    return of(t, ty) orelse ofFixed(t, t.node(ty).*);
}
/// `ty` with a size of `bits`.
pub fn fixed(p: *Parser, ty: Type, bits: u32, where: u32) base.Error!Type {
    const t = &p.u.types;
    const s = of(t, ty) orelse return p.failAt(where, "'arm_sve_vector_bits' is for the types of SVE", none);
    if (s.count != 1 or s.element == .count or s.element == .mfloat8) return p.failAt(where, "'arm_sve_vector_bits' is not supported for this type", none);
    if (p.u.options.sve_bits == 0) return p.failAt(where, "'arm_sve_vector_bits' needs -msve-vector-bits with the size of the vectors", none);
    if (bits != p.u.options.sve_bits) return p.failAt(where, "'arm_sve_vector_bits' must have the size of -msve-vector-bits", none);
    if (s.element == .bool) return t.neonVector(.basic(.uchar), bits / 64, .predicate);
    const long = p.u.target.longSize() == 8 and !p.u.target.isPrefixed();
    const k: types.Kind = switch (s.element) {
        .int8 => .schar,
        .uint8 => .uchar,
        .int16 => .short,
        .uint16 => .ushort,
        .int32 => .int,
        .uint32 => .uint,
        .int64 => if (long) .long else .llong,
        .uint64 => if (long) .ulong else .ullong,
        .float16 => .fp16,
        .bfloat16 => .bf16,
        .float32 => .float,
        .float64 => .double,
        .mfloat8, .bool, .count => unreachable,
    };
    return t.neonVector(.basic(k), bits / (8 * s.element.bytes()), .scalable);
}
/// Whether one of the two is of SVE and the other the same with a size, or a vector of GCC with this size
/// and these elements: then each becomes the other by itself.
pub fn same(p: *const Parser, from: Type, to: Type) bool {
    const t = &p.u.types;
    const forth = of(t, from) != null;
    const s = of(t, from) orelse of(t, to) orelse return false;
    const n = t.node(if (forth) to else from).*;
    if (s.count != 1 or n.kind != .vector or p.u.options.sve_bits == 0) return false;
    if (ofFixed(t, n)) |x| return x.raw() == s.raw();
    if (s.element == .bool or s.element == .count or s.element == .mfloat8 or n.hi != 0 or n.dependent) return false;
    if (t.scalarSize(n.a)) |z| if (z.size * n.b != p.u.options.sve_bits / 8) return false;
    var like = n;
    like.hi = @backingInt(types.Types.Neon.scalable);
    return t.kind(n.a) != .bool and (ofFixed(t, like) orelse return false).raw() == s.raw();
}
fn isPredicate(s: Special) bool {
    return s.element == .bool or s.element == .count;
}

/// Text of a few instructions.
const Text = struct {
    buf: [6000]u8 = undefined,
    n: usize = 0,

    fn add(w: *Text, comptime fmt: []const u8, args: anytype) Error!void {
        const s = std.fmt.bufPrint(w.buf[w.n..], fmt, args) catch return error.Unsupported;
        w.n += s.len;
    }
    fn slice(w: *const Text) []const u8 {
        return w.buf[0..w.n];
    }
    /// `count` registers from `first` on and the memory at x`at`.
    fn move(w: *Text, store: bool, s: Special, first: u32, at_: u32) Error!void {
        for (0..s.count) |k| {
            try w.add("\t{s} {c}{d}, [x{d}", .{ if (store) "str" else "ldr", @as(u8, if (isPredicate(s)) 'p' else 'z'), first + k, at_ });
            if (k == 0) try w.add("]\n", .{}) else try w.add(", #{d}, mul vl]\n", .{k});
        }
    }
};

/// What a function has for such values: a part of `Lower`.
pub const State = struct {
    /// Slots for temporary values, of one, two and four registers: how many there are, and are in use.
    slots: [3][24]u32 = undefined,
    made: [3]u8 = @splat(0),
    used: [3]u8 = @splat(0),
    /// Whole expressions that have begun. When the outermost one ends, its temporaries are free.
    depth: u32 = 0,
    /// What the next call is.
    next: Next = .{},
    /// Of a function with such parameters: the slot with the address of the list, and how many are read.
    list: u32 = none,
    places: Places = .{},

    pub const Next = struct {
        on: bool = false,
        /// It goes to the code of a function of this file.
        inside: bool = false,
        result: ?Special = null,
    };
};

/// The registers of arguments that the standard's counters do not have.
pub const Places = struct {
    p: u32 = 0,
    /// Entries of the list.
    n: u32 = 0,

    /// The first register for `s`; null: there are not enough, it goes by its address.
    fn take(x: *Places, st: *opt.cabi.State, s: Special) ?u32 {
        const count: u32 = s.count;
        if (isPredicate(s)) {
            if (x.p + count > 4) return null;
            x.p += count;
            x.n += 1;
            return x.p - count;
        }
        if (st.sse + count > 8) return null;
        st.sse += count;
        x.n += 1;
        return st.sse - count;
    }
};

// ---- memory ----

fn check(l: *Lower) Error!void {
    if (l.m.o.general_only) return l.fail("scalable vectors need their registers, and the target or the options allow only general ones");
}
pub fn measure(s: Special) types.Types.Size {
    return .{ .size = @as(u64, most) * s.count, .alignment = 16 };
}
/// Room for a value until the expression ends.
pub fn temp(l: *Lower, s: Special) Error!Ref {
    const x = &l.sve;
    const k: usize = if (s.count == 1) 0 else if (s.count == 2) 1 else 2;
    if (x.used[k] == x.made[k]) {
        const slot = try l.newSlot(@as(u64, most) << @intCast(k), 16);
        if (x.made[k] == x.slots[k].len) return l.slotRef(slot);
        x.slots[k][x.made[k]] = slot;
        x.made[k] += 1;
    }
    x.used[k] += 1;
    return l.slotRef(x.slots[k][x.used[k] - 1]);
}
pub fn begin(l: *Lower) void {
    l.sve.depth += 1;
}
pub fn end(l: *Lower) void {
    l.sve.depth -|= 1;
    if (l.sve.depth == 0) l.sve.used = @splat(0);
}

const results = 0xff00_0000;

pub fn copy(l: *Lower, s: Special, to: Ref, from: Ref) Error!void {
    try check(l);
    var w: Text = .{};
    const first: u32 = if (isPredicate(s)) 4 else 24;
    try w.move(false, s, first, 9);
    try w.move(true, s, first, 10);
    _ = try l.blob(w.slice(), &.{ .{ try l.addr(from), Loc.gp(9) }, .{ try l.addr(to), Loc.gp(10) } }, .{ .sse = results });
}

// ---- functions of the header ----

/// Whether tree `e` calls one: such a result can be made in the place of a variable.
pub fn isRecipe(u: *const unit.Unit, e0: u32) bool {
    var e = e0;
    while (u.tree(e).op == .paren) e = u.tree(e).a;
    const x = u.tree(e).*;
    if (x.op != .call) return false;
    var c = x.a;
    while (u.tree(c).op == .paren) c = u.tree(c).a;
    const y = u.tree(c).*;
    return y.op == .name and u.decl(y.a).kind == .function and recipes.of(u, y.a) != null;
}
/// The value of `e`, which is no object, at `to`, where nobody looks yet.
pub fn make(l: *Lower, s: Special, e0: u32, to: Ref) Error!void {
    const u = l.u;
    var e = e0;
    while (u.tree(e).op == .paren) e = u.tree(e).a;
    const x = u.tree(e).*;
    if (x.op == .call and x.category == .prvalue) {
        if (x.loc != 0) l.loc = x.loc;
        const v = try gen_expr.call(l, e, &x, to);
        if (v == .at and v.at.p == to.p and v.at.off == to.off) return;
        return copy(l, s, to, v.at);
    }
    return copy(l, s, to, (try l.expr(e)).at);
}

const Arg = union(enum) { none, reg: u32, imm: i64 };

/// What the recipe wants of argument `k`: `lo-hi`, and with `%n` a multiple of `n` more than `lo`.
fn rangeOf(wants: []const u8, k: usize) ?[]const u8 {
    var it = std.mem.tokenizeScalar(u8, wants, ',');
    while (it.next()) |x| {
        const c = std.mem.findScalar(u8, x, ':') orelse continue;
        if (k == (std.fmt.parseInt(usize, x[0..c], 10) catch continue)) return x[c + 1 ..];
    }
    return null;
}
fn inRange(range: []const u8, v: i64) bool {
    const dash = std.mem.findScalar(u8, range, '-') orelse return false;
    const by = std.mem.findScalar(u8, range, '%');
    const lo = std.fmt.parseInt(i64, range[0..dash], 10) catch return false;
    const hi = std.fmt.parseInt(i64, range[dash + 1 .. by orelse range.len], 10) catch return false;
    const step = if (by) |b| std.fmt.parseInt(i64, range[b + 1 ..], 10) catch return false else 1;
    return v >= lo and v <= hi and step > 0 and @mod(v - lo, step) == 0;
}
test "constants a recipe wants" {
    const wants = "2:1-32,3:90-270%180";
    try std.testing.expect(rangeOf(wants, 1) == null);
    try std.testing.expect(inRange(rangeOf(wants, 2).?, 32) and !inRange(rangeOf(wants, 2).?, 0));
    try std.testing.expect(inRange(rangeOf(wants, 3).?, 270) and !inRange(rangeOf(wants, 3).?, 180));
}

/// `text` with the numbers of `args` and `result` in it.
fn fill(w: *Text, text: []const u8, args: []const Arg, result: u32) Error!void {
    try w.add("\t", .{});
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        i += 1;
        if (c == ';') {
            try w.add("\n\t", .{});
            continue;
        }
        if (c != '%') {
            try w.add("{c}", .{c});
            continue;
        }
        if (i == text.len) return error.Unsupported;
        const k = text[i];
        i += 1;
        var v: i64 = if (k == 'r') result else blk: {
            if (k < '0' or k - '0' >= args.len) return error.Unsupported;
            break :blk switch (args[k - '0']) {
                .reg => |r| r,
                .imm => |x| x,
                .none => return error.Unsupported,
            };
        };
        while (i + 1 < text.len and (text[i] == '+' or text[i] == '*') and std.ascii.isDigit(text[i + 1])) {
            var e = i + 1;
            while (e < text.len and std.ascii.isDigit(text[e])) e += 1;
            const n = std.fmt.parseInt(i64, text[i + 1 .. e], 10) catch return error.Unsupported;
            v = if (text[i] == '+') v + n else v * n;
            i = e;
        }
        try w.add("{d}", .{v});
    }
    try w.add("\n", .{});
}
test "recipes for scalable vectors" {
    var w: Text = .{};
    try fill(&w, "mov z%r.b,z%0.b;ext z%r.b,z%r.b,z%0+1.b,#%2*4", &.{ .{ .reg = 2 }, .none, .{ .imm = 3 } }, 24);
    try std.testing.expectEqualStrings("\tmov z24.b,z2.b\n\text z24.b,z24.b,z3.b,#12\n", w.slice());
    try std.testing.expectError(error.Unsupported, fill(&w, "z%1", &.{ .{ .reg = 2 }, .none }, 24));
}

/// The next registers for arguments.
const Free = struct {
    z: u32 = 0,
    p: u32 = 0,
    pn: u32 = 8,
    gp: u32 = 0,

    fn next(n: *u32, count: u32, end_: u32) ?u32 {
        // Instructions with two or four registers want the first to be a multiple.
        const a = std.mem.alignForward(u32, n.*, if (count == 3) 4 else count);
        if (a + count > end_) return null;
        n.* = a + count;
        return a;
    }
    fn general(x: *Free) ?u32 {
        const list = [_]u32{ 9, 10, 11, 12, 13, 14, 15, 0, 1, 2, 3, 4, 5, 6, 7 };
        if (x.gp == list.len) return null;
        x.gp += 1;
        return list[x.gp - 1];
    }
};

/// The call `i` of the function `f` with the recipe `recipe` (behind the `~`). `into`: where the result goes.
pub fn call(l: *Lower, i: u32, f: u32, recipe: []const u8, list: u32, into: ?Ref) Error!Value {
    try check(l);
    const u = l.u;
    const t = &u.types;
    const fty = u.decl(f).ty;
    const xs = u.list(list);
    if (xs.len != t.params_of(fty).len or xs.len > 10) return error.Unsupported;
    const bar = std.mem.findScalar(u8, recipe, '|') orelse return error.Unsupported;
    const wants = recipe[0..bar];
    var args: [10]Arg = @splat(.none);
    var in: [24][2]u32 = undefined;
    var n: usize = 0;
    var free: Free = .{};
    var w: Text = .{};
    const many = "this function has more arguments than there are registers for";
    for (0..xs.len) |k| {
        const x = u.list(list)[k];
        const ty = t.params_of(fty)[k];
        if (rangeOf(wants, k)) |range| {
            const c = try l.m.tryValue(x) orelse .nothing;
            const v: i64 = if (c == .int) std.math.cast(i64, c.int) orelse std.math.maxInt(i64) else std.math.maxInt(i64);
            if (c != .int or !inRange(range, v)) {
                const loc = u.tree(x).loc;
                return l.m.fail(if (loc != 0) loc else l.loc, try l.m.fmtText("argument {d} of '{{s}}' has to be a constant ({s})", .{ k + 1, range }), u.decl(f).name);
            }
            args[k] = .{ .imm = v };
            continue;
        }
        const v = try l.expr(x);
        if (of(t, ty)) |s| {
            const p = if (s.element == .count) Free.next(&free.pn, s.count, 12) else if (s.element == .bool) Free.next(&free.p, s.count, 4) orelse Free.next(&free.pn, s.count, 12) else Free.next(&free.z, s.count, 8);
            const g = free.general() orelse return l.no(i, many);
            args[k] = .{ .reg = p orelse return l.no(i, many) };
            try w.move(false, s, p.?, g);
            in[n] = .{ try l.addr(v.at), Loc.gp(g) };
            n += 1;
            continue;
        }
        const rep = l.repOf(ty);
        const float: ?V = switch (rep) {
            .flt => v.v,
            .half => try l.conv(.bitcast, .f32, .i32, try l.conv(.zext, .i32, .i16, v.v)),
            .mem => blk: {
                if (t.kind(ty) != .vector or try l.sizeOf(ty) != 16) return l.no(i, "an argument of this type is not supported here");
                break :blk try l.load(.v16i8, v.at, false);
            },
            else => null,
        };
        if (float) |y| {
            const z = Free.next(&free.z, 1, 8) orelse return l.no(i, many);
            args[k] = .{ .reg = z };
            in[n] = .{ y, Loc.sse(z) };
        } else {
            if (v != .v) return l.no(i, "an argument of this type is not supported here");
            const g = free.general() orelse return l.no(i, many);
            args[k] = .{ .reg = g };
            in[n] = .{ try l.widened(v.v, l.isSigned(ty)), Loc.gp(g) };
        }
        n += 1;
    }
    const rt = t.node(fty).a;
    const rep = l.repOf(rt);
    // x16 and x17 are free for the instructions, and the registers of the arguments.
    var o: lower.Blob = .{ .gp = 3 << 16, .sse = results | 0xff };
    var result: u32 = 24;
    var dst: Ref = undefined;
    var g: u32 = 0;
    const scalable = of(t, rt);
    if (scalable) |s| {
        if (isPredicate(s)) result = if (s.element == .count) 12 else 4;
        dst = into orelse try temp(l, s);
        g = free.general() orelse return l.no(i, many);
        in[n] = .{ try l.addr(dst), Loc.gp(g) };
        n += 1;
    } else switch (rep) {
        .none => {},
        .int => |x| {
            result = 8;
            o.ret[0] = .{ .ty = if (x.ty == .i64) .i64 else .i32, .loc = Loc.gp(8) };
        },
        .flt => |x| o.ret[0] = .{ .ty = x, .loc = Loc.sse(24) },
        .half => o.ret[0] = .{ .ty = .f32, .loc = Loc.sse(24) },
        .mem => {
            if (t.kind(rt) != .vector or try l.sizeOf(rt) != 16) return l.no(i, "a result of this type is not supported here");
            o.ret[0] = .{ .ty = .v16i8, .loc = Loc.sse(24) };
        },
        else => return l.no(i, "a result of this type is not supported here"),
    }
    if (bar + 1 < recipe.len) try fill(&w, recipe[bar + 1 ..], args[0..xs.len], result);
    if (scalable) |s| try w.move(true, s, result, g);
    const r = (try l.blob(w.slice(), in[0..n], o))[0];
    if (scalable != null) return .{ .at = dst };
    switch (rep) {
        .none => return .none,
        .int => |x| return .{ .v = if (x.ty.size() < 4) try l.conv(.trunc, x.ty, .i32, r) else r },
        .flt => return .{ .v = r },
        .half => return .{ .v = try l.conv(.trunc, .i16, .i32, try l.conv(.bitcast, .i32, .f32, r)) },
        else => {
            const to = into orelse try l.tempFor(rt);
            try l.store(.v16i8, to, r, false);
            return .{ .at = to };
        },
    }
}

// ---- calls ----

/// A function of this type is given such values or gives one.
fn hasValues(t: *const types.Types, fty: Type) bool {
    if (passed(t, t.node(fty).a) != null) return true;
    for (t.params_of(fty)) |p| if (passed(t, p) != null) return true;
    return false;
}
/// The linker has to know that a function of this type keeps other registers than others.
pub fn isMarked(m: *const Module, fty: Type) bool {
    if (m.arch != .aarch64) return false;
    const t = &m.u.types;
    if (t.kind(fty) != .func) return false;
    return switch (t.node(fty).convention) {
        .vector_pcs, .sve_pcs => true,
        else => hasValues(t, fty),
    };
}
/// The function `g` has an entry besides its code: `f.sve` is made, and `f` calls it.
pub fn name(m: *Module, g: *Global) Error!void {
    if (!g.defined or g.alias != null or !isMarked(m, m.u.decl(g.decl).ty) or registers.isNaked(m.u, g.decl)) return;
    g.entry = g.link;
    g.own_binding = g.binding;
    g.body = m.u.text(try m.u.symbols.intern(try m.fmtText("{s}.sve", .{g.link})));
}

/// Tells what the call that follows is: of `g`, or of a function by its address.
pub fn announce(l: *Lower, fty: Type, g: ?*Global) Error!void {
    const t = &l.u.types;
    if (l.m.arch != .aarch64 or !hasValues(t, fty)) return;
    const inside = if (g) |x| x.body.len != 0 and x.own_binding != .weak else false;
    // The text of a call does not say what it calls.
    if (!inside) if (g) |x| try l.m.need(x);
    l.sve.next = .{ .on = true, .inside = inside, .result = passed(t, t.node(fty).a) };
}

/// An argument of such a type: a copy that is the function's.
pub fn argument(l: *Lower, s: Special, e: u32) Error!Value {
    const slot = try l.slotRef(try l.newSlot(measure(s).size, 16));
    try make(l, s, e, slot);
    return .{ .at = slot };
}

/// The arguments and the result of the call at hand.
pub const Passing = struct {
    next: State.Next = .{},
    places: Places = .{},
    items: [12]Item = undefined,
    n: u32 = 0,

    const Item = struct { s: Special, first: u32, at: Ref };

    /// Whether `a` goes this way. `by`: its address is an ordinary argument.
    pub fn add(x: *Passing, l: *Lower, st: *opt.cabi.State, a: *const lower.Arg) Error!enum { no, done, by } {
        const s = passed(&l.u.types, a.ty orelse return .no) orelse return .no;
        if (!x.next.on) return l.fail("a scalable vector as an argument is not supported here");
        if (a.x != .at) return error.Unsupported;
        if (x.places.take(st, s)) |first| {
            x.items[x.n] = .{ .s = s, .first = first, .at = a.x.at };
            x.n += 1;
            return .done;
        }
        if (s.count != 1) return l.fail("several scalable vectors that the registers for arguments have no room for are not supported");
        return .by;
    }
    /// The list of addresses.
    pub fn list(x: *const Passing, l: *Lower, dst: ?Ref) Error!V {
        const slot = try l.newSlot(8 * (x.n + 1), 8);
        if (dst) |d| try l.store(l.ptr, try l.slotRef(slot), try l.addr(d), false);
        for (x.items[0..x.n], 1..) |y, k| try l.store(l.ptr, lower.at(try l.slotRef(slot), @intCast(8 * k)), try l.addr(y.at), false);
        return l.addr(try l.slotRef(slot));
    }
    /// The instructions of a call as the standard has it: x9 has the list, x15 the function if it has no
    /// name, x19 the address of the result, which every function keeps.
    pub fn text(x: *const Passing, l: *Lower, sym: ?[]const u8) Error!u32 {
        try check(l);
        var w: Text = .{};
        for (x.items[0..x.n], 1..) |y, k| {
            try w.add("\tldr x10, [x9, #{d}]\n", .{8 * k});
            try w.move(false, y.s, y.first, 10);
        }
        if (sym) |s| try w.add("\tbl {s}\n", .{s}) else try w.add("\tblr x15\n", .{});
        if (x.next.result) |s| try w.move(true, s, 0, 19);
        return l.m.blob(w.slice());
    }
};

// ---- definitions ----

/// Before the parameters of a function: where the list is.
pub fn enter(l: *Lower, fty: Type, variadic: bool) Error!void {
    if (!isMarked(l.m, fty)) return;
    if (variadic) return l.fail("a function with '...' that has scalable vectors, or keeps more registers than others, is not supported");
    if (l.g.what != .function or l.g.body.len == 0) return l.fail("this kind of function with scalable vectors, or that keeps more registers than others, is not supported");
    if (!hasValues(&l.u.types, fty)) return;
    l.sve.list = try l.newSlot(8, 8);
    const v = try l.add(.{ .op = .param, .ty = l.ptr, .aux = Loc.gp(9) });
    try l.store(l.ptr, try l.slotRef(l.sve.list), v, false);
}
fn entry(l: *Lower, k: u32) Error!u32 {
    const slot = try l.newSlot(8, 8);
    const p = try l.load(l.ptr, .{ .p = try l.load(l.ptr, try l.slotRef(l.sve.list), false), .off = 8 * @as(i64, k) }, false);
    try l.store(l.ptr, try l.slotRef(slot), p, false);
    return slot;
}
/// The function gives back such a value: where to.
pub fn takeResult(l: *Lower) Error!void {
    if (passed(&l.u.types, l.ret_ty) == null) return;
    l.ret = .{ .kind = .pointer };
    l.ret_slot = try entry(l, 0);
}
/// Parameter `d`; false: it is of another type.
pub fn parameter(l: *Lower, st: *opt.cabi.State, d: u32) Error!bool {
    const s = passed(&l.u.types, l.u.decl(d).ty) orelse return false;
    if (l.sve.list == none) return l.fail("a scalable vector as a parameter is not supported here");
    if (l.sve.places.take(st, s) != null) {
        try l.setLocal(d, .{ .pointer = try entry(l, l.sve.places.n) });
        return true;
    }
    if (s.count != 1) return l.fail("several scalable vectors that the registers for arguments have no room for are not supported");
    try l.setLocal(d, .{ .pointer = try l.pointerParameter(st) });
    return true;
}

/// The function that others call: `g` has its own name again.
pub fn writeEntry(m: *Module, g: *const Global) Error!void {
    const u = m.u;
    const t = &u.types;
    const d = g.decl;
    const loc = u.decl(d).loc;
    const fty = u.decl(d).ty;
    if (m.out == null) return m.fail(loc, "a function with scalable vectors needs an assembler, which is not supported here", none);
    if (m.format == .coff) return m.fail(loc, "a function with scalable vectors as arguments or a result, or that keeps more registers than others, is not supported on Windows", none);
    m.work.pos = 0;
    // Only to ask where arguments are; nothing here makes code.
    var l: Lower = .{ .m = m, .p = m.p, .u = u, .f = undefined, .ptr = .int(m.wordSize()), .g = g, .abi = m.abi, .loc = loc };
    const with_this = lower.hasThis(u, d);
    var st = l.newState(false);
    const result = passed(t, t.node(fty).a);
    if (result == null) _ = st.ret((try l.resultFor(t.node(fty).a, with_this)).t);
    if (with_this) _ = st.arg(try l.abiRep(l.ptrRep(), 0), true);
    var places: Places = .{};
    const Item = struct { s: Special, first: u32 };
    var items: [12]Item = undefined;
    var units: u32 = 0;
    for (u.paramsOf(d)) |x| {
        const s = passed(t, u.decl(x).ty) orelse {
            _ = st.arg(try l.paramType(u.decl(x).ty), true);
            continue;
        };
        if (places.take(&st, s)) |first| {
            items[places.n - 1] = .{ .s = s, .first = first };
            units += if (isPredicate(s)) 1 else s.count;
        } else _ = st.arg(try l.abiRep(l.ptrRep(), 0), true);
    }
    const stack = std.mem.alignForward(u32, st.stack, 16);
    if (stack > 4000) return m.fail(loc, "a function with scalable vectors and this many arguments is not supported", none);

    const link = try m.quoted(g.link);
    try m.linkage(g, link);
    try m.section(g.section orelse "", .text, m.o.function_sections, g.link);
    try m.alignTo(@max(g.alignment, 4));
    if (m.format == .elf) try m.print("\t.type {s},{c}function\n\t.variant_pcs {s}\n", .{ link, m.sigil(), link });
    // `bti c`, which older processors take for nothing.
    try m.print("{s}:\n\t.cfi_startproc\n\thint #34\n\tstp x29, x30, [sp, #-16]!\n\t.cfi_def_cfa_offset 16\n\t.cfi_offset 29, -16\n\t.cfi_offset 30, -8\n\tmov x29, sp\n\t.cfi_def_cfa 29, 16\n", .{link});
    const body = try m.quoted(g.body);
    if (t.node(fty).convention == .vector_pcs and !hasValues(t, fty)) {
        try m.print("\tsub sp, sp, #256\n", .{});
        for (0..8) |k| try m.print("\tstp q{d}, q{d}, [sp, #{d}]\n", .{ 8 + 2 * k, 9 + 2 * k, 32 * k });
        try stackArguments(m, stack);
        try m.print("\tbl {s}\n\tsub x9, x29, #256\n", .{body});
        for (0..8) |k| try m.print("\tldp q{d}, q{d}, [x9, #{d}]\n", .{ 8 + 2 * k, 9 + 2 * k, 32 * k });
        return finish(m, link);
    }
    // 12 predicates have the room of two vectors.
    const saved = 18;
    try m.print("\taddvl sp, sp, #-{d}\n", .{saved});
    for (4..16) |k| try m.print("\tstr p{d}, [sp, #{d}, mul vl]\n", .{ k, k - 4 });
    for (8..24) |k| try m.print("\tstr z{d}, [sp, #{d}, mul vl]\n", .{ k, k - 6 });
    const back: u32 = if (result) |s| (if (isPredicate(s)) 1 else s.count) else 0;
    if (units + back != 0) try m.print("\taddvl sp, sp, #-{d}\n", .{units + back});
    try m.print("\tmov x10, sp\n\tsub sp, sp, #{d}\n", .{std.mem.alignForward(u32, 8 * (places.n + 1), 16)});
    var at_: u32 = 0;
    for (items[0..places.n], 1..) |y, k| {
        for (0..y.s.count) |j| {
            if (isPredicate(y.s)) try m.print("\tstr p{d}, [x10, #{d}, mul vl]\n", .{ y.first + j, 8 * at_ + j }) else try m.print("\tstr z{d}, [x10, #{d}, mul vl]\n", .{ y.first + j, at_ + j });
        }
        try m.print("\taddvl x11, x10, #{d}\n\tstr x11, [sp, #{d}]\n", .{ at_, 8 * k });
        at_ += if (isPredicate(y.s)) 1 else y.s.count;
    }
    if (back != 0) try m.print("\taddvl x11, x10, #{d}\n\tstr x11, [sp]\n", .{at_});
    try m.print("\tmov x9, sp\n", .{});
    try stackArguments(m, stack);
    try m.print("\tbl {s}\n\taddvl x9, x29, #-{d}\n", .{ body, saved });
    if (result) |s| {
        try m.print("\taddvl x10, x9, #-{d}\n", .{back});
        for (0..s.count) |k| try m.print("\tldr {c}{d}, [x10, #{d}, mul vl]\n", .{ @as(u8, if (isPredicate(s)) 'p' else 'z'), k, k });
    }
    for (4..16) |k| try m.print("\tldr p{d}, [x9, #{d}, mul vl]\n", .{ k, k - 4 });
    for (8..24) |k| try m.print("\tldr z{d}, [x9, #{d}, mul vl]\n", .{ k, k - 6 });
    return finish(m, link);
}
/// The arguments on the stack once more, for the code of the function.
fn stackArguments(m: *Module, size: u32) Error!void {
    if (size == 0) return;
    try m.print("\tsub sp, sp, #{d}\n", .{size});
    var k: u32 = 0;
    while (k < size) : (k += 16) try m.print("\tldp x11, x12, [x29, #{d}]\n\tstp x11, x12, [sp, #{d}]\n", .{ 16 + k, k });
}
fn finish(m: *Module, link: []const u8) Error!void {
    try m.print("\tmov sp, x29\n\t.cfi_def_cfa 31, 16\n\tldp x29, x30, [sp], #16\n\t.cfi_def_cfa_offset 0\n\t.cfi_restore 29\n\t.cfi_restore 30\n\tret\n\t.cfi_endproc\n", .{});
    if (m.format == .elf) try m.print("\t.size {s}, .-{s}\n", .{ link, link });
}
