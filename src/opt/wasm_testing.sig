//! WebAssembly checked: the bytes of a function are read back, the operand stack is checked the way
//! the specification says, and then they run. The programs are those of testing.sig, and random
//! control-flow graphs, most of which have loops with several entries.

const std = @import("std");
const opt = @import("opt.sig");
const t = @import("testing.sig");
const ir = opt.ir;
const wasm = opt.wasm;
const as = wasm.as;
const vector_sim = @import("wasm_vector_sim.sig");
const Ty = ir.Ty;
const V = ir.V;
const B = ir.B;
const Val = as.Val;
const none = ir.none;

const base = t.base;
const top = t.base + t.mem_size;

/// Takes what `wasm.generate` writes.
const Code = struct {
    pub const Fail = ir.Error;

    w: as.Bytes,
    ptr: Ty,
    locals: []Val,
    nl: usize = 0,
    frame: u32 = 0,

    fn init(s: *ir.Scratch, f: *const ir.Func, params: []const Val) ir.Error!Code {
        var c: Code = .{ .w = .{ .b = try s.take(u8, 1 << 20) }, .ptr = f.ptr, .locals = try s.take(Val, 1 << 16) };
        @memcpy(c.locals[0..params.len], params);
        c.nl = params.len;
        return c;
    }
    pub fn begin(c: *Code, fr: wasm.Frame) Fail!void {
        if (fr.locals.len > c.locals.len - c.nl) return error.NoSpace;
        @memcpy(c.locals[c.nl..][0..fr.locals.len], fr.locals);
        c.nl += fr.locals.len;
        c.frame = fr.size;
    }
    pub fn inst(c: *Code, m: as.M) Fail!void {
        switch (m.op) {
            .address => try c.w.inst(.{ .op = if (c.ptr == .i32) .i32_const else .i64_const, .imm = base + m.imm }),
            .stack_get => try c.w.inst(.{ .op = .global_get }),
            .stack_set => try c.w.inst(.{ .op = .global_set }),
            else => try c.w.inst(m),
        }
    }
};

/// Reads the bytes.
const Reader = struct {
    b: []const u8,
    at: usize = 0,

    const Bad = error{BadCode};
    const known = blk: {
        @setEvalBranchQuota(10_000);
        var list: [0x420]?as.Op = @splat(null);
        for (std.enums.values(as.Op)) |x| if (@backingInt(x) < list.len) {
            list[@backingInt(x)] = x;
        };
        break :blk list;
    };
    fn byte(r: *Reader) Bad!u8 {
        if (r.at == r.b.len) return error.BadCode;
        r.at += 1;
        return r.b[r.at - 1];
    }
    fn unsigned(r: *Reader) Bad!u64 {
        var x: u64 = 0;
        var n: u32 = 0;
        while (n < 70) : (n += 7) {
            const y = try r.byte();
            x |= @as(u64, y & 0x7f) << @intCast(n);
            if ((y & 0x80) == 0) return x;
        }
        return error.BadCode;
    }
    fn signed(r: *Reader, bits: u32) Bad!i64 {
        var x: u64 = 0;
        var n: u32 = 0;
        while (n < 70) {
            const y = try r.byte();
            x |= @as(u64, y & 0x7f) << @intCast(n);
            n += 7;
            if ((y & 0x80) == 0) {
                const v = ir.signExtend(@bitCast(x), n);
                if (n > bits + 6 or v != ir.signExtend(v, bits)) return error.BadCode;
                return v;
            }
        }
        return error.BadCode;
    }
    fn little(r: *Reader, n: u32) Bad!u64 {
        var x: u64 = 0;
        for (0..n) |k| x |= @as(u64, try r.byte()) << @intCast(8 * k);
        return x;
    }
    fn next(r: *Reader) Bad!as.M {
        var n: u64 = try r.byte();
        if (n == 0xfc or n == 0xfd or n == 0xfe) n = (if (n == 0xfc) @as(u64, 0x100) else if (n == 0xfe) @as(u64, 0x200) else 0x300) + try r.unsigned();
        const op = if (n < known.len) known[@intCast(n)] orelse return error.BadCode else return error.BadCode;
        var m: as.M = .{ .op = op };
        switch (as.immOf(op)) {
            .none => {},
            .block => if (try r.byte() != 0x40) return error.BadCode,
            .label, .index, .func => m.aux = @intCast(try r.unsigned()),
            // Read again when it runs.
            .labels => m.aux = @intCast(r.at),
            .type_table => {
                m.aux = @intCast(try r.unsigned());
                if (try r.byte() != 0) return error.BadCode;
            },
            .valtypes => return error.BadCode,
            .mem => {
                m.aux = @intCast(try r.unsigned());
                m.imm = @bitCast(try r.unsigned());
            },
            .i32 => m.imm = try r.signed(32),
            .i64 => m.imm = try r.signed(64),
            .f32 => m.imm = @bitCast(try r.little(4)),
            .f64 => m.imm = @bitCast(try r.little(8)),
            .v128, .lanes => {
                m.imm = @bitCast(try r.little(8));
                m.high = @bitCast(try r.little(8));
            },
            .lane => m.aux = try r.byte(),
            .memory => if (try r.byte() != 0) return error.BadCode,
            .memories => if (try r.little(2) != 0) return error.BadCode,
        }
        return m;
    }
};

/// The function a call calls.
const Callee = struct { args: []const Ty, two: bool, throws: bool = false };

const Failure = t.Failure || ir.Error || Reader.Bad || error{BadTypes};

