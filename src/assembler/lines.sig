//! `.file` and `.loc`: the line number table of DWARF.

const std = @import("std");
const types = @import("types.sig");
const core = @import("core.sig");
const directives = @import("directives.sig");

const Asm = core.Asm;
const Lex = core.Lex;
const Error = types.Error;
const none = types.none;

pub fn file(a: *Asm, l: *Lex) Error!void {
    var buf: [2048]u8 = undefined;
    if (l.peek() == '"') {
        a.file = try a.arena.dupe(try directives.string(a, l, &buf));
        return;
    }
    const n = try a.absolute(l);
    if (n < 0 or n > 0xffff_ff) return a.fail("{d} is no file number", .{n});
    var dir: []const u8 = "";
    var name = try a.arena.dupe(try directives.string(a, l, &buf));
    if (l.peek() == '"') {
        dir = name;
        name = try a.arena.dupe(try directives.string(a, l, &buf));
    }
    var md5: ?[16]u8 = null;
    if (l.eatWord("md5")) {
        const w = l.word();
        const v = std.fmt.parseInt(u128, w, 0) catch return a.fail("not a checksum: '{s}'", .{w});
        var b: [16]u8 = undefined;
        std.mem.writeInt(u128, &b, v, .big);
        md5 = b;
    }
    if (l.eatWord("source")) _ = try directives.string(a, l, &buf);
    for (0..a.files.len) |i| if (a.files.at(@intCast(i)).number == n) return a.fail("file {d} is already defined", .{n});
    _ = try a.files.add(&a.arena, .{ .number = @intCast(n), .dir = dir, .name = name, .md5 = md5 });
}

pub fn loc(a: *Asm, l: *Lex) Error!void {
    var v: [3]u32 = @splat(0);
    for (&v, 0..) |*x, i| {
        const c = l.peek();
        if (c < '0' or c > '9') {
            if (i < 2) return a.fail(".loc needs a file and a line", .{});
            break;
        }
        const n = try a.absolute(l);
        if (n < 0 or n > 0x7fff_ffff) return a.fail("{d} is no line", .{n});
        x.* = @intCast(n);
    }
    var row: core.LineRow = .{
        .frag = none,
        .off = 0,
        .file = v[0],
        .line = v[1],
        .column = v[2],
        .stmt = a.is_stmt,
        .prologue_end = false,
        .epilogue_begin = false,
        .block = false,
        .isa = 0,
        .discriminator = 0,
    };
    while (!l.done()) {
        const w = l.word();
        if (std.mem.eql(u8, w, "basic_block")) {
            row.block = true;
        } else if (std.mem.eql(u8, w, "prologue_end")) {
            row.prologue_end = true;
        } else if (std.mem.eql(u8, w, "epilogue_begin")) {
            row.epilogue_begin = true;
        } else if (std.mem.eql(u8, w, "is_stmt")) {
            row.stmt = (try a.absolute(l)) != 0;
            a.is_stmt = row.stmt;
        } else if (std.mem.eql(u8, w, "isa")) {
            row.isa = @truncate(@as(u64, @bitCast(try a.absolute(l))));
        } else if (std.mem.eql(u8, w, "discriminator")) {
            row.discriminator = @truncate(@as(u64, @bitCast(try a.absolute(l))));
        } else if (std.mem.eql(u8, w, "view")) {
            // Only for location views, which this table does not have.
            _ = l.eat('-');
            _ = l.word();
        } else return a.fail("unknown '{s}' in .loc", .{w});
    }
    // It counts for the next instruction.
    a.pending_line = row;
}

/// A symbol for a place that has an address already.
pub fn symbolAt(a: *Asm, frag: u32, off: u32) Error!u32 {
    const i = try a.anonymous();
    try a.defineAt(i, frag, off);
    return i;
}
pub fn difference(a: *Asm, x: u32, y: u32) Error!u32 {
    return a.combine(.sub, try a.refer(x), try a.refer(y));
}

const line_base = -5;
const line_range = 14;
const opcode_base = 13;

