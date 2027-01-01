//! The studio's engine protocol: JSON lines between an app and a text engine
//! that runs in its own process. One UTF-8 object per line, at most 1 MiB, or
//! what the engine says as `max_line` when it is ready.
//!
//! App to engine: generate, count, cancel, quit. Engine to app: loading, ready,
//! prefill, delta, block, done, count, error. Both directions are encoded and decoded
//! here, over caller-owned storage. Every line is untrusted: it is checked
//! as strict JSON before a field is read, and nothing is ever cut short in
//! silence. Unknown fields are ignored.
//!
//! Beside the lines: joining UTF-8 characters that span two tokens, telling
//! reasoning from the answer when the markers span two deltas, and finding
//! stop strings. Layer 0: no I/O, no clock, no allocator.
const std = @import("std");
const json = @import("json_pull");

/// Longest line, without its newline, when nothing else was agreed on.
pub const max_line = 1 << 20;
pub const max_messages = 2048;
pub const max_stops = 16;
pub const max_stop_bytes = 256;
/// In one request, all of its messages together.
pub const max_pictures = 32;
pub const max_sounds = 32;
/// Adapters an engine may have loaded.
pub const max_adapters = 8;
/// Things an engine may have to say about how a load went.
pub const max_notes = 16;
pub const max_cards = 8;
/// Bytes of `Generate.account`.
pub const max_account = 256;
const max_depth = 64;

// ── Requests ────────────────────────────────────────────────────────────────

pub const Role = enum { system, user, assistant, tool };

/// A picture in a message: `content` is then an array of parts, of
///   {"type":"text","text":".."}
///   {"type":"image","path":".."}   a file the engine can open: absolute
///   {"type":"image","data":".."}   the file's bytes in base64
/// and `at` says where in the joined text it stands. Order counts. Only user
/// and tool messages have pictures, and only an engine whose features name
/// "vision" reads them. A recording is a part in the same way, a WAVE file:
///   {"type":"audio","path":".."}  or  "data"
/// for an engine whose features name "hearing".
pub const Picture = struct {
    at: usize,
    source: Source,

    pub const Source = union(enum) { path: []const u8, data: []const u8 };
};

/// `reasoning`, `tool_calls` and `tool_call_id` are additions to the first
/// protocol: an engine keeps its state between turns only when it sees its
/// own earlier answer again, reasoning and tool calls included.
pub const Message = struct {
    role: Role,
    content: []const u8 = "",
    pictures: []const Picture = &.{},
    sounds: []const Picture = &.{},
    /// Null when the message does not say: qwen35 then looks for it in the
    /// content. Send what the engine streamed, even when it was empty.
    reasoning: ?[]const u8 = null,
    /// Raw JSON array in the usual form
    /// [{"id":"..","type":"function","function":{"name":"..","arguments":{..}}}],
    /// or empty.
    tool_calls: []const u8 = "",
    /// Which call a tool message answers.
    tool_call_id: []const u8 = "",
};

/// What a missing field means is the neutral value here: greedy, nothing
/// filtered, nothing penalized.
pub const Sampling = struct {
    temperature: f32 = 0,
    top_p: f32 = 1,
    top_k: u32 = 0,
    min_p: f32 = 0,
    repeat_penalty: f32 = 1,
    /// Taken from the score of every token the answer already has, thinking
    /// included and the prompt not, as OpenAI and vLLM count it.
    presence_penalty: f32 = 0,
    /// The same, once for each time the token stands there.
    frequency_penalty: f32 = 0,
    seed: u64 = 0,

    /// Why an engine must refuse these values, or null when it can use them.
    pub fn problem(self: Sampling) ?[]const u8 {
        if (!(self.temperature >= 0 and self.temperature <= 100)) return "temperature must be from 0 to 100";
        if (!(self.top_p > 0 and self.top_p <= 1)) return "top_p must be above 0 and at most 1";
        if (!(self.min_p >= 0 and self.min_p <= 1)) return "min_p must be from 0 to 1";
        if (!(self.repeat_penalty >= 0.01 and self.repeat_penalty <= 100)) return "repeat_penalty must be from 0.01 to 100";
        if (!(self.presence_penalty >= -2 and self.presence_penalty <= 2)) return "presence_penalty must be from -2 to 2";
        if (!(self.frequency_penalty >= -2 and self.frequency_penalty <= 2)) return "frequency_penalty must be from -2 to 2";
        return null;
    }

    /// The likeliest token every time: an engine may draft ahead.
    pub fn greedy(self: Sampling) bool {
        return self.temperature == 0 and self.plain();
    }
    /// No penalties: a word's score is what the model gave it.
    pub fn plain(self: Sampling) bool {
        return self.repeat_penalty == 1 and self.presence_penalty == 0 and self.frequency_penalty == 0;
    }
};

pub const Generate = struct {
    id: u64,
    messages: []const Message,
    /// 0: until the model stops or the context is full.
    max_tokens: u32 = 0,
    sampling: Sampling = .{},
    thinking: bool = false,
    /// Most tokens of thinking; 0 ends it at once. The engine then closes it
    /// and goes on with the answer. Null: the engine chooses. Either way an
    /// engine whose features name "thinking_budget" keeps room for an answer.
    thinking_budget: ?u32 = null,
    /// With `thinking`: the prompt is that of a model that thinks, but this
    /// one answer begins at once. For a request in the middle of a chat: some
    /// templates say at their very beginning whether the model thinks, and
    /// without it an engine would have to read everything anew. Only for
    /// engines whose features name "direct".
    direct: bool = false,
    stop: []const []const u8 = &.{},
    /// Raw JSON array of tool definitions, or empty.
    tools: []const u8 = "",
    /// How much of each loaded adapter, in their order; 0 is none of it, and
    /// those left out get none. Null: what the engine was started with.
    adapters: ?[]const f32 = null,
    /// Leave out the oldest messages when the conversation does not fit; the
    /// prefill events say how many were `dropped`.
    shorten: bool = false,
    /// False: an engine that guesses the next tokens must not do so here. The
    /// answer is the same; only its speed changes.
    guess: bool = true,
    /// Raw JSON schema that the answer must fit, or {"type":"json_object"}
    /// for any object; empty: free. Thinking comes before it and is free. The
    /// engine refuses what it can not keep to; `length` says that an answer
    /// was cut before it was whole. The model is not told: that is for the
    /// messages to do.
    form: []const u8 = "",
    /// Hold tool calls to the names of the tools and to their parameters.
    /// With `form` and `tools` a call may come instead of the answer, and is
    /// always held to the names.
    tool_forms: bool = false,
    /// Report what happens inside the model with each word, as `look` events.
    /// The answer is the same with and without. Only for engines whose ready
    /// event has a `look`.
    look: bool = false,
    /// With `look`: the layer that is reported in detail as well.
    look_layer: ?u32 = null,
    /// Whose request it is, in any words, up to `max_account` bytes; empty:
    /// nobody's in particular. What was read for one account is never used for
    /// another, so that nobody can tell from the time an answer takes what
    /// others have asked. An engine that serves many shares its time among
    /// the accounts that wait.
    account: []const u8 = "",
    /// How much the model should think: low, medium, high or xhigh, for the
    /// chat templates that know such a word; empty: as the template has it.
    /// Only for engines whose features name "reasoning_effort".
    reasoning_effort: []const u8 = "",
    /// Whether a tool must be called. Then the names of the calls are held to
    /// those of the tools, and a `form` is no matter. Only for engines whose
    /// features name "tool_choice".
    tool_choice: Choice = .auto,

    /// In the line: nothing or "auto", "required", {"name":".."}.
    pub const Choice = union(enum) { auto, required, name: []const u8 };
};
pub const efforts = [_][]const u8{ "low", "medium", "high", "xhigh" };

/// While an answer is written: begin or end the reports, or choose another
/// layer. One that arrives after the answer ended does nothing.
pub const Look = struct { id: u64, on: bool = true, layer: ?u32 = null };

/// `count` asks how many tokens the prompt of such a request has. It is
/// answered at once, also while answers are written, and nothing is written
/// for it: only what makes the prompt matters in it.
pub const Request = union(enum) { generate: Generate, count: Generate, look: Look, cancel: u64, quit };

pub const RequestError = error{ Malformed, MissingField, BadField, UnknownOperation, TooManyMessages, TooManyPictures, TooManySounds, TooManyStops, StopTooLong, LineTooLong };

/// What a decoded request points into. It can be reused once the request is
/// finished with.
pub const RequestStore = struct {
    messages: [max_messages]Message,
    stops: [max_stops][]const u8,
    pictures: [max_pictures]Picture,
    picture_count: usize,
    sounds: [max_sounds]Picture,
    sound_count: usize,
    adapters: [max_adapters]f32,
    text: [max_line]u8,
    /// `text`, or the room that was given for longer lines.
    space: []u8,
    used: usize,
    /// The id of the last line, when it had one: a refusal can name it.
    id: ?u64,

    fn copy(self: *RequestStore, bytes: []const u8) RequestError![]const u8 {
        if (bytes.len > self.space.len - self.used) return error.LineTooLong;
        const out = self.space[self.used..][0..bytes.len];
        @memcpy(out, bytes);
        self.used += bytes.len;
        return out;
    }

    fn string(self: *RequestStore, reader: *const json.Reader, token: json.Token) RequestError![]const u8 {
        if (token.kind != .string) return error.BadField;
        const out = json.unescape(reader.str(token), self.space[self.used..]) orelse return error.Malformed;
        self.used += out.len;
        return out;
    }
};

