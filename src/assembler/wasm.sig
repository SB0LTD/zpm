//! Instructions of WebAssembly in the spelling of the specification and of LLVM: one to a
//! statement, `end_block`, `end_loop`, `end_if` and `end_function` for the four kinds of `end`,
//! and what the format needs besides, in directives.
//!
//!     f:
//!         .functype f (i32) -> (i32)
//!         .local i32, f64
//!         local.get 0
//!         i32.load x+4:p2align=1
//!         call g
//!         end_function
//!
//! A number that only the linker knows has as many bytes as the largest one: 5, or 10 where an
//! address has 64 bits.

const std = @import("std");
const types = @import("types.sig");
const core = @import("core.sig");

const Asm = core.Asm;
const Lex = core.Lex;
const Error = types.Error;
const Fixup = core.Fixup;
const Mod = core.Mod;
const Pool = types.Pool;
const Extra = types.Wasm.Extra;
const none = types.none;
const eql = std.mem.eql;
const startsWith = std.mem.startsWith;

const Run = struct { count: u32, val: u8 };
/// `start` and `end` are symbols without names.
const Body = struct { start: u32, end: u32 = none, type: u32, symbol: u32 };

pub const State = struct {
    types: Pool(types.Wasm.Type, 4) = .{},
    /// `Sym.wasm` is an index in here.
    infos: Pool(Extra, 4) = .{},
    bodies: Pool(Body, 3) = .{},
    runs: Pool(Run, 4) = .{},
    /// The body being written.
    now: u32 = none,
    /// The first of its runs of locals.
    first: u32 = 0,
    /// Its locals are written.
    begun: bool = false,
    /// How many blocks are open.
    depth: u32 = 0,
};

/// What the number of a fixup is; its `aux`.
const Use = enum(u8) {
    func,
    /// Of a load or a store.
    offset,
    /// Of i32.const and i64.const.
    value,
    /// The expression is the number of the type.
    type,
    global,
    table,
    tag,
};

const table_name = "__indirect_function_table";

pub fn valueType(w: []const u8) ?u8 {
    const all = [_]struct { []const u8, u8 }{
        .{ "i32", 0x7f },       .{ "i64", 0x7e },     .{ "f32", 0x7d },
        .{ "f64", 0x7c },       .{ "v128", 0x7b },    .{ "funcref", 0x70 },
        .{ "externref", 0x6f }, .{ "exnref", 0x69 },
    };
    for (all) |k| if (eql(u8, k[0], w)) return k[1];
    return null;
}

/// What this file says about a symbol.
fn info(a: *Asm, sym: u32) Error!*Extra {
    const s = a.symbols.at(sym);
    if (s.wasm == none) s.wasm = try a.wasm.infos.add(&a.arena, .{});
    return a.wasm.infos.at(s.wasm);
}
/// The same through other names; null when nothing is said.
fn known(a: *Asm, sym: u32) ?*Extra {
    var i = sym;
    for (0..100) |_| {
        const s = a.symbols.at(i);
        if (s.wasm != none) {
            const x = a.wasm.infos.at(s.wasm);
            if (x.kind != .data or s.state != .value) return x;
        }
        if (s.state != .value) return null;
        const n = a.nodes.at(s.expr);
        if (n.op != .sym) return null;
        i = n.a;
    }
    return null;
}

// -------------------------------------------------------------------- directives

fn values(a: *Asm, l: *Lex) Error![]const u8 {
    if (!l.eat('(')) return a.fail("expected '(' and the types", .{});
    var n: usize = 0;
    const start = l.i;
    var out: []u8 = &.{};
    for (0..2) |pass| {
        l.i = start;
        n = 0;
        while (!l.eat(')')) {
            if (n > 0 and !l.eat(',')) return a.fail("missing ')'", .{});
            const w = l.word();
            const v = valueType(w) orelse return a.fail("not a type: '{s}'", .{w});
            if (pass == 1) out[n] = v;
            n += 1;
        }
        if (pass == 0) out = try a.arena.alloc(u8, n);
    }
    return out;
}
/// `(i32, i64) -> (i32)`: the number of the type.
fn signature(a: *Asm, l: *Lex) Error!u32 {
    const params = try values(a, l);
    if (l.peek() != '-' or l.at(1) != '>') return a.fail("expected '->' and the types of the results", .{});
    l.i += 2;
    const results = try values(a, l);
    for (0..a.wasm.types.len) |i| {
        const t = a.wasm.types.at(@intCast(i));
        if (eql(u8, t.params, params) and eql(u8, t.results, results)) return @intCast(i);
    }
    return a.wasm.types.add(&a.arena, .{ .params = params, .results = results });
}
fn isHere(a: *Asm, s: *const core.Sym) bool {
    if (s.state != .label or !a.isCode(a.section())) return false;
    const c = a.chains.at(a.cur);
    return s.frag == c.last and s.off == a.frags.at(s.frag).len;
}
fn kindOf(a: *Asm, sym: u32, kind: types.Wasm.Kind) Error!*Extra {
    const x = try info(a, sym);
    const s = a.symbols.at(sym);
    if (x.kind != .data and x.kind != kind) return a.fail("'{s}' is already something else", .{s.name});
    x.kind = kind;
    s.known = true;
    return x;
}

