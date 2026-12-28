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
    const n = try index(vm, arg(args, 0));
    const options = arg(args, 1);
    const most = if (options.isObject()) try vm.getName(options, "maxByteLength") else Value.undef;
    const room: ?u32 = if (most.isUndef()) null else try index(vm, most);
    const p = try vm.protoFor(nt, vm.proto.buffer);
    if (room) |r| if (n > r) return vm.throw(.RangeError, "Invalid array buffer max length", .{});
    const o = try vm.newBuffer(room orelse n);
    if (room) |r| {
        o.d.buffer.len = n;
        o.d.buffer.room = r + 1;
    }
    o.proto = p;
    return Value.obj(o);
}
fn gone(vm: *Vm) Error {
    return vm.throw(.TypeError, "Cannot perform the operation on a detached ArrayBuffer", .{});
}
fn resize(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const o = try bufferOf(vm, this);
    if (o.d.buffer.room == 0) return vm.throw(.TypeError, "The ArrayBuffer is not resizable", .{});
    const n = try index(vm, arg(args, 0));
    const x = &o.d.buffer;
    const data = x.data orelse return gone(vm);
    if (n >= x.room) return vm.throw(.RangeError, "ArrayBuffer.prototype.resize: Invalid length parameter", .{});
    if (n < x.len) @memset(data[n..x.len], 0);
    x.len = n;
    return Value.undef;
}
/// The bytes go to a new buffer, the old one has none any more.
fn transfer(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const keeps = vm.callee.d.native.magic == 0; // transfer transferToFixedLength
    const o = try bufferOf(vm, this);
    const n = if (arg(args, 0).isUndef()) o.d.buffer.len else try index(vm, args[0]);
    const old = o.d.buffer;
    const data = old.data orelse return gone(vm);
    const stretch = keeps and old.room > 0;
    if (stretch and n >= old.room) return vm.throw(.RangeError, "Invalid array buffer length", .{});
    const r = try vm.newBuffer(if (stretch) old.room - 1 else n);
    const both = @min(n, old.len);
    @memcpy(r.d.buffer.data.?[0..both], data[0..both]);
    if (stretch) {
        r.d.buffer.len = n;
        r.d.buffer.room = old.room;
    }
    o.d.buffer.data = null;
    o.d.buffer.len = 0;
    return Value.obj(r);
}
fn bufferState(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const x = &(try bufferOf(vm, this)).d.buffer;
    return switch (vm.callee.d.native.magic) {
        0 => Value.boolean(x.data == null),
        1 => Value.boolean(x.room > 0),
        else => Value.count(if (x.data == null) 0 else if (x.room > 0) x.room - 1 else x.len),
    };
}
fn bufferOf(vm: *Vm, v: Value) Error!*Object {
    return v.as(.buffer) orelse vm.throw(.TypeError, "Receiver is not an ArrayBuffer", .{});
}
fn byteLength(vm: *Vm, this: Value, _: []const Value) Error!Value {
    return Value.count((try bufferOf(vm, this)).d.buffer.len);
}
fn bufferSlice(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const o = try bufferOf(vm, this);
    if (o.d.buffer.data == null) return gone(vm);
    const n = o.d.buffer.len;
    const x = try array.relative(vm, arg(args, 0), n, 0);
    const y = @max(x, try array.relative(vm, arg(args, 1), n, n));
    const r = try newLike(vm, o, y - x);
    // (the numbers and the constructor may have changed it)
    const data = o.d.buffer.data orelse return gone(vm);
    const end = @min(y, o.d.buffer.len);
    if (end > x) @memcpy(r.d.buffer.data.?[0 .. end - x], data[x..end]);
    return Value.obj(r);
}
/// A buffer from the constructor that this one names.
fn newLike(vm: *Vm, o: *Object, n: usize) Error!*Object {
    const c = try vm.get(Value.obj(o), Value.str(vm.a.constructor));
    if (c.isUndef()) return vm.newBuffer(n);
    if (!c.isObject()) return vm.throw(.TypeError, "The constructor of the buffer is no object", .{});
    const s = try vm.get(c, Value.sym(vm.sym.species));
    if (s.isNullish() or ((s.isObject() and s.asObj().class == .native) and s.asObj().d.native.f == @as(*const anyopaque, @ptrCast(&newBuffer)))) return vm.newBuffer(n);
    const r = try bufferOf(vm, try vm.construct(s, &.{Value.count(n)}, s));
    if (r.d.buffer.data == null) return gone(vm);
    if (r == o) return vm.throw(.TypeError, "ArrayBuffer subclass returned this from species constructor", .{});
    if (r.d.buffer.len < n) return vm.throw(.TypeError, "Species constructor returned a too small ArrayBuffer", .{});
    return r;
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
    o.d = .{ .typed = .{ .buffer = buffer, .off = off, .len = n, .type = @intFromEnum(t) } };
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
            const given: ?u32 = if (arg(args, 2).isUndef()) null else try index(vm, args[2]);
            if (src.d.buffer.data == null) return gone(vm);
            const have = src.d.buffer.len;
            const follows = given == null and src.d.buffer.room > 0;
            if (off > have) return vm.throw(.RangeError, "Start offset {d} is outside the bounds of the buffer", .{off});
            const n = given orelse n: {
                if (!follows and (have - off) % size != 0) return vm.throw(.RangeError, "byte length of typed array should be a multiple of {d}", .{size});
                break :n (have - off) / size;
            };
            if (@as(u64, off) + @as(u64, n) * size > have) return vm.throw(.RangeError, "Invalid typed array length: {d}", .{n});
            const o = try over(vm, t, src, off, n);
            if (follows) o.d.typed.follows = 1;
            break :blk o;
        }
        if (src.class == .typed) {
            if (object.outside(src)) return gone(vm);
            if ((src.d.typed.type == 9 or src.d.typed.type == 10) != (t == .i64 or t == .u64)) return vm.throw(.TypeError, "Cannot mix BigInt and other types, use explicit conversions", .{});
        }
        var list = src;
        if (src.class != .typed) {
            const g = try vm.get(v, Value.sym(vm.sym.iterator));
            if (!g.isNullish() and !(src.class == .array and g.eql(Value.obj(vm.array_values)))) {
                list = try vm.newArray(0);
                try iterate.eachOf(vm, try iterate.openWith(vm, v, g), list, object.append);
            }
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
/// One whose elements are there.
fn valid(vm: *Vm, v: Value) Error!*Object {
    const o = try typedOf(vm, v);
    if (object.outside(o)) return gone(vm);
    return o;
}
/// (f, name, length): a method of Array that first looks at `this`.
pub fn checked(vm: *Vm, _: Value, args: []const Value) Error!Value {
    var t: [40]u8 = undefined;
    const made = try vm.native(try vm.utf8(arg(args, 1), &t), struct {
        fn f(m: *Vm, this: Value, a: []const Value) Error!Value {
            const inner = m.callee.d.native.data;
            _ = try valid(m, this);
            return m.call(inner, this, a);
        }
    }.f, @intFromFloat(try vm.toNumber(arg(args, 2))));
    made.d.native.data = args[0];
    if (args[0].object()) |g| if (g.class == .native) {
        // One of its own, that knows whose it is.
        const own = try vm.native("", tagName, 0);
        own.d.native.f = g.d.native.f;
        own.d.native.magic = g.d.native.magic;
        own.d.native.data2 = Value.yes;
        made.d.native.data = Value.obj(own);
    };
    return Value.obj(made);
}
const Field = enum { length, byteLength, byteOffset, buffer };
fn field(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const k: Field = @enumFromInt(vm.callee.d.native.magic);
    // (data2: it is one of DataView's)
    const o = if (vm.callee.d.native.data2.isBool()) (this.as(.view) orelse return vm.throw(.TypeError, "Receiver is not a DataView", .{})) else try typedOf(vm, this);
    const t = &o.d.typed;
    return switch (k) {
        .length => Value.count(object.typedLen(o)),
        .byteLength => Value.count(object.typedLen(o) * object.sizeOfType(@enumFromInt(t.type))),
        .byteOffset => if (object.outside(o)) Value.int(0) else Value.count(t.off),
        .buffer => Value.obj(t.buffer),
    };
}
fn setAll(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const o = try typedOf(vm, this);
    const at = try vm.toInteger(arg(args, 1));
    if (at < 0) return vm.throw(.RangeError, "offset is out of bounds", .{});
    if (object.outside(o)) return gone(vm);
    const src = try vm.toObject(arg(args, 0));
    if (src.class == .typed) {
        if (object.outside(src)) return gone(vm);
        if ((src.d.typed.type == 9 or src.d.typed.type == 10) != (o.d.typed.type == 9 or o.d.typed.type == 10)) return vm.throw(.TypeError, "Cannot mix BigInt and other types, use explicit conversions", .{});
    }
    const n = if (src.class == .typed) object.typedLen(src) else try vm.lengthOf(src);
    if (at + @as(f64, @floatFromInt(n)) > @as(f64, @floatFromInt(object.typedLen(o)))) return vm.throw(.RangeError, "offset is out of bounds", .{});
    try fillFrom(vm, o, @intFromFloat(at), src, n);
    return Value.undef;
}
fn part(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const copy = vm.callee.d.native.magic == 0; // slice subarray
    const o = if (copy) try valid(vm, this) else try typedOf(vm, this);
    const n = object.typedLen(o);
    const x: u32 = @intCast(try array.relative(vm, arg(args, 0), n, 0));
    var y: u32 = @intCast(@max(x, try array.relative(vm, arg(args, 1), n, n)));
    const t: Type = @enumFromInt(o.d.typed.type);
    const size = object.sizeOfType(t);
    if (copy) {
        // (what the numbers do may have changed the buffer)
        const r = try new(vm, t, y - x);
        if (y > x and object.outside(o)) return gone(vm);
        y = @min(y, object.typedLen(o));
        if (y > x) @memcpy(object.typedBytes(r)[0 .. (y - x) * size], object.typedBytes(o)[x * size .. y * size]);
        return Value.obj(r);
    }
    const from = o.d.typed.off + x * size;
    if (from > o.d.typed.buffer.d.buffer.len and o.d.typed.buffer.d.buffer.data != null) return vm.throw(.RangeError, "Start offset {d} is outside the bounds of the buffer", .{from});
    const r = try over(vm, t, o.d.typed.buffer, from, y - x);
    if (o.d.typed.follows == 1 and arg(args, 1).isUndef()) r.d.typed.follows = 1;
    return Value.obj(r);
}
fn fill(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const o = try valid(vm, this);
    const n = object.typedLen(o);
    const big = o.d.typed.type == @intFromEnum(Type.i64) or o.d.typed.type == @intFromEnum(Type.u64);
    const v = if (big) try bigint.fromInt(vm, try bigint.toU64(vm, arg(args, 0))) else Value.num(try vm.toNumber(arg(args, 0)));
    const x = try array.relative(vm, arg(args, 1), n, 0);
    const y = try array.relative(vm, arg(args, 2), n, n);
    if (object.outside(o)) return gone(vm);
    for (x..@max(x, y)) |i| try object.typedSet(vm, o, @intCast(i), v);
    return this;
}
fn sort(vm: *Vm, this: Value, args: []const Value) Error!Value {
    if (!arg(args, 0).isUndef() and !args[0].isCallable()) return vm.throw(.TypeError, "The comparison function must be either a function or undefined", .{});
    const o = try valid(vm, this);
    const n = object.typedLen(o);
    const a = try vm.newArray(n);
    for (0..n) |i| try object.append(vm, a, try object.typedGet(vm, o, @intCast(i)));
    if (arg(args, 0).isCallable() or (n > 0 and object.itemsOf(a)[0].isBig())) try array.sortItems(vm, a, arg(args, 0)) else std.mem.sortUnstable(Value, object.itemsOf(a), {}, struct {
        fn less(_: void, x: Value, y: Value) bool {
            const p = x.asNum();
            const q = y.asNum();
            if (p != p) return false;
            if (q != q) return true;
            return p < q or (((p == 0 and q == 0) and std.math.signbit(p)) and !std.math.signbit(q));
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
    if (buf.d.buffer.data == null) return gone(vm);
    if (off > buf.d.buffer.len) return vm.throw(.RangeError, "Start offset {d} is outside the bounds of the buffer", .{off});
    const n = if (arg(args, 2).isUndef()) buf.d.buffer.len - off else try index(vm, args[2]);
    if (@as(u64, off) + n > buf.d.buffer.len) return vm.throw(.RangeError, "Invalid DataView length {d}", .{n});
    const o = try vm.newOf(.view, try vm.protoFor(nt, vm.proto.view));
    o.d = .{ .typed = .{ .buffer = buf, .off = off, .len = n, .type = 1 } };
    if (arg(args, 2).isUndef() and buf.d.buffer.room > 0) o.d.typed.follows = 1;
    if (buf.d.buffer.data == null) return gone(vm);
    if (object.outside(o)) return vm.throw(.RangeError, "Invalid DataView length {d}", .{n});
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
    if (object.outside(o)) return gone(vm);
    if (@as(u64, at) + size > object.typedLen(o)) return vm.throw(.RangeError, "Offset is outside the bounds of the DataView", .{});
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
    try vm.method(vm.proto.buffer, "resize", resize, 1);
    try b.family(vm, vm.proto.buffer, transfer, enum { transfer, transferToFixedLength }, 0);
    for ([_][]const u8{ "detached", "resizable", "maxByteLength" }, 0..) |n, i| {
        const key = try vm.key(n);
        var t: [24]u8 = undefined;
        try vm.getter(vm.proto.buffer, key, std.fmt.bufPrint(&t, "get {s}", .{n}) catch unreachable, bufferState, null);
        @as(*val.Pair, @ptrCast(object.find(vm.proto.buffer, key).?.v.asCell())).get.asObj().d.native.magic = @intCast(i);
    }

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
        const g = @as(*val.Pair, @ptrCast(object.find(q, key).?.v.asCell())).get.asObj();
        g.d.native.magic = i;
        if (k == 1) g.d.native.data2 = Value.yes;
        }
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
            f.d.native.magic = @intCast((i << 1) | k);
            try vm.setHidden(vm.proto.view, m, Value.obj(f));
        }
    }
    _ = try object.delete(vm, vm.global, try vm.key("TypedArray"), false);
}
