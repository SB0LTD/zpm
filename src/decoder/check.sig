//! Checks a model file by numbers, for tools/decoder_test.py and by hand:
//!
//!   check MODEL tokens FILE         the tokens of a text file
//!   check MODEL scores FILE IDS..   scores after each token, as f32, to FILE
//!   check MODEL same                read at once, in parts and one by one
//!                                   gives the same
//!   check MODEL near                the fast paths against f32
//!   check MODEL hear MMPROJ WAVE FILE
//!                                   the rows of a recording, as f32, to FILE
//!   check MODEL speed [N]           tokens a second, with N tokens read
//!   check MODEL blocks FILE N IDS.. of a diffusion model: N tokens or a few
//!                                   more after IDS, the likeliest. Writes a
//!                                   line for each round: the place of the
//!                                   block and its tokens, -1 where it is
//!                                   blank. The scores of the block in each
//!                                   round go to FILE as f32, if it is not -
//!   check MODEL drafts STEP IDS..   what the drafter given with --draft says
//!                                   after every STEP tokens, for as many
//!                                   conversations as there are slots at once.
//!                                   The second begins 3 tokens later, and so
//!                                   on. A line: which one, how many tokens
//!                                   the model has read of it, and each guess
//!                                   with its share
//!
//! `--serve` (`scores` go the way of a server for many) and `--pool MB`,
//! `--exact`, `--threads N`, `--context N`, `--card MB` (0: none), `--layers N`
//! (on the card), `--batch N`, `--keep-back N`, `--cards 0,0` and
//! `--card-shares 70,30` as the engine has them, `--each-layer` and `--meet-in-memory` too, `--step N` (tokens read at once),
//! `--block N`, `--block-rounds N` and `--block-sure X` (of a diffusion model),
//! `--draft PATH` and `--draft-card-layers N` (0: on the processor),
//! `--slots N`, `--cache-type T`, `--load WAY`, `--round T` and `--lora PATH STRENGTH` go in
//! front of the rest.
//! Of a model made of experts `scores` also writes, to FILE.experts, which of
//! them each token went to: u32 by layer, token and rank. `near` lets the
//! second way take the experts of the first, so that a choice between two that
//! are almost alike does not hide how near the rest is.
//! On the card `near` holds its kernels for many tokens against those for one.
const std = @import("std");
const process = @import("sig_process");
const stdio = @import("engine_stdio");
const decoder = @import("decoder");
const engine = decoder.engine;

var e: engine.Engine = .{};
var small: engine.Engine = .{};
/// Which conversation: the last there is.
var slot: u32 = 0;
var ids: [1 << 16]u32 = undefined;
var text: [1 << 20]u8 = undefined;
var choices: ?*const decoder.decoder.Choices = null;
var ears: decoder.ears.Ears = undefined;

/// One argument at a time stands in a buffer; those that stay are copied.
const Arguments = struct {
    var buffer: [32768]u8 = undefined;
    var kept: [8192]u8 = undefined;
    it: process.Argv_Iterator,
    used: usize = 0,

    fn next(a: *Arguments) ?[]const u8 {
        return (a.it.next() catch null) orelse return null;
    }
    fn keep(a: *Arguments) ?[]const u8 {
        const s = a.next() orelse return null;
        if (s.len > kept.len - a.used) return null;
        @memcpy(kept[a.used..][0..s.len], s);
        a.used += s.len;
        return kept[a.used - s.len .. a.used];
    }
};
const Quiet = struct {
    pub fn at(_: Quiet, _: f32) !void {}
};