pub fn decodeRequest(line: []const u8, store: *RequestStore) RequestError!Request {
    return decodeRequestIn(line, store, &store.text);
}
/// For lines as long as `space`, which then holds the texts of the request.
pub fn decodeRequestIn(line: []const u8, store: *RequestStore, space: []u8) RequestError!Request {
    store.space = space;
    store.used = 0;
    store.picture_count = 0;
    store.sound_count = 0;
    store.id = null;
    if (line.len > space.len) return error.LineTooLong;
    if (!validObject(line)) return error.Malformed;
    var reader = json.Reader.init(line);
    _ = reader.next();
    const Op = enum { generate, count, look, cancel, quit };
    var op: ?Op = null;
    var unknown_op = false;
    var out: Generate = .{ .id = 0, .messages = &.{} };
    var look: Look = .{ .id = 0 };
    var look_problem: ?RequestError = null;
    var has_messages = false;
    // A refusal should name the request even when the id comes after the
    // field that is wrong, so the first problem waits for the end.
    var problem: ?RequestError = null;
    while (true) {
        const key = reader.next();
        if (key.kind != .string) break;
        const name = reader.str(key);
        const value = reader.next();
        const start = reader;
        readField(store, &reader, name, value, &out, &has_messages) catch |err| {
            if (problem == null) problem = err;
        };
        reader = start;
        readLook(&reader, name, value, &look) catch |err| {
            if (look_problem == null) look_problem = err;
        };
        if (std.mem.eql(u8, name, "op")) {
            op = if (value.kind == .string) std.meta.stringToEnum(Op, reader.str(value)) else null;
            unknown_op = op == null;
        } else if (std.mem.eql(u8, name, "id")) {
            store.id = integer(u64, &reader, value) catch null;
        }
        reader = start;
        _ = reader.skip(value) orelse return error.Malformed;
    }
    if (unknown_op) return error.UnknownOperation;
    switch (op orelse return error.MissingField) {
        .quit => return .quit,
        .cancel => return .{ .cancel = store.id orelse return error.MissingField },
        .look => {
            if (look_problem) |err| return err;
            look.id = store.id orelse return error.MissingField;
            return .{ .look = look };
        },
        .generate, .count => |which| {
            if (problem) |err| return err;
            out.id = store.id orelse return error.MissingField;
            if (!has_messages) return error.MissingField;
            return if (which == .count) .{ .count = out } else .{ .generate = out };
        },
    }
}

fn readLook(reader: *json.Reader, name: []const u8, value: json.Token, out: *Look) RequestError!void {
    const Field = enum { on, layer };
    switch (std.meta.stringToEnum(Field, name) orelse return) {
        .on => out.on = try yes(value),
        .layer => out.layer = if (value.kind == .null_) null else try integer(u32, reader, value),
    }
}

fn readField(store: *RequestStore, reader: *json.Reader, name: []const u8, value: json.Token, out: *Generate, has_messages: *bool) RequestError!void {
    const Field = enum { messages, max_tokens, temperature, top_p, top_k, min_p, repeat_penalty, presence_penalty, seed, thinking, thinking_budget, direct, stop, tools, adapters, shorten, guess, form, tool_forms, look, look_layer, account, reasoning_effort, tool_choice, frequency_penalty };
    switch (std.meta.stringToEnum(Field, name) orelse return) {
        .messages => {
            out.messages = try readMessages(store, reader, value);
            has_messages.* = true;
        },
        .max_tokens => out.max_tokens = try integer(u32, reader, value),
        .temperature => out.sampling.temperature = try real(reader, value),
        .top_p => out.sampling.top_p = try real(reader, value),
        .top_k => out.sampling.top_k = try integer(u32, reader, value),
        .min_p => out.sampling.min_p = try real(reader, value),
        .repeat_penalty => out.sampling.repeat_penalty = try real(reader, value),
        .presence_penalty => out.sampling.presence_penalty = try real(reader, value),
        .seed => out.sampling.seed = try integer(u64, reader, value),
        .thinking => out.thinking = try yes(value),
        .shorten => out.shorten = try yes(value),
        .direct => out.direct = try yes(value),
        .guess => out.guess = try yes(value),
        .tool_forms => out.tool_forms = try yes(value),
        .look => out.look = try yes(value),
        .look_layer => out.look_layer = if (value.kind == .null_) null else try integer(u32, reader, value),
        .account => {
            if (value.kind == .null_) return;
            const text = try store.string(reader, value);
            if (text.len > max_account) return error.BadField;
            out.account = text;
        },
        .frequency_penalty => out.sampling.frequency_penalty = try real(reader, value),
        .reasoning_effort => {
            if (value.kind == .null_) return;
            const level = try store.string(reader, value);
            out.reasoning_effort = for (efforts) |known| {
                if (std.mem.eql(u8, level, known)) break known;
            } else return error.BadField;
        },
        .tool_choice => switch (value.kind) {
            .null_ => {},
            .string => {
                const choice = reader.str(value);
                out.tool_choice = if (std.mem.eql(u8, choice, "required")) .required else if (std.mem.eql(u8, choice, "auto")) .auto else return error.BadField;
            },
            .begin_object => {
                var tool: []const u8 = "";
                while (true) {
                    const key = reader.next();
                    if (key.kind != .string) break;
                    const field = reader.next();
                    if (std.mem.eql(u8, reader.str(key), "name")) {
                        tool = try store.string(reader, field);
                    } else _ = reader.skip(field) orelse return error.Malformed;
                }
                if (tool.len == 0) return error.BadField;
                out.tool_choice = .{ .name = tool };
            },
            else => return error.BadField,
        },
        .form => {
            if (value.kind == .null_) return;
            if (value.kind != .begin_object) return error.BadField;
            out.form = try store.copy(reader.raw(value) orelse return error.Malformed);
        },
        .adapters => {
            if (value.kind == .null_) return;
            if (value.kind != .begin_array) return error.BadField;
            var count: usize = 0;
            while (true) : (count += 1) {
                const item = reader.next();
                if (item.kind == .end_array) break;
                if (count == max_adapters) return error.BadField;
                store.adapters[count] = try real(reader, item);
            }
            out.adapters = store.adapters[0..count];
        },
        .thinking_budget => out.thinking_budget = if (value.kind == .null_) null else try integer(u32, reader, value),
        .stop => {
            if (value.kind == .null_) return;
            if (value.kind != .begin_array) return error.BadField;
            var count: usize = 0;
            while (true) : (count += 1) {
                const item = reader.next();
                if (item.kind == .end_array) break;
                if (count == max_stops) return error.TooManyStops;
                const text = try store.string(reader, item);
                if (text.len == 0) return error.BadField;
                if (text.len > max_stop_bytes) return error.StopTooLong;
                store.stops[count] = text;
            }
            out.stop = store.stops[0..count];
        },
        .tools => out.tools = try rawArray(store, reader, value),
    }
}

fn readMessages(store: *RequestStore, reader: *json.Reader, value: json.Token) RequestError![]const Message {
    if (value.kind != .begin_array) return error.BadField;
    var count: usize = 0;
    while (true) : (count += 1) {
        const item = reader.next();
        if (item.kind == .end_array) break;
        if (item.kind != .begin_object) return error.BadField;
        if (count == max_messages) return error.TooManyMessages;
        const message = &store.messages[count];
        var role: ?Role = null;
        message.* = .{ .role = .user };
        while (true) {
            const key = reader.next();
            if (key.kind != .string) break;
            const field = reader.next();
            const Field = enum { role, content, reasoning, tool_calls, tool_call_id };
            switch (std.meta.stringToEnum(Field, reader.str(key)) orelse {
                _ = reader.skip(field) orelse return error.Malformed;
                continue;
            }) {
                .role => role = if (field.kind == .string) std.meta.stringToEnum(Role, reader.str(field)) orelse return error.BadField else return error.BadField,
                .content => if (field.kind == .begin_array) {
                    try readParts(store, reader, message);
                } else {
                    message.pictures = &.{};
                    message.sounds = &.{};
                    message.content = if (field.kind == .null_) "" else try store.string(reader, field);
                },
                .reasoning => message.reasoning = if (field.kind == .null_) null else try store.string(reader, field),
                .tool_calls => message.tool_calls = try rawArray(store, reader, field),
                .tool_call_id => message.tool_call_id = if (field.kind == .null_) "" else try store.string(reader, field),
            }
        }
        message.role = role orelse return error.MissingField;
        if (message.pictures.len + message.sounds.len != 0 and message.role != .user and message.role != .tool) return error.BadField;
    }
    return store.messages[0..count];
}

/// The parts of a message whose opening bracket has been read. Strings go
/// into the store one after another, so its text is moved together after.
fn readParts(store: *RequestStore, reader: *json.Reader, message: *Message) RequestError!void {
    const first_picture = store.picture_count;
    const first_sound = store.sound_count;
    const Part = struct { text: []const u8 = "", source: ?Picture.Source = null };
    const from = store.used;
    var len: usize = 0;
    while (true) {
        const item = reader.next();
        if (item.kind == .end_array) break;
        if (item.kind != .begin_object) return error.BadField;
        var part: Part = .{};
        var kind: ?enum { text, image, audio } = null;
        const start = store.used;
        while (true) {
            const key = reader.next();
            if (key.kind != .string) break;
            const field = reader.next();
            const Field = enum { type, text, path, data };
            switch (std.meta.stringToEnum(Field, reader.str(key)) orelse {
                _ = reader.skip(field) orelse return error.Malformed;
                continue;
            }) {
                .type => kind = if (field.kind == .string) std.meta.stringToEnum(@TypeOf(kind.?), reader.str(field)) orelse return error.BadField else return error.BadField,
                .text => part.text = try store.string(reader, field),
                .path => part.source = .{ .path = try store.string(reader, field) },
                .data => part.source = .{ .data = try store.string(reader, field) },
            }
        }
        switch (kind orelse return error.MissingField) {
            .text => {
                // Down to the text before it; pictures keep what is theirs.
                if (store.picture_count == first_picture and store.sound_count == first_sound) {
                    std.mem.copyForwards(u8, store.space[from + len ..][0..part.text.len], part.text);
                    store.used = from + len + part.text.len;
                    len += part.text.len;
                } else if (part.text.len > 0) {
                    // Turn [pictures][text] round into [text][pictures].
                    const at = from + len;
                    const own = @intFromPtr(part.text.ptr) - @intFromPtr(store.space.ptr);
                    if (own != start) std.mem.copyForwards(u8, store.space[start..][0..part.text.len], part.text);
                    std.mem.rotate(u8, store.space[at..][0 .. start + part.text.len - at], start - at);
                    for ([_][]Picture{ store.pictures[first_picture..store.picture_count], store.sounds[first_sound..store.sound_count] }) |list| for (list) |*p| switch (p.source) {
                        inline else => |*bytes| bytes.*.ptr += part.text.len,
                    };
                    store.used = start + part.text.len;
                    len += part.text.len;
                }
            },
            .image, .audio => {
                const sound = kind.? == .audio;
                if (sound and store.sound_count == max_sounds) return error.TooManySounds;
                if (!sound and store.picture_count == max_pictures) return error.TooManyPictures;
                const source = part.source orelse return error.MissingField;
                if (switch (source) {
                    inline else => |bytes| bytes.len == 0,
                }) return error.BadField;
                const one: Picture = .{ .at = len, .source = source };
                if (sound) {
                    store.sounds[store.sound_count] = one;
                    store.sound_count += 1;
                } else {
                    store.pictures[store.picture_count] = one;
                    store.picture_count += 1;
                }
            },
        }
    }
    message.content = store.space[from..][0..len];
    message.pictures = store.pictures[first_picture..store.picture_count];
    message.sounds = store.sounds[first_sound..store.sound_count];
}

