//! What a run on texts (run.sig) and one on pictures (picture_run.sig) have in
//! common: speaking with the studio, checkpoints, the end.
//!
//! `Parts(Run)` are functions of a Run, which has the fields that they name
//! and `paramList`, `layerCount` and `result` of its own.
const std = @import("std");
const card = @import("card.sig");
const card_parts = @import("card_parts.sig");
const checkpoint = @import("checkpoint.sig");
const files = @import("files.sig");
const Json = @import("json.sig").Value;
const load = @import("load.sig");
const rows = @import("rows.sig");

/// The way to the studio and back.
pub const Studio = struct {
    context: *anyopaque,
    say: *const fn (*anyopaque, line: []const u8) void,
    /// What the studio wants now.
    ask: *const fn (*anyopaque) Wish,
    /// Milliseconds of a clock that never goes back.
    now: *const fn (*anyopaque) u64,
    /// What the judge gave the answer that was sent under this number, once
    /// it is known: 0 to 1, or not a number when it had no opinion.
    judged: *const fn (*anyopaque, id: u64) ?f64,
    /// Waits a few milliseconds.
    rest: *const fn (*anyopaque) void,
};
pub const Wish = enum { go_on, stop, stop_and_save };
pub const Error = error{ Stopped, Refused, CameApart, NoNumber } || card.Error || load.Error || rows.Error || checkpoint.Error;

/// A step that began before the wish to stop may still end within this.
const patience_ms = 8000;

pub const Where = enum { best, card, processor };
/// Graphics memory that stays free for the screen.
pub const card_reserve = 256 << 20;

