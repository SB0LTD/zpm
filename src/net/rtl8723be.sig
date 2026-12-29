//! RTL8723BE PCIe (10ec:b723). Host-independent firmware bootstrap,
//! receive bounds, network discovery and CCMP for the Galaxy station.
//! Register references: Realtek rtl8723be/{reg.h,pwrseq.h} and rtl8723com
//! firmware protocol. The distribution supplies the unmodified v36 image.
const std = @import("std");

pub const path = "lib/firmware/rtlwifi/rtl8723befw_36.bin";
pub const RadioSwitch = enum { enabled, blocked, unavailable };
const multi_func_ctrl = 0x68;
const gpio9_rf_off = 0x08;

/// The HP 103c:804c routes its wireless control through the platform,
/// with the chip's GPIO9 RF-off input unselected on a working handoff.
pub fn radioSwitchConfig(subsystem: u32, multi_func: u8) u8 {
    if (subsystem == 0x804c103c and multi_func != 0xff) return multi_func & ~@as(u8, gpio9_rf_off);
    return multi_func;
}

test "HP WLAN power-up selects its working radio control without another OS" {
    try std.testing.expectEqual(@as(u8, 0x04), radioSwitchConfig(0x804c103c, 0x0c));
    try std.testing.expectEqual(@as(u8, 0x85), radioSwitchConfig(0x804c103c, 0x8d));
    try std.testing.expectEqual(@as(u8, 0x0c), radioSwitchConfig(0x804d103c, 0x0c));
    try std.testing.expectEqual(@as(u8, 0xff), radioSwitchConfig(0x804c103c, 0xff));
}

/// PCIe default polarity. GPIO9 is an active-low radio switch input when
/// the WLAN hardware RF-off source is enabled in MULTI_FUNC_CTRL.
pub fn radioSwitch(multi_func: u8, gpio_input: u8) RadioSwitch {
    if (multi_func == 0xff) return .unavailable;
    if (multi_func & gpio9_rf_off == 0 or gpio_input & 0x02 != 0) return .enabled;
    return .blocked;
}

test "RTL8723BE reports the HP hardware switch and ignores an unused GPIO9" {
    try std.testing.expectEqual(RadioSwitch.blocked, radioSwitch(0x0c, 0));
    try std.testing.expectEqual(RadioSwitch.enabled, radioSwitch(0x0c, 2));
    try std.testing.expectEqual(RadioSwitch.enabled, radioSwitch(0x04, 0));
    try std.testing.expectEqual(RadioSwitch.unavailable, radioSwitch(0xff, 0xff));
}

const download = 0x80;
const page_size = 4096;
pub const BoardRf = struct {
    crystal: u6 = 0x20,
    auxiliary: bool = false,
};

pub fn boardRf(physical: []const u8) ?BoardRf {
    var logical: [512]u8 = @splat(0xff);
    var pos: usize = 0;
    while (pos < physical.len) {
        const header = physical[pos];
        pos += 1;
        if (header == 0xff) break;
        var section: usize = header >> 4;
        var disabled = header & 15;
        if (header & 31 == 15) {
            if (pos == physical.len) return null;
            const ext = physical[pos];
            pos += 1;
            section = (@as(usize, ext & 0xf0) >> 1) | (header >> 5);
            disabled = ext & 15;
        }
        for (0..4) |word_index| {
            if (disabled & (@as(u8, 1) << @intCast(word_index)) != 0) continue;
            if (pos + 2 > physical.len) return null;
            const offset = section * 8 + word_index * 2;
            if (offset + 2 <= logical.len) logical[offset..][0..2].* = physical[pos..][0..2].*;
            pos += 2;
        }
    }
    if (logical[0] != 0x29 or logical[1] != 0x81) return null;
    return .{
        .crystal = if (logical[0xb9] == 0xff) 0x20 else @truncate(logical[0xb9]),
        .auxiliary = logical[0xc3] != 0xff and logical[0xc3] & 0x40 != 0,
    };
}

