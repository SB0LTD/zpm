//! Text being edited: a buffer with a fixed capacity (EditBuf), its editing
//! operations with undo and redo, and the fields that show it.
//!
//!     name: ui.EditBuf(256) = .{},                     // in your state
//!     const r = u.textField(rect, "name", s.name.ref(), .{ .placeholder = "Name" });
//!     if (r.submitted) save(s.name.text());

const std = @import("std");
const canvas = @import("../canvas.sig");
const text = @import("../text.sig");
const input = @import("../input.sig");
const icons = @import("icons.sig");
const ui_mod = @import("ui.sig");
const layout = @import("layout.sig");
const basic = @import("basic.sig");
const scrolls = @import("scroll.sig");
const themes = @import("theme.sig");

const uni = text.unicode;
const Ui = ui_mod.Ui;
const Rect = canvas.Rect;
const alpha = canvas.withAlpha;

/// Room for text an input method is still composing, beside the capacity.
pub const PREEDIT = 512;

/// Shows parts of the text in other faces and colours while it is edited.
/// The bytes of the text, and every edit of it, stay as they are.
pub const Marker = struct {
    ctx: *anyopaque,
    /// Room for the text and an input method's (`PREEDIT`); kept between frames.
    marks: []text.Mark,
    /// Marks the text; the first byte whose mark changed.
    mark: *const fn (ctx: *anyopaque, str: []const u8, out: []text.Mark) usize,
    inks: [16]canvas.Color,
};

/// UTF-8 text of at most `cap` bytes, with its caret, its undo history and
/// its wrapped lines. Caller-owned; about 7 bytes of memory per byte.
pub fn EditBuf(comptime cap: usize) type {
    return struct {
        bytes: [cap + PREEDIT]u8 = undefined,
        st: State = .{},
        lines: [cap + PREEDIT + 2]u32 = undefined,
        undo: [2 * cap + 256]u8 = undefined,

        pub const capacity = cap;
        const Self = @This();

        pub fn text(b: *const Self) []const u8 {
            return b.bytes[0..b.st.len];
        }

        /// Replace everything and forget the history. False, and nothing
        /// changed: it does not fit.
        pub fn set(b: *Self, s: []const u8) bool {
            if (s.len > cap) return false;
            std.mem.copyForwards(u8, b.bytes[0..s.len], s);
            b.st = .{ .len = s.len, .caret = s.len, .anchor = s.len, .version = b.st.version +% 1 };
            return true;
        }

        pub fn clear(b: *Self) void {
            _ = b.set("");
        }

        /// What the fields take.
        pub fn ref(b: *Self) Ref {
            return .{ .bytes = &b.bytes, .cap = cap, .lines = &b.lines, .undo = &b.undo, .st = &b.st };
        }
    };
}

pub const State = struct {
    len: usize = 0,
    caret: usize = 0,
    /// The other end of the selection; equal to `caret`: none.
    anchor: usize = 0,
    /// Moves with every change of the text.
    version: u32 = 0,
    /// An insertion of this many bytes was refused: it did not fit.
    refused: usize = 0,

    undo_len: usize = 0,
    undo_at: usize = 0,
    last_edit: u64 = 0,
    last_kind: Kind = .none,

    /// Where Up and Down aim.
    goal: f32 = -1,
    moved: u64 = 0,
    show_caret: bool = true,
    drag: enum { off, char, word, line } = .off,
    drag_a: usize = 0,
    drag_b: usize = 0,
    scroll_x: f32 = 0,
    scroll: scrolls.ScrollState = .{},
    reveal: bool = false,

    n_lines: usize = 0,
    lines_version: u32 = 0,
    lines_key: u64 = 0,
    /// Lines before this byte are still right.
    dirty: usize = 0,
    widest: f32 = 0,

    const Kind = enum { none, type, back, other };
};

/// Move `n` bytes inside a buffer.
fn slide(b: []u8, to: usize, from: usize, n: usize) void {
    if (to < from) std.mem.copyForwards(u8, b[to..][0..n], b[from..][0..n]) else if (to > from) std.mem.copyBackwards(u8, b[to..][0..n], b[from..][0..n]);
}

const HEAD = 6 * 4;
const TAIL = 4;

