//! The process that shows one web page. The app (src/web/client.sig) starts
//! it with few rights and tells it over standard input what to show; it
//! draws into memory they share. It opens nothing by itself.
const std = @import("std");
const web = @import("web");
const wire = @import("web_wire");
const Handle = wire.Handle;
const mac = @import("builtin").os.tag == .macos;
const on_mac = if (mac) @import("web_engine_mac.sig") else void;

comptime {
    // Both sides count their names the same way.
    for (.{ .{ web.Level, wire.Level }, .{ web.Go, wire.Go }, .{ web.What, wire.What }, .{ web.Dialog, wire.Dialog }, .{ web.Cursor, wire.Cursor }, .{ web.Font.Role, wire.Role }, .{ web.things.Role, wire.Kind }, .{ web.things.How, wire.How }, .{ web.things.Why, wire.Why }, .{ web.MediaWhy, wire.MediaWhy } }) |x| {
        const a = @typeInfo(x[0]).@"enum".field_names;
        const b = @typeInfo(x[1]).@"enum".field_names;
        if (a.len != b.len) @compileError("wire.sig and page.sig differ");
        for (a, b) |p, q| if (!std.mem.eql(u8, p, q)) @compileError("wire.sig and page.sig differ: " ++ p);
    }
}
comptime {
    const a = @typeInfo(web.things.Is).@"struct".field_names;
    for (a, @typeInfo(wire.Is).@"struct".field_names) |p, q| if (!std.mem.eql(u8, p, q)) @compileError("wire.sig and things.sig differ: " ++ p);
}
fn same(comptime T: type, x: anytype) T {
    return @enumFromInt(@intFromEnum(x));
}

extern "kernel32" fn GetStdHandle(u32) callconv(.winapi) ?Handle;
extern "kernel32" fn SetErrorMode(u32) callconv(.winapi) u32;
extern "kernel32" fn ExitProcess(u32) callconv(.winapi) noreturn;
extern "kernel32" fn QueryPerformanceCounter(*i64) callconv(.winapi) c_int;
extern "kernel32" fn QueryPerformanceFrequency(*i64) callconv(.winapi) c_int;
extern "kernel32" fn GetSystemTimePreciseAsFileTime(*u64) callconv(.winapi) void;
extern "kernel32" fn FileTimeToSystemTime(*const u64, *[8]u16) callconv(.winapi) c_int;
extern "kernel32" fn SystemTimeToTzSpecificLocalTime(?*anyopaque, *const [8]u16, *[8]u16) callconv(.winapi) c_int;
extern "kernel32" fn SystemTimeToFileTime(*const [8]u16, *u64) callconv(.winapi) c_int;
extern "bcryptprimitives" fn ProcessPrng([*]u8, usize) callconv(.winapi) c_int;

fn quit(code: u32) noreturn {
    if (mac) on_mac.quit(code) else ExitProcess(code);
}

var in: Handle = undefined;
var out: Handle = undefined;
var queue: wire.Queue = .{};
var page: web.Page = undefined;
var pixels: [*]u8 = undefined;
var half: usize = 0;
var frequency: f64 = 1;
/// The app wants the script that runs to end.
var stop = std.atomic.Value(bool).init(false);
/// Which halves the app looks at.
var busy = [2]bool{ false, false };
var back: u8 = 0;
var seen = true;
/// A dialog waits for its answer, which overtakes everything else.
var answer_lock: ?*anyopaque = null;
var answered: ?Handle = null;
var answer_yes = false;
var answer_text: [16 << 10]u8 = undefined;
var answer_len: usize = 0;
var picked: [64][3][]const u8 = undefined;
var n_picked: usize = 0;
var loaded_told = true;
var told_caret: [3]f32 = @splat(-1);

/// Two threads speak to the app.
var tell_lock: ?*anyopaque = null;
extern "kernel32" fn TryAcquireSRWLockExclusive(*?*anyopaque) callconv(.winapi) u8;
fn tell(m: wire.Up) void {
    wire.AcquireSRWLockExclusive(&tell_lock);
    defer wire.ReleaseSRWLockExclusive(&tell_lock);
    put(m);
}
fn put(m: wire.Up) void {
    const n = wire.length(m);
    var b: [8192]u8 = undefined;
    if (n <= b.len) {
        wire.encode(m, b[0..n]);
        if (!wire.writeAll(out, b[0..n])) quit(0);
        return;
    }
    if (n > wire.max_message) return;
    const p = wire.VirtualAlloc(null, n, 0x3000, 4) orelse return;
    defer _ = wire.VirtualFree(p, 0, 0x8000);
    wire.encode(m, p[0..n]);
    if (!wire.writeAll(out, p[0..n])) quit(0);
}
fn now() f64 {
    if (mac) return on_mac.now();
    var t: i64 = 0;
    _ = QueryPerformanceCounter(&t);
    return @as(f64, @floatFromInt(t)) * 1000 / frequency;
}

