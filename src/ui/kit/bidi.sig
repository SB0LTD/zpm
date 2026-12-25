//! The Unicode Bidirectional Algorithm (UAX #9) for the kit's text: a
//! paragraph's direction from its first strong character (P2, P3), the
//! explicit embeddings, overrides and isolates (X1-X10), European and Arabic
//! numbers (W1-W7), paired brackets (N0), neutrals (N1, N2) and the implicit
//! levels (I1, I2); then, line by line after line breaking, trailing
//! whitespace (L1), the reordering (L2), combining marks back after their
//! base (L3) and mirrored glyphs (L4).
//!
//! Code points in, levels and a visual order out: fonts, widths and drawing
//! are text.sig's. The classes come from bidi_tables.sig (generated from
//! Unicode by Galaxy's bidi_tables.py); brackets and mirrored glyphs are
//! the lists below. No allocator: a paragraph resolves in a caller's
//! `Paragraph` (up to MAX code points).
//!
//! Simplifications, all outside what the kit shows: a paragraph separator
//! inside the text given (text.sig splits paragraphs at newlines) only takes
//! the paragraph level (X8); mirroring covers the brackets, quotes and the
//! common relations rather than all of BidiMirroring.txt.

const std = @import("std");
const tables = @import("bidi_tables.sig");

/// The bidirectional character types (Bidi_Class). The order is the
/// generated table's.
pub const Class = enum(u5) {
    L, // left to right
    R, // right to left (Hebrew)
    AL, // Arabic letter
    EN, // European number
    ES, // European separator (+ -)
    ET, // European terminator ($ % #)
    AN, // Arabic number
    CS, // common separator (, . : /)
    NSM, // nonspacing mark (niqqud)
    BN, // boundary neutral (controls, joiners)
    B, // paragraph separator
    S, // segment separator (tab)
    WS, // whitespace
    ON, // other neutral
    LRE,
    LRO,
    RLE,
    RLO,
    PDF,
    LRI,
    RLI,
    FSI,
    PDI,
};

/// Up to how many code points one paragraph resolves.
pub const MAX = 16384;
/// The deepest explicit embedding (UAX #9 max_depth).
pub const MAX_DEPTH = 125;

const NONE: u16 = 0xFFFF;
const COVERED_DEFAULT: u32 = 31;

// ── Classes ─────────────────────────────────────────────────────────────────

/// The Bidi_Class of `cp`.
pub fn classOf(cp: u32) Class {
    if (cp < 0x80) return ascii[cp];
    return lookup(cp);
}

const ascii = blk: {
    @setEvalBranchQuota(20_000);
    var t: [128]Class = undefined;
    for (0..128) |c| t[c] = lookup(@intCast(c));
    break :blk t;
};

fn lookup(cp: u32) Class {
    const runs = &tables.runs;
    // The last run that starts at or before cp.
    var lo: usize = 0;
    var hi: usize = runs.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (runs[mid] >> 5 <= cp) lo = mid + 1 else hi = mid;
    }
    if (lo == 0) return .L;
    const k = runs[lo - 1] & 31;
    if (k == COVERED_DEFAULT) return defaultClass(cp);
    return @enumFromInt(k);
}

/// DerivedBidiClass.txt's defaults, for code points the table leaves out.
fn defaultClass(cp: u32) Class {
    return switch (cp) {
        0x0590...0x05FF, 0x07C0...0x085F, 0xFB1D...0xFB4F, 0x10800...0x10CFF, 0x10D40...0x10EBF,
        0x10F00...0x10F2F, 0x10F70...0x10FFF, 0x1E800...0x1EC6F, 0x1ECC0...0x1ECFF, 0x1ED50...0x1EDFF,
        0x1EF00...0x1EFFF,
        => .R,
        0x0600...0x07BF, 0x0860...0x08FF, 0xFB50...0xFDCF, 0xFDF0...0xFDFF, 0xFE70...0xFEFF,
        0x10D00...0x10D3F, 0x10EC0...0x10EFF, 0x10F30...0x10F6F, 0x1EC70...0x1ECBF, 0x1ED00...0x1ED4F,
        0x1EE00...0x1EEFF,
        => .AL,
        0x20A0...0x20CF => .ET,
        0x2060...0x206F, 0xFFF0...0xFFF8, 0xE0000...0xE0FFF, 0xFDD0...0xFDEF => .BN,
        else => if (cp & 0xFFFE == 0xFFFE) .BN else .L,
    };
}

/// X9 removes these (they keep a level only so they never split a run).
fn removed(c: Class) bool {
    return switch (c) {
        .LRE, .LRO, .RLE, .RLO, .PDF, .BN => true,
        else => false,
    };
}

fn isolateInitiator(c: Class) bool {
    return c == .LRI or c == .RLI or c == .FSI;
}

/// Whether `cp` is one of the invisible controls that only steer the
/// direction (marks, embeddings, overrides, isolates).
pub fn isControl(cp: u32) bool {
    return cp == 0x061C or cp == 0x200E or cp == 0x200F or (cp >= 0x202A and cp <= 0x202E) or (cp >= 0x2066 and cp <= 0x2069);
}

// ── Brackets and mirrors ────────────────────────────────────────────────────

