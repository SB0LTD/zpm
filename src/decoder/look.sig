//! What happens inside a model while it reads: how long each step of each
//! layer takes and, for the tokens of answers, where in the text a layer
//! looks back at, which experts it asks, and how strong what it hands on is.
//!
//! All of it is measured beside the work: nothing that the model computes is
//! changed by it, and a pass that nobody looks at does nothing of it. The
//! rooms are taken when somebody looks for the first time.
const std = @import("std");
const matrix = @import("train").matrix.Matrix(f32);
const page_region = @import("page_region");
const Pool = @import("task_pool").Pool;
const model = @import("model.sig");
const rows = @import("rows.sig");
pub const form = @import("look_form.sig");
const decoder = @import("decoder.sig");

pub const most_layers: usize = 127;
/// The steps that the time of a layer is divided into, and what belongs to
/// none of them: the ways between them, the watching itself, and what is the
/// other's work (the processor's while the card waits).
pub const Op = enum { look_back, work, pick, experts, word, other, watching, away };
pub const op_count: usize = @backingInt(Op.other);

/// Four bytes each, for one row of a layer, in this order.
const Piece = enum { squares, backs, chosen, shares, alone, votes };
/// Where they lie: for a layer all rows of a piece, then the next piece.
pub const Form = struct {
    width: usize,
    /// Numbers of a cell; how many cells there are.
    each: usize,
    cells: usize,
    chosen: usize,
    experts: usize,

    pub fn of(m: *const model.Model) Form {
        const each = std.mem.alignForward(usize, std.math.divCeil(usize, m.width, form.cells) catch unreachable, 4);
        return .{ .width = m.width, .each = each, .cells = std.math.divCeil(usize, m.width, each) catch unreachable, .chosen = m.experts_used, .experts = m.experts };
    }
    pub fn size(f: *const Form, piece: Piece) usize {
        return switch (piece) {
            .squares => form.cells,
            .backs => form.parts * form.back_words,
            .chosen, .shares => f.chosen,
            .alone => @intFromBool(f.experts > 0),
            .votes => f.experts,
        };
    }
    /// Of a layer in which `n` rows are reported, in words of four bytes.
    pub fn at(f: *const Form, piece: Piece, n: usize) usize {
        var sum: usize = 0;
        for (std.enums.values(Piece)) |p| {
            if (p == piece) return sum * n;
            sum += f.size(p);
        }
        unreachable;
    }
    pub fn layer(f: *const Form, n: usize) usize {
        return f.at(.votes, n) + n * f.experts;
    }
};

