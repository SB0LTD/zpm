//! The desktop's copies: the rows that changed go from the shell's own
//! picture of the screen (ordinary memory, already in the screen's pixel
//! order) to the firmware's framebuffer with the copy engine, while the
//! processor goes on.
//!
//! It has to earn that. First it copies a pattern between two buffers of
//! its own; then a real frame, which is read back from the framebuffer and
//! timed against the processor. Only if all of it matches and it is faster
//! are frames given to it, and only those big enough to be worth it.
//! Anything that goes wrong ends it for good, and the caller paints.
//!
//! A frame: `begin`, `row` for every changed row (after the picture has
//! it), `show`; unless `show` says done, the caller paints.

const std = @import("std");
const cmd = @import("cmd.sig");
const gpu = @import("gpu.sig");

pub const MAX_ROWS = 2400;
pub const MAX_RECTS = 4 * gpu.MAX_RECTS;
/// The first real frame has to be this big to say something.
pub const TEST_PIXELS = 64 * 1024;
/// One frame's copies take a few ms at most.
const FRAME_LIMIT_US = 100_000;
const CHECK_PAGES = 16;
const CHECK_W = 256;
const CHECK_H = 64;

pub const Screen = struct {
    /// Its first GGTT entry; the pages behind it are read from the table.
    ggtt_page: u32,
    /// The processor's view, and bytes from row to row.
    cpu: [*]u32,
    pitch: u32,
    height: u32,
    /// Where the picture's first pixel is on it.
    x: u32 = 0,
    y: u32 = 0,
};

/// The shell's picture: pages next to each other in physical memory.
pub const Picture = struct {
    pa: u64,
    cpu: [*]u32,
    width: u32,
    height: u32,
};

