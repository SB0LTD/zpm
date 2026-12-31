//! WebAssembly, with addresses of 32 and of 64 bits: what the target lacks made of what it has,
//! which values stay on the operand stack and which get a local, the frame on the shadow stack,
//! and blocks, loops and ifs from the control-flow graph. The output is wasm_asm.sig's `M`.
//!
//! There are no registers to run out of, so regalloc.sig has no part in this. Steps:
//!
//!   reducible   a loop with several entries gets one, which knows by a number where to go on
//!   select      operations of one or more instructions; narrow integers and their upper bits
//!   stackify    a value with one use moves in front of its user, where nothing between the two
//!               minds; it is computed where it is needed and has no local
//!   color       the others, with a phi and its inputs in one local where their lives allow it
//!   Shape       the order of the blocks: the dominator tree; what several edges lead to follows
//!               the `end` of a block, and a branch leaves as many of them as it takes. After
//!               N. Ramsey, "Beyond Relooper", ICFP 2022
//!
//! Locations: `Loc.gp(k)` is parameter k of the function or of a call, whatever its type; the
//! result is `Loc.gp(0)`, and a second one, for targets with multi-value, `Loc.gp(1)`. A front end
//! says in `Call.gp_clobber`, which means nothing here, its number for the type of the function
//! that an indirect call calls (`info` of a tail call through an address).
//!
//! Integers of 8 and 16 bits are i32 with garbage above, as everywhere in the optimizer.

const std = @import("std");
const ir = @import("ir.sig");
const cfg = @import("cfg.sig");
const sel = @import("select.sig");
pub const as = @import("wasm_asm.sig");
pub const vector = @import("wasm_vector.sig");
const Func = ir.Func;
const Scratch = ir.Scratch;
const Error = ir.Error;
const Inst = ir.Inst;
const Ty = ir.Ty;
const V = ir.V;
const B = ir.B;
const M = as.M;
const Val = as.Val;
const none = ir.none;

pub const Config = struct {
    /// Of the function's parameters, in order.
    params: []const Val,
    /// `i32.extend8_s` and the like.
    sign_ext: bool = true,
    /// Conversions to integers that give the nearest one instead of a trap.
    sat_convert: bool = true,
    /// `memory.copy` and `memory.fill`.
    bulk_memory: bool = true,
    /// These two with a length of 0 look at no address.
    len0: bool = false,
    /// Vectors of 16 bytes.
    simd: bool = false,
    /// Other threads may see the memory.
    atomics: bool = false,
    /// The table of functions is indexed by i64.
    table64: bool = false,
    /// memcpy, memmove, memset: the front end's symbols, for targets without `bulk_memory`.
    library: [3]u32 = @splat(none),
    /// A function that calls nobody leaves the stack pointer alone.
    red_zone: bool = true,
    /// What the stack pointer is a multiple of.
    stack_align: u32 = 16,
    /// The function moves the stack pointer by itself.
    dynamic: bool = false,
    /// The symbol of the call without code that landing pads begin with: it gives the exception.
    landing: u32 = none,
    /// Where to say what is not supported.
    why: ?*[]const u8 = null,

    fn no(c: *const Config, what: []const u8) Error {
        if (c.why) |w| w.* = what;
        return error.Unsupported;
    }
};

pub const Frame = struct {
    /// The types of the locals behind the parameters, equal ones in a row.
    locals: []const Val,
    /// Bytes on the shadow stack.
    size: u32,
};

pub fn valOf(ty: Ty) ?Val {
    return switch (ty) {
        .void => null,
        .i8, .i16, .i32 => .i32,
        .i64 => .i64,
        .f32 => .f32,
        .f64 => .f64,
        else => if (ty.size() == 16) .v128 else null,
    };
}

/// 0 for what has no type here.
fn kind(ty: Ty) u8 {
    return if (valOf(ty)) |v| @backingInt(v) else 0;
}

/// Everything after the machine-independent passes. `sink` points to what has begin(Frame) and
/// inst(M), and an error set `Fail` of what these may return.
pub fn generate(f: *Func, s: *Scratch, conf: Config, sink: anytype) !void {
    const mark = s.pos;
    defer s.pos = mark;
    try reducible(f, s);
    try select(f, s, &conf);
    const uses = try s.fill(u32, f.n, 0);
    sel.count(f, uses);
    const in = try stackify(f, s, uses);
    var frame = try layout(f, &conf, uses);
    const c = try color(f, s, &conf, uses, in, &frame);
    f.slots_at = .{ .reg = frame.base };
    f.frame_at = f.slots_at;
    try sink.begin(.{ .locals = c.types[conf.params.len..c.n], .size = frame.size });
    var e: Shape(@TypeOf(sink.*)) = .{
        .f = f,
        .s = s,
        .conf = &conf,
        .sink = sink,
        .uses = uses,
        .in = in,
        .local = c.local,
        .frame = frame,
        .label = try s.fill(u32, f.nb, none),
        .again = try s.fill(u32, f.nb, none),
        .merge = try s.fill(bool, f.nb, false),
        .child = try s.fill(B, f.nb, none),
        .after = try s.fill(B, f.nb, none),
        .sibling = try s.fill(B, f.nb, none),
        // Every block opens at most one block and one loop, every branch one if, or a try.
        .ctx = try s.take(Ctx, 3 * @as(usize, f.nb) + 4),
        .work = try s.take(Work, 8 * @as(usize, f.nb) + 8),
        .code = &.{},
    };
    // Most instructions are one here, with an operand or two from a local. The memory left is
    // for the lists of labels, and for `finish`.
    e.code = try s.take(M, @min(6 * @as(usize, f.n) + 2 * @as(usize, f.ne) + 24 * @as(usize, f.nb) + 100, (s.mem.len - s.pos) / 3 * 2 / @sizeOf(M)));
    try e.run();
}

// One entry to every loop.

fn reducible(f: *Func, s: *Scratch) Error!void {
    outer: while (true) {
        for (f.rpo[0..f.nr]) |p| for (f.succs(p)) |h| {
            if (f.blocks[h].order > f.blocks[p].order or f.dominates(h, p)) continue;
            try dispatch(f, s, p, h);
            try cfg.analyze(f, s);
            continue :outer;
        };
        break;
    }
    // A table cannot do on one of its edges what a phi wants.
    var changed = false;
    for (f.rpo[0..f.nr]) |p| {
        if (f.insts[f.term(p)].op != .table) continue;
        for (0..f.succs(p).len) |k| {
            const first = f.blocks[f.succs(p)[k]].first;
            if (first == none or f.insts[first].op != .phi) continue;
            _ = try cfg.splitEdge(f, p, k);
            changed = true;
        }
    }
    if (changed) try cfg.analyze(f, s);
}

/// `p` goes back to `h`, which can be passed by on the way to `p`: the blocks that reach each
/// other here have several entries. All edges to these go to a new block, with a number.
fn dispatch(f: *Func, s: *Scratch, p: B, h: B) Error!void {
    const mark = s.pos;
    defer s.pos = mark;
    // Where both are reached from.
    var d = p;
    var y = h;
    while (d != y) {
        while (f.blocks[d].order > f.blocks[y].order) d = f.blocks[d].idom;
        while (f.blocks[y].order > f.blocks[d].order) y = f.blocks[y].idom;
    }
    const n = f.nb;
    const down = try s.fill(bool, n, false);
    const both = try s.fill(bool, n, false);
    const list = try s.take(B, n);
    var top: usize = 1;
    list[0] = h;
    down[h] = true;
    while (top > 0) {
        top -= 1;
        for (f.succs(list[top])) |x| if (!down[x] and x != d and f.dominates(d, x)) {
            down[x] = true;
            list[top] = x;
            top += 1;
        };
    }
    top = 1;
    list[0] = h;
    both[h] = true;
    while (top > 0) {
        top -= 1;
        for (f.preds(list[top])) |x| if (down[x] and !both[x]) {
            both[x] = true;
            list[top] = x;
            top += 1;
        };
    }
    var entries: u32 = 0;
    var edges: u32 = 0;
    for (f.rpo[0..f.nr]) |b| {
        if (!both[b]) continue;
        const outside = for (f.preds(b)) |q| {
            if (!both[q]) break true;
        } else false;
        if (!outside) continue;
        list[entries] = b;
        entries += 1;
        edges += f.blocks[b].npreds;
    }
    if (entries < 2) return error.Unsupported;
    const way = try f.newBlock();
    const from = try f.newExtra(edges);
    const number = try f.append(way, .{ .op = .phi, .ty = .i32, .aux = try f.newExtra(edges) });
    var at: u32 = 0;
    for (list[0..entries], 0..) |b, k| {
        const old = f.blocks[b].npreds;
        for (0..old) |i| {
            const q = f.preds(b)[i];
            // The first of them that still leads here; `splitEdge` takes the first place in the list.
            const m = try cfg.splitEdge(f, q, cfg.edgeTo(f, q, b));
            f.extra[from + at + @as(u32, @intCast(i))] = m;
            const c = try f.iconst(f.term(m), .i32, @intCast(k));
            f.extra[f.insts[number].aux + at + @as(u32, @intCast(i))] = c;
            f.blocks[m].succ = .{ way, none };
        }
        var v = f.blocks[b].first;
        while (v != none and f.insts[v].op == .phi) : (v = f.insts[v].next) {
            const ty = f.insts[v].ty;
            // Nobody looks at it on the other edges.
            const any = try f.make(.{ .op = .iconst, .ty = ty });
            f.linkFirst(0, any);
            const x = try f.append(way, .{ .op = .phi, .ty = ty, .aux = try f.newExtra(edges), .loc = f.insts[v].loc });
            const inputs = f.extra[f.insts[x].aux..][0..edges];
            @memset(inputs, any);
            @memcpy(inputs[at..][0..old], f.extra[f.insts[v].aux..][0..old]);
            f.insts[v].op = .copy;
            f.insts[v].a = x;
            f.insts[v].aux = none;
        }
        at += old;
        f.preds(b)[0] = way;
        f.blocks[b].npreds = 1;
    }
    const table = try f.newExtra(2 + 2 * entries);
    f.extra[table] = entries;
    f.extra[table + 1] = entries;
    for (list[0..entries], 0..) |b, k| {
        f.extra[table + 2 + @as(u32, @intCast(k))] = b;
        f.extra[table + 2 + entries + @as(u32, @intCast(k))] = @intCast(k);
    }
    _ = try f.append(way, .{ .op = .table, .ty = .i32, .a = number, .aux = table });
    f.blocks[way].preds = from;
    f.blocks[way].npreds = edges;
}

// Selection.

