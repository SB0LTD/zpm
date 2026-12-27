//! Finding passages. Ranking is by words (BM25) and needs no model: exact
//! terms, English word stems, and Hebrew words with and without the letters
//! written onto their front. When an embedding engine is given and passages
//! have vectors, ranking by meaning joins in. Every result says which of the
//! two was used: without an engine nothing is called semantic.
//!
//! Both together: meaning ranks, and a passage gains by how much of the
//! question literally stands in it, squared, so that a code, a number or a
//! name wins and a few everyday words do not. Mixing the two by rank instead
//! lets those everyday words spoil questions that say it in other words: of
//! 25 of them with one right passage each, 4 to 5 had it first, against 24
//! with this rule and with meaning alone.
const std = @import("std");
const fulltext = @import("fulltext");
const words = @import("words.sig");

pub const Mode = enum(u8) { keywords, semantic, hybrid, _ };

/// An engine that turns text into vectors (`src/llm/embedding` is one).
pub const Embedder = struct {
    ctx: *anyopaque,
    /// Names model and settings: vectors of another name are not compared.
    name: []const u8,
    dimension: u32,
    embed: *const fn (ctx: *anyopaque, purpose: Purpose, text: []const u8, out: []f32) error{EmbeddingFailed}!void,

    pub const Purpose = enum { passage, query };
};

pub const Error = error{
    /// Meaning was asked for and there is no engine, or no vectors yet.
    NoEmbeddingEngine,
    EmbeddingFailed,
    /// The query has no words.
    EmptyQuery,
};

const body: u32 = 0;
const heading: u32 = 1;
/// Before stems, which are terms of their own.
const stem_mark = 1;

pub const Vectors = struct {
    /// One row a slot.
    values: []f32 = &.{},
    present: []bool = &.{},
    dimension: u32 = 0,
    count: u32 = 0,

    pub fn row(v: *const Vectors, slot: u32) []f32 {
        return v.values[@as(usize, slot) * v.dimension ..][0..v.dimension];
    }

    /// Stored at length one, so that a product is a similarity.
    pub fn set(v: *Vectors, slot: u32, x: []const f32) error{EmbeddingFailed}!void {
        const out = v.row(slot);
        @memcpy(out, x);
        try normalize(out);
        if (!v.present[slot]) v.count += 1;
        v.present[slot] = true;
    }
};

pub fn normalize(x: []f32) error{EmbeddingFailed}!void {
    var sum: f64 = 0;
    for (x) |a| sum += @as(f64, a) * a;
    if (!(sum > 0) or !std.math.isFinite(sum)) return error.EmbeddingFailed;
    const f: f32 = @floatCast(1 / @sqrt(sum));
    for (x) |*a| a.* *= f;
}

pub const Options = struct {
    mode: Mode = .hybrid,
    /// Vector similarity below this does not count.
    min_similarity: f32 = 0,
};

pub const Hit = struct {
    slot: u32,
    score: f32,
    /// Of BM25; 0 when no word matched.
    keyword_score: f32 = 0,
    similarity: ?f32 = null,
    /// How much of the question's words stand in it, rare words for more:
    /// 0 to 1. Not told for `semantic`.
    share: f32 = 0,
};

/// What a passage with every word of the question gains, in distances from
/// the usual similarity to the best one. Models differ in their scale.
const share_gain = 2.5;

pub const Found = struct {
    hits: []Hit,
    /// What the ranking really used.
    used: Mode,
    /// Words of a long question that were left out: those after the first 64.
    ignored_words: u32 = 0,
};

const max_words = 64;

