//! The global object: Object, Function, Symbol, errors, Number, Math,
//! BigInt, Proxy, Reflect. Arrays, texts, dates and the rest have their own
//! files; what needs no speed is written in JavaScript, in prelude.js.
const std = @import("std");
const uni = @import("unicode");
const val = @import("value.sig");
const strings = @import("strings.sig");
const object = @import("object.sig");
const iterate = @import("iterate.sig");
const bigint = @import("bigint.sig");
const run = @import("run.sig");
const vm_mod = @import("vm.sig");
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const Value = val.Value;
const Object = val.Object;
const hidden = val.PropFlags.hidden;

pub fn arg(args: []const Value, i: usize) Value {
    return if (i < args.len) args[i] else Value.undef;
}
pub fn constructor(vm: *Vm, name: []const u8, f: vm_mod.NativeFn, len: u16, proto: *Object) Error!*Object {
    const c = try vm.native(name, f, len);
    c.flags.constructor = true;
    try object.add(vm, c, Value.str(vm.a.prototype), Value.obj(proto), val.PropFlags.frozen);
    try object.set(vm, proto, Value.str(vm.a.constructor), Value.obj(c), hidden);
    try vm.setHidden(vm.global, name, Value.obj(c));
    return c;
}
pub fn tag(vm: *Vm, o: *Object, name: []const u8) Error!void {
    try object.set(vm, o, Value.sym(vm.sym.toStringTag), try vm.str(name), .{ .writable = false, .enumerable = false });
}
const Method = struct { []const u8, vm_mod.NativeFn, u16 };
pub fn methods(vm: *Vm, o: *Object, list: []const Method) Error!void {
    for (list) |m| try vm.method(o, m[0], m[1], m[2]);
}
/// Several methods of one function, told apart by `magic`.
pub fn family(vm: *Vm, o: *Object, f: vm_mod.NativeFn, comptime E: type, len: u16) Error!void {
    inline for (@typeInfo(E).@"enum".field_names, 0..) |n, i| {
        const m = try vm.native(n, f, len);
        m.d.native.magic = i;
        try vm.setHidden(o, n, Value.obj(m));
    }
}

pub fn install(vm: *Vm) Error!void {
    const g = vm.global;
    const p = &vm.proto;
    p.function.class = .native;
    p.function.flags.callable = true;
    p.function.d = .{ .native = .{ .f = @ptrCast(&nothing), .data = Value.undef, .data2 = Value.undef, .magic = 0, .len = 0, ._ = 0 } };
    p.array.class = .array;
    inline for (.{ "TypeError", "RangeError", "SyntaxError", "ReferenceError", "URIError", "EvalError" }) |n| @field(p, n).proto = p.@"error";
    inline for (.{ "generator_function", "async_generator_function", "async_function" }) |n| @field(p, n).proto = p.function;

    try installObject(vm);
    try installFunction(vm);
    try installSymbol(vm);
    try installErrors(vm);
    try iterate.install(vm);
    try @import("array.sig").install(vm);
    try @import("text.sig").install(vm);
    try installNumbers(vm);
    try @import("tables.sig").install(vm);
    try @import("regexp.sig").install(vm);
    try @import("promise.sig").install(vm);
    try @import("json.sig").install(vm);
    try @import("date.sig").install(vm);
    try @import("typed.sig").install(vm);
    try installReflect(vm);

    inline for (.{ .{ "map", "Map" }, .{ "set", "Set" }, .{ "weakmap", "WeakMap" }, .{ "promise", "Promise" }, .{ "symbol", "Symbol" }, .{ "bigint", "BigInt" }, .{ "generator", "Generator" }, .{ "async_generator", "AsyncGenerator" }, .{ "async_function", "AsyncFunction" }, .{ "generator_function", "GeneratorFunction" }, .{ "async_generator_function", "AsyncGeneratorFunction" }, .{ "iterator", "Iterator" }, .{ "buffer", "ArrayBuffer" }, .{ "view", "DataView" } }) |t| try tag(vm, @field(p, t[0]), t[1]);

    try object.set(vm, g, try vm.key("undefined"), Value.undef, val.PropFlags.frozen);
    try object.set(vm, g, try vm.key("NaN"), Value.nan, val.PropFlags.frozen);
    try object.set(vm, g, try vm.key("Infinity"), Value.num(std.math.inf(f64)), val.PropFlags.frozen);
    try vm.setHidden(g, "globalThis", Value.obj(g));
    try methods(vm, g, &.{
        .{ "eval", evalText, 1 },
        .{ "encodeURIComponent", encodeComponent, 1 },
        .{ "encodeURI", encodeUri, 1 },
        .{ "decodeURIComponent", decodeComponent, 1 },
        .{ "decodeURI", decodeUri, 1 },
        .{ "escape", escapeOld, 1 },
        .{ "unescape", unescapeOld, 1 },
    });
    vm.eval_function = (try vm.getName(Value.obj(g), "eval")).asObj();
    // What only prelude.js may use; it takes this away again.
    const n = try vm.newObject();
    try vm.setHidden(g, "$native", Value.obj(n));
    try methods(vm, n, &.{ .{ "isError", isError, 1 }, .{ "typed", @import("typed.sig").checked, 3 }, .{ "regexp", @import("regexp.sig").others, 5 } });
    _ = try vm.evaluate(@embedFile("prelude.js"), "prelude", 1, .script);
}
fn nothing(_: *Vm, _: Value, _: []const Value) Error!Value {
    return Value.undef;
}
fn isError(_: *Vm, _: Value, args: []const Value) Error!Value {
    return Value.boolean(arg(args, 0).as(.@"error") != null);
}
/// Indirect eval: the text sees only the global scope.
fn evalText(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const x = arg(args, 0);
    if (!x.isString()) return x;
    return runText(vm, try vm.text(x), "eval");
}
pub fn runText(vm: *Vm, s: *val.String, name: []const u8) Error!Value {
    const n = strings.utf8Len(s.chars());
    const c = try vm.alloc(.raw, 8 + n);
    const b = @as([*]u8, @ptrCast(c))[8..][0..n];
    const code = try vm.compile(strings.toUtf8(s.chars(), b), name, 1, .eval, false);
    std.mem.doNotOptimizeAway(c);
    return run.callFunction(vm, try vm.closure(code), Value.obj(vm.global), &.{}, Value.undef);
}

// ── Object ──────────────────────────────────────────────────────────────────

