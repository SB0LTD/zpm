//! How C functions pass arguments and results: System V x86-64, Windows x64, AAPCS64,
//! Apple's ARM64 and Windows on ARM64; the conventions of 32-bit x86, AAPCS for ARM of 32 bits,
//! and those of RISC-V and LoongArch.
//!
//! A front end describes a type by its size, its alignment and its scalar parts (`Type`),
//! and gets back where the bytes go. No allocator, no dependency on a front end's types.
//!
//!     var s: State = .init(.sysv, variadic);
//!     const r = s.ret(result_type);            // first: a hidden pointer takes a register
//!     for (params) |t| const a = s.arg(t, named);
//!     s.stack                                  // bytes of stack arguments
//!     s.pops()                                 // how many of them the callee takes off
//!
//! With words of 4 bytes, a part of 8 in a general register is in that and the next one (on x86
//! in eax and edx).

const std = @import("std");
const ir = @import("ir.sig");
const Loc = ir.Loc;

pub const Abi = enum {
    sysv,
    win64,
    aapcs64,
    apple_arm64,
    win_arm64,
    // RISC-V and LoongArch: the size of a word, and of the floats that have registers.
    lp64,
    lp64f,
    lp64d,
    ilp32,
    ilp32f,
    ilp32d,
    // ARM of 32 bits, without and with float registers.
    aapcs,
    aapcs_vfp,
    // x86 of 32 bits: whose structs, and who takes the arguments off the stack.
    sysv32_cdecl,
    sysv32_stdcall,
    sysv32_fastcall,
    sysv32_thiscall,
    msvc32_cdecl,
    msvc32_stdcall,
    msvc32_fastcall,
    msvc32_thiscall,
    mingw32_cdecl,
    mingw32_stdcall,
    mingw32_fastcall,
    mingw32_thiscall,

    /// ARM64.
    pub fn isArm(a: Abi) bool {
        return switch (a) {
            .aapcs64, .apple_arm64, .win_arm64 => true,
            else => false,
        };
    }
    pub fn isArm32(a: Abi) bool {
        return a == .aapcs or a == .aapcs_vfp;
    }
    pub fn isX86(a: Abi) bool {
        return a.x86() != null;
    }
    /// Bytes of a general register.
    pub fn word(a: Abi) u32 {
        return switch (a) {
            .sysv, .win64, .aapcs64, .apple_arm64, .win_arm64, .lp64, .lp64f, .lp64d => 8,
            else => 4,
        };
    }
    /// What the stack pointer is a multiple of at a call.
    pub fn stackAlign(a: Abi) u32 {
        return if (a.isArm32()) 8 else 16;
    }

    pub const X86 = struct {
        system: enum { sysv, msvc, mingw },
        how: How,
        pub const How = enum { cdecl, stdcall, fastcall, thiscall };
    };
    pub fn x86(a: Abi) ?X86 {
        return switch (a) {
            .sysv32_cdecl => .{ .system = .sysv, .how = .cdecl },
            .sysv32_stdcall => .{ .system = .sysv, .how = .stdcall },
            .sysv32_fastcall => .{ .system = .sysv, .how = .fastcall },
            .sysv32_thiscall => .{ .system = .sysv, .how = .thiscall },
            .msvc32_cdecl => .{ .system = .msvc, .how = .cdecl },
            .msvc32_stdcall => .{ .system = .msvc, .how = .stdcall },
            .msvc32_fastcall => .{ .system = .msvc, .how = .fastcall },
            .msvc32_thiscall => .{ .system = .msvc, .how = .thiscall },
            .mingw32_cdecl => .{ .system = .mingw, .how = .cdecl },
            .mingw32_stdcall => .{ .system = .mingw, .how = .stdcall },
            .mingw32_fastcall => .{ .system = .mingw, .how = .fastcall },
            .mingw32_thiscall => .{ .system = .mingw, .how = .thiscall },
            else => null,
        };
    }
    /// The same system's convention with another word for it.
    pub fn with(a: Abi, how: X86.How) Abi {
        const x = a.x86() orelse return a;
        return switch (x.system) {
            .sysv => switch (how) {
                .cdecl => .sysv32_cdecl,
                .stdcall => .sysv32_stdcall,
                .fastcall => .sysv32_fastcall,
                .thiscall => .sysv32_thiscall,
            },
            .msvc => switch (how) {
                .cdecl => .msvc32_cdecl,
                .stdcall => .msvc32_stdcall,
                .fastcall => .msvc32_fastcall,
                .thiscall => .msvc32_thiscall,
            },
            .mingw => switch (how) {
                .cdecl => .mingw32_cdecl,
                .stdcall => .mingw32_stdcall,
                .fastcall => .mingw32_fastcall,
                .thiscall => .mingw32_thiscall,
            },
        };
    }
    /// Bytes of the floats that RISC-V and LoongArch pass in float registers.
    fn flen(a: Abi) u32 {
        return switch (a) {
            .lp64f, .ilp32f => 4,
            .lp64d, .ilp32d => 8,
            else => 0,
        };
    }
};

