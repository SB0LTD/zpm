//! Learning to decide: of the options that come with a question the model
//! gives each a probability, in one pass, and writes nothing.
//!
//! The options stand in the text behind letters. What the model would say
//! next is looked at for these letters alone, and the loss is the cross
//! entropy over them. The probabilities are made honest at the end with one
//! number for each type of question, a temperature (Guo et al. 2017), found
//! on rows held out. The files are described in sbai's docs/ui/TRAINING.md,
//! "Decision models: the files".
const std = @import("std");
const json = @import("json.sig");
const Json = json.Value;
const jinja = @import("jinja.sig");
const model = @import("model.sig");
const words = @import("words.sig");
const Memory = @import("memory.sig").Memory;

pub const letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";
pub const most = letters.len;
const most_levels = 10;
/// Beside a result, so that everybody knows what it is.
pub const note = "sbai-decision.json";
pub const templates = "additional_chat_templates";
pub const template_file = templates ++ "/systemone.jinja";

pub const Type = enum { choice, score, noul };
const levels = " The levels go from lowest to highest.";
const last_line = "Answer with the letter of the best option.";

/// A question as it stands in the rows or in the settings.
pub const Question = struct {
    type: Type = .choice,
    instructions: Json = .{},
    criteria: Json = .{},

    /// What `v` does not say is taken from `usual`.
    pub fn read(v: Json, usual: ?*const Question) ?Question {
        var q: Question = if (usual) |u| u.* else .{};
        const kind = v.get("type");
        if (kind.there()) q.type = std.meta.stringToEnum(Type, kind.word()) orelse return null;
        if (v.get("instructions").there()) q.instructions = v.get("instructions");
        if (v.get("criteria").there()) q.criteria = v.get("criteria");
        return q;
    }
    /// Of the settings. `options` has one after the other, with `;` or an end
    /// of line between them: a name, or `name: what it means`.
    pub fn told(memory: *Memory, kind: Type, instructions: []const u8, options: []const u8) error{ NotEnoughMemory, BadOptions }!Question {
        const Escaped = @import("run_parts.sig").Escaped;
        const room = try memory.take(u8, 6 * (instructions.len + options.len) + 8 * most + 64);
        var w: std.Io.Writer = .fixed(room);
        var q: Question = .{ .type = kind };
        if (std.mem.trim(u8, instructions, " \t\r\n").len > 0) {
            w.print("\"{f}\"", .{Escaped{ .text = instructions }}) catch return error.BadOptions;
            q.instructions = .{ .raw = w.buffered() };
        }
        const from = w.buffered().len;
        w.writeByte(if (kind == .score) '[' else '{') catch return error.BadOptions;
        var n: usize = 0;
        var it = std.mem.tokenizeAny(u8, options, ";\r\n");
        while (it.next()) |x| {
            const s = std.mem.trim(u8, x, " \t");
            if (s.len == 0) continue;
            if (n == most) return error.BadOptions;
            if (n > 0) w.writeByte(',') catch return error.BadOptions;
            n += 1;
            if (kind == .score) {
                w.print("\"{f}\"", .{Escaped{ .text = s }}) catch return error.BadOptions;
                continue;
            }
            const cut = std.mem.indexOf(u8, s, ": ") orelse s.len;
            var name = std.mem.trim(u8, s[0..cut], " \t");
            const means = if (cut < s.len) std.mem.trim(u8, s[cut + 2 ..], " \t") else "";
            if (name.len == 0) return error.BadOptions;
            if (kind == .noul) name = if (std.ascii.eqlIgnoreCase(name, "yes") or std.ascii.eqlIgnoreCase(name, "true")) "true" else if (std.ascii.eqlIgnoreCase(name, "no") or std.ascii.eqlIgnoreCase(name, "false")) "false" else return error.BadOptions;
            w.print("\"{f}\":", .{Escaped{ .text = name }}) catch return error.BadOptions;
            if (means.len == 0) w.writeAll("null") catch return error.BadOptions else w.print("\"{f}\"", .{Escaped{ .text = means }}) catch return error.BadOptions;
        }
        w.writeByte(if (kind == .score) ']' else '}') catch return error.BadOptions;
        if (n == 0) return q;
        if ((kind != .noul and n < 2) or (kind == .score and n > most_levels)) return error.BadOptions;
        q.criteria = .{ .raw = w.buffered()[from..] };
        return q;
    }
    /// The answers that these rows give, each once, in their order: the
    /// options when nobody names any.
    pub fn found(memory: *Memory, text: []const u8) error{ NotEnoughMemory, TooManyOptions }!Json {
        var list: [most][]const u8 = undefined;
        var n: usize = 0;
        var size: usize = 2;
        var lines = std.mem.tokenizeAny(u8, text, "\r\n");
        while (lines.next()) |l| {
            const v = Json.parse(l);
            const a = v.get("answer");
            if (!a.there() or a.isObject() or a.isArray() or v.get("criteria").there() or (v.get("type").there() and !v.get("type").is("choice"))) continue;
            const raw = if (a.isString()) a.word() else a.raw;
            if (std.mem.trim(u8, raw, " \t").len == 0) continue;
            for (list[0..n]) |x| {
                if (std.mem.eql(u8, x, raw)) break;
            } else {
                if (n == most) return error.TooManyOptions;
                list[n] = raw;
                n += 1;
                size += raw.len + 3;
            }
        }
        if (n < 2) return .{};
        const room = try memory.take(u8, size);
        var w: std.Io.Writer = .fixed(room);
        for (list[0..n], 0..) |x, i| w.print("{s}\"{s}\"", .{ if (i == 0) "[" else ",", x }) catch unreachable;
        w.writeByte(']') catch unreachable;
        return .{ .raw = w.buffered() };
    }
    /// As the API takes it.
    pub fn write(q: *const Question, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{{\"type\":\"{t}\",\"instructions\":{s},\"criteria\":", .{ q.type, q.instructions.raw });
        if (q.type != .choice or !q.criteria.isArray()) return w.print("{s}}}", .{if (q.criteria.there()) q.criteria.raw else "null"});
        var it = q.criteria.items();
        var before: []const u8 = "{";
        while (it.next()) |x| : (before = ",") try w.print("{s}{s}:null", .{ before, x.raw });
        try w.writeAll("}}");
    }
    pub fn same(a: *const Question, b: *const Question) bool {
        return a.type == b.type and std.mem.eql(u8, a.instructions.raw, b.instructions.raw) and std.mem.eql(u8, a.criteria.raw, b.criteria.raw);
    }
};
/// Of a row: how many options it has, and the place of the right one.
pub const Choice = struct { type: Type, options: u8, right: u8 };

/// What the model's own chat template puts around a question.
pub const Frame = struct {
    before: []const u8 = "",
    after: []const u8 = "",
    /// The token of each letter.
    tokens: [most]u32 = undefined,

    const place = "@@sbai-question@@";

    pub fn init(memory: *Memory, w: *const words.Words, template: *const jinja.Template) !Frame {
        var f: Frame = .{};
        for (&f.tokens, 0..) |*to, i| {
            var got: [64]u32 = undefined;
            if (try w.encode(letters[i..][0..1], &got, 0) != 1) return error.LettersSplit;
            to.* = got[0];
        }
        // A model without a template is asked as it is.
        if (w.template.len == 0) {
            f.before = if (w.begins) w.bos_text else "";
            f.after = "\n";
            return f;
        }
        const size = 256 << 10;
        const room = &(try memory.take(jinja.Room, 1))[0];
        room.* = .{ .bytes = try memory.take(u8, size), .marks = try memory.take(u8, size), .out = try memory.take(u8, size), .out_marks = try memory.take(u8, size) };
        const text = (try room.render(template, &.{ .messages = &.{.{ .role = "user", .content = place }}, .ask = true, .bos = w.bos_text, .eos = w.eos_text })).text;
        const at = std.mem.indexOf(u8, text, place) orelse return error.TemplateRefused;
        if (std.mem.indexOfPos(u8, text, at + 1, place) != null) return error.TemplateRefused;
        f.before = text[0..at];
        const rest = text[at + place.len ..];
        // It decides without thinking first.
        const thinks = std.mem.indexOf(u8, w.template, "<think>") != null and std.mem.indexOf(u8, w.template, "</think>") != null;
        const open = std.mem.trimEnd(u8, rest, " \r\n");
        if (!thinks or std.mem.endsWith(u8, open, "</think>")) {
            f.after = rest;
        } else {
            const opened = std.mem.endsWith(u8, open, "<think>");
            const to = try memory.take(u8, rest.len + 32);
            f.after = std.fmt.bufPrint(to, "{s}{s}", .{ if (opened) open else rest, if (opened) "\n\n</think>\n\n" else "<think>\n\n</think>\n\n" }) catch unreachable;
        }
        return f;
    }

    /// The template for others. In one line: what a template does with the
    /// ends of lines is not the same everywhere.
    pub fn write(f: *const Frame, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{{% set letters = '{s}' %}}", .{letters});
        try quoted(w, f.before);
        try w.writeAll("{{ state if state is string else state | tojson }}{{ '\\n\\nQuestion: ' }}{{ instructions if instructions is string else instructions | tojson }}" ++
            "{% if type == 'score' %}{{ '" ++ levels ++ "' }}{% endif %}{{ '\\nOptions:\\n' }}" ++
            "{% for o in options %}{{ letters[loop.index0] }}{{ ') ' }}" ++
            "{% if type == 'noul' %}{% if o.key == 'true' %}{{ 'yes' }}{% else %}{{ 'no' }}{% endif %}{% else %}{{ o.key }}{% endif %}" ++
            "{% if o.description %}{{ ': ' }}{{ o.description if o.description is string else o.description | tojson }}{% endif %}{{ '\\n' }}{% endfor %}" ++
            "{{ '" ++ last_line ++ "' }}");
        try quoted(w, f.after);
    }
    fn quoted(w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
        if (s.len == 0) return;
        try w.writeAll("{{ '");
        for (s) |c| switch (c) {
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            '\\', '\'' => try w.print("\\{c}", .{c}),
            else => try w.writeByte(c),
        };
        try w.writeAll("' }}");
    }
};

pub const Bad = error{ BadRow, TextTooLong };
/// The text of a row, as the template makes it. `order` shuffles the options
/// of a choice.
pub fn put(f: *const Frame, w: *std.Io.Writer, q: *const Question, state: Json, answer: Json, order: ?u64) Bad!Choice {
    return putAll(f, w, q, state, answer, order) catch |e| if (e == error.WriteFailed) error.TextTooLong else @as(Bad, @errorCast(e));
}
fn putAll(f: *const Frame, w: *std.Io.Writer, q: *const Question, state: Json, answer: Json, order: ?u64) (Bad || std.Io.Writer.Error)!Choice {
    if (!state.there() or !q.instructions.there()) return error.BadRow;
    // Keys and descriptions, as they stand in the JSON.
    var keys: [most]Json = undefined;
    var told: [most]Json = @splat(.{});
    var n: usize = 0;
    switch (q.type) {
        .choice => {
            var it = q.criteria.members();
            while (it.next()) |m| : (n += 1) {
                if (n == most or m.key.raw.len <= 2) return error.BadRow;
                keys[n] = m.key;
                told[n] = plain(m.value);
            }
            // Options without descriptions may also come as a list.
            var list = q.criteria.items();
            while (list.next()) |x| : (n += 1) {
                if (n == most or !x.isString() or x.raw.len <= 2) return error.BadRow;
                keys[n] = x;
            }
        },
        .score => {
            var it = q.criteria.items();
            while (it.next()) |x| : (n += 1) {
                if (n == most_levels) return error.BadRow;
                told[n] = plain(x);
            }
        },
        .noul => {
            n = 2;
            told[0] = plain(q.criteria.get("true"));
            told[1] = plain(q.criteria.get("false"));
        },
    }
    if (n < 2) return error.BadRow;
    const right = try rightOf(q.type, keys[0..n], answer);
    var places: [most]u8 = undefined;
    for (places[0..n], 0..) |*p, i| p.* = @intCast(i);
    if (order) |key| if (q.type == .choice) @import("random.sig").shuffle(u8, key, places[0..n]);

    try w.writeAll(f.before);
    try value(w, state);
    try w.writeAll("\n\nQuestion: ");
    try value(w, q.instructions);
    if (q.type == .score) try w.writeAll(levels);
    try w.writeAll("\nOptions:\n");
    var at: usize = 0;
    for (places[0..n], 0..) |i, shown| {
        if (i == right) at = shown;
        try w.print("{c}) ", .{letters[shown]});
        switch (q.type) {
            .choice => try value(w, keys[i]),
            .score => try w.print("{d}", .{i}),
            .noul => try w.writeAll(if (i == 0) "yes" else "no"),
        }
        if (told[i].there()) {
            try w.writeAll(": ");
            try value(w, told[i]);
        }
        try w.writeByte('\n');
    }
    try w.writeAll(last_line);
    try w.writeAll(f.after);
    return .{ .type = q.type, .options = @intCast(n), .right = @intCast(at) };
}
/// Nothing for what the template takes for nothing.
fn plain(v: Json) Json {
    for ([_][]const u8{ "null", "\"\"", "{}", "[]", "false", "0" }) |x| if (std.mem.eql(u8, v.raw, x)) return .{};
    return v;
}
fn rightOf(kind: Type, keys: []const Json, answer: Json) Bad!usize {
    var a: [512]u8 = undefined;
    var b: [512]u8 = undefined;
    const said = std.mem.trim(u8, if (answer.isString()) answer.text(&a) catch return error.BadRow else answer.raw, " \t\r\n");
    if (said.len == 0) return error.BadRow;
    switch (kind) {
        .choice => {
            for (keys, 0..) |k, i| if (std.mem.eql(u8, k.text(&b) catch continue, said)) return i;
            for (keys, 0..) |k, i| if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, k.text(&b) catch continue, " \t\r\n"), said)) return i;
            // Datasets often number the options.
            if (!answer.isString()) {
                const which = std.fmt.parseInt(usize, said, 10) catch return error.BadRow;
                if (which < keys.len) return which;
            }
        },
        .score => {
            const level = std.fmt.parseInt(usize, said, 10) catch return error.BadRow;
            if (level < keys.len) return level;
        },
        .noul => for ([_][]const u8{ "true", "false", "yes", "no", "1", "0" }, 0..) |x, i| {
            if (std.ascii.eqlIgnoreCase(x, said)) return i % 2;
        },
    }
    return error.BadRow;
}
/// A text as it is; anything else as JSON with a space after each `,` and `:`.
fn value(w: *std.Io.Writer, v: Json) (Bad || std.Io.Writer.Error)!void {
    if (v.isString()) {
        const room = w.unusedCapacitySlice();
        const s = v.text(room) catch |e| return if (e == error.TextTooLong) error.TextTooLong else error.BadRow;
        if (s.ptr == room.ptr) w.advance(s.len) else try w.writeAll(s);
        return;
    }
    var inside = false;
    var i: usize = 0;
    while (i < v.raw.len) : (i += 1) {
        const c = v.raw[i];
        if (inside) {
            try w.writeByte(c);
            if (c == '\\' and i + 1 < v.raw.len) {
                i += 1;
                try w.writeByte(v.raw[i]);
            } else inside = c != '"';
        } else switch (c) {
            ' ', '\t', '\r', '\n' => {},
            ',', ':' => try w.print("{c} ", .{c}),
            else => {
                inside = c == '"';
                try w.writeByte(c);
            },
        }
    }
}

