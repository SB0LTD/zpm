//! Native SB0X smoke app for the hosted-parity platform backends. Build:
//!   sig build-exe -target aarch64-sb0 -OReleaseSmall -fno-stack-check
//!     -fno-stack-protector -fno-unwind-tables --dep db_file --dep tcp_server
//!     --dep entropy --dep wall_clock --dep worker_thread --dep page_region
//!     --dep lane_pool -Mroot=tests/sb0_platform_smoke.sig -M<name>=<path>...
//! (tools/check_sb0_platform.sh). Compiling it proves every SB0 prong
//! type-checks for aarch64-sb0; booted under Galaxy it prints one
//! "SB0-PLATFORM <backend> ok|unavailable|FAIL" line per backend and exits
//! with the failure count. "unavailable" is a kernel without the pending
//! ABI call (the backend returned its documented unavailable error).
const db_file = @import("db_file");
const tcp = @import("tcp_server");
const entropy = @import("entropy");
const wall_clock = @import("wall_clock");
const threads = @import("worker_thread");
const pages = @import("page_region");
const lane_pool = @import("lane_pool");
const sys = @import("sb0_sys");
const machine = @import("machine_resources");

pub const sb0_page_arena_bytes: usize = 8 * 1024 * 1024;

var failures: u64 = 0;

fn report(name: []const u8, state: []const u8) void {
    var line: [96]u8 = undefined;
    var at: usize = 0;
    for ([_][]const u8{ "SB0-PLATFORM ", name, " ", state, "\n" }) |part| {
        @memcpy(line[at..][0..part.len], part);
        at += part.len;
    }
    sys.debugPrint(line[0..at]);
}

fn verdict(name: []const u8, ok: bool) void {
    if (!ok) failures += 1;
    report(name, if (ok) "ok" else "FAIL");
}

var counter: threads.Mutex = .{};
var total: u64 = 0;
fn worker(_: ?*anyopaque) void {
    for (0..1000) |_| {
        counter.lock();
        total += 1;
        counter.unlock();
    }
}

var lanes: lane_pool.LanePool(2) = .{};
var lane_hits: [3]u32 = @splat(0);
fn laneTask(_: *anyopaque, lane: usize, _: usize) void {
    lane_hits[lane] += 1;
}

fn files() !void {
    var lock: db_file.WriterLock = .{};
    try lock.acquire("smoke.lock");
    defer lock.close();
    db_file.remove("smoke.wal") catch {};
    var wal = try db_file.File.createExclusive("smoke.wal");
    defer wal.close();
    try wal.appendAll("record-1;");
    try wal.sync();
    try wal.appendAll("record-2;");
    try wal.sync();
    var back: [18]u8 = undefined;
    if (try wal.readAt(0, &back) != back.len or !eql(&back, "record-1;record-2;")) return error.Readback;
    var manifest = try db_file.File.createExclusive("smoke.manifest.pending");
    try manifest.appendAll("generation=1");
    try manifest.sync();
    manifest.close();
    try db_file.replaceAtomic("smoke.manifest.pending", "smoke.manifest");
    var shared = try db_file.File.openReadShared("smoke.manifest");
    defer shared.close();
    if (try shared.length() != "generation=1".len) return error.Readback;
    var named: [32]u8 = undefined;
    const n = try db_file.readNamed("smoke.manifest", &named);
    if (!eql(named[0..n], "generation=1")) return error.Readback;
    if (db_file.readNamed("smoke.absent", &named)) |_| return error.Readback else |err| if (err != error.FileNotFound) return err;
}

fn eql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x != y) return false;
    return true;
}

// Sig 0.6.12's SB0X linker takes the entry from `_start` (or sb0_entry).
comptime {
    @export(&nativeMain, .{ .name = "_start" });
}

