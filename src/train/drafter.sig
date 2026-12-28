//! A drafter: a small model that guesses the next words of the large one. The
//! large one then looks at several guesses in one pass and takes them up to
//! the first that it would not have said, so answers stay the same and come
//! sooner (Leviathan and others, 2023).
//!
//! It is cut out of the large model, as it is after the training: the same
//! table of words and last matrix, and a few of its layers, which then learn
//! what the large one says. The result is a whole model of its own.
const std = @import("std");
const card_model = @import("card_model.sig");
const files = @import("files.sig");
const Json = @import("json.sig").Value;
const model = @import("model.sig");
const optimizer = @import("optimizer.sig");
const random = @import("random.sig");
const rows = @import("rows.sig");
const run_parts = @import("run_parts.sig");
const Answers = @import("answers.sig").Answers;
const Memory = @import("memory.sig").Memory;

const F = f32;
const Host = model.Model(F);

/// Which kind of drafter: `small`, a model of its own cut out of the large
/// one, or a head of ahead.sig. `auto` becomes one of the others.
pub const Kind = enum { auto, small, mtp, eagle3, dspark };

pub const Want = struct {
    kind: Kind = .auto,
    /// It learns from what the large model answers, not from what it would say
    /// in the answers of the rows.
    generated: bool = false,
    rows: usize = 2000,
    epochs: f64 = 1,
    /// 0: `usual_rate`.
    rate: f64 = 0,
    /// Words that are guessed at a time.
    ahead: usize = 3,
};
const usual_rate = 3e-4;
/// Answers written, and words drawn, at once.
const side = 32;
const some = 64;
/// Answers that the guesses are measured on.
const most_checks = 32;
/// So sharp that the likeliest word is drawn.
const sure = 1e6;

/// A model with half of these at least would not be small.
pub fn layersFor(all: usize) usize {
    return std.math.clamp(all / 8, 1, 4);
}
/// What the large model has to remember on the card.
pub fn room(kind: Kind, most: usize) @FieldType(card_model.Plan, "answers") {
    // The kind of model that has this head cannot write answers here.
    if (kind == .mtp) return .{ .rows = side, .longest = 1, .least = 1, .most = 1 };
    return .{ .rows = side, .longest = most, .least = most, .most = 8 * most };
}
/// Words of an answer that is written at most.
fn spoken(most: usize) usize {
    return @max(1, @min(256, most / 2));
}

/// How it goes when guesses are used for an answer.
pub const Taken = struct {
    guessed: u64 = 0,
    taken: u64 = 0,
    /// Of the large model, and the words that they gave.
    passes: u64 = 0,
    words: u64 = 0,

    /// `right`: whether the guess for each word of the answer is what the large
    /// model says, after the words that it said before. Up to the first wrong
    /// one the drafter has seen just these, so this is what really happens.
    pub fn add(t: *Taken, right: []const bool, ahead: usize) void {
        var at: usize = 0;
        while (at < right.len) {
            const most: usize = @min(ahead, right.len - at);
            var n: usize = 0;
            while (n < most and right[at + n]) n += 1;
            t.guessed += most;
            t.taken += n;
            t.passes += 1;
            // After the last good guess the large model gives a word itself.
            at += n + 1;
        }
        t.words += right.len;
    }
    /// The same when the guesses hang on how far the text went: `right` has
    /// for each word that is known last whether each of the `ahead` guesses
    /// behind it holds, `there` whether the word behind it counts.
    pub fn addAhead(t: *Taken, right: []const bool, there: []const bool, ahead: usize) void {
        var at: usize = 0;
        while (at < there.len) {
            if (!there[at]) {
                at += 1;
                continue;
            }
            var left: usize = 0;
            while (left <= ahead and at + left < there.len and there[at + left]) left += 1;
            const most: usize = @min(left, ahead);
            var n: usize = 0;
            while (n < most and right[at * ahead + n]) n += 1;
            t.guessed += most;
            t.taken += n;
            t.passes += 1;
            t.words += @min(n + 1, left);
            at += n + 1;
        }
    }
    pub fn share(t: *const Taken) f64 {
        return @as(f64, @floatFromInt(t.taken)) / @as(f64, @floatFromInt(@max(1, t.guessed)));
    }
    pub fn each(t: *const Taken) f64 {
        return @as(f64, @floatFromInt(t.words)) / @as(f64, @floatFromInt(@max(1, t.passes)));
    }
};