const Lower = struct {
    f: *Func,
    conf: *const Config,
    /// In front of this.
    at: V = none,

    fn add(l: Lower, i: Inst) Error!V {
        return l.f.before(l.at, i);
    }
    fn con(l: Lower, ty: Ty, x: i64) Error!V {
        return l.add(.{ .op = .iconst, .ty = ty, .imm = if (ty.isInt()) ir.signExtend(x, ty.bits()) else x });
    }
    fn two(l: Lower, op: ir.Op, ty: Ty, a: V, b: V) Error!V {
        return l.add(.{ .op = op, .ty = ty, .a = a, .b = b });
    }
    fn imm(l: Lower, op: ir.Op, ty: Ty, a: V, x: i64) Error!V {
        return l.add(.{ .op = op, .ty = ty, .a = a, .imm = x });
    }
    fn conv(l: Lower, op: ir.Op, ty: Ty, from: Ty, a: V) Error!V {
        return l.add(.{ .op = op, .ty = ty, .from = from, .a = a });
    }

    fn run(l0: Lower, v: V) Error!void {
        var l = l0;
        l.at = v;
        const f = l.f;
        // `add` may not move it: the array is the caller's.
        const i = &f.insts[v];
        const ty = i.ty;
        if (ty.size() > 16) return l.conf.no("a vector of 32 bytes");
        if (ty.isVec() and !l.conf.simd) return l.conf.no("a vector");
        switch (i.op) {
            .load, .store => {
                if (i.from != .void) return l.conf.no("a load that extends");
                i.flags.mark = false;
            },
            .mulhu, .mulhs => {
                if (ty.isVec()) return l.conf.no("a multiplication of vectors");
                const signed = i.op == .mulhs;
                const b = if (i.b != none) i.b else try l.con(ty, i.imm);
                if (ty != .i64) {
                    const ext: ir.Op = if (signed) .sext else .zext;
                    const x = try l.two(.mul, .i64, try l.conv(ext, .i64, ty, i.a), try l.conv(ext, .i64, ty, b));
                    return l.become(v, .trunc, .i64, try l.imm(.shr, .i64, x, ty.bits()));
                }
                // By halves: Hacker's Delight, 8-2.
                const right: ir.Op = if (signed) .sar else .shr;
                const low: i64 = 0xffff_ffff;
                const x0 = try l.imm(.@"and", ty, i.a, low);
                const x1 = try l.imm(right, ty, i.a, 32);
                const y0 = try l.imm(.@"and", ty, b, low);
                const y1 = try l.imm(right, ty, b, 32);
                const w0 = try l.two(.mul, ty, x0, y0);
                const t = try l.two(.add, ty, try l.two(.mul, ty, x1, y0), try l.imm(.shr, ty, w0, 32));
                const w1 = try l.two(.add, ty, try l.two(.mul, ty, x0, y1), try l.imm(.@"and", ty, t, low));
                const sum = try l.two(.add, ty, try l.two(.mul, ty, x1, y1), try l.imm(right, ty, t, 32));
                const last = try l.imm(right, ty, w1, 32);
                i.op = .add;
                i.a = sum;
                i.b = last;
            },
            .bswap => switch (ty) {
                .i16 => {
                    const x = try l.imm(.shr, .i32, try l.imm(.@"and", .i32, i.a, 0xff00), 8);
                    const y = try l.imm(.shl, .i32, i.a, 8);
                    i.op = .@"or";
                    i.a = x;
                    i.b = y;
                },
                .i32 => {
                    const x = try l.imm(.@"and", ty, try l.imm(.extr, ty, i.a, 24), 0x00ff00ff);
                    const y = try l.imm(.@"and", ty, try l.imm(.extr, ty, i.a, 8), ir.signExtend(0xff00ff00, 32));
                    i.op = .@"or";
                    i.a = x;
                    i.b = y;
                },
                .i64 => {
                    var x = i.a;
                    for ([_]i64{ 0x00ff00ff00ff00ff, 0x0000ffff0000ffff }, [_]i64{ 8, 16 }) |m, k| {
                        const up = try l.imm(.shl, ty, try l.imm(.@"and", ty, x, m), k);
                        const down = try l.imm(.@"and", ty, try l.imm(.shr, ty, x, k), m);
                        x = try l.two(.@"or", ty, up, down);
                    }
                    i.op = .extr;
                    i.a = x;
                    i.imm = 32;
                },
                else => return l.conf.no("a byte swap of vectors"),
            },
            .clz, .ctz, .popcnt => if (ty == .i8 or ty == .i16) {
                if (i.op == .ctz) {
                    i.a = try l.imm(.@"or", .i32, i.a, @as(i64, 1) << @intCast(ty.bits()));
                    i.ty = .i32;
                } else {
                    const x = try l.conv(.zext, .i32, ty, i.a);
                    if (i.op == .popcnt) {
                        i.a = x;
                        i.ty = .i32;
                    } else {
                        const y = try l.add(.{ .op = .clz, .ty = .i32, .a = x });
                        i.op = .sub;
                        i.a = y;
                        i.b = none;
                        i.imm = 32 - ty.bits();
                    }
                }
            } else if (ty.isVec()) return l.conf.no("counting the bits of vectors"),
            .fmin, .fmax => {
                if (i.b == none) i.b = try l.con(ty, i.imm);
                if (ty.isVec()) return; // `pmin` with its operands the other way round
                const c = try l.add(.{ .op = .fcmp, .ty = ty, .cc = if (i.op == .fmin) .ult else .ugt, .a = i.a, .b = i.b });
                i.op = .select;
                i.c = i.b;
                i.b = i.a;
                i.a = c;
            },
            .fma => return l.conf.no("a multiplication and addition in one step"),
            .fround => switch (@backingInt(i.cc)) {
                1, 2, 3 => {},
                else => return l.conf.no("a way of rounding"),
            },
            .sitofp => if (i.from == .i8 or i.from == .i16) {
                i.a = try l.conv(.sext, .i32, i.from, i.a);
                i.from = .i32;
            },
            .fptosi => {
                if (ty.isVec()) return if (l.conf.sat_convert) {} else l.conf.no("a conversion of vectors to integers");
                const wide: Ty = if (ty == .i64) .i64 else .i32;
                i.ty = wide;
                if (l.conf.sat_convert) return;
                // What does not fit would trap: 0 takes its place first.
                const double = i.from == .f64;
                const limit: i64 = if (double)
                    @bitCast(@as(f64, if (wide == .i64) 0x1p63 else 0x1p31))
                else
                    @as(u32, @bitCast(@as(f32, if (wide == .i64) 0x1p63 else 0x1p31)));
                const fits = try l.add(.{ .op = .fcmp, .ty = i.from, .cc = .ult, .a = try l.add(.{ .op = .fabs, .ty = i.from, .a = i.a }), .b = try l.con(i.from, limit) });
                const x = try l.add(.{ .op = .select, .ty = i.from, .a = fits, .b = i.a, .c = try l.con(i.from, 0) });
                const y = try l.conv(.fptosi, wide, i.from, x);
                const least = try l.con(wide, @bitCast(@as(u64, 1) << @intCast(wide.bits() - 1)));
                const old = i.*;
                i.* = .{ .op = .select, .ty = wide, .a = fits, .b = y, .c = least, .loc = old.loc, .block = old.block, .prev = old.prev, .next = old.next };
            },
            .swap, .fetchadd, .cas => {
                if (l.conf.atomics) {
                    if (i.op == .cas and ty.size() < 4) i.c = try l.conv(.zext, .i32, ty, i.c);
                    return;
                }
                const old = try l.add(.{ .op = .load, .ty = ty, .a = i.a });
                const new = switch (i.op) {
                    .swap => i.c,
                    .fetchadd => try l.two(.add, ty, old, i.c),
                    else => try l.add(.{ .op = .select, .ty = ty, .a = try l.add(.{ .op = .icmp, .ty = ty, .cc = .eq, .a = old, .b = i.c }), .b = i.b, .c = old }),
                };
                _ = try l.add(.{ .op = .store, .ty = ty, .a = i.a, .c = new });
                l.become(v, .copy, .void, old);
            },
            .fence => if (!l.conf.atomics or i.imm == 0) f.remove(v),
            .frame => switch (i.imm) {
                // Nobody can know where it was called from.
                0 => i.op = .iconst,
                1 => {},
                else => return l.conf.no("argument registers in memory"),
            },
            .memcpy, .memmove => {
                if (i.c != none) if (f.constOf(i.c)) |n| {
                    i.c = none;
                    i.imm = n;
                };
                if (i.c == none and i.imm == 0) return f.remove(v);
                if (i.c != none or i.imm > 32 or i.imm < 0) return l.library(v);
                // Read everything first where the two may overlap.
                const flags: ir.Flags = .{ .@"volatile" = i.flags.@"volatile" };
                var got: [16]V = undefined;
                for (0..2) |round| {
                    var off: i64 = 0;
                    var k: usize = 0;
                    while (off < i.imm) : (k += 1) {
                        const part = l.piece(i.imm - off);
                        if (round == 0) got[k] = try l.add(.{ .op = .load, .ty = part, .a = i.b, .imm = off, .flags = flags });
                        if (round == 1 or i.op == .memcpy) {
                            _ = try l.add(.{ .op = .store, .ty = part, .a = i.a, .imm = off, .c = got[k], .flags = flags });
                        }
                        off += part.size();
                    }
                    if (i.op == .memcpy) break;
                }
                f.remove(v);
            },
            .memset => {
                if (i.c != none) if (f.constOf(i.c)) |n| {
                    i.c = none;
                    i.imm = n;
                };
                if (i.c == none and i.imm == 0) return f.remove(v);
                if (i.b == none) return l.conf.no("a memset");
                const x = f.constOf(i.b);
                if (i.c != none or i.imm < 0 or i.imm > @as(i64, if (x == null) 1 else 32)) return l.library(v);
                var off: i64 = 0;
                while (off < i.imm) {
                    const part = l.piece(i.imm - off);
                    const y = if (x) |k| try l.add(.{ .op = .iconst, .ty = part, .imm = ir.signExtend(@bitCast((@as(u64, @bitCast(k)) & 0xff) *% 0x0101010101010101), part.bits()) }) else i.b;
                    _ = try l.add(.{ .op = .store, .ty = part, .a = i.a, .imm = off, .c = y, .flags = .{ .@"volatile" = i.flags.@"volatile" } });
                    off += part.size();
                }
                f.remove(v);
            },
            .table => if (ty == .i64) {
                // A branch takes an i32; what is above goes where an index beyond the entries goes.
                const less = try l.add(.{ .op = .icmp, .ty = .i64, .cc = .ult, .a = i.a, .imm = @intCast(f.entries(v).len) });
                i.a = try l.add(.{ .op = .select, .ty = .i32, .a = less, .b = try l.conv(.trunc, .i32, .i64, i.a), .c = try l.con(.i32, -1) });
                i.ty = .i32;
            } else if (ty != .i32) {
                i.a = try l.conv(.zext, .i32, ty, i.a);
                i.ty = .i32;
            },
            .fadd, .fsub, .fmul, .fdiv => if (i.b == none) {
                i.b = try l.con(ty, i.imm);
            },
            .fcmp => if (i.b == none) {
                i.b = try l.con(ty, i.imm);
            },
            .hadd => return l.conf.no("the sum of a vector's lanes"),
            .adc, .sbb, .icmpc, .pack, .unpack => return l.conf.no("halves of an integer"),
            .invoke => if (l.conf.landing == none) return l.conf.no("an exception"),
            else => {},
        }
    }
    fn become(l: Lower, v: V, op: ir.Op, from: Ty, a: V) void {
        const i = &l.f.insts[v];
        i.op = op;
        i.from = from;
        i.a = a;
        i.b = none;
        i.c = none;
        i.imm = 0;
        i.flags = .{};
    }
    fn piece(l: Lower, left: i64) Ty {
        if (left >= 16 and l.conf.simd) return .v2i64;
        return if (left >= 8) .i64 else if (left >= 4) .i32 else if (left >= 2) .i16 else .i8;
    }
    /// A copy that stays one: an instruction, or a call.
    fn library(l: Lower, v: V) Error!void {
        const f = l.f;
        const i = &f.insts[v];
        if (l.conf.bulk_memory) return;
        const sym = l.conf.library[
            switch (i.op) {
                .memcpy => 0,
                .memmove => 1,
                else => 2,
            }
        ];
        if (sym == none) return l.conf.no("a copy of memory");
        const n = if (i.c != none) i.c else try l.con(f.ptr, i.imm);
        const at = try f.newExtra(ir.Call.words + 6);
        const args = [3]V{ i.a, i.b, n };
        const old = i.*;
        i.* = .{ .op = .call, .ty = f.ptr, .aux = sym, .info = at, .loc = old.loc, .block = old.block, .prev = old.prev, .next = old.next };
        f.call(v).* = .{ .gp_clobber = 0, .sse_clobber = 0, .ret = .{ ir.Loc.gp(0), none }, .stack_size = 0, .noreturn_ = 0, .nargs = 3 };
        for (args, 0..) |x, k| f.args(v)[2 * k ..][0..2].* = .{ x, ir.Loc.gp(@intCast(k)) };
    }
};

