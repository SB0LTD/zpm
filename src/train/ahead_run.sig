//! The training of a head that guesses ahead (ahead.sig), after that of the
//! model it belongs to. The model stays where it is, reads the rows and gives
//! what its layers make of them; the head learns from that on the processor.
const std = @import("std");
const ahead = @import("ahead.sig");
const ahead_file = @import("ahead_file.sig");
const drafter = @import("drafter.sig");
const files = @import("files.sig");
const model = @import("model.sig");
const optimizer = @import("optimizer.sig");
const random = @import("random.sig");
const rows = @import("rows.sig");
const Memory = @import("memory.sig").Memory;

const F = f32;
const Head = ahead.Head(F);
const Host = model.Model(F);

/// Of a new head, and of one that the makers have taught already.
const new_rate = 3e-4;
const old_rate = 5e-5;
/// Words that an `eagle3` head knows: the most common of the rows. The heads
/// of the makers know as many of 32,000 to 128,000.
const most_words = 8192;
/// Layers and rank of a `dspark` head. The makers' for Qwen3 have 5 and 256,
/// for a million texts; these are for a few thousand.
const block_layers = 3;
const block_rank = 64;
/// The end of longer texts is learned.
const most_text = 1024;
/// Guesses that count in a text, in each round or in all blocks.
const most_asked = 192;
const most_checks = 32;

/// What passes between the model and the head.
const Flow = struct {
    taps: model.Taps(F),
    says: []i32,
    counts: []bool,
    right: []bool,
    ahead: usize,

    fn init(memory: *Memory, plan: *const ahead_file.Plan, most: usize, count: usize) !Flow {
        const w = plan.shape.width;
        const own = plan.shape.kind == .mtp;
        return .{
            .taps = .{ .from = if (own) &.{} else plan.taps(), .out = if (own) &.{} else try memory.take(F, most * plan.shape.taps * w), .last = try memory.take(F, most * w), .room = try memory.take(F, most * w) },
            .says = try memory.take(i32, most),
            .counts = try memory.take(bool, most),
            .right = try memory.take(bool, most * count),
            .ahead = count,
        };
    }
    /// A text of the line that the model has just read, or its end.
    fn text(f: *const Flow, head: *const Head, line: *const model.Line, seg: model.Segment, own_counts: []bool) Head.Text {
        const w = head.shape.width;
        const each = head.shape.taps * w;
        const from = @max(seg.start, seg.end -| most_text);
        const from_taps = if (head.shape.kind == .mtp) f.taps.last else f.taps.out;
        for (own_counts[0 .. seg.end - from], line.targets[from..seg.end]) |*c, t| c.* = t >= 0;
        return .{ .tokens = line.tokens[from..seg.end], .taps = from_taps[from * each .. seg.end * each], .last = f.taps.last[from * w .. seg.end * w], .counts = own_counts[0 .. seg.end - from] };
    }
};

/// How the guesses do on some texts.
fn measure(r: anytype, engine: anytype, head: *Head, flow: *const Flow, texts: *rows.Stream, at: *const rows.Room) !drafter.Taken {
    var t: drafter.Taken = .{};
    texts.given = 0;
    while (texts.next(at)) |line| {
        if (r.look() != .go_on) return error.Stopped;
        try drafter.says(engine, &line, &flow.taps, drafter.vocabularyOf(r), flow.says);
        for (line.segments) |seg| {
            const text = flow.text(head, &line, seg, flow.counts);
            const n = text.tokens.len;
            const says = flow.says[seg.end - n .. seg.end];
            // What does not count was not asked for.
            for (says, text.counts) |*s, c| if (!c) {
                s.* = -1;
            };
            try head.guessesOf(&text, says, flow.ahead, flow.right);
            t.addAhead(flow.right[0 .. n * flow.ahead], text.counts, flow.ahead);
        }
    }
    return t;
}

