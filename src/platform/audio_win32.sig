//! Sound out and in on Windows: WASAPI in shared mode, 16 bit samples at the
//! rate the caller has (Windows converts to the device's). One thread owns a
//! stream; nothing here waits. Elsewhere every call says Unsupported.
//!
//!     var out: Output = .{};
//!     try out.open(24000, 1, "");
//!     while (more) { const n = try out.room(); try out.write(samples[0..n]); ... }
//!     out.close();
//!
//! The microphone is open from `Input.open` to `Input.close` and at no other
//! time: whoever opens it shows that to the user.
//!
//! Layer 1. No allocator.
const std = @import("std");
const builtin = @import("builtin");
const windows = builtin.os.tag == .windows;

pub const Error = error{
    Unsupported,
    /// There is no speaker or microphone.
    NoDevice,
    /// Windows' privacy settings, or another program holds it alone.
    Blocked,
    /// It was unplugged or its settings changed: open it again.
    DeviceGone,
    Failed,
};
pub fn say(e: Error, input: bool) []const u8 {
    return switch (e) {
        error.Unsupported => "Sound works on Windows only.",
        error.NoDevice => if (input) "No microphone was found." else "No speakers or headphones were found.",
        error.Blocked => if (input) "Windows does not let this app use the microphone. Allow it under Privacy, Microphone." else "Another program is using the speakers alone.",
        error.DeviceGone => if (input) "The microphone was disconnected." else "The speakers were disconnected.",
        error.Failed => if (input) "The microphone could not be opened." else "The sound could not be played.",
    };
}

const Hr = i32;
fn check(hr: Hr) Error!void {
    if (hr >= 0) return;
    return switch (@as(u32, @bitCast(hr))) {
        0x80070490 => error.NoDevice, // element not found
        0x80070005, 0x8889000A => error.Blocked, // access denied, device in use
        0x88890004, 0x88890010, 0x88890026 => error.DeviceGone, // invalidated, service gone, resources
        else => error.Failed,
    };
}

const Guid = extern struct {
    a: u32,
    b: u16,
    c: u16,
    d: [8]u8,
    fn of(comptime s: *const [36]u8) Guid {
        @setEvalBranchQuota(4000);
        const p = struct {
            fn hex(comptime T: type, comptime x: []const u8) T {
                return std.fmt.parseInt(T, x, 16) catch unreachable;
            }
        };
        var g: Guid = .{ .a = p.hex(u32, s[0..8]), .b = p.hex(u16, s[9..13]), .c = p.hex(u16, s[14..18]), .d = undefined };
        g.d[0] = p.hex(u8, s[19..21]);
        g.d[1] = p.hex(u8, s[21..23]);
        for (0..6) |i| g.d[2 + i] = p.hex(u8, s[24 + i * 2 ..][0..2]);
        return g;
    }
};
const clsid_enumerator = Guid.of("BCDE0395-E52F-467C-8E3D-C4579291692E");
const iid_enumerator = Guid.of("A95664D2-9614-4F35-A746-DE8DB63617E6");
const iid_client = Guid.of("1CB9AD4C-DBFA-4C32-B178-C2F568A703B2");
const iid_render = Guid.of("F294ACFC-3146-4483-A7BF-ADDCA7C260E2");
const iid_capture = Guid.of("C8ADBD64-E71E-48A0-A4DE-185C395CD317");
const PropertyKey = extern struct { set: Guid, id: u32 };
const friendly_name: PropertyKey = .{ .set = Guid.of("A45C254E-DF1C-4EFD-8020-67D146A850E0"), .id = 14 };

const Format = extern struct {
    tag: u16 = 1,
    channels: u16 align(1),
    rate: u32 align(1),
    bytes_a_second: u32 align(1),
    frame: u16 align(1),
    bits: u16 align(1) = 16,
    extra: u16 align(1) = 0,
};
const Variant = extern struct { kind: u16, pad: [3]u16 = undefined, value: ?*anyopaque = null, more: usize = 0 };