fn select(f: *Func, s: *Scratch, conf: *const Config) Error!void {
    const mark = s.pos;
    defer s.pos = mark;
    try sel.prepare(f);
    const l: Lower = .{ .f = f, .conf = conf };
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) {
            const nx = f.insts[v].next;
            try l.run(v);
            v = nx;
        }
    }

    // What changes nothing goes: its users take the operand.
    const same = try s.fill(V, f.n, none);
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            const nothing = switch (i.op) {
                .copy => true,
                .trunc => i.from != .i64 and !i.ty.isVec(),
                .bitcast => kind(f.typeOf(i.a)) == kind(i.ty),
                .zext => i.ty != .i64 and !i.ty.isVec() and widthOf(f, i.a, 4) <= i.from.bits(),
                else => false,
            };
            if (nothing) same[v] = i.a;
        }
    }
    replace(f, same);

    const uses = try s.fill(u32, f.n, 0);
    sel.count(f, uses);
    @memset(same, none);
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            switch (i.op) {
                .zext, .sext => {
                    // One instruction loads and extends.
                    if (i.ty.isVec() or !i.from.isInt() or i.ty == .i16) continue;
                    const d = &f.insts[i.a];
                    if (d.op != .load or d.from != .void or d.ty != i.from or uses[i.a] != 1) continue;
                    if (i.op == .sext and d.flags.ordered and conf.atomics) continue;
                    d.from = d.ty;
                    d.ty = i.ty;
                    d.flags.mark = i.op == .sext;
                    same[v] = i.a;
                },
                .store => {
                    if (i.ty == .i64 or !i.ty.isInt()) continue;
                    const d = &f.insts[i.c];
                    if (d.op != .trunc or d.from != .i64) continue;
                    uses[i.c] -= 1;
                    uses[d.a] += 1;
                    i.c = d.a;
                    i.from = .i64;
                },
                .@"or", .add, .xor => {
                    // x << k | x >> n - k
                    if ((i.ty != .i32 and i.ty != .i64) or i.b == none) continue;
                    const x = &f.insts[i.a];
                    const y = &f.insts[i.b];
                    const turned = x.op == .shr;
                    const left = if (turned) y else x;
                    const right = if (turned) x else y;
                    if (left.op != .shl or right.op != .shr or left.b != none or right.b != none or left.a != right.a) continue;
                    if (left.ty != i.ty or right.ty != i.ty or left.imm <= 0 or right.imm <= 0 or left.imm + right.imm != i.ty.bits()) continue;
                    i.op = .extr;
                    i.imm = right.imm;
                    i.a = left.a;
                    i.b = none;
                },
                else => {},
            }
        }
    }
    replace(f, same);
    // The users of what `same` stands for, and what the above left without one.
    @memset(uses, 0);
    sel.count(f, uses);
    var k = f.nr;
    while (k > 0) {
        k -= 1;
        var v = f.blocks[f.rpo[k]].last;
        while (v != none) {
            const pv = f.insts[v].prev;
            const i = &f.insts[v];
            if (uses[v] == 0 and (i.op.isPure() or i.op == .copy or i.op == .phi or (i.op == .load and !i.flags.@"volatile"))) sel.drop(f, v, uses);
            v = pv;
        }
    }
}

fn replace(f: *Func, same: []V) void {
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            var k: u32 = 0;
            while (f.operand(v, k)) |p| : (k += 1) {
                while (p.* != none and same[p.*] != none) p.* = same[p.*];
            }
        }
    }
    for (same, 0..) |x, v| if (x != none) f.remove(@intCast(v));
}

/// How many of the lower bits of an integer can be set.
fn widthOf(f: *const Func, v: V, depth: u32) u32 {
    const i = &f.insts[v];
    const all: u32 = if (f.typeOf(v) == .i64) 64 else 32;
    if (depth == 0) return all;
    const d = depth - 1;
    return switch (i.op) {
        .icmp, .fcmp => 1,
        .iconst => if (i.ty.isInt()) bitsOf(i.imm, all) else all,
        .load => if (i.flags.mark) all else if (i.from != .void) i.from.bits() else if (i.ty.isInt()) i.ty.bits() else all,
        .swap, .fetchadd, .cas => i.ty.bits(),
        .zext => if (i.from.isInt()) @min(i.from.bits(), widthOf(f, i.a, d)) else all,
        .trunc => if (i.from.isInt()) @min(32, widthOf(f, i.a, d)) else all,
        .@"and" => blk: {
            const a = widthOf(f, i.a, d);
            const b = if (i.b != none) widthOf(f, i.b, d) else bitsOf(i.imm, all);
            break :blk @min(a, b);
        },
        .@"or", .xor => blk: {
            const b = if (i.b != none) widthOf(f, i.b, d) else bitsOf(i.imm, all);
            break :blk @max(widthOf(f, i.a, d), b);
        },
        .shr => if (i.b == none and i.ty.isInt() and i.ty.bits() >= 32) widthOf(f, i.a, d) -| @as(u32, @intCast(i.imm & (i.ty.bits() - 1))) else all,
        .select => if (i.ty.isInt()) @max(widthOf(f, i.b, d), widthOf(f, i.c, d)) else all,
        .clz, .ctz, .popcnt => 7,
        else => all,
    };
}
fn bitsOf(x: i64, all: u32) u32 {
    return if (x < 0) all else 64 - @clz(x);
}

/// Computed again at every use: it is no longer than the local would be, or its place has to be
/// known.
fn isFree(f: *const Func, v: V) bool {
    const i = &f.insts[v];
    return switch (i.op) {
        .iconst => !i.ty.isVec(),
        .sym, .slot, .frame => true,
        else => false,
    };
}

// What stays on the operand stack.

/// The operands as the instruction takes them from the stack, the first one at the bottom.
fn order(op: ir.Op) [3]u8 {
    return switch (op) {
        .select, .blend => .{ 1, 2, 0 },
        .cas => .{ 0, 2, 1 },
        .fmin, .fmax => .{ 1, 0, 2 },
        else => .{ 0, 1, 2 },
    };
}
fn operandAt(f: *Func, v: V, k: u32) ?*V {
    return switch (f.insts[v].op) {
        .phi, .callres => null,
        // The address of the function comes last.
        .call => {
            const n: u32 = @intCast(f.args(v).len / 2);
            return f.operand(v, if (k < n) k + 1 else if (k == n) 0 else return null);
        },
        .ret => f.operand(v, k),
        else => if (k < 3) f.operand(v, order(f.insts[v].op)[k]) else null,
    };
}

/// Whether the length has to be looked at first (`Config.len0`).
fn guarded(i: *const Inst) bool {
    return (i.op == .memcpy or i.op == .memmove or i.op == .memset) and i.c != none;
}

const Stackify = struct {
    f: *Func,
    uses: []const u32,
    in: []bool,
    /// These are operands of a call whose exceptions go to a landing pad.
    guards: bool = false,

    const most = 100;

    fn isGuarded(f: *const Func, x: V) bool {
        const i = &f.insts[x];
        return i.op == .call and f.insts[f.term(i.block)].op == .invoke and f.guarded(i.block) == x;
    }

    fn writes(i: *const Inst) bool {
        return i.op.hasEffect();
    }
    /// Whether `x` may be computed right in front of `ip`, which is below it in the same block.
    fn canMove(t: *const Stackify, x: V, ip: V) bool {
        const f = t.f;
        const i = &f.insts[x];
        const traps = switch (i.op) {
            .udiv, .urem => i.b != none or i.imm == 0,
            .sdiv, .srem => i.b != none or i.imm == 0 or i.imm == -1,
            else => false,
        };
        const reads = i.op == .load and !i.flags.@"volatile" and !i.flags.ordered;
        const acts = i.op.hasEffect() or (i.op == .load and !reads);
        if (!traps and !reads and !acts) return true;
        var w = i.next;
        var n: usize = 0;
        while (w != ip) : (w = f.insts[w].next) {
            if (w == none or n == most) return false;
            n += 1;
            const y = &f.insts[w];
            if (writes(y)) return false;
            if (y.op == .load and (acts or y.flags.@"volatile" or y.flags.ordered)) return false;
            if (acts and (y.op == .udiv or y.op == .sdiv or y.op == .urem or y.op == .srem)) return false;
        }
        return true;
    }
    fn alone(t: *const Stackify, x: V, b: B) bool {
        const f = t.f;
        const i = &f.insts[x];
        // Its second result would lie on top.
        if (i.op == .call and f.call(x).ret[1] != none) return false;
        // Its result has a local, so that what is made of it comes behind the end of the `try`.
        if (isGuarded(f, x)) return false;
        return i.block == b and t.uses[x] == 1 and !t.in[x] and !isFree(f, x) and i.op != .phi and i.op != .param and i.op != .callres;
    }
    /// The operands of `v`, last one first, right in front of `ip`. Returns the first
    /// instruction of all that.
    fn tree(t: *Stackify, v: V, depth: u32) V {
        const f = t.f;
        if (depth == 0 or guarded(&f.insts[v])) return v;
        const outer = t.guards;
        defer t.guards = outer;
        if (isGuarded(f, v)) t.guards = true;
        var n: u32 = 0;
        while (operandAt(f, v, n) != null) n += 1;
        var ip = v;
        while (n > 0) {
            n -= 1;
            const x = operandAt(f, v, n).?.*;
            if (x != none) ip = t.take(x, f.insts[v].block, ip, depth - 1);
        }
        return ip;
    }
    fn take(t: *Stackify, x: V, b: B, ip: V, depth: u32) V {
        const f = t.f;
        if (!t.alone(x, b) or !t.canMove(x, ip)) return ip;
        // What another call throws is not for that landing pad.
        if (t.guards and f.insts[x].op == .call) return ip;
        if (f.insts[x].next != ip) {
            f.unlink(x);
            f.linkBefore(ip, x);
        }
        t.in[x] = true;
        return t.tree(x, depth);
    }
};

/// How deep expressions go: the code that writes them out is recursive.
const max_depth = 60;

fn stackify(f: *Func, s: *Scratch, uses: []const u32) Error![]bool {
    var t: Stackify = .{ .f = f, .uses = uses, .in = try s.fill(bool, f.n, false) };
    for (f.rpo[0..f.nr]) |b| {
        const last = f.blocks[b].last;
        if (last == none) return error.Unsupported;
        var ip = last;
        // Phis take their values at the end of the block, all at once.
        if (f.insts[last].op == .br) {
            const to = f.blocks[b].succ[0];
            const k = inputOf(f, b, to);
            var n: u32 = 0;
            var p = f.blocks[to].first;
            while (p != none and f.insts[p].op == .phi) : (p = f.insts[p].next) n += 1;
            while (n > 0) {
                n -= 1;
                p = f.blocks[to].first;
                for (0..n) |_| p = f.insts[p].next;
                if (uses[p] != 0) ip = t.take(f.inputs(p)[k], b, ip, max_depth);
                if (n > 64) n = 64; // the others have locals
            }
        }
        var v = last;
        while (v != none) {
            if (!t.in[v]) _ = t.tree(v, max_depth);
            v = f.insts[v].prev;
        }
    }
    return t.in;
}

/// Which input of `to`'s phis comes from `p`.
fn inputOf(f: *const Func, p: B, to: B) usize {
    var k: usize = 0;
    for (f.preds(to), 0..) |q, i| if (q == p) {
        k = i;
    };
    return k;
}

// The frame.

const Layout = struct {
    size: u32 = 0,
    /// The function has a frame, whose lower end is in this local.
    base: u32 = none,
    /// The stack pointer as it came, where `base` does not say it.
    before: u32 = none,
    @"align": u32,
    wanted: bool = false,
    /// Others must know about it.
    told: bool = false,
    /// There are landing pads. In these locals: the exception, and where the stack pointer was at
    /// the call, if `base` does not say it.
    guards: bool = false,
    caught: u32 = none,
    saved: u32 = none,
};

