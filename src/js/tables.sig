//! Map, Set, WeakMap, WeakSet and WeakRef.
const std = @import("std");
const val = @import("value.sig");
const strings = @import("strings.sig");
const object = @import("object.sig");
const iterate = @import("iterate.sig");
const vm_mod = @import("vm.sig");
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const Value = val.Value;
const Object = val.Object;
const Store = val.TableStore;

fn hashOf(vm: *Vm, k: Value) Error!usize {
    var h = k.bits;
    if (k.isString()) {
        const s = try strings.flat(vm, k.asStr());
        const c = s.chars();
        if (s.hash == 0) s.hash = c.hash();
        h = s.hash;
    } else if (k.isBig()) {
        h = k.asBig().neg;
        for (k.asBig().digits()) |d| h = h *% 31 + d;
    }
    h = (h ^ h >> 4) *% 0x9E37_79B9_7F4A_7C15;
    return @intCast(h >> 32);
}
fn normal(k: Value) Value {
    return if (k.isDouble() and k.asNum() == 0) Value.int(0) else k;
}
fn store(vm: *Vm, cap: u32) Error!*Store {
    const c = try vm.alloc(.table, 16 + @as(usize, cap) * 24);
    c.a = 1;
    c.n = cap;
    return @ptrCast(@alignCast(c));
}
fn place(vm: *Vm, t: *Object, k: Value) Error!?u32 {
    const h = try hashOf(vm, k);
    const s = t.d.table.store orelse return null;
    const ix = s.index();
    var i = h & (ix.len - 1);
    while (ix[i] != 0) : (i = (i + 1) & (ix.len - 1)) {
        if (object.sameValue(s.entries()[ix[i] - 1].key, k)) return ix[i] - 1;
    }
    return null;
}
pub fn get(vm: *Vm, t: *Object, k: Value) Error!?Value {
    return if (try place(vm, t, normal(k))) |i| t.d.table.store.?.entries()[i].v else null;
}
/// A store that iterators may still stand in points to the one after it.
fn moved(old: *Store, new: *Store, cleared: bool) void {
    old.cell.b = if (cleared) 2 else 1;
    @as(*align(4) *Store, @ptrCast(old.index().ptr)).* = new;
}
pub fn after(s: *Store) ?*Store {
    return if (s.cell.b == 0) null else @as(*align(4) *Store, @ptrCast(s.index().ptr)).*;
}
pub fn set(vm: *Vm, t: *Object, k0: Value, v: Value) Error!void {
    const k = normal(k0);
    if (try place(vm, t, k)) |i| {
        t.d.table.store.?.entries()[i].v = v;
        return;
    }
    const h = try hashOf(vm, k);
    const old = t.d.table.store;
    if (old == null or old.?.used == old.?.cell.n) {
        const new = try store(vm, if (old) |o| (if (t.d.table.n * 2 > o.cell.n) o.cell.n * 2 else o.cell.n) else 8);
        if (old) |o| {
            for (o.entries()[0..o.used]) |e| if (!e.key.isHole()) try push(new, try hashOf(vm, e.key), e.key, e.v);
            moved(o, new, false);
        }
        t.d.table.store = new;
    }
    try push(t.d.table.store.?, h, k, v);
    t.d.table.n += 1;
}
fn push(s: *Store, h: usize, k: Value, v: Value) Error!void {
    s.entries()[s.used] = .{ .key = k, .v = v };
    s.used += 1;
    const ix = s.index();
    var i = h & (ix.len - 1);
    while (ix[i] != 0) i = (i + 1) & (ix.len - 1);
    ix[i] = s.used;
}
pub fn delete(vm: *Vm, t: *Object, k: Value) Error!bool {
    const i = try place(vm, t, normal(k)) orelse return false;
    const s = t.d.table.store.?;
    s.entries()[i] = .{ .key = Value.hole, .v = Value.undef };
    s.dead += 1;
    t.d.table.n -= 1;
    return true;
}
/// For an iterator: `extra` is the store that `at` counts in.
pub fn next(vm: *Vm, t: *Object, d: *val.Iterator) ?Store.Entry {
    _ = vm;
    if (!d.extra.isCell()) {
        d.extra = Value.cell(t.d.table.store orelse return null);
    }
    var s: *Store = @ptrCast(@alignCast(d.extra.asCell()));
    while (after(s)) |n| {
        var at: u32 = 0;
        if (s.cell.b == 1) for (s.entries()[0..d.at]) |e| {
            if (!e.key.isHole()) at += 1;
        };
        d.at = at;
        s = n;
        d.extra = Value.cell(n);
    }
    while (d.at < s.used) {
        const e = s.entries()[d.at];
        d.at += 1;
        if (!e.key.isHole()) return e;
    }
    return null;
}

