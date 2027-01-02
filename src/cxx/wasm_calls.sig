//! @zpm/cxx: functions on WebAssembly. A function has a type there, and the engine refuses a call
//! with another one. So parameters have types and no places; what is behind `...` is in memory of
//! the caller, and the last parameter is its address; every function this file names gets its type
//! noted, also when it is never called. As for C (cfront/Lower.sig in Sig).
//!
//! C++ needs less than C here: every function has a prototype. The types are those of the ABI:
//! constructors and destructors give back the object's address, only deleting destructors nothing.

const std = @import("std");
const opt = @import("opt");
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const lower = @import("lower.sig");
const module = @import("module.sig");
const cpu = @import("cpu.sig");
const gen_unwind = @import("gen_unwind.sig");
const gen_virtual = @import("gen_virtual.sig");

const cabi = opt.cabi;
const V = opt.ir.V;
const Ty = opt.ir.Ty;
const Loc = opt.ir.Loc;
const none = base.none;
const Type = types.Type;
const Lower = lower.Lower;
const Error = lower.Error;
const Ref = lower.Ref;
const Rep = lower.Rep;
const Value = lower.Value;
const Arg = lower.Arg;
const Module = module.Module;
const Global = module.Global;
const Val = cpu.Val;
const Signature = cpu.Signature;

/// What is known of the engine; null: this is another processor.
pub fn facts(m: *const Module) ?*const cpu.Wasm {
    const c = m.cpu orelse return null;
    return if (c.wasm) |*w| w else null;
}
/// `name` as the assembler wants it.
fn nameOf(m: *Module, link: []const u8) Error![]const u8 {
    return m.syms.at(try m.symNamed(link, false)).text;
}

/// An address.
pub fn addressVal(m: *const Module) Val {
    return if (m.wordSize() == 8) .i64 else .i32;
}
fn partVal(part: cabi.Part) Val {
    const float = @as(Loc, @bitCast(part.loc)).kind == .sse;
    if (float and part.size == 16) return .v128;
    return if (part.size <= 4) (if (float) .f32 else .i32) else if (float) .f64 else .i64;
}

// ---- the types of functions ----

/// Notes the type of the function that has just been made from its parameters and its result.
pub fn define(l: *Lower) Error!void {
    const w = facts(l.m) orelse return;
    const f = l.f;
    var n: u32 = 0;
    var x = f.blocks[0].first;
    while (x != none) : (x = f.insts[x].next) if (f.insts[x].op == .param) {
        n = @max(n, @as(Loc, @bitCast(f.insts[x].aux)).n + 1);
    };
    const vals = try l.m.work.take(Val, n);
    @memset(vals, .i32);
    x = f.blocks[0].first;
    while (x != none) : (x = f.insts[x].next) if (f.insts[x].op == .param) {
        vals[@as(Loc, @bitCast(f.insts[x].aux)).n] = switch (f.insts[x].ty) {
            .i64 => .i64,
            .f32 => .f32,
            .f64 => .f64,
            .v2i64 => .v128,
            else => .i32,
        };
    };
    const own: Signature = .{ .params = vals, .ret = if (l.ret.kind == .parts) partVal(l.ret.parts[0]) else null };
    const known = try w.sign(l.m.cpu.?.ctx, try nameOf(l.m, l.g.link), own, true);
    if (!std.mem.eql(Val, own.params, known.params) or !std.meta.eql(own.ret, known.ret)) return l.m.fail(l.loc, "'{s}' is called above with other types than it has; WebAssembly needs the same ones", try l.u.symbols.intern(l.g.link));
}

/// Notes the type of a function of the library that is only pointed at.
pub fn library(m: *Module, name: []const u8, params: []const Val, ret: ?Val) Error!void {
    const w = facts(m) orelse return;
    _ = try w.sign(m.cpu.?.ctx, name, .{ .params = params, .ret = ret }, false);
}

/// Notes the type of `g`, a function that is defined elsewhere, or (`here`) another name of one here.
pub fn declare(m: *Module, g: *const Global, here: bool) Error!void {
    const w = facts(m) orelse return;
    const mark = m.work.pos;
    defer m.work.pos = mark;
    _ = try w.sign(m.cpu.?.ctx, try nameOf(m, g.link), try declared(m, g), here);
}

/// A function of registers.sig, which has no instructions to look at: its type.
pub fn defineNaked(m: *Module, g: *const Global) Error!Signature {
    const w = facts(m) orelse return error.Unsupported;
    return w.sign(m.cpu.?.ctx, try nameOf(m, g.link), try declared(m, g), true);
}

