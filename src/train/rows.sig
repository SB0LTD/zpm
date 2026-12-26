//! The rows of a run as tokens, with a mark on those that are learned, and
//! the lines they are joined to: an order that only the seed decides, so that
//! a run can go on in the middle.
const std = @import("std");
const unicode = @import("unicode");
const Json = @import("json.sig").Value;
const jinja = @import("jinja.sig");
const words = @import("words.sig");
const model = @import("model.sig");
const random = @import("random.sig");
const Memory = @import("memory.sig").Memory;

pub const Error = error{ NoTemplate, NoRows } || jinja.Error || words.Error;
pub const Form = enum { chat, instruction, text, preference, labelled, pairs };
pub const How = struct {
    form: Form,
    /// Longer rows are cut.
    context: usize,
    answers_only: bool = true,
    /// Of `preference` and `labelled`: put before a prompt that has none of its own.
    system: []const u8 = "",
    /// Each answer is a row of its own, good or bad.
    alone: bool = false,
    /// Of `instruction`: only the prompt, for the model to answer.
    ask: bool = false,
    /// Of `pairs`: put before a question, and before every other text.
    heads: [2][]const u8 = .{ "", "" },
};
/// On a token that is learned.
pub const learned: u32 = 1 << 31;
/// Rows joined to one line at most.
pub const most_joined = 1024;
const most_messages = 1024;
const from_user = 1;
const from_model = 2;

