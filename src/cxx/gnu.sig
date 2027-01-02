//! @zpm/cxx: built-in functions of GNU C and Clang that only name something else, or that are small:
//! functions of the C library with any arguments, `__builtin_object_size` and the functions that
//! look at it, bits, carries, alignments. What only C has: `__builtin_types_compatible_p` and
//! `__builtin_choose_expr`. The names are in gnu_names.sig.

const std = @import("std");
const opt = @import("opt");
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const Kind = @import("lex.sig").Kind;
const features = @import("features.sig");
const names = @import("gnu_names.sig");
const twin = @import("twin.sig");
const parser = @import("parser.sig");
const decls = @import("decl.sig");
const exprs = @import("expr.sig");
const layout = @import("layout.sig");
const constant = @import("constant.sig");
const arg_pack = @import("arg_pack.sig");
const convert_ = @import("convert.sig");
const checks = @import("check.sig");
const builtins = @import("builtins.sig");
const overflow = @import("overflow.sig");
const old_c = @import("old_c.sig");
const state = @import("state_builtins.sig");
const variadic = @import("variadic.sig");
const lower = @import("lower.sig");
const gen_expr = @import("gen_expr.sig");

const Ty = opt.ir.Ty;
const V = opt.ir.V;
const none = base.none;
const Error = base.Error;
const Type = types.Type;
const Tree = unit.Tree;
const Parser = parser.Parser;
const Lower = lower.Lower;
const Value = lower.Value;

const few = "this built-in function has another number of arguments";

// ---- what takes types, or does not read an argument ----

/// At a name: `__builtin_types_compatible_p(T, U)` and `__builtin_choose_expr(c, a, b)`; null:
/// another one.
pub fn primary(p: *Parser) Error!?u32 {
    const u = p.u;
    if (p.peek(1) != .l_paren) return null;
    const word = std.mem.cutPrefix(u8, u.text(p.token().sym), "__builtin_") orelse return null;
    const which = std.meta.stringToEnum(enum { types_compatible_p, choose_expr, bitoffsetof, va_arg_pack, va_arg_pack_len }, word) orelse return null;
    if (which == .va_arg_pack_len) return try arg_pack.count(p);
    if (which == .va_arg_pack) return p.failAt(p.loc(), "'__builtin_va_arg_pack()' is the last argument of a call", none);
    if (which == .bitoffsetof) return try builtins.offsetOf(p, true);
    const where = p.loc();
    p.next();
    p.next();
    const saved = p.greater_closes;
    p.greater_closes = false;
    defer p.greater_closes = saved;
    if (which == .types_compatible_p) {
        const a = try decls.typeId(p);
        try p.expect(.comma);
        const b = try decls.typeId(p);
        try p.expect(.r_paren);
        const same = old_c.compatible(p, (try u.types.withoutCv(a)).bare(), (try u.types.withoutCv(b)).bare());
        return try exprs.integer(p, where, @intFromBool(same), .basic(.int));
    }
    const first = try constant.truth(p, try exprs.assignment(p));
    try p.expect(.comma);
    // The other one is not looked at: it may be wrong for the types that are here.
    if (!first) {
        try skipArgument(p);
        try p.expect(.comma);
    }
    const e = try exprs.readAssignment(p);
    if (first) {
        try p.expect(.comma);
        try skipArgument(p);
    }
    try p.expect(.r_paren);
    return try p.over(.paren, where, &.{e}, .{ .op = .paren, .a = e });
}

fn skipArgument(p: *Parser) Error!void {
    while (!p.at(.comma) and !p.at(.r_paren)) switch (p.kind()) {
        .l_paren, .l_square, .l_brace => try p.skipBalanced(),
        .eof, .semi, .r_brace, .r_square => return p.fail("')' is expected here"),
        else => p.next(),
    };
}

// ---- alignments ----

/// `__alignof__(e)`.
pub fn alignmentOf(p: *Parser, e: u32) Error!u64 {
    const u = p.u;
    var x = u.tree(e).*;
    while (x.op == .paren) x = u.tree(x.a).*;
    const d: u32 = switch (x.op) {
        .name => x.a,
        .member => if (x.flags.set) none else x.b,
        else => none,
    };
    if (u.types.kind(x.ty) == .func) return 1;
    var ty = u.types.deref(x.ty);
    while (u.types.kind(ty) == .array) ty = u.types.node(ty).a;
    const own = (try layout.sizeOf(u, ty, x.loc)).alignment;
    if (d == none) return own;
    if (u.decl(d).kind == .field and (u.fieldOf(d).is_bits)) return p.failAt(x.loc, "a bit-field has no alignment", none);
    const natural = if (u.decl(d).kind == .field and u.fieldOf(d).type_align != 0) u.fieldOf(d).type_align else own;
    return @max(natural, u.decl(d).alignment);
}

