//! Makes Kokoro's US English language pack from its four published files.
//!
//!   kokoro-lang <us_gold.json> <us_silver.json> <averaged_perceptron_tagger_eng.zip>
//!               <graphemes_to_phonemes_en_us model.safetensors> <out.kokorolang>
//!
//! Prints the pack's size and SHA-256. The sources' URLs and hashes are in
//! tests/fixtures/kokoro/manifest.json.
const std = @import("std");
const process = @import("sig_process");
const kokoro = @import("tts_kokoro");
const inflate = @import("inflate");

var memory: [64 << 20]u8 align(64) = undefined;
var pack: [16 << 20]u8 = undefined;
var files: [32 << 20]u8 = undefined;
var used: usize = 0;
var state: inflate.Inflate = undefined;

fn read(io: std.Io, path: []const u8) ![]const u8 {
    const bytes = try std.Io.Dir.cwd().readFile(io, path, files[used..]);
    if (bytes.len == files.len - used) return error.FileTooBig;
    used += bytes.len;
    return bytes;
}

/// The archive member whose name ends in `suffix`, from the central directory.
fn member(zip: []const u8, suffix: []const u8) ![]const u8 {
    const little = std.lang.Endian.little;
    const end = std.mem.findLast(u8, zip, "PK\x05\x06") orelse return error.NotZip;
    if (zip.len - end < 22) return error.NotZip;
    var at: usize = std.mem.readInt(u32, zip[end + 16 ..][0..4], little);
    for (0..std.mem.readInt(u16, zip[end + 10 ..][0..2], little)) |_| {
        if (at > zip.len or zip.len - at < 46 or !std.mem.eql(u8, zip[at..][0..4], "PK\x01\x02")) return error.NotZip;
        const method = std.mem.readInt(u16, zip[at + 10 ..][0..2], little);
        const packed_size = std.mem.readInt(u32, zip[at + 20 ..][0..4], little);
        const size = std.mem.readInt(u32, zip[at + 24 ..][0..4], little);
        const name_size = std.mem.readInt(u16, zip[at + 28 ..][0..2], little);
        const extra = std.mem.readInt(u16, zip[at + 30 ..][0..2], little);
        const comment = std.mem.readInt(u16, zip[at + 32 ..][0..2], little);
        const local = std.mem.readInt(u32, zip[at + 42 ..][0..4], little);
        if (zip.len - at - 46 < name_size) return error.NotZip;
        if (std.mem.endsWith(u8, zip[at + 46 ..][0..name_size], suffix)) {
            if (local > zip.len or zip.len - local < 30) return error.NotZip;
            const data = local + 30 + @as(usize, std.mem.readInt(u16, zip[local + 26 ..][0..2], little)) + std.mem.readInt(u16, zip[local + 28 ..][0..2], little);
            if (data > zip.len or packed_size > zip.len - data) return error.NotZip;
            const from = zip[data..][0..packed_size];
            if (method == 0) return from;
            if (method != 8 or size > files.len - used) return error.NotZip;
            const to = files[used..][0..size];
            state = .init();
            const result = try state.decompress(from, to);
            if (result.out_produced != size) return error.NotZip;
            used += size;
            return to;
        }
        at += 46 + @as(usize, name_size) + extra + comment;
    }
    return error.MemberMissing;
}

pub fn main(init: std.process.Init) !void {
    var argv_buffer: [32768]u8 = undefined;
    var argv = process.Argv_Iterator.init(init.minimal.args.vector, &argv_buffer);
    _ = try argv.next();
    var inputs: [4][]const u8 = undefined;
    for (&inputs) |*input| input.* = try read(init.io, try argv.next() orelse return error.MissingArgument);
    var builder: kokoro.pack.Builder = try .init(&memory);
    const result = try builder.build(.{
        .gold = inputs[0],
        .silver = inputs[1],
        .tagger_weights = try member(inputs[2], ".weights.json"),
        .tagger_words = try member(inputs[2], ".tagdict.json"),
        .network = inputs[3],
    }, &pack);
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = try argv.next() orelse return error.MissingArgument, .data = result });
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(result, &digest, .{});
    var buffer: [256]u8 = undefined;
    var writer = std.Io.File.stdout().writer(init.io, &buffer);
    try writer.interface.print("{d} bytes, SHA-256 {x}\n", .{ result.len, &digest });
    try writer.interface.flush();
}
