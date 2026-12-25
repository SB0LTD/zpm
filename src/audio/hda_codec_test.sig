//! The codec driver against the codecs of hda_codec_fake.sig.

const std = @import("std");
const t = std.testing;
const hda = @import("hda_codec.sig");
const fake = @import("hda_codec_fake.sig");
const Fake = fake.Fake;
const W = fake.W;
const Codec = hda.Codec(fake.Link);
const ENVY = fake.ENVY;
const DESKTOP = fake.DESKTOP;
const UNUSED = fake.UNUSED;
const alc294 = fake.alc294;
const envy = fake.envy;

fn start(c: *Codec) !void {
    try t.expect(c.open());
    try t.expect(c.openOutputs(1, 0x11));
}

test "HP Envy, ALC290: speaker, headphones and both microphones" {
    var f = envy();
    var c: Codec = .{ .link = .{ .f = &f } };
    try start(&c);
    try t.expect(c.openInputs(2, 0x11));
    try t.expectEqual(@as(u32, 0x103C_228A), c.subsystem);
    try t.expectEqual(@as(usize, 2), c.n_outputs);
    try t.expectEqual(@as(u8, 0x14), c.outputs[0].pin);
    try t.expectEqual(@as(u8, 0x02), c.outputs[0].dac);
    try t.expect(f.heard(0x14) and f.heard(0x15));
    // Out enable alone for the speaker, the headphone amplifier for the jack.
    try t.expectEqual(@as(u8, 0x40), f.s[0x14].control);
    try t.expectEqual(@as(u8, 0xC0), f.s[0x15].control);
    // Pins that are wired to nothing stay off.
    for ([_]u8{ 0x16, 0x17, 0x18, 0x1B, 0x1E }) |nid| try t.expectEqual(@as(u8, 0), f.s[nid].control);
    // The other input of the speaker's mixer (the microphones, back to the
    // speaker) is muted.
    try t.expectEqual(@as(u8, 0x80), f.s[0x0C].in[1]);
    // The built-in microphone, which has no bias; the jack is known.
    try t.expectEqual(@as(usize, 2), c.n_inputs);
    try t.expectEqual(@as(u8, 0x12), c.inputs[c.listening.?].pin);
    try t.expect(f.hears(0x12) and !f.hears(0x1A));
    try t.expectEqual(@as(u8, 0x20), f.s[0x12].control);
    try t.expectEqual(@as(usize, 0), f.wrong);
}

test "ALC290: the amplifier's coefficient, and only its bit" {
    var f = envy();
    var c: Codec = .{ .link = .{ .f = &f } };
    try start(&c);
    try t.expectEqual(@as(u16, 0x0A09), f.coef[4]);
    try t.expectEqual(@as(u16, 0x1234), f.coef[5]);
    try t.expectEqual(@as(u16, 0x8A09), c.fix.?.before);
    try t.expectEqual(@as(u16, 0x0A09), c.fix.?.after);
    try t.expect(c.fix.?.result == .done and c.fix.?.index == 4);
    // Already right: nothing is written.
    f.coef_stuck = true;
    try start(&c);
    try t.expectEqual(@as(u16, 0x0A09), c.fix.?.after);
    // It did not take: the log shows it.
    f.coef[4] = 0x8A09;
    try start(&c);
    try t.expectEqual(@as(u16, 0x8A09), c.fix.?.after);
    // The node does not answer: said, and the sound is set up all the same.
    f.mute_node = 0x20;
    var g = envy();
    g.mute_node = 0;
    var d: Codec = .{ .link = .{ .f = &g } };
    try t.expect(d.open());
    g.mute_node = 0x20;
    try t.expect(d.openOutputs(1, 0x11));
    try t.expect(d.fix.?.result == .read_failed);
    try t.expect(g.heard(0x14));
}

test "a codec of another maker gets no Realtek coefficient" {
    var f = envy();
    f.vendor = 0x1AF4_0022;
    var c: Codec = .{ .link = .{ .f = &f } };
    try start(&c);
    try t.expect(c.fix == null);
    try t.expectEqual(@as(u16, 0x8A09), f.coef[4]);
}

test "headphones in: the speakers stop; out: they play again" {
    var f = envy();
    var c: Codec = .{ .link = .{ .f = &f } };
    try start(&c);
    try t.expect(c.openInputs(2, 0x11));
    for (0..3) |_| try t.expect(c.poll().headphones == null);
    f.s[0x15].plugged = true;
    try t.expect(c.poll().headphones == null); // (seen once)
    try t.expect(f.heard(0x14));
    try t.expect(c.poll().headphones.? == true);
    try t.expect(!f.heard(0x14) and f.heard(0x15));
    try t.expect(c.poll().headphones == null);
    // A contact that bounces changes nothing.
    f.s[0x15].plugged = false;
    try t.expect(c.poll().headphones == null);
    f.s[0x15].plugged = true;
    for (0..3) |_| try t.expect(c.poll().headphones == null);
    try t.expect(!f.heard(0x14));
    f.s[0x15].plugged = false;
    _ = c.poll();
    try t.expect(c.poll().headphones.? == false);
    try t.expect(f.heard(0x14));
    // The microphone has not moved.
    try t.expect(f.hears(0x12));
}

