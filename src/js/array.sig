//! Array.
const std = @import("std");
const val = @import("value.sig");
const strings = @import("strings.sig");
const object = @import("object.sig");
const iterate = @import("iterate.sig");
const b = @import("builtins.sig");
const vm_mod = @import("vm.sig");
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const Value = val.Value;
const Object = val.Object;
const arg = b.arg;

/// A plain array without gaps, so that its elements may be moved as one.
fn dense(o: *Object) bool {
    if (o.class != .array or o.flags.frozen or o.flags.fixed or o.flags.length_fixed or o.d.array.used != o.d.array.len or o.proto == null) return false;
    for (object.itemsOf(o)) |v| if (v.isHole()) return false;
    return true;
}
fn setLen(vm: *Vm, o: *Object, n: usize) Error!void {
    if (o.class == .array and !o.flags.frozen and !o.flags.length_fixed and n <= 0xFFFF_FFFF) return object.setLength(vm, o, @intCast(n));
    try object.put(vm, o, Value.str(vm.a.length), Value.count(n), Value.obj(o), true);
}
/// The array for a result, as the class of `like` wants it; n: its length.
fn result(vm: *Vm, like: *Object, n: usize) Error!*Object {
    if (try b.isArrayDeep(vm, like)) if (try b.species(vm, like, .array)) |c| return (try vm.construct(c, &.{Value.count(n)}, c)).asObj();
    if (n > 0xFFFF_FFFF) return vm.throw(.RangeError, "Invalid array length", .{});
    const a = try vm.newArray(if (n <= 100_000) n else 0);
    a.d.array.len = @intCast(n);
    return a;
}
/// An array whose elements may be put into its memory.
fn plain(o: *const Object) bool {
    return o.class == .array and o.n == 0 and !o.flags.frozen and !o.flags.fixed and !o.flags.length_fixed;
}
/// Makes an element of a result.
fn give(vm: *Vm, o: *Object, i: usize, v: Value) Error!void {
    if (plain(o) and i < 1 << 28) return object.setItem(vm, o, @intCast(i), v);
    try object.defineOwn(vm, o, try vm.indexKey(i), .{ .v = v }, true);
}
const longest = 9007199254740991;
fn notTooLong(vm: *Vm, n: usize) Error!void {
    if (n > longest) return vm.throw(.TypeError, "The array would be too long", .{});
}
/// A place counted from the start, or from the end when below 0.
pub fn relative(vm: *Vm, v: Value, n: usize, default: usize) Error!usize {
    if (v.isUndef()) return default;
    const x = try vm.toInteger(v);
    const len: f64 = @floatFromInt(n);
    return @intFromFloat(if (x < 0) @max(0, len + x) else @min(x, len));
}
fn has(vm: *Vm, o: *Object, i: usize) Error!bool {
    if (o.class == .array and i < o.d.array.used and !o.d.array.items.?[i].isHole()) return true;
    // (a length may be a lie of any size)
    vm.ticks -= 1;
    if (vm.ticks < 0) try vm.tick();
    return object.has(vm, o, try vm.indexKey(i));
}
fn del(vm: *Vm, o: *Object, i: usize) Error!void {
    _ = try object.delete(vm, o, try vm.indexKey(i), true);
}

