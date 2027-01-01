//! The engine side of engine_protocol: reads requests, runs one at a time
//! over a backend, and streams what the model writes.
//!
//! Between turns the model's state is kept when the new conversation starts
//! with exactly the tokens it has read. An earlier answer that comes back
//! unchanged is given as the tokens the model wrote, since writing the same
//! text out again may cut it differently. Recurrent state cannot be cut back,
//! so a backend may save it on the way: a conversation that parts from the
//! old one goes on from the last saved state before that place. Without one
//! it starts over.
//!
//! No I/O and no clock of its own. The parts it is made from:
//!
//!   Backend  reset() !void                 an empty state
//!            prefill(rest: []const u32, control: Control) !Chunk
//!                                          read some of the prompt's rest;
//!                                          after the last, the likeliest
//!                                          next token
//!            advance(history: []const u32, left: usize, greedy: bool) !Step
//!                                          read history's last token
//!            logits() ![]const f32         after the last token read
//!            extends(tokens: usize) bool   optional: false when reading so
//!                                          many more is slower than all
//!            marks() usize                 optional, with the next two: how
//!                                          many states can be saved
//!            mark(slot: usize) !bool       save the state as it is now; false:
//!                                          there is no memory for this slot
//!            goBack(slot: usize) !void     take it up again. What was read
//!                                          before it has not changed since.
//!            mark_step = 4                 optional: save only after so many
//!                                          tokens, or twice, thrice as many;
//!                                          at most 4
//!            markBytes() usize             optional: of one saved state
//!            ends_thinking = true          optional: prefill may also continue an
//!                                          answer, so the server can end the
//!                                          thinking when its budget is used
//!            loadPicture(first: bool, source: protocol.Picture.Source) ![2]u32
//!                                          optional: a picture's tokens, the
//!                                          first and how many, counting up,
//!                                          all above the vocabulary. The
//!                                          same picture has the same ones.
//!                                          `first`: a new request begins
//!            sees() bool                   with loadPicture: whether it can
//!            describe(*Ready) void         optional: more about the load
//!            hears() bool                  optional: whether messages may have
//!                                          recordings; `asked` takes them in
//!            holdsForms() bool             optional: whether answers and tool
//!                                          calls can be held to a form
//!            asked(*const protocol.Generate) ?[]const u8
//!                                          optional: what is asked for, before
//!                                          any of it is read. A text says why
//!                                          the request is refused. Nothing of
//!                                          the request holds after the call.
//!            look(?Ask) void               optional, with the next: whether to
//!                                          measure from the next pass on, and
//!                                          which layer in detail
//!            looked(i: usize) ?Looked      report i of the last pass; null: no
//!                                          more. Holds until the next call.
//!                                          `describe` says what is in them
//!   Codec    encode, special, decode, size: see chat_encode.QwenCodec
//!            chat                          optional: a module that takes
//!                                          chat_encode's place; `reason` in it
//!                                          says why a request was refused
//!   Host     write(bytes) !void, nowNs() u64,
//!            tryRead(out) !?usize          null: nothing there; 0: the end
//!            waitRead(out) !usize
//!
//! Layer 0. The server is large and holds every buffer: keep it static.
const std = @import("std");
const protocol = @import("engine_protocol");
const usual_chat = @import("chat_encode");
const sampling = @import("sampling");

/// Given to a backend whose prompt pass is long.
pub const Control = struct {
    context: *anyopaque,
    call: *const fn (*anyopaque, usize) bool,

    /// `done` tokens of `rest` are read. True: stop, and return
    /// error.Cancelled. The state counts as lost then, but not the saved ones.
    pub fn stop(self: Control, done: usize) bool {
        return self.call(self.context, done);
    }
};

pub const Chunk = struct { read: usize, token: u32 = 0 };

/// The tokens the model agreed to ahead, all read by now, and the likeliest
/// one after them.
pub const Step = struct { accepted: [2]u32 = undefined, count: usize = 0, next: u32 };

/// What is to be reported: a layer in detail as well, or none.
pub const Ask = struct { layer: ?u32 = null };
/// One report. The server fills in `id`, `pass`, `kept`, `text` and `next` of
/// `seen`, and adds the place of the pass to `at`.
pub const Looked = struct {
    seen: protocol.Seen,
    /// The word that was read; null: a block.
    token: ?u32 = null,
    next: []const Guess = &.{},
    /// The words it looks back at most, layer by layer.
    back: []const Earlier = &.{},
    pub const Earlier = struct { at: u32, share: f32 };
    pub const max_back = 160;
    pub const Guess = struct { token: u32, share: f32 };
};

/// A token's bytes as text to show, cut when it is long: what is no whole
/// character is shown as unknown.
pub fn shown(raw: []const u8, room: []u8) []const u8 {
    const out = room[0..@min(room.len, 96)];
    var n: usize = 0;
    var i: usize = 0;
    while (i < raw.len and n + 4 <= out.len) {
        const size = std.unicode.utf8ByteSequenceLength(raw[i]) catch 0;
        if (size != 0 and i + size <= raw.len and std.unicode.utf8ValidateSlice(raw[i..][0..size])) {
            @memcpy(out[n..][0..size], raw[i..][0..size]);
            n += size;
            i += size;
        } else {
            out[n..][0..3].* = "\u{fffd}".*;
            n += 3;
            i += 1;
        }
    }
    return out[0..n];
}

pub const Info = InfoFor(usual_chat);
pub fn InfoFor(comptime chat: type) type {
    return struct {
        model: []const u8,
        context: usize,
        load_ms: u64,
        dialect: chat.Dialect,
        thinking: bool = true,
        tools: bool = true,
    };
}

