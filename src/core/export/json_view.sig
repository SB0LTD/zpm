//! Reads values out of a small JSON text (config files) without building a
//! tree: every lookup walks the text.
const std = @import("std");
const pull = @import("json_pull");
const storage = @import("storage.sig");

pub const Value = struct {
    /// The value's own source text; strings keep their quotes.
    raw: []const u8,

    /// The first value in a file, or null when the text is not whole JSON.
    pub fn parse(text: []const u8) ?Value {
        const start: usize = if (std.mem.startsWith(u8, text, "\xEF\xBB\xBF")) 3 else 0;
        var r = pull.Reader.init(text[start..]);
        const first = r.next();
        const raw = r.raw(first) orelse return null;
        return .{ .raw = raw };
    }
    pub fn get(v: Value, key: []const u8) ?Value {
        if (v.raw.len == 0 or v.raw[0] != '{') return null;
        var r = pull.Reader.init(v.raw);
        _ = r.next();
        const t = r.findKey(key) orelse return null;
        const out = Value{ .raw = r.raw(t) orelse return null };
        return if (out.isNull()) null else out;
    }
    pub fn has(v: Value, key: []const u8) bool {
        return v.get(key) != null;
    }
    pub fn isNull(v: Value) bool {
        return std.mem.eql(u8, v.raw, "null");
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
    pub fn boolean(v: Value) ?bool {
        if (std.mem.eql(u8, v.raw, "true")) return true;
        if (std.mem.eql(u8, v.raw, "false")) return false;
        return null;
    }
    pub fn int(v: Value) ?i64 {
        if (v.raw.len == 0 or v.raw[0] == '"') return null;
        return std.fmt.parseInt(i64, v.raw, 10) catch {
            const d = v.float() orelse return null;
            if (d != @trunc(d) or @abs(d) > 9e15) return null;
            return @intFromFloat(d);
        };
    }
    pub fn float(v: Value) ?f64 {
        if (v.raw.len == 0 or !(v.raw[0] == '-' or std.ascii.isDigit(v.raw[0]))) return null;
        return std.fmt.parseFloat(f64, v.raw) catch null;
    }
    /// The text between the quotes, escapes left in; for comparing plain words.
    pub fn word(v: Value) ?[]const u8 {
        return if (v.isString()) v.raw[1 .. v.raw.len - 1] else null;
    }
    pub fn is(v: Value, plain: []const u8) bool {
        return std.mem.eql(u8, v.word() orelse return false, plain);
    }
    /// The decoded string, kept in `space`.
    pub fn str(v: Value, space: *storage.Storage) error{ WorkspaceFull, BadJson }![]const u8 {
        const w = v.word() orelse return error.BadJson;
        const out = try space.take(u8, w.len);
        return pull.unescape(w, out) orelse error.BadJson;
    }
    pub fn items(v: Value) Items {
        var it = Items{ .r = pull.Reader.init(v.raw), .open = v.isArray() };
        if (it.open) _ = it.r.next();
        return it;
    }
    pub fn count(v: Value) usize {
        var it = v.items();
        var n: usize = 0;
        while (it.next()) |_| n += 1;
        return n;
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
        if (t.kind == .end_array) {
            it.open = false;
            return null;
        }
        return .{ .raw = it.r.raw(t) orelse {
            it.open = false;
            return null;
        } };
    }
};

pub const Members = struct {
    r: pull.Reader,
    open: bool,
    pub const Member = struct { key: []const u8, value: Value };
    /// `key` still has its escapes.
    pub fn next(it: *Members) ?Member {
        if (!it.open) return null;
        const k = it.r.next();
        if (k.kind != .string) {
            it.open = false;
            return null;
        }
        const t = it.r.next();
        const raw = it.r.raw(t) orelse {
            it.open = false;
            return null;
        };
        return .{ .key = it.r.src[k.start..k.end], .value = .{ .raw = raw } };
    }
};

test "json_view: lookups, numbers, strings, broken text" {
    const v = Value.parse("\xEF\xBB\xBF {\"a\": {\"b\": [1, 2.5, \"x\\u00e9\"]}, \"n\": null, \"t\": true, \"big\": 1e6}").?;
    try std.testing.expectEqual(@as(?i64, 1000000), v.get("big").?.int());
    try std.testing.expect(v.get("n") == null and v.get("zz") == null);
    try std.testing.expectEqual(@as(?bool, true), v.get("t").?.boolean());
    var it = v.get("a").?.get("b").?.items();
    try std.testing.expectEqual(@as(?i64, 1), it.next().?.int());
    const half = it.next().?;
    try std.testing.expect(half.int() == null and half.float().? == 2.5);
    var bytes: [32]u8 = undefined;
    var s = storage.Storage.init(&bytes);
    try std.testing.expectEqualStrings("x\u{e9}", try it.next().?.str(&s));
    try std.testing.expect(it.next() == null);
    try std.testing.expect(Value.parse("{\"a\": [1, ") == null);
}
