//! A page for one that acts on it without eyes: its elements with a number,
//! a role, a name and a place, and what can be done with a number. All of it
//! is read from the document and the layout, past the page's scripts.
const std = @import("std");
const js = @import("js");
const dom = @import("dom.sig");
const css = @import("css.sig");
const forms = @import("forms.sig");
const boxes = @import("boxes.sig");
const cascade = @import("cascade.sig");
const url = @import("url.sig");
const page = @import("page.sig");
const Page = page.Page;
const Node = dom.Node;
const Arena = js.heap.Arena;
const Oom = error{OutOfMemory};
const same = std.ascii.eqlIgnoreCase;

pub const Role = enum(u8) { other, link, button, field, area, checkbox, radio, toggle, select, slider, file, picker, tab, item, summary, editable };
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
    /// Takes the number of a card or an account, or belongs to one.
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
    role: Role,
    is: Is,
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
pub const How = enum(u8) { click, double, right, hover, focus, type, set, choose, check, key, show };
pub const Why = enum(u8) { done, gone, changed, hidden, covered, disabled, secret, money, wrong };
pub const Did = struct { why: Why, by: u32 = 0 };

/// Tells `out` every element that one can do something with, and writes down
/// what the page says in the order of its document; `[n]` marks an element.
pub fn list(p: *Page, ctx: anytype, out: fn (@TypeOf(ctx), Thing) void) Oom![]const u8 {
    return (try listTo(p, ctx, out, 400_000)).words;
}
pub const Said = struct { words: []const u8, cut: bool };
/// The words end after `most` bytes; the elements come all the same.
pub fn listTo(p: *Page, ctx: anytype, out: fn (@TypeOf(ctx), Thing) void, most: usize) Oom!Said {
    p.vm.enter();
    p.now = p.out.mono(p.out.ctx);
    p.flush() catch |e| p.fail(e);
    p.work.reset();
    var w = Words{ .a = &p.work, .all = try p.work.alloc(u8, most) };
    const top = p.doc.node;
    var n: ?*Node = top.first;
    while (n) |x| {
        if (x.kind == .text) {
            if (boxes.of(x) != null and !hidden(x)) if (x.data) |d| w.put(d.chars());
            n = x.pastSeen(top);
            continue;
        }
        if (x.kind != .element or cascade.Cascade.of(x) == null) {
            n = x.pastSeen(top);
            continue;
        }
        const b = boxes.of(x);
        if (x.isEl(.br) or ((((b != null and b.?.kind != .inline_) and b.?.kind != .text) and b.?.style.display != .inline_block) and b.?.style.display != .inline_flex)) w.line();
        if (x.ns == .html) switch (x.tag) {
            .h1, .h2, .h3, .h4, .h5, .h6 => for (0..@intFromEnum(x.tag) - @intFromEnum(dom.Tag.h1) + 1) |_| w.raw("#"),
            .li => w.raw("-"),
            .td, .th => w.raw("|"),
            .iframe => if (p.frameAt(x)) |f| if (f.made and b != null) {
                w.raw(" (a page of its own inside of this one, without numbers: ");
                w.raw(f.page.url[0..@min(f.page.url.len, 500)]);
                w.raw(")");
            },
            .img => if (b != null and roleOf(x) == null) {
                const alt = try attr(p, x, "alt");
                if (alt.len > 0) {
                    w.raw(" (picture: ");
                    w.raw(alt);
                    w.raw(")");
                }
            },
            else => {},
        };
        const role = roleOf(x) orelse {
            n = x.afterSeen(top);
            continue;
        };
        const t = try thingOf(p, x, role);
        x.seal = sealOf(t);
        if ((t.w > 0 and t.h > 0) or role == .file) {
            out(ctx, t);
            var s: [16]u8 = undefined;
            w.raw(std.fmt.bufPrint(&s, " [{d}]", .{t.n}) catch unreachable);
        }
        // (what is written in a field is its value)
        n = if (css.isField(x) and !x.isEl(.button)) x.pastSeen(top) else x.afterSeen(top);
    }
    // (no half character at the end)
    const cut = w.n == most;
    var k = w.n;
    while (cut and k > 0 and w.all[k - 1] & 0xC0 == 0x80) k -= 1;
    if (cut and k > 0 and w.all[k - 1] >= 0xC0 and w.n - k + 1 < (std.unicode.utf8ByteSequenceLength(w.all[k - 1]) catch 1)) w.n = k - 1;
    return .{ .words = std.mem.trim(u8, w.all[0..w.n], " \n"), .cut = cut };
}

