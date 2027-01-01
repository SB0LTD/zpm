//! What client.sig does, on a Mac.
//!
//! The page's process gets these open files and no others: 3 and 4, what the
//! app says and what it answers; 5, over which memory of the camera comes;
//! 6, the memory of its pictures; and the system's fonts, to read. 0, 1 and 2
//! lead nowhere. Right at its start, before it reads a byte, it goes into a
//! sandbox that allows nothing (tools/web_engine_mac.sig says what is left).
//! The app looks at that from outside, too: nothing of a page is sent before
//! the system says that the process is in a sandbox.
//!
//! macOS has no jobs, and no limit on memory that holds: a thread looks every
//! few moments how much the process takes, and ends it when it is too much.
//! It may take more for that long.
const std = @import("std");
const wire = @import("web_wire");
const kit = @import("ui_kit");
const client = @import("client.sig");
const Client = client.Client;
const mac = wire.mac;
const c = std.c;
const uni = kit.unicode;
const Handle = wire.Handle;

pub const State = struct {
    /// 0: there is none. It stays ours until `release`, so no signal can
    /// reach another process.
    pid: c_int = 0,
    gifts: c_int = 0,
    given: u64 = 0,
    /// Ends the thread that watches the memory.
    quit: ?Handle = null,
};

const C = struct {
    extern "c" fn posix_spawnattr_setsigdefault(attr: *c.posix_spawnattr_t, set: *const u32) c_int;
    extern "c" fn posix_spawnattr_setsigmask(attr: *c.posix_spawnattr_t, set: *const u32) c_int;
    extern "c" fn waitid(what: c_uint, id: c_uint, info: *Info, options: c_int) c_int;
    extern "c" fn proc_pid_rusage(pid: c_int, flavor: c_int, out: *[37]u64) c_int;
    extern "c" fn sandbox_check(pid: c_int, operation: ?[*:0]const u8, kind: c_int, ...) c_int;
};
/// siginfo_t of <sys/signal.h>.
const Info = extern struct { signal: c_int = 0, err: c_int = 0, code: c_int = 0, pid: c_int = 0, uid: c_uint = 0, status: c_int = 0, rest: [20]u32 = @splat(0) };
comptime {
    if (@sizeOf(Info) != 104) @compileError("siginfo_t");
}

// ── Start ───────────────────────────────────────────────────────────────────

/// Above the numbers that the process gets, so that none is put over another.
const lowest = 7;
/// The same open file at `lowest` or above, for this program only.
fn lift(fd: c_int) ?c_int {
    if (fd < 0) return null;
    defer _ = c.close(fd);
    const up = c.fcntl(fd, 67, @as(c_int, lowest)); // F_DUPFD_CLOEXEC
    return if (up < 0) null else up;
}
fn shut(fd: *c_int) void {
    if (fd.* > 0) _ = c.close(fd.*);
    fd.* = 0;
}
/// Two ends of a line: ours and theirs.
fn pair(kind: c_uint) ?[2]c_int {
    var both: [2]c_int = undefined;
    if (c.socketpair(1, kind, 0, &both) != 0) return null; // AF_UNIX
    const a = lift(both[0]);
    const b = lift(both[1]);
    if (a == null or b == null) {
        for ([_]?c_int{ a, b }) |x| if (x) |fd| {
            _ = c.close(fd);
        };
        return null;
    }
    const one: c_int = 1;
    const room: c_int = 256 << 10;
    for ([_]c_int{ a.?, b.? }) |fd| {
        // SOL_SOCKET: SO_NOSIGPIPE, SO_SNDBUF, SO_RCVBUF
        _ = c.setsockopt(fd, 0xffff, 0x1022, &one, 4);
        if (kind == 1) for ([_]u32{ 0x1001, 0x1002 }) |what| {
            _ = c.setsockopt(fd, 0xffff, what, &room, 4);
        };
    }
    return .{ a.?, b.? };
}
/// Memory without a name. It has the size that it got here for good: the
/// page's process can not take a part away while the app reads it.
fn shared(size: usize) ?c_int {
    var number: u64 = 0;
    c.arc4random_buf(@ptrCast(&number), 8);
    var b: [32]u8 = undefined;
    const name = std.fmt.bufPrintSentinel(&b, "/sbai.{x}", .{number}, 0) catch return null;
    const fd = c.shm_open(name.ptr, 2 | 0x200 | 0x800, @as(c_uint, 0o600)); // O_RDWR, O_CREAT, O_EXCL
    if (fd < 0) return null;
    _ = c.shm_unlink(name.ptr);
    const up = lift(fd) orelse return null;
    if (c.ftruncate(up, @intCast(size)) == 0) return up;
    _ = c.close(up);
    return null;
}

