//! Makes the language pack (table.sig) from its published sources:
//!   - misaki's us_gold.json and us_silver.json (Apache-2.0): pronunciations;
//!   - NLTK's averaged perceptron tagger, English, JSON (MIT): word classes;
//!   - PeterReid/graphemes_to_phonemes_en_us (Apache-2.0): spelling to sound
//!     for words no lexicon has;
//!   - extra_words.txt here: a few words newer than the lexicon.
//! Runs on the build machine; tools/kokoro_lang.sig feeds it files. Memory is
//! the caller's, and the same sources always give the same bytes.
const std = @import("std");
const phonemes = @import("phonemes.sig");
const table = @import("table.sig");

pub const Error = error{ BadSource, OutOfMemory };

pub const Sources = struct {
    gold: []const u8,
    silver: []const u8,
    tagger_weights: []const u8,
    tagger_words: []const u8,
    network: []const u8,
};

/// A lexicon value: a tier byte, then for `simple` the phonemes, and for
/// `varied` runs of [word class][length][phonemes].
pub const Tier = enum(u8) { silver, simple, varied };

/// Word classes a varied entry is keyed by, in the pack's numbering.
pub const VARIANTS = [_][]const u8{ "DEFAULT", "NOUN", "VERB", "ADJ", "ADV", "VBD", "VBN", "VBP", "DT", "None" };
/// Marks a variant the lexicon leaves out on purpose: the word is spelled.
pub const SPELLED = 0xff;

/// The tagger's classes, in the pack's numbering.
pub const CLASSES = [_][]const u8{ ".", "(", ")", ":", "''", "EX", "JJS", "WRB", "VBG", "VBP", "NN", "SYM", "VB", "UH", "NNPS", "NNP", "``", "$", "NNS", "JJR", "MD", "RP", "VBD", "DT", "POS", "RBR", ",", "VBZ", "PDT", "VBN", "WP$", "WDT", "WP", "PRP$", "CD", "IN", "#", "CC", "RB", "FW", "RBS", "PRP", "LS", "JJ", "TO" };
/// A tagger weight is two bytes: class in the low six bits, weight above, in
/// steps of 1 / WEIGHT_STEPS.
pub const WEIGHT_STEPS = 14.8;
/// Prefix of the tagger's list of words that have one class only.
pub const ONE_CLASS = "=";

const Entry = struct {
    key: []const u8,
    value: []const u8,

    fn before(_: void, a: Entry, b: Entry) bool {
        return std.mem.order(u8, a.key, b.key) == .lt;
    }
};

