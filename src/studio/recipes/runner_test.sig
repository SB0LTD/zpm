//! The runner with a made-up model: order, checks, tries, limits, stopping
//! and going on.
const std = @import("std");
const services = @import("studio_services");
const worker = @import("worker_thread");
const rows = @import("rows.sig");
const recipe = @import("recipe.sig");
const validate = @import("validate.sig");
const runner = @import("runner.sig");
const sys = services.sys;
const testing = std.testing;

const S = struct {
    var from_mem: recipe.Storage(24, 1 << 16, 0) = undefined;
    var from: recipe.Recipe = undefined;
    var mem: runner.Storage(.{ .steps = 24, .recipe = 1 << 16, .text = 1 << 18, .block = 4, .row = 1 << 14, .lanes = 3, .lane = 1 << 17 }) = undefined;
    var r: runner.Runner = undefined;
    var issues: [16]validate.Issue = undefined;
    var report: validate.Report = undefined;
    var file: [1 << 18]u8 = undefined;
    var file2: [1 << 18]u8 = undefined;
};

const Fake = struct {
    mutex: worker.Mutex = .{},
    asked: u32 = 0,
    most: u32 = 0,
    now: u32 = 0,
    /// Ask number `stop_at` stops the run, as a user would.
    stop_at: u32 = 0,
    mode: enum { good, flaky, broken_form, loose, down, dead, tools, spread } = .good,
    /// Questions with a form that also have it in their words.
    worded: u32 = 0,
    called: u32 = 0,
    slow: bool = false,

    fn generator(f: *Fake) runner.Generator {
        return .{ .ctx = f, .ask = ask };
    }
    fn ask(ctx: *anyopaque, q: *const runner.Request, out: []u8) runner.Answer {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        f.mutex.lock();
        f.asked += 1;
        const n = f.asked;
        f.now += 1;
        f.most = @max(f.most, f.now);
        f.mutex.unlock();
        defer {
            f.mutex.lock();
            f.now -= 1;
            f.mutex.unlock();
        }
        if (q.form.len > 0 and std.mem.find(u8, q.messages[0].text, q.form) != null) {
            f.mutex.lock();
            f.worded += 1;
            f.mutex.unlock();
        }
        if (f.slow) worker.sleepMicroseconds(5000);
        if (n == f.stop_at) S.r.stop();
        if (q.cancel.requested()) return .{ .end = .cancelled };
        const last = q.messages[q.messages.len - 1];
        const fixed = q.messages.len > 2 and std.mem.startsWith(u8, last.text, "This answer cannot be used");
        switch (f.mode) {
            .flaky => if (n % 3 == 1) return .{ .end = .again, .text = "Busy.", .tokens_in = 1 },
            .down => return .{ .end = .again, .text = "No connection." },
            .dead => return .{ .end = .fatal, .text = "The key is wrong." },
            .broken_form => if (q.form.len > 0 and !fixed) return .{ .end = .ok, .text = "{\"answer\": 5}", .tokens_in = 1, .tokens_out = 1 },
            .loose => if (q.form.len > 0) return .{ .end = .ok, .text = "{\"answer\":\"yes\"}", .loose = "no dates here", .tokens_in = 1, .tokens_out = 1 },
            .tools => if (q.tools.len > 0 and last.role != .tool) return .{ .end = .ok, .calls = "[{\"id\":\"c1\",\"name\":\"add\",\"arguments\":{\"a\":1}},{\"id\":\"c2\",\"name\":\"gone\",\"arguments\":{}}]", .tokens_in = 2, .tokens_out = 1 },
            // As models write JSON for people: over several lines.
            .spread => if (q.form.len > 0) return .{ .end = .ok, .text = "{\r\n\t\"answer\": \"yes,\\n  and \\\"no\\\"\"\n}", .tokens_in = 10, .tokens_out = 5 },
            .good => {},
        }
        // The answer depends on the question only.
        const text = if (q.form.len > 0 and std.mem.find(u8, q.form, "\"score\"") != null)
            "```json\n{\"quality\":{\"score\":5,\"reason\":\"fine\"}}\n```"
        else if (q.form.len > 0)
            "{\"answer\":\"yes\"}"
        else if (std.mem.find(u8, q.messages[0].text, "JavaScript code only") != null or std.mem.find(u8, q.messages[0].text, "TypeScript code only") != null)
            (if (std.mem.eql(u8, last.text, "one")) "```js\nlet x = ;\n```" else "```js\nlet x = 1;\n```")
        else if (std.mem.find(u8, q.messages[0].text, "code only") != null)
            "Here:\n```sql\nselect a from t where\n```"
        else
            std.fmt.bufPrint(out, "<think>hm</think>re: {s}", .{last.text}) catch unreachable;
        return .{ .end = .ok, .text = text, .tokens_in = 10, .tokens_out = 5 };
    }
    fn servers(f: *Fake) runner.ToolServers {
        return .{ .ctx = f, .list = list, .call = call };
    }
    fn list(_: *anyopaque, _: []const u8, _: *const services.net_socket.Cancel, out: []u8) runner.ToolReply {
        return .{ .ok = true, .text = std.fmt.bufPrint(out, "[{{\"type\":\"function\",\"function\":{{\"name\":\"add\",\"parameters\":{{}}}}}}]", .{}) catch unreachable };
    }
    fn call(ctx: *anyopaque, _: []const u8, name: []const u8, arguments: []const u8, _: *const services.net_socket.Cancel, _: []u8) runner.ToolReply {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        if (!std.mem.eql(u8, name, "add") or !std.mem.eql(u8, arguments, "{\"a\":1}")) unreachable;
        f.mutex.lock();
        f.called += 1;
        f.mutex.unlock();
        return .{ .ok = true, .text = "2" };
    }
};