/// An EditBuf of any capacity, with the editing operations.
pub const Ref = struct {
    bytes: []u8,
    cap: usize,
    lines: []u32,
    undo: []u8,
    st: *State,
    marker: ?Marker = null,

    pub fn str(e: Ref) []const u8 {
        return e.bytes[0..e.st.len];
    }

    pub fn range(e: Ref) [2]usize {
        return .{ @min(e.st.caret, e.st.anchor), @max(e.st.caret, e.st.anchor) };
    }

    pub fn selected(e: Ref) []const u8 {
        const r = e.range();
        return e.bytes[r[0]..r[1]];
    }

    /// Replace [a, b) with `s`; the caret goes behind it. False: it does not
    /// fit, and nothing changed.
    pub fn replace(e: Ref, a: usize, b: usize, s: []const u8, now: u64, single: bool) bool {
        return e.change(a, b, s, now, single, .other);
    }

    fn change(e: Ref, a: usize, b: usize, s: []const u8, now: u64, single: bool, kind: State.Kind) bool {
        const st = e.st;
        if (s.len > e.cap or st.len - (b - a) > e.cap - s.len) {
            st.refused = s.len;
            return false;
        }
        st.refused = 0;
        if (a == b and s.len == 0) return true;
        // Typing on, or erasing on, is undone in one go.
        const soon = now -| st.last_edit < 1200 and st.undo_at == st.undo_len and st.undo_len > 0;
        const on = soon and kind == st.last_kind and ((kind == .type and a == b and e.growTyped(a, s)) or (kind == .back and s.len == 0 and e.growErased(a, b)));
        if (!on) e.remember(a, b, s.len);
        slide(e.bytes, a + s.len, b, st.len - b);
        @memcpy(e.bytes[a..][0..s.len], s);
        if (single) for (e.bytes[a..][0..s.len]) |*c| {
            if (c.* == '\n' or c.* == '\r') c.* = ' ';
        };
        st.len = st.len - (b - a) + s.len;
        st.caret = a + s.len;
        st.anchor = st.caret;
        // The history holds the text as it went in.
        const total = std.mem.readInt(u32, e.undo[st.undo_len - 4 ..][0..4], .little);
        const start = st.undo_len - total;
        const h = e.head(start);
        const ins = e.undo[start + HEAD + h.del ..][0..h.ins];
        @memcpy(ins[ins.len - s.len ..], e.bytes[a..][0..s.len]);
        st.last_kind = kind;
        st.last_edit = now;
        e.touched(a);
        return true;
    }

    fn touched(e: Ref, a: usize) void {
        e.st.version +%= 1;
        e.st.dirty = @min(e.st.dirty, a);
        e.st.goal = -1;
        e.st.reveal = true;
    }

    // The history: records of [head: at, deleted, inserted, caret, anchor,
    // spare][deleted bytes][inserted bytes][size], oldest first. Records
    // from undo_at on are the redo side.
    const Head = struct { at: usize, del: usize, ins: usize, caret: usize, anchor: usize };

    fn head(e: Ref, start: usize) Head {
        var v: [5]u32 = undefined;
        for (&v, 0..) |*x, i| x.* = std.mem.readInt(u32, e.undo[start + 4 * i ..][0..4], .little);
        return .{ .at = v[0], .del = v[1], .ins = v[2], .caret = v[3], .anchor = v[4] };
    }

    fn putHead(e: Ref, start: usize, h: Head) void {
        for ([_]usize{ h.at, h.del, h.ins, h.caret, h.anchor, 0 }, 0..) |x, i| std.mem.writeInt(u32, e.undo[start + 4 * i ..][0..4], @intCast(x), .little);
        const total = HEAD + h.del + h.ins + TAIL;
        std.mem.writeInt(u32, e.undo[start + total - 4 ..][0..4], @intCast(total), .little);
        e.st.undo_len = start + total;
        e.st.undo_at = e.st.undo_len;
    }

    fn makeRoom(e: Ref, need: usize) void {
        const st = e.st;
        // (one record always fits: at most cap deleted and cap inserted)
        var cut: usize = 0;
        while (st.undo_len - cut + need > e.undo.len and cut < st.undo_len) {
            const h = e.head(cut);
            cut += HEAD + h.del + h.ins + TAIL;
        }
        if (cut == 0) return;
        std.mem.copyForwards(u8, e.undo[0 .. st.undo_len - cut], e.undo[cut..st.undo_len]);
        st.undo_len -= cut;
        st.undo_at = st.undo_len;
    }

    fn remember(e: Ref, a: usize, b: usize, ins: usize) void {
        const st = e.st;
        st.undo_len = st.undo_at;
        e.makeRoom(HEAD + (b - a) + ins + TAIL);
        const start = st.undo_len;
        @memcpy(e.undo[start + HEAD ..][0 .. b - a], e.bytes[a..b]);
        e.putHead(start, .{ .at = a, .del = b - a, .ins = ins, .caret = st.caret, .anchor = st.anchor });
    }

    fn last(e: Ref) usize {
        return e.st.undo_len - std.mem.readInt(u32, e.undo[e.st.undo_len - 4 ..][0..4], .little);
    }

    fn growTyped(e: Ref, a: usize, s: []const u8) bool {
        const start = e.last();
        var h = e.head(start);
        if (h.at + h.ins != a or e.st.undo_len + s.len > e.undo.len) return false;
        // A new word starts a new step.
        if (h.ins > 0 and e.bytes[a - 1] == ' ' and s.len > 0 and s[0] != ' ') return false;
        h.ins += s.len;
        e.putHead(start, h);
        return true;
    }

    fn growErased(e: Ref, a: usize, b: usize) bool {
        const start = e.last();
        var h = e.head(start);
        if (h.ins != 0 or b != h.at or e.st.undo_len + (b - a) > e.undo.len) return false;
        const old = e.undo[start + HEAD ..];
        std.mem.copyBackwards(u8, old[b - a ..][0..h.del], old[0..h.del]);
        @memcpy(old[0 .. b - a], e.bytes[a..b]);
        h.at = a;
        h.del += b - a;
        e.putHead(start, h);
        return true;
    }

    fn swap(e: Ref, at: usize, len: usize, with: []const u8) void {
        const st = e.st;
        slide(e.bytes, at + with.len, at + len, st.len - at - len);
        @memcpy(e.bytes[at..][0..with.len], with);
        st.len = st.len - len + with.len;
        st.last_kind = .none;
        st.refused = 0;
        e.touched(at);
    }

    pub fn undoLast(e: Ref) bool {
        const st = e.st;
        if (st.undo_at == 0) return false;
        const start = st.undo_at - std.mem.readInt(u32, e.undo[st.undo_at - 4 ..][0..4], .little);
        const h = e.head(start);
        e.swap(h.at, h.ins, e.undo[start + HEAD ..][0..h.del]);
        st.caret = h.caret;
        st.anchor = h.anchor;
        st.undo_at = start;
        return true;
    }

    pub fn redoNext(e: Ref) bool {
        const st = e.st;
        if (st.undo_at == st.undo_len) return false;
        const start = st.undo_at;
        const h = e.head(start);
        e.swap(h.at, h.del, e.undo[start + HEAD + h.del ..][0..h.ins]);
        st.caret = h.at + h.ins;
        st.anchor = st.caret;
        st.undo_at = start + HEAD + h.del + h.ins + TAIL;
        return true;
    }

    // ── Lines ───────────────────────────────────────────────────────────────

    /// The bytes of line `i`, without its newline.
    fn line(e: Ref, i: usize) [2]usize {
        const from: usize = e.lines[i];
        if (i + 1 >= e.st.n_lines) return .{ from, e.st.len };
        var to: usize = e.lines[i + 1];
        if (to > from and e.bytes[to - 1] == '\n') to -= 1;
        return .{ from, to };
    }

    fn lineOf(e: Ref, at: usize) usize {
        var lo: usize = 0;
        var hi = e.st.n_lines;
        while (hi - lo > 1) {
            const mid = lo + (hi - lo) / 2;
            if (e.lines[mid] <= at) lo = mid else hi = mid;
        }
        return lo;
    }

    /// Wrap what changed since the last time.
    fn wrap(e: Ref, sys: *text.System, style: text.Style, width: f32) text.Error!void {
        const st = e.st;
        const face: f32 = @as(f32, if (style.mono) 1 else 0) + @as(f32, if (e.marker != null) 2 else 0);
        const key = std.hash.Wyhash.hash(0, std.mem.asBytes(&[4]f32{ width, style.size, face, @floatFromInt(sys.fonts) }));
        if (e.marker) |m| sys.marks = .{ .of = e.bytes.ptr, .marks = m.marks[0..@min(st.len, m.marks.len)], .inks = m.inks };
        if (st.n_lines > 0 and st.lines_version == st.version and st.lines_key == key) return;
        // (a closing mark changes what stands before it)
        if (e.marker) |m| st.dirty = @min(st.dirty, m.mark(m.ctx, e.str()[0..@min(st.len, m.marks.len)], m.marks));
        var n: usize = 0;
        var from: usize = 0;
        if (st.n_lines > 0 and st.lines_key == key) {
            // From the paragraph that changed.
            from = if (std.mem.lastIndexOfScalar(u8, e.bytes[0..@min(st.dirty, st.len)], '\n')) |p| p + 1 else 0;
            n = if (from == 0) 0 else e.lineOf(from);
            if (n > 0 and e.lines[n] != from) {
                n = 0;
                from = 0;
            }
        }
        if (n == 0) st.widest = 0;
        // (the wrapper gets the whole text: a paragraph's direction)
        var it = sys.wrapper(e.str(), style, width);
        it.pos = from;
        while (try it.next()) |l| {
            e.lines[n] = @intCast(l.start);
            n += 1;
            st.widest = @max(st.widest, l.width);
        }
        st.n_lines = n;
        st.lines_version = st.version;
        st.lines_key = key;
        st.dirty = std.math.maxInt(usize);
    }
};