pub fn launch(me: *Client, half: usize) client.StartError!void {
    sweep();
    const o = &me.options;
    var b: [1025]u8 = undefined;
    if (o.program.len == 0 or o.program.len > 1024 or o.program[0] != '/' or std.mem.findScalar(u8, o.program, 0) != null) return error.BadPath;
    @memcpy(b[0..o.program.len], o.program);
    b[o.program.len] = 0;
    const path = b[0..o.program.len :0].ptr;

    me.section = mac.handleOf(shared(2 * half) orelse return error.OutOfMemory);
    me.pixels = wire.view(me.section.?, 2 * half, false) orelse return error.OutOfMemory;
    var theirs = [3]c_int{ 0, 0, 0 };
    defer for (&theirs) |*fd| shut(fd);
    for (&theirs, 0..) |*fd, i| {
        const two = pair(if (i == 2) 2 else 1) orelse return error.StartFailed; // SOCK_DGRAM, SOCK_STREAM
        fd.* = two[1];
        switch (i) {
            0 => me.input = mac.handleOf(two[0]),
            1 => me.output = mac.handleOf(two[0]),
            else => me.mac.gifts = two[0],
        }
    }

    var actions: c.posix_spawn_file_actions_t = undefined;
    if (c.posix_spawn_file_actions_init(&actions) != 0) return error.StartFailed;
    defer _ = c.posix_spawn_file_actions_destroy(&actions);
    for (0..3) |i| if (c.posix_spawn_file_actions_addopen(&actions, @intCast(i), "/dev/null", 2, 0) != 0) return error.StartFailed;
    for (theirs, 3..) |fd, to| if (c.posix_spawn_file_actions_adddup2(&actions, fd, @intCast(to)) != 0) return error.StartFailed;
    if (c.posix_spawn_file_actions_adddup2(&actions, mac.fileOf(me.section.?).?, 6) != 0) return error.StartFailed;
    if (c.posix_spawn_file_actions_addchdir_np(&actions, "/") != 0) return error.StartFailed;

    _ = me.down.put(wire.Down{ .hello = .{ .pixels = 6, .half = half, .memory = o.script_memory, .script_ms = o.script_ms, .w = o.w, .h = o.h, .dpr = o.dpr, .dark = o.dark, .still = o.still } });
    for (files, 0..) |f, i| {
        var size: u64 = 0;
        var fd: c_int = 0;
        // (the emoji have no file: the app draws them)
        if (f.file.len > 0) {
            fd, size = open(f.file) orelse continue;
            me.fonts[i] = mac.handleOf(fd);
            if (c.posix_spawn_file_actions_addinherit_np(&actions, fd) != 0) return error.StartFailed;
        }
        _ = me.down.put(wire.Down{ .font = .{ .family = f.family, .weight = f.weight, .italic = f.italic, .index = f.index, .role = f.role, .handle = @intCast(fd), .size = size } });
    }

    var attr: c.posix_spawnattr_t = undefined;
    if (c.posix_spawnattr_init(&attr) != 0) return error.StartFailed;
    defer _ = c.posix_spawnattr_destroy(&attr);
    // Everything that is not named above is closed; signals as they are when
    // nobody changed them (all but KILL and STOP, which nobody can).
    const every: u32 = ~@as(u32, (1 << 8) | (1 << 16));
    const none: u32 = 0;
    if (c.posix_spawnattr_setflags(&attr, .{ .SETPGROUP = true, .CLOEXEC_DEFAULT = true, .SETSIGDEF = true, .SETSIGMASK = true }) != 0 or
        c.posix_spawnattr_setpgroup(&attr, 0) != 0 or
        C.posix_spawnattr_setsigdefault(&attr, &every) != 0 or
        C.posix_spawnattr_setsigmask(&attr, &none) != 0) return error.StartFailed;
    const argv = [_]?[*:0]const u8{ "web_engine", null };
    // Names and paths are nobody's business there. The zone of the clock is
    // named, so that it is read once, before the sandbox, and then stays.
    const env = [_]?[*:0]const u8{ "TZ=:/etc/localtime", null };
    var pid: c.pid_t = 0;
    const failed = c.posix_spawn(&pid, path, &actions, &attr, @ptrCast(&argv), @ptrCast(&env));
    if (failed != 0) return if (failed == 2 or failed == 20) error.NotFound else error.StartFailed; // ENOENT, ENOTDIR
    me.mac.pid = pid;
    // The page has them now.
    for (&me.fonts) |*f| if (f.*) |x| {
        _ = wire.CloseHandle(x);
        f.* = null;
    };
    me.mac.quit = wire.CreateEventW(null, 1, 0, null) orelse return error.OutOfMemory;
    me.threads[2] = wire.CreateThread(null, 1 << 20, watch, me, 0, null) orelse return error.StartFailed;
}
/// True once the system says that the process is in its sandbox; false: it
/// ended, or is not there in time.
pub fn confined(me: *Client) bool {
    const began = wire.GetTickCount64();
    while (true) {
        if (C.sandbox_check(me.mac.pid, null, 0) > 0) return true;
        if (me.up.ended or wire.GetTickCount64() - began > 10_000) return false;
        if (wire.WaitForSingleObject(me.mac.quit.?, 1) == 0) return false;
    }
}
/// The pages' scripts, as much again, and what the program itself needs; the
/// pictures are counted here and not on Windows.
fn watch(ctx: ?*anyopaque) callconv(wire.call) u32 {
    const me: *Client = @ptrCast(@alignCast(ctx.?));
    const most = me.options.script_memory * 2 + (256 << 20) + (80 << 20);
    var last: u64 = 0;
    var pause: u32 = 50;
    while (wire.WaitForSingleObject(me.mac.quit.?, pause) != 0) {
        var use: [37]u64 = @splat(0);
        // (rusage_info_v4: ri_phys_footprint)
        if (C.proc_pid_rusage(me.mac.pid, 4, &use) != 0) continue;
        const now = use[9];
        if (now > most) {
            kill(me);
            return 0;
        }
        pause = if (@max(now, last) - @min(now, last) > 4 << 20) 50 else @min(pause * 2, 400);
        last = now;
    }
    return 0;
}

