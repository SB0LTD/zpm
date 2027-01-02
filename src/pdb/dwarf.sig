//! DWARF 4 and 5 as assembly text. `Sink` writes entries one after the other and keeps their shapes
//! for `.debug_abbrev`; the C++ front end uses it for its own tree. `write` makes everything from a
//! `model.Model`, as C has it.
//!
//! The line table is the assembler's, from `.loc`.
//!
//! With `Split` the entries go to sections that end in `.dwo` and need nothing from the linker: they
//! name addresses by their number in `.debug_addr`, which stays in the object with the line table
//! and a unit that says where the rest is.

const std = @import("std");
const model = @import("model.sig");
const none = model.none;

pub const Error = error{NoSpace};

// Numbers of DWARF.
pub const Tag = enum(u8) {
    array = 0x01,
    enumeration = 0x04,
    parameter = 0x05,
    lexical_block = 0x0b,
    member = 0x0d,
    pointer = 0x0f,
    reference = 0x10,
    compile_unit = 0x11,
    structure = 0x13,
    subroutine = 0x15,
    typedef = 0x16,
    @"union" = 0x17,
    unspecified_parameters = 0x18,
    inheritance = 0x1c,
    member_pointer = 0x1f,
    subrange = 0x21,
    base = 0x24,
    constant = 0x26,
    enumerator = 0x28,
    subprogram = 0x2e,
    variable = 0x34,
    @"volatile" = 0x35,
    namespace = 0x39,
    unspecified = 0x3b,
    rvalue_reference = 0x42,
    atomic = 0x47,
};
pub const At = enum(u16) {
    location = 0x02,
    name = 0x03,
    byte_size = 0x0b,
    bit_size = 0x0d,
    stmt_list = 0x10,
    low_pc = 0x11,
    high_pc = 0x12,
    language = 0x13,
    comp_dir = 0x1b,
    dwo_name = 0x76,
    addr_base = 0x73,
    gnu_dwo_name = 0x2130,
    gnu_dwo_id = 0x2131,
    gnu_ranges_base = 0x2132,
    gnu_addr_base = 0x2133,
    const_value = 0x1c,
    containing_type = 0x1d,
    accessibility = 0x32,
    producer = 0x25,
    prototyped = 0x27,
    artificial = 0x34,
    count = 0x37,
    data_member_location = 0x38,
    decl_file = 0x3a,
    decl_line = 0x3b,
    declaration = 0x3c,
    encoding = 0x3e,
    external = 0x3f,
    frame_base = 0x40,
    specification = 0x47,
    type = 0x49,
    virtuality = 0x4c,
    ranges = 0x55,
    data_bit_offset = 0x6b,
    enum_class = 0x6d,
    linkage_name = 0x6e,
    noreturn = 0x87,
    export_symbols = 0x89,
    vector = 0x2107,
};
pub const op_addr = 0x03;
pub const op_deref = 0x06;
pub const op_consts = 0x11;
pub const op_dup = 0x12;
pub const op_fbreg = 0x91;
pub const op_plus_uconst = 0x23;
pub const op_reg = 0x50;
pub const op_regx = 0x90;
pub const op_bregx = 0x92;
pub const op_piece = 0x93;
pub const op_implicit_value = 0x9e;
pub const op_stack_value = 0x9f;
/// Followed by 0 and the number of a local.
pub const op_wasm_location = 0xed;
pub const op_plus = 0x22;
pub const op_breg = 0x70;
pub const op_call_frame_cfa = 0x9c;

pub const Expression = struct {
    bytes: [32]u8 = undefined,
    len: u8 = 0,
    /// The address of this follows.
    link: ?[]const u8 = null,

    pub fn byte(x: *Expression, b: u8) void {
        x.bytes[x.len] = b;
        x.len += 1;
    }
    pub fn signed(x: *Expression, value: i64) void {
        var v = value;
        while (true) {
            const low: u8 = @intCast(v & 0x7f);
            v >>= 7;
            const last = (v == 0 and low & 0x40 == 0) or (v == -1 and low & 0x40 != 0);
            x.byte(if (last) low else low | 0x80);
            if (last) return;
        }
    }
    pub fn unsigned(x: *Expression, value: u64) void {
        var v = value;
        while (v >= 0x80) : (v >>= 7) x.byte(@as(u8, @intCast(v & 0x7f)) | 0x80);
        x.byte(@intCast(v));
    }
    /// No register that anything counts from has a number above 31.
    pub fn at(from: anytype) Expression {
        var x: Expression = .{};
        x.byte(op_breg + @as(u8, @intCast(from.reg)));
        x.signed(from.off);
        return x;
    }
    /// From an address on to the one that is there, and `off` bytes further.
    pub fn further(x: *Expression, off: u32) void {
        x.byte(op_deref);
        x.byte(op_plus_uconst);
        x.unsigned(off);
    }
    /// What the variables of a function count from.
    pub fn frameBase() Expression {
        var x: Expression = .{};
        x.byte(op_call_frame_cfa);
        return x;
    }
    /// The same for WebAssembly: what local `n` holds.
    pub fn wasmFrameBase(n: u32) Expression {
        // Five groups of seven bits: the length does not depend on the number.
        var x: Expression = .{};
        x.byte(op_wasm_location);
        x.byte(0);
        var v = n;
        for (0..4) |_| {
            x.byte(@as(u8, @intCast(v & 0x7f)) | 0x80);
            v >>= 7;
        }
        x.byte(@intCast(v));
        x.byte(op_stack_value);
        return x;
    }
    pub fn fromFrame(off: i64) Expression {
        var x: Expression = .{};
        x.byte(op_fbreg);
        x.signed(off);
        return x;
    }
};

pub const Value = union(enum) {
    flag,
    byte: u8,
    half: u16,
    number: u64,
    signed: i64,
    text: []const u8,
    /// Number of a type; declaration of a member.
    type: u32,
    member: u32,
    /// What stands inside of a type of two entries.
    inner: u32,
    address: []const u8,
    /// Bytes between two labels.
    length: [2][]const u8,
    offset: []const u8,
    /// Of `Split`.
    identity: u64,
    /// Number of a list of ranges.
    ranges: u32,
    /// Number of a list of places, from `Sink.moreLocations`.
    locations: u32,
    expression: Expression,

    /// `split`: the version of DWARF if addresses are numbers, or 0.
    fn form(v: Value, split: u16) u32 {
        if (v == .address and split != 0) return if (split < 5) 0x1f01 else 0x1b;
        return switch (v) {
            .flag => 0x19,
            .byte => 0x0b,
            .half => 0x05,
            .number => 0x0f,
            .signed => 0x0d,
            .text => 0x08,
            .type, .member, .inner => 0x13,
            .address => 0x01,
            .length => 0x06,
            .identity => 0x07,
            .offset, .ranges, .locations => 0x17,
            .expression => 0x18,
        };
    }
};

