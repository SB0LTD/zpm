//! Going through things: iterators, for-in, generators.
const std = @import("std");
const val = @import("value.sig");
const strings = @import("strings.sig");
const object = @import("object.sig");
const promise = @import("promise.sig");
const run = @import("run.sig");
const vm_mod = @import("vm.sig");
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const Value = val.Value;
const Object = val.Object;

/// What the built-in iterators go through, and what they give.
pub const Kind = enum(u32) { values, keys, entries, string, table_keys, table_values, table_entries, names };

pub fn new(vm: *Vm, of: Value, kind: Kind) Error!*Object {
    const o = try vm.newOf(.iterator, switch (kind) {
        .string => vm.proto.string_iterator,
        .table_keys, .table_values, .table_entries => if (of.asObj().class == .map) vm.proto.map_iterator else vm.proto.set_iterator,
        else => vm.proto.builtin_iterator,
    });
    o.d = .{ .iterator = .{ .of = of, .at = 0, .kind = @intFromEnum(kind), .extra = Value.undef } };
    return o;
}
pub fn entry(vm: *Vm, a: Value, b: Value) Error!Value {
    return Value.obj(try vm.arrayOf(&.{ a, b }));
}
/// The next value of a built-in iterator.
pub fn advance(vm: *Vm, it: *Object) Error!?Value {
    const d = &it.d.iterator;
    if (d.of.isUndef()) return null;
    const kind: Kind = @enumFromInt(d.kind);
    switch (kind) {
        .values, .keys, .entries => {
            const o = d.of.asObj();
            if (o.class == .typed and object.outside(o)) return vm.throw(.TypeError, "The typed array has no elements any more", .{});
            const n = if (o.class == .typed) object.typedLen(o) else try vm.lengthOf(o);
            if (d.at < n) {
                const i = d.at;
                d.at += 1;
                if (kind == .keys) return Value.count(i);
                const v = try vm.getIndex(o, i);
                return if (kind == .values) v else try entry(vm, Value.count(i), v);
            }
        },
        .string => {
            const s = try strings.flat(vm, d.of.asStr());
            if (d.at < s.len) {
                const n = s.chars().point(d.at).n;
                const i = d.at;
                d.at += n;
                if (n == 1 and s.chars().at(i) < 256) return Value.str(try vm.single(@intCast(s.chars().at(i))));
                return Value.str(try strings.sub(vm, s, i, i + n));
            }
        },
        .table_keys, .table_values, .table_entries => {
            const t = d.of.asObj().d.table.store;
            if (@import("tables.sig").next(vm, d.of.asObj(), d)) |e| {
                return switch (kind) {
                    .table_keys => e.key,
                    .table_values => e.v,
                    else => try entry(vm, e.key, e.v),
                };
            }
            _ = t;
        },
        .names => unreachable,
    }
    d.of = Value.undef;
    return null;
}

pub fn result(vm: *Vm, v: Value, done: bool) Error!Value {
    const o = try vm.newObject();
    try object.add(vm, o, Value.str(vm.a.value), v, .{});
    try object.add(vm, o, Value.str(vm.a.done), Value.boolean(done), .{});
    return Value.obj(o);
}
fn builtinNext(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const it = this.as(.iterator) orelse return vm.throw(.TypeError, "next method called on incompatible receiver", .{});
    const v = try advance(vm, it);
    return result(vm, v orelse Value.undef, v == null);
}

