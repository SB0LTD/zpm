//! `.cv_file`, `.cv_loc` and the others: what Windows debuggers want to know about lines and
//! ranges of code, in the syntax of LLVM. The records around these are data that the compiler
//! writes with ordinary directives.
//!
//! Lines are kept as they come. A directive that writes a table leaves an empty fragment in its
//! section (`.later`), which `write` fills once the addresses of the code are known; the section
//! gets its layout after that.

const std = @import("std");
const types = @import("types.sig");
const core = @import("core.sig");
const directives = @import("directives.sig");

const Asm = core.Asm;
const Lex = core.Lex;
const Pool = types.Pool;
const Error = types.Error;
const none = types.none;
const eql = std.mem.eql;

const File = struct { number: u32, name: []const u8, sum: []const u8, kind: u8 };
/// A function, or a call that was replaced by a copy of what it calls.
const Func = struct {
    id: u32,
    /// Index of the one around it; none: a function.
    parent: u32 = none,
    // Where it is called.
    file: u32 = 0,
    line: u32 = 0,
    column: u32 = 0,
};
pub const Row = struct { frag: u32 = none, off: u32 = 0, func: u32, file: u32, line: u32, column: u32, stmt: bool };
const Range = struct { start: u32, end: u32 };
const Later = struct {
    frag: u32,
    line: u32,
    what: union(enum) {
        strings,
        checksums,
        offset: u32,
        lines: struct { func: u32, range: Range },
        inlined: struct { func: u32, file: u32, line: u32, range: Range },
        place: struct { first: u32, count: u32, head: [12]u8, len: u8 },
    },
};

pub const State = struct {
    files: Pool(File, 3) = .{},
    funcs: Pool(Func, 4) = .{},
    rows: Pool(Row, 5) = .{},
    later: Pool(Later, 4) = .{},
    ranges: Pool(Range, 4) = .{},
    pending: ?Row = null,
    stmt: bool = true,
};