/// From the declaration alone, in the order of `Lower.parametersOf`.
fn declared(m: *Module, g: *const Global) Error!Signature {
    const u = m.u;
    switch (g.what) {
        .function, .thunk => {},
        .thread_wrapper => return .{ .params = &.{}, .ret = addressVal(m) },
        .thread_init => return .{ .params = &.{} },
        else => return error.Unsupported,
    }
    const d = g.decl;
    const ty = u.decl(d).ty;
    var l: Lower = .{
        .m = m,
        .p = m.p,
        .u = u,
        // Nothing here makes code.
        .f = undefined,
        .ptr = .int(m.wordSize()),
        .g = g,
        .abi = m.abi,
        .loc = u.decl(d).loc,
    };
    const role = u.funcOf(d).role;
    const special = role == .constructor or role == .destructor;
    const result: cabi.Type = if (!special) (try l.resultOf(u.types.node(ty).a)).t else try l.abiRep(if (l.returnsThis(d, g.variant)) l.ptrRep() else .none, 0);
    var s = l.newState(false);
    const r = s.ret(result);
    const params = u.types.params_of(ty);
    var vals: base.List(Val) = try .init(&m.work, 2 * params.len + 4);
    const address = addressVal(m);
    if (r.kind == .pointer) _ = try vals.add(address);
    if (lower.hasThis(u, d)) _ = try vals.add(address);
    if (try gen_virtual.takesVtt(&l, d, g.variant)) _ = try vals.add(address);
    for (params) |q| {
        const p = s.arg(try l.paramType(q), true);
        for (p.slice()) |part| _ = try vals.add(partVal(part));
    }
    if (u.types.node(ty).flags.variadic) _ = try vals.add(address);
    return .{ .params = vals.slice(), .ret = if (r.kind == .parts) partVal(r.parts[0]) else null };
}

// ---- calls ----

/// One part of an argument as a value.
fn partOf(l: *Lower, a: *const Arg, p: *const cabi.Pass, index: usize) Error!V {
    if (p.kind != .pointer) return l.partOf(a.x, a.ty, p.parts[index], a.t.size, index);
    // The callee may write there.
    const c = try l.temp(a.t.size, @min(16, a.t.alignment));
    switch (a.x) {
        .at => |from| try l.copy(c, from, a.t.size),
        else => return error.Unsupported,
    }
    return l.addr(c);
}