/// The alignment of the typedef `word`, when it has its own.
pub fn aliasAlignment(p: *Parser, word: base.Sym) Error!?u64 {
    const u = p.u;
    var s = p.scope;
    while (s != none) : (s = u.scope(s).parent) {
        const d = u.named(s, word);
        if (d == none) continue;
        const x = u.decl(u.target_of(d));
        return if (x.kind == .alias and x.alignment != 0) x.alignment else null;
    }
    return null;
}

// ---- transparent unions ----

pub fn checkTransparent(p: *Parser, class: u32, where: u32) Error!void {
    const u = p.u;
    if (u.classOf(class).key != .@"union") return p.failAt(where, "'transparent_union' is for unions", none);
    // There a union travels in another way than its members.
    switch (u.target.arch) {
        .powerpc, .sparc, .wasm32, .wasm64 => return p.failAt(where, "'transparent_union' is not supported for this processor", none),
        else => {},
    }
}

/// The member of the transparent union `to` that takes `e`; none: another type, or none does.
pub fn memberFor(p: *Parser, e: u32, to: Type) Error!u32 {
    const u = p.u;
    const class = u.classType(to) orelse return none;
    if (!u.classOf(class).transparent) return none;
    if (u.classType(u.tree(e).ty)) |own| if (own == class) return none;
    var with_warning: u32 = none;
    for (0..u.fieldsOf(class).len) |i| {
        const f = u.fieldsOf(class)[i];
        const c = try convert_.sequence(p, e, u.decl(f).ty.bare(), .{ .user = false });
        if (!c.good()) continue;
        if (c.loose == null) return f;
        if (with_warning == none) with_warning = f;
    }
    return with_warning;
}
/// `e` as member `f` of the union `to`.
pub fn asUnion(p: *Parser, e: u32, to: Type, f: u32) Error!u32 {
    const u = p.u;
    const mark = u.stack.len;
    const class = u.classType(to).?;
    for (0..u.fieldsOf(class).len) |i| {
        const k = u.fieldsOf(class)[i];
        _ = try u.stack.add(if (k == f) try convert_.into(p, e, u.decl(f).ty.bare(), .{}) else none);
    }
    return p.make(.{ .op = .construct, .b = try u.popList(mark), .ty = to.bare(), .loc = u.tree(e).loc, .flags = .{ .braces = true, .checked = true } });
}

// ---- checks ----

fn count(p: *Parser, x: *const Tree, args: []const u32, n: usize) Error!void {
    if (args.len != n) return p.failAt(x.loc, few, none);
}

/// The integer without a sign that has 64 bits.
fn word64(p: *const Parser) Type {
    const size = p.u.types.sizeType();
    return if (p.u.types.intBits(size) == 64) size else .basic(.ullong);
}
/// The type that the letters behind a name mean: `l`, `ll`, `b`, `s`, or a number of bits.
fn suffixed(p: *const Parser, suffix: []const u8, signed: bool) Type {
    const Suffix = enum { b, s, l, ll, @"8", @"16", @"32", @"64" };
    return switch (std.meta.stringToEnum(Suffix, suffix) orelse return .basic(if (signed) .int else .uint)) {
        .b, .@"8" => .basic(.uchar),
        .s, .@"16" => .basic(.ushort),
        .@"32" => .basic(.uint),
        .@"64" => word64(p),
        .l => .basic(if (signed) .long else .ulong),
        .ll => .basic(if (signed) .llong else .ullong),
    };
}