/// The rows that teach and those it is measured on, without answers of the
/// model: for a kind that cannot write any here.
fn plainLessons(r: anytype) !drafter.Lessons {
    const memory = &r.memory;
    const all = r.learn.list.len;
    const order = try memory.take(u32, all);
    for (order, 0..) |*o, i| o.* = @intCast(i);
    random.shuffle(u32, random.keyOf(r.s.seed, &.{0xd4af}), order);
    const held = r.held.list.len > 0;
    const left: usize = if (held or all < 2) 0 else @min(most_checks, @max(1, all / 8));
    const learn = &(try memory.take(rows.Rows, 2))[0];
    const checks = &(try memory.take(rows.Rows, 2))[1];
    learn.* = .{};
    checks.* = .{};
    const taught = try memory.take([]const u32, @min(r.s.draft.?.rows, all - left));
    for (taught, order[0..taught.len]) |*o, i| o.* = r.learn.list[i];
    learn.list = taught;
    if (held) checks.list = r.held.list[0..@min(most_checks, r.held.list.len)] else {
        const own = try memory.take([]const u32, @max(left, @min(all, 1)));
        for (own, order[all - own.len ..]) |*o, i| o.* = r.learn.list[i];
        checks.list = own;
    }
    return .{ .learn = learn, .labels = &.{}, .checks = checks };
}

/// The most common words of the rows that count, by number.
fn commonWords(memory: *Memory, list: []const *const rows.Rows, ends: []const u32, vocab: usize) ![]const u32 {
    const seen = try memory.take(u32, vocab);
    for (list) |x| for (x.list) |row| for (row) |t| {
        // Words of questions too, but only when there is room for them.
        const id = t & ~rows.learned;
        if (id < vocab) seen[id] +|= if (t & rows.learned != 0) 1000 else 1;
    };
    for (ends) |id| if (id < vocab) {
        seen[id] = std.math.maxInt(u32);
    };
    const order = try memory.take(u32, vocab);
    for (order, 0..) |*o, i| o.* = @intCast(i);
    const By = struct {
        fn less(by: []const u32, a: u32, b: u32) bool {
            return if (by[a] == by[b]) a < b else by[a] > by[b];
        }
    };
    std.sort.heap(u32, order, @as([]const u32, seen), By.less);
    const out = order[0..@min(most_words, vocab)];
    std.sort.heap(u32, out, {}, std.sort.asc(u32));
    return out;
}

