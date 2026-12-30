//! An HD Audio codec: which widgets it has, the way from a converter to each
//! speaker, headphone and microphone pin, the amplifiers on that way, and
//! what is plugged in. From the High Definition Audio specification 1.0a,
//! chapter 7. Realtek's external amplifier coefficients, which no document
//! describes, are facts read from Linux's sound/hda/codecs/realtek.
//!
//! `Link` carries the commands: command(nid, verb) ?u32, the 20-bit verb
//! with its payload, null when nothing answered; and delayUs(us). The
//! memory is this struct's. Every wait is bounded, and a codec that stops
//! answering is asked no more.

const std = @import("std");

pub const WIDGETS = 128; // (a node ID has seven bits)
const CONNECTIONS = 24;
const DEPTH = 5;
pub const ROUTES = 8;
/// Commands in a row with no answer before the codec is given up.
const SILENCE = 6;

pub const Kind = enum(u4) { output = 0, input = 1, mixer = 2, selector = 3, pin = 4, power = 5, knob = 6, beep = 7, vendor = 15, _ };

/// What a pin is wired to (Configuration Default, 7.3.3.31).
pub const Pin = struct {
    config: u32,
    pub const Device = enum { speaker, headphone, line_out, line_in, microphone, other };

    pub fn device(p: Pin) Device {
        return switch ((p.config >> 20) & 0xF) {
            0x0 => .line_out,
            0x1 => .speaker,
            0x2 => .headphone,
            0x8 => .line_in,
            0xA => .microphone,
            else => .other,
        };
    }
    /// Port Connectivity: 0 a jack, 1 nothing, 2 a fixed device, 3 both.
    pub fn wired(p: Pin) bool {
        return p.config >> 30 != 1;
    }
    pub fn fixed(p: Pin) bool {
        return p.config >> 30 == 2;
    }
    /// Misc bit 0: the board has no switch in this jack, whatever the codec
    /// says.
    pub fn noSwitch(p: Pin) bool {
        return p.config & 0x100 != 0;
    }
};

const Widget = struct {
    caps: u32 = 0,
    kind: Kind = .vendor,
    there: bool = false,
    config: u32 = 0x4000_0000,
    pin_caps: u32 = 0,
    conns: [CONNECTIONS]u8 = undefined,
    n: u8 = 0,

    fn inAmp(w: Widget) bool {
        return w.caps & (1 << 1) != 0;
    }
    fn outAmp(w: Widget) bool {
        return w.caps & (1 << 2) != 0;
    }
    fn digital(w: Widget) bool {
        return w.caps & (1 << 9) != 0;
    }
};

/// Pin Capabilities (7.3.4.9).
const PRESENCE = 1 << 2;
const HP_DRIVE = 1 << 3;
const OUT = 1 << 4;
const IN = 1 << 5;
const VREF_50 = 1 << 9;
const VREF_80 = 1 << 12;
const EAPD = 1 << 16;

pub const Output = struct { pin: u8, dac: u8, device: Pin.Device, fixed: bool, detect: bool };
pub const Input = struct { pin: u8, adc: u8, device: Pin.Device, fixed: bool, detect: bool };

/// Realtek codecs switch the speakers' external amplifier themselves until
/// this bit is cleared; then the EAPD verb does.
const Amplifier = struct { vendor: u32, index: u8, bit: u16, name: []const u8 };
const AMPLIFIERS = [_]Amplifier{
    .{ .vendor = 0x10EC_0280, .index = 0x04, .bit = 0x8000, .name = "ALC280" },
    .{ .vendor = 0x10EC_0284, .index = 0x04, .bit = 0x8000, .name = "ALC284" },
    .{ .vendor = 0x10EC_0290, .index = 0x04, .bit = 0x8000, .name = "ALC290" },
    .{ .vendor = 0x10EC_0292, .index = 0x04, .bit = 0x8000, .name = "ALC292" },
    .{ .vendor = 0x10EC_0294, .index = 0x10, .bit = 0x8000, .name = "ALC294" },
};
const REALTEK_VENDOR_NODE = 0x20;

pub const Fix = struct {
    name: []const u8,
    index: u8,
    before: u16 = 0,
    after: u16 = 0,
    result: enum { done, read_failed, write_failed, readback_failed } = .done,
};

/// What `poll` saw change.
pub const Change = struct { headphones: ?bool = null, microphone: ?Input = null };

