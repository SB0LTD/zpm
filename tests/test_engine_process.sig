//! engine_process driving the real fake_engine.exe: start, stream, cancel,
//! crash, a slow reader, a full ring, quit, and nothing left running.
//! FAKE_ENGINE names the program; without it these tests are skipped.
const std = @import("std");
const builtin = @import("builtin");
const p = @import("engine_protocol");
const ep = @import("engine_process");
const t = std.testing;

extern "kernel32" fn GetEnvironmentVariableA([*:0]const u8, [*]u8, u32) callconv(.winapi) u32;
extern "kernel32" fn Sleep(u32) callconv(.winapi) void;
extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
extern "kernel32" fn GetProcessId(*anyopaque) callconv(.winapi) u32;
extern "kernel32" fn OpenProcess(u32, c_int, u32) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn WaitForSingleObject(*anyopaque, u32) callconv(.winapi) u32;
extern "kernel32" fn CloseHandle(*anyopaque) callconv(.winapi) c_int;
extern "kernel32" fn GetProcessHandleCount(*anyopaque, *u32) callconv(.winapi) c_int;
extern "kernel32" fn GetCurrentProcess() callconv(.winapi) *anyopaque;

var engine: ep.Process = undefined;
var ready = false;
var path: [1024]u8 = undefined;

fn start(args: []const []const u8) !void {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const n = GetEnvironmentVariableA("FAKE_ENGINE", &path, path.len);
    if (n == 0 or n >= path.len) return error.SkipZigTest;
    if (!ready) engine.init();
    ready = true;
    try engine.start(.{ .program = path[0..n], .args = args });
}

fn next() !ep.Event {
    const from = GetTickCount64();
    while (GetTickCount64() - from < 10_000) {
        const epoch = engine.arrived.epoch.load(.acquire);
        if (engine.poll()) |event| return event;
        engine.arrived.wait(epoch, 100);
    }
    return error.TimedOut;
}

fn until(comptime kind: std.meta.Tag(p.Event)) !@FieldType(p.Event, @tagName(kind)) {
    while (true) switch (try next()) {
        .engine => |event| if (event == kind) return @field(event, @tagName(kind)),
        .exited => return error.Exited,
        .bad_line => |why| {
            std.debug.print("bad line: {s}\n", .{why});
            return error.BadLine;
        },
    };
}

fn exited() !ep.Exit {
    while (true) switch (try next()) {
        .exited => |exit| return exit,
        else => {},
    };
}

fn ask(id: u64, content: []const u8) !void {
    try engine.send(.{ .generate = .{ .id = id, .messages = &.{.{ .role = .user, .content = content }} } });
}

test "an answer from another process, options with spaces and quotes, quit" {
    try start(&.{ "--model", "A \\\"model\" \\ caf\u{e9}\\", "--context", "2048", "--load-ms", "20" });
    defer engine.stop(1000);
    const is = try until(.ready);
    try t.expectEqualStrings("A \\\"model\" \\ caf\u{e9}\\", is.model);
    try t.expectEqual(2048, is.context);
    try t.expect(is.features.cancel);
    try ask(1, "hi \u{1F600}");
    var got: [64]u8 = undefined;
    var n: usize = 0;
    while (true) switch ((try next()).engine) {
        .delta => |delta| {
            @memcpy(got[n..][0..delta.text.len], delta.text);
            n += delta.text.len;
        },
        .done => |done| {
            try t.expectEqual(p.Reason.stop, done.reason);
            break;
        },
        else => {},
    };
    try t.expectEqualStrings("You said: hi \u{1F600}", got[0..n]);
    var log: [64]u8 = undefined;
    try t.expectEqualStrings("fake_engine: loading\n", engine.errorTail(&log));
    try engine.quit();
    try t.expectError(error.NotRunning, ask(2, "late"));
    try t.expectEqual(ep.Exit{ .code = 0, .how = .finished, .asked = true }, try exited());
    try t.expect(engine.poll() == null);
}

test "cancel arrives while the engine writes and while it reads" {
    try start(&.{ "--token-ms", "2", "--prefill-ms", "100" });
    defer engine.stop(1000);
    try ask(1, "/long 3000");
    _ = try until(.delta);
    try engine.cancel(1);
    try t.expectEqual(p.Reason.cancelled, (try until(.done)).reason);
    try ask(2, "x" ** 3000);
    _ = try until(.prefill);
    try engine.cancel(2);
    const done = try until(.done);
    try t.expectEqual(p.Reason.cancelled, done.reason);
    try t.expectEqual(0, done.output_tokens);
}

test "a crash, a failed load and an exit code are told apart" {
    try start(&.{});
    try ask(1, "/crash");
    const crash = try exited();
    try t.expectEqual(ep.How.crashed, crash.how);
    try t.expect(!crash.asked);
    engine.stop(0);
    try start(&.{});
    try ask(1, "/exit 7");
    try t.expectEqual(ep.Exit{ .code = 7, .how = .failed, .asked = false }, try exited());
    engine.stop(0);
    try start(&.{ "--scenario", "load-error" });
    try t.expectEqualStrings("load_failed", (try until(.failed)).code);
    try t.expectEqual(ep.Exit{ .code = 1, .how = .failed, .asked = false }, try exited());
    engine.stop(0);
    try start(&.{ "--scenario", "load-crash" });
    try t.expectEqual(ep.How.crashed, (try exited()).how);
    engine.stop(0);
}

