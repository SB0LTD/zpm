//! Event-driven tests of the widgets: mouse, keyboard alone, input methods,
//! right-to-left, empty, disabled, overflow, very long text, 200 per cent.

const std = @import("std");
const canvas = @import("../canvas.sig");
const canvas_soft = @import("../canvas_soft.sig");
const text = @import("../text.sig");
const w = @import("widgets.sig");

const testing = std.testing;
const expect = testing.expect;
const equal = testing.expectEqual;
const string = testing.expectEqualStrings;
const Ui = w.Ui;
const Rect = w.Rect;
const Event = w.Event;
const G = w.gallery;

// ── The harness: an application of one page ─────────────────────────────────

const Rig = struct {
    var ui: Ui = undefined;
    var sys: text.System = undefined;
    var ready = false;
    var st: canvas.Storage(.{}) = .{};
    var images: canvas.Images = .{};
    var theme: w.Theme = undefined;
    var now: u64 = 1000;
    var scale: f32 = 1;
    var width: f32 = 600;
    var height: f32 = 500;
    var page: *const fn (*Ui) void = undefined;
    var out: w.Output = .{};
    /// What was put on the clipboard last.
    var clip: [4096]u8 = undefined;
    var clip_len: usize = 0;
    var cmds: usize = 0;
};

fn start(page: *const fn (*Ui) void) !void {
    if (!Rig.ready) {
        try Rig.sys.init();
        Rig.sys.useSystemFonts(false);
        Rig.ready = true;
    }
    Rig.ui.init();
    Rig.theme = w.theme.make(.{});
    Rig.scale = 1;
    Rig.width = 600;
    Rig.height = 500;
    Rig.page = page;
    Rig.clip_len = 0;
    try send(&.{});
}

fn frames(events: []const Event) !void {
    var rest = events;
    while (true) {
        var l = Rig.st.list();
        Rig.sys.beginFrame();
        try l.begin(@intFromFloat(Rig.width * Rig.scale), @intFromFloat(Rig.height * Rig.scale), Rig.scale);
        rest = Rig.ui.begin(&l, &Rig.sys, rest, Rig.now, &Rig.theme);
        Rig.page(&Rig.ui);
        Rig.out = try Rig.ui.end();
        Rig.cmds = l.n_cmds;
        if (Rig.out.copy) |c| {
            @memcpy(Rig.clip[0..c.len], c);
            Rig.clip_len = c.len;
        }
        if (Rig.ui.duplicate) |d| {
            std.debug.print("used twice: {s}\n", .{d});
            return error.DuplicateId;
        }
        Rig.now += 1;
        if (rest.len == 0) break;
    }
}

/// Send events and draw until nothing asks for another frame at once.
fn send(events: []const Event) !void {
    try frames(events);
    for (0..100) |_| {
        const next = Rig.out.next_ms orelse break;
        if (next > Rig.now + 20) break;
        Rig.now += 20;
        try frames(&.{});
    }
}

fn wait(ms: u64) !void {
    Rig.now += ms;
    try send(&.{});
}

fn get(path: []const u8) !*const w.Element {
    return Rig.ui.find(path) orelse {
        std.debug.print("not there: {s}\n", .{path});
        for (Rig.ui.elements()) |e| std.debug.print("  {s} ({s})\n", .{ e.path, @tagName(e.role) });
        return error.NotFound;
    };
}

fn key(k: w.Key) !void {
    try keyWith(.{}, k);
}
fn keyWith(mods: w.Mods, k: w.Key) !void {
    try send(&.{ .{ .key_down = .{ .key = k, .mods = mods } }, .{ .key_up = .{ .key = k, .mods = .{} } } });
}
const ctrl = w.Mods{ .ctrl = true };
const shift = w.Mods{ .shift = true };
const alt = w.Mods{ .alt = true };

fn typed(s: []const u8) !void {
    try send(&.{.{ .text = s }});
}
fn moveTo(x: f32, y: f32) !void {
    try send(&.{.{ .mouse_move = .{ .x = x, .y = y } }});
}
const Press = struct { mods: w.Mods = .{}, clicks: u8 = 1, right: bool = false };
fn clickAt(x: f32, y: f32, o: Press) !void {
    const b: Event = .{ .mouse_down = .{ .x = x, .y = y, .mods = o.mods, .clicks = o.clicks, .button = if (o.right) .right else .left } };
    const u: Event = .{ .mouse_up = .{ .x = x, .y = y, .mods = o.mods, .clicks = o.clicks, .button = if (o.right) .right else .left } };
    try send(&.{ .{ .mouse_move = .{ .x = x, .y = y, .mods = o.mods } }, b, u });
}
fn center(path: []const u8) !canvas.Vec2 {
    const r = (try get(path)).rect;
    return .{ .x = r.x + r.w / 2, .y = r.y + r.h / 2 };
}
fn click(path: []const u8) !void {
    const c = try center(path);
    try clickAt(c.x, c.y, .{});
}
fn down(x: f32, y: f32) !void {
    try send(&.{ .{ .mouse_move = .{ .x = x, .y = y } }, .{ .mouse_down = .{ .x = x, .y = y } } });
}
fn up(x: f32, y: f32) !void {
    try send(&.{ .{ .mouse_move = .{ .x = x, .y = y } }, .{ .mouse_up = .{ .x = x, .y = y } } });
}
fn focused(path: []const u8) !void {
    if ((try get(path)).focused) return;
    for (Rig.ui.elements()) |e| if (e.focused) std.debug.print("the focus is on {s}\n", .{e.path});
    return error.NotFocused;
}
fn role(which: w.Role) ?*const w.Element {
    for (Rig.ui.elements()) |*e| if (e.role == which) return e;
    return null;
}
fn first(which: w.Role) !*const w.Element {
    return role(which) orelse error.NotFound;
}
fn at(i: usize) Rect {
    return Rect.init(20, 20 + 40 * @as(f32, @floatFromInt(i)), 300, 34);
}

// ── Buttons and switches ────────────────────────────────────────────────────

const Basics = struct {
    var hits: [4]u32 = @splat(0);
    var on = false;
    var box = false;
    var pick: usize = 0;
    var tab: usize = 0;
    var page: usize = 0;
    var open = false;
    var letters: usize = 0;

    fn draw(ui: *Ui) void {
        if (ui.button(at(0), "a", "First", .{})) hits[0] += 1;
        if (ui.button(at(1), "b", "Off", .{ .disabled = "Not while it runs" })) hits[1] += 1;
        if (ui.iconButton(Rect.init(20, 100, 34, 34), "c", .copy, "Copy", .{ .shortcut = .{ .key = .c } })) hits[2] += 1;
        if (ui.link(at(3), "d", "Read more", .{})) hits[3] += 1;
        _ = ui.toggle(at(4), "toggle", "Stream", &on, .{});
        _ = ui.checkbox(at(5), "box", "Remember", &box, .{});
        const three = [_]w.Choice{ .{ .label = "One" }, .{ .label = "Two", .disabled = "Not yet" }, .{ .label = "Three" } };
        _ = ui.radio(Rect.init(350, 20, 200, 110), "radio", &three, &pick, .{ .name = "Which" });
        _ = ui.tabs(Rect.init(350, 140, 240, 34), "tabs", &three, &tab, .{});
        _ = ui.pagination(Rect.init(20, 270, 500, 34), "pages", &page, 30);
        _ = ui.collapsible(at(8), "more", "More", &open, .{});
    }
};

test "a button: click, a click that leaves, Enter, Space, disabled" {
    Basics.hits = @splat(0);
    try start(Basics.draw);
    try click("a");
    try equal(@as(u32, 1), Basics.hits[0]);
    // No focus ring for the mouse.
    try focused("a");
    try expect(!Rig.ui.keyboard);
    const c = try center("a");
    try down(c.x, c.y);
    try up(400, 400);
    try equal(@as(u32, 1), Basics.hits[0]);
    // The other way round: pressed beside it, let go on it.
    try down(400, 450);
    try up(c.x, c.y);
    try equal(@as(u32, 1), Basics.hits[0]);
    try click("a");
    try key(.enter);
    try key(.space);
    try equal(@as(u32, 4), Basics.hits[0]);
    try click("b");
    try equal(@as(u32, 0), Basics.hits[1]);
    try expect(!(try get("b")).enabled);
    try string("Not while it runs", (try get("b")).note);
    // Its reason shows as a tooltip, after a moment.
    try expect(role(.tooltip) == null);
    try expect(Rig.out.cursor == .forbidden);
    try wait(600);
    try string("Not while it runs", (try first(.tooltip)).label);
    // Two clicks sent at once are two clicks.
    try send(&.{ .{ .mouse_down = .{ .x = c.x, .y = c.y } }, .{ .mouse_up = .{ .x = c.x, .y = c.y } }, .{ .mouse_down = .{ .x = c.x, .y = c.y, .clicks = 2 } }, .{ .mouse_up = .{ .x = c.x, .y = c.y, .clicks = 2 } } });
    try equal(@as(u32, 6), Basics.hits[0]);
}

test "Tab goes through everything that is on, in order, and back" {
    try start(Basics.draw);
    const order = [_][]const u8{ "a", "c", "d", "toggle", "box", "radio/0", "tabs/0" };
    for (order) |p| {
        try key(.tab);
        try focused(p);
        try expect(Rig.ui.keyboard);
    }
    var k: usize = order.len - 1;
    while (k > 0) {
        k -= 1;
        try keyWith(shift, .tab);
        try focused(order[k]);
    }
    try keyWith(shift, .tab);
    try focused("more");
    // With the keyboard, the tooltip comes on focus.
    try key(.tab);
    try key(.tab);
    try focused("c");
    try wait(600);
    try string("Copy  Ctrl+C", (try first(.tooltip)).label);
    try key(.escape);
    try expect(role(.tooltip) == null);
}

