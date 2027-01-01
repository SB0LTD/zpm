//! What happens to an interface, as one `Event` type: tests feed it by hand,
//! platform/app_window.sig makes it from Windows messages. No platform, no
//! state, no clock (time comes in with `tick`).
//!
//! Positions are logical pixels from the top left of the window. Slices
//! (text, dropped files) belong to the sender and hold until the next event
//! is asked for: copy what is kept. All text is valid UTF-8.

const std = @import("std");
const builtin = @import("builtin");

/// Keys are written as on the keyboard of a Mac.
const mac = builtin.os.tag == .macos;

pub const Mods = packed struct(u8) {
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,
    /// The Windows (or Command) key.
    super: bool = false,
    /// The right Alt key that types on many layouts. Then ctrl and alt are
    /// not set, so a typed "@" is no shortcut.
    altgr: bool = false,
    _: u3 = 0,

    pub const none = Mods{};

    pub fn eql(a: Mods, b: Mods) bool {
        return @as(u8, @bitCast(a)) == @as(u8, @bitCast(b));
    }
};

pub const Button = enum(u8) { left, right, middle, back, forward };

/// Which buttons are down.
pub const Buttons = packed struct(u8) {
    left: bool = false,
    right: bool = false,
    middle: bool = false,
    back: bool = false,
    forward: bool = false,
    _: u3 = 0,

    pub fn with(b: Buttons, which: Button, down: bool) Buttons {
        const bit = @as(u8, 1) << @intCast(@intFromEnum(which));
        const v: u8 = @bitCast(b);
        return @bitCast(if (down) v | bit else v & ~bit);
    }
    pub fn any(b: Buttons) bool {
        return @as(u8, @bitCast(b)) != 0;
    }
};

/// Keys by what they mean on the user's layout: letters and digits by the
/// character they type unshifted, the others by position on a US keyboard.
pub const Key = enum(u8) {
    unknown,
    a, b, c, d, e, f, g, h, i, j, k, l, m, n, o, p, q, r, s, t, u, v, w, x, y, z,
    @"0", @"1", @"2", @"3", @"4", @"5", @"6", @"7", @"8", @"9",
    f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12,
    enter, escape, backspace, tab, space, delete, insert,
    left, right, up, down, home, end, page_up, page_down,
    minus, equal, left_bracket, right_bracket, backslash, semicolon, apostrophe, grave, comma, period, slash,
    pad_enter, pad_add, pad_subtract, pad_multiply, pad_divide,
    shift, control, alt, super, caps_lock, menu, print_screen, pause,

    /// What to show for it: on a Mac the signs of its keyboard.
    pub fn name(key: Key) []const u8 {
        return if (mac) key.sign() orelse key.plain() else key.plain();
    }
    /// Null: a Mac keyboard shows the letter or the word.
    fn sign(key: Key) ?[]const u8 {
        return switch (key) {
            .enter, .pad_enter => "\u{23CE}",
            .escape => "\u{238B}",
            .backspace => "\u{232B}",
            .delete => "\u{2326}",
            .tab => "\u{21E5}",
            .left => "\u{2190}",
            .right => "\u{2192}",
            .up => "\u{2191}",
            .down => "\u{2193}",
            .home => "\u{2196}",
            .end => "\u{2198}",
            .page_up => "\u{21DE}",
            .page_down => "\u{21DF}",
            else => null,
        };
    }
    /// "Ctrl+Shift+P" style names, the same on every system: for files.
    pub fn plain(key: Key) []const u8 {
        return switch (key) {
            .enter, .pad_enter => "Enter",
            .escape => "Esc",
            .backspace => "Backspace",
            .tab => "Tab",
            .space => "Space",
            .delete => "Del",
            .insert => "Ins",
            .left => "Left",
            .right => "Right",
            .up => "Up",
            .down => "Down",
            .home => "Home",
            .end => "End",
            .page_up => "PgUp",
            .page_down => "PgDn",
            .minus, .pad_subtract => "-",
            .equal => "=",
            .pad_add => "+",
            .pad_multiply => "*",
            .pad_divide, .slash => "/",
            .left_bracket => "[",
            .right_bracket => "]",
            .backslash => "\\",
            .semicolon => ";",
            .apostrophe => "'",
            .grave => "`",
            .comma => ",",
            .period => ".",
            .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12 => fkeys[@intFromEnum(key) - @intFromEnum(Key.f1)],
            else => blk: {
                const tag = @tagName(key);
                break :blk if (tag.len == 1 and tag[0] >= 'a' and tag[0] <= 'z') upper[tag[0] - 'a' ..][0..1] else tag;
            },
        };
    }
    const fkeys = [_][]const u8{ "F1", "F2", "F3", "F4", "F5", "F6", "F7", "F8", "F9", "F10", "F11", "F12" };
    const upper = "ABCDEFGHIJKLMNOPQRSTUVWXYZ";
};

