//! A page inside of a page (<iframe>): a second page on the same thread, with
//! a document and a world of scripts of its own. It paints into a picture that
//! the page around it shows. The two share no objects: they send each other
//! messages. What it wants of the outside its page asks for, and says for whom.
const std = @import("std");
const js = @import("js");
const v = @import("vector");
const dom = @import("dom.sig");
const css = @import("css.sig");
const boxes = @import("boxes.sig");
const text = @import("text.sig");
const page = @import("page.sig");
const worker = @import("worker.sig");
const Page = page.Page;
const Node = dom.Node;
const Media = page.Media;
const Arena = js.heap.Arena;
const Region = js.heap.Region;
const Oom = error{OutOfMemory};

/// How deep pages may lie in each other, and how many side by side.
const deepest = 3;
pub const most = 12;

/// What the sandbox attribute leaves to it.
const May = struct {
    boxed: bool = false,
    scripts: bool = true,
    same: bool = true,
    forms: bool = true,
    popups: bool = true,
    modals: bool = true,
    downloads: bool = true,
    /// To send the page around it elsewhere: at any time, or after a click.
    top: bool = true,
    top_pressed: bool = true,

    fn read(n: *const Node) May {
        const s = n.attr("sandbox") orelse return .{};
        var b: [600]u8 = undefined;
        const c = s.chars();
        const l = js.strings.toUtf8(c.sub(0, @min(c.len(), b.len / 3)), &b);
        const on = struct {
            fn f(all: []const u8, w: []const u8) bool {
                var it = std.mem.tokenizeAny(u8, all, " \t\r\n\x0c");
                while (it.next()) |x| if (std.ascii.eqlIgnoreCase(x, w)) return true;
                return false;
            }
        }.f;
        return .{
            .boxed = true,
            .scripts = on(l, "allow-scripts"),
            .same = on(l, "allow-same-origin"),
            .forms = on(l, "allow-forms"),
            .popups = on(l, "allow-popups"),
            .modals = on(l, "allow-modals"),
            .downloads = on(l, "allow-downloads"),
            .top = on(l, "allow-top-navigation"),
            .top_pressed = on(l, "allow-top-navigation-by-user-activation"),
        };
    }
};
const Next = struct { url: []const u8, body: []const u8 = "", post: bool = false, own: bool = false };

