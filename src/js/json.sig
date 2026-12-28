//! JSON.
const std = @import("std");
const val = @import("value.sig");
const strings = @import("strings.sig");
const object = @import("object.sig");
const b = @import("builtins.sig");
const vm_mod = @import("vm.sig");
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const Value = val.Value;
const Object = val.Object;
const arg = b.arg;

const Reader = struct {
    vm: *Vm,
    c: val.Chars,
    i: usize = 0,

    fn bad(r: *Reader) Error {
        if (r.i >= r.c.len()) return r.vm.throw(.SyntaxError, "Unexpected end of JSON input", .{});
        var t: [4]u8 = undefined;
        var line: usize = 1;
        var col: usize = 1;
        for (0..r.i) |k| {
            col += 1;
            if (r.c.at(k) == '\n') {
                line += 1;
                col = 1;
            }
        }
        return r.vm.throw(.SyntaxError, "Unexpected token '{s}' in JSON at position {d} (line {d} column {d})", .{ strings.toUtf8(r.c.sub(r.i, r.i + 1), &t), r.i, line, col });
    }
    fn space(r: *Reader) void {
        while (r.i < r.c.len()) : (r.i += 1) switch (r.c.at(r.i)) {
            ' ', '\n', '\r', '\t' => {},
            else => return,
        };
    }
    fn word(r: *Reader, w: []const u8, v: Value) Error!Value {
        for (w) |u| {
            if (r.i >= r.c.len() or r.c.at(r.i) != u) return r.bad();
            r.i += 1;
        }
        return v;
    }
    fn value(r: *Reader) Error!Value {
        const vm = r.vm;
        r.space();
        if (r.i >= r.c.len()) return r.bad();
        switch (r.c.at(r.i)) {
            '{' => {
                try vm.deep();
                const o = try vm.newObject();
                r.i += 1;
                r.space();
                if (r.i < r.c.len() and r.c.at(r.i) == '}') {
                    r.i += 1;
                    return Value.obj(o);
                }
                while (true) {
                    r.space();
                    if (r.i >= r.c.len() or r.c.at(r.i) != '"') return r.bad();
                    const k = try strings.key(vm, try r.string());
                    r.space();
                    if (r.i >= r.c.len() or r.c.at(r.i) != ':') return r.bad();
                    r.i += 1;
                    try object.set(vm, o, k, try r.value(), .{});
                    r.space();
                    if (r.i >= r.c.len()) return r.bad();
                    const u = r.c.at(r.i);
                    if (u != ',' and u != '}') return r.bad();
                    r.i += 1;
                    if (u == '}') return Value.obj(o);
                }
            },
            '[' => {
                try vm.deep();
                const a = try vm.newArray(0);
                r.i += 1;
                r.space();
                if (r.i < r.c.len() and r.c.at(r.i) == ']') {
                    r.i += 1;
                    return Value.obj(a);
                }
                while (true) {
                    try object.append(vm, a, try r.value());
                    r.space();
                    if (r.i >= r.c.len()) return r.bad();
                    const u = r.c.at(r.i);
                    if (u != ',' and u != ']') return r.bad();
                    r.i += 1;
                    if (u == ']') return Value.obj(a);
                }
            },
            '"' => return Value.str(try r.string()),
            't' => return r.word("true", Value.yes),
            'f' => return r.word("false", Value.no),
            'n' => return r.word("null", Value.nil),
            '-', '0'...'9' => {
                const from = r.i;
                if (r.c.at(r.i) == '-') r.i += 1;
                const first = r.i;
                try r.digits();
                if (r.c.at(first) == '0' and r.i > first + 1) {
                    r.i = first + 1;
                    return r.bad();
                }
                if (r.i < r.c.len() and r.c.at(r.i) == '.') {
                    r.i += 1;
                    try r.digits();
                }
                if (r.i < r.c.len() and r.c.at(r.i) | 32 == 'e') {
                    r.i += 1;
                    if (r.i < r.c.len() and (r.c.at(r.i) == '+' or r.c.at(r.i) == '-')) r.i += 1;
                    try r.digits();
                }
                return Value.num(strings.toNumber(r.c.sub(from, r.i)));
            },
            else => return r.bad(),
        }
    }
    fn digits(r: *Reader) Error!void {
        const from = r.i;
        while (r.i < r.c.len() and r.c.at(r.i) >= '0' and r.c.at(r.i) <= '9') r.i += 1;
        if (r.i == from) return r.bad();
    }
    fn string(r: *Reader) Error!*val.String {
        r.i += 1;
        const from = r.i;
        while (r.i < r.c.len() and r.c.at(r.i) != '"' and r.c.at(r.i) != '\\' and r.c.at(r.i) >= 32) r.i += 1;
        if (r.i < r.c.len() and r.c.at(r.i) == '"') {
            const s = r.c.sub(from, r.i);
            r.i += 1;
            return if (s.len() < 24) strings.internChars(r.vm, s, null) else strings.make(r.vm, s);
        }
        var o = strings.Builder{ .vm = r.vm };
        try o.chars(r.c.sub(from, r.i));
        while (true) {
            if (r.i >= r.c.len()) return r.vm.throw(.SyntaxError, "Unterminated string in JSON at position {d}", .{r.i});
            const u = r.c.at(r.i);
            if (u < 32) return r.vm.throw(.SyntaxError, "Bad control character in string literal in JSON at position {d}", .{r.i});
            r.i += 1;
            if (u == '"') return o.done();
            if (u != '\\') {
                try o.unit(u);
                continue;
            }
            if (r.i >= r.c.len()) return r.bad();
            const e = r.c.at(r.i);
            r.i += 1;
            switch (e) {
                '"', '\\', '/' => try o.unit(e),
                'b' => try o.unit(8),
                'f' => try o.unit(12),
                'n' => try o.unit(10),
                'r' => try o.unit(13),
                't' => try o.unit(9),
                'u' => {
                    var x: u16 = 0;
                    for (0..4) |_| {
                        if (r.i >= r.c.len()) return r.bad();
                        const h = r.c.at(r.i);
                        x = (x << 4) | (std.fmt.charToDigit(if (h < 128) @intCast(h) else 0, 16) catch return r.bad());
                        r.i += 1;
                    }
                    try o.unit(x);
                },
                else => {
                    r.i -= 1;
                    return r.vm.throw(.SyntaxError, "Bad escaped character in JSON at position {d}", .{r.i});
                },
            }
        }
    }
};
pub fn parse(vm: *Vm, s: *val.String) Error!Value {
    var r = Reader{ .vm = vm, .c = (try strings.flat(vm, s)).chars() };
    const v = try r.value();
    r.space();
    if (r.i < r.c.len()) return r.bad();
    return v;
}
fn parseText(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const v = try parse(vm, try vm.text(arg(args, 0)));
    if (!arg(args, 1).isCallable()) return v;
    const root = try vm.newObject();
    try object.set(vm, root, Value.str(vm.empty), v, .{});
    return revive(vm, root, Value.str(vm.empty), args[1]);
}
fn revive(vm: *Vm, holder: *Object, k: Value, f: Value) Error!Value {
    try vm.deep();
    const v = try object.get(vm, holder, k, Value.obj(holder));
    if (v.object()) |o| {
        if (try b.isArrayDeep(vm, o)) {
            for (0..try vm.lengthOf(o)) |i| try reviveIn(vm, o, try vm.indexKey(i), f);
        } else {
            const names = try object.keys(vm, o, .{ .only_enumerable = true });
            for (0..names.d.array.used) |i| try reviveIn(vm, o, try strings.keyOf(vm, object.itemsOf(names)[i]), f);
        }
    }
    return vm.call(f, Value.obj(holder), &.{ try object.keyValue(vm, k), v });
}

