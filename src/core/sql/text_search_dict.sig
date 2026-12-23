//! Text search dictionaries of the user's own and configurations with
//! their own mappings (Layer 0, types lane round 5).
//!
//! The templates are PostgreSQL's: ispell (spell.c, regis.c,
//! dict_ispell.c, both the ispell and the MySpell / Hunspell affix
//! formats with char, long and num flags, aliases and compound words),
//! synonym (dict_synonym.c), thesaurus (dict_thesaurus.c) and simple
//! (dict_simple.c). A dictionary's options are its dictinitoption text
//! (tsearchcmds.c serialize_deflist / deserialize_deflist). Its files are
//! read whole through the caller's Catalog (get_tsearch_config_filename:
//! $sharedir/tsearch_data/name.ext) and parsed into fixed-capacity tables
//! for the statement that uses them (PostgreSQL keeps a session cache);
//! nothing allocates.
//!
//! A configuration's mapping lists the dictionaries of every token type
//! (pg_ts_config_map); `parseWords` runs the default parser's tokens
//! through them as ts_parse.c's LexizeExec does, multi-word dictionaries
//! (thesaurus) included, and hands every lexeme to the caller with its
//! position, variant and prefix flag.
const std = @import("std");
const types = @import("types.sig");
const messages = @import("messages.sig");
const regex = @import("regex.sig");
const text_search = @import("text_search.sig");
const snowball_english = @import("snowball_english.sig");
const functions_string = @import("functions_string.sig");
const Error = types.Error;

// ---- catalog identities --------------------------------------------------------

pub const Template = enum(u8) { simple, synonym, ispell, thesaurus, snowball };

/// pg_ts_template rows (the snowball template is made by initdb).
pub const TemplateInfo = struct { template: Template, oid: u32, name: []const u8, init: u32, init_name: []const u8, lexize: u32, lexize_name: []const u8 };
pub const templates = [_]TemplateInfo{
    .{ .template = .simple, .oid = 3727, .name = "simple", .init = 3725, .init_name = "dsimple_init", .lexize = 3726, .lexize_name = "dsimple_lexize" },
    .{ .template = .synonym, .oid = 3730, .name = "synonym", .init = 3728, .init_name = "dsynonym_init", .lexize = 3729, .lexize_name = "dsynonym_lexize" },
    .{ .template = .ispell, .oid = 3733, .name = "ispell", .init = 3731, .init_name = "dispell_init", .lexize = 3732, .lexize_name = "dispell_lexize" },
    .{ .template = .thesaurus, .oid = 3742, .name = "thesaurus", .init = 3740, .init_name = "thesaurus_init", .lexize = 3741, .lexize_name = "thesaurus_lexize" },
    .{ .template = .snowball, .oid = 13226, .name = "snowball", .init = 13224, .init_name = "dsnowball_init", .lexize = 13225, .lexize_name = "dsnowball_lexize" },
};

pub fn templateByOid(oid: u32) ?Template {
    for (templates) |info| if (info.oid == oid) return info.template;
    return null;
}

pub fn templateByName(name: []const u8) ?*const TemplateInfo {
    for (&templates) |*info| if (std.mem.eql(u8, info.name, name)) return info;
    return null;
}

pub fn templateInfo(template: Template) *const TemplateInfo {
    return &templates[@intFromEnum(template)];
}

/// The built-in dictionaries: simple (pg_ts_dict.dat) and english_stem
/// (snowball_create.sql).
pub const simple_dictionary_oid: u32 = 3765;
pub const english_stem_oid: u32 = 13227;
pub const simple_config_oid: u32 = 3748;
pub const english_config_oid: u32 = 13228;

/// Token types of the default parser (ids 1 .. token_types).
pub const token_types = text_search.token_kinds.len;

/// The longest word the parser indexes (MAXSTRLEN).
const max_strlen = 2047;
/// LIMITPOS: positions past MAXENTRYPOS - 1 are recorded as it.
const max_entry_pos = 16383;

// ---- lexemes ---------------------------------------------------------------------

/// TSLexeme flags.
pub const flag_prefix: u16 = 0x01;
pub const flag_addpos: u16 = 0x02;
pub const flag_filter: u16 = 0x08;

pub const max_lexemes = 128;
const lexeme_bytes = 4096;

pub const Lexeme = struct { start: u16 = 0, len: u16 = 0, nvariant: u16 = 0, flags: u16 = 0 };

/// A lexize result: a TSLexeme array (empty for a stop word).
pub const Lexemes = struct {
    bytes: [lexeme_bytes]u8 = undefined,
    used: usize = 0,
    items: [max_lexemes]Lexeme = undefined,
    count: usize = 0,

    pub fn text(self: *const Lexemes, index: usize) []const u8 {
        const item = self.items[index];
        return self.bytes[item.start..][0..item.len];
    }

    pub fn reset(self: *Lexemes) void {
        self.used = 0;
        self.count = 0;
    }

    /// addNorm: past MAX_NORM entries the rest are dropped.
    pub fn add(self: *Lexemes, word: []const u8, nvariant: u16, flags: u16) Error!void {
        if (self.count == max_lexemes) return;
        if (word.len > lexeme_bytes - self.used) return error.ProgramLimitExceeded;
        @memcpy(self.bytes[self.used..][0..word.len], word);
        self.items[self.count] = .{ .start = @intCast(self.used), .len = @intCast(word.len), .nvariant = nvariant, .flags = flags };
        self.used += word.len;
        self.count += 1;
    }

    pub fn copyFrom(self: *Lexemes, other: *const Lexemes) void {
        @memcpy(self.bytes[0..other.used], other.bytes[0..other.used]);
        self.used = other.used;
        @memcpy(self.items[0..other.count], other.items[0..other.count]);
        self.count = other.count;
    }
};

/// DictSubState: a multi-word dictionary's state between tokens.
pub const SubState = struct {
    isend: bool = false,
    getnext: bool = false,
    private: u32 = none,
};

const none: u32 = std.math.maxInt(u32);

// ---- byte pools ----------------------------------------------------------------

const Str = struct { start: u32 = 0, len: u32 = 0 };

fn Pool(comptime capacity: usize) type {
    return struct {
        bytes: [capacity]u8 = undefined,
        used: u32 = 0,

        fn add(self: *@This(), data: []const u8) Error!Str {
            if (data.len > capacity - self.used) return error.ProgramLimitExceeded;
            @memcpy(self.bytes[self.used..][0..data.len], data);
            const at = self.used;
            self.used += @intCast(data.len);
            return .{ .start = at, .len = @intCast(data.len) };
        }

        fn get(self: *const @This(), s: Str) []const u8 {
            return self.bytes[s.start..][0..s.len];
        }
    };
}

// ---- the caller's catalog ------------------------------------------------------

/// Which file a dictionary reads (its open error names it).
pub const FilePurpose = enum { dictionary, affix, synonym, thesaurus, stop_words };

pub const options_bytes = 1024;
pub const name_bytes = 64;

/// A dictionary's catalog row: template and dictinitoption text.
pub const Definition = struct {
    template: Template = .simple,
    options: [options_bytes]u8 = undefined,
    options_len: usize = 0,

    pub fn optionText(self: *const Definition) []const u8 {
        return self.options[0..self.options_len];
    }
};

/// The dictionaries and files the caller's catalog holds.
pub const Catalog = struct {
    ptr: *anyopaque,
    /// A configuration of the user's own by name: its map and OID (null:
    /// a built-in or none).
    config: *const fn (ptr: *anyopaque, name: []const u8, out: *Mapping) Error!?u32,
    /// The dictionary with this OID (false: none). Built-ins are not asked.
    dictionary: *const fn (ptr: *anyopaque, oid: u32, out: *Definition) Error!bool,
    /// regdictionaryin of a name (the thesaurus' Dictionary option); null
    /// when there is none (the callee reports 42704 when `strict`).
    dictionary_oid: *const fn (ptr: *anyopaque, name: []const u8, strict: bool) Error!?u32,
    /// The whole file `name`.`extension` of the text search data
    /// directory, read into `out` (the callee reports PostgreSQL's open
    /// errors; a name with other than [a-z0-9_] is 22023).
    read: *const fn (ptr: *anyopaque, name: []const u8, extension: []const u8, purpose: FilePurpose, out: []u8) Error![]const u8,
    report: ?*messages.Report = null,
};

/// A configuration's pg_ts_config_map: the dictionaries of every token
/// type, in order.
pub const max_map = 16;
pub const Mapping = struct {
    counts: [token_types + 1]u8 = @splat(0),
    dicts: [token_types + 1][max_map]u32 = undefined,

    pub fn list(self: *const Mapping, kind: usize) []const u32 {
        if (kind == 0 or kind > token_types) return &.{};
        return self.dicts[kind][0..self.counts[kind]];
    }

    /// The bytes kept in a configuration's catalog object: per mapped
    /// type its id, count and the dictionary OIDs (little-endian).
    pub fn encode(self: *const Mapping, out: []u8) Error!usize {
        var at: usize = 0;
        for (1..token_types + 1) |kind| {
            const count = self.counts[kind];
            if (count == 0) continue;
            const need = 2 + 4 * @as(usize, count);
            if (at + need > out.len) return error.TextCapacity;
            out[at] = @intCast(kind);
            out[at + 1] = count;
            at += 2;
            for (self.dicts[kind][0..count]) |oid| {
                std.mem.writeInt(u32, out[at..][0..4], oid, .little);
                at += 4;
            }
        }
        return at;
    }

    pub fn decode(bytes: []const u8) Mapping {
        var mapping: Mapping = .{};
        var at: usize = 0;
        while (at + 2 <= bytes.len) {
            const kind = bytes[at];
            const count = @min(bytes[at + 1], max_map);
            at += 2;
            if (kind == 0 or kind > token_types or at + 4 * @as(usize, count) > bytes.len) break;
            for (0..count) |index| {
                mapping.dicts[kind][index] = std.mem.readInt(u32, bytes[at..][0..4], .little);
                at += 4;
            }
            mapping.counts[kind] = count;
        }
        return mapping;
    }

    /// The built-in configurations' maps: simple sends every indexed
    /// type to simple; english sends the word types to english_stem.
    pub fn builtin(english: bool) Mapping {
        var mapping: Mapping = .{};
        for (1..token_types + 1) |kind| {
            if (!text_search.simpleIndexes(@intCast(kind))) continue;
            mapping.counts[kind] = 1;
            mapping.dicts[kind][0] = if (english and englishType(kind)) english_stem_oid else simple_dictionary_oid;
        }
        return mapping;
    }

    fn englishType(kind: usize) bool {
        return switch (kind) {
            1, 2, 10, 11, 16, 17 => true,
            else => false,
        };
    }
};

/// The token type with this alias (getTokenTypes), 0 when none.
pub fn tokenTypeByAlias(alias: []const u8) u8 {
    for (text_search.token_kinds, 1..) |kind, id| {
        if (std.mem.eql(u8, kind.alias, alias)) return @intCast(id);
    }
    return 0;
}

// ---- helpers ---------------------------------------------------------------------

fn fail(report: ?*messages.Report, comptime format: []const u8, args: anytype) Error {
    if (report) |r| _ = r.begin(error.InvalidParameterValue).message(format, args).state("F0000");
    return error.InvalidParameterValue;
}

fn invalid(report: ?*messages.Report, comptime format: []const u8, args: anytype) Error {
    if (report) |r| _ = r.begin(error.InvalidParameterValue).message(format, args);
    return error.InvalidParameterValue;
}

fn capacityError(report: ?*messages.Report, what: []const u8) Error {
    if (report) |r| _ = r.begin(error.ProgramLimitExceeded).message("text search dictionary {s} is too large for this server (capacity)", .{what});
    return error.ProgramLimitExceeded;
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0b or c == 0x0c;
}

fn charLen(bytes: []const u8, at: usize) usize {
    const lead = bytes[at];
    const width: usize = if (lead < 0x80) 1 else if (lead >= 0xf0) 4 else if (lead >= 0xe0) 3 else if (lead >= 0xc0) 2 else 1;
    return @min(width, bytes.len - at);
}

fn decodeChar(bytes: []const u8, at: usize) u32 {
    const width = charLen(bytes, at);
    if (width == 1) return bytes[at];
    var cp: u32 = bytes[at] & (@as(u8, 0x7f) >> @intCast(width));
    for (bytes[at + 1 .. at + width]) |b| cp = (cp << 6) | (b & 0x3f);
    return cp;
}

/// t_isalpha: iswalpha under C.UTF-8.
fn isAlpha(bytes: []const u8, at: usize) bool {
    const c = bytes[at];
    if (c < 0x80) return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z');
    return @import("unicode_case.sig").highAlpha(decodeChar(bytes, at));
}

/// str_tolower under the default collation.
fn lower(word: []const u8, buffer: []u8) Error![]const u8 {
    var out: functions_string.Out = .{ .bytes = buffer };
    try functions_string.mapCase(word, .lower, &out, null);
    return out.bytes[0..out.len];
}

fn startsWith(text: []const u8, prefix: []const u8) bool {
    return std.mem.startsWith(u8, text, prefix);
}

/// The next line of a file, its newline kept (t_readline).
const Lines = struct {
    text: []const u8,
    at: usize = 0,

    fn next(self: *Lines) ?[]const u8 {
        if (self.at >= self.text.len) return null;
        const start = self.at;
        while (self.at < self.text.len and self.text[self.at] != '\n') self.at += 1;
        if (self.at < self.text.len) self.at += 1;
        return self.text[start..self.at];
    }
};

