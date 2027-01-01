//! An NVIDIA card through its driver: memory, copies, the kernels of
//! card_kernels.sig, how busy and how hot it is. Nothing of NVIDIA's but the
//! driver is needed. In its place the processor can play the card, for the
//! tests; and a third kind only counts the memory that would be taken.
const std = @import("std");
const kernels = @import("card_kernels.sig");
const teams = @import("card_teams.sig");
const play = @import("card_play.sig");
const Pool = @import("task_pool").Pool;

pub const Args = kernels.Args;
pub const Kernel = kernels.Kernel;
pub const Team = teams.Team;
pub const Error = error{
    /// The driver said no; `Card.trouble` says where.
    CardFailed,
    CardFull,
};

pub const Device = struct {
    kind: union(enum) { card: *Card, played: *Pool, counted },
    base: u64 = 0,
    size: u64 = 0,
    used: u64 = 0,
    /// Work given to the card since it was last waited for, in products.
    given: u64 = 0,

    pub fn take(d: *Device, bytes: usize) Error!u64 {
        const all = std.mem.alignForward(u64, bytes, 256);
        if (all > d.size - d.used) return error.CardFull;
        defer d.used += all;
        return d.base + d.used;
    }
    pub fn run(d: *Device, comptime kernel: Kernel, items: usize, args: Args) Error!void {
        if (items == 0) return;
        std.debug.assert(items <= std.math.maxInt(u32) - kernels.block);
        switch (d.kind) {
            .counted => unreachable,
            .card => |c| try c.start(@tagName(kernel), c.functions[@backingInt(kernel)], @intCast((items + kernels.block - 1) / kernels.block), kernels.block, @intCast(items), args),
            .played => |pool| {
                const Job = struct {
                    args: Args,
                    items: usize,
                    const share = 1024;
                    pub fn run(j: *const @This(), part: usize) void {
                        for (part * share..@min(j.items, part * share + share)) |i| @call(.always_inline, @field(kernels.list, @tagName(kernel)), .{ @as(u32, @intCast(i)), j.args });
                    }
                };
                pool.each((items + Job.share - 1) / Job.share, &Job{ .args = args, .items = items });
            },
        }
    }
    /// `work`: products of two numbers in one block. No start of the card
    /// lasts long: Windows ends programs that keep it for two seconds.
    pub fn team(d: *Device, which: Team, blocks: usize, work: usize, args: Args) Error!void {
        return d.teamFrom(which, 0, blocks, work, args);
    }
    /// Only `blocks` blocks from block `begins` on.
    pub fn teamFrom(d: *Device, which: Team, begins: usize, blocks: usize, work: usize, args: Args) Error!void {
        if (blocks == 0) return;
        const most = 1 << 38;
        switch (d.kind) {
            .counted => unreachable,
            .played => play.run(which, &args, begins, blocks),
            .card => |c| {
                const some = std.math.clamp(most / @max(1, work), 1, blocks);
                var first: usize = 0;
                while (first < blocks) : (first += some) {
                    const part = @min(some, blocks - first);
                    try c.start(@tagName(which), c.teams[@backingInt(which)], @intCast(part), teams.threads, @intCast(begins + first), args);
                    d.given += part * work;
                    if (d.given > most) try d.wait();
                }
            },
        }
    }
    pub fn zero(d: *Device, to: u64, bytes: usize) Error!void {
        switch (d.kind) {
            .counted => unreachable,
            .card => |c| try c.check("cuMemsetD8", c.driver.cuMemsetD8_v2(to, 0, bytes)),
            .played => @memset(@as([*]u8, @ptrFromInt(to))[0..bytes], 0),
        }
    }
    /// The bytes may change afterwards.
    pub fn put(d: *Device, to: u64, bytes: []const u8) Error!void {
        if (bytes.len == 0) return;
        switch (d.kind) {
            .counted => unreachable,
            .card => |c| try c.check("cuMemcpyHtoD", c.driver.cuMemcpyHtoD_v2(to, bytes.ptr, bytes.len)),
            .played => @memcpy(@as([*]u8, @ptrFromInt(to))[0..bytes.len], bytes),
        }
    }
    /// After all that was started before.
    pub fn get(d: *Device, bytes: []u8, from: u64) Error!void {
        if (bytes.len == 0) return;
        switch (d.kind) {
            .counted => unreachable,
            .card => |c| {
                d.given = 0;
                try c.check("cuMemcpyDtoH", c.driver.cuMemcpyDtoH_v2(bytes.ptr, from, bytes.len));
            },
            .played => @memcpy(bytes, @as([*]const u8, @ptrFromInt(from))[0..bytes.len]),
        }
    }
    /// A layer that waits in RAM comes to its slot beside the running work,
    /// after the slot's last use. `from` stays as it is.
    pub fn fetch(d: *Device, slot: usize, to: u64, from: []const u8) Error!void {
        switch (d.kind) {
            .counted => unreachable,
            .played => try d.put(to, from),
            .card => |c| try c.fetch(slot, to, from),
        }
    }
    /// What a slot holds goes to RAM beside the running work, after what was
    /// started up to here.
    pub fn leave(d: *Device, slot: usize, from: u64, to: []u8) Error!void {
        switch (d.kind) {
            .counted => unreachable,
            .played => try d.get(to, from),
            .card => |c| {
                try d.end(slot);
                try c.leave(slot, from, to);
            },
        }
    }
    /// What is started from here on waits until the slot is filled, or left.
    pub fn begin(d: *Device, slot: usize) Error!void {
        if (d.kind == .card) try d.kind.card.begin(slot);
    }
    /// What was started up to here was the slot's last use.
    pub fn end(d: *Device, slot: usize) Error!void {
        if (d.kind == .card) try d.kind.card.check("cuEventRecord", d.kind.card.driver.cuEventRecord(d.kind.card.aside.slots[slot].used, null));
    }
    /// What this thread does from here on is for this device. Only needed
    /// where there are several.
    pub fn use(d: *Device) Error!void {
        if (d.kind == .card) try d.kind.card.use();
    }
    pub fn wait(d: *Device) Error!void {
        d.given = 0;
        if (d.kind == .card) try d.kind.card.check("cuCtxSynchronize", d.kind.card.driver.cuCtxSynchronize());
    }
};

