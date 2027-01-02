//! The memory of one engine: address space reserved up front, committed as it
//! is used, and a mark and sweep collector over cells that never move. What
//! lies on the machine stack is found by looking at it word by word, so
//! native functions may keep plain pointers to cells in local variables.
//! Cells hold what their `Kind` says; `Vm.trace` knows the rest.
const std = @import("std");
const builtin = @import("builtin");
const windows = builtin.os.tag == .windows;

extern "kernel32" fn VirtualAlloc(?*anyopaque, usize, u32, u32) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn VirtualFree(*anyopaque, usize, u32) callconv(.winapi) c_int;

/// Address space, committed from its start upwards.
pub const Region = struct {
    base: [*]align(4096) u8 = undefined,
    size: usize = 0,
    committed: usize = 0,

    const step = 256 << 10;

    pub fn reserve(size: usize) error{OutOfMemory}!Region {
        if (windows) {
            const p = VirtualAlloc(null, size, 0x2000, 1) orelse return error.OutOfMemory;
            return .{ .base = @ptrCast(@alignCast(p)), .size = size };
        }
        if (comptime builtin.os.tag == .macos) {
            const m = std.c.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true }, -1, 0);
            if (m == std.c.MAP_FAILED) return error.OutOfMemory;
            return .{ .base = @ptrCast(@alignCast(m)), .size = size };
        }
        const linux = std.os.linux;
        const r = linux.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true }, -1, 0);
        if (linux.errno(r) != .SUCCESS) return error.OutOfMemory;
        return .{ .base = @ptrFromInt(r), .size = size };
    }
    /// Makes the first `n` bytes usable.
    pub fn need(r: *Region, n: usize) error{OutOfMemory}!void {
        if (n <= r.committed) return;
        const to = @min(std.mem.alignForward(usize, n, step), r.size);
        if (to < n) return error.OutOfMemory;
        if (windows and VirtualAlloc(r.base + r.committed, to - r.committed, 0x1000, 4) == null) return error.OutOfMemory;
        r.committed = to;
    }
    pub fn release(r: *Region) void {
        if (r.size == 0) return;
        if (windows) {
            _ = VirtualFree(r.base, 0, 0x8000);
        } else if (builtin.os.tag == .macos) {
            _ = std.c.munmap(@ptrCast(@alignCast(r.base)), r.size);
        } else _ = std.os.linux.munmap(r.base, r.size);
        r.* = .{};
    }
};

/// Memory given out in a row and taken back in a row.
pub const Arena = struct {
    region: Region = .{},
    used: usize = 0,

    pub fn alloc(a: *Arena, comptime T: type, n: usize) error{OutOfMemory}![]T {
        const at = std.mem.alignForward(usize, a.used, @max(@alignOf(T), 8));
        const end = at + n * @sizeOf(T);
        try a.region.need(end);
        a.used = end;
        const p: [*]T = @ptrCast(@alignCast(a.region.base + at));
        return p[0..n];
    }
    pub fn reset(a: *Arena) void {
        if (strict) @memset(a.region.base[0..a.used], 0xAA);
        a.used = 0;
    }
    pub fn dupe(a: *Arena, b: []const u8) error{OutOfMemory}![]u8 {
        const d = try a.alloc(u8, b.len);
        @memcpy(d, b);
        return d;
    }
    /// `old` with room for `n`; in place when it was the last given out.
    pub fn grow(a: *Arena, comptime T: type, old: []T, n: usize) error{OutOfMemory}![]T {
        if (old.len > 0) {
            const end = @intFromPtr(old.ptr) + old.len * @sizeOf(T);
            if (end == @intFromPtr(a.region.base) + a.used) {
                const more = (n - old.len) * @sizeOf(T);
                try a.region.need(a.used + more);
                a.used += more;
                return old.ptr[0..n];
            }
        }
        const new = try a.alloc(T, n);
        @memcpy(new[0..old.len], old);
        return new;
    }
};

/// A list that grows in an arena.
pub fn List(comptime T: type) type {
    return struct {
        items: []T = &.{},
        n: u32 = 0,
        const Self = @This();
        pub fn add(l: *Self, a: *Arena, v: T) error{OutOfMemory}!u32 {
            if (l.n == l.items.len) l.items = try a.grow(T, l.items, @max(16, l.items.len * 2));
            l.items[l.n] = v;
            l.n += 1;
            return l.n - 1;
        }
        pub fn slice(l: *const Self) []T {
            return l.items[0..l.n];
        }
    };
}

pub const Kind = enum(u8) { free = 0, raw, string, symbol, bigint, box, code, object, props, values, table, frame };

/// The head of every cell.
pub const Cell = extern struct {
    kind: Kind align(8),
    mark: u8 = 0,
    a: u8 = 0,
    b: u8 = 0,
    n: u32 = 0,
};