/// The settled call of `name`, or null when gnu_names.sig does not have it.
pub fn call(p: *Parser, x: *const Tree, name: base.Sym, args: []const u32) Error!?Tree {
    const u = p.u;
    const t = &u.types;
    const word = std.mem.cutPrefix(u8, u.text(name), "__builtin_") orelse return null;
    const int = Type.basic(.int);
    if (std.mem.startsWith(u8, word, "__")) if (std.mem.cutSuffix(u8, word[2..], "_chk")) |plain| if (try checked(p, x, plain, args)) |y| return y;
    if (names.library(word)) |f| {
        // Every call of `X_chk` is looked at on its own: the next one may not find the function by its name.
        var buf: [40]u8 = undefined;
        const key = if (std.mem.endsWith(u8, word, "_chk")) try u.symbols.intern(std.fmt.bufPrint(&buf, "{s} ", .{word}) catch return error.NoSpace) else name;
        var room: [48]u8 = undefined;
        return try checks.callFunction(p, try declared(p, key, twin.formatName(u.target, f.name, &room), f.signature), args, x.loc);
    }
    if (builtins.constantOf(p, word)) |c| {
        if (c[0] == .__builtin_huge_val) {
            try count(p, x, args, 0);
            return try checks.builtinCall(p, x, c[0], &.{}, c[1]);
        }
        try count(p, x, args, 1);
        return try checks.builtinCall(p, x, c[0], &.{try checks.convert(p, args[0], try t.pointer(try t.withCv(.basic(.char), true, false)))}, c[1]);
    }
    if (names.overflow(word)) |w| {
        try count(p, x, args, 3);
        // `s` or `u`, what is done, and the width.
        const ty = suffixed(p, w[4..], w[0] == 's');
        const own: features.Builtin = switch (w[1]) {
            'a' => .__builtin_add_overflow,
            's' => .__builtin_sub_overflow,
            else => .__builtin_mul_overflow,
        };
        return try overflow.check(p, x, own, &.{ try checks.convert(p, args[0], ty), try checks.convert(p, args[1], ty), try checks.convert(p, args[2], try t.pointer(ty)) });
    }
    if (names.family(word)) |f| {
        const ty = suffixed(p, f[1], f[0][0] == 'c');
        switch (f[0][0]) {
            'c', 'b' => {
                try count(p, x, args, 1);
                return try own_(p, x, name, &.{try checks.convert(p, args[0], ty)}, if (f[0][0] == 'c') int else ty);
            },
            'r' => {
                try count(p, x, args, 2);
                return try own_(p, x, name, &.{ try checks.convert(p, args[0], ty), try checks.convert(p, args[1], ty) }, ty);
            },
            else => {
                try count(p, x, args, 4);
                var out: [4]u32 = undefined;
                for (args[0..3], out[0..3]) |a, *o| o.* = try checks.convert(p, a, ty);
                out[3] = try checks.convert(p, args[3], try t.pointer(ty));
                return try own_(p, x, name, &out, ty);
            },
        }
    }
    const b = std.meta.stringToEnum(names.Own, word) orelse return null;
    const size = t.sizeType();
    const any = try t.pointer(.basic(.void));
    switch (b) {
        .expect_with_probability => {
            try count(p, x, args, 3);
            return try checks.builtin(p, x, .__builtin_expect, args[0..2]);
        },
        .unpredictable, .frob_return_addr => {
            try count(p, x, args, 1);
            return u.tree(try checks.convert(p, args[0], if (b == .unpredictable) .basic(.long) else any)).*;
        },
        .inf => return try checks.builtin(p, x, .__builtin_huge_val, args),
        .inff => return try checks.builtin(p, x, .__builtin_huge_valf, args),
        .infl => return try checks.builtin(p, x, .__builtin_huge_vall, args),
        .finite, .finitef, .finitel => return try builtins.check(p, x, .__builtin_isfinite, args),
        .alloca_uninitialized => return try checks.builtin(p, x, .__builtin_alloca, args),
        .bcmp => return try checks.builtin(p, x, .__builtin_memcmp, args),
        .memcpy_inline => return try without(p, x, try checks.builtin(p, x, .__builtin_memcpy, args)),
        .memset_inline => return try without(p, x, try checks.builtin(p, x, .__builtin_memset, args)),
        .bzero => {
            try count(p, x, args, 2);
            return try without(p, x, try checks.builtin(p, x, .__builtin_memset, &.{ args[0], try exprs.integer(p, x.loc, 0, int), args[1] }));
        },
        .powi, .powif, .powil => {
            // compiler-rt has no function for those of IEEE that C could call.
            if (b == .powil and u.target.quadIsLong()) return try checks.callFunction(p, try declared(p, name, "__powieee128", "DDD"), args, x.loc);
            const real: types.Kind = if (b == .powi) .double else if (b == .powif) .float else .ldouble;
            const to: []const u8 = switch (if (real == .float) 32 else if (real == .double) 64 else u.target.longDoubleBits()) {
                32 => "__powisf2",
                64 => "__powidf2",
                80 => "__powixf2",
                else => "__powitf2",
            };
            return try checks.callFunction(p, try declared(p, name, to, if (real == .double) "ddi" else if (real == .float) "ffi" else "DDi"), args, x.loc);
        },
        .classify_type => {
            try count(p, x, args, 1);
            return u.tree(try exprs.integer(p, x.loc, classOf(p, try t.decay(u.tree(args[0]).ty)), int)).*;
        },
        .object_size, .dynamic_object_size => {
            try count(p, x, args, 2);
            const kind = try constant.unsigned(p, args[1]);
            if (kind > 3) return p.failAt(x.loc, "a number from 0 to 3 is expected here", none);
            _ = try checks.convert(p, args[0], try t.pointer(try t.withCv(.basic(.void), true, false)));
            const n: u64 = if (try pointed(p, args[0], 0)) |r| r.left(kind & 1 != 0) else if (kind & 2 != 0) 0 else std.math.maxInt(u64);
            const bits: u7 = @intCast(t.intBits(size));
            return u.tree(try exprs.integer(p, x.loc, n & ((@as(u128, 1) << bits) - 1), size)).*;
        },
        .alloca_with_align, .alloca_with_align_uninitialized => {
            try count(p, x, args, 2);
            const bits = try constant.unsigned(p, args[1]);
            if (bits < 8 or bits > 1 << 20 or !std.math.isPowerOfTwo(bits)) return p.failAt(x.loc, "the alignment, in bits, is a power of two from 8 on", none);
            return try own_(p, x, name, &.{ try checks.convert(p, args[0], size), try exprs.integer(p, x.loc, bits / 8, size) }, any);
        },
        .debugtrap => {
            try count(p, x, args, 0);
            return try own_(p, x, name, &.{}, .basic(.void));
        },
        .__clear_cache => {
            try count(p, x, args, 2);
            return try own_(p, x, name, &.{ try checks.convert(p, args[0], any), try checks.convert(p, args[1], any) }, .basic(.void));
        },
        .align_down, .align_up, .is_aligned => {
            try count(p, x, args, 2);
            const v = try convert_.rvalue(p, args[0]);
            const ty = u.tree(v).ty.bare();
            const is_pointer = t.kind(ty) == .pointer;
            if (!is_pointer and (!t.isInteger(ty) or t.kind(ty) == .bool or t.intBits(ty) > 64)) return p.failAt(x.loc, "a pointer or an integer is expected here", none);
            if (try number(p, args[1])) |n| if (n <= 0 or n > std.math.maxInt(i64) or !std.math.isPowerOfTwo(n)) return p.failAt(x.loc, "an alignment is a power of two", none);
            const to = if (is_pointer) size else ty;
            return try own_(p, x, name, &.{ v, try checks.convert(p, args[1], to) }, if (b == .is_aligned) .basic(.bool) else ty);
        },
        .setjmp, .longjmp => {
            const set = b == .setjmp;
            try count(p, x, args, if (set) 1 else 2);
            const place = try checks.convert(p, args[0], try t.pointer(any));
            if (set) return try own_(p, x, name, &.{place}, int);
            // As in GCC, only 1 comes out of the other one.
            if ((try number(p, args[1]) orelse 0) != 1) return p.failAt(x.loc, "the second argument of __builtin_longjmp is 1", none);
            return try own_(p, x, name, &.{place}, .basic(.void));
        },
        .dwarf_cfa, .stack_address => {
            try count(p, x, args, 0);
            return try own_(p, x, name, &.{}, any);
        },
        .flt_rounds => {
            try count(p, x, args, 0);
            return try own_(p, x, name, &.{}, int);
        },
        .readcyclecounter => {
            // x86_vectors.sig
            if (u.target.arch == .x86_64 or u.target.arch == .x86) return null;
            try count(p, x, args, 0);
            return try own_(p, x, name, &.{}, .basic(.ullong));
        },
        .isfpclass, .issignaling => {
            try count(p, x, args, if (b == .isfpclass) 2 else 1);
            const v = try builtins.number(p, args[0]);
            const mask = if (b == .isfpclass) try constant.unsigned(p, args[1]) else 1;
            if (mask > 0x3ff) return p.failAt(x.loc, "the kinds of numbers have 10 bits", none);
            return try own_(p, x, name, &.{ v, try exprs.integer(p, x.loc, mask, int) }, int);
        },
        .ms_va_start, .ms_va_end, .ms_va_copy => {
            // The parameter before `...` says nothing.
            const n: usize = if (b == .ms_va_end) 1 else 2;
            if (args.len != n and !(b == .ms_va_start and args.len == 1)) return p.failAt(x.loc, "this built-in function has another number of arguments", none);
            for (args[0..if (b == .ms_va_copy) 2 else 1]) |a| if (!variadic.isMs(p.u, a)) return p.failAt(x.loc, "a __builtin_ms_va_list is expected here", none);
            return try own_(p, x, name, args[0..if (b == .ms_va_copy) 2 else 1], .basic(.void));
        },
        .isinf_sign, .issubnormal, .iszero => {
            try count(p, x, args, 1);
            return try own_(p, x, name, &.{try builtins.number(p, args[0])}, int);
        },
    }
}

