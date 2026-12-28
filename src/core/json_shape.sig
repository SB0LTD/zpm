//! JSON objects to and from plain structs, without an allocator.
//!
//! The shape is the struct: fields are looked up by name, unknown members are
//! passed over, and what is missing keeps its default. A member of the wrong
//! kind is an error, never a guess. Fields may be
//!
//!     []const u8      a string; its text goes to the caller's room
//!     bool, integers, floats, enums (by name), optionals of these
//!     List(T, n)      an array of at most n; one more is an error
//!     Raw             any value, kept as JSON
//!     a struct        an object
//!
//! `write` leaves out what equals the default, so a line stays short.
//! Layer 0: pure computation.
const std = @import("std");
const json = @import("json_pull");

pub const Error = error{ BadJson, WrongKind, TooMany, RoomFull };

pub fn List(comptime T: type, comptime max: usize) type {
    return struct {
        pub const Item = T;
        items: [max]T = undefined,
        n: usize = 0,

        pub fn slice(l: *const @This()) []const T {
            return l.items[0..l.n];
        }
        pub fn add(l: *@This(), x: T) error{TooMany}!void {
            if (l.n == max) return error.TooMany;
            l.items[l.n] = x;
            l.n += 1;
        }
    };
}
/// A JSON value that is passed on as it is; empty: none.
pub const Raw = struct { json: []const u8 = "" };

/// Where the strings go. The same buffer can be used again once the structs
/// that point into it are gone.
pub const Room = struct {
    buf: []u8,
    used: usize = 0,

    fn text(r: *Room, raw: []const u8) Error![]const u8 {
        const out = json.unescape(raw, r.buf[r.used..]) orelse return if (raw.len > r.buf.len - r.used) error.RoomFull else error.BadJson;
        if (!std.unicode.utf8ValidateSlice(out)) return error.BadJson;
        r.used += out.len;
        return out;
    }
    pub fn copy(r: *Room, s: []const u8) Error![]const u8 {
        if (s.len > r.buf.len - r.used) return error.RoomFull;
        const out = r.buf[r.used..][0..s.len];
        @memcpy(out, s);
        r.used += s.len;
        return out;
    }
};

/// One whole object, and nothing after it.
pub fn parse(comptime T: type, out: *T, source: []const u8, room: *Room) Error!void {
    var r = json.Reader.init(source);
    const first = r.next();
    if (first.kind != .begin_object) return error.BadJson;
    try object(T, out, &r, room);
    if (r.next().kind != .end) return error.BadJson;
}

fn object(comptime T: type, out: *T, r: *json.Reader, room: *Room) Error!void {
    const names = @typeInfo(T).@"struct".field_names;
    inline for (names, 0..) |name, i| {
        if (@typeInfo(T).@"struct".field_attrs[i].default_value_ptr) |p| {
            const F = @FieldType(T, name);
            if (comptime isList(F)) @field(out, name).n = 0 else @field(out, name) = @as(*const F, @ptrCast(@alignCast(p))).*;
        }
    }
    member: while (true) {
        const k = r.next();
        if (k.kind == .end_object) return;
        if (k.kind != .string) return error.BadJson;
        const key = r.str(k);
        const v = r.next();
        inline for (names) |name| if (std.mem.eql(u8, name, key)) {
            try value(@FieldType(T, name), &@field(out, name), r, v, room);
            continue :member;
        };
        _ = r.skip(v) orelse return error.BadJson;
    }
}

fn isList(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "Item");
}

fn value(comptime T: type, out: *T, r: *json.Reader, v: json.Token, room: *Room) Error!void {
    if (T == Raw) {
        out.json = try room.copy(r.raw(v) orelse return error.BadJson);
        return;
    }
    if (v.kind == .err or v.kind == .end) return error.BadJson;
    switch (@typeInfo(T)) {
        .optional => |o| {
            if (v.kind == .null_) {
                out.* = null;
                return;
            }
            var x: o.child = undefined;
            try value(o.child, &x, r, v, room);
            out.* = x;
        },
        .pointer => {
            if (v.kind != .string) return error.WrongKind;
            out.* = try room.text(r.str(v));
        },
        .bool => {
            if (v.kind != .true_ and v.kind != .false_) return error.WrongKind;
            out.* = v.kind == .true_;
        },
        .int => {
            if (v.kind != .number) return error.WrongKind;
            out.* = std.fmt.parseInt(T, r.str(v), 10) catch return error.WrongKind;
        },
        .float => {
            if (v.kind != .number) return error.WrongKind;
            const x = std.fmt.parseFloat(T, r.str(v)) catch return error.WrongKind;
            if (!std.math.isFinite(x)) return error.WrongKind;
            out.* = x;
        },
        .@"enum" => {
            if (v.kind != .string) return error.WrongKind;
            out.* = std.meta.stringToEnum(T, r.str(v)) orelse return error.WrongKind;
        },
        .@"struct" => if (comptime isList(T)) {
            if (v.kind != .begin_array) return error.WrongKind;
            out.n = 0;
            while (true) {
                const x = r.next();
                if (x.kind == .end_array) return;
                if (out.n == out.items.len) return error.TooMany;
                try value(T.Item, &out.items[out.n], r, x, room);
                out.n += 1;
            }
        } else {
            if (v.kind != .begin_object) return error.WrongKind;
            try object(T, out, r, room);
        },
        else => @compileError("no JSON shape for " ++ @typeName(T)),
    }
}