/// One entry before it is written.
pub const Entry = struct {
    tag: Tag,
    children: bool = false,
    n: u32 = 0,
    at: [14]At = undefined,
    values: [14]Value = undefined,

    pub fn add(e: *Entry, a: At, v: Value) void {
        e.at[e.n] = a;
        e.values[e.n] = v;
        e.n += 1;
    }
};

/// Shapes of entries: how many words follow, tag * 2 + children, pairs (attribute, form).
pub const Shapes = struct {
    words: []u32,
    len: u32 = 0,
    /// Of `Split`: how many addresses `.debug_addr` has.
    addresses: u32 = 0,
    /// Lists of places.
    locations: u32 = 0,

    /// The number of the shape of `e`.
    fn number(s: *Shapes, e: *const Entry, split: u16) Error!u32 {
        var words: [1 + 2 * 14]u32 = undefined;
        words[0] = (@as(u32, @backingInt(e.tag)) << 1) | @intFromBool(e.children);
        for (0..e.n) |k| {
            words[1 + 2 * k] = @backingInt(e.at[k]);
            words[2 + 2 * k] = e.values[k].form(split);
        }
        const want = words[0 .. 1 + 2 * e.n];
        var at: u32 = 0;
        var code: u32 = 1;
        while (at < s.len) : (code += 1) {
            const n = s.words[at];
            if (std.mem.eql(u32, s.words[at + 1 ..][0..n], want)) return code;
            at += 1 + n;
        }
        if (s.words.len - s.len < want.len + 1) return error.NoSpace;
        s.words[s.len] = @intCast(want.len);
        @memcpy(s.words[s.len + 1 ..][0..want.len], want);
        s.len += @intCast(want.len + 1);
        return code;
    }
};

pub const Format = enum { elf, coff, macho };

/// Where the entries are: only ELF has it.
pub const Split = struct {
    /// The file, from where the compiler was started, and that place.
    name: []const u8,
    directory: []const u8 = "",

    /// The same in both files, and another one when the code has changed: what is written so far. So
    /// the writer has to have all of it.
    fn id(y: *const Split, w: *const std.Io.Writer) u64 {
        const hash = std.hash.Wyhash.hash;
        return hash(hash(0, y.name), w.buffered());
    }
};

