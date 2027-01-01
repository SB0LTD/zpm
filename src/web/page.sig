//! A page: its document, scripts, looks and pixels, and what happens to it.
//! It asks the outside (the app, by way of the process it runs in) for
//! everything that is not in it.
const std = @import("std");
const mac = @import("builtin").os.tag == .macos;
const js = @import("js");
const v = @import("vector");
const png = @import("png_decode");
const picture = @import("picture");
const svg = @import("svg");
const dom = @import("dom.sig");
const html = @import("html.sig");
const css = @import("css.sig");
const st = @import("style.sig");
const cascade = @import("cascade.sig");
const text = @import("text.sig");
const boxes = @import("boxes.sig");
const lines = @import("lines.sig");
const layout = @import("layout.sig");
const paint = @import("paint.sig");
const forms = @import("forms.sig");
const url = @import("url.sig");
const gif = @import("gif.sig");
const woff = @import("woff.sig");
const search = @import("search.sig");
const pdf = @import("pdf.sig");
const tape = @import("tape.sig");
const bind = @import("bind.sig");
const drawing = @import("drawing.sig");
const sound = @import("sound.sig");
pub const Media = @import("media.sig").Media;
const Node = dom.Node;
const Box = boxes.Box;
const Value = js.Value;
const Object = js.Object;
const Arena = js.heap.Arena;
const Error = js.Error;
const Oom = boxes.Oom;

pub const Level = enum(u8) { debug, log, info, warn, @"error" };
pub const Go = enum(u8) { here, new, download, post, reload };
/// `frame`: a document for an <iframe>; its body in UTF-8, as for `load`, and
/// `Answer.url` where it was found in the end.
/// `events`: a stream of events that may never end; it is answered in parts.
pub const What = enum(u8) { fetch, script, style, picture, font, media, events, frame };
pub const Dialog = enum(u8) { alert, confirm, prompt };
pub const Request = struct { id: u32, what: What, url: []const u8, method: []const u8 = "GET", headers: []const u8 = "", body: []const u8 = "" };
pub const Mods = packed struct(u8) { ctrl: bool = false, shift: bool = false, alt: bool = false, meta: bool = false, _: u4 = 0 };

/// What a page wants of sound, the microphone and the camera.
pub const MediaCall = union(enum) {
    /// It wants to be heard: `heard` tells whether it is. Its samples come
    /// from `Page.sound.?.mix`, which another thread may call.
    open,
    close,
    /// `mediaGiven` answers. `w`, `h`, `fps`: what it would like; 0: no matter.
    ask: struct { id: u32, mic: bool, camera: bool, w: u32, h: u32, fps: u32, mic_id: []const u8, camera_id: []const u8 },
    /// It waits no longer for an answer.
    drop: u32,
    stop: u32,
    /// `mediaDevices` answers.
    list: u32,
};
pub const MediaWhy = enum(u8) { given, denied, none, busy, off, stopped };
/// A stream of 0: not that kind.
pub const Given = struct { id: u32, why: MediaWhy = .given, mic: u32 = 0, camera: u32 = 0, w: u32 = 0, h: u32 = 0, fps: u32 = 0, mic_name: []const u8 = "", camera_name: []const u8 = "" };
pub const Device = struct { camera: bool, id: []const u8, name: []const u8 };

/// What a page wants of a WebSocket. The one outside answers with
/// `Page.socketNews`, for every `open` in the end with `closed`.
pub const SocketCall = union(enum) {
    /// `protocols`: "a, b".
    open: struct { id: u32, url: []const u8, protocols: []const u8 },
    send: struct { id: u32, text: bool, bytes: []const u8 },
    /// `code` 0: none was given.
    close: struct { id: u32, code: u32, reason: []const u8 },
};
pub const SocketNews = union(enum) {
    opened: struct { protocol: []const u8, extensions: []const u8 },
    message: struct { text: bool, bytes: []const u8 },
    /// So many bytes of what was sent are on their way.
    sent: u64,
    /// `why`: words for the console when it failed.
    closed: struct { code: u32, reason: []const u8, clean: bool, why: []const u8 },
};
/// An answer that comes bit by bit.
pub const Part = union(enum) {
    begin: struct { status: u32, headers: []const u8, why: []const u8 },
    bytes: []const u8,
    /// Not empty: it broke off, because of this.
    end: []const u8,
};
const worker = @import("worker.sig");
const Worker = worker.Worker;
const Frame = @import("frame.sig").Frame;

/// What a page inside of the page wants. It is not the page's own: whether it
/// may read what comes is a matter between the address and `from`, the address
/// of the document that asks ("null": one of no origin, which gets nothing
/// that is not for everybody, and no cookies).
pub const FrameCall = union(enum) {
    /// Answered like `Outside.fetch`.
    fetch: struct { from: []const u8, r: Request },
    /// From then on like any other socket.
    socket: struct { from: []const u8, id: u32, url: []const u8, protocols: []const u8 },
};

pub const Outside = struct {
    ctx: ?*anyopaque = null,
    console: *const fn (ctx: ?*anyopaque, level: Level, words: []const u8) void,
    title: *const fn (ctx: ?*anyopaque, words: []const u8) void,
    go: *const fn (ctx: ?*anyopaque, to: []const u8, how: Go, body: []const u8) void,
    fetch: *const fn (ctx: ?*anyopaque, r: Request) void,
    cancel: *const fn (ctx: ?*anyopaque, id: u32) void,
    cursor: *const fn (ctx: ?*anyopaque, c: st.Cursor) void,
    /// Waits for the person. null: cancelled.
    dialog: *const fn (ctx: ?*anyopaque, how: Dialog, words: []const u8, value: []const u8, out: []u8) ?[]const u8,
    /// `id` 0: nobody waits; otherwise `copied` says whether it was done.
    copy: *const fn (ctx: ?*anyopaque, id: u32, words: []const u8) void,
    download: *const fn (ctx: ?*anyopaque, name: []const u8, mime: []const u8, bytes: []const u8) void,
    /// The person shall choose files for a field; `chosen` takes them.
    pick: *const fn (ctx: ?*anyopaque, many: bool, accept: []const u8) void,
    /// What a site stored, all of it: to be given back with `restore`.
    /// `session`: only for as long as the tab is there.
    keep: *const fn (ctx: ?*anyopaque, site: []const u8, session: bool, stored: []const u8) void,
    /// A script set document.cookie; the words as they are.
    cookie: *const fn (ctx: ?*anyopaque, site: []const u8, words: []const u8) void,
    /// A script wants the page printed.
    print: *const fn (ctx: ?*anyopaque) void,
    /// Milliseconds: since 1970, and of a clock that only goes on.
    wall: *const fn (ctx: ?*anyopaque) f64,
    mono: *const fn (ctx: ?*anyopaque) f64,
    random: *const fn (ctx: ?*anyopaque) u64,
    offset: *const fn (ctx: ?*anyopaque, ms: f64) i32,
    /// The app wants the scripts to end now.
    stopping: *const fn (ctx: ?*anyopaque) bool,
    /// null: there is no sound, no microphone and no camera.
    media: ?*const fn (ctx: ?*anyopaque, c: MediaCall) void = null,
    /// null: there are no WebSockets.
    socket: ?*const fn (ctx: ?*anyopaque, c: SocketCall) void = null,
    /// Gives threads to workers; null: they run within `Page.step`.
    worker: ?*const fn (ctx: ?*anyopaque, w: *Worker, c: worker.Call) bool = null,
    /// Said on the thread of a worker: `Page.step` has something to do.
    news: ?*const fn (ctx: ?*anyopaque) void = null,
    /// null: a page inside of the page has only what stands in its attributes.
    frame: ?*const fn (ctx: ?*anyopaque, c: FrameCall) void = null,
};
pub const Options = struct {
    memory: usize = 512 << 20,
    script_ms: f64 = 5000,
    w: f32 = 800,
    h: f32 = 600,
    dpr: f32 = 1,
    dark: bool = false,
    still: bool = false,
    /// How large letters are; everything else stays.
    letters: f32 = 1,
};

/// Functions of web.js that the engine calls.
pub const Hook = enum { classes, svgs, HTMLElement, HTMLUnknownElement, SVGElement, MathMLElement, Text, Comment, DocumentType, DocumentFragment, ShadowRoot, HTMLDocument, change, mouse, wheel, key, input, changed, both, focus, simple, click, submit, moved, @"error", rejected, resized, look, watching, blob, files, paste, copy, copied, stored, drop, cookies, toHash, loads, given, gone, devices, film, heard, rang, pressed, letter, worker };

const Timer = struct { id: u32, due: f64, every: f64, f: Value, depth: u8 };
const Raf = struct { id: u32, f: Value };
/// Something asked of the outside.
const Want = struct { id: u32, for_: union(enum) { free, call: Value, script: *Node, style: u32, picture: u32, font: u32, module: u32,
    /// Something a worker asked for, by its number there.
    worker: struct { w: u32, theirs: u32, parts: bool },
    /// The same for a page inside; `theirs` 0: its document.
    frame: struct { f: u32, theirs: u32, parts: bool } } };
/// A WebSocket; `f` hears of it, or a worker does.
const Socket = struct { id: u32 = 0, f: Value = Value.undef, w: u32 = 0, fr: u32 = 0, theirs: u32 = 0 };
const Text = struct { url: []const u8, words: []const u8 = "", state: enum { loading, ready, failed } = .loading, media: []const u8 = "" };
const Pic = struct { url: []const u8, m: Media = .{},
    /// It lies in the window; how often it was asked for anew.
    near: bool = false, tries: u8 = 0 };
/// As many pictures are asked for at a time.
const pictures_at_once = 8;
const Font = struct { url: []const u8, family: []const u8, state: enum { away, loading, done } = .away, weight: f32, italic: bool, id: usize };
const Module = struct { url: []const u8, obj: Value = Value.undef, state: enum { loading, ready, failed } = .loading, lang: js.Lang = .js, joined: bool = false, line: u32 = 1,
    /// Asked for by TypeScript or JSX, which leave the ending away.
    guess: bool = false, tries: u8 = 0 };
const Script = struct { node: *Node, how: enum { now, later, any, module }, state: enum { waiting, ready, failed } = .waiting, src: []const u8 = "", name: []const u8 = "", mod: u32 = 0, lang: js.Lang = .js };
const Entry = struct { from: []const u8, to: []const u8 };
pub const Spot = struct { n: ?*Node = null, at: u32 = 0 };
const Popup = struct { n: *Node, r: boxes.Rect, scroll: f32 = 0, hot: ?u32 = null, count: u32, row: f32 };
/// A camera that is on.
const Eye = struct { id: u32 = 0, m: Media = .{}, room: []u8 = &.{}, dark: bool = false };
const Smooth = struct { n: ?*Node, from: [2]f32, to: [2]f32, t0: f64 };