fn newArray(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const p = try vm.protoFor(vm.nt, vm.proto.array);
    const a = if (args.len == 1 and args[0].isNumber()) blk: {
        const n = args[0].asNum();
        if (n < 0 or n > 4294967295 or n != @floor(n)) return vm.throw(.RangeError, "Invalid array length", .{});
        const a = try vm.newArray(if (n <= 100_000) @intFromFloat(n) else 0);
        a.d.array.len = @intFromFloat(n);
        break :blk a;
    } else try vm.arrayOf(args);
    a.proto = p;
    return Value.obj(a);
}
fn isArray(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const o = arg(args, 0).object() orelse return Value.no;
    return Value.boolean(try b.isArrayDeep(vm, o));
}
/// What Array.from and Array.of make: `this` when it is a class.
fn made(vm: *Vm, this: Value, n: ?usize) Error!*Object {
    if (this.isObject() and this.asObj().flags.constructor and !this.eql(vm.root(.array).*)) {
        const len = [1]Value{Value.count(n orelse 0)};
        const r = try vm.construct(this, len[0..@intFromBool(n != null)], this);
        return r.object() orelse vm.throw(.TypeError, "The constructor did not make an object", .{});
    }
    if ((n orelse 0) > 0xFFFF_FFFF) return vm.throw(.RangeError, "Invalid array length", .{});
    return vm.newArray(@min(n orelse 0, 100_000));
}
fn of(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const r = try made(vm, this, args.len);
    for (args, 0..) |v, i| try give(vm, r, i, v);
    try setLen(vm, r, args.len);
    return Value.obj(r);
}
const From = struct {
    r: *Object,
    f: Value,
    this: Value,
    i: usize = 0,
    fn one(vm: *Vm, c: *From, v: Value) Error!void {
        try give(vm, c.r, c.i, if (c.f.isUndef()) v else try vm.call(c.f, c.this, &.{ v, Value.count(c.i) }));
        c.i += 1;
    }
};
fn from(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const src = arg(args, 0);
    const f = arg(args, 1);
    if (!f.isUndef() and !f.isCallable()) return vm.throw(.TypeError, "The second argument of Array.from is not a function", .{});
    if (src.isNullish()) return vm.throw(.TypeError, "{s} is not iterable", .{if (src.isNil()) "null" else "undefined"});
    var c = From{ .r = undefined, .f = f, .this = arg(args, 2) };
    const g = try vm.get(src, Value.sym(vm.sym.iterator));
    if (!g.isNullish()) {
        c.r = try made(vm, this, null);
        try iterate.eachOf(vm, try iterate.openWith(vm, src, g), &c, From.one);
    } else {
        const o = try vm.toObject(src);
        const n = try vm.lengthOf(o);
        c.r = try made(vm, this, n);
        for (0..n) |i| {
            vm.ticks -= 1;
            if (vm.ticks < 0) try vm.tick();
            try From.one(vm, &c, try vm.getIndex(o, i));
        }
    }
    try setLen(vm, c.r, c.i);
    return Value.obj(c.r);
}

