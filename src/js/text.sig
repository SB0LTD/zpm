//! String.
const std = @import("std");
const uni = @import("unicode");
const val = @import("value.sig");
const strings = @import("strings.sig");
const object = @import("object.sig");
const iterate = @import("iterate.sig");
const regexp = @import("regexp.sig");
const b = @import("builtins.sig");
const vm_mod = @import("vm.sig");
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const Value = val.Value;
const String = val.String;
const arg = b.arg;

fn this_(vm: *Vm, v: Value) Error!*String {
    if (v.isString()) return strings.flat(vm, v.asStr());
    if (v.isNullish()) return vm.throw(.TypeError, "String method called on null or undefined", .{});
    return vm.text(v);
}
fn newString(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const nt = vm.nt;
    const v = arg(args, 0);
    const s = if (args.len == 0) vm.empty else if (nt.isUndef() and v.isSymbol()) (try vm.invoke(v, "toString", &.{})).asStr() else try vm.text(v);
    if (nt.isUndef()) return Value.str(s);
    const o = try vm.toObject(Value.str(s));
    o.proto = try vm.protoFor(nt, vm.proto.string);
    return Value.obj(o);
}
fn toString(vm: *Vm, this: Value, _: []const Value) Error!Value {
    if (this.isString()) return this;
    if (this.as(.string)) |o| return o.d.boxed.v;
    if (this.isObject() and this.asObj() == vm.proto.string) return Value.str(vm.empty);
    return vm.throw(.TypeError, "String.prototype.toString requires that 'this' be a String", .{});
}
fn fromCharCode(vm: *Vm, _: Value, args: []const Value) Error!Value {
    if (args.len == 1 and args[0].isInt() and args[0].asInt() >= 0 and args[0].asInt() < 256) return Value.str(try vm.single(@intCast(args[0].asInt())));
    var s = strings.Builder{ .vm = vm };
    for (args) |a| try s.unit(@truncate(vm_mod.toU32(try vm.toNumber(a))));
    return Value.str(try s.done());
}
fn fromCodePoint(vm: *Vm, _: Value, args: []const Value) Error!Value {
    var s = strings.Builder{ .vm = vm };
    for (args) |a| {
        const x = try vm.toNumber(a);
        if (!(x >= 0 and x <= 0x10FFFF and x == @floor(x))) {
            var t: [40]u8 = undefined;
            return vm.throw(.RangeError, "Invalid code point {s}", .{try vm.utf8(a, &t)});
        }
        try s.point(@intFromFloat(x));
    }
    return Value.str(try s.done());
}
fn raw(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const t = try vm.toObject(try vm.get(arg(args, 0), Value.str(vm.a.raw)));
    const n = try vm.lengthOf(t);
    var s = strings.Builder{ .vm = vm };
    for (0..n) |i| {
        try s.str(try vm.toString(try vm.getIndex(t, i)));
        if (i + 1 < n and i + 1 < args.len) try s.str(try vm.toString(args[i + 1]));
    }
    return Value.str(try s.done());
}

