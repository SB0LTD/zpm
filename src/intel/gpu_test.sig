//! The driver on `gpu_fake.Fake`. Expected words come from the PRMs and
//! i915, written out here, not from the driver's own constants.

const std = @import("std");
const cmd = @import("cmd.sig");
const gpu = @import("gpu.sig");
const blit = @import("blit.sig");
const ids = @import("ids.sig");
const lrc = @import("lrc.sig");
const fake = @import("gpu_fake.sig");
const Fake = fake.Fake;
const G = gpu.Gpu(Fake);
const B = blit.Blitter(G);
const expect = std.testing.expect;
const eq = std.testing.expectEqual;

const Part = struct { ver: u32, id: u16 };
const parts = [_]Part{
    .{ .ver = 8, .id = 0x1616 },
    .{ .ver = 9, .id = 0x1916 },
    .{ .ver = 9, .id = 0x3ea0 },
    .{ .ver = 11, .id = 0x8a52 },
    .{ .ver = 12, .id = 0x9a49 },
    .{ .ver = 12, .id = 0x46a6 },
};

var f: Fake = undefined;
var g: G = undefined;
var b: B = undefined;

fn fresh(p: Part) !void {
    f.init(p.ver);
    g = .{ .io = &f };
    b = .{ .g = &g };
    try expect(g.probe(ids.lookup(p.id).known, p.id, 1, 1 << 6));
}
fn upWith(p: Part) !void {
    try fresh(p);
    if (!g.up(0, fake.SCREEN_PAGES)) {
        std.debug.print("{s}\n{s}\n", .{ f.log_buf[0..f.log_n], f.complaint() });
        return error.NotUp;
    }
}
fn clean() !void {
    if (f.wrong != 0) {
        std.debug.print("{d} wrong, first: {s}\n{s}\n", .{ f.wrong, f.complaint(), f.log_buf[0..f.log_n] });
        return error.HardwareComplains;
    }
}
fn atScreen() blit.Screen {
    return .{ .ggtt_page = 0, .cpu = &f.screen, .pitch = fake.SCREEN_PITCH, .height = fake.SCREEN_H, .x = 16, .y = 4 };
}
fn thePicture() blit.Picture {
    return .{ .pa = fake.PICTURE_AT, .cpu = &f.picture, .width = fake.W, .height = fake.H };
}
fn paintAll(seed: u32) void {
    for (f.picture[0 .. fake.W * fake.H], 0..) |*p, i| p.* = seed +% @as(u32, @intCast(i)) *% 0x01_0204_21;
}
fn screenIsPicture() !void {
    for (0..fake.SCREEN_H) |y| for (0..fake.SCREEN_PITCH / 4) |x| {
        const inside = x >= 16 and x < 16 + fake.W and y >= 4 and y < 4 + fake.H;
        const want = if (inside) f.picture[(y - 4) * fake.W + x - 16] else 0;
        if (f.screen[y * fake.SCREEN_PITCH / 4 + x] != want) {
            std.debug.print("at {d},{d}: 0x{x}, not 0x{x}\n", .{ x, y, f.screen[y * fake.SCREEN_PITCH / 4 + x], want });
            return error.WrongPixel;
        }
    };
}

test "which GPU: ids and generations" {
    try eq(@as(u8, 120), ids.lookup(0x9a49).known.gen);
    try std.testing.expectEqualStrings("tgl", ids.lookup(0x9a49).known.name());
    try eq(@as(u8, 80), ids.lookup(0x1616).known.gen);
    try eq(@as(u8, 90), ids.lookup(0x1916).known.gen);
    try eq(@as(u8, 95), ids.lookup(0x3ea0).known.gen);
    try eq(@as(u8, 110), ids.lookup(0x8a52).known.gen);
    try eq(@as(u8, 120), ids.lookup(0x4c8a).known.gen);
    try eq(@as(u8, 120), ids.lookup(0xa7a0).known.gen);
    try eq(ids.Declined.no_shared_cache, ids.lookup(0x3185).declined);
    try eq(ids.Declined.too_new, ids.lookup(0x7d55).declined);
    try eq(ids.Declined.unknown, ids.lookup(0x0046).declined); // (Ironlake)
}