const list_rows = [_][]const u8{ "{\"q\":\"zero\",\"extra\":0}", "{\"q\":\"one\",\"extra\":1}", "{\"q\":\"two\"}", "{\"q\":\"three\",\"extra\":3}", "{\"q\":\"four\",\"extra\":4}" };
var dummy: u8 = 0;
fn feedRead(_: *anyopaque, i: u64, out: []u8) error{ Failed, TooLarge }![]const u8 {
    const t = list_rows[@intCast(i)];
    @memcpy(out[0..t.len], t);
    return out[0..t.len];
}
const feed: runner.Feed = .{ .ctx = &dummy, .total = 5, .print = 99, .read = feedRead };

const Folder = struct {
    buf: [sys.path_max]u8 = undefined,
    len: usize = 0,
    fn init(f: *Folder) !void {
        var b: [sys.path_max]u8 = undefined;
        const t = sys.env("STUDIO_TOOLS_TMP", &b) orelse try sys.tempDir(&b);
        f.len = (try std.fmt.bufPrint(&f.buf, "{s}\\recipe-run-{x}", .{ t, sys.randomU64() })).len;
    }
    fn path(f: *const Folder) []const u8 {
        return f.buf[0..f.len];
    }
    fn read(f: *const Folder, name: []const u8, out: []u8) ![]const u8 {
        var b: [sys.path_max]u8 = undefined;
        return sys.readFile(try sys.join(&b, f.path(), name), out);
    }
    fn deinit(f: *const Folder) void {
        var b: [sys.path_max]u8 = undefined;
        for ([_][]const u8{ "recipe.json", "run.json", "rows.jsonl", "answers.jsonl" }) |n| sys.removeFile(sys.join(&b, f.path(), n) catch return) catch {};
        sys.removeEmptyDir(f.path()) catch {};
    }
};

