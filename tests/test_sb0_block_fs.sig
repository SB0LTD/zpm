//! SB0 block_fs contracts on the host, against an in-memory block window with
//! a power-cut model: every write since the last completed flush may be lost
//! or land in any order (512-byte sectors are atomic).
//!
//! 1. A RamSQL-shaped durable workload (writer lock, WAL appends and syncs,
//!    checkpoint image publishNew, manifest replaceAtomic, a reader keeping a
//!    removed WAL open, truncation, a backup copy, retirement) runs once to
//!    completion; after every commit the durable image is mounted on a second
//!    instance and its namespace digest recorded per commit sequence.
//! 2. The same workload is cut at EVERY device write and flush. For each cut
//!    the post-crash image is built with several policies (nothing pending
//!    survives, everything survives in order, and random subsets in random
//!    order); mounting it must succeed, pass the structural check, equal the
//!    snapshot of the last completed commit or of the one in flight, and
//!    accept a new durable write afterwards.
//! 3. Targeted cases: torn newest slot, two damaged slots, never-formatted
//!    window, full window with rollback, handle and lock rules.
const std = @import("std");
const block_fs = @import("sb0_block_fs");

var assertions: usize = 0;
fn check(ok: bool, what: []const u8) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("block_fs contract failed: {s}\n", .{what});
        return error.BlockFsContract;
    }
}

const metadata_bytes = 8192;
const block_bytes = 4096;
const data_blocks = 256;
const device_bytes = 2 * metadata_bytes + data_blocks * block_bytes;
const cfg: block_fs.Config = .{
    .block_bytes = block_bytes,
    .max_blocks = data_blocks,
    .max_files = 16,
    .max_open = 16,
    .max_extents = 8,
    .name_bytes = 64,
    .metadata_bytes = metadata_bytes,
    .io_bytes = 16 * 1024,
    .min_chunk_blocks = 2,
    .max_chunk_blocks = 8,
};

const sector = 512;
const max_pending = 8192;

/// Power-cut block window.
const FakeDevice = struct {
    size_bytes: u64 = device_bytes,
    max_transfer: u32 = 16 * 1024,
    durable: [device_bytes]u8 = undefined,
    visible: [device_bytes]u8 = undefined,
    pending_offset: [max_pending]u64 = undefined,
    pending_data: [max_pending][sector]u8 = undefined,
    pending: usize = 0,
    /// Counted write/flush operations.
    ops: u64 = 0,
    crash_at: ?u64 = null,
    crashed: bool = false,
    fail_flush: bool = false,

    pub const Error = error{ PowerCut, Misaligned, OutOfRange, Overflow };

    fn wipe(self: *FakeDevice) void {
        @memset(&self.durable, 0);
        @memset(&self.visible, 0);
        self.pending = 0;
        self.ops = 0;
        self.crash_at = null;
        self.crashed = false;
        self.fail_flush = false;
    }
    fn fromImage(self: *FakeDevice, media: []const u8) void {
        self.wipe();
        @memcpy(&self.durable, media);
        @memcpy(&self.visible, media);
    }
    fn tick(self: *FakeDevice) Error!void {
        if (self.crashed) return error.PowerCut;
        if (self.crash_at) |at| if (self.ops == at) {
            self.crashed = true;
            return error.PowerCut;
        };
        self.ops += 1;
    }
    fn validate(self: *const FakeDevice, offset: u64, len: usize) Error!void {
        if (offset % sector != 0 or len % sector != 0 or len == 0 or len > self.max_transfer) return error.Misaligned;
        if (offset + len > device_bytes) return error.OutOfRange;
    }
    pub fn read(self: *FakeDevice, offset: u64, out: []u8) Error!void {
        if (self.crashed) return error.PowerCut;
        try self.validate(offset, out.len);
        @memcpy(out, self.visible[@intCast(offset)..][0..out.len]);
    }
    pub fn write(self: *FakeDevice, offset: u64, bytes: []const u8) Error!void {
        try self.validate(offset, bytes.len);
        try self.tick();
        const at: usize = @intCast(offset);
        @memcpy(self.visible[at..][0..bytes.len], bytes);
        var done: usize = 0;
        while (done < bytes.len) : (done += sector) {
            if (self.pending == max_pending) return error.Overflow;
            self.pending_offset[self.pending] = offset + done;
            @memcpy(&self.pending_data[self.pending], bytes[done..][0..sector]);
            self.pending += 1;
        }
    }
    pub fn flush(self: *FakeDevice) Error!void {
        try self.tick();
        if (self.fail_flush) return error.PowerCut;
        @memcpy(&self.durable, &self.visible);
        self.pending = 0;
    }

    const Policy = union(enum) { none, all, random: u64 };

    /// The media after a power cut under `policy`.
    fn powerCut(self: *const FakeDevice, policy: Policy, out: *[device_bytes]u8) void {
        @memcpy(out, &self.durable);
        switch (policy) {
            .none => {},
            .all => for (0..self.pending) |i| {
                @memcpy(out[@intCast(self.pending_offset[i])..][0..sector], &self.pending_data[i]);
            },
            .random => |seed| {
                var order: [max_pending]u16 = undefined;
                for (0..self.pending) |i| order[i] = @intCast(i);
                var prng = std.Random.DefaultPrng.init(seed);
                const random = prng.random();
                random.shuffle(u16, order[0..self.pending]);
                for (order[0..self.pending]) |i| {
                    if (random.boolean()) @memcpy(out[@intCast(self.pending_offset[i])..][0..sector], &self.pending_data[i]);
                }
            },
        }
    }
};

