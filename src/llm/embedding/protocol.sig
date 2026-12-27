//! What an embedding engine and its app say to each other: JSON lines like the
//! other engines' (UTF-8, one object a line, at most 1 MiB).
//!
//! To the engine:
//!   {"op":"embed","id":N,"purpose":"passage|query","texts":["...", ...]}
//!   {"op":"cancel","id":N}   {"op":"quit"}
//! From it, logs only on stderr:
//!   {"ev":"loading","fraction":F}
//!   {"ev":"ready","model":"...","dimension":N,"max_tokens":N,"max_texts":N,"threads":N,"load_ms":N}
//!   {"ev":"vector","id":N,"index":N,"tokens":N,"truncated":B,"data":"..."}
//!   {"ev":"done","id":N,"count":N,"tokens":N,"ms":N,"reason":"stop|cancelled"}
//!   {"ev":"error","id":N|null,"code":"...","message":"..."}
//! `data` is base64 of `dimension` little-endian f32, at length one. Vectors
//! come in the order of the texts. `truncated`: the end of the text was past
//! `max_tokens` and has no part in the vector. Unknown fields are ignored.
const std = @import("std");
const json = @import("json_pull");
const lines = @import("engine_protocol");

pub const Lines = lines.Lines;

pub const max_line = 1 << 20;
pub const max_texts = 64;
pub const max_dimension = 1024;
pub const max_data = std.base64.standard.Encoder.calcSize(max_dimension * 4);

pub const Purpose = enum { passage, query };

pub const code = struct {
    pub const bad_request = "bad_request";
    pub const line_too_long = "line_too_long";
    pub const busy = "busy";
    pub const load_failed = "load_failed";
    pub const engine_failed = "engine_failed";
};

pub const Request = union(enum) {
    embed: struct { id: u64, purpose: Purpose, texts: []const []const u8 },
    cancel: u64,
    quit,
};
pub const RequestError = error{ Malformed, MissingField, BadField, UnknownOperation, TooManyTexts };

/// Keeps a decoded request: a megabyte, static.
pub const Store = struct {
    texts: [max_texts][]const u8,
    bytes: [max_line]u8,
};

const Field = struct { key: []const u8, value: json.Token };

/// The id of a request that was refused, when it can be read.
pub fn idOf(line: []const u8) ?u64 {
    var fields = Fields.init(line) catch return null;
    while (fields.next() catch return null) |f| {
        if (std.mem.eql(u8, f.key, "id")) return fields.number(u63, f.value) catch null;
        fields.skip(f.value) catch return null;
    }
    return null;
}

/// The fields of the one object in `line`.
const Fields = struct {
    reader: json.Reader,

    fn init(line: []const u8) error{Malformed}!Fields {
        if (!lines.validObject(line)) return error.Malformed;
        var r = json.Reader.init(line);
        if (r.next().kind != .begin_object) return error.Malformed;
        return .{ .reader = r };
    }
    fn next(self: *Fields) error{Malformed}!?Field {
        const k = self.reader.next();
        if (k.kind == .end_object) return if (self.reader.next().kind == .end) null else error.Malformed;
        if (k.kind != .string) return error.Malformed;
        const v = self.reader.next();
        switch (v.kind) {
            .string, .number, .true_, .false_, .null_, .begin_object, .begin_array => {},
            else => return error.Malformed,
        }
        return .{ .key = self.reader.src[k.start..k.end], .value = v };
    }
    fn text(self: *const Fields, t: json.Token) []const u8 {
        return self.reader.src[t.start..t.end];
    }
    fn skip(self: *Fields, t: json.Token) error{Malformed}!void {
        _ = self.reader.skip(t) orelse return error.Malformed;
    }
    fn number(self: *Fields, comptime T: type, t: json.Token) error{BadField}!T {
        if (t.kind != .number) return error.BadField;
        return std.fmt.parseInt(T, self.text(t), 10) catch error.BadField;
    }
};

