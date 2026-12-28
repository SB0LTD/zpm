//! An Intel integrated GPU, Gen8 to Gen12: found, woken, its render and
//! copy engines run from execution lists without any firmware, and left
//! again as it was found.
//!
//! What it never touches: the display the firmware set up. The GPU's own
//! structures (rings, contexts, status pages) need addresses in the global
//! table (GGTT) the display also uses; `up` takes a window of entries that
//! nothing shown is near, keeps what was in them, checks its own by reading
//! back, and `close` puts the old ones in again. Everything else, a
//! program's memory and the copies' source and target, is mapped in
//! 48-bit page tables private to a context.
//!
//! One context runs on an engine at a time, and the next starts when the
//! engine says it has nothing to run. That is slower than keeping its queue
//! full, but no context is ever interrupted, which is what most of the
//! hardware's context switch faults and their workarounds are about.
//!
//! Every wait has a limit. A request that takes too long, or an address
//! fault, ends with the engine reset and that engine `lost` for good.
//!
//! Sources: the PRMs ("Command Stream Programming", "Memory Views",
//! "Command Reference") of Broadwell, Skylake, Ice Lake and Tiger Lake, and
//! i915's gt/ (Linux v6.12, MIT) for orders and times.
//!
//! `Io` (all with one caller at a time):
//!   read32(off: u32) u32, write32(off: u32, v: u32)   the register BAR
//!   pteRead(i: u32) u64, pteWrite(i: u32, v: u64)     the GGTT, 64 bits at once
//!   nowUs() u64, relax() void, barrier() void
//!   allocPage() ?u64, freePage(pa: u64) void          zeroed 4 KiB pages
//!   page(pa: u64) *align(4096) [4096]u8               the processor's view
//!   copy(dst: [*]u32, src: [*]const u32, n: usize) void   to the framebuffer
//!   log(line: []const u8) void

const std = @import("std");
const cmd = @import("cmd.sig");
const device = @import("device.sig");
const ids = @import("ids.sig");
const lrc = @import("lrc.sig");
const regs = @import("regs.sig");
const scanout = @import("scanout.sig");
const workarounds = @import("workarounds.sig");

pub const Engine = lrc.Engine;
pub const Error = device.Error;

/// Render contexts for programs, and one for the desktop's copies.
pub const MAX_CONTEXTS = 5;
pub const COPY_CONTEXT = 0;
pub const RING_PAGES = 4;
const RING_WORDS = RING_PAGES * 1024;
/// Requests of one context not finished yet.
pub const MAX_QUEUED = 32;
/// Words of the longest request: 32 of them and one lost end fit a ring.
const REQUEST_WORDS = 120;
/// Copies in one request.
pub const MAX_RECTS = 6;

/// GGTT entries used: a guard, two status pages, the contexts, a guard.
const SLOT_ENTRIES = lrc.MAX_PAGES + 2 + RING_PAGES;
pub const WINDOW = 1 + 2 + MAX_CONTEXTS * SLOT_ENTRIES + 1;

const PRESENT: u64 = 1;
const WRITABLE: u64 = 1 << 1;
const PTE_PWT: u64 = 1 << 3;
const PTE_PCD: u64 = 1 << 4;
const PTE_PAT: u64 = 1 << 7;
const ADDRESS: u64 = 0x7f_ffff_f000; // (39 bits of physical address)

pub const Memory = enum { cached, uncached };

/// A page table entry: PAT entry 3 is uncached; entry 4 (before Gen12) and
/// 0 (Gen12) write back through the shared cache (`programPat`).
pub fn pte(ver: u8, pa: u64, kind: Memory, writable: bool) u64 {
    var e = (pa & ADDRESS) | PRESENT;
    if (writable) e |= WRITABLE;
    switch (kind) {
        .uncached => e |= PTE_PWT | PTE_PCD,
        .cached => if (ver < 12) {
            e |= PTE_PAT;
        },
    }
    return e;
}

pub const Fault = struct {
    why: enum { none, timeout, address, stuck } = .none,
    engine: Engine = .render,
    eir: u32 = 0,
    ipeir: u32 = 0,
    ipehr: u32 = 0,
    instdone: u32 = 0,
    acthd: u32 = 0,
    head: u32 = 0,
    tail: u32 = 0,
    status: u32 = 0,
    fault: u32 = 0,
    fault_page: u32 = 0,
    reset_ok: bool = false,
};

pub const Context = struct {
    used: bool = false,
    engine: Engine = .render,
    /// Physical pages.
    image: [lrc.MAX_PAGES]u64 = @splat(0),
    ring: [RING_PAGES]u64 = @splat(0),
    root: u64 = 0,
    /// Next free word of the ring, and where the hardware was told to.
    tail: u32 = 0,
    told: u32 = 0,
    /// Requests written, and handed to the engine.
    seq: u32 = 0,
    submitted: u32 = 0,
    first: bool = true,
    loaded: bool = false,
    /// Next address `reserve` gives.
    next_va: u64 = 0,
    table_pages: u32 = 0,
};

const EngineState = struct {
    /// The context it runs, and since when it made no progress.
    running: ?u8 = null,
    seen: u32 = 0,
    since: u64 = 0,
    /// Finished work, but the engine still says it is busy.
    settling: u64 = 0,
    last: u8 = 0,
    lost: bool = false,
    /// Its reset failed: it may still read and write what it was given, so
    /// none of that is given back.
    stuck: bool = false,
    ran: bool = false,
    limit_us: u64 = 10_000_000,
};

