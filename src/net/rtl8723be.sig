//! RTL8723BE PCIe (10ec:b723). Firmware bootstrap only. The host supplies
//! register access and time. No DMA descriptors or radio transmission.
//! Register references: Realtek rtl8723be/{reg.h,pwrseq.h} and rtl8723com
//! firmware protocol. The distribution supplies the unmodified v36 image.
const std = @import("std");

pub const path = "lib/firmware/rtlwifi/rtl8723befw_36.bin";
const download = 0x80;
const page_size = 4096;
pub const Error = error{ BadFirmware, NoDevice, PowerTimeout, MacTimeout, ChecksumTimeout, BootTimeout };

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
            self.change(0x68, 0, 8);
            self.change(0x69, 0, 0x40);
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

        fn upload(self: Self, data: []const u8) Error!void {
            if (data.len == 0 or data.len > 8 * page_size) return error.BadFirmware;
            if (self.io.get(download) & 0x80 != 0) {
                self.resetMcu();
                self.io.put(download, 0);
            }
            self.change(3, 0, 4);
            self.change(download, 0, 5); // enable, acknowledge stale checksum
            self.change(download + 2, 8, 0);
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
            try self.wait(download, 4, 4, error.ChecksumTimeout);
            self.change(download, 0x44, 2);
            self.resetMcu();
            try self.wait(download, 0x40, 0x40, error.BootTimeout);
        }

        pub fn start(self: Self, blob: []const u8) Error!void {
            const data = try payload(blob);
            try self.power();
            try self.upload(data);
        }
    };
}

const Model = struct {
    regs: [256]u8 = @splat(0),
    ram: [32768]u8 = @splat(0xaa),
    checksum: bool = true,
    boot: bool = true,
    stuck: bool = false,
    writes: usize = 0,
    fn get(m: *Model, reg: u16) u8 {
        return m.regs[reg];
    }
    fn put(m: *Model, reg: u16, v: u8) void {
        m.writes += 1;
        m.regs[reg] = v;
        if (reg == 5 and !m.stuck) m.regs[5] &= 0xfe;
        if (reg == download) {
            m.regs[reg] &= 0xfb;
            if (v & 1 == 0 and m.checksum) m.regs[reg] |= 4;
        }
        if (reg == 3 and v & 4 != 0 and m.regs[download] & 2 != 0 and m.boot) m.regs[download] |= 0x40;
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
