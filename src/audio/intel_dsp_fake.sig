//! A Tiger Lake audio controller and its DSP for host tests, as far as
//! `intel_dsp.Device` uses them. Its rules are the hardware's and the
//! firmware's (SOF v2.2: ipc3/handler.c, ipc3/helper.c, ipc3/dai.c, dmic.c,
//! host.c), with their numbers written out here again: a message of another
//! size, a part named before it exists, a stream started too late, or a
//! write to anything the playback driver owns is counted in `wrong`.
const std = @import("std");
const dsp = @import("intel_dsp.sig");

fn get16(b: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, b[at..][0..2], .little);
}
fn get32(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .little);
}
fn put32(b: []u8, at: usize, v: u32) void {
    std.mem.writeInt(u32, b[at..][0..4], v, .little);
}

// ── A firmware file with the real one's declarations ────────────────────────

pub const file_bytes = 0x300 + 70_000;

/// The layout of sof-tgl.ri 2.2 (its windows, its ABI), other contents.
pub fn firmwareFile(out: *[file_bytes]u8) []u8 {
    @memset(out, 0);
    for (out[0x300..], 0..) |*b, i| b.* = @truncate(i *% 31 +% i / 256);
    @memcpy(out[0..4], "XMan");
    put32(out, 4, 0x300);
    put32(out, 8, 0x10);
    put32(out, 12, 0x0100_0000);
    put32(out, 0x10, 1);
    put32(out, 0x14, 0x1a0);
    put32(out, 0x18, 0x190);
    put32(out, 0x1c, 0x7000_0000);
    put32(out, 0x20, 1);
    put32(out, 0x24, 7);
    const list = [_][4]u32{ // type, window, size, offset
        .{ 5, 0, 0x1000, 0 },    .{ 1, 0, 0x1000, 0x1000 }, .{ 0, 1, 0x2000, 0 }, .{ 3, 2, 0x800, 0 },
        .{ 6, 2, 0x800, 0x800 }, .{ 4, 2, 0x1000, 0x1000 }, .{ 2, 3, 0x2000, 0 },
    };
    for (list, 0..) |w, i| {
        const at = 0x28 + i * 24;
        put32(out, at, 24);
        put32(out, at + 4, w[0]);
        put32(out, at + 8, w[1]);
        put32(out, at + 16, w[2]);
        put32(out, at + 20, w[3]);
    }
    put32(out, 0x1b0, 6);
    put32(out, 0x1b4, 0x20);
    put32(out, 0x1d0, 0);
    put32(out, 0x1d4, 0x50);
    put32(out, 0x1d8, 0x3c);
    put32(out, 0x200, 0x0301_6001);
    put32(out, 0x220, 2);
    put32(out, 0x224, 0xe0);
    @memcpy(out[0x300..0x304], "$CPD");
    return out;
}

// ── The controller and the DSP ──────────────────────────────────────────────