/// An array kept as JSON; null and [] are empty.
fn rawArray(store: *RequestStore, reader: *json.Reader, value: json.Token) RequestError![]const u8 {
    if (value.kind == .null_) return "";
    if (value.kind != .begin_array) return error.BadField;
    const raw = reader.raw(value) orelse return error.Malformed;
    var inner = json.Reader.init(raw);
    _ = inner.next();
    if (inner.next().kind == .end_array) return "";
    return store.copy(raw);
}

fn integer(comptime T: type, reader: *const json.Reader, value: json.Token) RequestError!T {
    if (value.kind != .number) return error.BadField;
    const text = reader.str(value);
    for (text) |c| if (c < '0' or c > '9') return error.BadField;
    return std.fmt.parseInt(T, text, 10) catch error.BadField;
}

fn yes(value: json.Token) RequestError!bool {
    return switch (value.kind) {
        .true_ => true,
        .false_ => false,
        else => error.BadField,
    };
}

fn real(reader: *const json.Reader, value: json.Token) RequestError!f32 {
    if (value.kind != .number) return error.BadField;
    const wide = std.fmt.parseFloat(f64, reader.str(value)) catch return error.BadField;
    const out: f32 = @floatCast(wide);
    return if (std.math.isFinite(out)) out else error.BadField;
}

pub const WriteError = error{ Full, BadText, BadJson };

/// One request as a line, newline included.
pub fn writeRequest(out: []u8, request: Request) WriteError![]const u8 {
    if (out.len == 0) return error.Full;
    var w = json.Writer.init(out[0..@min(out.len - 1, max_line)]);
    w.beginObject();
    switch (request) {
        .quit => w.field("op", "quit"),
        .cancel => |id| {
            w.field("op", "cancel");
            number(&w, "id", id);
        },
        .look => |look| {
            w.field("op", "look");
            number(&w, "id", look.id);
            w.key("on");
            w.boolean(look.on);
            if (look.layer) |layer| number(&w, "layer", layer);
        },
        .generate, .count => |g| {
            w.field("op", @tagName(request));
            number(&w, "id", g.id);
            w.key("messages");
            w.beginArray();
            for (g.messages) |message| {
                w.beginObject();
                w.field("role", @tagName(message.role));
                if (message.pictures.len + message.sounds.len == 0) try putText(&w, "content", message.content) else try putParts(&w, message);
                if (message.reasoning) |reasoning| try putText(&w, "reasoning", reasoning);
                if (message.tool_calls.len != 0) try rawValue(&w, "tool_calls", message.tool_calls);
                if (message.tool_call_id.len != 0) try putText(&w, "tool_call_id", message.tool_call_id);
                w.endObject();
            }
            w.endArray();
            if (g.max_tokens != 0) number(&w, "max_tokens", g.max_tokens);
            float(&w, "temperature", g.sampling.temperature);
            float(&w, "top_p", g.sampling.top_p);
            number(&w, "top_k", g.sampling.top_k);
            float(&w, "min_p", g.sampling.min_p);
            float(&w, "repeat_penalty", g.sampling.repeat_penalty);
            if (g.sampling.presence_penalty != 0) float(&w, "presence_penalty", g.sampling.presence_penalty);
            if (g.sampling.frequency_penalty != 0) float(&w, "frequency_penalty", g.sampling.frequency_penalty);
            number(&w, "seed", g.sampling.seed);
            w.key("thinking");
            w.boolean(g.thinking);
            if (g.thinking_budget) |budget| number(&w, "thinking_budget", budget);
            if (g.stop.len != 0) {
                w.key("stop");
                w.beginArray();
                for (g.stop) |stop| {
                    if (!std.unicode.utf8ValidateSlice(stop)) return error.BadText;
                    w.string(stop);
                }
                w.endArray();
            }
            if (g.tools.len != 0) try rawValue(&w, "tools", g.tools);
            if (g.adapters) |adapters| {
                w.key("adapters");
                w.beginArray();
                for (adapters) |strength| {
                    var digits: [128]u8 = undefined;
                    if (!std.math.isFinite(strength)) return error.BadJson;
                    w.raw(std.fmt.bufPrint(&digits, "{d}", .{strength}) catch unreachable);
                }
                w.endArray();
            }
            if (g.shorten) {
                w.key("shorten");
                w.boolean(true);
            }
            if (!g.guess) {
                w.key("guess");
                w.boolean(false);
            }
            if (g.form.len != 0) {
                if (!validObject(g.form)) return error.BadJson;
                try rawValue(&w, "form", g.form);
            }
            if (g.direct) {
                w.key("direct");
                w.boolean(true);
            }
            if (g.tool_forms) {
                w.key("tool_forms");
                w.boolean(true);
            }
            if (g.account.len != 0) {
                if (g.account.len > max_account) return error.BadText;
                try putText(&w, "account", g.account);
            }
            if (g.reasoning_effort.len != 0) try putText(&w, "reasoning_effort", g.reasoning_effort);
            switch (g.tool_choice) {
                .auto => {},
                .required => w.field("tool_choice", "required"),
                .name => |tool| {
                    w.key("tool_choice");
                    w.beginObject();
                    try putText(&w, "name", tool);
                    w.endObject();
                },
            }
            if (g.look) {
                w.key("look");
                w.boolean(true);
                if (g.look_layer) |layer| number(&w, "look_layer", layer);
            }
        },
    }
    return finish(&w, out);
}

fn putParts(w: *json.Writer, message: Message) error{BadText}!void {
    w.key("content");
    w.beginArray();
    var from: usize = 0;
    var pictures = message.pictures;
    var sounds = message.sounds;
    while (pictures.len + sounds.len > 0) {
        const sound = pictures.len == 0 or (sounds.len > 0 and sounds[0].at < pictures[0].at);
        const list = if (sound) &sounds else &pictures;
        const picture = list.*[0];
        list.* = list.*[1..];
        if (picture.at < from or picture.at > message.content.len) return error.BadText;
        try putTextPart(w, message.content[from..picture.at]);
        from = picture.at;
        w.beginObject();
        w.field("type", if (sound) "audio" else "image");
        switch (picture.source) {
            .path => |path| try putText(w, "path", path),
            .data => |data| try putText(w, "data", data),
        }
        w.endObject();
    }
    try putTextPart(w, message.content[from..]);
    w.endArray();
}

fn putTextPart(w: *json.Writer, text: []const u8) error{BadText}!void {
    if (text.len == 0) return;
    w.beginObject();
    w.field("type", "text");
    try putText(w, "text", text);
    w.endObject();
}

fn finish(w: *json.Writer, out: []u8) error{Full}![]const u8 {
    w.endObject();
    if (w.overflow) return error.Full;
    out[w.len] = '\n';
    return out[0 .. w.len + 1];
}

fn putText(w: *json.Writer, name: []const u8, value: []const u8) error{BadText}!void {
    if (!std.unicode.utf8ValidateSlice(value)) return error.BadText;
    w.field(name, value);
}

/// JSON from elsewhere may be spread over lines: its newlines are only
/// spacing, and one here would end the line early.
fn rawValue(w: *json.Writer, name: []const u8, value: []const u8) error{BadJson}!void {
    if (!validValue(value)) return error.BadJson;
    w.key(name);
    const start = w.len;
    w.raw(value);
    for (w.buf[start..w.len]) |*c| if (c.* == '\n' or c.* == '\r') {
        c.* = ' ';
    };
}

fn number(w: *json.Writer, name: []const u8, value: u64) void {
    var digits: [24]u8 = undefined;
    w.key(name);
    w.raw(std.fmt.bufPrint(&digits, "{d}", .{value}) catch unreachable);
}

fn float(w: *json.Writer, name: []const u8, value: f32) void {
    var digits: [128]u8 = undefined;
    w.key(name);
    // A value JSON cannot hold reads as a bad field on the other side.
    if (!std.math.isFinite(value)) return w.null_();
    w.raw(std.fmt.bufPrint(&digits, "{d}", .{value}) catch unreachable);
}

// ── Events ──────────────────────────────────────────────────────────────────

