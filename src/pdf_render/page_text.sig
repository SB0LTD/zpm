//! The text of PDF pages as a person would read it: characters found through
//! ToUnicode, the font's encoding, glyph names or the Type 1 font program;
//! words, lines and paragraphs found from where the glyphs stand; Hebrew and
//! Arabic turned from the order they are drawn in to the order they are read
//! in. Each page says whether it has text, is only a picture, or has letters
//! that cannot be told.
//!
//! Text comes in the order the page draws it, which keeps columns apart in
//! nearly all files; there is no analysis of the page's layout.
const std = @import("std");
const document = @import("document.sig");
const tables = @import("font_tables.sig");

const Document = document.Document;
const Lexer = document.Lexer;
const Value = document.Value;

pub const Error = document.Error || error{ TooManyGlyphs, Cancelled };

pub const Status = enum(u8) {
    text,
    /// Nothing on it.
    empty,
    /// Pictures and no text: needs character recognition.
    scan,
    /// Text whose font does not say which letters it shows.
    unreadable,
};

pub const Heading = struct { start: u32, end: u32, size: f32 };

pub const PageText = struct {
    text: []const u8 = "",
    /// Short lines set clearly larger than the page's body text.
    headings: []const Heading = &.{},
    status: Status = .empty,
    /// Glyphs shown.
    glyphs: u32 = 0,
    /// Of those, the ones no letter is known for; U+FFFD in the text.
    unknown: u32 = 0,
    /// Read with an assumed encoding because the file names none.
    guessed: u32 = 0,
    pictures: u32 = 0,
    /// Part of the page's content could not be read.
    damaged: bool = false,
};

pub const Glyph = struct {
    /// Along the line and across it, in page units.
    from: f32,
    to: f32,
    across: f32,
    size: f32,
    /// A code point, or `many` and a place in `cps`.
    text: u32,
    /// Direction of the line in degrees.
    turn: u16,
    owner: u16 = 0,
};

pub const Range = struct { lo: u32, hi: u32, value: u32, extra: f32 = 0 };

pub const Memory = struct {
    /// Unpacked page contents, forms within them included.
    content: []u8,
    fonts: []Font,
    ranges: []Range,
    cps: []u32,
    glyphs: []Glyph,
    /// As long as `glyphs`.
    order: []Glyph,
    headings: []Heading,
};

/// Static storage of a usual size: about 60 MB.
pub fn Storage(comptime max_objects: usize, comptime content_bytes: usize) type {
    return struct {
        entries: [max_objects]document.Entry,
        pages: [20_000]document.Page,
        streams: [16 * 1024]document.PackedStream,
        object_text: [content_bytes]u8,
        content: [content_bytes]u8,
        fonts: [256]Font,
        ranges: [128 * 1024]Range,
        cps: [128 * 1024]u32,
        glyphs: [128 * 1024]Glyph,
        order: [128 * 1024]Glyph,
        headings: [256]Heading,

        pub fn documentMemory(self: *@This()) document.Memory {
            return .{ .entries = &self.entries, .pages = &self.pages, .streams = &self.streams, .object_text = &self.object_text };
        }
        pub fn textMemory(self: *@This()) Memory {
            return .{ .content = &self.content, .fonts = &self.fonts, .ranges = &self.ranges, .cps = &self.cps, .glyphs = &self.glyphs, .order = &self.order, .headings = &self.headings };
        }
    };
}

const many: u32 = 1 << 31;
const no_text: u32 = 0;
const replacement: u32 = 0xFFFD;

fn many_(at: usize, len: usize) u32 {
    return many | (@as(u32, @intCast(at)) << 8) | @as(u32, @intCast(len));
}

const Slice = struct { at: u32 = 0, len: u32 = 0 };

pub const Font = struct {
    key: usize = 0,
    composite: bool = false,
    vertical: bool = false,
    guessed: bool = false,
    codes: enum { one, two, utf16, mixed, listed } = .one,
    /// ToUnicode, by code.
    unicode: Slice = .{},
    /// Code to CID, code spaces (value = bytes), CID widths.
    cids: Slice = .{},
    spaces: Slice = .{},
    widths: Slice = .{},
    default_width: f32 = 0,
    /// Fonts of one byte: the letter and the width in thousandths.
    letters: [256]u32 = @splat(0),
    width: [256]f32 = @splat(0),
};

const Matrix = [6]f64;
const identity: Matrix = .{ 1, 0, 0, 1, 0, 0 };

/// a, then b.
fn mul(a: Matrix, b: Matrix) Matrix {
    return .{
        a[0] * b[0] + a[1] * b[2],        a[0] * b[1] + a[1] * b[3],
        a[2] * b[0] + a[3] * b[2],        a[2] * b[1] + a[3] * b[3],
        a[4] * b[0] + a[5] * b[2] + b[4], a[4] * b[1] + a[5] * b[3] + b[5],
    };
}

const State = struct {
    ctm: Matrix = identity,
    font: []const u8 = "",
    size: f64 = 0,
    char_space: f64 = 0,
    word_space: f64 = 0,
    stretch: f64 = 1,
    leading: f64 = 0,
    rise: f64 = 0,
};

