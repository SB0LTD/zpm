//! What an app and the process of a web page say to each other: one frame
//! per message (length, kind, fields in order), over two pipes. Pixels go
//! through shared memory. Queues, pipes and threads are here for both ends,
//! under the names that they have on Windows; wire_mac.sig has them for a Mac.
//!
//! Layer 0. No allocator.
const std = @import("std");
const windows = @import("builtin").os.tag == .windows;

pub const version = 3;
/// No message is longer.
pub const max_message = 256 << 20;

pub const Level = enum(u8) { debug, log, info, warn, @"error" };
pub const Go = enum(u8) { here, new, download, post, reload };
pub const What = enum(u8) { fetch, script, style, picture, font, media, events, frame };
pub const Dialog = enum(u8) { alert, confirm, prompt };
pub const Cursor = enum(u8) { auto, default, pointer, text, move, crosshair, wait, progress, help, not_allowed, grab, grabbing, none, ew, ns, nesw, nwse, col, row, zoom_in, zoom_out, cell, copy };
pub const Role = enum(u8) { named, fallback, emoji };
pub const Mods = packed struct(u8) { ctrl: bool = false, shift: bool = false, alt: bool = false, meta: bool = false, _: u4 = 0 };

// For an agent that acts on a page: what things.sig says of its elements.
pub const Kind = enum(u8) { other, link, button, field, area, checkbox, radio, toggle, select, slider, file, picker, tab, item, summary, editable };
pub const Is = packed struct(u16) {
    /// A person sees it now, and a click would reach it.
    seen: bool = false,
    /// It has a place, but one has to scroll for it.
    away: bool = false,
    /// Something else lies over it.
    covered: bool = false,
    disabled: bool = false,
    checked: bool = false,
    focused: bool = false,
    required: bool = false,
    readonly: bool = false,
    /// Takes a password or a code; its value is never told.
    secret: bool = false,
    /// Takes the number of a card or an account, or sends such a form.
    money: bool = false,
    /// Sends its form.
    sends: bool = false,
    /// The name it gives itself is not what is written on it.
    misnamed: bool = false,
    /// Takes a code that is good once (then `secret` too).
    code: bool = false,
    _: u3 = 0,
};
pub const Thing = struct {
    n: u32,
    role: Kind,
    is: Is,
    /// In the window, in the units of the page.
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    name: []const u8,
    value: []const u8,
    /// What is written on it, when that is not its name.
    words: []const u8,
    /// Type of a field; choices of a select, one a line.
    kind: []const u8,
    choices: []const u8,
    /// Where a link leads, or where its form goes.
    to: []const u8,
};
/// What `act` can do. `words`: for type, set and choose the text, for check
/// "on" or "off", for key its name ("Enter", "ctrl+a").
pub const How = enum(u8) { click, double, right, hover, focus, type, set, choose, check, key, show };
/// done; gone: no such element any more; changed: it is no longer what it was
/// in the last list; hidden and covered: a person could not reach it (`by`:
/// what lies over it); secret and money: only with `agreed`; wrong: it does
/// not take that.
pub const Why = enum(u8) { done, gone, changed, hidden, covered, disabled, secret, money, wrong };

// Camera, microphone and sound: MEDIA.md says how they go together.
pub const MediaWhy = enum(u8) { given, denied, none, busy, off, stopped };
pub const Device = struct { camera: bool, id: []const u8, name: []const u8 };

