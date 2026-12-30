//! Codecs that answer as the specification says, for the driver's tests.
//! The widgets, pins, connections and amplifiers are those that ALSA printed
//! for real machines: an HP Envy 15 (ALC290, subsystem 103c:228a) and an
//! ASUS (ALC294, 1043:1a61); the UX425EA is the ALC294 with the one pin that
//! machine's own log shows. The fake follows the sound itself: a pin is
//! heard only with every amplifier, switch and power state on its way right.

pub const W = struct {
    nid: u8,
    caps: u32,
    conns: []const u16 = &.{},
    long: bool = false,
    pin: u32 = 0,
    config: u32 = 0,
    in_amp: u32 = 0,
    out_amp: u32 = 0,
};

pub const State = struct {
    select: u8 = 0,
    control: u8 = 0,
    eapd: u8 = 0,
    power: u8 = 3,
    stream: u8 = 0,
    format: u16 = 0,
    in: [16]u8 = [_]u8{0x80} ** 16,
    out: u8 = 0x80,
    plugged: bool = false,
};

pub const Fake = struct {
    vendor: u32,
    subsystem: u32 = 0x103C_228A,
    widgets: []const W,
    group_type: u32 = 1,
    group_in: u32 = 0,
    group_out: u32 = 0,
    s: [128]State = [_]State{.{}} ** 128,
    coef_index: u16 = 0,
    coef: [256]u16 = [_]u16{0} ** 256,
    /// Set a coefficient does nothing.
    coef_stuck: bool = false,
    /// Answers left before it falls silent.
    answers: usize = 1 << 40,
    asked: usize = 0,
    /// A verb no codec should get (unknown node, bad index).
    wrong: usize = 0,
    slept: u64 = 0,
    /// Reads of the group's power state until it is there.
    wake: u32 = 3,
    mute_node: u8 = 0,

    pub fn find(f: *const Fake, nid: u32) ?*const W {
        for (f.widgets) |*w| if (w.nid == nid) return w;
        return null;
    }

    pub fn command(f: *Fake, nid: u32, verb: u32) ?u32 {
        f.asked += 1;
        if (f.answers == 0) return null;
        f.answers -= 1;
        if (f.mute_node != 0 and nid == f.mute_node) return null;
        const id12 = verb >> 8;
        const arg: u8 = @truncate(verb);
        if (nid == 0) return switch (verb) {
            0xF0000 => f.vendor,
            0xF0004 => 0x0001_0001,
            else => 0,
        };
        if (nid == 1) {
            if (id12 == 0x705) f.s[1].power = arg & 0xF;
            return switch (verb) {
                0xF0005 => f.group_type,
                0xF0004 => 0x0002_0000 | @as(u32, 0x7E),
                0xF000D => f.group_in,
                0xF0012 => f.group_out,
                0xF2000 => f.subsystem,
                0xF0500 => blk: {
                    if (f.wake > 0) {
                        f.wake -= 1;
                        break :blk 0x30 | @as(u32, f.s[1].power);
                    }
                    break :blk @as(u32, f.s[1].power) * 0x11;
                },
                else => 0,
            };
        }
        const w = f.find(nid) orelse {
            // (a node that is not there says it is a vendor's own, as 0)
            if (verb != 0xF0009) f.wrong += 1;
            return 0xF0_0000;
        };
        const s = &f.s[nid];
        switch (id12) {
            0xF00 => return switch (arg) {
                0x09 => w.caps,
                0x0C => w.pin,
                0x0D => w.in_amp,
                0x12 => w.out_amp,
                0x0E => @as(u32, @intCast(w.conns.len)) | @as(u32, if (w.long) 0x80 else 0),
                else => 0,
            },
            0xF02 => {
                const per: u8 = if (w.long) 2 else 4;
                if (arg % per != 0 or arg >= w.conns.len) f.wrong += 1;
                var v: u32 = 0;
                for (0..per) |k| {
                    if (arg + k < w.conns.len) v |= @as(u32, w.conns[arg + k]) << @intCast(k * (32 / @as(usize, per)));
                }
                return v;
            },
            0xF1C => return w.config,
            0xF09 => return if (s.plugged) 0x8000_0000 else 0,
            0x701 => {
                if (arg >= w.conns.len or w.conns.len < 2 or w.caps >> 20 == 2) f.wrong += 1;
                s.select = arg;
            },
            0x705 => s.power = arg,
            0x706 => s.stream = arg,
            0x707 => s.control = arg,
            0x70C => {
                if (w.pin & (1 << 16) == 0) f.wrong += 1;
                s.eapd = arg;
            },
            else => switch (verb >> 16) {
                0x2 => s.format = @truncate(verb),
                0x3 => {
                    const i: usize = (verb >> 8) & 0xF;
                    if (verb & 0x3000 != 0x3000) f.wrong += 1;
                    if (verb & 0x4000 != 0) {
                        if (w.caps & 2 == 0) f.wrong += 1;
                        s.in[i] = arg;
                    }
                    if (verb & 0x8000 != 0) {
                        if (w.caps & 4 == 0) f.wrong += 1;
                        s.out = arg;
                    }
                },
                0x5 => f.coef_index = @truncate(verb),
                0x4 => {
                    if (!f.coef_stuck) f.coef[f.coef_index & 0xFF] = @truncate(verb);
                    f.coef_index += 1;
                },
                0xC => {
                    f.coef_index += 1;
                    return f.coef[(f.coef_index - 1) & 0xFF];
                },
                else => f.wrong += 1,
            },
        }
        return 0;
    }

    fn caps(f: *const Fake, w: *const W, in: bool) u32 {
        if (w.caps & 8 == 0) return if (in) f.group_in else f.group_out;
        return if (in) w.in_amp else w.out_amp;
    }
    fn zeroDb(f: *const Fake, w: *const W, in: bool, i: usize) bool {
        if (w.caps & @as(u32, if (in) 2 else 4) == 0) return true;
        const v = if (in) f.s[w.nid].in[i] else f.s[w.nid].out;
        return v == f.caps(w, in) & 0x7F;
    }
    /// Is widget `nid` passing on the sound of `source`?
    fn carries(f: *const Fake, nid: u32, source: u32, depth: u32) bool {
        const w = f.find(nid) orelse return false;
        const s = &f.s[nid];
        if (depth == 0 or (w.caps & (1 << 10) != 0 and s.power != 0)) return false;
        if (nid == source) return true;
        const kind = w.caps >> 20;
        for (w.conns, 0..) |c, i| {
            if (kind == 2) {
                if (w.caps & 2 != 0 and s.in[i] & 0x80 != 0) continue;
            } else if (i != s.select) continue;
            const amp_in = kind == 2 or kind == 3 or kind == 1;
            if ((!amp_in or f.zeroDb(w, true, if (kind == 1) s.select else i)) and
                (kind == 4 or f.zeroDb(w, false, 0)) and f.carries(c & 0x7F, source, depth - 1)) return true;
        }
        return false;
    }
    fn dacPlays(f: *const Fake, nid: u32) bool {
        const s = &f.s[nid];
        return s.stream == 0x10 and s.format == 0x11 and f.zeroDb(f.find(nid).?, false, 0);
    }
    /// Does the stream come out of pin `nid`?
    pub fn heard(f: *const Fake, nid: u8) bool {
        const w = f.find(nid).?;
        const s = &f.s[nid];
        if (f.s[1].power != 0 or s.control & 0x40 == 0 or !f.zeroDb(w, false, 0)) return false;
        if (w.pin & (1 << 16) != 0 and s.eapd & 2 == 0) return false;
        for (f.widgets) |*d| {
            if (d.caps >> 20 == 0 and f.dacPlays(d.nid) and f.carries(nid, d.nid, 8)) return true;
        }
        return false;
    }
    /// Does pin `nid` reach the capture stream?
    pub fn hears(f: *const Fake, nid: u8) bool {
        const s = &f.s[nid];
        if (s.control & 0x20 == 0 or !f.zeroDb(f.find(nid).?, true, 0)) return false;
        for (f.widgets) |*a| {
            if (a.caps >> 20 == 1 and f.s[a.nid].stream == 0x20 and f.s[a.nid].format == 0x11 and f.carries(a.nid, nid, 8)) return true;
        }
        return false;
    }
};

