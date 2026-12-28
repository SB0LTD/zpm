//! Runs a recipe. Rows go through in blocks: every step does all rows of a
//! block before the next step begins, so a computer with one model in memory
//! changes models once for each step and block, not for each row.
//!
//! A run lives in a folder:
//!   recipe.json    the recipe as it was when the run began
//!   run.json       how far it is; replaced whole after each block
//!   rows.jsonl     finished rows
//!   answers.jsonl  answers of models for the block at work
//!   images/        pictures
//! After a crash `reopen` goes on from there. Finished rows are not made
//! again, and answers that were already paid for are used. Fields made by
//! chance come out the same, because they depend only on seed, name and row.
//!
//! Models, pictures and tools are functions the app gives. The runner never
//! talks to an engine or a server itself.
const std = @import("std");
const json = @import("json_pull");
const worker = @import("worker_thread");
const db_file = @import("db_file");
const services = @import("studio_services");
const rows = @import("rows.sig");
const steps = @import("steps.sig");
const recipe = @import("recipe.sig");
const template = @import("template.sig");
const validate = @import("validate.sig");
const sample = @import("sample.sig");
const checks = @import("checks.sig");
const ops = @import("ops.sig");
const sys = services.sys;
const Cancel = services.net_socket.Cancel;
const Value = rows.Value;
const Recipe = recipe.Recipe;

// ── What the app gives ──────────────────────────────────────────────────────

pub const Role = enum { system, user, assistant, tool };
pub const Message = struct {
    role: Role,
    text: []const u8,
    /// Of an assistant that used tools: [{"id","name","arguments":{}}].
    calls: []const u8 = "",
    /// Of a tool's result: which call it answers.
    id: []const u8 = "",
    name: []const u8 = "",
};

/// One question for a model. Everything lives until the call returns.
pub const Request = struct {
    /// Settings of the provider and model steps, as JSON objects; missing
    /// ones have the defaults of `steps.table`. A key is a name in the
    /// secret store.
    provider: []const u8,
    model: []const u8,
    messages: []const Message,
    /// A picture for the last user message, as a data URL.
    image: []const u8 = "",
    /// The answer must fit this JSON schema. The messages say so too, so
    /// that the model knows what it writes; an engine that can holds it to it.
    form: []const u8 = "",
    /// What the model may call, as `ToolServers.list` wrote it:
    /// [{"type":"function","function":{"name","description","parameters"}}].
    tools: []const u8 = "",
    /// Another one for every try, the same on every run.
    seed: u64,
    /// Pictures: write a PNG or JPEG file here.
    save_to: []const u8 = "",
    cancel: *const Cancel,
};
pub const Answer = struct {
    end: enum {
        ok,
        /// Failed now, may work later: busy, no connection, time limit.
        again,
        /// This question cannot be answered; others can.
        refused,
        /// Nothing will work: wrong key, no such model.
        fatal,
        cancelled,
    },
    /// Of the model, in `out`. After a failure: why, for the user, without
    /// keys or addresses with keys.
    text: []const u8 = "",
    reasoning: []const u8 = "",
    /// As in `Message.calls`; empty: the answer is final.
    calls: []const u8 = "",
    /// Cut off by the length limit.
    cut: bool = false,
    tokens_in: u64 = 0,
    tokens_out: u64 = 0,
    /// The engine can hold a model to a form, but not to this one, and why.
    loose: []const u8 = "",
    /// When the service tells it; else it is counted from the preset's price.
    cost: ?f64 = null,
};
pub const Generator = struct {
    ctx: *anyopaque,
    /// Called from several threads at once.
    ask: *const fn (ctx: *anyopaque, request: *const Request, out: []u8) Answer,
};
pub const ToolReply = struct { ok: bool, text: []const u8 };
pub const ToolServers = struct {
    ctx: *anyopaque,
    /// `settings`: of the tools step. Writes the definitions into `out`; on
    /// an error `text` is the reason.
    list: *const fn (ctx: *anyopaque, settings: []const u8, cancel: *const Cancel, out: []u8) ToolReply,
    call: *const fn (ctx: *anyopaque, settings: []const u8, name: []const u8, arguments: []const u8, cancel: *const Cancel, out: []u8) ToolReply,
};
pub const Engines = struct {
    text: ?Generator = null,
    picture: ?Generator = null,
    tools: ?ToolServers = null,
    python: ?*checks.Python = null,

    pub fn have(e: *const Engines, room: *[400]u8) validate.Have {
        return .{
            .text = if (e.text == null) "No text model is available." else null,
            .picture = if (e.picture == null) "No picture model is available." else null,
            .tools = if (e.tools == null) "Tool servers are not available." else null,
            .python = if (e.python) |p| p.unavailable(room) else "Python checks need the sandbox, which is not set up.",
        };
    }
};

/// Rows of the source, by number. Read by one thread.
pub const Feed = struct {
    ctx: *anyopaque,
    total: u64,
    /// Changes when the source does.
    print: u64,
    /// Row `i` as a JSON object. On an error the row is left out.
    read: *const fn (ctx: *anyopaque, i: u64, out: []u8) error{ Failed, TooLarge }![]const u8,
};

pub const Log = struct {
    ctx: *anyopaque,
    /// From any thread; `step` is null for the run as a whole.
    line: *const fn (ctx: *anyopaque, bad: bool, step: ?u16, text: []const u8) void,
};

// ── Settings and progress ───────────────────────────────────────────────────

pub const Settings = struct {
    /// Rows to start with; checks can leave some out. 0: each row of the
    /// source once.
    rows: u64 = 100,
    seed: u64 = 1,
    /// Rows at work together; at most what the memory holds. 0: all of that.
    block: u32 = 0,
    /// Requests at once; 0: as each model step says.
    at_once: u32 = 0,
    /// Whole new tries of one answer.
    retries: u32 = 5,
    /// Asking the model to mend an answer of the wrong form.
    corrections: u32 = 0,
    /// Stop when too many of the last answers failed.
    stop_early: bool = false,
    stop_rate: f64 = 0.5,
    stop_window: u32 = 10,
    /// 0: no limit.
    max_tokens: u64 = 0,
    max_cost: f64 = 0,
    max_minutes: f64 = 0,
    /// The first wait before a new try; doubles each time, up to 30 seconds.
    wait_ms: u32 = 500,
};
pub const preview: Settings = .{ .rows = 5 };

pub const Status = enum {
    ready,
    running,
    paused,
    stopping,
    /// Can go on: `reopen`.
    cancelled,
    /// A limit was reached; can go on with a higher one.
    limited,
    failed,
    done,

    pub fn over(s: Status) bool {
        return switch (s) {
            .cancelled, .limited, .failed, .done => true,
            else => false,
        };
    }
};

pub const StepCount = struct {
    /// Values made, or rows let through.
    done: u64 = 0,
    /// Rows a check left out.
    dropped: u64 = 0,
    /// Rows left out because the step failed.
    failed: u64 = 0,
    /// Tries after the first.
    again: u64 = 0,
    tokens_in: u64 = 0,
    tokens_out: u64 = 0,
    cost: f64 = 0,
};

pub const Progress = struct {
    status: Status,
    total: u64,
    /// Rows that went all the way, or were left out.
    done: u64,
    kept: u64,
    dropped: u64,
    failed: u64,
    /// Working now.
    step: ?u16,
    step_done: u64,
    step_of: u64,
    tokens_in: u64,
    tokens_out: u64,
    cost: f64,
    elapsed_ms: u64,
    /// Null: too early to say.
    left_ms: ?u64,
    rows_per_minute: f64,
    /// 0 to 1, with the block at work.
    part: f64,
    text_buf: [240]u8 = undefined,
    text_len: u8 = 0,

    /// Why it ended, when it did not finish.
    pub fn text(p: *const Progress) []const u8 {
        return p.text_buf[0..p.text_len];
    }
};

pub const Error = sys.FileError || recipe.Error || error{
    /// `issues` tells what is wrong.
    NotReady,
    BadFile,
    WriteFailed,
    /// The source is not what it was when the run began.
    SourceChanged,
    NoSource,
    NoRows,
    Busy,
};

pub fn explain(err: anyerror) []const u8 {
    return switch (err) {
        error.NotReady => "The recipe has faults.",
        error.BadFile => "The files of the run are damaged.",
        error.WriteFailed => "The run could not be written. Is the disk full?",
        error.SourceChanged => "The source has changed since the run began, so it cannot go on. Start a new run.",
        error.NoSource => "The source has not been loaded.",
        error.NoRows => "The source has no rows for this choice.",
        error.TextFull => "The recipe is too large to run.",
        error.TooManySteps => "The recipe has too many steps to run.",
        error.Busy => "Another program has the files of this run open.",
        else => "The files of the run could not be read or written.",
    };
}

// ── Memory ──────────────────────────────────────────────────────────────────

