//! @zpm/cxx: built-in functions that are neither atomic nor about vectors: the C library's under
//! their `__builtin_` names, questions about floating point numbers, counts of bits of integers of
//! every width, and `__builtin_offsetof`. The checks, the values of constants, and the code.

const std = @import("std");
const opt = @import("opt");
const base = @import("base.sig");
const lex = @import("lex.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const kept = @import("kept.sig");
const layout = @import("layout.sig");
const lookup = @import("lookup.sig");
const features = @import("features.sig");
const gen_unwind = @import("gen_unwind.sig");
const parser = @import("parser.sig");
const access = @import("access.sig");
const decls = @import("decl.sig");
const exprs = @import("expr.sig");
const template = @import("template.sig");
const constant = @import("constant.sig");
const convert_ = @import("convert.sig");
const checks = @import("check.sig");
const lower = @import("lower.sig");
const gen_expr = @import("gen_expr.sig");
const gnu = @import("gnu.sig");
const rules = @import("rules.sig");
const padding = @import("padding.sig");
const lifetime = @import("lifetime.sig");

const V = opt.ir.V;
const Ty = opt.ir.Ty;
const none = base.none;
const Type = types.Type;
const Tree = unit.Tree;
const Parser = parser.Parser;
const Runner = constant.Runner;
const Lower = lower.Lower;
const Value = lower.Value;
const Builtin = features.Builtin;

/// Whether this file knows `b`; the others stand before these.
pub fn has(b: Builtin) bool {
    return @backingInt(b) >= @backingInt(Builtin.library_function);
}

// ---- offsetof ----

/// `__builtin_offsetof(T, a.b[2])`. `bits`: `__builtin_bitoffsetof`, which also takes bit-fields.
pub fn offsetOf(p: *Parser, bits: bool) base.Error!u32 {
    const u = p.u;
    const where = p.loc();
    p.next();
    try p.expect(.l_paren);
    const ty = try decls.typeId(p);
    const shape = p.written;
    // For a reader of the source: pairs, 0 and a field or 1 and the number in brackets.
    const steps = u.stack.len;
    defer u.stack.len = steps;
    try p.expect(.comma);
    var open = u.types.node(ty).open_pack;
    var dependent = u.types.isDependent(ty);
    var at: u64 = 0;
    // Of a bit-field, which nothing follows.
    var bit: u64 = 0;
    var now = ty.bare();
    var first = true;
    while (true) : (first = false) {
        if (!first and p.eat(.l_square)) {
            const e = try exprs.expression(p);
            try p.expect(.r_square);
            if (p.isDependentTree(e)) {
                dependent = true;
                open = open or p.isOpen(e);
            }
            if (dependent) continue;
            if (u.types.kind(now) != .array) return p.failAt(where, "this member is no array", none);
            now = u.types.node(now).a;
            if (u.options.keep) _ = try u.stack.addAll(&.{ 1, e });
            at +%= try constant.unsigned(p, e) *% (try layout.sizeOf(u, now, where)).size;
            continue;
        }
        if (!first and !p.eat(.dot)) break;
        const loc = p.loc();
        const name = p.token().sym;
        if (!p.eat(.ident)) return p.fail("the name of a data member is expected here");
        if (dependent) continue;
        const class = u.classType(now) orelse return p.failAt(loc, "this is no class", none);
        if (!u.classOf(class).complete) try template.complete(p, class, loc);
        const found = try lookup.inClass(u, class, name, .any);
        const d = found.one(u);
        u.stack.len = found.mark;
        if (d == none) return p.failAt(loc, "there is no member '{s}'", name);
        if (u.decl(d).kind != .field or (u.fieldOf(d).is_bits and !bits) or u.types.isRef(u.decl(d).ty)) return p.failAt(loc, "'{s}' has no offset", name);
        try access.member(p, d, 0, class, loc);
        try layout.layOut(u, class);
        at +%= try offsetIn(p, class, d, loc);
        if (u.fieldOf(d).is_bits) bit = u.fieldOf(d).bit;
        now = u.decl(d).ty.bare();
        if (u.options.keep) _ = try u.stack.addAll(&.{ 0, d });
    }
    try p.expect(.r_paren);
    const size = try checks.sizeType(p);
    if (dependent) return p.make(.{ .op = .offset_of, .ty = size, .flags = .{ .dependent = true, .open_pack = open }, .loc = where });
    const r = try exprs.integer(p, where, if (bits) at *% 8 +% bit else at, size);
    if (u.options.keep and !bits) u.kept.originals[r] = kept.said(p, try p.make(.{ .op = .offset_of, .a = ty.raw(), .b = try u.popList(steps), .ty = size, .loc = where, .flags = .{ .checked = true } }), shape);
    return r;
}

/// Of field `f` in `class`, also when it is in a base or an unnamed union.
pub fn offsetIn(p: *Parser, class: u32, f: u32, loc: u32) base.Error!u64 {
    const u = p.u;
    const own = u.memberOf(f).?;
    const at = u.fieldOf(f).offset;
    if (own == class) return at;
    if (u.options.c) if (rules.offsetUnnamed(p, class, own)) |o| return at + o;
    if (u.decl(own).flags.anonymous) {
        var i = own + 1;
        while (i < u.decls.len) : (i += 1) {
            const d = u.decl(i);
            if (d.flags.anonymous and d.kind == .field and u.classType(d.ty) == own) return at + try offsetIn(p, class, i, loc);
        }
        return p.failAt(loc, "this member has no offset", none);
    }
    const way = try layout.findBase(u, class, own) orelse return p.failAt(loc, "this member has no offset", none);
    if (way.ambiguous or way.through != none) return p.failAt(loc, "this member has no fixed offset", none);
    return at + way.offset;
}

// ---- checks ----

/// The type that a letter of `features.LibraryFunction` stands for.
pub fn typeOf(p: *Parser, f: *const features.LibraryFunction, letter: u8) base.Error!Type {
    const t = &p.u.types;
    const own: Type = .basic(switch (f.real) {
        .double => .double,
        .float => .float,
        .ldouble => .ldouble,
        .half => .float16,
        .quad => t.quad(),
    });
    return switch (letter) {
        'R' => own,
        'P' => try t.pointer(own),
        'D' => .basic(.ldouble),
        'i' => .basic(.int),
        'I' => try t.pointer(.basic(.int)),
        'l' => .basic(.long),
        'L' => .basic(.llong),
        'z' => try checks.sizeType(p),
        'W' => .basic(.wchar),
        'c' => try t.pointer(.basic(.char)),
        'u' => try t.pointer(.basic(.wchar)),
        's' => try t.pointer(try t.withCv(.basic(.char), true, false)),
        'w' => try t.pointer(try t.withCv(.basic(.wchar), true, false)),
        else => unreachable,
    };
}

/// The settled call of a function of the C library, or null when `name` is none.
pub fn libraryCall(p: *Parser, x: *const Tree, name: base.Sym, args: []const u32) base.Error!?Tree {
    const u = p.u;
    const f = features.libraryFunction(u.text(name)) orelse return null;
    if (args.len != f.signature.len - 1) return p.failAt(x.loc, "'{s}' has another number of arguments", name);
    var out: [4]u32 = undefined;
    for (args, f.signature[1..], 0..) |a, c, i| out[i] = try checks.convert(p, a, try typeOf(p, &f, c));
    if (f.real == .half) {
        // With the function for float: nothing else is rounded another way.
        var single = f;
        single.real = .float;
        for (out[0..args.len], f.signature[1..]) |*a, c| a.* = try checks.convert(p, a.*, try typeOf(p, &single, c));
        var room: [40]u8 = undefined;
        const own = try u.symbols.intern(std.fmt.bufPrint(&room, "__builtin_{s}", .{f.name}) catch return error.NoSpace);
        const y = (try libraryCall(p, x, own, out[0..args.len])).?;
        if (f.signature[0] != 'R') return y;
        return u.tree(try checks.convert(p, try p.make(y), .basic(.float16))).*;
    }
    const y = try checks.builtinCall(p, x, .library_function, out[0..args.len], try typeOf(p, &f, f.signature[0]));
    u.tree(y.a).b = name;
    return y;
}

/// `inff128` and the like, without `__builtin_`: what it is, and its type.
pub fn constantOf(p: *const Parser, word: []const u8) ?struct { Builtin, Type } {
    const ty: Type, const stem = if (std.mem.cutSuffix(u8, word, "f16")) |w| .{ .basic(.float16), w } else if (std.mem.cutSuffix(u8, word, "f128")) |w| .{ .basic(p.u.types.quad()), w } else return null;
    const Word = enum { huge_val, inf, nan, nans };
    return .{ switch (std.meta.stringToEnum(Word, stem) orelse return null) {
        .huge_val, .inf => .__builtin_huge_val,
        .nan => .__builtin_nan,
        .nans => .__builtin_nans,
    }, ty };
}

/// A floating point number; integers become double.
pub fn number(p: *Parser, e: u32) base.Error!u32 {
    const v = try convert_.rvalue(p, e);
    const x = p.u.tree(v).*;
    if (p.u.types.isFloat(x.ty)) return v;
    if (!p.u.types.isInteger(x.ty)) return p.failAt(x.loc, "a number is expected here", none);
    return checks.convert(p, v, .basic(.double));
}

pub fn check(p: *Parser, x: *const Tree, b: Builtin, args: []const u32) base.Error!Tree {
    const u = p.u;
    const t = &u.types;
    const int = Type.basic(.int);
    const n: usize = switch (b) {
        .__builtin_clzg, .__builtin_ctzg => if (args.len == 2) 2 else 1,
        .__builtin_isgreater, .__builtin_isgreaterequal, .__builtin_isless, .__builtin_islessequal, .__builtin_islessgreater, .__builtin_isunordered, .__builtin_verbose_trap => 2,
        .__builtin_fpclassify => 6,
        .library_function, .gnu_function => return p.failAt(x.loc, "this function is not declared", none),
        .__builtin_wasm_memory_grow, .__builtin_wasm_throw => 2,
        else => 1,
    };
    if (args.len != n) return p.failAt(x.loc, "this built-in function has another number of arguments", none);
    switch (b) {
        .__builtin_clear_padding => return padding.check(p, x, args),
        .__builtin_is_within_lifetime => return lifetime.check(p, x, args),
        .__builtin_wasm_memory_size, .__builtin_wasm_memory_grow => {
            if (!u.target.arch.isWasm()) return p.failAt(x.loc, "this built-in function is only for WebAssembly", none);
            if (try constant.unsigned(p, args[0]) != 0) return p.failAt(x.loc, "there is only the memory 0", none);
            const word = try checks.sizeType(p);
            if (b == .__builtin_wasm_memory_size) return checks.builtinCall(p, x, b, &.{args[0]}, word);
            return checks.builtinCall(p, x, b, &.{ args[0], try checks.convert(p, args[1], word) }, word);
        },
        .__builtin_wasm_throw => {
            if (!u.target.arch.isWasm()) return p.failAt(x.loc, "this built-in function is only for WebAssembly", none);
            if (try constant.unsigned(p, args[0]) > 1) return p.failAt(x.loc, "there are only the exceptions 0, of C++, and 1, of longjmp", none);
            return checks.builtinCall(p, x, b, &.{ args[0], try checks.convert(p, args[1], try t.pointer(.basic(.void))) }, .basic(.void));
        },
        .__builtin_bswap128 => return checks.builtinCall(p, x, b, &.{try checks.convert(p, args[0], .basic(.uint128))}, .basic(.uint128)),
        .__builtin_bswapg, .__builtin_clzg, .__builtin_ctzg, .__builtin_popcountg => {
            const v = try convert_.rvalue(p, args[0]);
            const ty = u.tree(v).ty.bare();
            // As it is: a char is not made an int, that would give other counts.
            if (!t.isInteger(ty) or (t.isSigned(ty) and b != .__builtin_bswapg)) return p.failAt(x.loc, "an unsigned integer is expected here", none);
            const bits = t.intBits(ty);
            if (bits > 128) return p.failAt(x.loc, "this integer is too wide", none);
            if (b == .__builtin_bswapg) {
                if (bits != 8 and bits % 16 != 0) return p.failAt(x.loc, "this integer has no number of bytes that can be swapped", none);
                return checks.builtinCall(p, x, b, &.{v}, ty);
            }
            if (n == 1) return checks.builtinCall(p, x, b, &.{v}, int);
            return checks.builtinCall(p, x, b, &.{ v, try checks.convert(p, args[1], int) }, int);
        },
        .__builtin_eh_return_data_regno => {
            const k = try constant.unsigned(p, args[0]);
            if (k > 1) return p.failAt(x.loc, "there are only two such registers", none);
            // RAX and RDX are 0 and 1 in the numbers of the tables; the others have the same there.
            const own = @import("cpu.sig").landing(u.target.arch);
            return u.tree(try exprs.integer(p, x.loc, if (u.target.arch == .x86_64) k else own[@intCast(k)], int)).*;
        },
        .__builtin_nans, .__builtin_nansf, .__builtin_nansl => {
            const text = try t.pointer(try t.withCv(.basic(.char), true, false));
            const ty: Type = .basic(if (b == .__builtin_nans) .double else if (b == .__builtin_nansf) .float else .ldouble);
            return checks.builtinCall(p, x, b, &.{try checks.convert(p, args[0], text)}, ty);
        },
        .__builtin_verbose_trap => return checks.builtinCall(p, x, b, &.{ try convert_.rvalue(p, args[0]), try convert_.rvalue(p, args[1]) }, .basic(.void)),
        .__builtin_fpclassify => {
            var out: [6]u32 = undefined;
            for (args[0..5], out[0..5]) |a, *o| o.* = try checks.convert(p, a, int);
            out[5] = try number(p, args[5]);
            return checks.builtinCall(p, x, b, &out, int);
        },
        .__builtin_isfinite, .__builtin_isinf, .__builtin_isnan, .__builtin_isnormal, .__builtin_signbit => {
            return checks.builtinCall(p, x, b, &.{try number(p, args[0])}, int);
        },
        else => {
            const l = try number(p, args[0]);
            const r = try number(p, args[1]);
            const ty = try checks.commonType(p, u.tree(l).ty, u.tree(r).ty);
            return checks.builtinCall(p, x, b, &.{ try checks.convert(p, l, ty), try checks.convert(p, r, ty) }, int);
        },
    }
}

// ---- constants ----

/// The smallest number of the type that is kept with all its digits.
pub fn smallest(p: *const Parser, ty: Type) f128 {
    return switch (p.u.types.kind(ty)) {
        .fp16, .float16 => std.math.floatMin(f16),
        .float => std.math.floatMin(f32),
        .double => std.math.floatMin(f64),
        .ldouble => if (p.u.target.longDoubleBits() == 64) std.math.floatMin(f64) else if (p.u.target.twoDoubles()) 0x1p-969 else std.math.floatMin(f128),
        else => std.math.floatMin(f128),
    };
}

fn realOf(r: *Runner, i: u32, e: u32) base.Error!f128 {
    const v = try r.eval(e);
    if (v != .real) return r.fail(i, "this is no constant");
    return v.real;
}
fn intOf(r: *Runner, i: u32, e: u32) base.Error!i128 {
    const v = try r.eval(e);
    if (v != .int) return r.fail(i, "this is no constant");
    return v.int;
}

pub fn value(r: *Runner, i: u32, t: *const Tree, b: Builtin) base.Error!constant.Value {
    const u = r.p.u;
    const args = u.list(t.b);
    if (b == .gnu_function) return gnu.value(r, i, t);
    const ty = u.tree(args[0]).ty;
    switch (b) {
        .library_function => return libraryValue(r, i, t, args),
        .__builtin_clear_padding => return padding.value(r, i, args),
        .__builtin_is_within_lifetime => return lifetime.value(r, i, args),
        .__builtin_wasm_memory_size, .__builtin_wasm_memory_grow, .__builtin_wasm_throw => return r.fail(i, "this built-in function is no constant"),
        .__builtin_nans, .__builtin_nansf, .__builtin_nansl => return r.fail(i, "a signaling NaN is no constant"),
        .__builtin_verbose_trap => return r.fail(i, "the end of what is allowed is reached in this constant"),
        .__builtin_bswap128, .__builtin_bswapg, .__builtin_clzg, .__builtin_ctzg, .__builtin_popcountg => {
            const bits = u.types.intBits(ty);
            const x: u128 = @as(u128, @bitCast(try intOf(r, i, args[0]))) & exprs.maskOf(bits);
            const other: ?i128 = if (args.len == 2) try intOf(r, i, args[1]) else null;
            switch (b) {
                .__builtin_popcountg => return .{ .int = @popCount(x) },
                .__builtin_bswap128, .__builtin_bswapg => {
                    const y = @byteSwap(x) >> @intCast(128 - bits);
                    return .{ .int = constant.wrap(r.p, t.ty, @bitCast(y)) };
                },
                else => {},
            }
            if (x == 0) return .{ .int = other orelse return r.fail(i, "zero has no bit to count to") };
            return .{ .int = if (b == .__builtin_ctzg) @ctz(x) else @as(i128, @clz(x)) - (128 - @as(i128, bits)) };
        },
        .__builtin_fpclassify => {
            const x = try realOf(r, i, args[5]);
            const which: usize = if (std.math.isNan(x)) 0 else if (std.math.isInf(x)) 1 else if (x == 0) 4 else if (@abs(x) < smallest(r.p, u.tree(args[5]).ty)) 3 else 2;
            return .{ .int = try intOf(r, i, args[which]) };
        },
        else => {},
    }
    const x = try realOf(r, i, args[0]);
    const y: f128 = if (args.len == 2) try realOf(r, i, args[1]) else 0;
    return .{ .int = @intFromBool(switch (b) {
        .__builtin_isnan => std.math.isNan(x),
        .__builtin_isinf => std.math.isInf(x),
        .__builtin_isfinite => std.math.isFinite(x),
        .__builtin_isnormal => std.math.isFinite(x) and @abs(x) >= smallest(r.p, ty),
        .__builtin_signbit => std.math.signbit(x),
        .__builtin_isgreater => x > y,
        .__builtin_isgreaterequal => x >= y,
        .__builtin_isless => x < y,
        .__builtin_islessequal => x <= y,
        .__builtin_islessgreater => x < y or x > y,
        .__builtin_isunordered => std.math.isNan(x) or std.math.isNan(y),
        else => return r.fail(i, "this function is no constant"),
    }) };
}

/// Those that give the same number everywhere.
fn libraryValue(r: *Runner, i: u32, t: *const Tree, args: []const u32) base.Error!constant.Value {
    const u = r.p.u;
    const f = features.libraryFunction(u.text(u.tree(t.a).b)).?;
    const Known = enum { abs, labs, llabs, ceil, copysign, fabs, floor, fmax, fmin, round, sqrt, trunc, strchr, strcmp, strncmp, wcslen, wcscmp, wmemcmp, wmemchr, memchr };
    const plain = f.name[0 .. f.name.len - @as(usize, switch (f.real) {
        .double => 0,
        .quad => 4,
        else => 1,
    })];
    const which = std.meta.stringToEnum(Known, plain) orelse return r.fail(i, "this function is no constant");
    switch (which) {
        .abs, .labs, .llabs => {
            const x = try intOf(r, i, args[0]);
            const y = constant.wrap(r.p, t.ty, if (x < 0) -x else x);
            return if (y < 0) r.fail(i, "this overflows") else .{ .int = y };
        },
        .ceil, .copysign, .fabs, .floor, .fmax, .fmin, .round, .sqrt, .trunc => {
            const x = try realOf(r, i, args[0]);
            const y: f128 = if (args.len == 2) try realOf(r, i, args[1]) else 0;
            return .{ .real = switch (which) {
                .ceil => @ceil(x),
                .copysign => std.math.copysign(x, y),
                .fabs => @abs(x),
                .floor => @floor(x),
                .fmax => @max(x, y),
                .fmin => @min(x, y),
                .round => @round(x),
                .sqrt => r.round(t.ty, if (x < 0) std.math.nan(f128) else @sqrt(x)),
                else => @trunc(x),
            } };
        },
        else => {},
    }
    // Strings: up to the end of one, or so many of them.
    const wide = f.signature[1] == 'w';
    const ty: Type = .basic(if (wide) .wchar else .char);
    const size: u64 = if (wide) u.target.wcharSize() else 1;
    const pair = switch (which) {
        .strcmp, .strncmp, .wcscmp, .wmemcmp => true,
        else => false,
    };
    const ends = switch (which) {
        .wmemcmp, .wmemchr, .memchr => false,
        else => true,
    };
    const a = try r.eval(args[0]);
    const b: constant.Value = if (args.len > 1) try r.eval(args[1]) else .nothing;
    const most: i128 = if (args.len == 3) try intOf(r, i, args[2]) else std.math.maxInt(u64);
    if (a != .address or (pair and b != .address) or (!pair and args.len > 1 and b != .int)) return r.fail(i, "this is no constant");
    const wanted = if (b == .int) constant.wrap(r.p, ty, b.int) else 0;
    var k: u64 = 0;
    while (k < most) : (k += 1) {
        try r.step(i);
        const x = try r.load(i, .{ .address = a.address.plus(k * size) }, ty);
        if (x != .int) return r.fail(i, "this is no constant");
        if (pair) {
            const y = try r.load(i, .{ .address = b.address.plus(k * size) }, ty);
            if (y != .int) return r.fail(i, "this is no constant");
            // Characters are compared without a sign, wide ones as they are.
            const m: i128 = if (wide) -1 else 0xff;
            if (x.int != y.int) return .{ .int = if ((x.int & m) < (y.int & m)) -1 else 1 };
        } else if (b == .int and x.int == wanted) return .{ .address = a.address.plus(k * size) };
        if (ends and x.int == 0) return if (which == .wcslen) .{ .int = k } else if (pair) .{ .int = 0 } else .{ .address = .{} };
    }
    return if (pair) .{ .int = 0 } else .{ .address = .{} };
}

// ---- code ----

pub fn code(l: *Lower, i: u32, x: *const Tree, b: Builtin) lower.Error!Value {
    const u = l.u;
    const args = u.list(x.b);
    if (b == .gnu_function) return gnu.code(l, i, x);
    const ty = u.tree(args[0]).ty;
    switch (b) {
        .library_function => return libraryCode(l, x, args),
        .__builtin_clear_padding => return padding.code(l, i, args),
        .__builtin_is_within_lifetime => return l.no(i, "__builtin_is_within_lifetime is only for constants"),
        .__builtin_wasm_memory_size, .__builtin_wasm_memory_grow => {
            const grows = b == .__builtin_wasm_memory_grow;
            var list: [1][2]u32 = undefined;
            if (grows) list[0] = .{ (try l.expr(args[1])).v, opt.ir.Loc.gp(0) };
            const r = try l.blob(if (grows) "\tmemory.grow 0\n" else "\tmemory.size 0\n", list[0..@intFromBool(grows)], .{ .ret = .{ .{ .ty = l.ptr, .loc = opt.ir.Loc.gp(0) }, .{} } });
            return .{ .v = r[0] };
        },
        .__builtin_wasm_throw => {
            const which = try constant.unsigned(l.p, args[0]);
            const e = (try l.expr(args[1])).v;
            _ = try l.blob(if (which == 0) "\tthrow __cpp_exception\n" else "\tthrow __c_longjmp\n", &.{.{ e, opt.ir.Loc.gp(0) }}, .{ .noreturn_ = true, .throws = which == 0 and gen_unwind.on(l) });
            return .none;
        },
        .__builtin_verbose_trap => {
            try l.stop(.trap);
            return .none;
        },
        .__builtin_nans, .__builtin_nansf, .__builtin_nansl => return signaling(l, x.ty),
        .__builtin_bswap128, .__builtin_bswapg => {
            const v = try l.expr(args[0]);
            switch (l.repOf(ty)) {
                .int => |n| {
                    if (n.ty == .i8) return v;
                    if (n.bits != n.ty.bits()) return l.no(i, "the bytes of this integer cannot be swapped yet");
                    if (n.ty == .i16) return .{ .v = try l.bin(.@"or", .i16, try l.binc(.shl, .i16, v.v, 8), try l.binc(.shr, .i16, v.v, 8)) };
                    return .{ .v = try l.un(.bswap, n.ty, v.v) };
                },
                .wide => |n| {
                    if (n.bits != 128) return l.no(i, "the bytes of this integer cannot be swapped yet");
                    return .{ .pair = .{ try l.un(.bswap, .i64, v.pair[1]), try l.un(.bswap, .i64, v.pair[0]) } };
                },
                else => return error.Unsupported,
            }
        },
        .__builtin_clzg, .__builtin_ctzg, .__builtin_popcountg => return countCode(l, b, args),
        .__builtin_signbit => {
            const v = try l.expr(args[0]);
            var last: i64 = switch (l.repOf(ty)) {
                .half => return asInt(l, try l.conv(.trunc, .i8, .i16, try l.binc(.shr, .i16, v.v, 15))),
                .flt => |t| if (t == .f32) 3 else 7,
                .x87 => 9,
                .quad => 15,
                .twin => 7,
                else => return error.Unsupported,
            };
            if (l.isBig()) last = 0;
            const top = try l.load(.i8, lower.at(try l.inMemory(ty, v), last), false);
            return asInt(l, try l.binc(.shr, .i8, top, 7));
        },
        .__builtin_fpclassify => {
            const own = u.tree(args[5]).ty;
            var names: [5]V = undefined;
            for (args[0..5], &names) |a, *n| n.* = (try l.expr(a)).v;
            const v = try l.expr(args[5]);
            const least = smallest(l.p, own);
            const zero = try holds(l, .equal_equal, own, v, 0);
            const usual = try l.bin(.@"or", .i8, try holds(l, .greater_equal, own, v, least), try holds(l, .less_equal, own, v, -least));
            const infinite = try either(l, own, v, std.math.inf(f128));
            const nan = try l.compare(.bang_equal, l.repOf(own), v, v);
            const int = l.intRep().int.ty;
            var r = try l.sel(int, usual, names[2], names[3]);
            r = try l.sel(int, zero, names[4], r);
            r = try l.sel(int, infinite, names[1], r);
            return .{ .v = try l.sel(int, nan, names[0], r) };
        },
        else => {},
    }
    const v = try l.expr(args[0]);
    const rep = l.repOf(ty);
    const inf = std.math.inf(f128);
    const r = switch (b) {
        .__builtin_isnan => try l.compare(.bang_equal, rep, v, v),
        .__builtin_isinf => try either(l, ty, v, inf),
        .__builtin_isfinite => try l.bin(.@"and", .i8, try holds(l, .less, ty, v, inf), try holds(l, .greater, ty, v, -inf)),
        .__builtin_isnormal => blk: {
            const least = smallest(l.p, ty);
            const up = try l.bin(.@"and", .i8, try holds(l, .greater_equal, ty, v, least), try holds(l, .less, ty, v, inf));
            const down = try l.bin(.@"and", .i8, try holds(l, .less_equal, ty, v, -least), try holds(l, .greater, ty, v, -inf));
            break :blk try l.bin(.@"or", .i8, up, down);
        },
        else => blk: {
            const w = try l.expr(args[1]);
            break :blk switch (b) {
                .__builtin_isgreater => try l.compare(.greater, rep, v, w),
                .__builtin_isgreaterequal => try l.compare(.greater_equal, rep, v, w),
                .__builtin_isless => try l.compare(.less, rep, v, w),
                .__builtin_islessequal => try l.compare(.less_equal, rep, v, w),
                .__builtin_islessgreater => try l.bin(.@"or", .i8, try l.compare(.less, rep, v, w), try l.compare(.greater, rep, v, w)),
                .__builtin_isunordered => try l.bin(.@"or", .i8, try l.compare(.bang_equal, rep, v, v), try l.compare(.bang_equal, rep, w, w)),
                else => return l.no(i, "code for this built-in function is not supported yet"),
            };
        },
    };
    return asInt(l, r);
}

fn countCode(l: *Lower, b: Builtin, args: []const u32) lower.Error!Value {
    const v = try l.expr(args[0]);
    const other: ?V = if (args.len == 2) (try l.expr(args[1])).v else null;
    var n: V = undefined;
    var zero: V = undefined;
    switch (l.repOf(l.u.tree(args[0]).ty)) {
        .int => |k| {
            const t: Ty = if (k.ty == .i64) .i64 else .i32;
            const w = try l.resize(v.v, .{ .ty = k.ty, .bits = k.bits, .signed = false }, t);
            const r = switch (b) {
                .__builtin_clzg => try l.binc(.sub, t, try gen_expr.leadingZeros(l, t, w), t.bits() - @as(i64, k.bits)),
                .__builtin_ctzg => try l.un(.ctz, t, w),
                else => try gen_expr.bitCount(l, t, w),
            };
            n = if (t == .i64) try l.conv(.trunc, .i32, .i64, r) else r;
            zero = try l.cmpc(.eq, t, w, 0);
        },
        .wide => |k| {
            const lo, const hi = v.pair;
            zero = try l.cmpc(.eq, .i64, try l.bin(.@"or", .i64, lo, hi), 0);
            const r = if (b == .__builtin_popcountg)
                try l.bin(.add, .i64, try gen_expr.bitCount(l, .i64, lo), try gen_expr.bitCount(l, .i64, hi))
            else pick: {
                // A half that is zero is not asked for its bits.
                const near = if (b == .__builtin_clzg) hi else lo;
                const far = if (b == .__builtin_clzg) lo else hi;
                const empty = try l.cmpc(.eq, .i64, near, 0);
                const w = try l.sel(.i64, empty, far, near);
                const c = if (b == .__builtin_clzg) try gen_expr.leadingZeros(l, .i64, w) else try l.un(.ctz, .i64, w);
                const all = try l.bin(.add, .i64, c, try l.binc(.shl, .i64, try l.conv(.zext, .i64, .i8, empty), 6));
                break :pick if (b == .__builtin_clzg) try l.binc(.sub, .i64, all, 128 - @as(i64, k.bits)) else all;
            };
            n = try l.conv(.trunc, .i32, .i64, r);
        },
        else => return error.Unsupported,
    }
    return .{ .v = if (other) |o| try l.sel(.i32, zero, try l.resize(o, l.intRep().int, .i32), n) else n };
}

pub fn asInt(l: *Lower, v: V) lower.Error!Value {
    return .{ .v = try l.conv(.zext, .i32, .i8, v) };
}
/// 0 or 1 in 8 bits.
pub fn holds(l: *Lower, op: lex.Kind, ty: Type, v: Value, limit: f128) lower.Error!V {
    return l.compare(op, l.repOf(ty), v, try gen_expr.real(l, ty, limit));
}
/// Whether `v` is `x` or -`x`.
fn either(l: *Lower, ty: Type, v: Value, x: f128) lower.Error!V {
    return l.bin(.@"or", .i8, try holds(l, .equal_equal, ty, v, x), try holds(l, .equal_equal, ty, v, -x));
}

/// Infinity with the second highest bit of the fraction.
fn signaling(l: *Lower, ty: Type) lower.Error!Value {
    var b: [16]u8 = @splat(0);
    l.m.realBytes(&b, ty, std.math.inf(f128));
    const old = l.m.oldNans();
    switch (l.repOf(ty)) {
        .flt => |t| {
            if (t == .f32) {
                b[2] |= if (old) 0x40 else 0x20;
                return .{ .v = try l.floatCon(t, std.mem.readInt(u32, b[0..4], .little)) };
            }
            b[6] |= if (old) 0x08 else 0x04;
            return .{ .v = try l.floatCon(t, std.mem.readInt(u64, b[0..8], .little)) };
        },
        .half => {
            b[1] |= if (old) 0x02 else 0x01;
            return .{ .v = try l.con(.i16, std.mem.readInt(i16, b[0..2], .little)) };
        },
        .x87 => b[7] |= 0x20,
        .quad => b[13] |= if (old) 0x80 else 0x40,
        .twin => b[if (l.isBig()) 14 else 6] |= 0x04,
        else => return error.Unsupported,
    }
    const size: usize = if (l.repOf(ty) == .x87 and l.isBig()) 12 else 16;
    l.m.ordered(b[0..size]);
    return .{ .at = .{ .p = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = try l.m.constant(b[0..size], 16) }) } };
}