pub const KeyPress = struct {
    key: Key,
    mods: Mods = .{},
    /// The key is held down and repeats.
    repeat: bool = false,

    /// Exactly this key with exactly these modifiers.
    pub fn is(p: KeyPress, mods: Mods, key: Key) bool {
        return p.key == key and p.mods.eql(mods);
    }
};

pub const MouseMove = struct { x: f32, y: f32, buttons: Buttons = .{}, mods: Mods = .{} };
pub const MouseButton = struct {
    x: f32,
    y: f32,
    button: Button = .left,
    /// 1 for a click, 2 for a double click, 3 for a triple; then 1 again.
    clicks: u8 = 1,
    mods: Mods = .{},
};
/// Positive `dy`: the wheel turned away from the user, the content moves
/// down (scroll offset gets smaller). Positive `dx`: to the right. In
/// notches; touchpads send fractions.
pub const Wheel = struct { x: f32, y: f32, dx: f32 = 0, dy: f32 = 0, mods: Mods = .{} };
/// Text an input method is still working on: show it at the caret,
/// underlined, without putting it into the document. Empty: it ended.
pub const Preedit = struct {
    text: []const u8,
    /// Caret inside `text`, a byte offset.
    cursor: usize = 0,
};
pub const Drop = struct { x: f32, y: f32, files: []const []const u8 };
/// The window's inside, in logical pixels, and device pixels per logical one.
pub const Resize = struct { w: f32, h: f32, scale: f32 };
/// A picture from the clipboard is there: read it with the window's
/// clipboard call.
pub const PasteImage = struct { w: u32, h: u32 };

pub const Event = union(enum) {
    mouse_move: MouseMove,
    mouse_down: MouseButton,
    mouse_up: MouseButton,
    /// The pointer left the window.
    mouse_leave,
    /// The buttons were taken away (another window took the mouse): stop
    /// dragging without acting.
    mouse_cancel,
    wheel: Wheel,
    key_down: KeyPress,
    key_up: KeyPress,
    /// Characters typed (never control characters; those are keys).
    text: []const u8,
    ime_preedit: Preedit,
    /// The input method's finished text: insert it.
    ime_commit: []const u8,
    /// Ctrl+V or Shift+Insert: the clipboard's text, line ends as "\n".
    paste: []const u8,
    paste_image: PasteImage,
    /// Files were copied in the file manager and pasted here.
    paste_files: []const []const u8,
    drop: Drop,
    /// The window got (true) or lost the keyboard.
    focus: bool,
    resize: Resize,
    /// Another monitor or DPI: `resize` follows if the size changed too.
    scale: f32,
    minimized: bool,
    maximized: bool,
    /// The user wants the window closed; nothing has closed yet.
    close,
    /// The current time, once per frame.
    tick: u64,
    /// A timer the window was asked for.
    timer: u32,
    /// Another thread woke the window's loop.
    wake,
    /// A tray menu entry's id.
    menu: u32,
    /// The tray icon was clicked.
    tray,
    /// A paste or a drop that could not be taken: say so.
    transfer_failed: TransferFailure,
};

