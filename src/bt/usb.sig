//! HCI over USB (the Bluetooth core specification's USB transport, volume 4
//! part B), as every USB Bluetooth adapter speaks it: finding the interface
//! in a configuration descriptor, and making whole packets of what the
//! interrupt and bulk endpoints deliver. Sending needs nothing from here: a
//! command is one class request (`command_request`), ACL data one bulk
//! transfer. SCO's isochronous endpoints are not read.

const std = @import("std");

pub const Endpoint = struct { address: u8, max_packet: u16, interval: u8 };

pub const Adapter = struct {
    iface: u8,
    events: Endpoint,
    acl_in: Endpoint,
    acl_out: Endpoint,
};

/// bmRequestType, bRequest, wValue and wIndex of an HCI command.
pub const command_request = .{ .kind = 0x20, .request = 0, .value = 0, .index = 0 };

/// A Bluetooth adapter's interface: wireless controller, RF, Bluetooth.
pub fn isAdapter(class: u8, sub: u8, proto: u8) bool {
    return class == 0xe0 and sub == 1 and proto == 1;
}

/// Interface `iface`'s endpoints, when it is a whole Bluetooth adapter.
pub fn find(config: []const u8, iface: u8) ?Adapter {
    var events: ?Endpoint = null;
    var in: ?Endpoint = null;
    var out: ?Endpoint = null;
    var inside = false;
    var at: usize = 0;
    while (at + 2 <= config.len) {
        const len = config[at];
        if (len < 2 or at + len > config.len) break;
        const d = config[at..][0..len];
        at += len;
        if (d[1] == 4 and len >= 9) inside = d[2] == iface and d[3] == 0 and isAdapter(d[5], d[6], d[7]);
        if (d[1] != 5 or len < 7 or !inside) continue;
        const e = Endpoint{ .address = d[2], .max_packet = std.mem.readInt(u16, d[4..6], .little) & 0x7ff, .interval = d[6] };
        if (e.max_packet == 0 or e.address & 0x0f == 0) continue;
        switch (d[3] & 3) {
            3 => if (e.address & 0x80 != 0 and events == null) {
                events = e;
            },
            2 => if (e.address & 0x80 != 0) {
                if (in == null) in = e;
            } else if (out == null) {
                out = e;
            },
            else => {},
        }
    }
    return .{ .iface = iface, .events = events orelse return null, .acl_in = in orelse return null, .acl_out = out orelse return null };
}

/// Events are at most 2 + 255 bytes; ACL packets here at most 4 + 1024 (what
/// the host stack tells a controller it takes is less).
pub const EVENT_MAX = 257;
pub const ACL_MAX = 1028;

/// Whole packets out of a pipe's transfers. A packet starts a transfer and
/// may span several; what is left after a packet's end begins the next.
pub fn Packets(comptime header: usize, comptime max: usize) type {
    return struct {
        const Self = @This();
        buf: [max]u8 = undefined,
        len: usize = 0,
        /// Packets thrown away (longer than any may be).
        dropped: u32 = 0,

        fn whole(p: *const Self) usize {
            return header + if (header == 2) @as(usize, p.buf[1]) else @as(usize, std.mem.readInt(u16, p.buf[2..4], .little));
        }

        /// Take a transfer's bytes: `sink(ctx, packet)` for each whole
        /// packet. The packet is this buffer: used before the next call.
        pub fn take(p: *Self, data: []const u8, ctx: anytype, comptime sink: fn (@TypeOf(ctx), []const u8) void) void {
            var rest = data;
            while (rest.len > 0) {
                if (p.len < header) {
                    const n = @min(header - p.len, rest.len);
                    @memcpy(p.buf[p.len..][0..n], rest[0..n]);
                    p.len += n;
                    rest = rest[n..];
                    if (p.len < header) return;
                }
                const want = p.whole();
                if (want > max) {
                    // The stream is not what it should be: start over at
                    // the next transfer.
                    p.dropped +%= 1;
                    p.len = 0;
                    return;
                }
                const n = @min(want - p.len, rest.len);
                @memcpy(p.buf[p.len..][0..n], rest[0..n]);
                p.len += n;
                rest = rest[n..];
                if (p.len < want) return;
                p.len = 0;
                sink(ctx, p.buf[0..want]);
            }
        }
    };
}

pub const Events = Packets(2, EVENT_MAX);
pub const Acl = Packets(4, ACL_MAX);