const Machine = struct {
    code: *const Code,
    results: []const Val,
    callee: Callee,
    /// Of a block, an if, an else: where its end is, or the else, behind the instruction.
    far: []u32,
    m: *t.Mem,
    locals: []t.Val,
    stack: []t.Val,
    labels: []Label,

    /// `to`: where a branch goes on, for a loop its beginning.
    /// `handler`: where the `catch` of a `try` is that has not been entered.
    const Label = struct { to: usize, height: usize, loop: bool, handler: usize = 0 };
    const Block = struct { op: as.Op, at: usize, height: usize, dead: bool = false };

    fn init(s: *ir.Scratch, code: *const Code, results: []const Val, callee: Callee) ir.Error!Machine {
        return .{
            .code = code,
            .results = results,
            .callee = callee,
            .far = try s.fill(u32, code.w.n + 1, 0),
            .m = &(try s.take(t.Mem, 1))[0],
            .locals = try s.take(t.Val, code.nl),
            .stack = try s.take(t.Val, 1 << 13),
            .labels = try s.take(Label, 1 << 13),
        };
    }

    const Types = struct {
        have: []?Val,
        n: usize = 0,
        open: []Block,
        no: usize = 0,

        fn push(x: *Types, v: ?Val) Failure!void {
            if (x.n == x.have.len) return error.BadStack;
            x.have[x.n] = v;
            x.n += 1;
        }
        fn any(x: *Types) Failure!?Val {
            const b = &x.open[x.no - 1];
            if (x.n == b.height) return if (b.dead) null else error.BadTypes;
            x.n -= 1;
            return x.have[x.n];
        }
        fn pop(x: *Types, v: Val) Failure!void {
            if (try x.any()) |y| if (y != v) return error.BadTypes;
        }
        fn die(x: *Types) void {
            const b = &x.open[x.no - 1];
            x.n = b.height;
            b.dead = true;
        }
    };

    /// The specification's algorithm (appendix, "Validation Algorithm"). Fills `far`.
    fn validate(k: *Machine, s: *ir.Scratch) Failure!void {
        const mark = s.pos;
        defer s.pos = mark;
        const word: Val = if (k.code.ptr == .i32) .i32 else .i64;
        var x: Types = .{ .have = try s.take(?Val, 1 << 13), .open = try s.take(Block, 1 << 13) };
        var r: Reader = .{ .b = k.code.w.b[0..k.code.w.n] };
        x.open[0] = .{ .op = .block, .at = 0, .height = 0 };
        x.no = 1;
        while (x.no > 0) {
            const m = try r.next();
            switch (m.op) {
                .@"unreachable" => x.die(),
                .block, .loop, .@"if", .@"try" => {
                    if (m.op == .@"if") try x.pop(.i32);
                    if (x.no == x.open.len) return error.BadStack;
                    x.open[x.no] = .{ .op = m.op, .at = r.at, .height = x.n };
                    x.no += 1;
                },
                .@"else", .end, .@"catch" => {
                    const b = &x.open[x.no - 1];
                    if (m.op == .end and x.no == 1) {
                        var n = k.results.len;
                        while (n > 0) {
                            n -= 1;
                            try x.pop(k.results[n]);
                        }
                    }
                    if (x.n != b.height) return error.BadTypes;
                    k.far[b.at] = @intCast(r.at);
                    if (m.op == .@"else") {
                        if (b.op != .@"if") return error.BadCode;
                        b.* = .{ .op = .@"else", .at = r.at, .height = b.height };
                    } else if (m.op == .@"catch") {
                        if (b.op != .@"try" or m.aux != 0) return error.BadCode;
                        b.* = .{ .op = .@"catch", .at = r.at, .height = b.height };
                        try x.push(word);
                    } else {
                        // Nothing else needs a try without a handler.
                        if (b.op == .@"try") return error.BadCode;
                        x.no -= 1;
                    }
                },
                .br, .br_if => {
                    if (m.op == .br_if) try x.pop(.i32);
                    // Never to the function's own end: there are results to give.
                    if (m.aux + 1 >= x.no) return error.BadCode;
                    if (m.op == .br) x.die();
                },
                .br_table => {
                    try x.pop(.i32);
                    const n = try r.unsigned();
                    for (0..n + 1) |_| if (try r.unsigned() + 1 >= x.no) return error.BadCode;
                    x.die();
                },
                .@"return" => {
                    var n = k.results.len;
                    while (n > 0) {
                        n -= 1;
                        try x.pop(k.results[n]);
                    }
                    x.die();
                },
                .call => {
                    var n = k.callee.args.len;
                    while (n > 0) {
                        n -= 1;
                        try x.pop(wasm.valOf(k.callee.args[n]).?);
                    }
                    try x.push(.i64);
                    if (k.callee.two) try x.push(.i64);
                },
                .drop => _ = try x.any(),
                .select => {
                    try x.pop(.i32);
                    const b = try x.any();
                    const a = try x.any();
                    if (a != null and b != null and a.? != b.?) return error.BadTypes;
                    try x.push(a orelse b);
                },
                .local_get, .local_set, .local_tee => {
                    if (m.aux >= k.code.nl) return error.BadCode;
                    const v = k.code.locals[m.aux];
                    if (m.op != .local_get) try x.pop(v);
                    if (m.op != .local_set) try x.push(v);
                },
                .global_get => try x.push(word),
                .global_set => try x.pop(word),
                else => {
                    const g = as.sigOf(m.op, word) orelse return error.BadCode;
                    var n: usize = 3;
                    while (n > 0) {
                        n -= 1;
                        if (g.in[n]) |v| try x.pop(v);
                    }
                    if (g.out) |v| try x.push(v);
                },
            }
        }
        if (r.at != k.code.w.n) return error.BadCode;
    }

    const Mem = struct { ty: Ty, signed: bool = false, wide: bool = false };
    fn memOf(op: as.Op) ?Mem {
        return switch (op) {
            .i32_load, .i32_store, .i32_atomic_load, .i32_atomic_store, .i32_atomic_rmw_add, .i32_atomic_rmw_xchg, .i32_atomic_rmw_cmpxchg => .{ .ty = .i32 },
            .i64_load, .i64_store, .i64_atomic_load, .i64_atomic_store, .i64_atomic_rmw_add, .i64_atomic_rmw_xchg, .i64_atomic_rmw_cmpxchg => .{ .ty = .i64 },
            .f32_load, .f32_store => .{ .ty = .f32 },
            .f64_load, .f64_store => .{ .ty = .f64 },
            .v128_load, .v128_store => .{ .ty = .v2i64 },
            .i32_load8_s => .{ .ty = .i8, .signed = true },
            .i32_load16_s => .{ .ty = .i16, .signed = true },
            .i64_load8_s => .{ .ty = .i8, .signed = true, .wide = true },
            .i64_load16_s => .{ .ty = .i16, .signed = true, .wide = true },
            .i64_load32_s => .{ .ty = .i32, .signed = true, .wide = true },
            .i32_load8_u, .i64_load8_u, .i32_store8, .i64_store8, .i32_atomic_load8_u, .i64_atomic_load8_u, .i32_atomic_store8, .i64_atomic_store8, .i32_atomic_rmw8_add_u, .i32_atomic_rmw8_xchg_u, .i32_atomic_rmw8_cmpxchg_u => .{ .ty = .i8 },
            .i32_load16_u, .i64_load16_u, .i32_store16, .i64_store16, .i32_atomic_load16_u, .i64_atomic_load16_u, .i32_atomic_store16, .i64_atomic_store16, .i32_atomic_rmw16_add_u, .i32_atomic_rmw16_xchg_u, .i32_atomic_rmw16_cmpxchg_u => .{ .ty = .i16 },
            .i64_load32_u, .i64_store32, .i64_atomic_load32_u, .i64_atomic_store32 => .{ .ty = .i32 },
            else => null,
        };
    }

    fn run(k: *Machine, in: []const t.Val, trace: *u64, budget: u32) Failure!t.Val {
        const small = k.code.ptr == .i32;
        for (k.locals, 0..) |*l, i| l.* = if (i < in.len) in[i] else t.zero;
        var sp: i64 = top;
        var n: usize = 0;
        var nl: usize = 0;
        var left = budget;
        const st = k.stack;
        var r: Reader = .{ .b = k.code.w.b[0..k.code.w.n] };
        while (true) {
            if (left == 0) return error.TooLong;
            left -= 1;
            const m = try r.next();
            const num = @backingInt(m.op);
            var go: ?u64 = null;
            switch (m.op) {
                .@"unreachable" => return error.Trap,
                .block => {
                    k.labels[nl] = .{ .to = k.far[r.at], .height = n, .loop = false };
                    nl += 1;
                },
                .loop => {
                    k.labels[nl] = .{ .to = r.at, .height = n, .loop = true };
                    nl += 1;
                },
                .@"if" => {
                    n -= 1;
                    // Behind the else, or behind the end.
                    const far = k.far[r.at];
                    const has_else = k.code.w.b[far - 1] == @backingInt(as.Op.@"else");
                    const end = if (has_else) k.far[far] else far;
                    const yes = @as(u32, @truncate(st[n][0])) != 0;
                    if (!yes) r.at = far;
                    if (yes or has_else) {
                        k.labels[nl] = .{ .to = end, .height = n, .loop = false };
                        nl += 1;
                    }
                },
                .@"try" => {
                    const handler = k.far[r.at];
                    k.labels[nl] = .{ .to = k.far[handler], .height = n, .loop = false, .handler = handler };
                    nl += 1;
                },
                .@"else", .@"catch" => {
                    // The first part is over.
                    r.at = k.far[r.at];
                    nl -= 1;
                },
                .end => {
                    if (nl == 0) {
                        if (n != k.results.len) return error.BadStack;
                        if (sp != top) return error.BadReturn;
                        return if (n == 0) t.zero else st[0];
                    }
                    nl -= 1;
                },
                .br => go = m.aux,
                .br_if => {
                    n -= 1;
                    if (@as(u32, @truncate(st[n][0])) != 0) go = m.aux;
                },
                .br_table => {
                    n -= 1;
                    const x: u32 = @truncate(st[n][0]);
                    const count = try r.unsigned();
                    for (0..count + 1) |i| {
                        const l = try r.unsigned();
                        if (i == @min(x, count)) go = l;
                    }
                },
                .@"return" => {
                    if (sp != top) return error.BadReturn;
                    return if (k.results.len == 0) t.zero else st[n - k.results.len];
                },
                .call => {
                    var sum: u64 = m.aux;
                    const list = k.callee.args;
                    n -= list.len;
                    for (list, st[n..][0..list.len]) |ty, x| sum = t.mix(sum, t.mask(x, ty)[0], small and ty.size() == 8);
                    const y = t.callee(k.m, trace, sum);
                    if (k.callee.throws and y & 1 != 0) {
                        // The callee leaves its frame behind.
                        sp -= 64;
                        while (nl > 0 and k.labels[nl - 1].handler == 0) nl -= 1;
                        if (nl == 0) return error.Trap;
                        const l = &k.labels[nl - 1];
                        r.at = l.handler;
                        l.handler = 0;
                        n = l.height;
                        st[n] = .{ y, 0, 0, 0 };
                        n += 1;
                        continue;
                    }
                    st[n] = .{ y, 0, 0, 0 };
                    n += 1;
                    if (k.callee.two) {
                        st[n] = .{ ~y, 0, 0, 0 };
                        n += 1;
                    }
                },
                .drop => n -= 1,
                .select => {
                    n -= 2;
                    if (@as(u32, @truncate(st[n + 1][0])) == 0) st[n - 1] = st[n];
                },
                .local_get => {
                    st[n] = k.locals[m.aux];
                    n += 1;
                },
                .local_set => {
                    n -= 1;
                    k.locals[m.aux] = st[n];
                },
                .local_tee => k.locals[m.aux] = st[n - 1],
                .global_get => {
                    st[n] = .{ @bitCast(sp), 0, 0, 0 };
                    n += 1;
                },
                .global_set => {
                    n -= 1;
                    sp = @bitCast(st[n][0]);
                },
                .i32_const, .i64_const, .f32_const, .f64_const => {
                    st[n] = t.mask(.{ @bitCast(m.imm), 0, 0, 0 }, if (m.op == .i32_const) .i32 else .i64);
                    n += 1;
                },
                .v128_const => {
                    st[n] = .{ @bitCast(m.imm), @bitCast(m.high), 0, 0 };
                    n += 1;
                },
                .memory_copy, .memory_fill => {
                    n -= 3;
                    const len = st[n + 2][0];
                    if (len > t.mem_size) return error.BadAddress;
                    const to = try k.m.at(@bitCast(st[n][0]), @intCast(len));
                    if (m.op == .memory_fill) @memset(to, @truncate(st[n + 1][0])) else @memmove(to, try k.m.at(@bitCast(st[n + 1][0]), @intCast(len)));
                },
                .atomic_fence => {},
                else => if (memOf(m.op)) |a| {
                    const g = as.sigOf(m.op, if (small) .i32 else .i64).?;
                    const ins: usize = if (g.in[2] != null) 3 else if (g.in[1] != null) 2 else 1;
                    n -= ins;
                    const addr: i64 = @as(i64, @bitCast(st[n][0])) + m.imm;
                    // An access in one step has to be aligned.
                    if (num >= 0x200 and num < 0x300 and @mod(addr, a.ty.size()) != 0) return error.BadAddress;
                    if ((@as(u32, 1) << @intCast(m.aux)) != a.ty.size()) return error.BadCode;
                    const x = st[n + 1];
                    const y = st[n + 2];
                    if (g.out == null) {
                        try k.m.store(addr, a.ty, x);
                    } else {
                        const old = try k.m.load(addr, a.ty);
                        switch (m.op) {
                            .i32_atomic_rmw_add, .i64_atomic_rmw_add, .i32_atomic_rmw8_add_u, .i32_atomic_rmw16_add_u => try k.m.store(addr, a.ty, .{ old[0] +% x[0], 0, 0, 0 }),
                            .i32_atomic_rmw_xchg, .i64_atomic_rmw_xchg, .i32_atomic_rmw8_xchg_u, .i32_atomic_rmw16_xchg_u => try k.m.store(addr, a.ty, x),
                            // The whole i32 is compared, not only its lower bits.
                            .i32_atomic_rmw_cmpxchg, .i64_atomic_rmw_cmpxchg, .i32_atomic_rmw8_cmpxchg_u, .i32_atomic_rmw16_cmpxchg_u => if (old[0] == x[0]) try k.m.store(addr, a.ty, y),
                            else => {},
                        }
                        st[n] = old;
                        if (a.signed) st[n] = t.mask(.{ @bitCast(ir.signExtend(@bitCast(old[0]), a.ty.bits())), 0, 0, 0 }, if (a.wide) .i64 else .i32);
                        n += 1;
                    }
                } else {
                    const g = as.sigOf(m.op, .i32) orelse return error.Unsupported;
                    const ins: usize = if (g.in[2] != null) 3 else if (g.in[1] != null) 2 else 1;
                    n -= ins;
                    st[n] = try compute(m, st[n], if (ins > 1) st[n + 1] else t.zero, if (ins > 2) st[n + 2] else t.zero);
                    n += 1;
                },
            }
            if (go) |d| {
                nl -= @intCast(d);
                const l = k.labels[nl - 1];
                r.at = l.to;
                if (l.height != n) return error.BadStack;
                if (!l.loop) nl -= 1;
            }
            if (n + 8 > st.len or nl + 1 >= k.labels.len) return error.BadStack;
        }
    }
};

