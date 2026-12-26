//! Promises and the queue of what they set off.
const std = @import("std");
const val = @import("value.sig");
const object = @import("object.sig");
const run = @import("run.sig");
const vm_mod = @import("vm.sig");
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const Value = val.Value;
const Object = val.Object;

pub fn new(vm: *Vm) Error!*Object {
    const p = try vm.newOf(.promise, vm.proto.promise);
    p.d = .{ .promise = .{ .result = Value.undef, .waiting = Value.undef, .state = 0, .handled = 0 } };
    return p;
}

/// Queues a call: of a handler with what a promise came to (ok 0 or 1), of a
/// then() with the functions of a promise (2), or of a function alone (3).
fn queue(vm: *Vm, handler: Value, v: Value, how: i32, target: Value) Error!void {
    for ([_]Value{ handler, v, Value.int(how), target }) |x| try object.append(vm, vm.jobs, x);
}
pub fn job(vm: *Vm, f: Value) Error!void {
    return queue(vm, f, Value.undef, 3, Value.undef);
}

pub fn resolve(vm: *Vm, p: *Object, v: Value) Error!void {
    if (p.d.promise.state != 0) return;
    if (v.object()) |o| {
        if (o == p) {
            _ = vm.throw(.TypeError, "Chaining cycle detected for promise #<Promise>", .{}) catch {};
            return settle(vm, p, 2, vm.exception);
        }
        const then_ = object.get(vm, o, Value.str(vm.a.then), v) catch |e| {
            if (e != error.Throw) return e;
            return settle(vm, p, 2, vm.exception);
        };
        if (then_.isCallable()) return queue(vm, then_, v, 2, Value.obj(p));
    }
    return settle(vm, p, 1, v);
}
pub fn reject(vm: *Vm, p: *Object, v: Value) Error!void {
    return settle(vm, p, 2, v);
}
fn settle(vm: *Vm, p: *Object, state: u32, v: Value) Error!void {
    const d = &p.d.promise;
    if (d.state != 0) return;
    d.state = state;
    d.result = v;
    const w = d.waiting;
    d.waiting = Value.undef;
    if (w.object()) |list| {
        var i: u32 = 0;
        while (i < list.d.array.used) : (i += 3) {
            const x = object.itemsOf(list)[i..][0..3].*;
            try queue(vm, x[if (state == 1) 0 else 1], v, @intFromBool(state == 1), x[2]);
        }
    }
    if (state == 2 and d.handled == 0) try object.append(vm, vm.rejected, Value.obj(p));
}
/// `ok` and `bad`: a function, undefined to hand on to `target`, or the
/// generator of an async function.
pub fn subscribe(vm: *Vm, p: *Object, ok: Value, bad: Value, target: Value) Error!void {
    const d = &p.d.promise;
    d.handled = 1;
    if (d.state != 0) return queue(vm, if (d.state == 1) ok else bad, d.result, @intFromBool(d.state == 1), target);
    if (!d.waiting.isObject()) d.waiting = Value.obj(try vm.newArray(3));
    for ([_]Value{ ok, bad, target }) |x| try object.append(vm, d.waiting.asObj(), x);
}
/// Promise.resolve
pub fn from(vm: *Vm, v: Value) Error!*Object {
    if (v.as(.promise)) |p| {
        const c = try vm.get(v, Value.str(vm.a.constructor));
        if (c.eql(try vm.get(Value.obj(vm.proto.promise), Value.str(vm.a.constructor)))) return p;
    }
    const p = try new(vm);
    try resolve(vm, p, v);
    return p;
}
/// The two functions that settle p; only the first call counts.
pub fn functions(vm: *Vm, p: *Object) Error![2]Value {
    const once = Value.cell(try vm.newBox(Value.no));
    var out: [2]Value = undefined;
    for (&out, 0..) |*f, i| {
        const o = try vm.native("", settler, 1);
        o.d.native.data = Value.obj(p);
        o.d.native.data2 = once;
        o.d.native.magic = @intCast(i);
        f.* = Value.obj(o);
    }
    return out;
}
fn settler(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const d = &vm.callee.d.native;
    const once = d.data2.asBox();
    if (once.v.truthy()) return Value.undef;
    once.v = Value.yes;
    const v = if (args.len > 0) args[0] else Value.undef;
    try if (d.magic == 0) resolve(vm, d.data.asObj(), v) else reject(vm, d.data.asObj(), v);
    return Value.undef;
}

