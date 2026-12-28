//! A picture file as people have them, PNG, JPEG, WebP or BMP, into upright
//! RGB. Of one that moves, its first picture.
//!
//! What a vision model's reference does before it resizes (transformers
//! image_utils.load_image, qwen-vl-utils vision_process.to_rgb):
//!   - the EXIF orientation is applied, of a PNG's or a WebP's too
//!   - see-through parts are laid on white, with Pillow's rounding
//!   - 16-bit samples keep their high byte
//!
//! No heap: `examine` looks at the headers and says how much memory the rest
//! takes; `decode` works inside that. Files are untrusted: size limits hold
//! before any memory is asked for, and damage is an error.
const std = @import("std");
const png = @import("png_decode");
const jpeg = @import("jpeg_decode");
pub const webp = @import("webp_decode");
const bmp = @import("bmp_decode");

pub const Error = error{
    /// None of these four.
    UnknownFormat,
    /// One of their rare kinds.
    UnsupportedKind,
    Damaged,
    TooLarge,
    NoRoom,
};

pub const max_side = 32_768;
/// A telephone's 50 megapixels. At this size a progressive JPEG with full
/// colour takes 620 MB while it is decoded, a usual one 390 MB.
pub const max_pixels = 50 << 20;

pub const Format = enum { png, jpeg, webp, bmp };

pub const Picture = struct {
    format: Format,
    /// As stored; `width` and `height` are as seen.
    stored_width: usize,
    stored_height: usize,
    /// EXIF's 1 to 8.
    orientation: u8,
    work_bytes: usize,
    /// Of a kind that few other programs read (JPEG with arithmetic codes, 12
    /// bits a sample, or without loss).
    rare: bool = false,

    pub fn width(self: *const Picture) usize {
        return if (self.orientation > 4) self.stored_height else self.stored_width;
    }
    pub fn height(self: *const Picture) usize {
        return if (self.orientation > 4) self.stored_width else self.stored_height;
    }
};

pub fn examine(data: []const u8) Error!Picture {
    if (std.mem.startsWith(u8, data, "\x89PNG")) {
        const info = png.readInfo(data) catch return error.Damaged;
        try allow(info.width, info.height);
        const raw = png.rawBytes(info) catch return error.UnsupportedKind;
        const pixels = @as(usize, info.width) * info.height;
        const way = pngOrientation(data);
        return .{
            .format = .png,
            .stored_width = info.width,
            .stored_height = info.height,
            .orientation = way,
            .work_bytes = data.len + raw + pixels * @as(usize, if (way == 1) 4 else 7),
        };
    }
    if (std.mem.startsWith(u8, data, "\xff\xd8")) {
        const info = jpeg.readInfo(data) catch |err| return failure(err);
        try allow(info.width, info.height);
        const way = jpegOrientation(data);
        return .{
            .format = .jpeg,
            .stored_width = info.width,
            .stored_height = info.height,
            .orientation = way,
            .work_bytes = info.workBytes() + info.outBytes() * @as(usize, if (way == 1) 1 else 2),
            .rare = info.arithmetic or info.lossless or info.precision != 8,
        };
    }
    if (webp.isWebp(data)) {
        const info = webp.readInfo(data) catch return error.Damaged;
        try allow(info.width, info.height);
        const way = orientation(info.exif);
        return .{
            .format = .webp,
            .stored_width = info.width,
            .stored_height = info.height,
            .orientation = way,
            .work_bytes = info.workBytes() + info.outBytes() + (if (way == 1) 0 else info.outBytes() / 4 * 3),
        };
    }
    if (std.mem.startsWith(u8, data, "BM")) {
        const info = bmp.readInfo(data) catch |e| return if (e == error.Unsupported) error.UnsupportedKind else error.Damaged;
        try allow(info.width, info.height);
        return .{ .format = .bmp, .stored_width = info.width, .stored_height = info.height, .orientation = 1, .work_bytes = info.outBytes() };
    }
    return error.UnknownFormat;
}

fn allow(width: u32, height: u32) Error!void {
    if (width == 0 or height == 0) return error.Damaged;
    if (width > max_side or height > max_side or @as(u64, width) * height > max_pixels) return error.TooLarge;
}

fn failure(err: jpeg.Error) Error {
    return switch (err) {
        error.Unsupported => error.UnsupportedKind,
        error.NoRoom => error.NoRoom,
        else => error.Damaged,
    };
}