/// [iterator, its next]
pub fn open(vm: *Vm, v: Value) Error![2]Value {
    if (v.as(.array)) |a| {
        // The usual array, nobody changed how it goes through its elements.
        if (a.proto == vm.proto.array and a.n == 0) {
            if (object.find(vm.proto.array, Value.sym(vm.sym.iterator))) |p| if (p.v.isObject() and p.v.asObj() == vm.array_values)
                return .{ Value.obj(try new(vm, v, .values)), Value.obj(vm.iter_next) };
        }
    }
    return openWith(vm, v, if (v.isNullish()) Value.undef else try vm.get(v, Value.sym(vm.sym.iterator)));
}
/// The same with the method that was read already.
pub fn openWith(vm: *Vm, v: Value, f: Value) Error![2]Value {
    if (!f.isCallable()) {
        var b: [160]u8 = undefined;
        if (v.isNullish()) return vm.throw(.TypeError, "{s} is not iterable", .{if (v.isNil()) "null" else "undefined"});
        return vm.throw(.TypeError, "{s} is not iterable", .{vm.subject(&b)});
    }
    const it = try vm.call(f, v, &.{});
    if (!it.isObject()) return vm.throw(.TypeError, "Result of the Symbol.iterator method is not an object", .{});
    return .{ it, try vm.get(it, Value.str(vm.a.next)) };
}
pub fn next(vm: *Vm, it: Value, f: Value) Error!?Value {
    if (f.isObject() and f.asObj() == vm.iter_next) if (it.as(.iterator)) |o| return advance(vm, o);
    // A generator goes without the object around its value.
    if (it.as(.generator)) |g| if (f.as(.native)) |n| if (n.d.native.f == @as(*const anyopaque, @ptrCast(&genNext))) {
        const s = try advanceGenerator(vm, g, .next, Value.undef);
        return if (s.done) null else s.v;
    };
    const r = try nextResult(vm, it, f, null);
    if ((try vm.get(r, Value.str(vm.a.done))).truthy()) return null;
    return try vm.get(r, Value.str(vm.a.value));
}
pub fn nextResult(vm: *Vm, it: Value, f: Value, sent: ?Value) Error!Value {
    const r = if (sent) |v| try vm.call(f, it, &.{v}) else try vm.call(f, it, &.{});
    if (!r.isObject()) {
        var b: [60]u8 = undefined;
        return vm.throw(.TypeError, "Iterator result {s} is not an object", .{if (r.isSymbol()) "Symbol()" else try vm.utf8(r, &b)});
    }
    return r;
}
pub fn close(vm: *Vm, it: Value) Error!void {
    if (it.as(.iterator)) |o| if (o.n == 0) if (o.proto) |p| {
        if (p == vm.proto.builtin_iterator or p == vm.proto.map_iterator or p == vm.proto.set_iterator or p == vm.proto.string_iterator) return;
    };
    const f = try vm.get(it, Value.str(vm.a.@"return"));
    if (f.isNullish()) return;
    const r = try vm.call(f, it, &.{});
    if (!r.isObject()) return vm.throw(.TypeError, "The iterator's return() did not give an object", .{});
}
/// Everything that v goes through, behind the elements of an array.
pub fn into(vm: *Vm, a: *Object, v: Value) Error!void {
    const s = try open(vm, v);
    while (try next(vm, s[0], s[1])) |x| try object.append(vm, a, x);
}

/// Goes through v with a function of the engine.
pub fn each(vm: *Vm, v: Value, ctx: anytype, f: *const fn (vm: *Vm, ctx: @TypeOf(ctx), x: Value) Error!void) Error!void {
    return eachOf(vm, try open(vm, v), ctx, f);
}
pub fn eachOf(vm: *Vm, s: [2]Value, ctx: anytype, f: *const fn (vm: *Vm, ctx: @TypeOf(ctx), x: Value) Error!void) Error!void {
    while (try next(vm, s[0], s[1])) |x| {
        f(vm, ctx, x) catch |e| {
            const keep = vm.exception;
            if (e == error.Throw) close(vm, s[0]) catch |q| if (q == error.Stop) return q;
            vm.exception = keep;
            return e;
        };
    }
}

