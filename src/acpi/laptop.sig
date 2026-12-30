//! A PC laptop's battery, charger, lid and hotkeys through ACPI: the
//! machine's own byte code (aml.sig) run for these devices only, its
//! embedded controller (ec.sig), and ACPI mode (pm.sig).
//!
//! What runs, and what does not. Loading the tables runs their module-level
//! code, as every ACPI system must. After it only: \_INI and \_SB._INI; the
//! _STA and _INI of the embedded controller, the batteries, the charger, the
//! lid, the ASUS hotkey device and the devices above them; the controller's
//! _REG; then their _BIX/_BIF/_BST, _PSR, _LID, _CRS and the _Qxx methods
//! the controller asks for. No other device's _INI, no _PTS, _PIC, _OSC or
//! _PDC, and no _Lxx/_Exx: those belong to drivers that are not here.
//!
//! A machine without a battery or a controller that says it is present gets
//! nothing: its firmware stays in the mode it was in.
//!
//! `start` once, then `poll` often: both may wait, so they belong where
//! waiting is allowed (System.sleep gives the processor away).

const std = @import("std");
pub const aml = @import("aml.sig");
const ec = @import("ec.sig");
const pm = @import("pm.sig");

pub const Id = aml.Id;

/// Keys and switches, for the host to turn into its own commands.
pub const Key = enum {
    power,
    sleep,
    brightness_up,
    brightness_down,
    volume_up,
    volume_down,
    mute,
    mic_mute,
    play,
    next,
    previous,
    /// The key that turns the screen off or locks.
    lock,
    touchpad,
};

pub const System = struct {
    ctx: *anyopaque,
    port_in: *const fn (ctx: *anyopaque, port: u16, bits: u8) u32,
    port_out: *const fn (ctx: *anyopaque, port: u16, bits: u8, value: u32) void,
    /// Physical memory; null (false) where AML may not go.
    mem_read: *const fn (ctx: *anyopaque, address: u64, bits: u8) ?u64,
    mem_write: *const fn (ctx: *anyopaque, address: u64, bits: u8, value: u64) bool,
    /// aml.pciAddress.
    pci_read: *const fn (ctx: *anyopaque, address: u64, bits: u8) ?u64,
    pci_write: *const fn (ctx: *anyopaque, address: u64, bits: u8, value: u64) bool,
    now: *const fn (ctx: *anyopaque) u64,
    sleep: *const fn (ctx: *anyopaque, us: u64) void,
    tick: ?*const fn (ctx: *anyopaque) void = null,
    global_lock: *const fn (ctx: *anyopaque, take: bool) bool,
    table: ?*const fn (ctx: *anyopaque, address: u64) ?[]const u8 = null,
    log: *const fn (ctx: *anyopaque, line: []const u8) void,
    key: *const fn (ctx: *anyopaque, key: Key) void,
};

pub const Battery = struct {
    percent: u8,
    /// On the charger (full counts too), as a status icon shows it.
    charging: bool,
    /// Minutes left on battery; 0: unknown.
    minutes_left: u32 = 0,
};

/// What `poll` keeps up to date.
pub const State = struct {
    battery: ?Battery = null,
    ac: ?bool = null,
    lid_closed: ?bool = null,
};

pub const Options = struct {
    /// Leave the firmware's mode as it is.
    keep_mode: bool = false,
};

pub const Tables = struct {
    fadt: []const u8 = &.{},
    ecdt: []const u8 = &.{},
    /// The DSDT first, then the SSDTs in the firmware's order.
    aml: []const []const u8,
};

pub const Outcome = enum { running, no_laptop, no_tables };

const BATTERY_US = 30_000_000;
/// A battery's full charge, which ages, is read again after this many.
const INFO_EVERY = 40;
/// Without a Notify the lid is looked at this often (a read may cost an SMI).
const LID_US = 5_000_000;
/// Lines that may repeat are counted (60) afresh this often.
const CHATTER_US = 600_000_000;
const MAX_BATTERIES = 2;
const QUEUE = 16;

/// WMI event blocks of ASUS laptops: the hotkey events' GUID,
/// 0B3CBB35-E3C2-45ED-91C2-4C5A6D195D1C, and the methods',
/// 97845ED0-4E6D-11DE-8A39-0800200C9A66, as _WDG stores them.
const ASUS_EVENT = [16]u8{ 0x35, 0xbb, 0x3c, 0x0b, 0xc2, 0xe3, 0xed, 0x45, 0x91, 0xc2, 0x4c, 0x5a, 0x6d, 0x19, 0x5d, 0x1c };
const ASUS_METHOD = [16]u8{ 0xd0, 0x5e, 0x84, 0x97, 0x6d, 0x4e, 0xde, 0x11, 0x8a, 0x39, 0x08, 0x00, 0x20, 0x0c, 0x9a, 0x66 };
const ASUS_INIT = 0x5449_4e49; // "INIT"
const ASUS_GET = 0x5354_5344; // "DSTS"
const ASUS_SET = 0x5356_4544; // "DEVS"
const ASUS_KEY_LIGHT = 0x0005_0021;