pub fn decodeRequest(line: []const u8, store: *Store) RequestError!Request {
    var fields = try Fields.init(line);
    var operation: ?enum { embed, cancel, quit } = null;
    var id: ?u64 = null;
    var purpose: ?Purpose = null;
    var count: ?usize = null;
    while (try fields.next()) |f| {
        if (std.mem.eql(u8, f.key, "op")) {
            if (f.value.kind != .string) return error.BadField;
            operation = std.meta.stringToEnum(@TypeOf(operation.?), fields.text(f.value)) orelse return error.UnknownOperation;
        } else if (std.mem.eql(u8, f.key, "id")) {
            id = try fields.number(u63, f.value);
        } else if (std.mem.eql(u8, f.key, "purpose")) {
            if (f.value.kind != .string) return error.BadField;
            purpose = std.meta.stringToEnum(Purpose, fields.text(f.value)) orelse return error.BadField;
        } else if (std.mem.eql(u8, f.key, "texts")) {
            if (f.value.kind != .begin_array or count != null) return error.BadField;
            var n: usize = 0;
            var used: usize = 0;
            while (true) {
                const t = fields.reader.next();
                if (t.kind == .end_array) break;
                if (t.kind != .string) return if (t.kind == .err or t.kind == .end) error.Malformed else error.BadField;
                if (n == max_texts) return error.TooManyTexts;
                const got = json.unescape(fields.text(t), store.bytes[used..]) orelse return error.Malformed;
                store.texts[n] = got;
                used += got.len;
                n += 1;
            }
            count = n;
        } else try fields.skip(f.value);
    }
    return switch (operation orelse return error.MissingField) {
        .quit => .quit,
        .cancel => .{ .cancel = id orelse return error.MissingField },
        .embed => .{ .embed = .{
            .id = id orelse return error.MissingField,
            .purpose = purpose orelse return error.MissingField,
            .texts = store.texts[0 .. count orelse return error.MissingField],
        } },
    };
}

pub fn writeRequest(out: []u8, request: Request) error{ Full, BadText }![]const u8 {
    var w = json.Writer.init(out[0..@min(out.len, max_line) -| 1]);
    w.beginObject();
    switch (request) {
        .quit => w.field("op", "quit"),
        .cancel => |id| {
            w.field("op", "cancel");
            w.key("id");
            w.int(@intCast(id));
        },
        .embed => |e| {
            if (e.texts.len > max_texts) return error.Full;
            w.field("op", "embed");
            w.key("id");
            w.int(@intCast(e.id));
            w.field("purpose", @tagName(e.purpose));
            w.key("texts");
            w.beginArray();
            for (e.texts) |t| {
                if (!std.unicode.utf8ValidateSlice(t)) return error.BadText;
                w.string(t);
            }
            w.endArray();
        },
    }
    w.endObject();
    return finish(out, &w);
}

fn finish(out: []u8, w: *const json.Writer) error{Full}![]const u8 {
    if (w.overflow) return error.Full;
    const n = w.bytes().len;
    out[n] = '\n';
    return out[0 .. n + 1];
}

pub const Reason = enum { stop, cancelled };
pub const Ready = struct { model: []const u8, dimension: u32, max_tokens: u32, max_texts: u32, threads: u32, load_ms: u64 };
pub const Vector = struct { id: u64, index: u32, tokens: u32, truncated: bool, data: []const u8 };
pub const Done = struct { id: u64, count: u32, tokens: u64, ms: u64, reason: Reason };
pub const Failure = struct { id: ?u64, code: []const u8, message: []const u8 };
pub const Event = union(enum) { loading: f32, ready: Ready, vector: Vector, done: Done, failed: Failure };

pub fn writeEvent(out: []u8, event: Event) error{Full}![]const u8 {
    var w = json.Writer.init(out[0 .. out.len - 1]);
    w.beginObject();
    switch (event) {
        .loading => |f| {
            w.field("ev", "loading");
            var buffer: [16]u8 = undefined;
            w.key("fraction");
            w.raw(std.fmt.bufPrint(&buffer, "{d:.3}", .{f}) catch unreachable);
        },
        .failed => |f| {
            w.field("ev", "error");
            w.key("id");
            if (f.id) |id| w.int(@intCast(id)) else w.null_();
            w.field("code", f.code);
            w.field("message", f.message);
        },
        inline .ready, .vector, .done => |payload, tag| {
            w.field("ev", @tagName(tag));
            inline for (@typeInfo(@TypeOf(payload)).@"struct".field_names) |name| {
                w.key(name);
                const x = @field(payload, name);
                switch (@TypeOf(x)) {
                    []const u8 => w.string(x),
                    bool => w.boolean(x),
                    Reason => w.string(@tagName(x)),
                    else => w.int(@intCast(x)),
                }
            }
        },
    }
    w.endObject();
    return finish(out, &w);
}

