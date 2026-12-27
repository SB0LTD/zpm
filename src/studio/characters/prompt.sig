//! The messages that go to the model for one reply of a character, alone or
//! in a group, and an account of what went in for the prompt view.
//!
//! Order: the main text, lore before the character, the user's persona, the
//! character, the scenario, lore after the character, examples; then the
//! talk with notes put in at their depth; last the final instructions.
//! When room lacks, examples go first, then the oldest turns.
const std = @import("std");
const card_ = @import("card.sig");
const lorebook = @import("lorebook.sig");
const macros = @import("macros.sig");
const group = @import("group.sig");

const Card = card_.Card;
pub const Role = card_.Role;

pub const default_main = "Write {{char}}'s next reply in a chat between {{char}} and {{user}}. Stay in character.";
pub const default_group = "Write {{char}}'s next reply in a group chat between {{group}} and {{user}}. Write only as {{char}}, never for the others.";

pub const Persona = struct { name: []const u8 = "User", about: []const u8 = "" };

pub const Turn = struct {
    role: Role,
    /// Shown before the text in a group.
    name: []const u8 = "",
    text: []const u8,
};

pub const Examples = enum { never, when_room, always };

pub const Input = struct {
    /// All in the chat; one for a single chat.
    cards: []const *const Card,
    muted: []const bool = &.{},
    /// Who is to speak, an index of `cards`.
    speaker: usize = 0,
    persona: Persona = .{},
    /// Oldest first.
    history: []const Turn,
    /// For this chat only; empty takes the card's.
    scenario: []const u8 = "",
    author_note: card_.Depth = .{},
    /// Instead of the default main text.
    main: []const u8 = "",
    examples: Examples = .when_room,
    /// The speaker's own book first, then any others of the user.
    books: []const lorebook.Book = &.{},
    lore: lorebook.Options = .{},
    /// Tokens for prompt and reply together.
    context: u32 = 8192,
    /// Kept free for the reply.
    reply: u32 = 1024,
    model: []const u8 = "",
    language: []const u8 = "",
    clock: macros.Clock = .{},
    chat_seed: u64 = 0,
    /// Changes with every new reply, not when one is tried again.
    seed: u64 = 0,
};

pub const Part = enum { main, lore_before, persona, description, personality, scenario, lore_after, examples, history, depth_note, author_note, lore_at_depth, final };

pub const Piece = struct { part: Part, text: []const u8, tokens: u32 };

pub const Message = struct { role: Role, text: []const u8 };

pub const Error = error{
    TextFull,
    TooManyMessages,
    TooManyPieces,
    NoSpeaker,
    /// Even without examples and with only the last turn it does not fit.
    TooLong,
};

pub const Memory = struct {
    text: []u8,
    messages: []Message,
    pieces: []Piece,
    /// For lore: a byte an entry, folded text, chosen entries.
    state: []u8,
    scan: []u8,
    picks: []lorebook.Pick,
};

pub fn Storage(comptime text: usize, comptime turns: usize, comptime entries: usize) type {
    return struct {
        text: [text]u8,
        messages: [turns + 256]Message,
        pieces: [turns + 512]Piece,
        state: [entries]u8,
        scan: [2 * 64 * 1024]u8,
        picks: [entries]lorebook.Pick,

        pub fn memory(s: *@This()) Memory {
            return .{ .text = &s.text, .messages = &s.messages, .pieces = &s.pieces, .state = &s.state, .scan = &s.scan, .picks = &s.picks };
        }
    };
}

pub const max_stops = group.max_members + 1;

pub const Prompt = struct {
    messages: []const Message,
    /// What went in, part by part, in order.
    pieces: []const Piece,
    /// The reply ends where one of these begins.
    stops: [max_stops][]const u8 = undefined,
    stop_count: usize = 0,
    tokens: u32 = 0,
    /// Turns of the talk that did not fit.
    dropped_turns: u32 = 0,
    dropped_examples: bool = false,
    lore: lorebook.Found,

    pub fn stopWords(p: *const Prompt) []const []const u8 {
        return p.stops[0..p.stop_count];
    }
};

/// For a message's own frame in the template.
const per_message = 6;

