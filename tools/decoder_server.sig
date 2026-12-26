//! Serves several requests at once over one loaded model: what engine_serve
//! does for one. A free slot takes a request, the one whose conversation the
//! request goes on from if there is one. The oldest prompt is read in parts;
//! between them every answer that is being written gets a token, all in one
//! pass. A request's answer does not depend on what else is going on.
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
const code = protocol.code;
const Sampler = serve.Sampler(engine.most_vocabulary);
const Sink = chat.TokenSink(engine.Codec, chat.NoOwnTokens);

/// Tokens of a prompt read between two of the answers' tokens.
const share = .{ .card = 128, .processor = 32 };
const max_text = (chat.max_token_bytes + 4) * 3 + 64;
const max_shown = Calls.roomFor(max_text);

const Slot = struct {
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

    /// What the next tokens may be, and how many the small model has read.
    guesses: [guess.most]u32 = undefined,
    guess_count: usize = 0,
    drafted: usize = 0,
    trust: guess.Trust = .{},
    /// Guesses made for this answer, and those that were right.
    guessed: usize = 0,
    right: usize = 0,

    sampler: *Sampler,
    settings: protocol.Sampling = .{},
    limit: usize = 0,
    /// Tokens of thinking that are left to it.
    budget: ?usize = null,
    joiner: protocol.Utf8Joiner = .{},
    splitter: protocol.ReasoningSplitter = undefined,
    calls: Calls = .{ .on = false },
    finder: protocol.StopFinder = .{},
    start: u64 = 0,
    write_start: ?u64 = null,
    reported: u64 = 0,

    fn written(s: *const Slot) usize {
        return s.len - s.prompt;
    }
};

