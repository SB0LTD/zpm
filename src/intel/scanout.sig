//! What the firmware set the display up to show. Only read: which planes
//! are on, where in the GGTT their pictures are and how they are laid out.
//!
//! Sources: the PRMs' display volumes (PLANE_CTL, PLANE_STRIDE, PLANE_SIZE,
//! PLANE_SURF; DSPCNTR on Broadwell) and i915's skl_universal_plane_regs.h
//! and i9xx_plane_regs.h (Linux v6.12, MIT).

const regs = @import("regs.sig");

pub const Plane = struct {
    pipe: u8,
    index: u8,
    /// GGTT address and size of the picture.
    base: u32,
    bytes: u32,
    stride: u32,
    width: u32,
    height: u32,
    /// In rows, as the processor writes it: not tiled, not compressed, not
    /// turned.
    plain: bool,
};

pub const Scanout = struct {
    planes: [32]Plane = undefined,
    n: usize = 0,
    /// The display reads a compressed copy it renews only when it notices
    /// a write.
    fbc: bool = false,

    pub fn list(s: *const Scanout) []const Plane {
        return s.planes[0..s.n];
    }
    /// The plane that shows the picture at GGTT address `at`.
    pub fn showing(s: *const Scanout, at: u32) ?Plane {
        for (s.list()) |p| if (p.index != CURSOR and at == p.base) return p;
        return null;
    }
    /// Whether GGTT pages [first, first + n) hold something a plane reads.
    pub fn touches(s: *const Scanout, first: u32, n: u32) bool {
        for (s.list()) |p| {
            const a = p.base >> 12;
            // (planes read ahead: a few pages of margin)
            const b = a + ((p.bytes + 4095) >> 12) + MARGIN;
            if (first < b and first + n + MARGIN > a) return true;
        }
        return false;
    }
};

pub const CURSOR = 0xff;
const MARGIN = 32;

pub fn read(ver: u8, ctx: anytype, comptime rd: fn (@TypeOf(ctx), u32) u32) Scanout {
    var s: Scanout = .{};
    s.fbc = rd(ctx, regs.FBC_CTL) >> 31 != 0;
    const pipes: u32 = if (ver >= 12) 4 else 3;
    const planes: u32 = if (ver == 8) 1 else if (ver == 9) 4 else 7;
    var pipe: u32 = 0;
    while (pipe < pipes) : (pipe += 1) {
        const p0 = pipe * 0x1000;
        var i: u32 = 0;
        while (i < planes) : (i += 1) {
            const at = p0 + i * 0x100;
            const ctl = rd(ctx, regs.PLANE_CTL + at);
            if (ctl == 0xffff_ffff or ctl >> 31 == 0) continue;
            const surf = rd(ctx, regs.PLANE_SURF + at) & 0xffff_f000;
            var p: Plane = .{ .pipe = @intCast(pipe), .index = @intCast(i), .base = surf, .bytes = 0, .stride = 0, .width = 0, .height = 0, .plain = false };
            if (ver == 8) {
                p.stride = rd(ctx, regs.PLANE_STRIDE + at) & 0xffc0;
                const src = rd(ctx, 0x6_001c + p0); // PIPESRC: width - 1, height - 1
                p.width = ((src >> 16) & 0x1fff) + 1;
                p.height = (src & 0xfff) + 1;
                // tiled: bit 10; turned: bit 15
                p.plain = ctl & ((1 << 10) | (1 << 15)) == 0;
            } else {
                p.stride = (rd(ctx, regs.PLANE_STRIDE + at) & 0xfff) * 64;
                const size = rd(ctx, regs.PLANE_SIZE + at);
                p.width = (size & 0x1fff) + 1;
                p.height = ((size >> 16) & 0x1fff) + 1;
                // tiling 12:10, compression 15 and (Gen12) 4, rotation 1:0
                const odd: u32 = (7 << 10) | (1 << 15) | 3 | @as(u32, if (ver >= 12) 1 << 4 else 0);
                p.plain = ctl & odd == 0;
            }
            p.bytes = p.stride * p.height;
            s.planes[s.n] = p;
            s.n += 1;
        }
        const cur = rd(ctx, regs.CURSOR_CTL + p0);
        if (cur != 0xffff_ffff and cur & 0x3f != 0) {
            s.planes[s.n] = .{ .pipe = @intCast(pipe), .index = CURSOR, .base = rd(ctx, regs.CURSOR_BASE + p0) & 0xffff_f000, .bytes = 256 * 256 * 4, .stride = 1024, .width = 256, .height = 256, .plain = false };
            s.n += 1;
        }
    }
    return s;
}