pub fn Parts(comptime Run: type) type {
    return struct {
        pub fn say(r: *Run, comptime f: []const u8, args: anytype) void {
            r.studio.say(r.studio.context, std.fmt.bufPrint(&r.text, f, args) catch return);
        }
        pub fn phase(r: *Run, name: []const u8, message: []const u8) void {
            say(r, "{{\"type\":\"phase\",\"phase\":\"{s}\",\"message\":\"{s}\"}}", .{ name, message });
        }
        pub fn log(r: *Run, level: []const u8, comptime f: []const u8, args: anytype) void {
            var b: [1000]u8 = undefined;
            say(r, "{{\"type\":\"log\",\"level\":\"{s}\",\"text\":\"{f}\"}}", .{ level, Escaped{ .text = std.fmt.bufPrint(&b, f, args) catch return } });
        }
        pub fn bye(r: *Run) void {
            settle(r) catch |e| log(r, "warning", "The checkpoint of step {d} could not be written ({s})", .{ r.saver.head.step, @errorName(e) });
            say(r, "{{\"type\":\"done\",\"stopped\":true}}", .{});
        }
        pub fn look(r: *Run) Wish {
            if (r.gauge) |*g| {
                const now = r.studio.now(r.studio.context);
                if (now -% r.gauge_at >= 1000) {
                    if (awayOf(r) > 0) sayLayers(r, @floatFromInt(@max(1, now -| r.gauge_at)));
                    r.gauge_at = now;
                    sayCard(r, 0, g.read());
                    if (comptime several) for (r.cards.others[0..r.cards.count -| 1], 1..) |*o, i| if (o.gauge) |*own| sayCard(r, i, own.read());
                }
            }
            if (r.wish != .stop) {
                const w = r.studio.ask(r.studio.context);
                if (w != .go_on and r.wish == .go_on) r.wish_at = r.studio.now(r.studio.context);
                if (w != .go_on) r.wish = w;
            }
            return r.wish;
        }
        /// A run on texts can be on several cards.
        const several = @hasField(Run, "cards");
        fn awayOf(r: *const Run) usize {
            return if (comptime several) r.cards.away() else r.engine.plan.away;
        }
        fn trouble(r: *Run) []const u8 {
            return if (comptime several) r.cards.trouble() else r.card.trouble();
        }
        fn sayCard(r: *Run, index: usize, x: card.Gauge.Now) void {
            say(r, "{{\"type\":\"gpu\",\"index\":{d}{f}{f}{f}{f}{f}}}", .{
                index,
                Member{ .name = "use", .x = x.use },
                Member{ .name = "memory", .x = x.memory },
                Member{ .name = "total", .x = x.total },
                Member{ .name = "celsius", .x = x.celsius },
                Member{ .name = "watts", .x = null, .real = x.watts },
            });
        }
        /// About the layers in RAM, over the last `ms`.
        pub fn sayLayers(r: *Run, ms: f64) void {
            r.card.addTimes();
            const a = &r.card.aside;
            const e = &r.engine;
            const copying = @min(100, (a.copying - r.copying) * 100 / ms);
            const waiting = @min(100, (a.waiting - r.waiting) * 100 / ms);
            r.copying = a.copying;
            r.waiting = a.waiting;
            const all = r.layerCount();
            say(r, "{{\"type\":\"layers\",\"on_card\":{d},\"in_ram\":{d},\"copying\":{d:.0},\"running\":{d:.0},\"waiting\":{d:.0},\"pinned\":{d},\"ahead\":{d}}}", .{ all - awayOf(r), awayOf(r), copying, 100 - waiting, waiting, r.card.pinned_bytes, e.ahead });
            // The card had to wait: one more is fetched ahead.
            if (r.s.prefetch == 0 and waiting > 5 and e.ahead + 1 < e.slot_count) e.ahead += 1;
        }
        /// The model asks this between layers.
        pub fn enough(raw: *anyopaque) bool {
            const r: *Run = @ptrCast(@alignCast(raw));
            return switch (look(r)) {
                .go_on => false,
                .stop => true,
                .stop_and_save => r.studio.now(r.studio.context) -| r.wish_at > patience_ms,
            };
        }
        pub fn path(r: *const Run, b: *[4096]u8, name: []const u8) Error![]const u8 {
            return files.join(b, r.folder, name);
        }
        pub fn refuse(r: *Run, why: []const u8) Error {
            r.why = why;
            return error.Refused;
        }
        pub fn whole(v: Json, name: []const u8, usual: u64) u64 {
            const x = v.get(name).int() orelse return usual;
            return if (x < 0) usual else @intCast(x);
        }
        pub fn number(v: Json, name: []const u8, usual: f64) f64 {
            return v.get(name).float() orelse usual;
        }
        pub fn stay(r: *Run, comptime f: []const u8, args: anytype) error{Refused}![]const u8 {
            const why = std.fmt.bufPrint(&r.reason, f, args) catch "the card cannot be used";
            if (r.where != .card) return why;
            r.why = std.fmt.bufPrint(&r.said, "The run was told to use the graphics card, and it cannot: {s}", .{why}) catch why;
            return error.Refused;
        }
        /// The card stopped working: says what it said.
        pub fn blame(r: *Run, e: card_parts.Error) Error {
            if (e == error.NotANumber) {
                r.why = load.Loaded.not_numbers;
                return error.WeightsBroken;
            }
            if (e == error.NotEnoughMemory) return error.NotEnoughMemory;
            if (e == error.Stopped) return error.Stopped;
            if (r.why.len == 0) r.why = trouble(r);
            return if (e == error.CardFull) error.CardFull else error.CardFailed;
        }
        /// Everything a checkpoint holds, in its order.
        pub fn gather(r: *Run) Error!void {
            const params = r.paramList();
            const all = try r.memory.take([]u8, params.len * 8);
            var n: usize = 0;
            for (params, r.states) |*p, *x| {
                for ([_][]u8{ std.mem.sliceAsBytes(p.w), std.mem.sliceAsBytes(x.m), std.mem.sliceAsBytes(x.v), std.mem.sliceAsBytes(x.m8), x.v8, std.mem.sliceAsBytes(x.m_scale), std.mem.sliceAsBytes(x.v_scale) }) |piece| {
                    all[n] = piece;
                    n += 1;
                }
            }
            for (r.best) |x| {
                all[n] = std.mem.sliceAsBytes(x);
                n += 1;
            }
            r.pieces = all[0..n];
        }
        /// `aside`: it is written while the training goes on.
        pub fn save(r: *Run, aside: bool) Error!void {
            try settle(r);
            if (!aside) phase(r, "saving", "Writing a checkpoint");
            if (r.on_card) (if (comptime several) r.cards.pull(r.states) else r.engine.pull(r.states)) catch |e| return blame(r, e);
            var b: [4096]u8 = undefined;
            const all = try path(r, &b, "checkpoints");
            if (!files.exists(all) and !files.makeFolder(all)) return error.FolderProblem;
            var name: [40]u8 = undefined;
            var c: [4096]u8 = undefined;
            const real = try path(r, &c, std.fmt.bufPrint(&name, "checkpoints/{d}", .{r.head.step}) catch unreachable);
            const parts = try constPieces(r);
            if (aside) {
                if (r.saver.start(real, r.head, r.last_loss, parts, r.memory.limit -| r.memory.used)) return;
                log(r, "info", "There is no RAM for a copy of the checkpoint: the training waits while it is written", .{});
            }
            try wrote(r, r.head.step, r.last_loss, try checkpoint.write(real, r.head, parts));
        }
        /// Waits for a checkpoint that is still being written.
        pub fn settle(r: *Run) Error!void {
            if (!r.saver.busy) return;
            const bytes = try r.saver.finish();
            try wrote(r, r.saver.head.step, r.saver.loss, bytes);
        }
        /// A checkpoint is whole: says so, and older ones go.
        pub fn wrote(r: *Run, step: u64, loss: f64, bytes: u64) Error!void {
            say(r, "{{\"type\":\"checkpoint\",\"step\":{d},\"path\":\"checkpoints/{d}\",\"loss\":{f},\"bytes\":{d}}}", .{ step, step, Number{ .x = loss }, bytes });
            if (r.s.keep == 0) return;
            var b: [4096]u8 = undefined;
            var c: [4096]u8 = undefined;
            var name: [40]u8 = undefined;
            var list: [1024]u64 = undefined;
            const steps = files.steps(try path(r, &b, "checkpoints"), &list);
            if (steps.len > r.s.keep) for (steps[0 .. steps.len - r.s.keep]) |old| {
                if (old == step) continue;
                files.removeFolder(try path(r, &c, std.fmt.bufPrint(&name, "checkpoints/{d}", .{old}) catch unreachable)) catch {
                    log(r, "warning", "The checkpoint of step {d} could not be deleted", .{old});
                    continue;
                };
                say(r, "{{\"type\":\"checkpoint_removed\",\"step\":{d}}}", .{old});
            };
        }
        pub fn constPieces(r: *Run) Error![]const []const u8 {
            // []u8 and []const u8 lie in memory alike.
            return @as([*]const []const u8, @ptrCast(r.pieces.ptr))[0..r.pieces.len];
        }
        pub fn finish(r: *Run, saved: ?u64) Error!void {
            if (r.head.step == 0) return bye(r);
            try settle(r);
            if (saved != r.head.step) try save(r, false);
            if (r.best.len > 0 and r.head.best < std.math.inf(f64)) for (r.best, r.paramList()) |x, *p| @memcpy(p.w, x);
            phase(r, "saving", "Writing the result");
            try r.result();
            say(r, "{{\"type\":\"done\",\"stopped\":{},\"result\":\"result\"}}", .{r.wish != .go_on});
        }
    };
}

