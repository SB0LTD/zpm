//! Character cards, versions 1, 2 and 3, as JSON, inside a PNG picture, or as
//! CHARX (a ZIP, also behind a JPEG). Read and written; whatever this program
//! does not know stays in the card word for word.
//!
//! Cards come from strangers. Sizes, unpacking and claimed pictures are
//! limited before anything is done with them, and a card is only text: it
//! can neither run something nor grant itself anything.
const std = @import("std");
const know = @import("studio_knowledge");
const json = @import("json_pull");
const inflate = @import("inflate");
const zip = know.zip;
const values = know.json_value;
const Value = values.Value;
const Writer = std.Io.Writer;

pub const max_file = 40 << 20;
pub const max_json = 8 << 20;
/// Of one text, in characters.
pub const max_text = 200_000;
pub const max_name = 200;
pub const max_list = 64;
pub const max_tag = 100;
pub const max_side = 16_384;
pub const max_pixels = 64 << 20;

pub const Version = enum(u8) { v1 = 1, v2 = 2, v3 = 3 };
pub const Container = enum { json, png, charx };

pub const Error = zip.Error || error{
    TooLarge,
    TextFull,
    /// Neither picture, archive nor JSON.
    NotACard,
    /// A picture without a card in it.
    PlainPicture,
    /// A lorebook, not a character.
    LorebookOnly,
    NoName,
    DamagedCard,
    DamagedPicture,
    PictureTooLarge,
    WriteFailed,
};

pub fn explain(err: Error) []const u8 {
    return switch (err) {
        error.TooLarge, error.ZipTooLarge, error.BufferTooSmall, error.TextFull => "The card is larger than is allowed.",
        error.NotACard, error.NotZip => "This is not a character card.",
        error.PlainPicture => "This is a picture without a character in it.",
        error.LorebookOnly => "This is a lorebook, not a character. Add it to a character in the editor.",
        error.NoName => "The card has no name.",
        error.DamagedCard, error.ZipDamaged, error.ZipMethod, error.TooManyEntries => "The card is damaged.",
        error.ZipEncrypted => "The card is protected with a password.",
        error.DamagedPicture => "The picture of the card is damaged.",
        error.PictureTooLarge => "The picture of the card is too large.",
        error.WriteFailed => "The card could not be written.",
    };
}

/// What was changed while reading, to tell the user.
pub const Notes = struct {
    /// Fields cut to the allowed length.
    shortened: std.EnumSet(Field) = .empty,
    /// More greetings or tags than are kept in use.
    lists_cut: bool = false,
    /// The newer data in the picture was damaged; the older was read.
    older_data: bool = false,
};

pub const Field = enum { name, nickname, description, personality, scenario, first_mes, mes_example, creator_notes, system_prompt, post_history_instructions, creator, character_version };
pub const List = enum { alternate_greetings, group_only_greetings, tags };

pub const Role = enum { system, user, assistant };

pub const Depth = struct { text: []const u8 = "", depth: u32 = 4, role: Role = .system };

/// Texts are slices of the memory given to `read`, and of what is `set`.
pub const Card = struct {
    version: Version = .v3,
    fields: std.EnumArray(Field, []const u8) = .initFill(""),
    lists: std.EnumArray(List, [max_list][]const u8) = undefined,
    counts: std.EnumArray(List, usize) = .initFill(0),
    /// 0 to 1: how often it speaks in a group.
    talkativeness: f32 = 0.5,
    /// A note put into the history.
    note: Depth = .{},
    /// The lorebook as JSON, or empty; `lorebook.sig` reads it.
    book: []const u8 = "",
    notes: Notes = .{},
    /// The card as it came; unknown parts are written back from here.
    original: Value = .{},
    changed: std.EnumSet(Field) = .empty,
    lists_changed: std.EnumSet(List) = .empty,
    extras_changed: bool = false,
    book_changed: bool = false,

    pub fn get(c: *const Card, f: Field) []const u8 {
        return c.fields.get(f);
    }
    pub fn list(c: *const Card, l: List) []const []const u8 {
        return c.lists.getPtrConst(l)[0..c.counts.get(l)];
    }
    /// The name to use in talk.
    pub fn called(c: *const Card) []const u8 {
        return if (c.get(.nickname).len > 0) c.get(.nickname) else c.get(.name);
    }

    // Editing. The text must live as long as the card.
    pub fn set(c: *Card, f: Field, text: []const u8) error{TooLarge}!void {
        if ((std.unicode.utf8CountCodepoints(text) catch text.len) > limitOf(f)) return error.TooLarge;
        c.fields.set(f, text);
        c.changed.insert(f);
    }
    pub fn setList(c: *Card, l: List, items: []const []const u8) error{TooLarge}!void {
        if (items.len > max_list) return error.TooLarge;
        @memcpy(c.lists.getPtr(l)[0..items.len], items);
        c.counts.set(l, items.len);
        c.lists_changed.insert(l);
    }
    pub fn setExtras(c: *Card, talkativeness: f32, note: Depth) void {
        c.talkativeness = std.math.clamp(talkativeness, 0, 1);
        c.note = note;
        c.extras_changed = true;
    }
    /// JSON from `lorebook.write`, or empty for none.
    pub fn setBook(c: *Card, raw: []const u8) void {
        c.book = raw;
        c.book_changed = true;
    }

    /// Unknown parts of the original come along.
    fn data(c: *const Card) Value {
        return if (c.version == .v1) .{} else c.original.get("data");
    }
};

