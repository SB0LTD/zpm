//! A row is one JSON object, as text. Every reader makes such rows and
//! everything after works on them, so a value looks the same whatever file
//! it came from.
const std = @import("std");
const json = @import("json_pull");
const know = @import("studio_knowledge");

pub const Value = know.json_value.Value;
pub const Arena = know.json_value.Arena;
pub const valid = know.json_value.valid;

pub const Type = enum(u8) {
    /// Only nulls so far.
    empty,
    boolean,
    integer,
    float,
    text,
    /// A date or a time, written as text.
    date,
    list,
    object,
    bytes,
    /// More than one of the above.
    mixed,

    pub fn label(t: Type) []const u8 {
        return switch (t) {
            .empty => "Empty",
            .boolean => "Yes or no",
            .integer => "Whole number",
            .float => "Number",
            .text => "Text",
            .date => "Date",
            .list => "List",
            .object => "Structure",
            .bytes => "Picture or data",
            .mixed => "Mixed",
        };
    }
    /// The type of a column that holds both.
    pub fn join(a: Type, b: Type) Type {
        if (a == b or b == .empty) return a;
        if (a == .empty) return b;
        if ((a == .integer and b == .float) or (a == .float and b == .integer)) return .float;
        if ((a == .text and b == .date) or (a == .date and b == .text)) return .text;
        return .mixed;
    }
};

pub fn typeOf(v: Value) Type {
    return switch (v.kind()) {
        .missing, .null_ => .empty,
        .boolean => .boolean,
        .number => if (std.mem.findAny(u8, v.raw, ".eE") == null) .integer else .float,
        .list => .list,
        .object => if (v.get("bytes").kind() == .string and std.mem.startsWith(u8, v.get("bytes").escaped().?, "data:")) .bytes else .object,
        .string => blk: {
            const s = v.escaped().?;
            if (std.mem.startsWith(u8, s, "data:") and std.mem.find(u8, s[0..@min(s.len, 60)], ";base64,") != null) break :blk .bytes;
            if (s.len >= 10 and s.len <= 32 and @import("when.sig").parse(s) != null) break :blk .date;
            break :blk .text;
        },
    };
}

/// The value under `name`, however the key is written; missing if not there.
pub fn get(row: []const u8, name: []const u8) Value {
    var it = (Value{ .raw = row }).members();
    while (it.next()) |m| if (keyIs(m.key, name)) return m.value;
    return .{};
}

pub fn keyIs(escaped: []const u8, name: []const u8) bool {
    if (std.mem.findScalar(u8, escaped, '\\') == null) return std.mem.eql(u8, escaped, name);
    var b: [512]u8 = undefined;
    if (escaped.len > b.len) return false;
    return std.mem.eql(u8, json.unescape(escaped, &b) orelse return false, name);
}

/// Text of a value for a prompt or a table cell: strings as they are,
/// everything else as JSON, null as nothing.
pub fn plain(v: Value, arena: *Arena) error{TextFull}![]const u8 {
    return switch (v.kind()) {
        .missing, .null_ => "",
        .string => arena.string(v),
        else => v.raw,
    };
}

/// A number JSON takes; what is none (not finite) becomes null.
pub fn float(out: []u8, x: anytype) []const u8 {
    if (!std.math.isFinite(x)) return "null";
    const a = @abs(x);
    if (a != 0 and (a >= 1e17 or a < 1e-6)) return std.fmt.bufPrint(out, "{e}", .{x}) catch unreachable;
    const s = std.fmt.bufPrint(out, "{d}", .{x}) catch unreachable;
    // Keep it a fraction: 3 would read back as a whole number.
    if (std.mem.findScalar(u8, s, '.') != null) return s;
    @memcpy(out[s.len..][0..2], ".0");
    return out[0 .. s.len + 2];
}

pub fn uuid(out: []u8, b: [16]u8) []const u8 {
    const h = std.fmt.bytesToHex(b, .lower);
    return std.fmt.bufPrint(out, "{s}-{s}-{s}-{s}-{s}", .{ h[0..8], h[8..12], h[12..16], h[16..20], h[20..32] }) catch unreachable;
}

pub fn mimeOf(b: []const u8) []const u8 {
    const starts = std.mem.startsWith;
    if (starts(u8, b, "\x89PNG")) return "image/png";
    if (starts(u8, b, "\xFF\xD8\xFF")) return "image/jpeg";
    if (starts(u8, b, "GIF8")) return "image/gif";
    if (b.len >= 12 and starts(u8, b, "RIFF")) {
        if (std.mem.eql(u8, b[8..12], "WEBP")) return "image/webp";
        if (std.mem.eql(u8, b[8..12], "WAVE")) return "audio/wav";
    }
    if (starts(u8, b, "fLaC")) return "audio/flac";
    if (starts(u8, b, "ID3") or starts(u8, b, "\xFF\xFB")) return "audio/mpeg";
    if (starts(u8, b, "OggS")) return "audio/ogg";
    if (starts(u8, b, "BM")) return "image/bmp";
    return "application/octet-stream";
}