pub fn directive(a: *Asm, w: []const u8, l: *Lex) Error!bool {
    if (eql(u8, w, ".functype")) {
        const i = try a.symbol(try a.name(l));
        const ty = try signature(a, l);
        const x = try kindOf(a, i, .func);
        const s = a.symbols.at(i);
        if (x.type != none and x.type != ty) return a.fail("'{s}' has two different types", .{s.name});
        x.type = ty;
        if (s.kind == .none) s.kind = .func;
        try finished(a, w, l);
        const m = &a.wasm;
        if (m.now != none) {
            if (m.bodies.at(m.now).symbol == i) return true;
            if (isHere(a, s)) return a.fail("a function begins inside of another one: end_function is missing", .{});
            return true;
        }
        if (!isHere(a, s)) return true;
        const start = try a.here();
        m.now = try m.bodies.add(&a.arena, .{ .start = start, .type = ty, .symbol = i });
        m.first = m.runs.len;
        m.begun = false;
        m.depth = 0;
        return true;
    }
    if (eql(u8, w, ".local")) {
        // The usual `.local`, for names, is another one.
        const save = l.i;
        const is_type = valueType(l.word()) != null;
        l.i = save;
        if (!is_type or a.wasm.now == none) return false;
        const m = &a.wasm;
        if (m.begun) return a.fail(".local after the first instruction", .{});
        while (true) {
            const t = l.word();
            const v = valueType(t) orelse return a.fail("not a type: '{s}'", .{t});
            if (m.runs.len > m.first and m.runs.at(m.runs.len - 1).val == v) {
                m.runs.at(m.runs.len - 1).count += 1;
            } else _ = try m.runs.add(&a.arena, .{ .count = 1, .val = v });
            if (!l.eat(',')) break;
        }
        try finished(a, w, l);
        return true;
    }
    if (eql(u8, w, ".import_module") or eql(u8, w, ".import_name") or eql(u8, w, ".export_name")) {
        const i = try a.symbol(try a.name(l));
        if (!l.eat(',')) return a.fail("{s} needs a symbol and a name", .{w});
        const nm = if (l.peek() == '"') try a.name(l) else l.rest();
        try finished(a, w, l);
        const x = try info(a, i);
        a.symbols.at(i).known = true;
        if (w[1] == 'e') {
            x.export_name = nm;
            // Nothing else may need it.
            a.symbols.at(i).needed = true;
        } else if (eql(u8, w, ".import_module")) x.import_module = nm else x.import_name = nm;
        return true;
    }
    if (eql(u8, w, ".globaltype")) {
        const i = try a.symbol(try a.name(l));
        if (!l.eat(',')) return a.fail("{s} needs a symbol and a type", .{w});
        const t = l.word();
        const x = try kindOf(a, i, .global);
        x.val = valueType(t) orelse return a.fail("not a type: '{s}'", .{t});
        if (l.eat(',')) {
            if (!l.eatWord("immutable")) return a.fail("unexpected '{s}'", .{l.rest()});
            x.mutable = false;
        }
        try finished(a, w, l);
        return true;
    }
    if (eql(u8, w, ".tabletype")) {
        const i = try a.symbol(try a.name(l));
        if (!l.eat(',')) return a.fail("{s} needs a symbol and a type", .{w});
        const t = l.word();
        const x = try kindOf(a, i, .table);
        x.val = valueType(t) orelse return a.fail("not a type: '{s}'", .{t});
        // How large it is the one says who defines it.
        while (l.eat(',')) _ = try a.absolute(l);
        try finished(a, w, l);
        return true;
    }
    if (eql(u8, w, ".tagtype")) {
        const i = try a.symbol(try a.name(l));
        var params: [16]u8 = undefined;
        var n: usize = 0;
        while (!l.done()) {
            if (n > 0) _ = l.eat(',');
            const t = l.word();
            if (n == params.len) return a.unsupported("a tag with more than {d} values is not supported", .{params.len});
            params[n] = valueType(t) orelse return a.fail("not a type: '{s}'", .{t});
            n += 1;
        }
        const x = try kindOf(a, i, .tag);
        x.type = for (0..a.wasm.types.len) |k| {
            const t = a.wasm.types.at(@intCast(k));
            if (t.results.len == 0 and eql(u8, t.params, params[0..n])) break @intCast(k);
        } else try a.wasm.types.add(&a.arena, .{ .params = try a.arena.dupe(params[0..n]), .results = "" });
        return true;
    }
    return false;
}
fn finished(a: *Asm, w: []const u8, l: *Lex) Error!void {
    if (!l.done()) return a.fail("unexpected '{s}' after {s}", .{ l.rest(), w });
}

// -------------------------------------------------------------------- instructions

const misc = 0x100;
const atomic = 0x200;
const simd = 0x300;