pub const Sink = struct {
    w: *std.Io.Writer,
    format: Format,
    /// Bytes of an address.
    word: u8,
    /// In front of the type of a section: `@`, or `%` on ARM.
    sigil: u8 = '@',
    /// 4 or 5.
    version: u16 = 4,
    shapes: *Shapes,
    split: ?Split = null,
    /// The highest byte of a number comes first.
    big: bool = false,

    pub fn print(x: *const Sink, comptime fmt: []const u8, args: anytype) Error!void {
        x.w.print(fmt, args) catch return error.NoSpace;
    }
    /// What the names of labels begin with that no linker sees.
    pub fn local(x: *const Sink) []const u8 {
        return if (x.format == .macho) "L" else ".L";
    }
    pub fn wordName(x: *const Sink) []const u8 {
        return switch (x.word) {
            8 => ".quad",
            4 => ".long",
            else => ".short",
        };
    }
    pub fn section(x: *const Sink, name: []const u8) Error!void {
        switch (x.format) {
            .elf => try x.print("\t.section .{s},\"\",{c}progbits\n", .{ name, x.sigil }),
            .coff => try x.print("\t.section .{s},\"dr\"\n", .{name}),
            // A name has at most 16 letters there.
            .macho => try x.print("\t.section __DWARF,__{s},regular,debug\n", .{name}),
        }
    }
    /// The place of `label`, which counts from `start` of its section.
    fn offsetFrom(x: *const Sink, label: []const u8, start: []const u8) Error!void {
        const l = x.local();
        switch (x.format) {
            .elf => try x.print("\t.long {s}{s}\n", .{ l, label }),
            .coff => try x.print("\t.secrel32 {s}{s}\n", .{ l, label }),
            .macho => try x.print("\t.long {s}{s}-{s}{s}\n", .{ l, label, l, start }),
        }
    }
    pub fn string(x: *const Sink, text: []const u8) Error!void {
        try x.print("\t.asciz \"", .{});
        for (text) |c| switch (c) {
            '"', '\\' => try x.print("\\{c}", .{c}),
            ' '...'!', '#'...'[', ']'...'~' => try x.print("{c}", .{c}),
            else => try x.print("\\{o:0>3}", .{c}),
        };
        try x.print("\"\n", .{});
    }
    fn symbol(x: *const Sink, name: []const u8) Error!void {
        for (name) |c| switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '_', '.' => {},
            else => return x.print("\"{s}\"", .{name}),
        };
        try x.print("{s}", .{name});
    }

    /// The section of the entries, `.debug_abbrev` for their shapes and so on, wherever they are.
    fn inner(x: *const Sink, name: []const u8) Error!void {
        if (x.split == null) return x.section(name);
        try x.print("\t.section .{s}.dwo,\"e\",{c}progbits\n", .{ name, x.sigil });
    }
    fn splitVersion(x: *const Sink) u16 {
        return if (x.split != null) x.version else 0;
    }
    /// The number of a new address; the section that is open afterwards is another one.
    fn newAddress(x: *const Sink, text: []const u8) Error!u32 {
        try x.section("debug_addr");
        try x.print("\t{s} ", .{x.wordName()});
        try x.symbol(text);
        try x.print("\n", .{});
        x.shapes.addresses += 1;
        return x.shapes.addresses - 1;
    }

    /// Begins all sections and the unit. `ranges`: the code of the file, function by function.
    /// `unit`: what stands in its entry besides that.
    pub fn begin(x: *const Sink, unit: *const Entry, ranges: anytype) Error!void {
        const l = x.local();
        if (x.split) |*y| return x.beginSplit(y, unit, ranges);
        try x.section("debug_line");
        try x.print("{s}debug_line0:\n", .{l});
        try x.section("debug_abbrev");
        try x.print("{s}debug_abbrev0:\n", .{l});
        if (x.version < 5) {
            try x.section("debug_ranges");
        } else {
            try x.section("debug_rnglists");
            // No table of offsets: the lists are named by their places.
            try x.print("{s}debug_lists0:\n\t.long {s}debug_lists2-{s}debug_lists1\n{s}debug_lists1:\n\t.short 5\n\t.byte {d}, 0\n\t.long 0\n", .{ l, l, l, l, x.word });
        }
        try x.rangeList("debug_ranges0", ranges);
        try x.section("debug_info");
        try x.print("{s}debug_info0:\n\t.long {s}debug_info2-{s}debug_info1\n{s}debug_info1:\n\t.short {d}\n", .{ l, l, l, l, x.version });
        if (x.version >= 5) try x.print("\t.byte 1, {d}\n", .{x.word});
        try x.offsetFrom("debug_abbrev0", "debug_abbrev0");
        if (x.version < 5) try x.print("\t.byte {d}\n", .{x.word});
        var e = unit.*;
        e.add(.stmt_list, .{ .offset = "debug_line0" });
        e.add(.low_pc, .{ .address = "0" });
        e.add(.ranges, .{ .ranges = 0 });
        try x.put(&e);
    }
    fn beginSplit(x: *const Sink, y: *const Split, unit: *const Entry, ranges: anytype) Error!void {
        const l = x.local();
        const five = x.version >= 5;
        const id = y.id(x.w);
        try x.section("debug_line");
        try x.print("{s}debug_line0:\n", .{l});
        // The lists of the program: with addresses. Those of version 4 for blocks are here too.
        if (five) {
            try x.section("debug_rnglists");
            try x.print("\t.long {s}debug_lists4-{s}debug_lists3\n{s}debug_lists3:\n\t.short 5\n\t.byte {d}, 0\n\t.long 0\n", .{ l, l, l, x.word });
        } else try x.section("debug_ranges");
        try x.rangeList("debug_ranges0", ranges);
        if (five) try x.print("{s}debug_lists4:\n", .{l});
        try x.section("debug_addr");
        if (five) try x.print("\t.long {s}debug_addr2-{s}debug_addr1\n{s}debug_addr1:\n\t.short 5\n\t.byte {d}, 0\n", .{ l, l, l, x.word });
        try x.print("{s}debug_addr0:\n", .{l});

        // The unit in the object. Its entry is the only one, so its shape stands here.
        try x.section("debug_abbrev");
        try x.print("{s}debug_abbrev3:\n", .{l});
        try x.print("\t.uleb128 1, {d}\n\t.byte 0\n", .{@as(u32, if (five) 0x4a else 0x11)});
        const Pair = struct { At, u32 };
        const old = [_]Pair{ .{ .stmt_list, 0x17 }, .{ .comp_dir, 0x08 }, .{ .gnu_dwo_name, 0x08 }, .{ .gnu_dwo_id, 0x07 }, .{ .gnu_addr_base, 0x17 }, .{ .gnu_ranges_base, 0x17 }, .{ .low_pc, 0x01 }, .{ .ranges, 0x17 } };
        const new = [_]Pair{ .{ .stmt_list, 0x17 }, .{ .comp_dir, 0x08 }, .{ .dwo_name, 0x08 }, .{ .addr_base, 0x17 }, .{ .low_pc, 0x01 }, .{ .ranges, 0x17 } };
        for (if (five) @as([]const Pair, &new) else @as([]const Pair, &old)) |p| try x.print("\t.uleb128 {d}, {d}\n", .{ @backingInt(p[0]), p[1] });
        try x.print("\t.byte 0, 0, 0\n", .{});
        try x.section("debug_info");
        try x.print("\t.long {s}debug_info4-{s}debug_info3\n{s}debug_info3:\n\t.short {d}\n", .{ l, l, l, x.version });
        if (five) try x.print("\t.byte 4, {d}\n", .{x.word});
        try x.offsetFrom("debug_abbrev3", "debug_abbrev3");
        if (five) try x.identity(id) else try x.print("\t.byte {d}\n", .{x.word});
        try x.print("\t.uleb128 1\n", .{});
        try x.offsetFrom("debug_line0", "debug_line0");
        try x.string(y.directory);
        try x.string(y.name);
        if (!five) try x.identity(id);
        try x.offsetFrom("debug_addr0", "debug_addr0");
        if (!five) try x.offsetFrom("debug_ranges0", "debug_ranges0");
        try x.print("\t{s} 0\n", .{x.wordName()});
        try x.offsetFrom("debug_ranges0", "debug_ranges0");
        try x.print("{s}debug_info4:\n", .{l});

        // And the one with everything.
        if (five) {
            try x.inner("debug_rnglists");
            try x.print("{s}debug_lists0:\n\t.long {s}debug_lists2-{s}debug_lists1\n{s}debug_lists1:\n\t.short 5\n\t.byte {d}, 0\n\t.long 0\n", .{ l, l, l, l, x.word });
        }
        try x.inner("debug_info");
        try x.print("{s}debug_info0:\n\t.long {s}debug_info2-{s}debug_info1\n{s}debug_info1:\n\t.short {d}\n", .{ l, l, l, l, x.version });
        if (five) try x.print("\t.byte 5, {d}\n", .{x.word});
        // Its shapes are the first ones of their section.
        try x.print("\t.long 0\n", .{});
        if (five) try x.identity(id) else try x.print("\t.byte {d}\n", .{x.word});
        var e = unit.*;
        if (!five) e.add(.gnu_dwo_id, .{ .identity = id });
        try x.put(&e);
    }
    /// Eight bytes, the half that is stored first in front.
    fn identity(x: *const Sink, number: u64) Error!void {
        const first: u32 = @truncate(if (x.big) number >> 32 else number);
        const second: u32 = @truncate(if (x.big) number else number >> 32);
        try x.print("\t.long 0x{x}, 0x{x}\n", .{ first, second });
    }

    /// Ranges of code under `name`, in the section that is open: anything with `start` and `end`. What
    /// has no `start` is left out.
    pub fn rangeList(x: *const Sink, name: []const u8, ranges: anytype) Error!void {
        try x.print("{s}{s}:\n", .{ x.local(), name });
        const word = x.wordName();
        for (ranges) |*r| {
            if (r.start.len == 0) continue;
            if (x.version >= 5) try x.print("\t.byte 6\n", .{});
            try x.print("\t{s} {s}, {s}\n", .{ word, r.start, r.end });
        }
        if (x.version >= 5) try x.print("\t.byte 0\n", .{}) else try x.print("\t{s} 0, 0\n", .{word});
    }
    /// One more list, while the entries are being written; `Value.ranges` names it by its number,
    /// which is not 0.
    pub fn moreRanges(x: *const Sink, number: u32, ranges: anytype) Error!void {
        var buf: [32]u8 = undefined;
        const name = std.fmt.bufPrint(&buf, "debug_ranges{d}", .{number}) catch unreachable;
        if (x.split != null and x.version >= 5) {
            try x.toRanges();
            try x.print("{s}{s}:\n", .{ x.local(), name });
            for (ranges) |*r| {
                if (r.start.len == 0) continue;
                const start = try x.newAddress(r.start);
                const end_ = try x.newAddress(r.end);
                try x.toRanges();
                try x.print("\t.byte 2\n\t.uleb128 {d}, {d}\n", .{ start, end_ });
            }
            try x.print("\t.byte 0\n", .{});
        } else {
            try x.toRanges();
            try x.rangeList(name, ranges);
        }
        try x.inner("debug_info");
    }
    /// Those of version 4 have addresses, and stay with the object.
    fn toRanges(x: *const Sink) Error!void {
        if (x.version < 5) try x.section("debug_ranges") else try x.inner("debug_rnglists");
    }

    fn toLocations(x: *const Sink) Error!void {
        try x.inner(if (x.version < 5) "debug_loc" else "debug_loclists");
    }
    /// Where a variable is in optimized code, while the entries are being written: the number for
    /// `Value.locations`, or null if it is nowhere.
    pub fn moreLocations(x: *const Sink, m: *const model.Model, v: model.Pieces) Error!?u32 {
        const list = m.pieces[v.first..][0..v.n];
        // Each step looks at all of them. Nobody writes that by hand.
        if (list.len == 0 or list.len > 2000) return null;
        const l = x.local();
        var begun = false;
        var at: u32 = 0;
        while (true) {
            var next: u32 = std.math.maxInt(u32);
            for (list) |*y| if (y.start < y.end) {
                if (y.start > at) next = @min(next, y.start) else if (y.end > at) next = @min(next, y.end);
            };
            if (next == std.math.maxInt(u32)) break;
            const from = at;
            at = next;
            const len = try x.places(list, from, v, false);
            if (len == 0) continue;
            const a = m.points[from];
            const b = m.points[next];
            // Numbers of addresses are made in another section.
            var numbers: [2]u32 = .{ 0, 0 };
            if (x.split != null) {
                numbers[0] = try x.pointAddress(a);
                if (x.version >= 5) numbers[1] = try x.pointAddress(b);
            }
            try x.toLocations();
            if (!begun) {
                begun = true;
                if (x.shapes.locations == 0) {
                    try x.print("{s}debug_locations0:\n", .{l});
                    if (x.version >= 5) try x.print("\t.long {s}debug_locations_end-{s}debug_locations_start\n{s}debug_locations_start:\n\t.short 5\n\t.byte {d}, 0\n\t.long 0\n", .{ l, l, l, x.word });
                }
                x.shapes.locations += 1;
                try x.print("{s}debug_locations{d}:\n", .{ l, x.shapes.locations });
            }
            const minus = [2][]const u8{ if (a.less) "-1" else "", if (b.less) "-1" else "" };
            if (x.split == null) {
                if (x.version >= 5) try x.print("\t.byte 7\n", .{});
                try x.print("\t{s} {s}{s}, {s}{s}\n", .{ x.wordName(), a.label, minus[0], b.label, minus[1] });
            } else if (x.version >= 5) {
                try x.print("\t.byte 2\n\t.uleb128 {d}, {d}\n", .{ numbers[0], numbers[1] });
            } else try x.print("\t.byte 3\n\t.uleb128 {d}\n\t.long {s}{s}-{s}\n", .{ numbers[0], b.label, minus[1], a.label });
            if (x.version >= 5) try x.print("\t.uleb128 {d}\n", .{len}) else try x.print("\t.short {d}\n", .{len});
            _ = try x.places(list, from, v, true);
        }
        if (!begun) return null;
        if (x.version >= 5 or x.split != null) try x.print("\t.byte 0\n", .{}) else try x.print("\t{s} 0, 0\n", .{x.wordName()});
        try x.inner("debug_info");
        return x.shapes.locations;
    }
    /// The number of the address of a point.
    fn pointAddress(x: *const Sink, p: model.Point) Error!u32 {
        try x.section("debug_addr");
        try x.print("\t{s} {s}{s}\n", .{ x.wordName(), p.label, if (p.less) "-1" else "" });
        x.shapes.addresses += 1;
        return x.shapes.addresses - 1;
    }
    /// The bytes of the expression for all that `list` has from the point `at` on, and with `out` the
    /// expression. 0: nothing is known there.
    fn places(x: *const Sink, list: []const model.Piece, at: u32, v: model.Pieces, out: bool) Error!u32 {
        var len: u32 = 0;
        var done: u32 = 0;
        var known = false;
        while (true) {
            var best: ?*const model.Piece = null;
            for (list) |*y| {
                if (y.start > at or y.end <= at or y.off < done) continue;
                if (best == null or y.off < best.?.off) best = y;
            }
            const y = best orelse break;
            const alone = y.off == 0 and y.size >= v.size;
            // Half an address is nothing.
            if (v.behind and !alone) return 0;
            var p: Expression = .{};
            // The bytes in front of it are nowhere.
            if (y.off > done) {
                p.byte(op_piece);
                p.unsigned(y.off - done);
            }
            done = y.off + y.size;
            var found = true;
            var link: ?[]const u8 = null;
            var rest: Expression = .{};
            switch (y.at) {
                .register => |r| if (v.behind) {
                    if (r < 32) p.byte(op_breg + @as(u8, @intCast(r))) else {
                        p.byte(op_bregx);
                        p.unsigned(r);
                    }
                    p.signed(0);
                } else if (r < 32) p.byte(op_reg + @as(u8, @intCast(r))) else {
                    p.byte(op_regx);
                    p.unsigned(r);
                },
                .memory => |to| {
                    p.byte(op_breg + @as(u8, @intCast(to.reg)));
                    p.signed(to.off);
                    if (v.behind) p.byte(op_deref);
                },
                .through => |to| {
                    p.byte(op_breg + @as(u8, @intCast(to.at.reg)));
                    p.signed(to.at.off);
                    p.further(to.off);
                    if (v.behind) p.byte(op_deref);
                },
                .address => |to| {
                    p.byte(op_breg + @as(u8, @intCast(to.reg)));
                    p.signed(to.off);
                    if (!v.behind) p.byte(op_stack_value);
                },
                .value => |n| if (v.behind or y.size > 8) {
                    found = false;
                } else {
                    p.byte(op_implicit_value);
                    p.byte(@intCast(y.size));
                    var bits: u64 = @bitCast(n);
                    for (0..y.size) |_| {
                        p.byte(@truncate(bits));
                        bits >>= 8;
                    }
                },
                // The other file has no addresses.
                .symbol => |to| if (x.split != null or to.off < 0) {
                    found = false;
                } else {
                    p.byte(op_addr);
                    link = to.link;
                    if (to.off != 0) {
                        rest.byte(op_plus_uconst);
                        rest.unsigned(@intCast(to.off));
                    }
                    if (!v.behind) rest.byte(op_stack_value);
                },
            }
            known = known or found;
            if (!alone) {
                rest.byte(op_piece);
                rest.unsigned(y.size);
            }
            len += @as(u32, p.len) + rest.len + @as(u32, if (link != null) x.word else 0);
            if (out) {
                for (p.bytes[0..p.len]) |b| try x.print("\t.byte {d}\n", .{b});
                if (link) |name| {
                    try x.print("\t{s} ", .{x.wordName()});
                    try x.symbol(name);
                    try x.print("\n", .{});
                }
                for (rest.bytes[0..rest.len]) |b| try x.print("\t.byte {d}\n", .{b});
            }
            if (alone) break;
        }
        return if (known) len else 0;
    }
    /// Ends the unit and writes the shapes.
    pub fn end(x: *const Sink) Error!void {
        const l = x.local();
        try x.close();
        try x.print("{s}debug_info2:\n", .{l});
        if (x.version >= 5) {
            try x.toRanges();
            try x.print("{s}debug_lists2:\n", .{l});
            if (x.shapes.locations != 0) {
                try x.toLocations();
                try x.print("{s}debug_locations_end:\n", .{l});
            }
            if (x.split != null) {
                try x.section("debug_addr");
                try x.print("{s}debug_addr2:\n", .{l});
            }
        }
        try x.inner("debug_abbrev");
        var at: u32 = 0;
        var code: u32 = 1;
        while (at < x.shapes.len) : (code += 1) {
            const words = x.shapes.words[at + 1 ..][0..x.shapes.words[at]];
            at += 1 + @as(u32, @intCast(words.len));
            try x.print("\t.uleb128 {d}, {d}\n\t.byte {d}\n", .{ code, words[0] >> 1, words[0] & 1 });
            var k: usize = 1;
            while (k < words.len) : (k += 2) try x.print("\t.uleb128 {d}, {d}\n", .{ words[k], words[k + 1] });
            try x.print("\t.byte 0, 0\n", .{});
        }
        try x.print("\t.byte 0\n", .{});
    }

    pub fn put(x: *const Sink, e: *const Entry) Error!void {
        const l = x.local();
        const code = try x.shapes.number(e, x.splitVersion());
        // Numbers of the addresses, in order.
        var addresses: [14]u32 = undefined;
        if (x.split != null) {
            var any = false;
            for (e.values[0..e.n], addresses[0..e.n]) |*v, *to| {
                to.* = try x.newAddress(switch (v.*) {
                    .address => |y| y,
                    .expression => |*y| y.link orelse continue,
                    else => continue,
                });
                any = true;
            }
            if (any) try x.inner("debug_info");
        }
        try x.print("\t.uleb128 {d}\n", .{code});
        for (e.values[0..e.n], 0..) |v, k| switch (v) {
            .flag => {},
            .byte => |y| try x.print("\t.byte {d}\n", .{y}),
            .half => |y| try x.print("\t.short {d}\n", .{y}),
            .number => |y| try x.print("\t.uleb128 {d}\n", .{y}),
            .signed => |y| try x.print("\t.sleb128 {d}\n", .{y}),
            .text => |y| try x.string(y),
            .type => |y| try x.print("\t.long {s}debug_type{d}-{s}debug_info0\n", .{ l, y, l }),
            .member => |y| try x.print("\t.long {s}debug_member{d}-{s}debug_info0\n", .{ l, y, l }),
            .inner => |y| try x.print("\t.long {s}debug_inner{d}-{s}debug_info0\n", .{ l, y, l }),
            .identity => |y| try x.identity(y),
            .address => |y| if (x.split != null) try x.print("\t.uleb128 {d}\n", .{addresses[k]}) else try x.print("\t{s} {s}\n", .{ x.wordName(), y }),
            .length => |y| try x.print("\t.long {s}-{s}\n", .{ y[1], y[0] }),
            .offset => |y| try x.offsetFrom(y, y),
            .ranges => |y| if (x.split != null) {
                // From the start of the lists of this file.
                try x.print("\t.long {s}debug_ranges{d}-{s}{s}\n", .{ l, y, l, if (x.version < 5) "debug_ranges0" else "debug_lists0" });
            } else {
                var buf: [32]u8 = undefined;
                const name = std.fmt.bufPrint(&buf, "debug_ranges{d}", .{y}) catch unreachable;
                try x.offsetFrom(name, if (x.version < 5) "debug_ranges0" else "debug_lists0");
            },
            .locations => |y| {
                var buf: [32]u8 = undefined;
                const name = std.fmt.bufPrint(&buf, "debug_locations{d}", .{y}) catch unreachable;
                if (x.split != null) try x.print("\t.long {s}{s}-{s}debug_locations0\n", .{ l, name, l }) else try x.offsetFrom(name, "debug_locations0");
            },
            .expression => |*y| if (x.split != null and y.link != null) {
                // The last operation is the one for the address: it takes the number instead.
                var number = addresses[k];
                var size: u32 = 1;
                while (number >= 0x80) : (number >>= 7) size += 1;
                try x.print("\t.uleb128 {d}\n", .{y.len + size});
                for (y.bytes[0 .. y.len - 1]) |b| try x.print("\t.byte {d}\n", .{b});
                try x.print("\t.byte {d}\n\t.uleb128 {d}\n", .{ @as(u8, if (x.version < 5) 0xfb else 0xa1), addresses[k] });
            } else {
                try x.print("\t.uleb128 {d}\n", .{@as(u32, y.len) + if (y.link != null) x.word else 0});
                for (y.bytes[0..y.len]) |b| try x.print("\t.byte {d}\n", .{b});
                if (y.link) |link| {
                    try x.print("\t{s} ", .{x.wordName()});
                    try x.symbol(link);
                    try x.print("\n", .{});
                }
            },
        };
    }
    /// The end of what is inside of an entry.
    pub fn close(x: *const Sink) Error!void {
        try x.print("\t.byte 0\n", .{});
    }
};

