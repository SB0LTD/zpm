//! Text to tokens and back for the older kind of tokenizer (Llama 2, Mixtral,
//! Phi-3, Gemma): blanks are signs of their own, pieces are merged in the
//! order in which the merges were learned, and what no piece holds is spelled
//! in bytes. It gives what `tokenizers` gives for such a `tokenizer.json`
//! (`byte_fallback`).
const std = @import("std");
const Value = @import("json.sig").Value;
const Memory = @import("memory.sig").Memory;

const blank = "\u{2581}";
pub const Error = error{ TokenizerBroken, TokenizerUnsupported, NotEnoughMemory, TokenCapacity };

pub const Pieces = struct {
    /// Which texts get a blank before them.
    pub const Leads = enum { none, first, each };

    texts: []const []const u8,
    leads: Leads = .none,
    unknown: ?u32 = null,
    /// By a piece's hash.
    slots: []u32,
    /// When a piece was learned: the higher the sooner.
    ranks: []u32,
    bytes: [256]?u32 = @splat(null),
    space: []u8,
    links: []Link,
    heap: []Pair,

    const Link = struct { at: u32, len: u32, before: u32, after: u32 };
    const Pair = struct { rank: u32, left: u32, len: u32 };
    const none = std.math.maxInt(u32);
    const chunk = 1 << 14;

    /// `texts` by number; `skip` tells the tokens that no text becomes.
    pub fn init(memory: *Memory, texts: []const []const u8, skip: []const bool, leads: Leads, unknown: ?u32) Error!Pieces {
        const size = std.math.ceilPowerOfTwo(usize, 2 * texts.len + 2) catch return error.TokenizerUnsupported;
        var p: Pieces = .{
            .texts = texts,
            .leads = leads,
            .unknown = unknown,
            .slots = try memory.take(u32, size),
            .ranks = try memory.take(u32, texts.len),
            .space = try memory.take(u8, chunk * 8),
            .links = try memory.take(Link, chunk),
            .heap = try memory.take(Pair, 3 * chunk),
        };
        @memset(p.slots, none);
        @memset(p.ranks, 0);
        for (texts, skip, 0..) |s, out, id| {
            if (out or s.len == 0) continue;
            if (byteOf(s)) |c| {
                p.bytes[c] = @intCast(id);
                continue;
            }
            var i = std.hash.Wyhash.hash(0, s) & (size - 1);
            while (p.slots[i] != none) i = (i + 1) & (size - 1);
            p.slots[i] = @intCast(id);
        }
        return p;
    }
    fn byteOf(s: []const u8) ?u8 {
        if (s.len != 6 or !std.mem.startsWith(u8, s, "<0x") or s[5] != '>') return null;
        return std.fmt.parseInt(u8, s[3..5], 16) catch null;
    }
    /// The next of the merges, the first one learned first.
    pub fn learn(p: *Pieces, left: []const u8, right: []const u8, number: usize) Error!void {
        var b: [2048]u8 = undefined;
        const whole = std.fmt.bufPrint(&b, "{s}{s}", .{ left, right }) catch return error.TokenizerUnsupported;
        const id = p.lookup(whole) orelse return;
        // Of several ways to the same piece the first counts.
        if (p.ranks[id] == 0) p.ranks[id] = std.math.maxInt(u32) - @as(u32, @intCast(number));
    }
    pub fn lookup(p: *const Pieces, s: []const u8) ?u32 {
        var i = std.hash.Wyhash.hash(0, s) & (p.slots.len - 1);
        while (p.slots[i] != none) : (i = (i + 1) & (p.slots.len - 1)) if (std.mem.eql(u8, p.texts[p.slots[i]], s)) return p.slots[i];
        return null;
    }
    /// How many bytes of text a token stands for.
    pub fn sizeOf(s: []const u8) usize {
        return if (byteOf(s) != null) 1 else s.len - 2 * std.mem.count(u8, s, blank);
    }
    pub fn decode(p: *const Pieces, id: u32, out: []u8) []const u8 {
        if (id >= p.texts.len) return "";
        const s = p.texts[id];
        if (byteOf(s)) |c| {
            out[0] = c;
            return out[0..1];
        }
        var n: usize = 0;
        var i: usize = 0;
        while (i < s.len and n < out.len) : (n += 1) {
            const here = std.mem.startsWith(u8, s[i..], blank);
            out[n] = if (here) ' ' else s[i];
            i += if (here) blank.len else 1;
        }
        return out[0..n];
    }

    /// Whether a text at this place gets a blank before it.
    pub fn leadsAt(p: *const Pieces, count: usize) bool {
        return p.leads == .each or (p.leads == .first and count == 0);
    }
    /// Adds the tokens of `text` to `out` at `count`; the new count.
    pub fn encode(p: *Pieces, text: []const u8, out: []u32, count: usize) Error!usize {
        var n = count;
        if (text.len == 0) return n;
        var at: usize = 0;
        var len: usize = 0;
        if (p.leadsAt(count)) {
            @memcpy(p.space[0..blank.len], blank);
            len = blank.len;
        }
        // One part after the other, each cut where no piece reaches across: a
        // piece has no blank behind another sign. (Gemma 3 has the single one
        // ">▁</", and it is left whole when it fits.) Only a word longer than
        // the room is cut anywhere.
        while (at < text.len or len > 0) {
            var signs: usize = std.unicode.utf8CountCodepoints(p.space[0..len]) catch len;
            while (at < text.len and signs < chunk and p.space.len - len >= 4) : (signs += 1) {
                if (text[at] == ' ') {
                    @memcpy(p.space[len..][0..blank.len], blank);
                    len += blank.len;
                    at += 1;
                    continue;
                }
                const s = text[at..][0..signLength(text[at..])];
                @memcpy(p.space[len..][0..s.len], s);
                len += s.len;
                at += s.len;
            }
            const all = p.space[0..len];
            const end = if (at < text.len) lastCut(all) orelse len else len;
            n = try p.merge(all[0..end], out, n);
            std.mem.copyForwards(u8, p.space, all[end..]);
            len -= end;
        }
        return n;
    }
    /// Before the last blank that stands behind another sign.
    fn lastCut(s: []const u8) ?usize {
        var end = s.len;
        while (std.mem.lastIndexOf(u8, s[0..end], blank)) |i| {
            if (i > 0 and !std.mem.endsWith(u8, s[0..i], blank) and !(s[i - 1] == '>' and std.mem.startsWith(u8, s[i + blank.len ..], "</"))) return i;
            end = i;
        }
        return null;
    }
    fn signLength(s: []const u8) usize {
        return @min(s.len, std.unicode.utf8ByteSequenceLength(s[0]) catch 1);
    }
    fn merge(p: *Pieces, text: []const u8, out: []u32, start: usize) Error!usize {
        var count: u32 = 0;
        var at: usize = 0;
        while (at < text.len) : (count += 1) {
            const len = signLength(text[at..]);
            p.links[count] = .{ .at = @intCast(at), .len = @intCast(len), .before = count -% 1, .after = count + 1 };
            at += len;
        }
        p.links[count - 1].after = none;
        var size: usize = 0;
        for (0..count - 1) |i| p.offer(text, @intCast(i), &size);
        while (size > 0) {
            const best = p.pop(&size);
            const l = &p.links[best.left];
            // Gone or grown since it was offered.
            if (l.len == 0 or l.after == none) continue;
            const r = &p.links[l.after];
            if (l.len + r.len != best.len) continue;
            l.len = best.len;
            r.len = 0;
            l.after = r.after;
            if (l.after != none) p.links[l.after].before = best.left;
            if (l.before != none) p.offer(text, l.before, &size);
            if (l.after != none) p.offer(text, best.left, &size);
        }
        var n = start;
        var i: u32 = 0;
        while (i != none) : (i = p.links[i].after) {
            const s = text[p.links[i].at..][0..p.links[i].len];
            if (p.lookup(s)) |id| {
                if (n == out.len) return error.TokenCapacity;
                out[n] = id;
                n += 1;
            } else for (s) |c| {
                if (n == out.len) return error.TokenCapacity;
                out[n] = p.bytes[c] orelse p.unknown orelse continue;
                n += 1;
            }
        }
        return n;
    }
    /// What was learned sooner first, then what stands further left.
    fn sooner(a: Pair, b: Pair) bool {
        return a.rank > b.rank or (a.rank == b.rank and a.left < b.left);
    }
    fn offer(p: *Pieces, text: []const u8, left: u32, size: *usize) void {
        const l = p.links[left];
        const len = l.len + p.links[l.after].len;
        const id = p.lookup(text[l.at..][0..len]) orelse return;
        if (p.ranks[id] == 0) return;
        const new: Pair = .{ .rank = p.ranks[id], .left = left, .len = len };
        var i = size.*;
        size.* += 1;
        while (i > 0 and sooner(new, p.heap[(i - 1) / 2])) : (i = (i - 1) / 2) p.heap[i] = p.heap[(i - 1) / 2];
        p.heap[i] = new;
    }
    fn pop(p: *Pieces, size: *usize) Pair {
        const top = p.heap[0];
        size.* -= 1;
        const last = p.heap[size.*];
        var i: usize = 0;
        while (2 * i + 1 < size.*) {
            var c = 2 * i + 1;
            if (c + 1 < size.* and sooner(p.heap[c + 1], p.heap[c])) c += 1;
            if (!sooner(p.heap[c], last)) break;
            p.heap[i] = p.heap[c];
            i = c;
        }
        p.heap[i] = last;
        return top;
    }
};

