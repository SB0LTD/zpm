//! What C and C++ do with vectors on an x86, for both front ends: the `__builtin_ia32_*` of
//! x86_builtins.sig, and the operators, shuffles and conversions of vectors.
//!
//! A vector is one value of the IR here whatever its elements are: `.i16` for 2 bytes, `.f32` for 4,
//! `.f64` for 8, `.v2i64` for 16, `.v4i64` for 32. The front ends load and store them whole, so that mem2reg.sig keeps
//! them in registers. What this file has no good instructions for gives null; the front end then
//! goes element by element, as on other processors.
//!
//! `Builtin.how` is a small language:
//!
//!     name(x, y, z; imm !round)     the instruction of that name in x86_rows.sig
//!     name.1(...)                   on vectors of 32 bytes (0: 16, 2: 64); without: the widest type of the signature
//!     name?0(...)                   0 or 1 by its flags: 0 equal, 1 below, 2 above
//!     0 to 9                        an argument
//!     z                             a vector of zeros
//!     i3, 7                         as `imm`: argument 3, which is a constant; the number 7
//!     !4                            argument 4 says how to round: 4 as always, 8 and up: as its lowest bits say
//!     gand(3, x)                    x and the mask in argument 3
//!     bit0(x)                       the lowest bit of x
//!     @word more                    code of its own, in `special`

const std = @import("std");
const ir = @import("ir.sig");
const vector = @import("x86_vector.sig");
const select = @import("select.sig");
const features = @import("x86_features.sig");
const table = @import("x86_builtins.sig");
const V = ir.V;
const Ty = ir.Ty;
const Loc = ir.Loc;
const none = ir.none;

pub const Builtin = table.Builtin;
pub const Feature = features.Feature;

// ---- features ----

pub const Set = struct {
    bits: u128 = 0,

    pub fn has(s: Set, f: Feature) bool {
        return (s.bits >> @backingInt(f)) & 1 != 0;
    }
    pub fn add(s: *Set, f: Feature) void {
        if (s.has(f)) return;
        s.bits |= @as(u128, 1) << @backingInt(f);
        for (features.implied) |i| if (i.x == f) for (i.y) |y| s.add(y);
    }
    /// And what cannot be without it.
    pub fn remove(s: *Set, f: Feature) void {
        if (!s.has(f)) return;
        s.bits &= ~(@as(u128, 1) << @backingInt(f));
        for (features.implied) |i| for (i.y) |y| if (y == f) s.remove(i.x);
    }
    /// Every feature of `x` is there.
    pub fn covers(s: Set, x: Set) bool {
        return x.bits & ~s.bits == 0;
    }
    /// One of `x` that is not there.
    pub fn lacks(s: Set, x: Set) ?Feature {
        const m = x.bits & ~s.bits;
        return if (m == 0) null else @fromBackingInt(@as(u7, @intCast(@ctz(m))));
    }
    /// A name as in `target("...")` or of the compiler's own list.
    pub fn named(name: []const u8) ?Feature {
        for (std.enums.values(Feature)) |f| if (alike(@tagName(f), name)) return f;
        // Other names of the same.
        if (alike(name, "pclmulqdq")) return .pclmul;
        if (alike(name, "abm")) return .lzcnt;
        return null;
    }
    fn alike(a: []const u8, b: []const u8) bool {
        if (a.len != b.len) return false;
        for (a, b) |x, y| if (x != y and !(x == '_' and (y == '.' or y == '-'))) return false;
        return true;
    }

    /// What `target("text")` makes of `s`. null: `wrong` is the part nobody knows.
    pub fn target(s0: Set, text: []const u8, wrong: *[]const u8) ?Set {
        var s = s0;
        // The processor counts first, wherever it stands.
        var it = std.mem.splitScalar(u8, text, ',');
        while (it.next()) |x0| {
            const x = std.mem.trim(u8, x0, " \t");
            if (!std.mem.startsWith(u8, x, "arch=")) continue;
            s.bits = for (&features.cpus) |*c| {
                if (std.mem.eql(u8, c.name, x[5..])) break c.set;
            } else {
                wrong.* = x;
                return null;
            };
        }
        it = std.mem.splitScalar(u8, text, ',');
        while (it.next()) |x0| {
            const x = std.mem.trim(u8, x0, " \t");
            // How fast, not what.
            if (x.len == 0 or std.mem.startsWith(u8, x, "arch=") or std.mem.startsWith(u8, x, "tune=") or std.mem.startsWith(u8, x, "prefer-vector-width=")) continue;
            const off = std.mem.startsWith(u8, x, "no-");
            const name = if (off) x[3..] else x;
            // Vectors of 64 bytes come with AVX-512 now.
            if (std.mem.eql(u8, name, "evex512")) continue;
            const f = named(name) orelse {
                wrong.* = x;
                return null;
            };
            if (off) s.remove(f) else s.add(f);
        }
        return s;
    }
    /// What the code generators want to know.
    pub fn generator(s: Set) select.Features {
        return .{
            .avx = s.has(.avx),
            .avx2 = s.has(.avx2),
            .fma = s.has(.fma),
            .sse41 = s.has(.sse4_1),
            .bmi2 = s.has(.bmi2),
            .popcnt = s.has(.popcnt),
            .lzcnt = s.has(.lzcnt),
            .bmi = s.has(.bmi),
        };
    }
};

/// Features as people write them, for errors: `sse4_1,avx512vl` is `sse4.1,avx512vl`.
pub fn spelled(names: []const u8, buf: *[96]u8) []const u8 {
    const n = @min(names.len, buf.len);
    var word: usize = 0;
    for (names[0..n], buf[0..n], 0..) |c, *o, i| {
        if (c == ',' or c == '|') word = i + 1;
        const from = names[word..];
        const dot = std.mem.startsWith(u8, from, "sse4_") or std.mem.startsWith(u8, from, "avx10_");
        o.* = if (c != '_') c else if (dot) '.' else '-';
    }
    return buf[0..n];
}

/// Whether a function with `s` may use what needs `needs`.
pub fn allows(s: Set, needs: []const u8) bool {
    var ways = std.mem.splitScalar(u8, needs, '|');
    while (ways.next()) |way| {
        var all = true;
        var it = std.mem.splitScalar(u8, way, ',');
        while (it.next()) |x| if (x.len != 0) {
            const f = Set.named(x) orelse return false;
            if (!s.has(f)) all = false;
        };
        if (all) return true;
    }
    return false;
}

// ---- signatures ----

pub const Type = struct {
    kind: enum { void, int, flt, half, bf },
    /// Of one element; 0: a pointer's, `long`'s or `size_t`'s.
    size: u8 = 0,
    signed: bool = true,
    /// 0: no vector.
    lanes: u16 = 0,
    ptr: bool = false,
    to_const: bool = false,
    /// It has to be a constant.
    constant: bool = false,
    /// C's `char`, `long` (`size` 0) and `long long`, which are not what their size says.
    char: bool = false,
    long: bool = false,

    pub fn bytes(t: Type) u32 {
        return if (t.lanes == 0) t.size else @as(u32, t.lanes) * t.size;
    }
};
pub const Sig = struct {
    text: []const u8,
    pos: usize = 0,

    /// The result first, then the arguments.
    pub fn next(s: *Sig) ?Type {
        var t: Type = .{ .kind = .void };
        var big = false;
        var sign: ?bool = null;
        while (s.pos < s.text.len) {
            const c = s.text[s.pos];
            s.pos += 1;
            switch (c) {
                'I' => t.constant = true,
                'U' => sign = false,
                'S' => sign = true,
                'O', 'W' => big = true,
                // Twice: `long long`.
                'L' => if (t.long) {
                    big = true;
                    t.long = false;
                } else {
                    t.long = true;
                },
                'V' => while (s.pos < s.text.len and s.text[s.pos] >= '0' and s.text[s.pos] <= '9') : (s.pos += 1) {
                    t.lanes = t.lanes * 10 + (s.text[s.pos] - '0');
                },
                else => {
                    switch (c) {
                        'c' => {
                            t.kind = .int;
                            t.size = 1;
                            t.char = sign == null;
                        },
                        's' => {
                            t.kind = .int;
                            t.size = 2;
                        },
                        'i' => {
                            t.kind = .int;
                            t.size = if (big) 8 else if (t.long) 0 else 4;
                        },
                        'z' => {
                            t.kind = .int;
                            sign = false;
                        },
                        'f' => {
                            t.kind = .flt;
                            t.size = 4;
                        },
                        'd' => {
                            t.kind = .flt;
                            t.size = 8;
                        },
                        'x' => {
                            t.kind = .half;
                            t.size = 2;
                        },
                        'y' => {
                            t.kind = .bf;
                            t.size = 2;
                        },
                        else => {},
                    }
                    t.signed = sign orelse true;
                    while (s.pos < s.text.len) : (s.pos += 1) switch (s.text[s.pos]) {
                        '*' => t.ptr = true,
                        'C' => t.to_const = true,
                        'D' => {},
                        else => break,
                    };
                    return t;
                },
            }
        }
        return null;
    }
};

/// `name` without `__builtin_ia32_`.
pub fn find(name: []const u8) ?*const Builtin {
    var lo: usize = 0;
    var hi: usize = table.builtins.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        switch (std.mem.order(u8, table.builtins[mid].name, name)) {
            .eq => return &table.builtins[mid],
            .lt => lo = mid + 1,
            .gt => hi = mid,
        }
    }
    return null;
}
/// The functions that the headers only declare: `_mm_pause` and the like are instructions.
pub fn library(name: []const u8) ?*const Builtin {
    const list = [_][2][]const u8{
        .{ "_mm_sfence", "sfence" },
        .{ "_mm_lfence", "lfence" },
        .{ "_mm_mfence", "mfence" },
        .{ "_mm_pause", "pause" },
        .{ "_mm_clflush", "clflush" },
        .{ "_mm_getcsr", "stmxcsr" },
        .{ "_mm_setcsr", "ldmxcsr" },
    };
    if (!std.mem.startsWith(u8, name, "_mm_")) return null;
    for (list) |x| if (std.mem.eql(u8, x[0], name)) return find(x[1]);
    return null;
}

/// The bits `__builtin_cpu_supports` looks at in compiler-rt's `__cpu_model` (word 0) and
/// `__cpu_features2` (words 1 to 3).
pub fn cpuBit(name: []const u8) ?u32 {
    for (cpu_bits, 0..) |x, i| if (x.len != 0 and std.mem.eql(u8, x, name)) return @intCast(i);
    return null;
}
const cpu_bits = [_][]const u8{
    "cmov", "mmx", "popcnt", "sse", "sse2", "sse3", "ssse3", "sse4.1",
    "sse4.2", "avx", "avx2", "sse4a", "fma4", "xop", "fma", "avx512f",
    "bmi", "bmi2", "aes", "pclmul", "avx512vl", "avx512bw", "avx512dq", "avx512cd",
    "avx512er", "avx512pf", "avx512vbmi", "avx512ifma", "avx5124vnniw", "avx5124fmaps", "avx512vpopcntdq", "avx512vbmi2",
    "gfni", "vpclmulqdq", "avx512vnni", "avx512bitalg", "avx512bf16", "avx512vp2intersect", "", "",
    "adx", "abm", "cldemote", "clflushopt", "clwb", "", "cx16", "cx8",
    "", "f16c", "fsgsbase", "fxsr", "", "", "sahf", "lm",
    "", "lzcnt", "movbe", "movdir64b", "movdiri", "mwaitx", "osxsave", "",
    "pku", "", "prfchw", "", "rdpid", "rdrnd", "rdseed", "rtm",
    "serialize", "", "sha", "shstk", "tbm", "tsxldtrk", "vaes", "waitpkg",
    "", "xsave", "xsavec", "xsaveopt", "xsaves", "amx-tile", "amx-int8", "amx-bf16",
    "", "", "", "", "", "avxvnni", "avx512fp16", "x86-64",
    "x86-64-v2", "x86-64-v3", "x86-64-v4",
};

pub const Round = union(enum) { none, imm: i64 };

/// One element.
pub const Lane = struct {
    size: u8,
    kind: enum { int, flt, half } = .int,
    signed: bool = true,

    pub fn ty(x: Lane) Ty {
        if (x.kind == .flt) return if (x.size == 4) .f32 else .f64;
        return .int(x.size);
    }
};
pub const Binary = enum { add, sub, mul, div, @"and", @"or", xor, shl, shr, eq, ne, lt, le, gt, ge, min, max, add_sat, sub_sat };
pub const Unary = enum { not, neg, abs, sqrt, popcount };

/// The type of a vector's value.
pub fn whole(bytes: u32) ?Ty {
    return switch (bytes) {
        2 => .i16,
        4 => .f32,
        8 => .f64,
        16 => .v2i64,
        32 => .v4i64,
        else => null,
    };
}

