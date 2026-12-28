//! A model as it is published: a folder with config.json, tokenizer.json and
//! safetensors. The exporter makes the GGUF of it in memory, rounded as was
//! asked, and the engine goes on as with a file.
const std = @import("std");
const exported = @import("model_export");
const page_region = @import("page_region");
const Model = @import("model.sig").Model;
const job = exported.job;
pub const Round = exported.mix.Quality;

/// Of all the progress of a load, what this part of it is.
pub const share = 0.9;
/// For a window of weights and the texts of the vocabulary; given back.
const working = 1 << 30;

pub fn isOne(path: []const u8) bool {
    return exported.disk.isFolder(path);
}

/// The whole model goes to `out`.
pub fn read(m: *Model, path: []const u8, round: Round, threads: usize, out: *page_region.Region, progress: anytype) anyerror!void {
    var work = page_region.reserve(working) catch return error.NotEnoughMemory;
    defer work.close();
    var space: exported.Storage = .init(work.bytes);
    const Watch = struct {
        progress: @TypeOf(progress),
        out: *page_region.Region,
        job: *job.Job = undefined,
        shown: f32 = 0,
        failed: ?anyerror = null,

        fn of(raw: *anyopaque) *@This() {
            return @ptrCast(@alignCast(raw));
        }
        fn report(raw: *anyopaque, event: *const job.Event) void {
            const w = of(raw);
            if (event.phase != .exporting or event.total == 0) return;
            const now: f32 = @floatCast(share * @as(f64, @floatFromInt(event.done)) / @as(f64, @floatFromInt(event.total)));
            if (now < w.shown + 0.005) return;
            w.shown = now;
            w.progress.at(now) catch |err| {
                w.failed = err;
            };
        }
        fn note(_: *anyopaque, text: []const u8) void {
            std.log.info("{s}", .{text});
        }
        fn output(_: *anyopaque, _: []const u8, _: u64, _: bool) void {}
        fn stop(raw: *anyopaque) bool {
            return of(raw).failed != null;
        }
        /// All is known of the model by now, and nothing is rounded yet.
        fn room(raw: *anyopaque, bytes: u64) ?[]u8 {
            const w = of(raw);
            w.failed = error.Unsupported;
            if (!w.job.config.?.arch.plain()) return null;
            w.failed = error.NotEnoughMemory;
            const size = std.math.cast(usize, bytes) orelse return null;
            w.out.* = page_region.reserve(size) catch return null;
            w.failed = null;
            return w.out.bytes;
        }
    };
    var watch: Watch = .{ .progress = progress, .out = out };
    const whole = std.mem.trimEnd(u8, path, "/\\");
    const name = whole[if (std.mem.lastIndexOfAny(u8, whole, "/\\")) |i| i + 1 else 0..];
    const rounds = [1]Round{round};
    var j: job.Job = .init(.{
        .source = path,
        .output = ".",
        .name = name,
        .qualities = &rounds,
        // A folder in 8 or 4 bits, as the exporter writes them, too.
        .requantize = true,
        .threads = @intCast(@min(threads, 64)),
    }, &space, .{ .context = &watch, .report = &Watch.report, .note = &Watch.note, .output = &Watch.output, .stop = &Watch.stop, .room = &Watch.room });
    watch.job = &j;
    j.run() catch |err| {
        if (watch.failed) |why| return if (why == error.Unsupported) m.no("the folder holds a model of the kind {s}, which this engine does not run", .{j.config.?.arch.name()}) else why;
        const about = j.trouble[0..@min(j.trouble.len, 80)];
        const said = job.describe(err);
        return m.no("the folder can not be read. {s}{s}{s}", .{ said[0..@min(said.len, 120)], if (about.len > 0) " About: " else "", about });
    };
}
