//! ES modules: compiled one by one, then joined. The user of the engine
//! finds the text of what a module asks for; see `requests` and `join`.
const std = @import("std");
const val = @import("value.sig");
const strings = @import("strings.sig");
const object = @import("object.sig");
const promise = @import("promise.sig");
const parser = @import("parser.sig");
const run = @import("run.sig");
const vm_mod = @import("vm.sig");
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const Value = val.Value;
const Object = val.Object;

// A module is an array of our own with these places.
const S = enum(u32) { code, boxes, requests, deps, imports, exports, state, promise, space, space_box, count };
fn at(m: *Object, s: S) *Value {
    return &object.itemsOf(m)[@intFromEnum(s)];
}
fn list(m: *Object, s: S) []Value {
    return object.itemsOf(at(m, s).asObj());
}

/// Called between parsing and compiling: gives the shared variables their
/// boxes and writes down what goes in and out.
pub fn describe(vm: *Vm, p: *parser.Parser) (Error || error{ OutOfMemory, Syntax })!*Object {
    const m = try vm.newArray(@intFromEnum(S.count));
    for (0..@intFromEnum(S.count)) |_| try object.append(vm, m, Value.undef);
    const boxes = try vm.newArray(0);
    const requests_ = try vm.newArray(0);
    const imports = try vm.newArray(0);
    const exports = try vm.newArray(0);
    at(m, .boxes).* = Value.obj(boxes);
    at(m, .requests).* = Value.obj(requests_);
    at(m, .deps).* = Value.obj(try vm.newArray(0));
    at(m, .imports).* = Value.obj(imports);
    at(m, .exports).* = Value.obj(exports);
    at(m, .state).* = Value.int(0);
    for (p.imports.slice()) |i| {
        const from = try request(vm, requests_, i.from);
        const name = i.name orelse continue;
        const v = find(p, i.local.?).?;
        try boxOf(vm, p, boxes, v);
        for ([_]Value{ from, Value.str(name), Value.count(p.vars.items[v].box) }) |x| try object.append(vm, imports, x);
    }
    for (p.exports.slice()) |e| {
        // [name | undefined for *, box | asked module, name there | undefined]
        const name = if (e.name) |n| Value.str(n) else Value.undef;
        if (e.from) |f| {
            const from = try request(vm, requests_, f);
            for ([_]Value{ name, from, if (e.local) |l| Value.str(l) else Value.str(vm.a.@"*") }) |x| try object.append(vm, exports, x);
            continue;
        }
        const v = find(p, e.local.?) orelse return p.l.fail(e.pos, "Export '{s}' is not defined in module", .{strings.toUtf8(e.local.?.chars(), &p.name_buf)});
        try boxOf(vm, p, boxes, v);
        for ([_]Value{ name, Value.count(p.vars.items[v].box), Value.undef }) |x| try object.append(vm, exports, x);
    }
    return m;
}
fn find(p: *parser.Parser, name: *val.String) ?u32 {
    for (p.vars.slice(), 0..) |v, i| if (v.scope == 0 and v.name == name and !v.dead) return @intCast(i);
    return null;
}
fn boxOf(vm: *Vm, p: *parser.Parser, boxes: *Object, i: u32) Error!void {
    const v = &p.vars.items[i];
    if (v.box != parser.NONE) return;
    v.box = boxes.d.array.used;
    try object.append(vm, boxes, Value.cell(try vm.newBox(if (v.lexical()) Value.hole else Value.undef)));
}
fn request(vm: *Vm, l: *Object, name: *val.String) Error!Value {
    for (object.itemsOf(l), 0..) |v, i| if (object.sameValue(v, Value.str(name))) return Value.count(i);
    try object.append(vm, l, Value.str(name));
    return Value.count(l.d.array.used - 1);
}

