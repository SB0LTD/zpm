//! Apple's graphics chip behind the calls of NVIDIA's driver: memory, copies,
//! kernels, events. An engine that has kernels for NVIDIA cards (PTX) and asks
//! the driver for its functions by name works on a Mac as it is; the kernels
//! become Metal when they are first started (gpu/ptx_msl.sig).
//!
//! What differs, and how it is met:
//! - The chip and the processor have the same memory. Copies are plain copies
//!   when the chip has nothing to do, and wait in its queue otherwise.
//! - There is one queue. Everything, also what was given to a stream, happens
//!   in the order in which it was asked for, so waiting for an event of
//!   another stream is already done.
//! - Work is handed over in parts ("command buffers"); an event is the end of
//!   a part, and its time the end of that part.
//! - Addresses are Metal's own (`gpuAddress`, macOS 13), so a kernel may
//!   count with them. Chips before Apple's own have no such memory: there is
//!   no card then, and engines use the processor.
//!
//! No heap of ours: fixed tables; Metal keeps its own things itself.
const std = @import("std");
const builtin = @import("builtin");
const objc = @import("objc");
const ptx_msl = @import("ptx_msl");

const send = objc.send;
const Id = objc.Id;

// cuda.h
const ok = 0;
const invalid_value = 1;
const out_of_memory = 2;
const not_initialized = 3;
const no_device = 100;
const invalid_image = 200;
const not_found = 500;
const not_ready = 600;
const launch_failed = 719;

pub const Library = opaque {};
var there: u8 = 0;

/// As LoadLibraryExA: the driver's name gives this file, when the Mac has a
/// chip that can do it.
pub fn loadLibrary(name: [*:0]const u8, _: ?*anyopaque, _: u32) ?*Library {
    if (comptime builtin.os.tag != .macos) return null;
    if (!std.mem.eql(u8, std.mem.span(name), "nvcuda.dll")) return null;
    lock();
    defer unlock();
    return if (ready()) @ptrCast(&there) else null;
}
/// As GetProcAddress. A name that is not here is null, as there.
pub fn find(_: *Library, name: [*:0]const u8) ?*const anyopaque {
    const wanted = std.mem.span(name);
    inline for (@typeInfo(calls).@"struct".decl_names) |n| if (std.mem.eql(u8, n, wanted)) return @ptrCast(&@field(calls, n));
    return null;
}

// ── State ───────────────────────────────────────────────────────────────────

const Dimensions = extern struct { w: usize, h: usize, d: usize };
const Buffer = struct { id: Id = null, address: u64 = 0, bytes: u64 = 0, host: [*]u8 = undefined };
const Function = struct {
    name: []const u8 = "",
    text: []const u8 = "",
    module: u8 = 0,
    pipe: Id = null,
    made: ptx_msl.Made = undefined,
};
const Module = struct { used: bool = false, text: []const u8 = "", constants: Id = null, constants_address: u64 = 0 };
/// A part of the work that the chip has, or had.
const Part = struct { id: Id = null, number: u64 = 0 };
const Event = struct { used: bool = false, part: u64 = 0 };

const most_parts = 48;
/// Blocks of a kernel with much shared memory that run at once.
const spill_blocks = 512;
const staging_bytes = 8 << 20;

const State = struct {
    device: Id = null,
    queue: Id = null,
    name: [128]u8 = @splat(0),
    buffers: [64]Buffer = @splat(.{}),
    modules: [8]Module = @splat(.{}),
    functions: [512]Function = @splat(.{}),
    events: [1024]Event = @splat(.{}),
    /// The end of each of the last parts, in seconds of the chip's clock.
    ends: [4096]f64 = @splat(0),
    parts: [most_parts]Part = @splat(.{}),
    /// Numbers of parts: handed over, and known to be done.
    given: u64 = 0,
    done: u64 = 0,
    /// The part being written, and what is open in it.
    now: Id = null,
    coder: Id = null,
    blit: Id = null,
    in_part: u32 = 0,
    pipe: Id = null,
    staging: Id = null,
    staged: usize = 0,
    spill: Id = null,
    spill_bytes: usize = 0,
    /// The first thing that failed since it was last asked.
    failed: c_int = 0,
    tried: bool = false,
};
var s: State = .{};
/// What a failed start or translation said, for who looks for the reason.
var said: [2048]u8 = undefined;
var said_len: usize = 0;
pub fn trouble() []const u8 {
    return said[0..said_len];
}
fn say(comptime format: []const u8, args: anytype) void {
    said_len = (std.fmt.bufPrint(&said, format, args) catch @as([]u8, &said)).len;
}

const Mutex = extern struct { sig: c_long = 0x32AAABA7, rest: [56]u8 = @splat(0) };
extern "c" fn pthread_mutex_lock(*Mutex) c_int;
extern "c" fn pthread_mutex_unlock(*Mutex) c_int;
var mutex: Mutex = .{};
fn lock() void {
    _ = pthread_mutex_lock(&mutex);
}
fn unlock() void {
    _ = pthread_mutex_unlock(&mutex);
}

/// Opens the chip once.
fn ready() bool {
    if (s.tried) return s.device != null;
    s.tried = true;
    const pool = objc.Pool.open();
    defer pool.close();
    if (!objc.framework("Metal")) return false;
    const create = objc.symbol(*const fn () callconv(.c) Id, "MTLCreateSystemDefaultDevice") orelse return false;
    const device = create() orelse return false;
    // Apple's own chips (MTLGPUFamilyApple5; every Mac of Apple's has more,
    // a Mac in a virtual machine says this one).
    if (send(objc.Bool, device, "supportsFamily:", .{@as(isize, 1005)}) == 0) return false;
    s.staging = send(Id, device, "newBufferWithLength:options:", .{ @as(usize, staging_bytes), @as(usize, 0) });
    if (s.staging == null or send(objc.Bool, s.staging, "respondsToSelector:", .{objc.selector("gpuAddress")}) == 0) return false;
    s.queue = send(Id, device, "newCommandQueue", .{});
    if (s.queue == null) return false;
    _ = objc.utf8(send(Id, device, "name", .{}), s.name[0 .. s.name.len - 1]);
    s.device = device;
    return true;
}

// ── Work in parts ───────────────────────────────────────────────────────────