/// A COM object: a pointer to a table of functions. `at` is the position of
/// the function in the table, `Args` its arguments after the object.
const Com = extern struct {
    table: [*]const *const anyopaque,

    fn call(c: *Com, comptime at: usize, args: anytype) Hr {
        const f = c.table[at];
        return switch (args.len) {
            0 => @as(*const fn (*Com) callconv(.winapi) Hr, @ptrCast(@alignCast(f)))(c),
            1 => @as(*const fn (*Com, @TypeOf(args[0])) callconv(.winapi) Hr, @ptrCast(@alignCast(f)))(c, args[0]),
            2 => @as(*const fn (*Com, @TypeOf(args[0]), @TypeOf(args[1])) callconv(.winapi) Hr, @ptrCast(@alignCast(f)))(c, args[0], args[1]),
            3 => @as(*const fn (*Com, @TypeOf(args[0]), @TypeOf(args[1]), @TypeOf(args[2])) callconv(.winapi) Hr, @ptrCast(@alignCast(f)))(c, args[0], args[1], args[2]),
            4 => @as(*const fn (*Com, @TypeOf(args[0]), @TypeOf(args[1]), @TypeOf(args[2]), @TypeOf(args[3])) callconv(.winapi) Hr, @ptrCast(@alignCast(f)))(c, args[0], args[1], args[2], args[3]),
            5 => @as(*const fn (*Com, @TypeOf(args[0]), @TypeOf(args[1]), @TypeOf(args[2]), @TypeOf(args[3]), @TypeOf(args[4])) callconv(.winapi) Hr, @ptrCast(@alignCast(f)))(c, args[0], args[1], args[2], args[3], args[4]),
            6 => @as(*const fn (*Com, @TypeOf(args[0]), @TypeOf(args[1]), @TypeOf(args[2]), @TypeOf(args[3]), @TypeOf(args[4]), @TypeOf(args[5])) callconv(.winapi) Hr, @ptrCast(@alignCast(f)))(c, args[0], args[1], args[2], args[3], args[4], args[5]),
            else => @compileError("arguments"),
        };
    }
    fn release(c: *Com) void {
        _ = c.call(2, .{});
    }
};
fn drop(slot: *?*Com) void {
    if (slot.*) |c| c.release();
    slot.* = null;
}
const Win = struct {
    extern "ole32" fn CoInitializeEx(?*anyopaque, u32) callconv(.winapi) Hr;
    extern "ole32" fn CoUninitialize() callconv(.winapi) void;
    extern "ole32" fn CoCreateInstance(*const Guid, ?*anyopaque, u32, *const Guid, *?*Com) callconv(.winapi) Hr;
    extern "ole32" fn CoTaskMemFree(?*anyopaque) callconv(.winapi) void;
    extern "ole32" fn PropVariantClear(*Variant) callconv(.winapi) Hr;
};

const Way = enum(u32) { out = 0, in = 1 };

