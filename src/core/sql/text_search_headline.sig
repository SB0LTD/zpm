//! ts_headline (Layer 0, text search): the default parser's headline
//! support after PostgreSQL's ts_parse.c (hlparsetext, hlfinditem,
//! generateHeadline), wparser_def.c (prsd_headline, hlCover,
//! mark_hl_words, mark_hl_fragments, get_next_fragment, mark_fragment),
//! tsvector_op.c (TS_execute_locations) and tsearchcmds.c
//! (deserialize_deflist for the options text). Words live in a fixed
//! array; the text is never copied.
const std = @import("std");
const types = @import("types.sig");
const messages = @import("messages.sig");
const text_search = @import("text_search.sig");
const strings = @import("functions_string.sig");
const Error = types.Error;

/// MAXSTRLEN: longer tokens are skipped (IGNORE_LONGLEXEME).
const max_token: usize = 2047;
/// LIMITPOS.
const max_position: u16 = 16383;

// Default parser token types (wparser_def.c).
const url_t: u8 = 5;
const scientific: u8 = 7;
const version_number: u8 = 8;
const space: u8 = 12;
const tag_t: u8 = 13;
const protocol: u8 = 14;
const numhword: u8 = 15;
const asciihword: u8 = 16;
const hword: u8 = 17;
const decimal_t: u8 = 20;
const signed_int: u8 = 21;
const unsigned_int: u8 = 22;
const xml_entity: u8 = 23;

fn idIgnore(x: u8) bool {
    return x == tag_t or x == protocol or x == space or x == xml_entity;
}
fn idReplace(x: u8) bool {
    return x == tag_t;
}
fn idSkip(x: u8) bool {
    return x == url_t or x == numhword or x == asciihword or x == hword;
}
fn nonWord(x: u8) bool {
    return x == space or idReplace(x) or idSkip(x);
}
fn noEnd(x: u8) bool {
    return nonWord(x) or x == scientific or x == version_number or x == decimal_t or x == signed_int or x == unsigned_int or idIgnore(x);
}

/// prsd_headline's options.
pub const Options = struct {
    min_words: i32 = 15,
    max_words: i32 = 35,
    short_word: i32 = 3,
    max_fragments: i32 = 0,
    highlight_all: bool = false,
    start_sel: []const u8 = "<b>",
    stop_sel: []const u8 = "</b>",
    frag_delim: []const u8 = " ... ",
};

fn fail(report: ?*messages.Report, err: Error, comptime format: []const u8, args: anytype) Error {
    if (report) |r| _ = r.begin(err).message(format, args);
    return err;
}

/// pg_strtoint32.
fn int32(text: []const u8, report: ?*messages.Report) Error!i32 {
    const trimmed = std.mem.trim(u8, text, " \t\n\r\x0b\x0c");
    var at: usize = 0;
    var negative = false;
    if (at < trimmed.len and (trimmed[at] == '+' or trimmed[at] == '-')) {
        negative = trimmed[at] == '-';
        at += 1;
    }
    if (at == trimmed.len) return fail(report, error.InvalidTextRepresentation, "invalid input syntax for type integer: \"{s}\"", .{text});
    var value: i64 = 0;
    while (at < trimmed.len) : (at += 1) {
        const c = trimmed[at];
        if (c == '_' and at + 1 < trimmed.len and at > 0 and std.ascii.isDigit(trimmed[at - 1]) and std.ascii.isDigit(trimmed[at + 1])) continue;
        if (!std.ascii.isDigit(c)) return fail(report, error.InvalidTextRepresentation, "invalid input syntax for type integer: \"{s}\"", .{text});
        value = value * 10 + (c - '0');
        if (value > 2147483648) return fail(report, error.NumericValueOutOfRange, "value \"{s}\" is out of range for type {s}", .{ text, "integer" });
    }
    if (negative) value = -value;
    if (value > 2147483647) return fail(report, error.NumericValueOutOfRange, "value \"{s}\" is out of range for type {s}", .{ text, "integer" });
    return @intCast(value);
}

fn isSpace(c: u8) bool {
    return c == ' ' or (c >= 9 and c <= 13);
}