test "a microphone in the jack is heard instead of the built-in one" {
    var f = envy();
    var c: Codec = .{ .link = .{ .f = &f } };
    try start(&c);
    try t.expect(c.openInputs(2, 0x11));
    f.s[0x1A].plugged = true;
    _ = c.poll();
    try t.expectEqual(@as(u8, 0x1A), c.poll().microphone.?.pin);
    try t.expect(f.hears(0x1A) and !f.hears(0x12));
    // In enable, and the bias at 80%.
    try t.expectEqual(@as(u8, 0x24), f.s[0x1A].control);
    // One ADC sends on the capture stream.
    var senders: usize = 0;
    for (ENVY) |w| if (w.caps >> 20 == 1 and f.s[w.nid].stream != 0) {
        senders += 1;
    };
    try t.expectEqual(@as(usize, 1), senders);
    f.s[0x1A].plugged = false;
    _ = c.poll();
    try t.expectEqual(@as(u8, 0x12), c.poll().microphone.?.pin);
    try t.expect(f.hears(0x12));
    try t.expect(f.heard(0x14));
    try t.expectEqual(@as(usize, 0), f.wrong);
}

test "ASUS UX425EA, ALC294: the speaker, no jack, microphones not here" {
    const widgets = alc294(UNUSED, UNUSED);
    var f: Fake = .{ .vendor = 0x10EC_0294, .subsystem = 0x1043_1CEE, .widgets = &widgets };
    f.coef[0x10] = 0x8420;
    var c: Codec = .{ .link = .{ .f = &f } };
    try start(&c);
    try t.expectEqual(@as(usize, 1), c.n_outputs);
    try t.expect(f.heard(0x17));
    try t.expectEqual(@as(u16, 0x0420), f.coef[0x10]);
    try t.expectEqual(@as(u8, 0x40), f.s[0x17].control);
    // (they are digital, on the DSP)
    try t.expect(!c.openInputs(2, 0x11));
    // The speaker's pin says it can detect; its configuration says it is
    // fixed. It is never asked.
    f.s[0x17].plugged = true;
    const asked = f.asked;
    for (0..4) |_| _ = c.poll();
    try t.expectEqual(asked, f.asked);
    try t.expect(f.heard(0x17));
    try t.expectEqual(@as(usize, 0), f.wrong);
}

test "an ALC294 with a headphone jack" {
    const widgets = alc294(0x90A6_0130, 0x0321_1020);
    var f: Fake = .{ .vendor = 0x10EC_0294, .widgets = &widgets };
    var c: Codec = .{ .link = .{ .f = &f } };
    try start(&c);
    try t.expect(c.openInputs(2, 0x11));
    try t.expect(f.heard(0x17) and f.heard(0x21) and f.hears(0x12));
    f.s[0x21].plugged = true;
    _ = c.poll();
    _ = c.poll();
    try t.expect(!f.heard(0x17) and f.heard(0x21));
}

test "a jack the board gave no switch is not believed" {
    var widgets = alc294(0x90A6_0130, 0x0321_1120); // (Misc bit 0)
    var f: Fake = .{ .vendor = 0x10EC_0294, .widgets = &widgets };
    var c: Codec = .{ .link = .{ .f = &f } };
    try start(&c);
    f.s[0x21].plugged = true;
    for (0..4) |_| _ = c.poll();
    try t.expect(f.heard(0x17) and f.heard(0x21));
}

test "a desktop: line out plays with the front headphones in, line in is heard" {
    var f: Fake = .{ .vendor = 0x1AF4_0022, .widgets = &DESKTOP, .group_out = 0x8003_4A4A, .group_in = 0x8003_4A4A };
    var c: Codec = .{ .link = .{ .f = &f } };
    try start(&c);
    try t.expect(c.openInputs(2, 0x11));
    try t.expect(f.heard(0x14) and f.heard(0x15) and f.hears(0x05));
    // The converters' amplifiers are described by the group (7.3.4.6).
    try t.expectEqual(@as(u8, 0x4A), f.s[0x02].out);
    f.s[0x15].plugged = true;
    _ = c.poll();
    try t.expect(c.poll().headphones == null);
    try t.expect(f.heard(0x14) and f.heard(0x15));
    try t.expectEqual(@as(usize, 0), f.wrong);
}

