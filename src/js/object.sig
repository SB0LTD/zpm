//! Objects: finding, reading, writing and listing properties.
const std = @import("std");
const val = @import("value.sig");
const strings = @import("strings.sig");
const vm_mod = @import("vm.sig");
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const Value = val.Value;
const Object = val.Object;
const Prop = val.Prop;
const PropFlags = val.PropFlags;

fn cellOf(p: anytype) *val.Cell {
    return @ptrFromInt(@intFromPtr(p) - 8);
}
pub const itemsCell = cellOf;

inline fn hashOf(key: Value) usize {
    const h = ((key.bits >> 4) ^ key.bits) *% 0x9E37_79B9_7F4A_7C15;
    return @intCast(h >> 32);
}
fn indexOf(o: *const Object) []u32 {
    const p: [*]u32 = @ptrCast(o.props.? + o.cap);
    return p[0 .. o.cap * 2];
}

/// An own plain property, by place.
pub fn find(o: *const Object, key: Value) ?*Prop {
    const props = o.props orelse return null;
    if (o.cap <= 8) {
        for (props[0..o.n]) |*p| if (p.key.bits == key.bits) return p;
        return null;
    }
    const t = indexOf(o);
    var i = hashOf(key) & (t.len - 1);
    while (t[i] != 0) : (i = (i + 1) & (t.len - 1)) {
        const p = &props[t[i] - 1];
        if (p.key.bits == key.bits) return p;
    }
    return null;
}

fn growProps(vm: *Vm, o: *Object) Error!void {
    const live = o.n - o.dead;
    const cap: u32 = if (o.cap == 0) 4 else if (live * 2 > o.cap) o.cap * 2 else o.cap;
    const cell = try vm.alloc(.props, 8 + @as(usize, cap) * @sizeOf(Prop) + if (cap > 8) @as(usize, cap) * 8 else 0);
    cell.n = cap;
    const new: [*]Prop = @ptrFromInt(@intFromPtr(cell) + 8);
    var n: u32 = 0;
    if (o.props) |old| for (old[0..o.n]) |p| {
        if (p.key.isHole()) continue;
        new[n] = p;
        n += 1;
    };
    o.props = new;
    o.cap = cap;
    o.n = n;
    o.dead = 0;
    if (cap > 8) {
        const t = indexOf(o);
        for (new[0..n], 1..) |p, i| {
            var k = hashOf(p.key) & (t.len - 1);
            while (t[k] != 0) k = (k + 1) & (t.len - 1);
            t[k] = @intCast(i);
        }
    }
}

/// Adds a property that is not there yet.
pub fn add(vm: *Vm, o: *Object, key: Value, v: Value, flags: PropFlags) Error!void {
    if (o.n == o.cap) try growProps(vm, o);
    const i = o.n;
    o.props.?[i] = .{ .key = key, .v = v, .flags = flags };
    o.n += 1;
    if (o.cap > 8) {
        const t = indexOf(o);
        var k = hashOf(key) & (t.len - 1);
        while (t[k] != 0) k = (k + 1) & (t.len - 1);
        t[k] = i + 1;
    }
}

/// Sets a plain own property, whatever was there.
pub fn set(vm: *Vm, o: *Object, key: Value, v: Value, flags: PropFlags) Error!void {
    if (find(o, key)) |p| {
        p.v = v;
        p.flags = flags;
        return;
    }
    try add(vm, o, key, v, flags);
}

pub inline fn hasItems(o: *const Object) bool {
    return o.class == .array or o.class == .arguments;
}

// ── Array elements ──────────────────────────────────────────────────────────

pub fn itemsOf(o: *const Object) []Value {
    const a = &o.d.array;
    return if (a.items) |p| p[0..a.used] else &.{};
}
/// Room for n elements.
pub fn roomFor(vm: *Vm, o: *Object, n: usize) Error!void {
    const a = &o.d.array;
    if (n <= a.cap) return;
    if (n > 1 << 27) return vm.throw(.RangeError, "Invalid array length", .{});
    const cap = @max(4, n, @min(a.cap + a.cap / 2, 1 << 27));
    const cell = try vm.alloc(.values, 8 + 8 * cap);
    cell.n = @intCast(cap);
    const new: [*]Value = @ptrFromInt(@intFromPtr(cell) + 8);
    if (a.items) |old| @memcpy(new[0..a.used], old[0..a.used]);
    a.items = new;
    a.cap = @intCast(cap);
}
pub fn setItem(vm: *Vm, o: *Object, i: u32, v: Value) Error!void {
    const a = &o.d.array;
    if (i >= a.used) {
        if (i - a.used > 4_000_000) return vm.throw(.RangeError, "Array index too far away", .{});
        try roomFor(vm, o, @as(usize, i) + 1);
        for (a.items.?[a.used..i]) |*h| h.* = Value.hole;
        a.used = i + 1;
        if (a.len < a.used) a.len = a.used;
    }
    a.items.?[i] = v;
}
pub fn append(vm: *Vm, o: *Object, v: Value) Error!void {
    if (o.d.array.used == o.d.array.len and o.d.array.used < o.d.array.cap) {
        o.d.array.items.?[o.d.array.used] = v;
        o.d.array.used += 1;
        o.d.array.len += 1;
        return;
    }
    try setItem(vm, o, o.d.array.len, v);
}
/// It stops at an element that may not be deleted.
pub fn setLength(vm: *Vm, o: *Object, n0: u32) Error!void {
    const a = &o.d.array;
    var n = n0;
    if (n < a.len and o.n > 0) {
        for (o.props.?[0..o.n]) |p| if (p.key.isInt() and p.key.asInt() >= n and !p.flags.configurable) {
            n = @intCast(p.key.asInt() + 1);
        };
        var i: u32 = 0;
        while (i < o.n) {
            const k = o.props.?[i].key;
            // (deleting may take the last ones away)
            if (k.isInt() and k.asInt() >= n) _ = try delete(vm, o, k, false);
            i += 1;
        }
    }
    if (n < a.used) {
        for (a.items.?[n..a.used]) |*v| v.* = Value.undef;
        a.used = n;
    }
    a.len = n;
}