/// `Lower.call`.
pub fn call(l: *Lower, target: lower.Target, vararg: bool, rep: Rep, rt: cabi.Type, args: []const Arg, noreturn_: bool, into: ?Ref) Error!Value {
    const m = l.m;
    const w = facts(m) orelse return error.Unsupported;
    const throws = !l.nothrow and gen_unwind.on(l);
    l.nothrow = false;
    var s = l.newState(vararg);
    const r = s.ret(rt);
    const number = rep == .int or rep == .flt;
    // A pointer, or a number that may have two parts.
    const room = 2 * args.len + 3;
    var list: base.List([2]u32) = try .init(&m.work, room);
    var vals: base.List(Val) = try .init(&m.work, room);
    var dst: Ref = undefined;
    if (r.kind == .pointer or (r.kind == .parts and !number)) dst = into orelse try l.temp(@max(16, rt.size), @min(16, rt.alignment));
    if (r.kind == .pointer) {
        _ = try list.add(.{ try l.addr(dst), Loc.gp(0) });
        _ = try vals.add(addressVal(m));
    }
    // Of the arguments behind `...`: where they are in the memory for them.
    const Behind = struct { off: u32, v: V };
    var behind: base.List(Behind) = try .init(&m.work, room);
    var size: u32 = 0;
    for (args) |*a| {
        if (a.named or !vararg) {
            const p = s.arg(a.t, true);
            for (p.slice(), 0..) |part, i| {
                const v = try partOf(l, a, &p, i);
                _ = try list.add(.{ v, Loc.gp(list.len) });
                _ = try vals.add(partVal(part));
            }
            continue;
        }
        var own_state = l.newState(true);
        const p = own_state.arg(a.t, false);
        if (p.n == 0) continue;
        // As `next` in variadic.sig looks for it.
        const by_ref = p.kind == .pointer;
        size = std.mem.alignForward(u32, size, @max(4, if (by_ref) l.word() else a.t.alignment));
        for (p.slice(), 0..) |part, i| _ = try behind.add(.{ .off = size + part.off, .v = try partOf(l, a, &p, i) });
        size += std.mem.alignForward(u32, if (by_ref) l.word() else a.t.size, 4);
    }
    if (vararg) {
        const area = if (size == 0) try l.con(l.ptr, 0) else blk: {
            const t = try l.temp(size, 16);
            for (behind.slice()) |x| try l.store(l.f.typeOf(x.v), lower.at(t, x.off), x.v, false);
            break :blk try l.addr(t);
        };
        _ = try list.add(.{ area, Loc.gp(list.len) });
        _ = try vals.add(addressVal(m));
    }
    var own: Signature = .{ .params = vals.slice(), .ret = if (r.kind == .parts) partVal(r.parts[0]) else null };
    var o: lower.Blob = .{ .noreturn_ = noreturn_, .throws = throws };
    var tgt: V = none;
    var sym: u32 = none;
    switch (target) {
        .ptr => |x| {
            tgt = x;
            o.gp = try w.typeNumber(m.cpu.?.ctx, own);
        },
        .sym => |x| {
            sym = x;
            const known = try w.sign(m.cpu.?.ctx, m.syms.at(x).text, own, false);
            // What nobody asked for is thrown away.
            if (!std.mem.eql(Val, own.params, known.params) or (own.ret != null and !std.meta.eql(own.ret, known.ret))) return m.fail(l.loc, "'{s}' is called with other types than it has; WebAssembly needs the same ones", try l.u.symbols.intern(m.syms.at(x).link));
            own.ret = known.ret;
        },
    }
    if (own.ret) |v| {
        const plain: Ty = switch (v) {
            .i32 => .i32,
            .i64 => .i64,
            .f32 => .f32,
            .f64 => .f64,
            .v128 => .v2i64,
        };
        o.ret[0] = .{ .loc = Loc.gp(0), .ty = if (r.kind != .parts) plain else switch (rep) {
            .int => |x| x.ty,
            .flt => |x| x,
            else => lower.partType(r.parts[0].size, @as(Loc, @bitCast(r.parts[0].loc)).kind == .sse),
        } };
    }
    const v = (try l.rawCall(sym, tgt, list.slice(), o))[0];
    switch (r.kind) {
        .pointer => {},
        // It is all of the object.
        .parts => if (number) return .{ .v = v } else try l.store(l.f.typeOf(v), dst, v, false),
        else => return .none,
    }
    return if (rep == .wide) l.readRep(rep, dst, false) else .{ .at = dst };
}

// ---- types that are one number ----

/// Whether a class has nothing in it: then no parameter stands for it.
pub fn isNothing(l: *const Lower, ty: Type) bool {
    const u = l.u;
    const c = u.classType(ty) orelse return false;
    if (u.classOf(c).polymorphic) return false;
    for (u.basesOf(c)) |b| if (b.virtual or !isNothing(l, b.ty)) return false;
    for (u.fieldsOf(c)) |d| if (!isNothingField(l, d)) return false;
    return true;
}
/// An empty class that has an address of its own does not count as nothing.
fn isNothingField(l: *const Lower, d: u32) bool {
    const u = l.u;
    if (!lower.isMember(u, d)) return true;
    const x = u.fieldOf(d);
    if (x.is_bits) return false;
    const ty = u.decl(d).ty;
    if (u.types.kind(ty) == .array) return u.types.arrayLen(ty) == 0;
    return x.no_unique_address and isNothing(l, ty);
}

/// The one number or pointer that all of a class or an array consists of, also inside of others.
pub fn onlyScalar(l: *Lower, ty: Type) Error!?Type {
    const u = l.u;
    switch (u.types.kind(ty)) {
        .record => {
            const c = u.classType(ty).?;
            const whole = try l.sizeOf(ty);
            var only: ?Type = null;
            for (u.basesOf(c)) |b| {
                if (b.virtual) return null;
                if (isNothing(l, b.ty)) continue;
                if (only != null) return null;
                only = try onlyScalar(l, b.ty) orelse return null;
            }
            for (u.fieldsOf(c)) |d| {
                if (isNothingField(l, d)) continue;
                // Of a bit-field all of its type counts.
                if (only != null) return null;
                only = try onlyScalar(l, u.decl(d).ty) orelse return null;
            }
            const q = only orelse return null;
            return if (try l.sizeOf(q) == whole) q else null;
        },
        .array => return if (u.types.arrayLen(ty) == 1) onlyScalar(l, u.types.node(ty).a) else null,
        .atomic => return onlyScalar(l, u.types.node(ty).a),
        else => {
            const rep = l.repOf(ty);
            return if (rep == .none or (rep == .mem and u.types.kind(ty) != .vector)) null else ty;
        },
    }
}