pub fn Blitter(comptime G: type) type {
    return struct {
        const Self = @This();
        pub const State = enum { off, untested, on };

        g: *G,
        state: State = .off,
        context: u8 = 0,
        screen: Screen = undefined,
        picture: Picture = undefined,
        src: cmd.Surface = .{ .va = 0, .pitch = 0 },
        dst: cmd.Surface = .{ .va = 0, .pitch = 0 },
        /// Changed columns of each row, end first past them; equal: none.
        rows: [MAX_ROWS][2]u16 = undefined,
        first: u32 = 0,
        end: u32 = 0,
        pixels: u64 = 0,
        pending: ?u32 = null,
        /// Smaller frames are quicker by the processor.
        least: u64 = 0,
        frames: u64 = 0,

        /// Sets up and checks the copies on private buffers. False: stays off.
        pub fn open(b: *Self, screen: Screen, picture: Picture) bool {
            const g = b.g;
            b.state = .off;
            b.screen = screen;
            b.picture = picture;
            const pic_pitch = picture.width * 4;
            if (screen.pitch % 64 != 0 or pic_pitch % 16 != 0 or screen.x % 16 != 0 or picture.height > MAX_ROWS or picture.pa % 4096 != 0 or
                screen.pitch > 0x7fff or pic_pitch > 0x7fff or
                (screen.x + picture.width) * 4 > screen.pitch or screen.y + picture.height > screen.height)
            {
                g.say("desktop blitter: a {d}x{d} picture in rows of {d} bytes does not suit it", .{ picture.width, picture.height, screen.pitch });
                return false;
            }
            b.context = g.openContext(.copy) catch |e| {
                g.say("desktop blitter: no context: {s}", .{@errorName(e)});
                return false;
            };
            if (b.setUp()) {
                b.state = .untested;
                return true;
            }
            b.close();
            return false;
        }

        fn setUp(b: *Self) bool {
            const g = b.g;
            const c = b.context;
            g.setLimit(.copy, FRAME_LIMIT_US);
            const pic_pages = (@as(u64, b.picture.width) * b.picture.height * 4 + 4095) / 4096;
            const screen_pages = (@as(u64, b.screen.pitch) * b.screen.height + 4095) / 4096;
            const src = g.reserve(c, pic_pages) orelse return false;
            const dst = g.reserve(c, screen_pages) orelse return false;
            for (0..pic_pages) |i| {
                if (!g.map(c, src + i * 4096, b.picture.pa + i * 4096, .cached, false)) return b.noPages();
            }
            for (0..screen_pages) |i| {
                const e = g.io.pteRead(b.screen.ggtt_page + @as(u32, @intCast(i)));
                if (e & 1 == 0) {
                    g.say("desktop blitter: framebuffer page {d} is not in the GGTT: 0x{x}", .{ i, e });
                    return false;
                }
                if (!g.map(c, dst + i * 4096, e & 0x7f_ffff_f000, .uncached, true)) return b.noPages();
            }
            b.src = .{ .va = src, .pitch = b.picture.width * 4 };
            b.dst = .{ .va = dst + @as(u64, b.screen.y) * b.screen.pitch + b.screen.x * 4, .pitch = b.screen.pitch };
            g.say("desktop blitter staging: {d} KiB", .{pic_pages * 4});
            return b.check();
        }
        fn noPages(b: *Self) bool {
            b.g.say("compute check: no DMA pages", .{});
            return false;
        }

        /// Three copies of a pattern from one buffer to another; every pixel
        /// of the target is compared, those not to be touched too.
        fn check(b: *Self) bool {
            const g = b.g;
            var pages: [2 * CHECK_PAGES]u64 = @splat(0);
            var ok = false;
            const va = g.reserve(b.context, pages.len) orelse return false;
            defer {
                // (what a stuck engine may still write to is not given back)
                for (pages, 0..) |p, i| if (p != 0) {
                    _ = g.unmap(b.context, va + i * 4096);
                    if (ok or g.idle(b.context)) g.io.freePage(p);
                };
            }
            for (&pages, 0..) |*p, i| {
                p.* = g.io.allocPage() orelse return b.noPages();
                if (!g.map(b.context, va + i * 4096, p.*, .cached, true)) return b.noPages();
                for (pixelsOf(g, p.*), 0..) |*w, k| w.* = if (i < CHECK_PAGES) pattern(i * 1024 + k) else UNTOUCHED;
            }
            const rects = [_]cmd.Rect{
                .{ .x0 = 0, .y0 = 0, .x1 = 64, .y1 = 16 },
                .{ .x0 = 100, .y0 = 17, .x1 = 173, .y1 = 24 }, // (seven rows: Ice Lake's other command)
                .{ .x0 = 4, .y0 = 40, .x1 = 256, .y1 = 64 },
            };
            const s: cmd.Surface = .{ .va = va, .pitch = CHECK_W * 4 };
            const d: cmd.Surface = .{ .va = va + CHECK_PAGES * 4096, .pitch = CHECK_W * 4 };
            const seq = g.submit(b.context, .{ .copies = .{ .src = s, .dst = d, .rects = &rects } }) catch |e| {
                g.say("desktop blitter: check not started: {s}", .{@errorName(e)});
                return false;
            };
            g.wait(b.context, seq, 2 * FRAME_LIMIT_US) catch |e| {
                g.say("desktop blitter: check did not finish: {s}", .{@errorName(e)});
                return false;
            };
            for (0..CHECK_W * CHECK_H) |i| {
                const x: u32 = @intCast(i % CHECK_W);
                const y: u32 = @intCast(i / CHECK_W);
                var want: u32 = UNTOUCHED;
                for (rects) |r| {
                    if (x >= r.x0 and x < r.x1 and y >= r.y0 and y < r.y1) want = pattern(i);
                }
                const got = pixelsOf(g, pages[CHECK_PAGES + i / 1024])[i % 1024];
                if (got != want) {
                    g.say("native row dots: row {d} column {d} GPU=0x{x} CPU=0x{x}", .{ y, x, got, want });
                    return false;
                }
            }
            ok = true;
            return true;
        }
        const UNTOUCHED: u32 = 0x5a5a_a5a5;
        fn pattern(i: usize) u32 {
            return (@as(u32, @truncate(i)) *% 0x9e37_79b1) ^ 0x0012_3456;
        }
        fn pixelsOf(g: *G, pa: u64) *[1024]u32 {
            return @ptrCast(g.io.page(pa));
        }

        /// Off, for good. The pages it mapped are the caller's.
        pub fn close(b: *Self) void {
            b.state = .off;
            b.pending = null;
            // (a context an engine did not let go of stays)
            if (b.g.idle(b.context)) b.g.closeContext(b.context);
        }
        fn giveUp(b: *Self) void {
            b.g.say("desktop blitter: off, the processor paints", .{});
            b.close();
        }

        // ── A frame ─────────────────────────────────────────────────────────

        pub const Begin = enum {
            /// Gather rows, then `show`.
            gather,
            /// Off: paint as without it.
            off,
            /// It just failed: paint all of the picture, not only changes.
            repaint,
        };

        /// Waits for the frame before, whose copies still read the picture.
        pub fn begin(b: *Self) Begin {
            if (b.state == .off) return .off;
            if (b.pending) |seq| {
                b.g.wait(b.context, seq, 2 * FRAME_LIMIT_US) catch {
                    b.giveUp();
                    return .repaint;
                };
                b.pending = null;
            }
            b.first = MAX_ROWS;
            b.end = 0;
            b.pixels = 0;
            return .gather;
        }

        /// Row `y` changed from column `x0` up to `x1`. Rows come in order.
        pub fn row(b: *Self, y: u32, x0: u32, x1: u32) void {
            if (b.end == 0) b.first = y else for (b.end..y) |k| {
                b.rows[k] = .{ 0, 0 };
            }
            b.rows[y] = .{ @intCast(x0), @intCast(x1) };
            b.end = y + 1;
            b.pixels += x1 - x0;
        }

        pub const Show = enum {
            /// The screen shows it, or will in a moment.
            done,
            /// The caller paints the gathered rows (`paint`).
            paint,
            /// It just failed: paint all of the picture.
            repaint,
        };

        pub fn show(b: *Self) Show {
            if (b.end == 0) return .done;
            switch (b.state) {
                .off => return .paint,
                .untested => {
                    if (b.pixels < TEST_PIXELS) return .paint;
                    if (b.proof()) return .done;
                },
                .on => {
                    if (b.pixels < b.least) return .paint;
                    var list: [MAX_RECTS]cmd.Rect = undefined;
                    if (b.send(b.gather(&list))) |seq| {
                        b.pending = seq;
                        b.frames += 1;
                        return .done;
                    }
                },
            }
            b.giveUp();
            return .repaint;
        }

        /// Paints the gathered rows with the processor.
        pub fn paint(b: *const Self) void {
            if (b.end == 0) return;
            for (b.first..b.end) |y| {
                const r = b.rows[y];
                if (r[1] > r[0]) b.g.io.copy(b.shown(y) + r[0], b.wanted(y) + r[0], r[1] - r[0]);
            }
        }
        fn shown(b: *const Self, y: usize) [*]u32 {
            return b.screen.cpu + (b.screen.y + y) * (b.screen.pitch / 4) + b.screen.x;
        }
        fn wanted(b: *const Self, y: usize) [*]u32 {
            return b.picture.cpu + y * b.picture.width;
        }

        /// The rows as a few rectangles. What lies between is copied too:
        /// the picture is right there as well.
        fn gather(b: *const Self, list: *[MAX_RECTS]cmd.Rect) []cmd.Rect {
            var n: usize = 0;
            var area: u64 = 0; // (changed pixels of the last one)
            for (b.first..b.end) |k| {
                const r = b.rows[k];
                if (r[1] <= r[0]) continue;
                const y: u32 = @intCast(k);
                const len: u64 = r[1] - r[0];
                if (n > 0) {
                    const l = &list[n - 1];
                    const x0 = @min(l.x0, r[0]);
                    const x1 = @max(l.x1, r[1]);
                    const whole = @as(u64, x1 - x0) * (y + 1 - l.y0);
                    if (n == MAX_RECTS or whole <= (area + len) * 3 / 2 + 4096) {
                        l.* = .{ .x0 = x0, .y0 = l.y0, .x1 = x1, .y1 = y + 1 };
                        area += len;
                        continue;
                    }
                }
                list[n] = .{ .x0 = r[0], .y0 = y, .x1 = r[1], .y1 = y + 1 };
                n += 1;
                area = len;
            }
            return list[0..n];
        }

        fn send(b: *Self, rects: []const cmd.Rect) ?u32 {
            var seq: u32 = 0;
            var i: usize = 0;
            while (i < rects.len) : (i += gpu.MAX_RECTS) {
                const part = rects[i..@min(rects.len, i + gpu.MAX_RECTS)];
                seq = b.g.submit(b.context, .{ .copies = .{ .src = b.src, .dst = b.dst, .rects = part } }) catch return null;
            }
            return seq;
        }

        fn timed(b: *Self, rects: []const cmd.Rect) ?u64 {
            const t0 = b.g.io.nowUs();
            const seq = b.send(rects) orelse return null;
            b.g.wait(b.context, seq, 2 * FRAME_LIMIT_US) catch return null;
            return b.g.io.nowUs() - t0;
        }

        /// The first real frame: copied, read back, timed.
        fn proof(b: *Self) bool {
            const g = b.g;
            var list: [MAX_RECTS]cmd.Rect = undefined;
            const rects = b.gather(&list);
            if (b.timed(rects) == null) return false;
            // Reading the framebuffer is slow: rows from all over it, up to
            // the pixels promised.
            const every = @max(1, b.pixels / TEST_PIXELS);
            var checked: u64 = 0;
            for (b.first..b.end) |y| {
                const r = b.rows[y];
                if (r[1] <= r[0] or (y % every != 0 and y + 1 != b.end)) continue;
                const got: [*]const volatile u32 = b.shown(y);
                const want = b.wanted(y);
                for (r[0]..r[1]) |x| {
                    const v = got[x];
                    if (v & 0xff_ffff != want[x] & 0xff_ffff) {
                        g.say("native row dots: row {d} column {d} GPU=0x{x} CPU=0x{x}", .{ y, x, v, want[x] });
                        return false;
                    }
                }
                checked += r[1] - r[0];
            }
            g.say("desktop blitter: GPU copied and verified {d} pixels across {d} rectangles", .{ checked, rects.len });
            // The same again for the times: awake by now, and the best of two.
            const small = [_]cmd.Rect{.{ .x0 = rects[0].x0, .y0 = rects[0].y0, .x1 = @min(rects[0].x1, rects[0].x0 + 16), .y1 = rects[0].y0 + 1 }};
            const start = @min(b.timed(&small) orelse return false, b.timed(&small) orelse return false);
            const by_gpu = @min(b.timed(rects) orelse return false, b.timed(rects) orelse return false);
            const t0 = g.io.nowUs();
            b.paint();
            g.io.barrier();
            const by_cpu = g.io.nowUs() - t0;
            const faster = by_gpu + by_gpu / 8 < by_cpu;
            // Worth it from twice what the processor paints while a copy starts.
            b.least = @max(16 * 1024, 2 * start * b.pixels / @max(1, by_cpu));
            g.say("desktop blitter: {d} pixels in {d} us, processor {d} us: {s} (from {d} pixels on)", .{ b.pixels, by_gpu, by_cpu, if (faster) "used" else "not faster", b.least });
            if (!faster) return false;
            b.state = .on;
            return true;
        }
    };
}