fn limitOf(f: Field) usize {
    return if (f == .name or f == .nickname) max_name else max_text;
}

pub const Read = struct {
    container: Container,
    /// The whole PNG file, or the main picture out of a CHARX; may be empty.
    picture: []const u8 = "",
};

/// `memory`: for the JSON twice over, and a CHARX picture; 3 * `max_json`
/// is always enough for the text. `card` and the result point into it and
/// into `file`.
pub fn read(file: []const u8, memory: []u8, card: *Card) Error!Read {
    if (file.len > max_file) return error.TooLarge;
    var a: values.Arena = .{ .buf = memory };
    if (std.mem.startsWith(u8, file, png_signature)) {
        _ = try checkPicture(file);
        var newest = findText(file, "ccv3", &a) catch |err| switch (err) {
            error.DamagedCard => null,
            else => return err,
        };
        const broken = newest == null and hasText(file, "ccv3");
        if (newest) |raw| {
            if (values.valid(raw)) {
                try parse(raw, &a, card);
                return .{ .container = .png, .picture = file };
            }
            newest = null;
        }
        const older = (try findText(file, "chara", &a)) orelse return if (broken) error.DamagedCard else error.PlainPicture;
        try parse(older, &a, card);
        card.notes.older_data = broken or hasText(file, "ccv3");
        return .{ .container = .png, .picture = file };
    }
    if (std.mem.startsWith(u8, file, "PK\x03\x04") or std.mem.startsWith(u8, file, "\xFF\xD8\xFF")) {
        const picture = file[0] == 0xFF;
        var archive = zip.Archive.open(file, max_file) catch |err| return if (picture and err == error.NotZip) error.PlainPicture else err;
        const entry = archive.find("card.json") orelse return if (picture) error.PlainPicture else error.NotACard;
        if (entry.size > max_json) return error.TooLarge;
        const raw = try archive.extract(entry, a.buf[a.len..]);
        a.len += raw.len;
        try parse(raw, &a, card);
        const main = mainPicture(card, &archive);
        return .{ .container = .charx, .picture = if (main) |m| try archive.extract(m, a.buf[a.len..]) else "" };
    }
    const text = std.mem.trim(u8, if (std.mem.startsWith(u8, file, "\xEF\xBB\xBF")) file[3..] else file, " \t\r\n");
    if (text.len == 0 or text[0] != '{') return if (isPicture(file)) error.PlainPicture else error.NotACard;
    if (text.len > max_json) return error.TooLarge;
    try parse(text, &a, card);
    return .{ .container = .json };
}

fn isPicture(b: []const u8) bool {
    return std.mem.startsWith(u8, b, "GIF8") or std.mem.startsWith(u8, b, "RIFF") or std.mem.startsWith(u8, b, "BM");
}

/// The picture a CHARX names as the main one, else any icon it holds.
fn mainPicture(card: *const Card, archive: *const zip.Archive) ?zip.Entry {
    var it = card.data().get("assets").items();
    var best: ?zip.Entry = null;
    while (it.next()) |x| {
        if (!x.get("type").is("icon")) continue;
        const uri = x.get("uri").escaped() orelse continue;
        // Spelled so in the format; the other spelling is met as well.
        const path = for ([_][]const u8{ "embeded://", "embedded://" }) |p| {
            if (std.mem.startsWith(u8, uri, p)) break uri[p.len..];
        } else continue;
        // Escapes in names are not resolved: such a picture is not shown.
        const e = archive.find(path) orelse continue;
        if (x.get("name").is("main")) return e;
        best = best orelse e;
    }
    return best;
}

