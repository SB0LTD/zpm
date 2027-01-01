//! Serves several requests at once over one loaded model: what engine_serve
//! does for one. A free slot takes a request, the one whose conversation the
//! request goes on from if there is one. The oldest prompt is read in parts;
//! between them every answer that is being written gets a token, all in one
//! pass. A request's answer does not depend on what else is going on.
//!
//! With --serve passes have pieces of several prompts and all answers at once,
//! and rounding may differ with the others: see decoder_rounds.sig.
//!
//! The server is static; what a slot needs lies in memory of its own.
const std = @import("std");
const protocol = @import("engine_protocol");
const serve = @import("engine_serve");
const stdio = @import("engine_stdio");
const decoder = @import("decoder");
const engine = decoder.engine;
const chat = decoder.chat;
const Calls = decoder.calls.Calls;
const guess = decoder.guess;
const blocks = decoder.blocks;
const form = decoder.form;
const talk = decoder.talk;
const code = protocol.code;
const Sampler = serve.Sampler(engine.most_vocabulary);
const ears = decoder.ears;
const rounds = @import("decoder_rounds.sig");
const Look = decoder.look.Look;
const looking = decoder.look;
const speech = decoder.messages;
const Sink = chat.TokenSink(engine.Codec, Own);
/// Puts a recording's tokens where its mark stood.
const Own = struct {
    server: *Server,
    pub fn sound(own: Own, n: usize, at: usize, out: []u32) !usize {
        const s = own.server;
        if (n >= s.heard.len) return error.TextTooLong;
        const heard = &s.heard[n];
        if (out.len < 1 + heard.rows) return error.TokenCapacity;
        out[0] = s.e.sound_begins;
        for (out[1..][0..heard.rows], 0..) |*to, row| to.* = ears.tokenOf(heard.hash, row);
        heard.at = at + 1;
        return 1 + heard.rows;
    }
};
/// A recording of a request, and where its rows stand; `at` 0: left out.
const Heard = struct { hash: u64 = 0, rows: usize = 0, at: usize = 0 };

/// Tokens of a prompt read between two of the answers' tokens.
const share = .{ .card = 128, .processor = 32 };
const max_text = (chat.max_token_bytes + 4) * 3 + 64;
const max_shown = @max(Calls.roomFor(max_text), speech.Reader.roomFor(max_text));
/// What stands around the messages of a model that addresses them.
const Marks = struct { start: u32, message: u32, end: u32 };

pub const Slot = struct {
    state: enum { free, reading, writing } = .free,
    id: u64 = 0,
    /// All tokens of the conversation. The model has read the first `read`.
    tokens: []u32,
    len: usize = 0,
    read: usize = 0,
    /// Of the prompt; tokens after it are the answer.
    prompt: usize = 0,
    /// The request's tokens until its turn comes, and where they part from
    /// those before.
    next: []u32,
    common: usize = 0,
    prepared: bool = false,
    cancelled: bool = false,
    /// Counts requests; what was used longest ago goes first.
    turn: u64 = 0,
    dropped: usize = 0,
    reused: usize = 0,
    strengths: decoder.Strengths = @splat(0),
    heard: [protocol.max_sounds]Heard = @splat(.{}),
    /// Whose memory this is, and whose the request; the same once it is
    /// prepared.
    /// That of the request, whose memory this may still have to become.
    asked: Account = 0,
    /// Its memory went to older ones: it waits until it can be read again.
    paused: bool = false,
    /// Counts how often what is on its way for it became worthless.
    flight: u32 = 0,
    /// With --serve: its last word is not text yet.
    late: rounds.Late = .{},

    /// What the next tokens may be, and how many the small model has read.
    /// Of those found only `guess_count` are read with the next token.
    guesses: [guess.reach]u32 = undefined,
    kinds: [guess.reach]u8 = undefined,
    chances: [guess.reach]f32 = undefined,
    /// What the conversation would have said next where the drafter was asked.
    looked: ?struct { place: usize, token: u32, kind: u8 } = null,
    found: usize = 0,
    guess_count: usize = 0,
    /// The small model was asked, and what that took, in passes.
    asked_small: bool = false,
    spent: f32 = 0,
    drafted: usize = 0,
    trust: guess.Trust = .{},
    /// Guesses made for this answer, and those that were right.
    guessed: usize = 0,
    right: usize = 0,

    /// Of a diffusion model: the block being written, whose first token is
    /// the next to be read.
    block: blocks.Block = .{},

    sampler: *Sampler,
    settings: protocol.Sampling = .{},
    limit: usize = 0,
    /// Tokens of thinking that are left to it.
    budget: ?usize = null,
    joiner: protocol.Utf8Joiner = .{},
    splitter: protocol.ReasoningSplitter = undefined,
    calls: Calls = .{ .on = false },
    /// In the place of both, for a model that addresses its messages; and
    /// whether it was given tools and had a thought closed for it.
    reader: speech.Reader = .{},
    tools: bool = false,
    closed: bool = false,
    finder: protocol.StopFinder = .{},
    /// What the answer is held to, and the time that took.
    held: form.Held,
    form_ns: u64 = 0,
    /// The same for the calls of a model that addresses its messages; it looks
    /// at `held` only for the answer itself.
    talk: talk.Talk = .{},
    /// It ends with the one call that was asked for.
    once: bool = false,
    /// Of the answer, the tokens of thinking.
    thought: usize = 0,
    /// Whose conversation the memory has; 0: nobody's in particular.
    account: Account = 0,
    /// Somebody looks at what happens in the model meanwhile, and at one
    /// layer more closely. Counts the passes of this answer.
    look: bool = false,
    look_layer: ?u32 = null,
    passes: u32 = 0,
    start: u64 = 0,
    write_start: ?u64 = null,
    reported: u64 = 0,

    pub fn written(s: *const Slot) usize {
        return s.len - s.prompt;
    }
    fn hears(s: *const Slot) bool {
        return for (&s.heard) |*h| {
            if (h.at > 0) break true;
        } else false;
    }
    pub fn thinking(s: *const Slot) bool {
        return if (s.reader.on) s.reader.thinking() else s.splitter.state == .reasoning;
    }
};

/// Those of different accounts share nothing that was read.
pub const Account = u128;
fn accountOf(name: []const u8) Account {
    if (name.len == 0) return 0;
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(name, &hash, .{});
    return std.mem.readInt(Account, hash[0..16], .little) | 1;
}

/// The tokens that may be text in an answer, as bytes.
const Texts = struct {
    text: *decoder.text.Text,
    pub fn of(t: Texts, id: u32, out: []u8) []const u8 {
        const kind = t.text.kinds[id];
        if ((kind != .plain and kind != .byte) or t.text.isEnd(id)) return "";
        return t.text.decode(id, false, out);
    }
};