/// One that has code here. The callee is as `checks.builtinCall` makes it, with the name.
fn own_(p: *Parser, x: *const Tree, name: base.Sym, args: []const u32, result: Type) Error!Tree {
    const y = try checks.builtinCall(p, x, .gnu_function, args, result);
    p.u.tree(y.a).b = name;
    return y;
}
/// `y` for what it does.
fn without(p: *Parser, x: *const Tree, y: Tree) Error!Tree {
    var k = y;
    k.flags.checked = true;
    return .{ .op = .cast, .sub = @backingInt(unit.CastKind.c_style), .a = try p.make(k), .ty = .basic(.void), .loc = x.loc };
}

/// The function `to` of a library, which the program calls `name`. It is found by that name from now
/// on; the name `to` says nothing to the program.
fn declared(p: *Parser, name: base.Sym, to: []const u8, signature: []const u8) Error!u32 {
    const u = p.u;
    const t = &u.types;
    const global = unit.Unit.global;
    const old = u.named(global, name);
    if (old != none) return old;
    var kinds: [8]Type = undefined;
    const more = signature[signature.len - 1] == '.';
    const params = signature[1 .. signature.len - @intFromBool(more)];
    const scope = try u.newScope(.params, global, none);
    const mark = u.stack.len;
    for (params, kinds[0..params.len], 0..) |c, *k, i| {
        k.* = try letter(p, c);
        _ = try u.stack.add(try u.declare(.{ .kind = .parameter, .name = none, .loc = 0, .scope = scope, .ty = k.*, .a = @intCast(i) }));
    }
    const list = try u.popList(mark);
    const f = try u.declareUnnamed(.{
        .kind = .function,
        .name = try u.symbols.intern(to),
        .loc = 0,
        .scope = global,
        .ty = try t.func(try letter(p, signature[0]), kinds[0..params.len], .{ .variadic = more, .noexcept = true }),
        .x = try u.funcs.add(.{}),
        .flags = .{ .c_linkage = true, .noreturn = std.mem.endsWith(u8, to, "exit") or std.mem.endsWith(u8, to, "Exit") },
    });
    try decls.adoptParameters(p, f, .{ .params = list, .scope = scope }, false);
    try u.makeVisible(global, name, f);
    return f;
}
fn letter(p: *Parser, c: u8) Error!Type {
    const t = &p.u.types;
    if (c == 'a' and p.u.va_list == types.no_type) return p.fail("a va_list is expected here");
    return switch (c) {
        'v' => .basic(.void),
        'd' => .basic(.double),
        'f' => .basic(.float),
        'q' => try t.pointer(.basic(.void)),
        'p' => try t.pointer(try t.withCv(.basic(.void), true, false)),
        'a' => try t.decay(p.u.va_list),
        else => try builtins.typeOf(p, &.{ .name = "", .signature = "" }, c),
    };
}