/// The words of a question.
pub const Query = struct {
    text: [max_words * 24]u8 = undefined,
    ends: [max_words + 1]u32 = @splat(0),
    n: usize = 0,
    dropped: u32 = 0,

    pub fn init(q: *Query, text: []const u8) void {
        q.* = .{};
        var it = words.Tokens.init(text);
        outer: while (it.next()) |t| {
            for (0..q.n) |i| if (std.mem.eql(u8, q.word(i), t.term)) continue :outer;
            if (q.n == max_words or t.term.len > q.text.len - q.ends[q.n]) {
                q.dropped += 1;
                continue;
            }
            const at = q.ends[q.n];
            @memcpy(q.text[at..][0..t.term.len], t.term);
            q.n += 1;
            q.ends[q.n] = at + @as(u32, @intCast(t.term.len));
        }
    }

    pub fn word(q: *const Query, i: usize) []const u8 {
        return q.text[q.ends[i]..q.ends[i + 1]];
    }

    /// Does a word of a text belong to this question? For highlighting.
    pub fn matches(q: *const Query, term: []const u8) bool {
        var sb: [words.max_term + 1]u8 = undefined;
        const stem = stemOf(term, &sb);
        for (0..q.n) |i| {
            const w = q.word(i);
            if (std.mem.eql(u8, w, term)) return true;
            var qb: [words.max_term + 1]u8 = undefined;
            if (stem) |s| if (stemOf(w, &qb)) |x| if (std.mem.eql(u8, s, x)) return true;
            if (words.isHebrew(w) and words.isHebrew(term)) for (words.hebrew_prefixes) |p| {
                if (w.len >= 4 and std.mem.startsWith(u8, term, p) and std.mem.eql(u8, term[p.len..], w)) return true;
                if (term.len >= 6 and std.mem.startsWith(u8, w, p) and std.mem.eql(u8, w[p.len..], term)) return true;
            };
        }
        return false;
    }
};

pub const Range = struct { start: u32, end: u32 };

/// Where in `text` the words of the question stand.
pub fn highlight(q: *const Query, text: []const u8, out: []Range) []Range {
    var n: usize = 0;
    var it = words.Tokens.init(text);
    while (it.next()) |t| {
        if (n == out.len) break;
        if (t.derived or !q.matches(t.term)) continue;
        out[n] = .{ .start = @intCast(t.start), .end = @intCast(t.end) };
        n += 1;
    }
    return out[0..n];
}

/// A stem as a term, marked; null when the word is not English or is its
/// own stem in no way worth a second term.
fn stemOf(word: []const u8, out: *[words.max_term + 1]u8) ?[]const u8 {
    if (word.len < 3 or word.len > fulltext.stem_max) return null;
    for (word) |c| if (!std.ascii.isLower(c)) return null;
    var buf: [fulltext.stem_max + 4]u8 = undefined;
    const s = fulltext.porterStem(word, &buf);
    out[0] = stem_mark;
    @memcpy(out[1..][0..s.len], s);
    return out[0 .. s.len + 1];
}

/// Add a passage; its slot is the number of passages added before it.
pub fn addPassage(ix: *fulltext.Index, id: i64, text: []const u8, headings: []const []const u8) fulltext.Error!u32 {
    const slot = try ix.addDocument(id);
    errdefer _ = ix.removeDocument(id);
    ix.setLength(slot, body, try addWords(ix, slot, body, 0, text));
    var pos: u32 = 0;
    var total: u32 = 0;
    for (headings) |h| {
        total += try addWords(ix, slot, heading, pos, h);
        pos += total + 1;
    }
    ix.setLength(slot, heading, total);
    return slot;
}

fn addWords(ix: *fulltext.Index, slot: u32, column: u32, from: u32, text: []const u8) fulltext.Error!u32 {
    var it = words.Tokens.init(text);
    var n: u32 = 0;
    while (it.next()) |t| {
        const pos = @min(from + n, fulltext.max_position);
        try ix.addToken(slot, column, pos, t.term);
        var buf: [words.max_term + 1]u8 = undefined;
        if (stemOf(t.term, &buf)) |s| try ix.addToken(slot, column, pos, s);
        if (!t.derived) n += 1;
    }
    return n;
}

/// Caller's memory: a number for every slot, twice, and the ranked lists.
pub const Scratch = struct {
    total: []f32,
    best: []f32,
    /// At least as many as passages are wanted.
    keyword: []Hit,
    /// Not used any more.
    semantic: []Hit = &.{},
};