test "what is enabled, from the fuses" {
    // Tiger Lake: six dual subslices of 16; one pair of EUs off leaves 14.
    try fresh(.{ .ver = 12, .id = 0x9a49 });
    try eq(@as(u16, 96), g.info.eus);
    try eq(@as(u8, 6), g.info.subslices);
    try eq(@as(u32, 672), g.info.max_threads);
    try eq(@as(u64, 19_200_000), g.info.timestamp_hz);
    f.set(0x9134, 0x80);
    f.set(0x913c, 0x1f);
    g.awake = false;
    try expect(g.probe(ids.lookup(0x9a49).known, 0x9a49, 1, 1 << 6));
    try eq(@as(u16, 70), g.info.eus);
    // Broadwell GT2: one slice of three subslices, one EU off in the
    // second (EU_DISABLE0 bit 8): 23.
    f.init(8);
    f.set(0x9134, 1 << 8);
    g = .{ .io = &f };
    try expect(g.probe(ids.lookup(0x1616).known, 0x1616, 9, 1 << 6));
    try eq(@as(u16, 23), g.info.eus);
    try eq(@as(u64, 12_500_000), g.info.timestamp_hz);
    // RP0 of 16 is 800 MHz: 50 MHz a step in this register.
    try eq(@as(u32, 800), g.mhz(g.fastest));
    try clean();
}

test "a context's register page, against the PRMs' tables" {
    var page: [1024]u32 = undefined;
    // Broadwell Vol 7 "Register State Context": 1100101Bh at 1, 2244h at 2,
    // 11001011h at 21h, 23A8h at 22h, 2274h at 30h, 2270h at 32h,
    // 11000001h at 41h, 20C8h at 42h.
    lrc.init(&page, 8, .render, .{ .ring = 0xabc000, .ring_bytes = 16384, .tables = 0x1_2345_6000 });
    try eq(@as(u32, 0x1100_101b), page[1]);
    for ([_]u32{ 0x2244, 0x2034, 0x2030, 0x2038, 0x203c, 0x2168, 0x2140, 0x2110, 0x211c, 0x2114, 0x2118, 0x21c0, 0x21c4, 0x21c8 }, 0..) |r, i| try eq(r, page[2 + 2 * i]);
    try eq(@as(u32, 0x1100_1011), page[0x21]);
    for ([_]u32{ 0x23a8, 0x228c, 0x2288, 0x2284, 0x2280, 0x227c, 0x2278, 0x2274, 0x2270 }, 0..) |r, i| try eq(r, page[0x22 + 2 * i]);
    try eq(@as(u32, 0x1100_0001), page[0x41]);
    try eq(@as(u32, 0x20c8), page[0x42]);
    // values: ring, its size less a page and on, the tables high and low;
    // no restore the first time, no switch on a semaphore
    try eq(@as(u32, 0xabc000), page[9]);
    try eq(@as(u32, 0x3001), page[11]);
    try eq(@as(u32, 1), page[0x31]);
    try eq(@as(u32, 0x2345_6000), page[0x33]);
    try eq(@as(u32, 0x000f_0009), page[3]);
    lrc.ran(&page, 8);
    try eq(@as(u32, 0x000f_0008), page[3]);
    // Tiger Lake Vol 9: 11081019h at 1, ... 2B4h last; 11081011h at 21h;
    // 1B0h, 5A8h, 5ACh; 11080001h; 11081065h at 51h with 588h, 28h, 9Ch.
    lrc.init(&page, 12, .render, .{ .ring = 0xabc000, .ring_bytes = 16384, .tables = 0x1_2345_6000, .power = 0x8004_1000 });
    try eq(@as(u32, 0x1108_1019), page[1]);
    for ([_]u32{ 0x2244, 0x2034, 0x2030, 0x2038, 0x203c, 0x2168, 0x2140, 0x2110, 0x21c0, 0x21c4, 0x21c8, 0x2180, 0x22b4 }, 0..) |r, i| try eq(r, page[2 + 2 * i]);
    try eq(@as(u32, 0x1108_1011), page[0x21]);
    try eq(@as(u32, 0x21b0), page[0x35]);
    try eq(@as(u32, 0x25a8), page[0x37]);
    try eq(@as(u32, 0x25ac), page[0x39]);
    try eq(@as(u32, 0x1108_0001), page[0x41]);
    try eq(@as(u32, 0x8004_1000), page[0x43]);
    try eq(@as(u32, 0x1108_1065), page[0x51]);
    try eq(@as(u32, 0x2588), page[0x52]);
    try eq(@as(u32, 0x2028), page[0x5e]);
    try eq(@as(u32, 0x209c), page[0x60]);
    try eq(@as(u32, 0x0100_0000), page[0x61]); // (do not start stopped)
    try eq(@as(u32, 0x0009_0009), page[3]);
    // the copy engine's are at its own base
    lrc.init(&page, 12, .copy, .{ .ring = 0, .ring_bytes = 16384, .tables = 0 });
    try eq(@as(u32, 0x2_2244), page[2]);
}