pub fn Server(comptime Backend: type, comptime Codec: type, comptime Host: type, comptime max_context: usize, comptime max_vocabulary: usize) type {
    return struct {
        const Self = @This();
        const chat = if (@hasDecl(Codec, "chat")) Codec.chat else usual_chat;
        const max_spans = 512;
        const saves = @hasDecl(Backend, "mark");
        const mark_step: usize = if (@hasDecl(Backend, "mark_step")) Backend.mark_step else 1;
        const max_marks = 256;
        /// Tokens between two saved states: at the last two messages, at
        /// those before, and where there is no message at all.
        const apart = .{ .last = 256, .message = 1024, .any = 8192 };
        /// The state after the first `at` tokens is in the backend's `slot`.
        const Mark = struct { at: usize, slot: usize };
        const ends_thinking = @hasDecl(Backend, "ends_thinking") and Backend.ends_thinking;
        /// An answer in the prompt, as the model wrote it.
        const Span = struct { start: usize, len: usize, key: u64, thinking: bool };

        backend: *Backend,
        codec: *Codec,
        host: *Host,
        info: InfoFor(chat),
        ends: [2]?u32,
        /// Closes the thinking of a request that used its budget.
        closing: [128]u32,
        closing_len: usize,

        lines: protocol.Lines(protocol.max_line + 2),
        store: protocol.RequestStore,
        line: [64 << 10]u8,
        text: [protocol.max_line + (64 << 10)]u8,
        scratch: [256 << 10]u8,
        /// Tokens of the conversation. The first `read` are in the model.
        tokens: [max_context]u32,
        read: usize,
        /// Whether `read` is the truth about the model's state.
        known: bool,
        /// Saved states of this conversation, in order, and room for how many.
        marks: [max_marks]Mark,
        mark_count: usize,
        mark_room: usize,
        /// Where the last was saved, or would have been.
        marked: usize,
        /// Begins a message.
        opening: ?u32,
        next_tokens: [max_context]u32,
        spans: [max_spans]Span,
        span_count: usize,
        next_spans: [max_spans]Span,
        next_span_count: usize,
        reasoning: [512 << 10]u8,
        reasoning_len: usize,
        answer: [512 << 10]u8,
        answer_len: usize,
        answer_whole: bool,
        sampler: Sampler(max_vocabulary),

        /// Reports of the answer at work: wanted, how many passes, and what
        /// writing the last ones took.
        looking: ?Ask,
        passes: u32,
        look_ns: u64,
        words: [8 << 10]u8,

        active: u64,
        cancelled: bool,
        ended: bool,
        reported_ns: u64,
        prompt_tokens: usize,
        reused: usize,
        /// The first token of each of the request's pictures, and how many.
        pictures: [protocol.max_pictures][2]u32,

        /// The backend must be loaded and its state empty.
        pub fn init(self: *Self, backend: *Backend, codec: *Codec, host: *Host, info: InfoFor(chat)) !void {
            if (info.context == 0 or info.context > max_context) return error.ContextTooLong;
            self.backend = backend;
            self.codec = codec;
            self.host = host;
            self.info = info;
            self.ends = .{ codec.special("<|im_end|>"), codec.special("<|endoftext|>") };
            self.opening = codec.special("<|im_start|>");
            self.mark_count = 0;
            self.mark_room = if (saves) @min(max_marks, backend.marks()) else 0;
            self.marked = 0;
            self.closing_len = 0;
            if (ends_thinking) {
                var sink: chat.TokenSink(Codec, chat.NoOwnTokens) = .{ .codec = codec, .own = .{}, .out = &self.closing, .text = &self.text };
                try sink.literal(chat.thinkingEnd(info.dialect));
                try sink.flush();
                self.closing_len = sink.count;
            }
            self.lines.reset();
            self.read = 0;
            self.known = true;
            self.span_count = 0;
            self.ended = false;
        }

        /// Serve until quit or the end of input.
        pub fn run(self: *Self) !void {
            var ready: protocol.Ready = .{
                .model = self.info.model,
                .context = @intCast(self.info.context),
                .load_ms = self.info.load_ms,
                .checkpoints = @intCast(self.mark_room),
                .checkpoint_mb = if (@hasDecl(Backend, "markBytes")) @intCast(self.backend.markBytes() >> 20) else 0,
                .features = .{ .cancel = true, .sampling = true, .thinking = self.info.thinking, .tools = self.info.tools, .vision = self.sees(), .hearing = self.hears(), .thinking_budget = ends_thinking and self.info.thinking, .presence_penalty = true, .forms = @hasDecl(Backend, "holdsForms") and self.backend.holdsForms(), .direct = self.info.thinking, .frequency_penalty = true },
            };
            if (@hasDecl(Backend, "describe")) self.backend.describe(&ready);
            try self.emit(.{ .ready = ready });
            while (!self.ended) {
                while (self.lines.next()) |item| {
                    try self.handle(item);
                    if (self.ended) return;
                }
                const n = try self.host.waitRead(self.lines.space());
                if (n == 0) {
                    if (self.lines.unfinished()) try self.fail(null, protocol.code.bad_request, "the input ended inside a line");
                    return;
                }
                self.lines.commit(n);
            }
        }

        fn handle(self: *Self, item: anytype) !void {
            const request = (try self.decode(item)) orelse return;
            switch (request) {
                .quit => self.ended = true,
                // It ended before the cancel arrived.
                .cancel, .look => {},
                .count => |asked| try self.countNot(asked.id),
                .generate => |asked| try self.answerOne(asked),
            }
        }

        /// Its features do not name it.
        fn countNot(self: *Self, id: u64) !void {
            try self.fail(id, protocol.code.bad_request, "this engine does not count the tokens of a prompt");
        }

        fn decode(self: *Self, item: anytype) !?protocol.Request {
            const line = switch (item) {
                .line => |line| line,
                .too_long => {
                    try self.fail(null, protocol.code.line_too_long, "a line may hold 1 MiB");
                    return null;
                },
            };
            return protocol.decodeRequest(line, &self.store) catch |err| {
                try self.fail(self.store.id, protocol.code.bad_request, @errorName(err));
                return null;
            };
        }

        /// Look at the input without waiting. True: stop the answer.
        fn stopping(self: *Self) !bool {
            while (!self.cancelled and !self.ended) {
                while (self.lines.next()) |item| {
                    const request = (try self.decode(item)) orelse continue;
                    switch (request) {
                        .quit => self.ended = true,
                        .cancel => |id| self.cancelled = id == self.active,
                        .look => |look| if (look.id == self.active) {
                            self.looking = if (look.on) .{ .layer = look.layer } else null;
                        },
                        .count => |asked| try self.countNot(asked.id),
                        .generate => |other| try self.fail(other.id, protocol.code.busy, "another answer is being written"),
                    }
                    // Lines after the cancel wait for their turn.
                    if (self.cancelled or self.ended) return true;
                }
                const n = (try self.host.tryRead(self.lines.space())) orelse return false;
                if (n == 0) self.ended = true;
                self.lines.commit(n);
            }
            return true;
        }

        fn answerOne(self: *Self, request: protocol.Generate) !void {
            self.active = request.id;
            self.cancelled = false;
            self.looking = if (request.look) .{ .layer = request.look_layer } else null;
            self.passes = 0;
            self.look_ns = 0;
            self.writeAnswer(request) catch |err| switch (@as(anyerror, err)) {
                error.HostWrite, error.HostRead => return err,
                else => {
                    self.known = false;
                    try self.fail(request.id, protocol.code.engine_failed, @errorName(err));
                    self.startOver() catch |again| {
                        try self.fail(null, protocol.code.engine_lost, @errorName(again));
                        return error.EngineLost;
                    };
                },
            };
        }

        fn startOver(self: *Self) !void {
            self.known = false;
            self.read = 0;
            self.span_count = 0;
            self.mark_count = 0;
            self.marked = 0;
            try self.backend.reset();
            self.known = true;
        }

        // ── Saved states ──

        /// Takes up the last state saved within the first `most` tokens.
        fn goBack(self: *Self, most: usize) !bool {
            if (saves) {
                var n = self.mark_count;
                while (n > 0 and self.marks[n - 1].at > most) n -= 1;
                if (n == 0) return false;
                const to = self.marks[n - 1];
                self.known = false;
                try self.backend.goBack(to.slot);
                self.known = true;
                self.read = to.at;
                self.marked = to.at;
                self.mark_count = n;
                return true;
            } else return false;
        }

        /// After a stop in the middle of reading.
        fn recover(self: *Self) !void {
            if (!try self.goBack(self.read)) try self.startOver();
        }

        fn save(self: *Self) !void {
            self.marked = self.read;
            if (saves) while (self.mark_room > 0) {
                if (self.mark_count == self.mark_room) self.dropMark();
                const slot = for (0..self.mark_room) |one| {
                    for (self.marks[0..self.mark_count]) |mark| {
                        if (mark.slot == one) break;
                    } else break one;
                } else unreachable;
                if (try self.backend.mark(slot)) {
                    self.marks[self.mark_count] = .{ .at = self.read, .slot = slot };
                    self.mark_count += 1;
                    return;
                }
                // Slots are taken in order, so those before this one have
                // their memory: only they are used from now on.
                self.mark_room = slot;
            };
        }

        /// Forgets the one that stands closest between its neighbours; the
        /// newest stays.
        fn dropMark(self: *Self) void {
            const all = self.marks[0..self.mark_count];
            var best: usize = 0;
            var least: usize = std.math.maxInt(usize);
            for (0..all.len -| 1) |i| {
                const gap = all[i + 1].at - if (i == 0) 0 else all[i - 1].at;
                if (gap < least) {
                    least = gap;
                    best = i;
                }
            }
            std.mem.copyForwards(Mark, all[best .. all.len - 1], all[best + 1 ..]);
            self.mark_count -= 1;
        }

        /// Where to stop reading the prompt: at a place to save the state, or
        /// at its end. An edited message and a new try at an answer part from
        /// what was read where a message begins.
        fn nextStop(self: *const Self, count: usize) usize {
            if (self.mark_room == 0) return count;
            const up = struct {
                fn f(at: usize) usize {
                    return (at + mark_step - 1) / mark_step * mark_step;
                }
            }.f;
            const tokens = self.tokens[0..count];
            var last = count;
            var seen: usize = 0;
            var i = count;
            while (i > self.read and seen < 2) {
                i -= 1;
                if (tokens[i] == self.opening) {
                    last = i;
                    seen += 1;
                }
            }
            const words = self.codec.size();
            const far = up(@max(self.read, self.marked + apart.any));
            for (tokens[self.read..], self.read..) |token, at| {
                // Not in the middle of a picture.
                if (at >= far and at % mark_step == 0 and (token < words or tokens[at - 1] < words)) return at;
                if (token != self.opening) continue;
                // The tokens of <|im_start|>, the role and the line's end are
                // the same for every message of that role.
                const place = if (at - self.read < 8) up(self.read) else (at + 3) / mark_step * mark_step;
                if (place < count and place >= self.marked + @as(usize, if (at >= last) apart.last else apart.message)) return place;
            }
            return count;
        }

        fn writeAnswer(self: *Self, request: protocol.Generate) !void {
            const id = request.id;
            const start = self.host.nowNs();
            if (@hasDecl(Backend, "asked")) if (self.backend.asked(&request)) |why| return self.fail(id, protocol.code.bad_request, why);
            if (!try self.loadPictures(request)) return;
            const count = self.encode(request) catch |err| {
                const full = err == error.TokenCapacity;
                return self.fail(id, if (full) protocol.code.context_full else protocol.code.bad_request, if (full) "the conversation does not fit the context" else if (@hasDecl(chat, "reason")) chat.reason(self.info.dialect, err) else @errorName(err));
            };
            var message: [160]u8 = undefined;
            if (count >= self.info.context) return self.fail(id, protocol.code.context_full, std.fmt.bufPrint(&message, "the conversation takes {d} tokens and the context holds {d}", .{ count, self.info.context }) catch unreachable);
            if (request.sampling.problem()) |problem| return self.fail(id, protocol.code.invalid_sampling, problem);
            // Polling for a cancel decodes into the same store, so nothing
            // of the request may be needed from there after this point.
            const settings = request.sampling;
            var finder: protocol.StopFinder = .{};
            try finder.init(request.stop);
            const room = self.info.context - count;
            const limit = if (request.max_tokens == 0) room else @min(request.max_tokens, room);
            const thinks = request.thinking and !request.direct;
            const budget = if (thinks) thinkingBudget(request.thinking_budget, limit, self.closing_len) else null;

            const next = self.next_tokens[0..count];
            self.reused = 0;
            if (!self.known) try self.startOver() else if (self.read != 0) {
                // The last token is always read: what follows it is asked for.
                const most = @min(self.read, count - 1);
                const same = std.mem.findDiff(u32, self.tokens[0..most], next[0..most]) orelse most;
                if ((same != self.read or !self.extends(count - self.read)) and !try self.goBack(same)) try self.startOver();
                self.reused = self.read;
            }
            @memcpy(self.tokens[self.read..count], next[self.read..]);
            @memcpy(self.spans[0..self.next_span_count], self.next_spans[0..self.next_span_count]);
            self.span_count = self.next_span_count;
            self.prompt_tokens = count;

            var token: u32 = 0;
            self.reported_ns = 0;
            try self.report(self.read);
            const control: Control = .{ .context = self, .call = progress };
            // A backend may take several steps to a stop; it is chosen anew only
            // there, for the message that it belongs to lies behind it by then.
            var stop = self.nextStop(count);
            while (self.read < count) {
                if (stop == self.read) {
                    try self.save();
                    stop = self.nextStop(count);
                    continue;
                }
                if (try self.stopping()) return self.done(.cancelled, start, null, 0);
                self.ask();
                const chunk = self.backend.prefill(self.tokens[self.read..stop], control) catch |err| {
                    if (@as(anyerror, err) != error.Cancelled) return err;
                    try self.recover();
                    return self.done(.cancelled, start, null, 0);
                };
                std.debug.assert(chunk.read != 0 and chunk.read <= stop - self.read);
                self.read += chunk.read;
                token = chunk.token;
                try self.looked(self.read - chunk.read, chunk.read);
                try self.report(self.read);
            }
            const greedy = settings.greedy();
            if (!greedy) {
                self.sampler.begin(settings, self.tokens[0..count]);
                token = try self.pick();
            }
            const decode_start = self.host.nowNs();
            var thought = budget;

            self.reasoning_len = 0;
            self.answer_len = 0;
            self.answer_whole = true;
            var writer: Writer = .{ .splitter = .init(thinks), .finder = &finder };
            var emitted: usize = 0;
            var cut = false;
            const reason: protocol.Reason = writing: while (true) {
                if (thought) |most| if (writer.splitter.state != .reasoning) {
                    thought = null;
                } else if (emitted >= most and writer.joiner.len == 0 and limit - emitted > self.closing_len) {
                    // Used up. What the model would have written next is let
                    // go, it has not read it; the closing is its own words
                    // from here on, for it and for the app.
                    thought = null;
                    const closing = self.closing[0..self.closing_len];
                    @memcpy(self.tokens[count + emitted ..][0..closing.len], closing);
                    emitted += closing.len;
                    for (closing) |one| {
                        if (!greedy) self.sampler.saw(one);
                        _ = try self.write(&writer, one);
                    }
                    while (self.read < count + emitted) {
                        if (try self.stopping()) break :writing .cancelled;
                        self.ask();
                        const chunk = self.backend.prefill(self.tokens[self.read .. count + emitted], .{ .context = self, .call = closingStops }) catch |err| {
                            if (@as(anyerror, err) != error.Cancelled) return err;
                            try self.recover();
                            return self.done(.cancelled, start, decode_start, emitted);
                        };
                        self.read += chunk.read;
                        token = chunk.token;
                        try self.looked(self.read - chunk.read, chunk.read);
                    }
                    if (!greedy) token = try self.pick();
                };
                if (self.isEnd(token)) break .stop;
                self.tokens[count + emitted] = token;
                emitted += 1;
                if (try self.write(&writer, token)) {
                    cut = true;
                    break .stop;
                }
                if (emitted == limit) break .length;
                if (try self.stopping()) break .cancelled;
                std.debug.assert(self.read + 1 == count + emitted);
                self.ask();
                const step = try self.backend.advance(self.tokens[0 .. self.read + 1], limit - emitted, greedy);
                std.debug.assert(step.count == 0 or (greedy and step.count <= limit - emitted));
                self.read += 1 + step.count;
                try self.looked(self.read - 1 - step.count, 1 + step.count);
                // All of these are in the model now, wanted or not.
                @memcpy(self.tokens[count + emitted ..][0..step.count], step.accepted[0..step.count]);
                for (step.accepted[0..step.count]) |ahead| {
                    if (self.isEnd(ahead)) break :writing .stop;
                    emitted += 1;
                    if (try self.write(&writer, ahead)) {
                        cut = true;
                        break :writing .stop;
                    }
                }
                if (emitted == limit) break .length;
                token = step.next;
                if (!greedy) {
                    self.sampler.saw(self.tokens[count + emitted - 1]);
                    token = try self.pick();
                }
            };
            // After a stop string the model has read text the app never saw:
            // then this answer is not one to continue from.
            if (!cut) try self.flush(&writer);
            if (!cut) self.remember(count, emitted, thinks);
            return self.done(reason, start, decode_start, emitted);
        }

        /// Tokens of thinking for an answer of at most `limit` tokens: half of
        /// them unless the request says, and always so few that the closing
        /// and an eighth of the answer still fit. Null when they never do.
        fn thinkingBudget(asked: ?u32, limit: usize, closing: usize) ?usize {
            const kept = closing + @max(1, limit / 8);
            if (closing == 0 or limit <= kept) return null;
            return @min(asked orelse (limit / 2), limit - kept);
        }

        fn closingStops(context: *anyopaque, _: usize) bool {
            const self: *Self = @ptrCast(@alignCast(context));
            return self.stopping() catch true;
        }

        fn ask(self: *Self) void {
            if (@hasDecl(Backend, "looked")) self.backend.look(self.looking);
        }

        /// Hands on what the backend measured in the pass that began after
        /// `from` tokens and kept `kept`.
        fn looked(self: *Self, from: usize, kept: usize) !void {
            if (!@hasDecl(Backend, "looked")) return;
            if (self.looking == null) return;
            const start = self.host.nowNs();
            const before = self.look_ns;
            // The words of this pass: they are not among the others yet, and
            // those thrown away never are.
            var ahead: [8]?u32 = @splat(null);
            var i: usize = 0;
            while (self.backend.looked(i)) |one| : (i += 1) {
                var seen = one.seen;
                seen.id = self.active;
                seen.pass = self.passes;
                seen.kept = seen.at < kept;
                seen.at += @intCast(from);
                seen.cost_us +|= std.math.lossyCast(u32, before / 1000);
                var used: usize = 0;
                if (one.token) |token| {
                    if (i < ahead.len) ahead[i] = token;
                    seen.text = self.word(token, &used);
                }
                if (one.next.len != 0) {
                    var texts: [8][]const u8 = undefined;
                    var shares: [8]f32 = undefined;
                    const n = @min(one.next.len, texts.len);
                    for (one.next[0..n], texts[0..n], shares[0..n]) |guess, *text, *share| {
                        text.* = self.word(guess.token, &used);
                        share.* = guess.share;
                    }
                    seen.next = protocol.writeWords(self.words[used..], texts[0..n], shares[0..n]);
                    used += seen.next.len;
                }
                if (one.back.len != 0) self.earlier(one.back, from, &ahead, &seen, &used);
                try self.emit(.{ .look = seen });
            }
            if (i != 0) self.passes += 1;
            self.look_ns = self.host.nowNs() -| start;
        }

        /// The words at the places a layer looks back at.
        fn earlier(self: *Self, back: []const Looked.Earlier, from: usize, ahead: []const ?u32, seen: *protocol.Seen, used: *usize) void {
            const most = 24;
            var places: [Looked.max_back]u32 = undefined;
            var shares: [Looked.max_back]f32 = undefined;
            var texts: [Looked.max_back][]const u8 = undefined;
            var letters: [Looked.max_back * most]u8 = undefined;
            const n = @min(back.len, places.len);
            var filled: usize = 0;
            for (back[0..n], 0..) |one, i| {
                places[i] = one.at;
                shares[i] = one.share;
                const token = if (one.at >= from) (if (one.at - from < ahead.len) ahead[one.at - from] else null) else self.tokens[one.at];
                // (pictures and sounds have no text)
                var end = used.*;
                const whole = self.word(token orelse return, &end);
                var len = @min(whole.len, most);
                while (len > 0 and len < whole.len and whole[len] & 0xc0 == 0x80) len -= 1;
                @memcpy(letters[filled..][0..len], whole[0..len]);
                texts[i] = letters[filled..][0..len];
                filled += len;
            }
            const words = protocol.writeWords(self.words[used.*..], texts[0..n], shares[0..n]);
            if (words.len == 0) return;
            used.* += words.len;
            seen.earlier = words;
            seen.back = protocol.writeNumbers(&self.words, used, places[0..n]);
        }

        /// A token's text to show: part of a character is shown as unknown.
        fn word(self: *Self, token: u32, used: *usize) []const u8 {
            var bytes: [max_token]u8 = undefined;
            const raw = self.codec.decode(token, &bytes) catch return "";
            const kept = shown(raw, self.words[used.*..]);
            used.* += kept.len;
            return kept;
        }

        fn extends(self: *Self, tokens: usize) bool {
            return if (@hasDecl(Backend, "extends")) self.backend.extends(tokens) else true;
        }

        fn isEnd(self: *const Self, token: u32) bool {
            for (self.ends) |end| if (end != null and end.? == token) return true;
            return false;
        }

        fn pick(self: *Self) !u32 {
            const logits = try self.backend.logits();
            return self.sampler.pick(logits[0..@min(logits.len, self.codec.size())]);
        }

        // ── The prompt ──

        fn sees(self: *Self) bool {
            return if (@hasDecl(Backend, "loadPicture")) self.backend.sees() else false;
        }

        fn hears(self: *Self) bool {
            return if (@hasDecl(Backend, "hears")) self.backend.hears() else false;
        }

        /// Read what the pictures point at while the request still stands in
        /// the store. False: refused, and said why.
        fn loadPictures(self: *Self, request: protocol.Generate) !bool {
            var n: usize = 0;
            if (!self.hears()) for (request.messages) |message| if (message.sounds.len > 0) {
                try self.fail(request.id, protocol.code.no_hearing, "this engine cannot hear recordings");
                return false;
            };
            for (request.messages) |message| for (message.pictures) |picture| {
                if (!self.sees()) {
                    try self.fail(request.id, protocol.code.no_vision, "this engine cannot see pictures: it was started without a vision file");
                    return false;
                }
                if (@hasDecl(Backend, "loadPicture")) self.pictures[n] = self.backend.loadPicture(n == 0, picture.source) catch |err| {
                    const code = protocol.code;
                    const name: []const u8, const why: []const u8 = switch (@as(anyerror, err)) {
                        error.Unreadable => .{ code.picture_unreadable, "cannot be read" },
                        error.UnknownFormat => .{ code.picture_unsupported, "is neither PNG nor JPEG" },
                        error.UnsupportedKind => .{ code.picture_unsupported, "is of a rare kind that is not read here" },
                        error.TooThin => .{ code.picture_unsupported, "is too long and thin" },
                        error.Damaged => .{ code.picture_damaged, "is damaged" },
                        error.TooLarge => .{ code.picture_too_large, "is too large" },
                        error.OutOfMemory, error.NoRoom => .{ code.picture_too_large, "needs more memory than there is" },
                        else => return err,
                    };
                    var text: [96]u8 = undefined;
                    try self.fail(request.id, name, std.fmt.bufPrint(&text, "picture {d} {s}", .{ n + 1, why }) catch unreachable);
                    return false;
                };
                n += 1;
            };
            return true;
        }

        fn encode(self: *Self, request: protocol.Generate) !usize {
            self.next_span_count = 0;
            const Sink = chat.TokenSink(Codec, Own);
            var sink: Sink = .{ .codec = self.codec, .own = .{ .server = self, .messages = request.messages }, .out = &self.next_tokens, .text = &self.text };
            try chat.render(.{ .dialect = self.info.dialect, .messages = request.messages, .tools = request.tools, .thinking = request.thinking, .direct = request.direct, .scratch = &self.scratch }, &sink);
            try sink.flush();
            return sink.count;
        }

        const Own = struct {
            server: *Self,
            messages: []const protocol.Message,

            pub fn picture(own: Own, index: usize, k: usize) ![2]u32 {
                var n = k;
                for (own.messages[0..index]) |message| n += message.pictures.len;
                return own.server.pictures[n];
            }

            pub fn body(own: Own, sink: anytype, index: usize) !bool {
                const self = own.server;
                if (!self.known or self.span_count == 0 or self.next_span_count == max_spans) return false;
                const key = chat.answerKey(self.info.dialect, own.messages[index], &self.scratch) orelse return false;
                // The same answer may stand twice: take them in order.
                const after = if (self.next_span_count == 0) 0 else self.next_spans[self.next_span_count - 1].start;
                for (self.spans[0..self.span_count]) |span| {
                    if (span.key != key or (self.next_span_count != 0 and span.start <= after)) continue;
                    try sink.literal(chat.answerStart(self.info.dialect, span.thinking));
                    try sink.flush();
                    const start = sink.count;
                    try sink.tokens(self.tokens[span.start..][0..span.len]);
                    self.next_spans[self.next_span_count] = .{ .start = start, .len = span.len, .key = key, .thinking = span.thinking };
                    self.next_span_count += 1;
                    return true;
                }
                return false;
            }
        };

        fn remember(self: *Self, start: usize, len: usize, thinking: bool) void {
            if (!self.answer_whole or len == 0 or self.span_count == max_spans) return;
            const key = chat.answerKey(self.info.dialect, .{
                .role = .assistant,
                .reasoning = self.reasoning[0..self.reasoning_len],
                .content = self.answer[0..self.answer_len],
            }, &self.scratch) orelse return;
            self.spans[self.span_count] = .{ .start = start, .len = len, .key = key, .thinking = thinking };
            self.span_count += 1;
        }

        // ── The answer ──

        const Writer = struct {
            joiner: protocol.Utf8Joiner = .{},
            splitter: protocol.ReasoningSplitter,
            finder: *protocol.StopFinder,
        };
        const max_token = chat.max_token_bytes;
        const max_text = (max_token + 4) * 3;

        /// True when a stop string ends the answer.
        fn write(self: *Self, writer: *Writer, token: u32) !bool {
            var bytes: [max_token]u8 = undefined;
            var joined: [max_text]u8 = undefined;
            var split: [max_text + 64]u8 = undefined;
            const parts = try writer.splitter.push(try writer.joiner.push(try self.codec.decode(token, &bytes), &joined), &split);
            return self.show(writer, parts);
        }

        fn show(self: *Self, writer: *Writer, parts: protocol.ReasoningSplitter.Parts) !bool {
            try self.delta(.reasoning, parts.reasoning);
            if (parts.text.len == 0) return false;
            var out: [max_text + 64 + protocol.max_stop_bytes]u8 = undefined;
            const found = try writer.finder.push(parts.text, &out);
            try self.delta(.text, found.text);
            return found.stopped;
        }

        /// What was held back, now that nothing follows.
        fn flush(self: *Self, writer: *Writer) !void {
            var joined: [12]u8 = undefined;
            var split: [128]u8 = undefined;
            var last: [64]u8 = undefined;
            if (try self.show(writer, try writer.splitter.push(writer.joiner.finish(&joined), &split))) return;
            if (try self.show(writer, try writer.splitter.finish(&last))) return;
            try self.delta(.text, writer.finder.finish());
        }

        fn delta(self: *Self, channel: protocol.Channel, text: []const u8) !void {
            if (text.len == 0) return;
            try self.emit(.{ .delta = .{ .id = self.active, .channel = channel, .text = text } });
            const buffer: []u8, const len = if (channel == .text) .{ &self.answer, &self.answer_len } else .{ &self.reasoning, &self.reasoning_len };
            if (text.len > buffer.len - len.*) {
                self.answer_whole = false;
                return;
            }
            @memcpy(buffer[len.*..][0..text.len], text);
            len.* += text.len;
        }

        // ── Events ──

        fn progress(context: *anyopaque, read: usize) bool {
            const self: *Self = @ptrCast(@alignCast(context));
            // A broken pipe shows again at the next event.
            self.report(self.read + read) catch return true;
            return self.stopping() catch true;
        }

        fn report(self: *Self, read: usize) !void {
            const now = self.host.nowNs();
            if (self.reported_ns != 0 and read != self.prompt_tokens and now -| self.reported_ns < 50 * std.time.ns_per_ms) return;
            self.reported_ns = now;
            try self.emit(.{ .prefill = .{ .id = self.active, .done = @intCast(read), .total = @intCast(self.prompt_tokens), .reused = @intCast(self.reused) } });
        }

        fn done(self: *Self, reason: protocol.Reason, start: u64, decode_start: ?u64, emitted: usize) !void {
            const now = self.host.nowNs();
            const middle = decode_start orelse now;
            try self.emit(.{ .done = .{
                .id = self.active,
                .reason = reason,
                .prompt_tokens = @intCast(self.prompt_tokens),
                .reused_tokens = @intCast(self.reused),
                .output_tokens = @intCast(emitted),
                .prefill_ms = (middle -| start) / std.time.ns_per_ms,
                .decode_ms = (now -| middle) / std.time.ns_per_ms,
            } });
        }

        fn fail(self: *Self, id: ?u64, code: []const u8, message: []const u8) !void {
            try self.emit(.{ .failed = .{ .id = id, .code = code, .message = message } });
        }

        fn emit(self: *Self, event: protocol.Event) !void {
            const line = try protocol.writeEvent(&self.line, event);
            self.host.write(line) catch return error.HostWrite;
        }
    };
}

