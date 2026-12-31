//! Machine instructions of 32-bit x86, and their bytes (Intel SDM volume 2).
//!
//! Registers: 0-7 general (encoding order), 8-15 vector, 16 the top of the x87 stack.
//! `Code` is a sink that lays the bytes out, picks the short form of every jump that can have
//! it, and lists what the linker has to fill in.

const std = @import("std");
const ir = @import("ir.sig");
const x86_vector = @import("x86_vector.sig");
const Ty = ir.Ty;
const B = ir.B;
const none = ir.none;

pub const eax = 0;
pub const ecx = 1;
pub const edx = 2;
pub const ebx = 3;
pub const esp = 4;
pub const ebp = 5;
pub const esi = 6;
pub const edi = 7;
pub const vec = 8;
pub const st0 = 16;
pub const no_reg: u8 = 0xff;

pub const Cond = enum(u4) { o, no, b, ae, e, ne, be, a, s, ns, p, np, l, ge, le, g };
pub fn invert(c: Cond) Cond {
    return @fromBackingInt(@intCast(@backingInt(c) ^ 1));
}
pub fn cond(cc: ir.Cc) Cond {
    return switch (cc) {
        .eq => .e,
        .ne => .ne,
        .slt => .l,
        .sle => .le,
        .sgt => .g,
        .sge => .ge,
        .ult => .b,
        .ule => .be,
        .ugt => .a,
        .uge => .ae,
    };
}

pub const Mem = struct {
    base: u8 = no_reg,
    index: u8 = no_reg,
    scale: u8 = 0,
    disp: i32 = 0,
    /// A symbol whose address is a constant, added to the rest.
    sym: u32 = none,
};
pub const Arg = union(enum) { none, reg: u8, imm: i64, mem: Mem };

/// How the program reaches a symbol.
pub const How = enum(u8) {
    /// Its address is a constant.
    absolute,
    /// At a fixed distance from the code.
    relative,
    /// Through the global offset table.
    got,
    /// Through the pointer the loader fills in for a DLL's symbol.
    import,
    /// A thread-local variable at a fixed distance from gs:0.
    tls_gs,
    /// The same, but the dynamic loader knows the distance: from the global offset table, which is at
    /// a constant address (`tls_ie`) or found from the code (`tls_ie_pic`).
    tls_ie,
    tls_ie_pic,
    /// A thread-local variable of any module, by a call of C's `___tls_get_addr`: only for
    /// `.call_sym`. The address is in eax then, and ecx, edx and the vector registers are lost.
    tls_gd,
    /// A thread-local variable of a Windows program: fs:[2Ch], `_tls_index`, its place in .tls.
    tls_fs,
};

pub const Op = enum(u8) {
    // ty is the width; d is the first operand, b the second
    mov, // reg <- reg, imm or mem
    store, // mem b <- reg a, or imm
    lea,
    movzx, // from: the narrow type
    movsx,
    add,
    @"or",
    adc,
    sbb,
    @"and",
    sub,
    xor,
    cmp,
    @"test",
    imul,
    imul3, // d <- b * imm
    shl, // by imm, or by cl when b is a register
    shr,
    sar,
    rol,
    shld, // d takes the bits a loses; by imm or cl
    shrd,
    neg,
    not,
    bswap,
    mul, // edx:eax <- eax * b
    imul1,
    div, // eax, edx <- edx:eax / b
    idiv,
    cdq,
    bsf,
    bsr,
    tzcnt,
    lzcnt,
    popcnt,
    setcc,
    cmov,
    xchg, // d, a
    xchg_mem, // d <-> b
    xadd_mem, // d <- b, b <- b + d
    cas_mem, // b <- a if b is eax; eax <- b
    cas8_mem, // b <- ecx:ebx if b is edx:eax; edx:eax <- b
    xchg8_mem, // b <- ecx:ebx, edx:eax <- b; starts with b's value (or any other) in edx:eax
    xadd8_mem, // b <- b + the 8 bytes at m2, edx:eax <- b; ecx and ebx are lost
    mfence,
    push,
    pop,
    // control
    jmp, // aux: block
    jcc,
    call_sym, // aux: symbol, how; d: a free register if it is `.got`
    call, // b: reg or mem
    // the end of a function whose frame is gone, instead of a return
    jmp_sym, // as `.call_sym`, without thread-local variables
    jmp_reg, // b: reg or mem
    ret, // imm: bytes of arguments to take off
    ud2,
    endbr, // a target of indirect branches
    /// Touches every page from esp down to d, which is a whole number of them below.
    probe,
    /// d <- the address of symbol aux plus imm. Leaves the flags alone.
    sym,
    // vector registers; ty is the shape
    fmov,
    fload,
    fstore, // mem b <- a
    movd, // between a general and a vector register, or mem; 32 bits
    movq, // vector <- 8 bytes of memory, the rest 0
    fadd,
    fsub,
    fmul,
    fdiv,
    fmin,
    fmax,
    fsqrt,
    fand,
    fxor,
    fround, // imm: mode
    fcmp, // ucomis d, b
    fcmpeq, // d <- all ones where d is b
    fcmpne,
    cvt_int_float, // from .i32
    cvt_float_int, // to .i32; from: the float type
    cvt_float,
    vadd,
    vsub,
    vmul,
    vand,
    vor,
    vxor,
    vshl, // by imm
    vshr,
    vsar,
    vones, // all ones
    shuffle, // pshufd, imm
    shuffle_low, // pshuflw, imm
    interleave, // the low halves of d and b, by element
    fcmov, // d <- b if cc; a jump over the copy
    // x87
    fld, // st0 <- mem b
    fstp, // mem b <- st0, or nowhere
    fild,
    fistp,
    /// Instructions as `M.bytes`, which is there only during the call.
    bytes,
};

pub const M = struct {
    op: Op,
    ty: Ty = .i32,
    from: Ty = .void,
    cc: Cond = .o,
    d: u8 = no_reg,
    a: u8 = no_reg,
    b: Arg = .none,
    m2: Mem = .{},
    imm: i64 = 0,
    aux: u32 = none,
    how: How = .absolute,
    loc: u32 = 0,
    bytes: ?*const x86_vector.Bytes = null,
};

/// A place the linker writes.
pub const Ref = struct {
    at: u32,
    /// The caller's symbol; none for the two that are always the same.
    sym: u32,
    kind: Kind,
    addend: i32,

    /// S: the symbol, A: `addend`, P: the place. The field is 32 bits.
    pub const Kind = enum(u8) {
        /// S + A
        abs,
        /// S + A - P
        rel,
        /// S + A - P of a call: may go to a stub
        call,
        /// the distance of the symbol's entry in the global offset table from the table, + A
        got,
        /// the table's address + A - P
        gotpc,
        /// S + A - the thread pointer
        tls_gs,
        /// the address of the table's entry with that distance
        tls_ie,
        /// the distance of that entry from the table, + A
        tls_got,
        /// the distance from the table of the two entries that `___tls_get_addr` reads, + A
        tls_gd,
        /// like `got`, of the function `___tls_get_addr`
        tls_call,
        /// the address of the pointer to the DLL's symbol
        import,
        /// the address of the variable `_tls_index`
        tls_index,
        /// S + A - the start of its section
        secrel,
    };
};