fn charAt(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const kind = vm.callee.d.native.magic; // charAt charCodeAt codePointAt at
    const s = try this_(vm, this);
    var i = if (arg(args, 0).isInt()) @as(f64, @floatFromInt(args[0].asInt())) else try vm.toInteger(arg(args, 0));
    if (kind == 3 and i < 0) i += @floatFromInt(s.len);
    if (i < 0 or i >= @as(f64, @floatFromInt(s.len))) return switch (kind) {
        0 => Value.str(vm.empty),
        1 => Value.nan,
        else => Value.undef,
    };
    const at: usize = @intFromFloat(i);
    const c = s.chars();
    return switch (kind) {
        1 => Value.int(c.at(at)),
        2 => Value.count(c.point(at).cp),
        else => if (c.at(at) < 256) Value.str(try vm.single(@intCast(c.at(at)))) else Value.str(try strings.sub(vm, s, at, at + 1)),
    };
}
const Search = enum { indexOf, lastIndexOf, includes, startsWith, endsWith };
fn search(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const kind: Search = @enumFromInt(vm.callee.d.native.magic);
    const s = try this_(vm, this);
    if (@intFromEnum(kind) >= 2 and try regexp.isPattern(vm, arg(args, 0))) return vm.throw(.TypeError, "First argument to String.prototype.{s} must not be a regular expression", .{@tagName(kind)});
    const w = (try vm.text(arg(args, 0))).chars();
    const c = s.chars();
    const n = c.len();
    const len: f64 = @floatFromInt(n);
    const p = arg(args, 1);
    switch (kind) {
        .indexOf, .includes => {
            const from: usize = @intFromFloat(@min(len, @max(0, try vm.toInteger(p))));
            const r = c.indexOf(w, from);
            if (kind == .includes) return Value.boolean(r != null);
            return if (r) |i| Value.count(i) else Value.int(-1);
        },
        .lastIndexOf => {
            const x = try vm.toNumber(p);
            if (w.len() > n) return Value.int(-1);
            var i: usize = @min(n - w.len(), if (x != x) n else @as(usize, @intFromFloat(@min(len, @max(0, x)))));
            while (true) : (i -= 1) {
                if (c.sub(i, i + w.len()).eql(w)) return Value.count(i);
                if (i == 0) return Value.int(-1);
            }
        },
        .startsWith => {
            const from: usize = @intFromFloat(@min(len, @max(0, try vm.toInteger(p))));
            return Value.boolean(from + w.len() <= n and c.sub(from, from + w.len()).eql(w));
        },
        .endsWith => {
            const e: usize = if (p.isUndef()) n else @intFromFloat(@min(len, @max(0, try vm.toInteger(p))));
            return Value.boolean(w.len() <= e and c.sub(e - w.len(), e).eql(w));
        },
    }
}
fn cut(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const kind = vm.callee.d.native.magic; // slice substring substr
    const s = try this_(vm, this);
    const n = s.len;
    const len: f64 = @floatFromInt(n);
    const p = arg(args, 0);
    const q = arg(args, 1);
    var x: usize = undefined;
    var y: usize = undefined;
    switch (kind) {
        0 => {
            x = try @import("array.sig").relative(vm, p, n, 0);
            y = try @import("array.sig").relative(vm, q, n, n);
        },
        1 => {
            x = @intFromFloat(@min(len, @max(0, try vm.toInteger(p))));
            y = if (q.isUndef()) n else @intFromFloat(@min(len, @max(0, try vm.toInteger(q))));
            if (x > y) std.mem.swap(usize, &x, &y);
        },
        else => {
            x = try @import("array.sig").relative(vm, p, n, 0);
            y = if (q.isUndef()) n else x + @as(usize, @intFromFloat(@min(len - @as(f64, @floatFromInt(x)), @max(0, try vm.toInteger(q)))));
        },
    }
    if (x >= y) return Value.str(vm.empty);
    return Value.str(try strings.sub(vm, s, x, y));
}
fn trim(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const kind = vm.callee.d.native.magic;
    const s = try this_(vm, this);
    const c = strings.trim(s.chars(), kind != 2, kind != 1);
    return if (c.len() == s.len) Value.str(s) else Value.str(try strings.make(vm, c));
}
fn pad(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const at_end = vm.callee.d.native.magic == 1;
    const s = try this_(vm, this);
    const want = try vm.toInteger(arg(args, 0));
    const f = (if (arg(args, 1).isUndef()) try vm.single(' ') else try vm.text(args[1])).chars();
    if (want <= @as(f64, @floatFromInt(s.len)) or f.len() == 0) return Value.str(s);
    if (want > strings.max_len) return vm.throw(.RangeError, "Invalid string length", .{});
    var o = strings.Builder{ .vm = vm };
    if (at_end) try o.chars(s.chars());
    const n = @as(usize, @intFromFloat(want)) - s.len;
    for (0..n) |i| try o.unit(f.at(i % f.len()));
    if (!at_end) try o.chars(s.chars());
    return Value.str(try o.done());
}
fn repeat(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const s = try this_(vm, this);
    const n = try vm.toInteger(arg(args, 0));
    if (n < 0 or std.math.isInf(n)) return vm.throw(.RangeError, "Invalid count value: {d}", .{n});
    if (s.len == 0) return Value.str(vm.empty);
    if (n * @as(f64, @floatFromInt(s.len)) > strings.max_len) return vm.throw(.RangeError, "Invalid string length", .{});
    var o = strings.Builder{ .vm = vm };
    for (0..@intFromFloat(n)) |_| try o.chars(s.chars());
    return Value.str(try o.done());
}
fn case(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const up = vm.callee.d.native.magic & 1 == 1;
    const s = try this_(vm, this);
    const c = s.chars();
    if (c == .a) {
        var plain = true;
        var same = true;
        for (c.a) |u| {
            if (u >= 128) plain = false;
            if (if (up) u >= 'a' and u <= 'z' else u >= 'A' and u <= 'Z') same = false;
        }
        if (plain and same) return Value.str(s);
        if (plain) {
            const r = try strings.alloc8(vm, c.a.len);
            for (strings.bytes(r), c.a) |*o, u| o.* = if (up) std.ascii.toUpper(u) else std.ascii.toLower(u);
            return Value.str(r);
        }
    }
    var o = strings.Builder{ .vm = vm };
    var i: usize = 0;
    while (i < c.len()) {
        const p = c.point(i);
        i += p.n;
        if (p.cp >= 0xD800 and p.cp < 0xE000) {
            try o.point(p.cp);
            continue;
        }
        if (p.cp == 0x3A3 and !up) {
            // Sigma at the end of a word
            const before = i >= 2 and letter(c.at(i - 2));
            const after = i < c.len() and letter(c.at(i));
            try o.point(if (before and !after) 0x3C2 else 0x3C3);
            continue;
        }
        var m: [uni.longest_case_mapping]u21 = undefined;
        for (uni.caseMapping(@intCast(p.cp), if (up) .upper else .lower, &m)) |x| try o.point(x);
    }
    return Value.str(try o.done());
}
fn letter(u: u16) bool {
    if (u >= 0xD800 and u < 0xE000) return true;
    return switch (uni.generalCategory(u)) {
        else => |g| std.ascii.toLower(@tagName(g)[0]) == 'l',
    };
}
fn normalize(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const s = try this_(vm, this);
    var fb: [8]u8 = undefined;
    const name = if (arg(args, 0).isUndef()) "NFC" else try vm.utf8(args[0], &fb);
    const form = std.meta.stringToEnum(uni.Form, loweredInto(fb[0..name.len], name)) orelse return vm.throw(.RangeError, "The normalization form should be one of NFC, NFD, NFKC, NFKD.", .{});
    const n = strings.utf8Len(s.chars());
    const cell = try vm.alloc(.raw, 8 + n);
    const text = strings.toUtf8(s.chars(), @as([*]u8, @ptrCast(cell))[8..][0..n]);
    var it = uni.Normalizer.init(text, form);
    var o = strings.Builder{ .vm = vm };
    while (it.next()) |cp| try o.point(cp);
    std.mem.doNotOptimizeAway(cell);
    return Value.str(try o.done());
}
fn compare(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const s = try this_(vm, this);
    const t = try vm.text(arg(args, 0));
    return Value.int(collate(s.chars(), t.chars()));
}
/// Order for people: letters by their base, marks and case only when all
/// else is equal; small letters first.
pub fn collate(x: val.Chars, y: val.Chars) i32 {
    var i: usize = 0;
    var k: usize = 0;
    var later: i32 = 0;
    while (i < x.len() and k < y.len()) {
        const p = x.point(i);
        const q = y.point(k);
        i += p.n;
        k += q.n;
        if (p.cp == q.cp) continue;
        const f = weight(p.cp);
        const g = weight(q.cp);
        if (f.base != g.base) return if (f.base < g.base) -1 else 1;
        if (later == 0) later = if (f.rest < g.rest) -1 else 1;
    }
    if (i < x.len()) return 1;
    if (k < y.len()) return -1;
    return later;
}
fn weight(cp: u32) struct { base: u32, rest: u32 } {
    if (cp >= 0xD800 and cp < 0xE000) return .{ .base = cp, .rest = 0 };
    var m: [uni.longest_case_mapping]u21 = undefined;
    const l = uni.caseMapping(@intCast(cp), .lower, &m);
    var base: u32 = if (l.len == 1) l[0] else cp;
    const upper = base != cp;
    var mark: u32 = 0;
    if (base >= 0xC0) {
        var t: [4]u8 = undefined;
        var it = uni.Normalizer.init(t[0..strings.encode(base, &t)], .nfd);
        if (it.next()) |d| {
            mark = if (d != base) base else 0;
            base = d;
        }
    }
    // Spaces, then signs, digits, letters.
    const group: u32 = if (base < 128) (if (base <= 32) 0 else if (std.ascii.isDigit(@intCast(base))) 2 else if (std.ascii.isAlphabetic(@intCast(base))) 3 else 1) else 3;
    return .{ .base = (group << 24) | base, .rest = (mark << 1) | @intFromBool(upper) };
}
fn iterator(vm: *Vm, this: Value, _: []const Value) Error!Value {
    return Value.obj(try iterate.new(vm, Value.str(try this_(vm, this)), .string));
}
fn localeWell(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const c = (try this_(vm, this)).chars();
    const fix = vm.callee.d.native.magic == 1;
    var o = strings.Builder{ .vm = vm };
    var i: usize = 0;
    while (i < c.len()) {
        const p = c.point(i);
        i += p.n;
        const lone = p.cp >= 0xD800 and p.cp < 0xE000;
        if (lone and !fix) return Value.no;
        if (fix) try o.point(if (lone) 0xFFFD else p.cp);
    }
    return if (fix) Value.str(try o.done()) else Value.yes;
}

