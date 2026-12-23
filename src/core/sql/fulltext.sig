//! Full-text index (Layer 0): a positional inverted index over one
//! caller-provided region. No allocator: `bytes` says how large a region a
//! `Capacity` needs and `init` carves it; nothing grows past it (a full
//! index answers error.IndexFull and its owner rebuilds or refuses).
//!
//! What it keeps: documents (a caller's 64-bit id, e.g. a SQL rowid, and each
//! column's length in tokens), terms (the caller's token bytes, already
//! folded/stemmed by its tokenizer: the index never looks inside a term),
//! and for every term its postings: (document slot, column, position) in the
//! order they were added. A document is added token by token in column and
//! position order and documents get increasing slots, so every term's
//! postings are sorted by (slot, column, position) without a sort.
//!
//! Removing a document only marks its slot dead (its postings stay and are
//! skipped by readers that ask); an id added again gets a new slot. Dead
//! postings are counted so an owner can see when a rebuild is worth it
//! (`deadPostings` against `postingCount`).
//!
//! Lookups: a term exactly (`find`), every term with a prefix (`Prefix`),
//! and a term's postings (`Cursor`). Query languages (phrases, NEAR,
//! boolean operators, ranking) are the caller's: this is the storage they
//! share. SQLite's FTS4 tables in Galaxy's libsqlite3 are its first user.
//!
//! `porterStem` is the Porter (1980) stemmer as published in its reference C
//! implementation (with that version's "bli"/"logi" step-2 rules), applied
//! the way SQLite's FTS "porter" tokenizer applies it: words of 3 to 20
//! ASCII letters are stemmed, anything else is lower-cased (long words with
//! digits or other bytes keep their first and last few bytes).
const std = @import("std");

pub const Error = error{ IndexFull, TermTooLong, ColumnOutOfRange, PositionOutOfRange, DuplicateDocument, BadCapacity };

/// Columns a document may have (a column number fits a posting's top byte).
pub const max_columns: u32 = 255;
/// Positions within one column (24 bits).
pub const max_position: u32 = (1 << 24) - 1;
pub const max_term_bytes: u32 = 1024;

const empty: u32 = 0;
const tomb: u32 = 0xffff_ffff;
const none: u32 = 0xffff_ffff;

/// One occurrence of a term.
pub const Posting = extern struct {
    slot: u32,
    /// column << 24 | position
    cp: u32,
    pub fn column(p: Posting) u32 {
        return p.cp >> 24;
    }
    pub fn position(p: Posting) u32 {
        return p.cp & max_position;
    }
    /// The sort key (slot, column, position).
    pub fn key(p: Posting) u64 {
        return (@as(u64, p.slot) << 32) | p.cp;
    }
};

pub const Capacity = struct {
    /// Distinct terms and their bytes in total.
    terms: u32 = 1 << 18,
    term_bytes: u32 = 4 << 20,
    /// Document slots (every add takes one, removed ones included).
    docs: u32 = 1 << 18,
    /// Postings, dead ones included.
    postings: u32 = 1 << 22,
    columns: u32 = 1,
};

const Term = extern struct {
    off: u32,
    len: u32,
    head: u32,
    tail: u32,
    /// Postings of the term (dead ones included).
    count: u32,
};

const Entry = extern struct {
    p: Posting,
    next: u32,
};

const Doc = extern struct {
    id: i64,
    live: u32,
    tokens: u32,
};

fn pow2(n: u64) u64 {
    var k: u64 = 1;
    while (k < n) k <<= 1;
    return k;
}

fn hashBytes(b: []const u8) u32 {
    var h: u32 = 2166136261;
    for (b) |ch| {
        h ^= ch;
        h *%= 16777619;
    }
    return h;
}
fn hashId(id: i64) u32 {
    var x: u64 = @bitCast(id);
    x ^= x >> 33;
    x *%= 0xff51afd7ed558ccd;
    x ^= x >> 33;
    return @truncate(x);
}

const Layout = struct {
    term_hash: usize,
    terms: usize,
    term_bytes: usize,
    entries: usize,
    docs: usize,
    doc_hash: usize,
    lens: usize,
    total: usize,
    term_hash_cap: u32,
    doc_hash_cap: u32,
};