/// Sums over the rows of a step or an evaluation.
pub const Totals = struct {
    loss: f64 = 0,
    count: u64 = 0,
    right: u64 = 0,
    /// The probability of the right option.
    sure: f64 = 0,
};
/// Reads the answers off the vectors that the model makes at the end of each
/// row, and says how they should have been.
pub fn Head(comptime F: type) type {
    return struct {
        const Self = @This();
        width: usize,
        smoothing: f64 = 0,
        /// The row of the last matrix of each letter.
        rows: []F,
        vectors: []F,
        pulls: []F,
        /// Which row of the data each text of a line is, and what they hold.
        which: []const u32 = &.{},
        choices: []const Choice = &.{},
        totals: Totals = .{},
        /// Kept of the rows held out, `most` for each. Null: not wanted.
        kept: ?[]f32 = null,

        /// For lines of up to `texts` texts.
        pub fn init(memory: *Memory, width: usize, texts: usize) !Self {
            return .{ .width = width, .rows = try memory.take(F, most * width), .vectors = try memory.take(F, texts * width), .pulls = try memory.take(F, texts * width) };
        }
        pub fn reader(h: *Self) model.Reader(F) {
            return .{ .context = h, .vectors = h.vectors, .pulls = h.pulls, .weigh = learn };
        }
        fn learn(raw: *anyopaque, n: usize) void {
            weigh(@ptrCast(@alignCast(raw)), n, true);
        }
        /// Adds the first `n` texts to the totals; with `learns` the pulls on
        /// their vectors are worked out.
        pub fn weigh(h: *Self, n: usize, learns: bool) void {
            const w = h.width;
            for (h.which[0..n], 0..) |row, i| {
                const c = h.choices[row];
                const x = h.vectors[i * w ..][0..w];
                var scores: [most]f64 = undefined;
                for (scores[0..c.options], 0..) |*s, k| {
                    var sum: f64 = 0;
                    for (h.rows[k * w ..][0..w], x) |a, b| sum += @as(f64, a) * b;
                    s.* = sum;
                }
                if (h.kept) |all| for (all[row * most ..][0..c.options], scores[0..c.options]) |*to, s| {
                    to.* = @floatCast(s);
                };
                var best: usize = 0;
                for (scores[0..c.options], 0..) |s, k| if (s > scores[best]) {
                    best = k;
                };
                spread(scores[0..c.options]);
                // `scores` are the logarithms of the probabilities now.
                const even = h.smoothing / @as(f64, @floatFromInt(c.options));
                h.totals.count += 1;
                h.totals.right += @intFromBool(best == c.right);
                h.totals.sure += @exp(scores[c.right]);
                h.totals.loss -= (1 - h.smoothing) * scores[c.right];
                if (h.smoothing > 0) for (scores[0..c.options]) |s| {
                    h.totals.loss -= even * s;
                };
                if (!learns) continue;
                const pull = h.pulls[i * w ..][0..w];
                @memset(pull, 0);
                for (scores[0..c.options], 0..) |s, k| {
                    const by: F = @floatCast(@exp(s) - even - if (k == c.right) 1 - h.smoothing else 0);
                    for (pull, h.rows[k * w ..][0..w]) |*to, a| to.* += by * a;
                }
            }
        }
    };
}
/// Turns scores into the logarithms of probabilities.
fn spread(scores: []f64) void {
    var top = -std.math.inf(f64);
    for (scores) |s| top = @max(top, s);
    var sum: f64 = 0;
    for (scores) |s| sum += @exp(s - top);
    const all = @log(sum);
    for (scores) |*s| s.* = s.* - top - all;
}