test "descriptors" {
    // valid, 64-bit legacy, privileged, coherent (Gen8), restore forced
    try eq(@as(u64, (7 << 32) | 0x00fe_d000 | 0x13d), lrc.descriptor(8, .render, 0xfed000, 7, true));
    try eq(@as(u64, (7 << 32) | 0x00fe_d000 | 0x119), lrc.descriptor(9, .copy, 0xfed000, 7, false));
    // Gen11: context id at 37, engine class at 61 (copy: 3)
    try eq(@as(u64, (3 << 61) | (7 << 37) | 0x00fe_d000 | 0x119), lrc.descriptor(12, .copy, 0xfed000, 7, false));
}

test "copy commands, word by word" {
    var buf: [32]u32 = undefined;
    var w: cmd.Writer = .{ .buf = &buf };
    const s: cmd.Surface = .{ .va = 0x1_0000_1000, .pitch = 2560 };
    const d: cmd.Surface = .{ .va = 0x2_0000_2000, .pitch = 7680 };
    const r: cmd.Rect = .{ .x0 = 5, .y0 = 2, .x1 = 100, .y1 = 10 };
    cmd.copy(&w, 8, s, d, r);
    // XY_SRC_COPY_BLT: 54F00008h, 32 bits and SRCCOPY
    try std.testing.expectEqualSlices(u32, &.{ 0x54f0_0008, 0x03cc_1e00, 0x0002_0005, 0x000a_0064, 0x2000, 2, 0x0002_0005, 2560, 0x1000, 1 }, w.used());
    w.n = 0;
    cmd.copy(&w, 12, s, d, r);
    // XY_FAST_COPY_BLT: 50800008h, 32 bits; from a multiple of four on
    try std.testing.expectEqualSlices(u32, &.{ 0x5080_0008, 0x0300_1e00, 0x0002_0004, 0x000a_0064, 0x2000, 2, 0x0002_0004, 2560, 0x1000, 1 }, w.used());
}

test "power request" {
    // Skylake GT2: one slice, EUs 8 to 8. Tiger Lake: slices only.
    try eq(@as(u32, 0x8000_0088), lrc.power(9, 1, 3, 8));
    try eq(@as(u32, 0x8005_0088), lrc.power(9, 2, 6, 8));
    try eq(@as(u32, 0x8004_2088), lrc.power(11, 1, 8, 8));
    try eq(@as(u32, 0x8004_1000), lrc.power(12, 1, 6, 16));
    try eq(@as(u32, 0), lrc.power(8, 1, 3, 8));
}

test "up and down: engines, the global table, and all of it put back" {
    for (parts) |p| {
        try upWith(p);
        try clean();
        try expect(g.window > fake.SCREEN_PAGES + 32);
        // (the clock: slowest while idle, 14 steps of the register)
        try eq(if (p.ver == 8) @as(u32, 14 << 24) else 42 << 23, f.get(0xa008));
        // MOCS 2 is write back in the last level cache; Gen8 has no table
        const m: u32 = switch (p.ver) {
            8 => 0,
            9 => f.get(0xc808),
            11 => f.get(0xc808),
            else => f.get(0x4008),
        };
        try eq(@as(u32, if (p.ver == 8) 0 else if (p.ver == 9) 0x3b else 0x37), m);
        g.close();
        try clean();
        try eq(@as(usize, 0), f.pagesUsed());
        for (f.ggtt, 0..) |e, i| {
            const want: u64 = if (i < fake.SCREEN_PAGES) (fake.SCREEN_AT + i * 4096) | 1 else 0x7a00_0001 | (@as(u64, i % 7) << 12);
            if (e != want) return error.EntryNotRestored;
        }
        try expect(f.get(0x130044) & 1 == 0);
    }
}