pub const Link = struct {
    f: *Fake,
    pub fn command(l: Link, nid: u32, verb: u32) ?u32 {
        return l.f.command(nid, verb);
    }
    pub fn delayUs(l: Link, us: u64) void {
        l.f.slept += us;
    }
};

const DAC_AMP = 0x0002_5757;
const ADC_AMP = 0x8002_3F17;
const MUTE_ONLY = 0x8000_0000;
const BOOST = 0x002F_0300;
pub const UNUSED = 0x4111_11F0;

/// HP Envy 15, ALC290 (hda-emu's collection, ccert-201404-14927).
pub const ENVY = [_]W{
    .{ .nid = 0x02, .caps = 0x41D, .out_amp = DAC_AMP },
    .{ .nid = 0x03, .caps = 0x41D, .out_amp = DAC_AMP },
    .{ .nid = 0x06, .caps = 0x611 },
    .{ .nid = 0x08, .caps = 0x10051B, .in_amp = ADC_AMP, .conns = &.{0x23} },
    .{ .nid = 0x09, .caps = 0x10051B, .in_amp = ADC_AMP, .conns = &.{0x22} },
    .{ .nid = 0x0B, .caps = 0x20010B, .in_amp = 0x8005_1F17, .conns = &.{ 0x18, 0x19, 0x1A, 0x1B, 0x1D } },
    .{ .nid = 0x0C, .caps = 0x20010B, .in_amp = MUTE_ONLY, .conns = &.{ 0x02, 0x0B } },
    .{ .nid = 0x0D, .caps = 0x20010B, .in_amp = MUTE_ONLY, .conns = &.{ 0x03, 0x0B } },
    .{ .nid = 0x0F, .caps = 0x20010A, .in_amp = MUTE_ONLY, .conns = &.{ 0x02, 0x03 } },
    .{ .nid = 0x12, .caps = 0x40040B, .in_amp = BOOST, .pin = 0x20, .config = 0x99A3_0130 },
    .{ .nid = 0x13, .caps = 0x40040B, .in_amp = BOOST, .pin = 0x20, .config = 0x4000_0000 },
    .{ .nid = 0x14, .caps = 0x40058D, .out_amp = MUTE_ONLY, .pin = 0x1_0010, .config = 0x9017_0110, .conns = &.{ 0x0C, 0x0D } },
    .{ .nid = 0x15, .caps = 0x40058D, .out_amp = MUTE_ONLY, .pin = 0x1_001C, .config = 0x0421_101F, .conns = &.{ 0x0C, 0x0D } },
    .{ .nid = 0x16, .caps = 0x40058D, .out_amp = MUTE_ONLY, .pin = 0x1_0014, .config = UNUSED, .conns = &.{ 0x0C, 0x0D } },
    .{ .nid = 0x17, .caps = 0x40050C, .out_amp = MUTE_ONLY, .pin = 0x10, .config = UNUSED, .conns = &.{0x0F} },
    .{ .nid = 0x18, .caps = 0x40058F, .in_amp = BOOST, .out_amp = MUTE_ONLY, .pin = 0x3734, .config = UNUSED, .conns = &.{ 0x0C, 0x0D } },
    .{ .nid = 0x19, .caps = 0x40048B, .in_amp = BOOST, .pin = 0x24, .config = UNUSED },
    .{ .nid = 0x1A, .caps = 0x40058F, .in_amp = BOOST, .out_amp = MUTE_ONLY, .pin = 0x373C, .config = 0x04A1_1020, .conns = &.{ 0x0C, 0x0D } },
    .{ .nid = 0x1B, .caps = 0x40058F, .in_amp = BOOST, .out_amp = MUTE_ONLY, .pin = 0x3734, .config = UNUSED, .conns = &.{ 0x0C, 0x0D } },
    .{ .nid = 0x1D, .caps = 0x400400, .pin = 0x20, .config = 0x4075_812D },
    .{ .nid = 0x1E, .caps = 0x400781, .pin = 0x14, .config = UNUSED, .conns = &.{0x06} },
    .{ .nid = 0x20, .caps = 0xF00040 },
    .{ .nid = 0x22, .caps = 0x300101, .conns = &.{ 0x18, 0x19, 0x1A, 0x1B, 0x1D, 0x0B, 0x12, 0x13 } },
    .{ .nid = 0x23, .caps = 0x300101, .conns = &.{ 0x18, 0x19, 0x1A, 0x1B, 0x1D, 0x0B } },
};