fn truth(x: bool) t.Val {
    return .{ @intFromBool(x), 0, 0, 0 };
}
fn shifted(op: ir.Op, ty: Ty, a: t.Val, by: u64) Failure!t.Val {
    var c = t.zero;
    for (0..ty.lanes()) |k| t.put(&c, ty.elem(), @intCast(k), by & (ty.elem().bits() - 1));
    return t.alu(op, ty, a, c, t.zero);
}
fn round(comptime F: type, k: u32, x: F) ?F {
    if (k > 2) return null;
    const y: F = if (k == 0) @ceil(x) else if (k == 1) @floor(x) else @trunc(x);
    return y;
}

/// Everything that only looks at its operands.
fn compute(m: as.M, a: t.Val, b: t.Val, c: t.Val) Failure!t.Val {
    const n = @backingInt(m.op);
    const ints = [_]ir.Cc{ .eq, .ne, .slt, .ult, .sgt, .ugt, .sle, .ule, .sge, .uge };
    const floats = [_]ir.Cc{ .eq, .ne, .ult, .ugt, .ule, .uge };
    const arith = [_]ir.Op{ .add, .sub, .mul, .sdiv, .udiv, .srem, .urem, .@"and", .@"or", .xor, .shl, .sar, .shr };
    if (n >= 0x46 and n <= 0x4f) return truth(ints[n - 0x46].eval(@bitCast(a[0]), @bitCast(b[0]), 32));
    if (n >= 0x51 and n <= 0x5a) return truth(ints[n - 0x51].eval(@bitCast(a[0]), @bitCast(b[0]), 64));
    if (n >= 0x5b and n <= 0x60) return truth(t.fcompare(floats[n - 0x5b], t.toF(.f32, a[0]), t.toF(.f32, b[0])));
    if (n >= 0x61 and n <= 0x66) return truth(t.fcompare(floats[n - 0x61], t.toF(.f64, a[0]), t.toF(.f64, b[0])));
    if ((n >= 0x6a and n <= 0x78) or (n >= 0x7c and n <= 0x8a)) {
        const wide = n >= 0x7c;
        const ty: Ty = if (wide) .i64 else .i32;
        const k = if (wide) n - 0x7c else n - 0x6a;
        if (k >= arith.len) {
            const by = b[0] & (ty.bits() - 1);
            const left = if (k == arith.len) by else (ty.bits() - by) & (ty.bits() - 1);
            const x = try shifted(.shl, ty, a, left);
            if (left == 0) return x;
            return .{ x[0] | (try shifted(.shr, ty, a, ty.bits() - left))[0], 0, 0, 0 };
        }
        // The one remainder that does not trap.
        if (arith[k] == .srem and ir.signExtend(@bitCast(b[0]), ty.bits()) == -1) return t.zero;
        return t.alu(arith[k], ty, a, b, c);
    }
    if ((n >= 0x8b and n <= 0x98) or (n >= 0x99 and n <= 0xa6)) {
        const double = n >= 0x99;
        const ty: Ty = if (double) .f64 else .f32;
        const k = if (double) n - 0x99 else n - 0x8b;
        const ops = [_]ir.Op{ .fabs, .fneg, .nop, .nop, .nop, .nop, .fsqrt, .fadd, .fsub, .fmul, .fdiv, .nop, .nop, .nop };
        if (ops[k] != .nop) return t.alu(ops[k], ty, a, b, c);
        if (k > 4) return error.Unsupported;
        const x = t.toF(ty, a[0]);
        return .{ t.fromF(ty, round(f64, k - 2, x) orelse return error.Unsupported), 0, 0, 0 };
    }
    const one = struct {
        fn f(x: u64) t.Val {
            return .{ x, 0, 0, 0 };
        }
    }.f;
    const sign = struct {
        fn f(x: t.Val, from: Ty, to: Ty) t.Val {
            return t.mask(.{ @bitCast(ir.signExtend(@bitCast(x[0]), from.bits())), 0, 0, 0 }, to);
        }
    }.f;
    const trap = struct {
        fn f(ty: Ty, x: f64) Failure!t.Val {
            const lim: f64 = if (ty == .i64) 0x1p63 else 0x1p31;
            if (!(x >= -lim and x < lim)) return error.Trap;
            return t.mask(.{ t.toInt(ty, x, true), 0, 0, 0 }, ty);
        }
    }.f;
    return switch (m.op) {
        .i32_eqz => truth(@as(u32, @truncate(a[0])) == 0),
        .i64_eqz => truth(a[0] == 0),
        .i32_clz => t.alu(.clz, .i32, a, b, c),
        .i32_ctz => t.alu(.ctz, .i32, a, b, c),
        .i32_popcnt => t.alu(.popcnt, .i32, a, b, c),
        .i64_clz => t.alu(.clz, .i64, a, b, c),
        .i64_ctz => t.alu(.ctz, .i64, a, b, c),
        .i64_popcnt => t.alu(.popcnt, .i64, a, b, c),
        .i32_wrap_i64 => t.mask(a, .i32),
        .i64_extend_i32_u => t.mask(a, .i32),
        .i64_extend_i32_s, .i64_extend32_s => sign(a, .i32, .i64),
        .i32_extend8_s => sign(a, .i8, .i32),
        .i32_extend16_s => sign(a, .i16, .i32),
        .i64_extend8_s => sign(a, .i8, .i64),
        .i64_extend16_s => sign(a, .i16, .i64),
        .i32_reinterpret_f32, .f32_reinterpret_i32, .i64_reinterpret_f64, .f64_reinterpret_i64 => a,
        .f64_promote_f32 => one(t.fromF(.f64, t.toF(.f32, a[0]))),
        .f32_demote_f64 => one(t.fromF(.f32, t.toF(.f64, a[0]))),
        .f32_convert_i32_s => one(@as(u32, @bitCast(@as(f32, @floatFromInt(@as(i32, @bitCast(@as(u32, @truncate(a[0]))))))))),
        .f32_convert_i64_s => one(@as(u32, @bitCast(@as(f32, @floatFromInt(@as(i64, @bitCast(a[0]))))))),
        .f64_convert_i32_s => one(@bitCast(@as(f64, @floatFromInt(@as(i32, @bitCast(@as(u32, @truncate(a[0])))))))),
        .f64_convert_i64_s => one(@bitCast(@as(f64, @floatFromInt(@as(i64, @bitCast(a[0])))))),
        .i32_trunc_f32_s => trap(.i32, t.toF(.f32, a[0])),
        .i32_trunc_f64_s => trap(.i32, t.toF(.f64, a[0])),
        .i64_trunc_f32_s => trap(.i64, t.toF(.f32, a[0])),
        .i64_trunc_f64_s => trap(.i64, t.toF(.f64, a[0])),
        .i32_trunc_sat_f32_s => t.mask(one(t.toInt(.i32, t.toF(.f32, a[0]), true)), .i32),
        .i32_trunc_sat_f64_s => t.mask(one(t.toInt(.i32, t.toF(.f64, a[0]), true)), .i32),
        .i64_trunc_sat_f32_s => one(t.toInt(.i64, t.toF(.f32, a[0]), true)),
        .i64_trunc_sat_f64_s => one(t.toInt(.i64, t.toF(.f64, a[0]), true)),

        .i8x16_splat, .i16x8_splat, .i32x4_splat, .i64x2_splat, .f32x4_splat, .f64x2_splat => blk: {
            const e: Ty = switch (m.op) {
                .i8x16_splat => .i8,
                .i16x8_splat => .i16,
                .i32x4_splat, .f32x4_splat => .i32,
                else => .i64,
            };
            var r = t.zero;
            for (0..16 / e.size()) |k| t.put(&r, e, @intCast(k), a[0]);
            break :blk r;
        },
        .i8x16_extract_lane_u => one(t.lane(a, .i8, m.aux)),
        .i16x8_extract_lane_u => one(t.lane(a, .i16, m.aux)),
        .i32x4_extract_lane, .f32x4_extract_lane => one(t.lane(a, .i32, m.aux)),
        .i64x2_extract_lane, .f64x2_extract_lane => one(t.lane(a, .i64, m.aux)),
        .i8x16_eq => t.maskOf(.eq, .v16i8, a, b),
        .i8x16_gt_s => t.maskOf(.sgt, .v16i8, a, b),
        .i16x8_eq => t.maskOf(.eq, .v8i16, a, b),
        .i16x8_gt_s => t.maskOf(.sgt, .v8i16, a, b),
        .i32x4_eq => t.maskOf(.eq, .v4i32, a, b),
        .i32x4_gt_s => t.maskOf(.sgt, .v4i32, a, b),
        .i64x2_eq => t.maskOf(.eq, .v2i64, a, b),
        .i64x2_gt_s => t.maskOf(.sgt, .v2i64, a, b),
        .f32x4_eq => t.maskOf(.eq, .v4f32, a, b),
        .f32x4_lt => t.maskOf(.ult, .v4f32, a, b),
        .f32x4_le => t.maskOf(.ule, .v4f32, a, b),
        .f64x2_eq => t.maskOf(.eq, .v2f64, a, b),
        .f64x2_lt => t.maskOf(.ult, .v2f64, a, b),
        .f64x2_le => t.maskOf(.ule, .v2f64, a, b),
        .v128_not => .{ ~a[0], ~a[1], 0, 0 },
        .v128_and => t.alu(.@"and", .v2i64, a, b, c),
        .v128_or => t.alu(.@"or", .v2i64, a, b, c),
        .v128_xor => t.alu(.xor, .v2i64, a, b, c),
        .v128_bitselect => t.blend(c, a, b),
        .i8x16_shl => shifted(.shl, .v16i8, a, b[0]),
        .i8x16_shr_s => shifted(.sar, .v16i8, a, b[0]),
        .i8x16_shr_u => shifted(.shr, .v16i8, a, b[0]),
        .i16x8_shl => shifted(.shl, .v8i16, a, b[0]),
        .i16x8_shr_s => shifted(.sar, .v8i16, a, b[0]),
        .i16x8_shr_u => shifted(.shr, .v8i16, a, b[0]),
        .i32x4_shl => shifted(.shl, .v4i32, a, b[0]),
        .i32x4_shr_s => shifted(.sar, .v4i32, a, b[0]),
        .i32x4_shr_u => shifted(.shr, .v4i32, a, b[0]),
        .i64x2_shl => shifted(.shl, .v2i64, a, b[0]),
        .i64x2_shr_s => shifted(.sar, .v2i64, a, b[0]),
        .i64x2_shr_u => shifted(.shr, .v2i64, a, b[0]),
        .i8x16_neg => t.alu(.neg, .v16i8, a, b, c),
        .i16x8_neg => t.alu(.neg, .v8i16, a, b, c),
        .i32x4_neg => t.alu(.neg, .v4i32, a, b, c),
        .i64x2_neg => t.alu(.neg, .v2i64, a, b, c),
        .i8x16_add => t.alu(.add, .v16i8, a, b, c),
        .i16x8_add => t.alu(.add, .v8i16, a, b, c),
        .i32x4_add => t.alu(.add, .v4i32, a, b, c),
        .i64x2_add => t.alu(.add, .v2i64, a, b, c),
        .i8x16_sub => t.alu(.sub, .v16i8, a, b, c),
        .i16x8_sub => t.alu(.sub, .v8i16, a, b, c),
        .i32x4_sub => t.alu(.sub, .v4i32, a, b, c),
        .i64x2_sub => t.alu(.sub, .v2i64, a, b, c),
        .i16x8_mul => t.alu(.mul, .v8i16, a, b, c),
        .i32x4_mul => t.alu(.mul, .v4i32, a, b, c),
        .i64x2_mul => t.alu(.mul, .v2i64, a, b, c),
        .i8x16_min_s => t.alu(.smin, .v16i8, a, b, c),
        .i8x16_min_u => t.alu(.umin, .v16i8, a, b, c),
        .i8x16_max_s => t.alu(.smax, .v16i8, a, b, c),
        .i8x16_max_u => t.alu(.umax, .v16i8, a, b, c),
        .i16x8_min_s => t.alu(.smin, .v8i16, a, b, c),
        .i16x8_min_u => t.alu(.umin, .v8i16, a, b, c),
        .i16x8_max_s => t.alu(.smax, .v8i16, a, b, c),
        .i16x8_max_u => t.alu(.umax, .v8i16, a, b, c),
        .i32x4_min_s => t.alu(.smin, .v4i32, a, b, c),
        .i32x4_min_u => t.alu(.umin, .v4i32, a, b, c),
        .i32x4_max_s => t.alu(.smax, .v4i32, a, b, c),
        .i32x4_max_u => t.alu(.umax, .v4i32, a, b, c),
        .f32x4_abs => t.alu(.fabs, .v4f32, a, b, c),
        .f32x4_neg => t.alu(.fneg, .v4f32, a, b, c),
        .f32x4_sqrt => t.alu(.fsqrt, .v4f32, a, b, c),
        .f32x4_add => t.alu(.fadd, .v4f32, a, b, c),
        .f32x4_sub => t.alu(.fsub, .v4f32, a, b, c),
        .f32x4_mul => t.alu(.fmul, .v4f32, a, b, c),
        .f32x4_div => t.alu(.fdiv, .v4f32, a, b, c),
        // b < a ? b : a, and a < b ? b : a
        .f32x4_pmin => t.alu(.fmin, .v4f32, b, a, c),
        .f32x4_pmax => t.alu(.fmax, .v4f32, b, a, c),
        .f64x2_abs => t.alu(.fabs, .v2f64, a, b, c),
        .f64x2_neg => t.alu(.fneg, .v2f64, a, b, c),
        .f64x2_sqrt => t.alu(.fsqrt, .v2f64, a, b, c),
        .f64x2_add => t.alu(.fadd, .v2f64, a, b, c),
        .f64x2_sub => t.alu(.fsub, .v2f64, a, b, c),
        .f64x2_mul => t.alu(.fmul, .v2f64, a, b, c),
        .f64x2_div => t.alu(.fdiv, .v2f64, a, b, c),
        .f64x2_pmin => t.alu(.fmin, .v2f64, b, a, c),
        .f64x2_pmax => t.alu(.fmax, .v2f64, b, a, c),
        else => {
            const whole = struct {
                fn f(x: t.Val) u128 {
                    return x[0] | (@as(u128, x[1]) << 64);
                }
            }.f;
            const r = try vector_sim.run(m.op, m.aux, @as(u64, @bitCast(m.imm)) | (@as(u128, @as(u64, @bitCast(m.high))) << 64), whole(a), whole(b), whole(c));
            return .{ @truncate(r), @truncate(r >> 64), 0, 0 };
        },
    };
}

