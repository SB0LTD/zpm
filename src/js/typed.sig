//! ArrayBuffer, the typed arrays and DataView. What works on elements alone
//! is shared with Array in prelude.js.
const std = @import("std");
const val = @import("value.sig");
const strings = @import("strings.sig");
const object = @import("object.sig");
const iterate = @import("iterate.sig");
const array = @import("array.sig");
const bigint = @import("bigint.sig");
const b = @import("builtins.sig");
const vm_mod = @import("vm.sig");
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const Value = val.Value;
const Object = val.Object;
const Type = object.Type;
const arg = b.arg;

fn index(vm: *Vm, v: Value) Error!u32 {
    const x = try vm.toInteger(v);
    if (x < 0 or x > 1 << 30) return vm.throw(.RangeError, "Invalid array buffer length", .{});
    return @intFromFloat(x);
}
fn newBuffer(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const nt = vm.nt;
    if (nt.isUndef()) return vm.throw(.TypeError, "Constructor ArrayBuffer requires 'new'", .{});
    const o = try vm.newBuffer(try index(vm, arg(args, 0)));
    o.proto = try vm.protoFor(nt, vm.proto.buffer);
    return Value.obj(o);
}
fn bufferOf(vm: *Vm, v: Value) Error!*Object {
    return v.as(.buffer) orelse vm.throw(.TypeError, "Receiver is not an ArrayBuffer", .{});
}
fn byteLength(vm: *Vm, this: Value, _: []const Value) Error!Value {
    return Value.count((try bufferOf(vm, this)).d.buffer.len);
}
fn bufferSlice(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const o = try bufferOf(vm, this);
    const n = o.d.buffer.len;
    const x = try array.relative(vm, arg(args, 0), n, 0);
    const y = @max(x, try array.relative(vm, arg(args, 1), n, n));
    const r = try vm.newBuffer(y - x);
    if (y > x) @memcpy(r.d.buffer.data.?[0 .. y - x], o.d.buffer.data.?[x..y]);
    return Value.obj(r);
}
fn isView(_: *Vm, _: Value, args: []const Value) Error!Value {
    return Value.boolean(arg(args, 0).as(.typed) != null or arg(args, 0).as(.view) != null);
}

