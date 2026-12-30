//! WebAssembly's instructions, their bytes, and what each takes from the operand stack and leaves
//! there. After the core specification 3.0 and the threads proposal.

const std = @import("std");
const ir = @import("ir.sig");
const Error = ir.Error;

pub const Val = enum(u8) {
    i32 = 0x7f,
    i64 = 0x7e,
    f32 = 0x7d,
    f64 = 0x7c,
    v128 = 0x7b,
};

const misc = 0x100;
const atomic = 0x200;
const simd = 0x300;

/// The value is the instruction's byte, or its number behind a prefix.
pub const Op = enum(u16) {
    @"unreachable" = 0x00,
    nop = 0x01,
    block = 0x02,
    loop = 0x03,
    @"if" = 0x04,
    @"else" = 0x05,
    @"try" = 0x06,
    /// Of the one tag there is, that of C++.
    @"catch" = 0x07,
    end = 0x0b,
    br = 0x0c,
    br_if = 0x0d,
    br_table = 0x0e,
    @"return" = 0x0f,
    call = 0x10,
    call_indirect = 0x11,
    return_call = 0x12,
    return_call_indirect = 0x13,
    drop = 0x1a,
    select = 0x1b,
    select_t = 0x1c,
    local_get = 0x20,
    local_set = 0x21,
    local_tee = 0x22,
    global_get = 0x23,
    global_set = 0x24,
    i32_load = 0x28,
    i64_load,
    f32_load,
    f64_load,
    i32_load8_s,
    i32_load8_u,
    i32_load16_s,
    i32_load16_u,
    i64_load8_s,
    i64_load8_u,
    i64_load16_s,
    i64_load16_u,
    i64_load32_s,
    i64_load32_u,
    i32_store,
    i64_store,
    f32_store,
    f64_store,
    i32_store8,
    i32_store16,
    i64_store8,
    i64_store16,
    i64_store32,
    i32_const = 0x41,
    i64_const,
    f32_const,
    f64_const,
    i32_eqz = 0x45,
    i32_eq,
    i32_ne,
    i32_lt_s,
    i32_lt_u,
    i32_gt_s,
    i32_gt_u,
    i32_le_s,
    i32_le_u,
    i32_ge_s,
    i32_ge_u,
    i64_eqz = 0x50,
    i64_eq,
    i64_ne,
    i64_lt_s,
    i64_lt_u,
    i64_gt_s,
    i64_gt_u,
    i64_le_s,
    i64_le_u,
    i64_ge_s,
    i64_ge_u,
    f32_eq = 0x5b,
    f32_ne,
    f32_lt,
    f32_gt,
    f32_le,
    f32_ge,
    f64_eq = 0x61,
    f64_ne,
    f64_lt,
    f64_gt,
    f64_le,
    f64_ge,
    i32_clz = 0x67,
    i32_ctz,
    i32_popcnt,
    i32_add,
    i32_sub,
    i32_mul,
    i32_div_s,
    i32_div_u,
    i32_rem_s,
    i32_rem_u,
    i32_and,
    i32_or,
    i32_xor,
    i32_shl,
    i32_shr_s,
    i32_shr_u,
    i32_rotl,
    i32_rotr,
    i64_clz = 0x79,
    i64_ctz,
    i64_popcnt,
    i64_add,
    i64_sub,
    i64_mul,
    i64_div_s,
    i64_div_u,
    i64_rem_s,
    i64_rem_u,
    i64_and,
    i64_or,
    i64_xor,
    i64_shl,
    i64_shr_s,
    i64_shr_u,
    i64_rotl,
    i64_rotr,
    f32_abs = 0x8b,
    f32_neg,
    f32_ceil,
    f32_floor,
    f32_trunc,
    f32_nearest,
    f32_sqrt,
    f32_add,
    f32_sub,
    f32_mul,
    f32_div,
    f32_min,
    f32_max,
    f32_copysign,
    f64_abs = 0x99,
    f64_neg,
    f64_ceil,
    f64_floor,
    f64_trunc,
    f64_nearest,
    f64_sqrt,
    f64_add,
    f64_sub,
    f64_mul,
    f64_div,
    f64_min,
    f64_max,
    f64_copysign,
    i32_wrap_i64 = 0xa7,
    i32_trunc_f32_s,
    i32_trunc_f32_u,
    i32_trunc_f64_s,
    i32_trunc_f64_u,
    i64_extend_i32_s = 0xac,
    i64_extend_i32_u,
    i64_trunc_f32_s,
    i64_trunc_f32_u,
    i64_trunc_f64_s,
    i64_trunc_f64_u,
    f32_convert_i32_s = 0xb2,
    f32_convert_i32_u,
    f32_convert_i64_s,
    f32_convert_i64_u,
    f32_demote_f64,
    f64_convert_i32_s = 0xb7,
    f64_convert_i32_u,
    f64_convert_i64_s,
    f64_convert_i64_u,
    f64_promote_f32,
    i32_reinterpret_f32 = 0xbc,
    i64_reinterpret_f64,
    f32_reinterpret_i32,
    f64_reinterpret_i64,
    i32_extend8_s = 0xc0,
    i32_extend16_s,
    i64_extend8_s,
    i64_extend16_s,
    i64_extend32_s,

    i32_trunc_sat_f32_s = misc + 0,
    i32_trunc_sat_f64_s = misc + 2,
    i64_trunc_sat_f32_s = misc + 4,
    i64_trunc_sat_f64_s = misc + 6,
    memory_copy = misc + 10,
    memory_fill = misc + 11,

    atomic_fence = atomic + 0x03,
    i32_atomic_load = atomic + 0x10,
    i64_atomic_load,
    i32_atomic_load8_u,
    i32_atomic_load16_u,
    i64_atomic_load8_u,
    i64_atomic_load16_u,
    i64_atomic_load32_u,
    i32_atomic_store,
    i64_atomic_store,
    i32_atomic_store8,
    i32_atomic_store16,
    i64_atomic_store8,
    i64_atomic_store16,
    i64_atomic_store32,
    i32_atomic_rmw_add = atomic + 0x1e,
    i64_atomic_rmw_add,
    i32_atomic_rmw8_add_u,
    i32_atomic_rmw16_add_u,
    i32_atomic_rmw_xchg = atomic + 0x41,
    i64_atomic_rmw_xchg,
    i32_atomic_rmw8_xchg_u,
    i32_atomic_rmw16_xchg_u,
    i32_atomic_rmw_cmpxchg = atomic + 0x48,
    i64_atomic_rmw_cmpxchg,
    i32_atomic_rmw8_cmpxchg_u,
    i32_atomic_rmw16_cmpxchg_u,

    v128_load = simd + 0,
    v128_store = simd + 11,
    v128_const = simd + 12,
    i8x16_splat = simd + 15,
    i16x8_splat,
    i32x4_splat,
    i64x2_splat,
    f32x4_splat,
    f64x2_splat,
    i8x16_extract_lane_u = simd + 22,
    i16x8_extract_lane_u = simd + 25,
    i32x4_extract_lane = simd + 27,
    i64x2_extract_lane = simd + 29,
    f32x4_extract_lane = simd + 31,
    f64x2_extract_lane = simd + 33,
    i8x16_eq = simd + 35,
    i8x16_gt_s = simd + 39,
    i16x8_eq = simd + 45,
    i16x8_gt_s = simd + 49,
    i32x4_eq = simd + 55,
    i32x4_gt_s = simd + 59,
    f32x4_eq = simd + 65,
    f32x4_ne,
    f32x4_lt,
    f32x4_gt,
    f32x4_le,
    f32x4_ge,
    f64x2_eq = simd + 71,
    f64x2_ne,
    f64x2_lt,
    f64x2_gt,
    f64x2_le,
    f64x2_ge,
    v128_not = simd + 77,
    v128_and,
    v128_andnot,
    v128_or,
    v128_xor,
    v128_bitselect,
    i8x16_neg = simd + 97,
    f32x4_ceil = simd + 103,
    f32x4_floor,
    f32x4_trunc,
    f32x4_nearest,
    i8x16_shl = simd + 107,
    i8x16_shr_s,
    i8x16_shr_u,
    i8x16_add = simd + 110,
    i8x16_sub = simd + 113,
    f64x2_ceil = simd + 116,
    f64x2_floor = simd + 117,
    i8x16_min_s = simd + 118,
    i8x16_min_u,
    i8x16_max_s,
    i8x16_max_u,
    f64x2_trunc = simd + 122,
    i16x8_neg = simd + 129,
    i16x8_shl = simd + 139,
    i16x8_shr_s,
    i16x8_shr_u,
    i16x8_add = simd + 142,
    i16x8_sub = simd + 145,
    f64x2_nearest = simd + 148,
    i16x8_mul = simd + 149,
    i16x8_min_s,
    i16x8_min_u,
    i16x8_max_s,
    i16x8_max_u,
    i32x4_neg = simd + 161,
    i32x4_shl = simd + 171,
    i32x4_shr_s,
    i32x4_shr_u,
    i32x4_add = simd + 174,
    i32x4_sub = simd + 177,
    i32x4_mul = simd + 181,
    i32x4_min_s,
    i32x4_min_u,
    i32x4_max_s,
    i32x4_max_u,
    i64x2_neg = simd + 193,
    i64x2_shl = simd + 203,
    i64x2_shr_s,
    i64x2_shr_u,
    i64x2_add = simd + 206,
    i64x2_sub = simd + 209,
    i64x2_mul = simd + 213,
    i64x2_eq = simd + 214,
    i64x2_gt_s = simd + 217,
    f32x4_abs = simd + 224,
    f32x4_neg,
    f32x4_sqrt = simd + 227,
    f32x4_add,
    f32x4_sub,
    f32x4_mul,
    f32x4_div,
    f32x4_min,
    f32x4_max,
    f32x4_pmin,
    f32x4_pmax,
    f64x2_abs = simd + 236,
    f64x2_neg,
    f64x2_sqrt = simd + 239,
    f64x2_add,
    f64x2_sub,
    f64x2_mul,
    f64x2_div,
    f64x2_min,
    f64x2_max,
    f64x2_pmin,
    f64x2_pmax,
    i32x4_trunc_sat_f32x4_s = simd + 248,
    f32x4_convert_i32x4_s = simd + 250,

    // Not instructions: what only the front end can write.
    /// The address of symbol `aux` plus `imm`.
    address = 0x1000,
    /// Reads and writes the stack pointer.
    stack_get,
    stack_set,
};