pub fn search(ix: *const fulltext.Index, vectors: *const Vectors, embedder: ?Embedder, query_vector: []f32, question: []const u8, options: Options, s: Scratch, out: []Hit) Error!Found {
    var q: Query = undefined;
    q.init(question);
    if (q.n == 0) return error.EmptyQuery;
    const engine: ?Embedder = if (embedder) |e| (if (vectors.count > 0 and vectors.dimension == e.dimension and query_vector.len >= e.dimension) e else null) else null;
    if (options.mode == .semantic and engine == null) return error.NoEmbeddingEngine;
    const n = ix.slotCount();
    const total = s.total[0..n];
    const best = s.best[0..n];
    @memset(total, 0);
    var used: Mode = .keywords;
    if (options.mode != .semantic) scoreWords(ix, &q, total, best);
    const keyword = top(ix, total, s.keyword);
    for (keyword) |*h| h.keyword_score = h.score;
    if (options.mode == .semantic or options.mode == .hybrid) if (engine) |e| {
        const v = query_vector[0..e.dimension];
        try e.embed(e.ctx, .query, question, v);
        try normalize(v);
        used = if (options.mode == .semantic) .semantic else .hybrid;
        if (used == .hybrid) shares(ix, &q, total, best) else @memset(total, 0);
        var most: f32 = 0;
        var sum: f64 = 0;
        var count: f64 = 0;
        for (best, 0..) |*b, i| {
            b.* = 0;
            if (!vectors.present[i]) continue;
            b.* = @max(0, dot(vectors.row(@intCast(i)), v));
            most = @max(most, b.*);
            sum += b.*;
            count += 1;
        }
        const usual: f32 = if (count == 0) 0 else @floatCast(sum / count);
        const gain = share_gain * (most - usual);
        for (total, best, vectors.present[0..n]) |*t, b, there| {
            const share = t.*;
            // Without a vector yet: words speak for it, from the usual on.
            const near = if (there) b else usual;
            const like = there and b >= options.min_similarity;
            t.* = if (like or share > 0) near + gain * share * share else 0;
        }
        const hits = top(ix, total, out);
        if (used == .hybrid) shares(ix, &q, total, best);
        for (hits) |*h| {
            if (vectors.present[h.slot]) h.similarity = dot(vectors.row(h.slot), v);
            if (used == .hybrid) h.share = total[h.slot];
            for (keyword) |k| if (k.slot == h.slot) {
                h.keyword_score = k.score;
            };
        }
        return .{ .hits = hits, .used = used, .ignored_words = q.dropped };
    };
    const k = @min(keyword.len, out.len);
    @memcpy(out[0..k], keyword[0..k]);
    shares(ix, &q, total, best);
    for (out[0..k]) |*h| h.share = total[h.slot];
    return .{ .hits = out[0..k], .used = .keywords, .ignored_words = q.dropped };
}

fn dot(a: []const f32, b: []const f32) f32 {
    const V = @Vector(8, f32);
    var sum: V = @splat(0);
    var i: usize = 0;
    while (i + 8 <= a.len) : (i += 8) sum += @as(V, a[i..][0..8].*) * @as(V, b[i..][0..8].*);
    var x = @reduce(.Add, sum);
    while (i < a.len) : (i += 1) x += a[i] * b[i];
    return x;
}

/// The best of `scores`, highest first, earlier passages first among equals.
fn top(ix: *const fulltext.Index, scores: []const f32, out: []Hit) []Hit {
    var n: usize = 0;
    for (scores, 0..) |x, i| {
        if (x <= 0 or out.len == 0 or !ix.isLive(@intCast(i))) continue;
        if (n == out.len and out[n - 1].score >= x) continue;
        var at = if (n < out.len) n else n - 1;
        if (n < out.len) n += 1;
        while (at > 0 and out[at - 1].score < x) : (at -= 1) out[at] = out[at - 1];
        out[at] = .{ .slot = @intCast(i), .score = x };
    }
    return out[0..n];
}

fn scoreWords(ix: *const fulltext.Index, q: *const Query, total: []f32, best: []f32) void {
    @memset(best, 0);
    for (0..q.n) |i| {
        const w = q.word(i);
        scoreWord(ix, w, best);
        for (total, best) |*t, *b| {
            t.* += b.*;
            b.* = 0;
        }
    }
}