pub fn openAsync(vm: *Vm, v: Value) Error![2]Value {
    if (!v.isNullish()) {
        const f = try vm.get(v, Value.sym(vm.sym.asyncIterator));
        if (f.isCallable()) {
            const it = try vm.call(f, v, &.{});
            if (!it.isObject()) return vm.throw(.TypeError, "Result of the Symbol.asyncIterator method is not an object", .{});
            return .{ it, try vm.get(it, Value.str(vm.a.next)) };
        }
    }
    // A plain iterator whose values are waited for.
    const s = try open(vm, v);
    const o = try vm.newObject();
    for ([_][]const u8{ "next", "return", "throw" }, 0..) |name, i| {
        const f = try vm.native(name, waitingStep, 1);
        f.d.native.data = s[0];
        f.d.native.data2 = s[1];
        f.d.native.magic = @intCast(i);
        try vm.setHidden(o, name, Value.obj(f));
    }
    return .{ Value.obj(o), try vm.getName(Value.obj(o), "next") };
}
fn waitingStep(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const d = vm.callee.d.native;
    const p = try promise.new(vm);
    ofPlain(vm, d.data, d.data2, d.magic, args, p) catch |e| {
        if (e != error.Throw) return e;
        try promise.reject(vm, p, vm.exception);
    };
    return Value.obj(p);
}
/// next (0), return (1) or throw (2) of a plain iterator; the promise p gets
/// the answer when its value is there.
fn ofPlain(vm: *Vm, it: Value, f0: Value, how: u32, args: []const Value, p: *Object) Error!void {
    var f = f0;
    if (how > 0) {
        f = try vm.get(it, Value.str(if (how == 1) vm.a.@"return" else vm.a.throw));
        if (f.isNullish()) {
            if (how == 1) return promise.resolve(vm, p, try result(vm, if (args.len > 0) args[0] else Value.undef, true));
            try close(vm, it);
            return vm.throw(.TypeError, "The iterator does not provide a 'throw' method", .{});
        }
    }
    const r = try vm.call(f, it, args[0..@min(1, args.len)]);
    if (!r.isObject()) return vm.throw(.TypeError, "Iterator result is not an object", .{});
    const over = (try vm.get(r, Value.str(vm.a.done))).truthy();
    const v = try vm.get(r, Value.str(vm.a.value));
    const closes = !over and how != 1;
    const on = promise.from(vm, v) catch |e| {
        if (e == error.Throw and closes) try closeQuietly(vm, it);
        return e;
    };
    const ok = try vm.native("", wrapped, 1);
    ok.d.native.magic = @intFromBool(over);
    var bad = Value.undef;
    if (closes) {
        const b = try vm.native("", failed, 1);
        b.d.native.data = it;
        bad = Value.obj(b);
    }
    try promise.subscribe(vm, on, Value.obj(ok), bad, Value.obj(p));
}
/// Closes it because of an error, which stays the one that counts.
fn closeQuietly(vm: *Vm, it: Value) Error!void {
    const keep = vm.exception;
    close(vm, it) catch |e| if (e != error.Throw) return e;
    vm.exception = keep;
}
fn wrapped(vm: *Vm, _: Value, args: []const Value) Error!Value {
    return result(vm, args[0], vm.callee.d.native.magic == 1);
}
fn failed(vm: *Vm, _: Value, args: []const Value) Error!Value {
    vm.exception = args[0];
    try closeQuietly(vm, vm.callee.d.native.data);
    return error.Throw;
}

// ── for-in ──────────────────────────────────────────────────────────────────