const Maker = struct {
    memory: *Memory,
    small: *Host,
    n: usize = 0,

    fn param(k: *Maker, comptime f: []const u8, args: anytype, height: usize, width: usize) !u32 {
        const text = try k.memory.take(u8, 100);
        const p = &k.small.params[k.n];
        p.* = .{ .name = std.fmt.bufPrint(text, f, args) catch unreachable, .rows = height, .cols = width, .w = try k.memory.take(F, height * width), .decay = height > 1 };
        k.n += 1;
        return @intCast(k.n - 1);
    }
    fn vector(k: *Maker, comptime f: []const u8, args: anytype, from: []const F) !u32 {
        const at = try k.param(f, args, 1, from.len);
        @memcpy(k.small.params[at].w, from);
        return at;
    }
};
/// `small` gets `count` layers of `big`, with their adapters in them; all but
/// the words' matrices learns. There is no room for gradients yet.
pub fn cut(small: *Host, memory: *Memory, big: *Host, count: usize) error{NotEnoughMemory}!void {
    const s = &big.shape;
    big.isa = .detect();
    small.* = .{ .shape = s.*, .pool = big.pool, .turns = big.turns, .stop = big.stop };
    small.shape.layers = count;
    small.table = still(big, &big.table);
    if (!s.tied) small.out = still(big, &big.out);
    small.params = try memory.take(model.Param(F), count * (2 * model.module_count + 4) + 1);
    var k: Maker = .{ .memory = memory, .small = small };
    small.last = .{ .param = try k.vector("model.norm.weight", .{}, gainOf(big, &big.last)) };
    small.layers = try memory.take(model.Layer(F), count);
    for (small.layers, 0..) |*to, i| {
        // The first and the last, and what lies evenly between them.
        const from = &big.layers[if (count == 1) 0 else i * (s.layers - 1) / (count - 1)];
        to.* = .{};
        for (&from.linear, &to.linear, std.enums.values(model.Module)) |*x, *o, m| {
            if (x.out == 0) continue;
            const part = switch (m) {
                .q_proj, .k_proj, .v_proj, .o_proj => "self_attn",
                else => "mlp",
            };
            const at = try k.param("model.layers.{d}.{s}.{t}.weight", .{ i, part, m }, x.out, x.in);
            wholeOf(big, x, small.params[at].w);
            o.* = .{ .out = x.out, .in = x.in, .weight = .{ .param = at } };
            const bias = if (x.bias_param != model.no_param) big.params[x.bias_param].w else x.bias;
            if (bias.len > 0) o.bias_param = try k.vector("model.layers.{d}.{s}.{t}.bias", .{ i, part, m }, bias);
        }
        to.first = .{ .param = try k.vector("model.layers.{d}.input_layernorm.weight", .{i}, gainOf(big, &from.first)) };
        to.second = .{ .param = try k.vector("model.layers.{d}.post_attention_layernorm.weight", .{i}, gainOf(big, &from.second)) };
        if (!s.qk_norm) continue;
        to.q = .{ .param = try k.vector("model.layers.{d}.self_attn.q_norm.weight", .{i}, gainOf(big, &from.q)) };
        to.k = .{ .param = try k.vector("model.layers.{d}.self_attn.k_norm.weight", .{i}, gainOf(big, &from.k)) };
    }
    small.params = small.params[0..k.n];
}
/// The matrix as the model uses it, with its adapter.
pub fn wholeOf(big: *Host, x: *const model.Linear(F), w: []F) void {
    big.merged(x, w);
    if (x.length != model.no_param) for (big.params[x.length].w, 0..) |length, row| {
        var sum: f64 = 0;
        const line = w[row * x.in ..][0..x.in];
        for (line) |v| sum += @as(f64, v) * v;
        const by: F = @floatCast(length / @max(@sqrt(sum), 1e-12));
        for (line) |*v| v.* *= by;
    };
}
pub fn gainOf(m: *const Host, x: *const model.Norm(F)) []const F {
    return if (x.param == model.no_param) x.gain else m.params[x.param].w;
}
pub fn still(m: *const Host, w: *const model.Weight(F)) model.Weight(F) {
    return switch (w.*) {
        .param => |p| .{ .plain = .of(m.params[p].w.ptr, m.shape.width) },
        else => w.*,
    };
}