fn reviveIn(vm: *Vm, o: *Object, k: Value, f: Value) Error!void {
    const x = try revive(vm, o, k, f);
    if (x.isUndef()) {
        _ = try object.delete(vm, o, k, false);
        return;
    }
    // (what may not be changed stays)
    object.defineOwn(vm, o, k, .{ .v = x }, false) catch |e| if (e != error.Throw or o.class == .proxy) return e;
}
/// The text of what JSON.rawJSON made.
fn rawOf(vm: *Vm, v: Value) ?Value {
    const o = v.object() orelse return null;
    return if (object.find(o, vm.root(.raw_json).*)) |p| p.v else null;
}
fn rawJson(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const s = try vm.text(arg(args, 0));
    const c = s.chars();
    const edge = c.len() == 0 or (for ([_]u16{ c.at(0), c.at(c.len() - 1) }) |u| {
        if (u == ' ' or u == '\t' or u == '\n' or u == '\r') break true;
    } else false);
    if (edge or (try parse(vm, s)).isObject()) return vm.throw(.SyntaxError, "JSON.rawJSON takes the text of one simple value", .{});
    const o = try vm.bare(null);
    try object.add(vm, o, try vm.key("rawJSON"), Value.str(s), .{ .writable = false, .configurable = false });
    try object.add(vm, o, vm.root(.raw_json).*, Value.str(s), val.PropFlags.frozen);
    o.flags.fixed = true;
    return Value.obj(o);
}
fn isRaw(vm: *Vm, _: Value, args: []const Value) Error!Value {
    return Value.boolean(rawOf(vm, arg(args, 0)) != null);
}