const Words = struct {
    a: *Arena,
    all: []u8,
    n: usize = 0,
    gap: bool = false,
    fn raw(w: *Words, s: []const u8) void {
        const k = @min(s.len, w.all.len - w.n);
        @memcpy(w.all[w.n..][0..k], s[0..k]);
        w.n += k;
        w.gap = false;
    }
    fn line(w: *Words) void {
        if (w.n > 0 and w.all[w.n - 1] != '\n') w.raw("\n");
    }
    /// Spaces in a row count as one.
    fn put(w: *Words, c: js.value.Chars) void {
        var b: [3 * 256]u8 = undefined;
        var i: usize = 0;
        while (i < c.len()) {
            const e = @min(i + 256, c.len());
            for (js.strings.toUtf8(c.sub(i, e), &b)) |x| {
                if (x == ' ' or x == '\n' or x == '\t' or x == '\r') {
                    w.gap = true;
                    continue;
                }
                if (w.gap and w.n > 0 and w.all[w.n - 1] != '\n') w.raw(" ");
                w.gap = false;
                if (w.n == w.all.len) return;
                w.all[w.n] = x;
                w.n += 1;
            }
            i = e;
        }
    }
};

fn attr(p: *Page, n: *const Node, name: []const u8) Oom![]const u8 {
    const s = n.attr(name) orelse return "";
    const c = s.chars().sub(0, @min(s.len, 1000));
    return css.trim(js.strings.toUtf8(c, try p.work.alloc(u8, c.len() * 3)));
}
fn has(n: *const Node, name: []const u8, one: []const []const u8) bool {
    var b: [120]u8 = undefined;
    const s = n.attr(name) orelse return false;
    if (s.len > 40) return false;
    const t = css.trim(js.strings.toUtf8(s.chars(), &b));
    for (one) |x| if (same(t, x)) return true;
    return false;
}

/// Whether a person could not read it though it has a place: written tiny,
/// see-through, or beyond the edge that cannot be scrolled to.
fn hidden(n0: *Node) bool {
    var n: ?*Node = n0;
    var first = true;
    while (n) |x| : (n = x.over()) {
        const s = cascade.Cascade.of(x) orelse continue;
        if (s.opacity < 0.05) return true;
        if (first) {
            first = false;
            if (!s.visible or s.size < 3) return true;
            const see_through = s.color[3] < 0.05 and for (s.bg) |g| {
                if (g.clip == .text) break false;
            } else true;
            if (see_through) return true;
        }
        if (boxes.of(x)) |b| if (b.kind != .inline_ and b.kind != .text) {
            if ((b.ax + b.w <= 0 and !b.style.moves()) or (b.ay + b.h <= 0 and s.position != .static)) return true;
            if (b.style.clips() and (b.w < 2 or b.h < 2)) return true;
        };
    }
    return first;
}