/// For tests: collects often and overwrites what is freed.
pub var strict = false;

const block_bits = 14;
pub const block_size = 1 << block_bits;
const classes = [_]u16{ 16, 32, 48, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384, 448, 512, 640, 768, 1024, 1360, 2032, 2720, 4080, 5456, 8176 };
const max_small = 8176;
const class_of: [max_small / 16 + 1]u8 = blk: {
    @setEvalBranchQuota(20000);
    var t: [max_small / 16 + 1]u8 = undefined;
    var c: u8 = 0;
    for (0..t.len) |i| {
        if (i * 16 > classes[c]) c += 1;
        t[i] = c;
    }
    break :blk t;
};

const Block = extern struct {
    /// 0 free, 1 small cells, 2 start of a large cell, 3 rest of one.
    state: u8 = 0,
    class: u8 = 0,
    _: u16 = 0,
    /// Large: how many blocks; the rest of one: how far back its start is.
    n: u32 = 0,
};

const Free = extern struct { cell: Cell, next: ?*Free };

pub const Heap = struct {
    region: Region = .{},
    blocks_mem: Region = .{},
    marks_mem: Region = .{},
    blocks: [*]Block = undefined,
    n_blocks: u32 = 0,
    free_blocks: u32 = 0,
    rover: u32 = 0,
    max_blocks: u32 = 0,
    lists: [classes.len]?*Free = @splat(null),
    /// Bytes in use, and the amount at which the next collection comes.
    live: usize = 0,
    trigger: usize = 24 << 20,
    marks: [*]*Cell = undefined,
    n_marks: usize = 0,
    marks_cap: usize = 0,
    /// Above 0 no collection runs.
    hold: u32 = 0,
    collections: u32 = 0,

    pub fn init(h: *Heap, limit: usize) error{OutOfMemory}!void {
        h.* = .{};
        const size = std.mem.alignForward(usize, limit, 1 << 20);
        h.region = try Region.reserve(size + block_size);
        h.max_blocks = @intCast(size >> block_bits);
        h.blocks_mem = try Region.reserve(std.mem.alignForward(usize, h.max_blocks * @sizeOf(Block), 1 << 16));
        h.blocks = @ptrCast(@alignCast(h.blocks_mem.base));
        h.marks_mem = try Region.reserve(size / 2);
        h.marks = @ptrCast(@alignCast(h.marks_mem.base));
    }
    pub fn deinit(h: *Heap) void {
        h.region.release();
        h.blocks_mem.release();
        h.marks_mem.release();
    }

    inline fn blockAt(h: *const Heap, i: usize) [*]u8 {
        return h.region.base + (i << block_bits);
    }

    fn takeBlocks(h: *Heap, n: u32) ?u32 {
        if (h.free_blocks >= n) {
            // From where the last search ended, then from the start.
            for (0..2) |pass| {
                var i = if (pass == 0) h.rover else 0;
                var run: u32 = 0;
                while (i < h.n_blocks) {
                    const b = h.blocks[i];
                    if (b.state == 0) {
                        run += 1;
                        i += 1;
                        if (run == n) {
                            h.free_blocks -= n;
                            h.rover = i;
                            return i - n;
                        }
                    } else {
                        run = 0;
                        i += if (b.state == 2) b.n else 1;
                    }
                }
            }
        }
        if (h.n_blocks + n > h.max_blocks) return null;
        const at = h.n_blocks;
        h.region.need((@as(usize, at) + n) << block_bits) catch return null;
        h.blocks_mem.need((@as(usize, at) + n) * @sizeOf(Block)) catch return null;
        h.n_blocks += n;
        return at;
    }

    /// A zeroed cell of `size` bytes or a few more; null: no memory left.
    pub fn alloc(h: *Heap, kind: Kind, size: usize) ?*Cell {
        if (size <= max_small) {
            const c = class_of[(size + 15) / 16];
            const f = h.lists[c] orelse blk: {
                if (!h.refill(c)) return null;
                break :blk h.lists[c].?;
            };
            h.lists[c] = f.next;
            const bytes: [*]align(16) u8 = @ptrCast(@alignCast(f));
            @memset(bytes[0..classes[c]], 0);
            h.live += classes[c];
            const cell: *Cell = @ptrCast(f);
            cell.kind = kind;
            return cell;
        }
        const n: u32 = @intCast((size + block_size - 1) >> block_bits);
        const at = h.takeBlocks(n) orelse return null;
        h.blocks[at] = .{ .state = 2, .n = n };
        for (1..n) |i| h.blocks[at + i] = .{ .state = 3, .n = @intCast(i) };
        const bytes = h.blockAt(at);
        @memset(bytes[0 .. @as(usize, n) << block_bits], 0);
        h.live += @as(usize, n) << block_bits;
        const cell: *Cell = @ptrCast(@alignCast(bytes));
        cell.kind = kind;
        return cell;
    }

    fn refill(h: *Heap, c: u8) bool {
        const at = h.takeBlocks(1) orelse return false;
        h.blocks[at] = .{ .state = 1, .class = c };
        const size = classes[c];
        const base = h.blockAt(at);
        var i: usize = block_size / size;
        while (i > 0) {
            i -= 1;
            const f: *Free = @ptrCast(@alignCast(base + i * size));
            f.* = .{ .cell = .{ .kind = .free }, .next = h.lists[c] };
            h.lists[c] = f;
        }
        return true;
    }

    /// How many bytes the cell really has.
    pub fn sizeOf(h: *const Heap, cell: *const Cell) usize {
        const b = h.blocks[(@intFromPtr(cell) - @intFromPtr(h.region.base)) >> block_bits];
        return if (b.state == 1) classes[b.class] else @as(usize, b.n) << block_bits;
    }

    /// The live cell that the address `p` lies in, if any.
    pub fn find(h: *const Heap, p: usize) ?*Cell {
        const base = @intFromPtr(h.region.base);
        if (p < base) return null;
        var i = (p - base) >> block_bits;
        if (i >= h.n_blocks) return null;
        const b = h.blocks[i];
        switch (b.state) {
            1 => {
                const size = classes[b.class];
                const k = ((p - base) & (block_size - 1)) / size;
                if (k >= block_size / size) return null;
                const cell: *Cell = @ptrCast(@alignCast(h.blockAt(i) + k * size));
                return if (cell.kind == .free) null else cell;
            },
            0 => return null,
            else => {
                if (b.state == 3) i -= b.n;
                return @ptrCast(@alignCast(h.blockAt(i)));
            },
        }
    }

    pub inline fn mark(h: *Heap, cell: *Cell) void {
        if (cell.mark != 0) return;
        cell.mark = 1;
        if (cell.kind == .raw) return;
        if (h.n_marks == h.marks_cap) {
            // Room for a mark for every live cell was reserved.
            h.marks_mem.need((h.marks_cap + 4096) * 8) catch @panic("no memory for the collector");
            h.marks_cap = h.marks_mem.committed / 8;
        }
        h.marks[h.n_marks] = cell;
        h.n_marks += 1;
    }
    pub fn next(h: *Heap) ?*Cell {
        if (h.n_marks == 0) return null;
        h.n_marks -= 1;
        return h.marks[h.n_marks];
    }

    /// Marks what words between two addresses of a stack seem to point at.
    pub fn markWords(h: *Heap, from: usize, to: usize) void {
        var p = std.mem.alignForward(usize, from, 8);
        while (p + 8 <= to) : (p += 8) {
            const w = @as(*const usize, @ptrFromInt(p)).*;
            if (h.find(w & 0xFFFF_FFFF_FFFF)) |c| h.mark(c);
        }
    }

    /// Frees every cell without a mark. `dead` runs before for what must know.
    pub fn sweep(h: *Heap) void {
        h.lists = @splat(null);
        h.live = 0;
        h.free_blocks = 0;
        h.rover = 0;
        var i: u32 = 0;
        while (i < h.n_blocks) {
            const b = &h.blocks[i];
            switch (b.state) {
                0 => {
                    h.free_blocks += 1;
                    i += 1;
                },
                1 => {
                    const size = classes[b.class];
                    const n = block_size / size;
                    const base = h.blockAt(i);
                    const was = h.lists[b.class];
                    var used: usize = 0;
                    var k: usize = n;
                    while (k > 0) {
                        k -= 1;
                        const cell: *Cell = @ptrCast(@alignCast(base + k * size));
                        if (cell.mark != 0) {
                            cell.mark = 0;
                            used += 1;
                            continue;
                        }
                        if (strict) @memset((base + k * size)[0..size], 0xAA);
                        const f: *Free = @ptrCast(cell);
                        f.* = .{ .cell = .{ .kind = .free }, .next = h.lists[b.class] };
                        h.lists[b.class] = f;
                    }
                    if (used == 0) {
                        h.lists[b.class] = was;
                        b.state = 0;
                        h.free_blocks += 1;
                    } else h.live += used * size;
                    i += 1;
                },
                else => {
                    const cell: *Cell = @ptrCast(@alignCast(h.blockAt(i)));
                    const n = b.n;
                    if (cell.mark != 0) {
                        cell.mark = 0;
                        h.live += @as(usize, n) << block_bits;
                    } else {
                        if (strict) @memset(h.blockAt(i)[0 .. @as(usize, n) << block_bits], 0xAA);
                        for (0..n) |k| h.blocks[i + k].state = 0;
                        h.free_blocks += n;
                    }
                    i += n;
                },
            }
        }
        h.collections += 1;
        h.trigger = if (strict) h.live + (16 << 10) else @max(24 << 20, h.live + h.live / 2 + (8 << 20));
    }
};