/// BidiBrackets.txt: the opening and closing bracket of each pair.
const bracket_pairs = [_][2]u32{
    .{ 0x0028, 0x0029 }, .{ 0x005B, 0x005D }, .{ 0x007B, 0x007D }, .{ 0x0F3A, 0x0F3B },
    .{ 0x0F3C, 0x0F3D }, .{ 0x169B, 0x169C }, .{ 0x2045, 0x2046 }, .{ 0x207D, 0x207E },
    .{ 0x208D, 0x208E }, .{ 0x2308, 0x2309 }, .{ 0x230A, 0x230B }, .{ 0x2329, 0x232A },
    .{ 0x2768, 0x2769 }, .{ 0x276A, 0x276B }, .{ 0x276C, 0x276D }, .{ 0x276E, 0x276F },
    .{ 0x2770, 0x2771 }, .{ 0x2772, 0x2773 }, .{ 0x2774, 0x2775 }, .{ 0x27C5, 0x27C6 },
    .{ 0x27E6, 0x27E7 }, .{ 0x27E8, 0x27E9 }, .{ 0x27EA, 0x27EB }, .{ 0x27EC, 0x27ED },
    .{ 0x27EE, 0x27EF }, .{ 0x2983, 0x2984 }, .{ 0x2985, 0x2986 }, .{ 0x2987, 0x2988 },
    .{ 0x2989, 0x298A }, .{ 0x298B, 0x298C }, .{ 0x298D, 0x2990 }, .{ 0x298F, 0x298E },
    .{ 0x2991, 0x2992 }, .{ 0x2993, 0x2994 }, .{ 0x2995, 0x2996 }, .{ 0x2997, 0x2998 },
    .{ 0x29D8, 0x29D9 }, .{ 0x29DA, 0x29DB }, .{ 0x29FC, 0x29FD }, .{ 0x2E22, 0x2E23 },
    .{ 0x2E24, 0x2E25 }, .{ 0x2E26, 0x2E27 }, .{ 0x2E28, 0x2E29 }, .{ 0x2E55, 0x2E56 },
    .{ 0x2E57, 0x2E58 }, .{ 0x2E59, 0x2E5A }, .{ 0x2E5B, 0x2E5C }, .{ 0x3008, 0x3009 },
    .{ 0x300A, 0x300B }, .{ 0x300C, 0x300D }, .{ 0x300E, 0x300F }, .{ 0x3010, 0x3011 },
    .{ 0x3014, 0x3015 }, .{ 0x3016, 0x3017 }, .{ 0x3018, 0x3019 }, .{ 0x301A, 0x301B },
    .{ 0xFE59, 0xFE5A }, .{ 0xFE5B, 0xFE5C }, .{ 0xFE5D, 0xFE5E }, .{ 0xFF08, 0xFF09 },
    .{ 0xFF3B, 0xFF3D }, .{ 0xFF5B, 0xFF5D }, .{ 0xFF5F, 0xFF60 }, .{ 0xFF62, 0xFF63 },
};

const Bracket = struct { pair: u32, open: bool };

/// The pair of a paired bracket, and whether it opens.
pub fn bracketOf(cp: u32) ?Bracket {
    switch (cp) {
        '(' => return .{ .pair = ')', .open = true },
        ')' => return .{ .pair = '(', .open = false },
        '[' => return .{ .pair = ']', .open = true },
        ']' => return .{ .pair = '[', .open = false },
        '{' => return .{ .pair = '}', .open = true },
        '}' => return .{ .pair = '{', .open = false },
        else => {},
    }
    if (cp < 0x0F3A) return null;
    for (bracket_pairs) |p| {
        if (p[0] == cp) return .{ .pair = p[1], .open = true };
        if (p[1] == cp) return .{ .pair = p[0], .open = false };
    }
    return null;
}

/// U+2329/U+232A are canonically U+3008/U+3009: they pair with each other.
fn canonicalBracket(cp: u32) u32 {
    return switch (cp) {
        0x2329 => 0x3008,
        0x232A => 0x3009,
        else => cp,
    };
}