/// The driver, or what stands in for it on a Mac (metal_card.sig).
const metal = @import("metal_card");
const on_mac = @import("builtin").os.tag == .macos;
const Library = metal.Library;
const LoadLibraryExA = if (on_mac) metal.loadLibrary else windows_loader.LoadLibraryExA;
const GetProcAddress = if (on_mac) metal.find else windows_loader.GetProcAddress;
const windows_loader = struct {
    extern "kernel32" fn LoadLibraryExA([*:0]const u8, ?*anyopaque, u32) callconv(.winapi) ?*Library;
    extern "kernel32" fn GetProcAddress(*Library, [*:0]const u8) callconv(.winapi) ?*const anyopaque;
};
const system_folder_only = 0x800;

fn resolve(library: *Library, table: anytype) bool {
    inline for (@typeInfo(@TypeOf(table.*)).@"struct".field_names) |name| @field(table, name) = @ptrCast(@alignCast(GetProcAddress(library, name) orelse return false));
    return true;
}

/// Names and types from cuda.h; the versions are what its macros choose.
const Driver = struct {
    cuInit: *const fn (u32) callconv(.c) c_int,
    cuDeviceGetCount: *const fn (*c_int) callconv(.c) c_int,
    cuDeviceGet: *const fn (*c_int, c_int) callconv(.c) c_int,
    cuDeviceGetName: *const fn ([*]u8, c_int, c_int) callconv(.c) c_int,
    cuDeviceGetLuid: *const fn (*[8]u8, *c_uint, c_int) callconv(.c) c_int,
    cuDeviceGetPCIBusId: *const fn ([*]u8, c_int, c_int) callconv(.c) c_int,
    cuDeviceGetAttribute: *const fn (*c_int, c_int, c_int) callconv(.c) c_int,
    cuDevicePrimaryCtxRetain: *const fn (*?*anyopaque, c_int) callconv(.c) c_int,
    cuDevicePrimaryCtxRelease_v2: *const fn (c_int) callconv(.c) c_int,
    cuDevicePrimaryCtxSetFlags_v2: *const fn (c_int, u32) callconv(.c) c_int,
    cuCtxSetCurrent: *const fn (?*anyopaque) callconv(.c) c_int,
    cuCtxSynchronize: *const fn () callconv(.c) c_int,
    cuMemGetInfo_v2: *const fn (*usize, *usize) callconv(.c) c_int,
    cuMemAlloc_v2: *const fn (*u64, usize) callconv(.c) c_int,
    cuMemFree_v2: *const fn (u64) callconv(.c) c_int,
    cuMemsetD8_v2: *const fn (u64, u8, usize) callconv(.c) c_int,
    cuMemcpyHtoD_v2: *const fn (u64, *const anyopaque, usize) callconv(.c) c_int,
    cuMemcpyDtoH_v2: *const fn (*anyopaque, u64, usize) callconv(.c) c_int,
    cuMemcpyDtoD_v2: *const fn (u64, u64, usize) callconv(.c) c_int,
    cuModuleLoadDataEx: *const fn (*?*anyopaque, *const anyopaque, u32, [*]const c_int, [*]const ?*anyopaque) callconv(.c) c_int,
    cuModuleUnload: *const fn (?*anyopaque) callconv(.c) c_int,
    cuModuleGetFunction: *const fn (*?*anyopaque, ?*anyopaque, [*:0]const u8) callconv(.c) c_int,
    cuMemHostAlloc: *const fn (*?*anyopaque, usize, u32) callconv(.c) c_int,
    cuMemFreeHost: *const fn (*anyopaque) callconv(.c) c_int,
    cuStreamCreate: *const fn (*?*anyopaque, u32) callconv(.c) c_int,
    cuStreamDestroy_v2: *const fn (?*anyopaque) callconv(.c) c_int,
    cuStreamWaitEvent: *const fn (?*anyopaque, ?*anyopaque, u32) callconv(.c) c_int,
    cuEventCreate: *const fn (*?*anyopaque, u32) callconv(.c) c_int,
    cuEventRecord: *const fn (?*anyopaque, ?*anyopaque) callconv(.c) c_int,
    cuEventQuery: *const fn (?*anyopaque) callconv(.c) c_int,
    cuEventElapsedTime_v2: *const fn (*f32, ?*anyopaque, ?*anyopaque) callconv(.c) c_int,
    cuEventDestroy_v2: *const fn (?*anyopaque) callconv(.c) c_int,
    cuMemcpyHtoDAsync_v2: *const fn (u64, *const anyopaque, usize, ?*anyopaque) callconv(.c) c_int,
    cuMemcpyDtoHAsync_v2: *const fn (*anyopaque, u64, usize, ?*anyopaque) callconv(.c) c_int,
    cuLaunchKernel: *const fn (?*anyopaque, u32, u32, u32, u32, u32, u32, u32, ?*anyopaque, [*]const ?*const anyopaque, ?*anyopaque) callconv(.c) c_int,
};
const out_of_memory = 2;
const attribute_major = 75;
const jit_error_log = 5;
const jit_error_log_bytes = 6;
const blocking_sync = 4;
/// A stream that does not wait for what runs without one.
const stream_of_its_own = 1;
/// Slots for layers that wait in RAM, and after them for their inputs.
pub const most_slots = 9;
pub const input_slots = 3;
/// And for the optimizer's memories.
pub const state_slots = 2;