pub fn compile(vm: *Vm, src: []const u8, name: []const u8, line: u32, lang: parser.Lang) Error!*Object {
    const code = try vm.compileAs(src, name, line, .module, lang);
    const m = vm.extra_roots[31].asObj();
    vm.extra_roots[31] = Value.undef;
    at(m, .code).* = Value.cell(code);
    return m;
}
/// The names of the modules it asks for.
pub fn requests(m: *Object) []Value {
    return list(m, .requests);
}
/// Gives the module for the next name of `requests`, in their order.
pub fn answer(vm: *Vm, m: *Object, dep: *Object) Error!void {
    try object.append(vm, at(m, .deps).asObj(), Value.obj(dep));
}
/// A module of values from outside: { name: value }.
pub fn synthetic(vm: *Vm, values: *Object) Error!*Object {
    const m = try vm.newArray(@intFromEnum(S.count));
    for (0..@intFromEnum(S.count)) |_| try object.append(vm, m, Value.undef);
    inline for (.{ S.boxes, S.requests, S.deps, S.imports, S.exports }) |s| at(m, s).* = Value.obj(try vm.newArray(0));
    const names = try object.keys(vm, values, .{ .only_enumerable = true });
    for (0..names.d.array.used) |i| {
        const k = try strings.keyOf(vm, object.itemsOf(names)[i]);
        try object.append(vm, at(m, .boxes).asObj(), Value.cell(try vm.newBox(try object.get(vm, values, k, Value.obj(values)))));
        for ([_]Value{ Value.str(try strings.intern(vm, try vm.text(k))), Value.count(i), Value.undef }) |x| try object.append(vm, at(m, .exports).asObj(), x);
    }
    at(m, .state).* = Value.int(2);
    const p = try promise.new(vm);
    try promise.resolve(vm, p, Value.undef);
    at(m, .promise).* = Value.obj(p);
    return m;
}