/// An ALC294's analogue half, with this machine's pins.
pub fn alc294(comptime mic: u32, comptime headphone: u32) [15]W {
    return .{
        .{ .nid = 0x02, .caps = 0x41D, .out_amp = DAC_AMP },
        .{ .nid = 0x03, .caps = 0x41D, .out_amp = DAC_AMP },
        .{ .nid = 0x06, .caps = 0x411 },
        .{ .nid = 0x07, .caps = 0x10051B, .in_amp = ADC_AMP, .conns = &.{0x24} },
        .{ .nid = 0x08, .caps = 0x10051B, .in_amp = ADC_AMP, .conns = &.{0x23} },
        .{ .nid = 0x09, .caps = 0x10051B, .in_amp = ADC_AMP, .conns = &.{0x22} },
        .{ .nid = 0x12, .caps = 0x40040B, .in_amp = 0x0027_0300, .pin = 0x20, .config = mic },
        .{ .nid = 0x14, .caps = 0x40058D, .out_amp = MUTE_ONLY, .pin = 0x1_0010, .config = UNUSED, .conns = &.{0x02} },
        .{ .nid = 0x17, .caps = 0x40058D, .out_amp = MUTE_ONLY, .pin = 0x1_001C, .config = 0x9017_0110, .conns = &.{ 0x02, 0x03, 0x06 } },
        .{ .nid = 0x19, .caps = 0x40048B, .in_amp = 0x0027_0300, .pin = 0x3724, .config = UNUSED },
        .{ .nid = 0x20, .caps = 0xF00040 },
        .{ .nid = 0x21, .caps = 0x40058D, .out_amp = MUTE_ONLY, .pin = 0x1_001C, .config = headphone, .conns = &.{ 0x02, 0x03 } },
        .{ .nid = 0x22, .caps = 0x300101, .conns = &.{ 0x19, 0x1A, 0x1B, 0x12 } },
        .{ .nid = 0x23, .caps = 0x300101, .conns = &.{ 0x19, 0x1A, 0x1B, 0x13 } },
        .{ .nid = 0x24, .caps = 0x300101, .conns = &.{ 0x12, 0x13, 0x18 } },
    };
}

pub fn envy() Fake {
    var f: Fake = .{ .vendor = 0x10EC_0290, .widgets = &ENVY };
    f.coef[4] = 0x8A09;
    f.coef[5] = 0x1234;
    return f;
}

/// A desktop: line out behind, headphones in front, line in.
pub const DESKTOP = [_]W{
    .{ .nid = 0x02, .caps = 0x15 },
    .{ .nid = 0x04, .caps = 0x100113, .conns = &.{0x05} },
    .{ .nid = 0x05, .caps = 0x400001, .pin = 0x20, .config = 0x0181_3021 },
    .{ .nid = 0x14, .caps = 0x400101, .pin = 0x14, .config = 0x0101_4010, .conns = &.{0x02} },
    .{ .nid = 0x15, .caps = 0x400101, .pin = 0x1C, .config = 0x0221_4020, .conns = &.{0x02} },
};