/// The instructions by their numbers, from the first one of the list on. `-`: there is none.
const List = struct { u16, []const u8 };
const lists = [_]List{
    .{ 0x00, "unreachable nop block loop if else try catch throw rethrow throw_ref" },
    .{ 0x0c, "br br_if br_table return call call_indirect return_call return_call_indirect" },
    .{ 0x18, "delegate catch_all drop select" },
    .{ 0x20, "local.get local.set local.tee global.get global.set table.get table.set" },
    .{ 0x28, "i32.load i64.load f32.load f64.load i32.load8_s i32.load8_u i32.load16_s i32.load16_u " ++
        "i64.load8_s i64.load8_u i64.load16_s i64.load16_u i64.load32_s i64.load32_u " ++
        "i32.store i64.store f32.store f64.store i32.store8 i32.store16 i64.store8 i64.store16 i64.store32 " ++
        "memory.size memory.grow i32.const i64.const f32.const f64.const" },
    .{ 0x45, "i32.eqz i32.eq i32.ne i32.lt_s i32.lt_u i32.gt_s i32.gt_u i32.le_s i32.le_u i32.ge_s i32.ge_u " ++
        "i64.eqz i64.eq i64.ne i64.lt_s i64.lt_u i64.gt_s i64.gt_u i64.le_s i64.le_u i64.ge_s i64.ge_u " ++
        "f32.eq f32.ne f32.lt f32.gt f32.le f32.ge f64.eq f64.ne f64.lt f64.gt f64.le f64.ge" },
    .{ 0x67, "i32.clz i32.ctz i32.popcnt i32.add i32.sub i32.mul i32.div_s i32.div_u i32.rem_s i32.rem_u i32.and " ++
        "i32.or i32.xor i32.shl i32.shr_s i32.shr_u i32.rotl i32.rotr " ++
        "i64.clz i64.ctz i64.popcnt i64.add i64.sub i64.mul i64.div_s i64.div_u i64.rem_s i64.rem_u i64.and " ++
        "i64.or i64.xor i64.shl i64.shr_s i64.shr_u i64.rotl i64.rotr" },
    .{ 0x8b, "f32.abs f32.neg f32.ceil f32.floor f32.trunc f32.nearest f32.sqrt f32.add f32.sub f32.mul f32.div f32.min f32.max f32.copysign " ++
        "f64.abs f64.neg f64.ceil f64.floor f64.trunc f64.nearest f64.sqrt f64.add f64.sub f64.mul f64.div f64.min f64.max f64.copysign" },
    .{ 0xa7, "i32.wrap_i64 i32.trunc_f32_s i32.trunc_f32_u i32.trunc_f64_s i32.trunc_f64_u i64.extend_i32_s i64.extend_i32_u " ++
        "i64.trunc_f32_s i64.trunc_f32_u i64.trunc_f64_s i64.trunc_f64_u " ++
        "f32.convert_i32_s f32.convert_i32_u f32.convert_i64_s f32.convert_i64_u f32.demote_f64 " ++
        "f64.convert_i32_s f64.convert_i32_u f64.convert_i64_s f64.convert_i64_u f64.promote_f32 " ++
        "i32.reinterpret_f32 i64.reinterpret_f64 f32.reinterpret_i32 f64.reinterpret_i64 " ++
        "i32.extend8_s i32.extend16_s i64.extend8_s i64.extend16_s i64.extend32_s" },
    .{ misc, "i32.trunc_sat_f32_s i32.trunc_sat_f32_u i32.trunc_sat_f64_s i32.trunc_sat_f64_u " ++
        "i64.trunc_sat_f32_s i64.trunc_sat_f32_u i64.trunc_sat_f64_s i64.trunc_sat_f64_u - - memory.copy memory.fill " ++
        "- - - table.grow table.size table.fill - i64.add128 i64.sub128 i64.mul_wide_s i64.mul_wide_u" },
    .{ atomic, "memory.atomic.notify memory.atomic.wait32 memory.atomic.wait64 atomic.fence" },
    .{ atomic + 0x10, "i32.atomic.load i64.atomic.load i32.atomic.load8_u i32.atomic.load16_u i64.atomic.load8_u i64.atomic.load16_u i64.atomic.load32_u " ++
        "i32.atomic.store i64.atomic.store i32.atomic.store8 i32.atomic.store16 i64.atomic.store8 i64.atomic.store16 i64.atomic.store32 " ++
        rmw("add") ++ rmw("sub") ++ rmw("and") ++ rmw("or") ++ rmw("xor") ++ rmw("xchg") ++ rmw("cmpxchg") },
    .{ simd, "v128.load v128.load8x8_s v128.load8x8_u v128.load16x4_s v128.load16x4_u v128.load32x2_s v128.load32x2_u " ++
        "v128.load8_splat v128.load16_splat v128.load32_splat v128.load64_splat v128.store v128.const i8x16.shuffle i8x16.swizzle " ++
        "i8x16.splat i16x8.splat i32x4.splat i64x2.splat f32x4.splat f64x2.splat " ++
        "i8x16.extract_lane_s i8x16.extract_lane_u i8x16.replace_lane i16x8.extract_lane_s i16x8.extract_lane_u i16x8.replace_lane " ++
        "i32x4.extract_lane i32x4.replace_lane i64x2.extract_lane i64x2.replace_lane f32x4.extract_lane f32x4.replace_lane f64x2.extract_lane f64x2.replace_lane " ++
        "i8x16.eq i8x16.ne i8x16.lt_s i8x16.lt_u i8x16.gt_s i8x16.gt_u i8x16.le_s i8x16.le_u i8x16.ge_s i8x16.ge_u " ++
        "i16x8.eq i16x8.ne i16x8.lt_s i16x8.lt_u i16x8.gt_s i16x8.gt_u i16x8.le_s i16x8.le_u i16x8.ge_s i16x8.ge_u " ++
        "i32x4.eq i32x4.ne i32x4.lt_s i32x4.lt_u i32x4.gt_s i32x4.gt_u i32x4.le_s i32x4.le_u i32x4.ge_s i32x4.ge_u " ++
        "f32x4.eq f32x4.ne f32x4.lt f32x4.gt f32x4.le f32x4.ge f64x2.eq f64x2.ne f64x2.lt f64x2.gt f64x2.le f64x2.ge " ++
        "v128.not v128.and v128.andnot v128.or v128.xor v128.bitselect v128.any_true " ++
        "v128.load8_lane v128.load16_lane v128.load32_lane v128.load64_lane v128.store8_lane v128.store16_lane v128.store32_lane v128.store64_lane " ++
        "v128.load32_zero v128.load64_zero f32x4.demote_f64x2_zero f64x2.promote_low_f32x4 " ++
        "i8x16.abs i8x16.neg i8x16.popcnt i8x16.all_true i8x16.bitmask i8x16.narrow_i16x8_s i8x16.narrow_i16x8_u " ++
        "f32x4.ceil f32x4.floor f32x4.trunc f32x4.nearest i8x16.shl i8x16.shr_s i8x16.shr_u " ++
        "i8x16.add i8x16.add_sat_s i8x16.add_sat_u i8x16.sub i8x16.sub_sat_s i8x16.sub_sat_u f64x2.ceil f64x2.floor " ++
        "i8x16.min_s i8x16.min_u i8x16.max_s i8x16.max_u f64x2.trunc i8x16.avgr_u " ++
        "i16x8.extadd_pairwise_i8x16_s i16x8.extadd_pairwise_i8x16_u i32x4.extadd_pairwise_i16x8_s i32x4.extadd_pairwise_i16x8_u " },
    .{ simd + 0x80, "i16x8.abs i16x8.neg i16x8.q15mulr_sat_s i16x8.all_true i16x8.bitmask i16x8.narrow_i32x4_s i16x8.narrow_i32x4_u " ++
        "i16x8.extend_low_i8x16_s i16x8.extend_high_i8x16_s i16x8.extend_low_i8x16_u i16x8.extend_high_i8x16_u i16x8.shl i16x8.shr_s i16x8.shr_u " ++
        "i16x8.add i16x8.add_sat_s i16x8.add_sat_u i16x8.sub i16x8.sub_sat_s i16x8.sub_sat_u f64x2.nearest " ++
        "i16x8.mul i16x8.min_s i16x8.min_u i16x8.max_s i16x8.max_u - i16x8.avgr_u " ++
        "i16x8.extmul_low_i8x16_s i16x8.extmul_high_i8x16_s i16x8.extmul_low_i8x16_u i16x8.extmul_high_i8x16_u" },
    .{ simd + 0xa0, "i32x4.abs i32x4.neg - i32x4.all_true i32x4.bitmask - - i32x4.extend_low_i16x8_s i32x4.extend_high_i16x8_s i32x4.extend_low_i16x8_u i32x4.extend_high_i16x8_u " ++
        "i32x4.shl i32x4.shr_s i32x4.shr_u i32x4.add - - i32x4.sub - - - i32x4.mul i32x4.min_s i32x4.min_u i32x4.max_s i32x4.max_u i32x4.dot_i16x8_s - " ++
        "i32x4.extmul_low_i16x8_s i32x4.extmul_high_i16x8_s i32x4.extmul_low_i16x8_u i32x4.extmul_high_i16x8_u" },
    .{ simd + 0xc0, "i64x2.abs i64x2.neg - i64x2.all_true i64x2.bitmask - - i64x2.extend_low_i32x4_s i64x2.extend_high_i32x4_s i64x2.extend_low_i32x4_u i64x2.extend_high_i32x4_u " ++
        "i64x2.shl i64x2.shr_s i64x2.shr_u i64x2.add - - i64x2.sub - - - i64x2.mul i64x2.eq i64x2.ne i64x2.lt_s i64x2.gt_s i64x2.le_s i64x2.ge_s " ++
        "i64x2.extmul_low_i32x4_s i64x2.extmul_high_i32x4_s i64x2.extmul_low_i32x4_u i64x2.extmul_high_i32x4_u" },
    .{ simd + 0xe0, "f32x4.abs f32x4.neg - f32x4.sqrt f32x4.add f32x4.sub f32x4.mul f32x4.div f32x4.min f32x4.max f32x4.pmin f32x4.pmax " ++
        "f64x2.abs f64x2.neg - f64x2.sqrt f64x2.add f64x2.sub f64x2.mul f64x2.div f64x2.min f64x2.max f64x2.pmin f64x2.pmax " ++
        "i32x4.trunc_sat_f32x4_s i32x4.trunc_sat_f32x4_u f32x4.convert_i32x4_s f32x4.convert_i32x4_u " ++
        "i32x4.trunc_sat_f64x2_s_zero i32x4.trunc_sat_f64x2_u_zero f64x2.convert_low_i32x4_s f64x2.convert_low_i32x4_u" },
    .{ simd + 0x100, "i8x16.relaxed_swizzle i32x4.relaxed_trunc_f32x4_s i32x4.relaxed_trunc_f32x4_u i32x4.relaxed_trunc_f64x2_s_zero i32x4.relaxed_trunc_f64x2_u_zero " ++
        "f32x4.relaxed_madd f32x4.relaxed_nmadd f64x2.relaxed_madd f64x2.relaxed_nmadd " ++
        "i8x16.relaxed_laneselect i16x8.relaxed_laneselect i32x4.relaxed_laneselect i64x2.relaxed_laneselect " ++
        "f32x4.relaxed_min f32x4.relaxed_max f64x2.relaxed_min f64x2.relaxed_max " ++
        "i16x8.relaxed_q15mulr_s i16x8.relaxed_dot_i8x16_i7x16_s i32x4.relaxed_dot_i8x16_i7x16_add_s" },
};
fn rmw(comptime op: []const u8) []const u8 {
    return "i32.atomic.rmw." ++ op ++ " i64.atomic.rmw." ++ op ++ " i32.atomic.rmw8." ++ op ++ "_u i32.atomic.rmw16." ++ op ++
        "_u i64.atomic.rmw8." ++ op ++ "_u i64.atomic.rmw16." ++ op ++ "_u i64.atomic.rmw32." ++ op ++ "_u ";
}

