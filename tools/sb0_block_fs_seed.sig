//! Seed a native SB0 storage window with files, in the block_fs layout ZPM
//! db_file's SB0 backend mounts (src/platform/sb0/files.sig, default
//! block_fs.Config). For disk images of SB0 server apps: configuration files
//! (SCRAM verifiers, TLS keys) the app opens by name.
//!
//!   sb0_block_fs_seed OUT WINDOW_BYTES NAME=HOST_PATH...
//!
//! Formats an empty window of WINDOW_BYTES in memory, creates each NAME with
//! the bytes of HOST_PATH (synced: one metadata commit each), and writes the
//! window's used prefix to OUT (replaced). The caller places OUT at the
//! start of the storage window and leaves the rest of the window zero; the
//! geometry (data blocks) follows WINDOW_BYTES, so it must be the window
//! size the kernel reports to the app. Host tool; static storage only.
//!
//!   sb0_block_fs_seed --extract WINDOW_IMAGE NAME OUT
//!
//! Mounts a window image read back from a disk (the window's bytes, as long
//! as the window) and copies the committed contents of NAME to OUT: what a
//! rebooted app would read.
//!
//! Build: sig build-exe --dep sb0_block_fs --dep sig -Mroot=tools/sb0_block_fs_seed.sig
//!   -Msb0_block_fs=src/platform/sb0/block_fs.sig -Msig=SIG_LIB_DIR/sig/sig.sig
const std = @import("std");
const block_fs = @import("sb0_block_fs");
const sig = @import("sig");

/// Largest window this tool formats (untouched .bss pages cost nothing).
const max_window: usize = 1 << 30;
var media: [max_window]u8 align(4096) = @splat(0);
var file_buffer: [1 << 20]u8 = undefined;

const MemoryDevice = struct {
    size_bytes: u64,
    max_transfer: u32 = 64 * 1024,
    /// One past the highest byte written.
    high: u64 = 0,

    pub const Error = error{OutOfRange};

    pub fn read(self: *MemoryDevice, offset: u64, out: []u8) Error!void {
        if (offset + out.len > self.size_bytes) return error.OutOfRange;
        @memcpy(out, media[@intCast(offset)..][0..out.len]);
    }
    pub fn write(self: *MemoryDevice, offset: u64, bytes: []const u8) Error!void {
        if (offset + bytes.len > self.size_bytes) return error.OutOfRange;
        @memcpy(media[@intCast(offset)..][0..bytes.len], bytes);
        self.high = @max(self.high, offset + bytes.len);
    }
    pub fn flush(_: *MemoryDevice) Error!void {}
};

const Store = block_fs.BlockFs(MemoryDevice, .{});
var store: Store = .{};

fn fail(message: []const u8) u8 {
    std.debug.print("sb0_block_fs_seed: {s}\n", .{message});
    return 1;
}

fn extract(it: anytype) u8 {
    const image_path = it.next() orelse return fail("usage: sb0_block_fs_seed --extract WINDOW_IMAGE NAME OUT");
    const name = it.next() orelse return fail("missing NAME");
    const out_path = it.next() orelse return fail("missing OUT");
    const image = sig.io.Dir.cwd().openFile(.{}, image_path, .{}) catch return fail("cannot open WINDOW_IMAGE");
    defer image.close(.{});
    var image_reader = image.reader(.{}, &.{});
    const window = image_reader.interface.readSliceShort(&media) catch return fail("cannot read WINDOW_IMAGE");
    if (window == media.len or window % 512 != 0) return fail("WINDOW_IMAGE must be a multiple of 512 below 1 GiB");
    var device: MemoryDevice = .{ .size_bytes = window };
    store.mount(&device) catch return fail("cannot mount the window");
    const handle = store.open(name, .{}) catch return fail("no such name in the window");
    const out = sig.io.Dir.cwd().createFile(.{}, out_path, .{}) catch return fail("cannot create OUT");
    defer out.close(.{});
    const total = store.length(handle) catch return fail("cannot read the length");
    var offset: u64 = 0;
    while (offset < total) {
        const got = store.readAt(handle, offset, &file_buffer) catch return fail("read failed");
        if (got == 0) return fail("short file");
        out.writeStreamingAll(.{}, file_buffer[0..got]) catch return fail("cannot write OUT");
        offset += got;
    }
    return 0;
}

pub fn main(init: std.process.Init.Minimal) u8 {
    var it = init.args.iterate();
    _ = it.next();
    const first = it.next() orelse return fail("usage: sb0_block_fs_seed OUT WINDOW_BYTES NAME=HOST_PATH...");
    if (std.mem.eql(u8, first, "--extract")) return extract(&it);
    const out_path = first;
    const size_text = it.next() orelse return fail("missing WINDOW_BYTES");
    const window = std.fmt.parseInt(u64, size_text, 10) catch return fail("WINDOW_BYTES is not a number");
    if (window > max_window or window % 512 != 0) return fail("WINDOW_BYTES must be a multiple of 512 up to 1 GiB");
    var device: MemoryDevice = .{ .size_bytes = window };
    store.mount(&device) catch return fail("cannot format the window (too small?)");
    while (it.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse return fail("expected NAME=HOST_PATH");
        const name = pair[0..eq];
        const source = sig.io.Dir.cwd().openFile(.{}, pair[eq + 1 ..], .{}) catch return fail("cannot open a host file");
        defer source.close(.{});
        var reader = source.reader(.{}, &.{});
        const len = reader.interface.readSliceShort(&file_buffer) catch return fail("cannot read a host file");
        if (len == file_buffer.len) return fail("host file larger than 1 MiB");
        const handle = store.open(name, .{ .create = true, .exclusive = true, .lock = true }) catch return fail("cannot create a name");
        store.append(handle, file_buffer[0..len]) catch return fail("window full");
        store.sync(handle) catch return fail("sync failed");
        store.close(handle) catch return fail("close failed");
    }
    const out = sig.io.Dir.cwd().createFile(.{}, out_path, .{}) catch return fail("cannot create OUT");
    defer out.close(.{});
    out.writeStreamingAll(.{}, media[0..@intCast(device.high)]) catch return fail("cannot write OUT");
    return 0;
}