// ── What scripts see ────────────────────────────────────────────────────────

fn arg(args: []const Value, i: usize) Value {
    return if (i < args.len) args[i] else Value.undef;
}
fn of(vm: *Vm, this: Value, comptime class: val.Class) Error!*Object {
    return this.as(class) orelse vm.throw(.TypeError, "Method called on incompatible receiver: it is no {s}", .{if (class == .map) "Map" else "Set"});
}
fn Create(comptime class: val.Class) type {
    return struct {
        fn f(vm: *Vm, _: Value, args: []const Value) Error!Value {
            if (vm.nt.isUndef()) return vm.throw(.TypeError, "Constructor {s} requires 'new'", .{if (class == .map) "Map" else "Set"});
            const t = try vm.newOf(class, try vm.protoFor(vm.nt, if (class == .map) vm.proto.map else vm.proto.set));
            t.d = .{ .table = .{ .store = null, .n = 0 } };
            if (!arg(args, 0).isNullish()) try iterate.each(vm, args[0], t, one);
            return Value.obj(t);
        }
        fn one(vm: *Vm, t: *Object, x: Value) Error!void {
            if (class == .set) return set(vm, t, x, x);
            const e = x.object() orelse return vm.throw(.TypeError, "Iterator value is not an entry object", .{});
            try set(vm, t, try vm.getIndex(e, 0), try vm.getIndex(e, 1));
        }
    };
}
fn mapGet(vm: *Vm, this: Value, args: []const Value) Error!Value {
    return try get(vm, try of(vm, this, .map), arg(args, 0)) orelse Value.undef;
}
fn mapSet(vm: *Vm, this: Value, args: []const Value) Error!Value {
    try set(vm, try of(vm, this, .map), arg(args, 0), arg(args, 1));
    return this;
}
fn setAdd(vm: *Vm, this: Value, args: []const Value) Error!Value {
    try set(vm, try of(vm, this, .set), arg(args, 0), arg(args, 0));
    return this;
}
fn Both(comptime class: val.Class) type {
    return struct {
        fn has(vm: *Vm, this: Value, args: []const Value) Error!Value {
            return Value.boolean(try place(vm, try of(vm, this, class), normal(arg(args, 0))) != null);
        }
        fn remove(vm: *Vm, this: Value, args: []const Value) Error!Value {
            return Value.boolean(try delete(vm, try of(vm, this, class), arg(args, 0)));
        }
        fn clear(vm: *Vm, this: Value, _: []const Value) Error!Value {
            const t = try of(vm, this, class);
            if (t.d.table.store) |s| {
                const n = try store(vm, 8);
                moved(s, n, true);
                t.d.table = .{ .store = n, .n = 0 };
            }
            return Value.undef;
        }
        fn size(vm: *Vm, this: Value, _: []const Value) Error!Value {
            return Value.count((try of(vm, this, class)).d.table.n);
        }
        fn forEach(vm: *Vm, this: Value, args: []const Value) Error!Value {
            const t = try of(vm, this, class);
            if (!arg(args, 0).isCallable()) return vm.throw(.TypeError, "undefined is not a function", .{});
            const it = try iterate.new(vm, this, .table_keys);
            while (next(vm, t, &it.d.iterator)) |e| _ = try vm.call(args[0], arg(args, 1), &.{ e.v, e.key, this });
            return Value.undef;
        }
        fn keys(vm: *Vm, this: Value, _: []const Value) Error!Value {
            _ = try of(vm, this, class);
            return Value.obj(try iterate.new(vm, this, .table_keys));
        }
        fn values(vm: *Vm, this: Value, _: []const Value) Error!Value {
            _ = try of(vm, this, class);
            return Value.obj(try iterate.new(vm, this, .table_values));
        }
        fn entries(vm: *Vm, this: Value, _: []const Value) Error!Value {
            _ = try of(vm, this, class);
            return Value.obj(try iterate.new(vm, this, .table_entries));
        }
        fn install(vm: *Vm, p: *Object) Error!void {
            try vm.method(p, "has", has, 1);
            try vm.method(p, "delete", remove, 1);
            try vm.method(p, "clear", clear, 0);
            try vm.method(p, "forEach", forEach, 1);
            try vm.method(p, "values", values, 0);
            try vm.method(p, "entries", entries, 0);
            try vm.getter(p, try vm.key("size"), "get size", size, null);
            if (class == .map) try vm.method(p, "keys", keys, 0) else try vm.setHidden(p, "keys", try vm.getName(Value.obj(p), "values"));
            try object.set(vm, p, Value.sym(vm.sym.iterator), try vm.getName(Value.obj(p), if (class == .map) "entries" else "values"), val.PropFlags.hidden);
        }
    };
}