const map = blk: {
    @setEvalBranchQuota(4_000_000);
    const Entry = struct { []const u8, u16 };
    var all: [600]Entry = undefined;
    var n: usize = 0;
    for (lists) |x| {
        var code: u16 = x[0];
        var it = std.mem.tokenizeScalar(u8, x[1], ' ');
        while (it.next()) |w| : (code += 1) {
            if (w.len == 1) continue;
            all[n] = .{ w, code };
            n += 1;
        }
    }
    const final = all[0..n].*;
    break :blk std.StaticStringMap(u16).initComptime(final);
};
/// The number of an instruction: its byte, or its number behind 0xfc, 0xfe, 0xfd plus 0x100,
/// 0x200, 0x300.
pub fn number(w: []const u8) ?u16 {
    return map.get(w);
}

fn opcode(a: *Asm, n: u16) Error!void {
    if (n < misc) return a.int(n, 1);
    try a.int(if (n >= simd) 0xfd else if (n >= atomic) 0xfe else 0xfc, 1);
    try a.uleb(if (n >= simd) n - simd else if (n >= atomic) n - atomic else n - misc);
}

/// A number the linker or the layout puts in.
fn later(a: *Asm, use: Use, e: u32, wide: bool) Error!void {
    const n: u32 = if (wide) 10 else 5;
    const b = [_]u8{0x80} ** 9 ++ [_]u8{0};
    try a.bytes(b[10 - n ..]);
    try a.fixup(if (wide) .w_leb64 else .w_leb, n, e, 0, @backingInt(use));
}
/// The name of a function, a global, a table or a tag.
fn named(a: *Asm, l: *Lex, use: Use) Error!void {
    const e = try a.expr(l);
    if (a.constOf(e) != null) return a.fail("a name is needed here", .{});
    try later(a, use, e, false);
}
fn index(a: *Asm, l: *Lex) Error!u32 {
    const v = try a.absolute(l);
    if (v < 0 or v > 0xffff_ffff) return a.fail("{d} is no index", .{v});
    return @intCast(v);
}
fn label(a: *Asm, l: *Lex) Error!u32 {
    const v = try index(a, l);
    // The outermost label is the function itself.
    if (v > a.wasm.depth) return a.fail("there are not {d} blocks around this", .{v});
    return v;
}