fn newObject(vm: *Vm, _: Value, args: []const Value) Error!Value {
    if (vm.nt.isObject() and vm.nt.asObj() != vm.callee) return Value.obj(try vm.bare(try vm.protoFor(vm.nt, vm.proto.object)));
    const v = arg(args, 0);
    return Value.obj(if (v.isNullish()) try vm.newObject() else try vm.toObject(v));
}
fn objectKeys(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const o = try vm.toObject(arg(args, 0));
    const kind = vm.callee.d.native.magic;
    const names = try object.keys(vm, o, .{ .only_enumerable = true });
    if (kind == 0) return Value.obj(names);
    const out = try vm.newArray(names.d.array.used);
    for (0..names.d.array.used) |i| {
        const n = object.itemsOf(names)[i];
        const k = try strings.keyOf(vm, n);
        // (one read may have deleted another)
        const own = try object.getOwn(vm, o, k) orelse continue;
        if (!own.flags.enumerable) continue;
        const v = try object.get(vm, o, k, Value.obj(o));
        try object.append(vm, out, if (kind == 1) v else try iterate.entry(vm, n, v));
    }
    return Value.obj(out);
}
fn assign(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const to = try vm.toObject(arg(args, 0));
    if (args.len > 1) for (args[1..]) |a| {
        if (a.isNullish()) continue;
        const from = try vm.toObject(a);
        const names = try object.keys(vm, from, .{ .symbols = true, .only_enumerable = true });
        for (0..names.d.array.used) |i| {
            const k = try strings.keyOf(vm, object.itemsOf(names)[i]);
            try object.put(vm, to, k, try object.get(vm, from, k, Value.obj(from)), Value.obj(to), true);
        }
    };
    return Value.obj(to);
}
fn freeze(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const kind = vm.callee.d.native.magic; // freeze seal preventExtensions
    const v = arg(args, 0);
    const o = v.object() orelse return v;
    if (kind == 0 and o.class == .typed and object.typedLen(o) > 0) return vm.throw(.TypeError, "Cannot freeze array buffer views with elements", .{});
    if (!try object.preventExtensions(vm, o)) return vm.throw(.TypeError, "Cannot prevent extensions", .{});
    if (kind == 2) return v;
    if (o.class == .proxy) {
        const names = try object.keys(vm, o, .{ .symbols = true });
        for (0..names.d.array.used) |i| {
            const k = try strings.keyOf(vm, object.itemsOf(names)[i]);
            const d = try vm.newObject();
            try vm.setName(d, "configurable", Value.no);
            if (kind == 0) {
                const own = try object.getOwn(vm, o, k) orelse continue;
                if (!own.flags.accessor) try vm.setName(d, "writable", Value.no);
            }
            try object.define(vm, o, k, Value.obj(d));
        }
        return v;
    }
    if (object.hasItems(o)) {
        if (kind == 0) o.flags.frozen = true else for (0..o.d.array.used) |i| {
            // Elements that may not be deleted are kept as properties.
            const x = object.itemsOf(o)[i];
            if (x.isHole()) continue;
            object.itemsOf(o)[i] = Value.hole;
            try object.add(vm, o, Value.int(@intCast(i)), x, .{ .configurable = false });
        }
    }
    if (o.props) |ps| for (ps[0..o.n]) |*p| {
        if (p.key.isSymbol() and p.key.asSym().how == 1) continue;
        p.flags.configurable = false;
        if (kind == 0 and !p.flags.accessor) p.flags.writable = false;
    };
    return v;
}
fn isFrozen(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const kind = vm.callee.d.native.magic; // isFrozen isSealed isExtensible
    const o = arg(args, 0).object() orelse return Value.boolean(kind != 2);
    if (try object.extensible(vm, o)) return Value.boolean(kind == 2);
    if (kind == 2) return Value.no;
    if (o.class == .proxy or o.class == .typed) {
        const names = try object.keys(vm, o, .{ .symbols = true });
        for (0..names.d.array.used) |i| {
            const own = try object.getOwn(vm, o, try strings.keyOf(vm, object.itemsOf(names)[i])) orelse continue;
            if (own.flags.configurable or ((kind == 0 and !own.flags.accessor) and own.flags.writable)) return Value.no;
        }
        return Value.yes;
    }
    if (object.hasItems(o) and !o.flags.frozen) {
        for (object.itemsOf(o)) |x| if (!x.isHole()) return Value.no;
        if (kind == 0 and o.class == .array and !o.flags.length_fixed) return Value.no;
    }
    if (o.flags.lazy) try object.settle(vm, o);
    if (o.props) |ps| for (ps[0..o.n]) |p| {
        if (p.key.isHole() or (p.key.isSymbol() and p.key.asSym().how == 1)) continue;
        if (p.flags.configurable or ((kind == 0 and p.flags.writable) and !p.flags.accessor)) return Value.no;
    };
    return Value.yes;
}
fn getPrototypeOf(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const o = try vm.toObject(arg(args, 0));
    return if (try object.getProto(vm, o)) |p| Value.obj(p) else Value.nil;
}
fn setPrototypeOf(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const p = arg(args, 1);
    if (!p.isObject() and !p.isNil()) return vm.throw(.TypeError, "Object prototype may only be an Object or null: undefined", .{});
    const o = arg(args, 0).object() orelse return arg(args, 0);
    if (!try object.setProto(vm, o, p.object())) return vm.throw(.TypeError, "#<Object> is not extensible", .{});
    return args[0];
}
fn create(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const p = arg(args, 0);
    if (!p.isObject() and !p.isNil()) return vm.throw(.TypeError, "Object prototype may only be an Object or null: undefined", .{});
    const o = try vm.bare(p.object());
    if (!arg(args, 1).isUndef()) try defineAll(vm, o, args[1]);
    return Value.obj(o);
}
fn defineAll(vm: *Vm, o: *Object, d: Value) Error!void {
    const from = try vm.toObject(d);
    const names = try object.keys(vm, from, .{ .symbols = true, .only_enumerable = true });
    for (0..names.d.array.used) |i| {
        const k = try strings.keyOf(vm, object.itemsOf(names)[i]);
        try object.define(vm, o, k, try object.get(vm, from, k, d));
    }
}
fn defineProperties(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const o = arg(args, 0).object() orelse return vm.throw(.TypeError, "Object.defineProperties called on non-object", .{});
    try defineAll(vm, o, arg(args, 1));
    return args[0];
}
fn defineProperty(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const o = arg(args, 0).object() orelse return vm.throw(.TypeError, "Object.defineProperty called on non-object", .{});
    const k = try strings.keyOf(vm, arg(args, 1));
    try object.define(vm, o, k, arg(args, 2));
    return args[0];
}
fn getOwnDescriptor(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const o = try vm.toObject(arg(args, 0));
    const own = try object.getOwn(vm, o, try strings.keyOf(vm, arg(args, 1))) orelse return Value.undef;
    return Value.obj(try object.fromOwn(vm, own));
}
fn getOwnDescriptors(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const o = try vm.toObject(arg(args, 0));
    const out = try vm.newObject();
    const names = try object.keys(vm, o, .{ .symbols = true });
    for (0..names.d.array.used) |i| {
        const k = try strings.keyOf(vm, object.itemsOf(names)[i]);
        if (try object.getOwn(vm, o, k)) |own| try object.set(vm, out, k, Value.obj(try object.fromOwn(vm, own)), .{});
    }
    return Value.obj(out);
}
fn getOwnNames(vm: *Vm, _: Value, args: []const Value) Error!Value {
    return Value.obj(try object.keys(vm, try vm.toObject(arg(args, 0)), .{}));
}
fn getOwnSymbols(vm: *Vm, _: Value, args: []const Value) Error!Value {
    return Value.obj(try object.keys(vm, try vm.toObject(arg(args, 0)), .{ .strings = false, .symbols = true }));
}
fn is(_: *Vm, _: Value, args: []const Value) Error!Value {
    return Value.boolean(object.sameValue(arg(args, 0), arg(args, 1)));
}
fn fromEntries(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const o = try vm.newObject();
    try iterate.each(vm, arg(args, 0), o, struct {
        fn one(m: *Vm, to: *Object, x: Value) Error!void {
            const e = x.object() orelse return m.throw(.TypeError, "Iterator value is not an entry object", .{});
            try object.set(m, to, try strings.keyOf(m, try m.getIndex(e, 0)), try m.getIndex(e, 1), .{});
        }
    }.one);
    return Value.obj(o);
}
fn hasOwnStatic(vm: *Vm, _: Value, args: []const Value) Error!Value {
    return Value.boolean(try object.getOwn(vm, try vm.toObject(arg(args, 0)), try strings.keyOf(vm, arg(args, 1))) != null);
}
fn hasOwn(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const k = try strings.keyOf(vm, arg(args, 0));
    return Value.boolean(try object.getOwn(vm, try vm.toObject(this), k) != null);
}
fn isEnumerable(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const own = try object.getOwn(vm, try vm.toObject(this), try strings.keyOf(vm, arg(args, 0))) orelse return Value.no;
    return Value.boolean(own.flags.enumerable);
}
fn isPrototypeOf(vm: *Vm, this: Value, args: []const Value) Error!Value {
    var x = arg(args, 0).object() orelse return Value.no;
    const o = try vm.toObject(this);
    while (try object.getProto(vm, x)) |p| : (x = p) if (p == o) return Value.yes;
    return Value.no;
}
fn objectToString(vm: *Vm, this: Value, _: []const Value) Error!Value {
    if (this.isNullish()) return vm.str(if (this.isNil()) "[object Null]" else "[object Undefined]");
    const o = try vm.toObject(this);
    const t = try object.get(vm, o, Value.sym(vm.sym.toStringTag), this);
    var b = strings.Builder{ .vm = vm };
    try b.ascii("[object ");
    if (t.isString()) try b.str(t.asStr()) else try b.ascii(switch (o.class) {
        .array => "Array",
        .@"error" => "Error",
        .arguments => "Arguments",
        .boolean => "Boolean",
        .number => "Number",
        .string => "String",
        .date => "Date",
        .regexp => "RegExp",
        else => if (o.flags.callable) "Function" else if (o.class == .proxy and try isArrayDeep(vm, o)) "Array" else "Object",
    });
    try b.unit(']');
    return Value.str(try b.done());
}
/// The class that a method makes its result of: null for the usual one.
pub fn species(vm: *Vm, o: *Object, usual: vm_mod.Root) Error!?Value {
    const c = try object.get(vm, o, Value.str(vm.a.constructor), Value.obj(o));
    if (c.isUndef() or c.eql(vm.root(usual).*)) return null;
    if (!c.isObject()) return vm.throw(.TypeError, "The constructor is not an object", .{});
    const s = try vm.get(c, Value.sym(vm.sym.species));
    if (s.isNullish() or s.eql(vm.root(usual).*)) return null;
    if (!s.isObject() or !s.asObj().flags.constructor) return vm.throw(.TypeError, "The species is not a constructor", .{});
    return s;
}
pub fn isArrayDeep(vm: *Vm, o: *Object) Error!bool {
    if (o.class == .proxy) return isArrayDeep(vm, (try object.proxyParts(vm, o)).target);
    return o.class == .array;
}
fn toLocale(vm: *Vm, this: Value, _: []const Value) Error!Value {
    return vm.invoke(this, "toString", &.{});
}
fn valueOf(vm: *Vm, this: Value, _: []const Value) Error!Value {
    return Value.obj(try vm.toObject(this));
}
fn getProtoProperty(vm: *Vm, this: Value, _: []const Value) Error!Value {
    return getPrototypeOf(vm, this, &.{this});
}
fn setProtoProperty(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const p = arg(args, 0);
    if (this.isNullish()) return vm.throw(.TypeError, "Object.prototype.__proto__ called on null or undefined", .{});
    if (this.isObject() and (p.isObject() or p.isNil())) {
        if (!try object.setProto(vm, this.asObj(), p.object())) return vm.throw(.TypeError, "#<Object> is not extensible", .{});
    }
    return Value.undef;
}
fn lookupAccessor(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const setter = vm.callee.d.native.magic == 1;
    var o: ?*Object = try vm.toObject(this);
    const k = try strings.keyOf(vm, arg(args, 0));
    while (o) |x| : (o = try object.getProto(vm, x)) {
        const own = try object.getOwn(vm, x, k) orelse continue;
        return if (!own.flags.accessor) Value.undef else if (setter) own.set else own.get;
    }
    return Value.undef;
}
fn defineAccessor(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const setter = vm.callee.d.native.magic == 1;
    const o = try vm.toObject(this);
    if (!arg(args, 1).isCallable()) return vm.throw(.TypeError, "Object.prototype.__defineGetter__: Expecting function", .{});
    const k = try strings.keyOf(vm, arg(args, 0));
    var own = object.Own{ .flags = .{ .accessor = true } };
    if (try object.getOwn(vm, o, k)) |old| if (old.flags.accessor) {
        own = old;
    };
    if (setter) own.set = arg(args, 1) else own.get = arg(args, 1);
    own.flags = .{ .accessor = true };
    try object.defineOwn(vm, o, k, own, true);
    return Value.undef;
}
fn installObject(vm: *Vm) Error!void {
    const p = vm.proto.object;
    const c = try constructor(vm, "Object", newObject, 1, p);
    try family(vm, c, objectKeys, enum { keys, values, entries }, 1);
    try family(vm, c, freeze, enum { freeze, seal, preventExtensions }, 1);
    try family(vm, c, isFrozen, enum { isFrozen, isSealed, isExtensible }, 1);
    try methods(vm, c, &.{
        .{ "assign", assign, 2 },
        .{ "create", create, 2 },
        .{ "defineProperty", defineProperty, 3 },
        .{ "defineProperties", defineProperties, 2 },
        .{ "getPrototypeOf", getPrototypeOf, 1 },
        .{ "setPrototypeOf", setPrototypeOf, 2 },
        .{ "getOwnPropertyDescriptor", getOwnDescriptor, 2 },
        .{ "getOwnPropertyDescriptors", getOwnDescriptors, 1 },
        .{ "getOwnPropertyNames", getOwnNames, 1 },
        .{ "getOwnPropertySymbols", getOwnSymbols, 1 },
        .{ "is", is, 2 },
        .{ "fromEntries", fromEntries, 1 },
        .{ "hasOwn", hasOwnStatic, 2 },
    });
    try methods(vm, p, &.{
        .{ "hasOwnProperty", hasOwn, 1 },
        .{ "propertyIsEnumerable", isEnumerable, 1 },
        .{ "isPrototypeOf", isPrototypeOf, 1 },
        .{ "toString", objectToString, 0 },
        .{ "toLocaleString", toLocale, 0 },
        .{ "valueOf", valueOf, 0 },
    });
    try family(vm, p, defineAccessor, enum { __defineGetter__, __defineSetter__ }, 2);
    try family(vm, p, lookupAccessor, enum { __lookupGetter__, __lookupSetter__ }, 1);
    try vm.getter(p, Value.str(vm.a.__proto__), "__proto__", getProtoProperty, setProtoProperty);
}

