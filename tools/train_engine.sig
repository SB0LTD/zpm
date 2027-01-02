//! Trains a language model, a picture or film model or a voice as sbai's studio asks: `--hello`, or
//! `--run <folder> [--from checkpoints/<step>]`. With `--device card` or
//! `--device processor` it does not choose for itself. With `--wait` it stays
//! after a run that went to its end and takes the next one. More runs with
//! `--with <folder>` learn beside the first, as far as they go together. `--only-result` with
//! `--from` trains nothing: the checkpoint becomes a result, "result-STEP".
//! See sbai/docs/ui/TRAINING.md.
const std = @import("std");
const process = @import("sig_process");
const stdio = @import("engine_stdio");
const train = @import("train");
const Pool = @import("task_pool").Pool;
const speech_coder = @import("train_speech_coder.sig");
const flow_coder = @import("train_flow_coder.sig");

const most_runs = train.together.most;
/// Of the runs of one job.
const Folders = struct {
    room: [most_runs][4096]u8 = undefined,
    lengths: [most_runs]usize = undefined,
    n: usize = 0,

    /// False: it is no name, or there are too many.
    fn add(f: *Folders, name: []const u8) bool {
        if (f.n == most_runs or name.len == 0 or name.len > f.room[0].len) return false;
        // (the name may lie there already)
        std.mem.copyForwards(u8, f.room[f.n][0..name.len], name);
        f.lengths[f.n] = name.len;
        f.n += 1;
        return true;
    }
    fn take(f: *Folders, v: train.json.Value) bool {
        return f.n < most_runs and f.add(v.text(&f.room[f.n]) catch return false);
    }
    fn list(f: *const Folders, out: *[most_runs][]const u8) []const []const u8 {
        for (out[0..f.n], f.room[0..f.n], f.lengths[0..f.n]) |*o, *room, n| o.* = room[0..n];
        return out[0..f.n];
    }
};
const App = struct {
    host: stdio.Host,
    line: [64 << 10]u8 = undefined,
    n: usize = 0,
    wish: train.run.Wish = .go_on,
    /// The same for each of several runs.
    wishes: [most_runs]train.run.Wish = @splat(.go_on),
    broken: bool = false,
    /// What the judge said and nobody has asked for yet.
    scores: [64]struct { id: u64, x: f64 } = undefined,
    scores_n: usize = 0,
    /// The runs to take next.
    next: Folders = .{},
    next_from: ?u64 = null,

    fn say(raw: *anyopaque, text: []const u8) void {
        const a: *App = @ptrCast(@alignCast(raw));
        a.host.write(text) catch return a.lost();
        a.host.write("\n") catch return a.lost();
    }
    /// The studio is gone.
    fn lost(a: *App) void {
        a.broken = true;
        if (a.wish == .go_on) a.wish = .stop_and_save;
    }
    fn ask(raw: *anyopaque) train.run.Wish {
        const a: *App = @ptrCast(@alignCast(raw));
        while (!a.broken) {
            if (a.n == a.line.len) a.n = 0;
            const got = (a.host.tryRead(a.line[a.n..]) catch 0) orelse break;
            if (got == 0) {
                a.lost();
                break;
            }
            a.n += got;
            while (std.mem.indexOfScalar(u8, a.line[0..a.n], '\n')) |end| {
                const v = train.json.Value.parse(a.line[0..end]);
                if (v.get("type").is("stop")) {
                    const wish: train.run.Wish = if (v.get("save").yes(false)) .stop_and_save else .stop;
                    if (v.get("run").int()) |k| {
                        if (k >= 0 and k < most_runs) a.wishes[@intCast(k)] = wish;
                    } else a.wish = wish;
                }
                if (v.get("type").is("judged")) if (v.get("id").int()) |id| if (id >= 0 and a.scores_n < a.scores.len) {
                    a.scores[a.scores_n] = .{ .id = @intCast(id), .x = v.get("score").float() orelse std.math.nan(f64) };
                    a.scores_n += 1;
                };
                if (v.get("type").is("run")) {
                    a.next.n = 0;
                    var good = a.next.take(v.get("folder"));
                    var more = v.get("with").items();
                    while (more.next()) |x| good = good and a.next.take(x);
                    if (!good) a.next.n = 0;
                    a.next_from = checkpointOf(v.get("from").word());
                }
                std.mem.copyForwards(u8, &a.line, a.line[end + 1 .. a.n]);
                a.n -= end + 1;
            }
        }
        return a.wish;
    }
    fn askOne(raw: *anyopaque, which: usize) train.run.Wish {
        const a: *App = @ptrCast(@alignCast(raw));
        const all = ask(raw);
        return if (all != .go_on) all else a.wishes[which];
    }
    /// Waits for the next run. False: the studio wants none.
    fn another(a: *App) bool {
        a.wish = .go_on;
        a.wishes = @splat(.go_on);
        a.scores_n = 0;
        a.next.n = 0;
        say(a, "{\"type\":\"ready\"}");
        while (true) {
            const wish = ask(a);
            if (a.next.n > 0) return true;
            if (a.broken or wish != .go_on) return false;
            a.host.sleepMs(10);
        }
    }
    fn judged(raw: *anyopaque, id: u64) ?f64 {
        const a: *App = @ptrCast(@alignCast(raw));
        for (a.scores[0..a.scores_n], 0..) |s, i| if (s.id == id) {
            a.scores_n -= 1;
            a.scores[i] = a.scores[a.scores_n];
            return s.x;
        };
        return null;
    }
    fn rest(raw: *anyopaque) void {
        const a: *App = @ptrCast(@alignCast(raw));
        a.host.sleepMs(5);
    }
    fn now(raw: *anyopaque) u64 {
        const a: *App = @ptrCast(@alignCast(raw));
        return a.host.nowNs() / std.time.ns_per_ms;
    }
};
var app: App = undefined;
var pool: Pool = .{};
var job: train.run.Run = undefined;
var team: train.together.Together = undefined;
var picture_job: train.picture_run.Run(train.picture_coder.Coder) = undefined;
var film_job: train.film_run.Run(train.film_coder.Coder) = undefined;
var speech_job: train.speech_run.Run(speech_coder.Coder) = undefined;
var flow_job: train.speech_flow_run.Run(flow_coder.Coder) = undefined;
const hello = train.run.abilities[0 .. train.run.abilities.len - 1] ++ ",\"kinds\":[" ++ train.run.kinds ++ "],\"pictures\":" ++ train.picture_run.abilities ++ ",\"films\":" ++ train.film_run.abilities ++ ",\"speech\":" ++ train.speech_run.abilities ++ "}";
var folders: Folders = .{};
var kept: train.run.Kept = .{};