fn libraryCode(l: *Lower, x: *const Tree, args: []const u32) lower.Error!Value {
    const u = l.u;
    const f = features.libraryFunction(u.text(u.tree(x.a).b)).?;
    const Short = enum { fabs, fabsf, fabsl, fabsf128, sqrt, sqrtf, sqrtl, copysign, copysignf, copysignl, copysignf128, abs, labs, llabs };
    const rep = l.repOf(if (args.len == 0) x.ty else u.tree(args[0]).ty);
    if (std.meta.stringToEnum(Short, f.name)) |s| switch (rep) {
        .flt => |t| {
            const v = (try l.expr(args[0])).v;
            if (s == .sqrt or s == .sqrtf or s == .sqrtl) {
                if (!l.m.o.no_fsqrt) return .{ .v = try l.un(.fsqrt, t, v) };
                if (x.loc != 0) l.loc = x.loc;
                return l.callNamed(f.name, l.repOf(x.ty), &.{.{ .v = v }}, &.{l.repOf(u.tree(args[0]).ty)});
            }
            const size = try l.un(.fabs, t, v);
            if (args.len == 1) return .{ .v = size };
            const sign = try l.load(.i8, lower.at(try l.inMemory(x.ty, try l.expr(args[1])), if (l.isBig()) 0 else if (t == .f32) 3 else 7), false);
            return .{ .v = try l.sel(t, try l.cmpc(.slt, .i8, sign, 0), try l.un(.fneg, t, size), size) };
        },
        .int => |n| {
            const v = (try l.expr(args[0])).v;
            return .{ .v = try l.sel(n.ty, try l.cmpc(.slt, n.ty, v, 0), try l.bin(.sub, n.ty, try l.con(n.ty, 0), v), v) };
        },
        // Only the byte with the sign changes.
        .x87, .quad => if (s != .sqrtl) {
            const r = try l.tempFor(x.ty);
            try l.write(x.ty.bare(), r, try l.expr(args[0]));
            const last: i64 = if (l.isBig()) 0 else if (rep == .x87) 9 else 15;
            var top = try l.binc(.@"and", .i8, try l.load(.i8, lower.at(r, last), false), 0x7f);
            if (args.len == 2) {
                const sign = try l.load(.i8, lower.at(try l.inMemory(x.ty, try l.expr(args[1])), last), false);
                top = try l.bin(.@"or", .i8, top, try l.binc(.@"and", .i8, sign, -0x80));
            }
            try l.store(.i8, lower.at(r, last), top, false);
            return .{ .at = r };
        },
        else => {},
    };
    return gen_expr.library(l, x, f.name, args);
}