fn planFor(big: *const Host, kind: ahead.Kind, want: *const drafter.Want, vocabulary: usize) ahead_file.Plan {
    const s = &big.shape;
    var p: ahead_file.Plan = .{ .shape = .{
        .kind = kind,
        .width = s.width,
        .heads = s.heads,
        .groups = s.groups,
        .head = s.head,
        .inner = s.inner,
        .eps = s.eps,
        .qk_norm = kind != .eagle3 and s.qk_norm,
        .gated = kind == .mtp and s.gated,
        .words = if (kind == .eagle3) @min(most_words, s.vocab) else s.vocab,
        .vocab = s.vocab,
        .out_gain = s.score_gain,
    } };
    p.shape.taps = ahead_file.chosen(kind, s.layers, &p.from);
    if (kind == .dspark) {
        p.shape.layers = @min(block_layers, s.layers);
        p.shape.rank = block_rank;
        p.shape.block = @max(2, want.ahead);
        // A number of the table that no text has, as far as there is one.
        p.shape.mask = @intCast(@min(s.vocab - 1, vocabulary));
    }
    return p;
}
/// A new head begins as the last layers of the model do, as far as they fit.
fn begin(r: anytype, head: *Head, big: *Host) !void {
    const s = &head.shape;
    const w = s.width;
    const put = struct {
        fn all(h: *Head, param: u32, from: []const F) void {
            @memcpy(h.params[param].w, from);
        }
    }.all;
    // What the last of the layers that it reads made goes through at first.
    const fc = &head.params[head.fc];
    for (0..w) |i| fc.w[i * fc.cols + (s.taps - 1) * w + i] += 1;
    put(head, head.last, drafter.gainOf(big, &big.last));
    for (head.layers[0..s.layers], 0..) |*l, i| {
        const from = &big.layers[if (s.layers == 1) big.layers.len - 1 else big.layers.len - s.layers + i];
        const at = struct {
            fn of(x: anytype, m: model.Module) *const model.Linear(F) {
                return &x.linear[@backingInt(m)];
            }
        }.of;
        put(head, l.second, drafter.gainOf(big, &from.second));
        drafter.wholeOf(big, at(from, .gate_proj), head.params[l.wg].w);
        drafter.wholeOf(big, at(from, .up_proj), head.params[l.wu].w);
        drafter.wholeOf(big, at(from, .down_proj), head.params[l.wd].w);
        drafter.wholeOf(big, at(from, .o_proj), head.params[l.wo].w);
        if (s.kind == .dspark) {
            put(head, l.first, drafter.gainOf(big, &from.first));
            drafter.wholeOf(big, at(from, .q_proj), head.params[l.wq].w);
            drafter.wholeOf(big, at(from, .k_proj), head.params[l.wk].w);
            drafter.wholeOf(big, at(from, .v_proj), head.params[l.wv].w);
            if (l.q != model.no_param) put(head, l.q, drafter.gainOf(big, &from.q));
            if (l.k != model.no_param) put(head, l.k, drafter.gainOf(big, &from.k));
            continue;
        }
        put(head, l.other, drafter.gainOf(big, &from.first));
        // The second half of what goes in is the state; the word beside it
        // begins small. Without the norms of its queries the attention of
        // such a model would be far too sharp: it begins anew.
        for ([_]model.Module{ .q_proj, .k_proj, .v_proj }, [_]u32{ l.wq, l.wk, l.wv }) |m, param| {
            if (big.shape.qk_norm and m != .v_proj) continue;
            const x = at(from, m);
            const whole = try r.memory.take(F, x.out * x.in);
            drafter.wholeOf(big, x, whole);
            for (0..x.out) |row| @memcpy(head.params[param].w[row * 2 * w + w ..][0..w], whole[row * w ..][0..w]);
        }
    }
    if (s.kind != .eagle3) return;
    const own = &head.params[head.own_out];
    const gain: F = @floatCast(s.out_gain);
    for (0..s.words) |i| {
        const got = head.big_out.part(i, 0, own.w[i * w ..][0..w]);
        for (own.w[i * w ..][0..w], got) |*o, x| o.* = x * gain;
    }
}

fn plainRows(big: *const Host, x: *const model.Weight(F)) !@import("matrix.sig").Rows(F) {
    return switch (drafter.still(big, x)) {
        .plain => |p| p,
        else => error.WeightsBroken,
    };
}