pub const Channel = enum { text, reasoning };
pub const Reason = enum { stop, length, cancelled };
pub const Features = struct { cancel: bool = false, sampling: bool = false, thinking: bool = false, tools: bool = false, vision: bool = false, thinking_budget: bool = false, presence_penalty: bool = false, forms: bool = false, hearing: bool = false, direct: bool = false, reasoning_effort: bool = false, tool_choice: bool = false, frequency_penalty: bool = false, count: bool = false };
/// How a load went, beside the first four fields. 0, "" and null: the engine
/// does not say.
pub const Ready = struct {
    model: []const u8,
    context: u32,
    load_ms: u64,
    features: Features,
    /// Answers written at once.
    parallel: u32 = 1,
    /// Bytes of the longest line it reads, without the newline. 0: `max_line`.
    max_line: u32 = 0,
    /// The longest text the model was made for.
    model_context: u32 = 0,
    layers: u32 = 0,
    card_layers: u32 = 0,
    /// The card's name.
    card: []const u8 = "",
    /// Numbers of the memory of what was read: f16, q8, q4.
    cache_type: []const u8 = "",
    /// Tokens of a prompt read at once.
    batch: u32 = 0,
    /// And between two tokens of answers that are written meanwhile.
    shared_batch: u32 = 0,
    /// Tokens written at once by a model that fills in blocks; 0: one after
    /// the other.
    block: u32 = 0,
    /// States of a conversation that can be saved to go back to, for a model
    /// whose memory can not be cut back, and megabytes of system memory for
    /// each, taken as they are saved.
    checkpoints: u32 = 0,
    checkpoint_mb: u32 = 0,
    /// How the weights are held: mapped, read, locked.
    load: []const u8 = "",
    /// What a model that was not a GGUF was rounded to, as Q4_K_M.
    rounded: []const u8 = "",
    card_mb: CardMb = .{},
    /// When there is more than one card: what each has, in the order of the
    /// layers. The numbers above are their sum.
    cards: List(OneCard, max_cards) = .{},
    /// Each of them has a piece of every layer, so that `layers` of each are
    /// all that there are on the cards.
    each_layer: bool = false,
    /// Guesses at the next tokens: from the conversation, how many at once,
    /// and by which model.
    look_up: bool = false,
    guesses: u32 = 0,
    draft: ?Draft = null,
    adapters: List(Adapter, max_adapters) = .{},
    /// Each way in which the load is less than what was asked for or usual.
    notes: List(Note, max_notes) = .{},
    /// What it can report of the work inside the model (`Generate.look`).
    look: Layout = .{},

    pub const CardMb = struct { weights: u32 = 0, cache: u32 = 0, work: u32 = 0 };
    pub const OneCard = struct { name: []const u8 = "", layers: u32 = 0, mb: CardMb = .{} };
    pub const Draft = struct { name: []const u8 = "", layers: u32 = 0, card_layers: u32 = 0, card_mb: u32 = 0, cache_type: []const u8 = "" };
    pub const Adapter = struct { name: []const u8 = "", strength: f32 = 0 };
    /// `value` is a number or a name, by its `code`; `reason` is for people.
    pub const Note = struct {
        code: []const u8 = "",
        value: Value = .{ .number = 0 },
        reason: []const u8 = "",
        pub const Value = union(enum) { number: u64, name: []const u8 };
    };
    pub fn List(comptime T: type, comptime most: usize) type {
        return struct {
            all: [most]T = @splat(.{}),
            len: usize = 0,

            pub fn items(list: *const @This()) []const T {
                return list.all[0..list.len];
            }
            /// False when it is full.
            pub fn add(list: *@This(), item: T) bool {
                if (list.len == most) return false;
                list.all[list.len] = item;
                list.len += 1;
                return true;
            }
        };
    }
};
/// `done` and `total` count the prompt's tokens, those `reused` from the
/// last turn included; `dropped` counts messages left out.
pub const Prefill = struct { id: u64, done: u32, total: u32, reused: u32, dropped: u32 = 0 };
pub const Delta = struct { id: u64, channel: Channel, text: []const u8 };

/// How a model is built, for the view of what happens in it.
pub const Layout = struct {
    /// One letter for each column, in the order of the work: r a layer that
    /// remembers in a state, a one that looks back (attention), g a layer that
    /// guesses words ahead, h the head that chooses a word. Empty: the engine
    /// reports nothing.
    columns: []const u8 = "",
    /// The operations of a column in their order, divided by commas: of
    /// lookup, mix_in, remember, mix_again, look_back, work, pick, fetch,
    /// experts, word.
    ops: []const u8 = "",
    experts: u32 = 0,
    active: u32 = 0,
    streams: u32 = 0,
    /// Of each layer that looks back: how many of the words it looks at most
    /// are named, and how many parts of the text have a share. 0: none.
    looks: u32 = 0,
    parts: u32 = 0,
    /// What this engine does not report, divided by commas.
    without: []const u8 = "",
    /// Whether one more expert works on every word beside the chosen ones.
    shared: bool = true,
    /// So many of the first columns are the processor's work.
    processor: u32 = 0,
};
pub const max_columns = 128;
pub const max_ops = 12;

/// What was measured while the model read one word, or one block of a prompt.
/// The lists are JSON arrays as they stand in the line; read them with
/// `numbers` and `Words`. An empty one was not measured, which is not zero.
pub const Seen = struct {
    id: u64,
    /// Counts the passes of this answer from 0. The words of one pass were
    /// worked on together and share its times.
    pass: u32,
    /// Where in the conversation, in tokens, and how many tokens were read.
    at: u32,
    read: u32 = 1,
    row: u32 = 0,
    rows: u32 = 1,
    /// A word that was guessed ahead (`row` over 0) and turned out wrong: it
    /// was thrown away.
    kept: bool = true,
    /// The word that was read; empty for a block.
    text: []const u8 = "",
    /// The graphics card's time for the pass, and what of it belongs to no
    /// operation below; and the processor's, where it has layers of its own.
    us: u32 = 0,
    other_us: u32 = 0,
    processor_us: u32 = 0,
    /// What it took to collect the reports of this pass, and to write down
    /// those of the pass before.
    cost_us: u32 = 0,
    /// Microseconds, column by column, for each operation; 0: not in it.
    times: []const u8 = "",
    /// Layer by layer: the chosen experts, the likeliest first.
    experts: []const u8 = "",
    /// Their shares in thousandths; after them that of the shared expert,
    /// which counts by itself.
    shares: []const u8 = "",
    /// Layer by layer a sum of 1 << i for each chosen expert i that had to be
    /// fetched to the card.
    fetched: []const u8 = "",
    /// Layer by layer the root mean square of each stream after it.
    strength: []const u8 = "",
    /// Of each layer that looks back, in their order: where the words stand
    /// that it looks at most, in tokens from the start, the strongest first;
    /// and those words with their shares, as `next`; a number in the place of
    /// a word says at which one before it, counted from 0, the word stands. A
    /// share is the mean of the heads. This word itself is one of them.
    back: []const u8 = "",
    earlier: []const u8 = "",
    /// For each of these layers the shares, in thousandths, of as many equal
    /// parts of the text up to this word. While it has fewer words than parts,
    /// each word is one and the rest are 0.
    spread: []const u8 = "",
    /// Likeliest next words: [["word",0.51], ..].
    next: []const u8 = "",
    /// The layer in detail: the score of every expert, and the values that go
    /// on, the root mean square of 32 at a time, stream by stream.
    layer: ?u32 = null,
    scores: []const u8 = "",
    values: []const u8 = "",
};

/// Writes numbers as an array behind the `used` bytes of `out`: whole ones as
/// they are, others with about four digits. Empty when it does not fit.
pub fn writeNumbers(out: []u8, used: *usize, values: anytype) []const u8 {
    const start = used.*;
    var n = start;
    if (values.len == 0) return "";
    for (values, 0..) |value, i| {
        const head: []const u8 = if (i == 0) "[" else ",";
        const text = (if (@typeInfo(@TypeOf(value)) != .float)
            std.fmt.bufPrint(out[n..], "{s}{d}", .{ head, value })
        else if (value == 0 or !std.math.isFinite(value))
            std.fmt.bufPrint(out[n..], "{s}0", .{head})
        else if (@abs(value) >= 0.1 and @abs(value) < 1e6)
            std.fmt.bufPrint(out[n..], "{s}{d:.3}", .{ head, value })
        else
            std.fmt.bufPrint(out[n..], "{s}{e:.3}", .{ head, value })) catch return "";
        n += text.len;
    }
    if (n == out.len) return "";
    out[n] = ']';
    used.* = n + 1;
    return out[start .. n + 1];
}

/// Reads an array of numbers into `out`; null when it is none or too long.
pub fn numbers(comptime T: type, raw: []const u8, out: []T) ?[]T {
    if (raw.len == 0) return out[0..0];
    var reader = json.Reader.init(raw);
    if (reader.next().kind != .begin_array) return null;
    var n: usize = 0;
    while (true) : (n += 1) {
        const item = reader.next();
        if (item.kind == .end_array) return out[0..n];
        if (n == out.len) return null;
        out[n] = if (@typeInfo(T) == .float) real(&reader, item) catch return null else integer(T, &reader, item) catch return null;
    }
}

/// Writes `Seen.next`. Empty when it does not fit.
pub fn writeWords(out: []u8, texts: []const []const u8, shares: []const f32) []const u8 {
    return writeWordsAgain(out, texts, &.{}, shares);
}
/// The same for `Seen.earlier`: `same[i]` is where the word stood before, or
/// null for a new one.
pub fn writeWordsAgain(out: []u8, texts: []const []const u8, same: []const ?u32, shares: []const f32) []const u8 {
    var w = json.Writer.init(out);
    w.beginArray();
    for (texts, shares, 0..) |text, share, i| {
        w.beginArray();
        const before: ?u32 = if (i < same.len) same[i] else null;
        if (before) |n| w.int(n) else w.string(text);
        var number_text: [32]u8 = undefined;
        w.raw(std.fmt.bufPrint(&number_text, "{d:.3}", .{share}) catch return "");
        w.endArray();
    }
    w.endArray();
    return if (w.overflow) "" else w.bytes();
}

