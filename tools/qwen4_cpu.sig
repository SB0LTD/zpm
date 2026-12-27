//! Native Qwen4 short-context reference CLI for model parity and profiling.
const std = @import("std");
const linux = std.os.linux;
const gguf = @import("gguf");
const mapping = @import("gguf_linux_source").Mapping;
const plan_mod = @import("qwen4_plan");
const model = @import("qwen4_reference");
const tokenizer = @import("tokenizer");
const ti = @import("tokenizer_index");

const capacity = 2048;
const context = 2048;
var index: gguf.Index(capacity) = undefined;
var scratch: gguf.Index(capacity) = undefined;
var plan: plan_mod.Plan = undefined;
var work: model.Work(context) = undefined;
var vocab: ti.VocabularyIndex(262144, 524288) = undefined;
var merges: ti.MergeIndex(524288, 512) = undefined;
var tokens: [context]u32 = undefined;

fn out(comptime fmt: []const u8, args: anytype) void {
    var buffer: [512]u8 = undefined;
    const message = std.fmt.bufPrint(&buffer, fmt, args) catch return;
    _ = linux.write(1, message.ptr, message.len);
}

fn nowNs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

fn argmax(logits: []const f32) u32 {
    var best: usize = 0;
    for (logits, 0..) |score, i| if (score > logits[best]) { best = i; };
    return @intCast(best);
}

fn run(first: [*:0]const u8, second: [*:0]const u8, prompt: []const u8, generated: usize) !void {
    const a = try mapping.open(first);
    defer a.close();
    const b = try mapping.open(second);
    defer b.close();
    var split: gguf.SplitSource(2) = .{};
    try split.init(&.{ a.source(), b.source() });
    try split.parseIndex(capacity, &index, &scratch);
    const source = split.source();
    try plan_mod.bind(source, &index, &plan);
    var executor = model.Executor(capacity, context){ .source = source, .index = &index, .plan = &plan, .work = &work };
    executor.reset();
    try vocab.build(source, index.summary.tokenizer_tokens);
    try merges.build(source, index.summary.tokenizer_merges, &vocab);
    const count = if (std.mem.startsWith(u8, prompt, "--token=")) count: {
        tokens[0] = try std.fmt.parseInt(u32, prompt[8..], 10);
        break :count 1;
    } else try tokenizer.encodeChatTurn(source, &vocab, &merges, "", prompt, true, &tokens);
    if (count == 0 or generated == 0 or count + generated > context) return error.ContextCapacity;
    out("Qwen4 native reference: {d} prompt tokens, {d} generated capacity\n", .{ count, generated });
    for (tokens[0..count], 0..) |token, i| out("prompt {d} {d}\n", .{ i, token });
    const start = nowNs();
    var logits: []const f32 = &.{};
    for (tokens[0..count], 0..) |token, i| {
        const at = nowNs();
        logits = try executor.step(token, i + 1 == count);
        out("prefill {d}/{d} {d:.3} ms\n", .{ i + 1, count, @as(f64, @floatFromInt(nowNs() - at)) / 1e6 });
    }
    const prefill_ns = nowNs() - start;
    var token = argmax(logits);
    const decoded_start = nowNs();
    for (0..generated) |i| {
        if (i != 0) {
            logits = try executor.step(token, true);
            token = argmax(logits);
        }
        var encoded: [512]u8 = undefined;
        var decoded: [512]u8 = undefined;
        const value = try tokenizer.decodeToken(source, &vocab, token, &encoded, &decoded);
        out("token {d}: {d} {s}\n", .{ i, token, decoded[0..value.bytes_written] });
        if (i == 0) {
            var top: [8]u32 = undefined;
            for (&top, 0..) |*id, rank| {
                var best: ?usize = null;
                for (logits, 0..) |score, j| {
                    for (top[0..rank]) |used| { if (used == j) break; } else {
                        if (best == null or score > logits[best.?]) best = j;
                    }
                }
                id.* = @intCast(best.?);
                out("top {d} {d} {d:.6}\n", .{ rank, id.*, logits[id.*] });
            }
        }
    }
    const decode_ns = nowNs() - decoded_start;
    out("prompt={d} generated={d} pp_ns={d} decode_ns={d}\n", .{ count, generated, prefill_ns, decode_ns });
}

pub fn main(init: std.process.Init) void {
    const argv = init.minimal.args.vector;
    if (argv.len != 5) {
        out("usage: qwen4-cpu <shard1.gguf> <shard2.gguf> <prompt | --token=ID> <generated>\n", .{});
        linux.exit(2);
    }
    const generated = std.fmt.parseInt(usize, std.mem.span(argv[4]), 10) catch linux.exit(2);
    run(argv[1], argv[2], std.mem.span(argv[3]), generated) catch |err| {
        out("qwen4-cpu: {s}\n", .{@errorName(err)});
        linux.exit(1);
    };
}