pub const Imm = enum {
    none,
    block,
    label,
    labels,
    func,
    type_table,
    index,
    valtypes,
    mem,
    i32,
    i64,
    f32,
    f64,
    v128,
    lane,
    /// One or two bytes 0: the memory.
    memory,
    memories,
};
pub fn immOf(op: Op) Imm {
    const n = @backingInt(op);
    return switch (op) {
        .block, .loop, .@"if", .@"try" => .block,
        .br, .br_if => .label,
        .br_table => .labels,
        .call, .return_call => .func,
        .call_indirect, .return_call_indirect => .type_table,
        .select_t => .valtypes,
        .local_get, .local_set, .local_tee, .global_get, .global_set, .@"catch" => .index,
        .i32_const => .i32,
        .i64_const => .i64,
        .f32_const => .f32,
        .f64_const => .f64,
        .v128_const => .v128,
        .v128_load, .v128_store => .mem,
        .memory_fill, .atomic_fence => .memory,
        .memory_copy => .memories,
        .i8x16_extract_lane_u, .i16x8_extract_lane_u, .i32x4_extract_lane, .i64x2_extract_lane, .f32x4_extract_lane, .f64x2_extract_lane => .lane,
        else => if ((n >= 0x28 and n <= 0x3e) or (n >= atomic + 0x10 and n < simd)) .mem else .none,
    };
}

