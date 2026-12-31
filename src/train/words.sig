//! Text to tokens for the byte-level tokenizers of the Llama 3 and Qwen
//! families, out of a model's own tokenizer.json. The merging is zpm's
//! tokenizer; here are the vocabulary's reading, the added tokens and the
//! three ways these families cut a text into pieces.
const std = @import("std");
const gguf = @import("gguf");
const head = @import("model_export").gguf;
const bpe = @import("tokenizer");
const index = @import("tokenizer_index");
const unicode = @import("unicode");
const Value = @import("json.sig").Value;
const Memory = @import("memory.sig").Memory;
const older = @import("pieces.sig");

const Vocabulary = index.VocabularyIndex(1 << 18, 1 << 19);
// (GPT-4o's and Muse's have more than 400,000)
const Merges = index.MergeIndex(1 << 20, 2048);

pub const Error = error{ TokenizerBroken, TokenizerUnsupported, NotEnoughMemory, TokenCapacity };

const Cut = enum {
    /// Digits one at a time; a word takes one sign before it.
    qwen,
    /// The same with up to three digits at once.
    llama,
    /// As `qwen`, and marks belong to words.
    qwen_marks,
    /// GPT-2's: only a space may come before a word.
    gpt2,
    /// GPT-2's after every digit was cut out.
    gpt2_digits,
};
/// `sign`: no text, it only steers the model.
/// `strips`: the blanks and line ends behind it are not read.
const Added = struct { text: []const u8, id: u32, sign: bool = false, strips: bool = false };