/// `L`: the front end's builder. It has add, con, bin, binc, conv, cmp, cmpc, sel, load, store, temp,
/// addr and blob, and `m.constant` for bytes in memory. `Err` has `Unsupported`.
pub fn For(comptime L: type, comptime Err: type) type {
    return struct {
        l: *L,
        set: Set,
        /// 64-bit mode.
        long: bool,
        /// Set with `error.Unsupported`: what to tell.
        why: ?[]const u8 = null,

        const X = @This();
        const Op3 = [3]V;
        const Opt = struct { imm: i64 = 0, len: u2 = 0, round: u3 = 0, cond: u2 = 0, ty: Ty = .void, evex: bool = false };

        fn avx(x: *const X) bool {
            return x.set.has(.avx);
        }
        fn avx2(x: *const X) bool {
            return x.set.has(.avx2);
        }
        fn sse41(x: *const X) bool {
            return x.set.has(.sse4_1);
        }
        fn refuse(x: *X, why: []const u8) error{Unsupported} {
            x.why = why;
            return error.Unsupported;
        }

        /// One instruction.
        fn op(x: *X, name: []const u8, v: Op3, o: Opt) Err!V {
            const n = vector.find(name) orelse return x.refuse("this instruction");
            const row = &vector.rows[n];
            if (o.len == 2) return x.refuse("vectors of 64 bytes");
            if (row.long and !x.long) return x.refuse("this on a processor of 32 bits");
            const w: vector.Which = .{ .row = n, .len = o.len, .round = o.round, .cond = o.cond, .evex = o.evex };
            const lanes = (@as(u32, 16) << o.len) / row.lane;
            const ty: Ty = if (o.ty != .void) o.ty else if (row.gp != .void) row.gp else switch (row.form) {
                .flags => .i32,
                .tok, .tok1 => if (lanes > 32) .i64 else .i32,
                else => if (o.len == 0) .v2i64 else .v4i64,
            };
            return x.l.add(.{ .op = .x86, .ty = ty, .a = v[0], .b = v[1], .c = v[2], .aux = w.bits(), .imm = o.imm });
        }
        fn op1(x: *X, name: []const u8, a: V, len: u2) Err!V {
            return x.op(name, .{ a, none, none }, .{ .len = len });
        }
        fn op2(x: *X, name: []const u8, a: V, b: V, len: u2) Err!V {
            return x.op(name, .{ a, b, none }, .{ .len = len });
        }
        fn opi(x: *X, name: []const u8, a: V, imm: i64, len: u2) Err!V {
            return x.op(name, .{ a, none, none }, .{ .len = len, .imm = imm });
        }
        fn op2i(x: *X, name: []const u8, a: V, b: V, imm: i64, len: u2) Err!V {
            return x.op(name, .{ a, b, none }, .{ .len = len, .imm = imm });
        }
        fn zero(x: *X, len: u2) Err!V {
            return x.l.con(if (len == 0) .v2i64 else .v4i64, 0);
        }
        fn isZero(x: *const X, v: V) bool {
            const i = &x.l.f.insts[v];
            return i.op == .iconst and i.imm == 0;
        }
        /// The same register as a value of another type.
        pub fn as(x: *X, v: V, ty: Ty) Err!V {
            if (x.l.f.insts[v].ty == ty) return v;
            if (x.isZero(v)) return x.l.con(ty, 0);
            return x.op("movaps", .{ v, none, none }, .{ .ty = ty });
        }
        /// A small vector in a vector register.
        fn full(x: *X, v: V) Err!V {
            const ty = x.l.f.typeOf(v);
            if (ty.isSse()) return v;
            return x.op1("movdx", try x.fit(v, .i32, false), 0);
        }
        /// The first `bytes` bytes, as `whole` says.
        pub fn low(x: *X, v: V, bytes: u32) Err!V {
            const ty = whole(bytes) orelse return error.Unsupported;
            if (ty.isSse()) return x.as(v, ty);
            return x.fit(try x.op1("movdr", v, 0), ty, false);
        }
        fn constant(x: *X, b: []const u8) Err!V {
            const p = try x.l.add(.{ .op = .sym, .ty = x.l.ptr, .aux = try x.l.m.constant(b, @intCast(b.len)) });
            return x.l.load(if (b.len == 32) .v4i64 else .v2i64, .{ .p = p }, false);
        }
        fn size(x: *const X, v: V) u32 {
            return x.l.f.typeOf(v).size();
        }

        // ---- integers in general registers ----

        /// To an integer of `ty`; the new bits are the sign's or 0.
        fn fit(x: *X, v: V, ty: Ty, signed: bool) Err!V {
            const from = x.l.f.typeOf(v);
            if (from == ty) return v;
            if (from.size() > ty.size()) return x.l.conv(.trunc, ty, from, v);
            return x.l.conv(if (signed) .sext else .zext, ty, from, v);
        }

        // ---- elements ----

        /// Element 0 of a vector from a number; the others are 0 for integers, anything for floats.
        fn fromLane(x: *X, v: V, e: Lane) Err!V {
            if (x.l.f.constOf(v)) |c| if (c == 0) return x.zero(0);
            if (e.kind == .flt) return x.as(v, .v2i64);
            if (e.size == 8) return x.as(try x.l.conv(.bitcast, .f64, .i64, v), .v2i64);
            return x.op1("movdx", try x.fit(v, .i32, false), 0);
        }
        pub fn splat(x: *X, v: V, e: Lane, bytes: u32) Err!V {
            const len: u2 = if (bytes == 32) 1 else 0;
            if (x.l.f.insts[v].op == .iconst and x.l.f.insts[v].imm == 0) return x.zero(len);
            var a = try x.fromLane(v, e);
            if (x.avx2() and !(e.size >= 4 and len == 0)) {
                const name = if (e.kind == .flt) (if (e.size == 4) "broadcastss" else "broadcastsd") else switch (e.size) {
                    1 => "pbroadcastb",
                    2 => "pbroadcastw",
                    4 => "pbroadcastd",
                    else => "pbroadcastq",
                };
                return x.op1(name, a, len);
            }
            switch (e.size) {
                1 => if (x.set.has(.ssse3)) {
                    a = try x.op2("pshufb", a, try x.zero(0), 0);
                } else {
                    a = try x.op2("punpcklbw", a, a, 0);
                    a = try x.opi("pshufd", try x.opi("pshuflw", a, 0, 0), 0, 0);
                },
                2 => a = try x.opi("pshufd", try x.opi("pshuflw", a, 0, 0), 0, 0),
                4 => a = if (e.kind == .flt) try x.op2i("shufps", a, a, 0, 0) else try x.opi("pshufd", a, 0, 0),
                else => a = try x.op2(if (e.kind == .flt) "unpcklpd" else "punpcklqdq", a, a, 0),
            }
            if (len == 1) return x.op2i("insertf128", a, a, 1, 1);
            return a;
        }

        /// Element `k` as a number of the element's type.
        pub fn extract(x: *X, v0: V, k0: u32, e: Lane) Err!V {
            var v = v0;
            var k = k0;
            const half = 16 / @as(u32, e.size);
            if (k >= half) {
                v = try x.op("extractf128", .{ v, none, none }, .{ .len = 1, .imm = 1, .ty = .v2i64 });
                k -= half;
            }
            switch (e.size) {
                1 => {
                    if (k == 0) return x.fit(try x.op1("movdr", v, 0), .i8, false);
                    if (x.sse41()) return x.fit(try x.opi("pextrb", v, k, 0), .i8, false);
                    const w = try x.opi("pextrw", v, k / 2, 0);
                    return x.fit(if (k & 1 != 0) try x.l.binc(.shr, .i32, w, 8) else w, .i8, false);
                },
                2 => return x.fit(try x.opi("pextrw", v, k, 0), .i16, false),
                4 => {
                    const t = if (k == 0) v else if (e.kind == .flt and !x.avx()) try x.opi("pshufd", v, k, 0) else if (e.kind == .flt) try x.op2i("shufps", v, v, k, 0) else try x.opi("pshufd", v, k, 0);
                    return if (e.kind == .flt) x.as(t, .f32) else x.op1("movdr", t, 0);
                },
                else => {
                    const t = try x.as(if (k == 0) v else try x.op2("unpckhpd", v, v, 0), .f64);
                    return if (e.kind == .flt) t else x.l.conv(.bitcast, .i64, .f64, t);
                },
            }
        }
        /// `v` with the number `n` as element `k`.
        pub fn insert(x: *X, v: V, n: V, k: u32, e: Lane) Err!V {
            const half = 16 / @as(u32, e.size);
            if (x.size(v) == 32) {
                const up: i64 = @intFromBool(k >= half);
                const part = if (up == 1) try x.op("extractf128", .{ v, none, none }, .{ .len = 1, .imm = 1, .ty = .v2i64 }) else try x.as(v, .v2i64);
                return x.op2i("insertf128", v, try x.insert(part, n, k % half, e), up, 1);
            }
            switch (e.size) {
                1 => {
                    const g = try x.fit(n, .i32, false);
                    if (x.sse41()) return x.op2i("pinsrb", v, g, k, 0);
                    const old = try x.opi("pextrw", v, k / 2, 0);
                    const w = if (k & 1 != 0)
                        try x.l.bin(.@"or", .i32, try x.l.binc(.@"and", .i32, old, 0xff), try x.l.binc(.shl, .i32, g, 8))
                    else
                        try x.l.bin(.@"or", .i32, try x.l.binc(.@"and", .i32, old, 0xff00), g);
                    return x.op2i("pinsrw", v, w, k / 2, 0);
                },
                2 => return x.op2i("pinsrw", v, try x.fit(n, .i32, false), k, 0),
                4 => {
                    if (k == 0) return x.op2("movss", v, try x.fromLane(n, e), 0);
                    if (e.kind == .flt) if (x.sse41()) return x.op2i("insertps", v, try x.as(n, .v2i64), k << 4, 0);
                    const g = if (e.kind == .flt) try x.l.conv(.bitcast, .i32, .f32, n) else n;
                    if (x.sse41()) return x.op2i("pinsrd", v, g, k, 0);
                    const a = try x.op2i("pinsrw", v, g, 2 * k, 0);
                    return x.op2i("pinsrw", a, try x.l.binc(.shr, .i32, g, 16), 2 * k + 1, 0);
                },
                else => {
                    const f = if (e.kind == .flt) try x.as(n, .v2i64) else try x.as(try x.l.conv(.bitcast, .f64, .i64, n), .v2i64);
                    return x.op2(if (k == 0) "movsd" else "unpcklpd", v, f, 0);
                },
            }
        }

        /// Whether two values were computed alike, with nothing in between that could change memory.
        fn same(x: *const X, a: V, b: V, depth: u32) bool {
            if (a == b) return true;
            const f = x.l.f;
            const i = &f.insts[a];
            const j = &f.insts[b];
            if (depth > 6 or i.op != j.op or i.ty != j.ty or i.from != j.from or i.imm != j.imm or i.aux != j.aux) return false;
            switch (i.op) {
                .iconst, .slot, .sym => return true,
                .load => {
                    if (i.flags.@"volatile" or j.flags.@"volatile" or i.b != none or j.b != none or i.block != j.block) return false;
                    var v = f.insts[a].next;
                    while (v != b) : (v = f.insts[v].next) {
                        if (v == none) return false;
                        const o = f.insts[v].op;
                        if (o != .load and !o.isPure()) return false;
                    }
                },
                .trunc, .zext, .sext, .bitcast, .fptrunc, .fpext, .add => {},
                else => return false,
            }
            for ([_]V{ i.a, i.b, i.c }, [_]V{ j.a, j.b, j.c }) |p, q| {
                if (p == q) continue;
                if (p == none or q == none or !x.same(p, q, depth + 1)) return false;
            }
            return true;
        }

        /// A vector of 16 or 32 bytes from all of its elements.
        pub fn construct(x: *X, n: []const V, e: Lane) Err!V {
            const bytes = n.len * e.size;
            var zeros: usize = 0;
            for (n) |v| if (x.isZero(v)) {
                zeros += 1;
            };
            if (zeros == n.len) return x.zero(if (bytes == 32) 1 else 0);
            for (n[1..]) |v| {
                if (!x.same(n[0], v, 0)) break;
            } else return x.splat(n[0], e, @intCast(bytes));
            if (bytes == 32) {
                const lo = try x.construct(n[0 .. n.len / 2], e);
                const hi = n[n.len / 2 ..];
                for (hi) |v| {
                    if (!x.isZero(v)) break;
                } else return x.op2i("perm2f128", lo, lo, 0x80, 1);
                return x.op2i("insertf128", lo, try x.construct(hi, e), 1, 1);
            }
            // All known: bytes in memory.
            var b: [16]u8 = undefined;
            const known = for (n, 0..) |v, i| {
                const j = &x.l.f.insts[v];
                if (j.op != .iconst) break false;
                for (0..e.size) |k| b[i * e.size + k] = @truncate(@as(u64, @bitCast(j.imm)) >> @intCast(8 * k));
            } else true;
            if (known) return x.constant(&b);
            // One, and zeros behind it.
            if (zeros == n.len - 1 and !x.isZero(n[0])) {
                const a = try x.fromLane(n[0], e);
                if (e.kind != .flt) return a;
                return if (e.size == 4) x.op2("movss", try x.zero(0), a, 0) else x.op1("movq", a, 0);
            }
            switch (e.size) {
                1, 2 => {
                    // Four bytes at once.
                    var w: [4]V = undefined;
                    const per = 4 / @as(usize, e.size);
                    for (&w, 0..) |*q, i| {
                        q.* = none;
                        for (0..per) |k| {
                            const v = n[i * per + k];
                            if (x.isZero(v)) continue;
                            var g = try x.fit(v, .i32, false);
                            if (k != 0) g = try x.l.binc(.shl, .i32, g, @intCast(8 * e.size * k));
                            q.* = if (q.* == none) g else try x.l.bin(.@"or", .i32, q.*, g);
                        }
                        if (q.* == none) q.* = try x.l.con(.i32, 0);
                    }
                    return x.construct(&w, .{ .size = 4 });
                },
                4 => {
                    var w: [4]V = undefined;
                    for (&w, n) |*q, v| q.* = try x.fromLane(v, e);
                    const name = if (e.kind == .flt) "unpcklps" else "punpckldq";
                    const lo = try x.op2(name, w[0], w[1], 0);
                    const hi = try x.op2(name, w[2], w[3], 0);
                    return x.op2(if (e.kind == .flt) "unpcklpd" else "punpcklqdq", lo, hi, 0);
                },
                else => return x.op2(if (e.kind == .flt) "unpcklpd" else "punpcklqdq", try x.fromLane(n[0], e), try x.fromLane(n[1], e), 0),
            }
        }

        // ---- operators ----

        fn letter(e: Lane) u8 {
            return switch (e.size) {
                1 => 'b',
                2 => 'w',
                4 => 'd',
                else => 'q',
            };
        }
        const Name = struct {
            b: [12]u8 = undefined,
            n: usize = 0,
            fn of(a: []const u8, c: []const u8) Name {
                var r: Name = .{};
                for (a) |y| r.put(y);
                for (c) |y| r.put(y);
                return r;
            }
            fn put(r: *Name, y: u8) void {
                r.b[r.n] = y;
                r.n += 1;
            }
            fn slice(r: *const Name) []const u8 {
                return r.b[0..r.n];
            }
        };
        fn floats(e: Lane) []const u8 {
            return if (e.size == 4) "ps" else "pd";
        }
        fn ones(x: *X, len: u2) Err!V {
            const z = try x.zero(len);
            if (len == 1 and !x.avx2()) return x.op2i("cmpps", z, z, 15, 1);
            return x.op2("pcmpeqd", z, z, len);
        }

        /// `a o b` for each element. A comparison gives all bits or none. null: no good way.
        pub fn binary(x: *X, o: Binary, a: V, b: V, e: Lane, bytes: u32) Err!?V {
            if (bytes == 32 and !x.avx()) return null;
            const r = try x.binaryWhole(o, try x.full(a), try x.full(b), e, if (bytes == 32) 1 else 0) orelse return null;
            return if (bytes < 16) try x.low(r, bytes) else r;
        }
        fn binaryWhole(x: *X, o: Binary, a: V, b: V, e: Lane, len: u2) Err!?V {
            switch (o) {
                .@"and", .@"or", .xor => {
                    // Without AVX2 the wide ones are those of floats, with the same bits.
                    const wide = len == 1 and !x.avx2();
                    return try x.op2(switch (o) {
                        .@"and" => if (wide) "andps" else "pand",
                        .@"or" => if (wide) "orps" else "por",
                        else => if (wide) "xorps" else "pxor",
                    }, a, b, len);
                },
                else => {},
            }
            if (e.kind == .half) return null;
            if (e.kind == .flt) {
                const name = switch (o) {
                    .add => "add",
                    .sub => "sub",
                    .mul => "mul",
                    .div => "div",
                    .eq, .ne, .lt, .le, .gt, .ge => {
                        const swap = o == .gt or o == .ge;
                        const imm: i64 = switch (o) {
                            .eq => 0,
                            .ne => 4,
                            .lt, .gt => 1,
                            else => 2,
                        };
                        return try x.op2i(Name.of("cmp", floats(e)).slice(), if (swap) b else a, if (swap) a else b, imm, len);
                    },
                    // These say something else about NaN than the instructions.
                    else => return null,
                };
                return try x.op2(Name.of(name, floats(e)).slice(), a, b, len);
            }
            if (len == 1 and !x.avx2()) return null;
            const c = [1]u8{letter(e)};
            switch (o) {
                .add => return try x.op2(Name.of("padd", &c).slice(), a, b, len),
                .sub => return try x.op2(Name.of("psub", &c).slice(), a, b, len),
                .add_sat, .sub_sat => {
                    if (e.size > 2) return null;
                    const n = if (o == .add_sat) (if (e.signed) "padds" else "paddus") else (if (e.signed) "psubs" else "psubus");
                    return try x.op2(Name.of(n, &c).slice(), a, b, len);
                },
                .mul => switch (e.size) {
                    2 => return try x.op2("pmullw", a, b, len),
                    4 => {
                        if (x.sse41()) return try x.op2("pmulld", a, b, len);
                        // The even ones and the odd ones, and the lower halves of both together.
                        const p = try x.op2("pmuludq", a, b, len);
                        const q = try x.op2("pmuludq", try x.opi("psrlqi", a, 32, len), try x.opi("psrlqi", b, 32, len), len);
                        return try x.op2("punpckldq", try x.opi("pshufd", p, 8, len), try x.opi("pshufd", q, 8, len), len);
                    },
                    8 => {
                        // (ah * bl + al * bh) << 32, and al * bl.
                        const p = try x.op2("pmuludq", try x.opi("psrlqi", a, 32, len), b, len);
                        const q = try x.op2("pmuludq", a, try x.opi("psrlqi", b, 32, len), len);
                        const s = try x.opi("psllqi", try x.op2("paddq", p, q, len), 32, len);
                        return try x.op2("paddq", try x.op2("pmuludq", a, b, len), s, len);
                    },
                    else => return null,
                },
                .shl, .shr => {
                    if (e.size < 4) return null;
                    if (o == .shr and e.signed and e.size == 8) return null;
                    if (!x.avx2()) return null;
                    return try x.op2(Name.of(if (o == .shl) "psllv" else if (e.signed) "psrav" else "psrlv", &c).slice(), a, b, len);
                },
                .eq, .ne => {
                    const r = if (e.size == 8 and !x.sse41()) blk: {
                        const t = try x.op2("pcmpeqd", a, b, len);
                        break :blk try x.op2("pand", t, try x.opi("pshufd", t, 0xb1, len), len);
                    } else try x.op2(Name.of("pcmpeq", &c).slice(), a, b, len);
                    return if (o == .eq) r else try x.op2("pxor", r, try x.ones(len), len);
                },
                .lt, .gt, .le, .ge => {
                    if (e.size == 8 and !x.set.has(.sse4_2)) return null;
                    const swap = o == .lt or o == .ge;
                    var p = if (swap) b else a;
                    var q = if (swap) a else b;
                    if (!e.signed) {
                        // The upper bits the other way round: then the order is that of signed ones.
                        const t = try x.top(e, len);
                        p = try x.op2("pxor", p, t, len);
                        q = try x.op2("pxor", q, t, len);
                    }
                    const r = try x.op2(Name.of("pcmpgt", &c).slice(), p, q, len);
                    return if (o == .lt or o == .gt) r else try x.op2("pxor", r, try x.ones(len), len);
                },
                .min, .max => {
                    if (e.size == 8) return null;
                    if (!x.sse41() and !(e.size == 1 and !e.signed) and !(e.size == 2 and e.signed)) return null;
                    const n: [5]u8 = .{ 'p', 'm', if (o == .min) 'i' else 'a', if (o == .min) 'n' else 'x', if (e.signed) 's' else 'u' };
                    return try x.op2(Name.of(&n, &c).slice(), a, b, len);
                },
                else => return null,
            }
        }
        /// The highest bit of each element.
        fn top(x: *X, e: Lane, len: u2) Err!V {
            if (e.size == 1) return x.constantTop(len);
            const set_ = try x.ones(len);
            const c = [2]u8{ letter(e), 'i' };
            return x.opi(Name.of("psll", &c).slice(), set_, @as(i64, e.size) * 8 - 1, len);
        }
        fn constantTop(x: *X, len: u2) Err!V {
            const b: [32]u8 = @splat(0x80);
            return x.constant(b[0..if (len == 1) 32 else 16]);
        }

        pub fn unary(x: *X, o: Unary, a0: V, e: Lane, bytes: u32) Err!?V {
            if (bytes == 32 and !x.avx()) return null;
            const a = try x.full(a0);
            const len: u2 = if (bytes == 32) 1 else 0;
            const wide = len == 1 and !x.avx2();
            const r: V = switch (o) {
                .not => try x.op2(if (wide) "xorps" else "pxor", a, try x.ones(len), len),
                .neg => if (e.kind == .int) blk: {
                    if (wide) return null;
                    break :blk try x.op2(Name.of("psub", &.{letter(e)}).slice(), try x.zero(len), a, len);
                } else blk: {
                    if (wide or e.kind == .half) return null;
                    break :blk try x.op2("pxor", a, try x.top(e, len), len);
                },
                .abs => blk: {
                    if (wide or e.kind == .half) return null;
                    if (e.kind == .flt) break :blk try x.op2("pandn", try x.top(e, len), a, len);
                    if (e.size == 8 or !x.set.has(.ssse3)) return null;
                    break :blk try x.op1(Name.of("pabs", &.{letter(e)}).slice(), a, len);
                },
                .sqrt => blk: {
                    if (e.kind != .flt) return null;
                    break :blk try x.op1(Name.of("sqrt", floats(e)).slice(), a, len);
                },
                .popcount => blk: {
                    if (!x.set.has(.avx512vl) or e.kind != .int) return null;
                    if (!x.set.has(if (e.size < 4) .avx512bitalg else .avx512vpopcntdq)) return null;
                    break :blk try x.op1(Name.of("popcnt", &.{letter(e)}).slice(), a, len);
                },
            };
            return if (bytes < 16) try x.low(r, bytes) else r;
        }

        // ---- shuffles ----

        /// The half `k` of a vector of 32 bytes, or all of a smaller one.
        fn chunk(x: *X, v: V, k: u32) Err!V {
            if (x.isZero(v)) return x.zero(0);
            if (k == 1) return x.op("extractf128", .{ v, none, none }, .{ .len = 1, .imm = 1, .ty = .v2i64 });
            return x.as(v, .v2i64);
        }

        /// Elements of `size` bytes from `a` and behind them `b`, both of `bytes` bytes; -1: any. The result
        /// has `idx.len` of them.
        pub fn shuffle(x: *X, a0: V, b0: V, bytes: u32, idx: []const i32, e: Lane) Err!?V {
            const out = @as(u32, @intCast(idx.len)) * e.size;
            if (whole(out) == null or whole(bytes) == null) return null;
            if ((out == 32 or bytes == 32) and !x.avx()) return null;
            const a = try x.full(a0);
            const b = if (x.same(a0, b0, 0)) a else try x.full(b0);
            // By bytes: 0-15 of the first source, 16-31 of the second ... -1: any, -2: zero.
            var want: [32]i16 = @splat(-1);
            const n = bytes / e.size;
            for (idx, 0..) |i, k| {
                if (i < 0) continue;
                if (i >= 2 * n) return null;
                const second = i >= n;
                const at = @as(u32, @intCast(i)) % n;
                const zeros = x.isZero(if (second) b else a);
                for (0..e.size) |q| want[k * e.size + q] = if (zeros) -2 else blk: {
                    const pos = at * e.size + @as(u32, @intCast(q));
                    // Sources of 16 bytes: 0, 1 of a, 2, 3 of b.
                    break :blk @intCast((@as(u32, @intFromBool(second)) * 2 + pos / 16) * 16 + pos % 16);
                };
            }
            if (a == b) for (&want) |*w| if (w.* >= 32) {
                w.* -= 32;
            };
            if (out == 32) {
                if (bytes == 32) if (try x.shuffleWide(a, b, &want, e)) |r| return r;
                const lo = try x.shuffle16(a, b, want[0..16], e);
                const rest = want[16..32];
                if (all(rest, -1)) return try x.as(lo, .v4i64);
                if (all(rest, -2)) return try x.op2i("perm2f128", lo, lo, 0x80, 1);
                if (std.mem.eql(i16, want[0..16], rest)) return try x.op2i("insertf128", lo, lo, 1, 1);
                return try x.op2i("insertf128", lo, try x.shuffle16(a, b, rest, e), 1, 1);
            }
            const r = try x.shuffle16(a, b, want[0..16], e);
            return if (out < 16) try x.low(r, out) else r;
        }
        fn all(w: []const i16, v: i16) bool {
            for (w) |y| if (y != v and y != -1) return false;
            return true;
        }

        /// The number of the element of `size` bytes whose bytes stand together at `k`; -1 any, -2 zero.
        /// null: none.
        fn element(w: []const i16, k: usize, bytes: usize) ?i16 {
            var r: i16 = -1;
            for (0..bytes) |q| {
                const y = w[k * bytes + q];
                if (y == -1) continue;
                const z: i16 = if (y == -2) -2 else blk: {
                    if (@as(usize, @intCast(y)) % bytes != q) return null;
                    break :blk @divFloor(y, @as(i16, @intCast(bytes)));
                };
                if (r == -1) r = z else if (r != z) return null;
            }
            return r;
        }

        /// Both halves alike, or whole quarters and halves moved.
        fn shuffleWide(x: *X, a: V, b: V, want: *const [32]i16, e: Lane) Err!?V {
            // Halves: perm2f128.
            half: {
                var imm: i64 = 0;
                for (0..2) |h| {
                    const w = want[16 * h ..][0..16];
                    const s: i64 = if (all(w, -1) or all(w, -2)) 8 else blk: {
                        const c = element(w, 0, 16) orelse break :half;
                        break :blk c;
                    };
                    imm |= s << @intCast(4 * h);
                }
                if (imm == 0x10) return a;
                if (imm == 0x32) return b;
                return try x.op2i("perm2f128", a, b, imm, 1);
            }
            // The same within each half.
            var lane: [16]i16 = @splat(-1);
            const alike = for (0..2) |h| {
                const ok = for (0..16) |k| {
                    const y = want[16 * h + k];
                    if (y == -1) continue;
                    const z: i16 = if (y == -2) -2 else blk: {
                        if (@divFloor(y, 16) & 1 != @as(i16, @intCast(h))) break false;
                        // Source 0 or 2, as in shuffle16.
                        break :blk (@divFloor(y, 32) * 32) + @mod(y, 16);
                    };
                    if (lane[k] != -1 and lane[k] != z) break false;
                    lane[k] = z;
                } else true;
                if (!ok) break false;
            } else true;
            if (alike) if (try x.pattern(a, b, &lane, e, 1)) |r| return r;
            if (!x.avx2()) return null;
            // Quarters of one source.
            var imm: i64 = 0;
            var from: ?i16 = null;
            for (0..4) |k| {
                const q = element(want, k, 8) orelse return null;
                if (q == -1) continue;
                if (q == -2) return null;
                if (from) |y| {
                    if (y != @divFloor(q, 4)) return null;
                } else from = @divFloor(q, 4);
                imm |= @as(i64, @mod(q, 4)) << @intCast(2 * k);
            }
            return try x.opi("permq", if ((from orelse 0) == 0) a else b, imm, 1);
        }

        /// 16 bytes; `w` counts in the four halves of `a` and `b`.
        fn shuffle16(x: *X, a: V, b: V, w: *const [16]i16, e: Lane) Err!V {
            // Which halves, at most two at a time.
            var src: [4]V = @splat(none);
            var num: [4]i16 = undefined;
            var n: usize = 0;
            var zeros = false;
            for (w) |y| {
                if (y == -2) zeros = true;
                if (y < 0) continue;
                const c = @divFloor(y, 16);
                for (num[0..n]) |q| {
                    if (q == c) break;
                } else {
                    num[n] = c;
                    n += 1;
                }
            }
            if (n == 0) return x.zero(0);
            for (0..n) |k| src[k] = try x.chunk(if (num[k] < 2) a else b, @intCast(@mod(num[k], 2)));
            if (n > 2) {
                // Two at a time, with zeros for the others, and together.
                var r: V = none;
                var k: usize = 0;
                while (k < n) : (k += 2) {
                    var part: [16]i16 = undefined;
                    for (&part, w) |*q, y| {
                        q.* = y;
                        if (y < 0) continue;
                        const c = @divFloor(y, 16);
                        q.* = if (c == num[k]) @mod(y, 16) else if (k + 1 < n and c == num[k + 1]) 32 + @mod(y, 16) else -2;
                    }
                    const p = try x.two(src[k], if (k + 1 < n) src[k + 1] else src[k], &part, e);
                    r = if (r == none) p else try x.op2("por", r, p, 0);
                }
                return r;
            }
            if (n == 1 and zeros) if (try x.withZeros(src[0], w)) |r| return r;
            var part: [16]i16 = undefined;
            for (&part, w) |*q, y| q.* = if (y < 0) y else (if (@divFloor(y, 16) == num[0]) @mod(y, 16) else 32 + @mod(y, 16));
            return x.two(src[0], if (n == 2) src[1] else if (zeros) try x.zero(0) else src[0], &part, e);
        }

        /// Elements of the one source with zeros between or behind them.
        fn withZeros(x: *X, a: V, w: *const [16]i16) Err!?V {
            for ([_]usize{ 1, 2, 4, 8 }) |bytes| {
                const per: i16 = @intCast(8 / bytes);
                const first = [2]i16{ 0, per };
                for (first, 0..) |f, up| {
                    const ok = for (0..16 / bytes) |k| {
                        const i = element(w, k, bytes) orelse break false;
                        if (i == -1) continue;
                        if (k & 1 == 1) {
                            if (i != -2) break false;
                        } else if (i < 0 or @mod(i, 2 * per) != f + @as(i16, @intCast(k / 2))) break false;
                    } else true;
                    if (!ok) continue;
                    const z = try x.zero(0);
                    return try x.op2(switch (bytes) {
                        1 => if (up == 0) "punpcklbw" else "punpckhbw",
                        2 => if (up == 0) "punpcklwd" else "punpckhwd",
                        4 => if (up == 0) "punpckldq" else "punpckhdq",
                        else => if (up == 0) "punpcklqdq" else "punpckhqdq",
                    }, a, z, 0);
                }
            }
            // The first four bytes.
            if (element(w, 0, 4)) |i| if (i >= 0 and @mod(i, 4) == 0 and all(w[4..], -2)) return try x.op2("movss", try x.zero(0), a, 0);
            return null;
        }

        /// 0-15: bytes of `a`, 32-47: of `b`.
        fn two(x: *X, a: V, b: V, w: *const [16]i16, e: Lane) Err!V {
            if (try x.pattern(a, b, w, e, 0)) |r| return r;
            if (x.set.has(.ssse3)) {
                var m: [2][16]u8 = @splat(@splat(0x80));
                var used: [2]bool = @splat(false);
                for (w, 0..) |y, k| {
                    if (y < 0) continue;
                    const s: usize = @intFromBool(y >= 32);
                    used[s] = true;
                    m[s][k] = @intCast(@mod(y, 16));
                }
                const p = if (used[0]) try x.op2("pshufb", a, try x.constant(&m[0]), 0) else none;
                const q = if (used[1]) try x.op2("pshufb", b, try x.constant(&m[1]), 0) else none;
                return if (p == none) q else if (q == none) p else x.op2("por", p, q, 0);
            }
            // Words, or bytes, one after the other.
            var r = try x.zero(0);
            const by: u32 = for (0..8) |k| {
                if (element(w, k, 2) == null) break 1;
            } else 2;
            const l: Lane = .{ .size = @intCast(by) };
            for (0..16 / by) |k| {
                const i = element(w, k, by).?;
                if (i < 0) continue;
                const per: i16 = @intCast(16 / by);
                r = try x.insert(r, try x.extract(if (i >= 2 * per) b else a, @intCast(@mod(i, per)), l), @intCast(k), l);
            }
            return r;
        }

        /// One instruction, on 16 bytes or alike on both halves of 32. 0-15: bytes of `a`, 32-47: of `b`.
        fn pattern(x: *X, a: V, b: V, w: *const [16]i16, e: Lane, len: u2) Err!?V {
            const ints = len == 0 or x.avx2();
            const flt = e.kind == .flt or !ints;
            var only_a = true;
            var only_b = true;
            for (w) |y| {
                if (y == -2) {
                    only_a = false;
                    only_b = false;
                } else if (y >= 32) only_a = false else if (y >= 0) only_b = false;
            }
            // As it is.
            if (isRun(w, 0)) return a;
            if (isRun(w, 32)) return b;
            // By 8 bytes.
            if (element(w, 0, 8)) |p| if (element(w, 1, 8)) |q| {
                if (q == -2 and p == 0) if (len == 0) return try x.op1("movq", a, 0);
                if (q == -2 and p == 4) if (len == 0) return try x.op1("movq", b, 0);
                if (p != -2 and q != -2) {
                    const s = if (p >= 4) b else a;
                    const t = if (q >= 4) b else a;
                    const pl = p == -1 or p & 1 == 0;
                    const ql = q == -1 or q & 1 == 0;
                    const ph = p == -1 or p & 1 == 1;
                    const qh = q == -1 or q & 1 == 1;
                    if (pl and ql) return try x.op2(if (flt) "unpcklpd" else "punpcklqdq", s, t, len);
                    if (ph and qh) return try x.op2(if (flt) "unpckhpd" else "punpckhqdq", s, t, len);
                    // The upper half stays and the lower one is new.
                    if (len == 0 and pl and qh and s != t) return try x.op2("movsd", t, s, 0);
                    return try x.op2i("shufpd", s, t, @as(i64, @intFromBool(!pl)) | (@as(i64, @intFromBool(!ql)) << 1) | (if (len == 1) ((@as(i64, @intFromBool(!pl)) << 2) | (@as(i64, @intFromBool(!ql)) << 3)) else 0), len);
                }
            };
            // By 4.
            four: {
                var d: [4]i16 = undefined;
                for (&d, 0..) |*q, k| {
                    q.* = element(w, k, 4) orelse break :four;
                    if (q.* == -2) break :four;
                }
                if (only_a or only_b) {
                    const s = if (only_a) a else b;
                    var imm: i64 = 0;
                    for (d, 0..) |q, k| if (q >= 0) {
                        imm |= @as(i64, @mod(q, 4)) << @intCast(2 * k);
                    };
                    if (!flt) return try x.opi("pshufd", s, imm, len);
                    return try x.op2i("shufps", s, s, imm, len);
                }
                if (unpacks(&d, 0, 4)) return try x.op2(if (flt) "unpcklps" else "punpckldq", a, b, len);
                if (unpacks(&d, 2, 4)) return try x.op2(if (flt) "unpckhps" else "punpckhdq", a, b, len);
                if (unpacksBack(&d, 0, 4)) return try x.op2(if (flt) "unpcklps" else "punpckldq", b, a, len);
                if (unpacksBack(&d, 2, 4)) return try x.op2(if (flt) "unpckhps" else "punpckhdq", b, a, len);
                const lo = oneSource(d[0..2]);
                const hi = oneSource(d[2..4]);
                if (lo != null and hi != null) {
                    var imm: i64 = 0;
                    for (d, 0..) |q, k| if (q >= 0) {
                        imm |= @as(i64, @mod(q, 4)) << @intCast(2 * k);
                    };
                    return try x.op2i("shufps", if (lo.?) b else a, if (hi.?) b else a, imm, len);
                }
                if (len == 0 and (d[0] == 8 or d[0] == -1) and stays(d[1..], 1)) return try x.op2("movss", a, b, 0);
                if (len == 0 and (d[0] == 0 or d[0] == -1) and stays(d[1..], 9)) return try x.op2("movss", b, a, 0);
            }
            // By 2: each in its place.
            blend: {
                if (!x.sse41() or !ints) break :blend;
                var imm: i64 = 0;
                for (0..8) |k| {
                    const q = element(w, k, 2) orelse break :blend;
                    if (q == -1 or q == @as(i16, @intCast(k))) continue;
                    if (q != @as(i16, @intCast(16 + k))) break :blend;
                    imm |= @as(i64, 1) << @intCast(k);
                }
                return try x.op2i("pblendw", a, b, imm, len);
            }
            if (!ints) return null;
            unpack: {
                var d: [8]i16 = undefined;
                for (&d, 0..) |*q, k| {
                    q.* = element(w, k, 2) orelse break :unpack;
                    if (q.* == -2) break :unpack;
                }
                if (unpacks(&d, 0, 8)) return try x.op2("punpcklwd", a, b, len);
                if (unpacks(&d, 4, 8)) return try x.op2("punpckhwd", a, b, len);
                if (unpacksBack(&d, 0, 8)) return try x.op2("punpcklwd", b, a, len);
                if (unpacksBack(&d, 4, 8)) return try x.op2("punpckhwd", b, a, len);
                if (only_a or only_b) {
                    const s = if (only_a) a else b;
                    if (stays(d[4..], if (only_a) 4 else 20) or stays(d[0..4], if (only_a) 0 else 16)) {
                        const up = stays(d[0..4], if (only_a) 0 else 16);
                        var imm: i64 = 0;
                        const ok = for (d[if (up) 4 else 0..][0..4], 0..) |q, k| {
                            if (q == -1) continue;
                            const m = @mod(q, 8) - @as(i16, if (up) 4 else 0);
                            if (m < 0 or m > 3) break false;
                            imm |= @as(i64, m) << @intCast(2 * k);
                        } else true;
                        if (ok) return try x.opi(if (up) "pshufhw" else "pshuflw", s, imm, len);
                    }
                }
            }
            if (unpacks(w, 0, 16)) return try x.op2("punpcklbw", a, b, len);
            if (unpacks(w, 8, 16)) return try x.op2("punpckhbw", a, b, len);
            if (unpacksBack(w, 0, 16)) return try x.op2("punpcklbw", b, a, len);
            if (unpacksBack(w, 8, 16)) return try x.op2("punpckhbw", b, a, len);
            // Moved along, with the other one or zeros behind.
            for (1..16) |s| {
                var from_a = true;
                var from_b = true;
                var zeros = true;
                var left = true;
                for (w, 0..) |y, k| {
                    if (y == -1) continue;
                    const n: i16 = @intCast(k + s);
                    if (n < 16) {
                        if (y != n) from_a = false;
                        if (y != n + 32) from_b = false;
                    } else {
                        // Behind the end.
                        if (y != -2) zeros = false;
                        if (y != n - 16 + 32) from_a = false;
                        if (y != n - 16) from_b = false;
                    }
                    // The other way: zeros in front.
                    if (k < s) {
                        if (y != -2) left = false;
                    } else if (y != @as(i16, @intCast(k - s))) left = false;
                }
                if (left) return try x.opi("pslldqi", a, @intCast(s), len);
                if (zeros) {
                    var in_a = true;
                    var in_b = true;
                    for (w[0 .. 16 - s], 0..) |y, k| if (y != -1) {
                        if (y != @as(i16, @intCast(k + s))) in_a = false;
                        if (y != @as(i16, @intCast(k + s + 32))) in_b = false;
                    };
                    if (in_a or in_b) return try x.opi("psrldqi", if (in_a) a else b, @intCast(s), len);
                }
                if (x.set.has(.ssse3)) {
                    if (from_a) return try x.op2i("palignr", b, a, @intCast(s), len);
                    if (from_b) return try x.op2i("palignr", a, b, @intCast(s), len);
                }
            }
            return null;
        }
        fn isRun(w: []const i16, first: i16) bool {
            return stays(w, first);
        }
        fn stays(w: []const i16, first: i16) bool {
            for (w, 0..) |y, k| if (y != -1 and y != first + @as(i16, @intCast(k))) return false;
            return true;
        }
        /// a[first], b[first], a[first + 1] ... of `per` elements.
        fn unpacks(d: []const i16, first: i16, per: i16) bool {
            for (d, 0..) |y, k| if (y != -1) {
                const i: i16 = @intCast(k / 2);
                if (y != first + i + (if (k & 1 == 1) 2 * per else 0)) return false;
            };
            return true;
        }
        fn unpacksBack(d: []const i16, first: i16, per: i16) bool {
            for (d, 0..) |y, k| if (y != -1) {
                const i: i16 = @intCast(k / 2);
                if (y != first + i + (if (k & 1 == 0) 2 * per else 0)) return false;
            };
            return true;
        }
        /// Whether both are of `b`; null: of both.
        fn oneSource(d: []const i16) ?bool {
            if (d[0] == -1) return d[1] >= 4;
            if (d[1] == -1) return d[0] >= 4;
            return if ((d[0] >= 4) == (d[1] >= 4)) d[0] >= 4 else null;
        }

        // ---- conversions ----

        /// `n` elements from one type to another. null: one by one.
        pub fn convert(x: *X, a0: V, n: u32, from: Lane, to: Lane) Err!?V {
            const in = n * from.size;
            const out = n * to.size;
            if (whole(out) == null) return null;
            if (whole(in) == null) return null;
            const wide = in == 32 or out == 32;
            if (wide and !x.avx()) return null;
            const len: u2 = @intFromBool(wide);
            const a = try x.full(a0);
            const r: V = made: {
                if (from.kind == .int and to.kind == .int) {
                    if (from.size == to.size) break :made a;
                    if (to.size > from.size) {
                        if (wide and !x.avx2()) return null;
                        if (x.sse41()) {
                            const c = [2]u8{ letter(from), letter(to) };
                            break :made try x.op1(Name.of(if (from.signed) "pmovsx" else "pmovzx", &c).slice(), a, len);
                        }
                        // Twice as large each time.
                        var v = a;
                        var s = from;
                        while (s.size < to.size) : (s.size *= 2) {
                            const z = if (!from.signed) try x.zero(0) else if (s.size == 8) return null else try x.op2(Name.of("pcmpgt", &.{letter(s)}).slice(), try x.zero(0), v, 0);
                            v = try x.op2(switch (s.size) {
                                1 => "punpcklbw",
                                2 => "punpcklwd",
                                else => "punpckldq",
                            }, v, z, 0);
                        }
                        break :made v;
                    }
                    var idx: [32]i32 = undefined;
                    const step = from.size / to.size;
                    for (idx[0..n], 0..) |*i, k| i.* = @intCast(k * step);
                    return x.shuffle(a, a, in, idx[0..n], to);
                }
                if (from.kind == .half and to.kind == .flt and to.size == 4) {
                    if (!x.set.has(.f16c)) return null;
                    break :made try x.op1("cvtph2ps", a, len);
                }
                if (from.kind == .flt and from.size == 4 and to.kind == .half) {
                    if (!x.set.has(.f16c)) return null;
                    break :made try x.opi("cvtps2ph", a, 4, len);
                }
                if (from.kind == .half or to.kind == .half) return null;
                const more = x.set.has(.avx512vl);
                const name: []const u8 = if (from.kind == .int and to.kind == .flt) blk: {
                    if (from.size == 4 and from.signed) break :blk if (to.size == 4) "cvtdq2ps" else "cvtdq2pd";
                    if (from.size == 4 and more) break :blk if (to.size == 4) "cvtudq2ps" else "cvtudq2pd";
                    if (from.size == 8 and more and x.set.has(.avx512dq)) break :blk if (to.size == 4) (if (from.signed) "cvtqq2ps" else "cvtuqq2ps") else (if (from.signed) "cvtqq2pd" else "cvtuqq2pd");
                    return null;
                } else if (from.kind == .flt and to.kind == .int) blk: {
                    if (to.size == 4 and to.signed) break :blk if (from.size == 4) "cvttps2dq" else "cvttpd2dq";
                    if (to.size == 4 and more) break :blk if (from.size == 4) "cvttps2udq" else "cvttpd2udq";
                    if (to.size == 8 and more and x.set.has(.avx512dq)) break :blk if (from.size == 4) (if (to.signed) "cvttps2qq" else "cvttps2uqq") else (if (to.signed) "cvttpd2qq" else "cvttpd2uqq");
                    return null;
                } else if (from.size == to.size) return a0 else if (to.size == 8) "cvtps2pd" else "cvtpd2ps";
                break :made try x.op1(name, a, len);
            };
            return if (out < 16) try x.low(r, out) else try x.as(r, whole(out).?);
        }

        // ---- `__builtin_elementwise_*` and `__builtin_reduce_*` ----

        /// `m` has all bits of an element set, or none: `a` there, otherwise `b`.
        fn choose(x: *X, m: V, a: V, b: V, len: u2) Err!V {
            return x.op2("por", try x.op2("pand", m, a, len), try x.op2("pandn", m, b, len), len);
        }
        const names = [_]struct { []const u8, Binary }{
            .{ "add", .add },         .{ "mul", .mul },         .{ "and", .@"and" }, .{ "or", .@"or" },
            .{ "xor", .xor },         .{ "min", .min },         .{ "max", .max },    .{ "add_sat", .add_sat },
            .{ "sub_sat", .sub_sat },
        };
        fn operator(name: []const u8) ?Binary {
            for (names) |n| if (std.mem.eql(u8, n[0], name)) return n[1];
            return null;
        }
        /// `a * b + c` with other signs. null: the processor has no such instruction.
        pub fn fma(x: *X, a: V, b: V, c: V, minus_product: bool, minus_c: bool, e: Lane, bytes: u32) Err!?V {
            if (e.kind != .flt or !x.set.has(.fma)) return null;
            const single = bytes == e.size;
            const n: Name = .of(if (minus_product) (if (minus_c) "fnmsub" else "fnmadd") else if (minus_c) "fmsub" else "fmadd", &.{ if (single) 's' else 'p', if (e.size == 4) 's' else 'd' });
            if (single) return try x.op(n.slice(), .{ a, b, c }, .{ .ty = e.ty() });
            const r = try x.op(n.slice(), .{ try x.full(a), try x.full(b), try x.full(c) }, .{ .len = if (bytes == 32) 1 else 0 });
            return if (bytes < 16) try x.low(r, bytes) else r;
        }
        /// Vectors of `bytes` bytes, as `whole` says. null: element by element, with `scalar`.
        pub fn elementwise(x: *X, name: []const u8, v: []const V, e: Lane, bytes: u32) Err!?V {
            const eql = std.mem.eql;
            const n: usize = if (eql(u8, name, "fma") or eql(u8, name, "fshl") or eql(u8, name, "fshr")) 3 else if (operator(name) != null or eql(u8, name, "clzg")) 2 else 1;
            if (v.len != n) return null;
            if (bytes == 32 and !x.avx2() and !(x.avx() and e.kind == .flt)) return null;
            const len: u2 = if (bytes == 32) 1 else 0;
            if (eql(u8, name, "abs")) return x.unary(.abs, v[0], e, bytes);
            if (eql(u8, name, "sqrt")) return x.unary(.sqrt, v[0], e, bytes);
            if (eql(u8, name, "popcount")) return x.unary(.popcount, v[0], e, bytes);
            if (eql(u8, name, "fma")) return x.fma(v[0], v[1], v[2], false, false, e, bytes);
            if (operator(name)) |o| {
                if ((o == .min or o == .max) and e.kind == .int and e.size == 8 and bytes >= 16) {
                    const m = try x.binary(if (o == .min) .lt else .gt, v[0], v[1], e, bytes) orelse return null;
                    return try x.choose(m, v[0], v[1], len);
                }
                return x.binary(o, v[0], v[1], e, bytes);
            }
            if (e.kind != .int or bytes < 16 or e.size < 4 or !x.avx2()) return null;
            const c = [1]u8{letter(e)};
            if (eql(u8, name, "clzg")) {
                if (!x.set.has(.avx512cd) or !x.set.has(.avx512vl)) return null;
                const m = try x.op2(Name.of("pcmpeq", &c).slice(), v[0], try x.zero(len), len);
                return try x.choose(m, v[1], try x.op1(Name.of("plzcnt", &c).slice(), v[0], len), len);
            }
            const left = eql(u8, name, "fshl");
            if (!left and !eql(u8, name, "fshr")) return null;
            if (x.set.has(.avx512vl) and x.same(v[0], v[1], 0)) return try x.op2(Name.of(if (left) "prolv" else "prorv", &c).slice(), v[0], v[2], len);
            // What moves out of one half moves into the other: twice, so that a count of 0 is right.
            const most = try x.splat(try x.l.con(.int(e.size), @as(i64, e.size) * 8 - 1), .{ .size = e.size }, bytes);
            const count = try x.op2("pand", v[2], most, len);
            const back = try x.op2("pandn", v[2], most, len);
            const shl = Name.of("psllv", &c);
            const shr = Name.of("psrlv", &c);
            if (left) {
                const rest = try x.opi(Name.of("psrl", &.{ c[0], 'i' }).slice(), v[1], 1, len);
                return try x.op2("por", try x.op2(shl.slice(), v[0], count, len), try x.op2(shr.slice(), rest, back, len), len);
            }
            const rest = try x.opi(Name.of("psll", &.{ c[0], 'i' }).slice(), v[0], 1, len);
            return try x.op2("por", try x.op2(shr.slice(), v[1], count, len), try x.op2(shl.slice(), rest, back, len), len);
        }
        /// One element, a number of its type. null: not here.
        pub fn scalar(x: *X, name: []const u8, v: []const V, e: Lane) Err!?V {
            const eql = std.mem.eql;
            const l = x.l;
            const t = e.ty();
            if (e.kind == .half) return null;
            if (e.kind == .flt) {
                if (v.len == 1 and eql(u8, name, "sqrt")) return try l.un(.fsqrt, t, v[0]);
                if (v.len == 1 and eql(u8, name, "abs")) {
                    const i: Ty = .int(e.size);
                    const rest = try l.con(i, if (e.size == 4) 0x7fff_ffff else std.math.maxInt(i64));
                    return try l.conv(.bitcast, t, i, try l.bin(.@"and", i, try l.conv(.bitcast, i, t, v[0]), rest));
                }
                if (v.len == 3 and eql(u8, name, "fma")) return x.fma(v[0], v[1], v[2], false, false, e, e.size);
                if (v.len == 2 and eql(u8, name, "add")) return try l.bin(.fadd, t, v[0], v[1]);
                if (v.len == 2 and eql(u8, name, "mul")) return try l.bin(.fmul, t, v[0], v[1]);
                return null;
            }
            const w: Ty = if (e.size < 4) .i32 else t;
            if (v.len == 2) if (operator(name)) |o| switch (o) {
                .add, .mul, .@"and", .@"or", .xor => return try l.bin(switch (o) {
                    .add => .add,
                    .mul => .mul,
                    .@"and" => .@"and",
                    .@"or" => .@"or",
                    else => .xor,
                }, t, v[0], v[1]),
                .min, .max => {
                    const a = try x.fit(v[0], w, e.signed);
                    const b = try x.fit(v[1], w, e.signed);
                    const c = try l.cmp(if (o == .min) (if (e.signed) .slt else .ult) else if (e.signed) .sgt else .ugt, w, a, b);
                    return try x.fit(try l.sel(w, c, a, b), t, false);
                },
                .add_sat, .sub_sat => {
                    const up = o == .add_sat;
                    if (e.size < 8) {
                        const wide: Ty = if (e.size < 4) .i32 else .i64;
                        const bits: u6 = @intCast(e.size * 8);
                        const lowest: i64 = if (e.signed) -(@as(i64, 1) << (bits - 1)) else 0;
                        const highest: i64 = if (e.signed) (@as(i64, 1) << (bits - 1)) - 1 else (@as(i64, 1) << bits) - 1;
                        const r = try l.bin(if (up) .add else .sub, wide, try x.fit(v[0], wide, e.signed), try x.fit(v[1], wide, e.signed));
                        const low_ = try l.con(wide, lowest);
                        const high = try l.con(wide, highest);
                        const s = try l.sel(wide, try l.cmp(.slt, wide, r, low_), low_, r);
                        return try x.fit(try l.sel(wide, try l.cmp(.sgt, wide, s, high), high, s), t, false);
                    }
                    const r = try l.bin(if (up) .add else .sub, t, v[0], v[1]);
                    if (!e.signed) {
                        const wrong = if (up) try l.cmp(.ult, t, r, v[0]) else try l.cmp(.ult, t, v[0], v[1]);
                        return try l.sel(t, wrong, try l.con(t, if (up) -1 else 0), r);
                    }
                    // The sign is wrong: both had the other one, or, for a difference, they had different ones.
                    const y = try l.bin(.xor, t, v[0], if (up) r else v[1]);
                    const z = try l.bin(.xor, t, if (up) v[1] else v[0], r);
                    const wrong = try l.cmpc(.slt, t, try l.bin(.@"and", t, y, z), 0);
                    const end = try l.binc(.xor, t, try l.binc(.sar, t, v[0], 63), std.math.maxInt(i64));
                    return try l.sel(t, wrong, end, r);
                },
                else => return null,
            };
            if (v.len == 1 and eql(u8, name, "abs")) {
                const a = try x.fit(v[0], w, true);
                return try x.fit(try l.sel(w, try l.cmpc(.slt, w, a, 0), try l.un(.neg, w, a), a), t, false);
            }
            if (v.len == 1 and eql(u8, name, "popcount")) {
                const a = try x.fit(v[0], w, false);
                if (x.set.has(.popcnt)) return try x.fit(try l.un(.popcnt, w, a), t, false);
                const p = try l.bin(.sub, w, a, try l.bin(.@"and", w, try l.binc(.shr, w, a, 1), try l.con(w, 0x5555_5555_5555_5555)));
                const fours = try l.con(w, 0x3333_3333_3333_3333);
                const q = try l.bin(.add, w, try l.bin(.@"and", w, p, fours), try l.bin(.@"and", w, try l.binc(.shr, w, p, 2), fours));
                const s = try l.bin(.@"and", w, try l.bin(.add, w, q, try l.binc(.shr, w, q, 4)), try l.con(w, 0x0f0f_0f0f_0f0f_0f0f));
                return try x.fit(try l.binc(.shr, w, try l.bin(.mul, w, s, try l.con(w, 0x0101_0101_0101_0101)), w.bits() - 8), t, false);
            }
            if ((v.len == 1 or v.len == 2) and (eql(u8, name, "clzg") or eql(u8, name, "ctzg"))) {
                const lead = name[1] == 'l';
                const b = find(if (lead) (if (e.size == 8) "lzcnt_u64" else "lzcnt_u32") else if (e.size == 8) "tzcnt_u64" else "tzcnt_u32") orelse return null;
                const a = try x.fit(v[0], w, false);
                const n = try x.special(b, &.{a}, &.{null}, .{ .kind = .int, .size = @intCast(w.size()) }, 0);
                const r = try x.fit(if (lead and e.size < 4) try l.binc(.sub, w, n, 32 - 8 * @as(i64, e.size)) else n, t, false);
                if (v.len == 1) return r;
                return try x.fit(try l.sel(w, try l.cmpc(.eq, w, a, 0), try x.fit(v[1], w, false), try x.fit(r, w, false)), t, false);
            }
            if (v.len == 3 and (eql(u8, name, "fshl") or eql(u8, name, "fshr"))) {
                const left = name[3] == 'l';
                const most: i64 = 8 * @as(i64, e.size) - 1;
                const c = try x.fit(v[2], w, false);
                const count = try l.binc(.@"and", w, c, most);
                const back = try l.binc(.@"and", w, try l.binc(.xor, w, c, -1), most);
                const a = try x.fit(v[0], w, false);
                const b = try x.fit(v[1], w, false);
                const p = if (left) try l.bin(.shl, w, a, count) else try l.bin(.shl, w, try l.binc(.shl, w, a, 1), back);
                const q = if (left) try l.bin(.shr, w, try l.binc(.shr, w, b, 1), back) else try l.bin(.shr, w, b, count);
                return try x.fit(try l.bin(.@"or", w, p, q), t, false);
            }
            if (v.len == 1 and eql(u8, name, "bitreverse")) {
                var a = try x.fit(v[0], w, false);
                for ([_]i64{ 0x5555_5555_5555_5555, 0x3333_3333_3333_3333, 0x0f0f_0f0f_0f0f_0f0f }, [_]i64{ 1, 2, 4 }) |m, n| {
                    const y = try l.con(w, m);
                    a = try l.bin(.@"or", w, try l.binc(.shl, w, try l.bin(.@"and", w, a, y), n), try l.bin(.@"and", w, try l.binc(.shr, w, a, n), y));
                }
                if (e.size > 1) a = try l.un(.bswap, w, a);
                return try x.fit(if (e.size == 2) try l.binc(.shr, w, a, 16) else a, t, false);
            }
            return null;
        }
        /// All elements of a vector of 16 or 32 bytes together. null: one after the other, with `scalar`.
        pub fn reduce(x: *X, name: []const u8, v: V, e: Lane, bytes: u32) Err!?V {
            // Sums of floats have an order.
            if (operator(name) == null or e.kind != .int or bytes < 16) return null;
            var r = try x.chunk(v, 0);
            if (bytes == 32) r = try x.elementwise(name, &.{ r, try x.chunk(v, 1) }, e, 16) orelse return null;
            var n: u32 = 8;
            while (n >= e.size) : (n /= 2) {
                const other = switch (n) {
                    8 => try x.opi("pshufd", r, 0xee, 0),
                    4 => try x.opi("pshufd", r, 0x55, 0),
                    else => try x.opi("psrldqi", r, n, 0),
                };
                r = try x.elementwise(name, &.{ r, other }, e, 16) orelse return null;
            }
            return try x.extract(r, 0, e);
        }
        /// Every element by the same number of bits.
        pub fn shift(x: *X, o: Binary, a0: V, count: V, e: Lane, bytes: u32) Err!?V {
            if (e.kind != .int or e.size == 1 or (bytes == 32 and !x.avx2())) return null;
            const right = o == .shr;
            if (right and e.signed and e.size == 8) return null;
            const len: u2 = if (bytes == 32) 1 else 0;
            const a = try x.full(a0);
            const stem = if (!right) "psll" else if (e.signed) "psra" else "psrl";
            const r = if (x.l.f.constOf(count)) |k|
                try x.opi(Name.of(stem, &.{ letter(e), 'i' }).slice(), a, @min(255, @max(0, k)), len)
            else
                try x.op2(Name.of(stem, &.{letter(e)}).slice(), a, try x.op1("movdx", try x.fit(count, .i32, false), 0), len);
            return if (bytes < 16) try x.low(r, bytes) else r;
        }

        // ---- built-in functions ----

        /// `v`: the arguments, vectors as `whole` says; `known`: their values where they are constants.
        /// The result is a vector, a number of the type of the signature, or none.
        pub fn builtin(x: *X, b: *const Builtin, v: []const V, known: []const ?i64) Err!V {
            if (b.how.len == 0) return x.refuse("this built-in function");
            var sig: Sig = .{ .text = b.sig };
            const ret = sig.next() orelse return x.refuse("this built-in function");
            var most: u32 = ret.bytes() * @intFromBool(ret.lanes != 0);
            var n: usize = 0;
            while (sig.next()) |t| : (n += 1) {
                if (t.lanes != 0 and !t.ptr) most = @max(most, t.bytes());
                if (n >= v.len) return error.Unsupported;
                if (t.constant and known[n] == null) return x.refuse("this built-in function with an argument that is no constant");
                if (!x.long and !t.ptr and t.lanes == 0 and t.size == 8 and b.how[0] != '@') return x.refuse("this built-in function on a processor of 32 bits");
            }
            if (n != v.len) return error.Unsupported;
            if (most > 32) return x.refuse("vectors of 64 bytes");
            if (b.how[0] == '@') {
                const r = try x.special(b, v, known, ret, most);
                return if (r != none and ret.lanes != 0) x.as(r, whole(ret.bytes()) orelse return x.refuse("this built-in function")) else r;
            }
            var e: Eval = .{ .x = x, .text = b.how, .v = v, .known = known, .len = if (most == 32) 1 else 0 };
            const r = try e.expr();
            if (ret.kind == .void) return none;
            if (ret.lanes != 0) return x.as(r, whole(ret.bytes()) orelse return x.refuse("this built-in function"));
            if (ret.kind == .int) return x.fit(r, .int(ret.size), false);
            return r;
        }

        const Eval = struct {
            x: *X,
            text: []const u8,
            pos: usize = 0,
            v: []const V,
            known: []const ?i64,
            len: u2,

            fn peek(e: *const Eval) u8 {
                return if (e.pos < e.text.len) e.text[e.pos] else 0;
            }
            fn eat(e: *Eval, c: u8) bool {
                if (e.peek() != c) return false;
                e.pos += 1;
                return true;
            }
            fn number(e: *Eval) usize {
                var n: usize = 0;
                while (e.peek() >= '0' and e.peek() <= '9') : (e.pos += 1) n = n * 10 + (e.peek() - '0');
                return n;
            }
            fn expr(e: *Eval) Err!V {
                const x = e.x;
                if (e.peek() >= '0' and e.peek() <= '9') {
                    const n = e.number();
                    return if (n < e.v.len) e.v[n] else error.Unsupported;
                }
                const start = e.pos;
                while (true) switch (e.peek()) {
                    'a'...'z', '0'...'9', '_' => e.pos += 1,
                    else => break,
                };
                const name = e.text[start..e.pos];
                if (std.mem.eql(u8, name, "z")) return x.zero(e.len);
                var o: Opt = .{ .len = e.len };
                if (e.eat('.')) o.len = @intCast(@min(3, e.number()));
                if (e.eat('?')) o.cond = @intCast(@min(3, e.number()));
                if (!e.eat('(')) return error.Unsupported;
                var a: Op3 = @splat(none);
                var n: usize = 0;
                while (n < 3) {
                    a[n] = try e.expr();
                    n += 1;
                    if (!e.eat(',')) break;
                }
                if (e.eat(';')) {
                    if (e.eat('i')) {
                        const k = e.number();
                        const c = (if (k < e.known.len) e.known[k] else null) orelse return x.refuse("this built-in function with an argument that is no constant");
                        if (c < -128 or c > 255) return x.refuse("this built-in function with a constant that is no byte");
                        o.imm = c & 0xff;
                    } else o.imm = @intCast(e.number());
                }
                if (e.eat('!')) {
                    const k = e.number();
                    const c = (if (k < e.known.len) e.known[k] else null) orelse return x.refuse("this built-in function with an argument that is no constant");
                    if (c & 8 != 0) o.round = @intCast(4 | (c & 3)) else if (c != 4) return x.refuse("this rounding");
                }
                if (!e.eat(')')) return error.Unsupported;
                if (std.mem.eql(u8, name, "bit0")) return x.l.binc(.@"and", .i32, a[0], 1);
                if (std.mem.eql(u8, name, "gand")) {
                    const ty = x.l.f.typeOf(a[0]);
                    return x.l.bin(.@"and", ty, a[0], try x.fit(a[1], ty, false));
                }
                return x.op(name, a, o);
            }
        };

        // Bytes with operands in fixed registers: what reads or writes memory, or the state of the processor.

        const rax = 0;
        const rcx = 1;
        const rdx = 2;
        const rdi = 7;

        const Out = struct { ty: Ty = .void, loc: u32 = none };
        const Regs = struct { gp: u32 = 0, sse: u32 = 0, ret: [2]Out = .{ .{}, .{} } };
        fn code(x: *X, bytes: []const u8, args: []const [2]u32, o: Regs) Err![2]V {
            var buf: [400]u8 = undefined;
            const t = vector.text(bytes, &buf) catch return error.Unsupported;
            const r = &o.ret;
            return x.l.blob(t, args, .{ .gp = o.gp, .sse = o.sse, .ret = .{ .{ .ty = r[0].ty, .loc = r[0].loc }, .{ .ty = r[1].ty, .loc = r[1].loc } } });
        }
        /// Without results.
        fn run(x: *X, bytes: []const u8, args: []const [2]u32) Err!V {
            _ = try x.code(bytes, args, .{});
            return none;
        }
        /// `ty` in eax, and perhaps another integer in ecx or edx.
        fn give(x: *X, bytes: []const u8, args: []const [2]u32, ty: Ty, second: Ty, where: u32, gp: u32) Err![2]V {
            return x.code(bytes, args, .{ .gp = gp, .ret = .{ .{ .ty = ty, .loc = Loc.gp(rax) }, .{ .ty = second, .loc = if (second == .void) none else Loc.gp(where) } } });
        }
        /// edx:eax as one number.
        fn pair(x: *X, p: [2]V) Err!V {
            const lo = try x.l.conv(.zext, .i64, .i32, p[0]);
            const hi = try x.l.conv(.zext, .i64, .i32, p[1]);
            return x.l.bin(.@"or", .i64, lo, try x.l.binc(.shl, .i64, hi, 32));
        }
        fn halves(x: *X, v: V) Err![2]V {
            return .{ try x.fit(v, .i32, false), try x.fit(try x.l.binc(.shr, .i64, v, 32), .i32, false) };
        }
        fn one(x: *X, p: vector.Put) Err!vector.Bytes {
            _ = x;
            var o: vector.Bytes = .{};
            vector.put(&o, p) catch return error.Unsupported;
            return o;
        }
        fn sse(n: u32) u32 {
            return Loc.sse(n);
        }
        fn gp1(v: V) [2]u32 {
            return .{ v, Loc.gp(rax) };
        }

        fn special(x: *X, b: *const Builtin, v: []const V, known: []const ?i64, ret: Type, most: u32) Err!V {
            var words = std.mem.splitScalar(u8, b.how[1..], ' ');
            const word = words.next().?;
            const eql = std.mem.eql;
            const len: u2 = @intFromBool(most == 32);
            // One instruction without operands.
            const plain = [_]struct { []const u8, []const u8 }{
                .{ "sfence", "\x0f\xae\xf8" },
                .{ "lfence", "\x0f\xae\xe8" },
                .{ "mfence", "\x0f\xae\xf0" },
                .{ "pause", "\xf3\x90" },
                .{ "wbinvd", "\x0f\x09" },
                .{ "wbnoinvd", "\xf3\x0f\x09" },
                .{ "serialize", "\x0f\x01\xe8" },
                .{ "xend", "\x0f\x01\xd5" },
                .{ "xsusldtrk", "\xf2\x0f\x01\xe8" },
                .{ "xresldtrk", "\xf2\x0f\x01\xe9" },
            };
            for (plain) |p| if (eql(u8, word, p[0])) return x.run(p[1], &.{});
            // With an address in rax, or the number of ptwrite.
            const address = [_]struct { []const u8, []const u8 }{
                .{ "clflush", "\x0f\xae\x38" },
                .{ "clflushopt", "\x66\x0f\xae\x38" },
                .{ "clwb", "\x66\x0f\xae\x30" },
                .{ "cldemote", "\x0f\x1c\x00" },
                .{ "clzero", "\x0f\x01\xfc" },
                .{ "umonitor", "\xf3\x0f\xae\xf0" },
                .{ "fxsave", "\x0f\xae\x00" },
                .{ "fxrstor", "\x0f\xae\x08" },
                .{ "ptwrite32", "\xf3\x0f\xae\xe0" },
            };
            for (address) |p| if (eql(u8, word, p[0])) return x.run(p[1], &.{gp1(v[0])});
            // Only with registers of 64 bits.
            const wide = [_]struct { []const u8, []const u8 }{
                .{ "fxsave64", "\x48\x0f\xae\x00" },
                .{ "fxrstor64", "\x48\x0f\xae\x08" },
                .{ "ptwrite64", "\xf3\x48\x0f\xae\xe0" },
                .{ "wrfsbase32", "\xf3\x0f\xae\xd0" },
                .{ "wrfsbase64", "\xf3\x48\x0f\xae\xd0" },
                .{ "wrgsbase32", "\xf3\x0f\xae\xd8" },
                .{ "wrgsbase64", "\xf3\x48\x0f\xae\xd8" },
            };
            for (wide) |p| if (eql(u8, word, p[0])) return if (x.long) x.run(p[1], &.{gp1(v[0])}) else x.refuse("this built-in function on a processor of 32 bits");
            // One number in eax or rax.
            const gives = [_]struct { []const u8, []const u8, bool }{
                .{ "readeflags_u32", "\x9c\x58", false },
                .{ "readeflags_u64", "\x9c\x58", true },
                .{ "rdpid", "\xf3\x0f\xc7\xf8", false },
                .{ "rdfsbase32", "\xf3\x0f\xae\xc0", true },
                .{ "rdfsbase64", "\xf3\x48\x0f\xae\xc0", true },
                .{ "rdgsbase32", "\xf3\x0f\xae\xc8", true },
                .{ "rdgsbase64", "\xf3\x48\x0f\xae\xc8", true },
                // eax is -1 if the transaction begins here.
                .{ "xbegin", "\xb8\xff\xff\xff\xff\xc7\xf8\x00\x00\x00\x00", false },
            };
            for (gives) |p| if (eql(u8, word, p[0])) {
                if (p[2] and !x.long) return x.refuse("this built-in function on a processor of 32 bits");
                return (try x.give(p[1], &.{}, .int(ret.size), .void, 0, 0))[0];
            };
            // Areas of the processor's state: the address in rcx, which parts in edx:eax.
            const areas = [_]struct { []const u8, []const u8 }{
                .{ "xsave", "\x0f\xae\x21" },
                .{ "xrstor", "\x0f\xae\x29" },
                .{ "xsaveopt", "\x0f\xae\x31" },
                .{ "xsavec", "\x0f\xc7\x21" },
                .{ "xsaves", "\x0f\xc7\x29" },
                .{ "xrstors", "\x0f\xc7\x19" },
            };
            for (areas) |p| {
                const big = word.len == p[0].len + 2 and std.mem.startsWith(u8, word, p[0]) and std.mem.endsWith(u8, word, "64");
                if (!big and !eql(u8, word, p[0])) continue;
                if (big and !x.long) return x.refuse("this built-in function on a processor of 32 bits");
                const h = try x.halves(v[1]);
                var o: vector.Bytes = .{};
                if (big) o.byte(0x48) catch return error.Unsupported;
                o.many(p[1]) catch return error.Unsupported;
                return x.run(o.slice(), &.{ .{ v[0], Loc.gp(rcx) }, .{ h[0], Loc.gp(rax) }, .{ h[1], Loc.gp(rdx) } });
            }

            if (eql(u8, word, "emms")) return none;
            if (eql(u8, word, "vzeroupper") or eql(u8, word, "vzeroall")) {
                // Nothing lives in the upper halves across it, nor, for the second one, in the lower ones.
                _ = try x.code(if (eql(u8, word, "vzeroall")) "\xc5\xfc\x77" else "\xc5\xf8\x77", &.{}, .{ .sse = if (x.long) 0xffff else 0xff });
                return none;
            }
            if (eql(u8, word, "ldmxcsr")) {
                const t = try x.l.temp(4, 4);
                try x.l.store(.i32, t, v[0], true);
                return x.run("\x0f\xae\x10", &.{gp1(try x.l.addr(t))});
            }
            if (eql(u8, word, "stmxcsr")) {
                const t = try x.l.temp(4, 4);
                _ = try x.run("\x0f\xae\x18", &.{gp1(try x.l.addr(t))});
                return x.l.load(.i32, t, true);
            }
            if (eql(u8, word, "rdtsc")) return x.pair(try x.give("\x0f\x31", &.{}, .i32, .i32, rdx, 0));
            if (eql(u8, word, "rdtscp")) return x.pair(try x.give("\x0f\x01\xf9\x89\x0f", &.{.{ v[0], Loc.gp(rdi) }}, .i32, .i32, rdx, 1 << rcx));
            if (eql(u8, word, "rdpmc")) return x.pair(try x.give("\x0f\x33", &.{.{ v[0], Loc.gp(rcx) }}, .i32, .i32, rdx, 0));
            if (eql(u8, word, "xgetbv")) return x.pair(try x.give("\x0f\x01\xd0", &.{.{ v[0], Loc.gp(rcx) }}, .i32, .i32, rdx, 0));
            if (eql(u8, word, "xsetbv")) {
                const h = try x.halves(v[1]);
                return x.run("\x0f\x01\xd1", &.{ .{ v[0], Loc.gp(rcx) }, .{ h[0], Loc.gp(rax) }, .{ h[1], Loc.gp(rdx) } });
            }
            if (eql(u8, word, "rdpkru")) return (try x.give("\x0f\x01\xee", &.{.{ try x.l.con(.i32, 0), Loc.gp(rcx) }}, .i32, .void, 0, 1 << rdx))[0];
            if (eql(u8, word, "wrpkru")) {
                const z = try x.l.con(.i32, 0);
                return x.run("\x0f\x01\xef", &.{ gp1(v[0]), .{ z, Loc.gp(rcx) }, .{ z, Loc.gp(rdx) } });
            }
            if (eql(u8, word, "writeeflags_u32") or eql(u8, word, "writeeflags_u64")) {
                if (ret.kind == .void and !x.long and x.size(v[0]) == 8) return x.refuse("this built-in function on a processor of 32 bits");
                return x.run("\x50\x9d", &.{gp1(v[0])});
            }
            if (eql(u8, word, "xabort")) return x.run(&.{ 0xc6, 0xf8, @truncate(@as(u64, @bitCast(known[0].?))) }, &.{});
            // setne al
            if (eql(u8, word, "xtest")) return x.fit((try x.give("\x0f\x01\xd6\x0f\x95\xc0", &.{}, .i8, .void, 0, 0))[0], .i32, false);
            if (eql(u8, word, "monitor")) return x.run("\x0f\x01\xc8", &.{ gp1(v[0]), .{ v[1], Loc.gp(rcx) }, .{ v[2], Loc.gp(rdx) } });
            if (eql(u8, word, "mwait")) return x.run("\x0f\x01\xc9", &.{ .{ v[0], Loc.gp(rcx) }, gp1(v[1]) });
            // setc al
            if (eql(u8, word, "umwait")) return (try x.give("\xf2\x0f\xae\xf1\x0f\x92\xc0", &.{ .{ v[0], Loc.gp(rcx) }, .{ v[1], Loc.gp(rdx) }, gp1(v[2]) }, .i8, .void, 0, 0))[0];
            if (eql(u8, word, "tpause")) return (try x.give("\x66\x0f\xae\xf1\x0f\x92\xc0", &.{ .{ v[0], Loc.gp(rcx) }, .{ v[1], Loc.gp(rdx) }, gp1(v[2]) }, .i8, .void, 0, 0))[0];
            if (eql(u8, word, "invpcid")) return x.run("\x66\x0f\x38\x82\x01", &.{ gp1(v[0]), .{ v[1], Loc.gp(rcx) } });
            if (eql(u8, word, "movdir64b")) return x.run("\x66\x0f\x38\xf8\x01", &.{ gp1(v[0]), .{ v[1], Loc.gp(rcx) } });
            if (eql(u8, word, "directstore_u32")) return x.run("\x0f\x38\xf9\x08", &.{ gp1(v[0]), .{ v[1], Loc.gp(rcx) } });
            if (eql(u8, word, "directstore_u64")) {
                if (!x.long) return x.refuse("this built-in function on a processor of 32 bits");
                return x.run("\x48\x0f\x38\xf9\x08", &.{ gp1(v[0]), .{ try x.fit(v[1], .i64, false), Loc.gp(rcx) } });
            }
            if (eql(u8, word, "movnti")) {
                const big = x.size(v[1]) == 8;
                if (big and !x.long) return x.refuse("this built-in function on a processor of 32 bits");
                return x.run(if (big) "\x48\x0f\xc3\x08" else "\x0f\xc3\x08", &.{ gp1(v[0]), .{ v[1], Loc.gp(rcx) } });
            }
            if (std.mem.startsWith(u8, word, "rdrand") or std.mem.startsWith(u8, word, "rdseed")) {
                const bits = word[6..8];
                const ty: Ty = if (eql(u8, bits, "16")) .i16 else if (eql(u8, bits, "32")) .i32 else .i64;
                if (ty == .i64 and !x.long) return x.refuse("this built-in function on a processor of 32 bits");
                var o: vector.Bytes = .{};
                if (ty == .i16) o.byte(0x66) catch return error.Unsupported;
                if (ty == .i64) o.byte(0x48) catch return error.Unsupported;
                o.many(&.{ 0x0f, 0xc7, if (word[2] == 'r') 0xf0 else 0xf8, 0x0f, 0x92, 0xc1 }) catch return error.Unsupported;
                const r = try x.give(o.slice(), &.{}, ty, .i8, rcx, 0);
                try x.l.store(ty, .{ .p = v[0], .loose = 1 }, r[0], false);
                return x.fit(r[1], .i32, false);
            }
            if (std.mem.startsWith(u8, word, "addcarryx") or std.mem.startsWith(u8, word, "subborrow")) {
                const big = std.mem.endsWith(u8, word, "64");
                if (big and !x.long) return x.refuse("this built-in function on a processor of 32 bits");
                // add al, -1; adc or sbb ecx, edx; setc al
                var o: vector.Bytes = .{};
                o.many("\x04\xff") catch return error.Unsupported;
                if (big) o.byte(0x48) catch return error.Unsupported;
                o.many(&.{ if (word[0] == 'a') 0x11 else 0x19, 0xd1, 0x0f, 0x92, 0xc0 }) catch return error.Unsupported;
                const ty: Ty = if (big) .i64 else .i32;
                const r = try x.give(o.slice(), &.{ gp1(v[0]), .{ v[1], Loc.gp(rcx) }, .{ v[2], Loc.gp(rdx) } }, .i8, ty, rcx, 0);
                try x.l.store(ty, .{ .p = v[3], .loose = 1 }, r[1], false);
                return r[0];
            }
            if (std.mem.startsWith(u8, word, "pcmp")) return x.strings(word, v, known);
            if (eql(u8, word, "maskmovdqu")) return x.run("\x66\x0f\xf7\xc1", &.{ .{ v[0], sse(0) }, .{ v[1], sse(1) }, .{ v[2], Loc.gp(rdi) } });

            if (eql(u8, word, "lddqu")) return x.l.load(if (len == 1) .v4i64 else .v2i64, .{ .p = v[0], .loose = 1 }, false);
            if (eql(u8, word, "shift")) {
                const name = words.next().?;
                if (known[1]) |k| {
                    if (k == 0) return v[0];
                    const n = Name.of(name, "i");
                    // Negative ones are large: everything goes.
                    return x.opi(n.slice(), v[0], if (k < 0 or k > 255) 255 else k, len);
                }
                return x.op2(name, v[0], try x.op1("movdx", try x.fit(v[1], .i32, false), 0), len);
            }
            if (eql(u8, word, "lane") or eql(u8, word, "insert")) {
                var sig: Sig = .{ .text = b.sig };
                _ = sig.next();
                const t = sig.next().?;
                const e: Lane = .{ .size = t.size, .kind = if (t.kind == .flt) .flt else .int };
                if (eql(u8, word, "lane")) return x.extract(v[0], @intCast(known[1].? & (t.lanes - 1)), e);
                return x.insert(if (x.size(v[0]) == 8) try x.as(v[0], .v2i64) else v[0], try x.fit(v[1], .int(t.size), false), @intCast(known[2].? & (t.lanes - 1)), e);
            }
            if (eql(u8, word, "tzcnt")) {
                const ty: Ty = .int(ret.size);
                if (ty == .i64 and !x.long) return x.refuse("this built-in function on a processor of 32 bits");
                if (ty == .i16) return x.fit(try x.op1("tzcntl", try x.l.binc(.@"or", .i32, try x.fit(v[0], .i32, false), 0x10000), 0), .i16, false);
                const name = if (ty == .i64) "tzcntq" else "tzcntl";
                // An older processor reads it as bsf, which says nothing about 0.
                if (x.set.has(.bmi)) return x.op1(name, v[0], 0);
                return x.l.sel(ty, try x.l.cmpc(.eq, ty, v[0], 0), try x.l.con(ty, ty.bits()), try x.op1(name, v[0], 0));
            }
            if (eql(u8, word, "lzcnt")) {
                const ty: Ty = .int(ret.size);
                if (ty == .i64 and !x.long) return x.refuse("this built-in function on a processor of 32 bits");
                const w: Ty = if (ty == .i64) .i64 else .i32;
                const a = try x.fit(v[0], w, false);
                const r = if (x.set.has(.lzcnt))
                    try x.op1(if (w == .i64) "lzcntq" else "lzcntl", a, 0)
                else
                    try x.l.sel(w, try x.l.cmpc(.eq, w, a, 0), try x.l.con(w, w.bits()), try x.l.binc(.xor, w, try x.op1(if (w == .i64) "bsrq" else "bsrl", a, 0), w.bits() - 1));
                return if (ty == .i16) x.fit(try x.l.binc(.sub, .i32, r, 16), .i16, false) else r;
            }
            if (eql(u8, word, "mask")) return x.maskOp(words.next().?, v, known, ret);
            return x.memory(word, &words, v, known, len);
        }

        fn strings(x: *X, word: []const u8, v: []const V, known: []const ?i64) Err!V {
            // pcmp i|e str i|m [a c o s z] 128
            const implicit = word[4] == 'i';
            const to_mask = word[8] == 'm';
            const flag = word[9];
            const imm: u8 = @truncate(@as(u64, @bitCast(known[v.len - 1].?)));
            var o: vector.Bytes = .{};
            const b1 = if (implicit) v[1] else v[2];
            o.many(&.{ 0x66, 0x0f, 0x3a, @as(u8, if (to_mask) 0x60 else 0x61) + (if (implicit) @as(u8, 2) else 0), 0xc1, imm }) catch return error.Unsupported;
            var args: [4][2]u32 = .{ .{ v[0], sse(0) }, .{ b1, sse(1) }, undefined, undefined };
            if (!implicit) {
                args[2] = gp1(v[1]);
                args[3] = .{ v[3], Loc.gp(rdx) };
            }
            const a = args[0..if (implicit) 2 else 4];
            // Which of the results nobody asked for changes too.
            if (to_mask) return (try x.code(o.slice(), a, .{ .ret = .{ .{ .ty = .v2i64, .loc = sse(0) }, .{} } }))[0];
            if (flag == '1') return (try x.code(o.slice(), a, .{ .ret = .{ .{ .ty = .i32, .loc = Loc.gp(rcx) }, .{} } }))[0];
            o.many(&.{ 0x0f, switch (flag) {
                'a' => 0x97,
                'c' => 0x92,
                'o' => 0x90,
                's' => 0x98,
                else => 0x94,
            }, 0xc0 }) catch return error.Unsupported;
            return x.fit((try x.give(o.slice(), a, .i8, .void, 0, 1 << rcx))[0], .i32, false);
        }

        /// Operations on masks of AVX-512, which are numbers here.
        fn maskOp(x: *X, name: []const u8, v: []const V, known: []const ?i64, ret: Type) Err!V {
            const l = x.l;
            const ty = l.f.typeOf(v[0]);
            const eql = std.mem.eql;
            if (ty == .i64 and !x.long) return x.refuse("this built-in function on a processor of 32 bits");
            if (eql(u8, name, "mov")) return v[0];
            if (eql(u8, name, "and")) return l.bin(.@"and", ty, v[0], v[1]);
            if (eql(u8, name, "or")) return l.bin(.@"or", ty, v[0], v[1]);
            if (eql(u8, name, "xor")) return l.bin(.xor, ty, v[0], v[1]);
            if (eql(u8, name, "add")) return l.bin(.add, ty, v[0], v[1]);
            if (eql(u8, name, "not")) return l.binc(.xor, ty, v[0], -1);
            if (eql(u8, name, "xnor")) return l.binc(.xor, ty, try l.bin(.xor, ty, v[0], v[1]), -1);
            if (eql(u8, name, "andn")) return l.bin(.@"and", ty, try l.binc(.xor, ty, v[0], -1), v[1]);
            if (eql(u8, name, "shiftli") or eql(u8, name, "shiftri")) {
                const n = known[1].? & 0xff;
                if (n >= ty.bits()) return l.con(ty, 0);
                return if (n == 0) v[0] else l.binc(if (name[5] == 'l') .shl else .shr, ty, v[0], n);
            }
            if (eql(u8, name, "unpck")) {
                // The lower half of the second one, and above it that of the first.
                const half: i64 = ty.bits() / 2;
                const lower = try l.bin(.@"and", ty, v[1], try l.con(ty, (@as(i64, 1) << @intCast(half)) - 1));
                return l.bin(.@"or", ty, try l.binc(.shl, ty, v[0], half), lower);
            }
            const t = if (eql(u8, name, "ortestz") or eql(u8, name, "ortestc"))
                try l.bin(.@"or", ty, v[0], v[1])
            else if (eql(u8, name, "testz"))
                try l.bin(.@"and", ty, v[0], v[1])
            else if (eql(u8, name, "testc"))
                try l.bin(.@"and", ty, try l.binc(.xor, ty, v[0], -1), v[1])
            else
                return x.refuse("this built-in function");
            return l.conv(.zext, .int(ret.size), .i8, try l.cmpc(.eq, ty, t, if (eql(u8, name, "ortestc")) -1 else 0));
        }

        /// Accesses under a mask. The words behind the name: prefix, map, opcode, W.
        fn memory(x: *X, word: []const u8, words: anytype, v: []const V, known: []const ?i64, len: u2) Err!V {
            const eql = std.mem.eql;
            var f: [4]u8 = undefined;
            for (&f) |*q| q.* = std.fmt.parseInt(u8, words.next() orelse return x.refuse("this built-in function"), 16) catch return error.Unsupported;
            const pp: vector.Prefix = @fromBackingInt(@as(u2, @intCast(f[0])));
            const vty: Ty = if (len == 1) .v4i64 else .v2i64;
            var p: vector.Put = .{ .how = .vex, .pp = pp, .map = f[1], .op = f[2], .w = f[3] != 0, .len = len, .rm = .{ .mem = .{ .base = rax } } };
            if (eql(u8, word, "load")) {
                p.vvvv = 1;
                const o = try x.one(p);
                return (try x.code(o.slice(), &.{ gp1(v[0]), .{ v[1], sse(1) } }, .{ .ret = .{ .{ .ty = vty, .loc = sse(0) }, .{} } }))[0];
            }
            if (eql(u8, word, "store")) {
                p.vvvv = 1;
                const o = try x.one(p);
                return x.run(o.slice(), &.{ gp1(v[0]), .{ v[1], sse(1) }, .{ v[2], sse(0) } });
            }
            if (eql(u8, word, "gather")) {
                // What stays, the address, the indexes, the mask, the scale.
                p.vvvv = 2;
                p.rm = .{ .mem = .{ .base = rax, .index = 1, .scale = try x.scale(known[4]) } };
                const o = try x.one(p);
                return (try x.code(o.slice(), &.{ .{ v[0], sse(0) }, gp1(v[1]), .{ v[2], sse(1) }, .{ v[3], sse(2) } }, .{ .sse = 1 << 2, .ret = .{ .{ .ty = vty, .loc = sse(0) }, .{} } }))[0];
            }
            p.how = .evex;
            p.k = 1;
            const gathers = eql(u8, word, "kgather") or eql(u8, word, "kscatter");
            const m = if (gathers) v[if (word[1] == 'g') 3 else 1] else v[2];
            const lanes = x.size(m) * 8;
            if (lanes == 64 and !x.long) return x.refuse("this built-in function on a processor of 32 bits");
            // The mask comes in ecx: kmov k1, ecx
            var o: vector.Bytes = .{};
            vector.put(&o, .{ .how = .vex, .pp = if (lanes <= 16) .none else .xf2, .op = 0x92, .w = lanes > 32, .reg = 1, .rm = .{ .reg = rcx } }) catch return error.Unsupported;
            if (gathers) {
                const store = word[1] == 's';
                p.rm = .{ .mem = .{ .base = rax, .index = 1, .scale = try x.scale(known[4]) } };
                vector.put(&o, p) catch return error.Unsupported;
                // (address, mask, indexes, what) or (what stays, address, indexes, mask)
                if (store) return x.run(o.slice(), &.{ gp1(v[0]), .{ v[1], Loc.gp(rcx) }, .{ v[2], sse(1) }, .{ v[3], sse(0) } });
                return (try x.code(o.slice(), &.{ .{ v[0], sse(0) }, gp1(v[1]), .{ v[2], sse(1) }, .{ v[3], Loc.gp(rcx) } }, .{ .ret = .{ .{ .ty = vty, .loc = sse(0) }, .{} } }))[0];
            }
            vector.put(&o, p) catch return error.Unsupported;
            if (eql(u8, word, "kload")) return (try x.code(o.slice(), &.{ gp1(v[0]), .{ v[1], sse(0) }, .{ v[2], Loc.gp(rcx) } }, .{ .ret = .{ .{ .ty = vty, .loc = sse(0) }, .{} } }))[0];
            if (eql(u8, word, "kstore")) return x.run(o.slice(), &.{ gp1(v[0]), .{ v[1], sse(0) }, .{ v[2], Loc.gp(rcx) } });
            return x.refuse("this built-in function");
        }
        fn scale(x: *X, known: ?i64) Err!u2 {
            return switch (known orelse 0) {
                1 => 0,
                2 => 1,
                4 => 2,
                8 => 3,
                else => x.refuse("this distance of elements in memory"),
            };
        }

        /// `__builtin_nontemporal_store` of a vector of 16 or 32 bytes to an aligned place. False: an ordinary store does.
        pub fn stream(x: *X, p: V, v: V) Err!bool {
            const n = x.size(v);
            if (n != 16 and n != 32) return false;
            const o = try x.one(.{ .how = if (x.avx()) .vex else .sse, .op = 0x2b, .len = @intFromBool(n == 32), .rm = .{ .mem = .{ .base = rax } } });
            _ = try x.run(o.slice(), &.{ gp1(p), .{ v, sse(0) } });
            return true;
        }
    };
}

