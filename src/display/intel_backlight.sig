//! The backlight of a laptop panel on Intel integrated graphics (Gen9 to
//! Gen12: Skylake to Raptor Lake), without a mode-setting driver: the
//! firmware lit the panel, this takes over its brightness alone.
//!
//! Two ways a panel takes its level, told apart by what the panel itself
//! says it listens to:
//!   - a PWM pin driven by the chipset's display block. Two register
//!     layouts: Sunrise/Kaby Point (Intel's SKL PRM, volume 2c: SBLC_PWM_CTL1
//!     and CTL2) and Cannon Point to Alder Point (enable, period and duty in
//!     a register each; Intel's i915, MIT).
//!   - eDP's AUX channel: DPCD 0x722/0x723, when the firmware left the panel
//!     in that mode (0x721). Only the level is written, never the mode.
//! Everything else (nits over Intel's own DPCD block, two active PWMs, a PWM
//! that is off or has no duty) is reported and left alone.
//!
//! `Io` has: read32(reg) u32, write32(reg, u32) void, nowUs() u64 and
//! relax() void (a moment inside a wait). One caller at a time.
const std = @import("std");

/// The part of the graphics function's registers (BAR 0) this uses.
pub const register_bytes: u32 = 0x100000;

pub const Reg = struct {
    pub const aux_well: u32 = 0x45444; // PWR_WELL_CTL_AUX2: the driver's
    pub const util_pin: u32 = 0x48400;
    pub const ddi_a: u32 = 0x64000;
    pub const aux_ctl: u32 = 0x64010;
    pub const aux_data: u32 = 0x64014;
    pub const chicken1: u32 = 0xC2000;
    pub const straps: u32 = 0xC2014;
    pub const pp_status: u32 = 0xC7200;
    pub const pp_control: u32 = 0xC7204;
    pub const pwm_ctl: u32 = 0xC8250;
    pub const pwm_period: u32 = 0xC8254; // (before Cannon Point: period and duty)
    pub const pwm_duty: u32 = 0xC8258;
    /// The second PWM and panel power sequencer.
    pub const second: u32 = 0x100;
};
const ENABLE: u32 = 1 << 31;
const BACKLIGHT_ENABLE: u32 = 1 << 2;

/// The chipset decides the PWM's registers, whatever the graphics.
pub const Pch = enum {
    /// Sunrise and Kaby Point: the period and duty in one register.
    spt,
    /// Cannon and Comet Point: a register each, one PWM.
    cnp,
    /// Ice, Jasper and Elkhart Lake: a second PWM where the pins are muxed so.
    icp,
    /// Tiger and Alder Point: as icp; the AUX pins' power is a plain request.
    tgp,
};

/// From the chipset's ISA bridge (00:1f.0) PCI device id. Null: not one
/// whose registers are known here.
pub fn pchOf(isa_bridge: u16) ?Pch {
    return switch (isa_bridge & 0xff80) {
        0xA100, 0x9D00, 0xA280, 0xA380 => .spt,
        0xA300, 0x9D80, 0x0280, 0x0680 => .cnp,
        0x3480, 0x3880, 0x4D80, 0x4B00 => .icp,
        0xA080, 0x4380, 0x7A80, 0x5180, 0x7A00, 0x5480 => .tgp,
        else => null,
    };
}

/// One PWM and its panel power sequencer, as read.
pub const Block = struct {
    ctl: u32 = 0,
    period: u32 = 0,
    duty: u32 = 0,
    pp_status: u32 = 0,
    pp_control: u32 = 0,
    /// The PWM's frequency (0: no period).
    hz: u32 = 0,
};

pub const Verdict = enum {
    active,
    absent,
    pwm_off,
    no_period,
    odd_frequency,
    no_duty,
    duty_over_period,
    panel_off,

    pub fn text(v: Verdict) []const u8 {
        return switch (v) {
            .active => "active",
            .absent => "no answer",
            .pwm_off => "PWM off",
            .no_period => "no period",
            .odd_frequency => "implausible frequency",
            .no_duty => "duty 0",
            .duty_over_period => "duty above the period",
            .panel_off => "panel power off or changing",
        };
    }
};