fn roleOf(n: *const Node) ?Role {
    if (n.kind != .element) return null;
    if (n.ns == .html) switch (n.tag) {
        .a, .area => if (n.has("href")) return .link,
        .button => return .button,
        .select => return .select,
        .textarea => return .area,
        .summary => return .summary,
        .option => return null,
        .input => return switch (forms.typeOf(n)) {
            .hidden => null,
            .checkbox => .checkbox,
            .radio => .radio,
            .button, .submit, .reset, .image => .button,
            .range => .slider,
            .file => .file,
            .color, .date, .time, .@"datetime-local", .month, .week => .picker,
            else => .field,
        },
        else => {},
    };
    if (n.attr("contenteditable") != null and !n.attrIs("contenteditable", "false")) return .editable;
    if (n.has("role")) inline for (.{ .{ Role.button, .{"button"} }, .{ Role.link, .{"link"} }, .{ Role.checkbox, .{ "checkbox", "menuitemcheckbox" } }, .{ Role.radio, .{ "radio", "menuitemradio" } }, .{ Role.toggle, .{"switch"} }, .{ Role.tab, .{"tab"} }, .{ Role.item, .{ "menuitem", "option", "treeitem" } }, .{ Role.slider, .{"slider"} }, .{ Role.field, .{ "textbox", "searchbox", "combobox" } } }) |r| {
        if (has(n, "role", &r[1])) return r[0];
    };
    if (n.has("onclick")) return .other;
    // A hand over it, but not over what is around it
    const s = cascade.Cascade.of(n) orelse return null;
    if (s.cursor != .pointer or n.isEl(.label)) return null;
    var q = n.parent;
    while (q) |x| : (q = x.parent) {
        const u = cascade.Cascade.of(x) orelse break;
        if (u.cursor != .pointer) break;
        if (roleOf(x) != null) return null;
    }
    return .other;
}

/// Letters that are written inside n.
fn written(p: *Page, n: *Node, seen_only: bool) Oom![]const u8 {
    var w = Words{ .a = &p.work, .all = try p.work.alloc(u8, 400) };
    var x: ?*Node = n.firstSeen();
    while (x) |y| {
        if (y.kind == .text) {
            if (!seen_only or (boxes.of(y) != null and !hidden(y))) w.put(y.data.?.chars());
        } else if (y.kind == .element) {
            if (y.isEl(.style) or y.isEl(.script) or (css.isField(y) and !y.isEl(.button))) {
                x = y.pastSeen(n);
                continue;
            }
            const b = boxes.of(y);
            if (b != null and b.?.kind != .inline_) w.gap = true;
            if (!seen_only) {
                const l = try attr(p, y, if (y.isEl(.img)) "alt" else "aria-label");
                if (l.len > 0) {
                    if (w.n > 0) w.raw(" ");
                    w.raw(l);
                }
            }
        }
        x = y.afterSeen(n);
    }
    return css.trim(w.all[0..w.n]);
}
fn byId(p: *Page, id: []const u8) ?*Node {
    var x: ?*Node = p.doc.node;
    while (x) |y| : (x = y.every(p.doc.node)) if (y.id) |i| if (i.chars().is(id)) return y;
    return null;
}
fn labelOf(p: *Page, n: *Node) ?*Node {
    if (n.up(.label)) |l| return l;
    const id = n.id orelse return null;
    var x: ?*Node = p.doc.node;
    while (x) |y| : (x = y.every(p.doc.node)) if (y.isEl(.label)) if (y.attr("for")) |f| if (f.chars().eql(id.chars())) return y;
    return null;
}
fn nameOf(p: *Page, n: *Node) Oom![]const u8 {
    const by = try attr(p, n, "aria-labelledby");
    if (by.len > 0) {
        var w = Words{ .a = &p.work, .all = try p.work.alloc(u8, 400) };
        var it = std.mem.tokenizeAny(u8, by, " \t\n");
        while (it.next()) |id| if (byId(p, id)) |x| {
            if (w.n > 0) w.raw(" ");
            w.raw(try written(p, x, false));
        };
        if (w.n > 0) return w.all[0..w.n];
    }
    const own = try attr(p, n, "aria-label");
    if (own.len > 0) return own;
    if (css.isField(n) and !n.isEl(.button)) {
        if (forms.isButton(n)) {
            const s = try attr(p, n, "value");
            return if (s.len > 0) s else if (forms.typeOf(n) == .reset) "Reset" else "Submit";
        }
        if (labelOf(p, n)) |l| {
            const s = try written(p, l, false);
            if (s.len > 0) return s;
        }
        for ([_][]const u8{ "alt", "title", "placeholder", "name" }) |a| {
            const s = try attr(p, n, a);
            if (s.len > 0) return s;
        }
        return "";
    }
    const s = try written(p, n, false);
    return if (s.len > 0) s else try attr(p, n, "title");
}

