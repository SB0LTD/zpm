//! Recipes: how our own headers (`arm_neon.h`, `wasm_simd128.h`) say what a function of theirs is.
//!
//! Such a function is only declared, and its assembly label is `sig:` and a recipe:
//!
//!     int32x4_t vmlaq_n_s32(int32x4_t, int32x4_t, int32_t) __asm__("sig:dupr.4s 2;mla.4s 0 1 a");
//!
//! A front end that calls one hands the recipe and the arguments to `build`, which writes the
//! operations in place of the call. So there is nothing to inline, vectors stay in registers from one
//! function to the next, and an overload or an initializer in braces means what it says.
//!
//! Instructions stand behind each other with `;` between them, their operands behind their name:
//!
//!   0 to 9    an argument, A to Z the ones behind them. A struct of vectors counts as its vectors,
//!             one after the other.
//!   a to z    the value of the first, second, ... instruction that gave one; a0 to z0, a1 to z1
//!             those behind them
//!   #12       a number. An argument in the place of a number has to be a constant.
//!
//! The last value is the function's, unless `-> a b c` names several, for a struct.
//! An instruction is one of the processor's table (`op.machine`: `name.shape`, then its registers,
//! then its number), or one of these:
//!
//!   ldr.T p #n     the bytes at p + n: T is b, h, s, d or q, for 1 to 16 bytes, at any address; w is
//!                  4 bytes in a general register. Where a processor's loads of floats want an address
//!                  that is a multiple of 4 (`floats_aligned`), s and d go through such registers.
//!   str.T x p #n
//!   low x          the lower 8 bytes of 16, or 8 of a general register
//!   full x         8 bytes or fewer as 16, of which the upper ones are anything
//!   k.d H          8 bytes, and 16, in hexadecimal digits: the lower half first
//!   k.q L H
//!
//! A processor's table may know more names that stand for several instructions (`special`).
//!
//! Between the kinds of registers operands go by themselves.

const std = @import("std");
const ir = @import("ir.sig");
const Ty = ir.Ty;
const V = ir.V;

pub const prefix = "sig:";

/// What an operand is.
pub const Kind = enum {
    none,
    /// Any vector register, whatever is known of it.
    v,
    /// A vector register of which 4 bytes or fewer count: f32 in the IR.
    s,
    /// 8 bytes: f64
    d,
    /// 16 bytes: v16i8
    q,
    /// General registers of 4 and 8 bytes.
    w,
    x,

    pub fn ty(k: Kind) Ty {
        return switch (k) {
            .none => .void,
            .s => .f32,
            .d => .f64,
            .v, .q => .v16i8,
            .w => .i32,
            .x => .i64,
        };
    }
};

pub const Arg = struct {
    v: V,
    /// Of a constant.
    imm: ?i64 = null,
};

/// The recipe in a label, without what a front end or a system puts in front of it.
pub fn recipeOf(label: []const u8) ?[]const u8 {
    const x = if (label.len > 0 and label[0] == 1) label[1..] else label;
    return if (std.mem.startsWith(u8, x, prefix)) x[prefix.len..] else null;
}

pub const max_results = 4;
/// As many arguments a front end has to have room for.
pub const max_args = 20;
const max_values = 3 * 26;