/// For each token of the line that has a target: the word that the model
/// finds likeliest after it.
pub fn says(engine: anytype, line: *const model.Line, taps: ?*const model.Taps(F), vocabulary: usize, out: []i32) !void {
    if (taps) |t| try engine.passTaps(line, t) else try engine.pass(line);
    var picks: [side]u32 = undefined;
    var drawn: [side]u32 = undefined;
    const keys: [side]u64 = @splat(0);
    var n: usize = 0;
    for (0..line.tokens.len + 1) |i| {
        if (n == side or (i == line.tokens.len and n > 0)) {
            try engine.draw(picks[0..n], keys[0..n], sure, vocabulary, drawn[0..n]);
            for (picks[0..n], drawn[0..n]) |at, word| out[at] = @intCast(word);
            n = 0;
        }
        if (i == line.tokens.len or line.targets[i] < 0) continue;
        picks[n] = @intCast(i);
        n += 1;
    }
}
fn measure(engine: anytype, texts: *rows.Stream, at: *const rows.Room, vocabulary: usize, ahead: usize, out: []i32, right: []bool) !Taken {
    var t: Taken = .{};
    texts.given = 0;
    while (texts.next(at)) |line| {
        try says(engine, &line, null, vocabulary, out);
        for (line.segments) |g| {
            var n: usize = 0;
            for (line.targets[g.start..g.end], out[g.start..g.end]) |want, got| if (want >= 0) {
                right[n] = want == got;
                n += 1;
            };
            t.add(right[0..n], ahead);
        }
    }
    return t;
}

/// What the drafter learns from: rows, and for the words of each what the
/// large model says there; empty when the row itself is that. And the large
/// model's answers on which it is measured.
pub const Lessons = struct { learn: *rows.Rows, labels: [][]const i32, checks: *rows.Rows };