const Fs = block_fs.BlockFs(FakeDevice, cfg);

var device: FakeDevice = .{};
var verify_device: FakeDevice = .{};
var fs: Fs = .{};
var verify_fs: Fs = .{};
var image: [device_bytes]u8 = undefined;

// ── Namespace digest ────────────────────────────────────────────────────

fn digestOf(store: *Fs) !u64 {
    var total: u64 = 0;
    var count: u64 = 0;
    var index: usize = 0;
    var buffer: [4096]u8 = undefined;
    while (store.nameAt(index)) |name| : (index += 1) {
        var hasher = std.hash.Wyhash.init(17);
        hasher.update(name);
        const handle = try store.open(name, .{});
        defer store.close(handle) catch {};
        const size = try store.length(handle);
        hasher.update(std.mem.asBytes(&size));
        var offset: u64 = 0;
        while (offset < size) {
            const n = try store.readAt(handle, offset, &buffer);
            if (n == 0) return error.ShortRead;
            hasher.update(buffer[0..n]);
            offset += n;
        }
        total +%= hasher.final();
        count += 1;
    }
    return total ^ (count *% 0x9e3779b97f4a7c15);
}

/// Mount `bytes` on the verifier and digest it.
fn digestImage(bytes: *const [device_bytes]u8) !u64 {
    verify_device.fromImage(bytes);
    try verify_fs.mount(&verify_device);
    try check(verify_fs.check(), "structure after mount");
    return digestOf(&verify_fs);
}

// ── The workload ────────────────────────────────────────────────────────

const max_commits = 96;
var expected: [max_commits]u64 = undefined;
var recorded: usize = 0;
var recording = false;

fn after() !void {
    if (!recording) return;
    while (recorded <= fs.sequence) : (recorded += 1) {
        // A completed commit flushed: durable media equals what reads see.
        try check(device.pending == 0, "commit leaves nothing pending");
        expected[recorded] = try digestImage(&device.durable);
    }
}

fn record(buffer: []u8, index: usize, salt: u8) []u8 {
    const len = 37 + (index * 911) % 2900;
    for (buffer[0..len], 0..) |*byte, i| byte.* = @truncate(i *% 31 +% index *% 7 +% salt);
    return buffer[0..len];
}