/// The words of `Seen.next` and `Seen.earlier`.
pub const Words = struct {
    reader: json.Reader,
    pub const One = struct {
        text: []const u8,
        share: f32,
        /// The word is that of the one with this number: see `textOf`.
        same: ?u32 = null,
    };
    pub fn init(raw: []const u8) ?Words {
        var reader = json.Reader.init(raw);
        if (raw.len == 0 or reader.next().kind != .begin_array) return null;
        return .{ .reader = reader };
    }
    pub fn next(self: *Words, store: []u8) ?One {
        if (self.reader.next().kind != .begin_array) return null;
        const word_token = self.reader.next();
        const same: ?u32 = if (word_token.kind == .number) integer(u32, &self.reader, word_token) catch return null else null;
        if (same == null and word_token.kind != .string) return null;
        const text = if (same != null) "" else json.unescape(self.reader.src[word_token.start..word_token.end], store) orelse return null;
        const share = real(&self.reader, self.reader.next()) catch return null;
        if (self.reader.next().kind != .end_array) return null;
        return .{ .text = text, .share = share, .same = same };
    }
    /// The word itself, also when only its number was said.
    pub fn textOf(self: *const Words, one: One, store: []u8) []const u8 {
        const wanted = one.same orelse return one.text;
        var all = init(self.reader.src) orelse return "";
        for (0..wanted) |_| _ = all.next(store) orelse return "";
        const found = all.next(store) orelse return "";
        return found.text;
    }
};
/// What a model that fills in blocks of words has of the block that it is at,
/// after what came as deltas: it takes the place of the last one, may still
/// change, and has a dot for each word that is not there yet. `step` counts
/// the rounds over this block, of which there are at most `steps`.
pub const Block = struct { id: u64, channel: Channel, text: []const u8, step: u32, steps: u32 };
pub const Done = struct {
    id: u64,
    reason: Reason,
    prompt_tokens: u32,
    reused_tokens: u32,
    output_tokens: u32,
    prefill_ms: u64,
    decode_ms: u64,
    /// Guesses made at this answer's tokens, and those that were right.
    guessed: u32 = 0,
    guessed_right: u32 = 0,
    /// Of `decode_ms`, what it took to find the tokens that fit the form.
    form_us: u64 = 0,
    /// Of `output_tokens`, those of its thinking.
    reasoning_tokens: ?u32 = null,
};
/// What a `count` is answered with.
pub const Count = struct { id: u64, tokens: u32 };
/// `id` null: not about one request.
pub const Failure = struct { id: ?u64, code: []const u8, message: []const u8 };
pub const Event = union(enum) { loading: f32, ready: Ready, prefill: Prefill, delta: Delta, block: Block, look: Seen, done: Done, count: Count, failed: Failure };

/// The codes the engines here send. An app must accept others.
pub const code = struct {
    pub const bad_request = "bad_request";
    pub const line_too_long = "line_too_long";
    pub const busy = "busy";
    pub const context_full = "context_full";
    pub const invalid_sampling = "invalid_sampling";
    pub const engine_failed = "engine_failed";
    pub const engine_lost = "engine_lost";
    pub const load_failed = "load_failed";
    // About a picture; the message says which.
    /// This engine has no eyes: no vision file was loaded.
    pub const no_vision = "no_vision";
    /// The file cannot be opened, or its base64 is not.
    pub const picture_unreadable = "picture_unreadable";
    /// Not a PNG or JPEG, or a rare kind of them.
    pub const picture_unsupported = "picture_unsupported";
    pub const picture_damaged = "picture_damaged";
    /// Past a limit, or no memory for it.
    pub const picture_too_large = "picture_too_large";
    // The same about a recording.
    pub const no_hearing = "no_hearing";
    pub const sound_unreadable = "sound_unreadable";
    /// Not a WAVE file, or a rare kind of them, or without sound.
    pub const sound_unsupported = "sound_unsupported";
    /// Too long, or no memory for it.
    pub const sound_too_large = "sound_too_large";
};

const seen_lists = .{ "times", "experts", "shares", "fetched", "strength", "back", "earlier", "spread", "next", "scores", "values" };

/// Which part of a text of `len` tokens the one at `at` lies in, for `spread`.
pub fn partOf(at: usize, len: usize, count: usize) usize {
    return if (len <= count) at else at * count / len;
}

/// One event as a line, newline included.
pub fn writeEvent(out: []u8, event: Event) error{ Full, BadText }![]const u8 {
    if (out.len == 0) return error.Full;
    var w = json.Writer.init(out[0..@min(out.len - 1, max_line)]);
    w.beginObject();
    switch (event) {
        .loading => |fraction| {
            w.field("ev", "loading");
            float(&w, "fraction", fraction);
        },
        .ready => |ready| {
            w.field("ev", "ready");
            try putText(&w, "model", ready.model);
            number(&w, "context", ready.context);
            number(&w, "load_ms", ready.load_ms);
            if (ready.parallel != 1) number(&w, "parallel", ready.parallel);
            w.key("features");
            w.beginArray();
            if (ready.features.cancel) w.string("cancel");
            if (ready.features.sampling) w.string("sampling");
            if (ready.features.thinking) w.string("thinking");
            if (ready.features.tools) w.string("tools");
            if (ready.features.vision) w.string("vision");
            if (ready.features.thinking_budget) w.string("thinking_budget");
            if (ready.features.presence_penalty) w.string("presence_penalty");
            if (ready.features.forms) w.string("forms");
            if (ready.features.hearing) w.string("hearing");
            if (ready.features.direct) w.string("direct");
            if (ready.features.reasoning_effort) w.string("reasoning_effort");
            if (ready.features.tool_choice) w.string("tool_choice");
            if (ready.features.frequency_penalty) w.string("frequency_penalty");
            if (ready.features.count) w.string("count");
            w.endArray();
            try writeLoad(&w, &ready);
            if (ready.look.columns.len != 0) {
                w.key("look");
                w.beginObject();
                try putText(&w, "columns", ready.look.columns);
                try putText(&w, "ops", ready.look.ops);
                number(&w, "experts", ready.look.experts);
                number(&w, "active", ready.look.active);
                number(&w, "streams", ready.look.streams);
                if (ready.look.looks != 0) number(&w, "looks", ready.look.looks);
                if (ready.look.parts != 0) number(&w, "parts", ready.look.parts);
                if (ready.look.without.len != 0) try putText(&w, "without", ready.look.without);
                if (!ready.look.shared) {
                    w.key("shared");
                    w.boolean(false);
                }
                if (ready.look.processor != 0) number(&w, "processor", ready.look.processor);
                w.endObject();
            }
        },
        .prefill => |prefill| {
            w.field("ev", "prefill");
            number(&w, "id", prefill.id);
            number(&w, "done", prefill.done);
            number(&w, "total", prefill.total);
            number(&w, "reused", prefill.reused);
            if (prefill.dropped != 0) number(&w, "dropped", prefill.dropped);
        },
        .delta => |delta| {
            w.field("ev", "delta");
            number(&w, "id", delta.id);
            w.field("channel", @tagName(delta.channel));
            try putText(&w, "text", delta.text);
        },
        .block => |block| {
            w.field("ev", "block");
            number(&w, "id", block.id);
            w.field("channel", @tagName(block.channel));
            try putText(&w, "text", block.text);
            number(&w, "step", block.step);
            number(&w, "steps", block.steps);
        },
        .look => |seen| {
            w.field("ev", "look");
            number(&w, "id", seen.id);
            number(&w, "pass", seen.pass);
            number(&w, "at", seen.at);
            number(&w, "read", seen.read);
            number(&w, "row", seen.row);
            number(&w, "rows", seen.rows);
            if (!seen.kept) {
                w.key("kept");
                w.boolean(false);
            }
            if (seen.text.len != 0) try putText(&w, "text", seen.text);
            number(&w, "us", seen.us);
            number(&w, "other_us", seen.other_us);
            if (seen.processor_us != 0) number(&w, "processor_us", seen.processor_us);
            number(&w, "cost_us", seen.cost_us);
            if (seen.layer) |layer| number(&w, "layer", layer);
            inline for (seen_lists) |name| if (@field(seen, name).len != 0) {
                w.key(name);
                w.raw(@field(seen, name));
            };
        },
        .done => |done| {
            w.field("ev", "done");
            number(&w, "id", done.id);
            w.field("reason", @tagName(done.reason));
            number(&w, "prompt_tokens", done.prompt_tokens);
            number(&w, "reused_tokens", done.reused_tokens);
            number(&w, "output_tokens", done.output_tokens);
            number(&w, "prefill_ms", done.prefill_ms);
            number(&w, "decode_ms", done.decode_ms);
            if (done.guessed != 0) {
                number(&w, "guessed", done.guessed);
                number(&w, "guessed_right", done.guessed_right);
            }
            if (done.form_us != 0) number(&w, "form_us", done.form_us);
            if (done.reasoning_tokens) |n| number(&w, "reasoning_tokens", n);
        },
        .count => |count| {
            w.field("ev", "count");
            number(&w, "id", count.id);
            number(&w, "tokens", count.tokens);
        },
        .failed => |failure| {
            w.field("ev", "error");
            if (failure.id) |id| number(&w, "id", id) else {
                w.key("id");
                w.null_();
            }
            try putText(&w, "code", failure.code);
            try putText(&w, "message", failure.message);
        },
    }
    return finish(&w, out);
}

/// What an engine says of a chat template when it is started only for that.
/// `text` is empty when the template came from the one who asks.
pub const Template = struct { thinking: bool = false, tools: bool = false, text: []const u8 = "" };
pub fn writeTemplate(out: []u8, template: Template) error{ Full, BadText }![]const u8 {
    if (out.len == 0) return error.Full;
    var w = json.Writer.init(out[0..@min(out.len - 1, max_line)]);
    w.beginObject();
    w.field("ev", "template");
    w.key("thinking");
    w.boolean(template.thinking);
    w.key("tools");
    w.boolean(template.tools);
    if (template.text.len != 0) try putText(&w, "text", template.text);
    return finish(&w, out);
}
/// UnknownEvent when the line is another event, as an error.
pub fn decodeTemplate(line: []const u8, store: []u8) EventError!Template {
    if (line.len > max_line) return error.LineTooLong;
    if (!validObject(line)) return error.Malformed;
    var fields: Fields = .{ .line = line, .store = store };
    const kind = fields.find("ev") orelse return error.MissingField;
    if (kind.kind != .string) return error.BadField;
    if (!std.mem.eql(u8, line[kind.start..kind.end], "template")) return error.UnknownEvent;
    return .{
        .thinking = yes(fields.find("thinking") orelse return error.MissingField) catch return error.BadField,
        .tools = yes(fields.find("tools") orelse return error.MissingField) catch return error.BadField,
        .text = try fields.stringOr("text"),
    };
}