/// The question of a row: all before the first word that is learned; of plain
/// text the first quarter.
fn promptOf(memory: *Memory, row: []const u32, plain: bool) ![]const u32 {
    var n: usize = if (plain) row.len / 4 else 0;
    while (!plain and n < row.len and row[n] & rows.learned == 0) n += 1;
    const out = try memory.take(u32, std.math.clamp(n, 1, row.len));
    for (out, row[0..out.len]) |*o, t| o.* = t & ~rows.learned;
    return out;
}
pub fn progress(r: anytype, message: []const u8, done: usize, total: usize) void {
    r.say("{{\"type\":\"phase\",\"phase\":\"drafter\",\"message\":\"{s}\",\"done\":{d},\"total\":{d}}}", .{ message, done, total });
}
pub fn vocabularyOf(r: anytype) usize {
    return @min(r.words.sizes.len, r.loaded.model.shape.vocab);
}
/// The prompts of these rows, as far as there is room, with the answers of
/// the model.
fn answer(r: anytype, engine: anytype, a: *Answers, from: *const rows.Rows, list: []const u32, message: []const u8) !*rows.Rows {
    const memory = &r.memory;
    const out = &(try memory.take(rows.Rows, 1))[0];
    out.* = .{};
    const texts = try memory.take([]const u32, list.len);
    var n: usize = 0;
    var at: usize = 0;
    while (at < list.len) {
        var prompts: [some][]const u32 = undefined;
        var count: usize = 0;
        while (at < list.len and count < some) : (at += 1) {
            const p = try promptOf(memory, from.list[list[at]], r.s.form == .text);
            if (p.len + a.longest > r.most) continue;
            prompts[count] = p;
            count += 1;
        }
        if (count == 0) break;
        try a.write(engine, &.{ .prompts = prompts[0..count], .each = 1, .sharp = sure, .key = 0, .words = vocabularyOf(r), .ends = r.ends[0..r.ends_n] });
        for (prompts[0..count], 0..) |p, i| {
            const said = a.of(i);
            const text = try memory.take(u32, p.len + said.len);
            @memcpy(text[0..p.len], p);
            for (text[p.len..], said) |*o, t| o.* = t | rows.learned;
            texts[n] = text;
            n += 1;
        }
        progress(r, message, at, list.len);
    }
    out.list = texts[0..n];
    return out;
}
/// `labels`: what the large model says in the rows is asked for already here.
pub fn lessons(r: anytype, engine: anytype, labelled: bool) !Lessons {
    const want = &r.s.draft.?;
    const memory = &r.memory;
    const all = r.learn.list.len;
    const order = try memory.take(u32, all);
    for (order, 0..) |*o, i| o.* = @intCast(i);
    random.shuffle(u32, random.keyOf(r.s.seed, &.{0xd4af}), order);
    var a = try Answers.init(memory, some, spoken(r.most), side, r.most);
    // Rows held out show it best; without them some of the others are.
    const held = r.held.list.len > 0;
    const left: usize = if (held or all < 2) 0 else @min(most_checks, @max(1, all / 8));
    var first: [most_checks]u32 = undefined;
    for (&first, 0..) |*o, i| o.* = @intCast(i);
    const checked: []const u32 = if (held) first[0..@min(most_checks, r.held.list.len)] else if (left > 0) order[all - left ..] else order;
    const checks = try answer(r, engine, &a, if (held) &r.held else &r.learn, checked, "The model answers, to measure its drafter");
    if (checks.list.len == 0) return error.PromptsTooLong;
    const taught = order[0..@min(want.rows, all - left)];
    if (want.generated) {
        const learn = try answer(r, engine, &a, &r.learn, taught, "The model answers, for its drafter to learn");
        if (learn.list.len == 0) return error.PromptsTooLong;
        return .{ .learn = learn, .labels = &.{}, .checks = checks };
    }
    const learn = &(try memory.take(rows.Rows, 1))[0];
    learn.* = .{};
    const texts = try memory.take([]const u32, taught.len);
    for (texts, taught) |*o, i| o.* = r.learn.list[i];
    learn.list = texts;
    if (!labelled) return .{ .learn = learn, .labels = &.{}, .checks = checks };
    const labels = try memory.take([]const i32, taught.len);
    const at = try rows.Room.init(memory, r.most);
    var stream = try rows.Stream.init(memory, learn, null, r.most, taught.len);
    const out = try memory.take(i32, r.most);
    while (stream.next(&at)) |line| {
        try says(engine, &line, null, vocabularyOf(r), out);
        for (line.segments, at.rows[0..line.segments.len]) |g, row| {
            const keep = try memory.take(i32, g.end - g.start);
            @memcpy(keep, out[g.start..g.end]);
            labels[row] = keep;
        }
        progress(r, "The model says what it would say in the rows", @intCast(stream.given), taught.len);
    }
    return .{ .learn = learn, .labels = labels, .checks = checks };
}