/// Any tokens will do where only two ways are compared.
fn fill(n: usize) []const u32 {
    var random = std.Random.DefaultPrng.init(5);
    for (ids[0..n]) |*t| t.* = random.random().uintLessThan(u32, @intCast(e.text.texts.len));
    return ids[0..n];
}
fn read(tokens: []const u32, most: usize) void {
    var at: usize = 0;
    while (at < tokens.len) {
        const n = @min(@min(most, e.decoder.batch), tokens.len - at);
        go(tokens[at..][0..n], at, null);
        at += n;
    }
}
/// The scores after the last token, or after each to `all`. A few go the way
/// of an answer's tokens.
fn go(tokens: []const u32, at: usize, all: ?[]f32) void {
    var rows: [512]decoder.Row = undefined;
    for (rows[0..tokens.len], at..) |*row, place| row.* = .{ .slot = slot, .place = @intCast(place) };
    e.decoder.read(.{ .tokens = tokens, .rows = rows[0..tokens.len], .prompt = tokens.len > @max(3, e.decoder.plan.block), .scores = if (all != null) .each else .last, .to = all, .choices = choices }, engine.Never{}) catch unreachable;
}
/// The scores after each token as they come about when many are served: this
/// conversation in all the ways that a pass may have rows of it, and another
/// in the same passes that is one token behind.
fn many(tokens: []const u32, all: []f32) !void {
    const d = &e.decoder;
    // (what the driver said, when it is that)
    errdefer if (d.card.trouble().len > 0) std.log.err("{s}", .{d.card.trouble()});
    if (!d.serves()) return error.NotAllOnCard;
    if (decoder.decoder.Decoder.linesOf(e.decoder.plan) < @as(usize, if (slot == 0) 17 else 34)) return error.NoRoom;
    const size = e.model.vocabulary;
    const other: u32 = 0;
    const heat: [512]decoder.Ask.Heat = @splat(.{});
    // Rows of prompts, then of answers.
    const turns = [_][2]usize{ .{ 17, 0 }, .{ 0, 1 }, .{ 8, 5 }, .{ 0, 9 }, .{ 1, 0 }, .{ 12, 1 } };
    var at: usize = 0;
    var turn: usize = 0;
    while (at < tokens.len) : (turn += 1) {
        var said: [512]u32 = undefined;
        var rows: [512]decoder.Row = undefined;
        var pieces: [4]decoder.decoder.Ask.Piece = undefined;
        var count: usize = 0;
        var n: usize = 0;
        var from = at;
        for (turns[turn % turns.len], [2]bool{ true, false }) |most, prompt| {
            const now = @min(most, tokens.len - from);
            if (now == 0) continue;
            const first = n;
            for (from..from + now) |place| {
                said[n] = tokens[place];
                rows[n] = .{ .slot = slot, .place = @intCast(place) };
                n += 1;
            }
            // The other's go with the answers, or are a piece of a prompt.
            if (prompt) {
                pieces[count] = .{ .from = first, .count = now, .prompt = true };
                count += 1;
            }
            const begin = n;
            if (slot != other) for (from..from + now) |place| if (place > 0) {
                said[n] = tokens[place - 1];
                rows[n] = .{ .slot = other, .place = @intCast(place - 1) };
                n += 1;
            };
            const piece: decoder.decoder.Ask.Piece = if (prompt) .{ .from = begin, .count = n - begin, .prompt = true } else .{ .from = first, .count = n - first, .prompt = false };
            if (piece.count > 0) {
                pieces[count] = piece;
                count += 1;
            }
            from += now;
        }
        try d.grow(slot, from);
        try d.grow(other, from);
        d.lay(0, said[0..n], rows[0..n]);
        try d.launch(.{ .tokens = said[0..n], .rows = rows[0..n], .pieces = pieces[0..count], .wide = n > 2, .few = .{ .from = 0, .words = e.text.texts.len, .ends = &.{}, .heat = heat[0..n] } });
        var few: [512]decoder.rounds.Few = undefined;
        try d.takeFew(few[0..n]);
        for (rows[0..n], 0..) |row, i| {
            const to = if (row.slot == slot) all[@as(usize, row.place) * size ..][0..size] else d.logits[0..size];
            try d.takeScores(i, to);
            const best = std.mem.findMax(f32, to);
            if (@abs(few[i].most - to[best]) > 1e-3 * @max(1, @abs(to[best]))) return error.FewDiffer;
        }
        at = from;
    }
}
/// The largest difference, as a share of the spread of the scores.
fn apart(a: []const f32, b: []const f32) f64 {
    var worst: f64 = 0;
    var sum: f64 = 0;
    var square: f64 = 0;
    for (a, b) |x, y| {
        if (!std.math.isFinite(x) or !std.math.isFinite(y)) return std.math.inf(f64);
        worst = @max(worst, @abs(@as(f64, x) - y));
        sum += x;
        square += @as(f64, x) * x;
    }
    const n: f64 = @floatFromInt(a.len);
    return worst / @sqrt(square / n - (sum / n) * (sum / n));
}

