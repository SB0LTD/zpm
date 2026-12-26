//! Chat models of the Llama family as a child process: the protocol of
//! src/core/engine_protocol.sig on standard input and output, logs on
//! standard error.
//!
//!   decoder_engine --model FILE.gguf [options]
//!
//!   --context N          tokens of a conversation (4096)
//!   --parallel N         answers written at once, each with all of the
//!                        context, so that their memory adds up (1, up to 64)
//!   --threads N          of the processor (8, up to 32)
//!   --card MB            how much of an NVIDIA card may be taken; 0 leaves it
//!                        alone (what is free)
//!   --card-layers N      how many layers may go there (as many as fit)
//!   --cache-type T       f16, q8 or q4: numbers of the memory of what was
//!                        read (f16)
//!   --batch N            tokens of a prompt read at once (512; the processor
//!                        reads at most 128)
//!   --lora PATH          an adapter: a GGUF file, or a folder with
//!                        adapter_model.safetensors; up to 8 times
//!   --lora-strength X    of the adapter named last (1)
//!   --template FILE      a chat template in place of the model's own
//!   --load WAY           mapped, read or locked: the weights the processor
//!                        needs stay in the file's pages, are copied, or are
//!                        held in memory (mapped)
//!   --cache-dir FOLDER   keeps what was read there, for the next start
//!   --cache-disk MB      how much of it (10240)
//!
//!   decoder_engine --check-template FILE
//!
//! says whether a chat template works, without a model.
const std = @import("std");
const builtin = @import("builtin");
const process = @import("sig_process");
const protocol = @import("engine_protocol");
const stdio = @import("engine_stdio");
const kernels = @import("tts_kokoro").kernels;
const decoder = @import("decoder");
const engine = decoder.engine;
const Server = @import("decoder_server.sig").Server;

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
fn failed(message: []const u8) !u8 {
    std.debug.print("decoder_engine: {s}\n", .{message});
    try say(.{ .failed = .{ .id = null, .code = protocol.code.load_failed, .message = message } });
    return 1;
}

const Given = struct {
    var argument: [32768]u8 = undefined;
    var kept: [64 << 10]u8 = undefined;
    var used: usize = 0;
    var template: [512 << 10]u8 = undefined;
    var rooms: [6 << 20]u8 = undefined;
    var adapters: [engine.most_adapters]engine.Options.Given = undefined;

    fn keep(text: []const u8) []const u8 {
        if (text.len > kept.len - used) wrong("the arguments are too long");
        @memcpy(kept[used..][0..text.len], text);
        used += text.len;
        return kept[used - text.len .. used];
    }
    fn number(text: []const u8, comptime name: []const u8) usize {
        return std.fmt.parseInt(u32, text, 10) catch wrong(name ++ " takes a number");
    }
};

pub fn main(init: std.process.Init) !u8 {
    host = try .open();
    var path: []const u8 = "";
    var template: []const u8 = "";
    var only_check = false;
    var adapters: usize = 0;
    var options: engine.Options = .{ .threads = @min(8, std.Thread.getCpuCount() catch 1) };
    var args = process.Argv_Iterator.init(init.minimal.args.vector, &Given.argument);
    _ = try args.next();
    while (try args.next()) |name| {
        const Option = enum { model, context, parallel, threads, card, @"card-layers", @"cache-type", batch, lora, @"lora-strength", template, @"check-template", load, @"cache-dir", @"cache-disk", exact };
        if (!std.mem.startsWith(u8, name, "--")) wrong("an option begins with --");
        const option = std.meta.stringToEnum(Option, name[2..]) orelse wrong("unknown option");
        if (option == .exact) {
            options.exact = true;
            continue;
        }
        const value = try args.next() orelse wrong("an option needs a value");
        switch (option) {
            .model => path = Given.keep(value),
            .context => options.context = Given.number(value, "--context"),
            .parallel => options.slots = Given.number(value, "--parallel"),
            .threads => options.threads = Given.number(value, "--threads"),
            .card => options.card = @as(u64, Given.number(value, "--card")) << 20,
            .@"card-layers" => options.card_layers = Given.number(value, "--card-layers"),
            .@"cache-type" => options.kind = std.meta.stringToEnum(@TypeOf(options.kind), value) orelse wrong("--cache-type is f16, q8 or q4"),
            .batch => options.batch = Given.number(value, "--batch"),
            .lora => {
                if (adapters == Given.adapters.len) wrong("at most 8 adapters can be loaded");
                Given.adapters[adapters] = .{ .path = Given.keep(value) };
                adapters += 1;
            },
            .@"lora-strength" => {
                if (adapters == 0) wrong("--lora-strength comes after its --lora");
                const x = std.fmt.parseFloat(f32, value) catch wrong("--lora-strength takes a number");
                if (!(@abs(x) <= 100)) wrong("--lora-strength is too large");
                Given.adapters[adapters - 1].strength = x;
            },
            .template, .@"check-template" => {
                template = Given.keep(value);
                only_check = option == .@"check-template";
            },
            .load => options.weights = std.meta.stringToEnum(engine.Options.Weights, value) orelse wrong("--load is mapped, read or locked"),
            .@"cache-dir" => options.shelf = Given.keep(value),
            .@"cache-disk" => options.shelf_bytes = @as(u64, Given.number(value, "--cache-disk")) << 20,
            .exact => unreachable,
        }
    }
    options.adapters = Given.adapters[0..adapters];
    if (template.len > 0) options.template = std.Io.Dir.cwd().readFile(init.io, template, &Given.template) catch return failed("the file with the chat template can not be read");
    if (options.template) |t| if (t.len == Given.template.len) return failed("the chat template is too long");
    if (only_check) {
        it.chat.open(options.template.?, &Given.rooms);
        var why: [500]u8 = undefined;
        if (it.chat.wrong(&why)) |message| return failed(message);
        try host.write(try std.fmt.bufPrint(&line, "{{\"ev\":\"template\",\"thinking\":{},\"tools\":{}}}\n", .{ it.chat.thinks(), it.chat.usesTools() }));
        return 0;
    }
    if (path.len == 0) wrong("--model is missing");
    if (options.context < 16) wrong("--context is too small");
    if (options.slots < 1 or options.slots > engine.most_slots) wrong("--parallel is from 1 to 64");
    if (options.batch < 1) wrong("--batch is too small");
    options.threads = std.math.clamp(options.threads, 1, 32);
    // The build takes what the processor it was made on can do.
    const wide = builtin.cpu.arch == .x86_64 and std.Target.x86.featureSetHas(builtin.cpu.features, .avx2);
    if (wide and kernels.Isa.detect() == .portable) return failed("this program needs a processor with AVX2");
    const start = host.nowNs();
    try say(.{ .loading = 0 });
    it.open(init.io, path, options, Progress{}) catch return failed(it.problem());

    const plan = &it.decoder.plan;
    var region = decoder.reserve(Server.bytesFor(plan.slots, plan.context)) catch return failed("there is not enough memory for that many answers at once");
    var space: decoder.Storage = .init(region.bytes);
    try server.init(&it, &codec, &host, &space);
    const thinks = it.chat.thinks();
    try server.emit(.{ .ready = .{
        .model = it.model.name,
        .context = @intCast(plan.context),
        .load_ms = (host.nowNs() -| start) / std.time.ns_per_ms,
        .features = .{ .cancel = true, .sampling = true, .thinking = thinks, .tools = it.chat.usesTools(), .thinking_budget = thinks, .presence_penalty = true },
    } }, "{s}", .{try facts(&options)});
    server.run() catch |err| {
        std.debug.print("decoder_engine: {s}\n", .{@errorName(err)});
        return 1;
    };
    region.close();
    it.close(init.io);
    return 0;
}