pub const Words = struct {
    vocabulary: *Vocabulary = undefined,
    merges: *Merges = undefined,
    table: Bytes = .{},
    /// Bytes of text each token stands for.
    sizes: []u16 = &.{},
    added: []Added = &.{},
    /// First bytes of the added tokens.
    starts: [256]bool = @splat(false),
    cut: Cut = .qwen,
    nfc: bool = false,
    /// A whole piece that is a token is not merged.
    whole: bool = false,
    bos: ?u32 = null,
    eos: ?u32 = null,
    bos_text: []const u8 = "",
    eos_text: []const u8 = "",
    /// A text begins with `bos`.
    begins: bool = false,
    /// Signs that the tokenizer puts before and after a text by itself.
    around: [2][4]u32 = undefined,
    arounds: [2]u8 = .{ 0, 0 },
    template: []const u8 = "",
    /// The older kind, which spells in bytes; then there are no `vocabulary`
    /// and no `merges`.
    pieces: ?*older.Pieces = null,
    /// What cannot be used, for the message.
    trouble: []const u8 = "",

    const Bytes = struct {
        bytes: []const u8 = "",
        fn readAt(raw: *const anyopaque, offset: u64, out: []u8) bool {
            const s: *const Bytes = @ptrCast(@alignCast(raw));
            if (offset > s.bytes.len or out.len > s.bytes.len - offset) return false;
            @memcpy(out, s.bytes[@intCast(offset)..][0..out.len]);
            return true;
        }
    };
    fn source(w: *const Words) gguf.Source {
        return .{ .context = &w.table, .size = w.table.bytes.len, .read_at = Bytes.readAt };
    }

    /// `main` is tokenizer.json; `config` is tokenizer_config.json and
    /// `template` a file with the chat template, both may be empty. All stay
    /// in place, and so does `w`.
    pub fn open(w: *Words, memory: *Memory, main: []const u8, config: []const u8, template: []const u8) Error!void {
        w.* = .{};
        const file = Value.parse(main);
        const model = file.get("model");
        if (!file.there() or !model.get("vocab").isObject()) return w.no("vocabulary", error.TokenizerBroken);
        if (model.get("type").there() and !model.get("type").is("BPE")) return w.no("its kind is not one of GPT-2, Llama 2, Llama 3, Gemma and Qwen", error.TokenizerUnsupported);
        const spelled = model.get("byte_fallback").yes(false);
        w.whole = model.get("ignore_merges").yes(false);
        const leads = if (spelled) older.leadsOf(file) orelse return w.no("way of treating blanks", error.TokenizerUnsupported) else .none;
        if (!spelled) {
            try w.normalizer(file.get("normalizer"));
            try w.cutter(file.get("pre_tokenizer"));
        }

        // The vocabulary by number, then as the index wants it.
        const most: usize = if (spelled) 1 << 19 else 1 << 18;
        const texts = try memory.take([]const u8, most);
        const room = try memory.take(u8, main.len + (4 << 20));
        var used: usize = 0;
        var count: usize = 0;
        var it = model.get("vocab").members();
        while (it.next()) |m| {
            const id = m.value.int() orelse return w.no("vocabulary", error.TokenizerBroken);
            if (id < 0 or id >= most) return w.no("size", error.TokenizerUnsupported);
            const s = m.key.text(room[used..]) catch return w.no("vocabulary", error.TokenizerBroken);
            if (s.ptr == room[used..].ptr) used += s.len;
            texts[@intCast(id)] = s;
            count = @max(count, @as(usize, @intCast(id)) + 1);
        }
        const plain = count;
        w.added = try memory.take(Added, 8192);
        var n_added: usize = 0;
        var list = file.get("added_tokens").items();
        while (list.next()) |t| {
            const id = t.get("id").int() orelse return w.no("added tokens", error.TokenizerBroken);
            if (id < 0 or id >= most or n_added == w.added.len) return w.no("added tokens", error.TokenizerUnsupported);
            const s = t.get("content").text(room[used..]) catch return w.no("added tokens", error.TokenizerBroken);
            if (s.len == 0) continue;
            if (s.ptr == room[used..].ptr) used += s.len;
            w.added[n_added] = .{ .text = s, .id = @intCast(id), .sign = t.get("special").yes(false), .strips = t.get("rstrip").yes(false) };
            n_added += 1;
            w.starts[s[0]] = true;
            texts[@intCast(id)] = s;
            count = @max(count, @as(usize, @intCast(id)) + 1);
        }
        w.added = w.added[0..n_added];

        const merges = model.get("merges");
        if (spelled) {
            const skip = try memory.take(bool, count);
            for (w.added) |a| skip[a.id] = a.sign;
            w.pieces = &(try memory.take(older.Pieces, 1))[0];
            w.pieces.?.* = try .init(memory, texts[0..count], skip, leads, if (model.get("unk_token").isString()) w.special(model.get("unk_token").word()) else null);
            w.sizes = try memory.take(u16, count);
            for (texts[0..count], w.sizes) |t, *s| {
                if (t.len > 0xffff) return w.no("a very long token", error.TokenizerUnsupported);
                s.* = @intCast(older.Pieces.sizeOf(t));
            }
            for (w.added) |a| w.sizes[a.id] = @intCast(a.text.len);
            var number: usize = 0;
            var all = merges.items();
            while (all.next()) |m| : (number += 1) {
                var both: [2][1024]u8 = undefined;
                if (m.isString()) {
                    const s = m.text(&both[0]) catch return w.no("merges", error.TokenizerBroken);
                    const gap = std.mem.indexOfScalarPos(u8, s, 1, ' ') orelse return w.no("merges", error.TokenizerBroken);
                    try w.pieces.?.learn(s[0..gap], s[gap + 1 ..], number);
                } else {
                    var half = m.items();
                    const one = (half.next() orelse Value{}).text(&both[0]) catch return w.no("merges", error.TokenizerBroken);
                    const two = (half.next() orelse Value{}).text(&both[1]) catch return w.no("merges", error.TokenizerBroken);
                    try w.pieces.?.learn(one, two, number);
                }
            }
            return w.settings(memory, file, config, template, room[used..]);
        }
        var size: usize = used + 64 * most;
        for (texts[0..count]) |t| size += t.len + 32;
        size += merges.raw.len + 8 * most * 4;
        const table = try memory.take(u8, size);
        var at: usize = 0;
        w.sizes = try memory.take(u16, count);
        for (texts[0..count], w.sizes, 0..) |t, *s, i| {
            if (t.len == 0) {
                const name = std.fmt.bufPrint(table[at + 8 ..], "[PAD{d}]", .{i}) catch unreachable;
                std.mem.writeInt(u64, table[at..][0..8], name.len, .little);
                at += 8 + name.len;
                continue;
            }
            if (t.len > 0xffff) return w.no("a very long token", error.TokenizerUnsupported);
            std.mem.writeInt(u64, table[at..][0..8], t.len, .little);
            @memcpy(table[at + 8 ..][0..t.len], t);
            at += 8 + t.len;
            for (t) |c| s.* += @intFromBool(c & 0xc0 != 0x80);
        }
        for (w.added) |a| w.sizes[a.id] = @intCast(a.text.len);
        const merges_at = at;
        var merges_n: usize = 0;
        list = merges.items();
        while (list.next()) |m| {
            const to = table[at + 8 ..];
            var len: usize = 0;
            if (m.isString()) {
                const s = m.text(to) catch return w.no("merges", error.TokenizerBroken);
                if (s.ptr != to.ptr) @memcpy(to[0..s.len], s);
                len = s.len;
            } else {
                var half = m.items();
                for (0..2) |k| {
                    const s = (half.next() orelse Value{}).text(to[len..]) catch return w.no("merges", error.TokenizerBroken);
                    if (s.ptr != to[len..].ptr) @memcpy(to[len..][0..s.len], s);
                    len += s.len;
                    if (k == 0) {
                        to[len] = ' ';
                        len += 1;
                    }
                }
            }
            std.mem.writeInt(u64, table[at..][0..8], len, .little);
            at += 8 + len;
            merges_n += 1;
        }
        w.table.bytes = table[0..at];
        w.vocabulary = &(try memory.take(Vocabulary, 1))[0];
        w.merges = &(try memory.take(Merges, 1))[0];
        w.vocabulary.build(w.source(), .{ .present = true, .element_type = 8, .count = count }) catch return w.no("vocabulary", error.TokenizerUnsupported);
        w.merges.build(w.source(), .{ .present = true, .element_type = 8, .count = merges_n, .data_offset = merges_at }, w.vocabulary) catch return w.no("merges", error.TokenizerUnsupported);
        if (plain == 0) return w.no("vocabulary", error.TokenizerBroken);
        return w.settings(memory, file, config, template, room[used..]);
    }
    /// What the second file says, and what stands around every text.
    fn settings(w: *Words, memory: *Memory, file: Value, config: []const u8, template: []const u8, room: []u8) Error!void {
        const c = Value.parse(config);
        w.bos_text = nameOf(c.get("bos_token"), room);
        w.eos_text = nameOf(c.get("eos_token"), room[w.bos_text.len..]);
        w.bos = w.special(w.bos_text);
        w.eos = w.special(w.eos_text);
        if (w.bos != null) {
            var b: [300]u8 = undefined;
            const quoted = std.fmt.bufPrint(&b, "\"{s}\"", .{c.get("bos_token").word()}) catch "";
            w.begins = c.get("add_bos_token").yes(c.get("bos_token").isString() and std.mem.indexOf(u8, file.get("post_processor").raw, quoted) != null);
        }
        w.frame(file.get("post_processor"));
        if (w.arounds[0] + w.arounds[1] == 0 and w.begins) w.put(0, w.bos.?);
        if (template.len > 0) {
            w.template = template;
            return;
        }
        var t = c.get("chat_template");
        if (t.isArray()) {
            var named = t.items();
            t = .{};
            while (named.next()) |x| if (x.get("name").is("default")) {
                t = x.get("template");
            };
        }
        if (t.isString()) w.template = t.text(try memory.take(u8, t.raw.len)) catch return w.no("chat template", error.TokenizerBroken);
    }
    /// Out of a GGUF file, whose `file` stays in place. Its lists already lie
    /// as the indexes read them.
    pub fn openGguf(w: *Words, memory: *Memory, file: []const u8, h: *const head.Header) Error!void {
        w.* = .{ .table = .{ .bytes = file } };
        const By = struct {
            h: *const head.Header,
            fn text(s: @This(), name: []const u8) []const u8 {
                return (s.h.find(name) orelse return "").str() orelse "";
            }
            fn id(s: @This(), name: []const u8, count: usize) ?u32 {
                const v = (s.h.find(name) orelse return null).unsigned() orelse return null;
                return if (v < count) @intCast(v) else null;
            }
            fn list(s: @This(), name: []const u8) ?head.Items {
                return (s.h.find(name) orelse return null).items();
            }
        };
        const k: By = .{ .h = h };
        const spelled = std.mem.eql(u8, k.text("tokenizer.ggml.model"), "llama");
        if (!spelled and !std.mem.eql(u8, k.text("tokenizer.ggml.model"), "gpt2")) return w.no("its kind is not one of GPT-2, Llama 2, Llama 3, Gemma and Qwen", error.TokenizerUnsupported);
        const pre = k.text("tokenizer.ggml.pre");
        const known = [_]struct { []const u8, Cut }{ .{ "qwen2", .qwen }, .{ "llama-bpe", .llama }, .{ "llama3", .llama }, .{ "llama-v3", .llama }, .{ "smollm", .gpt2_digits }, .{ "gpt-2", .gpt2 } };
        w.cut = for (known) |x| {
            if (std.mem.eql(u8, x[0], pre)) break x[1];
        } else if (spelled) .gpt2 else return w.no("way of cutting", error.TokenizerUnsupported);
        w.nfc = w.cut == .qwen;
        w.whole = w.cut == .llama;
        var tokens = k.list("tokenizer.ggml.tokens") orelse return w.no("vocabulary", error.TokenizerBroken);
        const merges = k.list("tokenizer.ggml.merges") orelse if (spelled) null else return w.no("merges", error.TokenizerBroken);
        var kinds = k.list("tokenizer.ggml.token_type") orelse return w.no("added tokens", error.TokenizerBroken);
        if (tokens.kind != .string or (merges != null and merges.?.kind != .string) or tokens.count > @as(u64, if (spelled) 1 << 19 else 1 << 18) or kinds.count != tokens.count) return w.no("vocabulary", error.TokenizerUnsupported);
        const count: usize = @intCast(tokens.count);
        const texts = try memory.take([]const u8, count);
        w.sizes = try memory.take(u16, count);
        w.added = try memory.take(Added, 8192);
        var n: usize = 0;
        for (texts, w.sizes, 0..) |*t, *s, i| {
            t.* = tokens.nextStr() orelse return w.no("vocabulary", error.TokenizerBroken);
            // 3: a sign of the model's own, 4: added by its makers.
            const kind = kinds.nextUnsigned() orelse 1;
            if (t.len == 0 or t.len > 0xffff) continue;
            if (kind == 3 or kind == 4) {
                if (n == w.added.len) return w.no("added tokens", error.TokenizerUnsupported);
                w.added[n] = .{ .text = t.*, .id = @intCast(i), .sign = kind == 3 };
                n += 1;
                w.starts[t.*[0]] = true;
                s.* = @intCast(t.len);
            } else for (t.*) |c| {
                s.* += @intFromBool(c & 0xc0 != 0x80);
            }
        }
        w.added = w.added[0..n];
        w.bos = k.id("tokenizer.ggml.bos_token_id", count);
        w.eos = k.id("tokenizer.ggml.eos_token_id", count);
        if (spelled) {
            const skip = try memory.take(bool, count);
            for (w.added) |a| skip[a.id] = true;
            const leads = if (h.find("tokenizer.ggml.add_space_prefix")) |x| x.unsigned() == 1 else true;
            w.pieces = &(try memory.take(older.Pieces, 1))[0];
            w.pieces.?.* = try .init(memory, texts, skip, if (leads) .each else .none, k.id("tokenizer.ggml.unknown_token_id", count));
            for (texts, w.sizes, skip) |t, *s, own| if (!own) {
                s.* = @intCast(older.Pieces.sizeOf(t));
            };
            // The scores are the order in which the pieces were learned.
            const scores = k.list("tokenizer.ggml.scores") orelse return w.no("merges", error.TokenizerBroken);
            if (scores.kind != .f32 or scores.bytes.len < 4 * count) return w.no("merges", error.TokenizerBroken);
            const at = struct {
                fn f(all: []const u8, i: usize) f32 {
                    return @bitCast(std.mem.readInt(u32, all[4 * i ..][0..4], .little));
                }
            }.f;
            const lost = for (0..count) |i| {
                if (at(scores.bytes, i) != at(scores.bytes, 0)) break false;
            } else true;
            if (!lost) {
                for (w.pieces.?.ranks, 0..) |*r, i| {
                const x = at(scores.bytes, i);
                // As they stand in the files: 0, -1, -2 and so on.
                r.* = if (x > 0 or !(x > -4e9)) 1 else std.math.maxInt(u32) - @as(u32, @intFromFloat(-x));
                }
            } else {
                var all = merges orelse return w.no("merges", error.TokenizerBroken);
                var number: usize = 0;
                while (all.nextStr()) |line| : (number += 1) {
                    const gap = std.mem.indexOfScalarPos(u8, line, 1, ' ') orelse return w.no("merges", error.TokenizerBroken);
                    try w.pieces.?.learn(line[0..gap], line[gap + 1 ..], number);
                }
            }
            return w.signsOf(h, &k, texts, true);
        }
        w.vocabulary = &(try memory.take(Vocabulary, 1))[0];
        w.merges = &(try memory.take(Merges, 1))[0];
        const at = struct {
            fn f(all: []const u8, x: []const u8) u64 {
                return @intFromPtr(x.ptr) - @intFromPtr(all.ptr);
            }
        }.f;
        w.vocabulary.build(w.source(), .{ .present = true, .element_type = 8, .count = count, .data_offset = at(file, tokens.bytes) }) catch return w.no("vocabulary", error.TokenizerUnsupported);
        w.merges.build(w.source(), .{ .present = true, .element_type = 8, .count = merges.?.count, .data_offset = at(file, merges.?.bytes) }, w.vocabulary) catch return w.no("merges", error.TokenizerUnsupported);
        return w.signsOf(h, &k, texts, w.cut == .llama);
    }
    /// `begins`: whether a text begins with a sign when the file is silent.
    fn signsOf(w: *Words, h: *const head.Header, k: anytype, texts: []const []const u8, begins: bool) void {
        if (w.bos) |b| w.bos_text = texts[b];
        if (w.eos) |e| w.eos_text = texts[e];
        w.begins = w.bos != null and if (h.find("tokenizer.ggml.add_bos_token")) |x| x.unsigned() == 1 else begins;
        if (w.begins) w.put(0, w.bos.?);
        if (w.eos) |e| if (h.find("tokenizer.ggml.add_eos_token")) |x| if (x.unsigned() == 1) w.put(1, e);
        w.template = k.text("tokenizer.chat_template");
    }
    pub fn before(w: *const Words) []const u32 {
        return w.around[0][0..w.arounds[0]];
    }
    pub fn after(w: *const Words) []const u32 {
        return w.around[1][0..w.arounds[1]];
    }
    fn put(w: *Words, side: usize, id: u32) void {
        if (w.arounds[side] == w.around[side].len) return;
        w.around[side][w.arounds[side]] = id;
        w.arounds[side] += 1;
    }
    /// What `post_processor` puts around a single text.
    fn frame(w: *Words, v: Value) void {
        if (v.get("type").is("Sequence")) {
            var it = v.get("processors").items();
            while (it.next()) |x| w.frame(x);
        }
        if (!v.get("type").is("TemplateProcessing")) return;
        var side: usize = 0;
        var it = v.get("single").items();
        while (it.next()) |x| {
            if (x.get("Sequence").there()) side = 1;
            if (x.get("SpecialToken").there()) if (w.special(x.get("SpecialToken").get("id").word())) |id| w.put(side, id);
        }
    }
    fn no(w: *Words, what: []const u8, err: Error) Error {
        w.trouble = what;
        return err;
    }
    fn nameOf(v: Value, out: []u8) []const u8 {
        const s = if (v.isObject()) v.get("content") else v;
        return s.text(out) catch "";
    }
    fn normalizer(w: *Words, v: Value) Error!void {
        if (!v.there()) return;
        if (v.get("type").is("NFC")) {
            w.nfc = true;
        } else if (v.get("type").is("Sequence")) {
            var it = v.get("normalizers").items();
            while (it.next()) |x| try w.normalizer(x);
        } else return w.no("normalizer", error.TokenizerUnsupported);
    }
    fn cutter(w: *Words, v: Value) Error!void {
        var cut: ?Cut = null;
        var digits = false;
        var parts = v.get("pretokenizers").items();
        var one: ?Value = if (v.get("type").is("Sequence")) parts.next() else v;
        while (one) |x| : (one = parts.next()) {
            const kind = x.get("type");
            if (kind.is("Split")) {
                const has = struct {
                    fn f(raw: []const u8, part: []const u8) bool {
                        return std.mem.indexOf(u8, raw, part) != null;
                    }
                }.f;
                const raw = x.get("pattern").get("Regex").raw;
                // The three patterns differ in these places.
                if (!has(raw, "(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\\\\r\\\\n\\\\p{L}\\\\p{N}]?")) return w.no("way of cutting", error.TokenizerUnsupported);
                cut = if (has(raw, "\\\\p{N}{1,3}|")) .llama else if (has(raw, "[\\\\p{L}\\\\p{M}]+|\\\\p{N}|")) .qwen_marks else if (has(raw, "?\\\\p{L}+|\\\\p{N}|")) .qwen else return w.no("way of cutting", error.TokenizerUnsupported);
            } else if (kind.is("Digits") and x.get("individual_digits").yes(false)) {
                digits = true;
            } else if (kind.is("ByteLevel")) {
                if (x.get("add_prefix_space").yes(true)) return w.no("space at the start", error.TokenizerUnsupported);
                if (x.get("use_regex").yes(true)) cut = if (digits) .gpt2_digits else .gpt2;
            } else return w.no("way of cutting", error.TokenizerUnsupported);
            if (!v.get("type").is("Sequence")) break;
        }
        w.cut = cut orelse return w.no("way of cutting", error.TokenizerUnsupported);
    }

    pub fn special(w: *const Words, text: []const u8) ?u32 {
        if (text.len == 0) return null;
        for (w.added) |a| if (std.mem.eql(u8, a.text, text)) return a.id;
        if (w.pieces) |p| return p.lookup(text);
        return w.vocabulary.lookup(w.source(), text);
    }
    /// The longest added token at the start of `text`.
    pub fn addedAt(w: *const Words, text: []const u8) ?Added {
        if (!w.starts[text[0]]) return null;
        var best: ?Added = null;
        for (w.added) |a| if (std.mem.startsWith(u8, text, a.text) and (best == null or a.text.len > best.?.text.len)) {
            best = a;
        };
        return best;
    }

    /// Plain text to tokens, added to `out` at `count`; the new count.
    pub fn encode(w: *const Words, text: []const u8, out: []u32, count: usize) Error!usize {
        if (w.pieces) |p| return p.encode(text, out, count);
        var n = count;
        var at: usize = 0;
        while (at < text.len) {
            const len = piece(w.cut, text[at..]);
            const p = text[at..][0..len];
            at += len;
            if (n == out.len) return error.TokenCapacity;
            if (w.whole) {
                var b: [512]u8 = undefined;
                if (p.len <= b.len / 2) {
                    var k: usize = 0;
                    for (p) |c| k += bpe.encodeByte(c, b[k..][0..2]);
                    if (w.vocabulary.lookup(w.source(), b[0..k])) |id| {
                        out[n] = id;
                        n += 1;
                        continue;
                    }
                }
            }
            n = bpe.encodePiece(w.source(), w.vocabulary, w.merges, p, out, n) catch return error.TokenCapacity;
        }
        return n;
    }
    /// The text of a token; an added one is given as it is written.
    pub fn decode(w: *const Words, id: u32, out: []u8) []const u8 {
        for (w.added) |a| if (a.id == id) return a.text;
        if (w.pieces) |p| return p.decode(id, out);
        var scratch: [1024]u8 = undefined;
        const got = bpe.decodeToken(w.source(), w.vocabulary, id, &scratch, out) catch return "";
        return out[0..got.bytes_written];
    }
    /// The text of an answer without the model's signs; what does not fit is
    /// left out, and what is no text becomes a question mark.
    pub fn read(w: *const Words, ids: []const u32, out: []u8) []const u8 {
        var n: usize = 0;
        ids: for (ids) |id| {
            for (w.added) |a| if (a.id == id and a.sign) continue :ids;
            var b: [1024]u8 = undefined;
            const s = w.decode(id, &b);
            if (s.len > out.len - n) break;
            @memcpy(out[n..][0..s.len], s);
            n += s.len;
        }
        var i: usize = 0;
        while (i < n) {
            const size = std.unicode.utf8ByteSequenceLength(out[i]) catch 1;
            if (out[i] < 0x80 or ((size > 1 and i + size <= n) and std.unicode.utf8ValidateSlice(out[i..][0..size]))) i += size else {
                out[i] = '?';
                i += 1;
            }
        }
        return out[0..n];
    }
};

