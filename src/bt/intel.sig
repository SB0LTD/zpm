//! Bringing an Intel Bluetooth controller up: the USB half of the AX201
//! (8087:0026) and the chips that load firmware the same way.
//!
//! These chips start in a small bootloader and forget their firmware when
//! they lose power. The bootloader says what it is (Intel Read Version), the
//! version names a file (ibt-19-0-4.sfi), and the file goes over in signed
//! pieces: its CSS header, the public key, the signature, then the payload,
//! which is itself a run of HCI commands cut where their total is a multiple
//! of four. The bootloader checks the signature, says so in a vendor event,
//! and Intel Reset with the boot address from the file starts the firmware.
//! A few device settings (the .ddc file) follow.
//!
//! `Loader` is a state machine without I/O of its own: `poll` gives the next
//! packet to send and where, `event` takes each HCI event, and nothing in it
//! waits. While the bootloader runs, firmware pieces go out on the bulk pipe
//! and their events may come back on it.
//!
//! The facts are those of FreeBSD's iwmbtfw (BSD-2-Clause); the names are
//! linux-firmware's.

const std = @import("std");

pub const VENDOR: u16 = 0x8087;

/// Intel's vendor commands.
pub const op = struct {
    pub const hci_reset: u16 = 0x0c03;
    pub const reset: u16 = 0xfc01;
    pub const read_version: u16 = 0xfc05;
    pub const secure_send: u16 = 0xfc09;
    pub const read_boot_params: u16 = 0xfc0d;
    /// Never sent by the host: inside the firmware file, it holds the
    /// address to start at.
    pub const write_boot_params: u16 = 0xfc0e;
    pub const write_ddc: u16 = 0xfc8b;
    pub const set_event_mask: u16 = 0xfc52;
};

pub const Error = error{
    NoAnswer,
    CommandRefused,
    BadAnswer,
    UnknownChip,
    /// The bootloader would not acknowledge each piece.
    UnsupportedLoading,
    FirmwareMissing,
    BadFirmware,
    /// The bootloader's check of the whole file failed.
    FirmwareRefused,
    NotStarted,
};

// ── What the chip is ────────────────────────────────────────────────────────

pub const Mode = enum { bootloader, operational };

pub const Version = struct {
    /// Answered in the newer form (type, length, value).
    tlv: bool = false,
    mode: Mode = .operational,
    hw_variant: u8 = 0,
    hw_revision: u8 = 0,
    fw_revision: u8 = 0,
    /// The firmware's build: number, week, year.
    build: [3]u8 = .{ 0, 0, 0 },
    /// The two halves of the radio, for the newer names.
    cnvi_top: u32 = 0,
    cnvr_top: u32 = 0,
    /// The signature the bootloader checks: RSA, or ECDSA.
    ecdsa: bool = false,
    limited_cce: u8 = 0,

    /// Chips whose firmware is in ROM; the files for them only patch it.
    pub fn rom(v: Version) bool {
        return !v.tlv and (v.hw_variant == 7 or v.hw_variant == 8);
    }
};