fn add(kind: recipe.Kind, set: []const [2][]const u8) !usize {
    const i = try S.from.add(kind, 0, 0);
    for (set) |s| try S.from.set(i, s[0], s[1]);
    return i;
}
fn start() !void {
    S.from.init(S.from_mem.memory());
    _ = try add(.source_file, &.{ .{ "path", "\"x.csv\"" }, .{ "columns", "[\"q\",\"extra\"]" }, .{ "drop", "[\"extra\"]" } });
    _ = try add(.provider, &.{});
    _ = try add(.model, &.{ .{ "provider", "\"provider\"" }, .{ "model", "\"m\"" }, .{ "price_out", "1000000" } });
}
fn begin(folder: *const Folder, settings: runner.Settings, engines: runner.Engines) !void {
    S.r.begin(S.mem.memory(), folder.path(), &S.from, settings, engines, feed, &S.issues, &S.report) catch |err| {
        for (S.report.issues()) |*i| std.debug.print("{s}: {s}\n", .{ i.field, i.text() });
        return err;
    };
}

test "runner: rows go through every step" {
    try start();
    _ = try add(.category, &.{ .{ "values", "[{\"value\":\"a\"},{\"value\":\"b\"}]" }, .{ "hide", "true" } });
    _ = try add(.ai_text, &.{ .{ "model", "\"model\"" }, .{ "prompt", "\"{{ q | upper }} {{ category }}\"" }, .{ "reasoning", "true" }, .{ "trace", "\"last\"" } });
    _ = try add(.ai_data, &.{ .{ "model", "\"model\"" }, .{ "prompt", "\"about {{ text }}\"" } });
    _ = try add(.ai_score, &.{ .{ "model", "\"model\"" }, .{ "prompt", "\"judge {{ data.answer }}\"" } });
    _ = try add(.formula, &.{ .{ "text", "\"{{ score.quality.score * 2 }}{% if extra is none %}0{% endif %}\"" }, .{ "result", "\"integer\"" } });
    var f: Fake = .{};
    var folder: Folder = .{};
    try folder.init();
    defer folder.deinit();
    try begin(&folder, .{ .rows = 7, .seed = 3 }, .{ .text = f.generator() });
    try testing.expectEqual(runner.Status.done, S.r.run());
    S.r.close();
    const p = S.r.snapshot();
    try testing.expectEqual([_]u64{ 7, 7, 0, 21 * 10, 21 * 5 }, [_]u64{ p.total, p.kept, p.dropped + p.failed, p.tokens_in, p.tokens_out });
    try testing.expectEqual(@as(f64, 105), p.cost);
    try testing.expectEqual(@as(u32, 21), f.asked);
    try testing.expect(f.most <= 3);
    const out = try folder.read("rows.jsonl", &S.file);
    var it = std.mem.splitScalar(u8, out, '\n');
    const first = it.next().?;
    try testing.expect(rows.valid(first));
    const text = rows.get(first, "text").escaped().?;
    try testing.expect(std.mem.eql(u8, text, "re: ZERO a") or std.mem.eql(u8, text, "re: ZERO b"));
    try testing.expectEqualStrings("\"hm\"", rows.get(first, "text_reasoning").raw);
    try testing.expect(rows.get(first, "text_trace").kind() != .missing);
    try testing.expectEqualStrings("10", rows.get(first, "formula").raw);
    try testing.expect(rows.get(first, "category").kind() == .missing and rows.get(first, "extra").kind() == .missing);
    _ = it.next();
    // A column this row does not have.
    try testing.expectEqualStrings("100", rows.get(it.next().?, "formula").raw);
    // The sixth row begins the source again.
    var n: usize = 3;
    while (it.next()) |l| : (n += 1) if (n == 5) try testing.expect(rows.get(l, "q").is("zero"));
}