/// Where 32-bit x86 gives back a float or a double.
pub const st0: u32 = @import("x86_32.sig").top;

/// A scalar inside a type. `size` 16 of kind `float` is binary128 or a vector.
pub const Leaf = struct {
    off: u32,
    size: u32,
    kind: Kind,

    pub const Kind = enum { int, float, vector, x87 };
};

pub const Type = struct {
    size: u32,
    alignment: u32,
    /// A struct, union or array, or a complex number.
    aggregate: bool = false,
    /// Parts in any order; of a union those of all its members. More than `max_leaves` are not
    /// needed: a type of more than 64 bytes goes through memory everywhere.
    leaves: []const Leaf,
    /// A field that is not where its alignment wants it (`packed`).
    unaligned: bool = false,
    /// A complex number: Windows and System V treat it as a struct, `complex long double` not.
    complex: bool = false,
    /// There is a union in it: RISC-V and LoongArch pass it as integers.
    has_union: bool = false,
};

pub const max_leaves = 64;

/// Bytes [off, off + size) of a value and where they are.
pub const Part = struct { off: u32, size: u32, loc: u32 };

pub const Pass = struct {
    kind: Kind,
    /// Of an argument the last one may be all the rest, on the stack (ARM of 32 bits).
    parts: [5]Part = undefined,
    n: u8 = 0,
    /// Windows x64, floats in a call of a variadic function: the same bits in this register too.
    also: u32 = ir.none,

    pub const Kind = enum {
        /// No bytes.
        ignore,
        /// In `parts`.
        parts,
        /// The value's bytes themselves on the stack, at the one part's location.
        stack,
        /// A pointer to a copy the caller made; its place is the one part's.
        pointer,
        /// Results only, 80 bits: st(0), and st(1) for the second half of a complex number.
        x87,
    };
    pub fn slice(p: *const Pass) []const Part {
        return p.parts[0..p.n];
    }
    fn one(kind: Kind, size: u32, loc: u32) Pass {
        var p: Pass = .{ .kind = kind, .n = 1 };
        p.parts[0] = .{ .off = 0, .size = size, .loc = loc };
        return p;
    }
    fn add(p: *Pass, off: u32, size: u32, loc: u32) void {
        p.parts[p.n] = .{ .off = off, .size = size, .loc = loc };
        p.n += 1;
    }
};

const sysv_gp = [_]u8{ 7, 6, 2, 1, 8, 9 };
const win_gp = [_]u8{ 1, 2, 8, 9 };

