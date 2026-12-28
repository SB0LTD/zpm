//! An emulated Intel GPU for tests: `device.Device` over memory of the
//! caller's. It reads the batch as the command streamer does, fetches the
//! descriptors, constants and surfaces it points at, and runs every thread
//! of every group in emu.sig.
//!
//! Written from the PRMs' command and structure tables (DG1 Vol 2a and 2d;
//! field positions as bit numbers, as Mesa's genxml has them), not from
//! gpgpu.sig, which makes the batches. What the PRM calls reserved or
//! forbids is an error here: a command not known, a base address set on
//! Gen12 outside the 3D pipeline, constants loaded while a dispatch may
//! still read them, a barrier the descriptor did not ask for.

const std = @import("std");
const dv = @import("device.sig");
const eu = @import("eu.sig");
const emu = @import("emu.sig");
const Gen = eu.Gen;

/// Between buffers in the GPU's address space, so that no offset reaches
/// from one into the next.
pub const SPACING: u64 = 1 << 33;
pub const MAX_BUFFERS = 128;
pub const MAX_CODE = 32768;

const Slot = struct { va: u64 = 0, bytes: []u8 = &.{}, live: bool = false, writable: bool = true, own: bool = false };

/// The scratch of one device.
pub const Work = struct {
    code: [MAX_CODE]eu.Inst = undefined,
    threads: [64]emu.Thread = undefined,
    slm: [65536]u8 align(64) = undefined,
};

pub const Fault = struct {
    /// the batch's word, and what was wrong there
    at: u32 = 0,
    why: []const u8 = "",
    trap: emu.Trap = .{},
    /// the instruction the trap was at
    inst: ?eu.Inst = null,
    group: [3]u32 = .{ 0, 0, 0 },

    pub fn text(f: *const Fault, gen: Gen, buf: []u8) []const u8 {
        var n: usize = 0;
        const head = std.fmt.bufPrint(buf, "{s} (word {d}) {s} at {d}, thread {d}, {x} {x}: ", .{ f.why, f.at, @tagName(f.trap.what), f.trap.ip, f.trap.thread, f.trap.where, f.trap.offset }) catch return buf[0..0];
        n = head.len;
        if (f.inst) |*in| if (buf.len - n > 300) {
            n += eu.disassemble(gen, in, buf[n..]).len;
        };
        return buf[0..n];
    }
};

const Bad = error{Bad};