const Batch = struct { va: u64, words: *[1024]u32, pa: u64 };
fn batchPage(c: u8) !Batch {
    const pa = f.allocPage().?;
    const va = g.reserve(c, 1).?;
    try expect(g.map(c, va, pa, .cached, true));
    return .{ .va = va, .pa = pa, .words = @ptrCast(f.page(pa)) };
}
/// Stores `v` in the page's word 512.
fn storeBatch(t: Batch, v: u32) void {
    @memcpy(t.words[0..5], &[_]u32{ (0x20 << 23) | 2, @truncate(t.va + 2048), @truncate((t.va + 2048) >> 32), v, 0x0a << 23 });
}

test "batches on the render engine, many of them, over the ring's end" {
    for (parts) |p| {
        try upWith(p);
        const c = try g.openContext(.render);
        const t = try batchPage(c);
        for (0..200) |i| {
            storeBatch(t, @intCast(i + 1));
            const seq = try g.submit(c, .{ .batch = t.va });
            try g.wait(c, seq, 10_000);
            try eq(@as(u32, @intCast(i + 1)), t.words[512]);
        }
        try clean();
        try eq(@as(u32, 200), f.batches);
        // The L3's split: 48 ways and 16 for the URB, shared memory on
        // (Gen8/9), 64/32 (Gen11, with its two fixed bits), 88/32.
        try eq(@as(u32, switch (p.ver) {
            8, 9 => 0x6000_0021,
            11 => 0x8000_0640,
            else => 0xb000_0040,
        }), f.l3_value);
        // work asks for the fastest clock
        try eq(if (p.ver == 8) @as(u32, 16 << 24) else 48 << 23, f.get(0xa008));
        try expect(g.unmap(c, t.va).? == t.pa);
        f.freePage(t.pa);
        while (!g.idle(c)) g.poll();
        g.closeContext(c);
        g.close();
        try eq(@as(usize, 0), f.pagesUsed());
        try clean();
    }
}

test "a queue of 32, and contexts taking turns" {
    try upWith(.{ .ver = 12, .id = 0x9a49 });
    const c = [2]u8{ try g.openContext(.render), try g.openContext(.render) };
    const t = [2]Batch{ try batchPage(c[0]), try batchPage(c[1]) };
    storeBatch(t[0], 7);
    storeBatch(t[1], 8);
    var last: [2]u32 = undefined;
    // (time stands still for the engine: nothing finishes)
    f.hang = true;
    for (0..32) |_| for (0..2) |i| {
        last[i] = try g.submit(c[i], .{ .batch = t[i].va });
    };
    try std.testing.expectError(error.OutOfMemory, g.submit(c[0], .{ .batch = t[0].va }));
    try expect(!g.done(c[0], 1));
    f.hang = false;
    try g.wait(c[1], last[1], 100_000);
    try g.wait(c[0], last[0], 100_000);
    try eq(@as(u32, 64), f.batches);
    try eq(@as(u32, 7), t[0].words[512]);
    try eq(@as(u32, 8), t[1].words[512]);
    // the first of one, all of the other, the rest of the first
    try eq(@as(u32, 3), f.submissions);
    try clean();
}

test "a hang: found, the engine reset and given up, the other goes on" {
    for (parts) |p| {
        try upWith(p);
        const c = try g.openContext(.render);
        g.setLimit(.render, 2_000);
        const t = try batchPage(c);
        @memcpy(t.words[0..5], &[_]u32{ (0x1c << 23) | 2, 1, 0, 0, 0x0a << 23 }); // (a semaphore nobody sets)
        const resets = f.resets;
        const seq = try g.submit(c, .{ .batch = t.va });
        try std.testing.expectError(error.DeviceLost, g.wait(c, seq, 1_000_000));
        try eq(.timeout, g.fault.why);
        try expect(g.fault.reset_ok and f.resets > resets);
        try expect(f.logged("render engine hung"));
        try std.testing.expectError(error.DeviceLost, g.submit(c, .{ .batch = t.va }));
        try expect(g.idle(c));
        try expect(b.open(atScreen(), thePicture()));
        try clean();
    }
}