fn endCoder() void {
    for ([_]Id{ s.coder, s.blit }) |c| if (c != null) {
        send(void, c, "endEncoding", .{});
        send(void, c, "release", .{});
    };
    s.coder = null;
    s.blit = null;
    s.pipe = null;
}
fn part() Id {
    if (s.now == null) {
        s.now = send(Id, send(Id, s.queue, "commandBuffer", .{}), "retain", .{});
        s.in_part = 0;
    }
    return s.now;
}
/// Gives what was written to the chip.
fn give() void {
    if (s.now == null) return;
    endCoder();
    if (s.given - s.done >= most_parts) waitFor(s.given - most_parts + 1);
    s.given += 1;
    s.parts[@intCast(s.given % most_parts)] = .{ .id = s.now, .number = s.given };
    send(void, s.now, "commit", .{});
    s.now = null;
}
/// Notes the parts that are done without waiting.
fn look() void {
    while (s.done < s.given) {
        const p = &s.parts[@intCast((s.done + 1) % most_parts)];
        // 4: completed, 5: failed
        const how = send(usize, p.id, "status", .{});
        if (how < 4) return;
        finish(p, how == 5);
    }
}
fn finish(p: *Part, bad: bool) void {
    if (bad and s.failed == 0) {
        s.failed = launch_failed;
        var room: [1024]u8 = undefined;
        say("Metal: {s}", .{objc.utf8(send(Id, send(Id, p.id, "error", .{}), "localizedDescription", .{}), &room) orelse "the work was ended"});
    }
    s.ends[@intCast(p.number % s.ends.len)] = send(f64, p.id, "GPUEndTime", .{});
    send(void, p.id, "release", .{});
    p.id = null;
    s.done = p.number;
}
fn waitFor(number: u64) void {
    while (s.done < number) {
        const p = &s.parts[@intCast((s.done + 1) % most_parts)];
        send(void, p.id, "waitUntilCompleted", .{});
        finish(p, send(usize, p.id, "status", .{}) == 5);
    }
}
/// All is done; what failed since the last time.
fn settle() c_int {
    give();
    waitFor(s.given);
    s.staged = 0;
    defer s.failed = 0;
    return s.failed;
}
fn idle() bool {
    if (s.now != null) return false;
    look();
    return s.done == s.given;
}
/// After something was written: soon when the chip is about to run dry, in
/// larger parts when it has enough.
fn written() void {
    s.in_part += 1;
    if (s.in_part < 4) return;
    look();
    if (s.given - s.done < 2 or s.in_part >= 48) give();
}

fn bufferAt(address: u64, bytes: u64) ?struct { *Buffer, usize } {
    for (&s.buffers) |*b| if (b.id != null and address >= b.address and address - b.address <= b.bytes and bytes <= b.bytes - (address - b.address)) return .{ b, @intCast(address - b.address) };
    return null;
}
fn bufferOf(host: *const anyopaque, bytes: u64) ?struct { *Buffer, usize } {
    const at = @intFromPtr(host);
    for (&s.buffers) |*b| {
        const from = @intFromPtr(b.host);
        if (b.id != null and at >= from and at - from <= b.bytes and bytes <= b.bytes - (at - from)) return .{ b, at - from };
    }
    return null;
}
fn blitter() Id {
    if (s.blit == null) {
        endCoder();
        s.blit = send(Id, send(Id, part(), "blitCommandEncoder", .{}), "retain", .{});
    }
    return s.blit;
}
fn copy(from: Id, at: usize, to: Id, to_at: usize, bytes: usize) void {
    send(void, blitter(), "copyFromBuffer:sourceOffset:toBuffer:destinationOffset:size:", .{ from, at, to, to_at, bytes });
    written();
}
fn fours(a: usize, b: usize, c: usize) bool {
    return (a | b | c) % 4 == 0;
}

fn allocate(bytes: usize) ?*Buffer {
    const free = for (&s.buffers) |*b| {
        if (b.id == null) break b;
    } else return null;
    if (bytes == 0 or bytes > send(usize, s.device, "maxBufferLength", .{})) return null;
    const id = send(Id, s.device, "newBufferWithLength:options:", .{ bytes, @as(usize, 0) }) orelse return null;
    free.* = .{ .id = id, .address = send(u64, id, "gpuAddress", .{}), .bytes = bytes, .host = @ptrCast(send(Id, id, "contents", .{}).?) };
    // A new coder must know of it.
    endCoder();
    return free;
}
fn release(b: *Buffer) c_int {
    const code = settle();
    send(void, b.id, "release", .{});
    b.* = .{};
    return code;
}

/// Numbers along the inner side that a product has in shared memory at once:
/// 64 or 32. For tools that measure.
pub var depth: u32 = 64;
/// The products of matrices in Apple's own instructions; null: there are none
/// for this kernel, and it runs as it was translated.
fn byHand(name: []const u8, out: []u8, shared: *u32) ?[]const u8 {
    const Head = struct { part: u8, kind: ?usize = null, many: u8 = 1, lanes: u8 = 128, kept: u8 = 0, x_down: bool = false, w_down: bool = false };
    var found: ?Head = null;
    for ([_]struct { []const u8, Head }{
        .{ "sbai_multiply_half", .{ .part = 4, .kind = 0 } },
        .{ "sbai_multiply_brain", .{ .part = 4, .kind = 1 } },
        .{ "sbai_convolve_half", .{ .part = 5, .kind = 0 } },
        .{ "sbai_attend_half", .{ .part = 8, .kind = 0 } },
        .{ "sbai_attend_half_64", .{ .part = 8, .kind = 0, .lanes = 64 } },
        .{ "sbai_attend_brain", .{ .part = 8, .kind = 1 } },
        .{ "decoder_attend_f16", .{ .part = 7 } },
        .{ "decoder_attend_q8", .{ .part = 7, .kept = 1 } },
        .{ "decoder_attend_q4", .{ .part = 7, .kept = 2 } },
        .{ "train_product", .{ .part = 6 } },
        .{ "train_product_back", .{ .part = 6, .w_down = true } },
        .{ "train_product_grad", .{ .part = 6, .x_down = true, .w_down = true } },
    }) |x| {
        if (std.mem.eql(u8, name, x[0])) found = x[1];
    }
    for ([_]struct { []const u8, Head }{
        .{ "decoder_product_", .{ .part = 1 } },
        .{ "decoder_vector_", .{ .part = 2 } },
        .{ "decoder_vectors_", .{ .part = 2, .many = 4 } },
        .{ "decoder_expert_", .{ .part = 3 } },
    }) |x| {
        if (!std.mem.startsWith(u8, name, x[0])) continue;
        for ([_][]const u8{ "f16", "bf16", "q4_0", "q8_0", "q4_k", "q5_k", "q6_k" }, 0..) |kind, i| if (std.mem.eql(u8, name[x[0].len..], kind)) {
            found = x[1];
            found.?.kind = i;
        };
    }
    const head = found orelse return null;
    shared.* = switch (head.part) {
        2, 3 => 8192 * @as(u32, head.many),
        7, 8 => if (head.lanes == 64) 24576 else 32768,
        else => @max(64 * 64 * 4, 256 * depth),
    };
    const text = @embedFile("products.metal");
    const start_text = std.fmt.bufPrint(out, "#define PART {d}\n#define MANY {d}\n#define X_DOWN {}\n#define W_DOWN {}\n#define LANES {d}\n#define KEPT {d}\n#define DEPTH {d}\n", .{ head.part, head.many, head.x_down, head.w_down, head.lanes, head.kept, depth }) catch return null;
    var n = start_text.len;
    if (head.kind) |kind| n += (std.fmt.bufPrint(out[n..], "#define KIND {d}\n", .{kind}) catch return null).len;
    if (text.len > out.len - n) return null;
    @memcpy(out[n..][0..text.len], text);
    return out[0 .. n + text.len];
}