fn layout(f: *Func, conf: *const Config, uses: []const u32) Error!Layout {
    var r: Layout = .{ .@"align" = conf.stack_align };
    var calls = false;
    for (f.slots[0..f.ns]) |*x| x.used = false;
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) switch (f.insts[v].op) {
            .slot => if (uses[v] != 0) {
                f.slots[f.insts[v].aux].used = true;
                r.wanted = true;
            },
            .frame => if (uses[v] != 0) {
                r.wanted = true;
            },
            .call => calls = true,
            // The functions that the exception has passed have not put the stack pointer back.
            .invoke => {
                r.guards = true;
                if (!conf.dynamic) r.wanted = true;
            },
            else => {},
        };
    }
    var size: u64 = 0;
    for (0..ir.Slot.ranks) |rank| for (f.slots[0..f.ns]) |*x| {
        if (!x.used or x.rank() != rank) continue;
        const a = @as(u32, 1) << @intCast(x.log2_align);
        r.@"align" = @max(r.@"align", a);
        size = std.mem.alignForward(u64, size, a);
        x.off = @intCast(size);
        size += x.size;
        if (size > 0x4000_0000) return conf.no("a large frame");
    };
    r.size = @intCast(std.mem.alignForward(u64, size, r.@"align"));
    r.told = r.size != 0 and (calls or !conf.red_zone);
    return r;
}

// Locals.

const Colors = struct {
    /// Of each value, or none.
    local: []u32,
    types: []Val,
    n: usize,
};

/// From `a` to `b`, both included. A value is written at an odd position and read at an even one,
/// so one that is read for the last time makes room for the one computed from it.
const Span = struct { a: u32, b: u32, next: u32 };

const Color = struct {
    f: *Func,
    span: []Span,
    ns: u32 = 0,
    /// Of a class' first member: its spans, in order.
    head: []u32,
    up: []V,

    fn find(c: *Color, x0: V) V {
        var x = x0;
        while (c.up[x] != x) {
            c.up[x] = c.up[c.up[x]];
            x = c.up[x];
        }
        return x;
    }
    fn meet(c: *const Color, x0: u32, y0: u32) bool {
        var x = x0;
        var y = y0;
        var n: usize = 0;
        while (x != none and y != none) {
            const p = &c.span[x];
            const q = &c.span[y];
            if (p.a <= q.b and q.a <= p.b) return true;
            if (p.b < q.b) x = p.next else y = q.next;
            // Not worth more; to say yes is never wrong.
            n += 1;
            if (n == 4000) return true;
        }
        return false;
    }
    fn join(c: *Color, x0: u32, y0: u32) u32 {
        var x = x0;
        var y = y0;
        var first: u32 = none;
        var last: u32 = none;
        while (x != none or y != none) {
            const left = y == none or (x != none and c.span[x].a < c.span[y].a);
            const z = if (left) x else y;
            if (left) x = c.span[z].next else y = c.span[z].next;
            if (last == none) first = z else c.span[last].next = z;
            last = z;
        }
        return first;
    }
};

const Use = struct { block: u32, at: u32 };

fn wantsLocal(f: *const Func, uses: []const u32, in: []const bool, v: V) bool {
    return uses[v] != 0 and !in[v] and !isFree(f, v) and valOf(f.typeOf(v)) != null;
}

fn color(f: *Func, s: *Scratch, conf: *const Config, uses: []const u32, in: []const bool, frame: *Layout) Error!Colors {
    const local = try s.fill(u32, f.n, none);
    const types = try s.take(Val, @as(usize, f.n) + conf.params.len + 4);
    const mark = s.pos;
    defer s.pos = mark;

    // Positions.
    const pos = try s.fill(u32, f.n, 0);
    const start = try s.take(u32, f.nr);
    const end = try s.take(u32, f.nr);
    var at: u32 = 2;
    for (f.rpo[0..f.nr], start, end) |b, *x, *y| {
        x.* = at;
        at += 2;
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            pos[v] = at;
            at += 2;
        }
        y.* = at;
        at += 2;
    }

    // Uses by value.
    const first = try s.fill(u32, @as(usize, f.n) + 1, 0);
    var values: u32 = 0;
    for (0..2) |round| {
        var list: []Use = &.{};
        if (round == 1) {
            var sum: u32 = 0;
            for (first) |*x| {
                const n = x.*;
                x.* = sum;
                sum += n;
            }
            list = try s.take(Use, sum);
        }
        for (f.rpo[0..f.nr], 0..) |b, o| {
            var v = f.blocks[b].first;
            while (v != none) : (v = f.insts[v].next) {
                const phi = f.insts[v].op == .phi;
                if (round == 0 and wantsLocal(f, uses, in, v)) values += 1;
                if (f.insts[v].op == .callres) continue;
                var k: u32 = 0;
                while (f.operand(v, k)) |p| : (k += 1) {
                    const x = p.*;
                    if (x == none or !wantsLocal(f, uses, in, x)) continue;
                    if (phi and uses[v] == 0) continue;
                    if (round == 1) {
                        const q = if (phi) f.blocks[f.preds(b)[k]].order else @as(u32, @intCast(o));
                        list[first[x]] = .{ .block = q, .at = if (phi) end[q] else pos[v] };
                    }
                    first[x] += 1;
                }
            }
        }
        if (round == 1) {
            // `first` has moved on by the number of uses: back.
            var k: usize = f.n;
            while (k > 0) : (k -= 1) first[k] = first[k - 1];
            first[0] = 0;
            return finishColors(f, s, conf, uses, in, frame, .{ .local = local, .types = types, .n = 0 }, pos, start, end, first, list, values);
        }
    }
    unreachable;
}

fn finishColors(
    f: *Func,
    s: *Scratch,
    conf: *const Config,
    uses: []const u32,
    in: []const bool,
    frame: *Layout,
    result: Colors,
    pos: []const u32,
    start: []const u32,
    end: []const u32,
    first: []const u32,
    list: []const Use,
    values: u32,
) Error!Colors {
    var r = result;
    var c: Color = .{
        .f = f,
        .span = try s.take(Span, 3 * @as(usize, values) + 4 * @as(usize, f.nr) + 16),
        .head = try s.fill(u32, f.n, none),
        .up = try s.take(V, f.n),
    };
    for (c.up, 0..) |*x, v| x.* = @intCast(v);

    // Where each value lives: from its uses back to where it is made.
    const seen = try s.fill(V, f.nr, none);
    const until = try s.take(u32, f.nr);
    const touched = try s.take(u32, f.nr);
    const phis = try s.take(V, values);
    const all = try s.take(V, values);
    var np: usize = 0;
    var na: usize = 0;
    var left = values;
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            if (!wantsLocal(f, uses, in, v)) continue;
            left -= 1;
            all[na] = v;
            na += 1;
            const i = &f.insts[v];
            const home = f.blocks[b].order;
            const born = switch (i.op) {
                // They are there from the start.
                .param => 0,
                .phi => start[home],
                .callres => pos[i.a] + 1,
                else => pos[v] + 1,
            };
            if (i.op == .phi) {
                phis[np] = v;
                np += 1;
            }
            var n: usize = 0;
            var work: usize = 0;
            const own = list[first[v]..first[v + 1]];
            for (own) |u| {
                if (seen[u.block] != v) {
                    seen[u.block] = v;
                    until[u.block] = u.at;
                    touched[n] = u.block;
                    n += 1;
                } else until[u.block] = @max(until[u.block], u.at);
            }
            while (work < n) : (work += 1) {
                const o = touched[work];
                if (o == home) continue;
                for (f.preds(f.rpo[o])) |p| {
                    const q = f.blocks[p].order;
                    if (seen[q] != v) {
                        seen[q] = v;
                        touched[n] = q;
                        n += 1;
                    }
                    until[q] = end[q];
                }
            }
            std.mem.sortUnstable(u32, touched[0..n], {}, std.sort.asc(u32));
            var last: u32 = none;
            for (touched[0..n]) |o| {
                const a = if (o == home) born else start[o];
                const z = until[o];
                if (last != none) {
                    const x = &c.span[last];
                    // No gap, or no room to write one down: every value to come needs a span.
                    if (a <= x.b + 2 or c.span.len - c.ns <= left + 1) {
                        x.b = @max(x.b, z);
                        continue;
                    }
                }
                c.span[c.ns] = .{ .a = a, .b = @max(a, z), .next = none };
                if (last == none) c.head[v] = c.ns else c.span[last].next = c.ns;
                last = c.ns;
                c.ns += 1;
            }
            if (last == none) {
                // Only a phi that nobody reads takes it.
                c.span[c.ns] = .{ .a = born, .b = born, .next = none };
                c.head[v] = c.ns;
                c.ns += 1;
            }
        }
    }

    // Parameters are where they are.
    @memcpy(r.types[0..conf.params.len], conf.params);
    r.n = conf.params.len;
    const fixed = try s.fill(u32, f.n, none);
    for (all[0..na]) |v| {
        if (f.insts[v].op != .param) continue;
        const l: ir.Loc = @bitCast(f.insts[v].aux);
        if (l.kind == .stack or l.n >= conf.params.len or conf.params[l.n] != valOf(f.typeOf(v)).?) return conf.no("the place of a parameter");
        fixed[v] = l.n;
    }

    // A phi and its inputs together, the innermost loops first.
    std.mem.sortUnstable(V, phis[0..np], f, struct {
        fn less(g: *Func, x: V, y: V) bool {
            const dx = g.blocks[g.insts[x].block].depth;
            const dy = g.blocks[g.insts[y].block].depth;
            return if (dx != dy) dx > dy else x < y;
        }
    }.less);
    for (phis[0..np]) |p| for (f.inputs(p)) |x| {
        if (!wantsLocal(f, uses, in, x) or kind(f.typeOf(x)) != kind(f.typeOf(p))) continue;
        const a = c.find(p);
        const b = c.find(x);
        if (a == b or (fixed[a] != none and fixed[b] != none) or c.meet(c.head[a], c.head[b])) continue;
        c.up[b] = a;
        c.head[a] = c.join(c.head[a], c.head[b]);
        if (fixed[a] == none) fixed[a] = fixed[b];
    };

    // The classes in the order in which their lives begin.
    var nc: usize = 0;
    for (all[0..na]) |v| if (c.find(v) == v) {
        all[nc] = v;
        nc += 1;
    };
    const By = struct {
        c: *const Color,
        fn less(g: @This(), x: V, y: V) bool {
            const p = g.c.span[g.c.head[x]].a;
            const q = g.c.span[g.c.head[y]].a;
            return if (p != q) p < q else x < y;
        }
    };
    std.mem.sortUnstable(V, all[0..nc], By{ .c = &c }, By.less);
    const lives = try s.fill(u32, r.types.len, none);
    const over = try s.fill(u32, r.types.len, 0);
    const color_of = try s.fill(u32, f.n, none);
    for ([_]bool{ true, false }) |given| for (all[0..nc]) |v| {
        if ((fixed[v] != none) != given) continue;
        const ty = valOf(f.typeOf(v)).?;
        const from = c.span[c.head[v]].a;
        var k: usize = fixed[v];
        if (!given) {
            k = none;
            var tries: usize = 0;
            for (0..r.n) |q| {
                if (r.types[q] != ty) continue;
                if (over[q] < from or lives[q] == none) {
                    k = q;
                    break;
                }
                if (tries == 32) continue;
                tries += 1;
                if (!c.meet(lives[q], c.head[v])) {
                    k = q;
                    break;
                }
            }
            if (k == none) {
                k = r.n;
                r.types[k] = ty;
                r.n += 1;
            }
        }
        color_of[v] = @intCast(k);
        lives[k] = c.join(lives[k], c.head[v]);
        var x = c.head[v];
        while (x != none) : (x = c.span[x].next) over[k] = @max(over[k], c.span[x].b);
    };

    // The frame's own.
    const word = valOf(f.ptr).?;
    if (frame.wanted) {
        frame.base = @intCast(r.n);
        r.types[r.n] = word;
        r.n += 1;
        if (frame.told and frame.@"align" > conf.stack_align) {
            frame.before = @intCast(r.n);
            r.types[r.n] = word;
            r.n += 1;
        }
    }
    if (frame.guards) {
        frame.caught = @intCast(r.n);
        r.types[r.n] = word;
        r.n += 1;
        if (conf.dynamic) {
            frame.saved = @intCast(r.n);
            r.types[r.n] = word;
            r.n += 1;
        }
    }

    // Equal types in a row.
    const number = try s.take(u32, r.n);
    const sorted = try s.take(Val, r.n);
    var n: usize = conf.params.len;
    for (0..n) |k| number[k] = @intCast(k);
    for ([_]Val{ .i32, .i64, .f32, .f64, .v128 }) |ty| for (conf.params.len..r.n) |k| if (r.types[k] == ty) {
        number[k] = @intCast(n);
        sorted[n] = ty;
        n += 1;
    };
    @memcpy(r.types[conf.params.len..r.n], sorted[conf.params.len..r.n]);
    if (frame.base != none) frame.base = number[frame.base];
    if (frame.before != none) frame.before = number[frame.before];
    if (frame.caught != none) frame.caught = number[frame.caught];
    if (frame.saved != none) frame.saved = number[frame.saved];
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            if (wantsLocal(f, uses, in, v)) r.local[v] = number[color_of[c.find(v)]];
        }
    }
    return r;
}

