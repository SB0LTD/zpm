//! The offer in wifi_pci.sig and the driver in intel_wifi.sig agree. In a file
//! of its own: a kernel has the two as separate modules, so neither may
//! import the other.

const std = @import("std");
const pci = @import("wifi_pci.sig");
const intel = @import("intel_wifi.sig");

test "every chipset offered is one the driver knows" {
    var offered: usize = 0;
    for (0..0x10000) |id| {
        const radio = pci.identify(0x028000, 0x8086, @intCast(id)) orelse continue;
        if (radio.driver != .intel_ax201) continue;
        offered += 1;
        try std.testing.expect(intel.platform(@intCast(id)) != null);
    }
    try std.testing.expectEqual(6, offered);
}
