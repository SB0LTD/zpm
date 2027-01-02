//! @zpm/cxx: functions of our own headers that are a few machine instructions (`arm_neon.h`):
//! declarations whose assembly label is a recipe. `machine.sig` of @zpm/opt says what is in one and
//! builds it; here are the arguments and results as C++ has them, and vectors that move as a whole.

const std = @import("std");
const opt = @import("opt");
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const x86_vectors = @import("x86_vectors.sig");
const lower = @import("lower.sig");
const lex = @import("lex.sig");
const sve = @import("sve.sig");

const none = base.none;
const Error = lower.Error;
const Type = types.Type;
const Lower = lower.Lower;
const Ref = lower.Ref;
const Value = lower.Value;
const at = lower.at;
const V = opt.ir.V;
const machine = opt.machine;

/// The recipe of the function `d`, if it has one.
pub fn of(u: *const unit.Unit, d: u32) ?[]const u8 {
    const name = u.decl(d).asm_name;
    return if (name == none) null else machine.recipeOf(u.text(name));
}

/// Whether there are registers, and instructions of a table here, for vectors.
fn hasVectors(l: *const Lower) bool {
    if (l.isBig()) return false;
    return switch (l.m.arch) {
        .aarch64 => !l.m.o.general_only,
        .wasm32, .wasm64, .arm, .thumb => l.m.cpu.?.vectors,
        else => false,
    };
}

/// How the vectors in a `ty` are copied where they have registers: a vector as one, a class whose
/// only member is an array of them (`int8x16x3_t`) one after the other. The optimizer keeps a variable
/// in registers only if all of its accesses are alike.
pub fn wordOf(l: *Lower, ty: Type) Error!?opt.ir.Ty {
    if (!hasVectors(l)) return null;
    const u = l.u;
    var x = ty;
    if (u.types.kind(ty) == .record) {
        const c = u.classType(ty) orelse return null;
        if (u.basesOf(c).len != 0) return null;
        const fields = u.fieldsOf(c);
        if (fields.len != 1 or !lower.isMember(u, fields[0])) return null;
        x = u.decl(fields[0]).ty;
        if (u.types.kind(x) == .array) x = u.types.node(x).a;
    }
    if (u.types.kind(x) != .vector) return null;
    const size = try l.sizeOf(x);
    if (try l.sizeOf(ty) > 64) return null;
    return switch (size) {
        8 => .f64,
        16 => .v16i8,
        else => null,
    };
}

/// Copies an object of type `ty` that consists of whole vectors; false: it does not.
pub fn copy(l: *Lower, ty: Type, to: Ref, from: Ref, size: u64) Error!bool {
    if (try x86_vectors.copy(l, ty, to, from, size, ty.is_volatile)) return true;
    if (l.m.o.strict_align) return false;
    const w = try wordOf(l, ty) orelse return false;
    if (size % w.size() != 0) return false;
    const n: usize = @intCast(size / w.size());
    // All reads first: the two may be the same object.
    var v: [8]V = undefined;
    for (v[0..n], 0..) |*x, k| x.* = try l.load(w, at(from, @intCast(k * w.size())), ty.is_volatile);
    for (v[0..n], 0..) |x, k| try l.store(w, at(to, @intCast(k * w.size())), x, ty.is_volatile);
    return true;
}

