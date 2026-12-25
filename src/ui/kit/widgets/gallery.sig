//! Every widget in every state, as pages: for looking at (render them with
//! the software back end) and for the tests. Not part of any application.

const std = @import("std");
const canvas = @import("../canvas.sig");
const ui_mod = @import("ui.sig");
const layout = @import("layout.sig");
const basic = @import("basic.sig");
const icons = @import("icons.sig");
const edits = @import("edit.sig");
const scrolls = @import("scroll.sig");
const choice = @import("choice.sig");
const overlay = @import("overlay.sig");
const tables = @import("table.sig");
const drags = @import("drag.sig");
const pickers = @import("picker.sig");
const charts = @import("chart.sig");
const themes = @import("theme.sig");
const Picture = @import("image_view.sig").ImageView;

const Ui = ui_mod.Ui;
const Rect = canvas.Rect;

pub const WIDTH = 1280;
pub const HEIGHT = 860;

pub const Page = enum { controls, fields, data, charts, feedback, icons, menus, pickers, dialog };

pub const State = struct {
    on: [8]bool = .{ true, false, true, false, true, false, false, true },
    pick: usize = 1,
    radio: usize = 1,
    number: [4]f64 = .{ 0.7, 8192, 4, 0.35 },
    text: [8]edits.EditBuf(4096) = @splat(.{}),
    select: usize = 1,
    none: usize = 99,
    combo: [2]choice.Combo = @splat(.{}),
    combo_at: ?usize = 2,
    set: [8]bool = .{ true, true, false, true, false, false, false, false },
    table: tables.TableState = .{ .sort = 0 },
    marked: [ROWS]bool = @splat(false),
    open: [nodes.len]bool = @splat(true),
    node: usize = 3,
    order: [4]u8 = .{ 0, 1, 2, 3 },
    split: f32 = 200,
    row: usize = 0,
    page: usize = 4,
    chart: [3]charts.ChartState = @splat(.{}),
    view: Picture = .{},
    image: canvas.ImageId = .none,
    color: canvas.Color = canvas.rgb(0x9E63FF),
    color_st: pickers.ColorState = .{},
    date: ?pickers.DateTime = .{ .year = 2026, .month = 12, .day = 25, .hour = 9, .minute = 30 },
    toasts: overlay.Toasts = .{},
    dialog: bool = false,
    confirm: bool = false,
    side: bool = false,
    chosen: ?u32 = null,
    scroll: scrolls.ScrollState = .{},

    pub fn fill(s: *State) void {
        const all = [_][]const u8{ "A line of text", "", "secret words", "Too long for this field", "שלום עולם, this is mixed text", "Several lines of text.\nThe second one is long enough that it has to wrap somewhere near here.\n\nAnd a last one.", "", "https://example.org/a/very/long/address/that/does/not/fit" };
        for (&s.text, all) |*b, x| _ = b.set(x);
    }
};

pub const ROWS = 200;

pub const choices = [_]basic.Choice{
    .{ .label = "Small", .detail = "3 GB", .icon = .file },
    .{ .label = "Medium", .detail = "8 GB", .icon = .file },
    .{ .label = "Large", .detail = "24 GB", .icon = .file },
    .{ .label = "Huge", .detail = "80 GB", .icon = .file, .disabled = "Needs 80 GB of memory" },
    .{ .label = "Quantised, with a rather long name", .detail = "4 bits" },
    .{ .label = "Medium, fast" },
    .{ .label = "Small, fast" },
    .{ .label = "עברית" },
};

pub const nodes = [_]tables.Node{
    .{ .label = "project", .parent = true, .icon = .folder },
    .{ .label = "src", .level = 1, .parent = true, .icon = .folder },
    .{ .label = "main.sig", .level = 2, .icon = .file, .detail = "2 KB" },
    .{ .label = "canvas.sig", .level = 2, .icon = .file, .detail = "31 KB" },
    .{ .label = "docs", .level = 1, .parent = true, .icon = .folder },
    .{ .label = "guide.md", .level = 2, .icon = .file, .detail = "4 KB" },
    .{ .label = "a file with a name that is far too long for this tree.txt", .level = 1, .icon = .file, .detail = "1 KB" },
};