test "switches, radio buttons and tabs by mouse and by keyboard alone" {
    Basics.on = false;
    Basics.box = false;
    Basics.pick = 0;
    Basics.tab = 0;
    Basics.open = false;
    try start(Basics.draw);
    try click("toggle");
    try expect(Basics.on);
    try equal(@as(?bool, true), (try get("toggle")).checked);
    try key(.space);
    try expect(!Basics.on);
    try click("box");
    try expect(Basics.box);
    try click("radio/2");
    try equal(@as(usize, 2), Basics.pick);
    try click("radio/1"); // off
    try equal(@as(usize, 2), Basics.pick);
    // Arrows jump over what is off, and go round.
    try click("radio/2");
    try key(.down);
    try equal(@as(usize, 0), Basics.pick);
    try focused("radio/0");
    try key(.up);
    try equal(@as(usize, 2), Basics.pick);
    try click("tabs/0");
    try key(.right);
    try equal(@as(usize, 2), Basics.tab);
    try expect((try get("tabs/2")).selected);
    try click("more");
    try equal(@as(?bool, true), (try get("more")).expanded);
    // Hiding the focused widget leaves nothing focused.
    Rig.page = Empty.draw;
    try send(&.{});
    try equal(@as(w.Id, 0), Rig.ui.focus);
}

const Empty = struct {
    var said = false;
    fn draw(ui: *Ui) void {
        if (ui.emptyState(Rect.init(0, 0, 400, 400), "none", .chat, "Nothing", "Really nothing.", "Begin")) said = true;
    }
};

test "an empty state offers its action; pages turn" {
    Empty.said = false;
    try start(Empty.draw);
    try key(.tab);
    try key(.enter);
    try expect(Empty.said);
    Basics.page = 0;
    try start(Basics.draw);
    for (Rig.ui.elements()) |e| {
        if (std.mem.startsWith(u8, e.path, "pages/") and std.mem.eql(u8, e.label, "Next page")) {
            try clickAt(e.rect.x + 5, e.rect.y + 5, .{});
            break;
        }
    } else return error.NotFound;
    try equal(@as(usize, 1), Basics.page);
}

// ── Numbers ─────────────────────────────────────────────────────────────────

const Numbers = struct {
    var v: [3]f64 = .{ 0.5, 4, 80 };
    fn draw(ui: *Ui) void {
        _ = ui.slider(at(0), "t", "Temperature", &v[0], .{ .max = 2, .step = 0.1, .decimals = 1, .usual = 1 });
        _ = ui.stepper(at(1), "n", "layers", &v[1], .{ .max = 9, .step = 1 });
        _ = ui.numberField(at(2), "port", "Port", &v[2], .{ .min = 1, .max = 65535 });
    }
};

test "a slider: drag, keys, double click, typing its number" {
    Numbers.v = .{ 0.5, 4, 80 };
    try start(Numbers.draw);
    const r = (try get("t/track")).rect;
    try down(r.x + r.w / 2, r.y + 10);
    try equal(@as(f64, 1), Numbers.v[0]);
    // The pointer is its own while the button is down.
    try moveTo(r.right() + 200, r.y + 300);
    try equal(@as(f64, 2), Numbers.v[0]);
    try up(r.right() + 200, r.y + 300);
    try moveTo(r.x, r.y);
    try equal(@as(f64, 2), Numbers.v[0]);
    try key(.left);
    try testing.expectApproxEqAbs(@as(f64, 1.9), Numbers.v[0], 1e-9);
    try string("1.9", (try get("t/track")).value);
    try key(.home);
    try equal(@as(f64, 0), Numbers.v[0]);
    try key(.page_up);
    try equal(@as(f64, 1), Numbers.v[0]);
    try clickAt(r.x + 3, r.y + 10, .{ .clicks = 2 });
    try equal(@as(f64, 1), Numbers.v[0]);
    // Typing: the number is selected on entry, and replaced.
    try click("t/number/text");
    try typed("1,3");
    try testing.expectApproxEqAbs(@as(f64, 1.3), Numbers.v[0], 1e-9);
    try keyWith(ctrl, .a);
    try typed("7");
    try testing.expectApproxEqAbs(@as(f64, 1.3), Numbers.v[0], 1e-9);
    try string("From 0.0 to 2.0", (try get("t/number/text")).note);
    try key(.tab);
    try string("1.3", (try get("t/number/text")).value);
    // Enter takes it to the nearest end instead.
    try click("t/number/text");
    try typed("9");
    try key(.enter);
    try equal(@as(f64, 2), Numbers.v[0]);
    try keyWith(ctrl, .a);
    try typed("1.3");
    // Two number fields share one buffer without mixing.
    try click("port/text");
    try typed("8080");
    try equal(@as(f64, 8080), Numbers.v[2]);
    try string("1.3", (try get("t/number/text")).value);
    try key(.up);
    try expect(Numbers.v[2] > 8080);
}

test "a stepper counts, repeats while held, and stops at its ends" {
    Numbers.v = .{ 0.5, 4, 80 };
    try start(Numbers.draw);
    try click("n/more");
    try equal(@as(f64, 5), Numbers.v[1]);
    const c = try center("n/more");
    try down(c.x, c.y);
    try equal(@as(f64, 6), Numbers.v[1]);
    try wait(450);
    try equal(@as(f64, 7), Numbers.v[1]);
    for (0..10) |_| try wait(80);
    try equal(@as(f64, 9), Numbers.v[1]);
    try up(c.x, c.y);
    try expect(!(try get("n/more")).enabled);
    try click("n/less");
    try equal(@as(f64, 8), Numbers.v[1]);
}

// ── Text ────────────────────────────────────────────────────────────────────

const Text = struct {
    var one: w.EditBuf(64) = .{};
    var secret: w.EditBuf(64) = .{};
    var area: w.EditBuf(4096) = .{};
    var short: w.EditBuf(64) = .{};
    var fixed: w.EditBuf(64) = .{};
    var submitted: u32 = 0;
    var newline_submits = true;

    fn draw(ui: *Ui) void {
        if (ui.textField(at(0), "one", one.ref(), .{ .name = "One" }).submitted) submitted += 1;
        _ = ui.textField(at(1), "secret", secret.ref(), .{ .name = "Secret", .password = true });
        _ = ui.textField(at(2), "short", short.ref(), .{ .name = "Short", .max = 5 });
        _ = ui.textField(at(3), "fixed", fixed.ref(), .{ .name = "Fixed", .read_only = true });
        const o = @import("edit.sig").EditOptions{ .name = "Area", .enter_submits = newline_submits, .min_lines = 2, .max_lines = 4 };
        if (ui.textArea(Rect.init(20, 200, 300, ui.textAreaHeight(300, area.ref(), o)), "area", area.ref(), o).submitted) submitted += 1;
    }
    fn reset() !void {
        one.clear();
        secret.clear();
        area.clear();
        short.clear();
        _ = fixed.set("cannot change");
        submitted = 0;
        newline_submits = true;
        try start(draw);
    }
};

test "typing, selecting, words, undo and redo, clipboard" {
    try Text.reset();
    try click("one/text");
    try expect(Rig.out.cursor == .text);
    try expect(Rig.out.ime != null);
    for ([_][]const u8{ "h", "e", "l", "l", "o" }) |c| try typed(c);
    try send(&.{ .{ .key_down = .{ .key = .space } }, .{ .text = " " } });
    try typed("world");
    try string("hello world", Text.one.text());
    try string("hello world", (try get("one/text")).value);
    try keyWith(.{ .ctrl = true, .shift = true }, .left);
    try keyWith(ctrl, .x);
    try string("hello ", Text.one.text());
    try string("world", Rig.clip[0..Rig.clip_len]);
    try key(.home);
    try send(&.{.{ .paste = "world\nand " }}); // (one line)
    try expect(std.mem.indexOfScalar(u8, Text.one.text(), '\n') == null);
    try keyWith(ctrl, .z);
    try string("hello ", Text.one.text());
    try keyWith(ctrl, .z);
    try string("hello world", Text.one.text());
    try keyWith(ctrl, .y);
    try string("hello ", Text.one.text());
    try keyWith(.{ .ctrl = true, .shift = true }, .z);
    try expect(Text.one.text().len > 10);
    try keyWith(ctrl, .a);
    try keyWith(ctrl, .c);
    try string(Text.one.text(), Rig.clip[0..Rig.clip_len]);
    try key(.delete);
    try string("", Text.one.text());
    // Enter submits; Space in a field is a letter, not a click.
    try typed("x y");
    try key(.enter);
    try equal(@as(u32, 1), Text.submitted);
    try string("x y", Text.one.text());
}