/// Runs `f`, which takes an address and gives 0, with vectors, and says what is in memory then.
pub fn vectors(f: *ir.Func, s: *ir.Scratch) ![t.globals]u8 {
    const params = [1]Val{wasm.valOf(f.ptr).?};
    var code: Code = try .init(s, f, &params);
    var why: []const u8 = "";
    wasm.generate(f, s, .{ .params = &params, .simd = true, .sat_convert = true, .sign_ext = true, .bulk_memory = true, .why = &why }, &code) catch |e| {
        if (e == error.Unsupported) std.debug.print("refused: {s}\n", .{why});
        return e;
    };
    var k: Machine = try .init(s, &code, &.{.i64}, .{ .args = &.{}, .two = false });
    try k.validate(s);
    fresh(k.m);
    var trace: u64 = 1;
    const r = try k.run(&.{.{ @bitCast(base), 0, 0, 0 }}, &trace, 10_000);
    if (r[0] != 0) return error.WrongMachineCode;
    return k.m.b[0..t.globals].*;
}

fn fresh(m: *t.Mem) void {
    m.* = .{};
    for (m.b[0..t.globals], 0..) |*x, i| x.* = @truncate(i *% 37 +% 11);
    @memset(m.b[t.globals..], 0xaa);
}

fn someConfig(r: std.Random, params: []const Val) wasm.Config {
    return .{
        .params = params,
        .sign_ext = r.boolean(),
        .bulk_memory = r.boolean(),
        .atomics = r.boolean(),
        .red_zone = r.boolean(),
        .len0 = r.boolean(),
    };
}