/// The answer to Read Version (the parameters of its Command Complete).
pub fn parseVersion(p: []const u8) Error!Version {
    if (p.len < 1) return error.BadAnswer;
    if (p[0] != 0) return error.CommandRefused;
    // The old form: ten bytes, platform 0x37.
    if (p.len == 10 and p[1] == 0x37) {
        switch (p[2]) {
            0x07, 0x08 => {},
            0x0b, 0x0c, 0x11...0x14 => {},
            else => return error.UnknownChip,
        }
        const v = Version{
            .hw_variant = p[2],
            .hw_revision = p[3],
            .fw_revision = p[5],
            .build = p[6..9].*,
            .mode = switch (p[4]) {
                0x06 => .bootloader,
                else => .operational,
            },
        };
        if (!v.rom() and p[4] != 0x06 and p[4] != 0x23) return error.BadAnswer;
        return v;
    }
    var v = Version{ .tlv = true };
    var cnvi_bt: u32 = 0;
    var image: u8 = 0;
    var at: usize = 1;
    while (at < p.len) {
        if (at + 2 > p.len or at + 2 + p[at + 1] > p.len) return error.BadAnswer;
        const d = p[at + 2 ..][0..p[at + 1]];
        switch (p[at]) {
            0x10 => if (d.len == 4) {
                v.cnvi_top = std.mem.readInt(u32, d[0..4], .little);
            },
            0x11 => if (d.len == 4) {
                v.cnvr_top = std.mem.readInt(u32, d[0..4], .little);
            },
            0x12 => if (d.len == 4) {
                cnvi_bt = std.mem.readInt(u32, d[0..4], .little);
            },
            0x1c => if (d.len == 1) {
                image = d[0];
            },
            0x1d => if (d.len == 2) {
                v.build[1..3].* = d[0..2].*;
            },
            0x1f => if (d.len == 4) {
                v.build[0] = d[0];
            },
            0x2e => if (d.len == 1) {
                v.limited_cce = d[0];
            },
            0x2f => if (d.len == 1) {
                if (d[0] > 1) return error.UnsupportedLoading;
                v.ecdsa = d[0] == 1;
            },
            else => {},
        }
        at += 2 + d.len;
    }
    if ((cnvi_bt >> 8) & 0xff != 0x37) return error.UnknownChip;
    v.hw_variant = @intCast((cnvi_bt >> 16) & 0x3f);
    v.mode = switch (image) {
        1 => .bootloader,
        3 => .operational,
        else => return error.BadAnswer,
    };
    switch (v.hw_variant) {
        0x11...0x14, 0x17...0x1d => {},
        // (0x1e and later load a second loader first: another scheme)
        else => return error.UnknownChip,
    }
    return v;
}

pub const BootParams = struct {
    dev_revid: u16 = 0,
    limited_cce: u8 = 0,
    /// Low byte first, as HCI writes an address; zeros when none was burnt in.
    address: [6]u8 = .{0} ** 6,

    pub fn parse(p: []const u8) Error!BootParams {
        if (p.len < 1) return error.BadAnswer;
        if (p[0] != 0) return error.CommandRefused;
        if (p.len < 23) return error.BadAnswer;
        return .{ .dev_revid = std.mem.readInt(u16, p[4..6], .little), .address = p[12..18].*, .limited_cce = p[21] };
    }
};

// ── Files ───────────────────────────────────────────────────────────────────

pub const MAX_NAME = 32;
pub const Kind = enum { sfi, ddc };

/// `intel/ibt-19-0-4.sfi`: the file linux-firmware keeps for this chip.
pub fn fileName(out: *[MAX_NAME]u8, v: Version, dev_revid: u16, kind: Kind) ?[]const u8 {
    const ext = @tagName(kind);
    if (v.tlv) return std.fmt.bufPrint(out, "intel/ibt-{x:0>4}-{x:0>4}.{s}", .{ packed4(v.cnvi_top), packed4(v.cnvr_top), ext }) catch null;
    return switch (v.hw_variant) {
        0x0b, 0x0c => std.fmt.bufPrint(out, "intel/ibt-{d}-{d}.{s}", .{ v.hw_variant, dev_revid, ext }) catch null,
        0x11...0x14 => std.fmt.bufPrint(out, "intel/ibt-{d}-{d}-{d}.{s}", .{ v.hw_variant, v.hw_revision, v.fw_revision, ext }) catch null,
        else => null,
    };
}

/// The type and step of one half of the radio, as the names write them.
fn packed4(top: u32) u16 {
    return @intCast(((top & 0x0f000000) >> 16) | ((top & 0xf) << 12) | ((top & 0xff0) >> 4));
}