test "selecting with the mouse: drag, double and triple click, Shift" {
    try Text.reset();
    _ = Text.one.set("some words here");
    try send(&.{});
    const r = (try get("one/text")).rect;
    const y = r.y + r.h / 2;
    try down(r.x + 11, y);
    try moveTo(r.right() + 50, y);
    try up(r.right() + 50, y);
    try string("some words here", Text.one.ref().selected());
    try clickAt(r.x + 60, y, .{ .clicks = 2 });
    try string("words", std.mem.trim(u8, Text.one.ref().selected(), " "));
    try clickAt(r.x + 60, y, .{ .clicks = 3 });
    try string("some words here", Text.one.ref().selected());
    try clickAt(r.x + 11, y, .{});
    try clickAt(r.right() - 20, y, .{ .mods = shift });
    try string("some words here", Text.one.ref().selected());
    // Its menu cuts, with the keyboard as well.
    try keyWith(shift, .f10);
    try expect(role(.menu) != null);
    for (Rig.ui.elements()) |e| if (std.mem.eql(u8, e.label, "Cut")) {
        try clickAt(e.rect.x + 20, e.rect.y + 5, .{});
        break;
    };
    try string("", Text.one.text());
    try string("some words here", Rig.clip[0..Rig.clip_len]);
    try expect(role(.menu) == null);
    try focused("one/text");
}

test "an input method composes in place, and only its result is kept" {
    try Text.reset();
    _ = Text.one.set("ab");
    try click("one/text");
    try key(.home);
    try key(.right);
    try send(&.{.{ .ime_preedit = .{ .text = "にほ", .cursor = 6 } }});
    try string("ab", Text.one.text());
    const before = Rig.out.ime.?.x;
    try send(&.{.{ .ime_preedit = .{ .text = "にほんご", .cursor = 12 } }});
    try string("ab", Text.one.text());
    try expect(Rig.out.ime.?.x > before);
    try send(&.{ .{ .ime_preedit = .{ .text = "" } }, .{ .ime_commit = "日本語" } });
    try string("a日本語b", Text.one.text());
    try keyWith(ctrl, .z);
    try string("ab", Text.one.text());
    // Leaving in the middle of a composition leaves nothing behind.
    try send(&.{.{ .ime_preedit = .{ .text = "x" } }});
    try click("short/text");
    try string("ab", Text.one.text());
    try string("", Text.short.text());
}

test "right-to-left text: arrows go the way they point" {
    try Text.reset();
    _ = Text.one.set("שלום");
    try click("one/text");
    try key(.home);
    try equal(@as(usize, 0), Text.one.st.caret);
    const x0 = Rig.out.ime.?.x;
    try key(.left);
    try equal(@as(usize, 2), Text.one.st.caret);
    try expect(Rig.out.ime.?.x < x0);
    try key(.right);
    try equal(@as(usize, 0), Text.one.st.caret);
    try key(.end);
    try typed("!");
    try string("שלום!", Text.one.text());
    // The line starts at the right edge.
    try expect(x0 > 250);
}

test "a password shows only when asked and never leaves" {
    try Text.reset();
    try click("secret/text");
    try typed("pa55 wörd");
    for (Rig.ui.elements()) |e| {
        try expect(std.mem.indexOf(u8, e.value, "pa55") == null);
        try expect(std.mem.indexOf(u8, e.label, "pa55") == null);
    }
    try keyWith(ctrl, .a);
    try keyWith(ctrl, .c);
    try equal(@as(usize, 0), Rig.clip_len);
    try keyWith(ctrl, .x);
    try equal(@as(usize, 0), Rig.clip_len);
    try string("pa55 wörd", Text.secret.text());
    try click("secret/reveal");
    try string("pa55 wörd", (try get("secret/text")).value);
    try focused("secret/text");
}

test "too long: counted and refused aloud, never cut" {
    try Text.reset();
    try click("short/text");
    try typed("abcdefg");
    try string("abcdefg", Text.short.text());
    try string("2 characters too long", (try get("short/text")).note);
    // More than the buffer holds: nothing of it goes in.
    try click("one/text");
    try typed("keep");
    try send(&.{.{ .paste = "0123456789" ** 7 }});
    try string("keep", Text.one.text());
    try expect((try get("one/text")).note.len > 0);
    try typed("!");
    try string("", (try get("one/text")).note);
    try click("fixed/text");
    try typed("no");
    try key(.backspace);
    try string("cannot change", Text.fixed.text());
    try keyWith(ctrl, .a);
    try keyWith(ctrl, .c);
    try string("cannot change", Rig.clip[0..Rig.clip_len]);
}

test "a text area grows with its lines, up to its most, then scrolls" {
    try Text.reset();
    try click("area/text");
    const h0 = (try get("area/text")).rect.h;
    try typed("one");
    try keyWith(shift, .enter);
    try keyWith(shift, .enter);
    try typed("three");
    try string("one\n\nthree", Text.area.text());
    const h3 = (try get("area/text")).rect.h;
    try expect(h3 > h0);
    for (0..6) |_| try keyWith(shift, .enter);
    const h9 = (try get("area/text")).rect.h;
    try expect(h9 > h3 and h9 < h0 * 2.5);
    try expect(Text.area.st.scroll.y > 0);
    try key(.enter);
    try equal(@as(u32, 1), Text.submitted);
    Text.newline_submits = false;
    try key(.enter);
    try equal(@as(u32, 1), Text.submitted);
    try keyWith(ctrl, .enter);
    try equal(@as(u32, 2), Text.submitted);
    // Up and Down keep their column over a short line.
    _ = Text.area.set("long line\nab\nlong line");
    try key(.end);
    try keyWith(ctrl, .home);
    for (0..7) |_| try key(.right);
    try key(.down);
    try equal(@as(usize, 12), Text.area.st.caret);
    try key(.down);
    try equal(@as(usize, 20), Text.area.st.caret);
    try key(.up);
    try key(.up);
    try equal(@as(usize, 7), Text.area.st.caret);
}

const Long = struct {
    var buf: w.EditBuf(200_000) = .{};
    var line: w.EditBuf(20_000) = .{};
    var choice = [1]w.Choice{.{ .label = "" }};
    var none: usize = 0;
    fn draw(ui: *Ui) void {
        _ = ui.textArea(Rect.init(20, 20, 400, 300), "area", buf.ref(), .{ .name = "Area" });
        _ = ui.textField(Rect.init(20, 340, 400, 34), "line", line.ref(), .{ .name = "Line" });
        _ = ui.button(Rect.init(20, 380, 100, 34), "b", line.text(), .{});
        choice[0].label = line.text();
        _ = ui.select(Rect.init(130, 380, 100, 34), "s", &choice, &none, .{ .name = "Long" });
    }
};

test "very long text: 150,000 characters are edited in the middle" {
    Long.buf.clear();
    Long.line.clear();
    try start(Long.draw);
    try click("area/text");
    const chunk = "Many words in a paragraph that goes on. " ** 250;
    for (0..15) |_| try send(&.{.{ .paste = chunk }});
    try equal(@as(usize, 150_000), Long.buf.text().len);
    try keyWith(ctrl, .home);
    for (0..5) |_| try key(.page_down);
    try typed("HERE");
    try expect(std.mem.indexOf(u8, Long.buf.text(), "HERE").? > 100);
    try keyWith(ctrl, .end);
    try key(.backspace);
    try equal(@as(usize, 150_003), Long.buf.text().len);
    // One line of 10,000 characters in a field, on a button, in a list.
    try click("line/text");
    try send(&.{.{ .paste = chunk }});
    try key(.end);
    try expect(Rig.out.ime.?.x < 421);
    try key(.home);
    try expect(Rig.out.ime.?.x < 40);
    try click("s/box");
    try expect(role(.option) != null);
}

// ── Choosing ────────────────────────────────────────────────────────────────

const Choose = struct {
    const list = [_]w.Choice{ .{ .label = "Apple" }, .{ .label = "Banana" }, .{ .label = "Blueberry", .disabled = "Out of season" }, .{ .label = "Cherry", .detail = "sour" }, .{ .label = "Sweet cherry" } };
    var value: usize = 0;
    var combo: w.Combo = .{};
    var found: ?usize = null;
    var many: w.Combo = .{};
    var set: [5]bool = @splat(false);
    var nothing: usize = 0;
    var below: u32 = 0;
    fn draw(ui: *Ui) void {
        _ = ui.select(at(0), "one", &list, &value, .{ .name = "Fruit" });
        _ = ui.combobox(at(1), "combo", &combo, &list, &found, .{ .name = "Search fruit" });
        _ = ui.multiSelect(Rect.init(20, 100, 300, ui.multiSelectHeight(300, &list, &set)), "many", &many, &list, &set, .{ .name = "Fruits" });
        _ = ui.select(Rect.init(340, 20, 200, 34), "none", &.{}, &nothing, .{ .name = "Empty" });
        if (ui.button(Rect.init(20, 400, 100, 34), "below", "Below", .{})) below += 1;
    }
    fn reset() !void {
        value = 0;
        combo = .{};
        found = null;
        many = .{};
        set = @splat(false);
        below = 0;
        try start(draw);
    }
};