pub fn parse(raw: []const u8, a: *values.Arena, card: *Card) Error!void {
    if (raw.len > max_json) return error.TooLarge;
    if (!values.valid(raw)) return error.DamagedCard;
    const top = Value.of(raw);
    if (top.kind() != .object) return error.NotACard;
    card.* = .{ .original = top };
    const spec = top.get("spec");
    var d = top.get("data");
    if (d.kind() == .object and !spec.is("lorebook_v3")) {
        card.version = if (spec.is("chara_card_v3")) .v3 else .v2;
    } else {
        if (spec.is("lorebook_v3") or (top.get("entries").kind() != .missing and top.get("first_mes").kind() == .missing)) return error.LorebookOnly;
        card.version = .v1;
        d = top;
        // Something else entirely, such as settings of a program.
        if (d.get("name").kind() == .missing and d.get("char_name").kind() == .missing) return error.NotACard;
    }
    inline for (@typeInfo(Field).@"enum".field_names) |name| {
        const f = @field(Field, name);
        var v = d.get(name);
        if (v.kind() == .missing) {
            // Older names of the same.
            if (f == .name) v = d.get("char_name");
            if (f == .description) v = d.get("char_persona");
            if (f == .scenario) v = d.get("world_scenario");
            if (f == .first_mes) v = d.get("char_greeting");
            if (f == .mes_example) v = d.get("example_dialogue");
            if (f == .creator_notes) v = d.get("creatorcomment");
        }
        const text = try a.string(v);
        const cut = prefix(text, limitOf(f));
        if (cut.len < text.len) card.notes.shortened.insert(f);
        card.fields.set(f, cut);
    }
    if (std.mem.trim(u8, card.get(.name), " \t\r\n").len == 0) return error.NoName;
    inline for (@typeInfo(List).@"enum".field_names) |name| {
        const l = @field(List, name);
        var it = d.get(name).items();
        var n: usize = 0;
        while (it.next()) |x| {
            if (x.kind() != .string) continue;
            if (n == max_list) {
                card.notes.lists_cut = true;
                break;
            }
            const text = try a.string(x);
            card.lists.getPtr(l)[n] = prefix(text, if (l == .tags) max_tag else max_text);
            if (card.lists.getPtr(l)[n].len < text.len) card.notes.lists_cut = true;
            n += 1;
        }
        card.counts.set(l, n);
    }
    const ext = d.get("extensions");
    var talk = ext.get("talkativeness");
    if (talk.kind() == .missing) talk = top.get("talkativeness");
    // A number, or a number as text.
    if (std.fmt.parseFloat(f32, talk.escaped() orelse talk.raw)) |x| {
        if (std.math.isFinite(x)) card.talkativeness = std.math.clamp(x, 0, 1);
    } else |_| {}
    const note = ext.get("depth_prompt");
    if (note.kind() == .object) card.note = .{
        .text = try a.string(note.get("prompt")),
        .depth = @min(note.get("depth").int(u32) orelse 4, 100),
        .role = if (note.get("role").is("user")) .user else if (note.get("role").is("assistant")) .assistant else .system,
    };
    if (d.get("character_book").kind() == .object) card.book = d.get("character_book").raw;
}

fn prefix(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var i: usize = 0;
    var n: usize = 0;
    while (i < s.len) : (n += 1) {
        if (n == max) return s[0..i];
        i += std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
    }
    return s;
}

// ── Writing ──