// ── Own properties of every kind ────────────────────────────────────────────

pub const Own = struct {
    v: Value = Value.undef,
    get: Value = Value.undef,
    set: Value = Value.undef,
    flags: PropFlags = .{},
};

/// Names, lengths and prototypes of functions are made when asked for.
pub fn settle(vm: *Vm, o: *Object) Error!void {
    if (!o.flags.lazy) return;
    o.flags.lazy = false;
    const a = &vm.a;
    const quiet = PropFlags{ .writable = false, .enumerable = false };
    if (o.class == .function) {
        const code = o.d.function.code;
        if (find(o, Value.str(a.length)) == null) try add(vm, o, Value.str(a.length), Value.int(code.length), quiet);
        if (find(o, Value.str(a.name)) == null) {
            const n = code.name;
            try add(vm, o, Value.str(a.name), if (n.isString()) n else if (n.isSymbol()) try vm.symbolName(n) else if (n.isInt()) Value.str(try vm.toString(n)) else Value.str(vm.empty), quiet);
        }
        const f = code.flags;
        if (find(o, Value.str(a.prototype)) == null and (f.generator or (!f.arrow and !f.async and !f.method))) {
            const p = try vm.newObject();
            if (f.generator) p.proto = if (f.async) vm.proto.async_generator else vm.proto.generator else try add(vm, p, Value.str(a.constructor), Value.obj(o), PropFlags.hidden);
            try add(vm, o, Value.str(a.prototype), Value.obj(p), .{ .enumerable = false, .configurable = false });
        }
    } else if (o.class == .native) {
        const n = &o.d.native;
        if (find(o, Value.str(a.length)) == null) {
            try add(vm, o, Value.str(a.length), Value.int(n.len), quiet);
            // (it stands before the name)
            if (o.cap <= 8) {
                const ps = o.props.?[0..o.n];
                const l = ps[ps.len - 1];
                std.mem.copyBackwards(Prop, ps[1..], ps[0 .. ps.len - 1]);
                ps[0] = l;
            }
        }
    } else if (o.class == .arguments) {
        const t = vm.root(.thrower).*;
        try add(vm, o, try vm.key("callee"), try pair(vm, t, t), .{ .accessor = true, .writable = false, .enumerable = false, .configurable = false });
    }
}
/// `callee` of strict arguments is made when it is asked for.
fn lazyCallee(vm: *Vm, o: *Object, key: Value) Error!bool {
    if (o.class != .arguments or !o.flags.lazy or !key.eql(try vm.key("callee"))) return false;
    try settle(vm, o);
    return true;
}

pub fn getOwn(vm: *Vm, o: *Object, key: Value) Error!?Own {
    if (o.flags.lazy) try settle(vm, o);
    if (find(o, key)) |p| {
        if (p.flags.accessor) {
            const pair_: *val.Pair = @ptrCast(p.v.asCell());
            return .{ .get = pair_.get, .set = pair_.set, .flags = p.flags };
        }
        return .{ .v = p.v, .flags = p.flags };
    }
    switch (o.class) {
        .array, .arguments => {
            if (key.isInt()) {
                const i: u32 = @intCast(key.asInt());
                const items = itemsOf(o);
                if (i < items.len and !items[i].isHole())
                    return .{ .v = items[i], .flags = .{ .writable = !o.flags.frozen, .configurable = !o.flags.frozen } };
            } else if (o.class == .array and key.eql(Value.str(vm.a.length)))
                return .{ .v = Value.count(o.d.array.len), .flags = .{ .writable = !o.flags.length_fixed and !o.flags.frozen, .enumerable = false, .configurable = false } };
        },
        .string => {
            const s = o.d.boxed.v.asStr();
            if (key.isInt() and key.asInt() < s.len) {
                const i: usize = @intCast(key.asInt());
                return .{ .v = Value.str(try strings.sub(vm, s, i, i + 1)), .flags = .{ .writable = false, .configurable = false } };
            }
            if (key.eql(Value.str(vm.a.length))) return .{ .v = Value.count(s.len), .flags = PropFlags.frozen };
        },
        .typed => if (key.isInt()) {
            const i: u32 = @intCast(key.asInt());
            if (i < typedLen(o)) return .{ .v = try typedGet(vm, o, i) };
        },
        .proxy => return proxyOwn(vm, o, key),
        .host => if (o.flags.exotic) {
            if (try vm.host.get(vm, o, key)) |v| return .{ .v = v };
        },
        else => {},
    }
    return null;
}

pub fn has(vm: *Vm, o0: *Object, key: Value) Error!bool {
    var o: ?*Object = o0;
    while (o) |x| : (o = x.proto) {
        if (x.class == .proxy) {
            const p = try proxyParts(vm, x);
            const trap = try vm.get(p.handler, Value.str(vm.a.has));
            if (trap.isNullish()) return has(vm, p.target, key);
            if ((try vm.call(trap, p.handler, &.{ Value.obj(p.target), try keyValue(vm, key) })).truthy()) return true;
            if (try getOwn(vm, p.target, key)) |own| if (!own.flags.configurable or !try extensible(vm, p.target)) return lies(vm, "has");
            return false;
        }
        if (find(x, key) != null) return true;
        if (x.class == .typed and numeric(vm, key)) return try getOwn(vm, x, key) != null;
        if ((x.flags.exotic or x.flags.lazy or @intFromEnum(x.class) > 0) and try getOwn(vm, x, key) != null) return true;
    }
    return false;
}