// ── Function ────────────────────────────────────────────────────────────────

fn functionCall(vm: *Vm, this: Value, args: []const Value) Error!Value {
    if (!this.isCallable()) return vm.throw(.TypeError, "Function.prototype.call was called on a value that is no function", .{});
    return vm.call(this, arg(args, 0), if (args.len > 1) args[1..] else &.{});
}
/// The elements of anything with a length.
pub fn listOf(vm: *Vm, v: Value) Error![]const Value {
    if (v.isNullish()) return &.{};
    const o = v.object() orelse return vm.throw(.TypeError, "CreateListFromArrayLike called on non-object", .{});
    const n = try vm.lengthOf(o);
    const a = try vm.newArray(n);
    for (0..n) |i| try object.append(vm, a, try vm.getIndex(o, i));
    return object.itemsOf(a);
}
fn functionApply(vm: *Vm, this: Value, args: []const Value) Error!Value {
    if (!this.isCallable()) return vm.throw(.TypeError, "Function.prototype.apply was called on a value that is no function", .{});
    return vm.call(this, arg(args, 0), try listOf(vm, arg(args, 1)));
}
fn functionBind(vm: *Vm, this: Value, args: []const Value) Error!Value {
    if (!this.isCallable()) return vm.throw(.TypeError, "Bind must be called on a function", .{});
    const n = args.len -| 1;
    const o = try vm.newOf(.bound, this.asObj().proto orelse vm.proto.function);
    o.flags = .{ .callable = true, .constructor = this.asObj().flags.constructor };
    o.d = .{ .bound = .{ .target = this, .this = arg(args, 0), .args = null, .n = @intCast(n) } };
    if (n > 0) o.d.bound.args = (try vm.arrayOf(args[1..])).d.array.items;
    const quiet = val.PropFlags{ .writable = false, .enumerable = false };
    const len = try vm.toInteger(try vm.get(this, Value.str(vm.a.length)));
    try object.add(vm, o, Value.str(vm.a.length), Value.num(@max(0, len - @as(f64, @floatFromInt(n)))), quiet);
    const name = try vm.get(this, Value.str(vm.a.name));
    try object.add(vm, o, Value.str(vm.a.name), Value.str(try strings.concat(vm, try strings.atom(vm, "bound "), if (name.isString()) name.asStr() else vm.empty)), quiet);
    return Value.obj(o);
}
fn functionToString(vm: *Vm, this: Value, _: []const Value) Error!Value {
    if (this.as(.function)) |f| {
        const c = f.d.function.code;
        if (c.source) |s| {
            // (what a browser has built in shows no text)
            const own = for ([_][]const u8{ "prelude", "web.js", "sound.js" }) |n| {
                if (s.name.chars().eql(.{ .a = n })) break true;
            } else false;
            if (!own and c.to > c.from) return vm.str(s.utf8[c.from..c.to]);
        }
    }
    if (!this.isCallable()) return vm.throw(.TypeError, "Function.prototype.toString requires that 'this' be a Function", .{});
    var b = strings.Builder{ .vm = vm };
    try b.ascii("function ");
    const n = try vm.get(this, Value.str(vm.a.name));
    if (n.isString()) try b.str(n.asStr());
    try b.ascii("() { [native code] }");
    return Value.str(try b.done());
}
fn newFunction(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const me = vm.callee;
    const nt = vm.nt;
    const kind = me.d.native.magic;
    var b = strings.Builder{ .vm = vm };
    try b.ascii(([_][]const u8{ "(function anonymous(", "(async function anonymous(", "(function* anonymous(", "(async function* anonymous(" })[kind]);
    for (0..args.len -| 1) |i| {
        if (i > 0) try b.unit(',');
        try b.str(try vm.toString(args[i]));
    }
    try b.ascii("\n) {\n");
    if (args.len > 0) try b.str(try vm.toString(args[args.len - 1]));
    try b.ascii("\n})");
    const f = try runText(vm, try b.done(), "Function");
    if (nt.isObject() and nt.asObj() != me) f.asObj().proto = try vm.protoFor(nt, f.asObj().proto.?);
    return f;
}
fn restricted(vm: *Vm, this: Value, _: []const Value) Error!Value {
    // (an old function has nobody to name, but may be asked)
    if (this.as(.function)) |o| {
        const x = o.d.function.code.flags;
        if (!x.strict and !x.arrow and !x.method and !x.generator and !x.async) return Value.nil;
    }
    return vm.throw(.TypeError, "'caller', 'callee' and 'arguments' may not be asked for on strict functions or their arguments", .{});
}
fn hasInstance(vm: *Vm, this: Value, args: []const Value) Error!Value {
    return Value.boolean(try vm.ordinaryInstance(arg(args, 0), this));
}
fn installFunction(vm: *Vm) Error!void {
    const p = vm.proto.function;
    const quiet = val.PropFlags{ .writable = false, .enumerable = false };
    try object.set(vm, p, Value.str(vm.a.length), Value.int(0), quiet);
    try object.set(vm, p, Value.str(vm.a.name), Value.str(vm.empty), quiet);
    const base = try constructor(vm, "Function", newFunction, 1, p);
    try methods(vm, p, &.{ .{ "call", functionCall, 1 }, .{ "apply", functionApply, 2 }, .{ "bind", functionBind, 1 }, .{ "toString", functionToString, 0 } });
    const thrower = try vm.native("", restricted, 0);
    try object.settle(vm, thrower);
    for (thrower.props.?[0..thrower.n]) |*x| x.flags = val.PropFlags.frozen;
    thrower.flags.fixed = true;
    const never = Value.obj(thrower);
    vm.root(.thrower).* = never;
    for ([_][]const u8{ "caller", "arguments" }) |name| try object.set(vm, p, try vm.key(name), try object.pair(vm, never, never), .{ .accessor = true, .enumerable = false });
    const h = try vm.native("[Symbol.hasInstance]", hasInstance, 1);
    vm.extra_roots[0] = Value.obj(h);
    try object.set(vm, p, Value.sym(vm.sym.hasInstance), Value.obj(h), val.PropFlags.frozen);
    for ([_]*Object{ vm.proto.async_function, vm.proto.generator_function, vm.proto.async_generator_function }, [_][]const u8{ "AsyncFunction", "GeneratorFunction", "AsyncGeneratorFunction" }, 1..) |q, name, i| {
        const c = try vm.native(name, newFunction, 1);
        c.flags.constructor = true;
        c.d.native.magic = @intCast(i);
        c.proto = base;
        try object.add(vm, c, Value.str(vm.a.prototype), Value.obj(q), val.PropFlags.frozen);
        try object.set(vm, q, Value.str(vm.a.constructor), Value.obj(c), quiet);
    }
    for ([_][2]*Object{ .{ vm.proto.generator_function, vm.proto.generator }, .{ vm.proto.async_generator_function, vm.proto.async_generator } }) |x| {
        try object.set(vm, x[0], Value.str(vm.a.prototype), Value.obj(x[1]), quiet);
        try object.set(vm, x[1], Value.str(vm.a.constructor), Value.obj(x[0]), quiet);
    }
}