test "a display's codec has nothing for speakers" {
    const HDMI = [_]W{
        .{ .nid = 0x02, .caps = 0x611 },
        .{ .nid = 0x05, .caps = 0x400781, .pin = 0x94, .config = 0x1856_0010, .conns = &.{0x02} },
        // (one whose pin calls itself a speaker)
        .{ .nid = 0x06, .caps = 0x400781, .pin = 0x94, .config = 0x9017_0110, .conns = &.{0x02} },
        .{ .nid = 0x07, .caps = 0x400581, .pin = 0x14, .config = 0x9017_0110, .conns = &.{0x02} },
    };
    var f: Fake = .{ .vendor = 0x8086_2808, .widgets = &HDMI };
    var c: Codec = .{ .link = .{ .f = &f } };
    try t.expect(c.open());
    try t.expect(!c.openOutputs(1, 0x11));
    try t.expect(!c.openInputs(2, 0x11));
}

test "connection lists with ranges, short and long" {
    // 0x02, 0x04 to 0x08, 0x0A (7.1.2: a set top bit runs on from the last).
    const short = [_]u16{ 0x02, 0x04, 0x88, 0x0A, 0x0B };
    const long = [_]u16{ 0x02, 0x04, 0x8008, 0x0A, 0x0B };
    const LISTS = [_]W{
        .{ .nid = 0x10, .caps = 0x300101, .conns = &short },
        .{ .nid = 0x11, .caps = 0x300101, .conns = &long, .long = true },
    };
    var f: Fake = .{ .vendor = 1, .widgets = &LISTS };
    var c: Codec = .{ .link = .{ .f = &f } };
    try t.expect(c.open());
    const want = [_]u8{ 2, 4, 5, 6, 7, 8, 0x0A, 0x0B };
    for ([_]u8{ 0x10, 0x11 }) |nid| {
        const w = &c.widgets[nid];
        try t.expectEqualSlices(u8, &want, w.conns[0..w.n]);
    }
    try t.expectEqual(@as(usize, 0), f.wrong);
}

test "a loop of mixers ends" {
    const LOOP = [_]W{
        .{ .nid = 0x0B, .caps = 0x200103, .conns = &.{ 0x0C, 0x0C, 0x0B } },
        .{ .nid = 0x0C, .caps = 0x200103, .conns = &.{ 0x0B, 0x0B, 0x0C } },
        .{ .nid = 0x14, .caps = 0x400101, .pin = 0x10, .config = 0x9017_0110, .conns = &.{0x0B} },
    };
    var f: Fake = .{ .vendor = 1, .widgets = &LOOP };
    var c: Codec = .{ .link = .{ .f = &f } };
    try t.expect(c.open());
    try t.expect(!c.openOutputs(1, 0x11));
}

test "power: waits for D0, but not for ever" {
    var f = envy();
    var c: Codec = .{ .link = .{ .f = &f } };
    try t.expect(c.open());
    try t.expect(f.slept >= 3000 and f.slept <= 4000);
    f = envy();
    f.wake = 1 << 30;
    c = .{ .link = .{ .f = &f } };
    try t.expect(c.open());
    try t.expect(f.slept <= 20_000);
}

test "a codec that falls silent anywhere is given up at once" {
    var whole = envy();
    var c: Codec = .{ .link = .{ .f = &whole } };
    try start(&c);
    _ = c.openInputs(2, 0x11);
    const all = whole.asked;
    var n: usize = 0;
    while (n < all) : (n += 1) {
        var f = envy();
        f.answers = n;
        c = .{ .link = .{ .f = &f } };
        if (c.open()) {
            _ = c.openOutputs(1, 0x11);
            _ = c.openInputs(2, 0x11);
        }
        for (0..4) |_| _ = c.poll();
        try t.expect(f.asked <= n + 6);
    }
    // One sample lost is not headphones pulled out.
    var f = envy();
    c = .{ .link = .{ .f = &f } };
    try start(&c);
    f.s[0x15].plugged = true;
    _ = c.poll();
    _ = c.poll();
    f.mute_node = 0x15;
    _ = c.poll();
    _ = c.poll();
    f.mute_node = 0;
    try t.expect(!f.heard(0x14));
}

test "pin configurations" {
    try t.expect((hda.Pin{ .config = 0x9017_0110 }).fixed());
    try t.expect((hda.Pin{ .config = 0x9017_0110 }).device() == .speaker);
    try t.expect((hda.Pin{ .config = 0x0421_101F }).device() == .headphone);
    try t.expect((hda.Pin{ .config = 0x04A1_1020 }).device() == .microphone);
    try t.expect(!(hda.Pin{ .config = UNUSED }).wired());
    try t.expect((hda.Pin{ .config = 0xC000_0000 }).wired());
}
