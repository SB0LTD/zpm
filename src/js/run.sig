//! The interpreter: a call of a script function, and the instructions.
const std = @import("std");
const val = @import("value.sig");
const heap = @import("heap.sig");
const strings = @import("strings.sig");
const object = @import("object.sig");
const vm_mod = @import("vm.sig");
const bigint = @import("bigint.sig");
const promise = @import("promise.sig");
const iterate = @import("iterate.sig");
const Op = @import("compiler.sig").Op;
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const Value = val.Value;
const Object = val.Object;
const Code = val.Code;

pub const Suspend = enum { no, yield, await };
pub const Mode = enum(u32) { next, throw, @"return" };

const m_try = 0;
const m_sub = 1;
const m_iter = 2;

pub const Run = struct {
    up: ?*Run,
    func: *Object,
    code: *Code,
    this: Value,
    args: []const Value,
    new_target: Value,
    base: usize,
    /// Index into the stack.
    sp: usize,
    pc: u32 = 0,
    suspended: Suspend = .no,
    value: Value = Value.undef,
    /// How a waiting function goes on; `woken` until that is dealt with.
    mode: Mode = .next,
    woken: bool = false,
    /// Called from script to script without a new loop: how many values the
    /// result takes the place of.
    takes: u32 = 0,
    makes: bool = false,
};

pub fn newClosure(vm: *Vm, code: *Code, r: ?*Run) Error!*Object {
    const f = code.flags;
    const o = try vm.newOf(.function, if (f.generator) (if (f.async) vm.proto.async_generator_function else vm.proto.generator_function) else if (f.async) vm.proto.async_function else vm.proto.function);
    o.flags = .{ .callable = true, .lazy = true, .constructor = f.class or (!f.arrow and !f.method and !f.async and !f.generator) };
    o.d = .{ .function = .{ .code = code, .ups = null, .home = null, .fields = null } };
    if (code.n_ups > 0) {
        const cell = try vm.alloc(.raw, 8 + 8 * @as(usize, code.n_ups));
        const ups: [*]*val.Box = @ptrFromInt(@intFromPtr(cell) + 8);
        const x = r orelse return vm.throw(.SyntaxError, "This code needs the variables around it", .{});
        for (code.ups.?[0..code.n_ups], 0..) |u, i| {
            const own = u & 0x8000_0000 != 0;
            const at = u & 0x7FFF_FFFF;
            if (own and at < x.code.n_locals and vm.stack[x.base + at].isBox()) {
                ups[i] = vm.stack[x.base + at].asBox();
            } else if (!own and at < x.code.n_ups) {
                ups[i] = x.func.d.function.ups.?[at];
            } else {
                // (a fault of the compiler: an empty box is safe, whatever is there is not)
                if (val.safe) std.debug.panic("js: a closure takes a variable {x} that has no box", .{u});
                ups[i] = try vm.newBox(Value.hole);
            }
        }
        o.d.function.ups = ups;
    }
    return o;
}

pub fn callFunction(vm: *Vm, func: *Object, this0: Value, args: []const Value, nt: Value) Error!Value {
    const code = func.d.function.code;
    var this = this0;
    if (code.flags.class and nt.isUndef()) {
        var b: [80]u8 = undefined;
        return vm.throw(.TypeError, "Class constructor {s} cannot be invoked without 'new'", .{vm.keyText(code.name, &b)});
    }
    if (!code.flags.strict and !code.flags.arrow and !this.isObject()) {
        this = Value.obj(if (this.isNullish()) vm.global else if (this.isHole()) vm.global else try vm.toObject(this));
    }
    if (code.flags.generator or code.flags.async) return startWaiting(vm, func, this, args);
    return exec(vm, func, this, args, nt);
}

fn exec(vm: *Vm, func: *Object, this: Value, args: []const Value, nt: Value) Error!Value {
    const code = func.d.function.code;
    var r = Run{ .up = vm.top, .func = func, .code = code, .this = this, .args = args, .new_target = nt, .base = vm.sp, .sp = 0 };
    try begin(vm, &r);
    defer {
        vm.sp = r.base;
        vm.top = r.up;
    }
    return loop(vm, &r);
}
/// A plain function called from a script: its Run lies on the value stack.
fn enter(vm: *Vm, func: *Object, this0: Value, args: []const Value, nt: Value, takes: u32) Error!*Run {
    const code = func.d.function.code;
    var this = this0;
    if (!code.flags.strict and !code.flags.arrow and !this.isObject()) {
        this = Value.obj(if (this.isNullish() or this.isHole()) vm.global else try vm.toObject(this));
    }
    const words = @sizeOf(Run) / 8;
    if (vm.sp + words > 500_000) return vm.throw(.RangeError, "Maximum call stack size exceeded", .{});
    const n: *Run = @ptrCast(@alignCast(vm.stack + vm.sp));
    n.* = .{ .up = vm.top, .func = func, .code = code, .this = this, .args = args, .new_target = nt, .base = 0, .sp = 0, .takes = takes, .makes = !nt.isUndef() };
    vm.sp += words;
    begin(vm, n) catch |e| {
        vm.sp -= words;
        return e;
    };
    return n;
}
fn isPlain(f: Value) bool {
    if (!f.isObject() or f.asObj().class != .function) return false;
    const x = f.asObj().d.function.code.flags;
    return !x.class and !x.generator and !x.async;
}
fn begin(vm: *Vm, r: *Run) Error!void {
    const code = r.code;
    const size = @as(usize, code.n_locals) + code.max_stack;
    if (@frameAddress() < vm.stack_low or vm.sp + size > 500_000) return vm.throw(.RangeError, "Maximum call stack size exceeded", .{});
    vm.ticks -= 4;
    if (vm.ticks < 0) try vm.tick();
    const l = vm.stack[vm.sp..][0..size];
    const n = @min(r.args.len, code.n_params);
    @memcpy(l[0..n], r.args[0..n]);
    @memset(l[n..code.n_locals], Value.undef);
    r.base = vm.sp;
    r.sp = r.base + code.n_locals;
    vm.sp += size;
    vm.top = r;
}

pub fn constructFunction(vm: *Vm, func: *Object, args: []const Value, nt: Value) Error!Value {
    const code = func.d.function.code;
    if (code.flags.derived) {
        const r = try exec(vm, func, Value.hole, args, nt);
        if (r.isObject()) return r;
        return vm.throw(.ReferenceError, "Must call super constructor in derived class before accessing 'this' or returning from derived constructor", .{});
    }
    const this = Value.obj(try vm.bare(try vm.protoFor(nt, vm.proto.object)));
    if (func.d.function.fields) |f| try makeFields(vm, f, this);
    const r = try exec(vm, func, this, args, nt);
    return if (r.isObject()) r else this;
}
/// Fields and private methods of a class on a new object.
fn makeFields(vm: *Vm, list: *Object, this: Value) Error!void {
    var i: usize = 0;
    while (i < list.d.array.used) : (i += 3) {
        const items = object.itemsOf(list);
        const k = items[i];
        const kind = items[i + 1].asInt();
        const f = items[i + 2];
        const o = this.asObj();
        switch (kind) {
            0 => {
                const v = if (f.isUndef()) f else try vm.call(f, this, &.{});
                if (k.isSymbol() and k.asSym().how == 1) {
                    if (object.find(o, k) != null) return vm.throw(.TypeError, "Cannot initialize a private field twice on the same object", .{});
                    try object.add(vm, o, k, v, .{});
                } else try object.defineOwn(vm, o, k, .{ .v = v }, true);
            },
            1 => try object.set(vm, o, k, f, .{ .writable = false }),
            else => try accessor(vm, o, k, f, kind == 2, false),
        }
    }
}
/// Adds one half of a getter and setter.
fn accessor(vm: *Vm, o: *Object, k: Value, f: Value, is_get: bool, enumerable: bool) Error!void {
    var g = Value.undef;
    var s = Value.undef;
    if (object.find(o, k)) |p| if (p.flags.accessor) {
        const pair: *val.Pair = @ptrCast(p.v.asCell());
        g = pair.get;
        s = pair.set;
    };
    if (is_get) g = f else s = f;
    try object.set(vm, o, k, try object.pair(vm, g, s), .{ .accessor = true, .writable = false, .enumerable = enumerable });
}

// ── Functions that wait ─────────────────────────────────────────────────────

fn startWaiting(vm: *Vm, func: *Object, this: Value, args: []const Value) Error!Value {
    const f = func.d.function.code.flags;
    const g = try vm.newOf(.generator, if (f.generator) try vm.protoFor(Value.obj(func), if (f.async) vm.proto.async_generator else vm.proto.generator) else vm.proto.object);
    g.d = .{ .generator = .{ .frame = null, .state = 0, .running = 0, .link = Value.undef } };
    var r = Run{ .up = vm.top, .func = func, .code = func.d.function.code, .this = this, .args = args, .new_target = Value.undef, .base = vm.sp, .sp = 0 };
    if (f.generator) {
        // Up to `start`, behind the parameters.
        try begin(vm, &r);
        defer {
            vm.sp = r.base;
            vm.top = r.up;
        }
        _ = try loop(vm, &r);
        try keep(vm, g, &r, 1);
        if (f.async) g.d.generator.link = Value.obj(try vm.newArray(0));
        return Value.obj(g);
    }
    const p = try promise.new(vm);
    g.d.generator.link = Value.obj(p);
    begin(vm, &r) catch |e| {
        if (e != error.Throw) return e;
        try promise.reject(vm, p, vm.exception);
        return Value.obj(p);
    };
    const v = loop(vm, &r);
    const waits = r.suspended != .no;
    if (waits) try keep(vm, g, &r, 0);
    vm.sp = r.base;
    vm.top = r.up;
    try afterStep(vm, g, waits, v);
    return Value.obj(p);
}
/// What an async function did: it waits, returned or threw.
fn afterStep(vm: *Vm, g: *Object, waits: bool, v: Error!Value) Error!void {
    const p = g.d.generator.link.asObj();
    if (waits) {
        const on = v catch unreachable;
        return awaitFor(vm, g, on);
    }
    g.d.generator.state = 2;
    if (v) |x| {
        try promise.resolve(vm, p, x);
    } else |e| {
        if (e != error.Throw) return e;
        try promise.reject(vm, p, vm.exception);
    }
}
pub fn awaitFor(vm: *Vm, g: *Object, v: Value) Error!void {
    const on = promise.from(vm, v) catch |e| {
        if (e != error.Throw) return e;
        const failed = try promise.new(vm);
        try promise.reject(vm, failed, vm.exception);
        return promise.subscribe(vm, failed, Value.obj(g), Value.obj(g), Value.undef);
    };
    try promise.subscribe(vm, on, Value.obj(g), Value.obj(g), Value.undef);
}