/// The call `i` of the function `f` with the recipe `recipe`. `into`: where an object goes.
pub fn call(l: *Lower, i: u32, f: u32, recipe: []const u8, list: u32, into: ?Ref) Error!Value {
    if (l.isBig()) return l.no(i, "a function that is vector instructions is not supported with the highest byte first");
    if (l.m.arch == .aarch64 and recipe.len != 0 and recipe[0] == '~') return sve.call(l, i, f, recipe[1..], list, into);
    return switch (l.m.arch) {
        .aarch64 => if (hasVectors(l)) callOf(opt.arm64.vector, l, i, f, recipe, list, into) else l.no(i, "a function that is vector instructions, and the target or the options allow only general registers"),
        .arm, .thumb => if (l.m.cpu.?.vectors) callOf(opt.arm32.vector, l, i, f, recipe, list, into) else l.no(i, "a function that is vector instructions needs a processor with NEON"),
        .wasm32, .wasm64 => if (l.m.cpu.?.vectors) callOf(opt.wasm.vector, l, i, f, recipe, list, into) else l.no(i, "a function that is vector instructions needs the feature simd128"),
        else => l.no(i, "a function that is machine instructions is not supported yet on this processor"),
    };
}
fn callOf(comptime P: type, l: *Lower, i: u32, f: u32, recipe: []const u8, list: u32, into: ?Ref) Error!Value {
    const u = l.u;
    const fty = u.decl(f).ty;
    const params = u.types.params_of(fty);
    const xs = u.list(list);
    if (xs.len != params.len) return error.Unsupported;
    var args: [machine.max_args]machine.Arg = undefined;
    var n: usize = 0;
    var e: machine.For(P) = .{ .f = l.f, .args = &.{} };
    for (xs, params) |x, ty| {
        const v: Value = if (l.isObject(ty)) blk: {
            const r = try l.tempFor(ty);
            try l.make(x, r, ty.bare());
            break :blk .{ .at = r };
        } else try l.expr(x);
        switch (v) {
            .none => return error.Unsupported,
            .v => |y| {
                if (n == args.len) return error.Unsupported;
                args[n] = .{ .v = y, .imm = l.f.constOf(y) };
                if (u.types.isInteger(ty)) if (try l.m.tryValue(x)) |c| if (c == .int) {
                    const k: i64 = @truncate(c.int);
                    args[n].imm = k;
                };
                n += 1;
            },
            // __int128 as a polynomial
            .pair => |p| {
                if (n == args.len) return error.Unsupported;
                const lo = try e.coerce(l, p[0], .d);
                const hi = try e.coerce(l, p[1], .d);
                args[n] = .{ .v = try l.add(.{ .op = .machine, .ty = .v16i8, .a = lo, .b = hi, .imm = P.join_halves }) };
                n += 1;
            },
            .at => |r| {
                const w = try wordOf(l, ty) orelse return l.no(i, "an argument of this type is not supported here");
                const size = try l.sizeOf(ty);
                var off: u64 = 0;
                while (off < size) : (off += w.size()) {
                    if (n == args.len) return error.Unsupported;
                    args[n] = .{ .v = try l.load(w, at(r, @intCast(off)), false) };
                    n += 1;
                }
            },
        }
    }
    e.args = args[0..n];
    var out: [machine.max_results]V = undefined;
    const got = e.build(l, recipe, &out) catch |err| {
        if (err != error.Unsupported) return err;
        const text = try l.m.fmtText("'{{s}}' is not supported with {s}", .{e.problem});
        const loc = u.tree(i).loc;
        return l.m.fail(if (loc != 0) loc else l.loc, text, u.decl(f).name);
    };
    const rt = u.types.node(fty).a;
    const rep = l.repOf(rt);
    if (rep == .none) return .none;
    if (got == 0) return error.Unsupported;
    switch (rep) {
        .int => |n_| {
            const x = try e.coerce(l, out[0], if (n_.ty == .i64) .x else .w);
            return .{ .v = if (n_.ty.size() < 4) try l.conv(.trunc, n_.ty, .i32, x) else x };
        },
        .flt => |t| return .{ .v = try e.coerce(l, out[0], if (t == .f64) .d else .s) },
        .half => return .{ .v = try l.conv(.trunc, .i16, .i32, try e.coerce(l, out[0], .w)) },
        .wide => {
            const t = try l.temp(16, 16);
            try l.store(.v16i8, t, try e.coerce(l, out[0], .q), false);
            return l.readRep(rep, t, false);
        },
        .mem => {
            const w = try wordOf(l, rt) orelse return l.no(i, "a result of this type is not supported here");
            if (got * w.size() != try l.sizeOf(rt)) return error.Unsupported;
            const dst = into orelse try l.tempFor(rt);
            for (out[0..got], 0..) |v, k| try l.store(w, at(dst, @intCast(k * w.size())), try e.coerce(l, v, if (w == .f64) .d else .q), false);
            return .{ .at = dst };
        },
        else => return error.Unsupported,
    }
}