/// deserialize_deflist + prsd_headline's option reading. Unquoted
/// values are kept as written; `storage` holds the unquoted strings.
pub fn parseOptions(input: []const u8, storage: []u8, report: ?*messages.Report) Error!Options {
    const State = enum { wait_key, in_key, in_qkey, wait_eq, wait_value, in_sq_value, in_dq_value, in_w_value };
    var options: Options = .{};
    var state: State = .wait_key;
    var len: usize = 0;
    var key_start: usize = 0;
    var key_end: usize = 0;
    var value_start: usize = 0;
    var at: usize = 0;
    while (at < input.len) : (at += 1) {
        const c = input[at];
        switch (state) {
            .wait_key => {
                if (isSpace(c) or c == ',') continue;
                key_start = len;
                if (c == '"') {
                    state = .in_qkey;
                } else {
                    if (len < storage.len) storage[len] = c;
                    len += 1;
                    state = .in_key;
                }
            },
            .in_key => {
                if (isSpace(c)) {
                    key_end = len;
                    state = .wait_eq;
                } else if (c == '=') {
                    key_end = len;
                    state = .wait_value;
                } else {
                    if (len < storage.len) storage[len] = c;
                    len += 1;
                }
            },
            .in_qkey => {
                if (c == '"') {
                    if (at + 1 < input.len and input[at + 1] == '"') {
                        if (len < storage.len) storage[len] = c;
                        len += 1;
                        at += 1;
                    } else {
                        key_end = len;
                        state = .wait_eq;
                    }
                } else {
                    if (len < storage.len) storage[len] = c;
                    len += 1;
                }
            },
            .wait_eq => {
                if (c == '=') {
                    state = .wait_value;
                } else if (!isSpace(c)) return fail(report, error.Syntax, "invalid parameter list format: \"{s}\"", .{input});
            },
            .wait_value => {
                if (c == '\'') {
                    value_start = len;
                    state = .in_sq_value;
                } else if (c == 'E' and at + 1 < input.len and input[at + 1] == '\'') {
                    at += 1;
                    value_start = len;
                    state = .in_sq_value;
                } else if (c == '"') {
                    value_start = len;
                    state = .in_dq_value;
                } else if (!isSpace(c)) {
                    value_start = len;
                    if (len < storage.len) storage[len] = c;
                    len += 1;
                    state = .in_w_value;
                }
            },
            .in_sq_value => {
                if (c == '\'') {
                    if (at + 1 < input.len and input[at + 1] == '\'') {
                        if (len < storage.len) storage[len] = c;
                        len += 1;
                        at += 1;
                    } else {
                        try apply(&options, storage, key_start, key_end, value_start, len, report);
                        state = .wait_key;
                    }
                } else if (c == '\\') {
                    if (len < storage.len) storage[len] = c;
                    len += 1;
                    if (at + 1 < input.len and input[at + 1] == '\\') at += 1;
                } else {
                    if (len < storage.len) storage[len] = c;
                    len += 1;
                }
            },
            .in_dq_value => {
                if (c == '"') {
                    if (at + 1 < input.len and input[at + 1] == '"') {
                        if (len < storage.len) storage[len] = c;
                        len += 1;
                        at += 1;
                    } else {
                        try apply(&options, storage, key_start, key_end, value_start, len, report);
                        state = .wait_key;
                    }
                } else {
                    if (len < storage.len) storage[len] = c;
                    len += 1;
                }
            },
            .in_w_value => {
                if (c == ',' or isSpace(c)) {
                    try apply(&options, storage, key_start, key_end, value_start, len, report);
                    state = .wait_key;
                } else {
                    if (len < storage.len) storage[len] = c;
                    len += 1;
                }
            },
        }
    }
    if (state == .in_w_value) {
        try apply(&options, storage, key_start, key_end, value_start, len, report);
    } else if (state != .wait_key) return fail(report, error.Syntax, "invalid parameter list format: \"{s}\"", .{input});
    if (!options.highlight_all) {
        if (options.min_words >= options.max_words) return fail(report, error.InvalidParameterValue, "{s} must be less than {s}", .{ "MinWords", "MaxWords" });
        if (options.min_words <= 0) return fail(report, error.InvalidParameterValue, "{s} must be positive", .{"MinWords"});
        if (options.short_word < 0) return fail(report, error.InvalidParameterValue, "{s} must be >= 0", .{"ShortWord"});
        if (options.max_fragments < 0) return fail(report, error.InvalidParameterValue, "{s} must be >= 0", .{"MaxFragments"});
    }
    return options;
}