/// What an engine says about its load beyond the first protocol.
fn writeLoad(w: *json.Writer, ready: *const Ready) error{BadText}!void {
    inline for (.{ "max_line", "model_context", "layers", "batch", "shared_batch", "block", "guesses", "checkpoints", "checkpoint_mb" }) |name| {
        if (@field(ready, name) != 0) number(w, name, @field(ready, name));
    }
    inline for (.{ "card", "cache_type", "load", "rounded" }) |name| {
        if (@field(ready, name).len != 0) try putText(w, name, @field(ready, name));
    }
    if (ready.layers != 0) {
        number(w, "card_layers", ready.card_layers);
        w.key("card_mb");
        w.beginObject();
        number(w, "weights", ready.card_mb.weights);
        number(w, "cache", ready.card_mb.cache);
        number(w, "work", ready.card_mb.work);
        w.endObject();
    }
    if (ready.cards.len != 0) {
        w.key("cards");
        w.beginArray();
        for (ready.cards.items()) |*card| {
            w.beginObject();
            try putText(w, "name", card.name);
            number(w, "layers", card.layers);
            number(w, "weights", card.mb.weights);
            number(w, "cache", card.mb.cache);
            number(w, "work", card.mb.work);
            w.endObject();
        }
        w.endArray();
    }
    if (ready.each_layer) {
        w.key("each_layer");
        w.boolean(true);
    }
    if (ready.look_up) {
        w.key("look_up");
        w.boolean(true);
    }
    if (ready.draft) |draft| {
        w.key("draft");
        w.beginObject();
        try putText(w, "name", draft.name);
        number(w, "layers", draft.layers);
        number(w, "card_layers", draft.card_layers);
        number(w, "card_mb", draft.card_mb);
        if (draft.cache_type.len != 0) try putText(w, "cache_type", draft.cache_type);
        w.endObject();
    }
    if (ready.adapters.len != 0) {
        w.key("adapters");
        w.beginArray();
        for (ready.adapters.items()) |*adapter| {
            w.beginObject();
            try putText(w, "name", adapter.name);
            float(w, "strength", adapter.strength);
            w.endObject();
        }
        w.endArray();
    }
    if (ready.notes.len != 0) {
        w.key("notes");
        w.beginArray();
        for (ready.notes.items()) |*note| {
            w.beginObject();
            try putText(w, "code", note.code);
            switch (note.value) {
                .number => |x| number(w, "value", x),
                .name => |x| try putText(w, "value", x),
            }
            try putText(w, "reason", note.reason);
            w.endObject();
        }
        w.endArray();
    }
}

pub const EventError = error{ Malformed, MissingField, BadField, UnknownEvent, LineTooLong, StoreFull };

/// Decode one line. Strings are unescaped into `store`; a store as long as
/// the line always holds them.
pub fn decodeEvent(line: []const u8, store: []u8) EventError!Event {
    if (line.len > max_line) return error.LineTooLong;
    if (!validObject(line)) return error.Malformed;
    const Kind = enum { loading, ready, prefill, delta, block, look, done, count, @"error" };
    const kind = kind: {
        const fields: Fields = .{ .line = line };
        const token = fields.find("ev") orelse return error.MissingField;
        if (token.kind != .string) return error.BadField;
        break :kind std.meta.stringToEnum(Kind, line[token.start..token.end]) orelse return error.UnknownEvent;
    };
    var fields: Fields = .{ .line = line, .store = store };
    return switch (kind) {
        .loading => .{ .loading = fraction: {
            const token = fields.find("fraction") orelse return error.MissingField;
            const value = real(&json.Reader.init(line), token) catch return error.BadField;
            if (!(value >= 0 and value <= 1)) return error.BadField;
            break :fraction value;
        } },
        .ready => .{ .ready = .{
            .model = try fields.string("model"),
            .context = try fields.count(u32, "context"),
            .load_ms = try fields.count(u64, "load_ms"),
            .parallel = try fields.countOr(u32, "parallel", 1),
            .max_line = try fields.countOr(u32, "max_line", 0),
            .model_context = try fields.countOr(u32, "model_context", 0),
            .layers = try fields.countOr(u32, "layers", 0),
            .card_layers = try fields.countOr(u32, "card_layers", 0),
            .card = try fields.stringOr("card"),
            .cache_type = try fields.stringOr("cache_type"),
            .batch = try fields.countOr(u32, "batch", 0),
            .shared_batch = try fields.countOr(u32, "shared_batch", 0),
            .block = try fields.countOr(u32, "block", 0),
            .checkpoints = try fields.countOr(u32, "checkpoints", 0),
            .checkpoint_mb = try fields.countOr(u32, "checkpoint_mb", 0),
            .load = try fields.stringOr("load"),
            .rounded = try fields.stringOr("rounded"),
            .each_layer = if (fields.find("each_layer")) |token| yes(token) catch return error.BadField else false,
            .look_up = if (fields.find("look_up")) |token| yes(token) catch return error.BadField else false,
            .guesses = try fields.countOr(u32, "guesses", 0),
            .card_mb = card_mb: {
                const part = try fields.object("card_mb") orelse break :card_mb .{};
                break :card_mb .{ .weights = try part.countOr(u32, "weights", 0), .cache = try part.countOr(u32, "cache", 0), .work = try part.countOr(u32, "work", 0) };
            },
            .cards = cards: {
                var out: @FieldType(Ready, "cards") = .{};
                var list = try fields.array("cards") orelse break :cards out;
                while (try fields.nextObject(&list)) |raw| {
                    var part = fields.within(raw);
                    if (!out.add(.{ .name = try part.string("name"), .layers = try part.countOr(u32, "layers", 0), .mb = .{ .weights = try part.countOr(u32, "weights", 0), .cache = try part.countOr(u32, "cache", 0), .work = try part.countOr(u32, "work", 0) } })) return error.BadField;
                    fields.used += part.used;
                }
                break :cards out;
            },
            .draft = draft: {
                var part = try fields.object("draft") orelse break :draft null;
                const draft: Ready.Draft = .{ .name = try part.string("name"), .layers = try part.countOr(u32, "layers", 0), .card_layers = try part.countOr(u32, "card_layers", 0), .card_mb = try part.countOr(u32, "card_mb", 0), .cache_type = try part.stringOr("cache_type") };
                fields.used += part.used;
                break :draft draft;
            },
            .adapters = adapters: {
                var out: @FieldType(Ready, "adapters") = .{};
                var list = try fields.array("adapters") orelse break :adapters out;
                while (try fields.nextObject(&list)) |raw| {
                    var part = fields.within(raw);
                    const token = part.find("strength") orelse return error.MissingField;
                    const strength = real(&json.Reader.init(raw), token) catch return error.BadField;
                    if (!out.add(.{ .name = try part.string("name"), .strength = strength })) return error.BadField;
                    fields.used += part.used;
                }
                break :adapters out;
            },
            .notes = notes: {
                var out: @FieldType(Ready, "notes") = .{};
                var list = try fields.array("notes") orelse break :notes out;
                while (try fields.nextObject(&list)) |raw| {
                    var part = fields.within(raw);
                    const token = part.find("value") orelse return error.MissingField;
                    const value: Ready.Note.Value = if (token.kind == .string) .{ .name = try part.string("value") } else .{ .number = try part.count(u64, "value") };
                    if (!out.add(.{ .code = try part.string("code"), .value = value, .reason = try part.stringOr("reason") })) return error.BadField;
                    fields.used += part.used;
                }
                break :notes out;
            },
            .look = look: {
                var part = try fields.object("look") orelse break :look .{};
                const look: Layout = .{ .columns = try part.string("columns"), .ops = try part.string("ops"), .experts = try part.countOr(u32, "experts", 0), .active = try part.countOr(u32, "active", 0), .streams = try part.countOr(u32, "streams", 0), .looks = try part.countOr(u32, "looks", 0), .parts = try part.countOr(u32, "parts", 0), .without = try part.stringOr("without"), .shared = if (part.find("shared")) |token| yes(token) catch return error.BadField else true, .processor = try part.countOr(u32, "processor", 0) };
                if (look.columns.len > max_columns or std.mem.countScalar(u8, look.ops, ',') >= max_ops) return error.BadField;
                fields.used += part.used;
                break :look look;
            },
            .features = features: {
                var out: Features = .{};
                const token = fields.find("features") orelse break :features out;
                if (token.kind != .begin_array) return error.BadField;
                var reader: json.Reader = .{ .src = line, .pos = token.end };
                while (true) {
                    const item = reader.next();
                    if (item.kind == .end_array) break;
                    if (item.kind != .string) return error.BadField;
                    switch (std.meta.stringToEnum(enum { cancel, sampling, thinking, tools, vision, thinking_budget, presence_penalty, forms, hearing, direct, reasoning_effort, tool_choice, frequency_penalty, count }, reader.str(item)) orelse continue) {
                        .cancel => out.cancel = true,
                        .sampling => out.sampling = true,
                        .thinking => out.thinking = true,
                        .tools => out.tools = true,
                        .vision => out.vision = true,
                        .thinking_budget => out.thinking_budget = true,
                        .presence_penalty => out.presence_penalty = true,
                        .forms => out.forms = true,
                        .hearing => out.hearing = true,
                        .direct => out.direct = true,
                        .reasoning_effort => out.reasoning_effort = true,
                        .tool_choice => out.tool_choice = true,
                        .frequency_penalty => out.frequency_penalty = true,
                        .count => out.count = true,
                    }
                }
                break :features out;
            },
        } },
        .prefill => .{ .prefill = .{
            .id = try fields.count(u64, "id"),
            .done = try fields.count(u32, "done"),
            .total = try fields.count(u32, "total"),
            .reused = try fields.count(u32, "reused"),
            .dropped = try fields.countOr(u32, "dropped", 0),
        } },
        .delta => .{ .delta = .{
            .id = try fields.count(u64, "id"),
            .channel = std.meta.stringToEnum(Channel, try fields.string("channel")) orelse return error.BadField,
            .text = try fields.string("text"),
        } },
        .block => .{ .block = .{
            .id = try fields.count(u64, "id"),
            .channel = std.meta.stringToEnum(Channel, try fields.string("channel")) orelse return error.BadField,
            .text = try fields.string("text"),
            .step = try fields.count(u32, "step"),
            .steps = try fields.count(u32, "steps"),
        } },
        .look => .{ .look = seen: {
            var seen: Seen = .{
                .id = try fields.count(u64, "id"),
                .pass = try fields.count(u32, "pass"),
                .at = try fields.count(u32, "at"),
                .read = try fields.countOr(u32, "read", 1),
                .row = try fields.countOr(u32, "row", 0),
                .rows = try fields.countOr(u32, "rows", 1),
                .kept = if (fields.find("kept")) |token| yes(token) catch return error.BadField else true,
                .text = try fields.stringOr("text"),
                .us = try fields.countOr(u32, "us", 0),
                .other_us = try fields.countOr(u32, "other_us", 0),
                .processor_us = try fields.countOr(u32, "processor_us", 0),
                .cost_us = try fields.countOr(u32, "cost_us", 0),
                .layer = if (fields.find("layer") == null) null else try fields.count(u32, "layer"),
            };
            inline for (seen_lists) |name| @field(seen, name) = try fields.rawList(name);
            break :seen seen;
        } },
        .done => .{ .done = .{
            .id = try fields.count(u64, "id"),
            .reason = std.meta.stringToEnum(Reason, try fields.string("reason")) orelse return error.BadField,
            .prompt_tokens = try fields.count(u32, "prompt_tokens"),
            .reused_tokens = try fields.count(u32, "reused_tokens"),
            .output_tokens = try fields.count(u32, "output_tokens"),
            .prefill_ms = try fields.count(u64, "prefill_ms"),
            .decode_ms = try fields.count(u64, "decode_ms"),
            .guessed = try fields.countOr(u32, "guessed", 0),
            .guessed_right = try fields.countOr(u32, "guessed_right", 0),
            .form_us = try fields.countOr(u64, "form_us", 0),
            .reasoning_tokens = if (fields.find("reasoning_tokens") == null) null else try fields.count(u32, "reasoning_tokens"),
        } },
        .count => .{ .count = .{
            .id = try fields.count(u64, "id"),
            .tokens = try fields.count(u32, "tokens"),
        } },
        .@"error" => .{ .failed = .{
            .id = id: {
                const token = fields.find("id") orelse break :id null;
                if (token.kind == .null_) break :id null;
                break :id integer(u64, &json.Reader.init(line), token) catch return error.BadField;
            },
            .code = try fields.string("code"),
            .message = try fields.string("message"),
        } },
    };
}