/// Names that are one file: linux-firmware's own links, and files whose
/// bytes are the same.
const links = [_]struct { name: []const u8, file: []const u8 }{
    .{ .name = "ibt-18-0-1", .file = "ibt-17-0-1" },
    .{ .name = "ibt-18-16-1", .file = "ibt-17-16-1" },
    .{ .name = "ibt-19-0-0", .file = "ibt-19-0-4" },
    .{ .name = "ibt-19-0-1", .file = "ibt-19-0-4" },
    .{ .name = "ibt-19-0-3", .file = "ibt-19-0-4" },
    .{ .name = "ibt-19-16-4", .file = "ibt-19-0-4" },
    .{ .name = "ibt-19-32-0", .file = "ibt-19-0-4" },
    .{ .name = "ibt-19-32-1", .file = "ibt-19-0-4" },
    .{ .name = "ibt-19-32-4", .file = "ibt-19-0-4" },
    .{ .name = "ibt-19-240-1", .file = "ibt-19-0-4" },
    .{ .name = "ibt-19-240-4", .file = "ibt-19-0-4" },
    .{ .name = "ibt-20-1-3", .file = "ibt-20-0-3" },
};

/// The file a name stands for when it is a link; null when it is its own.
pub fn linkedName(out: *[MAX_NAME]u8, name: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, name, "intel/") or name.len < 10) return null;
    const stem = name[6 .. name.len - 4];
    for (links) |l| if (std.mem.eql(u8, l.name, stem)) {
        return std.fmt.bufPrint(out, "intel/{s}{s}", .{ l.file, name[name.len - 4 ..] }) catch null;
    };
    return null;
}

const RSA_HEADER = 644;
const ECDSA_HEADER = 320;

/// A firmware file, checked before any of it is sent.
pub const Firmware = struct {
    data: []const u8,
    payload: usize,
    ecdsa: bool,
    boot_address: u32,
    /// Its own build: number, week, year.
    build: [3]u8,

    pub fn parse(data: []const u8, v: Version) Error!Firmware {
        // Chips from 0x17 on carry both headers in one file.
        const both = v.tlv and v.hw_variant >= 0x17;
        const start: usize = if (both) RSA_HEADER + ECDSA_HEADER else RSA_HEADER;
        if (data.len <= start) return error.BadFirmware;
        if (std.mem.readInt(u32, data[8..12], .little) != 0x00010000) return error.BadFirmware;
        if (both and (data[RSA_HEADER] != 6 or std.mem.readInt(u32, data[RSA_HEADER + 8 ..][0..4], .little) != 0x00020000)) return error.BadFirmware;
        if (v.ecdsa and !both) return error.BadFirmware;
        var f = Firmware{ .data = data, .payload = start, .ecdsa = v.ecdsa, .boot_address = 0, .build = .{ 0, 0, 0 } };
        var found = false;
        var at = start;
        while (at < data.len) {
            if (at + 3 > data.len) return error.BadFirmware;
            const len = data[at + 2];
            if (at + 3 + len > data.len) return error.BadFirmware;
            if (std.mem.readInt(u16, data[at..][0..2], .little) == op.write_boot_params and len >= 7) {
                f.boot_address = std.mem.readInt(u32, data[at + 3 ..][0..4], .little);
                f.build = data[at + 7 ..][0..3].*;
                found = true;
            }
            at += 3 + @as(usize, len);
        }
        if (!found or (at - start) % 4 != 0) return error.BadFirmware;
        return f;
    }
};

// ── The loader ──────────────────────────────────────────────────────────────

/// Where a packet goes: the control pipe as an HCI command, or the bulk
/// pipe (the bootloader takes firmware there, which is much faster).
pub const Pipe = enum { control, bulk };
pub const Out = struct { pipe: Pipe, data: []const u8 };

/// Where firmware files come from: the whole file, or null.
pub const Files = struct { ctx: *anyopaque, find: *const fn (*anyopaque, []const u8) ?[]const u8 };

