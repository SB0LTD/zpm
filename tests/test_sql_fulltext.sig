//! sql.fulltext: the positional inverted index (documents, terms, postings
//! in (slot, column, position) order, removal, prefixes, full capacity) and
//! Porter's stemmer on the reference vocabulary's well-known cases.
const std = @import("std");
const ft = @import("fulltext");

var checks: usize = 0;
fn check(ok: bool) !void {
    checks += 1;
    if (!ok) {
        std.debug.print("fulltext assertion {d}\n", .{checks});
        return error.FulltextContractFailed;
    }
}

var region: [1 << 20]u8 align(16) = undefined;

fn addText(ix: *ft.Index, id: i64, cols: []const []const u8) !void {
    const slot = try ix.addDocument(id);
    for (cols, 0..) |text, c| {
        var pos: u32 = 0;
        var it = std.mem.tokenizeScalar(u8, text, ' ');
        while (it.next()) |w| : (pos += 1) try ix.addToken(slot, @intCast(c), pos, w);
        ix.setLength(slot, @intCast(c), pos);
    }
}

fn collect(ix: *const ft.Index, term: []const u8, live: bool, out: []ft.Posting) usize {
    const id = ix.find(term) orelse return 0;
    var cur = ix.cursor(id, live);
    var n: usize = 0;
    while (cur.next()) |p| : (n += 1) out[n] = p;
    return n;
}

fn stem(word: []const u8, want: []const u8) !void {
    var buf: [64]u8 = undefined;
    const got = ft.porterStem(word, &buf);
    if (!std.mem.eql(u8, got, want)) std.debug.print("porter {s}: {s}, wanted {s}\n", .{ word, got, want });
    try check(std.mem.eql(u8, got, want));
}

pub fn main(init: std.process.Init) !void {
    _ = init;
    const cap = ft.Capacity{ .terms = 256, .term_bytes = 4096, .docs = 64, .postings = 1024, .columns = 2 };
    const need = try ft.bytes(cap);
    try check(need <= region.len);
    var ix = try ft.Index.init(region[0..need], cap);

    // documents, terms and postings
    try addText(&ix, 10, &.{ "the quick brown fox", "jumps over the dog" });
    try addText(&ix, 7, &.{ "a lazy dog", "the end" });
    try addText(&ix, 99, &.{ "quick quick", "" });
    try check(ix.liveDocuments() == 3 and ix.columnTokens(0) == 9 and ix.columnTokens(1) == 6);
    var ps: [64]ft.Posting = undefined;
    var n = collect(&ix, "the", true, &ps);
    try check(n == 3);
    // (slot 0 column 0 position 0, slot 0 column 1 position 2, slot 1 column 1 position 0)
    try check(ps[0].slot == 0 and ps[0].column() == 0 and ps[0].position() == 0);
    try check(ps[1].slot == 0 and ps[1].column() == 1 and ps[1].position() == 2);
    try check(ps[2].slot == 1 and ps[2].column() == 1 and ps[2].position() == 0);
    for (1..n) |k| try check(ps[k - 1].key() < ps[k].key());
    n = collect(&ix, "quick", true, &ps);
    try check(n == 3 and ps[1].slot == 2 and ps[2].position() == 1);
    try check(ix.find("cat") == null);
    try check(ix.slotOf(7).? == 1 and ix.idOf(1) == 7 and ix.length(0, 1) == 4);
    try check(ix.addDocument(7) == error.DuplicateDocument);

    // prefixes
    var pre = ix.prefix("qu");
    var seen: usize = 0;
    while (pre.next()) |id| {
        try check(std.mem.startsWith(u8, ix.termBytes(id), "qu"));
        seen += 1;
    }
    try check(seen == 1);
    pre = ix.prefix("d");
    seen = 0;
    while (pre.next()) |_| seen += 1;
    try check(seen == 1); // dog

    // removal: the postings stay, readers that ask skip them
    try check(ix.removeDocument(10) and !ix.removeDocument(10));
    try check(ix.slotOf(10) == null and ix.liveDocuments() == 2 and ix.deadPostings() == 8);
    try check(ix.columnTokens(0) == 5 and ix.columnTokens(1) == 2);
    n = collect(&ix, "the", true, &ps);
    try check(n == 1 and ps[0].slot == 1);
    n = collect(&ix, "the", false, &ps);
    try check(n == 3);
    // the same id again: a new slot after every other
    try addText(&ix, 10, &.{ "fox again", "" });
    try check(ix.slotOf(10).? == 3);
    n = collect(&ix, "fox", true, &ps);
    try check(n == 1 and ps[0].slot == 3);

    // a full index refuses, and clears
    const small = ft.Capacity{ .terms = 4, .term_bytes = 64, .docs = 4, .postings = 6, .columns = 1 };
    var ix2 = try ft.Index.init(region[0..try ft.bytes(small)], small);
    const s = try ix2.addDocument(1);
    for (0..6) |k| try ix2.addToken(s, 0, @intCast(k), "a");
    try check(ix2.addToken(s, 0, 6, "a") == error.IndexFull);
    try check(ix2.addToken(s, 1, 0, "a") == error.ColumnOutOfRange);
    ix2.clear();
    try check(ix2.liveDocuments() == 0 and ix2.find("a") == null);
    _ = try ix2.addDocument(1);

    // Porter's stemmer (its reference vocabulary)
    try stem("caresses", "caress");
    try stem("ponies", "poni");
    try stem("ties", "ti");
    try stem("cats", "cat");
    try stem("feed", "feed");
    try stem("agreed", "agre");
    try stem("plastered", "plaster");
    try stem("motoring", "motor");
    try stem("sing", "sing");
    try stem("conflated", "conflat");
    try stem("troubled", "troubl");
    try stem("sized", "size");
    try stem("hopping", "hop");
    try stem("falling", "fall");
    try stem("filing", "file");
    try stem("happy", "happi");
    try stem("relational", "relat");
    try stem("conditional", "condit");
    try stem("valenci", "valenc");
    try stem("digitizer", "digit");
    try stem("vietnamization", "vietnam");
    try stem("predication", "predic");
    try stem("operator", "oper");
    try stem("feudalism", "feudal");
    try stem("decisiveness", "decis");
    try stem("hopefulness", "hope");
    try stem("formaliti", "formal");
    try stem("sensibiliti", "sensibl");
    try stem("triplicate", "triplic");
    try stem("formative", "form");
    try stem("electrical", "electr");
    try stem("goodness", "good");
    try stem("revival", "reviv");
    try stem("allowance", "allow");
    try stem("adjustment", "adjust");
    try stem("adoption", "adopt");
    try stem("generalizations", "gener");
    try stem("oscillators", "oscil");
    try stem("controll", "control");
    try stem("rate", "rate");
    try stem("Running", "run");
    // (not stemmed: too short, digits, other bytes, too long)
    try stem("ab", "ab");
    try stem("ABC123", "abc123");
    try stem("x2y", "x2y");
    try stem("internationalizations", "internatioalizations");
    std.debug.print("fulltext {d} checks passed\n", .{checks});
}
