//! NVM Express drives, polled: one admin queue pair and one I/O queue pair,
//! one command at a time, data through a buffer of its own (the caller's may
//! be anywhere). Written from the NVM Express base specification 1.4c;
//! section and figure numbers are that document's.
//!
//! Every wait has a limit. A command that is not answered ends in a
//! controller reset, which also ends the controller's memory accesses, and is
//! tried once more; after that the drive is given up on.
//!
//! Not thread-safe: the owner locks.
const std = @import("std");
const block = @import("block.sig");

pub const Error = error{
    /// The registers read all ones: the function is not on the bus.
    Gone,
    Timeout,
    /// CSTS.CFS: the controller gave up.
    Fatal,
    /// A command ended with an error status (`last_status`).
    Refused,
    /// The drive refuses writes.
    ReadOnly,
    /// A controller or format this driver does not do (`why`).
    Unsupported,
    /// After a restart it is another drive.
    Changed,
    BadRequest,
};

/// 32-bit registers (3.1); the 64-bit ones are read and written in halves.
pub const reg = struct {
    pub const CAP = 0x00;
    pub const VS = 0x08;
    pub const CC = 0x14;
    pub const CSTS = 0x1c;
    pub const AQA = 0x24;
    pub const ASQ = 0x28;
    pub const ACQ = 0x30;
    pub const DOORBELLS = 0x1000;
};
const CC_EN: u32 = 1;
const CC_SHN: u32 = 3 << 14;
const CC_SHN_NORMAL: u32 = 1 << 14;
/// 4 KiB pages, the NVM command set, 64-byte commands, 16-byte completions.
const CC_SIZES: u32 = (6 << 16) | (4 << 20);
const CSTS_RDY: u32 = 1;
const CSTS_CFS: u32 = 2;
const CSTS_SHST: u32 = 3 << 2;
const CSTS_SHST_DONE: u32 = 2 << 2;

const admin = struct {
    const delete_sq = 0x00;
    const create_sq = 0x01;
    const delete_cq = 0x04;
    const create_cq = 0x05;
    const identify = 0x06;
    const set_features = 0x09;
};
const nvm = struct {
    const flush = 0x00;
    const write = 0x01;
    const read = 0x02;
};

/// Memory the controller reads and writes, contiguous and page aligned, as
/// the processor sees it. `bus`: what to add for the controller's view.
pub const Memory = struct {
    base: u64,
    data_pages: u32,
    bus: u64 = 0,
    const admin_sq = 0;
    const admin_cq = 1;
    const io_sq = 2;
    const io_cq = 3;
    const answer = 4;
    const list = 5;
    /// Pages before the data's.
    pub const fixed_pages = 6;
    /// The most a single PRP list page describes, and the first entry.
    pub const max_data_pages = 513;

    pub fn pages(data_pages: u32) u32 {
        return fixed_pages + data_pages;
    }
    fn at(m: Memory, page: u64) u64 {
        return m.base + page * 4096;
    }
};

pub const MAX_SPACES = 4;
const DEPTH = 16;

const ADMIN_US = 10_000_000;
const IO_US = 10_000_000;
/// A flush writes out the whole cache.
const FLUSH_US = 30_000_000;
/// The longest start after sleep, and after a controller that stopped.
const RESTART_US = 30_000_000;

/// What a status (completion dword 3, bits 31:17) says, for the log
/// (4.6.1.2).
pub fn statusText(status: u15) []const u8 {
    return switch (status & 0x7ff) {
        0x000 => "done",
        0x001 => "unknown command",
        0x002 => "invalid field",
        0x004 => "its data transfer failed",
        0x005 => "aborted, power loss",
        0x006 => "internal error",
        0x00b => "invalid namespace or format",
        0x013 => "PRP offset invalid",
        0x015 => "operation denied",
        0x01c => "sanitize failed",
        0x01d => "sanitize in progress",
        0x020 => "write protected",
        0x021 => "interrupted",
        0x022 => "transient transport error",
        0x080 => "past the end",
        0x081 => "capacity exceeded",
        0x082 => "not ready",
        0x083 => "reservation conflict",
        0x084 => "format in progress",
        0x182 => "write to a read-only range",
        0x280 => "write fault",
        0x281 => "unrecovered read error",
        0x286 => "access denied (locked?)",
        0x287 => "unwritten block",
        else => "error",
    };
}