/// The card as JSON of version 3, or version 2 for older programs.
pub fn writeJson(card: *const Card, version: Version, w: *Writer) Error!void {
    if (card.get(.name).len == 0) return error.NoName;
    const v3 = version == .v3;
    try w.writeAll(if (v3) "{\"spec\":\"chara_card_v3\",\"spec_version\":\"3.0\",\"data\":{" else "{\"spec\":\"chara_card_v2\",\"spec_version\":\"2.0\",\"data\":{");
    const d = card.data();
    const from = if (card.version == .v1) card.original else d;
    var first = true;
    inline for (@typeInfo(Field).@"enum".field_names) |name| {
        const f = @field(Field, name);
        const old = from.get(name);
        const keep = !card.changed.contains(f) and old.kind() == .string;
        // Version 2 has no nickname.
        if (f != .nickname or (v3 and (keep or card.get(f).len > 0))) {
            try key(w, name, &first);
            if (keep) try w.writeAll(old.raw) else try know.chat_export.string(w, card.get(f));
        }
    }
    inline for (@typeInfo(List).@"enum".field_names) |name| {
        const l = @field(List, name);
        const old = from.get(name);
        if (l != .group_only_greetings or v3) {
            try key(w, name, &first);
            if (!card.lists_changed.contains(l) and old.kind() == .list) try w.writeAll(old.raw) else {
                try w.writeAll("[");
                for (card.list(l), 0..) |s, i| {
                    if (i > 0) try w.writeAll(",");
                    try know.chat_export.string(w, s);
                }
                try w.writeAll("]");
            }
        }
    }
    if (card.book_changed) {
        if (card.book.len > 0) {
            try key(w, "character_book", &first);
            try w.writeAll(card.book);
        }
    } else if (from.get("character_book").kind() == .object) {
        try key(w, "character_book", &first);
        try w.writeAll(from.get("character_book").raw);
    }
    try key(w, "extensions", &first);
    try writeExtensions(card, from.get("extensions"), w);
    // Everything this program does not know.
    var it = d.members();
    while (it.next()) |m| {
        if (known(m.key) or (!v3 and newer(m.key))) continue;
        try key(w, m.key, &first);
        try w.writeAll(m.value.raw);
    }
    try w.writeAll("}");
    // Beside the data; in version 1 that is where all of it stood.
    it = card.original.members();
    while (it.next()) |m| {
        const taken = for ([_][]const u8{ "spec", "spec_version", "data" }) |k| {
            if (std.mem.eql(u8, k, m.key)) break true;
        } else known(m.key) or (std.mem.eql(u8, m.key, "talkativeness") and card.extras_changed);
        if (taken) continue;
        try w.writeAll(",\"");
        try w.writeAll(m.key);
        try w.writeAll("\":");
        try w.writeAll(m.value.raw);
    }
    try w.writeAll("}");
}

fn writeExtensions(card: *const Card, old: Value, w: *Writer) Error!void {
    if (!card.extras_changed) return w.writeAll(if (old.kind() == .object) old.raw else "{}");
    try w.print("{{\"talkativeness\":{d:.2}", .{card.talkativeness});
    if (card.note.text.len > 0) {
        try w.writeAll(",\"depth_prompt\":{\"prompt\":");
        try know.chat_export.string(w, card.note.text);
        try w.print(",\"depth\":{d},\"role\":\"{s}\"}}", .{ card.note.depth, @tagName(card.note.role) });
    }
    var it = old.members();
    while (it.next()) |m| {
        if (std.mem.eql(u8, m.key, "talkativeness") or std.mem.eql(u8, m.key, "depth_prompt")) continue;
        try w.writeAll(",\"");
        try w.writeAll(m.key);
        try w.writeAll("\":");
        try w.writeAll(m.value.raw);
    }
    try w.writeAll("}");
}

fn key(w: *Writer, name: []const u8, first: *bool) Error!void {
    try w.writeAll(if (first.*) "\"" else ",\"");
    first.* = false;
    try w.writeAll(name);
    try w.writeAll("\":");
}

fn known(name: []const u8) bool {
    if (std.meta.stringToEnum(Field, name) != null or std.meta.stringToEnum(List, name) != null) return true;
    return std.mem.eql(u8, name, "extensions") or std.mem.eql(u8, name, "character_book");
}

/// Of version 3 only.
fn newer(name: []const u8) bool {
    for ([_][]const u8{ "assets", "source", "creation_date", "modification_date", "creator_notes_multilingual" }) |k| if (std.mem.eql(u8, k, name)) return true;
    return false;
}