/// Memory of the computer that programs can still have, as macOS counts it.
fn left() usize {
    var percent: c_int = 0;
    var all: u64 = 0;
    var n: usize = @sizeOf(c_int);
    var m: usize = @sizeOf(u64);
    if (std.c.sysctlbyname("kern.memorystatus_level", &percent, &n, null, 0) != 0 or std.c.sysctlbyname("hw.memsize", &all, &m, null, 0) != 0) return std.math.maxInt(usize);
    return @intCast(all / 100 * @as(u64, @intCast(std.math.clamp(percent, 0, 100))));
}

/// Makes a kernel ready to start.
const Room = struct {
    var work: ptx_msl.Work = .{};
    var text: [4 << 20]u8 = undefined;
};
fn prepare(f: *Function) c_int {
    if (f.pipe != null) return ok;
    const m = &s.modules[f.module];
    f.made = Room.work.translate(m.text, .{ .name = f.name, .text = f.text }, &Room.text) catch |err| {
        say("{s}: {s} {s}", .{ f.name, @errorName(err), Room.work.trouble });
        return invalid_image;
    };
    if (byHand(f.name, &Room.text, &f.made.shared)) |text| {
        f.made.text = text;
        f.made.spills = false;
    }
    var err: Id = null;
    var room: [1500]u8 = undefined;
    const options = send(Id, send(Id, objc.class("MTLCompileOptions"), "alloc", .{}), "init", .{});
    defer send(void, options, "release", .{});
    send(void, options, "setFastMathEnabled:", .{@as(objc.Bool, 0)});
    const library = send(Id, s.device, "newLibraryWithSource:options:error:", .{ objc.string(f.made.text), options, &err }) orelse {
        say("{s}: {s}", .{ f.name, objc.utf8(send(Id, err, "localizedDescription", .{}), &room) orelse "does not compile" });
        return invalid_image;
    };
    defer send(void, library, "release", .{});
    f.made.text = "";
    const function = send(Id, library, "newFunctionWithName:", .{objc.string("run")});
    defer send(void, function, "release", .{});
    const pipe = send(Id, s.device, "newComputePipelineStateWithFunction:error:", .{ function, &err }) orelse {
        say("{s}: {s}", .{ f.name, objc.utf8(send(Id, err, "localizedDescription", .{}), &room) orelse "has no pipeline" });
        return invalid_image;
    };
    if (send(usize, pipe, "threadExecutionWidth", .{}) != 32) {
        say("{s}: this chip has no 32 lanes", .{f.name});
        send(void, pipe, "release", .{});
        return invalid_image;
    }
    f.pipe = pipe;
    return ok;
}

fn start(f: *Function, groups: u32, threads: u32, list: [*]const ?*const anyopaque) c_int {
    if (s.failed != 0) return settle();
    const code = prepare(f);
    if (code != ok) return code;
    if (groups == 0) return ok;
    if (threads > send(usize, f.pipe, "maxTotalThreadsPerThreadgroup", .{})) {
        say("{s}: {d} threads are too many for this chip", .{ f.name, threads });
        return launch_failed;
    }
    var params: [512]u8 align(16) = @splat(0);
    const made = &f.made;
    if (made.param_bytes > params.len) return invalid_value;
    for (made.offsets[0..made.params], made.sizes[0..made.params], 0..) |at, size, i| @memcpy(params[at..][0..size], @as([*]const u8, @ptrCast(list[i].?))[0..size]);
    var launch: ptx_msl.Launch = .{ .constants = s.modules[f.module].constants_address };
    var at_once: u32 = groups;
    if (made.spills) {
        at_once = spill_blocks;
        const bytes = @as(usize, made.shared) * spill_blocks;
        if (s.spill_bytes < bytes) {
            const failed = settle();
            if (failed != ok) return failed;
            if (s.spill != null) send(void, s.spill, "release", .{});
            s.spill_bytes = 0;
            // (only the chip reads it: private)
            s.spill = send(Id, s.device, "newBufferWithLength:options:", .{ bytes, @as(usize, 2 << 4) }) orelse return out_of_memory;
            s.spill_bytes = bytes;
        }
        launch.spill = send(u64, s.spill, "gpuAddress", .{});
    }
    if (s.coder == null) {
        endCoder();
        s.coder = send(Id, send(Id, part(), "computeCommandEncoder", .{}), "retain", .{}) orelse return launch_failed;
        for (&s.buffers) |b| if (b.id != null) send(void, s.coder, "useResource:usage:", .{ b.id, @as(usize, 3) });
        for (&s.modules) |m| if (m.constants != null) send(void, s.coder, "useResource:usage:", .{ m.constants, @as(usize, 1) });
        if (s.spill != null) send(void, s.coder, "useResource:usage:", .{ s.spill, @as(usize, 3) });
    } else if (made.spills) send(void, s.coder, "useResource:usage:", .{ s.spill, @as(usize, 3) });
    if (s.pipe != f.pipe) {
        send(void, s.coder, "setComputePipelineState:", .{f.pipe});
        if (made.shared > 0 and !made.spills) send(void, s.coder, "setThreadgroupMemoryLength:atIndex:", .{ @as(usize, made.shared), @as(usize, 0) });
        s.pipe = f.pipe;
    }
    if (made.param_bytes > 0) send(void, s.coder, "setBytes:length:atIndex:", .{ @as(*const anyopaque, &params), @as(usize, std.mem.alignForward(usize, made.param_bytes, 16)), @as(usize, 0) });
    while (launch.first < groups) : (launch.first += at_once) {
        send(void, s.coder, "setBytes:length:atIndex:", .{ @as(*const anyopaque, &launch), @as(usize, @sizeOf(ptx_msl.Launch)), @as(usize, 1) });
        send(void, s.coder, "dispatchThreadgroups:threadsPerThreadgroup:", .{ Dimensions{ .w = @min(at_once, groups - launch.first), .h = 1, .d = 1 }, Dimensions{ .w = threads, .h = 1, .d = 1 } });
    }
    written();
    return ok;
}