pub const menu_items = [_]overlay.MenuItem{
    .{ .id = 1, .label = "Rename", .icon = .edit, .shortcut = .{ .key = .f2, .mods = .{} } },
    .{ .id = 2, .label = "Copy", .icon = .copy, .shortcut = .{ .key = .c, .mods = .{ .ctrl = true } } },
    .{ .label = "Move to", .icon = .folder, .items = &.{
        .{ .id = 31, .label = "Work" },
        .{ .id = 32, .label = "Home", .checked = true },
        .{ .label = "More", .items = &.{ .{ .id = 331, .label = "Archive" }, .{ .id = 332, .label = "Old things" } } },
    } },
    .{ .separator = true },
    .{ .id = 4, .label = "Pinned", .checked = true },
    .{ .id = 5, .label = "Share", .disabled = "Nobody to share with" },
    .{ .separator = true },
    .{ .id = 6, .label = "Delete", .icon = .trash, .danger = true, .shortcut = .{ .key = .delete, .mods = .{} } },
};

const Look = enum { idle, hover, pressed, focus, disabled };

/// Make the next widget look as in `look` (pictures only: the pointer and
/// the keyboard are at one place at a time).
fn pretend(ui: *Ui, key: []const u8, look: Look) void {
    const me = ui.id(key);
    if (look == .hover or look == .pressed) {
        ui.hot = me;
        ui.mouse_in = true;
    }
    if (look == .pressed) ui.active = me;
    if (look == .focus) {
        ui.focus = me;
        ui.keyboard = true;
    }
}

fn section(ui: *Ui, rect: Rect, title: []const u8) Rect {
    basic.panel(ui, rect, .{});
    var col = layout.column(rect.inset(14), .{ .gap = 8 });
    basic.label(ui, col.next(22), title, .{ .style = .heading });
    return col.rest();
}

pub fn draw(ui: *Ui, s: *State, which: Page) void {
    ui.ok(ui.theme.backdrop(ui.list, ui.window));
    ui.push(@tagName(which));
    defer ui.pop();
    const r = ui.window.inset(16);
    switch (which) {
        .controls => controls(ui, r),
        .fields => fields(ui, s, r),
        .data => data(ui, s, r),
        .charts => plots(ui, s, r),
        .feedback => feedback(ui, s, r),
        .icons => iconSheet(ui, r),
        .menus => menus(ui, s, r),
        .pickers => pickerPage(ui, s, r),
        .dialog => dialogs(ui, s, r),
    }
}