/// Mirrored pairs (BidiMirroring.txt): brackets, quotes, comparison and set
/// relations. Each pair maps both ways.
const mirror_pairs = [_][2]u32{
    .{ 0x003C, 0x003E }, .{ 0x00AB, 0x00BB }, .{ 0x2039, 0x203A }, .{ 0x2208, 0x220B },
    .{ 0x2209, 0x220C }, .{ 0x220A, 0x220D }, .{ 0x2215, 0x29F5 }, .{ 0x223C, 0x223D },
    .{ 0x2243, 0x22CD }, .{ 0x2252, 0x2253 }, .{ 0x2254, 0x2255 }, .{ 0x2264, 0x2265 },
    .{ 0x2266, 0x2267 }, .{ 0x2268, 0x2269 }, .{ 0x226A, 0x226B }, .{ 0x226E, 0x226F },
    .{ 0x2270, 0x2271 }, .{ 0x2272, 0x2273 }, .{ 0x2274, 0x2275 }, .{ 0x2276, 0x2277 },
    .{ 0x2278, 0x2279 }, .{ 0x227A, 0x227B }, .{ 0x227C, 0x227D }, .{ 0x227E, 0x227F },
    .{ 0x2280, 0x2281 }, .{ 0x2282, 0x2283 }, .{ 0x2284, 0x2285 }, .{ 0x2286, 0x2287 },
    .{ 0x2288, 0x2289 }, .{ 0x228A, 0x228B }, .{ 0x228F, 0x2290 }, .{ 0x2291, 0x2292 },
    .{ 0x2298, 0x29B8 }, .{ 0x22A2, 0x22A3 }, .{ 0x22B0, 0x22B1 }, .{ 0x22B2, 0x22B3 },
    .{ 0x22B4, 0x22B5 }, .{ 0x22B6, 0x22B7 }, .{ 0x22C9, 0x22CA }, .{ 0x22CB, 0x22CC },
    .{ 0x22D0, 0x22D1 }, .{ 0x22D6, 0x22D7 }, .{ 0x22D8, 0x22D9 }, .{ 0x22DA, 0x22DB },
    .{ 0x22DC, 0x22DD }, .{ 0x22DE, 0x22DF }, .{ 0x22E0, 0x22E1 }, .{ 0x22E2, 0x22E3 },
    .{ 0x22E4, 0x22E5 }, .{ 0x22E6, 0x22E7 }, .{ 0x22E8, 0x22E9 }, .{ 0x22EA, 0x22EB },
    .{ 0x22EC, 0x22ED }, .{ 0x22F0, 0x22F1 }, .{ 0x27C3, 0x27C4 }, .{ 0x27C8, 0x27C9 },
    .{ 0x27CB, 0x27CD }, .{ 0x27D5, 0x27D6 }, .{ 0x27DD, 0x27DE }, .{ 0x27E2, 0x27E3 },
    .{ 0x27E4, 0x27E5 }, .{ 0x29C0, 0x29C1 }, .{ 0x29C4, 0x29C5 }, .{ 0x29CF, 0x29D0 },
    .{ 0x29D1, 0x29D2 }, .{ 0x29D4, 0x29D5 }, .{ 0x29F8, 0x29F9 }, .{ 0x2E02, 0x2E03 },
    .{ 0x2E04, 0x2E05 }, .{ 0x2E09, 0x2E0A }, .{ 0x2E0C, 0x2E0D }, .{ 0x2E1C, 0x2E1D },
    .{ 0x2E20, 0x2E21 }, .{ 0xFE64, 0xFE65 }, .{ 0xFF1C, 0xFF1E },
};

/// The glyph to show for `cp` in a right-to-left run (rule L4): its
/// mirror image if it has one, else itself.
pub fn mirrorOf(cp: u32) u32 {
    if (bracketOf(cp)) |b| return b.pair;
    if (cp < 0x3C) return cp;
    for (mirror_pairs) |p| {
        if (p[0] == cp) return p[1];
        if (p[1] == cp) return p[0];
    }
    return cp;
}

// ── A paragraph ─────────────────────────────────────────────────────────────

/// How a paragraph's direction is chosen: from its first strong character
/// (P2, P3), or forced.
pub const Direction = enum { auto, ltr, rtl };