pub const State = struct {
    abi: Abi,
    variadic: bool,
    gp: u32 = 0,
    sse: u32 = 0,
    stack: u32 = 0,
    /// ARM of 32 bits: s0 to s15 that are free.
    free: u32 = 0xffff,
    /// The address of the result's memory is the first argument on the stack.
    hidden: bool = false,
    /// RISC-V and LoongArch: the first register for words and for floats; `loongarch`
    /// changes them, the conventions are the same.
    word0: u32 = 10,
    sse0: u32 = 10,

    pub fn init(abi: Abi, variadic: bool) State {
        return .{ .abi = abi, .variadic = variadic, .stack = if (abi == .win64) 32 else 0 };
    }

    /// `init` for LoongArch: a0 is r4 and fa0 is f0.
    pub fn loongarch(abi: Abi) State {
        var s: State = .init(abi, false);
        s.word0 = 4;
        s.sse0 = 0;
        return s;
    }

    /// After all arguments: how many bytes of them the callee takes off the stack.
    pub fn pops(s: *const State) u32 {
        const x = s.abi.x86() orelse return 0;
        if (x.how != .cdecl and !s.variadic) return s.stack;
        return if (s.hidden and x.system == .sysv) 4 else 0;
    }

    /// Where the result is. `pointer`: the caller passes the address of memory for it, at the
    /// part's location, and on x86-64 the callee gives that address back in rax.
    pub fn ret(s: *State, t: Type) Pass {
        if (t.size == 0) return .{ .kind = .ignore };
        switch (s.abi) {
            .sysv => {
                if (isX87(t)) return .{ .kind = .x87, .n = if (t.complex) 2 else 1 };
                var class: [2]Class = undefined;
                if (!classify(t, &class)) {
                    s.gp = 1;
                    return .one(.pointer, 8, Loc.gp(7));
                }
                var g: u32 = 0;
                var x: u32 = 0;
                return eightbytes(t, &class, &.{ 0, 2 }, &g, &x);
            },
            .win64 => {
                if (!t.aggregate) {
                    const l = t.leaves[0];
                    if ((l.kind == .float and t.size <= 8) or (l.kind == .vector and t.size == 16)) return .one(.parts, t.size, Loc.sse(0));
                    // A 128-bit integer comes back in xmm0.
                    if (l.kind == .int and t.size == 16) return .one(.parts, 16, Loc.sse(0));
                }
                if (winDirect(t)) return .one(.parts, t.size, Loc.gp(0));
                s.gp = 1;
                return .one(.pointer, 8, Loc.gp(1));
            },
            .lp64, .lp64f, .lp64d, .ilp32, .ilp32f, .ilp32d => {
                const w = s.abi.word();
                if (t.size > 2 * w) {
                    s.gp = 1;
                    return .one(.pointer, w, Loc.gp(s.first()));
                }
                var r: State = .init(s.abi, false);
                r.word0 = s.word0;
                r.sse0 = s.sse0;
                return r.argRisc(t, true);
            },
            .aapcs, .aapcs_vfp => return s.retArm32(t),
            .aapcs64, .apple_arm64, .win_arm64 => {
                // Results are never treated as those of variadic functions.
                if (hfa(t)) |size| {
                    var p: Pass = .{ .kind = .parts };
                    var off: u32 = 0;
                    while (off < t.size) : (off += size) p.add(off, size, Loc.sse(p.n));
                    return p;
                }
                if (t.size > 16) return .one(.pointer, 8, Loc.gp(8));
                var p: Pass = .{ .kind = .parts };
                var off: u32 = 0;
                while (off < t.size) : (off += 8) p.add(off, @min(8, t.size - off), Loc.gp(p.n));
                return p;
            },
            else => return s.retX86(t),
        }
    }

    /// `named`: a parameter of the prototype, not one behind `...`.
    pub fn arg(s: *State, t: Type, named: bool) Pass {
        if (t.size == 0) return .{ .kind = .ignore };
        return switch (s.abi) {
            .sysv => s.argSysV(t),
            .win64 => s.argWin64(t),
            .aapcs64, .apple_arm64, .win_arm64 => s.argArm(t, named),
            .lp64, .lp64f, .lp64d, .ilp32, .ilp32f, .ilp32d => s.argRisc(t, named),
            .aapcs, .aapcs_vfp => s.argArm32(t),
            else => s.argX86(t),
        };
    }

    fn argSysV(s: *State, t: Type) Pass {
        var class: [2]Class = undefined;
        if (!isX87(t) and classify(t, &class)) {
            var g: u32 = 0;
            var x: u32 = 0;
            const n = words(t);
            for (class[0..n]) |c| switch (c) {
                .int => g += 1,
                .sse, .sse16 => x += 1,
                .up => {},
            };
            if (s.gp + g <= 6 and s.sse + x <= 8) return eightbytes(t, &class, &sysv_gp, &s.gp, &s.sse);
        }
        return s.onStack(t, @max(8, t.alignment), 8);
    }

    fn argWin64(s: *State, t: Type) Pass {
        const k = s.gp;
        s.gp += 1;
        const direct = winDirect(t);
        const kind: Pass.Kind = if (direct) .parts else .pointer;
        const size: u32 = if (direct) t.size else 8;
        if (k >= 4) {
            s.stack = 32 + 8 * (k - 4) + 8;
            return .one(kind, size, Loc.stack(s.stack - 8));
        }
        if (direct and !t.aggregate and t.leaves[0].kind == .float) {
            var p: Pass = .one(.parts, size, Loc.sse(k));
            if (s.variadic) p.also = Loc.gp(win_gp[k]);
            return p;
        }
        return .one(kind, size, Loc.gp(win_gp[k]));
    }

    fn argArm(s: *State, t: Type, named: bool) Pass {
        const apple = s.abi == .apple_arm64;
        const as_ints = s.abi == .win_arm64 and s.variadic;
        if (apple and !named) {
            if (t.size > 16 and hfa(t) == null) return .one(.pointer, 8, Loc.stack(s.take(8, 8, 8)));
            return s.onStack(t, @max(8, t.alignment), 8);
        }
        if (!as_ints) if (hfa(t)) |size| {
            const n = t.size / size;
            if (s.sse + n <= 8) {
                var p: Pass = .{ .kind = .parts };
                for (0..n) |_| {
                    p.add(p.n * size, size, Loc.sse(s.sse));
                    s.sse += 1;
                }
                return p;
            }
            s.sse = 8;
            if (apple) return s.onStack(t, t.alignment, 1);
            return s.onStack(t, @max(8, @min(16, t.alignment)), 8);
        };
        if (t.size > 16) {
            if (s.gp < 8) {
                s.gp += 1;
                return .one(.pointer, 8, Loc.gp(s.gp - 1));
            }
            return .one(.pointer, 8, Loc.stack(s.take(8, 8, 8)));
        }
        const n = (t.size + 7) / 8;
        const wide = t.alignment >= 16;
        if (wide and !apple) s.gp = std.mem.alignForward(u32, s.gp, 2);
        if (s.gp + n <= 8) {
            var p: Pass = .{ .kind = .parts };
            for (0..n) |_| {
                p.add(8 * p.n, @min(8, t.size - 8 * p.n), Loc.gp(s.gp));
                s.gp += 1;
            }
            return p;
        }
        if (as_ints and s.gp == 7 and !wide) {
            // The registers are the first 64 bytes of one area of arguments.
            s.gp = 8;
            var p: Pass = .{ .kind = .parts };
            p.add(0, 8, Loc.gp(7));
            p.add(8, t.size - 8, Loc.stack(s.take(8, 8, 8)));
            return p;
        }
        s.gp = 8;
        if (apple and !t.aggregate) return s.onStack(t, t.alignment, 1);
        return s.onStack(t, if (wide) 16 else 8, 8);
    }

    // RISC-V and LoongArch: eight registers for words and eight for floats.

    /// The first of the registers for words.
    fn first(s: *const State) u32 {
        return s.word0;
    }
    fn argRisc(s: *State, t: Type, named: bool) Pass {
        const w = s.abi.word();
        const a0 = s.first();
        if (t.size > 2 * w) {
            if (s.gp < 8) {
                s.gp += 1;
                return .one(.pointer, w, Loc.gp(a0 + s.gp - 1));
            }
            return .one(.pointer, w, Loc.stack(s.take(w, w, w)));
        }
        if (named) if (s.floats(t)) |p| return p;
        const wide = t.alignment >= 2 * w;
        // Only a variable argument begins at an even register.
        if (wide and !named) s.gp = std.mem.alignForward(u32, s.gp, 2);
        if (s.gp >= 8) return s.onStack(t, if (wide) 2 * w else w, w);
        const n = (t.size + w - 1) / w;
        if (w == 4 and !t.aggregate and n == 2 and s.gp + 2 <= 8) {
            s.gp += 2;
            return .one(.parts, 8, Loc.gp(a0 + s.gp - 2));
        }
        var p: Pass = .{ .kind = .parts };
        for (0..n) |_| {
            const off = w * p.n;
            const size = @min(w, t.size - off);
            if (s.gp < 8) {
                p.add(off, size, Loc.gp(a0 + s.gp));
                s.gp += 1;
            } else p.add(off, size, Loc.stack(s.take(w, w, w)));
        }
        return p;
    }
    /// One or two floats, or a float and an integer, each in a register of its own; null: not so.
    fn floats(s: *State, t: Type) ?Pass {
        const w = s.abi.word();
        const f = s.abi.flen();
        if (f == 0 or t.has_union or t.unaligned or t.leaves.len == 0 or t.leaves.len > 2) return null;
        var n: u32 = 0;
        for (t.leaves) |l| switch (l.kind) {
            .float => {
                if (l.size > f) return null;
                n += 1;
            },
            .int => if (l.size > w) return null,
            .vector, .x87 => return null,
        };
        const g = @as(u32, @intCast(t.leaves.len)) - n;
        if (n == 0 or s.sse + n > 8 or s.gp + g > 8) return null;
        var p: Pass = .{ .kind = .parts };
        for (t.leaves) |l| if (l.kind == .float) {
            p.add(l.off, l.size, Loc.sse(s.sse0 + s.sse));
            s.sse += 1;
        } else {
            p.add(l.off, l.size, Loc.gp(s.first() + s.gp));
            s.gp += 1;
        };
        return p;
    }

    // ARM of 32 bits.

    /// `n` single registers next to each other, the first a multiple of `step`; null: from now
    /// on floats go to the stack.
    fn singles(s: *State, n: u32, step: u32) ?u32 {
        const set = (@as(u32, 1) << @intCast(n)) - 1;
        var k: u32 = 0;
        while (k + n <= 16) : (k += step) {
            const m = set << @intCast(k);
            if (s.free & m != m) continue;
            s.free &= ~m;
            return k;
        }
        s.free = 0;
        return null;
    }
    fn argArm32(s: *State, t: Type) Pass {
        const wide = t.alignment >= 8;
        if (s.abi == .aapcs_vfp and !s.variadic) if (armFloats(t)) |size| {
            const n = t.size / size;
            // A half is alone in a single register.
            const one = @max(1, size / 4);
            const k = s.singles(n * one, one) orelse return s.onStack(t, if (wide) 8 else 4, 4);
            var p: Pass = .{ .kind = .parts };
            for (0..n) |i| p.add(@intCast(i * size), size, armFloat(k + one * @as(u32, @intCast(i)), size));
            return p;
        };
        if (wide) s.gp = std.mem.alignForward(u32, s.gp, 2);
        const n = (t.size + 3) / 4;
        // What does not fit is divided, but only when nothing is on the stack yet.
        if (s.gp >= 4 or (s.gp + n > 4 and s.stack != 0)) {
            s.gp = 4;
            return s.onStack(t, if (wide) 8 else 4, 4);
        }
        if (!t.aggregate and t.size == 8) {
            s.gp += 2;
            return .one(.parts, 8, Loc.gp(s.gp - 2));
        }
        var p: Pass = .{ .kind = .parts };
        var off: u32 = 0;
        while (off < t.size and s.gp < 4) : (off += 4) {
            p.add(off, @min(4, t.size - off), Loc.gp(s.gp));
            s.gp += 1;
        }
        if (off < t.size) p.add(off, t.size - off, Loc.stack(s.take(t.size - off, 4, 4)));
        return p;
    }
    fn retArm32(s: *State, t: Type) Pass {
        if (s.abi == .aapcs_vfp and !s.variadic) if (armFloats(t)) |size| {
            var p: Pass = .{ .kind = .parts };
            // Three or four single ones are two double registers, as far as they are whole.
            const join = size == 4 and t.size > 8;
            var off: u32 = 0;
            while (off < t.size) {
                const part: u32 = if (join and t.size - off >= 8) 8 else size;
                p.add(off, part, armFloat(off / 4, part));
                off += part;
            }
            return p;
        };
        if (t.size <= 4) return .one(.parts, t.size, Loc.gp(0));
        if (t.size <= 8 and !t.aggregate) return .one(.parts, t.size, Loc.gp(0));
        s.gp = 1;
        return .one(.pointer, 4, Loc.gp(0));
    }

    // x86 of 32 bits.

    fn argX86(s: *State, t: Type) Pass {
        const x = s.abi.x86().?;
        var wide = false;
        for (t.leaves) |l| {
            if (l.size == 16 and (l.kind == .vector or l.kind == .float)) wide = true;
        }
        if (!s.variadic) {
            if (!t.aggregate and t.leaves[0].kind == .vector and t.size == 16 and s.sse < 3) {
                s.sse += 1;
                return .one(.parts, 16, Loc.sse(s.sse - 1));
            }
            const n: u32 = switch (x.how) {
                .cdecl, .stdcall => 0,
                .fastcall => 2,
                .thiscall => 1,
            };
            if (s.gp < n and !t.aggregate and t.size <= 4 and t.leaves[0].kind == .int) {
                s.gp += 1;
                // ecx, then edx.
                return .one(.parts, t.size, Loc.gp(s.gp));
            }
        }
        return s.onStack(t, if (wide) 16 else 4, 4);
    }
    fn retX86(s: *State, t: Type) Pass {
        const x = s.abi.x86().?;
        const kind = if (t.leaves.len == 0) Leaf.Kind.int else t.leaves[0].kind;
        if (kind == .x87 and !t.aggregate) return .{ .kind = .x87, .n = 1 };
        if (!t.aggregate) switch (kind) {
            .float => {
                if (t.size == 2) return .one(.parts, 2, Loc.sse(0));
                if (t.size <= 8) return .one(.parts, t.size, st0);
            },
            .vector => if (t.size == 16) return .one(.parts, 16, Loc.sse(0)),
            .int => if (t.size <= 8) return .one(.parts, t.size, Loc.gp(0)),
            .x87 => {},
        } else if (x.system != .sysv or t.complex) {
            if (x.system == .mingw and t.leaves.len == 1 and kind == .float and t.leaves[0].size == t.size and (t.size == 4 or t.size == 8))
                return .one(.parts, t.size, st0);
            switch (t.size) {
                1, 2, 4, 8 => return .one(.parts, t.size, Loc.gp(0)),
                else => {},
            }
        }
        if (x.how == .fastcall and !s.variadic) {
            s.gp = 1;
            return .one(.pointer, 4, Loc.gp(1));
        }
        s.hidden = true;
        s.stack = 4;
        return .one(.pointer, 4, Loc.stack(0));
    }

    fn take(s: *State, size: u32, alignment: u32, round: u32) u32 {
        const at = std.mem.alignForward(u32, s.stack, alignment);
        s.stack = std.mem.alignForward(u32, at + size, round);
        return at;
    }
    fn onStack(s: *State, t: Type, alignment: u32, round: u32) Pass {
        return .one(.stack, t.size, Loc.stack(s.take(t.size, alignment, round)));
    }
};