pub const Builder = struct {
    entries: []Entry,
    count: usize = 0,
    text: []u8,
    used: usize = 0,

    /// Room `build` needs for these sources.
    pub fn init(memory: []align(64) u8) Error!Builder {
        const count = 300_000;
        if (memory.len < count * @sizeOf(Entry)) return error.OutOfMemory;
        const entries: [*]Entry = @ptrCast(memory.ptr);
        return .{ .entries = entries[0..count], .text = memory[count * @sizeOf(Entry) ..] };
    }

    fn put(self: *Builder, byte: u8) Error!void {
        if (self.used == self.text.len) return error.OutOfMemory;
        self.text[self.used] = byte;
        self.used += 1;
    }
    fn add(self: *Builder, key: []const u8, value: []const u8) Error!void {
        if (self.count == self.entries.len) return error.OutOfMemory;
        if (key.len == 0 or key.len > table.MAX_KEY or value.len > 255) return error.BadSource;
        self.entries[self.count] = .{ .key = key, .value = value };
        self.count += 1;
    }

    /// Writes the pack into `out`, returns the part used.
    pub fn build(self: *Builder, sources: Sources, out: []u8) Error![]const u8 {
        if (out.len < table.HEADER) return error.OutOfMemory;
        @memcpy(out[0..table.MAGIC.len], table.MAGIC);
        var at: usize = table.HEADER;

        try self.lexicon(sources.gold, false);
        try self.lexicon(sources.silver, true);
        try self.extraWords();
        at += try self.finish(out, 0, at);

        self.count = 0;
        self.used = 0;
        try self.tagger(sources.tagger_weights, sources.tagger_words);
        at += try self.finish(out, 1, at);

        const start = std.mem.alignForward(usize, at, 8);
        const network = sources.network;
        if (start > out.len or out.len - start < network.len) return error.OutOfMemory;
        @memset(out[at..start], 0);
        @memcpy(out[start..][0..network.len], network);
        place(out, 2, start, network.len);
        return out[0 .. start + network.len];
    }

    fn place(out: []u8, part: usize, at: usize, size: usize) void {
        std.mem.writeInt(u32, out[table.MAGIC.len + part * 8 ..][0..4], @intCast(at), .little);
        std.mem.writeInt(u32, out[table.MAGIC.len + part * 8 + 4 ..][0..4], @intCast(size), .little);
    }

    fn lexicon(self: *Builder, json: []const u8, silver: bool) Error!void {
        var reader: Json = .{ .text = json };
        try reader.expect('{');
        while (true) {
            const key = try reader.string(self);
            try reader.expect(':');
            const start = self.used;
            if (reader.peek() == '"') {
                try self.put(@backingInt(if (silver) Tier.silver else .simple));
                try reader.sounds(self);
            } else {
                if (silver) return error.BadSource;
                try self.put(@backingInt(Tier.varied));
                try reader.expect('{');
                while (true) {
                    const name = try reader.string(self);
                    // The name itself is not kept.
                    self.used -= name.len;
                    const variant = for (VARIANTS, 0..) |v, i| {
                        if (std.mem.eql(u8, v, name)) break i;
                    } else return error.BadSource;
                    try reader.expect(':');
                    try self.put(@intCast(variant));
                    const length = self.used;
                    try self.put(SPELLED);
                    if (reader.peek() == '"') {
                        try reader.sounds(self);
                        self.text[length] = @intCast(self.used - length - 1);
                    } else try reader.literal("null");
                    if (!try reader.more('}')) break;
                }
            }
            try self.add(key, self.text[start..self.used]);
            if (!try reader.more('}')) break;
        }
    }

    fn extraWords(self: *Builder) Error!void {
        var lines = std.mem.tokenizeAny(u8, @embedFile("extra_words.txt"), "\r\n");
        while (lines.next()) |line| {
            const space = std.mem.findScalar(u8, line, ' ') orelse return error.BadSource;
            const start = self.used;
            try self.put(@backingInt(Tier.silver));
            const got = phonemes.parse(line[space + 1 ..], self.text[self.used..]) orelse return error.BadSource;
            self.used += got.len;
            try self.add(line[0..space], self.text[start..self.used]);
        }
    }

    fn tagger(self: *Builder, weights: []const u8, words: []const u8) Error!void {
        var reader: Json = .{ .text = weights };
        try reader.expect('{');
        while (true) {
            const key = try reader.string(self);
            try reader.expect(':');
            try reader.expect('{');
            const start = self.used;
            while (reader.peek() != '}') {
                const class = try self.classNumber(try reader.string(self));
                try reader.expect(':');
                const steps = @round(try reader.number() * WEIGHT_STEPS);
                if (@abs(steps) > 511) return error.BadSource;
                if (steps != 0) {
                    const signed: i10 = @intFromFloat(steps);
                    const both = (@as(u16, @as(u10, @bitCast(signed))) << 6) | class;
                    try self.put(@truncate(both));
                    try self.put(@intCast(both >> 8));
                }
                if (reader.peek() == ',') reader.at += 1;
            }
            reader.at += 1;
            if (self.used > start) try self.add(key, self.text[start..self.used]);
            if (!try reader.more('}')) break;
        }
        reader = .{ .text = words };
        try reader.expect('{');
        while (true) {
            const start = self.used;
            try self.put(ONE_CLASS[0]);
            _ = try reader.string(self);
            const key = self.text[start..self.used];
            try reader.expect(':');
            const class = try self.classNumber(try reader.string(self));
            const value = self.used;
            try self.put(class);
            try self.add(key, self.text[value..self.used]);
            if (!try reader.more('}')) break;
        }
    }

    fn classNumber(self: *Builder, name: []const u8) Error!u8 {
        self.used -= name.len;
        for (CLASSES, 0..) |class, i| if (std.mem.eql(u8, class, name)) return @intCast(i);
        return error.BadSource;
    }

    /// Sorts what was added and writes it as a table. The first of two equal
    /// keys wins: gold goes before silver, silver before the extra words.
    fn finish(self: *Builder, out: []u8, part: usize, start: usize) Error!usize {
        const all = self.entries[0..self.count];
        std.sort.block(Entry, all, {}, Entry.before);
        var kept: usize = 0;
        for (all) |entry| {
            if (kept > 0 and std.mem.eql(u8, all[kept - 1].key, entry.key)) continue;
            all[kept] = entry;
            kept += 1;
        }
        const blocks = (kept + table.BLOCK - 1) / table.BLOCK;
        const to = out[start..];
        var at = 8 + blocks * 4;
        if (at > to.len) return error.OutOfMemory;
        std.mem.writeInt(u32, to[0..4], @intCast(kept), .little);
        std.mem.writeInt(u32, to[4..8], @intCast(blocks), .little);
        for (all[0..kept], 0..) |entry, i| {
            const shared = if (i % table.BLOCK == 0) 0 else std.mem.findDiff(u8, all[i - 1].key, entry.key).?;
            if (i % table.BLOCK == 0) std.mem.writeInt(u32, to[8 + i / table.BLOCK * 4 ..][0..4], @intCast(at), .little);
            const rest = entry.key[shared..];
            if (to.len - at < 3 + rest.len + entry.value.len) return error.OutOfMemory;
            to[at] = @intCast(shared);
            to[at + 1] = @intCast(rest.len);
            @memcpy(to[at + 2 ..][0..rest.len], rest);
            at += 2 + rest.len;
            to[at] = @intCast(entry.value.len);
            @memcpy(to[at + 1 ..][0..entry.value.len], entry.value);
            at += 1 + entry.value.len;
        }
        place(out, part, start, at);
        return at;
    }
};