pub const Rows = struct {
    list: [][]const u32 = &.{},
    /// Of `preference`: where the bad answer begins, after the good one, both
    /// with the prompt. With `alone` or `labelled` whether the row is a good
    /// one, and its prompt with the answer to another.
    split: []u32 = &.{},
    /// Of `pairs`: where the question ends, and the text that belongs to it.
    /// What is left is a wrong text.
    cuts: [][2]u32 = &.{},
    good: []bool = &.{},
    other: [][]const u32 = &.{},
    /// Of rows to be answered: what is asked, and the right answer.
    asked: [][]const u8 = &.{},
    right: [][]const u8 = &.{},
    /// The template itself has begun to think.
    opened: bool = false,
    /// Prompts that leave no room for an answer.
    long: usize = 0,
    longest: usize = 0,
    total: u64 = 0,
    /// Rows that hold nothing to learn or cannot be read, and shortened ones.
    skipped: usize = 0,
    cut: usize = 0,
    /// Why the template refused the first row that it did not take.
    why: []const u8 = "",

    messages: [most_messages]jinja.Message = undefined,
    /// The question and the right answer of the last row.
    said: [2][]const u8 = undefined,
    /// Of `labelled`: the last row is a good one.
    marked: bool = false,
    room: *jinja.Room = undefined,
    strings: []u8 = &.{},
    used: usize = 0,
    tokens: []u32 = &.{},

    /// `r` and `template` stay where they are.
    pub fn read(r: *Rows, memory: *Memory, w: *const words.Words, template: *const jinja.Template, text: []const u8, how: How) Error!void {
        if (how.form != .text and how.form != .pairs and w.template.len == 0) return error.NoTemplate;
        var count: usize = 0;
        var widest: usize = 0;
        var lines = std.mem.tokenizeAny(u8, text, "\r\n");
        while (lines.next()) |l| {
            count += 1;
            widest = @max(widest, l.len);
        }
        const pairs = how.form == .preference;
        const marks = how.form == .labelled;
        if (how.form == .pairs) r.cuts = try memory.take([2]u32, count);
        r.list = try memory.take([]const u32, if (how.alone) 2 * count else count);
        if (pairs and !how.alone) r.split = try memory.take(u32, count);
        if (how.alone or marks) r.good = try memory.take(bool, 2 * count);
        if (how.ask) {
            r.asked = try memory.take([]const u8, count);
            r.right = try memory.take([]const u8, count);
        }
        r.strings = try memory.take(u8, 4 * widest + 4096 + 3 * @max(how.heads[0].len, how.heads[1].len));
        const most = 4 * widest + (1 << 20);
        r.tokens = try memory.take(u32, most + 2);
        if (how.form != .text and how.form != .pairs) {
            r.room = &(try memory.take(jinja.Room, 1))[0];
            r.room.* = .{ .bytes = try memory.take(u8, most), .marks = try memory.take(u8, most), .out = try memory.take(u8, most), .out_marks = try memory.take(u8, most) };
        }
        var n: usize = 0;
        lines.reset();
        while (lines.next()) |l| {
            r.used = 0;
            if (pairs) {
                n = r.pair(memory, w, template, Json.parse(l), &how, n) catch |e| switch (e) {
                    error.NotEnoughMemory => return error.NotEnoughMemory,
                    else => {
                        if (r.why.len == 0) r.why = r.room.problem();
                        r.skipped += 1;
                        continue;
                    },
                };
                continue;
            }
            if (how.form == .pairs) {
                const ends = r.three(w, Json.parse(l), &how) catch {
                    r.skipped += 1;
                    continue;
                };
                const keep = try memory.take(u32, ends[2]);
                @memcpy(keep, r.tokens[0..ends[2]]);
                r.list[n] = keep;
                r.cuts[n] = ends[0..2].*;
                n += 1;
                r.longest = @max(r.longest, ends[0], ends[1] - ends[0], ends[2] - ends[1]);
                r.total += ends[2];
                continue;
            }
            const got = r.row(w, template, Json.parse(l), &how) catch |e| switch (e) {
                error.NotEnoughMemory => return error.NotEnoughMemory,
                else => {
                    if (r.why.len == 0 and how.form != .text) r.why = r.room.problem();
                    r.skipped += 1;
                    continue;
                },
            };
            const size = @min(got, how.context);
            var any = false;
            if (how.ask) {
                if (size < got) {
                    r.long += 1;
                    r.skipped += 1;
                    continue;
                }
                any = size > 0;
                for ([_]*[]const u8{ &r.asked[n], &r.right[n] }, r.said) |to, s| {
                    const own = try memory.take(u8, s.len);
                    @memcpy(own, s);
                    to.* = own;
                }
            }
            for (r.tokens[0..size], 0..) |t, i| any = any or i > 0 and t & learned != 0;
            if (!any) {
                r.skipped += 1;
                continue;
            }
            if (size < got) r.cut += 1;
            const keep = try memory.take(u32, size);
            @memcpy(keep, r.tokens[0..size]);
            r.list[n] = keep;
            if (marks) r.good[n] = r.marked;
            n += 1;
            r.longest = @max(r.longest, size);
            r.total += size;
        }
        r.list = r.list[0..n];
        if (n == 0) return error.NoRows;
        if (!how.alone and !marks) return;
        r.other = try memory.take([]const u32, n);
        for (r.other, r.list, 0..) |*o, own, i| {
            const ask = own[0..promptOf(own)];
            // The next answer of the same kind belongs to another prompt. In
            // marked rows several to one prompt may follow each other.
            var from = r.list[(i + if (marks) @as(usize, 1) else 2) % n];
            if (marks) for (1..@min(n, 64)) |further| {
                from = r.list[(i + further) % n];
                if (!std.mem.eql(u32, ask, from[0..promptOf(from)])) break;
            };
            const reply = from[promptOf(from)..];
            const both = try memory.take(u32, @min(ask.len + reply.len, how.context));
            @memcpy(both[0..ask.len], ask);
            @memcpy(both[ask.len..], reply[0 .. both.len - ask.len]);
            o.* = both;
            r.longest = @max(r.longest, both.len);
        }
    }

    /// Tokens before the first that is learned.
    fn promptOf(row_tokens: []const u32) usize {
        for (row_tokens, 0..) |t, i| if (t & learned != 0) return i;
        return row_tokens.len;
    }
    const Bad = error{BadRow} || Error;
    /// Both answers of a row, with their prompt. The number of rows after it.
    fn pair(r: *Rows, memory: *Memory, w: *const words.Words, template: *const jinja.Template, v: Json, how: *const How, n: usize) Bad!usize {
        const first = try r.answer(w, template, v, "chosen", "rejected", how, 0);
        const both = try r.answer(w, template, v, "rejected", "chosen", how, first);
        const sizes = [2]usize{ @min(first, how.context), @min(both - first, how.context) };
        const parts = [2][]const u32{ r.tokens[0..sizes[0]], r.tokens[first..][0..sizes[1]] };
        for (parts) |p| if (p.len == 0 or promptOf(p) == 0 or promptOf(p) == p.len) return error.BadRow;
        if (sizes[0] < first or sizes[1] < both - first) r.cut += 1;
        const size = sizes[0] + sizes[1];
        const keep = try memory.take(u32, size);
        @memcpy(keep[0..sizes[0]], parts[0]);
        @memcpy(keep[sizes[0]..], parts[1]);
        r.total += size;
        if (how.alone) {
            r.list[n] = keep[0..sizes[0]];
            r.list[n + 1] = keep[sizes[0]..];
            r.good[n] = true;
            r.good[n + 1] = false;
            r.longest = @max(r.longest, sizes[0], sizes[1]);
            return n + 2;
        }
        r.list[n] = keep;
        r.split[n] = @intCast(sizes[0]);
        r.longest = @max(r.longest, size);
        return n + 1;
    }
    /// The texts of a row, one after the other; where each ends.
    fn three(r: *Rows, w: *const words.Words, v: Json, how: *const How) Bad![3]u32 {
        var ends: [3]u32 = undefined;
        var n: usize = 0;
        var short = false;
        for ([_][]const u8{ "anchor", "positive", "negative" }, &ends, 0..) |name, *end, i| {
            const own = v.get(name);
            end.* = @intCast(n);
            // The wrong text need not be there.
            if (i == 2 and own.raw.len <= 2) break;
            const head = how.heads[@min(i, 1)];
            const s = try r.string(w, own);
            if (s.len == 0) return error.BadRow;
            const both = std.fmt.bufPrint(r.strings[r.used..], "{s}{s}", .{ head, s }) catch return error.TextTooLong;
            r.used += both.len;
            const around = w.before().len + w.after().len;
            if (around >= how.context) return error.BadRow;
            const from = n;
            for (w.before()) |t| {
                r.tokens[n] = t;
                n += 1;
            }
            const start = n;
            n = try r.put(w, both, &.{}, n);
            if (n == start) return error.BadRow;
            if (n - from + w.after().len > how.context) {
                n = from + how.context - w.after().len;
                short = true;
            }
            if (n + 8 > r.tokens.len) return error.TokenCapacity;
            for (w.after()) |t| {
                r.tokens[n] = t;
                n += 1;
            }
            end.* = @intCast(n);
        }
        r.cut += @intFromBool(short);
        return ends;
    }
    fn answer(r: *Rows, w: *const words.Words, template: *const jinja.Template, v: Json, which: []const u8, against: []const u8, how: *const How, first: usize) Bad!usize {
        const own = v.get(which);
        const ask = v.get("prompt");
        // Messages that both have belong to the prompt.
        var same: usize = 0;
        var a = own.items();
        var b = v.get(against).items();
        while (a.next()) |x| : (same += 1) if (!std.mem.eql(u8, x.raw, (b.next() orelse break).raw)) break;
        var count: usize = 0;
        if (how.system.len > 0) {
            r.messages[0] = .{ .role = "system", .content = how.system, .mark = from_user };
            count = 1;
        }
        if (same == 0 and ask.there()) {
            if (ask.isArray()) try r.messagesOf(w, ask, most_messages, &count) else {
                r.messages[count] = .{ .role = "user", .content = try r.string(w, ask), .mark = from_user };
                count += 1;
            }
        }
        if (own.isArray()) try r.messagesOf(w, own, same, &count) else {
            r.messages[count] = .{ .role = "assistant", .content = try r.string(w, own), .mark = from_model };
            count += 1;
        }
        // Its own system message counts more.
        const from: usize = @intFromBool(how.system.len > 0 and std.mem.eql(u8, r.messages[1].role, "system"));
        const out = try r.room.render(template, &.{ .messages = r.messages[from..count], .bos = w.bos_text, .eos = w.eos_text });
        return r.put(w, out.text, out.marks, first);
    }
    /// The first `asked` of these messages, and what is not the model's, are
    /// not learned.
    fn messagesOf(r: *Rows, w: *const words.Words, list: Json, asked: usize, count: *usize) Bad!void {
        var it = list.items();
        var i: usize = 0;
        while (it.next()) |m| : (i += 1) {
            if (count.* + 2 > r.messages.len) return error.BadRow;
            const role = m.get("role");
            r.messages[count.*] = .{ .role = role.word(), .content = try r.string(w, m.get("content")), .mark = if (role.is("assistant") and i >= asked) from_model else from_user };
            count.* += 1;
        }
    }
    fn string(r: *Rows, w: *const words.Words, v: Json) Bad![]const u8 {
        var s = v.text(r.strings[r.used..]) catch return error.BadRow;
        if (s.ptr == r.strings[r.used..].ptr) r.used += s.len;
        if (w.nfc) for (s) |c| if (c >= 0x80) {
            const n = unicode.normalize(s, .nfc, r.strings[r.used..]) orelse return error.TextTooLong;
            s = r.strings[r.used..][0..n];
            r.used += n;
            break;
        };
        return s;
    }
    fn row(r: *Rows, w: *const words.Words, template: *const jinja.Template, v: Json, how: *const How) Bad!usize {
        var n: usize = 0;
        if (how.form == .text) {
            const s = try r.string(w, v.get("text"));
            if (w.begins) {
                r.tokens[0] = w.bos.?;
                n = 1;
            }
            n = try r.put(w, s, &.{}, n);
            if (w.eos) |e| {
                r.tokens[n] = e;
                n += 1;
            }
            for (r.tokens[0..n]) |*t| t.* |= learned;
            return n;
        }
        if (how.form == .labelled) {
            const good = v.get("good");
            if (good.yes(true) != good.yes(false)) return error.BadRow;
            r.marked = good.yes(false);
            n = try r.answer(w, template, v, "answer", "", how, 0);
            const before = promptOf(r.tokens[0..@min(n, how.context)]);
            return if (before == 0 or before >= how.context) error.BadRow else n;
        }
        var count: usize = 0;
        if (how.form == .instruction) {
            const ask = try r.string(w, v.get("instruction"));
            const more = if (v.get("input").there()) try r.string(w, v.get("input")) else "";
            var whole = ask;
            if (more.len > 0) {
                whole = std.fmt.bufPrint(r.strings[r.used..], "{s}\n\n{s}", .{ ask, more }) catch return error.TextTooLong;
                r.used += whole.len;
            }
            if (how.ask) {
                r.said = .{ whole, try r.string(w, v.get("output")) };
                if (how.system.len > 0) {
                    r.messages[0] = .{ .role = "system", .content = how.system, .mark = from_user };
                    count = 1;
                }
                r.messages[count] = .{ .role = "user", .content = whole, .mark = from_user };
                const out = try r.room.render(template, &.{ .messages = r.messages[0 .. count + 1], .ask = true, .bos = w.bos_text, .eos = w.eos_text });
                r.opened = std.mem.endsWith(u8, std.mem.trimEnd(u8, out.text, " \t\r\n"), "<think>");
                return r.put(w, out.text, out.marks, 0);
            }
            r.messages[0] = .{ .role = "user", .content = whole, .mark = from_user };
            r.messages[1] = .{ .role = "assistant", .content = try r.string(w, v.get("output")), .mark = from_model };
            count = 2;
        } else {
            var it = v.get("messages").items();
            while (it.next()) |m| {
                if (count == r.messages.len) return error.BadRow;
                const role = m.get("role");
                r.messages[count] = .{ .role = role.word(), .content = try r.string(w, m.get("content")), .mark = if (role.is("assistant")) from_model else from_user };
                count += 1;
            }
            if (count == 0) return error.BadRow;
        }
        const out = try r.room.render(template, &.{ .messages = r.messages[0..count], .bos = w.bos_text, .eos = w.eos_text });
        n = try r.put(w, out.text, out.marks, 0);
        if (!how.answers_only) for (r.tokens[0..n]) |*t| {
            t.* |= learned;
        };
        return n;
    }
    /// Tokens of a text with the model's own signs in it. What the model says
    /// is learned, and the sign with which it ends.
    fn put(r: *Rows, w: *const words.Words, s: []const u8, marks: []const u8, first: usize) Error!usize {
        var n = first;
        var at: usize = 0;
        var from: usize = 0;
        // Tokens since the end of an answer, while its last sign is awaited.
        var after: ?usize = null;
        while (true) {
            const sign = if (at < s.len) w.addedAt(s[at..]) else null;
            if (at < s.len and sign == null) {
                at += 1;
                continue;
            }
            const start = n;
            n = try w.encode(s[from..at], r.tokens[0 .. r.tokens.len - 2], n);
            if (marks.len > 0) {
                var byte = from;
                for (r.tokens[start..n], start..) |*t, i| {
                    const end = @min(at, byte + @max(1, w.sizes[t.*]));
                    var said = false;
                    var asked = false;
                    for (marks[byte..end]) |m| {
                        said = said or m == from_model;
                        asked = asked or m == from_user;
                    }
                    if (said) {
                        t.* |= learned;
                        after = i + 1;
                    } else if (asked) after = null;
                    byte = end;
                }
            }
            const x = sign orelse return n;
            if (n + 2 >= r.tokens.len) return error.TokenCapacity;
            r.tokens[n] = x.id;
            n += 1;
            if (marks.len > 0) {
                if (marks[at] == from_model) {
                    r.tokens[n - 1] |= learned;
                    after = n;
                } else if (after) |a| {
                    for (r.tokens[a..n]) |*t| t.* |= learned;
                    after = null;
                }
            }
            at += x.text.len;
            from = at;
        }
    }
};