pub const Chip = struct {
    ram: []align(4096) u8,
    /// Where the device sees `ram`.
    dma: u32 = 0x4aa0_0000,
    image: []const u8,
    hda: [0x4000]u8 = @splat(0),
    regs: [0x20000]u8 = @splat(0),
    windows: [0x80000]u8 = @splat(0),
    config: [2]u32 = .{ 0x0000_0000, 0x0000_000a },
    now: u64 = 1_000_000,

    wrong: u32 = 0,
    first_wrong: [96]u8 = undefined,
    first_wrong_len: usize = 0,
    lines: u32 = 0,
    log: [8192]u8 = undefined,
    log_len: usize = 0,
    verbose: bool = false,

    // The DSP.
    core: enum { off, reset, rom, loading, firmware, dead } = .off,
    core_at: u64 = 0,
    loader_channel: u32 = 0,
    boots: u32 = 0,
    ready_sent: bool = false,
    // The firmware's parts: what each id is.
    parts: [16]enum { none, dai, buffer, host, pipeline } = @splat(.none),
    linked: [2]bool = .{ false, false },
    dai_set: bool = false,
    complete: bool = false,
    params: bool = false,
    active: bool = false,
    mic_a: bool = false,
    mic_b: bool = false,
    pdm: u16 = 0,
    messages: [64]u32 = undefined,
    message_count: usize = 0,
    message_at: u64 = 0,
    message_waits: bool = false,
    dsp_waits: bool = false,
    acked: u32 = 0,

    // Capture.
    position: u32 = 0,
    captured: u64 = 0,
    phase: u64 = 0,
    left: *const fn (u64) i32 = silence,
    right: *const fn (u64) i32 = silence,

    // What to go wrong.
    no_power: bool = false,
    no_answer: bool = false,
    rom_stuck: u32 = 0,
    refuse_image: bool = false,
    no_ready: bool = false,
    refuse: u32 = 0,
    mute: u32 = 0,
    stall_capture: bool = false,
    dpib_dead: bool = false,

    pub const ram_bytes = dsp.Memory.pages * 4096;
    pub const outputs = 9;
    pub const inputs = 7;
    const pp = 0x800;
    const spib = 0x700;
    const speakers = 0x80 + 0x20 * inputs;

    pub fn silence(_: u64) i32 {
        return 0;
    }

    pub fn memory(c: *Chip) dsp.Memory {
        return .{ .cpu = c.ram.ptr, .dma = c.dma };
    }

    /// As the firmware and Galaxy's HD Audio driver leave it: out of reset,
    /// the speakers' stream running.
    pub fn powerOn(c: *Chip) void {
        put32(&c.hda, 0x00, 0x0100_9701);
        put32(&c.hda, 0x08, 1);
        put32(&c.hda, 0x14, 0xc00);
        put32(&c.hda, 0xc00, 0x0002_0800); // multiple links
        put32(&c.hda, 0x800, 0x0003_0700); // processing
        put32(&c.hda, 0x700, 0x0004_0500); // SPIB
        put32(&c.hda, 0x500, 0x0001_0000); // time stamps
        put32(&c.hda, 0x1030, 0x2000);
        c.hda[0x1048] = 0x8c;
        put32(&c.hda, speakers, 0x0010_0002);
        put32(&c.hda, speakers + 8, 30720);
        put32(&c.regs, 0x04, 0x0000_0101);
    }

    fn bad(c: *Chip, comptime format: []const u8, args: anytype) void {
        if (c.wrong == 0) {
            const s: []const u8 = std.fmt.bufPrint(&c.first_wrong, format, args) catch "";
            c.first_wrong_len = s.len;
        }
        c.wrong += 1;
        if (c.verbose) std.debug.print("WRONG: " ++ format ++ "\n", args);
    }
    pub fn whatWrong(c: *const Chip) []const u8 {
        return c.first_wrong[0..c.first_wrong_len];
    }
    pub fn said(c: *const Chip, text: []const u8) bool {
        return std.mem.indexOf(u8, c.log[0..c.log_len], text) != null;
    }

    /// The shared registers and the speakers' stream, as `powerOn` left them.
    pub fn untouched(c: *const Chip) bool {
        return get32(&c.hda, pp + 4) == 0 and get32(&c.hda, spib + 4) == 0 and get32(&c.hda, 0x1030) == 0x2000 and
            c.hda[0x1048] == 0x8c and c.config[0] == 0 and c.config[1] == 0xa and get32(&c.hda, 8) == 1 and
            get32(&c.hda, speakers) == 0x0010_0002 and get32(&c.hda, speakers + 8) == 30720 and
            get32(&c.regs, 4) & 0x0101_0000 == 0;
    }

    // ── Io ──

    pub fn nowUs(c: *Chip) u64 {
        return c.now;
    }
    pub fn delay(c: *Chip, us: u64) void {
        if (us > 100) c.bad("a wait of {d} us", .{us});
        c.pass(us);
    }
    pub fn barrier(_: *Chip) void {}
    pub fn print(c: *Chip, comptime format: []const u8, args: anytype) void {
        c.lines += 1;
        const s = std.fmt.bufPrint(c.log[c.log_len..], format ++ "\n", args) catch return;
        c.log_len += s.len;
        if (c.verbose) std.debug.print("[intel-dsp] {s}", .{s});
        if (s.len > 200) c.bad("a line of {d} bytes", .{s.len});
    }
    pub fn config32(c: *Chip, off: u32) u32 {
        return switch (off) {
            0x44 => c.config[0],
            0x48 => c.config[1],
            else => blk: {
                c.bad("config read {x}", .{off});
                break :blk 0;
            },
        };
    }
    pub fn writeConfig32(c: *Chip, off: u32, v: u32) void {
        switch (off) {
            0x44 => if (v & ~@as(u32, 4) == 0) {
                c.config[0] = v;
            } else c.bad("PGCTL {x}", .{v}),
            0x48 => if (v & ~@as(u32, 2) == 8) {
                c.config[1] = v;
            } else c.bad("CGCTL {x}", .{v}),
            else => c.bad("config write {x}", .{off}),
        }
    }

    fn aligned(c: *Chip, off: u32, n: u32) void {
        if (off % n != 0) c.bad("unaligned access {x}", .{off});
    }
    pub fn read8(c: *Chip, bar: dsp.Bar, off: u32) u8 {
        if (bar != .hda) c.bad("byte access to the DSP {x}", .{off});
        return c.hda[off];
    }
    pub fn read16(c: *Chip, bar: dsp.Bar, off: u32) u16 {
        c.aligned(off, 2);
        if (bar != .hda) c.bad("short access to the DSP {x}", .{off});
        return get16(&c.hda, off);
    }
    pub fn read32(c: *Chip, bar: dsp.Bar, off: u32) u32 {
        c.aligned(off, 4);
        if (bar == .hda) return get32(&c.hda, off);
        if (off >= 0x100000) {
            c.bad("read past the DSP's registers {x}", .{off});
            return 0xffff_ffff;
        }
        if (off >= 0x80000) return if (c.core == .off or c.core == .reset) 0xffff_ffff else get32(&c.windows, off - 0x80000);
        return get32(&c.regs, off);
    }
    pub fn write8(c: *Chip, bar: dsp.Bar, off: u32, v: u8) void {
        if (bar != .hda) return c.bad("byte access to the DSP {x}", .{off});
        if (off == 0x1048) {
            c.hda[off] = v;
            return;
        }
        const s = c.stream(off) orelse return;
        if (off & 0x1f != 3) return c.bad("byte write {x}", .{off});
        _ = s;
        c.hda[off] &= ~v;
    }
    pub fn write16(c: *Chip, bar: dsp.Bar, off: u32, v: u16) void {
        c.aligned(off, 2);
        if (bar != .hda) return c.bad("short access to the DSP {x}", .{off});
        _ = c.stream(off) orelse return;
        if (off & 0x1f != 0xc and off & 0x1f != 0x12) return c.bad("short write {x}", .{off});
        c.idle(off);
        std.mem.writeInt(u16, c.hda[off..][0..2], v, .little);
    }
    fn stream(c: *Chip, off: u32) ?u32 {
        if (off < 0x80 or off >= 0x80 + 0x20 * (inputs + outputs)) {
            c.bad("write to a register that is not the DSP driver's: {x}", .{off});
            return null;
        }
        const s = (off - 0x80) / 0x20;
        if (s == 0 or s == inputs) {
            c.bad("write to the playback driver's stream {d}", .{s});
            return null;
        }
        return s;
    }
    fn idle(c: *Chip, off: u32) void {
        if (get32(&c.hda, off & ~@as(u32, 0x1f)) & 3 != 0) c.bad("stream register {x} changed while running or in reset", .{off});
    }
    fn decoupled(c: *Chip, s: u32) bool {
        const v = get32(&c.hda, pp + 4);
        return v & (1 << 30) != 0 and (v >> @intCast(s)) & 1 != 0;
    }

    pub fn write32(c: *Chip, bar: dsp.Bar, off: u32, v: u32) void {
        c.aligned(off, 4);
        if (bar == .dsp) return c.writeDsp(off, v);
        switch (off) {
            0x1030 => {
                if (v & ~@as(u32, 0x2000) != 0) c.bad("EM2 {x}", .{v});
                put32(&c.hda, off, v);
            },
            pp + 4 => {
                if (v & (1 << 31) != 0) c.bad("interrupts asked for", .{});
                if (v & ((1 << 0) | (1 << inputs)) != 0) c.bad("the playback driver's stream decoupled", .{});
                put32(&c.hda, off, v);
            },
            spib + 4 => put32(&c.hda, off, v),
            spib + 8...spib + 8 + 8 * 16 - 1 => {
                if ((off - spib) % 8 != 0) c.bad("SPIB write {x}", .{off});
                put32(&c.hda, off, v);
            },
            else => {
                const s = c.stream(off) orelse return;
                switch (off & 0x1f) {
                    0 => c.control(s, off, v),
                    8, 0x18, 0x1c => {
                        c.idle(off);
                        put32(&c.hda, off, v);
                    },
                    else => c.bad("stream write {x}", .{off}),
                }
            },
        }
    }

    fn control(c: *Chip, s: u32, off: u32, v: u32) void {
        if (v >> 24 != 0) c.bad("status written with the control bits: {x}", .{v});
        if (v & 0x1c != 0) c.bad("stream interrupts asked for", .{});
        const was = get32(&c.hda, off);
        if (v & 1 != 0) {
            if (was & 2 != 0) c.bad("reset of a running stream", .{});
            @memset(c.hda[off..][0..0x20], 0);
            put32(&c.hda, off, 1);
            return;
        }
        put32(&c.hda, off, v & 0x00ff_ffff);
        if (v & 2 != 0 and was & 2 == 0) {
            if (!c.decoupled(s)) c.bad("stream {d} runs on the link", .{s});
            const lvi = get16(&c.hda, off + 0xc);
            const cbl = get32(&c.hda, off + 8);
            const list = get32(&c.hda, off + 0x18);
            if (lvi == 0 or cbl == 0 or list % 128 != 0) c.bad("stream {d}: LVI {d}, CBL {d}, BDL {x}", .{ s, lvi, cbl, list });
            var sum: u32 = 0;
            for (0..@as(usize, lvi) + 1) |i| {
                const e = c.at(list + @as(u32, @intCast(i)) * 16, 16) orelse return c.bad("the buffer list is not in memory", .{});
                if (get32(e, 0) % 128 != 0 or get32(e, 4) != 0) c.bad("buffer at {x}", .{get32(e, 0)});
                sum += get32(e, 8);
            }
            if (sum != cbl) c.bad("CBL {d}, buffers of {d}", .{ cbl, sum });
            if (s >= inputs) c.load(s, off, cbl);
            c.position = 0;
        }
    }
    fn at(c: *Chip, address: u32, n: u32) ?[]u8 {
        if (address < c.dma or address - c.dma + n > c.ram.len) return null;
        return c.ram[address - c.dma ..][0..n];
    }

    /// The code loader: the ROM takes the image from the stream it was told.
    fn load(c: *Chip, s: u32, off: u32, cbl: u32) void {
        if (c.core != .rom or get32(&c.windows, 0) & 0xffffff != 1) return c.bad("loading before the ROM is ready", .{});
        if (s - inputs != c.loader_channel or (get32(&c.hda, off) >> 20) & 0xf != c.loader_channel + 1)
            return c.bad("the ROM waits on channel {d}, the stream is {d}", .{ c.loader_channel, s });
        if ((get32(&c.hda, spib + 4) >> @intCast(s)) & 1 == 0 or get32(&c.hda, spib + 8 + 8 * s) != cbl) return c.bad("SPIB does not cover the image", .{});
        if (get32(&c.hda, 0x1030) & 0x2000 != 0 or c.config[0] & 4 == 0 or c.config[1] & 2 != 0) c.bad("gating on during the load", .{});
        const spare = 0x80 + 0x20 * 2;
        if (get32(&c.hda, spare) & 2 == 0 or c.hda[0x1048] & 0x7f != 95) c.bad("no capture stream beside the load", .{});
        if (cbl != c.image.len) return c.bad("{d} bytes loaded of {d}", .{ cbl, c.image.len });
        var done: usize = 0;
        const list = get32(&c.hda, off + 0x18);
        var i: u32 = 0;
        while (done < cbl) : (i += 1) {
            const e = c.at(list + i * 16, 16).?;
            const part = c.at(get32(e, 0), get32(e, 8)) orelse return c.bad("image outside memory", .{});
            if (!std.mem.eql(u8, part, c.image[done..][0..part.len])) return c.bad("image differs near {d}", .{done});
            done += part.len;
        }
        c.core = .loading;
        c.core_at = c.now + 40_000;
    }

    fn writeDsp(c: *Chip, off: u32, v: u32) void {
        if (off >= 0x80000 and off < 0x100000) {
            const w = off - 0x80000;
            if (c.core != .firmware) return c.bad("message written with no firmware", .{});
            if (w < 0x20000 or w >= 0x20000 + 384) return c.bad("write to window {x}", .{off});
            if (c.message_waits) c.bad("message written over another", .{});
            return put32(&c.windows, w, v);
        }
        switch (off) {
            0x04 => c.coreControl(v),
            0xc0 => {
                if (v != 0x8000_0000 or !c.dsp_waits) c.bad("HIPCTDR {x}", .{v});
                put32(&c.regs, off, get32(&c.regs, off) & 0x7fff_ffff);
            },
            0xc4 => {
                if (v != 0x8000_0000 or !c.dsp_waits or get32(&c.regs, 0xc0) >> 31 != 0) c.bad("HIPCTDA {x}", .{v});
                c.dsp_waits = false;
                c.acked += 1;
            },
            0xd0 => c.hostMessage(v),
            0xd4 => {
                if (v != 0x8000_0000) c.bad("HIPCIDA {x}", .{v});
                put32(&c.regs, off, 0);
            },
            0x10004, 0x11004, 0x12004 => {
                if (get32(&c.regs, 4) & (1 << 24) == 0 or v != 0x0300_0000) c.bad("serial port {x} {x}", .{ off, v });
                put32(&c.regs, off, v);
            },
            else => c.bad("write to the DSP's {x}", .{off}),
        }
    }

    fn coreControl(c: *Chip, v: u32) void {
        if (v & 0x00fe_fefe != 0) c.bad("ADSPCS {x}: cores the host does not manage", .{v});
        const was = get32(&c.regs, 4);
        // (CPA is the hardware's)
        var now = (v & 0x00ff_ffff) | (was & 0xff00_0000);
        if (v & (1 << 16) == 0) {
            if (was & (1 << 16) != 0 and v & 0x101 != 0x101) c.bad("power cut from a running core", .{});
            now &= 0x00ff_ffff;
            c.core = .off;
            c.forget();
        } else if (was & (1 << 16) == 0) {
            if (!c.no_power) {
                now |= 1 << 24;
                c.core = .reset;
            }
        } else if (v & 1 != 0) {
            c.core = .reset;
            c.forget();
        } else if (v & 0x100 == 0 and c.core == .reset) {
            const told = get32(&c.regs, 0xd0);
            if (told & 0x81ff_c1ff != 0x8100_4000) c.bad("the ROM was told {x}", .{told});
            c.loader_channel = (told >> 9) & 0x1f;
            c.core = .rom;
            c.core_at = c.now + 2_000;
            c.boots += 1;
            put32(&c.windows, 0, 0);
        }
        put32(&c.regs, 4, now);
    }
    fn forget(c: *Chip) void {
        c.parts = @splat(.none);
        c.linked = .{ false, false };
        c.dai_set = false;
        c.complete = false;
        c.params = false;
        c.active = false;
        c.message_waits = false;
        c.dsp_waits = false;
        c.ready_sent = false;
        put32(&c.regs, 0xc0, 0);
        put32(&c.regs, 0xd4, 0);
    }

    fn hostMessage(c: *Chip, v: u32) void {
        put32(&c.regs, 0xd0, v);
        if (c.core == .off or c.core == .reset) return; // (for the ROM)
        if (c.core != .firmware or !c.ready_sent) return c.bad("message with no firmware ready", .{});
        if (c.dsp_waits and c.acked == 0) c.bad("message before the ready one was answered", .{});
        if (c.message_waits or get32(&c.regs, 0xd4) >> 31 != 0) c.bad("message before the last answer was taken", .{});
        if (v != 0x8000_0000) c.bad("HIPCIDR {x}", .{v});
        c.message_waits = true;
        c.message_at = c.now + 150;
    }

    fn sendToHost(c: *Chip, header: u32, words: []const u32) void {
        for (words, 0..) |w, i| put32(&c.windows, 0x1000 + i * 4, w);
        put32(&c.regs, 0xc0, 0x8000_0000 | header);
        c.dsp_waits = true;
    }
    pub fn notice(c: *Chip) void {
        c.sendToHost(0x6000_0000, &.{ 88, 0x600a_0003, 0, 3 });
    }
    pub fn panic(c: *Chip) void {
        c.core = .dead;
        c.active = false;
        c.sendToHost(0x0dea_d006, &.{});
    }

    /// Time passes: the ROM, the firmware and the DMA do their part.
    pub fn pass(c: *Chip, us: u64) void {
        c.now += us;
        switch (c.core) {
            .rom => if (c.now >= c.core_at and get32(&c.windows, 0) == 0) {
                if (c.no_answer) return;
                put32(&c.regs, 0xd0, get32(&c.regs, 0xd0) & 0x7fff_ffff);
                put32(&c.regs, 0xd4, 0x8000_0000);
                if (c.rom_stuck != 0) c.rom_stuck -= 1;
                put32(&c.windows, 0, if (c.rom_stuck != 0) 0x20 else 1);
            },
            .loading => if (c.now >= c.core_at) {
                if (c.refuse_image) {
                    put32(&c.windows, 0, 0x8000_0012);
                    put32(&c.windows, 4, 50);
                } else {
                    put32(&c.windows, 0, 5);
                    c.core = .firmware;
                    c.core_at = c.now + 5_000;
                }
            },
            .firmware => {
                if (!c.ready_sent and c.now >= c.core_at and !c.no_ready) {
                    c.ready_sent = true;
                    var w: [31]u32 = @splat(0);
                    w[0] = 124;
                    w[1] = 0x7000_0000;
                    w[6] = 60;
                    w[7] = 0x0002_0002; // major, minor
                    w[8] = 0xffff_0000;
                    w[16] = 0x0301_6001;
                    c.sendToHost(0x7000_0000, &w);
                }
                if (c.message_waits and c.now >= c.message_at) {
                    const cmd = get32(&c.windows, 0x20004);
                    if (c.mute != 0 and cmd == c.mute) return;
                    c.messages[c.message_count] = cmd;
                    c.message_count += 1;
                    const code = if (c.refuse != 0 and cmd == c.refuse) -22 else c.handle(c.windows[0x20000..][0..384]);
                    // (PCM_PARAMS has a longer answer)
                    put32(&c.windows, 0x20000, if (cmd == 0x6001_0000 and code == 0) 20 else 12);
                    put32(&c.windows, 0x20004, if (cmd == 0x6001_0000) cmd else 0x1000_0000);
                    put32(&c.windows, 0x20008, @bitCast(code));
                    c.message_waits = false;
                    put32(&c.regs, 0xd0, 0);
                    put32(&c.regs, 0xd4, 0x8000_0000);
                }
            },
            else => {},
        }
        c.capture(us);
    }

    // ── The firmware's side of a message: 0, or minus an errno ──

    fn sized(c: *Chip, m: []const u8, size: u32) bool {
        if (get32(m, 0) == size) return true;
        c.bad("message {x} of {d} bytes, not {d}", .{ get32(m, 4), get32(m, 0), size });
        return false;
    }
    fn is(c: *Chip, id: u32, kind: anytype) bool {
        return id < 16 and c.parts[id] == kind;
    }
    /// struct sof_ipc_comp, and sof_ipc_comp_config behind it.
    fn component(c: *Chip, m: []const u8, config: bool) bool {
        const id = get32(m, 8);
        if (id == 0 or id >= 16 or c.parts[id] != .none or get32(m, 20) != 0 or get32(m, 24) != 0) return false;
        return !config or (get32(m, 28) == 36 and get32(m, 48) == 2);
    }
    fn handle(c: *Chip, m: []const u8) i32 {
        const id = get32(m, 8);
        switch (get32(m, 4)) {
            0x3001_0000 => switch (get32(m, 12)) {
                1 => {
                    if (!c.sized(m, 28 + 36 + 12) or !c.component(m, true) or get32(m, 64) != 1) return -22;
                    c.parts[id] = .host;
                },
                2 => {
                    // direction, index, type: capture, 0, DMIC
                    if (!c.sized(m, 28 + 36 + 16) or !c.component(m, true) or get32(m, 64) != 1 or get32(m, 68) != 0 or get32(m, 72) != 2) return -22;
                    c.parts[id] = .dai;
                },
                else => return -22,
            },
            0x3020_0000 => {
                if (!c.sized(m, 28 + 16) or !c.component(m, false) or get32(m, 12) != 12) return -22;
                // At least two periods of 1 ms: 48 frames of 8 bytes; DMA-able RAM.
                if (get32(m, 28) < 768 or get32(m, 28) % 384 != 0 or get32(m, 32) & 0x21 != 0x21) return -22;
                c.parts[id] = .buffer;
            },
            0x3010_0000 => {
                if (!c.sized(m, 48) or id == 0 or id >= 16 or c.parts[id] != .none) return -22;
                if (get32(m, 12) != 1 or !c.is(get32(m, 16), .dai) or get32(m, 20) != 0 or get32(m, 24) != 1000 or get32(m, 44) != 1) return -22;
                c.parts[id] = .pipeline;
            },
            0x3003_0000 => {
                if (!c.sized(m, 16)) return -22;
                const sink = get32(m, 12);
                if (c.is(id, .dai) and c.is(sink, .buffer)) c.linked[0] = true else if (c.is(id, .buffer) and c.is(sink, .host)) c.linked[1] = true else return -22;
            },
            0x8001_0000 => {
                if (!c.sized(m, 52 + 164) or get32(m, 8) != 2 or get32(m, 12) != 0) return -22;
                var have = false;
                for (c.parts) |p| have = have or p == .dai;
                if (!have) return -19;
                const p = m[52..];
                // (reserved, version, clock, clock, rate, reserved, bits, bits, duty, duty)
                if (get32(p, 4) != 1 or get32(p, 16) != 48000 or get16(p, 24) != 32) return -22;
                if (get32(p, 8) < 100_000 or get32(p, 12) < 48000 * 50 or get32(p, 8) > get32(p, 12)) return -22;
                if (get16(p, 28) < 20 or get16(p, 30) > 80 or get16(p, 28) > get16(p, 30)) return -22;
                if (get32(p, 32) < 1 or get32(p, 32) > 2) return -22;
                if (get32(p, 44) < 10 or get32(p, 44) > 1000) return -22;
                const pdm = p[68..];
                c.pdm = get16(pdm, 4);
                c.mic_a = get16(pdm, 6) == 1;
                c.mic_b = get16(pdm, 8) == 1;
                if (c.pdm > 1 or get16(pdm, 16) > 15) return -22;
                c.dai_set = true;
            },
            0x3013_0000 => {
                if (!c.sized(m, 12) or !c.is(id, .pipeline) or !c.linked[0] or !c.linked[1]) return -22;
                c.complete = true;
            },
            0x6001_0000 => return c.pcmParams(m),
            0x6004_0000 => {
                if (!c.sized(m, 12) or !c.is(id, .host) or !c.params) return -22;
                if (get32(&c.hda, 0x80 + 0x20 * 2) & 2 == 0) c.bad("triggered before the host's stream runs", .{});
                c.active = true;
            },
            else => return -22,
        }
        return 0;
    }
    fn pcmParams(c: *Chip, m: []const u8) i32 {
        if (!c.sized(m, 24 + 84) or !c.is(get32(m, 8), .host) or !c.complete or !c.dai_set) return -22;
        const p = m[24..];
        if (get32(p, 0) != 84 or get32(p, 4) != 28) return -22;
        // The ring: its size, its pages, and the table that lists them.
        const pages = get32(p, 12);
        const bytes = get32(p, 16);
        if (bytes == 0 or pages != (bytes + 4095) / 4096 or get32(p, 8) == 0) return -22;
        const table = c.at(get32(p, 8), 4096) orelse return -14;
        const channel = get16(p, 48) -% 1;
        if (channel >= inputs or !c.decoupled(channel)) return -22;
        const sd = 0x80 + 0x20 * @as(u32, channel);
        // direction, format S32, interleaved, rate; channels, 4 bytes in 4
        if (get32(p, 32) != 1 or get32(p, 36) != 2 or get32(p, 40) != 0 or get32(p, 44) != 48000) return -22;
        if (get16(p, 50) != 2 or get16(p, 52) != 4 or get16(p, 54) != 4 or get16(p, 64) != 0) return -22;
        if (get32(p, 56) == 0 or bytes % get32(p, 56) != 0) return -22;
        // The host's stream is set for the same, with its tag.
        if (get16(&c.hda, sd + 0x12) != 0x41 or get32(&c.hda, sd + 8) != bytes) return -22;
        if ((get32(&c.hda, sd) >> 20) & 0xf != get16(p, 48)) return -22;
        const list = get32(&c.hda, sd + 0x18);
        const first = get32(c.at(list, 16) orelse return -14, 0);
        for (0..pages) |i| {
            const bit = i * 20;
            const page = (get32(table, bit / 8) >> @intCast(bit % 8)) & 0xfffff;
            if (page != (first >> 12) + i) return -14;
        }
        c.params = true;
        return 0;
    }

    /// The microphones' samples through the host DMA, into the listed
    /// buffers, a whole 1 ms at a time.
    fn capture(c: *Chip, us: u64) void {
        const sd = 0x80 + 0x20 * 2;
        if (!c.active or c.stall_capture) return;
        if (get32(&c.hda, sd) & 2 == 0) return c.bad("the firmware writes to a stopped stream", .{});
        c.phase += us;
        const cbl = get32(&c.hda, sd + 8);
        while (c.phase >= 1000) : (c.phase -= 1000) {
            for (0..48) |_| {
                const list = get32(&c.hda, sd + 0x18);
                const e = c.at(list + c.position / 7680 * 16, 16).?;
                const to = c.at(get32(e, 0) + c.position % 7680, 8).?;
                put32(to, 0, if (c.mic_a) @bitCast(c.left(c.captured)) else 0);
                put32(to, 4, if (c.mic_b) @bitCast(c.right(c.captured)) else 0);
                c.captured += 1;
                c.position = (c.position + 8) % cbl;
            }
        }
        put32(&c.hda, sd + 4, c.position);
        if (!c.dpib_dead) put32(&c.hda, 0x1084 + 0x20 * 2, c.position);
    }
};