const Out = struct {
    fn console(_: ?*anyopaque, l: web.Level, w: []const u8) void {
        tell(.{ .console = .{ .level = same(wire.Level, l), .words = w[0..@min(w.len, 1 << 20)] } });
    }
    fn title(_: ?*anyopaque, w: []const u8) void {
        tell(.{ .title = .{ .words = w } });
    }
    fn go(_: ?*anyopaque, to: []const u8, how: web.Go, body: []const u8) void {
        tell(.{ .go = .{ .to = to, .how = same(wire.Go, how), .body = body } });
    }
    fn fetch(_: ?*anyopaque, r: web.Request) void {
        tell(.{ .fetch = .{ .id = r.id, .what = same(wire.What, r.what), .method = r.method, .url = r.url, .headers = r.headers, .body = r.body } });
    }
    fn cancel(_: ?*anyopaque, id: u32) void {
        tell(.{ .cancel = .{ .id = id } });
    }
    fn cursor(_: ?*anyopaque, c: web.Cursor) void {
        tell(.{ .cursor = .{ .shape = same(wire.Cursor, c) } });
    }
    fn dialog(_: ?*anyopaque, how: web.Dialog, w: []const u8, value: []const u8, to: []u8) ?[]const u8 {
        _ = ResetEvent(answered.?);
        tell(.{ .dialog = .{ .how = same(wire.Dialog, how), .words = w[0..@min(w.len, 1 << 16)], .value = value } });
        while (wire.WaitForSingleObject(answered.?, 1000) != 0) if (queue.ended) quit(0);
        wire.AcquireSRWLockExclusive(&answer_lock);
        defer wire.ReleaseSRWLockExclusive(&answer_lock);
        if (!answer_yes) return null;
        const n = @min(to.len, answer_len);
        @memcpy(to[0..n], answer_text[0..n]);
        return to[0..n];
    }
    fn copy(_: ?*anyopaque, id: u32, w: []const u8) void {
        tell(.{ .copy = .{ .words = w, .id = id } });
    }
    fn keep(_: ?*anyopaque, site: []const u8, session: bool, stored: []const u8) void {
        tell(.{ .keep = .{ .site = site, .session = session, .stored = stored } });
    }
    fn cookie(_: ?*anyopaque, site: []const u8, w: []const u8) void {
        tell(.{ .cookie = .{ .site = site, .words = w } });
    }
    fn print(_: ?*anyopaque) void {
        tell(.{ .print = .{} });
    }
    fn download(_: ?*anyopaque, name: []const u8, mime: []const u8, bytes: []const u8) void {
        tell(.{ .download = .{ .name = name, .mime = mime, .bytes = bytes } });
    }
    fn pick(_: ?*anyopaque, many: bool, accept: []const u8) void {
        tell(.{ .pick = .{ .many = many, .accept = accept } });
    }
    fn media(_: ?*anyopaque, c: web.MediaCall) void {
        switch (c) {
            .open => {
                sent.store(0, .release);
                told_on = 2;
                sounds.store(true, .release);
                tell(.{ .sound_open = .{} });
            },
            .close => {
                sounds.store(false, .release);
                tell(.{ .sound_end = .{} });
            },
            // (the app is already at the next page)
            .ask => |x| if (coming.load(.acquire) == come) tell(.{ .media_ask = .{ .id = x.id, .mic = x.mic, .camera = x.camera, .w = x.w, .h = x.h, .fps = x.fps, .mic_id = x.mic_id, .camera_id = x.camera_id } }),
            .drop => |id| tell(.{ .media_drop = .{ .id = id } }),
            .stop => |id| {
                Mic.end(id);
                Camera.end(id);
                tell(.{ .media_stop = .{ .stream = id } });
            },
            .list => |id| if (coming.load(.acquire) == come) tell(.{ .media_list = .{ .id = id } }),
        }
    }
    fn socket(_: ?*anyopaque, c: web.SocketCall) void {
        switch (c) {
            .open => |x| tell(.{ .socket_open = .{ .id = x.id, .url = x.url, .protocols = x.protocols } }),
            .send => |x| tell(.{ .socket_send = .{ .id = x.id, .text = x.text, .bytes = x.bytes } }),
            .close => |x| tell(.{ .socket_close = .{ .id = x.id, .code = x.code, .reason = x.reason } }),
        }
    }
    /// For pages inside of the page.
    fn frame(_: ?*anyopaque, c: web.FrameCall) void {
        switch (c) {
            .fetch => |x| tell(.{ .frame_fetch = .{ .id = x.r.id, .what = same(wire.What, x.r.what), .from = x.from, .method = x.r.method, .url = x.r.url, .headers = x.r.headers, .body = x.r.body } }),
            .socket => |x| tell(.{ .frame_socket = .{ .id = x.id, .from = x.from, .url = x.url, .protocols = x.protocols } }),
        }
    }
    /// Threads for workers.
    fn worker(_: ?*anyopaque, w: *web.Worker, c: web.WorkerCall) bool {
        switch (c) {
            .begin => {
                w.bell = wire.CreateEventW(null, 0, 0, null) orelse return false;
                w.thread = wire.CreateThread(null, 16 << 20, work, w, 0x10000, null) orelse {
                    _ = wire.CloseHandle(w.bell.?);
                    return false;
                };
            },
            .wake => _ = SetEvent(w.bell.?),
            .rest => |ms| _ = wire.WaitForSingleObject(w.bell.?, @intFromFloat(@min(60000, @ceil(ms)))),
            .end => {
                _ = SetEvent(w.bell.?);
                if (wire.WaitForSingleObject(w.thread.?, 5000) != 0) return false;
                for ([_]Handle{ w.thread.?, w.bell.? }) |h| _ = wire.CloseHandle(h);
            },
        }
        return true;
    }
    fn work(ctx: ?*anyopaque) callconv(wire.call) u32 {
        const w: *web.Worker = @ptrCast(@alignCast(ctx.?));
        w.run();
        return 0;
    }
    fn news(_: ?*anyopaque) void {
        _ = SetEvent(queue.there.?);
    }
    fn wall(_: ?*anyopaque) f64 {
        if (mac) return on_mac.wall();
        var t: u64 = 0;
        GetSystemTimePreciseAsFileTime(&t);
        return @as(f64, @floatFromInt(t / 10000)) - 11644473600000;
    }
    fn mono(_: ?*anyopaque) f64 {
        return now();
    }
    fn random(_: ?*anyopaque) u64 {
        if (mac) return on_mac.random();
        var b: [8]u8 = undefined;
        if (ProcessPrng(&b, 8) == 0) quit(4);
        return @bitCast(b);
    }
    /// Minutes that the clock on the wall is ahead at a moment.
    fn offset(_: ?*anyopaque, ms: f64) i32 {
        if (mac) return on_mac.offset(ms);
        const at: u64 = @intFromFloat(std.math.clamp(ms + 11644473600000, 0, 9e14) * 10000);
        var u: [8]u16 = undefined;
        var l: [8]u16 = undefined;
        var t: u64 = 0;
        if (FileTimeToSystemTime(&at, &u) == 0 or SystemTimeToTzSpecificLocalTime(null, &u, &l) == 0 or SystemTimeToFileTime(&l, &t) == 0) return 0;
        return @intCast(@divTrunc(@as(i64, @intCast(t)) - @as(i64, @intCast(at / 10000 * 10000)), 600_000_000));
    }
    fn stopping(_: ?*anyopaque) bool {
        return stop.load(.acquire);
    }
};
const ResetEvent = wire.ResetEvent;