// ── Symbol, Boolean, errors ─────────────────────────────────────────────────

fn newSymbol(vm: *Vm, _: Value, args: []const Value) Error!Value {
    if (!vm.nt.isUndef()) return vm.throw(.TypeError, "Symbol is not a constructor", .{});
    const d = arg(args, 0);
    return Value.sym(try vm.newSymbol(if (d.isUndef()) d else Value.str(try vm.text(d))));
}
fn symbolFor(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const k = Value.str(try strings.intern(vm, try vm.text(arg(args, 0))));
    if (object.find(vm.symbols, k)) |p| return p.v;
    const s = try vm.newSymbol(k);
    s.how = 2;
    try object.add(vm, vm.symbols, k, Value.sym(s), .{});
    return Value.sym(s);
}
fn symbolKey(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const s = arg(args, 0);
    if (!s.isSymbol()) return vm.throw(.TypeError, "The value is not a symbol", .{});
    return if (s.asSym().how == 2) s.asSym().name else Value.undef;
}
/// The simple value that a wrapper object has.
fn plain(vm: *Vm, this: Value, comptime class: val.Class) Error!Value {
    const fits = switch (class) {
        .symbol => this.isSymbol(),
        .boolean => this.isBool(),
        .number => this.isNumber(),
        .bigint => this.isBig(),
        else => this.isString(),
    };
    if (fits) return this;
    if (this.as(class)) |o| return o.d.boxed.v;
    return vm.throw(.TypeError, "The method was called on a value that is not a " ++ @tagName(class), .{});
}
fn symbolToString(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const s = (try plain(vm, this, .symbol)).asSym();
    var b = strings.Builder{ .vm = vm };
    try b.ascii("Symbol(");
    if (s.name.isString()) try b.str(s.name.asStr());
    try b.unit(')');
    return Value.str(try b.done());
}
fn symbolValue(vm: *Vm, this: Value, _: []const Value) Error!Value {
    return plain(vm, this, .symbol);
}
fn symbolDescription(vm: *Vm, this: Value, _: []const Value) Error!Value {
    return (try plain(vm, this, .symbol)).asSym().name;
}
fn newBoolean(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const v = Value.boolean(arg(args, 0).truthy());
    if (vm.nt.isUndef()) return v;
    const o = try vm.newOf(.boolean, try vm.protoFor(vm.nt, vm.proto.boolean));
    o.d.boxed.v = v;
    return Value.obj(o);
}
fn booleanToString(vm: *Vm, this: Value, _: []const Value) Error!Value {
    return Value.str(try vm.toString(try plain(vm, this, .boolean)));
}
fn booleanValue(vm: *Vm, this: Value, _: []const Value) Error!Value {
    return plain(vm, this, .boolean);
}
fn installSymbol(vm: *Vm) Error!void {
    const p = vm.proto.symbol;
    const c = try constructor(vm, "Symbol", newSymbol, 0, p);
    inline for (@typeInfo(@TypeOf(vm.sym)).@"struct".field_names) |n| try object.set(vm, c, try vm.key(n), Value.sym(@field(vm.sym, n)), val.PropFlags.frozen);
    try methods(vm, c, &.{ .{ "for", symbolFor, 1 }, .{ "keyFor", symbolKey, 1 } });
    try methods(vm, p, &.{ .{ "toString", symbolToString, 0 }, .{ "valueOf", symbolValue, 0 } });
    try vm.getter(p, try vm.key("description"), "get description", symbolDescription, null);
    try object.set(vm, p, Value.sym(vm.sym.toPrimitive), Value.obj(try vm.native("[Symbol.toPrimitive]", symbolValue, 1)), .{ .writable = false, .enumerable = false });
    for ([_]*Object{ vm.proto.boolean, vm.proto.number }, [_]val.Class{ .boolean, .number }, [_]Value{ Value.no, Value.int(0) }) |o, class, v| {
        o.class = class;
        o.d.boxed.v = v;
    }
    _ = try constructor(vm, "Boolean", newBoolean, 1, vm.proto.boolean);
    try methods(vm, vm.proto.boolean, &.{ .{ "toString", booleanToString, 0 }, .{ "valueOf", booleanValue, 0 } });
}

fn newErrorOf(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const me = vm.callee;
    const usual = object.find(me, Value.str(vm.a.prototype)).?.v.asObj();
    const o = try vm.newOf(.@"error", try vm.protoFor(vm.nt, usual));
    // AggregateError has the errors first, SuppressedError the two of them.
    const i: usize = me.d.native.magic;
    if (!arg(args, i).isUndef()) try object.add(vm, o, Value.str(vm.a.message), Value.str(try vm.toString(args[i])), hidden);
    if (i == 2) {
        try vm.setHidden(o, "error", arg(args, 0));
        try vm.setHidden(o, "suppressed", arg(args, 1));
    } else if (arg(args, i + 1).object()) |x| {
        if (try object.has(vm, x, Value.str(vm.a.cause))) try object.add(vm, o, Value.str(vm.a.cause), try object.get(vm, x, Value.str(vm.a.cause), args[i + 1]), hidden);
    }
    if (i == 1) {
        const l = try vm.newArray(0);
        try iterate.into(vm, l, arg(args, 0));
        try vm.setHidden(o, "errors", Value.obj(l));
    }
    try vm.addStack(o);
    return Value.obj(o);
}
fn errorToString(vm: *Vm, this: Value, _: []const Value) Error!Value {
    if (!this.isObject()) return vm.throw(.TypeError, "Error.prototype.toString requires that 'this' be an Object", .{});
    const n = try vm.get(this, Value.str(vm.a.name));
    const m = try vm.get(this, Value.str(vm.a.message));
    const name = if (n.isUndef()) try strings.atom(vm, "Error") else try vm.toString(n);
    const msg = if (m.isUndef()) vm.empty else try vm.toString(m);
    if (name.len == 0) return Value.str(msg);
    if (msg.len == 0) return Value.str(name);
    return Value.str(try strings.concat(vm, try strings.concat(vm, name, try strings.atom(vm, ": ")), msg));
}
fn captureStack(vm: *Vm, _: Value, args: []const Value) Error!Value {
    if (arg(args, 0).object()) |o| try vm.addStack(o);
    return Value.undef;
}
fn installErrors(vm: *Vm) Error!void {
    const p = vm.proto.@"error";
    const base = try constructor(vm, "Error", newErrorOf, 1, p);
    try vm.method(p, "toString", errorToString, 0);
    try vm.setHidden(p, "name", try vm.str("Error"));
    try vm.setHidden(p, "message", Value.str(vm.empty));
    try vm.method(base, "captureStackTrace", captureStack, 1);
    inline for (.{ "TypeError", "RangeError", "SyntaxError", "ReferenceError", "URIError", "EvalError", "AggregateError", "SuppressedError" }, 0..) |n, i| {
        const q = if (i > 5) try vm.bare(p) else @field(vm.proto, n);
        const c = try constructor(vm, n, newErrorOf, if (i > 5) i - 4 else 1, q);
        if (i > 5) c.d.native.magic = i - 5;
        c.proto = base;
        try vm.setHidden(q, "name", try vm.str(n));
        try vm.setHidden(q, "message", Value.str(vm.empty));
    }
}