/// The logarithm of the number of bytes that an access is about.
fn natural(w: []const u8) u32 {
    var i = std.mem.indexOf(u8, w, "load") orelse std.mem.indexOf(u8, w, "store") orelse std.mem.indexOf(u8, w, "rmw") orelse
        std.mem.indexOf(u8, w, "wait") orelse return 2; // memory.atomic.notify
    while (i < w.len and w[i] >= 'a' and w[i] <= 'z') i += 1;
    var n: u32 = 0;
    while (i < w.len and w[i] >= '0' and w[i] <= '9') : (i += 1) n = n * 10 + (w[i] - '0');
    // v128.load8x8_s and its like: 8 bytes.
    if (n != 0 and i < w.len and w[i] == 'x') return 3;
    return switch (n) {
        8 => 0,
        16 => 1,
        32 => 2,
        64 => 3,
        else => if (startsWith(u8, w, "v128")) 4 else if (w[1] == '6') 3 else 2,
    };
}

/// `sym+4:p2align=2`, or nothing.
fn access(a: *Asm, w: []const u8, l: *Lex) Error!void {
    const e = if (l.done() or l.peek() == ':' or l.peek() == ',') try a.constant(0) else try a.expr(l);
    var al = natural(w);
    if (l.eat(':')) {
        if (!l.eatWord("p2align") or !l.eat('=')) return a.fail("expected 'p2align='", .{});
        const v = try index(a, l);
        if (v > al) return a.fail("an alignment above the size of the access", .{});
        al = v;
    }
    try a.uleb(al);
    const wide = a.arch() == .wasm64;
    if (a.constOf(e)) |v| {
        if (v < 0 or (!wide and v > 0xffff_ffff)) return a.fail("{d} is no offset", .{v});
        return a.uleb(@intCast(v));
    }
    try later(a, .offset, e, wide);
}

/// `U`: an integer of the size of `T`, whose fraction has `fraction` bits.
fn float(comptime T: type, comptime U: type, comptime fraction: comptime_int, a: *Asm, l: *Lex) Error!U {
    const whole = l.rest();
    var t = whole;
    const neg = t.len > 0 and t[0] == '-';
    if (neg or (t.len > 0 and t[0] == '+')) t = t[1..];
    const sign: U = if (neg) @as(U, 1) << (@bitSizeOf(T) - 1) else 0;
    const inf: U = @bitCast(std.math.inf(T));
    const quiet = @as(U, 1) << (fraction - 1);
    if (eql(u8, t, "infinity") or eql(u8, t, "inf")) return sign | inf;
    if (eql(u8, t, "nan")) return sign | inf | quiet;
    if (startsWith(u8, t, "nan:0x")) {
        const v = std.fmt.parseInt(U, t[6..], 16) catch return a.fail("not a number: '{s}'", .{whole});
        if (v == 0 or v >= quiet << 1) return a.fail("not a number: '{s}'", .{whole});
        return sign | inf | v;
    }
    if (t.len == 0 or !(t[0] >= '0' and t[0] <= '9')) return a.fail("not a number: '{s}'", .{whole});
    const x = std.fmt.parseFloat(T, t) catch return a.fail("not a number: '{s}'", .{whole});
    return sign | @as(U, @bitCast(x));
}