// The weak ones keep their entries on the keys, under a name of their own:
// an entry goes when its key goes. (It stays when only the map goes.)

fn weakKey(vm: *Vm, this: Value, args: []const Value) Error!struct { name: Value, key: ?*Object } {
    const w = this.as(.weak) orelse return vm.throw(.TypeError, "Method called on incompatible receiver", .{});
    return .{ .name = w.d.boxed.v, .key = arg(args, 0).object() };
}
fn weakCreate(vm: *Vm, _: Value, args: []const Value) Error!Value {
    if (vm.nt.isUndef()) return vm.throw(.TypeError, "Constructor requires 'new'", .{});
    const is_map = vm.callee.d.native.magic == 1;
    const w = try vm.newOf(.weak, try vm.protoFor(vm.nt, vm.callee.d.native.data.asObj()));
    const name = try vm.newSymbol(Value.undef);
    name.how = 1;
    w.d.boxed.v = Value.sym(name);
    if (!arg(args, 0).isNullish()) try iterate.each(vm, args[0], .{ Value.obj(w), is_map }, struct {
        fn one(m: *Vm, c: struct { Value, bool }, x: Value) Error!void {
            if (!c[1]) {
                _ = try weakSet(m, c[0], &.{ x, Value.yes });
                return;
            }
            const e = x.object() orelse return m.throw(.TypeError, "Iterator value is not an entry object", .{});
            _ = try weakSet(m, c[0], &.{ try m.getIndex(e, 0), try m.getIndex(e, 1) });
        }
    }.one);
    return Value.obj(w);
}
fn weakSet(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const w = try weakKey(vm, this, args);
    const k = w.key orelse return vm.throw(.TypeError, "Invalid value used as weak map key", .{});
    try object.set(vm, k, w.name, arg(args, 1), val.PropFlags.hidden);
    return this;
}
fn weakGet(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const w = try weakKey(vm, this, args);
    return if (object.find(w.key orelse return Value.undef, w.name)) |p| p.v else Value.undef;
}
fn weakHas(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const w = try weakKey(vm, this, args);
    return Value.boolean(w.key != null and object.find(w.key.?, w.name) != null);
}
fn weakDelete(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const w = try weakKey(vm, this, args);
    const k = w.key orelse return Value.no;
    if (object.find(k, w.name) == null) return Value.no;
    return Value.boolean(try object.delete(vm, k, w.name, false));
}

pub fn install(vm: *Vm) Error!void {
    const make = @import("builtins.sig").constructor;
    _ = try make(vm, "Map", Create(.map).f, 0, vm.proto.map);
    _ = try make(vm, "Set", Create(.set).f, 0, vm.proto.set);
    try vm.method(vm.proto.map, "get", mapGet, 1);
    try vm.method(vm.proto.map, "set", mapSet, 2);
    try vm.method(vm.proto.set, "add", setAdd, 1);
    try Both(.map).install(vm, vm.proto.map);
    try Both(.set).install(vm, vm.proto.set);
    const ws = try vm.newObject();
    try object.set(vm, ws, Value.sym(vm.sym.toStringTag), try vm.str("WeakSet"), .{ .writable = false, .enumerable = false });
    for ([_][]const u8{ "WeakSet", "WeakMap" }, [_]*Object{ ws, vm.proto.weakmap }, 0..) |name, p, i| {
        const c = try make(vm, name, weakCreate, 0, p);
        c.d.native.magic = @intCast(i);
        c.d.native.data = Value.obj(p);
        try vm.method(p, "has", weakHas, 1);
        try vm.method(p, "delete", weakDelete, 1);
        try vm.method(p, if (i == 1) "set" else "add", weakSet, @intCast(i + 1));
        if (i == 1) try vm.method(p, "get", weakGet, 1);
    }
}