// ---- vectors in memory, by element ----

/// The builder for code in front of an instruction.
const Before = struct {
    f: *ir.Func,
    at: V,
    ptr: Ty,

    fn add(l: *Before, i: ir.Inst) ir.Error!V {
        return l.f.before(l.at, i);
    }
    fn con(l: *Before, ty: Ty, n: i64) ir.Error!V {
        return l.f.iconst(l.at, ty, n);
    }
    fn bin(l: *Before, o: ir.Op, ty: Ty, a: V, b: V) ir.Error!V {
        return l.add(.{ .op = o, .ty = ty, .a = a, .b = b });
    }
    fn binc(l: *Before, o: ir.Op, ty: Ty, a: V, n: i64) ir.Error!V {
        return l.add(.{ .op = o, .ty = ty, .a = a, .imm = ir.signExtend(n, ty.bits()) });
    }
    fn conv(l: *Before, o: ir.Op, ty: Ty, from: Ty, a: V) ir.Error!V {
        return l.add(.{ .op = o, .ty = ty, .from = from, .a = a });
    }
};

const Access = struct { slot: u32, off: u32, size: u32, v: V };

/// Variables that are vectors and are also read or written by element: every access becomes one of
/// the whole vector, so that mem2reg.sig can keep it in a register. For functions as the front end
/// built them, before `optimize`.
pub fn elements(f: *ir.Func, s: *ir.Scratch, set: Set, long: bool) ir.Error!void {
    if (f.ns == 0) return;
    const mark = s.pos;
    defer s.pos = mark;
    const fixed = try s.fill(bool, f.ns, false);
    for (fixed, f.slots[0..f.ns]) |*x, *slot| x.* = slot.keep or slot.size < 16;
    // The place behind an address is a distance.
    const uses = try s.fill(u32, f.n, 0);
    for (0..f.nb) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            var k: u32 = 0;
            while (f.operand(v, k)) |p| : (k += 1) if (p.* != none) {
                uses[p.*] += 1;
            };
        }
    }
    for (0..f.nb) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            if ((i.op != .load and i.op != .store) or i.a == none) continue;
            const sum = i.a;
            const p = &f.insts[sum];
            if (p.op != .add or p.b != none or p.a == none or f.insts[p.a].op != .slot) continue;
            const off = i.imm + p.imm;
            if (off != @as(i32, @truncate(off))) continue;
            i.imm = off;
            i.a = p.a;
            uses[p.a] += 1;
            uses[sum] -= 1;
            if (uses[sum] == 0) f.remove(sum);
        }
    }
    var count: usize = 0;
    var some = false;
    for (0..f.nb) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            const access = i.op == .load or i.op == .store;
            var k: u32 = 0;
            while (f.operand(v, k)) |p| : (k += 1) {
                if (p.* == none) continue;
                const d = &f.insts[p.*];
                if (d.op != .slot) continue;
                if (k == 0 and access and i.b == none and !i.flags.@"volatile" and !i.flags.ordered and
                    d.imm + i.imm >= 0 and d.imm + i.imm + i.ty.size() <= f.slots[d.aux].size)
                {
                    count += 1;
                    if (i.ty.isVec()) some = true;
                } else fixed[d.aux] = true;
            }
        }
    }
    if (!some) return;
    const list0 = try s.take(Access, count);
    var n: usize = 0;
    for (0..f.nb) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            if (i.op != .load and i.op != .store) continue;
            const d = &f.insts[i.a];
            if (d.op != .slot or fixed[d.aux]) continue;
            list0[n] = .{ .slot = d.aux, .off = @intCast(d.imm + i.imm), .size = i.ty.size(), .v = v };
            n += 1;
        }
    }
    const list = list0[0..n];
    std.mem.sortUnstable(Access, list, {}, struct {
        fn less(_: void, a: Access, b: Access) bool {
            if (a.slot != b.slot) return a.slot < b.slot;
            if (a.off != b.off) return a.off < b.off;
            return a.v < b.v;
        }
    }.less);
    var g: usize = 0;
    while (g < n) {
        const first = list[g].off;
        var end = first + list[g].size;
        var j = g + 1;
        while (j < n and list[j].slot == list[g].slot and list[j].off < end) : (j += 1) end = @max(end, list[j].off + list[j].size);
        const group = list[g..j];
        g = j;
        const bytes = end - first;
        if (bytes != 16 and !(bytes == 32 and set.has(.avx))) continue;
        var parts = false;
        var all = false;
        const fits = for (group) |a| {
            if (a.size == bytes) {
                all = true;
                continue;
            }
            parts = true;
            if (a.size == 0 or (a.off - first) % a.size != 0) break false;
        } else true;
        if (!fits or !parts or !all) continue;
        for (group) |a| if (a.size != bytes) try viaWhole(f, a, first, bytes, set, long);
    }
}
fn viaWhole(f: *ir.Func, a: Access, first: u32, bytes: u32, set: Set, long: bool) ir.Error!void {
    var l: Before = .{ .f = f, .at = a.v, .ptr = f.ptr };
    var x: For(Before, ir.Error) = .{ .l = &l, .set = set, .long = long };
    const ty = whole(bytes).?;
    const low = f.insts[a.v];
    const base = low.imm - (a.off - first);
    const all = try l.add(.{ .op = .load, .ty = ty, .a = low.a, .imm = base });
    const at = a.off - first;
    const e: Lane = .{ .size = @intCast(@min(8, a.size)), .kind = if (low.ty.isFloat()) .flt else .int };
    if (low.op == .load) {
        const r = if (a.size == 16) try x.as(try x.chunk(all, at / 16), low.ty) else try x.extract(all, at / a.size, e);
        const i = &f.insts[a.v];
        i.op = .copy;
        i.a = r;
        i.imm = 0;
        i.flags = .{};
        return;
    }
    const r = if (a.size == 16) try x.op2i("insertf128", all, low.c, at / 16, 1) else try x.insert(all, low.c, at / a.size, e);
    const i = &f.insts[a.v];
    i.ty = ty;
    i.c = r;
    i.imm = base;
}
