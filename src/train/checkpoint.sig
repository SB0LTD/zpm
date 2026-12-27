//! The state of a run on the disk: what is trained, the optimizer's memories
//! and the place in the data, in one file that carries its own SHA-256.
//!
//! From forge-train's checkpoint.sig, for models of any size and optimizer
//! states of either kind: the caller names the pieces, in a fixed order.
//! `load` changes nothing before the whole file was found to be good.
//!
//!     "SBAITRN1"  Head  u64 count  count * u64 length  the pieces  SHA-256
const std = @import("std");
const Sha256 = @import("sha256").Sha256;
const files = @import("files.sig");

pub const Error = error{ NotACheckpoint, OtherRun, Damaged } || files.Error;
pub const file_name = "state.bin";
pub const most_pieces = 1 << 16;
const magic = "SBAITRN1";
const digest_len = 32;

pub const Head = extern struct {
    /// Of the configuration and the rows: a checkpoint only fits its own run.
    fingerprint: u64,
    /// Steps that are done.
    step: u64 = 0,
    /// Tokens trained so far.
    tokens: u64 = 0,
    /// Best loss of an evaluation, and how many came after it.
    best: f64 = std.math.inf(f64),
    since_best: u64 = 0,
};
const Counted = struct {
    out: *files.Out,
    hash: Sha256 = .init(),
    bytes: u64 = 0,
    fn put(c: *Counted, bytes: []const u8) Error!void {
        var rest = bytes;
        while (rest.len > 0) {
            const n: usize = @min(rest.len, 4 << 20);
            c.hash.update(rest[0..n]);
            try c.out.put(rest[0..n]);
            c.bytes += n;
            rest = rest[n..];
        }
    }
};

/// Writes a whole checkpoint: the folder `real` is there only when it is good.
/// The bytes that were written.
pub fn write(real: []const u8, head: Head, pieces: []const []const u8) Error!u64 {
    var need: u64 = 1 << 20;
    for (pieces) |p| need += p.len;
    var f: files.Folder = .{};
    try f.begin(real, need);
    errdefer f.drop();
    try save(&f, head, pieces);
    try f.finish();
    return f.bytes;
}

/// Writes the state into a folder that is not whole yet.
pub fn save(folder: *files.Folder, head: Head, pieces: []const []const u8) Error!void {
    std.debug.assert(pieces.len <= most_pieces);
    var b: [4096]u8 = undefined;
    var out = try files.Out.make(try files.join(&b, folder.path(), file_name));
    defer out.close();
    var c: Counted = .{ .out = &out };
    try c.put(magic);
    try c.put(std.mem.asBytes(&head));
    try c.put(std.mem.asBytes(&@as(u64, pieces.len)));
    for (pieces) |p| try c.put(std.mem.asBytes(&@as(u64, p.len)));
    for (pieces) |p| try c.put(p);
    const digest = c.hash.final();
    try out.put(&digest);
    try out.end();
    folder.bytes += c.bytes + digest_len;
}

/// Reads the state of the folder `path` into `pieces`, which have the sizes
/// they were saved with.
pub fn load(path: []const u8, fingerprint: u64, pieces: []const []u8) Error!Head {
    var b: [4096]u8 = undefined;
    var map = try files.Map.open(try files.join(&b, path, file_name));
    defer map.close();
    const all = map.bytes;
    const fixed = magic.len + @sizeOf(Head) + 8;
    if (all.len < fixed + digest_len or !std.mem.eql(u8, all[0..magic.len], magic)) return error.NotACheckpoint;
    var hash: Sha256 = .init();
    var rest = all[0 .. all.len - digest_len];
    while (rest.len > 0) {
        const n: usize = @min(rest.len, 4 << 20);
        hash.update(rest[0..n]);
        rest = rest[n..];
    }
    if (!std.mem.eql(u8, &hash.final(), all[all.len - digest_len ..])) return error.Damaged;
    var head: Head = undefined;
    @memcpy(std.mem.asBytes(&head), all[magic.len..][0..@sizeOf(Head)]);
    if (head.fingerprint != fingerprint) return error.OtherRun;
    if (std.mem.readInt(u64, all[fixed - 8 ..][0..8], .little) != pieces.len) return error.OtherRun;
    var at: usize = fixed + pieces.len * 8;
    if (at > all.len - digest_len) return error.Damaged;
    for (pieces, 0..) |p, i| {
        if (std.mem.readInt(u64, all[fixed + i * 8 ..][0..8], .little) != p.len) return error.OtherRun;
        at += p.len;
    }
    if (at != all.len - digest_len) return error.Damaged;
    at = fixed + pieces.len * 8;
    for (pieces) |p| {
        @memcpy(p, all[at..][0..p.len]);
        at += p.len;
    }
    return head;
}

test "a checkpoint comes back, and a bad one changes nothing" {
    const t = std.testing;
    const dir = "train-checkpoint-test";
    if (files.exists(dir)) try files.removeFolder(dir);
    defer files.removeFolder(dir) catch {};
    var w = [_]f32{ 1.5, -2, 3e-20 };
    var m = [_]i8{ 1, -127, 0, 5, 9 };
    const none: []u8 = &.{};
    {
        var f: files.Folder = .{};
        try f.begin(dir, 0);
        try save(&f, .{ .fingerprint = 77, .step = 12, .tokens = 3400, .best = 0.5, .since_best = 2 }, &.{ std.mem.sliceAsBytes(&w), std.mem.sliceAsBytes(&m), none });
        try f.finish();
    }
    const kept = w;
    w = @splat(0);
    m = @splat(0);
    const into = [_][]u8{ std.mem.sliceAsBytes(&w), std.mem.sliceAsBytes(&m), none };
    const head = try load(dir, 77, &into);
    try t.expectEqual(kept, w);
    try t.expectEqual([_]i8{ 1, -127, 0, 5, 9 }, m);
    try t.expect(head.step == 12 and head.tokens == 3400 and head.best == 0.5 and head.since_best == 2);

    // Another run, and other sizes.
    w = @splat(9);
    try t.expectError(error.OtherRun, load(dir, 78, &into));
    try t.expectError(error.OtherRun, load(dir, 77, into[0..2]));
    try t.expectError(error.OtherRun, load(dir, 77, &.{ into[0], into[1][0..4], none }));

    // Every byte that is wrong and every length that is too short is noticed.
    var b: [300]u8 = undefined;
    const path = try files.join(&b, dir, file_name);
    var good: [400]u8 = undefined;
    var map = try files.Map.open(path);
    const n = map.bytes.len;
    @memcpy(good[0..n], map.bytes);
    map.close();
    for (0..2 * n) |i| {
        var bad = good;
        const len = if (i < n) n else i - n;
        if (i < n) bad[i] ^= 0x10;
        try files.removeFolder(dir);
        var f: files.Folder = .{};
        try f.begin(dir, 0);
        try f.file(file_name, bad[0..len]);
        try f.finish();
        if (load(dir, 77, &into)) |_| return error.TestUnexpectedResult else |_| {}
    }
    try t.expectEqual([_]f32{ 9, 9, 9 }, w);
}