fn controls(ui: *Ui, r: Rect) void {
    const t = ui.theme;
    const saved = .{ ui.hot, ui.active, ui.focus, ui.keyboard, ui.mouse_in, ui.mouse };
    const area = section(ui, r, "Controls: idle, hover, pressed, focus, disabled");
    var rows = layout.column(area, .{ .gap = 9 });
    const names = [_][]const u8{ "Normal", "Primary", "Quiet", "Danger", "Selected", "Split", "Icon", "Link", "Toggle", "Checkbox", "Radio", "Segmented", "Tabs", "Slider", "Card", "List row" };
    for (names, 0..) |name, k| {
        const h: f32 = if (k == 10) t.row * 2 + 4 else t.control;
        var row = layout.row(rows.next(h), .{ .gap = 16 });
        basic.label(ui, row.next(80), name, .{ .muted = true, .style = .small });
        const w = (row.rest().w - 4 * row.gap) / 5;
        for (std.enums.values(Look), 0..) |look, j| {
            const at = row.next(w);
            ui.push(ui.print("{s}-{d}", .{ name, j }));
            defer ui.pop();
            const off: ?[]const u8 = if (look == .disabled) "Not now" else null;
            ui.hot = 0;
            ui.active = 0;
            ui.focus = 0;
            ui.keyboard = false;
            const wide = Rect.init(at.x, at.y, @min(at.w, 130), at.h);
            var on = j % 2 == 0;
            switch (k) {
                0...4 => {
                    pretend(ui, "b", look);
                    _ = basic.button(ui, wide, "b", name, .{ .kind = switch (k) {
                        1 => .primary,
                        2 => .quiet,
                        3 => .danger,
                        else => .normal,
                    }, .selected = k == 4, .disabled = off, .icon = if (k == 1) .plus else null });
                },
                5 => {
                    ui.push("b");
                    pretend(ui, "main", look);
                    ui.pop();
                    _ = basic.splitButton(ui, Rect.init(at.x, at.y, 150, at.h), "b", "Send", .{ .kind = .primary, .icon = .send, .disabled = off });
                },
                6 => {
                    var some = layout.row(at, .{ .gap = 6 });
                    pretend(ui, "b", look);
                    _ = basic.iconButton(ui, some.next(at.h), "b", .settings, "Settings", .{ .disabled = off });
                    _ = basic.iconButton(ui, some.next(at.h), "c", .pin, "Pin", .{ .disabled = off, .selected = true });
                },
                7 => {
                    pretend(ui, "b", look);
                    _ = basic.link(ui, at, "b", "Read more", .{ .disabled = off, .external = true });
                },
                8 => {
                    pretend(ui, "b", look);
                    _ = basic.toggle(ui, at, "b", "Stream", &on, .{ .disabled = off });
                },
                9 => {
                    pretend(ui, "b", look);
                    _ = basic.checkbox(ui, at, "b", "Remember", &on, .{ .disabled = off, .mixed = j == 1 });
                },
                10 => {
                    var v: usize = 0;
                    ui.push("b");
                    pretend(ui, "0", look);
                    ui.pop();
                    _ = basic.radio(ui, at, "b", choices[0..2], &v, .{ .disabled = off });
                },
                11, 12 => {
                    var v: usize = 0;
                    ui.push("b");
                    pretend(ui, if (look == .focus) "0" else "1", look);
                    ui.pop();
                    const three = [_]basic.Choice{ .{ .label = "Chat" }, .{ .label = "Files" }, .{ .label = "Info" } };
                    _ = if (k == 11) basic.segmented(ui, at, "b", &three, &v, .{ .disabled = off }) else basic.tabs(ui, at, "b", &three, &v, .{ .disabled = off });
                },
                13 => {
                    ui.push("b");
                    pretend(ui, "track", look);
                    ui.pop();
                    if (look == .pressed) ui.mouse = .{ .x = at.x + 60, .y = at.y + 5 };
                    var v: f64 = 0.7;
                    _ = ui.slider(at, "b", "Temperature", &v, .{ .max = 2, .step = 0.05, .decimals = 2, .usual = 1, .disabled = off });
                },
                14 => {
                    pretend(ui, "b", look);
                    _ = basic.card(ui, at, "b", "Card", .{ .disabled = off, .selected = j == 1 });
                    basic.label(ui, at.inset(8), "A card", .{});
                },
                else => {
                    pretend(ui, "b", look);
                    _ = basic.selectable(ui, at, "b", "A conversation", .{ .icon = .chat, .detail = "2 h", .disabled = off, .selected = j == 0 });
                },
            }
        }
    }
    ui.hot = saved[0];
    ui.active = saved[1];
    ui.focus = saved[2];
    ui.keyboard = saved[3];
    ui.mouse_in = saved[4];
    ui.mouse = saved[5];
}

fn field(ui: *Ui, col: *layout.Stack, name: []const u8, h: f32) Rect {
    basic.label(ui, col.next(ui.theme.leading(.small)), name, .{ .style = .small, .muted = true });
    col.skip(-5);
    const r = col.next(h);
    col.skip(3);
    return r;
}