/// The members of a line already checked as one object.
const Fields = struct {
    line: []const u8,
    store: []u8 = &.{},
    used: usize = 0,

    fn find(self: *const Fields, name: []const u8) ?json.Token {
        var reader = json.Reader.init(self.line);
        _ = reader.next();
        return reader.findKey(name);
    }
    fn count(self: *const Fields, comptime T: type, name: []const u8) EventError!T {
        const token = self.find(name) orelse return error.MissingField;
        return integer(T, &json.Reader.init(self.line), token) catch error.BadField;
    }
    fn countOr(self: *const Fields, comptime T: type, name: []const u8, missing: T) EventError!T {
        return if (self.find(name) == null) missing else self.count(T, name);
    }
    fn stringOr(self: *Fields, name: []const u8) EventError![]const u8 {
        return if (self.find(name) == null) "" else self.string(name);
    }
    /// The fields of a part of the line. Add its `used` to this one's after.
    fn within(self: *const Fields, raw: []const u8) Fields {
        return .{ .line = raw, .store = self.store[self.used..] };
    }
    fn object(self: *const Fields, name: []const u8) EventError!?Fields {
        const token = self.find(name) orelse return null;
        if (token.kind == .null_) return null;
        if (token.kind != .begin_object) return error.BadField;
        var reader: json.Reader = .{ .src = self.line, .pos = token.end };
        return self.within(reader.raw(token) orelse return error.Malformed);
    }
    fn array(self: *const Fields, name: []const u8) EventError!?json.Reader {
        const token = self.find(name) orelse return null;
        if (token.kind != .begin_array) return error.BadField;
        return .{ .src = self.line, .pos = token.end };
    }
    /// An array as it stands, or nothing.
    fn rawList(self: *Fields, name: []const u8) EventError![]const u8 {
        const token = self.find(name) orelse return "";
        if (token.kind != .begin_array) return error.BadField;
        var reader: json.Reader = .{ .src = self.line, .pos = token.end };
        const raw = reader.raw(token) orelse return error.Malformed;
        if (raw.len > self.store.len - self.used) return error.StoreFull;
        const out = self.store[self.used..][0..raw.len];
        @memcpy(out, raw);
        self.used += raw.len;
        return out;
    }
    fn nextObject(_: *const Fields, list: *json.Reader) EventError!?[]const u8 {
        const token = list.next();
        if (token.kind == .end_array) return null;
        if (token.kind != .begin_object) return error.BadField;
        return list.raw(token) orelse error.Malformed;
    }
    fn string(self: *Fields, name: []const u8) EventError![]const u8 {
        const token = self.find(name) orelse return error.MissingField;
        if (token.kind != .string) return error.BadField;
        const raw = self.line[token.start..token.end];
        const out = json.unescape(raw, self.store[self.used..]) orelse
            return if (raw.len > self.store.len - self.used) error.StoreFull else error.Malformed;
        self.used += out.len;
        return out;
    }
};

// ── Strict JSON ─────────────────────────────────────────────────────────────

/// One JSON object and nothing else: valid UTF-8, balanced, separators in
/// place, at most 64 levels. The pull reader is lenient; this is the gate.
pub fn validObject(source: []const u8) bool {
    const start = std.mem.indexOfNone(u8, source, " \t\r\n") orelse return false;
    return source[start] == '{' and validValue(source);
}

/// One JSON value and nothing else.
pub fn validValue(source: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(source)) return false;
    const Expect = enum { value, value_or_end, key, key_or_end, colon, comma_or_end, nothing };
    var expect: Expect = .value;
    var objects: [max_depth]bool = undefined;
    var depth: usize = 0;
    var i: usize = 0;
    while (true) {
        while (i < source.len and (source[i] == ' ' or source[i] == '\t' or source[i] == '\r' or source[i] == '\n')) i += 1;
        if (i == source.len) return expect == .nothing;
        const c = source[i];
        switch (expect) {
            .nothing => return false,
            .colon => {
                if (c != ':') return false;
                i += 1;
                expect = .value;
                continue;
            },
            .key, .key_or_end => {
                if (c == '"') {
                    i = stringEnd(source, i) orelse return false;
                    expect = .colon;
                    continue;
                }
                if (c != '}' or expect == .key) return false;
                i += 1;
                depth -= 1;
            },
            .comma_or_end => {
                i += 1;
                const object = objects[depth - 1];
                if (c == ',') {
                    expect = if (object) .key else .value;
                    continue;
                }
                if (c != @as(u8, if (object) '}' else ']')) return false;
                depth -= 1;
            },
            .value, .value_or_end => switch (c) {
                '{', '[' => {
                    if (depth == max_depth) return false;
                    objects[depth] = c == '{';
                    depth += 1;
                    i += 1;
                    expect = if (c == '{') .key_or_end else .value_or_end;
                    continue;
                },
                ']' => {
                    if (expect != .value_or_end) return false;
                    i += 1;
                    depth -= 1;
                },
                '"' => i = stringEnd(source, i) orelse return false,
                't' => i = word(source, i, "true") orelse return false,
                'f' => i = word(source, i, "false") orelse return false,
                'n' => i = word(source, i, "null") orelse return false,
                else => i = numberEnd(source, i) orelse return false,
            },
        }
        expect = if (depth == 0) .nothing else .comma_or_end;
    }
}

fn word(source: []const u8, at: usize, comptime name: []const u8) ?usize {
    return if (std.mem.startsWith(u8, source[at..], name)) at + name.len else null;
}

fn stringEnd(source: []const u8, at: usize) ?usize {
    var i = at + 1;
    while (i < source.len) : (i += 1) switch (source[i]) {
        '"' => return i + 1,
        0...0x1f => return null,
        '\\' => {
            i += 1;
            if (i == source.len) return null;
            switch (source[i]) {
                '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => {},
                'u' => {
                    if (source.len - i < 5) return null;
                    for (source[i + 1 ..][0..4]) |c| if (!std.ascii.isHex(c)) return null;
                    i += 4;
                },
                else => return null,
            }
        },
        else => {},
    };
    return null;
}

fn numberEnd(source: []const u8, at: usize) ?usize {
    var i = at;
    if (source[i] == '-') i += 1;
    const whole = digitsEnd(source, i);
    if (whole == i or (source[i] == '0' and whole != i + 1)) return null;
    i = whole;
    if (i < source.len and source[i] == '.') {
        const end = digitsEnd(source, i + 1);
        if (end == i + 1) return null;
        i = end;
    }
    if (i < source.len and (source[i] == 'e' or source[i] == 'E')) {
        i += 1;
        if (i < source.len and (source[i] == '+' or source[i] == '-')) i += 1;
        const end = digitsEnd(source, i);
        if (end == i) return null;
        i = end;
    }
    return i;
}

fn digitsEnd(source: []const u8, at: usize) usize {
    var i = at;
    while (i < source.len and source[i] >= '0' and source[i] <= '9') i += 1;
    return i;
}

// ── Bytes to lines ──────────────────────────────────────────────────────────