const State = enum { empty, alive, dropped, failed };
const Slot = struct {
    row: u64 = 0,
    state: State = .empty,
    buf: []u8 = &.{},
    len: usize = 0,
    why_step: u16 = 0,
    why: checks.Verdict = .{},

    fn text(s: *const Slot) []const u8 {
        return s.buf[0..s.len];
    }
};
const Lane = struct {
    runner: *Runner = undefined,
    thread: worker.Thread = .{},
    text: []u8 = &.{},
    answer: []u8 = &.{},
    value: []u8 = &.{},
    messages: [max_messages]Message = undefined,
};
const max_messages = 256;

pub const Memory = struct {
    recipe: recipe.Memory,
    links: []recipe.Link,
    /// Names, tool definitions and the files on their way.
    text: []u8,
    slots: []Slot,
    rows: []u8,
    lanes: []Lane,
    lane_text: []u8,
};
pub const Size = struct {
    steps: usize = 500,
    recipe: usize = 2 << 20,
    text: usize = 4 << 20,
    /// Rows of a block, and the most one row may take.
    block: usize = 32,
    row: usize = 1 << 20,
    /// Requests at once, and room for each: prompt, answer and value.
    lanes: usize = 16,
    lane: usize = 4 << 20,
};
pub fn Storage(comptime size: Size) type {
    return struct {
        recipe: recipe.Storage(size.steps, size.recipe, 0) = undefined,
        links: [size.steps * 8]recipe.Link = undefined,
        text: [size.text]u8 = undefined,
        slots: [size.block]Slot = undefined,
        rows: [size.block * size.row]u8 = undefined,
        lanes: [size.lanes]Lane = undefined,
        lane_text: [size.lanes * size.lane]u8 = undefined,

        pub fn memory(s: *@This()) Memory {
            return .{ .recipe = s.recipe.memory(), .links = &s.links, .text = &s.text, .slots = &s.slots, .rows = &s.rows, .lanes = &s.lanes, .lane_text = &s.lane_text };
        }
    };
}

// ── The runner ──────────────────────────────────────────────────────────────

const max_steps = recipe.Work.max;