/// One option, applied as it is read; its strings stay in the storage.
fn apply(options: *Options, storage: []u8, key_start: usize, key_end: usize, value_start: usize, value_end: usize, report: ?*messages.Report) Error!void {
    // StartSel, StopSel and FragmentDelimiter lengths are int16.
    if (value_end - value_start > 32767) {
        const names = [_][]const u8{ "StartSel", "StopSel", "FragmentDelimiter" };
        if (key_end <= storage.len) for (names) |name| if (std.ascii.eqlIgnoreCase(storage[key_start..key_end], name))
            return fail(report, error.InvalidParameterValue, "value for \"{s}\" is too long", .{name});
    }
    if (value_end > storage.len) return error.TextCapacity;
    const key = storage[key_start..key_end];
    const value = storage[value_start..value_end];
    if (std.ascii.eqlIgnoreCase(key, "MaxWords")) {
        options.max_words = try int32(value, report);
    } else if (std.ascii.eqlIgnoreCase(key, "MinWords")) {
        options.min_words = try int32(value, report);
    } else if (std.ascii.eqlIgnoreCase(key, "ShortWord")) {
        options.short_word = try int32(value, report);
    } else if (std.ascii.eqlIgnoreCase(key, "MaxFragments")) {
        options.max_fragments = try int32(value, report);
    } else if (std.ascii.eqlIgnoreCase(key, "StartSel")) {
        options.start_sel = value;
    } else if (std.ascii.eqlIgnoreCase(key, "StopSel")) {
        options.stop_sel = value;
    } else if (std.ascii.eqlIgnoreCase(key, "FragmentDelimiter")) {
        options.frag_delim = value;
    } else if (std.ascii.eqlIgnoreCase(key, "HighlightAll")) {
        const yes = [_][]const u8{ "1", "on", "true", "t", "y", "yes" };
        options.highlight_all = false;
        for (yes) |word| if (std.ascii.eqlIgnoreCase(value, word)) {
            options.highlight_all = true;
        };
    } else return fail(report, error.InvalidParameterValue, "unrecognized headline parameter: \"{s}\"", .{key});
}

