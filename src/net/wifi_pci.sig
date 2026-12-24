//! PCI network classification. A chipset name never grants register access.
//! IDs from pci.ids and the mt76 PCI tables. CNVi IDs identify the host,
//! not necessarily the paired RF module.
const std = @import("std");

pub const Driver = enum { unavailable, rtl8723be, mt7925, intel_ax201 };
pub const Match = struct {
    name: []const u8,
    driver: Driver = .unavailable,
    known: bool = true,

    pub fn describe(self: Match, out: *[48]u8, vendor: u16, device: u16) []const u8 {
        return std.fmt.bufPrint(out, "{s} {x:0>4}:{x:0>4} - {s}", .{
            self.name, vendor, device, if (self.driver == .unavailable) "no driver" else "starting",
        }) catch "PCI network controller";
    }
};

pub fn identify(class: u32, vendor: u16, device: u16) ?Match {
    // PCI 0280 includes non-WLAN network controllers.
    if (class >> 8 != 0x0280) return null;
    if (vendor == 0x10ec and device == 0xb723) return .{ .name = "RTL8723BE", .driver = .rtl8723be };
    if (vendor == 0x14c3 and (device == 0x7925 or device == 0x0717))
        return .{ .name = "MT7925", .driver = .mt7925 };
    // The chipsets whose built-in MAC is the AX201's. The driver still checks
    // that the radio beside it is one too.
    if (vendor == 0x8086) switch (device) {
        0x02f0, 0x06f0, 0x34f0, 0x43f0, 0x4df0, 0xa0f0 => return .{ .name = "Intel AX201", .driver = .intel_ax201 },
        else => {},
    };
    const name: []const u8 = switch (vendor) {
        0x8086 => switch (device) {
            0x2723 => "Intel AX200",
            0x2725 => "Intel AX210",
            0x272b => "Intel BE200 family",
            0x24fb => "Intel AC3168",
            0x3165, 0x3166 => "Intel AC3165",
            0x24f3 => "Intel AC8260",
            0x24fd => "Intel AC8265",
            0x2526 => "Intel AC9xxx",
            0x31dc, 0x3df0, 0x51f0, 0x51f1, 0x54f0, 0x7a70, 0x7af0, 0x7e40, 0x9df0, 0xa370 => "Intel CNVi",
            else => "",
        },
        0x10ec => switch (device) {
            0xd723 => "RTL8723DE",
            0xb821, 0xc821 => "RTL8821CE",
            0xb822 => "RTL8822BE",
            0xc822, 0xc82f => "RTL8822CE",
            0xa85a => "RTL8852AE",
            0xb852, 0xb85b => "RTL8852BE",
            0xc852 => "RTL8852CE",
            0xb851 => "RTL8851BE",
            0x8922 => "RTL8922AE",
            else => "",
        },
        0x14c3 => switch (device) {
            0x0608, 0x7961 => "MT7921 family",
            0x0616, 0x7922 => "MT7922",
            0x7927, 0x6639, 0x0738 => "MT7927 family",
            0x7928 => "MT7928",
            else => "",
        },
        0x168c => switch (device) {
            0x0036 => "QCA9565",
            0x003e => "QCA6174",
            0x0042 => "QCA9377",
            else => "",
        },
        0x17cb => switch (device) {
            0x1101 => "QCA6390",
            0x1103 => "QCNFA765",
            0x1107 => "WCN785x",
            else => "",
        },
        0x14e4 => switch (device) {
            0x4365 => "BCM43142",
            0x43a0 => "BCM4360",
            0x43b1 => "BCM4352",
            0x43ba, 0x43bb, 0x43bc, 0xaa52 => "BCM43602",
            0x4425 => "BCM4378",
            else => "",
        },
        else => "",
    };
    if (name.len == 0) return .{ .name = "Network", .known = false };
    return .{ .name = name };
}

test "only matching MediaTek radios can start the driver" {
    for ([_]u16{ 0x7925, 0x0717 }) |id| {
        try std.testing.expect(identify(0x028000, 0x14c3, id).?.driver == .mt7925);
        try std.testing.expect(identify(0x020000, 0x14c3, id) == null);
        try std.testing.expect(!identify(0x028000, 0x8086, id).?.known);
    }
    try std.testing.expect(identify(0x028000, 0x14c3, 0x7927).?.driver == .unavailable);
}

test "Intel's AX201 has a driver, its newer and older relatives have none" {
    const ax201 = identify(0x028000, 0x8086, 0xa0f0).?;
    try std.testing.expect(ax201.driver == .intel_ax201);
    var b: [48]u8 = undefined;
    try std.testing.expectEqualStrings("Intel AX201 8086:a0f0 - starting", ax201.describe(&b, 0x8086, 0xa0f0));
    for ([_]u16{ 0x51f0, 0x9df0, 0x2723, 0x2725 }) |id|
        try std.testing.expect(identify(0x028000, 0x8086, id).?.driver == .unavailable);
    // Whatever is offered here, the driver knows its crystal.
    for ([_]u16{ 0x02f0, 0x06f0, 0x34f0, 0x43f0, 0x4df0, 0xa0f0 }) |id| {
        try std.testing.expect(identify(0x028000, 0x8086, id).?.driver == .intel_ax201);
        try std.testing.expect(@import("intel_wifi.sig").platform(id) != null);
    }
}

test "HP laptop radio and unknown network controller stay distinguishable" {
    try std.testing.expect(identify(0x028000, 0x10ec, 0xb723).?.driver == .rtl8723be);
    try std.testing.expect(identify(0x028000, 0x10ec, 0xd723).?.driver == .unavailable);
    var b: [48]u8 = undefined;
    const radio = identify(0x028000, 0x10ec, 0xb852).?;
    try std.testing.expectEqualStrings("RTL8852BE 10ec:b852 - no driver", radio.describe(&b, 0x10ec, 0xb852));
    try std.testing.expect(!identify(0x028000, 0x1234, 0x5678).?.known);
}