pub fn Gpu(comptime Io: type) type {
    return struct {
        const Self = @This();

        io: *Io,
        platform: ids.Platform = undefined,
        topology: ids.Topology = .{},
        info: device.Info = .{},
        shown: scanout.Scanout = .{},
        /// GGTT entries there are, and the window's first.
        ggtt_entries: u32 = 0,
        window: u32 = 0,
        saved: [WINDOW]u64 = @splat(0),
        mapped: bool = false,
        running: bool = false,
        guard_page: u64 = 0,
        status_page: [2]u64 = @splat(0),
        engines: [2]EngineState = @splat(.{}),
        contexts: [MAX_CONTEXTS]Context = @splat(.{}),
        fault: Fault = .{},
        /// Requests the GPU finished, and the times it was woken.
        done_count: u64 = 0,
        awake: bool = false,
        used_at: u64 = 0,
        /// Hardware steps (50 MHz on Gen8, 16.67 MHz after): most, least.
        fastest: u32 = 0,
        slowest: u32 = 0,
        fast: bool = false,
        rp_control: u32 = 0,
        rp_request: u32 = 0,

        fn rd(s: *Self, off: u32) u32 {
            return s.io.read32(off);
        }
        fn wr(s: *Self, off: u32, v: u32) void {
            s.io.write32(off, v);
        }
        pub fn say(s: *Self, comptime fmt: []const u8, args: anytype) void {
            var b: [240]u8 = undefined;
            s.io.log(std.fmt.bufPrint(&b, "[intel-gpu] " ++ fmt ++ "\n", args) catch return);
        }
        /// Until `(read & mask) == want`, at most `us`.
        fn waitFor(s: *Self, off: u32, mask: u32, want: u32, us: u64) bool {
            const end = s.io.nowUs() + us;
            while (true) {
                if (s.rd(off) & mask == want) return true;
                if (s.io.nowUs() >= end) return s.rd(off) & mask == want;
                s.io.relax();
            }
        }
        fn pause(s: *Self, us: u64) void {
            const end = s.io.nowUs() + us;
            while (s.io.nowUs() < end) s.io.relax();
        }

        // ── Awake ───────────────────────────────────────────────────────────

        fn domains(s: *const Self) []const regs.Forcewake {
            const both = [_]regs.Forcewake{ regs.FORCEWAKE_GT, regs.FORCEWAKE_RENDER };
            const S = struct {
                const list = both;
            };
            return if (s.platform.ver() == 8) S.list[0..1] else &S.list;
        }

        /// The answer to a wake request can get lost when the GPU wakes by
        /// itself at that moment; a second request bit brings it
        /// (WaRsForcewakeAddDelayForAck).
        fn acknowledged(s: *Self, d: regs.Forcewake, want: u32) bool {
            if (s.waitFor(d.ack, regs.FORCEWAKE_KERNEL, want, 2_000)) return true;
            var pass: u64 = 1;
            while (pass <= 10) : (pass += 1) {
                _ = s.waitFor(d.ack, regs.FORCEWAKE_FALLBACK, 0, 500);
                s.wr(d.set, regs.maskedOn(regs.FORCEWAKE_FALLBACK));
                s.pause(10 * pass);
                _ = s.waitFor(d.ack, regs.FORCEWAKE_FALLBACK, regs.FORCEWAKE_FALLBACK, 500);
                const ok = s.rd(d.ack) & regs.FORCEWAKE_KERNEL == want;
                s.wr(d.set, regs.maskedOff(regs.FORCEWAKE_FALLBACK));
                if (ok) return true;
            }
            return false;
        }

        pub fn wake(s: *Self) bool {
            s.used_at = s.io.nowUs();
            if (s.awake) return true;
            for (s.domains()) |d| {
                if (!s.acknowledged(d, 0)) return false;
                s.wr(d.set, regs.maskedOn(regs.FORCEWAKE_KERNEL));
            }
            for (s.domains()) |d| {
                if (!s.acknowledged(d, regs.FORCEWAKE_KERNEL)) return false;
            }
            // (Gen8: the threads come up a little later)
            if (s.platform.ver() == 8 and !s.waitFor(regs.GT_THREAD_STATUS, 7, 0, 5_000)) return false;
            s.awake = true;
            return true;
        }

        pub fn sleep(s: *Self) void {
            if (!s.awake) return;
            for (s.domains()) |d| s.wr(d.set, regs.maskedOff(regs.FORCEWAKE_KERNEL));
            _ = s.rd(regs.FORCEWAKE_GT.ack);
            s.awake = false;
        }

        // ── Found ───────────────────────────────────────────────────────────

        /// Reads what the GPU is. Changes nothing but its sleep.
        /// `ggc` is the graphics function's configuration word 0x50.
        pub fn probe(s: *Self, p: ids.Platform, pci_id: u16, stepping: u8, ggc: u16) bool {
            s.platform = p;
            const size: u5 = @intCast((ggc >> 6) & 3);
            // 2, 4 or 8 MiB of entries, 8 bytes each
            s.ggtt_entries = if (size == 0) 0 else ((@as(u32, 1) << size) << 20) / 8;
            for (s.domains()) |d| s.wr(d.set, regs.maskedOff(0xffff));
            if (!s.wake()) {
                s.say("does not wake: GT ack=0x{x} render ack=0x{x}", .{ s.rd(regs.FORCEWAKE_GT.ack), if (p.ver() == 8) 0 else s.rd(regs.FORCEWAKE_RENDER.ack) });
                return false;
            }
            s.topology = ids.topology(p, s, rd);
            s.info = ids.info(p, pci_id, stepping, s.topology, ids.timestampHz(p, s, rd));
            s.shown = s.planes();
            const cap = s.rd(regs.RP_STATE_CAP);
            const unit: u32 = if (p.ver() == 8) 1 else 3; // (the register counts 50 MHz)
            s.fastest = (cap & 0xff) * unit;
            s.slowest = ((cap >> 16) & 0xff) * unit;
            return s.topology.eus != 0 and s.ggtt_entries != 0;
        }

        /// The planes as they are now.
        pub fn planes(s: *Self) scanout.Scanout {
            return scanout.read(s.platform.ver(), s, rd);
        }

        /// MHz of a hardware step.
        pub fn mhz(s: *const Self, step: u32) u32 {
            return if (s.platform.ver() == 8) step * 50 else step * 50 / 3;
        }
        /// The clock now (0 while it sleeps).
        pub fn clockMhz(s: *Self) u32 {
            return s.mhz(switch (s.platform.ver()) {
                8 => (s.rd(regs.RPSTAT) >> 7) & 0x7f,
                9, 11 => s.rd(regs.RPSTAT) >> 23,
                else => (s.rd(regs.RPSTAT_GEN12) >> 11) & 0x1ff,
            });
        }

        // ── The global table ────────────────────────────────────────────────

        /// Entries the GPU's own structures go in: from the top, away from
        /// everything a plane shows and from the firmware's framebuffer.
        fn findWindow(s: *Self, fb_first: u32, fb_pages: u32) ?u32 {
            // (the very top is where firmware for the GPU would be put)
            var end = s.ggtt_entries -| 64;
            var tried: u32 = 0;
            while (end >= WINDOW + 64 and tried < 4096) : (end -= WINDOW) {
                tried += 1;
                const first = end - WINDOW;
                if (s.shown.touches(first, WINDOW)) continue;
                if (first < fb_first + fb_pages + 32 and end + 32 > fb_first) continue;
                s.say("GGTT floor=0x{x}, checked {d} windows, sample PTEs 0x{x} 0x{x}", .{ @as(u64, first) << 12, tried, s.io.pteRead(first), s.io.pteRead(end - 1) });
                return first;
            }
            return null;
        }

        /// GGTT address of the window's page `i`.
        fn windowAt(s: *const Self, i: u32) u32 {
            return (s.window + i) << 12;
        }
        fn statusAt(s: *const Self, e: Engine) u32 {
            return s.windowAt(1 + @as(u32, @intFromEnum(e)));
        }
        fn slotAt(c: usize) u32 {
            return 3 + @as(u32, @intCast(c)) * SLOT_ENTRIES;
        }

        fn putGlobal(s: *Self, i: u32, pa: u64) void {
            // (cached by definition; only the address and bit 0 are used)
            s.io.pteWrite(s.window + i, (pa & ADDRESS) | PRESENT);
        }
        fn flushGlobal(s: *Self) void {
            s.io.barrier();
            s.wr(regs.GFX_FLSH_CNTL, 1);
            _ = s.rd(regs.GFX_FLSH_CNTL);
        }

        fn mapWindow(s: *Self) bool {
            for (0..WINDOW) |i| s.putGlobal(@intCast(i), s.guard_page);
            s.putGlobal(1, s.status_page[0]);
            s.putGlobal(2, s.status_page[1]);
            for (&s.contexts, 0..) |*c, i| {
                if (c.used) s.mapContext(c, i);
            }
            s.flushGlobal();
            // What was written must be what is there.
            for (0..WINDOW) |i| {
                const got = s.io.pteRead(s.window + @as(u32, @intCast(i)));
                const want = s.expected(@intCast(i));
                if (got & (ADDRESS | PRESENT) != (want & ADDRESS) | PRESENT) {
                    s.say("compute check: GGTT mapping readback failed: entry {d} wrote 0x{x} read 0x{x}", .{ s.window + i, want | PRESENT, got });
                    return false;
                }
            }
            return true;
        }
        fn mapContext(s: *Self, c: *const Context, i: usize) void {
            const at = slotAt(i);
            const n = lrc.pages(s.platform.ver(), c.engine);
            for (c.image[0..n], 0..) |pa, k| s.putGlobal(at + @as(u32, @intCast(k)), pa);
            for (c.ring, 0..) |pa, k| s.putGlobal(at + lrc.MAX_PAGES + 2 + @as(u32, @intCast(k)), pa);
        }
        fn expected(s: *const Self, i: u32) u64 {
            if (i == 1 or i == 2) return s.status_page[i - 1];
            if (i < 3 or i >= WINDOW - 1) return s.guard_page;
            const c = &s.contexts[(i - 3) / SLOT_ENTRIES];
            const k = (i - 3) % SLOT_ENTRIES;
            if (!c.used) return s.guard_page;
            if (k >= lrc.MAX_PAGES + 2) return c.ring[k - lrc.MAX_PAGES - 2];
            return if (k < lrc.pages(s.platform.ver(), c.engine)) c.image[k] else s.guard_page;
        }

        // ── Up and down ─────────────────────────────────────────────────────

        /// Engines ready to run. `fb_first`, `fb_pages`: the GGTT pages of
        /// the firmware's framebuffer.
        pub fn up(s: *Self, fb_first: u32, fb_pages: u32) bool {
            if (!s.wake()) return false;
            s.guard_page = s.io.allocPage() orelse return s.noPages();
            for (&s.status_page) |*p| p.* = s.io.allocPage() orelse return s.noPages();
            s.window = s.findWindow(fb_first, fb_pages) orelse {
                s.say("no GGTT entries away from the picture ({d} planes on)", .{s.shown.n});
                s.freeOwn();
                return false;
            };
            for (&s.saved, 0..) |*e, i| e.* = s.io.pteRead(s.window + @as(u32, @intCast(i)));
            s.mapped = true;
            s.say("GGTT scratch 0x{x}, saved PTE 0x{x}, scanout below 0x{x}", .{ s.windowAt(0), s.saved[0], s.scanoutEnd() });
            if (!s.mapWindow() or !s.start()) {
                s.close();
                return false;
            }
            return true;
        }
        fn noPages(s: *Self) bool {
            s.say("compute check: no DMA pages", .{});
            s.freeOwn();
            return false;
        }
        fn scanoutEnd(s: *const Self) u32 {
            var end: u32 = 0;
            for (s.shown.list()) |p| {
                if (p.base < s.windowAt(0)) end = @max(end, p.base + p.bytes);
            }
            return end;
        }
        fn freeOwn(s: *Self) void {
            for (&s.status_page) |*p| {
                if (p.* != 0) s.io.freePage(p.*);
                p.* = 0;
            }
            if (s.guard_page != 0) s.io.freePage(s.guard_page);
            s.guard_page = 0;
        }

        /// Everything the engines need, from any state: also after a sleep
        /// that took their power.
        fn start(s: *Self) bool {
            s.rp_control = s.rd(regs.RP_CONTROL);
            s.rp_request = s.rd(regs.RPNSWREQ);
            for ([_]Engine{ .render, .copy }) |e| {
                s.stopRing(e);
                if (!s.reset(e)) {
                    s.say("{s} engine does not reset: RESET_CTL=0x{x} GDRST=0x{x}", .{ @tagName(e), s.rd(e.base() + regs.ring.RESET_CTL), s.rd(regs.GDRST) });
                    return false;
                }
            }
            s.steer();
            for (workarounds.gt(s.platform)) |l| for (l) |w| s.apply(w);
            if (s.platform.ver() == 8) s.creditsGen8();
            s.programPat();
            s.programMocs();
            for ([_]Engine{ .render, .copy }) |e| s.startEngine(e);
            s.clearFault();
            s.wr(regs.RP_CONTROL, s.clockControl());
            s.fast = true;
            s.setClock(false);
            s.running = true;
            return true;
        }

        fn apply(s: *Self, w: workarounds.Setting) void {
            switch (w.how) {
                .masked, .write => s.wr(w.reg, w.value),
                .set => s.wr(w.reg, (s.rd(w.reg) & ~w.clear) | w.value),
            }
        }
        /// Reads of a register there is one of in every subslice come from
        /// one that is not fused off.
        fn steer(s: *Self) void {
            const ss: u32 = if (s.topology.subslice_mask == 0) 0 else @ctz(s.topology.subslice_mask);
            const v = s.rd(0xfdc);
            if (s.platform.ver() >= 11)
                s.wr(0xfdc, (v & ~@as(u32, (0xf << 27) | (7 << 24))) | ((ss & 7) << 24))
            else
                s.wr(0xfdc, (v & ~@as(u32, (3 << 26) | (3 << 24))) | ((ss & 3) << 24));
        }
        /// WaProgramL3SqcReg1Default:bdw, with WaTempDisableDOPClkGating
        /// around it.
        fn creditsGen8(s: *Self) void {
            const gate = s.rd(0x9424);
            s.wr(0x9424, gate & ~@as(u32, 1));
            s.wr(0xb100, (s.rd(0xb100) & ~@as(u32, (0x1f << 19) | (0x1f << 14))) | (15 << 19) | (1 << 14));
            _ = s.rd(0xb100);
            s.pause(2);
            s.wr(0x9424, gate);
        }

        /// The kinds of memory a page table entry can name.
        fn programPat(s: *Self) void {
            const UC: u32 = 0;
            const WC: u32 = 1;
            const WT: u32 = 2;
            const WB: u32 = 3;
            const LLC: u32 = 1 << 2;
            const BOTH: u32 = 2 << 2; // (LLC and eLLC)
            const table: [8]u32 = switch (s.platform.ver()) {
                8 => .{ WB | LLC, WC | BOTH, WT | BOTH, UC, WB | BOTH, WB | BOTH | (1 << 4), WB | BOTH | (2 << 4), WB | BOTH | (3 << 4) },
                9, 11 => .{ WB | LLC, WC | BOTH, WB, UC, WB | BOTH, WB | BOTH | (1 << 4), WB | BOTH | (2 << 4), WB | BOTH | (3 << 4) },
                else => .{ WB, WC, WT, UC, WB, WB, WB, WB },
            };
            switch (s.platform.ver()) {
                8, 9 => for (0..2) |k| {
                    var v: u32 = 0;
                    for (0..4) |i| v |= table[k * 4 + i] << @intCast(i * 8);
                    s.wr(regs.PAT_GEN8 + 4 * @as(u32, @intCast(k)), v);
                },
                11 => for (table, 0..) |v, i| s.wr(regs.PAT_GEN8 + 4 * @as(u32, @intCast(i)), v),
                else => for (table, 0..) |v, i| s.wr(regs.PAT_GEN12 + 4 * @as(u32, @intCast(i)), v),
            }
        }

        fn programMocs(s: *Self) void {
            const ver = s.platform.ver();
            if (ver == 8) return;
            for (0..64) |i| {
                const n: u32 = @intCast(i);
                const m = mocs(s.platform, i);
                if (ver >= 12) {
                    s.wr(regs.MOCS_GLOBAL_GEN12 + 4 * n, m.control);
                } else {
                    s.wr(regs.MOCS_RCS_GEN9 + 4 * n, m.control);
                    // The copy engine's commands have no such field and use
                    // entry 0; there the page tables decide.
                    s.wr(regs.MOCS_BCS_GEN9 + 4 * n, if (i == 0) mocs(s.platform, 1).control else m.control);
                }
                if (i % 2 == 0) s.wr(regs.LNCFCMOCS + 2 * n, m.l3 | (mocs(s.platform, i + 1).l3 << 16));
            }
        }

        fn startEngine(s: *Self, e: Engine) void {
            const b = e.base();
            const ver = s.platform.ver();
            s.wr(b + regs.ring.HWSTAM, 0xffff_ffff);
            s.wr(b + regs.ring.IMR, 0xffff_ffff); // (nobody listens for interrupts)
            s.wr(b + regs.ring.MODE, regs.maskedOn(if (ver >= 11) regs.MODE_DISABLE_LEGACY else regs.MODE_RUN_LIST_ENABLE));
            s.wr(b + regs.ring.MI_MODE, regs.maskedOff(regs.MI_MODE_STOP_RING));
            s.wr(b + regs.ring.HWS_PGA, s.statusAt(e));
            _ = s.rd(b + regs.ring.HWS_PGA);
            s.wr(b + regs.ring.EMR, 0xffff_ffff);
            const eir = s.rd(b + regs.ring.EIR);
            if (eir != 0) s.wr(b + regs.ring.EIR, eir);
            // The status buffer's pointers survive a reset on some parts.
            const last: u32 = if (ver >= 11) 11 else 5;
            s.wr(b + regs.ring.CONTEXT_STATUS_PTR, (0xffff << 16) | (last << 8) | last);
            // Copies take their memory rules from here on Gen12: from the
            // shared cache (entry 5), to memory (entry 3).
            if (ver >= 12 and e == .copy) s.wr(b + regs.ring.BLIT_CCTL, BLIT_MOCS);
        }

        /// Back to how the firmware left it.
        pub fn close(s: *Self) void {
            if (s.running) {
                const end = s.io.nowUs() + 100_000;
                while (s.busy() and s.io.nowUs() < end) {
                    s.poll();
                    s.io.relax();
                }
            }
            if (s.wake()) {
                if (s.running) {
                    for ([_]Engine{ .render, .copy }) |e| {
                        s.stopRing(e);
                        const st = &s.engines[@intFromEnum(e)];
                        st.stuck = !s.reset(e) and st.ran;
                    }
                    s.wr(regs.RP_CONTROL, s.rp_control);
                    s.wr(regs.RPNSWREQ, s.rp_request);
                }
                if (s.engines[0].stuck or s.engines[1].stuck) {
                    s.say("an engine does not stop: its memory stays set aside", .{});
                    s.running = false;
                    return;
                }
                if (s.mapped) {
                    for (s.saved, 0..) |e, i| s.io.pteWrite(s.window + @as(u32, @intCast(i)), e);
                    s.flushGlobal();
                }
            }
            s.running = false;
            s.mapped = false;
            for (0..MAX_CONTEXTS) |i| s.freeContext(@intCast(i));
            s.freeOwn();
            s.sleep();
        }

        /// After the machine slept: the GPU may have lost its registers.
        /// Contexts keep what they had; what ran is gone.
        pub fn resumed(s: *Self) bool {
            if (!s.mapped) return false;
            s.awake = false;
            for (s.domains()) |d| s.wr(d.set, regs.maskedOff(0xffff));
            if (!s.wake()) return false;
            if (s.intact()) return true;
            s.say("woke without its registers: starting the engines again", .{});
            for (&s.engines) |*e| if (e.running != null) {
                e.lost = true;
                e.running = null;
            };
            return s.mapWindow() and s.start();
        }
        fn intact(s: *Self) bool {
            for ([_]Engine{ .render, .copy }) |e| {
                if (s.rd(e.base() + regs.ring.HWS_PGA) & 0xffff_f000 != s.statusAt(e)) return false;
            }
            return s.io.pteRead(s.window + 1) & ADDRESS == s.status_page[0];
        }

        // ── Reset ───────────────────────────────────────────────────────────

        fn stopRing(s: *Self, e: Engine) void {
            const b = e.base();
            s.wr(b + regs.ring.MI_MODE, regs.maskedOn(regs.MI_MODE_STOP_RING));
            _ = s.waitFor(b + regs.ring.MI_MODE, regs.MI_MODE_IDLE, regs.MI_MODE_IDLE, 1_000);
        }

        /// One engine back to its first state; the display does not notice.
        fn reset(s: *Self, e: Engine) bool {
            const ctl = e.base() + regs.ring.RESET_CTL;
            const now = s.rd(ctl);
            if (now & regs.RESET_CAT_ERROR != 0) {
                // (after a fault it cannot get ready; the bit itself falls)
                s.wr(ctl, regs.maskedOn(regs.RESET_CAT_ERROR));
                _ = s.waitFor(ctl, regs.RESET_CAT_ERROR, 0, 700);
            } else if (now & regs.RESET_READY == 0) {
                s.wr(ctl, regs.maskedOn(regs.RESET_REQUEST));
                // (one that never gets ready is reset all the same)
                _ = s.waitFor(ctl, regs.RESET_READY, regs.RESET_READY, 700);
            }
            var ok = false;
            const domain = regs.resetDomain(s.platform.ver(), e.base());
            // Twice: the first may answer before its registers are reset.
            for (0..2) |_| {
                s.wr(regs.GDRST, domain);
                ok = s.waitFor(regs.GDRST, domain, 0, 2_000);
                if (!ok) break;
            }
            s.pause(50);
            s.wr(ctl, regs.maskedOff(regs.RESET_REQUEST));
            return ok;
        }

        fn faultReg(s: *const Self) u32 {
            return if (s.platform.ver() >= 12) regs.FAULT_GEN12 else regs.FAULT_GEN8;
        }
        fn clearFault(s: *Self) void {
            const r = s.faultReg();
            s.wr(r, s.rd(r) & ~@as(u32, 1));
            _ = s.rd(r);
        }

        /// Writes down what an engine was doing, resets it and gives it up.
        fn fail(s: *Self, e: Engine, why: @TypeOf(s.fault.why)) void {
            const st = &s.engines[@intFromEnum(e)];
            const b = e.base();
            s.fault = .{
                .why = why,
                .engine = e,
                .eir = s.rd(b + regs.ring.EIR),
                .ipeir = s.rd(b + regs.ring.IPEIR),
                .ipehr = s.rd(b + regs.ring.IPEHR),
                .instdone = s.rd(b + regs.ring.INSTDONE),
                .acthd = s.rd(b + regs.ring.ACTHD),
                .head = s.rd(b + regs.ring.HEAD),
                .tail = s.rd(b + regs.ring.TAIL),
                .status = s.rd(b + regs.ring.EXECLIST_STATUS),
                .fault = s.rd(s.faultReg()),
                .fault_page = s.rd(if (s.platform.ver() >= 12) regs.FAULT_DATA0_GEN12 else regs.FAULT_DATA0_GEN8),
            };
            s.stopRing(e);
            s.fault.reset_ok = s.reset(e);
            s.clearFault();
            st.lost = true;
            st.stuck = !s.fault.reset_ok;
            st.running = null;
            const f = s.fault;
            s.say("{s} engine {s}: EIR=0x{x} IPEIR=0x{x} IPEHR=0x{x} INSTDONE=0x{x} ACTHD=0x{x} head=0x{x} tail=0x{x} execlists=0x{x}", .{ @tagName(e), switch (why) {
                .timeout => "hung",
                .address => "read or wrote an address it has no page for",
                else => "did not stop",
            }, f.eir, f.ipeir, f.ipehr, f.instdone, f.acthd, f.head, f.tail, f.status });
            s.say("fault=0x{x} at 0x{x}; engine reset {s}, not used again", .{ f.fault, @as(u64, f.fault_page) << 12, if (f.reset_ok) "done" else "FAILED" });
        }

        // ── Clock ───────────────────────────────────────────────────────────

        fn clockControl(s: *const Self) u32 {
            // software asks for a clock, the hardware counts how busy it is
            return (if (s.platform.ver() > 9) 0 else @as(u32, 1) << 11) | (2 << 9) | (1 << 8) | (1 << 7) | (2 << 3) | 2;
        }
        /// The fastest clock while there is work, the slowest else; the GPU
        /// and the processor's power control still decide what it gets.
        fn setClock(s: *Self, fast: bool) void {
            if (s.fast == fast or s.fastest == 0) return;
            s.fast = fast;
            const v = if (fast) s.fastest else s.slowest;
            const shift: u5 = if (s.platform.ver() == 8) 24 else 23;
            const low: u5 = if (s.platform.ver() == 8) 16 else 14;
            s.wr(regs.RPNSWREQ, v << shift);
            s.wr(regs.RP_INTERRUPT_LIMITS, (s.fastest << shift) | (if (fast) 0 else s.slowest << low));
        }

        // ── Contexts ────────────────────────────────────────────────────────

        /// A context with empty page tables. The first one is the copy
        /// engine's, the others the render engine's.
        pub fn openContext(s: *Self, e: Engine) Error!u8 {
            if (!s.running) return error.DeviceLost;
            if (s.engines[@intFromEnum(e)].lost) return error.DeviceLost;
            var i: u8 = if (e == .copy) COPY_CONTEXT else COPY_CONTEXT + 1;
            const end: u8 = if (e == .copy) COPY_CONTEXT + 1 else MAX_CONTEXTS;
            while (i < end) : (i += 1) {
                if (!s.contexts[i].used) break;
            } else return error.OutOfMemory;
            if (!s.wake()) return error.DeviceLost;
            const c = &s.contexts[i];
            const ver = s.platform.ver();
            c.* = .{ .used = true, .engine = e, .next_va = 1 << 32 };
            const n = lrc.pages(ver, e);
            for (c.image[0..n]) |*p| p.* = s.io.allocPage() orelse return s.noContext(i);
            for (&c.ring) |*p| p.* = s.io.allocPage() orelse return s.noContext(i);
            c.root = s.io.allocPage() orelse return s.noContext(i);
            const t = s.topology;
            lrc.init(s.words(c.image[1]), ver, e, .{
                .ring = s.windowAt(slotAt(i) + lrc.MAX_PAGES + 2),
                .ring_bytes = RING_PAGES * 4096,
                .tables = c.root,
                .power = lrc.power(ver, t.slices, t.subslices, t.max_eus_per_subslice),
            });
            s.slot(i).* = 0;
            s.mapContext(c, i);
            s.flushGlobal();
            return i;
        }
        fn noContext(s: *Self, i: u8) Error {
            s.freeContext(i);
            return error.OutOfMemory;
        }

        /// The caller took its own pages out of the tables before (`unmap`),
        /// and nothing of it runs (`idle`).
        pub fn closeContext(s: *Self, i: u8) void {
            if (!s.contexts[i].used) return;
            if (s.mapped and s.wake()) {
                for (0..SLOT_ENTRIES) |k| s.putGlobal(slotAt(i) + @as(u32, @intCast(k)), s.guard_page);
                s.flushGlobal();
            }
            s.freeContext(i);
        }
        fn freeContext(s: *Self, i: u8) void {
            const c = &s.contexts[i];
            if (!c.used) return;
            for (c.image) |p| if (p != 0) s.io.freePage(p);
            for (c.ring) |p| if (p != 0) s.io.freePage(p);
            if (c.root != 0) s.freeTables(c.root, 3);
            c.* = .{};
        }
        fn freeTables(s: *Self, table: u64, level: u2) void {
            if (level > 0) {
                for (s.entries(table)) |e| if (e & PRESENT != 0) s.freeTables(e & ADDRESS, level - 1);
            }
            s.io.freePage(table);
        }

        fn words(s: *Self, pa: u64) []u32 {
            return @as(*[1024]u32, @ptrCast(s.io.page(pa)));
        }
        fn entries(s: *Self, pa: u64) *[512]u64 {
            return @ptrCast(s.io.page(pa));
        }

        /// Addresses for `n` pages, never given before.
        pub fn reserve(s: *Self, i: u8, n: u64) ?u64 {
            const c = &s.contexts[i];
            // (a page nothing is in after each: reading past an end faults)
            const size = (n + 1) << 12;
            if (n == 0 or n > 1 << 34 or c.next_va + size > 1 << 47) return null;
            defer c.next_va += size;
            return c.next_va;
        }

        /// The last level table of `va`, made if asked for.
        fn leaf(s: *Self, c: *Context, va: u64, make: bool) ?*[512]u64 {
            var t = s.entries(c.root);
            inline for (.{ 39, 30, 21 }) |shift| {
                const e = &t[@as(usize, @intCast((va >> shift) & 511))];
                if (e.* & PRESENT == 0) {
                    if (!make) return null;
                    const page = s.io.allocPage() orelse return null;
                    c.table_pages += 1;
                    @atomicStore(u64, e, page | PRESENT | WRITABLE, .release); // (PAT 0: cached)
                }
                t = s.entries(e.* & ADDRESS);
            }
            return t;
        }
        pub fn map(s: *Self, i: u8, va: u64, pa: u64, kind: Memory, writable: bool) bool {
            const t = s.leaf(&s.contexts[i], va, true) orelse return false;
            // Gen11 and Gen12 have no read-only pages (HSDES 1807136187):
            // the bit there would stop reads too.
            const w = writable or s.platform.ver() >= 11;
            @atomicStore(u64, &t[@as(usize, @intCast((va >> 12) & 511))], pte(s.platform.ver(), pa, kind, w), .release);
            return true;
        }
        /// The physical page that was there. The engine forgets it before
        /// the next request, so nothing may run that uses it.
        pub fn unmap(s: *Self, i: u8, va: u64) ?u64 {
            const t = s.leaf(&s.contexts[i], va, false) orelse return null;
            const e = &t[@as(usize, @intCast((va >> 12) & 511))];
            if (e.* & PRESENT == 0) return null;
            defer @atomicStore(u64, e, 0, .release);
            return e.* & ADDRESS;
        }

        // ── Requests ────────────────────────────────────────────────────────

        /// Where the GPU writes the number of the last request it finished.
        fn slotOffset(i: u8) u32 {
            return 0x800 + @as(u32, i) * 64;
        }
        fn slot(s: *Self, i: u8) *volatile u32 {
            const p = s.io.page(s.status_page[@intFromEnum(s.contexts[i].engine)]);
            return @ptrCast(@alignCast(&p[slotOffset(i)]));
        }

        pub const Work = union(enum) {
            /// GPU address of a batch.
            batch: u64,
            copies: struct { src: cmd.Surface, dst: cmd.Surface, rects: []const cmd.Rect },
            nothing,
        };

        /// Puts work in the context's ring and starts it if the engine is
        /// free. The answer is the request's number, for `done`.
        pub fn submit(s: *Self, i: u8, work: Work) Error!u32 {
            const c = &s.contexts[i];
            const st = &s.engines[@intFromEnum(c.engine)];
            if (!c.used or !s.running) return error.DeviceLost;
            if (!s.wake()) {
                s.say("does not wake for work: GT ack=0x{x}", .{s.rd(regs.FORCEWAKE_GT.ack)});
                st.lost = true;
            }
            s.poll();
            if (st.lost) return error.DeviceLost;
            if (c.seq -% s.slot(i).* >= MAX_QUEUED) return error.OutOfMemory;

            var buf: [REQUEST_WORDS]u32 = undefined;
            var w: cmd.Writer = .{ .buf = &buf };
            const ver = s.platform.ver();
            const render = c.engine == .render;
            if (!c.loaded) s.load(&w, c);
            cmd.invalidate(&w, ver, render);
            switch (work) {
                .batch => |va| cmd.batchStart(&w, va),
                .copies => |k| {
                    if (k.rects.len == 0 or k.rects.len > MAX_RECTS) return error.BadStream;
                    for (k.rects) |r| {
                        if (!cmd.copyFits(k.src, k.dst, r)) return error.BadStream;
                        cmd.copy(&w, ver, k.src, k.dst, r);
                    }
                },
                .nothing => {},
            }
            const seq = c.seq +% 1;
            cmd.fence(&w, ver, render, s.statusAt(c.engine) + slotOffset(i), seq);
            if (w.n % 2 != 0) w.put(&.{cmd.MI_NOOP}); // (the tail moves by 8 bytes)
            if (w.over) return error.BadStream;
            s.ringPut(c, w.used());
            c.loaded = true;
            c.seq = seq;
            s.pump(c.engine);
            return seq;
        }

        /// What a context needs once: its registers, by its first request.
        fn load(s: *Self, w: *cmd.Writer, c: *const Context) void {
            const ver = s.platform.ver();
            if (c.engine == .copy) {
                if (ver >= 12) w.registers(&.{.{ regs.BCS + regs.ring.BLIT_CCTL, BLIT_MOCS }});
                return;
            }
            // The L3 may only be divided anew with nothing in flight.
            w.pipeControl(0, cmd.pc.DC_FLUSH | cmd.pc.CS_STALL, 0);
            w.pipeControl(0, cmd.pc.TEXTURE_CACHE_INVALIDATE | cmd.pc.CONST_CACHE_INVALIDATE | cmd.pc.INSTRUCTION_CACHE_INVALIDATE | cmd.pc.STATE_CACHE_INVALIDATE, 0);
            w.pipeControl(0, cmd.pc.DC_FLUSH | cmd.pc.CS_STALL, 0);
            w.registers(workarounds.context(s.platform));
        }

        fn ringPut(s: *Self, c: *Context, from: []const u32) void {
            if (c.tail + from.len > RING_WORDS) {
                while (c.tail < RING_WORDS) : (c.tail += 1) s.ringWord(c, c.tail).* = cmd.MI_NOOP;
                c.tail = 0;
            }
            for (from) |v| {
                s.ringWord(c, c.tail).* = v;
                c.tail += 1;
            }
            if (c.tail == RING_WORDS) c.tail = 0;
        }
        fn ringWord(s: *Self, c: *const Context, n: u32) *u32 {
            return &s.words(c.ring[n / 1024])[n % 1024];
        }

        pub fn done(s: *Self, i: u8, seq: u32) bool {
            return @as(i32, @bitCast(s.slot(i).* -% seq)) >= 0;
        }
        pub fn idle(s: *Self, i: u8) bool {
            const c = &s.contexts[i];
            if (!c.used) return true;
            const st = &s.engines[@intFromEnum(c.engine)];
            if (st.stuck) return false;
            return st.lost or (st.running != i and s.done(i, c.seq));
        }
        pub fn lost(s: *const Self, e: Engine) bool {
            return !s.running or s.engines[@intFromEnum(e)].lost;
        }
        pub fn busy(s: *Self) bool {
            for (0..MAX_CONTEXTS) |i| if (!s.idle(@intCast(i))) return true;
            return false;
        }
        /// How long one request may run before its engine counts as hung.
        pub fn setLimit(s: *Self, e: Engine, us: u64) void {
            s.engines[@intFromEnum(e)].limit_us = us;
        }

        /// Looks at both engines: notices what finished, starts what waits,
        /// ends what hangs. Reads memory only while nothing is running.
        pub fn poll(s: *Self) void {
            if (!s.running) return;
            for ([_]Engine{ .render, .copy }) |e| s.pump(e);
        }

        fn pump(s: *Self, e: Engine) void {
            const st = &s.engines[@intFromEnum(e)];
            if (st.lost) return;
            const now = s.io.nowUs();
            if (st.running) |i| {
                const c = &s.contexts[i];
                const at = s.slot(i).*;
                if (at != st.seen) {
                    s.done_count += at -% st.seen;
                    st.seen = at;
                    st.since = now;
                }
                if (at != c.submitted) {
                    if (s.rd(s.faultReg()) & 1 != 0) return s.fail(e, .address);
                    if (now -% st.since > st.limit_us) return s.fail(e, .timeout);
                    return;
                }
                // The last fence is in; the context is saved after it.
                if (!regs.execlistsIdle(s.platform.ver(), s.rd(e.base() + regs.ring.EXECLIST_STATUS))) {
                    if (now -% st.since > 100_000) s.fail(e, .stuck);
                    return;
                }
                c.first = false;
                st.running = null;
                st.last = i;
            }
            // Fair: the context after the one that ran last.
            for (1..MAX_CONTEXTS + 1) |k| {
                const i: u8 = @intCast((st.last + k) % MAX_CONTEXTS);
                const c = &s.contexts[i];
                if (!c.used or c.engine != e or c.submitted == c.seq) continue;
                return s.run(e, i, now);
            }
        }

        fn run(s: *Self, e: Engine, i: u8, now: u64) void {
            if (!s.wake()) {
                s.engines[@intFromEnum(e)].lost = true;
                return;
            }
            const c = &s.contexts[i];
            const st = &s.engines[@intFromEnum(e)];
            const ver = s.platform.ver();
            const page = s.words(c.image[1]);
            if (!c.first) lrc.ran(page, ver);
            page[lrc.at.RING_TAIL] = c.tail * 4;
            s.setClock(true);
            // Loaded even if it ran last: its tail is new.
            const d = lrc.descriptor(ver, e, s.windowAt(slotAt(i)), @as(u11, i) + 1, true);
            s.io.barrier();
            const b = e.base();
            if (ver >= 11) {
                // Eight places in the queue; the others are empty.
                for (0..8) |k| {
                    const v: u64 = if (k == 0) d else 0;
                    const at = b + regs.ring.EXECLIST_SQ + 8 * @as(u32, @intCast(k));
                    s.wr(at, @truncate(v));
                    s.wr(at + 4, @truncate(v >> 32));
                }
                s.wr(b + regs.ring.EXECLIST_CONTROL, 1); // (load)
            } else {
                // Two places, the second first, the high half first; the
                // fourth write starts it.
                s.wr(b + regs.ring.ELSP, 0);
                s.wr(b + regs.ring.ELSP, 0);
                s.wr(b + regs.ring.ELSP, @truncate(d >> 32));
                s.wr(b + regs.ring.ELSP, @truncate(d));
            }
            _ = s.rd(b + regs.ring.EXECLIST_STATUS);
            c.submitted = c.seq;
            st.ran = true;
            st.running = i;
            st.seen = s.slot(i).*;
            st.since = now;
        }

        /// Called now and then: slows the GPU down and lets it sleep when
        /// nothing ran for a while.
        pub fn rest(s: *Self, after_us: u64) void {
            if (!s.running or !s.awake) return;
            s.poll();
            if (s.engines[0].running != null or s.engines[1].running != null) {
                s.used_at = s.io.nowUs();
                return;
            }
            if (s.io.nowUs() -% s.used_at < after_us) return;
            s.setClock(false);
            s.sleep();
        }

        pub fn wait(s: *Self, i: u8, seq: u32, timeout_us: u64) Error!void {
            const end = s.io.nowUs() + timeout_us;
            while (true) {
                if (s.done(i, seq)) return;
                if (s.lost(s.contexts[i].engine)) return error.DeviceLost;
                if (s.io.nowUs() >= end) return error.Timeout;
                s.poll();
                s.io.relax();
            }
        }
    };
}