const file_bytes = 65536;
const File = struct { bytes: [file_bytes]u8 = undefined };

// ---- dictinitoption ------------------------------------------------------------

/// One option of a deserialized dictinitoption list.
pub const Option = struct {
    key: []const u8 = "",
    value: []const u8 = "",
    /// An unquoted number (T_Integer / T_Float).
    number: bool = false,
    has_value: bool = true,
};

pub const max_options = 16;

/// deserialize_deflist over serialize_deflist's form: `key = 'value'` or
/// `key = number`, comma separated; quoted keys keep their case. The
/// unquoted value bytes and quoted values (doubled quotes undone) are
/// written to `storage`.
pub fn parseOptions(text: []const u8, out: *[max_options]Option, storage: []u8) Error!usize {
    var count: usize = 0;
    var used: usize = 0;
    var at: usize = 0;
    while (true) {
        while (at < text.len and isSpace(text[at])) at += 1;
        if (at >= text.len) break;
        if (count == max_options) return error.ProgramLimitExceeded;
        var option: Option = .{};
        // Key.
        const key_start = used;
        if (text[at] == '"') {
            at += 1;
            while (at < text.len) : (at += 1) {
                if (text[at] == '"') {
                    if (at + 1 < text.len and text[at + 1] == '"') {
                        at += 1;
                    } else break;
                }
                if (used == storage.len) return error.TextCapacity;
                storage[used] = text[at];
                used += 1;
            }
            at += 1;
        } else {
            while (at < text.len and !isSpace(text[at]) and text[at] != '=' and text[at] != ',') : (at += 1) {
                if (used == storage.len) return error.TextCapacity;
                storage[used] = text[at];
                used += 1;
            }
        }
        option.key = storage[key_start..used];
        while (at < text.len and isSpace(text[at])) at += 1;
        if (at < text.len and text[at] == '=') {
            at += 1;
            while (at < text.len and isSpace(text[at])) at += 1;
            const value_start = used;
            if (at < text.len and (text[at] == '\'' or ((text[at] == 'E' or text[at] == 'e') and at + 1 < text.len and text[at + 1] == '\''))) {
                const escape = text[at] != '\'';
                if (escape) at += 1;
                at += 1;
                while (at < text.len) : (at += 1) {
                    var c = text[at];
                    if (c == '\'') {
                        if (at + 1 < text.len and text[at + 1] == '\'') {
                            at += 1;
                        } else break;
                    } else if (escape and c == '\\' and at + 1 < text.len) {
                        at += 1;
                        c = text[at];
                    }
                    if (used == storage.len) return error.TextCapacity;
                    storage[used] = c;
                    used += 1;
                }
                at += 1;
            } else {
                option.number = true;
                while (at < text.len and !isSpace(text[at]) and text[at] != ',') : (at += 1) {
                    if (used == storage.len) return error.TextCapacity;
                    storage[used] = text[at];
                    used += 1;
                }
            }
            option.value = storage[value_start..used];
        } else option.has_value = false;
        out[count] = option;
        count += 1;
        while (at < text.len and isSpace(text[at])) at += 1;
        if (at < text.len and text[at] == ',') at += 1;
    }
    return count;
}