pub fn instruction(a: *Asm, w0: []const u8, l: *Lex) Error!void {
    const m = &a.wasm;
    if (m.now == none) return a.fail("an instruction outside of a function: '.functype' has to follow its label", .{});
    if (!m.begun) {
        m.begun = true;
        const count = m.runs.len - m.first;
        try a.uleb(count);
        for (0..count) |k| {
            const r = m.runs.at(@intCast(m.first + k));
            try a.uleb(r.count);
            try a.int(r.val, 1);
        }
    }
    if (eql(u8, w0, "end_function")) {
        if (m.depth != 0) return a.fail("{d} blocks are still open at the end of the function", .{m.depth});
        try a.int(0x0b, 1);
        m.bodies.at(m.now).end = try a.here();
        m.now = none;
        return;
    }
    for ([_][]const u8{ "end", "end_block", "end_loop", "end_if", "end_try" }) |x| if (eql(u8, w0, x)) {
        if (m.depth == 0) return a.fail("'{s}' without a block", .{w0});
        m.depth -= 1;
        return a.int(0x0b, 1);
    };
    // `i32.select` and its like say what the bytes do not.
    const w = if (std.mem.endsWith(u8, w0, ".select") and valueType(w0[0 .. w0.len - 7]) != null) w0[w0.len - 6 ..] else w0;
    const n = number(w) orelse return a.fail("unknown instruction '{s}'", .{w0});
    const wide = a.arch() == .wasm64;
    switch (n) {
        // block, loop, if, try
        0x02, 0x03, 0x04, 0x06 => {
            try opcode(a, n);
            m.depth += 1;
            if (l.done()) return a.int(0x40, 1);
            if (l.peek() == '(') {
                const ty = try signature(a, l);
                return later(a, .type, try a.constant(ty), false);
            }
            const t = l.word();
            try a.int(valueType(t) orelse return a.fail("not a type: '{s}'", .{t}), 1);
        },
        // else, catch, catch_all
        0x05, 0x19 => {
            if (m.depth == 0) return a.fail("'{s}' without a block", .{w});
            try opcode(a, n);
        },
        0x07, 0x08 => {
            if (n == 7 and m.depth == 0) return a.fail("'{s}' without a block", .{w});
            try opcode(a, n);
            try named(a, l, .tag);
        },
        // It is an end as well.
        0x18 => {
            if (m.depth == 0) return a.fail("'{s}' without a block", .{w});
            m.depth -= 1;
            try opcode(a, n);
            try a.uleb(try label(a, l));
        },
        0x09, 0x0c, 0x0d => {
            try opcode(a, n);
            try a.uleb(try label(a, l));
        },
        // br_table {0, 1, 2}
        0x0e => {
            try opcode(a, n);
            const braces = l.eat('{');
            const start = l.i;
            var count: u32 = 0;
            for (0..2) |pass| {
                l.i = start;
                if (pass == 1) try a.uleb(count - 1);
                while (true) {
                    const v = try label(a, l);
                    if (pass == 1) try a.uleb(v) else count += 1;
                    if (!l.eat(',')) break;
                }
            }
            if (braces and !l.eat('}')) return a.fail("missing '}}'", .{});
        },
        0x10, 0x12 => {
            try opcode(a, n);
            try named(a, l, .func);
        },
        0x11, 0x13 => {
            try opcode(a, n);
            // With the name of a table the linker knows its number, without it is 0.
            var table: u32 = none;
            if (l.peek() != '(') {
                table = try a.expr(l);
                if (!l.eat(',')) return a.fail("the type of the function is missing", .{});
            }
            try later(a, .type, try a.constant(try signature(a, l)), false);
            if (table != none) return later(a, .table, table, false);
            a.symbols.at(try functionTable(a)).desc |= 0x20;
            try a.int(0, 1);
        },
        // select, with a type or without
        0x1b => {
            if (l.done()) return opcode(a, n);
            const t = l.word();
            const v = valueType(t) orelse return a.fail("not a type: '{s}'", .{t});
            try a.bytes(&.{ 0x1c, 1, v });
        },
        0x20...0x22 => {
            try opcode(a, n);
            try a.uleb(try index(a, l));
        },
        0x23, 0x24 => {
            try opcode(a, n);
            try named(a, l, .global);
        },
        0x25, 0x26, misc + 15...misc + 17 => {
            try opcode(a, n);
            try named(a, l, .table);
        },
        0x28...0x3e, atomic...atomic + 2, atomic + 0x10...atomic + 0x4e, simd...simd + 11, simd + 0x5c, simd + 0x5d => {
            try opcode(a, n);
            try access(a, w, l);
        },
        // v128.load8_lane and its like
        simd + 0x54...simd + 0x5b => {
            try opcode(a, n);
            try access(a, w, l);
            if (!l.eat(',')) return a.fail("the lane is missing", .{});
            try lane(a, l, @as(u32, 16) >> @intCast(natural(w)));
        },
        // Which memory: there is one.
        0x3f, 0x40, misc + 11 => {
            try opcode(a, n);
            try zeros(a, l, 1);
        },
        misc + 10 => {
            try opcode(a, n);
            try zeros(a, l, 2);
        },
        atomic + 3 => {
            try opcode(a, n);
            try a.int(0, 1);
        },
        0x41 => {
            try opcode(a, n);
            const e = try a.expr(l);
            const v = a.constOf(e) orelse return later(a, .value, e, false);
            if (v < -0x8000_0000 or v > 0xffff_ffff) return a.fail("{d} does not fit in 32 bits", .{v});
            try a.sleb(@as(i32, @truncate(v)));
        },
        0x42 => {
            try opcode(a, n);
            const e = try a.expr(l);
            const v = a.constOf(e) orelse {
                if (!wide) return a.fail("an address has 32 bits here", .{});
                return later(a, .value, e, true);
            };
            try a.sleb(v);
        },
        0x43 => {
            try opcode(a, n);
            try a.int(try float(f32, u32, 23, a, l), 4);
        },
        0x44 => {
            try opcode(a, n);
            try a.int(try float(f64, u64, 52, a, l), 8);
        },
        // v128.const: 2, 4, 8 or 16 numbers
        simd + 12 => {
            try opcode(a, n);
            var v: [16]i64 = undefined;
            var count: usize = 0;
            while (true) {
                if (count == v.len) return a.fail("a vector has 16 bytes", .{});
                v[count] = try a.absolute(l);
                count += 1;
                if (!l.eat(',')) break;
            }
            if (count < 2 or !std.math.isPowerOfTwo(count)) return a.fail("a vector has 2, 4, 8 or 16 elements", .{});
            for (v[0..count]) |x| {
                if (count > 2) {
                    const bits: u6 = @intCast(128 / count);
                    if ((x >> bits) != 0 and (x >> (bits - 1)) != -1) return a.fail("{d} does not fit in {d} bits", .{ x, bits });
                }
                try a.int(@bitCast(x), @intCast(16 / count));
            }
        },
        // i8x16.shuffle
        simd + 13 => {
            try opcode(a, n);
            for (0..16) |k| {
                if (k > 0 and !l.eat(',')) return a.fail("a shuffle has 16 lanes", .{});
                try lane(a, l, 32);
            }
        },
        simd + 0x15...simd + 0x22 => {
            try opcode(a, n);
            try lane(a, l, switch (n - simd) {
                0x15...0x17 => 16,
                0x18...0x1a => 8,
                0x1b, 0x1c, 0x1f, 0x20 => 4,
                else => 2,
            });
        },
        else => try opcode(a, n),
    }
}
fn lane(a: *Asm, l: *Lex, count: u32) Error!void {
    const v = try index(a, l);
    if (v >= count) return a.fail("there is no lane {d}", .{v});
    try a.int(v, 1);
}
fn zeros(a: *Asm, l: *Lex, n: u32) Error!void {
    if (!l.done()) for (0..n) |k| {
        if (k > 0 and !l.eat(',')) return a.fail("expected {d} memories", .{n});
        if (try index(a, l) != 0) return a.unsupported("a second memory is not supported", .{});
    };
    try a.int(0, n);
}

/// The table that calls through an address go through.
fn functionTable(a: *Asm) Error!u32 {
    const i = try a.symbol(table_name);
    const x = try kindOf(a, i, .table);
    x.val = 0x70;
    a.symbols.at(i).needed = true;
    return i;
}

// -------------------------------------------------------------------- the end

fn putLeb(a: *Asm, b: []u8, v: i64, signed: bool) Error!void {
    var x = v;
    for (b, 0..) |*p, k| {
        p.* = @intCast(x & 127);
        x >>= 7;
        if (k + 1 < b.len) p.* |= 128;
    }
    const last = b[b.len - 1];
    const ok = if (signed) (x == 0 and last & 64 == 0) or (x == -1 and last & 64 != 0) else x == 0;
    if (!ok) return a.fail("{d} does not fit here", .{v});
}

