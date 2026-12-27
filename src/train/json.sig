//! Looks values up in a JSON text without building a tree.
const std = @import("std");
const pull = @import("json_pull");

pub const Value = struct {
    /// The value's own source text; empty when there is none.
    raw: []const u8 = "",

    /// Empty when `all` is not one whole value.
    pub fn parse(all: []const u8) Value {
        var r = pull.Reader.init(if (std.mem.startsWith(u8, all, "\xEF\xBB\xBF")) all[3..] else all);
        return .{ .raw = r.raw(r.next()) orelse return .{} };
    }
    /// A member of an object; empty when it is missing or null.
    pub fn get(v: Value, key: []const u8) Value {
        if (!v.isObject()) return .{};
        var r = pull.Reader.init(v.raw);
        _ = r.next();
        const out = r.raw(r.findKey(key) orelse return .{}) orelse return .{};
        return if (std.mem.eql(u8, out, "null")) .{} else .{ .raw = out };
    }
    pub fn there(v: Value) bool {
        return v.raw.len > 0;
    }
    pub fn isObject(v: Value) bool {
        return v.raw.len > 0 and v.raw[0] == '{';
    }
    pub fn isArray(v: Value) bool {
        return v.raw.len > 0 and v.raw[0] == '[';
    }
    pub fn isString(v: Value) bool {
        return v.raw.len > 1 and v.raw[0] == '"';
    }
    pub fn yes(v: Value, usual: bool) bool {
        return if (std.mem.eql(u8, v.raw, "true")) true else if (std.mem.eql(u8, v.raw, "false")) false else usual;
    }
    pub fn float(v: Value) ?f64 {
        if (v.raw.len == 0 or !(v.raw[0] == '-' or std.ascii.isDigit(v.raw[0]))) return null;
        const x = std.fmt.parseFloat(f64, v.raw) catch return null;
        return if (std.math.isFinite(x)) x else null;
    }
    pub fn int(v: Value) ?i64 {
        const x = v.float() orelse return null;
        return if (x != @trunc(x) or @abs(x) > 9e15) null else @intFromFloat(x);
    }
    /// The text between the quotes, escapes left in: for plain words.
    pub fn word(v: Value) []const u8 {
        return if (v.isString()) v.raw[1 .. v.raw.len - 1] else "";
    }
    pub fn is(v: Value, plain: []const u8) bool {
        return v.isString() and std.mem.eql(u8, v.word(), plain);
    }
    /// The text itself, in `out` when it has escapes.
    pub fn text(v: Value, out: []u8) error{ BadJson, TextTooLong }![]const u8 {
        if (!v.isString()) return error.BadJson;
        const w = v.word();
        if (std.mem.indexOfScalar(u8, w, '\\') == null) return w;
        if (out.len < w.len) return error.TextTooLong;
        return pull.unescape(w, out) orelse error.BadJson;
    }
    pub fn items(v: Value) Items {
        var it = Items{ .r = pull.Reader.init(v.raw), .open = v.isArray() };
        if (it.open) _ = it.r.next();
        return it;
    }
    pub fn members(v: Value) Members {
        var it = Members{ .r = pull.Reader.init(v.raw), .open = v.isObject() };
        if (it.open) _ = it.r.next();
        return it;
    }
};
pub const Items = struct {
    r: pull.Reader,
    open: bool,
    pub fn next(it: *Items) ?Value {
        if (!it.open) return null;
        const t = it.r.next();
        if (t.kind != .end_array) if (it.r.raw(t)) |raw| return .{ .raw = raw };
        it.open = false;
        return null;
    }
};
pub const Members = struct {
    r: pull.Reader,
    open: bool,
    /// The key as a value: its text may have escapes.
    pub const Member = struct { key: Value, value: Value };
    pub fn next(it: *Members) ?Member {
        if (!it.open) return null;
        const k = it.r.next();
        if (k.kind == .string) if (it.r.raw(it.r.next())) |raw| return .{ .key = .{ .raw = it.r.src[k.start - 1 .. k.end + 1] }, .value = .{ .raw = raw } };
        it.open = false;
        return null;
    }
};

test "json: what is there, what is not" {
    const v = Value.parse("{\"a\":{\"b\":[1,2.5,\"x\\n\"]},\"n\":null,\"t\":true}");
    var b: [8]u8 = undefined;
    try std.testing.expect(!v.get("n").there() and v.get("t").yes(false) and !v.get("z").get("y").there());
    var it = v.get("a").get("b").items();
    try std.testing.expectEqual(1, it.next().?.int());
    try std.testing.expectEqual(null, it.next().?.int());
    try std.testing.expectEqualStrings("x\n", try it.next().?.text(&b));
    try std.testing.expect(it.next() == null);
    var m = v.members();
    try std.testing.expect(m.next().?.key.is("a"));
    try std.testing.expect(!Value.parse("{\"a\":").there());
}