// ── End ─────────────────────────────────────────────────────────────────────

pub fn kill(me: *Client) void {
    if (me.mac.pid > 0) _ = c.kill(me.mac.pid, .KILL);
}
/// Our threads come back from their lines, whatever the process does.
pub fn wake(me: *Client) void {
    for ([_]?Handle{ me.input, me.output }) |h| if (h) |x| {
        _ = c.shutdown(mac.fileOf(x).?, 2); // SHUT_RDWR
    };
    if (me.mac.quit) |q| _ = wire.SetEvent(q);
}
pub fn release(me: *Client) void {
    const s = &me.mac;
    shut(&s.gifts);
    if (s.quit) |q| _ = wire.CloseHandle(q);
    if (s.pid > 0) {
        _ = c.kill(s.pid, .KILL);
        bury(s.pid);
    }
    s.* = .{};
}
/// Ended processes whose entries are still to be taken away. Nobody waits
/// for one: whoever starts or ends a page looks after those before it.
var dead: [64]c_int = @splat(0);
var dead_lock: ?*anyopaque = null;
fn gone(pid: c_int, options: c_int) bool {
    while (true) {
        var status: c_int = 0;
        const r = c.waitpid(pid, &status, options);
        if (r < 0 and c.errno(r) == .INTR) continue;
        return r != 0;
    }
}
fn bury(pid: c_int) void {
    sweep();
    if (gone(pid, 1)) return; // WNOHANG
    {
        wire.AcquireSRWLockExclusive(&dead_lock);
        defer wire.ReleaseSRWLockExclusive(&dead_lock);
        for (&dead) |*d| if (d.* == 0) {
            d.* = pid;
            return;
        };
    }
    // (it was told to end, which takes moments)
    _ = gone(pid, 0);
}
fn sweep() void {
    wire.AcquireSRWLockExclusive(&dead_lock);
    defer wire.ReleaseSRWLockExclusive(&dead_lock);
    for (&dead) |*d| if (d.* != 0 and gone(d.*, 1)) {
        d.* = 0;
    };
}
/// How it ended, without taking its entry away.
pub fn exited(me: *const Client) ?client.Exit {
    if (me.mac.pid == 0) return null;
    var info = Info{};
    // P_PID; WNOHANG, WEXITED and WNOWAIT
    if (C.waitid(1, @intCast(me.mac.pid), &info, 1 | 4 | 0x20) != 0 or info.pid == 0) return null;
    const code: u32 = @intCast(info.status & 0xff);
    return .{ .code = if (info.code == 1) code else 128 + code }; // CLD_EXITED
}