/// Of `core.Asm.resolve`, for everything but `.reloc`.
pub fn resolve(a: *Asm, f: *const Fixup, b: []u8, sec: u32, place: u64) Error!?types.Reloc {
    const leb = f.kind == .w_leb or f.kind == .w_leb64;
    const use: Use = if (leb) @fromBackingInt(@intCast(f.aux)) else .value;
    if (use == .type) return .{ .section = sec, .offset = place, .kind = 6, .target = .none, .addend = a.constOf(f.expr) orelse 0 };
    var v = try a.eval(f.expr);
    v.off +%= f.adj;
    if (v.minus != none) {
        const m = a.locate(v.minus);
        if (m == null or f.kind != .d32 or a.sectionOfFrag(m.?.frag) != sec) return a.fail("the distance to '{s}' is not known here", .{a.symbols.at(v.minus).name});
        v.off +%= @as(i64, @bitCast(place)) -% a.addressOf(m.?);
    }
    if (v.plus == none) {
        if (v.minus != none) return a.fail("a negative address cannot be relocated", .{});
        switch (f.kind) {
            .w_leb, .w_leb64 => {
                if (use != .value and use != .offset) return a.fail("a name is needed here", .{});
                var x = v.off;
                if (f.kind == .w_leb and use == .value) {
                    if (x < -0x8000_0000 or x > 0xffff_ffff) return a.fail("{d} does not fit in 32 bits", .{x});
                    x = @as(i32, @truncate(x));
                }
                try putLeb(a, b, x, use == .value);
            },
            .d8 => {
                if (v.off < -128 or v.off > 255) return a.fail("{d} does not fit in a byte", .{v.off});
                b[0] = @truncate(@as(u64, @bitCast(v.off)));
            },
            .d16 => {
                if (v.off < -0x8000 or v.off > 0xffff) return a.fail("{d} does not fit in 2 bytes", .{v.off});
                std.mem.writeInt(u16, b[0..2], @truncate(@as(u64, @bitCast(v.off))), .little);
            },
            .d32 => {
                if (v.off < -0x8000_0000 or v.off > 0xffff_ffff) return a.fail("{d} does not fit in 4 bytes", .{v.off});
                std.mem.writeInt(u32, b[0..4], @truncate(@as(u64, @bitCast(v.off))), .little);
            },
            .d64 => std.mem.writeInt(u64, b[0..8], @bitCast(v.off), .little),
            else => return a.fail("the value cannot be put here", .{}),
        }
        return null;
    }

    // What it is about: a function, data, a place in code, or one in a section of its own.
    const What = enum { func, data, code, custom, global, table, tag };
    const nm = a.symbols.at(v.plus).name;
    const say = known(a, v.plus);
    const at = a.locate(v.plus);
    const what: What = blk: {
        if (say) |x| switch (x.kind) {
            .func => break :blk .func,
            .global => break :blk .global,
            .table => break :blk .table,
            .tag => break :blk .tag,
            .data => {},
        };
        if (at) |x| {
            const flags = a.sections.at(a.sectionOfFrag(x.frag)).out.flags;
            break :blk if (flags & 4 != 0) .code else if (flags & 2 != 0) .data else .custom;
        }
        if (a.symbols.at(v.plus).kind == .func) return a.fail("the type of the function '{s}' is not known: '.functype' is missing", .{nm});
        break :blk .data;
    };
    const wide = f.kind == .w_leb64 or f.kind == .d64;
    const allocated = a.sections.at(sec).out.flags & 2 != 0;
    var mod: Mod = v.mod;
    const kind: u32 = switch (use) {
        .func => if (what == .func) 0 else return a.fail("'{s}' is not known as a function: '.functype' is missing", .{nm}),
        .global => if (what == .global) 7 else if ((what == .func or what == .data) and mod == .got) blk: {
            mod = .none;
            break :blk 7;
        } else return a.fail("'{s}' is not known as a global: '.globaltype' is missing", .{nm}),
        .table => blk: {
            if (what != .table and eql(u8, nm, table_name)) {
                _ = try functionTable(a);
            } else if (what != .table) return a.fail("'{s}' is not known as a table: '.tabletype' is missing", .{nm});
            break :blk 20;
        },
        .tag => if (what == .tag) 10 else return a.fail("'{s}' is not known as a tag: '.tagtype' is missing", .{nm}),
        .offset => if (what == .data) (if (wide) 14 else 3) else return a.fail("'{s}' is not in memory", .{nm}),
        .type => unreachable,
        .value => if (leb) switch (what) {
            .func => switch (mod) {
                .none => if (wide) 18 else 1,
                .w_tbrel => if (wide) 24 else 12,
                else => return a.fail("this operator is not for functions", .{}),
            },
            .data => switch (mod) {
                .none => if (wide) 15 else 4,
                .w_mbrel => if (wide) 17 else 11,
                .w_tlsrel => if (wide) 25 else 21,
                else => return a.fail("this operator is not for data", .{}),
            },
            else => return a.fail("'{s}' has no address", .{nm}),
        } else blk: {
            if (f.kind != .d32 and f.kind != .d64) return a.fail("an address does not fit in {d} bytes", .{f.kind.size()});
            switch (what) {
                .func, .code => {
                    if (!allocated) break :blk if (wide) 22 else 8;
                    if (what == .code) return a.fail("the code has no addresses", .{});
                    if (mod == .w_funcindex and !wide) break :blk 26;
                    break :blk if (wide) 19 else 2;
                },
                .data => {
                    if (v.minus != none) break :blk 23;
                    break :blk if (wide) 16 else 5;
                },
                .custom => {
                    if (wide or allocated) return a.fail("'{s}' has no address", .{nm});
                    break :blk 9;
                },
                else => return a.fail("'{s}' has no address", .{nm}),
            }
        },
    };
    if (mod != .none and mod != .w_tbrel and mod != .w_mbrel and mod != .w_tlsrel and mod != .w_funcindex) return a.fail("unknown operator for '{s}'", .{nm});
    if (v.minus != none and kind != 23) return a.fail("a distance to '{s}' cannot be relocated", .{nm});
    v.mod = .none;
    v.minus = none;
    const r = try a.reference(v, sec, true);
    switch (kind) {
        1, 2, 12, 18, 19, 24 => {
            // The functions to call first are a list of their own in the object.
            if (!@import("wasm_object.sig").isInit(a.sections.at(sec).out.name)) _ = try functionTable(a);
            if (r.addend != 0) return a.fail("a place inside of the function '{s}' has no address", .{nm});
        },
        0, 7, 10, 20, 26 => if (r.addend != 0) return a.fail("a number after the name '{s}'", .{nm}),
        else => {},
    }
    return .{ .section = sec, .offset = place, .kind = kind, .target = r.target, .addend = r.addend };
}