pub fn runJobs(vm: *Vm) Error!void {
    const q = vm.jobs;
    while (vm.jobs_at < q.d.array.used) {
        const x = object.itemsOf(q)[vm.jobs_at..][0..4].*;
        for (object.itemsOf(q)[vm.jobs_at..][0..4]) |*v| v.* = Value.undef;
        vm.jobs_at += 4;
        // The front is given back now and then.
        if (vm.jobs_at > 4096 and vm.jobs_at * 2 > q.d.array.used) {
            const s = object.itemsOf(q);
            std.mem.copyForwards(Value, s[0 .. s.len - vm.jobs_at], s[vm.jobs_at..]);
            try object.setLength(vm, q, @intCast(s.len - vm.jobs_at));
            vm.jobs_at = 0;
        }
        vm.ticks -= 20;
        if (vm.ticks < 0) try vm.tick();
        try one(vm, x[0], x[1], x[2].asInt(), x[3]);
    }
    try object.setLength(vm, q, 0);
    vm.jobs_at = 0;
}
fn one(vm: *Vm, handler: Value, v: Value, how: i32, target: Value) Error!void {
    switch (how) {
        2 => {
            const p = target.asObj();
            if (handler.asObj() == vm.promise_then) if (v.as(.promise)) |o| return subscribe(vm, o, Value.undef, Value.undef, target);
            const f = try functions(vm, p);
            _ = vm.call(handler, v, &f) catch |e| {
                if (e != error.Throw) return e;
                _ = try vm.call(f[1], Value.undef, &.{vm.exception});
            };
            return;
        },
        3 => {
            _ = try vm.call(handler, Value.undef, &.{});
            return;
        },
        else => {},
    }
    if (handler.as(.generator)) |g| return run.wake(vm, g, how == 1, v);
    const t = target.object();
    if (!handler.isCallable()) {
        const p = t orelse return;
        return if (how == 1) resolve(vm, p, v) else reject(vm, p, v);
    }
    const r = vm.call(handler, Value.undef, &.{v}) catch |e| {
        if (e != error.Throw) return e;
        if (t) |p| try reject(vm, p, vm.exception);
        return;
    };
    if (t) |p| try resolve(vm, p, r);
}

// ── What scripts see ────────────────────────────────────────────────────────

fn thisPromise(vm: *Vm, v: Value) Error!*Object {
    return v.as(.promise) orelse vm.throw(.TypeError, "Method Promise.prototype.then called on incompatible receiver", .{});
}
fn arg(args: []const Value, i: usize) Value {
    return if (i < args.len) args[i] else Value.undef;
}
fn then(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const p = try thisPromise(vm, this);
    const r = try new(vm);
    if (p.proto != vm.proto.promise) r.proto = p.proto;
    const ok = arg(args, 0);
    const bad = arg(args, 1);
    try subscribe(vm, p, if (ok.isCallable()) ok else Value.undef, if (bad.isCallable()) bad else Value.undef, Value.obj(r));
    return Value.obj(r);
}
fn create(vm: *Vm, _: Value, args: []const Value) Error!Value {
    if (vm.nt.isUndef()) return vm.throw(.TypeError, "Promise constructor cannot be invoked without 'new'", .{});
    const f = arg(args, 0);
    var b: [60]u8 = undefined;
    if (!f.isCallable()) return vm.throw(.TypeError, "Promise resolver {s} is not a function", .{if (f.isObject()) "#<Object>" else try vm.utf8(f, &b)});
    const proto = try vm.protoFor(vm.nt, vm.proto.promise);
    const p = try new(vm);
    p.proto = proto;
    const s = try functions(vm, p);
    _ = vm.call(f, Value.undef, &s) catch |e| {
        if (e != error.Throw) return e;
        _ = try vm.call(s[1], Value.undef, &.{vm.exception});
    };
    return Value.obj(p);
}
fn resolved(vm: *Vm, _: Value, args: []const Value) Error!Value {
    return Value.obj(try from(vm, arg(args, 0)));
}
fn rejected(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const p = try new(vm);
    try reject(vm, p, arg(args, 0));
    return Value.obj(p);
}
fn microtask(vm: *Vm, _: Value, args: []const Value) Error!Value {
    if (!arg(args, 0).isCallable()) return vm.throw(.TypeError, "The callback of queueMicrotask is not a function", .{});
    try job(vm, args[0]);
    return Value.undef;
}
/// (the combinators are in prelude.js)
pub fn install(vm: *Vm) Error!void {
    const c = try @import("builtins.sig").constructor(vm, "Promise", create, 1, vm.proto.promise);
    try vm.method(vm.proto.promise, "then", then, 2);
    vm.promise_then = (try vm.getName(Value.obj(vm.proto.promise), "then")).asObj();
    try vm.method(c, "resolve", resolved, 1);
    try vm.method(c, "reject", rejected, 1);
    try vm.method(vm.global, "queueMicrotask", microtask, 1);
}