/// A key that a typed array takes for a place, there or not: "7", "-1", "1.5".
fn numeric(vm: *Vm, key: Value) bool {
    if (key.isInt()) return true;
    if (!key.isString() or !key.asStr().isFlat()) return false;
    const c = key.asStr().chars();
    if (c.len() == 0 or c.len() > 30) return false;
    if (c.at(0) != '-' and c.at(0) != 'I' and c.at(0) != 'N' and (c.at(0) < '0' or c.at(0) > '9')) return false;
    if (c.eql(.{ .a = "-0" })) return true;
    const x = vm.toNumber(key) catch return false;
    const s = vm.toString(Value.num(x)) catch return false;
    return s.isFlat() and s.chars().eql(c);
}

/// A key as scripts see it.
pub fn keyValue(vm: *Vm, key: Value) Error!Value {
    return if (key.isInt()) Value.str(try vm.toString(key)) else key;
}

pub fn get(vm: *Vm, start: *Object, key: Value, this: Value) Error!Value {
    var o: ?*Object = start;
    while (o) |x| : (o = x.proto) {
        if (find(x, key)) |p| {
            if (!p.flags.accessor) return p.v;
            const pair_: *val.Pair = @ptrCast(p.v.asCell());
            return if (pair_.get.isUndef()) pair_.get else vm.call(pair_.get, this, &.{});
        }
        switch (x.class) {
            .object, .@"error", .map, .set, .promise, .generator, .iterator, .date, .boolean, .number, .symbol, .weak => {},
            .array, .arguments => {
                if (key.isInt()) {
                    const items = itemsOf(x);
                    const i: u32 = @intCast(key.asInt());
                    if (i < items.len and !items[i].isHole()) return items[i];
                } else if (x.class == .array) {
                    if (key.bits == Value.str(vm.a.length).bits) return Value.count(x.d.array.len);
                } else if (try lazyCallee(vm, x, key)) return get(vm, x, key, this);
            },
            .function, .native => if (x.flags.lazy and (key.eql(Value.str(vm.a.prototype)) or key.eql(Value.str(vm.a.name)) or key.eql(Value.str(vm.a.length)))) {
                try settle(vm, x);
                if (find(x, key)) |p| return p.v;
            },
            .proxy => {
                const p = try proxyParts(vm, x);
                const trap = try vm.get(p.handler, Value.str(vm.a.get));
                if (trap.isNullish()) return get(vm, p.target, key, if (this.eql(Value.obj(x))) this else this);
                const v = try vm.call(trap, p.handler, &.{ Value.obj(p.target), try keyValue(vm, key), this });
                if (try getOwn(vm, p.target, key)) |own| if (!own.flags.configurable) {
                    if (if (own.flags.accessor) own.get.isUndef() and !v.isUndef() else !own.flags.writable and !sameValue(own.v, v)) return lies(vm, "get");
                };
                return v;
            },
            .typed => {
                if (key.isInt()) {
                    const i: u32 = @intCast(key.asInt());
                    return if (i < typedLen(x)) typedGet(vm, x, i) else Value.undef;
                }
                if (numeric(vm, key)) return Value.undef;
            },
            else => if (try getOwn(vm, x, key)) |own| return own.v,
        }
    }
    return Value.undef;
}

fn refuse(vm: *Vm, strict: bool, _: *Object, key: Value) Error!void {
    if (!strict) return;
    var buf: [80]u8 = undefined;
    return vm.throw(.TypeError, "Cannot assign to read only property '{s}' of object", .{vm.keyText(key, &buf)});
}