// Output.

/// What the code is inside of. `then`: where it goes on by itself after the end of everything
/// open: a block, `none`: it must not get there, `leave`: out of the function.
const Ctx = struct { then: B };
const leave: B = none - 1;

const Work = union(enum) {
    tree: B,
    body: B,
    /// What is behind a call with a landing pad.
    rest: B,
    edge: struct { from: B, k: u8 },
    otherwise,
    close,
};

/// Beyond this many open blocks an if no longer has an else.
const flat_from = 64;

fn Shape(comptime Sink: type) type {
    return struct {
        const Self = @This();
        const Fail = Error || Sink.Fail;
        f: *Func,
        s: *Scratch,
        conf: *const Config,
        sink: *Sink,
        uses: []const u32,
        in: []const bool,
        local: []const u32,
        frame: Layout,
        /// Of a block that follows an `end`: how many were open before the block of that `end`.
        label: []u32,
        /// The same of a loop.
        again: []u32,
        merge: []bool,
        /// The merging blocks right below in the dominator tree, the last one first.
        child: []B,
        /// Of a loop's header: what is reached from the loop and is not in it. It comes behind the
        /// loop, where the loop's end leads by itself, and is not in the way inside.
        after: []B,
        sibling: []B,
        ctx: []Ctx,
        nx: usize = 0,
        work: []Work,
        nw: usize = 0,
        loc: u32 = 0,
        code: []M,
        nc: usize = 0,
        /// The function's end has been reached with its results on the stack.
        given: bool = false,

        fn out(e: *Self, m: M) Fail!void {
            if (e.nc == e.code.len) return error.NoSpace;
            e.code[e.nc] = m;
            e.code[e.nc].loc = e.loc;
            e.nc += 1;
        }
        fn op(e: *Self, o: as.Op) Fail!void {
            try e.out(.{ .op = o });
        }

        fn run(e: *Self) !void {
            const f = e.f;
            for (f.rpo[0..f.nr]) |b| {
                var ways: u32 = 0;
                for (f.preds(b)) |p| {
                    if (f.blocks[p].order >= f.blocks[b].order) continue;
                    ways += if (f.insts[f.term(p)].op == .table) 2 else 1;
                }
                if (b == 0) continue;
                const d = f.blocks[b].idom;
                // The outermost loop that has the one and not the other.
                var left: B = none;
                var h = f.blocks[d].header;
                while (h != none and !cfg.inLoop(f, h, b)) : (h = f.blocks[h].parent) left = h;
                if (left == none and ways < 2) continue;
                e.merge[b] = true;
                const list = if (left != none) &e.after[left] else &e.child[d];
                e.sibling[b] = list.*;
                list.* = b;
            }
            e.ctx[0] = .{ .then = leave };
            try e.prologue();
            try e.push(.{ .tree = 0 });
            while (e.nw > 0) {
                e.nw -= 1;
                switch (e.work[e.nw]) {
                    .tree => |b| try e.tree(b),
                    .body => |b| try e.body(b),
                    .rest => |b| {
                        try e.plain(e.f.insts[e.f.guarded(b)].next, e.f.blocks[b].last);
                        try e.edge(b, 0);
                    },
                    .edge => |x| try e.edge(x.from, x.k),
                    .otherwise => {
                        try e.op(.@"else");
                        e.ctx[e.nx].then = e.ctx[e.nx - 1].then;
                    },
                    .close => {
                        try e.op(.end);
                        e.nx -= 1;
                    },
                }
            }
            // Blocks leave nothing on the stack; where all ways out were inside, this says so.
            if (!e.given) try e.op(.@"unreachable");
            try e.op(.end);
            try e.finish();
        }
        /// Blocks that no branch leaves are none. The rest goes to the sink.
        fn finish(e: *Self) !void {
            const open_ = try e.s.take(u32, e.nc + 1);
            const used = try e.s.fill(bool, e.nc + 1, false);
            var n: usize = 1;
            open_[0] = @intCast(e.nc);
            for (e.code[0..e.nc], 0..) |m, k| switch (m.op) {
                .block, .loop, .@"if", .@"try" => {
                    used[k] = m.op != .block;
                    open_[n] = @intCast(k);
                    n += 1;
                },
                .end => n -= 1,
                .br, .br_if => used[open_[n - 1 - m.aux]] = true,
                .br_table => for (m.labels) |l| {
                    used[open_[n - 1 - l]] = true;
                },
                else => {},
            };
            // How many of those open are blocks still, this one included.
            const kept = try e.s.take(u32, e.nc + 1);
            n = 1;
            kept[0] = 1;
            used[e.nc] = true;
            var wait: ?M = null;
            var dead = false;
            for (e.code[0..e.nc], 0..) |m0, k| {
                var m = m0;
                switch (m.op) {
                    .block, .loop, .@"if", .@"try" => {
                        open_[n] = @intCast(k);
                        kept[n] = kept[n - 1] + @intFromBool(used[k]);
                        n += 1;
                        if (!used[k]) continue;
                    },
                    .end => {
                        n -= 1;
                        if (!used[open_[n]]) continue;
                    },
                    .br, .br_if => m.aux = kept[n - 1] - kept[n - 1 - m.aux],
                    .br_table => {
                        const labels = try e.s.take(u32, m.labels.len);
                        for (labels, m.labels) |*x, l| x.* = kept[n - 1] - kept[n - 1 - l];
                        m.labels = labels;
                    },
                    .@"unreachable" => if (dead) continue,
                    else => {},
                }
                if (wait) |w| {
                    wait = null;
                    if (m.op == .local_get and m.aux == w.aux) {
                        m.op = .local_tee;
                    } else try e.sink.inst(w);
                }
                dead = switch (m.op) {
                    .br, .br_table, .@"return", .@"unreachable", .return_call, .return_call_indirect => true,
                    else => false,
                };
                if (m.op == .local_set) wait = m else try e.sink.inst(m);
            }
        }
        fn push(e: *Self, w: Work) Error!void {
            if (e.nw == e.work.len) return error.NoSpace;
            e.work[e.nw] = w;
            e.nw += 1;
        }
        fn open(e: *Self, o: as.Op, then: B) !void {
            try e.op(o);
            if (e.nx + 1 == e.ctx.len) return error.NoSpace;
            e.nx += 1;
            e.ctx[e.nx] = .{ .then = then };
        }
        /// `b` and everything below it that is not somebody else's.
        fn tree(e: *Self, b: B) !void {
            const f = e.f;
            const loop = for (f.preds(b)) |p| {
                if (f.blocks[p].order >= f.blocks[b].order) break true;
            } else false;
            var y = e.after[b];
            while (y != none) : (y = e.sibling[y]) try e.follow(y);
            if (loop) {
                e.again[b] = @intCast(e.nx);
                try e.open(.loop, e.ctx[e.nx].then);
                try e.push(.close);
            }
            y = e.child[b];
            while (y != none) : (y = e.sibling[y]) try e.follow(y);
            try e.push(.{ .body = b });
        }
        /// What comes now is in a block, and `y` behind it.
        fn follow(e: *Self, y: B) !void {
            e.label[y] = @intCast(e.nx);
            try e.open(.block, y);
            try e.push(.{ .tree = y });
            try e.push(.close);
        }

        const Jump = union(enum) {
            /// It is written here.
            here,
            /// By itself.
            falls,
            depth: u32,
        };
        fn jump(e: *Self, from: B, to: B) Error!Jump {
            const f = e.f;
            const back = f.blocks[to].order <= f.blocks[from].order;
            if (!back and !e.merge[to]) return .here;
            if (!back and e.ctx[e.nx].then == to) return .falls;
            const l = if (back) e.again[to] else e.label[to];
            if (l == none or l >= e.nx) return error.Unsupported;
            return .{ .depth = @as(u32, @intCast(e.nx)) - l - 1 };
        }
        fn succ(e: *Self, b: B, k: u8) B {
            return e.f.blocks[b].succ[k];
        }
        /// Which local a phi has, if anyone wants it, and it is not there already.
        fn target(e: *Self, phi: V, from: V) ?u32 {
            const l = e.local[phi];
            if (l == none or phi == from or (!e.in[from] and e.local[from] == l)) return null;
            return l;
        }
        fn copies(e: *Self, from: B, to: B) bool {
            const f = e.f;
            var p = f.blocks[to].first;
            if (p == none or f.insts[p].op != .phi) return false;
            const k = inputOf(f, from, to);
            while (p != none and f.insts[p].op == .phi) : (p = f.insts[p].next) {
                if (e.target(p, f.inputs(p)[k]) != null) return true;
            }
            return false;
        }
        fn edge(e: *Self, from: B, k: u8) !void {
            const f = e.f;
            const to = e.succ(from, k);
            e.loc = f.insts[f.term(from)].loc;
            if (f.blocks[to].first != none and f.insts[f.blocks[to].first].op == .phi) {
                const mark = e.s.pos;
                defer e.s.pos = mark;
                const w = inputOf(f, from, to);
                var n: usize = 0;
                var p = f.blocks[to].first;
                while (p != none and f.insts[p].op == .phi) : (p = f.insts[p].next) n += 1;
                const list = try e.s.take(u32, n);
                n = 0;
                p = f.blocks[to].first;
                while (p != none and f.insts[p].op == .phi) : (p = f.insts[p].next) {
                    const x = f.inputs(p)[w];
                    list[n] = e.target(p, x) orelse continue;
                    n += 1;
                    try e.value(x);
                }
                while (n > 0) {
                    n -= 1;
                    try e.out(.{ .op = .local_set, .aux = list[n] });
                }
            }
            switch (try e.jump(from, to)) {
                .here => try e.push(.{ .tree = to }),
                .falls => {},
                .depth => |d| try e.out(.{ .op = .br, .aux = d }),
            }
        }

        /// The instructions from `first` to the one before `last`.
        fn plain(e: *Self, first: V, last: V) !void {
            const f = e.f;
            var v = first;
            while (v != last) : (v = f.insts[v].next) {
                const i = &f.insts[v];
                if (e.in[v] or i.op == .phi or i.op == .param or i.op == .callres or isFree(f, v)) continue;
                e.loc = i.loc;
                try e.expr(v);
                if (i.op == .call) {
                    try e.results(v);
                } else if (!i.op.hasEffect() or i.op.isAtomic()) {
                    if (e.local[v] != none) try e.out(.{ .op = .local_set, .aux = e.local[v] }) else if (i.op != .fence) try e.op(.drop);
                }
            }
        }
        fn body(e: *Self, b: B) !void {
            const f = e.f;
            const last = f.blocks[b].last;
            const call = f.guarded(b);
            if (call != none) {
                try e.plain(f.blocks[b].first, call);
                e.loc = f.insts[call].loc;
                if (e.frame.saved != none) {
                    try e.op(.stack_get);
                    try e.out(.{ .op = .local_set, .aux = e.frame.saved });
                }
                // Nothing gets to the end of the handler: all ways leave it.
                try e.open(.@"try", none);
                try e.expr(call);
                try e.results(call);
                try e.op(.@"catch");
                try e.out(.{ .op = .local_set, .aux = e.frame.caught });
                try e.out(.{ .op = .local_get, .aux = if (e.frame.saved != none) e.frame.saved else e.frame.base });
                try e.op(.stack_set);
                try e.push(.{ .rest = b });
                try e.push(.close);
                return e.push(.{ .edge = .{ .from = b, .k = 1 } });
            }
            try e.plain(f.blocks[b].first, last);
            const i = &f.insts[last];
            e.loc = i.loc;
            switch (i.op) {
                .br => try e.edge(b, 0),
                .cbr => try e.branch(b, i.a),
                .table => {
                    try e.value(i.a);
                    const ways = f.entries(last);
                    const to = f.succs(b);
                    const labels = try e.s.take(u32, ways.len + 1);
                    for (labels, 0..) |*l, k| {
                        const t = to[if (k < ways.len) ways[k] else 0];
                        const back = f.blocks[t].order <= f.blocks[b].order;
                        const at = if (back) e.again[t] else e.label[t];
                        if (at == none or at >= e.nx) return error.Unsupported;
                        l.* = @as(u32, @intCast(e.nx)) - at - 1;
                    }
                    try e.out(.{ .op = .br_table, .labels = labels });
                },
                .ret => try e.ret(last),
                .unreach, .trap => try e.op(.@"unreachable"),
                else => return e.conf.no("the end of a block"),
            }
        }
        fn branch(e: *Self, b: B, c: V) !void {
            const t = e.succ(b, 0);
            const o = e.succ(b, 1);
            const jt = try e.jump(b, t);
            const jo = try e.jump(b, o);
            const ct = e.copies(b, t);
            const co = e.copies(b, o);
            if (jt == .depth and !ct) {
                try e.condition(c, false);
                try e.out(.{ .op = .br_if, .aux = jt.depth });
                return e.edge(b, 1);
            }
            if (jo == .depth and !co) {
                try e.condition(c, true);
                try e.out(.{ .op = .br_if, .aux = jo.depth });
                return e.edge(b, 0);
            }
            const then = e.ctx[e.nx].then;
            if (jt == .falls and !ct) {
                try e.condition(c, true);
                try e.open(.@"if", then);
                try e.push(.close);
                return e.push(.{ .edge = .{ .from = b, .k = 1 } });
            }
            try e.condition(c, false);
            if (jo == .falls and !co) {
                try e.open(.@"if", then);
                try e.push(.close);
            } else if (e.nx < flat_from) {
                try e.open(.@"if", then);
                try e.push(.close);
                try e.push(.{ .edge = .{ .from = b, .k = 1 } });
                try e.push(.otherwise);
            } else {
                // The first way does not come back: what follows is the second.
                try e.open(.@"if", none);
                try e.push(.{ .edge = .{ .from = b, .k = 1 } });
                try e.push(.close);
            }
            try e.push(.{ .edge = .{ .from = b, .k = 0 } });
        }

        // The frame.

        fn word(e: *Self, narrow: as.Op, wide: as.Op) as.Op {
            return if (e.f.ptr == .i32) narrow else wide;
        }
        fn number(e: *Self, x: i64) Fail!void {
            try e.out(.{ .op = e.word(.i32_const, .i64_const), .imm = x });
        }
        fn prologue(e: *Self) !void {
            const fr = &e.frame;
            if (!fr.wanted) return;
            try e.op(.stack_get);
            if (fr.before != none) try e.out(.{ .op = .local_tee, .aux = fr.before });
            if (fr.size != 0) {
                try e.number(fr.size);
                try e.op(e.word(.i32_sub, .i64_sub));
            }
            if (fr.@"align" > e.conf.stack_align) {
                try e.number(-@as(i64, fr.@"align"));
                try e.op(e.word(.i32_and, .i64_and));
            }
            if (fr.told) {
                try e.out(.{ .op = .local_tee, .aux = fr.base });
                try e.op(.stack_set);
            } else try e.out(.{ .op = .local_set, .aux = fr.base });
        }
        fn epilogue(e: *Self) !void {
            const fr = &e.frame;
            if (!fr.told) return;
            if (fr.before != none) {
                try e.out(.{ .op = .local_get, .aux = fr.before });
            } else {
                try e.out(.{ .op = .local_get, .aux = fr.base });
                if (fr.size != 0) {
                    try e.number(fr.size);
                    try e.op(e.word(.i32_add, .i64_add));
                }
            }
            try e.op(.stack_set);
        }

        fn ret(e: *Self, v: V) !void {
            const f = e.f;
            const i = &f.insts[v];
            const pairs = f.rets(v);
            var k: usize = 0;
            while (k < pairs.len) : (k += 2) try e.value(pairs[k]);
            if (i.imm == 2 and f.ptr == .i64 and !e.conf.table64) try e.op(.i32_wrap_i64);
            try e.epilogue();
            switch (i.imm) {
                0 => if (e.ctx[e.nx].then == leave and (pairs.len == 0 or e.nx == 0)) {
                    e.given = true;
                } else try e.op(.@"return"),
                1 => try e.out(.{ .op = .return_call, .aux = i.info }),
                2 => try e.out(.{ .op = .return_call_indirect, .aux = i.info }),
                else => return e.conf.no("a tail call"),
            }
        }
        fn results(e: *Self, v: V) !void {
            const f = e.f;
            const c = f.call(v);
            if (c.ret[0] == none or f.insts[v].ty == .void) return;
            if (c.ret[1] != none) {
                // The second one is on top.
                var x = f.insts[v].next;
                const second = while (x != none) : (x = f.insts[x].next) {
                    if (f.insts[x].op == .callres and f.insts[x].a == v and e.local[x] != none) break x;
                } else none;
                if (second != none) try e.out(.{ .op = .local_set, .aux = e.local[second] }) else try e.op(.drop);
            }
            if (e.local[v] != none) try e.out(.{ .op = .local_set, .aux = e.local[v] }) else try e.op(.drop);
        }

        // Expressions.

        /// Leaves `v` on the stack.
        fn value(e: *Self, v: V) Fail!void {
            if (v == none) return error.Unsupported;
            const f = e.f;
            const i = &f.insts[v];
            if (e.in[v]) return e.expr(v);
            switch (i.op) {
                .iconst => if (!i.ty.isVec()) return e.constant(i.ty, i.imm),
                .sym => return e.out(.{ .op = .address, .aux = i.aux, .imm = i.imm }),
                .slot, .frame => {
                    const off = if (i.op == .slot) f.slots[i.aux].off + i.imm else 0;
                    try e.out(.{ .op = .local_get, .aux = e.frame.base });
                    if (off != 0) {
                        try e.number(off);
                        try e.op(e.word(.i32_add, .i64_add));
                    }
                    return;
                },
                else => {},
            }
            if (e.local[v] == none) return error.Unsupported;
            try e.out(.{ .op = .local_get, .aux = e.local[v] });
        }
        fn constant(e: *Self, ty: Ty, x: i64) Fail!void {
            switch (ty) {
                .i8, .i16, .i32 => try e.out(.{ .op = .i32_const, .imm = ir.signExtend(x, ty.bits()) }),
                .i64 => try e.out(.{ .op = .i64_const, .imm = x }),
                .f32 => try e.out(.{ .op = .f32_const, .imm = x }),
                .f64 => try e.out(.{ .op = .f64_const, .imm = x }),
                else => {
                    // The same number in every lane.
                    const u: u64 = @bitCast(x);
                    const w: i64 = @bitCast(switch (ty.elem().size()) {
                        1 => (u & 0xff) *% 0x0101010101010101,
                        2 => (u & 0xffff) *% 0x0001000100010001,
                        4 => (u & 0xffff_ffff) *% 0x0000000100000001,
                        else => u,
                    });
                    try e.out(.{ .op = .v128_const, .imm = w, .high = w });
                },
            }
        }
        /// Operand b, or the number in its place.
        fn right(e: *Self, i: *const Inst) Fail!void {
            if (i.b != none) try e.value(i.b) else try e.constant(i.ty, i.imm);
        }
        /// `v`, an i32, with the bits above `ty` cleared or copies of its sign.
        fn whole(e: *Self, v: V, ty: Ty, signed: bool) Fail!void {
            const f = e.f;
            if (f.constOf(v)) |x| {
                return e.out(.{ .op = .i32_const, .imm = if (signed) ir.signExtend(x, ty.bits()) else ir.zeroExtend(x, ty.bits()) });
            }
            try e.value(v);
            if (ty.bits() >= 32) return;
            if (widthOf(f, v, 4) <= ty.bits() - @intFromBool(signed)) return;
            try e.extend(ty, .i32, signed);
        }
        fn extend(e: *Self, from: Ty, to: Ty, signed: bool) Fail!void {
            const wide = to == .i64;
            if (!signed) {
                try e.out(.{ .op = if (wide) .i64_const else .i32_const, .imm = (@as(i64, 1) << @intCast(from.bits())) - 1 });
                return e.op(if (wide) .i64_and else .i32_and);
            }
            if (e.conf.sign_ext) return e.op(switch (from) {
                .i8 => if (wide) .i64_extend8_s else .i32_extend8_s,
                .i16 => if (wide) .i64_extend16_s else .i32_extend16_s,
                else => .i64_extend32_s,
            });
            const by = @as(i64, if (wide) 64 else 32) - from.bits();
            for ([_]as.Op{ if (wide) .i64_shl else .i32_shl, if (wide) .i64_shr_s else .i32_shr_s }) |o| {
                try e.out(.{ .op = if (wide) .i64_const else .i32_const, .imm = by });
                try e.op(o);
            }
        }

        /// An i32 that is 0 or not, as the i8 `v` is, or the other way round.
        fn condition(e: *Self, v: V, not: bool) Fail!void {
            const f = e.f;
            const i = &f.insts[v];
            if (e.in[v]) switch (i.op) {
                .icmp => return e.compare(i, not, true),
                .fcmp => {
                    var cc = i.cc;
                    const turn = not and (cc == .eq or cc == .ne);
                    if (turn) cc = cc.invert();
                    try e.floats(i, cc);
                    if (not and !turn) try e.op(.i32_eqz);
                    return;
                },
                .xor => if (i.b == none and i.imm == 1 and widthOf(f, i.a, 4) == 1) return e.condition(i.a, !not),
                else => {},
            };
            if (!e.in[v]) if (f.constOf(v)) |x| {
                return e.out(.{ .op = .i32_const, .imm = @intFromBool(((x & 0xff) != 0) != not) });
            };
            try e.whole(v, .i8, false);
            if (not) try e.op(.i32_eqz);
        }
        /// `truth`: any number that is not 0 will do for yes.
        fn compare(e: *Self, i: *const Inst, not: bool, truth: bool) Fail!void {
            if (i.ty.isVec()) return e.conf.no("a comparison of vectors");
            const cc = if (not) i.cc.invert() else i.cc;
            const wide = i.ty == .i64;
            const signed = cc.isSigned();
            const zero = if (i.b == none) i.imm == 0 else if (e.f.constOf(i.b)) |x| x == 0 and !e.in[i.b] else false;
            if (wide) try e.value(i.a) else try e.whole(i.a, i.ty, signed);
            if (zero and cc == .eq) return e.op(if (wide) .i64_eqz else .i32_eqz);
            if (zero and cc == .ne and truth and !wide) return;
            if (i.b != none) {
                if (wide) try e.value(i.b) else try e.whole(i.b, i.ty, signed);
            } else try e.out(.{
                .op = if (wide) .i64_const else .i32_const,
                .imm = if (wide or signed) ir.signExtend(i.imm, i.ty.bits()) else ir.zeroExtend(i.imm, i.ty.bits()),
            });
            try e.op(switch (cc) {
                .eq => if (wide) .i64_eq else .i32_eq,
                .ne => if (wide) .i64_ne else .i32_ne,
                .slt => if (wide) .i64_lt_s else .i32_lt_s,
                .sle => if (wide) .i64_le_s else .i32_le_s,
                .sgt => if (wide) .i64_gt_s else .i32_gt_s,
                .sge => if (wide) .i64_ge_s else .i32_ge_s,
                .ult => if (wide) .i64_lt_u else .i32_lt_u,
                .ule => if (wide) .i64_le_u else .i32_le_u,
                .ugt => if (wide) .i64_gt_u else .i32_gt_u,
                .uge => if (wide) .i64_ge_u else .i32_ge_u,
            });
        }
        fn floats(e: *Self, i: *const Inst, cc: ir.Cc) Fail!void {
            try e.value(i.a);
            try e.value(i.b);
            const double = i.ty == .f64;
            try e.op(switch (cc) {
                .eq => if (double) .f64_eq else .f32_eq,
                .ne => if (double) .f64_ne else .f32_ne,
                .ult => if (double) .f64_lt else .f32_lt,
                .ule => if (double) .f64_le else .f32_le,
                .ugt => if (double) .f64_gt else .f32_gt,
                .uge => if (double) .f64_ge else .f32_ge,
                else => return e.conf.no("a comparison of floats"),
            });
        }

        /// The base of a memory access, or all of an address; gives back the offset that is left
        /// for the instruction, which adds it without going around at the end of memory.
        fn address(e: *Self, i: *const Inst, whole_: bool) Fail!i64 {
            const f = e.f;
            const d = &f.insts[i.a];
            var off = i.imm;
            const free = !e.in[i.a];
            // Is the base an address by itself? Then an object begins there, and what comes on top is
            // inside of it. Otherwise it may be the sum of anything.
            var object = i.b == none;
            if (free and d.op == .slot) {
                try e.out(.{ .op = .local_get, .aux = e.frame.base });
                off += f.slots[d.aux].off + d.imm;
            } else if (free and d.op == .sym) {
                try e.out(.{ .op = .address, .aux = d.aux, .imm = d.imm + off });
                off = 0;
            } else if (free and d.op == .iconst) {
                try e.number(if (f.ptr == .i32) ir.signExtend(d.imm +% off, 32) else d.imm +% off);
                off = 0;
            } else {
                try e.value(i.a);
                object = object and switch (d.op) {
                    .param, .load, .call, .select, .frame => true,
                    else => false,
                };
            }
            if (i.b != none) {
                if (kind(f.typeOf(i.b)) != kind(f.ptr)) return e.conf.no("an index of another type");
                try e.value(i.b);
                if (i.scale != 0) {
                    try e.number(i.scale);
                    try e.op(e.word(.i32_shl, .i64_shl));
                }
                try e.op(e.word(.i32_add, .i64_add));
            }
            // No program has objects below this.
            const low = 1024;
            if (!whole_ and off >= 0 and off < @as(i64, if (object) 0x7fff_ffff else low)) return off;
            if (off != 0) {
                try e.number(if (f.ptr == .i32) ir.signExtend(off, 32) else off);
                try e.op(e.word(.i32_add, .i64_add));
            }
            return 0;
        }
        fn access(e: *Self, o: as.Op, size: u32, off: i64) Fail!void {
            try e.out(.{ .op = o, .aux = @ctz(size), .imm = off });
        }
        fn amount(e: *Self, i: *const Inst) Fail!void {
            if (i.b == none) return e.constant(if (i.ty == .i64) .i64 else .i32, i.imm & (i.ty.bits() - 1));
            try e.value(i.b);
            if (kind(e.f.typeOf(i.b)) == kind(i.ty)) return;
            try e.op(if (i.ty == .i64) .i64_extend_i32_u else .i32_wrap_i64);
        }

        /// Computes `v`; its result, if it has one, stays on the stack.
        fn expr(e: *Self, v: V) Fail!void {
            const f = e.f;
            const i = &f.insts[v];
            const ty = i.ty;
            const wide = ty == .i64;
            switch (i.op) {
                .iconst => try e.constant(ty, i.imm),
                .add, .sub, .mul, .@"and", .@"or", .xor, .udiv, .sdiv, .urem, .srem, .fadd, .fsub, .fmul, .fdiv => {
                    if (i.op == .sub and i.b == none and !ty.isVec()) {
                        // Shorter as often as not, and what other compilers write.
                        try e.value(i.a);
                        try e.constant(ty, 0 -% i.imm);
                        return e.op(if (wide) .i64_add else .i32_add);
                    }
                    try e.value(i.a);
                    try e.right(i);
                    try e.op(binary(i.op, ty) orelse return e.conf.no("an operation on this type"));
                },
                .shl, .shr, .sar => if (ty.isVec()) {
                    if (i.b != none) return e.conf.no("a shift of vectors");
                    try e.value(i.a);
                    try e.out(.{ .op = .i32_const, .imm = i.imm & (ty.elem().bits() - 1) });
                    try e.op(shift(i.op, ty.elem()) orelse return e.conf.no("a shift of vectors"));
                } else {
                    try e.value(i.a);
                    try e.amount(i);
                    try e.op(switch (i.op) {
                        .shl => if (wide) .i64_shl else .i32_shl,
                        .shr => if (wide) .i64_shr_u else .i32_shr_u,
                        else => if (wide) .i64_shr_s else .i32_shr_s,
                    });
                },
                .extr => {
                    // To the left by the smaller number of digits.
                    try e.value(i.a);
                    const left = i.imm > ty.bits() / 2;
                    try e.constant(ty, if (left) ty.bits() - i.imm else i.imm);
                    try e.op(if (left) (if (wide) .i64_rotl else .i32_rotl) else if (wide) .i64_rotr else .i32_rotr);
                },
                .neg => if (ty.isVec()) {
                    try e.value(i.a);
                    try e.op(switch (ty.elem()) {
                        .i8 => .i8x16_neg,
                        .i16 => .i16x8_neg,
                        .i32 => .i32x4_neg,
                        .i64 => .i64x2_neg,
                        .f32 => .f32x4_neg,
                        else => .f64x2_neg,
                    });
                } else {
                    try e.constant(ty, 0);
                    try e.value(i.a);
                    try e.op(if (wide) .i64_sub else .i32_sub);
                },
                .not => {
                    try e.value(i.a);
                    if (ty.isVec()) return e.op(.v128_not);
                    try e.constant(ty, -1);
                    try e.op(if (wide) .i64_xor else .i32_xor);
                },
                .clz, .ctz, .popcnt => {
                    try e.value(i.a);
                    try e.op(switch (i.op) {
                        .clz => if (wide) .i64_clz else .i32_clz,
                        .ctz => if (wide) .i64_ctz else .i32_ctz,
                        else => if (wide) .i64_popcnt else .i32_popcnt,
                    });
                },
                .fneg, .fabs, .fsqrt, .fround => {
                    try e.value(i.a);
                    try e.op(unary(i) orelse return e.conf.no("an operation on this type"));
                },
                .fmin, .fmax => {
                    try e.value(i.b);
                    try e.value(i.a);
                    try e.op(switch (ty) {
                        .v4f32 => if (i.op == .fmin) .f32x4_pmin else .f32x4_pmax,
                        .v2f64 => if (i.op == .fmin) .f64x2_pmin else .f64x2_pmax,
                        else => return e.conf.no("an operation on this type"),
                    });
                },
                .icmp => try e.compare(i, false, false),
                .fcmp => try e.floats(i, i.cc),
                .select => {
                    try e.value(i.b);
                    try e.value(i.c);
                    try e.condition(i.a, false);
                    try e.op(.select);
                },
                .zext => {
                    if (ty.isVec() or !i.from.isInt()) return e.conf.no("a conversion of vectors");
                    try e.whole(i.a, i.from, false);
                    if (wide) try e.op(.i64_extend_i32_u);
                },
                .sext => {
                    if (ty.isVec() or !i.from.isInt()) return e.conf.no("a conversion of vectors");
                    if (wide and i.from == .i32) {
                        try e.value(i.a);
                        return e.op(.i64_extend_i32_s);
                    }
                    if (wide and e.conf.sign_ext) {
                        try e.value(i.a);
                        try e.op(.i64_extend_i32_u);
                        return e.extend(i.from, .i64, true);
                    }
                    try e.whole(i.a, i.from, true);
                    if (wide) try e.op(.i64_extend_i32_s);
                },
                .trunc => {
                    if (ty.isVec() or i.from != .i64) return e.conf.no("a conversion of vectors");
                    try e.value(i.a);
                    try e.op(.i32_wrap_i64);
                },
                .bitcast => {
                    try e.value(i.a);
                    const from = f.typeOf(i.a);
                    try e.op(if (ty == .f32 and kind(from) == kind(.i32))
                        .f32_reinterpret_i32
                    else if (ty == .f64 and from == .i64)
                        .f64_reinterpret_i64
                    else if (kind(ty) == kind(.i32) and from == .f32)
                        .i32_reinterpret_f32
                    else if (wide and from == .f64)
                        .i64_reinterpret_f64
                    else
                        return e.conf.no("a change of type"));
                },
                .sitofp => {
                    try e.value(i.a);
                    try e.op(switch (ty) {
                        .f32 => if (i.from == .i64) .f32_convert_i64_s else .f32_convert_i32_s,
                        .f64 => if (i.from == .i64) .f64_convert_i64_s else .f64_convert_i32_s,
                        .v4f32 => if (i.from == .v4i32) .f32x4_convert_i32x4_s else return e.conf.no("a conversion of vectors"),
                        else => return e.conf.no("a conversion of vectors"),
                    });
                },
                .fptosi => {
                    try e.value(i.a);
                    const sat = e.conf.sat_convert;
                    const double = i.from == .f64;
                    try e.op(switch (ty) {
                        .i32 => if (double) (if (sat) .i32_trunc_sat_f64_s else .i32_trunc_f64_s) else if (sat) .i32_trunc_sat_f32_s else .i32_trunc_f32_s,
                        .i64 => if (double) (if (sat) .i64_trunc_sat_f64_s else .i64_trunc_f64_s) else if (sat) .i64_trunc_sat_f32_s else .i64_trunc_f32_s,
                        .v4i32 => if (i.from == .v4f32) .i32x4_trunc_sat_f32x4_s else return e.conf.no("a conversion of vectors"),
                        else => return e.conf.no("a conversion of vectors"),
                    });
                },
                .fpext, .fptrunc => {
                    if (ty.isVec()) return e.conf.no("a conversion of vectors");
                    try e.value(i.a);
                    if (kind(f.typeOf(i.a)) != kind(ty)) try e.op(if (ty == .f64) .f64_promote_f32 else .f32_demote_f64);
                },
                .splat => {
                    try e.value(i.a);
                    try e.op(switch (ty.elem()) {
                        .i8 => .i8x16_splat,
                        .i16 => .i16x8_splat,
                        .i32 => .i32x4_splat,
                        .i64 => .i64x2_splat,
                        .f32 => .f32x4_splat,
                        else => .f64x2_splat,
                    });
                },
                .extract => {
                    try e.value(i.a);
                    try e.out(.{ .op = switch (i.from.elem()) {
                        .i8 => .i8x16_extract_lane_u,
                        .i16 => .i16x8_extract_lane_u,
                        .i32 => .i32x4_extract_lane,
                        .i64 => .i64x2_extract_lane,
                        .f32 => .f32x4_extract_lane,
                        else => .f64x2_extract_lane,
                    }, .aux = @intCast(i.imm) });
                },
                .smin, .smax, .umin, .umax => {
                    try e.value(i.a);
                    try e.right(i);
                    const k: usize = switch (i.op) {
                        .smin => 0,
                        .umin => 1,
                        .smax => 2,
                        else => 3,
                    };
                    try e.op(switch (ty) {
                        .v16i8 => ([_]as.Op{ .i8x16_min_s, .i8x16_min_u, .i8x16_max_s, .i8x16_max_u })[k],
                        .v8i16 => ([_]as.Op{ .i16x8_min_s, .i16x8_min_u, .i16x8_max_s, .i16x8_max_u })[k],
                        .v4i32 => ([_]as.Op{ .i32x4_min_s, .i32x4_min_u, .i32x4_max_s, .i32x4_max_u })[k],
                        else => return e.conf.no("the smaller of two numbers"),
                    });
                },
                .mask => {
                    try e.value(i.a);
                    try e.right(i);
                    try e.op(switch (ty.elem()) {
                        .i8 => if (i.cc == .eq) .i8x16_eq else .i8x16_gt_s,
                        .i16 => if (i.cc == .eq) .i16x8_eq else .i16x8_gt_s,
                        .i32 => if (i.cc == .eq) .i32x4_eq else .i32x4_gt_s,
                        .i64 => if (i.cc == .eq) .i64x2_eq else .i64x2_gt_s,
                        .f32 => if (i.cc == .eq) .f32x4_eq else if (i.cc == .ult) .f32x4_lt else .f32x4_le,
                        else => if (i.cc == .eq) .f64x2_eq else if (i.cc == .ult) .f64x2_lt else .f64x2_le,
                    });
                },
                .blend => {
                    try e.value(i.b);
                    try e.value(i.c);
                    try e.value(i.a);
                    try e.op(.v128_bitselect);
                },

                .machine => {
                    const what = vector.opOf(i.imm);
                    if (what == .v128_const) {
                        const lo = &f.insts[i.a];
                        const hi = &f.insts[i.b];
                        if (lo.op != .iconst or hi.op != .iconst) return e.conf.no("a vector out of two numbers");
                        return e.out(.{ .op = what, .imm = lo.imm, .high = hi.imm });
                    }
                    for ([_]V{ i.a, i.b, i.c }) |x| if (x != none) try e.value(x);
                    switch (as.immOf(what)) {
                        .lane => try e.out(.{ .op = what, .aux = i.scale }),
                        .lanes => {
                            const x = vector.lanes(i);
                            try e.out(.{ .op = what, .imm = x[0], .high = x[1] });
                        },
                        else => try e.op(what),
                    }
                },
                .lea => _ = try e.address(i, true),
                .load => {
                    const off = try e.address(i, false);
                    const mem = if (i.from == .void) ty else i.from;
                    const size = mem.size();
                    const signed = i.flags.mark;
                    if (i.flags.ordered and e.conf.atomics and mem.isInt()) return e.access(switch (mem) {
                        .i8 => if (wide) .i64_atomic_load8_u else .i32_atomic_load8_u,
                        .i16 => if (wide) .i64_atomic_load16_u else .i32_atomic_load16_u,
                        .i32 => if (wide) .i64_atomic_load32_u else .i32_atomic_load,
                        else => .i64_atomic_load,
                    }, size, off);
                    try e.access(switch (mem) {
                        .i8 => if (wide) (if (signed) .i64_load8_s else .i64_load8_u) else if (signed) .i32_load8_s else .i32_load8_u,
                        .i16 => if (wide) (if (signed) .i64_load16_s else .i64_load16_u) else if (signed) .i32_load16_s else .i32_load16_u,
                        .i32 => if (wide) (if (signed) .i64_load32_s else .i64_load32_u) else .i32_load,
                        .i64 => .i64_load,
                        .f32 => .f32_load,
                        .f64 => .f64_load,
                        else => .v128_load,
                    }, size, off);
                },
                .store => {
                    const off = try e.address(i, false);
                    try e.value(i.c);
                    const whole64 = i.from == .i64;
                    if (i.flags.ordered and e.conf.atomics and ty.isInt()) return e.access(switch (ty) {
                        .i8 => if (whole64) .i64_atomic_store8 else .i32_atomic_store8,
                        .i16 => if (whole64) .i64_atomic_store16 else .i32_atomic_store16,
                        .i32 => if (whole64) .i64_atomic_store32 else .i32_atomic_store,
                        else => .i64_atomic_store,
                    }, ty.size(), off);
                    try e.access(switch (ty) {
                        .i8 => if (whole64) .i64_store8 else .i32_store8,
                        .i16 => if (whole64) .i64_store16 else .i32_store16,
                        .i32 => if (whole64) .i64_store32 else .i32_store,
                        .i64 => .i64_store,
                        .f32 => .f32_store,
                        .f64 => .f64_store,
                        else => .v128_store,
                    }, ty.size(), off);
                },
                .swap, .fetchadd => {
                    try e.value(i.a);
                    try e.value(i.c);
                    const add = i.op == .fetchadd;
                    try e.access(switch (ty) {
                        .i8 => if (add) .i32_atomic_rmw8_add_u else .i32_atomic_rmw8_xchg_u,
                        .i16 => if (add) .i32_atomic_rmw16_add_u else .i32_atomic_rmw16_xchg_u,
                        .i32 => if (add) .i32_atomic_rmw_add else .i32_atomic_rmw_xchg,
                        .i64 => if (add) .i64_atomic_rmw_add else .i64_atomic_rmw_xchg,
                        else => return e.conf.no("an atomic operation on this type"),
                    }, ty.size(), 0);
                },
                .cas => {
                    try e.value(i.a);
                    try e.value(i.c);
                    try e.value(i.b);
                    try e.access(switch (ty) {
                        .i8 => .i32_atomic_rmw8_cmpxchg_u,
                        .i16 => .i32_atomic_rmw16_cmpxchg_u,
                        .i32 => .i32_atomic_rmw_cmpxchg,
                        .i64 => .i64_atomic_rmw_cmpxchg,
                        else => return e.conf.no("an atomic operation on this type"),
                    }, ty.size(), 0);
                },
                .fence => try e.op(.atomic_fence),
                .memcpy, .memmove, .memset => {
                    // An address outside of memory traps even when nothing is done there.
                    const look = guarded(i) and !e.conf.len0;
                    if (look) {
                        try e.value(i.c);
                        if (f.ptr == .i64) {
                            try e.number(0);
                            try e.op(.i64_ne);
                        }
                        try e.op(.@"if");
                    }
                    try e.value(i.a);
                    try e.value(i.b);
                    if (i.c != none) try e.value(i.c) else try e.number(i.imm);
                    try e.op(if (i.op == .memset) .memory_fill else .memory_copy);
                    if (look) try e.op(.end);
                },
                .call => {
                    if (i.a == none and i.aux == e.conf.landing) return e.out(.{ .op = .local_get, .aux = e.frame.caught });
                    const ar = f.args(v);
                    var k: usize = 0;
                    while (k < ar.len) : (k += 2) try e.value(ar[k]);
                    if (i.a == none) return e.out(.{ .op = .call, .aux = i.aux });
                    try e.value(i.a);
                    if (f.ptr == .i64 and !e.conf.table64) try e.op(.i32_wrap_i64);
                    try e.out(.{ .op = .call_indirect, .aux = f.call(v).gp_clobber });
                },
                else => return e.conf.no(@tagName(i.op)),
            }
        }
    };
}