/// Both kinds of stream: a device, its client and the service on top.
const Stream = struct {
    com: bool = false,
    client: ?*Com = null,
    service: ?*Com = null,
    size: u32 = 0,
    channels: u16 = 1,

    fn open(s: *Stream, way: Way, rate: u32, channels: u16, name: []const u8, buffer_ms: u32) Error!void {
        if (!windows) return error.Unsupported;
        s.close();
        errdefer s.close();
        // Any apartment will do; one that is already there stays.
        s.com = Win.CoInitializeEx(null, 0) >= 0;
        var list: ?*Com = null;
        try check(Win.CoCreateInstance(&clsid_enumerator, null, 0x17, &iid_enumerator, &list));
        defer drop(&list);
        var device: ?*Com = null;
        defer drop(&device);
        if (name.len != 0) device = find(list.?, way, name);
        // IMMDeviceEnumerator::GetDefaultAudioEndpoint, for multimedia
        if (device == null) try check(list.?.call(4, .{ @as(u32, @backingInt(way)), @as(u32, 1), @as(*?*Com, &device) }));
        // IMMDevice::Activate
        try check((device orelse return error.NoDevice).call(3, .{ @as(*const Guid, &iid_client), @as(u32, 0x17), @as(?*anyopaque, null), @as(*?*Com, &s.client) }));
        const frame = channels * 2;
        const format: Format = .{ .channels = channels, .rate = rate, .bytes_a_second = rate * frame, .frame = frame };
        // IAudioClient::Initialize: shared, Windows converts rate and channels
        const flags: u32 = 0x80000000 | 0x08000000;
        const length: i64 = @as(i64, buffer_ms) * 10_000;
        try check(s.client.?.call(3, .{ @as(u32, 0), flags, length, @as(i64, 0), @as(*const Format, &format), @as(?*const Guid, null) }));
        try check(s.client.?.call(4, .{@as(*u32, &s.size)})); // GetBufferSize
        try check(s.client.?.call(14, .{ @as(*const Guid, if (way == .out) &iid_render else &iid_capture), @as(*?*Com, &s.service) }));
        s.channels = channels;
    }
    fn close(s: *Stream) void {
        if (!windows) return;
        if (s.client) |c| _ = c.call(11, .{}); // Stop
        drop(&s.service);
        drop(&s.client);
        if (s.com) Win.CoUninitialize();
        s.com = false;
    }
    fn start(s: *Stream) Error!void {
        return check((s.client orelse return error.Failed).call(10, .{}));
    }
    fn padding(s: *Stream) Error!u32 {
        var n: u32 = 0;
        try check((s.client orelse return error.Failed).call(6, .{@as(*u32, &n)}));
        return n;
    }
};

fn find(list: *Com, way: Way, name: []const u8) ?*Com {
    var all: ?*Com = null;
    if (list.call(3, .{ @as(u32, @backingInt(way)), @as(u32, 1), @as(*?*Com, &all) }) < 0) return null;
    defer drop(&all);
    var n: u32 = 0;
    if ((all orelse return null).call(3, .{@as(*u32, &n)}) < 0) return null;
    for (0..n) |i| {
        var d: ?*Com = null;
        if (all.?.call(4, .{ @as(u32, @intCast(i)), @as(*?*Com, &d) }) < 0) continue;
        var buf: [Device.name_max]u8 = undefined;
        if (std.mem.eql(u8, nameOf(d.?, &buf), name)) return d;
        drop(&d);
    }
    return null;
}
fn nameOf(device: *Com, out: *[Device.name_max]u8) []const u8 {
    var store: ?*Com = null;
    if (device.call(4, .{ @as(u32, 0), @as(*?*Com, &store) }) < 0) return "";
    defer drop(&store);
    var v: Variant = .{ .kind = 0 };
    if (store.?.call(5, .{ @as(*const PropertyKey, &friendly_name), @as(*Variant, &v) }) < 0) return "";
    defer _ = Win.PropVariantClear(&v);
    if (v.kind != 31) return "";
    const text = std.mem.span(@as([*:0]const u16, @ptrCast(@alignCast(v.value orelse return ""))));
    // Three bytes at most for a unit: a name that may not fit is shortened.
    var n = @min(text.len, out.len / 3);
    if (n < text.len and n > 0 and text[n - 1] & 0xfc00 == 0xd800) n -= 1;
    return out[0 .. std.unicode.utf16LeToUtf8(out, text[0..n]) catch return ""];
}