/// From the app to the page.
pub const Down = union(enum(u8)) {
    /// Handles are ones that the page's process got when it was made.
    hello: struct { version: u32 = version, pixels: u64, half: u64, memory: u64, script_ms: u32, w: f32, h: f32, dpr: f32, dark: bool, still: bool },
    font: struct { family: []const u8, weight: f32, italic: bool, index: u32, role: Role, handle: u64, size: u64 },
    /// `cookies`: "a=b; c=d", those for the address that scripts may see
    /// (not HttpOnly). `kept`, `session`: what `Up.keep` gave last for the site of the address.
    load: struct { source: []const u8, address: []const u8, kept: []const u8 = "", session: []const u8 = "", cookies: []const u8 = "" },
    size: struct { w: f32, h: f32, dpr: f32 },
    theme: struct { dark: bool, still: bool },
    /// Whether anybody sees it; hidden pages draw nothing.
    seen: struct { on: bool },
    /// what: 0 move, 1 down, 2 up, 3 left the page.
    mouse: struct { what: u8, x: f32, y: f32, button: u8 = 0, count: u8 = 1, mods: Mods = .{} },
    wheel: struct { x: f32, y: f32, dx: f32, dy: f32, mods: Mods = .{} },
    /// `name` as KeyboardEvent.key has it, `code` as .code; `words`: what it types.
    key: struct { up: bool, name: []const u8, code: []const u8, mods: Mods = .{}, again: bool = false, words: []const u8 = "" },
    text: struct { words: []const u8 },
    paste: struct { words: []const u8 },
    copy: struct { cut: bool },
    focus: struct { on: bool },
    answer: struct { id: u32, status: u32, headers: []const u8, body: []const u8, why: []const u8 },
    /// Files that the person chose; the last one says so. No name: none.
    file: struct { name: []const u8, mime: []const u8, bytes: []const u8, last: bool },
    /// To a dialog.
    reply: struct { yes: bool, words: []const u8 },
    /// The app is done with this half of the shared memory.
    done: struct { half: u8 },
    /// Runs words of the app in the page.
    run: struct { source: []const u8 },
    ping: struct { n: u32 },
    /// Ends the script that runs now.
    stop: struct {},
    /// Asks what is on the page; `Up.things` answers.
    /// `most`: so many bytes of words at most.
    things: struct { id: u32, most: u32 = 400_000 },
    /// Does something with element `n` of the last list; `Up.did` answers.
    /// Key with `n` 0 goes to what has the focus. `agreed`: the person said
    /// yes to a password or a payment.
    act: struct { id: u32, n: u32, how: How, words: []const u8 = "", agreed: bool = false },
    /// To an `Up.copy` with an id: whether the person's clipboard has it now.
    copied: struct { id: u32, yes: bool },
    /// The person holds files over the page: 0 over, 1 gone again, 2 let go.
    /// Before a 2 each of them comes as `file`, with `last` false. The page
    /// answers with `Up.drag`.
    drag: struct { what: u8, x: f32, y: f32, mods: Mods = .{} },
    /// Looks for words and marks them; `Up.found` answers. step: 0 from what
    /// is shown now on, 1 the next, 2 the one before. No words: the end.
    find: struct { words: []const u8, step: u8 = 0 },
    /// Letters so many times as large; everything else stays as it is. (For
    /// all of the page larger: `size` with less width and height and more dpr.)
    letters: struct { k: f32 },
    /// Wants the page as a PDF; `Up.pdf` answers. In pixels, 96 an inch.
    print: struct { w: f32 = 794, h: f32 = 1123, margin: f32 = 38 },
    /// The cookies of the page are others now; as in `load`.
    cookies: struct { words: []const u8 },
    /// To an `Up.media_ask`. A stream of 0: not that kind. `memory`, `size`:
    /// the pictures of the camera, a handle of the page's process.
    media_given: struct { id: u32, why: MediaWhy, mic: u32, camera: u32, w: u32, h: u32, fps: u32, mic_name: []const u8, camera_name: []const u8, memory: u64, size: u64 },
    /// 48000 a second, one channel, 16 bit. `time`: of the first sample.
    media_sound: struct { stream: u32, time: u64, samples: []const u8 },
    media_picture: struct { stream: u32, slot: u8, time: u64 },
    /// The device is gone, or the person stopped it.
    media_ended: struct { stream: u32, why: MediaWhy },
    /// `items`: see Devices.
    media_devices: struct { id: u32, items: []const u8 },
    /// `on` false: not yet, nobody has clicked in the page, or it is over.
    /// `played`: frames heard since `sound_open`. `room`: frames it may send
    /// now. `late`: microseconds from writing to hearing.
    sound_need: struct { on: bool, played: u64, room: u32, late: u32 },
    /// An answer to an `Up.fetch` for `fetch` or `events`, bit by bit: this
    /// first, `answer_part` as often as bytes come, `answer_end` once. For an
    /// address that a script reads as it comes; `answer` stays good for all.
    answer_begin: struct { id: u32, status: u32, headers: []const u8, why: []const u8 },
    answer_part: struct { id: u32, bytes: []const u8 },
    /// `why`: empty, or why it broke off.
    answer_end: struct { id: u32, why: []const u8 },
    /// The WebSocket of an `Up.socket_open` stands.
    socket_opened: struct { id: u32, protocol: []const u8, extensions: []const u8 },
    /// Whole messages. `text`: it is UTF-8.
    socket_message: struct { id: u32, text: bool, bytes: []const u8 },
    /// So many more bytes of `socket_send` are on their way.
    socket_sent: struct { id: u32, bytes: u64 },
    /// Once for every `socket_open`, whatever came of it; the number is not
    /// used again. `code` and `reason` as the other side sent them, 1005 when
    /// it gave none, 1006 when it only broke off. `clean`: both sides said
    /// that they close. `why`: for the console, when it failed.
    socket_closed: struct { id: u32, code: u32, reason: []const u8, clean: bool, why: []const u8 },
    /// The document for an `Up.frame_fetch` of the kind `frame`: `url` where
    /// it was found in the end, `body` in UTF-8 as in `load`. `answer` with
    /// the status 0 says that there is none.
    framed: struct { id: u32, url: []const u8, status: u32, headers: []const u8, body: []const u8 },
    /// To an `Up.emoji`: 72 by 72 pixels, red, green, blue and alpha, not
    /// multiplied. Empty: there is none.
    emoji: struct { id: u32, px: []const u8 },
};

