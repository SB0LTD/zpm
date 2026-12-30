//! A simulated Intel display block and eDP panel for intel_backlight's
//! tests: the registers behave as Intel's PRMs describe them (SKL volume 2c:
//! SBLC_PWM_CTL1/2, PP_CONTROL; TGL volume 2c: DDI_AUX_CTL, DDI_AUX_DATA,
//! PWR_WELL_CTL_AUX), the panel as eDP 1.4 describes its DPCD, and what
//! those forbid is counted in `broken`.
const std = @import("std");

pub const Gpu = struct {
    /// Sunrise Point's one register, or a register each.
    joined: bool = false,
    second_muxed: bool = false,
    alternate_step: bool = false,
    clock_24: bool = false,
    gone: bool = false,

    ctl: [2]u32 = .{ 0x8000_0000, 0 },
    period: [2]u32 = .{ 96_000, 0 },
    duty: [2]u32 = .{ 48_000, 0 },
    pp_status: [2]u32 = .{ 0x8000_0008, 0 },
    pp_control: [2]u32 = .{ 0x0000_0067, 0 },
    port_a: u32 = 0x8000_0002,
    /// Requests (bit 1) and state (bit 0) of AUX A's power; BIOS's own request.
    well: u32 = 0,
    bios_well: bool = false,
    well_stuck: bool = false,
    well_on_at: u64 = 0,

    aux_ctl: u32 = (0x3 << 26) | (0x11 << 5) | 0x1f,
    aux_data: [5]u32 = @splat(0),
    aux_done_at: ?u64 = null,
    /// The next answers: this many deferred, lost (timed out) or garbled.
    defers: u32 = 0,
    losses: u32 = 0,
    garbled: u32 = 0,
    aux_stuck: bool = false,
    requests: u32 = 0,

    /// The panel; no eDP registers unless `edp`.
    edp: bool = true,
    dpcd: [0x800]u8 = @splat(0),

    /// The backlight enable bit of PP_CONTROL does not take (a broken block).
    pin_stuck: bool = false,
    now: u64 = 1000,
    writes: u32 = 0,
    broken: u32 = 0,

    pub fn nowUs(g: *Gpu) u64 {
        g.now += 1;
        return g.now;
    }
    pub fn relax(g: *Gpu) void {
        g.now += 5;
    }

    fn wellOn(g: *Gpu) bool {
        return g.bios_well or (g.well & 2 != 0 and !g.well_stuck and g.now >= g.well_on_at);
    }

    pub fn read32(g: *Gpu, reg: u32) u32 {
        g.now += 1;
        if (g.gone) return 0xffff_ffff;
        const n: usize = if (reg & 0x100 != 0) 1 else 0;
        return switch (reg) {
            0xC8250, 0xC8350 => g.ctl[n],
            0xC8254, 0xC8354 => if (g.joined) (g.period[n] << 16) | g.duty[n] else g.period[n],
            0xC8258, 0xC8358 => if (g.joined) 0 else g.duty[n],
            0xC7200, 0xC7300 => g.pp_status[n],
            0xC7204, 0xC7304 => g.pp_control[n],
            0xC2000 => @as(u32, @intFromBool(g.alternate_step)) | (@as(u32, @intFromBool(g.second_muxed)) << 2),
            0xC2014 => if (g.clock_24) 1 << 8 else 0,
            0x64000 => g.port_a,
            0x45444 => (g.well & 2) | @intFromBool(g.wellOn()),
            0x64010 => g.auxStatus(),
            0x64014...0x64024 => blk: {
                if (g.auxStatus() >> 31 != 0) g.broken += 1; // (not while busy)
                break :blk g.aux_data[(reg - 0x64014) / 4];
            },
            else => 0, // (unclaimed: reads as zero)
        };
    }

    pub fn write32(g: *Gpu, reg: u32, v: u32) void {
        g.now += 1;
        g.writes += 1;
        const n: usize = if (reg & 0x100 != 0) 1 else 0;
        switch (reg) {
            0xC8254, 0xC8354 => {
                if (!g.joined or v >> 16 != g.period[n]) return g.wrong();
                g.setDuty(n, v & 0xffff);
            },
            0xC8258, 0xC8358 => if (g.joined) g.wrong() else g.setDuty(n, v),
            0xC7204, 0xC7304 => {
                // Only the backlight's bit is anyone's but the firmware's.
                if ((v ^ g.pp_control[n]) & ~@as(u32, 4) != 0) return g.wrong();
                if (!(g.pin_stuck and v & 4 != 0)) g.pp_control[n] = v;
            },
            0x45444 => {
                // Not while its state is changing.
                if (g.well & 2 != 0 and v & 2 == 0 and !g.wellOn() and !g.well_stuck) g.wrong();
                if (g.well & 2 == 0 and v & 2 != 0) g.well_on_at = g.now + 30;
                g.well = v & 2;
            },
            0x64014...0x64024 => {
                if (g.auxStatus() >> 31 != 0) return g.wrong();
                if (g.wellOn()) g.aux_data[(reg - 0x64014) / 4] = v;
            },
            0x64010 => g.writeAuxCtl(v),
            else => g.wrong(),
        }
    }

    fn wrong(g: *Gpu) void {
        g.broken += 1;
    }

    fn setDuty(g: *Gpu, n: usize, v: u32) void {
        // "This should never be larger than the frequency field."
        if (v > g.period[n]) return g.wrong();
        g.duty[n] = v;
    }

    fn auxStatus(g: *Gpu) u32 {
        if (g.aux_done_at) |t| if (g.now >= t and !g.aux_stuck) g.finishAux();
        return g.aux_ctl;
    }

    fn writeAuxCtl(g: *Gpu, v: u32) void {
        if (g.auxStatus() >> 31 != 0) return g.wrong();
        // Write 1 to clear: done, timed out, receive error.
        const sticky: u32 = (1 << 30) | (1 << 28) | (1 << 25);
        const kept = g.aux_ctl & sticky & ~v;
        g.aux_ctl = (v & ~sticky) | kept;
        if (v >> 31 == 0) return;
        const size = (v >> 20) & 0x1f;
        const wake_pulses = (v >> 5) & 0x1f;
        const pulses = v & 0x1f;
        // "Message sizes of 0 or >20 are not allowed"; at least 25 pulses;
        // the fast wake count always 7; no Thunderbolt pins; a time-out set.
        if (size == 0 or size > 20 or pulses < 25 or wake_pulses != 7 or v & (1 << 11) != 0 or (v >> 26) & 3 == 0) g.wrong();
        if (kept != 0) g.wrong();
        g.requests += 1;
        g.aux_done_at = g.now + if (g.wellOn() and g.losses == 0) @as(u64, 60) else 4000;
    }

    fn finishAux(g: *Gpu) void {
        g.aux_done_at = null;
        const size = (g.aux_ctl >> 20) & 0x1f;
        g.aux_ctl &= ~@as(u32, (1 << 31) | (0x1f << 20));
        g.aux_ctl |= 1 << 30;
        if (!g.wellOn() or !g.edp or g.losses > 0) {
            g.losses -|= 1;
            g.aux_ctl |= 1 << 28;
            return;
        }
        if (g.garbled > 0) {
            g.garbled -= 1;
            g.aux_ctl |= 1 << 25;
            return;
        }
        var m: [20]u8 = undefined;
        for (g.aux_data, 0..) |w, i| std.mem.writeInt(u32, m[i * 4 ..][0..4], w, .big);
        var reply: [20]u8 = @splat(0);
        const got = g.answer(m[0..size], &reply);
        for (&g.aux_data, 0..) |*w, i| w.* = std.mem.readInt(u32, reply[i * 4 ..][0..4], .big);
        g.aux_ctl |= got << 20;
    }

    /// The panel's answer to a native AUX request.
    fn answer(g: *Gpu, m: []const u8, reply: *[20]u8) u32 {
        if (g.defers > 0) {
            g.defers -= 1;
            reply[0] = 2 << 4;
            return 1;
        }
        if (m.len < 4) {
            g.wrong();
            return 0;
        }
        const at = (@as(usize, m[0] & 0xf) << 16) | (@as(usize, m[1]) << 8) | m[2];
        const count = @as(usize, m[3]) + 1;
        const command = m[0] >> 4;
        if (at + count > g.dpcd.len or count > 16) {
            reply[0] = 1 << 4;
            return 1;
        }
        switch (command) {
            9 => {
                if (m.len != 4) g.wrong();
                @memcpy(reply[1..][0..count], g.dpcd[at..][0..count]);
                return @intCast(1 + count);
            },
            8 => {
                if (m.len != 4 + count) g.wrong();
                // Nobody but the firmware picks the panel's mode here.
                for (at..at + count) |a| switch (a) {
                    0x720, 0x722, 0x723 => {},
                    else => g.wrong(),
                };
                @memcpy(g.dpcd[at..][0..count], m[4..][0..count]);
                return 1;
            },
            else => {
                g.wrong();
                return 0;
            },
        }
    }

    /// A panel that takes its level over AUX, as its firmware left it.
    pub fn auxPanel(g: *Gpu, bits: u8, level: u16) void {
        g.dpcd[0x700] = 4; // eDP 1.4a
        g.dpcd[0x701] = 0x01 | 0x02 | 0x04;
        g.dpcd[0x702] = 0x02 | if (bits > 8) @as(u8, 4) else 0;
        g.dpcd[0x720] = 1;
        g.dpcd[0x721] = 2;
        std.mem.writeInt(u16, g.dpcd[0x722..0x724], if (bits > 8) level else level << 8, .big);
        g.dpcd[0x724] = bits;
    }

    /// The light the user sees, in thousandths.
    pub fn light(g: *Gpu) u32 {
        const n: usize = if (g.second_muxed and g.ctl[1] >> 31 != 0 and g.pp_status[1] >> 31 != 0) 1 else 0;
        if (g.pp_status[n] >> 31 == 0 or g.pp_control[n] & 4 == 0) return 0;
        if (g.dpcd[0x701] & 1 != 0 and g.dpcd[0x721] & 3 == 2) {
            if (g.dpcd[0x720] & 1 == 0) return 0;
            if (g.dpcd[0x702] & 4 == 0) return @as(u32, g.dpcd[0x722]) * 1000 / 255;
            const max = (@as(u32, 1) << @intCast(g.dpcd[0x724] & 0x1f)) - 1;
            return @as(u32, std.mem.readInt(u16, g.dpcd[0x722..0x724], .big)) * 1000 / max;
        }
        if (g.ctl[n] >> 31 == 0 or g.period[n] == 0) return 0;
        return @intCast(@as(u64, g.duty[n]) * 1000 / g.period[n]);
    }
};