/// Threads that a block of this kernel may have; 0: it does not become one
/// (`trouble` says why). For tools.
pub fn mostThreads(f: *anyopaque) usize {
    const in = Inside.open();
    defer in.close();
    const function: *Function = @ptrCast(@alignCast(f));
    return if (prepare(function) == ok) send(usize, function.pipe, "maxTotalThreadsPerThreadgroup", .{}) else 0;
}

// ── The driver's calls ──────────────────────────────────────────────────────

fn put(to: u64, from: *const anyopaque, bytes: usize) c_int {
    const at = bufferAt(to, bytes) orelse return invalid_value;
    const host: [*]const u8 = @ptrCast(from);
    if (idle()) {
        @memmove(at[0].host[at[1]..][0..bytes], host[0..bytes]);
        defer s.failed = 0;
        return s.failed;
    }
    if (bytes <= staging_bytes / 8 and fours(at[1], bytes, 0)) {
        if (s.staged + bytes > staging_bytes) {
            const code = settle();
            if (code != ok) return code;
        }
        const room: [*]u8 = @ptrCast(send(Id, s.staging, "contents", .{}).?);
        @memcpy(room[s.staged..][0..bytes], host[0..bytes]);
        const where = s.staged;
        s.staged += std.mem.alignForward(usize, bytes, 16);
        copy(s.staging, where, at[0].id, at[1], bytes);
        return ok;
    }
    const code = settle();
    if (code == ok) @memmove(at[0].host[at[1]..][0..bytes], host[0..bytes]);
    return code;
}
fn get(to: *anyopaque, from: u64, bytes: usize) c_int {
    const at = bufferAt(from, bytes) orelse return invalid_value;
    const code = settle();
    if (code == ok) @memmove(@as([*]u8, @ptrCast(to))[0..bytes], at[0].host[at[1]..][0..bytes]);
    return code;
}
fn eventOf(e: ?*anyopaque) *Event {
    return @ptrCast(@alignCast(e.?));
}