pub const Runner = struct {
    mem: Memory,
    recipe: Recipe,
    engines: Engines,
    settings: Settings,
    feed: ?Feed,
    log: ?Log,
    folder_buf: [sys.path_max]u8,
    folder_len: usize,
    /// Texts that stay for the whole run.
    keep: rows.Arena,
    order: [max_steps]u16,
    /// Why each step left out its last row.
    reasons: [max_steps]checks.Verdict,
    n_order: usize,
    counts: [max_steps]StepCount,
    /// Steps of which the log says already that their form is not enforced.
    loose: [max_steps]bool,
    hidden: [max_steps + 64][]const u8,
    n_hidden: usize,
    /// Definitions for each tools step, made when first needed.
    tools: [max_steps]?[]const u8,

    rows_file: db_file.File,
    answers: db_file.File,
    answers_len: u64,
    /// The saved tokens and cost hold the answers up to here already.
    covered: u64,
    /// `counts` at the last whole block. The rest of a block is done again
    /// after a stop, and counted then.
    base: [max_steps]StepCount,
    rows_bytes: u64,

    mutex: worker.Mutex,
    cancel: Cancel,
    hold: std.atomic.Value(bool),
    status: Status,
    /// Set by whoever ends the run early.
    ending: ?Status,
    why: checks.Verdict,
    total: u64,
    picked: u64,
    first: u64,
    next: u64,
    kept: u64,
    dropped: u64,
    failed: u64,
    tokens_in: u64,
    tokens_out: u64,
    cost: f64,
    spent_ms: u64,
    started_ms: u64,
    /// Rows and time since this start, for the speed.
    first_next: u64,
    used: usize,
    step: ?u16,
    stage: usize,
    step_done: u64,
    step_of: u64,
    turn: std.atomic.Value(u32),
    outcomes: [256]bool,
    n_outcomes: u64,

    /// `issues` gets what is wrong when this fails with NotReady. The runner
    /// keeps a copy of the recipe: `from` can be edited on.
    pub fn begin(r: *Runner, mem: Memory, folder: []const u8, from: *const Recipe, settings: Settings, engines: Engines, feed: ?Feed, issues: []validate.Issue, report: *validate.Report) Error!void {
        r.reset(mem, folder, engines, feed) catch |err| return err;
        r.settings = settings;
        r.settings.seed &= std.math.maxInt(i64);
        const saved = try from.save(mem.text);
        r.recipe.import(saved) catch return error.BadFile;
        try r.prepare(issues, report);
        try sys.makeDirs(folder);
        var b: [sys.path_max]u8 = undefined;
        for ([_][]const u8{ "rows.jsonl", "answers.jsonl", "run.json" }) |n| try sys.removeFile(try r.path(&b, n));
        try sys.writeFileAtomic(try r.path(&b, "recipe.json"), try r.recipe.save(mem.text));
        try r.prepareText();
        try r.openFiles();
        try r.saveState(.ready, 0);
    }

    /// Take up a run that stopped, crashed or reached a limit.
    /// `settings`: null keeps them; else only limits, tries and numbers of
    /// requests may differ, for seed and rows make the run what it is.
    pub fn reopen(r: *Runner, mem: Memory, folder: []const u8, settings: ?Settings, engines: Engines, feed: ?Feed, issues: []validate.Issue, report: *validate.Report) Error!void {
        try r.reset(mem, folder, engines, feed);
        var b: [sys.path_max]u8 = undefined;
        r.recipe.import(try sys.readFile(try r.path(&b, "recipe.json"), mem.text)) catch return error.BadFile;
        const s: Value = .{ .raw = try sys.readFile(try r.path(&b, "run.json"), mem.text) };
        if (!rows.valid(s.raw) or !s.get("format").is("sbai-run") or s.get("version").int(u32) != 1) return error.BadFile;
        const old = s.get("settings");
        const info = @typeInfo(Settings).@"struct";
        inline for (info.field_names, info.field_types) |name, X| {
            const v = old.get(name);
            @field(r.settings, name) = switch (X) {
                bool => v.boolean() orelse return error.BadFile,
                f64 => v.float() orelse return error.BadFile,
                else => v.int(X) orelse return error.BadFile,
            };
        }
        const was = r.settings;
        if (settings) |new| {
            r.settings = new;
            r.settings.seed = was.seed;
            r.settings.rows = was.rows;
        }
        inline for (.{ "next", "kept", "dropped", "failed", "tokens_in", "tokens_out", "spent_ms", "rows_bytes", "covered" }) |k| @field(r, k) = s.get(k).int(u64) orelse return error.BadFile;
        r.cost = s.get("cost").float() orelse return error.BadFile;
        const print = s.get("print").int(u64) orelse return error.BadFile;
        if (print != if (feed) |f| f.print >> 1 else 0) return error.SourceChanged;
        const total = s.get("total").int(u64) orelse return error.BadFile;
        var it = s.get("steps").items();
        for (r.counts[0..r.recipe.n], r.reasons[0..r.recipe.n]) |*c, *last| {
            const x = it.next() orelse return error.BadFile;
            inline for (.{ "done", "dropped", "failed", "again", "tokens_in", "tokens_out" }) |k| @field(c, k) = x.get(k).int(u64) orelse return error.BadFile;
            c.cost = x.get("cost").float() orelse return error.BadFile;
            // (older runs do not have it)
            var room: [160]u8 = undefined;
            if (x.get("why").escaped()) |e| if (json.unescape(e, &room)) |t| {
                last.* = .fail("{s}", .{t});
            };
        }
        r.base = r.counts;
        try r.prepare(issues, report);
        if (r.total != total) return error.SourceChanged;
        try r.prepareText();
        try r.openFiles();
        if (try r.fileLength(&r.rows_file) < r.rows_bytes) return error.BadFile;
        // What a crash left half written behind the last whole block.
        r.rows_file.truncate(r.rows_bytes) catch return error.WriteFailed;
    }

    fn reset(r: *Runner, mem: Memory, folder: []const u8, engines: Engines, feed: ?Feed) Error!void {
        r.* = std.mem.zeroInit(Runner, .{ .mem = mem, .recipe = @as(Recipe, .{ .mem = mem.recipe }), .engines = engines, .settings = Settings{}, .feed = feed, .log = @as(?Log, null), .keep = @as(rows.Arena, .{ .buf = mem.text }), .rows_file = db_file.File{}, .answers = db_file.File{}, .mutex = worker.Mutex{}, .cancel = Cancel{}, .hold = std.atomic.Value(bool).init(false), .status = Status.ready, .why = checks.Verdict{}, .turn = std.atomic.Value(u32).init(0) });
        r.recipe.init(mem.recipe);
        if (folder.len > r.folder_buf.len) return error.PathTooLong;
        @memcpy(r.folder_buf[0..folder.len], folder);
        r.folder_len = folder.len;
        const each = mem.rows.len / mem.slots.len;
        for (mem.slots, 0..) |*s, i| s.* = .{ .buf = mem.rows[i * each ..][0..each] };
        const room = mem.lane_text.len / mem.lanes.len;
        for (mem.lanes, 0..) |*l, i| {
            const t = mem.lane_text[i * room ..][0..room];
            l.* = .{ .runner = r, .text = t[0 .. room / 2], .answer = t[room / 2 ..][0 .. room / 4], .value = t[room / 2 + room / 4 ..] };
        }
    }

    /// Checks, order, and how many rows.
    fn prepare(r: *Runner, issues: []validate.Issue, report: *validate.Report) Error!void {
        var room: [400]u8 = undefined;
        var work: recipe.Work = .{ .links = r.mem.links, .arena = .{ .buf = r.mem.lane_text } };
        report.* = try validate.validate(&r.recipe, r.engines.have(&room), &work, issues);
        if (report.faults > 0) return error.NotReady;
        work.arena.len = 0;
        const links = try r.recipe.links(&work.arena, work.links);
        const got = recipe.order(r.recipe.n, links, &r.order);
        r.n_order = got.list.len;

        const src = r.recipe.source() orelse {
            r.total = if (r.settings.rows == 0) 1 else r.settings.rows;
            r.feed = null;
            return;
        };
        const feed = r.feed orelse return error.NoSource;
        var from: u64 = 0;
        var to = feed.total;
        const select = r.recipe.get(src, "select");
        if (select.is("range")) {
            from = @min(to, r.recipe.integer(src, "first"));
            to = @min(to, r.recipe.integer(src, "last") + 1);
        } else if (select.is("part")) {
            const n = r.recipe.integer(src, "parts");
            const k = r.recipe.integer(src, "part");
            from = @intCast(@as(u128, feed.total) * (k - 1) / n);
            to = @intCast(@as(u128, feed.total) * k / n);
        }
        if (to <= from) return error.NoRows;
        r.first = from;
        r.picked = to - from;
        r.total = if (r.settings.rows == 0) r.picked else r.settings.rows;
    }

    /// Names that stay for the run. After `mem.text` was used for files.
    fn prepareText(r: *Runner) Error!void {
        r.keep.len = 0;
        r.n_hidden = 0;
        const shape = for (r.recipe.all(), 0..) |*s, i| {
            if (s.kind == .shape) break i;
        } else null;
        if (r.recipe.source()) |src| try r.hide(r.recipe.get(src, "drop"));
        if (shape) |i| try r.hide(r.recipe.get(i, "drop"));
        for (r.recipe.all(), 0..) |*s, i| if (s.kind.makesColumn() and r.recipe.flag(i, "hide")) {
            if (r.n_hidden == r.hidden.len) return error.TextFull;
            r.hidden[r.n_hidden] = s.name();
            r.n_hidden += 1;
        };
    }
    fn hide(r: *Runner, list: Value) Error!void {
        var it = list.items();
        while (it.next()) |v| {
            if (r.n_hidden == r.hidden.len) return error.TextFull;
            r.hidden[r.n_hidden] = try r.keep.string(v);
            r.n_hidden += 1;
        }
    }

    fn path(r: *const Runner, out: *[sys.path_max]u8, name: []const u8) sys.Error![]const u8 {
        return sys.join(out, r.folder_buf[0..r.folder_len], name);
    }
    fn openFiles(r: *Runner) Error!void {
        var b: [sys.path_max]u8 = undefined;
        var n: sys.PathBuf = undefined;
        // (the files allow one writer: two runners never share a folder)
        r.rows_file = db_file.File.open(try sys.native(try r.path(&b, "rows.jsonl"), &n)) catch |err| return if (err == error.Busy) error.Busy else error.WriteFailed;
        errdefer r.close();
        r.answers = db_file.File.open(try sys.native(try r.path(&b, "answers.jsonl"), &n)) catch |err| return if (err == error.Busy) error.Busy else error.WriteFailed;
        r.answers_len = try r.fileLength(&r.answers);
    }
    fn fileLength(_: *Runner, f: *db_file.File) Error!u64 {
        return f.length() catch error.WriteFailed;
    }
    /// After `run` returned.
    pub fn close(r: *Runner) void {
        r.rows_file.close();
        r.answers.close();
        r.rows_file = .{};
        r.answers = .{};
    }

    // ── Control, from any thread ────────────────────────────────────────────

    /// Requests on their way are still answered; no new ones start.
    pub fn pause(r: *Runner, on: bool) void {
        r.hold.store(on, .release);
        r.mutex.lock();
        defer r.mutex.unlock();
        if (r.status == .running and on) r.status = .paused;
        if (r.status == .paused and !on) r.status = .running;
    }
    /// Finished rows and answers are kept.
    pub fn stop(r: *Runner) void {
        r.finishEarly(.cancelled, .{});
    }
    fn finishEarly(r: *Runner, how: Status, why: checks.Verdict) void {
        r.mutex.lock();
        defer r.mutex.unlock();
        if (r.ending != null or r.status.over()) return;
        r.ending = how;
        r.why = why;
        if (r.status != .ready) r.status = .stopping;
        // Limits let requests on their way come back; they are paid for.
        if (how == .cancelled) r.cancel.request();
    }

    pub fn snapshot(r: *Runner) Progress {
        r.mutex.lock();
        defer r.mutex.unlock();
        const now = r.spent_ms + if (r.started_ms > 0) sys.monotonicMs() - r.started_ms else 0;
        const block: f64 = @floatFromInt(r.used);
        const in_step: f64 = if (r.step_of == 0) 0 else @as(f64, @floatFromInt(r.step_done)) / @as(f64, @floatFromInt(r.step_of));
        const in_block: f64 = if (r.n_order == 0) 0 else (@as(f64, @floatFromInt(r.stage)) + in_step) / @as(f64, @floatFromInt(r.n_order));
        const at = @as(f64, @floatFromInt(r.next)) + block * @min(1, in_block);
        const total: f64 = @floatFromInt(@max(1, r.total));
        const ms: f64 = @floatFromInt(now - r.spent_ms);
        const made = at - @as(f64, @floatFromInt(r.first_next));
        var p: Progress = .{
            .status = r.status,
            .total = r.total,
            .done = r.next,
            .kept = r.kept,
            .dropped = r.dropped,
            .failed = r.failed,
            .step = r.step,
            .step_done = r.step_done,
            .step_of = r.step_of,
            .tokens_in = r.tokens_in,
            .tokens_out = r.tokens_out,
            .cost = r.cost,
            .elapsed_ms = now,
            .left_ms = if (r.status.over()) 0 else if (made > 0 and ms > 1000) @trunc(@min(1e15, ms / made * (total - at))) else null,
            .rows_per_minute = if (ms > 0) made / ms * 60_000 else 0,
            .part = @min(1, at / total),
        };
        p.text_len = r.why.len;
        @memcpy(p.text_buf[0..p.text_len], r.why.text());
        return p;
    }
    pub fn stepCount(r: *Runner, i: usize) StepCount {
        r.mutex.lock();
        defer r.mutex.unlock();
        return r.counts[i];
    }
    pub const Peek = struct { row: u64, alive: bool, text: []const u8 };
    /// A row of the block at work, as far as it is. Null: no such row.
    pub fn peek(r: *Runner, i: usize, out: []u8) error{TextFull}!?Peek {
        r.mutex.lock();
        defer r.mutex.unlock();
        if (i >= r.used) return null;
        const s = &r.mem.slots[i];
        if (s.len > out.len) return error.TextFull;
        @memcpy(out[0..s.len], s.text());
        return .{ .row = s.row, .alive = s.state == .alive, .text = out[0..s.len] };
    }

    fn say(r: *Runner, bad: bool, step: ?u16, comptime fmt: []const u8, args: anytype) void {
        const l = r.log orelse return;
        var b: [400]u8 = undefined;
        var w: std.Io.Writer = .fixed(&b);
        w.print(fmt, args) catch {};
        l.line(l.ctx, bad, step, rows.cut(w.buffered(), b.len));
    }

    // ── The run ─────────────────────────────────────────────────────────────

    /// Blocks until the run ends; belongs on a thread of its own.
    pub fn run(r: *Runner) Status {
        r.mutex.lock();
        r.started_ms = @max(1, sys.monotonicMs());
        r.first_next = r.next;
        if (r.ending == null) r.status = if (r.hold.load(.acquire)) .paused else .running;
        r.mutex.unlock();
        r.say(false, null, "The run starts at row {d} of {d}.", .{ r.next + 1, r.total });
        r.workRow() catch |err| r.finishEarly(.failed, .fail("{s}", .{explain(err)}));
        r.mutex.lock();
        const end = r.ending orelse .done;
        r.spent_ms += sys.monotonicMs() -| r.started_ms;
        r.started_ms = 0;
        r.step = null;
        r.stage = 0;
        r.step_of = 0;
        r.used = if (end == .done) 0 else r.used;
        r.mutex.unlock();
        // (when the old answers were not read yet, what was true stays true)
        r.saveState(end, if (r.answers_len > 0) r.covered else r.answers.length() catch 0) catch {};
        r.mutex.lock();
        r.status = end;
        r.mutex.unlock();
        if (end == .done) r.say(false, null, "Finished: {d} rows kept, {d} left out.", .{ r.kept, r.dropped + r.failed }) else r.say(end == .failed, null, "Stopped at row {d}. {s}", .{ r.next + 1, r.why.text() });
        return end;
    }

    fn ended(r: *Runner) bool {
        r.mutex.lock();
        defer r.mutex.unlock();
        return r.ending != null;
    }
    /// False: the run ends. Waits while it is paused, and looks at limits.
    fn goOn(r: *Runner) bool {
        while (true) {
            if (r.ended()) return false;
            if (!r.hold.load(.acquire)) break;
            worker.sleepMicroseconds(20_000);
        }
        r.mutex.lock();
        const s = &r.settings;
        const tokens = r.tokens_in + r.tokens_out;
        const cost = r.cost;
        const ms = r.spent_ms + (sys.monotonicMs() -| r.started_ms);
        r.mutex.unlock();
        if (s.max_tokens > 0 and tokens >= s.max_tokens) {
            r.finishEarly(.limited, .fail("The limit of {d} tokens is reached.", .{s.max_tokens}));
        } else if (s.max_cost > 0 and cost >= s.max_cost) {
            r.finishEarly(.limited, .fail("The cost limit of {d} is reached.", .{s.max_cost}));
        } else if (s.max_minutes > 0 and @as(f64, @floatFromInt(ms)) >= s.max_minutes * 60_000) {
            r.finishEarly(.limited, .fail("The time limit of {d} minutes is reached.", .{s.max_minutes}));
        } else return true;
        return false;
    }

    fn workRow(r: *Runner) Error!void {
        const most = if (r.settings.block == 0) r.mem.slots.len else @min(r.mem.slots.len, r.settings.block);
        while (r.next < r.total) {
            if (!r.goOn()) return;
            const n: usize = @intCast(@min(most, r.total - r.next));
            r.mutex.lock();
            r.used = 0;
            r.stage = 0;
            r.step_done = 0;
            r.step_of = 0;
            r.mutex.unlock();
            for (r.mem.slots[0..n], 0..) |*s, k| r.fill(s, r.next + k);
            r.mutex.lock();
            r.used = n;
            r.mutex.unlock();
            if (r.answers_len > 0) try r.recall();
            for (r.order[0..r.n_order], 0..) |i, stage| {
                if (!r.goOn()) return;
                r.mutex.lock();
                r.stage = stage;
                r.step = i;
                r.step_done = 0;
                r.step_of = 0;
                for (r.mem.slots[0..n]) |*s| r.step_of += @intFromBool(s.state == .alive);
                r.mutex.unlock();
                try r.doStep(i);
                if (r.ended()) return;
            }
            try r.finishBlock(n);
        }
    }

    fn fill(r: *Runner, s: *Slot, row: u64) void {
        s.row = row;
        s.why = .{};
        s.state = .alive;
        s.len = 2;
        s.buf[0..2].* = "{}".*;
        const feed = r.feed orelse return;
        const src = r.recipe.source().?;
        const at = row % r.picked;
        const order: ops.Order = if (r.recipe.get(src, "order").is("shuffled")) .init(r.picked, r.settings.seed) else .plain;
        // (the last byte stays free, so that a column can always say it does not fit)
        const got = feed.read(feed.ctx, r.first + order.at(at), s.buf[0 .. s.buf.len - 1]) catch |err| {
            r.leaveOut(s, @intCast(src), .failed, .fail("Row {d} of the source {s}", .{ r.first + order.at(at) + 1, if (err == error.TooLarge) "is too large." else "could not be read." }));
            return;
        };
        if (got.ptr != s.buf.ptr) std.mem.copyForwards(u8, s.buf[0..got.len], got);
        s.len = rows.pack(s.buf[0..got.len]).len;
    }

    /// Answers of this block from before a stop.
    fn recall(r: *Runner) Error!void {
        const buf = r.mem.lane_text;
        var at: u64 = 0;
        var good: u64 = 0;
        while (true) {
            const n = r.answers.readAt(at, buf) catch return error.WriteFailed;
            if (n == 0) break;
            var from: usize = 0;
            while (std.mem.findScalarPos(u8, buf[0..n], from, '\n')) |first| {
                const start = at + from;
                const e = entryEnd(buf[0..n], from, first);
                const line: Value = .{ .raw = rows.pack(buf[from..e]) };
                from = e + 1;
                good = at + from;
                if (!rows.valid(line.raw)) continue;
                const row = line.get("r").int(u64) orelse continue;
                if (row < r.next or row >= r.next + r.used) continue;
                const i = r.recipe.find(line.get("s").escaped() orelse continue) orelse continue;
                const s = &r.mem.slots[@intCast(row - r.next)];
                const usage = .{ line.get("i").int(u64) orelse 0, line.get("o").int(u64) orelse 0, line.get("$").float() orelse 0 };
                if (start >= r.covered) r.count(i, usage[0], usage[1], usage[2]);
                if (s.state != .alive or rows.get(s.text(), r.recipe.all()[i].name()).kind() != .missing) continue;
                if (line.get("c").kind() == .object) r.addColumns(s, @intCast(i), line.get("c").raw);
            }
            if (from == 0) break; // half a line at the end
            at += from;
        }
        if (good != r.answers_len) r.answers.truncate(good) catch return error.WriteFailed;
        r.answers_len = 0; // read once; the file goes on growing
    }

    /// Where the answer that begins at `from` ends. It is one line; those of
    /// older versions could have line breaks inside. `first`: the first one.
    fn entryEnd(buf: []const u8, from: usize, first: usize) usize {
        const opening = "{\"r\":";
        if (!std.mem.startsWith(u8, buf[from..first], opening) or rows.valid(buf[from..first])) return first;
        var at = first;
        while (!std.mem.startsWith(u8, buf[at + 1 ..], opening)) {
            at = std.mem.findScalarPos(u8, buf, at + 1, '\n') orelse return first;
            if (buf[at - 1] == '}' and rows.valid(buf[from..at])) return at;
        }
        return first;
    }

    fn finishBlock(r: *Runner, n: usize) Error!void {
        const l = &r.mem.lanes[0];
        var bytes: u64 = 0;
        var kept: u64 = 0;
        for (r.mem.slots[0..n]) |*s| {
            if (s.state != .alive) continue;
            const row = r.shaped(s, l) orelse continue;
            r.rows_file.appendAll(row) catch return error.WriteFailed;
            r.rows_file.appendAll("\n") catch return error.WriteFailed;
            bytes += row.len + 1;
            kept += 1;
        }
        r.rows_file.sync() catch return error.WriteFailed;
        r.mutex.lock();
        for (r.mem.slots[0..n]) |*s| {
            r.dropped += @intFromBool(s.state == .dropped);
            r.failed += @intFromBool(s.state == .failed);
        }
        r.base = r.counts;
        r.kept += kept;
        r.rows_bytes += bytes;
        r.next += n;
        r.used = 0;
        r.stage = 0;
        r.step_done = 0;
        r.mutex.unlock();
        try r.saveState(.running, 0);
        // Only now the answers are not needed any more.
        r.answers.truncate(0) catch return error.WriteFailed;
    }

    fn columnsOf(r: *Runner, w: *json.Writer, s: *Slot, step: ?u16) void {
        var it = (Value{ .raw = s.text() }).members();
        next: while (it.next()) |m| {
            if (r.maker(m.key) != step) continue;
            for (r.hidden[0..r.n_hidden]) |h| if (rows.keyIs(m.key, h)) continue :next;
            rows.rawField(w, m.key, m.value.raw);
        }
    }
    /// The step that a column comes from; null: the source.
    fn maker(r: *const Runner, key: []const u8) ?u16 {
        for (r.recipe.all(), 0..) |*x, i| {
            if (!x.kind.makesColumn() or !std.mem.startsWith(u8, key, x.name())) continue;
            const rest_ = key[x.name().len..];
            if (rest_.len == 0) return @intCast(i);
            if (x.kind.isAi() and ((std.mem.eql(u8, rest_, "_trace") and !r.recipe.get(i, "trace").is("none")) or (std.mem.eql(u8, rest_, "_reasoning") and r.recipe.flag(i, "reasoning")))) return @intCast(i);
        }
        return null;
    }
    /// The row as it is written. Null: it was left out.
    fn shaped(r: *Runner, s: *Slot, l: *Lane) ?[]const u8 {
        const shape = for (r.recipe.all(), 0..) |*x, i| {
            if (x.kind == .shape) break i;
        } else null;
        var w = json.Writer.init(l.value);
        if (shape) |i| {
            var a: rows.Arena = .{ .buf = l.text };
            const layout = r.recipe.text(i, "layout", &a) catch "";
            var it = (Value{ .raw = std.mem.trim(u8, layout, " \r\n\t") }).members();
            if (it.next() != null) {
                var p: template.Problem = .{};
                var look: Look = .{ .r = r, .s = s };
                laid(&w, .{ .raw = std.mem.trim(u8, layout, " \r\n\t") }, look.lookup(), &a, l.answer, &p) catch |err| {
                    r.leaveOut(s, @intCast(i), .failed, .fail("The final shape: {s}", .{if (err == error.Bad) p.text else "the row is too long."}));
                    return null;
                };
                if (!w.overflow) {
                    r.countDone(i);
                    return rows.pack(w.buf[0..w.len]);
                }
            }
            if (!w.overflow) r.countDone(i);
        }
        if (w.len == 0) {
            // The source's columns, then those of each step: the same order
            // also after a stop, when some answers were there before.
            w.beginObject();
            r.columnsOf(&w, s, null);
            for (r.order[0..r.n_order]) |k| r.columnsOf(&w, s, k);
            w.endObject();
        }
        if (w.overflow) {
            r.leaveOut(s, @intCast(shape orelse 0), .failed, .fail("The row is too long.", .{}));
            return null;
        }
        return rows.pack(w.buf[0..w.len]);
    }

    fn saveState(r: *Runner, status: Status, covered: u64) Error!void {
        var small: [8 << 10]u8 = undefined;
        const spare = r.mem.lanes[0].text;
        var w = json.Writer.init(if (spare.len > small.len) spare else &small);
        r.mutex.lock();
        w.beginObject();
        w.field("format", "sbai-run");
        w.key("version");
        w.int(1);
        w.field("status", @tagName(status));
        w.field("message", r.why.text());
        inline for (.{ "total", "next", "kept", "dropped", "failed", "tokens_in", "tokens_out", "rows_bytes" }) |k| {
            w.key(k);
            w.int(@intCast(@field(r, k)));
        }
        w.key("spent_ms");
        w.int(@intCast(r.spent_ms + if (r.started_ms > 0) sys.monotonicMs() - r.started_ms else 0));
        number(&w, "cost", r.cost);
        w.key("covered");
        w.int(@intCast(covered));
        w.key("print");
        w.int(if (r.feed) |f| @intCast(f.print >> 1) else 0);
        w.key("settings");
        w.beginObject();
        const info = @typeInfo(Settings).@"struct";
        inline for (info.field_names, info.field_types) |name, X| {
            const v = @field(r.settings, name);
            switch (X) {
                bool => {
                    w.key(name);
                    w.boolean(v);
                },
                f64 => number(&w, name, v),
                else => {
                    w.key(name);
                    w.int(@intCast(v));
                },
            }
        }
        w.endObject();
        w.key("steps");
        w.beginArray();
        for (r.recipe.all(), r.counts[0..r.recipe.n], r.base[0..r.recipe.n], r.reasons[0..r.recipe.n]) |*s, c, whole, *last| {
            w.beginObject();
            w.field("name", s.name());
            if (last.len > 0) w.field("why", last.text());
            inline for (.{ "done", "dropped", "failed" }) |k| {
                w.key(k);
                w.int(@intCast(@field(whole, k)));
            }
            inline for (.{ "again", "tokens_in", "tokens_out" }) |k| {
                w.key(k);
                w.int(@intCast(@field(c, k)));
            }
            number(&w, "cost", c.cost);
            w.endObject();
        }
        w.endArray();
        w.endObject();
        r.mutex.unlock();
        if (w.overflow) return error.TextFull;
        var b: [sys.path_max]u8 = undefined;
        try sys.writeFileAtomic(try r.path(&b, "run.json"), w.bytes());
    }

    // ── Rows ────────────────────────────────────────────────────────────────

    /// `columns`: a JSON object whose members join the row, packed.
    fn addColumns(r: *Runner, s: *Slot, i: u16, columns: []const u8) void {
        const in = std.mem.trim(u8, columns, " ");
        const inner = in[1 .. in.len - 1];
        r.mutex.lock();
        const first = s.len == 2;
        const need = inner.len + @intFromBool(!first);
        const fits = need <= s.buf.len - s.len;
        if (fits) {
            var at = s.len - 1;
            if (!first) {
                s.buf[at] = ',';
                at += 1;
            }
            @memcpy(s.buf[at..][0..inner.len], inner);
            s.buf[at + inner.len] = '}';
            s.len = at + inner.len + 1;
            r.counts[i].done += 1;
        }
        r.mutex.unlock();
        if (!fits) r.leaveOut(s, i, .failed, .fail("The row is too long.", .{}));
    }
    fn countDone(r: *Runner, i: usize) void {
        r.mutex.lock();
        defer r.mutex.unlock();
        r.counts[i].done += 1;
    }
    fn count(r: *Runner, i: usize, in: u64, out: u64, cost: f64) void {
        r.mutex.lock();
        defer r.mutex.unlock();
        const c = &r.counts[i];
        c.tokens_in += in;
        c.tokens_out += out;
        c.cost += cost;
        r.tokens_in += in;
        r.tokens_out += out;
        r.cost += cost;
    }
    fn leaveOut(r: *Runner, s: *Slot, i: u16, how: State, why: checks.Verdict) void {
        r.mutex.lock();
        s.state = how;
        s.why = why;
        s.why_step = i;
        r.reasons[i] = why;
        if (how == .failed) r.counts[i].failed += 1 else r.counts[i].dropped += 1;
        r.mutex.unlock();
        r.say(how == .failed, i, "Row {d} left out: {s}", .{ s.row + 1, why.text() });
    }
    fn tick(r: *Runner) void {
        r.mutex.lock();
        defer r.mutex.unlock();
        r.step_done += 1;
    }

    const Look = struct {
        r: *const Runner,
        s: *const Slot,
        fn lookup(l: *const Look) template.Lookup {
            return .{ .ctx = @ptrCast(@constCast(l)), .get = get };
        }
        fn get(ctx: *anyopaque, name: []const u8) ?Value {
            const l: *const Look = @ptrCast(@alignCast(ctx));
            const v = rows.get(l.s.text(), name);
            if (v.kind() != .missing) return v;
            // A column that only some rows have is empty in the others.
            return if (l.r.recipe.isColumn(name)) .{ .raw = "null" } else null;
        }
    };

    // ── Steps ───────────────────────────────────────────────────────────────

    fn doStep(r: *Runner, i: u16) Error!void {
        const kind = r.recipe.all()[i].kind;
        const slots = r.mem.slots[0..r.used];
        switch (kind) {
            .provider, .model, .tools, .note, .shape => {},
            .source_hub, .source_file, .source_documents, .source_github => for (slots) |*s| if (s.state == .alive) {
                r.countDone(i);
                r.tick();
            },
            .ai_text, .ai_data, .ai_code, .ai_score, .ai_image => try r.doAi(i),
            .check_python => r.doPython(i),
            .check_sql, .check_json, .check_markdown => for (slots) |*s| if (s.state == .alive) {
                r.checkOne(i, kind, s);
                r.tick();
            },
            .check_js => r.doJavaScript(i),
            else => for (slots) |*s| if (s.state == .alive) {
                r.make(i, kind, s);
                r.tick();
            },
        }
    }

    /// A field by chance or by formula.
    fn make(r: *Runner, i: u16, kind: steps.Kind, s: *Slot) void {
        const l = &r.mem.lanes[0];
        var a: rows.Arena = .{ .buf = l.text };
        var w = json.Writer.init(l.value);
        const look: Look = .{ .r = r, .s = s };
        w.beginObject();
        w.key(r.recipe.all()[i].name());
        if (kind == .formula) {
            var p: template.Problem = .{};
            r.formula(i, look.lookup(), &a, l.answer, &w, &p) catch |err| return r.leaveOut(s, i, .failed, switch (err) {
                error.Bad => .fail("{s}", .{p.text}),
                error.TextFull => .fail("The text is too long.", .{}),
                error.TooMuchWork => .fail("The formula takes too long.", .{}),
            });
        } else {
            var why: []const u8 = "";
            sample.value(&r.recipe, i, r.settings.seed, s.row, look.lookup(), &a, &w, &why) catch |err| return r.leaveOut(s, i, .failed, .fail("{s}", .{if (err == error.Failed) why else "The text is too long."}));
        }
        w.endObject();
        if (w.overflow) return r.leaveOut(s, i, .failed, .fail("The value is too long.", .{}));
        r.addColumns(s, i, rows.pack(w.buf[0..w.len]));
    }

    fn formula(r: *Runner, i: u16, look: template.Lookup, a: *rows.Arena, out: []u8, w: *json.Writer, p: *template.Problem) template.Error!void {
        const text = try r.recipe.text(i, "text", a);
        const want = r.recipe.get(i, "result");
        const got = try template.render(text, look, a, out, p);
        if (want.is("text")) return w.string(got);
        const t = std.mem.trim(u8, got, " \t\r\n");
        if (want.is("yes_no")) {
            const yes = for ([_][]const u8{ "true", "yes", "1" }) |x| {
                if (std.ascii.eqlIgnoreCase(t, x)) break true;
            } else false;
            const no = for ([_][]const u8{ "false", "no", "0", "" }) |x| {
                if (std.ascii.eqlIgnoreCase(t, x)) break true;
            } else false;
            if (!yes and !no) return wrong(p, "The result is neither yes nor no.");
            return w.boolean(yes);
        }
        const x = std.fmt.parseFloat(f64, t) catch return wrong(p, "The result is not a number.");
        if (!std.math.isFinite(x)) return wrong(p, "The result is not a number.");
        if (want.is("integer")) {
            if (@abs(x) > 9e15) return wrong(p, "The number is too large.");
            return w.int(@as(i64, @round(x)));
        }
        var b: [420]u8 = undefined;
        w.raw(rows.float(&b, x));
    }
    fn wrong(p: *template.Problem, text: []const u8) template.Error {
        p.* = .{ .text = text };
        return error.Bad;
    }

    fn checked(r: *Runner, i: u16, s: *const Slot) Value {
        const t = r.recipe.target(i, "target").?;
        return rows.get(s.text(), r.recipe.all()[t].name());
    }
    fn verdict(r: *Runner, i: u16, s: *Slot, v: checks.Verdict) void {
        if (v.ok) r.countDone(i) else r.leaveOut(s, i, .dropped, v);
    }
    fn checkOne(r: *Runner, i: u16, kind: steps.Kind, s: *Slot) void {
        var a: rows.Arena = .{ .buf = r.mem.lanes[0].text };
        const v = r.checked(i, s);
        const text = rows.plain(v, &a) catch return r.verdict(i, s, .fail("The text is too long to check.", .{}));
        r.verdict(i, s, switch (kind) {
            .check_json => if (rows.valid(std.mem.trim(u8, text, " \t\r\n"))) .{} else .fail("This is not valid JSON.", .{}),
            .check_markdown => checks.markdown(text),
            else => blk: {
                const t = r.recipe.target(i, "target").?;
                const language = r.recipe.get(t, "language").escaped() orelse "sql:ansi";
                break :blk checks.sql(text, language[@min(language.len, 4)..]);
            },
        });
    }
    fn doJavaScript(r: *Runner, i: u16) void {
        const slots = r.mem.slots[0..r.used];
        const there = checks.JavaScript.open();
        defer if (there) checks.JavaScript.close();
        const form = r.recipe.get(i, "form").escaped() orelse "auto";
        const typed = if (r.recipe.target(i, "target")) |t| r.recipe.get(t, "language").is("typescript") else false;
        for (slots) |*s| if (s.state == .alive) {
            if (!r.goOn()) return;
            defer r.tick();
            if (!there) {
                r.leaveOut(s, i, .failed, .fail("There is not enough memory to check this code.", .{}));
                continue;
            }
            const l = &r.mem.lanes[0];
            var a: rows.Arena = .{ .buf = l.text };
            const text = rows.plain(r.checked(i, s), &a) catch {
                r.verdict(i, s, .fail("The text is too long to check.", .{}));
                continue;
            };
            r.verdict(i, s, checks.JavaScript.check(text, form, if (typed) .typescript else .javascript));
        };
    }
    fn doPython(r: *Runner, i: u16) void {
        const most: usize = @intCast(@min(64, r.recipe.integer(i, "batch")));
        var codes: [64][]const u8 = undefined;
        var whose: [64]*Slot = undefined;
        var found: [64]checks.Verdict = undefined;
        var n: usize = 0;
        for (r.mem.slots[0..r.used], 1..) |*s, k| {
            if (s.state == .alive) {
                const v = r.checked(i, s);
                codes[n] = if (v.kind() == .string) v.raw else "\"\"";
                whose[n] = s;
                n += 1;
            }
            if (n == 0 or (n < most and k < r.used)) continue;
            if (!r.goOn()) return;
            var note: []const u8 = "";
            // Together, or one by one when together it did not work.
            if (r.engines.python.?.check(codes[0..n], found[0..n], &r.cancel, &note)) {
                for (whose[0..n], found[0..n]) |x, v| r.verdict(i, x, v);
            } else for (whose[0..n], codes[0..n]) |x, *code| {
                if (r.ended()) return;
                if (r.engines.python.?.check(code[0..1], found[0..1], &r.cancel, &note)) r.verdict(i, x, found[0]) else if (!r.ended()) r.leaveOut(x, i, .failed, .fail("{s}", .{note}));
            }
            for (0..n) |_| r.tick();
            n = 0;
        }
    }

    // ── Models ──────────────────────────────────────────────────────────────

    fn doAi(r: *Runner, i: u16) Error!void {
        const model = r.recipe.target(i, "model").?;
        if (r.recipe.all()[i].kind == .ai_image) {
            var b: [sys.path_max]u8 = undefined;
            try sys.makeDirs(try r.path(&b, "images"));
        } else if (r.recipe.target(i, "tools")) |t| if (r.tools[t] == null) {
            const e = r.engines.tools.?;
            const got = e.list(e.ctx, r.recipe.settings(t), &r.cancel, r.keep.buf[r.keep.len..]);
            if (!got.ok) return r.finishEarly(.failed, .fail("{s}: {s}", .{ r.recipe.all()[t].name(), got.text }));
            // It was written where it is kept.
            const room = r.keep.buf[r.keep.len..];
            if (got.text.len > room.len) return error.TextFull;
            std.mem.copyForwards(u8, room[0..got.text.len], got.text);
            r.tools[t] = room[0..got.text.len];
            r.keep.len += got.text.len;
        };
        var todo: usize = 0;
        for (r.mem.slots[0..r.used]) |*s| todo += @intFromBool(s.state == .alive and !r.has(i, s));
        for (r.mem.slots[0..r.used]) |*s| if (s.state == .alive and r.has(i, s)) r.tick();
        const wish: u64 = if (r.settings.at_once > 0) r.settings.at_once else r.recipe.integer(model, "parallel");
        const n: usize = @intCast(@min(wish, r.mem.lanes.len, todo));
        r.turn.store(0, .release);
        var started: usize = 1;
        while (started < n) : (started += 1) r.mem.lanes[started].thread.start(laneRun, &r.mem.lanes[started]) catch break;
        if (n > 0) laneRun(&r.mem.lanes[0]);
        for (r.mem.lanes[1..started]) |*l| l.thread.join() catch {};
        r.answers.sync() catch return error.WriteFailed;
    }
    fn has(r: *const Runner, i: u16, s: *const Slot) bool {
        return rows.get(s.text(), r.recipe.all()[i].name()).kind() != .missing;
    }
    fn laneRun(raw: ?*anyopaque) void {
        const l: *Lane = @ptrCast(@alignCast(raw.?));
        const r = l.runner;
        const i = r.step.?;
        while (true) {
            const k = r.turn.fetchAdd(1, .acq_rel);
            if (k >= r.used) return;
            const s = &r.mem.slots[k];
            if (s.state != .alive or r.has(i, s)) continue;
            if (!r.goOn()) return;
            r.ask(l, i, s) catch |err| switch (err) {
                error.Ended => return,
                error.TextFull => r.leaveOut(s, i, .failed, .fail("The prompt or the answer is too long.", .{})),
            };
            r.tick();
        }
    }

    const AskError = error{ Ended, TextFull };

    /// One value from a model, with all its tries.
    fn ask(r: *Runner, l: *Lane, i: u16, s: *Slot) AskError!void {
        const rec = &r.recipe;
        const kind = rec.all()[i].kind;
        const m = rec.target(i, "model").?;
        const e = (if (kind == .ai_image) r.engines.picture else r.engines.text).?;
        const look: Look = .{ .r = r, .s = s };
        var a: rows.Arena = .{ .buf = l.text };
        var p: template.Problem = .{};
        var texts: [2][]const u8 = .{ "", "" };
        for ([_][]const u8{ "system", "prompt" }, &texts) |key, *t| {
            if (kind == .ai_image and key[0] == 's') continue;
            const from = try rec.text(i, key, &a);
            const got = template.render(from, look.lookup(), &a, l.value, &p) catch |err| return if (err == error.TextFull) error.TextFull else r.leaveOut(s, i, .failed, .fail("{s}: {s}", .{ rec.all()[i].kind.info().field(key).?.label, if (err == error.Bad) p.text else "The text takes too long." }));
            t.* = try a.add(got);
        }
        var form: []const u8 = "";
        if (kind == .ai_data) form = try rec.text(i, "form", &a);
        if (kind == .ai_score) form = try scoreForm(rec.get(i, "rubrics"), &a);
        const system = try r.instructions(i, kind, texts[0], form, &a);
        const picture = if (kind == .ai_image) "" else (pictureOf(rec, i, s) catch return r.leaveOut(s, i, .failed, .fail("There is no picture in this row that can be used.", .{})));
        const tools: ?usize = if (kind == .ai_image) null else rec.target(i, "tools");
        var file: [sys.path_max]u8 = undefined;
        var short: [recipe.name_max + 40]u8 = undefined;
        const name = std.fmt.bufPrint(&short, "images/{d}-{s}.png", .{ s.row + 1, rec.all()[i].name() }) catch unreachable;
        const save_to = if (kind == .ai_image) r.path(&file, name) catch return error.TextFull else "";
        const start = a.len;
        const prices = .{ rec.number(m, "price_in"), rec.number(m, "price_out") };

        var used: struct { in: u64 = 0, out: u64 = 0, cost: f64 = 0 } = .{};
        var last: checks.Verdict = .{};
        var try_n: u32 = 0;
        while (try_n <= r.settings.retries) : (try_n += 1) {
            if (try_n > 0) {
                r.mutex.lock();
                r.counts[i].again += 1;
                r.mutex.unlock();
            }
            a.len = start;
            var n: usize = 0;
            if (system.len > 0) {
                l.messages[0] = .{ .role = .system, .text = system };
                n = 1;
            }
            l.messages[n] = .{ .role = .user, .text = texts[1] };
            n += 1;
            var turns: u64 = if (tools) |t| rec.integer(t, "turns") else 0;
            var mends = r.settings.corrections;
            var dice: sample.Dice = .init(r.settings.seed, rec.all()[i].name(), s.row);
            dice.state +%= try_n;
            var thoughts: []const u8 = "";
            // One conversation: tools are used and forms mended in it.
            const final: ?[]const u8 = while (true) {
                if (!r.goOn()) return error.Ended;
                const got = e.ask(e.ctx, &.{
                    .provider = rec.settings(rec.target(m, "provider").?),
                    .model = rec.settings(m),
                    .messages = l.messages[0..n],
                    .image = picture,
                    .form = form,
                    .tools = if (turns > 0) r.tools[tools.?].? else "",
                    .seed = dice.next() >> 1,
                    .save_to = save_to,
                    .cancel = &r.cancel,
                }, l.answer);
                const cost = got.cost orelse ((@as(f64, @floatFromInt(got.tokens_in)) * prices[0] + @as(f64, @floatFromInt(got.tokens_out)) * prices[1]) / 1e6);
                used.in += got.tokens_in;
                used.out += got.tokens_out;
                used.cost += cost;
                r.count(i, got.tokens_in, got.tokens_out, cost);
                if (got.loose.len > 0) r.sayLoose(i, got.loose);
                switch (got.end) {
                    .cancelled => {
                        if (r.ended()) return error.Ended;
                        last = .fail("The request was stopped.", .{});
                        break null;
                    },
                    .fatal => {
                        r.finishEarly(.failed, .fail("{s}: {s}", .{ rec.all()[m].name(), got.text }));
                        return error.Ended;
                    },
                    .refused => {
                        r.outcome(false);
                        return r.leaveOut(s, i, .failed, .fail("{s}", .{if (got.text.len > 0) got.text else "The model refused this."}));
                    },
                    .again => {
                        last = .fail("{s}", .{if (got.text.len > 0) got.text else "The model did not answer."});
                        if (try_n < r.settings.retries) r.rest(try_n);
                        break null;
                    },
                    .ok => {},
                }
                thoughts = try a.add(if (got.reasoning.len > 0) got.reasoning else thinking(got.text));
                if (got.calls.len > 0 and turns > 0) {
                    turns -= 1;
                    n = try r.useTools(l, tools.?, got, n, &a);
                    continue;
                }
                const text = try a.add(got.text);
                if (got.cut and form.len > 0) last = .fail("The answer was cut off. Allow longer answers in the model step.", .{}) else {
                    var w = json.Writer.init(l.value);
                    w.beginObject();
                    w.key(rec.all()[i].name());
                    last = r.taken(i, kind, text, form, name, save_to, &w, &a);
                    if (last.ok) {
                        if (n < l.messages.len) {
                            l.messages[n] = .{ .role = .assistant, .text = checks.spoken(text) };
                            n += 1;
                        }
                        r.extras(i, kind, &w, l.messages[0..n], thoughts);
                        w.endObject();
                        if (w.overflow) return error.TextFull;
                        break rows.pack(w.buf[0..w.len]);
                    }
                }
                if (mends == 0 or n + 2 > l.messages.len) break null;
                mends -= 1;
                l.messages[n] = .{ .role = .assistant, .text = text };
                var b: [300]u8 = undefined;
                l.messages[n + 1] = .{ .role = .user, .text = try a.add(std.fmt.bufPrint(&b, "This answer cannot be used: {s} Give the whole answer again, corrected, and nothing else.", .{last.text()}) catch unreachable) };
                n += 2;
            };
            const columns = final orelse {
                r.outcome(false);
                continue;
            };
            r.outcome(true);
            try r.remember(i, s, columns, used.in, used.out, used.cost, &a);
            r.addColumns(s, i, columns);
            return;
        }
        r.leaveOut(s, i, .failed, last);
    }

    /// Once in a run: the model is asked for the form, but not held to it.
    fn sayLoose(r: *Runner, i: u16, why: []const u8) void {
        r.mutex.lock();
        const told = r.loose[i];
        r.loose[i] = true;
        r.mutex.unlock();
        if (!told) r.say(false, i, "{s}: the model is asked for this form, but the engine can not hold it to it: {s}", .{ r.recipe.all()[i].name(), why });
    }

    fn rest(r: *Runner, n: u32) void {
        var left: u64 = @min(30_000, @as(u64, r.settings.wait_ms) << @min(n, 10));
        while (left > 0 and !r.ended()) {
            const part: u64 = @min(left, 20);
            worker.sleepMicroseconds(part * 1000);
            left -= part;
        }
    }
    fn outcome(r: *Runner, ok: bool) void {
        r.mutex.lock();
        const window = std.math.clamp(r.settings.stop_window, 1, r.outcomes.len);
        r.outcomes[@intCast(r.n_outcomes % window)] = ok;
        r.n_outcomes += 1;
        var bad: u32 = 0;
        for (r.outcomes[0..window]) |x| bad += @intFromBool(!x);
        const over = r.settings.stop_early and r.n_outcomes >= window and @as(f64, @floatFromInt(bad)) >= r.settings.stop_rate * @as(f64, @floatFromInt(window));
        r.mutex.unlock();
        if (over) r.finishEarly(.failed, .fail("{d} of the last {d} answers failed.", .{ bad, window }));
    }

    /// Before the row gets it: an answer is on disk or not there.
    fn remember(r: *Runner, i: u16, s: *const Slot, columns: []const u8, in: u64, out: u64, cost: f64, a: *rows.Arena) AskError!void {
        var w = json.Writer.init(a.buf[a.len..]);
        w.beginObject();
        w.key("r");
        w.int(@intCast(s.row));
        w.field("s", r.recipe.all()[i].name());
        w.key("i");
        w.int(@intCast(in));
        w.key("o");
        w.int(@intCast(out));
        number(&w, "$", cost);
        w.key("c");
        w.raw(columns);
        w.endObject();
        if (w.overflow or w.len == w.buf.len) return error.TextFull;
        w.buf[w.len] = '\n';
        r.mutex.lock();
        const good = if (r.answers.appendAll(w.buf[0 .. w.len + 1])) |_| true else |_| false;
        r.mutex.unlock();
        if (!good) {
            r.finishEarly(.failed, .fail("{s}", .{explain(error.WriteFailed)}));
            return error.Ended;
        }
    }

    fn useTools(r: *Runner, l: *Lane, t: usize, got: Answer, from: usize, a: *rows.Arena) AskError!usize {
        var n = from;
        if (n == l.messages.len) return error.TextFull;
        const calls = try a.add(got.calls);
        l.messages[n] = .{ .role = .assistant, .text = try a.add(got.text), .calls = calls };
        n += 1;
        const e = r.engines.tools.?;
        var it = (Value{ .raw = calls }).items();
        while (it.next()) |c| {
            if (r.ended()) return error.Ended;
            if (n == l.messages.len) return error.TextFull;
            const name = try a.string(c.get("name"));
            const id = try a.string(c.get("id"));
            const arguments = c.get("arguments");
            var text: []const u8 = "There is no tool of this name.";
            if (arguments.kind() != .object) {
                text = "The arguments of the call are not a JSON object.";
            } else if (offered(r.tools[t].?, name)) {
                const answer = e.call(e.ctx, r.recipe.settings(t), name, arguments.raw, &r.cancel, l.value);
                text = answer.text;
                if (r.ended()) return error.Ended;
            }
            // Long results are cut where the model can see it.
            const room = l.text.len / 16;
            const kept = rows.cut(text, room);
            const first = try a.add(kept);
            if (kept.len < text.len) {
                const more = try a.add("\n[The rest was left out.]");
                l.messages[n] = .{ .role = .tool, .text = first.ptr[0 .. first.len + more.len], .id = id, .name = name };
            } else l.messages[n] = .{ .role = .tool, .text = first, .id = id, .name = name };
            n += 1;
        }
        return n;
    }

    /// What the step tells the model besides the user's own words.
    fn instructions(r: *Runner, i: u16, kind: steps.Kind, own: []const u8, form: []const u8, a: *rows.Arena) AskError![]const u8 {
        var w: std.Io.Writer = .fixed(a.buf[a.len..]);
        const gap = if (own.len > 0) "\n\n" else "";
        w.writeAll(own) catch return error.TextFull;
        (switch (kind) {
            .ai_code => blk: {
                const id = r.recipe.get(i, "language");
                const label = for (steps.languages) |x| {
                    if (id.is(x.id)) break x.label;
                } else "code";
                break :blk w.print("{s}Answer with {s} code only, in one code block.", .{ gap, label });
            },
            .ai_score => blk: {
                w.print("{s}Judge by these marks. For each, choose one of its options and give a short reason.", .{gap}) catch break :blk error.WriteFailed;
                var it = r.recipe.get(i, "rubrics").items();
                while (it.next()) |x| {
                    var b: [2000]u8 = undefined;
                    w.print("\n{s}: {s}", .{ x.get("name").escaped() orelse "", json.unescape(x.get("description").escaped() orelse "", &b) orelse "" }) catch break :blk error.WriteFailed;
                    var o = x.get("options").items();
                    while (o.next()) |y| {
                        w.print("\n  {s}: {s}", .{ y.get("value").raw, json.unescape(y.get("meaning").escaped() orelse "", &b) orelse "" }) catch break :blk error.WriteFailed;
                    }
                }
            },
            else => {},
        }) catch return error.TextFull;
        if (form.len > 0) {
            w.print("{s}Answer only with JSON that fits this schema:\n{s}", .{ if (w.end > 0) "\n\n" else "", form }) catch return error.TextFull;
            // Small models read a schema badly: what it wants, in words.
            var it = rows.get(form, "required").items();
            var n: usize = 0;
            while (it.next()) |x| : (n += 1) w.print("{s}{s}", .{ if (n == 0) "\nThe answer is one JSON object. Each of these keys must be in it: " else ", ", x.raw }) catch return error.TextFull;
            if (n > 0) w.writeAll(".") catch return error.TextFull;
        }
        a.len += w.end;
        return w.buffered();
    }

    /// The step's value out of an answer.
    fn taken(r: *Runner, i: u16, kind: steps.Kind, answer: []const u8, form: []const u8, name: []const u8, save_to: []const u8, w: *json.Writer, a: *rows.Arena) checks.Verdict {
        switch (kind) {
            .ai_image => {
                if (!sys.exists(save_to)) return .fail("The model made no picture.", .{});
                w.beginObject();
                w.field("path", name);
                w.endObject();
            },
            .ai_code => {
                const code = checks.codeOf(answer, r.recipe.get(i, "language").escaped() orelse "");
                if (code.len == 0) return .fail("There is no code in the answer.", .{});
                w.string(code);
            },
            .ai_data, .ai_score => {
                const v = checks.jsonOf(answer) orelse return .fail("There is no whole JSON value in the answer.", .{});
                const v2 = checks.fits(form, v, a.buf[a.len..]);
                if (!v2.ok) return v2;
                w.raw(v);
            },
            else => {
                const t = checks.spoken(answer);
                if (t.len == 0) return .fail("The answer is empty.", .{});
                w.string(t);
            },
        }
        return .{};
    }

    fn extras(r: *Runner, i: u16, kind: steps.Kind, w: *json.Writer, all: []const Message, thoughts: []const u8) void {
        if (kind == .ai_image) return;
        var b: [recipe.name_max + 12]u8 = undefined;
        const name = r.recipe.all()[i].name();
        const trace = r.recipe.get(i, "trace");
        if (!trace.is("none")) {
            w.key(std.fmt.bufPrint(&b, "{s}_trace", .{name}) catch unreachable);
            w.beginArray();
            for (if (trace.is("last")) all[all.len - 1 ..] else all) |m| {
                w.beginObject();
                w.field("role", @tagName(m.role));
                w.field("content", m.text);
                if (m.calls.len > 0) {
                    w.key("tool_calls");
                    w.raw(m.calls);
                }
                if (m.name.len > 0) w.field("name", m.name);
                w.endObject();
            }
            w.endArray();
        }
        if (r.recipe.flag(i, "reasoning")) w.field(std.fmt.bufPrint(&b, "{s}_reasoning", .{name}) catch unreachable, thoughts);
    }
};