fn secret(n: *const Node) bool {
    if (!n.isEl(.input)) return false;
    return forms.typeOf(n) == .password or has(n, "autocomplete", &.{ "current-password", "new-password" });
}
/// Fields for codes that are good once.
fn once(p: *Page, n: *Node) Oom!bool {
    if (!n.isEl(.input) or (roleOf(n) orelse return false) != .field) return false;
    if (has(n, "autocomplete", &.{"one-time-code"})) return true;
    return saysOf(p, n, &.{ "otp", "totp", "2fa", "mfa", "onetimecode", "onetimepass", "verificationcode", "verifycode", "authcode", "authenticationcode", "authenticatorcode", "smscode", "twofactor", "passcode", "6digitcode", "confirmationcode" });
}
/// Fields for paying, by what they say of themselves in any of the usual ways.
fn money(p: *Page, n: *Node) Oom!bool {
    if (!(n.isEl(.input) or n.isEl(.select) or n.isEl(.textarea))) return false;
    const auto = try attr(p, n, "autocomplete");
    if (std.ascii.findIgnoreCase(auto, "cc-") != null) return true;
    return saysOf(p, n, &.{ "cardnum", "cardno", "creditcard", "debitcard", "ccnum", "cvc", "cvv", "csc", "securitycode", "iban", "accountnumber", "routingnumber", "sortcode", "cardexp", "expirydate", "ccexp", "nameoncard", "cardholder", "swiftcode" });
}
/// Whether one of the texts that name a field has one of these in it; of
/// short ones only at the ends of a short text.
fn saysOf(p: *Page, n: *Node, one: []const []const u8) Oom!bool {
    for ([_][]const u8{ "name", "id", "placeholder", "aria-label", "label" }) |a| {
        const s = if (std.mem.eql(u8, a, "label")) (if (labelOf(p, n)) |l| try written(p, l, false) else "") else try attr(p, n, a);
        // Letters and digits alone, so that card_number, cardNumber and "Card number" are one.
        var b: [80]u8 = undefined;
        var k: usize = 0;
        for (s) |c| if (std.ascii.isAlphanumeric(c) and k < b.len) {
            b[k] = std.ascii.toLower(c);
            k += 1;
        };
        const t = b[0..k];
        for (one) |q| {
            if ((q.len <= 4 and k <= 8 and (std.mem.startsWith(u8, t, q) or std.mem.endsWith(u8, t, q))) or (q.len > 4 and std.mem.indexOf(u8, t, q) != null)) return true;
        }
    }
    return false;
}
/// Enter in a field sends its form.
fn sendsMoney(p: *Page, n: *Node, words: []const u8) Oom!bool {
    if (!n.isEl(.input) or (std.mem.indexOf(u8, words, "Enter") == null and std.mem.indexOfAny(u8, words, "\r\n") == null)) return false;
    const f = forms.formOf(n) orelse return false;
    var x: ?*Node = f;
    while (x) |y| : (x = y.after(f)) if (try money(p, y)) return true;
    return false;
}
fn inMoney(p: *Page, n: *Node) Oom!bool {
    if (try money(p, n)) return true;
    if (!forms.submits(n)) return false;
    const f = forms.formOf(n) orelse return false;
    var x: ?*Node = f;
    while (x) |y| : (x = y.after(f)) if (y != n and try money(p, y)) return true;
    return false;
}