/// Copies beside the running work, and how long they and the waiting took.
const Aside = struct {
    const Slot = struct { ready: ?*anyopaque = null, used: ?*anyopaque = null };
    /// A piece of time. The card is behind with what it was told, so they are
    /// read much later.
    const Span = struct {
        from: ?*anyopaque = null,
        to: ?*anyopaque = null,
        what: enum { nothing, copy, wait } = .nothing,
    };
    stream: ?*anyopaque = null,
    slots: [most_slots + input_slots + state_slots]Slot = @splat(.{}),
    spans: [256]Span = @splat(.{}),
    next: usize = 0,
    /// Milliseconds so far.
    copying: f64 = 0,
    waiting: f64 = 0,
};
pub const ptx: [:0]const u8 = @embedFile("card_kernels.ptx");

pub const Card = struct {
    driver: Driver = undefined,
    device: c_int = 0,
    /// Its place in the driver's list.
    place: usize = 0,
    context: ?*anyopaque = null,
    module: ?*anyopaque = null,
    functions: [std.enums.values(Kernel).len]?*anyopaque = undefined,
    teams: [std.enums.values(Team).len]?*anyopaque = undefined,
    memory: u64 = 0,
    memory_bytes: u64 = 0,
    pinned: ?*anyopaque = null,
    pinned_bytes: u64 = 0,
    aside: Aside = .{},
    /// The last call that failed, and what it said.
    call: []const u8 = "",
    code: c_int = 0,
    /// The kernel started last. Only with `times` it is surely the one that failed.
    last: []const u8 = "none",
    name_room: [128]u8 = undefined,
    /// Bytes that may be taken of it; 0: all.
    budget: u64 = 0,
    name: []const u8 = "",
    log: [2048]u8 = undefined,
    words: [2300]u8 = undefined,
    /// When set, each kernel is waited for and its time added up. Slower.
    times: ?*Times = null,

    pub const OpenError = error{ NoDriver, NoCard, TooOld } || Error;

    /// Which card: its place in the driver's list, or Windows' number for it.
    pub const Which = union(enum) {
        index: usize,
        luid: u64,
        /// The numbers change when the computer starts anew, names do not:
        /// the card with the number, else the one of this name after `nth`
        /// others of it.
        named: struct { name: []const u8, nth: usize, luid: ?u64, budget: u64 },
        /// "1", "luid:000000000000F2A1", or "NVIDIA GeForce RTX 5090#0" with
        /// "=6.5" behind it or not, the GiB that may be taken of it, and
        /// "@luid:000000000000F2A1" or not. The text stays with it.
        pub fn read(text: []const u8) ?Which {
            if (std.mem.findScalar(u8, text, '#')) |mark| {
                const end = std.mem.findScalarPos(u8, text, mark, '@') orelse text.len;
                const by: ?Which = if (end < text.len) (read(text[end + 1 ..]) orelse return null) else null;
                if (mark == 0 or (by != null and by.? != .luid)) return null;
                const equals = std.mem.findScalarPos(u8, text[0..end], mark, '=') orelse end;
                const gib = if (equals < end) std.fmt.parseFloat(f64, text[equals + 1 .. end]) catch return null else 0;
                if (!(gib >= 0 and gib <= 1024)) return null;
                return .{ .named = .{ .name = text[0..mark], .nth = std.fmt.parseInt(u32, text[mark + 1 .. equals], 10) catch return null, .luid = if (by) |x| x.luid else null, .budget = @intFromFloat(gib * (1 << 30)) } };
            }
            const luid = "luid:";
            if (std.mem.startsWith(u8, text, luid)) return .{ .luid = std.fmt.parseInt(u64, text[luid.len..], 16) catch return null };
            return .{ .index = std.fmt.parseInt(u32, text, 10) catch return null };
        }
    };
    pub fn may(c: *Card, which: Which) void {
        c.budget = if (which == .named) which.named.budget else 0;
    }
    /// How many cards there are; 0 without a driver.
    pub fn number() usize {
        const S = struct {
            var driver: Driver = undefined;
        };
        const library = LoadLibraryExA("nvcuda.dll", null, system_folder_only) orelse return 0;
        if (!resolve(library, &S.driver)) return 0;
        var n: c_int = 0;
        if (S.driver.cuInit(0) != 0 or S.driver.cuDeviceGetCount(&n) != 0) return 0;
        return @intCast(@max(0, n));
    }
    /// The place of the card among `all`; null: there is none.
    fn find(c: *const Card, which: Which, all: usize) ?usize {
        const d = &c.driver;
        var same: usize = 0;
        const wanted = switch (which) {
            .index => |i| return if (i < all) i else null,
            .luid => |x| x,
            .named => |x| {
                if (x.luid) |number_| if (c.find(.{ .luid = number_ }, all)) |i| return i;
                for (0..all) |i| {
                    var device: c_int = 0;
                    var room: [256]u8 = @splat(0);
                    if (d.cuDeviceGet(&device, @intCast(i)) != 0 or d.cuDeviceGetName(&room, room.len, device) != 0) continue;
                    if (!std.mem.eql(u8, std.mem.sliceTo(&room, 0), x.name)) continue;
                    if (same == x.nth) return i;
                    same += 1;
                }
                return null;
            },
        };
        for (0..all) |i| {
            var device: c_int = 0;
            var bytes: [8]u8 = undefined;
            var nodes: c_uint = 0;
            if (d.cuDeviceGet(&device, @intCast(i)) == 0 and d.cuDeviceGetLuid(&bytes, &nodes, device) == 0 and std.mem.readInt(u64, &bytes, .little) == wanted) return i;
        }
        return null;
    }

    /// The first card. The kernels come with `load`.
    pub fn open(c: *Card) OpenError!void {
        return c.openAt(.{ .index = 0 });
    }
    /// `NoCard` also when there is none of that name.
    pub fn openAt(c: *Card, which: Which) OpenError!void {
        c.* = .{};
        const library = LoadLibraryExA("nvcuda.dll", null, system_folder_only) orelse return error.NoDriver;
        if (!resolve(library, &c.driver)) return error.NoDriver;
        const d = &c.driver;
        var count: c_int = 0;
        if (d.cuInit(0) != 0 or d.cuDeviceGetCount(&count) != 0 or count < 1) return error.NoCard;
        const all: usize = @intCast(count);
        c.place = c.find(which, all) orelse return error.NoCard;
        try c.check("cuDeviceGet", d.cuDeviceGet(&c.device, @intCast(c.place)));
        try c.check("cuDeviceGetName", d.cuDeviceGetName(&c.name_room, c.name_room.len, c.device));
        c.name = std.mem.sliceTo(&c.name_room, 0);
        var major: c_int = 0;
        try c.check("cuDeviceGetAttribute", d.cuDeviceGetAttribute(&major, attribute_major, c.device));
        // The first with tensor cores for bf16.
        if (major < 8) return error.TooOld;
        _ = d.cuDevicePrimaryCtxSetFlags_v2(c.device, blocking_sync);
        try c.check("cuDevicePrimaryCtxRetain", d.cuDevicePrimaryCtxRetain(&c.context, c.device));
        errdefer c.close();
        c.may(which);
        try c.use();
    }
    /// From here on what this thread does is for this card.
    pub fn use(c: *Card) Error!void {
        try c.check("cuCtxSetCurrent", c.driver.cuCtxSetCurrent(c.context));
    }
    pub fn is(c: *const Card, which: Which) bool {
        var count: c_int = 0;
        return c.context != null and c.driver.cuDeviceGetCount(&count) == 0 and c.find(which, @intCast(@max(0, count))) == c.place;
    }
    /// The kernels, and `bytes` of memory as a device.
    pub fn load(c: *Card, bytes: u64) Error!Device {
        const d = &c.driver;
        if (c.module == null) {
            c.log[0] = 0;
            const options = [_]c_int{ jit_error_log, jit_error_log_bytes };
            const values = [_]?*anyopaque{ &c.log, @ptrFromInt(c.log.len) };
            try c.check("cuModuleLoadDataEx", d.cuModuleLoadDataEx(&c.module, ptx.ptr, options.len, &options, &values));
            inline for (comptime std.enums.values(Kernel), &c.functions) |k, *f| try c.check("cuModuleGetFunction", d.cuModuleGetFunction(f, c.module, "train_" ++ @tagName(k)));
            inline for (comptime std.enums.values(Team), &c.teams) |k, *f| try c.check("cuModuleGetFunction", d.cuModuleGetFunction(f, c.module, "train_" ++ @tagName(k)));
        }
        if (c.aside.stream == null) try c.openAside();
        try c.check("cuMemAlloc", d.cuMemAlloc_v2(&c.memory, bytes));
        c.memory_bytes = bytes;
        return c.again();
    }
    /// The memory that it has, for another run.
    pub fn again(c: *Card) Device {
        return .{ .kind = .{ .card = c }, .base = c.memory, .size = c.memory_bytes };
    }
    /// More memory, in which the first `keep` bytes are as they were. Null:
    /// there is no room for both, and nothing has changed.
    pub fn grow(c: *Card, bytes: u64, keep: u64) ?Device {
        const d = &c.driver;
        var new: u64 = 0;
        if (d.cuMemAlloc_v2(&new, bytes) != 0) return null;
        // The copy itself does not wait.
        if (d.cuMemcpyDtoD_v2(new, c.memory, keep) != 0 or d.cuCtxSynchronize() != 0) {
            _ = d.cuMemFree_v2(new);
            return null;
        }
        c.give();
        c.memory = new;
        c.memory_bytes = bytes;
        return c.again();
    }
    /// Between two runs only the kernels and the memory stay. `to`: where
    /// the card is then.
    pub fn rest(c: *Card, to: *Card) void {
        _ = c.driver.cuCtxSynchronize();
        c.addTimes();
        c.unpin();
        c.times = null;
        c.aside.copying = 0;
        c.aside.waiting = 0;
        c.moveTo(to);
    }
    pub fn moveTo(c: *Card, to: *Card) void {
        to.* = c.*;
        to.name = std.mem.sliceTo(&to.name_room, 0);
        c.* = .{};
    }
    fn unpin(c: *Card) void {
        if (c.pinned) |p| _ = c.driver.cuMemFreeHost(p);
        c.pinned = null;
        c.pinned_bytes = 0;
    }
    /// Memory of the computer that copies fast; null when there is none left.
    pub fn pin(c: *Card, bytes: usize) ?[]u8 {
        if (c.driver.cuMemHostAlloc(&c.pinned, bytes, 0) != 0) c.pinned = null;
        c.pinned_bytes = if (c.pinned == null) 0 else bytes;
        return @as([*]u8, @ptrCast(c.pinned orelse return null))[0..bytes];
    }
    fn openAside(c: *Card) Error!void {
        const d = &c.driver;
        try c.check("cuStreamCreate", d.cuStreamCreate(&c.aside.stream, stream_of_its_own));
        for (&c.aside.slots) |*x| for ([_]*?*anyopaque{ &x.ready, &x.used }) |event| try c.check("cuEventCreate", d.cuEventCreate(event, 0));
        for (&c.aside.spans) |*x| for ([_]*?*anyopaque{ &x.from, &x.to }) |event| try c.check("cuEventCreate", d.cuEventCreate(event, 0));
    }
    /// Adds up the times that are known by now.
    pub fn addTimes(c: *Card) void {
        for (&c.aside.spans) |*x| c.known(x);
    }
    fn known(c: *Card, x: *Aside.Span) void {
        var ms: f32 = 0;
        if (x.what == .nothing or c.driver.cuEventQuery(x.to) != 0 or c.driver.cuEventElapsedTime_v2(&ms, x.from, x.to) != 0) return;
        (if (x.what == .copy) &c.aside.copying else &c.aside.waiting).* += @max(0, ms);
        x.what = .nothing;
    }
    fn span(c: *Card) *Aside.Span {
        const x = &c.aside.spans[c.aside.next % c.aside.spans.len];
        c.aside.next += 1;
        c.known(x);
        return x;
    }
    fn fetch(c: *Card, slot: usize, to: u64, from: []const u8) Error!void {
        const d = &c.driver;
        const at = &c.aside.slots[slot];
        const s = c.aside.stream;
        const x = c.span();
        try c.check("cuStreamWaitEvent", d.cuStreamWaitEvent(s, at.used, 0));
        try c.check("cuEventRecord", d.cuEventRecord(x.from, s));
        try c.check("cuMemcpyHtoDAsync", d.cuMemcpyHtoDAsync_v2(to, from.ptr, from.len, s));
        try c.check("cuEventRecord", d.cuEventRecord(x.to, s));
        try c.check("cuEventRecord", d.cuEventRecord(at.ready, s));
        x.what = .copy;
    }
    fn leave(c: *Card, slot: usize, from: u64, to: []u8) Error!void {
        const d = &c.driver;
        const at = &c.aside.slots[slot];
        const s = c.aside.stream;
        const x = c.span();
        try c.check("cuStreamWaitEvent", d.cuStreamWaitEvent(s, at.used, 0));
        try c.check("cuEventRecord", d.cuEventRecord(x.from, s));
        try c.check("cuMemcpyDtoHAsync", d.cuMemcpyDtoHAsync_v2(to.ptr, from, to.len, s));
        try c.check("cuEventRecord", d.cuEventRecord(x.to, s));
        try c.check("cuEventRecord", d.cuEventRecord(at.ready, s));
        x.what = .copy;
    }
    fn begin(c: *Card, slot: usize) Error!void {
        const d = &c.driver;
        const x = c.span();
        try c.check("cuEventRecord", d.cuEventRecord(x.from, null));
        try c.check("cuStreamWaitEvent", d.cuStreamWaitEvent(null, c.aside.slots[slot].ready, 0));
        try c.check("cuEventRecord", d.cuEventRecord(x.to, null));
        x.what = .wait;
    }
    pub fn give(c: *Card) void {
        if (c.memory != 0) _ = c.driver.cuMemFree_v2(c.memory);
        c.memory = 0;
        c.memory_bytes = 0;
    }
    pub fn close(c: *Card) void {
        if (c.context == null) return;
        _ = c.driver.cuCtxSetCurrent(c.context);
        // Copies that still run read from memory that is given back here.
        _ = c.driver.cuCtxSynchronize();
        for (&c.aside.slots) |*x| for ([_]?*anyopaque{ x.ready, x.used }) |event| if (event != null) {
            _ = c.driver.cuEventDestroy_v2(event);
        };
        for (&c.aside.spans) |*x| for ([_]?*anyopaque{ x.from, x.to }) |event| if (event != null) {
            _ = c.driver.cuEventDestroy_v2(event);
        };
        if (c.aside.stream) |s| _ = c.driver.cuStreamDestroy_v2(s);
        c.aside = .{};
        c.give();
        c.unpin();
        if (c.module) |m| _ = c.driver.cuModuleUnload(m);
        _ = c.driver.cuDevicePrimaryCtxRelease_v2(c.device);
        c.module = null;
        c.context = null;
    }
    pub fn free(c: *Card) Error!u64 {
        var left: usize = 0;
        var total: usize = 0;
        try c.check("cuMemGetInfo", c.driver.cuMemGetInfo_v2(&left, &total));
        return left;
    }
    /// What failed last, for people who look for the reason.
    pub fn trouble(c: *Card) []const u8 {
        const log = if (std.mem.eql(u8, c.call, "cuModuleLoadDataEx")) std.mem.sliceTo(&c.log, 0) else "";
        return std.fmt.bufPrint(&c.words, "{s} gave {d}, last kernel {s} {s}", .{ c.call, c.code, c.last, log }) catch c.call;
    }
    fn check(c: *Card, call: []const u8, code: c_int) Error!void {
        if (code == 0) return;
        c.call = call;
        c.code = code;
        return if (code == out_of_memory) error.CardFull else error.CardFailed;
    }
    fn start(c: *Card, name: []const u8, function: ?*anyopaque, groups: u32, threads: u32, last: u32, args: Args) Error!void {
        var a = args;
        var l = last;
        var list: [a.p.len + a.n.len + a.f.len + 1]?*const anyopaque = undefined;
        for (&a.p, list[0..a.p.len]) |*x, *to| to.* = x;
        for (&a.n, list[a.p.len..][0..a.n.len]) |*x, *to| to.* = x;
        for (&a.f, list[a.p.len + a.n.len ..][0..a.f.len]) |*x, *to| to.* = x;
        list[list.len - 1] = &l;
        const from = if (c.times != null) now() else 0;
        c.last = name;
        try c.check(name, c.driver.cuLaunchKernel(function, groups, 1, 1, threads, 1, 1, 0, null, &list, null));
        if (c.times) |t| {
            try c.check("cuCtxSynchronize", c.driver.cuCtxSynchronize());
            t.add(name, now() - from);
        }
    }
};