/// Only what was offered can be called.
fn offered(tools: []const u8, name: []const u8) bool {
    var it = (Value{ .raw = tools }).items();
    while (it.next()) |x| if (x.get("function").get("name").is(name)) return true;
    return false;
}

/// Thoughts that came inside of the answer.
fn thinking(answer: []const u8) []const u8 {
    const t = std.mem.trimStart(u8, answer, " \r\n\t");
    if (!std.mem.startsWith(u8, t, "<think>")) return "";
    const end = std.mem.find(u8, t, "</think>") orelse t.len;
    return std.mem.trim(u8, t[7..end], " \r\n\t");
}

/// The picture column of the source, "" when the step looks at none.
fn pictureOf(r: *const Recipe, i: usize, s: *const Slot) error{None}![]const u8 {
    const column = r.get(i, "image").escaped() orelse "";
    if (column.len == 0) return "";
    var it = (Value{ .raw = s.text() }).members();
    const v = while (it.next()) |m| {
        if (std.mem.eql(u8, m.key, column)) break m.value;
    } else return error.None;
    const data = if (v.kind() == .object) v.get("bytes") else v;
    const e = data.escaped() orelse return error.None;
    // Only what is in the data: addresses are not followed.
    if (!std.mem.startsWith(u8, e, "data:image/") or std.mem.findScalar(u8, e, '\\') != null) return error.None;
    return e;
}