const Builder = struct {
    in: *const Input,
    m: Memory,
    ctx: macros.Context,
    len: usize = 0,
    pieces: usize = 0,
    messages: usize = 0,

    fn put(b: *Builder, s: []const u8) Error!void {
        if (s.len > b.m.text.len - b.len) return error.TextFull;
        @memcpy(b.m.text[b.len..][0..s.len], s);
        b.len += s.len;
    }

    /// `text` with its placeholders filled, trimmed; "" stays "".
    fn fill(b: *Builder, text: []const u8) Error![]const u8 {
        const s = try macros.expand(text, &b.ctx, b.m.text[b.len..]);
        b.len += s.len;
        return std.mem.trim(u8, s, " \t\r\n");
    }

    fn piece(b: *Builder, part: Part, text: []const u8) Error!u32 {
        if (text.len == 0) return 0;
        if (b.pieces == b.m.pieces.len) return error.TooManyPieces;
        const n = b.in.lore.counter.count(text);
        b.m.pieces[b.pieces] = .{ .part = part, .text = text, .tokens = n };
        b.pieces += 1;
        return n;
    }

    fn message(b: *Builder, role: Role, text: []const u8) Error!void {
        if (b.messages == b.m.messages.len) return error.TooManyMessages;
        b.m.messages[b.messages] = .{ .role = role, .text = text };
        b.messages += 1;
    }

    /// Pieces from `from` on as one text.
    fn join(b: *Builder, from: usize) Error![]const u8 {
        const start = b.len;
        for (b.m.pieces[from..b.pieces], 0..) |p, i| {
            if (i > 0) try b.put("\n\n");
            try b.put(p.text);
        }
        return b.m.text[start..b.len];
    }
};

