//! A simulated Intel controller for the loader's tests: it answers as the
//! bootloader and the firmware do (as FreeBSD's iwmbtfw and published traces
//! have them), and refuses a wrong pipe, order, size or byte.

const std = @import("std");

pub const FILE_SIZE = 644 + 320 + 4096;

/// A firmware file with the real ones' shape: the RSA header (644 bytes),
/// for the newer chips the ECDSA one (320), then HCI commands whose lengths
/// need joining to reach a multiple of four, one longer than a piece, and
/// the boot address in the last (0x00024800, build 83-7.26, as in
/// ibt-19-0-4.sfi).
pub fn firmwareFile(buf: *[FILE_SIZE]u8, both: bool) []u8 {
    for (buf, 0..) |*b, i| b.* = @truncate(i *% 167 +% (i >> 8));
    @memcpy(buf[0..12], &[_]u8{ 6, 0, 0, 0, 0xa1, 0, 0, 0, 0, 0, 1, 0 });
    var at: usize = 644;
    if (both) {
        @memcpy(buf[644..][0..12], &[_]u8{ 6, 0, 0, 0, 0x50, 0, 0, 0, 0, 0, 2, 0 });
        at += 320;
    }
    const lens = [_]u8{ 2, 32, 15, 4, 4, 11, 249, 253, 251, 6, 5, 1, 8 };
    for (lens) |n| {
        std.mem.writeInt(u16, buf[at..][0..2], 0x2020 + @as(u16, n), .little);
        buf[at + 2] = n;
        at += 3 + @as(usize, n);
    }
    // Filler so the last run ends on a multiple of four.
    const begun = if (both) @as(usize, 964) else 644;
    const pad: u8 = @intCast((8 - (at - begun + 3 + 13) % 4) % 4);
    std.mem.writeInt(u16, buf[at..][0..2], 0x2020, .little);
    buf[at + 2] = pad;
    at += 3 + @as(usize, pad);
    @memcpy(buf[at..][0..13], &[_]u8{ 0x0e, 0xfc, 10, 0x00, 0x48, 0x02, 0x00, 83, 7, 26, 0, 0, 0 });
    return buf[0 .. at + 13];
}

pub const DDC = [_]u8{ 3, 0x28, 1, 0x18, 4, 0x29, 1, 3, 0 };