fn keep(vm: *Vm, g: *Object, r: *Run, starts: u32) Error!void {
    const n = r.sp - r.base;
    const size = @sizeOf(val.Frame) + n * 8;
    const old = g.d.generator.frame;
    const f: *val.Frame = if (old != null and vm.heap.sizeOf(@ptrCast(old.?)) >= size) old.? else @ptrCast(@alignCast(try vm.alloc(.frame, size + 32)));
    f.starts = starts;
    f.cell.n = @intCast(n);
    f.func = r.func;
    f.this = r.this;
    f.new_target = r.new_target;
    f.pc = r.pc;
    @memcpy(f.values()[0..n], vm.stack[r.base..r.sp]);
    g.d.generator.frame = f;
    g.d.generator.state = 1;
}

const Step = struct { v: Error!Value, how: Suspend };
/// Lets a suspended function go on until it waits again or ends.
pub fn resumeFrame(vm: *Vm, g: *Object, mode: Mode, v: Value) Error!Step {
    const f = g.d.generator.frame.?;
    const code = f.func.d.function.code;
    const size = @as(usize, code.n_locals) + code.max_stack;
    if (@frameAddress() < vm.stack_low or vm.sp + size > 500_000) return vm.throw(.RangeError, "Maximum call stack size exceeded", .{});
    var r = Run{ .up = vm.top, .func = f.func, .code = code, .this = f.this, .args = &.{}, .new_target = f.new_target, .base = vm.sp, .sp = vm.sp + f.cell.n, .pc = f.pc, .mode = mode, .value = v, .woken = f.starts == 0 };
    @memcpy(vm.stack[r.base..r.sp], f.values()[0..f.cell.n]);
    vm.sp += size;
    vm.top = &r;
    g.d.generator.running = 1;
    defer {
        g.d.generator.running = 0;
        vm.sp = r.base;
        vm.top = r.up;
    }
    const out: Error!Value = blk: {
        if (f.starts == 1) {
            // Nothing took part in the body yet.
            if (mode == .throw) break :blk vm.throwValue(v);
            if (mode == .@"return") break :blk v;
        }
        break :blk loop(vm, &r);
    };
    if (r.suspended != .no) try keep(vm, g, &r, 0) else {
        g.d.generator.state = 2;
        g.d.generator.frame = null;
    }
    return .{ .v = out, .how = r.suspended };
}
/// A promise that a function waited for is settled.
pub fn wake(vm: *Vm, g: *Object, ok: bool, v: Value) Error!void {
    if (g.d.generator.state == iterate.ends) return iterate.goOn(vm, g, if (ok) .next else .throw, v);
    const f = g.d.generator.frame orelse return;
    if (f.func.d.function.code.flags.generator) return iterate.goOn(vm, g, if (ok) .next else .throw, v);
    const s = try resumeFrame(vm, g, if (ok) .next else .throw, v);
    try afterStep(vm, g, s.how != .no, s.v);
}

// ── Errors on the way ───────────────────────────────────────────────────────

/// Finds who catches. False: nobody here.
fn unwind(vm: *Vm, r: *Run) Error!bool {
    const floor = r.base + r.code.n_locals;
    while (r.sp > floor) {
        r.sp -= 1;
        const v = vm.stack[r.sp];
        if (!v.isMarker()) continue;
        switch (v.markerKind()) {
            m_try => {
                vm.stack[r.sp] = vm.exception;
                r.sp += 1;
                r.pc = v.markerPc();
                return true;
            },
            m_iter => {
                // [iterator next mark]
                const e = vm.exception;
                const it = vm.stack[r.sp - 2];
                // (one that failed while it was asked is not closed)
                if (it.isObject() and v.markerPc() == 0) {
                    iterate.close(vm, it) catch |x| if (x == error.Stop) return x;
                }
                vm.exception = e;
            },
            else => {},
        }
    }
    return false;
}

fn loop(vm: *Vm, first: *Run) Error!Value {
    while (true) {
        return step(vm, first, vm.top.?) catch |e| {
            if (e != error.Throw) return e;
            while (!try unwind(vm, vm.top.?)) {
                if (vm.top.? == first) return e;
                leave(vm);
            }
            continue;
        };
    }
}
fn leave(vm: *Vm) void {
    const r = vm.top.?;
    vm.sp = r.base - @sizeOf(Run) / 8;
    vm.top = r.up;
}

inline fn u32At(p: [*]const u8) u32 {
    return std.mem.readInt(u32, p[0..4], .little);
}

fn uninitialised(vm: *Vm, name: Value) Error {
    var b: [100]u8 = undefined;
    if (name.isString() and name.asStr() == vm.a.this) return vm.throw(.ReferenceError, "Must call super constructor in derived class before accessing 'this' or returning from derived constructor", .{});
    return vm.throw(.ReferenceError, "Cannot access '{s}' before initialization", .{vm.keyText(name, &b)});
}