// ── Number, Math, BigInt ────────────────────────────────────────────────────

fn newNumber(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const nt = vm.nt;
    var v = Value.int(0);
    if (args.len > 0) {
        v = try vm.toNumeric(args[0]);
        if (v.isBig()) v = Value.num(bigint.toF64(v.asBig()));
    }
    if (nt.isUndef()) return v;
    const o = try vm.newOf(.number, try vm.protoFor(nt, vm.proto.number));
    o.d.boxed.v = v;
    return Value.obj(o);
}
fn isInteger(_: *Vm, _: Value, args: []const Value) Error!Value {
    const v = arg(args, 0);
    return Value.boolean(v.isInt() or ((v.isNumber() and v.asNum() == @trunc(v.asNum())) and !std.math.isInf(v.asNum())));
}
fn isSafe(_: *Vm, _: Value, args: []const Value) Error!Value {
    const v = arg(args, 0);
    return Value.boolean(v.isInt() or ((v.isNumber() and v.asNum() == @trunc(v.asNum())) and @abs(v.asNum()) <= 9007199254740991));
}
fn isFinite(_: *Vm, _: Value, args: []const Value) Error!Value {
    const v = arg(args, 0);
    return Value.boolean(v.isNumber() and std.math.isFinite(v.asNum()));
}
fn isNan(_: *Vm, _: Value, args: []const Value) Error!Value {
    const v = arg(args, 0);
    return Value.boolean(v.isNumber() and v.asNum() != v.asNum());
}
fn globalIsNan(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const x = try vm.toNumber(arg(args, 0));
    return Value.boolean(x != x);
}
fn globalIsFinite(vm: *Vm, _: Value, args: []const Value) Error!Value {
    return Value.boolean(std.math.isFinite(try vm.toNumber(arg(args, 0))));
}
fn parseFloat(vm: *Vm, _: Value, args: []const Value) Error!Value {
    if (arg(args, 0).isInt()) return args[0];
    const c = strings.trim((try vm.text(arg(args, 0))).chars(), true, false);
    var b: [800]u8 = undefined;
    var n: usize = 0;
    while (n < c.len() and n < b.len and c.at(n) < 128) : (n += 1) b[n] = @intCast(c.at(n));
    return Value.num(if (strings.decimalPrefix(b[0..n])) |x| x.x else std.math.nan(f64));
}
fn parseInt(vm: *Vm, _: Value, args: []const Value) Error!Value {
    if (arg(args, 0).isInt() and args.len == 1) return args[0];
    const c = strings.trim((try vm.text(arg(args, 0))).chars(), true, false);
    var base = try vm.toInt32(arg(args, 1));
    var i: usize = 0;
    var neg = false;
    if (c.len() > 0 and (c.at(0) == '-' or c.at(0) == '+')) {
        neg = c.at(0) == '-';
        i = 1;
    }
    if (base != 0 and (base < 2 or base > 36)) return Value.nan;
    if ((base == 0 or base == 16) and i + 1 < c.len() and c.at(i) == '0' and c.at(i + 1) | 32 == 'x') {
        base = 16;
        i += 2;
    }
    if (base == 0) base = 10;
    const from = i;
    var x: f64 = 0;
    var small: [400]u8 = undefined;
    while (i < c.len()) : (i += 1) {
        const u = c.at(i);
        const d: i32 = if (u >= '0' and u <= '9') u - '0' else if (u | 32 >= 'a' and u | 32 <= 'z' and u < 128) (u | 32) - 'a' + 10 else 99;
        if (d >= base) break;
        if (i - from < small.len) small[i - from] = @intCast(u);
        x = x * @as(f64, @floatFromInt(base)) + @as(f64, @floatFromInt(d));
    }
    if (i == from) return Value.nan;
    // Long decimals are read exactly.
    if (base == 10 and x > 9007199254740991 and i - from <= small.len) x = strings.parse(small[0 .. i - from]);
    return Value.num(if (neg) -x else x);
}
fn numberValue(vm: *Vm, this: Value, _: []const Value) Error!Value {
    return plain(vm, this, .number);
}
fn numberToString(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const v = try plain(vm, this, .number);
    const base = if (arg(args, 0).isUndef()) 10 else try vm.toInteger(args[0]);
    if (base < 2 or base > 36) return vm.throw(.RangeError, "toString() radix must be between 2 and 36", .{});
    const x = v.asNum();
    if (base == 10 or !std.math.isFinite(x)) return Value.str(try vm.toString(v));
    var out: [1200]u8 = undefined;
    const mid = 1090;
    var a: usize = mid;
    const r = @abs(x);
    var whole = @floor(r);
    var frac = r - whole;
    const digits = "0123456789abcdefghijklmnopqrstuvwxyz";
    while (true) {
        a -= 1;
        out[a] = digits[@intFromFloat(run.remainder(whole, base))];
        whole = @floor(whole / base);
        if (whole < 1) break;
    }
    var e: usize = mid;
    if (frac > 0) {
        out[e] = '.';
        e += 1;
        // Digits until the rest is below half of what the number can tell.
        var delta = @max(0.5 * (std.math.nextAfter(f64, r, std.math.inf(f64)) - r), std.math.floatTrueMin(f64));
        while (e < out.len - 1) {
            frac *= base;
            delta *= base;
            const d = @floor(frac);
            out[e] = digits[@intFromFloat(d)];
            e += 1;
            frac -= d;
            if (frac > 0.5 or (frac == 0.5 and @mod(d, 2) == 1)) {
                if (frac + delta > 1) {
                    // Round up, with the carry.
                    while (true) {
                        e -= 1;
                        if (e == mid) break;
                        const k = std.mem.indexOfScalar(u8, digits, out[e]).? + 1;
                        if (k < @as(usize, @intFromFloat(base))) {
                            out[e] = digits[k];
                            e += 1;
                            break;
                        }
                    }
                    break;
                }
            }
            if (frac < delta) break;
        }
    }
    if (x < 0) {
        a -= 1;
        out[a] = '-';
    }
    return Value.str(try strings.latin(vm, out[a..e]));
}
/// Every decimal digit of a number above 0: 0.d1d2… × 10^exp.
fn exact(x: f64, out: *[800]u8) struct { n: usize, exp: i32 } {
    const bits: u64 = @bitCast(x);
    const be: i32 = @intCast((bits >> 52) & 0x7FF);
    const m = (bits & 0xF_FFFF_FFFF_FFFF) | if (be > 0) @as(u64, 1) << 52 else 0;
    var e: i32 = @as(i32, @max(be, 1)) - 1075;
    var w: [90]u32 = @splat(0);
    w[0] = @truncate(m);
    w[1] = @truncate(m >> 32);
    var len: usize = 2;
    const mul: u32 = if (e >= 0) 2 else 5;
    const point: i32 = if (e >= 0) 0 else e;
    while (e != 0) : (e += if (e > 0) -1 else 1) {
        var carry: u64 = 0;
        for (w[0..len]) |*d| {
            carry += @as(u64, d.*) * mul;
            d.* = @truncate(carry);
            carry >>= 32;
        }
        if (carry > 0) {
            w[len] = @intCast(carry);
            len += 1;
        }
    }
    var t: [900]u8 = undefined;
    var at: usize = t.len;
    while (len > 0) {
        var rem: u64 = 0;
        var i = len;
        while (i > 0) {
            i -= 1;
            const y = (rem << 32) | w[i];
            w[i] = @intCast(y / 1_000_000_000);
            rem = y % 1_000_000_000;
        }
        while (len > 0 and w[len - 1] == 0) len -= 1;
        for (0..9) |_| {
            at -= 1;
            t[at] = @intCast('0' + rem % 10);
            rem /= 10;
        }
    }
    while (at < t.len and t[at] == '0') at += 1;
    const n = t.len - at;
    const keep = @min(n, out.len);
    @memcpy(out[0..keep], t[at..][0..keep]);
    return .{ .n = keep, .exp = @as(i32, @intCast(n)) + point };
}
/// Rounds to n digits, half up; may add one in front.
fn roundAt(d: *[800]u8, len: usize, n: usize, exp: *i32) usize {
    if (n >= len) return len;
    const up = d[n] >= '5';
    var i = n;
    if (up) {
        while (i > 0) {
            i -= 1;
            if (d[i] != '9') {
                d[i] += 1;
                return n;
            }
            d[i] = '0';
        }
        // 999 became 1000.
        std.mem.copyBackwards(u8, d[1 .. n + 1], d[0..n]);
        d[0] = '1';
        exp.* += 1;
        return n + 1;
    }
    return n;
}
pub fn fixed(x: f64, digits: usize, out: *[500]u8) []const u8 {
    var d: [800]u8 = undefined;
    var n: usize = 0;
    var exp: i32 = 0;
    if (x != 0) {
        const e = exact(@abs(x), &d);
        exp = e.exp;
        const keep = exp + @as(i32, @intCast(digits));
        n = if (keep < 0) 0 else roundAt(&d, e.n, @intCast(keep), &exp);
    }
    var w: usize = 0;
    if (x < 0) {
        out[0] = '-';
        w = 1;
    }
    // Digit i stands for 10^(exp - 1 - i).
    var place: i32 = @max(exp, 1) - 1;
    while (place >= -@as(i32, @intCast(digits))) : (place -= 1) {
        if (place == -1) {
            out[w] = '.';
            w += 1;
        }
        const i = exp - 1 - place;
        out[w] = if (i >= 0 and i < n) d[@intCast(i)] else '0';
        w += 1;
    }
    return out[0..w];
}
fn toFixed(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const v = try plain(vm, this, .number);
    const n = try vm.toInteger(arg(args, 0));
    if (n < 0 or n > 100) return vm.throw(.RangeError, "toFixed() digits argument must be between 0 and 100", .{});
    const x = v.asNum();
    if (!(@abs(x) < 1e21)) return Value.str(try vm.toString(v));
    var b: [500]u8 = undefined;
    return Value.str(try strings.latin(vm, fixed(x, @intFromFloat(n), &b)));
}
fn toPrecision(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const v = try plain(vm, this, .number);
    const exponential = vm.callee.d.native.magic == 1;
    const x = v.asNum();
    const none = arg(args, 0).isUndef();
    if (none and !exponential) return Value.str(try vm.toString(v));
    const want = try vm.toInteger(arg(args, 0));
    if (!std.math.isFinite(x)) return Value.str(try vm.toString(v));
    if (exponential and (want < 0 or want > 100)) return vm.throw(.RangeError, "toExponential() argument must be between 0 and 100", .{});
    if (!exponential and (want < 1 or want > 100)) return vm.throw(.RangeError, "toPrecision() argument must be between 1 and 100", .{});
    var p: usize = @as(usize, @intFromFloat(want)) + @intFromBool(exponential);
    var d: [800]u8 = @splat('0');
    var n: usize = 1;
    var exp: i32 = 1;
    if (x != 0) {
        if (none) {
            var s: [24]u8 = undefined;
            const r = strings.shortest(@abs(x), &s);
            @memcpy(d[0..r.n], s[0..r.n]);
            n = r.n;
            exp = r.exp;
            p = n;
        } else {
            const e = exact(@abs(x), &d);
            exp = e.exp;
            n = roundAt(&d, e.n, p, &exp);
        }
    } else if (none) p = 1;
    if (n > p) n = p;
    for (d[n..@max(n, p)]) |*c| c.* = '0';
    var b = strings.Builder{ .vm = vm };
    if (x < 0) try b.unit('-');
    const e = exp - 1;
    if (exponential or e < -6 or e >= p) {
        try b.unit(d[0]);
        if (p > 1) {
            try b.unit('.');
            try b.ascii(d[1..p]);
        }
        var t: [12]u8 = undefined;
        try b.ascii(std.fmt.bufPrint(&t, "e{s}{d}", .{ if (e < 0) "-" else "+", @abs(e) }) catch "");
    } else if (e < 0) {
        try b.ascii("0.");
        for (0..@intCast(-e - 1)) |_| try b.unit('0');
        try b.ascii(d[0..p]);
    } else {
        const k: usize = @intCast(e + 1);
        try b.ascii(d[0..k]);
        if (p > k) {
            try b.unit('.');
            try b.ascii(d[k..p]);
        }
    }
    return Value.str(try b.done());
}