/// One to four floats of 32 or 64 bits and nothing else, or one of 16: that size.
fn armFloats(t: Type) ?u32 {
    const size = hfa(t) orelse return null;
    if (t.leaves[0].kind != .float) return null;
    return switch (size) {
        2 => if (t.size == 2 and !t.aggregate) 2 else null,
        4, 8 => size,
        else => null,
    };
}
/// The float register of ARM that begins with s`k`, as the optimizer names it.
fn armFloat(k: u32, size: u32) u32 {
    return if (size == 8) Loc.sse(k / 2) else Loc.sse(32 + k);
}

fn words(t: Type) u32 {
    return (t.size + 7) / 8;
}

/// `long double`, alone or complex or as all there is in a struct (for results).
fn isX87(t: Type) bool {
    if (t.leaves.len == 0 or t.leaves[0].kind != .x87) return false;
    if (t.complex) return true;
    if (t.size > 16) return false;
    for (t.leaves) |l| if (l.kind != .x87) return false;
    return true;
}

const Class = enum { int, sse, sse16, up };

/// The classes of the eightbytes, or false for memory.
fn classify(t: Type, class: *[2]Class) bool {
    if (t.size > 16 or t.unaligned) return false;
    var seen: [2]bool = .{ false, false };
    class.* = .{ .sse, .sse };
    for (t.leaves) |l| {
        if (l.size == 0) continue;
        switch (l.kind) {
            .x87 => return false,
            .int => {
                var k = l.off / 8;
                while (k <= (l.off + l.size - 1) / 8) : (k += 1) {
                    class[k] = .int;
                    seen[k] = true;
                }
            },
            .float, .vector => {
                if (l.size == 16) {
                    if (!seen[0] or class[0] != .int) class[0] = .sse16;
                    if (!seen[1]) class[1] = .up;
                    seen = .{ true, true };
                } else {
                    seen[l.off / 8] = true;
                    if (class[l.off / 8] == .up) class[l.off / 8] = .sse;
                }
            },
        }
    }
    // A union of a 16-byte vector and integers: each half by itself.
    if (class[0] == .sse16 and class[1] != .up) class[0] = .sse;
    if (class[1] == .up and class[0] != .sse16) class[1] = .sse;
    return true;
}