fn check(mem: []align(16) u8, seed: u64, ptr: Ty, stats: *t.Stats, verbose: ?*std.Io.Writer) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    var s: ir.Scratch = .{ .mem = mem };
    var f: ir.Func = try .init(&s, .{ .insts = 60000, .blocks = 2000, .extra = 60000, .slots = 4000 });
    f.ptr = ptr;
    const small = ptr == .i32;
    const sat = r.boolean();
    const simd = !small and r.boolean();
    var g: t.Gen = .{ .f = &f, .r = r, .big = seed % 3 == 0, .arm = true, .scalar = !simd, .ptr = ptr };
    try g.run();
    try opt.cfg.analyze(&f, &s);
    var in: [3]t.Inputs = undefined;
    var want: [3]t.Outcome = undefined;
    for (&in, &want, 0..) |*x, *o, k| {
        x.* = .{ @bitCast(base), r.int(u32), r.int(u64), r.int(u8), @as(u32, @bitCast(@as(f32, @floatFromInt(r.int(i8))))), @bitCast(@as(f64, @floatFromInt(r.int(i16))) / 3), r.int(u64), r.int(u32) };
        if (k == 1) x[1] = 3;
        o.* = t.interpret(&f, &s, x.*, 400_000, sat) catch |e| switch (e) {
            error.TooLong, error.Trap => {
                stats.skipped += 1;
                return;
            },
            else => return e,
        };
    }
    try opt.optimize(&f, &s, .{ .bytes = if (simd) 16 else 0, .mul32 = true, .small = true, .tables = true, .masks = true, .cmp64 = true });
    if (verbose) |w| {
        try w.writeAll("== optimized\n");
        try opt.print.write(&f, w);
        try w.flush();
    }

    const list = if (small) t.params32 else t.params;
    var params: [t.params.len]Val = undefined;
    for (list, &params) |p, *q| q.* = wasm.valOf(p.ty).?;
    var args: [t.callee_args]Ty = undefined;
    for (&args, 0..) |*a, k| a.* = if (small) t.argument32(k).ty else t.argument(k).ty;
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) switch (f.insts[v].op) {
            .param => for (list, 0..) |p, k| if (p.loc == f.insts[v].aux) {
                f.insts[v].aux = ir.Loc.gp(@intCast(k));
                break;
            },
            .call => {
                f.call(v).ret = .{ ir.Loc.gp(0), if (small) none else ir.Loc.gp(1) };
                for (0..t.callee_args) |k| f.args(v)[2 * k + 1] = ir.Loc.gp(@intCast(k));
            },
            .ret => f.rets(v)[1] = ir.Loc.gp(0),
            else => {},
        };
    }
    var why: []const u8 = "";
    var conf = someConfig(r, &params);
    conf.sat_convert = sat;
    conf.simd = simd;
    conf.why = &why;
    var code: Code = try .init(&s, &f, &params);
    wasm.generate(&f, &s, conf, &code) catch |e| {
        if (e == error.Unsupported) std.debug.print("refused: {s}\n", .{why});
        return e;
    };
    var k: Machine = try .init(&s, &code, &.{.i64}, .{ .args = &args, .two = !small });
    try k.validate(&s);
    for (in, want) |x, o| {
        fresh(k.m);
        var vals: [t.params.len]t.Val = undefined;
        for (list, x, &vals) |p, y, *v| {
            // What is above a narrow integer is garbage.
            v.* = .{ if (p.ty == .i8) (y & 0xff) | 0x7777_7700 else y, 0, 0, 0 };
        }
        var trace: u64 = 1;
        const ret = try k.run(&vals, &trace, 8_000_000);
        const got: t.Outcome = .{ .ret = ret[0], .trace = trace, .mem = k.m.b[0..t.globals].* };
        if (!std.meta.eql(got, o)) {
            if (verbose != null) std.debug.print("want {x} {x} got {x} {x} mem {}\n", .{ o.ret, o.trace, got.ret, got.trace, std.mem.eql(u8, &o.mem, &got.mem) });
            return error.WrongMachineCode;
        }
    }
    stats.ran += 1;
}