pub const Emu = struct {
    gen: Gen = .gen12,
    info: dv.Info = .{},
    work: *Work = undefined,
    arena: []u8 = &.{},
    used: usize = 0,
    slots: [MAX_BUFFERS]Slot = [_]Slot{.{}} ** MAX_BUFFERS,
    nslots: usize = 0,
    options: emu.Options = .{},
    fences: u64 = 0,
    lost: bool = false,
    clock: u64 = 1000,
    fault: Fault = .{},
    stats: emu.Stats = .{},
    dispatches: u32 = 0,
    /// batches that came with a stall between two dispatches, and without
    stalls: u32 = 0,

    pub fn init(e: *Emu, gen: Gen, arena: []u8, work: *Work) void {
        e.* = .{ .gen = gen, .arena = arena, .work = work, .info = .{
            .pci_id = switch (gen) {
                .gen8 => 0x1616,
                .gen9 => 0x5917,
                .gen11 => 0x8a52,
                .gen12 => 0x9a49,
            },
            .gen = switch (gen) {
                .gen8 => 80,
                .gen9 => 95,
                .gen11 => 110,
                .gen12 => 120,
            },
            .slices = 1,
            .subslices = 6,
            .eus = 96,
            .threads_per_eu = 7,
            .timestamp_hz = 19_200_000,
            .max_threads = 672,
            .max_group_threads = 64,
            .slm_bytes = 65536,
            .mocs_wb = 0x06,
            .mocs_uc = 0x02,
        } };
        @memcpy(e.info.platform[0..3], "emu");
    }

    pub fn device(e: *Emu) dv.Device {
        return .{ .ctx = e, .vtable = &vtable, .info = &e.info };
    }

    const vtable = dv.Device.VTable{ .alloc = alloc, .import = import, .free = free, .submit = submit, .wait = wait };

    fn self(ctx: *anyopaque) *Emu {
        return @ptrCast(@alignCast(ctx));
    }

    fn slot(e: *Emu, bytes: []u8, writable: bool, own: bool) ?dv.Buffer {
        const ix = for (e.slots[0..e.nslots], 0..) |s, i| {
            if (!s.live) break i;
        } else if (e.nslots < MAX_BUFFERS) e.nslots else return null;
        if (ix == e.nslots) e.nslots += 1;
        const va = SPACING * (@as(u64, ix) + 1);
        e.slots[ix] = .{ .va = va, .bytes = bytes, .live = true, .writable = writable, .own = own };
        return .{ .va = va, .cpu = bytes, .handle = @intCast(ix) };
    }

    fn alloc(ctx: *anyopaque, size: usize) ?dv.Buffer {
        const e = self(ctx);
        const base = @intFromPtr(e.arena.ptr);
        const off = std.mem.alignForward(usize, base + e.used, 4096) - base;
        const n = std.mem.alignForward(usize, @max(size, 1), 4096);
        if (off + n > e.arena.len) return null;
        const b = e.slot(e.arena[off..][0..n], true, true) orelse return null;
        e.used = off + n;
        @memset(b.cpu, 0);
        return b;
    }

    fn import(ctx: *anyopaque, cpu: []u8, writable: bool) ?dv.Buffer {
        if (@intFromPtr(cpu.ptr) % 4096 != 0) return null;
        return self(ctx).slot(cpu, writable, false);
    }

    fn free(ctx: *anyopaque, b: dv.Buffer) void {
        const e = self(ctx);
        if (b.handle >= e.nslots) return;
        e.slots[b.handle].live = false;
        while (e.nslots > 0 and !e.slots[e.nslots - 1].live) e.nslots -= 1;
        // the arena goes back down to the highest buffer still there
        var top: usize = 0;
        for (e.slots[0..e.nslots]) |s| if (s.live and s.own) {
            top = @max(top, @intFromPtr(s.bytes.ptr) - @intFromPtr(e.arena.ptr) + s.bytes.len);
        };
        e.used = top;
    }

    fn submit(ctx: *anyopaque, batch: dv.Buffer, offset: u32, dwords: u32) dv.Error!dv.Fence {
        const e = self(ctx);
        if (e.lost) return error.DeviceLost;
        const words = e.at(batch.va + offset, @as(u64, dwords) * 4) orelse return error.SubmitFailed;
        e.fences += 1;
        var s = Stream{ .e = e, .w = @alignCast(std.mem.bytesAsSlice(u32, words)) };
        s.run() catch {
            e.fault.at = s.i;
            if (e.fault.why.len == 0) e.fault.why = s.why;
            e.lost = true;
        };
        return e.fences;
    }

    fn wait(ctx: *anyopaque, f: dv.Fence, timeout_us: u64) dv.Error!void {
        const e = self(ctx);
        _ = timeout_us;
        if (e.lost) return error.DeviceLost;
        if (f > e.fences) return error.Timeout;
    }

    /// A lost device works again (a test goes on).
    pub fn recover(e: *Emu) void {
        e.lost = false;
        e.fault = .{};
    }

    /// The memory behind a GPU address, whole or not at all.
    fn at(e: *Emu, va: u64, bytes: u64) ?[]u8 {
        for (e.slots[0..e.nslots]) |s| {
            if (!s.live or va < s.va or va - s.va >= s.bytes.len) continue;
            const off: usize = @intCast(va - s.va);
            if (bytes > s.bytes.len - off) return null;
            return s.bytes[off..][0..@intCast(bytes)];
        }
        return null;
    }
};

/// Bits hi..lo of a structure, numbered through its words.
fn field(w: []align(1) const u32, hi: u32, lo: u32) u64 {
    var v: u64 = 0;
    for (lo..hi + 1) |b| v |= @as(u64, (w[b / 32] >> @intCast(b % 32)) & 1) << @intCast(b - lo);
    return v;
}
/// An address field: its value in place, low bits zero.
fn address(w: []align(1) const u32, hi: u32, lo: u32) u64 {
    return field(w, hi, lo) << @intCast(lo % 32);
}