/// The whole job, after the training of `r`, a Run of run.sig: from the large
/// model in its engine to the folder `drafter`. The card is then given back.
pub fn run(r: anytype) !void {
    const want = r.s.draft.?;
    if (want.kind != .small) return @import("ahead_run.sig").run(r);
    const big = &r.loaded.model;
    const memory = &r.memory;
    const count = layersFor(big.shape.layers);
    if (count == big.shape.layers) return error.ModelIsSmallAlready;
    progress(r, "The model answers, to measure its drafter", 0, 1);
    var given: Lessons = undefined;
    var place: usize = 0;
    var may: u64 = 0;
    if (r.on_card) {
        try r.cards.push(r.states);
        try r.cards.renew();
        const front = r.cards.row(0);
        front.setPlainly(true);
        given = try lessons(r, &front, true);
        r.gauge = null;
        // The drafter is small: one card does for it.
        place = r.card.place;
        may = r.card.budget;
        r.cards.close();
        r.card.close();
    } else {
        big.plainly = true;
        big.renew();
        try big.remember(memory, 2 * r.most);
        given = try lessons(r, big, true);
    }
    var small: Host = undefined;
    try cut(&small, memory, big, count);
    const states = try memory.take(optimizer.State, small.params.len);
    var numbers: usize = 0;
    for (states, small.params) |*x, *p| {
        x.* = try .init(.eight, memory, p.w.len);
        numbers += p.w.len;
    }
    if (r.on_card) {
        try r.card.openAt(.{ .index = place });
        const e = &r.engine;
        try e.init(memory, &small, .{ .most = r.most, .dropout = false, .states = .eight, .answers = .{ .rows = side, .longest = 1, .least = 1, .most = 1 } });
        var free = (try r.card.free()) -| run_parts.card_reserve;
        if (r.s.budget > 0) free = @min(free, r.s.budget);
        if (may > 0) free = @min(free, may);
        if (e.d.used > free) return error.CardFull;
        try e.keepMore(free);
        const device = try r.card.load(e.d.used);
        try e.fill(device, &.{});
        try e.push(states);
        r.gauge = @TypeOf(r.gauge.?).open(&r.card);
    } else {
        for (small.params) |*p| p.g = try memory.take(F, p.w.len);
        try small.prepare(memory, r.most, .on, true, false);
    }
    r.log("info", "The drafter has {d} of the model's {d} layers: {d} numbers learn from {d} rows, and it is measured on {d} answers", .{ count, big.shape.layers, numbers, given.learn.list.len, given.checks.list.len });

    const at = try rows.Room.init(memory, r.most);
    const out = try memory.take(i32, r.most);
    const right = try memory.take(bool, r.most);
    var checks = try rows.Stream.init(memory, given.checks, null, r.most, given.checks.list.len);
    const before = try if (r.on_card) measure(&r.engine, &checks, &at, vocabularyOf(r), want.ahead, out, right) else measure(&small, &checks, &at, vocabularyOf(r), want.ahead, out, right);
    const limit: u64 = @max(1, @as(u64, @intFromFloat(@ceil(want.epochs * @as(f64, @floatFromInt(given.learn.list.len)) - 1e-6))));
    var stream = try rows.Stream.init(memory, given.learn, r.s.seed, r.most, limit);
    const total = stream.count();
    const rate = if (want.rate > 0) want.rate else usual_rate;
    var step: u64 = 0;
    // Its mean loss in each part of the way.
    var curve: [8]f64 = @splat(0);
    var steps: [8]f64 = @splat(0);
    while (stream.next(&at)) |line| {
        if (r.look() != .go_on) return error.Stopped;
        step += 1;
        if (given.labels.len > 0) for (line.segments, at.rows[0..line.segments.len]) |g, row| {
            for (at.targets[g.start..g.end], given.labels[row]) |*o, word| if (o.* >= 0) {
                o.* = word;
            };
        };
        const loss = try oneStep(r, &small, states, &line, step, total, rate) orelse continue;
        if (!std.math.isFinite(loss)) return error.NoNumber;
        const part: usize = @intCast((step - 1) * curve.len / total);
        curve[part] += loss;
        steps[part] += 1;
        if (step % 10 != 0 and step != total) continue;
        progress(r, "The drafter learns", @intCast(step), @intCast(total));
        r.measured("Loss of the drafter", step, loss);
    }
    const after = try if (r.on_card) measure(&r.engine, &checks, &at, vocabularyOf(r), want.ahead, out, right) else measure(&small, &checks, &at, vocabularyOf(r), want.ahead, out, right);
    if (r.on_card) try r.engine.pullWeights();
    try save(r, &small);
    var text: [100]u8 = undefined;
    var w: std.Io.Writer = .fixed(&text);
    for (curve, steps) |x, n| if (n > 0) w.print(" {d:.2}", .{x / n}) catch break;
    r.log("info", "The drafter learned in {d} steps of up to {d} tokens; its loss on the way:{s}", .{ step, r.most, w.buffered() });
    r.say("{{\"type\":\"drafter\",\"path\":\"drafter\",\"kind\":\"small\",\"layers\":{d},\"ahead\":{d},\"before\":{d:.4},\"after\":{d:.4},\"words\":{d:.3}}}", .{ count, want.ahead, before.share(), after.share(), after.each() });
    r.log(if (after.each() < 1.2) "warning" else "info", "Of {d} words guessed at a time the model takes {d:.1} in 100; before the drafter learned it took {d:.1}. A pass of the model then gives {d:.2} words instead of 1{s}", .{ want.ahead, after.share() * 100, before.share() * 100, after.each(), if (after.each() < 1.2) ": it will hardly be faster. More rows or passes help" else "" });
}
/// Why there is no drafter.
pub fn why(e: anyerror) []const u8 {
    return switch (e) {
        error.ModelIsSmallAlready => "the model has only one layer itself",
        error.PromptsTooLong => "no question of the rows leaves room for an answer",
        error.NotEnoughMemory, error.CardFull => "there is not enough memory for it",
        error.NotEnoughSpace => "the disk has too little space",
        error.NothingCounts => "no row has a word that it could learn",
        error.HeadMissing => "this copy of the model lacks the matrices of its MTP head",
        error.NoNumber => "its loss was no number: try a lower learning rate",
        else => @errorName(e),
    };
}
/// The mean loss of the line; null when it teaches nothing.
fn oneStep(r: anytype, small: *Host, states: []optimizer.State, line: *const model.Line, step: u64, total: u64, rate: f64) !?f64 {
    var words: usize = 0;
    for (line.targets) |t| words += @intFromBool(t >= 0);
    if (words == 0) return null;
    if (r.on_card) try r.engine.forget() else for (small.params) |*p| @memset(p.g, 0);
    const lesson: model.Learn = .{ .scale = 1 };
    const loss = try if (r.on_card) r.engine.train(line, &lesson) else small.train(line, &lesson);
    var square: f64 = 0;
    if (r.on_card) square = try r.engine.square() else for (small.params) |*p| {
        square += optimizer.square(r.pool, p.g);
    }
    const one = 1 / @as(f64, @floatFromInt(words));
    const length = @sqrt(square) * one;
    if (!std.math.isFinite(length)) return std.math.nan(f64);
    const factor = one * if (length > 1) 1 / length else 1;
    for (small.params, states, 0..) |*p, *x, i| {
        const how: optimizer.How = .{ .step = step, .rate = rate * optimizer.rate(.linear, step, total, @min(100, total / 10)), .decay = if (p.decay) 0.01 else 0, .beta1 = 0.9, .beta2 = 0.999, .scale = factor, .seed = r.s.seed };
        if (r.on_card) try r.engine.update(i, &how) else x.update(r.pool, p.w, p.g, &how, i);
    }
    return loss * one;
}