/// Cuts a byte stream into lines. Read into `space`, `commit` what arrived,
/// then take `next` until it is null.
pub fn Lines(comptime capacity: usize) type {
    return LinesOf([capacity]u8);
}
/// The same over a `buffer` that is set before `reset`.
pub const LinesIn = LinesOf([]u8);
fn LinesOf(comptime Buffer: type) type {
    return struct {
        const Self = @This();
        pub const Item = union(enum) {
            /// Valid until the next `space`.
            line: []const u8,
            /// A line longer than the capacity. It was dropped whole.
            too_long,
        };

        buffer: Buffer,
        start: usize,
        scan: usize,
        end: usize,
        dropping: bool,
        report: bool,

        pub fn reset(self: *Self) void {
            self.start = 0;
            self.scan = 0;
            self.end = 0;
            self.dropping = false;
            self.report = false;
        }

        /// Never empty. Call only after `next` returned null.
        pub fn space(self: *Self) []u8 {
            if (self.start != 0 and (self.start == self.end or self.end > self.buffer.len - @min(4096, self.buffer.len / 2))) {
                std.mem.copyForwards(u8, self.buffer[0..], self.buffer[self.start..self.end]);
                self.end -= self.start;
                self.scan -= self.start;
                self.start = 0;
            }
            if (self.end == self.buffer.len) {
                self.report = !self.dropping;
                self.dropping = true;
                self.start = 0;
                self.scan = 0;
                self.end = 0;
            }
            return self.buffer[self.end..];
        }

        pub fn commit(self: *Self, bytes: usize) void {
            std.debug.assert(bytes <= self.buffer.len - self.end);
            self.end += bytes;
        }

        pub fn next(self: *Self) ?Item {
            if (self.report) {
                self.report = false;
                return .too_long;
            }
            while (std.mem.indexOfScalar(u8, self.buffer[self.scan..self.end], '\n')) |offset| {
                const at = self.scan + offset;
                const begin = self.start;
                self.start = at + 1;
                self.scan = at + 1;
                if (self.dropping) {
                    self.dropping = false;
                    continue;
                }
                const line = std.mem.trim(u8, self.buffer[begin..at], " \t\r");
                if (line.len != 0) return .{ .line = line };
            }
            if (self.dropping) self.start = self.end;
            self.scan = self.end;
            return null;
        }

        /// Bytes of a line whose newline never came. Ask at end of input.
        pub fn unfinished(self: *const Self) bool {
            return self.dropping or std.mem.trim(u8, self.buffer[self.start..self.end], " \t\r").len != 0;
        }
    };
}

// ── Token bytes to text ─────────────────────────────────────────────────────

/// Joins characters that span two tokens. Bytes that can never be UTF-8
/// become U+FFFD, one for each byte.
pub const Utf8Joiner = struct {
    held: [4]u8 = undefined,
    len: usize = 0,

    /// `out` must hold three bytes for each byte pushed, and nine more.
    pub fn push(self: *Utf8Joiner, bytes: []const u8, out: []u8) error{Full}![]const u8 {
        if (out.len < (bytes.len + 3) * 3) return error.Full;
        var n: usize = 0;
        for (bytes) |byte| {
            self.held[self.len] = byte;
            self.len += 1;
            n += self.settle(out[n..], false);
        }
        return out[0..n];
    }

    /// No more bytes: a character left unfinished becomes U+FFFD.
    pub fn finish(self: *Utf8Joiner, out: *[12]u8) []const u8 {
        return out[0..self.settle(out, true)];
    }

    fn settle(self: *Utf8Joiner, out: []u8, last: bool) usize {
        var n: usize = 0;
        while (self.len != 0) {
            const wanted = std.unicode.utf8ByteSequenceLength(self.held[0]) catch 0;
            if (wanted != 0 and self.len >= wanted and std.unicode.utf8ValidateSlice(self.held[0..wanted])) {
                @memcpy(out[n..][0..wanted], self.held[0..wanted]);
                n += wanted;
                self.drop(wanted);
                continue;
            }
            if (!last and wanted > self.len and promising(self.held[0..self.len])) break;
            @memcpy(out[n..][0..3], "\u{FFFD}");
            n += 3;
            self.drop(1);
        }
        return n;
    }

    fn drop(self: *Utf8Joiner, count: usize) void {
        std.mem.copyForwards(u8, &self.held, self.held[count..self.len]);
        self.len -= count;
    }

    fn promising(bytes: []const u8) bool {
        for (bytes[1..]) |byte| if (byte & 0xc0 != 0x80) return false;
        if (bytes.len < 2) return true;
        return switch (bytes[0]) {
            0xe0 => bytes[1] >= 0xa0,
            0xed => bytes[1] < 0xa0,
            0xf0 => bytes[1] >= 0x90,
            0xf4 => bytes[1] < 0x90,
            else => true,
        };
    }
};

/// Tells reasoning from the answer. A marker counts where the chat template
/// puts it: <think> before anything else, and the first </think> after it.
/// Anywhere later the same characters are text. The markers, and the
/// newlines right after one, are not passed on.
pub const ReasoningSplitter = struct {
    pub const open = "<think>";
    pub const close = "</think>";
    const max_space = 32;

    state: enum { start, reasoning, answer },
    matched: usize = 0,
    space: [max_space]u8 = undefined,
    space_len: usize = 0,
    after_marker: bool,

    /// Reasoning always comes before text.
    pub const Parts = struct { reasoning: []const u8, text: []const u8 };

    /// `reasoning`: the prompt already ends inside <think>.
    pub fn init(reasoning: bool) ReasoningSplitter {
        return .{ .state = if (reasoning) .reasoning else .start, .after_marker = reasoning };
    }

    /// `out` must hold what is pushed and 40 bytes more.
    pub fn push(self: *ReasoningSplitter, bytes: []const u8, out: []u8) error{Full}!Parts {
        if (out.len < bytes.len + max_space + close.len) return error.Full;
        var w: Out = .{ .out = out };
        for (bytes) |byte| self.feed(byte, &w);
        return w.parts();
    }

    /// No more text: what was held back in case it began a marker.
    pub fn finish(self: *ReasoningSplitter, out: []u8) error{Full}!Parts {
        if (out.len < max_space + close.len) return error.Full;
        var w: Out = .{ .out = out };
        self.release(&w);
        return w.parts();
    }

    const Out = struct {
        out: []u8,
        n: usize = 0,
        text_from: ?usize = null,
        fn put(self: *Out, bytes: []const u8, answer: bool) void {
            if (answer and self.text_from == null) self.text_from = self.n;
            @memcpy(self.out[self.n..][0..bytes.len], bytes);
            self.n += bytes.len;
        }
        fn parts(self: *const Out) Parts {
            const middle = self.text_from orelse self.n;
            return .{ .reasoning = self.out[0..middle], .text = self.out[middle..self.n] };
        }
    };

    fn release(self: *ReasoningSplitter, w: *Out) void {
        switch (self.state) {
            .start => {
                if (self.space_len == 0 and self.matched == 0) return;
                w.put(self.space[0..self.space_len], true);
                w.put(open[0..self.matched], true);
                self.space_len = 0;
                self.state = .answer;
            },
            .reasoning => if (self.matched != 0) w.put(close[0..self.matched], false),
            .answer => {},
        }
        self.matched = 0;
    }

    fn feed(self: *ReasoningSplitter, c: u8, w: *Out) void {
        if (self.after_marker and self.matched == 0) {
            if (c == '\n' or c == '\r') return;
        }
        const marker: []const u8 = switch (self.state) {
            .start => open,
            .reasoning => close,
            .answer => {
                self.after_marker = false;
                return w.put(&.{c}, true);
            },
        };
        if (self.matched != 0 and c != marker[self.matched]) {
            self.after_marker = false;
            self.release(w);
            if (self.state == .answer) return w.put(&.{c}, true);
        }
        if (c == marker[self.matched]) {
            self.matched += 1;
            if (self.matched < marker.len) return;
            self.matched = 0;
            self.space_len = 0;
            self.after_marker = true;
            self.state = if (self.state == .start) .reasoning else .answer;
            return;
        }
        if (self.state == .start) {
            if (std.ascii.isWhitespace(c) and self.space_len < max_space) {
                self.space[self.space_len] = c;
                self.space_len += 1;
                return;
            }
            self.release(w);
            self.state = .answer;
            return w.put(&.{c}, true);
        }
        self.after_marker = false;
        w.put(&.{c}, false);
    }
};

/// Finds stop strings in text that arrives in pieces. Text that may begin
/// one is held back until it is clear.
pub const StopFinder = struct {
    stops: [max_stops][max_stop_bytes]u8 = undefined,
    lens: [max_stops]usize = undefined,
    count: usize = 0,
    held: [max_stop_bytes]u8 = undefined,
    held_len: usize = 0,

    pub const Found = struct { text: []const u8, stopped: bool };

    pub fn init(self: *StopFinder, stops: []const []const u8) error{Full}!void {
        self.count = 0;
        self.held_len = 0;
        if (stops.len > max_stops) return error.Full;
        for (stops, 0..) |stop, i| {
            if (stop.len == 0 or stop.len > max_stop_bytes) return error.Full;
            @memcpy(self.stops[i][0..stop.len], stop);
            self.lens[i] = stop.len;
        }
        self.count = stops.len;
    }

    /// `out` must hold what is pushed and `max_stop_bytes` more. After
    /// `stopped`, the stop string and what follows it are gone.
    pub fn push(self: *StopFinder, bytes: []const u8, out: []u8) error{Full}!Found {
        const total = self.held_len + bytes.len;
        if (out.len < total) return error.Full;
        @memcpy(out[0..self.held_len], self.held[0..self.held_len]);
        @memcpy(out[self.held_len..total], bytes);
        const seen = out[0..total];
        self.held_len = 0;
        var first: ?usize = null;
        for (self.stops[0..self.count], self.lens[0..self.count]) |*stop, len| {
            const at = std.mem.indexOf(u8, seen, stop[0..len]) orelse continue;
            if (first == null or at < first.?) first = at;
        }
        if (first) |at| return .{ .text = seen[0..at], .stopped = true };
        var keep: usize = 0;
        for (self.stops[0..self.count], self.lens[0..self.count]) |*stop, len| {
            var n = @min(len - 1, total);
            while (n > keep) : (n -= 1) {
                if (std.mem.endsWith(u8, seen, stop[0..n])) {
                    keep = n;
                    break;
                }
            }
        }
        @memcpy(self.held[0..keep], seen[total - keep ..]);
        self.held_len = keep;
        return .{ .text = seen[0 .. total - keep], .stopped = false };
    }

    pub fn finish(self: *StopFinder) []const u8 {
        defer self.held_len = 0;
        return self.held[0..self.held_len];
    }
};
