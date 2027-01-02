//! The app's side of a web page in a process of its own.
//!
//!     var page: Client = .{};                 // static or in a struct; stays where it is
//!     try page.start(.{ .program = "C:\\…\\web_engine.exe", .w = 800, .h = 600 });
//!     page.load(html, "https://page.local/");
//!     // on each turn of the app:
//!     while (page.poll()) |e| switch (e) { .title => …, .fetch => |f| page.answer(…), … };
//!     if (page.picture()) |p| draw(p.px, p.w, p.h, p.stride);   // blue, green, red, alpha
//!     page.stop();
//!
//! Nothing here waits for the page. The page's process may open no file, no
//! connection and no other program, sees no windows, and has a limit on its
//! memory; it ends with the app. client_mac.sig says how that is on a Mac. What it wants from outside comes as an
//! event, and the app decides.
//!
//! Layer 1. No allocator.
const std = @import("std");
const mac = @import("builtin").os.tag == .macos;
const on_mac = if (mac) @import("client_mac.sig") else void;
pub const wire = @import("web_wire");
const Handle = wire.Handle;

pub const Event = wire.Up;
pub const Mods = wire.Mods;
pub const Options = struct {
    /// UTF-8.
    program: []const u8,
    w: f32,
    h: f32,
    dpr: f32 = 1,
    dark: bool = false,
    /// The person wants little motion.
    still: bool = false,
    /// Of scripts and their objects; the process may take twice that and
    /// 256 MB more.
    script_memory: u64 = 512 << 20,
    script_ms: u32 = 5000,
    /// Called on another thread when `poll` has something.
    wake: ?*const fn (ctx: ?*anyopaque) void = null,
    ctx: ?*anyopaque = null,
    /// Called on that other thread with what cannot wait for `poll`:
    /// sound_open, sound, sound_end, media_got and picture_done, which `poll`
    /// then does not give. Texts are good only during the call.
    sound: ?*const fn (ctx: ?*anyopaque, e: Event) void = null,
};
pub const Picture = struct { px: [*]const u8, w: u32, h: u32, stride: u32, serial: u64 };
pub const Exit = struct { code: u32 };
pub const StartError = error{ AlreadyRunning, BadPath, NotFound, OutOfMemory, StartFailed };

/// Each half of the shared pixels: room for 4096 by 2400.
const half: usize = 40 << 20;
const max_fonts = 48;
pub const FontFile = struct { family: []const u8, file: []const u8, weight: f32 = 400, italic: bool = false, role: wire.Role = .named, index: u32 = 0 };
/// What pages find on this system. Files that are not there are left out.
pub const files = if (mac) on_mac.files else [_]FontFile{
    .{ .family = "arial", .file = "arial.ttf" },
    .{ .family = "arial", .file = "arialbd.ttf", .weight = 700 },
    .{ .family = "arial", .file = "ariali.ttf", .italic = true },
    .{ .family = "arial", .file = "arialbi.ttf", .weight = 700, .italic = true },
    .{ .family = "segoe ui", .file = "segoeuil.ttf", .weight = 300 },
    .{ .family = "segoe ui", .file = "segoeui.ttf" },
    .{ .family = "segoe ui", .file = "seguisb.ttf", .weight = 600 },
    .{ .family = "segoe ui", .file = "segoeuib.ttf", .weight = 700 },
    .{ .family = "segoe ui", .file = "seguibl.ttf", .weight = 900 },
    .{ .family = "segoe ui", .file = "segoeuii.ttf", .italic = true },
    .{ .family = "segoe ui", .file = "segoeuiz.ttf", .weight = 700, .italic = true },
    .{ .family = "times new roman", .file = "times.ttf" },
    .{ .family = "times new roman", .file = "timesbd.ttf", .weight = 700 },
    .{ .family = "times new roman", .file = "timesi.ttf", .italic = true },
    .{ .family = "times new roman", .file = "timesbi.ttf", .weight = 700, .italic = true },
    .{ .family = "georgia", .file = "georgia.ttf" },
    .{ .family = "georgia", .file = "georgiab.ttf", .weight = 700 },
    .{ .family = "georgia", .file = "georgiai.ttf", .italic = true },
    .{ .family = "consolas", .file = "consola.ttf" },
    .{ .family = "consolas", .file = "consolab.ttf", .weight = 700 },
    .{ .family = "consolas", .file = "consolai.ttf", .italic = true },
    .{ .family = "courier new", .file = "cour.ttf" },
    .{ .family = "courier new", .file = "courbd.ttf", .weight = 700 },
    .{ .family = "verdana", .file = "verdana.ttf" },
    .{ .family = "verdana", .file = "verdanab.ttf", .weight = 700 },
    .{ .family = "trebuchet ms", .file = "trebuc.ttf" },
    .{ .family = "trebuchet ms", .file = "trebucbd.ttf", .weight = 700 },
    .{ .family = "tahoma", .file = "tahoma.ttf" },
    .{ .family = "comic sans ms", .file = "comic.ttf" },
    .{ .family = "comic sans ms", .file = "comicbd.ttf", .weight = 700 },
    .{ .family = "impact", .file = "impact.ttf" },
    .{ .family = "calibri", .file = "calibri.ttf" },
    .{ .family = "calibri", .file = "calibrib.ttf", .weight = 700 },
    .{ .family = "segoe ui emoji", .file = "seguiemj.ttf", .role = .emoji },
    .{ .family = "segoe ui symbol", .file = "seguisym.ttf", .role = .fallback },
    .{ .family = "yu gothic", .file = "YuGothR.ttc", .role = .fallback },
    .{ .family = "microsoft yahei", .file = "msyh.ttc", .role = .fallback },
    .{ .family = "malgun gothic", .file = "malgun.ttf", .role = .fallback },
    .{ .family = "nirmala ui", .file = "Nirmala.ttc", .role = .fallback },
    .{ .family = "leelawadee ui", .file = "LeelawUI.ttf", .role = .fallback },
};