/// The words' matrix as it lies there.
fn asStored(name: []const u8, w: *const model.Weight(F), height: usize, width: usize) !files.Tensor {
    const from = switch (w.*) {
        .plain => |x| x,
        else => return error.WeightsBroken,
    };
    const kind: files.Kind = switch (from.kind) {
        .real => .F32,
        .bf16 => .BF16,
        .f16 => .F16,
        .boxed => return error.WeightsBroken,
    };
    return .{ .name = name, .kind = kind, .shape = .{ height, width }, .bytes = from.ptr[0 .. height * width * kind.size()] };
}
fn save(r: anytype, small: *const Host) !void {
    const s = &small.shape;
    const list = try r.memory.take(files.Tensor, small.params.len + 2);
    list[0] = try asStored("model.embed_tokens.weight", &small.table, s.vocab, s.width);
    var n: usize = 1;
    if (!s.tied) {
        list[1] = try asStored("lm_head.weight", &small.out, s.vocab, s.width);
        n = 2;
    }
    var need: u64 = 32 << 20;
    for (small.params) |*p| {
        list[n] = .{ .name = p.name, .kind = .BF16, .shape = .{ p.rows, p.cols }, .numbers = p.w };
        if (p.rows == 1) {
            list[n].shape = .{ p.cols, 0 };
            list[n].dims = 1;
        }
        n += 1;
    }
    for (list[0..n]) |*t| need += t.size();
    var b: [4096]u8 = undefined;
    var real: [4096]u8 = undefined;
    var f: files.Folder = .{};
    try f.begin(try files.join(&real, r.folder, "drafter"), need);
    errdefer f.drop();
    try files.writeTensors(&f, "model.safetensors", list[0..n], try r.memory.take(u8, 4096 + n * 300));
    for ([_][]const u8{ "tokenizer.json", "tokenizer_config.json", "special_tokens_map.json", "chat_template.jinja", "generation_config.json" }) |name| {
        var map = files.Map.open(try files.join(&b, r.s.folder, name)) catch continue;
        defer map.close();
        try f.file(name, map.bytes);
    }
    var map = try files.Map.open(try files.join(&b, r.s.folder, "config.json"));
    defer map.close();
    var w: std.Io.Writer = .fixed(&r.text);
    withLayers(&w, map.bytes, s.layers) catch return error.ConfigBroken;
    try f.file("config.json", w.buffered());
    try f.finish();
}
/// `config.json` for a model with fewer layers.
fn withLayers(w: *std.Io.Writer, text: []const u8, layers: usize) std.Io.Writer.Error!void {
    try w.writeByte('{');
    var it = Json.parse(text).members();
    var first = true;
    while (it.next()) |x| {
        if (!first) try w.writeByte(',');
        first = false;
        try w.print("{s}:", .{x.key.raw});
        if (x.key.is("num_hidden_layers") or x.key.is("max_window_layers")) {
            try w.print("{d}", .{layers});
        } else if (x.key.is("layer_types") and x.value.isArray()) {
            // They are all of one kind: others are refused.
            try w.writeByte('[');
            var kinds = x.value.items();
            for (0..layers) |i| try w.print("{s}{s}", .{ if (i > 0) "," else "", (kinds.next() orelse break).raw });
            try w.writeByte(']');
        } else try w.writeAll(x.value.raw);
    }
    try w.writeByte('}');
}

