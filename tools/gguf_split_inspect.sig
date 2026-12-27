//! Inspect split GGUF models without allocating or copying their weight data.
const std = @import("std");
const linux = std.os.linux;
const gguf = @import("gguf");
const qwen4 = @import("qwen4_plan");

const capacity = 2048;
var merged: gguf.Index(capacity) = undefined;
var scratch: gguf.Index(capacity) = undefined;
var plan: qwen4.Plan = undefined;

const Mapping = @import("gguf_linux_source").Mapping;

fn print(comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, fmt, args) catch return;
    _ = linux.write(1, line.ptr, line.len);
}

fn inspect(paths: [][:0]const u8) !void {
    if (paths.len == 0 or paths.len > 16) return error.ShardCapacity;
    var mappings: [16]Mapping = undefined;
    var sources: [16]gguf.Source = undefined;
    var count: usize = 0;
    defer for (mappings[0..count]) |mapping| mapping.close();
    for (paths, 0..) |path, i| {
        mappings[i] = try Mapping.open(path);
        sources[i] = mappings[i].source();
        count += 1;
    }
    var split: gguf.SplitSource(16) = .{};
    try split.init(sources[0..count]);
    try split.parseIndex(capacity, &merged, &scratch);
    print("Architecture {s}; {d} layers; {d} tensors; {d} bytes in {d} shards\n", .{ merged.summary.architectureSlice(), merged.summary.block_count, merged.tensor_count, split.bytes, count });
    var histogram: [64]usize = @splat(0);
    for (merged.tensors[0..merged.tensor_count]) |tensor| {
        if (tensor.ggml_type < histogram.len) histogram[tensor.ggml_type] += 1;
        // Test both the first and last byte of every validated span.
        var edge: [1]u8 = undefined;
        if (!split.source().read(tensor.file_offset, &edge) or
            !split.source().read(tensor.file_offset + tensor.byte_size - 1, &edge)) return error.ReadFailed;
    }
    for (histogram, 0..) |n, kind| if (n != 0) print("GGML type {d}: {d} tensors\n", .{ kind, n });
    if (merged.find("per_layer_token_embd.weight")) |tensor| {
        print("Per-layer embeddings: {d} bytes, logical offset {d}\n", .{ tensor.byte_size, tensor.file_offset });
    }
    if (std.mem.eql(u8, merged.summary.architectureSlice(), "qwen4exp")) {
        try qwen4.bind(split.source(), &merged, &plan);
        var recurrent: usize = 0;
        var attention: usize = 0;
        for (plan.layers[0..qwen4.trunk_layers]) |layer| {
            if (layer.recurrent) recurrent += 1 else attention += 1;
        }
        print("Qwen4 plan verified: {d} recurrent, {d} indexed attention, {d} experts ({d} active), {d} draft layers\n", .{ recurrent, attention, qwen4.experts, qwen4.active_experts, qwen4.layer_count - qwen4.trunk_layers });
    }
}

pub fn main(init: std.process.Init) void {
    const argv = init.minimal.args.vector;
    var paths: [16][:0]const u8 = undefined;
    if (argv.len < 2 or argv.len > paths.len + 1) linux.exit(2);
    for (argv[1..], 0..) |arg, i| paths[i] = std.mem.span(arg);
    inspect(paths[0..argv.len - 1]) catch |err| {
        print("GGUF inspection failed: {s}\n", .{@errorName(err)});
        linux.exit(1);
    };
}