/// One instruction for the sink.
pub const M = struct {
    op: Op,
    /// A local, a depth, a lane, the logarithm of an access' alignment; `call`, `return_call` and
    /// `address`: the front end's symbol; calls through the table: what the call's `gp_clobber`
    /// (of a tail call: `info`) says, the front end's name for the type.
    aux: u32 = 0,
    /// A constant or its bits, an offset.
    imm: i64 = 0,
    /// The upper half of a `v128_const`.
    high: i64 = 0,
    /// br_table: the depths; the last one is for an index beyond the others.
    labels: []const u32 = &.{},
    /// `Inst.loc` of what this belongs to.
    loc: u32 = 0,
};

pub const Bytes = struct {
    b: []u8,
    n: usize = 0,

    pub fn byte(w: *Bytes, x: u8) Error!void {
        if (w.n == w.b.len) return error.NoSpace;
        w.b[w.n] = x;
        w.n += 1;
    }
    pub fn unsigned(w: *Bytes, x0: u64) Error!void {
        var x = x0;
        while (x >= 0x80) : (x >>= 7) try w.byte(@as(u8, @truncate(x)) | 0x80);
        try w.byte(@truncate(x));
    }
    pub fn signed(w: *Bytes, x0: i64) Error!void {
        var x = x0;
        while (true) {
            const low: u8 = @as(u8, @truncate(@as(u64, @bitCast(x)))) & 0x7f;
            x >>= 7;
            if ((x == 0 and (low & 0x40) == 0) or (x == -1 and (low & 0x40) != 0)) return w.byte(low);
            try w.byte(low | 0x80);
        }
    }
    pub fn little(w: *Bytes, x: u64, n: u32) Error!void {
        for (0..n) |k| try w.byte(@truncate(x >> @intCast(8 * k)));
    }
    pub fn opcode(w: *Bytes, op: Op) Error!void {
        const n = @backingInt(op);
        if (n >= 0x1000) return error.Unsupported;
        if (n < misc) return w.byte(@intCast(n));
        try w.byte(if (n >= simd) 0xfd else if (n >= atomic) 0xfe else 0xfc);
        try w.unsigned(if (n >= simd) n - simd else if (n >= atomic) n - atomic else n - misc);
    }
    /// Everything but `call`s, whose number only the linker knows, and what is no instruction.
    pub fn inst(w: *Bytes, m: M) Error!void {
        try w.opcode(m.op);
        switch (immOf(m.op)) {
            .none => {},
            // They leave nothing on the stack.
            .block => try w.byte(0x40),
            .label, .index, .func => try w.unsigned(m.aux),
            .labels => {
                if (m.labels.len == 0) return error.Unsupported;
                try w.unsigned(m.labels.len - 1);
                for (m.labels) |x| try w.unsigned(x);
            },
            .type_table => {
                try w.unsigned(m.aux);
                try w.byte(0);
            },
            .valtypes => {
                try w.byte(1);
                try w.byte(@intCast(m.aux));
            },
            .mem => {
                try w.unsigned(m.aux);
                try w.unsigned(@bitCast(m.imm));
            },
            .i32 => try w.signed(ir.signExtend(m.imm, 32)),
            .i64 => try w.signed(m.imm),
            .f32 => try w.little(@bitCast(m.imm), 4),
            .f64 => try w.little(@bitCast(m.imm), 8),
            .v128 => {
                try w.little(@bitCast(m.imm), 8);
                try w.little(@bitCast(m.high), 8);
            },
            .lane => try w.byte(@intCast(m.aux)),
            .memory => try w.byte(0),
            .memories => {
                try w.byte(0);
                try w.byte(0);
            },
        }
    }
};