/// How such a tokenizer treats blanks, from its `tokenizer.json`; null: in a
/// way that is not known here.
pub fn leadsOf(file: Value) ?Pieces.Leads {
    var leads: Pieces.Leads = .none;
    var blanks = false;
    const n = file.get("normalizer");
    var parts = n.get("normalizers").items();
    var one: ?Value = if (n.get("type").is("Sequence")) parts.next() else if (n.isObject()) n else null;
    while (one) |x| {
        var b: [16]u8 = undefined;
        if (x.get("type").is("Prepend")) {
            if (!std.mem.eql(u8, x.get("prepend").text(&b) catch "", blank)) return null;
            leads = .each;
        } else if (x.get("type").is("Replace")) {
            if (!x.get("pattern").get("String").is(" ") or !std.mem.eql(u8, x.get("content").text(&b) catch "", blank)) return null;
            blanks = true;
        } else return null;
        one = if (n.get("type").is("Sequence")) parts.next() else null;
    }
    const cut = file.get("pre_tokenizer");
    if (cut.get("type").is("Metaspace")) {
        if (cut.get("split").yes(true)) return null;
        blanks = true;
        const way = cut.get("prepend_scheme");
        leads = if (way.is("never")) .none else if (way.is("first")) .first else .each;
    } else if (cut.get("type").is("Split")) {
        // Of blanks, of which none are left.
        if (!cut.get("pattern").get("String").is(" ")) return null;
    } else if (cut.isObject()) return null;
    return if (blanks) leads else null;
}