fn push(vm: *Vm, this: Value, args: []const Value) Error!Value {
    if (this.as(.array)) |a| if (!a.flags.frozen and !a.flags.fixed and !a.flags.length_fixed) {
        for (args) |v| try object.append(vm, a, v);
        return Value.count(a.d.array.len);
    };
    const o = try vm.toObject(this);
    if (o.flags.fixed and args.len > 0) return vm.throw(.TypeError, "Cannot add property {d}, object is not extensible", .{try vm.lengthOf(o)});
    const n = try vm.lengthOf(o);
    try notTooLong(vm, n + args.len);
    for (args, n..) |v, i| try vm.putIndex(o, i, v);
    try setLen(vm, o, n + args.len);
    return Value.count(n + args.len);
}
fn pop(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const o = try vm.toObject(this);
    const n = try vm.lengthOf(o);
    if (n == 0) {
        try setLen(vm, o, 0);
        return Value.undef;
    }
    const v = try vm.getIndex(o, n - 1);
    if (o.flags.frozen) return vm.throw(.TypeError, "Cannot delete property '{d}' of object", .{n - 1});
    if (o.class != .array) try del(vm, o, n - 1);
    try setLen(vm, o, n - 1);
    return v;
}
fn shift(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const o = try vm.toObject(this);
    if (dense(o)) {
        const s = object.itemsOf(o);
        if (s.len == 0) return Value.undef;
        const v = s[0];
        std.mem.copyForwards(Value, s[0 .. s.len - 1], s[1..]);
        try object.setLength(vm, o, @intCast(s.len - 1));
        return v;
    }
    const n = try vm.lengthOf(o);
    if (n == 0) {
        try setLen(vm, o, 0);
        return Value.undef;
    }
    const v = try vm.getIndex(o, 0);
    for (1..n) |i| if (try has(vm, o, i)) try vm.putIndex(o, i - 1, try vm.getIndex(o, i)) else try del(vm, o, i - 1);
    if (o.class != .array or o.flags.frozen) try del(vm, o, n - 1);
    try setLen(vm, o, n - 1);
    return v;
}
fn unshift(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const o = try vm.toObject(this);
    const n = try vm.lengthOf(o);
    if (args.len > 0 and dense(o)) {
        try object.roomFor(vm, o, n + args.len);
        const p = o.d.array.items.?;
        std.mem.copyBackwards(Value, p[args.len .. n + args.len], p[0..n]);
        @memcpy(p[0..args.len], args);
        o.d.array.used = @intCast(n + args.len);
        o.d.array.len = o.d.array.used;
        return Value.count(n + args.len);
    }
    if (args.len > 0) {
        try notTooLong(vm, n + args.len);
        var i = n;
        while (i > 0) {
            i -= 1;
            if (try has(vm, o, i)) try vm.putIndex(o, i + args.len, try vm.getIndex(o, i)) else try del(vm, o, i + args.len);
        }
        for (args, 0..) |v, k| try vm.putIndex(o, k, v);
    }
    try setLen(vm, o, n + args.len);
    return Value.count(n + args.len);
}
fn slice(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const o = try vm.toObject(this);
    const n = try vm.lengthOf(o);
    const a = try relative(vm, arg(args, 0), n, 0);
    const e = @max(a, try relative(vm, arg(args, 1), n, n));
    const r = try result(vm, o, e - a);
    if (e > a and object.hasItems(o) and e <= o.d.array.used and plain(r) and r != o) {
        try object.roomFor(vm, r, e - a);
        @memcpy(r.d.array.items.?[0 .. e - a], o.d.array.items.?[a..e]);
        r.d.array.used = @intCast(e - a);
        r.d.array.len = r.d.array.used;
        return Value.obj(r);
    }
    for (a..e) |i| if (try has(vm, o, i)) try give(vm, r, i - a, try vm.getIndex(o, i));
    try setLen(vm, r, e - a);
    return Value.obj(r);
}
fn splice(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const o = try vm.toObject(this);
    const n = try vm.lengthOf(o);
    const at = try relative(vm, arg(args, 0), n, 0);
    const gone: usize = if (args.len == 0) 0 else if (args.len == 1) n - at else @intFromFloat(@max(0, @min(try vm.toInteger(args[1]), @as(f64, @floatFromInt(n - at)))));
    const new = if (args.len > 2) args[2..] else &.{};
    try notTooLong(vm, n - gone + new.len);
    const r = try result(vm, o, gone);
    // (Reading the numbers may have run a script that changed the array.)
    if (r != o and plain(r) and dense(o) and o.d.array.used == n) {
        for (0..gone) |i| try give(vm, r, i, object.itemsOf(o)[at + i]);
        try setLen(vm, r, gone);
        const end = n - gone + new.len;
        try object.roomFor(vm, o, end);
        if (o.d.array.items) |p| {
            if (new.len < gone) std.mem.copyForwards(Value, p[at + new.len .. end], p[at + gone .. n]) else if (new.len > gone) std.mem.copyBackwards(Value, p[at + new.len .. end], p[at + gone .. n]);
            @memcpy(p[at..][0..new.len], new);
            if (end < n) @memset(p[end..n], Value.undef);
        }
        o.d.array.used = @intCast(end);
        o.d.array.len = @intCast(end);
        return Value.obj(r);
    }
    for (0..gone) |i| if (try has(vm, o, at + i)) try give(vm, r, i, try vm.getIndex(o, at + i));
    try setLen(vm, r, gone);
    if (new.len < gone) {
        for (at + gone..n) |i| {
            const to = i - gone + new.len;
            if (try has(vm, o, i)) try vm.putIndex(o, to, try vm.getIndex(o, i)) else try del(vm, o, to);
        }
        var i = n;
        while (i > n - gone + new.len) : (i -= 1) try del(vm, o, i - 1);
    } else if (new.len > gone) {
        var i = n;
        while (i > at + gone) {
            i -= 1;
            const to = i - gone + new.len;
            if (try has(vm, o, i)) try vm.putIndex(o, to, try vm.getIndex(o, i)) else try del(vm, o, to);
        }
    }
    for (new, at..) |v, i| try vm.putIndex(o, i, v);
    try setLen(vm, o, n - gone + new.len);
    return Value.obj(r);
}
fn concat(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const o = try vm.toObject(this);
    const r = try result(vm, o, 0);
    var at: usize = 0;
    try addAll(vm, r, &at, Value.obj(o));
    for (args) |a| try addAll(vm, r, &at, a);
    try setLen(vm, r, at);
    return Value.obj(r);
}
fn addAll(vm: *Vm, r: *Object, at: *usize, v: Value) Error!void {
    if (v.object()) |o| {
        const flag = try object.get(vm, o, Value.sym(vm.sym.isConcatSpreadable), v);
        if (if (flag.isUndef()) try b.isArrayDeep(vm, o) else flag.truthy()) {
            const n = try vm.lengthOf(o);
            try notTooLong(vm, at.* + n);
            if (n > 0 and r != o and plain(r) and r.d.array.used == at.* and dense(o)) {
                try object.roomFor(vm, r, at.* + n);
                @memcpy(r.d.array.items.?[at.*..][0..n], object.itemsOf(o)[0..n]);
                r.d.array.used = @intCast(at.* + n);
                r.d.array.len = r.d.array.used;
            } else for (0..n) |i| if (try has(vm, o, i)) try give(vm, r, at.* + i, try vm.getIndex(o, i));
            at.* += n;
            return;
        }
    }
    try notTooLong(vm, at.* + 1);
    try give(vm, r, at.*, v);
    at.* += 1;
}
fn join(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const o = try vm.toObject(this);
    const sep = if (arg(args, 0).isUndef()) try vm.single(',') else try vm.text(args[0]);
    // An array inside itself gives nothing the second time.
    const n = try vm.lengthOf(o);
    if (o.flags.host) return Value.str(vm.empty);
    o.flags.host = true;
    defer o.flags.host = false;
    var s = strings.Builder{ .vm = vm };
    for (0..n) |i| {
        if (i > 0) try s.str(sep);
        const v = try vm.getIndex(o, i);
        if (!v.isNullish()) try s.str(try vm.toString(v));
        if (s.n > strings.max_len) return vm.throw(.RangeError, "Invalid string length", .{});
    }
    return Value.str(try s.done());
}
fn toString(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const f = try vm.getName(this, "join");
    if (f.isCallable()) return vm.call(f, this, &.{});
    return vm.call(try vm.getName(Value.obj(vm.proto.object), "toString"), this, &.{});
}
fn reverse(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const o = try vm.toObject(this);
    if (dense(o)) {
        std.mem.reverse(Value, object.itemsOf(o));
        return this;
    }
    const n = try vm.lengthOf(o);
    for (0..n / 2) |i| {
        const k = n - 1 - i;
        const x = try has(vm, o, i);
        const y = try has(vm, o, k);
        const p = try vm.getIndex(o, i);
        const q = try vm.getIndex(o, k);
        if (y) try vm.putIndex(o, i, q) else if (x) try del(vm, o, i);
        if (x) try vm.putIndex(o, k, p) else if (y) try del(vm, o, k);
    }
    return Value.obj(o);
}
fn at_(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const o = try vm.toObject(this);
    const n: f64 = @floatFromInt(try vm.lengthOf(o));
    var i = try vm.toInteger(arg(args, 0));
    if (i < 0) i += n;
    if (i < 0 or i >= n) return Value.undef;
    return vm.getIndex(o, @intFromFloat(i));
}
fn fill(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const o = try vm.toObject(this);
    const n = try vm.lengthOf(o);
    const x = try relative(vm, arg(args, 1), n, 0);
    const y = try relative(vm, arg(args, 2), n, n);
    for (x..@max(x, y)) |i| {
        vm.ticks -= 1;
        if (vm.ticks < 0) try vm.tick();
        try vm.putIndex(o, i, arg(args, 0));
    }
    return Value.obj(o);
}
fn copyWithin(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const o = try vm.toObject(this);
    const n = try vm.lengthOf(o);
    const to = try relative(vm, arg(args, 0), n, 0);
    const x = try relative(vm, arg(args, 1), n, 0);
    const y = try relative(vm, arg(args, 2), n, n);
    const count = @min(y -| x, n - to);
    // (the numbers may have come from code that took the elements away)
    const typed = o.class == .typed;
    if (typed and count > 0 and object.outside(o)) return vm.throw(.TypeError, "The typed array has no elements any more", .{});
    for (0..count) |q| {
        const i = if (x < to) count - 1 - q else q;
        if (typed) {
            if (try has(vm, o, x + i) and try has(vm, o, to + i)) try vm.putIndex(o, to + i, try vm.getIndex(o, x + i));
            continue;
        }
        if (try has(vm, o, x + i)) try vm.putIndex(o, to + i, try vm.getIndex(o, x + i)) else try del(vm, o, to + i);
    }
    return Value.obj(o);
}
const Search = enum { indexOf, lastIndexOf, includes };
fn search(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const kind: Search = @enumFromInt(vm.callee.d.native.magic);
    const o = try vm.toObject(this);
    const n = try vm.lengthOf(o);
    const want = arg(args, 0);
    const miss = if (kind == .includes) Value.no else Value.int(-1);
    if (n == 0) return miss;
    if (kind == .lastIndexOf) {
        const s = if (args.len > 1) try vm.toInteger(args[1]) else @as(f64, @floatFromInt(n - 1));
        const f = if (s < 0) @as(f64, @floatFromInt(n)) + s else @min(s, @as(f64, @floatFromInt(n - 1)));
        if (f < 0) return miss;
        var i: usize = @as(usize, @intFromFloat(f)) + 1;
        while (i > 0) {
            i -= 1;
            if (try has(vm, o, i) and vm.strictEqual(try vm.getIndex(o, i), want)) return Value.count(i);
        }
        return miss;
    }
    for (try relative(vm, arg(args, 1), n, 0)..n) |i| {
        if (o.class == .array and i < o.d.array.used) {
            const v = o.d.array.items.?[i];
            if (!v.isHole()) {
                if ((v.eql(want) and !v.isDouble()) or vm.strictEqual(v, want)) return if (kind == .includes) Value.yes else Value.count(i);
                if (kind == .includes and v.eql(want)) return Value.yes;
                continue;
            }
        }
        if (kind == .indexOf and !try has(vm, o, i)) continue;
        const v = try vm.getIndex(o, i);
        if (vm.strictEqual(v, want) or (kind == .includes and v.eql(want))) return if (kind == .includes) Value.yes else Value.count(i);
    }
    return miss;
}
const Walk = enum { forEach, map, filter, some, every, find, findIndex, findLast, findLastIndex, flatMap };
fn walk(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const kind: Walk = @enumFromInt(vm.callee.d.native.magic);
    // (methods of typed arrays look at every place, also at one that is gone)
    const every = vm.callee.d.native.data2.isBool();
    const o = try vm.toObject(this);
    const n = try vm.lengthOf(o);
    const f = arg(args, 0);
    const self = arg(args, 1);
    if (!f.isCallable()) {
        var t: [100]u8 = undefined;
        return vm.throw(.TypeError, "{s} is not a function", .{if (f.isObject()) "#<Object>" else if (f.isSymbol()) "Symbol()" else try vm.utf8(f, &t)});
    }
    const out = switch (kind) {
        .map => try result(vm, o, n),
        .filter, .flatMap => try result(vm, o, 0),
        else => o,
    };
    const seeks = switch (kind) {
        .find, .findIndex, .findLast, .findLastIndex => true,
        else => every,
    };
    var count: usize = 0;
    for (0..n) |k| {
        const i = if (kind == .findLast or kind == .findLastIndex) n - 1 - k else k;
        if (!seeks and !try has(vm, o, i)) continue;
        const v = try vm.getIndex(o, i);
        const r = try vm.call(f, self, &.{ v, Value.count(i), Value.obj(o) });
        switch (kind) {
            .forEach => {},
            .map => try give(vm, out, i, r),
            .filter => if (r.truthy()) {
                try give(vm, out, count, v);
                count += 1;
            },
            .some => if (r.truthy()) return Value.yes,
            .every => if (!r.truthy()) return Value.no,
            .find, .findLast => if (r.truthy()) return v,
            .findIndex, .findLastIndex => if (r.truthy()) return Value.count(i),
            .flatMap => try flatten(vm, out, &count, r, 1),
        }
    }
    return switch (kind) {
        .forEach, .find, .findLast => Value.undef,
        .map, .filter, .flatMap => Value.obj(out),
        .some => Value.no,
        .every => Value.yes,
        .findIndex, .findLastIndex => Value.int(-1),
    };
}
fn flatten(vm: *Vm, out: *Object, at: *usize, v: Value, depth: f64) Error!void {
    if (depth >= 1) if (v.object()) |o| if (try b.isArrayDeep(vm, o)) {
        try vm.deep();
        for (0..try vm.lengthOf(o)) |i| if (try has(vm, o, i)) try flatten(vm, out, at, try vm.getIndex(o, i), depth - 1);
        return;
    };
    try give(vm, out, at.*, v);
    at.* += 1;
}
fn flat(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const o = try vm.toObject(this);
    const depth = if (arg(args, 0).isUndef()) 1 else try vm.toInteger(args[0]);
    const n = try vm.lengthOf(o);
    const out = try result(vm, o, 0);
    var at: usize = 0;
    for (0..n) |i| if (try has(vm, o, i)) try flatten(vm, out, &at, try vm.getIndex(o, i), depth);
    return Value.obj(out);
}
fn reduce(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const right = vm.callee.d.native.magic == 1;
    const every = vm.callee.d.native.data2.isBool();
    const o = try vm.toObject(this);
    const n = try vm.lengthOf(o);
    const f = arg(args, 0);
    if (!f.isCallable()) return vm.throw(.TypeError, "The argument of reduce is not a function", .{});
    var acc = arg(args, 1);
    var have = args.len > 1;
    for (0..n) |k| {
        const i = if (right) n - 1 - k else k;
        if (!every and !try has(vm, o, i)) continue;
        const v = try vm.getIndex(o, i);
        if (!have) {
            acc = v;
            have = true;
            continue;
        }
        acc = try vm.call(f, Value.undef, &.{ acc, v, Value.count(i), Value.obj(o) });
    }
    if (!have) return vm.throw(.TypeError, "Reduce of empty array with no initial value", .{});
    return acc;
}