fn step(vm: *Vm, first: *Run, now: *Run) Error!Value {
    var r = now;
    var code = r.code;
    var bytes = code.bytes;
    var consts: [*]Value = code.consts orelse undefined;
    var loc = vm.stack + r.base;
    var sp = vm.stack + r.sp;
    var pc = bytes + r.pc;
    var live = true;
    errdefer if (live) {
        r.sp = (@intFromPtr(sp) - @intFromPtr(vm.stack)) / 8;
    };

    r.suspended = .no;
    if (r.woken and pc[0] != @intFromEnum(Op.delegate) and pc[0] != @intFromEnum(Op.delegate_async)) {
        r.woken = false;
        switch (r.mode) {
            .next => {
                sp[0] = r.value;
                sp += 1;
            },
            .throw => return vm.throwValue(r.value),
            .@"return" => {
                // The finally blocks still run.
                live = false;
                if (try finish(vm, r, r.value)) |x| return x;
                live = true;
                sp = vm.stack + r.sp;
                pc = bytes + r.pc;
            },
        }
    }

    while (true) {
        const op: Op = @enumFromInt(pc[0]);
        r.pc = @intCast(@intFromPtr(pc) - @intFromPtr(bytes));
        pc += 1;
        switch (op) {
            .undef => {
                sp[0] = Value.undef;
                sp += 1;
            },
            .nil => {
                sp[0] = Value.nil;
                sp += 1;
            },
            .yes => {
                sp[0] = Value.yes;
                sp += 1;
            },
            .no => {
                sp[0] = Value.no;
                sp += 1;
            },
            .hole => {
                sp[0] = Value.hole;
                sp += 1;
            },
            .int => {
                sp[0] = Value.int(@bitCast(u32At(pc)));
                sp += 1;
                pc += 4;
            },
            .konst => {
                sp[0] = consts[u32At(pc)];
                sp += 1;
                pc += 4;
            },
            .this => {
                sp[0] = r.this;
                sp += 1;
            },
            .callee => {
                sp[0] = Value.obj(r.func);
                sp += 1;
            },
            .home => {
                sp[0] = if (r.func.d.function.home) |h| Value.obj(h) else Value.undef;
                sp += 1;
            },
            .new_target => {
                sp[0] = r.new_target;
                sp += 1;
            },
            .arguments => {
                const a = try vm.arrayOf(r.args);
                a.class = .arguments;
                a.proto = vm.proto.object;
                try object.add(vm, a, Value.str(vm.a.length), Value.count(r.args.len), val.PropFlags.hidden);
                try object.add(vm, a, Value.sym(vm.sym.iterator), Value.obj(vm.array_values), val.PropFlags.hidden);
                if (code.flags.strict or !code.flags.simple_params) a.flags.lazy = true else try object.add(vm, a, try vm.key("callee"), Value.obj(r.func), val.PropFlags.hidden);
                sp[0] = Value.obj(a);
                sp += 1;
            },
            .rest => {
                const n = u32At(pc);
                pc += 4;
                sp[0] = Value.obj(try vm.arrayOf(if (n < r.args.len) r.args[n..] else &.{}));
                sp += 1;
            },
            .import_meta => {
                const o = try vm.newObject();
                if (code.source) |s| try vm.setName(o, "url", Value.str(s.name));
                sp[0] = Value.obj(o);
                sp += 1;
            },
            .loc => {
                sp[0] = loc[u32At(pc)];
                sp += 1;
                pc += 4;
            },
            .put_loc => {
                sp -= 1;
                loc[u32At(pc)] = sp[0];
                pc += 4;
            },
            .set_loc => {
                loc[u32At(pc)] = (sp - 1)[0];
                pc += 4;
            },
            .loc_check => {
                const v = loc[u32At(pc)];
                if (v.isHole()) return uninitialised(vm, consts[u32At(pc + 4)]);
                sp[0] = v;
                sp += 1;
                pc += 8;
            },
            .put_loc_check => {
                const l = &loc[u32At(pc)];
                const name = u32At(pc + 4);
                pc += 8;
                try mayStore(vm, l.*, name, consts);
                sp -= 1;
                l.* = sp[0];
            },
            .uninit => {
                loc[u32At(pc)] = Value.hole;
                pc += 4;
            },
            .box => {
                sp[0] = loc[u32At(pc)].asBox().v;
                sp += 1;
                pc += 4;
            },
            .put_box => {
                sp -= 1;
                loc[u32At(pc)].asBox().v = sp[0];
                pc += 4;
            },
            .set_box => {
                loc[u32At(pc)].asBox().v = (sp - 1)[0];
                pc += 4;
            },
            .box_check => {
                const v = loc[u32At(pc)].asBox().v;
                if (v.isHole()) return uninitialised(vm, consts[u32At(pc + 4)]);
                sp[0] = v;
                sp += 1;
                pc += 8;
            },
            .put_box_check => {
                const b = loc[u32At(pc)].asBox();
                const name = u32At(pc + 4);
                pc += 8;
                try mayStore(vm, b.v, name, consts);
                sp -= 1;
                b.v = sp[0];
            },
            .new_box => {
                const b = try vm.newBox(if (pc[4] == 1) Value.hole else Value.undef);
                loc[u32At(pc)] = Value.cell(b);
                pc += 5;
            },
            .wrap_box => {
                const l = &loc[u32At(pc)];
                l.* = Value.cell(try vm.newBox(l.*));
                pc += 4;
            },
            .copy_box => {
                const l = &loc[u32At(pc)];
                l.* = Value.cell(try vm.newBox(l.asBox().v));
                pc += 4;
            },
            .module_box => {
                // The module's boxes are its `this` until it runs.
                const list = r.func.d.function.home.?;
                loc[u32At(pc)] = list.d.array.items.?[u32At(pc + 4)];
                pc += 8;
            },
            .up => {
                sp[0] = r.func.d.function.ups.?[u32At(pc)].v;
                sp += 1;
                pc += 4;
            },
            .put_up => {
                sp -= 1;
                r.func.d.function.ups.?[u32At(pc)].v = sp[0];
                pc += 4;
            },
            .set_up => {
                r.func.d.function.ups.?[u32At(pc)].v = (sp - 1)[0];
                pc += 4;
            },
            .up_check => {
                const v = r.func.d.function.ups.?[u32At(pc)].v;
                if (v.isHole()) return uninitialised(vm, consts[u32At(pc + 4)]);
                sp[0] = v;
                sp += 1;
                pc += 8;
            },
            .put_up_check, .set_up_check => {
                const b = r.func.d.function.ups.?[u32At(pc)];
                const name = u32At(pc + 4);
                pc += 8;
                try mayStore(vm, b.v, name, consts);
                b.v = (sp - 1)[0];
                if (op == .put_up_check) sp -= 1;
            },
            .global, .global_typeof => {
                const k = u32At(pc);
                pc += 4;
                const c = consts[k + 1];
                if (c.isCell()) {
                    const v = c.asBox().v;
                    if (v.isHole()) return uninitialised(vm, consts[k]);
                    sp[0] = v;
                } else if (c.isInt() and @as(u32, @bitCast(c.asInt())) < vm.global.n and vm.global.props.?[@intCast(c.asInt())].key.eql(consts[k]) and !vm.global.props.?[@intCast(c.asInt())].flags.accessor) {
                    sp[0] = vm.global.props.?[@intCast(c.asInt())].v;
                } else sp[0] = try getGlobal(vm, consts + k, op == .global_typeof);
                sp += 1;
            },
            .put_global => {
                const k = u32At(pc);
                pc += 4;
                try putGlobal(vm, consts + k, (sp - 1)[0], code.flags.strict);
            },
            .init_lexical => {
                const p = object.find(vm.lexicals, consts[u32At(pc)]).?;
                pc += 4;
                sp -= 1;
                p.v.asBox().v = sp[0];
            },
            .declare_var => {
                const name = consts[u32At(pc)];
                pc += 4;
                if (object.find(vm.lexicals, name) != null) return declared(vm, name);
                if (object.find(vm.global, name) == null) try object.add(vm, vm.global, name, Value.undef, .{ .configurable = false });
            },
            .declare_lexical => {
                const name = consts[u32At(pc)];
                const is_const = pc[4] == 1;
                pc += 5;
                if (object.find(vm.lexicals, name) != null) return declared(vm, name);
                if (object.find(vm.global, name)) |p| if (!p.flags.configurable) return declared(vm, name);
                try object.add(vm, vm.lexicals, name, Value.cell(try vm.newBox(Value.hole)), .{ .writable = !is_const });
            },
            .declare_func => {
                sp -= 1;
                const name = consts[u32At(pc)];
                pc += 4;
                if (object.find(vm.lexicals, name) != null) return declared(vm, name);
                try object.set(vm, vm.global, name, sp[0], .{ .configurable = false });
            },
            .delete_global => {
                sp[0] = Value.boolean(try object.delete(vm, vm.global, consts[u32At(pc)], code.flags.strict));
                sp += 1;
                pc += 4;
            },
            .member => {
                const k = consts[u32At(pc)];
                const v = (sp - 1)[0];
                if (v.isObject()) {
                    const o = v.asObj();
                    const g = pc[4];
                    if (g < o.n) {
                        const p = &o.props.?[g];
                        if (p.key.bits == k.bits and !p.flags.accessor) {
                            (sp - 1)[0] = p.v;
                            pc += 5;
                            continue;
                        }
                    }
                    if (object.find(o, k)) |p| if (!p.flags.accessor) {
                        const at = (@intFromPtr(p) - @intFromPtr(o.props.?)) / @sizeOf(val.Prop);
                        if (at < 256) @constCast(pc)[4] = @intCast(at);
                        (sp - 1)[0] = p.v;
                        pc += 5;
                        continue;
                    };
                }
                (sp - 1)[0] = try vm.get(v, k);
                pc += 5;
            },
            .member2 => {
                sp[0] = try vm.get((sp - 1)[0], consts[u32At(pc)]);
                sp += 1;
                pc += 5;
            },
            .put_member => {
                const k = consts[u32At(pc)];
                const g = pc[4];
                const t = (sp - 2)[0];
                const v = (sp - 1)[0];
                done: {
                    if (t.isObject()) {
                        const o = t.asObj();
                        if (g < o.n) {
                            const p = &o.props.?[g];
                            if (p.key.bits == k.bits and p.flags.writable and !p.flags.accessor) {
                                p.v = v;
                                break :done;
                            }
                        }
                        if (object.find(o, k)) |p| {
                            const at = (@intFromPtr(p) - @intFromPtr(o.props.?)) / @sizeOf(val.Prop);
                            if (at < 256) @constCast(pc)[4] = @intCast(at);
                        }
                    }
                    try vm.put(t, k, v, code.flags.strict);
                }
                pc += 5;
                sp -= 1;
                (sp - 1)[0] = v;
            },
            .index => {
                const k = (sp - 1)[0];
                const t = (sp - 2)[0];
                const v = try getIndexed(vm, t, k);
                sp -= 1;
                (sp - 1)[0] = v;
            },
            .index2 => (sp - 1)[0] = try getIndexed(vm, (sp - 2)[0], (sp - 1)[0]),
            .put_index => {
                const t = (sp - 3)[0];
                const k = (sp - 2)[0];
                const v = (sp - 1)[0];
                done: {
                    if (k.isInt() and k.asInt() >= 0 and t.isObject()) {
                        const o = t.asObj();
                        const i: u32 = @intCast(k.asInt());
                        if (o.class == .array and i < o.d.array.used and !o.flags.frozen and !o.d.array.items.?[i].isHole()) {
                            o.d.array.items.?[i] = v;
                            break :done;
                        }
                        if (o.class == .typed) {
                            try object.typedSet(vm, o, i, v);
                            break :done;
                        }
                    }
                    if (t.isNullish()) try vm.put(t, if (k.isObject()) Value.undef else k, v, true);
                    const key = try strings.keyOf(vm, k);
                    try vm.put(t, key, v, code.flags.strict);
                }
                sp -= 2;
                (sp - 1)[0] = v;
            },
            .to_key => {
                const v = (sp - 1)[0];
                if (!v.isInt() and !v.isSymbol()) (sp - 1)[0] = try strings.keyOf(vm, v);
            },
            .super_get => {
                if (!(sp - 2)[0].isObject()) return vm.throw(.SyntaxError, "'super' keyword unexpected here", .{});
                const home = (sp - 2)[0].asObj();
                const k = try strings.keyOf(vm, (sp - 1)[0]);
                const v = if (home.proto) |p| try object.get(vm, p, k, (sp - 3)[0]) else Value.undef;
                sp -= 2;
                (sp - 1)[0] = v;
            },
            .super_put => {
                const v = (sp - 1)[0];
                if (!(sp - 3)[0].isObject()) return vm.throw(.SyntaxError, "'super' keyword unexpected here", .{});
                const k = try strings.keyOf(vm, (sp - 2)[0]);
                const home = (sp - 3)[0].asObj();
                const this = (sp - 4)[0];
                try object.put(vm, home.proto orelse home, k, v, this, true);
                sp -= 3;
                (sp - 1)[0] = v;
            },
            .delete_member => {
                const o = try vm.toObject((sp - 1)[0]);
                (sp - 1)[0] = Value.boolean(try object.delete(vm, o, consts[u32At(pc)], code.flags.strict));
                pc += 4;
            },
            .delete_index => {
                const o = try vm.toObject((sp - 2)[0]);
                const ok = try object.delete(vm, o, try strings.keyOf(vm, (sp - 1)[0]), code.flags.strict);
                sp -= 1;
                (sp - 1)[0] = Value.boolean(ok);
            },
            .private_name => {
                const s = try vm.newSymbol(consts[u32At(pc)]);
                s.how = 1;
                pc += 4;
                sp[0] = Value.sym(s);
                sp += 1;
            },
            .private_get => {
                const k = (sp - 1)[0];
                const t = (sp - 2)[0];
                const p = (if (t.isObject()) object.find(t.asObj(), k) else null) orelse return noPrivate(vm, k, "read");
                var v = p.v;
                if (p.flags.accessor) {
                    const pair: *val.Pair = @ptrCast(p.v.asCell());
                    if (pair.get.isUndef()) return vm.throw(.TypeError, "A private accessor was defined without a getter", .{});
                    v = try vm.call(pair.get, t, &.{});
                }
                sp -= 1;
                (sp - 1)[0] = v;
            },
            .private_put => {
                const v = (sp - 1)[0];
                const k = (sp - 2)[0];
                const t = (sp - 3)[0];
                const p = (if (t.isObject()) object.find(t.asObj(), k) else null) orelse return noPrivate(vm, k, "write");
                if (p.flags.accessor) {
                    const pair: *val.Pair = @ptrCast(p.v.asCell());
                    if (pair.set.isUndef()) return vm.throw(.TypeError, "A private accessor was defined without a setter", .{});
                    _ = try vm.call(pair.set, t, &.{v});
                } else if (!p.flags.writable) return vm.throw(.TypeError, "Private method is not writable", .{}) else p.v = v;
                sp -= 2;
                (sp - 1)[0] = v;
            },
            .private_in => {
                const k = (sp - 1)[0];
                const t = (sp - 2)[0];
                if (!t.isObject()) return vm.throw(.TypeError, "Cannot use 'in' operator to search for a private name in a value that is no object", .{});
                sp -= 1;
                (sp - 1)[0] = Value.boolean(object.find(t.asObj(), k) != null);
            },
            .define => {
                const o = (sp - 2)[0].asObj();
                const k = consts[u32At(pc)];
                pc += 4;
                try object.set(vm, o, k, (sp - 1)[0], .{});
                sp -= 1;
            },
            .define_key => {
                const o = (sp - 3)[0].asObj();
                const k = (sp - 2)[0];
                const v = (sp - 1)[0];
                if (pc[0] == 1) nameClosure(v, k);
                pc += 1;
                try object.set(vm, o, k, v, .{});
                sp -= 2;
            },
            .define_method, .define_method_key => {
                const f = (sp - 1)[0];
                const computed = op == .define_method_key;
                const k = if (computed) (sp - 2)[0] else consts[u32At(pc)];
                if (!computed) pc += 4;
                const how = pc[0];
                pc += 1;
                if (computed) nameClosure(f, if (how & 3 == 0) k else try prefixed(vm, k, how & 3 == 1));
                sp -= @as(usize, if (computed) 2 else 1);
                const o = (sp - 1)[0].asObj();
                f.asObj().d.function.home = o;
                const enumerable = how & 4 != 0;
                switch (how & 3) {
                    0 => {
                        if (o.flags.lazy) try object.settle(vm, o);
                        try object.set(vm, o, k, f, .{ .enumerable = enumerable, .writable = !(k.isSymbol() and k.asSym().how == 1) });
                    },
                    else => |h| {
                        if (o.flags.lazy) try object.settle(vm, o);
                        try accessor(vm, o, k, f, h == 1, enumerable);
                    },
                }
            },
            .set_proto => {
                sp -= 1;
                const o = (sp - 1)[0].asObj();
                if (sp[0].isObject()) o.proto = sp[0].asObj() else if (sp[0].isNil()) o.proto = null;
            },
            .copy_props => {
                const from = (sp - 1)[0];
                if (!from.isNullish()) try copyProps(vm, (sp - 2)[0].asObj(), try vm.toObject(from), &.{});
                sp -= 1;
            },
            .omit => {
                const n = u32At(pc);
                pc += 4;
                const o = try vm.newObject();
                const from = try vm.toObject((sp - 1)[0]);
                try copyProps(vm, o, from, (sp - 1 - n)[0..n]);
                sp -= n;
                (sp - 1)[0] = Value.obj(o);
            },
            .object => {
                sp[0] = Value.obj(try vm.newObject());
                sp += 1;
            },
            .array => {
                const n = u32At(pc);
                pc += 4;
                const a = try vm.arrayOf((sp - n)[0..n]);
                sp -= n;
                sp[0] = Value.obj(a);
                sp += 1;
            },
            .push => {
                try object.append(vm, (sp - 2)[0].asObj(), (sp - 1)[0]);
                sp -= 1;
            },
            .push_hole => {
                const a = &(sp - 1)[0].asObj().d.array;
                a.len += 1;
            },
            .push_spread => {
                try iterate.into(vm, (sp - 2)[0].asObj(), (sp - 1)[0]);
                sp -= 1;
            },
            .regexp => {
                sp[0] = Value.obj(try @import("regexp.sig").create(vm, consts[u32At(pc)].asStr(), consts[u32At(pc + 4)].asStr(), vm.proto.regexp));
                sp += 1;
                pc += 8;
            },
            .template_object => {
                const c = consts + u32At(pc);
                pc += 4;
                if (c[0].isUndef()) {
                    const n: usize = @intCast(c[1].asInt());
                    const cooked = try vm.newArray(n);
                    const raw = try vm.newArray(n);
                    for (0..n) |i| {
                        try object.append(vm, cooked, c[2 + 2 * i]);
                        try object.append(vm, raw, c[3 + 2 * i]);
                    }
                    raw.flags.fixed = true;
                    raw.flags.frozen = true;
                    try object.add(vm, cooked, Value.str(vm.a.raw), Value.obj(raw), val.PropFlags.frozen);
                    cooked.flags.fixed = true;
                    cooked.flags.frozen = true;
                    c[0] = Value.obj(cooked);
                }
                sp[0] = c[0];
                sp += 1;
            },
            .closure => {
                const k: *Code = @ptrCast(@alignCast(consts[u32At(pc)].asCell()));
                pc += 4;
                sp[0] = Value.obj(try newClosure(vm, k, r));
                sp += 1;
            },
            .class_make => {
                const base = (sp - 2)[0];
                const ctor = (sp - 1)[0].asObj();
                const p = try vm.newObject();
                if (!base.isHole()) {
                    if (base.isNil()) p.proto = null else {
                        if (!base.isObject() or !base.asObj().flags.constructor) {
                            var b: [100]u8 = undefined;
                            return vm.throw(.TypeError, "Class extends value {s} is not a constructor or null", .{vm.keyText(Value.str(try vm.text(if (base.isObject()) try vm.str("#<Object>") else base)), &b)});
                        }
                        const q = try vm.get(base, Value.str(vm.a.prototype));
                        if (!q.isObject() and !q.isNil()) return vm.throw(.TypeError, "Class extends value does not have valid prototype property", .{});
                        p.proto = q.object();
                        ctor.proto = base.asObj();
                    }
                }
                ctor.d.function.home = p;
                try object.add(vm, ctor, Value.str(vm.a.prototype), Value.obj(p), val.PropFlags.frozen);
                try object.settle(vm, ctor);
                try object.add(vm, p, Value.str(vm.a.constructor), Value.obj(ctor), val.PropFlags.hidden);
                (sp - 2)[0] = Value.obj(ctor);
                (sp - 1)[0] = Value.obj(p);
            },
            .field => {
                const kind = pc[0];
                pc += 1;
                const ctor = (sp - 4)[0].asObj();
                const f = (sp - 1)[0];
                const list = ctor.d.function.fields orelse blk: {
                    const a = try vm.newArray(3);
                    ctor.d.function.fields = a;
                    break :blk a;
                };
                if (f.isObject()) f.asObj().d.function.home = (sp - 3)[0].asObj();
                try object.append(vm, list, (sp - 2)[0]);
                try object.append(vm, list, Value.int(kind));
                try object.append(vm, list, f);
                sp -= 2;
            },
            .static_field => {
                const ctor = (sp - 4)[0];
                const k = (sp - 2)[0];
                const f = (sp - 1)[0];
                var v = Value.undef;
                if (f.isObject()) {
                    f.asObj().d.function.home = ctor.asObj();
                    v = try vm.call(f, ctor, &.{});
                }
                if (!k.isHole()) try object.defineOwn(vm, ctor.asObj(), k, .{ .v = v }, true);
                sp -= 2;
            },
            .default_ctor => {
                const f = r.func;
                if (code.flags.derived) {
                    const p = f.proto orelse return vm.throw(.TypeError, "Super constructor is not a constructor", .{});
                    const this = try vm.construct(Value.obj(p), r.args, r.new_target);
                    if (f.d.function.fields) |l| try makeFields(vm, l, this);
                    (sp - 1)[0] = this;
                }
            },
            .call => {
                const n = u32At(pc);
                pc += 4;
                const args = (sp - n)[0..n];
                const f = (sp - n - 1)[0];
                if (isPlain(f)) {
                    const x = try enter(vm, f.asObj(), Value.undef, args, Value.undef, n);
                    r.sp = (@intFromPtr(sp) - @intFromPtr(vm.stack)) / 8;
                    r = x;
                    code = r.code;
                    bytes = code.bytes;
                    consts = code.consts orelse undefined;
                    loc = vm.stack + r.base;
                    sp = vm.stack + r.sp;
                    pc = bytes;
                    continue;
                }
                const v = try vm.call(f, Value.undef, args);
                sp -= n;
                (sp - 1)[0] = v;
            },
            .call_method => {
                const n = u32At(pc);
                pc += 4;
                const args = (sp - n)[0..n];
                const f = (sp - n - 1)[0];
                const this = (sp - n - 2)[0];
                if (isPlain(f)) {
                    const x = try enter(vm, f.asObj(), this, args, Value.undef, n + 1);
                    r.sp = (@intFromPtr(sp) - @intFromPtr(vm.stack)) / 8;
                    r = x;
                    code = r.code;
                    bytes = code.bytes;
                    consts = code.consts orelse undefined;
                    loc = vm.stack + r.base;
                    sp = vm.stack + r.sp;
                    pc = bytes;
                    continue;
                }
                const v = try vm.call(f, this, args);
                sp -= n + 1;
                (sp - 1)[0] = v;
            },
            .apply => {
                const v = try vm.call((sp - 2)[0], (sp - 3)[0], object.itemsOf((sp - 1)[0].asObj()));
                sp -= 2;
                (sp - 1)[0] = v;
            },
            .new => {
                const n = u32At(pc);
                pc += 4;
                const f = (sp - n - 1)[0];
                if (f.isObject() and f.asObj().class == .function and f.asObj().flags.constructor and !f.asObj().d.function.code.flags.derived) {
                    const o = f.asObj();
                    const this = Value.obj(try vm.bare(try vm.protoFor(f, vm.proto.object)));
                    if (o.d.function.fields) |l| try makeFields(vm, l, this);
                    const x = try enter(vm, o, this, (sp - n)[0..n], f, n);
                    r.sp = (@intFromPtr(sp) - @intFromPtr(vm.stack)) / 8;
                    r = x;
                    code = r.code;
                    bytes = code.bytes;
                    consts = code.consts orelse undefined;
                    loc = vm.stack + r.base;
                    sp = vm.stack + r.sp;
                    pc = bytes;
                    continue;
                }
                const v = try vm.construct(f, (sp - n)[0..n], f);
                sp -= n;
                (sp - 1)[0] = v;
            },
            .new_apply => {
                const f = (sp - 2)[0];
                const v = try vm.construct(f, object.itemsOf((sp - 1)[0].asObj()), f);
                sp -= 1;
                (sp - 1)[0] = v;
            },
            .super_apply => {
                const f = (sp - 3)[0].asObj();
                const p = f.proto;
                if (p == null or !p.?.flags.constructor) return vm.throw(.TypeError, "Super constructor is not a constructor", .{});
                const v = try vm.construct(Value.obj(p.?), object.itemsOf((sp - 1)[0].asObj()), (sp - 2)[0]);
                sp -= 2;
                (sp - 1)[0] = v;
            },
            .super_new => return vm.throw(.SyntaxError, "'super' keyword unexpected here", .{}),
            .eval => {
                const n = u32At(pc);
                const here = consts[u32At(pc + 4)].asObj();
                pc += 8;
                const all = n == 0xFFFF_FFFF;
                const count = if (all) 1 else n;
                const args = if (all) object.itemsOf((sp - 1)[0].asObj()) else (sp - n)[0..n];
                const f = (sp - count - 1)[0];
                const v = if (f.isObject() and f.asObj() == vm.eval_function) try directEval(vm, r, here, if (args.len > 0) args[0] else Value.undef) else try vm.call(f, Value.undef, args);
                sp -= count;
                (sp - 1)[0] = v;
            },
            .to_object => (sp - 1)[0] = Value.obj(try vm.toObject((sp - 1)[0])),
            .vars_object => {
                sp[0] = Value.obj(try vm.bare(null));
                sp += 1;
            },
            .with_get, .with_put => {
                const k = try strings.key(vm, consts[u32At(pc)].asStr());
                const how = pc[4];
                const o = (sp - 1)[0].asObj();
                if (!try holds(vm, o, k, how & 1 != 0)) {
                    sp -= 1;
                    pc += 9;
                    continue;
                }
                if (op == .with_put) {
                    try object.put(vm, o, k, (sp - 2)[0], Value.obj(o), code.flags.strict);
                    sp -= 2;
                } else if (how & 4 != 0) {
                    (sp - 1)[0] = Value.boolean(try object.delete(vm, o, k, false));
                } else {
                    const v = try object.get(vm, o, k, Value.obj(o));
                    if (how & 2 != 0) {
                        // (only an object of `with` is `this` for its functions)
                        if (how & 1 == 0) (sp - 1)[0] = Value.undef;
                        sp[0] = v;
                        sp += 1;
                    } else (sp - 1)[0] = v;
                }
                pc = bytes + u32At(pc + 5);
            },
            .eval_var => {
                const k = consts[u32At(pc)];
                pc += 4;
                sp -= 1;
                const own = sp[0].isObject();
                const o = if (own) sp[0].asObj() else vm.global;
                if (!own and object.find(vm.lexicals, k) != null) return declared(vm, k);
                if (object.find(o, k) == null) {
                    if (o.flags.fixed) return vm.throw(.TypeError, "Cannot declare a variable: the global object is not extensible", .{});
                    try object.add(vm, o, k, Value.undef, .{});
                }
            },
            .eval_func => {
                const k = consts[u32At(pc)];
                pc += 4;
                const own = (sp - 1)[0].isObject();
                const o = if (own) (sp - 1)[0].asObj() else vm.global;
                const f = (sp - 2)[0];
                if (!own and object.find(vm.lexicals, k) != null) return declared(vm, k);
                var flags = val.PropFlags{};
                if (object.find(o, k)) |p| if (!p.flags.configurable) {
                    if (p.flags.accessor or !p.flags.writable or !p.flags.enumerable) return vm.throw(.TypeError, "Cannot declare a function over a fixed property", .{});
                    flags.configurable = false;
                };
                try object.set(vm, o, k, f, flags);
                sp -= 2;
            },
            .ref_key => {
                // (nothing has no members, whatever the key's text would do)
                const v = (sp - 1)[0];
                if ((sp - 2)[0].isNullish()) _ = try vm.get((sp - 2)[0], if (v.isObject()) try vm.key("[object]") else v);
                if (!v.isInt() and !v.isSymbol()) (sp - 1)[0] = try strings.keyOf(vm, v);
            },
            .bind_this => {
                if ((sp - 1)[0].asObj().d.function.fields) |l| try makeFields(vm, l, (sp - 2)[0]);
            },
            .ret => {
                var v = (sp - 1)[0];
                if (r == first) return v;
                if (r.makes and !v.isObject()) v = r.this;
                const n = r.takes;
                leave(vm);
                r = vm.top.?;
                code = r.code;
                bytes = code.bytes;
                consts = code.consts orelse undefined;
                loc = vm.stack + r.base;
                sp = vm.stack + r.sp - n;
                (sp - 1)[0] = v;
                pc = bytes + r.pc;
                pc += 5; // (all calls are an operation and a word)
                continue;
            },
            .or_this => {
                const v = (sp - 1)[0];
                if (!v.isObject()) {
                    if (!v.isUndef()) return vm.throw(.TypeError, "Derived constructors may only return object or undefined", .{});
                    const t = loc[u32At(pc)];
                    (sp - 1)[0] = if (t.isHole() or t.isObject()) t else t.asBox().v;
                }
                pc += 4;
            },
            .throw => {
                sp -= 1;
                return vm.throwValue(sp[0]);
            },
            .jmp => {
                const to = u32At(pc);
                if (to <= r.pc) {
                    vm.ticks -= 1;
                    if (vm.ticks < 0) try vm.tick();
                }
                pc = bytes + to;
            },
            .jt => {
                sp -= 1;
                if (truthy(sp[0])) {
                    const to = u32At(pc);
                    if (to <= r.pc) {
                        vm.ticks -= 1;
                        if (vm.ticks < 0) try vm.tick();
                    }
                    pc = bytes + to;
                } else pc += 4;
            },
            .jf => {
                sp -= 1;
                pc = if (truthy(sp[0])) pc + 4 else bytes + u32At(pc);
            },
            .jt_keep => {
                if (truthy((sp - 1)[0])) pc = bytes + u32At(pc) else {
                    sp -= 1;
                    pc += 4;
                }
            },
            .jf_keep => {
                if (truthy((sp - 1)[0])) {
                    sp -= 1;
                    pc += 4;
                } else pc = bytes + u32At(pc);
            },
            .jnn_keep => {
                if ((sp - 1)[0].isNullish()) {
                    sp -= 1;
                    pc += 4;
                } else pc = bytes + u32At(pc);
            },
            .opt => {
                if ((sp - 1)[0].isNullish()) {
                    sp -= pc[0];
                    (sp - 1)[0] = Value.undef;
                    pc = bytes + u32At(pc + 1);
                } else pc += 5;
            },
            .jundef => {
                if ((sp - 1)[0].isUndef()) {
                    sp -= 1;
                    pc += 4;
                } else pc = bytes + u32At(pc);
            },
            .lt_jf => {
                const a = (sp - 2)[0];
                const b = (sp - 1)[0];
                const yes = if (a.isInt() and b.isInt()) a.asInt() < b.asInt() else if (a.isNumber() and b.isNumber()) a.asNum() < b.asNum() else try compare(vm, a, b, .lt);
                sp -= 2;
                pc = if (yes) pc + 4 else bytes + u32At(pc);
            },
            .for_in => (sp - 1)[0] = try iterate.forIn(vm, (sp - 1)[0]),
            .for_in_next => {
                if (try iterate.forInNext(vm, (sp - 1)[0].asObj())) |v| {
                    sp[0] = v;
                    sp += 1;
                    pc += 4;
                } else pc = bytes + u32At(pc);
            },
            .iter, .iter_async => {
                const v = (sp - 1)[0];
                const s = if (op == .iter) try iterate.open(vm, v) else try iterate.openAsync(vm, v);
                (sp - 1)[0] = s[0];
                sp[0] = s[1];
                sp[1] = Value.marker(m_iter, 0);
                sp += 2;
            },
            .iter_next => {
                const it = (sp - 3)[0];
                (sp - 3)[0] = Value.undef; // (when next() fails there is nothing to close)
                const v = try iterate.next(vm, it, (sp - 2)[0]);
                if (v) |x| {
                    (sp - 3)[0] = it;
                    sp[0] = x;
                    sp += 1;
                    pc += 4;
                } else pc = bytes + u32At(pc);
            },
            .iter_take => {
                const it = (sp - 3)[0];
                sp[0] = Value.undef;
                if (it.isObject()) {
                    (sp - 3)[0] = Value.undef;
                    if (try iterate.next(vm, it, (sp - 2)[0])) |x| {
                        sp[0] = x;
                        (sp - 3)[0] = it;
                    }
                }
                sp += 1;
            },
            .iter_take_at => {
                // [iterator next mark], and so many values of the target
                const at = sp - 3 - u32At(pc);
                pc += 4;
                const it = at[0];
                sp[0] = Value.undef;
                if (it.isObject()) {
                    at[0] = Value.undef;
                    if (try iterate.next(vm, it, at[1])) |x| {
                        sp[0] = x;
                        at[0] = it;
                    }
                }
                sp += 1;
            },
            .iter_rest => {
                const it = (sp - 3)[0];
                const a = try vm.newArray(0);
                (sp - 3)[0] = Value.undef;
                sp[0] = Value.obj(a);
                if (it.isObject()) while (try iterate.next(vm, it, (sp - 2)[0])) |x| try object.append(vm, a, x);
                sp += 1;
            },
            .iter_finish, .iter_close => {
                const it = (sp - 3)[0];
                sp -= 3;
                if (it.isObject()) try iterate.close(vm, it);
            },
            .iter_close_under => {
                const v = (sp - 1)[0];
                const it = (sp - 4)[0];
                (sp - 4)[0] = v;
                sp -= 3;
                if (it.isObject()) try iterate.close(vm, it);
            },
            .async_next => {
                (sp - 1)[0] = Value.marker(m_iter, 1);
                sp[0] = try vm.call((sp - 2)[0], (sp - 3)[0], &.{});
                sp += 1;
            },
            .async_result => {
                const v = (sp - 1)[0];
                if (!v.isObject()) return vm.throw(.TypeError, "Iterator result is not an object", .{});
                if ((try vm.get(v, Value.str(vm.a.done))).truthy()) {
                    sp -= 1;
                    pc = bytes + u32At(pc);
                } else {
                    (sp - 1)[0] = try vm.get(v, Value.str(vm.a.value));
                    (sp - 2)[0] = Value.marker(m_iter, 0);
                    pc += 4;
                }
            },
            .async_close => {
                // [iterator next mark value] and the promise of return()
                const it = (sp - 4)[0];
                (sp - 4)[0] = Value.undef;
                sp[0] = Value.undef;
                if (it.isObject()) {
                    const f = try vm.get(it, Value.str(vm.a.@"return"));
                    if (!f.isNullish()) sp[0] = try vm.call(f, it, &.{});
                }
                sp += 1;
            },
            .@"try" => {
                sp[0] = Value.marker(m_try, u32At(pc));
                sp += 1;
                pc += 4;
            },
            .gosub => {
                sp[0] = Value.marker(m_sub, r.pc + 5);
                sp += 1;
                pc = bytes + u32At(pc);
            },
            .ret_sub => {
                sp -= 1;
                const to = sp[0].markerPc();
                // (a return() from outside comes back here)
                if (to == 0xFFFF_FFFF) {
                    sp -= 1;
                    r.sp = (@intFromPtr(sp) - @intFromPtr(vm.stack)) / 8;
                    live = false;
                    if (try finish(vm, r, sp[0])) |x| return x;
                    live = true;
                    sp = vm.stack + r.sp;
                    pc = bytes + r.pc;
                    continue;
                }
                pc = bytes + to;
            },
            .start => {
                r.pc += 1;
                r.sp = (@intFromPtr(sp) - @intFromPtr(vm.stack)) / 8;
                r.suspended = .yield;
                return Value.undef;
            },
            .yield, .await => {
                sp -= 1;
                r.pc += 1;
                r.sp = (@intFromPtr(sp) - @intFromPtr(vm.stack)) / 8;
                r.suspended = if (op == .yield) .yield else .await;
                return sp[0];
            },
            .delegate => {
                // [iterator next mark received]; the answer of the inner one.
                const it = (sp - 4)[0];
                const mode: Mode = if (r.woken) r.mode else .next;
                const v = if (r.woken) r.value else (sp - 1)[0];
                r.woken = false;
                var res = Value.undef;
                var over = false;
                (sp - 4)[0] = Value.undef;
                switch (mode) {
                    .next => res = try iterate.nextResult(vm, it, (sp - 3)[0], v),
                    .throw => {
                        const f = try vm.get(it, Value.str(vm.a.throw));
                        if (f.isNullish()) {
                            try iterate.close(vm, it);
                            return vm.throw(.TypeError, "The iterator does not provide a 'throw' method", .{});
                        }
                        res = try vm.call(f, it, &.{v});
                    },
                    .@"return" => {
                        const f = try vm.get(it, Value.str(vm.a.@"return"));
                        if (f.isNullish()) over = true else res = try vm.call(f, it, &.{v});
                    },
                }
                if (!over and !res.isObject()) return vm.throw(.TypeError, "Iterator result is not an object", .{});
                if (over or (try vm.get(res, Value.str(vm.a.done))).truthy()) {
                    const w = if (over) v else try vm.get(res, Value.str(vm.a.value));
                    if (mode == .@"return") {
                        r.sp = (@intFromPtr(sp) - @intFromPtr(vm.stack)) / 8;
                        live = false;
                        if (try finish(vm, r, w)) |q| return q;
                        live = true;
                        sp = vm.stack + r.sp;
                        pc = bytes + r.pc;
                        continue;
                    }
                    (sp - 1)[0] = w;
                    continue;
                }
                (sp - 4)[0] = it;
                r.sp = (@intFromPtr(sp) - @intFromPtr(vm.stack)) / 8;
                r.suspended = .yield;
                return vm.get(res, Value.str(vm.a.value));
            },
            .delegate_async => {
                // [iterator next received]: asks the inner one. Above it go
                // how it was asked, and the promise of its answer.
                const it = (sp - 3)[0];
                const v = if (r.woken) r.value else (sp - 1)[0];
                var how: i32 = if (r.woken) @intCast(@intFromEnum(r.mode)) else 0;
                r.woken = false;
                var res = v;
                if (how == 0) {
                    res = try vm.call((sp - 2)[0], it, &.{v});
                } else {
                    const f = try vm.get(it, Value.str(if (how == 1) vm.a.throw else vm.a.@"return"));
                    if (!f.isNullish()) {
                        res = try vm.call(f, it, &.{v});
                    } else if (how == 1) {
                        // 3: it was closed, for it cannot be told of errors.
                        const c = try vm.get(it, Value.str(vm.a.@"return"));
                        how = if (c.isNullish()) 5 else 3;
                        res = if (c.isNullish()) Value.undef else try vm.call(c, it, &.{});
                    } else how = 4;
                }
                (sp - 1)[0] = Value.int(how);
                sp[0] = res;
                sp += 1;
            },
            .delegate_done => {
                const how = (sp - 2)[0].asInt();
                const res = (sp - 1)[0];
                if (how != 4 and how != 5 and !res.isObject()) return vm.throw(.TypeError, "Iterator result is not an object", .{});
                if (how == 3 or how == 5) return vm.throw(.TypeError, "The iterator does not provide a 'throw' method", .{});
                const over = how == 4 or (try vm.get(res, Value.str(vm.a.done))).truthy();
                const v = if (how == 4) res else try vm.get(res, Value.str(vm.a.value));
                sp -= 1;
                if (over and (how == 2 or how == 4)) {
                    r.sp = (@intFromPtr(sp) - @intFromPtr(vm.stack)) / 8;
                    live = false;
                    if (try finish(vm, r, v)) |q| return q;
                    live = true;
                    sp = vm.stack + r.sp;
                    pc = bytes + r.pc;
                    continue;
                }
                if (over) {
                    (sp - 1)[0] = v;
                    pc = bytes + u32At(pc);
                    continue;
                }
                (sp - 1)[0] = Value.undef;
                r.pc = u32At(pc + 4);
                r.sp = (@intFromPtr(sp) - @intFromPtr(vm.stack)) / 8;
                r.suspended = .yield;
                return v;
            },
            .dup => {
                sp[0] = (sp - 1)[0];
                sp += 1;
            },
            .dup2 => {
                sp[0] = (sp - 2)[0];
                sp[1] = (sp - 1)[0];
                sp += 2;
            },
            .drop => sp -= 1,
            .swap => std.mem.swap(Value, &(sp - 1)[0], &(sp - 2)[0]),
            .rot => {
                const x = (sp - 3)[0];
                (sp - 3)[0] = (sp - 2)[0];
                (sp - 2)[0] = (sp - 1)[0];
                (sp - 1)[0] = x;
            },
            .rot4 => {
                const x = (sp - 4)[0];
                (sp - 4)[0] = (sp - 3)[0];
                (sp - 3)[0] = (sp - 2)[0];
                (sp - 2)[0] = (sp - 1)[0];
                (sp - 1)[0] = x;
            },
            .nip => {
                sp -= 1;
                (sp - 1)[0] = sp[0];
            },
            .nip2 => {
                sp -= 2;
                (sp - 1)[0] = sp[1];
            },
            .cat => {
                const n = u32At(pc);
                pc += 4;
                const v = try cat(vm, (sp - n)[0..n]);
                sp -= n;
                sp[0] = v;
                sp += 1;
            },
            .to_numeric => (sp - 1)[0] = try vm.toNumeric((sp - 1)[0]),
            .need_object => {
                const v = (sp - 1)[0];
                if (v.isNullish()) return vm.throw(.TypeError, "Cannot destructure '{s}' as it is undefined or null.", .{if (v.isNil()) "null" else "undefined"});
            },
            .add => {
                const a = (sp - 2)[0];
                const b = (sp - 1)[0];
                const v = blk: {
                    if (a.isInt() and b.isInt()) {
                        const o = @addWithOverflow(a.asInt(), b.asInt());
                        if (o[1] == 0) break :blk Value.int(o[0]);
                    }
                    if (a.isNumber() and b.isNumber()) break :blk Value.num(a.asNum() + b.asNum());
                    if (a.isString() and b.isString()) break :blk Value.str(try strings.concat(vm, a.asStr(), b.asStr()));
                    break :blk try addSlow(vm, a, b);
                };
                sp -= 1;
                (sp - 1)[0] = v;
            },
            .sub => {
                const a = (sp - 2)[0];
                const b = (sp - 1)[0];
                const v = blk: {
                    if (a.isInt() and b.isInt()) {
                        const o = @subWithOverflow(a.asInt(), b.asInt());
                        if (o[1] == 0) break :blk Value.int(o[0]);
                    }
                    break :blk if (a.isNumber() and b.isNumber()) Value.num(a.asNum() - b.asNum()) else try arith(vm, .sub, a, b);
                };
                sp -= 1;
                (sp - 1)[0] = v;
            },
            .mul => {
                const a = (sp - 2)[0];
                const b = (sp - 1)[0];
                const v = if (a.isNumber() and b.isNumber()) Value.num(a.asNum() * b.asNum()) else try arith(vm, .mul, a, b);
                sp -= 1;
                (sp - 1)[0] = v;
            },
            .div => {
                const a = (sp - 2)[0];
                const b = (sp - 1)[0];
                const v = if (a.isNumber() and b.isNumber()) Value.num(a.asNum() / b.asNum()) else try arith(vm, .div, a, b);
                sp -= 1;
                (sp - 1)[0] = v;
            },
            .mod => {
                const a = (sp - 2)[0];
                const b = (sp - 1)[0];
                const v = if (a.isInt() and b.isInt() and a.asInt() >= 0 and b.asInt() > 0) Value.int(@mod(a.asInt(), b.asInt())) else try arith(vm, .mod, a, b);
                sp -= 1;
                (sp - 1)[0] = v;
            },
            .band, .bor, .bxor, .shl, .shr => {
                const a = (sp - 2)[0];
                const b = (sp - 1)[0];
                const v = if (a.isInt() and b.isInt()) blk: {
                    const x = a.asInt();
                    const y = b.asInt();
                    break :blk Value.int(switch (op) {
                        .band => x & y,
                        .bor => x | y,
                        .bxor => x ^ y,
                        .shl => @bitCast(@as(u32, @bitCast(x)) << @intCast(y & 31)),
                        else => x >> @intCast(y & 31),
                    });
                } else try arith(vm, op, a, b);
                sp -= 1;
                (sp - 1)[0] = v;
            },
            .pow, .ushr => {
                const v = try arith(vm, op, (sp - 2)[0], (sp - 1)[0]);
                sp -= 1;
                (sp - 1)[0] = v;
            },
            .lt, .gt, .le, .ge => {
                const a = (sp - 2)[0];
                const b = (sp - 1)[0];
                const v = if (a.isInt() and b.isInt()) switch (op) {
                    .lt => a.asInt() < b.asInt(),
                    .gt => a.asInt() > b.asInt(),
                    .le => a.asInt() <= b.asInt(),
                    else => a.asInt() >= b.asInt(),
                } else try compare(vm, a, b, op);
                sp -= 1;
                (sp - 1)[0] = Value.boolean(v);
            },
            .seq, .sne => {
                const a = (sp - 2)[0];
                const b = (sp - 1)[0];
                const v = if (a.isInt() and b.isInt()) a.eql(b) else vm.strictEqual(a, b);
                sp -= 1;
                (sp - 1)[0] = Value.boolean(v == (op == .seq));
            },
            .eq, .ne => {
                const v = try vm.looseEqual((sp - 2)[0], (sp - 1)[0]);
                sp -= 1;
                (sp - 1)[0] = Value.boolean(v == (op == .eq));
            },
            .in => {
                const o = (sp - 1)[0];
                if (!o.isObject()) {
                    var b: [80]u8 = undefined;
                    var q: [80]u8 = undefined;
                    return vm.throw(.TypeError, "Cannot use 'in' operator to search for '{s}' in {s}", .{ vm.keyText((sp - 2)[0], &b), try vm.utf8(o, &q) });
                }
                const v = try object.has(vm, o.asObj(), try strings.keyOf(vm, (sp - 2)[0]));
                sp -= 1;
                (sp - 1)[0] = Value.boolean(v);
            },
            .instanceof => {
                const v = try vm.instanceOf((sp - 2)[0], (sp - 1)[0]);
                sp -= 1;
                (sp - 1)[0] = Value.boolean(v);
            },
            .neg => {
                const v = (sp - 1)[0];
                if (v.isInt() and v.asInt() != 0 and v.asInt() != std.math.minInt(i32)) {
                    (sp - 1)[0] = Value.int(-v.asInt());
                } else {
                    const n = try vm.toNumeric(v);
                    (sp - 1)[0] = if (n.isBig()) try bigint.negate(vm, n.asBig()) else Value.num(-n.asNum());
                }
            },
            .plus => {
                if (!(sp - 1)[0].isNumber()) (sp - 1)[0] = Value.num(try vm.toNumber((sp - 1)[0]));
            },
            .not => (sp - 1)[0] = Value.boolean(!truthy((sp - 1)[0])),
            .tilde => {
                const v = (sp - 1)[0];
                if (v.isInt()) (sp - 1)[0] = Value.int(~v.asInt()) else {
                    const n = try vm.toNumeric(v);
                    (sp - 1)[0] = if (n.isBig()) try bigint.not(vm, n.asBig()) else Value.int(~@as(i32, @bitCast(vm_mod.toU32(n.asNum()))));
                }
            },
            .typeof => (sp - 1)[0] = Value.str(vm.typeName((sp - 1)[0])),
            .inc, .dec => (sp - 1)[0] = try bump(vm, (sp - 1)[0], if (op == .inc) 1 else -1),
            .inc_loc => {
                const l = &loc[u32At(pc)];
                const d: i32 = @as(i8, @bitCast(pc[4]));
                pc += 5;
                l.* = try bump(vm, l.*, d);
            },
            .const_error => {
                if (u32At(pc) == 0xFFFF_FFFF) return vm.throw(.ReferenceError, "Unsupported reference to 'super'", .{});
                return vm.throw(.TypeError, "Assignment to constant variable.", .{});
            },
            .import_call => {
                const v = importCall(vm, (sp - 2)[0], (sp - 1)[0], code.source) catch |e| blk: {
                    if (e != error.Throw) return e;
                    const p = try promise.new(vm);
                    try promise.reject(vm, p, vm.exception);
                    break :blk Value.obj(p);
                };
                sp -= 1;
                (sp - 1)[0] = v;
            },
        }
    }
}