const Writer = struct {
    vm: *Vm,
    o: strings.Builder,
    f: Value,
    only: ?*Object,
    gap: *val.String,
    stack: *Object,

    fn line(w: *Writer) Error!void {
        if (w.gap.len == 0) return;
        try w.o.unit('\n');
        for (0..w.stack.d.array.used) |_| try w.o.str(w.gap);
    }
    /// False: nothing was written, the value has no JSON.
    fn value(w: *Writer, holder: ?*Object, k: Value, v0: Value) Error!bool {
        const vm = w.vm;
        var v = v0;
        if (v.isObject() or v.isBig()) {
            const t = try vm.get(v, Value.str(vm.a.toJSON));
            if (t.isCallable()) v = try vm.call(t, v, &.{try object.keyValue(vm, k)});
        }
        if (w.f.isCallable()) {
            const h = holder orelse blk: {
                const h = try vm.newObject();
                try object.set(vm, h, k, v, .{});
                break :blk h;
            };
            v = try vm.call(w.f, Value.obj(h), &.{ try object.keyValue(vm, k), v });
        }
        if (v.object()) |o| switch (o.class) {
            .number => v = Value.num(try vm.toNumber(v)),
            .string => v = Value.str(try vm.toString(v)),
            .boolean, .bigint => v = o.d.boxed.v,
            else => {},
        };
        if (rawOf(vm, v)) |t| {
            try w.o.str(t.asStr());
            return true;
        }
        if (v.isString()) {
            try quote(&w.o, (try vm.text(v)).chars());
            return true;
        }
        if (v.isNumber()) {
            if (std.math.isFinite(v.asNum())) try w.o.str(try vm.toString(v)) else try w.o.ascii("null");
            return true;
        }
        if (v.isNil() or v.isBool()) {
            try w.o.str(try vm.toString(v));
            return true;
        }
        if (v.isBig()) return vm.throw(.TypeError, "Do not know how to serialize a BigInt", .{});
        const o = v.object() orelse return false;
        if (o.flags.callable) return false;
        try vm.deep();
        for (object.itemsOf(w.stack)) |x| if (x.eql(v)) return vm.throw(.TypeError, "Converting circular structure to JSON", .{});
        try object.append(vm, w.stack, v);
        const is_array = try b.isArrayDeep(vm, o);
        try w.o.unit(if (is_array) '[' else '{');
        var any = false;
        if (is_array) {
            for (0..try vm.lengthOf(o)) |i| {
                if (any) try w.o.unit(',');
                any = true;
                try w.line();
                if (!try w.value(o, try vm.indexKey(i), try vm.getIndex(o, i))) try w.o.ascii("null");
            }
        } else {
            const names = w.only orelse try object.keys(vm, o, .{ .only_enumerable = true });
            for (0..names.d.array.used) |i| {
                const n = object.itemsOf(names)[i];
                const q = try strings.keyOf(vm, n);
                const x = try object.get(vm, o, q, v);
                if (w.only != null and x.isUndef()) continue;
                const back = w.o.n;
                if (any) try w.o.unit(',');
                try w.line();
                try quote(&w.o, (try vm.text(n)).chars());
                try w.o.unit(':');
                if (w.gap.len > 0) try w.o.unit(' ');
                if (try w.value(o, q, x)) any = true else w.o.n = back;
            }
        }
        try object.setLength(vm, w.stack, w.stack.d.array.used - 1);
        if (any) try w.line();
        try w.o.unit(if (is_array) ']' else '}');
        return true;
    }
};
pub fn quote(o: *strings.Builder, c: val.Chars) Error!void {
    try o.unit('"');
    var from: usize = 0;
    var i: usize = 0;
    while (i < c.len()) : (i += 1) {
        const u = c.at(i);
        const lone = u & 0xF800 == 0xD800 and (u & 0x400 != 0 or c.point(i).n == 1);
        if (u >= 32 and u != '"' and u != '\\' and !lone) {
            if (u & 0xFC00 == 0xD800) i += 1;
            continue;
        }
        try o.chars(c.sub(from, i));
        from = i + 1;
        switch (u) {
            '"' => try o.ascii("\\\""),
            '\\' => try o.ascii("\\\\"),
            8 => try o.ascii("\\b"),
            12 => try o.ascii("\\f"),
            10 => try o.ascii("\\n"),
            13 => try o.ascii("\\r"),
            9 => try o.ascii("\\t"),
            else => {
                var t: [6]u8 = undefined;
                try o.ascii(std.fmt.bufPrint(&t, "\\u{x:0>4}", .{u}) catch "");
            },
        }
    }
    try o.chars(c.sub(@min(from, c.len()), c.len()));
    try o.unit('"');
}
/// Null: the value has no JSON.
pub fn write(vm: *Vm, v: Value, f: Value, space: Value) Error!?*val.String {
    var w = Writer{ .vm = vm, .o = .{ .vm = vm }, .f = f, .only = null, .gap = vm.empty, .stack = try vm.newArray(4) };
    if (f.object()) |list| if (!f.isCallable() and try b.isArrayDeep(vm, list)) {
        const only = try vm.newArray(0);
        next: for (0..try vm.lengthOf(list)) |i| {
            const x = try vm.getIndex(list, i);
            if (!x.isString() and !x.isNumber() and x.as(.string) == null and x.as(.number) == null) continue;
            const s = Value.str(try vm.toString(x));
            for (object.itemsOf(only)) |y| if (object.sameValue(y, s)) continue :next;
            try object.append(vm, only, s);
        }
        w.only = only;
    };
    var sp = space;
    if (sp.as(.number) != null) sp = Value.num(try vm.toNumber(sp));
    if (sp.as(.string) != null) sp = Value.str(try vm.toString(sp));
    if (sp.isNumber()) {
        const n: usize = @intFromFloat(@max(0, @min(10, try vm.toInteger(sp))));
        w.gap = try strings.latin(vm, "          "[0..n]);
    } else if (sp.isString()) {
        const s = try vm.text(sp);
        w.gap = try strings.sub(vm, s, 0, @min(10, s.len));
    }
    if (!try w.value(null, Value.str(vm.empty), v)) return null;
    return try w.o.done();
}
fn stringify(vm: *Vm, _: Value, args: []const Value) Error!Value {
    return if (try write(vm, arg(args, 0), arg(args, 1), arg(args, 2))) |s| Value.str(s) else Value.undef;
}
pub fn install(vm: *Vm) Error!void {
    const o = try vm.newObject();
    try vm.setHidden(vm.global, "JSON", Value.obj(o));
    try b.tag(vm, o, "JSON");
    try b.methods(vm, o, &.{ .{ "parse", parseText, 2 }, .{ "stringify", stringify, 3 }, .{ "rawJSON", rawJson, 1 }, .{ "isRawJSON", isRaw, 1 } });
    const mark = try vm.newSymbol(Value.undef);
    mark.how = 1;
    vm.root(.raw_json).* = Value.sym(mark);
}
