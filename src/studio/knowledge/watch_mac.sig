//! Folders that tell of changes, on macOS: FSEvents, which looks at a folder
//! with everything below it. What it has to say arrives on a thread of the
//! system's and is kept as one mark per folder; nobody waits for it.
//! Found at run time in CoreServices; the queue is libSystem's.
const std = @import("std");
const objc = @import("objc");
const sys = @import("studio_services").sys;
const Id = objc.Id;

/// As many folders as one program can watch at a time. The marks are the
/// program's for good: a word that comes late finds its place still there.
const most = 256;
pub const Mark = struct {
    taken: std.atomic.Value(bool) = .init(false),
    changed: std.atomic.Value(bool) = .init(false),
    stream: Id = null,
};
var marks: [most]Mark = @splat(.{});
var queue = std.atomic.Value(?*anyopaque).init(null);

extern "c" fn dispatch_queue_create(name: [*:0]const u8, kind: ?*anyopaque) ?*anyopaque;
extern "c" fn dispatch_release(what: *anyopaque) void;

/// FSEventStreamContext, <CoreServices/FSEvents.h>.
const Context = extern struct {
    version: isize = 0,
    info: ?*anyopaque,
    retain: ?*const anyopaque = null,
    release: ?*const anyopaque = null,
    describe: ?*const anyopaque = null,
};
const Callback = *const fn (stream: Id, info: ?*anyopaque, count: usize, paths: ?*anyopaque, flags: ?*const u32, ids: ?*const u64) callconv(.c) void;
const Create = *const fn (allocator: ?*anyopaque, callback: Callback, context: *const Context, paths: Id, since: u64, latency: f64, flags: u32) callconv(.c) Id;
const since_now: u64 = std.math.maxInt(u64); // kFSEventStreamEventIdSinceNow
const no_defer: u32 = 2; // kFSEventStreamCreateFlagNoDefer: the first change at once
const latency = 0.25; // seconds; what follows is told together

fn heard(_: Id, info: ?*anyopaque, _: usize, _: ?*anyopaque, _: ?*const u32, _: ?*const u64) callconv(.c) void {
    const m: *Mark = @ptrCast(@alignCast(info orelse return));
    m.changed.store(true, .release);
}

/// Null: no such folder, no room, or the system will not watch it.
pub fn open(path: []const u8) ?*Mark {
    if (!(sys.stat(path) catch return null).directory) return null;
    // Changes are told under the folder's real name, without links.
    var z: [sys.path_max + 1]u8 = undefined;
    if (path.len >= z.len) return null;
    @memcpy(z[0..path.len], path);
    z[path.len] = 0;
    var real: [std.c.PATH_MAX]u8 = undefined;
    const name = std.mem.span(std.c.realpath(z[0..path.len :0].ptr, &real) orelse return null);

    if (!objc.framework("Foundation") or !objc.framework("CoreServices")) return null;
    const create = objc.symbol(Create, "FSEventStreamCreate") orelse return null;
    const set_queue = objc.symbol(*const fn (Id, *anyopaque) callconv(.c) void, "FSEventStreamSetDispatchQueue") orelse return null;
    const start = objc.symbol(*const fn (Id) callconv(.c) objc.Bool, "FSEventStreamStart") orelse return null;
    const q = ownQueue() orelse return null;
    const m = for (&marks) |*m| {
        if (m.taken.cmpxchgStrong(false, true, .acq_rel, .acquire) == null) break m;
    } else return null;
    m.changed.store(false, .release);

    const pool = objc.Pool.open();
    defer pool.close();
    const paths = objc.send(Id, objc.class("NSArray"), "arrayWithObject:", .{objc.string(name)});
    const context: Context = .{ .info = m };
    m.stream = if (paths == null) null else create(null, &heard, &context, paths, since_now, latency, no_defer);
    if (m.stream == null) {
        m.taken.store(false, .release);
        return null;
    }
    set_queue(m.stream, q);
    if (start(m.stream) == 0) {
        end(m, false);
        return null;
    }
    return m;
}

pub fn close(m: *Mark) void {
    end(m, true);
}
fn end(m: *Mark, started: bool) void {
    const F = *const fn (Id) callconv(.c) void;
    if (started) if (objc.symbol(F, "FSEventStreamStop")) |stop| stop(m.stream);
    if (objc.symbol(F, "FSEventStreamInvalidate")) |invalidate| invalidate(m.stream);
    if (objc.symbol(F, "FSEventStreamRelease")) |release| release(m.stream);
    m.stream = null;
    m.taken.store(false, .release);
}

/// Whether something changed since this was last asked.
pub fn changed(m: *Mark) bool {
    return m.changed.swap(false, .acq_rel);
}

fn ownQueue() ?*anyopaque {
    if (queue.load(.acquire)) |q| return q;
    const q = dispatch_queue_create("folder changes", null) orelse return null;
    const other = queue.cmpxchgStrong(null, q, .acq_rel, .acquire) orelse return q;
    dispatch_release(q);
    return other;
}