pub fn Codec(comptime Link: type) type {
    return struct {
        link: Link,
        vendor: u32 = 0,
        subsystem: u32 = 0,
        group: u8 = 0,
        widgets: [WIDGETS]Widget = [_]Widget{.{}} ** WIDGETS,
        /// The function group's amplifiers, for widgets with none of their own.
        group_amp: [2]u32 = .{ 0, 0 },
        outputs: [ROUTES]Output = undefined,
        n_outputs: usize = 0,
        inputs: [ROUTES]Input = undefined,
        n_inputs: usize = 0,
        /// The input that is connected now.
        listening: ?usize = null,
        fix: ?Fix = null,
        headphones_in: bool = false,
        silent: u8 = 0,
        /// The last sample of the jacks, one bit each, seen once.
        sample: u32 = 0,
        settled: u32 = 0,
        capture: Capture = .{},

        const Self = @This();
        const Capture = struct { stream: u4 = 0, format: u16 = 0 };

        pub fn command(s: *Self, nid: u32, verb: u32) ?u32 {
            if (s.silent >= SILENCE) return null;
            if (s.link.command(nid, verb)) |v| {
                s.silent = 0;
                return v;
            }
            s.silent += 1;
            return null;
        }

        fn param(s: *Self, nid: u32, id: u8) u32 {
            return s.command(nid, 0xF0000 | @as(u32, id)) orelse 0;
        }

        fn set(s: *Self, nid: u32, verb: u12, payload: u8) void {
            _ = s.command(nid, (@as(u32, verb) << 8) | payload);
        }

        /// The verbs of four bits with sixteen of payload.
        fn set16(s: *Self, nid: u32, verb: u4, payload: u16) void {
            _ = s.command(nid, (@as(u32, verb) << 16) | payload);
        }

        /// Read the codec's graph. False: no audio in it.
        pub fn open(s: *Self) bool {
            const link = s.link;
            s.* = .{ .link = link };
            s.vendor = s.command(0, 0xF0000) orelse return false;
            if (s.vendor == 0 or s.vendor == 0xFFFF_FFFF) return false;
            const groups = s.param(0, 0x04);
            const first_group = (groups >> 16) & 0xFF;
            for (0..@min(groups & 0xFF, WIDGETS)) |i| {
                const g = first_group + i;
                if (g >= WIDGETS) break;
                if (s.param(@intCast(g), 0x05) & 0x7F == 1) {
                    s.group = @intCast(g);
                    break;
                }
            }
            if (s.group == 0) return false;
            s.set(s.group, 0x705, 0); // D0
            // PS-Act says when it is there; a codec that never says so is
            // tried all the same (7.3.3.10: up to 10 ms from D3).
            for (0..20) |_| {
                const state = s.command(s.group, 0xF0500) orelse break;
                if (state & 0xF0 == 0) break;
                s.link.delayUs(1000);
            }
            s.subsystem = s.command(s.group, 0xF2000) orelse 0;
            s.group_amp = .{ s.param(s.group, 0x0D), s.param(s.group, 0x12) };
            const nodes = s.param(s.group, 0x04);
            const first = (nodes >> 16) & 0xFF;
            for (first..@min(first + (nodes & 0xFF), WIDGETS)) |nid| s.readWidget(@intCast(nid));
            return s.silent < SILENCE;
        }

        fn readWidget(s: *Self, nid: u8) void {
            const w = &s.widgets[nid];
            w.caps = s.command(nid, 0xF0009) orelse return;
            w.kind = @enumFromInt((w.caps >> 20) & 0xF);
            w.there = true;
            if (w.caps & (1 << 10) != 0) s.set(nid, 0x705, 0); // D0
            if (w.kind == .pin) {
                w.pin_caps = s.param(nid, 0x0C);
                // (no answer: treated as wired to nothing)
                w.config = s.command(nid, 0xF1C00) orelse 0x4000_0000;
            }
            if (w.caps & (1 << 8) != 0) s.readConnections(nid);
        }

        fn readConnections(s: *Self, nid: u8) void {
            const w = &s.widgets[nid];
            const length = s.param(nid, 0x0E);
            const long = length & 0x80 != 0;
            const n = length & 0x7F;
            const each: u5 = if (long) 16 else 8;
            const per: u32 = if (long) 2 else 4;
            var previous: u32 = 0;
            var i: u32 = 0;
            while (i < n) : (i += per) {
                const four = s.command(nid, 0xF0200 | i) orelse return;
                for (0..@min(per, n - i)) |k| {
                    const entry = four >> @as(u5, @intCast(k * each));
                    const id = entry & if (long) @as(u32, 0x7FFF) else 0x7F;
                    const range = entry & (if (long) @as(u32, 0x8000) else 0x80) != 0;
                    // A range runs on from the entry before it.
                    var at = if (range and previous != 0 and previous < id) previous + 1 else id;
                    while (at <= id) : (at += 1) {
                        if (w.n == CONNECTIONS) return;
                        w.conns[w.n] = if (at < WIDGETS) @intCast(at) else 0;
                        w.n += 1;
                    }
                    previous = id;
                }
            }
        }

        // ── Amplifiers ──────────────────────────────────────────────────

        const Side = enum(u1) { in, out };

        fn ampCaps(s: *Self, nid: u8, side: Side) u32 {
            // (bit 3: parameters of its own, not the group's)
            if (s.widgets[nid].caps & (1 << 3) == 0) return s.group_amp[@intFromEnum(side)];
            return s.param(nid, if (side == .in) 0x0D else 0x12);
        }

        /// Both channels at 0 dB, or muted. Only where the widget has that
        /// amplifier: QEMU's codec takes one sent to a pin for its DAC's.
        fn amp(s: *Self, nid: u8, side: Side, index: usize, on: bool) void {
            const w = &s.widgets[nid];
            if (!(if (side == .in) w.inAmp() else w.outAmp()) or index > 15) return;
            const gain: u16 = if (on) @truncate(s.ampCaps(nid, side) & 0x7F) else 0x80;
            const which: u16 = if (side == .in) 0x4000 else 0x8000;
            s.set16(nid, 0x3, which | 0x3000 | (@as(u16, @intCast(index)) << 8) | gain);
        }

        // ── Routes ──────────────────────────────────────────────────────

        const Route = struct { nid: [DEPTH + 1]u8 = undefined, pick: [DEPTH + 1]u8 = undefined, n: usize = 0, looked: u32 = 0 };

        /// From `at`, upstream through its connections, to a widget that
        /// `want` takes. `pick[i]` is the connection taken at `nid[i]`.
        fn find(s: *const Self, at: u8, want: anytype, r: *Route) bool {
            if (r.n > DEPTH) return false;
            const here = r.n;
            const w = &s.widgets[at];
            for (w.conns[0..w.n], 0..) |c, i| {
                // (widgets that feed each other in rings: enough is enough)
                r.looked += 1;
                if (r.looked > 2000) return false;
                if (c == 0 or !s.widgets[c].there) continue;
                r.nid[here] = at;
                r.pick[here] = @intCast(i);
                r.n = here + 1;
                if (want.is(s, c)) {
                    if (r.n > DEPTH) return false;
                    r.nid[r.n] = c;
                    return true;
                }
                switch (s.widgets[c].kind) {
                    .mixer, .selector => if (s.find(c, want, r)) return true,
                    else => {},
                }
                r.n = here;
            }
            return false;
        }

        const AnalogDac = struct {
            fn is(_: AnalogDac, s: *const Self, nid: u8) bool {
                return s.widgets[nid].kind == .output and !s.widgets[nid].digital();
            }
        };
        const ThisPin = struct {
            pin: u8,
            fn is(t: ThisPin, _: *const Self, nid: u8) bool {
                return nid == t.pin;
            }
        };

        /// Choose the route's connections and open the amplifiers on it. A
        /// mixer adds all its inputs up, so its others are muted.
        fn connect(s: *Self, r: *const Route) void {
            for (r.nid[0..r.n], r.pick[0..r.n]) |nid, pick| {
                const w = &s.widgets[nid];
                if (w.kind == .mixer) {
                    for (0..w.n) |i| s.amp(nid, .in, i, i == pick);
                } else {
                    // (one connection: there is no selector to set)
                    if (w.n > 1) s.set(nid, 0x701, pick);
                    if (w.kind != .pin) s.amp(nid, .in, pick, true);
                }
                if (w.kind == .mixer or w.kind == .selector) s.amp(nid, .out, 0, true);
            }
        }

        // ── Outputs ─────────────────────────────────────────────────────

        /// Every speaker and headphone pin plays `stream`; the line outs
        /// too when there is no speaker (a desktop). True when any does.
        pub fn openOutputs(s: *Self, stream: u4, format: u16) bool {
            s.n_outputs = 0;
            s.fixAmplifier();
            var speakers = false;
            for ([_]Pin.Device{ .speaker, .headphone, .line_out }) |device| {
                if (device == .line_out and speakers) break;
                for (0..WIDGETS) |i| {
                    const nid: u8 = @intCast(i);
                    if (s.n_outputs == ROUTES or s.silent >= SILENCE) break;
                    const w = &s.widgets[nid];
                    const pin: Pin = .{ .config = w.config };
                    if (!w.there or w.kind != .pin or w.digital() or !pin.wired() or pin.device() != device) continue;
                    if (w.pin_caps & OUT == 0) continue;
                    var r: Route = .{};
                    if (!s.find(nid, AnalogDac{}, &r)) continue;
                    s.connect(&r);
                    const dac = r.nid[r.n];
                    s.set(nid, 0x707, outControl(w.pin_caps, device));
                    s.amp(nid, .out, 0, true);
                    s.amp(dac, .out, 0, true);
                    s.set(dac, 0x706, @as(u8, stream) << 4); // channel 0
                    s.set16(dac, 0x2, format);
                    if (w.pin_caps & EAPD != 0) s.set(nid, 0x70C, 0x02);
                    s.outputs[s.n_outputs] = .{ .pin = nid, .dac = dac, .device = device, .fixed = pin.fixed(), .detect = detects(w) };
                    s.n_outputs += 1;
                    if (device == .speaker) speakers = true;
                }
            }
            return s.n_outputs > 0;
        }

        /// Out enable, and the headphone amplifier where there is one.
        fn outControl(pin_caps: u32, device: Pin.Device) u8 {
            return if (device == .headphone and pin_caps & HP_DRIVE != 0) 0xC0 else 0x40;
        }

        /// A jack whose switch works.
        fn detects(w: *const Widget) bool {
            const pin: Pin = .{ .config = w.config };
            return w.pin_caps & PRESENCE != 0 and !pin.fixed() and !pin.noSwitch();
        }

        // ── Microphones ─────────────────────────────────────────────────

        /// The microphones that an ADC reaches: the built-in ones first,
        /// then microphone jacks, then line in. The first is connected.
        pub fn openInputs(s: *Self, stream: u4, format: u16) bool {
            s.n_inputs = 0;
            s.listening = null;
            s.capture = .{ .stream = stream, .format = format };
            for (0..3) |rank| {
                for (0..WIDGETS) |i| {
                    const nid: u8 = @intCast(i);
                    const w = &s.widgets[nid];
                    const pin: Pin = .{ .config = w.config };
                    if (!w.there or w.kind != .pin or !pin.wired() or w.pin_caps & IN == 0) continue;
                    const mine: usize = switch (pin.device()) {
                        .microphone => if (pin.fixed()) 0 else 1,
                        .line_in => 2,
                        else => continue,
                    };
                    if (mine != rank or s.n_inputs == ROUTES) continue;
                    var r: Route = .{};
                    const adc = s.adcFor(nid, &r) orelse continue;
                    s.inputs[s.n_inputs] = .{ .pin = nid, .adc = adc, .device = pin.device(), .fixed = pin.fixed(), .detect = detects(w) };
                    s.n_inputs += 1;
                }
            }
            if (s.n_inputs == 0) return false;
            s.listen(0);
            return true;
        }

        fn adcFor(s: *const Self, pin: u8, r: *Route) ?u8 {
            for (0..WIDGETS) |i| {
                const w = &s.widgets[i];
                if (!w.there or w.kind != .input or w.digital()) continue;
                r.n = 0;
                if (s.find(@intCast(i), ThisPin{ .pin = pin }, r)) return @intCast(i);
            }
            return null;
        }

        /// Connect input `which` to the capture stream.
        fn listen(s: *Self, which: usize) void {
            const in = s.inputs[which];
            var r: Route = .{};
            if (s.adcFor(in.pin, &r) == null) return;
            // (another ADC must not send on the same stream)
            if (s.listening) |old| if (s.inputs[old].adc != in.adc) s.set(s.inputs[old].adc, 0x706, 0);
            s.connect(&r);
            const caps = s.widgets[in.pin].pin_caps;
            const bias: u8 = if (in.device != .microphone) 0 else if (caps & VREF_80 != 0) 4 else if (caps & VREF_50 != 0) 1 else 0;
            s.set(in.pin, 0x707, 0x20 | bias);
            s.amp(in.pin, .in, 0, true);
            s.set(in.adc, 0x706, @as(u8, s.capture.stream) << 4);
            s.set16(in.adc, 0x2, s.capture.format);
            s.listening = which;
        }

        // ── The jacks ───────────────────────────────────────────────────

        fn present(s: *Self, nid: u8) ?bool {
            const v = s.command(nid, 0xF0900) orelse return null;
            return v & 0x8000_0000 != 0;
        }

        /// Look at the jacks (a few times a second). Headphones in: the
        /// built-in speakers stop, as in every laptop. A microphone in: it
        /// is heard instead of the built-in one. A jack must read the same
        /// twice in a row.
        pub fn poll(s: *Self) Change {
            var change: Change = .{};
            var now: u32 = 0;
            var any = false;
            for (s.outputs[0..s.n_outputs], 0..) |o, i| {
                if (!o.detect) continue;
                any = true;
                if (s.present(o.pin) orelse return change) now |= @as(u32, 1) << @intCast(i);
            }
            for (s.inputs[0..s.n_inputs], ROUTES..) |in, i| {
                if (!in.detect) continue;
                any = true;
                if (s.present(in.pin) orelse return change) now |= @as(u32, 1) << @intCast(i);
            }
            if (!any) return change;
            const steady = now == s.sample;
            s.sample = now;
            if (!steady or now == s.settled) return change;
            s.settled = now;
            var headphones = false;
            for (s.outputs[0..s.n_outputs], 0..) |o, i| {
                if (o.device == .headphone and (now >> @intCast(i)) & 1 != 0) headphones = true;
            }
            if (headphones != s.headphones_in) {
                s.headphones_in = headphones;
                if (s.speakersOn(!headphones)) change.headphones = headphones;
            }
            if (s.listening) |old| {
                var best: ?usize = null;
                for (s.inputs[0..s.n_inputs], ROUTES..) |in, i| {
                    if (in.device == .microphone and (now >> @intCast(i)) & 1 != 0) {
                        best = i - ROUTES;
                        break;
                    }
                }
                const to = best orelse 0;
                if (to != old) {
                    s.listen(to);
                    change.microphone = s.inputs[to];
                }
            }
            return change;
        }

        /// The built-in speakers on or off. False: there are none (a
        /// desktop's line out is not touched by its front headphone jack).
        fn speakersOn(s: *Self, on: bool) bool {
            var any = false;
            for (s.outputs[0..s.n_outputs]) |o| {
                if (o.device != .speaker or !o.fixed) continue;
                any = true;
                if (!on) s.amp(o.pin, .out, 0, false);
                s.set(o.pin, 0x707, if (on) 0x40 else 0);
                if (on) s.amp(o.pin, .out, 0, true);
            }
            return any;
        }

        // ── Realtek ─────────────────────────────────────────────────────

        fn coefficient(s: *Self, index: u8) ?u16 {
            _ = s.command(REALTEK_VENDOR_NODE, 0x50000 | @as(u32, index)) orelse return null;
            const v = s.command(REALTEK_VENDOR_NODE, 0xC0000) orelse return null;
            return if (v <= 0xFFFF) @intCast(v) else null;
        }

        /// The external amplifier under the EAPD verb's control.
        fn fixAmplifier(s: *Self) void {
            for (AMPLIFIERS) |a| {
                if (a.vendor != s.vendor) continue;
                const node = &s.widgets[REALTEK_VENDOR_NODE];
                if (!node.there or node.kind != .vendor) return;
                s.fix = .{ .name = a.name, .index = a.index };
                const fix = &s.fix.?;
                fix.before = s.coefficient(a.index) orelse {
                    fix.result = .read_failed;
                    return;
                };
                fix.after = fix.before;
                if (fix.before & a.bit == 0) return;
                // (the index moved on with the read: 7.3.3.6)
                const wrote = s.command(REALTEK_VENDOR_NODE, 0x50000 | @as(u32, a.index)) != null and
                    s.command(REALTEK_VENDOR_NODE, 0x40000 | @as(u32, fix.before & ~a.bit)) != null;
                if (!wrote) {
                    fix.result = .write_failed;
                    return;
                }
                fix.after = s.coefficient(a.index) orelse {
                    fix.result = .readback_failed;
                    return;
                };
                return;
            }
        }
    };
}