/// The attributes are looked at, but say nothing that is needed here.
fn importCall(vm: *Vm, name: Value, options: Value, from: ?*val.Source) Error!Value {
    const s = Value.str(try vm.toString(name));
    if (!options.isUndef()) {
        if (!options.isObject()) return vm.throw(.TypeError, "The second argument of import() must be an object", .{});
        const with = try vm.getName(options, "with");
        if (!with.isUndef()) {
            if (!with.isObject()) return vm.throw(.TypeError, "The 'with' option of import() must be an object", .{});
            const names = try object.keys(vm, with.asObj(), .{ .only_enumerable = true });
            for (0..names.d.array.used) |i| {
                const v = try vm.get(with, try strings.keyOf(vm, object.itemsOf(names)[i]));
                if (!v.isString()) return vm.throw(.TypeError, "Import attribute values must be strings", .{});
            }
        }
    }
    return vm.host.import(vm, s, from);
}
/// The text sees what is around the call; `here`: see `site` of the compiler.
fn directEval(vm: *Vm, r: *Run, here: *Object, x: Value) Error!Value {
    if (!x.isString()) return x;
    const s = try vm.text(x);
    const n = strings.utf8Len(s.chars());
    const c = try vm.alloc(.raw, 8 + n);
    const code = try vm.compileIn(strings.toUtf8(s.chars(), @as([*]u8, @ptrCast(c))[8..][0..n]), "eval", 1, .eval, .js, here);
    std.mem.doNotOptimizeAway(c);
    return callFunction(vm, try newClosure(vm, code, r), Value.undef, &.{}, Value.undef);
}
/// Whether an object gives a name its value. `with`: a list in it may say
/// that some names do not count.
fn holds(vm: *Vm, o: *Object, k: Value, with: bool) Error!bool {
    if (!try object.has(vm, o, k)) return false;
    if (!with) return true;
    const list = try object.get(vm, o, Value.sym(vm.sym.unscopables), Value.obj(o));
    return !(list.isObject() and (try vm.get(list, k)).truthy());
}