/// Whether a block is exactly what a lit panel on this PWM reads as.
pub fn judge(b: Block) Verdict {
    if (b.ctl == 0xffff_ffff or b.period == 0xffff_ffff) return .absent;
    if (b.ctl & ENABLE == 0) return .pwm_off;
    if (b.period == 0) return .no_period;
    // (fewer than 32 steps is no brightness control)
    if (b.hz < 50 or b.hz > 100_000 or b.period < 32) return .odd_frequency;
    if (b.duty == 0) return .no_duty;
    if (b.duty > b.period) return .duty_over_period;
    // (on, and no power sequence under way)
    if (b.pp_status & ENABLE == 0 or b.pp_status & (3 << 28) != 0) return .panel_off;
    return .active;
}

// ── What the firmware's tables say (for the log, and a tie) ─────────────────

pub const Table = struct {
    panel: u8,
    /// 2: the PWM of the display engine; 5: VESA's DPCD registers.
    method: u8,
    controller: u8,
    pwm_hz: u16,
    active_low: bool,
};

/// The backlight entry of the panel in a Video BIOS Table ("$VBT").
pub fn parseVbt(vbt: []const u8) ?Table {
    if (vbt.len < 48 or !std.mem.eql(u8, vbt[0..4], "$VBT")) return null;
    const at = std.mem.readInt(u32, vbt[28..32], .little);
    if (at > vbt.len or vbt.len - at < 22) return null;
    var bdb = vbt[at..];
    if (!std.mem.eql(u8, bdb[0..15], "BIOS_DATA_BLOCK")) return null;
    const version = std.mem.readInt(u16, bdb[16..18], .little);
    bdb = bdb[0..@min(bdb.len, std.mem.readInt(u16, bdb[20..22], .little))];
    if (version < 191) return null; // (no control method before)
    const options = block(bdb, 40) orelse return null;
    const lights = block(bdb, 43) orelse return null;
    if (options.len < 1 or options[0] >= 16 or lights.len < 129 or lights[0] != 6) return null;
    const panel = options[0];
    const entry = lights[1 + @as(usize, panel) * 6 ..][0..6];
    const control = lights[113 + @as(usize, panel)];
    return .{
        .panel = panel,
        .method = control & 0xf,
        .controller = control >> 4,
        .pwm_hz = std.mem.readInt(u16, entry[1..3], .little),
        .active_low = entry[0] & 4 != 0,
    };
}

fn block(bdb: []const u8, id: u8) ?[]const u8 {
    if (bdb.len < 22) return null;
    var at: usize = std.mem.readInt(u16, bdb[18..20], .little);
    if (at < 22) return null;
    while (at + 3 <= bdb.len) {
        var size: usize = std.mem.readInt(u16, bdb[at + 1 ..][0..2], .little);
        const data = at + 3;
        // (the MIPI sequences outgrew 16 bits: their size is in their data)
        if (bdb[at] == 53 and data + 5 <= bdb.len and bdb[data] >= 3)
            size = std.mem.readInt(u32, bdb[data + 1 ..][0..4], .little);
        if (size > bdb.len - data) return null;
        if (bdb[at] == id) return bdb[data..][0..size];
        at = data + size;
    }
    return null;
}

/// Where the VBT is, from the graphics OpRegion (its first 0x400 bytes, at
/// physical address `base`): address and size.
pub fn vbtPlace(region: *const [0x400]u8, base: u64) ?struct { u64, u32 } {
    if (!std.mem.eql(u8, region[0..16], "IntelGraphicsMem")) return null;
    const minor = region[22];
    const major = region[23];
    const rvda = std.mem.readInt(u64, region[0x3BA..0x3C2], .little);
    const rvds = std.mem.readInt(u32, region[0x3C2..0x3C6], .little);
    // (mailbox 3 there, and its address filled in: physical in 2.0, from the
    // region's start later)
    if (major >= 2 and region[0x58] & 4 != 0 and rvda != 0 and rvds != 0 and rvds <= 1 << 20) {
        if (major == 2 and minor == 0) return .{ rvda, rvds };
        if (rvda > 1 << 30) return null;
        return .{ base + rvda, rvds };
    }
    return .{ base + 0x400, 0x1800 };
}