/// The card in a PNG picture, for new programs (version 3) and older ones
/// (version 2) alike. Texts the picture held before are left out: they can
/// be another card, or tell more than the user means to give away.
pub fn writePng(card: *const Card, picture: []const u8, scratch: []u8, out: []u8) Error![]const u8 {
    _ = try checkPicture(picture);
    var n: usize = png_signature.len;
    if (n > out.len) return error.TooLarge;
    @memcpy(out[0..n], png_signature);
    var it: Chunks = .{ .s = picture };
    while (try it.next()) |c| {
        if (c.is("IEND")) for ([_]Version{ .v2, .v3 }) |v| {
            var w: Writer = .fixed(scratch);
            writeJson(card, v, &w) catch |err| return if (err == error.WriteFailed) error.TooLarge else err;
            const text = w.buffered();
            const name = if (v == .v3) "ccv3" else "chara";
            const len = name.len + 1 + std.base64.standard.Encoder.calcSize(text.len);
            if (len + 12 > out.len - n) return error.TooLarge;
            std.mem.writeInt(u32, out[n..][0..4], @intCast(len), .big);
            const body = out[n + 4 ..][0 .. len + 4];
            @memcpy(body[0..4], "tEXt");
            @memcpy(body[4..][0..name.len], name);
            body[4 + name.len] = 0;
            _ = std.base64.standard.Encoder.encode(body[5 + name.len ..], text);
            std.mem.writeInt(u32, out[n + 8 + len ..][0..4], std.hash.Crc32.hash(body), .big);
            n += len + 12;
        };
        if (c.isText() or c.is("eXIf")) continue;
        if (c.whole.len > out.len - n) return error.TooLarge;
        @memcpy(out[n..][0..c.whole.len], c.whole);
        n += c.whole.len;
    }
    return out[0..n];
}

/// A CHARX. `from`: the one the card was read from, whose other files are
/// taken along unchanged; or null, with a PNG as the main picture.
pub fn writeCharx(card: *const Card, from: ?[]const u8, picture: []const u8, scratch: []u8, out: []u8) Error![]const u8 {
    var z: zip.Writer = .{ .buf = out };
    var w: Writer = .fixed(scratch);
    const name = "assets/icon/image/main.png";
    if (from) |file| {
        const old = try zip.Archive.open(file, 0);
        writeJson(card, .v3, &w) catch |err| return if (err == error.WriteFailed) error.TooLarge else err;
        try z.add("card.json", w.buffered());
        var it = old.iterator();
        while (it.next()) |e| {
            if (std.mem.eql(u8, e.name, "card.json")) continue;
            try z.addPacked(e.name, try old.rawBytes(e), e);
        }
        return z.finish();
    }
    // The picture has to be named in the card.
    if (picture.len > 0) {
        _ = try checkPicture(picture);
        var tail: Writer = .fixed(scratch[scratch.len / 2 ..]);
        w = .fixed(scratch[0 .. scratch.len / 2]);
        writeJson(card, .v3, &tail) catch |err| return if (err == error.WriteFailed) error.TooLarge else err;
        const all = Value.of(tail.buffered());
        writeWithAsset(all, name, &w) catch return error.TooLarge;
    } else writeJson(card, .v3, &w) catch |err| return if (err == error.WriteFailed) error.TooLarge else err;
    try z.add("card.json", w.buffered());
    if (picture.len > 0) try z.add(name, picture);
    return z.finish();
}

fn writeWithAsset(all: Value, name: []const u8, w: *Writer) Writer.Error!void {
    var top = all.members();
    var first = true;
    while (top.next()) |m| {
        try w.print("{s}\"{s}\":", .{ if (first) "{" else ",", m.key });
        first = false;
        if (!std.mem.eql(u8, m.key, "data")) {
            try w.writeAll(m.value.raw);
            continue;
        }
        try w.print("{{\"assets\":[{{\"type\":\"icon\",\"uri\":\"embeded://{s}\",\"name\":\"main\",\"ext\":\"png\"}}", .{name});
        // Others that need nothing beside the card stay.
        var assets = m.value.get("assets").items();
        while (assets.next()) |x| {
            const uri = x.get("uri").escaped() orelse continue;
            if (std.mem.startsWith(u8, uri, "embed") or x.get("name").is("main")) continue;
            try w.writeAll(",");
            try w.writeAll(x.raw);
        }
        try w.writeAll("]");
        var it = m.value.members();
        while (it.next()) |d| if (!std.mem.eql(u8, d.key, "assets")) {
            try w.print(",\"{s}\":", .{d.key});
            try w.writeAll(d.value.raw);
        };
        try w.writeAll("}");
    }
    try w.writeAll("}");
}

// ── PNG ──

const png_signature = "\x89PNG\r\n\x1a\n";

const Chunk = struct {
    kind: []const u8,
    data: []const u8,
    whole: []const u8,

    fn is(c: Chunk, name: []const u8) bool {
        return std.mem.eql(u8, c.kind, name);
    }
    fn isText(c: Chunk) bool {
        return c.is("tEXt") or c.is("zTXt") or c.is("iTXt");
    }
};