pub fn main(init: std.process.Init) !u8 {
    var args: Arguments = .{ .it = .init(init.minimal.args.vector, &Arguments.buffer) };
    _ = args.next();
    const path = args.keep() orelse return 2;
    var way: decoder.blocks.Way = .{};
    var options: engine.Options = .{ .threads = 16, .context = 2048 };
    var step: usize = 512;
    var draft: engine.Options.Draft = .{ .engine = &small, .path = "" };
    var given: [engine.most_adapters]engine.Options.Given = undefined;
    const what = while (args.keep()) |a| {
        if (std.mem.eql(u8, a, "--exact")) options.exact = true else if (std.mem.eql(u8, a, "--serve")) {
            options.serve = true;
            // Then a pass has room for some rows.
            options.look_up = true;
            options.ahead = decoder.guess.most;
        } else if (std.mem.eql(u8, a, "--pool")) {
            options.pool = try std.fmt.parseInt(u64, args.next().?, 10) << 20;
        } else if (std.mem.eql(u8, a, "--threads")) {
            options.threads = try std.fmt.parseInt(usize, args.next().?, 10);
        } else if (std.mem.eql(u8, a, "--layers")) {
            options.card_layers = try std.fmt.parseInt(usize, args.next().?, 10);
        } else if (std.mem.eql(u8, a, "--experts-on-processor")) {
            options.experts_here = try std.fmt.parseInt(usize, args.next().?, 10);
        } else if (std.mem.eql(u8, a, "--block")) {
            way.length = try std.fmt.parseInt(usize, args.next().?, 10);
        } else if (std.mem.eql(u8, a, "--block-rounds")) {
            way.rounds = try std.fmt.parseInt(usize, args.next().?, 10);
        } else if (std.mem.eql(u8, a, "--block-sure")) {
            way.sure = try std.fmt.parseFloat(f32, args.next().?);
        } else if (std.mem.eql(u8, a, "--step")) {
            step = try std.fmt.parseInt(usize, args.next().?, 10);
        } else if (std.mem.eql(u8, a, "--batch")) {
            options.batch = try std.fmt.parseInt(usize, args.next().?, 10);
        } else if (std.mem.eql(u8, a, "--keep-back")) {
            options.spare = try std.fmt.parseInt(usize, args.next().?, 10);
        } else if (std.mem.eql(u8, a, "--card")) {
            options.card = try std.fmt.parseInt(u64, args.next().?, 10) << 20;
        } else if (std.mem.eql(u8, a, "--cards")) {
            try options.cards.readNames(args.next().?);
        } else if (std.mem.eql(u8, a, "--each-layer")) {
            options.cards.each_layer = true;
        } else if (std.mem.eql(u8, a, "--meet-in-memory")) {
            options.cards.in_memory = true;
        } else if (std.mem.eql(u8, a, "--card-shares")) {
            try options.cards.readShares(args.next().?);
        } else if (std.mem.eql(u8, a, "--draft")) {
            draft.path = args.keep().?;
        } else if (std.mem.eql(u8, a, "--draft-card-layers")) {
            draft.card_layers = try std.fmt.parseInt(usize, args.next().?, 10);
        } else if (std.mem.eql(u8, a, "--slots")) {
            options.slots = try std.fmt.parseInt(usize, args.next().?, 10);
            slot = @intCast(options.slots - 1);
        } else if (std.mem.eql(u8, a, "--cache-type")) {
            options.kind = std.meta.stringToEnum(@TypeOf(options.kind), args.next().?).?;
        } else if (std.mem.eql(u8, a, "--load")) {
            options.weights = std.meta.stringToEnum(@TypeOf(options.weights), args.next().?).?;
        } else if (std.mem.eql(u8, a, "--round")) {
            options.round = decoder.folder.Round.fromLabel(args.next().?).?;
        } else if (std.mem.eql(u8, a, "--lora")) {
            const x = args.keep().?;
            given[options.adapters.len] = .{ .path = x, .strength = try std.fmt.parseFloat(f32, args.next().?) };
            options.adapters = given[0 .. options.adapters.len + 1];
        } else if (std.mem.eql(u8, a, "--context")) {
            options.context = try std.fmt.parseInt(usize, args.next().?, 10);
        } else break a;
    } else return 2;
    options.blocks = way;
    if (draft.path.len > 0) {
        options.draft = draft;
        options.ahead = decoder.guess.most;
    }
    const io = init.io;
    e.open(io, path, options, Quiet{}) catch {
        std.debug.print("{s}\n", .{e.problem()});
        return 1;
    };
    defer e.close(io);
    std.debug.print("{d} of {d} layers on the card {s} {s}\n", .{ e.card.layers(), e.model.layers.len, e.card.name(), e.card.why });
    if (e.card.count > 1) for (e.card.parts[0..e.card.count]) |*p| std.debug.print("from layer {d} on: {d} layers, {d} MB on {s}\n", .{ p.first, p.layers.len, p.used >> 20, p.card.label() });
    if (e.card.each_layer) {
        std.debug.print("each has a piece of every layer; they meet {s}\n", .{if (e.card.direct) "on the first card" else "in system memory"});
        for (e.card.parts[0..e.card.count]) |*p| std.debug.print("piece: {d} heads from {d}, {d} numbers from {d}, {d} words from {d}\n", .{ p.cut.heads, p.cut.first_head, p.cut.inner, p.cut.first_inner, p.cut.words, p.cut.first_word });
    } else if (options.cards.each_layer) std.debug.print("not split: {s}\n", .{e.card.undivided});
    var out_buf: [64 << 10]u8 = undefined;
    var out_file = std.Io.File.stdout().writerStreaming(io, &out_buf);
    const out = &out_file.interface;
    defer out.flush() catch {};
    const cwd = std.Io.Dir.cwd();

    if (std.mem.eql(u8, what, "tokens")) {
        const all = try cwd.readFile(io, args.next().?, &text);
        const n = try e.text.encode(all, &ids);
        for (ids[0..n]) |t| try out.print("{d} ", .{t});
        try out.print("\n", .{});
        // And back.
        var same = true;
        var at: usize = 0;
        for (ids[0..n], 0..) |t, i| {
            var b: [512]u8 = undefined;
            const s = e.text.decode(t, i == 0, &b);
            if (!std.mem.startsWith(u8, all[at..], s)) same = false;
            at = @min(all.len, at + s.len);
        }
        try out.print("{s}\n", .{if (same and at == all.len) "back the same" else "not the same back"});
        return 0;
    }
    const block = e.decoder.plan.block;
    if (std.mem.eql(u8, what, "blocks")) {
        if (block == 1) {
            std.debug.print("this model does not write in blocks\n", .{});
            return 1;
        }
        const to = args.keep().?;
        const file: ?std.Io.File = if (std.mem.eql(u8, to, "-")) null else try cwd.createFile(io, to, .{});
        defer if (file) |f| f.close(io);
        const count = try std.fmt.parseInt(usize, args.next().?, 10);
        var n: usize = 0;
        while (args.next()) |a| : (n += 1) ids[n] = try std.fmt.parseInt(u32, a, 10);
        var at: usize = 0;
        var len = n;
        var written: u64 = 0;
        var b: decoder.blocks.Block = .{};
        while (len < n + count) : (len = at + block) {
            while (len - at >= block) {
                const some = @min(e.decoder.batch, (len - at) / block * block);
                try e.read(slot, ids[at..][0..some], null, at, engine.Never{});
                at += some;
            }
            b.begin(ids[at..len]);
            while (b.filled.count() < block) {
                try e.fill(slot, &b, at, null);
                const seen = std.mem.sliceAsBytes(e.decoder.logits[0 .. block * e.model.vocabulary]);
                if (file) |f| try f.writePositionalAll(io, seen, written);
                written += seen.len;
                try out.print("{d}", .{at});
                for (0..block) |i| {
                    if (b.has(i)) try out.print(" {d}", .{b.cells[i]}) else try out.print(" -1", .{});
                }
                try out.print("\n", .{});
            }
            @memcpy(ids[at..][0..block], b.cells[0..block]);
        }
        return 0;
    }
    if (block > 1 and (std.mem.eql(u8, what, "same") or std.mem.eql(u8, what, "near"))) {
        std.debug.print("`same` and `near` are for models that write one token after the other\n", .{});
        return 1;
    }
    if (std.mem.eql(u8, what, "drafts")) {
        const x = e.drafter orelse {
            std.debug.print("there is no drafter\n", .{});
            return 1;
        };
        std.debug.print("the drafter is {s} {s}\n", .{ if (x.on_card) "on the card" else "on the processor", x.why });
        const by = try std.fmt.parseInt(usize, args.next().?, 10);
        var n: usize = 0;
        while (args.next()) |a| : (n += 1) ids[n] = try std.fmt.parseInt(u32, a, 10);
        const slots = e.decoder.plan.slots;
        const most = decoder.guess.most;
        var tokens: [engine.most_slots][most]u32 = undefined;
        var shares: [engine.most_slots][most]f32 = undefined;
        var wanted: [engine.most_slots]decoder.dflash.Wanted = undefined;
        const each = @min(most, x.longest());
        var at: usize = 0;
        while (at + by + 1 + 3 * (slots - 1) <= n) : (at += by) {
            for (0..slots) |i| {
                slot = @intCast(i);
                var from = at;
                while (from < at + by) {
                    const some = @min(@min(step, e.decoder.batch), at + by - from);
                    go(ids[3 * i + from ..][0..some], from, null);
                    from += some;
                }
                wanted[i] = .{ .slot = i, .tokens = ids[3 * i ..][0 .. at + by + 1], .out = tokens[i][0..each], .shares = shares[i][0..each] };
            }
            x.guess(wanted[0..slots]);
            for (wanted[0..slots]) |*one| {
                try out.print("{d} {d}", .{ one.slot, at + by });
                for (one.out[0..one.found], one.shares[0..one.found]) |token, share| try out.print(" {d} {d:.6}", .{ token, share });
                try out.print("\n", .{});
            }
        }
        return 0;
    }
    if (std.mem.eql(u8, what, "scores")) {
        const to = args.keep().?;
        var n: usize = 0;
        while (args.next()) |a| : (n += 1) ids[n] = try std.fmt.parseInt(u32, a, 10);
        const size = e.model.vocabulary;
        var region = try @import("page_region").reserve(4 * size * n);
        defer region.close();
        const all = try region.view(f32, 0, size * n);
        const used = e.model.experts_used;
        var chosen = try @import("page_region").reserve(@max(4, 4 * e.model.layers.len * n * used));
        defer chosen.close();
        @memset(chosen.bytes, 0);
        const list: decoder.decoder.Choices = .{ .all = try chosen.view(u32, 0, e.model.layers.len * n * used), .places = n, .used = used };
        if (used > 0) choices = &list;
        var at: usize = 0;
        if (options.serve) try many(ids[0..n], all) else while (at < n) {
            // Whole blocks, and as many tokens as were given must be such.
            const k = @min(@max(step, block) / block * block, @min(e.decoder.batch, n - at));
            go(ids[at..][0..k], at, all[at * size ..][0 .. k * size]);
            at += k;
        }
        try cwd.writeFile(io, .{ .sub_path = to, .data = region.bytes[0 .. 4 * size * n] });
        var name: [4096]u8 = undefined;
        if (used > 0) try cwd.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&name, "{s}.experts", .{to}), .data = std.mem.sliceAsBytes(list.all) });
        return 0;
    }
    if (std.mem.eql(u8, what, "same")) {
        const tokens = fill(200);
        const Keep = struct {
            var first: [engine.most_vocabulary]f32 = undefined;
        };
        const first = Keep.first[0..e.model.vocabulary];
        read(tokens, 128);
        @memcpy(first, e.decoder.logits[0..e.model.vocabulary]);
        var worst: f64 = 0;
        // The card reads single tokens with other kernels: `near` is for them.
        const parts = [_]usize{ 7, 64, 1 };
        for (parts[0..if (e.card.m != null) 2 else 3]) |some| {
            read(tokens, some);
            worst = @max(worst, apart(first, e.decoder.logits[0..e.model.vocabulary]));
        }
        // And after a part of it was overwritten by another text.
        for (ids[150..200]) |*t| t.* ^= 1;
        read(tokens, 128);
        for (ids[150..200]) |*t| t.* ^= 1;
        go(tokens[150..200], 150, null);
        worst = @max(worst, apart(first, e.decoder.logits[0..e.model.vocabulary]));
        // Rows in the place of words that are the words' own.
        const width = e.model.width;
        var region = try @import("page_region").reserve(4 * 200 * width);
        defer region.close();
        const given_rows = try region.view(f32, 0, 200 * width);
        e.decoder.words(tokens, given_rows);
        for ([_]usize{ 0, 100 }) |at| {
            const nothing: [100]u32 = @splat(decoder.ears.tokenOf(1, 0));
            try e.read(slot, &nothing, given_rows[at * width ..][0 .. 100 * width], at, engine.Never{});
        }
        go(tokens[199..200], 199, null);
        const by_rows = apart(first, e.decoder.logits[0..e.model.vocabulary]);
        // The card reads that last token with other kernels.
        if (e.card.m == null) worst = @max(worst, by_rows);
        try out.print("rows for words: {e:.2} apart\n", .{by_rows});
        try out.print("same: at most {e:.2} apart: {s}\n", .{ worst, if (worst < 1e-5) "PASS" else "FAIL" });
        return @intFromBool(worst >= 1e-5);
    }
    if (std.mem.eql(u8, what, "near")) {
        const tokens = fill(100);
        const Keep = struct {
            var first: [engine.most_vocabulary]f32 = undefined;
        };
        const used = e.model.experts_used;
        const count = e.model.layers.len * tokens.len * used;
        var chosen = try @import("page_region").reserve(@max(4, 2 * 4 * count));
        defer chosen.close();
        @memset(chosen.bytes, 0);
        var lists: [2]decoder.decoder.Choices = undefined;
        for (&lists, 0..) |*x, i| x.* = .{ .all = try chosen.view(u32, 4 * i * count, count), .places = tokens.len, .used = used };
        if (used > 0) choices = &lists[0];
        read(tokens, 100);
        const first = Keep.first[0..e.model.vocabulary];
        @memcpy(first, e.decoder.logits[0..e.model.vocabulary]);
        // On the card the exact path is the one for single tokens.
        e.decoder.engine.exact = true;
        const other: usize = if (e.card.m != null) 1 else 100;
        if (used > 0) {
            choices = &lists[1];
            read(tokens, other);
            var differ: usize = 0;
            for (0..e.model.layers.len) |l| for (0..tokens.len) |place| {
                const mine = lists[1].of(l, place);
                differ += for (lists[0].of(l, place)) |x| {
                    if (std.mem.indexOfScalar(u32, mine, x) == null) break 1;
                } else @as(usize, 0);
            };
            try out.print("experts: {d} of {d} choices differ; with its own choices at most {e:.2} apart\n", .{ differ, e.model.layers.len * tokens.len, apart(e.decoder.logits[0..e.model.vocabulary], first) });
            lists[0].given = true;
            choices = &lists[0];
        }
        read(tokens, other);
        const worst = apart(e.decoder.logits[0..e.model.vocabulary], first);
        try out.print("near: at most {e:.2} apart: {s}\n", .{ worst, if (worst < 0.35) "PASS" else "FAIL" });
        return @intFromBool(worst >= 0.35);
    }
    if (std.mem.eql(u8, what, "hear")) {
        const from = args.keep().?;
        const wave = args.keep().?;
        const to = args.keep().?;
        var clock = try stdio.Host.open();
        const a = clock.nowNs();
        ears.open(io, from, &e.pool, e.model.width) catch |err| {
            std.debug.print("{s}: {s}\n", .{ @errorName(err), if (err == error.Unsupported) ears.m.why else "" });
            return 1;
        };
        defer ears.close();
        const b = clock.nowNs();
        ears.begin();
        const known = try ears.add(.{ .path = wave });
        const size = decoder.ears.rows_each * e.model.width;
        var region = try @import("page_region").reserve(4 * known.rows * e.model.width);
        defer region.close();
        const all = try region.view(f32, 0, known.rows * e.model.width);
        const windows = known.rows / decoder.ears.rows_each;
        const c = clock.nowNs();
        for (0..windows) |i| @memcpy(all[i * size ..][0..size], try ears.window(known.hash, i, .{}));
        const d = clock.nowNs();
        try cwd.writeFile(io, .{ .sub_path = to, .data = region.bytes[0 .. 4 * all.len] });
        try out.print("hear: {d} windows, opened in {d} ms, {d} ms for each window\n", .{ windows, (b - a) / std.time.ns_per_ms, (d - c) / std.time.ns_per_ms / windows });
        return 0;
    }
    if (std.mem.eql(u8, what, "speed")) {
        const n = if (args.next()) |a| try std.fmt.parseInt(usize, a, 10) else 512;
        var clock = try stdio.Host.open();
        const tokens = fill(n + 32);
        read(tokens[0..@min(n, 512)], 512);
        const a = clock.nowNs();
        read(tokens[0..n], 512);
        const b = clock.nowNs();
        for (0..32) |i| go(tokens[n + i ..][0..1], n + i, null);
        const c = clock.nowNs();
        try out.print("{d} threads: reads {d:.0} tokens/s, writes {d:.1} tokens/s\n", .{ options.threads, @as(f64, @floatFromInt(n)) * 1e9 / @as(f64, @floatFromInt(b - a)), 32e9 / @as(f64, @floatFromInt(c - b)) });
        return 0;
    }
    return 2;
}