pub const State = enum {
    version,
    /// No answer: an HCI Reset, then the version again.
    wake,
    version_old,
    boot_params,
    header,
    payload,
    checking,
    starting,
    ddc,
    version_after,
    event_mask,
    ready,
    /// A failed load: the chip is told to restart its bootloader (it leaves
    /// the bus and comes back), then `failed`.
    giving_up,
    failed,
};

const COMMAND_US = 2_000_000;
const CHECK_US = 5_000_000;
const START_US = 2_000_000;

pub const Loader = struct {
    files: Files,
    state: State = .version,
    version: Version = .{},
    boot: BootParams = .{},
    firmware: Firmware = undefined,
    /// The name asked for last (for the log, when it is missing).
    name_buf: [MAX_NAME]u8 = undefined,
    name_len: usize = 0,
    why: ?Error = null,
    /// The status byte or result that came with `why`.
    code: u8 = 0,
    /// The firmware was loaded by this run (it was not there already).
    loaded: bool = false,
    ddc_records: u8 = 0,

    waiting: bool = false,
    waiting_for: u16 = 0,
    deadline: u64 = 0,
    now: u64 = 0,
    retried: bool = false,
    /// Header pieces sent, then the payload's place in the file.
    piece: usize = 0,
    at: usize = 0,
    run_end: usize = 0,
    checked: ?u8 = null,
    started: bool = false,
    ddc: []const u8 = "",
    buf: [3 + 253]u8 = undefined,

    pub fn name(l: *const Loader) []const u8 {
        return l.name_buf[0..l.name_len];
    }

    pub fn done(l: *const Loader) bool {
        return l.state == .ready or l.state == .failed;
    }

    /// Payload sent, of all of it, in thousandths.
    pub fn progress(l: *const Loader) u32 {
        if (l.state != .payload or l.firmware.data.len == 0) return if (l.loaded) 1000 else 0;
        return @intCast(@as(u64, l.at) * 1000 / l.firmware.data.len);
    }

    /// The next packet to send, when there is one. Send it before the next
    /// call: it is the loader's own buffer.
    pub fn poll(l: *Loader, now: u64) ?Out {
        l.now = now;
        if (l.state == .checking) if (l.checked) |r| {
            if (r != 0) {
                l.code = r;
                l.fail(error.FirmwareRefused);
            } else l.enter(.starting);
        };
        if (l.state == .starting and l.started) {
            l.waiting = false;
            l.loaded = true;
            l.enter(.ddc);
            l.openDdc();
        }
        if (l.waiting) {
            if (now < l.deadline) return null;
            l.waiting = false;
            l.timedOut();
        }
        switch (l.state) {
            .version, .version_after => return l.command(op.read_version, if (l.version.tlv or l.state == .version) &.{0xff} else &.{}),
            .version_old => return l.command(op.read_version, &.{}),
            .wake => return l.command(op.hci_reset, &.{}),
            .boot_params => return l.command(op.read_boot_params, &.{}),
            .header, .payload => return l.nextPiece(),
            .checking => {
                l.wait(0, CHECK_US);
                return null;
            },
            .starting => {
                // Soft reset, patches on, at the address given. Only the
                // started firmware's own event answers it.
                var p = [8]u8{ 0, 1, 0, 1, 0, 0, 0, 0 };
                std.mem.writeInt(u32, p[4..8], l.firmware.boot_address, .little);
                const o = l.command(op.reset, &p);
                l.wait(op.reset, START_US);
                return o;
            },
            .ddc => {
                if (l.ddc.len > 0) {
                    const n = 1 + @as(usize, l.ddc[0]);
                    if (n <= l.ddc.len and n <= 253) {
                        const o = l.command(op.write_ddc, l.ddc[0..n]);
                        l.ddc = l.ddc[n..];
                        l.ddc_records += 1;
                        return o;
                    }
                }
                l.enter(.version_after);
                return l.poll(now);
            },
            .event_mask => return l.command(op.set_event_mask, &.{ 0x87, 0x0c, 0, 0, 0, 0, 0, 0 }),
            .giving_up => {
                const o = l.command(op.reset, &.{ 1, 1, 1, 0, 0, 0, 0, 0 });
                l.waiting = false;
                l.state = .failed;
                return o;
            },
            .ready, .failed => return null,
        }
    }

    /// Any HCI event, whole, from either pipe.
    pub fn event(l: *Loader, e: []const u8) void {
        if (e.len < 2 or e.len < 2 + @as(usize, e[1])) return;
        const p = e[2..][0..e[1]];
        switch (e[0]) {
            0x0e => if (p.len >= 3) l.answered(std.mem.readInt(u16, p[1..3], .little), p[3..]),
            0x0f => if (p.len >= 4 and p[0] != 0) l.answered(std.mem.readInt(u16, p[2..4], .little), p[0..1]),
            0xff => if (p.len >= 1) switch (p[0]) {
                0x02 => if (l.state == .starting) {
                    l.started = true;
                },
                0x06 => if (p.len >= 2 and (l.state == .payload or l.state == .checking or l.state == .header)) {
                    l.checked = p[1];
                },
                else => {},
            },
            else => {},
        }
    }

    // ── Inside ──────────────────────────────────────────────────────────────

    fn enter(l: *Loader, s: State) void {
        l.state = s;
        l.waiting = false;
    }

    fn wait(l: *Loader, opcode: u16, us: u64) void {
        l.waiting = true;
        l.waiting_for = opcode;
        l.deadline = l.now + us;
    }

    fn fail(l: *Loader, e: Error) void {
        l.why = e;
        const loading = switch (l.state) {
            .header, .payload, .checking, .starting => true,
            else => false,
        };
        l.enter(if (loading) .giving_up else .failed);
    }

    fn frame(l: *Loader, opcode: u16, kind: ?u8, params: []const u8) []const u8 {
        std.mem.writeInt(u16, l.buf[0..2], opcode, .little);
        var n: usize = 3;
        if (kind) |k| {
            l.buf[3] = k;
            n = 4;
        }
        @memcpy(l.buf[n..][0..params.len], params);
        n += params.len;
        l.buf[2] = @intCast(n - 3);
        return l.buf[0..n];
    }

    fn command(l: *Loader, opcode: u16, params: []const u8) Out {
        l.wait(opcode, COMMAND_US);
        return .{ .pipe = .control, .data = l.frame(opcode, null, params) };
    }

    fn piecePacket(l: *Loader, kind: u8, data: []const u8) Out {
        l.wait(op.secure_send, COMMAND_US);
        return .{ .pipe = .bulk, .data = l.frame(op.secure_send, kind, data) };
    }

    fn nextPiece(l: *Loader) ?Out {
        const f = &l.firmware;
        if (l.state == .header) {
            const Part = struct { u8, u16, u16 };
            // (type, place, length; four bytes of the RSA key's exponent
            // are left out: the bootloader has its own)
            const rsa = [_]Part{ .{ 0, 0, 128 }, .{ 3, 128, 128 }, .{ 3, 256, 128 }, .{ 2, 388, 128 }, .{ 2, 516, 128 } };
            const ecdsa = [_]Part{ .{ 0, 644, 128 }, .{ 3, 772, 96 }, .{ 2, 868, 96 } };
            const parts: []const Part = if (f.ecdsa) &ecdsa else &rsa;
            if (l.piece < parts.len) {
                const part = parts[l.piece];
                l.piece += 1;
                return l.piecePacket(part[0], f.data[part[1]..][0..part[2]]);
            }
            l.at = f.payload;
            l.run_end = f.payload;
            l.state = .payload;
        }
        if (l.at == l.run_end) {
            if (l.at == f.data.len) {
                l.enter(.checking);
                return l.poll(l.now);
            }
            // Whole commands until their total is a multiple of four
            // (parse made sure the last run is one).
            while (l.run_end < f.data.len) {
                l.run_end += 3 + @as(usize, f.data[l.run_end + 2]);
                if ((l.run_end - l.at) % 4 == 0) break;
            }
        }
        const n = @min(l.run_end - l.at, 252);
        const o = l.piecePacket(1, f.data[l.at..][0..n]);
        l.at += n;
        return o;
    }

    fn answered(l: *Loader, opcode: u16, p: []const u8) void {
        if (!l.waiting or opcode != l.waiting_for) return;
        l.waiting = false;
        const status: u8 = if (p.len > 0) p[0] else 0xff;
        switch (l.state) {
            .wake => l.state = .version,
            .version, .version_old, .version_after => {
                const v = parseVersion(p) catch |e| {
                    if (l.state == .version_after) return l.enter(.event_mask); // (it runs; only the log misses it)
                    l.code = status;
                    return l.fail(e);
                };
                if (l.state == .version_after) {
                    l.version.build = v.build;
                    return l.enter(.event_mask);
                }
                l.version = v;
                // These answer in the new form once their firmware runs,
                // but their files are named by the old one.
                if (v.tlv and v.hw_variant < 0x17) {
                    if (l.state == .version) return l.enter(.version_old);
                    return l.fail(error.BadAnswer);
                }
                if (v.rom()) return l.enter(.ready); // (its ROM works unpatched)
                if (v.mode == .operational) return l.enter(.event_mask);
                if (!v.tlv) return l.enter(.boot_params);
                l.boot.limited_cce = v.limited_cce;
                l.begin();
            },
            .boot_params => {
                l.boot = BootParams.parse(p) catch |e| {
                    l.code = status;
                    return l.fail(e);
                };
                l.begin();
            },
            .header, .payload => if (status != 0) {
                l.code = status;
                l.fail(error.CommandRefused);
            },
            .starting => {
                // (no answer is due; a refusal is one)
                if (status != 0) {
                    l.code = status;
                    l.fail(error.CommandRefused);
                } else l.wait(op.reset, START_US);
            },
            // The settings and the mask are extras: it works without them.
            .ddc => {},
            .event_mask => l.enter(.ready),
            else => {},
        }
    }

    fn timedOut(l: *Loader) void {
        switch (l.state) {
            .version => if (!l.retried) {
                l.retried = true;
                l.state = .wake;
            } else l.fail(error.NoAnswer),
            .wake => l.state = .version,
            .ddc => l.ddc = "",
            .version_after => l.enter(.event_mask),
            .event_mask => l.enter(.ready),
            .starting => l.fail(error.NotStarted),
            else => l.fail(error.NoAnswer),
        }
    }

    fn find(l: *Loader, kind: Kind) ?[]const u8 {
        const n = fileName(&l.name_buf, l.version, l.boot.dev_revid, kind) orelse {
            l.name_len = 0;
            return null;
        };
        l.name_len = n.len;
        if (l.files.find(l.files.ctx, n)) |f| return f;
        var other: [MAX_NAME]u8 = undefined;
        return l.files.find(l.files.ctx, linkedName(&other, n) orelse return null);
    }

    fn begin(l: *Loader) void {
        l.code = l.boot.limited_cce;
        if (l.boot.limited_cce != 0) return l.fail(error.UnsupportedLoading);
        const data = l.find(.sfi) orelse return l.fail(error.FirmwareMissing);
        l.firmware = Firmware.parse(data, l.version) catch |e| return l.fail(e);
        l.piece = 0;
        l.checked = null;
        l.started = false;
        l.enter(.header);
    }

    fn openDdc(l: *Loader) void {
        l.ddc = l.find(.ddc) orelse "";
    }
};