pub const Bytes = struct {
    b: [48]u8 = undefined,
    n: usize = 0,
    refs: [3]Ref = undefined,
    nr: usize = 0,

    pub fn slice(e: *const Bytes) []const u8 {
        return e.b[0..e.n];
    }
    fn byte(e: *Bytes, x: u32) void {
        e.b[e.n] = @truncate(x);
        e.n += 1;
    }
    fn code(e: *Bytes, bytes: []const u8) void {
        for (bytes) |x| e.byte(x);
    }
    fn word(e: *Bytes, x: i64) void {
        const u: u64 = @bitCast(x);
        for (0..4) |k| e.byte(@truncate(u >> @intCast(8 * k)));
    }
    fn half(e: *Bytes, x: i64) void {
        const u: u64 = @bitCast(x);
        for (0..2) |k| e.byte(@truncate(u >> @intCast(8 * k)));
    }
    fn ref(e: *Bytes, kind: Ref.Kind, sym: u32, addend: i64) error{Unsupported}!void {
        e.refs[e.nr] = .{ .at = @intCast(e.n), .sym = sym, .kind = kind, .addend = std.math.cast(i32, addend) orelse return error.Unsupported };
        e.nr += 1;
        e.word(0);
    }
    /// The ModRM byte with `reg` in its middle, and what follows it.
    fn rm(e: *Bytes, reg: u32, x: Arg) error{Unsupported}!void {
        const mid = (reg & 7) << 3;
        const m = switch (x) {
            .reg => |g| {
                if (g >= st0) return error.Unsupported;
                return e.byte(0xc0 | mid | (g & 7));
            },
            .mem => |m| m,
            else => return error.Unsupported,
        };
        if (m.index == esp or m.scale > 3) return error.Unsupported;
        const known = m.sym == none;
        if (m.base == no_reg) {
            if (m.index == no_reg) {
                e.byte(mid | 5);
            } else {
                e.byte(mid | 4);
                e.byte((@as(u32, m.scale) << 6) | (@as(u32, m.index) << 3) | 5);
            }
            return if (known) e.word(m.disp) else e.ref(.abs, m.sym, m.disp);
        }
        const mod: u32 = if (!known) 2 else if (m.disp == 0 and m.base != ebp) 0 else if (m.disp >= -128 and m.disp <= 127) 1 else 2;
        if (m.index != no_reg or m.base == esp) {
            e.byte((mod << 6) | mid | 4);
            e.byte((@as(u32, m.scale) << 6) | ((if (m.index == no_reg) 4 else @as(u32, m.index)) << 3) | m.base);
        } else e.byte((mod << 6) | mid | m.base);
        if (mod == 1) e.byte(@as(u8, @bitCast(@as(i8, @intCast(m.disp)))));
        if (mod == 2) {
            if (known) e.word(m.disp) else try e.ref(.abs, m.sym, m.disp);
        }
    }
    /// [reg + a distance the linker knows]
    fn far(e: *Bytes, d: u32, base: u32, kind: Ref.Kind, sym: u32, addend: i64) error{Unsupported}!void {
        e.byte(0x80 | (d << 3) | base);
        try e.ref(kind, sym, addend);
    }
    /// The register becomes the address of the global offset table.
    fn table(e: *Bytes, d: u32) error{Unsupported}!void {
        // call to the next instruction; pop: where that is.
        e.byte(0xe8);
        e.word(0);
        e.byte(0x58 + d);
        // The field is 3 bytes behind the address that was popped.
        e.byte(0x8d);
        try e.far(d, d, .gotpc, none, 3);
    }
    /// [a place the linker knows]
    fn at(e: *Bytes, d: u32, kind: Ref.Kind, sym: u32, addend: i64) error{Unsupported}!void {
        e.byte((d << 3) | 5);
        try e.ref(kind, sym, addend);
    }
};

fn small(x: i64) bool {
    return x >= -128 and x <= 127;
}
/// An immediate as the type sees it.
fn trim(x: i64, ty: Ty) i64 {
    return ir.signExtend(x, ty.bits());
}
fn wide(ty: Ty) error{Unsupported}!bool {
    return switch (ty) {
        .i8 => false,
        .i16, .i32 => true,
        else => error.Unsupported,
    };
}
/// The prefix of a scalar or packed float operation.
fn shape(e: *Bytes, ty: Ty) error{Unsupported}!void {
    switch (ty) {
        .f32 => e.byte(0xf3),
        .f64 => e.byte(0xf2),
        .v2f64 => e.byte(0x66),
        .v4f32 => {},
        else => return error.Unsupported,
    }
}
fn general(g: u8, ty: Ty) error{Unsupported}!u32 {
    if (g >= 8 or (ty == .i8 and g >= 4)) return error.Unsupported;
    return g;
}
fn vector(g: u8) error{Unsupported}!u32 {
    if (g < vec or g >= st0) return error.Unsupported;
    return g - vec;
}
fn isVector(x: Arg) bool {
    return x != .reg or (x.reg >= vec and x.reg < st0);
}
fn isGeneral(x: Arg, ty: Ty) bool {
    return x != .reg or x.reg < @as(u8, if (ty == .i8) 4 else 8);
}