pub fn Headline(comptime TS: type) type {
    return struct {
        pub const max_words = 4096;
        const max_locations = 64;
        const max_covers = 512;
        const Word = TS.HlWord;
        const Phrase = TS.Phrase;
        const no_item = TS.no_item;
        const Locations = struct { items: [max_locations]Phrase = undefined, count: usize = 0 };
        const no_vector: TS.Vector = .{};

        /// HeadlineParsedText over one text.
        pub const Parsed = struct {
            text: []const u8 = "",
            words: [max_words]Word = undefined,
            count: usize = 0,

            fn add(self: *Parsed, word: Word) Error!*Word {
                if (self.count == max_words) return error.ProgramLimitExceeded;
                self.words[self.count] = word;
                self.count += 1;
                return &self.words[self.count - 1];
            }

            fn bytes(self: *const Parsed, i: usize) []const u8 {
                const word = self.words[i];
                return self.text[word.start..][0..word.len];
            }

            fn interesting(self: *const Parsed, i: usize) bool {
                return self.words[i].item != no_item and !self.words[i].repeated;
            }

            fn badEnd(self: *const Parsed, i: usize, short_word: i32) bool {
                const word = self.words[i];
                return (noEnd(word.kind) or @as(i64, word.len) <= short_word) and !self.interesting(i);
            }

            fn wordCounts(self: *const Parsed, i: usize) bool {
                return !nonWord(self.words[i].kind);
            }
        };

        /// hlparsetext: every token becomes a word; indexed ones take the
        /// next lexeme position (stop words too) and point at each query
        /// operand their lexeme matches (a copy marked repeated per extra
        /// operand).
        pub fn parse(prs: *Parsed, text: []const u8, query: *const TS.Query, config: text_search.Config, control: ?*types.ExecutionControl) Error!void {
            prs.text = text;
            prs.count = 0;
            var parser = text_search.Parser.init(text);
            var position: usize = 0;
            var buffer: TS.WordBuffer = undefined;
            var stemmed: TS.StemBuffer = undefined;
            while (try parser.next()) |token| {
                if (control) |active| try active.checkpoint();
                if (token.bytes.len >= max_token) continue;
                const start = @intFromPtr(token.bytes.ptr) - @intFromPtr(text.ptr);
                const word = try prs.add(.{ .start = @intCast(start), .len = @intCast(token.bytes.len), .kind = token.kind });
                const dictionary = text_search.configDictionary(config, token.kind) orelse continue;
                position += 1;
                const lexeme = (try TS.lexizeWord(dictionary, token.bytes, &buffer, &stemmed)) orelse continue;
                const index = prs.count - 1;
                _ = word;
                prs.words[index].pos = @intCast(@min(position, max_position));
                for (query.nodes[0..query.count], 0..) |n, id| {
                    if (n.kind != .operand) continue;
                    const operand = query.bytes[n.start..][0..n.len];
                    const hit = if (n.prefix)
                        lexeme.len >= operand.len and std.mem.eql(u8, lexeme[0..operand.len], operand)
                    else
                        std.mem.eql(u8, lexeme, operand);
                    if (!hit) continue;
                    if (prs.words[index].item != no_item) {
                        var copy = prs.words[index];
                        copy.item = @intCast(id);
                        copy.repeated = true;
                        _ = try prs.add(copy);
                    } else prs.words[index].item = @intCast(id);
                }
            }
        }

        fn matcher(query: *const TS.Query, words: []const Word, control: ?*types.ExecutionControl) TS.Matcher {
            return .{ .vector = &no_vector, .query = query, .control = control, .words = words };
        }

        fn append(list: *Locations, item: Phrase) Error!void {
            if (list.count == max_locations) return error.ProgramLimitExceeded;
            list.items[list.count] = item;
            list.count += 1;
        }

        /// TS_execute_locations_recurse.
        fn locate(m: *TS.Matcher, id: u16, out: *Locations, depth: usize) Error!bool {
            if (depth > 1000) return error.StatementTooComplex;
            if (m.control) |active| try active.checkpoint();
            out.count = 0;
            const n = m.query.nodes[id];
            switch (n.kind) {
                .void => return false,
                .operand => {
                    var data: Phrase = .{};
                    if (try m.phrase(id, &data, 0) == .yes) {
                        try append(out, data);
                        return true;
                    }
                    return false;
                },
                .not => {
                    var ignored: Locations = .{};
                    return !try locate(m, n.right, &ignored, depth + 1);
                },
                .@"and" => {
                    var right: Locations = .{};
                    if (!try locate(m, n.left, out, depth + 1)) {
                        out.count = 0;
                        return false;
                    }
                    if (!try locate(m, n.right, &right, depth + 1)) {
                        out.count = 0;
                        return false;
                    }
                    for (right.items[0..right.count]) |item| try append(out, item);
                    return true;
                },
                .@"or" => {
                    var left: Locations = .{};
                    var right: Locations = .{};
                    const lmatch = try locate(m, n.left, &left, depth + 1);
                    if (!lmatch) left.count = 0;
                    const rmatch = try locate(m, n.right, &right, depth + 1);
                    if (!rmatch) right.count = 0;
                    if (!lmatch and !rmatch) return false;
                    if (left.count == 0) {
                        out.* = right;
                    } else if (right.count == 0) {
                        out.* = left;
                    } else {
                        for (left.items[0..left.count]) |l| for (right.items[0..right.count]) |r| {
                            var data: Phrase = .{};
                            _ = try m.output(&data, l, r, TS.Matcher.both | TS.Matcher.left_only | TS.Matcher.right_only, 0, 0);
                            data.width = @max(l.width, r.width);
                            try append(out, data);
                        };
                    }
                    return true;
                },
                .phrase => {
                    var data: Phrase = .{};
                    if (try m.phrase(id, &data, 0) == .yes) {
                        if (!data.negate) try append(out, data);
                        return true;
                    }
                    return false;
                },
            }
        }

        const Cover = struct { p: i32, q: i32 };

        /// hlCover: the next minimal word range from lexeme position
        /// `next.*` on that satisfies the query.
        fn cover(prs: *const Parsed, query: *const TS.Query, m: *const TS.Matcher, locations: *const Locations, next: *i32, control: ?*types.ExecutionControl) Error!?Cover {
            const root = query.root orelse return null;
            var pos = next.*;
            while (true) {
                if (control) |active| try active.checkpoint();
                var pose: i32 = -1;
                for (locations.items[0..locations.count]) |data| {
                    var first: i32 = -1;
                    for (m.arena[data.start..][0..data.count]) |endp| {
                        if (endp >= pos) {
                            first = endp;
                            break;
                        }
                    }
                    if (first < 0) return null;
                    if (first > pose) pose = first;
                }
                if (pose < 0) return null;
                var posb: i32 = std.math.maxInt(i32) - 1;
                for (locations.items[0..locations.count]) |data| {
                    var last: i32 = -1;
                    var i = data.count;
                    while (i > 0) {
                        i -= 1;
                        const startp = @as(i32, m.arena[data.start + i]) - @as(i32, @intCast(data.width));
                        if (startp <= pose) {
                            last = startp;
                            break;
                        }
                    }
                    if (last < posb) posb = last;
                }
                posb = @max(posb, pos);
                if (posb <= pose) {
                    var idxb: i32 = -1;
                    var idxe: i32 = -1;
                    for (prs.words[0..prs.count], 0..) |word, i| {
                        if (word.item == no_item) continue;
                        if (idxb < 0 and word.pos >= posb) idxb = @intCast(i);
                        if (word.pos <= pose) idxe = @intCast(i) else break;
                    }
                    if (idxb >= 0 and idxe >= idxb) {
                        var check = matcher(query, prs.words[@intCast(idxb)..@intCast(idxe + 1)], control);
                        if (try check.execute(root, 0) != .no) {
                            next.* = posb + 1;
                            return .{ .p = idxb, .q = idxe };
                        }
                    }
                }
                pos = posb + 1;
            }
        }

        /// mark_fragment.
        fn markFragment(prs: *Parsed, highlight_all: bool, startpos: i32, endpos: i32) void {
            var i = startpos;
            while (i <= endpos) : (i += 1) {
                const word = &prs.words[@intCast(i)];
                if (word.item != no_item) word.selected = true;
                if (!highlight_all) {
                    if (idReplace(word.kind)) {
                        word.replace = true;
                    } else if (idSkip(word.kind)) word.skip = true;
                } else if (idSkip(word.kind)) word.skip = true;
                word.in = !word.repeated;
            }
        }

        const Fragment = struct { startpos: i32, endpos: i32, poslen: i32, curlen: i32, chosen: bool = false, excluded: bool = false };

        /// get_next_fragment.
        fn nextFragment(prs: *const Parsed, startpos: *i32, endpos: *i32, curlen: *i32, poslen: *i32, max_words_option: i32) void {
            var i = startpos.*;
            while (i <= endpos.*) : (i += 1) {
                startpos.* = i;
                if (prs.interesting(@intCast(i))) break;
            }
            curlen.* = 0;
            poslen.* = 0;
            i = startpos.*;
            while (i <= endpos.* and curlen.* < max_words_option) : (i += 1) {
                if (prs.wordCounts(@intCast(i))) curlen.* += 1;
                if (prs.interesting(@intCast(i))) poslen.* += 1;
            }
            if (endpos.* > i) {
                endpos.* = i;
                i = endpos.*;
                while (i >= startpos.*) : (i -= 1) {
                    endpos.* = i;
                    if (prs.interesting(@intCast(i))) break;
                    if (prs.wordCounts(@intCast(i))) curlen.* -= 1;
                }
            }
        }

        /// mark_hl_fragments (MaxFragments > 0).
        fn markFragments(prs: *Parsed, query: *const TS.Query, m: *const TS.Matcher, locations: *const Locations, o: Options, control: ?*types.ExecutionControl) Error!void {
            var covers: [max_covers]Fragment = undefined;
            var numcovers: usize = 0;
            var nextpos: i32 = 0;
            var curlen: i32 = 0;
            var poslen: i32 = 0;
            while (try cover(prs, query, m, locations, &nextpos, control)) |found| {
                var startpos = found.p;
                var endpos = found.q;
                while (startpos <= endpos) {
                    nextFragment(prs, &startpos, &endpos, &curlen, &poslen, o.max_words);
                    if (numcovers == max_covers) return error.ProgramLimitExceeded;
                    covers[numcovers] = .{ .startpos = startpos, .endpos = endpos, .curlen = curlen, .poslen = poslen };
                    numcovers += 1;
                    startpos = endpos + 1;
                    endpos = found.q;
                }
            }
            const count: i32 = @intCast(prs.count);
            var num_f: usize = 0;
            var f: i32 = 0;
            while (f < o.max_fragments) : (f += 1) {
                var maxitems: i32 = 0;
                var minwords: i32 = std.math.maxInt(i32);
                var chosen: ?usize = null;
                for (covers[0..numcovers], 0..) |c, i| {
                    if (!c.chosen and !c.excluded and (maxitems < c.poslen or (maxitems == c.poslen and minwords > c.curlen))) {
                        maxitems = c.poslen;
                        minwords = c.curlen;
                        chosen = i;
                    }
                }
                const index = chosen orelse break;
                covers[index].chosen = true;
                var startpos = covers[index].startpos;
                var endpos = covers[index].endpos;
                curlen = covers[index].curlen;
                if (curlen < o.max_words) {
                    const maxstretch = @divTrunc(o.max_words - curlen, 2);
                    var stretch: i32 = 0;
                    var posmarker = startpos;
                    var i = startpos - 1;
                    while (i >= 0 and stretch < maxstretch and !prs.words[@intCast(i)].in) : (i -= 1) {
                        if (prs.wordCounts(@intCast(i))) {
                            curlen += 1;
                            stretch += 1;
                        }
                        posmarker = i;
                    }
                    i = posmarker;
                    while (i < startpos and prs.badEnd(@intCast(i), o.short_word)) : (i += 1) {
                        if (prs.wordCounts(@intCast(i))) curlen -= 1;
                    }
                    startpos = i;
                    posmarker = endpos;
                    i = endpos + 1;
                    while (i < count and curlen < o.max_words and !prs.words[@intCast(i)].in) : (i += 1) {
                        if (prs.wordCounts(@intCast(i))) curlen += 1;
                        posmarker = i;
                    }
                    i = posmarker;
                    while (i > endpos and prs.badEnd(@intCast(i), o.short_word)) : (i -= 1) {
                        if (prs.wordCounts(@intCast(i))) curlen -= 1;
                    }
                    endpos = i;
                }
                covers[index].startpos = startpos;
                covers[index].endpos = endpos;
                covers[index].curlen = curlen;
                markFragment(prs, o.highlight_all, startpos, endpos);
                num_f += 1;
                for (covers[0..numcovers], 0..) |*c, i| {
                    if (i != index and ((c.startpos >= startpos and c.startpos <= endpos) or
                        (c.endpos >= startpos and c.endpos <= endpos) or
                        (c.startpos < startpos and c.endpos > endpos))) c.excluded = true;
                }
            }
            if (num_f == 0) {
                curlen = 0;
                var endpos: i32 = -1;
                var i: i32 = 0;
                while (i < count and curlen < o.min_words) : (i += 1) {
                    if (prs.wordCounts(@intCast(i))) curlen += 1;
                    endpos = i;
                }
                markFragment(prs, o.highlight_all, 0, endpos);
            }
        }

        /// mark_hl_words (MaxFragments = 0).
        fn markWords(prs: *Parsed, query: *const TS.Query, m: *const TS.Matcher, locations: *const Locations, o: Options, control: ?*types.ExecutionControl) Error!void {
            var bestb: i32 = -1;
            var beste: i32 = -1;
            var bestlen: i32 = -1;
            var bestcover = false;
            const count: i32 = @intCast(prs.count);
            if (!o.highlight_all) {
                var nextpos: i32 = 0;
                while (try cover(prs, query, m, locations, &nextpos, control)) |found| {
                    const p = found.p;
                    const q = found.q;
                    var curlen: i32 = 0;
                    var poslen: i32 = 0;
                    var posb = p;
                    var pose = p;
                    var i = p;
                    while (i <= q and curlen < o.max_words) : (i += 1) {
                        if (prs.wordCounts(@intCast(i))) curlen += 1;
                        if (prs.interesting(@intCast(i))) poslen += 1;
                        pose = i;
                    }
                    if (curlen < o.max_words) {
                        i -= 1;
                        while (i < count and curlen < o.max_words) : (i += 1) {
                            if (i > q) {
                                if (prs.wordCounts(@intCast(i))) curlen += 1;
                                if (prs.interesting(@intCast(i))) poslen += 1;
                            }
                            pose = i;
                            if (prs.badEnd(@intCast(i), o.short_word)) continue;
                            if (curlen >= o.min_words) break;
                        }
                        if (curlen < o.min_words) {
                            i = p - 1;
                            while (i >= 0) : (i -= 1) {
                                if (prs.wordCounts(@intCast(i))) curlen += 1;
                                if (prs.interesting(@intCast(i))) poslen += 1;
                                if (curlen >= o.max_words) break;
                                if (prs.badEnd(@intCast(i), o.short_word)) continue;
                                if (curlen >= o.min_words) break;
                            }
                            posb = if (i >= 0) i else 0;
                        }
                    } else {
                        if (i > q) i = q;
                        while (curlen > o.min_words) : (i -= 1) {
                            if (!prs.badEnd(@intCast(i), o.short_word)) break;
                            if (prs.wordCounts(@intCast(i))) curlen -= 1;
                            if (prs.interesting(@intCast(i))) poslen -= 1;
                            pose = i - 1;
                        }
                    }
                    const poscover = posb <= p and pose >= q;
                    const pose_bad = prs.badEnd(@intCast(pose), o.short_word);
                    const beste_bad = beste >= 0 and prs.badEnd(@intCast(beste), o.short_word);
                    if ((poscover and !bestcover) or
                        (poscover == bestcover and poslen > bestlen) or
                        (poscover == bestcover and poslen == bestlen and !pose_bad and beste_bad))
                    {
                        bestb = posb;
                        beste = pose;
                        bestlen = poslen;
                        bestcover = poscover;
                    }
                }
                if (bestlen < 0) {
                    var curlen: i32 = 0;
                    var pose: i32 = -1;
                    var i: i32 = 0;
                    while (i < count and curlen < o.min_words) : (i += 1) {
                        if (prs.wordCounts(@intCast(i))) curlen += 1;
                        pose = i;
                    }
                    bestb = 0;
                    beste = pose;
                }
            } else {
                bestb = 0;
                beste = count - 1;
            }
            markFragment(prs, o.highlight_all, bestb, beste);
        }

        /// prsd_headline's selection over a parsed text.
        pub fn select(prs: *Parsed, query: *const TS.Query, o: Options, control: ?*types.ExecutionControl) Error!void {
            var m = matcher(query, prs.words[0..prs.count], control);
            var locations: Locations = .{};
            if (query.root) |root| {
                if (!try locate(&m, root, &locations, 0)) locations.count = 0;
            }
            if (o.max_fragments == 0) try markWords(prs, query, &m, &locations, o, control) else try markFragments(prs, query, &m, &locations, o, control);
        }

        /// generateHeadline.
        pub fn generate(prs: *const Parsed, o: Options, out: *strings.Out) Error!void {
            var infrag = false;
            var fragments: usize = 0;
            for (prs.words[0..prs.count], 0..) |word, i| {
                if (word.in and !word.repeated) {
                    if (!infrag) {
                        infrag = true;
                        fragments += 1;
                        if (fragments > 1) try out.append(o.frag_delim);
                    }
                    if (word.replace) {
                        try out.byte(' ');
                    } else if (!word.skip) {
                        if (word.selected) try out.append(o.start_sel);
                        try out.append(prs.bytes(i));
                        if (word.selected) try out.append(o.stop_sel);
                    }
                } else if (!word.repeated) infrag = false;
            }
        }

        /// The state headline_json_value shares across a document's
        /// strings: one parsed-words array, the options, and scratch for
        /// a string's de-escaped bytes and its headline.
        pub const Run = struct {
            prs: *Parsed,
            query: *const TS.Query,
            config: text_search.Config,
            options: Options,
            control: ?*types.ExecutionControl,
            unescaped: []u8,
            scratch: []u8,

            fn string(self: *Run, value: []const u8) Error![]const u8 {
                var out: strings.Out = .{ .bytes = self.scratch };
                try headline(self.prs, value, self.query, self.config, self.options, &out, self.control);
                return out.slice();
            }
        };

        /// ts_headline(json): transform_json_string_values, every string
        /// value (not key) replaced by its headline; the document comes
        /// out without whitespace.
        pub fn jsonText(run: *Run, text: []const u8, out: *strings.Out) Error!void {
            var at: usize = 0;
            while (at < text.len) {
                if (run.control) |active| try active.checkpoint();
                const c = text[at];
                switch (c) {
                    ' ', '\t', '\n', '\r' => at += 1,
                    '{', '}', '[', ']', ',', ':' => {
                        try out.byte(c);
                        at += 1;
                    },
                    '"' => {
                        var used: usize = 0;
                        at = try unescape(text, at, run.unescaped, &used);
                        var probe = at;
                        while (probe < text.len and (text[probe] == ' ' or text[probe] == '\t' or text[probe] == '\n' or text[probe] == '\r')) probe += 1;
                        const value = run.unescaped[0..used];
                        if (probe < text.len and text[probe] == ':') {
                            try escaped(out, value);
                        } else try escaped(out, try run.string(value));
                    },
                    else => {
                        var end = at;
                        while (end < text.len and std.mem.indexOfScalar(u8, " \t\n\r{}[],:\"", text[end]) == null) end += 1;
                        end = @max(end, at + 1);
                        try out.append(text[at..end]);
                        at = end;
                    },
                }
            }
        }

        /// ts_headline(jsonb): transform_jsonb_string_values over the
        /// encoded document `bytes` at `at`, written to `out` (a J.Buffer).
        pub fn jsonb(comptime J: type, run: *Run, bytes: []const u8, at: usize, out: *J.Buffer) Error!void {
            if (run.control) |active| try active.checkpoint();
            const json = @import("jsonb.sig");
            const tag: json.Tag = @enumFromInt(bytes[at]);
            switch (tag) {
                .string => try J.writeString(out, try run.string(json.stringAt(bytes, at))),
                .array, .object => {
                    const header = try J.beginContainer(out, tag == .object);
                    var written: usize = 0;
                    var members = json.Members.init(bytes, at);
                    while (members.next()) |member| {
                        if (tag == .object) try J.writeKey(out, member.key);
                        try jsonb(J, run, bytes, member.value, out);
                        written += 1;
                    }
                    try J.endContainer(out, header, written);
                },
                else => try out.append(bytes[at..][0..json.sizeAt(bytes, at)]),
            }
        }

        /// One text's headline: hlparsetext, prsd_headline, generateHeadline.
        pub fn headline(prs: *Parsed, text: []const u8, query: *const TS.Query, config: text_search.Config, o: Options, out: *strings.Out, control: ?*types.ExecutionControl) Error!void {
            try parse(prs, text, query, config, control);
            try select(prs, query, o, control);
            try generate(prs, o, out);
        }
    };
}