fn thingOf(p: *Page, n: *Node, role: Role) Oom!Thing {
    if (n.number == 0) {
        p.last_number += 1;
        n.number = p.last_number;
    }
    const r = p.rectOf(n) orelse boxes.Rect{};
    var t = Thing{ .n = n.number, .role = role, .is = .{}, .x = r.x, .y = r.y, .w = r.w, .h = r.h, .name = try nameOf(p, n), .value = "", .words = "", .kind = "", .choices = "", .to = "" };
    t.is.disabled = css.isDisabled(n) or has(n, "aria-disabled", &.{"true"});
    t.is.focused = p.cas.state.focus == n;
    t.is.required = n.has("required");
    t.is.readonly = n.has("readonly");
    t.is.code = try once(p, n);
    t.is.secret = t.is.code or secret(n);
    t.is.money = try inMoney(p, n);
    t.is.checked = switch (role) {
        .checkbox, .radio => if (n.isEl(.input)) n.is.checked else has(n, "aria-checked", &.{"true"}),
        .toggle => has(n, "aria-checked", &.{"true"}) or n.is.checked,
        .tab, .item => has(n, "aria-selected", &.{"true"}),
        else => has(n, "aria-pressed", &.{"true"}),
    };
    if (n.isEl(.input)) t.kind = @tagName(forms.typeOf(n));
    if (role == .button and forms.submits(n)) if (forms.formOf(n)) |f| {
        t.is.sends = true;
        const own = try attr(p, n, "formaction");
        t.to = try whole(p, if (own.len > 0) own else try attr(p, f, "action"));
    };
    if (role == .link) t.to = try whole(p, try attr(p, n, "href"));
    if (!(css.isField(n) and !n.isEl(.button))) {
        const s = try written(p, n, true);
        if (!std.mem.eql(u8, s, t.name)) t.words = s;
        t.is.misnamed = s.len > 0 and std.ascii.findIgnoreCase(t.name, s) == null;
    }
    if (role == .select and n.isEl(.select)) {
        var w = Words{ .a = &p.work, .all = try p.work.alloc(u8, 8000) };
        var it = forms.options(n);
        while (it.next()) |o| {
            w.line();
            w.raw(try optionName(p, o));
        }
        t.choices = w.all[0..w.n];
        if (forms.chosen(n)) |o| t.value = try optionName(p, o);
    } else if (css.isField(n) and !t.is.secret and role != .button and role != .checkbox and role != .radio and role != .file) {
        if (forms.held(n)) |c| {
            const k = c.sub(0, @min(c.len(), 4000));
            t.value = js.strings.toUtf8(k, try p.work.alloc(u8, k.len() * 3));
        }
        if (t.is.money and t.value.len > 0) t.value = "(filled)";
    } else if (role == .editable) t.value = try written(p, n, true);
    if (t.is.secret and n.data != null and n.data.?.len > 0) t.value = "(filled)";
    if (r.w <= 0 or r.h <= 0 or (hidden(n) and !(n.isEl(.input) and role != .field))) return t;
    switch (reach(p, n)) {
        .point => t.is.seen = true,
        .away => t.is.away = true,
        .under => t.is.covered = true,
    }
    return t;
}
fn optionName(p: *Page, o: *Node) Oom![]const u8 {
    const l = try attr(p, o, "label");
    return if (l.len > 0) l else written(p, o, false);
}
fn whole(p: *Page, u: []const u8) Oom![]const u8 {
    if (u.len == 0) return p.url;
    if (u.len > 5 and same(u[0..5], "data:")) return "data:";
    return url.join(try p.work.alloc(u8, (u.len + p.base.len) * 3 + 100), u, p.base) orelse u;
}
/// What must be the same when something is done as when it was listed.
fn sealOf(t: Thing) u32 {
    var h = std.hash.Fnv1a_32.init();
    h.update(&.{ @intFromEnum(t.role), @intFromBool(t.is.secret), @intFromBool(t.is.money) });
    for ([_][]const u8{ t.name, t.words, t.to }) |s| {
        h.update(s);
        h.update("\x00");
    }
    return h.final();
}