/// serialize_deflist: `key = value`, the key quoted as an identifier, a
/// number bare, anything else single-quoted (E'' when it holds a
/// backslash).
pub fn writeOptions(options: []const Option, out: []u8) Error!usize {
    var writer: std.Io.Writer = .fixed(out);
    for (options, 0..) |option, index| {
        if (index != 0) writer.writeAll(", ") catch return error.TextCapacity;
        var plain = option.key.len != 0 and !(option.key[0] >= '0' and option.key[0] <= '9');
        for (option.key) |c| plain = plain and ((c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '_');
        if (plain) {
            writer.writeAll(option.key) catch return error.TextCapacity;
        } else {
            writer.writeByte('"') catch return error.TextCapacity;
            for (option.key) |c| {
                if (c == '"') writer.writeByte('"') catch return error.TextCapacity;
                writer.writeByte(c) catch return error.TextCapacity;
            }
            writer.writeByte('"') catch return error.TextCapacity;
        }
        writer.writeAll(" = ") catch return error.TextCapacity;
        if (option.number) {
            writer.writeAll(option.value) catch return error.TextCapacity;
        } else {
            if (std.mem.indexOfScalar(u8, option.value, '\\') != null) writer.writeByte('E') catch return error.TextCapacity;
            writer.writeByte('\'') catch return error.TextCapacity;
            for (option.value) |c| {
                if (c == '\'' or c == '\\') writer.writeByte(c) catch return error.TextCapacity;
                writer.writeByte(c) catch return error.TextCapacity;
            }
            writer.writeByte('\'') catch return error.TextCapacity;
        }
    }
    return writer.end;
}

/// defGetBoolean (42601 for anything else).
fn optionBoolean(option: *const Option, report: ?*messages.Report) Error!bool {
    if (!option.has_value) return true;
    if (option.number) {
        if (std.mem.eql(u8, option.value, "0")) return false;
        if (std.mem.eql(u8, option.value, "1")) return true;
    } else {
        if (std.ascii.eqlIgnoreCase(option.value, "true") or std.ascii.eqlIgnoreCase(option.value, "on")) return true;
        if (std.ascii.eqlIgnoreCase(option.value, "false") or std.ascii.eqlIgnoreCase(option.value, "off")) return false;
    }
    if (report) |r| _ = r.begin(error.Syntax).message("{s} requires a Boolean value", .{option.key});
    return error.Syntax;
}

// ---- stop lists (ts_utils.c readstoplist) --------------------------------------

const max_stop_words = 1024;
const StopList = struct {
    pool: Pool(16384) = .{},
    words: [max_stop_words]Str = undefined,
    count: usize = 0,

    fn read(self: *StopList, catalog: *const Catalog, name: []const u8, file: *File) Error!void {
        // $sharedir/tsearch_data/english.stop ships with every PostgreSQL
        // installation: its words are built in (snowball_english.stop_words,
        // the same file), so no file source is needed for it.
        if (std.mem.eql(u8, name, "english")) {
            for (snowball_english.stop_words) |word| {
                if (self.count == max_stop_words) return capacityError(catalog.report, "stop-word list");
                self.words[self.count] = self.pool.add(word) catch return capacityError(catalog.report, "stop-word list");
                self.count += 1;
            }
            sortStrs(&self.pool, self.words[0..self.count]);
            return;
        }
        const text = try catalog.read(catalog.ptr, name, "stop", .stop_words, &file.bytes);
        var lines: Lines = .{ .text = text };
        var buffer: [512]u8 = undefined;
        while (lines.next()) |line| {
            // Everything to the first space; empty lines are skipped.
            var end: usize = 0;
            while (end < line.len and !isSpace(line[end])) end += charLen(line, end);
            if (end == 0) continue;
            if (self.count == max_stop_words) return capacityError(catalog.report, "stop-word list");
            const word = lower(line[0..end], &buffer) catch return capacityError(catalog.report, "stop-word list");
            self.words[self.count] = self.pool.add(word) catch return capacityError(catalog.report, "stop-word list");
            self.count += 1;
        }
        // qsort by strcmp for the bsearch of searchstoplist.
        sortStrs(&self.pool, self.words[0..self.count]);
    }

    fn contains(self: *const StopList, word: []const u8) bool {
        var low: usize = 0;
        var high = self.count;
        while (low < high) {
            const mid = (low + high) / 2;
            switch (std.mem.order(u8, self.pool.get(self.words[mid]), word)) {
                .eq => return true,
                .lt => low = mid + 1,
                .gt => high = mid,
            }
        }
        return false;
    }
};

fn sortStrs(pool: anytype, items: []Str) void {
    var sorted: usize = 1;
    while (sorted < items.len) : (sorted += 1) {
        var at = sorted;
        while (at > 0 and std.mem.order(u8, pool.get(items[at]), pool.get(items[at - 1])) == .lt) : (at -= 1)
            std.mem.swap(Str, &items[at], &items[at - 1]);
    }
}

// ---- simple (dict_simple.c) ------------------------------------------------------

const Simple = struct {
    stop: StopList = .{},
    accept: bool = true,

    fn init(self: *Simple, catalog: *const Catalog, options: []const Option, file: *File) Error!void {
        var stop_loaded = false;
        var accept_loaded = false;
        for (options) |*option| {
            if (std.mem.eql(u8, option.key, "stopwords")) {
                if (stop_loaded) return invalid(catalog.report, "multiple StopWords parameters", .{});
                try self.stop.read(catalog, option.value, file);
                stop_loaded = true;
            } else if (std.mem.eql(u8, option.key, "accept")) {
                if (accept_loaded) return invalid(catalog.report, "multiple Accept parameters", .{});
                self.accept = try optionBoolean(option, catalog.report);
                accept_loaded = true;
            } else return invalid(catalog.report, "unrecognized simple dictionary parameter: \"{s}\"", .{option.key});
        }
    }

    fn lexize(self: *const Simple, word: []const u8, out: *Lexemes) Error!bool {
        var buffer: [max_strlen * 4 + 8]u8 = undefined;
        const folded = try lower(word, &buffer);
        out.reset();
        if (folded.len == 0 or self.stop.contains(folded)) return true;
        if (!self.accept) return false;
        try out.add(folded, 0, 0);
        return true;
    }
};

fn englishLexize(word: []const u8, out: *Lexemes) Error!bool {
    var buffer: [max_strlen * 4 + 8]u8 = undefined;
    var stemmed: [max_strlen * 4 + 16]u8 = undefined;
    const folded = try lower(word, &buffer);
    out.reset();
    if (folded.len > snowball_english.max_word) {
        try out.add(folded, 0, 0);
        return true;
    }
    if (folded.len == 0) return true;
    for (snowball_english.stop_words) |stop| if (std.mem.eql(u8, stop, folded)) return true;
    try out.add(snowball_english.stem(folded, &stemmed), 0, 0);
    return true;
}

// ---- synonym (dict_synonym.c) ----------------------------------------------------

const max_synonyms = 2048;
const Synonym = struct {
    pool: Pool(32768) = .{},
    entries: [max_synonyms]struct { in: Str, out: Str, flags: u16 } = undefined,
    count: usize = 0,
    case_sensitive: bool = false,

    /// findwrd: the next word; a trailing '*' of the second marks a
    /// prefix (when `flags` is wanted).
    fn word(line: []const u8, at: *usize, want_flags: bool, flags: *u16) ?[]const u8 {
        while (at.* < line.len and isSpace(line[at.*])) at.* += charLen(line, at.*);
        if (at.* >= line.len) return null;
        const start = at.*;
        var last = start;
        while (at.* < line.len and !isSpace(line[at.*])) {
            last = at.*;
            at.* += charLen(line, at.*);
        }
        flags.* = 0;
        if (want_flags and at.* - last == 1 and line[last] == '*') {
            flags.* = flag_prefix;
            return line[start..last];
        }
        return line[start..at.*];
    }

    fn init(self: *Synonym, catalog: *const Catalog, options: []const Option, file: *File) Error!void {
        var filename: ?[]const u8 = null;
        for (options) |*option| {
            if (std.mem.eql(u8, option.key, "synonyms")) {
                filename = option.value;
            } else if (std.mem.eql(u8, option.key, "casesensitive")) {
                self.case_sensitive = try optionBoolean(option, catalog.report);
            } else return invalid(catalog.report, "unrecognized synonym parameter: \"{s}\"", .{option.key});
        }
        const name = filename orelse return invalid(catalog.report, "missing Synonyms parameter", .{});
        const text = try catalog.read(catalog.ptr, name, "syn", .synonym, &file.bytes);
        var lines: Lines = .{ .text = text };
        var buffer: [1024]u8 = undefined;
        while (lines.next()) |line| {
            var at: usize = 0;
            var flags: u16 = 0;
            const in = word(line, &at, false, &flags) orelse continue;
            // A line with only one word is ignored.
            if (at >= line.len) continue;
            at += 1;
            const out = word(line, &at, true, &flags) orelse continue;
            if (self.count == max_synonyms) return capacityError(catalog.report, "synonym file");
            const in_text = if (self.case_sensitive) in else lower(in, &buffer) catch return capacityError(catalog.report, "synonym file");
            const in_str = self.pool.add(in_text) catch return capacityError(catalog.report, "synonym file");
            const out_text = if (self.case_sensitive) out else lower(out, &buffer) catch return capacityError(catalog.report, "synonym file");
            const out_str = self.pool.add(out_text) catch return capacityError(catalog.report, "synonym file");
            self.entries[self.count] = .{ .in = in_str, .out = out_str, .flags = flags };
            self.count += 1;
        }
        // qsort by the input word.
        var sorted: usize = 1;
        while (sorted < self.count) : (sorted += 1) {
            var at = sorted;
            while (at > 0 and std.mem.order(u8, self.pool.get(self.entries[at].in), self.pool.get(self.entries[at - 1].in)) == .lt) : (at -= 1)
                std.mem.swap(@TypeOf(self.entries[0]), &self.entries[at], &self.entries[at - 1]);
        }
    }

    fn lexize(self: *const Synonym, input: []const u8, out: *Lexemes) Error!bool {
        if (input.len == 0 or self.count == 0) return false;
        var buffer: [max_strlen * 4 + 8]u8 = undefined;
        const key = if (self.case_sensitive) input else try lower(input, &buffer);
        var low: usize = 0;
        var high = self.count;
        while (low < high) {
            const mid = (low + high) / 2;
            switch (std.mem.order(u8, self.pool.get(self.entries[mid].in), key)) {
                .eq => {
                    out.reset();
                    try out.add(self.pool.get(self.entries[mid].out), 0, self.entries[mid].flags);
                    return true;
                },
                .lt => low = mid + 1,
                .gt => high = mid,
            }
        }
        return false;
    }
};

// ---- ispell (spell.c) ------------------------------------------------------------

const ff_compoundonly: u8 = 0x01;
const ff_compoundbegin: u8 = 0x02;
const ff_compoundmiddle: u8 = 0x04;
const ff_compoundlast: u8 = 0x08;
const ff_compoundflag: u8 = ff_compoundbegin | ff_compoundmiddle | ff_compoundlast;
const ff_compoundflagmask: u8 = 0x0f;
const ff_compoundpermitflag: u8 = 0x10;
const ff_compoundforbidflag: u8 = 0x20;
const ff_crossproduct: u8 = 0x40;

const max_norm = 1024;
const max_norm_len = 256;
const max_spells = 2048;
const max_affixes = 512;
const max_affix_data = 1024;
const max_compound_flags = 64;
const flag_bytes = 512;

const FlagMode = enum { char, long, num };

const Spell = struct { word: Str = .{}, flag: Str = .{}, affix: u32 = 0, compoundflag: u8 = 0 };
const Affix = struct {
    flag: Str = .{},
    suffix: bool = false,
    flagflags: u8 = 0,
    simple: bool = true,
    regis: bool = false,
    find: Str = .{},
    repl: Str = .{},
    mask: Str = .{},
};
const CompoundFlag = struct { flag: Str = .{}, num: u32 = 0, value: u32 = 0 };
const CompoundAffix = struct { affix: Str = .{}, suffix: bool = false };

const Ispell = struct {
    pool: Pool(65536) = .{},
    spells: [max_spells]Spell = undefined,
    nspell: usize = 0,
    affixes: [max_affixes]Affix = undefined,
    naffixes: usize = 0,
    first_suffix: usize = 0,
    affix_data: [max_affix_data]?Str = undefined,
    n_affix_data: usize = 0,
    use_aliases: bool = false,
    compound: [max_compound_flags]CompoundFlag = undefined,
    ncompound: usize = 0,
    compound_affixes: [max_affixes]CompoundAffix = undefined,
    ncompound_affixes: usize = 0,
    usecompound: bool = false,
    mode: FlagMode = .char,
    stop: StopList = .{},
    report: ?*messages.Report = null,

    fn get(self: *const Ispell, s: Str) []const u8 {
        return self.pool.get(s);
    }

    fn add(self: *Ispell, data: []const u8) Error!Str {
        return self.pool.add(data) catch capacityError(self.report, "file");
    }

    fn init(self: *Ispell, catalog: *const Catalog, options: []const Option, file: *File) Error!void {
        self.report = catalog.report;
        var aff_loaded = false;
        var dict_loaded = false;
        var stop_loaded = false;
        for (options) |*option| {
            if (std.mem.eql(u8, option.key, "dictfile")) {
                if (dict_loaded) return invalid(catalog.report, "multiple DictFile parameters", .{});
                const text = try catalog.read(catalog.ptr, option.value, "dict", .dictionary, &file.bytes);
                try self.importDictionary(text);
                dict_loaded = true;
            } else if (std.mem.eql(u8, option.key, "afffile")) {
                if (aff_loaded) return invalid(catalog.report, "multiple AffFile parameters", .{});
                const text = try catalog.read(catalog.ptr, option.value, "affix", .affix, &file.bytes);
                try self.importAffixes(text);
                aff_loaded = true;
            } else if (std.mem.eql(u8, option.key, "stopwords")) {
                if (stop_loaded) return invalid(catalog.report, "multiple StopWords parameters", .{});
                try self.stop.read(catalog, option.value, file);
                stop_loaded = true;
            } else return invalid(catalog.report, "unrecognized Ispell parameter: \"{s}\"", .{option.key});
        }
        if (aff_loaded and dict_loaded) {
            try self.sortDictionary();
            try self.sortAffixes();
        } else if (!aff_loaded) {
            return invalid(catalog.report, "missing AffFile parameter", .{});
        } else return invalid(catalog.report, "missing DictFile parameter", .{});
    }

    // -- flags --

    /// getNextFlagFromString: one flag of `set` from `at` into `out`.
    fn nextFlag(self: *const Ispell, set: []const u8, at: *usize, out: *[flag_bytes]u8) Error![]const u8 {
        var len: usize = 0;
        var maxstep: usize = if (self.mode == .long) 2 else 1;
        const start = at.*;
        var met_comma = false;
        while (at.* < set.len) {
            switch (self.mode) {
                .char, .long => {
                    const width = charLen(set, at.*);
                    if (len + width > out.len) return error.ProgramLimitExceeded;
                    @memcpy(out[len..][0..width], set[at.*..][0..width]);
                    len += width;
                    at.* += width;
                    maxstep -= 1;
                    if (maxstep == 0) break;
                },
                .num => {
                    // strtol: optional spaces, sign, digits.
                    var cursor = at.*;
                    while (cursor < set.len and isSpace(set[cursor])) cursor += 1;
                    var negative = false;
                    if (cursor < set.len and (set[cursor] == '+' or set[cursor] == '-')) {
                        negative = set[cursor] == '-';
                        cursor += 1;
                    }
                    const digits = cursor;
                    var value: u64 = 0;
                    var overflow = false;
                    while (cursor < set.len and set[cursor] >= '0' and set[cursor] <= '9') : (cursor += 1) {
                        value = value * 10 + (set[cursor] - '0');
                        if (value > std.math.maxInt(i64)) overflow = true;
                    }
                    if (cursor == digits or overflow)
                        return fail(self.report, "invalid affix flag \"{s}\"", .{set[at.*..]});
                    if (negative or value > 65536)
                        return fail(self.report, "affix flag \"{s}\" is out of range", .{set[at.*..]});
                    var writer: std.Io.Writer = .fixed(out);
                    writer.print("{d}", .{value}) catch return error.ProgramLimitExceeded;
                    len = writer.end;
                    at.* = cursor;
                    while (at.* < set.len) {
                        const c = set[at.*];
                        if (c >= '0' and c <= '9') {
                            if (!met_comma) return fail(self.report, "invalid affix flag \"{s}\"", .{set[at.*..]});
                            break;
                        } else if (c == ',') {
                            if (met_comma) return fail(self.report, "invalid affix flag \"{s}\"", .{set[at.*..]});
                            met_comma = true;
                        } else if (!isSpace(c)) {
                            return fail(self.report, "invalid character in affix flag \"{s}\"", .{set[at.*..]});
                        }
                        at.* += charLen(set, at.*);
                    }
                    break;
                },
            }
        }
        if (self.mode == .long and maxstep > 0)
            return fail(self.report, "invalid affix flag \"{s}\" with \"long\" flag value", .{set[start..]});
        return out[0..len];
    }

    /// IsAffixFlagInUse.
    fn flagInUse(self: *const Ispell, affix: usize, flag: []const u8) Error!bool {
        if (flag.len == 0) return true;
        const set = self.get(self.affix_data[affix] orelse return false);
        var at: usize = 0;
        var buffer: [flag_bytes]u8 = undefined;
        while (at < set.len) {
            const one = try self.nextFlag(set, &at, &buffer);
            if (std.mem.eql(u8, one, flag)) return true;
        }
        return false;
    }

    /// parseNumericAffixFlag.
    fn numericFlag(self: *const Ispell, text: []const u8) Error!u32 {
        var cursor: usize = 0;
        while (cursor < text.len and isSpace(text[cursor])) cursor += 1;
        var negative = false;
        if (cursor < text.len and (text[cursor] == '+' or text[cursor] == '-')) {
            negative = text[cursor] == '-';
            cursor += 1;
        }
        const digits = cursor;
        var value: u64 = 0;
        var overflow = false;
        while (cursor < text.len and text[cursor] >= '0' and text[cursor] <= '9') : (cursor += 1) {
            value = value * 10 + (text[cursor] - '0');
            if (value > std.math.maxInt(i64)) overflow = true;
        }
        if (cursor == digits or overflow) return fail(self.report, "invalid affix flag \"{s}\"", .{text});
        if (negative or value > 65536) return fail(self.report, "affix flag \"{s}\" is out of range", .{text});
        return @intCast(value);
    }

    /// addCompoundAffixFlagValue: the flag after the command word.
    fn addCompoundFlag(self: *Ispell, rest: []const u8, value: u32) Error!void {
        var at: usize = 0;
        while (at < rest.len and isSpace(rest[at])) at += charLen(rest, at);
        if (at >= rest.len) return fail(self.report, "syntax error", .{});
        const start = at;
        while (at < rest.len and !isSpace(rest[at])) at += charLen(rest, at);
        if (self.ncompound == max_compound_flags) return capacityError(self.report, "affix file");
        self.compound[self.ncompound] = .{ .flag = try self.add(rest[start..@min(at, start + flag_bytes - 1)]), .value = value };
        self.ncompound += 1;
        self.usecompound = true;
    }

    fn compoundLess(self: *const Ispell, a: CompoundFlag, b: CompoundFlag) std.math.Order {
        if (self.mode == .num) return std.math.order(a.num, b.num);
        return std.mem.order(u8, self.get(a.flag), self.get(b.flag));
    }

    /// finalizeCompoundAffixFlags, then the qsort by flag.
    fn finalizeCompoundFlags(self: *Ispell) Error!void {
        if (self.mode == .num) {
            for (self.compound[0..self.ncompound]) |*entry| entry.num = try self.numericFlag(self.get(entry.flag));
        }
        var sorted: usize = 1;
        while (sorted < self.ncompound) : (sorted += 1) {
            var at = sorted;
            while (at > 0 and self.compoundLess(self.compound[at], self.compound[at - 1]) == .lt) : (at -= 1)
                std.mem.swap(CompoundFlag, &self.compound[at], &self.compound[at - 1]);
        }
    }

    /// getCompoundAffixFlagValue: the compound options of a flag set.
    fn compoundFlags(self: *const Ispell, set: []const u8) Error!u32 {
        if (self.ncompound == 0) return 0;
        var flag: u32 = 0;
        var at: usize = 0;
        var buffer: [flag_bytes]u8 = undefined;
        while (at < set.len) {
            const one = try self.nextFlag(set, &at, &buffer);
            const key_num: u32 = if (self.mode == .num) try self.numericFlag(one) else 0;
            for (self.compound[0..self.ncompound]) |entry| {
                const equal = if (self.mode == .num) entry.num == key_num else std.mem.eql(u8, self.get(entry.flag), one);
                if (equal) {
                    flag |= entry.value;
                    break;
                }
            }
        }
        return flag;
    }

    /// getAffixFlagSet: an alias number's set, or the set itself.
    fn affixFlagSet(self: *const Ispell, text: []const u8) Error![]const u8 {
        if (!self.use_aliases or text.len == 0) return text;
        const parsed = strtol(text);
        if (parsed.used == 0 or parsed.overflow) return fail(self.report, "invalid affix alias \"{s}\"", .{text});
        const index = parsed.value;
        if (index > 0 and index < @as(i64, @intCast(self.n_affix_data))) {
            const set = self.affix_data[@intCast(index)] orelse return fail(self.report, "invalid affix alias \"{s}\"", .{text});
            return self.get(set);
        } else if (index > @as(i64, @intCast(self.n_affix_data))) {
            return fail(self.report, "invalid affix alias \"{s}\"", .{text});
        }
        return "";
    }

    // -- the .dict file --

    /// NIImportDictionary.
    fn importDictionary(self: *Ispell, text: []const u8) Error!void {
        var lines: Lines = .{ .text = text };
        var buffer: [4096]u8 = undefined;
        while (lines.next()) |line| {
            var word_end = line.len;
            var flag: []const u8 = "";
            if (std.mem.indexOfScalar(u8, line, '/')) |slash| {
                word_end = slash;
                var at = slash + 1;
                const start = at;
                while (at < line.len) {
                    const c = line[at];
                    if (charLen(line, at) == 1 and c >= 0x20 and c < 0x7f and !isSpace(c)) at += 1 else break;
                }
                flag = line[start..at];
            }
            // The word ends at its first space.
            var end: usize = 0;
            while (end < word_end and !isSpace(line[end])) end += charLen(line, end);
            const folded = lower(line[0..end], &buffer) catch return capacityError(self.report, "word");
            if (self.nspell == max_spells) return capacityError(self.report, "dictionary file");
            self.spells[self.nspell] = .{ .word = try self.add(folded), .flag = try self.add(flag) };
            self.nspell += 1;
        }
    }

    // -- the .affix file --

    fn addAffix(self: *Ispell, flag: []const u8, flagflags_in: u8, mask: []const u8, find: []const u8, repl: []const u8, suffix: bool) Error!void {
        if (self.naffixes == max_affixes) return capacityError(self.report, "affix file");
        var affix: Affix = .{ .suffix = suffix };
        if (mask.len == 0 or std.mem.eql(u8, mask, ".")) {
            affix.simple = true;
        } else if (isRegis(mask)) {
            affix.simple = false;
            affix.regis = true;
        } else {
            affix.simple = false;
            affix.regis = false;
            // pg_regcomp of mask$ / ^mask now, for its error.
            var pattern: [flag_bytes + 2]u8 = undefined;
            const built = regexPattern(mask, suffix, &pattern) orelse return capacityError(self.report, "affix mask");
            var matcher: regex.Matcher(64, 64) = .{};
            try matcher.compileReported(built, .{}, 64, self.report);
        }
        affix.mask = try self.add(mask);
        var flagflags = flagflags_in;
        if ((flagflags & ff_compoundonly) != 0 or (flagflags & ff_compoundpermitflag) != 0) {
            if ((flagflags & ff_compoundflag) == 0) flagflags |= ff_compoundflag;
        }
        affix.flagflags = flagflags;
        affix.flag = try self.add(flag);
        affix.find = try self.add(find);
        affix.repl = try self.add(repl);
        self.affixes[self.naffixes] = affix;
        self.naffixes += 1;
    }

    /// NIImportAffixes: the ispell format, or the MySpell / Hunspell one
    /// (NIImportOOAffixes) once a new-format command is seen.
    fn importAffixes(self: *Ispell, text: []const u8) Error!void {
        var flag: [8]u8 = undefined;
        var flag_len: usize = 0;
        var suffixes = false;
        var prefixes = false;
        var flagflags: u8 = 0;
        var oldformat = false;
        self.usecompound = false;
        self.use_aliases = false;
        self.mode = .char;
        var lines: Lines = .{ .text = text };
        var lowered: [4096]u8 = undefined;
        var newformat = false;
        while (lines.next()) |recoded| {
            const pstr = lower(recoded, &lowered) catch return capacityError(self.report, "affix line");
            if (pstr.len != 0 and (pstr[0] == '#' or pstr[0] == '\n')) continue;
            if (startsWith(pstr, "compoundwords")) {
                // The case-insensitive L flag in the original string.
                if (std.mem.indexOfAny(u8, recoded, "lL")) |found| {
                    var at = found;
                    while (at < recoded.len and !isSpace(recoded[at])) at += charLen(recoded, at);
                    while (at < recoded.len and isSpace(recoded[at])) at += charLen(recoded, at);
                    if (at < recoded.len and charLen(recoded, at) == 1) {
                        try self.addCompoundFlag(recoded[at..], ff_compoundflag);
                        self.usecompound = true;
                    }
                    oldformat = true;
                    continue;
                }
            }
            if (startsWith(pstr, "suffixes")) {
                suffixes = true;
                prefixes = false;
                oldformat = true;
                continue;
            }
            if (startsWith(pstr, "prefixes")) {
                suffixes = false;
                prefixes = true;
                oldformat = true;
                continue;
            }
            if (startsWith(pstr, "flag")) {
                var at: usize = 4;
                flagflags = 0;
                while (at < recoded.len and isSpace(recoded[at])) at += charLen(recoded, at);
                if (at < recoded.len and recoded[at] == '*') {
                    flagflags |= ff_crossproduct;
                    at += 1;
                } else if (at < recoded.len and recoded[at] == '~') {
                    flagflags |= ff_compoundonly;
                    at += 1;
                }
                if (at < recoded.len and recoded[at] == '\\') at += 1;
                if (at < recoded.len and charLen(recoded, at) == 1) {
                    flag[0] = recoded[at];
                    flag_len = 1;
                    at += 1;
                    if (at >= recoded.len or recoded[at] == '#' or recoded[at] == '\n' or recoded[at] == ':' or isSpace(recoded[at])) {
                        oldformat = true;
                        continue;
                    }
                }
                newformat = true;
                break;
            }
            if (startsWith(recoded, "COMPOUNDFLAG") or startsWith(recoded, "COMPOUNDMIN") or startsWith(recoded, "PFX") or startsWith(recoded, "SFX")) {
                newformat = true;
                break;
            }
            if (!suffixes and !prefixes) continue;
            var mask: [4096]u8 = undefined;
            var find: [4096]u8 = undefined;
            var repl: [4096]u8 = undefined;
            const entry = (try self.parseAffEntry(pstr, &mask, &find, &repl)) orelse continue;
            try self.addAffix(flag[0..flag_len], flagflags, entry.mask, entry.find, entry.repl, suffixes);
        }
        if (!newformat) return self.finalizeCompoundFlags();
        if (oldformat) return fail(self.report, "affix file contains both old-style and new-style commands", .{});
        // Start over in the new format.
        self.naffixes = 0;
        self.ncompound = 0;
        return self.importOOAffixes(text);
    }

    const AffEntry = struct { mask: []const u8, find: []const u8, repl: []const u8 };

    /// parse_affentry: `mask > [-find,]repl`.
    fn parseAffEntry(self: *const Ispell, str: []const u8, mask: *[4096]u8, find: *[4096]u8, repl: *[4096]u8) Error!?AffEntry {
        const State = enum { wait_mask, in_mask, wait_find, in_find, wait_repl, in_repl };
        var state: State = .wait_mask;
        var m: usize = 0;
        var f: usize = 0;
        var r: usize = 0;
        var at: usize = 0;
        outer: while (at < str.len) {
            const width = charLen(str, at);
            const c = str[at];
            switch (state) {
                .wait_mask => {
                    if (c == '#') return null;
                    if (!isSpace(c)) {
                        if (m + width < mask.len) {
                            @memcpy(mask[m..][0..width], str[at..][0..width]);
                            m += width;
                        }
                        state = .in_mask;
                    }
                },
                .in_mask => {
                    if (c == '>') {
                        state = .wait_find;
                    } else if (!isSpace(c)) {
                        if (m + width < mask.len) {
                            @memcpy(mask[m..][0..width], str[at..][0..width]);
                            m += width;
                        }
                    }
                },
                .wait_find => {
                    if (c == '-') {
                        state = .in_find;
                    } else if (isAlpha(str, at) or c == '\'') {
                        if (r + width < repl.len) {
                            @memcpy(repl[r..][0..width], str[at..][0..width]);
                            r += width;
                        }
                        state = .in_repl;
                    } else if (!isSpace(c)) return fail(self.report, "syntax error", .{});
                },
                .in_find => {
                    if (c == ',') {
                        state = .wait_repl;
                    } else if (isAlpha(str, at)) {
                        if (f + width < find.len) {
                            @memcpy(find[f..][0..width], str[at..][0..width]);
                            f += width;
                        }
                    } else if (!isSpace(c)) return fail(self.report, "syntax error", .{});
                },
                .wait_repl => {
                    if (c == '-') break :outer;
                    if (isAlpha(str, at)) {
                        if (r + width < repl.len) {
                            @memcpy(repl[r..][0..width], str[at..][0..width]);
                            r += width;
                        }
                        state = .in_repl;
                    } else if (!isSpace(c)) return fail(self.report, "syntax error", .{});
                },
                .in_repl => {
                    if (c == '#') break :outer;
                    if (isAlpha(str, at)) {
                        if (r + width < repl.len) {
                            @memcpy(repl[r..][0..width], str[at..][0..width]);
                            r += width;
                        }
                    } else if (!isSpace(c)) return fail(self.report, "syntax error", .{});
                },
            }
            at += width;
        }
        if (m == 0 or (f == 0 and r == 0)) return null;
        return .{ .mask = mask[0..m], .find = find[0..f], .repl = repl[0..r] };
    }

    /// get_nextfield: the next space-separated field (false at a
    /// comment or the end of the line).
    fn nextField(str: []const u8, at: *usize, out: *[4096]u8) ?[]const u8 {
        var len: usize = 0;
        var in_field = false;
        while (at.* < str.len) {
            const width = charLen(str, at.*);
            const c = str[at.*];
            if (!in_field) {
                if (c == '#') return null;
                if (!isSpace(c)) {
                    if (width < out.len - len) {
                        @memcpy(out[len..][0..width], str[at.*..][0..width]);
                        len += width;
                    }
                    in_field = true;
                }
            } else {
                if (isSpace(c)) return out[0..len];
                if (width < out.len - len) {
                    @memcpy(out[len..][0..width], str[at.*..][0..width]);
                    len += width;
                }
            }
            at.* += width;
        }
        return if (in_field) out[0..len] else null;
    }

    /// NIImportOOAffixes: FLAG, compound options and AF aliases first,
    /// then the PFX / SFX entries.
    fn importOOAffixes(self: *Ispell, text: []const u8) Error!void {
        self.usecompound = false;
        self.use_aliases = false;
        self.mode = .char;
        var lines: Lines = .{ .text = text };
        while (lines.next()) |line| {
            if (line.len == 0 or isSpace(line[0]) or line[0] == '#') continue;
            const commands = [_]struct { word: []const u8, value: u32 }{
                .{ .word = "COMPOUNDFLAG", .value = ff_compoundflag },
                .{ .word = "COMPOUNDBEGIN", .value = ff_compoundbegin },
                .{ .word = "COMPOUNDLAST", .value = ff_compoundlast },
                .{ .word = "COMPOUNDEND", .value = ff_compoundlast },
                .{ .word = "COMPOUNDMIDDLE", .value = ff_compoundmiddle },
                .{ .word = "ONLYINCOMPOUND", .value = ff_compoundonly },
                .{ .word = "COMPOUNDPERMITFLAG", .value = ff_compoundpermitflag },
                .{ .word = "COMPOUNDFORBIDFLAG", .value = ff_compoundforbidflag },
            };
            var matched = false;
            for (commands) |command| {
                if (startsWith(line, command.word)) {
                    try self.addCompoundFlag(line[command.word.len..], command.value);
                    matched = true;
                    break;
                }
            }
            if (matched) continue;
            if (startsWith(line, "FLAG")) {
                var at: usize = 4;
                while (at < line.len and isSpace(line[at])) at += charLen(line, at);
                if (at < line.len) {
                    const rest = line[at..];
                    if (startsWith(rest, "long")) {
                        self.mode = .long;
                    } else if (startsWith(rest, "num")) {
                        self.mode = .num;
                    } else if (!startsWith(rest, "default")) {
                        return fail(self.report, "Ispell dictionary supports only \"default\", \"long\", and \"num\" flag values", .{});
                    }
                }
            }
        }
        try self.finalizeCompoundFlags();

        var naffix: usize = 0;
        var curaffix: usize = 0;
        var is_suffix = false;
        var flagflags: u8 = 0;
        lines = .{ .text = text };
        var type_buf: [4096]u8 = undefined;
        var flag_buf: [4096]u8 = undefined;
        var find_buf: [4096]u8 = undefined;
        var repl_buf: [4096]u8 = undefined;
        var mask_buf: [4096]u8 = undefined;
        var lower_type: [4096]u8 = undefined;
        while (lines.next()) |line| {
            if (line.len == 0 or isSpace(line[0]) or line[0] == '#') continue;
            // parse_ooaffentry.
            var at: usize = 0;
            var fields: usize = 0;
            var ty: []const u8 = "";
            var sflag: []const u8 = "";
            var find: []const u8 = "";
            var repl: []const u8 = "";
            var mask: []const u8 = "";
            fields: {
                ty = nextField(line, &at, &type_buf) orelse break :fields;
                fields += 1;
                sflag = nextField(line, &at, &flag_buf) orelse break :fields;
                fields += 1;
                find = nextField(line, &at, &find_buf) orelse break :fields;
                fields += 1;
                repl = nextField(line, &at, &repl_buf) orelse break :fields;
                fields += 1;
                mask = nextField(line, &at, &mask_buf) orelse break :fields;
                fields += 1;
            }
            const ptype = lower(ty, &lower_type) catch return capacityError(self.report, "affix line");
            if (startsWith(ptype, "af")) {
                if (!self.use_aliases) {
                    self.use_aliases = true;
                    const parsed = strtol(sflag);
                    if (parsed.value <= 0) return fail(self.report, "invalid number of flag vector aliases", .{});
                    naffix = @intCast(parsed.value);
                    naffix += 1;
                    if (naffix > max_affix_data) return capacityError(self.report, "affix file");
                    self.n_affix_data = naffix;
                    for (self.affix_data[0..naffix]) |*slot| slot.* = null;
                    self.affix_data[curaffix] = try self.add("");
                    curaffix += 1;
                } else {
                    if (curaffix < naffix) {
                        self.affix_data[curaffix] = try self.add(sflag);
                        curaffix += 1;
                    } else return fail(self.report, "number of aliases exceeds specified number {d}", .{naffix - 1});
                }
                continue;
            }
            if (fields < 4 or (!startsWith(ptype, "sfx") and !startsWith(ptype, "pfx"))) continue;
            if (sflag.len == 0 or (sflag.len > 1 and self.mode == .char) or (sflag.len > 2 and self.mode == .long)) continue;
            if (fields == 4) {
                is_suffix = startsWith(ptype, "sfx");
                flagflags = if (find.len != 0 and (find[0] == 'y' or find[0] == 'Y')) ff_crossproduct else 0;
                continue;
            }
            var aflg: u8 = 0;
            var repl_text = repl;
            if (std.mem.indexOfScalar(u8, repl, '/')) |slash| {
                aflg |= @truncate(try self.compoundFlags(try self.affixFlagSet(repl[slash + 1 ..])));
                repl_text = repl[0..slash];
            }
            var prepl_buf: [4096]u8 = undefined;
            var pfind_buf: [4096]u8 = undefined;
            var pmask_buf: [4096]u8 = undefined;
            var prepl = lower(repl_text, &prepl_buf) catch return capacityError(self.report, "affix line");
            var pfind = lower(find, &pfind_buf) catch return capacityError(self.report, "affix line");
            const pmask = lower(mask, &pmask_buf) catch return capacityError(self.report, "affix line");
            if (find.len != 0 and find[0] == '0') pfind = "";
            if (repl.len != 0 and repl[0] == '0') prepl = "";
            try self.addAffix(sflag, flagflags | aflg, pmask, pfind, prepl, is_suffix);
        }
        if (self.use_aliases and curaffix != naffix)
            return fail(self.report, "number of aliases is less than specified number {d}", .{naffix - 1});
    }

    // -- sorting (NISortDictionary, NISortAffixes) --

    fn spellLessByFlag(self: *const Ispell, a: Spell, b: Spell) bool {
        return std.mem.order(u8, self.get(a.flag), self.get(b.flag)) == .lt;
    }

    fn spellLessByWord(self: *const Ispell, a: Spell, b: Spell) bool {
        return std.mem.order(u8, self.get(a.word), self.get(b.word)) == .lt;
    }

    /// MergeAffix: a new set joining two (unless one is empty).
    fn mergeAffix(self: *Ispell, a1: u32, a2: u32) Error!u32 {
        const s1 = self.get(self.affix_data[a1].?);
        const s2 = self.get(self.affix_data[a2].?);
        if (s1.len == 0) return a2;
        if (s2.len == 0) return a1;
        if (self.n_affix_data == max_affix_data) return capacityError(self.report, "affix sets");
        var buffer: [2 * flag_bytes + 2]u8 = undefined;
        const joined = if (self.mode == .num)
            std.fmt.bufPrint(&buffer, "{s},{s}", .{ s1, s2 }) catch return capacityError(self.report, "affix sets")
        else
            std.fmt.bufPrint(&buffer, "{s}{s}", .{ s1, s2 }) catch return capacityError(self.report, "affix sets");
        self.affix_data[self.n_affix_data] = try self.add(joined);
        self.n_affix_data += 1;
        return @intCast(self.n_affix_data - 1);
    }

    fn makeCompoundFlags(self: *const Ispell, affix: u32) Error!u8 {
        const set = self.affix_data[affix] orelse return 0;
        return @truncate((try self.compoundFlags(self.get(set))) & ff_compoundflagmask);
    }

    fn sortDictionary(self: *Ispell) Error!void {
        const spells = self.spells[0..self.nspell];
        if (self.use_aliases) {
            for (spells) |*spell| {
                const flag = self.get(spell.flag);
                var affix: i64 = 0;
                if (flag.len != 0) {
                    const parsed = strtol(flag);
                    if (parsed.used == 0 or parsed.overflow) return fail(self.report, "invalid affix alias \"{s}\"", .{flag});
                    if (parsed.value < 0 or parsed.value >= @as(i64, @intCast(self.n_affix_data))) return fail(self.report, "invalid affix alias \"{s}\"", .{flag});
                    if (parsed.used < flag.len) {
                        const c = flag[parsed.used];
                        if (!(c >= '0' and c <= '9') and !isSpace(c)) return fail(self.report, "invalid affix alias \"{s}\"", .{flag});
                    }
                    affix = parsed.value;
                }
                spell.affix = @intCast(affix);
            }
        } else {
            // Count the distinct flag sets, in flag order.
            var sorted: usize = 1;
            while (sorted < spells.len) : (sorted += 1) {
                var at = sorted;
                while (at > 0 and self.spellLessByFlag(spells[at], spells[at - 1])) : (at -= 1) std.mem.swap(Spell, &spells[at], &spells[at - 1]);
            }
            var cur: usize = 0;
            for (spells, 0..) |*spell, index| {
                if (index == 0 or !std.mem.eql(u8, self.get(spell.flag), self.get(self.affix_data[cur].?))) {
                    if (index != 0) cur += 1;
                    if (cur == max_affix_data) return capacityError(self.report, "affix sets");
                    self.affix_data[cur] = spell.flag;
                }
                spell.affix = @intCast(cur);
            }
            self.n_affix_data = if (spells.len == 0) 0 else cur + 1;
        }
        // Sort by word (stable: equal words keep their order) and merge
        // equal words as mkSPNode does.
        var sorted: usize = 1;
        while (sorted < spells.len) : (sorted += 1) {
            var at = sorted;
            while (at > 0 and self.spellLessByWord(spells[at], spells[at - 1])) : (at -= 1) std.mem.swap(Spell, &spells[at], &spells[at - 1]);
        }
        var kept: usize = 0;
        for (spells) |spell| {
            if (spell.word.len == 0) continue;
            if (kept != 0 and std.mem.eql(u8, self.get(spells[kept - 1].word), self.get(spell.word))) {
                const data = &spells[kept - 1];
                var clear_compound_only = false;
                if (data.affix != spell.affix) {
                    clear_compound_only = (ff_compoundonly & data.compoundflag & try self.makeCompoundFlags(spell.affix)) == 0;
                    data.affix = try self.mergeAffix(data.affix, spell.affix);
                }
                data.compoundflag = try self.makeCompoundFlags(data.affix);
                if ((data.compoundflag & ff_compoundonly) != 0 and (data.compoundflag & ff_compoundflag) == 0) data.compoundflag |= ff_compoundflag;
                if (clear_compound_only) data.compoundflag &= ~ff_compoundonly;
                continue;
            }
            var entry = spell;
            entry.compoundflag = try self.makeCompoundFlags(entry.affix);
            if ((entry.compoundflag & ff_compoundonly) != 0 and (entry.compoundflag & ff_compoundflag) == 0) entry.compoundflag |= ff_compoundflag;
            spells[kept] = entry;
            kept += 1;
        }
        self.nspell = kept;
    }

    /// strbcmp: compares from the ends.
    fn backwardOrder(a: []const u8, b: []const u8) std.math.Order {
        var i = a.len;
        var j = b.len;
        while (i > 0 and j > 0) {
            i -= 1;
            j -= 1;
            if (a[i] < b[j]) return .lt;
            if (a[i] > b[j]) return .gt;
        }
        return std.math.order(a.len, b.len);
    }

    /// strbncmp over the last `count` bytes.
    fn backwardOrderN(a: []const u8, b: []const u8, count: usize) std.math.Order {
        var i = a.len;
        var j = b.len;
        var left = count;
        while (i > 0 and j > 0 and left > 0) {
            i -= 1;
            j -= 1;
            if (a[i] < b[j]) return .lt;
            if (a[i] > b[j]) return .gt;
            left -= 1;
        }
        if (left == 0) return .eq;
        return std.math.order(i, j);
    }

    fn affixLess(self: *const Ispell, a: Affix, b: Affix) bool {
        if (a.suffix != b.suffix) return !a.suffix;
        if (!a.suffix) return std.mem.order(u8, self.get(a.repl), self.get(b.repl)) == .lt;
        return backwardOrder(self.get(a.repl), self.get(b.repl)) == .lt;
    }

    fn affixInUse(self: *const Ispell, flag: []const u8) Error!bool {
        for (0..self.n_affix_data) |index| {
            if (try self.flagInUse(index, flag)) return true;
        }
        return false;
    }

    fn sortAffixes(self: *Ispell) Error!void {
        self.first_suffix = self.naffixes;
        if (self.naffixes == 0) return;
        const affixes = self.affixes[0..self.naffixes];
        var sorted: usize = 1;
        while (sorted < affixes.len) : (sorted += 1) {
            var at = sorted;
            while (at > 0 and self.affixLess(affixes[at], affixes[at - 1])) : (at -= 1) std.mem.swap(Affix, &affixes[at], &affixes[at - 1]);
        }
        self.ncompound_affixes = 0;
        for (affixes, 0..) |affix, index| {
            if (affix.suffix and index < self.first_suffix) self.first_suffix = index;
            if ((affix.flagflags & ff_compoundflag) != 0 and affix.repl.len > 0 and try self.affixInUse(self.get(affix.flag))) {
                const n = self.ncompound_affixes;
                if (n == 0 or affix.suffix != self.compound_affixes[n - 1].suffix or
                    backwardOrderN(self.get(self.compound_affixes[n - 1].affix), self.get(affix.repl), self.compound_affixes[n - 1].affix.len) != .eq)
                {
                    self.compound_affixes[n] = .{ .affix = affix.repl, .suffix = affix.suffix };
                    self.ncompound_affixes += 1;
                }
            }
        }
    }

    // -- lookups --

    /// FindWord: the word is in the dictionary with `affixflag` in its
    /// set, allowed in this compound position.
    fn findWord(self: *const Ispell, word: []const u8, affixflag: []const u8, flag_in: u8) Error!bool {
        const flag = flag_in & ff_compoundflagmask;
        if (word.len == 0) return false;
        const spell = self.lookup(word) orelse return false;
        if (flag == 0) {
            if ((spell.compoundflag & ff_compoundonly) != 0) return false;
        } else if ((flag & spell.compoundflag) == 0) return false;
        return self.flagInUse(spell.affix, affixflag);
    }

    fn lookup(self: *const Ispell, word: []const u8) ?*const Spell {
        var low: usize = 0;
        var high = self.nspell;
        while (low < high) {
            const mid = (low + high) / 2;
            switch (std.mem.order(u8, self.get(self.spells[mid].word), word)) {
                .eq => return &self.spells[mid],
                .lt => low = mid + 1,
                .gt => high = mid,
            }
        }
        return null;
    }

    /// The affixes FindAffixes returns next: those whose replacement is
    /// exactly `level` bytes of the word's start (prefixes) or end
    /// (suffixes), in sorted order; `level` then moves past them. Null
    /// when no longer replacement can match.
    fn nextAffixes(self: *const Ispell, word: []const u8, suffix: bool, level: *usize, started: *bool, out: []u16) ?[]const u16 {
        const low: usize = if (suffix) self.first_suffix else 0;
        const high: usize = if (suffix) self.naffixes else self.first_suffix;
        if (!started.*) {
            started.* = true;
            // The void node: affixes without a replacement.
            var count: usize = 0;
            for (low..high) |index| {
                if (self.affixes[index].repl.len == 0) {
                    out[count] = @intCast(index);
                    count += 1;
                }
            }
            if (count != 0) return out[0..count];
        }
        while (level.* < word.len) {
            level.* += 1;
            const length = level.*;
            const part = if (suffix) word[word.len - length ..] else word[0..length];
            var count: usize = 0;
            var longer = false;
            for (low..high) |index| {
                const repl = self.get(self.affixes[index].repl);
                if (repl.len < length) continue;
                const head = if (suffix) repl[repl.len - length ..] else repl[0..length];
                if (!std.mem.eql(u8, head, part)) continue;
                if (repl.len == length) {
                    out[count] = @intCast(index);
                    count += 1;
                } else longer = true;
            }
            if (count != 0) return out[0..count];
            if (!longer) return null;
        }
        return null;
    }

    /// CheckAffix: the word with the affix undone, when it applies.
    fn checkAffix(self: *const Ispell, word: []const u8, affix: *const Affix, flagflags: u8, newword: *[2 * max_norm_len]u8, baselen: ?*usize) Error!?[]const u8 {
        if (flagflags == 0) {
            if ((affix.flagflags & ff_compoundonly) != 0) return null;
        } else if ((flagflags & ff_compoundbegin) != 0) {
            if ((affix.flagflags & ff_compoundforbidflag) != 0) return null;
            if ((affix.flagflags & ff_compoundbegin) == 0 and affix.suffix) return null;
        } else if ((flagflags & ff_compoundmiddle) != 0) {
            if ((affix.flagflags & ff_compoundmiddle) == 0 or (affix.flagflags & ff_compoundforbidflag) != 0) return null;
        } else if ((flagflags & ff_compoundlast) != 0) {
            if ((affix.flagflags & ff_compoundforbidflag) != 0) return null;
            if ((affix.flagflags & ff_compoundlast) == 0 and !affix.suffix) return null;
        }
        const replen = affix.repl.len;
        if (word.len < replen) return null;
        const keeplen = word.len - replen;
        const find = self.get(affix.find);
        if (keeplen + find.len >= 2 * max_norm_len) return null;
        var len: usize = 0;
        if (affix.suffix) {
            @memcpy(newword[0..keeplen], word[0..keeplen]);
            @memcpy(newword[keeplen..][0..find.len], find);
            len = keeplen + find.len;
            if (baselen) |base| base.* = keeplen;
        } else {
            if (baselen) |base| if (base.* + find.len <= replen) return null;
            @memcpy(newword[0..find.len], find);
            @memcpy(newword[find.len..][0 .. word.len - replen], word[replen..]);
            len = find.len + word.len - replen;
        }
        const result = newword[0..len];
        if (affix.simple) return result;
        const mask = self.get(affix.mask);
        if (affix.regis) return if (regisMatch(mask, affix.suffix, result)) result else null;
        var pattern: [flag_bytes + 2]u8 = undefined;
        const built = regexPattern(mask, affix.suffix, &pattern) orelse return null;
        var matcher: regex.Matcher(64, 2 * max_norm_len) = .{};
        try matcher.compile(built, .{}, 64);
        return if (try matcher.search(result, null)) result else null;
    }

    const Forms = struct {
        pool: Pool(8192) = .{},
        items: [max_norm]Str = undefined,
        count: usize = 0,

        /// addToResult: skips a repeat of the last form.
        fn add(self: *Forms, word: []const u8) Error!void {
            if (self.count >= max_norm - 1) return;
            if (self.count != 0 and std.mem.eql(u8, self.pool.get(self.items[self.count - 1]), word)) return;
            self.items[self.count] = try self.pool.add(word);
            self.count += 1;
        }

        fn get(self: *const Forms, index: usize) []const u8 {
            return self.pool.get(self.items[index]);
        }
    };

    /// NormalizeSubWord: the dictionary forms of `word` (prefixes, then
    /// suffixes with prefixes after them).
    fn normalizeSubWord(self: *const Ispell, word: []const u8, flag: u8, forms: *Forms) Error!void {
        forms.count = 0;
        forms.pool.used = 0;
        if (word.len > max_norm_len) return;
        var newword: [2 * max_norm_len]u8 = undefined;
        var pnewword: [2 * max_norm_len]u8 = undefined;
        var group: [max_affixes]u16 = undefined;
        if (try self.findWord(word, "", flag)) try forms.add(word);
        // Prefixes alone.
        {
            var level: usize = 0;
            var started = false;
            while (self.nextAffixes(word, false, &level, &started, &group)) |prefixes| {
                for (prefixes) |index| {
                    const affix = &self.affixes[index];
                    if (try self.checkAffix(word, affix, flag, &newword, null)) |candidate| {
                        if (try self.findWord(candidate, self.get(affix.flag), flag)) try forms.add(candidate);
                    }
                }
            }
        }
        // Suffixes, then prefixes on what remains.
        var slevel: usize = 0;
        var sstarted = false;
        var sgroup: [max_affixes]u16 = undefined;
        while (self.nextAffixes(word, true, &slevel, &sstarted, &sgroup)) |suffixes| {
            for (suffixes) |sindex| {
                const suffix = &self.affixes[sindex];
                var baselen: usize = 0;
                const candidate = (try self.checkAffix(word, suffix, flag, &newword, &baselen)) orelse continue;
                if (try self.findWord(candidate, self.get(suffix.flag), flag)) try forms.add(candidate);
                var stripped: [2 * max_norm_len]u8 = undefined;
                const swrd = stripped[0..candidate.len];
                @memcpy(swrd, candidate);
                var plevel: usize = 0;
                var pstarted = false;
                while (self.nextAffixes(swrd, false, &plevel, &pstarted, &group)) |prefixes| {
                    for (prefixes) |pindex| {
                        const prefix = &self.affixes[pindex];
                        const both = (try self.checkAffix(swrd, prefix, flag, &pnewword, &baselen)) orelse continue;
                        const ff = if ((prefix.flagflags & suffix.flagflags & ff_crossproduct) != 0) "" else self.get(prefix.flag);
                        if (try self.findWord(both, ff, flag)) try forms.add(both);
                    }
                }
            }
        }
    }

    // -- compound words (SplitToVariants) --

    const max_stems = 32;
    const max_variants = 256;
    const Variant = struct { stems: [max_stems]Str = undefined, count: usize = 0 };
    const Variants = struct {
        pool: Pool(16384) = .{},
        items: [max_variants]Variant = undefined,
        count: usize = 0,
        report: ?*messages.Report = null,

        fn new(self: *Variants, from: ?*const Variant) Error!usize {
            if (self.count == max_variants) return capacityError(self.report, "compound word");
            self.items[self.count] = if (from) |v| v.* else .{};
            self.count += 1;
            return self.count - 1;
        }

        fn addStem(self: *Variants, variant: *Variant, word: []const u8) Error!void {
            if (variant.count == max_stems) return capacityError(self.report, "compound word");
            variant.stems[variant.count] = self.pool.add(word) catch return capacityError(self.report, "compound word");
            variant.count += 1;
        }
    };

    /// A dictionary trie node (SPNode): the words in [low, high) share
    /// their first `depth` bytes.
    const Node = struct { low: usize, high: usize, depth: usize };

    fn root(self: *const Ispell) ?Node {
        for (self.spells[0..self.nspell]) |spell| if (spell.word.len > 0) return .{ .low = 0, .high = self.nspell, .depth = 0 };
        return null;
    }

    const Child = struct { node: ?Node, isword: bool, compoundflag: u8 };

    /// The child of `node` for byte `c` (null when no word continues so).
    fn child(self: *const Ispell, node: Node, c: u8) ?Child {
        var low: ?usize = null;
        var high: usize = node.low;
        for (node.low..node.high) |index| {
            const word = self.get(self.spells[index].word);
            if (word.len <= node.depth) continue;
            if (word[node.depth] == c) {
                if (low == null) low = index;
                high = index + 1;
            }
        }
        const first = low orelse return null;
        var result: Child = .{ .node = null, .isword = false, .compoundflag = 0 };
        for (first..high) |index| {
            const spell = &self.spells[index];
            if (spell.word.len == node.depth + 1) {
                result.isword = true;
                result.compoundflag = spell.compoundflag;
            } else if (spell.word.len > node.depth + 1) {
                result.node = .{ .low = first, .high = high, .depth = node.depth + 1 };
            }
        }
        return result;
    }

    /// CheckCompoundAffixes from compound affix `at.*` on.
    fn checkCompoundAffixes(self: *const Ispell, at: *usize, word: []const u8, in_place: bool) i64 {
        while (at.* < self.ncompound_affixes) {
            const entry = self.compound_affixes[at.*];
            const affix = self.get(entry.affix);
            at.* += 1;
            if (word.len > affix.len) {
                if (in_place) {
                    if (std.mem.startsWith(u8, word, affix)) return if (entry.suffix) @intCast(affix.len) else 0;
                } else if (std.mem.indexOf(u8, word, affix)) |begin| {
                    return if (entry.suffix) @intCast(affix.len + begin) else 0;
                }
            }
        }
        return -1;
    }

    fn splitToVariants(self: *const Ispell, snode: ?Node, orig: ?*const Variant, word: []const u8, startpos_in: usize, minpos: i64, out: *Variants, depth: usize) Error!void {
        if (depth > max_norm_len * 2) return error.StatementTooComplex;
        var startpos = startpos_in;
        var node: ?Node = if (snode) |n| n else self.root();
        var level: usize = if (snode != null) @intCast(minpos) else startpos;
        var notprobed: [max_norm_len * 4]bool = @splat(true);
        const head = try out.new(orig);
        var compoundflag: u8 = 0;
        while (level < word.len) {
            // A word with an epenthetic or compound affix.
            var caff: usize = 0;
            while (level > startpos) {
                const found = self.checkCompoundAffixes(&caff, word[level..], node != null);
                if (found < 0) break;
                const lenaff: usize = level - startpos + @as(usize, @intCast(found));
                if (lenaff == 0 or !notprobed[startpos + lenaff - 1]) continue;
                if (@as(i64, @intCast(level + lenaff)) - 1 <= minpos) continue;
                if (lenaff >= max_norm_len) continue;
                const buf = word[startpos..][0..lenaff];
                compoundflag = if (level == 0) ff_compoundbegin else if (level == word.len - 1) ff_compoundlast else ff_compoundmiddle;
                var forms: Forms = .{};
                try self.normalizeSubWord(buf, compoundflag, &forms);
                if (forms.count != 0) {
                    notprobed[startpos + lenaff - 1] = false;
                    var new: Variant = out.items[head];
                    for (0..forms.count) |index| try out.addStem(&new, forms.get(index));
                    try self.splitToVariants(null, &new, word, startpos + lenaff, @intCast(startpos + lenaff), out, depth + 1);
                }
            }
            const current = node orelse break;
            if (self.child(current, word[level])) |found| {
                compoundflag = if (startpos == 0) ff_compoundbegin else if (level == word.len - 1) ff_compoundlast else ff_compoundmiddle;
                if (found.isword and (found.compoundflag & compoundflag) != 0 and notprobed[level]) {
                    if (@as(i64, @intCast(level)) > minpos) {
                        if (word.len == level + 1) {
                            try out.addStem(&out.items[head], word[startpos..]);
                            return;
                        }
                        // Look for a longer word at the same point too.
                        try self.splitToVariants(current, &out.items[head], word, startpos, @intCast(level), out, depth + 1);
                        level += 1;
                        try out.addStem(&out.items[head], word[startpos..level]);
                        node = self.root();
                        startpos = level;
                        continue;
                    }
                }
                node = found.node;
            } else node = null;
            level += 1;
        }
        try out.addStem(&out.items[head], word[startpos..]);
    }

    /// NINormalizeWord.
    fn normalizeWord(self: *const Ispell, word: []const u8, result: *Lexemes) Error!void {
        result.reset();
        var nvariant: u16 = 1;
        var forms: Forms = .{};
        try self.normalizeSubWord(word, 0, &forms);
        for (0..forms.count) |index| {
            try result.add(forms.get(index), nvariant, 0);
            nvariant +%= 1;
        }
        if (!self.usecompound or word.len > max_norm_len * 4) return;
        var variants: Variants = .{ .report = self.report };
        try self.splitToVariants(null, null, word, 0, -1, &variants, 0);
        for (variants.items[0..variants.count]) |*variant| {
            if (variant.count <= 1) continue;
            var sub: Forms = .{};
            try self.normalizeSubWord(variants.pool.get(variant.stems[variant.count - 1]), ff_compoundlast, &sub);
            for (0..sub.count) |form| {
                for (variant.stems[0 .. variant.count - 1]) |stem| try result.add(variants.pool.get(stem), nvariant, 0);
                try result.add(sub.get(form), nvariant, 0);
                nvariant +%= 1;
            }
        }
    }

    /// dispell_lexize.
    fn lexize(self: *const Ispell, input: []const u8, out: *Lexemes) Error!bool {
        if (input.len == 0) return false;
        var buffer: [max_strlen * 4 + 8]u8 = undefined;
        const word = try lower(input, &buffer);
        var all: Lexemes = .{};
        try self.normalizeWord(word, &all);
        if (all.count == 0) return false;
        out.reset();
        for (0..all.count) |index| {
            const item = all.items[index];
            const text = all.text(index);
            if (self.stop.contains(text)) continue;
            try out.add(text, item.nvariant, item.flags);
        }
        return true;
    }
};

const Long = struct { value: i64 = 0, used: usize = 0, overflow: bool = false };

/// strtol(s, &end, 10).
fn strtol(text: []const u8) Long {
    var at: usize = 0;
    while (at < text.len and isSpace(text[at])) at += 1;
    var negative = false;
    if (at < text.len and (text[at] == '+' or text[at] == '-')) {
        negative = text[at] == '-';
        at += 1;
    }
    const digits = at;
    var value: i64 = 0;
    var overflow = false;
    while (at < text.len and text[at] >= '0' and text[at] <= '9') : (at += 1) {
        const step = @mulWithOverflow(value, 10);
        const sum = @addWithOverflow(step[0], @as(i64, text[at] - '0'));
        if (step[1] != 0 or sum[1] != 0) overflow = true;
        value = sum[0];
    }
    if (at == digits) return .{};
    return .{ .value = if (negative) -value else value, .used = at, .overflow = overflow };
}

/// RS_isRegis: letters and [..] / [^..] classes only.
fn isRegis(mask: []const u8) bool {
    const State = enum { wait, oneof, oneof_in, noneof };
    var state: State = .wait;
    var at: usize = 0;
    while (at < mask.len) : (at += charLen(mask, at)) {
        const c = mask[at];
        switch (state) {
            .wait => {
                if (isAlpha(mask, at)) {} else if (c == '[') state = .oneof else return false;
            },
            .oneof => {
                if (c == '^') state = .noneof else if (isAlpha(mask, at)) state = .oneof_in else return false;
            },
            .oneof_in, .noneof => {
                if (isAlpha(mask, at)) {} else if (c == ']') state = .wait else return false;
            },
        }
    }
    return state == .wait;
}

/// RS_execute: the mask's characters against the word's start (prefix)
/// or end (suffix).
fn regisMatch(mask: []const u8, suffix: bool, word: []const u8) bool {
    // Count the mask's positions and the word's characters.
    var positions: usize = 0;
    var at: usize = 0;
    while (at < mask.len) {
        if (mask[at] == '[') {
            while (at < mask.len and mask[at] != ']') at += 1;
            at += 1;
        } else at += charLen(mask, at);
        positions += 1;
    }
    var chars: usize = 0;
    at = 0;
    while (at < word.len) : (at += charLen(word, at)) chars += 1;
    if (chars < positions) return false;
    var cursor: usize = 0;
    if (suffix) {
        var skip = chars - positions;
        while (skip > 0) : (skip -= 1) cursor += charLen(word, cursor);
    }
    at = 0;
    while (at < mask.len) {
        const width = charLen(word, cursor);
        const c = word[cursor..][0..width];
        if (mask[at] == '[') {
            at += 1;
            var negate = false;
            if (at < mask.len and mask[at] == '^') {
                negate = true;
                at += 1;
            }
            const start = at;
            while (at < mask.len and mask[at] != ']') at += 1;
            const set = mask[start..at];
            at += 1;
            const found = containsChar(set, c);
            if (found == negate) return false;
        } else {
            const mw = charLen(mask, at);
            if (!std.mem.eql(u8, mask[at..][0..mw], c)) return false;
            at += mw;
        }
        cursor += width;
    }
    return true;
}

fn containsChar(set: []const u8, c: []const u8) bool {
    var at: usize = 0;
    while (at < set.len) {
        const width = charLen(set, at);
        if (std.mem.eql(u8, set[at..][0..width], c)) return true;
        at += width;
    }
    return false;
}

/// mask$ for a suffix, ^mask for a prefix.
fn regexPattern(mask: []const u8, suffix: bool, out: []u8) ?[]const u8 {
    if (mask.len + 1 > out.len) return null;
    if (suffix) {
        @memcpy(out[0..mask.len], mask);
        out[mask.len] = '$';
    } else {
        out[0] = '^';
        @memcpy(out[1..][0..mask.len], mask);
    }
    return out[0 .. mask.len + 1];
}

// ---- thesaurus (dict_thesaurus.c) --------------------------------------------------

const dt_useasis: u16 = 0x1000;
const max_the_words = 1024;
const max_the_infos = 2048;
const max_the_subst = 512;
const max_the_res = 2048;

const Thesaurus = struct {
    pool: Pool(32768) = .{},
    sub: u32 = 0,
    /// TheLexeme: a sample word (null: the stop-word marker) and its
    /// LexemeInfo list.
    words: [max_the_words]struct { lexeme: ?Str, entries: u32 } = undefined,
    nwords: usize = 0,
    infos: [max_the_infos]struct { idsubst: u32 = 0, posinsubst: u16 = 0, tnvariant: u16 = 0, nextentry: u32 = none, nextvariant: u32 = none } = undefined,
    ninfos: usize = 0,
    /// TheSubstitute: the last sample position and the result lexemes.
    subst: [max_the_subst]struct { lastlexeme: u16 = 0, res_start: u32 = 0, res_len: u32 = 0 } = undefined,
    nsubst: usize = 0,
    res: [max_the_res]struct { lexeme: Str = .{}, nvariant: u16 = 0, flags: u16 = 0 } = undefined,
    nres: usize = 0,
    report: ?*messages.Report = null,

    fn newInfo(self: *Thesaurus) Error!u32 {
        if (self.ninfos == max_the_infos) return capacityError(self.report, "thesaurus file");
        self.infos[self.ninfos] = .{};
        self.ninfos += 1;
        return @intCast(self.ninfos - 1);
    }

    fn init(self: *Thesaurus, registry: *Registry, options: []const Option, file: *File) Error!void {
        const catalog = &registry.catalog;
        self.report = catalog.report;
        var subname: ?[]const u8 = null;
        var loaded = false;
        // The raw entries: sample words, then substitutes.
        var raw_words: [max_the_words]struct { lexeme: Str, idsubst: u32, posinsubst: u16 } = undefined;
        var nraw: usize = 0;
        var raw_res: [max_the_res]struct { lexeme: Str, nwrd: u16, useasis: bool, idsubst: u32 } = undefined;
        var nraw_res: usize = 0;
        for (options) |*option| {
            if (std.mem.eql(u8, option.key, "dictfile")) {
                if (loaded) return invalid(catalog.report, "multiple DictFile parameters", .{});
                const text = try catalog.read(catalog.ptr, option.value, "ths", .thesaurus, &file.bytes);
                var lines: Lines = .{ .text = text };
                var idsubst: u32 = 0;
                while (lines.next()) |line| {
                    var at: usize = 0;
                    while (at < line.len and isSpace(line[at])) at += charLen(line, at);
                    if (at >= line.len or line[at] == '#' or line[at] == '\n' or line[at] == '\r') continue;
                    const State = enum { waitlex, inlex, waitsubs, insubs };
                    var state: State = .waitlex;
                    var begin: usize = 0;
                    var posinsubst: u32 = 0;
                    var nwrd: u32 = 0;
                    var useasis = false;
                    while (at < line.len) : (at += charLen(line, at)) {
                        const c = line[at];
                        switch (state) {
                            .waitlex => {
                                if (c == ':') {
                                    if (posinsubst == 0) return fail(self.report, "unexpected delimiter", .{});
                                    state = .waitsubs;
                                } else if (!isSpace(c)) {
                                    begin = at;
                                    state = .inlex;
                                }
                            },
                            .inlex => {
                                if (c == ':' or isSpace(c)) {
                                    if (nraw == max_the_words) return capacityError(self.report, "thesaurus file");
                                    raw_words[nraw] = .{ .lexeme = self.pool.add(line[begin..at]) catch return capacityError(self.report, "thesaurus file"), .idsubst = idsubst, .posinsubst = @truncate(posinsubst) };
                                    nraw += 1;
                                    posinsubst += 1;
                                    state = if (c == ':') .waitsubs else .waitlex;
                                }
                            },
                            .waitsubs => {
                                if (c == '*') {
                                    useasis = true;
                                    state = .insubs;
                                    begin = at + 1;
                                } else if (c == '\\') {
                                    useasis = false;
                                    state = .insubs;
                                    begin = at + 1;
                                } else if (!isSpace(c)) {
                                    useasis = false;
                                    begin = at;
                                    state = .insubs;
                                }
                            },
                            .insubs => {
                                if (isSpace(c)) {
                                    if (at == begin) return fail(self.report, "unexpected end of line or lexeme", .{});
                                    if (nraw_res == max_the_res) return capacityError(self.report, "thesaurus file");
                                    raw_res[nraw_res] = .{ .lexeme = self.pool.add(line[begin..at]) catch return capacityError(self.report, "thesaurus file"), .nwrd = @truncate(nwrd), .useasis = useasis, .idsubst = idsubst };
                                    nraw_res += 1;
                                    nwrd += 1;
                                    state = .waitsubs;
                                }
                            },
                        }
                    }
                    if (state == .insubs) {
                        if (at == begin) return fail(self.report, "unexpected end of line or lexeme", .{});
                        if (nraw_res == max_the_res) return capacityError(self.report, "thesaurus file");
                        raw_res[nraw_res] = .{ .lexeme = self.pool.add(line[begin..@min(at, line.len)]) catch return capacityError(self.report, "thesaurus file"), .nwrd = @truncate(nwrd), .useasis = useasis, .idsubst = idsubst };
                        nraw_res += 1;
                        nwrd += 1;
                    }
                    if (idsubst == max_the_subst) return capacityError(self.report, "thesaurus file");
                    self.subst[idsubst] = .{ .lastlexeme = @truncate(posinsubst -% 1) };
                    idsubst += 1;
                    if (nwrd == 0 or posinsubst == 0) return fail(self.report, "unexpected end of line", .{});
                    if (nwrd > 0xffff or posinsubst > 0xffff) return fail(self.report, "too many lexemes in thesaurus entry", .{});
                }
                self.nsubst = idsubst;
                loaded = true;
            } else if (std.mem.eql(u8, option.key, "dictionary")) {
                if (subname != null) return invalid(catalog.report, "multiple Dictionary parameters", .{});
                subname = option.value;
            } else return invalid(catalog.report, "unrecognized Thesaurus parameter: \"{s}\"", .{option.key});
        }
        if (!loaded) return invalid(catalog.report, "missing DictFile parameter", .{});
        const name = subname orelse return invalid(catalog.report, "missing Dictionary parameter", .{});
        self.sub = (try catalog.dictionary_oid(catalog.ptr, name, true)) orelse return error.UndefinedObject;

        // compileTheLexeme: every sample word through the subdictionary.
        var lexized: Lexemes = .{};
        for (raw_words[0..nraw]) |raw| {
            const text = self.pool.get(raw.lexeme);
            if (std.mem.eql(u8, text, "?")) {
                try self.addCompiled(null, raw.idsubst, raw.posinsubst, 1);
                continue;
            }
            const known = try registry.lexize(self.sub, text, null, &lexized);
            if (!known) return fail(self.report, "thesaurus sample word \"{s}\" isn't recognized by subdictionary (rule {d})", .{ text, raw.idsubst + 1 });
            if (lexized.count == 0) {
                if (self.report) |r| _ = r.begin(error.InvalidParameterValue).message("thesaurus sample word \"{s}\" is a stop word (rule {d})", .{ text, raw.idsubst + 1 })
                    .hint("Use \"?\" to represent a stop word within a sample phrase.", .{}).state("F0000");
                return error.InvalidParameterValue;
            }
            var at: usize = 0;
            while (at < lexized.count) {
                const curvar = lexized.items[at].nvariant;
                var tnvar: u16 = 1;
                var rem = at + 1;
                while (rem < lexized.count and lexized.items[rem].nvariant == lexized.items[rem - 1].nvariant) : (rem += 1) tnvar += 1;
                rem = at;
                while (rem < lexized.count and lexized.items[rem].nvariant == curvar) : (rem += 1) {
                    const copy = self.pool.add(lexized.text(rem)) catch return capacityError(self.report, "thesaurus file");
                    try self.addCompiled(copy, raw.idsubst, raw.posinsubst, tnvar);
                }
                at = rem;
            }
        }
        try self.sortWords();

        // compileTheSubstitute: every substitute word through the
        // subdictionary unless marked as is.
        var at: usize = 0;
        for (0..self.nsubst) |index| {
            const start = self.nres;
            while (at < nraw_res and raw_res[at].idsubst == index) : (at += 1) {
                const raw = raw_res[at];
                const text = self.pool.get(raw.lexeme);
                var one: Lexemes = .{};
                if (raw.useasis) {
                    try one.add(text, raw.nwrd, 0);
                } else {
                    const known = try registry.lexize(self.sub, text, null, &one);
                    if (!known) return fail(self.report, "thesaurus substitute word \"{s}\" isn't recognized by subdictionary (rule {d})", .{ text, index + 1 });
                    if (one.count == 0) return fail(self.report, "thesaurus substitute word \"{s}\" is a stop word (rule {d})", .{ text, index + 1 });
                }
                const toset: ?usize = if (self.nres != start) self.nres else null;
                for (0..one.count) |item| {
                    if (self.nres == max_the_res) return capacityError(self.report, "thesaurus file");
                    self.res[self.nres] = .{ .lexeme = self.pool.add(one.text(item)) catch return capacityError(self.report, "thesaurus file"), .nvariant = one.items[item].nvariant, .flags = one.items[item].flags };
                    self.nres += 1;
                }
                if (toset) |position| if (position > start) {
                    self.res[position].flags |= flag_addpos;
                };
            }
            if (self.nres == start) return fail(self.report, "thesaurus substitute phrase is empty (rule {d})", .{index + 1});
            self.subst[index].res_start = @intCast(start);
            self.subst[index].res_len = @intCast(self.nres - start);
        }
    }

    fn addCompiled(self: *Thesaurus, lexeme: ?Str, idsubst: u32, posinsubst: u16, tnvariant: u16) Error!void {
        if (self.nwords == max_the_words) return capacityError(self.report, "thesaurus file");
        const entry = try self.newInfo();
        self.infos[entry] = .{ .idsubst = idsubst, .posinsubst = posinsubst, .tnvariant = if (lexeme != null) tnvariant else 1 };
        self.words[self.nwords] = .{ .lexeme = lexeme, .entries = entry };
        self.nwords += 1;
    }

    fn lexemeOrder(self: *const Thesaurus, a: ?Str, b: ?Str) std.math.Order {
        const x = a orelse return if (b == null) .eq else .gt;
        const y = b orelse return .lt;
        return std.mem.order(u8, self.pool.get(x), self.pool.get(y));
    }

    fn infoOrder(self: *const Thesaurus, a: u32, b: u32) std.math.Order {
        if (a == none or b == none) return .eq;
        const x = self.infos[a];
        const y = self.infos[b];
        if (x.idsubst != y.idsubst) return std.math.order(x.idsubst, y.idsubst);
        if (x.posinsubst != y.posinsubst) return std.math.order(x.posinsubst, y.posinsubst);
        return std.math.order(x.tnvariant, y.tnvariant);
    }

    /// cmpTheLexeme sort, then the uniq that chains equal words' entries.
    fn sortWords(self: *Thesaurus) Error!void {
        if (self.nwords <= 1) return;
        const words = self.words[0..self.nwords];
        var sorted: usize = 1;
        while (sorted < words.len) : (sorted += 1) {
            var at = sorted;
            while (at > 0) : (at -= 1) {
                var order = self.lexemeOrder(words[at].lexeme, words[at - 1].lexeme);
                if (order == .eq) order = self.infoOrder(words[at - 1].entries, words[at].entries);
                if (order != .lt) break;
                std.mem.swap(@TypeOf(words[0]), &words[at], &words[at - 1]);
            }
        }
        var kept: usize = 0;
        for (1..words.len) |index| {
            const current = words[index];
            if (self.lexemeOrder(current.lexeme, words[kept].lexeme) == .eq) {
                if (self.infoOrder(current.entries, words[kept].entries) != .eq) {
                    self.infos[current.entries].nextentry = words[kept].entries;
                    words[kept].entries = current.entries;
                }
            } else {
                kept += 1;
                words[kept] = current;
            }
        }
        self.nwords = kept + 1;
    }

    fn find(self: *const Thesaurus, lexeme: ?[]const u8) u32 {
        var low: usize = 0;
        var high = self.nwords;
        while (low < high) {
            const mid = (low + high) / 2;
            const stored = self.words[mid].lexeme;
            const order: std.math.Order = if (lexeme) |text| (if (stored) |s| std.mem.order(u8, self.pool.get(s), text) else .gt) else (if (stored == null) .eq else .lt);
            switch (order) {
                .eq => return self.words[mid].entries,
                .lt => low = mid + 1,
                .gt => high = mid,
            }
        }
        return none;
    }

    fn matchIdSubst(self: *const Thesaurus, stored_in: u32, idsubst: u32) bool {
        var stored = stored_in;
        if (stored == none) return true;
        while (stored != none) : (stored = self.infos[stored].nextvariant) {
            if (self.infos[stored].idsubst == idsubst) return true;
        }
        return false;
    }

    fn findVariant(self: *Thesaurus, in_start: u32, stored: u32, curpos: u16, newin: []u32) u32 {
        var in = in_start;
        while (true) {
            var ptr = newin[0];
            var i: usize = 0;
            while (i < newin.len) {
                while (newin[i] != none and self.infos[newin[i]].idsubst < self.infos[ptr].idsubst) newin[i] = self.infos[newin[i]].nextentry;
                if (newin[i] == none) return in;
                if (self.infos[newin[i]].idsubst > self.infos[ptr].idsubst) {
                    ptr = newin[i];
                    i = 0;
                    continue;
                }
                while (self.infos[newin[i]].idsubst == self.infos[ptr].idsubst) {
                    if (self.infos[newin[i]].posinsubst == curpos and self.infos[newin[i]].tnvariant == newin.len) {
                        ptr = newin[i];
                        break;
                    }
                    newin[i] = self.infos[newin[i]].nextentry;
                    if (newin[i] == none) return in;
                }
                if (self.infos[newin[i]].idsubst != self.infos[ptr].idsubst) {
                    ptr = newin[i];
                    i = 0;
                    continue;
                }
                i += 1;
            }
            if (self.matchIdSubst(stored, self.infos[ptr].idsubst) and (in == none or !self.matchIdSubst(in, self.infos[ptr].idsubst))) {
                self.infos[ptr].nextvariant = in;
                in = ptr;
            }
            for (newin) |*entry| entry.* = self.infos[entry.*].nextentry;
        }
    }

    fn checkMatch(self: *const Thesaurus, info_in: u32, curpos: u16, moreres: *bool, out: *Lexemes) Error!bool {
        moreres.* = false;
        var found_info = info_in;
        while (found_info != none) {
            const entry = self.infos[found_info];
            if (entry.nextvariant != none) moreres.* = true;
            const subst = self.subst[entry.idsubst];
            if (subst.lastlexeme == curpos) {
                out.reset();
                for (self.res[subst.res_start..][0..subst.res_len]) |res| try out.add(self.pool.get(res.lexeme), res.nvariant, res.flags);
                return true;
            }
            found_info = entry.nextvariant;
        }
        return false;
    }

    /// thesaurus_lexize.
    fn lexize(self: *Thesaurus, registry: *Registry, word: []const u8, state_in: ?*SubState, out: *Lexemes) Error!bool {
        const state = state_in orelse {
            if (self.report) |r| _ = r.begin(error.InternalError).message("forbidden call of thesaurus or nested call", .{});
            return error.InternalError;
        };
        if (state.isend) return false;
        const stored = state.private;
        var curpos: u16 = 0;
        if (stored != none) curpos = self.infos[stored].posinsubst + 1;
        var res: Lexemes = .{};
        const known = try registry.lexize(self.sub, word, null, &res);
        var found_info: u32 = none;
        if (known and res.count != 0) {
            var at: usize = 0;
            while (at < res.count) {
                const nv = res.items[at].nvariant;
                const base = at;
                while (at < res.count and res.items[at].nvariant == nv) at += 1;
                var infos: [max_lexemes]u32 = undefined;
                var complete = true;
                for (base..at, 0..) |index, slot| {
                    infos[slot] = self.find(res.text(index));
                    if (infos[slot] == none) {
                        complete = false;
                        break;
                    }
                }
                if (!complete) continue;
                found_info = self.findVariant(found_info, stored, curpos, infos[0 .. at - base]);
            }
        } else if (known) {
            var infos = [1]u32{self.find(null)};
            if (infos[0] != none) found_info = self.findVariant(none, stored, curpos, &infos);
        }
        state.private = found_info;
        if (found_info == none) {
            state.getnext = false;
            return false;
        }
        var moreres = false;
        if (try self.checkMatch(found_info, curpos, &moreres, out)) {
            state.getnext = moreres;
            return true;
        }
        state.getnext = true;
        return false;
    }
};

// ---- loaded dictionaries --------------------------------------------------------

pub const Loaded = struct {
    oid: u32 = 0,
    data: union(enum) {
        simple: Simple,
        synonym: Synonym,
        ispell: Ispell,
        thesaurus: Thesaurus,
        english: void,
    } = .{ .english = {} },
};

/// The dictionaries one statement has loaded (a few at once: a
/// configuration's chain and a thesaurus' subdictionary).
pub const max_loaded = 3;
pub const Registry = struct {
    catalog: Catalog,
    slots: [max_loaded]Loaded = undefined,
    count: usize = 0,

    /// The loaded dictionary `oid` (read now when it is not).
    fn get(self: *Registry, oid: u32) Error!*Loaded {
        for (self.slots[0..self.count]) |*slot| if (slot.oid == oid) return slot;
        var definition: Definition = .{};
        if (!try self.catalog.dictionary(self.catalog.ptr, oid, &definition)) {
            if (self.catalog.report) |r| _ = r.begin(error.UndefinedObject).message("cache lookup failed for text search dictionary {d}", .{oid});
            return error.UndefinedObject;
        }
        if (self.count == max_loaded) {
            if (self.catalog.report) |r| _ = r.begin(error.ProgramLimitExceeded).message("a statement can use at most {d} text search dictionaries of its own on this server (capacity)", .{max_loaded});
            return error.ProgramLimitExceeded;
        }
        const slot = &self.slots[self.count];
        self.count += 1;
        errdefer self.count -= 1;
        slot.oid = oid;
        try self.load(slot, definition.template, definition.optionText());
        return slot;
    }

    fn load(self: *Registry, slot: *Loaded, template: Template, option_text: []const u8) Error!void {
        var options: [max_options]Option = undefined;
        var storage: [options_bytes]u8 = undefined;
        const count = try parseOptions(option_text, &options, &storage);
        var file: File = undefined;
        switch (template) {
            .simple => {
                slot.data = .{ .simple = .{} };
                try slot.data.simple.init(&self.catalog, options[0..count], &file);
            },
            .synonym => {
                slot.data = .{ .synonym = .{} };
                try slot.data.synonym.init(&self.catalog, options[0..count], &file);
            },
            .ispell => {
                slot.data = .{ .ispell = .{} };
                try slot.data.ispell.init(&self.catalog, options[0..count], &file);
            },
            .thesaurus => {
                slot.data = .{ .thesaurus = .{} };
                try slot.data.thesaurus.init(self, options[0..count], &file);
            },
            .snowball => slot.data = .{ .english = {} },
        }
    }

    /// A dictionary's lexize: false for NULL (the word is not known),
    /// true with the lexemes (none for a stop word).
    pub fn lexize(self: *Registry, oid: u32, word: []const u8, state: ?*SubState, out: *Lexemes) Error!bool {
        if (oid == simple_dictionary_oid) {
            const simple: Simple = .{};
            return simple.lexize(word, out);
        }
        if (oid == english_stem_oid) return englishLexize(word, out);
        const slot = try self.get(oid);
        return switch (slot.data) {
            .simple => |*d| d.lexize(word, out),
            .synonym => |*d| d.lexize(word, out),
            .ispell => |*d| d.lexize(word, out),
            .thesaurus => |*d| d.lexize(self, word, state, out),
            .english => englishLexize(word, out),
        };
    }

    /// ts_lexize: one word, a second call with isend when the dictionary
    /// asks for more.
    pub fn lexizeOnce(self: *Registry, oid: u32, word: []const u8, out: *Lexemes) Error!bool {
        var state: SubState = .{};
        var known = try self.lexize(oid, word, &state, out);
        if (state.getnext) {
            state.isend = true;
            var more: Lexemes = .{};
            if (try self.lexize(oid, word, &state, &more)) {
                out.copyFrom(&more);
                known = true;
            }
        }
        return known;
    }
};

/// verify_dictoptions: the template's init over the options (the
/// dictionary is thrown away).
pub fn verify(catalog: Catalog, template: Template, option_text: []const u8) Error!void {
    var registry: Registry = .{ .catalog = catalog };
    var slot: Loaded = .{};
    try registry.load(&slot, template, option_text);
}

// ---- parsing a document (ts_parse.c) ----------------------------------------------

/// A lexeme of a parsed document (ParsedWord).
pub const Word = struct { text: []const u8, position: usize, nvariant: u16, prefix: bool };

const max_queue = 256;

/// LexizeData: the tokens waiting for a dictionary (`towork`), the
/// multi-word dictionary asking for more, and its tentative result.
const Lexizer = struct {
    mapping: *const Mapping,
    registry: *Registry,
    types: [max_queue]u8 = undefined,
    lemms: [max_queue][]const u8 = undefined,
    head: usize = 0,
    tail: usize = 0,
    cur_dict: u32 = 0,
    pos_dict: usize = 0,
    state: SubState = .{},
    cur_sub: ?usize = null,
    last_res: ?usize = null,
    tmp: Lexemes = .{},
    has_tmp: bool = false,
    res: Lexemes = .{},

    fn add(self: *Lexizer, kind: u8, lemm: []const u8) Error!void {
        if (self.tail - self.head == max_queue) return error.StatementTooComplex;
        self.types[self.tail % max_queue] = kind;
        self.lemms[self.tail % max_queue] = lemm;
        self.cur_sub = self.tail;
        self.tail += 1;
    }

    fn next(self: *const Lexizer, at: usize) ?usize {
        return if (at + 1 < self.tail) at + 1 else null;
    }

    fn removeHead(self: *Lexizer) void {
        if (self.head < self.tail) self.head += 1;
        self.pos_dict = 0;
    }

    fn moveToWaste(self: *Lexizer, stop: usize) void {
        var go = true;
        while (self.head < self.tail and go) {
            if (self.head == stop) {
                self.cur_sub = self.next(stop);
                go = false;
            }
            self.removeHead();
        }
    }

    fn setNewTmp(self: *Lexizer, lex: usize, res: *const Lexemes) void {
        self.tmp.copyFrom(res);
        self.has_tmp = true;
        self.last_res = lex;
    }

    fn mapOf(self: *const Lexizer, kind: u8) []const u32 {
        return self.mapping.list(kind);
    }

    /// LexizeExec: the next lexemes, null when every token waits or is
    /// done.
    fn exec(self: *Lexizer, depth: usize) Error!?*const Lexemes {
        if (depth > max_queue * 4) return error.StatementTooComplex;
        if (self.cur_dict == 0) {
            while (self.head < self.tail) {
                const at = self.head;
                const kind = self.types[at % max_queue];
                var lemm = self.lemms[at % max_queue];
                const map = self.mapOf(kind);
                if (kind == 0 or map.len == 0) {
                    self.removeHead();
                    continue;
                }
                var i = self.pos_dict;
                while (i < map.len) : (i += 1) {
                    self.state = .{};
                    var res: Lexemes = .{};
                    const known = try self.registry.lexize(map[i], lemm, &self.state, &res);
                    if (self.state.getnext) {
                        self.cur_dict = map[i];
                        self.pos_dict = i + 1;
                        self.cur_sub = self.next(at);
                        if (known) self.setNewTmp(at, &res);
                        return self.exec(depth + 1);
                    }
                    if (!known) continue;
                    if (res.count != 0 and (res.items[0].flags & flag_filter) != 0) {
                        // A filtering dictionary hands its output on.
                        self.res.copyFrom(&res);
                        lemm = self.res.text(0);
                        continue;
                    }
                    self.removeHead();
                    self.res.copyFrom(&res);
                    return &self.res;
                }
                self.removeHead();
            }
        } else {
            while (self.cur_sub) |at| {
                const kind = self.types[at % max_queue];
                if (kind != 0) {
                    const map = self.mapOf(kind);
                    if (map.len == 0) {
                        self.cur_sub = self.next(at);
                        continue;
                    }
                    var exists = false;
                    for (map) |oid| exists = exists or oid == self.cur_dict;
                    if (!exists) {
                        self.cur_dict = 0;
                        return self.exec(depth + 1);
                    }
                }
                self.state.isend = kind == 0;
                self.state.getnext = false;
                var res: Lexemes = .{};
                const known = try self.registry.lexize(self.cur_dict, self.lemms[at % max_queue], &self.state, &res);
                if (self.state.getnext) {
                    self.cur_sub = self.next(at);
                    if (known) self.setNewTmp(at, &res);
                    continue;
                }
                if (known or self.has_tmp) {
                    if (known) {
                        self.moveToWaste(at);
                        self.res.copyFrom(&res);
                    } else {
                        self.res.copyFrom(&self.tmp);
                        self.moveToWaste(self.last_res.?);
                    }
                    self.cur_dict = 0;
                    self.pos_dict = 0;
                    self.last_res = null;
                    self.has_tmp = false;
                    return &self.res;
                }
                self.cur_dict = 0;
                return self.exec(depth + 1);
            }
        }
        return null;
    }
};

/// parsetext: the document's tokens through the configuration; every
/// lexeme goes to `sink.word(Word)`. `position` carries the running
/// position (prs->pos) in and out.
pub fn parseWords(document: []const u8, mapping: *const Mapping, registry: *Registry, position: *usize, control: ?*types.ExecutionControl, sink: anytype) Error!void {
    var lexizer: Lexizer = .{ .mapping = mapping, .registry = registry };
    var parser = text_search.Parser.init(document);
    while (true) {
        if (control) |active| try active.checkpoint();
        const token = try parser.next();
        var kind: u8 = 0;
        var lemm: []const u8 = "";
        if (token) |t| {
            kind = t.kind;
            lemm = t.bytes;
            if (lemm.len >= max_strlen) continue;
        }
        try lexizer.add(kind, lemm);
        while (try lexizer.exec(0)) |norms| {
            position.* += 1;
            for (0..norms.count) |index| {
                const item = norms.items[index];
                const text = norms.text(index);
                if (text.len > max_strlen) continue;
                if ((item.flags & flag_addpos) != 0) position.* += 1;
                try sink.word(.{ .text = text, .position = @min(position.*, max_entry_pos), .nvariant = item.nvariant, .prefix = (item.flags & flag_prefix) != 0 });
            }
        }
        if (token == null) break;
    }
}

/// A user configuration with the dictionaries it has loaded.
pub const UserConfig = struct {
    mapping: Mapping,
    registry: Registry,
};