/// False when there is no such directive.
pub fn directive(a: *Asm, w: []const u8, l: *Lex) Error!bool {
    const s = &a.cv;
    if (eql(u8, w, ".cv_file")) {
        const n = try number(a, l);
        for (0..s.files.len) |i| if (s.files.at(@intCast(i)).number == n) return a.fail("file {d} is already defined", .{n});
        var buf: [2048]u8 = undefined;
        const name = try a.arena.dupe(try directives.string(a, l, &buf));
        var sum: []const u8 = "";
        var kind: u8 = 0;
        if (l.peek() == '"') {
            const hex = try directives.string(a, l, &buf);
            if (hex.len > 64 or hex.len % 2 != 0) return a.fail("not a checksum: '{s}'", .{hex});
            const b = try a.arena.alloc(u8, hex.len / 2);
            _ = std.fmt.hexToBytes(b, hex) catch return a.fail("not a checksum: '{s}'", .{hex});
            sum = b;
            const k = try number(a, l);
            if (k > 3) return a.fail("{d} is no kind of checksum", .{k});
            kind = @intCast(k);
        }
        _ = try s.files.add(&a.arena, .{ .number = n, .name = name, .sum = sum, .kind = kind });
    } else if (eql(u8, w, ".cv_func_id")) {
        try define(a, .{ .id = try number(a, l) });
    } else if (eql(u8, w, ".cv_inline_site_id")) {
        var f: Func = .{ .id = try number(a, l) };
        if (!l.eatWord("within")) return a.fail("expected 'within'", .{});
        f.parent = try funcOf(a, try number(a, l));
        if (!l.eatWord("inlined_at")) return a.fail("expected 'inlined_at'", .{});
        f.file = try number(a, l);
        f.line = try number(a, l);
        if (!l.done()) f.column = try number(a, l);
        try define(a, f);
    } else if (eql(u8, w, ".cv_loc")) {
        var r: Row = .{ .func = try funcOf(a, try number(a, l)), .file = try number(a, l), .line = 0, .column = 0, .stmt = s.stmt };
        if (isDigit(l.peek())) r.line = try number(a, l);
        if (isDigit(l.peek())) r.column = try number(a, l);
        while (!l.done()) {
            if (l.eatWord("prologue_end")) continue;
            if (!l.eatWord("is_stmt")) return a.fail("unknown '{s}' in .cv_loc", .{l.rest()});
            r.stmt = try number(a, l) != 0;
            s.stmt = r.stmt;
        }
        // It counts for the next instruction.
        s.pending = r;
    } else if (eql(u8, w, ".cv_linetable")) {
        const f = try funcOf(a, try number(a, l));
        try later(a, .{ .lines = .{ .func = f, .range = try range(a, l, true) } });
    } else if (eql(u8, w, ".cv_inline_linetable")) {
        const f = try funcOf(a, try number(a, l));
        const file = try number(a, l);
        const line = try number(a, l);
        try later(a, .{ .inlined = .{ .func = f, .file = file, .line = line, .range = try range(a, l, false) } });
    } else if (eql(u8, w, ".cv_def_range")) {
        try place(a, l);
    } else if (eql(u8, w, ".cv_stringtable")) {
        try later(a, .strings);
    } else if (eql(u8, w, ".cv_filechecksums")) {
        try later(a, .checksums);
    } else if (eql(u8, w, ".cv_filechecksumoffset")) {
        try later(a, .{ .offset = try number(a, l) });
    } else return false;
    return true;
}
fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}
fn number(a: *Asm, l: *Lex) Error!u32 {
    const n = try a.absolute(l);
    return std.math.cast(u32, n) orelse a.fail("{d} is out of range", .{n});
}
fn define(a: *Asm, f: Func) Error!void {
    if (find(a, f.id) != null) return a.fail("function {d} is already defined", .{f.id});
    _ = try a.cv.funcs.add(&a.arena, f);
}
fn find(a: *Asm, id: u32) ?u32 {
    const all = &a.cv.funcs;
    // They mostly have the numbers in which they come.
    if (id < all.len and all.at(id).id == id) return id;
    var i = all.len;
    while (i > 0) {
        i -= 1;
        if (all.at(i).id == id) return i;
    }
    return null;
}
fn funcOf(a: *Asm, id: u32) Error!u32 {
    return find(a, id) orelse a.fail("no function {d}", .{id});
}
fn range(a: *Asm, l: *Lex, comma: bool) Error!Range {
    if (comma and !l.eat(',')) return a.fail("expected the start of the code", .{});
    const start = try label(a, l);
    if (comma and !l.eat(',')) return a.fail("expected the end of the code", .{});
    return .{ .start = start, .end = try label(a, l) };
}
fn label(a: *Asm, l: *Lex) Error!u32 {
    const i = try a.symbol(try a.name(l));
    a.symbols.at(i).known = true;
    return i;
}

/// A record S_DEFRANGE_* : the place of a variable in a range of code.
fn place(a: *Asm, l: *Lex) Error!void {
    const s = &a.cv;
    const first = s.ranges.len;
    while (l.peek() != ',') {
        if (l.done()) return a.fail("expected the kind of place", .{});
        _ = try s.ranges.add(&a.arena, try range(a, l, false));
    }
    var head: [12]u8 = @splat(0);
    var len: u8 = 0;
    _ = l.eat(',');
    const kind = l.word();
    if (!l.eat(',')) return a.fail("expected ',' after the kind of place", .{});
    if (eql(u8, kind, "reg")) {
        put(u16, &head, 0, 0x1141);
        put(u16, &head, 2, try half(a, l));
        len = 6;
    } else if (eql(u8, kind, "frame_ptr_rel")) {
        put(u16, &head, 0, 0x1142);
        put(i32, &head, 2, try signed(a, l));
        len = 6;
    } else if (eql(u8, kind, "subfield_reg")) {
        put(u16, &head, 0, 0x1143);
        put(u16, &head, 2, try half(a, l));
        if (!l.eat(',')) return a.fail("expected the offset in the variable", .{});
        const off = try number(a, l);
        if (off > 0xfff) return a.fail("{d} is too far inside of the variable", .{off});
        put(u32, &head, 6, off);
        len = 10;
    } else if (eql(u8, kind, "reg_rel")) {
        put(u16, &head, 0, 0x1145);
        put(u16, &head, 2, try half(a, l));
        if (!l.eat(',')) return a.fail("expected the flags", .{});
        put(u16, &head, 4, try half(a, l));
        if (!l.eat(',')) return a.fail("expected the offset", .{});
        put(i32, &head, 6, try signed(a, l));
        len = 10;
    } else return a.fail("unknown kind of place '{s}'", .{kind});
    try later(a, .{ .place = .{ .first = first, .count = s.ranges.len - first, .head = head, .len = len } });
}
fn put(comptime T: type, b: []u8, at: usize, x: T) void {
    std.mem.writeInt(T, b[at..][0..@sizeOf(T)], x, .little);
}
fn half(a: *Asm, l: *Lex) Error!u16 {
    const n = try number(a, l);
    return std.math.cast(u16, n) orelse a.fail("{d} is out of range", .{n});
}
fn signed(a: *Asm, l: *Lex) Error!i32 {
    const n = try a.absolute(l);
    return std.math.cast(i32, n) orelse a.fail("{d} is out of range", .{n});
}