/// The integer that `e` is, when it is a constant.
pub fn number(p: *Parser, e: u32) Error!?i128 {
    const log = p.u.log;
    const refused = log.refused;
    log.quiet += 1;
    defer {
        log.quiet -= 1;
        log.refused = refused;
    }
    const v = constant.value(p, convert_.rvalue(p, e) catch |x| return if (x == error.NoSpace) x else null) catch |x| return if (x == error.NoSpace) x else null;
    return if (v == .int) v.int else null;
}

/// GCC's numbers.
fn classOf(p: *const Parser, ty: Type) u32 {
    const u = p.u;
    return switch (u.types.kind(u.types.unatomic(ty))) {
        .void => 0,
        .pointer, .nullptr, .func => 5,
        .fp16, .float16, .bf16, .float, .double, .ldouble, .float128 => 8,
        .complex => 9,
        .record => if (u.classOf(u.classType(ty).?).key == .@"union") 13 else 12,
        else => 1,
    };
}

// ---- sizes of objects ----

/// `__builtin___X_chk`: the last argument is the size of what the first one points to. X itself is
/// called where nobody knows it, or where it is enough. Null: one that always looks.
fn checked(p: *Parser, x: *const Tree, plain: []const u8, args: []const u32) Error!?Tree {
    const Known = enum { memcpy, memmove, memset, mempcpy, strcpy, stpcpy, strcat, strncpy, stpncpy, strncat, strlcpy, strlcat };
    const which = std.meta.stringToEnum(Known, plain) orelse return null;
    const n: usize = switch (which) {
        .strcpy, .stpcpy, .strcat => 3,
        else => 4,
    };
    try count(p, x, args, n);
    if (try number(p, args[n - 1])) |room| {
        const bits: u7 = @intCast(p.u.types.intBits(p.u.types.sizeType()));
        const unknown = room < 0 or room == (@as(i128, 1) << bits) - 1;
        const fits = !unknown and switch (which) {
            .memcpy, .memmove, .memset, .mempcpy, .strncpy, .stpncpy => if (try number(p, args[2])) |k| k >= 0 and k <= room else false,
            else => false,
        };
        if (!unknown and !fits) return null;
    } else return null;
    var buf: [40]u8 = undefined;
    const name = try p.u.symbols.intern(std.fmt.bufPrint(&buf, "__builtin_{s}", .{plain}) catch return error.NoSpace);
    const rest = args[0 .. n - 1];
    if (std.meta.stringToEnum(features.Builtin, p.u.text(name))) |b| return try checks.builtin(p, x, b, rest);
    return try builtins.libraryCall(p, x, name, rest) orelse try call(p, x, name, rest);
}

/// An object whose size is known, how far into it something is, and the same for the member or
/// array that it is in.
const Room = struct {
    size: i64,
    at: i64 = 0,
    part: i64,
    part_at: i64 = 0,

    fn left(r: Room, part: bool) u64 {
        const n = if (part) r.part -| r.part_at else r.size -| r.at;
        return if (r.at < 0 or r.part_at < 0 or n < 0) 0 else @intCast(n);
    }
    fn moved(r: Room, n: i128, size: u64) Room {
        const most = std.math.maxInt(i64);
        const by: i64 = @intCast(std.math.clamp(n *| size, -most, most));
        return .{ .size = r.size, .at = r.at +| by, .part = r.part, .part_at = r.part_at +| by };
    }
};