/// A typed array with zeros.
pub fn new(vm: *Vm, t: Type, n: usize) Error!*Object {
    return over(vm, t, try vm.newBuffer(n * object.sizeOfType(t)), 0, @intCast(n));
}
pub fn over(vm: *Vm, t: Type, buffer: *Object, off: u32, n: u32) Error!*Object {
    const o = try vm.newOf(.typed, vm.extra_roots[1 + @as(usize, @intFromEnum(t))].asObj());
    o.flags.exotic = true;
    o.d = .{ .typed = .{ .buffer = buffer, .off = off, .len = n, .type = @intFromEnum(t), ._ = 0 } };
    return o;
}
fn create(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const t: Type = @enumFromInt(vm.callee.d.native.magic);
    const nt = vm.nt;
    if (nt.isUndef()) return vm.throw(.TypeError, "Constructor of a typed array requires 'new'", .{});
    const p = try vm.protoFor(nt, vm.extra_roots[1 + @as(usize, @intFromEnum(t))].asObj());
    const size = object.sizeOfType(t);
    const v = arg(args, 0);
    const o = if (v.object()) |src| blk: {
        if (src.class == .buffer) {
            const off = try index(vm, arg(args, 1));
            if (off % size != 0) return vm.throw(.RangeError, "start offset of typed array should be a multiple of {d}", .{size});
            const have = src.d.buffer.len;
            if (off > have) return vm.throw(.RangeError, "Start offset {d} is outside the bounds of the buffer", .{off});
            const n = if (arg(args, 2).isUndef()) n: {
                if ((have - off) % size != 0) return vm.throw(.RangeError, "byte length of typed array should be a multiple of {d}", .{size});
                break :n (have - off) / size;
            } else try index(vm, args[2]);
            if (@as(u64, off) + @as(u64, n) * size > have) return vm.throw(.RangeError, "Invalid typed array length: {d}", .{n});
            break :blk try over(vm, t, src, off, n);
        }
        var list = src;
        if (src.class != .typed and src.class != .array and !(try vm.get(v, Value.sym(vm.sym.iterator))).isNullish()) {
            list = try vm.newArray(0);
            try iterate.into(vm, list, v);
        }
        const n = if (list.class == .typed) object.typedLen(list) else try vm.lengthOf(list);
        const o = try new(vm, t, n);
        try fillFrom(vm, o, 0, list, n);
        break :blk o;
    } else try new(vm, t, try index(vm, v));
    o.proto = p;
    return Value.obj(o);
}
fn fillFrom(vm: *Vm, o: *Object, at: u32, src: *Object, n: usize) Error!void {
    if (src.class == .typed and src.d.typed.type == o.d.typed.type) {
        const size = object.sizeOfType(@enumFromInt(o.d.typed.type));
        const from = object.typedBytes(src);
        const to = object.typedBytes(o)[at * size ..][0..from.len];
        if (@intFromPtr(to.ptr) <= @intFromPtr(from.ptr)) std.mem.copyForwards(u8, to, from) else std.mem.copyBackwards(u8, to, from);
        return;
    }
    for (0..n) |i| try object.typedSet(vm, o, at + @as(u32, @intCast(i)), try vm.getIndex(src, i));
}
fn typedOf(vm: *Vm, v: Value) Error!*Object {
    return v.as(.typed) orelse vm.throw(.TypeError, "this is not a typed array.", .{});
}
const Field = enum { length, byteLength, byteOffset, buffer };
fn field(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const k: Field = @enumFromInt(vm.callee.d.native.magic);
    const o = if (this.as(.view)) |v| v else try typedOf(vm, this);
    const t = &o.d.typed;
    return switch (k) {
        .length => Value.count(object.typedLen(o)),
        .byteLength => Value.count(if (o.class == .view) t.len else object.typedLen(o) * object.sizeOfType(@enumFromInt(t.type))),
        .byteOffset => Value.count(t.off),
        .buffer => Value.obj(t.buffer),
    };
}
fn setAll(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const o = try typedOf(vm, this);
    const src = try vm.toObject(arg(args, 0));
    const at = try vm.toInteger(arg(args, 1));
    const n = if (src.class == .typed) object.typedLen(src) else try vm.lengthOf(src);
    if (at < 0 or at + @as(f64, @floatFromInt(n)) > @as(f64, @floatFromInt(object.typedLen(o)))) return vm.throw(.RangeError, "offset is out of bounds", .{});
    try fillFrom(vm, o, @intFromFloat(at), src, n);
    return Value.undef;
}
fn part(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const copy = vm.callee.d.native.magic == 0; // slice subarray
    const o = try typedOf(vm, this);
    const n = object.typedLen(o);
    const x: u32 = @intCast(try array.relative(vm, arg(args, 0), n, 0));
    const y: u32 = @intCast(@max(x, try array.relative(vm, arg(args, 1), n, n)));
    const t: Type = @enumFromInt(o.d.typed.type);
    const size = object.sizeOfType(t);
    const r = if (copy) try new(vm, t, y - x) else try over(vm, t, o.d.typed.buffer, o.d.typed.off + x * size, y - x);
    r.proto = o.proto;
    if (copy) @memcpy(object.typedBytes(r), object.typedBytes(o)[x * size .. y * size]);
    return Value.obj(r);
}
fn fill(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const o = try typedOf(vm, this);
    const n = object.typedLen(o);
    const x = try array.relative(vm, arg(args, 1), n, 0);
    const y = try array.relative(vm, arg(args, 2), n, n);
    const v = if (o.d.typed.type == @intFromEnum(Type.i64) or o.d.typed.type == @intFromEnum(Type.u64)) arg(args, 0) else Value.num(try vm.toNumber(arg(args, 0)));
    for (x..@max(x, y)) |i| try object.typedSet(vm, o, @intCast(i), v);
    return this;
}
fn sort(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const o = try typedOf(vm, this);
    const n = object.typedLen(o);
    const a = try vm.newArray(n);
    for (0..n) |i| try object.append(vm, a, try object.typedGet(vm, o, @intCast(i)));
    if (arg(args, 0).isCallable() or n > 0 and object.itemsOf(a)[0].isBig()) try array.sortItems(vm, a, arg(args, 0)) else std.mem.sortUnstable(Value, object.itemsOf(a), {}, struct {
        fn less(_: void, x: Value, y: Value) bool {
            const p = x.asNum();
            const q = y.asNum();
            if (p != p) return false;
            if (q != q) return true;
            return p < q or p == 0 and q == 0 and std.math.signbit(p) and !std.math.signbit(q);
        }
    }.less);
    for (0..n) |i| try object.typedSet(vm, o, @intCast(i), object.itemsOf(a)[i]);
    return this;
}
fn tagName(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const o = this.as(.typed) orelse return Value.undef;
    var t: [32]u8 = undefined;
    return vm.str(std.fmt.bufPrint(&t, "{s}Array", .{names[o.d.typed.type]}) catch unreachable);
}