fn layout(cap: Capacity) Error!Layout {
    if (cap.columns == 0 or cap.columns > max_columns or cap.terms == 0 or cap.docs == 0) return error.BadCapacity;
    var l: Layout = undefined;
    l.term_hash_cap = @intCast(pow2(@as(u64, cap.terms) * 2));
    l.doc_hash_cap = @intCast(pow2(@as(u64, cap.docs) * 2));
    var at: usize = 0;
    const al = struct {
        fn up(x: usize) usize {
            return (x + 15) & ~@as(usize, 15);
        }
    };
    l.term_hash = at;
    at = al.up(at + @as(usize, l.term_hash_cap) * 4);
    l.terms = at;
    at = al.up(at + @as(usize, cap.terms) * @sizeOf(Term));
    l.term_bytes = at;
    at = al.up(at + cap.term_bytes);
    l.entries = at;
    at = al.up(at + @as(usize, cap.postings) * @sizeOf(Entry));
    l.docs = at;
    at = al.up(at + @as(usize, cap.docs) * @sizeOf(Doc));
    l.doc_hash = at;
    at = al.up(at + @as(usize, l.doc_hash_cap) * 4);
    l.lens = at;
    at = al.up(at + @as(usize, cap.docs) * cap.columns * 4);
    l.total = at;
    return l;
}

/// The region `init` needs for `cap`.
pub fn bytes(cap: Capacity) Error!usize {
    return (try layout(cap)).total;
}