fn scoreWord(ix: *const fulltext.Index, w: []const u8, best: []f32) void {
    // The same word in several forms counts once, by its best form.
    scoreTerm(ix, w, 1, best);
    var buf: [words.max_term + 8]u8 = undefined;
    if (stemOf(w, buf[0 .. words.max_term + 1])) |s| scoreTerm(ix, s, 0.7, best);
    if (words.isHebrew(w)) for (words.hebrew_prefixes) |p| {
        if (w.len >= 4 and p.len + w.len <= buf.len) {
            @memcpy(buf[0..p.len], p);
            @memcpy(buf[p.len..][0..w.len], w);
            scoreTerm(ix, buf[0 .. p.len + w.len], 0.8, best);
        }
        if (std.mem.startsWith(u8, w, p) and w.len - p.len >= 6) scoreTerm(ix, w[p.len..], 0.6, best);
    };
}

/// For every passage how much of the question stands in it. A word nobody
/// uses counts most, also when it is in no passage at all.
fn shares(ix: *const fulltext.Index, q: *const Query, total: []f32, best: []f32) void {
    @memset(total, 0);
    @memset(best, 0);
    const docs: f32 = @floatFromInt(ix.liveDocuments());
    var all: f32 = 0;
    for (0..q.n) |i| {
        scoreWord(ix, q.word(i), best);
        var found: f32 = 0;
        for (best) |b| found += @floatFromInt(@intFromBool(b > 0));
        const weight = @log(1 + (@max(docs, found) - found + 0.5) / (found + 0.5));
        all += weight;
        for (total, best) |*t, *b| {
            if (b.* > 0) t.* += weight;
            b.* = 0;
        }
    }
    if (all > 0) for (total) |*t| {
        t.* /= all;
    };
}

fn scoreTerm(ix: *const fulltext.Index, term: []const u8, weight: f32, best: []f32) void {
    const id = ix.find(term) orelse return;
    var found: f32 = 0;
    var last: u32 = std.math.maxInt(u32);
    var c = ix.cursor(id, true);
    while (c.next()) |p| if (p.slot != last) {
        found += 1;
        last = p.slot;
    };
    if (found == 0) return;
    const docs: f32 = @floatFromInt(ix.liveDocuments());
    const idf = @log(1 + (docs - found + 0.5) / (found + 0.5));
    const average = @max(1, @as(f32, @floatFromInt(ix.columnTokens(body))) / docs);
    const k1 = 1.2;
    const b = 0.75;
    last = std.math.maxInt(u32);
    var tf: f32 = 0;
    c = ix.cursor(id, true);
    while (true) {
        const p = c.next();
        if (p == null or p.?.slot != last) {
            if (tf > 0) {
                const len: f32 = @floatFromInt(ix.length(last, body));
                const x = weight * idf * tf * (k1 + 1) / (tf + k1 * (1 - b + b * len / average));
                best[last] = @max(best[last], x);
            }
            tf = 0;
            last = (p orelse break).slot;
        }
        // A word in a heading says more about a passage than one inside it.
        tf += if (p.?.column() == heading) 2 else 1;
    }
}