pub fn build(in: *const Input, m: Memory) Error!Prompt {
    if (in.speaker >= in.cards.len or in.cards.len > group.max_members) return error.NoSpeaker;
    const c = in.cards[in.speaker];
    const alone = in.cards.len == 1;
    var b: Builder = .{ .in = in, .m = m, .ctx = .{
        .char = c.called(),
        .user = in.persona.name,
        .model = in.model,
        .language = in.language,
        .clock = in.clock,
        .seed = in.seed,
        .chat_seed = in.chat_seed,
    } };
    // Names of the others, muted ones too: they are in the room.
    for (in.cards, 0..) |x, i| {
        if (i > 0) try b.put(", ");
        try b.put(x.called());
    }
    b.ctx.group = m.text[0..b.len];
    b.ctx.persona = try b.fill(in.persona.about);
    b.ctx.scenario = try b.fill(if (in.scenario.len > 0) in.scenario else c.get(.scenario));
    b.ctx.description = try b.fill(c.get(.description));
    b.ctx.personality = try b.fill(c.get(.personality));

    var p: Prompt = .{ .messages = &.{}, .pieces = &.{}, .lore = undefined };
    var lore = in.lore;
    lore.seed = in.seed;
    // The newest of the talk, as many as any entry may look at.
    var said: [100][]const u8 = undefined;
    const looked = @min(in.history.len, said.len);
    for (in.history[in.history.len - looked ..], said[0..looked]) |t, *s| s.* = t.text;
    var replies: u32 = 0;
    for (in.history) |t| replies += @intFromBool(t.role == .assistant);
    p.lore = try lorebook.activate(in.books, said[0..looked], replies, lore, m.state, m.scan, m.picks);

    // ── The system text ──
    const default = try b.fill(if (in.main.len > 0) in.main else if (alone) default_main else default_group);
    var main = default;
    if (alone and std.mem.trim(u8, c.get(.system_prompt), " \t\r\n").len > 0) {
        b.ctx.original = default;
        main = try b.fill(c.get(.system_prompt));
        b.ctx.original = null;
    }
    var tokens: u32 = 0;
    tokens += try b.piece(.main, main);
    tokens += try lorePieces(&b, &p.lore, .before);
    tokens += try named(&b, .persona, in.persona.name, b.ctx.persona);
    tokens += try named(&b, .description, c.called(), b.ctx.description);
    tokens += try named(&b, .personality, "Personality", b.ctx.personality);
    tokens += try named(&b, .scenario, "Scenario", b.ctx.scenario);
    tokens += try lorePieces(&b, &p.lore, .after);
    var system_tokens = tokens + per_message;

    // ── What goes into the talk ──
    b.ctx.original = "";
    const final = try b.fill(c.get(.post_history_instructions));
    b.ctx.original = null;
    var fixed: u32 = if (final.len > 0) in.lore.counter.count(final) + per_message else 0;
    const card_note = try b.fill(c.note.text);
    const author_note = try b.fill(in.author_note.text);
    for ([_][]const u8{ card_note, author_note }) |s| if (s.len > 0) {
        fixed += in.lore.counter.count(s) + per_message;
    };
    for (p.lore.picks) |k| if (in.books[k.book].entries[k.entry].place == .at_depth) {
        fixed += k.tokens + per_message;
    };

    const room = in.context -| in.reply;
    // Turns from the newest back, as many as fit.
    var examples: []const u8 = "";
    if (in.examples != .never) examples = try exampleText(&b, c.get(.mes_example));
    const example_tokens = if (examples.len > 0) in.lore.counter.count(examples) else 0;
    if (in.examples == .always) system_tokens += example_tokens;
    var used = system_tokens + fixed;
    var from = in.history.len;
    while (from > 0) {
        const t = in.history[from - 1];
        const cost = in.lore.counter.count(t.text) + per_message + (if (alone) 0 else in.lore.counter.count(t.name) + 1);
        if (used + cost > room) break;
        used += cost;
        from -= 1;
    }
    if (from == in.history.len and in.history.len > 0) return error.TooLong;
    if (used > room) return error.TooLong;
    p.dropped_turns = @intCast(from);
    if (examples.len > 0) {
        if (in.examples == .when_room and (from > 0 or used + example_tokens > room)) {
            p.dropped_examples = true;
        } else {
            _ = try b.piece(.examples, examples);
            if (in.examples == .when_room) used += example_tokens;
        }
    }
    try b.message(.system, try b.join(0));

    // ── The talk, with notes a number of turns before its end ──
    const turns = in.history[from..];
    for (0..turns.len + 1) |i| {
        const behind = turns.len - i;
        // A note deeper than the talk is long stands at its beginning.
        for (p.lore.picks) |k| {
            const e = &in.books[k.book].entries[k.entry];
            if (e.place != .at_depth or !(e.depth == behind or (i == 0 and e.depth > behind))) continue;
            const s = try b.fill(e.content);
            _ = try b.piece(.lore_at_depth, s);
            if (s.len > 0) try b.message(e.role, s);
        }
        const notes = .{ .{ Part.depth_note, card_note, c.note }, .{ Part.author_note, author_note, in.author_note } };
        inline for (notes) |n| if (n[1].len > 0 and (n[2].depth == behind or (i == 0 and n[2].depth > behind))) {
            _ = try b.piece(n[0], n[1]);
            try b.message(n[2].role, n[1]);
        };
        if (i == turns.len) break;
        const t = turns[i];
        const start = b.len;
        // What was said is kept as it was said, placeholders and all.
        if (!alone and t.name.len > 0 and t.role != .system) {
            try b.put(t.name);
            try b.put(": ");
        }
        try b.put(t.text);
        const text = m.text[start..b.len];
        _ = try b.piece(.history, text);
        // The others' lines are no words of the one who speaks now.
        const own = t.role != .assistant or alone or std.mem.eql(u8, t.name, c.called());
        try b.message(if (own) t.role else .user, text);
    }
    if (final.len > 0) {
        _ = try b.piece(.final, final);
        try b.message(.system, final);
    }

    // ── Where the reply must end ──
    for (0..in.cards.len + 1) |i| {
        if (i == in.speaker + 1) continue;
        const name = if (i == 0) in.persona.name else in.cards[i - 1].called();
        if (name.len == 0 or std.mem.eql(u8, name, c.called())) continue;
        const start = b.len;
        try b.put("\n");
        try b.put(name);
        try b.put(":");
        p.stops[p.stop_count] = m.text[start..b.len];
        p.stop_count += 1;
    }
    p.messages = m.messages[0..b.messages];
    p.pieces = m.pieces[0..b.pieces];
    p.tokens = used;
    return p;
}

fn named(b: *Builder, part: Part, label: []const u8, text: []const u8) Error!u32 {
    if (text.len == 0) return 0;
    const start = b.len;
    try b.put(label);
    try b.put(": ");
    try b.put(text);
    return b.piece(part, b.m.text[start..b.len]);
}

fn lorePieces(b: *Builder, found: *const lorebook.Found, place: lorebook.Place) Error!u32 {
    var n: u32 = 0;
    for (found.picks) |k| {
        const e = &b.in.books[k.book].entries[k.entry];
        if (e.place == place) n += try b.piece(if (place == .before) .lore_before else .lore_after, try b.fill(e.content));
    }
    return n;
}