/// One paragraph's resolved levels, and the working storage resolving them
/// takes (about 128 KiB: keep one in static storage, never on a stack).
pub const Paragraph = struct {
    n: usize = 0,
    /// The paragraph embedding level: 0 left to right, 1 right to left.
    level: u8 = 0,
    /// Each code point's Bidi_Class, as Unicode gives it.
    classes: [MAX]Class = undefined,
    /// Each code point's resolved embedding level (before L1, which is per
    /// line: see `lineOrder`). Odd levels read right to left.
    levels: [MAX]u8 = undefined,
    // Working storage: the types as the rules change them, each isolate
    // initiator's matching PDI (and each PDI's initiator), one isolating
    // run sequence (indices), and run flags.
    types: [MAX]Class = undefined,
    match: [MAX]u16 = undefined,
    seq: [MAX]u16 = undefined,
    flags: [MAX]u8 = undefined,

    /// Resolve the levels of the paragraph `cps` (its first MAX code
    /// points).
    pub fn resolve(p: *Paragraph, cps: []const u32, dir: Direction) void {
        const n = @min(cps.len, MAX);
        p.n = n;
        for (cps[0..n], 0..) |cp, i| p.classes[i] = classOf(cp);
        p.matchIsolates();
        p.level = switch (dir) {
            .ltr => 0,
            .rtl => 1,
            .auto => p.firstStrong(0, n) orelse 0,
        };
        p.explicitLevels();
        p.resolveSequences(cps[0..n]);
        // What X9 removed takes the level before it, so it never splits a
        // run (it is invisible).
        var prev = p.level;
        for (0..n) |i| {
            if (removed(p.classes[i])) p.levels[i] = prev else prev = p.levels[i];
        }
    }

    /// Whether the paragraph reads right to left.
    pub fn rtl(p: *const Paragraph) bool {
        return p.level & 1 == 1;
    }

    /// BD9: each isolate initiator's matching PDI, and each matched PDI's
    /// initiator (NONE: unmatched).
    fn matchIsolates(p: *Paragraph) void {
        var depth: usize = 0;
        for (0..p.n) |i| {
            p.match[i] = NONE;
            switch (p.classes[i]) {
                .LRI, .RLI, .FSI => {
                    p.seq[depth] = @intCast(i);
                    depth += 1;
                },
                .PDI => if (depth > 0) {
                    depth -= 1;
                    const j = p.seq[depth];
                    p.match[j] = @intCast(i);
                    p.match[i] = j;
                },
                .B => depth = 0,
                else => {},
            }
        }
    }

    /// P2, P3: the level the first strong character in [from, to) gives
    /// (skipping isolates), or null if there is none.
    fn firstStrong(p: *const Paragraph, from: usize, to: usize) ?u8 {
        var i = from;
        while (i < to) : (i += 1) {
            switch (p.classes[i]) {
                .L => return 0,
                .R, .AL => return 1,
                .LRI, .RLI, .FSI => {
                    if (p.match[i] == NONE) return null;
                    i = p.match[i];
                },
                .B => return null,
                else => {},
            }
        }
        return null;
    }

    /// X1-X8: the explicit levels and overrides.
    fn explicitLevels(p: *Paragraph) void {
        const Override = enum { none, ltr, rtl };
        const Status = struct { level: u8, override: Override, isolate: bool };
        var stack: [MAX_DEPTH + 2]Status = undefined;
        var sp: usize = 1;
        stack[0] = .{ .level = p.level, .override = .none, .isolate = false };
        var overflow_isolates: usize = 0;
        var overflow_embeddings: usize = 0;
        var valid_isolates: usize = 0;
        for (0..p.n) |i| {
            const c = p.classes[i];
            const top = stack[sp - 1];
            const forced: Class = switch (top.override) {
                .none => c,
                .ltr => .L,
                .rtl => .R,
            };
            p.types[i] = c;
            p.levels[i] = top.level;
            switch (c) {
                .RLE, .LRE, .RLO, .LRO => {
                    const to_rtl = c == .RLE or c == .RLO;
                    const next: u8 = if (to_rtl) (top.level + 1) | 1 else (top.level + 2) & ~@as(u8, 1);
                    if (next <= MAX_DEPTH and overflow_isolates == 0 and overflow_embeddings == 0) {
                        stack[sp] = .{ .level = next, .override = if (c == .RLO) .rtl else if (c == .LRO) .ltr else .none, .isolate = false };
                        sp += 1;
                    } else if (overflow_isolates == 0) overflow_embeddings += 1;
                },
                .RLI, .LRI, .FSI => {
                    p.types[i] = forced;
                    const end = if (p.match[i] != NONE) p.match[i] else p.n;
                    const to_rtl = c == .RLI or (c == .FSI and (p.firstStrong(i + 1, end) orelse 0) == 1);
                    const next: u8 = if (to_rtl) (top.level + 1) | 1 else (top.level + 2) & ~@as(u8, 1);
                    if (next <= MAX_DEPTH and overflow_isolates == 0 and overflow_embeddings == 0) {
                        valid_isolates += 1;
                        stack[sp] = .{ .level = next, .override = .none, .isolate = true };
                        sp += 1;
                    } else overflow_isolates += 1;
                },
                .PDI => {
                    if (overflow_isolates > 0) {
                        overflow_isolates -= 1;
                    } else if (valid_isolates > 0) {
                        overflow_embeddings = 0;
                        while (!stack[sp - 1].isolate) sp -= 1;
                        sp -= 1;
                        valid_isolates -= 1;
                    }
                    const now = stack[sp - 1];
                    p.levels[i] = now.level;
                    p.types[i] = switch (now.override) {
                        .none => .PDI,
                        .ltr => .L,
                        .rtl => .R,
                    };
                },
                .PDF => {
                    if (overflow_isolates > 0) {} else if (overflow_embeddings > 0) {
                        overflow_embeddings -= 1;
                    } else if (!top.isolate and sp >= 2) sp -= 1;
                },
                .B => p.levels[i] = p.level,
                .BN => {},
                else => p.types[i] = forced,
            }
        }
    }

    /// X10 (BD13): split what X9 keeps into isolating run sequences and
    /// resolve each.
    fn resolveSequences(p: *Paragraph, cps: []const u32) void {
        // flags bit 0: starts a level run; bit 1: in a sequence already.
        var prev: ?u8 = null;
        for (0..p.n) |i| {
            p.flags[i] = 0;
            if (removed(p.classes[i])) continue;
            if (prev == null or prev.? != p.levels[i]) p.flags[i] = 1;
            prev = p.levels[i];
        }
        for (0..p.n) |i| {
            if (p.flags[i] != 1) continue;
            const m = p.collect(i);
            p.resolveSequence(cps, m);
        }
    }

    /// The isolating run sequence that starts with the level run at
    /// `start`, into `seq`; returns its length.
    fn collect(p: *Paragraph, start: usize) usize {
        var m: usize = 0;
        var r = start;
        while (true) {
            var j = r;
            while (j < p.n) : (j += 1) {
                if (removed(p.classes[j])) continue;
                if (j != r and p.flags[j] & 1 != 0) break;
                p.seq[m] = @intCast(j);
                p.flags[j] |= 2;
                m += 1;
            }
            const last = p.seq[m - 1];
            if (!isolateInitiator(p.classes[last]) or p.match[last] == NONE) break;
            // The sequence goes on at the matching PDI's run.
            const pdi = p.match[last];
            if (p.flags[pdi] != 1) break;
            r = pdi;
        }
        return m;
    }

    fn resolveSequence(p: *Paragraph, cps: []const u32, m: usize) void {
        const seq = p.seq[0..m];
        const t = &p.types;
        const level = p.levels[seq[0]];
        // sos and eos: the higher of this level and the one next to the
        // sequence (the paragraph's at its edges, or after an unmatched
        // isolate initiator).
        var before = p.level;
        var k: usize = seq[0];
        while (k > 0) {
            k -= 1;
            if (!removed(p.classes[k])) {
                before = p.levels[k];
                break;
            }
        }
        var after = p.level;
        const last = seq[m - 1];
        if (!isolateInitiator(p.classes[last])) {
            var j: usize = last + 1;
            while (j < p.n) : (j += 1) {
                if (!removed(p.classes[j])) {
                    after = p.levels[j];
                    break;
                }
            }
        }
        const sos: Class = if (@max(before, level) & 1 == 1) .R else .L;
        const eos: Class = if (@max(after, level) & 1 == 1) .R else .L;
        const e: Class = if (level & 1 == 1) .R else .L;

        // W1: a nonspacing mark takes the type before it (ON after an
        // isolate initiator or PDI).
        var prev = sos;
        for (seq) |i| {
            if (t[i] == .NSM) t[i] = switch (prev) {
                .LRI, .RLI, .FSI, .PDI => .ON,
                else => prev,
            };
            prev = t[i];
        }
        // W2: European digits after Arabic letters are Arabic numbers.
        var strong = sos;
        for (seq) |i| switch (t[i]) {
            .L, .R, .AL => strong = t[i],
            .EN => if (strong == .AL) {
                t[i] = .AN;
            },
            else => {},
        };
        // W3
        for (seq) |i| {
            if (t[i] == .AL) t[i] = .R;
        }
        // W4: one separator between two numbers of a kind joins them.
        if (m >= 3) {
            for (1..m - 1) |w| {
                const a = t[seq[w - 1]];
                const b = t[seq[w + 1]];
                switch (t[seq[w]]) {
                    .ES => if (a == .EN and b == .EN) {
                        t[seq[w]] = .EN;
                    },
                    .CS => if (a == b and (a == .EN or a == .AN)) {
                        t[seq[w]] = a;
                    },
                    else => {},
                }
            }
        }
        // W5: terminators next to a European number ($, %) join it.
        var q: usize = 0;
        while (q < m) {
            if (t[seq[q]] != .ET) {
                q += 1;
                continue;
            }
            var j = q;
            while (j < m and t[seq[j]] == .ET) j += 1;
            if ((q > 0 and t[seq[q - 1]] == .EN) or (j < m and t[seq[j]] == .EN)) {
                for (seq[q..j]) |i| t[i] = .EN;
            }
            q = j;
        }
        // W6: the separators and terminators left are neutral.
        for (seq) |i| switch (t[i]) {
            .ES, .ET, .CS => t[i] = .ON,
            else => {},
        };
        // W7: European numbers in left-to-right text are left to right.
        strong = sos;
        for (seq) |i| switch (t[i]) {
            .L, .R => strong = t[i],
            .EN => if (strong == .L) {
                t[i] = .L;
            },
            else => {},
        };

        p.pairBrackets(cps, seq, sos, e);

        // N1, N2: a run of neutrals between two of one direction takes it,
        // else the embedding direction (numbers count as right to left).
        q = 0;
        while (q < m) {
            if (!neutral(t[seq[q]])) {
                q += 1;
                continue;
            }
            var j = q;
            while (j < m and neutral(t[seq[j]])) j += 1;
            const lead = if (q == 0) sos else strongDir(t[seq[q - 1]]) orelse e;
            const trail = if (j == m) eos else strongDir(t[seq[j]]) orelse e;
            const set = if (lead == trail) lead else e;
            for (seq[q..j]) |i| t[i] = set;
            q = j;
        }
        // I1, I2
        for (seq) |i| {
            const lv = p.levels[i];
            p.levels[i] = if (lv & 1 == 0) switch (t[i]) {
                .R => lv + 1,
                .AN, .EN => lv + 2,
                else => lv,
            } else switch (t[i]) {
                .L, .EN, .AN => lv + 1,
                else => lv,
            };
        }
    }

    /// BD16 and N0: paired brackets take the direction of what they hold,
    /// or of the text before them.
    fn pairBrackets(p: *Paragraph, cps: []const u32, seq: []const u16, sos: Class, e: Class) void {
        const t = &p.types;
        const Open = struct { close: u32, at: u16 };
        var open: [63]Open = undefined;
        var depth: usize = 0;
        var pairs: [64][2]u16 = undefined;
        var np: usize = 0;
        for (seq, 0..) |i, q| {
            if (t[i] != .ON) continue;
            const b = bracketOf(cps[i]) orelse continue;
            if (b.open) {
                if (depth == open.len) break;
                open[depth] = .{ .close = canonicalBracket(b.pair), .at = @intCast(q) };
                depth += 1;
                continue;
            }
            const want = canonicalBracket(cps[i]);
            var s = depth;
            while (s > 0) {
                s -= 1;
                if (open[s].close != want) continue;
                if (np < pairs.len) {
                    // (kept in order of the opening bracket)
                    var at = np;
                    while (at > 0 and pairs[at - 1][0] > open[s].at) : (at -= 1) pairs[at] = pairs[at - 1];
                    pairs[at] = .{ open[s].at, @intCast(q) };
                    np += 1;
                }
                depth = s;
                break;
            }
        }
        for (pairs[0..np]) |pr| {
            var has_e = false;
            var has_other = false;
            for (seq[pr[0] + 1 .. pr[1]]) |i| {
                const d = strongDir(t[i]) orelse continue;
                if (d == e) {
                    has_e = true;
                    break;
                }
                has_other = true;
            }
            const set: Class = if (has_e) e else if (has_other) blk: {
                // The context: the first strong type before the opening
                // bracket (sos if none).
                var ctx = sos;
                var q: usize = pr[0];
                while (q > 0) {
                    q -= 1;
                    if (strongDir(t[seq[q]])) |d| {
                        ctx = d;
                        break;
                    }
                }
                break :blk ctx;
            } else continue;
            for ([_]u16{ pr[0], pr[1] }) |at| {
                t[seq[at]] = set;
                // Marks on a bracket follow it.
                var q: usize = at + 1;
                while (q < seq.len and p.classes[seq[q]] == .NSM) : (q += 1) t[seq[q]] = set;
            }
        }
    }

    /// The visual order of the line [a, b) of the paragraph: L1, L2, L3.
    /// `order[k]` gets the paragraph index of the k-th character from the
    /// left; `levels[i - a]` the level of character i on this line.
    pub fn lineOrder(p: *const Paragraph, a: usize, b: usize, levels: []u8, order: []u16) void {
        const n = b - a;
        p.lineLevels(a, b, levels[0..n]);
        reorder(levels[0..n], order[0..n]);
        // L3: a right-to-left run shows a base's combining marks before it;
        // the renderer draws marks after their base.
        var k: usize = 0;
        while (k < n) {
            if (levels[order[k]] & 1 == 0 or p.classes[a + order[k]] != .NSM) {
                k += 1;
                continue;
            }
            var j = k;
            while (j < n and levels[order[j]] & 1 == 1 and p.classes[a + order[j]] == .NSM) j += 1;
            if (j < n and levels[order[j]] & 1 == 1) {
                std.mem.reverse(u16, order[k .. j + 1]);
                k = j + 1;
            } else k = j;
        }
        for (order[0..n]) |*o| o.* += @intCast(a);
    }

    /// L1: the levels of the line [a, b), with separators and the
    /// whitespace before them or at the line's end at the paragraph level.
    pub fn lineLevels(p: *const Paragraph, a: usize, b: usize, out: []u8) void {
        @memcpy(out, p.levels[a..b]);
        var trailing = true;
        var i = b;
        while (i > a) {
            i -= 1;
            switch (p.classes[i]) {
                .S, .B => {
                    out[i - a] = p.level;
                    trailing = true;
                },
                .WS, .LRI, .RLI, .FSI, .PDI, .BN, .LRE, .LRO, .RLE, .RLO, .PDF => if (trailing) {
                    out[i - a] = p.level;
                },
                else => trailing = false,
            }
        }
    }
};