test "runner: checks, and a final shape" {
    try start();
    _ = try add(.number, &.{ .{ "low", "0" }, .{ "high", "10" }, .{ "convert", "\"integer\"" } });
    _ = try add(.formula, &.{.{ "text", "\"{% if extra == 1 %}not json{% else %}[{{ number }}]{% endif %}\"" }});
    _ = try add(.check_json, &.{.{ "target", "\"formula\"" }});
    _ = try add(.formula, &.{.{ "text", "\"{{ q ~ 1 / (extra | default(0) - 4) }}\"" }});
    _ = try add(.shape, &.{.{ "layout", "\"{\\\"in\\\":\\\"{{ number }}\\\",\\\"all\\\":[\\\"{{ q }}!\\\"]}\"" }});
    var folder: Folder = .{};
    try folder.init();
    defer folder.deinit();
    try begin(&folder, .{ .rows = 0 }, .{});
    try testing.expectEqual(runner.Status.done, S.r.run());
    S.r.close();
    const p = S.r.snapshot();
    // Row 2 is not JSON; row 5 divides by zero.
    try testing.expectEqual([_]u64{ 5, 3, 1, 1 }, [_]u64{ p.total, p.kept, p.dropped, p.failed });
    const out = try folder.read("rows.jsonl", &S.file);
    const l = out[0..std.mem.findScalar(u8, out, '\n').?];
    try testing.expect(rows.get(l, "in").kind() == .number);
    try testing.expect(std.mem.endsWith(u8, l, "\"all\":[\"zero!\"]}"));
    // The state says why, for each of the two steps.
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, try folder.read("run.json", &S.file2), "\"why\":\""));
    // SQL without an end is left out.
    try start();
    _ = try add(.ai_code, &.{ .{ "model", "\"model\"" }, .{ "prompt", "\"{{ q }}\"" }, .{ "language", "\"sql:sqlite\"" } });
    _ = try add(.check_sql, &.{.{ "target", "\"code\"" }});
    var f: Fake = .{};
    try begin(&folder, .{ .rows = 2 }, .{ .text = f.generator() });
    try testing.expectEqual(runner.Status.done, S.r.run());
    S.r.close();
    try testing.expectEqual(@as(u64, 2), S.r.snapshot().dropped);
    // JavaScript that can be read is kept.
    try start();
    _ = try add(.ai_code, &.{ .{ "model", "\"model\"" }, .{ "prompt", "\"{{ q }}\"" }, .{ "language", "\"javascript\"" } });
    _ = try add(.check_js, &.{.{ "target", "\"code\"" }});
    f = .{};
    try begin(&folder, .{ .rows = 5 }, .{ .text = f.generator() });
    try testing.expectEqual(runner.Status.done, S.r.run());
    S.r.close();
    try testing.expectEqual([2]u64{ 4, 1 }, [2]u64{ S.r.snapshot().kept, S.r.snapshot().dropped });
    // And TypeScript.
    try start();
    _ = try add(.ai_code, &.{ .{ "model", "\"model\"" }, .{ "prompt", "\"{{ q }}\"" }, .{ "language", "\"typescript\"" } });
    _ = try add(.check_js, &.{.{ "target", "\"code\"" }});
    f = .{};
    try begin(&folder, .{ .rows = 5 }, .{ .text = f.generator() });
    try testing.expectEqual(runner.Status.done, S.r.run());
    S.r.close();
    try testing.expectEqual([2]u64{ 4, 1 }, [2]u64{ S.r.snapshot().kept, S.r.snapshot().dropped });
}