pub const Times = struct {
    list: [128]struct { name: []const u8, ns: u64, count: u32 } = undefined,
    n: usize = 0,
    fn add(t: *Times, name: []const u8, ns: u64) void {
        const at = for (t.list[0..t.n], 0..) |*x, i| {
            if (x.name.ptr == name.ptr) break i;
        } else blk: {
            t.list[t.n] = .{ .name = name, .ns = 0, .count = 0 };
            t.n += 1;
            break :blk t.n - 1;
        };
        t.list[at].ns += ns;
        t.list[at].count += 1;
    }
};
extern "kernel32" fn QueryPerformanceCounter(*i64) callconv(.winapi) i32;
extern "kernel32" fn QueryPerformanceFrequency(*i64) callconv(.winapi) i32;
/// Nanoseconds of a clock that never goes back.
pub fn now() u64 {
    if (comptime @import("builtin").os.tag == .macos) {
        var s: std.c.timespec = undefined;
        _ = std.c.clock_gettime(.UPTIME_RAW, &s);
        return @as(u64, @intCast(s.sec)) * std.time.ns_per_s + @as(u64, @intCast(s.nsec));
    }
    var count: i64 = 0;
    var second: i64 = 1;
    _ = QueryPerformanceCounter(&count);
    _ = QueryPerformanceFrequency(&second);
    return @intCast(@divTrunc(@as(i128, count) * std.time.ns_per_s, second));
}