fn later(a: *Asm, what: @FieldType(Later, "what")) Error!void {
    if (!a.coff()) return a.fail("CodeView is only for COFF", .{});
    a.section().synthetic = true;
    _ = try a.cv.later.add(&a.arena, .{ .frag = try a.laterFrag(), .line = a.line, .what = what });
}

/// For the instruction that comes next in fragment `frag`.
pub fn placed(a: *Asm, frag: u32, off: u32) Error!void {
    var r = a.cv.pending orelse return;
    a.cv.pending = null;
    r.frag = frag;
    r.off = off;
    _ = try a.cv.rows.add(&a.arena, r);
}

// ---------------------------------------------------------------- the end

const Filler = struct {
    a: *Asm,
    frag: u32,
    b: []u8,
    n: u32 = 0,

    fn int(f: *Filler, comptime T: type, x: T) Error!void {
        if (f.b.len - f.n < @sizeOf(T)) return error.NoSpace;
        put(T, f.b, f.n, x);
        f.n += @sizeOf(T);
    }
    fn bytes(f: *Filler, x: []const u8) Error!void {
        if (f.b.len - f.n < x.len) return error.NoSpace;
        @memcpy(f.b[f.n..][0..x.len], x);
        f.n += @intCast(x.len);
    }
    fn round(f: *Filler) Error!void {
        while (f.n % 4 != 0) try f.int(u8, 0);
    }
    /// Offset and section of `ahead` bytes after a label.
    fn address(f: *Filler, sym: u32, ahead: u32) Error!void {
        const a = f.a;
        for ([_]core.Fix{ .secrel32, .secidx }) |kind| {
            var e = try a.refer(sym);
            if (ahead != 0 and kind == .secrel32) e = try a.combine(.add, e, try a.constant(ahead));
            _ = try a.fixups.add(&a.arena, .{ .frag = f.frag, .at = f.n, .kind = kind, .expr = e, .line = a.line });
            if (kind == .secrel32) try f.int(u32, 0) else try f.int(u16, 0);
        }
    }
    /// Numbers of annotations.
    fn small(f: *Filler, x: u32) Error!void {
        if (x < 0x80) return f.int(u8, @intCast(x));
        if (x < 0x4000) {
            try f.int(u8, @intCast(0x80 | (x >> 8)));
            return f.int(u8, @truncate(x));
        }
        if (x >= 0x2000_0000) return f.a.fail("too much code in one function for CodeView", .{});
        try f.int(u32, @byteSwap(x | 0xc000_0000));
    }
};

const Limits = struct { section: u32, start: u64, end: u64 };
fn limits(a: *Asm, r: Range) Error!Limits {
    const x = a.locate(r.start) orelse return a.fail("'{s}' is not in this file", .{a.symbols.at(r.start).name});
    const y = a.locate(r.end) orelse return a.fail("'{s}' is not in this file", .{a.symbols.at(r.end).name});
    const s = a.sectionOfFrag(x.frag);
    const from = a.addressOf(x);
    const to = a.addressOf(y);
    if (s != a.sectionOfFrag(y.frag) or from < 0 or to < from or to - from > std.math.maxInt(u32)) return a.fail("not a range of code", .{});
    return .{ .section = s, .start = @intCast(from), .end = @intCast(to) };
}

/// Where a line is, for sorting.
const Point = struct { section: u32, address: u64, row: u32 };