/// Writes through the chain of prototypes, as an assignment does.
pub fn put(vm: *Vm, start: *Object, key: Value, v: Value, this: Value, strict: bool) Error!void {
    var o: ?*Object = start;
    while (o) |x| : (o = x.proto) {
        if (find(x, key)) |p| {
            if (p.flags.accessor) {
                const pair_: *val.Pair = @ptrCast(p.v.asCell());
                if (!pair_.set.isUndef()) {
                    _ = try vm.call(pair_.set, this, &.{v});
                    return;
                }
                if (!strict) return;
                var buf: [80]u8 = undefined;
                return vm.throw(.TypeError, "Cannot set property {s} of object which has only a getter", .{vm.keyText(key, &buf)});
            }
            if (!p.flags.writable) return refuse(vm, strict, x, key);
            if (this.isObject() and this.asObj() == x) {
                p.v = v;
                return;
            }
            break;
        }
        switch (x.class) {
            .array, .arguments => {
                if (key.isInt()) {
                    const i: u32 = @intCast(key.asInt());
                    if (i < x.d.array.used and !x.d.array.items.?[i].isHole()) {
                        if (x.flags.frozen) return refuse(vm, strict, x, key);
                        if (this.isObject() and this.asObj() == x) {
                            x.d.array.items.?[i] = v;
                            return;
                        }
                        break;
                    }
                } else if (x.class == .array and key.eql(Value.str(vm.a.length))) {
                    if (x.flags.length_fixed or x.flags.frozen) return refuse(vm, strict, x, key);
                    const n = try vm.toNumber(v);
                    const u: u32 = if (n >= 0 and n <= 4294967295 and n == @floor(n)) @intFromFloat(n) else return vm.throw(.RangeError, "Invalid array length", .{});
                    try setLength(vm, x, u);
                    if (x.d.array.len != u) return refuse(vm, strict, x, key);
                    return;
                } else if (try lazyCallee(vm, x, key)) return put(vm, x, key, v, this, strict);
            },
            .function, .native => if (x.flags.lazy and (key.eql(Value.str(vm.a.prototype)) or key.eql(Value.str(vm.a.name)) or key.eql(Value.str(vm.a.length)))) {
                try settle(vm, x);
                return put(vm, start, key, v, this, strict);
            },
            .proxy => {
                const p = try proxyParts(vm, x);
                const trap = try vm.get(p.handler, Value.str(vm.a.set));
                if (trap.isNullish()) {
                    // (the proxy itself gets the value; without traps for that, its target)
                    const seen = (p.handler.isObject() and p.handler.asObj().class == .proxy) or try has(vm, p.handler.asObj(), try vm.key("defineProperty")) or try has(vm, p.handler.asObj(), try vm.key("getOwnPropertyDescriptor"));
                    return put(vm, p.target, key, v, if (!seen and this.eql(Value.obj(x))) Value.obj(p.target) else this, strict);
                }
                const ok = try vm.call(trap, p.handler, &.{ Value.obj(p.target), try keyValue(vm, key), v, this });
                if (!ok.truthy() and strict) {
                    var buf: [80]u8 = undefined;
                    return vm.throw(.TypeError, "'set' on proxy: trap returned falsish for property '{s}'", .{vm.keyText(key, &buf)});
                }
                if (ok.truthy()) if (try getOwn(vm, p.target, key)) |own| if (!own.flags.configurable) {
                    if (if (own.flags.accessor) own.set.isUndef() else !own.flags.writable and !sameValue(own.v, v)) return lies(vm, "set");
                };
                return;
            },
            .typed => if (numeric(vm, key)) {
                const i: u32 = if (key.isInt()) @intCast(key.asInt()) else std.math.maxInt(u32);
                if (this.isObject() and this.asObj() == x) return typedSet(vm, x, i, v);
                if (i >= typedLen(x)) return;
                break;
            },
            .host => if (x.flags.exotic) {
                if (try vm.host.put(vm, x, key, v)) return;
            },
            .string => if (try getOwn(vm, x, key) != null) return refuse(vm, strict, x, key),
            else => {},
        }
    }
    const t = this.object() orelse {
        if (strict) {
            var buf: [80]u8 = undefined;
            return vm.throw(.TypeError, "Cannot create property '{s}' on a primitive value", .{vm.keyText(key, &buf)});
        }
        return;
    };
    if (t != start) {
        if (t.class == .proxy) {
            const own = try getOwn(vm, t, key) orelse return defineOwn(vm, t, key, .{ .v = v }, strict);
            if (own.flags.accessor or !own.flags.writable) return refuse(vm, strict, t, key);
            const d = try vm.newObject();
            try vm.setName(d, "value", v);
            return define(vm, t, key, Value.obj(d));
        }
        if (t.class == .typed and numeric(vm, key)) {
            if (key.isInt() and key.asInt() < typedLen(t)) return typedSet(vm, t, @intCast(key.asInt()), v);
            return refuse(vm, strict, t, key);
        }
        if (find(t, key)) |p| {
            if (p.flags.accessor or !p.flags.writable) return refuse(vm, strict, t, key);
            p.v = v;
            return;
        }
    }
    if (key.isInt() and hasItems(t)) {
        if (t.flags.fixed or t.flags.frozen) return notExtensible(vm, strict, key);
        return setItem(vm, t, @intCast(key.asInt()), v);
    }
    if (t.flags.fixed) return notExtensible(vm, strict, key);
    if (t.flags.lazy) try settle(vm, t);
    try add(vm, t, key, v, PropFlags.all);
}
fn notExtensible(vm: *Vm, strict: bool, key: Value) Error!void {
    if (!strict) return;
    var buf: [80]u8 = undefined;
    return vm.throw(.TypeError, "Cannot add property {s}, object is not extensible", .{vm.keyText(key, &buf)});
}

pub fn pair(vm: *Vm, get_: Value, set_: Value) Error!Value {
    const p: *val.Pair = @ptrCast(@alignCast(try vm.alloc(.table, @sizeOf(val.Pair))));
    p.get = get_;
    p.set = set_;
    return Value.cell(p);
}