// ── The fields ──────────────────────────────────────────────────────────────

pub const EditOptions = struct {
    placeholder: []const u8 = "",
    /// For screen readers when there is no visible label.
    name: []const u8 = "",
    icon: ?icons.Icon = null,
    disabled: ?[]const u8 = null,
    /// Can be selected and copied, not changed.
    read_only: bool = false,
    /// Dots instead of characters, with a button to show them. Not copied.
    password: bool = false,
    /// At most this many characters (0: as many as the buffer holds). More
    /// can be typed; the field then shows by how many it is too long, and
    /// the result's `valid` is false.
    max: usize = 0,
    /// What is wrong with the content ("" : nothing), as the application
    /// sees it.
    wrong: []const u8 = "",
    /// Enter: `submitted` (text areas: with Ctrl unless `enter_submits`,
    /// where Shift+Enter makes a line).
    enter_submits: bool = true,
    /// The code face, and Tab types spaces (text areas).
    code: bool = false,
    /// Long lines wrap (text areas).
    wrap: bool = true,
    /// Select everything when it gets the focus.
    select_all: bool = false,
    /// Without its own box, for fields inside something drawn already.
    bare: bool = false,
    /// A button that empties it.
    clear: bool = false,
    tip: []const u8 = "",
    /// The heights textAreaHeight chooses between, in lines.
    min_lines: usize = 1,
    max_lines: usize = 8,
    role: ?ui_mod.Role = null,
    expanded: ?bool = null,
    marker: ?Marker = null,
};

pub const EditResult = struct {
    id: ui_mod.Id,
    /// The user changed the text this frame.
    changed: bool = false,
    submitted: bool = false,
    focused: bool = false,
    /// The focus came or went this frame.
    entered: bool = false,
    left: bool = false,
    /// Within `max`.
    valid: bool = true,
};

/// One line of text.
pub fn textField(ui: *Ui, rect: Rect, key: []const u8, e: Ref, o: EditOptions) EditResult {
    return edit(ui, rect, key, e, o, false);
}

/// One line with a magnifier and a button to empty it; Escape empties it too.
pub fn searchField(ui: *Ui, rect: Rect, key: []const u8, e: Ref, o_: EditOptions) EditResult {
    var o = o_;
    o.role = .search;
    o.icon = o.icon orelse .search;
    o.clear = true;
    if (o.placeholder.len == 0) o.placeholder = "Search";
    return edit(ui, rect, key, e, o, false);
}

/// Many lines, wrapped, scrolling when higher than `rect`.
pub fn textArea(ui: *Ui, rect: Rect, key: []const u8, e: Ref, o: EditOptions) EditResult {
    return edit(ui, rect, key, e, o, true);
}

/// The height a text area this wide wants for its text, between
/// `min_lines` and `max_lines`: ask before placing it, each frame.
pub fn textAreaHeight(ui: *Ui, width: f32, e_: Ref, o: EditOptions) f32 {
    var e = e_;
    e.marker = o.marker;
    defer ui.sys.marks = null;
    const g = Geometry.of(ui, Rect.init(0, 0, width, 1e6), o, true);
    e.wrap(ui.sys, g.style, g.wrap_w) catch |err| ui.fail(err);
    const n = std.math.clamp(e.st.n_lines, @max(1, o.min_lines), @max(1, o.max_lines));
    return @as(f32, @floatFromInt(n)) * g.lead + 2 * g.pad_y + g.foot;
}

const Geometry = struct {
    style: text.Style,
    lead: f32,
    pad_x: f32,
    pad_y: f32,
    foot: f32,
    wrap_w: f32,

    fn of(ui: *Ui, rect: Rect, o: EditOptions, multi: bool) Geometry {
        const t = ui.theme;
        const which: themes.TextStyle = if (o.code) .code else .body;
        const lead = t.leading(which);
        const pad_x: f32 = if (o.bare) 2 else @round(t.pad * 0.75);
        const pad_y: f32 = if (o.bare) 2 else @round((t.control - lead) / 2);
        const icon: f32 = if (o.icon != null) basic.iconSize(ui) + t.gap else 0;
        return .{
            .style = t.style(which),
            .lead = lead,
            .pad_x = pad_x,
            .pad_y = @max(2, pad_y),
            .foot = if (multi and o.max > 0) t.leading(.tiny) else 0,
            .wrap_w = if (!multi or !o.wrap) 1e9 else @max(8, rect.w - 2 * pad_x - icon - 8),
        };
    }
};

fn chars(s: []const u8) usize {
    var n: usize = 0;
    for (s) |c| n += @intFromBool(c & 0xC0 != 0x80);
    return n;
}