/// From the page to the app.
pub const Up = union(enum(u8)) {
    ready: struct { version: u32 = version },
    frame: struct { half: u8, w: u32, h: u32, stride: u32 },
    title: struct { words: []const u8 },
    console: struct { level: Level, words: []const u8 },
    go: struct { to: []const u8, how: Go, body: []const u8 },
    fetch: struct { id: u32, what: What, method: []const u8, url: []const u8, headers: []const u8, body: []const u8 },
    cancel: struct { id: u32 },
    cursor: struct { shape: Cursor },
    /// The page waits for a reply.
    dialog: struct { how: Dialog, words: []const u8, value: []const u8 },
    /// `id` 0: nobody waits. Otherwise a script waits for `Down.copied`.
    copy: struct { words: []const u8, id: u32 = 0 },
    download: struct { name: []const u8, mime: []const u8, bytes: []const u8 },
    pick: struct { many: bool, accept: []const u8 },
    /// Where the pages wants the box for typed words of other scripts.
    caret: struct { x: f32, y: f32, h: f32 },
    loaded: struct {},
    pong: struct { n: u32 },
    /// `cut`: the words were longer. `items`: see Things. `words`: what a person can read on the page, with
    /// [n] behind each element. `x`, `y`: how far it is scrolled; `tall`: its height.
    things: struct { id: u32, address: []const u8, title: []const u8, x: f32, y: f32, w: f32, h: f32, tall: f32, words: []const u8, items: []const u8, cut: bool = false },
    did: struct { id: u32, why: Why, by: u32 },
    /// All that a site stored (localStorage, or sessionStorage of this tab),
    /// up to 5 million characters. It takes the place of what was kept
    /// before; the next `load` of the site brings it back as it is. It comes
    /// a quarter of a second after a change, and before `go`.
    keep: struct { site: []const u8, session: bool, stored: []const u8 },
    /// Whether the page would take the files, or took them.
    drag: struct { takes: bool },
    /// at: 1 is the first; 0: there is none.
    found: struct { at: u32, count: u32 },
    /// Empty: it could not be made. Its pages are pictures.
    pdf: struct { bytes: []const u8 },
    /// A script called window.print().
    print: struct {},
    /// A script set document.cookie to these words ("a=b; path=/; ...").
    /// The app keeps the jar and sees what is allowed.
    cookie: struct { site: []const u8, words: []const u8 },
    /// getUserMedia. `w`, `h`, `fps`: what it would like, 0: no matter.
    media_ask: struct { id: u32, mic: bool, camera: bool, w: u32, h: u32, fps: u32, mic_id: []const u8, camera_id: []const u8 },
    /// The page waits no longer.
    media_drop: struct { id: u32 },
    /// A track was stopped.
    media_stop: struct { stream: u32 },
    /// Up to which time it has read; 4 times a second for each microphone.
    media_got: struct { stream: u32, time: u64 },
    /// The page is done with a picture's slot.
    picture_done: struct { stream: u32, slot: u8 },
    /// enumerateDevices
    media_list: struct { id: u32 },
    /// It wants to be heard. Twice does no harm.
    sound_open: struct {},
    /// 48000 a second, two channels in turn, 16 bit; whole frames.
    sound: struct { samples: []const u8 },
    sound_end: struct {},
    /// A WebSocket: ws: or wss:, with these protocols ("a, b"). Exactly one
    /// `Down.socket_closed` ends it.
    socket_open: struct { id: u32, url: []const u8, protocols: []const u8 },
    socket_send: struct { id: u32, text: bool, bytes: []const u8 },
    /// `code` 0: none was given. Also before it stands: then it is given up.
    socket_close: struct { id: u32, code: u32, reason: []const u8 },
    /// `fetch` and `socket_open` for a page inside of the page. They are not
    /// the page's own: what the asker may read is decided between `url` and
    /// `from`, the address of the document that asks; "null": it has no
    /// origin, gets no cookies and only what is open to everybody.
    frame_fetch: struct { id: u32, what: What, from: []const u8, method: []const u8, url: []const u8, headers: []const u8, body: []const u8 },
    frame_socket: struct { id: u32, from: []const u8, url: []const u8, protocols: []const u8 },
    /// Only on a Mac: a picture of this emoji, please (code points in UTF-8).
    /// The page waits for it, so the app's side answers on its own.
    emoji: struct { id: u32, words: []const u8 },
};