fn whole(p: *Parser, ty: Type, where: u32) Error!?Room {
    const u = p.u;
    switch (u.types.kind(ty)) {
        .func, .void, .lref, .rref => return null,
        .array => if (u.types.node(ty).flags.unknown) return null,
        .record => if (!u.classOf(u.classType(ty).?).complete) return null,
        else => {},
    }
    const n = std.math.cast(i64, (try layout.sizeOf(u, ty, where)).size) orelse return null;
    return .{ .size = n, .part = n };
}

/// What the settled `e`, a pointer or an array, points to.
fn pointed(p: *Parser, e: u32, depth: u32) Error!?Room {
    if (depth > 50) return null;
    const u = p.u;
    const t = &u.types;
    const x = u.tree(e).*;
    if (t.kind(x.ty) == .array) return if (x.category == .prvalue) null else object(p, e, depth);
    switch (x.op) {
        .paren => return pointed(p, x.a, depth + 1),
        .cast => {
            const from = u.tree(x.a).*;
            return switch (t.kind(from.ty)) {
                .array => object(p, x.a, depth + 1),
                // From an lvalue: it is read from a variable.
                .pointer => if (from.category == .prvalue) pointed(p, x.a, depth + 1) else null,
                else => null,
            };
        },
        .unary => return if (x.sub == @backingInt(Kind.amp)) object(p, x.a, depth + 1) else null,
        .binary => {
            const op: Kind = @fromBackingInt(x.sub);
            if (op != .plus and op != .minus) return null;
            const a_first = isAddress(t, u.tree(x.a).ty);
            const pointer = if (a_first) x.a else x.b;
            if (!isAddress(t, u.tree(pointer).ty) or (op == .minus and !a_first)) return null;
            const n = try number(p, if (a_first) x.b else x.a) orelse return null;
            const r = try pointed(p, pointer, depth + 1) orelse return null;
            const to = t.pointee(try t.decay(u.tree(pointer).ty));
            const size = if (t.kind(to) == .void or t.kind(to) == .func) 1 else (try layout.sizeOf(u, to, x.loc)).size;
            return r.moved(if (op == .plus) n else -n, size);
        },
        else => return null,
    }
}
fn isAddress(t: *const types.Types, ty: Type) bool {
    return t.kind(ty) == .pointer or t.kind(ty) == .array;
}

/// Whether the last member of the class is an array that does not say how many it has.
fn endsOpen(u: *const unit.Unit, class: u32) bool {
    const fields = u.fieldsOf(class);
    if (fields.len == 0) return false;
    const ty = u.decl(fields[fields.len - 1]).ty;
    return u.types.kind(ty) == .array and u.types.node(ty).flags.unknown;
}

/// The object that the settled lvalue `e` is.
fn object(p: *Parser, e: u32, depth: u32) Error!?Room {
    if (depth > 50) return null;
    const u = p.u;
    const t = &u.types;
    const x = u.tree(e).*;
    switch (x.op) {
        .paren => return object(p, x.a, depth + 1),
        .name => {
            const d = u.decl(x.a);
            // Another definition of a weak one may be larger.
            if (d.kind != .variable or d.flags.weak) return null;
            // One with a value for the array at its end is larger than its type.
            if (u.classType(d.ty)) |c| if (endsOpen(u, c)) return null;
            return whole(p, d.ty, x.loc);
        },
        .string, .compound_literal => return whole(p, x.ty, x.loc),
        .unary => return if (x.sub == @backingInt(Kind.star)) pointed(p, x.a, depth + 1) else null,
        .index => {
            const a_first = isAddress(t, u.tree(x.a).ty);
            const n = try number(p, if (a_first) x.b else x.a) orelse return null;
            const r = try pointed(p, if (a_first) x.a else x.b, depth + 1) orelse return null;
            return r.moved(n, (try layout.sizeOf(u, x.ty, x.loc)).size);
        },
        .member => {
            if (x.flags.set or u.decl(x.b).kind != .field or u.fieldOf(x.b).is_bits) return null;
            const outer = u.tree(x.a).ty;
            const class = u.classType(t.cvOf(if (x.flags.arrow) t.pointee(outer) else outer)) orelse return null;
            const r = try (if (x.flags.arrow) pointed(p, x.a, depth + 1) else object(p, x.a, depth + 1)) orelse return null;
            const ty = u.decl(x.b).ty;
            const at = r.moved(try builtins.offsetIn(p, class, x.b, x.loc), 1).at;
            // The array at the end has what is left of the object.
            if (t.kind(ty) == .array and t.node(ty).flags.unknown) return .{ .size = r.size, .at = at, .part = r.size -| at };
            const own = try whole(p, ty, x.loc) orelse return null;
            return .{ .size = r.size, .at = at, .part = own.size };
        },
        else => return null,
    }
}

// ---- constants ----