pub const Chip = struct {
    /// What the bootloader will be given, to compare byte for byte.
    file: []const u8,
    tlv: bool = false,
    ecdsa: bool = false,
    bootloader: bool = true,
    hw: [3]u8 = .{ 0x13, 0x00, 0x04 }, // variant, revision, firmware revision
    cnvi_bt: u32 = 0x00173700,
    limited_cce: u8 = 0,
    /// Answers nothing until an HCI Reset (some chips after a warm restart).
    asleep: bool = false,
    dead: bool = false,
    /// Refuse the file when it is all there.
    bad_signature: bool = false,
    /// Never start the firmware.
    will_not_start: bool = false,
    refuse_piece: ?usize = null,

    payload_len: usize = 0,
    pieces: usize = 0,
    verified: bool = false,
    ddc: [64]u8 = undefined,
    ddc_len: usize = 0,
    mask: ?[8]u8 = null,
    restarted: bool = false,
    /// The first thing the driver did wrong.
    wrong: ?[]const u8 = null,

    events: [8][260]u8 = undefined,
    lens: [8]usize = undefined,
    n: usize = 0,

    fn bad(c: *Chip, why: []const u8) void {
        if (c.wrong == null) c.wrong = why;
    }
    fn put(c: *Chip, e: []const u8) void {
        @memcpy(c.events[c.n][0..e.len], e);
        c.lens[c.n] = e.len;
        c.n += 1;
    }
    fn complete(c: *Chip, opcode: u16, params: []const u8) void {
        var b: [260]u8 = undefined;
        b[0] = 0x0e;
        b[1] = @intCast(3 + params.len);
        b[2] = 1;
        std.mem.writeInt(u16, b[3..5], opcode, .little);
        @memcpy(b[5..][0..params.len], params);
        c.put(b[0 .. 5 + params.len]);
    }

    fn version(c: *Chip, asked_tlv: bool) void {
        const op = 0xfc05;
        // The older chips' bootloader answers the old form whatever is
        // asked; their firmware answers the form asked for.
        if (!c.tlv and (c.bootloader or !asked_tlv)) {
            return c.complete(op, &.{ 0, 0x37, c.hw[0], c.hw[1], if (c.bootloader) 0x06 else 0x23, c.hw[2], if (c.bootloader) 0 else 83, if (c.bootloader) 0 else 7, if (c.bootloader) 0 else 26, 0 });
        }
        if (c.tlv and !asked_tlv) return c.complete(op, &.{0x12});
        var b: [64]u8 = undefined;
        var w = std.Io.Writer.fixed(&b);
        const bt = if (c.tlv) c.cnvi_bt else 0x00003700 | (@as(u32, c.hw[0]) << 16);
        w.writeAll(&.{ 0, 0x10, 4 }) catch unreachable;
        w.writeInt(u32, 0x01000900, .little) catch unreachable;
        w.writeAll(&.{ 0x11, 4 }) catch unreachable;
        w.writeInt(u32, 0x01000410, .little) catch unreachable;
        w.writeAll(&.{ 0x12, 4 }) catch unreachable;
        w.writeInt(u32, bt, .little) catch unreachable;
        w.writeAll(&.{ 0x1c, 1, if (c.bootloader) 1 else 3, 0x7f, 2, 9, 9, 0x2e, 1, c.limited_cce, 0x2f, 1, @intFromBool(c.ecdsa) }) catch unreachable;
        c.complete(op, w.buffered());
    }

    pub fn control(c: *Chip, p: []const u8) void {
        if (c.dead) return;
        if (p.len < 3 or p.len != 3 + @as(usize, p[2])) return c.bad("command length");
        const opcode = std.mem.readInt(u16, p[0..2], .little);
        const a = p[3..];
        if (opcode == 0x0c03) {
            c.asleep = false;
            return c.complete(opcode, &.{0});
        }
        if (c.asleep) return;
        switch (opcode) {
            0xfc05 => {
                if (a.len > 1 or (a.len == 1 and a[0] != 0xff)) return c.bad("version parameters");
                c.version(a.len == 1);
            },
            0xfc0d => {
                if (a.len != 0 or !c.bootloader or c.tlv) return c.bad("boot parameters");
                var b = [_]u8{0} ** 23;
                b[4] = 5;
                b[12..18].* = .{ 0x66, 0x55, 0x44, 0x33, 0x22, 0x11 };
                b[21] = c.limited_cce;
                c.complete(opcode, &b);
            },
            0xfc01 => {
                if (a.len != 8) return c.bad("reset parameters");
                if (a[0] == 1) {
                    if (!std.mem.eql(u8, a, &.{ 1, 1, 1, 0, 0, 0, 0, 0 })) c.bad("restart parameters");
                    c.restarted = true;
                    return;
                }
                if (!c.verified) return c.bad("started before the file was checked");
                if (!std.mem.eql(u8, a, &.{ 0, 1, 0, 1, 0x00, 0x48, 0x02, 0x00 })) return c.bad("boot address");
                if (c.will_not_start) return;
                c.bootloader = false;
                c.put(&.{ 0xff, 7, 0x02, 0, 0, 0, 0, 0, 0 });
            },
            0xfc8b => {
                if (c.bootloader) return c.bad("settings before the firmware");
                if (a.len < 1 or a.len != 1 + @as(usize, a[0])) return c.bad("settings record");
                @memcpy(c.ddc[c.ddc_len..][0..a.len], a);
                c.ddc_len += a.len;
                c.complete(opcode, &.{ 0, a[1], a[2] });
            },
            0xfc52 => {
                if (c.bootloader or a.len != 8) return c.bad("event mask");
                c.mask = a[0..8].*;
                c.complete(opcode, &.{0});
            },
            0xfc09 => c.bad("firmware on the control pipe"),
            else => c.bad("unknown command"),
        }
    }

    pub fn bulk(c: *Chip, p: []const u8) void {
        if (c.dead) return;
        if (!c.bootloader) return c.bad("bulk data after the firmware started");
        if (p.len < 4 or p.len != 3 + @as(usize, p[2]) or !std.mem.eql(u8, p[0..2], &.{ 0x09, 0xfc })) return c.bad("piece framing");
        const kind = p[3];
        const d = p[4..];
        const Part = struct { u8, usize, usize };
        const rsa = [_]Part{ .{ 0, 0, 128 }, .{ 3, 128, 128 }, .{ 3, 256, 128 }, .{ 2, 388, 128 }, .{ 2, 516, 128 } };
        const ecdsa = [_]Part{ .{ 0, 644, 128 }, .{ 3, 772, 96 }, .{ 2, 868, 96 } };
        const parts: []const Part = if (c.ecdsa) &ecdsa else &rsa;
        if (c.refuse_piece == c.pieces) return c.complete(0xfc09, &.{0x1f});
        if (c.pieces < parts.len) {
            const want = parts[c.pieces];
            if (kind != want[0] or d.len != want[2] or !std.mem.eql(u8, d, c.file[want[1]..][0..want[2]])) return c.bad("header piece");
        } else {
            const start: usize = if (c.tlv) 964 else 644;
            if (kind != 1 or d.len == 0 or d.len % 4 != 0) return c.bad("payload piece");
            if (start + c.payload_len + d.len > c.file.len or !std.mem.eql(u8, d, c.file[start + c.payload_len ..][0..d.len])) return c.bad("payload bytes");
            // A piece ends a run of whole commands, or fills to 252.
            c.payload_len += d.len;
            var at: usize = start;
            while (at < start + c.payload_len) at += 3 + @as(usize, c.file[at + 2]);
            if (at != start + c.payload_len and d.len != 252) return c.bad("piece cuts a command");
            if (start + c.payload_len == c.file.len) {
                c.verified = !c.bad_signature;
                c.pieces += 1;
                c.complete(0xfc09, &.{0});
                return c.put(&.{ 0xff, 5, 0x06, @intFromBool(c.bad_signature), 0x09, 0xfc, 0 });
            }
        }
        c.pieces += 1;
        c.complete(0xfc09, &.{0});
    }
};