const Unary = enum { abs, ceil, floor, trunc, sqrt, cbrt, exp, expm1, log, log2, log10, log1p, sin, cos, tan, asin, acos, atan, sinh, cosh, tanh, asinh, acosh, atanh, sign, round, fround, f16round };
fn unary(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const f: Unary = @enumFromInt(vm.callee.d.native.magic);
    const v = arg(args, 0);
    if (v.isInt()) switch (f) {
        .ceil, .floor, .trunc, .round => return v,
        else => {},
    };
    const x = if (v.isNumber()) v.asNum() else try vm.toNumber(v);
    const m = std.math;
    return Value.num(switch (f) {
        .abs => @abs(x),
        .ceil => @ceil(x),
        .floor => @floor(x),
        .trunc => @trunc(x),
        .sqrt => @sqrt(x),
        .cbrt => m.cbrt(x),
        .exp => @exp(x),
        .expm1 => m.expm1(x),
        .log => @log(x),
        .log2 => @log2(x),
        .log10 => @log10(x),
        .log1p => m.log1p(x),
        .sin => if (m.isInf(x)) m.nan(f64) else @sin(x),
        .cos => if (m.isInf(x)) m.nan(f64) else @cos(x),
        .tan => if (m.isInf(x)) m.nan(f64) else @tan(x),
        .asin => m.asin(x),
        .acos => m.acos(x),
        .atan => m.atan(x),
        .sinh => m.sinh(x),
        .cosh => m.cosh(x),
        .tanh => m.tanh(x),
        .asinh => m.asinh(x),
        .acosh => m.acosh(x),
        .atanh => m.atanh(x),
        .sign => if (x > 0) 1 else if (x < 0) -1 else x,
        .round => blk: {
            if (!(@abs(x) < 4503599627370496)) break :blk x;
            const r = @floor(x);
            const y = if (x - r >= 0.5) r + 1 else r;
            break :blk if (y == 0 and m.signbit(x)) -0.0 else y;
        },
        .fround => @as(f32, @floatCast(x)),
        .f16round => @as(f16, @floatCast(x)),
    });
}
fn maxMin(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const min = vm.callee.d.native.magic == 1;
    if (args.len == 2 and args[0].isInt() and args[1].isInt()) return if ((args[0].asInt() < args[1].asInt()) == min) args[0] else args[1];
    var r: f64 = if (min) std.math.inf(f64) else -std.math.inf(f64);
    for (args) |a| {
        const x = try vm.toNumber(a);
        if (x != x or r != r) r = std.math.nan(f64) else if (if (min) x < r else x > r) r = x else if (x == 0 and r == 0 and std.math.signbit(x) == min) r = x;
    }
    return Value.num(r);
}
fn mathPow(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const x = try vm.toNumber(arg(args, 0));
    return Value.num(run.power(x, try vm.toNumber(arg(args, 1))));
}
fn mathAtan2(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const y = try vm.toNumber(arg(args, 0));
    return Value.num(std.math.atan2(y, try vm.toNumber(arg(args, 1))));
}
fn mathHypot(vm: *Vm, _: Value, args: []const Value) Error!Value {
    var big: f64 = 0;
    var inf = false;
    for (args) |a| {
        const x = @abs(try vm.toNumber(a));
        if (std.math.isInf(x)) inf = true;
        big = if (x != x or big != big) std.math.nan(f64) else @max(big, x);
    }
    if (inf) return Value.num(std.math.inf(f64));
    if (big == 0 or big != big) return Value.num(big);
    var s: f64 = 0;
    var c: f64 = 0;
    for (args) |a| {
        const q = try vm.toNumber(a) / big;
        const y = q * q - c;
        const t = s + y;
        c = (t - s) - y;
        s = t;
    }
    return Value.num(@sqrt(s) * big);
}
fn mathImul(vm: *Vm, _: Value, args: []const Value) Error!Value {
    return Value.int(try vm.toInt32(arg(args, 0)) *% try vm.toInt32(arg(args, 1)));
}
fn mathClz(vm: *Vm, _: Value, args: []const Value) Error!Value {
    return Value.int(@clz(@as(u32, @bitCast(try vm.toInt32(arg(args, 0))))));
}
fn mathRandom(vm: *Vm, _: Value, _: []const Value) Error!Value {
    // xorshift64*
    vm.rng ^= vm.rng >> 12;
    vm.rng ^= vm.rng << 25;
    vm.rng ^= vm.rng >> 27;
    const x = vm.rng *% 0x2545_F491_4F6C_DD1D;
    return Value.num(@as(f64, @floatFromInt(x >> 11)) * 0x1p-53);
}
fn newBig(vm: *Vm, _: Value, args: []const Value) Error!Value {
    if (!vm.nt.isUndef()) return vm.throw(.TypeError, "BigInt is not a constructor", .{});
    const v = try vm.toPrimitive(arg(args, 0), .number);
    return if (v.isNumber()) bigint.fromF64(vm, v.asNum()) else bigint.from(vm, v);
}
fn bigToString(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const v = try plain(vm, this, .bigint);
    const base = if (arg(args, 0).isUndef()) 10 else try vm.toInteger(args[0]);
    if (base < 2 or base > 36) return vm.throw(.RangeError, "toString() radix must be between 2 and 36", .{});
    return Value.str(try bigint.toString(vm, v.asBig(), @intFromFloat(base)));
}
fn bigValue(vm: *Vm, this: Value, _: []const Value) Error!Value {
    return plain(vm, this, .bigint);
}
fn bigWrap(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const signed = vm.callee.d.native.magic == 0;
    const n = try vm.toInteger(arg(args, 0));
    if (n < 0 or n > 1 << 24) return vm.throw(.RangeError, "Invalid value: not (convertible to) a safe integer", .{});
    return bigint.wrap(vm, @intFromFloat(n), (try bigint.from(vm, arg(args, 1))).asBig(), signed);
}
fn installNumbers(vm: *Vm) Error!void {
    const p = vm.proto.number;
    const c = try constructor(vm, "Number", newNumber, 1, p);
    const g = vm.global;
    try methods(vm, g, &.{ .{ "parseFloat", parseFloat, 1 }, .{ "parseInt", parseInt, 2 }, .{ "isNaN", globalIsNan, 1 }, .{ "isFinite", globalIsFinite, 1 } });
    try vm.setHidden(c, "parseFloat", try vm.getName(Value.obj(g), "parseFloat"));
    try vm.setHidden(c, "parseInt", try vm.getName(Value.obj(g), "parseInt"));
    try methods(vm, c, &.{ .{ "isInteger", isInteger, 1 }, .{ "isSafeInteger", isSafe, 1 }, .{ "isFinite", isFinite, 1 }, .{ "isNaN", isNan, 1 } });
    const K = struct { []const u8, f64 };
    for ([_]K{
        .{ "MAX_SAFE_INTEGER", 9007199254740991 },     .{ "MIN_SAFE_INTEGER", -9007199254740991 },
        .{ "MAX_VALUE", std.math.floatMax(f64) },      .{ "MIN_VALUE", std.math.floatTrueMin(f64) },
        .{ "EPSILON", std.math.floatEps(f64) },        .{ "POSITIVE_INFINITY", std.math.inf(f64) },
        .{ "NEGATIVE_INFINITY", -std.math.inf(f64) },  .{ "NaN", std.math.nan(f64) },
    }) |k| try object.set(vm, c, try vm.key(k[0]), Value.num(k[1]), val.PropFlags.frozen);
    try methods(vm, p, &.{ .{ "toString", numberToString, 1 }, .{ "valueOf", numberValue, 0 }, .{ "toFixed", toFixed, 1 } });
    try family(vm, p, toPrecision, enum { toPrecision, toExponential }, 1);

    const m = try vm.newObject();
    try vm.setHidden(g, "Math", Value.obj(m));
    try tag(vm, m, "Math");
    for ([_]K{
        .{ "PI", std.math.pi },                .{ "E", std.math.e },           .{ "LN2", std.math.ln2 },       .{ "LN10", std.math.ln10 },
        .{ "LOG2E", std.math.log2e },          .{ "LOG10E", std.math.log10e }, .{ "SQRT2", std.math.sqrt2 },   .{ "SQRT1_2", std.math.sqrt1_2 },
    }) |k| try object.set(vm, m, try vm.key(k[0]), Value.num(k[1]), val.PropFlags.frozen);
    try family(vm, m, unary, Unary, 1);
    try family(vm, m, maxMin, enum { max, min }, 2);
    try methods(vm, m, &.{ .{ "pow", mathPow, 2 }, .{ "atan2", mathAtan2, 2 }, .{ "hypot", mathHypot, 2 }, .{ "imul", mathImul, 2 }, .{ "clz32", mathClz, 1 }, .{ "random", mathRandom, 0 } });

    const b = try constructor(vm, "BigInt", newBig, 1, vm.proto.bigint);
    try family(vm, b, bigWrap, enum { asIntN, asUintN }, 2);
    try methods(vm, vm.proto.bigint, &.{ .{ "toString", bigToString, 0 }, .{ "valueOf", bigValue, 0 } });
}