pub fn value(r: *constant.Runner, i: u32, x: *const Tree) Error!constant.Value {
    const u = r.p.u;
    const args = u.list(x.b);
    const word = u.text(u.tree(x.a).b)["__builtin_".len..];
    const refuse = "this built-in function is no constant";
    if (names.family(word)) |f| {
        if (f[0][0] == 'a' or f[0][0] == 's') return r.fail(i, refuse);
        const v = try r.eval(args[0]);
        if (v != .int) return r.fail(i, refuse);
        const bits: u7 = @intCast(u.types.intBits(u.tree(args[0]).ty));
        const mask = (@as(u128, 1) << bits) - 1;
        const n = @as(u128, @bitCast(v.int)) & mask;
        switch (f[0][0]) {
            'c' => {
                // The bits below the sign that are like it.
                const like = if (v.int < 0) ~n & mask else n;
                return .{ .int = @as(i128, bits) - 1 - (128 - @as(i128, @clz(like))) };
            },
            'b' => return .{ .int = @intCast(@bitReverse(n) >> @intCast(128 - @as(u8, bits))) },
            else => {
                const by = try r.eval(args[1]);
                if (by != .int) return r.fail(i, refuse);
                const k: u7 = @intCast(@mod(by.int, @as(i128, bits)));
                const left = if (std.mem.eql(u8, f[0], "rotateleft")) k else @as(u7, @intCast((@as(u8, bits) - k) % bits));
                return .{ .int = @intCast(((n << left) | (n >> (bits - left))) & mask) };
            },
        }
    }
    switch (std.meta.stringToEnum(names.Own, word).?) {
        .align_down, .align_up, .is_aligned => |b| {
            const v = try r.eval(args[0]);
            const a = try r.eval(args[1]);
            if (v != .int or a != .int or a.int <= 0) return r.fail(i, refuse);
            const over = @mod(v.int, a.int);
            return .{ .int = switch (b) {
                .is_aligned => @intFromBool(over == 0),
                .align_down => v.int - over,
                else => constant.wrap(r.p, x.ty, if (over == 0) v.int else v.int - over + a.int),
            } };
        },
        .isinf_sign, .issubnormal, .iszero => |b| {
            const v = try r.eval(args[0]);
            if (v != .real) return r.fail(i, refuse);
            const n = v.real;
            return .{ .int = switch (b) {
                .isinf_sign => if (!std.math.isInf(n)) 0 else if (n < 0) -1 else 1,
                .iszero => @intFromBool(n == 0),
                else => @intFromBool(n != 0 and @abs(n) < builtins.smallest(r.p, u.tree(args[0]).ty)),
            } };
        },
        else => return r.fail(i, refuse),
    }
}

// ---- code ----