pub const Frame = struct {
    id: u32,
    /// The element, and the page it is in.
    node: *Node,
    boss: *Page,
    depth: u8,
    mem: Arena = .{},
    /// Of `next` and `asked`.
    room: Arena = .{},
    pixels: Arena = .{},
    /// Messages between scripts.
    in: worker.Box(worker.Said) = .{},
    out: worker.Box(worker.Said) = .{},
    page: Page = undefined,
    made: bool = false,
    m: Media = .{ .kind = .canvas },
    /// Its element names another document; it goes elsewhere; it is no longer
    /// in the document.
    anew: bool = true,
    next: ?Next = null,
    gone: bool = false,
    asked: []const u8 = "",
    may: May = .{},
    /// Its origin is nobody's, or the one of the page around it.
    sealed: bool = false,
    inherits: bool = false,
    /// Its element was told that it is there.
    told: bool = false,
    /// It lies in the window.
    seen: bool = true,
    /// When the person last did something in it.
    touched: f64 = -1e9,
    /// The focus has left it behind its last (true: before its first) element.
    past: ?bool = null,
    /// Requests that nobody takes.
    refused: js.heap.List(u32) = .{},
    /// It asked for a microphone or a camera, or which there are: no.
    denied: u32 = 0,
    listed: u32 = 0,

    pub fn make(boss: *Page, n: *Node) Oom!?*Frame {
        const depth = if (boss.outer) |f| f.depth + 1 else 1;
        if (depth > deepest or boss.frames.n >= most) return null;
        var mem = Arena{ .region = try Region.reserve(@sizeOf(Frame) + (1 << 20)) };
        errdefer mem.region.release();
        const f = &(try mem.alloc(Frame, 1))[0];
        f.* = .{ .id = boss.next_id, .node = n, .boss = boss, .depth = depth };
        boss.next_id += 1;
        errdefer {
            f.in.deinit();
            f.out.deinit();
            f.room.region.release();
            f.pixels.region.release();
        }
        try f.in.init();
        try f.out.init();
        f.room.region = try Region.reserve(256 << 20);
        f.pixels.region = try Region.reserve(1 << 30);
        f.mem = mem;
        return f;
    }
    pub fn end(f: *Frame) void {
        f.drop();
        if (f.made) {
            f.hush();
            f.page.deinit();
        }
        f.in.deinit();
        f.out.deinit();
        f.room.region.release();
        f.pixels.region.release();
        var r = f.mem.region;
        r.release();
    }
    /// Nothing that its document asked for is waited for any longer.
    fn drop(f: *Frame) void {
        const b = f.boss;
        for (b.wants.slice()) |x| if (x.for_ == .frame and x.for_.frame.f == f.id) b.unwant(x.id);
        for (b.sockets.slice()) |*x| if (x.id != 0 and x.fr == f.id) {
            b.socketCall(.{ .close = .{ .id = x.id, .code = 1001, .reason = "" } });
            x.* = .{};
        };
        f.refused.n = 0;
        f.denied = 0;
        f.listed = 0;
    }

    // ── What is heard of it: through the page around it ─────────────────────

    fn beHeard(f: *Frame) void {
        const b = f.boss;
        const m = f.page.sound orelse return;
        const on = b.openSound() catch |e| return b.fail(e);
        if (b.sound) |x| x.invite(m, true);
        m.heard = on;
    }
    fn hush(f: *Frame) void {
        const m = f.page.sound orelse return;
        if (f.boss.sound) |x| x.invite(m, false);
        f.boss.sound_at = f.boss.now;
    }

    // ── What it shows ───────────────────────────────────────────────────────

    /// Where it goes next; `step` begins it. (No script of it runs then.)
    pub fn order(f: *Frame, x: Next) Oom!void {
        for (f.boss.wants.slice()) |w| if (w.for_ == .frame and w.for_.frame.f == f.id and w.for_.frame.theirs == 0) f.boss.unwant(w.id);
        f.anew = false;
        f.next = null;
        f.room.reset();
        f.next = .{ .url = try f.room.dupe(x.url), .body = try f.room.dupe(x.body), .post = x.post, .own = x.own };
    }
    fn open(f: *Frame) Oom!void {
        const b = f.boss;
        f.anew = false;
        f.told = false;
        f.may = .read(f.node);
        if (f.node.attr("srcdoc")) |s| {
            const mark = b.work.used;
            defer b.work.used = mark;
            const c = s.chars();
            return f.put(js.strings.toUtf8(c, try b.work.alloc(u8, c.len() * 3)), "about:srcdoc", false);
        }
        const s = f.node.attr("src") orelse return f.put("", "about:blank", false);
        const u = try b.whole(s) orelse return f.excuse("its address leads nowhere");
        try f.order(.{ .url = u });
    }
    fn travel(f: *Frame, x: Next) Oom!void {
        const b = f.boss;
        const starts = std.mem.startsWith;
        f.told = false;
        f.asked = x.url;
        if (starts(u8, x.url, "javascript:")) b.once(.warn, "A page inside of the page has a script as its address; this viewer does not run it.");
        if (x.url.len == 0 or starts(u8, x.url, "about:") or starts(u8, x.url, "javascript:")) return f.put("", "about:blank", false);
        if (starts(u8, x.url, "data:") or starts(u8, x.url, "blob:")) {
            const mark = b.work.used;
            defer b.work.used = mark;
            const d = try b.inside(x.url) orelse return f.excuse("nothing is known at its address");
            const h = try b.work.alloc(u8, d.mime.len + 20);
            return f.came(.{ .id = 0, .headers = std.fmt.bufPrint(h, "content-type: {s}", .{d.mime}) catch unreachable, .body = d.bytes, .url = x.url });
        }
        var q: ?*Page = b;
        while (q) |p| : (q = if (p.outer) |o| o.boss else null) if (std.mem.eql(u8, bare(p.url), bare(x.url))) return f.excuse("it is the page itself");
        if (b.out.frame == null) return f.excuse("this viewer loads no other pages here");
        const from = if (x.own and f.made) f.page.fromOf() else b.fromOf();
        _ = try b.wantFrom(.{ .frame = .{ .f = f.id, .theirs = 0, .parts = false } }, .{ .id = 0, .what = .frame, .url = x.url, .method = if (x.post) "POST" else "GET", .headers = if (x.post) "content-type: application/x-www-form-urlencoded\r\n" else "", .body = x.body }, from);
    }
    fn bare(u: []const u8) []const u8 {
        return u[0 .. std.mem.indexOfScalar(u8, u, '#') orelse u.len];
    }
    /// The document it asked for.
    pub fn came(f: *Frame, a: Page.Answer) void {
        f.take(a) catch f.boss.say(.@"error", "There is no memory for a page inside of the page.");
    }
    fn take(f: *Frame, a: Page.Answer) Oom!void {
        const b = f.boss;
        if (a.status == 0) return f.excuse(if (a.why.len > 0) a.why else "it did not come");
        const u = if (a.url.len > 0) a.url else f.asked;
        if (try f.barred(a.headers, u)) return f.excuse("its site does not allow to show it inside of this page");
        const kind0 = header(a.headers, "content-type") orelse "text/html";
        const kind = css.trim(kind0[0 .. std.mem.indexOfScalar(u8, kind0, ';') orelse kind0.len]);
        const is = std.ascii.eqlIgnoreCase;
        if (kind.len == 0 or is(kind, "text/html") or is(kind, "application/xhtml+xml")) return f.put(a.body, u, std.mem.startsWith(u8, u, "data:"));
        const mark = b.work.used;
        defer b.work.used = mark;
        const picture = std.ascii.startsWithIgnoreCase(kind, "image/");
        if (!picture and !std.ascii.startsWithIgnoreCase(kind, "text/") and !is(kind, "application/json")) return f.excuse("it is a file, not a page");
        const words = if (picture) u else a.body;
        const o = try b.work.alloc(u8, words.len * 6 + 100);
        var n: usize = 0;
        for ([_][]const u8{ if (picture) "<body style=\"margin:0\"><img style=\"max-width:100%\" src=\"" else "<pre style=\"white-space:pre-wrap\">", words, if (picture) "\">" else "</pre>" }, 0..) |s, i| for (s) |c| {
            const q: []const u8 = if (i != 1) (&c)[0..1] else switch (c) {
                '"' => "&quot;",
                '&' => "&amp;",
                '<' => "&lt;",
                else => (&c)[0..1],
            };
            @memcpy(o[n..][0..q.len], q);
            n += q.len;
        };
        return f.put(o[0..n], u, true);
    }
    /// Words in place of the page.
    fn excuse(f: *Frame, why: []const u8) Oom!void {
        var b: [900]u8 = undefined;
        const w = why[0..@min(why.len, 200)];
        const s = std.fmt.bufPrint(&b, "The page inside of this page cannot be shown: {s}. {s}", .{ w, f.asked[0..@min(f.asked.len, 400)] }) catch w;
        f.boss.say(.warn, s);
        var h: [600]u8 = undefined;
        // (`why` may be words of the outside)
        var plain: [200]u8 = undefined;
        for (w, plain[0..w.len]) |c, *d| d.* = if (c == '<' or c == '&') ' ' else c;
        try f.put(std.fmt.bufPrint(&h, "<body style=\"margin:12px;font:13px sans-serif;color:#555;background:#f3f3f3\">This page cannot be shown: {s}.", .{plain[0..w.len]}) catch "", "about:blank", true);
    }
    fn put(f: *Frame, src: []const u8, address: []const u8, nobodys: bool) Oom!void {
        const b = f.boss;
        const p = &f.page;
        f.drop();
        f.told = false;
        f.inherits = !nobodys and (std.mem.startsWith(u8, address, "about:") or std.mem.startsWith(u8, address, "blob:"));
        f.sealed = nobodys or !f.may.same or ((f.inherits and b.outer != null) and b.outer.?.sealed);
        if (!f.made) {
            var o = b.opt;
            o.memory = @max(b.opt.memory / 3, 96 << 20);
            o.w = 300;
            o.h = 150;
            const has = &b.out;
            try orWords(f, p.init(o, .{ .ctx = f, .console = Out.console, .title = Out.words, .go = Out.go, .fetch = Out.fetch, .cancel = Out.cancel, .cursor = Out.cursor, .dialog = Out.dialog, .copy = Out.clip, .download = Out.download, .pick = Out.files, .keep = Out.keep, .cookie = Out.cookie, .print = Out.print, .wall = Out.wall, .mono = Out.mono, .random = Out.random, .offset = Out.offset, .stopping = Out.stopping, .socket = if (has.socket != null and has.frame != null) Out.socket else null, .worker = if (has.worker != null) Out.thread else null, .media = if (has.media != null) Out.media else null, .news = if (has.news != null) Out.news else null, .frame = if (has.frame != null) Out.frame else null }));
            f.made = true;
            for (b.text.fonts[0..b.own_fonts]) |x| p.addFont(.{ .family = x.family, .weight = x.weight, .italic = x.italic, .index = x.index, .bytes = x.bytes, .role = x.role });
        }
        // Its scripts shall find the size that it has here.
        if (b.doc.dirty != .clean) b.flush() catch |e| b.fail(e);
        if (boxes.of(f.node)) |x| if (x.innerW() >= 1 and x.innerH() >= 1) {
            p.opt.w = x.innerW();
            p.opt.h = x.innerH();
        };
        p.outer = f;
        p.paint.open = true;
        try orWords(f, p.load(src, address));
        p.has_focus = b.has_focus and b.within() == f;
        f.seen = true;
    }
    fn orWords(f: *Frame, x: error{ OutOfMemory, Broken }!void) Oom!void {
        x catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            f.boss.say(.@"error", "A page inside of the page could not be started.");
        };
    }

    // ── Whether its site allows it ──────────────────────────────────────────

    fn header(all: []const u8, name: []const u8) ?[]const u8 {
        var it = std.mem.tokenizeAny(u8, all, "\r\n");
        while (it.next()) |l| {
            const k = std.mem.indexOfScalar(u8, l, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(css.trim(l[0..k]), name)) return css.trim(l[k + 1 ..]);
        }
        return null;
    }
    fn barred(f: *Frame, headers: []const u8, u: []const u8) Oom!bool {
        const own = try f.boss.siteOf(u);
        var q: ?*Page = f.boss;
        while (q) |p| : (q = if (p.outer) |o| o.boss else null) {
            if (header(headers, "content-security-policy")) |c| {
                var it = std.mem.splitScalar(u8, c, ';');
                const l = while (it.next()) |d0| {
                    const d = css.trim(d0);
                    if (std.ascii.startsWithIgnoreCase(d, "frame-ancestors")) break d["frame-ancestors".len..];
                } else null;
                if (l) |list| {
                    var w = std.mem.tokenizeAny(u8, list, " \t");
                    const ok = while (w.next()) |x| {
                        if (fits(x, p.site, own)) break true;
                    } else false;
                    if (!ok) return true;
                    continue;
                }
            }
            const x = header(headers, "x-frame-options") orelse continue;
            if (std.ascii.eqlIgnoreCase(x, "deny")) return true;
            if (std.ascii.eqlIgnoreCase(x, "sameorigin") and (own.len == 0 or !std.mem.eql(u8, own, p.site))) return true;
        }
        return false;
    }
    /// Whether a site is meant by a word of frame-ancestors.
    fn fits(w: []const u8, site: []const u8, own: []const u8) bool {
        const cut = std.mem.indexOf(u8, site, "//") orelse return false;
        if (std.mem.eql(u8, w, "*")) return true;
        if (std.ascii.eqlIgnoreCase(w, "'self'")) return std.mem.eql(u8, site, own);
        if (w[w.len - 1] == ':') return std.ascii.eqlIgnoreCase(w, site[0..cut]);
        var h = w;
        if (std.mem.indexOf(u8, w, "://")) |k| {
            // (http also means https)
            if (!std.ascii.startsWithIgnoreCase(site[0..cut], w[0..k])) return false;
            h = w[k + 3 ..];
        }
        h = h[0 .. std.mem.indexOfScalar(u8, h, '/') orelse h.len];
        const port = std.mem.lastIndexOfScalar(u8, h, ':');
        var s = site[cut + 2 ..];
        if (port == null or std.mem.endsWith(u8, h, ":*")) {
            if (port) |k| h = h[0..k];
            s = s[0 .. std.mem.lastIndexOfScalar(u8, s, ':') orelse s.len];
        }
        if (std.mem.startsWith(u8, h, "*.")) return s.len > h.len - 1 and std.ascii.eqlIgnoreCase(s[s.len - (h.len - 1) ..], h[1..]);
        return std.ascii.eqlIgnoreCase(s, h);
    }

    // ── Its turns, given by the page around it ──────────────────────────────

    pub fn step(f: *Frame) void {
        f.stepIn() catch {
            f.told = true;
            f.boss.say(.@"error", "There is no memory for a page inside of the page.");
        };
    }
    fn stepIn(f: *Frame) Oom!void {
        const p = &f.page;
        if (f.anew and !f.sleeps()) try f.open();
        if (f.next) |x| {
            f.next = null;
            try f.travel(x);
        }
        if (!f.made) return;
        while (f.refused.n > 0) {
            f.refused.n -= 1;
            p.answer(.{ .id = f.refused.items[f.refused.n], .status = 0, .why = "this viewer loads nothing for pages inside of pages" });
        }
        if (f.denied != 0) {
            const id = f.denied;
            f.denied = 0;
            p.mediaGiven(.{ .id = id, .why = .denied });
        }
        if (f.listed != 0) {
            const id = f.listed;
            f.listed = 0;
            p.mediaDevices(id, &.{});
        }
        if (p.parsed) {
            var it = f.in.take();
            while (it) |n| : (it = n.next) p.letter(0, n.note);
        }
        var k: u32 = 0;
        while (k < 20 and p.step()) k += 1;
        var it = f.out.take();
        while (it) |n| : (it = n.next) if (!f.gone) f.boss.letter(f.id, n.note);
        if (!f.told and !f.gone and (p.loaded or p.dead) and f.next == null and !f.waits()) {
            f.told = true;
            f.boss.simple(f.node, "load", false);
        }
    }
    /// A document is on its way.
    fn waits(f: *Frame) bool {
        return for (f.boss.wants.slice()) |w| {
            if (w.for_ == .frame and w.for_.frame.f == f.id and w.for_.frame.theirs == 0) break true;
        } else false;
    }
    pub fn lazy(f: *const Frame) bool {
        return f.node.attrIs("loading", "lazy");
    }
    /// It waits until it is near the window.
    fn sleeps(f: *Frame) bool {
        if (f.made or !f.lazy()) return false;
        const b = boxes.of(f.node) orelse return true;
        return b.ay > f.boss.opt.h + 1250 or b.ay + b.h < -1250;
    }
    pub fn wait(f: *Frame) ?f64 {
        if (f.gone or f.next != null or (f.anew and !f.sleeps())) return 0;
        if (!f.made) return null;
        const p = &f.page;
        if (f.refused.n > 0 or f.denied != 0 or f.listed != 0 or f.out.any() or (p.parsed and f.in.any())) return 0;
        if (!f.told and (p.loaded or p.dead) and !f.waits()) return 0;
        return p.wait();
    }
    /// Brings its picture up to date.
    pub fn paint(f: *Frame) void {
        const b = f.boss;
        if (!f.made) return;
        f.seen = false;
        const x = boxes.of(f.node) orelse return;
        const w = x.innerW();
        const h = x.innerH();
        if (w < 1 or h < 1) return;
        f.page.resize(w, h, b.opt.dpr);
        const r = b.rectOf(f.node) orelse return;
        if (!x.style.visible or r.x >= b.opt.w or r.y >= b.opt.h or r.x + r.w <= 0 or r.y + r.h <= 0) return;
        f.seen = true;
        const pw: u32 = @intFromFloat(@min(8192, @ceil(w * b.opt.dpr - 0.01)));
        const ph: u32 = @intFromFloat(@min(8192, @ceil(h * b.opt.dpr - 0.01)));
        if (pw != f.m.w or ph != f.m.h) {
            f.pixels.reset();
            f.m.state = .loading;
            f.m.px = f.pixels.alloc(u8, @as(usize, pw) * ph * 4) catch return;
            f.m.w = pw;
            f.m.h = ph;
            f.m.nat_w = @as(f32, @floatFromInt(pw)) / b.opt.dpr;
            f.m.nat_h = @as(f32, @floatFromInt(ph)) / b.opt.dpr;
            f.page.doc.soil(.paint);
        }
        if (!f.page.frame(v.Canvas.init(f.m.px, pw, ph, @as(usize, pw) * 4))) return;
        f.m.state = .ready;
        b.doc.soil(.paint);
    }
    /// A point of the page around it as one of its own.
    pub fn point(f: *Frame, x: f32, y: f32) [2]f32 {
        const b = boxes.of(f.node) orelse return .{ -1, -1 };
        const q = f.boss.local(b, x, y);
        return .{ q.x - b.left(), q.y - b.head() };
    }
    fn pressed(f: *const Frame) bool {
        return f.boss.now - f.touched < 5000;
    }
    fn sameSite(f: *const Frame) bool {
        return f.page.site.len > 0 and std.mem.eql(u8, f.page.site, f.boss.site) and (f.boss.outer == null or f.boss.outer.?.sameSite());
    }
    /// It sends the page around it, or the one around all, elsewhere.
    pub fn lift(f: *Frame, url: []const u8, body: []const u8, post: bool, top: bool) void {
        if (!(f.may.top or (f.may.top_pressed and f.pressed())) or ((!f.may.boxed and !f.sameSite()) and !f.pressed()))
            return f.boss.say(.warn, "A page inside of the page wanted to send it elsewhere; that was not allowed.");
        var q = f.boss;
        if (top) while (q.outer) |o| {
            q = o.boss;
        };
        q.out.go(q.out.ctx, url, if (post) .post else .here, body);
    }

    const Out = struct {
        fn of(ctx: ?*anyopaque) *Frame {
            return @ptrCast(@alignCast(ctx.?));
        }
        fn console(ctx: ?*anyopaque, level: page.Level, s: []const u8) void {
            const h = &of(ctx).boss.out;
            h.console(h.ctx, level, s);
        }
        fn go(ctx: ?*anyopaque, to: []const u8, how: page.Go, body: []const u8) void {
            const f = of(ctx);
            const h = &f.boss.out;
            switch (how) {
                .new => if (f.may.popups and f.pressed()) h.go(h.ctx, to, .new, body) else f.boss.say(.warn, "A page inside of the page wanted to open another one; that was not allowed."),
                .download => if (f.may.downloads) h.go(h.ctx, to, .download, body) else f.boss.say(.warn, "A page inside of the page is not allowed to download files."),
                .reload => if (std.mem.startsWith(u8, to, "about:")) {
                    f.anew = true;
                } else f.order(.{ .url = to, .own = true }) catch {},
                .here, .post => f.order(.{ .url = to, .body = body, .post = how == .post, .own = true }) catch {},
            }
        }
        fn fetch(ctx: ?*anyopaque, r: page.Request) void {
            const f = of(ctx);
            ask(f, r, f.page.fromOf());
        }
        fn ask(f: *Frame, r: page.Request, from: []const u8) void {
            if (f.boss.out.frame != null) if (f.boss.wantFrom(.{ .frame = .{ .f = f.id, .theirs = r.id, .parts = r.what == .fetch or r.what == .events } }, r, from)) |_| return else |_| {};
            _ = f.refused.add(&f.mem, r.id) catch {};
        }
        /// Of a page in this one.
        fn frame(ctx: ?*anyopaque, c: page.FrameCall) void {
            const f = of(ctx);
            switch (c) {
                .fetch => |x| ask(f, x.r, x.from),
                .socket => |x| _ = f.boss.openSocketFrom(.{ .fr = f.id, .theirs = x.id }, x.url, x.protocols, x.from) catch {},
            }
        }
        fn cancel(ctx: ?*anyopaque, id: u32) void {
            const f = of(ctx);
            for (f.boss.wants.slice()) |w| if (w.for_ == .frame and w.for_.frame.f == f.id and w.for_.frame.theirs == id) return f.boss.unwant(w.id);
        }
        fn socket(ctx: ?*anyopaque, c: page.SocketCall) void {
            const f = of(ctx);
            const b = f.boss;
            if (c == .open) {
                _ = b.openSocketFrom(.{ .fr = f.id, .theirs = c.open.id }, c.open.url, c.open.protocols, f.page.fromOf()) catch {};
                return;
            }
            const theirs = switch (c) {
                inline else => |x| x.id,
            };
            const id = for (b.sockets.slice()) |x| {
                if (x.id != 0 and x.fr == f.id and x.theirs == theirs) break x.id;
            } else return;
            b.socketCall(switch (c) {
                .open => unreachable,
                .send => |x| .{ .send = .{ .id = id, .text = x.text, .bytes = x.bytes } },
                .close => |x| .{ .close = .{ .id = id, .code = x.code, .reason = x.reason } },
            });
        }
        fn cursor(ctx: ?*anyopaque, c: @import("style.sig").Cursor) void {
            const b = of(ctx).boss;
            b.cursor = c;
            b.out.cursor(b.out.ctx, c);
        }
        fn dialog(ctx: ?*anyopaque, how: page.Dialog, words_: []const u8, value: []const u8, o: []u8) ?[]const u8 {
            const f = of(ctx);
            const h = &f.boss.out;
            if (f.may.modals and (f.may.boxed or f.sameSite())) return h.dialog(h.ctx, how, words_, value, o);
            f.boss.say(.warn, "A page inside of the page is not allowed to ask in a window of its own.");
            return null;
        }
        fn clip(ctx: ?*anyopaque, _: u32, s: []const u8) void {
            const h = &of(ctx).boss.out;
            h.copy(h.ctx, 0, s);
        }
        fn download(ctx: ?*anyopaque, name: []const u8, mime: []const u8, bytes: []const u8) void {
            const f = of(ctx);
            const h = &f.boss.out;
            if (f.may.downloads) h.download(h.ctx, name, mime, bytes) else f.boss.say(.warn, "A page inside of the page is not allowed to download files.");
        }
        fn files(ctx: ?*anyopaque, many: bool, accept: []const u8) void {
            const f = of(ctx);
            const h = &f.boss.out;
            f.boss.pick_in = f;
            h.pick(h.ctx, many, accept);
        }
        fn cookie(ctx: ?*anyopaque, site: []const u8, s: []const u8) void {
            const f = of(ctx);
            const h = &f.boss.out;
            if (f.sameSite()) h.cookie(h.ctx, site, s) else f.boss.once(.info, "Cookies that scripts of other sites set inside of this page are not kept.");
        }
        fn wall(ctx: ?*anyopaque) f64 {
            const h = &of(ctx).boss.out;
            return h.wall(h.ctx);
        }
        fn mono(ctx: ?*anyopaque) f64 {
            const h = &of(ctx).boss.out;
            return h.mono(h.ctx);
        }
        fn random(ctx: ?*anyopaque) u64 {
            const h = &of(ctx).boss.out;
            return h.random(h.ctx);
        }
        fn offset(ctx: ?*anyopaque, ms: f64) i32 {
            const h = &of(ctx).boss.out;
            return h.offset(h.ctx, ms);
        }
        fn stopping(ctx: ?*anyopaque) bool {
            const h = &of(ctx).boss.out;
            return h.stopping(h.ctx);
        }
        fn thread(ctx: ?*anyopaque, w: *worker.Worker, c: worker.Call) bool {
            const h = &of(ctx).boss.out;
            return h.worker.?(h.ctx, w, c);
        }
        fn media(ctx: ?*anyopaque, c: page.MediaCall) void {
            const f = of(ctx);
            switch (c) {
                .open => f.beHeard(),
                .close => f.hush(),
                .ask => |x| {
                    f.denied = x.id;
                    f.boss.once(.warn, "A page inside of the page wanted the microphone or the camera; this viewer gives them only to the page itself.");
                },
                .drop => f.denied = 0,
                .list => |x| f.listed = x,
                .stop => {},
            }
        }
        fn news(ctx: ?*anyopaque) void {
            const h = &of(ctx).boss.out;
            h.news.?(h.ctx);
        }
        fn words(_: ?*anyopaque, _: []const u8) void {}
        fn keep(_: ?*anyopaque, _: []const u8, _: bool, _: []const u8) void {}
        fn print(ctx: ?*anyopaque) void {
            of(ctx).boss.once(.warn, "Printing only the page inside of this page is not supported in this viewer.");
        }
    };
};
