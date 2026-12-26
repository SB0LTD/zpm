//! Chat models of the Llama family as a child process: the protocol of
//! src/core/engine_protocol.sig on standard input and output, logs on
//! standard error.
//!
//!   decoder_engine --model FILE.gguf [--context N] [--threads N]
//!                  [--card MB] [--card-layers N]
//!
//! An NVIDIA card is used when there is one, as far as its free memory goes;
//! `--card` sets a limit, and 0 leaves the card alone.
const std = @import("std");
const builtin = @import("builtin");
const process = @import("sig_process");
const protocol = @import("engine_protocol");
const serve = @import("engine_serve");
const stdio = @import("engine_stdio");
const kernels = @import("tts_kokoro").kernels;
const engine = @import("decoder").engine;

const Server = serve.Server(engine.Engine, engine.Codec, stdio.Host, engine.most_context, engine.most_vocabulary);
var server: Server = undefined;
var it: engine.Engine = .{};
var codec: engine.Codec = .{ .text = &it.text };
var host: stdio.Host = undefined;
var line: [64 << 10]u8 = undefined;

fn say(event: protocol.Event) !void {
    try host.write(try protocol.writeEvent(&line, event));
}
fn wrong(message: []const u8) noreturn {
    std.debug.print("decoder_engine: {s}\n", .{message});
    std.process.exit(2);
}
const Progress = struct {
    pub fn at(_: Progress, fraction: f32) !void {
        try say(.{ .loading = fraction });
    }
};

pub fn main(init: std.process.Init) !u8 {
    host = try .open();
    const Static = struct {
        var argument: [32768]u8 = undefined;
        var path: [4096]u8 = undefined;
    };
    var path: []const u8 = "";
    var options: engine.Options = .{ .threads = @min(8, std.Thread.getCpuCount() catch 1) };
    var args = process.Argv_Iterator.init(init.minimal.args.vector, &Static.argument);
    _ = try args.next();
    while (try args.next()) |name| {
        const Option = enum { @"--model", @"--context", @"--threads", @"--card", @"--card-layers", @"--exact" };
        const option = std.meta.stringToEnum(Option, name) orelse wrong("unknown option");
        if (option == .@"--exact") {
            options.exact = true;
            continue;
        }
        const value = try args.next() orelse wrong("an option needs a value");
        switch (option) {
            .@"--model" => {
                if (value.len > Static.path.len) wrong("the path is too long");
                @memcpy(Static.path[0..value.len], value);
                path = Static.path[0..value.len];
            },
            .@"--context" => options.context = std.fmt.parseInt(usize, value, 10) catch wrong("--context takes a number"),
            .@"--threads" => options.threads = std.fmt.parseInt(usize, value, 10) catch wrong("--threads takes a number"),
            .@"--card" => options.card = (std.fmt.parseInt(u32, value, 10) catch wrong("--card takes a number of megabytes")) * @as(u64, 1 << 20),
            .@"--card-layers" => options.card_layers = std.fmt.parseInt(usize, value, 10) catch wrong("--card-layers takes a number"),
            .@"--exact" => unreachable,
        }
    }
    if (path.len == 0) wrong("--model is missing");
    if (options.context < 16) wrong("--context is too small");
    options.threads = std.math.clamp(options.threads, 1, 32);
    // The build takes what the processor it was made on can do.
    const wide = builtin.cpu.arch == .x86_64 and std.Target.x86.featureSetHas(builtin.cpu.features, .avx2);
    if (wide and kernels.Isa.detect() == .portable) {
        try say(.{ .failed = .{ .id = null, .code = protocol.code.load_failed, .message = "this program needs a processor with AVX2" } });
        return 1;
    }
    const start = host.nowNs();
    try say(.{ .loading = 0 });
    it.open(init.io, path, options, Progress{}) catch {
        std.debug.print("decoder_engine: {s}\n", .{it.problem()});
        try say(.{ .failed = .{ .id = null, .code = protocol.code.load_failed, .message = it.problem() } });
        return 1;
    };
    it.reused = &server.reused;
    std.debug.print("decoder_engine: {s}, {s}, {d} of {d} layers on the card {s}, {d} threads; {s}\n", .{ it.model.name, it.model.family.name, it.card.layers.len, it.model.layers.len, it.card.card.name, it.pool.helpers + 1, it.card.why });
    try server.init(&it, &codec, &host, .{
        .model = it.model.name,
        .context = it.decoder.context,
        .load_ms = (host.nowNs() -| start) / std.time.ns_per_ms,
        .dialect = &it.chat,
        .thinking = it.chat.thinks(),
        .tools = it.chat.usesTools(),
    });
    server.run() catch |err| {
        std.debug.print("decoder_engine: {s}\n", .{@errorName(err)});
        return 1;
    };
    return 0;
}