/// What the load came to, as fields of the ready line. `notes` names each
/// way in which it is less than what was asked for or usual.
fn facts(options: *const engine.Options) ![]const u8 {
    const Static = struct {
        var out: [32 << 10]u8 = undefined;
        var notes: [8 << 10]u8 = undefined;
    };
    const m = &it.model;
    const plan = &it.decoder.plan;
    const card = &it.card;
    var out: std.Io.Writer = .fixed(&Static.out);
    var notes: std.Io.Writer = .fixed(&Static.notes);
    const Q = struct {
        fn of(text: []const u8) std.json.Formatter([]const u8) {
            return std.json.fmt(text, .{});
        }
    };
    try out.print(",\"parallel\":{d},\"model_context\":{d},\"layers\":{d},\"card_layers\":{d},\"card\":{f},\"cache_type\":\"{s}\",\"batch\":{d},\"load\":\"{s}\"", .{ plan.slots, m.context, m.layers.len, card.layers.len, Q.of(card.card.name), @tagName(plan.kind), it.decoder.batch, @tagName(options.weights) });
    try out.print(",\"card_mb\":{{\"weights\":{d},\"cache\":{d},\"work\":{d}}}", .{ (card.used - card.work -| cacheBytes()) >> 20, cacheBytes() >> 20, card.work >> 20 });
    try out.writeAll(",\"adapters\":[");
    for (it.adapters[0..it.adapter_count], 0..) |*a, i| try out.print("{s}{{\"name\":{f},\"strength\":{d}}}", .{ if (i > 0) "," else "", Q.of(a.name()), a.strength });
    try out.writeAll("]");

    if (options.card > 0 and options.card_layers > 0 and card.layers.len < m.layers.len and options.card_layers > card.layers.len) {
        try notes.print(",{{\"code\":\"layers_on_processor\",\"value\":{d},\"reason\":{f}}}", .{ m.layers.len - card.layers.len, Q.of(card.why) });
    }
    if (plan.context < options.context) try notes.print(",{{\"code\":\"context_cut\",\"value\":{d},\"reason\":\"the model was made for this many tokens\"}}", .{plan.context});
    if (it.slowType()) |label| try notes.print(",{{\"code\":\"slow_weights\",\"value\":{f},\"reason\":\"this type is slow on the processor\"}}", .{Q.of(label)});
    if (it.decoder.batch < options.batch and options.batch != (engine.Options{}).batch) try notes.print(",{{\"code\":\"batch_cut\",\"value\":{d},\"reason\":\"more tokens can not be read at once\"}}", .{it.decoder.batch});
    if (it.not_locked > 0) try notes.print(",{{\"code\":\"not_locked\",\"value\":{d},\"reason\":\"the system did not let these megabytes be held in memory\"}}", .{it.not_locked >> 20});
    const all = notes.buffered();
    try out.print(",\"notes\":[{s}]", .{if (all.len > 0) all[1..] else ""});
    return out.buffered();
}
fn cacheBytes() u64 {
    return it.card.layers.len * it.decoder.plan.slots * it.decoder.shape.slotBytes();
}