pub fn forIn(vm: *Vm, v: Value) Error!Value {
    const names = try vm.newArray(0);
    const it = try new(vm, Value.obj(names), .names);
    if (v.isNullish()) return Value.obj(it);
    const o = try vm.toObject(v);
    it.d.iterator.extra = Value.obj(o);
    var x: ?*Object = o;
    while (x) |y| : (x = try object.getProto(vm, y)) {
        const k = try object.keys(vm, y, .{ .only_enumerable = true });
        if (k.d.array.used == 0) continue;
        if (names.d.array.used == 0) {
            for (object.itemsOf(k)) |n| try object.append(vm, names, n);
            continue;
        }
        next: for (0..k.d.array.used) |i| {
            const n = object.itemsOf(k)[i];
            for (object.itemsOf(names)) |m| if (object.sameValue(m, n)) continue :next;
            try object.append(vm, names, n);
        }
    }
    return Value.obj(it);
}
pub fn forInNext(vm: *Vm, it: *Object) Error!?Value {
    const d = &it.d.iterator;
    const names = d.of.asObj();
    while (d.at < names.d.array.used) {
        const n = object.itemsOf(names)[d.at];
        d.at += 1;
        if (try object.has(vm, d.extra.asObj(), try strings.keyOf(vm, n))) return n;
    }
    return null;
}

// ── Generators ──────────────────────────────────────────────────────────────

const Step = struct { v: Value, done: bool };
fn advanceGenerator(vm: *Vm, g: *Object, mode: run.Mode, v: Value) Error!Step {
    const d = &g.d.generator;
    if (d.running == 1) return vm.throw(.TypeError, "Generator is already running", .{});
    if (d.state != 1) switch (mode) {
        .next => return .{ .v = Value.undef, .done = true },
        .throw => return vm.throwValue(v),
        .@"return" => return .{ .v = v, .done = true },
    };
    const s = try run.resumeFrame(vm, g, mode, v);
    return .{ .v = try s.v, .done = s.how == .no };
}
fn generatorOf(vm: *Vm, this: Value) Error!*Object {
    if (this.as(.generator)) |g| if (!g.d.generator.link.isObject()) return g;
    return vm.throw(.TypeError, "next method called on incompatible receiver", .{});
}
fn genNext(vm: *Vm, this: Value, args: []const Value) Error!Value {
    return genStep(vm, this, args, .next);
}
fn genThrow(vm: *Vm, this: Value, args: []const Value) Error!Value {
    return genStep(vm, this, args, .throw);
}
fn genReturn(vm: *Vm, this: Value, args: []const Value) Error!Value {
    return genStep(vm, this, args, .@"return");
}
fn genStep(vm: *Vm, this: Value, args: []const Value, mode: run.Mode) Error!Value {
    const s = try advanceGenerator(vm, try generatorOf(vm, this), mode, if (args.len > 0) args[0] else Value.undef);
    return result(vm, s.v, s.done);
}

// Async generators: calls queue up in `link`; state 4 waits for a promise.
// 5: for the value of a return() that it gets then; 6: the same at its end.
pub const ends = 6;