test "a select: by mouse, keys, first letters; Escape and a click beside it" {
    try Choose.reset();
    try click("one/box");
    try equal(@as(?bool, true), (try get("one/box")).expanded);
    try click("one/options/1");
    try equal(@as(usize, 1), Choose.value);
    try expect(role(.option) == null);
    try focused("one/box");
    // Keys only.
    try key(.enter);
    try key(.end);
    try key(.enter);
    try equal(@as(usize, 4), Choose.value);
    try focused("one/box");
    try key(.space);
    try typed("b");
    try key(.enter);
    try equal(@as(usize, 1), Choose.value);
    // What is off cannot be chosen.
    try key(.down);
    try key(.down);
    try key(.enter);
    try equal(@as(usize, 1), Choose.value);
    try expect(role(.option) != null);
    try key(.escape);
    try expect(role(.option) == null);
    try focused("one/box");
    // Open again, and click a button beside it: it closes and the button acts.
    try click("one/box");
    try click("below");
    try expect(role(.option) == null);
    try equal(@as(u32, 1), Choose.below);
    // Its own box closes it.
    try click("one/box");
    try click("one/box");
    try expect(role(.option) == null);
    try click("none/box");
    for (Rig.ui.elements()) |e| {
        if (std.mem.eql(u8, e.label, "Nothing to choose from")) break;
    } else return error.NotFound;
    // Straight from one open list into another.
    try click("one/box");
    try expect(role(.option) != null);
}

test "a combobox finds by typing; leaving it forgets what was not chosen" {
    try Choose.reset();
    try click("combo/field/text");
    try typed("cher");
    var n: usize = 0;
    for (Rig.ui.elements()) |e| n += @intFromBool(e.role == .option);
    try equal(@as(usize, 2), n);
    try focused("combo/field/text");
    try key(.down);
    try key(.enter);
    try equal(@as(?usize, 4), Choose.found);
    try string("Sweet cherry", Choose.combo.query.text());
    try keyWith(ctrl, .a);
    try typed("zzz");
    try expect(role(.option) == null);
    try key(.enter);
    try equal(@as(?usize, 4), Choose.found);
    // Escape closes the list and brings the chosen one back; the field stays.
    try key(.escape);
    try string("Sweet cherry", Choose.combo.query.text());
    try focused("combo/field/text");
    try typed("x");
    try key(.tab);
    try string("Sweet cherry", Choose.combo.query.text());
    try click("combo/field/clear");
    try equal(@as(?usize, null), Choose.found);
    try string("", Choose.combo.query.text());
    // Words match in any order, in the detail too.
    try click("combo/field/text");
    try typed("sour che");
    try click("combo/options/0");
    try equal(@as(?usize, 3), Choose.found);
}

test "several choices as chips: add by typing, take off by cross and Backspace" {
    try Choose.reset();
    try click("many/field/text");
    try typed("ban");
    try key(.enter);
    try expect(Choose.set[1]);
    try string("", Choose.many.query.text());
    try typed("app");
    try key(.enter);
    try expect(Choose.set[0]);
    try equal(@as(?bool, true), (try get("many/options/0")).checked);
    try key(.backspace);
    try expect(!Choose.set[1] and Choose.set[0]);
    try typed("zz");
    try key(.escape);
    try string("", Choose.many.query.text());
    try click("many/chip-0");
    try expect(!Choose.set[0]);
}

// ── What opens above the page ───────────────────────────────────────────────

const Over = struct {
    var picked: ?u32 = null;
    var context: ?u32 = null;
    var open = false;
    var ask = false;
    var side = false;
    var answer: w.Answer = .waiting;
    var name: w.EditBuf(64) = .{};
    var toasts: w.Toasts = .{};
    var tag: ?u32 = null;
    var under: u32 = 0;
    fn draw(ui: *Ui) void {
        if (ui.menuButton(at(0), "file", "File", &G.menu_items, .{})) |x| picked = x;
        const row = ui.selectable(at(1), "row", "A row", .{});
        if (ui.contextMenu(row, "row-menu", &G.menu_items)) |x| context = x;
        if (ui.button(at(2), "open", "Open", .{})) open = true;
        if (ui.button(at(3), "ask", "Ask", .{})) ask = true;
        if (ui.button(Rect.init(260, 230, 80, 34), "under", "Under", .{})) under += 1;
        if (ui.dialog("dialog", &open, .{ .title = "Rename", .width = 360, .height = 220 })) |d| {
            defer d.end();
            _ = ui.textField(Rect.init(d.body.x, d.body.y, d.body.w, 34), "name", name.ref(), .{ .name = "Name" });
            if (ui.button(Rect.init(d.footer.x, d.footer.y, 90, 34), "more", "Delete", .{ .kind = .danger })) ask = true;
            if (ui.button(Rect.init(d.footer.x + 100, d.footer.y, 90, 34), "save", "Save", .{ .kind = .primary })) open = false;
        }
        const a = ui.confirm("confirm", &ask, .{ .title = "Sure?", .text = "It is gone afterwards.", .danger = true, .action = "Delete" });
        if (a != .waiting) answer = a;
        if (ui.toasts("toasts", &toasts)) |x| tag = x;
    }
    fn reset() !void {
        picked = null;
        context = null;
        open = false;
        ask = false;
        answer = .waiting;
        name.clear();
        toasts = .{};
        tag = null;
        under = 0;
        try start(draw);
    }
};

/// A menu item that opens a question.
const FromMenu = struct {
    var ask = false;
    fn draw(ui: *Ui) void {
        if (ui.menuButton(at(0), "file", "File", &.{ .{ .id = 1, .label = "Rename" }, .{ .id = 2, .label = "Delete" } }, .{})) |_| ask = true;
        _ = ui.confirm("confirm", &ask, .{ .title = "Sure?", .text = "It is gone afterwards.", .danger = true, .action = "Delete" });
    }
};
test "a dialog opened from a menu takes the keyboard" {
    FromMenu.ask = false;
    try start(FromMenu.draw);
    try click("file/button");
    try key(.down);
    try key(.enter);
    try expect(FromMenu.ask and role(.menu) == null);
    try expect(!(try get("file/button")).focused);
    // Enter answers the question and does not open the menu below it.
    try key(.enter);
    try expect(!FromMenu.ask and role(.menu) == null);
}

/// A page that shows what a yes led to. It is drawn before the question, and
/// the answer of another thread comes in the frame right after the yes.
const AfterYes = struct {
    var ask = true;
    var arrived = false;
    var made = false;
    fn draw(ui: *Ui) void {
        if (arrived) made = true;
        arrived = false;
        if (ui.dialog("made", &made, .{ .title = "Your new key", .width = 300, .height = 200, .outside = false })) |d| {
            defer d.end();
            ui.label(d.body, "Shown once", .{});
        }
        if (ui.confirm("confirm", &ask, .{ .title = "Replace it?", .text = "The old one stops working.", .danger = true, .action = "Replace" }) == .yes) arrived = true;
    }
};
test "a dialog that opens as a question closes stays open" {
    AfterYes.ask = true;
    AfterYes.arrived = false;
    AfterYes.made = false;
    try start(AfterYes.draw);
    try click("confirm/yes");
    for (0..5) |_| try send(&.{});
    try expect(!AfterYes.ask and AfterYes.made);
    _ = try get("made/close");
    try key(.escape);
    try send(&.{});
    try expect(!AfterYes.made and role(.dialog) == null);
}

test "a menu by mouse, with submenus that follow the pointer" {
    try Over.reset();
    try click("file/button");
    try moveTo(60, (try get("file/menu/2")).rect.y + 10);
    const sub = (try get("file/menu/2/1")).rect;
    try clickAt(sub.x + 20, sub.y + 10, .{});
    try equal(@as(?u32, 32), Over.picked);
    try expect(role(.menu) == null);
    // Something that is off does nothing and leaves the menu open.
    Over.picked = null;
    try click("file/button");
    try click("file/menu/5");
    try expect(Over.picked == null and role(.menu) != null);
    try clickAt(550, 450, .{});
    try expect(role(.menu) == null);
    try clickAt(60, 70, .{ .right = true });
    try click("row-menu/7");
    try equal(@as(?u32, 6), Over.context);
}

test "a menu by keyboard alone" {
    try Over.reset();
    try key(.tab);
    try key(.enter);
    try focused("file/menu/0");
    try key(.up); // round to the last
    try focused("file/menu/7");
    try key(.home);
    try key(.down);
    try key(.down);
    try key(.right);
    try focused("file/menu/2/0");
    try key(.left);
    try focused("file/menu/2");
    try key(.enter);
    try key(.end);
    try key(.right);
    try focused("file/menu/2/2/0");
    try key(.enter);
    try equal(@as(?u32, 331), Over.picked);
    try focused("file/button");
    try key(.tab);
    try keyWith(shift, .f10);
    try key(.escape);
    try expect(role(.menu) == null);
    try focused("row");
}

test "a dialog keeps the keyboard, blocks the page, and gives the focus back" {
    try Over.reset();
    for (0..3) |_| try key(.tab);
    try focused("open");
    try key(.enter);
    try focused("dialog/name/text");
    try typed("new");
    const order = [_][]const u8{ "dialog/more", "dialog/save", "dialog/close", "dialog/name/text" };
    for (order) |p| {
        try key(.tab);
        try focused(p);
    }
    // The page below gets neither clicks nor shortcuts.
    const under = (try get("under")).rect;
    try clickAt(under.x + 5, under.y + 5, .{});
    try equal(@as(u32, 0), Over.under);
    try expect(Over.open);
    // A question over the dialog: Cancel has the keyboard. Escape says no.
    try click("dialog/more");
    try focused("confirm/no");
    try key(.escape);
    try equal(w.Answer.no, Over.answer);
    try expect(Over.open and !Over.ask);
    try focused("dialog/more");
    try key(.enter);
    try key(.tab);
    try key(.enter);
    try equal(w.Answer.yes, Over.answer);
    try key(.escape);
    try expect(!Over.open);
    try focused("open");
    try string("new", Over.name.text());
    // A click beside it closes it, and does nothing else.
    try key(.enter);
    try clickAt(30, 30, .{});
    try expect(!Over.open and role(.menu) == null);
    // The application can close it too.
    Over.open = true;
    try send(&.{});
    try expect(role(.dialog) != null);
    Over.open = false;
    try send(&.{});
    try expect(role(.dialog) == null);
}