/// What an instruction without a type of its own takes and leaves. null: it depends on more than
/// the instruction.
pub const Sig = struct { in: [3]?Val = @splat(null), out: ?Val = null };
pub fn sigOf(op: Op, ptr: Val) ?Sig {
    const n = @backingInt(op);
    const one = struct {
        fn f(a: Val, r: ?Val) Sig {
            return .{ .in = .{ a, null, null }, .out = r };
        }
    }.f;
    const two = struct {
        fn f(a: Val, b: Val, r: ?Val) Sig {
            return .{ .in = .{ a, b, null }, .out = r };
        }
    }.f;
    switch (op) {
        .nop, .atomic_fence => return .{},
        .i32_const => return .{ .out = .i32 },
        .i64_const => return .{ .out = .i64 },
        .f32_const => return .{ .out = .f32 },
        .f64_const => return .{ .out = .f64 },
        .v128_const => return .{ .out = .v128 },
        .i32_load, .i32_load8_s, .i32_load8_u, .i32_load16_s, .i32_load16_u => return one(ptr, .i32),
        .i64_load, .i64_load8_s, .i64_load8_u, .i64_load16_s, .i64_load16_u, .i64_load32_s, .i64_load32_u => return one(ptr, .i64),
        .f32_load => return one(ptr, .f32),
        .f64_load => return one(ptr, .f64),
        .v128_load => return one(ptr, .v128),
        .i32_store, .i32_store8, .i32_store16 => return two(ptr, .i32, null),
        .i64_store, .i64_store8, .i64_store16, .i64_store32 => return two(ptr, .i64, null),
        .f32_store => return two(ptr, .f32, null),
        .f64_store => return two(ptr, .f64, null),
        .v128_store => return two(ptr, .v128, null),
        .i32_eqz => return one(.i32, .i32),
        .i64_eqz => return one(.i64, .i32),
        .i32_wrap_i64 => return one(.i64, .i32),
        .i32_trunc_f32_s, .i32_trunc_f32_u, .i32_reinterpret_f32, .i32_trunc_sat_f32_s => return one(.f32, .i32),
        .i32_trunc_f64_s, .i32_trunc_f64_u, .i32_trunc_sat_f64_s => return one(.f64, .i32),
        .i64_extend_i32_s, .i64_extend_i32_u => return one(.i32, .i64),
        .i64_trunc_f32_s, .i64_trunc_f32_u, .i64_trunc_sat_f32_s => return one(.f32, .i64),
        .i64_trunc_f64_s, .i64_trunc_f64_u, .i64_reinterpret_f64, .i64_trunc_sat_f64_s => return one(.f64, .i64),
        .f32_convert_i32_s, .f32_convert_i32_u, .f32_reinterpret_i32 => return one(.i32, .f32),
        .f32_convert_i64_s, .f32_convert_i64_u => return one(.i64, .f32),
        .f32_demote_f64 => return one(.f64, .f32),
        .f64_convert_i32_s, .f64_convert_i32_u => return one(.i32, .f64),
        .f64_convert_i64_s, .f64_convert_i64_u, .f64_reinterpret_i64 => return one(.i64, .f64),
        .f64_promote_f32 => return one(.f32, .f64),
        .i32_extend8_s, .i32_extend16_s, .i32_clz, .i32_ctz, .i32_popcnt => return one(.i32, .i32),
        .i64_extend8_s, .i64_extend16_s, .i64_extend32_s, .i64_clz, .i64_ctz, .i64_popcnt => return one(.i64, .i64),
        .memory_copy => return .{ .in = .{ ptr, ptr, ptr } },
        .memory_fill => return .{ .in = .{ ptr, .i32, ptr } },
        .i32_atomic_load, .i32_atomic_load8_u, .i32_atomic_load16_u => return one(ptr, .i32),
        .i64_atomic_load, .i64_atomic_load8_u, .i64_atomic_load16_u, .i64_atomic_load32_u => return one(ptr, .i64),
        .i32_atomic_store, .i32_atomic_store8, .i32_atomic_store16 => return two(ptr, .i32, null),
        .i64_atomic_store, .i64_atomic_store8, .i64_atomic_store16, .i64_atomic_store32 => return two(ptr, .i64, null),
        .i32_atomic_rmw_add, .i32_atomic_rmw8_add_u, .i32_atomic_rmw16_add_u, .i32_atomic_rmw_xchg, .i32_atomic_rmw8_xchg_u, .i32_atomic_rmw16_xchg_u => return two(ptr, .i32, .i32),
        .i64_atomic_rmw_add, .i64_atomic_rmw_xchg => return two(ptr, .i64, .i64),
        .i32_atomic_rmw_cmpxchg, .i32_atomic_rmw8_cmpxchg_u, .i32_atomic_rmw16_cmpxchg_u => return .{ .in = .{ ptr, .i32, .i32 }, .out = .i32 },
        .i64_atomic_rmw_cmpxchg => return .{ .in = .{ ptr, .i64, .i64 }, .out = .i64 },
        .i8x16_splat, .i16x8_splat, .i32x4_splat => return one(.i32, .v128),
        .i64x2_splat => return one(.i64, .v128),
        .f32x4_splat => return one(.f32, .v128),
        .f64x2_splat => return one(.f64, .v128),
        .i8x16_extract_lane_u, .i16x8_extract_lane_u, .i32x4_extract_lane => return one(.v128, .i32),
        .i64x2_extract_lane => return one(.v128, .i64),
        .f32x4_extract_lane => return one(.v128, .f32),
        .f64x2_extract_lane => return one(.v128, .f64),
        .v128_bitselect => return .{ .in = .{ .v128, .v128, .v128 }, .out = .v128 },
        .i8x16_shl, .i8x16_shr_s, .i8x16_shr_u, .i16x8_shl, .i16x8_shr_s, .i16x8_shr_u, .i32x4_shl, .i32x4_shr_s, .i32x4_shr_u, .i64x2_shl, .i64x2_shr_s, .i64x2_shr_u => return two(.v128, .i32, .v128),
        .v128_not,
        .i8x16_neg,
        .i16x8_neg,
        .i32x4_neg,
        .i64x2_neg,
        .f32x4_abs,
        .f32x4_neg,
        .f32x4_sqrt,
        .f32x4_ceil,
        .f32x4_floor,
        .f32x4_trunc,
        .f32x4_nearest,
        .f64x2_abs,
        .f64x2_neg,
        .f64x2_sqrt,
        .f64x2_ceil,
        .f64x2_floor,
        .f64x2_trunc,
        .f64x2_nearest,
        .i32x4_trunc_sat_f32x4_s,
        .f32x4_convert_i32x4_s,
        => return one(.v128, .v128),
        else => {},
    }
    if (n >= 0x46 and n <= 0x4f) return two(.i32, .i32, .i32);
    if (n >= 0x51 and n <= 0x5a) return two(.i64, .i64, .i32);
    if (n >= 0x5b and n <= 0x60) return two(.f32, .f32, .i32);
    if (n >= 0x61 and n <= 0x66) return two(.f64, .f64, .i32);
    if (n >= 0x6a and n <= 0x78) return two(.i32, .i32, .i32);
    if (n >= 0x7c and n <= 0x8a) return two(.i64, .i64, .i64);
    if (n >= 0x8b and n <= 0x91) return one(.f32, .f32);
    if (n >= 0x92 and n <= 0x98) return two(.f32, .f32, .f32);
    if (n >= 0x99 and n <= 0x9f) return one(.f64, .f64);
    if (n >= 0xa0 and n <= 0xa6) return two(.f64, .f64, .f64);
    // The other operations on vectors have two.
    if (n >= simd and n < 0x1000) return two(.v128, .v128, .v128);
    return null;
}