/// Defines an own property with these flags, the rules for frozen things kept.
pub fn defineOwn(vm: *Vm, o: *Object, key: Value, d: Own, strict: bool) Error!void {
    if (o.class == .proxy) {
        const p = try proxyParts(vm, o);
        const trap = try vm.get(p.handler, try vm.key("defineProperty"));
        if (trap.isNullish()) return defineOwn(vm, p.target, key, d, strict);
        const ok = try vm.call(trap, p.handler, &.{ Value.obj(p.target), try keyValue(vm, key), Value.obj(try fromOwn(vm, d)) });
        if (!ok.truthy() and strict) return vm.throw(.TypeError, "'defineProperty' on proxy: trap returned falsish", .{});
        return;
    }
    if (o.flags.lazy) try settle(vm, o);
    if (hasItems(o)) {
        if (key.isInt() and find(o, key) == null) {
            const i: u32 = @intCast(key.asInt());
            const there = i < o.d.array.used and !o.d.array.items.?[i].isHole();
            if (o.flags.frozen or (o.flags.fixed and !there)) return if (there) redefine(vm, key) else notExtensible(vm, true, key);
            if (i >= o.d.array.len and o.flags.length_fixed) return redefine(vm, key);
            // Elements with flags of their own are kept as properties.
            if (d.flags.plain()) return setItem(vm, o, i, d.v);
            if (there) o.d.array.items.?[i] = Value.hole;
            if (i >= o.d.array.len) o.d.array.len = i + 1;
        } else if (o.class == .array and key.eql(Value.str(vm.a.length))) {
            if (d.flags.accessor) return redefine(vm, key);
            const fixed = o.flags.length_fixed or o.flags.frozen;
            const n = if (d.v.isInt()) @as(f64, @floatFromInt(d.v.asInt())) else try vm.toNumber(d.v);
            if (!(n >= 0 and n <= 4294967295 and n == @floor(n))) return vm.throw(.RangeError, "Invalid array length", .{});
            if (d.flags.configurable or d.flags.enumerable) return redefine(vm, key);
            if (fixed and (d.flags.writable or n != @as(f64, @floatFromInt(o.d.array.len)))) return redefine(vm, key);
            if (!fixed) try setLength(vm, o, @intFromFloat(n));
            if (!d.flags.writable) o.flags.length_fixed = true;
            if (n != @as(f64, @floatFromInt(o.d.array.len))) return redefine(vm, key);
            return;
        }
    }
    if (o.class == .typed and numeric(vm, key)) {
        if (!d.flags.plain() or !key.isInt() or key.asInt() >= typedLen(o)) return redefine(vm, key);
        return typedSet(vm, o, @intCast(key.asInt()), d.v);
    }
    if (o.class == .string) if (try getOwn(vm, o, key)) |old| if (find(o, key) == null) {
        if (!mayBecome(old, d)) return redefine(vm, key);
        return;
    };
    const v = if (d.flags.accessor) try pair(vm, d.get, d.set) else d.v;
    if (find(o, key)) |p| {
        const old = if (p.flags.accessor) blk: {
            const q: *val.Pair = @ptrCast(p.v.asCell());
            break :blk Own{ .get = q.get, .set = q.set, .flags = p.flags };
        } else Own{ .v = p.v, .flags = p.flags };
        if (!mayBecome(old, d)) return redefine(vm, key);
        p.v = v;
        p.flags = d.flags;
        return;
    }
    if (o.flags.fixed) {
        var buf: [80]u8 = undefined;
        return vm.throw(.TypeError, "Cannot define property {s}, object is not extensible", .{vm.keyText(key, &buf)});
    }
    try add(vm, o, key, v, d.flags);
}
/// Whether a property may be defined anew like this.
fn mayBecome(p: Own, d: Own) bool {
    if (p.flags.configurable) return true;
    if (d.flags.configurable or p.flags.enumerable != d.flags.enumerable or p.flags.accessor != d.flags.accessor) return false;
    if (p.flags.accessor) return p.get.eql(d.get) and p.set.eql(d.set);
    return p.flags.writable or (!d.flags.writable and sameValue(p.v, d.v));
}
/// Defines what a descriptor says, over what is there already.
pub fn define(vm: *Vm, o: *Object, key: Value, d: Value) Error!void {
    if (o.class != .proxy) return defineOwn(vm, o, key, try toOwn(vm, d, try getOwn(vm, o, key)), true);
    // Only the fields that it has, read once.
    const from = d.object() orelse return vm.throw(.TypeError, "Property description must be an object", .{});
    const clean = try vm.newObject();
    for ([_][]const u8{ "enumerable", "configurable", "value", "writable", "get", "set" }) |n| {
        if (try fieldOf(vm, from, n)) |v| try vm.setName(clean, n, if (n[0] == 'e' or n[0] == 'c' or n[0] == 'w') Value.boolean(v.truthy()) else v);
    }
    const want = try toOwn(vm, Value.obj(clean), null);
    const p = try proxyParts(vm, o);
    const trap = try vm.get(p.handler, try vm.key("defineProperty"));
    if (trap.isNullish()) return define(vm, p.target, key, Value.obj(clean));
    if (!(try vm.call(trap, p.handler, &.{ Value.obj(p.target), try keyValue(vm, key), Value.obj(clean) })).truthy()) return vm.throw(.TypeError, "'defineProperty' on proxy: trap returned falsish", .{});
    const stuck = try fieldOf(vm, clean, "configurable") != null and !want.flags.configurable;
    const old = try getOwn(vm, p.target, key) orelse {
        if (stuck or !try extensible(vm, p.target)) return lies(vm, "defineProperty");
        return;
    };
    const new = try toOwn(vm, Value.obj(clean), old);
    if (!mayBecome(old, new) or (stuck and old.flags.configurable)) return lies(vm, "defineProperty");
    if (!old.flags.accessor and !new.flags.accessor and !old.flags.configurable and old.flags.writable and !new.flags.writable) return lies(vm, "defineProperty");
}
/// A trap gave an answer that its target rules out.
fn lies(vm: *Vm, trap: []const u8) Error {
    return vm.throw(.TypeError, "'{s}' on proxy: the trap's answer does not fit the proxy target", .{trap});
}
pub fn extensible(vm: *Vm, o: *Object) Error!bool {
    if (o.class != .proxy) return !o.flags.fixed;
    const p = try proxyParts(vm, o);
    const trap = try vm.getName(p.handler, "isExtensible");
    if (trap.isNullish()) return extensible(vm, p.target);
    const is = (try vm.call(trap, p.handler, &.{Value.obj(p.target)})).truthy();
    if (is != try extensible(vm, p.target)) return lies(vm, "isExtensible");
    return is;
}
pub fn preventExtensions(vm: *Vm, o: *Object) Error!bool {
    if (o.class != .proxy) {
        // (what follows its buffer may get more elements)
        if (o.class == .typed and (o.d.typed.follows == 1 or o.d.typed.buffer.d.buffer.room > 0)) return false;
        if (o.flags.lazy) try settle(vm, o);
        o.flags.fixed = true;
        return true;
    }
    const p = try proxyParts(vm, o);
    const trap = try vm.getName(p.handler, "preventExtensions");
    if (trap.isNullish()) return preventExtensions(vm, p.target);
    if (!(try vm.call(trap, p.handler, &.{Value.obj(p.target)})).truthy()) return false;
    if (try extensible(vm, p.target)) return lies(vm, "preventExtensions");
    return true;
}
fn redefine(vm: *Vm, key: Value) Error!void {
    var buf: [80]u8 = undefined;
    return vm.throw(.TypeError, "Cannot redefine property: {s}", .{vm.keyText(key, &buf)});
}