// Sound does not wait for scripts: it is mixed on the thread that reads.

/// The app is to get samples; how many it got since then.
var sounds = std.atomic.Value(bool).init(false);
var sent = std.atomic.Value(u64).init(0);
/// Whether the page was told that it is heard; 2: it was told nothing yet.
var told_on: u8 = 2;
/// Pages that the app sent, and that are shown.
var coming = std.atomic.Value(u32).init(0);
var come: u32 = 0;
fn mixer() ?*web.Mixer {
    return @atomicLoad(?*web.Mixer, &page.sound, .acquire);
}
/// The app wants samples. True: the page has to hear of it.
fn play(x: @FieldType(wire.Down, "sound_need")) bool {
    const m = mixer() orelse return false;
    if (!sounds.load(.acquire)) return false;
    if (x.on) {
        // What the app holds at most: 100 ms. `room` may not know yet of
        // what is on its way.
        const ahead = sent.load(.acquire) -| x.played;
        const n: usize = @intCast(@min(@min(x.room, 4800), 4800 -| ahead));
        m.late.store(x.late +| @as(u32, @intCast((@as(u64, @min(ahead, 48000)) + n) * 1000 / 48)), .monotonic);
        if (n > 0) {
            var b: [2 * 4800]i16 = undefined;
            m.mix(b[0 .. 2 * n]);
            _ = sent.fetchAdd(n, .acq_rel);
            tell(.{ .sound = .{ .samples = std.mem.sliceAsBytes(b[0 .. 2 * n]) } });
        }
        if (m.news.load(.acquire)) _ = SetEvent(queue.there.?);
    }
    const on = @intFromBool(x.on);
    return @atomicRmw(u8, &told_on, .Xchg, on, .acq_rel) != on;
}
/// Microphones that are on. The app hears four times a second how far each
/// was read, or it takes the page for dead.
const Mic = struct {
    id: u32 = 0,
    time: u64 = 0,
    told: f64 = 0,
    var lock: ?*anyopaque = null;
    var all: [8]Mic = @splat(.{});

    fn begin(id: u32) void {
        const m = mixer() orelse return;
        m.lock.take();
        if (m.streamOf(id) == null) _ = m.openStream(id, 1);
        m.lock.give();
        wire.AcquireSRWLockExclusive(&lock);
        defer wire.ReleaseSRWLockExclusive(&lock);
        for (&all) |*x| if (x.id == 0) {
            x.* = .{ .id = id };
            return;
        };
    }
    /// 0: all of them.
    fn end(id: u32) void {
        wire.AcquireSRWLockExclusive(&lock);
        defer wire.ReleaseSRWLockExclusive(&lock);
        for (&all) |*x| if (id == 0 or x.id == id) {
            x.* = .{};
        };
    }
    fn hear(id: u32, time: u64, samples: []const u8) void {
        if (mixer()) |m| m.feed(id, samples);
        {
            wire.AcquireSRWLockExclusive(&lock);
            defer wire.ReleaseSRWLockExclusive(&lock);
            for (&all) |*x| if (id != 0 and x.id == id) {
                x.time = time + samples.len / 2 * 1_000_000 / 48000;
            };
        }
        _ = report();
    }
    /// True: there are some.
    fn report() bool {
        var due: [8]Mic = undefined;
        var n: usize = 0;
        var any = false;
        const t = now();
        {
            wire.AcquireSRWLockExclusive(&lock);
            defer wire.ReleaseSRWLockExclusive(&lock);
            for (&all) |*x| if (x.id != 0) {
                any = true;
                if (t - x.told < 240) continue;
                x.told = t;
                due[n] = x.*;
                n += 1;
            };
        }
        for (due[0..n]) |x| tell(.{ .media_got = .{ .stream = x.id, .time = x.time } });
        return any;
    }
};
/// Cameras that are on: their pictures lie in memory of the app.
const Camera = struct {
    id: u32 = 0,
    size: usize = 0,
    slots: usize = 0,
    px: [*]u8 = undefined,
    memory: Handle = undefined,
    /// Of all slots.
    whole: usize = 0,
    var all: [4]Camera = @splat(.{});

    fn begin(x: @FieldType(wire.Down, "media_given")) bool {
        if (x.memory == 0) return false;
        const h: Handle = if (mac) (wire.mac.taken(on_mac.gifts, x.memory) orelse return false) else @ptrFromInt(@as(usize, @intCast(x.memory)));
        const size = @as(usize, x.w) * x.h * 4;
        for (&all) |*c| if (c.id == 0 and size > 0 and x.size >= size) {
            const px = wire.view(h, @intCast(x.size), false) orelse break;
            c.* = .{ .id = x.camera, .size = size, .slots = @intCast(x.size / size), .px = px, .memory = h, .whole = @intCast(x.size) };
            return true;
        };
        _ = wire.CloseHandle(h);
        return false;
    }
    fn end(id: u32) void {
        for (&all) |*c| if (c.id != 0 and (id == 0 or c.id == id)) {
            wire.unview(c.px, c.whole);
            _ = wire.CloseHandle(c.memory);
            c.* = .{};
        };
    }
    fn picture(id: u32, slot: u8) void {
        for (&all) |*c| if (id != 0 and c.id == id) {
            if (slot < c.slots) page.mediaPicture(id, (c.px + c.size * slot)[0..c.size]);
            tell(.{ .picture_done = .{ .stream = id, .slot = slot } });
            return;
        };
    }
};