test "runner: tries again, mends, and gives up" {
    try start();
    _ = try add(.ai_data, &.{ .{ "model", "\"model\"" }, .{ "prompt", "\"{{ q }}\"" } });
    var folder: Folder = .{};
    try folder.init();
    defer folder.deinit();
    var f: Fake = .{ .mode = .flaky };
    try begin(&folder, .{ .rows = 5, .wait_ms = 1 }, .{ .text = f.generator() });
    try testing.expectEqual(runner.Status.done, S.r.run());
    S.r.close();
    try testing.expectEqual(@as(u64, 5), S.r.snapshot().kept);
    try testing.expect(S.r.stepCount(3).again > 0);

    f = .{ .mode = .broken_form };
    try begin(&folder, .{ .rows = 2, .corrections = 1 }, .{ .text = f.generator() });
    _ = S.r.run();
    S.r.close();
    try testing.expectEqual([2]u64{ 2, 4 }, [2]u64{ S.r.snapshot().kept, f.asked });

    f = .{ .mode = .broken_form };
    try begin(&folder, .{ .rows = 2, .retries = 2 }, .{ .text = f.generator() });
    _ = S.r.run();
    S.r.close();
    try testing.expectEqual([2]u64{ 2, 6 }, [2]u64{ S.r.snapshot().failed, f.asked });

    f = .{ .mode = .down };
    try begin(&folder, .{ .rows = 100, .retries = 0, .stop_early = true, .stop_window = 6 }, .{ .text = f.generator() });
    try testing.expectEqual(runner.Status.failed, S.r.run());
    S.r.close();
    try testing.expect(f.asked < 12 and std.mem.find(u8, S.r.snapshot().text(), "last 6") != null);

    f = .{ .mode = .dead };
    try begin(&folder, .{ .rows = 100 }, .{ .text = f.generator() });
    try testing.expectEqual(runner.Status.failed, S.r.run());
    S.r.close();
    try testing.expect(std.mem.find(u8, S.r.snapshot().text(), "key is wrong") != null);
    // What is missing is said before anything starts.
    try testing.expectError(error.NotReady, S.r.begin(S.mem.memory(), folder.path(), &S.from, .{}, .{}, feed, &S.issues, &S.report));
    try testing.expect(std.mem.find(u8, S.report.issues()[0].text(), "No text model") != null);
}

test "runner: a form that is not enforced is said once" {
    try start();
    _ = try add(.ai_data, &.{ .{ "model", "\"model\"" }, .{ "prompt", "\"{{ q }}\"" } });
    var folder: Folder = .{};
    try folder.init();
    defer folder.deinit();
    const Told = struct {
        var n: std.atomic.Value(u32) = .init(0);
        fn line(_: *anyopaque, bad: bool, step: ?u16, text: []const u8) void {
            if (!bad and step != null and std.mem.find(u8, text, "no dates here") != null) _ = n.fetchAdd(1, .monotonic);
        }
    };
    for ([_]u32{ 0, 1 }) |want| {
        var f: Fake = .{ .mode = if (want == 0) .good else .loose };
        try begin(&folder, .{ .rows = 5 }, .{ .text = f.generator() });
        S.r.log = .{ .ctx = @ptrCast(&dummy), .line = Told.line };
        try testing.expectEqual(runner.Status.done, S.r.run());
        S.r.close();
        try testing.expectEqual(want, Told.n.load(.monotonic));
        // The words have the form, enforced or not.
        try testing.expectEqual([2]u32{ 5, 5 }, [2]u32{ f.asked, f.worded });
    }
}

test "runner: tools are offered, called, and answered" {
    try start();
    _ = try add(.tools, &.{ .{ "servers", "[{\"name\":\"s\",\"url\":\"http://localhost\"}]" }, .{ "turns", "1" } });
    _ = try add(.ai_text, &.{ .{ "model", "\"model\"" }, .{ "prompt", "\"{{ q }}\"" }, .{ "tools", "\"tools\"" }, .{ "trace", "\"all\"" } });
    var folder: Folder = .{};
    try folder.init();
    defer folder.deinit();
    var f: Fake = .{ .mode = .tools };
    try begin(&folder, .{ .rows = 2 }, .{ .text = f.generator(), .tools = f.servers() });
    try testing.expectEqual(runner.Status.done, S.r.run());
    S.r.close();
    try testing.expectEqual([2]u32{ 4, 2 }, [2]u32{ f.asked, f.called });
    const out = try folder.read("rows.jsonl", &S.file);
    const trace = rows.get(out[0..std.mem.findScalar(u8, out, '\n').?], "text_trace").raw;
    try testing.expect(std.mem.find(u8, trace, "\"role\":\"tool\",\"content\":\"2\"") != null);
    try testing.expect(std.mem.find(u8, trace, "no tool of this name") != null);
}