/// Between the layout of the code and that of the debug information.
pub fn write(a: *Asm) Error!void {
    const s = &a.cv;
    if (s.later.len == 0) return;
    const points = try a.arena.alloc(Point, s.rows.len);
    for (points, 0..) |*p, i| {
        const r = s.rows.at(@intCast(i));
        p.* = .{ .section = a.sectionOfFrag(r.frag), .address = a.frags.at(r.frag).addr + r.off, .row = @intCast(i) };
    }
    // Stable by the number: the last of several lines at one address counts.
    std.sort.heap(Point, points, {}, struct {
        fn less(_: void, x: Point, y: Point) bool {
            if (x.section != y.section) return x.section < y.section;
            if (x.address != y.address) return x.address < y.address;
            return x.row < y.row;
        }
    }.less);
    for (0..s.later.len) |i| {
        const x = s.later.at(@intCast(i));
        a.line = x.line;
        switch (x.what) {
            .strings => try strings(a, x.frag),
            .checksums => try checksums(a, x.frag),
            .offset => |n| {
                var f = try filler(a, x.frag, 4);
                try f.int(u32, try entryOf(a, n));
                done(&f);
            },
            .lines => |y| try lines(a, x.frag, y.func, y.range, points),
            .inlined => |y| try inlined(a, x.frag, y.func, y.file, y.line, y.range, points),
            .place => |*y| {
                var records: u64 = 0;
                for (y.first..y.first + y.count) |k| {
                    const at = try limits(a, s.ranges.at(@intCast(k)).*);
                    records += (at.end - at.start + max_range - 1) / max_range;
                }
                if (records > 1 << 20) return a.fail("too much code for a variable", .{});
                var f = try filler(a, x.frag, @as(usize, @intCast(records)) * (2 + @as(usize, y.len) + 8));
                for (y.first..y.first + y.count) |k| {
                    const r = s.ranges.at(@intCast(k)).*;
                    const at = try limits(a, r);
                    const size: u32 = @intCast(at.end - at.start);
                    var from: u32 = 0;
                    while (from < size) {
                        const len = @min(size - from, max_range);
                        try f.int(u16, @as(u16, y.len) + 8);
                        try f.bytes(y.head[0..y.len]);
                        try f.address(r.start, from);
                        try f.int(u16, @intCast(len));
                        from += len;
                    }
                }
                done(&f);
            },
        }
    }
}
/// The longest range of one record.
const max_range = 0xf000;

fn filler(a: *Asm, frag: u32, most: usize) Error!Filler {
    return .{ .a = a, .frag = frag, .b = try a.arena.alloc(u8, most) };
}
fn done(f: *Filler) void {
    const x = f.a.frags.at(f.frag);
    x.ptr = f.b.ptr;
    x.len = f.n;
    x.cap = f.n;
}

fn strings(a: *Asm, frag: u32) Error!void {
    var most: usize = 16;
    for (0..a.cv.files.len) |i| most += a.cv.files.at(@intCast(i)).name.len + 1;
    var f = try filler(a, frag, most);
    try f.int(u32, 0xf3);
    try f.int(u32, 0);
    try f.int(u8, 0);
    for (0..a.cv.files.len) |i| {
        try f.bytes(a.cv.files.at(@intCast(i)).name);
        try f.int(u8, 0);
    }
    try f.round();
    put(u32, f.b, 4, f.n - 8);
    done(&f);
}
fn checksums(a: *Asm, frag: u32) Error!void {
    var most: usize = 16;
    for (0..a.cv.files.len) |i| most += a.cv.files.at(@intCast(i)).sum.len + 9;
    var f = try filler(a, frag, most);
    try f.int(u32, 0xf4);
    try f.int(u32, 0);
    var name: u32 = 1;
    for (0..a.cv.files.len) |i| {
        const x = a.cv.files.at(@intCast(i));
        try f.int(u32, name);
        try f.int(u8, @intCast(x.sum.len));
        try f.int(u8, x.kind);
        try f.bytes(x.sum);
        try f.round();
        name += @intCast(x.name.len + 1);
    }
    put(u32, f.b, 4, f.n - 8);
    done(&f);
}
/// Where the entry of file `n` begins in the checksums: how lines name it.
fn entryOf(a: *Asm, n: u32) Error!u32 {
    var at: u32 = 0;
    for (0..a.cv.files.len) |i| {
        const x = a.cv.files.at(@intCast(i));
        if (x.number == n) return at;
        at += std.mem.alignForward(u32, 6 + @as(u32, @intCast(x.sum.len)), 4);
    }
    return a.fail("no .cv_file {d}", .{n});
}

