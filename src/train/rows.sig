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
pub const Form = enum { chat, instruction, text };
pub const How = struct {
    form: Form,
    /// Longer rows are cut.
    context: usize,
    answers_only: bool = true,
};
/// On a token that is learned.
const learned: u32 = 1 << 31;
/// Rows joined to one line at most.
pub const most_joined = 1024;
const most_messages = 1024;
const from_user = 1;
const from_model = 2;

pub const Rows = struct {
    list: [][]const u32 = &.{},
    longest: usize = 0,
    total: u64 = 0,
    /// Rows that hold nothing to learn or cannot be read, and shortened ones.
    skipped: usize = 0,
    cut: usize = 0,
    /// Why the template refused the first row that it did not take.
    why: []const u8 = "",

    messages: [most_messages]jinja.Message = undefined,
    room: *jinja.Room = undefined,
    strings: []u8 = &.{},
    used: usize = 0,
    tokens: []u32 = &.{},

    /// `r` and `template` stay where they are.
    pub fn read(r: *Rows, memory: *Memory, w: *const words.Words, template: *const jinja.Template, text: []const u8, how: How) Error!void {
        if (how.form != .text and w.template.len == 0) return error.NoTemplate;
        var count: usize = 0;
        var widest: usize = 0;
        var lines = std.mem.tokenizeAny(u8, text, "\r\n");
        while (lines.next()) |l| {
            count += 1;
            widest = @max(widest, l.len);
        }
        r.list = try memory.take([]const u32, count);
        r.strings = try memory.take(u8, 4 * widest + 4096);
        const most = 4 * widest + (1 << 20);
        r.tokens = try memory.take(u32, most + 2);
        if (how.form != .text) {
            r.room = &(try memory.take(jinja.Room, 1))[0];
            r.room.* = .{ .bytes = try memory.take(u8, most), .marks = try memory.take(u8, most), .out = try memory.take(u8, most), .out_marks = try memory.take(u8, most) };
        }
        var n: usize = 0;
        lines.reset();
        while (lines.next()) |l| {
            r.used = 0;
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
            for (r.tokens[0..size], 0..) |t, i| any = any or i > 0 and t & learned != 0;
            if (!any) {
                r.skipped += 1;
                continue;
            }
            if (size < got) r.cut += 1;
            const keep = try memory.take(u32, size);
            @memcpy(keep, r.tokens[0..size]);
            r.list[n] = keep;
            n += 1;
            r.longest = @max(r.longest, size);
            r.total += size;
        }
        r.list = r.list[0..n];
        if (n == 0) return error.NoRows;
    }

    const Bad = error{BadRow} || Error;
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
        var count: usize = 0;
        if (how.form == .instruction) {
            const ask = try r.string(w, v.get("instruction"));
            const more = if (v.get("input").there()) try r.string(w, v.get("input")) else "";
            var whole = ask;
            if (more.len > 0) {
                whole = std.fmt.bufPrint(r.strings[r.used..], "{s}\n\n{s}", .{ ask, more }) catch return error.TextTooLong;
                r.used += whole.len;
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

    pub fn init(memory: *Memory, most: usize) error{NotEnoughMemory}!Room {
        return .{ .tokens = try memory.take(u32, most), .targets = try memory.take(i32, most), .segments = try memory.take(model.Segment, most_joined) };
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
    fn look(s: *Stream) ?[]const u32 {
        if (s.given >= s.limit) return null;
        const at: usize = @intCast(s.given % s.order.len);
        if (at == 0) {
            for (s.order, 0..) |*o, i| o.* = @intCast(i);
            if (s.seed) |seed| random.shuffle(u32, random.keyOf(seed, &.{ 0x0eda, s.given / s.order.len }), s.order);
        }
        return s.rows.list[s.order[at]];
    }
    /// The next line, or only past it when there is no room. Null: the end.
    pub fn next(s: *Stream, room: ?*const Room) ?model.Line {
        var n: usize = 0;
        var parts: usize = 0;
        while (s.look()) |row| {
            if (parts > 0 and (n + row.len > s.joined or parts == most_joined)) break;
            if (room) |r| {
                r.segments[parts] = .{ .start = @intCast(n), .end = @intCast(n + row.len) };
                for (row, 0..) |t, i| {
                    r.tokens[n + i] = t & ~learned;
                    r.targets[n + i] = if (i + 1 < row.len and row[i + 1] & learned != 0) @intCast(row[i + 1] & ~learned) else -1;
                }
            }
            n += row.len;
            parts += 1;
            s.given += 1;
        }
        if (parts == 0) return null;
        const r = room orelse return .{ .tokens = &.{}, .segments = &.{}, .targets = &.{} };
        return .{ .tokens = r.tokens[0..n], .segments = r.segments[0..parts], .targets = r.targets[0..n] };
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
    const main = "{\"model\":{\"type\":\"BPE\",\"vocab\":{\"a\":0,\"b\":1,\"c\":2,\"u\":3,\"\u{120}\":4,\"\u{10a}\":5},\"merges\":[]},\"added_tokens\":[{\"id\":6,\"content\":\"<s>\"},{\"id\":7,\"content\":\"<e>\"}],\"pre_tokenizer\":{\"type\":\"ByteLevel\",\"add_prefix_space\":false}}";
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
}