/// The box of an export; a hole when two modules give it, null for none.
fn resolve(vm: *Vm, m: *Object, name: Value) Error!?Value {
    return resolveIn(vm, m, name, try vm.newArray(0));
}
/// `seen`: modules and names on the way here, a ring of them gives nothing.
fn resolveIn(vm: *Vm, m: *Object, name: Value, seen: *Object) Error!?Value {
    if (@frameAddress() < vm.stack_low) return vm.throw(.RangeError, "Maximum call stack size exceeded", .{});
    var i: usize = 0;
    while (i < seen.d.array.used) : (i += 2) {
        const x = object.itemsOf(seen)[i..][0..2];
        if (x[0].eql(Value.obj(m)) and object.sameValue(x[1], name)) return null;
    }
    try object.append(vm, seen, Value.obj(m));
    try object.append(vm, seen, name);
    i = 0;
    while (i < list(m, .exports).len) : (i += 3) {
        const e = list(m, .exports)[i..][0..3].*;
        if (e[0].isUndef() or !object.sameValue(e[0], name)) continue;
        if (e[2].isUndef()) return list(m, .boxes)[@intCast(e[1].asInt())];
        const dep = list(m, .deps)[@intCast(e[1].asInt())].asObj();
        if (e[2].eql(Value.str(vm.a.@"*"))) return try spaceBox(vm, dep);
        return resolveIn(vm, dep, e[2], seen);
    }
    if (object.sameValue(name, Value.str(vm.a.default))) return null;
    var found: ?Value = null;
    i = 0;
    while (i < list(m, .exports).len) : (i += 3) {
        const e = list(m, .exports)[i..][0..3].*;
        if (!e[0].isUndef()) continue;
        const b = try resolveIn(vm, list(m, .deps)[@intCast(e[1].asInt())].asObj(), name, seen) orelse continue;
        if (b.isHole()) return b;
        if (found) |o| {
            if (!o.eql(b)) return Value.hole;
        } else found = b;
    }
    return found;
}
/// Always the same box for the namespace of a module.
fn spaceBox(vm: *Vm, m: *Object) Error!Value {
    const s = try namespace(vm, m);
    if (at(m, .space_box).isUndef()) at(m, .space_box).* = Value.cell(try vm.newBox(s));
    return at(m, .space_box).*;
}
/// `import * as`: an object with a getter for each export, by their names'
/// code units.
pub fn namespace(vm: *Vm, m: *Object) Error!Value {
    if (at(m, .space).isObject()) return at(m, .space).*;
    const o = try vm.bare(null);
    at(m, .space).* = Value.obj(o);
    const names = try vm.bare(null);
    try addNames(vm, names, m, m, 0);
    const props: []val.Prop = if (names.props) |all| all[0..names.n] else &.{};
    std.sort.pdq(val.Prop, props, vm, earlier);
    for (props) |x| try object.add(vm, o, x.key, x.v, x.flags);
    try object.set(vm, o, Value.sym(vm.sym.toStringTag), try vm.str("Module"), val.PropFlags.frozen);
    o.flags.fixed = true;
    return Value.obj(o);
}
fn earlier(vm: *Vm, a: val.Prop, b: val.Prop) bool {
    if (a.key.isString() and b.key.isString()) return a.key.asStr().chars().order(b.key.asStr().chars()) == .lt;
    // (a number as a name)
    var x: [80]u8 = undefined;
    var y: [80]u8 = undefined;
    return std.mem.lessThan(u8, vm.keyText(a.key, &x), vm.keyText(b.key, &y));
}
fn addNames(vm: *Vm, o: *Object, top: *Object, m: *Object, depth: u32) Error!void {
    if (depth > 60) return;
    var i: usize = 0;
    while (i < list(m, .exports).len) : (i += 3) {
        const e = list(m, .exports)[i..][0..3].*;
        if (e[0].isUndef()) {
            try addNames(vm, o, top, list(m, .deps)[@intCast(e[1].asInt())].asObj(), depth + 1);
            continue;
        }
        if (depth > 0 and object.sameValue(e[0], Value.str(vm.a.default))) continue;
        const k = try strings.keyOf(vm, e[0]);
        if (object.find(o, k) != null) continue;
        const b = try resolve(vm, top, e[0]) orelse continue;
        if (b.isHole()) continue;
        const f = try vm.native("", readBox, 0);
        f.d.native.data = b;
        try object.add(vm, o, k, try object.pair(vm, Value.obj(f), Value.undef), .{ .accessor = true, .configurable = false });
    }
}
fn readBox(vm: *Vm, _: Value, _: []const Value) Error!Value {
    const v = vm.callee.d.native.data.asBox().v;
    if (v.isHole()) return vm.throw(.ReferenceError, "Cannot access an export before initialization", .{});
    return v;
}