/// Emoji that the app draws, on a Mac (src/web/emoji.sig, which lets one
/// thread ask at a time).
const Emoji = struct {
    var lock: ?*anyopaque = null;
    var bell: ?Handle = null;
    /// The question that waits; 0: none.
    var id: u32 = 0;
    var n: u32 = 0;
    var said: web.emoji.Said = .later;
    var px: web.emoji.Whole = undefined;
    /// The app did not answer: until then it is left alone.
    var quiet: f64 = 0;

    fn ask(words: []const u8, to: *web.emoji.Whole) web.emoji.Said {
        if (now() < quiet) return .later;
        wire.AcquireSRWLockExclusive(&lock);
        n = @max(1, n +% 1);
        id = n;
        said = .later;
        _ = ResetEvent(bell.?);
        wire.ReleaseSRWLockExclusive(&lock);
        tell(.{ .emoji = .{ .id = n, .words = words } });
        _ = wire.WaitForSingleObject(bell.?, 2000);
        wire.AcquireSRWLockExclusive(&lock);
        defer wire.ReleaseSRWLockExclusive(&lock);
        id = 0;
        if (said == .later) quiet = now() + 5000;
        if (said == .drawn) to.* = px;
        return said;
    }
    /// On the thread that reads: the page waits.
    fn came(x: @FieldType(wire.Down, "emoji")) void {
        wire.AcquireSRWLockExclusive(&lock);
        defer wire.ReleaseSRWLockExclusive(&lock);
        if (x.id != id or id == 0) return;
        said = if (x.px.len == px.len) .drawn else .none;
        if (said == .drawn) @memcpy(&px, x.px);
        id = 0;
        _ = SetEvent(bell.?);
    }
};