fn binary(op: ir.Op, ty: Ty) ?as.Op {
    return switch (ty) {
        .i8, .i16, .i32 => switch (op) {
            .add => .i32_add,
            .sub => .i32_sub,
            .mul => .i32_mul,
            .@"and" => .i32_and,
            .@"or" => .i32_or,
            .xor => .i32_xor,
            // Those of fewer bits have become these (`select.prepare`).
            .udiv => if (ty == .i32) .i32_div_u else null,
            .sdiv => if (ty == .i32) .i32_div_s else null,
            .urem => if (ty == .i32) .i32_rem_u else null,
            .srem => if (ty == .i32) .i32_rem_s else null,
            else => null,
        },
        .i64 => switch (op) {
            .add => .i64_add,
            .sub => .i64_sub,
            .mul => .i64_mul,
            .@"and" => .i64_and,
            .@"or" => .i64_or,
            .xor => .i64_xor,
            .udiv => .i64_div_u,
            .sdiv => .i64_div_s,
            .urem => .i64_rem_u,
            .srem => .i64_rem_s,
            else => null,
        },
        .f32 => switch (op) {
            .fadd => .f32_add,
            .fsub => .f32_sub,
            .fmul => .f32_mul,
            .fdiv => .f32_div,
            else => null,
        },
        .f64 => switch (op) {
            .fadd => .f64_add,
            .fsub => .f64_sub,
            .fmul => .f64_mul,
            .fdiv => .f64_div,
            else => null,
        },
        else => switch (op) {
            .@"and" => .v128_and,
            .@"or" => .v128_or,
            .xor => .v128_xor,
            .add => switch (ty) {
                .v16i8 => .i8x16_add,
                .v8i16 => .i16x8_add,
                .v4i32 => .i32x4_add,
                .v2i64 => .i64x2_add,
                else => null,
            },
            .sub => switch (ty) {
                .v16i8 => .i8x16_sub,
                .v8i16 => .i16x8_sub,
                .v4i32 => .i32x4_sub,
                .v2i64 => .i64x2_sub,
                else => null,
            },
            .mul => switch (ty) {
                .v8i16 => .i16x8_mul,
                .v4i32 => .i32x4_mul,
                .v2i64 => .i64x2_mul,
                else => null,
            },
            .fadd => if (ty == .v4f32) .f32x4_add else if (ty == .v2f64) .f64x2_add else null,
            .fsub => if (ty == .v4f32) .f32x4_sub else if (ty == .v2f64) .f64x2_sub else null,
            .fmul => if (ty == .v4f32) .f32x4_mul else if (ty == .v2f64) .f64x2_mul else null,
            .fdiv => if (ty == .v4f32) .f32x4_div else if (ty == .v2f64) .f64x2_div else null,
            else => null,
        },
    };
}
fn shift(op: ir.Op, e: Ty) ?as.Op {
    return switch (e) {
        .i8 => if (op == .shl) .i8x16_shl else if (op == .shr) .i8x16_shr_u else .i8x16_shr_s,
        .i16 => if (op == .shl) .i16x8_shl else if (op == .shr) .i16x8_shr_u else .i16x8_shr_s,
        .i32 => if (op == .shl) .i32x4_shl else if (op == .shr) .i32x4_shr_u else .i32x4_shr_s,
        .i64 => if (op == .shl) .i64x2_shl else if (op == .shr) .i64x2_shr_u else .i64x2_shr_s,
        else => null,
    };
}
fn unary(i: *const Inst) ?as.Op {
    const k: usize = switch (i.op) {
        .fneg => 0,
        .fabs => 1,
        .fsqrt => 2,
        // 1 down, 2 up, 3 towards zero
        else => 2 + @as(usize, @backingInt(i.cc)),
    };
    const all: [6]as.Op = switch (i.ty) {
        .f32 => .{ .f32_neg, .f32_abs, .f32_sqrt, .f32_floor, .f32_ceil, .f32_trunc },
        .f64 => .{ .f64_neg, .f64_abs, .f64_sqrt, .f64_floor, .f64_ceil, .f64_trunc },
        .v4f32 => .{ .f32x4_neg, .f32x4_abs, .f32x4_sqrt, .f32x4_floor, .f32x4_ceil, .f32x4_trunc },
        .v2f64 => .{ .f64x2_neg, .f64x2_abs, .f64x2_sqrt, .f64x2_floor, .f64x2_ceil, .f64x2_trunc },
        else => return null,
    };
    return if (k < all.len) all[k] else null;
}