/// Add to the value being written, without a separator.
pub fn append(w: *json.Writer, s: []const u8) void {
    if (s.len > w.buf.len - w.len) {
        w.overflow = true;
        return;
    }
    @memcpy(w.buf[w.len..][0..s.len], s);
    w.len += s.len;
}

pub fn dataUrl(w: *json.Writer, mime: []const u8, b: []const u8) void {
    w.raw("\"data:");
    append(w, mime);
    append(w, ";base64,");
    const e = std.base64.standard.Encoder;
    const n = e.calcSize(b.len);
    if (n > w.buf.len - w.len) {
        w.overflow = true;
        return;
    }
    _ = e.encode(w.buf[w.len..][0..n], b);
    w.len += n;
    append(w, "\"");
}

/// A string whose bad bytes become U+FFFD.
pub fn lossy(w: *json.Writer, s: []const u8) void {
    w.raw("\"");
    var i: usize = 0;
    var one: [64]u8 = undefined;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 0;
        const good = n > 0 and i + n <= s.len and std.unicode.utf8ValidateSlice(s[i..][0..n]);
        var in = json.Writer.init(&one);
        in.string(if (good) s[i..][0..n] else "\u{FFFD}");
        append(w, in.bytes()[1 .. in.len - 1]);
        i += if (good) n else 1;
    }
    append(w, "\"");
}

/// The fields of `row` without some columns, into an object that is open.
pub fn writeWithout(w: *json.Writer, row: []const u8, dropped: []const []const u8) void {
    var it = (Value{ .raw = row }).members();
    while (it.next()) |m| {
        const off = for (dropped) |d| {
            if (keyIs(m.key, d)) break true;
        } else false;
        if (!off) rawField(w, m.key, m.value.raw);
    }
}

/// `escaped`: the key as it stands in JSON.
pub fn rawField(w: *json.Writer, escaped: []const u8, value: []const u8) void {
    w.raw("\"");
    append(w, escaped);
    append(w, "\":");
    append(w, value);
}

/// Takes the white space outside of strings out of a JSON value, in place, so
/// that it has no line breaks: a row and an answer are one line in their files.
pub fn pack(buf: []u8) []u8 {
    var n: usize = 0;
    var i: usize = 0;
    var inside = false;
    while (i < buf.len) : (i += 1) {
        const c = buf[i];
        if (!inside and (c == ' ' or c == '\t' or c == '\r' or c == '\n')) continue;
        buf[n] = c;
        n += 1;
        if (c == '"') inside = !inside else if (inside and c == '\\' and i + 1 < buf.len) {
            i += 1;
            buf[n] = buf[i];
            n += 1;
        }
    }
    return buf[0..n];
}

/// About how many tokens: 4 bytes each for Latin text.
pub fn guessTokens(bytes: usize) u64 {
    return (bytes + 3) / 4;
}

/// A slice cut at a whole character.
pub fn cut(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var n = max;
    while (n > 0 and s[n] & 0xC0 == 0x80) n -= 1;
    return s[0..n];
}

test "rows: types, numbers, keys and odd text" {
    const t = std.testing;
    var b: [420]u8 = undefined;
    try t.expectEqualStrings("3.0", float(&b, @as(f64, 3)));
    try t.expectEqualStrings("0.1", float(&b, @as(f32, 0.1)));
    try t.expectEqualStrings("1e300", float(&b, @as(f64, 1e300)));
    try t.expectEqualStrings("null", float(&b, std.math.nan(f64)));
    const row = "{\"a b\":1,\"c\\n\":\"2024-01-02\",\"d\":[1],\"e\":1.5}";
    try t.expectEqual(Type.integer, typeOf(get(row, "a b")));
    try t.expectEqual(Type.date, typeOf(get(row, "c\n")));
    try t.expectEqual(Type.empty, typeOf(get(row, "none")));
    try t.expectEqual(Type.float, Type.integer.join(.float));
    try t.expectEqual(Type.mixed, Type.integer.join(.text));
    var w = json.Writer.init(&b);
    w.beginObject();
    w.key("x");
    lossy(&w, "a\xFFb\"");
    writeWithout(&w, row, &.{ "c\n", "d" });
    w.endObject();
    try t.expectEqualStrings("{\"x\":\"a\u{FFFD}b\\\"\",\"a b\":1,\"e\":1.5}", w.bytes());
    try t.expect(valid(w.bytes()));
    var loose = "{\r\n\t\"a b\" : \" x \\\" y\\\\\" ,\n  \"c\": [ 1, { } , true ]\n}\n".*;
    try t.expectEqualStrings("{\"a b\":\" x \\\" y\\\\\",\"c\":[1,{},true]}", pack(&loose));
}