pub const Options = struct {
    w: *std.Io.Writer,
    format: Format,
    word: u8,
    sigil: u8 = '@',
    version: u16 = 4,
    /// Registers are locals of WebAssembly.
    wasm: bool = false,
    split: ?Split = null,
    big: bool = false,
    /// Room for the shapes of entries: a few thousand words.
    shapes: []u32,
};

/// Everything in `m`. Of the members of classes it knows what C has: fields and bits, besides bases
/// that are not virtual.
pub fn write(m: *const model.Model, o: Options) Error!void {
    var shapes: Shapes = .{ .words = o.shapes };
    const x: Sink = .{ .w = o.w, .format = o.format, .word = o.word, .sigil = o.sigil, .version = o.version, .shapes = &shapes, .split = o.split, .big = o.big };
    var unit: Entry = .{ .tag = .compile_unit, .children = true };
    if (m.producer.len != 0) unit.add(.producer, .{ .text = m.producer });
    // C99, C++14; from version 5 on C11 and C++17 have numbers.
    unit.add(.language, .{ .half = switch (m.language) {
        .c => if (o.version < 5) 0x0c else 0x1d,
        .cpp => if (o.version < 5) 0x21 else 0x2b,
    } });
    unit.add(.name, .{ .text = m.path });
    if (m.directory.len != 0) unit.add(.comp_dir, .{ .text = m.directory });
    try x.begin(&unit, m.functions);
    var t: Tree = .{ .x = &x, .m = m, .wasm = o.wasm };
    for (m.functions) |*f| try t.function(f);
    for (m.globals) |*g| {
        var e: Entry = .{ .tag = .variable };
        e.add(.name, .{ .text = g.name });
        source(&e, g);
        typed(&e, g.type);
        if (g.external) e.add(.external, .flag);
        // Where the variables of a thread are the assembler cannot say.
        if (!g.thread_local) e.add(.location, .{ .expression = address(g.link) });
        try x.put(&e);
    }
    for (0..m.types.len) |i| try t.typeEntry(@intCast(i));
    try x.end();
}