fn fields(ui: *Ui, s: *State, r: Rect) void {
    const h = ui.theme.control;
    var cols: [3]Rect = undefined;
    layout.flex(r, .x, 14, &.{ .{ .share = 1 }, .{ .share = 1 }, .{ .share = 1 } }, &cols);
    {
        var c = layout.column(section(ui, cols[0], "Text"), .{ .gap = 8 });
        _ = ui.textField(field(ui, &c, "Name", h), "plain", s.text[0].ref(), .{ .name = "Name" });
        _ = ui.textField(field(ui, &c, "Empty", h), "empty", s.text[1].ref(), .{ .placeholder = "Type something", .icon = .edit });
        _ = ui.textField(field(ui, &c, "Password", h), "password", s.text[2].ref(), .{ .name = "Password", .password = true });
        _ = ui.textField(field(ui, &c, "At most 10 characters", h), "long", s.text[3].ref(), .{ .name = "Short", .max = 10 });
        _ = ui.textField(field(ui, &c, "Wrong", h), "wrong", s.text[7].ref(), .{ .name = "Address", .wrong = "This address does not answer" });
        _ = ui.textField(field(ui, &c, "Right to left", h), "rtl", s.text[4].ref(), .{ .name = "Greeting" });
        _ = ui.textField(field(ui, &c, "Disabled", h), "off", s.text[0].ref(), .{ .name = "Name again", .disabled = "Sign in first" });
        _ = ui.searchField(field(ui, &c, "Search", h), "search", s.text[6].ref(), .{ .placeholder = "Search chats" });
        const o = edits.EditOptions{ .name = "Message", .max = 200, .min_lines = 2 };
        _ = ui.textArea(field(ui, &c, "Several lines", ui.textAreaHeight(c.area.w, s.text[5].ref(), o)), "area", s.text[5].ref(), o);
    }
    {
        var c = layout.column(section(ui, cols[1], "Choosing"), .{ .gap = 8 });
        _ = ui.select(field(ui, &c, "Select", h), "select", &choices, &s.select, .{ .name = "Size" });
        _ = ui.select(field(ui, &c, "Nothing chosen", h), "none", &choices, &s.none, .{ .name = "Size again", .placeholder = "Choose a size" });
        _ = ui.select(field(ui, &c, "Disabled", h), "select-off", &choices, &s.select, .{ .name = "Size, off", .disabled = "No models here" });
        _ = ui.combobox(field(ui, &c, "Combobox", h), "combo", &s.combo[0], &choices, &s.combo_at, .{ .name = "Model", .placeholder = "Search models" });
        _ = ui.multiSelect(field(ui, &c, "Several", ui.multiSelectHeight(c.area.w, &choices, &s.set)), "multi", &s.combo[1], &choices, &s.set, .{ .name = "Models", .placeholder = "Add a model" });
        _ = ui.radio(field(ui, &c, "Radio", ui.theme.row * 4), "radio", choices[0..4], &s.radio, .{ .name = "Size once more" });
        _ = ui.segmented(field(ui, &c, "Segmented", h), "segmented", choices[0..3], &s.pick, .{ .name = "Size, short" });
    }
    {
        var c = layout.column(section(ui, cols[2], "Numbers and settings"), .{ .gap = 8 });
        _ = ui.slider(field(ui, &c, "Temperature", h), "slider", "Temperature", &s.number[0], .{ .max = 2, .step = 0.05, .decimals = 2, .usual = 1 });
        _ = ui.slider(field(ui, &c, "Context (logarithmic)", h), "log", "Context", &s.number[1], .{ .min = 256, .max = 262144, .step = 256, .log = true });
        _ = ui.slider(field(ui, &c, "Without a number", h), "bare", "Volume", &s.number[3], .{ .number = false });
        const step = field(ui, &c, "Stepper", h);
        _ = ui.stepper(Rect.init(step.x, step.y, 150, h), "stepper", "layers", &s.number[2], .{ .max = 80, .step = 1 });
        _ = ui.numberField(field(ui, &c, "Number", h), "number", "Port", &s.number[1], .{ .max = 1e6, .suffix = "tokens" });
        const help = "Words appear as they are made. Turn it off when another program reads the answer.";
        for ([_][]const u8{ "Stream", "Keep in memory", "Use tools" }, 0..) |name, k| {
            const row_h = basic.formRowHeight(ui, c.area.w, if (k == 0) help else "", 60);
            const at = ui.formRow(c.next(row_h), name, if (k == 0) help else "", 60);
            _ = ui.toggle(at, name, "", &s.on[k], .{ .end = true });
        }
        _ = ui.checkbox(c.next(ui.theme.row), "agree", "Show the thinking, even when the label is long enough to be cut", &s.on[3], .{});
        _ = ui.checkbox(c.next(ui.theme.row), "mixed", "All models", &s.on[5], .{ .mixed = true });
    }
}