// ── With patterns ───────────────────────────────────────────────────────────

/// Hands over to the pattern's own method, if the argument is one.
fn delegate(vm: *Vm, this: Value, args: []const Value, sym: *val.Symbol) Error!?Value {
    const p = arg(args, 0);
    if (!p.isObject() or this.isNullish()) return null;
    const f = try vm.get(p, Value.sym(sym));
    if (f.isNullish()) return null;
    const all = [2]Value{ this, arg(args, 1) };
    return try vm.call(f, p, all[0..if (sym == vm.sym.replace or sym == vm.sym.split) 2 else 1]);
}
/// A pattern without the flag g.
fn notGlobal(vm: *Vm, p: Value) Error!bool {
    if (!try regexp.isPattern(vm, p)) return false;
    const f = try vm.getName(p, "flags");
    if (f.isNullish()) return vm.throw(.TypeError, "The pattern has no flags", .{});
    return (try vm.text(f)).chars().indexOf(.{ .a = "g" }, 0) == null;
}
fn replace(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const all = vm.callee.d.native.magic == 1;
    if (all and try notGlobal(vm, arg(args, 0))) return vm.throw(.TypeError, "replaceAll must be called with a global RegExp", .{});
    if (try delegate(vm, this, args, vm.sym.replace)) |v| return v;
    const s = try this_(vm, this);
    const w = try vm.text(arg(args, 0));
    const with = if (arg(args, 1).isCallable()) args[1] else Value.str(try vm.text(arg(args, 1)));
    var o = strings.Builder{ .vm = vm };
    var done: usize = 0;
    var at: usize = 0;
    var hit = false;
    while (s.chars().indexOf(w.chars(), at)) |i| {
        hit = true;
        try o.chars(s.chars().sub(done, i));
        try regexp.answer(vm, &o, with, s, &.{ @intCast(i), @intCast(i + w.len) }, Value.undef);
        done = i + w.len;
        at = if (w.len == 0) i + 1 else done;
        if (!all or at > s.len) break;
    }
    if (!hit) return Value.str(s);
    try o.chars(s.chars().sub(done, s.len));
    return Value.str(try o.done());
}
fn split(vm: *Vm, this: Value, args: []const Value) Error!Value {
    if (try delegate(vm, this, args, vm.sym.split)) |v| return v;
    const s = try this_(vm, this);
    const limit: u32 = if (arg(args, 1).isUndef()) 0xFFFF_FFFF else vm_mod.toU32(try vm.toNumber(args[1]));
    const by = arg(args, 0);
    const w = if (by.isUndef()) vm.empty else try vm.text(by);
    if (limit == 0) return Value.obj(try vm.newArray(0));
    if (by.isUndef()) return Value.obj(try vm.arrayOf(&.{Value.str(s)}));
    const out = try vm.newArray(0);
    if (w.len == 0) {
        for (0..@min(s.len, limit)) |i| try object.append(vm, out, Value.str(if (s.chars().at(i) < 256) try vm.single(@intCast(s.chars().at(i))) else try strings.sub(vm, s, i, i + 1)));
        return Value.obj(out);
    }
    var at: usize = 0;
    while (s.chars().indexOf(w.chars(), at)) |i| {
        try object.append(vm, out, Value.str(try strings.sub(vm, s, at, i)));
        if (out.d.array.used == limit) return Value.obj(out);
        at = i + w.len;
    }
    try object.append(vm, out, Value.str(try strings.sub(vm, s, at, s.len)));
    return Value.obj(out);
}
fn concat(vm: *Vm, this: Value, args: []const Value) Error!Value {
    var s = try this_(vm, this);
    for (args) |x| s = try strings.concat(vm, s, try vm.toString(x));
    return Value.str(s);
}
fn match(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const kind = vm.callee.d.native.magic; // match matchAll search
    const sym = switch (kind) {
        0 => vm.sym.match,
        1 => vm.sym.matchAll,
        else => vm.sym.search,
    };
    if (kind == 1 and try notGlobal(vm, arg(args, 0))) return vm.throw(.TypeError, "String.prototype.matchAll called with a non-global RegExp argument", .{});
    if (try delegate(vm, this, args, sym)) |v| return v;
    const s = try this_(vm, this);
    const r = try regexp.create(vm, if (arg(args, 0).isUndef()) vm.empty else try vm.text(args[0]), if (kind == 1) try vm.single('g') else vm.empty, vm.proto.regexp);
    return vm.call(try vm.get(Value.obj(r), Value.sym(sym)), Value.obj(r), &.{Value.str(s)});
}