fn source(e: *Entry, y: anytype) void {
    if (y.file == 0) return;
    e.add(.decl_file, .{ .number = y.file });
    e.add(.decl_line, .{ .number = y.line });
}
fn typed(e: *Entry, t: u32) void {
    if (t != none) e.add(.type, .{ .type = t });
}
fn address(link: []const u8) Expression {
    var p: Expression = .{ .link = link };
    p.byte(op_addr);
    return p;
}

const Tree = struct {
    x: *const Sink,
    m: *const model.Model,
    wasm: bool,
    lists: u32 = 0,

    fn function(t: *Tree, f: *const model.Function) Error!void {
        const x = t.x;
        const m = t.m;
        const ty: ?*const model.Type = if (f.type != none) &m.types[f.type] else null;
        var e: Entry = .{ .tag = .subprogram, .children = true };
        e.add(.name, .{ .text = f.name });
        source(&e, f);
        if (ty) |y| {
            if (m.language == .c) e.add(.prototyped, .flag);
            typed(&e, y.of);
        }
        if (f.external) e.add(.external, .flag);
        if (f.artificial) e.add(.artificial, .flag);
        if (f.no_return) e.add(.noreturn, .flag);
        e.add(.low_pc, .{ .address = f.start });
        e.add(.high_pc, .{ .length = .{ f.start, f.end } });
        if (!t.wasm) e.add(.frame_base, .{ .expression = .frameBase() }) else if (f.frame) |r| e.add(.frame_base, .{ .expression = .wasmFrameBase(r.reg) });
        try x.put(&e);
        try t.block(f, 0, 0);
        if (ty) |y| if (y.variadic) try x.put(&.{ .tag = .unspecified_parameters });
        try x.close();
    }
    fn block(t: *Tree, f: *const model.Function, scope: u32, depth: u32) Error!void {
        const x = t.x;
        const m = t.m;
        for (m.variables[f.first..][0..f.n]) |*y| {
            if (y.scope != scope) continue;
            var e: Entry = .{ .tag = if (y.parameter) .parameter else .variable };
            e.add(.name, .{ .text = y.name });
            source(&e, y);
            typed(&e, y.type);
            if (y.artificial) e.add(.artificial, .flag);
            switch (y.place) {
                .gone => {},
                .memory, .behind => |at| {
                    var p: Expression = if (t.wasm) .fromFrame(at.off) else .at(at);
                    if (y.place == .behind) p.byte(op_deref);
                    e.add(.location, .{ .expression = p });
                },
                .static => |link| e.add(.location, .{ .expression = address(link) }),
                .pieces => |z| if (try x.moreLocations(m, z)) |n| e.add(.location, .{ .locations = n }),
            }
            try x.put(&e);
        }
        const all = m.scopes[f.first_scope..][0..f.scopes];
        for (all, 0..) |*s, i| {
            if (s.parent != scope or i == scope) continue;
            const inner: u32 = @intCast(i);
            const shown = for (m.variables[f.first..][0..f.n]) |*y| {
                if (y.scope == inner) break true;
            } else false;
            // Deeper than anybody looks.
            if (depth == 200) continue;
            // One without variables is not shown: what is in it stands in the one around.
            if (!shown) {
                try t.block(f, inner, depth + 1);
                continue;
            }
            // Nothing is left of its code.
            if (s.n == 0) continue;
            var e: Entry = .{ .tag = .lexical_block, .children = true };
            const ranges = m.ranges[s.first..][0..s.n];
            if (ranges.len == 1) {
                e.add(.low_pc, .{ .address = ranges[0].start });
                e.add(.high_pc, .{ .length = .{ ranges[0].start, ranges[0].end } });
            } else {
                t.lists += 1;
                try x.moreRanges(t.lists, ranges);
                e.add(.ranges, .{ .ranges = t.lists });
            }
            try x.put(&e);
            try t.block(f, inner, depth + 1);
            try x.close();
        }
    }

    fn typeEntry(t: *Tree, number: u32) Error!void {
        const x = t.x;
        const m = t.m;
        const y = &m.types[number];
        var e: Entry = .{ .tag = .unspecified };
        const label = "{s}debug_type{d}:\n";
        const args = .{ x.local(), number };
        switch (y.kind) {
            .base => {
                const encoding: ?u8 = switch (y.encoding) {
                    .boolean => 2,
                    .complex => 3,
                    .float => 4,
                    .signed => 5,
                    .char, .signed_char => 6,
                    .unsigned => 7,
                    .unsigned_char => 8,
                    .utf => 0x10,
                    .wide => 5,
                    .nullptr, .unknown => null,
                };
                e.add(.name, .{ .text = y.name });
                if (encoding) |z| {
                    e.tag = .base;
                    e.add(.byte_size, .{ .number = y.size });
                    e.add(.encoding, .{ .byte = z });
                }
            },
            .pointer, .reference, .rvalue_reference => {
                e.tag = switch (y.kind) {
                    .pointer => .pointer,
                    .reference => .reference,
                    else => .rvalue_reference,
                };
                e.add(.byte_size, .{ .byte = x.word });
                typed(&e, y.of);
            },
            .member_pointer => {
                e.tag = .member_pointer;
                typed(&e, y.of);
                if (y.class != none) e.add(.containing_type, .{ .type = y.class });
            },
            .qualified => {
                if (y.is_const and y.is_volatile) {
                    // Around another one that nobody else refers to.
                    e.tag = .constant;
                    try x.print("{s}debug_inner{d}:\n", .{ x.local(), number });
                    var inner: Entry = .{ .tag = .@"volatile" };
                    typed(&inner, y.of);
                    try x.put(&inner);
                    e.add(.type, .{ .inner = number });
                } else {
                    e.tag = if (y.is_const) .constant else .@"volatile";
                    typed(&e, y.of);
                }
            },
            .atomic => {
                e.tag = .atomic;
                typed(&e, y.of);
            },
            .typedef => {
                e.tag = .typedef;
                e.add(.name, .{ .text = y.name });
                source(&e, y);
                typed(&e, y.of);
            },
            .array, .vector => {
                e.tag = .array;
                e.children = true;
                if (y.kind == .vector) e.add(.vector, .flag);
                typed(&e, y.of);
                try x.print(label, args);
                try x.put(&e);
                var z: Entry = .{ .tag = .subrange };
                if (y.count) |n| z.add(.count, .{ .number = n });
                try x.put(&z);
                return x.close();
            },
            .function => {
                e.tag = .subroutine;
                e.children = true;
                if (m.language == .c) e.add(.prototyped, .flag);
                typed(&e, y.of);
                try x.print(label, args);
                try x.put(&e);
                for (m.params[y.first..][0..y.n]) |p| {
                    var z: Entry = .{ .tag = .parameter };
                    typed(&z, p);
                    try x.put(&z);
                }
                if (y.variadic) try x.put(&.{ .tag = .unspecified_parameters });
                return x.close();
            },
            .enumeration, .structure, .class, .@"union" => return t.withMembers(number, y),
        }
        try x.print(label, args);
        try x.put(&e);
    }
    fn withMembers(t: *Tree, number: u32, y: *const model.Type) Error!void {
        const x = t.x;
        var e: Entry = .{ .children = true, .tag = switch (y.kind) {
            .enumeration => .enumeration,
            .@"union" => .@"union",
            else => .structure,
        } };
        if (y.name.len != 0) e.add(.name, .{ .text = y.name });
        source(&e, y);
        if (y.complete) e.add(.byte_size, .{ .number = y.size }) else e.add(.declaration, .flag);
        if (y.kind == .enumeration) typed(&e, y.of);
        try x.print("{s}debug_type{d}:\n", .{ x.local(), number });
        try x.put(&e);
        for (t.m.members[y.first..][0..y.n]) |*z| {
            var f: Entry = .{ .tag = .member };
            if (z.name.len != 0) f.add(.name, .{ .text = z.name });
            switch (z.kind) {
                .enumerator => {
                    f.tag = .enumerator;
                    f.add(.const_value, switch (z.value) {
                        .u => |v| .{ .number = v },
                        .i => |v| .{ .signed = v },
                    });
                },
                .field => {
                    source(&f, z);
                    typed(&f, z.type);
                    f.add(.data_member_location, .{ .number = z.offset });
                },
                .bits => {
                    source(&f, z);
                    typed(&f, z.type);
                    f.add(.bit_size, .{ .number = z.bits });
                    f.add(.data_bit_offset, .{ .number = z.bit });
                },
                .base => {
                    f.tag = .inheritance;
                    typed(&f, z.type);
                    f.add(.data_member_location, .{ .number = z.offset });
                },
                .virtual_base, .static, .method, .table => continue,
            }
            try x.put(&f);
        }
        try x.close();
    }
};