/// RamSQL-shaped: names follow persistence.CheckpointLayout.
fn workload() !void {
    var buffer: [24 * 1024]u8 = undefined;
    const lock = try fs.open("data/db.lock", .{ .create = true, .lock = true });
    try after();
    var wal = try fs.open("data/db.g1.wal", .{ .create = true, .exclusive = true, .lock = true });
    try after();
    for (0..6) |i| {
        try fs.append(wal, record(&buffer, i, 1));
        if (i % 2 == 1) {
            try fs.sync(wal);
            try after();
        }
    }
    // Checkpoint image for generation 2, published as a NEW name.
    {
        const image_file = try fs.open("data/db.g2.image.pending", .{ .create = true, .exclusive = true, .lock = true });
        try after();
        for (buffer[0..20000], 0..) |*byte, i| byte.* = @truncate(i *% 13 +% 5);
        try fs.append(image_file, buffer[0..20000]);
        try fs.sync(image_file);
        try after();
        try fs.close(image_file);
        try fs.rename("data/db.g2.image.pending", "data/db.g2.image", false);
        try after();
    }
    // Manifest publish by atomic replace (first manifest: no target yet).
    try publishManifest(&buffer, 2);
    const wal2 = try fs.open("data/db.g2.wal", .{ .create = true, .exclusive = true, .lock = true });
    try after();
    for (6..12) |i| {
        try fs.append(wal2, record(&buffer, i, 2));
        if (i % 3 == 2) {
            try fs.sync(wal2);
            try after();
        }
    }
    // A shared reader (online backup) keeps the retired WAL readable after
    // the writer deletes it.
    const reader = try fs.open("data/db.g1.wal", .{});
    try fs.close(wal);
    wal = -1;
    try fs.remove("data/db.g1.wal");
    try after();
    {
        const first = record(&buffer, 0, 1);
        var copy: [4096]u8 = undefined;
        const n = try fs.readAt(reader, 0, copy[0..first.len]);
        try check(n == first.len and std.mem.eql(u8, copy[0..n], first), "removed file stays readable through an open handle");
    }
    // Recovery-style truncation of a torn tail, then new appends.
    const before = try fs.length(wal2);
    try fs.truncate(wal2, before - 100);
    try after();
    try fs.append(wal2, record(&buffer, 40, 3));
    try fs.sync(wal2);
    try after();
    // Generation 3 manifest replaces the published one.
    try publishManifest(&buffer, 3);
    try fs.close(reader);
    // Byte-verified backup copy: exclusive temporary, sync, publishNew.
    {
        const tmp = try fs.open("backup/db.wal.tmp", .{ .create = true, .exclusive = true, .lock = true });
        try after();
        const size = try fs.length(wal2);
        var offset: u64 = 0;
        while (offset < size) {
            const n = try fs.readAt(wal2, offset, buffer[0..5000]);
            try fs.append(tmp, buffer[0..n]);
            offset += n;
        }
        try fs.sync(tmp);
        try after();
        try fs.close(tmp);
        try fs.rename("backup/db.wal.tmp", "backup/db.wal", false);
        try after();
    }
    try fs.remove("data/db.g2.image");
    try after();
    try fs.close(wal2);
    try fs.close(lock);
}

fn publishManifest(buffer: []u8, generation: u8) !void {
    var name: [64]u8 = undefined;
    const pending = try std.fmt.bufPrint(&name, "data/db.g{d}.manifest.pending", .{generation});
    const file = try fs.open(pending, .{ .create = true, .exclusive = true, .lock = true });
    try after();
    @memset(buffer[0..120], generation);
    try fs.append(file, buffer[0..120]);
    try fs.sync(file);
    try after();
    try fs.close(file);
    try fs.rename(pending, "data/db.manifest", true);
    try after();
}

fn expectContent(store: *Fs, name: []const u8, bytes: []const u8) !void {
    const handle = try store.open(name, .{});
    defer store.close(handle) catch {};
    try check(try store.length(handle) == bytes.len, "content length");
    var copy: [32 * 1024]u8 = undefined;
    const n = try store.readAt(handle, 0, copy[0..bytes.len]);
    try check(n == bytes.len and std.mem.eql(u8, copy[0..n], bytes), "content bytes");
}

fn referenceRun() !void {
    device.wipe();
    recorded = 0;
    recording = true;
    try fs.mount(&device);
    try after();
    try workload();
    recording = false;
    try check(fs.check(), "structure after the workload");
    // Independent content model of the final state.
    var buffer: [24 * 1024]u8 = undefined;
    var manifest: [120]u8 = undefined;
    @memset(&manifest, 3);
    try expectContent(&fs, "data/db.manifest", &manifest);
    var wal: [32 * 1024]u8 = undefined;
    var len: usize = 0;
    for (6..12) |i| {
        const part = record(&buffer, i, 2);
        @memcpy(wal[len..][0..part.len], part);
        len += part.len;
    }
    len -= 100;
    const tail = record(&buffer, 40, 3);
    @memcpy(wal[len..][0..tail.len], tail);
    len += tail.len;
    try expectContent(&fs, "data/db.g2.wal", wal[0..len]);
    try expectContent(&fs, "backup/db.wal", wal[0..len]);
    try check(!fs.exists("data/db.g1.wal") and !fs.exists("data/db.g2.image") and
        !fs.exists("data/db.g2.image.pending") and !fs.exists("backup/db.wal.tmp"), "retired names are gone");
    // A remount of the final media sees exactly the same namespace.
    try check(try digestImage(&device.durable) == expected[fs.sequence], "remount equals final commit");
    std.debug.print("block_fs reference: {d} commits, {d} device ops\n", .{ fs.sequence, device.ops });
}