// ── Reflect and Proxy ───────────────────────────────────────────────────────

fn target(vm: *Vm, args: []const Value) Error!*Object {
    return arg(args, 0).object() orelse vm.throw(.TypeError, "Reflect method called on non-object", .{});
}
fn reflectGet(vm: *Vm, _: Value, args: []const Value) Error!Value {
    return object.get(vm, try target(vm, args), try strings.keyOf(vm, arg(args, 1)), if (args.len > 2) args[2] else args[0]);
}
fn quietly(vm: *Vm, r: Error!void) Error!Value {
    r catch |e| {
        // (what a trap or a setter throws goes on)
        if (e == error.Throw and vm.exception.as(.@"error") != null and vm.exception.asObj().proto == vm.proto.TypeError) {
            // (but not that a trap lied)
            var b: [100]u8 = undefined;
            const why = try vm.utf8(Value.str(try strings.sub(vm, try vm.text(try vm.getName(vm.exception, "message")), 0, @min(30, (try vm.text(try vm.getName(vm.exception, "message"))).len))), &b);
            if (std.mem.indexOf(u8, why, "on proxy: the trap") == null) return Value.no;
        }
        return e;
    };
    return Value.yes;
}
/// (a ring of prototypes is an answer here, not an error)
fn quietly2(vm: *Vm, r: Error!bool) Error!Value {
    const ok = r catch |e| {
        if (e == error.Throw and vm.exception.as(.@"error") != null) {
            var b: [40]u8 = undefined;
            if (std.mem.startsWith(u8, try vm.utf8(try vm.getName(vm.exception, "message"), &b), "Cyclic")) return Value.no;
        }
        return e;
    };
    return Value.boolean(ok);
}
fn reflectSet(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const o = try target(vm, args);
    return quietly(vm, object.put(vm, o, try strings.keyOf(vm, arg(args, 1)), arg(args, 2), if (args.len > 3) args[3] else args[0], true));
}
fn reflectHas(vm: *Vm, _: Value, args: []const Value) Error!Value {
    return Value.boolean(try object.has(vm, try target(vm, args), try strings.keyOf(vm, arg(args, 1))));
}
fn reflectDelete(vm: *Vm, _: Value, args: []const Value) Error!Value {
    return Value.boolean(try object.delete(vm, try target(vm, args), try strings.keyOf(vm, arg(args, 1)), false));
}
fn reflectKeys(vm: *Vm, _: Value, args: []const Value) Error!Value {
    return Value.obj(try object.keys(vm, try target(vm, args), .{ .symbols = true }));
}
fn reflectDefine(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const o = try target(vm, args);
    const k = try strings.keyOf(vm, arg(args, 1));
    if (o.class == .proxy) return quietly(vm, object.define(vm, o, k, arg(args, 2)));
    const d = try object.toOwn(vm, arg(args, 2), try object.getOwn(vm, o, k));
    return quietly(vm, object.defineOwn(vm, o, k, d, true));
}
fn reflectProto(vm: *Vm, _: Value, args: []const Value) Error!Value {
    return if (try object.getProto(vm, try target(vm, args))) |p| Value.obj(p) else Value.nil;
}
fn reflectSetProto(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const o = try target(vm, args);
    const p = arg(args, 1);
    if (!p.isObject() and !p.isNil()) return vm.throw(.TypeError, "Object prototype may only be an Object or null: undefined", .{});
    return quietly2(vm, object.setProto(vm, o, p.object()));
}
fn reflectApply(vm: *Vm, _: Value, args: []const Value) Error!Value {
    if (!arg(args, 0).isCallable()) return vm.throw(.TypeError, "Reflect.apply was called on a value that is no function", .{});
    return vm.call(args[0], arg(args, 1), try listOf(vm, arg(args, 2)));
}
fn reflectConstruct(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const nt = if (args.len > 2) args[2] else arg(args, 0);
    if (!nt.isObject() or !nt.asObj().flags.constructor) return vm.throw(.TypeError, "The value is not a constructor", .{});
    return vm.construct(arg(args, 0), try listOf(vm, arg(args, 1)), nt);
}
fn newProxy(vm: *Vm, _: Value, args: []const Value) Error!Value {
    if (vm.nt.isUndef()) return vm.throw(.TypeError, "Constructor Proxy requires 'new'", .{});
    return makeProxy(vm, args);
}
fn makeProxy(vm: *Vm, args: []const Value) Error!Value {
    const t = arg(args, 0).object();
    if (t == null or !arg(args, 1).isObject()) return vm.throw(.TypeError, "Cannot create proxy with a non-object as target or handler", .{});
    const o = try vm.bare(null);
    o.class = .proxy;
    o.flags = .{ .callable = t.?.flags.callable, .constructor = t.?.flags.constructor, .exotic = true };
    o.d = .{ .proxy = .{ .target = args[0], .handler = args[1] } };
    return Value.obj(o);
}
fn revocable(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const p = try makeProxy(vm, args);
    const f = try vm.native("", revoke, 0);
    f.d.native.data = p;
    const o = try vm.newObject();
    try vm.setName(o, "proxy", p);
    try vm.setName(o, "revoke", Value.obj(f));
    return Value.obj(o);
}
fn revoke(vm: *Vm, _: Value, _: []const Value) Error!Value {
    vm.callee.d.native.data.asObj().d.proxy.handler = Value.nil;
    return Value.undef;
}
fn installReflect(vm: *Vm) Error!void {
    const r = try vm.newObject();
    try vm.setHidden(vm.global, "Reflect", Value.obj(r));
    try tag(vm, r, "Reflect");
    try methods(vm, r, &.{
        .{ "get", reflectGet, 2 },              .{ "set", reflectSet, 3 },
        .{ "has", reflectHas, 2 },              .{ "deleteProperty", reflectDelete, 2 },
        .{ "ownKeys", reflectKeys, 1 },         .{ "defineProperty", reflectDefine, 3 },
        .{ "getPrototypeOf", reflectProto, 1 }, .{ "setPrototypeOf", reflectSetProto, 2 },
        .{ "apply", reflectApply, 3 },          .{ "construct", reflectConstruct, 2 },
        .{ "getOwnPropertyDescriptor", getOwnDescriptor, 2 },
    });
    try vm.method(r, "isExtensible", struct {
        fn f(m: *Vm, _: Value, args: []const Value) Error!Value {
            return Value.boolean(try object.extensible(m, try target(m, args)));
        }
    }.f, 1);
    try vm.method(r, "preventExtensions", struct {
        fn f(m: *Vm, _: Value, args: []const Value) Error!Value {
            return Value.boolean(try object.preventExtensions(m, try target(m, args)));
        }
    }.f, 1);
    const c = try vm.native("Proxy", newProxy, 2);
    c.flags.constructor = true;
    try vm.setHidden(vm.global, "Proxy", Value.obj(c));
    try vm.method(c, "revocable", revocable, 2);
}