/// Chooses a token through zpm's sampling. Only tokens that can still win
/// are handed to it: with a top-k those are the k likeliest and the ones a
/// penalty moves. Its later filters go by the share of what top-k
/// left, so the odds are those of the whole vocabulary, for less work.
pub fn Sampler(comptime max_vocabulary: usize) type {
    return struct {
        const Self = @This();
        settings: protocol.Sampling,
        random: sampling.Rng,
        /// Tokens a penalty may move, each penalized once: the answer's, and
        /// the prompt's when repeats are penalized.
        seen: std.StaticBitSet(max_vocabulary),
        /// Those of them that the answer has.
        written: std.StaticBitSet(max_vocabulary),
        /// How often, for the penalty that counts it.
        times: [max_vocabulary]u16,
        ids: [max_vocabulary]u32,
        values: [max_vocabulary]f32,

        pub fn begin(self: *Self, settings: protocol.Sampling, history: []const u32) void {
            self.settings = settings;
            self.random = .init(settings.seed);
            self.seen = .empty;
            // The prompt only matters to the repeat penalty.
            if (settings.repeat_penalty != 1) for (history) |token| self.saw(token);
            self.written = .empty;
            if (settings.frequency_penalty != 0) @memset(&self.times, 0);
        }

        pub fn saw(self: *Self, token: u32) void {
            if (token >= max_vocabulary) return;
            self.seen.set(token);
            self.written.set(token);
            if (self.settings.frequency_penalty != 0) self.times[token] +|= 1;
        }

        const Word = @TypeOf(@as(std.StaticBitSet(max_vocabulary), undefined).masks[0]);
        fn has(self: *const Self, id: usize) bool {
            return (self.seen.masks[id / @bitSizeOf(Word)] >> @intCast(id % @bitSizeOf(Word))) & 1 != 0;
        }

        pub fn pick(self: *Self, logits: []const f32) error{InvalidLogits}!u32 {
            const settings = self.settings;
            const n = @min(logits.len, max_vocabulary);
            if (n == 0) return error.InvalidLogits;
            const penalize = settings.repeat_penalty != 1 or settings.presence_penalty != 0 or settings.frequency_penalty != 0;
            const wanted: usize = if (settings.temperature == 0) 1 else settings.top_k;
            var count: usize = 0;
            // `isSet` takes the set by value: asking it for every token of a
            // vocabulary copied gigabytes. The words are read in place.
            if (penalize) for (&self.seen.masks, 0..) |word, w| {
                var left = word;
                while (left != 0) : (left &= left - 1) {
                    const id = w * @bitSizeOf(Word) + @ctz(left);
                    if (id >= n) break;
                    self.ids[count] = @intCast(id);
                    // As transformers and vLLM: first the one that scales,
                    // then the one that subtracts.
                    var value = logits[id];
                    if (settings.repeat_penalty != 1) value = if (value > 0) value / settings.repeat_penalty else value * settings.repeat_penalty;
                    if ((self.written.masks[w] >> @intCast(id % @bitSizeOf(Word))) & 1 != 0) {
                        value -= settings.presence_penalty;
                        if (settings.frequency_penalty != 0) value -= settings.frequency_penalty * @as(f32, @floatFromInt(self.times[id]));
                    }
                    self.values[count] = value;
                    count += 1;
                }
            };
            if (wanted == 0 or wanted > 1024 or wanted >= n) {
                for (logits[0..n], 0..) |value, id| {
                    if (penalize and self.has(id)) continue;
                    self.ids[count] = @intCast(id);
                    self.values[count] = value;
                    count += 1;
                }
            } else {
                // A heap of the `wanted` likeliest, the least of them first.
                const heap_ids = self.ids[count..][0..wanted];
                const heap = self.values[count..][0..wanted];
                var size: usize = 0;
                var broken = false;
                for (logits[0..n], 0..) |value, id| {
                    if (value != value) broken = true;
                    if (size == wanted and !(value > heap[0])) continue;
                    if (penalize and self.has(id)) continue;
                    if (size < wanted) {
                        size += 1;
                        rise(heap[0..size], heap_ids[0..size], value, @intCast(id));
                    } else sink(heap, heap_ids, value, @intCast(id));
                }
                if (broken) return error.InvalidLogits;
                count += size;
            }
            for (self.values[0..count]) |value| if (!std.math.isFinite(value)) return error.InvalidLogits;
            // The filters cut at a probability, so the order does not matter.
            const chosen = sampling.sample(self.values[0..count], .{
                .temperature = settings.temperature,
                .top_k = settings.top_k,
                .top_p = settings.top_p,
                .min_p = settings.min_p,
            }, &self.random, &.{});
            return self.ids[chosen];
        }

        /// The likeliest words of a row of scores, in any order, and of all
        /// others the highest score and the sum of exp((score - the highest
        /// of all) / temperature).
        pub const Few = struct { ids: []const u32, values: []const f32, left: f32, mass: f32 };
        pub const most_few = 160;
        pub const Found = union(enum) {
            token: u32,
            /// These words do not decide it: `pick` is to be asked, with all.
            all,
            /// It is one of the others, so far into the sum of their shares
            /// (from 0 to 1): `pickLeft` finds it.
            rest: f32,
        };
        /// `pick` from the likeliest words alone, whenever they decide it. The
        /// random numbers are used up alike, but the words stand in another
        /// order, so that a seed gives another answer than with `pick`, always
        /// the same one. With penalties top_k counts the words after them, and
        /// the shares are of these.
        pub fn pickFew(self: *Self, few: Few) error{InvalidLogits}!Found {
            const settings = self.settings;
            const n = few.ids.len;
            // Penalties that raise a score could raise that of a word which is
            // not here.
            if (n == 0 or n > most_few or settings.repeat_penalty < 1 or settings.presence_penalty < 0 or settings.frequency_penalty < 0) return .all;
            var ids: [most_few]u32 = undefined;
            var values: [most_few]f32 = undefined;
            var highest: f32 = -std.math.inf(f32);
            for (few.ids, few.values, 0..) |id, given, i| {
                if (!std.math.isFinite(given)) return error.InvalidLogits;
                highest = @max(highest, given);
                const value = self.penalized(id, given);
                // The likeliest first, and of equals the first word.
                var spot = i;
                while (spot > 0 and (values[spot - 1] < value or (values[spot - 1] == value and ids[spot - 1] > id))) : (spot -= 1) {
                    values[spot] = values[spot - 1];
                    ids[spot] = ids[spot - 1];
                }
                values[spot] = value;
                ids[spot] = id;
            }
            // Those that are above every word that is not here.
            const sure = for (values[0..n], 0..) |value, i| {
                if (!(value > few.left)) break i;
            } else n;
            if (sure == 0) return .all;
            if (settings.temperature == 0) return .{ .token = ids[0] };
            const wanted: usize = settings.top_k;
            if (wanted > sure) return .all;

            const by = 1 / settings.temperature;
            var shares: [most_few]f64 = undefined;
            var some: f64 = 0;
            for (shares[0..n], values[0..n]) |*to, value| {
                to.* = @exp((value - values[0]) * by);
                some += to.*;
            }
            const rest: f64 = few.mass * @exp((highest - values[0]) * by);
            var count = if (wanted > 0) wanted else sure;
            // No word that is not here can be meant.
            var decided = wanted > 0;
            if (settings.min_p > 0) {
                if (@exp((few.left - values[0]) * by) < settings.min_p) decided = true;
                if (!decided) return .all;
                for (shares[0..count], 0..) |x, i| if (x < settings.min_p) {
                    count = i;
                    break;
                };
            }
            if (settings.top_p > 0 and settings.top_p < 1) {
                var all: f64 = if (decided) 0 else some + rest;
                if (decided) for (shares[0..count]) |x| {
                    all += x;
                };
                var sum: f64 = 0;
                for (shares[0..count], 1..) |x, i| {
                    sum += x;
                    if (sum >= settings.top_p * all) {
                        count = i;
                        decided = true;
                        break;
                    }
                }
                if (!decided) {
                    // The words it takes go on beyond those that are here, until
                    // their sum is `top_p` of all or up to one share more. The
                    // random number decides, when it means the same word of these
                    // either way.
                    var random = self.random;
                    const u = random.float();
                    const least = settings.top_p * all;
                    const most = least + @exp((few.left - values[0]) * by);
                    if (u * most < sum) {
                        var so_far: f64 = 0;
                        for (shares[0..count], ids[0..count]) |x, id| {
                            so_far += x;
                            if (so_far > u * least) {
                                if (so_far <= u * most) break;
                                self.random = random;
                                return .{ .token = id };
                            }
                        }
                    }
                    return .all;
                }
            }
            if (!decided) {
                const at = self.random.float() * (some + rest);
                var sum: f64 = 0;
                for (shares[0..n], ids[0..n]) |x, id| {
                    sum += x;
                    if (sum > at) return .{ .token = id };
                }
                return .{ .rest = if (rest > 0) @floatCast(std.math.clamp((at - some) / rest, 0, 1)) else 0 };
            }
            var all: f64 = 0;
            for (shares[0..count]) |x| all += x;
            const at = self.random.float() * all;
            var sum: f64 = 0;
            for (shares[0..count], ids[0..count]) |x, id| {
                sum += x;
                if (sum > at) return .{ .token = id };
            }
            return .{ .token = ids[count - 1] };
        }
        /// The word that `pickFew` said lies among those which are not in
        /// `ids`: `rest` as it gave it.
        pub fn pickLeft(self: *Self, logits: []const f32, ids: []const u32, rest: f32) error{InvalidLogits}!u32 {
            const n = @min(logits.len, max_vocabulary);
            const values = self.values[0..n];
            var highest: f32 = -std.math.inf(f32);
            for (values, logits[0..n], 0..) |*to, given, id| {
                if (!std.math.isFinite(given)) return error.InvalidLogits;
                to.* = self.penalized(@intCast(id), given);
            }
            for (ids) |id| values[id] = -std.math.inf(f32);
            for (values) |x| highest = @max(highest, x);
            const by = 1 / self.settings.temperature;
            var all: f64 = 0;
            for (values) |*x| {
                x.* = @exp((x.* - highest) * by);
                all += x.*;
            }
            var sum: f64 = 0;
            var last: ?u32 = null;
            for (values, 0..) |x, id| if (x > 0) {
                sum += x;
                last = @intCast(id);
                if (sum > rest * all) break;
            };
            return last orelse error.InvalidLogits;
        }
        /// The score of a word after the penalties, as `pick` counts them.
        fn penalized(self: *const Self, id: u32, given: f32) f32 {
            const settings = self.settings;
            if (id >= max_vocabulary or !self.has(id)) return given;
            var value = given;
            if (settings.repeat_penalty != 1) value = if (value > 0) value / settings.repeat_penalty else value * settings.repeat_penalty;
            if ((self.written.masks[id / @bitSizeOf(Word)] >> @intCast(id % @bitSizeOf(Word))) & 1 != 0) {
                value -= settings.presence_penalty;
                if (settings.frequency_penalty != 0) value -= settings.frequency_penalty * @as(f32, @floatFromInt(self.times[id]));
            }
            return value;
        }

        fn rise(values: []f32, ids: []u32, value: f32, id: u32) void {
            var at = values.len - 1;
            while (at > 0) {
                const parent = (at - 1) / 2;
                if (values[parent] <= value) break;
                values[at] = values[parent];
                ids[at] = ids[parent];
                at = parent;
            }
            values[at] = value;
            ids[at] = id;
        }

        fn sink(values: []f32, ids: []u32, value: f32, id: u32) void {
            var at: usize = 0;
            while (true) {
                var child = 2 * at + 1;
                if (child >= values.len) break;
                if (child + 1 < values.len and values[child + 1] < values[child]) child += 1;
                if (values[child] >= value) break;
                values[at] = values[child];
                ids[at] = ids[child];
                at = child;
            }
            values[at] = value;
            ids[at] = id;
        }
    };
}