export fn nativeMain() callconv(.c) noreturn {
    sys.debugPrint("SB0-PLATFORM start\n");
    const features = sys.features();
    report("abi-revision-1", if (sys.bhb()) |block| (if (block.abi_revision >= 1) "yes" else "no") else "no-bhb");
    report("feature-tcp", if (features.tcp_queue) "yes" else "no");
    report("feature-storage-flush", if (features.storage_flush) "yes" else "no");
    // Entropy.
    var random: [64]u8 = undefined;
    if (entropy.fill(&random)) |_| verdict("entropy", true) else |err| switch (err) {
        error.EntropyUnavailable => report("entropy", "unavailable"),
        else => verdict("entropy", false),
    }
    // Clocks.
    if (wall_clock.nowUs()) |us| verdict("wall_clock", us > 1_600_000_000_000_000) else |_| report("wall_clock", "unavailable");
    if (wall_clock.monotonicNs()) |a| {
        const b = wall_clock.monotonicNs() catch 0;
        verdict("monotonic", b >= a);
    } else |_| report("monotonic", "unavailable");
    // Memory.
    if (pages.reserve(3 * 4096 + 5)) |region_value| {
        var region = region_value;
        region.bytes[region.bytes.len - 1] = 7;
        const zeroed = region.bytes[0] == 0;
        region.tryClose() catch {};
        verdict("page_region", zeroed and region.bytes.len == 0);
    } else |_| verdict("page_region", false);
    // Threads (only with the root's sb0_native_threads), timer sleep, lanes.
    if (threads.available) {
        var pool: [2]threads.Thread = .{ .{}, .{} };
        var started = true;
        for (&pool) |*thread| thread.start(&worker, null) catch {
            started = false;
        };
        for (&pool) |*thread| thread.join() catch {
            started = false;
        };
        verdict("worker_thread", started and total == 2000);
    } else report("worker_thread", "single-threaded");
    if (wall_clock.monotonicNs()) |before| {
        threads.sleepMicroseconds(2000);
        const after = wall_clock.monotonicNs() catch before;
        verdict("sleep_us", after - before >= 2_000_000);
    } else |_| report("sleep_us", "unavailable");
    if (lanes.start(2, 3, null)) |_| {
        var arg: u8 = 0;
        const used = lanes.run(2, &laneTask, &arg);
        lanes.stop();
        verdict("lane_pool", used >= 1 and lane_hits[0] == 1);
    } else |_| verdict("lane_pool", false);
    // Machine observation.
    var scratch: [6 * 64]u8 align(16) = undefined;
    if (machine.Buffers.partition(&scratch)) |buffers| {
        if (machine.observe(buffers, 0)) |seen| verdict("machine_resources", seen.machine.usable_cpus == 1 and seen.machine.physical_total == sb0_page_arena_bytes) else |_| verdict("machine_resources", false);
    } else |_| verdict("machine_resources", false);
    // Durable files.
    if (files()) |_| verdict("db_file", true) else |err| switch (err) {
        error.FileOpenFailed => report("db_file", "unavailable"),
        else => verdict("db_file", false),
    }
    // TCP listener on a kernel-assigned port.
    tcp.init() catch {};
    if (tcp.listen(.{ 0, 0, 0, 0 }, 15432)) |listener| {
        const port = tcp.localPort(listener) catch 0;
        var none: [0]tcp.Socket = .{};
        _ = tcp.waitMasked(listener, &none, &.{}, &.{}, 1) catch {};
        const idle = (tcp.accept(listener) catch null) == null and tcp.peerIpv4(listener) == null;
        tcp.close(listener);
        verdict("tcp_server", port == 15432 and idle);
    } else |err| switch (err) {
        error.UnsupportedPlatform => report("tcp_server", "unavailable"),
        else => verdict("tcp_server", false),
    }
    // A waker over tcp_pair (ABI revision 2) wakes a wait at once.
    var waker: tcp.Waker = .{};
    if (waker.open()) |_| {
        var none_r = [1]bool{false};
        var none_w = [1]bool{false};
        const quiet = !(tcp.waitMasked(waker.receiver, &.{tcp.invalid_socket}, &none_r, &none_w, 0) catch true);
        waker.notify();
        const woke = tcp.waitMasked(waker.receiver, &.{tcp.invalid_socket}, &none_r, &none_w, 100) catch false;
        waker.drain();
        waker.close();
        verdict("tcp_pair_waker", quiet and woke);
    } else |err| switch (err) {
        error.UnsupportedPlatform => report("tcp_pair_waker", "unavailable"),
        else => verdict("tcp_pair_waker", false),
    }
    sys.processExit(failures);
}