test "board RF settings decode extended OTP sections and later overrides" {
    const physical = [_]u8{ 0x0e, 0x29, 0x81, 0xef, 0x2e, 0, 0x19, 0x0f, 0x3d, 0, 0x40, 0xef, 0x2e, 0, 0x27, 0xff };
    const board = boardRf(&physical).?;
    try std.testing.expect(board.crystal == 0x27 and board.auxiliary);
    try std.testing.expect(boardRf(physical[0..4]) == null);
    try std.testing.expect(boardRf(&.{0xff}) == null);
}
pub const Error = error{ MacSetup, MacStopTimeout, BadFirmware, NoDevice, PowerTimeout, MacTimeout, ChecksumTimeout, BootTimeout };

pub fn payload(blob: []const u8) Error![]const u8 {
    if (blob.len != 31762 or std.mem.readInt(u16, blob[0..2], .little) != 0x5301 or
        std.mem.readInt(u16, blob[4..6], .little) != 36 or
        std.mem.readInt(u16, blob[12..14], .little) != blob.len - 32) return error.BadFirmware;
    const expected = [_]u8{ 0xad, 0xba, 0x42, 0xad, 0xe5, 0x55, 0xa5, 0xe4, 0x38, 0x33, 0x73, 0xb7, 0x67, 0x06, 0x44, 0x3f, 0x27, 0xbf, 0x0f, 0x00, 0x6f, 0xbc, 0x29, 0x6a, 0x64, 0x0c, 0x71, 0x55, 0x19, 0x2f, 0xeb, 0xf2 };
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(blob, &digest, .{});
    if (!std.mem.eql(u8, &digest, &expected)) return error.BadFirmware;
    return blob[32..];
}

pub fn Driver(comptime Io: type) type {
    return struct {
        io: *Io,
        const Self = @This();

        fn stage(self: Self, comptime name: []const u8) void {
            if (@hasDecl(Io, "progress")) self.io.progress(name);
        }

        fn change(self: Self, reg: u16, clear: u8, set: u8) void {
            self.io.put(reg, (self.io.get(reg) & ~clear) | set);
        }

        fn wait(self: Self, reg: u16, mask: u8, target: u8, timeout: Error) Error!void {
            for (0..5000) |_| {
                const value = self.io.get(reg);
                if (value == 0xff) return error.NoDevice;
                if (value & mask == target) return;
                self.io.delay(20);
            }
            return timeout;
        }

        fn power(self: Self) Error!void {
            if (self.io.get(0x05) == 0xff) return error.NoDevice;
            self.io.put(0x1c, 0);
            self.change(5, 0x9c, 0);
            self.change(0x75, 0, 1);
            self.wait(6, 2, 2, error.PowerTimeout) catch |err| {
                self.change(0x75, 1, 0);
                return err;
            };
            self.change(0x75, 1, 0);
            self.change(6, 0, 1);
            self.change(5, 0x98, 1);
            try self.wait(5, 1, 0, error.MacTimeout);
            self.change(0x10, 0, 0x40);
            // GPIO9 is a radio switch only when platform firmware selected
            // it as the RF-off source. The HP leaves this bit clear with
            // GPIO9 low. Setting it here would shut off an enabled radio.
            if (self.io.get(multi_func_ctrl) & gpio9_rf_off != 0) {
                self.change(0x49, 0, 2);
                self.change(0x63, 0, 2);
                self.change(0x62, 2, 0);
                self.change(0x58, 0, 1);
                self.change(0x5a, 0, 2);
                self.change(0x69, 0, 0x40);
            }
            self.change(4, 0, 0x10);
            self.change(8, 0, 8);
            self.change(0x41, 0x10, 0);
            self.io.word(0xb0, 0);
            self.io.word(0xb8, 0);
        }

        fn resetMcu(self: Self) void {
            self.change(0x1d, 1, 0);
            self.change(3, 4, 0);
            self.io.delay(50);
            self.change(0x1d, 0, 1);
            self.change(3, 0, 4);
        }

        fn stopMac(self: Self) Error!void {
            // RTL8723B PCIe ACT -> LPS -> card emulation -> card disabled.
            // The caller has kept PCI bus mastering off during bring-up.
            self.stage("resetting active radio hardware");
            self.io.put(0x1c, 0);
            self.io.put(0x301, 0xff);
            self.io.put(0x522, 0xff);
            for ([_]u16{ 0x5f8, 0x5f9, 0x5fa, 0x5fb }) |reg| {
                try self.wait(reg, 0xff, 0, error.MacStopTimeout);
            }
            self.change(2, 1, 0);
            self.io.delay(1);
            self.change(2, 2, 0);
            self.io.put(0x100, 3);
            self.change(0x101, 2, 0);
            self.change(0x553, 0, 0x20);
            self.change(3, 4, 0);
            self.io.put(download, 0);
            self.io.put(0x1f, 0);
            self.change(0x4f, 1, 0);
            if (self.io.get(multi_func_ctrl) & gpio9_rf_off != 0) self.change(0x49, 2, 0);
            self.change(5, 1, 2);
            try self.wait(5, 2, 0, error.MacStopTimeout);
            self.change(0x10, 0x40, 0);
            self.change(5, 0, 4);
            self.change(0x1d, 1, 0);
            self.change(0x1d, 0, 1);
            self.io.put(0x1c, 0x0e);
        }

        fn upload(self: Self, data: []const u8) Error!void {
            if (data.len == 0 or data.len > 8 * page_size) return error.BadFirmware;
            if (self.io.get(download) & 0x80 != 0) {
                self.resetMcu();
                self.io.put(download, 0);
            }
            self.change(3, 0, 4);
            self.change(download, 0, 5); // enable, acknowledge stale checksum
            self.change(download + 2, 8, 0);
            self.stage("uploading firmware");
            var pos: usize = 0;
            while (pos < data.len) : (pos += 4) {
                const off = pos % page_size;
                if (off == 0) self.change(download + 2, 7, @intCast(pos / page_size));
                var chunk = [_]u8{0} ** 4;
                const n = @min(4, data.len - pos);
                @memcpy(chunk[0..n], data[pos..][0..n]);
                self.io.word(@intCast(0x1000 + off), std.mem.readInt(u32, &chunk, .little));
            }
            // Do not echo the write-one-to-clear checksum bit.
            self.change(download, 5, 0);
            self.io.put(download + 1, 0);
            self.stage("checking firmware");
            try self.wait(download, 4, 4, error.ChecksumTimeout);
            self.change(download, 0x44, 2);
            self.resetMcu();
            self.stage("waiting for firmware ready");
            try self.wait(download, 0x40, 0x40, error.BootTimeout);
        }

        fn boot(self: Self, data: []const u8) Error!void {
            self.stage("waking adapter");
            try self.power();
            // PCI needs its packet memory and MAC clocks before MCU startup.
            if (@hasDecl(Io, "prepareMac")) {
                self.stage("preparing packet memory");
                if (!self.io.prepareMac()) return error.MacSetup;
            }
            try self.upload(data);
            self.stage("firmware ready");
        }

        pub fn start(self: Self, blob: []const u8) Error!void {
            const data = try payload(blob);
            if (self.io.get(5) == 0xff) return error.NoDevice;
            const cr = self.io.get(0x100);
            if (cr != 0 and cr != 0xea) try self.stopMac();
            try self.boot(data);
        }

        pub fn restart(self: Self, blob: []const u8) Error!void {
            const data = try payload(blob);
            try self.stopMac();
            try self.boot(data);
        }
    };
}