fn reader(_: ?*anyopaque) callconv(wire.call) u32 {
    var head: [5]u8 = undefined;
    while (wire.readAll(in, &head)) {
        const n = std.mem.readInt(u32, head[0..4], .little);
        if (n == 0 or n > wire.max_message) break;
        const m = wire.VirtualAlloc(null, @as(usize, n) + 4, 0x3000, 4) orelse break;
        defer _ = wire.VirtualFree(m, 0, 0x8000);
        m[0..5].* = head;
        if (!wire.readAll(in, m[5..][0 .. n - 1])) break;
        if (head[4] == @intFromEnum(wire.Down.stop)) {
            stop.store(true, .release);
        } else if (head[4] == @intFromEnum(wire.Down.reply)) {
            const r = (wire.decode(wire.Down, m[4..][0..n]) catch break).reply;
            wire.AcquireSRWLockExclusive(&answer_lock);
            answer_yes = r.yes;
            answer_len = @min(r.words.len, answer_text.len);
            @memcpy(answer_text[0..answer_len], r.words[0..answer_len]);
            wire.ReleaseSRWLockExclusive(&answer_lock);
            _ = SetEvent(answered.?);
            continue;
        } else if (head[4] == @intFromEnum(wire.Down.emoji)) {
            Emoji.came((wire.decode(wire.Down, m[4..][0..n]) catch break).emoji);
            continue;
        } else if (head[4] == @intFromEnum(wire.Down.sound_need)) {
            if (!play((wire.decode(wire.Down, m[4..][0..n]) catch break).sound_need)) continue;
        } else if (head[4] == @intFromEnum(wire.Down.media_sound)) {
            const x = (wire.decode(wire.Down, m[4..][0..n]) catch break).media_sound;
            Mic.hear(x.stream, x.time, x.samples);
            continue;
        } else if (head[4] == @intFromEnum(wire.Down.media_given)) {
            // (its first samples are right behind it)
            const x = (wire.decode(wire.Down, m[4..][0..n]) catch break).media_given;
            if (x.mic != 0) Mic.begin(x.mic);
        } else if (head[4] == @intFromEnum(wire.Down.load)) {
            _ = coming.fetchAdd(1, .acq_rel);
        }
        if (!queue.putBytes(m[0 .. @as(usize, n) + 4])) break;
    }
    // The app is gone.
    queue.end();
    quit(0);
}
const SetEvent = wire.SetEvent;

/// What went wrong in here goes to the console of the page.
pub const panic = std.debug.FullPanic(struct {
    fn f(w: []const u8, at: ?usize) noreturn {
        if (!failed) {
            failed = true;
            var b: [600]u8 = undefined;
            // (perhaps it failed while it spoke)
            if ((if (mac) wire.mac.TryAcquireSRWLockExclusive(&tell_lock) else TryAcquireSRWLockExclusive(&tell_lock)) == 0) quit(5);
            put(.{ .console = .{ .level = .@"error", .words = std.fmt.bufPrint(&b, "The viewer itself failed: {s} (+{x})", .{ w[0..@min(w.len, 400)], (at orelse 0) -% @intFromPtr(&main) }) catch "The viewer itself failed." } });
        }
        quit(5);
    }
}.f);
var failed = false;