fn eightbytes(t: Type, class: *const [2]Class, gps: []const u8, g: *u32, x: *u32) Pass {
    var p: Pass = .{ .kind = .parts };
    for (class[0..words(t)], 0..) |c, k| {
        const off: u32 = @intCast(8 * k);
        switch (c) {
            .int => {
                p.add(off, @min(8, t.size - off), Loc.gp(gps[g.*]));
                g.* += 1;
            },
            .sse, .sse16 => {
                p.add(off, if (c == .sse16) 16 else @min(8, t.size - off), Loc.sse(x.*));
                x.* += 1;
            },
            .up => {},
        }
    }
    return p;
}

/// Windows x64 passes 1, 2, 4 and 8 bytes as they are.
fn winDirect(t: Type) bool {
    if (!t.aggregate and t.leaves[0].kind == .x87) return false;
    return switch (t.size) {
        1, 2, 4, 8 => true,
        // An odd _BitInt is as wide as its register.
        else => false,
    };
}

/// One to four floats (or vectors) of one size and nothing else: that size.
fn hfa(t: Type) ?u32 {
    if (t.leaves.len == 0) return null;
    const size = t.leaves[0].size;
    const kind = t.leaves[0].kind;
    if (size == 0 or t.size > 4 * size or t.size % size != 0) return null;
    // Every place must be taken: padding is not part of such a type.
    var taken: u32 = 0;
    for (t.leaves) |l| {
        if (l.kind != kind or l.kind == .int or l.kind == .x87 or l.size != size or l.off % size != 0) return null;
        taken |= @as(u32, 1) << @intCast(l.off / size);
    }
    if (taken != (@as(u32, 1) << @intCast(t.size / size)) - 1) return null;
    return size;
}

