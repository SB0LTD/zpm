//! What form fields hold, and whether it will do.
const std = @import("std");
const js = @import("js");
const dom = @import("dom.sig");
const css = @import("css.sig");
const Node = dom.Node;
const String = js.String;
const Chars = js.value.Chars;

pub const Type = enum { text, search, tel, url, email, password, number, range, checkbox, radio, button, submit, reset, file, color, date, time, @"datetime-local", month, week, hidden, image };
pub fn typeOf(n: *const Node) Type {
    var b: [20]u8 = undefined;
    const s = n.attr("type") orelse return .text;
    if (s.chars().len() > 14) return .text;
    const t = js.strings.toUtf8(s.chars(), &b);
    for (t) |*c| c.* = std.ascii.toLower(c.*);
    return std.meta.stringToEnum(Type, t) orelse .text;
}
/// A field in which text is typed.
pub fn isText(n: *const Node) bool {
    if (n.isEl(.textarea)) return true;
    return n.isEl(.input) and switch (typeOf(n)) {
        .text, .search, .tel, .url, .email, .password, .number => true,
        else => false,
    };
}
pub fn isButton(n: *const Node) bool {
    if (n.isEl(.button)) return true;
    return n.isEl(.input) and switch (typeOf(n)) {
        .button, .submit, .reset => true,
        else => false,
    };
}
pub fn submits(n: *const Node) bool {
    if (n.isEl(.button)) return !(n.attrIs("type", "button") or n.attrIs("type", "reset"));
    return n.isEl(.input) and switch (typeOf(n)) {
        .submit, .image => true,
        else => false,
    };
}
pub fn formOf(n: *const Node) ?*Node {
    if (n.attr("form")) |id| {
        var top: *Node = @constCast(n);
        while (top.parent) |p| top = p;
        var x: ?*Node = top;
        while (x) |y| : (x = y.after(top)) if (y.isEl(.form)) if (y.id) |i| if (i.chars().eql(id.chars())) return y;
    }
    return n.up(.form);
}
pub fn listOf(n: *const Node) ?*Node {
    const id = n.attr("list") orelse return null;
    var top: *Node = @constCast(n);
    while (top.parent) |p| top = p;
    var x: ?*Node = top;
    while (x) |y| : (x = y.after(top)) if (y.isEl(.datalist)) if (y.id) |i| if (i.chars().eql(id.chars())) return y;
    return null;
}

/// The options of a select, in order.
pub const Options = struct {
    top: *Node,
    at: ?*Node,
    pub fn next(o: *Options) ?*Node {
        while (o.at) |n| {
            o.at = n.after(o.top);
            if (n.isEl(.option)) return n;
        }
        return null;
    }
};
pub fn options(n: *Node) Options {
    return .{ .top = n, .at = n.first };
}
/// The option that a select shows.
pub fn chosen(n: *Node) ?*Node {
    var it = options(n);
    var first: ?*Node = null;
    var last: ?*Node = null;
    while (it.next()) |o| {
        if (o.is.selected) last = o;
        if (first == null and !css.isDisabled(o)) first = o;
    }
    if (last != null) return last;
    return if (n.has("multiple") or n.is.dirty_value) null else first;
}

/// The text a field holds; for a select, that of its option.
pub fn value(d: *dom.Doc, n: *Node) js.Error!*String {
    if (n.isEl(.select)) return if (chosen(n)) |o| optionValue(d, o) else d.vm.empty;
    if (n.isEl(.option)) return optionValue(d, n);
    if (n.isEl(.textarea)) return if (n.is.dirty_value) n.data orelse d.vm.empty else d.textOf(n);
    if (n.isEl(.input)) switch (typeOf(n)) {
        .checkbox, .radio => return n.attr("value") orelse js.strings.atom(d.vm, "on"),
        .range => return range(d, n),
        .color => {
            if (n.data) |x| if (x.len == 7) return x;
            return js.strings.atom(d.vm, "#000000");
        },
        else => {},
    };
    if (n.isEl(.input)) return n.data orelse d.vm.empty;
    return n.attr("value") orelse d.vm.empty;
}
fn optionValue(d: *dom.Doc, o: *Node) js.Error!*String {
    if (o.attr("value")) |v| return v;
    const s = try d.textOf(o);
    const v = try d.vm.invoke(js.Value.str(s), "trim", &.{});
    return v.asStr();
}
pub fn num(s: ?*String) ?f64 {
    var b: [64]u8 = undefined;
    const c = (s orelse return null).chars();
    if (c.len() == 0 or c.len() > 60) return null;
    const t = js.strings.toUtf8(c, &b);
    const r = js.strings.decimalPrefix(t) orelse return null;
    return if (r.n == t.len) r.x else null;
}
pub const Limits = struct { min: f64, max: f64, step: f64 };
pub fn limits(n: *const Node) Limits {
    const min = n.attrNum("min") orelse 0;
    return .{ .min = min, .max = @max(min, n.attrNum("max") orelse 100), .step = if (n.attrIs("step", "any")) 0 else n.attrNum("step") orelse 1 };
}
pub fn rangeAt(n: *const Node) f64 {
    const l = limits(n);
    const x = num(n.data) orelse ((l.min + l.max) / 2);
    return snap(l, x);
}
pub fn snap(l: Limits, x0: f64) f64 {
    var x = std.math.clamp(x0, l.min, l.max);
    if (l.step > 0) {
        x = l.min + @round((x - l.min) / l.step) * l.step;
        if (x > l.max + 1e-9) x -= l.step;
        // (0.1 + 0.2 and the like)
        x = @round(x * 1e10) / 1e10;
    }
    return x;
}
fn range(d: *dom.Doc, n: *Node) js.Error!*String {
    return d.vm.toFlat(js.Value.num(rangeAt(n)));
}