pub fn run(r: anytype) !void {
    const want = &r.s.draft.?;
    const big = &r.loaded.model;
    drafter.progress(r, "The model answers, to measure its drafter", 0, 1);
    if (r.on_card) {
        try r.cards.push(r.states);
        try r.cards.renew();
        const front = r.cards.row(0);
        front.setPlainly(true);
        return with(r, &front, want, big);
    }
    big.plainly = true;
    big.renew();
    if (want.kind != .mtp) try big.remember(&r.memory, 2 * r.most);
    return with(r, big, want, big);
}
fn with(r: anytype, engine: anytype, want: *const drafter.Want, big: *Host) !void {
    const memory = &r.memory;
    const kind: ahead.Kind = switch (want.kind) {
        .mtp => .mtp,
        .dspark => .dspark,
        else => .eagle3,
    };
    const given = if (kind == .mtp) try plainLessons(r) else try drafter.lessons(r, engine, false);
    const plan = planFor(big, kind, want, r.words.sizes.len);
    const s = &plan.shape;
    const table = try plainRows(big, &big.table);
    const out = if (big.shape.tied) table else try plainRows(big, &big.out);
    const head = &(try memory.take(Head, 1))[0];
    head.* = .{ .shape = s.*, .pool = r.pool, .table = table, .big_out = out, .turns = big.turns, .stop = if (big.stop) |x| .{ .context = x.context, .ask = x.ask } else null };
    if (kind == .eagle3) {
        head.ids = try commonWords(memory, &.{ given.learn, given.checks }, r.ends[0..r.ends_n], s.vocab);
        const few = try memory.take(F, s.words * s.width);
        for (head.ids, 0..) |id, i| {
            const to = few[i * s.width ..][0..s.width];
            const got = out.part(id, 0, to);
            if (got.ptr != @as([*]align(1) const F, @ptrCast(to.ptr))) for (to, got) |*o, x| {
                o.* = x;
            };
        }
        head.big_out = .of(few.ptr, s.width);
    }
    try head.make(memory, if (kind == .mtp) null else r.s.seed);
    if (kind == .mtp) {
        var missing: []const u8 = "";
        ahead_file.fillFrom(head, memory, &r.loaded.weights, &missing) catch return error.HeadMissing;
        // They are stored as the distance from one.
        for (head.params) |*p| if (p.rows == 1) for (p.w) |*x| {
            x.* += 1;
        };
    } else try begin(r, head, big);

    const longest: usize = @min(r.most, most_text);
    const rounds: usize = @min(want.ahead, ahead.most_ahead);
    const ahead_now = if (kind == .dspark) s.block else rounds;
    const most_rows = if (kind == .dspark) @max(s.block, most_asked / s.block * s.block) else rounds * longest;
    try head.prepare(memory, most_rows, if (kind == .dspark) longest + most_rows else most_rows, longest + ahead.most_ahead, rounds, true);
    const states = try memory.take(optimizer.State, head.params.len);
    var numbers: usize = 0;
    for (head.params, states) |*p, *x| {
        p.g = try memory.take(F, p.w.len);
        x.* = try .init(.eight, memory, p.w.len);
        numbers += p.w.len;
    }
    const name = switch (kind) {
        .mtp => "MTP",
        .eagle3 => "EAGLE-3",
        .dspark => "DSpark",
    };
    r.log("info", "The drafter is a head of the kind {s}: {d} numbers learn from {d} rows on the processor, and it is measured on {d} answers", .{ name, numbers, given.learn.list.len, given.checks.list.len });

    const at = try rows.Room.init(memory, r.most);
    const flow = try Flow.init(memory, &plan, r.most, ahead_now);
    var checks = try rows.Stream.init(memory, given.checks, null, r.most, given.checks.list.len);
    const before = try measure(r, engine, head, &flow, &checks, &at);
    const limit: u64 = @max(1, @as(u64, @intFromFloat(@ceil(want.epochs * @as(f64, @floatFromInt(given.learn.list.len)) - 1e-6))));
    var stream = try rows.Stream.init(memory, given.learn, r.s.seed, r.most, limit);
    const total = stream.count();
    const rate = if (want.rate > 0) want.rate else if (kind == .mtp) @as(f64, old_rate) else new_rate;
    var step: u64 = 0;
    var learned: u64 = 0;
    var curve: [8]f64 = @splat(0);
    var steps: [8]f64 = @splat(0);
    while (stream.next(&at)) |line| {
        if (r.look() != .go_on) return error.Stopped;
        step += 1;
        try engine.passTaps(&line, &flow.taps);
        for (head.params) |*p| @memset(p.g, 0);
        var loss: f64 = 0;
        var texts: f64 = 0;
        for (line.segments, 0..) |seg, i| {
            const text = flow.text(head, &line, seg, flow.counts);
            loss += try head.lesson(&text, most_asked, random.keyOf(r.s.seed, &.{ 0xa4ead, step, i }), true) orelse continue;
            texts += 1;
        }
        if (texts > 0) {
            loss /= texts;
            if (!std.math.isFinite(loss)) return error.NoNumber;
            learned += 1;
            try update(r, head, states, step, total, rate, 1 / texts);
            const part: usize = @intCast((step - 1) * curve.len / total);
            curve[part] += loss;
            steps[part] += 1;
        }
        if (step % 10 != 0 and step != total) continue;
        drafter.progress(r, "The drafter learns", @intCast(step), @intCast(total));
        if (texts > 0) r.measured("Loss of the drafter", step, loss);
    }
    if (learned == 0) return error.NothingCounts;
    const after = try measure(r, engine, head, &flow, &checks, &at);
    try keep(r, head, &plan, big.shape.layers);

    var text: [100]u8 = undefined;
    var w: std.Io.Writer = .fixed(&text);
    for (curve, steps) |x, n| if (n > 0) w.print(" {d:.2}", .{x / n}) catch break;
    r.log("info", "The drafter learned in {d} steps of up to {d} tokens; its loss on the way:{s}", .{ step, r.most, w.buffered() });
    r.say("{{\"type\":\"drafter\",\"path\":\"drafter\",\"kind\":\"{t}\",\"layers\":{d},\"ahead\":{d},\"before\":{d:.4},\"after\":{d:.4},\"words\":{d:.3}}}", .{ kind, s.layers, ahead_now, before.share(), after.share(), after.each() });
    r.log(if (after.each() < 1.2) "warning" else "info", "Of {d} words guessed at a time the model takes {d:.1} in 100; before the drafter learned it took {d:.1}. A pass of the model then gives {d:.2} words instead of 1{s}", .{ ahead_now, after.share() * 100, before.share() * 100, after.each(), if (after.each() < 1.2) ": it will hardly be faster. More rows or passes help" else "" });
    if (kind == .mtp) r.log("info", "The drafter lies beside the adapter as mtp.safetensors: an export of the model with this adapter takes it in", .{});
}
fn update(r: anytype, head: *Head, states: []optimizer.State, step: u64, total: u64, rate: f64, one: f64) !void {
    var square: f64 = 0;
    for (head.params) |*p| square += optimizer.square(r.pool, p.g);
    const length = @sqrt(square) * one;
    if (!std.math.isFinite(length)) return error.NoNumber;
    const factor = one * if (length > 1) 1 / length else 1;
    for (head.params, states, 0..) |*p, *x, i| {
        const how: optimizer.How = .{ .step = step, .rate = rate * optimizer.rate(.linear, step, total, @min(100, total / 10)), .decay = if (p.decay) 0.01 else 0, .beta1 = 0.9, .beta2 = 0.999, .scale = factor, .seed = r.s.seed };
        x.update(r.pool, p.w, p.g, &how, i);
    }
}
fn keep(r: anytype, head: *const Head, plan: *const ahead_file.Plan, layers: usize) !void {
    var b: [4096]u8 = undefined;
    var real: [4096]u8 = undefined;
    const to = try files.join(&real, r.folder, "drafter");
    if (plan.shape.kind != .mtp) {
        var map = try files.Map.open(try files.join(&b, r.s.folder, "config.json"));
        defer map.close();
        var w: std.Io.Writer = .fixed(&r.text);
        ahead_file.writeConfig(&w, plan, layers, map.bytes) catch return error.ConfigBroken;
        return ahead_file.save(head, &r.memory, to, "model.safetensors", w.buffered(), false);
    }
    try ahead_file.save(head, &r.memory, to, "mtp.safetensors", "", true);
    // And beside the adapter, where an export looks for it.
    var made = try files.Map.open(try files.join(&b, to, "mtp.safetensors"));
    defer made.close();
    var c: [4096]u8 = undefined;
    var out = try files.Out.make(try std.fmt.bufPrint(&c, "{s}/result/mtp.safetensors", .{r.folder}));
    defer out.close();
    try out.put(made.bytes);
    try out.end();
}

test "the words that a head knows: the common ones, by number" {
    const t = std.testing;
    const S = struct {
        var memory: Memory = .{};
    };
    defer S.memory.close();
    const some = [_][]const u32{ &.{ 7, 7, 7, 3 | rows.learned }, &.{ 9 | rows.learned, 9 | rows.learned, 12 } };
    const list: rows.Rows = .{ .list = &some };
    const got = try commonWords(&S.memory, &.{&list}, &.{2}, 11);
    try t.expectEqual(11, got.len);
    for (got[0 .. got.len - 1], got[1..]) |a, b| try t.expect(a < b);
}