pub fn delete(vm: *Vm, o: *Object, key: Value, strict: bool) Error!bool {
    if (o.class == .proxy) {
        const p = try proxyParts(vm, o);
        const trap = try vm.get(p.handler, try vm.key("deleteProperty"));
        if (trap.isNullish()) return delete(vm, p.target, key, strict);
        const ok = (try vm.call(trap, p.handler, &.{ Value.obj(p.target), try keyValue(vm, key) })).truthy();
        if (!ok and strict) return vm.throw(.TypeError, "'deleteProperty' on proxy: trap returned falsish", .{});
        if (ok) if (try getOwn(vm, p.target, key)) |own| if (!own.flags.configurable or !try extensible(vm, p.target)) return lies(vm, "deleteProperty");
        return ok;
    }
    if (o.flags.lazy) try settle(vm, o);
    if (find(o, key)) |p| {
        if (!p.flags.configurable) return stays(vm, key, strict);
        p.key = Value.hole;
        p.v = Value.undef;
        o.dead += 1;
        // (the last ones go for good, so that a stack of keys stays small)
        if (o.cap <= 8) while (o.n > 0 and o.props.?[o.n - 1].key.isHole()) {
            o.n -= 1;
            o.dead -= 1;
        };
        return true;
    }
    if (hasItems(o) and key.isInt()) {
        const i: u32 = @intCast(key.asInt());
        const items = itemsOf(o);
        if (i < items.len and !items[i].isHole()) {
            if (o.flags.frozen) return stays(vm, key, strict);
            items[i] = Value.hole;
        }
        return true;
    }
    if (o.class == .host and o.flags.exotic) {
        if (try vm.host.delete(vm, o, key)) return true;
    }
    if (o.class != .host) if (try getOwn(vm, o, key)) |own| if (!own.flags.configurable or o.class == .typed) return stays(vm, key, strict);
    return true;
}
fn stays(vm: *Vm, key: Value, strict: bool) Error!bool {
    if (!strict) return false;
    var buf: [80]u8 = undefined;
    return vm.throw(.TypeError, "Cannot delete property '{s}' of object", .{vm.keyText(key, &buf)});
}

/// Own keys in their order: indices going up, names, symbols.
pub const Which = struct { strings: bool = true, symbols: bool = false, only_enumerable: bool = false };
pub fn keys(vm: *Vm, o: *Object, w: Which) Error!*Object {
    const out = try vm.newArray(0);
    if (o.class == .proxy) {
        const p = try proxyParts(vm, o);
        const trap = try vm.get(p.handler, try vm.key("ownKeys"));
        if (trap.isNullish()) return keys(vm, p.target, w);
        const list = try vm.call(trap, p.handler, &.{Value.obj(p.target)});
        const l = list.object() orelse return vm.throw(.TypeError, "CreateListFromArrayLike called on non-object", .{});
        const n = try vm.lengthOf(l);
        const seen = try vm.bare(null);
        for (0..n) |i| {
            const given = try vm.getIndex(l, i);
            if (!given.isString() and !given.isSymbol()) return vm.throw(.TypeError, "'ownKeys' on proxy: the trap gave a key that is no string or symbol", .{});
            const k = try strings.keyOf(vm, given);
            if (find(seen, k) != null) return vm.throw(.TypeError, "'ownKeys' on proxy: trap returned duplicate entries", .{});
            try add(vm, seen, k, Value.undef, .{});
        }
        // What may not go must be there; of one that takes nothing more, all.
        const open = try extensible(vm, p.target);
        const own_keys = try keys(vm, p.target, .{ .symbols = true });
        for (0..own_keys.d.array.used) |i| {
            const k = try strings.keyOf(vm, itemsOf(own_keys)[i]);
            if (find(seen, k) != null) continue;
            const own = try getOwn(vm, p.target, k) orelse continue;
            if (!open or !own.flags.configurable) return lies(vm, "ownKeys");
        }
        if (!open and n != own_keys.d.array.used) return lies(vm, "ownKeys");
        for (0..seen.n) |i| {
            const k = seen.props.?[i].key;
            if (k.isSymbol()) {
                if (!w.symbols) continue;
            } else if (!w.strings) continue;
            if (w.only_enumerable) {
                const d = try getOwn(vm, o, k) orelse continue;
                if (!d.flags.enumerable) continue;
            }
            try append(vm, out, try keyValue(vm, k));
        }
        return out;
    }
    if (o.flags.lazy) try settle(vm, o);
    if (w.strings) {
        // Integer keys kept as properties, sorted.
        var ints: u32 = 0;
        if (o.props) |props| for (props[0..o.n]) |p| {
            if (p.key.isInt() and (p.flags.enumerable or !w.only_enumerable)) ints += 1;
        };
        switch (o.class) {
            .array, .arguments => for (0..o.d.array.used) |i| {
                if (i < o.d.array.used and !o.d.array.items.?[i].isHole()) try append(vm, out, if (ints > 0) Value.count(i) else Value.str(try vm.toString(Value.count(i))));
            },
            .string => for (0..o.d.boxed.v.asStr().len) |i| try append(vm, out, Value.str(try vm.toString(Value.count(i)))),
            .typed => for (0..typedLen(o)) |i| try append(vm, out, Value.str(try vm.toString(Value.count(i)))),
            .host => if (o.flags.exotic) try vm.host.keys(vm, o, out),
            else => {},
        }
        if (ints > 0) {
            const from = if (hasItems(o)) 0 else out.d.array.used;
            for (0..o.n) |i| {
                const p = o.props.?[i];
                if (p.key.isInt() and (p.flags.enumerable or !w.only_enumerable)) try append(vm, out, p.key);
            }
            const part = out.d.array.items.?[from..out.d.array.used];
            std.mem.sortUnstable(Value, part, {}, struct {
                fn less(_: void, a: Value, b: Value) bool {
                    return a.asInt() < b.asInt();
                }
            }.less);
            for (from..out.d.array.used) |i| {
                const s = try vm.toString(out.d.array.items.?[i]);
                out.d.array.items.?[i] = Value.str(s);
            }
        }
        if (!w.only_enumerable and (o.class == .array or o.class == .string)) try append(vm, out, Value.str(vm.a.length));
        for (0..o.n) |i| {
            const p = o.props.?[i];
            if (p.key.isString() and (p.flags.enumerable or !w.only_enumerable)) try append(vm, out, p.key);
        }
    }
    if (w.symbols) for (0..o.n) |i| {
        const p = o.props.?[i];
        if (p.key.isSymbol() and p.key.asSym().how != 1 and (p.flags.enumerable or !w.only_enumerable)) try append(vm, out, p.key);
    };
    return out;
}