fn newView(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const nt = vm.nt;
    if (nt.isUndef()) return vm.throw(.TypeError, "Constructor DataView requires 'new'", .{});
    const buf = arg(args, 0).as(.buffer) orelse return vm.throw(.TypeError, "First argument to DataView constructor must be an ArrayBuffer", .{});
    const off = try index(vm, arg(args, 1));
    if (off > buf.d.buffer.len) return vm.throw(.RangeError, "Start offset {d} is outside the bounds of the buffer", .{off});
    const n = if (arg(args, 2).isUndef()) buf.d.buffer.len - off else try index(vm, args[2]);
    if (@as(u64, off) + n > buf.d.buffer.len) return vm.throw(.RangeError, "Invalid DataView length {d}", .{n});
    const o = try vm.newOf(.view, try vm.protoFor(nt, vm.proto.view));
    o.d = .{ .typed = .{ .buffer = buf, .off = off, .len = n, .type = 1, ._ = 0 } };
    return Value.obj(o);
}
fn viewAccess(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const magic = vm.callee.d.native.magic;
    const t: Type = @enumFromInt(magic >> 1);
    const o = this.as(.view) orelse return vm.throw(.TypeError, "Receiver is not a DataView", .{});
    const at = try index(vm, arg(args, 0));
    const size = object.sizeOfType(t);
    const writes = magic & 1 == 1;
    var x: f64 = 0;
    var big: u64 = 0;
    const is_big = t == .i64 or t == .u64;
    if (writes) if (is_big) {
        big = try bigint.toU64(vm, arg(args, 1));
    } else {
        x = try vm.toNumber(arg(args, 1));
    };
    if (@as(u64, at) + size > o.d.typed.len) return vm.throw(.RangeError, "Offset is outside the bounds of the DataView", .{});
    const p = o.d.typed.buffer.d.buffer.data.? + o.d.typed.off + at;
    const little = arg(args, if (writes) 2 else 1).truthy();
    var w: [8]u8 = undefined;
    if (writes) {
        if (is_big) std.mem.writeInt(u64, &w, big, .little) else object.writeType(t, &w, 0, x);
        if (!little) std.mem.reverse(u8, w[0..size]);
        @memcpy(p[0..size], w[0..size]);
        return Value.undef;
    }
    @memcpy(w[0..size], p[0..size]);
    if (!little) std.mem.reverse(u8, w[0..size]);
    return object.readType(vm, t, &w, 0);
}

const names = [_][]const u8{ "Int8", "Uint8", "Uint8Clamped", "Int16", "Uint16", "Int32", "Uint32", "Float32", "Float64", "BigInt64", "BigUint64", "Float16" };

pub fn install(vm: *Vm) Error!void {
    const bc = try b.constructor(vm, "ArrayBuffer", newBuffer, 1, vm.proto.buffer);
    try vm.method(bc, "isView", isView, 1);
    try vm.getter(vm.proto.buffer, try vm.key("byteLength"), "get byteLength", byteLength, null);
    try vm.method(vm.proto.buffer, "slice", bufferSlice, 2);

    const p = vm.proto.typed;
    const base = try b.constructor(vm, "TypedArray", struct {
        fn f(m: *Vm, _: Value, _: []const Value) Error!Value {
            return m.throw(.TypeError, "Abstract class TypedArray not directly constructable", .{});
        }
    }.f, 0, p);
    for ([_]*Object{ p, vm.proto.view }, 0..) |q, k| inline for (@typeInfo(Field).@"enum".field_names, 0..) |n, i| {
        if (k == 0 or i > 0) {
        const key = try vm.key(n);
        try vm.getter(q, key, "get " ++ n, field, null);
        @as(*val.Pair, @ptrCast(object.find(q, key).?.v.asCell())).get.asObj().d.native.magic = i; }
    };
    try b.family(vm, p, part, enum { slice, subarray }, 2);
    try b.methods(vm, p, &.{ .{ "set", setAll, 1 }, .{ "fill", fill, 1 }, .{ "sort", sort, 1 } });
    try vm.getter(p, Value.sym(vm.sym.toStringTag), "get [Symbol.toStringTag]", tagName, null);
    _ = try b.constructor(vm, "DataView", newView, 1, vm.proto.view);
    for (names, 0..) |n, i| {
        var t: [32]u8 = undefined;
        const q = try vm.bare(p);
        vm.extra_roots[1 + i] = Value.obj(q);
        const c = try b.constructor(vm, std.fmt.bufPrint(&t, "{s}Array", .{n}) catch unreachable, create, 3, q);
        c.proto = base;
        c.d.native.magic = @intCast(i);
        const size = Value.count(object.sizeOfType(@enumFromInt(i)));
        for ([_]*Object{ c, q }) |o| try object.set(vm, o, try vm.key("BYTES_PER_ELEMENT"), size, val.PropFlags.frozen);
        if (i == 2) continue;
        for ([_][]const u8{ "get", "set" }, 0..) |g, k| {
            const m = std.fmt.bufPrint(&t, "{s}{s}", .{ g, n }) catch unreachable;
            const f = try vm.native(m, viewAccess, if (k == 0) 1 else 2);
            f.d.native.magic = @intCast(i << 1 | k);
            try vm.setHidden(vm.proto.view, m, Value.obj(f));
        }
    }
    _ = try object.delete(vm, vm.global, try vm.key("TypedArray"), false);
}