const testing = std.testing;
fn int(size: u32) Type {
    return .{ .size = size, .alignment = size, .leaves = switch (size) {
        1 => &.{.{ .off = 0, .size = 1, .kind = .int }},
        4 => &.{.{ .off = 0, .size = 4, .kind = .int }},
        8 => &.{.{ .off = 0, .size = 8, .kind = .int }},
        else => &.{.{ .off = 0, .size = 16, .kind = .int }},
    } };
}
const f64_: Type = .{ .size = 8, .alignment = 8, .leaves = &.{.{ .off = 0, .size = 8, .kind = .float }} };
const f80_: Type = .{ .size = 16, .alignment = 16, .leaves = &.{.{ .off = 0, .size = 10, .kind = .x87 }} };
/// struct { double a; int b; }
const mixed: Type = .{ .size = 16, .alignment = 8, .aggregate = true, .leaves = &.{
    .{ .off = 0, .size = 8, .kind = .float },
    .{ .off = 8, .size = 4, .kind = .int },
} };
/// struct { float x, y, z; }
const three: Type = .{ .size = 12, .alignment = 4, .aggregate = true, .leaves = &.{
    .{ .off = 0, .size = 4, .kind = .float },
    .{ .off = 4, .size = 4, .kind = .float },
    .{ .off = 8, .size = 4, .kind = .float },
} };
const big: Type = .{ .size = 24, .alignment = 8, .aggregate = true, .leaves = &.{
    .{ .off = 0, .size = 8, .kind = .int },
    .{ .off = 8, .size = 8, .kind = .int },
    .{ .off = 16, .size = 8, .kind = .int },
} };