/// Keep it static.
pub const Look = struct {
    m: *const model.Model = undefined,
    form: Form = undefined,
    region: page_region.Region = .{},
    /// Layer by layer; and for each row a number for every place of the text,
    /// when the processor has layers.
    data: []align(4) u8 = &.{},
    places: []f32 = &.{},
    context: usize = 0,
    clock: *const fn () u64 = undefined,

    /// Of this pass: its rows, those whose reports are wanted, and whether
    /// anything but the times is.
    n: usize = 0,
    wanted: [64]bool = @splat(false),
    whole: bool = false,
    /// What was found out in each layer.
    known: [most_layers]Known = @splat(.{}),
    ns: [most_layers + 1][op_count]u64 = @splat(@splat(0)),
    card_ns: u64 = 0,
    processor_ns: u64 = 0,
    other_ns: u64 = 0,
    watching_ns: u64 = 0,
    mark: struct { layer: usize = 0, op: Op = .away, at: u64 = 0 } = .{},

    pub const Known = struct { squares: bool = false, backs: bool = false, experts: bool = false };

    /// False: there is no memory for it.
    pub fn open(l: *Look, d: *const decoder.Decoder, clock: *const fn () u64) bool {
        if (l.region.bytes.len > 0) return true;
        const m = d.m;
        if (m.layers.len > most_layers) return false;
        l.* = .{ .m = m, .form = .of(m), .clock = clock, .context = d.plan.context };
        const lines = decoder.Decoder.linesOf(d.plan);
        const data = 4 * m.layers.len * l.form.layer(lines);
        const places = if (d.own > 0) lines * d.plan.context else 0;
        l.region = page_region.reserve(data + 4 * places) catch return false;
        l.data = @alignCast(l.region.bytes[0..data]);
        l.places = @alignCast(std.mem.bytesAsSlice(f32, l.region.bytes[data..][0 .. 4 * places]));
        return true;
    }
    pub fn close(l: *Look) void {
        l.region.close();
    }
    /// Before a pass. `wanted`: a value for each row; empty for a prompt, of
    /// which only the times are told.
    pub fn begin(l: *Look, wanted: []const bool) void {
        l.n = wanted.len;
        l.whole = wanted.len > 0;
        @memcpy(l.wanted[0..wanted.len], wanted);
        l.known = @splat(.{});
        l.ns = @splat(@splat(0));
        l.card_ns = 0;
        l.processor_ns = 0;
        l.other_ns = 0;
        l.watching_ns = 0;
        l.mark = .{};
    }
    /// All words of a layer.
    pub fn of(l: *Look, layer: usize) []align(4) u8 {
        const bytes = 4 * l.form.layer(l.n);
        return @alignCast(l.data[layer * bytes ..][0..bytes]);
    }
    fn piece(l: *Look, comptime T: type, layer: usize, which: Piece, row: usize) []T {
        const each = l.form.size(which);
        const all: []T = @alignCast(std.mem.bytesAsSlice(T, l.of(layer)));
        return all[l.form.at(which, l.n) + row * each ..][0..each];
    }

    /// The processor begins with this; what it did until now is over.
    pub fn at(l: *Look, layer: usize, op: Op) void {
        const now = l.clock();
        l.add(l.mark.layer, l.mark.op, now -| l.mark.at, false);
        l.mark = .{ .layer = layer, .op = op, .at = now };
    }
    pub fn add(l: *Look, layer: usize, op: Op, ns: u64, card: bool) void {
        switch (op) {
            .away => return,
            .watching => l.watching_ns += ns,
            else => {
                if (op == .other) l.other_ns += ns else l.ns[layer][@backingInt(op)] += ns;
                if (card) l.card_ns += ns else l.processor_ns += ns;
            },
        }
    }

    // ── What the processor finds in its layers ──────────────────────────

    /// `x`: rows as a layer hands them on.
    pub fn strengths(l: *Look, layer: usize, x: []const f32) void {
        const f = &l.form;
        for (0..l.n) |row| {
            const line = x[row * f.width ..][0..f.width];
            for (l.piece(f32, layer, .squares, row)[0..f.cells], 0..) |*to, c| {
                var sum: f32 = 0;
                for (line[c * f.each .. @min(f.width, (c + 1) * f.each)]) |v| sum += v * v;
                to.* = sum;
            }
        }
        l.known[layer].squares = true;
    }
    /// What the router gave a row, before the best are taken out.
    pub fn votes(l: *Look, layer: usize, row: usize, all: []const f32) void {
        @memcpy(l.piece(f32, layer, .votes, row), all);
    }
    pub fn choice(l: *Look, layer: usize, row: usize, rank: usize, expert: usize) void {
        l.piece(u32, layer, .chosen, row)[rank] = @intCast(expert);
    }
    /// `all`: the share of every expert.
    pub fn split(l: *Look, layer: usize, row: usize, all: []const f32) void {
        for (l.piece(u32, layer, .chosen, row), l.piece(f32, layer, .shares, row)) |e, *to| to.* = all[e];
        l.known[layer].experts = true;
    }
    pub fn alone(l: *Look, layer: usize, row: usize, share: f32) void {
        l.piece(f32, layer, .alone, row)[0] = share;
    }
    /// The shares of a processor's layer are gone when it has attended: they
    /// are worked out again, a row for each part of the pool's work.
    pub const Backs = struct {
        l: *Look,
        d: *decoder.Decoder,
        layer: usize,
        rows: []const decoder.Row,

        pub fn run(b: *const Backs, i: usize) void {
            if (b.l.wanted[i]) b.d.sharesOf(b.layer, b.rows[i], i, b.l.places[i * b.l.context ..][0 .. b.rows[i].place + 1]);
            if (b.l.wanted[i]) b.l.backs(b.layer, i, b.l.places[i * b.l.context ..][0 .. b.rows[i].place + 1]);
        }
    };
    /// As `gather` in card_look.sig. `shares`: of each place.
    fn backs(l: *Look, layer: usize, row: usize, shares: []const f32) void {
        const out = l.piece(f32, layer, .backs, row);
        const count = form.partsOf(@intCast(shares.len));
        for (0..count) |p| {
            const range = form.wordsOf(@intCast(p), @intCast(shares.len), count);
            const to = out[p * form.back_words ..][0..form.back_words];
            @memset(to, -1);
            to[0] = 0;
            for (range[0]..range[1]) |place| {
                to[0] += shares[place];
                var k: usize = form.tops;
                while (k > 0 and shares[place] > to[2 * k]) : (k -= 1) if (k < form.tops) {
                    to[2 * k + 1 ..][0..2].* = to[2 * k - 1 ..][0..2].*;
                };
                if (k < form.tops) to[2 * k + 1 ..][0..2].* = .{ @floatFromInt(place), shares[place] };
            }
        }
    }

    // ── What was found ──────────────────────────────────────────────────

    pub const Back = struct { at: u32 = 0, share: f32 = 0 };
    /// The root of the mean of the squares of what a layer hands on.
    pub fn strength(l: *Look, layer: usize, row: usize) f32 {
        var sum: f64 = 0;
        for (l.piece(f32, layer, .squares, row)[0..l.form.cells]) |x| sum += x;
        return @floatCast(@sqrt(sum / @as(f64, @floatFromInt(l.form.width))));
    }
    /// The same of a few numbers side by side.
    pub fn values(l: *Look, layer: usize, row: usize, to: *[form.cells]f32) []const f32 {
        const f = &l.form;
        for (l.piece(f32, layer, .squares, row)[0..f.cells], to[0..f.cells], 0..) |x, *v, c| v.* = @sqrt(x / @as(f32, @floatFromInt(@min(f.each, f.width - c * f.each))));
        return to[0..f.cells];
    }
    /// The share of each part of the text up to `place`, and the places with
    /// the largest, the largest first.
    pub fn lookedAt(l: *Look, layer: usize, row: usize, place: usize, spread: *[form.parts]f32, best: *[form.tops]Back) void {
        const all = l.piece(f32, layer, .backs, row);
        spread.* = @splat(0);
        best.* = @splat(.{});
        for (0..form.partsOf(@intCast(place + 1))) |p| {
            const from = all[p * form.back_words ..][0..form.back_words];
            spread[p] = from[0];
            for (0..form.tops) |n| {
                const share = from[2 + 2 * n];
                if (share <= best[form.tops - 1].share) break;
                var k: usize = form.tops - 1;
                while (k > 0 and share > best[k - 1].share) : (k -= 1) best[k] = best[k - 1];
                best[k] = .{ .at = @intFromFloat(from[1 + 2 * n]), .share = share };
            }
        }
    }
    pub fn chosenOf(l: *Look, layer: usize, row: usize) []const u32 {
        return l.piece(u32, layer, .chosen, row);
    }
    pub fn sharesOf(l: *Look, layer: usize, row: usize) []const f32 {
        return l.piece(f32, layer, .shares, row);
    }
    pub fn aloneOf(l: *Look, layer: usize, row: usize) f32 {
        return l.piece(f32, layer, .alone, row)[0];
    }
    pub fn votesOf(l: *Look, layer: usize, row: usize) []const f32 {
        return l.piece(f32, layer, .votes, row);
    }
};