/// The bytes of `m`. Jumps are `Code`'s.
pub fn encode(m: M) error{Unsupported}!Bytes {
    var e: Bytes = .{};
    const ty = m.ty;
    if (ty.size() == 32 and m.op != .bytes) {
        // Only what moves a value, with AVX.
        const load = m.op == .fload or m.op == .fmov;
        if (m.op != .fxor and !load and m.op != .fstore) return error.Unsupported;
        const g = try vector(if (m.op == .fstore) m.a else m.d);
        if (m.op == .fxor) {
            // The lower half clears the upper one.
            if (m.b != .reg or m.b.reg != m.d) return error.Unsupported;
            e.code(&.{ 0xc5, @intCast(0x80 | ((~g & 15) << 3)), 0x57 });
        } else {
            if ((m.op == .fmov) != (m.b == .reg) or !isVector(m.b)) return error.Unsupported;
            e.code(&.{ 0xc5, 0xfc, @as(u8, switch (m.op) {
                .fmov => 0x28,
                .fload => 0x10,
                else => 0x11,
            }) });
        }
        try e.rm(g, m.b);
        return e;
    }
    switch (m.op) {
        .bytes => {
            const b = (m.bytes orelse return error.Unsupported).slice();
            if (b.len > e.b.len) return error.Unsupported;
            e.code(b);
        },
        .mov => {
            if (ty != .i32) return error.Unsupported;
            const d = try general(m.d, .i32);
            if (m.b == .imm) {
                e.byte(0xb8 + d);
                e.word(m.b.imm);
            } else {
                if (!isGeneral(m.b, .i32)) return error.Unsupported;
                e.byte(0x8b);
                try e.rm(d, m.b);
            }
        },
        .store => {
            if (m.b != .mem) return error.Unsupported;
            const w: u32 = @intFromBool(try wide(ty));
            if (ty == .i16) e.byte(0x66);
            if (m.a != no_reg) {
                e.byte(0x88 | w);
                try e.rm(try general(m.a, ty), m.b);
            } else {
                e.byte(0xc6 | w);
                try e.rm(0, m.b);
                if (ty == .i8) e.byte(@truncate(@as(u64, @bitCast(m.imm)))) else if (ty == .i16) e.half(m.imm) else e.word(m.imm);
            }
        },
        .lea => {
            if (m.b != .mem) return error.Unsupported;
            e.byte(0x8d);
            try e.rm(try general(m.d, .i32), m.b);
        },
        .movzx, .movsx => {
            if ((m.from != .i8 and m.from != .i16) or !isGeneral(m.b, m.from)) return error.Unsupported;
            e.byte(0x0f);
            e.byte(@as(u32, if (m.op == .movzx) 0xb6 else 0xbe) | @intFromBool(m.from == .i16));
            try e.rm(try general(m.d, .i32), m.b);
        },
        .add, .@"or", .adc, .sbb, .@"and", .sub, .xor, .cmp => {
            const n: u32 = switch (m.op) {
                .add => 0,
                .@"or" => 1,
                .adc => 2,
                .sbb => 3,
                .@"and" => 4,
                .sub => 5,
                .xor => 6,
                else => 7,
            };
            const w: u32 = @intFromBool(try wide(ty));
            if (ty == .i16) e.byte(0x66);
            // Memory as the first operand, with a constant.
            if (m.d == no_reg or m.b == .imm) {
                const to: Arg = if (m.d == no_reg) m.b else .{ .reg = @intCast(try general(m.d, ty)) };
                if (m.d == no_reg and to != .mem) return error.Unsupported;
                const x = trim(if (m.d == no_reg) m.imm else m.b.imm, ty);
                if (ty == .i8) {
                    e.byte(0x80);
                    try e.rm(n, to);
                    e.byte(@truncate(@as(u64, @bitCast(x))));
                } else if (small(x)) {
                    e.byte(0x83);
                    try e.rm(n, to);
                    e.byte(@truncate(@as(u64, @bitCast(x))));
                } else {
                    if (m.d == eax) e.byte((n << 3) | 5) else {
                        e.byte(0x81);
                        try e.rm(n, to);
                    }
                    if (ty == .i16) e.half(x) else e.word(x);
                }
            } else {
                if (!isGeneral(m.b, ty)) return error.Unsupported;
                e.byte((n << 3) | 2 | w);
                try e.rm(try general(m.d, ty), m.b);
            }
        },
        .@"test" => {
            const w: u32 = @intFromBool(try wide(ty));
            const d = try general(m.d, ty);
            if (ty == .i16) e.byte(0x66);
            if (m.b == .imm) {
                if (d == eax) e.byte(0xa8 | w) else {
                    e.byte(0xf6 | w);
                    try e.rm(0, .{ .reg = m.d });
                }
                const x = m.b.imm;
                if (ty == .i8) e.byte(@truncate(@as(u64, @bitCast(x)))) else if (ty == .i16) e.half(x) else e.word(x);
            } else {
                if (!isGeneral(m.b, ty)) return error.Unsupported;
                e.byte(0x84 | w);
                try e.rm(d, m.b);
            }
        },
        .imul => {
            if (ty != .i32 or m.b == .imm or !isGeneral(m.b, .i32)) return error.Unsupported;
            e.code(&.{ 0x0f, 0xaf });
            try e.rm(try general(m.d, .i32), m.b);
        },
        .imul3 => {
            if (ty != .i32 or !isGeneral(m.b, .i32)) return error.Unsupported;
            const x = trim(m.imm, .i32);
            e.byte(if (small(x)) 0x6b else 0x69);
            try e.rm(try general(m.d, .i32), m.b);
            if (small(x)) e.byte(@truncate(@as(u64, @bitCast(x)))) else e.word(x);
        },
        .shl, .shr, .sar, .rol => {
            if (ty != .i32) return error.Unsupported;
            const n: u32 = switch (m.op) {
                .rol => 0,
                .shl => 4,
                .shr => 5,
                else => 7,
            };
            const to: Arg = .{ .reg = @intCast(try general(m.d, .i32)) };
            switch (m.b) {
                .imm => |x| {
                    const k: u32 = @truncate(@as(u64, @bitCast(x)) & 31);
                    e.byte(if (k == 1) 0xd1 else 0xc1);
                    try e.rm(n, to);
                    if (k != 1) e.byte(k);
                },
                .reg => |g| {
                    if (g != ecx) return error.Unsupported;
                    e.byte(0xd3);
                    try e.rm(n, to);
                },
                else => return error.Unsupported,
            }
        },
        .shld, .shrd => {
            if (ty != .i32) return error.Unsupported;
            const by: u32 = switch (m.b) {
                .imm => 0,
                .reg => |g| if (g == ecx) 1 else return error.Unsupported,
                else => return error.Unsupported,
            };
            e.byte(0x0f);
            e.byte(@as(u32, if (m.op == .shld) 0xa4 else 0xac) | by);
            try e.rm(try general(m.a, .i32), .{ .reg = @intCast(try general(m.d, .i32)) });
            if (m.b == .imm) e.byte(@truncate(@as(u64, @bitCast(m.b.imm)) & 31));
        },
        .neg, .not => {
            if (ty != .i32) return error.Unsupported;
            e.byte(0xf7);
            try e.rm(if (m.op == .neg) 3 else 2, .{ .reg = @intCast(try general(m.d, .i32)) });
        },
        .mul, .imul1, .div, .idiv => {
            if (ty != .i32 or m.b == .imm or !isGeneral(m.b, .i32)) return error.Unsupported;
            e.byte(0xf7);
            try e.rm(switch (m.op) {
                .mul => 4,
                .imul1 => 5,
                .div => 6,
                else => 7,
            }, m.b);
        },
        .cdq => e.byte(0x99),
        .bswap => {
            e.byte(0x0f);
            e.byte(0xc8 + try general(m.d, .i32));
        },
        .bsf, .bsr, .tzcnt, .lzcnt, .popcnt => {
            if (ty != .i32 or m.b == .imm or !isGeneral(m.b, .i32)) return error.Unsupported;
            if (m.op != .bsf and m.op != .bsr) e.byte(0xf3);
            e.byte(0x0f);
            e.byte(switch (m.op) {
                .bsf, .tzcnt => 0xbc,
                .bsr, .lzcnt => 0xbd,
                else => 0xb8,
            });
            try e.rm(try general(m.d, .i32), m.b);
        },
        .setcc => {
            e.byte(0x0f);
            e.byte(0x90 + @as(u32, @backingInt(m.cc)));
            try e.rm(0, .{ .reg = @intCast(try general(m.d, .i8)) });
        },
        .cmov => {
            if (m.b == .imm or !isGeneral(m.b, .i32)) return error.Unsupported;
            e.byte(0x0f);
            e.byte(0x40 + @as(u32, @backingInt(m.cc)));
            try e.rm(try general(m.d, .i32), m.b);
        },
        .xchg => {
            const a = try general(m.a, .i32);
            const d = try general(m.d, .i32);
            if (a == eax or d == eax) return blk: {
                e.byte(0x90 + (a | d));
                break :blk e;
            };
            e.byte(0x87);
            try e.rm(a, .{ .reg = m.d });
        },
        .xchg_mem, .xadd_mem, .cas_mem => {
            if (m.b != .mem) return error.Unsupported;
            const w: u32 = @intFromBool(try wide(ty));
            if (m.op != .xchg_mem) e.byte(0xf0); // xchg locks by itself
            if (ty == .i16) e.byte(0x66);
            switch (m.op) {
                .xchg_mem => e.byte(0x86 | w),
                .xadd_mem => e.code(&.{ 0x0f, @intCast(0xc0 | w) }),
                else => e.code(&.{ 0x0f, @intCast(0xb0 | w) }),
            }
            try e.rm(try general(if (m.op == .cas_mem) m.a else m.d, ty), m.b);
        },
        .cas8_mem => {
            if (m.b != .mem) return error.Unsupported;
            e.code(&.{ 0xf0, 0x0f, 0xc7 });
            try e.rm(1, m.b);
        },
        .xchg8_mem, .xadd8_mem => {
            // Again until nobody was in between.
            if (m.b != .mem) return error.Unsupported;
            if (m.op == .xadd8_mem) {
                var hi = m.m2;
                hi.disp += 4;
                e.code(&.{ 0x8b, 0xd8, 0x8b, 0xca, 0x03 }); // mov ebx, eax; mov ecx, edx; add ebx, m2
                try e.rm(ebx, .{ .mem = m.m2 });
                e.byte(0x13); // adc ecx, m2 + 4
                try e.rm(ecx, .{ .mem = hi });
            }
            e.code(&.{ 0xf0, 0x0f, 0xc7 });
            try e.rm(1, m.b);
            e.byte(0x75); // jne to the start
            e.byte(@as(u8, @bitCast(-@as(i8, @intCast(e.n + 1)))));
        },
        .mfence => e.code(&.{ 0x0f, 0xae, 0xf0 }),
        .push => switch (m.b) {
            .reg => |g| e.byte(0x50 + try general(g, .i32)),
            .imm => |x0| {
                const x = trim(x0, .i32);
                e.byte(if (small(x)) 0x6a else 0x68);
                if (small(x)) e.byte(@truncate(@as(u64, @bitCast(x)))) else e.word(x);
            },
            .mem => {
                e.byte(0xff);
                try e.rm(6, m.b);
            },
            .none => return error.Unsupported,
        },
        .pop => switch (m.b) {
            .reg => |g| e.byte(0x58 + try general(g, .i32)),
            .mem => {
                e.byte(0x8f);
                try e.rm(0, m.b);
            },
            else => return error.Unsupported,
        },
        .jmp, .jcc => return error.Unsupported,
        .call_sym => switch (m.how) {
            .import => {
                e.byte(0xff);
                try e.at(2, .import, m.aux, 0);
            },
            // The stubs of position-independent code want the table's address in ebx: without them.
            .got => {
                const d = try general(m.d, .i32);
                try e.table(d);
                e.byte(0xff);
                try e.far(2, d, .got, m.aux, 0);
            },
            .tls_gd => {
                try e.table(ecx);
                // In this form linkers know the sequence.
                e.byte(0x8d);
                try e.far(eax, ecx, .tls_gd, m.aux, 0);
                e.byte(0xff);
                try e.far(2, ecx, .tls_call, none, 0);
            },
            else => {
                e.byte(0xe8);
                try e.ref(.call, m.aux, -4);
            },
        },
        .jmp_sym => switch (m.how) {
            .import => {
                e.byte(0xff);
                try e.at(4, .import, m.aux, 0);
            },
            .got => {
                const d = try general(m.d, .i32);
                try e.table(d);
                e.byte(0xff);
                try e.far(4, d, .got, m.aux, 0);
            },
            .absolute, .relative => {
                e.byte(0xe9);
                try e.ref(.call, m.aux, -4);
            },
            else => return error.Unsupported,
        },
        .jmp_reg => {
            if (m.b == .imm or !isGeneral(m.b, .i32)) return error.Unsupported;
            e.byte(0xff);
            try e.rm(4, m.b);
        },
        .call => {
            if (m.b == .imm or !isGeneral(m.b, .i32)) return error.Unsupported;
            e.byte(0xff);
            try e.rm(2, m.b);
        },
        .ret => {
            if (m.imm < 0 or m.imm > 0xffff) return error.Unsupported;
            e.byte(if (m.imm == 0) 0xc3 else 0xc2);
            if (m.imm != 0) e.half(m.imm);
        },
        .ud2 => e.code(&.{ 0x0f, 0x0b }),
        .endbr => e.code(&.{ 0xf3, 0x0f, 0x1e, 0xfb }),
        // sub esp, 4096; test [esp], esp; cmp esp, d; jne to the start
        .probe => e.code(&.{ 0x81, 0xec, 0x00, 0x10, 0x00, 0x00, 0x85, 0x24, 0x24, 0x3b, @intCast(0xe0 | try general(m.d, .i32)), 0x75, 0xf3 }),
        .sym => {
            const d = try general(m.d, .i32);
            switch (m.how) {
                .absolute => {
                    e.byte(0xb8 + d);
                    try e.ref(.abs, m.aux, m.imm);
                },
                .relative => {
                    // As in `Bytes.table`.
                    e.byte(0xe8);
                    e.word(0);
                    e.byte(0x58 + d);
                    e.byte(0x8d);
                    try e.far(d, d, .rel, m.aux, m.imm + 3);
                },
                .got => {
                    try e.table(d);
                    e.byte(0x8b);
                    try e.far(d, d, .got, m.aux, 0);
                },
                .tls_gd => return error.Unsupported,
                .tls_ie, .tls_ie_pic => {
                    if (m.how == .tls_ie_pic) try e.table(d);
                    e.byte(0x8b);
                    if (m.how == .tls_ie_pic) try e.far(d, d, .tls_got, m.aux, 0) else try e.at(d, .tls_ie, m.aux, 0);
                    // The flags stay as they are, so there is no addition from memory.
                    const t: u32 = if (d == eax) ecx else eax;
                    e.byte(0x50 + t);
                    e.code(&.{ 0x65, 0x8b });
                    try e.rm(t, .{ .mem = .{} });
                    e.byte(0x8d);
                    try e.rm(d, .{ .mem = .{ .base = @intCast(d), .index = @intCast(t), .disp = std.math.cast(i32, m.imm) orelse return error.Unsupported } });
                    e.byte(0x58 + t);
                },
                .import => {
                    e.byte(0x8b);
                    try e.at(d, .import, m.aux, 0);
                },
                .tls_gs => {
                    e.code(&.{ 0x65, 0x8b });
                    try e.rm(d, .{ .mem = .{} });
                    e.byte(0x8d);
                    try e.far(d, d, .tls_gs, m.aux, m.imm);
                },
                .tls_fs => {
                    const t: u32 = if (d == eax) ecx else eax;
                    e.code(&.{ 0x64, 0x8b });
                    try e.rm(d, .{ .mem = .{ .disp = 0x2c } });
                    e.byte(0x50 + t);
                    e.byte(0x8b);
                    try e.at(t, .tls_index, none, 0);
                    e.byte(0x8b);
                    try e.rm(d, .{ .mem = .{ .base = @intCast(d), .index = @intCast(t), .scale = 2 } });
                    e.byte(0x58 + t);
                    e.byte(0x8d);
                    try e.far(d, d, .secrel, m.aux, m.imm);
                },
            }
            if ((m.how == .got or m.how == .import) and m.imm != 0) {
                e.byte(0x8d);
                try e.rm(d, .{ .mem = .{ .base = @intCast(d), .disp = std.math.cast(i32, m.imm) orelse return error.Unsupported } });
            }
        },
        .fmov => {
            if (m.b != .reg or !isVector(m.b)) return error.Unsupported;
            e.code(&.{ 0x0f, 0x28 });
            try e.rm(try vector(m.d), m.b);
        },
        .fcmov => {
            if (m.b != .reg or !isVector(m.b)) return error.Unsupported;
            e.code(&.{ @as(u8, 0x70) + @backingInt(invert(m.cc)), 3, 0x0f, 0x28 });
            try e.rm(try vector(m.d), m.b);
        },
        .fload, .fstore => {
            if (m.b != .mem) return error.Unsupported;
            if (ty.size() == 32 or !ty.isSse()) return error.Unsupported;
            if (!ty.isVec()) try shape(&e, ty);
            e.byte(0x0f);
            e.byte(if (m.op == .fload) 0x10 else 0x11);
            try e.rm(try vector(if (m.op == .fload) m.d else m.a), m.b);
        },
        .movd => {
            // To a vector register, or from one.
            const in = m.d != no_reg and m.d >= vec;
            e.code(&.{ 0x66, 0x0f, if (in) 0x6e else 0x7e });
            if (in) {
                if (!isGeneral(m.b, .i32)) return error.Unsupported;
                try e.rm(try vector(m.d), m.b);
            } else try e.rm(try vector(m.a), if (m.d != no_reg) .{ .reg = @intCast(try general(m.d, .i32)) } else if (m.b == .mem) m.b else return error.Unsupported);
        },
        .movq => {
            if (m.b != .mem) return error.Unsupported;
            e.code(&.{ 0xf3, 0x0f, 0x7e });
            try e.rm(try vector(m.d), m.b);
        },
        .fadd, .fsub, .fmul, .fdiv, .fmin, .fmax, .fsqrt => {
            if (!isVector(m.b)) return error.Unsupported;
            // A packed operand in memory would have to be aligned.
            if (ty.isVec() and m.b == .mem) return error.Unsupported;
            try shape(&e, ty);
            e.byte(0x0f);
            e.byte(switch (m.op) {
                .fadd => 0x58,
                .fmul => 0x59,
                .fsub => 0x5c,
                .fmin => 0x5d,
                .fdiv => 0x5e,
                .fmax => 0x5f,
                else => 0x51,
            });
            try e.rm(try vector(m.d), m.b);
        },
        .fand, .fxor => {
            if (m.b != .reg or !isVector(m.b)) return error.Unsupported;
            e.byte(0x0f);
            e.byte(if (m.op == .fand) 0x54 else 0x57);
            try e.rm(try vector(m.d), m.b);
        },
        .fround => {
            if (m.b != .reg or !isVector(m.b)) return error.Unsupported;
            e.code(&.{ 0x66, 0x0f, 0x3a });
            e.byte(switch (ty) {
                .v4f32 => 8,
                .v2f64 => 9,
                .f32 => 10,
                .f64 => 11,
                else => return error.Unsupported,
            });
            try e.rm(try vector(m.d), m.b);
            e.byte(@truncate(@as(u64, @bitCast(m.imm))));
        },
        .fcmp => {
            if (!isVector(m.b) or (ty != .f32 and ty != .f64)) return error.Unsupported;
            if (ty == .f64) e.byte(0x66);
            e.code(&.{ 0x0f, 0x2e });
            try e.rm(try vector(m.d), m.b);
        },
        .fcmpeq, .fcmpne => {
            if (!isVector(m.b) or (ty != .f32 and ty != .f64)) return error.Unsupported;
            try shape(&e, ty);
            e.code(&.{ 0x0f, 0xc2 });
            try e.rm(try vector(m.d), m.b);
            e.byte(if (m.op == .fcmpeq) 0 else 4);
        },
        .cvt_int_float => {
            if (m.from != .i32 or !isGeneral(m.b, .i32) or ty.isVec()) return error.Unsupported;
            try shape(&e, ty);
            e.code(&.{ 0x0f, 0x2a });
            try e.rm(try vector(m.d), m.b);
        },
        .cvt_float_int => {
            if (ty != .i32 or !isVector(m.b) or m.from.isVec()) return error.Unsupported;
            try shape(&e, m.from);
            e.code(&.{ 0x0f, 0x2c });
            try e.rm(try general(m.d, .i32), m.b);
        },
        .cvt_float => {
            if (!isVector(m.b) or m.from.isVec()) return error.Unsupported;
            try shape(&e, m.from);
            e.code(&.{ 0x0f, 0x5a });
            try e.rm(try vector(m.d), m.b);
        },
        .vadd, .vsub, .vmul, .vand, .vor, .vxor, .interleave => {
            if (m.b != .reg or !isVector(m.b)) return error.Unsupported;
            e.code(&.{ 0x66, 0x0f });
            const lg: u32 = @ctz(ty.elem().size());
            switch (m.op) {
                .vadd => e.byte(if (lg == 3) 0xd4 else 0xfc + lg),
                .vsub => e.byte(0xf8 + lg),
                .vmul => switch (lg) {
                    1 => e.byte(0xd5),
                    2 => e.code(&.{ 0x38, 0x40 }),
                    else => return error.Unsupported,
                },
                .vand => e.byte(0xdb),
                .vor => e.byte(0xeb),
                .vxor => e.byte(0xef),
                else => e.byte(if (lg == 3) 0x6c else 0x60 + lg),
            }
            try e.rm(try vector(m.d), m.b);
        },
        .vshl, .vshr, .vsar => {
            const lg: u32 = @ctz(ty.elem().size());
            if (lg == 0 or (lg == 3 and m.op == .vsar)) return error.Unsupported;
            e.code(&.{ 0x66, 0x0f });
            e.byte(0x70 + lg);
            try e.rm(switch (m.op) {
                .vshr => 2,
                .vsar => 4,
                else => 6,
            }, .{ .reg = @intCast(vec + try vector(m.d)) });
            e.byte(@truncate(@as(u64, @bitCast(m.imm))));
        },
        .vones => {
            e.code(&.{ 0x66, 0x0f, 0x76 });
            try e.rm(try vector(m.d), .{ .reg = m.d });
        },
        .shuffle, .shuffle_low => {
            if (m.b != .reg or !isVector(m.b)) return error.Unsupported;
            e.code(&.{ if (m.op == .shuffle) 0x66 else 0xf2, 0x0f, 0x70 });
            try e.rm(try vector(m.d), m.b);
            e.byte(@truncate(@as(u64, @bitCast(m.imm))));
        },
        .fld, .fstp => {
            if (m.b == .none and m.op == .fstp) {
                e.code(&.{ 0xdd, 0xd8 });
                return e;
            }
            if (m.b != .mem) return error.Unsupported;
            // `void` stands for the 10 bytes of the x87's own format.
            switch (ty) {
                .f32 => e.byte(0xd9),
                .f64 => e.byte(0xdd),
                .void => e.byte(0xdb),
                else => return error.Unsupported,
            }
            try e.rm(if (m.op == .fld) (if (ty == .void) @as(u32, 5) else 0) else if (ty == .void) @as(u32, 7) else 3, m.b);
        },
        .fild, .fistp => {
            if (m.b != .mem) return error.Unsupported;
            switch (ty) {
                .i32 => {
                    e.byte(0xdb);
                    try e.rm(if (m.op == .fild) 0 else 3, m.b);
                },
                .i64 => {
                    e.byte(0xdf);
                    try e.rm(if (m.op == .fild) 5 else 7, m.b);
                },
                else => return error.Unsupported,
            }
        },
    }
    return e;
}