/// Reads `Up.things.items`.
pub const Things = struct {
    b: []const u8,
    pub fn next(l: *Things) ?Thing {
        if (l.b.len == 0) return null;
        return read(Thing, l.b, &l.b) catch {
            l.b = "";
            return null;
        };
    }
};

/// Reads `Down.media_devices.items`.
pub const Devices = struct {
    b: []const u8,
    pub fn next(l: *Devices) ?Device {
        if (l.b.len == 0) return null;
        return read(Device, l.b, &l.b) catch {
            l.b = "";
            return null;
        };
    }
};

// ── Frames ──────────────────────────────────────────────────────────────────

fn sizeOf(x: anytype) usize {
    return switch (@typeInfo(@TypeOf(x))) {
        .pointer => 4 + x.len,
        .bool => 1,
        else => @sizeOf(@TypeOf(x)),
    };
}
/// Bytes that the fields of a struct take.
pub fn room(x: anytype) usize {
    var n: usize = 0;
    inline for (@typeInfo(@TypeOf(x)).@"struct".field_names) |f| n += sizeOf(@field(x, f));
    return n;
}
pub fn length(m: anytype) usize {
    switch (m) {
        inline else => |x| return 5 + room(x),
    }
}
/// Writes the fields of a struct; `out` has `room(x)` bytes.
pub fn write(x: anytype, out: []u8) void {
    var i: usize = 0;
    inline for (@typeInfo(@TypeOf(x)).@"struct".field_names) |f| {
        const v = @field(x, f);
        const T = @TypeOf(v);
        if (T == []const u8) {
            std.mem.writeInt(u32, out[i..][0..4], @intCast(v.len), .little);
            @memcpy(out[i + 4 ..][0..v.len], v);
        } else if (T == bool) out[i] = @intFromBool(v) else @memcpy(out[i..][0..@sizeOf(T)], std.mem.asBytes(&v));
        i += sizeOf(v);
    }
}
fn read(comptime P: type, b: []const u8, rest: *[]const u8) error{Garbled}!P {
    var o: P = undefined;
    var i: usize = 0;
    const s = @typeInfo(P).@"struct";
    inline for (s.field_names, s.field_types) |f, F| {
        if (F == []const u8) {
            if (b.len - i < 4) return error.Garbled;
            const n = std.mem.readInt(u32, b[i..][0..4], .little);
            i += 4;
            if (b.len - i < n) return error.Garbled;
            @field(o, f) = b[i..][0..n];
            i += n;
            continue;
        }
        const n = if (F == bool) 1 else @sizeOf(F);
        if (b.len - i < n) return error.Garbled;
        if (F == bool) {
            @field(o, f) = b[i] != 0;
        } else if (@typeInfo(F) == .@"enum") {
            if (b[i] >= @typeInfo(F).@"enum".field_names.len) return error.Garbled;
            @field(o, f) = @enumFromInt(b[i]);
        } else @memcpy(std.mem.asBytes(&@field(o, f)), b[i..][0..n]);
        i += n;
    }
    rest.* = b[i..];
    return o;
}
/// `out` has `length(m)` bytes.
pub fn encode(m: anytype, out: []u8) void {
    std.mem.writeInt(u32, out[0..4], @intCast(out.len - 4), .little);
    out[4] = @intFromEnum(m);
    switch (m) {
        inline else => |x| write(x, out[5..]),
    }
}
/// What stands in one frame, without its length. Texts are slices of it.
/// Whatever the other side sends, this only fails.
pub fn decode(comptime T: type, b: []const u8) error{Garbled}!T {
    if (b.len == 0) return error.Garbled;
    const u = @typeInfo(T).@"union";
    inline for (u.field_names, u.field_types, 0..) |name, P, k| if (b[0] == k) {
        var rest: []const u8 = "";
        return @unionInit(T, name, try read(P, b[1..], &rest));
    };
    return error.Garbled;
}