// ── What goes in later ──────────────────────────────────────────────────────

/// `section`: an open file with memory that can only be read. Only one
/// thread at a time may be here.
pub fn share(me: *Client, section: Handle) ?u64 {
    if (me.mac.gifts == 0 or !mac.hand(me.mac.gifts, mac.fileOf(section) orelse return null)) return null;
    me.mac.given += 1;
    return me.mac.given;
}

const Emoji = kit.emoji_mac.Table;
const side = 72;
var emoji_lock: ?*anyopaque = null;
var emoji_table: Emoji = .{};
var emoji_px: [side * side * 4]u8 = undefined;
/// Draws one for the page, on the thread that reads: the page waits for it.
/// Only emoji: the text system sees nothing else that a page chose.
pub fn emoji(me: *Client, b: []const u8) bool {
    // (what is garbled ends the page in `poll`)
    const x = (wire.decode(wire.Up, b) catch return false).emoji;
    wire.AcquireSRWLockExclusive(&emoji_lock);
    defer wire.ReleaseSRWLockExclusive(&emoji_lock);
    _ = me.down.put(wire.Down{ .emoji = .{ .id = x.id, .px = if (draw(x.words)) &emoji_px else "" } });
    return true;
}
fn draw(words: []const u8) bool {
    const t = &emoji_table;
    var cps: [16]u32 = undefined;
    var n: usize = 0;
    var it = (std.unicode.Utf8View.init(words) catch return false).iterator();
    while (it.nextCodepoint()) |cp| : (n += 1) {
        if (n == cps.len or !ofEmoji(cp)) return false;
        cps[n] = cp;
    }
    if (n == 0 or (n == 1 and cps[0] < 0x80)) return false;
    if (t.n == t.len.len) t.n = 0;
    return t.draw(t.find(cps[0..n]) orelse return false, side, &emoji_px);
}
fn ofEmoji(cp: u32) bool {
    return switch (cp) {
        '0'...'9', '#', '*', uni.ZWJ, uni.VS_EMOJI, uni.VS_TEXT, 0x20E3, 0xE0020...0xE007F => true,
        else => uni.isEmoji(cp) or uni.isPictographic(cp) or uni.isSkinTone(cp) or uni.isRegional(cp),
    };
}

// ── Fonts ───────────────────────────────────────────────────────────────────