/// L2: reverse each run at the highest level and up, then the next lower,
/// down to the lowest odd level. `order[k]` = the index (into `levels`) of
/// the k-th character from the left.
pub fn reorder(levels: []const u8, order: []u16) void {
    const n = levels.len;
    var hi: u8 = 0;
    var lo: u8 = 255;
    for (levels, 0..) |lv, k| {
        order[k] = @intCast(k);
        hi = @max(hi, lv);
        lo = @min(lo, lv);
    }
    if (n == 0) return;
    var lv = hi;
    while (lv >= (lo | 1)) : (lv -= 1) {
        var k: usize = 0;
        while (k < n) {
            if (levels[order[k]] < lv) {
                k += 1;
                continue;
            }
            var j = k;
            while (j < n and levels[order[j]] >= lv) j += 1;
            std.mem.reverse(u16, order[k..j]);
            k = j;
        }
    }
}

fn neutral(c: Class) bool {
    return switch (c) {
        .B, .S, .WS, .ON, .LRI, .RLI, .FSI, .PDI => true,
        else => false,
    };
}

/// The direction a resolved type counts as for N0-N2 (numbers count as
/// right to left), or null for a neutral.
fn strongDir(c: Class) ?Class {
    return switch (c) {
        .L => .L,
        .R, .AL, .EN, .AN => .R,
        else => null,
    };
}