test "System V" {
    var s: State = .init(.sysv, false);
    const r = s.ret(big);
    try testing.expectEqual(Pass.Kind.pointer, r.kind);
    const a = s.arg(mixed, true);
    try testing.expectEqual(@as(u8, 2), a.n);
    try testing.expectEqual(Loc.sse(0), a.parts[0].loc);
    try testing.expectEqual(Loc.gp(6), a.parts[1].loc);
    try testing.expectEqual(@as(u32, 8), a.parts[1].size);
    const b = s.arg(f80_, true);
    try testing.expectEqual(Pass.Kind.stack, b.kind);
    const c = s.arg(big, true);
    try testing.expectEqual(Loc.stack(16), c.parts[0].loc);
    const d = s.arg(three, true);
    try testing.expectEqual(Loc.sse(1), d.parts[0].loc);
    try testing.expectEqual(@as(u32, 4), d.parts[1].size);
    for (0..3) |_| _ = s.arg(int(8), true);
    // One register is left: a pair goes to the stack whole, and the next one still gets it.
    try testing.expectEqual(Pass.Kind.stack, s.arg(int(16), true).kind);
    try testing.expectEqual(Loc.gp(9), s.arg(int(4), true).parts[0].loc);
    var q: State = .init(.sysv, false);
    try testing.expectEqual(Pass.Kind.x87, q.ret(f80_).kind);
}

test "Windows x64" {
    var s: State = .init(.win64, true);
    try testing.expectEqual(Loc.gp(1), s.ret(mixed).parts[0].loc);
    const a = s.arg(f64_, true);
    try testing.expectEqual(Loc.sse(1), a.parts[0].loc);
    try testing.expectEqual(Loc.gp(2), a.also);
    try testing.expectEqual(Pass.Kind.pointer, s.arg(three, true).kind);
    _ = s.arg(int(4), true);
    try testing.expectEqual(Loc.stack(32), s.arg(int(4), true).parts[0].loc);
    try testing.expectEqual(@as(u32, 40), s.stack);
}

test "ARM64" {
    var s: State = .init(.aapcs64, false);
    try testing.expectEqual(Loc.gp(8), s.ret(big).parts[0].loc);
    _ = s.arg(int(4), true);
    try testing.expectEqual(Loc.gp(2), s.arg(int(16), true).parts[0].loc);
    const h = s.arg(three, true);
    try testing.expectEqual(@as(u8, 3), h.n);
    try testing.expectEqual(Loc.sse(2), h.parts[2].loc);
    try testing.expectEqual(Pass.Kind.pointer, s.arg(big, true).kind);
    var a: State = .init(.apple_arm64, true);
    _ = a.arg(int(8), true);
    try testing.expectEqual(Loc.stack(0), a.arg(int(4), false).parts[0].loc);
    try testing.expectEqual(Loc.stack(8), a.arg(f64_, false).parts[0].loc);
    var w: State = .init(.win_arm64, true);
    try testing.expectEqual(Loc.gp(0), w.arg(f64_, true).parts[0].loc);
    for (0..6) |_| _ = w.arg(int(8), true);
    const split = w.arg(mixed, false);
    try testing.expectEqual(Loc.gp(7), split.parts[0].loc);
    try testing.expectEqual(Loc.stack(0), split.parts[1].loc);
}

