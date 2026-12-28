//! An Intel GPU made of memory: the registers the driver touches, the
//! global table, engines that take execution lists, load the context image
//! as the lists of register writes it is, walk the page tables and run the
//! commands of the ring. It knows the layouts from the PRMs and i915, not
//! from the driver: nothing here uses the driver's constants.
//!
//! `wrong` counts what real hardware would not forgive: a register of a
//! sleeping GPU, an unknown command, a page with the wrong kind of memory,
//! a context that says it has state before it ever ran.

const std = @import("std");

pub const PAGES = 512;
pub const RAM_AT: u64 = 0x1_4000_0000; // (above 4 GiB: the upper half matters)
pub const SCREEN_AT: u64 = 0x7b80_0000;
pub const PICTURE_AT: u64 = 0x2_0000_0000;
pub const W = 640;
pub const H = 256;
pub const SCREEN_PITCH = 2752; // bytes: wider than the picture
pub const SCREEN_H = 264;
pub const SCREEN_PAGES = (SCREEN_PITCH * SCREEN_H + 4095) / 4096;
pub const ENTRIES = 256 * 1024; // GGMS 1: 2 MiB of them

const RCS = 0x2000;
const BCS = 0x22000;

pub const Fake = struct {
    ver: u32,
    /// Where its memories are, physically.
    ram_at: u64 = RAM_AT,
    screen_at: u64 = SCREEN_AT,
    picture_at: u64 = PICTURE_AT,
    ram: [PAGES][4096]u8 align(4096) = undefined,
    used: [PAGES]bool = @splat(false),
    screen: [SCREEN_PAGES * 1024]u32 align(4096) = @splat(0),
    picture: [(W * H * 4 + 4095) / 4096 * 1024]u32 align(4096) = @splat(0),
    ggtt: [ENTRIES]u64 = undefined,
    ggtt_dirty: bool = false,
    regs: [0x20_0000 / 4]u32 = @splat(0),
    now: u64 = 1000,
    engines: [2]Hw = .{ .{ .base = RCS }, .{ .base = BCS } },
    /// Contexts that ran, by their GGTT page.
    ran: [16]u32 = @splat(0),
    ran_n: usize = 0,
    finishing: bool = false,

    wrong: u32 = 0,
    first_wrong: [160]u8 = undefined,
    first_wrong_n: usize = 0,
    log_buf: [16384]u8 = undefined,
    log_n: usize = 0,

    // what it did
    batches: u32 = 0,
    blits: u32 = 0,
    fast_blits: u32 = 0,
    submissions: u32 = 0,
    resets: u32 = 0,
    painted: u64 = 0,
    l3_value: u32 = 0,
    ctx_regs: [32][2]u32 = undefined,
    ctx_regs_n: usize = 0,

    // what goes wrong
    asleep_for_good: bool = false,
    lazy_ack: bool = false,
    no_reset: bool = false,
    hang: bool = false,
    never_idle: bool = false,
    bad_pixel: ?u32 = null,
    stuck_entry: ?u32 = null,
    no_pages_after: ?u32 = null,
    /// Pixels a microsecond.
    gpu_rate: u64 = 4000,
    cpu_rate: u64 = 400,

    const Hw = struct {
        base: u32,
        elsp: [4]u32 = @splat(0),
        elsp_n: usize = 0,
        desc: u64 = 0,
        busy: bool = false,
        ends: u64 = 0,
        idle_at: u64 = 0,
        stuck: bool = false,
        awaiting: u32 = 0,
    };

    pub fn init(f: *Fake, ver: u32) void {
        // (in place: it is large)
        f.* = .{ .ver = ver };
        f.setUp();
    }
    /// The same with physical addresses that are the host's own (a kernel
    /// sees memory that way): the host must have put `f` below 512 GiB.
    pub fn initInPlace(f: *Fake, ver: u32) void {
        f.* = .{ .ver = ver, .ram_at = @intFromPtr(&f.ram), .screen_at = @intFromPtr(&f.screen), .picture_at = @intFromPtr(&f.picture) };
        f.setUp();
    }
    fn setUp(f: *Fake) void {
        const ver = f.ver;
        for (&f.ram) |*p| @memset(p, 0xcc);
        // The firmware's table: its picture first, one page for the rest.
        for (&f.ggtt, 0..) |*e, i| e.* = if (i < SCREEN_PAGES) (f.screen_at + i * 4096) | 1 else 0x7a00_0001 | (@as(u64, i % 7) << 12);
        f.ggtt_dirty = false;
        f.set(0x9120, 1 << 25);
        f.set(0x145998, 0x0c_0010 | (6 << 16)); // (RP0 16, RPn 14)
        if (ver == 12) f.set(0x913c, 0x3f);
        if (ver >= 9) f.set(0xd00, (1 << 3) | (3 << 1));
        // One plane on: linear, 32 bits a pixel.
        f.set(0x70180, (1 << 31) | if (ver == 8) @as(u32, 6 << 26) else 4 << 24);
        f.set(0x70188, if (ver == 8) SCREEN_PITCH else SCREEN_PITCH / 64);
        f.set(0x70190, ((SCREEN_H - 1) << 16) | (SCREEN_PITCH / 4 - 1));
        f.set(0x6001c, ((SCREEN_PITCH / 4 - 1) << 16) | (SCREEN_H - 1));
        f.set(0x7019c, 0);
    }

    pub fn get(f: *const Fake, off: u32) u32 {
        return f.regs[off / 4];
    }
    pub fn set(f: *Fake, off: u32, v: u32) void {
        f.regs[off / 4] = v;
    }
    pub fn bad(f: *Fake, comptime fmt: []const u8, args: anytype) void {
        if (f.wrong == 0) {
            const s = std.fmt.bufPrint(&f.first_wrong, fmt, args) catch f.first_wrong[0..0];
            f.first_wrong_n = s.len;
        }
        f.wrong += 1;
    }
    pub fn complaint(f: *const Fake) []const u8 {
        return f.first_wrong[0..f.first_wrong_n];
    }
    pub fn logged(f: *const Fake, text: []const u8) bool {
        return std.mem.indexOf(u8, f.log_buf[0..f.log_n], text) != null;
    }
    pub fn pagesUsed(f: *const Fake) usize {
        var n: usize = 0;
        for (f.used) |u| n += @intFromBool(u);
        return n;
    }

    // ── What the driver calls ───────────────────────────────────────────────

    pub fn nowUs(f: *Fake) u64 {
        f.now += 1;
        f.advance();
        return f.now;
    }
    pub fn relax(f: *Fake) void {
        f.now += 1;
        f.advance();
    }
    pub fn barrier(_: *Fake) void {}
    pub fn log(f: *Fake, line: []const u8) void {
        const n = @min(line.len, f.log_buf.len - f.log_n);
        @memcpy(f.log_buf[f.log_n..][0..n], line[0..n]);
        f.log_n += n;
    }
    pub fn copy(f: *Fake, dst: [*]u32, src: [*]const u32, n: usize) void {
        @memcpy(dst[0..n], src[0..n]);
        f.painted += n;
        // (a row takes a fraction of a microsecond)
        f.now += n / f.cpu_rate;
    }
    pub fn allocPage(f: *Fake) ?u64 {
        if (f.no_pages_after) |*n| {
            if (n.* == 0) return null;
            n.* -= 1;
        }
        for (&f.used, 0..) |*u, i| if (!u.*) {
            u.* = true;
            @memset(&f.ram[i], 0);
            return f.ram_at + i * 4096;
        };
        return null;
    }
    pub fn freePage(f: *Fake, pa: u64) void {
        const i = (pa -% f.ram_at) / 4096;
        if (pa % 4096 != 0 or i >= PAGES or !f.used[i]) return f.bad("freed 0x{x}, not a page given out", .{pa});
        f.used[i] = false;
        @memset(&f.ram[i], 0xcc);
    }
    pub fn page(f: *Fake, pa: u64) *align(4096) [4096]u8 {
        return f.physical(pa & ~@as(u64, 0xfff)) orelse {
            f.bad("no memory at 0x{x}", .{pa});
            return &f.ram[0];
        };
    }
    fn physical(f: *Fake, pa: u64) ?*align(4096) [4096]u8 {
        if (pa >= f.ram_at and pa < f.ram_at + PAGES * 4096) return @alignCast(&f.ram[(pa - f.ram_at) / 4096]);
        if (pa >= f.screen_at and pa < f.screen_at + SCREEN_PAGES * 4096) return @ptrCast(@alignCast(f.screen[(pa - f.screen_at) / 4 ..].ptr));
        if (pa >= f.picture_at and pa < f.picture_at + f.picture.len * 4) return @ptrCast(@alignCast(f.picture[(pa - f.picture_at) / 4 ..].ptr));
        return null;
    }
    pub fn pteRead(f: *Fake, i: u32) u64 {
        return f.ggtt[i];
    }
    pub fn pteWrite(f: *Fake, i: u32, v: u64) void {
        if (i < SCREEN_PAGES) f.bad("wrote entry {d}, the display reads it", .{i});
        if (f.stuck_entry != i) f.ggtt[i] = v;
        f.ggtt_dirty = true;
    }

    fn awake(f: *const Fake) bool {
        if (f.get(0x130044) & 1 == 0) return false;
        return f.ver == 8 or f.get(0xd84) & 1 != 0;
    }
    /// Registers that sleep with the GT: all below the display's, but for
    /// the wake requests and answers themselves.
    fn sleeps(off: u32) bool {
        return off < 0x40000 and off != 0xa188 and off != 0xa278 and off != 0xd84;
    }

    pub fn read32(f: *Fake, off: u32) u32 {
        f.now += 1; // (a read over the bus takes its time)
        f.advance();
        if (sleeps(off) and !f.awake()) {
            f.bad("read 0x{x} of a sleeping GPU", .{off});
            return 0;
        }
        for (&f.engines) |*e| if (off == e.base + 0x234) {
            const running = e.busy or f.never_idle or f.now < e.idle_at;
            // Gen8/9: bits 15:14 an element runs, 3 list 0 valid. Gen11+: bit 0 idle.
            return if (f.ver >= 11) @intFromBool(!running) else if (running) (1 << 14) | (1 << 3) else 0;
        };
        return f.get(off);
    }

    const masked = [_]u32{ 0x20c0, 0x20d4, 0x20e0, 0x20ec, 0x2580, 0x7300, 0xe18c, 0xe188, 0xe194, 0xe48c, 0xe4f0, 0xe4f4, 0xe5f4 };

    pub fn write32(f: *Fake, off: u32, v: u32) void {
        f.now += 1;
        f.advance();
        if (off == 0xa188 or off == 0xa278) {
            const ack: u32 = if (off == 0xa188) 0x130044 else 0xd84;
            if (f.asleep_for_good) return;
            const was = f.get(ack);
            const next = ((was & ~(v >> 16)) | v) & (v >> 16);
            // (an answer that only comes along with the spare bit's)
            if (f.lazy_ack and next & 1 != was & 1 and next >> 15 == 0) {
                f.set(off, next);
                return;
            }
            f.set(ack, if (f.lazy_ack) (next | f.get(off)) & 1 else next);
            if (f.lazy_ack and (v >> 16) & 1 != 0) f.set(ack, next);
            return;
        }
        if (sleeps(off) and !f.awake()) return f.bad("wrote 0x{x} of a sleeping GPU", .{off});
        for (&f.engines) |*e| {
            const r = off -% e.base;
            if (r >= 0x1000) continue;
            switch (r) {
                0x9c, 0x29c, 0x50, 0x244 => {
                    if (v >> 16 == 0) f.bad("0x{x} = 0x{x} changes nothing", .{ off, v });
                    var n = ((f.get(off) & ~(v >> 16)) | v) & (v >> 16);
                    if (r == 0x9c) n = (n & ~@as(u32, 1 << 9)) | (if (n & (1 << 8) != 0 and !e.busy) @as(u32, 1 << 9) else 0);
                    return f.set(off, n);
                },
                0xd0 => {
                    var n = ((f.get(off) & ~(v >> 16)) | v) & (v >> 16);
                    n = if (n & 1 != 0) n | 2 else n & ~@as(u32, 2);
                    return f.set(off, n & ~@as(u32, 4));
                },
                0xb0 => return f.set(off, f.get(off) & ~v),
                0x230 => {
                    if (f.ver >= 11) return f.bad("0x{x}: no such port on Gen{d}", .{ off, f.ver });
                    e.elsp[e.elsp_n] = v;
                    e.elsp_n += 1;
                    if (e.elsp_n < 4) return;
                    e.elsp_n = 0;
                    if (e.elsp[0] | e.elsp[1] != 0) f.bad("a second context", .{});
                    return f.start(e, (@as(u64, e.elsp[2]) << 32) | e.elsp[3]);
                },
                0x550 => {
                    if (f.ver < 11) return f.bad("0x{x}: no such register on Gen{d}", .{ off, f.ver });
                    if (v & 1 == 0) return;
                    for (1..8) |k| {
                        if (f.get(e.base + 0x510 + 8 * @as(u32, @intCast(k))) & 1 != 0) f.bad("a second context", .{});
                    }
                    return f.start(e, (@as(u64, f.get(e.base + 0x514)) << 32) | f.get(e.base + 0x510));
                },
                else => {},
            }
        }
        switch (off) {
            0x941c => return f.resetDomains(v),
            0x101008 => f.ggtt_dirty = false,
            else => {},
        }
        for (masked) |m| if (off == m) {
            if (v >> 16 == 0) f.bad("0x{x} = 0x{x} changes nothing", .{ off, v });
            return f.set(off, ((f.get(off) & ~(v >> 16)) | v) & (v >> 16));
        };
        f.set(off, v);
    }

    fn resetDomains(f: *Fake, v: u32) void {
        const copy_bit: u32 = if (f.ver >= 11) 1 << 2 else 1 << 3;
        if (v & ~(copy_bit | 2) != 0) f.bad("reset domains 0x{x}", .{v});
        if (f.no_reset) return f.set(0x941c, v);
        for (&f.engines) |*e| {
            if (v & (if (e.base == RCS) @as(u32, 2) else copy_bit) == 0) continue;
            f.resets += 1;
            for (0..0x1000 / 4) |i| {
                const r: u32 = @intCast(i * 4);
                if (r != 0xd0 and r != 0x9c) f.set(e.base + r, 0);
            }
            e.* = .{ .base = e.base };
        }
    }

    /// Everything the power took: registers and the global table.
    pub fn losePower(f: *Fake) void {
        for (0..0x40000 / 4) |i| f.regs[i] = 0;
        f.set(0x130044, 0);
        for (&f.engines) |*e| e.* = .{ .base = e.base };
        for (f.ggtt[SCREEN_PAGES..], 0..) |*e, i| e.* = 0x7a00_0001 | (@as(u64, (SCREEN_PAGES + i) % 7) << 12);
    }

    // ── The engines ─────────────────────────────────────────────────────────

    fn advance(f: *Fake) void {
        if (f.finishing) return; // (a command writes registers too)
        f.finishing = true;
        defer f.finishing = false;
        for (&f.engines) |*e| {
            if (e.busy and !e.stuck and !f.hang and f.now >= e.ends) f.finish(e);
        }
    }

    fn global(f: *Fake, at: u32) ?*align(4) u32 {
        const e = f.ggtt[at >> 12];
        if (e & 1 == 0) {
            f.bad("GGTT 0x{x} is not mapped", .{at});
            return null;
        }
        const p = f.physical(e & 0x7f_ffff_f000) orelse {
            f.bad("GGTT 0x{x} leads to 0x{x}", .{ at, e });
            return null;
        };
        return @ptrCast(@alignCast(&p[at & 0xffc]));
    }

    fn start(f: *Fake, e: *Hw, d: u64) void {
        f.submissions += 1;
        const mode_bit: u32 = if (f.ver >= 11) 1 << 3 else 1 << 15;
        if (f.get(e.base + 0x29c) & mode_bit == 0) f.bad("execution lists are not on: 0x{x}", .{f.get(e.base + 0x29c)});
        if (f.get(e.base + 0x9c) & (1 << 8) != 0) f.bad("the ring is stopped", .{});
        if (e.busy) f.bad("submitted to a busy engine", .{});
        if (f.ggtt_dirty) f.bad("the global table changed and was not flushed", .{});
        if (d & 1 == 0) return f.bad("descriptor 0x{x} is not valid", .{d});
        // bits 4:3 = 3: 64-bit legacy; 8: privileged; 5 (Gen8): coherent
        const low: u32 = @truncate(d);
        if ((low >> 3) & 3 != 3 or (low >> 8) & 1 != 1) f.bad("descriptor 0x{x}", .{d});
        if (f.ver == 8 and (low >> 5) & 1 == 0) f.bad("descriptor 0x{x}: not coherent", .{d});
        if (f.ver >= 11) {
            if (d >> 61 != (if (e.base == RCS) @as(u64, 0) else 3)) f.bad("descriptor 0x{x}: engine class", .{d});
            if ((d >> 48) & 0x3f != 0) f.bad("descriptor 0x{x}: engine instance", .{d});
            if ((d >> 37) & 0x7ff == 0) f.bad("descriptor 0x{x}: no context id", .{d});
        } else if ((d >> 32) & 0x1f_ffff == 0) f.bad("descriptor 0x{x}: no context id", .{d});
        e.desc = d;
        f.load(e);
        e.busy = true;
        e.ends = f.now + 5 + f.cost(e);
    }

    /// Context restore: the image is a list of register writes.
    fn load(f: *Fake, e: *Hw) void {
        const at = (@as(u32, @truncate(e.desc)) & 0xffff_f000) + 4096;
        var i: u32 = 0;
        var seen: u32 = 0;
        while (i < 1024) {
            const w = (f.global(at + i * 4) orelse return).*;
            if (w == 0) {
                i += 1;
                continue;
            }
            if (w >> 23 == 0x0a) break;
            if (w >> 23 != 0x22) return f.bad("context word {d}: 0x{x}", .{ i, w });
            if (f.ver >= 11 and (w >> 19) & 1 == 0) f.bad("context word {d}: addresses of its own engine only", .{i});
            const n = ((w & 0xff) + 1) / 2;
            for (0..n) |k| {
                const r = (f.global(at + (i + 1 + 2 * @as(u32, @intCast(k))) * 4) orelse return).*;
                const v = (f.global(at + (i + 2 + 2 * @as(u32, @intCast(k))) * 4) orelse return).*;
                if (r < e.base or r >= e.base + 0x1000) f.bad("context register 0x{x}", .{r});
                switch (r - e.base) {
                    0x244 => {
                        const lrca = @as(u32, @truncate(e.desc)) >> 12;
                        const before = std.mem.indexOfScalar(u32, f.ran[0..f.ran_n], lrca) != null;
                        if ((v >> 16) & 1 == 0) f.bad("CONTEXT_CONTROL 0x{x}", .{v});
                        if (before == (v & 1 != 0)) f.bad("CONTEXT_CONTROL 0x{x}, but it {s}", .{ v, if (before) "ran before" else "never ran" });
                        seen |= 1;
                    },
                    0x34 => seen |= 2,
                    0x30 => seen |= 4,
                    0x38 => seen |= 8,
                    0x3c => seen |= 16,
                    0x270 => seen |= 32,
                    0x274 => seen |= 64,
                    else => {},
                }
                f.set(r, v);
            }
            i += 1 + 2 * n;
        }
        if (seen != 127) f.bad("the context lacks registers: 0x{x}", .{seen});
        if (f.get(e.base + 0x3c) & 1 == 0) f.bad("the context's ring is off", .{});
        if ((f.get(e.base + 0x3c) & 0x1f_f000) + 4096 != 16384) f.bad("the ring's size", .{});
        const root = (@as(u64, f.get(e.base + 0x274)) << 32) | f.get(e.base + 0x270);
        if (f.physical(root) == null) f.bad("page tables at 0x{x}", .{root});
    }

    /// A guess at how long the work takes: the pixels it copies.
    fn cost(f: *Fake, e: *Hw) u64 {
        var t: u64 = 0;
        var h = f.get(e.base + 0x34);
        const tail = f.get(e.base + 0x30);
        while (h != tail) : (h = (h + 4) % 16384) {
            const w = f.ringWord(e, h);
            if (w >> 22 == (2 << 7) | 0x42 or w >> 22 == (2 << 7) | 0x53) {
                const a = f.ringWord(e, (h + 8) % 16384);
                const b = f.ringWord(e, (h + 12) % 16384);
                t += @as(u64, (b >> 16) -| (a >> 16)) * ((b & 0xffff) -| (a & 0xffff)) / f.gpu_rate;
            }
        }
        return t;
    }
    fn ringWord(f: *Fake, e: *Hw, at: u32) u32 {
        return (f.global((f.get(e.base + 0x38) & 0xffff_f000) + at) orelse return 0).*;
    }

    const State = struct {
        flushed: bool = true, // what was written is in memory
        stalled: bool = true,
        fresh: bool = false, // the page tables' cache is empty
        arbitration: bool = true,
        in_batch: bool = false,
    };

    fn finish(f: *Fake, e: *Hw) void {
        var h = f.get(e.base + 0x34);
        const tail = f.get(e.base + 0x30);
        if (tail % 8 != 0) f.bad("the ring's tail 0x{x}", .{tail});
        var st: State = .{};
        while (h != tail) {
            var buf: [64]u32 = undefined;
            const n = length(f.ringWord(e, h));
            if (n == 0 or n > buf.len) {
                f.bad("command 0x{x}", .{f.ringWord(e, h)});
                e.stuck = true;
                return;
            }
            for (buf[0..n], 0..) |*w, k| w.* = f.ringWord(e, (h + @as(u32, @intCast(k)) * 4) % 16384);
            if (h + n * 4 > 16384) f.bad("a command over the ring's end", .{});
            f.command(e, &st, buf[0..n]);
            if (e.stuck) {
                f.set(e.base + 0x34, h);
                f.set(e.base + 0x68, buf[0]);
                return;
            }
            h = (h + n * 4) % 16384;
        }
        f.set(e.base + 0x34, h);
        f.save(e, h);
        e.busy = false;
        e.idle_at = f.now + 3; // (saving takes a moment)
    }

    fn save(f: *Fake, e: *Hw, head: u32) void {
        const at = @as(u32, @truncate(e.desc)) & 0xffff_f000;
        for (0..0x34) |i| {
            const w = f.global(at + 4096 + @as(u32, @intCast(i)) * 4) orelse return;
            if (w.* == e.base + 0x34) (f.global(at + 4096 + @as(u32, @intCast(i)) * 4 + 4) orelse return).* = head;
        }
        // The engine writes the whole of its state: Broadwell 20 pages,
        // Skylake 22, later 14, a copy engine's 2.
        const n: u32 = if (e.base == BCS) 2 else switch (f.ver) {
            8 => 20,
            9 => 22,
            else => 14,
        };
        (f.global(at + n * 4096 - 4) orelse return).* = 0x5afe_5afe;
        const lrca = at >> 12;
        if (std.mem.indexOfScalar(u32, f.ran[0..f.ran_n], lrca) == null) {
            f.ran[f.ran_n] = lrca;
            f.ran_n += 1;
        }
    }
    /// A context page used for another context.
    pub fn forget(f: *Fake) void {
        f.ran_n = 0;
    }

    fn length(w: u32) u32 {
        return switch (w >> 29) {
            0 => if ((w >> 23) & 0x3f < 0x10) 1 else (w & 0xff) + 2,
            2, 3 => (w & 0xff) + 2,
            else => 0,
        };
    }

    fn command(f: *Fake, e: *Hw, st: *State, c: []const u32) void {
        const render = e.base == RCS;
        switch (c[0] >> 29) {
            0 => switch ((c[0] >> 23) & 0x3f) {
                0x00, 0x02 => {},
                0x05 => {
                    if (c[0] & 0xffff != 0 and f.ver < 12) f.bad("MI_ARB_CHECK 0x{x} on Gen{d}", .{ c[0], f.ver });
                },
                0x08 => st.arbitration = c[0] & 1 != 0,
                0x1c => {
                    // register poll, equal
                    if ((c[0] >> 16) & 1 == 0) {
                        e.stuck = true; // (a batch that waits for ever)
                        return;
                    }
                    if ((c[0] >> 12) & 7 != 4 or c.len != 5) f.bad("semaphore 0x{x}", .{c[0]});
                    if (f.get(c[2]) != c[1]) f.bad("waits for 0x{x} for ever", .{c[2]});
                },
                0x20 => {
                    if (c.len != 4) return f.bad("MI_STORE_DATA_IMM 0x{x}", .{c[0]});
                    f.store(e, (@as(u64, c[2]) << 32) | c[1], c[3]);
                    st.flushed = false;
                },
                0x22 => {
                    if (c.len % 2 != 1) return f.bad("MI_LOAD_REGISTER_IMM 0x{x}", .{c[0]});
                    var i: usize = 1;
                    while (i < c.len) : (i += 2) {
                        if (c[i] == 0x4208 or c[i] == 0x4248) {
                            if (f.ver < 12 or (c[i] == 0x4208) != render) f.bad("aux invalidate 0x{x}", .{c[i]});
                            continue; // (done at once: reads as 0)
                        }
                        if (c[i] == 0x7034 or c[i] == 0xb134) {
                            if (!st.flushed or !st.stalled) f.bad("L3 divided with work in flight", .{});
                            f.l3_value = c[i + 1];
                        }
                        if (!st.in_batch and f.ctx_regs_n < f.ctx_regs.len) {
                            f.ctx_regs[f.ctx_regs_n] = .{ c[i], c[i + 1] };
                            f.ctx_regs_n += 1;
                        }
                        f.write32(c[i], c[i + 1]);
                    }
                },
                0x26 => {
                    if (render) f.bad("MI_FLUSH_DW on the render engine", .{});
                    if (c.len != 4) f.bad("MI_FLUSH_DW 0x{x}", .{c[0]});
                    st.flushed = true;
                    if ((c[0] >> 18) & 1 != 0) {
                        if ((c[0] >> 14) & 3 == 0) f.bad("a TLB invalidate without a write", .{});
                        st.fresh = true;
                    }
                    if ((c[0] >> 14) & 3 == 1) f.post(e, (c[0] >> 21) & 1 != 0, (c[1] >> 2) & 1 != 0, c[1] & ~@as(u32, 7), c[3]);
                },
                0x31 => {
                    if (c.len != 3) f.bad("MI_BATCH_BUFFER_START 0x{x}", .{c[0]});
                    if ((c[0] >> 8) & 1 == 0) f.bad("a batch in the global table", .{});
                    if (!st.fresh) f.bad("a batch with an old TLB", .{});
                    st.in_batch = true;
                    f.batch(e, st, (@as(u64, c[2]) << 32) | c[1]);
                    st.in_batch = false;
                    st.flushed = false;
                },
                else => f.bad("MI command 0x{x}", .{c[0]}),
            },
            2 => {
                if (render) return f.bad("a blit on the render engine", .{});
                if (!st.fresh) f.bad("a blit with an old TLB", .{});
                f.blit(e, c);
                st.flushed = false;
            },
            else => {
                if (c[0] >> 16 != 0x7a00 or c.len != 6) return f.bad("command 0x{x}", .{c[0]});
                if (!render) f.bad("PIPE_CONTROL on the copy engine", .{});
                const b = c[1];
                st.stalled = (b >> 20) & 1 != 0;
                if ((b >> 5) & 1 != 0 and st.stalled) st.flushed = true;
                if ((b >> 18) & 1 != 0 and st.stalled) st.fresh = true;
                if ((b >> 28) & 1 != 0 and f.ver < 11) f.bad("a tile cache on Gen{d}", .{f.ver});
                if (c[0] & (1 << 9) != 0 and f.ver < 12) f.bad("an HDC pipeline flush on Gen{d}", .{f.ver});
                if ((b >> 14) & 3 == 1) {
                    if (!st.flushed) f.bad("a fence before the flush", .{});
                    if (!st.stalled) f.bad("a fence without a stall", .{});
                    f.post(e, (b >> 21) & 1 != 0, (b >> 24) & 1 != 0, c[2], c[4]);
                }
            },
        }
    }

    /// The write after a flush: a word of the context's status page, or an
    /// address of the global table.
    fn post(f: *Fake, e: *Hw, index: bool, use_global: bool, at: u32, v: u32) void {
        if (index) {
            // (words up to 0x2f of a status page are the hardware's)
            if (at >= 4096 or at < 0x30 * 4) f.bad("status page offset 0x{x}", .{at});
            const p = f.global((@as(u32, @truncate(e.desc)) & 0xffff_f000) + at) orelse return;
            p.* = v;
            return;
        }
        if (!use_global) return f.bad("a fence in the private tables", .{});
        if (at & 0xffff_f000 != f.get(e.base + 0x80) & 0xffff_f000) f.bad("a fence at 0x{x}, outside the status page", .{at});
        (f.global(at) orelse return).* = v;
    }

    fn batch(f: *Fake, e: *Hw, st: *State, va0: u64) void {
        var va = va0;
        f.batches += 1;
        for (0..4096) |_| {
            var c: [16]u32 = undefined;
            c[0] = f.load32(e, va) orelse return;
            if (c[0] >> 23 == 0x0a) return;
            const n = length(c[0]);
            if (n == 0 or n > c.len) {
                f.bad("batch command 0x{x}", .{c[0]});
                e.stuck = true;
                return;
            }
            for (1..n) |k| c[k] = f.load32(e, va + k * 4) orelse return;
            f.command(e, st, c[0..n]);
            if (e.stuck) return;
            va += n * 4;
        }
        f.bad("a batch without an end", .{});
    }

    /// 48-bit tables, four levels; a missing page is a fault.
    fn walk(f: *Fake, e: *Hw, va: u64, write: bool) ?*align(4) u32 {
        var table = (@as(u64, f.get(e.base + 0x274)) << 32) | f.get(e.base + 0x270);
        for ([_]u6{ 39, 30, 21, 12 }) |shift| {
            const t: *[512]u64 = @ptrCast(f.physical(table & 0x7f_ffff_f000) orelse {
                f.bad("page table at 0x{x}", .{table});
                e.stuck = true;
                return null;
            });
            const x = t[@intCast((va >> shift) & 511)];
            if (x & 1 == 0 or (write and x & 2 == 0)) {
                const reg: u32 = if (f.ver >= 12) 0xcec4 else 0x4094;
                f.set(reg, 1);
                f.set(if (f.ver >= 12) 0xceb8 else 0x4b10, @truncate(va >> 12));
                e.stuck = true;
                return null;
            }
            if (shift == 12) f.kind(x);
            table = x;
        }
        const p = f.physical(table & 0x7f_ffff_f000) orelse {
            f.bad("0x{x} leads to 0x{x}", .{ va, table });
            return null;
        };
        return @ptrCast(@alignCast(&p[va & 0xffc]));
    }
    /// The display reads memory, not the cache: its pages have to be
    /// uncached, everything else write back.
    fn kind(f: *Fake, x: u64) void {
        const i: u5 = @intCast(((x >> 3) & 1) | (((x >> 4) & 1) << 1) | (((x >> 7) & 1) << 2));
        const v = switch (f.ver) {
            8, 9 => f.get(0x40e0 + @as(u32, i / 4) * 4) >> ((i % 4) * 8),
            11 => f.get(0x40e0 + @as(u32, i) * 4),
            else => f.get(0x4800 + @as(u32, i) * 4),
        } & 3;
        const pa = x & 0x7f_ffff_f000;
        const on_screen = pa >= f.screen_at and pa < f.screen_at + SCREEN_PAGES * 4096;
        if (v != (if (on_screen) @as(u32, 0) else 3)) f.bad("0x{x} is mapped as memory type {d}", .{ pa, v });
    }
    fn load32(f: *Fake, e: *Hw, va: u64) ?u32 {
        return (f.walk(e, va, false) orelse return null).*;
    }
    fn store(f: *Fake, e: *Hw, va: u64, v: u32) void {
        (f.walk(e, va, true) orelse return).* = v;
    }

    /// XY_SRC_COPY_BLT (opcode 53h) and XY_FAST_COPY_BLT (42h).
    fn blit(f: *Fake, e: *Hw, c: []const u32) void {
        const op = (c[0] >> 22) & 0x7f;
        if (c.len != 10) return f.bad("blit 0x{x}: {d} words", .{ c[0], c.len });
        if (op == 0x53) {
            if ((c[0] >> 20) & 3 != 3) f.bad("blit 0x{x} leaves channels out", .{c[0]});
            if ((c[0] >> 15) & 1 != 0 or (c[0] >> 11) & 1 != 0) f.bad("blit 0x{x}: tiled", .{c[0]});
            if ((c[1] >> 16) & 0xff != 0xcc) f.bad("raster operation 0x{x}", .{c[1]});
            if ((c[1] >> 24) & 3 != 3 or (c[1] >> 30) & 1 != 0) f.bad("blit colours 0x{x}", .{c[1]});
        } else if (op == 0x42) {
            if (f.ver < 9) f.bad("a fast copy on Gen{d}", .{f.ver});
            if ((c[0] >> 20) & 3 != 0 or (c[0] >> 13) & 3 != 0) f.bad("blit 0x{x}: tiled", .{c[0]});
            if ((c[1] >> 24) & 7 != 3) f.bad("blit colours 0x{x}", .{c[1]});
            if ((c[2] & 0xffff) % 4 != 0 or (c[6] & 0xffff) % 4 != 0) f.bad("a fast copy off its 16 bytes", .{});
            f.fast_blits += 1;
            const rows = (c[3] >> 16) - (c[2] >> 16);
            if (f.ver == 11 and rows % 4 == 3 and rows <= 8) f.bad("Wa_1209644611: {d} rows", .{rows});
        } else return f.bad("blit 0x{x}", .{c[0]});
        f.blits += 1;
        const dp: u64 = c[1] & 0xffff;
        const sp: u64 = c[7] & 0xffff;
        if (dp > 0x7fff or sp > 0x7fff) f.bad("a pitch below 0", .{});
        const dst = (@as(u64, c[5]) << 32) | c[4];
        const src = (@as(u64, c[9]) << 32) | c[8];
        const x0 = c[2] & 0xffff;
        const y0 = c[2] >> 16;
        const x1 = c[3] & 0xffff;
        const y1 = c[3] >> 16;
        const sx = c[6] & 0xffff;
        const sy = c[6] >> 16;
        for (y0..y1) |y| for (x0..x1) |x| {
            var v = f.load32(e, src + (sy + y - y0) * sp + (sx + x - x0) * 4) orelse return;
            if (f.bad_pixel) |n| {
                if (n == 0) {
                    v ^= 0x10;
                    f.bad_pixel = null;
                } else f.bad_pixel = n - 1;
            }
            f.store(e, dst + y * dp + x * 4, v);
            if (e.stuck) return;
        };
    }
};