const Model = struct {
    regs: [4096]u8 = @splat(0),
    ram: [32768]u8 = @splat(0xaa),
    checksum: bool = true,
    boot: bool = true,
    stuck: bool = false,
    mac_stops: usize = 0,
    writes: usize = 0,
    fn get(m: *Model, reg: u16) u8 {
        return m.regs[reg];
    }
    fn put(m: *Model, reg: u16, v: u8) void {
        m.writes += 1;
        m.regs[reg] = v;
        if (reg == 5 and !m.stuck) m.regs[5] &= 0xfe;
        if (reg == 5 and !m.stuck and v & 2 != 0) {
            m.mac_stops += 1;
            m.regs[5] &= 0xfd;
        }
        if (reg == download) {
            m.regs[reg] &= 0xfb;
            if (v & 1 == 0 and m.checksum) m.regs[reg] |= 4;
        }
        if (reg == 3 and v & 4 != 0 and m.regs[download] & 2 != 0 and m.boot) m.regs[download] |= 0xc0;
    }
    fn word(m: *Model, reg: u16, v: u32) void {
        if (reg < 0x1000) return;
        const pos = @as(usize, m.regs[download + 2] & 7) * page_size + reg - 0x1000;
        std.mem.writeInt(u32, m.ram[pos..][0..4], v, .little);
    }
    fn delay(_: *Model, _: u32) void {}
};

