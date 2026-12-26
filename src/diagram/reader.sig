//! Reading the text of a diagram: lines, words, and what is wrong where.
const std = @import("std");
const color = @import("color.sig");
const graph = @import("graph.sig");

pub const Error = error{ Bad, TooLarge };

pub const Fault = struct { line: u32 = 0, what: []const u8 = "" };

pub const Reader = struct {
    src: []const u8,
    at: usize = 0,
    fault: *Fault,

    pub fn bad(r: *Reader, what: []const u8) Error {
        return r.badAt(r.at, what);
    }
    pub fn badAt(r: *Reader, at: usize, what: []const u8) Error {
        r.fault.* = .{ .line = 1 + @as(u32, @intCast(std.mem.countScalar(u8, r.src[0..@min(at, r.src.len)], '\n'))), .what = what };
        return error.Bad;
    }
    pub fn end(r: *const Reader) bool {
        return r.at >= r.src.len;
    }
    pub fn rest(r: *const Reader) []const u8 {
        return r.src[@min(r.at, r.src.len)..];
    }
    pub fn peek(r: *const Reader, ahead: usize) u8 {
        return if (r.at + ahead < r.src.len) r.src[r.at + ahead] else 0;
    }
    pub fn starts(r: *const Reader, s: []const u8) bool {
        return std.mem.startsWith(u8, r.rest(), s);
    }
    pub fn take(r: *Reader, s: []const u8) bool {
        if (!r.starts(s)) return false;
        r.at += s.len;
        return true;
    }
    /// A word on its own, in any case of letters.
    pub fn word(r: *Reader, s: []const u8) bool {
        const t = r.rest();
        if (!std.ascii.startsWithIgnoreCase(t, s)) return false;
        if (t.len > s.len and (std.ascii.isAlphanumeric(t[s.len]) or t[s.len] == '_' or t[s.len] == '-')) return false;
        r.at += s.len;
        return true;
    }
    /// How many of `c` follow; they are taken.
    pub fn run(r: *Reader, c: u8) usize {
        const from = r.at;
        while (r.peek(0) == c and !r.end()) r.at += 1;
        return r.at - from;
    }
    pub fn space(r: *Reader) void {
        while (!r.end() and (r.src[r.at] == ' ' or r.src[r.at] == '\t' or r.src[r.at] == '\r')) r.at += 1;
    }
    /// Also over line ends, `;` and comments.
    pub fn blank(r: *Reader) void {
        while (!r.end()) {
            switch (r.src[r.at]) {
                ' ', '\t', '\r', '\n', ';' => r.at += 1,
                '%' => if (r.starts("%%")) r.skipLine() else return,
                else => return,
            }
        }
    }
    pub fn skipLine(r: *Reader) void {
        r.at = std.mem.findScalarPos(u8, r.src, r.at, '\n') orelse r.src.len;
    }
    /// The rest of the line without a comment, trimmed.
    pub fn line(r: *Reader) []const u8 {
        const from = r.at;
        r.skipLine();
        var s = r.src[from..r.at];
        if (std.mem.find(u8, s, " %%")) |c| s = s[0..c];
        return std.mem.trim(u8, s, " \t\r");
    }
    /// The next line that says something; null at the end.
    pub fn nextLine(r: *Reader) ?[]const u8 {
        while (!r.end()) {
            const s = r.line();
            if (r.at < r.src.len) r.at += 1;
            if (s.len > 0 and !std.mem.startsWith(u8, s, "%%")) return s;
        }
        return null;
    }
};

/// `first` if the line is that word or goes on after a space: what follows.
pub fn after(line: []const u8, first: []const u8) ?[]const u8 {
    if (!std.ascii.startsWithIgnoreCase(line, first)) return null;
    if (line.len == first.len) return "";
    const c = line[first.len];
    if (c != ' ' and c != '\t' and c != ':') return null;
    return std.mem.trim(u8, line[first.len + 1 ..], " \t");
}

pub fn unquote(s: []const u8) []const u8 {
    const t = std.mem.trim(u8, s, " \t\r\n");
    return if (t.len >= 2 and t[0] == '"' and t[t.len - 1] == '"') t[1 .. t.len - 1] else t;
}

/// `fill:#fff,stroke:red,...`; what is not known here is left out.
pub fn style(s: []const u8) graph.Style {
    var out: graph.Style = .{};
    var i: usize = 0;
    while (i < s.len) {
        // Commas inside brackets do not end a value.
        var e = i;
        var deep: usize = 0;
        while (e < s.len) : (e += 1) switch (s[e]) {
            '(' => deep += 1,
            ')' => deep -|= 1,
            ',', ';' => if (deep == 0) break,
            else => {},
        };
        const item = s[i..e];
        i = e + 1;
        const c = std.mem.findScalar(u8, item, ':') orelse continue;
        const name = std.mem.trim(u8, item[0..c], " \t");
        var value = std.mem.trim(u8, item[c + 1 ..], " \t");
        if (std.mem.endsWith(u8, value, "!important")) value = std.mem.trim(u8, value[0 .. value.len - 10], " ");
        if (std.mem.eql(u8, name, "fill")) {
            if (color.parse(value)) |x| if (x.a > 0.3) {
                out.fill = x.rgb;
            };
        } else if (std.mem.eql(u8, name, "stroke")) {
            if (color.parse(value)) |x| if (x.a > 0) {
                out.line = x.rgb;
            };
        } else if (std.mem.eql(u8, name, "color")) {
            if (color.parse(value)) |x| out.text = x.rgb;
        } else if (std.mem.eql(u8, name, "stroke-width")) {
            const v = if (std.mem.endsWith(u8, value, "px")) value[0 .. value.len - 2] else value;
            if (std.fmt.parseFloat(f32, v)) |x| {
                if (x >= 0 and x < 100) out.thick = std.math.clamp(x, 0.5, 8);
            } else |_| {}
        } else if (std.mem.eql(u8, name, "stroke-dasharray")) out.dashed = !std.mem.eql(u8, value, "0") and !std.mem.eql(u8, value, "none");
    }
    return out;
}

/// `classDef name style` and which node has which class.
pub const Classes = struct {
    names: [64][]const u8 = undefined,
    styles: [64]graph.Style = undefined,
    n: usize = 0,

    pub fn define(c: *Classes, line: []const u8) Error!void {
        const sp = std.mem.findAny(u8, line, " \t") orelse return;
        var it = std.mem.tokenizeScalar(u8, line[0..sp], ',');
        while (it.next()) |name| {
            if (c.n == c.names.len) return error.TooLarge;
            c.names[c.n] = name;
            c.styles[c.n] = style(line[sp + 1 ..]);
            c.n += 1;
        }
    }
    pub fn get(c: *const Classes, name: []const u8) ?graph.Style {
        var i = c.n;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, c.names[i], name)) return c.styles[i];
        }
        return null;
    }
};

test "a style" {
    const s = style("fill:#f9f, stroke : rgb(1,2,3),stroke-width:4px,color:white,stroke-dasharray: 5 5,x:y,stroke-width:abc");
    try std.testing.expectEqual(@as(?u24, 0xFF99FF), s.fill);
    try std.testing.expectEqual(@as(?u24, 0x010203), s.line);
    try std.testing.expectEqual(@as(?f32, 4), s.thick);
    try std.testing.expectEqual(@as(?bool, true), s.dashed);
}