// ── The system ──────────────────────────────────────────────────────────────

pub const Handle = *anyopaque;
/// How the system calls the code of a thread.
pub const call: std.builtin.CallingConvention = if (windows) .winapi else .c;
const Win = struct {
    pub extern "kernel32" fn AcquireSRWLockExclusive(*?*anyopaque) callconv(.winapi) void;
    pub extern "kernel32" fn ReleaseSRWLockExclusive(*?*anyopaque) callconv(.winapi) void;
    pub extern "kernel32" fn CreateEventW(?*anyopaque, c_int, c_int, ?*anyopaque) callconv(.winapi) ?Handle;
    pub extern "kernel32" fn SetEvent(Handle) callconv(.winapi) c_int;
    pub extern "kernel32" fn WaitForSingleObject(Handle, u32) callconv(.winapi) u32;
    pub extern "kernel32" fn CreateThread(?*anyopaque, usize, *const fn (?*anyopaque) callconv(.winapi) u32, ?*anyopaque, u32, ?*u32) callconv(.winapi) ?Handle;
    pub extern "kernel32" fn CloseHandle(Handle) callconv(.winapi) c_int;
    pub extern "kernel32" fn ReadFile(Handle, [*]u8, u32, *u32, ?*anyopaque) callconv(.winapi) c_int;
    pub extern "kernel32" fn WriteFile(Handle, [*]const u8, u32, *u32, ?*anyopaque) callconv(.winapi) c_int;
    pub extern "kernel32" fn VirtualAlloc(?*anyopaque, usize, u32, u32) callconv(.winapi) ?[*]u8;
    pub extern "kernel32" fn VirtualFree(?*anyopaque, usize, u32) callconv(.winapi) c_int;
    pub extern "kernel32" fn MapViewOfFile(Handle, u32, u32, u32, usize) callconv(.winapi) ?[*]u8;
    pub extern "kernel32" fn UnmapViewOfFile(*const anyopaque) callconv(.winapi) c_int;
    pub extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
    pub extern "kernel32" fn ResetEvent(Handle) callconv(.winapi) c_int;
};
pub const mac = if (windows) void else @import("wire_mac.sig");
const sys = if (windows) Win else mac;
pub const AcquireSRWLockExclusive = sys.AcquireSRWLockExclusive;
pub const ReleaseSRWLockExclusive = sys.ReleaseSRWLockExclusive;
pub const CreateEventW = sys.CreateEventW;
pub const SetEvent = sys.SetEvent;
pub const WaitForSingleObject = sys.WaitForSingleObject;
pub const CreateThread = sys.CreateThread;
pub const CloseHandle = sys.CloseHandle;
pub const ReadFile = sys.ReadFile;
pub const WriteFile = sys.WriteFile;
pub const VirtualAlloc = sys.VirtualAlloc;
pub const VirtualFree = sys.VirtualFree;
pub const GetTickCount64 = sys.GetTickCount64;
pub const ResetEvent = sys.ResetEvent;