fn retryable(status: u15) bool {
    // (Do Not Retry, bit 14 here)
    return status & 0x4000 == 0;
}

const Queue = struct {
    sq: u64 = 0,
    cq: u64 = 0,
    id: u32 = 0,
    depth: u16 = 0,
    tail: u16 = 0,
    head: u16 = 0,
    phase: u1 = 1,
};

/// `Io`: read32(offset), write32(offset, value) on BAR 0; nowUs();
/// delay(us); relax(); barrier() (all memory accesses before it are seen
/// before those after it); stopDma() (the function may not reach memory any
/// more: a controller that does not stop).
pub fn Controller(comptime Io: type) type {
    return struct {
        const Self = @This();

        pub const Space = struct {
            owner: *Self = undefined,
            id: u32 = 0,
            blocks: u64 = 0,
            shift: u5 = 9,
            read_only: bool = false,
            /// Written since its cache was last flushed.
            dirty: bool = false,
            /// The power went while dirty: some of it may be gone. The next
            /// flush says so.
            lost: bool = false,

            fn ctx(p: *anyopaque) *Space {
                return @ptrCast(@alignCast(p));
            }
            fn vread(p: *anyopaque, lba: u64, out: []u8) block.Error!void {
                const s = ctx(p);
                return s.owner.read(s, lba, out) catch |e| translate(e);
            }
            fn vwrite(p: *anyopaque, lba: u64, data: []const u8) block.Error!void {
                const s = ctx(p);
                return s.owner.write(s, lba, data) catch |e| translate(e);
            }
            fn vflush(p: *anyopaque) block.Error!void {
                const s = ctx(p);
                return s.owner.flush(s) catch |e| translate(e);
            }
        };

        io: *Io,
        mem: Memory,
        /// Bytes of BAR 0 that are mapped.
        window: u64,

        state: enum { new, running, down, dead } = .new,
        known: bool = false,
        stride: u32 = 4,
        ready_us: u64 = 500_000,
        shutdown_us: u64 = 0,
        max_bytes: u32 = 0,
        version: u32 = 0,
        cap: [2]u32 = .{ 0, 0 },
        cached: bool = false,
        admin_queue: Queue = .{},
        io_queue: Queue = .{},
        next_id: u16 = 0,
        deadline: u64 = std.math.maxInt(u64),

        spaces: [MAX_SPACES]Space = @splat(.{}),
        space_count: usize = 0,
        /// Namespaces left out, and why the last one was.
        refused_spaces: u32 = 0,

        model_text: [40]u8 = @splat(0),
        model_len: u8 = 0,
        serial_text: [20]u8 = @splat(0),
        serial_len: u8 = 0,
        firmware_text: [8]u8 = @splat(0),
        firmware_len: u8 = 0,

        /// For the log after a failure.
        why: []const u8 = "",
        last_status: u15 = 0,
        last_opcode: u8 = 0,
        last_csts: u32 = 0,
        resets: u32 = 0,
        retries: u32 = 0,

        pub fn model(self: *const Self) []const u8 {
            return self.model_text[0..self.model_len];
        }
        pub fn serial(self: *const Self) []const u8 {
            return self.serial_text[0..self.serial_len];
        }
        pub fn firmware(self: *const Self) []const u8 {
            return self.firmware_text[0..self.firmware_len];
        }

        const vtable = block.Disk.VTable{ .read = Space.vread, .write = Space.vwrite, .flush = Space.vflush };

        /// Namespace `i` as a disk; the controller must stay where it is.
        pub fn disk(self: *Self, i: usize) block.Disk {
            const s = &self.spaces[i];
            return .{
                .ctx = s,
                .vtable = &vtable,
                .blocks = s.blocks,
                .block_bytes = @as(u32, 1) << s.shift,
                .max_bytes = self.max_bytes,
                .model = self.model(),
                .serial = self.serial(),
                .kind = "NVMe SSD",
            };
        }

        fn translate(e: Error) block.Error {
            return switch (e) {
                error.Gone, error.Timeout, error.Fatal, error.Changed => error.Timeout,
                error.Refused, error.Unsupported => error.Device,
                error.ReadOnly => error.ReadOnly,
                error.BadRequest => error.Range,
            };
        }

        fn unsupported(self: *Self, why: []const u8) Error {
            self.why = why;
            return error.Unsupported;
        }

        // ── Registers and waits ─────────────────────────────────────────

        fn write64(self: *Self, at: u32, v: u64) void {
            self.io.write32(at, @truncate(v));
            self.io.write32(at + 4, @truncate(v >> 32));
        }

        fn limit(self: *Self, us: u64) u64 {
            return @min(self.io.nowUs() +| us, self.deadline);
        }

        fn waitStatus(self: *Self, mask: u32, want: u32, us: u64) Error!void {
            const until = self.limit(us);
            while (true) {
                const v = self.io.read32(reg.CSTS);
                self.last_csts = v;
                if (v == 0xffff_ffff) return error.Gone;
                if (v & mask == want) return;
                if (v & CSTS_CFS != 0 and want != 0) return error.Fatal;
                if (self.io.nowUs() > until) return error.Timeout;
                self.io.relax();
            }
        }

        // ── Reset and enable (7.6.1) ────────────────────────────────────

        fn disable(self: *Self) Error!void {
            const cc = self.io.read32(reg.CC);
            if (cc == 0xffff_ffff) return error.Gone;
            if (cc & CC_EN != 0) {
                // (clearing EN before RDY came up is undefined: Figure 78)
                self.waitStatus(CSTS_RDY, CSTS_RDY, self.ready_us) catch |e| if (e == error.Gone) return e;
                self.io.write32(reg.CC, cc & ~(CC_EN | CC_SHN));
            }
            try self.waitStatus(CSTS_RDY, 0, self.ready_us);
        }

        fn enable(self: *Self) Error!void {
            self.cap = .{ self.io.read32(reg.CAP), self.io.read32(reg.CAP + 4) };
            const lo = self.cap[0];
            const hi = self.cap[1];
            if (lo == 0xffff_ffff) return error.Gone;
            if (lo & 0xffff == 0) return self.unsupported("no capabilities");
            self.version = self.io.read32(reg.VS);
            self.ready_us = @as(u64, @max(lo >> 24, 1)) * 500_000;
            self.stride = @as(u32, 4) << @intCast(hi & 0xf);
            if ((hi >> 5) & 1 == 0) return self.unsupported("no NVM command set");
            if ((hi >> 16) & 0xf != 0) return self.unsupported("no 4 KiB pages");
            if (reg.DOORBELLS + 4 * @as(u64, self.stride) > self.window) return self.unsupported("doorbells outside its registers");
            try self.disable();

            const depth: u16 = @intCast(@min(DEPTH, (lo & 0xffff) + 1));
            self.admin_queue = .{ .sq = self.mem.at(Memory.admin_sq), .cq = self.mem.at(Memory.admin_cq), .id = 0, .depth = DEPTH };
            self.io_queue = .{ .sq = self.mem.at(Memory.io_sq), .cq = self.mem.at(Memory.io_cq), .id = 1, .depth = depth };
            // (old completions would look like new ones)
            @memset(@as([*]u8, @ptrFromInt(self.mem.base))[0 .. 4 * 4096], 0);
            self.io.write32(reg.AQA, ((DEPTH - 1) << 16) | (DEPTH - 1));
            self.write64(reg.ASQ, self.admin_queue.sq +% self.mem.bus);
            self.write64(reg.ACQ, self.admin_queue.cq +% self.mem.bus);
            self.io.barrier();
            self.io.write32(reg.CC, CC_SIZES);
            self.io.write32(reg.CC, CC_SIZES | CC_EN);
            try self.waitStatus(CSTS_RDY, CSTS_RDY, self.ready_us);
        }

        // ── Commands ────────────────────────────────────────────────────

        const Command = struct {
            opcode: u8,
            space: u32 = 0,
            prp1: u64 = 0,
            prp2: u64 = 0,
            dw10: u32 = 0,
            dw11: u32 = 0,
            dw12: u32 = 0,
        };

        /// One command and its answer (completion dword 0).
        fn once(self: *Self, q: *Queue, c: Command, us: u64) Error!u32 {
            const id = self.next_id;
            // (FFFFh is not to be used: Figure 126's error log)
            self.next_id = if (id >= 0xfffe) 0 else id + 1;
            self.last_opcode = c.opcode;
            const entry: *volatile [16]u32 = @ptrFromInt(q.sq + @as(u64, q.tail) * 64);
            const words = [16]u32{
                c.opcode | (@as(u32, id) << 16), c.space,                 0,                 0,
                0,                             0,                       @truncate(c.prp1), @truncate(c.prp1 >> 32),
                @truncate(c.prp2),             @truncate(c.prp2 >> 32), c.dw10,            c.dw11,
                c.dw12,                        0,                       0,                 0,
            };
            for (entry, words) |*to, from| to.* = from;
            q.tail = if (q.tail + 1 == q.depth) 0 else q.tail + 1;
            self.io.barrier();
            self.io.write32(reg.DOORBELLS + 2 * q.id * self.stride, q.tail);

            const until = self.limit(us);
            var look = self.io.nowUs() + 1_000;
            while (true) {
                const done: *const volatile [4]u32 = @ptrFromInt(q.cq + @as(u64, q.head) * 16);
                const last = done[3];
                if ((last >> 16) & 1 == q.phase) {
                    self.io.barrier();
                    const result = done[0];
                    q.head += 1;
                    if (q.head == q.depth) {
                        q.head = 0;
                        q.phase ^= 1;
                    }
                    self.io.write32(reg.DOORBELLS + (2 * q.id + 1) * self.stride, q.head);
                    // (an answer to something else: nothing else was asked)
                    if (@as(u16, @truncate(last)) != id) continue;
                    self.last_status = @truncate(last >> 17);
                    if (self.last_status & 0x7ff != 0) return error.Refused;
                    return result;
                }
                const now = self.io.nowUs();
                if (now >= look) {
                    look = now + 1_000;
                    self.last_csts = self.io.read32(reg.CSTS);
                    if (self.last_csts == 0xffff_ffff) return error.Gone;
                    if (self.last_csts & CSTS_CFS != 0) return error.Fatal;
                }
                if (now > until) return error.Timeout;
                self.io.relax();
            }
        }

        /// A command, again when the controller says that may help.
        fn run(self: *Self, q: *Queue, c: Command, us: u64) Error!u32 {
            const until = self.limit(us);
            var tries: u32 = 0;
            while (true) {
                return self.once(q, c, us) catch |e| {
                    if (e != error.Refused or !retryable(self.last_status)) return e;
                    const not_ready = self.last_status & 0x7ff == 0x082;
                    tries += 1;
                    if (if (not_ready) self.io.nowUs() > until else tries > 3) return e;
                    self.retries += 1;
                    self.io.delay(if (not_ready) 50_000 else 10_000);
                    continue;
                };
            }
        }

        fn identify(self: *Self, what: u32, space: u32) Error!*const [4096]u8 {
            const page = self.mem.at(Memory.answer);
            @memset(@as([*]u8, @ptrFromInt(page))[0..4096], 0);
            _ = try self.run(&self.admin_queue, .{ .opcode = admin.identify, .space = space, .prp1 = page +% self.mem.bus, .dw10 = what }, ADMIN_US);
            return @ptrFromInt(page);
        }

        // ── Start ───────────────────────────────────────────────────────

        /// The controller reset, enabled, asked who it is, and its queues
        /// made; within about `us` altogether. Again after shutdown(): then
        /// it must be the same drive.
        pub fn start(self: *Self, us: u64) Error!void {
            if (self.state == .dead) return error.Timeout;
            // (it was left enabled, even by a shutdown: its power went)
            if (self.known and self.io.read32(reg.CC) & CC_EN == 0) for (&self.spaces) |*s| if (s.dirty) {
                s.lost = true;
            };
            self.deadline = self.io.nowUs() +| us;
            defer self.deadline = std.math.maxInt(u64);
            self.begin() catch |e| {
                self.giveUp();
                return e;
            };
            self.known = true;
            self.state = .running;
        }

        fn begin(self: *Self) Error!void {
            std.debug.assert(self.mem.base % 4096 == 0 and self.mem.data_pages >= 1 and self.mem.data_pages <= Memory.max_data_pages);
            try self.enable();
            try self.identifyController();
            // One queue pair (0 means one).
            _ = self.run(&self.admin_queue, .{ .opcode = admin.set_features, .dw10 = 0x07, .dw11 = 0 }, ADMIN_US) catch |e| if (e != error.Refused) return e;
            const size = (@as(u32, self.io_queue.depth - 1) << 16) | 1;
            _ = try self.run(&self.admin_queue, .{ .opcode = admin.create_cq, .prp1 = self.io_queue.cq +% self.mem.bus, .dw10 = size, .dw11 = 1 }, ADMIN_US);
            _ = try self.run(&self.admin_queue, .{ .opcode = admin.create_sq, .prp1 = self.io_queue.sq +% self.mem.bus, .dw10 = size, .dw11 = (1 << 16) | 1 }, ADMIN_US);
            try self.identifySpaces();
        }

        fn identifyController(self: *Self) Error!void {
            const d = try self.identify(1, 0);
            if (self.known) {
                var s: [20]u8 = undefined;
                var m: [40]u8 = undefined;
                if (!std.mem.eql(u8, tidy(&s, d[4..24]), self.serial()) or !std.mem.eql(u8, tidy(&m, d[24..64]), self.model())) return error.Changed;
            } else {
                self.serial_len = @intCast(tidy(&self.serial_text, d[4..24]).len);
                self.model_len = @intCast(tidy(&self.model_text, d[24..64]).len);
                self.firmware_len = @intCast(tidy(&self.firmware_text, d[64..72]).len);
            }
            if (d[111] > 1) return self.unsupported("not a controller of drives");
            if (d[512] & 0xf > 6 or d[513] & 0xf > 4) return self.unsupported("larger queue entries");
            const own: u64 = @as(u64, self.mem.data_pages) * 4096;
            const theirs: u64 = if (d[77] == 0 or d[77] > 20) own else @as(u64, 4096) << @intCast(d[77]);
            self.max_bytes = @intCast(@min(own, theirs));
            self.shutdown_us = std.mem.readInt(u32, d[88..92], .little);
            self.cached = d[525] & 1 != 0;
        }

        fn identifySpaces(self: *Self) Error!void {
            var ids: [16]u32 = undefined;
            var n: usize = 0;
            if (self.known) {
                n = self.space_count;
                for (self.spaces[0..n], ids[0..n]) |s, *id| id.* = s.id;
            } else {
                self.space_count = 0;
                self.refused_spaces = 0;
                const page = self.mem.at(Memory.answer);
                const total = std.mem.readInt(u32, @as(*const [4096]u8, @ptrFromInt(page))[516..520], .little);
                var listed = false;
                // (the list of active ones: since 1.1)
                if (self.version >= 0x0001_0100) {
                    if (self.identify(2, 0)) |d| {
                        listed = true;
                        while (n < ids.len) : (n += 1) {
                            ids[n] = std.mem.readInt(u32, d[n * 4 ..][0..4], .little);
                            if (ids[n] == 0) break;
                        }
                    } else |e| if (e != error.Refused) return e;
                }
                if (!listed) while (n < @min(total, ids.len)) : (n += 1) {
                    ids[n] = @intCast(n + 1);
                };
            }
            for (ids[0..n], 0..) |id, i| {
                if (!self.known and self.space_count == MAX_SPACES) break;
                const d = try self.identify(0, id);
                const s = readSpace(d) catch |e| {
                    if (self.known) return error.Changed;
                    // (all zeros: a namespace that is not there)
                    if (e == error.Absent) continue;
                    self.refused_spaces += 1;
                    self.why = switch (e) {
                        error.Metadata => "formatted with metadata",
                        else => "formatted with a block size that is not 512 or 4096",
                    };
                    continue;
                };
                if (self.known) {
                    const was = self.spaces[i];
                    if (was.blocks != s.blocks or was.shift != s.shift) return error.Changed;
                    self.spaces[i].read_only = s.read_only;
                    continue;
                }
                self.spaces[self.space_count] = .{ .owner = self, .id = id, .blocks = s.blocks, .shift = s.shift, .read_only = s.read_only };
                self.space_count += 1;
            }
        }

        // ── Reading and writing ─────────────────────────────────────────

        /// Awake and enabled (it is started again after a shutdown for sleep,
        /// or when it lost its state with its power).
        fn ready(self: *Self) Error!void {
            switch (self.state) {
                .dead => return error.Timeout,
                .new => return error.BadRequest,
                .down => return self.start(RESTART_US),
                .running => {
                    const cc = self.io.read32(reg.CC);
                    if (cc == 0xffff_ffff) {
                        self.giveUp();
                        return error.Gone;
                    }
                    if (cc & CC_EN == 0) return self.start(RESTART_US);
                },
            }
        }

        /// No more memory accesses from it, and it is not used again.
        fn giveUp(self: *Self) void {
            self.state = .dead;
            const was = self.deadline;
            // (a stop has its own time: the start's may be used up)
            self.deadline = self.io.nowUs() +| 5_000_000;
            self.disable() catch self.io.stopDma();
            self.deadline = was;
        }

        /// An I/O command; when it is not answered, the controller is reset
        /// and it is tried once more (reads and writes may be repeated).
        fn transfer(self: *Self, c: Command, us: u64) Error!void {
            try self.ready();
            _ = self.run(&self.io_queue, c, us) catch |e| switch (e) {
                error.Timeout, error.Fatal => {
                    self.resets += 1;
                    try self.start(RESTART_US);
                    _ = self.run(&self.io_queue, c, us) catch |again| {
                        if (again != error.Refused) self.giveUp();
                        return again;
                    };
                },
                error.Gone => {
                    self.giveUp();
                    return e;
                },
                else => return e,
            };
        }

        fn check(self: *Self, s: *const Space, lba: u64, len: usize) Error!u32 {
            const unit = @as(usize, 1) << s.shift;
            if (len == 0 or len > self.max_bytes or len % unit != 0) return error.BadRequest;
            const n = len >> s.shift;
            if (lba >= s.blocks or n > s.blocks - lba) return error.BadRequest;
            return @intCast(n);
        }

        /// The data buffer as PRP entries (4.3).
        fn describe(self: *Self, len: usize) [2]u64 {
            const data = self.mem.at(Memory.fixed_pages) +% self.mem.bus;
            if (len <= 4096) return .{ data, 0 };
            if (len <= 8192) return .{ data, data + 4096 };
            const list = self.mem.at(Memory.list);
            const entries: [*]volatile u64 = @ptrFromInt(list);
            for (0..(len + 4095) / 4096 - 1) |i| entries[i] = data + (i + 1) * 4096;
            return .{ data, list +% self.mem.bus };
        }

        fn buffer(self: *Self, len: usize) []u8 {
            return @as([*]u8, @ptrFromInt(self.mem.at(Memory.fixed_pages)))[0..len];
        }

        pub fn read(self: *Self, s: *const Space, lba: u64, out: []u8) Error!void {
            const n = try self.check(s, lba, out.len);
            const prp = self.describe(out.len);
            try self.transfer(.{ .opcode = nvm.read, .space = s.id, .prp1 = prp[0], .prp2 = prp[1], .dw10 = @truncate(lba), .dw11 = @truncate(lba >> 32), .dw12 = n - 1 }, IO_US);
            @memcpy(out, self.buffer(out.len));
        }

        pub fn write(self: *Self, s: *Space, lba: u64, data: []const u8) Error!void {
            const n = try self.check(s, lba, data.len);
            if (s.read_only) return error.ReadOnly;
            try self.ready();
            if (self.cached) s.dirty = true;
            const prp = self.describe(data.len);
            @memcpy(self.buffer(data.len), data);
            self.transfer(.{ .opcode = nvm.write, .space = s.id, .prp1 = prp[0], .prp2 = prp[1], .dw10 = @truncate(lba), .dw11 = @truncate(lba >> 32), .dw12 = n - 1 }, IO_US) catch |e| {
                if (e == error.Refused) switch (self.last_status & 0x7ff) {
                    0x020, 0x182 => return error.ReadOnly,
                    else => {},
                };
                return e;
            };
        }

        /// What was written is on the medium. (Without a volatile cache it
        /// was when each write ended.) An error, once, when the drive lost
        /// its power since: some of it may be gone.
        pub fn flush(self: *Self, s: *Space) Error!void {
            if (self.state == .dead) return error.Timeout;
            // (a shutdown that went well flushed it: not dirty)
            if (s.dirty) {
                try self.transfer(.{ .opcode = nvm.flush, .space = s.id }, FLUSH_US);
                s.dirty = false;
            }
            if (s.lost) {
                s.lost = false;
                self.why = "it lost its power before a flush";
                return error.Refused;
            }
        }

        /// The drive itself asked again whether it is still the one that was
        /// found. If not it is not used again.
        pub fn reidentify(self: *Self) Error!void {
            try self.ready();
            if (self.who()) return else |e| switch (e) {
                // (a start asks it too)
                error.Timeout, error.Fatal => return self.start(RESTART_US),
                else => {
                    self.giveUp();
                    return e;
                },
            }
        }
        fn who(self: *Self) Error!void {
            try self.identifyController();
            try self.identifySpaces();
        }

        // ── Shutdown (7.6.2) ────────────────────────────────────────────

        /// The drive made ready to lose its power, within about `us`. True:
        /// it said so (or was never started). It starts again when used.
        pub fn shutdown(self: *Self, us: u64) bool {
            switch (self.state) {
                .new => return true,
                .down => {
                    for (&self.spaces) |*s| if (s.dirty) return false;
                    return true;
                },
                .dead => return false,
                .running => {},
            }
            self.deadline = self.io.nowUs() +| us;
            defer self.deadline = std.math.maxInt(u64);
            const enabled = self.io.read32(reg.CC);
            if (enabled == 0xffff_ffff or enabled & CC_EN == 0) { // (its power went already)
                self.state = .down;
                for (&self.spaces) |*s| if (s.dirty) return false;
                return true;
            }
            // (a queue that is not deleted in time does not keep it from the
            // shutdown itself)
            for ([_]u8{ admin.delete_sq, admin.delete_cq }) |opcode|
                _ = self.once(&self.admin_queue, .{ .opcode = opcode, .dw10 = 1 }, 1_000_000) catch break;
            self.state = .down;
            const cc = self.io.read32(reg.CC);
            if (cc == 0xffff_ffff) return false;
            self.io.write32(reg.CC, (cc & ~CC_SHN) | CC_SHN_NORMAL);
            // (RTD3E is a typical time; drives that give none get as long as
            // Linux allows)
            self.waitStatus(CSTS_SHST, CSTS_SHST_DONE, std.math.clamp(2 * self.shutdown_us, 5_000_000, 30_000_000)) catch return false;
            for (&self.spaces) |*s| s.dirty = false;
            return true;
        }
    };
}