const words_long = "A scroll area with a paragraph that is longer than its place. " ** 12;

const columns = [_]tables.Column{
    .{ .title = "Name", .share = 2, .width = 110, .sort = true },
    .{ .title = "Size", .width = 80, .sort = true, .alignment = .right },
    .{ .title = "Speed", .width = 90, .sort = true, .alignment = .right, .tip = "Tokens in a second" },
    .{ .title = "State", .share = 1, .width = 80 },
};

fn data(ui: *Ui, s: *State, r: Rect) void {
    var halves: [2]Rect = undefined;
    layout.flex(r, .y, 14, &.{ .{ .share = 1 }, .{ .share = 1 } }, &halves);
    var up: [2]Rect = undefined;
    layout.flex(halves[0], .x, 14, &.{ .{ .share = 2 }, .{ .share = 1 } }, &up);
    {
        var c = layout.column(section(ui, up[0], "Table"), .{ .gap = 8 });
        const foot = c.last(ui.theme.control);
        var t = ui.table(c.rest(), "table", &s.table, .{ .columns = &columns, .rows = ROWS, .selected = &s.marked, .name = "Models" });
        while (t.next()) |row| {
            const n = if (s.table.descending) ROWS - 1 - row.index else row.index;
            t.text(0, ui.print("model-{d}", .{n}), .{});
            t.text(1, ui.print("{d}.{d} GB", .{ n / 7 + 1, n % 10 }), .{});
            t.text(2, ui.print("{d}", .{120 - n % 90}), .{});
            const tone: themes.Tone = if (n % 5 == 0) .warn else if (n % 3 == 0) .good else .neutral;
            const word: []const u8 = if (n % 5 == 0) "Loading" else if (n % 3 == 0) "Ready" else "Idle";
            basic.badge(ui, t.cell(3), word, tone);
        }
        const res = t.end();
        if (ui.contextMenu(res.inter, "row-menu", &menu_items)) |x| s.chosen = x;
        _ = ui.pagination(foot, "pages", &s.page, 40);
    }
    _ = ui.tree(section(ui, up[1], "Tree"), "tree", &nodes, &s.open, &s.node, .{ .name = "Files" });
    var low: [3]Rect = undefined;
    layout.flex(halves[1], .x, 14, &.{ .{ .share = 1 }, .{ .share = 1 }, .{ .share = 1 } }, &low);
    {
        var c = layout.column(section(ui, low[0], "Reorder and drop"), .{ .gap = 8 });
        const words = [_][]const u8{ "Load the file", "Clean the rows", "Train", "Measure" };
        var o = ui.reorder(c.next(4 * 34 + 12), "steps", 4, 34, 4);
        while (o.next()) |row| {
            if (!row.lifted) ui.ok(ui.list.roundRect(row.rect, 7, ui.theme.raised));
            var line = layout.row(row.rect, .{ .gap = 4 });
            const name = words[s.order[row.index]];
            o.handle(line.next(30), name);
            basic.label(ui, line.rest(), name, .{});
        }
        if (o.end()) |m| m.apply(u8, &s.order);
        const res = ui.dropZone(c.rest(), "drop", .{ .detail = "or click to choose; PDF, text, pictures" });
        if (res.files != null) s.chosen = 1000;
    }
    {
        const area = section(ui, low[1], "Panes and 100,000 rows");
        const two = ui.split(area, "split", &s.split, .{ .min_first = 80, .min_second = 80, .usual = 200 });
        var l = ui.virtualList(two[0], "rows", .{ .count = 100_000, .row = ui.theme.row, .state = &s.scroll, .current = &s.row, .name = "Rows" });
        while (l.next()) |row| {
            basic.rowFace(ui, row.rect, row.current, l.inter.?);
            basic.label(ui, row.rect.inset(6), ui.print("Row {d}", .{row.index + 1}), .{});
        }
        l.end();
        var a = ui.scroll(two[1].inset(4), "text", .{ .focusable = true, .name = "Text" });
        a.end(basic.paragraph(ui, a.content, words_long, .{ .muted = true }));
    }
    _ = ui.imageView(section(ui, low[2], "Picture"), "picture", &s.view, s.image, 96, 64, .{ .name = "A picture" });
}

