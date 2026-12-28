//! The rows of a run as tokens, with a mark on those that are learned, and
//! the lines they are joined to: an order that only the seed decides, so that
//! a run can go on in the middle.
const std = @import("std");
const unicode = @import("unicode");
const json = @import("json.sig");
const Json = json.Value;
const jinja = @import("jinja.sig");
const words = @import("words.sig");
const model = @import("model.sig");
const eyes = @import("eyes.sig");
const decision = @import("decision.sig");
const random = @import("random.sig");
const Memory = @import("memory.sig").Memory;

pub const Error = error{ NoTemplate, NoRows } || jinja.Error || words.Error;
pub const Form = enum { chat, instruction, text, preference, labelled, pairs, decision };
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
    /// Of `chat`, for a model that sees.
    sights: ?Finder = null,
    /// Of `decision`.
    decide: ?Decide = null,
};
/// How questions are put to the model.
pub const Decide = struct {
    frame: *const decision.Frame,
    /// For rows that hold no question, or only a part of one.
    usual: ?*const decision.Question = null,
    /// The options of each choice come in an order of its own. Null: as they
    /// stand in the row.
    seed: ?u64 = null,
};
/// Finds the pictures that rows name.
pub const Finder = struct {
    context: *anyopaque,
    /// Null: it cannot be used.
    find: *const fn (*anyopaque, v: Json) error{NotEnoughMemory}!?Found,
    /// What stands in the text for a picture, and the token in it that
    /// becomes as many as the picture has.
    sign: []const u8,
    pad: u32,
};
/// `high` and `wide` in squares, as in `model.Picture`.
pub const Found = struct { which: u32, high: u32, wide: u32 };
/// A picture in a row, and the place of its first token.
pub const Shown = struct {
    at: u32 = 0,
    what: Found,

    pub fn tokens(s: *const Shown) usize {
        return @as(usize, s.what.high) * s.what.wide / 4;
    }
};
/// On a token that is learned.
pub const learned: u32 = 1 << 31;
/// Rows joined to one line at most.
pub const most_joined = 1024;
const most_messages = 1024;
const most_shown = 256;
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
    /// Of `decision`: the options of each row; the question of the first, and
    /// whether all rows have that one.
    choices: []decision.Choice = &.{},
    question: decision.Question = .{},
    one_question: bool = true,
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
    /// Of a model that sees: the pictures of each row, and the most of them
    /// and of their squares in one.
    seen: [][]const Shown = &.{},
    most_seen: usize = 0,
    most_squares: usize = 0,
    /// Rows with pictures for a model that does not see, and those whose
    /// first picture leaves no room for words.
    blind: usize = 0,
    filled: usize = 0,
    /// Rows that hold nothing to learn or cannot be read, and shortened ones.
    skipped: usize = 0,
    cut: usize = 0,
    /// Why the template refused the first row that it did not take.
    why: []const u8 = "",

    messages: [most_messages]jinja.Message = undefined,
    /// The question and the right answer of the last row.
    said: [2][]const u8 = undefined,
    /// A message of the last row has a weight: only answers are learned.
    weighed: bool = false,
    /// Of `labelled`: the last row is a good one.
    marked: bool = false,
    room: *jinja.Room = undefined,
    strings: []u8 = &.{},
    used: usize = 0,
    tokens: []u32 = &.{},
    /// Of the last row: its pictures, and its messages put together.
    now: [most_shown]Shown = undefined,
    now_n: usize = 0,
    together: []u8 = &.{},
    together_n: usize = 0,

    /// `r` and `template` stay where they are.
    pub fn read(r: *Rows, memory: *Memory, w: *const words.Words, template: *const jinja.Template, text: []const u8, how: How) Error!void {
        const templated = how.form != .text and how.form != .pairs and how.form != .decision;
        if (templated and w.template.len == 0) return error.NoTemplate;
        var count: usize = 0;
        var widest: usize = 0;
        var lines = std.mem.tokenizeAny(u8, text, "\r\n");
        while (lines.next()) |l| {
            count += 1;
            widest = @max(widest, if (how.sights != null) wordsOf(l) else l.len);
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
        if (how.sights != null) r.seen = try memory.take([]const Shown, count);
        if (how.form == .chat) r.together = try memory.take(u8, 4 * widest + 4096);
        if (how.decide) |*d| {
            r.choices = try memory.take(decision.Choice, count);
            widest += d.frame.before.len + d.frame.after.len + 4096;
            if (d.usual) |q| widest += q.instructions.raw.len + q.criteria.raw.len;
            r.together = try memory.take(u8, 4 * widest);
        }
        r.strings = try memory.take(u8, 4 * widest + 4096 + 3 * @max(how.heads[0].len, how.heads[1].len));
        const most = 4 * widest + (1 << 20);
        r.tokens = try memory.take(u32, most + 2);
        if (templated) {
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
            if (how.decide) |*d| {
                const size = r.decided(w, Json.parse(l), d, n) catch {
                    r.skipped += 1;
                    continue;
                };
                // Shortened, it would lose its question.
                if (size > how.context) {
                    r.long += 1;
                    r.skipped += 1;
                    continue;
                }
                const keep = try memory.take(u32, size);
                @memcpy(keep, r.tokens[0..size]);
                r.list[n] = keep;
                n += 1;
                r.longest = @max(r.longest, size);
                r.total += size;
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
            var size: usize = @min(got, how.context);
            var any = false;
            // A picture is there as a whole or not at all.
            for (r.now[0..r.now_n], 0..) |*s, i| if (s.at + s.tokens() > size) {
                size = @min(size, s.at - 1);
                r.now_n = i;
                r.filled += @intFromBool(i == 0);
                break;
            };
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
            for (r.tokens[0..size], 0..) |t, i| any = any or (i > 0 and t & learned != 0);
            if (!any) {
                r.skipped += 1;
                continue;
            }
            if (size < got) r.cut += 1;
            const keep = try memory.take(u32, size);
            @memcpy(keep, r.tokens[0..size]);
            r.list[n] = keep;
            if (how.sights != null) {
                const own = try memory.take(Shown, r.now_n);
                @memcpy(own, r.now[0..r.now_n]);
                r.seen[n] = own;
                var squares: usize = 0;
                for (own) |*s| squares += 4 * s.tokens();
                r.most_seen = @max(r.most_seen, own.len);
                r.most_squares = @max(r.most_squares, squares);
            }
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
    /// The text of a question with its options, and behind it the letter of
    /// the right one, which alone is learned.
    fn decided(r: *Rows, w: *const words.Words, v: Json, d: *const Decide, which: usize) Bad!usize {
        const q = decision.Question.read(v, d.usual) orelse return error.BadRow;
        var to: std.Io.Writer = .fixed(r.together);
        const choice = try decision.put(d.frame, &to, &q, v.get("state"), v.get("answer"), if (d.seed) |s| random.keyOf(s, &.{ 0xdec1, which }) else null);
        var text: []const u8 = to.buffered();
        if (w.nfc) for (text) |c| if (c >= 0x80) {
            text = r.strings[0 .. unicode.normalize(text, .nfc, r.strings) orelse return error.TextTooLong];
            break;
        };
        const n = try r.put(w, text, &.{}, 0);
        if (n == 0 or n + 1 > r.tokens.len) return error.BadRow;
        r.tokens[n] = d.frame.tokens[choice.right] | learned;
        r.choices[which] = choice;
        if (which == 0) r.question = q else r.one_question = r.one_question and q.same(&r.question);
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
            r.messages[count.*] = .{ .role = role.word(), .content = try r.string(w, m.get("content")), .mark = if (role.is("assistant") and i >= asked and !r.silent(m)) from_model else from_user };
            count.* += 1;
        }
    }
    /// An answer with the weight 0 is read, but not learned.
    fn silent(r: *Rows, m: Json) bool {
        const weight = m.get("weight").float() orelse return false;
        r.weighed = true;
        return weight == 0;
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

    // ── Pictures ────────────────────────────────────────────────────────

    /// The length of a line without the pictures that lie in it.
    fn wordsOf(l: []const u8) usize {
        const before = ";base64,";
        var n = l.len;
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, l, at, before)) |from| {
            const end = std.mem.indexOfScalarPos(u8, l, from, '"') orelse l.len;
            n -= end - (from + before.len);
            at = end;
        }
        return n;
    }
    fn isPicture(part: Json) bool {
        const kind = part.get("type");
        return kind.is("image") or kind.is("image_url") or (!kind.there() and part.get("image").there());
    }
    fn sourceOf(part: Json) Json {
        return for ([_][]const u8{ "image", "image_url", "url", "path" }) |name| {
            if (part.get(name).there()) break part.get(name);
        } else Json{};
    }
    fn sayMore(r: *Rows, s: []const u8) Bad!void {
        if (s.len > r.together.len - r.together_n) return error.TextTooLong;
        @memcpy(r.together[r.together_n..][0..s.len], s);
        r.together_n += s.len;
    }
    fn showIt(r: *Rows, v: Json, how: *const How) Bad!void {
        const by = &how.sights.?;
        if (r.now_n == r.now.len) return error.BadRow;
        r.now[r.now_n] = .{ .what = try by.find(by.context, v) orelse return error.BadRow };
        r.now_n += 1;
        try r.sayMore(by.sign);
    }
    /// The messages of a row; `count` of them. Their texts may be lists of
    /// parts, with pictures among them. The pictures of `images` go where a
    /// part names none itself, or all before the words of the first user.
    fn conversation(r: *Rows, w: *const words.Words, v: Json, how: *const How) Bad!usize {
        r.now_n = 0;
        r.weighed = false;
        r.together_n = 0;
        var given = v.get("images").items();
        var left: usize = 0;
        while (given.next() != null) left += 1;
        given = v.get("images").items();
        var places: usize = 0;
        var it = v.get("messages").items();
        while (it.next()) |m| {
            var parts = m.get("content").items();
            while (parts.next()) |p| if (isPicture(p)) {
                places += @intFromBool(!sourceOf(p).there());
                if (how.sights != null) continue;
                r.blind += 1;
                return error.BadRow;
            };
        }
        if (left > 0 and how.sights == null) {
            r.blind += 1;
            return error.BadRow;
        }
        if (places > 0 and places != left) return error.BadRow;
        var before = places == 0 and left > 0;
        var count: usize = 0;
        it = v.get("messages").items();
        while (it.next()) |m| {
            if (count == r.messages.len) return error.BadRow;
            const role = m.get("role");
            const own = m.get("content");
            const first = before and role.is("user");
            var text: []const u8 = undefined;
            if (first or own.isArray()) {
                const from = r.together_n;
                if (first) while (given.next()) |x| try r.showIt(x, how);
                before = before and !first;
                if (!own.isArray()) try r.sayMore(try r.string(w, own));
                var parts = own.items();
                while (parts.next()) |p| {
                    if (isPicture(p)) {
                        // What the model itself says holds none.
                        if (role.is("assistant") or role.is("system")) return error.BadRow;
                        const source = sourceOf(p);
                        try r.showIt(if (source.there()) source else given.next() orelse return error.BadRow, how);
                    } else try r.sayMore(try r.string(w, if (p.isString()) p else p.get("text")));
                }
                text = r.together[from..r.together_n];
            } else text = try r.string(w, own);
            r.messages[count] = .{ .role = role.word(), .content = text, .mark = if (role.is("assistant") and !r.silent(m)) from_model else from_user };
            count += 1;
        }
        return if (count == 0 or before) error.BadRow else count;
    }
    /// Makes room for the tokens of the pictures among the first `n`. They
    /// and the signs around them are never learned.
    fn spread(r: *Rows, n: usize, pad: u32) Bad!usize {
        const all = r.now[0..r.now_n];
        var signs: usize = 0;
        for (r.tokens[0..n]) |t| signs += @intFromBool(t & ~learned == pad);
        // The words of a row may hold the sign as well.
        if (signs != all.len) return error.BadRow;
        var to = n;
        for (all) |*s| to += s.tokens() - 1;
        if (to > r.tokens.len) return error.TokenCapacity;
        const end = to;
        var from = n;
        var left = all.len;
        var behind = false;
        while (from > 0) {
            from -= 1;
            const t = r.tokens[from];
            if (t & ~learned == pad) {
                left -= 1;
                to -= all[left].tokens();
                @memset(r.tokens[to..][0..all[left].tokens()], pad);
                all[left].at = @intCast(to);
                behind = true;
                continue;
            }
            to -= 1;
            const beside = behind or (from > 0 and r.tokens[from - 1] & ~learned == pad);
            r.tokens[to] = if (beside) t & ~learned else t;
            behind = false;
        }
        return end;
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
            count = try r.conversation(w, v, how);
        }
        const out = try r.room.render(template, &.{ .messages = r.messages[0..count], .bos = w.bos_text, .eos = w.eos_text });
        n = try r.put(w, out.text, out.marks, 0);
        // A row that weighs its answers says itself what is learned.
        if (!how.answers_only and !(how.form == .chat and r.weighed)) for (r.tokens[0..n]) |*t| {
            t.* |= learned;
        };
        return if (how.sights) |*by| r.spread(n, by.pad) else n;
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
                // A blank that the tokenizer puts before a text is not in it.
                var extra: usize = if (w.pieces) |p| @intFromBool(p.leadsAt(start)) else 0;
                for (r.tokens[start..n], start..) |*t, i| {
                    const own = @max(1, w.sizes[t.*]) - extra;
                    extra = 0;
                    const end: usize = @min(at, byte + @max(1, own));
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
                    byte = @min(at, byte + own);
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
            if (x.strips) while (at < s.len and std.ascii.isWhitespace(s[at])) {
                at += 1;
            };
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
    /// Of a model that sees: the pictures of the line, their numbers, and
    /// the places of the tokens.
    pictures: []model.Picture = &.{},
    which: []u32 = &.{},
    axes: [][3]u32 = &.{},

    pub fn init(memory: *Memory, most: usize) error{NotEnoughMemory}!Room {
        return .{ .tokens = try memory.take(u32, most), .targets = try memory.take(i32, most), .segments = try memory.take(model.Segment, most_joined), .rows = try memory.take(u32, most_joined) };
    }
    pub fn sees(r: *Room, memory: *Memory, pictures: usize) error{NotEnoughMemory}!void {
        r.pictures = try memory.take(model.Picture, pictures);
        r.which = try memory.take(u32, pictures);
        r.axes = try memory.take([3]u32, r.tokens.len);
    }
    /// The pictures of a row that begins at `at`; `n` are there already.
    fn show(r: *const Room, list: []const Shown, at: usize, n: usize) void {
        for (list, r.pictures[n..][0..list.len], r.which[n..][0..list.len]) |*s, *p, *o| {
            p.* = .{ .at = @intCast(at + s.at), .high = s.what.high, .wide = s.what.wide, .dots = &.{} };
            o.* = s.what.which;
        }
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
        var shown: usize = 0;
        const split = s.rows.split;
        const each: usize = if (split.len > 0) 2 else 1;
        while (s.look()) |which| {
            const row = s.rows.list[which];
            if (parts > 0 and (n + row.len > s.joined or parts == most_joined)) break;
            if (room) |r| {
                if (s.rows.seen.len > 0) {
                    const list = s.rows.seen[which];
                    if (shown + list.len > r.pictures.len) break;
                    r.show(list, n, shown);
                    shown += list.len;
                }
                if (each == 2) r.segment(row[split[which]..], which, n + split[which], parts + 1);
                r.segment(if (each == 2) row[0..split[which]] else row, which, n, parts);
            }
            n += row.len;
            parts += each;
            s.given += 1;
        }
        if (parts == 0) return null;
        const r = room orelse return .{ .tokens = &.{}, .segments = &.{}, .targets = &.{} };
        var out = r.line(n, parts);
        if (r.axes.len > 0) {
            out.pictures = r.pictures[0..shown];
            out.axes = r.axes[0..n];
            eyes.axes(out.segments, out.pictures, r.axes[0..n]);
        }
        return out;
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

    // An answer with the weight 0 is read and not learned, even when all else
    // would be; a row of such answers teaches nothing.
    const weighed = "{\"messages\":[{\"role\":\"user\",\"content\":\"ab\"},{\"role\":\"assistant\",\"content\":\"b\",\"weight\":0},{\"role\":\"assistant\",\"content\":\"ca\",\"weight\":1}]}\n" ++
        "{\"messages\":[{\"role\":\"user\",\"content\":\"b\"},{\"role\":\"assistant\",\"content\":\"b\",\"weight\":0}]}\n";
    for ([_]bool{ true, false }) |only| {
        S.rows = .{};
        try S.rows.read(&S.memory, &S.w, &S.template, weighed, .{ .form = .chat, .context = 40, .answers_only = only });
        try t.expect(S.rows.list.len == 1 and S.rows.skipped == 1);
        try t.expectEqualSlices(u32, &.{ 6, 3, 5, 0, 1, 5, 7, 5, 6, 0, 5, 1, 5, 7, 5, 6, 0, 5, 2 | l, 0 | l, 5 | l, 7 | l, 5 }, S.rows.list[0]);
    }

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

test "rows to decide: the letter alone is learned, and long rows are left out" {
    const t = std.testing;
    const S = struct {
        var memory: Memory = .{};
        var w: words.Words = .{};
        var rows: Rows = .{};
        var template: jinja.Template = .{};
        var vocab: [9000]u8 = undefined;
    };
    defer S.memory.close();
    // Every byte that is shown as it is has a token: its own number.
    var out: std.Io.Writer = .fixed(&S.vocab);
    try out.writeAll("{\"model\":{\"type\":\"BPE\",\"vocab\":{");
    for (33..127) |c| try out.print("{s}\"{s}{c}\":{d}", .{ if (c > 33) "," else "", if (c == '"' or c == '\\') "\\" else "", @as(u8, @intCast(c)), c });
    try out.writeAll(",\"\u{120}\":32,\"\u{10a}\":10},\"merges\":[]},\"added_tokens\":[{\"id\":6,\"content\":\"<s>\"}],\"pre_tokenizer\":{\"type\":\"ByteLevel\",\"add_prefix_space\":false}}");
    try S.w.open(&S.memory, out.buffered(), "{}", "{% for m in messages %}<s>{{ m.content }}\n{% endfor %}{% if add_generation_prompt %}<s>{% endif %}");
    try S.template.read(S.w.template);
    const frame = try decision.Frame.init(&S.memory, &S.w, &S.template);
    try t.expect(std.mem.eql(u8, frame.before, "<s>") and std.mem.eql(u8, frame.after, "\n<s>") and frame.tokens[0] == 'A');
    const usual: decision.Question = .{ .instructions = .parse("\"q\""), .criteria = .parse("[\"x\",\"y\"]") };
    const text = "{\"state\":\"s\",\"answer\":\"y\"}\n{\"state\":\"s\",\"answer\":\"z\"}\n{\"state\":\"" ++ "s" ** 300 ++ "\",\"answer\":\"x\"}\n" ++
        "{\"type\":\"noul\",\"instructions\":\"r\",\"criteria\":{},\"state\":\"s\",\"answer\":true}\n";
    try S.rows.read(&S.memory, &S.w, &S.template, text, .{ .form = .decision, .context = 200, .decide = .{ .frame = &frame, .usual = &usual } });
    try t.expect(S.rows.list.len == 2 and S.rows.skipped == 2 and S.rows.long == 1 and !S.rows.one_question);
    const first = S.rows.list[0];
    try t.expect(first[0] == 6 and first[1] == 's' and first[first.len - 2] == 6 and first[first.len - 1] == 'B' | learned);
    try t.expectEqual(S.rows.list[1][S.rows.list[1].len - 1], 'A' | learned);
    var given = try Stream.init(&S.memory, &S.rows, null, 400, 2);
    const room = try Room.init(&S.memory, 400);
    const line = given.next(&room).?;
    try t.expectEqual(2, line.segments.len);
    // One target in each, at the end of what is asked.
    var n: usize = 0;
    for (line.targets) |x| n += @intFromBool(x >= 0);
    try t.expect(n == 2 and line.targets[line.segments[1].end - 2] == 'A');
}

test "rows with pictures: in parts, beside the messages, too large, and for a model that does not see" {
    const t = std.testing;
    const S = struct {
        var memory: Memory = .{};
        var w: words.Words = .{};
        var template: jinja.Template = .{};
        var rows: Rows = .{};
        // "x" has 2 by 3 tokens, "y" one, others are not there.
        fn find(_: *anyopaque, v: Json) error{NotEnoughMemory}!?Found {
            const own = if (v.isObject()) v.get("url") else v;
            return if (own.is("x")) .{ .which = 0, .high = 4, .wide = 6 } else if (own.is("y")) .{ .which = 1, .high = 2, .wide = 2 } else null;
        }
    };
    defer S.memory.close();
    const main = "{\"model\":{\"type\":\"BPE\",\"vocab\":{\"a\":0,\"b\":1,\"c\":2,\"u\":3,\"\u{120}\":4,\"\u{10a}\":5,\"s\":8},\"merges\":[]},\"added_tokens\":[{\"id\":6,\"content\":\"<s>\"},{\"id\":7,\"content\":\"<e>\"},{\"id\":9,\"content\":\"<v>\"},{\"id\":10,\"content\":\"<p>\"},{\"id\":11,\"content\":\"<w>\"}],\"pre_tokenizer\":{\"type\":\"ByteLevel\",\"add_prefix_space\":false}}";
    try S.w.open(&S.memory, main, "{\"eos_token\":\"<e>\"}", "{% for m in messages %}<s>{{ m.role[0] }}\n{{ m.content }}\n<e>\n{% endfor %}");
    try S.template.read(S.w.template);
    const reply = ",{\"role\":\"assistant\",\"content\":\"ca\"}]";
    const text =
        "{\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"a\",\"image\":null},{\"type\":\"image\",\"image\":\"x\"},{\"type\":\"image_url\",\"image_url\":{\"url\":\"y\"}},{\"type\":\"text\",\"text\":\"b\"}]}" ++ reply ++ "}\n" ++
        // Beside the messages: before the words, or where a part waits for it.
        "{\"images\":[\"y\"],\"messages\":[{\"role\":\"user\",\"content\":\"b\"}" ++ reply ++ "}\n" ++
        "{\"images\":[\"y\"],\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"b\"},{\"type\":\"image\"}]}" ++ reply ++ "}\n" ++
        // No picture at all is well, too.
        "{\"messages\":[{\"role\":\"user\",\"content\":\"b\"}" ++ reply ++ "}\n" ++
        // One that is not there, one too many, the sign as a word, and one the model shows.
        "{\"images\":[\"z\"],\"messages\":[{\"role\":\"user\",\"content\":\"b\"}" ++ reply ++ "}\n" ++
        "{\"images\":[\"y\",\"y\"],\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"image\"}]}" ++ reply ++ "}\n" ++
        "{\"messages\":[{\"role\":\"user\",\"content\":\"<p>\"}" ++ reply ++ "}\n" ++
        "{\"messages\":[{\"role\":\"user\",\"content\":\"b\"},{\"role\":\"assistant\",\"content\":[{\"type\":\"image\",\"image\":\"y\"}]}]}\n";
    const by: Finder = .{ .context = &S.rows, .find = S.find, .sign = "<v><p><w>", .pad = 10 };
    try S.rows.read(&S.memory, &S.w, &S.template, text, .{ .form = .chat, .context = 64, .sights = by });
    try t.expect(S.rows.list.len == 4 and S.rows.skipped == 4 and S.rows.blind == 0);
    try t.expect(S.rows.most_seen == 2 and S.rows.most_squares == 28);
    const l = learned;
    const p = 10;
    const answer = [_]u32{ 6, 0, 5, 2 | l, 0 | l, 5 | l, 7 | l, 5 };
    try t.expectEqualSlices(u32, &([_]u32{ 6, 3, 5, 0, 9, p, p, p, p, p, p, 11, 9, p, 11, 1, 5, 7, 5 } ++ answer), S.rows.list[0]);
    try t.expect(S.rows.seen[0][0].at == 5 and S.rows.seen[0][1].at == 13 and S.rows.seen[0][1].what.which == 1);
    try t.expectEqualSlices(u32, &([_]u32{ 6, 3, 5, 9, p, 11, 1, 5, 7, 5 } ++ answer), S.rows.list[1]);
    try t.expectEqualSlices(u32, &([_]u32{ 6, 3, 5, 1, 9, p, 11, 5, 7, 5 } ++ answer), S.rows.list[2]);
    try t.expect(S.rows.seen[3].len == 0);

    var room = try Room.init(&S.memory, 64);
    try room.sees(&S.memory, 2);
    var s = try Stream.init(&S.memory, &S.rows, null, 0, 4);
    const line = s.next(&room).?;
    try t.expect(line.pictures.len == 2 and line.pictures[0].wide == 6 and room.which[1] == 1 and line.axes.len == line.tokens.len);
    // Two down, three across; then on from the longer side.
    try t.expectEqual([3]u32{ 5, 6, 7 }, line.axes[10]);
    try t.expectEqual([3]u32{ 8, 8, 8 }, line.axes[11]);
    try t.expectEqual(1, s.next(&room).?.pictures.len);

    // Everything is learned, but no picture and no sign of one.
    S.rows = .{};
    try S.rows.read(&S.memory, &S.w, &S.template, text, .{ .form = .chat, .context = 64, .sights = by, .answers_only = false });
    try t.expectEqualSlices(u32, &.{ 6 | l, 3 | l, 5 | l, 9, p, 11, 1 | l, 5 | l }, S.rows.list[1][0..8]);

    // A picture that does not fit goes with all that follows it.
    S.rows = .{};
    try S.rows.read(&S.memory, &S.w, &S.template, text, .{ .form = .chat, .context = 18, .sights = by, .answers_only = false });
    try t.expectEqualSlices(u32, &.{ 6 | l, 3 | l, 5 | l, 0 | l, 9, p, p, p, p, p, p, 11, 9, p, 11, 1 | l, 5 | l, 7 | l }, S.rows.list[0]);
    S.rows = .{};
    try S.rows.read(&S.memory, &S.w, &S.template, text, .{ .form = .chat, .context = 8, .sights = by, .answers_only = false });
    try t.expect(S.rows.filled == 1 and S.rows.seen[0].len == 0);
    try t.expectEqualSlices(u32, &.{ 6 | l, 3 | l, 5 | l, 0 | l }, S.rows.list[0]);

    // A model that does not see still reads the words in parts.
    S.rows = .{};
    const parts = "{\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"b\"}]}" ++ reply ++ "}\n";
    try S.rows.read(&S.memory, &S.w, &S.template, text ++ parts, .{ .form = .chat, .context = 64 });
    try t.expect(S.rows.blind == 6 and S.rows.list.len == 3 and S.rows.seen.len == 0);
}