test "runner: an answer over several lines is one line in the files" {
    try start();
    _ = try add(.ai_data, &.{ .{ "model", "\"model\"" }, .{ "prompt", "\"{{ q }}\"" }, .{ "trace", "\"last\"" } });
    var folder: Folder = .{};
    try folder.init();
    defer folder.deinit();
    var f: Fake = .{ .mode = .spread };
    try begin(&folder, .{ .rows = 6 }, .{ .text = f.generator() });
    try testing.expectEqual(runner.Status.done, S.r.run());
    S.r.close();
    const whole = try folder.read("rows.jsonl", &S.file);
    try testing.expectEqual(@as(usize, 6), std.mem.count(u8, whole, "\n"));
    var it = std.mem.splitScalar(u8, whole[0 .. whole.len - 1], '\n');
    while (it.next()) |l| {
        try testing.expect(rows.valid(l));
        try testing.expectEqualStrings("{\"answer\":\"yes,\\n  and \\\"no\\\"\"}", rows.get(l, "data").raw);
    }

    // Stopped with two answers kept. They are used again, also when they
    // stand over several lines, as older versions wrote them.
    for ([_]bool{ false, true }) |old| {
        f = .{ .mode = .spread, .stop_at = 3 };
        try begin(&folder, .{ .rows = 6, .at_once = 1 }, .{ .text = f.generator() });
        try testing.expectEqual(runner.Status.cancelled, S.r.run());
        S.r.close();
        const kept = try folder.read("answers.jsonl", &S.file2);
        try testing.expectEqual(@as(usize, 2), std.mem.count(u8, kept, "\n"));
        if (old) {
            var wide: [4096]u8 = undefined;
            const n = std.mem.replacementSize(u8, kept, "{\"answer\":", "{\n  \"answer\":\n ");
            _ = std.mem.replace(u8, kept, "{\"answer\":", "{\n  \"answer\":\n ", &wide);
            var b: [sys.path_max]u8 = undefined;
            try sys.writeFileAtomic(try sys.join(&b, folder.path(), "answers.jsonl"), wide[0..n]);
        }
        f = .{ .mode = .spread };
        try S.r.reopen(S.mem.memory(), folder.path(), null, .{ .text = f.generator() }, feed, &S.issues, &S.report);
        try testing.expectEqual(runner.Status.done, S.r.run());
        S.r.close();
        try testing.expectEqual(@as(u32, 4), f.asked);
        try testing.expectEqualStrings(whole, try folder.read("rows.jsonl", &S.file2));
    }
}