// ── Tests (host) ────────────────────────────────────────────────────────────

const testing = std.testing;

var test_para: Paragraph = .{};

/// The visual line of `in` (UTF-8), mirrored glyphs applied and direction
/// controls left out. With `stand_ins`, "A".."Z" stand for right-to-left
/// letters, as UAX #9's examples write them (NKo letters, class R, so real
/// Hebrew in the same test stays itself).
fn visualOf(in: []const u8, dir: Direction, out: []u8, stand_ins: bool) []const u8 {
    var cps: [256]u32 = undefined;
    var n: usize = 0;
    const view = std.unicode.Utf8View.init(in) catch unreachable;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| : (n += 1) cps[n] = if (stand_ins and cp >= 'A' and cp <= 'Z') 0x07CA + @as(u32, cp - 'A') else cp;
    test_para.resolve(cps[0..n], dir);
    var levels: [256]u8 = undefined;
    var order: [256]u16 = undefined;
    test_para.lineOrder(0, n, &levels, &order);
    var len: usize = 0;
    for (order[0..n]) |i| {
        var cp = cps[i];
        if (levels[i] & 1 == 1) cp = mirrorOf(cp);
        if (isControl(cp)) continue;
        if (stand_ins and cp >= 0x07CA and cp < 0x07CA + 26) cp = 'A' + (cp - 0x07CA);
        len += std.unicode.utf8Encode(@intCast(cp), out[len..]) catch unreachable;
    }
    return out[0..len];
}

fn visual(in: []const u8, dir: Direction, out: []u8) []const u8 {
    return visualOf(in, dir, out, false);
}

fn expectVisual(in: []const u8, want: []const u8) !void {
    var buf: [1024]u8 = undefined;
    try testing.expectEqualStrings(want, visualOf(in, .auto, &buf, false));
}