// ── The panel's own registers (DPCD) ────────────────────────────────────────

pub const AuxError = error{ NoPower, Busy, Timeout, Receive, Refused, BadReply };

/// What the panel says about its backlight.
pub const Panel = struct {
    /// 0x700..0x704: eDP version, capabilities.
    caps: [5]u8 = @splat(0),
    /// 0x720..0x724: control, mode, level (high, low), bits.
    now: [5]u8 = @splat(0),
    /// 0x340..0x344: Intel's own interface (all 0 where it is not enabled).
    intel: [5]u8 = @splat(0),

    pub const Mode = enum { pin, preset, dpcd, product, nits };

    /// What sets the level now.
    pub fn mode(p: Panel) Mode {
        if (p.intel[0] != 0 and p.intel[1] & 0x10 != 0 and p.intel[4] & 0x10 != 0) return .nits;
        // (a panel that cannot adjust its backlight itself follows the pin)
        if (p.caps[1] & 1 == 0) return .pin;
        return switch (p.now[1] & 3) {
            0 => .pin,
            1 => .preset,
            2 => if (p.caps[2] & 2 != 0) .dpcd else .preset,
            else => .product,
        };
    }

    /// The largest level (0: not a usable one).
    pub fn max(p: Panel) u32 {
        if (p.caps[2] & 4 == 0) return 0xff; // (one byte: the high one)
        const bits = p.now[4] & 0x1f;
        if (bits < 5 or bits > 16) return 0;
        return (@as(u32, 1) << @intCast(bits)) - 1;
    }

    pub fn level(p: Panel) u32 {
        if (p.caps[2] & 4 == 0) return p.now[2];
        return (@as(u32, p.now[2]) << 8) | p.now[3];
    }
};

pub const Source = enum { none, pwm, aux };

/// The dimmest a level goes, in percent: never a dark screen.
pub const floor_percent = 5;