fn asyncNext(vm: *Vm, this: Value, args: []const Value) Error!Value {
    return ask(vm, this, args, .next);
}
fn asyncThrow(vm: *Vm, this: Value, args: []const Value) Error!Value {
    return ask(vm, this, args, .throw);
}
fn asyncReturn(vm: *Vm, this: Value, args: []const Value) Error!Value {
    return ask(vm, this, args, .@"return");
}
fn ask(vm: *Vm, this: Value, args: []const Value, mode: run.Mode) Error!Value {
    const g = this.as(.generator) orelse return vm.throw(.TypeError, "next method called on incompatible receiver", .{});
    const p = try promise.new(vm);
    const q = g.d.generator.link.asObj();
    for ([_]Value{ Value.int(@intCast(@intFromEnum(mode))), if (args.len > 0) args[0] else Value.undef, Value.obj(p) }) |x| try object.append(vm, q, x);
    if (q.d.array.used == 3) try pump(vm, g);
    return Value.obj(p);
}
fn takeFirst(vm: *Vm, q: *Object) Error!Value {
    const s = object.itemsOf(q);
    const p = s[2];
    std.mem.copyForwards(Value, s[0 .. s.len - 3], s[3..]);
    try object.setLength(vm, q, @intCast(s.len - 3));
    return p;
}
fn pump(vm: *Vm, g: *Object) Error!void {
    const d = &g.d.generator;
    const q = d.link.asObj();
    while (q.d.array.used > 0 and d.running == 0 and d.state < 4) {
        const x = object.itemsOf(q)[0..3].*;
        const mode: run.Mode = @enumFromInt(x[0].asInt());
        if (mode == .@"return") {
            // Its value is waited for first.
            if (d.state == 1 and d.frame.?.starts == 1) {
                d.state = 2;
                d.frame = null;
            }
            d.state = if (d.state == 1) 5 else ends;
            return run.awaitFor(vm, g, x[1]);
        }
        if (d.state == 2) {
            const p = (try takeFirst(vm, q)).asObj();
            switch (mode) {
                .next => try promise.resolve(vm, p, try result(vm, Value.undef, true)),
                else => try promise.reject(vm, p, x[1]),
            }
            continue;
        }
        try drive(vm, g, mode, x[1]);
    }
}
fn drive(vm: *Vm, g: *Object, mode: run.Mode, v: Value) Error!void {
    const q = g.d.generator.link.asObj();
    const s = try run.resumeFrame(vm, g, mode, v);
    if (s.how == .await) {
        g.d.generator.state = 4;
        return run.awaitFor(vm, g, s.v catch unreachable);
    }
    const p = (try takeFirst(vm, q)).asObj();
    if (s.v) |x| {
        try promise.resolve(vm, p, try result(vm, x, s.how == .no));
    } else |e| {
        if (e != error.Throw) return e;
        try promise.reject(vm, p, vm.exception);
    }
}
/// What an async generator waited for is there.
pub fn goOn(vm: *Vm, g: *Object, mode: run.Mode, v: Value) Error!void {
    const was = g.d.generator.state;
    if (was == ends) {
        g.d.generator.state = 2;
        const p = (try takeFirst(vm, g.d.generator.link.asObj())).asObj();
        if (mode == .next) try promise.resolve(vm, p, try result(vm, v, true)) else try promise.reject(vm, p, v);
        return pump(vm, g);
    }
    g.d.generator.state = 1;
    try drive(vm, g, if (was == 5 and mode == .next) .@"return" else mode, v);
    try pump(vm, g);
}

fn itself(_: *Vm, this: Value, _: []const Value) Error!Value {
    return this;
}
pub fn install(vm: *Vm) Error!void {
    const p = &vm.proto;
    p.generator.proto = p.iterator;
    p.async_generator.proto = p.async_iterator;
    vm.iter_next = try vm.native("next", builtinNext, 0);
    for ([_]*Object{ p.builtin_iterator, p.map_iterator, p.set_iterator, p.string_iterator }, [_][]const u8{ "Array", "Map", "Set", "String" }) |o, name| {
        o.proto = p.iterator;
        try vm.setHidden(o, "next", Value.obj(vm.iter_next));
        var t: [32]u8 = undefined;
        try @import("builtins.sig").tag(vm, o, std.fmt.bufPrint(&t, "{s} Iterator", .{name}) catch unreachable);
    }
    try object.set(vm, p.iterator, Value.sym(vm.sym.iterator), Value.obj(try vm.native("[Symbol.iterator]", itself, 0)), val.PropFlags.hidden);
    try object.set(vm, p.async_iterator, Value.sym(vm.sym.asyncIterator), Value.obj(try vm.native("[Symbol.asyncIterator]", itself, 0)), val.PropFlags.hidden);
    try vm.method(p.generator, "next", genNext, 1);
    try vm.method(p.generator, "return", genReturn, 1);
    try vm.method(p.generator, "throw", genThrow, 1);
    try vm.method(p.async_generator, "next", asyncNext, 1);
    try vm.method(p.async_generator, "return", asyncReturn, 1);
    try vm.method(p.async_generator, "throw", asyncThrow, 1);
}