pub const Server = struct {
    e: *engine.Engine,
    codec: *engine.Codec,
    host: *stdio.Host,
    slots: []Slot,
    closing: [128]u32,
    closing_len: usize,
    /// What closes a thought and leaves open who comes next.
    again: [32]u32,
    again_len: usize,
    marks: ?Marks,
    turn: u64,
    ended: bool,
    rounds: rounds.Rounds,
    cost: guess.Cost,
    /// Of a drafter that guesses for several answers at once.
    passes: guess.Passes = .{},
    /// Of the last answer that the small model guessed for.
    known: guess.Trust,
    table: form.Table,
    /// Its tool calls are not objects of JSON.
    odd_calls: bool,
    /// That of the newest request, until its slot has it.
    form: form.Form,
    lines: protocol.LinesIn,
    store: protocol.RequestStore,
    /// Bytes of the longest line, and the rooms that must hold so many. Up to
    /// 1 MiB they are those of `here`.
    longest: usize,
    texts: []u8,
    /// The parts of a report, and what the last ones took to write.
    parts: [160 << 10]u8,
    look_ns: u64,
    line: [256 << 10]u8,
    text: []u8,
    scratch: [256 << 10]u8,
    /// Those of the newest request, and its texts with their marks.
    heard: [protocol.max_sounds]Heard,
    marked: []u8,
    here: struct { lines: [protocol.max_line + 2]u8, text: [protocol.max_line + more_text]u8, marked: [protocol.max_line]u8 },
    tokens: [engine.most_context]u32,

    const more_text = 64 << 10;
    /// Bytes that `init` needs beside the server, for lines of `line_mb`.
    pub fn bytesFor(slots: usize, context: usize, texts: []const []const u8, line_mb: usize) usize {
        const long = if (line_mb > 1) 4 * (line_mb << 20) + more_text + 256 else 0;
        return long + slots * (@sizeOf(Slot) + @sizeOf(Sampler) + @sizeOf(form.Form) + 8 * context + 64) + form.Table.bytesFor(texts) + 4096;
    }
    /// `gap`: see `Rounds.init`.
    pub fn init(s: *Server, e: *engine.Engine, codec: *engine.Codec, host: *stdio.Host, gap: usize, space: anytype, line_mb: usize) !void {
        s.e = e;
        s.codec = codec;
        s.host = host;
        s.turn = 0;
        s.ended = false;
        s.look_ns = 0;
        s.longest = line_mb << 20;
        if (line_mb > 1) {
            s.lines.buffer = try space.take(u8, s.longest + 2);
            s.texts = try space.take(u8, s.longest);
            s.text = try space.take(u8, s.longest + more_text);
            s.marked = try space.take(u8, s.longest);
        } else {
            s.lines.buffer = &s.here.lines;
            s.texts = &s.store.text;
            s.text = &s.here.text;
            s.marked = &s.here.marked;
        }
        s.lines.reset();
        const context = e.decoder.plan.context;
        s.slots = try space.take(Slot, e.decoder.plan.slots);
        for (s.slots) |*slot| slot.* = .{ .tokens = try space.take(u32, context), .next = try space.take(u32, context), .sampler = &(try space.take(Sampler, 1))[0], .held = .{ .table = &s.table, .form = &(try space.take(form.Form, 1))[0] } };
        s.form = .{};
        try s.table.init(e.text.texts, space);
        s.table.closers = .{ e.text.special("</tool_call>"), e.text.special("<|/tool_call|>"), null };
        s.odd_calls = false;
        const marks = [_]struct { []const u8, form.Way }{ .{ "<tool_call>", .one }, .{ "[TOOL_CALLS]", .list }, .{ "<|tool_call|>", .list }, .{ "<|python_tag|>", .parameters } };
        for (marks, 0..) |mark, i| if (e.text.special(mark[0])) |id| {
            // Some write no JSON object after the same mark.
            const odd = switch (i) {
                0 => std.mem.find(u8, e.chat.source, "<function=") != null or std.mem.find(u8, e.chat.source, "<arg_key>") != null,
                1 => e.text.special("[ARGS]") != null,
                else => false,
            };
            if (odd) {
                s.odd_calls = true;
                continue;
            }
            s.table.marks[s.table.mark_count] = id;
            s.table.ways[s.table.mark_count] = mark[1];
            s.table.mark_count += 1;
        };
        var sink: Sink = .{ .codec = codec, .own = .{ .server = s }, .out = &s.closing, .text = s.text };
        try sink.literal(chat.thinkingEnd(&e.chat));
        try sink.flush();
        s.closing_len = sink.count;
        s.again_len = 0;
        s.marks = null;
        if (e.chat.addresses()) if (e.text.special("<|start|>")) |a| if (e.text.special("<|message|>")) |b| if (e.text.special("<|eom|>")) |c| {
            s.marks = .{ .start = a, .message = b, .end = c };
            // Its calls are no objects of JSON.
            s.odd_calls = true;
            var other: Sink = .{ .codec = codec, .own = .{ .server = s }, .out = &s.again, .text = s.text };
            try other.literal(chat.thought_end);
            try other.flush();
            s.again_len = other.count;
        };
        s.known = .{};
        s.cost = .{ .always = e.guess_always };
        try s.rounds.init(s, gap);
        s.passes = .{};
        if (e.decoder.plan.ahead > 0) try s.measure();
        for (0..e.decoder.plan.slots) |slot| try e.decoder.shrink(slot, 0);
    }
    /// How long passes with more and more tokens take. No conversation is
    /// there yet that this could disturb.
    fn measure(s: *Server) !void {
        const plan = &s.e.decoder.plan;
        const all = @min(@min(decoder.decoder.Decoder.linesOf(plan.*), guess.Cost.most_rows), plan.context - 1);
        var points: [16]guess.Cost.Point = undefined;
        var n: usize = 0;
        var rows: usize = 1;
        // The tiles of the products have so many rows: a pass takes longer
        // from one to the next, and hardly within one.
        if (s.rounds.on) for ([_]usize{ 1, 8, 16, 17, 32, 33, 64, 65, 96, 128, 129, 160, 192 }) |one| if (one <= all) {
            points[n] = .{ .rows = one, .ns = std.math.inf(f32) };
            n += 1;
        };
        if (n == 0) while (true) : (rows = @min(all, if (rows == 1) 2 else 2 * rows - 1)) {
            points[n] = .{ .rows = rows, .ns = std.math.inf(f32) };
            n += 1;
            if (rows == all) break;
        };
        // The largest goes first, only to wake the card up.
        _ = try s.time(s.e, all);
        for (0..3) |turn| {
            for (points[0..n]) |*x| x.ns = @min(x.ns, try s.time(s.e, x.rows));
            if (turn == 0 and points[0].ns > 100 * std.time.ns_per_ms) break;
        }
        s.cost.set(points[0..n]);
        if (s.rounds.on) for (points[0..n]) |x| std.debug.print("decoder_engine: {d} rows take {d:.2} ms\n", .{ x.rows, x.ns / 1e6 });
        if (s.e.draft) |small| {
            _ = try s.time(small, 1);
            s.cost.small = @min(try s.time(small, 1), try s.time(small, 1));
        }
        if (s.e.drafter) |x| try s.measureTogether(x);
        if (s.e.ahead) |h| {
            // Some words, so that there is something to read.
            const words: [6]u32 = @splat(0);
            var tokens: [guess.most]u32 = undefined;
            var shares: [guess.most]f32 = undefined;
            for (0..2) |_| {
                for (0..words.len - 1) |i| {
                    var pass: Rows = .{};
                    pass.add(0, i, 0);
                    try s.e.write(pass.tokens[0..1], pass.rows[0..1]);
                }
                const start = s.host.nowNs();
                const found = h.guess(0, &words, tokens[0..plan.ahead], shares[0..plan.ahead]);
                s.cost.small = @as(f32, @floatFromInt(s.host.nowNs() -| start)) / @as(f32, @floatFromInt(@max(1, found)));
            }
        }
    }
    /// How long a drafter's passes take for more and more answers.
    fn measureTogether(s: *Server, x: *decoder.dflash.Drafter) !void {
        const read = 5;
        const words: [read + 1]u32 = @splat(0);
        const plan = &s.e.decoder.plan;
        for (0..plan.slots) |slot| try s.e.decoder.grow(slot, read + 1);
        // Some words for each conversation, so that there is something to go by.
        for (0..read) |at| {
            var pass: Rows = .{};
            for (0..plan.slots) |slot| pass.add(slot, at, 0);
            try s.e.write(pass.tokens[0..pass.n], pass.rows[0..pass.n]);
        }
        var points: [8]guess.Cost.Point = undefined;
        var n: usize = 0;
        const most = @min(plan.slots, x.together());
        var answers: usize = 1;
        while (true) : (answers = @min(most, 2 * answers)) {
            var ns = std.math.inf(f32);
            // The first time wakes the card up.
            for (0..3) |_| {
                var tokens: [engine.most_slots][guess.most]u32 = undefined;
                var shares: [engine.most_slots][guess.most]f32 = undefined;
                var all: [engine.most_slots]decoder.dflash.Wanted = undefined;
                for (all[0..answers], 0..) |*one, slot| one.* = .{ .slot = slot, .tokens = &words, .out = tokens[slot][0..plan.ahead], .shares = shares[slot][0..plan.ahead] };
                const start = s.host.nowNs();
                x.guess(all[0..answers]);
                ns = @min(ns, @as(f32, @floatFromInt(s.host.nowNs() -| start)));
            }
            points[n] = .{ .rows = answers, .ns = ns };
            n += 1;
            if (answers == most) break;
        }
        s.passes.set(points[0..n]);
        if (s.rounds.on) for (points[0..n]) |at| std.debug.print("decoder_engine: guesses for {d} take {d:.2} ms\n", .{ at.rows, at.ns / 1e6 });
        s.cost.small = s.passes.each(1) / @as(f32, @floatFromInt(plan.ahead));
    }
    fn time(s: *Server, e: *engine.Engine, rows: usize) !f32 {
        if (s.rounds.on and e == s.e) return s.rounds.time(s, rows, null);
        var pass: Rows = .{};
        for (0..rows) |i| pass.add(0, i, 0);
        const start = s.host.nowNs();
        try e.write(pass.tokens[0..rows], pass.rows[0..rows]);
        return @floatFromInt(s.host.nowNs() -| start);
    }

    /// Until quit or the end of input.
    pub fn run(s: *Server) !void {
        try s.rounds.settle(s);
        decoder.times.all.lap("start");
        while (!s.ended) {
            try s.poll(s.busy() == 0);
            if (s.ended) break;
            s.step() catch |err| switch (@as(anyerror, err)) {
                error.HostWrite, error.HostRead => return err,
                else => {
                    std.log.err("the graphics card failed: {s}", .{s.e.card.trouble()});
                    for (s.slots) |*slot| if (slot.state != .free) try s.fail(slot.id, code.engine_failed, "the graphics card failed");
                    try s.fail(null, code.engine_lost, "the graphics card failed; the model must be loaded again");
                    return error.EngineLost;
                },
            };
        }
        for (s.slots) |*slot| {
            if (slot.state != .free) try s.done(slot, .cancelled);
            s.keep(slot);
        }
    }
    fn busy(s: *const Server) usize {
        var n: usize = 0;
        for (s.slots) |*slot| n += @intFromBool(slot.state != .free);
        return n;
    }

    // ── Requests ────────────────────────────────────────────────────────

    /// Takes what came in; `wait`: at least one line.
    fn poll(s: *Server, wait: bool) !void {
        var waiting = wait;
        while (true) {
            while (s.lines.next()) |item| {
                waiting = false;
                const line = switch (item) {
                    .line => |line| line,
                    .too_long => {
                        var b: [64]u8 = undefined;
                        try s.fail(null, code.line_too_long, std.fmt.bufPrint(&b, "a line may hold {d} MiB", .{s.longest >> 20}) catch unreachable);
                        continue;
                    },
                };
                const request = protocol.decodeRequestIn(line, &s.store, s.texts) catch |err| {
                    try s.fail(s.store.id, code.bad_request, @errorName(err));
                    continue;
                };
                switch (request) {
                    .quit => s.ended = true,
                    .cancel => |id| for (s.slots) |*slot| {
                        if (slot.state != .free and slot.id == id) slot.cancelled = true;
                    },
                    .look => |x| for (s.slots) |*slot| {
                        if (slot.state == .free or slot.id != x.id) continue;
                        slot.look = x.on and s.shows();
                        slot.look_layer = x.layer;
                    },
                    .generate => |asked| try s.accept(asked),
                    .count => |asked| try s.countOne(asked),
                }
                if (s.ended) return;
            }
            const to = s.lines.space();
            decoder.times.all.lap("requests");
            const n = if (waiting) try s.host.waitRead(to) else try s.host.tryRead(to) orelse return;
            decoder.times.all.lap("waiting for requests");
            if (n == 0) {
                if (s.lines.unfinished()) try s.fail(null, code.bad_request, "the input ended inside a line");
                s.ended = true;
                return;
            }
            s.lines.commit(n);
        }
    }

    /// Null when they do not fit what was loaded.
    fn strengthsOf(s: *const Server, request: *const protocol.Generate) ?decoder.Strengths {
        const given = request.adapters orelse return s.e.usual();
        if (given.len > s.e.adapter_count) return null;
        var out: decoder.Strengths = @splat(0);
        for (given, out[0..given.len]) |x, *to| {
            if (!(@abs(x) <= 100)) return null;
            to.* = x;
        }
        return out;
    }

    fn encode(s: *Server, request: protocol.Generate, messages: []const protocol.Message) !usize {
        for (&s.heard) |*x| x.at = 0;
        var sink: Sink = .{ .codec = s.codec, .own = .{ .server = s }, .out = &s.tokens, .text = s.text };
        try chat.render(.{ .dialect = &s.e.chat, .messages = messages, .tools = request.tools, .thinking = request.thinking, .effort = request.reasoning_effort, .scratch = &s.scratch }, &sink);
        try sink.flush();
        return sink.count;
    }

    /// How long the prompt of a request is. No slot is taken, and what was read
    /// stays; this may come while an answer is written.
    fn countOne(s: *Server, request: protocol.Generate) !void {
        const id = request.id;
        // (their length is known only when they were heard)
        for (request.messages) |message| if (message.sounds.len + message.pictures.len > 0) return s.fail(id, code.bad_request, "only the tokens of texts can be counted");
        const n = s.encode(request, request.messages) catch |err| {
            const full = err == error.TokenCapacity;
            return s.fail(id, if (full) code.context_full else code.bad_request, if (full) "the conversation is longer than any context" else chat.reason(&s.e.chat, err));
        };
        try s.emit(.{ .count = .{ .id = id, .tokens = @intCast(n) } });
    }

    /// A call can be asked for: the model marks its calls, or addresses them.
    pub fn demands(s: *const Server) bool {
        return s.e.blocks == null and s.e.chat.usesTools() and (s.marks != null or (s.table.mark_count > 0 and !s.odd_calls));
    }

    /// Makes the forms of the request, if it has any.
    fn formOf(s: *Server, request: *const protocol.Generate) !void {
        s.form.reset();
        const must = request.tool_choice != .auto;
        // (an answer does not come when a call must)
        if (request.form.len > 0 and !must) try s.form.open(request.form);
        const only = switch (request.tool_choice) {
            .name => |tool| tool,
            else => "",
        };
        // Instead of an answer in a form only a real call may come.
        if (request.tools.len > 0 and (request.tool_forms or request.form.len > 0 or must)) try s.form.openToolsBut(request.tools, request.tool_forms, only);
        if (s.form.node_count > 0 and !s.table.ready) s.table.build(Texts{ .text = &s.e.text });
    }

    /// Takes the recordings of a request in and puts their marks into its
    /// texts. False: refused, and said why.
    fn hear(s: *Server, request: *const protocol.Generate) !bool {
        s.heard = @splat(.{});
        var n: usize = 0;
        var used: usize = 0;
        for (@constCast(request.messages)) |*message| if (message.sounds.len > 0) {
            const x = s.e.ears orelse {
                try s.fail(request.id, code.no_hearing, "this engine can not hear recordings: it was started without a file for hearing");
                return false;
            };
            if (n == 0) {
                x.begin();
                for (s.slots) |*slot| if (slot.state != .free) for (&slot.heard) |*h| if (h.at > 0) x.need(h.hash);
            }
            const start = used;
            var from: usize = 0;
            for (message.sounds) |sound| {
                const known = x.add(sound.source) catch |err| {
                    const name: []const u8, const why: []const u8 = switch (err) {
                        error.Unreadable => .{ code.sound_unreadable, "can not be read" },
                        error.NotWave => .{ code.sound_unsupported, "is not a WAVE file" },
                        error.Unsupported => .{ code.sound_unsupported, "is a WAVE file of a rare kind that is not read here" },
                        error.Empty => .{ code.sound_unsupported, "has no sound in it" },
                        error.TooLong => .{ code.sound_too_large, std.fmt.comptimePrint("does not fit: at most {d} minutes can be held at a time", .{ears.most_minutes}) },
                        error.TooMany => .{ code.sound_too_large, std.fmt.comptimePrint("is one too many: at most {d} can be held at a time", .{ears.most}) },
                        error.NotEnoughMemory => .{ code.sound_too_large, "needs more memory than there is" },
                    };
                    var b: [160]u8 = undefined;
                    try s.fail(request.id, name, std.fmt.bufPrint(&b, "recording {d} {s}", .{ n + 1, why }) catch unreachable);
                    return false;
                };
                s.heard[n] = .{ .hash = known.hash, .rows = known.rows };
                const mark = chat.soundMark(n);
                for ([2][]const u8{ message.content[from..sound.at], &mark }) |text| {
                    if (text.len > s.marked.len - used) {
                        try s.fail(request.id, code.bad_request, "the conversation's text is too long");
                        return false;
                    }
                    @memcpy(s.marked[used..][0..text.len], text);
                    used += text.len;
                }
                from = sound.at;
                n += 1;
            }
            const rest = message.content[from..];
            if (rest.len > s.marked.len - used) {
                try s.fail(request.id, code.bad_request, "the conversation's text is too long");
                return false;
            }
            @memcpy(s.marked[used..][0..rest.len], rest);
            used += rest.len;
            message.content = s.marked[start..used];
        };
        return true;
    }

    /// The request's text is gone when the next line is read, so all of it
    /// that counts is taken here.
    fn accept(s: *Server, request: protocol.Generate) !void {
        const id = request.id;
        const start = s.host.nowNs();
        decoder.times.all.lap("requests: lines");
        const context = s.e.decoder.plan.context;
        if (s.busy() == s.slots.len) return s.fail(id, code.busy, if (s.slots.len == 1) "another answer is being written" else "as many answers are being written as were asked for at the start");
        for (s.slots) |*slot| if (slot.state != .free and slot.id == id) return s.fail(id, code.bad_request, "this id is in use");
        const strengths = s.strengthsOf(&request) orelse return s.fail(id, code.bad_request, "adapters must be a list with at most one number, up to 100, for each loaded adapter");
        for (request.messages) |message| if (message.pictures.len > 0) return s.fail(id, code.no_vision, "this engine cannot see pictures");
        if (request.sampling.problem()) |problem| return s.fail(id, code.invalid_sampling, problem);
        const must = request.tool_choice != .auto;
        if (must and request.tools.len == 0) return s.fail(id, code.bad_request, "a tool must be called and there are no tools");
        if (must and !s.demands()) return s.fail(id, code.bad_request, "this model's calls have no mark that is known here, so it can not be made to call a tool");
        s.formOf(&request) catch return s.fail(id, code.bad_request, s.form.problem());
        if (s.form.node_count > 0 and s.e.blocks != null) return s.fail(id, code.bad_request, "a diffusion model fills in its words out of order, so its answer can not be held to a form");
        const talks = s.marks != null and s.form.tool_count > 0;
        if (talks) if (talk.wrong(&s.form)) |problem| return s.fail(id, code.bad_request, problem);
        if (s.form.tool_count > 0 and s.odd_calls and !talks) return s.fail(id, code.bad_request, "this model writes its tool calls in a way that can not be held to a form");
        if (request.form.len > 0 and request.tools.len > 0 and s.table.mark_count == 0 and !talks) return s.fail(id, code.bad_request, "this model's tool calls have no mark, so it can not have tools and a form at once");

        if (!try s.hear(&request)) return;
        decoder.times.all.lap("requests: form");

        // Room for an answer is part of what must fit when it may be shortened.
        const kept = if (request.shorten) context - @min(context / 2, if (request.max_tokens == 0) context / 4 else request.max_tokens) else context;
        var messages = request.messages;
        var count: anyerror!usize = s.encode(request, messages);
        if (request.shorten and tooLong(count, kept)) {
            // The system message stays, and the rest begins with a question.
            const head = @intFromBool(messages.len > 0 and messages[0].role == .system);
            const all = @constCast(messages);
            var least: usize = head + 1;
            var most: usize = 0;
            for (messages, 0..) |m, i| if (m.role == .user) {
                most = i;
            };
            while (least <= most) {
                var middle = least + (most - least) / 2;
                while (middle < most and messages[middle].role != .user) middle += 1;
                const system = all[middle - 1];
                if (head == 1) all[middle - 1] = messages[0];
                count = s.encode(request, all[middle - head ..]);
                all[middle - 1] = system;
                if (tooLong(count, kept)) least = middle + 1 else {
                    messages = all[middle - head ..];
                    most = middle - 1;
                    while (most >= least and all[most].role != .user) most -= 1;
                }
            }
            // The tokens of the shortest cut that fits.
            const cut = messages.len != request.messages.len;
            if (cut and head == 1) all[all.len - messages.len] = all[0];
            count = s.encode(request, messages);
        }
        decoder.times.all.lap("requests: tokens");
        const n = count catch |err| {
            const full = err == error.TokenCapacity;
            return s.fail(id, if (full) code.context_full else code.bad_request, if (full) "the conversation does not fit the context" else chat.reason(&s.e.chat, err));
        };
        var b: [160]u8 = undefined;
        if (n >= context) return s.fail(id, code.context_full, std.fmt.bufPrint(&b, "the conversation takes {d} tokens and the context holds {d}", .{ n, context }) catch unreachable);
        if (n == 0) return s.fail(id, code.bad_request, "the conversation is empty");
        const tokens = s.tokens[0..n];
        if (ears.isSound(tokens[n - 1])) return s.fail(id, code.bad_request, "this model's chat template ends with a recording, which it can not answer to");

        const account = accountOf(request.account);
        const slot = s.place(tokens, &strengths, account);
        slot.asked = account;
        slot.paused = false;
        slot.late = .{};
        s.turn += 1;
        const room = context - n;
        const limit = if (request.max_tokens == 0) room else @min(request.max_tokens, room);
        slot.state = .reading;
        slot.id = id;
        slot.turn = s.turn;
        slot.prepared = false;
        slot.cancelled = false;
        slot.prompt = n;
        slot.dropped = request.messages.len - messages.len;
        slot.settings = request.sampling;
        slot.limit = limit;
        // Half of the answer unless the request says, and always so little
        // that the closing and an eighth of the answer still fit.
        const spare = s.closing_len + @max(1, limit / 8);
        slot.budget = if (!request.thinking or s.e.blocks != null or s.closing_len == 0 or limit <= spare) null else @min(request.thinking_budget orelse (limit / 2), limit - spare);
        slot.reader.begin(s.marks != null, if (chat.forUser(request.thinking, request.tools)) .user else .head, request.tools);
        slot.tools = request.tools.len > 0;
        slot.closed = false;
        // It writes to itself first whether it was asked to think or not.
        if (slot.reader.on and !request.thinking and slot.tools and limit > spare) slot.budget = 0;
        slot.joiner = .{};
        // Those that fill in blocks may answer without having thought.
        slot.splitter = .init(request.thinking and s.e.blocks == null);
        // JSON that was asked for is no call.
        slot.calls = .{ .on = request.tools.len > 0 and (request.form.len == 0 or must) };
        if (s.form.node_count > 0) slot.held.form.* = s.form else slot.held.form.reset();
        slot.held.begin(request.tools.len > 0);
        slot.once = request.tool_choice == .name;
        slot.talk.on = false;
        if (talks) {
            // Only the answer to the user is read as JSON.
            if (slot.held.mode != .form) slot.held.mode = .none;
            slot.talk.table = &s.table;
            slot.talk.form = slot.held.form;
            slot.talk.marks = .{ .start = s.marks.?.start, .message = s.marks.?.message, .over = s.marks.?.end, .ends = s.e.text.ends[0..s.e.text.end_count] };
            slot.talk.must = must;
            slot.talk.once = slot.once;
            slot.talk.formed = slot.held.mode == .form;
            // A thought that was not asked for is closed at once, when there is
            // room for that.
            slot.talk.thinks = request.thinking or slot.budget != null;
            slot.talk.begin();
        } else if (must) slot.held.demand();
        slot.thought = 0;
        slot.form_ns = 0;
        slot.finder = .{};
        try slot.finder.init(request.stop);
        slot.look = request.look and s.shows();
        slot.look_layer = request.look_layer;
        slot.passes = 0;
        slot.start = start;
        slot.write_start = null;
        slot.reported = 0;
        slot.reused = 0;
        slot.guess_count = 0;
        slot.guessed = 0;
        slot.right = 0;
        slot.found = 0;
        slot.asked_small = false;
        slot.block = .{};
        const ahead = if (request.guess) s.e.decoder.plan.ahead else 0;
        slot.trust = if (s.rounds.on) .initShared(ahead, &s.known) else .init(ahead, &s.known);
        @memcpy(slot.next[0..n], tokens);
        slot.heard = s.heard;
        // Until its turn `strengths` says what its memory was made with.
        s.askedOf(slot).* = strengths;
    }
    fn tooLong(count: anyerror!usize, kept: usize) bool {
        return (count catch |err| return err == error.TokenCapacity) >= kept;
    }
    var wanted: [engine.most_slots]decoder.Strengths = undefined;
    pub fn askedOf(s: *Server, slot: *const Slot) *decoder.Strengths {
        return &wanted[s.numberOf(slot)];
    }
    pub fn numberOf(s: *const Server, slot: *const Slot) usize {
        return (@intFromPtr(slot) - @intFromPtr(s.slots.ptr)) / @sizeOf(Slot);
    }

    /// The free slot that suits best, with how much of it can stay.
    fn place(s: *Server, tokens: []const u32, strengths: *const decoder.Strengths, account: Account) *Slot {
        var best: ?*Slot = null;
        var best_goes_on = false;
        for (s.slots) |*slot| if (slot.state == .free) {
            const most = @min(slot.read, tokens.len - 1);
            slot.common = if (slot.account == account and std.mem.eql(f32, &slot.strengths, strengths)) std.mem.findDiff(u32, slot.tokens[0..most], tokens[0..most]) orelse most else 0;
            slot.common = s.e.decoder.reusable(s.numberOf(slot), slot.common);
            // The same conversation, or only the same beginning.
            const goes_on = slot.common > 0 and 2 * slot.common >= slot.read;
            const better = if (best) |b| if (goes_on != best_goes_on) goes_on else if (goes_on) slot.common > b.common else if ((slot.read == 0) != (b.read == 0)) slot.read == 0 else slot.turn < b.turn else true;
            if (better) {
                best = slot;
                best_goes_on = goes_on;
            }
        };
        return best.?;
    }

    // ── The work ────────────────────────────────────────────────────────

    /// A part of a prompt, and a token for every answer.
    fn step(s: *Server) !void {
        if (s.rounds.on) return s.rounds.step(s);
        for (s.slots) |*slot| if (slot.cancelled and slot.state != .free) {
            slot.cancelled = false;
            try s.done(slot, .cancelled);
        };
        var reading: ?*Slot = null;
        var writing = false;
        for (s.slots) |*slot| switch (slot.state) {
            .free => {},
            .writing => writing = true,
            .reading => if (reading == null or slot.turn < reading.?.turn) {
                reading = slot;
            },
        };
        if (reading) |slot| try s.readSome(slot, writing);
        try s.writeAll();
    }

    /// Brings the slot to where the new conversation parts from the old, or
    /// to what the disk has of it.
    pub fn prepare(s: *Server, slot: *Slot) void {
        const e = s.e;
        const next = slot.next[0..slot.prompt];
        const number = s.numberOf(slot);
        if (2 * slot.common < slot.read) s.keep(slot);
        slot.strengths = s.askedOf(slot).*;
        slot.account = slot.asked;
        e.decoder.strengths[number] = slot.strengths;
        slot.read = s.blocksOf(slot.common);
        slot.drafted = @min(slot.drafted, slot.common);
        if (e.draft) |small| slot.drafted = small.decoder.reusable(number, slot.drafted);
        if (e.drafter) |x| x.cut(number, slot.common);
        if (e.shelf) |*shelf| if (next.len - slot.read > decoder.shelf.least) {
            if (shelf.find(&e.decoder, s.printOf(slot), next[0 .. next.len - 1])) |found| if (found.common >= slot.read + decoder.shelf.least) {
                if (shelf.load(&e.decoder, number, &found)) slot.read = s.blocksOf(found.common) else |err| {
                    std.log.warn("a kept conversation can not be read: {s}", .{@errorName(err)});
                    slot.read = 0;
                }
            };
        };
        @memcpy(slot.tokens[0..next.len], next);
        slot.len = next.len;
        slot.reused = slot.read;
        slot.prepared = true;
    }
    /// Under what the memory of a slot is kept on the disk.
    fn printOf(s: *const Server, slot: *const Slot) u64 {
        const its = s.e.printOf(&slot.strengths);
        return if (slot.account == 0) its else std.hash.Wyhash.hash(its, std.mem.asBytes(&slot.account));
    }
    /// Puts what the slot has read on the disk.
    pub fn keep(s: *Server, slot: *Slot) void {
        const shelf = if (s.e.shelf) |*x| x else return;
        shelf.save(&s.e.decoder, s.numberOf(slot), s.printOf(slot), slot.tokens[0..slot.read]) catch |err|
            std.log.warn("a conversation can not be kept on the disk: {s}", .{@errorName(err)});
    }

    /// Tokens of a prompt between two of the answers that are written.
    pub fn sharedBatch(s: *const Server) usize {
        const usual: usize = if (s.e.card.m != null) share.card else share.processor;
        return @min(s.e.decoder.batch, @max(s.e.decoder.plan.block, s.blocksOf(if (s.e.shared_batch > 0) s.e.shared_batch else usual)));
    }
    /// So many tokens cut to whole blocks, when the model writes in blocks.
    fn blocksOf(s: *const Server, n: usize) usize {
        return n - n % s.e.decoder.plan.block;
    }
    /// How much of its prompt a slot reads before it writes: all but the last
    /// token, which goes with the answers' tokens, or all full blocks.
    pub fn toRead(s: *const Server, slot: *const Slot) usize {
        return if (s.e.blocks != null) s.blocksOf(slot.prompt) else slot.prompt - 1;
    }
    fn readSome(s: *Server, slot: *Slot, shared: bool) !void {
        if (!slot.prepared) s.prepare(slot);
        const left = s.toRead(slot) - slot.read;
        if (left > 0) {
            var most = s.e.decoder.batch;
            if (shared) most = s.sharedBatch();
            var n: usize = @min(left, most);
            try s.report(slot);
            const stop: Stop = .{ .s = s, .slot = slot };
            // Words, or rows of one window of a recording.
            var rows: ?[]const f32 = null;
            for (&slot.heard) |*h| if (h.at > 0) {
                if (slot.read < h.at) {
                    n = @min(n, h.at - slot.read);
                } else if (slot.read < h.at + h.rows) {
                    const row = slot.read - h.at;
                    const inside = row % ears.rows_each;
                    n = @min(n, ears.rows_each - inside);
                    const width = s.e.model.width;
                    const window = s.e.ears.?.window(h.hash, row / ears.rows_each, .{ .context = @constCast(&stop), .requested = &Stop.asked }) catch return;
                    rows = window[inside * width ..][0 .. n * width];
                    break;
                }
            };
            const watched = slot.look and s.watch(&.{});
            defer s.e.looked = null;
            s.e.read(s.numberOf(slot), slot.tokens[slot.read..][0..n], rows, slot.read, stop) catch |err| return if (err == error.Cancelled) {} else err;
            if (watched) try s.tellBlock(slot, n);
            slot.read += n;
        }
        if (slot.read < s.toRead(slot)) return;
        try s.report(slot);
        if (!slot.settings.greedy()) slot.sampler.begin(slot.settings, slot.tokens[0..slot.prompt]);
        slot.state = .writing;
    }
    const Stop = struct {
        s: *Server,
        slot: *Slot,
        /// New requests are taken in the meantime; they wait for their turn.
        pub fn now(stop: Stop) bool {
            stop.s.poll(false) catch return true;
            return stop.slot.cancelled or stop.s.ended;
        }
        fn asked(raw: ?*anyopaque) bool {
            const stop: *const Stop = @ptrCast(@alignCast(raw.?));
            return stop.now();
        }
    };

    /// Tokens for one pass, each with its place; the engine takes no more
    /// than this many.
    const Rows = struct {
        tokens: [engine.most_slots]u32 = undefined,
        rows: [engine.most_slots]decoder.Row = undefined,
        n: usize = 0,

        fn add(r: *Rows, slot: usize, at: usize, token: u32) void {
            r.tokens[r.n] = token;
            r.rows[r.n] = .{ .slot = @intCast(slot), .place = @intCast(at) };
            r.n += 1;
        }
    };
    fn writeAll(s: *Server) !void {
        if (s.e.blocks != null) return s.fillAll();
        try s.guessAll();
        var pass: Rows = .{};
        var first: [engine.most_slots]usize = undefined;
        for (s.slots, first[0..s.slots.len], 0..) |*slot, *at, i| if (slot.state == .writing) {
            at.* = pass.n;
            pass.add(i, slot.read, slot.tokens[slot.read]);
            for (slot.guesses[0..slot.guess_count], slot.read + 1..) |token, spot| pass.add(i, spot, token);
        };
        if (pass.n == 0) return;
        var some: [engine.most_slots]bool = undefined;
        for (pass.rows[0..pass.n], some[0..pass.n]) |row, *to| to.* = s.slots[row.slot].look;
        const watched = std.mem.findScalar(bool, some[0..pass.n], true) != null and s.watch(some[0..pass.n]);
        defer s.e.looked = null;
        const start = s.host.nowNs();
        try s.e.write(pass.tokens[0..pass.n], pass.rows[0..pass.n]);
        var answers: usize = 0;
        for (s.slots) |*slot| answers += @intFromBool(slot.state == .writing);
        s.cost.saw(pass.n, pass.n - answers, @floatFromInt(s.host.nowNs() -| start));
        const worth = s.cost.worth(answers);
        for (s.slots, first[0..s.slots.len]) |*slot, at| if (slot.state == .writing) {
            if (slot.write_start == null) slot.write_start = s.host.nowNs();
            const made = slot.guess_count;
            slot.guess_count = 0;
            slot.guessed += made;
            // The scores after a guess count as long as the answer went the
            // way of the guesses.
            var right: usize = 0;
            // Told before the words that come of it: with the last of them the
            // answer is over.
            const told = watched and some[at];
            const start_read = slot.read;
            defer slot.passes += @intFromBool(told);
            while (true) {
                if (told) try s.tell(slot, at, right, start_read, pass.n, true);
                slot.read += 1;
                // The words that close its thinking are read before it goes on.
                if (slot.read == slot.len) try s.go(slot, at + right);
                if (slot.state != .writing) break;
                // The first is held against the answer also when it was not
                // read: so its kind earns trust.
                const hit = right < slot.found and slot.tokens[slot.read] == slot.guesses[right];
                if (right < made or (right == 0 and slot.found > 0)) slot.trust.learn(slot.kinds[right], hit);
                if (right == made or !hit) break;
                right += 1;
                slot.right += 1;
            }
            if (told and slot.state == .writing) for (right + 1..made + 1) |r| try s.tell(slot, at, r, start_read, pass.n, false);
            slot.drafted = @min(slot.drafted, slot.read);
            slot.found = 0;
            if (slot.asked_small) {
                slot.asked_small = false;
                slot.trust.asked(@as(f32, @floatFromInt(right)) * worth - slot.spent - s.cost.more(pass.n - made, made), false);
                s.known = slot.trust;
            }
        };
    }

    // ── What happens in the model ───────────────────────────────────────

    pub fn shows(s: *const Server) bool {
        return !s.rounds.on and s.e.blocks == null and s.e.model.layers.len <= looking.most_layers;
    }
    var clock: *stdio.Host = undefined;
    fn nanos() u64 {
        return clock.nowNs();
    }
    /// The next pass is looked at. False: there is no room for it.
    fn watch(s: *Server, which: []const bool) bool {
        clock = s.host;
        if (!s.e.look.open(&s.e.decoder, &nanos)) return false;
        s.e.look.begin(which);
        s.e.looked = &s.e.look;
        return true;
    }
    fn micros(ns: u64) u32 {
        return std.math.lossyCast(u32, (ns + 500) / 1000);
    }
    /// What every report has.
    fn timesOf(s: *Server, slot: *const Slot, used: *usize) protocol.Seen {
        const l = &s.e.look;
        const ops = opsOf(&s.e.model);
        var times: [(looking.most_layers + 1) * looking.op_count]u32 = undefined;
        const columns = s.e.model.layers.len + 1;
        for (l.ns[0..columns], 0..) |*from, c| {
            for (ops, 0..) |op, o| times[c * ops.len + o] = micros(from[@backingInt(op)]);
        }
        defer s.look_ns = 0;
        return .{
            .id = slot.id,
            .pass = slot.passes,
            .at = @intCast(slot.read),
            .us = micros(l.card_ns),
            .other_us = micros(l.other_ns),
            .processor_us = micros(l.processor_ns),
            .cost_us = micros(l.watching_ns + s.look_ns),
            .times = protocol.writeNumbers(&s.parts, used, times[0 .. columns * ops.len]),
        };
    }
    /// A part of a prompt that was read at once.
    fn tellBlock(s: *Server, slot: *Slot, n: usize) !void {
        const start = s.host.nowNs();
        var used: usize = 0;
        var seen = s.timesOf(slot, &used);
        seen.read = @intCast(n);
        if (n == 1) seen.text = s.word(slot.tokens[slot.read], &used);
        slot.passes += 1;
        try s.emit(.{ .look = seen });
        s.look_ns += s.host.nowNs() -| start;
    }
    /// A word of an answer, or one that was guessed: the row `r` after `at`,
    /// where the first stands at `from` in the conversation.
    fn tell(s: *Server, slot: *Slot, at: usize, r: usize, from: usize, rows: usize, right: bool) !void {
        const start = s.host.nowNs();
        const l = &s.e.look;
        const m = &s.e.model;
        const row = at + r;
        var used: usize = 0;
        var seen = s.timesOf(slot, &used);
        seen.at = @intCast(from + r);
        seen.row = @intCast(r);
        seen.rows = @intCast(rows);
        seen.kept = right;
        seen.text = s.word(if (r == 0) slot.tokens[from] else slot.guesses[r - 1], &used);
        {
            var tokens: [5]u32 = undefined;
            var shares: [5]f32 = undefined;
            var texts: [5][]const u8 = undefined;
            guess.likely(s.e.scores(row), &tokens, &shares);
            for (tokens, &texts) |one, *text| text.* = s.word(one, &used);
            seen.next = protocol.writeWords(s.parts[used..], &texts, &shares);
            used += seen.next.len;
        }
        if (s.allKnown("squares")) {
            var strength: [looking.most_layers]f32 = undefined;
            for (strength[0..m.layers.len], 0..) |*x, layer| x.* = l.strength(layer, row);
            seen.strength = protocol.writeNumbers(&s.parts, &used, strength[0..m.layers.len]);
        }
        if (m.experts > 0) s.tellExperts(&seen, row, &used);
        if (s.allKnown("backs")) s.tellBack(slot, &seen, row, from, &used);
        if (slot.look_layer) |layer| if (layer < m.layers.len) {
            const its = l.known[layer];
            seen.layer = layer;
            if (its.experts) seen.scores = protocol.writeNumbers(&s.parts, &used, l.votesOf(layer, row));
            var values: [looking.form.cells]f32 = undefined;
            if (its.squares) seen.values = protocol.writeNumbers(&s.parts, &used, l.values(layer, row, &values));
        };
        try s.emit(.{ .look = seen });
        s.look_ns += s.host.nowNs() -| start;
    }
    fn allKnown(s: *const Server, comptime what: []const u8) bool {
        return for (s.e.look.known[0..s.e.model.layers.len]) |*x| {
            if (!@field(x, what)) break false;
        } else true;
    }
    fn tellExperts(s: *Server, seen: *protocol.Seen, row: usize, used: *usize) void {
        const l = &s.e.look;
        const m = &s.e.model;
        const extra = @intFromBool(m.family.shared);
        const most = most_choices;
        const each = m.experts_used;
        if (m.layers.len * each > most) return;
        var experts: [most]u32 = undefined;
        var shares: [most + looking.most_layers]u32 = undefined;
        for (0..m.layers.len) |layer| {
            // A plain layer among them has none: that is a share of nothing.
            const its = l.known[layer].experts;
            for (experts[layer * each ..][0..each], shares[layer * (each + 1) ..][0..each], 0..) |*e, *part, k| {
                e.* = if (its) l.chosenOf(layer, row)[k] else 0;
                part.* = if (its) thousandths(l.sharesOf(layer, row)[k]) else 0;
            }
            shares[layer * (each + 1) + each] = if (its and extra == 1) thousandths(l.aloneOf(layer, row)) else 0;
        }
        seen.experts = protocol.writeNumbers(&s.parts, used, experts[0 .. m.layers.len * each]);
        seen.shares = protocol.writeNumbers(&s.parts, used, shares[0 .. m.layers.len * (each + 1)]);
    }
    const most_choices = 1280;
    fn thousandths(x: f32) u32 {
        return @intFromFloat(@round(1000 * std.math.clamp(x, 0, 1)));
    }
    /// Where in the text its layers look, and at which words.
    fn tellBack(s: *Server, slot: *const Slot, seen: *protocol.Seen, row: usize, from: usize, used: *usize) void {
        const l = &s.e.look;
        const layers = s.e.model.layers.len;
        const looks = looksOf(layers);
        var spread: [looking.most_layers * looking.form.parts]u32 = undefined;
        var places: [most_named]u32 = undefined;
        var shares: [most_named]f32 = undefined;
        var texts: [most_named][]const u8 = undefined;
        var same: [most_named]?u32 = @splat(null);
        const n = layers * looks;
        // The words themselves stand behind what goes into the report.
        var letters: [most_named * most_letters]u8 = undefined;
        var filled: usize = 0;
        for (0..layers) |layer| {
            var parts: [looking.form.parts]f32 = undefined;
            var best: [looking.form.tops]Look.Back = undefined;
            l.lookedAt(layer, row, seen.at, &parts, &best);
            for (parts, spread[layer * parts.len ..][0..parts.len]) |x, *to| to.* = thousandths(x);
            for (best[0..looks], layer * looks..) |one, i| {
                places[i] = one.at;
                shares[i] = one.share;
                texts[i] = "";
                same[i] = for (places[0..i], 0..) |before, k| {
                    if (before == one.at) break if (same[k]) |x| x else @intCast(k);
                } else null;
                if (same[i] != null) continue;
                // The guesses that it was read with, right or not.
                const token = if (one.at > from) slot.guesses[one.at - from - 1] else slot.tokens[one.at];
                var end = used.*;
                texts[i] = shortened(s.word(token, &end), letters[filled..][0..most_letters]);
                filled += texts[i].len;
            }
        }
        seen.spread = protocol.writeNumbers(&s.parts, used, spread[0 .. layers * looking.form.parts]);
        const words = protocol.writeWordsAgain(s.parts[used.*..], texts[0..n], same[0..n], shares[0..n]);
        if (words.len == 0) return;
        used.* += words.len;
        seen.earlier = words;
        seen.back = protocol.writeNumbers(&s.parts, used, places[0..n]);
    }
    const most_named = 640;
    const most_letters = 24;
    /// How many words of each layer are named.
    pub fn looksOf(layers: usize) usize {
        return @min(looking.form.tops, most_named / @max(1, layers));
    }
    fn shortened(text: []const u8, to: []u8) []const u8 {
        var n = @min(text.len, to.len);
        while (n > 0 and n < text.len and text[n] & 0xc0 == 0x80) n -= 1;
        @memcpy(to[0..n], text[0..n]);
        return to[0..n];
    }
    /// A token as it can be shown; part of a character is shown as unknown,
    /// and a token that is no text as nothing.
    fn word(s: *Server, token: u32, used: *usize) []const u8 {
        if (token >= s.e.text.texts.len) return "";
        var raw: [chat.max_token_bytes]u8 = undefined;
        const got = s.codec.decode(token, false, &raw) catch return "";
        const kept = serve.shown(got, s.parts[used.*..]);
        used.* += kept.len;
        return kept;
    }
    /// The steps of a layer that this model has.
    pub fn opsOf(m: *const decoder.model.Model) []const looking.Op {
        if (m.experts == 0) return &.{ .look_back, .work, .word };
        for (m.layers) |*l| if (l.router.out == 0) return &.{ .look_back, .work, .pick, .experts, .word };
        return &.{ .look_back, .pick, .experts, .word };
    }

    // ── Blocks ──────────────────────────────────────────────────────────

    /// A round for each answer of a diffusion model.
    fn fillAll(s: *Server) !void {
        const size = s.e.decoder.plan.block;
        for (s.slots, 0..) |*slot, i| if (slot.state == .writing) {
            if (slot.len - slot.read == size) {
                try s.e.read(i, slot.tokens[slot.read..][0..size], null, slot.read, engine.Never{});
                slot.read += size;
                slot.block.round = 0;
            }
            const b = &slot.block;
            if (b.round == 0) b.begin(slot.tokens[slot.read..slot.len]);
            const sampler: ?*Sampler = if (slot.settings.greedy()) null else slot.sampler;
            s.e.fill(i, b, slot.read, sampler) catch |err| switch (err) {
                error.InvalidLogits => {
                    slot.state = .free;
                    try s.fail(slot.id, code.engine_failed, "the model gave numbers that are none");
                    continue;
                },
                else => return err,
            };
            if (slot.write_start == null) slot.write_start = s.host.nowNs();
            // Words with no blank before them are a part of the answer.
            while (slot.state == .writing and slot.len - slot.read < size and b.has(slot.len - slot.read)) {
                const token = b.cells[slot.len - slot.read];
                if (token == s.e.text.ends[0]) {
                    try s.finish(slot, .stop);
                } else if (try s.add(slot, token)) {
                    try s.done(slot, .stop);
                } else if (slot.written() == slot.limit) try s.finish(slot, .length);
            }
            if (slot.state == .writing) try s.showBlock(slot);
        };
    }
    /// The rest of the block as it stands, up to where the answer ends. What
    /// it says is not final before it comes as a delta.
    fn showBlock(s: *Server, slot: *const Slot) !void {
        const size = s.e.decoder.plan.block;
        const texts: Texts = .{ .text = &s.e.text };
        var text: [8 << 10]u8 = undefined;
        var n: usize = 0;
        for (slot.len - slot.read..size) |i| {
            if (n + chat.max_token_bytes > text.len) break;
            const token = slot.block.cells[i];
            if (slot.block.has(i) and token == s.e.text.ends[0]) break;
            const one = if (slot.block.has(i)) texts.of(token, text[n..]) else " \u{b7}";
            std.mem.copyForwards(u8, text[n..][0..one.len], one);
            n += one.len;
        }
        try s.emit(.{ .block = .{
            .id = slot.id,
            .channel = if (slot.thinking()) .reasoning else .text,
            .text = blocks.whole(text[0..n]),
            .step = @intCast(slot.block.round),
            .steps = @intCast(s.e.blocks.?.rounds),
        } });
    }

    // ── Guesses ─────────────────────────────────────────────────────────

    pub fn guessAll(s: *Server) !void {
        var wants: [engine.most_slots]usize = undefined;
        var answers: usize = 0;
        for (s.slots) |*slot| answers += @intFromBool(slot.state == .writing);
        // Those that are written together share the drafter's pass.
        if (s.e.drafter != null) s.cost.small = s.passes.each(@max(1, answers)) / @as(f32, @floatFromInt(@max(1, s.e.decoder.plan.ahead)));
        var some = false;
        for (s.slots, wants[0..s.slots.len]) |*slot, *want| {
            want.* = 0;
            if (slot.state != .writing or slot.read + 1 != slot.len) continue;
            // One token comes without a guess.
            const most = @min(slot.trust.most, slot.limit - slot.written() - 1);
            if (most == 0) continue;
            if (s.e.look_up) {
                const far = if (s.rounds.on) @min(@max(most, s.e.decoder.plan.reach), slot.limit - slot.written() - 1) else most;
                const same = guess.lookUp(slot.tokens[0..slot.len], slot.guesses[0..far]);
                // What follows may be a recording, which nobody writes.
                const words = for (slot.guesses[0..far], 0..) |token, i| {
                    if (ears.isSound(token)) break i;
                } else far;
                if (same > 0 and words > 0) {
                    slot.found = words;
                    for (slot.kinds[0..words], slot.chances[0..words], same..) |*kind, *chance, n| {
                        kind.* = guess.kindOfMatch(n);
                        chance.* = slot.trust.chance(kind.*);
                    }
                    const drafts = s.rounds.on and s.e.drafter != null and slot.trust.rest == 0 and !slot.hears();
                    if (if (drafts) s.cost.instead(answers, slot.chances[0..words], slot.trust.drawn, s.passes.each(answers) / s.cost.unit) else s.cost.best(answers, answers, slot.chances[0..words]) > 0) continue;
                    slot.looked = .{ .place = slot.len, .token = slot.guesses[0], .kind = slot.kinds[0] };
                }
            }
            // The small model has no ears.
            if ((s.e.draft == null and s.e.ahead == null and s.e.drafter == null) or slot.hears() or (!((s.rounds.on or s.cost.another(answers, answers, most, 0.95)) and slot.trust.asks()) and !s.cost.always)) continue;
            slot.found = 0;
            want.* = most;
            some = true;
        }
        if (some) if (s.e.drafter) |x| s.guessTogether(x, wants[0..s.slots.len]) else if (s.e.ahead) |h| s.lookAhead(h, wants[0..s.slots.len], answers) else try s.draft(s.e.draft.?, wants[0..s.slots.len], answers);
        var rows = answers;
        for (s.slots) |*slot| if (slot.found > 0) {
            if (slot.talk.on and !slot.talk.answering()) {
                slot.found = slot.talk.fitting(slot.guesses[0..slot.found]);
            } else if (slot.held.mode != .none and !slot.thinking()) slot.found = slot.held.fitting(slot.guesses[0..slot.found]);
            slot.guess_count = if (s.rounds.on) slot.found else s.cost.best(answers, rows, slot.chances[0..slot.found]);
            rows += slot.guess_count;
        };
        const room = decoder.decoder.Decoder.linesOf(s.e.decoder.plan);
        if (rows == answers or (rows <= room and !s.rounds.on)) return;
        var counts: [engine.most_slots]usize = undefined;
        var chances: [engine.most_slots][]const f32 = undefined;
        for (s.slots, counts[0..s.slots.len], chances[0..s.slots.len]) |*slot, *count, *its| {
            count.* = slot.guess_count;
            its.* = slot.chances[0..slot.found];
        }
        if (s.rounds.on) s.cost.choose(answers, (s.rounds.besides() + if (s.e.drafter != null) s.passes.of[answers] else 0) / s.cost.unit, counts[0..s.slots.len], chances[0..s.slots.len], room - answers) else guess.Cost.fit(counts[0..s.slots.len], chances[0..s.slots.len], room - answers);
        for (s.slots, counts[0..s.slots.len]) |*slot, count| slot.guess_count = count;
    }
    /// The drafter guesses for all of these answers at once. What it takes is
    /// paid for whole blocks, so that all it says is kept: how much of that is
    /// read with the next tokens is decided by what reading it costs.
    fn guessTogether(s: *Server, x: *decoder.dflash.Drafter, wants: []const usize) void {
        var shares: [engine.most_slots][guess.most]f32 = undefined;
        var tokens: [engine.most_slots][guess.most]u32 = undefined;
        var all: [engine.most_slots]decoder.dflash.Wanted = undefined;
        var n: usize = 0;
        for (s.slots, wants, 0..) |*slot, want, i| if (want > 0 and x.knows(i, slot.len)) {
            all[n] = .{ .slot = i, .tokens = slot.tokens[0..slot.len], .out = tokens[n][0..want], .shares = shares[n][0..want] };
            n += 1;
        };
        if (n == 0) return;
        const start = s.host.nowNs();
        decoder.times.all.add("answers guessed for", n);
        x.guess(all[0..n]);
        const took: f32 = @floatFromInt(s.host.nowNs() -| start);
        s.passes.saw(n, took);
        for (all[0..n]) |*one| {
            const slot = &s.slots[one.slot];
            slot.asked_small = true;
            slot.spent = took / @as(f32, @floatFromInt(n)) / s.cost.unit;
            for (one.out[0..one.found], one.shares[0..one.found]) |token, share_of_it| {
                // The end is for the large model alone to say.
                if (token >= s.e.text.texts.len or s.e.text.isEnd(token)) break;
                const kind = guess.kindOfShare(share_of_it);
                slot.guesses[slot.found] = token;
                slot.kinds[slot.found] = kind;
                slot.chances[slot.found] = slot.trust.chance(kind);
                slot.found += 1;
            }
        }
    }
    /// The head guesses, one conversation after the other: it needs only what
    /// the last pass left behind.
    fn lookAhead(s: *Server, h: *decoder.head.Head, wants: []const usize, answers: usize) void {
        for (s.slots, wants, 0..) |*slot, want, i| if (want > 0) {
            var shares: [guess.most]f32 = undefined;
            var tokens: [guess.most]u32 = undefined;
            const start = s.host.nowNs();
            const n = h.guess(i, slot.tokens[0..slot.len], tokens[0..want], shares[0..want]);
            const took: f32 = @floatFromInt(s.host.nowNs() -| start);
            if (n > 0) s.cost.sawSmall(took / @as(f32, @floatFromInt(n)));
            slot.asked_small = true;
            slot.spent = took / s.cost.unit;
            var all: f32 = 1;
            for (tokens[0..n], shares[0..n]) |token, one| {
                // The end is for the large model alone to say.
                if (token >= s.e.text.texts.len or s.e.text.isEnd(token)) break;
                const kind = guess.kindOfShare(one);
                const chance = slot.trust.chance(kind);
                slot.guesses[slot.found] = token;
                slot.kinds[slot.found] = kind;
                slot.chances[slot.found] = chance;
                slot.found += 1;
                all *= chance;
                if (!s.cost.always and !s.cost.another(answers, answers, slot.found + 1, all)) break;
            }
        };
    }
    /// The small model writes on, for all slots that want guesses at once.
    fn draft(s: *Server, small: *engine.Engine, wants: []usize, answers: usize) !void {
        const plan = &small.decoder.plan;
        var newest: [engine.most_slots]usize = undefined;
        var sure: [engine.most_slots]f32 = undefined;
        var pass: Rows = .{};
        for (s.slots, wants, newest[0..wants.len], sure[0..wants.len], 0..) |*slot, *want, *at, *all, i| if (want.* > 0) {
            if (slot.len + want.* > plan.context) {
                want.* = 0;
                continue;
            }
            // It may have a prompt to read first: a part of it in each pass.
            const behind = slot.read - slot.drafted;
            if (behind > plan.ahead) {
                const n = @min(behind, small.decoder.batch);
                try small.read(i, slot.tokens[slot.drafted..][0..n], null, slot.drafted, engine.Never{});
                slot.drafted += n;
            }
            if (slot.len - slot.drafted > 1 + plan.ahead) {
                want.* = 0;
                continue;
            }
            for (slot.tokens[slot.drafted..slot.len], slot.drafted..) |token, spot| pass.add(i, spot, token);
            slot.drafted = slot.len;
            at.* = pass.n - 1;
            all.* = 1;
            slot.asked_small = true;
            slot.spent = 0;
        };
        while (pass.n > 0) {
            const start = s.host.nowNs();
            try small.write(pass.tokens[0..pass.n], pass.rows[0..pass.n]);
            const took: f32 = @floatFromInt(s.host.nowNs() -| start);
            s.cost.sawSmall(took);
            pass.n = 0;
            for (s.slots, wants, newest[0..wants.len], sure[0..wants.len], 0..) |*slot, *want, *at, *all, i| if (want.* > 0) {
                slot.spent += took / s.cost.unit;
                const next = guess.likeliest(small.scores(at.*));
                // The end is for the large model alone to say.
                if (next.token >= s.e.text.texts.len or small.text.isEnd(next.token)) {
                    want.* = 0;
                    continue;
                }
                const kind = guess.kindOfShare(next.share);
                const chance = slot.trust.chance(kind);
                slot.guesses[slot.found] = next.token;
                slot.kinds[slot.found] = kind;
                slot.chances[slot.found] = chance;
                slot.found += 1;
                all.* *= chance;
                want.* -= 1;
                if (want.* == 0) continue;
                if (!s.cost.another(answers, answers, slot.found + want.*, all.*)) {
                    want.* = 0;
                    continue;
                }
                at.* = pass.n;
                pass.add(i, slot.drafted, next.token);
                slot.drafted += 1;
            };
        }
    }
    /// The next token of an answer.
    fn go(s: *Server, slot: *Slot, row: usize) !void {
        const scores = s.e.scores(row);
        const token = s.choose(slot, scores) catch |err| {
            slot.state = .free;
            return s.fail(slot.id, code.engine_failed, if (err == error.NothingFits) "the model has no token that goes on with this form" else "the model gave numbers that are none");
        };
        const reader = &slot.reader;
        if (reader.on) {
            if (slot.budget) |most| if (reader.where == .self and slot.written() >= most and slot.joiner.len == 0 and slot.limit - slot.written() > s.closing_len) {
                // The first time a tool may come next; a second thought ends
                // in the answer.
                const words = if (slot.tools and !slot.closed) s.again[0..s.again_len] else s.closing[0..s.closing_len];
                if (slot.closed or !slot.tools) slot.budget = null;
                slot.closed = true;
                slot.talk.thinks = false;
                for (words) |one| _ = try s.add(slot, one);
                return;
            };
        } else if (slot.budget) |most| if (!slot.thinking()) {
            slot.budget = null;
        } else if (slot.written() >= most and slot.joiner.len == 0 and slot.limit - slot.written() > s.closing_len) {
            // Used up. The closing is the model's own words from here on.
            slot.budget = null;
            for (s.closing[0..s.closing_len]) |one| _ = try s.add(slot, one);
            return;
        };
        for (s.e.text.ends[0..s.e.text.end_count]) |end| if (token == end) return s.finish(slot, .stop);
        if (try s.add(slot, token)) return s.done(slot, .stop);
        // Nothing can follow a whole answer: its end need not be asked for.
        if (slot.held.mode == .form and slot.held.state.closed()) return s.finish(slot, .stop);
        // Nor after the one call that was asked for.
        if (slot.once and (if (slot.talk.on) slot.talk.finished() else slot.held.mode == .watch)) return s.finish(slot, .stop);
        if (slot.written() == slot.limit) return s.finish(slot, .length);
    }
    fn pick(slot: *Slot, scores: []const f32) !u32 {
        if (!slot.settings.greedy()) return slot.sampler.pick(scores);
        return @intCast(std.mem.findMax(f32, scores));
    }
    /// The likeliest token, or one by chance, among those that fit.
    pub fn choose(s: *Server, slot: *Slot, scores: []f32) !u32 {
        if (slot.talk.on and !slot.talk.answering()) return s.chooseNext(slot, scores);
        const held = &slot.held;
        if (held.mode == .none) return pick(slot, scores);
        const end = s.e.text.ends[0];
        if (slot.thinking()) {
            // The answer is still to come.
            if (held.mode == .form or held.mode == .mark) scores[end] = form.never;
            return pick(slot, scores);
        }
        // Most often the likeliest one fits. A token by chance is taken from
        // those that fit, so that top_p and the others count only these; in
        // text that is free but for a few tokens these are taken out one by
        // one as they come up.
        var tries: usize = if (!held.narrow()) 1000 else if (slot.settings.greedy()) 4 else 0;
        while (tries > 0) : (tries -= 1) {
            const token = try pick(slot, scores);
            const start = s.host.nowNs();
            const good = if (token == end) held.mayEnd() else held.fits(token);
            slot.form_ns += s.host.nowNs() -| start;
            if (good) return token;
            scores[token] = form.never;
        }
        if (!held.narrow()) return error.NothingFits;
        const start = s.host.nowNs();
        held.apply(scores, end);
        slot.form_ns += s.host.nowNs() -| start;
        const token = try pick(slot, scores);
        return if (scores[token] == form.never) error.NothingFits else token;
    }
    /// The same around the answer and in the calls of a model that addresses its
    /// messages.
    fn chooseNext(s: *Server, slot: *Slot, scores: []f32) !u32 {
        const grip = slot.talk.grip();
        var tries: usize = switch (grip) {
            .free => 1000,
            .loose => 64,
            .tight => if (slot.settings.greedy()) 4 else 0,
        };
        while (tries > 0) : (tries -= 1) {
            const token = try pick(slot, scores);
            const start = s.host.nowNs();
            const good = slot.talk.fits(token);
            slot.form_ns += s.host.nowNs() -| start;
            if (good) return token;
            scores[token] = form.never;
        }
        if (grip == .free) return error.NothingFits;
        const start = s.host.nowNs();
        slot.talk.apply(scores);
        slot.form_ns += s.host.nowNs() -| start;
        const token = try pick(slot, scores);
        return if (scores[token] == form.never) error.NothingFits else token;
    }
    /// True when a stop string ends the answer.
    fn add(s: *Server, slot: *Slot, token: u32) !bool {
        s.append(slot, token);
        return s.utter(slot, token, slot.written() == 1);
    }
    /// The token is the next of the answer.
    pub fn append(_: *Server, slot: *Slot, token: u32) void {
        slot.tokens[slot.len] = token;
        slot.len += 1;
        if (!slot.settings.greedy()) slot.sampler.saw(token);
    }
    /// What it says goes out; `first`: the answer begins with it. True when a
    /// stop string ends the answer.
    pub fn utter(s: *Server, slot: *Slot, token: u32, first: bool) !bool {
        var bytes: [chat.max_token_bytes]u8 = undefined;
        var joined: [max_text]u8 = undefined;
        var split: [max_text + 64]u8 = undefined;
        const held = &slot.held;
        const before = slot.thinking();
        const from = slot.reader.where;
        slot.thought += @intFromBool(if (slot.reader.on) from == .self else before);
        if (slot.talk.on) {
            const start = s.host.nowNs();
            _ = slot.talk.take(token);
            slot.form_ns += s.host.nowNs() -| start;
        }
        if (!before and held.mode != .none) {
            const start = s.host.nowNs();
            const was = held.mode;
            _ = held.take(token);
            // A tool is called instead.
            if (was == .form and held.mode != .form) slot.calls.on = true;
            slot.form_ns += s.host.nowNs() -| start;
        }
        const own = try s.codec.decode(token, first, &bytes);
        const came = try slot.joiner.push(own, &joined);
        if (s.marks) |marks| {
            const kind: speech.Reader.Token = if (token == marks.start) .start else if (token == marks.message) .message else if (token == marks.end) .end else .text;
            var said: [speech.Reader.roomFor(max_text)]u8 = undefined;
            return s.showMessage(slot, try slot.reader.push(kind, if (kind == .text) came else came[0..came.len -| own.len], &said), from);
        }
        var parts = try slot.splitter.push(came, &split);
        // What came in one token with the end of the thinking.
        if (before and held.mode != .none) parts.text = held.prefix(parts.text);
        return s.show(slot, parts);
    }
    fn show(s: *Server, slot: *Slot, parts: protocol.ReasoningSplitter.Parts) !bool {
        try s.delta(slot, .reasoning, parts.reasoning);
        var turned: [max_shown]u8 = undefined;
        return s.last(slot, try slot.calls.push(parts.text, &turned));
    }
    fn showMessage(s: *Server, slot: *Slot, parts: protocol.ReasoningSplitter.Parts, from: speech.Reader.Where) !bool {
        try s.delta(slot, .reasoning, parts.reasoning);
        // What it says on the way is no part of an answer in a form; a call may
        // take its place.
        if (slot.held.mode == .form and from != .user and !(slot.talk.on and from == .call)) {
            try s.delta(slot, .reasoning, parts.text);
            return false;
        }
        return s.last(slot, parts.text);
    }
    fn last(s: *Server, slot: *Slot, text: []const u8) !bool {
        if (text.len == 0) return false;
        var out: [max_shown + protocol.max_stop_bytes]u8 = undefined;
        const found = try slot.finder.push(text, &out);
        try s.delta(slot, .text, found.text);
        return found.stopped;
    }
    /// Shows what was held back, now that nothing follows.
    pub fn finish(s: *Server, slot: *Slot, reason: protocol.Reason) !void {
        var joined: [12]u8 = undefined;
        var split: [128]u8 = undefined;
        var rest: [64]u8 = undefined;
        var turned: [Calls.roomFor(0)]u8 = undefined;
        var said: [speech.Reader.roomFor(64)]u8 = undefined;
        const from = slot.reader.where;
        const cut = if (slot.reader.on)
            try s.showMessage(slot, try slot.reader.push(.text, slot.joiner.finish(&joined), &said), from) or
                try s.showMessage(slot, try slot.reader.finish(&said), from)
        else
            try s.show(slot, try slot.splitter.push(slot.joiner.finish(&joined), &split)) or
            try s.show(slot, try slot.splitter.finish(&rest)) or
            try s.last(slot, try slot.calls.finish(&turned));
        if (!cut) try s.delta(slot, .text, slot.finder.finish());
        try s.done(slot, reason);
    }

    // ── Events ──────────────────────────────────────────────────────────

    fn delta(s: *Server, slot: *const Slot, channel: protocol.Channel, text: []const u8) !void {
        if (text.len > 0) try s.emit(.{ .delta = .{ .id = slot.id, .channel = channel, .text = text } });
    }
    pub fn report(s: *Server, slot: *Slot) !void {
        const now = s.host.nowNs();
        const all = slot.read >= s.toRead(slot);
        if (slot.reported != 0 and !all and now -| slot.reported < 50 * std.time.ns_per_ms) return;
        slot.reported = now;
        try s.emit(.{ .prefill = .{ .id = slot.id, .done = @intCast(if (all) slot.prompt else slot.read), .total = @intCast(slot.prompt), .reused = @intCast(slot.reused), .dropped = @intCast(slot.dropped) } });
    }
    /// The slot is free from here on.
    pub fn done(s: *Server, slot: *Slot, reason: protocol.Reason) !void {
        slot.state = .free;
        // One that never had its turn leaves the memory as it was.
        if (!slot.prepared) slot.len = slot.read;
        const now = s.host.nowNs();
        const middle = slot.write_start orelse now;
        try s.emit(.{ .done = .{
            .id = slot.id,
            .reason = reason,
            .prompt_tokens = @intCast(slot.prompt),
            .reused_tokens = @intCast(slot.reused),
            .output_tokens = @intCast(if (slot.prepared) slot.len - slot.prompt else 0),
            .prefill_ms = (middle -| slot.start) / std.time.ns_per_ms,
            .decode_ms = (now -| middle) / std.time.ns_per_ms,
            .guessed = @intCast(slot.guessed),
            .guessed_right = @intCast(slot.right),
            .form_us = slot.form_ns / std.time.ns_per_us,
            .reasoning_tokens = @intCast(if (slot.prepared) slot.thought else 0),
        } });
    }
    pub fn fail(s: *Server, id: ?u64, name: []const u8, message: []const u8) !void {
        try s.emit(.{ .failed = .{ .id = id, .code = name, .message = message } });
    }
    pub fn emit(s: *Server, event: protocol.Event) !void {
        s.host.write(try protocol.writeEvent(&s.line, event)) catch return error.HostWrite;
    }
};