pub const Client = struct {
    running: bool = false,
    options: Options = undefined,
    job: ?Handle = null,
    process: ?Handle = null,
    input: ?Handle = null,
    output: ?Handle = null,
    section: ?Handle = null,
    pixels: ?[*]u8 = null,
    fonts: [max_fonts]?Handle = @splat(null),
    threads: [3]?Handle = @splat(null),
    mac: if (mac) on_mac.State else void = if (mac) .{} else {},
    down: wire.Queue = .{},
    up: wire.Queue = .{},
    frames: wire.Frames = .{ .b = "" },
    /// The half that holds the newest picture.
    front: ?Picture = null,
    front_half: u8 = 0,
    serial: u64 = 0,
    /// Something was said after the end.
    left: ?Exit = null,
    ping_n: u32 = 0,
    pong_n: u32 = 0,
    ping_at: u64 = 0,

    pub fn start(c: *Client, o: Options) StartError!void {
        if (c.running) return error.AlreadyRunning;
        c.* = .{ .options = o };
        errdefer c.release();
        try c.down.init();
        try c.up.init();
        try c.launch();
        c.running = true;
        for ([_]*const fn (?*anyopaque) callconv(wire.call) u32{ reader, writer }, 0..) |f, i| {
            c.threads[i] = wire.CreateThread(null, 1 << 20, f, c, 0, null) orelse {
                c.stop();
                return error.StartFailed;
            };
        }
    }
    fn launch(c: *Client) StartError!void {
        if (mac) return on_mac.launch(c, half);
        const o = &c.options;
        var name: [1024]u16 = undefined;
        const path = wide(o.program, &name) orelse return error.BadPath;
        var line: [1030]u16 = undefined;
        line[0] = '"';
        @memcpy(line[1..][0..path.len], path);
        line[1 + path.len] = '"';
        line[2 + path.len] = 0;

        c.job = Win.CreateJobObjectW(null, null) orelse return error.StartFailed;
        var limits = std.mem.zeroes(Win.JobLimits);
        // Ends with the app; one process; no crash dialog; so much memory.
        limits.flags = 0x2000 | 0x400 | 0x100 | 0x8;
        limits.active = 1;
        limits.process_memory = o.script_memory * 2 + (256 << 20);
        if (Win.SetInformationJobObject(c.job.?, 9, &limits, @sizeOf(Win.JobLimits)) == 0) return error.StartFailed;
        // Nothing of the desktop: windows, clipboard, settings, screens.
        const ui: u32 = 0xFF;
        if (Win.SetInformationJobObject(c.job.?, 4, &ui, 4) == 0) return error.StartFailed;

        // Memory of a section is taken as it is first used.
        c.section = Win.CreateFileMappingW(@ptrFromInt(std.math.maxInt(usize)), &inherit, 0x04 | 0x04000000, 0, 2 * half, null) orelse return error.OutOfMemory;
        c.pixels = wire.view(c.section.?, 2 * half, false) orelse return error.OutOfMemory;

        var child: [2]?Handle = .{ null, null };
        defer for (child) |h| if (h) |x| {
            _ = wire.CloseHandle(x);
        };
        if (Win.CreatePipe(&child[0], &c.input, null, 1 << 16) == 0) return error.StartFailed;
        if (Win.CreatePipe(&c.output, &child[1], null, 1 << 16) == 0) return error.StartFailed;
        for (child) |h| if (Win.SetHandleInformation(h.?, 1, 1) == 0) return error.StartFailed;

        var give: [3 + max_fonts]Handle = undefined;
        give[0] = child[0].?;
        give[1] = child[1].?;
        give[2] = c.section.?;
        var n: usize = 3;
        const hello = wire.Down{ .hello = .{ .pixels = @intFromPtr(c.section.?), .half = half, .memory = o.script_memory, .script_ms = o.script_ms, .w = o.w, .h = o.h, .dpr = o.dpr, .dark = o.dark, .still = o.still } };
        c.down.end();
        c.down.deinit();
        try c.down.init();
        _ = c.down.put(hello);
        for (files, 0..) |f, i| {
            const s, const size = open(f.file) orelse continue;
            c.fonts[i] = s;
            give[n] = s;
            n += 1;
            _ = c.down.put(wire.Down{ .font = .{ .family = f.family, .weight = f.weight, .italic = f.italic, .index = f.index, .role = f.role, .handle = @intFromPtr(s), .size = size } });
        }

        var room: [512]u8 align(16) = undefined;
        var size: usize = room.len;
        if (Win.InitializeProcThreadAttributeList(&room, 4, 0, &size) == 0) return error.StartFailed;
        defer Win.DeleteProcThreadAttributeList(&room);
        if (Win.UpdateProcThreadAttribute(&room, 0, 0x00020002, @ptrCast(&give), n * @sizeOf(Handle), null, null) == 0) return error.StartFailed;
        // No windows and drawing calls of the kernel, no code made while it
        // runs, no other programs.
        const policy: u64 = (1 << 28) | (1 << 36) | (1 << 32);
        if (Win.UpdateProcThreadAttribute(&room, 0, 0x00020007, &policy, 8, null, null) == 0) return error.StartFailed;
        const alone: u32 = 1;
        if (Win.UpdateProcThreadAttribute(&room, 0, 0x0002000E, &alone, 4, null, null) == 0) return error.StartFailed;
        const token = container() orelse return error.StartFailed;
        defer _ = wire.CloseHandle(token);
        var info = std.mem.zeroes(Win.StartupInfo);
        info.size = @sizeOf(Win.StartupInfo);
        info.flags = 0x100;
        info.handles = .{ child[0], child[1], null };
        info.attributes = &room;
        var made: Win.ProcessInformation = undefined;
        // An empty environment: names and paths are nobody's business there.
        const empty = [_]u16{ 0, 0 };
        if (Win.CreateProcessAsUserW(token, @ptrCast(&name), @ptrCast(&line), null, null, 1, 0x4 | 0x8 | 0x00080000 | 0x400, &empty, null, &info, &made) == 0) return switch (Win.GetLastError()) {
            2, 3 => error.NotFound,
            else => error.StartFailed,
        };
        defer _ = wire.CloseHandle(made.thread);
        c.process = made.process;

        if (Win.AssignProcessToJobObject(c.job.?, made.process) == 0 or Win.ResumeThread(made.thread) == std.math.maxInt(u32)) {
            _ = Win.TerminateProcess(made.process, 1);
            return error.StartFailed;
        }
        // The page has them now.
        for (&c.fonts) |*f| if (f.*) |x| {
            _ = wire.CloseHandle(x);
            f.* = null;
        };
    }
    /// Ends the page, whatever it does.
    pub fn stop(c: *Client) void {
        if (!c.running) return;
        c.running = false;
        c.halt();
        c.down.end();
        c.up.end();
        if (mac) on_mac.wake(c);
        for (&c.threads) |*t| if (t.*) |h| {
            if (!mac) _ = Win.CancelSynchronousIo(h);
            _ = wire.WaitForSingleObject(h, 5000);
            _ = wire.CloseHandle(h);
            t.* = null;
        };
        c.release();
    }
    fn halt(c: *Client) void {
        if (mac) return on_mac.kill(c);
        _ = Win.TerminateJobObject(c.job.?, 1);
    }
    fn release(c: *Client) void {
        if (c.pixels) |p| wire.unview(p, 2 * half);
        for ([_]*?Handle{ &c.input, &c.output, &c.section, &c.process, &c.job }) |h| if (h.*) |x| {
            _ = wire.CloseHandle(x);
            h.* = null;
        };
        for (&c.fonts) |*f| if (f.*) |x| {
            _ = wire.CloseHandle(x);
            f.* = null;
        };
        c.pixels = null;
        c.front = null;
        if (mac) on_mac.release(c);
        c.down.deinit();
        c.up.deinit();
    }
    fn reader(ctx: ?*anyopaque) callconv(wire.call) u32 {
        const c: *Client = @ptrCast(@alignCast(ctx.?));
        while (wire.pull(c.output.?, &c.up, if (mac or c.options.sound != null) .{ .ctx = c, .f = quick } else null)) |there| if (there) if (c.options.wake) |f| f(c.options.ctx);
        // It closed its end, or said something that cannot be.
        c.halt();
        c.up.end();
        if (c.options.wake) |f| f(c.options.ctx);
        return 0;
    }
    fn quick(ctx: ?*anyopaque, b: []const u8) bool {
        const c: *Client = @ptrCast(@alignCast(ctx.?));
        const T = @typeInfo(wire.Up).@"union".tag_type.?;
        if (mac) {
            if (b[0] == @intFromEnum(T.emoji)) return on_mac.emoji(c, b);
            if (c.options.sound == null) return false;
        }
        switch (b[0]) {
            @intFromEnum(T.sound_open), @intFromEnum(T.sound), @intFromEnum(T.sound_end), @intFromEnum(T.media_got), @intFromEnum(T.picture_done) => {},
            else => return false,
        }
        // (what is garbled ends the page in `poll`)
        c.options.sound.?(c.options.ctx, wire.decode(wire.Up, b) catch return false);
        return true;
    }
    fn writer(ctx: ?*anyopaque) callconv(wire.call) u32 {
        const c: *Client = @ptrCast(@alignCast(ctx.?));
        if (mac) if (!on_mac.confined(c)) {
            c.halt();
            return 0;
        };
        while (true) {
            _ = wire.WaitForSingleObject(c.down.there.?, std.math.maxInt(u32));
            const b = c.down.take();
            if (b.len == 0 and c.down.ended) return 0;
            if (!wire.writeAll(c.input.?, b)) return 0;
        }
    }

    // ── What the page says ──────────────────────────────────────────────────

    /// The next event; null: none now. Texts in it are good until the next
    /// call. After the page ended there is none; see `exited`.
    pub fn poll(c: *Client) ?Event {
        if (!c.running) return null;
        var again = true;
        while (true) {
            while (c.frames.next()) |b| {
                const e = wire.decode(wire.Up, b) catch {
                    c.halt();
                    continue;
                };
                switch (e) {
                    .frame => |f| {
                        // Numbers from the page are not to be trusted.
                        if (f.half > 1 or f.w == 0 or f.h == 0 or f.w > 8192 or f.h > 8192 or f.stride < f.w * 4 or f.stride > 1 << 16 or @as(usize, f.stride) * f.h > half) continue;
                        // Memory that the page only says it filled would end the app.
                        if (wire.VirtualAlloc(c.pixels.? + half * f.half, @as(usize, f.stride) * f.h, 0x1000, 2) == null) continue;
                        if (c.front != null and c.front_half != f.half) _ = c.down.put(wire.Down{ .done = .{ .half = c.front_half } });
                        c.serial += 1;
                        c.front_half = f.half;
                        c.front = .{ .px = c.pixels.? + half * f.half, .w = f.w, .h = f.h, .stride = f.stride, .serial = c.serial };
                    },
                    .pong => |p| c.pong_n = p.n,
                    else => {},
                }
                return e;
            }
            if (!again) break;
            c.frames = .{ .b = c.up.take() };
            again = false;
        }
        const now = wire.GetTickCount64();
        if (c.ping_n == c.pong_n) {
            if (now - c.ping_at > 1000) {
                c.ping_n += 1;
                c.ping_at = now;
                _ = c.down.put(wire.Down{ .ping = .{ .n = c.ping_n } });
            }
        }
        return null;
    }
    /// The newest picture. It stays as it is until `poll` gives a new `frame`.
    pub fn picture(c: *const Client) ?Picture {
        return c.front;
    }
    /// How long the page has not answered, in milliseconds. It is told to
    /// stop a script after `script_ms` by itself; when this grows far past
    /// that, only `stop` helps.
    pub fn silent(c: *const Client) u64 {
        return if (c.ping_n == c.pong_n) 0 else wire.GetTickCount64() - c.ping_at;
    }
    /// How it ended; null while it runs.
    pub fn exited(c: *Client) ?Exit {
        if (mac) return on_mac.exited(c);
        const p = c.process orelse return null;
        if (wire.WaitForSingleObject(p, 0) != 0) return null;
        var code: u32 = 0;
        _ = Win.GetExitCodeProcess(p, &code);
        return .{ .code = code };
    }

    // ── What the app says ───────────────────────────────────────────────────

    /// False: the page is not there or far behind.
    pub fn send(c: *Client, m: wire.Down) bool {
        return c.running and c.down.put(m);
    }
    /// Lets the page's process read a section of memory; its handle there.
    pub fn share(c: *Client, section: *anyopaque, size: usize) ?u64 {
        if (!c.running or size == 0) return null;
        if (mac) return on_mac.share(c, section);
        var h: ?Handle = null;
        if (Win.DuplicateHandle(Win.GetCurrentProcess(), section, c.process orelse return null, &h, 4, 0, 0) == 0) return null;
        return @intFromPtr(h orelse return null);
    }
    pub fn load(c: *Client, source: []const u8, address: []const u8) bool {
        return c.send(.{ .load = .{ .source = source, .address = address } });
    }
    /// With what `Up.keep` gave last for the site: of the site, and of the tab.
    pub fn loadKept(c: *Client, source: []const u8, address: []const u8, kept: []const u8, session: []const u8) bool {
        return c.send(.{ .load = .{ .source = source, .address = address, .kept = kept, .session = session } });
    }
    /// The answer to an `Up.copy` with an id.
    pub fn copied(c: *Client, id: u32, yes: bool) void {
        _ = c.send(.{ .copied = .{ .id = id, .yes = yes } });
    }
    /// step: 0 from what is shown now on, 1 the next, 2 the one before.
    pub fn find(c: *Client, words: []const u8, step: u8) void {
        _ = c.send(.{ .find = .{ .words = words, .step = step } });
    }
    pub fn resize(c: *Client, w: f32, h: f32, dpr: f32) void {
        _ = c.send(.{ .size = .{ .w = w, .h = h, .dpr = dpr } });
    }
    pub fn answer(c: *Client, id: u32, status: u32, headers: []const u8, body: []const u8) void {
        _ = c.send(.{ .answer = .{ .id = id, .status = status, .headers = headers, .body = body, .why = "" } });
    }
    /// An answer bit by bit, for `fetch` and `events`. False: the page is far
    /// behind; the same again later, or `end` with a reason.
    pub fn begin(c: *Client, id: u32, status: u32, headers: []const u8) bool {
        return c.send(.{ .answer_begin = .{ .id = id, .status = status, .headers = headers, .why = "" } });
    }
    pub fn part(c: *Client, id: u32, bytes: []const u8) bool {
        return c.send(.{ .answer_part = .{ .id = id, .bytes = bytes } });
    }
    pub fn end(c: *Client, id: u32, why: []const u8) bool {
        return c.send(.{ .answer_end = .{ .id = id, .why = why } });
    }
    /// A document for an `Up.frame_fetch` of the kind `frame`.
    pub fn framed(c: *Client, id: u32, address: []const u8, status: u32, headers: []const u8, body: []const u8) bool {
        return c.send(.{ .framed = .{ .id = id, .url = address, .status = status, .headers = headers, .body = body } });
    }
    /// To `Up.socket_open`: opened, messages, and always closed at the end.
    pub fn socketOpened(c: *Client, id: u32, protocol: []const u8) bool {
        return c.send(.{ .socket_opened = .{ .id = id, .protocol = protocol, .extensions = "" } });
    }
    pub fn socketMessage(c: *Client, id: u32, text: bool, bytes: []const u8) bool {
        return c.send(.{ .socket_message = .{ .id = id, .text = text, .bytes = bytes } });
    }
    pub fn socketSent(c: *Client, id: u32, bytes: u64) bool {
        return c.send(.{ .socket_sent = .{ .id = id, .bytes = bytes } });
    }
    pub fn socketClosed(c: *Client, id: u32, code: u32, reason: []const u8, clean: bool, why: []const u8) bool {
        return c.send(.{ .socket_closed = .{ .id = id, .code = code, .reason = reason, .clean = clean, .why = why } });
    }
    /// The request did not come through, or the app does not allow it.
    pub fn refuse(c: *Client, id: u32, why: []const u8) void {
        _ = c.send(.{ .answer = .{ .id = id, .status = 0, .headers = "", .body = "", .why = why } });
    }
};