// ── Sorting ─────────────────────────────────────────────────────────────────

fn before(vm: *Vm, f: Value, x: Value, y: Value) Error!bool {
    // Whether y must stand before x.
    if (y.isUndef()) return false;
    if (x.isUndef()) return true;
    if (f.isCallable()) {
        const r = try vm.call(f, Value.undef, &.{ x, y });
        return (if (r.isNumber()) r.asNum() else try vm.toNumber(r)) > 0;
    }
    if (x.isString() and y.isString()) return (try vm.text(x)).chars().order((try vm.text(y)).chars()) == .gt;
    return (try vm.text(x)).chars().order((try vm.text(y)).chars()) == .gt;
}
/// Stable merge sort of the elements of an array of our own.
pub fn sortItems(vm: *Vm, a: *Object, f: Value) Error!void {
    const n = a.d.array.used;
    if (n < 2) return;
    const t = try vm.arrayOf(object.itemsOf(a));
    var x = object.itemsOf(a);
    var y = object.itemsOf(t);
    // Runs of 8 by insertion first.
    var i: usize = 0;
    while (i < n) : (i += 8) {
        const e = @min(i + 8, n);
        for (i + 1..@max(e, i + 1)) |k| {
            const v = x[k];
            var j = k;
            while (j > i and try before(vm, f, x[j - 1], v)) : (j -= 1) x[j] = x[j - 1];
            x[j] = v;
        }
    }
    var w: usize = 8;
    while (w < n) : (w *= 2) {
        i = 0;
        while (i < n) : (i += 2 * w) {
            const m = @min(i + w, n);
            const e = @min(i + 2 * w, n);
            var p = i;
            var q = m;
            for (y[i..e]) |*o| {
                const second = p == m or (q < e and try before(vm, f, x[p], x[q]));
                if (second) {
                    o.* = x[q];
                    q += 1;
                } else {
                    o.* = x[p];
                    p += 1;
                }
            }
        }
        std.mem.swap([]Value, &x, &y);
    }
    if (x.ptr != object.itemsOf(a).ptr) @memcpy(object.itemsOf(a), x);
}
fn sort(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const f = arg(args, 0);
    if (!f.isUndef() and !f.isCallable()) return vm.throw(.TypeError, "The comparison function must be either a function or undefined", .{});
    const o = try vm.toObject(this);
    const n = try vm.lengthOf(o);
    const a = try vm.newArray(@min(n, 1 << 20));
    for (0..n) |i| if (try has(vm, o, i)) try object.append(vm, a, try vm.getIndex(o, i));
    try sortItems(vm, a, f);
    const k = a.d.array.used;
    for (0..k) |i| try vm.putIndex(o, i, object.itemsOf(a)[i]);
    for (k..n) |i| if (try has(vm, o, i)) try del(vm, o, i);
    return Value.obj(o);
}
fn copyOf(vm: *Vm, this: Value) Error!*Object {
    const o = try vm.toObject(this);
    const n = try vm.lengthOf(o);
    const a = try vm.newArray(n);
    for (0..n) |i| try object.append(vm, a, try vm.getIndex(o, i));
    return a;
}
const Copy = enum { toSorted, toReversed, toSpliced };
fn changed(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const kind: Copy = @enumFromInt(vm.callee.d.native.magic);
    if (kind == .toSorted and !arg(args, 0).isUndef() and !arg(args, 0).isCallable()) return vm.throw(.TypeError, "The comparison function must be either a function or undefined", .{});
    const a = try copyOf(vm, this);
    switch (kind) {
        .toSorted => try sortItems(vm, a, arg(args, 0)),
        .toReversed => std.mem.reverse(Value, object.itemsOf(a)),
        .toSpliced => _ = try splice(vm, Value.obj(a), args),
    }
    return Value.obj(a);
}
fn with(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const a = try copyOf(vm, this);
    const n: f64 = @floatFromInt(a.d.array.used);
    var i = try vm.toInteger(arg(args, 0));
    if (i < 0) i += n;
    if (i < 0 or i >= n) return vm.throw(.RangeError, "Invalid index : {d}", .{i});
    object.itemsOf(a)[@intFromFloat(i)] = arg(args, 1);
    return Value.obj(a);
}
fn iterator(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const kind: iterate.Kind = @enumFromInt(vm.callee.d.native.magic);
    return Value.obj(try iterate.new(vm, Value.obj(try vm.toObject(this)), kind));
}