test "toasts come, act, and go; time stops under the pointer" {
    try Over.reset();
    try Over.toasts.push(Rig.now, "Saved.", .{ .tone = .good });
    try Over.toasts.push(Rig.now, "It stopped.", .{ .tone = .bad, .action = "Again", .tag = 7 });
    try send(&.{});
    try equal(@as(usize, 2), Over.toasts.n);
    try wait(4100);
    try equal(@as(usize, 1), Over.toasts.n);
    try click("toasts/2/action");
    try equal(@as(?u32, 7), Over.tag);
    try equal(@as(usize, 0), Over.toasts.n);
    try Over.toasts.push(Rig.now, "Look at me.", .{});
    try send(&.{});
    const there = try center("toasts/3/close");
    try moveTo(there.x - 30, there.y);
    for (0..10) |_| try wait(1000);
    try equal(@as(usize, 1), Over.toasts.n);
    try moveTo(10, 10);
    try wait(2000);
    try equal(@as(usize, 0), Over.toasts.n);
    try testing.expectError(error.TooLong, Over.toasts.push(0, "x" ** 241, .{}));
    for (0..9) |_| try Over.toasts.push(0, "many", .{});
    try equal(@as(usize, w.Toasts.MAX), Over.toasts.n);
}

// ── Lists, tables, trees ────────────────────────────────────────────────────

const Lists = struct {
    var current: usize = 0;
    var scroll: w.ScrollState = .{};
    var heights: w.RowHeights(100_000) = undefined;
    var tall: w.ScrollState = .{};
    var activated: ?usize = null;
    var drawn: usize = 0;
    var top: usize = 0;
    var inner: w.ScrollState = .{};
    var outer: w.ScrollState = .{};
    fn draw(ui: *Ui) void {
        drawn = 0;
        var l = ui.virtualList(Rect.init(0, 0, 250, 300), "rows", .{ .count = 100_000, .row = 30, .current = &current, .state = &scroll, .name = "Rows" });
        while (l.next()) |r| {
            if (drawn == 0) top = r.index;
            drawn += 1;
            ui.label(r.rect, ui.print("{d}", .{r.index}), .{});
        }
        if (l.activated) |x| activated = x;
        l.end();
        var v = ui.virtualList(Rect.init(260, 0, 250, 300), "tall", .{ .heights = heights.ref(), .state = &tall, .follow = true });
        while (v.next()) |r| {
            const h: f32 = @floatFromInt(20 + (r.index * 7) % 90);
            v.measured(r.index, h);
        }
        v.end();
        var a = ui.scroll(Rect.init(0, 320, 300, 150), "outer", .{ .state = &outer });
        var b = ui.scroll(Rect.init(a.content.x, a.content.y, 200, 100), "inner", .{ .state = &inner });
        b.end(180);
        a.end(400);
    }
};

test "100,000 rows: only those that show are drawn; keys, wheel, bar" {
    Lists.current = 0;
    Lists.scroll = .{};
    Lists.tall = .{};
    try expect(Lists.heights.reset(100_000, 40));
    try start(Lists.draw);
    try expect(Lists.drawn <= 12);
    try clickAt(50, 45, .{});
    try equal(@as(usize, 1), Lists.current);
    try key(.end);
    try equal(@as(usize, 99_999), Lists.current);
    try wait(500);
    try equal(@as(usize, 99_990), Lists.top);
    try key(.page_up);
    try expect(Lists.current < 99_995);
    try key(.home);
    try wait(500);
    try equal(@as(usize, 0), Lists.top);
    try send(&.{.{ .wheel = .{ .x = 50, .y = 50, .dy = -2 } }});
    try wait(500);
    try expect(Lists.scroll.y > 60);
    try key(.enter);
    try equal(@as(?usize, 0), Lists.activated);
    // The bar goes everywhere in one drag.
    for (Rig.ui.elements()) |e| {
        if (e.role != .scrollbar or !std.mem.startsWith(u8, e.path, "rows/")) continue;
        const x = e.rect.x + e.rect.w / 2;
        try down(x, @floatCast(e.rect.y + 5 + Lists.scroll.y / Lists.scroll.content_h * 300));
        try moveTo(x, 900);
        try up(x, 900);
        break;
    } else return error.NotFound;
    try expect(Lists.scroll.atEnd());
}

test "rows of measured heights stay put, and a followed list stays at its end" {
    try expect(Lists.heights.reset(1000, 40));
    Lists.tall = .{};
    try start(Lists.draw);
    Lists.tall.toEnd();
    try wait(500);
    try wait(500);
    try expect(Lists.tall.atEnd());
    try expect(Lists.heights.resize(1010));
    try wait(500);
    try wait(500);
    try expect(Lists.tall.atEnd());
    // Going up, rows measured above do not move what is seen.
    for (0..20) |_| {
        try send(&.{.{ .wheel = .{ .x = 300, .y = 50, .dy = 1 } }});
        try wait(300);
    }
    try expect(!Lists.tall.atEnd());
}

test "the wheel goes to the innermost area that can still move" {
    Lists.inner = .{};
    Lists.outer = .{};
    try start(Lists.draw);
    const wheel = [_]Event{.{ .wheel = .{ .x = 50, .y = 360, .dy = -1 } }};
    try send(&wheel);
    try wait(500);
    try expect(Lists.inner.y > 0);
    try equal(@as(f64, 0), Lists.outer.y);
    try send(&wheel);
    try wait(500);
    try send(&wheel);
    try wait(500);
    try expect(Lists.inner.atEnd() and Lists.outer.y > 0);
}

const Grid = struct {
    var st: w.TableState = .{};
    var set: [50]bool = @splat(false);
    var result: @import("table.sig").TableResult = .{};
    var sorted: u32 = 0;
    var activated: ?usize = null;
    var open: [G.nodes.len]bool = @splat(true);
    var node: usize = 0;
    const columns = [_]w.Column{ .{ .title = "Name", .share = 1, .sort = true }, .{ .title = "Size", .width = 90, .sort = true }, .{ .title = "Note", .width = 100 } };
    fn draw(ui: *Ui) void {
        var t = ui.table(Rect.init(0, 0, 380, 300), "t", &st, .{ .columns = &columns, .rows = 50, .selected = &set });
        while (t.next()) |r| t.text(0, ui.print("row {d}", .{r.index}), .{});
        result = t.end();
        if (result.sorted) sorted += 1;
        if (result.activated) |x| activated = x;
        _ = ui.tree(Rect.init(390, 0, 200, 300), "tree", &G.nodes, &open, &node, .{});
    }
    fn count() usize {
        var n: usize = 0;
        for (set) |x| n += @intFromBool(x);
        return n;
    }
};

test "a table sorts, resizes, and selects like a file manager" {
    Grid.st = .{};
    Grid.set = @splat(false);
    Grid.sorted = 0;
    try start(Grid.draw);
    try click("t/head-0");
    try expect(Grid.st.sort == 0 and !Grid.st.descending);
    try key(.enter);
    try expect(Grid.st.descending);
    try string("descending", (try get("t/head-0")).value);
    try click("t/head-2"); // cannot be sorted
    try equal(@as(u32, 2), Grid.sorted);
    const g = try center("t/grip-1");
    const was = (try get("t/head-1")).rect.w;
    try down(g.x, g.y);
    try moveTo(g.x + 60, g.y);
    try up(g.x + 60, g.y);
    try testing.expectApproxEqAbs(was + 60, (try get("t/head-1")).rect.w, 0.6);
    try click("t/body/1");
    const c = try center("t/body/4");
    try clickAt(c.x, c.y, .{ .mods = shift });
    try equal(@as(usize, 4), Grid.count());
    const d = try center("t/body/6");
    try clickAt(d.x, d.y, .{ .mods = ctrl });
    try equal(@as(usize, 5), Grid.count());
    try key(.down);
    try equal(@as(usize, 1), Grid.count());
    try expect(Grid.set[7]);
    try keyWith(shift, .down);
    try keyWith(shift, .down);
    try equal(@as(usize, 3), Grid.count());
    try keyWith(ctrl, .a);
    try equal(@as(usize, 50), Grid.count());
    try key(.enter);
    try equal(@as(?usize, 9), Grid.activated);
}

test "a tree opens, closes and is walked with the arrows" {
    Grid.open = @splat(true);
    Grid.node = 0;
    try start(Grid.draw);
    try click("tree/0");
    try key(.down);
    try key(.down);
    try equal(@as(usize, 2), Grid.node);
    try key(.left); // to its folder
    try equal(@as(usize, 1), Grid.node);
    try key(.left); // closes it
    try expect(!Grid.open[1]);
    try expect(Rig.ui.find("tree/2") == null);
    try equal(@as(?bool, false), (try get("tree/1")).expanded);
    try key(.down);
    try equal(@as(usize, 4), Grid.node);
    try key(.up);
    try key(.right);
    try expect(Grid.open[1]);
    try key(.right);
    try equal(@as(usize, 2), Grid.node);
    const r = (try get("tree/4")).rect;
    try clickAt(r.x + 6 + 16 + 8, r.y + r.h / 2, .{});
    try expect(!Grid.open[4]);
}