const curves = blk: {
    @setEvalBranchQuota(100_000);
    var v: [3][400]f32 = undefined;
    for (0..400) |i| {
        const x: f32 = @floatFromInt(i);
        const wave: f32 = @floatFromInt((i * 37) % 23);
        v[0][i] = 4 / (1 + x / 30) + 0.35 + wave / 90;
        v[1][i] = 4.2 / (1 + x / 45) + 0.6 + wave / 140;
        v[2][i] = if (i % 8 == 0) 4.4 / (1 + x / 38) + 0.55 else std.math.nan(f32);
    }
    for (130..150) |i| v[1][i] = std.math.nan(f32);
    break :blk v;
};
const bars = [2][5]f32{ .{ 62, 118, 40, 95, 12 }, .{ 54, 131, 22, 88, -9 } };

fn plots(ui: *Ui, s: *State, r: Rect) void {
    var g = layout.grid(r, 500, (r.h - 14) / 2, 14);
    ui.chart(section(ui, g.next(), "Lines"), "loss", "Loss", &s.chart[0], &.{ .{ .name = "Training", .values = &curves[0] }, .{ .name = "Longer run", .values = &curves[1] } }, .{ .x_name = "step", .y_name = "loss" });
    ui.chart(section(ui, g.next(), "Logarithmic"), "log", "Loss, logarithmic", &s.chart[1], &.{.{ .name = "Training", .values = &curves[0] }}, .{ .log = true, .x_name = "step" });
    ui.chart(section(ui, g.next(), "Bars"), "bars", "Speed", &s.chart[2], &.{ .{ .name = "This computer", .values = &bars[0] }, .{ .name = "Before", .values = &bars[1] } }, .{ .kind = .bar, .labels = &.{ "Small", "Medium", "Large", "Quantised", "Change" }, .y_name = "tokens per second" });
    var none = charts.ChartState{};
    ui.chart(section(ui, g.next(), "Nothing yet"), "nothing", "Loss", &none, &.{}, .{ .empty = "The first values come after ten steps" });
}