/// _BIX and _BST after their units are sorted out.
pub const Cell = struct {
    /// mA and mAh, not mW and mWh.
    amps: bool = false,
    design: ?u32 = null,
    full: ?u32 = null,
    state: u32 = 0,
    rate: ?u32 = null,
    remaining: ?u32 = null,
    millivolts: ?u32 = null,

    fn milliwatts(c: Cell, v: u32) ?u64 {
        if (!c.amps) return v;
        return @as(u64, v) * (c.millivolts orelse return null) / 1000;
    }
};

pub const DISCHARGING: u32 = 1;
pub const CHARGING: u32 = 2;

/// One status from the machine's batteries. Null: no charge level known.
pub fn summary(cells: []const Cell, ac: ?bool) ?Battery {
    var left: u64 = 0;
    var full: u64 = 0;
    var drain: u64 = 0;
    var state: u32 = 0;
    var drain_known = true;
    var n: u32 = 0;
    for (cells) |c| {
        state |= c.state;
        const have = c.remaining orelse continue;
        const most = c.full orelse c.design orelse continue;
        if (most == 0) continue;
        n += 1;
        // (one battery needs no voltage: a ratio has no unit)
        const same = cells.len == 1;
        left += if (same) have else c.milliwatts(have) orelse continue;
        full += if (same) most else c.milliwatts(most) orelse continue;
        if (c.state & DISCHARGING != 0) {
            const r = c.rate orelse 0;
            drain += if (same) r else c.milliwatts(r) orelse 0;
            if (c.rate == null) drain_known = false;
        }
    }
    if (n == 0 or full == 0) return null;
    const percent: u8 = @intCast(@min(100, (left * 100 + full / 2) / full));
    // A charger too weak for what the machine draws must not hide an empty
    // battery; one that holds at 80 % must not look like no charger.
    const losing = state & DISCHARGING != 0 and drain > 0;
    const plugged = (state & CHARGING != 0) or ((ac orelse false) and !(losing and percent <= 10));
    var minutes: u32 = 0;
    if (!plugged and drain_known and drain > 0) minutes = @intCast(@min(left * 60 / drain, 99 * 60));
    return .{ .percent = percent, .charging = plugged, .minutes_left = minutes };
}