pub const calls = struct {
    pub fn cuInit(_: u32) callconv(.c) c_int {
        return if (s.device != null) ok else no_device;
    }
    pub fn cuDeviceGetCount(n: *c_int) callconv(.c) c_int {
        n.* = if (s.device != null) 1 else 0;
        return ok;
    }
    pub fn cuDeviceGet(d: *c_int, i: c_int) callconv(.c) c_int {
        if (i != 0 or s.device == null) return no_device;
        d.* = 0;
        return ok;
    }
    pub fn cuDeviceGetName(to: [*]u8, len: c_int, _: c_int) callconv(.c) c_int {
        const name = std.mem.sliceTo(&s.name, 0);
        const room: usize = @intCast(len);
        if (room == 0) return invalid_value;
        const n = @min(name.len, room - 1);
        @memcpy(to[0..n], name[0..n]);
        to[n] = 0;
        return ok;
    }
    pub fn cuDeviceGetLuid(to: *[8]u8, nodes: *c_uint, _: c_int) callconv(.c) c_int {
        std.mem.writeInt(u64, to, send(u64, s.device, "registryID", .{}), .little);
        nodes.* = 1;
        return ok;
    }
    pub fn cuDeviceGetPCIBusId(_: [*]u8, _: c_int, _: c_int) callconv(.c) c_int {
        return not_found;
    }
    pub fn cuDeviceGetAttribute(to: *c_int, which: c_int, _: c_int) callconv(.c) c_int {
        // 75: the generation. 8 is the first that knows all that the kernels use.
        if (which != 75) return invalid_value;
        to.* = 8;
        return ok;
    }
    pub fn cuDevicePrimaryCtxRetain(to: *?*anyopaque, _: c_int) callconv(.c) c_int {
        to.* = @ptrCast(&s);
        return ok;
    }
    pub fn cuDevicePrimaryCtxRelease_v2(_: c_int) callconv(.c) c_int {
        return ok;
    }
    pub fn cuDevicePrimaryCtxSetFlags_v2(_: c_int, _: u32) callconv(.c) c_int {
        return ok;
    }
    pub fn cuCtxSetCurrent(_: ?*anyopaque) callconv(.c) c_int {
        return ok;
    }
    pub fn cuCtxEnablePeerAccess(_: ?*anyopaque, _: u32) callconv(.c) c_int {
        return invalid_value;
    }
    pub fn cuDeviceCanAccessPeer(to: *c_int, _: c_int, _: c_int) callconv(.c) c_int {
        to.* = 0;
        return ok;
    }
    pub fn cuMemcpyPeer(to: u64, _: ?*anyopaque, from: u64, _: ?*anyopaque, bytes: usize) callconv(.c) c_int {
        return cuMemcpyDtoD_v2(to, from, bytes);
    }
    pub fn cuCtxSynchronize() callconv(.c) c_int {
        const in = Inside.open();
        defer in.close();
        return settle();
    }
    /// What one piece of memory may have at most counts as free: a kernel's
    /// memory is one piece.
    pub fn cuMemGetInfo_v2(free: *usize, total: *usize) callconv(.c) c_int {
        const in = Inside.open();
        defer in.close();
        const all = send(u64, s.device, "recommendedMaxWorkingSetSize", .{});
        const used = send(usize, s.device, "currentAllocatedSize", .{});
        total.* = @intCast(all);
        // One allocation is one buffer, and the chip's memory is the computer's:
        // no more than what that has left.
        free.* = @min(@as(usize, @intCast(all)) -| used, send(usize, s.device, "maxBufferLength", .{}), left());
        return ok;
    }
    pub fn cuMemAlloc_v2(to: *u64, bytes: usize) callconv(.c) c_int {
        const in = Inside.open();
        defer in.close();
        to.* = (allocate(bytes) orelse return out_of_memory).address;
        return ok;
    }
    pub fn cuMemFree_v2(at: u64) callconv(.c) c_int {
        const in = Inside.open();
        defer in.close();
        for (&s.buffers) |*b| if (b.id != null and b.address == at) {
            _ = release(b);
            return ok;
        };
        return invalid_value;
    }
    pub fn cuMemHostAlloc(to: *?*anyopaque, bytes: usize, _: u32) callconv(.c) c_int {
        const in = Inside.open();
        defer in.close();
        to.* = @ptrCast((allocate(bytes) orelse return out_of_memory).host);
        return ok;
    }
    pub fn cuMemFreeHost(at: *anyopaque) callconv(.c) c_int {
        const in = Inside.open();
        defer in.close();
        for (&s.buffers) |*b| if (b.id != null and @as(*anyopaque, @ptrCast(b.host)) == at) {
            _ = release(b);
            return ok;
        };
        return invalid_value;
    }
    pub fn cuMemsetD8_v2(to: u64, value: u8, bytes: usize) callconv(.c) c_int {
        if (bytes == 0) return ok;
        const in = Inside.open();
        defer in.close();
        const at = bufferAt(to, bytes) orelse return invalid_value;
        if (!idle()) {
            if (fours(at[1], bytes, 0)) {
                send(void, blitter(), "fillBuffer:range:value:", .{ at[0].id, objc.Range{ .at = at[1], .len = bytes }, value });
                written();
                return ok;
            }
            const code = settle();
            if (code != ok) return code;
        }
        @memset(at[0].host[at[1]..][0..bytes], value);
        return ok;
    }
    pub fn cuMemcpyHtoD_v2(to: u64, from: *const anyopaque, bytes: usize) callconv(.c) c_int {
        if (bytes == 0) return ok;
        const in = Inside.open();
        defer in.close();
        return put(to, from, bytes);
    }
    pub fn cuMemcpyDtoH_v2(to: *anyopaque, from: u64, bytes: usize) callconv(.c) c_int {
        if (bytes == 0) return ok;
        const in = Inside.open();
        defer in.close();
        return get(to, from, bytes);
    }
    pub fn cuMemcpyDtoD_v2(to: u64, from: u64, bytes: usize) callconv(.c) c_int {
        if (bytes == 0) return ok;
        const in = Inside.open();
        defer in.close();
        const a = bufferAt(from, bytes) orelse return invalid_value;
        const b = bufferAt(to, bytes) orelse return invalid_value;
        if (fours(a[1], b[1], bytes)) {
            copy(a[0].id, a[1], b[0].id, b[1], bytes);
            return ok;
        }
        const code = settle();
        if (code == ok) @memmove(b[0].host[b[1]..][0..bytes], a[0].host[a[1]..][0..bytes]);
        return code;
    }
    /// Memory that came from `cuMemHostAlloc` is copied by the chip in its
    /// turn, other memory after all before it is done.
    pub fn cuMemcpyHtoDAsync_v2(to: u64, from: *const anyopaque, bytes: usize, _: ?*anyopaque) callconv(.c) c_int {
        if (bytes == 0) return ok;
        const in = Inside.open();
        defer in.close();
        const at = bufferAt(to, bytes) orelse return invalid_value;
        if (bufferOf(from, bytes)) |h| if (fours(at[1], h[1], bytes)) {
            copy(h[0].id, h[1], at[0].id, at[1], bytes);
            return ok;
        };
        return put(to, from, bytes);
    }
    pub fn cuMemcpyDtoHAsync_v2(to: *anyopaque, from: u64, bytes: usize, _: ?*anyopaque) callconv(.c) c_int {
        if (bytes == 0) return ok;
        const in = Inside.open();
        defer in.close();
        const at = bufferAt(from, bytes) orelse return invalid_value;
        if (bufferOf(to, bytes)) |h| if (fours(at[1], h[1], bytes)) {
            copy(at[0].id, at[1], h[0].id, h[1], bytes);
            return ok;
        };
        return get(to, from, bytes);
    }
    /// `image` is the text of the module, with a 0 behind it, and stays.
    pub fn cuModuleLoadDataEx(to: *?*anyopaque, image: *const anyopaque, count: u32, options: [*]const c_int, values: [*]const ?*anyopaque) callconv(.c) c_int {
        const in = Inside.open();
        defer in.close();
        const text = std.mem.span(@as([*:0]const u8, @ptrCast(image)));
        const index = for (&s.modules, 0..) |*m, i| {
            if (!m.used) break i;
        } else return out_of_memory;
        const m = &s.modules[index];
        m.* = .{ .used = true, .text = text };
        const code = listKernels(m, @intCast(index));
        if (code != ok) {
            unload(index);
            // 5, 6: where to write what was wrong, and how much room there is.
            var log: ?[*]u8 = null;
            var room: usize = 0;
            for (options[0..count], values[0..count]) |o, v| {
                if (o == 5) log = @ptrCast(v);
                if (o == 6) room = @intFromPtr(v);
            }
            if (log) |l| if (room > 0) {
                const n = @min(said_len, room - 1);
                @memcpy(l[0..n], said[0..n]);
                l[n] = 0;
            };
            return code;
        }
        to.* = @ptrCast(m);
        return ok;
    }
    pub fn cuModuleUnload(m: ?*anyopaque) callconv(.c) c_int {
        const in = Inside.open();
        defer in.close();
        const module: *Module = @ptrCast(@alignCast(m orelse return invalid_value));
        const code = settle();
        unload((@intFromPtr(module) - @intFromPtr(&s.modules)) / @sizeOf(Module));
        return code;
    }
    pub fn cuModuleGetFunction(to: *?*anyopaque, m: ?*anyopaque, name: [*:0]const u8) callconv(.c) c_int {
        const module: *Module = @ptrCast(@alignCast(m orelse return invalid_value));
        const index = (@intFromPtr(module) - @intFromPtr(&s.modules)) / @sizeOf(Module);
        const wanted = std.mem.span(name);
        for (&s.functions) |*f| if (f.name.len > 0 and f.module == index and std.mem.eql(u8, f.name, wanted)) {
            to.* = @ptrCast(f);
            return ok;
        };
        return not_found;
    }
    pub fn cuStreamCreate(to: *?*anyopaque, _: u32) callconv(.c) c_int {
        to.* = @ptrCast(&there);
        return ok;
    }
    pub fn cuStreamDestroy_v2(_: ?*anyopaque) callconv(.c) c_int {
        return ok;
    }
    pub fn cuStreamWaitEvent(_: ?*anyopaque, _: ?*anyopaque, _: u32) callconv(.c) c_int {
        return ok;
    }
    pub fn cuEventCreate(to: *?*anyopaque, _: u32) callconv(.c) c_int {
        lock();
        defer unlock();
        for (&s.events) |*e| if (!e.used) {
            e.* = .{ .used = true };
            to.* = @ptrCast(e);
            return ok;
        };
        return out_of_memory;
    }
    pub fn cuEventRecord(e: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
        const in = Inside.open();
        defer in.close();
        give();
        eventOf(e).part = s.given;
        return ok;
    }
    pub fn cuEventQuery(e: ?*anyopaque) callconv(.c) c_int {
        const in = Inside.open();
        defer in.close();
        look();
        return if (eventOf(e).part <= s.done) ok else not_ready;
    }
    pub fn cuEventElapsedTime(ms: *f32, a: ?*anyopaque, b: ?*anyopaque) callconv(.c) c_int {
        const in = Inside.open();
        defer in.close();
        look();
        const from = eventOf(a).part;
        const to = eventOf(b).part;
        if (from > s.done or to > s.done) return not_ready;
        if (from == 0 or s.given - from >= s.ends.len) return invalid_value;
        ms.* = @floatCast((s.ends[@intCast(to % s.ends.len)] - s.ends[@intCast(from % s.ends.len)]) * 1000);
        return ok;
    }
    pub const cuEventElapsedTime_v2 = cuEventElapsedTime;
    pub fn cuEventDestroy_v2(e: ?*anyopaque) callconv(.c) c_int {
        eventOf(e).* = .{};
        return ok;
    }
    pub fn cuLaunchKernel(f: ?*anyopaque, x: u32, y: u32, z: u32, tx: u32, ty: u32, tz: u32, _: u32, _: ?*anyopaque, list: [*]const ?*const anyopaque, _: ?*anyopaque) callconv(.c) c_int {
        if (y != 1 or z != 1 or ty != 1 or tz != 1) return invalid_value;
        const in = Inside.open();
        defer in.close();
        return start(@ptrCast(@alignCast(f orelse return invalid_value)), x, tx, list);
    }
};