/// The rights of the app, less all privileges, in a container that nothing
/// was opened to: no files of the person, no network.
fn container() ?Handle {
    var own: ?Handle = null;
    if (Win.OpenProcessToken(@ptrFromInt(std.math.maxInt(usize)), 0x0002 | 0x0008 | 0x0001, &own) == 0) return null;
    defer _ = wire.CloseHandle(own.?);
    var bare: ?Handle = null;
    if (Win.CreateRestrictedToken(own.?, 1, 0, null, 0, null, 0, null, &bare) == 0) return null;
    defer _ = wire.CloseHandle(bare.?);
    // S-1-15-2-â€¦: any eight numbers name a container; no profile is made.
    var sid align(4) = [_]u8{ 1, 8, 0, 0, 0, 0, 0, 15, 2, 0, 0, 0 } ++ "sbai web page, nothing open.".*;
    var o: ?Handle = null;
    const none = Win.Capabilities{ .sid = &sid };
    const make: *const Win.CreateAppContainerToken = @ptrCast(@alignCast(Win.GetProcAddress(Win.GetModuleHandleA("kernelbase.dll") orelse return null, "CreateAppContainerToken") orelse return null));
    return if (make(bare.?, &none, &o) != 0) o else null;
}
/// A font file as a section that can only be read.
fn open(name: []const u8) ?struct { Handle, u64 } {
    var dir: [300]u16 = undefined;
    const n = Win.GetWindowsDirectoryW(&dir, 200);
    if (n == 0 or n >= 200) return null;
    var tail: [80]u8 = undefined;
    const t = std.fmt.bufPrint(&tail, "\\Fonts\\{s}", .{name}) catch return null;
    for (t, 0..) |ch, i| dir[n + i] = ch;
    dir[n + t.len] = 0;
    const f = Win.CreateFileW(@ptrCast(&dir), 0x80000000, 1, null, 3, 0, null);
    if (@intFromPtr(f) == std.math.maxInt(usize) or f == null) return null;
    defer _ = wire.CloseHandle(f.?);
    var size: i64 = 0;
    if (Win.GetFileSizeEx(f.?, &size) == 0 or size <= 0) return null;
    return .{ Win.CreateFileMappingW(f.?, &inherit, 2, 0, 0, null) orelse return null, @intCast(size) };
}
var inherit = Win.Security{};
fn wide(s: []const u8, out: *[1024]u16) ?[]u16 {
    if (s.len == 0 or s.len > 1000 or std.mem.indexOfAny(u8, s, "\x00\"") != null) return null;
    const n = std.unicode.utf8ToUtf16Le(out[0..1023], s) catch return null;
    out[n] = 0;
    return out[0..n];
}