pub fn Backlight(comptime Io: type) type {
    return struct {
        const Self = @This();
        io: *Io,
        pch: Pch,

        source: Source = .none,
        /// Which PWM and power sequencer (0 or 1).
        controller: u8 = 0,
        max: u32 = 0,
        level: u32 = 0,
        /// The firmware's level, put back before a restart.
        first: u32 = 0,
        dark: bool = false,
        /// How sleep turns the light off.
        off_by: enum { enable_pin, panel_bit, level } = .level,

        // What `probe` read, for the log.
        blocks: [2]Block = @splat(.{}),
        block_count: u8 = 0,
        panel: ?Panel = null,
        panel_error: ?AuxError = null,
        aux_status: u32 = 0,

        fn rd(d: *Self, reg: u32) u32 {
            return d.io.read32(reg);
        }
        fn wr(d: *Self, reg: u32, v: u32) void {
            d.io.write32(reg, v);
        }
        fn at(d: *const Self, reg: u32) u32 {
            return reg + Reg.second * @as(u32, d.controller);
        }

        /// The PWM's clock: 24 MHz, or 19.2 MHz where the strap says so.
        fn clock(d: *Self) u32 {
            if (d.pch == .spt) return 24_000_000 / @as(u32, if (d.rd(Reg.chicken1) & 1 != 0) 128 else 16);
            return if (d.rd(Reg.straps) & (1 << 8) != 0) 24_000_000 else 19_200_000;
        }

        fn readBlock(d: *Self, n: u32) Block {
            const o = n * Reg.second;
            var b: Block = .{
                .ctl = d.rd(Reg.pwm_ctl + o),
                .period = d.rd(Reg.pwm_period + o),
                .pp_status = d.rd(Reg.pp_status + o),
                .pp_control = d.rd(Reg.pp_control + o),
            };
            if (d.pch == .spt and b.period != 0xffff_ffff) {
                b.duty = b.period & 0xffff;
                b.period >>= 16;
            } else b.duty = d.rd(Reg.pwm_duty + o);
            if (b.period != 0) b.hz = d.clock() / b.period;
            return b;
        }

        /// Find what drives the panel's light, and take it over when it is
        /// clear. Reads only (AUX requests are reads too).
        pub fn probe(d: *Self, table: ?Table) Source {
            d.block_count = 1;
            // (the second PWM's pins belong to it only when muxed so)
            if ((d.pch == .icp or d.pch == .tgp) and d.rd(Reg.chicken1) & 4 != 0) d.block_count = 2;
            for (0..d.block_count) |n| d.blocks[n] = d.readBlock(@intCast(n));

            // The panel is on port A when that port runs.
            const port = d.rd(Reg.ddi_a);
            if (port != 0xffff_ffff and port & ENABLE != 0) {
                if (d.readPanel()) |p| d.panel = p else |e| d.panel_error = e;
            }
            if (d.panel) |p| switch (p.mode()) {
                .pin => {},
                .dpcd => return d.takeAux(p),
                .preset, .product, .nits => return .none,
            };
            var found: ?u8 = null;
            for (d.blocks[0..d.block_count], 0..) |b, n| {
                if (judge(b) != .active) continue;
                if (found != null) {
                    // Both run: only the firmware's table can say.
                    const t = table orelse return .none;
                    if (t.controller >= 2) return .none;
                    found = t.controller;
                } else found = @intCast(n);
            }
            d.controller = found orelse return .none;
            const b = d.blocks[d.controller];
            d.source = .pwm;
            d.max = b.period;
            d.level = b.duty;
            d.first = b.duty;
            d.off_by = if (b.pp_control & BACKLIGHT_ENABLE != 0) .enable_pin else .level;
            return .pwm;
        }

        fn takeAux(d: *Self, p: Panel) Source {
            const max = p.max();
            const level = p.level();
            if (max == 0 or level == 0 or level > max) return .none;
            d.source = .aux;
            d.max = max;
            d.level = level;
            d.first = level;
            const pin = d.blocks[0].pp_control;
            d.off_by = if (p.caps[1] & 2 != 0 and pin != 0xffff_ffff and pin & BACKLIGHT_ENABLE != 0)
                .enable_pin
            else if (p.caps[1] & 4 != 0 and p.now[0] & 1 != 0)
                .panel_bit
            else
                .level;
            return .aux;
        }

        /// 0..1, or null when it is not driven here.
        pub fn get(d: *const Self) ?f32 {
            if (d.source == .none) return null;
            return @as(f32, @floatFromInt(d.level)) / @as(f32, @floatFromInt(d.max));
        }

        pub fn floor(d: *const Self) u32 {
            return @max((d.max * floor_percent + 99) / 100, 1);
        }

        /// Set the level (asleep: kept for the wake). False when the
        /// hardware did not take it.
        pub fn set(d: *Self, v: f32) bool {
            if (d.source == .none or std.math.isNan(v)) return false;
            const want: u32 = @intFromFloat(@round(std.math.clamp(v, 0, 1) * @as(f32, @floatFromInt(d.max))));
            const level = std.math.clamp(want, d.floor(), d.max);
            if (!d.dark and !d.writeLevel(level)) return false;
            d.level = level;
            return true;
        }

        /// The light off (true) for sleep, or back at its level. False when
        /// the hardware did not follow: call it again.
        pub fn sleep(d: *Self, off: bool) bool {
            if (d.source == .none) return true;
            if (off) {
                d.dark = true; // (first: a wake must undo half a sleep too)
                return switch (d.off_by) {
                    .enable_pin => d.setPin(false),
                    .panel_bit => d.setPanelBit(false),
                    // (AUX with no switch: the floor, over a black picture)
                    .level => d.writeLevel(if (d.source == .pwm) 0 else d.floor()),
                };
            }
            if (!d.dark) return true;
            // (the level first, then the light, as Intel's sequence has it)
            const level_ok = d.writeLevel(d.level);
            const on = switch (d.off_by) {
                .enable_pin => d.setPin(true),
                .panel_bit => d.setPanelBit(true),
                .level => true,
            };
            d.dark = !(level_ok and on);
            return !d.dark;
        }

        /// Before a restart: lit, at the firmware's own level.
        pub fn giveBack(d: *Self) void {
            if (d.source == .none) return;
            d.level = @max(d.first, d.floor());
            d.dark = true;
            _ = d.sleep(false);
        }

        fn setPin(d: *Self, on: bool) bool {
            const reg = d.at(Reg.pp_control);
            const v = d.rd(reg);
            if (v == 0xffff_ffff) return false;
            const want = if (on) v | BACKLIGHT_ENABLE else v & ~BACKLIGHT_ENABLE;
            d.wr(reg, want);
            return d.rd(reg) == want;
        }

        fn setPanelBit(d: *Self, on: bool) bool {
            const p = d.panel orelse return false;
            d.dpcdWrite(0x720, &.{if (on) p.now[0] | 1 else p.now[0] & ~@as(u8, 1)}) catch return false;
            return true;
        }

        fn writeLevel(d: *Self, v: u32) bool {
            if (d.source == .aux) {
                if (d.panel.?.caps[2] & 4 == 0) {
                    d.dpcdWrite(0x722, &.{@truncate(v)}) catch return false;
                } else d.dpcdWrite(0x722, &.{ @truncate(v >> 8), @truncate(v) }) catch return false;
                return true;
            }
            // Still the PWM taken over: someone else's settings stay theirs.
            const ctl = d.rd(d.at(Reg.pwm_ctl));
            const period = d.rd(d.at(Reg.pwm_period));
            if (ctl == 0xffff_ffff or ctl & ENABLE == 0) return false;
            if (d.pch == .spt) {
                if (period >> 16 != d.max) return false;
                const both = (d.max << 16) | v;
                d.wr(d.at(Reg.pwm_period), both);
                return d.rd(d.at(Reg.pwm_period)) == both;
            }
            if (period != d.max) return false;
            d.wr(d.at(Reg.pwm_duty), v);
            return d.rd(d.at(Reg.pwm_duty)) == v;
        }

        // ── AUX ─────────────────────────────────────────────────────────────

        fn readPanel(d: *Self) AuxError!Panel {
            var p: Panel = .{};
            try d.dpcdRead(0x700, &p.caps);
            try d.dpcdRead(0x720, &p.now);
            // (a panel without it may refuse)
            d.dpcdRead(0x340, &p.intel) catch {
                p.intel = @splat(0);
            };
            return p;
        }

        pub fn dpcdRead(d: *Self, address: u20, out: []u8) AuxError!void {
            var reply: [20]u8 = undefined;
            const n = try d.request(9, address, &.{}, out.len, &reply);
            if (n != out.len + 1) return error.BadReply;
            @memcpy(out, reply[1..][0..out.len]);
        }

        pub fn dpcdWrite(d: *Self, address: u20, bytes: []const u8) AuxError!void {
            var reply: [20]u8 = undefined;
            _ = try d.request(8, address, bytes, bytes.len, &reply);
        }

        /// One native request, with the retries a panel may need.
        fn request(d: *Self, command: u8, address: u20, data: []const u8, size: usize, reply: *[20]u8) AuxError!usize {
            const ours = try d.powerAux();
            defer if (ours) d.wr(Reg.aux_well, d.rd(Reg.aux_well) & ~@as(u32, 2));
            var message: [20]u8 = @splat(0);
            message[0] = (command << 4) | @as(u8, @intCast(address >> 16));
            message[1] = @truncate(address >> 8);
            message[2] = @truncate(address);
            message[3] = @intCast(size - 1);
            @memcpy(message[4..][0..data.len], data);
            var last: AuxError = error.Timeout;
            for (0..5) |_| {
                const n = d.transfer(message[0 .. 4 + data.len], reply) catch |e| {
                    last = e;
                    if (e == error.Busy) return e;
                    d.wait(400);
                    continue;
                };
                switch (reply[0] >> 4) {
                    0 => return n,
                    2 => { // (defer: ask again)
                        last = error.Refused;
                        d.wait(500);
                    },
                    else => return error.Refused,
                }
            }
            return last;
        }

        /// The AUX pins powered. True when this asked for it.
        fn powerAux(d: *Self) AuxError!bool {
            if (d.pch != .icp and d.pch != .tgp) return false; // (always on)
            const v = d.rd(Reg.aux_well);
            if (v == 0xffff_ffff) return error.NoPower;
            if (v & 1 != 0) return false;
            // (Ice Lake's needs its port set up as well: not done here)
            if (d.pch == .icp or v & 2 != 0) return error.NoPower;
            d.wr(Reg.aux_well, v | 2);
            const end = d.io.nowUs() + 1000;
            while (d.rd(Reg.aux_well) & 1 == 0) {
                if (d.io.nowUs() >= end) {
                    d.wr(Reg.aux_well, v);
                    return error.NoPower;
                }
                d.io.relax();
            }
            return true;
        }

        fn wait(d: *Self, us: u64) void {
            const end = d.io.nowUs() + us;
            while (d.io.nowUs() < end) d.io.relax();
        }

        /// The channel idle within `us`; its status.
        fn settled(d: *Self, us: u64) ?u32 {
            const end = d.io.nowUs() + us;
            while (true) {
                const s = d.rd(Reg.aux_ctl);
                if (s & ENABLE == 0) return s;
                if (d.io.nowUs() >= end) {
                    d.aux_status = s;
                    return null;
                }
                d.io.relax();
            }
        }

        const DONE: u32 = 1 << 30;
        const TIMED_OUT: u32 = 1 << 28;
        const RECEIVE_ERROR: u32 = 1 << 25;

        fn transfer(d: *Self, message: []const u8, reply: *[20]u8) AuxError!usize {
            _ = d.settled(5000) orelse return error.Busy;
            var i: usize = 0;
            while (i < message.len) : (i += 4) {
                var word: [4]u8 = @splat(0);
                const n = @min(4, message.len - i);
                @memcpy(word[0..n], message[i..][0..n]);
                d.wr(Reg.aux_data + @as(u32, @intCast(i)), std.mem.readInt(u32, &word, .big));
            }
            // The longest time-out, 32 sync pulses, 8 for a fast wake (PRM:
            // the field is always 7); the old results cleared.
            const size: u32 = @intCast(message.len);
            d.wr(Reg.aux_ctl, ENABLE | DONE | TIMED_OUT | RECEIVE_ERROR | (3 << 26) | (size << 20) | (7 << 5) | 31);
            const s = d.settled(10_000) orelse return error.Busy;
            d.aux_status = s;
            d.wr(Reg.aux_ctl, (s & ~ENABLE) | DONE | TIMED_OUT | RECEIVE_ERROR);
            if (s & TIMED_OUT != 0) return error.Timeout;
            if (s & RECEIVE_ERROR != 0) return error.Receive;
            if (s & DONE == 0) return error.Timeout;
            const got = (s >> 20) & 0x1f;
            if (got == 0 or got > 20) return error.BadReply;
            i = 0;
            while (i < got) : (i += 4) {
                var word: [4]u8 = undefined;
                std.mem.writeInt(u32, &word, d.rd(Reg.aux_data + @as(u32, @intCast(i))), .big);
                const n = @min(4, got - i);
                @memcpy(reply[i..][0..n], word[0..n]);
            }
            return got;
        }
    };
}

test {
    _ = @import("intel_backlight_test.sig");
}
