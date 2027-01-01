//! Questions with given answers: a small language model reads a state, a
//! question and the options once, and the scores of one token for each option
//! become its probability. Nothing is written.
//!
//! Two kinds of models. One made here, or like it, says "openjev" in its file
//! and brings the template of the text; its options are letters (sbai's
//! docs/ui/TRAINING.md, "Decision models: the files"). Bosun has 255 tokens of
//! its own for options and wants its text as JSON.
const std = @import("std");
const train = @import("train");
const protocol = @import("engine_protocol");
const engine = @import("engine.sig");
const chat = @import("chat.sig");
const Row = @import("decoder.sig").Row;
const Value = train.json.Value;

pub const most_options = 255;
pub const most_questions = 64;
pub const most_body = 512 << 10;
const letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";
const most_members = 2048;
const most_key = 1024;

pub const Type = enum { choice, score, noul };
const Option = struct { key: []const u8, about: ?[]const u8 };
const Sink = chat.TokenSink(engine.Codec, chat.NoOwnTokens);
/// The request can not be answered: `why` says it to whoever asked.
pub const Refused = error{Refused};

/// A few megabytes: static.
pub const Decider = struct {
    e: *engine.Engine,
    codec: engine.Codec,
    way: enum { letters, bosun },
    template: []const u8,
    /// The template turns "true" and "false" into words itself.
    says_yes: bool,
    heat: [3]f64,
    signs: [most_options]u32,
    most: usize,

    options: [most_options]Option,
    count: usize,
    /// Texts of the request without their escapes.
    texts: [2 * most_body]u8,
    texts_len: usize,
    loose: [most_body]u8,
    joined: [2 * most_body]u8,
    tokens: [1 << 16]u32,
    /// What the model's memory holds from the question before.
    held: [1 << 16]u32,
    held_len: usize,
    file: [64 << 10]u8,
    template_file: [64 << 10]u8,

    reason: [400]u8,
    why: []const u8,
    /// Tokens read for the last request, those found again with them.
    read: usize,

    fn no(d: *Decider, comptime format: []const u8, args: anytype) Refused {
        d.why = std.fmt.bufPrint(&d.reason, format, args) catch "The request can not be answered.";
        return error.Refused;
    }

    /// `e` is loaded from `path`. Refused: it is no such model.
    pub fn open(d: *Decider, io: std.Io, e: *engine.Engine, path: []const u8) Refused!void {
        const m = &e.model;
        d.e = e;
        d.codec = .{ .text = &e.text };
        d.heat = @splat(1);
        d.held_len = 0;
        d.why = "";
        d.says_yes = false;
        d.most = 0;
        var b: [200]u8 = undefined;
        const Of = struct {
            fn name(out: []u8, arch: []const u8, what: []const u8) []const u8 {
                return std.fmt.bufPrint(out, "{s}.decision.{s}", .{ arch, what }) catch "";
            }
        };
        if (m.text(Of.name(&b, m.family.name, "type"))) |kind| {
            try d.known(kind);
            inline for (@typeInfo(Type).@"enum".field_names, 0..) |name, i| {
                if (m.key(Of.name(&b, m.family.name, "temperature." ++ name))) |k| try d.warm(i, k.float());
            }
            d.template = m.text("tokenizer.chat_template.systemone") orelse return d.no("The file has no template for decisions.", .{});
            return d.useLetters();
        }
        var place: [4096]u8 = undefined;
        const dir = std.Io.Dir.cwd();
        if (@import("folder.sig").isOne(path)) {
            const at = std.fmt.bufPrint(&place, "{s}/sbai-decision.json", .{path}) catch return d.no("The path is too long.", .{});
            if (dir.readFile(io, at, &d.file)) |all| {
                const facts = Value.parse(all);
                try d.known(facts.get("type").word());
                inline for (@typeInfo(Type).@"enum".field_names, 0..) |name, i| {
                    const x = facts.get("temperature").get(name);
                    if (x.there()) try d.warm(i, x.float());
                }
                const other = std.fmt.bufPrint(&place, "{s}/additional_chat_templates/systemone.jinja", .{path}) catch return d.no("The path is too long.", .{});
                d.template = dir.readFile(io, other, &d.template_file) catch return d.no("The folder has no template for decisions.", .{});
                if (d.template.len == d.template_file.len) return d.no("The template for decisions is too long.", .{});
                return d.useLetters();
            } else |_| {}
        }
        d.way = .bosun;
        for (&d.signs, 0..) |*to, i| {
            to.* = e.text.special(std.fmt.bufPrint(&b, "<|decision_{d:0>3}|>", .{i}) catch unreachable) orelse
                return d.no("This is not a decision model.", .{});
        }
        d.most = most_options;
    }
    fn known(d: *Decider, kind: []const u8) Refused!void {
        if (!std.mem.eql(u8, kind, "openjev")) return d.no("This model decides in the way \"{s}\", which is not known here.", .{kind[0..@min(kind.len, 60)]});
    }
    fn warm(d: *Decider, i: usize, x: ?f64) Refused!void {
        const t = x orelse 0;
        if (!(t > 0 and t < 1000)) return d.no("The model's temperatures are damaged.", .{});
        d.heat[i] = t;
    }
    fn useLetters(d: *Decider) Refused!void {
        d.way = .letters;
        for (letters, 0..) |c, i| {
            d.signs[i] = for (d.e.text.texts, 0..) |t, id| {
                if (t.len == 1 and t[0] == c) break @intCast(id);
            } else break;
            d.most = i + 1;
        }
        if (d.most < 2) return d.no("The model has no tokens for letters.", .{});
        // Also shows whether the template can be used at all.
        d.options[0] = .{ .key = "true", .about = null };
        d.options[1] = .{ .key = "false", .about = null };
        d.count = 2;
        d.says_yes = true;
        const got = try d.fill(.noul, "s", "q");
        d.says_yes = std.mem.find(u8, got.text, "true") == null;
    }

    // ── The request ─────────────────────────────────────────────────────

    /// The inside of the answer's object, `answers` and `usage`, goes to `to`.
    pub fn answer(d: *Decider, body: []const u8, to: *std.Io.Writer) (Refused || error{ EngineFailed, WriteFailed })!void {
        d.why = "";
        d.read = 0;
        if (body.len > most_body) return d.no("The request is longer than 512 KB.", .{});
        if (!protocol.validObject(body)) return d.no("The request is not a JSON object.", .{});
        const all = Value.parse(body);
        const given = all.get("state");
        if (!given.there()) return d.no("There is no state to decide about.", .{});
        const questions = all.get("questions");
        if (!questions.isObject()) return d.no("questions must be an object that gives each question a name.", .{});
        d.texts_len = 0;
        const state = if (given.isString()) try d.text(given) else if (d.way == .bosun) given.raw else blk: {
            var w: std.Io.Writer = .fixed(d.texts[0..most_body]);
            d.put(given, Into{ .w = &w }, false, 0) catch return if (d.why.len > 0) error.Refused else d.no("The state is too long.", .{});
            d.texts_len = w.end;
            break :blk w.buffered();
        };
        const mark = d.texts_len;
        try to.writeAll("\"answers\":{");
        var it = questions.members();
        var n: usize = 0;
        while (it.next()) |m| : (n += 1) {
            if (n == most_questions) return d.no("At most 64 questions go into one request.", .{});
            d.texts_len = mark;
            if (n > 0) try to.writeAll(",");
            try quoted(Into{ .w = to }, try d.text(m.key));
            try to.writeAll(":");
            try d.one(m.value, given, state, to);
        }
        if (n == 0) return d.no("There is no question.", .{});
        try to.print("}},\"usage\":{{\"input_tokens\":{d},\"output_tokens\":0}}", .{d.read});
    }
    fn text(d: *Decider, v: Value) Refused![]const u8 {
        const t = v.text(d.texts[d.texts_len..]) catch return d.no("The request has a text that can not be read, or too much text.", .{});
        if (t.ptr == d.texts[d.texts_len..].ptr) d.texts_len += t.len;
        return t;
    }
    fn about(d: *Decider, v: Value) Refused!?[]const u8 {
        if (!v.there() or std.mem.eql(u8, v.raw, "null")) return null;
        if (!v.isString()) return d.no("The description of an option must be a text or null.", .{});
        return try d.text(v);
    }
    fn add(d: *Decider, key: []const u8, words: ?[]const u8) Refused!void {
        if (d.count == d.most) return d.no("This model takes at most {d} options.", .{d.most});
        d.options[d.count] = .{ .key = key, .about = words };
        d.count += 1;
    }
    const levels = [_][]const u8{ "0", "1", "2", "3", "4", "5", "6", "7", "8", "9" };

    fn one(d: *Decider, q: Value, given: Value, state: []const u8, to: *std.Io.Writer) !void {
        const kind = std.meta.stringToEnum(Type, q.get("type").word()) orelse return d.no("The type of a question is choice, score or noul.", .{});
        if (!q.get("instructions").isString()) return d.no("Each question needs instructions: what is asked.", .{});
        const ask = try d.text(q.get("instructions"));
        const criteria = q.get("criteria");
        d.count = 0;
        switch (kind) {
            .choice => {
                if (!criteria.isObject()) return d.no("The criteria of a choice are an object: each option with its description or null.", .{});
                var it = criteria.members();
                while (it.next()) |m| {
                    const key = try d.text(m.key);
                    if (key.len == 0) return d.no("An option needs a name.", .{});
                    for (d.options[0..d.count]) |o| if (std.mem.eql(u8, o.key, key)) return d.no("An option is there twice.", .{});
                    try d.add(key, try d.about(m.value));
                }
                if (d.count < 2) return d.no("A choice needs two options or more.", .{});
            },
            .score => {
                if (!criteria.isArray()) return d.no("The criteria of a score are a list of texts, the lowest first.", .{});
                var it = criteria.items();
                while (it.next()) |x| {
                    if (d.count == levels.len) return d.no("A score has at most 10 levels.", .{});
                    if (!x.isString()) return d.no("Each level of a score is a text.", .{});
                    try d.add(levels[d.count], try d.text(x));
                }
                if (d.count < 2) return d.no("A score needs two levels or more.", .{});
            },
            .noul => {
                if (criteria.there() and !criteria.isObject()) return d.no("The criteria of a yes or no question are an object with true and false.", .{});
                try d.add("true", try d.about(criteria.get("true")));
                try d.add("false", try d.about(criteria.get("false")));
            },
        }

        var sink: Sink = .{ .codec = &d.codec, .own = .{}, .out = &d.tokens, .text = &d.joined };
        const made: anyerror!void = switch (d.way) {
            .letters => d.asLetters(kind, state, ask, &sink),
            .bosun => d.asBosun(kind, given, state, ask, &sink),
        };
        made catch |err| return if (err == error.Refused) error.Refused else d.no("The state and the question are too long for this model.", .{});
        var p: [most_options]f64 = undefined;
        try d.weigh(sink.count, d.heat[@backingInt(kind)], p[0..d.count]);
        try d.tell(kind, p[0..d.count], to);
    }

    fn tell(d: *const Decider, kind: Type, p: []const f64, to: *std.Io.Writer) !void {
        var best: usize = 0;
        for (p, 0..) |x, i| if (x > p[best]) {
            best = i;
        };
        const out = Into{ .w = to };
        try to.print("{{\"type\":\"{s}\"", .{@tagName(kind)});
        switch (kind) {
            .noul => return to.print(",\"noul\":{d}}}", .{short(p[0])}),
            .choice => {
                try to.writeAll(",\"choice\":");
                try quoted(out, d.options[best].key);
            },
            .score => {
                var sum: f64 = 0;
                for (p, 0..) |x, i| sum += x * @as(f64, @floatFromInt(i));
                try to.print(",\"score\":{d},\"legend\":{{", .{short(sum)});
                for (d.options[0..p.len], 0..) |o, i| {
                    try to.print("{s}\"{d}\":", .{ if (i == 0) "" else ",", i });
                    try quoted(out, o.about orelse "");
                }
                try to.writeAll("}");
            },
        }
        try to.writeAll(",\"probabilities\":{");
        for (d.options[0..p.len], p, 0..) |o, x, i| {
            if (i > 0) try to.writeAll(",");
            try quoted(out, o.key);
            try to.print(":{d}", .{short(x)});
        }
        const even = 1 / @as(f64, @floatFromInt(p.len));
        try to.print("}},\"confidence\":{d}}}", .{short(@max(0, (p[best] - even) / (1 - even)))});
    }
    fn short(x: f64) f64 {
        return @round(x * 1e6) / 1e6;
    }

    // ── The text for the model ──────────────────────────────────────────

    /// The model's own template. The texts of the request are messages, so
    /// that nothing in them becomes one of the model's signs.
    fn fill(d: *Decider, kind: Type, state: []const u8, ask: []const u8) Refused!train.jinja.Room.Result {
        const c = &d.e.chat;
        var w: std.Io.Writer = .fixed(c.whole);
        var n: usize = 2;
        c.slots[0] = .{ .role = "", .content = state };
        c.slots[1] = .{ .role = "", .content = ask };
        d.head(kind, &w, &n) catch return d.no("The options are too long.", .{});
        c.template.read(w.buffered()) catch return d.no("The model's template for decisions can not be used: {s}", .{c.template.problem()});
        return c.room.render(&c.template, &.{ .messages = c.slots[0..n], .ask = true, .bos = c.bos, .eos = c.eos }) catch |err| {
            if (err == error.TextTooLong) return d.no("The state and the question are too long for this model.", .{});
            return d.no("The model's template for decisions can not be used: {s}", .{c.room.problem()});
        };
    }
    fn head(d: *Decider, kind: Type, w: *std.Io.Writer, n: *usize) error{WriteFailed}!void {
        const c = &d.e.chat;
        try w.print("{{% set type = '{s}' %}}{{% set state = messages[0].content %}}{{% set instructions = messages[1].content %}}{{% set options = [", .{@tagName(kind)});
        for (d.options[0..d.count], 0..) |o, i| {
            const key = if (kind != .noul or d.says_yes) o.key else if (i == 0) "yes" else "no";
            c.slots[n.*] = .{ .role = "", .content = key };
            try w.print("{{'key': messages[{d}].content, 'description': ", .{n.*});
            n.* += 1;
            if (o.about) |words| {
                c.slots[n.*] = .{ .role = "", .content = words };
                try w.print("messages[{d}].content}}, ", .{n.*});
                n.* += 1;
            } else try w.writeAll("none}, ");
        }
        try w.writeAll("] %}");
        try w.writeAll(d.template);
    }
    fn asLetters(d: *Decider, kind: Type, state: []const u8, ask: []const u8, sink: *Sink) !void {
        const got = try d.fill(kind, state, ask);
        var at: usize = 0;
        while (at < got.text.len) {
            const mark = got.marks[at];
            const end = std.mem.indexOfNonePos(u8, got.marks, at, &.{mark}) orelse got.text.len;
            if (mark == 0) try sink.literal(got.text[at..end]) else try sink.data(got.text[at..end]);
            at = end;
        }
        try sink.flush();
    }

    /// As its makers taught it: JSON without blanks, the keys in order.
    fn asBosun(d: *Decider, kind: Type, given: Value, state: []const u8, ask: []const u8, sink: *Sink) !void {
        try sink.literal("<|im_start|>system\nChoose exactly one supplied decision token. Return only that token. Do not explain the answer.<|im_end|>\n<|im_start|>user\n{\"question\":{\"criteria\":[");
        const bare = kind == .noul and d.options[0].about == null and d.options[1].about == null;
        for (d.options[0..d.count], 0..) |o, i| {
            var b: [64]u8 = undefined;
            try sink.data(if (i == 0) "[\"" else ",[\"");
            try sink.literal(std.fmt.bufPrint(&b, "<|decision_{d:0>3}|>", .{i}) catch unreachable);
            try sink.data(std.fmt.bufPrint(&b, "\",{d},", .{i}) catch unreachable);
            // A level's text stands in the place of its name.
            try quoted(sink, if (kind == .score) o.about orelse "" else o.key);
            try sink.data(",");
            try quoted(sink, if (bare) (if (i == 0) "yes" else "no") else if (kind == .score) "" else o.about orelse "");
            try sink.data("]");
        }
        try sink.data("],\"criteria_fields\":[\"t\",\"o\",\"n\",\"d\"],\"instructions\":");
        try quoted(sink, ask);
        try sink.data(",\"type\":\"");
        try sink.data(@tagName(kind));
        try sink.data("\"},\"schema\":\"bosun-decision-prompt-v3-stable-slots\",\"state\":");
        if (given.isString()) try quoted(sink, state) else try d.put(given, sink, true, 0);
        try sink.data("}");
        try sink.literal("<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n");
        try sink.flush();
    }

    /// A value as JSON again: as Python writes it, or without blanks and with
    /// the keys in order.
    fn put(d: *Decider, v: Value, to: anytype, sorted: bool, depth: usize) anyerror!void {
        if (depth > 40) return d.no("The state is nested too deeply.", .{});
        if (v.isArray()) {
            try to.data("[");
            var it = v.items();
            var n: usize = 0;
            while (it.next()) |x| : (n += 1) {
                if (n > 0) try to.data(if (sorted) "," else ", ");
                try d.put(x, to, sorted, depth + 1);
            }
            return to.data("]");
        }
        if (!v.isObject()) {
            if (!v.isString()) return to.data(v.raw);
            return quoted(to, v.text(&d.loose) catch return d.no("The state has a text that can not be read.", .{}));
        }
        try to.data("{");
        var count: usize = 0;
        var all = v.members();
        while (all.next()) |_| count += 1;
        if (sorted and count > most_members) return d.no("The state has an object with more than {d} fields.", .{most_members});
        var last: [most_key]u8 = undefined;
        var last_len: ?usize = null;
        var next = v.members();
        for (0..count) |n| {
            var it = v.members();
            var best: ?@TypeOf(it).Member = if (sorted) null else next.next();
            var name: [most_key]u8 = undefined;
            var key: []const u8 = "";
            if (best) |m| key = try d.nameOf(m.key, &name) else while (it.next()) |m| {
                var b: [most_key]u8 = undefined;
                const k = try d.nameOf(m.key, &b);
                if (last_len) |len| if (std.mem.order(u8, k, last[0..len]) != .gt) continue;
                // (of a key that is there twice the last one counts)
                if (best != null and std.mem.order(u8, k, key) == .gt) continue;
                @memcpy(name[0..k.len], k);
                key = name[0..k.len];
                best = m;
            }
            const m = best orelse break;
            if (n > 0) try to.data(if (sorted) "," else ", ");
            try quoted(to, key);
            try to.data(if (sorted) ":" else ": ");
            @memcpy(last[0..key.len], key);
            last_len = key.len;
            try d.put(m.value, to, sorted, depth + 1);
        }
        return to.data("}");
    }
    fn nameOf(d: *Decider, k: Value, out: *[most_key]u8) Refused![]const u8 {
        const t = k.text(out) catch return d.no("A name in the state can not be read.", .{});
        return if (t.len > out.len) d.no("A name in the state is too long.", .{}) else t;
    }

    // ── The model ───────────────────────────────────────────────────────

    fn weigh(d: *Decider, n: usize, heat: f64, p: []f64) (Refused || error{EngineFailed})!void {
        const e = d.e;
        const ids = d.tokens[0..n];
        if (n < 2 or n > e.decoder.plan.context) return d.no("The state and the question take {d} tokens; there is room for {d}.", .{ n, e.decoder.plan.context });
        d.read += n;
        var at: usize = 0;
        while (at < d.held_len and at + 1 < n and d.held[at] == ids[at]) at += 1;
        d.held_len = 0;
        // Layers that carry states come back to the place where this text
        // parts from the last, for the next that parts there too.
        const common = at;
        at = e.decoder.goBack(0, common);
        if (at == common) e.decoder.mark(0) catch return error.EngineFailed;
        while (at + 1 < n) {
            var some: usize = @min(n - 1 - at, e.decoder.batch);
            if (at < common) some = @min(some, common - at);
            e.read(0, ids[at..][0..some], null, at, engine.Never{}) catch return error.EngineFailed;
            at += some;
            if (at == common) e.decoder.mark(0) catch return error.EngineFailed;
        }
        e.write(ids[n - 1 ..], &.{Row{ .slot = 0, .place = @intCast(n - 1) }}) catch return error.EngineFailed;
        @memcpy(d.held[0..n], ids);
        d.held_len = n;
        var top: f64 = -std.math.inf(f64);
        for (p, d.signs[0..p.len]) |*x, id| {
            x.* = @as(f64, e.decoder.logits[id]) / heat;
            if (!std.math.isFinite(x.*)) return error.EngineFailed;
            top = @max(top, x.*);
        }
        softmax(p, top);
    }
};
fn softmax(p: []f64, top: f64) void {
    var sum: f64 = 0;
    for (p) |*x| {
        x.* = @exp(x.* - top);
        sum += x.*;
    }
    for (p) |*x| x.* /= sum;
}