// ── Dragging ────────────────────────────────────────────────────────────────

const Drag = struct {
    var order: [4]u8 = .{ 0, 1, 2, 3 };
    var got: ?u64 = null;
    var clicked: u32 = 0;
    var files: usize = 0;
    var browse = false;
    var size: f32 = 200;
    fn draw(ui: *Ui) void {
        var r = ui.reorder(Rect.init(20, 20, 200, 160), "steps", 4, 34, 6);
        while (r.next()) |row| r.handle(Rect.init(row.rect.x, row.rect.y, 34, 34), ui.print("step {d}", .{order[row.index]}));
        if (r.end()) |m| m.apply(u8, &order);
        const chat = ui.selectable(Rect.init(300, 20, 200, 34), "chat", "A chat", .{});
        _ = ui.dragSource(chat, 1, 42, "A chat");
        if (chat.clicked) clicked += 1;
        if (ui.dropTarget(Rect.init(300, 100, 200, 60), 1).payload) |x| got = x;
        if (ui.dropTarget(Rect.init(300, 170, 200, 60), 2).payload) |x| got = x + 1000;
        const z = ui.dropZone(Rect.init(20, 250, 200, 100), "zone", .{});
        if (z.files) |f| files += f.len;
        if (z.browse) browse = true;
        const two = ui.split(Rect.init(300, 250, 280, 200), "split", &size, .{ .min_first = 60, .min_second = 60, .usual = 140 });
        ui.panel(two[0], .{});
    }
};

test "rows are put in another order by dragging, and with Alt and the arrows" {
    Drag.order = .{ 0, 1, 2, 3 };
    try start(Drag.draw);
    const a = try center("steps/handle-0");
    try down(a.x, a.y);
    try moveTo(a.x, a.y + 60);
    try moveTo(a.x, a.y + 85);
    try equal([4]u8{ 0, 1, 2, 3 }, Drag.order);
    try up(a.x, a.y + 85);
    try equal([4]u8{ 1, 2, 0, 3 }, Drag.order);
    // Escape puts it back.
    try down(a.x, a.y);
    try moveTo(a.x, a.y + 85);
    try key(.escape);
    try up(a.x, a.y + 85);
    try equal([4]u8{ 1, 2, 0, 3 }, Drag.order);
    try click("steps/handle-0");
    try keyWith(alt, .down);
    try equal([4]u8{ 2, 1, 0, 3 }, Drag.order);
    try focused("steps/handle-1");
    try keyWith(alt, .down);
    try keyWith(alt, .down);
    try keyWith(alt, .down);
    try equal([4]u8{ 2, 0, 3, 1 }, Drag.order);
}

test "a thing is dropped on what takes it, and only there" {
    Drag.got = null;
    Drag.clicked = 0;
    Drag.files = 0;
    Drag.browse = false;
    try start(Drag.draw);
    try down(400, 37);
    try moveTo(400, 80);
    try moveTo(400, 130);
    try up(400, 130);
    try equal(@as(?u64, 42), Drag.got);
    Drag.got = null;
    try down(400, 37);
    try moveTo(400, 200); // another kind
    try up(400, 200);
    try expect(Drag.got == null);
    try down(400, 37);
    try moveTo(400, 130);
    try key(.escape);
    try up(400, 130);
    try expect(Drag.got == null);
    // Let go where it started: a drag, no click.
    try down(400, 37);
    try moveTo(420, 45);
    try up(400, 37);
    try equal(@as(u32, 0), Drag.clicked);
    try click("chat");
    try equal(@as(u32, 1), Drag.clicked);
    const names = [_][]const u8{ "a.txt", "b.pdf" };
    try send(&.{.{ .drop = .{ .x = 100, .y = 300, .files = &names } }});
    try equal(@as(usize, 2), Drag.files);
    try send(&.{.{ .drop = .{ .x = 500, .y = 10, .files = &names } }});
    try equal(@as(usize, 2), Drag.files);
    try click("zone");
    try expect(Drag.browse);
}

test "panes are resized within their limits, by mouse and keys" {
    Drag.size = 200;
    try start(Drag.draw);
    const h = (try first(.splitter)).rect;
    try down(h.x + h.w / 2, h.y + 50);
    try expect(Rig.out.cursor == .resize_h);
    try moveTo(310, 300);
    try up(310, 300);
    try equal(@as(f32, 60), Drag.size);
    for (0..2) |_| try keyWith(shift, .tab);
    for (0..4) |_| {
        const e = (try first(.splitter));
        if (e.focused) break;
        try key(.tab);
    }
    try key(.right);
    try expect(Drag.size > 60);
}

// ── Pickers, pictures, charts ───────────────────────────────────────────────

const Pick = struct {
    var date: ?w.DateTime = null;
    var color: w.Color = canvas.rgb(0xFF0000);
    var st: w.ColorState = .{};
    var view: w.ImageView = .{};
    var chart: w.ChartState = .{};
    var values: [100_000]f32 = undefined;
    fn draw(ui: *Ui) void {
        _ = ui.datePicker(at(0), "date", &date, .{ .time = true, .today = .{ .year = 2026, .month = 12, .day = 25 }, .max = .{ .year = 2027, .month = 1, .day = 31 } });
        _ = ui.colorPicker(Rect.init(20, 70, 230, 210), "color", &st, &color, .{});
        _ = ui.imageView(Rect.init(260, 70, 300, 200), "view", &view, .none, 1000, 500, .{});
        ui.chart(Rect.init(20, 290, 560, 200), "chart", "Loss", &chart, &.{ .{ .name = "a", .values = &values }, .{ .name = "b", .values = values[0..50] } }, .{});
    }
};

test "a date by keyboard alone, a time by typing" {
    Pick.date = null;
    for (&Pick.values, 0..) |*v, i| v.* = @floatFromInt(i % 97);
    try start(Pick.draw);
    try key(.tab);
    try key(.enter);
    try expect(role(.popover) != null);
    for (0..6) |_| {
        if ((try get("date/calendar/days")).focused) break;
        try key(.tab);
    }
    try key(.right);
    try key(.down);
    try key(.enter);
    try expect(Pick.date.?.sameDay(.{ .year = 2027, .month = 1, .day = 2 }));
    // Beyond the last possible day: not taken.
    try key(.page_down);
    try key(.enter);
    try expect(Pick.date.?.sameDay(.{ .year = 2027, .month = 1, .day = 2 }));
    try click("date/calendar/hour/text");
    try typed("17");
    try equal(@as(u8, 17), Pick.date.?.hour);
    try key(.escape);
    try expect(role(.popover) == null);
    try string("2 Jan 2027, 17:00", (try get("date/box")).value);
}

test "a colour by its square, its hue and its number" {
    Pick.color = canvas.rgb(0xFF0000);
    Pick.st = .{};
    try start(Pick.draw);
    const r = (try get("color/area")).rect;
    try clickAt(r.x + 1, r.bottom() - 1, .{});
    for (Pick.color[0..3]) |c| try expect(c < 0.02);
    try clickAt(r.right() - 1, r.y + 1, .{});
    try expect(Pick.color[0] > 0.98 and Pick.color[1] < 0.02);
    try click("color/hue");
    try expect(Pick.color[1] > 0.95 and Pick.color[2] > 0.95);
    try click("color/hex/text");
    try typed("#9E63FF");
    try equal(canvas.rgb(0x9E63FF), Pick.color);
    try keyWith(ctrl, .a);
    try typed("#zz");
    try equal(canvas.rgb(0x9E63FF), Pick.color);
    try expect((try get("color/hex/text")).note.len > 0);
}

test "a picture zooms at the pointer and cannot be lost" {
    Pick.view = .{};
    try start(Pick.draw);
    try send(&.{.{ .wheel = .{ .x = 300, .y = 100, .dy = 3 } }});
    try expect(Pick.view.zoom > 0.4 and Pick.view.x < 0);
    try down(400, 150);
    try moveTo(9000, 9000);
    try up(9000, 9000);
    try expect(Pick.view.x > -500 and Pick.view.y > -250);
    try click("view/fit");
    try equal(@as(f32, 0), Pick.view.zoom);
    try click("view/in");
    try expect(Pick.view.zoom > 0.3);
}

test "a chart of 100,000 points stays small, reads out and zooms" {
    Pick.chart = .{};
    try start(Pick.draw);
    try expect(Rig.cmds < 6000);
    const e = (try get("chart/plot")).rect;
    try down(e.x + e.w * 0.25, e.y + 40);
    try moveTo(e.x + e.w * 0.5, e.y + 40);
    try up(e.x + e.w * 0.5, e.y + 40);
    try expect(Pick.chart.zoomed());
    try testing.expectApproxEqAbs(@as(f64, 25_000), Pick.chart.from, 400);
    try testing.expectApproxEqAbs(@as(f64, 50_000), Pick.chart.to, 400);
    try key(.right);
    try key(.right);
    try expect(Pick.chart.at != null);
    try expect(std.mem.indexOf(u8, (try get("chart/plot")).value, "a ") != null);
    try click("chart/all");
    try expect(!Pick.chart.zoomed());
    try send(&.{.{ .wheel = .{ .x = e.x + 100, .y = e.y + 50, .dy = 1, .mods = ctrl } }});
    try send(&.{.{ .wheel = .{ .x = e.x + 100, .y = e.y + 50, .dy = 1, .mods = ctrl } }});
    try expect(Pick.chart.zoomed());
    try click("chart/series-0");
    try expect(Pick.chart.hidden[0]);
    // The last one cannot be hidden.
    try click("chart/series-1");
    try expect(!Pick.chart.hidden[1]);
}