/// The members of `x` that differ from their defaults, into an open object.
pub fn write(w: *json.Writer, comptime T: type, x: *const T) void {
    inline for (@typeInfo(T).@"struct".field_names, 0..) |name, i| {
        const F = @FieldType(T, name);
        const at = &@field(x, name);
        const same = if (@typeInfo(T).@"struct".field_attrs[i].default_value_ptr) |p| usual(F, at, @ptrCast(@alignCast(p))) else false;
        if (!same) {
            w.key(name);
            put(w, F, at);
        }
    }
}
fn usual(comptime F: type, a: *const F, b: *const F) bool {
    if (F == Raw) return a.json.len == 0;
    if (comptime isList(F)) return a.n == 0;
    return switch (@typeInfo(F)) {
        .pointer => std.mem.eql(u8, a.*, b.*),
        .@"struct" => false,
        // (one that is there is told, even if all in it is usual)
        .optional => |o| if (@typeInfo(o.child) == .@"struct") a.* == null and b.* == null else a.* == b.*,
        else => a.* == b.*,
    };
}
fn put(w: *json.Writer, comptime F: type, x: *const F) void {
    if (F == Raw) return w.raw(if (x.json.len == 0) "null" else x.json);
    switch (@typeInfo(F)) {
        .optional => |o| if (x.*) |y| put(w, o.child, &y) else w.null_(),
        .pointer => w.string(x.*),
        .bool => w.boolean(x.*),
        .int => {
            var buf: [24]u8 = undefined;
            w.raw(std.fmt.bufPrint(&buf, "{d}", .{x.*}) catch unreachable);
        },
        .float => {
            var buf: [400]u8 = undefined;
            w.raw(if (std.math.isFinite(x.*)) std.fmt.bufPrint(&buf, "{d}", .{x.*}) catch unreachable else "null");
        },
        .@"enum" => w.string(@tagName(x.*)),
        .@"struct" => if (comptime isList(F)) {
            w.beginArray();
            for (x.slice()) |*y| put(w, F.Item, y);
            w.endArray();
        } else {
            w.beginObject();
            write(w, F, x);
            w.endObject();
        },
        else => @compileError("no JSON shape for " ++ @typeName(F)),
    }
}

const t = std.testing;
const Pet = struct { name: []const u8 = "", legs: u8 = 4 };
const Sample = struct {
    id: u64 = 0,
    text: []const u8 = "",
    on: bool = false,
    size: ?f64 = null,
    kind: enum { small, large } = .small,
    words: List([]const u8, 3) = .{},
    pets: List(Pet, 2) = .{},
    more: Raw = .{},
};

test "json_shape: there and back" {
    var room_buf: [512]u8 = undefined;
    var room: Room = .{ .buf = &room_buf };
    var a: Sample = undefined;
    try parse(Sample, &a, "{\"id\":18446744073709551615,\"new\":{\"a\":[1,2]},\"text\":\"a\\n\\u00e9\",\"on\":true,\"size\":-0.25,\"kind\":\"large\",\"words\":[\"x\",\"y\"],\"pets\":[{\"name\":\"Tom\"},{\"legs\":2}],\"more\":{\"k\":[true]}}", &room);
    try t.expectEqual(std.math.maxInt(u64), a.id);
    try t.expectEqualStrings("a\n\u{e9}", a.text);
    try t.expectEqual(-0.25, a.size.?);
    try t.expect(a.kind == .large and a.on and a.words.n == 2 and a.pets.items[1].legs == 2 and a.pets.items[0].legs == 4);
    var out: [512]u8 = undefined;
    var w = json.Writer.init(&out);
    w.beginObject();
    write(&w, Sample, &a);
    w.endObject();
    try t.expectEqualStrings("{\"id\":18446744073709551615,\"text\":\"a\\n\u{e9}\",\"on\":true,\"size\":-0.25,\"kind\":\"large\",\"words\":[\"x\",\"y\"],\"pets\":[{\"name\":\"Tom\"},{\"legs\":2}],\"more\":{\"k\":[true]}}", w.bytes());
    var b: Sample = undefined;
    var room2: Room = .{ .buf = room_buf[256..] };
    try parse(Sample, &b, "{}", &room2);
    var w2 = json.Writer.init(&out);
    w2.beginObject();
    write(&w2, Sample, &b);
    w2.endObject();
    try t.expectEqualStrings("{}", w2.bytes());
}

test "json_shape: wrong lines are errors" {
    var buf: [16]u8 = undefined;
    var x: Sample = undefined;
    for ([_]struct { []const u8, Error }{
        .{ "", error.BadJson },                                   .{ "[]", error.BadJson },
        .{ "{\"id\":1", error.BadJson },                          .{ "{} {}", error.BadJson },
        .{ "{\"id\":-1}", error.WrongKind },                      .{ "{\"id\":\"1\"}", error.WrongKind },
        .{ "{\"kind\":\"huge\"}", error.WrongKind },              .{ "{\"size\":1e999}", error.WrongKind },
        .{ "{\"words\":[\"\",\"\",\"\",\"\"]}", error.TooMany },  .{ "{\"text\":\"01234567890123456789\"}", error.RoomFull },
        .{ "{\"text\":\"\\x\"}", error.BadJson },                 .{ "{\"pets\":[1]}", error.WrongKind },
        .{ "{\"text\":\"\xff\"}", error.BadJson },                .{ "{\"other\":{", error.BadJson },
    }) |c| {
        var room: Room = .{ .buf = &buf };
        try t.expectError(c[1], parse(Sample, &x, c[0], &room));
    }
}