const Into = struct {
    w: *std.Io.Writer,
    fn data(to: Into, bytes: []const u8) error{WriteFailed}!void {
        return to.w.writeAll(bytes);
    }
};
/// With the escapes that Python writes.
fn quoted(to: anytype, s: []const u8) !void {
    try to.data("\"");
    var from: usize = 0;
    for (s, 0..) |c, i| {
        var b: [8]u8 = undefined;
        const as: []const u8 = switch (c) {
            '"' => "\\\"",
            '\\' => "\\\\",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            8 => "\\b",
            12 => "\\f",
            0...7, 11, 14...31 => std.fmt.bufPrint(&b, "\\u{x:0>4}", .{c}) catch unreachable,
            else => continue,
        };
        try to.data(s[from..i]);
        try to.data(as);
        from = i + 1;
    }
    try to.data(s[from..]);
    try to.data("\"");
}

const Fixed = struct {
    var d: Decider = undefined;
};
test "decide: JSON again, with blanks and in order" {
    var b: [400]u8 = undefined;
    const v = Value.parse("{\"b\":[1,2.50,null],\"a\\n\":\"x\\u00e4\\\"\\/\",\"a\":{},\"b\":true}");
    var w: std.Io.Writer = .fixed(&b);
    try Fixed.d.put(v, Into{ .w = &w }, false, 0);
    try std.testing.expectEqualStrings("{\"b\": [1, 2.50, null], \"a\\n\": \"x\u{e4}\\\"/\", \"a\": {}, \"b\": true}", w.buffered());
    w = .fixed(&b);
    try Fixed.d.put(v, Into{ .w = &w }, true, 0);
    try std.testing.expectEqualStrings("{\"a\":{},\"a\\n\":\"x\u{e4}\\\"/\",\"b\":true}", w.buffered());
}
test "decide: the answers" {
    var b: [600]u8 = undefined;
    const d = &Fixed.d;
    d.options[0..3].* = .{ .{ .key = "0", .about = "calm" }, .{ .key = "1", .about = null }, .{ .key = "2", .about = "ang\"ry" } };
    var p = [_]f64{ 1, 1 + @log(2.0), 1 };
    softmax(&p, 1 + @log(2.0));
    var w: std.Io.Writer = .fixed(&b);
    try d.tell(.choice, &p, &w);
    try std.testing.expectEqualStrings("{\"type\":\"choice\",\"choice\":\"1\",\"probabilities\":{\"0\":0.25,\"1\":0.5,\"2\":0.25},\"confidence\":0.25}", w.buffered());
    w = .fixed(&b);
    try d.tell(.score, &p, &w);
    try std.testing.expectEqualStrings("{\"type\":\"score\",\"score\":1,\"legend\":{\"0\":\"calm\",\"1\":\"\",\"2\":\"ang\\\"ry\"},\"probabilities\":{\"0\":0.25,\"1\":0.5,\"2\":0.25},\"confidence\":0.25}", w.buffered());
    w = .fixed(&b);
    try d.tell(.noul, p[0..2], &w);
    try std.testing.expectEqualStrings("{\"type\":\"noul\",\"noul\":0.25}", w.buffered());
}