pub const Laptop = struct {
    sys: System,
    vm: aml.Vm,
    fadt: ?pm.Fadt = null,
    mode: pm.Mode = .no_switch,
    controller: ec.Ec,
    ec_node: ?Id = null,
    batteries: [MAX_BATTERIES]Id = undefined,
    cells: [MAX_BATTERIES]Cell = @splat(.{}),
    /// Its _BIX or _BIF is to be read (again).
    info_due: [MAX_BATTERIES]bool = @splat(true),
    battery_count: usize = 0,
    battery_failures: u32 = 0,
    reads: u32 = 0,
    charger: ?Id = null,
    lid: ?Id = null,
    lid_failures: u32 = 0,
    /// The lid was seen open, or said itself that it changed.
    lid_trusted: bool = false,
    lid_notifies: bool = false,
    asus: ?Id = null,
    asus_method: ?Id = null,
    asus_event: u32 = 0xff,
    key_light: ?u8 = null,
    state: State = .{},

    queue: [QUEUE]struct { node: Id, value: u32 } = undefined,
    queued: usize = 0,
    /// Notifies since the last query began.
    notified: u32 = 0,

    battery_due: u64 = 0,
    power_read: u64 = 0,
    chatter_due: u64 = 0,
    lid_due: u64 = 0,
    ec_retry: u64 = 0,
    shown: ?Battery = null,
    /// Lines about things that may repeat (unknown keys, failed methods).
    chatter: u32 = 0,

    visited: [48]struct { node: Id, here: bool } = undefined,
    visited_count: usize = 0,

    /// `l` must stay where it is (its own address is the callbacks' context).
    pub fn init(l: *Laptop, sys: System, storage: aml.Storage) aml.Error!void {
        l.* = .{ .sys = sys, .vm = undefined, .controller = .{ .io = .{ .ctx = l, .in = ecIn, .out = ecOut, .now = nowOf, .sleep = sleepOf } } };
        l.vm = try aml.Vm.init(storage, .{
            .ctx = l,
            .read = regionRead,
            .write = regionWrite,
            .now = nowOf,
            .sleep = sleepOf,
            .notify = notifyOf,
            .global_lock = lockOf,
            .tick = tickOf,
            .table = if (sys.table != null) tableOf else null,
        });
    }

    // ── The callbacks of the parts below ────────────────────────────────

    fn self(ctx: *anyopaque) *Laptop {
        return @ptrCast(@alignCast(ctx));
    }
    fn ecIn(ctx: *anyopaque, port: u16) u8 {
        const l = self(ctx);
        return @truncate(l.sys.port_in(l.sys.ctx, port, 8));
    }
    fn ecOut(ctx: *anyopaque, port: u16, v: u8) void {
        const l = self(ctx);
        l.sys.port_out(l.sys.ctx, port, 8, v);
    }
    fn nowOf(ctx: *anyopaque) u64 {
        const l = self(ctx);
        return l.sys.now(l.sys.ctx);
    }
    fn sleepOf(ctx: *anyopaque, us: u64) void {
        const l = self(ctx);
        l.sys.sleep(l.sys.ctx, us);
    }
    fn tickOf(ctx: *anyopaque) void {
        const l = self(ctx);
        if (l.sys.tick) |f| f(l.sys.ctx);
    }
    fn lockOf(ctx: *anyopaque, take: bool) bool {
        const l = self(ctx);
        return l.sys.global_lock(l.sys.ctx, take);
    }
    fn tableOf(ctx: *anyopaque, address: u64) ?[]const u8 {
        const l = self(ctx);
        return (l.sys.table orelse return null)(l.sys.ctx, address);
    }
    fn notifyOf(ctx: *anyopaque, node: Id, v: u32) void {
        const l = self(ctx);
        l.notified += 1;
        for (l.queue[0..l.queued]) |q| {
            // (each hotkey event is one to fetch; the rest are "look again")
            if (q.node == node and q.value == v and l.asus != node) return;
        }
        if (l.queued == QUEUE) return;
        l.queue[l.queued] = .{ .node = node, .value = v };
        l.queued += 1;
    }

    fn regionRead(ctx: *anyopaque, space: aml.Space, at: u64, bits: u8) aml.Error!u64 {
        const l = self(ctx);
        switch (space) {
            .memory => return l.sys.mem_read(l.sys.ctx, at, bits) orelse error.Refused,
            .pci => return l.sys.pci_read(l.sys.ctx, at, bits) orelse error.Refused,
            .io => {
                if (!portAllowed(at, bits, false)) return error.Refused;
                return l.sys.port_in(l.sys.ctx, @intCast(at), bits);
            },
            .ec => {
                if (at > 0xff or bits != 8) return error.Range;
                return l.controller.read(@intCast(at)) catch error.Io;
            },
            else => return error.Refused,
        }
    }

    fn regionWrite(ctx: *anyopaque, space: aml.Space, at: u64, bits: u8, v: u64) aml.Error!void {
        const l = self(ctx);
        switch (space) {
            .memory => if (!l.sys.mem_write(l.sys.ctx, at, bits, v)) return error.Refused,
            .pci => if (!l.sys.pci_write(l.sys.ctx, at, bits, v)) return error.Refused,
            .io => {
                if (!portAllowed(at, bits, true)) return error.Refused;
                l.sys.port_out(l.sys.ctx, @intCast(at), bits, @truncate(v));
            },
            .ec => {
                if (at > 0xff or bits != 8) return error.Range;
                l.controller.write(@intCast(at), @truncate(v)) catch return error.Io;
            },
            else => return error.Refused,
        }
    }

    // ── Words ───────────────────────────────────────────────────────────

    fn say(l: *Laptop, comptime fmt: []const u8, args: anytype) void {
        var b: [240]u8 = undefined;
        l.sys.log(l.sys.ctx, std.fmt.bufPrint(&b, fmt, args) catch return);
    }

    /// `say`, for what could repeat without end.
    fn mention(l: *Laptop, comptime fmt: []const u8, args: anytype) void {
        if (l.chatter >= 60) return;
        l.chatter += 1;
        l.say(fmt, args);
    }

    fn failed(l: *Laptop, id: Id, err: aml.Error) void {
        var b: [80]u8 = undefined;
        const f = l.vm.fault;
        const name: [4]u8 = if (f.name != 0) @bitCast(f.name) else "    ".*;
        l.mention("[aml] {s} failed: {t} in table {d} at 0x{x} {s} (EC failures {d}, status 0x{x} step {d})\n", .{
            l.vm.pathText(id, &b), err, f.table, f.at, &name, l.controller.failures, l.controller.last_status, l.controller.last_step,
        });
    }

    /// A method under `dev`, or null (it is not there, or it failed).
    fn ask(l: *Laptop, dev: Id, name: *const [4]u8, args: []const aml.Value) ?aml.Value {
        const id = l.vm.child(dev, name) orelse return null;
        return l.vm.call(id, args) catch |err| {
            l.failed(id, err);
            return null;
        };
    }

    fn askInt(l: *Laptop, dev: Id, name: *const [4]u8, args: []const aml.Value) ?u64 {
        const v = l.ask(dev, name, args) orelse return null;
        return l.vm.toInt(v) catch null;
    }

    // ── Starting ────────────────────────────────────────────────────────

    pub fn start(l: *Laptop, tables: Tables, options: Options) Outcome {
        const t0 = nowOf(l);
        var loaded: u32 = 0;
        for (tables.aml) |t| {
            if (l.vm.load(t)) loaded += 1 else |err| {
                const f = l.vm.fault;
                l.say("[aml] a table of {d} bytes was not taken whole: {t} at 0x{x}\n", .{ t.len, err, f.at });
            }
        }
        if (loaded == 0) return .no_tables;
        l.say("[aml] {d} tables, {d} names, {d} terms passed over, heap {d} KiB, in ms {d}\n", .{ loaded, l.vm.count, l.vm.skipped, l.vm.peak_heap >> 10, (nowOf(l) -% t0) / 1000 });
        l.fadt = pm.parse(tables.fadt);
        const ecdt = ec.parseEcdt(tables.ecdt);

        if (!l.worthIt()) return .no_laptop;
        if (l.fadt) |*f| {
            const io = l.pmIo();
            const before: u32 = if (f.pm1a_control != 0) io.in(l, f.pm1a_control, 16) else 0;
            if (options.keep_mode) {
                l.mode = if (f.reduced()) .hardware_reduced else if (before & pm.SCI_EN != 0) .already else .no_switch;
            } else l.mode = pm.enable(f, io);
            l.say("[acpi] mode: {t}{s} (PM1 control 0x{x} at 0x{x}, SMI command 0x{x} at 0x{x}, GPE0 0x{x}+{d}, flags 0x{x})\n", .{
                l.mode, if (options.keep_mode) ", left as it was" else "", before, f.pm1a_control, f.acpi_enable, f.smi_command, f.gpe0, f.gpe0_len, f.flags,
            });
        }

        l.initialise(aml.ROOT);
        if (l.vm.find("\\_SB")) |sb| l.initialise(sb);
        l.findController(ecdt);
        l.findDevices();
        if (l.battery_count == 0 and l.lid == null and l.ec_node == null) return .no_laptop;
        l.startAsus();
        l.battery_due = nowOf(l);
        l.lid_due = l.battery_due;
        return .running;
    }

    /// Before anything is changed: a battery or a controller is there (a
    /// desktop's tables name both too, marked absent).
    fn worthIt(l: *Laptop) bool {
        for (0..l.vm.count) |i| {
            const id: Id = @intCast(i);
            if (l.vm.object(id).* != .device) continue;
            if (!l.vm.hasId(id, "PNP0C0A") and !l.vm.hasId(id, "PNP0C09")) continue;
            const sta = l.vm.child(id, "_STA") orelse return true;
            // (it may need what _INI sets: then it is looked at again)
            const v = l.vm.callInt(sta, &.{}) catch return true;
            if (v & 1 != 0) return true;
        }
        return false;
    }

    fn pmIo(l: *Laptop) pm.Io {
        const f = struct {
            fn in(ctx: *anyopaque, port: u16, bits: u8) u32 {
                const s = self(ctx);
                return s.sys.port_in(s.sys.ctx, port, bits);
            }
            fn out(ctx: *anyopaque, port: u16, bits: u8, v: u32) void {
                const s = self(ctx);
                s.sys.port_out(s.sys.ctx, port, bits, v);
            }
        };
        return .{ .ctx = l, .in = f.in, .out = f.out, .now = nowOf, .sleep = sleepOf };
    }

    fn initialise(l: *Laptop, id: Id) void {
        _ = l.ask(id, "_INI", &.{});
    }

    /// `id` and everything above it is there, each device's _STA and _INI
    /// run once, from the top down, as an ACPI system starts them.
    fn ready(l: *Laptop, id: Id) bool {
        if (id == aml.ROOT) return true;
        const above = l.vm.parentOf(id) orelse return true;
        if (!l.ready(above)) return false;
        if (l.vm.object(id).* != .device) return true;
        for (l.visited[0..l.visited_count]) |v| if (v.node == id) return v.here;
        var here = true;
        if (l.vm.child(id, "_STA") != null) {
            if (l.askInt(id, "_STA", &.{})) |s| here = s & 1 != 0 or s & 8 != 0;
        }
        if (l.visited_count < l.visited.len) {
            l.visited[l.visited_count] = .{ .node = id, .here = here };
            l.visited_count += 1;
        }
        if (here) {
            if (l.ec_node == id) l.connect(id);
            l.initialise(id);
        }
        return here;
    }

    /// _REG says that the controller's memory can be reached: to the
    /// controller, and to devices under it with regions in that memory.
    fn connect(l: *Laptop, id: Id) void {
        const args = [_]aml.Value{ .integer(@backingInt(aml.Space.ec)), .integer(1) };
        _ = l.ask(id, "_REG", &args);
        for (0..l.vm.count) |i| {
            const n: Id = @intCast(i);
            if (l.vm.object(n).* != .region or l.vm.object(n).region.space != .ec) continue;
            const dev = l.vm.parentOf(n) orelse continue;
            if (dev == id or l.vm.child(dev, "_REG") == null) continue;
            var seen = false;
            for (0..i) |k| {
                const o = l.vm.object(@intCast(k));
                seen = seen or (o.* == .region and o.region.space == .ec and l.vm.parentOf(@intCast(k)) == dev);
            }
            if (!seen) _ = l.ask(dev, "_REG", &args);
        }
    }

    fn findController(l: *Laptop, ecdt: ?ec.Ecdt) void {
        const named = if (ecdt) |t| l.vm.find(t.path) else null;
        // (the ECDT's one first, then any that is present)
        var i: Id = 0;
        var node: ?Id = null;
        if (named) |id| {
            l.ec_node = id;
            if (id != aml.ROOT and l.ready(id)) node = id;
        }
        while (node == null and i < l.vm.count) : (i += 1) {
            if (l.vm.object(i).* != .device or !l.vm.hasId(i, "PNP0C09")) continue;
            l.ec_node = i;
            if (l.ready(i)) node = i;
        }
        l.ec_node = node;
        const id = node orelse return l.say("[ec] no embedded controller in the tables\n", .{});
        var from: []const u8 = "its _CRS";
        if (ecdt != null and named == node) {
            l.controller.ports = ecdt.?.ports;
            from = "the ECDT";
        } else if (l.ask(id, "_CRS", &.{})) |v| {
            if (ec.portsOf(l.vm.bytes(v))) |p| l.controller.ports = p else from = "the usual place";
        } else from = "the usual place";
        var b: [80]u8 = undefined;
        const s = l.controller.status();
        l.say("[ec] {s}: data 0x{x}, command 0x{x} from {s}, status 0x{x}{s}\n", .{ l.vm.pathText(id, &b), l.controller.ports.data, l.controller.ports.command, from, s, if (s == 0xff) " (nothing answers)" else "" });
    }

    fn findDevices(l: *Laptop) void {
        var b: [80]u8 = undefined;
        for (0..l.vm.count) |i| {
            const id: Id = @intCast(i);
            if (l.vm.object(id).* != .device) continue;
            if (l.vm.hasId(id, "PNP0C0A")) {
                if (l.battery_count == MAX_BATTERIES or !l.ready(id)) continue;
                l.batteries[l.battery_count] = id;
                l.battery_count += 1;
                l.say("[battery] {s}\n", .{l.vm.pathText(id, &b)});
            } else if (l.charger == null and l.vm.hasId(id, "ACPI0003")) {
                if (!l.ready(id)) continue;
                l.charger = id;
                l.say("[battery] charger {s}\n", .{l.vm.pathText(id, &b)});
            } else if (l.lid == null and l.vm.hasId(id, "PNP0C0D")) {
                if (!l.ready(id)) continue;
                l.lid = id;
                l.say("[lid] {s}\n", .{l.vm.pathText(id, &b)});
            } else if (l.asus == null and l.vm.hasId(id, "PNP0C14")) l.lookAtWmi(id);
        }
    }

    // ── ASUS hotkeys and keyboard light ─────────────────────────────────

    fn lookAtWmi(l: *Laptop, id: Id) void {
        // (the ids first, from a plain name: other WMI devices stay untouched)
        const n = l.vm.child(id, "_WDG") orelse return;
        switch (l.vm.object(n).*) {
            .lazy, .name => {},
            else => return,
        }
        const v = l.vm.call(n, &.{}) catch return;
        const b = l.vm.bytes(v);
        var method: ?[2]u8 = null;
        var event: ?u8 = null;
        var p: usize = 0;
        while (p + 20 <= b.len) : (p += 20) {
            if (std.mem.eql(u8, b[p..][0..16], &ASUS_METHOD)) method = b[p + 16 ..][0..2].*;
            if (std.mem.eql(u8, b[p..][0..16], &ASUS_EVENT)) event = b[p + 16];
        }
        if (event == null or !l.ready(id)) return;
        l.asus = id;
        l.asus_event = event.?;
        if (method) |m| l.asus_method = l.vm.child(id, &.{ 'W', 'M', m[0], m[1] });
    }

    fn startAsus(l: *Laptop) void {
        const id = l.asus orelse return;
        var b: [80]u8 = undefined;
        // INIT turns the hotkey events on; DSTS tells the keyboard light.
        const on = l.asusCall(ASUS_INIT, 0, 0);
        if (l.asusCall(ASUS_GET, ASUS_KEY_LIGHT, 0)) |v| {
            if (v & 0x1_0000 != 0) l.key_light = @truncate(v & 0x7f);
        }
        l.say("[keys] ASUS hotkeys at {s}: event 0x{x}, INIT {?x}, keyboard light {?d}\n", .{ l.vm.pathText(id, &b), l.asus_event, on, l.key_light });
    }

    fn asusCall(l: *Laptop, method: u32, a: u32, b: u32) ?u32 {
        const id = l.asus_method orelse return null;
        var args: [20]u8 = @splat(0);
        std.mem.writeInt(u32, args[0..4], a, .little);
        std.mem.writeInt(u32, args[4..8], b, .little);
        const buf = l.vm.argument(.buf, &args) catch return null;
        const v = l.vm.callInt(id, &.{ .integer(0), .integer(method), buf }) catch |err| {
            l.failed(id, err);
            return null;
        };
        return @truncate(v);
    }

    fn setKeyLight(l: *Laptop, level: u8) void {
        if (l.key_light == null) return l.mention("[keys] keyboard light: none reported\n", .{});
        l.key_light = @min(level, 3);
        _ = l.asusCall(ASUS_SET, ASUS_KEY_LIGHT, 0x80 | @as(u32, l.key_light.?));
        l.mention("[keys] keyboard light {d} of 3\n", .{l.key_light.?});
    }

    fn asusKey(l: *Laptop) void {
        const code = l.askInt(l.asus.?, "_WED", &.{.integer(l.asus_event)}) orelse return;
        const level = l.key_light orelse 0;
        switch (@as(u32, @truncate(code))) {
            0xffff_ffff => {}, // nothing (more) in the firmware's queue
            0x11...0x1f => l.press(.brightness_up),
            0x20...0x2e => l.press(.brightness_down),
            0x30 => l.press(.volume_up),
            0x31 => l.press(.volume_down),
            0x32 => l.press(.mute),
            0x33, 0x35 => l.press(.lock),
            0x40 => l.press(.previous),
            0x41 => l.press(.next),
            0x45 => l.press(.play),
            0x6b => l.press(.touchpad),
            0x7c => l.press(.mic_mute),
            0xc4 => l.setKeyLight(level +| 1),
            0xc5 => l.setKeyLight(level -| 1),
            0xc7 => l.setKeyLight(if (level >= 3) 0 else level + 1),
            // The charger in and out, and changes of the battery: the
            // battery's own Notify tells them.
            0x57, 0x58, 0x6e, 0xcf => {},
            else => |c| l.mention("[keys] ASUS event 0x{x}: no command for it\n", .{c}),
        }
    }

    fn press(l: *Laptop, key: Key) void {
        l.mention("[keys] {t}\n", .{key});
        l.sys.key(l.sys.ctx, key);
    }

    // ── Running ─────────────────────────────────────────────────────────

    /// The controller's events, the power button, and what is due. True:
    /// `state` changed.
    pub fn poll(l: *Laptop) bool {
        const before = l.state;
        const now = nowOf(l);
        if (now >= l.chatter_due) {
            l.chatter = 0;
            l.chatter_due = now + CHATTER_US;
        }
        if (l.mode.acpi()) if (l.fadt) |*f| if (pm.pressed(f, l.pmIo())) l.press(.power);
        if (l.ec_node != null and now >= l.ec_retry) l.events();
        l.deliver();
        // (a Notify asks at once, but firmware whose _BST notifies too must
        // not keep it going)
        if (nowOf(l) >= l.battery_due and (l.power_read == 0 or nowOf(l) >= l.power_read + 1_000_000)) l.readPower();
        if (l.lid != null and !l.lid_notifies and nowOf(l) >= l.lid_due) {
            l.lid_due = nowOf(l) + LID_US;
            l.readLid();
        }
        return !std.meta.eql(before, l.state);
    }

    fn events(l: *Laptop) void {
        for (0..8) |_| {
            if (!l.controller.eventWaiting()) return;
            const q = (l.controller.query() catch {
                l.ec_retry = nowOf(l) + 1_000_000;
                l.mention("[ec] a query failed: status 0x{x} step {d}\n", .{ l.controller.last_status, l.controller.last_step });
                return;
            }) orelse return;
            const hex = "0123456789ABCDEF";
            const name = [4]u8{ '_', 'Q', hex[q >> 4], hex[q & 15] };
            const id = l.vm.child(l.ec_node.?, &name) orelse {
                l.mention("[ec] event 0x{x}: no {s}\n", .{ q, &name });
                continue;
            };
            l.mention("[ec] event {s}\n", .{&name});
            l.notified = 0;
            _ = l.vm.call(id, &.{}) catch |err| l.failed(id, err);
            // ASUS firmware sends the brightness keys (_Q0E down, _Q0F up)
            // to the display that the graphics driver has declared in the
            // OpRegion. While none is declared, it sends nothing.
            if (l.asus != null and l.notified == 0) {
                if (q == 0x0e) l.press(.brightness_down);
                if (q == 0x0f) l.press(.brightness_up);
            }
            l.deliver();
        }
    }

    fn deliver(l: *Laptop) void {
        // (what these run may notify again: a few rounds, never for ever)
        for (0..4) |_| {
            const n = l.queued;
            if (n == 0) return;
            const batch = l.queue;
            l.queued = 0;
            for (batch[0..n]) |e| l.handle(e.node, e.value);
        }
        l.queued = 0;
    }

    fn handle(l: *Laptop, node: Id, v: u32) void {
        for (l.batteries[0..l.battery_count], 0..) |b, i| if (b == node) {
            if (v == 0x81) l.info_due[i] = true;
            l.battery_due = 0;
            return;
        };
        if (l.charger == node) {
            l.battery_due = 0;
            return;
        }
        if (l.lid == node) {
            l.lid_notifies = true;
            l.lid_trusted = true;
            return l.readLid();
        }
        if (l.asus == node) {
            if (v == l.asus_event) l.asusKey();
            return;
        }
        // (processors and thermal zones: power policy, not here)
        if (l.vm.object(node).* != .device or l.vm.hasId(node, "ACPI0007")) return;
        // (0x02 is the button's other use, waking the machine)
        if (l.vm.hasId(node, "PNP0C0C")) return if (v == 0x80) l.press(.power);
        if (l.vm.hasId(node, "PNP0C0E")) return if (v == 0x80) l.press(.sleep);
        if (l.isDisplay(node)) switch (v) {
            0x86 => return l.press(.brightness_up),
            0x87 => return l.press(.brightness_down),
            else => {},
        };
        var b: [80]u8 = undefined;
        l.mention("[aml] notify {s} 0x{x}: nothing here takes it\n", .{ l.vm.pathText(node, &b), v });
    }

    /// An output of a display adapter (ACPI appendix B).
    fn isDisplay(l: *Laptop, node: Id) bool {
        for ([_]*const [4]u8{ "_BCL", "_DCS", "_DGS" }) |n| if (l.vm.child(node, n) != null) return true;
        const up = l.vm.parentOf(node) orelse return false;
        return l.vm.child(up, "_DOD") != null or l.vm.child(up, "_DOS") != null;
    }

    fn readLid(l: *Laptop) void {
        const v = l.askInt(l.lid.?, "_LID", &.{}) orelse {
            l.lid_failures += 1;
            if (l.lid_failures >= 3) {
                l.say("[lid] cannot be read: left alone\n", .{});
                l.lid = null;
                l.state.lid_closed = null;
            }
            return;
        };
        l.lid_failures = 0;
        const closed = v == 0;
        // A first reading of "closed" is more likely a reading that does
        // not work than a machine started shut: believed only once the lid
        // was seen open, or has reported a change itself.
        if (!closed) l.lid_trusted = true;
        if (!l.lid_trusted) return l.mention("[lid] reads closed from the start: not believed yet\n", .{});
        if (l.state.lid_closed != closed) l.mention("[lid] {s}\n", .{if (closed) "closed" else "open"});
        l.state.lid_closed = closed;
    }

    fn known(l: *Laptop, v: aml.Value, i: usize) ?u32 {
        const n = l.vm.toInt(l.vm.element(v, i)) catch return null;
        // (all ones in 32 bits is "unknown"; some firmware says it in 64)
        return if (n & 0xffff_ffff == 0xffff_ffff or n > 0xffff_ffff) null else @intCast(n);
    }

    fn readInfo(l: *Laptop, i: usize) bool {
        const id = l.batteries[i];
        // _BIX is _BIF with a revision in front (and more after it).
        var at: usize = 1;
        const v = l.ask(id, "_BIX", &.{}) orelse blk: {
            at = 0;
            break :blk l.ask(id, "_BIF", &.{}) orelse return false;
        };
        const c = &l.cells[i];
        const unit = l.known(v, at) orelse 0;
        c.amps = unit == 1;
        c.design = l.known(v, at + 1);
        c.full = l.known(v, at + 2);
        // (a full charge of 0 is a gauge that has not learned one)
        if (c.full == 0) c.full = null;
        if (c.design == 0) c.design = null;
        if (l.info_due[i]) l.mention("[battery] {d}: design {?d}, full {?d} {s}h\n", .{ i, c.design, c.full, if (c.amps) "mA" else "mW" });
        return c.full != null or c.design != null;
    }

    fn readPower(l: *Laptop) void {
        l.power_read = nowOf(l);
        l.battery_due = l.power_read + BATTERY_US;
        if (l.charger) |id| if (l.askInt(id, "_PSR", &.{})) |v| {
            const on = v & 1 != 0;
            if (l.state.ac != on) l.mention("[battery] charger {s}\n", .{if (on) "in" else "out"});
            l.state.ac = on;
        };
        l.reads +%= 1;
        var cells: [MAX_BATTERIES]Cell = undefined;
        var n: usize = 0;
        var asked: usize = 0;
        for (0..l.battery_count) |i| {
            const id = l.batteries[i];
            if (l.vm.child(id, "_STA") != null) {
                const s = l.askInt(id, "_STA", &.{}) orelse continue;
                if (s & 0x10 == 0) { // no battery in the bay
                    l.info_due[i] = true;
                    continue;
                }
            }
            asked += 1;
            // (its information first: some firmware settles there which
            // unit _BST answers in)
            if (l.info_due[i] or l.reads % INFO_EVERY == 0) l.info_due[i] = !l.readInfo(i);
            const v = l.ask(id, "_BST", &.{}) orelse continue;
            const c = &l.cells[i];
            c.state = l.known(v, 0) orelse 0;
            c.rate = l.known(v, 1);
            c.remaining = l.known(v, 2);
            c.millivolts = l.known(v, 3);
            cells[n] = c.*;
            n += 1;
        }
        const got = summary(cells[0..n], l.state.ac);
        if (got == null and asked > 0) {
            // (one bad reading: the last good one stands for a while)
            l.battery_failures += 1;
            l.mention("[battery] no charge level (state 0x{x}, remaining {?d}, {?d} mV)\n", .{ l.cells[0].state, l.cells[0].remaining, l.cells[0].millivolts });
            if (l.battery_failures < 4) return;
        } else l.battery_failures = 0;
        l.state.battery = got;
        const b = got orelse return;
        const show = if (l.shown) |s| s.charging != b.charging or @max(s.percent, b.percent) - @min(s.percent, b.percent) >= 5 else true;
        if (!show) return;
        l.shown = b;
        l.say("[battery] {d}% {s}, {d} min left (state 0x{x}, rate {?d}, {?d} of {?d} {s}h, {?d} mV)\n", .{
            b.percent, if (b.charging) "on the charger" else "on battery", b.minutes_left, l.cells[0].state, l.cells[0].rate, l.cells[0].remaining, l.cells[0].full, if (l.cells[0].amps) "mA" else "mW", l.cells[0].millivolts,
        });
    }
};

/// The ports AML may use. Not those other drivers own, or that would take
/// the machine from under the system: the interrupt controllers and timer,
/// the keyboard controller, the clock, PCI configuration and the reset
/// register.
pub fn portAllowed(at: u64, bits: u8, writing: bool) bool {
    if (bits > 32 or at > 0xffff or at + bits / 8 > 0x1_0000) return false;
    const taken = [_][2]u16{ .{ 0x20, 0x21 }, .{ 0x40, 0x43 }, .{ 0x60, 0x60 }, .{ 0x64, 0x64 }, .{ 0x70, 0x71 }, .{ 0xa0, 0xa1 }, .{ 0xcf8, 0xcff } };
    const last = at + bits / 8 - 1;
    for (taken) |r| if (writing and at <= r[1] and last >= r[0]) return false;
    return true;
}

test {
    _ = @import("laptop_test.sig");
}