/// return() from outside, or the end of a finally block that it ran: the
/// next finally block on the way (null), or the end.
fn finish(vm: *Vm, r: *Run, v: Value) Error!?Value {
    const floor = r.base + r.code.n_locals;
    while (r.sp > floor) {
        r.sp -= 1;
        const m = vm.stack[r.sp];
        if (!m.isMarker()) continue;
        if (m.markerKind() == m_iter) {
            const it = vm.stack[r.sp - 2];
            if (it.isObject()) try iterate.close(vm, it);
            continue;
        }
        if (m.markerKind() != m_try) continue;
        // A finally block starts with a call of its code; a catch does not.
        const to = m.markerPc();
        if (r.code.bytes[to] != @intFromEnum(Op.gosub)) continue;
        vm.stack[r.sp] = v;
        vm.stack[r.sp + 1] = Value.marker(m_sub, 0xFFFF_FFFF);
        r.sp += 2;
        r.pc = u32At(r.code.bytes + to + 1);
        return null;
    }
    return v;
}

fn mayStore(vm: *Vm, old: Value, name: u32, consts: [*]Value) Error!void {
    if (name == 0xFFFF_FFFF) {
        if (!old.isHole()) return vm.throw(.ReferenceError, "Super constructor may only be called once", .{});
    } else if (old.isHole()) return uninitialised(vm, consts[name]);
}
fn noPrivate(vm: *Vm, k: Value, how: []const u8) Error {
    var b: [80]u8 = undefined;
    return vm.throw(.TypeError, "Cannot {s} private member {s} {s} an object whose class did not declare it", .{ how, vm.keyText(k, &b), if (how[0] == 'r') "from" else "to" });
}
fn declared(vm: *Vm, name: Value) Error {
    var b: [80]u8 = undefined;
    return vm.throw(.SyntaxError, "Identifier '{s}' has already been declared", .{vm.keyText(name, &b)});
}
fn prefixed(vm: *Vm, k: Value, get: bool) Error!Value {
    const n = if (k.isSymbol()) (try vm.symbolName(k)).asStr() else try vm.toString(k);
    return Value.str(try strings.flat(vm, try strings.concat(vm, try strings.atom(vm, if (get) "get " else "set "), n)));
}
fn nameClosure(v: Value, k: Value) void {
    if (v.as(.function)) |f| {
        const c = f.d.function.code;
        if (c.name.isUndef() or (c.name.isString() and c.name.asStr().len == 0)) c.name = k;
    }
}
inline fn truthy(v: Value) bool {
    if (v.isBool()) return v.bits == Value.yes.bits;
    return v.truthy();
}