const Chunks = struct {
    s: []const u8,
    i: usize = png_signature.len,
    ended: bool = false,

    fn next(it: *Chunks) error{DamagedPicture}!?Chunk {
        if (it.ended) return null;
        if (it.s.len - it.i < 12) return error.DamagedPicture;
        const len = std.mem.readInt(u32, it.s[it.i..][0..4], .big);
        if (len > it.s.len - it.i - 12) return error.DamagedPicture;
        const whole = it.s[it.i..][0 .. @as(usize, len) + 12];
        it.i += whole.len;
        const c: Chunk = .{ .kind = whole[4..8], .data = whole[8..][0..len], .whole = whole };
        if (std.hash.Crc32.hash(whole[4..][0 .. len + 4]) != std.mem.readInt(u32, whole[whole.len - 4 ..][0..4], .big)) return error.DamagedPicture;
        it.ended = c.is("IEND");
        return c;
    }
};

/// Whole, and of a size that can be shown. Nothing is unpacked for this.
pub fn checkPicture(file: []const u8) Error!struct { width: u32, height: u32 } {
    if (!std.mem.startsWith(u8, file, png_signature)) return error.DamagedPicture;
    var it: Chunks = .{ .s = file };
    const h = (try it.next()) orelse return error.DamagedPicture;
    if (!h.is("IHDR") or h.data.len != 13) return error.DamagedPicture;
    const width = std.mem.readInt(u32, h.data[0..4], .big);
    const height = std.mem.readInt(u32, h.data[4..8], .big);
    if (width == 0 or height == 0) return error.DamagedPicture;
    if (width > max_side or height > max_side or @as(u64, width) * height > max_pixels) return error.PictureTooLarge;
    while (try it.next()) |_| {}
    return .{ .width = width, .height = height };
}

fn hasText(file: []const u8, name: []const u8) bool {
    var it: Chunks = .{ .s = file };
    while (it.next() catch null) |c| if (c.isText() and textName(c.data, name) != null) return true;
    return false;
}

fn textName(data: []const u8, name: []const u8) ?[]const u8 {
    if (data.len <= name.len or data[name.len] != 0 or !std.ascii.eqlIgnoreCase(data[0..name.len], name)) return null;
    return data[name.len + 1 ..];
}

/// The card JSON under `name`; null when there is none.
fn findText(file: []const u8, name: []const u8, a: *values.Arena) Error!?[]const u8 {
    var it: Chunks = .{ .s = file };
    while (try it.next()) |c| {
        if (!c.isText()) continue;
        var body = textName(c.data, name) orelse continue;
        var squeezed = c.is("zTXt");
        if (squeezed) {
            if (body.len < 1 or body[0] != 0) return error.DamagedCard;
            body = body[1..];
        } else if (c.is("iTXt")) {
            // Compressed or not, method, language, translated name.
            if (body.len < 2) return error.DamagedCard;
            squeezed = body[0] == 1;
            body = body[2..];
            for (0..2) |_| body = body[(std.mem.findScalar(u8, body, 0) orelse return error.DamagedCard) + 1 ..];
        }
        const max_coded = max_json / 3 * 4 + 4;
        if (squeezed) {
            if (body.len < 6 or body[0] & 0x0F != 8) return error.DamagedCard;
            const room = a.buf[a.len..][0..@min(a.buf.len - a.len, max_coded)];
            var z = inflate.Inflate.init();
            const r = z.decompress(body[2..], room) catch |err| return if (err == error.OutputFull) error.TooLarge else error.DamagedCard;
            a.len += r.out_produced;
            body = room[0..r.out_produced];
        }
        body = std.mem.trim(u8, body, " \t\r\n");
        if (body.len > 0 and body[0] == '{') return try a.add(body);
        if (body.len > max_coded) return error.TooLarge;
        // Some leave the filling off.
        const bare = std.mem.trimEnd(u8, body, "=");
        const n = std.base64.standard_no_pad.Decoder.calcSizeForSlice(bare) catch return error.DamagedCard;
        if (n > a.buf.len - a.len) return error.TextFull;
        const out = a.buf[a.len..][0..n];
        std.base64.standard_no_pad.Decoder.decode(out, bare) catch return error.DamagedCard;
        a.len += n;
        return out;
    }
    return null;
}

test {
    _ = @import("card_test.sig");
}
