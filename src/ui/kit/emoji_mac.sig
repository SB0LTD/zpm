//! Emoji as macOS draws them. Its emoji font keeps bitmaps and joins
//! sequences in Apple's own ways, so CoreText draws each into a small picture.

const std = @import("std");
const uni = @import("unicode.sig");

const LONGEST = 16;
const KEPT = 1024;
const Ref = ?*anyopaque;
const Rect = extern struct { x: f64, y: f64, w: f64, h: f64 };
const Range = extern struct { at: isize, len: isize };

extern "c" fn dlopen(path: [*:0]const u8, mode: c_int) ?*anyopaque;
extern "c" fn dlsym(handle: ?*anyopaque, name: [*:0]const u8) ?*anyopaque;

const Calls = struct {
    CFRelease: *const fn (Ref) callconv(.c) void,
    CFStringCreateWithBytes: *const fn (Ref, [*]const u8, isize, u32, u8) callconv(.c) Ref,
    CFDictionaryCreate: *const fn (Ref, *const Ref, *const Ref, isize, Ref, Ref) callconv(.c) Ref,
    CFAttributedStringCreate: *const fn (Ref, Ref, Ref) callconv(.c) Ref,
    CTFontCreateWithName: *const fn (Ref, f64, Ref) callconv(.c) Ref,
    CTLineCreateWithAttributedString: *const fn (Ref) callconv(.c) Ref,
    CTLineGetTypographicBounds: *const fn (Ref, ?*f64, ?*f64, ?*f64) callconv(.c) f64,
    CTLineGetImageBounds: *const fn (Ref, Ref) callconv(.c) Rect,
    CTLineGetGlyphCount: *const fn (Ref) callconv(.c) isize,
    CTLineDraw: *const fn (Ref, Ref) callconv(.c) void,
    CGColorSpaceCreateDeviceRGB: *const fn () callconv(.c) Ref,
    CGColorSpaceRelease: *const fn (Ref) callconv(.c) void,
    CGBitmapContextCreate: *const fn (?*anyopaque, usize, usize, usize, usize, Ref, u32) callconv(.c) Ref,
    CGContextRelease: *const fn (Ref) callconv(.c) void,
    CGContextSetTextPosition: *const fn (Ref, f64, f64) callconv(.c) void,
    /// Addresses of constants.
    kCTFontAttributeName: *const Ref,
    kCFTypeDictionaryKeyCallBacks: *const anyopaque,
    kCFTypeDictionaryValueCallBacks: *const anyopaque,
};

/// The emoji seen so far; `code` of one is its place here.
pub const Table = struct {
    calls: ?Calls = null,
    font: Ref = null,
    tried: bool = false,
    n: usize = 0,
    len: [KEPT]u8 = undefined,
    cps: [KEPT][LONGEST]u32 = undefined,
    /// False: the font has no one picture for it.
    one: [KEPT]bool = undefined,

    /// The place of an emoji that the system has one picture for.
    pub fn find(t: *Table, cps: []const u32) ?usize {
        if (cps.len == 0 or cps.len > LONGEST or !t.ready()) return null;
        for (0..t.n) |i| {
            if (t.len[i] == cps.len and std.mem.eql(u32, t.cps[i][0..cps.len], cps)) return if (t.one[i]) i else null;
        }
        if (t.n == KEPT) return null;
        const i = t.n;
        t.len[i] = @intCast(cps.len);
        @memcpy(t.cps[i][0..cps.len], cps);
        const line = t.lineOf(i) orelse return null;
        defer t.calls.?.CFRelease(line);
        const wide = t.calls.?.CTLineGetTypographicBounds(line, null, null, null);
        t.one[i] = wide > 1 and wide < 1.5 * SIZE;
        t.n += 1;
        return if (t.one[i]) i else null;
    }

    const SIZE = 56;

    fn ready(t: *Table) bool {
        if (!t.tried) {
            t.tried = true;
            _ = dlopen("/System/Library/Frameworks/CoreText.framework/CoreText", 1);
            _ = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", 1);
            var c: Calls = undefined;
            const S = @typeInfo(Calls).@"struct";
            inline for (S.field_names) |name| {
                @field(c, name) = @ptrCast(@alignCast(dlsym(@ptrFromInt(std.math.maxInt(usize) - 1), name) orelse return false));
            }
            const name = "AppleColorEmoji";
            const s = c.CFStringCreateWithBytes(null, name, name.len, 0x08000100, 0) orelse return false;
            defer c.CFRelease(s);
            t.font = c.CTFontCreateWithName(s, SIZE, null);
            t.calls = c;
        }
        return t.font != null;
    }

    fn lineOf(t: *Table, i: usize) Ref {
        const c = &t.calls.?;
        var text: [LONGEST * 4]u8 = undefined;
        var n: usize = 0;
        for (t.cps[i][0..t.len[i]]) |cp| n += uni.encode(@intCast(cp), text[n..][0..4]);
        // (one alone that could be text too: as a picture)
        const s = c.CFStringCreateWithBytes(null, &text, @intCast(n), 0x08000100, 0) orelse return null;
        defer c.CFRelease(s);
        const d = c.CFDictionaryCreate(null, c.kCTFontAttributeName, &t.font, 1, @constCast(c.kCFTypeDictionaryKeyCallBacks), @constCast(c.kCFTypeDictionaryValueCallBacks)) orelse return null;
        defer c.CFRelease(d);
        const a = c.CFAttributedStringCreate(null, s, d) orelse return null;
        defer c.CFRelease(a);
        return c.CTLineCreateWithAttributedString(a);
    }

    /// Its picture, straight RGBA, `side` x `side`.
    pub fn draw(t: *Table, i: usize, comptime side: usize, out: *[side * side * 4]u8) bool {
        const c = &t.calls.?;
        const line = t.lineOf(i) orelse return false;
        defer c.CFRelease(line);
        @memset(out, 0);
        const space = c.CGColorSpaceCreateDeviceRGB();
        defer c.CGColorSpaceRelease(space);
        const g = c.CGBitmapContextCreate(out, side, side, 8, side * 4, space, 1) orelse return false;
        defer c.CGContextRelease(g);
        // In the middle of the picture.
        const r = c.CTLineGetImageBounds(line, g);
        c.CGContextSetTextPosition(g, (side - r.w) / 2 - r.x, (side - r.h) / 2 - r.y);
        c.CTLineDraw(line, g);
        var k: usize = 0;
        while (k < out.len) : (k += 4) {
            const alpha: u32 = out[k + 3];
            if (alpha == 0 or alpha == 255) continue;
            for (out[k..][0..3]) |*v| v.* = @intCast(@min(255, (@as(u32, v.*) * 255 + alpha / 2) / alpha));
        }
        return true;
    }
};