fn edit(ui: *Ui, rect: Rect, key: []const u8, e_: Ref, o: EditOptions, multi: bool) EditResult {
    var e = e_;
    e.marker = if (o.password) null else o.marker;
    defer ui.sys.marks = null;
    const st = e.st;
    const t = ui.theme;
    ui.push(key);
    defer ui.pop();
    st.caret = @min(st.caret, st.len);
    st.anchor = @min(st.anchor, st.len);

    // Buttons at the end of the field have their own places.
    const cell = @min(rect.h, t.control);
    var free = rect;
    const shown_flag = ui.keep(ui.id("show"), "show", bool, false);
    const hidden = o.password and !shown_flag.*;
    if (o.password) free.w -= cell;
    const clearable = o.clear and st.len > 0 and o.disabled == null and !o.read_only;
    if (clearable) free.w -= cell;

    const count = if (o.max > 0) chars(e.str()) else 0;
    const over = o.max > 0 and count > o.max;
    const note = if (st.refused > 0) ui.print("That does not fit: {d} more bytes than the {d} this field holds", .{ st.len + st.refused -| e.cap, e.cap }) else if (over) ui.print("{d} characters too long", .{count - o.max}) else o.wrong;
    const bad = note.len > 0;

    const i = ui.interact(free, "text", .{
        .role = o.role orelse if (multi) .text_area else .text_field,
        .label = if (o.name.len > 0) o.name else o.placeholder,
        .value = if (hidden) ui.print("{d} characters", .{chars(e.str())}) else e.str(),
        .disabled = o.disabled,
        .note = note,
        .tip = if (bad) note else o.tip,
        .activate = false,
        .cursor = .text,
        .expanded = o.expanded,
    });
    var r = EditResult{ .id = i.id, .focused = i.focused, .valid = !over };
    const had = ui.keep(i.id, "had focus", bool, false);
    // (its own menu does not take the selection away)
    const live = i.focused or ui.isOpen(ui.id("menu"));
    if (live != had.*) {
        had.* = live;
        if (live) {
            r.entered = true;
            st.moved = ui.now;
            st.last_kind = .none;
            if (o.select_all or (ui.keyboard and !multi and !i.pressed)) {
                st.anchor = 0;
                st.caret = st.len;
            }
        } else {
            r.left = true;
            st.anchor = st.caret;
            st.drag = .off;
        }
    }
    if (i.focused) ui.editing_now = true;

    const g = Geometry.of(ui, free, o, multi);
    const icon_w: f32 = if (o.icon != null) basic.iconSize(ui) + t.gap else 0;
    const inner = layout.padded(free, g.pad_x + icon_w, if (multi) g.pad_y else 0, if (free.w < rect.w) 2 else g.pad_x, if (multi) g.pad_y + g.foot else 0);

    // What is shown differs from the text while it is hidden or composed.
    var preedit: []const u8 = "";
    var pre_caret: usize = 0;
    if (i.focused) for (ui.events, 0..) |ev, k| if (ev == .ime_preedit) {
        ui.used[k] = true;
        const s = ev.ime_preedit.text;
        // (more than 170 characters in one composition: its start shows)
        var n = s.len;
        if (n > PREEDIT) n = uni.prev(s, PREEDIT);
        @memcpy(ui.preedit[0..n], s[0..n]);
        ui.preedit_id = i.id;
        ui.preedit_len = n;
        ui.preedit_caret = @min(ev.ime_preedit.cursor, n);
        if (n > 0 and st.caret != st.anchor and !o.read_only) {
            const sel = e.range();
            r.changed = e.replace(sel[0], sel[1], "", ui.now, !multi) or r.changed;
        }
        st.reveal = true;
    } else if (ev == .ime_commit) {
        ui.preedit_len = 0;
    };
    const view = View{ .ui = ui, .e = e, .g = g, .inner = inner, .multi = multi, .hidden = hidden };
    ui.ok(e.wrap(ui.sys, g.style, g.wrap_w));

    const was = st.version;
    const refused = st.refused;
    if (i.enabled) {
        const own = ui.island(inner);
        mouse(view, i, o);
        ui.mainland(own);
        if (i.focused) r.submitted = keysOf(view, o);
        if (menuOf(view, i, o)) r.changed = true;
    }
    if (st.version != was) r.changed = true;
    if (r.changed or refused != st.refused) ui.again();

    if (i.focused and !o.read_only and ui.preedit_id == i.id) {
        preedit = ui.preedit[0..ui.preedit_len];
        pre_caret = ui.preedit_caret;
    }

    // The box.
    if (!o.bare) {
        const line = if (bad) t.tone(.bad).solid else if (i.focused) alpha(t.focus, 0.85) else if (i.hover and i.enabled) t.edge(t.accent, 0.8) else t.edge(t.accent, 0.3);
        ui.ok(t.inset(ui.list, rect, t.radius, line));
        if (i.focused and t.glow > 0) ui.ok(ui.list.glow(rect, t.radius, 7, alpha(if (bad) t.tone(.bad).solid else t.focus, 0.20 * t.glow)));
        if (i.ring) ui.ok(ui.list.outline(rect, t.radius, if (t.options.mode == .contrast) 3 else 1.5, t.focus));
    }
    if (o.icon) |which| basic.icon(ui, Rect.init(rect.x + g.pad_x, rect.y, basic.iconSize(ui), @min(rect.h, t.control)), which, 0, if (i.enabled) t.muted else t.faint);

    // An input method's text is put into the buffer only while drawing.
    if (preedit.len > 0) {
        const at = st.caret;
        std.mem.copyBackwards(u8, e.bytes[at + preedit.len ..][0 .. st.len - at], e.bytes[at..st.len]);
        @memcpy(e.bytes[at..][0..preedit.len], preedit);
        st.len += preedit.len;
        st.dirty = at;
        st.version +%= 1;
        st.caret = at + pre_caret;
        ui.ok(e.wrap(ui.sys, g.style, g.wrap_w));
        draw(view, i, o, .{ at, at + preedit.len });
        std.mem.copyForwards(u8, e.bytes[at .. st.len - preedit.len], e.bytes[at + preedit.len .. st.len]);
        st.len -= preedit.len;
        st.dirty = at;
        st.version +%= 1;
        st.caret = at;
        st.anchor = at;
        ui.ok(e.wrap(ui.sys, g.style, g.wrap_w));
    } else draw(view, i, o, null);

    // How long it may be.
    if (o.max > 0 or st.refused > 0) {
        const now_count = chars(e.str());
        const s = if (st.refused > 0) "does not fit" else ui.print("{d} / {d}", .{ now_count, o.max });
        const color = if (bad) t.tone(.bad).ink else t.muted;
        if (multi) {
            if (g.foot > 0) ui.ok(ui.sys.label(ui.list, Rect.init(inner.x, rect.bottom() - g.foot - 3, inner.w, g.foot), s, t.style(.tiny), color, .right));
        } else if (bad or (i.focused and now_count * 5 > o.max * 4)) {
            const w = basic.textWidth(ui, s, .tiny) + 10;
            const spot = Rect.init(free.right() - w - 5, free.y + 5, w, free.h - 10);
            ui.ok(ui.list.roundRect(spot, 5, canvas.withAlpha(t.popup, 1)));
            ui.ok(ui.sys.label(ui.list, spot, s, t.style(.tiny), color, .center));
        }
    }

    if (o.password) {
        const b = Rect.init(rect.right() - cell, rect.y, cell, cell);
        if (basic.iconButton(ui, b.inset(3), "reveal", if (hidden) .eye else .eye_off, if (hidden) "Show" else "Hide", .{ .keep_focus = true, .disabled = o.disabled })) shown_flag.* = !shown_flag.*;
    } else if (clearable) {
        const b = Rect.init(rect.right() - cell, rect.y, cell, cell);
        const esc = o.role == .search and i.focused and ui.press(i.id, .escape);
        if (basic.iconButton(ui, b.inset(3), "clear", .close, "Clear", .{ .keep_focus = true }) or esc) {
            r.changed = e.replace(0, st.len, "", ui.now, true);
            ui.again();
        }
    }
    return r;
}