/// An operator on two whole vectors in one or two instructions; null: element by element.
/// `lanes` of `rep` each, `size` bytes in all.
pub fn binary(l: *Lower, k: lex.Kind, rep: lower.Rep, lanes: u32, size: u64, x: Ref, y: Ref) Error!?Value {
    const wasm = l.m.arch.isWasm();
    if (!hasVectors(l) or l.m.o.strict_align or lanes < 2 or (size != 16 and (size != 8 or wasm))) return null;
    const float = rep == .flt;
    var signed = true;
    switch (rep) {
        .int => |i| {
            if (i.bits != i.ty.bits() or i.bits * lanes != size * 8) return null;
            signed = i.signed;
        },
        .flt => {},
        else => return null,
    }
    var buf: [48]u8 = undefined;
    if (wasm) {
        const op: []const u8 = switch (k) {
            .plus => "add",
            .minus => "sub",
            .star => "mul",
            .slash => "div",
            .amp => "and",
            .pipe => "or",
            .caret => "xor",
            .equal_equal => "eq",
            .bang_equal => "ne",
            .less => "lt",
            .greater => "gt",
            .less_equal => "le",
            .greater_equal => "ge",
            else => return null,
        };
        return try run(l, ofWasm(&buf, op, float, signed, size / lanes) orelse return null, .v16i8, x, y);
    }
    var turned = false;
    var not = false;
    const name: []const u8 = switch (k) {
        .plus => if (float) "fadd" else "add",
        .minus => if (float) "fsub" else "sub",
        .star => if (float) "fmul" else if (size / lanes == 8) return null else "mul",
        .slash => if (float) "fdiv" else return null,
        .amp => "and",
        .pipe => "orr",
        .caret => "eor",
        .equal_equal => if (float) "fcmeq" else "cmeq",
        .bang_equal => blk: {
            not = true;
            break :blk if (float) "fcmeq" else "cmeq";
        },
        .greater => if (float) "fcmgt" else if (signed) "cmgt" else "cmhi",
        .greater_equal => if (float) "fcmge" else if (signed) "cmge" else "cmhs",
        .less => blk: {
            turned = true;
            break :blk if (float) "fcmgt" else if (signed) "cmgt" else "cmhi";
        },
        .less_equal => blk: {
            turned = true;
            break :blk if (float) "fcmge" else if (signed) "cmge" else "cmhs";
        },
        else => return null,
    };
    const bits = k == .amp or k == .pipe or k == .caret;
    if (bits and float) return null;
    // Of numbers of 64 bits 32-bit ARM adds and subtracts integers; it divides nothing.
    if (l.m.arch.isArm() and (k == .slash or (size / lanes == 8 and !bits and (float or (k != .plus and k != .minus))))) return null;
    const w: opt.ir.Ty = if (size == 8) .f64 else .v16i8;
    const recipe = std.fmt.bufPrint(&buf, "{s}.{d}{s} {s}{s}", .{
        name,
        if (bits) size else lanes,
        if (bits) "b" else switch (size / lanes) {
            1 => "b",
            2 => "h",
            4 => "s",
            else => "d",
        },
        if (turned) "1 0" else "0 1",
        if (!not) "" else if (size == 8) ";not.8b a" else ";not.16b a",
    }) catch return null;
    return try run(l, recipe, w, x, y);
}
/// `recipe` with the vectors at `x` and `y`.
fn run(l: *Lower, recipe: []const u8, w: opt.ir.Ty, x: Ref, y: Ref) Error!Value {
    const args = [2]machine.Arg{ .{ .v = try l.load(w, x, false) }, .{ .v = try l.load(w, y, false) } };
    return switch (l.m.arch) {
        .aarch64 => try twoOf(opt.arm64.vector, l, recipe, &args, w),
        .arm, .thumb => try twoOf(opt.arm32.vector, l, recipe, &args, w),
        else => try twoOf(opt.wasm.vector, l, recipe, &args, w),
    };
}
fn twoOf(comptime P: type, l: *Lower, recipe: []const u8, args: []const machine.Arg, w: opt.ir.Ty) Error!Value {
    var e: machine.For(P) = .{ .f = l.f, .args = args };
    var out: [machine.max_results]V = undefined;
    if (try e.build(l, recipe, &out) != 1) return error.Unsupported;
    const t = try l.temp(w.size(), 16);
    try l.store(w, t, out[0], false);
    return .{ .at = t };
}

/// The instruction of WebAssembly for an operator on lanes of `size` bytes, which gives all bits set or
/// none where two are compared.
fn ofWasm(buf: []u8, op: []const u8, float: bool, signed: bool, size: u64) ?[]const u8 {
    const eql = std.mem.eql;
    for ([_][]const u8{ "and", "or", "xor" }) |x| if (eql(u8, op, x)) return if (float) null else std.fmt.bufPrint(buf, "v128.{s} 0 1", .{op}) catch null;
    const compares = for ([_][]const u8{ "lt", "gt", "le", "ge" }) |x| {
        if (eql(u8, op, x)) break true;
    } else false;
    if (!float and (eql(u8, op, "div") or (eql(u8, op, "mul") and size == 1) or (compares and size == 8 and !signed))) return null;
    return std.fmt.bufPrint(buf, "{s}{d}x{d}.{s}{s} 0 1", .{
        if (float) "f" else "i", 8 * size, 16 / size, op, if (float or !compares) "" else if (signed) "_s" else "_u",
    }) catch null;
}