/// One call at a time, with the frameworks' short-lived things freed after it.
const Inside = struct {
    pool: objc.Pool,
    fn open() Inside {
        lock();
        return .{ .pool = .open() };
    }
    fn close(i: Inside) void {
        i.pool.close();
        unlock();
    }
};

fn listKernels(m: *Module, index: u8) c_int {
    var it: ptx_msl.Entries = .{ .rest = m.text };
    while (it.next()) |e| {
        const free = for (&s.functions) |*f| {
            if (f.name.len == 0) break f;
        } else {
            say("more kernels than there is room for", .{});
            return out_of_memory;
        };
        free.* = .{ .name = e.name, .text = e.text, .module = index };
    }
    var bytes: [4096]u8 = undefined;
    const n = ptx_msl.constants(m.text, &bytes) catch {
        say("the constants of the module are not understood", .{});
        return invalid_image;
    };
    if (n > 0) {
        m.constants = send(Id, s.device, "newBufferWithBytes:length:options:", .{ @as(*const anyopaque, &bytes), std.mem.alignForward(usize, n, 16), @as(usize, 0) }) orelse return out_of_memory;
        m.constants_address = send(u64, m.constants, "gpuAddress", .{});
        endCoder();
    }
    return ok;
}
fn unload(index: usize) void {
    for (&s.functions) |*f| if (f.name.len > 0 and f.module == index) {
        if (f.pipe != null) send(void, f.pipe, "release", .{});
        f.* = .{};
    };
    const m = &s.modules[index];
    if (m.constants != null) send(void, m.constants, "release", .{});
    m.* = .{};
}

// ── Tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;

/// A module of one kernel: `body` for thread n, with x, y and out (%rd1 to
/// %rd3) and the number of the thread in all (%r1), its place in them times 4
/// (%rd4) and times 8 (%rd5).
fn kernelText(comptime name: []const u8, comptime shared: []const u8, comptime body: []const u8) [:0]const u8 {
    return ".version 7.0\n.target sm_80\n.address_size 64\n.visible .entry " ++ name ++ "(\n .param .u64 " ++ name ++ "_param_0,\n .param .u64 " ++ name ++ "_param_1,\n .param .u64 " ++ name ++ "_param_2\n)\n{\n .reg .pred %p<20>;\n .reg .b16 %rs<20>;\n .reg .b32 %r<60>;\n .reg .b64 %rd<40>;\n" ++ shared ++
        " ld.param.b64 %rd1, [" ++ name ++ "_param_0];\n ld.param.b64 %rd2, [" ++ name ++ "_param_1];\n ld.param.b64 %rd3, [" ++ name ++ "_param_2];\n mov.u32 %r2, %tid.x;\n mov.u32 %r3, %ctaid.x;\n shl.b32 %r4, %r3, 7;\n add.s32 %r1, %r4, %r2;\n mul.wide.u32 %rd4, %r1, 4;\n mul.wide.u32 %rd5, %r1, 8;\n add.s64 %rd6, %rd1, %rd4;\n add.s64 %rd7, %rd2, %rd4;\n add.s64 %rd8, %rd3, %rd4;\n" ++ body ++ " ret;\n}\n";
}
const Try = struct {
    memory: u64 = 0,
    const side = 1 << 16;
    fn open(t: *Try) !void {
        if (builtin.os.tag != .macos or loadLibrary("nvcuda.dll", null, 0) == null) return error.SkipZigTest;
        try testing.expectEqual(0, calls.cuMemAlloc_v2(&t.memory, 3 * side));
        try testing.expect(calls.cuMemsetD8_v2(t.memory, 0, 3 * side) == 0);
    }
    fn close(t: *Try) void {
        testing.expectEqual(0, calls.cuMemFree_v2(t.memory)) catch {};
    }
    fn run(t: *Try, text: [:0]const u8, name: [:0]const u8, groups: u32, x: []const u8, y: []const u8, out: []u8) !void {
        var m: ?*anyopaque = null;
        var f: ?*anyopaque = null;
        try testing.expectEqual(0, calls.cuModuleLoadDataEx(&m, text.ptr, 0, &.{}, &.{}));
        defer _ = calls.cuModuleUnload(m);
        try testing.expectEqual(0, calls.cuModuleGetFunction(&f, m, name));
        const at = [3]u64{ t.memory, t.memory + side, t.memory + 2 * side };
        if (x.len > 0) try testing.expectEqual(0, calls.cuMemcpyHtoD_v2(at[0], x.ptr, x.len));
        if (y.len > 0) try testing.expectEqual(0, calls.cuMemcpyHtoD_v2(at[1], y.ptr, y.len));
        const list = [_]?*const anyopaque{ &at[0], &at[1], &at[2] };
        errdefer std.debug.print("{s}\n", .{trouble()});
        try testing.expectEqual(0, calls.cuLaunchKernel(f, groups, 1, 1, 128, 1, 1, 0, null, &list, null));
        try testing.expectEqual(0, calls.cuMemcpyDtoH_v2(out.ptr, at[2], out.len));
    }
};