/// As expectVisual, with "A".."Z" as right-to-left letters.
fn expectExample(in: []const u8, want: []const u8) !void {
    var buf: [1024]u8 = undefined;
    try testing.expectEqualStrings(want, visualOf(in, .auto, &buf, true));
}

fn expectLevels(in: []const u8, want: []const u8) !void {
    var buf: [1024]u8 = undefined;
    _ = visualOf(in, .auto, &buf, true);
    var got: [256]u8 = undefined;
    for (0..test_para.n) |i| got[i] = '0' + test_para.levels[i];
    try testing.expectEqualStrings(want, got[0..test_para.n]);
}

test "classes: the generated table and its defaults" {
    try testing.expectEqual(Class.L, classOf('a'));
    try testing.expectEqual(Class.EN, classOf('7'));
    try testing.expectEqual(Class.ES, classOf('-'));
    try testing.expectEqual(Class.ET, classOf('$'));
    try testing.expectEqual(Class.CS, classOf(','));
    try testing.expectEqual(Class.WS, classOf(' '));
    try testing.expectEqual(Class.S, classOf('\t'));
    try testing.expectEqual(Class.B, classOf('\n'));
    try testing.expectEqual(Class.ON, classOf('('));
    try testing.expectEqual(Class.R, classOf(0x05E9)); // shin
    try testing.expectEqual(Class.R, classOf(0xFB2A)); // shin with dot
    try testing.expectEqual(Class.NSM, classOf(0x05BC)); // dagesh
    try testing.expectEqual(Class.AL, classOf(0x0628)); // beh
    try testing.expectEqual(Class.AN, classOf(0x0661)); // Arabic-Indic one
    try testing.expectEqual(Class.EN, classOf(0x06F1)); // extended one
    try testing.expectEqual(Class.ET, classOf(0x20AA)); // new shekel sign
    try testing.expectEqual(Class.ON, classOf(0x2014)); // em dash
    try testing.expectEqual(Class.BN, classOf(0x200D)); // ZWJ
    try testing.expectEqual(Class.R, classOf(0x200F)); // RLM
    try testing.expectEqual(Class.RLI, classOf(0x2067));
    try testing.expectEqual(Class.PDF, classOf(0x202C));
    try testing.expectEqual(Class.ON, classOf(0x1F600)); // an emoji
    // Outside the table: unassigned Hebrew block (R), a CJK letter (L).
    try testing.expectEqual(Class.R, classOf(0x05FF));
    try testing.expectEqual(Class.L, classOf(0x4E2D));
    try testing.expectEqual(Class.AL, classOf(0x1EE00));
    try testing.expectEqual(Class.L, classOf(0x20000));
    try testing.expectEqual(Class.BN, classOf(0xFFFF)); // a noncharacter
}

test "brackets and mirrors" {
    try testing.expectEqual(@as(u32, ')'), mirrorOf('('));
    try testing.expectEqual(@as(u32, '<'), mirrorOf('>'));
    try testing.expectEqual(@as(u32, 0xBB), mirrorOf(0xAB));
    try testing.expectEqual(@as(u32, 0x2265), mirrorOf(0x2264));
    try testing.expectEqual(@as(u32, 'a'), mirrorOf('a'));
    try testing.expect(bracketOf('[').?.open);
    try testing.expectEqual(@as(u32, 0x298D), bracketOf(0x2990).?.pair);
    try testing.expect(bracketOf('<') == null);
}

test "paragraph direction: the first strong character" {
    var buf: [256]u8 = undefined;
    _ = visual("שלום world", .auto, &buf);
    try testing.expect(test_para.rtl());
    _ = visual("123 hello שלום", .auto, &buf);
    try testing.expect(!test_para.rtl());
    _ = visual("(123) שלום", .auto, &buf);
    try testing.expect(test_para.rtl());
    _ = visual("!?", .auto, &buf);
    try testing.expect(!test_para.rtl());
    // An isolate is skipped: the first strong character outside it counts.
    _ = visual("\u{2068}abc\u{2069} שלום", .auto, &buf);
    try testing.expect(test_para.rtl());
    _ = visual("שלום", .ltr, &buf);
    try testing.expect(!test_para.rtl());
}

test "Hebrew with numbers" {
    try expectVisual("שלום 123", "123 םולש");
    try expectVisual("יש לי 3 תפוחים", "םיחופת 3 יל שי");
    // Separators and terminators join their number.
    try expectVisual("המחיר 1,234.50 ₪", "₪ 1,234.50 ריחמה");
    try expectVisual("טלפון: 03-1234567", "03-1234567 :ןופלט");
    try expectVisual("הנחה של 25%", "25% לש החנה");
    try expectVisual("תאריך 04/11/2026", "04/11/2026 ךיראת");
    // A number in left-to-right text stays put.
    try expectVisual("version 2.5 גרסה", "version 2.5 הסרג");
}

test "Hebrew with English" {
    try expectVisual("abc אבג def", "abc גבא def");
    try expectVisual("אבג abc דהו", "והד abc גבא");
    try expectVisual("אבג abc 123 def", "abc 123 def גבא");
    try expectExample("ABC def GHI", "IHG def CBA");
    try expectVisual("Firefox — ויקיפדיה", "Firefox — הידפיקיו");
    try expectVisual("ויקיפדיה, האנציקלופדיה החופשית — Mozilla Firefox", "Mozilla Firefox — תישפוחה הידפולקיצנאה ,הידפיקיו");
}