/// A sink: `label(block)` and `inst(M)` in order, then `finish`.
pub const Code = struct {
    b: []u8,
    n: u32 = 0,
    labels: []u32, // per block, `none` at first
    jumps: []Jump,
    nj: usize = 0,
    refs: []Ref,
    nr: usize = 0,
    /// Where the source position changes and where functions leave their frame; may be empty.
    lines: []Line = &.{},
    nl: usize = 0,

    pub const Line = struct {
        at: u32,
        loc: u32,
        what: enum {
            position,
            /// The frame is gone; a return comes next.
            left,
            /// Behind a return: other code of the function, with its frame.
            again,
        } = .position,
    };
    pub const Jump = struct {
        at: u32,
        to: B,
        /// Null: always.
        cc: ?Cond,
        far: bool = false,
        /// Bytes that the far jumps in front of this one add.
        before: u32 = 0,

        fn more(j: *const Jump) u32 {
            return if (!j.far) 0 else if (j.cc == null) 3 else 4;
        }
    };

    pub fn label(p: *Code, b: B) ir.Error!void {
        p.labels[b] = p.n;
    }
    /// What comes next is from there.
    pub fn position(p: *Code, loc: u32) ir.Error!void {
        const last = if (p.nl == 0) 0 else p.lines[p.nl - 1].loc;
        if (loc != 0 and loc != last) try p.mark(.{ .at = p.n, .loc = loc });
    }
    fn mark(p: *Code, x: Line) ir.Error!void {
        if (p.lines.len == 0) return;
        if (p.nl == p.lines.len) return error.NoSpace;
        p.lines[p.nl] = x;
        p.nl += 1;
    }
    pub fn inst(p: *Code, m: M) ir.Error!void {
        try p.position(m.loc);
        if (m.op == .ret or m.op == .jmp_sym or m.op == .jmp_reg) {
            const loc = if (p.nl == 0) 0 else p.lines[p.nl - 1].loc;
            try p.mark(.{ .at = p.n, .loc = loc, .what = .left });
            try p.plain(m);
            return p.mark(.{ .at = p.n, .loc = loc, .what = .again });
        }
        if (m.op == .jmp or m.op == .jcc) {
            if (p.nj == p.jumps.len) return error.NoSpace;
            p.jumps[p.nj] = .{ .at = p.n, .to = m.aux, .cc = if (m.op == .jmp) null else m.cc };
            p.nj += 1;
            return p.bytes(&.{ 0, 0 });
        }
        return p.plain(m);
    }
    fn plain(p: *Code, m: M) ir.Error!void {
        const e = try encode(m);
        if (p.refs.len - p.nr < e.nr) return error.NoSpace;
        for (e.refs[0..e.nr]) |r| {
            p.refs[p.nr] = r;
            p.refs[p.nr].at += p.n;
            p.nr += 1;
        }
        try p.bytes(e.slice());
    }
    /// Code from elsewhere, as it is.
    pub fn bytes(p: *Code, x: []const u8) ir.Error!void {
        if (p.b.len - p.n < x.len) return error.NoSpace;
        @memcpy(p.b[p.n..][0..x.len], x);
        p.n += @intCast(x.len);
    }
    /// Where something at `at` ends up; `at` is the start of an instruction or the end.
    fn moved(p: *const Code, at: u32) u32 {
        var lo: usize = 0;
        var hi = p.nj;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (p.jumps[mid].at < at) lo = mid + 1 else hi = mid;
        }
        if (lo == 0) return at;
        const j = &p.jumps[lo - 1];
        return at + j.before + j.more();
    }
    /// Jumps get their distances. Then `b[0..n]` is the code, and all places are final.
    pub fn finish(p: *Code) ir.Error!void {
        const js = p.jumps[0..p.nj];
        for (js) |j| if (p.labels[j.to] == none) return error.Unsupported;
        while (true) {
            var sum: u32 = 0;
            for (js) |*j| {
                j.before = sum;
                sum += j.more();
            }
            var changed = false;
            for (js) |*j| if (!j.far and !small(@as(i64, p.moved(p.labels[j.to])) - (j.at + j.before + 2))) {
                j.far = true;
                changed = true;
            };
            if (!changed) break;
        }
        const old = p.n;
        const new = p.moved(old);
        if (new > p.b.len) return error.NoSpace;
        for (p.labels) |*l| if (l.* != none) {
            l.* = p.moved(l.*);
        };
        for (p.refs[0..p.nr]) |*r| r.at = p.moved(r.at);
        for (p.lines[0..p.nl]) |*l| l.at = p.moved(l.at);
        // From the end, so that nothing is overwritten before it has moved.
        var end = old;
        var k = js.len;
        while (k > 0) {
            k -= 1;
            const j = js[k];
            const rest = p.b[j.at + 2 .. end];
            const at = j.at + j.before;
            const long = 2 + j.more();
            std.mem.copyBackwards(u8, p.b[at + long ..][0..rest.len], rest);
            end = j.at;
            const by = @as(i64, p.labels[j.to]) - (at + long);
            var e: Bytes = .{};
            if (j.far) {
                if (j.cc) |c| e.code(&.{ 0x0f, @as(u8, 0x80) + @backingInt(c) }) else e.byte(0xe9);
                e.word(by);
            } else {
                e.byte(if (j.cc) |c| 0x70 + @as(u32, @backingInt(c)) else 0xeb);
                e.byte(@as(u8, @bitCast(@as(i8, @intCast(by)))));
            }
            @memcpy(p.b[at..][0..e.n], e.slice());
        }
        p.n = new;
    }
};

