//! The passes of a server that was started with --serve. One pass has the next
//! token of every answer and pieces of several prompts. It is worked on by the
//! card while the processor turns the words of the pass before into text and
//! lays out the prompts of the pass after:
//!
//!   the text of the last words      may end an answer (a stop string)
//!   requests that wait              get what others have read already
//!   the prompts' part of the next   its rows are laid out
//!   the pass on the card ends       its likeliest words come over
//!   the next words are chosen       a few microseconds for each answer
//!   the next pass is launched
//!
//! Only the last three keep the card waiting. When a word turns out to have
//! ended its answer only as text, the row that was launched for it is
//! forgotten.
const std = @import("std");
const serve = @import("engine_serve");
const protocol = @import("engine_protocol");
const decoder = @import("decoder");
const Server = @import("decoder_server.sig").Server;
const Slot = @import("decoder_server.sig").Slot;
const engine = decoder.engine;
const shares = decoder.shares;
const guess = decoder.guess;
const Few = decoder.rounds.Few;
const Ask = decoder.decoder.Ask;
const code = protocol.code;

/// Prompts that a pass has pieces of, at most.
const most_pieces = 16;
/// Fewer tokens of the same beginning are read again as fast as copied.
const least_copy = 64;
/// Places that a conversation gets beside those it has words for, so that it
/// does not begin only to wait.
const room_ahead = 512;
const most_tops = @typeInfo(@FieldType(Few, "ids")).array.len;

/// What the last word of an answer still has to do: see `Rounds.utter`.
pub const Late = struct {
    kind: enum { none, word, closing, end } = .none,
    /// Its first token, for those that close the thinking.
    from: usize = 0,
};

/// The tokens of an answer in a pass: the next one and guesses after it.
const Single = struct { slot: usize, turn: u64, flight: u32, row: usize, guesses: usize };