fn checkpointOf(text: []const u8) ?u64 {
    const start = "checkpoints/";
    return if (std.mem.startsWith(u8, text, start)) std.fmt.parseInt(u64, text[start.len..], 10) catch null else null;
}

pub fn main(init: std.process.Init) !void {
    app = .{ .host = stdio.Host.open() catch std.process.exit(3) };
    std.process.exit(run(init) catch 3);
}
fn fail(text: []const u8, more: []const u8) u8 {
    var b: [4096]u8 = undefined;
    const line = std.fmt.bufPrint(&b, "{{\"type\":\"error\",\"message\":\"{f}{s}{f}\"}}", .{ train.run.Escaped{ .text = text }, if (more.len > 0) ": " else "", train.run.Escaped{ .text = more[0..@min(more.len, 500)] } }) catch return 1;
    App.say(&app, line);
    return 1;
}
fn run(init: std.process.Init) !u8 {
    var buffer: [32768]u8 = undefined;
    var argv = process.Argv_Iterator.init(init.minimal.args.vector, &buffer);
    _ = try argv.next();
    var from: ?u64 = null;
    var where: train.run.Where = .best;
    var wait = false;
    var only_result = false;
    while (try argv.next()) |arg| {
        if (std.mem.eql(u8, arg, "--hello")) {
            App.say(&app, hello);
            return 0;
        }
        if (std.mem.eql(u8, arg, "--wait")) {
            wait = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--only-result")) {
            only_result = true;
            continue;
        }
        const is_run = std.mem.eql(u8, arg, "--run");
        const is_more = std.mem.eql(u8, arg, "--with");
        const is_device = std.mem.eql(u8, arg, "--device");
        if (!is_run and !is_more and !is_device and !std.mem.eql(u8, arg, "--from")) return fail("This argument is not known", arg);
        const value = try argv.next() orelse return fail("An argument needs a value", "");
        if (is_run) {
            if (folders.n > 0) return fail("Say --run once, and first. More runs come after --with", "");
            if (!folders.add(value)) return fail("The folder's name is empty or too long", "");
        } else if (is_more) {
            if (folders.n == 0) return fail("Say --run first", "");
            if (!folders.add(value)) return fail("These are too many runs, or the folder's name is empty or too long", "");
        } else if (is_device) {
            where = std.meta.stringToEnum(train.run.Where, value) orelse return fail("This device is not known", value);
        } else {
            from = checkpointOf(value) orelse return fail("This is no checkpoint of the run", value);
        }
    }
    if (folders.n == 0) return fail("Say --hello, or --run and a folder", "");
    if (only_result) {
        if (from == null or folders.n != 1 or wait) return fail("Say --only-result with one run and --from, without --wait", "");
        var room: [most_runs][]const u8 = undefined;
        const folder = folders.list(&room)[0];
        if (train.picture_run.isWanted(folder) or train.speech_run.isWanted(folder)) return fail("Only a checkpoint of a language model can become a result by itself", "");
    }
    // The studio stays quick: one processor in four is left to it.
    const all = std.Thread.getCpuCount() catch 4;
    try pool.start(if (@import("task_pool").fast()) |n| @max(1, n - 1) else @max(1, all / 2 + all / 4));
    defer pool.stop();
    const studio: train.run.Studio = .{ .context = &app, .say = App.say, .ask = App.ask, .now = App.now, .judged = App.judged, .rest = App.rest };
    defer kept.close();
    while (true) {
        const code = some(&studio, from, where, only_result);
        if (code != 0 or !wait or app.broken or app.wish != .go_on) return code;
        if (!app.another()) return 0;
        folders = app.next;
        from = app.next_from;
    }
}
fn some(studio: *const train.run.Studio, from: ?u64, where: train.run.Where, only_result: bool) u8 {
    var room: [most_runs][]const u8 = undefined;
    const list = folders.list(&room);
    if (list.len == 1) return one(studio, list[0], from, where, only_result);
    if (from != null) return fail("Several runs together can only begin, not go on from a checkpoint", "");
    for (list) |folder| if (train.picture_run.isWanted(folder)) return fail("Runs for picture models cannot be trained together", "");
    for (list) |folder| if (train.film_run.isWanted(folder)) return fail("Runs for film models cannot be trained together", "");
    for (list) |folder| if (train.speech_run.isWanted(folder)) return fail("Runs for speech models cannot be trained together", "");
    return @intFromBool(!team.go(studio.*, App.askOne, &pool, where, &kept, list));
}
fn one(studio: *const train.run.Studio, folder: []const u8, from: ?u64, where: train.run.Where, only_result: bool) u8 {
    if (train.picture_run.isWanted(folder)) {
        // A picture model needs the room.
        kept.close();
        picture_job = .{ .studio = studio.*, .pool = &pool, .folder = folder, .where = where };
        defer picture_job.memory.close();
        picture_job.go(from) catch |e| return ended(e, picture_job.why, if (e == error.NotEnoughMemory or e == error.CardFull) "There is not enough memory for this run. Choose smaller pictures, a lower rank, or fewer bits for the model." else null);
        return 0;
    }
    if (train.speech_flow_run.isWanted(folder)) {
        kept.close();
        flow_job = .{ .studio = studio.*, .pool = &pool, .folder = folder, .where = where };
        defer flow_job.memory.close();
        flow_job.go(from) catch |e| return ended(e, flow_job.why, if (e == error.NotEnoughMemory or e == error.CardFull) "There is not enough memory for this run. Choose shorter recordings or a lower rank." else null);
        return 0;
    }
    if (train.film_run.isWanted(folder)) {
        kept.close();
        film_job = .{ .studio = studio.*, .pool = &pool, .folder = folder, .where = where };
        defer film_job.memory.close();
        film_job.go(from) catch |e| return ended(e, film_job.why, if (e == error.NotEnoughMemory or e == error.CardFull) "There is not enough memory for this run. Choose smaller or shorter clips, a lower rank, or fewer bits for the model." else null);
        return 0;
    }
    if (train.speech_run.isWanted(folder)) {
        kept.close();
        speech_job = .{ .studio = studio.*, .pool = &pool, .folder = folder, .where = where };
        defer speech_job.memory.close();
        speech_job.go(from) catch |e| return ended(e, speech_job.why, if (e == error.NotEnoughMemory or e == error.CardFull) "There is not enough memory for this run. Choose shorter recordings or a lower rank." else null);
        return 0;
    }
    job = .{ .studio = studio.*, .pool = &pool, .folder = folder, .where = where, .kept = &kept, .only_result = only_result };
    defer job.memory.close();
    job.go(from) catch |e| return ended(e, job.why, null);
    return 0;
}
/// The last line of a run that failed. `why`: what the run itself says.
fn ended(e: train.run.Error, why: []const u8, instead: ?[]const u8) u8 {
    var b: [4096]u8 = undefined;
    App.say(&app, train.run_parts.complaint(&b, e, why, instead));
    return 1;
}