test "a slow reader gets every event, in order, from a full ring" {
    try start(&.{ "--scenario", "flood" });
    _ = try until(.ready);
    Sleep(300);
    for (0..20_000) |i| {
        try t.expectEqual(i, (try until(.prefill)).done);
        if (i % 5000 == 0) Sleep(30);
    }
    // The ring is full now and the engine waits at its pipe.
    const from = GetTickCount64();
    engine.stop(0);
    try t.expect(GetTickCount64() - from < 2000);
    try t.expect(engine.poll() == null);
}

test "text longer than a slot comes in whole characters, and nothing is lost" {
    try start(&.{ "--scenario", "big-delta" });
    defer engine.stop(1000);
    var total: usize = 0;
    while (total < 100_000) {
        const delta = try until(.delta);
        try t.expect(std.unicode.utf8ValidateSlice(delta.text));
        total += delta.text.len;
    }
    try t.expectEqual(100_000, total);
    _ = try until(.ready);
}

test "what is not the protocol is reported and passed over" {
    try start(&.{ "--scenario", "garbage" });
    defer engine.stop(1000);
    var bad: usize = 0;
    while (true) switch (try next()) {
        .bad_line => bad += 1,
        .engine => |event| if (event == .ready) break,
        .exited => return error.Exited,
    };
    try t.expectEqual(3, bad);
    try t.expectEqual(1, engine.unknown_events.load(.monotonic));
}

test "an engine that hangs or falls silent is ended" {
    try start(&.{ "--scenario", "hang" });
    _ = try until(.ready);
    // It never reads: requests queue here until there is no room.
    const big = "y" ** 900_000;
    try ask(1, big);
    try ask(2, big);
    try t.expectError(error.OutgoingFull, ask(3, big));
    try engine.cancel(1);
    const from = GetTickCount64();
    engine.stop(100);
    try t.expect(GetTickCount64() - from < 2000);
    try start(&.{ "--scenario", "close-output" });
    try t.expectEqual(ep.How.killed, (try exited()).how);
    engine.stop(0);
}

test "many starts leave no process and no handle behind" {
    try start(&.{});
    engine.stop(1000);
    var before: u32 = 0;
    _ = GetProcessHandleCount(GetCurrentProcess(), &before);
    for (0..10) |i| {
        try start(&.{ "--token-ms", "5" });
        try t.expectError(error.AlreadyRunning, start(&.{}));
        const id = GetProcessId(engine.process.?);
        if (i % 2 == 0) try ask(1, "/long 5000");
        engine.stop(if (i % 3 == 0) 0 else 1000);
        if (OpenProcess(0x00100000, 0, id)) |handle| {
            defer _ = CloseHandle(handle);
            try t.expectEqual(0, WaitForSingleObject(handle, 2000));
        }
    }
    var after: u32 = 0;
    _ = GetProcessHandleCount(GetCurrentProcess(), &after);
    try t.expect(after <= before + 2);
}

test "what an engine started does not keep its end from being seen" {
    try start(&.{});
    engine.stop(1000);
    // cmd ends at once; what it leaves behind holds the pipes for 20 seconds.
    try engine.start(.{ .program = "C:\\Windows\\System32\\cmd.exe", .args = &.{ "/c", "start", "/b", "ping", "-n", "20", "127.0.0.1" } });
    const from = GetTickCount64();
    try t.expectEqual(ep.How.finished, (try exited()).how);
    try t.expect(GetTickCount64() - from < 5000);
    engine.stop(0);
}

test "programs that cannot start" {
    try start(&.{});
    engine.stop(1000);
    try t.expectError(error.NotFound, engine.start(.{ .program = "C:\\no such\\engine.exe" }));
    try t.expectError(error.BadPath, engine.start(.{ .program = "" }));
    try t.expectError(error.CommandTooLong, engine.start(.{ .program = "C:\\x.exe", .args = &.{"a" ** 33_000} }));
    try t.expectError(error.NotRunning, engine.quit());
}

test "Windows paths as WSL sees them" {
    var out: [64]u8 = undefined;
    for ([_][2][]const u8{
        .{ "C:\\a b\\c.gguf", "/mnt/c/a b/c.gguf" },
        .{ "d:/x", "/mnt/d/x" },
        .{ "\\\\?\\E:\\y", "/mnt/e/y" },
        .{ "\\\\wsl.localhost\\Ubuntu\\home\\me", "/home/me" },
        .{ "\\\\wsl$\\Ubuntu\\tmp", "/tmp" },
        .{ "/already/there", "/already/there" },
    }) |pair| try t.expectEqualStrings(pair[1], try ep.toWslPath(pair[0], &out));
    for ([_][]const u8{ "", "relative\\x", "C:x", "\\\\server\\share\\x", "\\\\wsl$\\Ubuntu" }) |bad| try t.expectError(error.BadPath, ep.toWslPath(bad, &out));
    try t.expectError(error.PathTooLong, ep.toWslPath("C:\\" ++ "x" ** 64, &out));
}