const View = struct {
    ui: *Ui,
    e: Ref,
    g: Geometry,
    inner: Rect,
    multi: bool,
    hidden: bool,

    const Shown = struct { str: []const u8, line: [2]usize };

    /// The string a line is drawn from: itself, or a dot per character.
    fn shown(v: View, i: usize) Shown {
        if (!v.hidden) return .{ .str = v.e.str(), .line = v.e.line(i) };
        const n = chars(v.e.str());
        const ui = v.ui;
        const left = ui.chars[ui.n_chars..];
        if (left.len < n * 3) {
            ui.fail(error.ElementsFull);
            return .{ .str = "", .line = .{ 0, 0 } };
        }
        for (0..n) |k| left[k * 3 ..][0..3].* = "•".*;
        return .{ .str = left[0 .. n * 3], .line = .{ 0, n * 3 } };
    }

    fn toShown(v: View, at: usize) usize {
        return if (v.hidden) chars(v.e.bytes[0..at]) * 3 else at;
    }

    fn fromShown(v: View, at: usize) usize {
        if (!v.hidden) return at;
        var n = at / 3;
        var k: usize = 0;
        while (n > 0 and k < v.e.st.len) : (n -= 1) k += uni.decode(v.e.str(), k).len;
        return k;
    }

    fn rtl(v: View, at: usize) bool {
        return !v.hidden and v.ui.sys.isRtl(v.e.str(), at);
    }

    /// Where line `i` starts, from side to side.
    fn lineX(v: View, i: usize) f32 {
        const s = v.shown(i);
        if (!v.rtl(s.line[0])) return v.inner.x - v.offsetX();
        const w = v.ui.sys.lineWidth(s.str, s.line, v.g.style) catch 0;
        const wide = if (v.g.wrap_w < 1e8) v.g.wrap_w else @max(v.inner.w, v.e.st.widest);
        return v.inner.x + wide - w - v.offsetX();
    }

    fn offsetX(v: View) f32 {
        return v.e.st.scroll_x;
    }

    fn firstY(v: View) f32 {
        if (!v.multi) return @round(v.inner.y + (v.inner.h - v.g.lead) / 2);
        return v.inner.y - @as(f32, @floatCast(@round(v.e.st.scroll.y)));
    }

    fn caretX(v: View, i: usize, at: usize) f32 {
        const s = v.shown(i);
        return v.lineX(i) + (v.ui.sys.caretX(s.str, s.line, v.toShown(at), v.g.style) catch 0);
    }

    fn byteAt(v: View, x: f32, y: f32) usize {
        const n = v.e.st.n_lines;
        const k = @floor((y - v.firstY()) / v.g.lead);
        const i: usize = @intFromFloat(std.math.clamp(k, 0, @as(f32, @floatFromInt(n -| 1))));
        return v.inLine(i, x);
    }

    fn inLine(v: View, i: usize, x: f32) usize {
        const s = v.shown(i);
        const hit = v.ui.sys.hitTest(s.str, s.line, x - v.lineX(i), v.g.style) catch return v.e.line(i)[0];
        const at = v.fromShown(hit);
        // The end of a wrapped line is the start of the next: stay on it.
        if (!v.hidden and i + 1 < v.e.st.n_lines and at == v.e.lines[i + 1] and at > v.e.lines[i]) return uni.prev(v.e.str(), at);
        return at;
    }
};

fn mouse(v: View, i: ui_mod.Inter, o: EditOptions) void {
    const ui = v.ui;
    const st = v.e.st;
    const s = v.e.str();
    if (i.pressed) {
        const at = v.byteAt(ui.mouse.x, ui.mouse.y);
        const first = o.select_all and ui.focus_frame == ui.frame and i.clicks == 1 and st.caret != st.anchor;
        if (first) return;
        if (i.clicks == 2 and !v.hidden) {
            const w = uni.wordAt(s, at);
            st.drag = .word;
            st.drag_a = w[0];
            st.drag_b = w[1];
            st.anchor = w[0];
            st.caret = w[1];
        } else if (i.clicks >= 3 or (v.hidden and i.clicks == 2)) {
            const p = paragraphAt(s, at);
            st.drag = .line;
            st.drag_a = p[0];
            st.drag_b = p[1];
            st.anchor = p[0];
            st.caret = p[1];
        } else {
            st.drag = .char;
            st.caret = at;
            if (!ui.mods.shift) st.anchor = at;
        }
        moved(v);
    } else if (i.held and st.drag != .off) {
        const at = v.byteAt(ui.mouse.x, ui.mouse.y);
        const before = st.caret;
        // (the text may have been changed while the button is down)
        st.drag_a = @min(st.drag_a, st.len);
        st.drag_b = @min(st.drag_b, st.len);
        switch (st.drag) {
            .char => st.caret = at,
            .word, .line => {
                const w = if (st.drag == .word) uni.wordAt(s, at) else paragraphAt(s, at);
                if (w[0] < st.drag_a) {
                    st.anchor = st.drag_b;
                    st.caret = w[0];
                } else {
                    st.anchor = st.drag_a;
                    st.caret = @max(st.drag_b, w[1]);
                }
            },
            .off => {},
        }
        if (st.caret != before) moved(v);
        // Beyond the edge: keep going.
        if (v.multi and (ui.mouse.y < v.inner.y or ui.mouse.y > v.inner.bottom())) ui.wakeAt(ui.now + 30);
    } else st.drag = .off;
}

fn paragraphAt(s: []const u8, at: usize) [2]usize {
    const a = if (std.mem.lastIndexOfScalar(u8, s[0..at], '\n')) |p| p + 1 else 0;
    return .{ a, std.mem.indexOfScalarPos(u8, s, at, '\n') orelse s.len };
}

fn moved(v: View) void {
    v.e.st.goal = -1;
    settle(v);
}

fn settle(v: View) void {
    v.e.st.moved = v.ui.now;
    v.e.st.last_kind = .none;
    v.e.st.reveal = true;
    v.ui.again();
}