test "bytes of instructions" {
    var room: [64]u8 = undefined;
    const Case = struct { m: M, want: []const u8 };
    for ([_]Case{
        .{ .m = .{ .op = .i32_const, .imm = -1 }, .want = &.{ 0x41, 0x7f } },
        .{ .m = .{ .op = .i32_const, .imm = 0xffff_ffff }, .want = &.{ 0x41, 0x7f } },
        .{ .m = .{ .op = .i32_const, .imm = 64 }, .want = &.{ 0x41, 0xc0, 0x00 } },
        .{ .m = .{ .op = .i64_const, .imm = std.math.minInt(i64) }, .want = &.{ 0x42, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x7f } },
        .{ .m = .{ .op = .i64_load32_u, .aux = 2, .imm = 200 }, .want = &.{ 0x35, 0x02, 0xc8, 0x01 } },
        .{ .m = .{ .op = .i64_store32, .aux = 2 }, .want = &.{ 0x3e, 0x02, 0x00 } },
        .{ .m = .{ .op = .br_table, .labels = &.{ 1, 0, 2 } }, .want = &.{ 0x0e, 0x02, 0x01, 0x00, 0x02 } },
        .{ .m = .{ .op = .memory_copy }, .want = &.{ 0xfc, 0x0a, 0x00, 0x00 } },
        .{ .m = .{ .op = .i64_trunc_sat_f64_s }, .want = &.{ 0xfc, 0x06 } },
        .{ .m = .{ .op = .i32_atomic_rmw16_cmpxchg_u, .aux = 1 }, .want = &.{ 0xfe, 0x4b, 0x01, 0x00 } },
        .{ .m = .{ .op = .f64x2_pmax }, .want = &.{ 0xfd, 0xf7, 0x01 } },
        .{ .m = .{ .op = .i32x4_mul }, .want = &.{ 0xfd, 0xb5, 0x01 } },
        .{ .m = .{ .op = .f64_const, .imm = @bitCast(@as(f64, 1)) }, .want = &.{ 0x44, 0, 0, 0, 0, 0, 0, 0xf0, 0x3f } },
        .{ .m = .{ .op = .i64_rotr }, .want = &.{0x8a} },
        .{ .m = .{ .op = .f64_copysign }, .want = &.{0xa6} },
        .{ .m = .{ .op = .i64_extend32_s }, .want = &.{0xc4} },
    }) |c| {
        var w: Bytes = .{ .b = &room };
        try w.inst(c.m);
        try std.testing.expectEqualSlices(u8, c.want, room[0..w.n]);
    }
    var w: Bytes = .{ .b = &room };
    try std.testing.expectError(error.Unsupported, w.inst(.{ .op = .address }));
}