const Win = struct {
    const Security = extern struct { size: u32 = 24, descriptor: ?*anyopaque = null, inherit: c_int = 1 };
    const StartupInfo = extern struct { size: u32, reserved: ?*anyopaque, desktop: ?*anyopaque, title: ?*anyopaque, place: [7]u32, flags: u32, show: u16, reserved_size: u16, reserved_bytes: ?*anyopaque, handles: [3]?Handle, attributes: ?*anyopaque };
    const ProcessInformation = extern struct { process: Handle, thread: Handle, process_id: u32, thread_id: u32 };

    /// JOBOBJECT_EXTENDED_LIMIT_INFORMATION
    const JobLimits = extern struct { times: [2]i64, flags: u32, least: usize, most: usize, active: u32, affinity: usize, priority: u32, schedule: u32, io: [6]u64, process_memory: usize, job_memory: usize, peaks: [2]usize };
    comptime {
        if (@sizeOf(JobLimits) != 144 or @offsetOf(JobLimits, "process_memory") != 112 or @sizeOf(StartupInfo) != 112) @compileError("structures of Windows");
    }
    extern "kernel32" fn CreatePipe(*?Handle, *?Handle, ?*anyopaque, u32) callconv(.winapi) c_int;
    extern "kernel32" fn SetHandleInformation(Handle, u32, u32) callconv(.winapi) c_int;
    extern "kernel32" fn CreateJobObjectW(?*anyopaque, ?*anyopaque) callconv(.winapi) ?Handle;
    extern "kernel32" fn SetInformationJobObject(Handle, u32, *const anyopaque, u32) callconv(.winapi) c_int;
    extern "kernel32" fn AssignProcessToJobObject(Handle, Handle) callconv(.winapi) c_int;
    extern "kernel32" fn TerminateJobObject(Handle, u32) callconv(.winapi) c_int;
    extern "kernel32" fn TerminateProcess(Handle, u32) callconv(.winapi) c_int;
    extern "kernel32" fn InitializeProcThreadAttributeList(?*anyopaque, u32, u32, *usize) callconv(.winapi) c_int;
    extern "kernel32" fn UpdateProcThreadAttribute(*anyopaque, u32, usize, *const anyopaque, usize, ?*anyopaque, ?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn DeleteProcThreadAttributeList(*anyopaque) callconv(.winapi) void;
    extern "advapi32" fn CreateProcessAsUserW(Handle, [*:0]const u16, [*:0]u16, ?*anyopaque, ?*anyopaque, c_int, u32, ?*const anyopaque, ?[*:0]const u16, *StartupInfo, *ProcessInformation) callconv(.winapi) c_int;
    extern "advapi32" fn OpenProcessToken(Handle, u32, *?Handle) callconv(.winapi) c_int;
    extern "advapi32" fn CreateRestrictedToken(Handle, u32, u32, ?*anyopaque, u32, ?*anyopaque, u32, ?*anyopaque, *?Handle) callconv(.winapi) c_int;
    /// Has no import library.
    const CreateAppContainerToken = fn (Handle, *const Capabilities, *?Handle) callconv(.winapi) c_int;
    extern "kernel32" fn GetModuleHandleA([*:0]const u8) callconv(.winapi) ?Handle;
    extern "kernel32" fn GetProcAddress(Handle, [*:0]const u8) callconv(.winapi) ?*const anyopaque;
    const Capabilities = extern struct { sid: *anyopaque, list: ?*anyopaque = null, n: u32 = 0, reserved: u32 = 0 };
    extern "kernel32" fn GetCurrentProcess() callconv(.winapi) Handle;
    extern "kernel32" fn DuplicateHandle(Handle, Handle, Handle, *?Handle, u32, c_int, u32) callconv(.winapi) c_int;
    extern "kernel32" fn ResumeThread(Handle) callconv(.winapi) u32;
    extern "kernel32" fn GetExitCodeProcess(Handle, *u32) callconv(.winapi) c_int;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;
    extern "kernel32" fn CancelSynchronousIo(Handle) callconv(.winapi) c_int;
    extern "kernel32" fn CreateFileMappingW(?Handle, ?*const Security, u32, u32, u32, ?*anyopaque) callconv(.winapi) ?Handle;
    extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*anyopaque, u32, u32, ?Handle) callconv(.winapi) ?Handle;
    extern "kernel32" fn GetFileSizeEx(Handle, *i64) callconv(.winapi) c_int;
    extern "kernel32" fn GetWindowsDirectoryW([*]u16, u32) callconv(.winapi) u32;
};

test {
    if (mac) _ = on_mac;
}