/// The keys and typed text of this frame, in order; whether it was submitted.
fn keysOf(v: View, o: EditOptions) bool {
    const ui = v.ui;
    const e = v.e;
    const st = e.st;
    var submitted = false;
    for (ui.events, 0..) |ev, k| {
        if (ui.used[k]) continue;
        switch (ev) {
            .text, .ime_commit, .paste => |s| {
                ui.used[k] = true;
                if (o.read_only or s.len == 0) continue;
                const r = e.range();
                const typed = ev == .text and s.len <= 8 and r[0] == r[1];
                _ = e.change(r[0], r[1], s, ui.now, !v.multi, if (typed) .type else .other);
                ui.ok(e.wrap(ui.sys, v.g.style, v.g.wrap_w));
                st.moved = ui.now;
            },
            .key_down => |p| {
                if (p.key == .enter or p.key == .pad_enter) {
                    const plain = p.mods.eql(.{});
                    const line = v.multi and !o.read_only and (if (o.enter_submits) p.mods.eql(.{ .shift = true }) else plain or p.mods.eql(.{ .shift = true }));
                    if (line) {
                        ui.used[k] = true;
                        const r = e.range();
                        _ = e.replace(r[0], r[1], "\n", ui.now, false);
                        ui.ok(e.wrap(ui.sys, v.g.style, v.g.wrap_w));
                    } else if ((plain and (!v.multi or o.enter_submits)) or p.mods.eql(.{ .ctrl = true })) {
                        ui.used[k] = true;
                        submitted = true;
                    }
                } else if (keyOf(v, o, p)) {
                    ui.used[k] = true;
                    ui.ok(e.wrap(ui.sys, v.g.style, v.g.wrap_w));
                }
            },
            else => {},
        }
    }
    return submitted;
}

fn keyOf(v: View, o: EditOptions, p: input.KeyPress) bool {
    const ui = v.ui;
    const e = v.e;
    const st = e.st;
    const s = e.str();
    const m = p.mods;
    if (m.alt or m.super) return false;
    const sel = e.range();
    const has = sel[0] != sel[1];
    var to = st.caret;
    var keep_goal = false;
    switch (p.key) {
        .left, .right => {
            const right = p.key == .right;
            if (has and !m.shift and !m.ctrl) {
                to = if (right != v.rtl(st.caret)) sel[1] else sel[0];
            } else if (m.ctrl) {
                const on = right != v.rtl(st.caret);
                to = if (v.hidden) (if (on) st.len else 0) else if (on) uni.wordRight(s, st.caret) else uni.wordLeft(s, st.caret);
                if (on and to == st.caret and to < st.len) to = uni.next(s, to);
            } else {
                const i = e.lineOf(st.caret);
                const shown = v.shown(i);
                const here = v.toShown(st.caret);
                const next = ui.sys.caretStep(shown.str, shown.line, here, if (right) .right else .left, v.g.style) catch here;
                to = if (next != here) v.fromShown(next) else if (right != v.rtl(st.caret)) uni.next(s, st.caret) else uni.prev(s, st.caret);
            }
        },
        .up, .down => {
            if (!v.multi or m.ctrl) return false;
            const i = e.lineOf(st.caret);
            if (st.goal < 0) st.goal = v.caretX(i, st.caret) - v.inner.x + st.scroll_x;
            const x = st.goal + v.inner.x - st.scroll_x;
            if (p.key == .up) {
                to = if (i == 0) 0 else v.inLine(i - 1, x);
            } else to = if (i + 1 >= st.n_lines) st.len else v.inLine(i + 1, x);
            keep_goal = true;
        },
        .page_up, .page_down => {
            if (!v.multi) return false;
            const rows: usize = @intFromFloat(@max(1, @floor(v.inner.h / v.g.lead) - 1));
            const i = e.lineOf(st.caret);
            if (st.goal < 0) st.goal = v.caretX(i, st.caret) - v.inner.x + st.scroll_x;
            const x = st.goal + v.inner.x - st.scroll_x;
            to = if (p.key == .page_up) v.inLine(i -| rows, x) else v.inLine(@min(st.n_lines - 1, i + rows), x);
            keep_goal = true;
        },
        .home => to = if (m.ctrl) 0 else e.line(e.lineOf(st.caret))[0],
        .end => {
            const i = e.lineOf(st.caret);
            const l = e.line(i);
            to = if (m.ctrl) st.len else if (i + 1 < st.n_lines and l[1] == e.lines[i + 1] and l[1] > l[0]) uni.prev(s, l[1]) else l[1];
        },
        .backspace, .delete => {
            if (m.shift and p.key == .delete) return cutOut(v, o);
            if (o.read_only) return true;
            var a = sel[0];
            var b = sel[1];
            if (!has) {
                if (p.key == .backspace) {
                    a = if (m.ctrl) (if (v.hidden) 0 else uni.wordLeft(s, b)) else backOne(s, b);
                } else b = if (m.ctrl) (if (v.hidden) st.len else uni.wordRight(s, a)) else uni.next(s, a);
            }
            if (a != b) _ = e.change(a, b, "", ui.now, false, if (p.key == .backspace and !has) .back else .other);
            st.refused = 0;
            st.moved = ui.now;
            return true;
        },
        .a => {
            if (!m.eql(.{ .ctrl = true })) return false;
            st.anchor = 0;
            st.caret = st.len;
            st.goal = -1;
            ui.again();
            return true;
        },
        .c, .insert => {
            if (!m.eql(.{ .ctrl = true })) return false;
            if (has and !v.hidden) ui.copyText(ui.string(e.selected()));
            return true;
        },
        .x => return if (m.eql(.{ .ctrl = true })) cutOut(v, o) else false,
        .v => return m.eql(.{ .ctrl = true }), // (arrives as `.paste`)
        .z, .y => {
            if (!m.ctrl) return false;
            const redo = p.key == .y or m.shift;
            if (!o.read_only) _ = if (redo) e.redoNext() else e.undoLast();
            st.moved = ui.now;
            return true;
        },
        .tab => {
            if (!v.multi or !o.code or o.read_only or !m.eql(.{})) return false;
            _ = e.replace(sel[0], sel[1], "    ", ui.now, false);
            return true;
        },
        // (typing: the characters come as `.text`)
        .space => return !m.ctrl,
        else => return false,
    }
    st.caret = to;
    if (!m.shift) st.anchor = to;
    if (!keep_goal) st.goal = -1;
    settle(v);
    return true;
}

/// Backspace takes one character, but only the last of its marks when it has
/// several letters' worth (as when typing Hebrew points or Thai).
fn backOne(s: []const u8, b: usize) usize {
    const a = uni.prev(s, b);
    if (a == b) return a;
    var p = b - 1;
    while (p > a and s[p] & 0xC0 == 0x80) p -= 1;
    return if (p > a and uni.combining(uni.decode(s, p).cp) == .mark and uni.decode(s, p).cp < 0xE40) p else a;
}

fn cutOut(v: View, o: EditOptions) bool {
    const e = v.e;
    const r = e.range();
    if (r[0] == r[1] or v.hidden) return true;
    v.ui.copyText(v.ui.string(e.selected()));
    if (!o.read_only) _ = e.replace(r[0], r[1], "", v.ui.now, false);
    e.st.moved = v.ui.now;
    return true;
}