fn crashRuns(total_ops: u64) !void {
    const policies = [_]FakeDevice.Policy{ .none, .all, .{ .random = 1 }, .{ .random = 2 }, .{ .random = 3 }, .{ .random = 0xdecaf } };
    var cut: u64 = 0;
    var images: usize = 0;
    while (cut < total_ops) : (cut += 1) {
        device.wipe();
        device.crash_at = cut;
        var completed: u64 = 0;
        run: {
            fs.mount(&device) catch break :run;
            workload() catch break :run;
        }
        completed = fs.sequence;
        try check(device.crashed, "the cut point was reached");
        for (policies) |policy| {
            device.powerCut(policy, &image);
            const digest = try digestImage(&image);
            const in_force = digest == expected[completed];
            const in_flight = completed + 1 < recorded and digest == expected[completed + 1];
            if (!(in_force or in_flight)) std.debug.print("cut {d} policy {any}: completed {d}\n", .{ cut, policy, completed });
            try check(in_force or in_flight, "post-crash state is the last or the in-flight commit");
            // The recovered store keeps working durably.
            const handle = try verify_fs.open("after-crash", .{ .create = true, .lock = true });
            try verify_fs.append(handle, "still durable");
            try verify_fs.sync(handle);
            try verify_fs.close(handle);
            @memcpy(&image, &verify_device.durable);
            verify_device.fromImage(&image);
            try verify_fs.mount(&verify_device);
            try expectContent(&verify_fs, "after-crash", "still durable");
            images += 1;
        }
    }
    std.debug.print("block_fs crash cuts: {d} points x {d} policies = {d} recovered images\n", .{ total_ops, policies.len, images });
}

// ── Targeted cases ──────────────────────────────────────────────────────

fn tornAndCorrupt() !void {
    device.wipe();
    try fs.mount(&device);
    const h = try fs.open("a", .{ .create = true, .lock = true });
    try fs.append(h, "one");
    try fs.sync(h);
    const kept = fs.sequence;
    try fs.append(h, "two");
    try fs.sync(h);
    const newest = fs.sequence;
    // Damage the newest slot's payload: the previous commit stays in force.
    image = device.durable;
    const slot_base: usize = @intCast((newest & 1) * metadata_bytes);
    image[slot_base + 70] ^= 0xff;
    verify_device.fromImage(&image);
    try verify_fs.mount(&verify_device);
    try check(verify_fs.sequence == kept, "torn newest slot falls back to the previous commit");
    try expectContent(&verify_fs, "a", "one");
    // Damage both slots past the first commit: refuse, never reformat.
    image[@intCast((kept & 1) * metadata_bytes + 70)] ^= 0xff;
    verify_device.fromImage(&image);
    try check(verify_fs.mount(&verify_device) == error.Corrupt, "two damaged slots are Corrupt");
    // A never-formatted window is formatted empty.
    @memset(&image, 0);
    verify_device.fromImage(&image);
    try verify_fs.mount(&verify_device);
    try check(verify_fs.nameAt(0) == null and verify_fs.sequence == 1, "blank window formats");
    try fs.close(h);
}