/// Shared memory or a file as bytes; null: it can not be.
pub fn view(h: Handle, size: usize, writes: bool) ?[*]u8 {
    if (!windows) return mac.view(h, size, writes);
    return Win.MapViewOfFile(h, if (writes) 2 else 4, 0, 0, 0);
}
pub fn unview(p: [*]const u8, size: usize) void {
    if (!windows) return mac.unview(p, size);
    _ = Win.UnmapViewOfFile(p);
}

/// Frames one thread puts in and another takes out, all at once.
pub const Queue = struct {
    lock: ?*anyopaque = null,
    /// Set while something is in it, or the end came.
    there: ?Handle = null,
    /// Set when there is room again.
    room: ?Handle = null,
    halves: [2]Half = .{ .{}, .{} },
    in: u1 = 0,
    ended: bool = false,

    const Half = struct { base: ?[*]u8 = null, used: usize = 0, committed: usize = 0 };
    const size = 2 * max_message;

    pub fn init(q: *Queue) error{OutOfMemory}!void {
        q.* = .{};
        q.there = CreateEventW(null, 1, 0, null) orelse return error.OutOfMemory;
        q.room = CreateEventW(null, 1, 1, null) orelse return error.OutOfMemory;
        for (&q.halves) |*h| h.base = VirtualAlloc(null, size, 0x2000, 1) orelse return error.OutOfMemory;
    }
    pub fn deinit(q: *Queue) void {
        for (&q.halves) |*h| if (h.base) |b| {
            _ = VirtualFree(b, 0, 0x8000);
        };
        for ([_]?Handle{ q.there, q.room }) |h| if (h) |x| {
            _ = CloseHandle(x);
        };
        q.* = .{};
    }
    fn need(h: *Half, n: usize) bool {
        if (n <= h.committed) return true;
        const to = std.mem.alignForward(usize, n, 1 << 16);
        if (to > size or VirtualAlloc(h.base.? + h.committed, to - h.committed, 0x1000, 4) == null) return false;
        h.committed = to;
        return true;
    }
    /// Room for `n` bytes at the end; null: there is none. `commit` or
    /// `drop` must follow.
    fn open(q: *Queue, n: usize) ?[]u8 {
        AcquireSRWLockExclusive(&q.lock);
        const h = &q.halves[q.in];
        if (q.ended or (h.used > 0 and h.used + n > max_message) or !need(h, h.used + n)) {
            ReleaseSRWLockExclusive(&q.lock);
            return null;
        }
        return h.base.?[h.used..][0..n];
    }
    fn commit(q: *Queue, n: usize) void {
        q.halves[q.in].used += n;
        _ = SetEvent(q.there.?);
        ReleaseSRWLockExclusive(&q.lock);
    }
    pub fn put(q: *Queue, m: anytype) bool {
        const n = length(m);
        const to = q.open(n) orelse return false;
        encode(m, to);
        q.commit(n);
        return true;
    }
    /// Bytes as they come; waits while the other side is far behind.
    pub fn putBytes(q: *Queue, b: []const u8) bool {
        while (true) {
            if (q.open(b.len)) |to| {
                @memcpy(to, b);
                q.commit(b.len);
                return true;
            }
            if (q.ended) return false;
            _ = ResetEvent(q.room.?);
            _ = WaitForSingleObject(q.room.?, 100);
        }
    }
    /// All that is there; good until the next call. Whole frames only when
    /// whole frames were put.
    pub fn take(q: *Queue) []const u8 {
        AcquireSRWLockExclusive(&q.lock);
        defer ReleaseSRWLockExclusive(&q.lock);
        const o = &q.halves[q.in];
        q.in ^= 1;
        const h = &q.halves[q.in];
        h.used = 0;
        // Memory of something large is given back.
        if (h.committed > 8 << 20) {
            _ = VirtualFree(h.base, h.committed, 0x4000);
            h.committed = 0;
        }
        if (!q.ended) _ = ResetEvent(q.there.?);
        _ = SetEvent(q.room.?);
        return o.base.?[0..o.used];
    }
    pub fn end(q: *Queue) void {
        AcquireSRWLockExclusive(&q.lock);
        defer ReleaseSRWLockExclusive(&q.lock);
        q.ended = true;
        _ = SetEvent(q.there.?);
        _ = SetEvent(q.room.?);
    }
};