test "a hung engine whose reset fails keeps its memory" {
    try upWith(.{ .ver = 12, .id = 0x9a49 });
    const c = try g.openContext(.render);
    g.setLimit(.render, 2_000);
    const t = try batchPage(c);
    @memcpy(t.words[0..5], &[_]u32{ (0x1c << 23) | 2, 1, 0, 0, 0x0a << 23 });
    f.no_reset = true;
    try std.testing.expectError(error.DeviceLost, g.wait(c, try g.submit(c, .{ .batch = t.va }), 1_000_000));
    try expect(!g.idle(c));
    const used = f.pagesUsed();
    g.close();
    try eq(used, f.pagesUsed());
    try expect(f.logged("stays set aside"));
}

test "an address without a page" {
    for (parts) |p| {
        try upWith(p);
        const c = try g.openContext(.render);
        const t = try batchPage(c);
        storeBatch(t, 1);
        t.words[2] += 1; // (4 GiB further)
        const seq = try g.submit(c, .{ .batch = t.va });
        try std.testing.expectError(error.DeviceLost, g.wait(c, seq, 1_000_000));
        try eq(.address, g.fault.why);
        try eq(@as(u32, @truncate((t.va + 2048 + (1 << 32)) >> 12)), g.fault.fault_page);
        try clean();
    }
}

test "pages the GPU may only read" {
    for (parts) |p| {
        try upWith(p);
        const c = try g.openContext(.render);
        const pa = f.allocPage().?;
        try expect(g.map(c, 0x5000_0000, pa, .cached, false));
        const t = try batchPage(c);
        storeBatch(t, 1);
        t.words[1] = 0x5000_0000;
        t.words[2] = 0;
        const seq = try g.submit(c, .{ .batch = t.va });
        // Gen11 and later cannot refuse a write (HSDES 1807136187).
        if (p.ver >= 11) try g.wait(c, seq, 100_000) else try std.testing.expectError(error.DeviceLost, g.wait(c, seq, 100_000));
    }
}

test "a GPU that will not wake, or not reset, or a table that does not take" {
    f.init(12);
    g = .{ .io = &f };
    f.asleep_for_good = true;
    try expect(!g.probe(ids.lookup(0x9a49).known, 0x9a49, 1, 1 << 6));
    try expect(f.logged("does not wake"));
    try expect(f.now < 200_000);

    try fresh(.{ .ver = 12, .id = 0x9a49 });
    f.no_reset = true;
    try expect(!g.up(0, fake.SCREEN_PAGES));
    try expect(f.logged("does not reset"));
    try eq(@as(usize, 0), f.pagesUsed());

    try fresh(.{ .ver = 9, .id = 0x1916 });
    f.stuck_entry = fake.ENTRIES - 64 - 5;
    try expect(!g.up(0, fake.SCREEN_PAGES));
    try expect(f.logged("GGTT mapping readback failed"));
    try eq(@as(usize, 0), f.pagesUsed());
    try expect(f.submissions == 0);

    // memory that runs out anywhere on the way
    for (0..70) |n| {
        try fresh(.{ .ver = 9, .id = 0x1916 });
        f.no_pages_after = @intCast(n);
        if (g.up(0, fake.SCREEN_PAGES)) {
            _ = b.open(atScreen(), thePicture());
            g.close();
        }
        try eq(@as(usize, 0), f.pagesUsed());
        try clean();
    }
}

test "a wake request whose answer gets lost" {
    f.init(9);
    f.lazy_ack = true;
    g = .{ .io = &f };
    try expect(g.probe(ids.lookup(0x1916).known, 0x1916, 1, 1 << 6));
    try clean();
}

test "power gone in a sleep: everything set up again" {
    for (parts) |p| {
        try upWith(p);
        const c = try g.openContext(.render);
        const t = try batchPage(c);
        storeBatch(t, 5);
        try g.wait(c, try g.submit(c, .{ .batch = t.va }), 10_000);
        g.rest(0);
        try expect(!g.awake);
        f.losePower();
        try expect(g.resumed());
        try expect(f.logged("without its registers"));
        t.words[512] = 0;
        try g.wait(c, try g.submit(c, .{ .batch = t.va }), 10_000);
        try eq(@as(u32, 5), t.words[512]);
        // and one that kept them
        g.rest(0);
        const before = f.resets;
        try expect(g.resumed());
        try eq(before, f.resets);
        try clean();
    }
}