/// The samples with a heading in place of each start mark.
fn exampleText(b: *Builder, raw: []const u8) Error![]const u8 {
    if (std.mem.trim(u8, raw, " \t\r\n").len == 0) return "";
    const filled = try b.fill(raw);
    const start = b.len;
    var it = Samples{ .rest = filled };
    while (it.next()) |s| {
        if (b.len > start) try b.put("\n\n");
        try b.put("Example of how to talk:\n");
        try b.put(s);
    }
    return b.m.text[start..b.len];
}

/// Pieces between "<START>" marks.
const Samples = struct {
    rest: []const u8,

    fn next(it: *Samples) ?[]const u8 {
        while (it.rest.len > 0) {
            const at = std.ascii.findIgnoreCase(it.rest, "<START>") orelse it.rest.len;
            const s = std.mem.trim(u8, it.rest[0..at], " \t\r\n");
            it.rest = it.rest[@min(at + 7, it.rest.len)..];
            if (s.len > 0) return s;
        }
        return null;
    }
};

/// The greeting with its placeholders filled. `index` 0 is the first
/// message; in groups those meant for groups come before the others.
pub fn greeting(c: *const Card, index: usize, in_group: bool, ctx: *const macros.Context, out: []u8) macros.Error!?[]const u8 {
    var i = index;
    if (in_group) {
        const g = c.list(.group_only_greetings);
        if (i < g.len) return try macros.expand(g[i], ctx, out);
        i -= g.len;
    }
    if (c.get(.first_mes).len > 0) {
        if (i == 0) return try macros.expand(c.get(.first_mes), ctx, out);
        i -= 1;
    }
    const all = c.list(.alternate_greetings);
    return if (i < all.len) try macros.expand(all[i], ctx, out) else null;
}

pub const Cleanup = struct {
    /// End with the last whole sentence.
    whole_sentences: bool = false,
    /// No more than one empty line at a time.
    blank_lines: bool = false,
};

/// A reply without the speaker's own name at its start, and without what the
/// model wrote for others. `out` may be `reply` itself.
pub fn clean(reply: []const u8, speaker: []const u8, stops: []const []const u8, o: Cleanup, out: []u8) error{TextFull}![]const u8 {
    var s = std.mem.trim(u8, reply, " \t\r\n");
    while (speaker.len > 0 and std.ascii.startsWithIgnoreCase(s, speaker) and s.len > speaker.len and s[speaker.len] == ':') s = std.mem.trimStart(u8, s[speaker.len + 1 ..], " \t\r\n");
    for (stops) |x| if (std.mem.find(u8, s, x)) |at| {
        s = std.mem.trimEnd(u8, s[0..at], " \t\r\n");
    };
    if (o.whole_sentences) s = wholeSentences(s);
    if (s.len > out.len) return error.TextFull;
    var n: usize = 0;
    var breaks: usize = 0;
    for (s) |c| {
        if (c == '\n') breaks += 1 else if (c != '\r' and c != ' ' and c != '\t') breaks = 0;
        if (o.blank_lines and breaks > 2) continue;
        out[n] = c;
        n += 1;
    }
    return out[0..n];
}

fn wholeSentences(s: []const u8) []const u8 {
    var best: usize = 0;
    var i: usize = 0;
    var fences: usize = 0;
    while (i < s.len) {
        if (std.mem.startsWith(u8, s[i..], "```")) {
            fences += 1;
            i += 3;
            if (fences % 2 == 0) best = i;
            continue;
        }
        const len: usize = switch (s[i]) {
            '.', '!', '?', '*', '"', ')' => 1,
            0xE2 => if (std.mem.startsWith(u8, s[i..], "\u{2026}") or std.mem.startsWith(u8, s[i..], "\u{201D}")) 3 else 0,
            0xE3 => if (std.mem.startsWith(u8, s[i..], "\u{3002}")) 3 else 0,
            else => 0,
        };
        if (len == 0) {
            i += 1;
            continue;
        }
        i += len;
        // A star or quote that opens something ends nothing.
        const opens = (s[i - len] == '*' or s[i - len] == '"') and i < s.len and !std.ascii.isWhitespace(s[i]);
        if (fences % 2 == 0 and !opens and (i == s.len or std.ascii.isWhitespace(s[i]) or s[i] == '"' or s[i] == '*')) best = i;
    }
    return if (best == 0) s else s[0..best];
}

test {
    _ = @import("prompt_test.sig");
}