var test_mem: [96 << 20]u8 align(16) = undefined;

fn many(ptr: Ty) !void {
    var st: t.Stats = .{};
    for (0..300) |seed| check(&test_mem, seed, ptr, &st, null) catch |e| {
        std.debug.print("seed {d}: {s}\n", .{ seed, @errorName(e) });
        return e;
    };
    try std.testing.expect(st.ran > 150);
}
test "random functions do the same on wasm32" {
    try many(.i32);
}
test "random functions do the same on wasm64" {
    try many(.i64);
}

/// Blocks that go anywhere: a number is mixed in each of them and says where to go on; a counter
/// ends it all.
fn graph(f: *ir.Func, r: std.Random) ir.Error!void {
    const n = 2 + r.uintLessThan(u32, 14);
    for (0..n + 2) |_| _ = try f.newBlock();
    const out = n + 1;
    const x = try f.newSlot(8, 3);
    const left = try f.newSlot(8, 3);
    const y = try f.newSlot(8, 3);
    const at = struct {
        fn slot(g: *ir.Func, b: B, q: u32) ir.Error!V {
            return g.append(b, .{ .op = .slot, .ty = g.ptr, .aux = q });
        }
        fn get(g: *ir.Func, b: B, q: u32) ir.Error!V {
            return g.append(b, .{ .op = .load, .ty = .i64, .a = try slot(g, b, q) });
        }
        fn set(g: *ir.Func, b: B, q: u32, v: V) ir.Error!void {
            _ = try g.append(b, .{ .op = .store, .ty = .i64, .a = try slot(g, b, q), .c = v });
        }
    };
    try at.set(f, 0, x, try f.append(0, .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(0) }));
    try at.set(f, 0, left, try f.append(0, .{ .op = .iconst, .ty = .i64, .imm = 200 }));
    try at.set(f, 0, y, try f.append(0, .{ .op = .iconst, .ty = .i64, .imm = 1 }));
    _ = try f.append(0, .{ .op = .br });
    f.blocks[0].succ = .{ 1, none };
    for (1..n + 1) |k| {
        const b: B = @intCast(k);
        var v = try at.get(f, b, x);
        v = try f.append(b, .{ .op = .mul, .ty = .i64, .a = v, .imm = 0x5851f42d4c957f2d });
        v = try f.append(b, .{ .op = .add, .ty = .i64, .a = v, .imm = @intCast(2 * k + 1) });
        try at.set(f, b, x, v);
        if (r.boolean()) {
            const w = try f.append(b, .{ .op = .xor, .ty = .i64, .a = try at.get(f, b, y), .b = v });
            try at.set(f, b, y, try f.append(b, .{ .op = .mul, .ty = .i64, .a = w, .imm = 0x100000001b3 }));
        }
        const c = try f.append(b, .{ .op = .add, .ty = .i64, .a = try at.get(f, b, left), .imm = -1 });
        try at.set(f, b, left, c);
        // The counter is looked at here.
        const go = try f.newBlock();
        const more = try f.append(b, .{ .op = .icmp, .ty = .i64, .cc = .ne, .a = c });
        _ = try f.append(b, .{ .op = .cbr, .a = more });
        f.blocks[b].succ = .{ go, out };
        const bits = try f.append(go, .{ .op = .shr, .ty = .i64, .a = v, .imm = 40 });
        const any = struct {
            fn block(q: std.Random, m: u32) B {
                return 1 + q.uintLessThan(u32, m);
            }
        }.block;
        switch (r.uintLessThan(u32, 4)) {
            0 => {
                _ = try f.append(go, .{ .op = .br });
                f.blocks[go].succ = .{ any(r, n), none };
            },
            1 => {
                const e = try f.newExtra(2 + 3 + 6);
                f.extra[e..][0..11].* = .{ 3, 6, any(r, n), any(r, n), any(r, n), 0, 1, 2, 2, 1, 1 };
                const i = try f.append(go, .{ .op = .@"and", .ty = .i64, .a = bits, .imm = 7 });
                _ = try f.append(go, .{ .op = .table, .ty = .i64, .a = i, .aux = e });
            },
            else => {
                const i = try f.append(go, .{ .op = .@"and", .ty = .i64, .a = bits, .imm = 1 });
                const d = try f.append(go, .{ .op = .icmp, .ty = .i64, .cc = .ne, .a = i });
                _ = try f.append(go, .{ .op = .cbr, .a = d });
                f.blocks[go].succ = .{ any(r, n), any(r, n) };
            },
        }
    }
    const e = try f.newExtra(3);
    f.extra[e..][0..3].* = .{ 1, try f.append(out, .{ .op = .add, .ty = .i64, .a = try at.get(f, out, x), .b = try at.get(f, out, y) }), ir.Loc.gp(0) };
    _ = try f.append(out, .{ .op = .ret, .aux = e });
}

test "graphs of any shape" {
    for (0..1500) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed);
        const r = prng.random();
        var s: ir.Scratch = .{ .mem = &test_mem };
        var f: ir.Func = try .init(&s, .{ .insts = 60000, .blocks = 3000, .extra = 60000, .slots = 400 });
        f.ptr = if (r.boolean()) .i32 else .i64;
        try graph(&f, r);
        try opt.cfg.analyze(&f, &s);
        // `interpret` knows a parameter by its place in testing.sig's list.
        const list = if (f.ptr == .i32) t.params32 else t.params;
        const p = f.blocks[0].first;
        f.insts[p].aux = list[2].loc;
        var in: [3]u64 = undefined;
        var want: [3]u64 = undefined;
        for (&in, &want) |*x, *w| {
            x.* = r.int(u64);
            w.* = (try t.interpret(&f, &s, .{ 0, 0, x.*, 0, 0, 0, 0, 0 }, 100_000, true)).ret;
        }
        if (r.uintLessThan(u32, 4) != 0) try opt.optimize(&f, &s, .{ .tables = true });
        for (f.rpo[0..f.nr]) |b| {
            var v = f.blocks[b].first;
            while (v != none) : (v = f.insts[v].next) if (f.insts[v].op == .param) {
                f.insts[v].aux = ir.Loc.gp(0);
            };
        }
        const conf = someConfig(r, &.{.i64});
        var code: Code = try .init(&s, &f, &.{.i64});
        errdefer std.debug.print("seed {d}\n", .{seed});
        try wasm.generate(&f, &s, conf, &code);
        var k: Machine = try .init(&s, &code, &.{.i64}, .{ .args = &.{}, .two = false });
        try k.validate(&s);
        for (in, want) |x, w| {
            fresh(k.m);
            var trace: u64 = 1;
            try std.testing.expectEqual(w, (try k.run(&.{.{ x, 0, 0, 0 }}, &trace, 1_000_000))[0]);
        }
    }
}

/// A function of two numbers that does `op`.
fn single(s: *ir.Scratch, f: *ir.Func, ty: Ty, op: ir.Op, imm: ?i64) ir.Error!void {
    const b = try f.newBlock();
    var i: ir.Inst = .{ .op = op, .ty = ty, .a = try f.append(b, .{ .op = .param, .ty = ty, .aux = ir.Loc.gp(0) }) };
    const y = try f.append(b, .{ .op = .param, .ty = ty, .aux = ir.Loc.gp(1) });
    switch (op) {
        .bswap, .popcnt, .clz, .ctz, .neg, .not => {},
        else => if (imm) |k| {
            i.imm = k;
        } else {
            i.b = y;
        },
    }
    var v = try f.append(b, i);
    // Bits above a narrow result are nobody's business.
    if (ty.size() < 4) v = try f.append(b, .{ .op = .zext, .ty = .i32, .from = ty, .a = v });
    const n = try f.newExtra(3);
    f.extra[n..][0..3].* = .{ 1, v, ir.Loc.gp(0) };
    _ = try f.append(b, .{ .op = .ret, .aux = n });
    try opt.cfg.analyze(f, s);
}