test "pieces: merged in the order they were learned, spelled in bytes, and back" {
    const t = std.testing;
    var memory: Memory = .{};
    defer memory.close();
    const texts = [_][]const u8{ "<unk>", "<0xC3>", "<0xA9>", "a", "b", "c", "\u{2581}", "ab", "bc", "\u{2581}a", "\u{2581}ab", "abc" };
    var skip: [texts.len]bool = @splat(false);
    skip[0] = true;
    var p = try Pieces.init(&memory, &texts, &skip, .first, 0);
    try p.learn("b", "c", 0);
    try p.learn("a", "b", 1);
    try p.learn("\u{2581}", "a", 2);
    try p.learn("\u{2581}", "ab", 3);
    try p.learn("a", "bc", 4);
    var out: [32]u32 = undefined;
    // b and c first, then the blank and a; "abc" comes too late.
    try t.expectEqualSlices(u32, &.{ 9, 8 }, out[0..try p.encode("abc", &out, 0)]);
    const n = try p.encode("a ab\u{e9}", &out, 0);
    try t.expectEqualSlices(u32, &.{ 9, 10, 1, 2 }, out[0..n]);
    var b: [8]u8 = undefined;
    try t.expectEqualStrings(" ab", p.decode(10, &b));
    try t.expectEqualStrings("\xc3", p.decode(1, &b));
    try t.expect(Pieces.sizeOf(texts[10]) == 3 and Pieces.sizeOf(texts[1]) == 1);
}
test "pieces: how blanks are treated" {
    const t = std.testing;
    try t.expectEqual(Pieces.Leads.each, leadsOf(Value.parse("{\"normalizer\":{\"type\":\"Sequence\",\"normalizers\":[{\"type\":\"Prepend\",\"prepend\":\"\u{2581}\"},{\"type\":\"Replace\",\"pattern\":{\"String\":\" \"},\"content\":\"\u{2581}\"}]},\"pre_tokenizer\":null}")).?);
    try t.expectEqual(Pieces.Leads.none, leadsOf(Value.parse("{\"normalizer\":{\"type\":\"Replace\",\"pattern\":{\"String\":\" \"},\"content\":\"\u{2581}\"},\"pre_tokenizer\":{\"type\":\"Split\",\"pattern\":{\"String\":\" \"},\"behavior\":\"MergedWithPrevious\",\"invert\":false}}")).?);
    try t.expectEqual(Pieces.Leads.first, leadsOf(Value.parse("{\"normalizer\":null,\"pre_tokenizer\":{\"type\":\"Metaspace\",\"replacement\":\"\u{2581}\",\"prepend_scheme\":\"first\",\"split\":false}}")).?);
    try t.expect(leadsOf(Value.parse("{\"normalizer\":{\"type\":\"NFKC\"}}")) == null);
}