test "guesses: taken up to the first wrong one" {
    const t = std.testing;
    var x: Taken = .{};
    const y = true;
    const n = false;
    // Three at a time: 2 taken and a word more, 0 and one, 3 and one, 1 at the end.
    x.add(&.{ y, y, n, n, y, y, y, y, y }, 3);
    try t.expectEqual(Taken{ .guessed = 3 + 3 + 3 + 1, .taken = 2 + 0 + 3 + 1, .passes = 4, .words = 9 }, x);
    x = .{};
    x.add(&.{ n, n }, 1);
    try t.expect(x.share() == 0 and x.each() == 1);
    // By the word known last: two and a word more, a wrong one, one at the end.
    x = .{};
    x.addAhead(&.{ n, n, y, y, n, n, n, n, n, n, y, n, n, n }, &.{ n, y, y, y, y, y, n }, 2);
    try t.expectEqual(Taken{ .guessed = 2 + 2 + 1, .taken = 2 + 0 + 1, .passes = 3, .words = 5 }, x);
}
test "the configuration of a model with fewer layers" {
    var b: [200]u8 = undefined;
    var w: std.Io.Writer = .fixed(&b);
    try withLayers(&w, "{ \"model_type\": \"qwen3\", \"num_hidden_layers\": 4,\n \"layer_types\": [\"full\", \"full\", \"full\", \"full\"], \"rope_scaling\": null}", 2);
    try std.testing.expectEqualStrings("{\"model_type\":\"qwen3\",\"num_hidden_layers\":2,\"layer_types\":[\"full\",\"full\"],\"rope_scaling\":null}", w.buffered());
}
const model_test = @import("model_test.sig");
test "a drafter: with all layers the same model, with one it learns to guess" {
    const S = struct {
        var b: model_test.Build(F) = undefined;
        var small: Host = undefined;
    };
    for ([_]bool{ false, true }) |dora| {
        S.b = .{};
        try S.b.pool.start(3);
        defer S.b.pool.stop();
        defer S.b.memory.close();
        const memory = &S.b.memory;
        var shape = model_test.base;
        shape.qk_norm = dora;
        try S.b.make(.{ .shape = shape, .full = false, .adapter = true, .dora = dora, .bias = !dora, .small = true });
        const big = &S.b.m;
        try cut(&S.small, memory, big, 3);
        for (S.small.params) |*p| p.g = try memory.take(F, p.w.len);
        try S.small.prepare(memory, 24, .on, true, false);
        try std.testing.expectApproxEqRel(try big.loss(&model_test.line), try S.small.loss(&model_test.line), 1e-4);

        try cut(&S.small, memory, big, 1);
        const states = try memory.take(optimizer.State, S.small.params.len);
        for (S.small.params, states) |*p, *x| {
            p.g = try memory.take(F, p.w.len);
            x.* = try .init(.full, memory, p.w.len);
        }
        try S.small.prepare(memory, 24, .on, true, false);
        const n = model_test.tokens.len;
        var words: [n]i32 = @splat(-1);
        try says(big, &model_test.line, null, shape.vocab, &words);
        const line: model.Line = .{ .tokens = &model_test.tokens, .segments = model_test.line.segments, .targets = &words };
        var hits: [2]usize = .{ 0, 0 };
        for (&hits, 0..) |*hit, round| {
            if (round == 1) for (1..121) |step| {
                for (S.small.params) |*p| @memset(p.g, 0);
                _ = try S.small.train(&line, &.{ .scale = 0.1 });
                for (S.small.params, states, 0..) |*p, *x, i| x.update(&S.b.pool, p.w, p.g, &.{ .step = step, .rate = 3e-3, .decay = 0, .beta1 = 0.9, .beta2 = 0.999 }, i);
            };
            var guess: [n]i32 = @splat(-1);
            try says(&S.small, &line, null, shape.vocab, &guess);
            for (words, guess) |x, y| hit.* += @intFromBool(x >= 0 and x == y);
        }
        var all: usize = 0;
        for (words) |x| all += @intFromBool(x >= 0);
        if (hits[1] <= hits[0] or hits[1] < all - 1) {
            std.debug.print("of {d} words it guessed {d} before and {d} after\n", .{ all, hits[0], hits[1] });
            return error.NothingLearned;
        }
    }
}