pub fn install(vm: *Vm) Error!void {
    const p = vm.proto.string;
    p.class = .string;
    p.d.boxed.v = Value.str(vm.empty);
    const c = try b.constructor(vm, "String", newString, 1, p);
    try b.methods(vm, c, &.{ .{ "fromCharCode", fromCharCode, 1 }, .{ "fromCodePoint", fromCodePoint, 1 }, .{ "raw", raw, 1 } });
    try b.family(vm, p, charAt, enum { charAt, charCodeAt, codePointAt, at }, 1);
    try b.family(vm, p, search, Search, 1);
    try b.family(vm, p, cut, enum { slice, substring, substr }, 2);
    try b.family(vm, p, trim, enum { trim, trimStart, trimEnd }, 0);
    // The old names are the same functions.
    for ([_][2][]const u8{ .{ "trimLeft", "trimStart" }, .{ "trimRight", "trimEnd" } }) |n| try object.add(vm, p, try vm.key(n[0]), try object.get(vm, p, try vm.key(n[1]), Value.obj(p)), val.PropFlags.hidden);
    try b.family(vm, p, pad, enum { padStart, padEnd }, 1);
    try b.family(vm, p, case, enum { toLowerCase, toUpperCase, toLocaleLowerCase, toLocaleUpperCase }, 0);
    try b.family(vm, p, replace, enum { replace, replaceAll }, 2);
    try b.family(vm, p, match, enum { match, matchAll, search }, 1);
    try b.family(vm, p, localeWell, enum { isWellFormed, toWellFormed }, 0);
    try b.methods(vm, p, &.{
        .{ "toString", toString, 0 },   .{ "valueOf", toString, 0 },      .{ "repeat", repeat, 1 },
        .{ "normalize", normalize, 0 }, .{ "localeCompare", compare, 1 }, .{ "split", split, 2 },
        .{ "concat", concat, 1 },
    });
    try object.set(vm, p, Value.sym(vm.sym.iterator), Value.obj(try vm.native("[Symbol.iterator]", iterator, 0)), val.PropFlags.hidden);
}

fn loweredInto(to: []u8, text: []const u8) []u8 {
    for (to[0..text.len], text) |*c, x| c.* = std.ascii.toLower(x);
    return to[0..text.len];
}