/// {"mark": {"score": one of, "reason": text}}
fn scoreForm(rubrics: Value, a: *rows.Arena) error{TextFull}![]const u8 {
    var w = json.Writer.init(a.buf[a.len..]);
    w.beginObject();
    w.field("type", "object");
    w.key("properties");
    w.beginObject();
    var it = rubrics.items();
    while (it.next()) |x| {
        w.key(x.get("name").escaped() orelse "");
        w.beginObject();
        w.field("type", "object");
        w.key("properties");
        w.beginObject();
        w.key("score");
        w.beginObject();
        w.key("enum");
        w.beginArray();
        var o = x.get("options").items();
        while (o.next()) |y| w.raw(y.get("value").raw);
        w.endArray();
        w.endObject();
        w.key("reason");
        w.raw("{\"type\":\"string\"}");
        w.endObject();
        w.key("required");
        w.raw("[\"score\",\"reason\"]");
        w.endObject();
    }
    w.endObject();
    w.key("required");
    w.beginArray();
    it = rubrics.items();
    while (it.next()) |x| w.raw(x.get("name").raw);
    w.endArray();
    w.endObject();
    if (w.overflow) return error.TextFull;
    a.len += w.len;
    return w.bytes();
}

/// The layout with its fields filled in.
fn laid(w: *json.Writer, v: Value, look: template.Lookup, a: *rows.Arena, room: []u8, p: *template.Problem) template.Error!void {
    switch (v.kind()) {
        .string => {
            const t = try a.string(v);
            if (template.single(t)) |one| return (try template.evaluate(one, look, a, p)).write(w);
            w.string(try template.render(t, look, a, room, p));
        },
        .list => {
            w.beginArray();
            var it = v.items();
            while (it.next()) |x| try laid(w, x, look, a, room, p);
            w.endArray();
        },
        .object => {
            w.beginObject();
            var it = v.members();
            while (it.next()) |m| {
                var b: [256]u8 = undefined;
                w.key(json.unescape(m.key, &b) orelse return error.TextFull);
                try laid(w, m.value, look, a, room, p);
            }
            w.endObject();
        },
        else => w.raw(v.raw),
    }
}

fn number(w: *json.Writer, key: []const u8, x: f64) void {
    var b: [420]u8 = undefined;
    w.key(key);
    w.raw(rows.float(&b, x));
}