/// `P`: the processor: `find(name) ?i64`, `describe(index)` with `result`, `args`, `numbers` (how
/// many it carries), and `number(index, [2]i64, sizes of the operands) ?u8`, which is `Inst.scale`.
/// `join_halves`: the index of 16 bytes out of two times 8. Perhaps `special(build, ctx, name,
/// operands) !?V`, asked before the table: null when the name is not its own.
/// `ctx`: `add(ir.Inst) !V` puts an operation behind the others.
pub fn For(comptime P: type) type {
    return struct {
        const Self = @This();

        f: *const ir.Func,
        args: []const Arg,
        values: [max_values]V = undefined,
        n: usize = 0,
        /// What is wrong when `build` returns `error.Unsupported`.
        problem: []const u8 = "these operands",

        /// Returns how many of `out` are set; 0: the function gives nothing.
        pub fn build(e: *Self, ctx: anytype, recipe: []const u8, out: *[max_results]V) !usize {
            var steps = std.mem.splitScalar(u8, recipe, ';');
            var last: V = ir.none;
            while (steps.next()) |text| {
                var it = std.mem.tokenizeScalar(u8, text, ' ');
                const name = it.next() orelse continue;
                if (std.mem.eql(u8, name, "->")) {
                    var k: usize = 0;
                    while (it.next()) |w| : (k += 1) {
                        if (k == out.len) return error.Unsupported;
                        out[k] = try e.value(w);
                    }
                    return k;
                }
                last = try e.step(ctx, name, &it) orelse {
                    last = ir.none;
                    continue;
                };
                if (e.n == max_values) return error.Unsupported;
                e.values[e.n] = last;
                e.n += 1;
            }
            if (last == ir.none) return 0;
            out[0] = last;
            return 1;
        }

        /// The argument that a digit or a capital letter stands for.
        fn argument(e: *const Self, c: u8) ?*const Arg {
            const k: usize = switch (c) {
                '0'...'9' => c - '0',
                'A'...'Z' => c - 'A' + 10,
                else => return null,
            };
            return if (k < e.args.len) &e.args[k] else null;
        }
        pub fn value(e: *Self, w: []const u8) error{Unsupported}!V {
            if (w.len == 0 or w.len > 2) return error.Unsupported;
            if (w.len == 1 and w[0] < 'a') return if (e.argument(w[0])) |x| x.v else error.Unsupported;
            if (w[0] < 'a' or w[0] > 'z' or (w.len == 2 and (w[1] < '0' or w[1] > '1'))) return error.Unsupported;
            const j: usize = @as(usize, w[0] - 'a') + if (w.len == 1) @as(usize, 0) else 26 * (@as(usize, w[1] - '0') + 1);
            return if (j < e.n) e.values[j] else error.Unsupported;
        }
        pub fn number(e: *Self, w: []const u8) error{Unsupported}!i64 {
            if (w.len > 1 and w[0] == '#') return std.fmt.parseInt(i64, w[1..], 10) catch error.Unsupported;
            if (w.len != 1) return error.Unsupported;
            const x = e.argument(w[0]) orelse return error.Unsupported;
            return x.imm orelse {
                e.problem = "a number here that is no constant";
                return error.Unsupported;
            };
        }

        fn step(e: *Self, ctx: anytype, name: []const u8, it: anytype) !?V {
            const eql = std.mem.eql;
            if (eql(u8, name, "low") or eql(u8, name, "full")) {
                const x = try e.value(it.next() orelse return error.Unsupported);
                const to: Ty = if (name[0] == 'l') .f64 else .v16i8;
                const from = e.f.typeOf(x);
                if (from == to) return x;
                if (to == .f64 and from == .i64) return try e.coerce(ctx, x, .d);
                if (!from.isSse()) return error.Unsupported;
                return try ctx.add(.{ .op = .bitcast, .ty = to, .from = from, .a = x });
            }
            if (eql(u8, name, "k.d")) return try half(ctx, it.next());
            if (eql(u8, name, "k.q")) {
                const lo = try half(ctx, it.next());
                const hi = try half(ctx, it.next());
                return try e.machine(ctx, P.join_halves, .{ lo, hi, ir.none }, 0);
            }
            if (std.mem.startsWith(u8, name, "ldr.") and name.len == 5) {
                const ty = try access(name[4]);
                const p = try e.value(it.next() orelse return error.Unsupported);
                const off = try e.number(it.next() orelse return error.Unsupported);
                if (comptime @hasDecl(P, "floats_aligned")) if (ty == .f32 or ty == .f64) {
                    const lo = try ctx.add(.{ .op = .load, .ty = .i32, .a = p, .imm = off });
                    if (ty == .f32) return try e.coerce(ctx, lo, .s);
                    const hi = try ctx.add(.{ .op = .load, .ty = .i32, .a = p, .imm = off + 4 });
                    return try e.machine(ctx, P.join_words, .{ lo, hi, ir.none }, 0);
                };
                return try ctx.add(.{ .op = .load, .ty = ty, .a = p, .imm = off });
            }
            if (std.mem.startsWith(u8, name, "str.") and name.len == 5) {
                const ty = try access(name[4]);
                var x = try e.value(it.next() orelse return error.Unsupported);
                const p = try e.value(it.next() orelse return error.Unsupported);
                const off = try e.number(it.next() orelse return error.Unsupported);
                const from = e.f.typeOf(x);
                if (ty.isInt()) {
                    if (from.isSse()) x = try e.coerce(ctx, x, .w);
                    const is = e.f.typeOf(x);
                    if (is != ty) x = try ctx.add(.{ .op = .trunc, .ty = ty, .from = is, .a = x });
                } else x = try e.coerce(ctx, x, switch (ty) {
                    .f32 => .s,
                    .f64 => .d,
                    else => .q,
                });
                if (comptime @hasDecl(P, "floats_aligned")) if (ty == .f32 or ty == .f64) {
                    const words: u8 = if (ty == .f32) 1 else 2;
                    for (0..words) |k| {
                        const w = if (ty == .f32) try e.coerce(ctx, x, .w) else try e.machine(ctx, P.get_word, .{ x, ir.none, ir.none }, @intCast(k));
                        _ = try ctx.add(.{ .op = .store, .ty = .i32, .a = p, .c = w, .imm = off + 4 * @as(i64, @intCast(k)) });
                    }
                    return null;
                };
                _ = try ctx.add(.{ .op = .store, .ty = ty, .a = p, .c = x, .imm = off });
                return null;
            }
            if (@hasDecl(P, "special")) if (try P.special(e, ctx, name, it)) |v| return v;
            const i = P.find(name) orelse return error.Unsupported;
            const x = P.describe(i);
            var regs: [3]V = @splat(ir.none);
            var sizes: [3]u32 = @splat(0);
            for (x.args, &regs, &sizes) |k, *r, *size| {
                if (k == .none) continue;
                r.* = try e.coerce(ctx, try e.value(it.next() orelse return error.Unsupported), k);
                size.* = e.f.typeOf(r.*).size();
            }
            var numbers: [2]i64 = .{ 0, 0 };
            for (numbers[0..x.numbers]) |*k| k.* = try e.number(it.next() orelse return error.Unsupported);
            if (it.next() != null) return error.Unsupported;
            const code = P.number(i, numbers, sizes) orelse {
                e.problem = "this number, which the instruction cannot hold";
                return error.Unsupported;
            };
            return try e.machine(ctx, i, regs, code);
        }

        fn machine(e: *Self, ctx: anytype, i: i64, regs: [3]V, code: u8) !V {
            _ = e;
            return ctx.add(.{ .op = .machine, .ty = P.describe(i).result.ty(), .a = regs[0], .b = regs[1], .c = regs[2], .imm = i, .scale = code });
        }

        fn half(ctx: anytype, w: ?[]const u8) !V {
            const x = std.fmt.parseInt(u64, w orelse return error.Unsupported, 16) catch return error.Unsupported;
            return ctx.add(.{ .op = .iconst, .ty = .f64, .imm = @bitCast(x) });
        }
        fn access(c: u8) error{Unsupported}!Ty {
            return switch (c) {
                'b' => .i8,
                'h' => .i16,
                's' => .f32,
                'w' => .i32,
                'd' => .f64,
                'q' => .v16i8,
                else => error.Unsupported,
            };
        }

        /// `x` in a register of the kind `k`.
        pub fn coerce(e: *Self, ctx: anytype, x: V, k: Kind) !V {
            const t = e.f.typeOf(x);
            switch (k) {
                .none => return error.Unsupported,
                .v => if (t.isSse()) return x,
                .q => if (t.isVec() and t.size() == 16) {
                    if (t == .v16i8) return x;
                    return ctx.add(.{ .op = .bitcast, .ty = .v16i8, .from = t, .a = x });
                },
                else => if (t == k.ty()) return x,
            }
            switch (t) {
                // What is above the bits of a narrow number does not count, but be exact.
                .i8, .i16 => {
                    if (k == .x or k == .d or k == .q) return error.Unsupported;
                    const y = try ctx.add(.{ .op = .zext, .ty = .i32, .from = t, .a = x });
                    return if (k == .w) y else ctx.add(.{ .op = .bitcast, .ty = .f32, .from = .i32, .a = y });
                },
                .i32 => if (k == .s or k == .v) return ctx.add(.{ .op = .bitcast, .ty = .f32, .from = t, .a = x }),
                .i64 => if (k == .d or k == .v) return ctx.add(.{ .op = .bitcast, .ty = .f64, .from = t, .a = x }),
                .f32 => if (k == .w) return ctx.add(.{ .op = .bitcast, .ty = .i32, .from = t, .a = x }),
                .f64 => if (k == .x) return ctx.add(.{ .op = .bitcast, .ty = .i64, .from = t, .a = x }),
                else => {},
            }
            return error.Unsupported;
        }
    };
}