/// Characters of a field without making anything.
pub fn held(n: *const Node) ?Chars {
    if (n.isEl(.input)) return if (n.data) |x| x.chars() else null;
    if (n.isEl(.textarea)) {
        const s = if (n.is.dirty_value) n.data else if (n.first) |f| f.data else null;
        return if (s) |x| x.chars() else null;
    }
    if (n.isEl(.select)) {
        const o = chosen(@constCast(n)) orelse return null;
        if (o.attr("value")) |v| return v.chars();
        return if (o.first) |f| if (f.data) |x| x.chars() else null else null;
    }
    return null;
}
pub const Problem = enum { missing, email, url, number, short, long, low, high, step, pattern, custom };
/// Why a field's value will not do.
pub fn problem(n: *const Node) ?Problem {
    if (n.isEl(.button) or css.isDisabled(n)) return null;
    if (n.is.refused) return .custom;
    const t: Type = if (n.isEl(.input)) typeOf(n) else .text;
    switch (t) {
        .button, .submit, .reset, .hidden, .image => return null,
        .checkbox => return if (n.has("required") and !n.is.checked) .missing else null,
        .radio => {
            if (n.is.checked) return null;
            const name = n.attr("name") orelse return null;
            const f = formOf(n);
            var top: *Node = @constCast(n);
            while (top.parent) |p| top = p;
            var need = false;
            var x: ?*Node = top;
            while (x) |y| : (x = y.after(top)) if (y.isEl(.input) and typeOf(y) == .radio and formOf(y) == f) if (y.attr("name")) |m| if (m.chars().eql(name.chars())) {
                if (y.is.checked) return null;
                need = need or y.has("required");
            };
            return if (need) .missing else null;
        },
        else => {},
    }
    if (n.isEl(.input) and n.has("readonly")) return null;
    const c = held(n) orelse return if (n.has("required")) .missing else null;
    if (c.len() == 0) return if (n.has("required")) .missing else null;
    if (n.isEl(.select)) return null;
    if (n.is.dirty_value) {
        if (n.attrNum("minlength")) |m| if (@as(f64, @floatFromInt(c.len())) < m) return .short;
        if (n.attrNum("maxlength")) |m| if (m >= 0 and @as(f64, @floatFromInt(c.len())) > m) return .long;
    }
    if (n.is.mismatch) return .pattern;
    var b: [600]u8 = undefined;
    if (c.len() > 200) return null;
    const s = js.strings.toUtf8(c, &b);
    switch (t) {
        .email => {
            const at = std.mem.indexOfScalar(u8, s, '@') orelse return .email;
            if (at == 0 or at + 1 == s.len or std.mem.indexOfAny(u8, s, " ,;()<>") != null) return .email;
            const host = s[at + 1 ..];
            if (std.mem.indexOfScalar(u8, host, '@') != null or host[0] == '.' or host[0] == '-' or host[host.len - 1] == '.' or std.mem.indexOf(u8, host, "..") != null) return .email;
        },
        .url => {
            const k = std.mem.indexOfScalar(u8, s, ':') orelse return .url;
            if (k == 0 or !std.ascii.isAlphabetic(s[0]) or k + 1 == s.len) return .url;
        },
        .number => {
            const r = js.strings.decimalPrefix(s) orelse return .number;
            if (r.n != s.len) return .number;
            if (n.attrNum("min")) |m| if (r.x < m) return .low;
            if (n.attrNum("max")) |m| if (r.x > m) return .high;
            if (!n.attrIs("step", "any")) {
                const step = n.attrNum("step") orelse 1;
                const q = (r.x - (n.attrNum("min") orelse 0)) / step;
                if (step > 0 and @abs(q - @round(q)) > 1e-6) return .step;
            }
        },
        .date, .time, .month, .week, .@"datetime-local" => {
            // (written so that their order is that of their letters)
            var q: [40]u8 = undefined;
            if (n.attrText("min", &q)) |m| if (std.mem.order(u8, s, m) == .lt) return .low;
            if (n.attrText("max", &q)) |m| if (std.mem.order(u8, s, m) == .gt) return .high;
        },
        else => {},
    }
    return null;
}
/// What a page says of it.
pub fn message(n: *const Node, p: Problem, buf: []u8) []const u8 {
    return switch (p) {
        .missing => if (n.isEl(.select)) "Please select an item in the list." else if (n.isEl(.input) and typeOf(n) == .checkbox) "Please check this box if you want to proceed." else if (n.isEl(.input) and typeOf(n) == .radio) "Please select one of these options." else "Please fill out this field.",
        .email => "Please enter an email address.",
        .url => "Please enter a URL.",
        .number => "Please enter a number.",
        .short => std.fmt.bufPrint(buf, "Please lengthen this text to {d} characters or more.", .{n.attrNum("minlength") orelse 0}) catch "This is too short.",
        .long => std.fmt.bufPrint(buf, "Please shorten this text to {d} characters or less.", .{n.attrNum("maxlength") orelse 0}) catch "This is too long.",
        .low => std.fmt.bufPrint(buf, "Value must be greater than or equal to {d}.", .{n.attrNum("min") orelse 0}) catch "This is too low.",
        .high => std.fmt.bufPrint(buf, "Value must be less than or equal to {d}.", .{n.attrNum("max") orelse 0}) catch "This is too high.",
        .step => "Please enter a valid value.",
        .pattern => "Please match the requested format.",
        .custom => "",
    };
}