test "punctuation and brackets" {
    // UAX #9's N0 examples (capitals stand for right-to-left letters).
    try expectExample("AB(CD[&ef]!)gh", "gh(![ef&]DC)BA");
    try expectLevels("AB(CD[&ef]!)gh", "11111112211122");
    try expectExample("ABC book(s)", "book(s) CBA");
    // Brackets in right-to-left text are mirrored.
    try expectVisual("שלום (עולם)", "(םלוע) םולש");
    try expectVisual("אבג (abc) דהו", "והד (abc) גבא");
    try expectVisual("abc (אבג) def", "abc (גבא) def");
    // An unmatched bracket is just a neutral.
    try expectVisual("אבג (abc", "abc) גבא");
    try expectVisual("שלום!", "!םולש");
    try expectVisual("מה שלומך?", "?ךמולש המ");
    try expectVisual("שלום, עולם.", ".םלוע ,םולש");
    try expectVisual("\"ציטוט\" abc", "abc \"טוטיצ\"");
}

test "Arabic letters and numbers" {
    // European digits after Arabic letters become Arabic numbers (W2).
    try expectVisual("بجد 123", "123 دجب");
    try expectVisual("abc ١٢٣ def", "abc ١٢٣ def");
    try expectLevels("abc ١٢٣", "0000222");
    try expectVisual("أ ١,٢", "١,٢ أ");
}

test "explicit embeddings, overrides and isolates" {
    // RLO … PDF draws its text backwards.
    try expectVisual("a\u{202E}bcd\u{202C}e", "adcbe");
    // LRO keeps Hebrew left to right.
    try expectVisual("\u{202D}אבג\u{202C}", "אבג");
    // An isolate keeps its numbers from joining the outside text.
    try expectExample("ABC \u{2066}def 12\u{2069} GHI", "IHG def 12 CBA");
    try expectExample("abc \u{2067}ABC 12\u{2069} def", "abc 12 CBA def");
    // FSI takes the direction of what it holds.
    try expectExample("abc \u{2068}ABC def\u{2069} ghi", "abc def CBA ghi");
    // A closing RLM keeps the "!" with the right-to-left words before it.
    try expectExample("abc ABC!", "abc CBA!");
    try expectExample("abc ABC!\u{200F}", "abc !CBA");
    // Unmatched PDF and PDI change nothing.
    try expectVisual("ab\u{202C}c\u{2069}d", "abcd");
}

test "nonspacing marks stay after their base" {
    // shin + dagesh + qamats, then bet: marks follow their base (L3).
    var buf: [256]u8 = undefined;
    const v = visual("\u{05E9}\u{05BC}\u{05B8}\u{05D1}", .auto, &buf);
    try testing.expectEqualStrings("\u{05D1}\u{05E9}\u{05BC}\u{05B8}", v);
}

test "lines: trailing whitespace and per-line order" {
    // L1: "אבג abc def" broken after "abc ": that space sits between two
    // left-to-right words (level 2), but at the end of its line it goes to
    // the paragraph level: the line's visual end, the left.
    const one = [_]u32{ 0x5D0, 0x5D1, 0x5D2, ' ', 'a', 'b', 'c', ' ', 'd', 'e', 'f' };
    test_para.resolve(&one, .auto);
    try testing.expectEqual(@as(u8, 2), test_para.levels[7]);
    var levels: [32]u8 = undefined;
    var order: [32]u16 = undefined;
    test_para.lineOrder(0, 8, &levels, &order);
    try testing.expectEqualSlices(u16, &[_]u16{ 7, 4, 5, 6, 3, 2, 1, 0 }, order[0..8]);
    // A line of a longer paragraph reorders on its own: "אבג abc" is
    // line [4, 11) of "דהו אבג abc".
    const two = [_]u32{ 0x5D3, 0x5D4, 0x5D5, ' ', 0x5D0, 0x5D1, 0x5D2, ' ', 'a', 'b', 'c' };
    test_para.resolve(&two, .auto);
    test_para.lineOrder(4, 11, &levels, &order);
    const want = [_]u16{ 8, 9, 10, 7, 6, 5, 4 };
    try testing.expectEqualSlices(u16, &want, order[0..7]);
}

test "reorder: L2 over mixed levels" {
    var order: [8]u16 = undefined;
    reorder(&[_]u8{ 0, 0, 1, 1, 2, 2, 1, 0 }, &order);
    try testing.expectEqualSlices(u16, &[_]u16{ 0, 1, 6, 4, 5, 3, 2, 7 }, &order);
    reorder(&[_]u8{ 0, 2, 2, 0 }, order[0..4]);
    try testing.expectEqualSlices(u16, &[_]u16{ 0, 1, 2, 3 }, order[0..4]);
}

test "deep embeddings overflow without breaking" {
    var cps: [300]u32 = undefined;
    for (0..140) |i| cps[i] = 0x202B; // RLE x140 (past max_depth)
    cps[140] = 'a';
    for (141..281) |i| cps[i] = 0x202C;
    cps[281] = 0x5D0;
    test_para.resolve(cps[0..282], .ltr);
    try testing.expect(test_para.levels[140] <= MAX_DEPTH + 1);
    var levels: [300]u8 = undefined;
    var order: [300]u16 = undefined;
    test_para.lineOrder(0, 282, &levels, &order);
}