fn handlesAndLocks() !void {
    device.wipe();
    try fs.mount(&device);
    try check(fs.open("missing", .{}) == error.NotFound, "open existing of a missing name");
    const w = try fs.open("db.lock", .{ .create = true, .lock = true });
    try check(fs.open("db.lock", .{ .lock = true }) == error.Busy, "second writer lock is Busy");
    try check(fs.open("db.lock", .{ .create = true, .exclusive = true, .lock = true }) == error.AlreadyExists, "exclusive create of an existing name");
    const r = try fs.open("db.lock", .{});
    try check(fs.append(r, "x") == error.NotWritable, "shared readers cannot write");
    try fs.close(w);
    const w2 = try fs.open("db.lock", .{ .lock = true });
    try fs.close(w2);
    try check(fs.close(w2) == error.InvalidHandle, "a closed handle is stale");
    try fs.close(r);
    try check(fs.rename("nope", "x", false) == error.NotFound, "rename of a missing source");
    const a = try fs.open("a", .{ .create = true, .lock = true });
    const b = try fs.open("b", .{ .create = true, .lock = true });
    try check(fs.rename("a", "b", false) == error.AlreadyExists, "publishNew refuses an existing target");
    try fs.close(a);
    try fs.close(b);
    var long: [65]u8 = @splat('n');
    try check(fs.open(&long, .{ .create = true }) == error.NameTooLong, "names are bounded");
    // StreamFile-style: writable without the lock, truncate to zero.
    const s = try fs.open("export.csv", .{ .create = true, .write = true });
    try fs.append(s, "1,2\n");
    try fs.truncate(s, 0);
    try fs.append(s, "3,4\n");
    try check(try fs.length(s) == 4, "truncate then append");
    try fs.close(s);
    // Growing truncate zero-fills.
    const g = try fs.open("grow", .{ .create = true, .lock = true });
    try fs.append(g, "ab");
    try fs.truncate(g, 1500);
    var out: [1500]u8 = undefined;
    try check(try fs.readAt(g, 0, &out) == 1500 and out[0] == 'a' and out[1] == 'b' and out[2] == 0 and out[1499] == 0, "grow zero-fills");
    try fs.close(g);
    try check(fs.check(), "structure after handle cases");
}

fn fullWindow() !void {
    device.wipe();
    try fs.mount(&device);
    var chunk: [4096]u8 = @splat(0x5a);
    const big = try fs.open("big", .{ .create = true, .lock = true });
    var written: u64 = 0;
    while (true) {
        fs.append(big, &chunk) catch |err| {
            try check(err == error.NoSpace or err == error.TooManyExtents, "full window reports NoSpace or TooManyExtents");
            break;
        };
        written += chunk.len;
    }
    try check(fs.check(), "allocation rollback keeps the structure");
    try check(try fs.length(big) == written, "a failed append leaves the size");
    try fs.sync(big);
    // Space released by a committed remove is reusable.
    try fs.close(big);
    try fs.remove("big");
    const again = try fs.open("again", .{ .create = true, .lock = true });
    try fs.append(again, chunk[0..4096]);
    try fs.sync(again);
    try fs.close(again);
    try check(fs.check(), "structure after reuse");
    // Fragmented window: interleave two files, remove one, grow the other.
    device.wipe();
    try fs.mount(&device);
    const x = try fs.open("x", .{ .create = true, .lock = true });
    const y = try fs.open("y", .{ .create = true, .lock = true });
    for (0..12) |_| {
        try fs.append(x, &chunk);
        try fs.append(y, &chunk);
    }
    try fs.sync(x);
    try fs.close(x);
    try fs.remove("x");
    for (0..24) |_| try fs.append(y, &chunk);
    try fs.sync(y);
    try check(try fs.length(y) == 36 * 4096 and fs.check(), "growth into freed fragments");
    var copy: [4096]u8 = undefined;
    try check(try fs.readAt(y, 35 * 4096, &copy) == 4096 and copy[4095] == 0x5a, "fragmented read");
    try fs.close(y);
}

fn failedFlushFailsClosed() !void {
    device.wipe();
    try fs.mount(&device);
    const h = try fs.open("w", .{ .create = true, .lock = true });
    try fs.append(h, "abc");
    device.fail_flush = true;
    try check(fs.sync(h) == error.DeviceFlushFailed, "a failed flush is reported");
    device.fail_flush = false;
    try check(fs.append(h, "d") == error.Failed and fs.sync(h) == error.Failed, "the store refuses writes after a failed commit");
    try fs.close(h);
}

pub fn main() !void {
    try referenceRun();
    const total = device.ops;
    try crashRuns(total);
    try tornAndCorrupt();
    try handlesAndLocks();
    try fullWindow();
    try failedFlushFailsClosed();
    std.debug.print("sb0 block_fs contract: {d} assertions passed\n", .{assertions});
}