pub fn install(vm: *Vm) Error!void {
    const p = vm.proto.array;
    const c = try b.constructor(vm, "Array", newArray, 1, p);
    try b.methods(vm, c, &.{ .{ "isArray", isArray, 1 }, .{ "from", from, 1 }, .{ "of", of, 0 } });
    try b.methods(vm, p, &.{
        .{ "push", push, 1 },       .{ "pop", pop, 0 },       .{ "shift", shift, 0 },     .{ "unshift", unshift, 1 },
        .{ "slice", slice, 2 },     .{ "splice", splice, 2 }, .{ "concat", concat, 1 },   .{ "join", join, 1 },
        .{ "toString", toString, 0 }, .{ "reverse", reverse, 0 }, .{ "at", at_, 1 },      .{ "fill", fill, 1 },
        .{ "copyWithin", copyWithin, 2 }, .{ "flat", flat, 0 }, .{ "sort", sort, 1 },     .{ "with", with, 2 },
    });
    try b.family(vm, p, search, Search, 1);
    try b.family(vm, p, walk, Walk, 1);
    try b.family(vm, p, reduce, enum { reduce, reduceRight }, 1);
    vm.root(.array).* = Value.obj(c);
    try b.family(vm, p, changed, Copy, 1);
    for ([_][]const u8{ "toReversed", "toSpliced" }, [_]u16{ 0, 2 }) |name, n| (try vm.getName(Value.obj(p), name)).asObj().d.native.len = n;
    try b.family(vm, p, iterator, enum { values, keys, entries }, 0);
    vm.array_values = (try vm.getName(Value.obj(p), "values")).asObj();
    try object.set(vm, p, Value.sym(vm.sym.iterator), Value.obj(vm.array_values), val.PropFlags.hidden);
}
