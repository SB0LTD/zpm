//! The process-wide SB0 file store behind db_file's native SB0 prongs: one
//! block_fs instance on the delegated storage capability, mounted on first
//! use and serialized by one lock (WAL group-commit flushers and reactors
//! may call from different threads). Static storage only.
//!
//! An executable may declare in its root file:
//!   pub const sb0_block_fs_config: block_fs.Config  (geometry and limits)
//!   pub const sb0_storage_handle: u32               (default 2)
const std = @import("std");
const root = @import("root");
const sys = @import("sb0_sys");
pub const block_fs = @import("block_fs.sig");

pub const config: block_fs.Config = if (@hasDecl(root, "sb0_block_fs_config")) root.sb0_block_fs_config else .{};
const storage_handle: sys.Handle = if (@hasDecl(root, "sb0_storage_handle")) root.sb0_storage_handle else sys.default_storage_handle;
const Store = block_fs.BlockFs(sys.StorageDevice, config);

pub const Error = block_fs.Error || error{StorageUnavailable};
pub const OpenMode = block_fs.OpenMode;

var device: sys.StorageDevice = undefined;
var store: Store = .{};
var mounted: bool = false;
var gate: std.atomic.Value(u32) = .init(0);

fn enter() Error!*Store {
    while (gate.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) sys.yield();
    errdefer gate.store(0, .release);
    if (!mounted) {
        device = sys.StorageDevice.open(storage_handle) catch return error.StorageUnavailable;
        try store.mount(&device);
        mounted = true;
    }
    return &store;
}

fn leave() void {
    gate.store(0, .release);
}

pub fn open(name: []const u8, mode: OpenMode) Error!i32 {
    const s = try enter();
    defer leave();
    return s.open(name, mode);
}

pub fn close(handle: i32) void {
    const s = enter() catch return;
    defer leave();
    s.close(handle) catch {};
}

/// Commit pending writes of a writable handle, then close it (sequential
/// export files are durable once closed).
pub fn closeSynced(handle: i32) Error!void {
    const s = try enter();
    defer leave();
    const result = s.sync(handle);
    try s.close(handle);
    return result;
}

pub fn length(handle: i32) Error!u64 {
    const s = try enter();
    defer leave();
    return s.length(handle);
}

pub fn readAt(handle: i32, offset: u64, out: []u8) Error!usize {
    const s = try enter();
    defer leave();
    return s.readAt(handle, offset, out);
}

/// Read at the handle's sequential cursor and advance it.
pub fn readNext(handle: i32, out: []u8) Error!usize {
    const s = try enter();
    defer leave();
    const cursor = try s.position(handle);
    const n = try s.readAt(handle, cursor.*, out);
    cursor.* += n;
    return n;
}

pub fn append(handle: i32, bytes: []const u8) Error!void {
    const s = try enter();
    defer leave();
    return s.append(handle, bytes);
}

pub fn sync(handle: i32) Error!void {
    const s = try enter();
    defer leave();
    return s.sync(handle);
}

pub fn truncate(handle: i32, size: u64) Error!void {
    const s = try enter();
    defer leave();
    return s.truncate(handle, size);
}

pub fn rename(from: []const u8, to: []const u8, replace: bool) Error!void {
    const s = try enter();
    defer leave();
    return s.rename(from, to, replace);
}

pub fn remove(name: []const u8) Error!void {
    const s = try enter();
    defer leave();
    return s.remove(name);
}