test "metal: numbers of 64 bits are the processor's" {
    var t: Try = .{};
    try t.open();
    defer t.close();
    const all = 1024;
    const S = struct {
        var x: [all]f64 = undefined;
        var y: [all]f64 = undefined;
        var got: [all]f64 = undefined;
    };
    var random: std.Random.DefaultPrng = .init(7);
    const r = random.random();
    for (&S.x, &S.y, 0..) |*x, *y, i| {
        x.* = (r.float(f64) - 0.5) * std.math.pow(f64, 2, @floatFromInt(r.intRangeAtMost(i32, -60, 60)));
        y.* = (r.float(f64) - 0.5) * std.math.pow(f64, 2, @floatFromInt(r.intRangeAtMost(i32, -60, 60)));
        if (i % 7 == 0) y.* = -x.* * (1 + 1e-15 * @as(f64, @floatFromInt(i)));
        if (i % 64 == 1) x.* = 0;
        if (i % 64 == 2) y.* = @floatFromInt(i);
        if (i % 64 == 3) x.* = y.*;
    }
    const load = " add.s64 %rd10, %rd1, %rd5;\n add.s64 %rd11, %rd2, %rd5;\n add.s64 %rd12, %rd3, %rd5;\n ld.global.b64 %rd13, [%rd10];\n ld.global.b64 %rd14, [%rd11];\n";
    inline for (.{ "add", "mul", "div" }) |op| {
        try t.run(kernelText("d" ++ op, "", load ++ " " ++ op ++ ".rn.f64 %rd15, %rd13, %rd14;\n st.global.b64 [%rd12], %rd15;\n"), "d" ++ op, all / 128, std.mem.asBytes(&S.x), std.mem.asBytes(&S.y), std.mem.asBytes(&S.got));
        for (S.x, S.y, S.got) |x, y, got| {
            const want = if (op[0] == 'a') x + y else if (op[0] == 'm') x * y else x / y;
            if (@as(u64, @bitCast(want)) != @as(u64, @bitCast(got))) std.debug.print("{e} {s} {e}: {e}, got {e}\n", .{ x, op, y, want, got });
            try testing.expectEqual(@as(u64, @bitCast(want)), @as(u64, @bitCast(got)));
        }
    }
    try t.run(kernelText("droot", "", load ++ " and.b64 %rd16, %rd13, 9223372036854775807;\n sqrt.rn.f64 %rd15, %rd16;\n st.global.b64 [%rd12], %rd15;\n"), "droot", all / 128, std.mem.asBytes(&S.x), std.mem.asBytes(&S.y), std.mem.asBytes(&S.got));
    for (S.x, S.got) |x, got| try testing.expectApproxEqRel(@sqrt(@abs(x)), got, 1e-15);
    // There and back through f32, and the order.
    try t.run(kernelText("dway", "", load ++ " cvt.rn.f32.f64 %r10, %rd13;\n cvt.f64.f32 %rd15, %r10;\n setp.lt.f64 %p1, %rd13, %rd14;\n selp.f64 %rd16, %rd15, 0d0000000000000000, %p1;\n st.global.b64 [%rd12], %rd16;\n"), "dway", all / 128, std.mem.asBytes(&S.x), std.mem.asBytes(&S.y), std.mem.asBytes(&S.got));
    for (S.x, S.y, S.got) |x, y, got| try testing.expectEqual(if (x < y) @as(f64, @as(f32, @floatCast(x))) else 0, got);
}

test "metal: what goes past a whole number's ends stays at them" {
    var t: Try = .{};
    try t.open();
    defer t.close();
    const x = [_]f32{ 1.9, -1.9, 3e9, -3e9, 5e9, 1e20, -1e20, 2147483520, 0, 300.5, std.math.nan(f32), 65535.9 };
    var got: [4][128]u32 = undefined;
    try t.run(kernelText("whole", "", " ld.global.b32 %r10, [%rd6];\n cvt.rzi.s32.f32 %r11, %r10;\n cvt.rzi.u32.f32 %r12, %r10;\n cvt.rn.f16.f32 %rs1, %r10;\n cvt.f32.f16 %r13, %rs1;\n prmt.b32 %r14, %r11, %r12, 0x7531U;\n st.global.b32 [%rd8], %r11;\n st.global.b32 [%rd8+512], %r12;\n st.global.b32 [%rd8+1024], %r13;\n st.global.b32 [%rd8+1536], %r14;\n"), "whole", 1, std.mem.asBytes(&x), "", std.mem.asBytes(&got));
    for (x, 0..) |v, i| {
        const a: i32 = std.math.lossyCast(i32, v);
        const b: u32 = std.math.lossyCast(u32, v);
        errdefer std.debug.print("{d}: {d} {d}, got {d} {d}\n", .{ v, a, b, @as(i32, @bitCast(got[0][i])), got[1][i] });
        try testing.expectEqual(a, @as(i32, @bitCast(got[0][i])));
        try testing.expectEqual(b, got[1][i]);
        if (v == v) try testing.expectEqual(@as(u32, @bitCast(@as(f32, @as(f16, @floatCast(v))))), got[2][i]);
        const both = (@as(u64, b) << 32) | @as(u32, @bitCast(a));
        var bytes: u32 = 0;
        for ([_]u6{ 1, 3, 5, 7 }, 0..) |k, j| bytes |= @as(u32, @as(u8, @truncate(both >> (8 * k)))) << @intCast(8 * j);
        try testing.expectEqual(bytes, got[3][i]);
    }
}

test "metal: 128 threads share memory, and lanes hand each other numbers" {
    var t: Try = .{};
    try t.open();
    defer t.close();
    const all = 3 * 128;
    var x: [all]u32 = undefined;
    for (&x, 0..) |*v, i| v.* = @intCast(i * i + 1);
    var got: [all]u32 = undefined;
    // Each puts its number down for the next, takes the one before, and adds
    // that of the lane beside it. With little shared memory, and with more
    // than the chip has for a block.
    inline for (.{ "1024", "40000" }) |bytes| {
        const name = "share" ++ bytes;
        try t.run(kernelText(name, " .shared .align 16 .b8 room[" ++ bytes ++ "];\n", " ld.global.b32 %r10, [%rd6];\n mul.wide.u32 %rd10, %r2, 4;\n mov.b64 %rd11, room;\n add.s64 %rd12, %rd11, %rd10;\n st.shared.b32 [%rd12+" ++ (if (bytes.len > 4) "39000" else "0") ++ "], %r10;\n bar.sync 0;\n add.s32 %r11, %r2, 127;\n and.b32 %r12, %r11, 127;\n mul.wide.u32 %rd13, %r12, 4;\n add.s64 %rd14, %rd11, %rd13;\n ld.shared.b32 %r13, [%rd14+" ++ (if (bytes.len > 4) "39000" else "0") ++ "];\n shfl.sync.bfly.b32 %r14, %r10, 1, 31, -1;\n add.s32 %r15, %r13, %r14;\n st.global.b32 [%rd8], %r15;\n"), name, 3, std.mem.asBytes(&x), "", std.mem.asBytes(&got));
        for (got, 0..) |v, i| try testing.expectEqual(x[i / 128 * 128 + (i + 127) % 128] + x[i ^ 1], v);
    }
}