test "RTL8723BE rejects incorrect firmware before register writes" {
    var m = Model{};
    const d = Driver(Model){ .io = &m };
    try std.testing.expectError(error.BadFirmware, d.start("bad"));
    try std.testing.expectEqual(@as(usize, 0), m.writes);
}

test "RTL8723BE power, page selection, padding and warm restart" {
    var m = Model{};
    m.regs[6] = 2;
    m.regs[download] = 0x80;
    const d = Driver(Model){ .io = &m };
    try d.power();
    var bytes: [31730]u8 = undefined;
    for (&bytes, 0..) |*v, i| v.* = @truncate(i ^ (i >> 12));
    try d.upload(&bytes);
    try std.testing.expectEqualSlices(u8, &bytes, m.ram[0..bytes.len]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0xaa }, m.ram[bytes.len..][0..3]);
    try std.testing.expect(m.regs[download] & 0x43 == 0x42);
}

test "RTL8723BE reports the failed stage with bounded polling" {
    var m = Model{};
    const d = Driver(Model){ .io = &m };
    try std.testing.expectError(error.PowerTimeout, d.power());
    try std.testing.expect(m.regs[0x75] & 1 == 0);
    m.regs[6] = 2;
    m.stuck = true;
    try std.testing.expectError(error.MacTimeout, d.power());
    m.checksum = false;
    try std.testing.expectError(error.ChecksumTimeout, d.upload("test"));
    m.boot = false;
    m.checksum = true;
    try std.testing.expectError(error.BootTimeout, d.upload("test"));
    m.regs[5] = 0xff;
    try std.testing.expectError(error.NoDevice, d.power());
}

test "RTL8723BE warm shutdown waits for idle before resetting MAC and MCU" {
    var m = Model{};
    const d = Driver(Model){ .io = &m };
    m.regs[3] = 4;
    m.regs[download] = 0x80;
    m.regs[0x5fb] = 1;
    try std.testing.expectError(error.MacStopTimeout, d.stopMac());
    try std.testing.expect(m.regs[3] & 4 != 0 and m.mac_stops == 0);
    m.regs[0x5fb] = 0;
    try d.stopMac();
    try std.testing.expect(m.mac_stops == 1 and m.regs[0x301] == 0xff and m.regs[0x522] == 0xff);
    try std.testing.expect(m.regs[5] & 4 != 0 and m.regs[3] & 4 == 0 and m.regs[0x1c] == 0x0e);
    m.regs[6] = 2;
    try d.power();
    try std.testing.expect(m.regs[5] & 7 == 0 and m.regs[0x10] & 0x40 != 0);
}

test "RTL8723BE power and retry preserve the platform selection of GPIO9" {
    for ([_]u8{ 0x04, 0x0c }) |policy| {
        var m = Model{};
        m.regs[6] = 2;
        m.regs[0x62] = 2;
        m.regs[multi_func_ctrl] = policy;
        const d = Driver(Model){ .io = &m };
        const expected: RadioSwitch = if (policy == 0x04) .enabled else .blocked;
        for (0..2) |attempt| {
            if (attempt != 0) try d.stopMac();
            try d.boot("firmware fixture");
            try std.testing.expectEqual(policy, m.regs[multi_func_ctrl]);
            try std.testing.expectEqual(expected, radioSwitch(m.regs[multi_func_ctrl], m.regs[0x60]));
            try std.testing.expectEqual(RadioSwitch.enabled, radioSwitch(m.regs[multi_func_ctrl], 2));
            try std.testing.expectEqual(@as(u8, if (policy == 0x04) 2 else 0), m.regs[0x62] & 2);
        }
    }
}

// CCMP-128 for three-address infrastructure data frames. Authenticate before
// returning plaintext or advancing the receive packet number.
const Block = [16]u8;
const zero = [_]u8{0} ** 16;
fn absorb(aes: anytype, state: *Block, bytes: []const u8) void {
    for (bytes, 0..) |v, i| state[i] ^= v;
    const prev = state.*;
    aes.encrypt(state, &prev);
}