test "search: words, stems, Hebrew, headings, no false claim of meaning" {
    const testing = std.testing;
    const cap: fulltext.Capacity = .{ .terms = 1024, .term_bytes = 16384, .docs = 32, .postings = 4096, .columns = 2 };
    const S = struct {
        var mem: [fulltext.bytes(cap) catch unreachable]u8 align(16) = undefined;
        var a: [32]f32 = undefined;
        var b: [32]f32 = undefined;
        var k: [8]Hit = undefined;
        var s: [8]Hit = undefined;
        var out: [8]Hit = undefined;
        var values: [32 * 2]f32 = undefined;
        var present: [32]bool = @splat(false);
        fn embed(_: *anyopaque, _: Embedder.Purpose, text: []const u8, v: []f32) error{EmbeddingFailed}!void {
            v[0] = @floatFromInt(1 + std.mem.countScalar(u8, text, 'e'));
            v[1] = @floatFromInt(std.mem.countScalar(u8, text, 'o'));
        }
    };
    var ix = try fulltext.Index.init(&S.mem, cap);
    const texts = [_][]const u8{
        "The invoice was paid by the customer in March.",
        "Paying invoices late costs money.",
        "Error code ERR_NV-5512 means the card stopped.",
        "\u{5d4}\u{5d7}\u{5d5}\u{5d6}\u{5d4} \u{5e0}\u{5d7}\u{5ea}\u{5dd} \u{5d1}\u{5d9}\u{5e8}\u{5d5}\u{5e9}\u{5dc}\u{5d9}\u{5dd}",
        "Nothing of interest here, only filler about weather.",
    };
    for (texts, 0..) |t, i| _ = try addPassage(&ix, @intCast(i), t, &.{ "Doc", if (i == 4) "Payments" else "" });
    const scratch: Scratch = .{ .total = &S.a, .best = &S.b, .keyword = &S.k, .semantic = &S.s };
    var none: Vectors = .{};
    const T = struct { []const u8, []const u32 };
    for ([_]T{
        .{ "invoice", &.{ 0, 1 } },
        .{ "nv-5512?", &.{2} },
        .{ "\u{5d9}\u{5e8}\u{5d5}\u{5e9}\u{5dc}\u{5d9}\u{5dd}", &.{3} },
        .{ "\u{5d7}\u{5d5}\u{5d6}\u{5d4}", &.{3} },
        .{ "payment", &.{4} },
        .{ "zebra", &.{} },
    }) |x| {
        const f = try search(&ix, &none, null, &.{}, x[0], .{}, scratch, &S.out);
        try testing.expectEqual(Mode.keywords, f.used);
        try testing.expectEqual(x[1].len, f.hits.len);
        for (x[1], f.hits) |w, h| try testing.expectEqual(w, h.slot);
    }
    try testing.expectError(error.NoEmbeddingEngine, search(&ix, &none, null, &.{}, "x", .{ .mode = .semantic }, scratch, &S.out));
    try testing.expectError(error.EmptyQuery, search(&ix, &none, null, &.{}, " ?! ", .{}, scratch, &S.out));
    // An engine is there, vectors are not: still keywords.
    var ctx: u8 = 0;
    const e: Embedder = .{ .ctx = &ctx, .name = "counts letters", .dimension = 2, .embed = S.embed };
    var v: [2]f32 = undefined;
    try testing.expectEqual(Mode.keywords, (try search(&ix, &none, e, &v, "invoice", .{}, scratch, &S.out)).used);
    var vectors: Vectors = .{ .values = &S.values, .present = &S.present, .dimension = 2 };
    for (texts, 0..) |t, i| {
        var x: [2]f32 = undefined;
        try S.embed(&ctx, .passage, t, &x);
        try vectors.set(@intCast(i), &x);
    }
    const f = try search(&ix, &vectors, e, &v, "invoice", .{}, scratch, &S.out);
    try testing.expectEqual(Mode.hybrid, f.used);
    try testing.expect(f.hits.len == 5 and f.hits[0].similarity != null);
    // One everyday word in common does not outweigh meaning; the whole
    // question does, also where the vector is not made yet.
    const code = try search(&ix, &vectors, e, &v, "ERR_NV-5512", .{}, scratch, &S.out);
    try testing.expect(code.hits[0].slot == 2 and code.hits[0].share > 0.99);
    vectors.present[2] = false;
    const late = try search(&ix, &vectors, e, &v, "ERR_NV-5512", .{}, scratch, &S.out);
    try testing.expect(late.hits[0].slot == 2 and late.hits[0].similarity == null);
    vectors.present[2] = true;
    const far = try search(&ix, &vectors, e, &v, "invoice", .{ .min_similarity = 1.1 }, scratch, &S.out);
    try testing.expectEqual(@as(usize, 2), far.hits.len);
    try testing.expectEqual(Mode.semantic, (try search(&ix, &vectors, e, &v, "zebra", .{ .mode = .semantic }, scratch, &S.out)).used);
    // Removal.
    try testing.expect(ix.removeDocument(0));
    try testing.expectEqual(@as(usize, 1), (try search(&ix, &none, null, &.{}, "invoice", .{}, scratch, &S.out)).hits.len);
    var q: Query = undefined;
    q.init("pay invoice");
    var ranges: [4]Range = undefined;
    try testing.expectEqual(@as(usize, 2), highlight(&q, texts[1], &ranges).len);
}