// ── The context itself ──────────────────────────────────────────────────────

const Core = struct {
    var keep_n: usize = 0;
    var deep = false;
    var twice = false;
    var seen: u32 = 0;
    fn draw(ui: *Ui) void {
        for (0..keep_n) |i| _ = ui.keep(i * 2 + 1, "x", u32, 0);
        if (deep) for (0..40) |_| ui.push("a rather long key, as nobody writes");
        if (deep) for (0..40) |_| ui.pop();
        if (ui.shortcut(.{ .key = .k })) seen += 1;
    }
};

test "a full store and a path that is too long are errors, not surprises" {
    Core.keep_n = 100;
    Core.deep = false;
    try start(Core.draw);
    Core.keep_n = 5000;
    try testing.expectError(error.StateFull, frames(&.{}));
    Core.keep_n = 0;
    try frames(&.{});
    Core.deep = true;
    try testing.expectError(error.PathTooLong, frames(&.{}));
    Core.deep = false;
    try frames(&.{});
    Core.seen = 0;
    try keyWith(ctrl, .k);
    try equal(@as(u32, 1), Core.seen);
}

test "two windows do not mix" {
    try start(Basics.draw);
    const S = struct {
        var other: Ui = undefined;
        var st: canvas.Storage(.{}) = .{};
    };
    S.other.init();
    try key(.tab);
    try focused("a");
    var l = S.st.list();
    try l.begin(600, 500, 1);
    _ = S.other.begin(&l, &Rig.sys, &.{}, Rig.now, &Rig.theme);
    Basics.draw(&S.other);
    _ = try S.other.end();
    try expect(!S.other.find("a").?.focused);
    try send(&.{});
    try focused("a");
}

// ── The page in docs/ui/WIDGETS.md, word for word ───────────────────────────

const Example = struct {
    // example: begin
    const State = struct {
        name: w.EditBuf(200) = .{},
        temperature: f64 = 0.7,
        stream: bool = true,
        kind: usize = 0,
        rows: w.ScrollState = .{},
        current: usize = 0,
        ask: bool = false,
        toasts: w.Toasts = .{},
    };
    const kinds = [_]w.Choice{ .{ .label = "Small" }, .{ .label = "Large", .disabled = "Needs 24 GB of memory" } };

    fn page(s: *State, ui: *Ui, area: Rect) void {
        const t = ui.theme;
        ui.push("example"); // keys below are "example/..."
        defer ui.pop();
        var col = w.layout.column(area, .{ .gap = t.gap, .pad = t.pad });
        ui.label(col.next(t.leading(.heading)), "An example", .{ .style = .heading });

        var line = w.layout.row(col.next(t.control), .{ .gap = t.gap });
        const off: ?[]const u8 = if (s.name.text().len == 0) "Give it a name first" else null;
        const keys: w.Shortcut = .{ .key = .s }; // Ctrl+S; the button only shows it
        var save = ui.button(line.last(90), "save", "Save", .{ .kind = .primary, .shortcut = keys, .disabled = off });
        save = ui.shortcut(keys) or save;
        save = ui.textField(line.rest(), "name", s.name.ref(), .{ .name = "Name", .placeholder = "Name", .max = 40 }).submitted or save;
        if (save and off == null) s.toasts.push(ui.now, "Saved.", .{ .tone = .good }) catch unreachable; // (short)

        _ = ui.slider(col.next(t.control), "temperature", "Temperature", &s.temperature, .{ .max = 2, .step = 0.05, .decimals = 2, .usual = 1 });
        _ = ui.toggle(col.next(t.row), "stream", "Stream", &s.stream, .{});
        _ = ui.select(col.next(t.control), "kind", &kinds, &s.kind, .{ .name = "Kind" });
        if (ui.button(col.next(t.control), "delete", "Delete", .{ .kind = .danger, .icon = .trash })) s.ask = true;

        var list = ui.virtualList(col.rest(), "rows", .{ .count = 100_000, .row = t.row, .state = &s.rows, .current = &s.current, .name = "Rows" });
        while (list.next()) |row| ui.label(row.rect, ui.print("Row {d}", .{row.index + 1}), .{});
        list.end();

        if (ui.confirm("sure", &s.ask, .{ .title = "Delete it?", .text = "This cannot be undone.", .action = "Delete", .danger = true }) == .yes) s.name.clear();
        _ = ui.toasts("toasts", &s.toasts);
    }
    // example: end

    var state: State = .{};
    fn draw(ui: *Ui) void {
        page(&state, ui, ui.window);
    }
};

test "the example of the guide works" {
    Example.state = .{};
    try start(Example.draw);
    try expect(!(try get("example/save")).enabled);
    try click("example/name/text");
    try typed("Edith");
    try keyWith(ctrl, .s);
    try equal(@as(usize, 1), Example.state.toasts.n);
    try click("example/delete");
    try click("example/sure/yes");
    try string("", Example.state.name.text());
}

/// The shorter examples of the guide.
const Snippets = struct {
    var s: struct {
        scroll: w.ScrollState = .{},
        renaming: bool = true,
        name: w.EditBuf(64) = .{},
        table: w.TableState = .{},
        set: [9]bool = @splat(false),
        at: usize = 0,
        steps: [3]u8 = .{ 0, 1, 2 },
        on: bool = false,
        heights: w.RowHeights(9) = .{},
    } = .{};
    const names = [_][]const u8{ "a", "b", "c" };

    fn draw(ui: *Ui) void {
        const t = ui.theme;
        const rect = Rect.init(0, 0, 200, 90);
        var area = ui.scroll(rect, "settings", .{ .state = &s.scroll });
        var page = w.layout.page(area.content, t.gap);
        ui.label(page.next(t.row), "First", .{});
        area.end(page.used());

        var l = ui.virtualList(rect, "chats", .{ .count = 9, .row = t.row, .current = &s.at, .name = "Chats" });
        while (l.next()) |row| ui.label(row.rect, if (row.current) "this" else "other", .{});
        if (l.activated) |i| s.at = i;
        l.end();
        _ = s.heights.reset(9, 40);
        var tall = ui.virtualList(rect, "tall", .{ .heights = s.heights.ref() });
        while (tall.next()) |row| tall.measured(row.index, 50);
        tall.end();

        const row = ui.selectable(rect, "chat", "A chat", .{});
        if (ui.contextMenu(row, "chat-menu", &G.menu_items)) |id| s.at = id;
        if (ui.button(rect, "more", "More", .{})) ui.openPopover("info", ui.id("more"));
        if (ui.popover("info", rect, 240, 120, .{ .name = "Info" })) |in| {
            defer ui.endPopover();
            _ = ui.paragraph(in, "Anything can go here.", .{});
        }
        if (ui.dialog("rename", &s.renaming, .{ .title = "Rename", .height = 220 })) |d| {
            defer d.end();
            var body = w.layout.column(d.body, .{ .gap = ui.theme.gap });
            _ = ui.textField(body.next(ui.theme.control), "name", s.name.ref(), .{ .name = "Name" });
            var foot = w.layout.row(d.footer, .{ .gap = ui.theme.gap });
            if (ui.button(foot.last(100), "save", "Save", .{ .kind = .primary })) s.renaming = false;
        }

        const cols = [_]w.Column{ .{ .title = "Name", .share = 1, .sort = true }, .{ .title = "Size", .width = 90, .alignment = .right } };
        var tb = ui.table(rect, "models", &s.table, .{ .columns = &cols, .rows = 9, .selected = &s.set });
        while (tb.next()) |_| {
            tb.text(0, "name", .{});
            ui.badge(tb.cell(1), "Ready", .good);
        }
        const did = tb.end();
        if (did.sorted) s.at = s.table.sort.?;

        var r = ui.reorder(rect, "steps", 3, t.row, 4);
        while (r.next()) |x| r.handle(Rect.init(x.rect.x, x.rect.y, 30, x.rect.h), names[x.index]);
        if (r.end()) |m| m.apply(u8, &s.steps);

        const i = ui.interact(rect, "star", .{ .role = .toggle, .label = "Favourite", .checked = s.on });
        if (i.clicked) s.on = !s.on;
        if (!i.visible) return;
        const k = ui.ease(i.id, "glow", if (i.hover) 1 else 0, 120);
        ui.icon(rect, .star, 0, if (s.on) t.accent else t.muted);
        if (k > 0) ui.ok(ui.list.glow(rect, t.radius, 6 * k, t.accent));
        if (i.ring) ui.ok(t.focusRing(ui.list, rect, t.radius));
    }
};

test "the shorter examples of the guide work" {
    Snippets.s = .{};
    try start(Snippets.draw);
    try click("rename/save");
    try expect(!Snippets.s.renaming);
    try click("star");
    try expect(Snippets.s.on);
}

// ── Every page of the gallery ───────────────────────────────────────────────

const Gallery = struct {
    var s: G.State = .{};
    var which: G.Page = .controls;
    fn draw(ui: *Ui) void {
        G.draw(ui, &s, which);
    }
};