const Shape = struct { blocks: u64, shift: u5, read_only: bool };

/// Identify Namespace (Figure 249).
fn readSpace(d: *const [4096]u8) error{ Absent, Metadata, BlockSize }!Shape {
    const blocks = std.mem.readInt(u64, d[0..8], .little);
    if (blocks == 0) return error.Absent;
    // (bits 6:5 extend the index since 2.0 when there are more than 16)
    var index: usize = d[26] & 0xf;
    if (d[25] > 15) index |= @as(usize, (d[26] >> 5) & 3) << 4;
    const format = std.mem.readInt(u32, d[128 + index * 4 ..][0..4], .little);
    if (format & 0xffff != 0) return error.Metadata;
    const shift: u8 = @truncate(format >> 16);
    if (shift != 9 and shift != 12) return error.BlockSize;
    if (blocks > @as(u64, std.math.maxInt(u64)) >> @intCast(shift)) return error.BlockSize;
    return .{ .blocks = blocks, .shift = @intCast(shift), .read_only = d[99] & 1 != 0 };
}

/// An ASCII field: trimmed, and nothing in it that a log would trip over.
pub fn tidy(out: []u8, field: []const u8) []const u8 {
    const t = std.mem.trim(u8, field, " \x00");
    for (out[0..t.len], t) |*o, c| o.* = if (c >= 0x20 and c < 0x7f) c else '?';
    return out[0..t.len];
}

test {
    _ = @import("nvme_test.sig");
}