fn escaped(out: *strings.Out, value: []const u8) Error!void {
    try out.byte('"');
    for (value) |c| {
        switch (c) {
            '\x08' => try out.append("\\b"),
            '\x0c' => try out.append("\\f"),
            '\n' => try out.append("\\n"),
            '\r' => try out.append("\\r"),
            '\t' => try out.append("\\t"),
            '"' => try out.append("\\\""),
            '\\' => try out.append("\\\\"),
            else => if (c < 0x20) {
                const hex = "0123456789abcdef";
                try out.append(&.{ '\\', 'u', '0', '0', hex[c >> 4], hex[c & 15] });
            } else try out.byte(c),
        }
    }
    try out.byte('"');
}

/// The de-escaped bytes of the (valid) JSON string token at `start`; the
/// index after its closing quote.
fn unescape(text: []const u8, start: usize, out: []u8, used: *usize) Error!usize {
    var at = start + 1;
    while (at < text.len and text[at] != '"') {
        var byte = text[at];
        if (byte == '\\' and at + 1 < text.len) {
            at += 1;
            byte = switch (text[at]) {
                'b' => 0x08,
                'f' => 0x0c,
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                'u' => {
                    if (at + 4 >= text.len) return error.InvalidTextRepresentation;
                    var code: u21 = std.fmt.parseInt(u16, text[at + 1 ..][0..4], 16) catch return error.InvalidTextRepresentation;
                    at += 5;
                    if (code >= 0xd800 and code < 0xdc00 and at + 5 < text.len and text[at] == '\\' and text[at + 1] == 'u') {
                        const low = std.fmt.parseInt(u16, text[at + 2 ..][0..4], 16) catch return error.InvalidTextRepresentation;
                        if (low >= 0xdc00 and low < 0xe000) {
                            code = 0x10000 + ((code - 0xd800) << 10) + (low - 0xdc00);
                            at += 6;
                        }
                    }
                    var encoded: [4]u8 = undefined;
                    const length = std.unicode.utf8Encode(code, &encoded) catch return error.UntranslatableCharacter;
                    if (length > out.len - used.*) return error.TextCapacity;
                    @memcpy(out[used.*..][0..length], encoded[0..length]);
                    used.* += length;
                    continue;
                },
                else => text[at],
            };
        }
        if (used.* == out.len) return error.TextCapacity;
        out[used.*] = byte;
        used.* += 1;
        at += 1;
    }
    return at + 1;
}