test "every integer operation" {
    var prng: std.Random.DefaultPrng = .init(7);
    const r = prng.random();
    const ops = [_]ir.Op{ .add, .sub, .mul, .@"and", .@"or", .xor, .shl, .shr, .sar, .mulhu, .mulhs, .udiv, .sdiv, .urem, .srem, .neg, .not, .clz, .ctz, .popcnt, .bswap };
    const edge = [_]u64{ 0, 1, 2, 7, 0x7f, 0x80, 0x7fff_ffff, 0x8000_0000, 0xffff_ffff, 0x7fff_ffff_ffff_ffff, 0x8000_0000_0000_0000, ~@as(u64, 0) };
    for (0..4000) |turn| {
        var s: ir.Scratch = .{ .mem = &test_mem };
        const op = ops[turn % ops.len];
        const ty: Ty = switch (r.uintLessThan(u32, 4)) {
            0 => .i8,
            1 => .i16,
            2 => .i32,
            else => .i64,
        };
        if (ty.size() < 4 and (op == .mulhu or op == .mulhs or op == .bswap)) continue;
        const imm: ?i64 = if (r.boolean()) null else switch (op) {
            .shl, .shr, .sar => r.intRangeLessThan(i64, 0, ty.bits()),
            else => ir.signExtend(@bitCast(if (r.boolean()) edge[r.uintLessThan(usize, edge.len)] else r.int(u64)), ty.bits()),
        };
        var f: ir.Func = try .init(&s, .{ .insts = 400, .blocks = 20, .extra = 100, .slots = 40 });
        try single(&s, &f, ty, op, imm);
        const val = wasm.valOf(ty).?;
        const params = [2]Val{ val, val };
        var code: Code = try .init(&s, &f, &params);
        try wasm.generate(&f, &s, someConfig(r, &params), &code);
        var k: Machine = try .init(&s, &code, &.{val}, .{ .args = &.{}, .two = false });
        try k.validate(&s);
        for (0..20) |_| {
            const x = if (r.boolean()) edge[r.uintLessThan(usize, edge.len)] else r.int(u64);
            var y = if (r.boolean()) edge[r.uintLessThan(usize, edge.len)] else r.int(u64);
            if (op == .shl or op == .shr or op == .sar) y &= ty.bits() - 1;
            const second = if (imm) |q| @as(u64, @bitCast(q)) else y;
            const w = t.mask(.{ t.laneOp(op, ty, t.mask(.{ x, 0, 0, 0 }, ty)[0], t.mask(.{ second, 0, 0, 0 }, ty)[0], 0) catch |e| {
                if (e == error.Trap) continue;
                return e;
            }, 0, 0, 0 }, ty)[0];
            fresh(k.m);
            var trace: u64 = 1;
            const word: Ty = if (ty == .i64) .i64 else .i32;
            const got = (try k.run(&.{ t.mask(.{ x, 0, 0, 0 }, word), t.mask(.{ y, 0, 0, 0 }, word) }, &trace, 1000))[0];
            if (got != w) {
                std.debug.print("{s}.{s} {x} {x} ({any}): want {x} got {x}\n", .{ @tagName(op), @tagName(ty), x, y, imm, w, got });
                return error.WrongMachineCode;
            }
        }
    }
}

test "copies and fills of memory" {
    var prng: std.Random.DefaultPrng = .init(3);
    const r = prng.random();
    for (0..600) |turn| {
        var s: ir.Scratch = .{ .mem = &test_mem };
        var f: ir.Func = try .init(&s, .{ .insts = 400, .blocks = 20, .extra = 100, .slots = 40 });
        f.ptr = if (r.boolean()) .i32 else .i64;
        const op = ([_]ir.Op{ .memcpy, .memmove, .memset })[turn % 3];
        const len = r.uintLessThan(u32, 70);
        const fixed = r.boolean();
        const byte = r.int(u8);
        const b = try f.newBlock();
        var p: [3]V = undefined;
        for (&p, 0..) |*x, k| x.* = try f.append(b, .{ .op = .param, .ty = f.ptr, .aux = ir.Loc.gp(@intCast(k)) });
        var second = p[1];
        if (op == .memset) second = if (r.boolean()) try f.append(b, .{ .op = .iconst, .ty = .i8, .imm = ir.signExtend(byte, 8) }) else try f.append(b, .{ .op = .trunc, .ty = .i8, .from = f.ptr, .a = p[1] });
        _ = try f.append(b, .{ .op = op, .ty = .void, .a = p[0], .b = second, .c = if (fixed) none else p[2], .imm = if (fixed) len else 0 });
        const e = try f.newExtra(1);
        f.extra[e] = 0;
        _ = try f.append(b, .{ .op = .ret, .aux = e });
        try opt.cfg.analyze(&f, &s);
        const word = wasm.valOf(f.ptr).?;
        const params: [3]Val = @splat(word);
        var conf = someConfig(r, &params);
        conf.bulk_memory = true;
        conf.simd = r.boolean();
        var code: Code = try .init(&s, &f, &params);
        try wasm.generate(&f, &s, conf, &code);
        var k: Machine = try .init(&s, &code, &.{}, .{ .args = &.{}, .two = false });
        try k.validate(&s);
        fresh(k.m);
        const to = r.uintLessThan(u32, 100);
        // Only what a memmove does may overlap.
        const from = if (op == .memcpy) 170 + r.uintLessThan(u32, 80) else r.uintLessThan(u32, 180);
        var want = k.m.b;
        if (op == .memset) @memset(want[to..][0..len], byte) else @memmove(want[to..][0..len], k.m.b[from..][0..len]);
        const give = if (op == .memset) @as(u64, byte) | 0x5500 else @as(u64, @intCast(base)) + from;
        var trace: u64 = 1;
        _ = try k.run(&.{ .{ @as(u64, @intCast(base)) + to, 0, 0, 0 }, .{ give, 0, 0, 0 }, .{ len, 0, 0, 0 } }, &trace, 1000);
        try std.testing.expectEqualSlices(u8, &want, &k.m.b);
    }
}

test "a loop needs no local that it can do without" {
    // while (n != 0) { sum += n; n -= 1; }
    var s: ir.Scratch = .{ .mem = &test_mem };
    var f: ir.Func = try .init(&s, .{ .insts = 400, .blocks = 20, .extra = 100, .slots = 40 });
    const entry = try f.newBlock();
    const loop = try f.newBlock();
    const end = try f.newBlock();
    const n = try f.append(entry, .{ .op = .param, .ty = .i32, .aux = ir.Loc.gp(0) });
    const zero = try f.append(entry, .{ .op = .iconst, .ty = .i32 });
    _ = try f.append(entry, .{ .op = .br });
    f.blocks[entry].succ = .{ loop, none };
    f.blocks[loop].succ = .{ loop, end };
    try opt.cfg.analyze(&f, &s);
    const first: usize = if (f.preds(loop)[0] == entry) 0 else 1;
    const i = try f.append(loop, .{ .op = .phi, .ty = .i32, .aux = try f.newExtra(2) });
    const sum = try f.append(loop, .{ .op = .phi, .ty = .i32, .aux = try f.newExtra(2) });
    const sum1 = try f.append(loop, .{ .op = .add, .ty = .i32, .a = sum, .b = i });
    const j = try f.append(loop, .{ .op = .add, .ty = .i32, .a = i, .imm = -1 });
    f.inputs(i)[first] = n;
    f.inputs(i)[1 - first] = j;
    f.inputs(sum)[first] = zero;
    f.inputs(sum)[1 - first] = sum1;
    _ = try f.append(loop, .{ .op = .cbr, .a = try f.append(loop, .{ .op = .icmp, .ty = .i32, .cc = .ne, .a = j }) });
    const e = try f.newExtra(3);
    f.extra[e..][0..3].* = .{ 1, sum1, ir.Loc.gp(0) };
    _ = try f.append(end, .{ .op = .ret, .aux = e });
    try opt.cfg.analyze(&f, &s);
    var code: Code = try .init(&s, &f, &.{.i32});
    try wasm.generate(&f, &s, .{ .params = &.{.i32} }, &code);
    var k: Machine = try .init(&s, &code, &.{.i32}, .{ .args = &.{}, .two = false });
    try k.validate(&s);
    // The parameter's and the sum's.
    try std.testing.expectEqual(@as(usize, 2), code.nl);
    try std.testing.expectEqualSlices(u8, &.{
        0x41, 0x00, 0x21, 0x01, // i32.const 0; local.set 1
        0x03, 0x40, // loop
        0x20, 0x01, 0x20, 0x00, 0x6a, 0x21, 0x01, // local.get 1; local.get 0; i32.add; local.set 1
        0x20, 0x00, 0x41, 0x7f, 0x6a, 0x22, 0x00, // local.get 0; i32.const -1; i32.add; local.tee 0
        0x0d, 0x00, // br_if 0
        0x0b, // end
        0x20, 0x01, 0x0b, // local.get 1; end
    }, code.w.b[0..code.w.n]);
    fresh(k.m);
    var trace: u64 = 1;
    try std.testing.expectEqual(@as(u64, 5050), (try k.run(&.{.{ 100, 0, 0, 0 }}, &trace, 10_000))[0]);
}