test "runner: stops, limits and crashes lose nothing" {
    try start();
    _ = try add(.number, &.{});
    _ = try add(.ai_text, &.{ .{ "model", "\"model\"" }, .{ "prompt", "\"{{ q }} {{ number }}\"" } });
    _ = try add(.ai_data, &.{ .{ "model", "\"model\"" }, .{ "prompt", "\"{{ text }}\"" } });
    var folder: Folder = .{};
    try folder.init();
    defer folder.deinit();
    var f: Fake = .{};
    try begin(&folder, .{ .rows = 10 }, .{ .text = f.generator() });
    _ = S.r.run();
    S.r.close();
    const whole = try folder.read("rows.jsonl", &S.file);
    try testing.expectEqual(@as(u32, 20), f.asked);

    // Stopped by the user at many places, and once more.
    for ([_]u32{ 1, 3, 6, 9, 13, 20 }) |at| {
        f = .{ .stop_at = at };
        try begin(&folder, .{ .rows = 10 }, .{ .text = f.generator() });
        try testing.expectEqual(runner.Status.cancelled, S.r.run());
        S.r.close();
        // A crash also leaves half lines behind.
        var b: [sys.path_max]u8 = undefined;
        var n: sys.PathBuf = undefined;
        for ([_][]const u8{ "rows.jsonl", "answers.jsonl" }) |name| {
            var file = try @import("db_file").File.open(try sys.native(try sys.join(&b, folder.path(), name), &n));
            try file.appendAll("{\"r\":0,\"s\":\"te");
            file.close();
        }
        f.stop_at = 0;
        const asked = f.asked;
        try S.r.reopen(S.mem.memory(), folder.path(), null, .{ .text = f.generator() }, feed, &S.issues, &S.report);
        try testing.expectEqual(runner.Status.done, S.r.run());
        S.r.close();
        try testing.expectEqualStrings(whole, try folder.read("rows.jsonl", &S.file2));
        // At most the requests that were on their way are asked again.
        try testing.expect(f.asked >= 20 and f.asked <= 23 and asked >= at);
        // Each answer that was paid for is counted once.
        try testing.expect(S.r.snapshot().tokens_in + S.r.snapshot().tokens_out == 20 * 15);
        for (0..S.from.n) |i| if (S.from.all()[i].kind.makesColumn()) try testing.expectEqual(@as(u64, 10), S.r.stepCount(i).done);
    }
    // A limit, then a higher one.
    f = .{};
    try begin(&folder, .{ .rows = 10, .max_tokens = 100, .at_once = 1 }, .{ .text = f.generator() });
    try testing.expectEqual(runner.Status.limited, S.r.run());
    S.r.close();
    try testing.expectEqual(@as(u32, 7), f.asked);
    try testing.expect(S.r.snapshot().kept == 0 or S.r.snapshot().kept == 4);
    try S.r.reopen(S.mem.memory(), folder.path(), .{}, .{ .text = f.generator() }, feed, &S.issues, &S.report);
    try testing.expectEqual(runner.Status.done, S.r.run());
    S.r.close();
    try testing.expectEqualStrings(whole, try folder.read("rows.jsonl", &S.file2));
    try testing.expectEqual(@as(u32, 20), f.asked);
    // Another source is not taken.
    var other = feed;
    other.print = 1;
    try testing.expectError(error.SourceChanged, S.r.reopen(S.mem.memory(), folder.path(), null, .{ .text = f.generator() }, other, &S.issues, &S.report));
}

test "runner: a pause holds new requests" {
    try start();
    _ = try add(.ai_text, &.{ .{ "model", "\"model\"" }, .{ "prompt", "\"{{ q }}\"" } });
    var folder: Folder = .{};
    try folder.init();
    defer folder.deinit();
    var f: Fake = .{ .slow = true };
    try begin(&folder, .{ .rows = 8 }, .{ .text = f.generator() });
    S.r.pause(true);
    var t: worker.Thread = .{};
    const go = struct {
        fn run(_: ?*anyopaque) void {
            _ = S.r.run();
        }
    }.run;
    try t.start(go, null);
    worker.sleepMicroseconds(100_000);
    try testing.expectEqual(@as(u32, 0), f.asked);
    try testing.expectEqual(runner.Status.paused, S.r.snapshot().status);
    S.r.pause(false);
    var seen = false;
    var b: [1 << 14]u8 = undefined;
    for (0..2000) |_| {
        const p = S.r.snapshot();
        if (try S.r.peek(0, &b)) |x| {
            try testing.expect(rows.valid(x.text));
            seen = true;
        }
        if (p.status.over()) break;
        worker.sleepMicroseconds(1000);
    }
    try t.join();
    S.r.close();
    try testing.expect(seen and S.r.snapshot().status == .done);
}