fn feedback(ui: *Ui, s: *State, r: Rect) void {
    var cols: [3]Rect = undefined;
    layout.flex(r, .x, 14, &.{ .{ .share = 1 }, .{ .share = 1 }, .{ .share = 1 } }, &cols);
    const tones = std.enums.values(themes.Tone);
    {
        var c = layout.column(section(ui, cols[0], "Progress and marks"), .{ .gap = 12 });
        ui.progress(c.next(8), "Download", 0.42, .accent);
        ui.progress(c.next(8), "Check", 1, .good);
        ui.progress(c.next(8), "Disk", 0.93, .bad);
        ui.progress(c.next(8), "Waiting", null, .accent);
        var row = layout.row(c.next(56), .{ .gap = 14 });
        ui.ring(row.next(56), "Memory", 0.68, .accent);
        ui.ring(layout.center(row.next(32), 32, 32), "Small", 0.25, .warn);
        ui.ring(layout.center(row.next(24), 24, 24), "Busy", null, .accent);
        var flow = layout.wrap(c.next(60), 22, 6);
        for (tones) |tone| {
            const name = @tagName(tone);
            basic.badge(ui, flow.next(basic.badgeWidth(ui, name)), name, tone);
        }
        row = layout.row(c.next(40), .{ .gap = 10 });
        for ([_][]const u8{ "Ada Lovelace", "Grace", "שרה", "" }) |name| ui.avatar(row.next(40), name, .{ .icon = if (name.len == 0) .user else null });
        ui.avatar(row.next(40), "Picture", .{ .image = s.image });
        row = layout.row(c.next(24), .{ .gap = 12 });
        for ([_]ui_mod.Shortcut{ .{ .key = .k, .mods = .{ .ctrl = true } }, .{ .key = .p, .mods = .{ .ctrl = true, .shift = true } }, .{ .key = .escape, .mods = .{} } }) |k| ui.keys(row.next(ui.keysWidth(k)), k);
        ui.divider(c.next(8));
        for ([_]f32{ 1, 0.8, 0.55 }) |w| ui.skeleton(Rect.init(c.area.x, c.next(14).y, c.area.w * w, 14), 5);
        ui.skeleton(c.next(70), 10);
    }
    {
        var c = layout.column(section(ui, cols[1], "Text and sections"), .{ .gap = 8 });
        for (std.enums.values(themes.TextStyle)) |style| basic.label(ui, c.next(ui.theme.leading(style) + 2), ui.print("Text: {s}", .{@tagName(style)}), .{ .style = style });
        for (tones) |tone| basic.label(ui, c.next(20), @tagName(tone), .{ .tone = tone });
        basic.label(ui, c.next(20), "A label that is too long for its place and is cut with an ellipsis at the end", .{});
        basic.label(ui, c.next(20), "תווית מימין לשמאל", .{});
        const k = ui.collapsible(c.next(ui.theme.control), "more", "Advanced", &s.on[0], .{ .detail = "3 settings", .icon = .sliders });
        const h = @round(60 * k);
        if (h > 1) {
            const inner = c.next(h);
            ui.ok(ui.list.pushClip(inner));
            _ = basic.paragraph(ui, inner, "What is inside opens and closes smoothly, and moves what is below it.", .{ .muted = true });
            ui.ok(ui.list.popClip());
        }
        _ = ui.collapsible(c.next(ui.theme.control), "less", "Closed", &s.on[1], .{});
    }
    {
        var c = layout.column(section(ui, cols[2], "Nothing, and trouble"), .{ .gap = 12 });
        const h = (c.area.h - 12) / 2;
        if (ui.emptyState(c.next(h), "empty", .chat, "No chats yet", "Ask something and it will be kept here.", "New chat")) s.chosen = 1;
        if (ui.errorState(c.next(h), "error", "The model did not load", "There is not enough free memory: 24 GB are needed and 8 GB are free.")) s.chosen = 2;
    }
    if (ui.toasts("toasts", &s.toasts)) |x| s.chosen = x;
}

fn iconSheet(ui: *Ui, r: Rect) void {
    const t = ui.theme;
    var g = layout.grid(r, 82, 58, 2);
    for (std.enums.values(icons.Icon)) |which| {
        const c = g.next();
        ui.ok(icons.draw(ui.list, which, c.x + 8, c.y + 4, 30, t.text));
        ui.ok(icons.draw(ui.list, which, c.x + 50, c.y + 12, 16, t.text));
        ui.ok(ui.sys.label(ui.list, Rect.init(c.x, c.y + 40, c.w, 14), @tagName(which), .{ .size = 9.5 }, t.muted, .start));
    }
}

fn menus(ui: *Ui, s: *State, r: Rect) void {
    const h = ui.theme.control;
    var row = layout.row(Rect.init(r.x, r.y, r.w, h), .{ .gap = 260 });
    if (ui.menuButton(row.next(110), "file", "File", &menu_items, .{})) |x| s.chosen = x;
    _ = ui.select(row.next(200), "select", &choices, &s.select, .{ .name = "Size" });
    _ = ui.combobox(row.next(230), "combo", &s.combo[0], &choices, &s.combo_at, .{ .name = "Model" });
    const at = Rect.init(r.x + 330, r.y + 400, 140, h);
    _ = ui.button(at, "tip", "Hover here", .{ .tip = "What this button does, in a sentence that is long enough to need a second line in the tooltip.", .shortcut = .{ .key = .s, .mods = .{ .ctrl = true } } });
    const p = Rect.init(r.x + 620, r.y + 400, 140, h);
    if (ui.button(p, "pop", "Popover", .{})) ui.openPopover("popover", ui.id("pop"));
    if (ui.popover("popover", p, 220, 80, .{ .name = "Note" })) |in| {
        defer ui.endPopover();
        _ = basic.paragraph(ui, in, "A popover holds anything: text, fields, buttons.", .{});
        _ = ui.button(Rect.init(in.x, in.bottom() - h, 90, h), "done", "Done", .{ .kind = .primary });
    }
    _ = ui.multiSelect(Rect.init(r.x + 900, r.y + 400, 300, ui.multiSelectHeight(300, &choices, &s.set)), "multi", &s.combo[1], &choices, &s.set, .{ .name = "Models" });
}