/// Keeps a decoded event's texts.
pub const EventStore = [max_data + 4096]u8;

pub fn decodeEvent(line: []const u8, store: *EventStore) error{ Malformed, MissingField, BadField, UnknownEvent }!Event {
    var fields = try Fields.init(line);
    var name: ?[]const u8 = null;
    var fraction: f32 = 0;
    var id: ?u64 = null;
    var number: struct { dimension: ?u32 = null, max_tokens: ?u32 = null, max_texts: ?u32 = null, threads: ?u32 = null, index: ?u32 = null, count: ?u32 = null } = .{};
    var tokens: ?u64 = null;
    var ms: u64 = 0;
    var truncated = false;
    var reason: ?Reason = null;
    var text: struct { model: []const u8 = "", data: []const u8 = "", code: []const u8 = "", message: []const u8 = "" } = .{};
    var used: usize = 0;
    outer: while (try fields.next()) |f| {
        const v = f.value;
        inline for (@typeInfo(@TypeOf(number)).@"struct".field_names) |n| if (std.mem.eql(u8, f.key, n)) {
            @field(number, n) = try fields.number(u32, v);
            continue :outer;
        };
        inline for (@typeInfo(@TypeOf(text)).@"struct".field_names) |n| if (std.mem.eql(u8, f.key, n)) {
            if (v.kind != .string) return error.BadField;
            const got = json.unescape(fields.text(v), store[used..]) orelse return error.BadField;
            used += got.len;
            @field(text, n) = got;
            continue :outer;
        };
        if (std.mem.eql(u8, f.key, "ev")) {
            if (v.kind != .string) return error.BadField;
            name = fields.text(v);
        } else if (std.mem.eql(u8, f.key, "id")) {
            id = if (v.kind == .null_) null else try fields.number(u63, v);
        } else if (std.mem.eql(u8, f.key, "tokens")) {
            tokens = try fields.number(u63, v);
        } else if (std.mem.eql(u8, f.key, "ms") or std.mem.eql(u8, f.key, "load_ms")) {
            ms = try fields.number(u63, v);
        } else if (std.mem.eql(u8, f.key, "truncated")) {
            truncated = v.kind == .true_;
        } else if (std.mem.eql(u8, f.key, "fraction")) {
            if (v.kind != .number) return error.BadField;
            fraction = std.fmt.parseFloat(f32, fields.text(v)) catch return error.BadField;
        } else if (std.mem.eql(u8, f.key, "reason")) {
            if (v.kind != .string) return error.BadField;
            reason = std.meta.stringToEnum(Reason, fields.text(v)) orelse return error.BadField;
        } else try fields.skip(v);
    }
    const missing = error.MissingField;
    const tag = std.meta.stringToEnum(enum { loading, ready, vector, done, @"error" }, name orelse return missing) orelse return error.UnknownEvent;
    return switch (tag) {
        .loading => .{ .loading = fraction },
        .ready => .{ .ready = .{
            .model = text.model,
            .dimension = number.dimension orelse return missing,
            .max_tokens = number.max_tokens orelse return missing,
            .max_texts = number.max_texts orelse return missing,
            .threads = number.threads orelse 1,
            .load_ms = ms,
        } },
        .vector => .{ .vector = .{
            .id = id orelse return missing,
            .index = number.index orelse return missing,
            .tokens = std.math.cast(u32, tokens orelse return missing) orelse return error.BadField,
            .truncated = truncated,
            .data = text.data,
        } },
        .done => .{ .done = .{ .id = id orelse return missing, .count = number.count orelse return missing, .tokens = tokens orelse 0, .ms = ms, .reason = reason orelse return missing } },
        .@"error" => .{ .failed = .{ .id = id, .code = text.code, .message = text.message } },
    };
}