fn expect(m: M, want: []const u8) !void {
    const e = try encode(m);
    try std.testing.expectEqualSlices(u8, want, e.slice());
}

test "bytes of general instructions" {
    const m8: Arg = .{ .mem = .{ .base = esp, .disp = 8 } };
    try expect(.{ .op = .mov, .d = ebp, .b = .{ .reg = esp } }, &.{ 0x8b, 0xec });
    try expect(.{ .op = .mov, .d = eax, .b = .{ .imm = -1 } }, &.{ 0xb8, 0xff, 0xff, 0xff, 0xff });
    try expect(.{ .op = .mov, .d = ecx, .b = m8 }, &.{ 0x8b, 0x4c, 0x24, 0x08 });
    try expect(.{ .op = .mov, .d = edx, .b = .{ .mem = .{ .base = ebp } } }, &.{ 0x8b, 0x55, 0x00 });
    try expect(.{ .op = .mov, .d = edx, .b = .{ .mem = .{ .base = ebx } } }, &.{ 0x8b, 0x13 });
    try expect(.{ .op = .mov, .d = esi, .b = .{ .mem = .{ .base = edi, .index = ecx, .scale = 2, .disp = 0x100 } } }, &.{ 0x8b, 0xb4, 0x8f, 0x00, 0x01, 0x00, 0x00 });
    try expect(.{ .op = .lea, .d = eax, .b = .{ .mem = .{ .index = eax, .scale = 3, .disp = 4 } } }, &.{ 0x8d, 0x04, 0xc5, 0x04, 0x00, 0x00, 0x00 });
    try expect(.{ .op = .store, .ty = .i8, .a = ecx, .b = .{ .mem = .{ .base = eax } } }, &.{ 0x88, 0x08 });
    try expect(.{ .op = .store, .ty = .i16, .b = .{ .mem = .{ .base = eax } }, .imm = 0x1234 }, &.{ 0x66, 0xc7, 0x00, 0x34, 0x12 });
    try expect(.{ .op = .store, .a = edi, .b = m8 }, &.{ 0x89, 0x7c, 0x24, 0x08 });
    try expect(.{ .op = .movzx, .from = .i8, .d = esi, .b = .{ .reg = edx } }, &.{ 0x0f, 0xb6, 0xf2 });
    try expect(.{ .op = .movsx, .from = .i16, .d = eax, .b = .{ .reg = esi } }, &.{ 0x0f, 0xbf, 0xc6 });
    try expect(.{ .op = .add, .d = eax, .b = .{ .reg = ebx } }, &.{ 0x03, 0xc3 });
    try expect(.{ .op = .adc, .d = edx, .b = .{ .imm = 0 } }, &.{ 0x83, 0xd2, 0x00 });
    try expect(.{ .op = .sbb, .d = edx, .b = .{ .reg = ecx } }, &.{ 0x1b, 0xd1 });
    try expect(.{ .op = .@"and", .d = esp, .b = .{ .imm = -16 } }, &.{ 0x83, 0xe4, 0xf0 });
    try expect(.{ .op = .sub, .d = esp, .b = .{ .imm = 0x200 } }, &.{ 0x81, 0xec, 0x00, 0x02, 0x00, 0x00 });
    try expect(.{ .op = .xor, .d = eax, .b = .{ .imm = 0x1000 } }, &.{ 0x35, 0x00, 0x10, 0x00, 0x00 });
    try expect(.{ .op = .cmp, .ty = .i8, .d = ebx, .b = .{ .imm = 200 } }, &.{ 0x80, 0xfb, 0xc8 });
    try expect(.{ .op = .cmp, .ty = .i16, .d = edi, .b = .{ .imm = 1000 } }, &.{ 0x66, 0x81, 0xff, 0xe8, 0x03 });
    try expect(.{ .op = .add, .b = m8, .imm = 12 }, &.{ 0x83, 0x44, 0x24, 0x08, 0x0c });
    try expect(.{ .op = .@"test", .d = eax, .b = .{ .reg = eax } }, &.{ 0x85, 0xc0 });
    try expect(.{ .op = .@"test", .ty = .i8, .d = ecx, .b = .{ .imm = 1 } }, &.{ 0xf6, 0xc1, 0x01 });
    try expect(.{ .op = .imul, .d = eax, .b = .{ .reg = edx } }, &.{ 0x0f, 0xaf, 0xc2 });
    try expect(.{ .op = .imul3, .d = eax, .b = .{ .reg = edx }, .imm = 100 }, &.{ 0x6b, 0xc2, 0x64 });
    try expect(.{ .op = .imul3, .d = eax, .b = .{ .reg = edx }, .imm = 1000 }, &.{ 0x69, 0xc2, 0xe8, 0x03, 0x00, 0x00 });
    try expect(.{ .op = .shl, .d = ebx, .b = .{ .imm = 4 } }, &.{ 0xc1, 0xe3, 0x04 });
    try expect(.{ .op = .sar, .d = edx, .b = .{ .imm = 1 } }, &.{ 0xd1, 0xfa });
    try expect(.{ .op = .shr, .d = eax, .b = .{ .reg = ecx } }, &.{ 0xd3, 0xe8 });
    try expect(.{ .op = .shld, .d = edx, .a = eax, .b = .{ .imm = 3 } }, &.{ 0x0f, 0xa4, 0xc2, 0x03 });
    try expect(.{ .op = .shrd, .d = eax, .a = edx, .b = .{ .reg = ecx } }, &.{ 0x0f, 0xad, 0xd0 });
    try expect(.{ .op = .neg, .d = eax }, &.{ 0xf7, 0xd8 });
    try expect(.{ .op = .mul, .b = .{ .reg = ecx } }, &.{ 0xf7, 0xe1 });
    try expect(.{ .op = .idiv, .b = .{ .reg = ebx } }, &.{ 0xf7, 0xfb });
    try expect(.{ .op = .bswap, .d = edi }, &.{ 0x0f, 0xcf });
    try expect(.{ .op = .bsr, .d = eax, .b = .{ .reg = ecx } }, &.{ 0x0f, 0xbd, 0xc1 });
    try expect(.{ .op = .popcnt, .d = eax, .b = .{ .reg = ecx } }, &.{ 0xf3, 0x0f, 0xb8, 0xc1 });
    try expect(.{ .op = .setcc, .cc = .ne, .d = edx }, &.{ 0x0f, 0x95, 0xc2 });
    try expect(.{ .op = .cmov, .cc = .l, .d = eax, .b = .{ .reg = esi } }, &.{ 0x0f, 0x4c, 0xc6 });
    try expect(.{ .op = .xchg, .d = eax, .a = edx }, &.{0x92});
    try expect(.{ .op = .xchg, .d = ebx, .a = edx }, &.{ 0x87, 0xd3 });
    try expect(.{ .op = .xadd_mem, .d = eax, .b = .{ .mem = .{ .base = ecx } } }, &.{ 0xf0, 0x0f, 0xc1, 0x01 });
    try expect(.{ .op = .cas_mem, .ty = .i8, .a = ecx, .b = .{ .mem = .{ .base = edx } } }, &.{ 0xf0, 0x0f, 0xb0, 0x0a });
    try expect(.{ .op = .cas8_mem, .b = .{ .mem = .{ .base = esi } } }, &.{ 0xf0, 0x0f, 0xc7, 0x0e });
    try expect(.{ .op = .xchg8_mem, .b = .{ .mem = .{ .base = esi } } }, &.{ 0xf0, 0x0f, 0xc7, 0x0e, 0x75, 0xfa });
    try expect(.{ .op = .xadd8_mem, .b = .{ .mem = .{ .base = esi } }, .m2 = .{ .base = esp, .disp = 16 } }, &.{ 0x8b, 0xd8, 0x8b, 0xca, 0x03, 0x5c, 0x24, 0x10, 0x13, 0x4c, 0x24, 0x14, 0xf0, 0x0f, 0xc7, 0x0e, 0x75, 0xee });
    try expect(.{ .op = .push, .b = .{ .reg = ebp } }, &.{0x55});
    try expect(.{ .op = .push, .b = .{ .imm = 5 } }, &.{ 0x6a, 0x05 });
    try expect(.{ .op = .pop, .b = m8 }, &.{ 0x8f, 0x44, 0x24, 0x08 });
    try expect(.{ .op = .call, .b = .{ .reg = eax } }, &.{ 0xff, 0xd0 });
    try expect(.{ .op = .ret }, &.{0xc3});
    try expect(.{ .op = .ret, .imm = 12 }, &.{ 0xc2, 0x0c, 0x00 });
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .setcc, .d = esi }));
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .store, .ty = .i8, .a = edi, .b = m8 }));
}