/// Where a line is put together.
pub const Room = struct {
    tokens: []u32,
    targets: []i32,
    segments: []model.Segment,
    /// The row of each segment.
    rows: []u32,

    pub fn init(memory: *Memory, most: usize) error{NotEnoughMemory}!Room {
        return .{ .tokens = try memory.take(u32, most), .targets = try memory.take(i32, most), .segments = try memory.take(model.Segment, most_joined), .rows = try memory.take(u32, most_joined) };
    }
    fn segment(r: *const Room, row: []const u32, which: usize, at: usize, part: usize) void {
        r.segments[part] = .{ .start = @intCast(at), .end = @intCast(at + row.len) };
        r.rows[part] = @intCast(which);
        for (row, 0..) |t, i| {
            r.tokens[at + i] = t & ~learned;
            r.targets[at + i] = if (i + 1 < row.len and row[i + 1] & learned != 0) @intCast(row[i + 1] & ~learned) else -1;
        }
    }
    fn line(r: *const Room, n: usize, parts: usize) model.Line {
        return .{ .tokens = r.tokens[0..n], .segments = r.segments[0..parts], .targets = r.targets[0..n] };
    }
};
pub const Stream = struct {
    rows: *const Rows,
    order: []u32,
    /// Null: the order of the file.
    seed: ?u64,
    /// Tokens in a line at most; 0: each row is a line of its own.
    joined: usize,
    /// Rows to give in all; those given.
    limit: u64 = std.math.maxInt(u64),
    given: u64 = 0,

    pub fn init(memory: *Memory, rows: *const Rows, seed: ?u64, joined: usize, limit: u64) error{NotEnoughMemory}!Stream {
        return .{ .rows = rows, .order = try memory.take(u32, rows.list.len), .seed = seed, .joined = joined, .limit = limit };
    }
    fn look(s: *Stream) ?usize {
        if (s.given >= s.limit) return null;
        const at: usize = @intCast(s.given % s.order.len);
        if (at == 0) {
            for (s.order, 0..) |*o, i| o.* = @intCast(i);
            if (s.seed) |seed| random.shuffle(u32, random.keyOf(seed, &.{ 0x0eda, s.given / s.order.len }), s.order);
        }
        return s.order[at];
    }
    /// Only the number of the next row. Null: the end.
    pub fn nextRow(s: *Stream) ?u32 {
        const which = s.look() orelse return null;
        s.given += 1;
        return @intCast(which);
    }
    /// The next line, or only past it when there is no room. Null: the end.
    pub fn next(s: *Stream, room: ?*const Room) ?model.Line {
        var n: usize = 0;
        var parts: usize = 0;
        const split = s.rows.split;
        const each: usize = if (split.len > 0) 2 else 1;
        while (s.look()) |which| {
            const row = s.rows.list[which];
            if (parts > 0 and (n + row.len > s.joined or parts == most_joined)) break;
            if (room) |r| {
                if (each == 2) r.segment(row[split[which]..], which, n + split[which], parts + 1);
                r.segment(if (each == 2) row[0..split[which]] else row, which, n, parts);
            }
            n += row.len;
            parts += each;
            s.given += 1;
        }
        if (parts == 0) return null;
        return if (room) |r| r.line(n, parts) else .{ .tokens = &.{}, .segments = &.{}, .targets = &.{} };
    }
    /// The prompts of these rows with answers to others, as many as fit in
    /// `most` tokens; `at` moves on. Null: the end.
    pub fn others(s: *const Stream, list: []const u32, at: *usize, room: *const Room, most: usize) ?model.Line {
        var n: usize = 0;
        var parts: usize = 0;
        while (at.* < list.len) : (at.* += 1) {
            const row = s.rows.other[list[at.*]];
            if (parts > 0 and n + row.len > most) break;
            room.segment(row, list[at.*], n, parts);
            n += row.len;
            parts += 1;
        }
        return if (parts == 0) null else room.line(n, parts);
    }
    /// Lines from here to the end.
    pub fn count(s: *Stream) u64 {
        var n: u64 = 0;
        while (s.next(null) != null) n += 1;
        s.given = 0;
        return n;
    }
};