/// The right-click menu; whether it changed the text.
fn menuOf(v: View, i: ui_mod.Inter, o: EditOptions) bool {
    const ui = v.ui;
    const e = v.e;
    const has = e.st.caret != e.st.anchor;
    const none: ?[]const u8 = if (!has) "Nothing is selected" else if (v.hidden) "A hidden password is not copied" else null;
    const fixed: ?[]const u8 = if (o.read_only) "This text cannot be changed" else null;
    const Menu = @import("overlay.sig").MenuItem;
    const items = [_]Menu{
        .{ .id = 1, .label = "Undo", .icon = .undo, .shortcut = .{ .key = .z, .mods = .{ .ctrl = true } }, .disabled = fixed orelse if (e.st.undo_at == 0) "Nothing to undo" else null },
        .{ .id = 2, .label = "Redo", .icon = .redo, .shortcut = .{ .key = .y, .mods = .{ .ctrl = true } }, .disabled = fixed orelse if (e.st.undo_at == e.st.undo_len) "Nothing to redo" else null },
        .{ .separator = true },
        .{ .id = 3, .label = "Cut", .icon = .cut, .shortcut = .{ .key = .x, .mods = .{ .ctrl = true } }, .disabled = fixed orelse none },
        .{ .id = 4, .label = "Copy", .icon = .copy, .shortcut = .{ .key = .c, .mods = .{ .ctrl = true } }, .disabled = none },
        .{ .id = 5, .label = "Paste", .icon = .paste, .shortcut = .{ .key = .v, .mods = .{ .ctrl = true } }, .disabled = fixed },
        .{ .separator = true },
        .{ .id = 6, .label = "Select all", .shortcut = .{ .key = .a, .mods = .{ .ctrl = true } }, .disabled = if (e.st.len == 0) "There is no text" else null },
    };
    const pick = ui.contextMenu(i, "menu", &items) orelse return false;
    const was = e.st.version;
    switch (pick) {
        1 => _ = e.undoLast(),
        2 => _ = e.redoNext(),
        3 => _ = cutOut(v, o),
        4 => ui.copyText(ui.string(e.selected())),
        5 => ui.out.want_paste = true,
        else => {
            e.st.anchor = 0;
            e.st.caret = e.st.len;
        },
    }
    ui.setFocus(i.id);
    ui.ok(e.wrap(ui.sys, v.g.style, v.g.wrap_w));
    return e.st.version != was;
}

fn draw(v: View, i: ui_mod.Inter, o: EditOptions, pre: ?[2]usize) void {
    const ui = v.ui;
    // What is written keeps its left and right.
    const own = ui.island(v.inner);
    defer ui.mainland(own);
    const e = v.e;
    const st = e.st;
    const t = ui.theme;
    const in = v.inner;
    const cap = ui.sys.metrics(v.g.style).cap_height;
    const total = @as(f32, @floatFromInt(st.n_lines)) * v.g.lead;
    const row = e.lineOf(st.caret);

    // Scrolling: the wheel, the bar, and the caret kept in sight.
    if (v.multi) {
        const s = &st.scroll;
        s.view_h = in.h;
        s.view_w = in.w;
        s.content_h = total;
        s.content_w = 0;
        if (st.reveal) {
            const y = @as(f64, @floatFromInt(row)) * v.g.lead;
            if (y < s.to_y) s.to_y = y;
            if (y + v.g.lead > s.to_y + in.h) s.to_y = y + v.g.lead - in.h;
        }
    } else st.scroll = .{};
    if (st.reveal or !i.focused) {
        // From side to side: single lines, and lines that do not wrap.
        const free_w = in.w;
        const wide = if (v.multi and v.g.wrap_w < 1e8) 0 else @max(st.widest, if (v.hidden) ui.sys.measure(v.shown(0).str, v.g.style) else 0) + 2;
        const most = @max(0, wide - free_w);
        if (i.focused) {
            const x = v.caretX(row, st.caret) - in.x + st.scroll_x;
            if (x < st.scroll_x) st.scroll_x = x - @min(24, free_w / 4);
            if (x > st.scroll_x + free_w - 2) st.scroll_x = x - free_w + 2 + @min(24, free_w / 4);
        } else st.scroll_x = if (v.rtl(0) and most > 0) most else 0;
        st.scroll_x = std.math.clamp(st.scroll_x, 0, most);
    }
    st.reveal = false;

    const clip = Rect.init(in.x - 2, if (v.multi) in.y - 1 else in.y, in.w + 4, if (v.multi) in.h + 2 else in.h);
    var area: ?scrolls.Area = null;
    if (v.multi) {
        area = ui.scroll(clip, "scroll", .{ .state = &st.scroll });
        area.?.enabled_keys = false;
    } else ui.ok(ui.list.pushClip(clip));

    const y0 = v.firstY();
    if (st.len == 0 and o.placeholder.len > 0) {
        ui.ok(ui.sys.label(ui.list, Rect.init(in.x, y0, in.w, v.g.lead), o.placeholder, v.g.style, if (i.enabled) alpha(t.muted, 0.85) else t.faint, .start));
    }
    const view = ui.list.clipRect();
    const sel = e.range();
    const ink = if (i.enabled) t.text else t.faint;
    const bad: []const [2]u32 = if (v.multi and !o.code and !o.read_only and i.focused and pre == null) if (ui.spell) |x| x.wrong(x.ctx, e.str()) else &.{} else &.{};
    var k: usize = @intFromFloat(std.math.clamp(@floor((view.y - y0) / v.g.lead), 0, @as(f32, @floatFromInt(st.n_lines))));
    while (k < st.n_lines) : (k += 1) {
        const y = y0 + v.g.lead * @as(f32, @floatFromInt(k));
        if (y > view.bottom()) break;
        const s = v.shown(k);
        const x = v.lineX(k);
        const base = y + (v.g.lead + cap) / 2;
        const l = e.line(k);
        var spans: [32]text.Span = undefined;
        if (sel[0] < sel[1] and pre == null) {
            const n = ui.sys.selection(s.str, s.line, v.toShown(sel[0]), v.toShown(sel[1]), v.g.style, &spans) catch |err| blk: {
                ui.fail(err);
                break :blk 0;
            };
            const c = if ((i.focused and ui.window_focused) or ui.isOpen(ui.id("menu"))) t.selection else alpha(t.muted, 0.25);
            for (spans[0..n]) |p| ui.ok(ui.list.roundRect(Rect.init(x + p.x, y + 1, p.w, v.g.lead - 2), 3, c));
            // The newline that is selected too.
            if (k + 1 < st.n_lines and sel[0] <= l[1] and sel[1] > l[1] and e.bytes[l[1]] == '\n') {
                const w = ui.sys.lineWidth(s.str, s.line, v.g.style) catch 0;
                ui.ok(ui.list.roundRect(Rect.init(if (v.rtl(l[0])) x - 5 else x + w, y + 1, 5, v.g.lead - 2), 2, c));
            }
        }
        if (e.marker) |m| under(v, x, base, y, s.str, l, m);
        if (l[0] < l[1]) _ = ui.sys.drawLine(ui.list, x, base, s.str, s.line, v.g.style, ink) catch |err| ui.fail(err);
        for (bad, 0..) |q, w| {
            // Not the word that is being typed.
            if (q[1] <= l[0] or q[0] >= l[1] or q[1] == st.caret) continue;
            const n = ui.sys.selection(s.str, s.line, @max(q[0], l[0]), @min(q[1], l[1]), v.g.style, &spans) catch 0;
            for (spans[0..n]) |p| {
                var at: f32 = 0;
                while (at < p.w) : (at += 3) ui.ok(ui.list.circle(x + p.x + at + 1, base + 4 + @as(f32, if (@mod(at, 6) == 0) 0 else 1.2), 0.9, t.tone(.bad).ink));
            }
            ui.pushIndex(w + k * 1000);
            defer ui.pop();
            ui.describe(Rect.init(x, y, 2, 2), "misspelled", .{ .role = .status, .label = e.str()[q[0]..@min(q[1], st.len)] });
        }
        if (pre) |p| if (p[1] > l[0] and p[0] < l[1]) {
            const n = ui.sys.selection(s.str, s.line, v.toShown(p[0]), v.toShown(p[1]), v.g.style, &spans) catch 0;
            for (spans[0..n]) |q| ui.ok(ui.list.rect(Rect.init(x + q.x, base + 3, q.w, 1.5), t.tone(.accent).ink));
        };
    }
    if (i.focused and ui.window_focused) {
        const cx = std.math.clamp(v.caretX(row, st.caret), in.x - 1, in.right());
        const cy = y0 + v.g.lead * @as(f32, @floatFromInt(row));
        const box = Rect.init(cx - 0.5, cy + 2, 1.5, v.g.lead - 4);
        ui.out.ime = if (o.read_only) null else ui.outward(box);
        // On for half a second, off for half a second, from the last move.
        const phase = (ui.now -| st.moved) % 1060;
        if (!t.motion or phase < 530) ui.ok(ui.list.rect(box, if (t.options.mode == .contrast) t.text else t.focus));
        if (t.motion) ui.wakeAt(ui.now + if (phase < 530) 530 - phase else 1060 - phase);
    }
    if (area) |*a| {
        a.end(total);
    } else ui.ok(ui.list.popClip());
}