fn getGlobal(vm: *Vm, c: [*]Value, quiet: bool) Error!Value {
    if (object.find(vm.lexicals, c[0])) |p| {
        c[1] = p.v;
        const v = p.v.asBox().v;
        return if (v.isHole()) uninitialised(vm, c[0]) else v;
    }
    if (object.find(vm.global, c[0])) |p| {
        if (!p.flags.accessor) {
            c[1] = Value.int(@intCast((@intFromPtr(p) - @intFromPtr(vm.global.props.?)) / @sizeOf(val.Prop)));
            return p.v;
        }
    } else if (!try object.has(vm, vm.global, c[0])) {
        if (quiet) return Value.undef;
        var b: [100]u8 = undefined;
        return vm.throw(.ReferenceError, "{s} is not defined", .{vm.keyText(c[0], &b)});
    }
    return object.get(vm, vm.global, c[0], Value.obj(vm.global));
}
fn putGlobal(vm: *Vm, c: [*]Value, v: Value, strict: bool) Error!void {
    if (object.find(vm.lexicals, c[0])) |p| {
        const b = p.v.asBox();
        if (b.v.isHole()) return uninitialised(vm, c[0]);
        if (!p.flags.writable) return vm.throw(.TypeError, "Assignment to constant variable.", .{});
        b.v = v;
        return;
    }
    if (strict and !try object.has(vm, vm.global, c[0])) {
        var b: [100]u8 = undefined;
        return vm.throw(.ReferenceError, "{s} is not defined", .{vm.keyText(c[0], &b)});
    }
    return object.put(vm, vm.global, c[0], v, Value.obj(vm.global), strict);
}