test write {
    const types = [_]model.Type{
        .{ .kind = .base, .name = "int", .size = 4, .encoding = .signed },
        .{ .kind = .structure, .name = "Pair", .size = 8, .n = 2 },
        .{ .kind = .pointer, .of = 1, .size = 8 },
        .{ .kind = .qualified, .of = 0, .is_const = true, .is_volatile = true },
    };
    const members = [_]model.Member{
        .{ .kind = .field, .name = "a", .type = 0 },
        .{ .kind = .bits, .name = "b", .type = 0, .offset = 4, .bit = 32, .bits = 3 },
    };
    const m: model.Model = .{
        .path = "a.c",
        .types = &types,
        .members = &members,
        .functions = &.{.{ .name = "main", .link = "main", .external = true, .start = ".Lb", .end = ".Le", .scopes = 2, .n = 2 }},
        .scopes = &.{ .{}, .{ .parent = 0, .first = 0, .n = 2 } },
        .ranges = &.{ .{ .start = ".L1", .end = ".L2" }, .{ .start = ".L3", .end = ".Le" } },
        .variables = &.{
            .{ .name = "p", .type = 2, .parameter = true, .place = .{ .memory = .{ .reg = 6, .off = -24 } } },
            .{ .name = "i", .type = 3, .scope = 1, .place = .gone },
        },
    };
    for ([_]u16{ 4, 5 }) |version| {
        var buf: [16 << 10]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        var shapes: [500]u32 = undefined;
        try write(&m, .{ .w = &w, .format = .elf, .word = 8, .version = version, .shapes = &shapes });
        const text = w.buffered();
        const list = if (version == 4) ".Ldebug_ranges1:\n\t.quad .L1, .L2\n\t.quad .L3, .Le\n\t.quad 0, 0\n" else ".Ldebug_ranges1:\n\t.byte 6\n\t.quad .L1, .L2\n\t.byte 6\n\t.quad .L3, .Le\n\t.byte 0\n";
        for ([_][]const u8{ list, "\t.asciz \"Pair\"\n", "\t.long .Ldebug_type2-.Ldebug_info0\n", "\t.long .Ldebug_inner3-.Ldebug_info0\n", "\t.byte 118\n\t.byte 104\n", if (version == 4) "\t.short 4\n" else "\t.short 5\n\t.byte 1, 8\n" }) |part|
            if (std.mem.indexOf(u8, text, part) == null) {
                std.debug.print("no '{s}' in:\n{s}\n", .{ part, text });
                return error.TestUnexpectedResult;
            };
    }
}