fn pickerPage(ui: *Ui, s: *State, r: Rect) void {
    var row = layout.row(r, .{ .gap = 14 });
    _ = ui.colorPicker(section(ui, layout.center(row.next(290), 290, 300), "Colour"), "color", &s.color_st, &s.color, .{});
    const area = section(ui, row.next(330), "Date");
    _ = ui.datePicker(Rect.init(area.x, area.y, area.w, ui.theme.control), "date", &s.date, .{ .time = true, .today = .{ .year = 2026, .month = 12, .day = 22 }, .min = .{ .year = 2026, .month = 12, .day = 3 } });
    var none: ?pickers.DateTime = null;
    _ = ui.datePicker(Rect.init(area.x, area.bottom() - 40, area.w, ui.theme.control), "none", &none, .{ .name = "Until" });
}

fn dialogs(ui: *Ui, s: *State, r: Rect) void {
    var row = layout.row(Rect.init(r.x, r.y, r.w, ui.theme.control), .{ .gap = 8 });
    if (ui.button(row.next(120), "open", "Dialog", .{})) s.dialog = true;
    if (ui.button(row.next(120), "ask", "Delete", .{ .kind = .danger })) s.confirm = true;
    if (ui.button(row.next(120), "side", "Side sheet", .{})) s.side = true;
    basic.label(ui, row.rest(), "The page below", .{ .muted = true });
    if (ui.dialog("dialog", &s.dialog, .{ .title = "Rename the chat", .width = 440, .height = 230 })) |d| {
        defer d.end();
        var c = layout.column(d.body, .{ .gap = 8 });
        const at = field(ui, &c, "Name", ui.theme.control);
        const x = ui.textField(at, "name", s.text[0].ref(), .{ .name = "New name", .select_all = true });
        var foot = layout.row(d.footer, .{ .gap = 8 });
        if (ui.button(foot.last(100), "save", "Save", .{ .kind = .primary }) or x.submitted) s.dialog = false;
        if (ui.button(foot.last(90), "cancel", "Cancel", .{})) s.dialog = false;
    }
    switch (ui.confirm("confirm", &s.confirm, .{ .title = "Delete 3 chats?", .text = "They and their files are removed from this computer. This cannot be undone.", .action = "Delete", .danger = true })) {
        .yes => s.chosen = 1,
        .no => s.chosen = 0,
        .waiting => {},
    }
    if (ui.sheet("sheet", &s.side, .{ .title = "Settings" })) |d| {
        defer d.end();
        _ = ui.toggle(Rect.init(d.body.x, d.body.y, d.body.w, ui.theme.row), "stream", "Stream", &s.on[0], .{ .end = true });
    }
}

/// A small picture to show in the gallery.
pub fn picture(px: *[96 * 64 * 4]u8) void {
    for (0..64) |y| for (0..96) |x| {
        const p = px[(y * 96 + x) * 4 ..][0..4];
        const dx = @as(i32, @intCast(x)) - 70;
        const dy = @as(i32, @intCast(y)) - 18;
        const hill = y > 60 - (x * (96 - x)) / 100;
        p.* = if (dx * dx + dy * dy < 90) .{ 255, 214, 120, 255 } else if (hill) .{ 40, @intCast(90 + x / 2), 90, 255 } else .{ @intCast(60 + y * 2), 90, @intCast(200 - y), 255 };
    };
}