pub fn write(a: *Asm) Error!void {
    if (a.rows.len == 0) return;
    if (a.files.len == 0) return a.fail(".loc without a .file", .{});
    const want: types.Section = switch (a.target.format) {
        .elf => .{ .name = ".debug_line", .kind = 1 },
        .coff => .{ .name = ".debug_line", .flags = 0x4200_0040 },
        .macho => .{ .name = "__debug_line", .segment = "__DWARF", .flags = 0x0200_0000 },
    };
    const i = try a.findSection(want, 0);
    a.sections.at(i).synthetic = true;
    try a.enterSection(i, 0);

    var five = false;
    var max: u32 = 0;
    for (0..a.files.len) |k| {
        const f = a.files.at(@intCast(k));
        if (f.number == 0 or f.md5 != null) five = true;
        max = @max(max, f.number);
    }
    const end = try a.anonymous();
    const program = try a.anonymous();
    try a.data(try a.combine(.sub, try difference(a, end, try a.here()), try a.constant(4)), 4);
    try a.int(if (five) 5 else 4, 2);
    if (five) {
        try a.int(a.pointerSize(), 1);
        try a.int(0, 1);
    }
    try a.data(try a.combine(.sub, try difference(a, program, try a.here()), try a.constant(4)), 4);
    try a.bytes(&.{ 1, 1, 1, @bitCast(@as(i8, line_base)), line_range, opcode_base });
    try a.bytes(&.{ 0, 1, 1, 1, 1, 0, 0, 0, 1, 0, 0, 1 });
    // Every file has its own entry for the directory; most tables are small.
    if (five) {
        try a.bytes(&.{ 1, 1, 8 }); // one form: path, string
        const zero = fileOf(a, 0) orelse a.files.at(0);
        try a.uleb(@as(u64, a.files.len) + 1);
        try text(a, zero.dir);
        for (0..a.files.len) |k| try text(a, a.files.at(@intCast(k)).dir);
        try a.bytes(&.{ 3, 1, 8, 2, 0x0f, 5, 0x1e }); // path, directory, MD5
        try a.uleb(@as(u64, max) + 1);
        for (0..max + 1) |n| {
            const f = fileOf(a, @intCast(n)) orelse zero;
            try text(a, f.name);
            try a.uleb(if (f.dir.len == 0) 0 else indexOf(a, f) + 1);
            try a.bytes(&(f.md5 orelse @as([16]u8, @splat(0))));
        }
    } else {
        for (0..a.files.len) |k| {
            const d = a.files.at(@intCast(k)).dir;
            try text(a, if (d.len == 0) "." else d);
        }
        try a.int(0, 1);
        for (1..max + 1) |n| {
            const f = fileOf(a, @intCast(n)) orelse a.files.at(0);
            try text(a, f.name);
            try a.uleb(if (f.dir.len == 0) 0 else indexOf(a, f) + 1);
            try a.bytes(&.{ 0, 0 });
        }
        try a.int(0, 1);
    }
    try a.defineHere(program);

    // One sequence for each section.
    const order = try a.arena.alloc(u32, a.rows.len);
    for (order, 0..) |*o, k| o.* = @intCast(k);
    std.sort.block(u32, order, a, struct {
        fn less(c: *Asm, x: u32, y: u32) bool {
            const p = c.rows.at(x);
            const q = c.rows.at(y);
            const s = c.sectionOfFrag(p.frag);
            const t = c.sectionOfFrag(q.frag);
            if (s != t) return s < t;
            return c.frags.at(p.frag).addr + p.off < c.frags.at(q.frag).addr + q.off;
        }
    }.less);
    var sec: u32 = none;
    var addr: u64 = 0;
    var st: core.LineRow = undefined;
    for (order) |k| {
        const r = a.rows.at(k);
        const s = a.sectionOfFrag(r.frag);
        const to = a.frags.at(r.frag).addr + r.off;
        if (s != sec) {
            if (sec != none) try endSequence(a, a.sections.at(sec).out.size - addr);
            sec = s;
            addr = to;
            st = .{ .frag = 0, .off = 0, .file = 1, .line = 1, .column = 0, .stmt = true, .prologue_end = false, .epilogue_begin = false, .block = false, .isa = 0, .discriminator = 0 };
            const size = a.pointerSize();
            try a.bytes(&.{ 0, size + 1, 2 });
            try a.data(try a.refer(try symbolAt(a, r.frag, r.off)), size);
        }
        if (r.file != st.file) {
            try a.int(4, 1);
            try a.uleb(r.file);
        }
        if (r.column != st.column) {
            try a.int(5, 1);
            try a.uleb(r.column);
        }
        if (r.stmt != st.stmt) try a.int(6, 1);
        if (r.isa != st.isa) {
            try a.int(12, 1);
            try a.uleb(r.isa);
        }
        if (r.discriminator != 0) {
            try a.int(0, 1);
            var n: u64 = 1;
            var v = r.discriminator;
            while (v > 127) : (v >>= 7) n += 1;
            try a.uleb(n + 1);
            try a.int(4, 1);
            try a.uleb(r.discriminator);
        }
        if (r.block) try a.int(7, 1);
        if (r.prologue_end) try a.int(10, 1);
        if (r.epilogue_begin) try a.int(11, 1);
        const down = @as(i64, r.line) - st.line;
        const ahead = to - addr;
        // One byte for both when they are small.
        if (down >= line_base and down < line_base + line_range and ahead <= 16 and
            @as(u64, @intCast(down - line_base)) + line_range * ahead + opcode_base <= 255)
        {
            try a.int(@as(u64, @intCast(down - line_base)) + line_range * ahead + opcode_base, 1);
        } else {
            if (down != 0) {
                try a.int(3, 1);
                try a.sleb(down);
            }
            if (ahead != 0) {
                try a.int(2, 1);
                try a.uleb(ahead);
            }
            try a.int(1, 1);
        }
        addr = to;
        st = r.*;
    }
    try endSequence(a, a.sections.at(sec).out.size - addr);
    try a.defineHere(end);
}
fn endSequence(a: *Asm, ahead: u64) Error!void {
    if (ahead != 0) {
        try a.int(2, 1);
        try a.uleb(ahead);
    }
    try a.bytes(&.{ 0, 1, 1 });
}
fn text(a: *Asm, s: []const u8) Error!void {
    try a.bytes(s);
    try a.int(0, 1);
}
fn fileOf(a: *Asm, n: u32) ?*core.SourceFile {
    for (0..a.files.len) |i| {
        const f = a.files.at(@intCast(i));
        if (f.number == n) return f;
    }
    return null;
}
fn indexOf(a: *Asm, f: *const core.SourceFile) u64 {
    for (0..a.files.len) |i| if (a.files.at(@intCast(i)) == f) return i;
    return 0;
}