test "locations: a variable in pieces that move" {
    const m: model.Model = .{
        .path = "a.c",
        .types = &.{.{ .kind = .base, .name = "long", .size = 8, .encoding = .signed }},
        .functions = &.{.{ .name = "main", .link = "main", .external = true, .start = ".Lb", .end = ".Le", .scopes = 1, .n = 3 }},
        .scopes = &.{.{}},
        .points = &.{ .{ .label = ".L1" }, .{ .label = ".L2" }, .{ .label = ".L3", .less = true } },
        .pieces = &.{
            // The first half stays, the second one moves.
            .{ .start = 0, .end = 2, .off = 0, .size = 4, .at = .{ .register = 3 } },
            .{ .start = 0, .end = 1, .off = 4, .size = 4, .at = .{ .value = 7 } },
            .{ .start = 1, .end = 2, .off = 4, .size = 4, .at = .{ .memory = .{ .reg = 7, .off = 16 } } },
            .{ .start = 1, .end = 2, .off = 0, .size = 8, .at = .{ .register = 40 } },
            .{ .start = 0, .end = 1, .off = 0, .size = 8, .at = .{ .value = 7 } },
        },
        .variables = &.{
            .{ .name = "a", .type = 0, .place = .{ .pieces = .{ .first = 0, .n = 3, .size = 8 } } },
            .{ .name = "b", .type = 0, .place = .{ .pieces = .{ .first = 3, .n = 1, .size = 8 } } },
            // Its address is a number: nobody can say what is there.
            .{ .name = "c", .type = 0, .place = .{ .pieces = .{ .first = 4, .n = 1, .size = 8, .behind = true } } },
        },
    };
    const both = "\t.byte 83\n\t.byte 147\n\t.byte 4\n\t.byte 119\n\t.byte 16\n\t.byte 147\n\t.byte 4\n";
    for ([_]u16{ 4, 5 }) |version| for ([_]?Split{ null, .{ .name = "a.dwo" } }) |split| {
        var buf: [16 << 10]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        var shapes: [500]u32 = undefined;
        try write(&m, .{ .w = &w, .format = .elf, .word = 8, .version = version, .shapes = &shapes, .split = split });
        const text = w.buffered();
        const first: []const u8 = if (split == null)
            (if (version == 4) "\t.quad .L2, .L3-1\n\t.short 7\n" else "\t.byte 7\n\t.quad .L2, .L3-1\n\t.uleb128 7\n")
        else
            (if (version == 4) "\t.long .L3-1-.L2\n\t.short 7\n" else "\t.byte 2\n\t.uleb128 3, 4\n\t.uleb128 7\n");
        const at = std.mem.indexOf(u8, text, both) orelse return error.TestUnexpectedResult;
        try std.testing.expect(std.mem.endsWith(u8, text[0..at], first));
        try std.testing.expect(std.mem.indexOf(u8, text, "\t.byte 144\n\t.byte 40\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "debug_locations2:\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "debug_locations3:\n") == null);
    };
}