/// The picture's pixels, RGB from the top left, somewhere in `work`.
pub fn decode(data: []const u8, picture: *const Picture, work: []align(2) u8) Error![]u8 {
    if (work.len < picture.work_bytes) return error.NoRoom;
    const pixels = picture.stored_width * picture.stored_height;
    var rgb: []u8 = undefined;
    var spare: []u8 = &.{};
    const turned = picture.orientation != 1;
    switch (picture.format) {
        .png => {
            if (!png.checksumsHold(data)) return error.Damaged;
            const raw = picture.work_bytes - data.len - pixels * @as(usize, if (turned) 7 else 4);
            const rgba = work[data.len + raw ..][0 .. pixels * 4];
            _ = png.decode(data, work[0..data.len], work[data.len..][0..raw], rgba) catch |err| return switch (err) {
                error.UnsupportedColorType, error.UnsupportedBitDepth, error.InterlaceUnsupported => error.UnsupportedKind,
                error.ScratchTooSmall, error.RawTooSmall, error.OutputTooSmall => error.NoRoom,
                else => error.Damaged,
            };
            rgb = close(rgba);
            if (turned) spare = work[data.len + raw + pixels * 4 ..][0 .. pixels * 3];
        },
        .jpeg => {
            const info = jpeg.readInfo(data) catch |err| return failure(err);
            const own = info.workBytes();
            rgb = work[own..][0 .. pixels * 3];
            if (turned) spare = work[own + pixels * 3 ..][0 .. pixels * 3];
            jpeg.decode(data, &info, work[0..own], rgb) catch |err| return failure(err);
        },
        .webp => {
            const info = webp.readInfo(data) catch return error.Damaged;
            const own = info.workBytes();
            const rgba = work[own..][0 .. pixels * 4];
            webp.decode(&info, work[0..own], rgba) catch |err| return if (err == error.NoRoom) error.NoRoom else error.Damaged;
            rgb = close(rgba);
            if (turned) spare = work[own + pixels * 4 ..][0 .. pixels * 3];
        },
        .bmp => {
            const info = bmp.readInfo(data) catch return error.Damaged;
            const rgba = work[0 .. pixels * 4];
            bmp.decode(&info, rgba) catch return error.Damaged;
            rgb = close(rgba);
        },
    }
    if (!turned) return rgb;
    turn(picture, rgb, spare);
    return spare;
}

/// RGBA laid on white, moved together to RGB.
fn close(rgba: []u8) []u8 {
    const pixels = rgba.len / 4;
    for (0..pixels) |i| {
        const p = rgba[i * 4 ..][0..4].*;
        for (rgba[i * 3 ..][0..3], p[0..3]) |*o, v| o.* = onWhite(v, p[3]);
    }
    return rgba[0 .. pixels * 3];
}
/// Pillow's paste over 255 with a mask (Paste.c, BLEND).
fn onWhite(value: u8, alpha: u8) u8 {
    const sum = @as(u32, value) * alpha + 255 * (255 - @as(u32, alpha)) + 128;
    return @intCast(((sum >> 8) + sum) >> 8);
}

/// Pillow's ImageOps.exif_transpose.
fn turn(picture: *const Picture, in: []const u8, out: []u8) void {
    const w = picture.stored_width;
    const h = picture.stored_height;
    const width = picture.width();
    for (0..picture.height()) |y| for (0..width) |x| {
        const sx, const sy = switch (picture.orientation) {
            2 => .{ w - 1 - x, y },
            3 => .{ w - 1 - x, h - 1 - y },
            4 => .{ x, h - 1 - y },
            5 => .{ y, x },
            6 => .{ y, h - 1 - x },
            7 => .{ w - 1 - y, h - 1 - x },
            8 => .{ w - 1 - y, x },
            else => .{ x, y },
        };
        out[(y * width + x) * 3 ..][0..3].* = in[(sy * w + sx) * 3 ..][0..3].*;
    };
}

fn pngOrientation(data: []const u8) u8 {
    var at: usize = 8;
    while (data.len - at >= 12) {
        const len: usize = std.mem.readInt(u32, data[at..][0..4], .big);
        if (len > data.len - at - 12) return 1;
        if (std.mem.eql(u8, data[at + 4 ..][0..4], "eXIf")) return orientation(data[at + 8 ..][0..len]);
        at += 12 + len;
    }
    return 1;
}

fn jpegOrientation(data: []const u8) u8 {
    var at: usize = 2;
    while (data.len - at >= 4 and data[at] == 0xff) {
        const marker = data[at + 1];
        if (marker == 0xff) {
            at += 1;
            continue;
        }
        if (marker == 0xda or marker == 0xd9) return 1;
        const len: usize = std.mem.readInt(u16, data[at + 2 ..][0..2], .big);
        if (len < 2 or len > data.len - at - 2) return 1;
        const body = data[at + 4 .. at + 2 + len];
        if (marker == 0xe1 and std.mem.startsWith(u8, body, "Exif\x00\x00")) return orientation(body[6..]);
        at += 2 + len;
    }
    return 1;
}

/// Tag 0x0112 of the first directory of a TIFF block; 1 when it has none.
fn orientation(tiff: []const u8) u8 {
    if (tiff.len < 8) return 1;
    const order: std.builtin.Endian = if (std.mem.startsWith(u8, tiff, "II*\x00")) .little else if (std.mem.startsWith(u8, tiff, "MM\x00*")) .big else return 1;
    const at: usize = std.mem.readInt(u32, tiff[4..8], order);
    if (at > tiff.len - 2) return 1;
    const count: usize = std.mem.readInt(u16, tiff[at..][0..2], order);
    for (0..count) |i| {
        const entry = at + 2 + i * 12;
        if (entry + 12 > tiff.len) return 1;
        if (std.mem.readInt(u16, tiff[entry..][0..2], order) != 0x0112) continue;
        const short = std.mem.readInt(u16, tiff[entry + 2 ..][0..2], order) == 3;
        const value = std.mem.readInt(u16, tiff[entry + 8 ..][0..2], order);
        return if (short and value >= 1 and value <= 8) @intCast(value) else 1;
    }
    return 1;
}