const i64_4: Type = .{ .size = 8, .alignment = 4, .leaves = &.{.{ .off = 0, .size = 8, .kind = .int }} };
const f32_: Type = .{ .size = 4, .alignment = 4, .leaves = &.{.{ .off = 0, .size = 4, .kind = .float }} };

test "RISC-V and LoongArch" {
    var s: State = .init(.lp64d, true);
    try testing.expectEqual(Loc.gp(10), s.ret(big).parts[0].loc);
    // A double and an int, each where it is at home.
    const a = s.arg(mixed, true);
    try testing.expectEqual(Loc.sse(10), a.parts[0].loc);
    try testing.expectEqual(Loc.gp(11), a.parts[1].loc);
    // Three floats are 12 bytes of integers.
    const b = s.arg(three, true);
    try testing.expectEqual(Loc.gp(12), b.parts[0].loc);
    try testing.expectEqual(@as(u32, 4), b.parts[1].size);
    try testing.expectEqual(Loc.gp(14), s.arg(f64_, false).parts[0].loc);
    // A variable argument of 16 bytes begins at an even register.
    try testing.expectEqual(Loc.gp(16), s.arg(int(16), false).parts[0].loc);
    try testing.expectEqual(Pass.Kind.stack, s.arg(int(8), false).kind);
    var l: State = .loongarch(.lp64d);
    try testing.expectEqual(Loc.sse(0), l.ret(mixed).parts[0].loc);
    try testing.expectEqual(Loc.gp(4), l.arg(int(8), true).parts[0].loc);
    var w: State = .init(.ilp32d, false);
    for (0..7) |_| _ = w.arg(int(4), true);
    // Half of it in a7, half on the stack.
    const d = w.arg(int(8), true);
    try testing.expectEqual(@as(u8, 2), d.n);
    try testing.expectEqual(Loc.gp(17), d.parts[0].loc);
    try testing.expectEqual(Loc.stack(0), d.parts[1].loc);
}

test "ARM of 32 bits" {
    var s: State = .init(.aapcs, false);
    _ = s.arg(int(4), true);
    try testing.expectEqual(Loc.gp(2), s.arg(int(8), true).parts[0].loc);
    try testing.expectEqual(Loc.stack(0), s.arg(int(4), true).parts[0].loc);
    var q: State = .init(.aapcs, false);
    try testing.expectEqual(Pass.Kind.pointer, q.ret(three).kind);
    const a = q.arg(big, true);
    // r1 is skipped for its alignment; r2 and r3, then the stack.
    try testing.expectEqual(@as(u8, 3), a.n);
    try testing.expectEqual(Loc.gp(2), a.parts[0].loc);
    try testing.expectEqual(@as(u32, 16), a.parts[2].size);
    var h: State = .init(.aapcs_vfp, false);
    const r = h.ret(three);
    try testing.expectEqual(Loc.sse(0), r.parts[0].loc);
    try testing.expectEqual(Loc.sse(34), r.parts[1].loc);
    try testing.expectEqual(Loc.sse(32), h.arg(f32_, true).parts[0].loc);
    try testing.expectEqual(Loc.sse(1), h.arg(f64_, true).parts[0].loc);
    // The hole before the double is filled.
    try testing.expectEqual(Loc.sse(33), h.arg(f32_, true).parts[0].loc);
}

test "x86 of 32 bits" {
    var s: State = .init(.sysv32_cdecl, false);
    try testing.expectEqual(Loc.stack(0), s.ret(mixed).parts[0].loc);
    try testing.expectEqual(Loc.stack(4), s.arg(int(4), true).parts[0].loc);
    try testing.expectEqual(Loc.stack(8), s.arg(i64_4, true).parts[0].loc);
    try testing.expectEqual(@as(u32, 16), s.stack);
    try testing.expectEqual(@as(u32, 4), s.pops());
    var f: State = .init(.mingw32_fastcall, false);
    try testing.expectEqual(st0, f.ret(f64_).parts[0].loc);
    try testing.expectEqual(Loc.gp(1), f.arg(int(4), true).parts[0].loc);
    try testing.expectEqual(Loc.gp(2), f.arg(int(1), true).parts[0].loc);
    try testing.expectEqual(Loc.stack(0), f.arg(int(4), true).parts[0].loc);
    try testing.expectEqual(@as(u32, 4), f.pops());
    try testing.expectEqual(Abi.msvc32_stdcall, Abi.msvc32_cdecl.with(.stdcall));
}