pub const Index = struct {
    cap: Capacity,
    term_hash: []u32,
    terms: []Term,
    term_bytes: []u8,
    entries: []Entry,
    docs: []Doc,
    doc_hash: []u32,
    lens: []u32,
    nterms: u32 = 0,
    nbytes: u32 = 0,
    nentries: u32 = 0,
    ndocs: u32 = 0,
    live_docs: u32 = 0,
    dead_entries: u32 = 0,
    /// Tokens of live documents per column.
    totals: [max_columns]u64 = @splat(0),

    /// An index over `mem` (at least `bytes(cap)` long, 16-byte aligned;
    /// its contents are overwritten as needed: fresh anonymous memory, as
    /// from mmap, needs no clearing beyond the hash tables `init` clears).
    pub fn init(mem: []u8, cap: Capacity) Error!Index {
        const l = try layout(cap);
        if (mem.len < l.total or @intFromPtr(mem.ptr) & 15 != 0) return error.BadCapacity;
        var ix = Index{
            .cap = cap,
            .term_hash = @as([*]u32, @ptrCast(@alignCast(mem.ptr + l.term_hash)))[0..l.term_hash_cap],
            .terms = @as([*]Term, @ptrCast(@alignCast(mem.ptr + l.terms)))[0..cap.terms],
            .term_bytes = mem[l.term_bytes..][0..cap.term_bytes],
            .entries = @as([*]Entry, @ptrCast(@alignCast(mem.ptr + l.entries)))[0..cap.postings],
            .docs = @as([*]Doc, @ptrCast(@alignCast(mem.ptr + l.docs)))[0..cap.docs],
            .doc_hash = @as([*]u32, @ptrCast(@alignCast(mem.ptr + l.doc_hash)))[0..l.doc_hash_cap],
            .lens = @as([*]u32, @ptrCast(@alignCast(mem.ptr + l.lens)))[0 .. @as(usize, cap.docs) * cap.columns],
        };
        ix.clear();
        return ix;
    }

    /// Forgets every document and term (the region is kept).
    pub fn clear(ix: *Index) void {
        @memset(ix.term_hash, empty);
        @memset(ix.doc_hash, empty);
        ix.nterms = 0;
        ix.nbytes = 0;
        ix.nentries = 0;
        ix.ndocs = 0;
        ix.live_docs = 0;
        ix.dead_entries = 0;
        ix.totals = @splat(0);
    }

    pub fn columns(ix: *const Index) u32 {
        return ix.cap.columns;
    }

    // ── Terms ───────────────────────────────────────────────────────────────

    fn termText(ix: *const Index, id: u32) []const u8 {
        const t = ix.terms[id];
        return ix.term_bytes[t.off..][0..t.len];
    }

    /// A term's id, or null when no document has it.
    pub fn find(ix: *const Index, term: []const u8) ?u32 {
        if (term.len == 0 or term.len > max_term_bytes) return null;
        const mask = ix.term_hash.len - 1;
        var h: usize = hashBytes(term) & mask;
        while (true) : (h = (h + 1) & mask) {
            const v = ix.term_hash[h];
            if (v == empty) return null;
            if (std.mem.eql(u8, ix.termText(v - 1), term)) return v - 1;
        }
    }

    fn intern(ix: *Index, term: []const u8) Error!u32 {
        if (term.len == 0 or term.len > max_term_bytes) return error.TermTooLong;
        const mask = ix.term_hash.len - 1;
        var h: usize = hashBytes(term) & mask;
        while (true) : (h = (h + 1) & mask) {
            const v = ix.term_hash[h];
            if (v == empty) break;
            if (std.mem.eql(u8, ix.termText(v - 1), term)) return v - 1;
        }
        if (ix.nterms == ix.terms.len or ix.nbytes + term.len > ix.term_bytes.len) return error.IndexFull;
        const id = ix.nterms;
        @memcpy(ix.term_bytes[ix.nbytes..][0..term.len], term);
        ix.terms[id] = .{ .off = ix.nbytes, .len = @intCast(term.len), .head = none, .tail = none, .count = 0 };
        ix.nbytes += @intCast(term.len);
        ix.nterms += 1;
        ix.term_hash[h] = id + 1;
        return id;
    }

    /// Term `id`'s bytes.
    pub fn termBytes(ix: *const Index, id: u32) []const u8 {
        return ix.termText(id);
    }
    pub fn termCount(ix: *const Index) u32 {
        return ix.nterms;
    }
    /// Postings of term `id`, dead ones included.
    pub fn postingsOf(ix: *const Index, id: u32) u32 {
        return ix.terms[id].count;
    }

    /// Every term starting with a prefix (in no particular order).
    pub const Prefix = struct {
        ix: *const Index,
        prefix: []const u8,
        at: u32 = 0,
        pub fn next(p: *Prefix) ?u32 {
            while (p.at < p.ix.nterms) {
                const id = p.at;
                p.at += 1;
                if (std.mem.startsWith(u8, p.ix.termText(id), p.prefix)) return id;
            }
            return null;
        }
    };
    pub fn prefix(ix: *const Index, pre: []const u8) Prefix {
        return .{ .ix = ix, .prefix = pre };
    }

    /// A term's postings in (slot, column, position) order.
    pub const Cursor = struct {
        ix: *const Index,
        at: u32,
        live_only: bool,
        pub fn next(c: *Cursor) ?Posting {
            while (c.at != none) {
                const e = c.ix.entries[c.at];
                c.at = e.next;
                if (c.live_only and c.ix.docs[e.p.slot].live == 0) continue;
                return e.p;
            }
            return null;
        }
    };
    /// Postings of term `id` (`live_only`: skipping removed documents).
    pub fn cursor(ix: *const Index, id: u32, live_only: bool) Cursor {
        return .{ .ix = ix, .at = ix.terms[id].head, .live_only = live_only };
    }

    // ── Documents ───────────────────────────────────────────────────────────

    /// The live slot of document `id`.
    pub fn slotOf(ix: *const Index, id: i64) ?u32 {
        const mask = ix.doc_hash.len - 1;
        var h: usize = hashId(id) & mask;
        while (true) : (h = (h + 1) & mask) {
            const v = ix.doc_hash[h];
            if (v == empty) return null;
            if (v != tomb and ix.docs[v - 1].id == id) return v - 1;
        }
    }

    /// A new document: its slot, which `addToken`/`setLength` take.
    pub fn addDocument(ix: *Index, id: i64) Error!u32 {
        if (ix.slotOf(id) != null) return error.DuplicateDocument;
        if (ix.ndocs == ix.docs.len) return error.IndexFull;
        const mask = ix.doc_hash.len - 1;
        var h: usize = hashId(id) & mask;
        while (ix.doc_hash[h] != empty and ix.doc_hash[h] != tomb) h = (h + 1) & mask;
        const slot = ix.ndocs;
        ix.ndocs += 1;
        ix.docs[slot] = .{ .id = id, .live = 1, .tokens = 0 };
        @memset(ix.lens[@as(usize, slot) * ix.cap.columns ..][0..ix.cap.columns], 0);
        ix.doc_hash[h] = slot + 1;
        ix.live_docs += 1;
        return slot;
    }

    /// One token of document `slot` (in column, then position order).
    pub fn addToken(ix: *Index, slot: u32, col: u32, pos: u32, text: []const u8) Error!void {
        if (col >= ix.cap.columns) return error.ColumnOutOfRange;
        if (pos > max_position) return error.PositionOutOfRange;
        if (ix.nentries == ix.entries.len) return error.IndexFull;
        const id = try ix.intern(text);
        const k = ix.nentries;
        ix.nentries += 1;
        ix.entries[k] = .{ .p = .{ .slot = slot, .cp = (col << 24) | pos }, .next = none };
        const t = &ix.terms[id];
        if (t.tail == none) t.head = k else ix.entries[t.tail].next = k;
        t.tail = k;
        t.count += 1;
        ix.docs[slot].tokens += 1;
    }

    /// Column `col`'s length of document `slot`, in tokens (what ranking
    /// functions read; a tokenizer's positions may skip, so it is the
    /// caller's count).
    pub fn setLength(ix: *Index, slot: u32, col: u32, tokens: u32) void {
        if (col >= ix.cap.columns) return;
        const at = @as(usize, slot) * ix.cap.columns + col;
        if (ix.docs[slot].live != 0) {
            ix.totals[col] -= ix.lens[at];
            ix.totals[col] += tokens;
        }
        ix.lens[at] = tokens;
    }

    pub fn length(ix: *const Index, slot: u32, col: u32) u32 {
        return ix.lens[@as(usize, slot) * ix.cap.columns + col];
    }
    pub fn idOf(ix: *const Index, slot: u32) i64 {
        return ix.docs[slot].id;
    }
    pub fn isLive(ix: *const Index, slot: u32) bool {
        return ix.docs[slot].live != 0;
    }
    pub fn liveDocuments(ix: *const Index) u32 {
        return ix.live_docs;
    }
    /// Tokens in column `col` over the live documents.
    pub fn columnTokens(ix: *const Index, col: u32) u64 {
        return ix.totals[col];
    }
    pub fn slotCount(ix: *const Index) u32 {
        return ix.ndocs;
    }
    pub fn postingCount(ix: *const Index) u32 {
        return ix.nentries;
    }
    pub fn deadPostings(ix: *const Index) u32 {
        return ix.dead_entries;
    }

    /// Removes document `id` (false: it was not there).
    pub fn removeDocument(ix: *Index, id: i64) bool {
        const mask = ix.doc_hash.len - 1;
        var h: usize = hashId(id) & mask;
        while (true) : (h = (h + 1) & mask) {
            const v = ix.doc_hash[h];
            if (v == empty) return false;
            if (v != tomb and ix.docs[v - 1].id == id) {
                const slot = v - 1;
                ix.doc_hash[h] = tomb;
                const d = &ix.docs[slot];
                d.live = 0;
                ix.live_docs -= 1;
                ix.dead_entries += d.tokens;
                for (0..ix.cap.columns) |c| ix.totals[c] -= ix.lens[@as(usize, slot) * ix.cap.columns + c];
                return true;
            }
        }
    }
};