pub const Device = struct {
    pub const name_max = 384;
    name: [name_max]u8 = undefined,
    len: u16 = 0,
    pub fn text(d: *const Device) []const u8 {
        return d.name[0..d.len];
    }
};
/// Names of the speakers or microphones that are plugged in. Opens none.
pub fn devices(input: bool, out: []Device) Error![]Device {
    if (!windows) return error.Unsupported;
    const com = Win.CoInitializeEx(null, 0) >= 0;
    defer if (com) Win.CoUninitialize();
    var list: ?*Com = null;
    try check(Win.CoCreateInstance(&clsid_enumerator, null, 0x17, &iid_enumerator, &list));
    defer drop(&list);
    var all: ?*Com = null;
    try check(list.?.call(3, .{ @as(u32, @intFromBool(input)), @as(u32, 1), @as(*?*Com, &all) }));
    defer drop(&all);
    var n: u32 = 0;
    try check(all.?.call(3, .{@as(*u32, &n)}));
    var k: usize = 0;
    for (0..n) |i| {
        if (k == out.len) break;
        var d: ?*Com = null;
        if (all.?.call(4, .{ @as(u32, @intCast(i)), @as(*?*Com, &d) }) < 0) continue;
        defer drop(&d);
        out[k].len = @intCast(nameOf(d.?, &out[k].name).len);
        if (out[k].len != 0) k += 1;
    }
    return out[0..k];
}

pub const Output = struct {
    s: Stream = .{},
    started: bool = false,

    /// `device`: a name from `devices`; empty, or gone: the usual one.
    pub fn open(o: *Output, rate: u32, channels: u16, device: []const u8) Error!void {
        o.started = false;
        return o.s.open(.out, rate, channels, device, 200);
    }
    /// Frames that can be written now.
    pub fn room(o: *Output) Error!u32 {
        return o.s.size - @min(o.s.size, try o.s.padding());
    }
    /// Frames written and not heard yet.
    pub fn waiting(o: *Output) Error!u32 {
        return o.s.padding();
    }
    /// Interleaved samples, at most `room` frames.
    pub fn write(o: *Output, samples: []const i16) Error!void {
        const service = o.s.service orelse return error.Failed;
        const frames: u32 = @intCast(samples.len / o.s.channels);
        if (frames == 0) return;
        var data: ?[*]i16 = null;
        try check(service.call(3, .{ frames, @as(*?[*]i16, &data) }));
        @memcpy(data.?[0 .. frames * o.s.channels], samples[0 .. frames * o.s.channels]);
        try check(service.call(4, .{ frames, @as(u32, 0) }));
        if (!o.started) {
            try o.s.start();
            o.started = true;
        }
    }
    /// Silence at once: what was written and not heard is dropped.
    pub fn stop(o: *Output) void {
        const c = o.s.client orelse return;
        _ = c.call(11, .{});
        _ = c.call(12, .{}); // Reset
        o.started = false;
    }
    pub fn close(o: *Output) void {
        o.s.close();
    }
};

pub const Input = struct {
    s: Stream = .{},
    /// Of a packet, the part not taken yet.
    held: ?[*]const i16 = null,
    held_frames: u32 = 0,
    taken: u32 = 0,
    silent: bool = false,

    /// Opens the microphone and starts to record.
    pub fn open(i: *Input, rate: u32, channels: u16, device: []const u8) Error!void {
        i.* = .{ .s = i.s };
        try i.s.open(.in, rate, channels, device, 500);
        errdefer i.s.close();
        try i.s.start();
    }
    /// What was recorded since; 0 when nothing is new.
    pub fn read(i: *Input, out: []i16) Error!usize {
        const service = i.s.service orelse return error.Failed;
        const ch: u32 = i.s.channels;
        var n: usize = 0;
        while (n + ch <= out.len) {
            if (i.held_frames == 0) {
                var flags: u32 = 0;
                var data: ?[*]const i16 = null;
                const hr = service.call(3, .{ @as(*?[*]const i16, &data), @as(*u32, &i.held_frames), @as(*u32, &flags), @as(?*u64, null), @as(?*u64, null) });
                try check(hr);
                if (hr != 0 or i.held_frames == 0) {
                    i.held_frames = 0;
                    break;
                }
                i.held = data;
                i.taken = 0;
                i.silent = flags & 2 != 0 or data == null;
            }
            const k: u32 = @intCast(@min((out.len - n) / ch, i.held_frames - i.taken));
            const to = out[n..][0 .. k * ch];
            if (i.silent) @memset(to, 0) else @memcpy(to, i.held.?[i.taken * ch ..][0 .. k * ch]);
            n += k * ch;
            i.taken += k;
            if (i.taken == i.held_frames) {
                try check(service.call(4, .{i.held_frames}));
                i.held_frames = 0;
            }
        }
        return n;
    }
    pub fn close(i: *Input) void {
        i.s.close();
        i.held_frames = 0;
    }
};

