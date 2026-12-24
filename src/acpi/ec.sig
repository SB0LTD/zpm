//! The ACPI embedded controller (ACPI 6.5, chapter 12): a laptop's small
//! processor for the battery, the lid and the hotkeys, behind two I/O ports.
//! A byte of its memory is read or written by a command and its operands,
//! each step waiting on the status port's two flags. When it has an event
//! it sets SCI_EVT; Query then says which (the number xx of the method _Qxx).
//!
//! Every wait is bounded. A controller that is not there reads as 0xFF.

const std = @import("std");

pub const Error = error{Io};

pub const OBF: u8 = 1 << 0; // a byte for the host is in the data port
pub const IBF: u8 = 1 << 1; // the controller has not taken the last byte
pub const SCI_EVT: u8 = 1 << 5; // an event waits for Query

pub const READ: u8 = 0x80;
pub const WRITE: u8 = 0x81;
pub const QUERY: u8 = 0x84;

pub const Ports = struct { data: u16 = 0x62, command: u16 = 0x66 };

pub const Io = struct {
    ctx: *anyopaque,
    in: *const fn (ctx: *anyopaque, port: u16) u8,
    out: *const fn (ctx: *anyopaque, port: u16, value: u8) void,
    now: *const fn (ctx: *anyopaque) u64,
    /// Wait about this long, giving the processor to others.
    sleep: *const fn (ctx: *anyopaque, us: u64) void,
};

/// A controller answers in well under a millisecond, or while it is busy
/// (charging starts, a fan step) in some tens. Then it is asked once more.
const WAIT_US = 100_000;
/// Watched closely this long before the processor is given away.
const SPIN_US = 300;

pub const Ec = struct {
    io: Io,
    ports: Ports = .{},
    /// Commands that timed out since the last one that worked.
    failures: u32 = 0,
    /// The status byte and the step of the last failure, for the log.
    last_status: u8 = 0,
    last_step: u8 = 0,

    pub fn status(e: *const Ec) u8 {
        return e.io.in(e.io.ctx, e.ports.command);
    }

    pub fn present(e: *const Ec) bool {
        return e.status() != 0xff;
    }

    pub fn eventWaiting(e: *const Ec) bool {
        const s = e.status();
        return s != 0xff and s & SCI_EVT != 0;
    }

    pub fn read(e: *Ec, address: u8) Error!u8 {
        return e.command(READ, &.{address}, true);
    }

    pub fn write(e: *Ec, address: u8, value: u8) Error!void {
        _ = try e.command(WRITE, &.{ address, value }, false);
    }

    /// The number of the next event; null: none waits any more.
    pub fn query(e: *Ec) Error!?u8 {
        const n = try e.command(QUERY, &.{}, true);
        return if (n == 0) null else n;
    }

    fn command(e: *Ec, op: u8, operands: []const u8, answer: bool) Error!u8 {
        var tries: u32 = 0;
        while (true) : (tries += 1) {
            if (e.attempt(op, operands, answer)) |v| {
                e.failures = 0;
                return v;
            }
            // (Query is not repeated: the event may have been handed over)
            if (tries == 1 or op == QUERY) break;
        }
        e.failures +|= 1;
        return error.Io;
    }

    fn attempt(e: *Ec, op: u8, operands: []const u8, answer: bool) ?u8 {
        const io = e.io;
        // A byte nobody fetched (the firmware's own, before Galaxy) would
        // be taken for the answer.
        for (0..4) |_| {
            const s = e.status();
            if (s == 0xff or s & OBF == 0) break;
            _ = io.in(io.ctx, e.ports.data);
        }
        if (!e.wait(IBF, 0, 1)) return null;
        io.out(io.ctx, e.ports.command, op);
        for (operands) |b| {
            if (!e.wait(IBF, 0, 2)) return null;
            io.out(io.ctx, e.ports.data, b);
        }
        if (!answer) return if (e.wait(IBF, 0, 3)) 0 else null;
        if (!e.wait(OBF, OBF, 4)) return null;
        return io.in(io.ctx, e.ports.data);
    }

    fn wait(e: *Ec, bits: u8, want: u8, step: u8) bool {
        const io = e.io;
        const from = io.now(io.ctx);
        while (true) {
            const s = e.status();
            if (s != 0xff and s & bits == want) return true;
            const waited = io.now(io.ctx) -% from;
            if (s == 0xff or waited >= WAIT_US) {
                e.last_status = s;
                e.last_step = step;
                return false;
            }
            if (waited > SPIN_US) io.sleep(io.ctx, 200);
        }
    }
};

/// The two ports in an EC device's _CRS: its data port, then its command
/// port (IO and FixedIO descriptors).
pub fn portsOf(crs: []const u8) ?Ports {
    var found: [2]u16 = undefined;
    var n: usize = 0;
    var p: usize = 0;
    while (p < crs.len and n < 2) {
        const tag = crs[p];
        if (tag & 0x80 != 0) {
            if (p + 3 > crs.len) break;
            p += 3 + @as(usize, std.mem.readInt(u16, crs[p + 1 ..][0..2], .little));
            continue;
        }
        const len = tag & 7;
        if (p + 1 + len > crs.len or tag >> 3 == 0x0f) break;
        if (tag == 0x47) {
            found[n] = std.mem.readInt(u16, crs[p + 2 ..][0..2], .little);
            n += 1;
        } else if (tag == 0x4b) {
            found[n] = std.mem.readInt(u16, crs[p + 1 ..][0..2], .little) & 0x3ff;
            n += 1;
        }
        p += 1 + @as(usize, len);
    }
    if (n < 2 or found[0] == 0 or found[1] == 0) return null;
    return .{ .data = found[0], .command = found[1] };
}

/// The ECDT: the controller's ports and its path, before any AML runs.
pub const Ecdt = struct { ports: Ports, path: []const u8 };

pub fn parseEcdt(t: []const u8) ?Ecdt {
    if (t.len < 66 or !std.mem.eql(u8, t[0..4], "ECDT")) return null;
    if (t[36] != 1 or t[48] != 1) return null; // (in I/O space)
    const command = std.mem.readInt(u64, t[40..48], .little);
    const data = std.mem.readInt(u64, t[52..60], .little);
    if (command == 0 or data == 0 or command > 0xffff or data > 0xffff) return null;
    const path = t[65..];
    return .{
        .ports = .{ .data = @intCast(data), .command = @intCast(command) },
        .path = path[0 .. std.mem.indexOfScalar(u8, path, 0) orelse path.len],
    };
}
