//! Text to tokens and back, with the vocabulary that lies in a GGUF. Two
//! kinds: byte pairs merged by rank (zpm's tokenizer), and pieces merged by
//! score as SentencePiece does it.
const std = @import("std");
const bpe = @import("tokenizer");
const gguf = @import("gguf");
const unicode = @import("unicode");
const Words = @import("train").words.Words;
const exported = @import("model_export");
const Storage = exported.Storage;
const Model = @import("model.sig").Model;

pub const Added = struct { text: []const u8, id: u32 };
const blank = "\u{2581}";

const Kind = enum(u8) { plain = 1, unknown = 2, control = 3, own = 4, unused = 5, byte = 6, _ };

pub const Text = struct {
    words: Words = .{},
    way: enum { pairs, tekken, o200k, pieces } = .pairs,
    texts: [][]const u8 = &.{},
    kinds: []Kind = &.{},
    scores: []f32 = &.{},
    /// Tokens that stand for themselves in a template, never in a message.
    added: []Added = &.{},
    starts: [256]bool = @splat(false),
    bos: ?u32 = null,
    eos: ?u32 = null,
    unknown: ?u32 = null,
    /// A conversation begins with `bos`.
    begins: bool = false,
    /// A blank goes before every text.
    leads: bool = false,
    /// Every token that ends an answer.
    ends: [8]u32 = undefined,
    end_count: usize = 0,

    // For pieces.
    slots: []u32 = &.{},
    bytes: [256]?u32 = @splat(null),
    space: []u8 = &.{},
    links: []Link = &.{},
    heap: []Pair = &.{},

    const Link = struct { at: u32, len: u32, before: u32, after: u32 };
    const Pair = struct { score: f32, left: u32, len: u32 };
    const none = std.math.maxInt(u32);
    const chunk = 1 << 14;

    /// Points into the model's file; `t` stays where it is.
    pub fn open(t: *Text, m: *Model) (@import("model.sig").Error)!void {
        return t.openIn(m, 4 << 20);
    }
    /// `room`: bytes to write a text in anew, up to three for each of its own.
    pub fn openIn(t: *Text, m: *Model, room: usize) (@import("model.sig").Error)!void {
        t.* = .{};
        const kind = m.text("tokenizer.ggml.model") orelse return m.no("the file has no tokenizer", .{});
        const list = (m.key("tokenizer.ggml.tokens") orelse return m.no("the file has no vocabulary", .{})).items() orelse return error.Damaged;
        if (list.kind != .string or list.count == 0 or list.count > m.vocabulary) return error.Damaged;
        const count: usize = @intCast(list.count);
        t.texts = try take(m, []const u8, count);
        t.kinds = try take(m, Kind, count);
        @memset(t.kinds, .plain);
        var it = list;
        for (t.texts) |*s| s.* = it.nextStr() orelse return error.Damaged;
        if (m.key("tokenizer.ggml.token_type")) |k| {
            var of = k.items() orelse return error.Damaged;
            for (t.kinds) |*to| to.* = @fromBackingInt(@intCast(std.math.cast(u8, of.nextUnsigned() orelse break) orelse return error.Damaged));
        }
        var n: usize = 0;
        for (t.kinds, t.texts) |k, s| n += @intFromBool((k == .control or k == .own) and s.len > 0);
        t.added = try take(m, Added, n);
        n = 0;
        for (t.kinds, t.texts, 0..) |k, s, id| if ((k == .control or k == .own) and s.len > 0) {
            t.added[n] = .{ .text = s, .id = @intCast(id) };
            t.starts[s[0]] = true;
            n += 1;
        };
        t.space = try take(m, u8, room);

        if (std.mem.eql(u8, kind, "gpt2")) {
            try t.openPairs(m, list);
        } else if (std.mem.eql(u8, kind, "llama")) {
            try t.openPieces(m);
        } else return m.no("its tokenizer is of the kind \"{s}\", which is not known here", .{kind[0..@min(kind.len, 40)]});

        t.bos = t.known(m, "bos");
        t.eos = t.known(m, "eos");
        t.unknown = t.known(m, "unknown");
        t.begins = m.flag("tokenizer.ggml.add_bos_token") orelse (t.way == .pieces or t.begins);
        inline for (.{ "eos", "eot", "eom" }) |name| if (t.known(m, name)) |id| t.addEnd(id);
        for ([_][]const u8{ "<|im_end|>", "<|eot_id|>", "<|eom_id|>", "<|end_of_text|>", "<|endoftext|>", "<end_of_turn>", "<|end|>" }) |name| {
            if (t.special(name)) |id| if (t.kinds[id] == .control) t.addEnd(id);
        }
        if (t.end_count == 0) return m.no("the file does not say which token ends an answer", .{});
    }
    fn take(m: *Model, comptime T: type, n: usize) error{NotEnoughMemory}![]T {
        return m.space.take(T, n) catch error.NotEnoughMemory;
    }
    fn known(t: *const Text, m: *const Model, comptime name: []const u8) ?u32 {
        const id = m.number("tokenizer.ggml." ++ name ++ "_token_id") orelse return null;
        return if (id < t.texts.len) @intCast(id) else null;
    }
    fn addEnd(t: *Text, id: u32) void {
        if (t.isEnd(id) or t.end_count == t.ends.len) return;
        t.ends[t.end_count] = id;
        t.end_count += 1;
    }
    pub fn isEnd(t: *const Text, id: u32) bool {
        return std.mem.indexOfScalar(u32, t.ends[0..t.end_count], id) != null;
    }

    fn openPairs(t: *Text, m: *Model, list: exported.gguf.Items) !void {
        const pre = m.text("tokenizer.ggml.pre") orelse "default";
        const Pre = enum { @"llama-bpe", llama3, @"llama-v3", qwen2, @"deepseek-r1-qwen", qwen35, smollm, @"gpt-2", refact, dbrx, @"smaug-bpe", glm4, @"chatglm-bpe", tekken, @"gpt-4o", llama4, inkling2, other };
        const w = &t.words;
        switch (std.meta.stringToEnum(Pre, pre) orelse .other) {
            .@"llama-bpe", .llama3, .@"llama-v3" => {
                w.cut = .llama;
                w.whole = true;
                t.begins = true;
            },
            .dbrx => w.cut = .llama,
            .@"smaug-bpe" => {
                w.cut = .llama;
                w.whole = true;
            },
            .glm4, .@"chatglm-bpe" => {
                w.cut = .llama;
                w.whole = true;
                // An answer ends where another begins to speak.
                for ([_][]const u8{ "<|user|>", "<|observation|>" }) |name| if (t.special(name)) |id| t.addEnd(id);
            },
            .qwen2, .@"deepseek-r1-qwen" => {
                w.cut = .qwen;
                w.nfc = std.mem.eql(u8, pre, "qwen2");
            },
            .qwen35 => {
                w.cut = .qwen_marks;
                w.nfc = true;
            },
            .smollm => w.cut = .gpt2_digits,
            .@"gpt-2", .refact => w.cut = .gpt2,
            // (those of Llama 4 and Muse are cut as GPT-4o's)
            .tekken, .@"gpt-4o", .llama4, .inkling2 => |cut| {
                t.way = if (cut == .tekken) .tekken else .o200k;
                w.whole = true;
            },
            .other => return m.no("its tokenizer cuts text in the way \"{s}\", which is not known here", .{pre[0..@min(pre.len, 40)]}),
        }
        const merges = (m.key("tokenizer.ggml.merges") orelse return m.no("the file has no merges for its tokenizer", .{})).items() orelse return error.Damaged;
        const file = m.parts[0];
        w.table.bytes = file;
        w.vocabulary = &(try take(m, @TypeOf(w.vocabulary.*), 1))[0];
        w.merges = &(try take(m, @TypeOf(w.merges.*), 1))[0];
        const at = struct {
            fn f(all: []const u8, part: []const u8) usize {
                return @intFromPtr(part.ptr) - @intFromPtr(all.ptr);
            }
        }.f;
        w.vocabulary.build(t.source(), .{ .present = true, .element_type = 8, .count = list.count, .data_offset = at(file, list.bytes) }) catch return m.no("its vocabulary is too large or damaged", .{});
        const wrong = "its tokenizer's merges are too many or damaged";
        w.merges.build(t.source(), .{ .present = true, .element_type = 8, .count = merges.count, .data_offset = at(file, merges.bytes) }, w.vocabulary) catch |err| {
            if (err != error.UnknownMergeToken) return m.no(wrong, .{});
            // Some files lost a token on their way, and merges still name it.
            // The others are written down again behind the file.
            const good = try take(m, u8, merges.bytes.len);
            var len: usize = 0;
            var count: usize = 0;
            var all = merges;
            while (all.nextStr()) |line| {
                var whole: [1024]u8 = undefined;
                const gap = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
                const joined = std.fmt.bufPrint(&whole, "{s}{s}", .{ line[0..gap], line[gap + 1 ..] }) catch continue;
                for ([_][]const u8{ line[0..gap], line[gap + 1 ..], joined }) |s| {
                    if (w.vocabulary.lookup(t.source(), s) == null) break;
                } else {
                    std.mem.writeInt(u64, good[len..][0..8], line.len, .little);
                    @memcpy(good[len + 8 ..][0..line.len], line);
                    len += 8 + line.len;
                    count += 1;
                }
            }
            const Two = struct {
                parts: [2][]const u8,
                fn readAt(raw: *const anyopaque, offset: u64, out: []u8) bool {
                    const s: *const @This() = @ptrCast(@alignCast(raw));
                    const second = offset >= s.parts[0].len;
                    const part = s.parts[@intFromBool(second)];
                    const from = if (second) offset - s.parts[0].len else offset;
                    if (from > part.len or out.len > part.len - from) return false;
                    @memcpy(out, part[@intCast(from)..][0..out.len]);
                    return true;
                }
            };
            const two: Two = .{ .parts = .{ file, good[0..len] } };
            w.merges.build(.{ .context = @ptrCast(&two), .size = file.len + len, .read_at = Two.readAt }, .{ .present = true, .element_type = 8, .count = count, .data_offset = file.len }, w.vocabulary) catch return m.no(wrong, .{});
        };
        w.added = try take(m, @typeInfo(@TypeOf(w.added)).pointer.child, t.added.len);
        for (w.added, t.added) |*to, a| to.* = .{ .text = a.text, .id = a.id };
    }
    fn source(t: *const Text) gguf.Source {
        const Bytes = struct {
            fn readAt(raw: *const anyopaque, offset: u64, out: []u8) bool {
                const s: *const []const u8 = @ptrCast(@alignCast(raw));
                if (offset > s.len or out.len > s.len - offset) return false;
                @memcpy(out, s.*[@intCast(offset)..][0..out.len]);
                return true;
            }
        };
        return .{ .context = @ptrCast(&t.words.table.bytes), .size = t.words.table.bytes.len, .read_at = Bytes.readAt };
    }

    fn openPieces(t: *Text, m: *Model) !void {
        t.way = .pieces;
        t.leads = m.flag("tokenizer.ggml.add_space_prefix") orelse true;
        t.scores = try take(m, f32, t.texts.len);
        const scores = (m.key("tokenizer.ggml.scores") orelse return m.no("the file has no scores for its tokenizer", .{})).items() orelse return error.Damaged;
        if (scores.kind != .f32 or scores.bytes.len < 4 * t.scores.len) return error.Damaged;
        @memcpy(std.mem.sliceAsBytes(t.scores), scores.bytes[0 .. 4 * t.scores.len]);
        const lost = std.mem.allEqual(f32, t.scores, t.scores[0]);
        const size = std.math.ceilPowerOfTwo(usize, 2 * t.texts.len) catch return error.Damaged;
        t.slots = try take(m, u32, size);
        t.links = try take(m, Link, chunk);
        t.heap = try take(m, Pair, 3 * chunk);
        @memset(t.slots, none);
        for (t.texts, t.kinds, 0..) |s, kind, id| {
            if (kind == .byte) {
                if (s.len == 6) t.bytes[std.fmt.parseInt(u8, s[3..5], 16) catch return error.Damaged] = @intCast(id);
                continue;
            }
            if (kind == .control or kind == .unknown or kind == .unused) continue;
            var i = std.hash.Wyhash.hash(0, s) & (size - 1);
            while (t.slots[i] != none) : (i = (i + 1) & (size - 1)) {}
            t.slots[i] = @intCast(id);
        }
        if (!lost) return;
        // Some files have merges in the place of scores: the first of them
        // that makes a piece is its place in the order. Without those the
        // pieces stand as they were learned.
        const merges = if (m.key("tokenizer.ggml.merges")) |k| k.items() orelse return error.Damaged else {
            for (t.scores, 0..) |*s, id| s.* = -@as(f32, @floatFromInt(id));
            return;
        };
        @memset(t.scores, -std.math.inf(f32));
        var of = merges;
        var rank: f32 = 0;
        while (of.nextStr()) |line| : (rank += 1) {
            var whole: [512]u8 = undefined;
            const gap = std.mem.findScalarPos(u8, line, 1, ' ') orelse return error.Damaged;
            if (line.len > whole.len) continue;
            const s = std.fmt.bufPrint(&whole, "{s}{s}", .{ line[0..gap], line[gap + 1 ..] }) catch unreachable;
            if (t.lookup(s)) |id| t.scores[id] = @max(t.scores[id], -rank);
        }
    }
    fn lookup(t: *const Text, s: []const u8) ?u32 {
        var i = std.hash.Wyhash.hash(0, s) & (t.slots.len - 1);
        while (t.slots[i] != none) : (i = (i + 1) & (t.slots.len - 1)) if (std.mem.eql(u8, t.texts[t.slots[i]], s)) return t.slots[i];
        return null;
    }

    /// The token written exactly so, when it is one of the added ones.
    pub fn special(t: *const Text, name: []const u8) ?u32 {
        for (t.added) |a| if (std.mem.eql(u8, a.text, name)) return a.id;
        return null;
    }
    /// The token for a word not written yet, that models which refine their
    /// text have. Their files call themselves like the model they came from.
    pub fn unwritten(t: *const Text) ?u32 {
        return for ([_][]const u8{ "<|MASK|>", "<MASK>", "<|mask|>", "|<MASK>|" }) |name| {
            if (t.special(name)) |id| break id;
        } else null;
    }
    /// The longest added token at the start of `text`.
    pub fn addedAt(t: *const Text, text: []const u8) ?Added {
        if (!t.starts[text[0]]) return null;
        var best: ?Added = null;
        for (t.added) |a| if (std.mem.startsWith(u8, text, a.text) and (best == null or a.text.len > best.?.text.len)) {
            best = a;
        };
        return best;
    }

    /// Plain text to tokens; how many.
    pub fn encode(t: *Text, text: []const u8, out: []u32) error{ TokenCapacity, TextTooLong }!usize {
        if (text.len == 0) return 0;
        switch (t.way) {
            .pieces => return t.encodePieces(text, out),
            else => {
                const form = if (!t.words.nfc or unicode.isNfc(text)) text else t.space[0 .. unicode.normalize(text, .nfc, t.space) orelse return error.TextTooLong];
                if (t.way == .pairs) return t.words.encode(form, out, 0) catch return error.TokenCapacity;
                var n: usize = 0;
                var at: usize = 0;
                while (at < form.len) {
                    const piece = form[at..][0..pieceOf(form[at..], t.way == .o200k)];
                    at += piece.len;
                    if (n == out.len) return error.TokenCapacity;
                    var b: [512]u8 = undefined;
                    if (piece.len <= b.len / 2) {
                        var k: usize = 0;
                        for (piece) |c| k += bpe.encodeByte(c, b[k..][0..2]);
                        if (t.words.vocabulary.lookup(t.source(), b[0..k])) |id| {
                            out[n] = id;
                            n += 1;
                            continue;
                        }
                    }
                    n = bpe.encodePiece(t.source(), t.words.vocabulary, t.words.merges, piece, out, n) catch return error.TokenCapacity;
                }
                return n;
            },
        }
    }

    fn encodePieces(t: *Text, text: []const u8, out: []u32) error{ TokenCapacity, TextTooLong }!usize {
        // Blanks become signs of their own.
        var len: usize = 0;
        if (t.leads) {
            @memcpy(t.space[0..blank.len], blank);
            len = blank.len;
        }
        for (text) |c| {
            if (t.space.len - len < blank.len) return error.TextTooLong;
            if (c == ' ') {
                @memcpy(t.space[len..][0..blank.len], blank);
                len += blank.len;
            } else {
                t.space[len] = c;
                len += 1;
            }
        }
        var rest: []const u8 = t.space[0..len];
        var n: usize = 0;
        while (rest.len > 0) {
            // No piece has a blank after another sign, so words can be cut
            // apart; one longer than the room is cut anywhere.
            var end: usize = 0;
            var signs: usize = 0;
            var cut: usize = 0;
            while (end < rest.len and signs < chunk) : (signs += 1) {
                if (end > 0 and std.mem.startsWith(u8, rest[end..], blank) and !std.mem.endsWith(u8, rest[0..end], blank)) cut = end;
                end += signLength(rest[end..]);
            }
            if (end < rest.len and cut > 0) end = cut;
            n = try t.merge(rest[0..end], out, n);
            rest = rest[end..];
        }
        return n;
    }
    fn signLength(s: []const u8) usize {
        return @min(s.len, std.unicode.utf8ByteSequenceLength(s[0]) catch 1);
    }
    fn merge(t: *Text, text: []const u8, out: []u32, start: usize) error{TokenCapacity}!usize {
        var count: u32 = 0;
        var at: usize = 0;
        while (at < text.len) : (count += 1) {
            const len = signLength(text[at..]);
            t.links[count] = .{ .at = @intCast(at), .len = @intCast(len), .before = count -% 1, .after = count + 1 };
            at += len;
        }
        t.links[count - 1].after = none;
        var size: usize = 0;
        for (0..count - 1) |i| t.offer(text, @intCast(i), &size);
        while (size > 0) {
            const best = t.pop(&size);
            const l = &t.links[best.left];
            // Gone or grown since it was offered.
            if (l.len == 0 or l.after == none) continue;
            const r = &t.links[l.after];
            if (l.len + r.len != best.len) continue;
            l.len = best.len;
            r.len = 0;
            l.after = r.after;
            if (l.after != none) t.links[l.after].before = best.left;
            if (l.before != none) t.offer(text, l.before, &size);
            if (l.after != none) t.offer(text, best.left, &size);
        }
        var n = start;
        var i: u32 = 0;
        while (i != none) : (i = t.links[i].after) {
            const s = text[t.links[i].at..][0..t.links[i].len];
            if (t.lookup(s)) |id| {
                if (n == out.len) return error.TokenCapacity;
                out[n] = id;
                n += 1;
            } else for (s) |c| {
                if (n == out.len) return error.TokenCapacity;
                out[n] = t.bytes[c] orelse t.unknown orelse continue;
                n += 1;
            }
        }
        return n;
    }
    /// The higher score first, then the one further left.
    fn sooner(a: Pair, b: Pair) bool {
        return a.score > b.score or (a.score == b.score and a.left < b.left);
    }
    fn offer(t: *Text, text: []const u8, left: u32, size: *usize) void {
        const l = t.links[left];
        const len = l.len + t.links[l.after].len;
        const id = t.lookup(text[l.at..][0..len]) orelse return;
        const p: Pair = .{ .score = t.scores[id], .left = left, .len = len };
        var i = size.*;
        size.* += 1;
        while (i > 0 and sooner(p, t.heap[(i - 1) / 2])) : (i = (i - 1) / 2) t.heap[i] = t.heap[(i - 1) / 2];
        t.heap[i] = p;
    }
    fn pop(t: *Text, size: *usize) Pair {
        const top = t.heap[0];
        size.* -= 1;
        const last = t.heap[size.*];
        var i: usize = 0;
        while (2 * i + 1 < size.*) {
            var c = 2 * i + 1;
            if (c + 1 < size.* and sooner(t.heap[c + 1], t.heap[c])) c += 1;
            if (!sooner(t.heap[c], last)) break;
            t.heap[i] = t.heap[c];
            i = c;
        }
        t.heap[i] = last;
        return top;
    }

    /// The bytes a token stands for; an added one as it is written. `first`:
    /// it begins an answer, whose leading blank is not part of it.
    pub fn decode(t: *const Text, id: u32, first: bool, out: []u8) []const u8 {
        if (id >= t.texts.len) return "";
        const s = t.texts[id];
        const kind = t.kinds[id];
        if (kind == .control or kind == .own) return s[0..@min(s.len, out.len)];
        if (t.way != .pieces) return t.words.decode(id, out);
        if (kind == .byte) {
            for (t.bytes, 0..) |b, c| if (b == id) {
                out[0] = @intCast(c);
                return out[0..1];
            };
            return "";
        }
        var n: usize = 0;
        var at: usize = 0;
        if (first and t.leads and std.mem.startsWith(u8, s, blank)) at = blank.len;
        while (at < s.len and n < out.len) : (n += 1) {
            const is = std.mem.startsWith(u8, s[at..], blank);
            out[n] = if (is) ' ' else s[at];
            at += if (is) blank.len else 1;
        }
        return out[0..n];
    }
};