pub const Server = struct {
    e: *engine.Engine,
    codec: *engine.Codec,
    host: *stdio.Host,
    slots: []Slot,
    closing: [128]u32,
    closing_len: usize,
    turn: u64,
    ended: bool,
    lines: protocol.Lines(protocol.max_line + 2),
    store: protocol.RequestStore,
    line: [256 << 10]u8,
    text: [protocol.max_line + (64 << 10)]u8,
    scratch: [256 << 10]u8,
    tokens: [engine.most_context]u32,

    /// Bytes that `init` needs beside the server.
    pub fn bytesFor(slots: usize, context: usize) usize {
        return slots * (@sizeOf(Slot) + @sizeOf(Sampler) + 8 * context + 64) + 4096;
    }
    pub fn init(s: *Server, e: *engine.Engine, codec: *engine.Codec, host: *stdio.Host, space: anytype) !void {
        s.e = e;
        s.codec = codec;
        s.host = host;
        s.turn = 0;
        s.ended = false;
        s.lines.reset();
        const context = e.decoder.plan.context;
        s.slots = try space.take(Slot, e.decoder.plan.slots);
        for (s.slots) |*slot| slot.* = .{ .tokens = try space.take(u32, context), .next = try space.take(u32, context), .sampler = &(try space.take(Sampler, 1))[0] };
        var sink: Sink = .{ .codec = codec, .own = .{}, .out = &s.closing, .text = &s.text };
        try sink.literal(chat.thinkingEnd(&e.chat));
        try sink.flush();
        s.closing_len = sink.count;
    }

    /// Until quit or the end of input.
    pub fn run(s: *Server) !void {
        while (!s.ended) {
            try s.poll(s.busy() == 0);
            if (s.ended) break;
            s.step() catch |err| switch (@as(anyerror, err)) {
                error.HostWrite, error.HostRead => return err,
                else => {
                    std.log.err("the graphics card failed: {s}", .{s.e.card.card.trouble()});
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
                        try s.fail(null, code.line_too_long, "a line may hold 1 MiB");
                        continue;
                    },
                };
                const request = protocol.decodeRequest(line, &s.store) catch |err| {
                    try s.fail(s.store.id, code.bad_request, @errorName(err));
                    continue;
                };
                switch (request) {
                    .quit => s.ended = true,
                    .cancel => |id| for (s.slots) |*slot| {
                        if (slot.state != .free and slot.id == id) slot.cancelled = true;
                    },
                    .generate => |asked| try s.accept(asked),
                }
                if (s.ended) return;
            }
            const to = s.lines.space();
            const n = if (waiting) try s.host.waitRead(to) else try s.host.tryRead(to) orelse return;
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
        var sink: Sink = .{ .codec = s.codec, .own = .{}, .out = &s.tokens, .text = &s.text };
        try chat.render(.{ .dialect = &s.e.chat, .messages = messages, .tools = request.tools, .thinking = request.thinking, .scratch = &s.scratch }, &sink);
        try sink.flush();
        return sink.count;
    }

    /// The request's text is gone when the next line is read, so all of it
    /// that counts is taken here.
    fn accept(s: *Server, request: protocol.Generate) !void {
        const id = request.id;
        const start = s.host.nowNs();
        const context = s.e.decoder.plan.context;
        if (s.busy() == s.slots.len) return s.fail(id, code.busy, if (s.slots.len == 1) "another answer is being written" else "as many answers are being written as were asked for at the start");
        for (s.slots) |*slot| if (slot.state != .free and slot.id == id) return s.fail(id, code.bad_request, "this id is in use");
        const strengths = s.strengthsOf(&request) orelse return s.fail(id, code.bad_request, "adapters must be a list with at most one number, up to 100, for each loaded adapter");
        for (request.messages) |message| if (message.pictures.len > 0) return s.fail(id, code.no_vision, "this engine cannot see pictures");
        if (request.sampling.problem()) |problem| return s.fail(id, code.invalid_sampling, problem);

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
        const n = count catch |err| {
            const full = err == error.TokenCapacity;
            return s.fail(id, if (full) code.context_full else code.bad_request, if (full) "the conversation does not fit the context" else chat.reason(&s.e.chat, err));
        };
        var b: [160]u8 = undefined;
        if (n >= context) return s.fail(id, code.context_full, std.fmt.bufPrint(&b, "the conversation takes {d} tokens and the context holds {d}", .{ n, context }) catch unreachable);
        if (n == 0) return s.fail(id, code.bad_request, "the conversation is empty");
        const tokens = s.tokens[0..n];

        const slot = s.place(tokens, &strengths);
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
        slot.budget = if (!request.thinking or s.closing_len == 0 or limit <= spare) null else @min(request.thinking_budget orelse limit / 2, limit - spare);
        slot.joiner = .{};
        slot.splitter = .init(request.thinking);
        slot.calls = .{ .on = request.tools.len > 0 };
        slot.finder = .{};
        try slot.finder.init(request.stop);
        slot.start = start;
        slot.write_start = null;
        slot.reported = 0;
        slot.reused = 0;
        slot.guess_count = 0;
        slot.guessed = 0;
        slot.right = 0;
        slot.trust = .init(if (request.guess) s.e.decoder.plan.ahead else 0);
        @memcpy(slot.next[0..n], tokens);
        // Until its turn `strengths` says what its memory was made with.
        s.askedOf(slot).* = strengths;
    }
    fn tooLong(count: anyerror!usize, kept: usize) bool {
        return (count catch |err| return err == error.TokenCapacity) >= kept;
    }
    var wanted: [engine.most_slots]decoder.Strengths = undefined;
    fn askedOf(s: *Server, slot: *const Slot) *decoder.Strengths {
        return &wanted[s.numberOf(slot)];
    }
    fn numberOf(s: *const Server, slot: *const Slot) usize {
        return (@intFromPtr(slot) - @intFromPtr(s.slots.ptr)) / @sizeOf(Slot);
    }

    /// The free slot that suits best, with how much of it can stay.
    fn place(s: *Server, tokens: []const u32, strengths: *const decoder.Strengths) *Slot {
        var best: ?*Slot = null;
        var best_goes_on = false;
        for (s.slots) |*slot| if (slot.state == .free) {
            const most = @min(slot.read, tokens.len - 1);
            slot.common = if (std.mem.eql(f32, &slot.strengths, strengths)) std.mem.findDiff(u32, slot.tokens[0..most], tokens[0..most]) orelse most else 0;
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
    fn prepare(s: *Server, slot: *Slot) void {
        const e = s.e;
        const next = slot.next[0..slot.prompt];
        const number = s.numberOf(slot);
        if (2 * slot.common < slot.read) s.keep(slot);
        slot.strengths = s.askedOf(slot).*;
        e.decoder.strengths[number] = slot.strengths;
        slot.read = slot.common;
        slot.drafted = @min(slot.drafted, slot.common);
        if (e.shelf) |*shelf| if (next.len - slot.read > decoder.shelf.least) {
            if (shelf.find(e.printOf(&slot.strengths), next[0 .. next.len - 1])) |found| if (found.common >= slot.read + decoder.shelf.least) {
                if (shelf.load(&e.decoder, number, &found)) slot.read = found.common else |err| {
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
    /// Puts what the slot has read on the disk.
    fn keep(s: *Server, slot: *Slot) void {
        const shelf = if (s.e.shelf) |*x| x else return;
        shelf.save(&s.e.decoder, s.numberOf(slot), s.e.printOf(&slot.strengths), slot.tokens[0..slot.read]) catch |err|
            std.log.warn("a conversation can not be kept on the disk: {s}", .{@errorName(err)});
    }

    fn readSome(s: *Server, slot: *Slot, shared: bool) !void {
        if (!slot.prepared) s.prepare(slot);
        // All but the last, which goes with the answers' tokens.
        const left = slot.prompt - 1 - slot.read;
        if (left > 0) {
            var most = s.e.decoder.batch;
            if (shared) most = @min(most, if (s.e.card.m != null) @as(usize, share.card) else share.processor);
            const n = @min(left, most);
            try s.report(slot);
            s.e.read(s.numberOf(slot), slot.tokens[slot.read..][0..n], slot.read, Stop{ .s = s, .slot = slot }) catch |err| return if (err == error.Cancelled) {} else err;
            slot.read += n;
        }
        if (slot.read + 1 < slot.prompt) return;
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
        try s.guessAll();
        var pass: Rows = .{};
        var first: [engine.most_slots]usize = undefined;
        for (s.slots, first[0..s.slots.len], 0..) |*slot, *at, i| if (slot.state == .writing) {
            at.* = pass.n;
            pass.add(i, slot.read, slot.tokens[slot.read]);
            for (slot.guesses[0..slot.guess_count], slot.read + 1..) |token, spot| pass.add(i, spot, token);
        };
        if (pass.n == 0) return;
        try s.e.write(pass.tokens[0..pass.n], pass.rows[0..pass.n]);
        for (s.slots, first[0..s.slots.len]) |*slot, at| if (slot.state == .writing) {
            if (slot.write_start == null) slot.write_start = s.host.nowNs();
            const made = slot.guess_count;
            slot.guess_count = 0;
            slot.guessed += made;
            // The scores after a guess count as long as the answer went the
            // way of the guesses.
            var right: usize = 0;
            while (true) {
                slot.read += 1;
                // The words that close its thinking are read before it goes on.
                if (slot.read == slot.len) try s.go(slot, at + right);
                if (slot.state != .writing or right == made or slot.tokens[slot.read] != slot.guesses[right]) break;
                right += 1;
                slot.right += 1;
            }
            slot.drafted = @min(slot.drafted, slot.read);
            slot.trust.learn(made, right);
        };
    }

    // ── Guesses ─────────────────────────────────────────────────────────

    fn guessAll(s: *Server) !void {
        var wants: [engine.most_slots]usize = undefined;
        var some = false;
        for (s.slots, wants[0..s.slots.len]) |*slot, *want| {
            want.* = 0;
            if (slot.state != .writing or slot.read + 1 != slot.len) continue;
            // One token comes without a guess.
            want.* = @min(slot.trust.wanted(), slot.limit - slot.written() - 1);
            if (want.* == 0) continue;
            if (s.e.look_up) slot.guess_count = guess.lookUp(slot.tokens[0..slot.len], slot.guesses[0..want.*]);
            if (slot.guess_count > 0) want.* = 0 else some = true;
        }
        if (some) if (s.e.draft) |small| try s.draft(small, wants[0..s.slots.len]);
    }
    /// The small model writes on, for all slots that want guesses at once.
    fn draft(s: *Server, small: *engine.Engine, wants: []usize) !void {
        const plan = &small.decoder.plan;
        var newest: [engine.most_slots]usize = undefined;
        var pass: Rows = .{};
        for (s.slots, wants, newest[0..wants.len], 0..) |*slot, *want, *at, i| if (want.* > 0) {
            if (slot.len + want.* > plan.context) {
                want.* = 0;
                continue;
            }
            // It may have a prompt to read first: a part of it in each pass.
            const behind = slot.read - slot.drafted;
            if (behind > plan.ahead) {
                const n = @min(behind, small.decoder.batch);
                try small.read(i, slot.tokens[slot.drafted..][0..n], slot.drafted, engine.Never{});
                slot.drafted += n;
            }
            if (slot.len - slot.drafted > 1 + plan.ahead) {
                want.* = 0;
                continue;
            }
            for (slot.tokens[slot.drafted..slot.len], slot.drafted..) |token, spot| pass.add(i, spot, token);
            slot.drafted = slot.len;
            at.* = pass.n - 1;
        };
        while (pass.n > 0) {
            try small.write(pass.tokens[0..pass.n], pass.rows[0..pass.n]);
            pass.n = 0;
            for (s.slots, wants, newest[0..wants.len], 0..) |*slot, *want, *at, i| if (want.* > 0) {
                const next = guess.likeliest(small.scores(at.*));
                // Not sure enough, or the end: the large model says it alone.
                if (next.share < 0.4 or next.token >= s.e.text.texts.len or small.text.isEnd(next.token)) {
                    want.* = 0;
                    continue;
                }
                slot.guesses[slot.guess_count] = next.token;
                slot.guess_count += 1;
                want.* -= 1;
                if (want.* == 0) continue;
                at.* = pass.n;
                pass.add(i, slot.drafted, next.token);
                slot.drafted += 1;
            };
        }
    }
    /// The next token of an answer.
    fn go(s: *Server, slot: *Slot, row: usize) !void {
        const scores = s.e.scores(row);
        const token: u32 = if (slot.settings.greedy()) @intCast(std.mem.findMax(f32, scores)) else slot.sampler.pick(scores) catch {
            slot.state = .free;
            return s.fail(slot.id, code.engine_failed, "the model gave numbers that are none");
        };
        if (slot.budget) |most| if (slot.splitter.state != .reasoning) {
            slot.budget = null;
        } else if (slot.written() >= most and slot.joiner.len == 0 and slot.limit - slot.written() > s.closing_len) {
            // Used up. The closing is the model's own words from here on.
            slot.budget = null;
            for (s.closing[0..s.closing_len]) |one| _ = try s.add(slot, one);
            return;
        };
        for (s.e.text.ends[0..s.e.text.end_count]) |end| if (token == end) return s.finish(slot, .stop);
        if (try s.add(slot, token)) return s.done(slot, .stop);
        if (slot.written() == slot.limit) return s.finish(slot, .length);
    }
    /// True when a stop string ends the answer.
    fn add(s: *Server, slot: *Slot, token: u32) !bool {
        slot.tokens[slot.len] = token;
        slot.len += 1;
        if (!slot.settings.greedy()) slot.sampler.saw(token);
        var bytes: [chat.max_token_bytes]u8 = undefined;
        var joined: [max_text]u8 = undefined;
        var split: [max_text + 64]u8 = undefined;
        return s.show(slot, try slot.splitter.push(try slot.joiner.push(try s.codec.decode(token, &bytes), &joined), &split));
    }
    fn show(s: *Server, slot: *Slot, parts: protocol.ReasoningSplitter.Parts) !bool {
        try s.delta(slot, .reasoning, parts.reasoning);
        var turned: [max_shown]u8 = undefined;
        return s.last(slot, try slot.calls.push(parts.text, &turned));
    }
    fn last(s: *Server, slot: *Slot, text: []const u8) !bool {
        if (text.len == 0) return false;
        var out: [max_shown + protocol.max_stop_bytes]u8 = undefined;
        const found = try slot.finder.push(text, &out);
        try s.delta(slot, .text, found.text);
        return found.stopped;
    }
    /// Shows what was held back, now that nothing follows.
    fn finish(s: *Server, slot: *Slot, reason: protocol.Reason) !void {
        var joined: [12]u8 = undefined;
        var split: [128]u8 = undefined;
        var rest: [64]u8 = undefined;
        var turned: [Calls.roomFor(0)]u8 = undefined;
        const cut = try s.show(slot, try slot.splitter.push(slot.joiner.finish(&joined), &split)) or
            try s.show(slot, try slot.splitter.finish(&rest)) or
            try s.last(slot, try slot.calls.finish(&turned));
        if (!cut) try s.delta(slot, .text, slot.finder.finish());
        try s.done(slot, reason);
    }

    // ── Events ──────────────────────────────────────────────────────────

    fn delta(s: *Server, slot: *const Slot, channel: protocol.Channel, text: []const u8) !void {
        if (text.len > 0) try s.emit(.{ .delta = .{ .id = slot.id, .channel = channel, .text = text } });
    }
    fn report(s: *Server, slot: *Slot) !void {
        const now = s.host.nowNs();
        const all = slot.read + 1 >= slot.prompt;
        if (slot.reported != 0 and !all and now -| slot.reported < 50 * std.time.ns_per_ms) return;
        slot.reported = now;
        try s.emit(.{ .prefill = .{ .id = slot.id, .done = @intCast(if (all) slot.prompt else slot.read), .total = @intCast(slot.prompt), .reused = @intCast(slot.reused), .dropped = @intCast(slot.dropped) } });
    }
    /// The slot is free from here on.
    fn done(s: *Server, slot: *Slot, reason: protocol.Reason) !void {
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
        } });
    }
    pub fn fail(s: *Server, id: ?u64, name: []const u8, message: []const u8) !void {
        try s.emit(.{ .failed = .{ .id = id, .code = name, .message = message } });
    }
    pub fn emit(s: *Server, event: protocol.Event) !void {
        s.host.write(try protocol.writeEvent(&s.line, event)) catch return error.HostWrite;
    }
};