// ── Porter's stemmer ────────────────────────────────────────────────────────

/// The longest word the stemmer changes; longer ones are copied.
pub const stem_max = 20;

fn copyWord(word: []const u8, out: []u8) []const u8 {
    var digit = false;
    const n = @min(word.len, out.len);
    for (word[0..n], 0..) |ch, i| {
        if (ch >= '0' and ch <= '9') digit = true;
        out[i] = std.ascii.toLower(ch);
    }
    const mx: usize = if (digit) 3 else 10;
    if (n > mx * 2) {
        var j = mx;
        var i = n - mx;
        while (i < n) : ({
            i += 1;
            j += 1;
        }) out[j] = out[i];
        return out[0..j];
    }
    return out[0..n];
}

/// `word` stemmed into `out` (at least `word.len` bytes).
pub fn porterStem(word: []const u8, out: []u8) []const u8 {
    if (word.len < 3 or word.len > stem_max or out.len < word.len) return copyWord(word, out);
    var b: [stem_max + 1]u8 = undefined;
    for (word, 0..) |ch, i| {
        const l = std.ascii.toLower(ch);
        if (l < 'a' or l > 'z') return copyWord(word, out);
        b[i] = l;
    }
    var p = Porter{ .b = &b, .k = word.len - 1 };
    p.run();
    @memcpy(out[0 .. p.k + 1], b[0 .. p.k + 1]);
    return out[0 .. p.k + 1];
}

