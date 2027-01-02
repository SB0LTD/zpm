//! A decision model as a child process: which of the given options fits a
//! state, with a probability for each. Lines of JSON on standard input and
//! output, logs on standard error.
//!
//!   decision_engine --model PATH [--context N] [--card MB] [--threads N]
//!
//! PATH is a GGUF file, or a folder with the whole model. --context is the
//! most tokens of a state with its question (8192), --card how much of an
//! NVIDIA card may be taken: 0 for the processor (what is free).
//!
//! To the engine:
//!   {"id":N,"body":{"state":...,"questions":{NAME:{"type":"choice|score|noul","instructions":"...","criteria":...}}}}
//!   {"op":"quit"}
//! From it:
//!   {"ev":"loading","fraction":F}
//!   {"ev":"ready","model":"...","options":N,"card":"...","layers":N,"card_layers":N,"load_ms":N}
//!   {"ev":"decided","id":N,"ms":N,"answers":{...},"usage":{...}}
//!   {"ev":"error","id":N|null,"code":"bad_request|not_a_decision_model|load_failed|engine_failed","message":"..."}
const std = @import("std");
const builtin = @import("builtin");
const process = @import("sig_process");
const protocol = @import("engine_protocol");
const kernels = @import("tts_kokoro").kernels;
const stdio = @import("engine_stdio");
const decoder = @import("decoder");
const Writer = @import("json_pull").Writer;
const engine = decoder.engine;
const Value = decoder.json.Value;

var it: engine.Engine = .{};
var decider: decoder.decide.Decider = undefined;
var host: stdio.Host = undefined;
var lines: protocol.Lines(1 << 20) = undefined;
var line: [1 << 20]u8 = undefined;
var argument: [32768]u8 = undefined;
var path_room: [4096]u8 = undefined;

fn wrong(message: []const u8) noreturn {
    std.debug.print("decision_engine: {s}\n", .{message});
    std.process.exit(2);
}
fn number(text: []const u8, comptime name: []const u8) usize {
    return std.fmt.parseInt(u32, text, 10) catch wrong(name ++ " takes a number");
}
fn say(comptime format: []const u8, args: anytype) !void {
    try host.write(std.fmt.bufPrint(&line, format ++ "\n", args) catch return error.LineTooLong);
}
/// A text as JSON.
fn quoted(text: []const u8, out: []u8) []const u8 {
    var w = Writer.init(out);
    w.string(text);
    return if (w.overflow or !std.unicode.utf8ValidateSlice(text)) "\"\"" else w.bytes();
}
fn refuse(id: ?u64, code: []const u8, message: []const u8) !void {
    var b: [2400]u8 = undefined;
    var n: [24]u8 = undefined;
    try say("{{\"ev\":\"error\",\"id\":{s},\"code\":\"{s}\",\"message\":{s}}}", .{ if (id) |x| std.fmt.bufPrint(&n, "{d}", .{x}) catch unreachable else "null", code, quoted(message, &b) });
}
fn failed(code: []const u8, message: []const u8) !u8 {
    std.debug.print("decision_engine: {s}\n", .{message});
    try refuse(null, code, message);
    return 1;
}
const Progress = struct {
    pub fn at(_: Progress, fraction: f32) !void {
        try say("{{\"ev\":\"loading\",\"fraction\":{d:.3}}}", .{fraction});
    }
};

pub fn main(init: std.process.Init) !u8 {
    host = try .open();
    var path: []const u8 = "";
    var options: engine.Options = .{ .context = 8192, .threads = @min(8, decoder.fast() orelse (std.Thread.getCpuCount() catch 1)) };
    var args = process.Argv_Iterator.init(init.minimal.args.vector, &argument);
    _ = try args.next();
    while (try args.next()) |name| {
        const Option = enum { model, context, card, threads };
        if (!std.mem.startsWith(u8, name, "--")) wrong("an option begins with --");
        const option = std.meta.stringToEnum(Option, name[2..]) orelse wrong("unknown option");
        const value = try args.next() orelse wrong("an option needs a value");
        switch (option) {
            .model => {
                if (value.len > path_room.len) wrong("the path is too long");
                @memcpy(path_room[0..value.len], value);
                path = path_room[0..value.len];
            },
            .context => options.context = std.math.clamp(number(value, "--context"), 256, decider.tokens.len),
            .card => options.card = @as(u64, number(value, "--card")) << 20,
            .threads => options.threads = std.math.clamp(number(value, "--threads"), 1, 32),
        }
    }
    if (path.len == 0) wrong("--model is missing");
    const wide = builtin.cpu.arch == .x86_64 and std.Target.x86.featureSetHas(builtin.cpu.features, .avx2);
    if (wide and kernels.Isa.detect() == .portable) return failed("load_failed", "this program needs a processor with AVX2");
    const start = host.nowNs();
    try say("{{\"ev\":\"loading\",\"fraction\":0}}", .{});
    it.open(init.io, path, options, Progress{}) catch return failed("load_failed", it.problem());
    defer it.close(init.io);
    decider.open(init.io, &it, path) catch return failed("not_a_decision_model", decider.why);
    var b: [1200]u8 = undefined;
    var c: [600]u8 = undefined;
    try say("{{\"ev\":\"ready\",\"model\":{s},\"options\":{d},\"card\":{s},\"layers\":{d},\"card_layers\":{d},\"load_ms\":{d}}}", .{ quoted(it.model.name, &b), decider.most, quoted(it.card.name(), &c), it.model.layers.len, it.card.layers(), (host.nowNs() -| start) / std.time.ns_per_ms });

    lines.reset();
    while (true) {
        while (lines.next()) |item| switch (item) {
            .too_long => try refuse(null, "bad_request", "The request is longer than 1 MB."),
            .line => |text| if (!try request(text)) return 0,
        };
        const got = try host.waitRead(lines.space());
        if (got == 0) return 0;
        lines.commit(got);
    }
}

/// False: the end.
fn request(text: []const u8) !bool {
    if (!protocol.validObject(text)) {
        try refuse(null, "bad_request", "The request is not valid JSON.");
        return true;
    }
    const all = Value.parse(text);
    if (all.get("op").is("quit")) return false;
    const id: u64 = @intCast(@max(0, all.get("id").int() orelse 0));
    const from = host.nowNs();
    var w: std.Io.Writer = .fixed(line[0 .. line.len - 200]);
    try w.print("{{\"ev\":\"decided\",\"id\":{d},", .{id});
    decider.answer(all.get("body").raw, &w) catch |err| {
        switch (err) {
            error.Refused => try refuse(id, "bad_request", decider.why),
            error.WriteFailed => try refuse(id, "bad_request", "The answer is too long. Ask fewer questions at once."),
            error.EngineFailed => {
                std.debug.print("decision_engine: {s}\n", .{it.card.trouble()});
                try refuse(id, "engine_failed", "The model could not be calculated.");
                return false;
            },
        }
        return true;
    };
    var end: std.Io.Writer = .fixed(line[w.end..]);
    try end.print(",\"ms\":{d}}}\n", .{(host.nowNs() -| from) / std.time.ns_per_ms});
    try host.write(line[0 .. w.end + end.end]);
    return true;
}