const Stream = struct {
    e: *Emu,
    w: []const u32,
    i: u32 = 0,
    why: []const u8 = "",
    pipeline: u2 = 3,
    dynamic: ?u64 = null,
    surface: ?u64 = null,
    code: ?u64 = null,
    max_threads: u32 = 0,
    curbe_alloc: u32 = 0,
    stalled: bool = false,
    /// dispatches since the last media state flush
    busy: bool = false,
    curbe: ?[]u8 = null,
    desc: ?[]align(1) u32 = null,

    fn bad(s: *Stream, why: []const u8) Bad {
        s.why = why;
        return error.Bad;
    }

    fn run(s: *Stream) Bad!void {
        while (true) {
            if (s.i >= s.w.len) return s.bad("the batch has no end");
            const h = s.w[s.i];
            const left = s.w[s.i..];
            const kind = h >> 29;
            if (kind == 0) {
                switch ((h >> 23) & 0x3f) {
                    0 => s.i += 1,
                    0x0a => return,
                    else => return s.bad("an MI command"),
                }
                continue;
            }
            if (kind != 3) return s.bad("not a render command");
            const code = h >> 16;
            if (code == 0x6904) {
                try s.pipelineSelect(h);
                s.i += 1;
                continue;
            }
            const n = (h & 0xff) + 2;
            if (n > left.len) return s.bad("a command past the batch");
            const c = left[0..n];
            switch (code) {
                0x7a00 => try s.pipeControl(c),
                0x6101 => try s.baseAddress(c),
                0x7000 => {
                    if (n != 9) return s.bad("MEDIA_VFE_STATE's length");
                    if (!s.stalled) return s.bad("MEDIA_VFE_STATE without a stall");
                    if (s.pipeline != 2) return s.bad("not in the compute pipeline");
                    s.max_threads = @intCast(field(c, 127, 112) + 1);
                    if (s.max_threads > s.e.info.max_threads) return s.bad("more threads than there are");
                    s.curbe_alloc = @intCast(field(c, 175, 160));
                    if (s.curbe_alloc % 2 != 0) return s.bad("CURBE allocation");
                    if (field(c, 111, 104) == 0 or field(c, 191, 176) == 0) return s.bad("URB entries");
                },
                0x7001 => {
                    if (n != 4) return s.bad("MEDIA_CURBE_LOAD's length");
                    if (s.busy) return s.bad("constants loaded without a MEDIA_STATE_FLUSH");
                    const len = field(c, 80, 64);
                    if (len % 64 != 0 or c[3] % 64 != 0 or len == 0 or len > s.curbe_alloc * 32) return s.bad("MEDIA_CURBE_LOAD");
                    s.curbe = s.e.at((s.dynamic orelse return s.bad("no dynamic state base")) + c[3], len) orelse return s.bad("constants outside memory");
                },
                0x7002 => {
                    if (n != 4) return s.bad("MEDIA_INTERFACE_DESCRIPTOR_LOAD's length");
                    if (s.busy) return s.bad("a descriptor loaded without a MEDIA_STATE_FLUSH");
                    if (field(c, 80, 64) != 32 or c[3] % 64 != 0) return s.bad("MEDIA_INTERFACE_DESCRIPTOR_LOAD");
                    const b = s.e.at((s.dynamic orelse return s.bad("no dynamic state base")) + c[3], 32) orelse return s.bad("a descriptor outside memory");
                    s.desc = std.mem.bytesAsSlice(u32, b);
                },
                0x7004 => {
                    if (n != 2) return s.bad("MEDIA_STATE_FLUSH's length");
                    s.busy = false;
                },
                0x7105 => try s.walk(c),
                else => return s.bad("a command not known"),
            }
            s.i += n;
            if (code != 0x7a00) s.stalled = false;
        }
    }

    fn pipelineSelect(s: *Stream, h: u32) Bad!void {
        const mask: u32 = if (s.e.gen == .gen8) 3 else (h >> 8) & 0xff;
        if (mask & 3 != 3) return s.bad("PIPELINE_SELECT's mask");
        if (!s.stalled) return s.bad("PIPELINE_SELECT without a stall");
        s.pipeline = @truncate(h);
    }

    fn pipeControl(s: *Stream, c: []const u32) Bad!void {
        if (c.len != 6) return s.bad("PIPE_CONTROL's length");
        const stall = (c[1] >> 20) & 1 != 0;
        // (Broadwell: a stall comes with something to stall for)
        if (stall and c[1] & ((1 << 0) | (1 << 1) | (1 << 5) | (1 << 12) | (1 << 13) | (3 << 14)) == 0) return s.bad("a stall alone");
        if (stall) {
            s.stalled = true;
            s.e.stalls += 1;
        }
        const op = (c[1] >> 14) & 3;
        if (op == 0) return;
        if ((c[1] >> 24) & 1 != 0) return s.bad("a write to the global table");
        const to = s.e.at((@as(u64, c[3]) << 32) | c[2], 8) orelse return s.bad("a write outside memory");
        s.e.clock += 100;
        std.mem.writeInt(u64, to[0..8], switch (op) {
            1 => (@as(u64, c[5]) << 32) | c[4],
            3 => s.e.clock,
            else => return s.bad("PIPE_CONTROL's write"),
        }, .little);
    }

    fn baseAddress(s: *Stream, c: []const u32) Bad!void {
        const want: usize = switch (s.e.gen) {
            .gen8 => 16,
            .gen9 => 19,
            .gen11, .gen12 => 22,
        };
        if (c.len != want) return s.bad("STATE_BASE_ADDRESS's length");
        if (!s.stalled) return s.bad("STATE_BASE_ADDRESS without a stall");
        // Wa_1607854226
        if (s.e.gen == .gen12 and s.pipeline != 0) return s.bad("STATE_BASE_ADDRESS in compute mode");
        for ([_]u32{ 32, 128, 192, 256, 320, 384, 416, 448, 480 }) |bit| {
            if (field(c, bit, bit) == 0) return s.bad("a base address not written");
        }
        for ([_]u32{ 396, 428, 460, 492 }) |lo| if (field(c, lo + 19, lo) == 0) return s.bad("a state size of nothing");
        for ([_]u32{ 36, 112, 132, 196, 260, 324 }) |lo| {
            if (field(c, lo + 6, lo) != s.e.info.mocs_wb) return s.bad("STATE_BASE_ADDRESS's MOCS");
        }
        s.surface = address(c, 191, 140);
        s.dynamic = address(c, 255, 204);
        s.code = address(c, 383, 332);
    }

    fn walk(s: *Stream, c: []const u32) Bad!void {
        const e = s.e;
        if (c.len != 15) return s.bad("GPGPU_WALKER's length");
        if (s.pipeline != 2) return s.bad("a walker outside the compute pipeline");
        if (s.max_threads == 0) return s.bad("no MEDIA_VFE_STATE");
        if (field(c, 10, 10) != 0 or field(c, 80, 64) != 0) return s.bad("indirect walkers");
        const d = s.desc orelse return s.bad("no interface descriptor");
        const simd: u32 = switch (field(c, 159, 158)) {
            0 => 8,
            1 => 16,
            else => return s.bad("the walker's SIMD size"),
        };
        if (field(c, 141, 136) != 0 or field(c, 149, 144) != 0) return s.bad("the walker's height and depth");
        const threads: u32 = @intCast(field(c, 133, 128) + 1);
        if (field(d, 201, 192) != threads or threads > e.info.max_group_threads) return s.bad("the group's threads");
        if (c[5] != 0 or c[8] != 0 or c[11] != 0) return s.bad("the walker's start");
        const groups = [3]u32{ c[7], c[10], c[12] };
        const right = c[13];
        if (c[14] != 0xffff_ffff) return s.bad("the bottom mask");
        const full: u32 = if (simd == 16) 0xffff else 0xff;

        // the kernel
        const start = (s.code orelse return s.bad("no instruction base")) + address(d, 47, 6);
        var n: usize = 0;
        while (true) : (n += 1) {
            if (n == MAX_CODE) return s.bad("a kernel without an end");
            const b = e.at(start + n * 16, 16) orelse return s.bad("a kernel outside memory");
            var words: [4]u32 = undefined;
            for (&words, 0..) |*x, j| x.* = std.mem.readInt(u32, b[j * 4 ..][0..4], .little);
            e.work.code[n] = eu.decode(e.gen, words) catch return s.bad("bytes that are no instruction");
            if (e.work.code[n].eot) break;
        }

        // surfaces
        const base = s.surface orelse return s.bad("no surface state base");
        const table = address(d, 143, 133);
        var surfaces: [256][]u8 = [_][]u8{&.{}} ** 256;
        const entries: usize = @intCast(field(d, 132, 128));
        for (0..entries) |i| {
            const p = e.at(base + table + i * 4, 4) orelse return s.bad("a binding table outside memory");
            const off = std.mem.readInt(u32, p[0..4], .little);
            // (an empty table has one entry of nothing)
            if (off == 0) continue;
            if (off % 64 != 0) return s.bad("a surface state's place");
            surfaces[i] = try s.surfaceOf(std.mem.bytesAsSlice(u32, e.at(base + off, 64) orelse return s.bad("a surface state outside memory")));
        }

        // constants
        const own: usize = @intCast(field(d, 191, 176));
        const cross: usize = @intCast(field(d, 231, 224));
        if (field(d, 175, 160) != 0) return s.bad("a constant offset");
        const regs = cross + own * threads;
        if (regs != 0 and (s.curbe == null or s.curbe.?.len < regs * 32)) return s.bad("fewer constants than the descriptor reads");
        const curbe: []u8 = s.curbe orelse &.{};
        const shared: usize = switch (field(d, 212, 208)) {
            0 => 0,
            else => |x| if (e.gen == .gen8) @intCast(x * 4096) else @as(usize, 512) << @intCast(x),
        };
        if (shared > 65536) return s.bad("shared memory's size");
        const barrier = field(d, 213, 213) != 0;
        var gateway = false;
        for (e.work.code[0 .. n + 1]) |*in| gateway = gateway or (in.op == .send and in.sfid == eu.Sfid.gateway);
        if (gateway and !barrier) return s.bad("a barrier the descriptor does not have");

        s.busy = true;
        s.curbe = null;
        s.desc = null;
        e.dispatches += 1;
        for (0..groups[2]) |z| for (0..groups[1]) |y| for (0..groups[0]) |x| {
            // (what the last group left there)
            @memset(e.work.slm[0..shared], 0xc3);
            for (e.work.threads[0..threads], 0..) |*t, i| {
                var payload: [128 * 32]u8 align(4) = undefined;
                const r0: *[8]u32 = @ptrCast(payload[0..32]);
                // the header: group ids; the barrier's number among other
                // things in r0.2; the rest only the hardware's
                r0.* = .{ 0xdead_0000, @intCast(x), 0x8000_0000 | (5 << 24) | 0x0000_abcd, 0xdead_0003, 0xdead_0004, 0xdead_0005, @intCast(y), @intCast(z) };
                @memcpy(payload[32..][0 .. cross * 32], curbe[0 .. cross * 32]);
                @memcpy(payload[32 + cross * 32 ..][0 .. own * 32], curbe[(cross + own * i) * 32 ..][0 .. own * 32]);
                t.start(if (i + 1 == threads) right & full else full, payload[0 .. (1 + cross + own) * 32]);
            }
            var g = emu.Group{
                .gen = e.gen,
                .code = e.work.code[0 .. n + 1],
                .surfaces = &surfaces,
                .slm = e.work.slm[0..shared],
                .threads = e.work.threads[0..threads],
                .options = e.options,
                .trap = &e.fault.trap,
                .stats = &e.stats,
            };
            e.stats.threads += threads;
            g.run() catch {
                e.fault.group = .{ @intCast(x), @intCast(y), @intCast(z) };
                const ix = e.fault.trap.ip / 16;
                if (ix <= n) e.fault.inst = e.work.code[ix];
                return s.bad("a kernel's trap");
            };
        };
    }

    fn surfaceOf(s: *Stream, w: []align(1) const u32) Bad![]u8 {
        if (field(w, 31, 29) != 4 or field(w, 27, 18) != 0x1ff) return s.bad("a surface that is no raw buffer");
        if (field(w, 13, 12) != 0 or field(w, 113, 96) != 0) return s.bad("a surface's tiling or pitch");
        if (field(w, 62, 56) != s.e.info.mocs_wb) return s.bad("a surface's MOCS");
        const size = (field(w, 70, 64) | (field(w, 93, 80) << 7) | (field(w, 127, 117) << 21)) + 1;
        if (s.e.gen == .gen8 and size > 1 << 30) return s.bad("a surface too large");
        const va = field(w, 319, 256);
        if (va % 4 != 0) return s.bad("a surface's address");
        return s.e.at(va, size) orelse s.bad("a surface outside memory");
    }
};