// ── Cutting ─────────────────────────────────────────────────────────────────

/// Merging takes the square of a piece's length. No word is this long; a run
/// that is gets cut, where the model's own tokenizer would not.
const most_piece = 2048;

const Class = enum { none, letter, mark, number, space, newline, other };
const Scalar = struct { class: Class, end: usize };

fn classAt(text: []const u8, at: usize) Scalar {
    if (at >= text.len) return .{ .class = .none, .end = at };
    const c = text[at];
    if (c < 0x80) return .{ .end = at + 1, .class = switch (c) {
        'a'...'z', 'A'...'Z' => .letter,
        '0'...'9' => .number,
        '\r', '\n' => .newline,
        ' ', '\t', 0x0b, 0x0c => .space,
        else => .other,
    } };
    var end = at;
    const cp = unicode.decode(text, &end);
    return .{ .end = end, .class = switch (unicode.generalCategory(cp)) {
        .Lu, .Ll, .Lt, .Lm, .Lo => .letter,
        .Mn, .Mc, .Me => .mark,
        .Nd, .Nl, .No => .number,
        else => if (unicode.isWhiteSpace(cp)) .space else .other,
    } };
}
fn piece(cut: Cut, text: []const u8) usize {
    if (cut == .gpt2_digits) {
        const first = classAt(text, 0);
        if (first.class == .number) return first.end;
        // Rules never look past a digit.
        var end: usize = 0;
        while (end < text.len and end < most_piece) {
            const next = classAt(text, end);
            if (next.class == .number) break;
            end = next.end;
        }
        return ruled(.gpt2, text[0..end]);
    }
    return ruled(cut, text);
}
fn ruled(cut: Cut, text: []const u8) usize {
    const old = cut == .gpt2;
    if (text[0] == '\'' and text.len >= 2) {
        const a = if (old) text[1] else std.ascii.toLower(text[1]);
        if (a == 's' or a == 't' or a == 'm' or a == 'd') return 2;
        if (text.len >= 3) {
            const b = if (old) text[2] else std.ascii.toLower(text[2]);
            if ((a == 'l' and b == 'l') or (a == 'v' and b == 'e') or (a == 'r' and b == 'e')) return 3;
        }
    }
    const first = classOf(cut, text, 0);
    const second = classOf(cut, text, first.end);
    if (first.class == .letter) return run(cut, text, first.end, .letter);
    if (old) {
        const blank = text[0] == ' ';
        if (first.class == .number) return run(cut, text, first.end, .number);
        if (first.class == .other) return run(cut, text, first.end, .other);
        if (blank and (second.class == .letter or second.class == .number or second.class == .other)) return run(cut, text, second.end, second.class);
    } else {
        if (first.class == .number) {
            if (cut != .llama) return first.end;
            var end = first.end;
            for (0..2) |_| {
                const next = classOf(cut, text, end);
                if (next.class != .number) break;
                end = next.end;
            }
            return end;
        }
        if (first.class != .newline and second.class == .letter) return run(cut, text, second.end, .letter);
        if (first.class == .other or (text[0] == ' ' and second.class == .other)) return run(cut, text, run(cut, text, first.end, .other), .newline);
    }
    // White space: up to its last line end, or all but the one before a word.
    var end = first.end;
    var line_end: usize = if (first.class == .newline) end else 0;
    var last: usize = 0;
    while (end < text.len and end < most_piece) {
        const next = classOf(cut, text, end);
        if (next.class != .space and next.class != .newline) break;
        last = end;
        end = next.end;
        if (next.class == .newline) line_end = end;
    }
    if (!old and line_end != 0) return line_end;
    return if (end == text.len or last == 0) end else last;
}
fn classOf(cut: Cut, text: []const u8, at: usize) Scalar {
    var s = classAt(text, at);
    if (s.class == .mark) s.class = if (cut == .qwen_marks) .letter else .other;
    return s;
}
fn run(cut: Cut, text: []const u8, from: usize, class: Class) usize {
    var end = from;
    while (end < text.len and end < most_piece) {
        const next = classOf(cut, text, end);
        if (next.class != class) break;
        end = next.end;
    }
    return end;
}

test "cutting as the four patterns do" {
    const Case = struct { Cut, []const u8, []const []const u8 };
    for ([_]Case{
        .{ .qwen, "I'LL  go, (now)\n\n 42 e\u{301}t", &.{ "I", "'LL", " ", " go", ",", " (", "now", ")\n\n", " ", "4", "2", " e", "\u{301}t" } },
        .{ .qwen_marks, "e\u{301}t x", &.{ "e\u{301}t", " x" } },
        .{ .llama, "a 12345\n  \n b", &.{ "a", " ", "123", "45", "\n  \n", " b" } },
        .{ .gpt2, "I'LL go 123!\n\nx  ", &.{ "I", "'", "LL", " go", " 123", "!", "\n", "\n", "x", "  " } },
        .{ .gpt2_digits, "no 12", &.{ "no", " ", "1", "2" } },
    }) |c| {
        var rest = c[1];
        for (c[2]) |want| {
            const n = piece(c[0], rest);
            try std.testing.expectEqualStrings(want, rest[0..n]);
            rest = rest[n..];
        }
        try std.testing.expectEqual(0, rest.len);
    }
}