/// Waits for what the judge says about an answer. Silent: nothing came for so
/// long; what came before starts the time anew. No number is an answer, too.
pub fn hear(studio: *const Studio, id: u64, most_ms: u64, raw: *anyopaque, enough: *const fn (*anyopaque) bool) error{ Stopped, Silent }!f64 {
    const began = studio.now(studio.context);
    while (true) {
        if (studio.judged(studio.context, id)) |score| return score;
        if (enough(raw)) return error.Stopped;
        if (studio.now(studio.context) -| began > most_ms) return error.Silent;
        studio.rest(studio.context);
    }
}

test "a judge that answers, has no opinion, is silent, and a run that is stopped" {
    const t = std.testing;
    const S = struct {
        var clock: u64 = 0;
        var stop_at: u64 = std.math.maxInt(u64);
        fn say(_: *anyopaque, _: []const u8) void {}
        fn ask(_: *anyopaque) Wish {
            return .go_on;
        }
        fn now(_: *anyopaque) u64 {
            return clock;
        }
        fn judged(_: *anyopaque, id: u64) ?f64 {
            return if (clock < 400) null else if (id == 1) 0.25 else if (id == 2) std.math.nan(f64) else null;
        }
        fn rest(_: *anyopaque) void {
            clock += 100;
        }
        fn enough(_: *anyopaque) bool {
            return clock >= stop_at;
        }
    };
    const studio: Studio = .{ .context = &S.clock, .say = S.say, .ask = S.ask, .now = S.now, .judged = S.judged, .rest = S.rest };
    try t.expectEqual(0.25, try hear(&studio, 1, 1000, &S.clock, S.enough));
    try t.expect(S.clock == 400 and std.math.isNan(try hear(&studio, 2, 1000, &S.clock, S.enough)));
    try t.expectError(error.Silent, hear(&studio, 3, 1000, &S.clock, S.enough));
    try t.expectEqual(1500, S.clock);
    S.stop_at = 1700;
    try t.expectError(error.Stopped, hear(&studio, 3, 1000, &S.clock, S.enough));
}