test "metal: the tensor cores' product" {
    var t: Try = .{};
    try t.open();
    defer t.close();
    inline for (.{ "f16", "bf16" }) |kind| {
        var a: [16][16]f32 = undefined;
        var b: [16][8]f32 = undefined;
        for (&a, 0..) |*row, i| for (row, 0..) |*v, k| {
            v.* = @as(f32, @floatFromInt((i * 7 + k * 3) % 11)) - 5;
        };
        for (&b, 0..) |*row, k| for (row, 0..) |*v, j| {
            v.* = (@as(f32, @floatFromInt((k * 5 + j * 2) % 13)) - 6) / 4;
        };
        const short = struct {
            fn of(x: f32) u32 {
                return if (kind.len == 3) @as(u16, @bitCast(@as(f16, @floatCast(x)))) else @as(u32, @bitCast(x)) >> 16;
            }
        };
        var x: [6][128]u32 = @splat(@splat(0));
        for (0..32) |lane| {
            for (0..4) |i| {
                const row = lane / 4 + (i & 1) * 8;
                const k = (lane % 4) * 2 + (i >> 1) * 8;
                x[i][lane] = short.of(a[row][k]) | (short.of(a[row][k + 1]) << 16);
            }
            for (0..2) |i| {
                const k = (lane % 4) * 2 + i * 8;
                x[4 + i][lane] = short.of(b[k][lane / 4]) | (short.of(b[k + 1][lane / 4]) << 16);
            }
        }
        var got: [4][128]f32 = undefined;
        const name = "tensor" ++ kind;
        try t.run(kernelText(name, "", " ld.global.b32 %r10, [%rd6];\n ld.global.b32 %r11, [%rd6+512];\n ld.global.b32 %r12, [%rd6+1024];\n ld.global.b32 %r13, [%rd6+1536];\n ld.global.b32 %r14, [%rd6+2048];\n ld.global.b32 %r15, [%rd6+2560];\n mov.b32 %r16, 0f3F800000;\n mma.sync.aligned.m16n8k16.row.col.f32." ++ kind ++ "." ++ kind ++ ".f32 {%r20,%r21,%r22,%r23}, {%r10,%r11,%r12,%r13}, {%r14,%r15}, {%r16,%r16,%r16,%r16};\n st.global.b32 [%rd8], %r20;\n st.global.b32 [%rd8+512], %r21;\n st.global.b32 [%rd8+1024], %r22;\n st.global.b32 [%rd8+1536], %r23;\n"), name, 1, std.mem.asBytes(&x), "", std.mem.asBytes(&got));
        for (0..32) |lane| for (0..4) |i| {
            const row = lane / 4 + (i >> 1) * 8;
            const column = (lane % 4) * 2 + (i & 1);
            var sum: f32 = 1;
            for (0..16) |k| sum += a[row][k] * b[k][column];
            try testing.expectEqual(sum, got[i][lane]);
        };
    }
}

test "metal: work, copies and events keep their order" {
    var t: Try = .{};
    try t.open();
    defer t.close();
    const text = comptime kernelText("grow", "", " ld.global.b32 %r10, [%rd8];\n ld.global.b32 %r11, [%rd6];\n add.s32 %r12, %r10, %r11;\n st.global.b32 [%rd8], %r12;\n");
    var m: ?*anyopaque = null;
    var f: ?*anyopaque = null;
    try testing.expectEqual(0, calls.cuModuleLoadDataEx(&m, text.ptr, 0, &.{}, &.{}));
    defer _ = calls.cuModuleUnload(m);
    try testing.expectEqual(0, calls.cuModuleGetFunction(&f, m, "grow"));
    try testing.expectEqual(not_found, calls.cuModuleGetFunction(&f, m, "shrink"));
    const at = [3]u64{ t.memory, t.memory, t.memory + 2 * Try.side };
    const list = [_]?*const anyopaque{ &at[0], &at[1], &at[2] };
    var events: [2]?*anyopaque = undefined;
    for (&events) |*e| try testing.expectEqual(0, calls.cuEventCreate(e, 0));
    defer for (events) |e| {
        _ = calls.cuEventDestroy_v2(e);
    };
    var host: ?*anyopaque = null;
    try testing.expectEqual(0, calls.cuMemHostAlloc(&host, 1024, 0));
    defer _ = calls.cuMemFreeHost(host.?);
    var sum: u32 = 0;
    for (0..300) |i| {
        if (i == 1) try testing.expectEqual(0, calls.cuEventRecord(events[0], null));
        // The number changes while earlier starts still wait for theirs.
        const x: [128]u32 = @splat(@intCast(i));
        try testing.expectEqual(0, calls.cuMemcpyHtoD_v2(at[0], &x, 512));
        try testing.expectEqual(0, calls.cuLaunchKernel(f, 1, 1, 1, 128, 1, 1, 0, null, &list, null));
        sum += @intCast(i);
    }
    try testing.expectEqual(0, calls.cuMemcpyDtoHAsync_v2(host.?, at[2], 512, null));
    try testing.expectEqual(0, calls.cuMemsetD8_v2(at[2], 0, 512));
    try testing.expectEqual(0, calls.cuEventRecord(events[1], null));
    var got: [128]u32 = undefined;
    try testing.expectEqual(0, calls.cuMemcpyDtoH_v2(&got, at[2], 512));
    for (got) |v| try testing.expectEqual(0, v);
    for (@as([*]const u32, @ptrCast(@alignCast(host.?)))[0..128]) |v| try testing.expectEqual(sum, v);
    var ms: f32 = -1;
    try testing.expectEqual(0, calls.cuEventQuery(events[1]));
    try testing.expectEqual(0, calls.cuEventElapsedTime(&ms, events[0], events[1]));
    try testing.expect(ms > 0 and ms < 60_000);
    std.debug.print("  {s}: 299 starts in {d:.2} ms\n", .{ std.mem.sliceTo(&s.name, 0), ms });
}