fn fail(code: u8) noreturn {
    quit(code);
}
fn mods(m: wire.Mods) web.Mods {
    return @bitCast(m);
}
fn handle(m: wire.Down) void {
    switch (m) {
        .hello, .font, .reply, .emoji => {},
        .load => |x| {
            come += 1;
            Mic.end(0);
            Camera.end(0);
            page.restore(x.kept, x.session);
            page.bringCookies(x.cookies);
            page.load(x.source, x.address) catch |e| switch (e) {
                error.OutOfMemory => fail(3),
                error.Broken => {},
            };
            loaded_told = false;
        },
        .size => |x| page.resize(x.w, x.h, x.dpr),
        .theme => |x| page.theme(x.dark, x.still),
        .seen => |x| {
            seen = x.on;
            if (seen) page.doc.soil(.paint);
        },
        .mouse => |x| switch (x.what) {
            0 => page.mouseMove(x.x, x.y, mods(x.mods)),
            1 => page.mouseDown(x.x, x.y, x.button, x.count, mods(x.mods)),
            2 => page.mouseUp(x.x, x.y, x.button, x.count, mods(x.mods)),
            else => page.mouseOut(),
        },
        .wheel => |x| page.wheel(x.x, x.y, x.dx, x.dy, mods(x.mods)),
        .key => |x| page.key(x.up, x.name, x.code, mods(x.mods), x.again, x.words),
        .text => |x| page.typeText(x.words),
        .paste => |x| page.pasteText(x.words),
        .copy => |x| page.copy(x.cut),
        .focus => |x| page.windowFocus(x.on),
        .answer => |x| page.answer(.{ .id = x.id, .status = x.status, .headers = x.headers, .body = x.body, .why = x.why }),
        .framed => |x| page.answer(.{ .id = x.id, .status = x.status, .headers = x.headers, .body = x.body, .url = x.url }),
        .answer_begin => |x| page.answerPart(x.id, .{ .begin = .{ .status = x.status, .headers = x.headers, .why = x.why } }),
        .answer_part => |x| page.answerPart(x.id, .{ .bytes = x.bytes }),
        .answer_end => |x| page.answerPart(x.id, .{ .end = x.why }),
        .socket_opened => |x| page.socketNews(x.id, .{ .opened = .{ .protocol = x.protocol, .extensions = x.extensions } }),
        .socket_message => |x| page.socketNews(x.id, .{ .message = .{ .text = x.text, .bytes = x.bytes } }),
        .socket_sent => |x| page.socketNews(x.id, .{ .sent = x.bytes }),
        .socket_closed => |x| page.socketNews(x.id, .{ .closed = .{ .code = x.code, .reason = x.reason, .clean = x.clean, .why = x.why } }),
        .file => |x| {
            if (x.name.len > 0 and n_picked < picked.len) {
                // (bytes wait in memory of their own for the last one)
                const n = x.name.len + x.mime.len + x.bytes.len;
                if (wire.VirtualAlloc(null, n + 1, 0x3000, 4)) |b| {
                    @memcpy(b[0..x.name.len], x.name);
                    @memcpy(b[x.name.len..][0..x.mime.len], x.mime);
                    @memcpy(b[x.name.len + x.mime.len ..][0..x.bytes.len], x.bytes);
                    picked[n_picked] = .{ b[0..x.name.len], b[x.name.len..][0..x.mime.len], b[x.name.len + x.mime.len ..][0..x.bytes.len] };
                    n_picked += 1;
                }
            }
            if (!x.last) return;
            page.chosen(picked[0..n_picked]);
            forget();
        },
        .find => |x| {
            const f = web.search.find(&page, x.words, if (x.step < 3) @enumFromInt(x.step) else .next);
            tell(.{ .found = .{ .at = f.at, .count = f.count } });
        },
        .letters => |x| page.letters(x.k),
        .cookies => |x| page.newCookies(x.words),
        .print => |x| printed(.{ .w = x.w, .h = x.h, .margin = x.margin }),
        .copied => |x| page.copied(x.id, x.yes),
        .drag => |x| if (x.what < 3) {
            tell(.{ .drag = .{ .takes = page.drag(@enumFromInt(x.what), x.x, x.y, mods(x.mods), picked[0..n_picked]) } });
            if (x.what > 0) forget();
        },
        .done => |x| if (x.half < 2) {
            busy[x.half] = false;
        },
        .run => |x| page.evaluate(x.source),
        .ping => |x| tell(.{ .pong = .{ .n = x.n } }),
        .stop => stop.store(false, .release),
        .sound_need => |x| page.heard(x.on),
        .media_given => |x| {
            var g = web.Given{ .id = x.id, .why = same(web.MediaWhy, x.why), .mic = x.mic, .camera = x.camera, .w = x.w, .h = x.h, .fps = x.fps, .mic_name = x.mic_name, .camera_name = x.camera_name };
            if (x.camera != 0 and !Camera.begin(x)) {
                // Without its pictures it is of no use.
                tell(.{ .media_stop = .{ .stream = x.camera } });
                if (x.mic != 0) page.stopStream(x.mic);
                g = .{ .id = x.id, .why = .busy };
            }
            page.mediaGiven(g);
        },
        .media_sound => {},
        .media_picture => |x| Camera.picture(x.stream, x.slot),
        .media_ended => |x| {
            page.mediaEnded(x.stream);
            Mic.end(x.stream);
            Camera.end(x.stream);
        },
        .media_devices => |x| {
            var l: [64]web.Device = undefined;
            var k: usize = 0;
            var it = wire.Devices{ .b = x.items };
            while (it.next()) |d| if (k < l.len) {
                l[k] = .{ .camera = d.camera, .id = d.id, .name = d.name };
                k += 1;
            };
            page.mediaDevices(x.id, l[0..k]);
        },
        .things => |x| {
            var l = Items{};
            const most = @min(x.most, 16 << 20);
            const said = web.things.listTo(&page, &l, Items.add, most) catch fail(3);
            tell(.{ .things = .{ .id = x.id, .address = page.url, .title = if (page.title_n <= page.title.len) page.title[0..page.title_n] else "", .x = page.scroll[0], .y = page.scroll[1], .w = page.opt.w, .h = page.opt.h, .tall = if (page.root) |r| r.sh else 0, .words = said.words, .items = l.b[0..l.n], .cut = said.cut } });
            if (l.b.len > 0) _ = wire.VirtualFree(l.b.ptr, 0, 0x8000);
        },
        .act => |x| {
            const d = web.things.act(&page, x.n, same(web.things.How, x.how), x.words, x.agreed) catch fail(3);
            tell(.{ .did = .{ .id = x.id, .why = same(wire.Why, d.why), .by = d.by } });
        },
    }
}
fn printed(paper: web.Paper) void {
    var a = web.js.heap.Arena{ .region = web.js.heap.Region.reserve(1 << 30) catch return tell(.{ .pdf = .{ .bytes = "" } }) };
    defer a.region.release();
    const sane = paper.w >= 100 and paper.h >= 100 and paper.w <= 5000 and paper.h <= 5000 and paper.margin >= 0 and paper.margin * 4 < @min(paper.w, paper.h);
    tell(.{ .pdf = .{ .bytes = page.print(if (sane) paper else .{}, &a) orelse "" } });
}
fn forget() void {
    for (picked[0..n_picked]) |f| _ = wire.VirtualFree(@constCast(f[0].ptr), 0, 0x8000);
    n_picked = 0;
}
const Items = struct {
    b: []u8 = &.{},
    n: usize = 0,
    const most = 64 << 20;
    fn add(l: *Items, t: web.things.Thing) void {
        var x: wire.Thing = undefined;
        inline for (@typeInfo(wire.Thing).@"struct".field_names) |f| @field(x, f) = switch (@TypeOf(@field(x, f))) {
            wire.Kind => same(wire.Kind, t.role),
            wire.Is => @bitCast(t.is),
            else => @field(t, f),
        };
        if (l.b.len == 0) l.b = (wire.VirtualAlloc(null, most, 0x2000, 1) orelse return)[0..most];
        const k = wire.room(x);
        if (l.n + k > most or wire.VirtualAlloc(l.b.ptr, l.n + k, 0x1000, 4) == null) return;
        wire.write(x, l.b[l.n..][0..k]);
        l.n += k;
    }
};
/// All that came. A row of moves of the mouse counts as its last.
fn listen() void {
    var f = wire.Frames{ .b = queue.take() };
    var next = f.next();
    while (next) |b| {
        next = f.next();
        const m = wire.decode(wire.Down, b) catch continue;
        if (m == .mouse and m.mouse.what == 0) if (next) |q| if (wire.decode(wire.Down, q) catch null) |k| if (k == .mouse and k.mouse.what == 0) continue;
        if (m == .size) if (next) |q| if (q[0] == b[0]) continue;
        handle(m);
    }
}