test "what cannot be done is refused by name" {
    var s: ir.Scratch = .{ .mem = &test_mem };
    var f: ir.Func = try .init(&s, .{ .insts = 400, .blocks = 20, .extra = 100, .slots = 40 });
    const b = try f.newBlock();
    const x = try f.append(b, .{ .op = .param, .ty = .f64, .aux = ir.Loc.gp(0) });
    const y = try f.append(b, .{ .op = .fma, .ty = .f64, .a = x, .b = x, .c = x });
    const n = try f.newExtra(3);
    f.extra[n..][0..3].* = .{ 1, y, ir.Loc.gp(0) };
    _ = try f.append(b, .{ .op = .ret, .aux = n });
    try opt.cfg.analyze(&f, &s);
    var why: []const u8 = "";
    var code: Code = try .init(&s, &f, &.{.f64});
    try std.testing.expectError(error.Unsupported, wasm.generate(&f, &s, .{ .params = &.{.f64}, .why = &why }, &code));
    try std.testing.expect(std.mem.indexOf(u8, why, "one step") != null);
}

/// Calls that may throw, in a loop: what they give and what they throw go into one number, and some
/// landing pads call as well. `want` does the same without WebAssembly.
fn landing(f: *ir.Func, slots: bool) ir.Error!void {
    const pad_symbol = 9;
    for (0..7) |_| _ = try f.newBlock();
    const S = struct {
        fn call(g: *ir.Func, b: B, sym: u32, arg: V) ir.Error!V {
            const n: u32 = @intFromBool(arg != none);
            const info = try g.newExtra(ir.Call.words + 2 * n);
            g.extra[info..][0..ir.Call.words].* = .{ 0, 0, ir.Loc.gp(0), none, 0, 0, 0, none, none, none, none, none, none, n };
            if (n != 0) g.extra[info + ir.Call.words ..][0..2].* = .{ arg, ir.Loc.gp(0) };
            g.has_call = true;
            return g.append(b, .{ .op = .call, .ty = .i64, .aux = sym, .info = info });
        }
    };
    const sum = try f.newSlot(8, 3);
    const left = try f.newSlot(8, 3);
    if (slots) for (f.slots[0..2]) |*x| {
        x.keep = true;
    };
    const Slot = struct {
        fn get(g: *ir.Func, b: B, q: u32) ir.Error!V {
            return g.append(b, .{ .op = .load, .ty = .i64, .a = try g.append(b, .{ .op = .slot, .ty = g.ptr, .aux = q }) });
        }
        fn set(g: *ir.Func, b: B, q: u32, v: V) ir.Error!void {
            _ = try g.append(b, .{ .op = .store, .ty = .i64, .a = try g.append(b, .{ .op = .slot, .ty = g.ptr, .aux = q }), .c = v });
        }
        fn mix(g: *ir.Func, b: B, v: V, by: i64) ir.Error!void {
            const x = try g.append(b, .{ .op = .mul, .ty = .i64, .a = try get(g, b, sum_), .imm = by });
            try set(g, b, sum_, try g.append(b, .{ .op = .add, .ty = .i64, .a = x, .b = v }));
        }
        const sum_ = 0;
    };
    try Slot.set(f, 0, sum, try f.append(0, .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(0) }));
    try Slot.set(f, 0, left, try f.append(0, .{ .op = .iconst, .ty = .i64, .imm = 6 }));
    _ = try f.append(0, .{ .op = .br });
    f.blocks[0].succ = .{ 1, none };
    // The loop: a call, and 3 when it throws.
    _ = try S.call(f, 1, 1, try Slot.get(f, 1, sum));
    const first = f.blocks[1].last;
    _ = try f.append(1, .{ .op = .invoke, .aux = 0 });
    f.blocks[1].succ = .{ 2, 3 };
    try Slot.mix(f, 2, first, 3);
    _ = try f.append(2, .{ .op = .br });
    f.blocks[2].succ = .{ 4, none };
    // In the landing pad another call that may throw: the end then is 6.
    try Slot.mix(f, 3, try S.call(f, 3, pad_symbol, none), 5);
    const second = try S.call(f, 3, 2, try Slot.get(f, 3, sum));
    _ = try f.append(3, .{ .op = .invoke, .aux = 0 });
    const on = try f.newBlock();
    f.blocks[3].succ = .{ on, 6 };
    try Slot.mix(f, on, second, 7);
    _ = try f.append(on, .{ .op = .br });
    f.blocks[on].succ = .{ 4, none };
    const c = try f.append(4, .{ .op = .add, .ty = .i64, .a = try Slot.get(f, 4, left), .imm = -1 });
    try Slot.set(f, 4, left, c);
    _ = try f.append(4, .{ .op = .cbr, .a = try f.append(4, .{ .op = .icmp, .ty = .i64, .cc = .ne, .a = c }) });
    f.blocks[4].succ = .{ 1, 5 };
    try Slot.mix(f, 6, try S.call(f, 6, pad_symbol, none), 11);
    _ = try f.append(6, .{ .op = .br });
    const end = try f.newBlock();
    f.blocks[6].succ = .{ end, none };
    _ = try f.append(5, .{ .op = .br });
    f.blocks[5].succ = .{ end, none };
    const e = try f.newExtra(3);
    f.extra[e..][0..3].* = .{ 1, try Slot.get(f, end, sum), ir.Loc.gp(0) };
    _ = try f.append(end, .{ .op = .ret, .aux = e });
}
fn landed(m: *t.Mem, trace: *u64, x: u64) u64 {
    var sum = x;
    for (0..6) |_| {
        const a = t.callee(m, trace, t.mix(1, sum, false));
        if (a & 1 == 0) {
            sum = sum *% 3 +% a;
            continue;
        }
        sum = sum *% 5 +% a;
        const b = t.callee(m, trace, t.mix(2, sum, false));
        if (b & 1 != 0) return sum *% 11 +% b;
        sum = sum *% 7 +% b;
    }
    return sum;
}

test "landing pads" {
    var ends: [2]u32 = .{ 0, 0 };
    for (0..64) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed);
        const r = prng.random();
        var s: ir.Scratch = .{ .mem = &test_mem };
        var f: ir.Func = try .init(&s, .{ .insts = 4000, .blocks = 200, .extra = 4000, .slots = 40 });
        // The exception is an address, and numbers of 64 bits are thrown here.
        f.ptr = .i64;
        try landing(&f, seed % 4 == 3);
        try opt.cfg.analyze(&f, &s);
        if (seed % 2 == 0) try opt.optimize(&f, &s, .{ .tables = true });
        var conf = someConfig(r, &.{.i64});
        conf.landing = 9;
        conf.dynamic = seed % 8 >= 4;
        var code: Code = try .init(&s, &f, &.{.i64});
        errdefer std.debug.print("seed {d}\n", .{seed});
        try wasm.generate(&f, &s, conf, &code);
        var k: Machine = try .init(&s, &code, &.{.i64}, .{ .args = &.{.i64}, .two = false, .throws = true });
        try k.validate(&s);
        for (0..20) |_| {
            const x = r.int(u64);
            fresh(k.m);
            var trace: u64 = 1;
            const got = (try k.run(&.{.{ x, 0, 0, 0 }}, &trace, 100_000))[0];
            const mine = trace;
            fresh(k.m);
            trace = 1;
            try std.testing.expectEqual(landed(k.m, &trace, x), got);
            try std.testing.expectEqual(trace, mine);
            ends[@intFromBool(trace & 1 != 0)] += 1;
        }
    }
    // Both ways out of the loop have been taken.
    try std.testing.expect(ends[0] != 0 and ends[1] != 0);
}