pub fn writeAll(h: Handle, b0: []const u8) bool {
    var b = b0;
    while (b.len > 0) {
        var n: u32 = 0;
        if (WriteFile(h, b.ptr, @intCast(@min(b.len, 1 << 20)), &n, null) == 0 or n == 0) return false;
        b = b[n..];
    }
    return true;
}
pub fn readAll(h: Handle, b0: []u8) bool {
    var b = b0;
    while (b.len > 0) {
        var n: u32 = 0;
        if (ReadFile(h, b.ptr, @intCast(@min(b.len, 1 << 20)), &n, null) == 0) return false;
        b = b[n..];
    }
    return true;
}
/// Takes a frame (without its length) for itself; false: not this one.
pub const Taker = struct { ctx: ?*anyopaque, f: *const fn (ctx: ?*anyopaque, b: []const u8) bool };
/// Reads one frame from a pipe into the queue. True: it is there; false:
/// `t` took it; null: the end.
pub fn pull(h: Handle, q: *Queue, t: ?Taker) ?bool {
    var head: [5]u8 = undefined;
    if (!readAll(h, &head)) return null;
    const n = std.mem.readInt(u32, head[0..4], .little);
    if (n == 0 or n > max_message - 4) return null;
    // The body goes into the half that is not being read, so the lock is
    // held only for the copy: large bodies are read in pieces beforehand.
    const body = @as(usize, n) - 1;
    if (body <= small) {
        var b: [small + 5]u8 = undefined;
        b[0..5].* = head;
        if (!readAll(h, b[5..][0..body])) return null;
        if (t) |x| if (x.f(x.ctx, b[4..][0 .. 1 + body])) return false;
        return if (q.putBytes(b[0 .. 5 + body])) true else null;
    }
    const m = VirtualAlloc(null, body + 5, 0x3000, 4) orelse return null;
    defer _ = VirtualFree(m, 0, 0x8000);
    m[0..5].* = head;
    if (!readAll(h, m[5 .. 5 + body])) return null;
    if (t) |x| if (x.f(x.ctx, m[4 .. 5 + body])) return false;
    return if (q.putBytes(m[0 .. 5 + body])) true else null;
}
const small = 32 << 10;

/// The frames in a row of them.
pub const Frames = struct {
    b: []const u8,
    i: usize = 0,
    pub fn next(f: *Frames) ?[]const u8 {
        if (f.b.len - f.i < 4) return null;
        const n = std.mem.readInt(u32, f.b[f.i..][0..4], .little);
        if (f.b.len - f.i - 4 < n) return null;
        defer f.i += 4 + n;
        return f.b[f.i + 4 ..][0..n];
    }
};