test "split: nothing for the linker in the other file" {
    const m: model.Model = .{
        .path = "a.c",
        .types = &.{.{ .kind = .base, .name = "int", .size = 4, .encoding = .signed }},
        .functions = &.{.{ .name = "main", .link = "main", .external = true, .start = ".Lb", .end = ".Le", .scopes = 2, .n = 1 }},
        .scopes = &.{ .{}, .{ .parent = 0, .first = 0, .n = 2 } },
        .ranges = &.{ .{ .start = ".L1", .end = ".L2" }, .{ .start = ".L3", .end = ".Le" } },
        .variables = &.{.{ .name = "i", .type = 0, .scope = 1, .place = .{ .memory = .{ .reg = 6, .off = -24 } } }},
        .globals = &.{.{ .name = "g", .type = 0, .link = "g", .external = true }},
    };
    for ([_]u16{ 4, 5 }) |version| {
        var buf: [16 << 10]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        var shapes: [500]u32 = undefined;
        try write(&m, .{ .w = &w, .format = .elf, .word = 8, .version = version, .shapes = &shapes, .split = .{ .name = "a.dwo", .directory = "/src" } });
        const text = w.buffered();
        for ([_][]const u8{
            "\t.asciz \"/src\"\n\t.asciz \"a.dwo\"\n",
            "\t.section .debug_info.dwo,\"e\",@progbits\n",
            "\t.section .debug_addr,\"\",@progbits\n\t.quad .Lb\n",
            "\t.section .debug_addr,\"\",@progbits\n\t.quad g\n",
            // The number of the variable's address.
            if (version == 4) "\t.uleb128 2\n\t.byte 251\n\t.uleb128 1\n" else "\t.uleb128 2\n\t.byte 161\n\t.uleb128 5\n",
        }) |part| if (std.mem.indexOf(u8, text, part) == null) {
            std.debug.print("no '{s}' in:\n{s}\n", .{ part, text });
            return error.TestUnexpectedResult;
        };
        // No address in a section that is not linked.
        var parts = std.mem.splitSequence(u8, text, "\t.section ");
        while (parts.next()) |part| {
            const name = part[0 .. std.mem.indexOfScalar(u8, part, ',') orelse continue];
            if (std.mem.endsWith(u8, name, ".dwo")) try std.testing.expect(std.mem.indexOf(u8, part, ".quad") == null);
        }
    }
}