pub fn getProto(vm: *Vm, o: *Object) Error!?*Object {
    if (o.class == .proxy) {
        const p = try proxyParts(vm, o);
        const trap = try vm.get(p.handler, try vm.key("getPrototypeOf"));
        if (trap.isNullish()) return getProto(vm, p.target);
        const v = try vm.call(trap, p.handler, &.{Value.obj(p.target)});
        if (!v.isObject() and !v.isNil()) return vm.throw(.TypeError, "'getPrototypeOf' on proxy: trap returned neither object nor null", .{});
        if (!try extensible(vm, p.target) and try getProto(vm, p.target) != v.object()) return lies(vm, "getPrototypeOf");
        return v.object();
    }
    return o.proto;
}
pub fn setProto(vm: *Vm, o: *Object, p: ?*Object) Error!bool {
    if (o.class == .proxy) {
        const x = try proxyParts(vm, o);
        const trap = try vm.get(x.handler, try vm.key("setPrototypeOf"));
        if (trap.isNullish()) return setProto(vm, x.target, p);
        if (!(try vm.call(trap, x.handler, &.{ Value.obj(x.target), if (p) |q| Value.obj(q) else Value.nil })).truthy()) return false;
        if (!try extensible(vm, x.target) and try getProto(vm, x.target) != p) return lies(vm, "setPrototypeOf");
        return true;
    }
    if (o.proto == p) return true;
    if (o.flags.fixed or o == vm.proto.object) return false;
    var x = p;
    while (x) |y| : (x = y.proto) if (y == o) return vm.throw(.TypeError, "Cyclic __proto__ value", .{});
    o.proto = p;
    return true;
}

pub fn sameValue(a: Value, b: Value) bool {
    if (a.eql(b)) return true;
    if (a.isString() and b.isString()) return stringsEqual(a.asStr(), b.asStr());
    if (a.isBig() and b.isBig()) return std.mem.eql(u32, a.asBig().digits(), b.asBig().digits()) and a.asBig().neg == b.asBig().neg;
    return false;
}
/// Equal units; ropes are compared without making them flat only when short.
pub fn stringsEqual(a: *val.String, b: *val.String) bool {
    if (a == b) return true;
    if (a.len != b.len) return false;
    if (a.flags.atom and b.flags.atom) return false;
    if (a.isFlat() and b.isFlat()) return a.chars().eql(b.chars());
    return eqlRopes(a, b);
}
fn eqlRopes(a: *val.String, b: *val.String) bool {
    for (0..a.len) |i| if (unitAt(a, i) != unitAt(b, i)) return false;
    return true;
}
/// One unit of any string.
pub fn unitAt(s0: *val.String, in0: usize) u16 {
    var s = s0;
    var i = in0;
    while (!s.isFlat()) {
        const l = s.left.?;
        if (i < l.len) s = l else {
            i -= l.len;
            s = s.right.?;
        }
    }
    return s.chars().at(i);
}

// ── Descriptors ─────────────────────────────────────────────────────────────

pub fn fromOwn(vm: *Vm, d: Own) Error!*Object {
    const o = try vm.newObject();
    if (d.flags.accessor) {
        try vm.setName(o, "get", d.get);
        try vm.setName(o, "set", d.set);
    } else {
        try vm.setName(o, "value", d.v);
        try vm.setName(o, "writable", Value.boolean(d.flags.writable));
    }
    try vm.setName(o, "enumerable", Value.boolean(d.flags.enumerable));
    try vm.setName(o, "configurable", Value.boolean(d.flags.configurable));
    return o;
}
/// A property descriptor object, over what is there already.
pub fn toOwn(vm: *Vm, dv: Value, old: ?Own) Error!Own {
    const d = dv.object() orelse return vm.throw(.TypeError, "Property description must be an object", .{});
    var r = old orelse Own{ .flags = .{ .writable = false, .enumerable = false, .configurable = false } };
    if (try fieldOf(vm, d, "enumerable")) |v| r.flags.enumerable = v.truthy();
    if (try fieldOf(vm, d, "configurable")) |v| r.flags.configurable = v.truthy();
    const g = try fieldOf(vm, d, "get");
    const s = try fieldOf(vm, d, "set");
    const v = try fieldOf(vm, d, "value");
    const w = try fieldOf(vm, d, "writable");
    if (g != null or s != null) {
        if (v != null or w != null) return vm.throw(.TypeError, "Invalid property descriptor. Cannot both specify accessors and a value or writable attribute", .{});
        for ([_]?Value{ g, s }) |x| if (x) |f| if (!f.isUndef() and !f.isCallable()) return vm.throw(.TypeError, "Getter must be a function", .{});
        if (!r.flags.accessor) r.get = Value.undef;
        if (!r.flags.accessor) r.set = Value.undef;
        r.flags.accessor = true;
        r.flags.writable = false;
        if (g) |x| r.get = x;
        if (s) |x| r.set = x;
    } else if (v != null or w != null) {
        if (r.flags.accessor) {
            r.flags.accessor = false;
            r.flags.writable = false;
            r.v = Value.undef;
        }
        if (v) |x| r.v = x;
        if (w) |x| r.flags.writable = x.truthy();
    }
    return r;
}
fn fieldOf(vm: *Vm, d: *Object, name: []const u8) Error!?Value {
    const k = try vm.key(name);
    if (!try has(vm, d, k)) return null;
    return try get(vm, d, k, Value.obj(d));
}

// ── Proxies ─────────────────────────────────────────────────────────────────