pub fn main() void {
    if (mac) {
        on_mac.begin();
        in = on_mac.in;
        out = on_mac.out;
    } else {
        _ = SetErrorMode(0x8003);
        in = GetStdHandle(@bitCast(@as(i32, -10))) orelse fail(2);
        out = GetStdHandle(@bitCast(@as(i32, -11))) orelse fail(2);
        var t: i64 = 0;
        _ = QueryPerformanceFrequency(&t);
        frequency = @floatFromInt(t);
    }
    queue.init() catch fail(3);
    answered = wire.CreateEventW(null, 1, 0, null) orelse fail(3);

    // The first frame says how to begin; it is read before anything else.
    var head: [4]u8 = undefined;
    var first: [256]u8 = undefined;
    if (!wire.readAll(in, &head)) fail(2);
    const n = std.mem.readInt(u32, &head, .little);
    if (n > first.len or !wire.readAll(in, first[0..n])) fail(2);
    const m = wire.decode(wire.Down, first[0..n]) catch fail(2);
    if (m != .hello or m.hello.version != wire.version) fail(2);
    const h = m.hello;
    half = @intCast(h.half);
    if (mac) {
        if (half * 2 != on_mac.shared) fail(2);
        pixels = on_mac.pixels;
        Emoji.bell = wire.CreateEventW(null, 1, 0, null) orelse fail(3);
        web.emoji.ask = Emoji.ask;
    } else pixels = wire.view(@ptrFromInt(@as(usize, @intCast(h.pixels))), 2 * half, true) orelse fail(2);
    page.init(.{ .memory = @intCast(h.memory), .script_ms = @floatFromInt(h.script_ms), .w = h.w, .h = h.h, .dpr = h.dpr, .dark = h.dark, .still = h.still }, .{ .console = Out.console, .title = Out.title, .go = Out.go, .fetch = Out.fetch, .cancel = Out.cancel, .cursor = Out.cursor, .dialog = Out.dialog, .copy = Out.copy, .download = Out.download, .pick = Out.pick, .keep = Out.keep, .cookie = Out.cookie, .print = Out.print, .wall = Out.wall, .mono = Out.mono, .random = Out.random, .offset = Out.offset, .stopping = Out.stopping, .media = Out.media, .socket = Out.socket, .worker = Out.worker, .news = Out.news, .frame = Out.frame }) catch fail(3);
    _ = wire.CreateThread(null, 1 << 20, reader, null, 0, null) orelse fail(3);

    // Fonts come before the first page.
    var showing = false;
    while (!showing) {
        _ = wire.WaitForSingleObject(queue.there.?, std.math.maxInt(u32));
        var f = wire.Frames{ .b = queue.take() };
        while (f.next()) |b| {
            const k = wire.decode(wire.Down, b) catch continue;
            if (k == .font) {
                const x = k.font;
                // (no bytes: emoji that the app draws)
                const size: usize = @intCast(x.size);
                const p: []const u8 = if (size == 0) "" else blk: {
                    const file: Handle = @ptrFromInt(@as(usize, @intCast(x.handle)));
                    defer if (mac) {
                        _ = wire.CloseHandle(file);
                    };
                    break :blk (wire.view(file, size, false) orelse continue)[0..size];
                };
                var name: [64]u8 = undefined;
                const l = @min(name.len, x.family.len);
                @memcpy(name[0..l], x.family[0..l]);
                page.addFont(.{ .family = page.keepFamily(name[0..l]), .weight = x.weight, .italic = x.italic, .index = x.index, .bytes = p, .role = same(web.Font.Role, x.role) });
                continue;
            }
            if (k == .load) {
                tell(.{ .ready = .{} });
                showing = true;
            }
            if (showing) handle(k) else switch (k) {
                .size, .theme => handle(k),
                .ping => |x| tell(.{ .pong = .{ .n = x.n } }),
                else => {},
            }
        }
    }

    var last: f64 = 0;
    while (true) {
        listen();
        var turns: u32 = 0;
        while (page.step() and turns < 20) turns += 1;
        const more = turns == 20;
        if (!loaded_told and page.loaded) {
            loaded_told = true;
            tell(.{ .loaded = .{} });
        }
        var pause: f64 = if (more) 0 else page.wait() orelse 60000;
        if (seen and page.moving()) {
            const free = if (!busy[back]) back else if (!busy[back ^ 1]) back ^ 1 else 2;
            const due = last + 15.5 - now();
            if (free < 2 and due <= 0) {
                last = now();
                const w: u32 = @intFromFloat(@max(1, @round(page.opt.w * page.opt.dpr)));
                const hh: u32 = @intFromFloat(@max(1, @round(page.opt.h * page.opt.dpr)));
                const size = @as(usize, w) * hh * 4;
                // Shared memory is taken as it is needed.
                if (size <= half and wire.VirtualAlloc(pixels + half * free, size, 0x1000, 4) != null) {
                    if (page.frame(web.vector.Canvas.init((pixels + half * free)[0..size], w, hh, @as(usize, w) * 4))) {
                        busy[free] = true;
                        back = free ^ 1;
                        tell(.{ .frame = .{ .half = free, .w = w, .h = hh, .stride = w * 4 } });
                        tellCaret();
                    }
                }
                pause = @min(pause, 1);
            } else if (free < 2) pause = @min(pause, @max(1, due));
        }
        if (Mic.report()) pause = @min(pause, 250);
        if (pause > 0) _ = wire.WaitForSingleObject(queue.there.?, @intFromFloat(@min(60000, @ceil(pause))));
    }
}
fn tellCaret() void {
    const c = page.caretPlace() orelse return;
    if (std.meta.eql(c, told_caret)) return;
    told_caret = c;
    tell(.{ .caret = .{ .x = c[0], .y = c[1], .h = c[2] } });
}