fn sound() !void {
    for (Rig.ui.elements()) |e| {
        const needs = switch (e.role) {
            .text, .heading, .row, .group, .list_item, .option, .popover, .scrollbar, .list => false,
            else => true,
        };
        // (the avatar page has one without a name; settings label their switches beside them)
        if (needs and e.label.len == 0 and e.id != 0 and e.role != .toggle and e.role != .image) {
            std.debug.print("no name: {s}\n", .{e.path});
            return error.NoName;
        }
        try expect(!std.math.isNan(e.rect.x + e.rect.y + e.rect.w + e.rect.h));
        try expect(e.rect.w >= 0 and e.rect.h >= 0);
    }
}

test "every page works in every theme, density, text size, scale and window" {
    for (std.enums.values(w.theme.Mode)) |mode| for (std.enums.values(w.theme.Density)) |density| for ([_]f32{ 11, 14, 28 }) |font_size| {
        for (std.enums.values(G.Page)) |p| {
            Gallery.s = .{};
            Gallery.s.fill();
            Gallery.which = p;
            Gallery.s.dialog = p == .dialog;
            try start(Gallery.draw);
            Rig.theme = w.theme.make(.{ .mode = mode, .density = density, .font_size = font_size, .reduced_motion = density == .compact });
            for ([_][2]f32{ .{ 1280, 860 }, .{ 320, 240 }, .{ 40, 30 } }) |size| for ([_]f32{ 1, 2 }) |scale| {
                Rig.width = size[0];
                Rig.height = size[1];
                Rig.scale = scale;
                try send(&.{});
                try sound();
            };
        }
    };
}

test "random events never break a page" {
    var prng = std.Random.DefaultPrng.init(0x51B1);
    const r = prng.random();
    const names = [_][]const u8{"dropped.txt"};
    const words = [_][]const u8{ "a", " ", "9", "של", "日本", "-", "0.5", "👩‍💻", "e\u{301}" };
    for (std.enums.values(G.Page)) |p| {
        Gallery.s = .{};
        Gallery.s.fill();
        Gallery.which = p;
        try start(Gallery.draw);
        Rig.width = 1000;
        Rig.height = 700;
        errdefer std.debug.print("on page {s}\n", .{@tagName(p)});
        for (0..1500) |_| {
            const x = r.float(f32) * 1040 - 20;
            const y = r.float(f32) * 740 - 20;
            const mods = w.Mods{ .ctrl = r.uintLessThan(u8, 6) == 0, .shift = r.uintLessThan(u8, 5) == 0, .alt = r.uintLessThan(u8, 12) == 0 };
            const e: Event = switch (r.uintLessThan(u8, 14)) {
                0, 1 => .{ .mouse_move = .{ .x = x, .y = y } },
                2, 3 => .{ .mouse_down = .{ .x = x, .y = y, .clicks = r.intRangeAtMost(u8, 1, 3), .button = if (r.uintLessThan(u8, 5) == 0) .right else .left, .mods = mods } },
                4, 5 => .{ .mouse_up = .{ .x = x, .y = y, .button = if (r.uintLessThan(u8, 5) == 0) .right else .left } },
                6 => .{ .wheel = .{ .x = x, .y = y, .dy = r.float(f32) * 6 - 3, .dx = r.float(f32) - 0.5, .mods = mods } },
                7 => .{ .text = words[r.uintLessThan(usize, words.len)] },
                8 => switch (r.uintLessThan(u8, 6)) {
                    0 => .{ .ime_preedit = .{ .text = "にほん", .cursor = 3 } },
                    1 => .{ .ime_commit = "日本" },
                    2 => .{ .paste = "some\nlines\n" },
                    3 => .{ .drop = .{ .x = x, .y = y, .files = &names } },
                    4 => .mouse_leave,
                    else => .mouse_cancel,
                },
                9 => .{ .key_down = .{ .key = .tab, .mods = .{ .shift = mods.shift } } },
                else => .{ .key_down = .{ .key = r.enumValue(w.Key), .mods = mods } },
            };
            Rig.now += r.uintLessThan(u64, 200);
            try frames(&.{e});
            try sound();
            for (&Gallery.s.text) |*b| try expect(std.unicode.utf8ValidateSlice(b.text()));
        }
    }
}

// ── From right to left, and other words ─────────────────────────────────────

const Turned = struct {
    var clicks: usize = 0;
    var back: usize = 0;
    var field: w.EditBuf(64) = .{};
    var mark: f32 = 0;

    fn page(ui: *Ui) void {
        if (ui.button(Rect.init(10, 10, 100, 30), "go", "Go", .{})) clicks += 1;
        if (ui.button(Rect.init(120, 10, 100, 30), "back", "Back", .{})) back += 1;
        _ = ui.textField(Rect.init(10, 60, 200, 30), "name", field.ref(), .{ .name = "Name" });
        ui.label(Rect.init(10, 100, 200, 20), "Name", .{});
        const own = ui.island(Rect.init(300, 100, 100, 100));
        defer ui.mainland(own);
        ui.ok(ui.list.rect(Rect.init(300, 150, 7, 7), .{ 1, 0, 0, 1 }));
        const i = ui.interact(Rect.init(300, 100, 100, 100), "place", .{ .label = "A place" });
        if (i.pressed) mark = ui.mouse.x - 300;
    }
    fn click(x: f32, y: f32) !void {
        try send(&.{ .{ .mouse_move = .{ .x = x, .y = y } }, .{ .mouse_down = .{ .x = x, .y = y, .button = .left, .clicks = 1 } }, .{ .mouse_up = .{ .x = x, .y = y, .button = .left, .clicks = 1 } } });
    }
};

test "from right to left the window is turned round, and the pointer meets what is seen" {
    try start(Turned.page);
    Turned.clicks = 0;
    Turned.back = 0;
    Turned.field = .{};
    Rig.ui.mirror = true;
    try send(&.{});
    // The buttons change their sides, and so does their order.
    try equal(490, (try get("go")).rect.x);
    try equal(380, (try get("back")).rect.x);
    try Turned.click(540, 25);
    try equal(1, Turned.clicks);
    try equal(0, Turned.back);
    // A line of text ends at the right, and its letters are as ever.
    var right: f32 = 0;
    for (Rig.st.cmds[0..Rig.cmds]) |c| if (c.kind == .glyphs and c.box.y > 98 and c.box.y < 122) {
        right = @max(right, c.box.x + c.box.w);
    };
    try expect(right > 585 and right <= 591);
    // An island moves as a whole: its left is left.
    try equal(200, (try get("place")).rect.x);
    var seen = false;
    for (Rig.st.cmds[0..Rig.cmds]) |c| if (c.kind == .fill and c.box.w == 7) {
        try equal(200, c.box.x);
        seen = true;
    };
    try expect(seen);
    try Turned.click(230, 130);
    try equal(30, Turned.mark);
    // Writing: the start of the words is still at their left.
    try Turned.click(500, 75);
    try send(&.{.{ .text = "abc" }});
    try Turned.click((try get("name/text")).rect.x + 9, 75);
    try send(&.{.{ .text = "x" }});
    try string("xabc", Turned.field.text());
    Rig.ui.mirror = false;
    try send(&.{});
    try equal(10, (try get("go")).rect.x);
}

test "other words are drawn, and the element keeps its own" {
    const T = struct {
        fn other(s: []const u8) []const u8 {
            return if (std.mem.eql(u8, s, "Go")) "Weitergehen" else s;
        }
    };
    try start(Turned.page);
    const short = Rig.ui.buttonWidth("Go", false);
    Rig.sys.words = T.other;
    defer Rig.sys.words = null;
    try send(&.{});
    try expect(Rig.ui.buttonWidth("Go", false) > short + 20);
    try string("Go", (try get("go")).label);
}

const Asked = struct {
    var open = false;
    var below: usize = 0;

    /// Asked for only while it is open, as many pages do.
    fn page(ui: *Ui) void {
        if (ui.button(Rect.init(10, 10, 100, 30), "ask", "Ask", .{})) open = true;
        _ = ui.menuButton(Rect.init(10, 60, 100, 30), "more", "More", &.{.{ .id = 1, .label = "One" }}, .{});
        if (ui.takeKey(.{}, .escape)) below += 1;
        if (!open) return;
        const d = ui.dialog("question", &open, .{ .title = "Question", .width = 300, .height = 200 }) orelse return;
        defer d.end();
        if (ui.button(Rect.init(d.footer.x, d.footer.y, 80, d.footer.h), "no", "No", .{})) open = false;
    }
    fn click(path: []const u8) !void {
        const r = (try get(path)).rect;
        try Turned.click(r.x + r.w / 2, r.y + r.h / 2);
    }
};

test "a dialog that its own button closed opens again at once" {
    try start(Asked.page);
    Asked.open = false;
    for (0..3) |_| {
        try Asked.click("ask");
        try expect(Asked.open);
        Rig.now += 300;
        try Asked.click("question/no");
        try expect(!Asked.open);
        try expect(Rig.ui.find("question/no") == null);
    }
}

test "a dialog that the page closed from outside opens again at once" {
    try start(Asked.page);
    for (0..3) |_| {
        Asked.open = true;
        try send(&.{});
        try expect(Rig.ui.find("question/no") != null);
        Asked.open = false;
        try send(&.{});
        try expect(Rig.ui.find("question/no") == null);
        try send(&.{});
    }
}

test "Escape closes the menu and is not for the page below" {
    try start(Asked.page);
    Asked.open = false;
    Asked.below = 0;
    try Asked.click("more/button");
    try expect(Rig.ui.n_overlays == 1);
    try key(.escape);
    try expect(Rig.ui.n_overlays == 0);
    try equal(0, Asked.below);
    try key(.escape);
    try equal(1, Asked.below);
}