fn frame(y0: u32, y1: u32, x0: u32, x1: u32) blit.Blitter(G).Show {
    if (b.begin() != .gather) return .repaint;
    for (y0..y1) |y| b.row(@intCast(y), x0, x1);
    const r = b.show();
    if (r == .paint) b.paint();
    return r;
}

test "the desktop: proven, then used for big frames" {
    for (parts) |p| {
        try upWith(p);
        paintAll(3);
        try expect(b.open(atScreen(), thePicture()));
        try expect(f.logged("desktop blitter staging: 640 KiB"));
        // too small to prove anything: painted
        try eq(.paint, frame(0, 4, 0, 640));
        try eq(.done, frame(0, 256, 0, 640));
        try eq(.on, b.state);
        // (every second row is read back, and the last)
        try expect(f.logged("GPU copied and verified 82560 pixels across 1 rectangles"));
        try screenIsPicture();
        // a change in two places
        const painted = f.painted;
        paintAll(77);
        try expect(b.begin() == .gather);
        for (0..120) |y| b.row(@intCast(y), 3, 401);
        for (130..256) |y| b.row(@intCast(y), 300, 640);
        try eq(.done, b.show());
        try eq(painted, f.painted);
        try expect(b.begin() == .gather); // (waits for it)
        for (0..256) |y| for (0..640) |x| {
            const now = f.screen[(y + 4) * fake.SCREEN_PITCH / 4 + 16 + x];
            const changed = if (y < 120) x >= 3 and x < 401 else y >= 130 and x >= 300;
            if (changed) try eq(f.picture[y * 640 + x], now);
        };
        // small ones stay with the processor
        try eq(.paint, frame(10, 12, 0, 30));
        try eq(if (p.ver == 8) @as(u32, 0) else f.blits, if (p.ver == 11) f.blits else f.fast_blits);
        g.close();
        try eq(@as(usize, 0), f.pagesUsed());
        try clean();
    }
}

test "the desktop: a wrong pixel, a slow GPU, a hang" {
    try upWith(.{ .ver = 12, .id = 0x9a49 });
    f.bad_pixel = 700;
    try expect(!b.open(atScreen(), thePicture()));
    try expect(f.logged("native row dots"));
    try eq(.off, b.begin());

    try upWith(.{ .ver = 12, .id = 0x9a49 });
    paintAll(9);
    try expect(b.open(atScreen(), thePicture()));
    f.bad_pixel = 640 * 100;
    try eq(.repaint, frame(0, 256, 0, 640));
    try eq(.off, b.begin());

    try upWith(.{ .ver = 9, .id = 0x1916 });
    f.gpu_rate = 300;
    try expect(b.open(atScreen(), thePicture()));
    try eq(.repaint, frame(0, 256, 0, 640));
    try expect(f.logged("not faster"));

    try upWith(.{ .ver = 8, .id = 0x1616 });
    try expect(b.open(atScreen(), thePicture()));
    try eq(.done, frame(0, 256, 0, 640));
    f.hang = true;
    try eq(.done, frame(0, 256, 0, 640)); // (nobody knows yet)
    const t0 = f.now;
    try eq(.repaint, b.begin());
    try expect(f.now - t0 < 300_000);
    try eq(.off, b.begin());
    try expect(f.logged("the processor paints"));
    try clean();
}

test "scanout the blitter must not touch" {
    try fresh(.{ .ver = 12, .id = 0x9a49 });
    try expect(g.shown.showing(0).?.plain);
    try eq(@as(u32, fake.SCREEN_PITCH), g.shown.showing(0).?.stride);
    for ([_]u32{ 1 << 10, 4 << 10, 1 << 15, 1 << 4, 2 }) |odd| {
        f.set(0x70180, (1 << 31) | (4 << 24) | odd);
        try expect(!g.planes().showing(0).?.plain);
    }
    f.set(0x43208, 1 << 31);
    try expect(g.planes().fbc);
    // a second pipe's plane near the top pushes the window down
    f.set(0x43208, 0);
    f.set(0x71180, (1 << 31) | (4 << 24));
    f.set(0x71188, 1920 * 4 / 64);
    f.set(0x71190, (1079 << 16) | 1919);
    f.set(0x7119c, (fake.ENTRIES - 2100) << 12);
    g.shown = g.planes();
    try expect(g.up(0, fake.SCREEN_PAGES));
    try expect(g.window + gpu.WINDOW + 32 <= fake.ENTRIES - 2100);
    try clean();
}