/// With fewer rows a temperature says nothing.
pub const least_rows = 20;
/// What the scores of these rows are divided by, so that the probabilities
/// come true on them: where the loss is lowest. Null: too few rows.
pub fn temperature(kind: Type, choices: []const Choice, kept: []const f32) ?f64 {
    var n: usize = 0;
    for (choices) |*c| n += @intFromBool(c.type == kind);
    if (n < least_rows) return null;
    // The loss has one lowest place over the inverse, and so over its
    // logarithm.
    var low: f64 = @log(0.5);
    var high: f64 = @log(10.0);
    const part = (@sqrt(5.0) - 1.0) / 2.0;
    var a = high - part * (high - low);
    var b = low + part * (high - low);
    var at_a = lossAt(kind, choices, kept, a);
    var at_b = lossAt(kind, choices, kept, b);
    for (0..40) |_| {
        if (at_a < at_b) {
            high = b;
            b = a;
            at_b = at_a;
            a = high - part * (high - low);
            at_a = lossAt(kind, choices, kept, a);
        } else {
            low = a;
            a = b;
            at_a = at_b;
            b = low + part * (high - low);
            at_b = lossAt(kind, choices, kept, b);
        }
    }
    return @exp((low + high) / 2);
}
fn lossAt(kind: Type, choices: []const Choice, kept: []const f32, log_t: f64) f64 {
    const by = @exp(-log_t);
    var loss: f64 = 0;
    for (choices, 0..) |*c, i| {
        if (c.type != kind) continue;
        var scores: [most]f64 = undefined;
        for (scores[0..c.options], kept[i * most ..][0..c.options]) |*s, x| s.* = x * by;
        spread(scores[0..c.options]);
        loss -= scores[c.right];
    }
    return loss;
}