pub const Rounds = struct {
    on: bool = false,
    /// From so many rows on all go through the tensor cores.
    limit: usize = std.math.maxInt(usize),
    ledger: shares.Ledger = .{},
    pace: shares.Pace = .{ .goal = 40e6, .most = 0 },

    /// The next pass: first the pieces of prompts, then answers.
    tokens: [decoder.card.batch]u32 = undefined,
    rows: [decoder.card.batch]decoder.Row = undefined,
    pieces: [most_pieces + 1]Ask.Piece = undefined,
    piece_count: usize = 0,
    /// An answer waits for memory: nothing new begins.
    waits: bool = false,
    /// Rows of prompts.
    read: usize = 0,

    /// What a row of a prompt adds to a pass, in nanoseconds.
    each: f32 = 150e3,

    /// The pass on the card.
    flying: bool = false,
    began: u64 = 0,
    singles: [engine.most_slots]Single = undefined,
    single_count: usize = 0,
    /// Rows of answers, and of prompts in the same pass.
    said: usize = 0,
    beside: usize = 0,
    heat: [engine.most_said]decoder.Ask.Heat = undefined,
    few: [engine.most_said]Few = undefined,

    /// `gap`: milliseconds between two tokens of an answer while prompts are
    /// read.
    pub fn init(r: *Rounds, s: *Server, gap: usize) !void {
        r.* = .{};
        const d = &s.e.decoder;
        // A recording's rows are no words, and they come from the processor.
        if (!d.serves() or s.e.ears != null) return;
        r.on = true;
        r.pace = .{ .goal = @as(f32, @floatFromInt(@max(1, gap))) * 1e6, .most = d.mostRows() };
        // There is only one way then.
        if (s.e.card.parts[0].woven) {
            r.limit = 0;
            return;
        }
        try r.measure(s);
    }
    /// Finds out from how many rows on the tensor cores are faster. No
    /// conversation is there yet that this could disturb.
    fn measure(r: *Rounds, s: *Server) !void {
        const plan = &s.e.decoder.plan;
        const most = @min(@min(decoder.decoder.Decoder.linesOf(plan.*), engine.most_slots), plan.context - 1);
        const some = [_]usize{ 1, 2, 3, 4, 6, 8, 12, 16, 24, 32, 48, 64 };
        const inf = std.math.inf(f32);
        var points: [some.len][2]f32 = @splat(.{ inf, inf });
        var n: usize = 0;
        while (n < some.len and some[n] <= most) n += 1;
        // The first only wakes the card up.
        _ = try r.time(s, 1, true);
        for (0..3) |_| for (some[0..n], points[0..n]) |rows, *x| for (x, [2]bool{ false, true }) |*to, wide| {
            to.* = @min(to.*, try r.time(s, rows, wide));
        };
        r.limit = shares.turning(some[0..n], points[0..n]);
        for (some[0..n], points[0..n]) |rows, x| std.debug.print("decoder_engine: {d} rows take {d:.2} ms one by one, {d:.2} ms together\n", .{ rows, x[0] / 1e6, x[1] / 1e6 });
    }
    /// Nanoseconds of a pass with so many tokens, one way or the other; null:
    /// as they are read later on.
    pub fn time(r: *Rounds, s: *Server, rows: usize, wide: ?bool) !f32 {
        const d = &s.e.decoder;
        for (r.tokens[0..rows], r.rows[0..rows], r.heat[0..rows], 0..) |*token, *row, *heat, i| {
            token.* = 0;
            row.* = .{ .slot = 0, .place = @intCast(i) };
            heat.* = .{};
        }
        try d.grow(0, rows);
        const before = s.host.nowNs();
        d.lay(0, r.tokens[0..rows], r.rows[0..rows]);
        try d.launch(.{
            .tokens = r.tokens[0..rows],
            .rows = r.rows[0..rows],
            .pieces = &.{.{ .from = 0, .count = rows, .prompt = false }},
            .wide = wide orelse (rows >= r.limit),
            .few = .{ .from = 0, .words = s.e.text.texts.len, .ends = s.e.text.ends[0..s.e.text.end_count], .heat = r.heat[0..rows] },
        });
        try d.takeFew(r.few[0..rows]);
        return @floatFromInt(s.host.nowNs() -| before);
    }

    pub fn step(r: *Rounds, s: *Server) !void {
        decoder.times.all.lap("-");
        for (s.slots) |*slot| try r.utter(s, slot);
        decoder.times.all.lap("text, while the card works");
        for (s.slots) |*slot| if (slot.cancelled and slot.state != .free) {
            slot.cancelled = false;
            try s.done(slot, .cancelled);
        };
        if (s.e.decoder.plan.shared) try r.makeRoom(s);
        decoder.times.all.lap("room");
        try r.layPrompts(s);
        decoder.times.all.lap("prompts");
        if (r.flying) try r.land(s);
        decoder.times.all.lap("land");
        // Guesses need to know what the text says.
        if (s.e.decoder.plan.ahead > 0) {
            for (s.slots) |*slot| try r.utter(s, slot);
            decoder.times.all.lap("text");
            try s.guessAll();
            decoder.times.all.lap("guesses: choose");
        }
        try r.fly(s);
        decoder.times.all.lap("fly: launch");
    }

    // ── Prompts ─────────────────────────────────────────────────────────

    /// Gives the pieces of prompts in the next pass their rows.
    fn layPrompts(r: *Rounds, s: *Server) !void {
        const d = &s.e.decoder;
        r.piece_count = 0;
        r.read = 0;
        var wants: [shares.most]shares.Want = undefined;
        var given: [shares.most]usize = undefined;
        var whose: [shares.most]*Slot = undefined;
        var n: usize = 0;
        var writing = false;
        for (s.slots) |*slot| {
            if (slot.state == .writing) writing = true;
            if (slot.state == .free or slot.paused) continue;
            // An answer whose memory was taken is read again.
            if (slot.state == .writing and slot.read + 1 >= slot.len) continue;
            if (slot.state == .reading and !slot.prepared and (r.waits or !try r.enter(s, slot))) continue;
            const left = leftOf(s, slot);
            if (left == 0) {
                // All of it was there.
                try start(s, slot);
                continue;
            }
            wants[n] = .{ .account = @truncate(slot.asked), .turn = slot.turn, .left = left };
            whose[n] = slot;
            n += 1;
        }
        // Every answer that may be written then has its room.
        const rest = d.mostRows() - @min(d.mostRows(), decoder.decoder.Decoder.linesOf(d.plan));
        // The tiles of the products have 128 rows.
        const free = if (rest >= 128) rest / 128 * 128 else rest;
        r.ledger.give(wants[0..n], @min(free, r.pace.now(writing)), most_pieces, given[0..n]);
        for (whose[0..n], given[0..n]) |slot, count| if (count > 0) {
            const number = s.numberOf(slot);
            const from = r.read;
            const tokens = slot.tokens[slot.read..][0..count];
            @memcpy(r.tokens[from..][0..count], tokens);
            for (r.rows[from..][0..count], slot.read..) |*row, place| row.* = .{ .slot = @intCast(number), .place = @intCast(place) };
            d.lay(from, tokens, r.rows[from..][0..count]);
            r.pieces[r.piece_count] = .{ .from = from, .count = count, .prompt = true };
            r.piece_count += 1;
            r.read += count;
            if (slot.state == .reading) try s.report(slot);
            // It counts as read from here on: whatever needs it is launched
            // later than this pass.
            slot.read += count;
            // Its last token goes with those of the answers, in this pass.
            if (slot.state == .reading and slot.read == s.toRead(slot)) try start(s, slot);
        };
    }
    /// What the prompts in the next pass take.
    pub fn besides(r: *const Rounds) f32 {
        return r.each * @as(f32, @floatFromInt(r.read));
    }
    fn leftOf(s: *const Server, slot: *const Slot) usize {
        return (if (slot.state == .writing) slot.len - 1 else s.toRead(slot)) - slot.read;
    }

    // ── Memory that is shared ───────────────────────────────────────────

    /// Before the first request: as long as no more than half of the memory
    /// is given away, every conversation gets some. To map it takes longer
    /// than to read a short prompt.
    pub fn settle(r: *Rounds, s: *Server) !void {
        const d = &s.e.decoder;
        if (!r.on or !d.plan.shared) return;
        const book = &s.e.card.parts[0].book;
        const half = book.left / 2;
        var given: usize = 0;
        for (0..s.slots.len) |number| {
            const end = @min(d.plan.context, usual_places);
            if (!d.fits(number, end) or book.left < half) break;
            try d.grow(number, end);
            given = number + 1;
        }
        // The first time that a piece of the memory is used takes longest: all
        // of them are, once, and those that were not given away come back.
        for (given..s.slots.len) |number| {
            var end = d.plan.context;
            while (end >= 1024 and !d.fits(number, end)) end /= 2;
            if (end < 1024) break;
            try d.grow(number, end);
        }
        for (given..s.slots.len) |number| try d.shrink(number, 0);
        // The first long prompt would wait for all that a card does once.
        const n = (d.mostRows() - @min(d.mostRows(), decoder.decoder.Decoder.linesOf(d.plan))) / 128 * 128;
        if (n == 0 or s.e.card.grownTo(0) < n) return;
        for (r.tokens[0..n], r.rows[0..n], 0..) |*token, *row, i| {
            token.* = 0;
            row.* = .{ .slot = 0, .place = @intCast(i) };
        }
        for (0..3) |_| {
            const before = s.host.nowNs();
            d.lay(0, r.tokens[0..n], r.rows[0..n]);
            try d.launch(.{
                .tokens = r.tokens[0..n],
                .rows = r.rows[0..n],
                .pieces = &.{.{ .from = 0, .count = n, .prompt = true }},
                .wide = true,
                .few = .{ .from = n, .words = s.e.text.texts.len, .ends = s.e.text.ends[0..s.e.text.end_count], .heat = &.{} },
            });
            try d.takeFew(&.{});
            r.each = @as(f32, @floatFromInt(s.host.nowNs() -| before)) / @as(f32, @floatFromInt(n));
        }
        std.debug.print("decoder_engine: {d} rows of a prompt take {d:.1} ms\n", .{ n, r.each * @as(f32, @floatFromInt(n)) / 1e6 });
    }
    const usual_places = 8192;

    /// Before any row of the next pass is laid out: every answer gets memory
    /// for what it may say in it. Those whose memory was taken come back when
    /// there is some, the oldest first, and before anything new.
    fn makeRoom(r: *Rounds, s: *Server) !void {
        const d = &s.e.decoder;
        const most = d.plan.context;
        while (true) {
            // The oldest is served first, and is the last to lose anything.
            const slot = oldest(s, .short) orelse break;
            const end = needs(s, slot);
            while (!try r.secure(s, slot, null, end)) {
                const victim = youngest(s) orelse return error.CardFull;
                try pause(s, victim);
                if (victim == slot) break;
            }
        }
        while (oldest(s, .paused)) |slot| {
            if (!try r.secure(s, slot, null, @min(most, slot.len + room_ahead))) break;
            slot.paused = false;
        }
        r.waits = oldest(s, .paused) != null;
    }
    /// So many places an answer may fill before room is made again.
    fn needs(s: *const Server, slot: *const Slot) usize {
        const plan = &s.e.decoder.plan;
        return @min(plan.context, @max(slot.len, slot.read) + 2 + @max(plan.ahead, plan.reach) + s.closing_len);
    }
    fn oldest(s: *Server, what: enum { short, paused }) ?*Slot {
        var best: ?*Slot = null;
        for (s.slots) |*slot| {
            if (slot.state != .writing or slot.paused != (what == .paused)) continue;
            if (what == .short and s.e.card.grownTo(s.numberOf(slot)) >= needs(s, slot)) continue;
            if (best == null or slot.turn < best.?.turn) best = slot;
        }
        return best;
    }
    fn youngest(s: *Server) ?*Slot {
        var best: ?*Slot = null;
        for (s.slots) |*slot| {
            if (slot.state == .free or slot.paused or (slot.state == .reading and !slot.prepared)) continue;
            if (best == null or slot.turn > best.?.turn) best = slot;
        }
        return best;
    }
    /// Its memory goes to others. It has all its words, and is read again.
    fn pause(s: *Server, slot: *Slot) !void {
        try forget(s, slot);
        slot.flight +%= 1;
        slot.found = 0;
        slot.guess_count = 0;
        // One that has not written yet asks anew.
        if (slot.state == .reading) {
            slot.prepared = false;
            slot.common = 0;
        } else slot.paused = true;
    }
    fn forget(s: *Server, slot: *Slot) !void {
        const number = s.numberOf(slot);
        try s.e.decoder.shrink(number, 0);
        if (s.e.drafter) |x| x.cut(number, 0);
        slot.read = 0;
        slot.drafted = 0;
    }
    /// Gives a conversation memory for its first `end` places. What is over
    /// goes for it, the oldest first, but `other`, which it is copied from.
    /// False: there is not enough.
    fn secure(_: *Rounds, s: *Server, slot: *Slot, other: ?*const Slot, end: usize) !bool {
        const d = &s.e.decoder;
        const number = s.numberOf(slot);
        while (!d.fits(number, end)) {
            var best: ?*Slot = null;
            for (s.slots) |*x| {
                // A request that has not begun has nothing but what is over.
                const over = x.state == .free or (x.state == .reading and !x.prepared);
                if (!over or x == slot or x == other or s.e.card.grownTo(s.numberOf(x)) == 0) continue;
                if (best == null or x.turn < best.?.turn) best = x;
            }
            const x = best orelse return false;
            if (s.e.shelf != null) s.keep(x);
            x.common = 0;
            try forget(s, x);
        }
        try d.grow(number, end);
        return true;
    }
    fn start(s: *Server, slot: *Slot) !void {
        try s.report(slot);
        if (!slot.settings.greedy()) slot.sampler.begin(slot.settings, slot.tokens[0..slot.prompt]);
        slot.state = .writing;
    }
    /// The turn of a request has come: what another conversation of the same
    /// account has read of the same beginning is copied. False: another one
    /// is reading that right now, and it is waited for.
    fn enter(r: *Rounds, s: *Server, slot: *Slot) !bool {
        const next = slot.next[0..slot.prompt];
        const strengths = s.askedOf(slot);
        var best: ?*Slot = null;
        var most: usize = slot.common + least_copy;
        for (s.slots) |*x| {
            // One that is not prepared waits itself; its memory is that of
            // the conversation before, which goes away.
            if (x == slot or (x.state != .free and !x.prepared)) continue;
            if (x.account != slot.asked or !std.mem.eql(f32, &x.strengths, strengths)) continue;
            const end = @min(if (x.state == .reading) s.toRead(x) else x.read, next.len - 1);
            const same = std.mem.findDiff(u32, x.tokens[0..end], next[0..end]) orelse end;
            // (a window that has moved on is of no use)
            if (same > most and s.e.decoder.reusable(s.numberOf(x), same) == same) {
                most = same;
                best = x;
            }
        }
        if (best) |x| if (x.state == .reading and x.read < most) return false;
        if (s.e.decoder.plan.shared) {
            const end = @min(s.e.decoder.plan.context, next.len + @min(slot.limit, room_ahead));
            // What it does not have in common is of no use to anybody, but the
            // memory is: to give pieces back and take others holds the card up.
            if (s.e.shelf == null) {
                try s.e.decoder.shrink(s.numberOf(slot), @max(slot.common, end));
                slot.read = @min(slot.read, slot.common);
            }
            if (!try r.secure(s, slot, best, end)) return false;
        }
        decoder.times.all.lap("prompts: memory");
        s.prepare(slot);
        if (best) |x| if (most >= slot.read + least_copy) {
            try s.e.decoder.copy(s.numberOf(x), s.numberOf(slot), slot.read, most);
            if (s.e.drafter) |small| try small.copy(s.numberOf(x), s.numberOf(slot), most);
            slot.read = most;
            slot.reused = most;
        };
        decoder.times.all.lap("prompts: enter");
        return true;
    }

    // ── The pass ────────────────────────────────────────────────────────

    fn fly(r: *Rounds, s: *Server) !void {
        const d = &s.e.decoder;
        var n = r.read;
        r.single_count = 0;
        for (s.slots, 0..) |*slot, i| {
            if (slot.state != .writing or slot.paused or slot.late.kind == .end) continue;
            // (or still being read again)
            if (slot.read + 1 != slot.len) continue;
            if (slot.late.kind == .word and slot.written() >= slot.limit) continue;
            r.singles[r.single_count] = .{ .slot = i, .turn = slot.turn, .flight = slot.flight, .row = n - r.read, .guesses = slot.guess_count };
            r.single_count += 1;
            r.tokens[n] = slot.tokens[slot.read];
            for (slot.guesses[0..slot.guess_count], r.tokens[n + 1 ..][0..slot.guess_count]) |token, *to| to.* = token;
            for (r.rows[n..][0 .. 1 + slot.guess_count], r.heat[n - r.read ..][0 .. 1 + slot.guess_count], slot.read..) |*row, *heat, place| {
                row.* = .{ .slot = @intCast(i), .place = @intCast(place) };
                // (a seed gives each place of an answer its own chance)
                heat.* = if (slot.settings.temperature > 0) .{ .by = 1 / slot.settings.temperature, .seed = @as(u32, @truncate(std.hash.Wyhash.hash(slot.settings.seed, std.mem.asBytes(&@as(u64, place))))) | 1 } else .{};
            }
            n += 1 + slot.guess_count;
        }
        if (n == 0) return;
        r.said = n - r.read;
        r.beside = r.read;
        if (r.said > 0) {
            r.pieces[r.piece_count] = .{ .from = r.read, .count = r.said, .prompt = false };
            r.piece_count += 1;
            d.lay(r.read, r.tokens[r.read..n], r.rows[r.read..n]);
        }
        decoder.times.all.lap("fly: words");
        r.began = s.host.nowNs();
        try d.launch(.{
            .tokens = r.tokens[0..n],
            .rows = r.rows[0..n],
            .pieces = r.pieces[0..r.piece_count],
            .wide = r.read > 0 or r.said >= r.limit,
            .few = .{ .from = r.read, .words = s.e.text.texts.len, .ends = s.e.text.ends[0..s.e.text.end_count], .heat = r.heat[0..r.said] },
        });
        r.flying = true;
    }
    /// Waits for the pass on the card and chooses the next word of each
    /// answer.
    fn land(r: *Rounds, s: *Server) !void {
        try s.e.decoder.takeFew(r.few[0..r.said]);
        decoder.times.all.lap("waiting for the card");
        r.flying = false;
        const now = s.host.nowNs();
        const took: f32 = @floatFromInt(now -| r.began);
        var made_all: usize = 0;
        for (r.singles[0..r.single_count]) |x| made_all += x.guesses;
        if (r.said > 0) r.pace.saw(r.beside, took);
        if (r.beside >= 128) {
            const more = (took - if (r.said > 0) s.cost.of[@min(guess.Cost.most_rows, r.said)] * s.cost.unit else 0) / @as(f32, @floatFromInt(r.beside));
            r.each += (std.math.clamp(more, r.each / 2, 2 * r.each) - r.each) / 8;
        }
        if (r.beside == 0 and r.said > 0) s.cost.saw(r.said, made_all, took);
        const answers = r.single_count;
        decoder.times.all.add("answers", answers);
        decoder.times.all.add("guesses made", made_all);
        for (r.singles[0..answers]) |x| {
            const slot = &s.slots[x.slot];
            // Cancelled, or its text ended it, or it is another's by now.
            if (slot.state != .writing or slot.turn != x.turn or slot.flight != x.flight) continue;
            if (slot.write_start == null) slot.write_start = now;
            const made = x.guesses;
            slot.guess_count = 0;
            slot.guessed += made;
            // As in `Server.writeAll`: the scores after a guess count as long
            // as the answer goes the way of the guesses.
            var right: usize = 0;
            while (true) {
                slot.read += 1;
                if (slot.read == slot.len) try r.decide(s, slot, x.row + right);
                if (made > 0) try r.utter(s, slot);
                if (slot.state != .writing or slot.late.kind == .end) break;
                const hit = right < slot.found and slot.tokens[slot.read] == slot.guesses[right];
                if (right == 0) if (slot.looked) |x_looked| {
                    if (x_looked.place == slot.read) slot.trust.learn(x_looked.kind, slot.tokens[slot.read] == x_looked.token);
                    slot.looked = null;
                };
                if (right < made or (right == 0 and slot.found > 0)) slot.trust.learn(slot.kinds[right], hit);
                if (right == made or !hit) break;
                right += 1;
                slot.right += 1;
                decoder.times.all.add("guesses right", 1);
            }
            slot.drafted = @min(slot.drafted, slot.read);
            slot.found = 0;
            if (slot.asked_small) {
                slot.asked_small = false;
                slot.trust.drawn += (@as(f32, @floatFromInt(right)) - slot.trust.drawn) / 8;
                // (what the guesses of all took, by how many were its own)
                const part = s.cost.more(answers, made_all) * @as(f32, @floatFromInt(made)) / @as(f32, @floatFromInt(@max(1, made_all)));
                // A token won is worth its part of a whole round, prompts and all.
                const worth = if (answers > 1) s.cost.worth(answers) + r.each * @as(f32, @floatFromInt(r.beside)) / s.cost.unit / @as(f32, @floatFromInt(answers)) else s.cost.worth(answers);
                slot.trust.asked(@as(f32, @floatFromInt(right)) * worth - slot.spent - part, answers > 1);
                s.known = slot.trust;
            }
        }
    }

    // ── Words ───────────────────────────────────────────────────────────

    /// The next token of an answer, as `Server.go`, but for what it makes of
    /// the text: that is left to `utter`.
    fn decide(r: *Rounds, s: *Server, slot: *Slot, row: usize) !void {
        const token = r.choose(s, slot, row) catch |err| switch (@as(anyerror, err)) {
            error.NothingFits, error.InvalidLogits => {
                slot.state = .free;
                return s.fail(slot.id, code.engine_failed, if (err == error.NothingFits) "the model has no token that goes on with this form" else "the model gave numbers that are none");
            },
            else => return err,
        };
        if (slot.budget) |most| if (!slot.thinking()) {
            slot.budget = null;
        } else if (slot.written() >= most and slot.joiner.len == 0 and slot.limit - slot.written() > s.closing_len) {
            slot.budget = null;
            slot.late = .{ .kind = .closing, .from = slot.len };
            for (s.closing[0..s.closing_len]) |one| s.append(slot, one);
            return;
        };
        for (s.e.text.ends[0..s.e.text.end_count]) |end| if (token == end) {
            slot.late = .{ .kind = .end };
            return;
        };
        slot.late = .{ .kind = .word, .from = slot.len };
        s.append(slot, token);
    }
    /// What the last tokens of an answer mean as text. It may be over then.
    fn utter(_: *Rounds, s: *Server, slot: *Slot) !void {
        const late = slot.late;
        slot.late = .{};
        if (late.kind == .none or slot.state != .writing) return;
        if (late.kind == .end) return s.finish(slot, .stop);
        for (late.from..slot.len) |i| {
            const ended = try s.utter(slot, slot.tokens[i], i == slot.prompt);
            if (ended and late.kind == .word) return s.done(slot, .stop);
        }
        if (late.kind == .closing) return;
        if (slot.held.mode == .form and slot.held.state.closed()) return s.finish(slot, .stop);
        if (slot.written() == slot.limit) return s.finish(slot, .length);
    }
    /// From the likeliest words whenever these decide it. A form that says
    /// what may come next needs the scores of all.
    fn choose(r: *Rounds, s: *Server, slot: *Slot, row: usize) !u32 {
        const held = &slot.held;
        const free = held.mode == .none or held.mode == .watch;
        if (free) {
            const token = try r.pick(s, slot, row);
            if (held.mode == .none or slot.thinking()) return token;
            const fine = if (token == s.e.text.ends[0]) held.mayEnd() else held.fits(token);
            if (fine) return token;
        }
        return s.choose(slot, try all(s, row));
    }
    fn pick(r: *Rounds, s: *Server, slot: *Slot, row: usize) !u32 {
        const few = &r.few[row];
        if (few.broken != 0) return error.InvalidLogits;
        // The words that end an answer count as one, with the best of their
        // scores.
        const ends = s.e.text.ends[0..s.e.text.end_count];
        var ids: [most_tops + 1]u32 = undefined;
        var values: [most_tops + 1]f32 = undefined;
        var n: usize = @min(few.count, most_tops);
        @memcpy(ids[0..n], few.ids[0..n]);
        @memcpy(values[0..n], few.values[0..n]);
        var end = few.ends[0];
        for (few.ends[1..ends.len]) |x| end = @max(end, x);
        var mass = few.mass;
        var end_share: f32 = 0;
        if (n > 0) {
            if (end > few.left) {
                ids[n] = ends[0];
                values[n] = end;
                n += 1;
            } else if (slot.settings.temperature > 0) {
                end_share = @exp((end - few.most) / slot.settings.temperature);
                mass += end_share;
            }
        }
        if (slot.settings.greedy()) {
            if (n == 0) return @intCast(std.mem.findMax(f32, try all(s, row)));
            var best: usize = 0;
            for (values[0..n], ids[0..n], 0..) |x, id, i| {
                if (x > values[best] or (x == values[best] and id < ids[best])) best = i;
            }
            return if (std.math.isFinite(values[best])) ids[best] else error.InvalidLogits;
        }
        // The sum counts from the highest score of those that are no end.
        if (n > 0 and end > few.most) mass *= @exp((few.most - end) / @max(1e-6, slot.settings.temperature));
        return switch (try slot.sampler.pickFew(.{ .ids = ids[0..n], .values = values[0..n], .left = few.left, .mass = mass })) {
            .token => |token| token,
            .all => blk: {
                decoder.times.all.add("words chosen from all", 1);
                break :blk slot.sampler.pick(try all(s, row));
            },
            // The card has drawn one of them, unless penalties change their
            // shares; the end is not among those it knows.
            .rest => |rest| if (slot.settings.plain() and few.mass > 0) (if (rest * mass < end_share) ends[0] else few.drawn) else slot.sampler.pickLeft(try all(s, row), ids[0..n], rest),
        };
    }
    /// All scores of a row of the pass that has just ended.
    fn all(s: *Server, row: usize) ![]f32 {
        const e = s.e;
        try e.decoder.takeScores(row, e.decoder.logits[0..e.model.vocabulary]);
        return e.scores(0);
    }
};
