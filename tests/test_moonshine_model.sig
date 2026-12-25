//! The published Moonshine Tiny Streaming model against transformers, on a
//! LibriSpeech clip (fixtures/moonshine/manifest.json has source and licence).
//! Set MOONSHINE_DIR to a folder with model.safetensors and tokenizer.json;
//! without it the contract says so and passes.
const std = @import("std");
const ms = @import("moonshine");
const reference = @import("moonshine_reference.sig");

var model: [176237308 + 1]u8 align(64) = undefined;
var words_file: [1676069 + 1]u8 = undefined;
var packed_memory: [ms.packed_bytes]u8 align(64) = undefined;
var memory: [ms.stateBytes(2)]u8 align(64) = undefined;
var index: ms.TokenIndex = .{};
var pcm_storage: [40000]f32 = undefined;

fn load(init: std.process.Init, folder: []const u8, name: []const u8, into: []u8, digest: *const [64]u8) ![]u8 {
    var path: [1024]u8 = undefined;
    const bytes = try std.Io.Dir.cwd().readFile(init.io, try std.fmt.bufPrint(&path, "{s}/{s}", .{ folder, name }), into);
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    if (!std.mem.eql(u8, &std.fmt.bytesToHex(hash, .lower), digest)) return error.WrongModelFile;
    return bytes;
}

pub fn main(init: std.process.Init) !void {
    const out = std.Io.File.stdout();
    const folder = init.environ_map.get("MOONSHINE_DIR") orelse
        return out.writeStreamingAll(init.io, "SKIP Moonshine model: MOONSHINE_DIR is not set, the published model was not tested\n");
    const file = try load(init, folder, "model.safetensors", &model, "0ab3443dabd95a4afb35f0a26155428c03b7c3c450fa6923ffdac4510ba3d040");
    const vocabulary = try load(init, folder, "tokenizer.json", &words_file, "28bbc54a47dfa33673affa26010f23ac452685b18c76e81451d9b3ea25a54d54");
    const words = try ms.Tokenizer.init(vocabulary, &index);
    const pcm = reference.samples(@embedFile("fixtures/moonshine/clip.pcm"), &pcm_storage);
    const tokens = reference.view(u32, @embedFile("fixtures/moonshine/clip.tokens"));

    var forced: [16]u32 = undefined;
    for (forced[0..tokens.len], tokens) |*to, t| to.* = t;
    const Compare = reference.Reference(ms.tiny, 16, 256);
    const worst = try Compare.compare(file, pcm, forced[0..tokens.len], reference.view(f32, @embedFile("fixtures/moonshine/clip.ref")));
    if (!(worst < 1e-4)) return error.TensorsDiffer;

    try ms.Weights.pack(file, &packed_memory, .{});
    var text: [128]u8 = undefined;
    for ([_]ms.Weights{ try ms.Weights.fromSafetensors(file), try ms.Weights.fromPacked(&packed_memory) }) |weights| {
        var ear = try ms.Recognizer.init(&weights, &words, &memory, .{ .max_seconds = 2, .parallel = reference.Shuffled.parallel() });
        const said = try ear.transcribe(pcm, &text);
        if (!std.mem.eql(u8, said, "He doesn't work at all.")) return error.WrongText;
        if (!reference.sameWords(ear.tokens(), tokens)) return error.WrongTokens;
        ear.start();
        var at: usize = 0;
        while (at < pcm.len) : (at += 1600) {
            try ear.feed(pcm[at..@min(pcm.len, at + 1600)]);
            _ = try ear.partial(&text);
        }
        if (!std.mem.eql(u8, try ear.finish(&text), "He doesn't work at all.")) return error.StreamDiffers;
    }
    if (!reference.Shuffled.used()) return error.WorkNeverSplit;
    var line: [200]u8 = undefined;
    try out.writeStreamingAll(init.io, try std.fmt.bufPrint(&line, "PASS Moonshine model: {d} reference values over every layer, largest relative error {e:.1}; text equal in f32 and int8, whole and streamed\n", .{ Compare.checked, worst }));
}