test "rows: only answers are learned, long ones are cut, bad ones skipped" {
    const t = std.testing;
    const S = struct {
        var memory: Memory = .{};
        var w: words.Words = .{};
        var template: jinja.Template = .{};
        var rows: Rows = .{};
    };
    defer S.memory.close();
    const main = "{\"model\":{\"type\":\"BPE\",\"vocab\":{\"a\":0,\"b\":1,\"c\":2,\"u\":3,\"\u{120}\":4,\"\u{10a}\":5,\"s\":8},\"merges\":[]},\"added_tokens\":[{\"id\":6,\"content\":\"<s>\"},{\"id\":7,\"content\":\"<e>\"}],\"pre_tokenizer\":{\"type\":\"ByteLevel\",\"add_prefix_space\":false}}";
    const chat = "{% for m in messages %}<s>{{ m.role[0] }}\n{{ m.content }}\n<e>\n{% endfor %}";
    try S.w.open(&S.memory, main, "{\"eos_token\":\"<e>\"}", chat);
    try S.template.read(S.w.template);
    const text = "{\"messages\":[{\"role\":\"user\",\"content\":\"ab\"},{\"role\":\"assistant\",\"content\":\"ca\"}]}\n" ++
        "nonsense\n{\"messages\":[{\"role\":\"user\",\"content\":\"ab\"}]}\n{\"messages\":[]}\n" ++
        "{\"messages\":[{\"role\":\"user\",\"content\":\"b\"},{\"role\":\"assistant\",\"content\":\"cccccccccc\"}]}\n";
    try S.rows.read(&S.memory, &S.w, &S.template, text, .{ .form = .chat, .context = 16 });
    try t.expect(S.rows.list.len == 2 and S.rows.skipped == 3 and S.rows.cut == 1 and S.rows.longest == 16);
    const l = learned;
    // The role of the model is not learned, its words and the end are.
    try t.expectEqualSlices(u32, &.{ 6, 3, 5, 0, 1, 5, 7, 5, 6, 0, 5, 2 | l, 0 | l, 5 | l, 7 | l, 5 }, S.rows.list[0]);

    const room = try Room.init(&S.memory, 40);
    var s = try Stream.init(&S.memory, &S.rows, 3, 40, 5);
    try t.expectEqual(3, s.count());
    const line = s.next(&room).?;
    try t.expect(line.segments.len == 2 and line.tokens.len == 32);
    // Nothing is learned across the border of two rows.
    for (line.segments) |g| try t.expectEqual(-1, line.targets[g.end - 1]);
    for (line.targets, 0..) |x, i| if (x >= 0) try t.expectEqual(line.tokens[i + 1], @as(u32, @intCast(x)));
    // Going past lines leads to the same place.
    var other = try Stream.init(&S.memory, &S.rows, 3, 40, 5);
    _ = other.next(null);
    _ = s.next(&room);
    _ = other.next(null);
    var last: [32]u32 = undefined;
    const x = s.next(&room).?;
    @memcpy(last[0..x.tokens.len], x.tokens);
    try t.expectEqualSlices(u32, last[0..x.tokens.len], other.next(&room).?.tokens);
    try t.expect(s.next(&room) == null and other.next(&room) == null);

    // Only the prompt, for the model to answer.
    S.rows = .{};
    const asks = "{\"instruction\":\"ab\",\"input\":\"\",\"output\":\"ca\"}\n{\"instruction\":\"abcabcabc\",\"output\":\"c\"}\n";
    try S.template.read(chat ++ "{% if add_generation_prompt %}<s>a\n{% endif %}");
    try S.rows.read(&S.memory, &S.w, &S.template, asks, .{ .form = .instruction, .context = 14, .ask = true });
    try t.expect(S.rows.list.len == 1 and S.rows.long == 1 and S.rows.skipped == 1 and !S.rows.opened);
    try t.expectEqualSlices(u32, &.{ 6, 3, 5, 0, 1, 5, 7, 5, 6, 0, 5 }, S.rows.list[0]);
    try t.expect(std.mem.eql(u8, S.rows.asked[0], "ab") and std.mem.eql(u8, S.rows.right[0], "ca"));
    try S.template.read(S.w.template);

    // A good and a bad answer, side by side or each for itself.
    const pairs = "{\"prompt\":\"ab\",\"chosen\":\"c\",\"rejected\":\"ba\"}\n{\"prompt\":\"ab\",\"chosen\":\"c\"}\n" ++
        "{\"chosen\":[{\"role\":\"user\",\"content\":\"b\"},{\"role\":\"assistant\",\"content\":\"b\"}],\"rejected\":[{\"role\":\"user\",\"content\":\"b\"},{\"role\":\"assistant\",\"content\":\"a\"}]}\n";
    S.rows = .{};
    try S.rows.read(&S.memory, &S.w, &S.template, pairs, .{ .form = .preference, .context = 40, .system = "c" });
    try t.expect(S.rows.list.len == 2 and S.rows.skipped == 1);
    const ask = [_]u32{ 6, 3, 5, 0, 1, 5, 7, 5, 6, 0, 5 };
    const both = S.rows.list[0];
    const cut = S.rows.split[0];
    try t.expect(std.mem.endsWith(u32, both[0..cut], &(ask ++ .{ 2 | l, 5 | l, 7 | l, 5 })));
    try t.expect(std.mem.endsWith(u32, both, &(ask ++ .{ 1 | l, 0 | l, 5 | l, 7 | l, 5 })));
    // The message of the system stands before both.
    try t.expect(cut > ask.len + 4 and std.mem.eql(u32, both[0 .. cut - 15], both[cut..][0 .. cut - 15]));
    var two = try Stream.init(&S.memory, &S.rows, null, 0, 2);
    const wide = try Room.init(&S.memory, 100);
    const got = two.next(&wide).?;
    try t.expect(got.segments.len == 2 and got.segments[1].start == cut and got.tokens.len == both.len);

    S.rows = .{};
    try S.rows.read(&S.memory, &S.w, &S.template, pairs, .{ .form = .preference, .context = 40, .alone = true });
    try t.expectEqualSlices(bool, &.{ true, false, true, false }, S.rows.good[0..S.rows.list.len]);
    try t.expectEqualSlices(u32, &(ask ++ .{ 1 | l, 5 | l, 7 | l, 5 }), S.rows.other[0]);

    // Single answers, each marked good or bad; one without a mark is left out.
    const marked = "{\"prompt\":\"ab\",\"answer\":\"c\",\"good\":true}\n{\"prompt\":\"ab\",\"answer\":\"a\",\"good\":false}\n" ++
        "{\"prompt\":\"ab\",\"answer\":\"a\"}\n{\"prompt\":[{\"role\":\"user\",\"content\":\"b\"}],\"answer\":\"b\",\"good\":true}\n";
    S.rows = .{};
    try S.rows.read(&S.memory, &S.w, &S.template, marked, .{ .form = .labelled, .context = 40 });
    try t.expect(S.rows.skipped == 1);
    try t.expectEqualSlices(bool, &.{ true, false, true }, S.rows.good[0..S.rows.list.len]);
    try t.expectEqualSlices(u32, &(ask ++ .{ 2 | l, 5 | l, 7 | l, 5 }), S.rows.list[0]);
    // Its prompt with the next answer to another one.
    try t.expectEqualSlices(u32, &(ask ++ .{ 1 | l, 5 | l, 7 | l, 5 }), S.rows.other[0]);

    // A question, what belongs to it and what does not; each text is cut and
    // framed by itself.
    const found = "{\"anchor\":\"ab\",\"positive\":\"cccccc\"}\n{\"anchor\":\"ab\"}\n{\"anchor\":\"\",\"positive\":\"c\"}\n{\"anchor\":\"b\",\"positive\":\"c\",\"negative\":\"a\"}\n";
    S.w.around[1][0] = 7;
    S.w.arounds[1] = 1;
    S.rows = .{};
    try S.rows.read(&S.memory, &S.w, &S.template, found, .{ .form = .pairs, .context = 4, .heads = .{ "c", "" } });
    try t.expect(S.rows.list.len == 2 and S.rows.skipped == 2 and S.rows.cut == 1 and S.rows.longest == 4);
    try t.expectEqualSlices(u32, &.{ 2, 0, 1, 7, 2, 2, 2, 7 }, S.rows.list[0]);
    try t.expectEqualSlices(u32, &.{ 2, 1, 7, 2, 7, 0, 7 }, S.rows.list[1]);
    try t.expect(S.rows.cuts[0][0] == 4 and S.rows.cuts[0][1] == 8 and S.rows.cuts[1][0] == 3 and S.rows.cuts[1][1] == 5);
}
