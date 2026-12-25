//! Personas: who the user is in a chat with characters.
const std = @import("std");
const know = @import("studio_knowledge");
const card = @import("card.sig");
const values = know.json_value;

pub const Persona = struct {
    name: []const u8 = "",
    about: []const u8 = "",
    /// Where the picture is kept, or empty.
    picture: []const u8 = "",
    is_default: bool = false,
};

pub const Error = error{ NoName, TooLarge, Damaged, TextFull };

pub fn check(p: *const Persona) Error!void {
    if (std.mem.trim(u8, p.name, " \t\r\n").len == 0) return error.NoName;
    if (p.name.len > 4 * card.max_name or (std.unicode.utf8CountCodepoints(p.name) catch p.name.len) > card.max_name) return error.TooLarge;
    if ((std.unicode.utf8CountCodepoints(p.about) catch p.about.len) > card.max_text) return error.TooLarge;
}

pub fn write(p: *const Persona, w: *std.Io.Writer) (Error || std.Io.Writer.Error)!void {
    try check(p);
    inline for (.{ "name", "about", "picture" }, 0..) |f, i| {
        try w.writeAll((if (i == 0) "{" else ",") ++ "\"" ++ f ++ "\":");
        try know.chat_export.string(w, @field(p, f));
    }
    try w.print(",\"default\":{}}}", .{p.is_default});
}

pub fn read(raw: []const u8, memory: []u8) Error!Persona {
    if (!values.valid(raw)) return error.Damaged;
    const v = values.Value.of(raw);
    var a: values.Arena = .{ .buf = memory };
    const p: Persona = .{
        .name = try a.string(v.get("name")),
        .about = try a.string(v.get("about")),
        .picture = try a.string(v.get("picture")),
        .is_default = v.get("default").boolean() orelse false,
    };
    try check(&p);
    return p;
}

/// "Use as persona": what the card says of the character.
pub fn fromCard(c: *const card.Card) Persona {
    return .{ .name = c.get(.name), .about = c.get(.description) };
}

test "persona: write and read" {
    const testing = std.testing;
    var b: [256]u8 = undefined;
    var m: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&b);
    try write(&.{ .name = "\u{5d3}\u{5df}", .about = "a \"b\"", .is_default = true }, &w);
    const p = try read(w.buffered(), &m);
    try testing.expectEqualStrings("a \"b\"", p.about);
    try testing.expect(p.is_default);
    try testing.expectError(error.NoName, read("{}", &m));
}