/// For the object, once the symbols have their numbers.
pub fn collect(a: *Asm, symbols: []const types.Symbol, sections: []const types.Section) Error!types.Wasm {
    const m = &a.wasm;
    if (m.now != none) return a.fail("'{s}' has no end_function", .{a.symbols.at(m.bodies.at(m.now).symbol).name});
    const tys = try a.arena.alloc(types.Wasm.Type, m.types.len);
    for (tys, 0..) |*t, i| t.* = m.types.at(@intCast(i)).*;
    const funcs = try a.arena.alloc(types.Wasm.Func, m.bodies.len);
    for (funcs, 0..) |*o, i| {
        const f = m.bodies.at(@intCast(i));
        const from = a.locate(f.start).?;
        o.* = .{ .section = a.sectionOfFrag(from.frag), .start = @bitCast(a.addressOf(from)), .end = @bitCast(a.addressOf(a.locate(f.end).?)), .type = f.type };
    }
    std.sort.block(types.Wasm.Func, funcs, {}, struct {
        fn less(_: void, x: types.Wasm.Func, y: types.Wasm.Func) bool {
            return if (x.section != y.section) x.section < y.section else x.start < y.start;
        }
    }.less);
    // Code is nothing but functions.
    var k: usize = 0;
    for (sections, 0..) |*s, i| {
        if (s.flags & 4 == 0) continue;
        var at: u64 = 0;
        while (k < funcs.len and funcs[k].section == i) : (k += 1) {
            if (funcs[k].start != at) return a.fail("bytes outside of a function in section '{s}'", .{s.name});
            at = funcs[k].end;
        }
        if (at != s.size) return a.fail("bytes outside of a function in section '{s}'", .{s.name});
    }
    if (k != funcs.len) return a.fail("a function outside of a section for code", .{});
    const extra = try a.arena.alloc(Extra, symbols.len);
    @memset(extra, .{});
    for (0..a.symbols.len) |i| {
        const s = a.symbols.at(@intCast(i));
        if (s.out == none or s.out >= extra.len) continue;
        const x = known(a, @intCast(i)) orelse continue;
        extra[s.out] = x.*;
        if (s.wasm == none) {
            extra[s.out].export_name = "";
        } else {
            const own = a.wasm.infos.at(s.wasm);
            extra[s.out].export_name = own.export_name;
            extra[s.out].import_module = own.import_module;
            extra[s.out].import_name = own.import_name;
        }
    }
    return .{ .types = tys, .funcs = funcs, .symbols = extra };
}

test "numbers of instructions" {
    const Case = struct { []const u8, u16 };
    for ([_]Case{
        .{ "unreachable", 0 },                .{ "throw_ref", 0x0a },             .{ "return_call_indirect", 0x13 },
        .{ "select", 0x1b },                  .{ "table.set", 0x26 },             .{ "f64.const", 0x44 },
        .{ "i64.load32_u", 0x35 },            .{ "i64.store32", 0x3e },           .{ "i32.ge_u", 0x4f },
        .{ "i64.ge_u", 0x5a },                .{ "f64.ge", 0x66 },                .{ "i32.rotr", 0x78 },
        .{ "i64.rotr", 0x8a },                .{ "f32.copysign", 0x98 },          .{ "f64.copysign", 0xa6 },
        .{ "i64.extend_i32_u", 0xad },        .{ "f64.reinterpret_i64", 0xbf },   .{ "i64.extend32_s", 0xc4 },
        .{ "memory.copy", misc + 10 },        .{ "table.fill", misc + 17 },       .{ "i64.mul_wide_u", misc + 22 },
        .{ "i64.atomic.store32", atomic + 0x1d }, .{ "i64.atomic.rmw32.add_u", atomic + 0x24 },
        .{ "i32.atomic.rmw.xchg", atomic + 0x41 }, .{ "i64.atomic.rmw32.cmpxchg_u", atomic + 0x4e },
        .{ "v128.const", simd + 12 },         .{ "f64x2.replace_lane", simd + 0x22 }, .{ "f64x2.ge", simd + 0x4c },
        .{ "v128.any_true", simd + 0x53 },    .{ "v128.store64_lane", simd + 0x5b }, .{ "f32x4.ceil", simd + 0x67 },
        .{ "i32x4.extadd_pairwise_i16x8_u", simd + 0x7f }, .{ "i16x8.extmul_high_i8x16_u", simd + 0x9f },
        .{ "i32x4.mul", simd + 0xb5 },        .{ "i32x4.extmul_high_i16x8_u", simd + 0xbf }, .{ "i64x2.mul", simd + 0xd5 },
        .{ "i64x2.extmul_high_i32x4_u", simd + 0xdf }, .{ "f64x2.pmax", simd + 0xf7 }, .{ "f64x2.convert_low_i32x4_u", simd + 0xff },
    }) |c| try std.testing.expectEqual(@as(?u16, c[1]), number(c[0]));
    try std.testing.expectEqual(@as(?u16, null), number("i32.frob"));
    // The optimizer has the same numbers.
    const as = @import("opt").wasm.as;
    for (std.enums.values(as.Op)) |op| {
        if (@backingInt(op) >= 0x1000 or op == .end or op == .select_t) continue;
        var buf: [40]u8 = undefined;
        const t = @tagName(op);
        @memcpy(buf[0..t.len], t);
        const nm = spelling(buf[0..t.len]);
        try std.testing.expectEqual(@as(?u16, @backingInt(op)), number(nm));
    }
}

/// From a name of ../opt/wasm_asm.sig, in place: `i32_atomic_rmw8_add_u` is `i32.atomic.rmw8.add_u`.
pub fn spelling(b: []u8) []const u8 {
    for ([_][]const u8{ "br_", "call_", "return_", "select_" }) |x| if (startsWith(u8, b, x)) return b;
    var i: usize = 0;
    // The first word, `atomic`, and what comes after `rmw`.
    while (std.mem.indexOfScalarPos(u8, b, i, '_')) |p| {
        b[p] = '.';
        i = p + 1;
        const rest = b[i..];
        if (!startsWith(u8, rest, "atomic_") and !startsWith(u8, rest, "rmw")) break;
    }
    return b;
}