/// Of the rows of a section those from `start` to `end`.
fn within(points: []const Point, r: Limits) []const Point {
    const Key = struct {
        fn first(all: []const Point, section: u32, address: u64) usize {
            var lo: usize = 0;
            var hi = all.len;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                const p = all[mid];
                if (p.section < section or (p.section == section and p.address < address)) lo = mid + 1 else hi = mid;
            }
            return lo;
        }
    };
    const from = Key.first(points, r.section, r.start);
    return points[from..Key.first(points, r.section, r.end)];
}
const Source = struct { file: u32, line: u32, column: u32, stmt: bool };
/// What `row` is in the function or copy `func`: its own line, or that of the call it is in.
fn seen(a: *Asm, row: *const Row, func: u32) ?Source {
    if (row.func == func) return .{ .file = row.file, .line = row.line, .column = row.column, .stmt = row.stmt };
    var x = row.func;
    while (true) {
        const f = a.cv.funcs.at(x);
        if (f.parent == none) return null;
        // One is only defined after the one around it.
        if (f.parent == func) return .{ .file = f.file, .line = f.line, .column = f.column, .stmt = row.stmt };
        x = f.parent;
    }
}

fn lines(a: *Asm, frag: u32, func: u32, r: Range, points: []const Point) Error!void {
    const at = try limits(a, r);
    const mine = within(points, at);
    const Line = struct { code: u32, source: Source };
    const list = try a.arena.alloc(Line, mine.len);
    var n: usize = 0;
    var columns = false;
    for (mine) |p| {
        const x = seen(a, a.cv.rows.at(p.row), func) orelse continue;
        const code: u32 = @intCast(p.address - at.start);
        // Of several at one address only the last says something.
        if (n != 0 and list[n - 1].code == code) n -= 1;
        if (n != 0 and std.meta.eql(list[n - 1].source, x)) continue;
        list[n] = .{ .code = code, .source = x };
        n += 1;
        columns = columns or x.column != 0;
    }
    var f = try filler(a, frag, 32 + n * (12 + 12));
    try f.int(u32, 0xf2);
    try f.int(u32, 0);
    try f.address(r.start, 0);
    try f.int(u16, @intFromBool(columns));
    try f.int(u32, @intCast(at.end - at.start));
    var from: usize = 0;
    while (from < n) {
        var to = from + 1;
        while (to < n and list[to].source.file == list[from].source.file) to += 1;
        try f.int(u32, try entryOf(a, list[from].source.file));
        try f.int(u32, @intCast(to - from));
        try f.int(u32, @intCast(12 + (to - from) * @as(usize, if (columns) 12 else 8)));
        for (list[from..to]) |x| {
            try f.int(u32, x.code);
            try f.int(u32, @min(x.source.line, 0xff_ffff) | (@as(u32, @intFromBool(x.source.stmt)) << 31));
        }
        if (columns) for (list[from..to]) |x| {
            try f.int(u16, @intCast(@min(x.source.column, 0xffff)));
            try f.int(u16, 0);
        };
        from = to;
    }
    put(u32, f.b, 4, f.n - 8);
    done(&f);
}

/// The annotations at the end of an S_INLINESITE.
fn inlined(a: *Asm, frag: u32, func: u32, file0: u32, line0: u32, r: Range, points: []const Point) Error!void {
    const at = try limits(a, r);
    const mine = within(points, at);
    // Behind the limit of a record its last lines are left out.
    const most = @min(mine.len * 24 + 32, 0xff00 - 32);
    var f = try filler(a, frag, most);
    var open = false;
    var full = false;
    var code: u32 = 0;
    var file = file0;
    var line = line0;
    for (mine) |p| {
        const here: u32 = @intCast(p.address - at.start);
        const x = if (full) null else seen(a, a.cv.rows.at(p.row), func);
        if (x == null) {
            if (open) {
                try f.small(4); // length
                try f.small(here - code);
                code = here;
                open = false;
            }
            continue;
        }
        const y = x.?;
        if (open and y.file == file and y.line == line) continue;
        if (y.file != file) {
            try f.small(5);
            try f.small(try entryOf(a, y.file));
            file = y.file;
        }
        const down = @as(i64, y.line) - line;
        const steps: u32 = std.math.cast(u32, (@abs(down) << 1) | @intFromBool(down < 0)) orelse return a.fail("a line out of range", .{});
        if (here - code < 16 and steps < 8) {
            try f.small(11); // both
            try f.small((steps << 4) | (here - code));
        } else {
            if (down != 0) {
                try f.small(6);
                try f.small(steps);
            }
            try f.small(3);
            try f.small(here - code);
        }
        code = here;
        line = y.line;
        open = true;
        full = most - f.n < 32;
    }
    if (open) {
        try f.small(4);
        try f.small(@as(u32, @intCast(at.end - at.start)) - code);
    }
    try f.round();
    done(&f);
}