test "bytes of vector and x87 instructions" {
    const m8: Arg = .{ .mem = .{ .base = esp, .disp = 8 } };
    const x0 = vec;
    const x1 = vec + 1;
    try expect(.{ .op = .fmov, .ty = .f64, .d = x0, .b = .{ .reg = x1 } }, &.{ 0x0f, 0x28, 0xc1 });
    try expect(.{ .op = .fload, .ty = .f64, .d = x1, .b = m8 }, &.{ 0xf2, 0x0f, 0x10, 0x4c, 0x24, 0x08 });
    try expect(.{ .op = .fstore, .ty = .f32, .a = x0, .b = m8 }, &.{ 0xf3, 0x0f, 0x11, 0x44, 0x24, 0x08 });
    try expect(.{ .op = .fload, .ty = .v4i32, .d = x0, .b = .{ .mem = .{ .base = eax } } }, &.{ 0x0f, 0x10, 0x00 });
    try expect(.{ .op = .movd, .d = x0, .b = .{ .reg = eax } }, &.{ 0x66, 0x0f, 0x6e, 0xc0 });
    try expect(.{ .op = .movd, .d = ecx, .a = x1 }, &.{ 0x66, 0x0f, 0x7e, 0xc9 });
    try expect(.{ .op = .movq, .d = x0, .b = .{ .mem = .{ .base = eax } } }, &.{ 0xf3, 0x0f, 0x7e, 0x00 });
    try expect(.{ .op = .fadd, .ty = .f64, .d = x0, .b = .{ .reg = x1 } }, &.{ 0xf2, 0x0f, 0x58, 0xc1 });
    try expect(.{ .op = .fdiv, .ty = .f32, .d = x0, .b = m8 }, &.{ 0xf3, 0x0f, 0x5e, 0x44, 0x24, 0x08 });
    try expect(.{ .op = .fmul, .ty = .v4f32, .d = x0, .b = .{ .reg = x1 } }, &.{ 0x0f, 0x59, 0xc1 });
    try expect(.{ .op = .fxor, .ty = .f64, .d = x0, .b = .{ .reg = x1 } }, &.{ 0x0f, 0x57, 0xc1 });
    try expect(.{ .op = .fcmp, .ty = .f64, .d = x0, .b = .{ .reg = x1 } }, &.{ 0x66, 0x0f, 0x2e, 0xc1 });
    try expect(.{ .op = .fcmpeq, .ty = .f32, .d = x0, .b = .{ .reg = x1 } }, &.{ 0xf3, 0x0f, 0xc2, 0xc1, 0x00 });
    try expect(.{ .op = .cvt_int_float, .ty = .f64, .from = .i32, .d = x0, .b = .{ .reg = eax } }, &.{ 0xf2, 0x0f, 0x2a, 0xc0 });
    try expect(.{ .op = .cvt_float_int, .from = .f32, .d = eax, .b = .{ .reg = x0 } }, &.{ 0xf3, 0x0f, 0x2c, 0xc0 });
    try expect(.{ .op = .cvt_float, .ty = .f32, .from = .f64, .d = x0, .b = .{ .reg = x1 } }, &.{ 0xf2, 0x0f, 0x5a, 0xc1 });
    try expect(.{ .op = .vadd, .ty = .v4i32, .d = x0, .b = .{ .reg = x1 } }, &.{ 0x66, 0x0f, 0xfe, 0xc1 });
    try expect(.{ .op = .vsub, .ty = .v2i64, .d = x0, .b = .{ .reg = x1 } }, &.{ 0x66, 0x0f, 0xfb, 0xc1 });
    try expect(.{ .op = .vshl, .ty = .v2i64, .d = x1, .imm = 63 }, &.{ 0x66, 0x0f, 0x73, 0xf1, 0x3f });
    try expect(.{ .op = .vshr, .ty = .v4i32, .d = x0, .imm = 1 }, &.{ 0x66, 0x0f, 0x72, 0xd0, 0x01 });
    try expect(.{ .op = .fcmov, .cc = .b, .ty = .f64, .d = x0, .b = .{ .reg = x1 } }, &.{ 0x73, 0x03, 0x0f, 0x28, 0xc1 });
    try expect(.{ .op = .vones, .d = x1 }, &.{ 0x66, 0x0f, 0x76, 0xc9 });
    try expect(.{ .op = .shuffle, .d = x0, .b = .{ .reg = x1 }, .imm = 0x55 }, &.{ 0x66, 0x0f, 0x70, 0xc1, 0x55 });
    try expect(.{ .op = .interleave, .ty = .v4i32, .d = x0, .b = .{ .reg = x1 } }, &.{ 0x66, 0x0f, 0x62, 0xc1 });
    try expect(.{ .op = .fld, .ty = .f64, .b = m8 }, &.{ 0xdd, 0x44, 0x24, 0x08 });
    try expect(.{ .op = .fstp, .ty = .f32, .b = m8 }, &.{ 0xd9, 0x5c, 0x24, 0x08 });
    try expect(.{ .op = .fstp, .ty = .void, .b = m8 }, &.{ 0xdb, 0x7c, 0x24, 0x08 });
    try expect(.{ .op = .fstp, .ty = .f32 }, &.{ 0xdd, 0xd8 });
    try expect(.{ .op = .fild, .ty = .i64, .b = m8 }, &.{ 0xdf, 0x6c, 0x24, 0x08 });
}