pub const TransferFailure = enum {
    /// Another program holds the clipboard.
    busy,
    /// More than the window's transfer buffer holds.
    too_large,
    /// Nothing in it that this window can take.
    unsupported,
};

/// A shortcut such as Ctrl+Shift+P.
pub const Shortcut = struct {
    key: Key,
    mods: Mods = .{ .ctrl = true },

    pub fn matches(s: Shortcut, e: Event) bool {
        return switch (e) {
            .key_down => |p| p.is(s.mods, s.key),
            else => false,
        };
    }

    const Part = struct { on: bool, name: []const u8 };

    /// To show: "Ctrl+Shift+P" into `buf` (32 bytes always do). On a Mac the
    /// signs in its own order and without a plus; Command arrives as `ctrl`
    /// there and the Control key as `super`.
    pub fn text(s: Shortcut, buf: []u8) error{NoSpaceLeft}![]const u8 {
        if (!mac) return s.stored(buf);
        return join(buf, &.{
            .{ .on = s.mods.super, .name = "\u{2303}" },
            .{ .on = s.mods.alt, .name = "\u{2325}" },
            .{ .on = s.mods.shift, .name = "\u{21E7}" },
            .{ .on = s.mods.ctrl, .name = "\u{2318}" },
            .{ .on = true, .name = s.key.name() },
        });
    }
    /// To keep in a file: "Ctrl+Shift+P" on every system.
    pub fn stored(s: Shortcut, buf: []u8) error{NoSpaceLeft}![]const u8 {
        return join(buf, &.{
            .{ .on = s.mods.ctrl, .name = "Ctrl+" },
            .{ .on = s.mods.alt, .name = "Alt+" },
            .{ .on = s.mods.shift, .name = "Shift+" },
            .{ .on = s.mods.super, .name = "Win+" },
            .{ .on = true, .name = s.key.plain() },
        });
    }
    fn join(buf: []u8, parts: []const Part) error{NoSpaceLeft}![]const u8 {
        var n: usize = 0;
        for (parts) |p| {
            if (!p.on) continue;
            if (buf.len - n < p.name.len) return error.NoSpaceLeft;
            @memcpy(buf[n..][0..p.name.len], p.name);
            n += p.name.len;
        }
        return buf[0..n];
    }
};

test "shortcuts match exactly and name themselves" {
    const s = Shortcut{ .key = .p, .mods = .{ .ctrl = true, .shift = true } };
    try std.testing.expect(s.matches(.{ .key_down = .{ .key = .p, .mods = .{ .ctrl = true, .shift = true } } }));
    try std.testing.expect(!s.matches(.{ .key_down = .{ .key = .p, .mods = .{ .ctrl = true } } }));
    try std.testing.expect(!s.matches(.{ .key_up = .{ .key = .p, .mods = .{ .ctrl = true, .shift = true } } }));
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("Ctrl+Shift+P", try s.stored(&buf));
    try std.testing.expectEqualStrings(if (mac) "\u{21E7}\u{2318}P" else "Ctrl+Shift+P", try s.text(&buf));
    try std.testing.expectEqualStrings("Enter", Key.enter.plain());
    try std.testing.expectEqualStrings(if (mac) "\u{23CE}" else "Enter", Key.enter.name());
    try std.testing.expectEqualStrings("F5", Key.f5.name());
    try std.testing.expectError(error.NoSpaceLeft, s.text(buf[0..6]));
}

test "buttons" {
    var b = Buttons{};
    b = b.with(.left, true).with(.back, true);
    try std.testing.expect(b.left and b.back and b.any());
    try std.testing.expect(!b.with(.left, false).with(.back, false).any());
}