pub fn ccmp(key: Block, hdr: []const u8, pn: u48, data: []u8, tag: *[8]u8, decrypt: bool) bool {
    if (pn == 0 or data.len > 4096 or (hdr.len != 24 and hdr.len != 26)) return false;
    if ((hdr[0] & 0x80 != 0) != (hdr.len == 26)) return false;
    const tid = if (hdr.len == 26) hdr[24] & 15 else 0;
    const aes = std.crypto.core.aes.Aes128.initEnc(key);
    var b = zero;
    b[0] = 0x59;
    b[1] = tid;
    @memcpy(b[2..8], hdr[10..16]);
    std.mem.writeInt(u48, b[8..14], pn, .big);
    std.mem.writeInt(u16, b[14..16], @intCast(data.len), .big);
    var state: Block = undefined;
    aes.encrypt(&state, &b);
    var aad = [_]u8{0} ** 32;
    aad[1] = @intCast(hdr.len - 2);
    aad[2] = hdr[0] & 0x8f;
    aad[3] = hdr[1] & 0xc7;
    @memcpy(aad[4..22], hdr[4..22]);
    aad[22] = hdr[22] & 15;
    aad[24] = tid;
    absorb(aes, &state, aad[0..16]);
    absorb(aes, &state, aad[16..32]);
    b[0] = 1;
    var stream: Block = undefined;
    var i: usize = 0;
    while (i < data.len) : (i += 16) {
        const part = data[i..@min(data.len, i + 16)];
        std.mem.writeInt(u16, b[14..16], @intCast(i / 16 + 1), .big);
        aes.encrypt(&stream, &b);
        if (!decrypt) absorb(aes, &state, part);
        for (part, 0..) |*v, j| v.* ^= stream[j];
        if (decrypt) absorb(aes, &state, part);
    }
    @memset(b[14..16], 0);
    aes.encrypt(&stream, &b);
    var delta: u8 = 0;
    for (0..8) |j| {
        const v = state[j] ^ stream[j];
        if (decrypt) {
            delta |= tag[j] ^ v;
        } else tag[j] = v;
    }
    if (delta != 0) @memset(data, 0);
    return delta == 0;
}

pub const Replay = struct {
    last: [17]u48 = @splat(0),
    pub fn open(self: *Replay, key: Block, id: u2, hdr: []const u8, body: []u8) ?[]u8 {
        if (body.len < 16 or (hdr.len != 24 and hdr.len != 26) or body[2] != 0 or body[3] != ((@as(u8, id) << 6) | 0x20)) return null;
        const tid = if (hdr.len == 26) hdr[24] & 15 else 16;
        const pn = std.mem.readInt(u16, body[0..2], .little) | (@as(u48, std.mem.readInt(u32, body[4..8], .little)) << 16);
        const payload_bytes = body[8 .. body.len - 8];
        if (pn <= self.last[tid] or !ccmp(key, hdr, pn, payload_bytes, body[body.len - 8 ..][0..8], true)) return null;
        self.last[tid] = pn;
        return payload_bytes;
    }
};

test "CCMP independent AESCCM vector, tamper and replay" {
    var key: Block = undefined;
    for (&key, 0..) |*v, i| v.* = @intCast(i);
    var h: [24]u8 = undefined;
    _ = try std.fmt.hexToBytes(&h, "0841000000112233445566778899aabbccddeeff00111000");
    var buf = [_]u8{0} ** 53;
    buf[0] = 7;
    buf[3] = 32;
    for (buf[8..45], 0..) |*v, i| v.* = @intCast(i);
    try std.testing.expect(ccmp(key, &h, 7, buf[8..45], buf[45..53], false));
    var expected: [45]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected, "a412688d8fd8a2ac41ba72c2f4eed2218f5c300b564a2aa663409a045c9a43c70f4ffd4bc12f2247650b944b24");
    try std.testing.expectEqualSlices(u8, &expected, buf[8..]);
    var window = Replay{};
    var copy = buf;
    copy[10] ^= 1;
    try std.testing.expect(window.open(key, 0, &h, &copy) == null);
    copy = buf;
    const plain = window.open(key, 0, &h, &copy).?;
    for (plain, 0..) |v, i| try std.testing.expect(v == i);
    try std.testing.expect(window.open(key, 0, &h, &buf) == null);
}