const Reach = union(enum) { point: [2]f32, away, under: ?*Node };
/// Where a click hits n.
fn reach(p: *Page, n: *Node) Reach {
    const r = p.rectOf(n) orelse return .away;
    const x0 = @max(r.x, 0);
    const y0 = @max(r.y, 0);
    const x1 = @min(r.x + r.w, p.opt.w);
    const y1 = @min(r.y + r.h, p.opt.h);
    if (x1 - x0 < 1 or y1 - y0 < 1) return .away;
    var by: ?*Node = null;
    for ([_][2]f32{ .{ 0.5, 0.5 }, .{ 0.2, 0.5 }, .{ 0.8, 0.5 }, .{ 0.5, 0.2 }, .{ 0.5, 0.8 }, .{ 0.1, 0.15 }, .{ 0.9, 0.85 } }) |k| {
        const at = [2]f32{ x0 + (x1 - x0) * k[0], y0 + (y1 - y0) * k[1] };
        const h = p.at(at[0], at[1]) orelse continue;
        if (n.containsSeen(h)) return .{ .point = at };
        if (by == null) by = h;
    }
    // Cut off by something that scrolls?
    if (by) |h| if (h.containsSeen(n)) return .away;
    return .{ .under = by };
}
fn find(p: *Page, number: u32) ?*Node {
    if (number == 0) return null;
    var x: ?*Node = p.doc.node;
    while (x) |y| : (x = y.every(p.doc.node)) if (y.number == number) return y;
    return null;
}

