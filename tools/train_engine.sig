//! Trains a language model or a picture model as sbai's studio asks: `--hello`, or
//! `--run <folder> [--from checkpoints/<step>]`. With `--device card` or
//! `--device processor` it does not choose for itself. See sbai/docs/ui/TRAINING.md.
const std = @import("std");
const process = @import("sig_process");
const stdio = @import("engine_stdio");
const train = @import("train");
const Pool = @import("task_pool").Pool;

const App = struct {
    host: stdio.Host,
    line: [64 << 10]u8 = undefined,
    n: usize = 0,
    wish: train.run.Wish = .go_on,
    broken: bool = false,
    /// What the judge said and nobody has asked for yet.
    scores: [64]struct { id: u64, x: f64 } = undefined,
    scores_n: usize = 0,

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
            const got = a.host.tryRead(a.line[a.n..]) catch 0 orelse break;
            if (got == 0) {
                a.lost();
                break;
            }
            a.n += got;
            while (std.mem.indexOfScalar(u8, a.line[0..a.n], '\n')) |end| {
                const v = train.json.Value.parse(a.line[0..end]);
                if (v.get("type").is("stop")) a.wish = if (v.get("save").yes(false)) .stop_and_save else .stop;
                if (v.get("type").is("judged")) if (v.get("id").int()) |id| if (id >= 0 and a.scores_n < a.scores.len) {
                    a.scores[a.scores_n] = .{ .id = @intCast(id), .x = v.get("score").float() orelse std.math.nan(f64) };
                    a.scores_n += 1;
                };
                std.mem.copyForwards(u8, &a.line, a.line[end + 1 .. a.n]);
                a.n -= end + 1;
            }
        }
        return a.wish;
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
var picture_job: train.picture_run.Run(train.picture_coder.Coder) = undefined;
const hello = train.run.abilities[0 .. train.run.abilities.len - 1] ++ ",\"kinds\":[" ++ train.run.kinds ++ "],\"pictures\":" ++ train.picture_run.abilities ++ "}";
var folder_room: [4096]u8 = undefined;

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
    var folder: []const u8 = "";
    var from: ?u64 = null;
    var where: train.run.Where = .best;
    while (try argv.next()) |arg| {
        if (std.mem.eql(u8, arg, "--hello")) {
            App.say(&app, hello);
            return 0;
        }
        const is_run = std.mem.eql(u8, arg, "--run");
        const is_device = std.mem.eql(u8, arg, "--device");
        if (!is_run and !is_device and !std.mem.eql(u8, arg, "--from")) return fail("This argument is not known", arg);
        const value = try argv.next() orelse return fail("An argument needs a value", "");
        if (is_run) {
            if (value.len == 0 or value.len > folder_room.len) return fail("The folder's name is empty or too long", "");
            @memcpy(folder_room[0..value.len], value);
            folder = folder_room[0..value.len];
        } else if (is_device) {
            where = std.meta.stringToEnum(train.run.Where, value) orelse return fail("This device is not known", value);
        } else {
            const start = "checkpoints/";
            if (!std.mem.startsWith(u8, value, start)) return fail("This is no checkpoint of the run", value);
            from = std.fmt.parseInt(u64, value[start.len..], 10) catch return fail("This is no checkpoint of the run", value);
        }
    }
    if (folder.len == 0) return fail("Say --hello, or --run and a folder", "");
    // The studio stays quick: one processor in four is left to it.
    const all = std.Thread.getCpuCount() catch 4;
    try pool.start(@max(1, all / 2 + all / 4));
    defer pool.stop();
    const studio: train.run.Studio = .{ .context = &app, .say = App.say, .ask = App.ask, .now = App.now, .judged = App.judged, .rest = App.rest };
    if (train.picture_run.isWanted(folder)) {
        picture_job = .{ .studio = studio, .pool = &pool, .folder = folder, .where = where };
        picture_job.go(from) catch |e| return ended(e, picture_job.why, if (e == error.NotEnoughMemory or e == error.CardFull) "There is not enough memory for this run. Choose smaller pictures, a lower rank, or fewer bits for the model." else null);
        return 0;
    }
    job = .{ .studio = studio, .pool = &pool, .folder = folder, .where = where };
    job.go(from) catch |e| return ended(e, job.why, null);
    return 0;
}
/// The last line of a run that failed. `why`: what the run itself says.
fn ended(e: train.run.Error, why: []const u8, instead: ?[]const u8) u8 {
    if (e == error.Refused and why.len > 0) return fail(why, "");
    return fail(instead orelse train.run.explain(e), if (why.len > 0) why else if (e == train.files.trouble_error) train.files.trouble else "");
}