pub fn code(l: *Lower, i: u32, x: *const Tree) lower.Error!Value {
    const u = l.u;
    const args = u.list(x.b);
    const word = u.text(u.tree(x.a).b)["__builtin_".len..];
    if (names.family(word)) |f| {
        const v = (try l.expr(args[0])).v;
        const t = l.repOf(u.tree(args[0]).ty).int.ty;
        switch (f[0][0]) {
            'c' => {
                // The bits like the sign: those of the number where they are zeros. One more makes
                // sure of a 1.
                const like = try l.bin(.xor, t, v, try l.binc(.sar, t, v, t.bits() - 1));
                const n = try gen_expr.leadingZeros(l, t, try l.binc(.@"or", t, try l.binc(.shl, t, like, 1), 1));
                return .{ .v = if (t == .i64) try l.conv(.trunc, .i32, .i64, n) else n };
            },
            'b' => return .{ .v = try reversed(l, t, v) },
            'r' => {
                const by = (try l.expr(args[1])).v;
                const mask = t.bits() - 1;
                const a = try l.binc(.@"and", t, by, mask);
                const b = try l.binc(.@"and", t, try l.un(.neg, t, by), mask);
                const left = std.mem.eql(u8, f[0], "rotateleft");
                return .{ .v = try l.bin(.@"or", t, try l.bin(if (left) .shl else .shr, t, v, a), try l.bin(if (left) .shr else .shl, t, v, b)) };
            },
            else => {
                const b = (try l.expr(args[1])).v;
                const in = (try l.expr(args[2])).v;
                const p = (try l.expr(args[3])).v;
                const up = f[0][0] == 'a';
                const s = try l.bin(if (up) .add else .sub, t, v, b);
                const r = try l.bin(if (up) .add else .sub, t, s, in);
                const c1 = if (up) try l.cmp(.ult, t, s, v) else try l.cmp(.ult, t, v, b);
                const c2 = if (up) try l.cmp(.ult, t, r, s) else try l.cmp(.ult, t, s, in);
                const c = try l.bin(.@"or", .i8, c1, c2);
                try l.store(t, .{ .p = p }, if (t == .i8) c else try l.conv(.zext, t, .i8, c), false);
                return .{ .v = r };
            },
        }
    }
    switch (std.meta.stringToEnum(names.Own, word).?) {
        .alloca_with_align, .alloca_with_align_uninitialized => {
            const n = (try l.expr(args[0])).v;
            const bytes = (try l.m.tryValue(args[1])).?;
            return .{ .v = try l.allocate(n, @intCast(@max(16, bytes.int))) };
        },
        .setjmp => return state.setJump(l, i, args[0]),
        .longjmp => return state.longJump(l, i, args[0]),
        .dwarf_cfa => return state.frameStart(l, i),
        .stack_address => return .{ .v = try l.stackPointer() },
        .flt_rounds => return state.rounding(l, i),
        .readcyclecounter => return state.cycles(l, i),
        .isfpclass, .issignaling => return state.isClass(l, i, args[0], @intCast((try l.m.tryValue(args[1])).?.int)),
        .ms_va_start => {
            try variadic.startMs(l, i, args[0]);
            return .none;
        },
        .ms_va_copy => {
            const from = (try l.place(args[1])).ref;
            const to = (try l.place(args[0])).ref;
            try l.store(.i64, to, try l.load(.i64, from, false), false);
            return .none;
        },
        .ms_va_end => {
            try l.discard(args[0]);
            return .none;
        },
        .debugtrap => {
            _ = try l.blob(switch (l.m.arch) {
                .x86_64, .x86 => "\tint3\n",
                .aarch64 => "\tbrk #0xf000\n",
                .arm, .thumb => "\tbkpt #0\n",
                .riscv64, .riscv32 => "\tebreak\n",
                .loongarch64, .loongarch32 => "\tbreak 0\n",
                .mips, .mipsel, .mips64, .mips64el => "\tbreak\n",
                .powerpc, .powerpc64, .powerpc64le => "\ttrap\n",
                .s390x => "\t.short 1\n",
                .sparc64, .sparc => "\tta 1\n",
                .m68k => "\ttrap #15\n",
                .wasm32, .wasm64 => "\tunreachable\n",
                .avr => "\tbreak\n",
                .bpfel, .bpfeb => return l.no(i, "there is no instruction for debuggers on this processor"),
            }, &.{}, .{});
            return .none;
        },
        .__clear_cache => {
            switch (l.m.arch) {
                // They look themselves.
                .x86_64, .x86, .wasm32, .wasm64, .avr, .bpfel, .bpfeb => {
                    for (args) |a| try l.discard(a);
                    return .none;
                },
                else => {},
            }
            const a = try l.expr(args[0]);
            const b = try l.expr(args[1]);
            return l.callNamed("__clear_cache", .none, &.{ a, b }, &.{ l.ptrRep(), l.ptrRep() });
        },
        .align_down, .align_up, .is_aligned => |b| {
            const v = (try l.expr(args[0])).v;
            const a = (try l.expr(args[1])).v;
            const n = l.repOf(u.tree(args[0]).ty).int;
            const t = n.ty;
            if (n.bits != t.bits()) return l.no(i, "this function for integers of this width is not supported yet");
            const mask = try l.binc(.sub, t, a, 1);
            if (b == .is_aligned) return .{ .v = try l.cmpc(.eq, t, try l.bin(.@"and", t, v, mask), 0) };
            const from = if (b == .align_up) try l.bin(.add, t, v, mask) else v;
            return .{ .v = try l.bin(.@"and", t, from, try l.un(.not, t, mask)) };
        },
        .isinf_sign, .issubnormal, .iszero => |b| {
            const ty = u.tree(args[0]).ty;
            const v = try l.expr(args[0]);
            if (b == .iszero) return builtins.asInt(l, try builtins.holds(l, .equal_equal, ty, v, 0));
            if (b == .issubnormal) {
                const least = builtins.smallest(l.p, ty);
                const small = try l.bin(.@"and", .i8, try builtins.holds(l, .greater, ty, v, -least), try builtins.holds(l, .less, ty, v, least));
                return builtins.asInt(l, try l.bin(.@"and", .i8, small, try builtins.holds(l, .bang_equal, ty, v, 0)));
            }
            const inf = std.math.inf(f128);
            const down = try l.sel(.i32, try builtins.holds(l, .equal_equal, ty, v, -inf), try l.con(.i32, -1), try l.con(.i32, 0));
            return .{ .v = try l.sel(.i32, try builtins.holds(l, .equal_equal, ty, v, inf), try l.con(.i32, 1), down) };
        },
        // `call` made something else of them.
        else => return error.Unsupported,
    }
}

/// The lowest bit first.
fn reversed(l: *Lower, t: Ty, v0: V) lower.Error!V {
    var v = v0;
    for ([_]i64{ 0x5555_5555_5555_5555, 0x3333_3333_3333_3333, 0x0f0f_0f0f_0f0f_0f0f }, 0..) |mask, k| {
        const n = @as(i64, 1) << @intCast(k);
        const m = try l.con(t, mask);
        const up = try l.binc(.shl, t, try l.bin(.@"and", t, v, m), n);
        v = try l.bin(.@"or", t, up, try l.bin(.@"and", t, try l.binc(.shr, t, v, n), m));
    }
    return switch (t) {
        .i8 => v,
        .i16 => l.bin(.@"or", t, try l.binc(.shl, t, v, 8), try l.binc(.shr, t, v, 8)),
        else => l.un(.bswap, t, v),
    };
}

test {
    _ = @import("gnu_test.sig");
}