test "addresses of symbols" {
    const load = try encode(.{ .op = .mov, .d = eax, .b = .{ .mem = .{ .index = ecx, .scale = 2, .disp = 8, .sym = 7 } } });
    try std.testing.expectEqualSlices(u8, &.{ 0x8b, 0x04, 0x8d, 0, 0, 0, 0 }, load.slice());
    try std.testing.expectEqual(Ref{ .at = 3, .sym = 7, .kind = .abs, .addend = 8 }, load.refs[0]);
    const near = try encode(.{ .op = .store, .ty = .i8, .b = .{ .mem = .{ .base = edx, .sym = 7 } }, .imm = 1 });
    try std.testing.expectEqualSlices(u8, &.{ 0xc6, 0x82, 0, 0, 0, 0, 1 }, near.slice());
    const abs = try encode(.{ .op = .sym, .d = ecx, .aux = 7, .imm = 4 });
    try std.testing.expectEqualSlices(u8, &.{ 0xb9, 0, 0, 0, 0 }, abs.slice());
    try std.testing.expectEqual(Ref{ .at = 1, .sym = 7, .kind = .abs, .addend = 4 }, abs.refs[0]);
    // call +0; pop ebx; lea ebx, [ebx + distance]
    const rel = try encode(.{ .op = .sym, .d = ebx, .aux = 7, .how = .relative });
    try std.testing.expectEqualSlices(u8, &.{ 0xe8, 0, 0, 0, 0, 0x5b, 0x8d, 0x9b, 0, 0, 0, 0 }, rel.slice());
    try std.testing.expectEqual(Ref{ .at = 8, .sym = 7, .kind = .rel, .addend = 3 }, rel.refs[0]);
    const got = try encode(.{ .op = .sym, .d = eax, .aux = 7, .how = .got, .imm = 8 });
    try std.testing.expectEqualSlices(u8, &.{ 0xe8, 0, 0, 0, 0, 0x58, 0x8d, 0x80, 0, 0, 0, 0, 0x8b, 0x80, 0, 0, 0, 0, 0x8d, 0x40, 0x08 }, got.slice());
    try std.testing.expectEqual(2, got.nr);
    // mov eax, gs:[0]; lea eax, [eax + distance]
    const gs = try encode(.{ .op = .sym, .d = eax, .aux = 7, .how = .tls_gs });
    try std.testing.expectEqualSlices(u8, &.{ 0x65, 0x8b, 0x05, 0, 0, 0, 0, 0x8d, 0x80, 0, 0, 0, 0 }, gs.slice());
    // mov ecx, [entry]; push eax; mov eax, gs:[0]; lea ecx, [ecx + eax + 4]; pop eax
    const ie = try encode(.{ .op = .sym, .d = ecx, .aux = 7, .how = .tls_ie, .imm = 4 });
    try std.testing.expectEqualSlices(u8, &.{ 0x8b, 0x0d, 0, 0, 0, 0, 0x50, 0x65, 0x8b, 0x05, 0, 0, 0, 0, 0x8d, 0x4c, 0x01, 0x04, 0x58 }, ie.slice());
    try std.testing.expectEqual(Ref{ .at = 2, .sym = 7, .kind = .tls_ie, .addend = 0 }, ie.refs[0]);
    const pie = try encode(.{ .op = .sym, .d = eax, .aux = 7, .how = .tls_ie_pic });
    try std.testing.expectEqualSlices(u8, &.{ 0xe8, 0, 0, 0, 0, 0x58, 0x8d, 0x80, 0, 0, 0, 0, 0x8b, 0x80, 0, 0, 0, 0, 0x51, 0x65, 0x8b, 0x0d, 0, 0, 0, 0, 0x8d, 0x04, 0x08, 0x59 }, pie.slice());
    try std.testing.expectEqual(Ref{ .at = 14, .sym = 7, .kind = .tls_got, .addend = 0 }, pie.refs[1]);
    // call +0; pop ecx; lea ecx, [ecx + table]; lea eax, [ecx + entries]; call [ecx + function]
    const gd = try encode(.{ .op = .call_sym, .aux = 7, .how = .tls_gd });
    try std.testing.expectEqualSlices(u8, &.{ 0xe8, 0, 0, 0, 0, 0x59, 0x8d, 0x89, 0, 0, 0, 0, 0x8d, 0x81, 0, 0, 0, 0, 0xff, 0x91, 0, 0, 0, 0 }, gd.slice());
    try std.testing.expectEqual(3, gd.nr);
    try std.testing.expectEqual(Ref{ .at = 20, .sym = none, .kind = .tls_call, .addend = 0 }, gd.refs[2]);
    const through = try encode(.{ .op = .call_sym, .aux = 7, .how = .got, .d = edx });
    try std.testing.expectEqualSlices(u8, &.{ 0xe8, 0, 0, 0, 0, 0x5a, 0x8d, 0x92, 0, 0, 0, 0, 0xff, 0x92, 0, 0, 0, 0 }, through.slice());
    try std.testing.expectEqual(Ref{ .at = 14, .sym = 7, .kind = .got, .addend = 0 }, through.refs[1]);
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .call_sym, .aux = 7, .how = .got }));
    // mov edx, fs:[2Ch]; push eax; mov eax, [_tls_index]; mov edx, [edx + 4 * eax]; pop eax; lea edx, [edx + place]
    const fs = try encode(.{ .op = .sym, .d = edx, .aux = 7, .how = .tls_fs });
    try std.testing.expectEqualSlices(u8, &.{ 0x64, 0x8b, 0x15, 0x2c, 0, 0, 0, 0x50, 0x8b, 0x05, 0, 0, 0, 0, 0x8b, 0x14, 0x82, 0x58, 0x8d, 0x92, 0, 0, 0, 0 }, fs.slice());
    try expect(.{ .op = .call_sym, .aux = 1 }, &.{ 0xe8, 0, 0, 0, 0 });
    try expect(.{ .op = .call_sym, .aux = 1, .how = .import }, &.{ 0xff, 0x15, 0, 0, 0, 0 });
    try expect(.{ .op = .jmp_sym, .aux = 1 }, &.{ 0xe9, 0, 0, 0, 0 });
    try expect(.{ .op = .jmp_sym, .aux = 1, .how = .import }, &.{ 0xff, 0x25, 0, 0, 0, 0 });
    try expect(.{ .op = .jmp_reg, .b = .{ .reg = edx } }, &.{ 0xff, 0xe2 });
    const jump = try encode(.{ .op = .jmp_sym, .aux = 7, .how = .got, .d = edx });
    try std.testing.expectEqualSlices(u8, &.{ 0xff, 0xa2 }, jump.slice()[12..14]);
    try std.testing.expectEqual(Ref{ .at = 14, .sym = 7, .kind = .got, .addend = 0 }, jump.refs[1]);
    try std.testing.expectError(error.Unsupported, encode(.{ .op = .jmp_sym, .aux = 7, .how = .tls_gd }));
}