test "frames" {
    const list = [_]Down{
        .{ .load = .{ .source = "<p>hi", .address = "about:blank" } },
        .{ .mouse = .{ .what = 1, .x = 3.5, .y = -2, .mods = .{ .shift = true } } },
        .{ .stop = .{} },
        .{ .copied = .{ .id = 3, .yes = true } },
        .{ .drag = .{ .what = 2, .x = 1, .y = 2 } },
        .{ .find = .{ .words = "x", .step = 1 } },
        .{ .act = .{ .id = 4, .n = 7, .how = .set, .words = "Ann" } },
        .{ .font = .{ .family = "arial", .weight = 700, .italic = true, .index = 0, .role = .emoji, .handle = 0x1234, .size = 9 } },
        .{ .media_given = .{ .id = 2, .why = .given, .mic = 5, .camera = 6, .w = 640, .h = 480, .fps = 30, .mic_name = "Mic", .camera_name = "", .memory = 0x99, .size = 3 << 20 } },
        .{ .media_sound = .{ .stream = 5, .time = 1 << 40, .samples = "abcd" } },
        .{ .sound_need = .{ .on = true, .played = 480, .room = 4800, .late = 9000 } },
        .{ .framed = .{ .id = 9, .url = "https://a.test/", .status = 200, .headers = "", .body = "<p>" } },
        .{ .answer_begin = .{ .id = 7, .status = 200, .headers = "a: b\r\n", .why = "" } },
        .{ .answer_part = .{ .id = 7, .bytes = "xyz" } },
        .{ .answer_end = .{ .id = 7, .why = "" } },
        .{ .socket_opened = .{ .id = 8, .protocol = "chat", .extensions = "" } },
        .{ .socket_message = .{ .id = 8, .text = true, .bytes = "hi" } },
        .{ .socket_sent = .{ .id = 8, .bytes = 1 << 33 } },
        .{ .socket_closed = .{ .id = 8, .code = 1000, .reason = "bye", .clean = true, .why = "" } },
    };
    var b: [1000]u8 = undefined;
    var n: usize = 0;
    for (list) |m| {
        const l = length(m);
        encode(m, b[n..][0..l]);
        n += l;
    }
    var f = Frames{ .b = b[0..n] };
    for (list) |m| try std.testing.expectEqualDeep(m, try decode(Down, f.next().?));
    try std.testing.expect(f.next() == null);
    // Whatever is cut off or wrong only fails.
    for (0..n) |k| for (0..k) |j| {
        _ = decode(Down, b[j..k]) catch continue;
    };
    try std.testing.expectError(error.Garbled, decode(Down, &.{ 99, 3 }));

    const one = Thing{ .n = 3, .role = .field, .is = .{ .seen = true, .secret = true }, .x = 1, .y = 2, .w = 3, .h = 4, .name = "Password", .value = "", .words = "", .kind = "password", .choices = "", .to = "" };
    write(one, b[0..room(one)]);
    write(one, b[room(one)..][0..room(one)]);
    var l = Things{ .b = b[0 .. 2 * room(one)] };
    for (0..2) |_| try std.testing.expectEqualDeep(one, l.next().?);
    try std.testing.expect(l.next() == null);
    const eye = Device{ .camera = true, .id = "x1", .name = "Eye" };
    write(eye, b[0..room(eye)]);
    var d = Devices{ .b = b[0..room(eye)] };
    try std.testing.expectEqualDeep(eye, d.next().?);
    try std.testing.expect(d.next() == null);
}

test "queue, threads and events" {
    const S = struct {
        var q: Queue = .{};
        var bell: ?Handle = null;
        fn run(_: ?*anyopaque) callconv(call) u32 {
            for (0..1000) |i| if (!q.put(Down{ .ping = .{ .n = @intCast(i) } })) return 1;
            _ = SetEvent(bell.?);
            return 0;
        }
    };
    try S.q.init();
    defer S.q.deinit();
    S.bell = CreateEventW(null, 0, 0, null) orelse return error.OutOfMemory;
    defer _ = CloseHandle(S.bell.?);
    try std.testing.expectEqual(258, WaitForSingleObject(S.bell.?, 1));
    const t = CreateThread(null, 1 << 20, S.run, null, 0, null) orelse return error.OutOfMemory;
    var n: u32 = 0;
    while (n < 1000) {
        try std.testing.expectEqual(0, WaitForSingleObject(S.q.there.?, 5000));
        var f = Frames{ .b = S.q.take() };
        while (f.next()) |b| : (n += 1) try std.testing.expectEqual(n, (try decode(Down, b)).ping.n);
    }
    try std.testing.expectEqual(0, WaitForSingleObject(S.bell.?, 5000));
    // (it was taken by the one who waited)
    try std.testing.expectEqual(258, WaitForSingleObject(S.bell.?, 0));
    try std.testing.expectEqual(0, WaitForSingleObject(t, 5000));
    try std.testing.expect(CloseHandle(t) != 0);
    // Memory that was given back is there again, and empty.
    const m = VirtualAlloc(null, 9 << 20, 0x2000, 1) orelse return error.OutOfMemory;
    defer _ = VirtualFree(m, 0, 0x8000);
    try std.testing.expect(VirtualAlloc(m, 9 << 20, 0x1000, 4) != null);
    m[5 << 20] = 7;
    try std.testing.expect(VirtualFree(m, 9 << 20, 0x4000) != 0);
    try std.testing.expect(VirtualAlloc(m, 9 << 20, 0x1000, 4) != null);
    try std.testing.expectEqual(0, m[5 << 20]);
}