/// The loudest of some samples, 0 to 1, for a meter.
pub fn peak(samples: []const i16) f32 {
    var top: u16 = 0;
    for (samples) |x| top = @max(top, @abs(x));
    return @as(f32, @floatFromInt(top)) / 32768;
}

// ── Tests: no sound is played and no microphone is opened. ──────────────────
const t = std.testing;

test "audio: layouts and numbers are those of Windows" {
    try t.expectEqual(18, @sizeOf(Format));
    try t.expectEqual(24, @sizeOf(Variant));
    try t.expectEqual(20, @sizeOf(PropertyKey));
    try t.expectEqualSlices(u8, &.{ 0x4C, 0xAD, 0xB9, 0x1C, 0xFA, 0xDB, 0x32, 0x4C, 0xB1, 0x78, 0xC2, 0xF5, 0x68, 0xA7, 0x03, 0xB2 }, std.mem.asBytes(&iid_client));
    try t.expectError(error.NoDevice, check(@bitCast(@as(u32, 0x80070490))));
    try t.expectError(error.Blocked, check(@bitCast(@as(u32, 0x80070005))));
    try t.expectError(error.DeviceGone, check(@bitCast(@as(u32, 0x88890004))));
    try check(0);
    try check(1);
}
test "audio: streams that are not open refuse and close quietly" {
    var o: Output = .{};
    try t.expectError(error.Failed, o.write(&.{ 1, 2 }));
    o.stop();
    o.close();
    var i: Input = .{};
    var buf: [4]i16 = undefined;
    try t.expectError(error.Failed, i.read(&buf));
    i.close();
}
test "audio: peak" {
    try t.expectEqual(0, peak(&.{}));
    try t.expectEqual(1, peak(&.{ 5, -32768 }));
    try t.expectEqual(0.5, peak(&.{ 16384, -3 }));
}
test "audio: packets are handed out whole, in any portions" {
    // A made-up capture service with three packets, one of them silent.
    const Fake = struct {
        com: Com,
        at: usize = 0,
        given_back: u32 = 0,
        const sound = [_]i16{ 1, 2, 3, 4, 5, 6, 7, 8 };
        const packets = [_]struct { u32, u32 }{ .{ 3, 0 }, .{ 2, 2 }, .{ 4, 0 } };
        fn get(c: *Com, data: *?[*]const i16, frames: *u32, flags: *u32, _: ?*u64, _: ?*u64) callconv(.winapi) Hr {
            const f: *@This() = @fieldParentPtr("com", c);
            frames.* = 0;
            if (f.at == packets.len) return 0x08890001; // empty, a success
            data.* = &sound;
            frames.*, flags.* = packets[f.at];
            return 0;
        }
        fn back(c: *Com, frames: u32) callconv(.winapi) Hr {
            const f: *@This() = @fieldParentPtr("com", c);
            f.given_back += frames;
            f.at += 1;
            return 0;
        }
        const table = [_]*const anyopaque{ @ptrCast(&get), @ptrCast(&get), @ptrCast(&get), @ptrCast(&get), @ptrCast(&back) };
    };
    var f: Fake = .{ .com = .{ .table = &Fake.table } };
    var i: Input = .{ .s = .{ .service = &f.com } };
    var all: [16]i16 = undefined;
    var n: usize = 0;
    while (true) {
        const k = try i.read(all[n..][0..2]);
        if (k == 0) break;
        n += k;
    }
    try t.expectEqualSlices(i16, &.{ 1, 2, 3, 0, 0, 1, 2, 3, 4 }, all[0..n]);
    try t.expectEqual(9, f.given_back);
}