test "CodeView lines, inlined calls and places" {
    const assembler = @import("assembler.sig");
    const source =
        \\.text
        \\.globl main
        \\.cv_file 1 "C:\\a.c" "00112233445566778899aabbccddeeff" 1
        \\.cv_file 2 "C:\\b.h"
        \\.cv_func_id 0
        \\.cv_inline_site_id 1 within 0 inlined_at 1 5 3
        \\main:
        \\.cv_loc 0 1 4 0
        \\nop
        \\.cv_loc 1 2 21 0
        \\nop
        \\nop
        \\.cv_loc 0 1 6 0
        \\nop
        \\.Lend:
        \\.section .debug$S,"dr"
        \\.p2align 2
        \\.long 4
        \\.cv_linetable 0, main, .Lend
        \\.short .L2-.L1
        \\.L1:
        \\.short 4429
        \\.cv_inline_linetable 1 2 20 main .Lend
        \\.L2:
        \\.cv_def_range main .Lend, reg, 328
        \\.cv_filechecksums
        \\.cv_stringtable
        \\.cv_filechecksumoffset 2
    ;
    var mem: [256 << 10]u8 align(16) = undefined;
    var diag: assembler.Diag = .{};
    const out = try assembler.assemble(source, .{ .target = .{ .arch = .x86_64, .format = .coff } }, &mem, &diag);
    const b = for (out.sections) |x| {
        if (eql(u8, x.name, ".debug$S")) break x.bytes;
    } else return error.TestUnexpectedResult;
    const word = struct {
        fn word(x: []const u8, at: usize) u32 {
            return std.mem.readInt(u32, x[at..][0..4], .little);
        }
    }.word;
    try std.testing.expectEqual(@as(u32, 0xf2), word(b, 4));
    // One file: header 12, block 12, three lines without columns... the call has column 3.
    try std.testing.expectEqual(@as(u32, 12 + 12 + 3 * 12), word(b, 8));
    try std.testing.expectEqual(@as(u32, 4), word(b, 20)); // bytes of code
    try std.testing.expectEqual(@as(u32, 0), word(b, 24)); // the first file
    try std.testing.expectEqual(@as(u32, 3), word(b, 28));
    try std.testing.expectEqual(@as(u32, 4 | (1 << 31)), word(b, 40));
    try std.testing.expectEqual(@as(u32, 1), word(b, 44));
    try std.testing.expectEqual(@as(u32, 5 | (1 << 31)), word(b, 48));
    try std.testing.expectEqual(@as(u32, 3), word(b, 52));
    const site = 12 + 60;
    // One line down and one byte ahead in one step; two bytes long.
    try std.testing.expectEqual(@as(u16, 6), std.mem.readInt(u16, b[site..][0..2], .little));
    try std.testing.expectEqualSlices(u8, &.{ 11, 0x21, 4, 2 }, b[site + 4 ..][0..4]);
    const range_at = site + 8;
    try std.testing.expectEqualSlices(u8, &.{ 14, 0, 0x41, 0x11, 0x48, 1, 0, 0 }, b[range_at..][0..8]);
    try std.testing.expectEqual(@as(u16, 4), std.mem.readInt(u16, b[range_at + 14 ..][0..2], .little));
    const sums = range_at + 16;
    try std.testing.expectEqual(@as(u32, 0xf4), word(b, sums));
    try std.testing.expectEqual(@as(u32, 24 + 8), word(b, sums + 4));
    try std.testing.expectEqual(@as(u32, 24), word(b, b.len - 4));
    // Two places each for the lines and the range.
    var n: usize = 0;
    for (out.relocs) |r| n += @intFromBool(r.special == .secrel32 or r.special == .secidx);
    try std.testing.expectEqual(@as(usize, 4), n);
}