/// A vector as `data`, and back.
pub fn encodeVector(out: *[max_data]u8, vector: []const f32) []const u8 {
    return std.base64.standard.Encoder.encode(out, std.mem.sliceAsBytes(vector));
}
pub fn decodeVector(data: []const u8, out: []f32) error{BadField}!void {
    const d = std.base64.standard.Decoder;
    if ((d.calcSizeForSlice(data) catch return error.BadField) != out.len * 4) return error.BadField;
    d.decode(std.mem.sliceAsBytes(out), data) catch return error.BadField;
}

const testing = std.testing;
const Test = struct {
    var store: Store = undefined;
    var out: [max_line]u8 = undefined;
    var events: EventStore = undefined;
};

test "requests go around" {
    const texts = [_][]const u8{ "a \"b\"\n", "", "שלום" };
    const line = try writeRequest(&Test.out, .{ .embed = .{ .id = 7, .purpose = .query, .texts = &texts } });
    const back = (try decodeRequest(line, &Test.store)).embed;
    try testing.expectEqual(7, back.id);
    try testing.expectEqual(.query, back.purpose);
    for (texts, back.texts) |a, b| try testing.expectEqualStrings(a, b);
    try testing.expectEqual(3, (try decodeRequest(try writeRequest(&Test.out, .{ .cancel = 3 }), &Test.store)).cancel);
    try testing.expect(try decodeRequest("{\"x\":[1,{\"id\":2}],\"op\":\"quit\"}", &Test.store) == .quit);
}

test "bad requests are refused, with their id" {
    const cases = [_]struct { []const u8, RequestError }{
        .{ "", error.Malformed },
        .{ "[]", error.Malformed },
        .{ "{\"op\":\"embed\"", error.Malformed },
        .{ "{\"op\":\"sing\"}", error.UnknownOperation },
        .{ "{\"id\":1}", error.MissingField },
        .{ "{\"op\":\"embed\",\"id\":1,\"texts\":[]}", error.MissingField },
        .{ "{\"op\":\"embed\",\"id\":1,\"purpose\":\"song\",\"texts\":[]}", error.BadField },
        .{ "{\"op\":\"embed\",\"id\":-1,\"purpose\":\"query\",\"texts\":[]}", error.BadField },
        .{ "{\"op\":\"embed\",\"id\":1,\"purpose\":\"query\",\"texts\":[1]}", error.BadField },
        .{ "{\"op\":\"embed\",\"id\":1,\"purpose\":\"query\",\"texts\":[" ++ "\"\"," ** max_texts ++ "\"\"]}", error.TooManyTexts },
    };
    for (cases) |case| try testing.expectError(case[1], decodeRequest(case[0], &Test.store));
    try testing.expectEqual(1, idOf(cases[5][0]).?);
    try testing.expectEqual(null, idOf(cases[3][0]));
}

test "events go around, vectors to the bit" {
    const vector = [_]f32{ 0.25, -1e-30, 3.5 };
    var data: [max_data]u8 = undefined;
    const events = [_]Event{
        .{ .ready = .{ .model = "m", .dimension = 3, .max_tokens = 512, .max_texts = 64, .threads = 8, .load_ms = 12 } },
        .{ .vector = .{ .id = 9, .index = 2, .tokens = 40, .truncated = true, .data = encodeVector(&data, &vector) } },
        .{ .done = .{ .id = 9, .count = 3, .tokens = 99, .ms = 5, .reason = .cancelled } },
        .{ .failed = .{ .id = null, .code = code.busy, .message = "one \"at\" a time" } },
        .{ .failed = .{ .id = 4, .code = "x", .message = "" } },
        .{ .loading = 0.5 },
    };
    for (events) |event| {
        const back = try decodeEvent(try writeEvent(&Test.out, event), &Test.events);
        try testing.expectEqualDeep(event, back);
        if (back == .vector) {
            var got: [3]f32 = undefined;
            try decodeVector(back.vector.data, &got);
            try testing.expectEqualSlices(f32, &vector, &got);
            var wrong: [4]f32 = undefined;
            try testing.expectError(error.BadField, decodeVector(back.vector.data, &wrong));
        }
    }
    try testing.expectError(error.UnknownEvent, decodeEvent("{\"ev\":\"party\"}", &Test.events));
}