// ── Mistral's and GPT-4o's way of cutting ───────────────────────────────────

/// `upper`: Lu, Lt; `lower`: Ll; `either`: letters without case, and marks.
const Sign = enum { none, upper, lower, either, mark, number, space, newline, other };
fn sign(text: []const u8, at: *usize) Sign {
    if (at.* >= text.len) return .none;
    const cp = unicode.decode(text, at);
    if (cp == '\r' or cp == '\n') return .newline;
    return switch (unicode.generalCategory(cp)) {
        .Lu, .Lt => .upper,
        .Ll => .lower,
        .Lm, .Lo => .either,
        .Mn, .Mc, .Me => .mark,
        .Nd, .Nl, .No => .number,
        else => if (unicode.isWhiteSpace(cp)) .space else .other,
    };
}
const longest = 2048;
/// The end of a word at `from`. `small`: it has to end in a part that may be
/// lower case; without, any that begins with one that may be upper case.
fn wordAt(text: []const u8, from: usize, small: bool) ?usize {
    var end = from;
    var last: ?usize = null;
    while (end < longest) {
        var next = end;
        const s = sign(text, &next);
        if (s != .upper and s != .either and s != .mark) break;
        end = next;
        if (s != .upper) last = next;
    }
    const upper = end;
    while (end < longest) {
        var next = end;
        const s = sign(text, &next);
        if (s != .lower and s != .either and s != .mark) break;
        end = next;
    }
    if (!small) return if (upper > from) end else null;
    return if (end > upper) end else last;
}
/// Mistral's way, or with `o200k` that of GPT-4o, which keeps what is said
/// with an apostrophe at its word, and up to three digits together.
fn pieceOf(text: []const u8, o200k: bool) usize {
    var after: usize = 0;
    const first = sign(text, &after);
    const lead = first == .mark or first == .space or first == .other;
    for ([_]bool{ true, false }) |small| {
        const end = (if (lead) wordAt(text, after, small) else null) orelse wordAt(text, 0, small) orelse continue;
        if (!o200k or end == text.len or text[end] != '\'') return end;
        for ([_][]const u8{ "s", "t", "re", "ve", "m", "ll", "d" }) |tail| {
            if (std.ascii.startsWithIgnoreCase(text[end + 1 ..], tail)) return end + 1 + tail.len;
        }
        return end;
    }
    if (first == .number) {
        for (0..if (o200k) 2 else 0) |_| {
            var next = after;
            if (sign(text, &next) != .number) break;
            after = next;
        }
        return after;
    }
    // Signs, with a blank before and line ends after them.
    var end: usize = if (text[0] == ' ') 1 else 0;
    const start = end;
    while (end < longest) {
        var next = end;
        const s = sign(text, &next);
        if (s != .mark and s != .other) break;
        end = next;
    }
    if (end > start) {
        while (end < text.len and (text[end] == '\r' or text[end] == '\n' or text[end] == '/')) end += 1;
        return end;
    }
    // White space: up to its last line end, or all but the one before a word.
    end = 0;
    var line: usize = 0;
    var last: usize = 0;
    while (end < longest) {
        var next = end;
        const s = sign(text, &next);
        if (s != .space and s != .newline) break;
        last = end;
        end = next;
        if (s == .newline) line = end;
    }
    if (line != 0) return line;
    return if (end == text.len or last == 0) end else last;
}

test "cutting as GPT-4o's pattern does" {
    var rest: []const u8 = "I'LL say 12345 it's'x";
    for ([_][]const u8{ "I'LL", " say", " ", "123", "45", " it's", "'x" }) |want| {
        const n = pieceOf(rest, true);
        try std.testing.expectEqualStrings(want, rest[0..n]);
        rest = rest[n..];
    }
}
test "cutting as Mistral's pattern does" {
    const Case = struct { []const u8, []const []const u8 };
    for ([_]Case{
        .{ "HelloWorld ABCdef, 12\n\n x", &.{ "Hello", "World", " ABCdef", ",", " ", "1", "2", "\n\n", " x" } },
        .{ "it's  a/b //\n(\u{4f60}\u{597d}A)", &.{ "it", "'s", " ", " a", "/b", " //\n", "(\u{4f60}\u{597d}", "A", ")" } },
        .{ " \n  end  ", &.{ " \n", " ", " end", "  " } },
    }) |c| {
        var rest = c[0];
        for (c[1]) |want| {
            const n = pieceOf(rest, false);
            try std.testing.expectEqualStrings(want, rest[0..n]);
            rest = rest[n..];
        }
        try std.testing.expectEqual(0, rest.len);
    }
}