/// The card for a run that takes only one: the first of those that were
/// chosen, or the first there is. Null: nobody knows its name.
pub fn firstCard(training: Json) ?card.Card.Which {
    var it = training.get("cards").items();
    const x = it.next() orelse return .{ .index = 0 };
    return card.Card.Which.read(if (x.isString()) x.word() else x.raw);
}

/// The start of a text, up to a whole letter.
pub fn clip(text: []const u8, most: usize) []const u8 {
    if (text.len <= most) return text;
    var n = most;
    while (n > 0 and text[n] & 0xc0 == 0x80) n -= 1;
    return text[0..n];
}
/// A text inside the quotes of JSON.
pub const Escaped = struct {
    text: []const u8,
    pub fn format(e: Escaped, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (e.text) |c| switch (c) {
            '"', '\\' => try w.print("\\{c}", .{c}),
            0...31 => try w.print("\\u{x:0>4}", .{c}),
            else => try w.writeByte(c),
        };
    }
};
/// A member that is left out when it is not known.
const Member = struct {
    name: []const u8,
    x: ?u64,
    real: ?f64 = null,
    pub fn format(m: Member, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (m.x) |x| try w.print(",\"{s}\":{d}", .{ m.name, x });
        if (m.real) |x| try w.print(",\"{s}\":{d:.1}", .{ m.name, x });
    }
};
/// A number, or null when it is none.
pub const Number = struct {
    x: f64,
    pub fn format(n: Number, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (std.math.isFinite(n.x)) try w.print("{e:.6}", .{n.x}) else try w.writeAll("null");
    }
};
/// The last line of a run that failed. `why`: what the run itself says.
pub fn complaint(b: *[4096]u8, e: Error, why: []const u8, instead: ?[]const u8) []const u8 {
    const own = e == error.Refused and why.len > 0;
    const text = if (own) why else instead orelse explain(e);
    const more = if (own) "" else if (why.len > 0) why else if (e == files.trouble_error) files.trouble else "";
    return std.fmt.bufPrint(b, "{{\"type\":\"error\",\"message\":\"{f}{s}{f}\"}}", .{ Escaped{ .text = clip(text, 700) }, if (more.len > 0) ": " else "", Escaped{ .text = clip(more, 500) } }) catch "{\"type\":\"error\",\"message\":\"This run cannot be done\"}";
}
/// What to tell people.
pub fn explain(e: Error) []const u8 {
    return switch (e) {
        error.NotEnoughMemory => "There is not enough memory for this run. Choose a shorter context, a lower rank, QLoRA, or a smaller model.",
        error.NotEnoughSpace => "The disk has too little space for the checkpoint or the result.",
        error.ModelUnsupported => "This model cannot be trained yet",
        error.ConfigBroken, error.WeightsBroken => "The model's files are damaged or not complete",
        error.WeightMissing, error.WeightShape => "The model's files do not fit together",
        error.TooManyWeights => "The model has more parts than this program can hold",
        error.OtherBase => "This base model does not fit the adapter. Choose the model with which the adapter was trained",
        error.NothingToTrain => "Choose at least one layer to train.",
        error.TokenizerBroken, error.TokenizerUnsupported => "The model's tokenizer cannot be used",
        error.TemplateBroken, error.TemplateUnsupported, error.TemplateTooLong, error.TemplateRefused => "The model's chat template cannot be used",
        error.NoTemplate => "This model has no chat template. Choose a chat model, or rows with plain text.",
        error.NoRows => "None of the rows holds anything to learn. Check which columns are used, and that there are answers.",
        error.NotACheckpoint, error.Damaged => "The checkpoint is damaged. Go on from an older one.",
        error.OtherRun => "The checkpoint belongs to other settings or other rows.",
        error.CameApart => "The loss rose far above where it was: the run came apart. Try a lower learning rate.",
        error.NoNumber => "Several steps in a row gave numbers that are none. Try a lower learning rate.",
        error.FileMissing => "A file of the model or the run is missing.",
        error.Refused => "This run cannot be done",
        error.CardFull => "The graphics card has too little free memory. Close other programs that use it, or choose a shorter context or QLoRA.",
        error.CardFailed => "The graphics card could not go on. Go on from the last checkpoint, or restart the computer first",
        else => "A file could not be read or written",
    };
}