/// Just enough JSON for these files.
const Json = struct {
    text: []const u8,
    at: usize = 0,

    fn peek(self: *Json) u8 {
        while (self.at < self.text.len) : (self.at += 1) switch (self.text[self.at]) {
            ' ', '\t', '\r', '\n' => {},
            else => |c| return c,
        };
        return 0;
    }
    fn expect(self: *Json, c: u8) Error!void {
        if (self.peek() != c) return error.BadSource;
        self.at += 1;
    }
    /// True after a comma, false after `end`.
    fn more(self: *Json, end: u8) Error!bool {
        const c = self.peek();
        if (c != ',' and c != end) return error.BadSource;
        self.at += 1;
        return c == ',';
    }
    fn literal(self: *Json, word: []const u8) Error!void {
        _ = self.peek();
        if (!std.mem.startsWith(u8, self.text[self.at..], word)) return error.BadSource;
        self.at += word.len;
    }
    fn number(self: *Json) Error!f64 {
        _ = self.peek();
        const start = self.at;
        while (self.at < self.text.len) : (self.at += 1) switch (self.text[self.at]) {
            '0'...'9', '-', '+', '.', 'e', 'E' => {},
            else => break,
        };
        return std.fmt.parseFloat(f64, self.text[start..self.at]) catch error.BadSource;
    }
    /// A string, unescaped into the builder's text.
    fn string(self: *Json, builder: *Builder) Error![]const u8 {
        try self.expect('"');
        const start = builder.used;
        while (self.at < self.text.len) {
            const c = self.text[self.at];
            self.at += 1;
            if (c == '"') return builder.text[start..builder.used];
            if (c != '\\') {
                try builder.put(c);
                continue;
            }
            if (self.at == self.text.len) break;
            const escape = self.text[self.at];
            self.at += 1;
            switch (escape) {
                '"', '\\', '/' => try builder.put(escape),
                'u' => {
                    if (self.text.len - self.at < 4) break;
                    const code = std.fmt.parseInt(u16, self.text[self.at..][0..4], 16) catch break;
                    self.at += 4;
                    var utf8: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(code, &utf8) catch break;
                    for (utf8[0..n]) |b| try builder.put(b);
                },
                else => break,
            }
        }
        return error.BadSource;
    }
    /// A string of phonemes, stored as token numbers.
    fn sounds(self: *Json, builder: *Builder) Error!void {
        const text = try self.string(builder);
        // Tokens take fewer bytes than UTF-8, so in place.
        const got = phonemes.parse(text, builder.text[builder.used - text.len ..]) orelse return error.BadSource;
        builder.used = builder.used - text.len + got.len;
    }
};