/// Does it as a person would, with the mouse and the keys. `agreed`: the
/// person said yes to a password or a payment.
pub fn act(p: *Page, number: u32, how: How, words: []const u8, agreed: bool) Oom!Did {
    p.vm.enter();
    p.now = p.out.mono(p.out.ctx);
    p.flush() catch |e| p.fail(e);
    p.work.reset();
    if (how == .key and number == 0) {
        // (the focus may be in a page inside of this one)
        var q = p;
        while (q.within()) |x| {
            q = &x.page;
            q.vm.enter();
            q.now = p.now;
            q.flush() catch |e| q.fail(e);
            q.work.reset();
        }
        if (q.cas.state.focus) |f| if (!agreed) {
            if (secret(f) or try once(q, f)) return .{ .why = .secret };
            if (try money(q, f) or try sendsMoney(q, f, words)) return .{ .why = .money };
        };
        press(p, words);
        return .{ .why = .done };
    }
    const n = find(p, number) orelse return .{ .why = .gone };
    const role = roleOf(n) orelse return .{ .why = .changed };
    var t = try thingOf(p, n, role);
    if (sealOf(t) != n.seal) return .{ .why = .changed };
    if (how != .show and how != .hover) {
        if (t.is.disabled) return .{ .why = .disabled };
        if (!agreed and t.is.secret) return .{ .why = .secret };
        if (!agreed and (t.is.money or ((how == .key or how == .type or how == .set) and try sendsMoney(p, n, words)))) return .{ .why = .money };
    }
    if (t.w <= 0 or t.h <= 0) return .{ .why = .hidden };
    var spot = reach(p, n);
    if (spot != .point or how == .show) {
        p.into(n, .{ 1, 1 }, false);
        p.flush() catch |e| p.fail(e);
        spot = reach(p, n);
    }
    if (how == .show) return .{ .why = .done };
    if (how == .choose) {
        if (!n.isEl(.select)) return .{ .why = .wrong };
        var it = forms.options(n);
        var i: u32 = 0;
        while (it.next()) |o| : (i += 1) if (same(try optionName(p, o), css.trim(words)) or (std.mem.eql(u8, try attr(p, o, "value"), words) and words.len > 0)) {
            if (css.isDisabled(o)) return .{ .why = .disabled };
            p.focus(n, false, false);
            p.choose(n, i);
            return .{ .why = .done };
        };
        return .{ .why = .wrong };
    }
    if ((how == .set and role == .slider) or (how == .set and role == .picker)) {
        if (!n.isEl(.input)) return .{ .why = .wrong };
        p.focus(n, false, false);
        if (role == .slider) {
            const x = std.fmt.parseFloat(f64, css.trim(words)) catch return .{ .why = .wrong };
            p.setRange(n, forms.snap(forms.limits(n), x));
            _ = p.call(.changed, &.{n.value()});
        } else {
            n.data = p.vm.toFlat(p.vm.str(words) catch return error.OutOfMemory) catch return error.OutOfMemory;
            n.is.dirty_value = true;
            p.doc.soil(.style);
            _ = p.call(.both, &.{n.value()});
        }
        return .{ .why = .done };
    }
    const at = switch (spot) {
        .point => |q| q,
        .away => return .{ .why = .hidden },
        .under => |h| {
            if (how == .key or how == .focus) {
                p.focus(n, false, false);
                if (how == .key) press(p, words);
                return .{ .why = .done };
            }
            return .{ .why = .covered, .by = if (h) |x| x.number else 0 };
        },
    };
    if (how == .check) {
        const on = same(css.trim(words), "on");
        if ((role != .checkbox and role != .radio and role != .toggle) or (!on and !same(css.trim(words), "off"))) return .{ .why = .wrong };
        if (t.is.checked == on) return .{ .why = .done };
    }
    if (how == .type or how == .set) if (role != .field and role != .area and role != .editable) return .{ .why = .wrong };
    p.mouseMove(at[0], at[1], .{});
    // What the page does about the mouse may have put something else there.
    const h = p.at(at[0], at[1]);
    if (h == null or !n.containsSeen(h)) return .{ .why = .covered, .by = if (h) |x| x.number else 0 };
    switch (how) {
        .hover => {},
        .focus => p.focus(n, false, true),
        .right => {
            p.mouseDown(at[0], at[1], 2, 1, .{});
            p.mouseUp(at[0], at[1], 2, 1, .{});
        },
        else => {
            p.mouseDown(at[0], at[1], 0, 1, .{});
            p.mouseUp(at[0], at[1], 0, 1, .{});
            if (how == .double) {
                p.mouseDown(at[0], at[1], 0, 2, .{});
                p.mouseUp(at[0], at[1], 0, 2, .{});
            }
        },
    }
    switch (how) {
        .type, .set => {
            const f = p.cas.state.focus;
            if (f == null or (!f.?.contains(n) and !n.contains(f))) return .{ .why = .changed };
            if (how == .set) {
                press(p, "ctrl+a");
                if (words.len == 0) press(p, "Delete");
            } else press(p, "End");
            if (words.len > 0) p.typeText(words);
        },
        .key => press(p, words),
        else => {},
    }
    if (how == .check) {
        t = try thingOf(p, n, role);
        if (!t.is.checked == same(css.trim(words), "on")) return .{ .why = .wrong };
    }
    return .{ .why = .done };
}
/// One key by its name, with "ctrl+", "shift+" or "alt+" before it.
fn press(p: *Page, words: []const u8) void {
    var m = page.Mods{};
    var k = words;
    while (true) {
        if (std.mem.startsWith(u8, k, "ctrl+")) {
            m.ctrl = true;
            k = k[5..];
        } else if (std.mem.startsWith(u8, k, "shift+")) {
            m.shift = true;
            k = k[6..];
        } else if (std.mem.startsWith(u8, k, "alt+")) {
            m.alt = true;
            k = k[4..];
        } else break;
    }
    if (same(k, "space")) k = " ";
    const typed = if (m.ctrl or m.alt) "" else if (std.mem.eql(u8, k, "Enter")) "\r" else if ((std.unicode.utf8CountCodepoints(k) catch 2) == 1) k else "";
    var code: [8]u8 = undefined;
    const c = if (std.mem.eql(u8, k, " ")) "Space" else if (k.len == 1 and std.ascii.isAlphabetic(k[0])) std.fmt.bufPrint(&code, "Key{c}", .{std.ascii.toUpper(k[0])}) catch unreachable else if (k.len == 1 and std.ascii.isDigit(k[0])) std.fmt.bufPrint(&code, "Digit{c}", .{k[0]}) catch unreachable else k;
    p.key(false, k, c, m, false, typed);
    p.key(true, k, c, m, false, "");
}