/// Behind code a quiet box, and the line through what is struck.
fn under(v: View, x: f32, base: f32, y: f32, s: []const u8, l: [2]usize, m: Marker) void {
    const ui = v.ui;
    var spans: [32]text.Span = undefined;
    var a = l[0];
    const end = @min(l[1], m.marks.len);
    while (a < end) {
        const one = m.marks[a];
        var b = a + 1;
        while (b < end and m.marks[b].mono == one.mono and m.marks[b].strike == one.strike) b += 1;
        defer a = b;
        if (!one.mono and !one.strike) continue;
        const n = ui.sys.selection(s, l, a, b, v.g.style, &spans) catch 0;
        for (spans[0..n]) |p| {
            if (one.mono) ui.ok(ui.list.roundRect(Rect.init(x + p.x - 1, y + 2, p.w + 2, v.g.lead - 4), 4, alpha(ui.theme.muted, 0.13)));
            if (one.strike) ui.ok(ui.list.rect(Rect.init(x + p.x, @round(base - v.g.style.size * 0.3), p.w, 1), alpha(ui.theme.text, 0.7)));
        }
    }
}

const testing = std.testing;

test "editing, undo and redo; a full buffer refuses and says so" {
    var b: EditBuf(16) = .{};
    const e = b.ref();
    for ("hello", 0..) |*c, i| try testing.expect(e.change(e.st.caret, e.st.caret, c[0..1], 100 * i, true, .type));
    try testing.expect(e.change(5, 5, " ", 700, true, .type));
    try testing.expect(e.change(6, 6, "w", 800, true, .type));
    try testing.expectEqualStrings("hello w", b.text());
    try testing.expect(e.undoLast());
    try testing.expectEqualStrings("hello ", b.text());
    try testing.expect(e.undoLast());
    try testing.expectEqualStrings("", b.text());
    try testing.expect(!e.undoLast());
    try testing.expect(e.redoNext() and e.redoNext());
    try testing.expect(!e.redoNext());
    try testing.expectEqualStrings("hello w", b.text());
    try testing.expect(!e.replace(7, 7, "0123456789", 900, true));
    try testing.expectEqual(@as(usize, 10), b.st.refused);
    try testing.expectEqualStrings("hello w", b.text());
    try testing.expect(e.replace(0, 7, "a\nb", 1000, true));
    try testing.expectEqualStrings("a b", b.text());
    try testing.expect(e.undoLast());
    try testing.expectEqualStrings("hello w", b.text());
    try testing.expect(e.redoNext());
    try testing.expectEqualStrings("a b", b.text());
    try testing.expect(!b.set("seventeen letters"));
}

test "random edits: undoing all of them and redoing them gives the same texts" {
    var rng = std.Random.DefaultPrng.init(3);
    const r = rng.random();
    for (0..60) |_| {
        var b: EditBuf(64) = .{};
        const e = b.ref();
        var texts: [300][64]u8 = undefined;
        var lens: [300]usize = undefined;
        var n: usize = 0;
        for (0..120) |k| {
            const a = r.uintAtMost(usize, b.st.len);
            const c = a + r.uintAtMost(usize, @min(b.st.len - a, 9));
            const s = "abc \nxyz"[0..r.uintAtMost(usize, 8)];
            const kind: State.Kind = switch (r.uintLessThan(u8, 3)) {
                0 => .type,
                1 => .back,
                else => .other,
            };
            if (kind == .back) _ = e.change(b.st.caret -| 1, b.st.caret, "", k * 10, false, .back) else if (kind == .type) _ = e.change(b.st.caret, b.st.caret, "q", k * 10, false, .type) else _ = e.change(a, c, s, k * 10, false, .other);
        }
        while (true) {
            @memcpy(texts[n][0..b.st.len], b.text());
            lens[n] = b.st.len;
            n += 1;
            if (!e.undoLast()) break;
        }
        while (n > 1) {
            n -= 1;
            try testing.expectEqualStrings(texts[n][0..lens[n]], b.text());
            try testing.expect(e.redoNext());
        }
        try testing.expectEqualStrings(texts[0][0..lens[0]], b.text());
    }
}