test "decisions: the text of each type, and rows that cannot be used" {
    const t = std.testing;
    const f: Frame = .{ .before = "<u>", .after = "<m>\n" };
    var b: [600]u8 = undefined;
    const S = struct {
        fn text(frame: *const Frame, room: []u8, question: []const u8, state: []const u8, answer: []const u8, want: Choice) ![]const u8 {
            var w: std.Io.Writer = .fixed(room);
            const q = Question.read(.parse(question), null) orelse return error.BadRow;
            const got = try put(frame, &w, &q, .parse(state), .parse(answer), null);
            try std.testing.expectEqual(want, got);
            return w.buffered();
        }
    };
    try t.expectEqualStrings("<u>a \"b\"\n\nQuestion: Who?\nOptions:\nA) x\nB) y: Not {\"k\": [1, \"a:b\"]}\nAnswer with the letter of the best option.<m>\n", try S.text(&f, &b, "{\"type\":\"choice\",\"instructions\":\"Who?\",\"criteria\":{\"x\":null,\"y\":\"Not {\\\"k\\\": [1, \\\"a:b\\\"]}\"}}", "\"a \\\"b\\\"\"", "\"y\"", .{ .type = .choice, .options = 2, .right = 1 }));
    try t.expectEqualStrings("<u>{\"k\": [1, \"a:b\"]}\n\nQuestion: How? The levels go from lowest to highest.\nOptions:\nA) 0: bad\nB) 1: good\nAnswer with the letter of the best option.<m>\n", try S.text(&f, &b, "{\"type\":\"score\",\"instructions\":\"How?\",\"criteria\":[\"bad\",\"good\"]}", "{\"k\" :[1,\"a:b\"]}", "1", .{ .type = .score, .options = 2, .right = 1 }));
    try t.expectEqualStrings("<u>s\n\nQuestion: So?\nOptions:\nA) yes: it is\nB) no\nAnswer with the letter of the best option.<m>\n", try S.text(&f, &b, "{\"type\":\"noul\",\"instructions\":\"So?\",\"criteria\":{\"true\":\"it is\"}}", "\"s\"", "false", .{ .type = .noul, .options = 2, .right = 1 }));
    const two = "{\"instructions\":\"q\",\"criteria\":[\"x\",\"y\"]}";
    try t.expectError(error.BadRow, S.text(&f, &b, two, "\"s\"", "\"z\"", undefined));
    try t.expectError(error.BadRow, S.text(&f, &b, two, "", "\"x\"", undefined));
    try t.expectError(error.BadRow, S.text(&f, &b, "{\"instructions\":\"q\",\"criteria\":[\"x\"]}", "\"s\"", "\"x\"", undefined));
    try t.expectError(error.TextTooLong, S.text(&f, b[0..40], two, "\"s\"", "\"x\"", undefined));
    // A number counts the options, and the settings may hold the question.
    const S2 = struct {
        var memory: Memory = .{};
    };
    defer S2.memory.close();
    const set = try Question.told(&S2.memory, .choice, "Which \"x\"?", " a: one, two ;b;\n");
    try t.expectEqualStrings("{\"a\":\"one, two\",\"b\":null}", set.criteria.raw);
    try t.expectEqualStrings("\"Which \\\"x\\\"?\"", set.instructions.raw);
    var to: std.Io.Writer = .fixed(&b);
    try t.expectEqual(1, (try put(&f, &to, &set, .parse("\"s\""), .parse("1"), null)).right);
    try t.expectEqualStrings("[\"low\",\"high: 9\"]", (try Question.told(&S2.memory, .score, "", "low; high: 9")).criteria.raw);
    try t.expectEqualStrings("{\"false\":\"it is not\"}", (try Question.told(&S2.memory, .noul, "q", "No: it is not")).criteria.raw);
    try t.expectError(error.BadOptions, Question.told(&S2.memory, .noul, "q", "maybe"));
    try t.expectError(error.BadOptions, Question.told(&S2.memory, .choice, "q", "one"));
    try t.expect(!(try Question.told(&S2.memory, .choice, "q", " ; ")).criteria.there());
    try t.expectEqualStrings("[\"y\",\"2\"]", (try Question.found(&S2.memory, "{\"answer\":\"y\"}\n{\"answer\":2}\n{\"answer\":\"y\"}\n{}\n{\"answer\":\"z\",\"criteria\":[\"z\",\"y\"]}\n")).raw);
    // In another order the right one is still the right one.
    const q = Question.read(.parse("{\"instructions\":\"q\",\"criteria\":[\"one\",\"two\",\"three\",\"four\"]}"), null).?;
    var moved = false;
    for (0..8) |key| {
        var w: std.Io.Writer = .fixed(&b);
        const c = try put(&f, &w, &q, .parse("\"s\""), .parse("\"three\""), key);
        var line: [16]u8 = undefined;
        try t.expect(std.mem.indexOf(u8, w.buffered(), try std.fmt.bufPrint(&line, "\n{c}) three\n", .{letters[c.right]})) != null);
        moved = moved or c.right != 2;
    }
    try t.expect(moved);
}
test "decisions: gradients of the head and of a whole model" {
    const model_test = @import("model_test.sig");
    const random = @import("random.sig");
    const t = std.testing;
    const S = struct {
        var b: model_test.Build(f64) = undefined;
        var head: Head(f64) = undefined;
    };
    for ([_]model_test.Case{ .{ .shape = model_test.base }, .{ .shape = model_test.base, .full = false, .adapter = true, .learn = .{ .scale = 1, .dropout = 0.2, .key = 3 } } }) |c| {
        S.b = .{};
        try S.b.pool.start(3);
        defer S.b.pool.stop();
        defer S.b.memory.close();
        try S.b.make(c);
        const m = &S.b.m;
        const tokens = [_]u32{ 3, 7, 9, 8, 1, 5, 30, 22 };
        const targets = [_]i32{ -1, -1, 0, -1, -1, -1, -1, 1 };
        const line: model.Line = .{ .tokens = &tokens, .targets = &targets, .segments = &.{ .{ .start = 0, .end = 3 }, .{ .start = 3, .end = 8 } } };
        S.head = try .init(&S.b.memory, m.shape.width, 2);
        S.head.smoothing = 0.1;
        for (0..most) |k| m.lastRow(@intCast(k % m.shape.vocab), S.head.rows[k * m.shape.width ..][0..m.shape.width]);
        S.head.which = &.{ 1, 0 };
        S.head.choices = &.{ .{ .type = .choice, .options = 5, .right = 4 }, .{ .type = .noul, .options = 2, .right = 0 } };
        const by = S.head.reader();
        for (m.params) |*p| @memset(p.g, 0);
        try m.trainRead(&line, &c.learn, &by);
        for (m.params, 0..) |*p, i| {
            if (c.full and i == m.out.param) {
                for (p.g) |x| try t.expectEqual(0, x);
                continue;
            }
            for (0..4) |k| {
                const at: usize = @intCast(random.mix(i, k) % p.w.len);
                const old = p.w[at];
                const want_g = p.g[at];
                var both: [2]f64 = undefined;
                for (&both, [_]f64{ 1e-5, -1e-5 }) |*o, h| {
                    p.w[at] = old + h;
                    S.head.totals = .{};
                    try m.vectors(&line, &c.learn, S.head.vectors);
                    S.head.weigh(2, false);
                    o.* = S.head.totals.loss;
                }
                p.w[at] = old;
                const want = (both[0] - both[1]) / 2e-5;
                if (@abs(want - want_g) > 1e-8 + 1e-6 * @abs(want)) {
                    std.debug.print("{s} {d} [{d}]: {d} by differences, {d} by hand\n", .{ p.name, i, at, want, want_g });
                    return error.WrongGradient;
                }
            }
        }
    }
}
test "decisions: the temperature that makes probabilities come true" {
    const t = std.testing;
    // Three of four are right, and the scores say so with 98 of 100.
    var choices: [40]Choice = undefined;
    var kept: [40 * most]f32 = undefined;
    for (&choices, 0..) |*c, i| {
        c.* = .{ .type = .noul, .options = 2, .right = @intFromBool(i % 4 == 0) };
        kept[i * most] = 4;
        kept[i * most + 1] = 0;
    }
    // 4 / T = ln 3.
    try t.expectApproxEqAbs(4.0 / @log(3.0), temperature(.noul, &choices, &kept).?, 1e-3);
    try t.expectEqual(null, temperature(.score, &choices, &kept));
}