fn getIndexed(vm: *Vm, t: Value, k: Value) Error!Value {
    if (k.isInt() and k.asInt() >= 0) {
        const i: u32 = @intCast(k.asInt());
        if (t.isObject()) {
            const o = t.asObj();
            if (o.class == .array and i < o.d.array.used) {
                const v = o.d.array.items.?[i];
                if (!v.isHole()) return v;
            }
            if (o.class == .typed) return if (i < object.typedLen(o)) object.typedGet(vm, o, i) else Value.undef;
        }
        return vm.get(t, k);
    }
    if (t.isNullish()) return vm.get(t, if (k.isObject()) try vm.key("[object]") else k);
    return vm.get(t, try strings.keyOf(vm, k));
}

pub fn copyProps(vm: *Vm, to: *Object, from: *Object, without: []const Value) Error!void {
    const list = try object.keys(vm, from, .{ .symbols = true, .only_enumerable = true });
    for (0..list.d.array.used) |i| {
        const k = try strings.keyOf(vm, list.d.array.items.?[i]);
        const skip = for (without) |w| {
            if (w.eql(k)) break true;
        } else false;
        if (skip) continue;
        try object.set(vm, to, k, try object.get(vm, from, k, Value.obj(from)), .{});
    }
}

fn cat(vm: *Vm, vs: []Value) Error!Value {
    var s = try vm.toString(vs[0]);
    for (vs[1..]) |v| s = try strings.concat(vm, s, try vm.toString(v));
    return Value.str(s);
}