fn link(vm: *Vm, m: *Object) Error!void {
    if (at(m, .state).asInt() != 0) return;
    try vm.deep();
    at(m, .state).* = Value.int(1);
    for (0..list(m, .deps).len) |i| try link(vm, list(m, .deps)[i].asObj());
    var i: usize = 0;
    // What is handed on must be there, whoever asks for it.
    while (i < list(m, .exports).len) : (i += 3) {
        const e = list(m, .exports)[i..][0..3].*;
        if (e[0].isUndef() or e[2].isUndef() or e[2].eql(Value.str(vm.a.@"*"))) continue;
        const b = try resolve(vm, m, e[0]) orelse return missing(vm, m, e[1], e[2]);
        if (b.isHole()) return ambiguous(vm, m, e[1], e[2]);
    }
    i = 0;
    while (i < list(m, .imports).len) : (i += 3) {
        const x = list(m, .imports)[i..][0..3].*;
        const dep = list(m, .deps)[@intCast(x[0].asInt())].asObj();
        const b = if (x[1].eql(Value.str(vm.a.@"*"))) try spaceBox(vm, dep) else try resolve(vm, dep, x[1]) orelse return missing(vm, m, x[0], x[1]);
        if (b.isHole()) return ambiguous(vm, m, x[0], x[1]);
        list(m, .boxes)[@intCast(x[2].asInt())] = b;
    }
}
fn missing(vm: *Vm, m: *Object, from: Value, name: Value) Error {
    var t: [80]u8 = undefined;
    var q: [100]u8 = undefined;
    return vm.throw(.SyntaxError, "The requested module '{s}' does not provide an export named '{s}'", .{ try vm.utf8(list(m, .requests)[@intCast(from.asInt())], &q), try vm.utf8(name, &t) });
}
fn ambiguous(vm: *Vm, m: *Object, from: Value, name: Value) Error {
    var t: [80]u8 = undefined;
    var q: [100]u8 = undefined;
    return vm.throw(.SyntaxError, "The requested module '{s}' contains conflicting star exports for name '{s}'", .{ try vm.utf8(list(m, .requests)[@intCast(from.asInt())], &q), try vm.utf8(name, &t) });
}
/// Joins the modules and runs them, those asked for first. The promise is
/// there when all are done.
pub fn start(vm: *Vm, m: *Object) Error!*Object {
    if (at(m, .promise).as(.promise)) |p| return p;
    try link(vm, m);
    return begin(vm, m);
}
fn begin(vm: *Vm, m: *Object) Error!*Object {
    if (at(m, .promise).as(.promise)) |p| return p;
    try vm.deep();
    const p = try promise.new(vm);
    at(m, .promise).* = Value.obj(p);
    // Modules that are ready do not make the others wait: they run at once.
    var waits = false;
    for (0..list(m, .deps).len) |i| {
        const d = try begin(vm, list(m, .deps)[i].asObj());
        if (d.d.promise.state != 1) waits = true;
    }
    if (!waits) {
        try body(vm, m, p);
        return p;
    }
    const f = try vm.native("", next, 0);
    f.d.native.data = Value.obj(m);
    try goOn(vm, f, 0);
    return p;
}
fn next(vm: *Vm, _: Value, _: []const Value) Error!Value {
    try goOn(vm, vm.callee, vm.callee.d.native.magic);
    return Value.undef;
}
/// Waits for the modules asked for one after another, then runs.
fn goOn(vm: *Vm, f: *Object, from: u32) Error!void {
    const m = f.d.native.data.asObj();
    const deps = list(m, .deps);
    const p = at(m, .promise).asObj();
    for (deps[from..], from..) |d, i| {
        const q = at(d.asObj(), .promise).asObj();
        // (one that waits for this one in a ring is let go)
        if (q.d.promise.state == 1 or q == p) continue;
        f.d.native.magic = @intCast(i + 1);
        return promise.subscribe(vm, q, Value.obj(f), try failing(vm, p), Value.undef);
    }
    try body(vm, m, p);
}
fn failing(vm: *Vm, p: *Object) Error!Value {
    return (try promise.functions(vm, p))[1];
}
fn body(vm: *Vm, m: *Object, p: *Object) Error!void {
    const f = try vm.closure(@ptrCast(@alignCast(at(m, .code).asCell())));
    f.d.function.home = at(m, .boxes).asObj();
    const r = try run.callFunction(vm, f, Value.undef, &.{}, Value.undef);
    // A module without await is done now.
    const q = r.asObj();
    switch (q.d.promise.state) {
        1 => try promise.resolve(vm, p, Value.undef),
        2 => {
            q.d.promise.handled = 1;
            try promise.reject(vm, p, q.d.promise.result);
            // (its rejection is told once)
            const l = object.itemsOf(vm.rejected);
            for (l) |*v| if (v.eql(Value.obj(q))) {
                v.* = Value.undef;
            };
        },
        else => try promise.subscribe(vm, q, Value.undef, Value.undef, Value.obj(p)),
    }
}