/// Gen12: MOCS entry 3 (uncached) to write with, 5 (last level cache only)
/// to read with; the register holds entries doubled.
pub const BLIT_MOCS: u32 = ((3 << 1) << 8) | (5 << 1);

pub const Mocs = struct { control: u32, l3: u32 };

/// Entry `i` of the memory object control table, as Linux programs it
/// (intel_mocs.c), so indices mean the same as for programs written for it.
/// Before Gen12 unused entries follow the page tables.
pub fn mocs(p: ids.Platform, i: usize) Mocs {
    const UC: u32 = 1 | (1 << 2); // (uncached, LLC)
    const WB: u32 = 3 | (1 << 2) | (3 << 4); // (write back, LLC, stays longest)
    const L3_UC: u32 = 1 << 4;
    const L3_WB: u32 = 3 << 4;
    if (p.ver() == 9) return switch (i) {
        0 => .{ .control = 1 | (2 << 2), .l3 = L3_UC },
        2 => .{ .control = 3 | (2 << 2) | (3 << 4), .l3 = L3_WB },
        63 => .{ .control = WB, .l3 = L3_UC },
        else => .{ .control = 3 << 4, .l3 = L3_WB },
    };
    const wb_l3: Mocs = .{ .control = WB, .l3 = L3_WB };
    const wb: Mocs = .{ .control = WB, .l3 = L3_UC };
    const age1: u32 = 3 | (1 << 2) | (1 << 4);
    const age2: u32 = 3 | (1 << 2) | (2 << 4);
    switch (i) {
        2 => return wb_l3,
        3 => return .{ .control = UC, .l3 = L3_UC },
        4 => return .{ .control = UC, .l3 = L3_WB },
        5, 62, 63 => return wb,
        6, 7 => return .{ .control = age1, .l3 = if (i == 6) L3_UC else L3_WB },
        8, 9 => return .{ .control = age2, .l3 = if (i == 8) L3_UC else L3_WB },
        10, 11 => return .{ .control = WB | (1 << 6), .l3 = if (i == 10) L3_UC else L3_WB },
        12, 13 => return .{ .control = age1 | (1 << 6), .l3 = if (i == 12) L3_UC else L3_WB },
        14, 15 => return .{ .control = age2 | (1 << 6), .l3 = if (i == 14) L3_UC else L3_WB },
        16, 17 => return .{ .control = UC | (1 << 14), .l3 = if (i == 16) L3_UC else L3_WB },
        18 => return .{ .control = WB | (3 << 17), .l3 = L3_WB },
        19 => return .{ .control = WB | (7 << 8), .l3 = L3_WB },
        20 => return .{ .control = WB | (3 << 8), .l3 = L3_WB },
        21 => return .{ .control = WB | (1 << 8), .l3 = L3_WB },
        22 => return .{ .control = WB | (1 << 7) | (3 << 8), .l3 = L3_WB },
        23 => return .{ .control = WB | (1 << 7) | (7 << 8), .l3 = L3_WB },
        else => {},
    }
    if (p.ver() == 11) return switch (i) {
        0 => .{ .control = UC, .l3 = L3_UC },
        else => .{ .control = 0, .l3 = L3_WB },
    };
    return switch (i) {
        48 => wb_l3,
        49, 61 => .{ .control = UC, .l3 = L3_WB },
        50, 60 => wb,
        51 => .{ .control = UC, .l3 = L3_UC },
        // Tiger and Rocket Lake: entry 1, uncached in effect; later parts:
        // write back, so a wrong index is only slow where it was wrong.
        else => if (p.family == .tgl or p.family == .rkl) .{ .control = 0, .l3 = L3_UC } else wb_l3,
    };
}