pub const Bss = struct {
    mac: [6]u8,
    name: [32]u8 = @splat(0),
    len: u8 = 0,
    channel: u8,
    bars: u8,
    rsn: [255]u8 = @splat(0),
    rsn_len: u8 = 0,
    pub fn ssid(self: *const Bss) []const u8 {
        return self.name[0..self.len];
    }
};
fn suite(ies: *[]const u8, want: u8) bool {
    if (ies.len < 2) return false;
    const n = std.mem.readInt(u16, ies.*[0..2], .little);
    if (n == 0 or n > (ies.len - 2) / 4) return false;
    ies.* = ies.*[2..];
    var ok = false;
    for (0..n) |_| {
        if (std.mem.eql(u8, ies.*[0..4], &.{ 0, 15, 172, want })) ok = true;
        ies.* = ies.*[4..];
    }
    return ok;
}
pub fn beacon(f: []const u8, ch: u8, bars: u8) ?Bss {
    if (f.len < 36 or (f[0] != 0x80 and f[0] != 0x50) or f[1] & 3 != 0 or f[16] & 1 != 0 or f[34] & 3 != 1 or !std.mem.eql(u8, f[10..16], f[16..22])) return null;
    var ap = Bss{ .mac = f[16..22].*, .channel = ch, .bars = bars };
    var rest = f[36..];
    while (rest.len != 0) {
        if (rest.len < 2 or rest[1] > rest.len - 2) return null;
        const el = rest[2..][0..rest[1]];
        switch (rest[0]) {
            0 => {
                if (el.len == 0 or el.len > 32 or ap.len != 0) return null;
                ap.len = @intCast(el.len);
                @memcpy(ap.name[0..el.len], el);
            },
            3 => {
                if (el.len != 1 or el[0] != ch) return null;
            },
            48 => {
                if (ap.rsn_len != 0 or el.len > 253 or !std.mem.startsWith(u8, el, &.{ 1, 0, 0, 15, 172, 4 })) return null;
                var suites = el[6..];
                if (!suite(&suites, 4) or !suite(&suites, 2) or suites.len == 1 or (suites.len >= 2 and suites[0] & 64 != 0)) return null;
                ap.rsn_len = @intCast(el.len + 2);
                @memcpy(ap.rsn[0..ap.rsn_len], rest[0..ap.rsn_len]);
            },
            else => {},
        }
        rest = rest[2 + el.len ..];
    }
    if (ap.len == 0 or (f[34] & 16 != 0) != (ap.rsn_len != 0)) return null;
    return ap;
}

pub fn rxRange(d: u32) ?struct { start: usize, end: usize } {
    if (d & 0x8000c000 != 0 or d & 0x30000000 != 0x30000000) return null;
    const off = ((d >> 16) & 15) * 8 + ((d >> 24) & 3);
    const len = d & 0x3fff;
    if (len < 28 or off + len > 4096) return null;
    return .{ .start = off, .end = off + len - 4 };
}

/// A full ring can recover after buffers are reposted. A lost DMA engine
/// keeps packets queued with no descriptor progress after that grace period.
pub const RxWatch = struct {
    suspect_since: ?u64 = null,

    pub fn stalled(watch: *RxWatch, now: u64, pending: u8, progressed: bool, pressure: bool) bool {
        if (pending == 0) {
            watch.suspect_since = null;
            return false;
        }
        if (progressed or watch.suspect_since == null) {
            watch.suspect_since = if (pressure) now else null;
            return false;
        }
        return now -| watch.suspect_since.? >= 250_000;
    }
};

test "receive watchdog distinguishes a drained ring from the HP's queued DMA stall" {
    var watch = RxWatch{};
    try std.testing.expect(!watch.stalled(10, 11, true, true));
    try std.testing.expect(!watch.stalled(250_009, 11, false, false));
    try std.testing.expect(watch.stalled(250_010, 11, false, false));
    try std.testing.expect(!watch.stalled(250_011, 5, true, false));
    try std.testing.expect(!watch.stalled(550_000, 5, false, false));
    try std.testing.expect(!watch.stalled(550_001, 11, false, true));
    try std.testing.expect(!watch.stalled(850_000, 0, false, false));
    try std.testing.expect(!watch.stalled(850_001, 0, false, true));
}
test "RX ownership, error flags, offset and FCS bounds" {
    const range = rxRange(0x32040064).?;
    try std.testing.expect(range.start == 34 and range.end == 130);
    for ([_]u32{ 0xb0000030, 0x30004030, 0x30000002, 0x30041000, 0x10000030 }) |bad| try std.testing.expect(rxRange(bad) == null);
}