fn open(name: []const u8) ?struct { c_int, u64 } {
    var b: [200]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&b, "/System/Library/Fonts/{s}", .{name}, 0) catch return null;
    const fd = lift(c.open(path.ptr, .{ .CLOEXEC = true })) orelse return null;
    const size = c.lseek(fd, 0, c.SEEK.END);
    if (size > 0) return .{ fd, @intCast(size) };
    _ = c.close(fd);
    return null;
}
const File = client.FontFile;
const more = "Supplemental/";
/// What pages find on this Mac. Files that are not there are left out.
pub const files = [_]File{
    .{ .family = "helvetica", .file = "Helvetica.ttc" },
    .{ .family = "helvetica", .file = "Helvetica.ttc", .index = 1, .weight = 700 },
    .{ .family = "helvetica", .file = "Helvetica.ttc", .index = 2, .italic = true },
    .{ .family = "helvetica", .file = "Helvetica.ttc", .index = 3, .weight = 700, .italic = true },
    .{ .family = "helvetica neue", .file = "HelveticaNeue.ttc" },
    .{ .family = "helvetica neue", .file = "HelveticaNeue.ttc", .index = 1, .weight = 700 },
    .{ .family = "helvetica neue", .file = "HelveticaNeue.ttc", .index = 2, .italic = true },
    .{ .family = "helvetica neue", .file = "HelveticaNeue.ttc", .index = 3, .weight = 700, .italic = true },
    .{ .family = "helvetica neue", .file = "HelveticaNeue.ttc", .index = 7, .weight = 300 },
    .{ .family = "helvetica neue", .file = "HelveticaNeue.ttc", .index = 10, .weight = 500 },
    // (one file for all weights, of which only the plain one is read)
    .{ .family = "sf pro", .file = "SFNS.ttf" },
    .{ .family = "sf mono", .file = "SFNSMono.ttf" },
    .{ .family = "menlo", .file = "Menlo.ttc" },
    .{ .family = "menlo", .file = "Menlo.ttc", .index = 1, .weight = 700 },
    .{ .family = "menlo", .file = "Menlo.ttc", .index = 2, .italic = true },
    .{ .family = "arial", .file = more ++ "Arial.ttf" },
    .{ .family = "arial", .file = more ++ "Arial Bold.ttf", .weight = 700 },
    .{ .family = "arial", .file = more ++ "Arial Italic.ttf", .italic = true },
    .{ .family = "arial", .file = more ++ "Arial Bold Italic.ttf", .weight = 700, .italic = true },
    .{ .family = "times new roman", .file = more ++ "Times New Roman.ttf" },
    .{ .family = "times new roman", .file = more ++ "Times New Roman Bold.ttf", .weight = 700 },
    .{ .family = "times new roman", .file = more ++ "Times New Roman Italic.ttf", .italic = true },
    .{ .family = "times new roman", .file = more ++ "Times New Roman Bold Italic.ttf", .weight = 700, .italic = true },
    .{ .family = "georgia", .file = more ++ "Georgia.ttf" },
    .{ .family = "georgia", .file = more ++ "Georgia Bold.ttf", .weight = 700 },
    .{ .family = "georgia", .file = more ++ "Georgia Italic.ttf", .italic = true },
    .{ .family = "courier new", .file = more ++ "Courier New.ttf" },
    .{ .family = "courier new", .file = more ++ "Courier New Bold.ttf", .weight = 700 },
    .{ .family = "verdana", .file = more ++ "Verdana.ttf" },
    .{ .family = "verdana", .file = more ++ "Verdana Bold.ttf", .weight = 700 },
    .{ .family = "trebuchet ms", .file = more ++ "Trebuchet MS.ttf" },
    .{ .family = "trebuchet ms", .file = more ++ "Trebuchet MS Bold.ttf", .weight = 700 },
    .{ .family = "tahoma", .file = more ++ "Tahoma.ttf" },
    .{ .family = "comic sans ms", .file = more ++ "Comic Sans MS.ttf" },
    .{ .family = "comic sans ms", .file = more ++ "Comic Sans MS Bold.ttf", .weight = 700 },
    .{ .family = "impact", .file = more ++ "Impact.ttf" },
    .{ .family = "apple color emoji", .file = "", .role = .emoji },
    .{ .family = "apple symbols", .file = "Apple Symbols.ttf", .role = .fallback },
    .{ .family = "pingfang sc", .file = "Hiragino Sans GB.ttc", .role = .fallback },
    .{ .family = "hiragino sans", .file = "ヒラギノ角ゴシック W3.ttc", .role = .fallback },
    .{ .family = "apple sd gothic neo", .file = "AppleSDGothicNeo.ttc", .role = .fallback },
    .{ .family = "geeza pro", .file = "GeezaPro.ttc", .role = .fallback },
    .{ .family = "arial hebrew", .file = "ArialHB.ttc", .role = .fallback },
    .{ .family = "thonburi", .file = "ThonburiUI.ttc", .role = .fallback },
    .{ .family = "kohinoor devanagari", .file = "Kohinoor.ttc", .role = .fallback },
    .{ .family = "arial unicode ms", .file = more ++ "Arial Unicode.ttf", .role = .fallback },
};

test "emoji for a page: nothing but emoji" {
    for ([_][]const u8{ "", "7", "a", "\u{1F44D}a", "\u{1F44D}\u{0}", "\xF0\x9F", "\u{1F44D}" ** 17 }) |w| try std.testing.expect(!draw(w));
    try std.testing.expect(draw("\u{1F44D}\u{1F3FD}"));
    try std.testing.expect(!std.mem.allEqual(u8, &emoji_px, 0));
}