/// NVIDIA's management library, which comes with the driver (nvml.h).
pub const Gauge = struct {
    const Table = struct {
        nvmlInit_v2: *const fn () callconv(.c) c_int,
        nvmlDeviceGetHandleByPciBusId_v2: *const fn ([*:0]const u8, *?*anyopaque) callconv(.c) c_int,
        nvmlDeviceGetUtilizationRates: *const fn (?*anyopaque, *[2]u32) callconv(.c) c_int,
        nvmlDeviceGetMemoryInfo: *const fn (?*anyopaque, *[3]u64) callconv(.c) c_int,
        nvmlDeviceGetTemperature: *const fn (?*anyopaque, c_int, *u32) callconv(.c) c_int,
        nvmlDeviceGetPowerUsage: *const fn (?*anyopaque, *u32) callconv(.c) c_int,
        nvmlDeviceGetClockInfo: *const fn (?*anyopaque, c_int, *u32) callconv(.c) c_int,
    };
    table: Table,
    device: ?*anyopaque = null,

    pub fn open(c: *const Card) ?Gauge {
        var g: Gauge = .{ .table = undefined };
        if (!resolve(LoadLibraryExA("nvml.dll", null, system_folder_only) orelse return null, &g.table)) return null;
        var bus: [64]u8 = undefined;
        if (c.driver.cuDeviceGetPCIBusId(&bus, bus.len, c.device) != 0) return null;
        bus[bus.len - 1] = 0;
        if (g.table.nvmlInit_v2() != 0 or g.table.nvmlDeviceGetHandleByPciBusId_v2(@ptrCast(&bus), &g.device) != 0) return null;
        return g;
    }
    /// What the card does not say is null.
    pub const Now = struct { use: ?u64 = null, memory: ?u64 = null, total: ?u64 = null, celsius: ?u64 = null, watts: ?f64 = null, megahertz: ?u64 = null };
    pub fn read(g: *const Gauge) Now {
        var out: Now = .{};
        var two: [2]u32 = undefined;
        var three: [3]u64 = undefined;
        var x: u32 = 0;
        if (g.table.nvmlDeviceGetUtilizationRates(g.device, &two) == 0) out.use = two[0];
        if (g.table.nvmlDeviceGetMemoryInfo(g.device, &three) == 0) {
            out.total = three[0];
            out.memory = three[2];
        }
        if (g.table.nvmlDeviceGetTemperature(g.device, 0, &x) == 0) out.celsius = x;
        if (g.table.nvmlDeviceGetPowerUsage(g.device, &x) == 0) out.watts = @as(f64, @floatFromInt(x)) / 1000;
        // Of the threads (NVML_CLOCK_SM).
        if (g.table.nvmlDeviceGetClockInfo(g.device, 1, &x) == 0) out.megahertz = x;
        return out;
    }
};