test "the places that a layer looks at most, from all parts of the text" {
    const t = std.testing;
    const S = struct {
        var data: [4 * (form.cells + form.parts * form.back_words)]u8 align(4) = undefined;
        var shares: [100]f32 = @splat(0.001);
    };
    var l: Look = .{ .n = 1, .data = &S.data, .form = .{ .width = 10, .each = 4, .cells = 3, .chosen = 0, .experts = 0 } };
    S.shares[0] = 0.4;
    S.shares[1] = 0.1;
    S.shares[50] = 0.2;
    S.shares[51] = 0.2;
    S.shares[99] = 0.05;
    l.backs(0, 0, &S.shares);
    var spread: [form.parts]f32 = undefined;
    var best: [form.tops]Look.Back = undefined;
    l.lookedAt(0, 0, 99, &spread, &best);
    for ([_]u32{ 0, 50, 51, 1, 99 }, best[0..5]) |place, x| try t.expectEqual(place, x.at);
    try t.expectEqual(0.4, best[0].share);
    var sum: f32 = 0;
    var all: f32 = 0;
    for (spread) |x| sum += x;
    for (S.shares) |x| all += x;
    try t.expectApproxEqAbs(all, sum, 1e-5);
    // Fewer words than parts: one each, and no place twice.
    l.backs(0, 0, S.shares[0..3]);
    l.lookedAt(0, 0, 2, &spread, &best);
    try t.expectEqual(0.1, spread[1]);
    try t.expect(best[2].at == 2 and best[3].share == 0 and spread[3] == 0);

    l.strengths(0, &.{ 3, 4, 0, 0, 0, 0, 0, 0, 0, 5 });
    try t.expectApproxEqAbs(@sqrt(5.0), l.strength(0, 0), 1e-6);
    var few: [form.cells]f32 = undefined;
    const got = l.values(0, 0, &few);
    try t.expectEqual(3, got.len);
    try t.expectEqual(2.5, got[0]);
    try t.expectApproxEqAbs(@sqrt(12.5), got[2], 1e-6);
}