test "source positions and returns" {
    var b: [64]u8 = undefined;
    var lines: [8]Code.Line = undefined;
    var p: Code = .{ .b = &b, .labels = &.{}, .jumps = &.{}, .refs = &.{}, .lines = &lines };
    try p.inst(.{ .op = .cdq, .loc = 5 });
    try p.inst(.{ .op = .cdq, .loc = 5 });
    try p.inst(.{ .op = .ret, .imm = 4, .loc = 7 });
    try p.inst(.{ .op = .cdq, .loc = 7 });
    try p.finish();
    try std.testing.expectEqualSlices(Code.Line, &.{
        .{ .at = 0, .loc = 5 },
        .{ .at = 2, .loc = 7 },
        .{ .at = 2, .loc = 7, .what = .left },
        .{ .at = 5, .loc = 7, .what = .again },
    }, lines[0..p.nl]);
    p.lines = lines[0..p.nl];
    try std.testing.expectError(error.NoSpace, p.inst(.{ .op = .cdq, .loc = 9 }));
}

test "jumps as short as they can be" {
    var b: [2048]u8 = undefined;
    var labels: [4]u32 = @splat(none);
    var jumps: [8]Code.Jump = undefined;
    var refs: [8]Ref = undefined;
    // b0: je b2 (over n bytes); b1: n one-byte instructions, jmp b0; b2: a call
    for ([_]usize{ 10, 123, 124, 125, 126, 127, 128, 500 }) |n| {
        labels = @splat(none);
        var p: Code = .{ .b = &b, .labels = &labels, .jumps = &jumps, .refs = &refs };
        try p.label(0);
        try p.inst(.{ .op = .jcc, .cc = .e, .aux = 2 });
        try p.label(1);
        for (0..n) |_| try p.inst(.{ .op = .cdq });
        try p.inst(.{ .op = .jmp, .aux = 0 });
        try p.label(2);
        try p.inst(.{ .op = .call_sym, .aux = 9 });
        try p.finish();
        const code = b[0..p.n];
        // Follow both.
        const first: u32 = if (code[0] == 0x74) 2 else 6;
        const to = if (first == 2) first + code[1] else first + std.mem.readInt(u32, code[2..6], .little);
        try std.testing.expectEqual(labels[2], to);
        try std.testing.expectEqual(@as(u8, 0xe8), code[to]);
        try std.testing.expectEqual(to + 1, refs[0].at);
        try std.testing.expectEqual(first, labels[1]);
        const at = first + n;
        const back: i64 = if (code[at] == 0xeb) @as(i64, @intCast(at)) + 2 + @as(i8, @bitCast(code[at + 1])) else @as(i64, @intCast(at)) + 5 + std.mem.readInt(i32, code[at + 1 ..][0..4], .little);
        try std.testing.expectEqual(0, back);
        try std.testing.expectEqual(n <= 124, code[at] == 0xeb);
        try std.testing.expectEqual(first == 6, n + (@as(usize, if (code[at] == 0xeb) 2 else 5)) > 127);
        for (code[first..at]) |x| try std.testing.expectEqual(0x99, x);
    }
}