fn bump(vm: *Vm, v: Value, d: i32) Error!Value {
    if (v.isInt()) {
        const o = @addWithOverflow(v.asInt(), d);
        if (o[1] == 0) return Value.int(o[0]);
    }
    const n = try vm.toNumeric(v);
    if (n.isBig()) return bigint.binary(vm, .add, n.asBig(), (try bigint.fromInt(vm, d)).asBig());
    return Value.num(n.asNum() + @as(f64, @floatFromInt(d)));
}

fn addSlow(vm: *Vm, a0: Value, b0: Value) Error!Value {
    const a = try vm.toPrimitive(a0, .default);
    const b = try vm.toPrimitive(b0, .default);
    if (a.isString() or b.isString()) return Value.str(try strings.concat(vm, try vm.toString(a), try vm.toString(b)));
    return arith(vm, .add, a, b);
}
pub fn arith(vm: *Vm, op: Op, a0: Value, b0: Value) Error!Value {
    const a = try vm.toNumeric(a0);
    const b = try vm.toNumeric(b0);
    if (a.isBig() or b.isBig()) {
        if (!(a.isBig() and b.isBig())) return vm.throw(.TypeError, "Cannot mix BigInt and other types, use explicit conversions", .{});
        return bigint.binary(vm, op, a.asBig(), b.asBig());
    }
    const x = a.asNum();
    const y = b.asNum();
    return switch (op) {
        .add => Value.num(x + y),
        .sub => Value.num(x - y),
        .mul => Value.num(x * y),
        .div => Value.num(x / y),
        .mod => Value.num(remainder(x, y)),
        .pow => Value.num(power(x, y)),
        .shl => Value.int(@bitCast(vm_mod.toU32(x) << @intCast(vm_mod.toU32(y) & 31))),
        .shr => Value.int(@as(i32, @bitCast(vm_mod.toU32(x))) >> @intCast(vm_mod.toU32(y) & 31)),
        .ushr => Value.count(vm_mod.toU32(x) >> @intCast(vm_mod.toU32(y) & 31)),
        .band => Value.int(@bitCast(vm_mod.toU32(x) & vm_mod.toU32(y))),
        .bor => Value.int(@bitCast(vm_mod.toU32(x) | vm_mod.toU32(y))),
        else => Value.int(@bitCast(vm_mod.toU32(x) ^ vm_mod.toU32(y))),
    };
}
pub fn remainder(x: f64, y: f64) f64 {
    if (x != x or y != y or y == 0 or std.math.isInf(x)) return std.math.nan(f64);
    if (std.math.isInf(y) or x == 0) return x;
    const m = @rem(x, y);
    return if (m == 0 and std.math.signbit(x)) -0.0 else m;
}
pub fn power(x: f64, y: f64) f64 {
    if (y != y) return y;
    if (y == 0) return 1;
    if (std.math.isInf(y) and @abs(x) == 1) return std.math.nan(f64);
    // Small whole powers by multiplying: exact for whole numbers.
    if (y == @floor(y) and y > 0 and y <= 64 and @abs(x) <= 9007199254740991 and x == @floor(x)) {
        var r: f64 = 1;
        var b = x;
        var e: u32 = @intFromFloat(y);
        while (e > 0) : (e >>= 1) {
            if (e & 1 == 1) r *= b;
            b *= b;
        }
        if (@abs(r) <= 9007199254740991) return r;
    }
    return std.math.pow(f64, x, y);
}

fn compare(vm: *Vm, a0: Value, b0: Value, op: Op) Error!bool {
    if (a0.isNumber() and b0.isNumber()) {
        const x = a0.asNum();
        const y = b0.asNum();
        return switch (op) {
            .lt => x < y,
            .gt => x > y,
            .le => x <= y,
            else => x >= y,
        };
    }
    const a = try vm.toPrimitive(a0, .number);
    const b = try vm.toPrimitive(b0, .number);
    if (a.isString() and b.isString()) {
        const o = (try vm.text(a)).chars().order((try vm.text(b)).chars());
        return switch (op) {
            .lt => o == .lt,
            .gt => o == .gt,
            .le => o != .gt,
            else => o != .lt,
        };
    }
    if (a.isBig() or b.isBig()) {
        const o = try bigint.compare(vm, a, b) orelse return false;
        return switch (op) {
            .lt => o == .lt,
            .gt => o == .gt,
            .le => o != .gt,
            else => o != .lt,
        };
    }
    return compare(vm, Value.num(try vm.toNumber(a)), Value.num(try vm.toNumber(b)), op);
}