pub const Page = struct {
    out: Outside,
    opt: Options = .{},
    vm: js.Vm = undefined,
    doc: dom.Doc = undefined,
    cas: cascade.Cascade = undefined,
    text: text.Text = .{},
    /// Lives as long as the page; as long as a layout; as long as a frame.
    mem: Arena = .{},
    box_mem: Arena = .{},
    told_deep: bool = false,
    last_number: u32 = 0,
    paint_mem: Arena = .{},
    /// For work that is over at once.
    work: Arena = .{},
    text_mem: Arena = .{},
    lay: layout.Layout = undefined,
    paint: paint.Paint = undefined,
    root: ?*Box = null,

    url: []const u8 = "about:blank",
    base: []const u8 = "about:blank",
    parser: ?*html.Parser = null,
    parser_space: html.Parser = undefined,
    /// A script that the parser waits for.
    blocked: ?*Node = null,
    parsed: bool = false,
    ready: u8 = 0,
    loaded: bool = false,
    dead: bool = false,
    js: [@typeInfo(Hook).@"enum".field_names.len]Value = @splat(Value.undef),
    protos: std.EnumArray(ProtoOf, ?*Object) = .initFill(null),
    /// What elements were ever named, see bind.note.
    named_ids: ?*Object = null,
    depth: u32 = 0,
    deadline: f64 = 0,
    script: ?*Node = null,
    style_proto: ?*Object = null,
    /// Somebody watches the tree.
    observed: bool = false,
    told_of: [8][]const u8 = undefined,
    n_told: usize = 0,
    rewritten: bool = false,

    timers: js.heap.List(Timer) = .{},
    /// Stands for the pictures that are not asked for yet.
    later: Media = .{},
    /// Pictures whose turn has not come.
    held: js.heap.List(u32) = .{},
    told_slow: bool = false,
    rafs: js.heap.List(Raf) = .{},
    /// (the ones that run now)
    raf_now: js.heap.List(Raf) = .{},
    wants: js.heap.List(Want) = .{},
    sockets: js.heap.List(Socket) = .{},
    workers: js.heap.List(*Worker) = .{},
    /// This page is itself what a worker runs in.
    boss: ?*Worker = null,
    /// Pages inside of this one, and what this one is itself inside of.
    frames: js.heap.List(*Frame) = .{},
    outer: ?*Frame = null,
    /// The one the mouse is over, is held in, that waits for files.
    frame_at: ?*Frame = null,
    held_in: ?*Frame = null,
    pick_in: ?*Frame = null,
    /// The wheel moved something.
    rolled: bool = false,
    texts: js.heap.List(Text) = .{},
    pics: js.heap.List(*Pic) = .{},
    fonts: js.heap.List(Font) = .{},
    own_fonts: usize = 0,
    mods: js.heap.List(Module) = .{},
    scripts: js.heap.List(Script) = .{},
    imports: js.heap.List(Entry) = .{},
    pixels: js.heap.List([]u8) = .{},
    next_id: u32 = 1,
    /// Whose storage it is; empty: nobody's, nothing is kept.
    site: []const u8 = "",
    /// Storage of the site and of the tab, for the start of a page.
    given: [2][]const u8 = @splat(""),
    /// The cookies that scripts may see, for the start of a page: "a=b; c=d".
    jar: []const u8 = "",
    /// When it goes outside.
    keep_at: [2]f64 = @splat(std.math.inf(f64)),
    custom: bool = false,

    now: f64 = 0,
    first_wait: f64 = 0,
    painted: bool = false,
    unsettled: bool = true,
    scrolled: bool = false,
    looked: bool = false,
    scroll: [2]f32 = .{ 0, 0 },
    smooth: ?Smooth = null,
    title: [512]u8 = undefined,
    title_n: usize = std.math.maxInt(usize),
    cursor: st.Cursor = .auto,
    has_focus: bool = true,

    // Input
    mouse_at: [2]f32 = .{ -1, -1 },
    buttons: u8 = 0,
    over: ?*Node = null,
    down: ?*Node = null,
    capture: ?*Node = null,
    dragged: ?*Node = null,
    press: union(enum) { none, field: *Node, words, range: *Node, bar: struct { n: ?*Node, axis: u1, grab: f32 } } = .none,
    popup: ?Popup = null,
    bubble: ?struct { n: *Node, words: [200]u8, len: usize, until: f64 } = null,
    /// What a field held when it got the focus.
    was: Value = Value.undef,
    typed: bool = false,
    marked: [2]Spot = .{ .{}, .{} },
    undo: js.heap.List(struct { n: *Node, s: Value, at: u32 }) = .{},
    blink: f64 = 0,
    picking: ?*Node = null,
    canvas_edges: []v.Edge = &.{},
    names: js.heap.List([]const u8) = .{},
    told: bool = false,
    timer_depth: u8 = 0,
    moved_under: bool = false,
    born: f64 = 0,
    eat_up: bool = false,
    /// Words that are looked for (search.sig), and which of them is shown.
    seek: [200]u32 = @splat(0),
    seek_n: u32 = 0,
    seek_at: u32 = 0,
    seek_shown: bool = false,
    printing: bool = false,
    typing: bool = false,
    last_typed: f64 = 0,

    /// Made when a script first wants it; it stays for the next pages.
    sound: ?*sound.Mixer = null,
    sound_on: bool = false,
    /// When something was last to be heard.
    sound_at: f64 = 0,
    /// Collections after which the mixer was tidied.
    swept: u32 = 0,
    ask_id: u32 = 0,
    eyes: [4]Eye = @splat(.{}),

    pub const ProtoOf = enum { text, comment, doctype, fragment, shadow, document, element, unknown, svg, math, other };

    pub fn init(p: *Page, o: Options, out: Outside) error{ OutOfMemory, Broken }!void {
        p.* = .{ .out = out, .opt = o };
        p.mem.region = try js.heap.Region.reserve(1 << 30);
        p.box_mem.region = try js.heap.Region.reserve(1 << 30);
        p.paint_mem.region = try js.heap.Region.reserve(2 << 30);
        p.work.region = try js.heap.Region.reserve(2 << 30);
        p.text_mem.region = try js.heap.Region.reserve(16 << 20);
        try p.text.init(&p.text_mem);
        p.paint = .{ .a = &p.paint_mem, .text = &p.text, .l = &p.lay, .ctx = p };
        try p.paint.init(&p.text_mem);
        try p.start();
    }
    pub fn deinit(p: *Page) void {
        p.endFrames();
        p.endWorkers();
        p.endSockets();
        p.vm.deinit();
        if (p.sound) |m| m.destroy();
        for ([_]*Arena{ &p.mem, &p.box_mem, &p.paint_mem, &p.work, &p.text_mem, &p.text.pixels, &p.cas.arenas[0], &p.cas.arenas[1], &p.cas.tick_mem, &p.cas.sheets.a, &p.cas.sheets.before }) |a| a.region.release();
    }
    fn start(p: *Page) error{ OutOfMemory, Broken }!void {
        try p.vm.init(.{ .memory = p.opt.memory, .native_stack = 5 << 20, .host = .{
            .ctx = p,
            .poll = poll,
            .trace = trace,
            .trace_object = bind.traceObject,
            .get = bind.get,
            .put = bind.put,
            .delete = bind.delete,
            .keys = bind.keys,
            .now = wall,
            .offset = offset,
            .random = random,
            .import = import,
        } });
        p.vm.heap.hold += 1;
        defer p.vm.heap.hold -= 1;
        p.doc = .{ .vm = &p.vm };
        p.doc.init(&p.vm) catch return error.Broken;
        try p.cas.init(&p.doc);
        p.cas.digit = digit;
        p.cas.ctx = p;
        p.media();
        p.lay = .{ .a = &p.box_mem, .text = &p.text };
        p.paint.picture = pictureFor;
        p.paint.media = mediaOf;
        p.paint.drawing = drawing.paintBox;
    }

    /// What `keep` gave for the site, for the page that `load` begins next:
    /// it must stay where it is until then.
    pub fn restore(p: *Page, site: []const u8, session: []const u8) void {
        p.given = .{ site, session };
    }
    /// The cookies of the page's address, for the page that `load` begins
    /// next: they must stay where they are until then.
    pub fn bringCookies(p: *Page, words: []const u8) void {
        p.jar = words;
    }
    /// They are others now.
    pub fn newCookies(p: *Page, words: []const u8) void {
        p.vm.enter();
        p.begin();
        defer p.end();
        _ = p.call(.cookies, &.{p.vm.str(words) catch |e| return p.fail(e)});
    }
    /// Gives changed storage to the outside. Not for every change: a script
    /// may store a hundred things in a row.
    /// `staying`: the next page is of the same site and begins with it.
    pub fn keepStored(p: *Page, when: enum { due, now, staying }) void {
        for (&p.keep_at, 0..) |*at_, i| {
            if (at_.* == std.math.inf(f64) or (when == .due and p.now < at_.*)) continue;
            at_.* = std.math.inf(f64);
            const v0 = p.call(.stored, &.{Value.int(@intCast(i))}) orelse continue;
            const c = (p.vm.toFlat(v0) catch continue).chars();
            const mark = p.work.used;
            const b = p.work.alloc(u8, c.len() * 3) catch continue;
            const s = js.strings.toUtf8(c, b);
            p.out.keep(p.out.ctx, p.site, i == 1, s);
            if (when == .staying) p.given[i] = s else p.work.used = mark;
        }
    }
    /// Scheme, host and port of an address of the web.
    pub fn siteOf(p: *Page, a: []const u8) Oom![]const u8 {
        const u = url.cut(a) orelse return "";
        if (!std.mem.eql(u8, u.protocol, "http:") and !std.mem.eql(u8, u.protocol, "https:")) return "";
        const b = try p.mem.alloc(u8, a.len + 2);
        return std.fmt.bufPrint(b, "{s}//{s}", .{ u.protocol, a[u.host_from..u.host_end] }) catch "";
    }
    /// Shows a document. What was there before is gone.
    pub fn load(p: *Page, src: []const u8, address: []const u8) error{ OutOfMemory, Broken }!void {
        if (p.parser != null) {
            const o = p.opt;
            const out = p.out;
            p.vm.enter();
            const same = p.site.len > 0 and std.mem.eql(u8, p.site, p.siteOf(address) catch "");
            const mark = p.work.used;
            p.keepStored(if (same) .staying else .now);
            p.endMedia();
            p.endFrames();
            p.endWorkers();
            p.endSockets();
            p.vm.deinit();
            for ([_]*Arena{ &p.cas.arenas[0], &p.cas.arenas[1], &p.cas.tick_mem, &p.cas.sheets.a, &p.cas.sheets.before }) |a| a.region.release();
            // Fonts, the glyphs made from them and the regions stay.
            const n_fonts = p.own_fonts;
            const keep = .{ p.mem, p.box_mem, p.paint_mem, p.work, p.text_mem, p.has_focus, p.next_id, p.given, p.jar, p.outer };
            inline for (@typeInfo(Page).@"struct".field_names) |f| {
                if (comptime std.mem.eql(u8, f, "text") or std.mem.eql(u8, f, "paint") or std.mem.eql(u8, f, "vm") or std.mem.eql(u8, f, "sound") or std.mem.eql(u8, f, "parser_space")) continue;
                resetField(p, f);
            }
            p.opt = o;
            p.out = out;
            p.mem, p.box_mem, p.paint_mem, p.work, p.text_mem, p.has_focus, p.next_id, p.given, p.jar, p.outer = keep;
            p.mem.reset();
            if (same) for (&p.given) |*g| {
                g.* = try p.mem.dupe(g.*);
            };
            p.work.used = mark;
            if (p.text.n_fonts != n_fonts) p.text.cut(n_fonts);
            try p.start();
        }
        p.own_fonts = p.text.n_fonts;
        p.vm.enter();
        p.now = p.out.mono(p.out.ctx);
        p.first_wait = p.now;
        p.url = try p.mem.dupe(address);
        p.base = p.url;
        p.site = try p.siteOf(p.url);
        if (p.boss) |w| if (std.mem.startsWith(u8, p.url, "blob:")) {
            p.site = w.site;
        };
        if (p.outer) |f| {
            if (f.sealed) p.site = "" else if (f.inherits) p.site = try p.mem.dupe(f.boss.site);
            if (f.inherits) p.base = try p.mem.dupe(f.boss.base);
        }
        defer p.given = @splat("");
        defer p.jar = "";
        p.vm.heap.hold += 1;
        bind.install(p) catch |e| {
            p.vm.heap.hold -= 1;
            var b: [600]u8 = undefined;
            p.say(.@"error", if (e == error.Stop) p.vm.stop_reason else p.vm.utf8(p.vm.get(p.vm.exception, Value.str(p.vm.a.stack)) catch p.vm.exception, &b) catch "?");
            return error.Broken;
        };
        p.vm.heap.hold -= 1;
        p.doc.protos = protoOf;
        p.doc.hook = changed;
        p.parser_space = html.Parser.init(&p.doc, try p.mem.dupe(src));
        p.parser = &p.parser_space;
    }
    fn resetField(p: *Page, comptime f: []const u8) void {
        const fresh = comptime blk: {
            const s = @typeInfo(Page).@"struct";
            for (s.field_names, 0..) |n, i| if (std.mem.eql(u8, n, f)) break :blk s.field_attrs[i].defaultValue(s.field_types[i]);
            unreachable;
        };
        if (fresh) |x| @field(p, f) = x;
    }

    // ── What the script engine asks ─────────────────────────────────────────

    pub fn of(vm: *js.Vm) *Page {
        return @ptrCast(@alignCast(vm.host.ctx.?));
    }
    fn self(ctx: ?*anyopaque) *Page {
        return @ptrCast(@alignCast(ctx.?));
    }
    fn poll(ctx: ?*anyopaque) bool {
        const p = self(ctx);
        return p.out.mono(p.out.ctx) > p.deadline or p.out.stopping(p.out.ctx);
    }
    fn wall(ctx: ?*anyopaque) f64 {
        const p = self(ctx);
        return p.out.wall(p.out.ctx);
    }
    fn offset(ctx: ?*anyopaque, ms: f64) i32 {
        const p = self(ctx);
        return p.out.offset(p.out.ctx, ms);
    }
    fn random(ctx: ?*anyopaque) u64 {
        const p = self(ctx);
        return p.out.random(p.out.ctx);
    }
    fn digit(ctx: ?*anyopaque, s: *const st.Style) f32 {
        return self(ctx).text.digit(s);
    }
    fn trace(vm: *js.Vm, ctx: ?*anyopaque) void {
        const p = self(ctx);
        // (what this round does not see is let go of by `step`)
        if (p.sound) |m| m.round +%= 1;
        vm.markPtr(@as(?*Node, p.doc.node));
        p.cas.trace();
        for (p.js) |x| vm.markValue(x);
        for (p.protos.values) |x| vm.markPtr(x);
        vm.markPtr(p.style_proto);
        for (p.timers.slice()) |x| vm.markValue(x.f);
        for (p.rafs.slice()) |x| vm.markValue(x.f);
        for (p.raf_now.slice()) |x| vm.markValue(x.f);
        for (p.mods.slice()) |x| vm.markValue(x.obj);
        for (p.scripts.slice()) |x| vm.markPtr(@as(?*Node, x.node));
        for (p.wants.slice()) |w| switch (w.for_) {
            .call => |f| vm.markValue(f),
            .script => |n| vm.markPtr(@as(?*Node, n)),
            else => {},
        };
        for (p.sockets.slice()) |x| vm.markValue(x.f);
        for (p.frames.slice()) |x| vm.markPtr(@as(?*Node, x.node));
        if (p.undo.n > 0) for (p.undo.slice()) |x| {
            vm.markPtr(@as(?*Node, x.n));
            vm.markValue(x.s);
        };
        for ([_]?*Node{ p.blocked, p.script, p.over, p.down, p.capture, p.dragged, p.marked[0].n, p.marked[1].n, p.picking, p.smoothNode() }) |n| vm.markPtr(n);
        if (p.popup) |x| vm.markPtr(@as(?*Node, x.n));
        if (p.bubble) |x| vm.markPtr(@as(?*Node, x.n));
        switch (p.press) {
            .field, .range => |n| vm.markPtr(@as(?*Node, n)),
            .bar => |b| vm.markPtr(b.n),
            else => {},
        }
        vm.markValue(p.was);
        if (p.parser) |q| if (!p.parsed) {
            for (q.stack[0..q.n]) |n| vm.markPtr(@as(?*Node, n));
            for (q.active[0..q.n_active]) |n| vm.markPtr(n);
            vm.markPtr(q.head);
            vm.markPtr(q.form);
        };
    }
    fn smoothNode(p: *const Page) ?*Node {
        return if (p.smooth) |s| s.n else null;
    }
    fn protoOf(d: *dom.Doc, n: *const Node) *Object {
        const p: *Page = @alignCast(@fieldParentPtr("doc", d));
        const o = p.protos.get(switch (n.kind) {
            .text => .text,
            .comment => .comment,
            .doctype => .doctype,
            .fragment => if (n.is.shadow) .shadow else .fragment,
            .document => .document,
            .element => {
                const name = n.name orelse return p.vm.proto.object;
                const table = p.js[@intFromEnum(if (n.ns == .svg) Hook.svgs else Hook.classes)];
                if (n.ns != .math) if (table.object()) |t| if (js.object.find(t, Value.str(name))) |c| if (c.v.object()) |f| if (js.object.find(f, Value.str(p.vm.a.prototype))) |x| if (x.v.object()) |q| return q;
                const other = p.protos.get(switch (n.ns) {
                    .svg => .svg,
                    .math => .math,
                    // A tag that HTML knows but that has no class of its own
                    .html => if (n.tag == .other and std.mem.indexOfScalar(u8, nameOf(n), '-') == null) .unknown else .element,
                });
                return other orelse p.vm.proto.object;
            },
        });
        return o orelse p.vm.proto.object;
    }
    fn nameOf(n: *const Node) []const u8 {
        return switch ((n.name orelse return "").chars()) {
            .a => |x| x,
            else => "",
        };
    }

    // ── Running scripts ─────────────────────────────────────────────────────

    pub fn say(p: *Page, level: Level, words: []const u8) void {
        p.out.console(p.out.ctx, level, words);
    }
    /// Says it only the first time.
    pub fn once(p: *Page, level: Level, words: []const u8) void {
        for (p.told_of[0..p.n_told]) |x| if (x.ptr == words.ptr) return;
        if (p.n_told < p.told_of.len) {
            p.told_of[p.n_told] = words;
            p.n_told += 1;
        }
        p.say(level, words);
    }
    /// document.write
    pub fn writeIn(p: *Page, words: []const u8) Error!void {
        const q = p.parser.?;
        if (!p.parsed) {
            const s = p.mem.alloc(u8, q.src.len - q.i + words.len) catch return p.vm.outOfMemory();
            @memcpy(s[0..words.len], words);
            @memcpy(s[words.len..], q.src[q.i..]);
            // (its lines are not lines of the page)
            _ = q.lineNow();
            q.line -= @intCast(std.mem.count(u8, words, "\n"));
            q.src = s;
            q.i = 0;
            q.lined = 0;
            return;
        }
        // It comes after all of the page: it takes its place.
        if (!p.rewritten) try p.doc.clear(p.doc.node);
        p.rewritten = true;
        if (p.doc.find(.body)) |b| {
            const f = try p.doc.new(.fragment, null);
            try html.Parser.fragment(&p.doc, words, b, f);
            return p.doc.append(b, f);
        }
        var n = html.Parser.init(&p.doc, words);
        while (try n.go()) |s| try p.takeScript(s, false);
    }
    pub fn topOf(_: *const Page, n: *Node) *Node {
        var t = n;
        while (t.parent) |x| t = x;
        return t;
    }
    /// A place in an element as one in a text, where there is one.
    pub fn toText(s: Spot) Spot {
        const n = s.n orelse return s;
        if (n.kind == .text) return .{ .n = n, .at = @min(s.at, n.data.?.len) };
        var c = n.first;
        for (0..s.at) |_| c = if (c) |x| x.next else null;
        if (c) |x| {
            var k: ?*Node = x;
            while (k) |y| : (k = y.after(x)) if (y.kind == .text) return .{ .n = y, .at = 0 };
        } else {
            var last: ?*Node = null;
            var k: ?*Node = n;
            while (k) |y| : (k = y.after(n)) if (y.kind == .text) {
                last = y;
            };
            if (last) |l| return .{ .n = l, .at = l.data.?.len };
        }
        return s;
    }
    fn begin(p: *Page) void {
        if (p.depth == 0) {
            p.vm.enter();
            p.deadline = p.out.mono(p.out.ctx) + p.opt.script_ms;
        }
        p.depth += 1;
    }
    fn end(p: *Page) void {
        if (p.depth == 1 and !p.dead) {
            p.vm.runJobs() catch |e| p.fail(e);
            const l = p.vm.rejected;
            if (l.d.array.used > 0 and !p.dead) {
                const all = p.vm.arrayOf(js.object.itemsOf(l)) catch l;
                js.object.setLength(&p.vm, l, 0) catch {};
                if (all != l) for (0..all.d.array.used) |i| {
                    const x = js.object.itemsOf(all)[i].as(.promise) orelse continue;
                    if (x.d.promise.handled != 0) continue;
                    const why = x.d.promise.result;
                    if (p.call(.rejected, &.{ Value.obj(x), why })) |r| if (r.truthy()) p.complain("Uncaught (in promise) ", why);
                };
                p.vm.runJobs() catch |e| p.fail(e);
            }
        }
        p.depth -= 1;
    }
    /// The page's scripts have used up their time or memory.
    fn halt(p: *Page) void {
        if (p.dead) return;
        p.dead = true;
        p.vm.stopped = false;
        // (a worker that was ended has nothing to say of it)
        if (p.boss == null or !p.boss.?.ending.load(.acquire)) p.say(.@"error", p.vm.stop_reason);
        p.timers.n = 0;
        p.rafs.n = 0;
        p.raf_now.n = 0;
        p.doc.watched = false;
        p.custom = false;
        p.vm.jobs.d.array.used = 0;
        p.vm.jobs_at = 0;
    }
    /// Memory that ran out ends the page like any other reason to stop.
    pub fn safe(p: *Page, x: anytype) Error!@typeInfo(@TypeOf(x)).error_union.payload {
        return x catch |e| if (@as(anyerror, e) == error.OutOfMemory) p.vm.outOfMemory() else @as(Error, @errorCast(@as(anyerror, e)));
    }
    pub fn fail(p: *Page, e: Error) void {
        if (e != error.Throw) return p.halt();
        p.report(p.vm.exception);
    }
    pub fn report(p: *Page, err: Value) void {
        const vm = &p.vm;
        var b: [500]u8 = undefined;
        var line: u32 = 0;
        var col: u32 = 0;
        var file: []const u8 = p.url;
        var fb: [300]u8 = undefined;
        if (err.as(.@"error") != null) if (vm.getName(err, "stack") catch null) |s| if (s.isString()) {
            const c = (vm.toFlat(s) catch return).chars();
            const t = js.strings.toUtf8(c.sub(0, @min(c.len(), 1000)), p.work.alloc(u8, 3000) catch return);
            if (std.mem.indexOf(u8, t, "\n    at ")) |k| {
                var l = t[k + 8 ..];
                l = l[0 .. std.mem.indexOfScalar(u8, l, '\n') orelse l.len];
                if (std.mem.indexOfScalar(u8, l, '(')) |q| l = l[q + 1 .. l.len - 1];
                if (std.mem.lastIndexOfScalar(u8, l, ':')) |c2| if (std.mem.lastIndexOfScalar(u8, l[0..c2], ':')) |c1| {
                    line = std.fmt.parseInt(u32, l[c1 + 1 .. c2], 10) catch 0;
                    col = std.fmt.parseInt(u32, l[c2 + 1 ..], 10) catch 0;
                    file = std.fmt.bufPrint(&fb, "{s}", .{l[0..@min(c1, fb.len)]}) catch file;
                };
            }
        };
        const words = p.wordsOf(err, &b);
        var mb: [600]u8 = undefined;
        const m = std.fmt.bufPrint(&mb, "Uncaught {s}", .{words}) catch words;
        const go = p.call(.@"error", &.{ vm.str(m) catch return p.halt(), vm.str(file) catch return p.halt(), Value.count(line), Value.count(col), err }) orelse return;
        if (!go.truthy()) return;
        p.complain("Uncaught ", err);
        if (p.boss) |w| w.say(.{ .failed = .{ .words = m, .file = file, .line = line, .col = col } });
    }
    fn wordsOf(p: *Page, v0: Value, b: []u8) []const u8 {
        const vm = &p.vm;
        const s = vm.toFlat(v0) catch return "?";
        return js.strings.toUtf8(s.chars().sub(0, @min(s.len, b.len / 3)), b);
    }
    fn complain(p: *Page, lead: []const u8, err: Value) void {
        const vm = &p.vm;
        const mark = p.work.used;
        defer p.work.used = mark;
        const stack = if (err.isObject()) vm.getName(err, "stack") catch Value.undef else Value.undef;
        const s = (vm.toFlat(if (stack.isString() and stack.asStr().len > 0) stack else err) catch vm.empty).chars();
        const b = p.work.alloc(u8, lead.len + 6000) catch return;
        @memcpy(b[0..lead.len], lead);
        const t = js.strings.toUtf8(s.sub(0, @min(s.len(), 2000)), b[lead.len..]);
        p.say(.@"error", b[0 .. lead.len + t.len]);
    }
    /// Calls a function of web.js; null: it failed or scripts have ended.
    pub fn call(p: *Page, h: Hook, args: []const Value) ?Value {
        if (p.dead) return null;
        p.begin();
        defer p.end();
        return p.vm.call(p.js[@intFromEnum(h)], Value.undef, args) catch |e| {
            // (their own errors would go round in a circle)
            if (e == error.Throw and (h == .@"error" or h == .rejected)) return null;
            p.fail(e);
            return null;
        };
    }
    pub fn run(p: *Page, f: Value, args: []const Value) ?Value {
        if (p.dead) return null;
        p.begin();
        defer p.end();
        return p.vm.call(f, Value.obj(p.vm.global), args) catch |e| {
            p.fail(e);
            return null;
        };
    }
    fn runScript(p: *Page, src: []const u8, name: []const u8, line: u32, lang: js.Lang, n: ?*Node) void {
        if (p.dead) return;
        p.begin();
        defer p.end();
        const was = p.script;
        p.script = n;
        defer p.script = was;
        const code = p.vm.compileAs(src, name, line, .script, lang) catch |e| return p.fail(e);
        const f = p.vm.closure(code) catch |e| return p.fail(e);
        _ = p.vm.call(Value.obj(f), Value.obj(p.vm.global), &.{}) catch |e| return p.fail(e);
    }

    // ── What a change of the tree sets off ──────────────────────────────────

    fn changed(d: *dom.Doc, what: dom.Change, n: *Node, parent: ?*Node, name: ?*js.String, old: ?*js.String) Error!void {
        const p: *Page = @alignCast(@fieldParentPtr("doc", d));
        switch (what) {
            .inserted => {
                if (n.is.connected) {
                    var x: ?*Node = n;
                    while (x) |y| : (x = y.every(n)) if (y.kind == .element) try p.arrived(y);
                }
            },
            .removed => {
                for (p.frames.slice()) |x| if (!x.gone and !x.node.is.connected) {
                    x.gone = true;
                    x.node.extra = null;
                };
                if (p.cas.state.focus) |f| if (!f.is.connected) {
                    p.cas.state.focus = null;
                };
                if (p.popup) |q| if (!q.n.is.connected) {
                    p.popup = null;
                };
                for (&p.marked) |*m| if (m.n) |x| if (!x.is.connected) {
                    p.marked = .{ .{}, .{} };
                    break;
                };
            },
            .attribute => {
                const c = name.?.chars();
                if (n.is.connected and (c.is("id") or c.is("name"))) try bind.note(p, n);
                if (n.ns == .html) switch (n.tag) {
                    .img => if (c.is("src") or c.is("srcset") or c.is("sizes") or c.is("loading")) try p.wantImage(n),
                    .audio, .video => if (c.is("src")) try p.wantSound(n, true),
                    .source => if (n.parent) |q| {
                        if (q.isEl(.audio) or q.isEl(.video)) try p.wantSound(q, false);
                        var k = q.first;
                        while (k) |z| : (k = z.next) if (z.isEl(.img)) try p.wantImage(z);
                    },
                    .canvas => if (c.is("width") or c.is("height")) try bind.canvas.reset(p, n),
                    .iframe => if ((c.is("src") and !n.has("srcdoc")) or c.is("srcdoc")) if (p.frameAt(n)) |x| {
                        x.anew = true;
                    },
                    .link => if (n.is.connected and (c.is("href") or c.is("rel"))) try p.wantSheet(n),
                    .script => if (n.is.connected and c.is("src") and !n.is.started) try p.arrived(n),
                    else => {},
                };
            },
            .text => {},
        }
        if (!d.watched or p.dead or p.js[@intFromEnum(Hook.change)].isUndef()) return;
        if (what == .inserted and n.kind != .element and n.kind != .text and n.kind != .comment) return;
        _ = try p.vm.call(p.js[@intFromEnum(Hook.change)], Value.undef, &.{
            Value.int(@intFromEnum(what)),
            n.value(),
            if (parent) |x| x.value() else Value.nil,
            if (name) |x| Value.str(x) else Value.nil,
            if (old) |x| Value.str(x) else Value.nil,
        });
    }
    /// An element has come into the document.
    fn arrived(p: *Page, n: *Node) Error!void {
        try bind.note(p, n);
        if (n.ns != .html) return;
        switch (n.tag) {
            .link => try p.wantSheet(n),
            .base => {
                var b: [2000]u8 = undefined;
                if (n.attrText("href", &b)) |h| {
                    const mark = p.work.used;
                    defer p.work.used = mark;
                    if (url.join(try p.safe(p.work.alloc(u8, (h.len + p.url.len) * 3 + 100)), h, p.url)) |u| p.base = try p.safe(p.mem.dupe(u));
                }
            },
            .img => if (n.extra == null) try p.wantImage(n),
            // The parser gives its scripts by itself.
            .script => if (!n.is.started and !p.fromParser(n)) try p.takeScript(n, false),
            .video, .audio => if (n.has("src") or n.first != null) try p.wantSound(n, false),
            .source => if (n.parent) |q| if (q.isEl(.audio) or q.isEl(.video)) try p.wantSound(q, false),
            .iframe => if (p.frameAt(n) == null) if (try p.safe(Frame.make(p, n))) |x| {
                _ = try p.safe(p.frames.add(&p.mem, x));
                n.extra = &x.m;
            } else p.once(.warn, "This viewer shows no more than 12 pages inside of a page, and three inside of each other."),
            .embed, .object => p.once(.warn, "Embedded objects (embed, object) are not supported in this viewer."),
            else => {},
        }
        if (n.has("autofocus") and p.cas.state.focus == null and css.isField(n)) p.cas.state.focus = n;
    }
    fn fromParser(p: *Page, n: *Node) bool {
        if (p.parsed) return false;
        const q = p.parser orelse return false;
        for (q.stack[0..q.n]) |x| if (x == n) return true;
        return q.pending == n or ((((q.n > 0 and n.parent == q.stack[q.n - 1]) and n.first == null) and q.context == null) and p.depth == 0);
    }

    // ── Asking for things ───────────────────────────────────────────────────

    pub fn want(p: *Page, w: @FieldType(Want, "for_"), r0: Request) Oom!u32 {
        return p.wantFrom(w, r0, null);
    }
    /// `from`: a page inside of this one asks.
    pub fn wantFrom(p: *Page, w: @FieldType(Want, "for_"), r0: Request, from: ?[]const u8) Oom!u32 {
        var r = r0;
        r.id = p.next_id;
        p.next_id += 1;
        for (p.wants.slice()) |*x| {
            if (x.for_ == .free) {
                x.* = .{ .id = r.id, .for_ = w };
                break;
            }
        } else _ = try p.wants.add(&p.mem, .{ .id = r.id, .for_ = w });
        if (from) |x| p.out.frame.?(p.out.ctx, .{ .fetch = .{ .from = x, .r = r } }) else p.out.fetch(p.out.ctx, r);
        return r.id;
    }
    pub fn unwant(p: *Page, id: u32) void {
        for (p.wants.slice()) |*x| if (x.id == id and x.for_ != .free) {
            x.for_ = .free;
            p.out.cancel(p.out.ctx, id);
        };
    }
    pub const Answer = struct { id: u32, status: u32 = 200, headers: []const u8 = "", body: []const u8 = "", why: []const u8 = "", url: []const u8 = "" };
    /// What the outside found. Status 0: nothing, because of `why`.
    pub fn answer(p: *Page, a: Answer) void {
        const w = for (p.wants.slice()) |*x| {
            if (x.id == a.id and x.for_ != .free) break x;
        } else return;
        const f = w.for_;
        w.for_ = .free;
        if (f == .frame) {
            const k = p.frameOf(f.frame.f) orelse return;
            var b = a;
            b.id = f.frame.theirs;
            return if (b.id == 0) k.came(b) else k.page.answer(b);
        }
        p.begin();
        defer p.end();
        const ok = a.status >= 200 and a.status < 300;
        p.take(f, a, ok) catch |e| p.fail(e);
    }
    /// What the outside found, bit by bit: begin, bytes, end.
    pub fn answerPart(p: *Page, id: u32, x: Part) void {
        const w = for (p.wants.slice()) |*q| {
            if (q.id == id and q.for_ != .free) break q;
        } else return;
        const f = w.for_;
        const parts = f == .call or (f == .worker and f.worker.parts) or (f == .frame and f.frame.parts);
        if (!parts) {
            w.for_ = .free;
            p.out.cancel(p.out.ctx, id);
            w.for_ = f;
            return p.answer(.{ .id = id, .status = 0, .why = "it was answered in parts" });
        }
        if (x == .begin and x.begin.status == 0) return p.answer(.{ .id = id, .status = 0, .why = x.begin.why });
        if (x == .end) w.for_ = .free;
        if (f == .frame) {
            if (p.frameOf(f.frame.f)) |k| k.page.answerPart(f.frame.theirs, x);
            return;
        }
        if (f == .worker) {
            if (p.workerOf(f.worker.w)) |k| k.tell(.{ .part = .{ .id = f.worker.theirs, .part = x } });
            return;
        }
        if (p.dead) return;
        p.begin();
        defer p.end();
        p.tellPart(f.call, x) catch |e| p.fail(e);
    }
    fn tellPart(p: *Page, g: Value, x: Part) Error!void {
        const vm = &p.vm;
        _ = try vm.call(g, Value.undef, &switch (x) {
            .begin => |b| [_]Value{ Value.count(b.status), try vm.str(b.headers), Value.nil, try vm.str(b.why) },
            .bytes => |b| [_]Value{ Value.int(-1), Value.nil, try p.bytesFor(b), Value.nil },
            .end => |why| [_]Value{ Value.int(-2), Value.nil, Value.nil, try vm.str(why) },
        });
    }
    fn bytesFor(p: *Page, b: []const u8) Error!Value {
        const t = try js.typed.new(&p.vm, .u8, b.len);
        @memcpy(js.object.typedBytes(t), b);
        return Value.obj(t);
    }

    // WebSockets

    /// 0: there are none.
    pub fn openSocket(p: *Page, s0: Socket, u: []const u8, protocols: []const u8) Oom!u32 {
        return p.openSocketFrom(s0, u, protocols, null);
    }
    pub fn openSocketFrom(p: *Page, s0: Socket, u: []const u8, protocols: []const u8, from: ?[]const u8) Oom!u32 {
        const f = p.out.socket orelse {
            p.once(.warn, "WebSocket is not supported in this viewer.");
            return 0;
        };
        var s = s0;
        s.id = p.next_id;
        p.next_id += 1;
        for (p.sockets.slice()) |*x| {
            if (x.id == 0) {
                x.* = s;
                break;
            }
        } else _ = try p.sockets.add(&p.mem, s);
        if (from) |x| p.out.frame.?(p.out.ctx, .{ .socket = .{ .from = x, .id = s.id, .url = u, .protocols = protocols } }) else f(p.out.ctx, .{ .open = .{ .id = s.id, .url = u, .protocols = protocols } });
        return s.id;
    }
    fn socketOf(p: *Page, id: u32) ?*Socket {
        return for (p.sockets.slice()) |*x| {
            if (id != 0 and x.id == id) break x;
        } else null;
    }
    /// `send` and `close`, for one that is still there.
    pub fn socketCall(p: *Page, c: SocketCall) void {
        const id = switch (c) {
            .open => return,
            inline else => |x| x.id,
        };
        if (p.socketOf(id) != null) p.out.socket.?(p.out.ctx, c);
    }
    pub fn socketNews(p: *Page, id: u32, news: SocketNews) void {
        const s = (p.socketOf(id) orelse return).*;
        if (news == .closed) p.socketOf(id).?.* = .{};
        if (s.fr != 0) {
            if (p.frameOf(s.fr)) |k| k.page.socketNews(s.theirs, news);
            return;
        }
        if (s.w != 0) {
            if (p.workerOf(s.w)) |k| k.tell(.{ .socket = .{ .id = s.theirs, .news = news } });
            return;
        }
        if (p.dead) return;
        p.begin();
        defer p.end();
        p.tellSocket(s.f, news) catch |e| p.fail(e);
    }
    fn tellSocket(p: *Page, f: Value, news: SocketNews) Error!void {
        const vm = &p.vm;
        _ = try vm.call(f, Value.undef, &switch (news) {
            .opened => |x| [_]Value{ Value.int(0), try vm.str(x.protocol), try vm.str(x.extensions), Value.undef, Value.undef },
            .message => |x| [_]Value{ Value.int(1), if (x.text) try vm.str(x.bytes) else try p.bytesFor(x.bytes), Value.undef, Value.undef, Value.undef },
            .sent => |n| [_]Value{ Value.int(2), Value.count(n), Value.undef, Value.undef, Value.undef },
            .closed => |x| [_]Value{ Value.int(3), Value.count(x.code), try vm.str(x.reason), Value.boolean(x.clean), try vm.str(x.why) },
        });
    }
    fn endSockets(p: *Page) void {
        const f = p.out.socket orelse return;
        for (p.sockets.slice()) |*x| if (x.id != 0) {
            f(p.out.ctx, .{ .close = .{ .id = x.id, .code = 1001, .reason = "" } });
            x.* = .{};
        };
    }

    // Workers

    /// Starts one; 0: there can be no more.
    pub fn hire(p: *Page, u: []const u8, module_: bool, name: []const u8) Oom!u32 {
        if (p.boss != null) {
            p.once(.warn, "A worker inside of a worker is not supported in this viewer.");
            return 0;
        }
        if (p.workers.n >= 5) {
            p.once(.warn, "A page can have no more than 5 workers in this viewer.");
            return 0;
        }
        const id = p.next_id;
        p.next_id += 1;
        const w = try Worker.make(p, id, u, module_, name);
        errdefer w.end();
        _ = try p.workers.add(&p.mem, w);
        if (p.out.worker) |f| {
            w.alone = true;
            if (!f(p.out.ctx, w, .begin)) w.alone = false;
        }
        return id;
    }
    fn workerOf(p: *Page, id: u32) ?*Worker {
        return for (p.workers.slice()) |w| {
            if (w.id == id and !w.ending.load(.acquire)) break w;
        } else null;
    }
    pub fn sayTo(p: *Page, id: u32, m: worker.Said) void {
        if (p.frameOf(id)) |f| return f.in.put(m) catch p.say(.@"error", "A page inside of the page is so far behind that a message to it was lost.");
        if (p.workerOf(id)) |w| w.tell(.{ .said = m });
    }
    /// It ends now; its memory is given back by the next `step`.
    pub fn dismiss(p: *Page, id: u32) void {
        const w = p.workerOf(id) orelse return;
        w.ending.store(true, .release);
        for (p.wants.slice()) |x| if (x.for_ == .worker and x.for_.worker.w == id) p.unwant(x.id);
        for (p.sockets.slice()) |*x| if (x.id != 0 and x.w == id) {
            p.socketCall(.{ .close = .{ .id = x.id, .code = 1001, .reason = "" } });
            x.* = .{};
        };
        _ = p.call(.worker, &.{ Value.count(id), Value.nil });
    }
    fn endWorkers(p: *Page) void {
        for (p.workers.slice()) |w| w.ending.store(true, .release);
        for (p.workers.slice()) |w| w.end();
        p.workers.n = 0;
    }
    fn stepWorkers(p: *Page) void {
        var i: usize = 0;
        while (i < p.workers.n) {
            const w = p.workers.items[i];
            if (!w.alone and !w.ending.load(.acquire) and !w.over.load(.acquire) and p.now >= w.due) {
                const ms = w.turn();
                w.due = if (ms > 0) p.now + ms else 0;
            }
            p.serve(w);
            if (w.ending.load(.acquire)) {
                w.end();
                const l = p.workers.slice();
                std.mem.copyForwards(*Worker, l[i .. l.len - 1], l[i + 1 ..]);
                p.workers.n -= 1;
            } else i += 1;
        }
    }
    /// What a worker said.
    pub fn serve(p: *Page, w: *Worker) void {
        var it = w.out.take();
        while (it) |n| : (it = n.next) {
            if (w.ending.load(.acquire)) return;
            switch (n.note) {
                .ask => |r| p.askFor(w, r) catch return p.fail(p.vm.outOfMemory()),
                .drop => |id| for (p.wants.slice()) |x| if (x.for_ == .worker and x.for_.worker.w == w.id and x.for_.worker.theirs == id) p.unwant(x.id),
                .socket => |c| p.socketFor(w, c) catch return p.fail(p.vm.outOfMemory()),
                .said => |m| p.letter(w.id, m),
                .failed => |x| p.workerFailed(w.id, x),
                .closed => p.dismiss(w.id),
            }
        }
    }
    fn askFor(p: *Page, w: *Worker, r: Request) Oom!void {
        if (!std.mem.startsWith(u8, r.url, "blob:")) {
            _ = try p.want(.{ .worker = .{ .w = w.id, .theirs = r.id, .parts = r.what == .fetch or r.what == .events } }, r);
            return;
        }
        // The worker does not have it: it was made here.
        const d = try p.inside(r.url);
        w.tell(.{ .answer = .{ .id = r.id, .status = if (d != null) 200 else 0, .body = if (d) |x| x.bytes else "", .why = if (d != null) "" else "nothing is known at this address" } });
    }
    fn socketFor(p: *Page, w: *Worker, c: SocketCall) Oom!void {
        const theirs = switch (c) {
            inline else => |x| x.id,
        };
        if (c == .open) {
            if (try p.openSocket(.{ .w = w.id, .theirs = theirs }, c.open.url, c.open.protocols) == 0)
                w.tell(.{ .socket = .{ .id = theirs, .news = .{ .closed = .{ .code = 1006, .reason = "", .clean = false, .why = "" } } } });
            return;
        }
        const id = for (p.sockets.slice()) |x| {
            if (x.id != 0 and x.w == w.id and x.theirs == theirs) break x.id;
        } else return;
        p.socketCall(switch (c) {
            .open => unreachable,
            .send => |x| .{ .send = .{ .id = id, .text = x.text, .bytes = x.bytes } },
            .close => |x| .{ .close = .{ .id = id, .code = x.code, .reason = x.reason } },
        });
    }
    /// A message for a script. `peer` 0: from the page of this worker, or
    /// from the one around this.
    pub fn letter(p: *Page, peer: u32, m: worker.Said) void {
        if (p.dead) return;
        if (m.port == 0 and m.target.len > 0 and !std.mem.eql(u8, m.target, "*") and !std.mem.eql(u8, if (std.mem.eql(u8, m.target, "/")) m.origin else m.target, p.origin())) {
            var b: [600]u8 = undefined;
            return p.say(.@"error", std.fmt.bufPrint(&b, "Failed to execute 'postMessage' on 'DOMWindow': The target origin provided ('{s}') does not match the recipient window's origin ('{s}').", .{ m.target[0..@min(m.target.len, 200)], p.origin()[0..@min(p.origin().len, 200)] }) catch "A message was not for this origin.");
        }
        p.begin();
        defer p.end();
        p.giveLetter(peer, m) catch |e| p.fail(e);
    }
    fn giveLetter(p: *Page, peer: u32, m: worker.Said) Error!void {
        const vm = &p.vm;
        const l = try vm.newArray(0);
        for (m.bins) |b| try js.object.append(vm, l, try p.bytesFor(b));
        _ = p.call(.letter, &.{ Value.count(peer), Value.count(m.port), try vm.str(m.words), Value.obj(l), try vm.str(m.origin) });
    }

    // Pages inside of the page

    pub fn frameAt(p: *Page, n: *const Node) ?*Frame {
        return for (p.frames.slice()) |f| {
            if (f.node == n and !f.gone) break f;
        } else null;
    }
    pub fn frameOf(p: *Page, id: u32) ?*Frame {
        return for (p.frames.slice()) |f| {
            if (f.id == id and !f.gone) break f;
        } else null;
    }
    /// The one that has the focus.
    pub fn within(p: *Page) ?*Frame {
        const n = p.cas.state.focus orelse return null;
        if (!n.isEl(.iframe)) return null;
        const f = p.frameAt(n) orelse return null;
        return if (f.made) f else null;
    }
    /// The one that is seen at an element.
    fn frameUnder(p: *Page, n0: ?*Node) ?*Frame {
        const n = n0 orelse return null;
        if (!n.isEl(.iframe) or p.paint.found_bar != null) return null;
        const f = p.frameAt(n) orelse return null;
        return if (f.made) f else null;
    }
    /// The mouse is over this one now.
    fn enterFrame(p: *Page, f: ?*Frame) void {
        if (p.frame_at == f) return;
        if (p.frame_at) |x| x.page.mouseOut();
        p.frame_at = f;
        if (f) |x| x.page.cursor = p.cursor;
    }
    fn endFrames(p: *Page) void {
        for (p.frames.slice()) |f| f.end();
        p.frames.n = 0;
    }
    fn stepFrames(p: *Page) void {
        var i: usize = 0;
        while (i < p.frames.n) {
            const f = p.frames.items[i];
            if (!f.gone) {
                f.step();
                i += 1;
                continue;
            }
            for ([_]*?*Frame{ &p.frame_at, &p.held_in, &p.pick_in }) |x| if (x.* == f) {
                x.* = null;
            };
            f.end();
            const l = p.frames.slice();
            std.mem.copyForwards(*Frame, l[i .. l.len - 1], l[i + 1 ..]);
            p.frames.n -= 1;
        }
    }
    /// The page's origin as scripts see it.
    pub fn origin(p: *const Page) []const u8 {
        return if (p.site.len > 0) p.site else "null";
    }
    /// The address its requests come from.
    pub fn fromOf(p: *const Page) []const u8 {
        const f = p.outer orelse return p.url;
        return if (f.sealed) "null" else if (f.inherits) f.boss.fromOf() else p.url;
    }
    /// A sandbox without scripts.
    pub fn mute(p: *const Page) bool {
        return if (p.outer) |f| !f.may.scripts else false;
    }

    fn workerFailed(p: *Page, id: u32, x: worker.Failure) void {
        p.begin();
        defer p.end();
        _ = p.call(.worker, &.{ Value.count(id), p.vm.str(x.words) catch return, p.vm.str(x.file) catch return, Value.count(x.line), Value.count(x.col) });
    }
    /// Runs a script of another address at once: importScripts.
    pub fn bring(p: *Page, u: []const u8) Error!void {
        const vm = &p.vm;
        const mark = p.work.used;
        defer p.work.used = mark;
        const src = if (p.isHere(u)) (if (p.inside(u) catch return vm.outOfMemory()) |d| d.bytes else null) else blk: {
            const w = p.boss orelse break :blk null;
            const a = w.bring(u) orelse break :blk null;
            break :blk if (a.status >= 200 and a.status < 300) a.body else null;
        };
        const code = try vm.compileAs(src orelse return vm.throw(.TypeError, "Failed to execute 'importScripts': the script at '{s}' failed to load.", .{u[0..@min(u.len, 300)]}), u, 1, .script, .js);
        _ = try vm.call(Value.obj(try vm.closure(code)), Value.obj(vm.global), &.{});
    }
    /// Whether what stands at an address needs nobody outside: it lies in the
    /// address itself or was made here. (A worker also gets blobs of its page.)
    fn isHere(p: *Page, u: []const u8) bool {
        if (std.mem.startsWith(u8, u, "data:")) return true;
        if (!std.mem.startsWith(u8, u, "blob:")) return false;
        if (p.boss == null) return true;
        return (p.call(.blob, &.{p.vm.str(u) catch return true}) orelse return true).as(.typed) != null;
    }

    fn take(p: *Page, f: @FieldType(Want, "for_"), a: Answer, ok: bool) Error!void {
        const vm = &p.vm;
        switch (f) {
            // `answer` has given it to the page inside.
            .free, .frame => {},
            .worker => |x| if (p.workerOf(x.w)) |w| {
                var b = a;
                b.id = x.theirs;
                w.tell(.{ .answer = b });
            },
            .call => |g| {
                if (p.dead) return;
                const body = try js.typed.new(vm, .u8, a.body.len);
                @memcpy(js.object.typedBytes(body), a.body);
                _ = try vm.call(g, Value.undef, &.{ Value.count(a.status), try vm.str(a.headers), Value.obj(body), try vm.str(a.why) });
            },
            .script => |n| {
                for (p.scripts.slice()) |*s| if (s.node == n and s.state == .waiting) {
                    s.state = if (ok) .ready else .failed;
                    s.src = p.mem.dupe(a.body) catch return vm.outOfMemory();
                    if (!ok) p.missed("script", s.name, a);
                    const how = s.how;
                    if (how == .any) try p.runNow(s) else if (how == .now and p.blocked == n) {
                        p.blocked = null;
                        try p.runNow(s);
                    }
                    break;
                };
            },
            .style => |i| {
                const t = &p.texts.items[i];
                t.state = if (ok) .ready else .failed;
                if (ok) t.words = p.rebased(a.body, t.url) catch return vm.outOfMemory();
                if (!ok) p.missed("style sheet", t.url, a);
                p.doc.sheets_dirty = true;
                p.doc.soil(.style);
                var n: ?*Node = p.doc.node;
                while (n) |x| : (n = x.every(p.doc.node)) if (x.isEl(.link) and p.sheetOf(x) == t) p.simple(x, if (ok) "load" else "error", false);
            },
            .picture => |i| {
                const q = p.pics.items[i];
                if (ok) p.decode(q, a.body) else p.missed("picture", q.url, a);
                try p.pictureCame(q);
                p.askHeld() catch return vm.outOfMemory();
            },
            .font => |i| {
                const q = &p.fonts.items[i];
                q.state = .done;
                const t = &p.text.fonts[q.id];
                t.state = .bad;
                defer p.text.changed();
                p.doc.soil(.style);
                if (!ok) return p.missed("font", q.url, a);
                const bytes = (if (std.mem.startsWith(u8, a.body, "wOF")) woff.open(a.body, &p.mem, &p.work) else p.mem.dupe(a.body)) catch |e| {
                    if (e == error.OutOfMemory) return vm.outOfMemory();
                    var b: [500]u8 = undefined;
                    return p.say(.@"error", std.fmt.bufPrint(&b, "The font {s} is damaged or of a kind that is not known here.", .{q.url[0..@min(q.url.len, 400)]}) catch unreachable);
                };
                t.bytes = quadratic(bytes, &p.mem, &p.work) catch return vm.outOfMemory();
                t.state = .new;
                if (p.text.face(@intCast(q.id)) == null) p.say(.warn, "A font whose letters can not be read in this viewer; another font is used instead.");
            },
            .module => |i| {
                const m = &p.mods.items[i];
                if (!ok) {
                    if (p.nextEnding(i) catch return vm.outOfMemory()) return;
                    m.state = .failed;
                    p.missed("module", m.url, a);
                } else p.moduleCame(i, a.body);
                try p.tryModules();
            },
        }
    }
    /// A font with outlines in the CFF format gets the other kind; any other
    /// one stays as it is.
    fn quadratic(bytes: []const u8, a: *Arena, work: *Arena) error{OutOfMemory}![]const u8 {
        const cff = @import("kit_face").cff;
        if (!cff.needed(bytes)) return bytes;
        const mark = work.used;
        defer work.used = mark;
        const w = &(try work.alloc(cff.Work, 1))[0];
        const made = cff.convert(bytes, try work.alloc(u8, cff.roomFor(bytes.len)), w) catch return bytes;
        return a.dupe(made);
    }
    fn missed(p: *Page, what: []const u8, address: []const u8, a: Answer) void {
        var b: [800]u8 = undefined;
        var sb: [10]u8 = undefined;
        const status = if (a.status > 0) std.fmt.bufPrint(&sb, "{d}", .{a.status}) catch "" else "";
        const why = a.why[0..@min(200, a.why.len)];
        const words = std.fmt.bufPrint(&b, "Failed to load the {s} {s}: {s}{s}{s}", .{ what, address[0..@min(address.len, 400)], why, if (why.len > 0 and status.len > 0) " " else "", status }) catch "Failed to load something";
        p.say(.@"error", words);
        if (p.boss) |w| w.say(.{ .failed = .{ .words = words, .file = address, .line = 0, .col = 0 } });
    }
    pub fn simple(p: *Page, n: ?*Node, name: []const u8, bubbles: bool) void {
        _ = p.call(.simple, &.{ if (n) |x| x.value() else Value.nil, p.vm.str(name) catch return, Value.boolean(bubbles), Value.boolean(false) });
    }
    /// The whole address of what a page writes, kept.
    pub fn whole(p: *Page, s: *js.String) Oom!?[]const u8 {
        const mark = p.work.used;
        defer p.work.used = mark;
        const c = s.chars();
        const in = js.strings.toUtf8(c, try p.work.alloc(u8, c.len() * 3));
        const u = url.join(try p.work.alloc(u8, (in.len + p.base.len) * 3 + 100), in, p.base) orelse return null;
        return try p.mem.dupe(u);
    }

    // Style sheets

    /// A sheet with whole addresses in it: what it writes is meant from where
    /// the sheet is, not from the page.
    fn rebased(p: *Page, s0: []const u8, base: []const u8) Oom![]const u8 {
        const s = if (std.mem.startsWith(u8, s0, "\xEF\xBB\xBF")) s0[3..] else s0;
        const out = try p.mem.alloc(u8, try p.rebase(s, base, null));
        _ = try p.rebase(s, base, out);
        return out;
    }
    /// How long it gets; written when there is somewhere to write.
    fn rebase(p: *Page, s: []const u8, base: []const u8, out: ?[]u8) Oom!usize {
        var n: usize = 0;
        var from: usize = 0; // copied up to here
        var i: usize = 0;
        while (i < s.len) {
            if (s[i] == '/' and i + 1 < s.len and s[i + 1] == '*') {
                i = if (std.mem.indexOfPos(u8, s, i + 2, "*/")) |e| e + 2 else s.len;
                continue;
            }
            if (s[i] == '\\') {
                i = @min(s.len, i + 2);
                continue;
            }
            // Where the address begins and ends, with its quotes
            var a: usize = undefined;
            var e: usize = undefined;
            if (s[i] == '"' or s[i] == '\'') {
                i = css.stringEnd(s, i);
                continue;
            } else if (std.ascii.startsWithIgnoreCase(s[i..], "@import")) {
                a = i + 7;
                while (a < s.len and css.isSpace(s[a])) a += 1;
                if (a >= s.len or (s[a] != '"' and s[a] != '\'')) {
                    i += 7;
                    continue;
                }
                e = css.stringEnd(s, a);
            } else if (std.ascii.startsWithIgnoreCase(s[i..], "url(")) {
                a = i + 4;
                while (a < s.len and css.isSpace(s[a])) a += 1;
                if (a < s.len and (s[a] == '"' or s[a] == '\'')) e = css.stringEnd(s, a) else {
                    e = std.mem.indexOfScalarPos(u8, s, a, ')') orelse s.len;
                    while (e > a and css.isSpace(s[e - 1])) e -= 1;
                }
            } else {
                i += 1;
                continue;
            }
            i = @max(e, i + 1);
            const u = css.unquote(s[a..e]);
            if (u.len == 0 or u[0] == '#' or url.schemeEnd(u) != null or std.mem.indexOfAny(u8, u, "\\\n") != null) continue;
            const mark = p.work.used;
            defer p.work.used = mark;
            const w = url.join(try p.work.alloc(u8, (u.len + base.len) * 3 + 100), u, base) orelse continue;
            if (std.mem.indexOfScalar(u8, w, '"') != null) continue;
            for ([_][]const u8{ s[from..a], "\"", w, "\"" }) |x| {
                if (out) |o| @memcpy(o[n..][0..x.len], x);
                n += x.len;
            }
            from = e;
        }
        if (out) |o| @memcpy(o[n..][0 .. s.len - from], s[from..]);
        return n + s.len - from;
    }
    fn sheetOf(p: *Page, n: *Node) ?*Text {
        if (n.index <= 0) return null;
        return &p.texts.items[@intCast(n.index - 1)];
    }
    fn wantSheet(p: *Page, n: *Node) Error!void {
        var b: [100]u8 = undefined;
        const rel = n.attrText("rel", &b) orelse return;
        if (std.ascii.findIgnoreCasePos(rel, 0, "stylesheet") == null) return;
        const u = (p.whole(n.attr("href") orelse return) catch return p.vm.outOfMemory()) orelse return;
        n.index = @intCast((p.sheet(u) catch return p.vm.outOfMemory()) + 1);
        p.doc.sheets_dirty = true;
    }
    fn sheet(p: *Page, u: []const u8) Oom!u32 {
        for (p.texts.slice(), 0..) |t, i| if (std.mem.eql(u8, t.url, u)) return @intCast(i);
        const i = try p.texts.add(&p.mem, .{ .url = u });
        if (std.mem.startsWith(u8, u, "data:") or std.mem.startsWith(u8, u, "blob:")) {
            const d = try p.inside(u);
            p.texts.items[i].words = if (d) |x| x.bytes else "";
            p.texts.items[i].state = .ready;
        } else _ = try p.want(.{ .style = i }, .{ .id = 0, .what = .style, .url = u });
        return i;
    }
    fn readSheets(p: *Page) Error!void {
        const s = &p.cas.sheets;
        p.doc.sheets_dirty = false;
        s.reset();
        try p.safe(s.add(@embedFile("ua.css"), .ua));
        var n: ?*Node = p.doc.node;
        s.tree = null;
        defer s.tree = null;
        while (n) |x| : (n = x.every(p.doc.node)) {
            if (x.isEl(.link) or x.isEl(.style)) s.tree = if (x.root().is.shadow) x.root() else null;
            if (x.isEl(.link)) {
                const t = p.sheetOf(x) orelse continue;
                if (t.state == .ready and !x.has("disabled")) try p.oneSheet(t.words, x);
            } else if (x.isEl(.style)) {
                const c = (try p.doc.textOf(x)).chars();
                const mark = p.work.used;
                defer p.work.used = mark;
                const b = p.work.alloc(u8, c.len() * 3) catch return p.vm.outOfMemory();
                try p.oneSheet(js.strings.toUtf8(c, b), x);
            }
        }
        // What a shadow tree adopted counts after its own sheets.
        n = p.doc.node;
        while (n) |x| : (n = x.every(p.doc.node)) if (x.is.shadow) if (x.data) |d| {
            const w = d.chars();
            s.tree = x;
            const mark = p.work.used;
            defer p.work.used = mark;
            const b = p.work.alloc(u8, w.len() * 3) catch return p.vm.outOfMemory();
            try p.oneSheet(js.strings.toUtf8(w, b), x);
        };
        try p.wantFonts();
    }
    fn oneSheet(p: *Page, words: []const u8, n: *Node) Error!void {
        const mark = p.work.used;
        defer p.work.used = mark;
        var mb: [300]u8 = undefined;
        const m = css.trim(n.attrText("media", &mb) orelse "");
        if (m.len == 0 or css.is(m, "all")) return p.sheetIn(words, .{ "", "" }, 0);
        return p.sheetIn(words, .{ p.joined(&.{ "@media ", m, "{" }) catch return p.vm.outOfMemory(), "}" }, 0);
    }
    fn joined(p: *Page, parts: []const []const u8) Oom![]const u8 {
        var n: usize = 0;
        for (parts) |x| n += x.len;
        const b = try p.work.alloc(u8, n);
        n = 0;
        for (parts) |x| {
            @memcpy(b[n..][0..x.len], x);
            n += x.len;
        }
        return b;
    }
    /// A sheet and those it takes in; `around` has the conditions it is under.
    fn sheetIn(p: *Page, words: []const u8, around: [2][]const u8, depth: u32) Error!void {
        const mark = p.work.used;
        defer p.work.used = mark;
        // @import comes before the rest, wherever it stands.
        if (std.mem.indexOf(u8, words, "@import") != null and depth < 8) {
            var i: usize = 0;
            while (std.mem.indexOfPos(u8, words, i, "@import")) |k| {
                const e = css.findAny(words, k, ";");
                i = e;
                const all = css.trim(words[k + 7 .. e]);
                var a = all;
                var rest: []const u8 = "";
                if (std.mem.startsWith(u8, a, "url(")) {
                    const z = css.closing(a, 3);
                    a = a[4..z];
                    rest = css.trim(all[@min(all.len, z + 1)..]);
                } else if (a.len > 0 and (a[0] == '"' or a[0] == '\'')) {
                    a = a[0..css.stringEnd(a, 0)];
                    rest = css.trim(all[a.len..]);
                }
                const u = (p.whole(try js.strings.utf8(&p.vm, css.unquote(css.trim(a)))) catch return p.vm.outOfMemory()) orelse continue;
                const k_sheet = p.sheet(u) catch return p.vm.outOfMemory();
                const t = p.texts.items[k_sheet];
                if (t.state != .ready) continue;
                const in = p.conditions(rest, around) catch return p.vm.outOfMemory();
                try p.sheetIn(t.words, in, depth + 1);
            }
        }
        const s = &p.cas.sheets;
        if (around[0].len == 0) return p.safe(s.add(words, .author));
        return p.safe(s.add(p.joined(&.{ around[0], words, around[1] }) catch return p.vm.outOfMemory(), .author));
    }
    /// What stands behind the address of an @import: a layer, supports(...)
    /// and the media, in this order.
    fn conditions(p: *Page, rest0: []const u8, around: [2][]const u8) Oom![2][]const u8 {
        var rest = rest0;
        var in = around;
        var layer: ?[]const u8 = null;
        if (std.ascii.startsWithIgnoreCase(rest, "layer(")) {
            const e = css.closing(rest, 5);
            layer = rest[6..e];
            rest = css.trim(rest[@min(rest.len, e + 1)..]);
        } else if (css.is(rest, "layer") or std.ascii.startsWithIgnoreCase(rest, "layer ")) {
            layer = "";
            rest = css.trim(rest[5..]);
        }
        if (std.ascii.startsWithIgnoreCase(rest, "supports(")) {
            const e = css.closing(rest, 8);
            in = .{ try p.joined(&.{ in[0], "@supports (", rest[9..e], "){" }), try p.joined(&.{ "}", in[1] }) };
            rest = css.trim(rest[@min(rest.len, e + 1)..]);
        }
        if (rest.len > 0) in = .{ try p.joined(&.{ in[0], "@media ", rest, "{" }), try p.joined(&.{ "}", in[1] }) };
        if (layer) |x| in = .{ try p.joined(&.{ in[0], "@layer ", x, "{" }), try p.joined(&.{ "}", in[1] }) };
        return in;
    }
    fn wantFonts(p: *Page) Error!void {
        const s = &p.cas.sheets;
        for (s.fonts.slice()) |f| {
            var family: []const u8 = "";
            var src: []const u8 = "";
            var range: []const u8 = "";
            var weight: f32 = 400;
            var italic = false;
            for (s.decls.items[f.decls..][0..f.n]) |d| {
                if (d.prop == .src) src = d.value else if (d.prop == .@"unicode-range") range = d.value else switch (d.prop) {
                    .@"font-family" => family = css.unquote(css.trim(d.value)),
                    .@"font-weight" => {
                        // (of two they are the ends of a range)
                        var w = std.mem.tokenizeScalar(u8, d.value, ' ');
                        weight = if (css.is(d.value, "bold")) 700 else st.number(w.next() orelse "") orelse 400;
                        if (w.next()) |x| weight = std.math.clamp(400, weight, @max(weight, st.number(x) orelse 400));
                    },
                    .@"font-style" => italic = !css.is(d.value, "normal"),
                    else => {},
                }
            }
            if (family.len == 0) continue;
            var i: usize = 0;
            var pick: []const u8 = "";
            while (std.mem.indexOfPos(u8, src, i, "url(")) |k| {
                const e = css.closing(src, k + 3);
                const a = css.unquote(css.trim(src[k + 4 .. @min(e, src.len)]));
                i = @min(src.len, e + 1);
                const next = src[i .. std.mem.indexOfScalarPos(u8, src, i, ',') orelse src.len];
                if (pick.len == 0 or std.mem.indexOf(u8, next, "truetype") != null or std.mem.indexOf(u8, next, "opentype") != null) pick = a;
            }
            if (pick.len == 0) continue;
            const u = (p.whole(try js.strings.utf8(&p.vm, pick)) catch return p.vm.outOfMemory()) orelse continue;
            p.wantFont(u, family, weight, italic, range) catch return p.vm.outOfMemory();
        }
    }
    fn wantFont(p: *Page, u: []const u8, family: []const u8, weight: f32, italic: bool, range: []const u8) Oom!void {
        for (p.fonts.slice()) |f| if (std.mem.eql(u8, f.url, u) and f.weight == weight and f.italic == italic and css.is(f.family, family)) return;
        const lower = try p.mem.dupe(family);
        for (lower) |*c| c.* = std.ascii.toLower(c.*);
        if (p.text.n_fonts == text.max_fonts) return p.once(.warn, "This page has too many fonts; some are left out.");
        var l: [300][2]u32 = undefined;
        var n: usize = 0;
        var it = std.mem.splitScalar(u8, range, ',');
        while (it.next()) |x| if (n < l.len) {
            l[n] = unicodes(css.trim(x)) orelse continue;
            n += 1;
        };
        _ = try p.fonts.add(&p.mem, .{ .url = u, .family = lower, .weight = weight, .italic = italic, .id = p.text.n_fonts });
        const r = try p.mem.alloc([2]u32, n);
        @memcpy(r, l[0..n]);
        p.text.add(.{ .family = lower, .weight = weight, .italic = italic, .bytes = "", .state = .away, .range = r });
    }
    /// U+26, U+0-7F, U+4??
    fn unicodes(s: []const u8) ?[2]u32 {
        if (s.len < 3 or s.len > 20 or s[1] != '+') return null;
        const t = s[2..];
        const cut = std.mem.indexOfScalar(u8, t, '-') orelse t.len;
        var a: [20]u8 = undefined;
        var b: [20]u8 = undefined;
        for (t, 0..) |c, i| {
            a[i] = if (c == '?') '0' else c;
            b[i] = if (c == '?') 'F' else c;
        }
        const lo = std.fmt.parseInt(u32, a[0..cut], 16) catch return null;
        return .{ lo, std.fmt.parseInt(u32, if (cut < t.len) b[cut + 1 .. t.len] else b[0..cut], 16) catch return null };
    }
    /// Fetches the fonts that letters asked for.
    fn askFonts(p: *Page) Oom!void {
        for (p.fonts.slice(), 0..) |*f, i| {
            if (f.state != .away or !p.text.fonts[f.id].wanted) continue;
            f.state = .loading;
            if (std.mem.startsWith(u8, f.url, "data:") or std.mem.startsWith(u8, f.url, "blob:")) {
                const d = try p.inside(f.url);
                p.take(.{ .font = @intCast(i) }, .{ .id = 0, .body = if (d) |x| x.bytes else "", .why = "nothing there" }, d != null) catch {};
            } else _ = try p.want(.{ .font = @intCast(i) }, .{ .id = 0, .what = .font, .url = f.url });
        }
    }
    /// A script wants a family before letters ask for it; all when empty.
    /// How many are still on their way.
    pub fn fontsBusy(p: *Page, family: []const u8) u32 {
        var n: u32 = 0;
        for (p.fonts.slice()) |*f| {
            const t = &p.text.fonts[f.id];
            if (family.len > 0 and css.is(f.family, family) and t.covers('a')) t.wanted = true;
            if (f.state == .loading or (f.state == .away and t.wanted)) n += 1;
        }
        return n;
    }

    // Sound, the microphone, the camera

    /// An element has something to play. `anew`: also when it had already.
    fn wantSound(p: *Page, n: *Node, anew: bool) Error!void {
        if (p.dead) return;
        _ = try p.vm.call(p.js[@intFromEnum(Hook.loads)], Value.undef, &.{ n.value(), Value.boolean(anew) });
    }
    pub fn mixer(p: *Page) Error!*sound.Mixer {
        if (p.sound) |m| return m;
        const m = sound.Mixer.create() catch return p.vm.outOfMemory();
        // (another thread reads it)
        @atomicStore(?*sound.Mixer, &p.sound, m, .release);
        return m;
    }
    /// The page wants to be heard. null: nobody has said yet whether it is.
    pub fn openSound(p: *Page) Error!?bool {
        const f = p.out.media orelse {
            p.once(.warn, "Nothing can be heard in this viewer.");
            return false;
        };
        const m = try p.mixer();
        p.sound_at = p.out.mono(p.out.ctx);
        if (!p.sound_on) {
            p.sound_on = true;
            m.heard = null;
            f(p.out.ctx, .open);
        }
        return m.heard;
    }
    /// Whether the page is heard now.
    pub fn heard(p: *Page, on: bool) void {
        const m = p.sound orelse return;
        if (!p.sound_on or p.parser == null) return;
        m.heard = on;
        p.vm.enter();
        _ = p.call(.heard, &.{Value.boolean(on)});
        for (p.frames.slice()) |x| if (x.made and !x.gone and x.page.sound_on) x.page.heard(on);
    }
    /// The answer to an `ask`.
    pub fn mediaGiven(p: *Page, g: Given) void {
        if (g.id != 0 and g.id == p.ask_id) {
            p.ask_id = 0;
            p.vm.enter();
            if (p.giveMedia(g) catch |e| blk: {
                p.fail(e);
                break :blk false;
            }) return;
        }
        // Nobody waits for it any more.
        for ([_]u32{ g.mic, g.camera }) |s| if (s != 0) p.stopStream(s);
    }
    fn giveMedia(p: *Page, g: Given) Error!bool {
        const vm = &p.vm;
        if (g.mic != 0) {
            const m = try p.mixer();
            m.lock.take();
            defer m.lock.give();
            if (m.streamOf(g.mic) == null) _ = m.openStream(g.mic, 1);
        }
        if (g.camera != 0) {
            const e = for (&p.eyes) |*x| {
                if (x.id == 0) break x;
            } else return false;
            const n = @as(usize, g.w) * g.h * 4;
            if (n == 0 or n > 64 << 20) return false;
            if (e.room.len < n) e.room = p.mem.alloc(u8, n) catch return vm.outOfMemory();
            e.* = .{ .id = g.camera, .room = e.room, .m = .{ .kind = .canvas, .w = g.w, .h = g.h, .nat_w = @floatFromInt(g.w), .nat_h = @floatFromInt(g.h), .px = e.room[0..n] } };
        }
        const r = p.call(.given, &.{ Value.count(g.id), Value.int(@intFromEnum(g.why)), Value.count(g.mic), Value.count(g.camera), Value.count(g.w), Value.count(g.h), Value.count(g.fps), try vm.str(g.mic_name), try vm.str(g.camera_name) }) orelse return false;
        return r.truthy();
    }
    /// A stream ends, and the outside hears of it.
    pub fn stopStream(p: *Page, id: u32) void {
        if (id == 0) return;
        p.closeStream(id);
        if (p.out.media) |f| f(p.out.ctx, .{ .stop = id });
    }
    fn closeStream(p: *Page, id: u32) void {
        if (p.sound) |m| {
            m.lock.take();
            defer m.lock.give();
            if (m.streamOf(id)) |i| m.closeStream(i);
        }
        // (elements that showed it keep its last picture)
        if (p.eyeOf(id)) |e| e.id = 0;
    }
    pub fn eyeOf(p: *Page, id: u32) ?*Eye {
        for (&p.eyes) |*e| if (id != 0 and e.id == id) return e;
        return null;
    }
    /// The device is gone, or the person stopped it.
    pub fn mediaEnded(p: *Page, id: u32) void {
        if (id == 0 or p.parser == null) return;
        p.vm.enter();
        _ = p.call(.gone, &.{Value.count(id)});
        p.closeStream(id);
    }
    pub fn mediaDevices(p: *Page, id: u32, l: []const Device) void {
        if (p.parser == null) return;
        p.vm.enter();
        p.giveDevices(id, l) catch |e| p.fail(e);
    }
    fn giveDevices(p: *Page, id: u32, l: []const Device) Error!void {
        const vm = &p.vm;
        const o = try vm.newArray(l.len);
        for (l) |d| try js.object.append(vm, o, Value.obj(try vm.arrayOf(&.{ Value.boolean(d.camera), try vm.str(d.id), try vm.str(d.name) })));
        _ = p.call(.devices, &.{ Value.count(id), Value.obj(o) });
    }
    /// A picture of a camera: blue, green, red, 255. It is copied.
    pub fn mediaPicture(p: *Page, id: u32, px: []const u8) void {
        const e = p.eyeOf(id) orelse return;
        if (px.len < e.m.px.len) return;
        const first = e.m.state != .ready;
        if (e.dark) {
            if (!first) return;
            var i: usize = 0;
            while (i + 4 <= e.m.px.len) : (i += 4) e.m.px[i..][0..4].* = .{ 0, 0, 0, 255 };
        } else @memcpy(e.m.px, px[0..e.m.px.len]);
        e.m.state = .ready;
        p.doc.soil(if (first) .layout else .paint);
        if (!first) return;
        p.vm.enter();
        _ = p.call(.film, &.{Value.count(id)});
    }
    /// All of the page that goes: nobody is to wait for it or hear it.
    fn endMedia(p: *Page) void {
        if (p.out.media) |f| {
            if (p.ask_id != 0) f(p.out.ctx, .{ .drop = p.ask_id });
            if (p.sound_on) f(p.out.ctx, .close);
        }
        if (p.sound) |m| m.clear();
    }
    fn stepSound(p: *Page) void {
        const m = p.sound orelse return;
        if (p.swept != p.vm.heap.collections) {
            p.swept = p.vm.heap.collections;
            m.lock.take();
            defer m.lock.give();
            m.sweep();
        }
        if (m.news.swap(false, .acquire)) _ = p.call(.rang, &.{});
        if (!p.sound_on) return;
        m.lock.take();
        const idle = m.idle();
        m.lock.give();
        const some = for (p.frames.slice()) |x| {
            if (x.made and x.page.sound_on) break true;
        } else false;
        if (some or !idle) p.sound_at = p.now else if (p.now - p.sound_at > 5000) {
            p.sound_on = false;
            p.out.media.?(p.out.ctx, .close);
        }
    }
    /// A click on the strip of <audio controls>.
    fn pressSound(p: *Page, n: *Node, x: f32) void {
        const r = p.rectOf(n) orelse return;
        const s = cascade.Cascade.of(n) orelse return;
        const t = paint.Paint.soundTrack(r, s.size);
        const what: i32 = if (x < r.x + 40) 0 else if (x > r.x + r.w - 40) 2 else if (t[1] > t[0] and x >= t[0] - 6 and x <= t[1] + 6) 1 else return;
        _ = p.call(.pressed, &.{ n.value(), Value.int(what), Value.num(if (what == 1) std.math.clamp((x - t[0]) / (t[1] - t[0]), 0, 1) else 0) });
    }
    /// Whether the page came in a way that nobody else could have changed.
    pub fn isSafe(p: *const Page) bool {
        if (p.boss) |w| return w.safe;
        if (p.outer) |f| if (f.inherits) return f.boss.isSafe();
        const u = url.cut(p.url) orelse return false;
        if (std.mem.eql(u8, u.protocol, "https:")) return true;
        if (!std.mem.eql(u8, u.protocol, "http:")) return false;
        for ([_][]const u8{ "localhost", "127.0.0.1", "[::1]" }) |h| if (std.mem.eql(u8, u.hostname, h)) return true;
        return std.mem.endsWith(u8, u.hostname, ".localhost");
    }

    // Addresses that hold their content

    pub const Data = struct { mime: []const u8, bytes: []const u8 };
    pub fn inside(p: *Page, u: []const u8) Oom!?Data {
        if (std.mem.startsWith(u8, u, "blob:")) {
            const r = p.call(.blob, &.{p.vm.str(u) catch return null}) orelse return null;
            const b = r.as(.typed) orelse return null;
            return .{ .mime = "", .bytes = try p.mem.dupe(js.object.typedBytes(b)) };
        }
        const comma = std.mem.indexOfScalar(u8, u, ',') orelse return null;
        var head = u[5..comma];
        const b64 = std.mem.endsWith(u8, head, ";base64");
        if (b64) head = head[0 .. head.len - 7];
        const raw = u[comma + 1 ..];
        const o = try p.mem.alloc(u8, raw.len);
        var n: usize = 0;
        var i: usize = 0;
        while (i < raw.len) : (i += 1) {
            var c = raw[i];
            if (c == '%' and i + 2 < raw.len) {
                if (std.fmt.parseInt(u8, raw[i + 1 ..][0..2], 16)) |x| {
                    c = x;
                    i += 2;
                } else |_| {}
            }
            o[n] = c;
            n += 1;
        }
        if (b64) n = (unbase64(o[0..n], o) orelse return null).len;
        return .{ .mime = if (head.len == 0) "text/plain" else head, .bytes = o[0..n] };
    }
    /// `out` may be `in`.
    pub fn unbase64(in: []const u8, out: []u8) ?[]u8 {
        var n: usize = 0;
        var acc: u32 = 0;
        var bits: u5 = 0;
        var ended = false;
        for (in) |c| {
            const x: u32 = switch (c) {
                'A'...'Z' => c - 'A',
                'a'...'z' => c - 'a' + 26,
                '0'...'9' => @as(u32, c - '0') + 52,
                '+', '-' => 62,
                '/', '_' => 63,
                ' ', '\t', '\r', '\n', 0xC => continue,
                '=' => {
                    ended = true;
                    continue;
                },
                else => return null,
            };
            if (ended) return null;
            acc = ((acc << 6) | x) & 0xFFFFFF;
            bits += 6;
            if (bits >= 8) {
                bits -= 8;
                out[n] = @truncate(acc >> bits);
                n += 1;
            }
        }
        return out[0..n];
    }

    // Pictures

    fn wantImage(p: *Page, n: *Node) Error!void {
        const src = p.bestImage(n) orelse {
            if (n.extra != null) p.doc.soil(.layout);
            n.extra = null;
            return;
        };
        if (!n.is.started and n.attrIs("loading", "lazy")) {
            // Asked for when it comes near the window
            if (n.extra == @as(?*anyopaque, @ptrCast(&p.later))) return;
            n.extra = &p.later;
            p.doc.soil(.layout);
            const w = &p.vm.extra_roots[28];
            if (w.isUndef()) w.* = Value.obj(try p.vm.newArray(0));
            return js.object.append(&p.vm, w.asObj(), n.value());
        }
        const u = (p.whole(src) catch return p.vm.outOfMemory()) orelse return;
        const i = p.pictureAt(u) catch return p.vm.outOfMemory();
        const q = p.pics.items[i];
        n.extra = &q.m;
        if (q.m.state == .broken and q.tries < 3 and !p.isHere(u)) {
            q.tries += 1;
            q.m.state = .loading;
            p.askPicture(i) catch return p.vm.outOfMemory();
        }
        p.doc.soil(.layout);
        if (q.m.state != .loading) {
            // Told of a little later, as if it had come from outside
            const f = try p.vm.native("", bind.imageThere, 0);
            f.d.native.data = n.value();
            _ = p.timer(Value.obj(f), 0, false) catch return p.vm.outOfMemory();
        } else {
            // (nodes outside of the document are found by this list)
            const w = p.vm.extra_roots[20];
            if (w.isUndef()) p.vm.extra_roots[20] = Value.obj(try p.vm.newArray(0));
            try js.object.append(&p.vm, p.vm.extra_roots[20].asObj(), n.value());
        }
    }
    /// Asks for the pictures that wait until they are near the window.
    fn nearOnes(p: *Page) Error!void {
        const l = p.vm.extra_roots[28].object() orelse return;
        const n_all = js.object.itemsOf(l).len;
        var kept: usize = 0;
        for (0..n_all) |i| {
            const x = js.object.itemsOf(l)[i];
            const n = Node.from(x) orelse continue;
            if (n.extra != @as(?*anyopaque, @ptrCast(&p.later))) continue;
            if (p.isNear(n, 1250)) {
                n.is.started = true;
                try p.wantImage(n);
            } else {
                js.object.itemsOf(l)[kept] = x;
                kept += 1;
            }
        }
        if (kept < n_all) try js.object.setLength(&p.vm, l, @intCast(kept));
    }
    fn isNear(p: *Page, n: *Node, far: f32) bool {
        const b = (if (n.is.connected) boxes.of(n) else null) orelse return false;
        return b.ay < p.opt.h + far and b.ay + b.h > -far and b.ax < p.opt.w + far and b.ax + b.w > -far;
    }
    /// The outside takes one request after the other: what lies in the window
    /// is not to wait for all that lies below it.
    fn askPicture(p: *Page, i: u32) Oom!void {
        if (p.picturesOut() >= pictures_at_once) {
            _ = try p.held.add(&p.mem, i);
        } else _ = try p.want(.{ .picture = i }, .{ .id = 0, .what = .picture, .url = p.pics.items[i].url });
    }
    fn picturesOut(p: *const Page) u32 {
        var n: u32 = 0;
        for (p.wants.slice()) |w| if (w.for_ == .picture) {
            n += 1;
        };
        return n;
    }
    fn askHeld(p: *Page) Oom!void {
        while (p.held.n > 0 and p.picturesOut() < pictures_at_once) {
            const l = p.held.slice();
            const nth = for (l, 0..) |x, k| {
                if (p.pics.items[x].near) break k;
            } else 0;
            const pic = l[nth];
            std.mem.copyForwards(u32, l[nth .. l.len - 1], l[nth + 1 ..]);
            p.held.n -= 1;
            try p.askPicture(pic);
        }
    }
    /// Which of the pictures that are still to come lie in the window.
    fn markNear(p: *Page) void {
        const l = p.vm.extra_roots[20].object() orelse return;
        for (js.object.itemsOf(l)) |x| {
            const n = Node.from(x) orelse continue;
            const e = n.extra orelse continue;
            if (e == @as(*anyopaque, @ptrCast(&p.later)) or !p.isNear(n, 0)) continue;
            const m: *Media = @ptrCast(@alignCast(e));
            const q: *Pic = @alignCast(@fieldParentPtr("m", m));
            q.near = true;
        }
    }
    /// Said once: a page that looks unfinished may only be waiting.
    fn tellSlow(p: *Page) void {
        var n: [3]u32 = @splat(0);
        for (p.wants.slice()) |w| switch (w.for_) {
            .free, .frame, .worker => {},
            .picture => n[0] += 1,
            .script, .style, .module, .font => n[1] += 1,
            .call => n[2] += 1,
        };
        p.told_slow = true;
        if (n[0] + n[1] == 0) return;
        var b: [300]u8 = undefined;
        p.say(.info, std.fmt.bufPrint(&b, "After 15 seconds there is still no answer for {d} pictures ({d} more wait for their turn), {d} scripts, sheets and fonts, and {d} requests of scripts.", .{ n[0], p.held.n, n[1], n[2] }) catch unreachable);
    }
    /// The source that suits the window.
    fn bestImage(p: *Page, n: *Node) ?*js.String {
        if (n.parent) |q| if (q.isEl(.picture)) {
            var k = q.first;
            while (k) |x| : (k = x.next) {
                if (x == n) break;
                if (!x.isEl(.source)) continue;
                var b: [200]u8 = undefined;
                if (x.attrText("media", &b)) |m| if (!css.mediaList(m, p.cas.media)) continue;
                if (x.attrText("type", &b)) |t| if (std.mem.indexOf(u8, t, "avif") != null or std.mem.indexOf(u8, t, "jxl") != null) continue;
                if (x.attr("srcset")) |s| if (p.fromSet(s, x)) |r| return r;
            }
        };
        if (n.attr("srcset")) |s| if (p.fromSet(s, n)) |r| return r;
        const s = n.attr("src") orelse return null;
        return if (s.len == 0) null else s;
    }
    fn fromSet(p: *Page, s: *js.String, n: *Node) ?*js.String {
        const mark = p.work.used;
        defer p.work.used = mark;
        var sb: [600]u8 = undefined;
        const wide = @max(1, (if (n.attrText("sizes", &sb)) |x| css.widthIn(x, p.cas.media) else null) orelse p.opt.w);
        const t = js.strings.toUtf8(s.chars(), p.work.alloc(u8, s.len * 3) catch return null);
        var best: []const u8 = "";
        var score: f64 = -1;
        var i: usize = 0;
        while (i < t.len) {
            while (i < t.len and (css.isSpace(t[i]) or t[i] == ',')) i += 1;
            const from = i;
            while (i < t.len and !css.isSpace(t[i])) i += 1;
            var u = t[from..i];
            var d: f64 = 1;
            if (std.mem.endsWith(u8, u, ",")) u = u[0 .. u.len - 1] else {
                const e = std.mem.indexOfScalarPos(u8, t, i, ',') orelse t.len;
                const w = css.trim(t[i..e]);
                if (js.strings.decimalPrefix(w)) |x| d = if (std.mem.endsWith(u8, w, "w")) x.x / wide else x.x;
                i = e;
            }
            if (u.len == 0) continue;
            // The smallest that is enough
            const q: f64 = if (d >= p.opt.dpr) 1000 - d else d;
            if (q > score) {
                score = q;
                best = u;
            }
        }
        return if (best.len > 0) js.strings.utf8(&p.vm, best) catch null else null;
    }
    pub fn pictureAt(p: *Page, u: []const u8) Oom!u32 {
        for (p.pics.slice(), 0..) |q, i| if (std.mem.eql(u8, q.url, u)) return @intCast(i);
        const q = &(try p.mem.alloc(Pic, 1))[0];
        q.* = .{ .url = u };
        const i = try p.pics.add(&p.mem, q);
        if (p.isHere(u)) {
            q.m.state = .broken;
            if (try p.inside(u)) |d| p.decode(q, d.bytes);
        } else try p.askPicture(i);
        return i;
    }
    fn pictureFor(ctx: ?*anyopaque, u: []const u8) ?*Media {
        const p = self(ctx);
        if (u.len == 0 or u[0] == '#') return null; // (a part of this page is no picture)
        const mark = p.work.used;
        defer p.work.used = mark;
        const a = url.join(p.work.alloc(u8, (u.len + p.base.len) * 3 + 100) catch return null, u, p.base) orelse return null;
        for (p.pics.slice()) |q| if (std.mem.eql(u8, q.url, a)) return &q.m;
        const i = p.pictureAt(p.mem.dupe(a) catch return null) catch return null;
        return &p.pics.items[i].m;
    }
    fn mediaOf(ctx: ?*anyopaque, n: *Node, _: f32, _: f32) ?*Media {
        return @ptrCast(@alignCast(n.extra orelse return self(ctx).posterOf(n)));
    }
    /// What a video shows before it plays.
    fn posterOf(p: *Page, n: *Node) ?*Media {
        if (!n.isEl(.video)) return null;
        const c = (n.attr("poster") orelse return null).chars();
        const mark = p.work.used;
        defer p.work.used = mark;
        return pictureFor(p, css.trim(js.strings.toUtf8(c, p.work.alloc(u8, c.len() * 3) catch return null)));
    }
    /// The bytes of a picture become pixels.
    fn decode(p: *Page, q: *Pic, data: []const u8) void {
        q.m.state = .broken;
        const mark = p.work.used;
        defer p.work.used = mark;
        p.decodeIn(&q.m, data) catch |e| {
            var b: [700]u8 = undefined;
            p.say(.warn, std.fmt.bufPrint(&b, "This picture cannot be shown ({s}): {s}", .{ @errorName(e), q.url[0..@min(q.url.len, 300)] }) catch "A picture cannot be shown");
        };
    }
    fn decodeIn(p: *Page, m: *Media, data: []const u8) !void {
        const lead = std.mem.trimStart(u8, data[0..@min(data.len, 1000)], "\xEF\xBB\xBF \t\r\n");
        if (std.mem.startsWith(u8, lead, "<svg") or std.mem.startsWith(u8, lead, "<?xml") or std.mem.startsWith(u8, lead, "<!")) {
            const src = try p.mem.dupe(data);
            const d = try svg.Document.parse(src, try p.work.alloc(u8, svg.storageFor(src)));
            const s = d.size();
            m.svg = src;
            m.nat_w = s.w;
            m.nat_h = s.h;
            try p.drawSvg(m, @max(1, s.w * p.opt.dpr), @max(1, s.h * p.opt.dpr));
            m.state = .ready;
            return;
        }
        if (std.mem.startsWith(u8, data, "GIF8")) {
            const i = try gif.info(data);
            m.px = try p.pixelRoom(i.w * i.h * 4);
            var k = gif.Movie{ .d = data };
            const t = try k.next(m.px, &p.work);
            if (t != null and k.at < data.len and data[k.at] != 0x3B) {
                k.d = try p.mem.dupe(data);
                k.due = p.now + @as(f64, @floatFromInt(t.?));
                k.kept = try p.pixelRoom(m.px.len);
                m.movie = &(try p.mem.alloc(gif.Movie, 1))[0];
                m.movie.?.* = k;
            }
            m.w = @intCast(i.w);
            m.h = @intCast(i.h);
        } else if (std.mem.startsWith(u8, data, "\x89PNG")) {
            const i = try png.readInfo(data);
            const n = @as(usize, i.width) * i.height;
            if (n > picture.max_pixels) return error.TooLarge;
            m.px = try p.pixelRoom(n * 4);
            _ = try png.decode(data, try p.work.alloc(u8, data.len), try p.work.alloc(u8, try png.rawBytes(i)), m.px);
            m.w = @intCast(i.width);
            m.h = @intCast(i.height);
        } else if (if (@hasDecl(picture, "webp")) try p.clearWebp(m, data) else false) {} else {
            const i = try picture.examine(data);
            const w = try p.work.alloc(u64, i.work_bytes / 8 + 1);
            const rgb = try picture.decode(data, &i, std.mem.sliceAsBytes(w));
            const n = i.width() * i.height();
            m.px = try p.pixelRoom(n * 4);
            for (0..n) |k| m.px[k * 4 ..][0..4].* = .{ rgb[k * 3], rgb[k * 3 + 1], rgb[k * 3 + 2], 255 };
            m.w = @intCast(i.width());
            m.h = @intCast(i.height());
        }
        m.nat_w = @floatFromInt(m.w);
        m.nat_h = @floatFromInt(m.h);
        try p.halve(m);
        m.state = .ready;
    }
    /// A WebP that can be seen through; false: it is none. (`picture` lays
    /// everything on white.)
    fn clearWebp(p: *Page, m: *Media, data: []const u8) !bool {
        if (!picture.webp.isWebp(data)) return false;
        const i = try picture.webp.readInfo(data);
        if (!i.alpha) return false;
        if (@as(u64, i.width) * i.height > picture.max_pixels) return error.TooLarge;
        m.px = try p.pixelRoom(i.outBytes());
        try picture.webp.decode(&i, try p.work.alloc(u8, i.workBytes()), m.px);
        m.w = i.width;
        m.h = i.height;
        return true;
    }
    /// Smaller versions, for showing it small without glitter.
    fn halve(p: *Page, m: *Media) Oom!void {
        var from = m.px;
        var w = m.w;
        var h = m.h;
        for (&m.halves) |*o| {
            if (w < 32 or h < 32) break;
            const nw = w / 2;
            const nh = h / 2;
            const to = o.* orelse try p.pixelRoom(@as(usize, nw) * nh * 4);
            for (0..nh) |y| for (0..nw) |x| {
                var s: @Vector(4, u32) = @splat(0);
                for (0..2) |j| for (0..2) |i| {
                    const q: @Vector(4, u32) = @as(@Vector(4, u8), from[((y * 2 + j) * w + x * 2 + i) * 4 ..][0..4].*);
                    s += q * @Vector(4, u32){ q[3], q[3], q[3], 1 };
                };
                const a = s[3];
                to[(y * nw + x) * 4 ..][0..4].* = if (a == 0) .{ 0, 0, 0, 0 } else .{ @intCast(s[0] / a), @intCast(s[1] / a), @intCast(s[2] / a), @intCast(a / 4) };
            };
            o.* = to;
            from = to;
            w = nw;
            h = nh;
        }
    }
    /// Pixels that a canvas gave back are used again.
    pub fn pixelRoom(p: *Page, n: usize) Oom![]u8 {
        var best: ?usize = null;
        for (p.pixels.slice(), 0..) |x, i| if (x.len >= n and x.len <= n * 2 + 4096 and (best == null or x.len < p.pixels.items[best.?].len)) {
            best = i;
        };
        if (best) |i| {
            const x = p.pixels.items[i];
            p.pixels.n -= 1;
            p.pixels.items[i] = p.pixels.items[p.pixels.n];
            return x[0..n];
        }
        return p.mem.alloc(u8, n);
    }
    fn drawSvg(p: *Page, m: *Media, w: f32, h: f32) !void {
        const pw: u32 = @intFromFloat(@min(4096, @ceil(w)));
        const ph: u32 = @intFromFloat(@min(4096, @ceil(h)));
        const mark = p.work.used;
        defer p.work.used = mark;
        if (m.px.len > 0) _ = p.pixels.add(&p.mem, m.px) catch {};
        m.px = try p.pixelRoom(@as(usize, pw) * ph * 4);
        @memset(m.px, 0);
        const room = svg.scratchFor(pw, ph, 3) + svg.storageFor(m.svg);
        _ = try svg.render(m.svg, .{ .px = m.px, .width = pw, .height = ph, .stride = @as(usize, pw) * 4 }, .{}, try p.work.alloc(u8, room));
        m.kind = .drawing;
        m.w = pw;
        m.h = ph;
        m.drawn_w = pw;
        m.drawn_h = ph;
    }
    fn pictureCame(p: *Page, q: *Pic) Error!void {
        p.doc.soil(.layout);
        if (q.m.state == .loading) q.m.state = .broken;
        const l = p.vm.extra_roots[20].object() orelse return;
        const all = try p.vm.arrayOf(js.object.itemsOf(l));
        try js.object.setLength(&p.vm, l, 0);
        for (0..all.d.array.used) |i| {
            const x = js.object.itemsOf(all)[i];
            const n = Node.from(x) orelse continue;
            if (n.extra != @as(?*anyopaque, @ptrCast(&q.m))) {
                if (n.extra != null) try js.object.append(&p.vm, l, x);
                continue;
            }
            p.simple(n, if (q.m.state == .ready) "load" else "error", false);
        }
    }
    fn natural(ctx: ?*anyopaque, n: *Node) ?boxes.Natural {
        if (n.ns == .svg) return drawing.natural(n);
        if (n.isEl(.canvas)) {
            const w: f32 = @floatCast(@max(0, n.attrNum("width") orelse 300));
            const h: f32 = @floatCast(@max(0, n.attrNum("height") orelse 150));
            return .{ .w = @floor(w), .h = @floor(h) };
        }
        const none: ?boxes.Natural = if (n.isEl(.video)) .{ .w = 300, .h = 150 } else null;
        const m: *Media = mediaOf(ctx, n, 0, 0) orelse return none;
        if (n.isEl(.iframe) or m.state != .ready) return none;
        return .{ .w = m.nat_w, .h = m.nat_h };
    }

    // ── Scripts ─────────────────────────────────────────────────────────────

    /// A script that is to run. `parsing`: the parser met it; true: it waits.
    pub fn takeScript(p: *Page, n: *Node, parsing: bool) Error!void {
        var tb: [60]u8 = undefined;
        const kind = css.trim(n.attrText("type", &tb) orelse "");
        const typed = isTyped(kind);
        const module_ = css.is(kind, "module") or (typed and n.attrIs("data-type", "module"));
        if (css.is(kind, "importmap")) {
            n.is.started = true;
            return p.importMap(n);
        }
        if (!(kind.len == 0 or typed or module_ or std.ascii.findIgnoreCasePos(kind, 0, "javascript") != null or std.ascii.findIgnoreCasePos(kind, 0, "ecmascript") != null)) return;
        const src = n.attr("src");
        if (src == null and n.first == null) return;
        n.is.started = true;
        if (p.mute()) return p.once(.warn, "The sandbox of a page inside of the page allows it no scripts.");
        if (n.has("nomodule") and !module_) return;

        var s = Script{ .node = n, .how = if (module_) .module else if (typed) .later else .now, .lang = langOf(n, kind, "") };
        if (src) |x| {
            const u = (p.whole(x) catch return p.vm.outOfMemory()) orelse {
                p.say(.@"error", "A script has an address that leads nowhere.");
                return;
            };
            s.name = u;
            s.lang = langOf(n, kind, u);
            if (!module_) {
                if (!parsing or n.has("async")) s.how = .any else if (n.has("defer") or typed) s.how = .later;
                if (p.isHere(u)) {
                    const d = (p.inside(u) catch return p.vm.outOfMemory());
                    s.src = if (d) |q| q.bytes else "";
                    s.state = .ready;
                }
            }
        } else {
            const c = (try p.doc.textOf(n)).chars();
            const b = p.mem.alloc(u8, js.strings.utf8Len(c)) catch return p.vm.outOfMemory();
            s.src = js.strings.toUtf8(c, b);
            s.name = p.url;
            s.state = .ready;
            if (!parsing and !module_ and !typed) s.how = .any;
        }
        if (module_) {
            const inline_ = src == null;
            const i = p.mods.add(&p.mem, .{ .url = s.name, .lang = s.lang, .line = if (inline_) @intCast(@max(1, n.index)) else 1 }) catch return p.vm.outOfMemory();
            if (inline_) {
                p.moduleCame(i, s.src);
                s.mod = i;
            } else {
                p.mods.n -= 1;
                s.mod = p.moduleIn(s.name, s.lang) catch return p.vm.outOfMemory();
            }
            s.state = .waiting;
        }
        const k = p.scripts.add(&p.mem, s) catch return p.vm.outOfMemory();
        if (module_) return p.tryModules();
        const q = &p.scripts.items[k];
        if (q.state == .waiting) {
            if (s.how == .now) p.blocked = n;
            _ = p.want(.{ .script = n }, .{ .id = 0, .what = .script, .url = s.name }) catch return p.vm.outOfMemory();
        } else if (s.how == .now or s.how == .any) try p.runNow(q) else if (p.parsed) try p.runNow(q);
    }
    fn has(s: []const u8, w: []const u8) bool {
        return std.ascii.findIgnoreCasePos(s, 0, w) != null;
    }
    /// Types of scripts that browsers pass over and tools translate.
    fn isTyped(kind: []const u8) bool {
        return has(kind, "babel") or has(kind, "jsx") or has(kind, "tsx") or has(kind, "typescript") or css.is(kind, "text/ts");
    }
    /// The language of a script, from its type, its attributes or its address.
    fn langOf(n: *const Node, kind: []const u8, address: []const u8) js.Lang {
        var b: [80]u8 = undefined;
        const by = langAt(address);
        const ts = by == .ts or by == .tsx or has(kind, "typescript") or css.is(kind, "text/ts") or
            has(n.attrText("data-presets", &b) orelse "", "typescript") or n.attrIs("lang", "ts");
        if (has(kind, "tsx") or n.attrIs("lang", "tsx")) return .tsx;
        const jsx = by == .jsx or by == .tsx or has(kind, "babel") or has(kind, "jsx");
        return if (ts) (if (jsx) .tsx else .ts) else if (jsx) .jsx else .js;
    }
    fn langAt(address: []const u8) js.Lang {
        const path = address[0 .. std.mem.findAny(u8, address, "?#") orelse address.len];
        if (std.mem.startsWith(u8, path, "data:")) return .js;
        if (std.mem.endsWith(u8, path, ".jsx")) return .jsx;
        if (std.mem.endsWith(u8, path, ".tsx")) return .tsx;
        if (std.mem.endsWith(u8, path, ".ts") or std.mem.endsWith(u8, path, ".mts")) return .ts;
        return .js;
    }
    fn runNow(p: *Page, s: *Script) Error!void {
        const n = s.node;
        const ok = s.state == .ready;
        const src = s.src;
        const outside = n.attr("src") != null;
        s.state = .failed;
        s.src = "";
        if (ok) {
            p.runScript(src, s.name, if (outside) 1 else @intCast(@max(1, n.index)), s.lang, n);
        }
        if (outside) p.simple(n, if (ok) "load" else "error", false);
    }
    fn importMap(p: *Page, n: *Node) Error!void {
        const v0 = js.json.parse(&p.vm, try p.doc.textOf(n)) catch |e| {
            if (e == error.Stop) return e;
            return p.say(.@"error", "The import map is not valid JSON.");
        };
        const m = (try p.vm.getName(v0, "imports")).object() orelse return;
        const names = try js.object.keys(&p.vm, m, .{ .only_enumerable = true });
        for (0..names.d.array.used) |i| {
            const k = js.object.itemsOf(names)[i];
            const to = try p.vm.toFlat(try p.vm.get(Value.obj(m), try js.strings.keyOf(&p.vm, k)));
            const from = (try p.vm.toFlat(k)).chars();
            const fb = p.mem.alloc(u8, from.len() * 3) catch return p.vm.outOfMemory();
            _ = p.imports.add(&p.mem, .{ .from = js.strings.toUtf8(from, fb), .to = (p.whole(to) catch return p.vm.outOfMemory()) orelse continue }) catch return p.vm.outOfMemory();
        }
    }
    /// What a module means by a name; `from` is its own address.
    fn moduleUrl(p: *Page, name: []const u8, from: []const u8) Oom!?[]const u8 {
        var best: ?Entry = null;
        for (p.imports.slice()) |e| {
            if (std.mem.eql(u8, e.from, name)) return e.to;
            if (std.mem.endsWith(u8, e.from, "/") and std.mem.startsWith(u8, name, e.from) and (best == null or e.from.len > best.?.from.len)) best = e;
        }
        if (best) |e| {
            const u = try p.mem.alloc(u8, e.to.len + name.len);
            @memcpy(u[0..e.to.len], e.to);
            @memcpy(u[e.to.len..][0 .. name.len - e.from.len], name[e.from.len..]);
            return u[0 .. e.to.len + name.len - e.from.len];
        }
        if (url.schemeEnd(name) == null and !std.mem.startsWith(u8, name, "/") and !std.mem.startsWith(u8, name, ".")) return null;
        const mark = p.work.used;
        defer p.work.used = mark;
        const u = url.join(try p.work.alloc(u8, (name.len + from.len) * 3 + 100), name, from) orelse return null;
        return try p.mem.dupe(u);
    }
    fn module(p: *Page, u: []const u8) Oom!u32 {
        return p.moduleIn(u, langAt(u));
    }
    fn moduleIn(p: *Page, u: []const u8, lang: js.Lang) Oom!u32 {
        for (p.mods.slice(), 0..) |m, i| if (std.mem.eql(u8, m.url, u) and !std.mem.eql(u8, u, p.url)) return @intCast(i);
        const i = try p.mods.add(&p.mem, .{ .url = u, .lang = lang });
        if (p.isHere(u)) {
            if (try p.inside(u)) |d| p.moduleCame(i, d.bytes) else p.mods.items[i].state = .failed;
        } else if (std.mem.startsWith(u8, u, "global:")) {
            // React and the like that a script has put there already
            if (p.known(u[7..])) |v0| {
                p.mods.items[i].obj = v0;
                p.mods.items[i].state = .ready;
                p.mods.items[i].joined = true;
            } else p.mods.items[i].state = .failed;
        } else _ = try p.want(.{ .module = i }, .{ .id = 0, .what = .script, .url = u });
        return i;
    }
    /// import "./part" may mean part.ts: asks for the next of these.
    fn nextEnding(p: *Page, i: u32) Oom!bool {
        const m = &p.mods.items[i];
        const endings = [_][]const u8{ ".ts", ".tsx", ".js", ".jsx" };
        const from = if (std.mem.lastIndexOfScalar(u8, m.url, '/')) |k| k + 1 else 0;
        const name = m.url[from..];
        if (!m.guess or m.tries == endings.len or name.len == 0 or std.mem.findAny(u8, name, ".?#") != null) return false;
        const u = try p.mem.alloc(u8, m.url.len + endings[m.tries].len);
        @memcpy(u[0..m.url.len], m.url);
        @memcpy(u[m.url.len..], endings[m.tries]);
        m.tries += 1;
        m.lang = langAt(u);
        _ = try p.want(.{ .module = i }, .{ .id = 0, .what = .script, .url = u });
        return true;
    }
    /// Libraries whose scripts leave a global object, as modules: the name of
    /// the module, and where the object is. A name that ends with "*" stands
    /// for all that go on from there.
    const globals = [_]struct { []const u8, []const u8 }{
        .{ "react", "React" },               .{ "react-dom", "ReactDOM" },              .{ "react-dom/client", "ReactDOM" },
        .{ "recharts", "Recharts" },         .{ "prop-types", "PropTypes" },            .{ "lucide-react", "LucideReact" },
        .{ "three", "THREE" },               .{ "chart.js", "Chart" },                  .{ "chart.js/auto", "Chart" },
        .{ "chart.js/helpers", "Chart.helpers" }, .{ "d3", "d3" },                      .{ "d3-*", "d3" },
        .{ "framer-motion", "Motion" },      .{ "motion", "Motion" },                   .{ "motion/react", "Motion" },
        .{ "lodash", "_" },                  .{ "lodash-es", "_" },                     .{ "lodash/*", "_" },
        .{ "lodash-es/*", "_" },             .{ "date-fns", "dateFns" },                .{ "date-fns/*", "dateFns" },
        .{ "dayjs", "dayjs" },               .{ "clsx", "clsx" },                       .{ "classnames", "classNames" },
        .{ "papaparse", "Papa" },            .{ "marked", "marked" },                   .{ "uuid", "uuid" },
    };
    /// The object that stands for a module, and the one part of it that is
    /// asked for ("lodash/debounce"), or "".
    const Known = struct { at: *Object, part: []const u8 };
    fn standing(p: *Page, name: []const u8) ?Known {
        const vm = &p.vm;
        for (globals) |g| {
            const open_ = std.mem.endsWith(u8, g[0], "*");
            const stem = g[0][0 .. g[0].len - @intFromBool(open_)];
            if (if (open_) !std.mem.startsWith(u8, name, stem) or name.len == stem.len else !std.mem.eql(u8, name, stem)) continue;
            var o: *Object = vm.global;
            var path = std.mem.splitScalar(u8, g[1], '.');
            while (path.next()) |word| o = (vm.getName(Value.obj(o), word) catch return null).object() orelse return null;
            if (!open_ or std.mem.endsWith(u8, stem, "-")) return .{ .at = o, .part = "" };
            // (".js" is how some write it; a part that is not there is no module)
            const rest = name[stem.len..];
            const part = rest[0 .. rest.len - @as(usize, if (std.mem.endsWith(u8, rest, ".js")) 3 else 0)];
            _ = (vm.getName(Value.obj(o), part) catch return null).object() orelse return null;
            return .{ .at = o, .part = part };
        }
        return null;
    }
    fn known(p: *Page, name: []const u8) ?Value {
        const vm = &p.vm;
        const k0 = p.standing(name) orelse return null;
        const c = vm.newObject() catch return null;
        if (k0.part.len > 0) {
            const one = vm.getName(Value.obj(k0.at), k0.part) catch return null;
            vm.setName(c, k0.part, one) catch return null;
            vm.setName(c, "default", one) catch return null;
            return Value.obj(js.module.synthetic(vm, c) catch return null);
        }
        const o = k0.at;
        const names = js.object.keys(vm, o, .{ .only_enumerable = true }) catch return null;
        for (0..names.d.array.used) |i| {
            const k = js.strings.keyOf(vm, js.object.itemsOf(names)[i]) catch return null;
            js.object.set(vm, c, k, vm.get(Value.obj(o), k) catch return null, .{}) catch return null;
        }
        // (some say themselves what they are by default)
        if (js.object.find(c, vm.key("default") catch return null) == null) vm.setName(c, "default", Value.obj(o)) catch return null;
        return Value.obj(js.module.synthetic(vm, c) catch return null);
    }
    fn moduleCame(p: *Page, i: u32, src: []const u8) void {
        const vm = &p.vm;
        const lang = p.mods.items[i].lang;
        const o = js.module.compile(vm, src, p.mods.items[i].url, p.mods.items[i].line, lang) catch |e| {
            p.mods.items[i].state = .failed;
            return p.fail(e);
        };
        p.mods.items[i].obj = Value.obj(o);
        p.mods.items[i].state = .ready;
        const l = js.module.requests(o);
        for (0..l.len) |k| {
            const name = p.nameText(js.module.requests(o)[k]) catch return p.halt();
            const u = p.request(name, p.mods.items[i].url) catch return p.halt();
            if (u == null) {
                p.mods.items[i].state = .failed;
                var b: [600]u8 = undefined;
                p.say(.@"error", std.fmt.bufPrint(&b, "The module \"{s}\" has no address: write a whole one, or give an import map.", .{name[0..@min(name.len, 400)]}) catch "A module has no address");
                return;
            }
            const d = p.module(u.?) catch return p.halt();
            if (lang != .js) p.mods.items[d].guess = true;
        }
    }
    fn request(p: *Page, name: []const u8, from: []const u8) Oom!?[]const u8 {
        if (try p.moduleUrl(name, from)) |u| return u;
        if (p.standing(name) == null) return null;
        const u = try p.mem.alloc(u8, 7 + name.len);
        @memcpy(u[0..7], "global:");
        @memcpy(u[7..], name);
        return u;
    }
    fn nameText(p: *Page, v0: Value) Error![]const u8 {
        const c = (try p.vm.toFlat(v0)).chars();
        return js.strings.toUtf8(c, p.mem.alloc(u8, c.len() * 3) catch return p.vm.outOfMemory());
    }
    const State = enum { waits, ready, failed };
    /// Whether a module and all it asks for are there.
    fn whole2(p: *Page, i: u32, seen: []bool) Error!State {
        if (seen[i]) return .ready;
        seen[i] = true;
        const m = p.mods.items[i];
        if (m.state == .loading) return .waits;
        if (m.state == .failed) return .failed;
        if (m.joined) return .ready;
        const o = m.obj.asObj();
        var out = State.ready;
        for (0..js.module.requests(o).len) |k| {
            const u = (p.request(try p.nameText(js.module.requests(o)[k]), m.url) catch return p.vm.outOfMemory()) orelse return .failed;
            switch (try p.whole2(p.module(u) catch return p.vm.outOfMemory(), seen)) {
                .ready => {},
                .failed => return .failed,
                .waits => out = .waits,
            }
        }
        return out;
    }
    fn joinUp(p: *Page, i: u32) Error!void {
        const m = &p.mods.items[i];
        if (m.joined) return;
        m.joined = true;
        const o = m.obj.asObj();
        const base = m.url;
        for (0..js.module.requests(o).len) |k| {
            const d = p.module((p.request(try p.nameText(js.module.requests(o)[k]), base) catch return p.vm.outOfMemory()).?) catch return p.vm.outOfMemory();
            try p.joinUp(d);
            try js.module.answer(&p.vm, o, p.mods.items[d].obj.asObj());
        }
    }
    fn check(p: *Page, i: u32) Error!State {
        const mark = p.work.used;
        defer p.work.used = mark;
        const seen = p.work.alloc(bool, 4096) catch return p.vm.outOfMemory();
        @memset(seen, false);
        if (p.mods.n >= 4096) return p.vm.throw(.Error, "Too many modules", .{});
        return p.whole2(i, seen);
    }
    fn startModule(p: *Page, i: u32) Error!Value {
        try p.joinUp(i);
        return Value.obj(try js.module.start(&p.vm, p.mods.items[i].obj.asObj()));
    }
    /// Runs the module scripts whose turn it is, and answers import().
    fn tryModules(p: *Page) Error!void {
        const l = p.vm.extra_roots[21].object();
        if (l) |list| {
            // [promise functions' target, module number]
            var k: usize = 0;
            while (k < list.d.array.used) {
                const x = js.object.itemsOf(list)[k].asObj();
                const promise_ = js.object.itemsOf(x)[0].asObj();
                const i: u32 = @intCast(js.object.itemsOf(x)[1].asInt());
                switch (try p.check(i)) {
                    .waits => {
                        k += 1;
                        continue;
                    },
                    .failed => try js.promise.reject(&p.vm, promise_, Value.obj(try p.vm.newError(.TypeError, try p.vm.str("Failed to fetch dynamically imported module")))),
                    .ready => try p.finishImport(promise_, i),
                }
                const items = js.object.itemsOf(list);
                std.mem.copyForwards(Value, items[k .. items.len - 1], items[k + 1 ..]);
                try js.object.setLength(&p.vm, list, @intCast(items.len - 1));
            }
        }
        if (!p.parsed) return;
        for (0..p.scripts.n) |k| {
            const s = p.scripts.items[k];
            if (s.how != .module or s.state != .waiting) continue;
            switch (try p.check(s.mod)) {
                .waits => return,
                .failed => {
                    p.scripts.items[k].state = .failed;
                    p.simple(s.node, "error", false);
                },
                .ready => {
                    p.scripts.items[k].state = .failed;
                    p.watchModule(p.startModule(s.mod)) catch |e| p.fail(e);
                    if (s.node.has("src")) p.simple(s.node, "load", false);
                },
            }
        }
    }
    /// What a module script throws is an error of the page like any other.
    fn watchModule(p: *Page, done: Error!Value) Error!void {
        const o = (try done).asObj();
        const d = &o.d.promise;
        if (d.state == 2 and d.handled == 0) {
            d.handled = 1;
            p.report(d.result);
        } else if (d.state == 0) try js.promise.subscribe(&p.vm, o, Value.undef, Value.obj(try p.vm.native("", bind.moduleFailed, 1)), Value.undef);
    }
    fn finishImport(p: *Page, promise_: *Object, i: u32) Error!void {
        const vm = &p.vm;
        const done = p.startModule(i) catch |e| {
            if (e == error.Stop) return e;
            return js.promise.reject(vm, promise_, vm.exception);
        };
        const f = try vm.native("", bind.imported, 0);
        f.d.native.data = p.mods.items[i].obj;
        const both = try js.promise.functions(vm, promise_);
        f.d.native.data2 = both[0];
        try js.promise.subscribe(vm, done.asObj(), Value.obj(f), both[1], Value.undef);
    }
    fn import(vm: *js.Vm, name: Value, from: ?*js.value.Source) Error!Value {
        const p = of(vm);
        const promise_ = try js.promise.new(vm);
        const t = try p.nameText(name);
        var fb: [2000]u8 = undefined;
        const base = if (from) |s| js.strings.toUtf8(s.name.chars().sub(0, @min(s.name.len, 600)), &fb) else p.base;
        const u = (p.request(t, base) catch return vm.outOfMemory()) orelse {
            const e = vm.throw(.TypeError, "Failed to resolve module specifier '{s}'", .{t[0..@min(t.len, 200)]});
            if (e == error.Stop) return e;
            try js.promise.reject(vm, promise_, vm.exception);
            return Value.obj(promise_);
        };
        const i = p.module(u) catch return vm.outOfMemory();
        if (vm.extra_roots[21].isUndef()) vm.extra_roots[21] = Value.obj(try vm.newArray(0));
        try js.object.append(vm, vm.extra_roots[21].asObj(), Value.obj(try vm.arrayOf(&.{ Value.obj(promise_), Value.count(i) })));
        try p.tryModules();
        return Value.obj(promise_);
    }

    /// Few and used again and again: they stay.
    pub fn keepName(p: *Page, s: []const u8) Oom![]const u8 {
        for (p.names.slice()) |x| if (std.mem.eql(u8, x, s)) return x;
        const x = try p.mem.dupe(s);
        _ = try p.names.add(&p.mem, x);
        return x;
    }
    /// The name of a font lives as long as the fonts.
    pub fn keepFamily(p: *Page, s: []const u8) []const u8 {
        return p.text_mem.dupe(s) catch "";
    }
    /// Where the caret stands in the window and how high it is; null: there
    /// is none.
    pub fn caretPlace(p: *Page) ?[3]f32 {
        if (!p.caretShown()) return null;
        const n = p.cas.state.focus.?;
        if (!forms.isText(n)) return null;
        const b = inner(n) orelse return null;
        const q = b.para orelse return null;
        if (q.lines.len == 0) return null;
        const k = charOf(q, n.sel_end);
        const l = q.lineOf(k);
        const r = p.moved(b, .{ .x = b.ax + q.caretX(l, k) - n.scroll_x, .y = b.ay + q.lines[l].y - n.scroll_y, .w = 1, .h = q.lines[l].h });
        return .{ r.x, r.y, r.h };
    }
    /// A font of the system; to be given before the first page.
    pub fn addFont(p: *Page, f: text.Font) void {
        p.text.add(f);
        p.own_fonts = p.text.n_fonts;
    }
    /// Runs words of the app in the page.
    pub fn evaluate(p: *Page, src: []const u8) void {
        p.vm.enter();
        p.begin();
        defer p.end();
        _ = p.vm.evaluate(src, "app", 1, .script) catch |e| p.fail(e);
    }
    /// Where the first element stands that a selector fits.
    pub fn find(p: *Page, selector: []const u8) ?boxes.Rect {
        p.vm.enter();
        p.flush() catch return null;
        const n = bind.first(p, selector) orelse return null;
        return if (n.ns == .svg and n.tag != .svg) drawing.rectOf(p, n) else p.rectOf(n);
    }

    // ── The course of things ────────────────────────────────────────────────

    /// Goes on with what can be done now. True: there is more at once.
    pub fn step(p: *Page) bool {
        p.vm.enter();
        p.now = p.out.mono(p.out.ctx);
        p.keepStored(.due);
        p.stepSound();
        if (p.workers.n > 0) p.stepWorkers();
        if (!p.told_slow and p.now - p.first_wait > 15000) p.tellSlow();
        // (what is inside is not to be done before the page itself is read)
        if (p.frames.n > 0 and (p.parsed or p.blocked != null)) p.stepFrames();
        if (!p.parsed) return p.parse();
        p.dueTimers();
        if (!p.loaded) p.finishLoad();
        return false;
    }
    fn parse(p: *Page) bool {
        if (p.blocked != null) return false;
        // Scripts shall find the looks that stand before them.
        const q = p.parser.?;
        p.deadline = p.now + 60000;
        const n = q.go() catch |e| {
            p.fail(e);
            p.parsed = true;
            return true;
        };
        if (n) |s| {
            p.begin();
            defer p.end();
            p.takeScript(s, true) catch |e| p.fail(e);
            return p.blocked == null;
        }
        p.parsed = true;
        p.ready = 1;
        p.begin();
        defer p.end();
        p.simple(p.doc.node, "readystatechange", false);
        return true;
    }
    fn finishLoad(p: *Page) void {
        // Scripts that were to wait, in their order
        for (0..p.scripts.n) |k| {
            const s = &p.scripts.items[k];
            if (s.how != .later) continue;
            if (s.state == .waiting) return;
            if (s.state == .ready or s.src.len > 0) p.runNow(s) catch |e| p.fail(e);
            s.how = .now;
        }
        p.begin();
        p.tryModules() catch |e| p.fail(e);
        p.end();
        for (p.scripts.slice()) |s| if (s.how == .module and s.state == .waiting) return;
        if (p.ready == 1 and !p.told) {
            p.told = true;
            p.simple(p.doc.node, "DOMContentLoaded", true);
        }
        if (p.doc.dirty == .style) p.flush() catch |e| p.fail(e);
        for (p.wants.slice()) |w| switch (w.for_) {
            .script, .style, .picture => return,
            else => {},
        };
        // (pages inside that never come do not hold it up for ever)
        if (p.now - p.first_wait < 10000) for (p.frames.slice()) |x| if (!x.gone and !x.told and !x.lazy()) return;
        p.loaded = true;
        p.ready = 2;
        p.simple(p.doc.node, "readystatechange", false);
        if (p.boss != null) return;
        p.simple(null, "load", false);
        p.simple(null, "pageshow", false);
        if (std.mem.indexOfScalar(u8, p.url, '#') != null) _ = p.call(.toHash, &.{});
    }

    pub fn timer(p: *Page, f: Value, ms: f64, every: bool) Oom!u32 {
        const id = p.next_id;
        p.next_id += 1;
        var wait_ = if (ms > 0) ms else 0;
        // Timers set by timers set by timers wait_ a little.
        const depth = p.timer_depth + 1;
        // (messages between scripts, `ms` below 0, do not)
        if (depth > 5 and wait_ < 4 and !(ms < 0)) wait_ = 4;
        _ = try p.timers.add(&p.mem, .{ .id = id, .due = p.out.mono(p.out.ctx) + wait_, .every = if (every) @max(wait_, 4) else -1, .f = f, .depth = @min(depth, 100) });
        return id;
    }
    pub fn untimer(p: *Page, id: u32) void {
        for (p.timers.slice(), 0..) |x, i| if (x.id == id) {
            const l = p.timers.slice();
            std.mem.copyForwards(Timer, l[i .. l.len - 1], l[i + 1 ..]);
            p.timers.n -= 1;
            return;
        };
    }
    fn dueTimers(p: *Page) void {
        const from = p.now;
        var rounds: u32 = 0;
        while (rounds < 1000 and !p.dead) : (rounds += 1) {
            var best: ?usize = null;
            for (p.timers.slice(), 0..) |x, i| if (x.due <= from and (best == null or x.due < p.timers.items[best.?].due)) {
                best = i;
            };
            const x = &p.timers.items[best orelse return];
            const f = x.f;
            p.timer_depth = x.depth;
            if (x.every < 0) p.untimer(x.id) else {
                // (rounds that were missed are not made up for)
                x.due = @max(x.due + x.every, from + 1);
            }
            _ = p.run(f, &.{});
            p.timer_depth = 0;
            if (p.out.mono(p.out.ctx) - from > 50) return;
        }
    }
    /// Milliseconds until a timer is due; null: none is set.
    pub fn wait(p: *Page) ?f64 {
        if (p.blocked == null and !p.parsed) return 0;
        const now = p.out.mono(p.out.ctx);
        var w: ?f64 = null;
        for (p.timers.slice()) |x| w = @min(w orelse 1e12, @max(0, x.due - now));
        for (p.keep_at) |t| if (t < std.math.inf(f64)) {
            w = @min(w orelse 1e12, @max(0, t - now));
        };
        for (p.workers.slice()) |k| if (!k.alone and !k.over.load(.acquire)) {
            w = @min(w orelse 1e12, @max(0, k.due - now));
        };
        if (p.frames.n > 0 and !p.loaded) w = @min(w orelse 1e12, 1000);
        for (p.frames.slice()) |x| if (x.wait()) |ms| {
            w = @min(w orelse 1e12, ms);
        };
        if (p.caretShown()) w = @min(w orelse 1e12, @max(0, p.blink + 500 - now));
        if (p.sound_on) w = @min(w orelse 1e12, 1000);
        if (p.bubble) |b| w = @min(w orelse 1e12, @max(0, b.until - now));
        for (p.pics.slice()) |q| if (q.m.movie) |x| if (q.m.seen) {
            w = @min(w orelse 1e12, @max(0, x.due - now));
        };
        return w;
    }
    /// The next frames of pictures that move.
    fn turnPages(p: *Page) void {
        for (p.pics.slice()) |q| if (q.m.movie) |x| if (q.m.seen and p.now >= x.due) {
            q.m.seen = false;
            const t = (x.next(q.m.px, &p.work) catch null) orelse {
                q.m.movie = null;
                continue;
            };
            x.due = @max(x.due + @as(f64, @floatFromInt(t)), p.now + 10);
            p.halve(&q.m) catch {};
            p.doc.soil(.paint);
        };
    }
    /// Whether the next frame should come as soon as the screen can show it.
    pub fn moving(p: *Page) bool {
        for (p.frames.slice()) |x| if (x.made and x.seen and !x.gone and x.page.moving()) return true;
        return p.rafs.n > 0 or p.doc.dirty != .clean or p.unsettled or p.scrolled or p.smooth != null or p.cas.moving() or p.looked;
    }

    // ── Frames ──────────────────────────────────────────────────────────────

    fn media(p: *Page) void {
        p.cas.media = .{ .w = p.opt.w, .h = p.opt.h, .dpr = p.opt.dpr, .dark = p.opt.dark and !p.printing, .still = p.opt.still, .print = p.printing, .letters = p.opt.letters };
    }
    /// Styles and places as the document is now.
    pub fn flush(p: *Page) Error!void {
        if (p.doc.dirty == .style) {
            if (p.doc.sheets_dirty) try p.readSheets();
            p.cas.now = p.now;
            p.doc.dirty = .layout;
            p.cas.restyle() catch |e| {
                // The boxes point at styles that are gone.
                p.root = null;
                if (e == error.OutOfMemory) return p.vm.outOfMemory();
                return @errorCast(e);
            };
            if (p.doc.dirty != .style) p.doc.dirty = .layout;
            if (p.cas.too_deep and !p.told_deep) {
                p.told_deep = true;
                p.say(.warn, "More than 500 elements lie inside each other. The deepest are not shown.");
            }
            if (p.cas.too_much) p.once(.warn, "This page has too many rules for its elements; some of them were left out.");
        }
        if (p.doc.dirty == .layout) {
            p.place() catch return p.vm.outOfMemory();
            p.doc.dirty = .paint;
            p.unsettled = true;
            p.clampScroll();
        }
        if (p.unsettled) {
            p.unsettled = false;
            p.paint.scroll = p.scroll;
            if (p.root) |r| p.paint.settle(r, &p.box_mem) catch return p.vm.outOfMemory();
            p.doc.soil(.paint);
        }
    }
    fn place(p: *Page) Oom!void {
        p.box_mem.reset();
        p.root = null;
        const s = p.cas.root orelse return;
        var u = boxes.Builder{ .a = &p.box_mem, .doc = &p.doc, .natural = natural, .ctx = p };
        const r = try u.page(s);
        p.lay = .{ .a = &p.box_mem, .text = &p.text, .vw = p.opt.w, .vh = p.opt.h };
        try p.lay.page(r);
        p.root = r;
    }
    fn clampScroll(p: *Page) void {
        const r = p.root orelse return;
        const x = std.math.clamp(p.scroll[0], 0, @max(0, r.sw - p.opt.w));
        const y = std.math.clamp(p.scroll[1], 0, @max(0, r.sh - p.opt.h));
        if (x != p.scroll[0] or y != p.scroll[1]) {
            p.scroll = .{ x, y };
            p.scrolled = true;
        }
    }
    /// One frame. True: the pixels are new.
    pub fn frame(p: *Page, c: v.Canvas) bool {
        p.vm.enter();
        p.now = p.out.mono(p.out.ctx);
        if (p.rafs.n > 0) {
            std.mem.swap(@TypeOf(p.rafs), &p.rafs, &p.raf_now);
            p.rafs.n = 0;
            const t = p.stamp();
            var i: usize = 0;
            while (i < p.raf_now.n) : (i += 1) _ = p.run(p.raf_now.items[i].f, &.{Value.num(t)});
            p.raf_now.n = 0;
        }
        p.glide();
        if (p.scrolled) {
            p.scrolled = false;
            p.simple(p.doc.node, "scroll", true);
            p.simple(p.doc.node, "scrollend", true);
        }
        p.cas.now = p.now;
        if (p.cas.moving() and p.doc.dirty != .style) p.cas.tick() catch |e| if (e == error.OutOfMemory) p.halt() else p.fail(@errorCast(e));
        // The style sheets of a page that is just coming are waited for.
        if (!p.painted and p.now - p.first_wait < 3000) for (p.wants.slice()) |w| if (w.for_ == .style) return false;
        p.flush() catch |e| p.fail(e);
        p.askFonts() catch return false;
        p.nearOnes() catch |e| p.fail(e);
        if (p.held.n > 0) p.markNear();
        p.looked = false;
        if (p.watches()) {
            var n: u32 = 0;
            while (n < 4) : (n += 1) {
                const more = p.call(.look, &.{}) orelse break;
                if (p.doc.dirty == .style or p.doc.dirty == .layout) p.flush() catch |e| p.fail(e);
                if (!more.truthy()) break;
            }
        }
        p.tellMotion();
        p.tellTitle();
        if (p.caretShown() and p.now - p.blink >= 500) {
            p.blink = p.now - @mod(p.now - p.blink, 500);
            p.paint.caret_on = !p.paint.caret_on;
            p.doc.soil(.paint);
        }
        p.turnPages();
        for (p.frames.slice()) |x| if (!x.gone) x.paint();
        if (p.bubble) |b| if (p.now >= b.until) {
            p.bubble = null;
            p.doc.soil(.paint);
        };
        if (p.mouse_at[0] >= 0 and p.moved_under) {
            p.moved_under = false;
            p.hover();
        }
        if (p.doc.dirty == .clean) return false;
        if (p.doc.dirty != .paint) p.flush() catch |e| p.fail(e);
        const r = p.root orelse return false;
        p.paint_mem.reset();
        p.paint.dpr = p.opt.dpr;
        p.paint.dark = false;
        p.showMarks();
        search.mark(p);
        p.paint.root = r;
        p.paint.run(c, c.bounds()) catch p.say(.warn, "The page is too large to be painted.");
        p.overlay() catch {};
        if (p.doc.dirty == .paint) p.doc.dirty = .clean;
        p.painted = true;
        return true;
    }
    pub fn stamp(p: *Page) f64 {
        return p.now - p.born;
    }
    fn watches(p: *Page) bool {
        const r = p.call(.watching, &.{}) orelse return false;
        return r.truthy();
    }
    fn tellMotion(p: *Page) void {
        const n = p.cas.n_events;
        if (n == 0) return;
        for (p.cas.events[0..n]) |e| {
            _ = p.call(.moved, &.{ e.node.value(), p.vm.str(switch (e.kind) {
                .transition_end => "transitionend",
                .transition_start => "transitionstart",
                .animation_start => "animationstart",
                .animation_end => "animationend",
                .animation_round => "animationiteration",
            }) catch return, p.vm.str(e.name) catch return, Value.num(e.time) });
        }
        p.cas.n_events = 0;
    }
    fn tellTitle(p: *Page) void {
        const n = p.doc.find(.title) orelse return;
        const c = (p.doc.textOf(n) catch return).chars();
        var b: [512]u8 = undefined;
        const s = css.trim(js.strings.toUtf8(c.sub(0, @min(c.len(), 170)), &b));
        if (p.title_n <= p.title.len and std.mem.eql(u8, p.title[0..p.title_n], s)) return;
        @memcpy(p.title[0..s.len], s);
        p.title_n = s.len;
        p.out.title(p.out.ctx, s);
    }

    pub fn resize(p: *Page, w: f32, h: f32, dpr: f32) void {
        if (w == p.opt.w and h == p.opt.h and dpr == p.opt.dpr) return;
        p.opt.w = @max(1, w);
        p.opt.h = @max(1, h);
        p.opt.dpr = dpr;
        p.media();
        p.popup = null;
        p.doc.soil(.style);
        _ = p.call(.resized, &.{});
    }
    /// Letters `k` times as large as the page wants them.
    pub fn letters(p: *Page, k: f32) void {
        const x = if (k > 0.1 and k < 10) k else 1;
        if (x == p.opt.letters) return;
        p.opt.letters = x;
        for (p.frames.slice()) |f| if (f.made) f.page.letters(x);
        p.media();
        p.popup = null;
        p.doc.soil(.style);
    }
    pub fn theme(p: *Page, dark: bool, still: bool) void {
        p.opt.dark = dark;
        p.opt.still = still;
        for (p.frames.slice()) |f| if (f.made) f.page.theme(dark, still);
        p.media();
        p.doc.soil(.style);
        _ = p.call(.resized, &.{});
    }

    // ── Scrolling ───────────────────────────────────────────────────────────

    /// How far something can be scrolled along an axis.
    fn most(p: *Page, n: ?*Node, axis: u1) f32 {
        if (n) |x| {
            const b = boxes.of(x) orelse return 0;
            const have = if (axis == 0) b.w - b.b[1] - b.b[3] else b.h - b.b[0] - b.b[2];
            return @max(0, (if (axis == 0) b.sw else b.sh) - have);
        }
        const r = p.root orelse return 0;
        return @max(0, if (axis == 0) r.sw - p.opt.w else r.sh - p.opt.h);
    }
    pub fn isWindow(p: *Page, n: ?*Node) bool {
        const x = n orelse return true;
        if (x.kind == .document or x.isEl(.html)) return true;
        if (!x.isEl(.body)) return false;
        const b = boxes.of(x) orelse return true;
        return p.paint.bodyGives(b);
    }
    pub fn scrollTo(p: *Page, n0: ?*Node, x: ?f32, y: ?f32, soft: bool) void {
        p.flush() catch |e| return p.fail(e);
        const n = if (p.isWindow(n0)) null else n0;
        const at_ = if (n) |q| [2]f32{ q.scroll_x, q.scroll_y } else p.scroll;
        const rtl = if (n) |q| (if (boxes.of(q)) |b| b.style.rtl else false) else false;
        const mx = p.most(n, 0);
        const to = [2]f32{ if (x) |q| (if (rtl) std.math.clamp(q, -mx, 0) else std.math.clamp(q, 0, mx)) else at_[0], std.math.clamp(y orelse at_[1], 0, p.most(n, 1)) };
        const style = if (n) |q| cascade.Cascade.of(q) else p.cas.root;
        if ((soft or (style != null and style.?.smooth)) and !p.opt.still) {
            p.smooth = .{ .n = n, .from = at_, .to = to, .t0 = p.now };
            return;
        }
        if (p.smooth) |s| if (s.n == n) {
            p.smooth = null;
        };
        p.setScroll(n, to);
    }
    fn setScroll(p: *Page, n: ?*Node, to: [2]f32) void {
        if (n) |q| {
            if (q.scroll_x == to[0] and q.scroll_y == to[1]) return;
            q.scroll_x = to[0];
            q.scroll_y = to[1];
            p.simple(q, "scroll", false);
        } else {
            if (p.scroll[0] == to[0] and p.scroll[1] == to[1]) return;
            p.scroll = to;
            p.scrolled = true;
        }
        p.rolled = true;
        p.unsettled = true;
        p.moved_under = true;
        p.looked = true;
        p.doc.soil(.paint);
    }
    fn glide(p: *Page) void {
        const s = p.smooth orelse return;
        const t: f32 = @floatCast(@min(1, (p.now - s.t0) / 350));
        const k = 1 - (1 - t) * (1 - t) * (1 - t);
        p.setScroll(s.n, .{ @round(s.from[0] + (s.to[0] - s.from[0]) * k), @round(s.from[1] + (s.to[1] - s.from[1]) * k) });
        if (t >= 1) p.smooth = null;
    }
    /// Makes a part of the page seen. how: start, center, end, nearest.
    pub fn into(p: *Page, n: *Node, how: [2]u8, soft: bool) void {
        p.flush() catch |e| return p.fail(e);
        var r = p.rectOf(n) orelse return;
        p.intoRect(n.parent, &r, how, soft);
    }
    pub fn intoRect(p: *Page, from: ?*Node, r: *boxes.Rect, how: [2]u8, soft: bool) void {
        var u = from;
        while (true) {
            const n = u orelse break;
            u = n.parent;
            const b = boxes.of(n) orelse continue;
            if (p.isWindow(n) or !b.style.clips() or b.style.overflow_y == .clip) continue;
            if (p.most(n, 0) + p.most(n, 1) <= 0) continue;
            const q = p.rectOf(n) orelse continue;
            const to = [2]f32{ n.scroll_x + shift(r.x, r.w, q.x + b.b[3], q.w - b.b[1] - b.b[3], how[0]), n.scroll_y + shift(r.y, r.h, q.y + b.b[0], q.h - b.b[0] - b.b[2], how[1]) };
            const was = [2]f32{ n.scroll_x, n.scroll_y };
            const mx = p.most(n, 0);
            const c = [2]f32{ if (b.style.rtl) std.math.clamp(to[0], -mx, 0) else std.math.clamp(to[0], 0, mx), std.math.clamp(to[1], 0, p.most(n, 1)) };
            p.scrollTo(n, c[0], c[1], soft);
            r.x += was[0] - c[0];
            r.y += was[1] - c[1];
        }
        p.scrollTo(null, p.scroll[0] + shift(r.x, r.w, 0, p.opt.w, how[0]), p.scroll[1] + shift(r.y, r.h, 0, p.opt.h, how[1]), soft);
    }
    fn shift(a: f32, n: f32, lo: f32, room: f32, how: u8) f32 {
        return switch (how) {
            0 => a - lo,
            1 => a + n / 2 - lo - room / 2,
            2 => a + n - lo - room,
            else => if (a < lo and a + n > lo + room) 0 else if (a < lo) a - lo else if (a + n > lo + room) @min(a - lo, a + n - lo - room) else 0,
        };
    }
    /// Where an element stands in the window, transforms counted in.
    pub fn rectOf(p: *Page, n: *Node) ?boxes.Rect {
        const b = boxes.of(n) orelse return null;
        if (b.kind == .inline_) {
            var o: ?v.Rect = null;
            const u = b.up orelse return null;
            if (u.para) |q| for (q.pieces) |z| if (z.box == b) {
                const r = p.moved(b, .{ .x = u.ax + z.x + b.ax, .y = u.ay + z.y + b.ay, .w = z.w, .h = z.h });
                o = if (o) |x| x.join(v.Rect.xywh(r.x, r.y, r.w, r.h)) else v.Rect.xywh(r.x, r.y, r.w, r.h);
            };
            const r = o orelse return .{ .x = b.ax, .y = b.ay };
            return .{ .x = r.x0, .y = r.y0, .w = r.x1 - r.x0, .h = r.y1 - r.y0 };
        }
        return p.moved(b, .{ .x = b.ax, .y = b.ay, .w = b.w, .h = b.h });
    }
    /// The same without transforms.
    pub fn placeOf(p: *Page, n: *Node) boxes.Rect {
        const b = boxes.of(n) orelse return .{};
        if (b.kind == .inline_) {
            const u = b.up orelse return .{};
            const q = u.para orelse return .{};
            var o: ?boxes.Rect = null;
            for (q.pieces) |z| if (z.box == b) {
                const r = boxes.Rect{ .x = u.ax + z.x + b.ax, .y = u.ay + z.y + b.ay, .w = z.w, .h = z.h };
                if (o) |x| o = .{ .x = @min(x.x, r.x), .y = x.y, .w = @max(x.x + x.w, r.x + r.w) - @min(x.x, r.x), .h = r.y + r.h - x.y } else o = r;
            };
            return o orelse .{};
        }
        _ = p;
        return .{ .x = b.ax, .y = b.ay, .w = b.w, .h = b.h };
    }
    pub fn moved(p: *Page, b: *Box, r0: boxes.Rect) boxes.Rect {
        _ = p;
        const m = paint.Paint.standing(b) orelse return r0;
        const r = m.around(v.Rect.xywh(r0.x, r0.y, r0.w, r0.h)) orelse return r0;
        return .{ .x = r.x0, .y = r.y0, .w = r.x1 - r.x0, .h = r.y1 - r.y0 };
    }
    /// The transforms around a box, as they are at its middle; null: none.
    pub fn matrixOf(_: *Page, b: *Box) ?v.Mat {
        return (paint.Paint.standing(b) orelse return null).near(.{ .x = b.ax + b.w / 2, .y = b.ay + b.h / 2 });
    }

    // ── What the person does ────────────────────────────────────────────────

    /// The element that is seen at a point of the window.
    pub fn at(p: *Page, x: f32, y: f32) ?*Node {
        p.flush() catch |e| p.fail(e);
        p.paint_mem.reset();
        p.paint.root = p.root orelse return null;
        p.paint.dpr = p.opt.dpr;
        var b: ?*Box = p.paint.at(x, y) catch null;
        while (b) |q| : (b = q.parent) if (q.node) |n| {
            if (n.kind == .element) return if (n.ns == .svg) drawing.hit(p, q, x, y) else n;
            return elementOf(n);
        };
        return p.doc.node.firstEl();
    }
    fn elementOf(n: *Node) ?*Node {
        var x: ?*Node = n;
        while (x) |y| : (x = y.parent) if (y.kind == .element) return y;
        return null;
    }
    fn modsOf(m: Mods) Value {
        var x = m;
        // On a Mac the app says Command as `ctrl`, so that shortcuts work
        // with it, and Control as `meta`. Scripts get the keys themselves.
        if (mac) {
            x.ctrl = m.meta;
            x.meta = m.ctrl;
        }
        return Value.int(@as(u8, @bitCast(x)));
    }
    /// what: 0 move, 1 down, 2 up, 3 click, 4 double click, 5 right click, 6 out.
    fn tell(p: *Page, what: i32, n: ?*Node, button: u8, m: Mods, detail: u32) bool {
        const r = p.call(.mouse, &.{ Value.int(what), if (n) |x| x.value() else Value.nil, Value.num(p.mouse_at[0]), Value.num(p.mouse_at[1]), Value.int(button), Value.int(p.buttons), modsOf(m), Value.count(detail) }) orelse return true;
        return r.truthy();
    }
    fn setHover(p: *Page, n: ?*Node) void {
        if (p.over == n) return;
        p.over = n;
        p.cas.state.hover = n;
        p.doc.soil(.style);
    }
    fn hover(p: *Page) void {
        const n = p.at(p.mouse_at[0], p.mouse_at[1]);
        p.setHover(n);
        p.tellCursor(n);
    }
    fn tellCursor(p: *Page, n0: ?*Node) void {
        var c: st.Cursor = .default;
        if (p.popup == null and p.frameUnder(n0) != null) return;
        if (p.paint.found_bar == null) if (n0) |n| if (cascade.Cascade.of(n)) |s| {
            c = s.cursor;
            if (c == .auto) c = if (forms.isText(n) or (s.no_select == .auto and p.wordsAt(n))) .text else .default;
        };
        if (p.popup != null) c = .default;
        if (c == p.cursor) return;
        p.cursor = c;
        p.out.cursor(p.out.ctx, c);
    }
    /// Whether the mouse is over letters of n.
    fn wordsAt(p: *Page, n: *Node) bool {
        if (css.isField(n)) return false;
        const s = p.spotAt(p.mouse_at[0], p.mouse_at[1], true) orelse return false;
        return s.n != null;
    }

    pub fn mouseMove(p: *Page, x: f32, y: f32, m: Mods) void {
        p.now = p.out.mono(p.out.ctx);
        p.mouse_at = .{ x, y };
        if (p.held_in) |f| {
            const q = f.point(x, y);
            return f.page.mouseMove(q[0], q[1], m);
        }
        if (p.popup) |*q| {
            const hot = p.popupRow(q, x, y);
            if (hot != null and hot != q.hot) {
                q.hot = hot;
                p.doc.soil(.paint);
            }
            p.tellCursor(null);
            return;
        }
        switch (p.press) {
            .bar => |b| {
                p.dragBar(b.n, b.axis, if (b.axis == 0) x - b.grab else y - b.grab);
                return;
            },
            .range => |n| p.slide(n, x),
            .field => |n| {
                const k = p.fieldAt(n, x, y);
                if (k != n.sel_end) {
                    n.sel_end = k;
                    p.doc.soil(.paint);
                    p.seeCaret(n);
                }
            },
            else => {},
        }
        const n = if (p.capture) |c| (if (c.is.connected) c else p.at(x, y)) else p.at(x, y);
        p.setHover(n);
        const inside_ = if (p.press == .none and p.capture == null and p.dragged == null) p.frameUnder(n) else null;
        const fresh = inside_ != p.frame_at;
        p.enterFrame(inside_);
        if (inside_) |f| {
            if (fresh) _ = p.tell(0, n, 0, m, 0);
            const q = f.point(x, y);
            return f.page.mouseMove(q[0], q[1], m);
        }
        p.tellCursor(n);
        _ = p.tell(0, n, 0, m, 0);
        if (p.press == .words and p.dragged == null) if (p.spotAt(x, y, false)) |s| {
            if (p.marked[1].n != s.n or p.marked[1].at != s.at) {
                p.marked[1] = s;
                p.doc.soil(.paint);
                p.simple(p.doc.node, "selectionchange", false);
            }
        };
    }
    pub fn mouseOut(p: *Page) void {
        if (p.buttons != 0) return;
        p.mouse_at = .{ -1, -1 };
        p.setHover(null);
        p.enterFrame(null);
        _ = p.tell(6, null, 0, .{}, 0);
    }
    pub fn mouseDown(p: *Page, x: f32, y: f32, button: u8, count: u32, m: Mods) void {
        p.now = p.out.mono(p.out.ctx);
        p.mouse_at = .{ x, y };
        p.buttons |= bit(button);
        if (p.bubble != null) {
            p.bubble = null;
            p.doc.soil(.paint);
        }
        if (p.popup) |*q| {
            const row = p.popupRow(q, x, y);
            const n = q.n;
            const in = x >= q.r.x and x < q.r.x + q.r.w and y >= q.r.y and y < q.r.y + q.r.h;
            if (in and row == null) return;
            p.popup = null;
            p.doc.soil(.paint);
            p.eat_up = true;
            if (row) |i| p.choose(n, i);
            return;
        }
        const n = p.at(x, y) orelse return;
        if (button == 0) if (p.paint.found_bar) |f| {
            const b: ?*Box = if (f.b == p.root) null else f.b;
            const q = p.paint.bar(b, f.axis) orelse return;
            const h = q[1];
            const pos = if (f.axis == 0) x else y;
            const lo = if (f.axis == 0) h.x else h.y;
            const len = if (f.axis == 0) h.w else h.h;
            const node = if (b) |z| z.node else null;
            const grab = if (pos >= lo and pos < lo + len) pos - lo else len / 2;
            p.press = .{ .bar = .{ .n = node, .axis = f.axis, .grab = grab } };
            if (pos < lo or pos >= lo + len) p.dragBar(node, f.axis, pos - grab);
            return;
        };
        p.setHover(n);
        if (p.frameUnder(n)) |f| {
            p.enterFrame(f);
            p.focus(n, false, false);
            p.marked = .{ .{}, .{} };
            p.held_in = f;
            f.touched = p.now;
            const q = f.point(x, y);
            return f.page.mouseDown(q[0], q[1], button, count, m);
        }
        p.down = n;
        if (button == 0) {
            p.cas.state.active = n;
            p.doc.soil(.style);
        }
        if (!p.tell(1, n, button, m, count)) return;
        if (!n.is.connected) return;
        if (button != 0) return;
        // The focus goes to the nearest that takes it.
        var f: ?*Node = n;
        while (f) |z| : (f = z.over()) if (z.kind == .element and canFocus(z)) break;
        if (n.up(.label)) |l| if (f == null) {
            f = p.cas.state.focus;
            _ = l;
        };
        p.focus(f, false, false);
        p.press = .none;
        if (forms.isText(n) and !css.isDisabled(n)) {
            const k = p.fieldAt(n, x, y);
            n.sel_end = k;
            if (!m.shift) n.sel_start = k;
            if (count == 2) p.wordAround(n) else if (count >= 3) {
                n.sel_start = 0;
                n.sel_end = p.lengthOf(n);
            } else p.press = .{ .field = n };
            p.resetBlink();
        } else if (n.isEl(.input) and forms.typeOf(n) == .range and !css.isDisabled(n)) {
            p.press = .{ .range = n };
            p.typed = false;
            p.slide(n, x);
        } else if (n.isEl(.select) and !css.isDisabled(n)) {
            p.openPopup(n);
        } else if (n.isEl(.audio) and n.has("controls")) {
            p.pressSound(n, x);
        } else if (!css.isField(n)) {
            const s = cascade.Cascade.of(n);
            if (s == null or s.?.no_select != .none) if (p.spotAt(x, y, false)) |q| {
                if (m.shift and p.marked[0].n != null) p.marked[1] = q else p.marked = .{ q, q };
                if (count == 2) p.markWord(q) else if (count >= 3) p.markBlock(q);
                p.press = .words;
                p.doc.soil(.paint);
                p.simple(p.doc.node, "selectionchange", false);
                p.resetBlink();
            };
        }
    }
    pub fn mouseUp(p: *Page, x: f32, y: f32, button: u8, count: u32, m: Mods) void {
        p.now = p.out.mono(p.out.ctx);
        p.mouse_at = .{ x, y };
        p.buttons &= ~bit(button);
        if (p.held_in) |f| {
            if (p.buttons == 0) p.held_in = null;
            const q = f.point(x, y);
            f.touched = p.now;
            return f.page.mouseUp(q[0], q[1], button, count, m);
        }
        const press = p.press;
        p.press = .none;
        if (p.eat_up) {
            p.eat_up = false;
            return p.hover();
        }
        if (press == .bar or p.popup != null) return;
        const n = p.at(x, y);
        const target = if (p.capture) |c| (if (c.is.connected) c else n) else n;
        if (press == .range and p.typed) {
            p.typed = false;
            _ = p.call(.changed, &.{press.range.value()});
        }
        if (p.cas.state.active != null) {
            p.cas.state.active = null;
            p.doc.soil(.style);
        }
        const dragged_ = p.dragged != null;
        _ = p.tell(2, target, button, m, count);
        p.capture = null;
        const d = p.down;
        p.down = null;
        if (dragged_ or d == null or n == null) return p.hover();
        // A click belongs to what holds both ends of it.
        var c: ?*Node = d;
        while (c) |z| : (c = z.over()) if (z.containsSeen(n)) break;
        const to = c orelse return;
        if (to.kind != .element or !to.is.connected) return;
        if (css.isDisabled(to) and css.isField(to)) return;
        if (button == 2) {
            _ = p.tell(5, to, button, m, count);
        } else {
            _ = p.tell(3, to, button, m, count);
            if (button == 0 and count == 2) _ = p.tell(4, to, button, m, count);
        }
        p.moved_under = true;
    }
    fn bit(button: u8) u8 {
        return switch (button) {
            0 => 1,
            1 => 4,
            2 => 2,
            else => 0,
        };
    }
    fn dragBar(p: *Page, n: ?*Node, axis: u1, to: f32) void {
        const b: ?*Box = if (n) |x| boxes.of(x) orelse return else null;
        const q = p.paint.bar(b, axis) orelse return;
        const lo = if (axis == 0) q[0].x else q[0].y;
        const room = if (axis == 0) q[0].w - q[1].w - 2 else q[0].h - q[1].h - 2;
        const mx = p.most(n, axis);
        const k = std.math.clamp((to - lo - 1) / @max(1, room), 0, 1);
        const rtl = b != null and b.?.style.rtl and axis == 0;
        const s = if (rtl) (k - 1) * mx else k * mx;
        p.setScroll(n, if (axis == 0) .{ s, if (n) |x| x.scroll_y else p.scroll[1] } else .{ if (n) |x| x.scroll_x else p.scroll[0], s });
    }
    pub fn wheel(p: *Page, x: f32, y: f32, dx: f32, dy: f32, m: Mods) void {
        p.now = p.out.mono(p.out.ctx);
        p.mouse_at = .{ x, y };
        if (p.popup) |*q| {
            const mx = @max(0, @as(f32, @floatFromInt(q.count)) * q.row + 2 - q.r.h);
            q.scroll = std.math.clamp(q.scroll + dy, 0, mx);
            p.doc.soil(.paint);
            p.rolled = true;
            return;
        }
        p.rolled = false;
        const n = p.at(x, y) orelse return;
        if (p.frameUnder(n)) |f| {
            const q = f.point(x, y);
            f.page.wheel(q[0], q[1], dx, dy, m);
            // (at its end the page around it goes on)
            if (f.page.rolled) {
                p.rolled = true;
                return;
            }
        } else if (p.call(.wheel, &.{ n.value(), Value.num(x), Value.num(y), Value.num(dx), Value.num(dy), modsOf(m) })) |r| if (!r.truthy()) {
            p.rolled = true;
            return;
        };
        p.flush() catch |e| p.fail(e);
        const sx = if (m.shift and dx == 0) dy else dx;
        const sy = if (m.shift and dx == 0) 0 else dy;
        var u: ?*Node = n;
        while (u) |z| : (u = z.over()) {
            if (p.isWindow(z)) break;
            const b = boxes.of(z) orelse continue;
            const s = b.style;
            if (z.kind != .element or !(s.overflow_x == .auto or s.overflow_x == .scroll or s.overflow_y == .auto or s.overflow_y == .scroll)) continue;
            const mx = p.most(z, 0);
            const my = p.most(z, 1);
            const to = [2]f32{ if (s.rtl) std.math.clamp(z.scroll_x + sx, -mx, 0) else std.math.clamp(z.scroll_x + sx, 0, mx), std.math.clamp(z.scroll_y + sy, 0, my) };
            if (to[0] != z.scroll_x or to[1] != z.scroll_y) return p.setScroll(z, to);
            if (s.position == .fixed) return;
        }
        if (p.root == null) return;
        const may = p.paint.windowScrolls();
        p.smooth = null;
        p.setScroll(null, .{ if (may[0]) std.math.clamp(p.scroll[0] + sx, 0, p.most(null, 0)) else p.scroll[0], if (may[1]) std.math.clamp(p.scroll[1] + sy, 0, p.most(null, 1)) else p.scroll[1] });
    }

    // Focus

    pub fn canFocus(n: *const Node) bool {
        if (n.kind != .element) return false;
        if (n.has("tabindex")) return !css.isDisabled(n);
        if (n.ns == .html) switch (n.tag) {
            .input => return forms.typeOf(n) != .hidden and !css.isDisabled(n),
            .button, .select, .textarea => return !css.isDisabled(n),
            .a, .area => return n.has("href"),
            .summary => return true,
            .audio => return n.has("controls"),
            .iframe => return n.extra != null,
            else => {},
        };
        return n.attr("contenteditable") != null and !n.attrIs("contenteditable", "false");
    }
    pub fn focus(p: *Page, n0: ?*Node, seen: bool, see: bool) void {
        const was = p.cas.state.focus;
        const n = if (n0) |x| (if (canFocus(x) or x.isEl(.dialog)) x else null) else null;
        if (n0 != null and n == null) return;
        if (was != n) {
            p.popup = null;
            p.cas.state.focus = n;
            p.cas.state.focus_seen = seen or (n != null and forms.isText(n.?));
            p.doc.soil(.style);
            if (was) |x| p.leave(x);
            for ([_]?*Node{ was, n }, 0..) |x, i| if (x) |y| if (p.frameAt(y)) |f| if (f.made) f.page.windowFocus(i == 1 and p.has_focus);
            if (n) |x| {
                if (forms.isText(x)) p.was = Value.str(forms.value(&p.doc, x) catch p.vm.empty) else p.was = Value.undef;
                p.typed = false;
                if (seen and forms.isText(x)) {
                    x.sel_start = 0;
                    x.sel_end = p.lengthOf(x);
                }
                p.marked = .{ .{}, .{} };
                if (editRoot(x)) |r| {
                    var last: Spot = .{ .n = r, .at = 0 };
                    var k: ?*Node = r;
                    while (k) |z| : (k = z.after(r)) if (z.kind == .text) {
                        last = .{ .n = z, .at = 0 };
                        break;
                    };
                    p.marked = .{ last, last };
                }
            }
            _ = p.call(.focus, &.{ if (was) |x| x.value() else Value.nil, if (n) |x| x.value() else Value.nil });
            p.resetBlink();
        } else if (seen and !p.cas.state.focus_seen) {
            p.cas.state.focus_seen = true;
            p.doc.soil(.style);
        }
        if (see) if (n) |x| p.into(x, .{ 3, 3 }, false);
    }
    /// A field that is left tells whether it changed.
    fn leave(p: *Page, n: *Node) void {
        if (p.typed and forms.isText(n)) if (p.was.isString()) {
            const now = forms.value(&p.doc, n) catch return;
            if (!now.chars().eql(p.was.asStr().chars())) _ = p.call(.changed, &.{n.value()});
        };
        p.typed = false;
    }
    fn nextFocus(p: *Page, back: bool) ?*Node {
        // tabindex above 0 comes first; the rest in the order of the page
        var top_ = p.doc.node;
        var k: ?*Node = p.doc.node;
        while (k) |x| : (k = x.every(p.doc.node)) if (x.is.modal and x.isEl(.dialog)) {
            top_ = x;
        };
        var best: ?*Node = null;
        const cur = p.cas.state.focus;
        const ck = if (cur) |c| tabOf(c) else 0;
        var past = cur == null;
        var first: ?*Node = null;
        var best_t: i32 = 0;
        var first_t: i32 = 0;
        var x: ?*Node = top_;
        while (x) |n| : (x = n.afterSeen(top_)) {
            if (n == cur) {
                past = true;
                continue;
            }
            if (!canFocus(n) or tabOf(n) < 0) continue;
            const b = boxes.of(n) orelse continue;
            if (!b.style.visible) continue;
            if (n.isEl(.input) and forms.typeOf(n) == .radio and !n.is.checked and p.otherChecked(n)) continue;
            const t = if (tabOf(n) == 0) std.math.maxInt(i32) else tabOf(n);
            const c = if (cur == null) @as(i32, if (back) std.math.maxInt(i32) else 0) else if (ck == 0) std.math.maxInt(i32) else ck;
            if (back) {
                if ((t < c or (t == c and (!past or cur == null))) and (best == null or t >= best_t)) {
                    best = n;
                    best_t = t;
                }
                if (first == null or t >= first_t) {
                    first = n;
                    first_t = t;
                }
            } else {
                if ((t > c or (t == c and past)) and (best == null or t < best_t)) {
                    best = n;
                    best_t = t;
                }
                if (first == null or t < first_t) {
                    first = n;
                    first_t = t;
                }
            }
        }
        if (best == null) if (p.outer) |f| {
            f.past = back;
            return null;
        };
        return best orelse first;
    }
    fn otherChecked(_: *Page, n: *Node) bool {
        const f = forms.formOf(n);
        const name = n.attr("name") orelse return false;
        var top_ = n;
        while (top_.parent) |q| top_ = q;
        var x: ?*Node = top_;
        while (x) |y| : (x = y.after(top_)) if (y.isEl(.input) and y.is.checked and forms.typeOf(y) == .radio and forms.formOf(y) == f) if (y.attr("name")) |m| if (m.chars().eql(name.chars())) return true;
        return false;
    }
    fn tabOf(n: *const Node) i32 {
        return @intFromFloat(std.math.clamp(n.attrNum("tabindex") orelse 0, -1, 1e6));
    }
    pub fn windowFocus(p: *Page, on: bool) void {
        if (p.has_focus == on) return;
        p.has_focus = on;
        p.simple(null, if (on) "focus" else "blur", false);
        if (p.within()) |f| f.page.windowFocus(on);
        p.doc.soil(.paint);
    }

    // Fields

    fn inner(n: *Node) ?*Box {
        const b = boxes.of(n) orelse return null;
        return if (b.kind == .field) b.first else null;
    }
    pub fn lengthOf(_: *Page, n: *Node) u32 {
        return @intCast((forms.held(n) orelse return 0).len());
    }
    /// The place in the text of a field that is nearest to a point.
    fn fieldAt(p: *Page, n: *Node, x: f32, y: f32) u32 {
        p.flush() catch |e| p.fail(e);
        const b = inner(n) orelse return 0;
        const q = b.para orelse return 0;
        const at_ = p.local(b, x, y);
        if (q.lines.len == 0 or p.lengthOf(n) == 0) return 0;
        const l = q.lineAt(at_.y);
        const k = q.at(l, at_.x);
        return if (k < q.chars.len) q.chars[k].src else p.lengthOf(n);
    }
    /// A point of the window in the coordinates of a box's lines.
    pub fn local(p: *Page, b: *Box, x: f32, y: f32) v.Pt {
        var q = v.Pt{ .x = x, .y = y };
        if (paint.Paint.standing(b)) |m| if (m.invert()) |i| {
            q = i.apply(q) orelse q;
        };
        var ox = b.ax;
        var oy = b.ay;
        if (b.node) |n| if (b.style.clips() and !p.isWindow(n)) {
            ox -= n.scroll_x;
            oy -= n.scroll_y;
        };
        return .{ .x = q.x - ox, .y = q.y - oy };
    }
    fn charOf(q: *const lines.Para, src: u32) u32 {
        for (q.chars, 0..) |c, i| if (c.src >= src and !c.part) return @intCast(i);
        return @intCast(q.chars.len);
    }
    /// Scrolls a field so that its caret is seen.
    fn seeCaret(p: *Page, n: *Node) void {
        p.flush() catch |e| p.fail(e);
        const b = inner(n) orelse return;
        const f = boxes.of(n).?;
        const q = b.para orelse return;
        if (q.lines.len == 0) return;
        const k = charOf(q, n.sel_end);
        const l = q.lineOf(k);
        const x = q.caretX(l, k) + b.x;
        const y = q.lines[l].y + b.y;
        var to = [2]f32{ n.scroll_x, n.scroll_y };
        const left = f.left();
        const right = f.w - f.p[1] - f.b[1];
        if (x - to[0] < left) to[0] = x - left;
        if (x + 1 - to[0] > right) to[0] = x + 1 - right;
        const top_ = f.head();
        const low = f.h - f.p[2] - f.b[2];
        if (n.isEl(.textarea)) {
            if (y - to[1] < top_) to[1] = y - top_;
            if (y + q.lines[l].h - to[1] > low) to[1] = y + q.lines[l].h - low;
        }
        if (!b.style.rtl) to[0] = @max(0, to[0]);
        to[1] = @max(0, to[1]);
        if (to[0] != n.scroll_x or to[1] != n.scroll_y) {
            n.scroll_x = to[0];
            n.scroll_y = to[1];
            p.unsettled = true;
            p.doc.soil(.paint);
        }
    }
    fn wordAround(p: *Page, n: *Node) void {
        _ = p;
        const c = forms.held(n) orelse return;
        const r = wordIn(c, n.sel_end);
        n.sel_start = r[0];
        n.sel_end = r[1];
    }
    fn wordIn(c: js.value.Chars, at_: u32) [2]u32 {
        var a: usize = @min(at_, c.len());
        var b = a;
        const w = struct {
            fn f(u: u16) bool {
                return (u > 127 and u != 0xA0) or (u < 128 and (std.ascii.isAlphanumeric(@intCast(u)) or u == '_'));
            }
        }.f;
        while (a > 0 and w(c.at(a - 1))) a -= 1;
        while (b < c.len() and w(c.at(b))) b += 1;
        return .{ @intCast(a), @intCast(b) };
    }
    /// A new value by the person's hand.
    fn setText(p: *Page, n: *Node, s: *js.String, caret: u32) void {
        n.data = js.strings.flat(&p.vm, s) catch return p.halt();
        n.is.dirty_value = true;
        n.sel_start = caret;
        n.sel_end = caret;
        n.is.mismatch = false;
        p.typed = true;
        p.doc.soil(.style);
        p.resetBlink();
    }
    fn remember(p: *Page, n: *Node, typing: bool) void {
        const s = Value.str(n.data orelse p.vm.empty);
        const l = p.undo.slice();
        // Letters typed one after another go back together.
        if (typing and l.len > 0 and l[l.len - 1].n == n and p.typing and p.now - p.last_typed < 1000) {
            p.last_typed = p.now;
            return;
        }
        p.typing = typing;
        p.last_typed = p.now;
        if (p.undo.n == 200) {
            std.mem.copyForwards(@TypeOf(l[0]), l[0 .. l.len - 1], l[1..]);
            p.undo.n -= 1;
        }
        _ = p.undo.add(&p.mem, .{ .n = n, .s = s, .at = n.sel_end }) catch {};
    }
    fn undoLast(p: *Page, n: *Node) void {
        const l = p.undo.slice();
        if (l.len == 0 or l[l.len - 1].n != n) return;
        const x = l[l.len - 1];
        p.undo.n -= 1;
        p.typing = false;
        p.setText(n, x.s.asStr(), x.at);
        _ = p.call(.input, &.{ n.value(), Value.boolean(false), p.vm.str("historyUndo") catch return, Value.nil });
    }
    /// Puts words in place of what is marked.
    fn replace(p: *Page, n: *Node, words: []const u8, how: []const u8) void {
        if (n.has("readonly")) return;
        const vm = &p.vm;
        var t = words;
        const mark = p.work.used;
        defer p.work.used = mark;
        if (n.isEl(.input)) {
            const b = p.work.dupe(words) catch return;
            var k: usize = 0;
            for (words) |c| if (c != '\r' and c != '\n') {
                b[k] = c;
                k += 1;
            };
            t = b[0..k];
            if (forms.typeOf(n) == .number) {
                k = 0;
                for (b[0..t.len]) |c| if (std.ascii.isDigit(c) or c == '.' or c == '-' or c == '+' or c == 'e' or c == 'E') {
                    b[k] = c;
                    k += 1;
                };
                t = b[0..k];
                if (t.len == 0 and words.len > 0) return;
            }
        } else if (std.mem.indexOfScalar(u8, words, '\r') != null) {
            const b = p.work.dupe(words) catch return;
            var k: usize = 0;
            for (words) |c| if (c != '\r') {
                b[k] = c;
                k += 1;
            };
            t = b[0..k];
        }
        if (n.isEl(.textarea) and !n.is.dirty_value) n.data = p.doc.textOf(n) catch return;
        const data = if (t.len > 0) vm.str(t) catch return else Value.nil;
        if (p.call(.input, &.{ n.value(), Value.boolean(true), vm.str(how) catch return, data })) |r| if (!r.truthy()) return;
        const old = n.data orelse vm.empty;
        const a = @min(@min(n.sel_start, n.sel_end), old.len);
        const z = @min(@max(n.sel_start, n.sel_end), old.len);
        var add = if (data.isString()) vm.toFlat(data) catch return else vm.empty;
        if (n.attrNum("maxlength")) |m| if (m >= 0) {
            const room = @as(usize, @intFromFloat(@min(m, 1e9))) -| (old.len - (z - a));
            if (add.len > room) add = js.strings.sub(vm, add, 0, room) catch return;
            if (add.len == 0 and t.len > 0) return;
        };
        p.remember(n, std.mem.eql(u8, how, "insertText") and a == z);
        const s = blk: {
            const x = js.strings.sub(vm, old, 0, a) catch return p.halt();
            const y = js.strings.concat(vm, x, add) catch return p.halt();
            const w = js.strings.sub(vm, old, z, old.len) catch return p.halt();
            break :blk js.strings.concat(vm, y, w) catch return p.halt();
        };
        p.setText(n, s, @intCast(a + add.len));
        _ = p.call(.input, &.{ n.value(), Value.boolean(false), vm.str(how) catch return, data });
        if (n.is.connected) p.seeCaret(n);
    }
    pub fn resetBlink(p: *Page) void {
        p.blink = p.now;
        p.paint.caret_on = true;
        p.doc.soil(.paint);
    }
    fn caretShown(p: *Page) bool {
        const n = p.cas.state.focus orelse return false;
        return p.has_focus and ((forms.isText(n) and !n.has("readonly")) or editRoot(n) != null);
    }
    fn slide(p: *Page, n: *Node, x: f32) void {
        const b = boxes.of(n) orelse return;
        const r = p.rectOf(n) orelse return;
        const th: f32 = 16;
        var k = std.math.clamp((x - r.x - b.left() - th / 2) / @max(1, b.innerW() - th), 0, 1);
        if (b.style.rtl) k = 1 - k;
        const l = forms.limits(n);
        p.setRange(n, forms.snap(l, l.min + (l.max - l.min) * k));
    }
    pub fn setRange(p: *Page, n: *Node, x: f64) void {
        if (x == forms.rangeAt(n) and n.is.dirty_value) return;
        n.data = p.vm.toFlat(Value.num(x)) catch return p.halt();
        n.is.dirty_value = true;
        p.typed = true;
        p.doc.soil(.style);
        _ = p.call(.input, &.{ n.value(), Value.boolean(false), p.vm.str("") catch return, Value.nil });
    }

    // The list of a select

    fn optionAt(n: *Node, i: u32) ?*Node {
        var it = forms.options(n);
        var k: u32 = 0;
        while (it.next()) |o| : (k += 1) if (k == i) return o;
        return null;
    }
    pub fn openPopup(p: *Page, n: *Node) void {
        p.flush() catch |e| p.fail(e);
        const r = p.rectOf(n) orelse return;
        if (n.has("multiple") or (n.attrNum("size") orelse 1) > 1) return p.say(.warn, "Lists that stay open (select with multiple or size) are shown as a menu here.");
        var it = forms.options(n);
        var c: u32 = 0;
        var hot: ?u32 = null;
        const cur = forms.chosen(n);
        while (it.next()) |o| : (c += 1) if (o == cur) {
            hot = c;
        };
        if (c == 0) return;
        const s = cascade.Cascade.of(n) orelse return;
        const row = @ceil(@max(s.size * 1.35, 16)) + 4;
        const all = @as(f32, @floatFromInt(c)) * row + 2;
        const under = p.opt.h - r.y - r.h;
        const up = under < @min(all, 200) and r.y > under;
        const h = @min(all, @max(row + 2, if (up) r.y else under));
        p.popup = .{ .n = n, .r = .{ .x = r.x, .y = if (up) r.y - h else r.y + r.h, .w = @min(@max(r.w, p.widest(n, s) + 24), p.opt.w - r.x), .h = h }, .hot = hot, .count = c, .row = row };
        if (hot) |k| p.popup.?.scroll = std.math.clamp(@as(f32, @floatFromInt(k)) * row - h / 2, 0, @max(0, all - h));
        p.doc.soil(.paint);
    }
    fn widest(p: *Page, n: *Node, s: *const st.Style) f32 {
        var it = forms.options(n);
        var w: f32 = 0;
        while (it.next()) |o| w = @max(w, p.lay.width(s, p.optionText(o)));
        return w;
    }
    fn optionText(p: *Page, o: *Node) []const u8 {
        const c = (o.attr("label") orelse (p.doc.textOf(o) catch return "")).chars();
        const b = p.box_mem.alloc(u8, c.len() * 3) catch return "";
        return css.trim(js.strings.toUtf8(c, b));
    }
    fn popupRow(_: *Page, q: *const Popup, x: f32, y: f32) ?u32 {
        if (x < q.r.x or x >= q.r.x + q.r.w or y < q.r.y + 1 or y >= q.r.y + q.r.h - 1) return null;
        const i: u32 = @intFromFloat(@max(0, (y - q.r.y - 1 + q.scroll) / q.row));
        return if (i < q.count) i else null;
    }
    pub fn choose(p: *Page, n: *Node, i: u32) void {
        const o = optionAt(n, i) orelse return;
        if (css.isDisabled(o) or forms.chosen(n) == o) return;
        setChosen(n, o);
        p.doc.soil(.style);
        _ = p.call(.both, &.{n.value()});
    }
    pub fn setChosen(n: *Node, o: ?*Node) void {
        var it = forms.options(n);
        while (it.next()) |x| {
            x.is.selected = x == o;
            x.is.dirty_checked = true;
        }
        n.is.dirty_value = true;
    }

    // Marked words

    pub fn editRoot(n0: ?*const Node) ?*Node {
        var r: ?*Node = null;
        var n: ?*const Node = n0;
        while (n) |x| : (n = x.parent) if (x.attr("contenteditable")) |a| {
            if (dom.same(a.chars(), "false")) return r;
            r = @constCast(x);
        };
        return r;
    }
    /// The text nearest to a point; `exact`: only if it is right there.
    fn spotAt(p: *Page, x: f32, y: f32, exact: bool) ?Spot {
        const r = p.root orelse return null;
        var best: ?Spot = null;
        var d: f32 = if (exact) 0.5 else 1e9;
        p.nearest(r, x, y, &best, &d, exact);
        return best;
    }
    fn nearest(p: *Page, b: *Box, x: f32, y: f32, best: *?Spot, d: *f32, exact: bool) void {
        if (b.kind == .field or b.kind == .replaced) return;
        if (b.lined) if (b.para) |q| if (q.lines.len > 0 and b.style.no_select != .none and b.style.visible) {
            const at_ = p.local(b, x, y);
            const l = q.lineAt(at_.y);
            const n = &q.lines[l];
            const dy = @max(0, @max(n.y - at_.y, at_.y - n.y - n.h));
            const dx = @max(0, @max(n.x - at_.x, at_.x - n.x - n.w));
            // Lines count more than what stands beside them.
            const far = dy * 4 + dx + if (at_.x < 0 or at_.x > b.w) @as(f32, 200) else 0;
            if (far < d.*) {
                var k = q.at(l, at_.x);
                if (k == n.to and k > n.from) k -= 1;
                var i: usize = k;
                // (the nearest character that comes from a node)
                while (i < q.chars.len) : (i += 1) {
                    const run_ = &q.runs[q.chars[i].run];
                    if (run_.kind == .text and run_.box.node != null) {
                        const a = q.at(l, at_.x);
                        const end_ = a > i or (i == k and a == k + 1);
                        d.* = far;
                        best.* = .{ .n = run_.box.node, .at = q.chars[i].src + if (end_) unitsOf(q.chars[i].cp) else 0 };
                        break;
                    }
                }
            }
        };
        var c = b.first;
        while (c) |z| : (c = z.next) if (z.kind != .text and z.kind != .br) {
            if (exact and z.style.clips() and (x < z.ax or y < z.ay or x > z.ax + z.w or y > z.ay + z.h) and z.kind != .inline_) continue;
            p.nearest(z, x, y, best, d, exact);
        };
    }
    fn unitsOf(cp: u32) u32 {
        return if (cp > 0xFFFF) 2 else 1;
    }
    fn markWord(p: *Page, s: Spot) void {
        const n = s.n orelse return;
        if (n.kind != .text) return;
        const r = wordIn(n.data.?.chars(), s.at);
        p.marked = .{ .{ .n = n, .at = r[0] }, .{ .n = n, .at = r[1] } };
    }
    fn markBlock(p: *Page, s: Spot) void {
        var n: ?*Node = s.n;
        while (n) |x| : (n = x.parent) if (boxes.of(x)) |b| if (b.kind != .text and b.kind != .inline_) {
            p.markAll(x);
            return;
        };
    }
    pub fn markAll(p: *Page, top_: *Node) void {
        var first: ?*Node = null;
        var last: ?*Node = null;
        var x: ?*Node = top_;
        while (x) |y| : (x = y.afterSeen(top_)) if (y.kind == .text and boxes.of(y) != null) {
            if (first == null) first = y;
            last = y;
        };
        p.marked = .{ .{ .n = first }, .{ .n = last, .at = if (last) |l| l.data.?.len else 0 } };
        p.doc.soil(.paint);
    }
    /// The ends of what is marked, in the order of the page.
    pub fn ends(p: *Page) ?[2]Spot {
        const a = p.marked[0];
        const b = p.marked[1];
        if (a.n == null or b.n == null) return null;
        if (a.n == b.n) return if (a.at <= b.at) .{ a, b } else .{ b, a };
        return if (bind.order(a.n.?, b.n.?) < 0) .{ a, b } else .{ b, a };
    }
    /// Tells the paragraphs which of their letters are marked.
    fn showMarks(p: *Page) void {
        if (p.cas.state.focus) |n| if (forms.isText(n)) if (inner(n)) |b| if (b.para) |q| {
            const empty = p.lengthOf(n) == 0;
            q.sel = if (empty) .{ 0, 0 } else .{ charOf(q, @min(n.sel_start, n.sel_end)), charOf(q, @max(n.sel_start, n.sel_end)) };
            q.caret = if (p.has_focus and !n.has("readonly") and n.sel_start == n.sel_end) (if (empty) 0 else charOf(q, n.sel_end)) else null;
        };
        const e = p.ends() orelse return;
        const edit_ = if (p.cas.state.focus) |f| editRoot(f) else null;
        const bare = e[0].n == e[1].n and e[0].at == e[1].at;
        if (bare and edit_ == null) return;
        const Ctx = struct { e: [2]Spot, caret: ?Spot };
        // (asked once for all, not for each run how it lies to the ends)
        if (!bare) p.markBetween(e, true);
        defer if (!bare) p.markBetween(e, false);
        var c = Ctx{ .e = e, .caret = if (edit_ != null and p.has_focus and bare) e[1] else null };
        const walk = struct {
            fn f(x: *Ctx, b: *Box) void {
                if (b.lined) if (b.para) |q| {
                    q.sel = .{ 0, 0 };
                    q.caret = null;
                    var lo: ?u32 = null;
                    var hi: u32 = 0;
                    for (q.runs) |r| {
                        if (r.kind != .text) continue;
                        const n = r.box.node orelse continue;
                        if (x.caret) |k| if (k.n == n) {
                            q.caret = r.to;
                            for (r.from..r.to) |i| if (q.chars[i].src >= k.at) {
                                q.caret = @intCast(i);
                                break;
                            };
                        };
                        if (!n.is.marked) continue;
                        const from: u32 = if (n == x.e[0].n) x.e[0].at else 0;
                        const to: u32 = if (n == x.e[1].n) x.e[1].at else std.math.maxInt(u32);
                        for (r.from..r.to) |i| if (q.chars[i].src >= from and q.chars[i].src < to) {
                            if (lo == null) lo = @intCast(i);
                            hi = @intCast(i + 1);
                        };
                    }
                    if (lo) |l| q.sel = .{ l, hi };
                };
                if (b.lined and b.para != null and b.para.?.lines.len == 0) if (x.caret) |k| if (k.n == b.node) {
                    b.para.?.caret = 0;
                };
                if (b.kind == .field) return;
                var k = b.first;
                while (k) |z| : (k = z.next) if (z.kind != .text and z.kind != .br) f(x, z);
            }
        }.f;
        walk(&c, p.root orelse return);
    }
    fn markBetween(p: *Page, e: [2]Spot, on: bool) void {
        var n = e[0].n;
        while (n) |x| : (n = x.afterSeen(p.doc.node)) {
            x.is.marked = on;
            if (x == e[1].n) break;
        }
    }
    /// The words that are marked, blocks on lines of their own.
    pub fn markedText(p: *Page) []const u8 {
        if (p.cas.state.focus) |n| if (forms.isText(n)) {
            if (n.isEl(.input) and forms.typeOf(n) == .password) return "";
            const c = forms.held(n) orelse return "";
            const s = c.sub(@min(@min(n.sel_start, n.sel_end), c.len()), @min(@max(n.sel_start, n.sel_end), c.len()));
            return js.strings.toUtf8(s, p.work.alloc(u8, s.len() * 3) catch return "");
        };
        const e = p.ends() orelse return "";
        var out: js.heap.List(u8) = .{};
        var n: ?*Node = e[0].n;
        var block: ?*Box = null;
        while (n) |x| : (n = x.afterSeen(p.doc.node)) {
            if (x.kind == .text and boxes.of(x) != null) {
                const c = x.data.?.chars();
                const from: usize = if (x == e[0].n) @min(e[0].at, c.len()) else 0;
                const to: usize = if (x == e[1].n) @min(e[1].at, c.len()) else c.len();
                var b: ?*Box = boxes.of(x).?.parent;
                while (b) |q| : (b = q.parent) if (q.kind != .inline_ and q.kind != .text and !q.anon) break;
                if (block != null and b != block and out.n > 0) _ = out.add(&p.work, if (block.?.kind == .cell and b.?.kind == .cell) '\t' else '\n') catch return "";
                block = b;
                var t: [4]u8 = undefined;
                var i = from;
                while (i < to) {
                    const q = c.point(i);
                    i += q.n;
                    const cp = if (q.cp == '\n' and !boxes.of(x).?.style.keepsLines()) ' ' else q.cp;
                    if (cp == ' ' and out.n > 0 and (out.items[out.n - 1] == ' ' or out.items[out.n - 1] == '\n') and !boxes.of(x).?.style.keepsSpaces()) continue;
                    for (t[0..js.strings.encode(cp, &t)]) |u| _ = out.add(&p.work, u) catch return "";
                }
            } else if (x.isEl(.br)) _ = out.add(&p.work, '\n') catch return "";
            if (x == e[1].n) break;
        }
        return out.slice();
    }

    // Keys

    pub fn copy(p: *Page, cut: bool) void {
        if (p.within()) |f| return f.page.copy(cut);
        p.work.reset();
        const n = p.cas.state.focus orelse p.doc.find(.body) orelse return;
        const r = p.call(.copy, &.{ n.value(), Value.boolean(cut) });
        // The page may give its own words.
        if (r) |x| if (x.isString()) {
            const c = (p.vm.toFlat(x) catch return).chars();
            return p.out.copy(p.out.ctx, 0, js.strings.toUtf8(c, p.work.alloc(u8, c.len() * 3) catch return));
        };
        const t = p.markedText();
        if (t.len == 0) return;
        p.out.copy(p.out.ctx, 0, t);
        if (cut) if (p.cas.state.focus) |f| {
            if (forms.isText(f)) p.replace(f, "", "deleteByCut") else if (editRoot(f)) |e| p.edit(e, "", "deleteByCut");
        };
    }
    pub fn pasteText(p: *Page, words: []const u8) void {
        if (p.within()) |f| return f.page.pasteText(words);
        p.now = p.out.mono(p.out.ctx);
        const n = p.cas.state.focus orelse p.doc.find(.body) orelse return;
        if (p.call(.paste, &.{ n.value(), p.vm.str(words) catch return })) |r| if (!r.truthy()) return;
        if (forms.isText(n)) p.replace(n, words, "insertFromPaste") else if (editRoot(n)) |e| p.edit(e, words, "insertFromPaste");
    }
    /// Words from the keyboard, or from an input method.
    pub fn typeText(p: *Page, words: []const u8) void {
        if (p.within()) |f| return f.page.typeText(words);
        p.now = p.out.mono(p.out.ctx);
        const n = p.cas.state.focus orelse return;
        if (forms.isText(n)) p.replace(n, words, "insertText") else if (editRoot(n)) |e| p.edit(e, words, "insertText");
    }
    /// `words`: what the key would write; may be empty.
    pub fn key(p: *Page, up: bool, name: []const u8, code: []const u8, m: Mods, again: bool, words: []const u8) void {
        p.now = p.out.mono(p.out.ctx);
        p.work.reset();
        if (p.within()) |f| {
            f.touched = p.now;
            f.past = null;
            f.page.key(up, name, code, m, again, words);
            if (f.past) |back| p.focus(p.nextFocus(back), true, true);
            return;
        }
        if (p.popup) |*q| if (!up) {
            if (eq(name, "Escape") or eq(name, "Tab")) p.popup = null else if (eq(name, "Enter") or eq(name, " ")) {
                const n = q.n;
                const hot = q.hot;
                p.popup = null;
                if (hot) |i| p.choose(n, i);
            } else if (eq(name, "ArrowDown") or eq(name, "ArrowUp")) {
                const h = q.hot orelse 0;
                q.hot = if (eq(name, "ArrowDown")) @min(h + 1, q.count - 1) else h -| 1;
                const y = @as(f32, @floatFromInt(q.hot.?)) * q.row;
                q.scroll = std.math.clamp(q.scroll, y + q.row + 2 - q.r.h, y);
            }
            p.doc.soil(.paint);
            return;
        };
        const vm = &p.vm;
        const n = p.cas.state.focus orelse p.doc.find(.body) orelse p.doc.node;
        if (p.call(.key, &.{ Value.boolean(up), n.value(), vm.str(name) catch return, vm.str(code) catch return, modsOf(m), Value.boolean(again) })) |r| if (!r.truthy()) return;
        if (!n.is.connected) return;
        if (up) {
            if (eq(name, " ") and pressable(n, true)) _ = p.call(.click, &.{n.value()});
            return;
        }
        if (m.ctrl and !m.alt) {
            if (eqi(name, "c")) return p.copy(false);
            if (eqi(name, "x")) return p.copy(true);
            if (eqi(name, "a")) {
                if (forms.isText(n)) {
                    n.sel_start = 0;
                    n.sel_end = p.lengthOf(n);
                    p.doc.soil(.paint);
                } else p.markAll(editRoot(n) orelse p.doc.node);
                return;
            }
            if (eqi(name, "z") and forms.isText(n)) return p.undoLast(n);
        }
        if (eq(name, "Tab")) {
            if (editRoot(n) != null and !m.shift and false) return;
            if (p.nextFocus(m.shift)) |x| p.focus(x, true, true);
            return;
        }
        if (mac) if (macKey(name, m)) |k| {
            if (forms.isText(n)) {
                _ = p.fieldKey(n, k.name, k.m);
                return;
            }
            if (editRoot(n)) |e| {
                _ = p.editKey(e, k.name, k.m);
                return;
            }
        };
        if (forms.isText(n)) {
            if (p.fieldKey(n, name, m)) return;
            if (words.len > 0 and (!m.ctrl or m.alt)) return p.replace(n, words, "insertText");
            if (m.ctrl) return;
            if (!eq(name, "PageUp") and !eq(name, "PageDown")) return;
        } else if (editRoot(n)) |e| {
            if (p.editKey(e, name, m)) return;
            if (words.len > 0 and (!m.ctrl or m.alt)) return p.edit(e, words, "insertText");
        } else if (p.controlKey(n, name)) return;
        if (m.ctrl or m.alt or m.meta) return;
        p.scrollKey(n, name, m);
    }
    fn eq(a: []const u8, b: []const u8) bool {
        return std.mem.eql(u8, a, b);
    }
    /// Moving in a text with Command (to an end) or Option (by words), as the
    /// keys that do it elsewhere.
    fn macKey(name: []const u8, m: Mods) ?struct { name: []const u8, m: Mods } {
        var x = m;
        if (m.alt and !m.ctrl) {
            x.alt = false;
            x.ctrl = true;
            for ([_][]const u8{ "ArrowLeft", "ArrowRight", "Backspace", "Delete" }) |k| if (eq(name, k)) return .{ .name = k, .m = x };
        }
        if (m.ctrl and !m.alt) {
            x = m;
            x.ctrl = false;
            if (eq(name, "ArrowLeft")) return .{ .name = "Home", .m = x };
            if (eq(name, "ArrowRight")) return .{ .name = "End", .m = x };
            if (eq(name, "ArrowUp")) return .{ .name = "Home", .m = m };
            if (eq(name, "ArrowDown")) return .{ .name = "End", .m = m };
        }
        return null;
    }
    fn eqi(a: []const u8, b: []const u8) bool {
        return std.ascii.eqlIgnoreCase(a, b);
    }
    fn pressable(n: *Node, space: bool) bool {
        if (n.isEl(.button) or n.isEl(.summary)) return true;
        if (n.isEl(.a)) return !space;
        return n.isEl(.input) and switch (forms.typeOf(n)) {
            .checkbox, .radio => space,
            .button, .submit, .reset, .image, .file, .color => true,
            else => false,
        };
    }
    fn controlKey(p: *Page, n: *Node, name: []const u8) bool {
        if (eq(name, "Enter")) {
            if (pressable(n, false)) {
                _ = p.call(.click, &.{n.value()});
                return true;
            }
            if (n.isEl(.input) or n.isEl(.select)) return p.submitBy(n);
            return false;
        }
        if (eq(name, " ")) {
            if (n.isEl(.select)) {
                p.openPopup(n);
                return true;
            }
            if (n.isEl(.audio)) {
                _ = p.call(.pressed, &.{ n.value(), Value.int(0), Value.int(0) });
                return true;
            }
            return pressable(n, true);
        }
        const down = eq(name, "ArrowDown") or eq(name, "ArrowRight");
        const up = eq(name, "ArrowUp") or eq(name, "ArrowLeft");
        if (n.isEl(.select) and (down or up)) {
            const cur = forms.chosen(n);
            var it = forms.options(n);
            var prev: ?*Node = null;
            var take_next = false;
            var to: ?*Node = null;
            while (it.next()) |o| {
                if (css.isDisabled(o)) continue;
                if (take_next) {
                    to = o;
                    break;
                }
                if (o == cur) {
                    if (up) {
                        to = prev;
                        break;
                    }
                    take_next = true;
                }
                prev = o;
            }
            if (to) |o| {
                setChosen(n, o);
                p.doc.soil(.style);
                _ = p.call(.both, &.{n.value()});
            }
            return true;
        }
        if (n.isEl(.input)) switch (forms.typeOf(n)) {
            .range => {
                const l = forms.limits(n);
                const s = if (l.step > 0) l.step else (l.max - l.min) / 100;
                const x = forms.rangeAt(n);
                const to = if (eq(name, "ArrowUp") or eq(name, "ArrowRight")) x + s else if (eq(name, "ArrowDown") or eq(name, "ArrowLeft")) x - s else if (eq(name, "PageUp")) x + (l.max - l.min) / 10 else if (eq(name, "PageDown")) x - (l.max - l.min) / 10 else if (eq(name, "Home")) l.min else if (eq(name, "End")) l.max else return false;
                const y = forms.snap(l, to);
                if (y != x) {
                    p.setRange(n, y);
                    p.typed = false;
                    _ = p.call(.changed, &.{n.value()});
                }
                return true;
            },
            .radio => if (down or up) {
                // To the next of its group
                const f = forms.formOf(n);
                const nm = n.attr("name") orelse return true;
                var first: ?*Node = null;
                var last: ?*Node = null;
                var prev: ?*Node = null;
                var next: ?*Node = null;
                var past = false;
                var x: ?*Node = p.doc.node;
                while (x) |y| : (x = y.every(p.doc.node)) {
                    if (!y.isEl(.input) or forms.typeOf(y) != .radio or forms.formOf(y) != f or css.isDisabled(y)) continue;
                    const o = y.attr("name") orelse continue;
                    if (!o.chars().eql(nm.chars())) continue;
                    if (first == null) first = y;
                    last = y;
                    if (y == n) past = true else if (!past) prev = y else if (next == null) next = y;
                }
                const to = if (down) next orelse first else prev orelse last;
                if (to) |y| {
                    p.focus(y, true, true);
                    _ = p.call(.click, &.{y.value()});
                }
                return true;
            },
            .date, .time, .month, .week, .@"datetime-local" => {},
            else => {},
        };
        return false;
    }
    fn submitBy(p: *Page, n: *Node) bool {
        const f = forms.formOf(n) orelse return false;
        var by: ?*Node = null;
        var fields: u32 = 0;
        var x: ?*Node = p.doc.node;
        while (x) |y| : (x = y.every(p.doc.node)) {
            if (y.kind != .element or forms.formOf(y) != f) continue;
            if (by == null and forms.submits(y)) by = y;
            if (forms.isText(y) and y.isEl(.input)) fields += 1;
        }
        if (by == null and fields > 1) return true;
        if (by) |b| if (css.isDisabled(b)) return true;
        p.leave(n);
        p.was = Value.str(forms.value(&p.doc, n) catch p.vm.empty);
        _ = p.call(.submit, &.{ f.value(), if (by) |b| b.value() else Value.nil });
        return true;
    }
    /// Keys that move in a field or take from it. True: it was one.
    fn fieldKey(p: *Page, n: *Node, name: []const u8, m: Mods) bool {
        const c = forms.held(n) orelse js.value.Chars{ .a = "" };
        const len: u32 = @intCast(c.len());
        const lo = @min(@min(n.sel_start, n.sel_end), len);
        const hi = @min(@max(n.sel_start, n.sel_end), len);
        const cur = @min(n.sel_end, len);
        const wide = n.isEl(.textarea);
        if (eq(name, "Enter")) {
            if (wide) {
                p.replace(n, "\n", "insertLineBreak");
                return true;
            }
            return p.submitBy(n) or true;
        }
        if (eq(name, "Backspace") or eq(name, "Delete")) {
            if (lo == hi) {
                const back = eq(name, "Backspace");
                n.sel_start = if (back) (if (m.ctrl) wordLeft(c, cur) else stepLeft(c, cur)) else cur;
                n.sel_end = if (back) cur else if (m.ctrl) wordRight(c, cur) else stepRight(c, cur);
                if (n.sel_start == n.sel_end) return true;
                p.replace(n, "", if (back) "deleteContentBackward" else "deleteContentForward");
            } else p.replace(n, "", "deleteContentBackward");
            return true;
        }
        var to: u32 = undefined;
        const b = inner(n);
        const q = if (b) |x| x.para else null;
        const rtl = if (b) |x| x.style.rtl else false;
        const left = eq(name, "ArrowLeft");
        const right = eq(name, "ArrowRight");
        if (left or right) {
            const back = left != rtl;
            to = if (lo != hi and !m.shift) (if (back) lo else hi) else if (m.ctrl) (if (back) wordLeft(c, cur) else wordRight(c, cur)) else if (back) stepLeft(c, cur) else stepRight(c, cur);
        } else if (eq(name, "Home") or eq(name, "End")) {
            const start_ = eq(name, "Home");
            to = if (start_) 0 else len;
            if (wide and !m.ctrl) if (q) |z| if (z.lines.len > 0) {
                const l = &z.lines[z.lineOf(charOf(z, cur))];
                const e = if (l.hard and l.to > l.from) l.to - 1 else l.to;
                to = if (start_) (if (l.from < z.chars.len) z.chars[l.from].src else len) else if (e < z.chars.len) z.chars[e].src else len;
            };
        } else if (eq(name, "ArrowUp") or eq(name, "ArrowDown")) {
            const down = eq(name, "ArrowDown");
            if (!wide) {
                if (forms.typeOf(n) == .number and !n.has("readonly")) {
                    p.stepNumber(n, down);
                    return true;
                }
                to = if (down) len else 0;
            } else {
                const z = q orelse return true;
                if (z.lines.len == 0) return true;
                const k = charOf(z, cur);
                const l = z.lineOf(k);
                if (!down and l == 0) to = 0 else if (down and l + 1 == z.lines.len) to = len else {
                    const i = z.at(if (down) l + 1 else l - 1, z.caretX(l, k));
                    to = if (i < z.chars.len) z.chars[i].src else len;
                }
            }
        } else return false;
        n.sel_end = to;
        if (!m.shift) n.sel_start = to;
        p.typing = false;
        p.resetBlink();
        p.seeCaret(n);
        return true;
    }
    fn stepNumber(p: *Page, n: *Node, down: bool) void {
        const s = if (n.attrIs("step", "any")) 1 else n.attrNum("step") orelse 1;
        var x = (forms.num(n.data) orelse 0) + if (down) -s else s;
        if (n.attrNum("min")) |k| x = @max(x, k);
        if (n.attrNum("max")) |k| x = @min(x, k);
        x = @round(x * 1e10) / 1e10;
        const t = p.vm.toFlat(Value.num(x)) catch return p.halt();
        p.setText(n, t, @intCast(t.len));
        _ = p.call(.both, &.{n.value()});
        p.was = Value.str(t);
    }
    fn stepLeft(c: js.value.Chars, at_: u32) u32 {
        var i = at_;
        while (i > 0) {
            i -= 1;
            if (!joins(c, i)) break;
        }
        return i;
    }
    fn stepRight(c: js.value.Chars, at_: u32) u32 {
        var i = at_;
        while (i < c.len()) {
            i += 1;
            if (!joins(c, i)) break;
        }
        return i;
    }
    /// No caret stands before this unit.
    fn joins(c: js.value.Chars, i: usize) bool {
        if (i >= c.len() or i == 0) return false;
        const u = c.at(i);
        const w = c.at(i - 1);
        if (u >= 0xDC00 and u < 0xE000 and w >= 0xD800 and w < 0xDC00) {
            // (a colour of skin belongs to what stands before)
            const cp = c.point(i - 1).cp;
            return !(cp < 0x1F3FB or cp > 0x1F3FF) or true;
        }
        if (u == 0x200D or w == 0x200D or (u >= 0xFE00 and u <= 0xFE0F) or (u >= 0x300 and u < 0x370) or (u >= 0x20D0 and u < 0x2100)) return true;
        if (u == 0xD83C and i + 1 < c.len() and c.at(i + 1) >= 0xDFFB and c.at(i + 1) <= 0xDFFF) return true;
        return (u >= 0x591 and u <= 0x5BD) or (u >= 0x64B and u <= 0x65F);
    }
    fn wordLeft(c: js.value.Chars, at_: u32) u32 {
        var i: usize = at_;
        while (i > 0 and dom.isBlank(c.at(i - 1))) i -= 1;
        while (i > 0 and !dom.isBlank(c.at(i - 1))) i -= 1;
        return @intCast(i);
    }
    fn wordRight(c: js.value.Chars, at_: u32) u32 {
        var i: usize = at_;
        while (i < c.len() and !dom.isBlank(c.at(i))) i += 1;
        while (i < c.len() and dom.isBlank(c.at(i))) i += 1;
        return @intCast(i);
    }
    fn scrollKey(p: *Page, n: *Node, name: []const u8, m: Mods) void {
        const h = p.opt.h * 0.88;
        const d: [2]f32 = if (eq(name, "ArrowDown")) .{ 0, 40 } else if (eq(name, "ArrowUp")) .{ 0, -40 } else if (eq(name, "ArrowRight")) .{ 40, 0 } else if (eq(name, "ArrowLeft")) .{ -40, 0 } else if (eq(name, "PageDown") or (eq(name, " ") and !m.shift)) .{ 0, h } else if (eq(name, "PageUp") or eq(name, " ")) .{ 0, -h } else if (eq(name, "End")) .{ 0, 1e7 } else if (eq(name, "Home")) .{ 0, -1e7 } else return;
        p.flush() catch |e| p.fail(e);
        var u: ?*Node = n;
        while (u) |z| : (u = z.over()) {
            if (p.isWindow(z)) break;
            const b = boxes.of(z) orelse continue;
            const axis: u1 = if (d[0] != 0) 0 else 1;
            const o = if (axis == 0) b.style.overflow_x else b.style.overflow_y;
            if ((o == .auto or o == .scroll) and p.most(z, axis) > 0) return p.scrollTo(z, z.scroll_x + d[0], z.scroll_y + d[1], false);
        }
        if (p.root == null) return;
        const may = p.paint.windowScrolls();
        p.scrollTo(null, p.scroll[0] + if (may[0]) d[0] else 0, p.scroll[1] + if (may[1]) d[1] else 0, false);
    }

    // Editable elements

    fn editKey(p: *Page, e: *Node, name: []const u8, m: Mods) bool {
        if (eq(name, "Enter")) {
            p.edit(e, "\n", "insertParagraph");
            return true;
        }
        const s = p.ends() orelse return false;
        const bare = s[0].n == s[1].n and s[0].at == s[1].at;
        if (eq(name, "Backspace") or eq(name, "Delete")) {
            if (bare) {
                const t = p.beside(e, s[1], eq(name, "Backspace")) orelse return true;
                p.marked = if (eq(name, "Backspace")) .{ t, s[1] } else .{ s[1], t };
            }
            p.edit(e, "", "deleteContentBackward");
            return true;
        }
        if (eq(name, "ArrowLeft") or eq(name, "ArrowRight")) {
            const left = eq(name, "ArrowLeft");
            const t = if (!bare and !m.shift) s[if (left) 0 else 1] else p.beside(e, p.marked[1], left) orelse return true;
            p.marked[1] = t;
            if (!m.shift) p.marked[0] = t;
            p.resetBlink();
            return true;
        }
        if (eq(name, "ArrowUp") or eq(name, "ArrowDown") or eq(name, "Home") or eq(name, "End")) {
            const r = bind.spotRect(p, p.marked[1]) orelse return true;
            const t = (if (eq(name, "Home")) p.spotAt(r.x - 1e4, r.y + r.h / 2, false) else if (eq(name, "End")) p.spotAt(r.x + 1e4, r.y + r.h / 2, false) else p.spotAt(r.x, if (eq(name, "ArrowUp")) r.y - r.h * 0.7 else r.y + r.h * 1.7, false)) orelse return true;
            if (!e.contains(t.n)) return true;
            p.marked[1] = t;
            if (!m.shift) p.marked[0] = t;
            p.resetBlink();
            return true;
        }
        return false;
    }
    /// One character on or back inside the editable part.
    fn beside(_: *Page, e: *Node, s: Spot, back: bool) ?Spot {
        const n = s.n orelse return null;
        if (n.kind == .text) {
            const c = n.data.?.chars();
            if (back and s.at > 0) return .{ .n = n, .at = stepLeft(c, @min(s.at, @as(u32, @intCast(c.len())))) };
            if (!back and s.at < c.len()) return .{ .n = n, .at = stepRight(c, s.at) };
        }
        var prev: ?*Node = null;
        var past = false;
        var x: ?*Node = e;
        while (x) |y| : (x = y.after(e)) {
            if (y == n) {
                if (back) return if (prev) |q| .{ .n = q, .at = q.data.?.len } else null;
                past = true;
                continue;
            }
            if (y.kind != .text or y.data.?.len == 0 or boxes.of(y) == null) continue;
            if (past and !back) return .{ .n = y, .at = 0 };
            prev = y;
        }
        return null;
    }
    /// Puts words in place of what is marked in an editable element.
    pub fn edit(p: *Page, e: *Node, words: []const u8, how: []const u8) void {
        p.editIn(e, words, how) catch |x| p.fail(x);
    }
    fn editIn(p: *Page, e: *Node, words: []const u8, how: []const u8) Error!void {
        const vm = &p.vm;
        const d = &p.doc;
        const data = if (words.len > 0) try vm.str(words) else Value.nil;
        if (p.call(.input, &.{ e.value(), Value.boolean(true), try vm.str(how), data })) |r| if (!r.truthy()) return;
        var s = p.ends() orelse [2]Spot{ .{ .n = e, .at = 0 }, .{ .n = e, .at = 0 } };
        if (!e.contains(s[0].n) or !e.contains(s[1].n)) return;
        // Out goes what is marked.
        if (s[0].n != s[1].n) {
            var x: ?*Node = s[0].n;
            var gone: [512]*Node = undefined;
            var k: usize = 0;
            while (x) |y| : (x = y.after(e)) {
                if (y.kind == .text and y != s[0].n and y != s[1].n and k < gone.len) {
                    gone[k] = y;
                    k += 1;
                }
                if (y == s[1].n) break;
            }
            for (gone[0..k]) |y| try p.drop(e, y);
            if (s[1].n.?.kind == .text) {
                const t = s[1].n.?;
                try d.setData(t, try js.strings.sub(vm, t.data.?, @min(s[1].at, t.data.?.len), t.data.?.len));
                // Two paragraphs become one.
                const a = blockOf(e, s[0].n.?);
                const b = blockOf(e, t);
                if (a != b and b != e) {
                    while (b.first) |c| if (a == e) try d.insert(e, c, b) else try d.append(a, c);
                    try d.remove(b);
                }
            }
            if (s[0].n.?.kind == .text) s[1] = .{ .n = s[0].n, .at = s[0].n.?.data.?.len } else s[1] = s[0];
        }
        var n = s[0].n.?;
        if (n.kind != .text) {
            const t = try d.text(vm.empty);
            var ref = n.first;
            for (0..s[0].at) |_| ref = if (ref) |r| r.next else null;
            if (ref) |r| if (r.isEl(.br) and r.next == null) try d.remove(r);
            if (ref != null and ref.?.parent == null) ref = null;
            try d.insert(n, t, ref);
            n = t;
            s = .{ .{ .n = t, .at = 0 }, .{ .n = t, .at = 0 } };
        }
        const old = n.data.?;
        const a = @min(s[0].at, old.len);
        const z = @min(s[1].at, old.len);
        if (std.mem.eql(u8, how, "insertParagraph")) {
            const rest = try js.strings.sub(vm, old, z, old.len);
            try d.setData(n, try js.strings.sub(vm, old, 0, a));
            const b = blockOf(e, n);
            const after = try d.text(rest);
            if (b == e) {
                const br = try d.element("br", .html);
                try d.insert(n.parent.?, br, n.next);
                try d.insert(n.parent.?, after, br.next);
                if (rest.len == 0 and after.next == null) try d.insert(n.parent.?, try d.element("br", .html), after.next);
            } else {
                const c = try d.clone(b, false);
                try d.insert(b.parent.?, c, b.next);
                try d.append(c, after);
                var k = top(b, n).next;
                while (k) |x| {
                    k = x.next;
                    try d.append(c, x);
                }
                for ([_]*Node{ b, c }) |x| if ((try d.textOf(x)).len == 0) try d.append(x, try d.element("br", .html));
            }
            p.marked = .{ .{ .n = after }, .{ .n = after } };
        } else {
            const add = if (data.isString()) try vm.toFlat(data) else vm.empty;
            const x = try js.strings.concat(vm, try js.strings.sub(vm, old, 0, a), add);
            try d.setData(n, try js.strings.concat(vm, x, try js.strings.sub(vm, old, z, old.len)));
            const at_: u32 = @intCast(a + add.len);
            p.marked = .{ .{ .n = n, .at = at_ }, .{ .n = n, .at = at_ } };
        }
        p.resetBlink();
        _ = p.call(.input, &.{ e.value(), Value.boolean(false), try vm.str(how), data });
    }
    fn top(b: *Node, n0: *Node) *Node {
        var n = n0;
        while (n.parent != b) n = n.parent.?;
        return n;
    }
    fn blockOf(e: *Node, n: *Node) *Node {
        var x = n;
        while (x != e) : (x = x.parent.?) if (x.kind == .element) if (boxes.of(x)) |b| if (b.kind != .inline_) return x;
        return e;
    }
    fn drop(p: *Page, e: *Node, n0: *Node) Error!void {
        var n = n0;
        while (n != e) {
            const q = n.parent orelse return;
            try p.doc.remove(n);
            if (q.first != null or q == e) return;
            n = q;
        }
    }

    // ── On top of the page ──────────────────────────────────────────────────

    fn overlay(p: *Page) Oom!void {
        const q = &p.paint;
        q.m = v.Mat.scaling(p.opt.dpr, p.opt.dpr);
        const all = @TypeOf(q.outer){ .r = q.canvas.bounds() };
        if (p.popup) |x| {
            const s = cascade.Cascade.of(x.n) orelse return;
            q.fillRect(.{ .x = x.r.x, .y = x.r.y, .w = x.r.w, .h = x.r.h }, .{ 0.46, 0.46, 0.46, 1 }, all);
            const in = boxes.Rect{ .x = x.r.x + 1, .y = x.r.y + 1, .w = x.r.w - 2, .h = x.r.h - 2 };
            const back: st.Color = if (s.background[3] >= 1) s.background else .{ 1, 1, 1, 1 };
            q.fillRect(in, back, all);
            const t = v.Rect.xywh(in.x, in.y, in.w, in.h).transform(q.m);
            const reg = @TypeOf(q.outer){ .r = v.IRect.around(t).meet(all.r) };
            var it = forms.options(x.n);
            var y = in.y - x.scroll;
            var i: u32 = 0;
            const plain = &(try p.paint_mem.alloc(st.Style, 1))[0];
            plain.* = s.child();
            while (it.next()) |o| : (i += 1) {
                defer y += x.row;
                if (y > in.y + in.h or y + x.row < in.y) continue;
                const hot = x.hot != null and x.hot.? == i;
                if (hot) q.fillRect(.{ .x = in.x, .y = y, .w = in.w, .h = x.row }, .{ 0.12, 0.46, 0.93, 1 }, reg);
                const words = p.optionText(o);
                const w = if (s.rtl) p.lay.width(plain, words) else 0;
                q.plain(words, plain, if (s.rtl) in.x + in.w - w - 6 else in.x + 6, y + x.row / 2 + s.size * 0.36, if (hot) .{ 1, 1, 1, 1 } else if (css.isDisabled(o)) .{ 0.6, 0.6, 0.6, 1 } else s.color, reg);
            }
        }
        if (p.bubble) |*b| {
            const r = p.rectOf(b.n) orelse return;
            const s = &(try p.paint_mem.alloc(st.Style, 1))[0];
            s.* = .{ .size = 14, .family = "segoe ui" };
            const words = b.words[0..b.len];
            const w = p.lay.width(s, words) + 20;
            const x = std.math.clamp(r.x + r.w / 2 - w / 2, 4, @max(4, p.opt.w - w - 4));
            const low = r.y + r.h + 40 < p.opt.h;
            const y = if (low) r.y + r.h + 8 else r.y - 38;
            q.fillRound(.{ .x = x - 1, .y = y - 1, .w = w + 2, .h = 32 }, @splat(.{ 5, 5 }), .{ 0.6, 0.6, 0.6, 1 }, all);
            q.fillRound(.{ .x = x, .y = y, .w = w, .h = 30 }, @splat(.{ 4, 4 }), .{ 1, 1, 1, 1 }, all);
            q.plain(words, s, x + 10, y + 20, st.black, all);
        }
    }
    pub fn showBubble(p: *Page, n: *Node, words: []const u8) void {
        var b: [200]u8 = undefined;
        const k = @min(words.len, b.len);
        @memcpy(b[0..k], words[0..k]);
        p.bubble = .{ .n = n, .words = b, .len = k, .until = p.now + 5000 };
        p.doc.soil(.paint);
    }
    /// Files that the person chose for a field: name, kind, bytes.
    pub fn chosen(p: *Page, list: []const [3][]const u8) void {
        if (p.pick_in) |f| {
            p.pick_in = null;
            return f.page.chosen(list);
        }
        const n = p.picking orelse return;
        p.picking = null;
        p.begin();
        defer p.end();
        p.chosenIn(n, list) catch |e| p.fail(e);
    }
    /// The page on paper, as a PDF in `a`; null: it could not be made, and
    /// the console says why.
    pub fn print(p: *Page, paper: pdf.Paper, a: *Arena) ?[]const u8 {
        p.vm.enter();
        p.now = p.out.mono(p.out.ctx);
        p.simple(null, "beforeprint", false);
        const was = .{ p.opt, p.scroll, p.scrolled, p.paint.canvas };
        p.opt.w = @max(50, paper.w - 2 * paper.margin);
        p.opt.h = @max(50, paper.h - 2 * paper.margin);
        p.opt.dpr = std.math.clamp(paper.dpr, 0.5, 4);
        p.printing = true;
        p.paint.paper = true;
        p.popup = null;
        p.media();
        p.doc.soil(.style);
        const b = p.sheetsOf(paper, a);
        p.opt, p.scroll, p.scrolled, p.paint.canvas = was;
        p.printing = false;
        p.paint.paper = false;
        p.media();
        p.doc.soil(.style);
        p.simple(null, "afterprint", false);
        return b catch |e| {
            if (e == error.TooLarge) p.say(.warn, "The page is too large to be printed.") else p.fail(@errorCast(e));
            return null;
        };
    }
    fn sheetsOf(p: *Page, paper: pdf.Paper, a: *Arena) (Error || error{TooLarge})![]const u8 {
        p.scroll = .{ 0, 0 };
        try p.flush();
        // What is wider than the paper is made smaller, to the half at most.
        if (p.root) |r| if (r.sw > p.opt.w + 1) {
            const k = @min(2, r.sw / p.opt.w);
            p.opt.w *= k;
            p.opt.h *= k;
            p.opt.dpr /= k;
            p.media();
            p.doc.soil(.style);
            try p.flush();
        };
        const r = p.root orelse return error.TooLarge;
        const w: u32 = @intFromFloat(@round(p.opt.w * p.opt.dpr));
        const h: u32 = @intFromFloat(@round(p.opt.h * p.opt.dpr));
        const size = @as(usize, w) * h * 4;
        // The page as it is; without the words that are real; those on top
        const px = a.alloc(u8, size) catch return error.TooLarge;
        const bare = a.alloc(u8, size) catch return error.TooLarge;
        const all = a.alloc(u8, size) catch return error.TooLarge;
        var fonts = Arena{ .region = js.heap.Region.reserve(1 << 30) catch return error.TooLarge };
        defer fonts.region.release();
        var words = Arena{ .region = js.heap.Region.reserve(1 << 30) catch return error.TooLarge };
        defer words.region.release();
        var out = pdf.Writer.init(a, &fonts, paper, &p.text) catch return error.TooLarge;
        var t = tape.Tape{ .a = &words };
        defer p.paint.tape = null;
        const tall = @max(1, r.sh);
        var y: f32 = 0;
        while (y < tall - 0.5) {
            if (out.pages == pdf.most_pages or out.b.len > 200 << 20) return error.TooLarge;
            const end_ = if (y + p.opt.h >= tall) tall else p.cutBefore(r, y, y + p.opt.h);
            p.scroll = .{ 0, y };
            p.unsettled = true;
            try p.flush();
            p.paint.dpr = p.opt.dpr;
            p.paint.dark = false;
            p.paint.root = r;
            const rows: u32 = std.math.clamp(@as(u32, @intFromFloat(@round((end_ - y) * p.opt.dpr))), 1, h);
            t.clear();
            p.paint.tape = &t;
            try p.sheetOnce(px, w, h, rows);
            var real = false;
            if (t.full) t.clear() else for (t.runs.slice()) |*x| {
                x.real = x.c[3] >= 0.01 and (for (t.letters.items[x.from..x.to]) |l| {
                    if (!l.pic and !out.keeps(l.g.face)) break false;
                } else true);
                real = real or x.real;
            }
            if (real) {
                t.leave = true;
                try p.sheetOnce(bare, w, h, rows);
                @memcpy(all, bare);
                const area = v.IRect.wh(w, rows);
                t.lay(&p.paint, v.Canvas.init(all, w, h, @as(usize, w) * 4), area);
                if (!t.check(px, bare, all, w, area)) {
                    t.n = 0;
                    try p.sheetOnce(bare, w, h, rows);
                }
            }
            p.paint.tape = null;
            out.page(if (real) bare else px, w, rows, &t) catch return error.TooLarge;
            y = end_;
        }
        return out.end() catch error.TooLarge;
    }
    fn sheetOnce(p: *Page, px: []u8, w: u32, h: u32, rows: u32) error{TooLarge}!void {
        @memset(px, 255);
        p.paint_mem.reset();
        p.paint.run(v.Canvas.init(px, w, h, @as(usize, w) * 4), v.IRect.wh(w, rows)) catch return error.TooLarge;
    }
    /// The best place for the end of a sheet: no line and no picture is cut
    /// unless it is larger than the sheet.
    fn cutBefore(p: *Page, r: *Box, from: f32, bottom: f32) f32 {
        const Cut = struct {
            off: f32,
            top: f32,
            at: f32,
            fn over(c: *@This(), a: f32, z: f32) void {
                if (a < c.at - 0.5 and z > c.at + 0.5 and a > c.top + 1) c.at = a;
            }
            fn walk(c: *@This(), b: *Box) void {
                const y = b.ay + c.off;
                const one = switch (b.kind) {
                    .replaced, .field, .row => true,
                    else => b.style.whole,
                };
                if (one and b.kind != .inline_) c.over(y, y + b.h);
                if (b.kind == .field) return;
                if (b.lined) if (b.para) |q| for (q.lines) |l| c.over(y + l.y, y + l.y + l.h);
                var k = b.first;
                while (k) |x| : (k = x.next) if (x.kind != .text and x.kind != .br) c.walk(x);
            }
        };
        var c = Cut{ .off = p.paint.scroll[1], .top = from, .at = bottom };
        // A cut that moved up may go through something else.
        for (0..20) |_| {
            const was = c.at;
            c.walk(r);
            if (c.at == was) break;
        }
        return if (c.at > from + 1) c.at else bottom;
    }
    /// Whether the words of `copy` with this id were taken.
    pub fn copied(p: *Page, id: u32, yes: bool) void {
        _ = p.call(.copied, &.{ Value.count(id), Value.boolean(yes) });
    }
    pub const Drag = enum(u8) { over, left, drop };
    /// Files from outside are held over the page or let go; only then it gets
    /// them. Whether it takes them there.
    pub fn drag(p: *Page, what: Drag, x: f32, y: f32, m: Mods, list: []const [3][]const u8) bool {
        p.vm.enter();
        p.now = p.out.mono(p.out.ctx);
        p.begin();
        defer p.end();
        const n = if (what == .left) null else p.at(x, y);
        const at_ = [_]Value{ if (n) |q| q.value() else Value.nil, Value.num(x), Value.num(y), modsOf(m) };
        const r = p.call(.drop, &.{ Value.count(@intFromEnum(what)), at_[0], at_[1], at_[2], at_[3], if (what == .drop) Value.obj(p.filesOf(list) catch |e| {
            p.fail(e);
            return false;
        }) else Value.nil }) orelse return false;
        if (r.truthy()) return true;
        // A field for files takes them by itself.
        const f = n orelse return false;
        if (!f.isEl(.input) or forms.typeOf(f) != .file or css.isDisabled(f)) return false;
        if (what == .drop and list.len > 0) p.chosenIn(f, if (f.has("multiple")) list else list[0..1]) catch |e| p.fail(e);
        return true;
    }
    fn filesOf(p: *Page, list: []const [3][]const u8) Error!*Object {
        const vm = &p.vm;
        const all = try vm.newArray(0);
        for (list) |f| {
            const b = try js.typed.new(vm, .u8, f[2].len);
            @memcpy(js.object.typedBytes(b), f[2]);
            try js.object.append(vm, all, Value.obj(try vm.arrayOf(&.{ try vm.str(f[0]), try vm.str(f[1]), Value.obj(b) })));
        }
        return all;
    }
    fn chosenIn(p: *Page, n: *Node, list: []const [3][]const u8) Error!void {
        const vm = &p.vm;
        const all = try p.filesOf(list);
        if (list.len == 1) n.data = try js.strings.utf8(vm, list[0][0]) else {
            var b: [40]u8 = undefined;
            n.data = try js.strings.utf8(vm, std.fmt.bufPrint(&b, "{d} files", .{list.len}) catch "");
        }
        p.doc.soil(.style);
        _ = p.call(.files, &.{ n.value(), Value.obj(all) });
    }
};