// ── Addresses ───────────────────────────────────────────────────────────────

fn encodeComponent(vm: *Vm, _: Value, args: []const Value) Error!Value {
    return encode(vm, arg(args, 0), "-_.!~*'()");
}
fn encodeUri(vm: *Vm, _: Value, args: []const Value) Error!Value {
    return encode(vm, arg(args, 0), "-_.!~*'();/?:@&=+$,#");
}
fn encode(vm: *Vm, v: Value, keep: []const u8) Error!Value {
    const c = (try vm.text(v)).chars();
    var b = strings.Builder{ .vm = vm };
    var i: usize = 0;
    while (i < c.len()) {
        const p = c.point(i);
        i += p.n;
        if (p.cp < 128 and (std.ascii.isAlphanumeric(@intCast(p.cp)) or std.mem.indexOfScalar(u8, keep, @intCast(p.cp)) != null)) {
            try b.unit(@intCast(p.cp));
            continue;
        }
        if (p.cp >= 0xD800 and p.cp < 0xE000) return vm.throw(.URIError, "URI malformed", .{});
        var u: [4]u8 = undefined;
        for (u[0..strings.encode(p.cp, &u)]) |x| {
            var h: [3]u8 = undefined;
            try b.ascii(std.fmt.bufPrint(&h, "%{X:0>2}", .{x}) catch "");
        }
    }
    return Value.str(try b.done());
}
fn decodeComponent(vm: *Vm, _: Value, args: []const Value) Error!Value {
    return decode(vm, arg(args, 0), "");
}
fn decodeUri(vm: *Vm, _: Value, args: []const Value) Error!Value {
    return decode(vm, arg(args, 0), ";/?:@&=+$,#");
}
fn hexByte(c: val.Chars, i: usize) ?u8 {
    if (i + 2 >= c.len() or c.at(i) != '%') return null;
    const a = c.at(i + 1);
    const b = c.at(i + 2);
    if (a > 127 or b > 127) return null;
    const x = std.fmt.charToDigit(@intCast(a), 16) catch return null;
    const y = std.fmt.charToDigit(@intCast(b), 16) catch return null;
    return x * 16 + y;
}
fn decode(vm: *Vm, v: Value, keep: []const u8) Error!Value {
    const c = (try vm.text(v)).chars();
    var b = strings.Builder{ .vm = vm };
    var i: usize = 0;
    while (i < c.len()) {
        if (c.at(i) != '%') {
            try b.unit(c.at(i));
            i += 1;
            continue;
        }
        const from = i;
        var u: [4]u8 = undefined;
        u[0] = hexByte(c, i) orelse return vm.throw(.URIError, "URI malformed", .{});
        i += 3;
        const n = std.unicode.utf8ByteSequenceLength(u[0]) catch return vm.throw(.URIError, "URI malformed", .{});
        for (1..n) |k| {
            u[k] = (if (i < c.len()) hexByte(c, i) else null) orelse return vm.throw(.URIError, "URI malformed", .{});
            i += 3;
        }
        const cp = std.unicode.utf8Decode(u[0..n]) catch return vm.throw(.URIError, "URI malformed", .{});
        if (n == 1 and std.mem.indexOfScalar(u8, keep, u[0]) != null) try b.chars(c.sub(from, i)) else try b.point(cp);
    }
    return Value.str(try b.done());
}
fn escapeOld(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const c = (try vm.text(arg(args, 0))).chars();
    var b = strings.Builder{ .vm = vm };
    for (0..c.len()) |i| {
        const u = c.at(i);
        var h: [8]u8 = undefined;
        if (u < 128 and (std.ascii.isAlphanumeric(@intCast(u)) or std.mem.indexOfScalar(u8, "@*_+-./", @intCast(u)) != null)) try b.unit(u) else if (u < 256) try b.ascii(std.fmt.bufPrint(&h, "%{X:0>2}", .{u}) catch "") else try b.ascii(std.fmt.bufPrint(&h, "%u{X:0>4}", .{u}) catch "");
    }
    return Value.str(try b.done());
}
fn unescapeOld(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const c = (try vm.text(arg(args, 0))).chars();
    var b = strings.Builder{ .vm = vm };
    var i: usize = 0;
    while (i < c.len()) {
        if (c.at(i) == '%') {
            if (i + 5 < c.len() and c.at(i + 1) == 'u') {
                var unit: u16 = 0;
                const fine = for (2..6) |k| {
                    unit = unit *% 16 + (std.fmt.charToDigit(@intCast(@min(c.at(i + k), 127)), 16) catch break false);
                } else true;
                if (fine) {
                    try b.unit(unit);
                    i += 6;
                    continue;
                }
            }
            if (hexByte(c, i)) |u| {
                try b.unit(u);
                i += 3;
                continue;
            }
        }
        try b.unit(c.at(i));
        i += 1;
    }
    return Value.str(try b.done());
}