pub const Reader = struct {
    doc: *Document,
    mem: Memory,
    font_count: usize = 0,
    range_count: usize = 0,
    cp_count: usize = 0,
    /// `cps` before this belong to fonts, after it to the page.
    page_cps: usize = 0,
    glyph_count: usize = 0,
    result: PageText = .{},
    content_used: usize = 0,
    /// ActualText in force: what the next glyph says, and at which depth it began.
    actual: ?u32 = null,
    actual_depth: usize = 0,
    actual_used: bool = false,
    marks: usize = 0,
    turned_votes: i32 = 0,

    pub fn init(doc: *Document, mem: Memory) Reader {
        return .{ .doc = doc, .mem = mem };
    }

    /// Text of page `index` in `out`. A damaged part is reported in the
    /// result; errors are for limits and for `out` being too small.
    pub fn read(self: *Reader, index: usize, out: []u8) Error!PageText {
        const page = self.doc.pages()[index];
        self.glyph_count = 0;
        self.result = .{};
        self.content_used = 0;
        self.actual = null;
        self.marks = 0;
        self.page_cps = self.cp_count;
        defer self.cp_count = self.page_cps;
        const content = self.pageContent(page.dict) catch |err| switch (err) {
            error.Damaged, error.UnsupportedFilter => "",
            else => return err,
        };
        self.run(content, page.resources, .{}, 0) catch |err| switch (err) {
            error.Damaged, error.UnsupportedFilter => self.result.damaged = true,
            else => return err,
        };
        const r = &self.result;
        r.glyphs = @intCast(self.glyph_count);
        if (self.glyph_count > 0) {
            r.status = .text;
            if (r.unknown * 2 > r.glyphs) {
                r.status = .unreadable;
            } else {
                r.text = try self.layOut(out);
                if (std.mem.trim(u8, r.text, " \n\t").len == 0) {
                    r.text = "";
                    r.status = if (r.pictures > 0) .scan else .empty;
                }
            }
        } else if (r.pictures > 0) {
            r.status = .scan;
        } else if (r.damaged) r.status = .unreadable;
        return r.*;
    }

    fn pageContent(self: *Reader, page: []const u8) Error![]const u8 {
        const v = try self.doc.getRaw(page, "Contents");
        const first = try self.doc.resolve(v);
        var l: Lexer = .{ .s = if (first == .array) first.array else "" };
        var one: ?Value = if (first == .array) null else v;
        const start = self.content_used;
        while (one orelse l.next()) |ref| {
            defer one = null;
            if (ref != .ref) {
                if (one != null) break;
                continue;
            }
            const o = self.doc.object(ref.ref) catch |err| switch (err) {
                error.Damaged => {
                    self.result.damaged = true;
                    continue;
                },
                else => return err,
            };
            if (o.stream == null) {
                if (one != null) break;
                continue;
            }
            if (self.content_used == self.mem.content.len) return error.TooLarge;
            const part = self.doc.unpack(o, self.mem.content[self.content_used..]) catch |err| switch (err) {
                error.Damaged, error.UnsupportedFilter => {
                    self.result.damaged = true;
                    continue;
                },
                else => return err,
            };
            self.content_used += part.len;
            if (self.content_used == self.mem.content.len) return error.TooLarge;
            // Parts are joined as if by white space.
            self.mem.content[self.content_used] = '\n';
            self.content_used += 1;
            if (one != null) break;
        }
        return self.mem.content[start..self.content_used];
    }

    // ── Operators ──

    fn run(self: *Reader, content: []const u8, resources: []const u8, start: State, depth: usize) Error!void {
        var stack: [32]State = undefined;
        var level: usize = 0;
        var s = start;
        var tm = identity;
        var line = identity;
        var args: [8]Value = undefined;
        var n: usize = 0;
        var l: Lexer = .{ .s = content, .refs = false };
        try self.doc.charge(content.len);
        while (l.next()) |v| {
            if (v != .word) {
                if (n == args.len) {
                    std.mem.copyForwards(Value, args[0 .. args.len - 1], args[1..]);
                    n -= 1;
                }
                args[n] = v;
                n += 1;
                continue;
            }
            defer n = 0;
            const a = args[0..n];
            const op = v.word;
            const eq = std.mem.eql;
            if (eq(u8, op, "q")) {
                // Beyond the array the oldest state is kept, not the newest.
                if (level < stack.len) stack[level] = s;
                level += 1;
            } else if (eq(u8, op, "Q")) {
                if (level > 0) {
                    level -= 1;
                    if (level < stack.len) s = stack[level];
                }
            } else if (eq(u8, op, "cm")) {
                if (numbers(6, a)) |m| s.ctm = mul(m, s.ctm);
            } else if (eq(u8, op, "BT")) {
                tm = identity;
                line = identity;
            } else if (eq(u8, op, "Tf")) {
                if (n >= 2 and a[n - 2] == .name and a[n - 1] == .number) {
                    s.size = a[n - 1].number;
                    s.font = self.namedDict(resources, "Font", a[n - 2].name) catch |err| switch (err) {
                        error.Damaged => "",
                        else => return err,
                    };
                }
            } else if (eq(u8, op, "Tc")) {
                if (numbers(1, a)) |x| s.char_space = x[0];
            } else if (eq(u8, op, "Tw")) {
                if (numbers(1, a)) |x| s.word_space = x[0];
            } else if (eq(u8, op, "Tz")) {
                if (numbers(1, a)) |x| s.stretch = x[0] / 100;
            } else if (eq(u8, op, "TL")) {
                if (numbers(1, a)) |x| s.leading = x[0];
            } else if (eq(u8, op, "Ts")) {
                if (numbers(1, a)) |x| s.rise = x[0];
            } else if (eq(u8, op, "Td") or eq(u8, op, "TD")) {
                if (numbers(2, a)) |x| {
                    if (op[1] == 'D') s.leading = -x[1];
                    line = mul(.{ 1, 0, 0, 1, x[0], x[1] }, line);
                    tm = line;
                }
            } else if (eq(u8, op, "Tm")) {
                if (numbers(6, a)) |m| {
                    line = m;
                    tm = m;
                }
            } else if (eq(u8, op, "T*")) {
                line = mul(.{ 1, 0, 0, 1, 0, -s.leading }, line);
                tm = line;
            } else if (eq(u8, op, "Tj") or eq(u8, op, "'") or eq(u8, op, "\"")) {
                if (op[0] != 'T') {
                    if (op[0] == '"') if (numbers(2, a[0..@min(n, 2)])) |x| {
                        s.word_space = x[0];
                        s.char_space = x[1];
                    };
                    line = mul(.{ 1, 0, 0, 1, 0, -s.leading }, line);
                    tm = line;
                }
                if (n > 0 and a[n - 1] == .string) try self.show(&s, &tm, a[n - 1].string);
            } else if (eq(u8, op, "TJ")) {
                if (n > 0 and a[n - 1] == .array) {
                    var parts: Lexer = .{ .s = a[n - 1].array, .refs = false };
                    const vertical = if (try self.fontOf(s.font)) |f| f.vertical else false;
                    while (parts.next()) |p| switch (p) {
                        .string => |str| try self.show(&s, &tm, str),
                        .number => |x| {
                            const by = -x / 1000 * s.size;
                            tm = mul(if (vertical) .{ 1, 0, 0, 1, 0, by } else .{ 1, 0, 0, 1, by * s.stretch, 0 }, tm);
                        },
                        else => {},
                    };
                }
            } else if (eq(u8, op, "Do")) {
                if (n > 0 and a[n - 1] == .name) try self.paint(resources, a[n - 1].name, s, depth);
            } else if (eq(u8, op, "BI")) {
                self.result.pictures += 1;
                skipInlineImage(&l);
            } else if (eq(u8, op, "BDC") or eq(u8, op, "BMC")) {
                self.marks += 1;
                if (op[1] == 'D' and self.actual == null and n > 0) {
                    const props = switch (a[n - 1]) {
                        .dict => |d| d,
                        .name => |name| self.namedDict(resources, "Properties", name) catch "",
                        else => "",
                    };
                    const t: Value = if (props.len == 0) .none else self.doc.get(props, "ActualText") catch .none;
                    if (t == .string) {
                        self.actual = try self.textString(t.string);
                        self.actual_depth = self.marks;
                        self.actual_used = false;
                    }
                }
            } else if (eq(u8, op, "EMC")) {
                if (self.actual != null and self.marks <= self.actual_depth) self.actual = null;
                self.marks -|= 1;
            }
        }
    }

    fn numbers(comptime count: usize, a: []const Value) ?[count]f64 {
        if (a.len < count) return null;
        var out: [count]f64 = undefined;
        for (a[a.len - count ..], &out) |v, *o| {
            if (v != .number) return null;
            o.* = std.math.clamp(v.number, -1e12, 1e12);
        }
        return out;
    }

    fn namedDict(self: *Reader, resources: []const u8, kind: []const u8, name: []const u8) Error![]const u8 {
        const group = try self.doc.getDict(resources, kind);
        return self.doc.getDict(group, name);
    }

    fn paint(self: *Reader, resources: []const u8, name: []const u8, state: State, depth: usize) Error!void {
        const group = try self.doc.getDict(resources, "XObject");
        const ref = try self.doc.getRaw(group, name);
        if (ref != .ref) return;
        const o = self.doc.object(ref.ref) catch |err| switch (err) {
            error.Damaged => return,
            else => return err,
        };
        const kind = try self.doc.get(o.dict(), "Subtype");
        if (kind != .name) return;
        if (document.nameIs(kind.name, "Image")) {
            self.result.pictures += 1;
            return;
        }
        if (!document.nameIs(kind.name, "Form") or depth >= 12) return;
        const keep = self.content_used;
        defer self.content_used = keep;
        const content = self.doc.unpack(o, self.mem.content[keep..]) catch |err| switch (err) {
            error.Damaged, error.UnsupportedFilter => {
                self.result.damaged = true;
                return;
            },
            else => return err,
        };
        self.content_used += content.len;
        var inner = state;
        const m = try self.doc.get(o.dict(), "Matrix");
        if (m == .array) if (matrix(m.array)) |x| {
            inner.ctm = mul(x, state.ctm);
        };
        const own = try self.doc.getDict(o.dict(), "Resources");
        try self.run(content, if (own.len > 0) own else resources, inner, depth + 1);
    }

    fn matrix(array: []const u8) ?Matrix {
        var l: Lexer = .{ .s = array };
        var v: [6]Value = undefined;
        for (&v) |*x| x.* = l.next() orelse return null;
        return numbers(6, &v);
    }

    fn skipInlineImage(l: *Lexer) void {
        // Its data follows "ID" and one space, and may hold any bytes.
        while (l.next()) |v| if (v == .word and std.mem.eql(u8, v.word, "ID")) break;
        var i = l.i + 1;
        while (std.mem.findPos(u8, l.s, @min(i, l.s.len), "EI")) |at| {
            i = at + 2;
            if (!document.isSpace(l.s[at - 1]) or (i < l.s.len and !document.isSpace(l.s[i]))) continue;
            // Followed by readable operators, not by more picture.
            const plain = for (l.s[i..@min(l.s.len, i + 12)]) |c| {
                if (c >= 127 or (c < 32 and !document.isSpace(c))) break false;
            } else true;
            if (plain) break;
        } else i = l.s.len;
        l.i = i;
    }

    fn show(self: *Reader, s: *const State, tm: *Matrix, str: document.String) Error!void {
        const font = try self.fontOf(s.font) orelse return;
        var it = str.iterator();
        while (self.nextCode(font, &it)) |code| {
            const width: f64 = if (font.composite)
                self.widthOf(font, self.cidOf(font, code.value))
            else
                font.width[code.value & 255];
            const text = self.letterOf(font, code.value);
            const m = mul(tm.*, s.ctm);
            const dir: [2]f64 = if (font.vertical) .{ -m[2], -m[3] } else .{ m[0], m[1] };
            const len = @sqrt(dir[0] * dir[0] + dir[1] * dir[1]);
            const tall = @sqrt(m[2] * m[2] + m[3] * m[3]) * @abs(s.size);
            const space = s.char_space + if (code.len == 1 and code.value == 32) s.word_space else 0;
            const advance = if (font.vertical) -(s.size) + space else (width / 1000 * s.size + space) * s.stretch;
            if (len > 0 and tall > 0 and len < 1e9 and tall < 1e9) {
                const ux = dir[0] / len;
                const uy = dir[1] / len;
                const x = s.rise * m[2] + m[4];
                const y = s.rise * m[3] + m[5];
                const from = x * ux + y * uy;
                // Even letter spacing belongs to the letters, not to gaps.
                const wide = if (font.vertical) @abs(s.size) else (width / 1000 * s.size + @max(0, s.char_space)) * s.stretch;
                var turn: i32 = @round(std.math.atan2(uy, ux) * 180 / std.math.pi);
                if (turn < 0) turn += 360;
                if (@abs(from) < 1e9 and @abs(wide * len) < 1e9) try self.add(.{
                    .from = @floatCast(@min(from, from + wide * len)),
                    .to = @floatCast(@max(from, from + wide * len)),
                    .across = @floatCast(y * ux - x * uy),
                    .size = @floatCast(tall),
                    .text = text,
                    .turn = @intCast(@mod(turn, 360)),
                }, font.guessed);
            }
            tm.* = mul(if (font.vertical) .{ 1, 0, 0, 1, 0, advance } else .{ 1, 0, 0, 1, advance, 0 }, tm.*);
        }
    }

    fn add(self: *Reader, glyph: Glyph, guessed: bool) Error!void {
        var g = glyph;
        if (self.actual) |t| {
            if (self.actual_used) {
                if (self.glyph_count > 0) {
                    const last = &self.mem.glyphs[self.glyph_count - 1];
                    if (last.turn == g.turn and @abs(last.across - g.across) < g.size) {
                        last.from = @min(last.from, g.from);
                        last.to = @max(last.to, g.to);
                    }
                }
                return;
            }
            self.actual_used = true;
            g.text = t;
            if (t == no_text) return;
        } else if (g.text == no_text) {
            g.text = replacement;
            self.result.unknown += 1;
        } else if (guessed) self.result.guessed += 1;
        if (self.glyph_count == self.mem.glyphs.len) return error.TooManyGlyphs;
        self.mem.glyphs[self.glyph_count] = g;
        self.glyph_count += 1;
    }

    // ── Fonts ──

    fn fontOf(self: *Reader, dict: []const u8) Error!?*const Font {
        if (dict.len == 0) return null;
        const key = @intFromPtr(dict.ptr);
        for (self.mem.fonts[0..self.font_count]) |*f| if (f.key == key) return f;
        const before = .{ self.range_count, self.cp_count };
        self.loadFont(dict) catch |err| switch (err) {
            // Out of room: forget the fonts read so far, once.
            error.FontsFull => {
                self.font_count = 0;
                self.range_count = 0;
                // Text already on the page keeps its place.
                if (self.glyph_count == 0 and self.actual == null) {
                    self.cp_count = 0;
                    self.page_cps = 0;
                } else self.cp_count = before[1];
                self.loadFont(dict) catch |again| switch (again) {
                    error.FontsFull => return error.TooLarge,
                    else => |e| return e,
                };
            },
            else => |e| return e,
        };
        self.page_cps = @max(self.page_cps, self.cp_count);
        return &self.mem.fonts[self.font_count - 1];
    }

    const FontError = Error || error{FontsFull};

    fn addRange(self: *Reader, r: Range) FontError!void {
        if (self.range_count == self.mem.ranges.len) return error.FontsFull;
        self.mem.ranges[self.range_count] = r;
        self.range_count += 1;
    }

    fn addCps(self: *Reader, cps: []const u32) FontError!u32 {
        if (cps.len == 0) return no_text;
        if (cps.len == 1) return cps[0];
        const n = @min(cps.len, 255);
        if (n > self.mem.cps.len - self.cp_count or self.cp_count >= 1 << 23) return error.FontsFull;
        @memcpy(self.mem.cps[self.cp_count..][0..n], cps[0..n]);
        defer self.cp_count += n;
        return many_(self.cp_count, n);
    }

    fn finishRanges(self: *Reader, start: usize) Slice {
        const part = self.mem.ranges[start..self.range_count];
        std.sort.block(Range, part, {}, struct {
            fn less(_: void, a: Range, b: Range) bool {
                return a.lo < b.lo;
            }
        }.less);
        return .{ .at = @intCast(start), .len = @intCast(part.len) };
    }

    fn rangeOf(self: *const Reader, s: Slice, code: u32) ?*const Range {
        const part = self.mem.ranges[s.at..][0..s.len];
        var low: usize = 0;
        var high: usize = part.len;
        while (low < high) {
            const mid = (low + high) / 2;
            if (part[mid].lo <= code) low = mid + 1 else high = mid;
        }
        // Ranges may overlap a little in careless files.
        var back: usize = 0;
        while (low > 0 and back < 4) : (back += 1) {
            low -= 1;
            if (code <= part[low].hi) return &part[low];
        }
        return null;
    }

    fn widthOf(self: *const Reader, f: *const Font, cid: u32) f64 {
        const r = self.rangeOf(f.widths, cid) orelse return f.default_width;
        if (r.value == 0) return r.extra;
        return @as(f32, @bitCast(self.mem.cps[r.value - 1 + (cid - r.lo)]));
    }

    fn cidOf(self: *const Reader, f: *const Font, code: u32) u32 {
        if (f.cids.len == 0) return code;
        const r = self.rangeOf(f.cids, code) orelse return 0;
        return r.value +% (code - r.lo);
    }

    const Code = struct { value: u32, len: u8 };

    fn nextCode(self: *const Reader, f: *const Font, it: *document.String.Iterator) ?Code {
        const a = it.next() orelse return null;
        switch (f.codes) {
            .one => return .{ .value = a, .len = 1 },
            .two => return .{ .value = (@as(u32, a) << 8) | (it.next() orelse return null), .len = 2 },
            .utf16 => {
                const hi = (@as(u32, a) << 8) | (it.next() orelse return null);
                if (hi < 0xD800 or hi > 0xDBFF) return .{ .value = hi, .len = 2 };
                const lo = (@as(u32, it.next() orelse return null) << 8) | (it.next() orelse return null);
                return .{ .value = (0x10000 +% ((hi - 0xD800) << 10) +% (lo -% 0xDC00)) & 0x1FFFFF, .len = 4 };
            },
            .mixed => {
                if (a < 0x81 or a == 0xFF) return .{ .value = a, .len = 1 };
                return .{ .value = (@as(u32, a) << 8) | (it.next() orelse return null), .len = 2 };
            },
            .listed => {
                var v: u32 = a;
                var len: u8 = 1;
                while (true) {
                    for (self.mem.ranges[f.spaces.at..][0..f.spaces.len]) |r| {
                        if (r.value != len) continue;
                        // Every byte must be within its own bounds.
                        const fits = for (0..len) |k| {
                            const shift: u5 = @intCast(8 * k);
                            const b = (v >> shift) & 255;
                            if (b < (r.lo >> shift) & 255 or b > (r.hi >> shift) & 255) break false;
                        } else true;
                        if (fits) return .{ .value = v, .len = len };
                    }
                    if (len == 4) return .{ .value = v, .len = len };
                    v = (v << 8) | (it.next() orelse return .{ .value = v, .len = len });
                    len += 1;
                }
            },
        }
    }

    fn letterOf(self: *const Reader, f: *const Font, code: u32) u32 {
        if (self.rangeOf(f.unicode, code)) |r| {
            const step = code - r.lo;
            if (r.value & many == 0) return if (usable(r.value +% step)) r.value +% step else no_text;
            return r.value;
        }
        if (f.composite) return if (f.codes == .utf16 and usable(code)) code else no_text;
        return f.letters[code & 255];
    }

    fn usable(cp: u32) bool {
        return cp >= 32 and cp <= 0x10FFFF and !(cp >= 0xD800 and cp <= 0xF8FF) and cp != 0xFFFE and cp != 0xFFFF;
    }

    fn loadFont(self: *Reader, dict: []const u8) FontError!void {
        if (self.font_count == self.mem.fonts.len) return error.FontsFull;
        const f = &self.mem.fonts[self.font_count];
        f.* = .{ .key = @intFromPtr(dict.ptr) };
        const doc = self.doc;
        const kind = try doc.get(dict, "Subtype");
        const base = switch (try doc.get(dict, "BaseFont")) {
            .name => |n| n,
            else => "",
        };
        const encoding = try doc.get(dict, "Encoding");
        f.composite = kind == .name and document.nameIs(kind.name, "Type0");
        if (f.composite) try self.loadComposite(f, dict, encoding) else try self.loadSimple(f, dict, base, encoding, kind == .name and document.nameIs(kind.name, "Type3"));
        const map = try doc.getRaw(dict, "ToUnicode");
        if (map == .ref) if (try self.streamOf(map.ref)) |text| {
            const start = self.range_count;
            try self.readCMap(text, .unicode);
            f.unicode = self.finishRanges(start);
            if (f.unicode.len > 0) f.guessed = false;
        };
        self.font_count += 1;
    }

    /// A stream unpacked behind the page's content; valid until the next one.
    fn streamOf(self: *Reader, number: u32) Error!?[]const u8 {
        const o = self.doc.object(number) catch |err| switch (err) {
            error.Damaged => return null,
            else => return err,
        };
        if (o.stream == null) return null;
        return self.doc.unpack(o, self.mem.content[self.content_used..]) catch |err| switch (err) {
            error.Damaged, error.UnsupportedFilter => null,
            else => return err,
        };
    }

    fn loadSimple(self: *Reader, f: *Font, dict: []const u8, base: []const u8, encoding: Value, type3: bool) FontError!void {
        const doc = self.doc;
        const descriptor = try doc.getDict(dict, "FontDescriptor");
        const flags = try doc.getInt(descriptor, "Flags", 0);
        const has = struct {
            fn has(s: []const u8, part: []const u8) bool {
                return std.ascii.findIgnoreCase(s, part) != null;
            }
        }.has;
        const symbol = has(base, "Symbol") and !has(base, "Segoe");
        const dingbats = has(base, "Dingbats") or has(base, "Wingdings");
        // The base set, then the differences.
        var name = encoding;
        var differences: []const u8 = "";
        if (encoding == .dict) {
            name = try doc.get(encoding.dict, "BaseEncoding");
            const d = try doc.get(encoding.dict, "Differences");
            if (d == .array) differences = d.array;
        }
        var set: ?*const [256]u16 = null;
        if (name == .name) {
            if (document.nameIs(name.name, "WinAnsiEncoding")) set = &tables.win_ansi;
            if (document.nameIs(name.name, "MacRomanEncoding")) set = &tables.mac_roman;
            if (document.nameIs(name.name, "StandardEncoding")) set = &tables.standard;
        }
        var from_program = false;
        if (set == null and !dingbats) {
            const program = try doc.getRaw(descriptor, "FontFile");
            if (program == .ref) if (try self.streamOf(program.ref)) |text| {
                from_program = try self.readType1Encoding(f, text);
            };
        }
        if (!from_program and !dingbats) {
            const embedded = try doc.getRaw(descriptor, "FontFile2") != .none or try doc.getRaw(descriptor, "FontFile3") != .none;
            const t = set orelse if (symbol) &tables.symbol else if (flags & 4 != 0 and embedded) &tables.win_ansi else &tables.standard;
            for (t, &f.letters) |cp, *x| x.* = cp;
            f.guessed = set == null and !symbol and (embedded or type3) and differences.len == 0;
        }
        var l: Lexer = .{ .s = differences };
        var code: usize = 0;
        try doc.charge(differences.len);
        while (l.next()) |v| switch (v) {
            .number => |x| code = @intCast(std.math.clamp(document.toInt(x), 0, 256)),
            .name => |raw| {
                if (code < 256) {
                    f.letters[code] = try self.glyphLetter(raw);
                    if (f.letters[code] == no_text and namesCode(raw, code)) {
                        f.letters[code] = texLetter(@intCast(code));
                        f.guessed = true;
                    }
                }
                code += 1;
            },
            else => {},
        };
        // Widths.
        var scale: f64 = 1;
        if (type3) {
            const m = try doc.get(dict, "FontMatrix");
            if (m == .array) if (matrix(m.array)) |x| {
                scale = @sqrt(x[0] * x[0] + x[1] * x[1]) * 1000;
            };
        }
        const missing: f32 = @floatFromInt(std.math.clamp(try doc.getInt(descriptor, "MissingWidth", 0), 0, 10_000));
        const list = try doc.get(dict, "Widths");
        if (list == .array) {
            @memset(&f.width, missing);
            var w: Lexer = .{ .s = list.array };
            try doc.charge(list.array.len);
            code = @intCast(std.math.clamp(try doc.getInt(dict, "FirstChar", 0), 0, 256));
            while (code < 256) : (code += 1) {
                const v = try doc.resolve(w.next() orelse break);
                if (v == .number) f.width[code] = @floatCast(std.math.clamp(v.number * scale, -10_000, 10_000));
            }
            return;
        }
        const bold = has(base, "Bold");
        const slanted = has(base, "Italic") or has(base, "Oblique");
        const t: ?*const [256]u16 = if (has(base, "Courier") or flags & 1 != 0) null else if (has(base, "Times") or flags & 2 != 0)
            (if (bold and slanted) &tables.width_times_bold_italic else if (bold) &tables.width_times_bold else if (slanted) &tables.width_times_italic else &tables.width_times)
        else if (bold) &tables.width_helvetica_bold else &tables.width_helvetica;
        for (&f.width, f.letters) |*w, cp| {
            w.* = 600;
            const by = t orelse continue;
            for (tables.win_ansi, by) |c, x| if (c == cp and x > 0) {
                w.* = @floatFromInt(x);
                break;
            };
        }
    }

    /// `dup 65 /A put` lines in the readable start of a Type 1 font.
    fn readType1Encoding(self: *Reader, f: *Font, program: []const u8) FontError!bool {
        const clear = program[0 .. std.mem.find(u8, program, "eexec") orelse @min(program.len, 64 * 1024)];
        const at = std.mem.find(u8, clear, "/Encoding") orelse return false;
        var l: Lexer = .{ .s = clear, .i = at + 9, .refs = false };
        try self.doc.charge(clear.len);
        const first = l.next() orelse return false;
        if (first == .word and std.mem.eql(u8, first.word, "StandardEncoding")) {
            for (tables.standard, &f.letters) |cp, *x| x.* = cp;
            return true;
        }
        var code: ?usize = null;
        var found = false;
        while (l.next()) |v| switch (v) {
            .number => |x| code = if (x >= 0 and x < 256) @intCast(document.toInt(x)) else null,
            .name => |raw| {
                if (code) |c| {
                    f.letters[c] = try self.glyphLetter(raw);
                    found = true;
                }
                code = null;
            },
            .word => |w| if (std.mem.eql(u8, w, "def") or std.mem.eql(u8, w, "readonly")) break,
            else => {},
        };
        return found;
    }

    /// A name like "a67" for code 67: TeX's bitmap fonts.
    fn namesCode(raw: []const u8, code: usize) bool {
        if (raw.len < 2 or !std.ascii.isAlphabetic(raw[0])) return false;
        return (std.fmt.parseInt(usize, raw[1..], 10) catch return false) == code;
    }

    /// TeX's T1 character set where it is ASCII or a ligature.
    fn texLetter(code: u8) u32 {
        return switch (code) {
            0x15 => 0x2013,
            0x16 => 0x2014,
            0x1B...0x1F => 0xFB00 + @as(u32, code) - 0x1B,
            '`' => 0x2018,
            '\'' => 0x2019,
            0x10 => 0x201C,
            0x11 => 0x201D,
            0x21...0x26, 0x28...0x5F, 0x61...0x7E => code,
            else => no_text,
        };
    }

    /// The letters a glyph name stands for.
    fn glyphLetter(self: *Reader, raw: []const u8) FontError!u32 {
        var buf: [128]u8 = undefined;
        var name = document.plainName(raw, &buf) orelse return no_text;
        if (std.mem.findScalar(u8, name, '.')) |dot| {
            if (dot == 0) return no_text;
            name = name[0..dot];
        }
        if (std.mem.findScalar(u8, name, '_') == null) return oneLetter(name);
        var cps: [16]u32 = undefined;
        var n: usize = 0;
        var parts = std.mem.splitScalar(u8, name, '_');
        while (parts.next()) |p| {
            const cp = oneLetter(p);
            if (cp == no_text or n == cps.len) return no_text;
            cps[n] = cp;
            n += 1;
        }
        return self.addCps(cps[0..n]);
    }

    fn oneLetter(name: []const u8) u32 {
        var low: usize = 0;
        var high: usize = tables.glyphs.len;
        while (low < high) {
            const mid = (low + high) / 2;
            switch (std.mem.order(u8, tables.glyphs[mid].name, name)) {
                .eq => return tables.glyphs[mid].cp,
                .lt => low = mid + 1,
                .gt => high = mid,
            }
        }
        const digits = if (std.mem.startsWith(u8, name, "uni") and name.len >= 7) name[3..7] else if (name.len >= 5 and name.len <= 7 and name[0] == 'u') name[1..] else return no_text;
        var v: u32 = 0;
        for (digits) |c| v = (v << 4) | (document.hexDigit(c) orelse return no_text);
        return if (usable(v)) v else no_text;
    }

    fn loadComposite(self: *Reader, f: *Font, dict: []const u8, encoding: Value) FontError!void {
        const doc = self.doc;
        const kids = try doc.get(dict, "DescendantFonts");
        var l: Lexer = .{ .s = if (kids == .array) kids.array else "" };
        const kid = try doc.resolve(l.next() orelse .none);
        const cid = if (kid == .dict) kid.dict else "";
        f.codes = .two;
        if (encoding == .name) {
            const name = encoding.name;
            f.vertical = std.mem.endsWith(u8, name, "-V");
            if (std.mem.startsWith(u8, name, "Uni")) {
                f.codes = if (std.mem.find(u8, name, "UTF8") != null or std.mem.find(u8, name, "UTF32") != null) .two else .utf16;
            } else if (!std.mem.startsWith(u8, name, "Identity")) f.codes = .mixed;
        } else {
            const ref = try doc.getRaw(dict, "Encoding");
            if (ref == .ref) if (try self.streamOf(ref.ref)) |text| {
                const start = self.range_count;
                try self.readCMap(text, .spaces);
                f.spaces = self.finishRanges(start);
                const second = self.range_count;
                try self.readCMap(text, .cids);
                f.cids = self.finishRanges(second);
                if (f.spaces.len > 0) f.codes = .listed;
                f.vertical = try doc.getInt((try doc.object(ref.ref)).dict(), "WMode", 0) == 1;
            };
        }
        f.default_width = @floatCast(std.math.clamp(switch (try doc.get(cid, "DW")) {
            .number => |x| x,
            else => 1000,
        }, -10_000, 10_000));
        const list = try doc.get(cid, "W");
        if (list != .array) return;
        try doc.charge(list.array.len);
        const start = self.range_count;
        var w: Lexer = .{ .s = list.array };
        while (w.next()) |a| {
            const lo = clampCode((try doc.resolve(a)).int() orelse break);
            const b = try doc.resolve(w.next() orelse break);
            if (b == .array) {
                // One width each: kept side by side in `cps`.
                const at = self.cp_count;
                var each: Lexer = .{ .s = b.array };
                try doc.charge(b.array.len);
                while (each.next()) |x| {
                    const v = try doc.resolve(x);
                    const width: f32 = if (v == .number) @floatCast(std.math.clamp(v.number, -10_000, 10_000)) else 0;
                    if (self.cp_count == self.mem.cps.len) return error.FontsFull;
                    self.mem.cps[self.cp_count] = @bitCast(width);
                    self.cp_count += 1;
                }
                const n = self.cp_count - at;
                if (n > 0) try self.addRange(.{ .lo = lo, .hi = lo +| @as(u32, @intCast(n - 1)), .value = @intCast(at + 1) });
            } else {
                const hi = clampCode(b.int() orelse break);
                const v = try doc.resolve(w.next() orelse break);
                if (v != .number) break;
                try self.addRange(.{ .lo = lo, .hi = hi, .value = 0, .extra = @floatCast(std.math.clamp(v.number, -10_000, 10_000)) });
            }
        }
        f.widths = self.finishRanges(start);
    }

    fn clampCode(v: i64) u32 {
        return @intCast(std.math.clamp(v, 0, 0xFFFFFF));
    }

    fn readCMap(self: *Reader, text: []const u8, comptime what: enum { unicode, cids, spaces }) FontError!void {
        const begin = switch (what) {
            .unicode => .{ "beginbfchar", "beginbfrange" },
            .cids => .{ "begincidchar", "begincidrange" },
            .spaces => .{ "", "begincodespacerange" },
        };
        var l: Lexer = .{ .s = text, .refs = false };
        try self.doc.charge(text.len);
        while (l.next()) |v| {
            if (v != .word) continue;
            const single = std.mem.eql(u8, v.word, begin[0]);
            if (!single and !std.mem.eql(u8, v.word, begin[1])) continue;
            while (true) {
                const a = l.next() orelse return;
                if (a != .string) break;
                const lo = codeOf(a.string) orelse break;
                var hi = lo;
                if (!single) {
                    const b = l.next() orelse return;
                    if (b != .string) break;
                    hi = codeOf(b.string) orelse break;
                }
                if (what == .spaces) {
                    try self.addRange(.{ .lo = lo.value, .hi = hi.value, .value = hi.len });
                    continue;
                }
                const to = l.next() orelse return;
                if (hi.value < lo.value) continue;
                switch (to) {
                    .number => |x| try self.addRange(.{ .lo = lo.value, .hi = hi.value, .value = clampCode(document.toInt(x)) }),
                    .name => |raw| try self.addRange(.{ .lo = lo.value, .hi = hi.value, .value = try self.glyphLetter(raw) }),
                    .string => |str| {
                        const to_text = try self.utf16Letters(str);
                        if (to_text & many == 0 or hi.value == lo.value) {
                            try self.addRange(.{ .lo = lo.value, .hi = hi.value, .value = to_text });
                        } else {
                            // Several letters each: the last one counts up.
                            if (hi.value - lo.value > 255) continue;
                            var cps: [255]u32 = undefined;
                            const n = to_text & 255;
                            const from = (to_text >> 8) & 0x7FFFFF;
                            @memcpy(cps[0..n], self.mem.cps[from..][0..n]);
                            for (lo.value..hi.value + 1) |c| {
                                try self.addRange(.{ .lo = @intCast(c), .hi = @intCast(c), .value = try self.addCps(cps[0..n]) });
                                cps[n - 1] += 1;
                            }
                        }
                    },
                    .array => |items| {
                        var each: Lexer = .{ .s = items, .refs = false };
                        var c = lo.value;
                        while (c <= hi.value) : (c += 1) {
                            const item = each.next() orelse break;
                            if (item == .string) try self.addRange(.{ .lo = c, .hi = c, .value = try self.utf16Letters(item.string) });
                        }
                    },
                    else => break,
                }
            }
        }
    }

    fn codeOf(s: document.String) ?Code {
        var buf: [4]u8 = undefined;
        const b = s.bytes(&buf) orelse return null;
        if (b.len == 0) return null;
        var v: u32 = 0;
        for (b) |x| v = (v << 8) | x;
        return .{ .value = v, .len = @intCast(b.len) };
    }

    /// UTF-16 big endian, as CMaps write their text.
    fn utf16Letters(self: *Reader, s: document.String) FontError!u32 {
        var it = s.iterator();
        var cps: [64]u32 = undefined;
        var n: usize = 0;
        while (n < cps.len) {
            const a = it.next() orelse break;
            const b = it.next() orelse {
                // One byte alone: a careless Latin letter.
                if (n == 0) cps[0] = a;
                n = @max(n, 1);
                break;
            };
            const u = (@as(u32, a) << 8) | b;
            if (u >= 0xDC00 and u <= 0xDFFF and n > 0 and cps[n - 1] >= 0xD800 and cps[n - 1] <= 0xDBFF) {
                cps[n - 1] = 0x10000 + ((cps[n - 1] - 0xD800) << 10) + (u - 0xDC00);
                continue;
            }
            if (u == 0) continue;
            cps[n] = u;
            n += 1;
        }
        var kept: usize = 0;
        for (cps[0..n]) |c| if (usable(c)) {
            cps[kept] = c;
            kept += 1;
        };
        return self.addCps(cps[0..kept]);
    }

    /// A text string of the document: UTF-16, UTF-8, or Latin.
    fn textString(self: *Reader, s: document.String) Error!u32 {
        var it = s.iterator();
        const a = it.next() orelse return no_text;
        const b = it.next();
        const cps = self.mem.cps;
        const at = self.cp_count;
        var n: usize = 0;
        if (a == 0xFE and b != null and b.? == 0xFF) {
            var hi: u32 = 0;
            while (it.next()) |x| {
                var u = (@as(u32, x) << 8) | (it.next() orelse break);
                if (u >= 0xD800 and u <= 0xDBFF) {
                    hi = u;
                    continue;
                }
                if (u >= 0xDC00 and u <= 0xDFFF and hi != 0) u = 0x10000 + ((hi - 0xD800) << 10) + (u - 0xDC00);
                hi = 0;
                if (!usable(u)) continue;
                if (n == 255 or at + n == cps.len) break;
                cps[at + n] = u;
                n += 1;
            }
        } else {
            it = s.iterator();
            while (it.next()) |x| {
                if (n == 255 or at + n == cps.len) break;
                const cp = tables.win_ansi[x];
                if (cp == 0) continue;
                cps[at + n] = cp;
                n += 1;
            }
        }
        if (n == 0) return no_text;
        if (at >= 1 << 23) return error.TooLarge;
        self.cp_count += n;
        return if (n == 1) cps[at] else many_(at, n);
    }

    // ── From glyphs to lines ──

    fn layOut(self: *Reader, out: []u8) Error![]const u8 {
        const glyphs = self.mem.glyphs[0..self.glyph_count];
        try self.doc.charge(glyphs.len * 8);
        const body = bodySize(glyphs);
        var w: Writer = .{ .buf = out };
        var heads: usize = 0;
        var start: usize = 0;
        var above: ?Glyph = null;
        while (start < glyphs.len) {
            // A line: glyphs drawn one after another on one base line.
            const first = glyphs[start];
            var size = first.size;
            var base = first.across;
            var end = start + 1;
            while (end < glyphs.len) : (end += 1) {
                const g = glyphs[end];
                if (g.turn != first.turn or @abs(g.across - base) > 0.5 * @max(size, g.size)) break;
                if (g.size > size * 1.05) {
                    size = g.size;
                    base = g.across;
                }
            }
            const line = glyphs[start..end];
            start = end;
            const from = w.n;
            if (above) |up| {
                const drop = up.across - base;
                const near = up.turn == first.turn and drop > 0 and drop < 1.75 * @max(size, up.size) and @abs(size - up.size) < 0.15 * @max(size, up.size);
                try w.put(if (near) "\n" else "\n\n");
            }
            const text_from = w.n;
            try self.writeLine(line, size, &w);
            while (w.n > text_from and (w.buf[w.n - 1] == ' ' or w.buf[w.n - 1] == '\t')) w.n -= 1;
            if (w.n == text_from) {
                w.n = from;
                continue;
            }
            above = first;
            above.?.size = size;
            above.?.across = base;
            if (size >= 1.18 * body and w.n - text_from <= 240 and heads < self.mem.headings.len) {
                const last: ?*Heading = if (heads > 0) &self.mem.headings[heads - 1] else null;
                if (last != null and last.?.end + 1 == text_from and @abs(last.?.size - size) < 0.05 * size) {
                    // A title of two lines.
                    last.?.end = @intCast(w.n);
                } else {
                    self.mem.headings[heads] = .{ .start = @intCast(text_from), .end = @intCast(w.n), .size = size };
                    heads += 1;
                }
            }
        }
        self.result.headings = self.mem.headings[0..heads];
        return out[0..w.n];
    }

    /// The size most letters have, to half a unit.
    fn bodySize(glyphs: []const Glyph) f32 {
        var count: [256]u32 = @splat(0);
        for (glyphs) |g| count[@intFromFloat(std.math.clamp(g.size * 2, 0, 255))] += 1;
        var best: usize = 0;
        for (count, 0..) |c, i| if (c > count[best]) {
            best = i;
        };
        return (@as(f32, @floatFromInt(best)) + 0.5) / 2;
    }

    fn less(_: void, a: Glyph, b: Glyph) bool {
        return a.from < b.from;
    }

    fn writeLine(self: *Reader, line: []Glyph, size: f32, w: *Writer) Error!void {
        var rtl: usize = 0;
        var ltr: usize = 0;
        var disorder = false;
        for (line, 0..) |g, i| {
            switch (self.classOf(g.text)) {
                .right => rtl += 1,
                .left => ltr += 1,
                else => {},
            }
            if (i > 0 and g.from < line[i - 1].from - 0.3 * size) disorder = true;
        }
        if (rtl > 0 or disorder) std.sort.block(Glyph, line, {}, less);
        // The line as seen, left to right, with the spaces that are only gaps.
        const seen = self.mem.order;
        var n: usize = 0;
        var edge: f32 = 0;
        for (line) |g| {
            if (n > 0) {
                const last = seen[n - 1];
                if (self.same(last.text, g.text) and @abs(last.from - g.from) < 0.1 * size and @abs(last.across - g.across) < 0.1 * size) continue;
                const gap = g.from - edge;
                if (gap > 0.17 * size and last.text != ' ' and g.text != ' ' and self.classOf(g.text) != .mark) {
                    if (n == seen.len) return error.TooManyGlyphs;
                    seen[n] = g;
                    seen[n].text = if (gap > 2.5 * size) '\t' else ' ';
                    seen[n].from = edge;
                    seen[n].to = g.from;
                    n += 1;
                }
                edge = @max(edge, g.to);
            } else edge = g.to;
            if (n == seen.len) return error.TooManyGlyphs;
            seen[n] = g;
            n += 1;
        }
        const units = seen[0..n];
        if (rtl == 0) {
            for (units) |g| try self.putText(g.text, false, w);
            return;
        }
        self.placeMarks(units);
        self.setLevels(units, rtl >= ltr);
        // Undo the reordering: the same reversals lead back.
        reverseRuns(units, 2);
        reverseRuns(units, 1);
        const turned = self.bracketsTurned(units);
        for (units, 0..) |g, i| {
            if (self.classOf(g.text) == .mark) continue;
            const flip = turned and g.owner & 1 != 0;
            try self.putText(g.text, flip, w);
            // Marks stand on either side of their letter after the reversal.
            for (units[i -| 4..@min(units.len, i + 5)]) |m| {
                if (self.classOf(m.text) == .mark and m.owner >> 2 == g.owner >> 2 and g.owner >> 2 != 0) try self.putText(m.text, false, w);
            }
        }
        // Marks with no letter.
        for (units) |g| if (g.owner >> 2 == 0 and self.classOf(g.text) == .mark) try self.putText(g.text, false, w);
    }

    /// Whether the font names brackets by their shape on paper, which is the
    /// opposite of their meaning in right-to-left text. Both kinds of file
    /// exist: pairs show which this is, a bracket alone follows the pairs
    /// seen so far.
    fn bracketsTurned(self: *Reader, units: []const Glyph) bool {
        var depth: i32 = 0;
        var low: i32 = 0;
        for (units) |g| if (g.owner & 1 != 0) switch (g.text) {
            '(', '[', '{', 0xAB => depth += 1,
            ')', ']', '}', 0xBB => {
                depth -= 1;
                low = @min(low, depth);
            },
            else => {},
        };
        if (depth == 0 and low < 0) {
            self.turned_votes +|= 1;
            return true;
        }
        if (depth != 0) return self.turned_votes > 0;
        for (units) |g| if (g.owner & 1 != 0 and (g.text == '(' or g.text == '[')) {
            self.turned_votes -|= 1;
            break;
        };
        return false;
    }

    /// Give every combining mark the letter it is drawn over. Letter and
    /// marks share a number in `owner`, above the two level bits.
    fn placeMarks(self: *Reader, units: []Glyph) void {
        for (units) |*g| g.owner = 0;
        var next: u16 = 1;
        for (units, 0..) |*m, i| {
            if (self.classOf(m.text) != .mark) continue;
            const middle = (m.from + m.to) / 2;
            var best: ?usize = null;
            var best_far: f32 = 0;
            for (i -| 4..@min(units.len, i + 5)) |k| {
                const g = units[k];
                switch (self.classOf(g.text)) {
                    .mark, .space => continue,
                    else => {},
                }
                const far = @max(0, @max(g.from - middle, middle - g.to)) * 100 + @abs((g.from + g.to) / 2 - middle);
                if (best == null or far < best_far) {
                    best = k;
                    best_far = far;
                }
            }
            const b = best orelse continue;
            if (units[b].owner == 0) {
                units[b].owner = next << 2;
                // Numbers only need to differ among neighbours.
                next = if (next == 16_000) 1 else next + 1;
            }
            m.owner = units[b].owner;
        }
    }

    /// Embedding levels 0 to 2 in the low bits of `owner`.
    fn setLevels(self: *Reader, units: []Glyph, rtl: bool) void {
        var i: usize = 0;
        var before: Class = if (rtl) .right else .left;
        while (i < units.len) {
            const c = self.classOf(units[i].text);
            switch (c) {
                .right, .mark => {
                    units[i].owner |= 1;
                    if (c == .right) before = .right;
                    i += 1;
                },
                .left => {
                    units[i].owner |= if (rtl) 2 else 0;
                    before = .left;
                    i += 1;
                },
                .digit => {
                    // A number is one piece with its separators and signs.
                    var end = i + 1;
                    while (end < units.len) : (end += 1) {
                        const d = self.classOf(units[end].text);
                        if (d == .digit) continue;
                        if (d != .joiner or end + 1 == units.len or self.classOf(units[end + 1].text) != .digit) break;
                    }
                    if (end < units.len and self.classOf(units[end].text) == .sign) end += 1;
                    if (i > 0 and self.classOf(units[i - 1].text) == .sign) units[i - 1].owner = (units[i - 1].owner & ~@as(u16, 3)) | 2;
                    const inside = rtl or (before == .right and self.nextStrong(units[end..]) == .right);
                    for (units[i..end]) |*g| g.owner |= if (inside) 2 else 0;
                    if (before == .right and !rtl and !inside) before = .left;
                    if (before != .left) before = .digit;
                    i = end;
                },
                else => {
                    var end = i + 1;
                    while (end < units.len) : (end += 1) switch (self.classOf(units[end].text)) {
                        .left, .right, .digit, .mark => break,
                        else => {},
                    };
                    const after: Class = if (end < units.len) self.classOf(units[end].text) else if (rtl) .right else .left;
                    const level: u16 = if (rtl)
                        (if (before == .left and (after == .left or after == .digit)) 2 else 1)
                    else
                        (if (before != .left and self.nextStrong(units[end..]) == .right) 1 else 0);
                    for (units[i..end]) |*g| g.owner |= level;
                    i = end;
                },
            }
        }
    }

    fn nextStrong(self: *Reader, units: []const Glyph) Class {
        for (units[0..@min(units.len, 64)]) |g| switch (self.classOf(g.text)) {
            .left, .right => |c| return c,
            else => {},
        };
        return .left;
    }

    /// Turn around every run of units whose level is at least `level`.
    fn reverseRuns(units: []Glyph, level: u16) void {
        var i: usize = 0;
        while (i < units.len) {
            if (units[i].owner & 3 < level) {
                i += 1;
                continue;
            }
            const start = i;
            while (i < units.len and units[i].owner & 3 >= level) i += 1;
            std.mem.reverse(Glyph, units[start..i]);
        }
    }

    fn lettersOf(self: *const Reader, text: *const u32) []const u32 {
        if (text.* & many == 0) return text[0..1];
        return self.mem.cps[(text.* >> 8) & 0x7FFFFF ..][0 .. text.* & 255];
    }

    fn same(self: *const Reader, a: u32, b: u32) bool {
        return a == b or std.mem.eql(u32, self.lettersOf(&a), self.lettersOf(&b));
    }

    const Class = enum { left, right, digit, mark, space, joiner, sign, other };

    fn classOf(self: *const Reader, text: u32) Class {
        const cp = if (text & many != 0) self.mem.cps[(text >> 8) & 0x7FFFFF] else text;
        return switch (cp) {
            '0'...'9', 0x660...0x669, 0x6F0...0x6F9 => .digit,
            ' ', '\t', 0xA0 => .space,
            '.', ',', ':', '/', '-' => .joiner,
            '%', '$', '#', '+', 0x20AA, 0x20AC, 0xA3, 0xB0, 0x2030 => .sign,
            0x591...0x5BD, 0x5BF, 0x5C1, 0x5C2, 0x5C4, 0x5C5, 0x5C7, 0x610...0x61A, 0x64B...0x65F, 0x670, 0x6D6...0x6DC, 0x6DF...0x6E4, 0x6E7, 0x6E8, 0x6EA...0x6ED, 0xFB1E, 0x300...0x36F => .mark,
            0x5BE, 0x5C0, 0x5C3, 0x5C6, 0x5D0...0x60F, 0x61B...0x64A, 0x66D...0x66F, 0x671...0x6D5, 0x6E5, 0x6E6, 0x6EE...0x6EF, 0x6FA...0x8FF, 0xFB1D, 0xFB1F...0xFDFF, 0xFE70...0xFEFE, 0x10800...0x10FFF, 0x1E800...0x1EFFF => .right,
            'A'...'Z', 'a'...'z', 0xAA, 0xB5, 0xBA, 0xC0...0xD6, 0xD8...0xF6, 0xF8...0x2FF, 0x370...0x590, 0x900...0x1FFF, 0x2100...0x218F, 0x2C00...0x2DFF, 0x3040...0xD7FF, 0xF900...0xFB17, 0xFF21...0xFF5A => .left,
            else => .other,
        };
    }

    fn putText(self: *const Reader, text: u32, flip: bool, w: *Writer) Error!void {
        for (self.lettersOf(&text)) |cp| switch (cp) {
            0xFB00 => try w.put("ff"),
            0xFB01 => try w.put("fi"),
            0xFB02 => try w.put("fl"),
            0xFB03 => try w.put("ffi"),
            0xFB04 => try w.put("ffl"),
            0xFB05, 0xFB06 => try w.put("st"),
            0xA0 => try w.put(" "),
            // Only a place where a word may be split.
            0xAD => try w.put("-"),
            else => {
                const c: u21 = @intCast(if (flip) mirrored(cp) else cp);
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(c, &buf) catch continue;
                try w.put(buf[0..n]);
            },
        };
    }

    fn mirrored(cp: u32) u32 {
        return switch (cp) {
            '(' => ')',
            ')' => '(',
            '[' => ']',
            ']' => '[',
            '{' => '}',
            '}' => '{',
            '<' => '>',
            '>' => '<',
            0xAB => 0xBB,
            0xBB => 0xAB,
            else => cp,
        };
    }
};

const Writer = struct {
    buf: []u8,
    n: usize = 0,

    fn put(w: *Writer, s: []const u8) error{TooLarge}!void {
        if (s.len > w.buf.len - w.n) return error.TooLarge;
        @memcpy(w.buf[w.n..][0..s.len], s);
        w.n += s.len;
    }
};

test {
    _ = @import("page_text_test.sig");
}