const Parts = struct { target: *Object, handler: Value };
pub fn proxyParts(vm: *Vm, o: *Object) Error!Parts {
    try vm.deep(); // (a proxy may stand for a proxy, and so on)
    const p = o.d.proxy;
    if (!p.handler.isObject()) return vm.throw(.TypeError, "Cannot perform an operation on a proxy that has been revoked", .{});
    return .{ .target = p.target.asObj(), .handler = p.handler };
}
fn proxyOwn(vm: *Vm, o: *Object, key: Value) Error!?Own {
    const p = try proxyParts(vm, o);
    const trap = try vm.get(p.handler, try vm.key("getOwnPropertyDescriptor"));
    if (trap.isNullish()) return getOwn(vm, p.target, key);
    const d = try vm.call(trap, p.handler, &.{ Value.obj(p.target), try keyValue(vm, key) });
    const old = try getOwn(vm, p.target, key);
    if (d.isUndef()) {
        if (old) |own| if (!own.flags.configurable or !try extensible(vm, p.target)) return lies(vm, "getOwnPropertyDescriptor");
        return null;
    }
    if (!d.isObject()) return vm.throw(.TypeError, "'getOwnPropertyDescriptor' on proxy: trap returned neither object nor undefined", .{});
    const open = try extensible(vm, p.target);
    const r = try toOwn(vm, d, null);
    if (old) |own| {
        if (!mayBecome(own, r)) return lies(vm, "getOwnPropertyDescriptor");
        if (!r.flags.configurable and (own.flags.configurable or ((!r.flags.accessor and !r.flags.writable) and own.flags.writable))) return lies(vm, "getOwnPropertyDescriptor");
    } else if (!open or !r.flags.configurable) return lies(vm, "getOwnPropertyDescriptor");
    return r;
}

// ── Typed arrays ────────────────────────────────────────────────────────────

pub const Type = enum(u32) { i8, u8, u8c, i16, u16, i32, u32, f32, f64, i64, u64, f16 };
pub fn sizeOfType(t: Type) u32 {
    return switch (t) {
        .i8, .u8, .u8c => 1,
        .i16, .u16, .f16 => 2,
        .i32, .u32, .f32 => 4,
        else => 8,
    };
}
pub fn typedLen(o: *const Object) u32 {
    const t = &o.d.typed;
    const size = sizeOfType(@enumFromInt(t.type));
    const b = t.buffer.d.buffer.len;
    if (t.off > b) return 0;
    const most = (b - t.off) / size;
    if (t.follows == 1) return most;
    return if (t.len <= most) t.len else 0;
}
/// The buffer is gone, or became too small for it.
pub fn outside(o: *const Object) bool {
    const t = &o.d.typed;
    const b = &t.buffer.d.buffer;
    if (b.data == null or t.off > b.len) return true;
    return t.follows == 0 and t.len > (b.len - t.off) / sizeOfType(@enumFromInt(t.type));
}
pub fn typedBytes(o: *const Object) []u8 {
    const t = &o.d.typed;
    const data = t.buffer.d.buffer.data orelse return &.{};
    return data[t.off..][0 .. @as(usize, typedLen(o)) * sizeOfType(@enumFromInt(t.type))];
}
pub fn typedGet(vm: *Vm, o: *Object, i: u32) Error!Value {
    const t = &o.d.typed;
    return readType(vm, @enumFromInt(t.type), t.buffer.d.buffer.data.? + t.off, i);
}
pub fn readType(vm: *Vm, t: Type, p: [*]const u8, i: usize) Error!Value {
    return switch (t) {
        .i8 => Value.int(@as(i8, @bitCast(p[i]))),
        .u8, .u8c => Value.int(p[i]),
        .i16 => Value.int(std.mem.readInt(i16, p[i * 2 ..][0..2], .little)),
        .u16 => Value.int(std.mem.readInt(u16, p[i * 2 ..][0..2], .little)),
        .i32 => Value.int(std.mem.readInt(i32, p[i * 4 ..][0..4], .little)),
        .u32 => Value.count(std.mem.readInt(u32, p[i * 4 ..][0..4], .little)),
        .f32 => Value.num(@as(f32, @bitCast(std.mem.readInt(u32, p[i * 4 ..][0..4], .little)))),
        .f16 => Value.num(@as(f16, @bitCast(std.mem.readInt(u16, p[i * 2 ..][0..2], .little)))),
        .f64 => Value.num(@as(f64, @bitCast(std.mem.readInt(u64, p[i * 8 ..][0..8], .little)))),
        .i64 => @import("bigint.sig").fromInt(vm, std.mem.readInt(i64, p[i * 8 ..][0..8], .little)),
        .u64 => @import("bigint.sig").fromInt(vm, std.mem.readInt(u64, p[i * 8 ..][0..8], .little)),
    };
}
pub fn typedSet(vm: *Vm, o: *Object, i: u32, v: Value) Error!void {
    const t = &o.d.typed;
    const kind: Type = @enumFromInt(t.type);
    if (kind == .i64 or kind == .u64) {
        const b = try @import("bigint.sig").toU64(vm, v);
        if (i < typedLen(o)) std.mem.writeInt(u64, (t.buffer.d.buffer.data.? + t.off)[@as(usize, i) * 8 ..][0..8], b, .little);
        return;
    }
    const x = if (v.isNumber()) v.asNum() else try vm.toNumber(v);
    if (i >= typedLen(o)) return;
    writeType(kind, t.buffer.d.buffer.data.? + t.off, i, x);
}
pub fn writeType(t: Type, p: [*]u8, i: usize, x: f64) void {
    switch (t) {
        .i8, .u8 => p[i] = @truncate(vm_mod.toU32(x)),
        .u8c => p[i] = if (!(x > 0)) 0 else if (x >= 255) 255 else blk: {
            const f = @floor(x);
            const n: u8 = @intFromFloat(f);
            break :blk if (x - f > 0.5 or (x - f == 0.5 and n & 1 == 1)) n + 1 else n;
        },
        .i16, .u16 => std.mem.writeInt(u16, p[i * 2 ..][0..2], @truncate(vm_mod.toU32(x)), .little),
        .i32, .u32 => std.mem.writeInt(u32, p[i * 4 ..][0..4], vm_mod.toU32(x), .little),
        .f32 => std.mem.writeInt(u32, p[i * 4 ..][0..4], @bitCast(@as(f32, @floatCast(x))), .little),
        .f16 => std.mem.writeInt(u16, p[i * 2 ..][0..2], @bitCast(@as(f16, @floatCast(x))), .little),
        .f64 => std.mem.writeInt(u64, p[i * 8 ..][0..8], @bitCast(x), .little),
        else => {},
    }
}