/// The reference implementation's state: b[0..k] is the word, j a mark.
const Porter = struct {
    b: *[stem_max + 1]u8,
    k: usize,
    j: usize = 0,

    fn cons(p: *const Porter, i: usize) bool {
        return switch (p.b[i]) {
            'a', 'e', 'i', 'o', 'u' => false,
            'y' => if (i == 0) true else !p.cons(i - 1),
            else => true,
        };
    }
    /// The number of consonant sequences between 0 and j.
    fn m(p: *const Porter) usize {
        var n: usize = 0;
        var i: usize = 0;
        while (true) {
            if (i > p.j) return n;
            if (!p.cons(i)) break;
            i += 1;
        }
        i += 1;
        while (true) {
            while (true) {
                if (i > p.j) return n;
                if (p.cons(i)) break;
                i += 1;
            }
            i += 1;
            n += 1;
            while (true) {
                if (i > p.j) return n;
                if (!p.cons(i)) break;
                i += 1;
            }
            i += 1;
        }
    }
    fn vowelInStem(p: *const Porter) bool {
        var i: usize = 0;
        while (i <= p.j) : (i += 1) if (!p.cons(i)) return true;
        return false;
    }
    fn doublec(p: *const Porter, j: usize) bool {
        if (j < 1) return false;
        if (p.b[j] != p.b[j - 1]) return false;
        return p.cons(j);
    }
    fn cvc(p: *const Porter, i: usize) bool {
        if (i < 2 or !p.cons(i) or p.cons(i - 1) or !p.cons(i - 2)) return false;
        const ch = p.b[i];
        return !(ch == 'w' or ch == 'x' or ch == 'y');
    }
    fn ends(p: *Porter, s: []const u8) bool {
        if (s.len > p.k + 1) return false;
        if (!std.mem.eql(u8, p.b[p.k + 1 - s.len .. p.k + 1], s)) return false;
        // (j may be "before the word": the reference's j = -1)
        p.j = p.k -% s.len;
        return true;
    }
    fn setto(p: *Porter, s: []const u8) void {
        const at = p.j +% 1;
        @memcpy(p.b[at..][0..s.len], s);
        p.k = p.j +% s.len;
    }
    fn mOk(p: *const Porter) bool {
        // m() with j = -1 is 0
        if (p.j == std.math.maxInt(usize)) return false;
        return p.m() > 0;
    }
    fn r(p: *Porter, s: []const u8) void {
        if (p.mOk()) p.setto(s);
    }

    fn step1ab(p: *Porter) void {
        if (p.b[p.k] == 's') {
            if (p.ends("sses")) {
                p.k -= 2;
            } else if (p.ends("ies")) {
                p.setto("i");
            } else if (p.k >= 1 and p.b[p.k - 1] != 's') p.k -= 1;
        }
        if (p.ends("eed")) {
            if (p.mOk()) p.k -= 1;
        } else if ((p.ends("ed") or p.ends("ing")) and p.j != std.math.maxInt(usize) and p.vowelInStem()) {
            p.k = p.j;
            if (p.ends("at")) {
                p.setto("ate");
            } else if (p.ends("bl")) {
                p.setto("ble");
            } else if (p.ends("iz")) {
                p.setto("ize");
            } else if (p.doublec(p.k)) {
                p.k -= 1;
                const ch = p.b[p.k];
                if (ch == 'l' or ch == 's' or ch == 'z') p.k += 1;
            } else {
                p.j = p.k;
                if (p.m() == 1 and p.cvc(p.k)) p.setto("e");
            }
        }
    }
    fn step1c(p: *Porter) void {
        if (p.ends("y") and p.j != std.math.maxInt(usize) and p.vowelInStem()) p.b[p.k] = 'i';
    }
    fn step2(p: *Porter) void {
        if (p.k < 1) return;
        switch (p.b[p.k - 1]) {
            'a' => {
                if (p.ends("ational")) return p.r("ate");
                if (p.ends("tional")) return p.r("tion");
            },
            'c' => {
                if (p.ends("enci")) return p.r("ence");
                if (p.ends("anci")) return p.r("ance");
            },
            'e' => if (p.ends("izer")) return p.r("ize"),
            'l' => {
                if (p.ends("bli")) return p.r("ble");
                if (p.ends("alli")) return p.r("al");
                if (p.ends("entli")) return p.r("ent");
                if (p.ends("eli")) return p.r("e");
                if (p.ends("ousli")) return p.r("ous");
            },
            'o' => {
                if (p.ends("ization")) return p.r("ize");
                if (p.ends("ation")) return p.r("ate");
                if (p.ends("ator")) return p.r("ate");
            },
            's' => {
                if (p.ends("alism")) return p.r("al");
                if (p.ends("iveness")) return p.r("ive");
                if (p.ends("fulness")) return p.r("ful");
                if (p.ends("ousness")) return p.r("ous");
            },
            't' => {
                if (p.ends("aliti")) return p.r("al");
                if (p.ends("iviti")) return p.r("ive");
                if (p.ends("biliti")) return p.r("ble");
            },
            'g' => if (p.ends("logi")) return p.r("log"),
            else => {},
        }
    }
    fn step3(p: *Porter) void {
        switch (p.b[p.k]) {
            'e' => {
                if (p.ends("icate")) return p.r("ic");
                if (p.ends("ative")) return p.r("");
                if (p.ends("alize")) return p.r("al");
            },
            'i' => if (p.ends("iciti")) return p.r("ic"),
            'l' => {
                if (p.ends("ical")) return p.r("ic");
                if (p.ends("ful")) return p.r("");
            },
            's' => if (p.ends("ness")) return p.r(""),
            else => {},
        }
    }
    fn step4(p: *Porter) void {
        if (p.k < 1) return;
        const found = switch (p.b[p.k - 1]) {
            'a' => p.ends("al"),
            'c' => p.ends("ance") or p.ends("ence"),
            'e' => p.ends("er"),
            'i' => p.ends("ic"),
            'l' => p.ends("able") or p.ends("ible"),
            'n' => p.ends("ant") or p.ends("ement") or p.ends("ment") or p.ends("ent"),
            'o' => (p.ends("ion") and p.j != std.math.maxInt(usize) and (p.b[p.j] == 's' or p.b[p.j] == 't')) or p.ends("ou"),
            's' => p.ends("ism"),
            't' => p.ends("ate") or p.ends("iti"),
            'u' => p.ends("ous"),
            'v' => p.ends("ive"),
            'z' => p.ends("ize"),
            else => false,
        };
        if (!found) return;
        if (p.j == std.math.maxInt(usize)) return;
        if (p.m() > 1) p.k = p.j;
    }
    fn step5(p: *Porter) void {
        p.j = p.k;
        if (p.b[p.k] == 'e') {
            const a = p.m();
            if (a > 1 or (a == 1 and !p.cvc(p.k - 1))) p.k -= 1;
        }
        if (p.b[p.k] == 'l' and p.doublec(p.k) and p.m() > 1) p.k -= 1;
    }
    fn run(p: *Porter) void {
        if (p.k <= 1) return;
        p.step1ab();
        if (p.k > 0) {
            p.step1c();
            p.step2();
            p.step3();
            p.step4();
            p.step5();
        }
    }
};
