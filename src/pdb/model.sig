//! What a program tells debuggers, before it becomes DWARF or CodeView: types, functions with their
//! blocks and variables, and the variables of the program. A front end fills these tables in its own
//! memory; `dwarf.sig` and `codeview.sig` write them as assembly text. Tables refer to each other by
//! index, and nothing here owns anything.

pub const none: u32 = 0xffff_ffff;

pub const Model = struct {
    language: enum { c, cpp } = .c,
    /// The compiler, the file it read, and where it stood.
    producer: []const u8 = "Sig",
    path: []const u8,
    directory: []const u8 = "",
    version: [4]u16 = @splat(0),
    types: []const Type = &.{},
    members: []const Member = &.{},
    /// Types of parameters, for `Type.first` of functions.
    params: []const u32 = &.{},
    functions: []const Function = &.{},
    scopes: []const Scope = &.{},
    ranges: []const Range = &.{},
    variables: []const Variable = &.{},
    pieces: []const Piece = &.{},
    points: []const Point = &.{},
    globals: []const Global = &.{},
};

pub const Encoding = enum {
    boolean,
    signed,
    unsigned,
    /// `char` itself, `signed char` and `unsigned char`.
    char,
    signed_char,
    unsigned_char,
    /// char8_t, char16_t and char32_t.
    utf,
    wide,
    float,
    complex,
    /// The type of `nullptr`.
    nullptr,
    /// Bytes nobody can say more about.
    unknown,
};

/// Type `none` is `void`.
pub const Type = struct {
    kind: Kind,
    /// Of types with a name: with everything it is in. Empty: it has none.
    name: []const u8 = "",
    /// Of a class without a name, or with one that another file may give to another class: what tells
    /// it from the others.
    unique: []const u8 = "",
    /// What it points to, has as elements, returns, is a name for, or counts with.
    of: u32 = none,
    /// Of a pointer to a member.
    class: u32 = none,
    size: u64 = 0,
    encoding: Encoding = .unknown,
    /// Of `long` with 4 bytes: it is another type than `int`.
    long: bool = false,
    is_const: bool = false,
    is_volatile: bool = false,
    /// Of an array; null: nobody knows.
    count: ?u64 = null,
    /// False: only its name is known.
    complete: bool = true,
    variadic: bool = false,
    /// `Model.members`; of a function `Model.params`.
    first: u32 = 0,
    n: u32 = 0,
    file: u32 = 0,
    line: u32 = 0,

    pub const Kind = enum {
        base,
        pointer,
        reference,
        rvalue_reference,
        member_pointer,
        qualified,
        atomic,
        array,
        vector,
        function,
        structure,
        class,
        @"union",
        enumeration,
        typedef,
    };
    pub fn isRecord(t: *const Type) bool {
        return t.kind == .structure or t.kind == .class or t.kind == .@"union";
    }
};

pub const Access = enum { private, protected, public };

pub const Member = struct {
    kind: enum { field, bits, base, virtual_base, static, method, enumerator, table },
    name: []const u8 = "",
    type: u32 = none,
    /// Bytes from the start. Of a virtual base: its place in the table of these.
    offset: u64 = 0,
    /// Of bits: from the start of the object, and how many. Of a virtual base: where the pointer to
    /// that table is.
    bit: u64 = 0,
    bits: u32 = 0,
    access: Access = .public,
    /// Of a method.
    virtual: bool = false,
    static: bool = false,
    constructor: bool = false,
    artificial: bool = false,
    /// What `this` is.
    this: u32 = none,
    /// Of an enumerator.
    value: union(enum) { u: u64, i: i64 } = .{ .u = 0 },
    file: u32 = 0,
    line: u32 = 0,
};

/// Code between two labels.
pub const Range = struct { start: []const u8, end: []const u8 };
/// From this label on the code belongs to block `scope` of its function.
pub const Mark = struct { scope: u32, label: []const u8 };

/// A block. The first one of a function is the function itself.
pub const Scope = struct {
    /// Counts from the first one of the function, as `Variable.scope` does.
    parent: u32 = none,
    /// `Model.ranges`; what the blocks inside have is a part of it.
    first: u32 = 0,
    n: u32 = 0,
};

pub const Place = union(enum) {
    /// The optimizer has removed it.
    gone,
    /// Bytes after what a register holds, by the register's DWARF number.
    memory: At,
    /// Its address is there.
    behind: At,
    /// It lives as long as the program; the symbol.
    static: []const u8,
    /// In optimized code: now here and now there.
    pieces: Pieces,
    pub const At = struct { reg: u32, off: i64 };
};
/// `Model.pieces` of a variable of `size` bytes. What none of them has the optimizer has removed.
pub const Pieces = struct {
    first: u32,
    n: u32,
    size: u32,
    /// They are of the address of the variable.
    behind: bool = false,
};
/// Where `size` bytes of a variable from `off` on are between two of the points of its function.
/// Those of the same bytes do not overlap in the code.
pub const Piece = struct { start: u32, end: u32, off: u32, size: u32, at: Found };
pub const Found = union(enum) {
    /// DWARF's number.
    register: u32,
    memory: Place.At,
    /// `off` bytes after the address that is there.
    through: struct { at: Place.At, off: u32 },
    /// The bytes of this number, the lowest first.
    value: i64,
    /// The value is an address: what a register holds and `off`, or that of a symbol and `off`.
    address: Place.At,
    symbol: struct { link: []const u8, off: i64 },
};
/// Here, or one byte in front: inside of the last instruction, a call. `Model.points` has those of a
/// function in the order of the code.
pub const Point = struct { label: []const u8, less: bool = false };

/// Tells `ctx` with `add` where the parts of slot `s` of `f` are, an `ir.Func` whose code is written,
/// and gives back how many these were. `slots`: what the slots count from; `first`: the number of the
/// first point of `f`; `ctx.symbol` knows the front end's symbols, or gives null.
pub fn piecesOf(f: anytype, s: u32, slots: Place.At, first: u32, ctx: anytype) !u32 {
    var n: u32 = 0;
    for (f.vars.locations) |*x| {
        if (x.slot != s) continue;
        const at: Found = switch (x.place) {
            .reg => |r| .{ .register = r },
            .slot, .address => |y| blk: {
                const z = &f.slots[y.slot];
                if (!z.used or slots.reg == none) continue;
                const to: Place.At = .{ .reg = slots.reg, .off = slots.off + z.off + y.off };
                break :blk if (x.place == .slot) .{ .memory = to } else .{ .address = to };
            },
            .constant => |v| .{ .value = v },
            .symbol => |y| .{ .symbol = .{ .link = ctx.symbol(y.sym) orelse continue, .off = y.off } },
        };
        try ctx.add(.{ .start = first + x.start, .end = first + x.end, .off = x.off, .size = x.size, .at = at });
        n += 1;
    }
    return n;
}

pub const Variable = struct {
    name: []const u8,
    type: u32,
    scope: u32 = 0,
    parameter: bool = false,
    artificial: bool = false,
    place: Place,
    file: u32 = 0,
    line: u32 = 0,
};

pub const Function = struct {
    name: []const u8,
    /// The namespace it is in; empty: none.
    space: []const u8 = "",
    link: []const u8,
    external: bool,
    artificial: bool = false,
    no_return: bool = false,
    optimized: bool = false,
    type: u32 = none,
    /// Of a member function: the class and what `this` is.
    class: u32 = none,
    this: u32 = none,
    constructor: bool = false,
    start: []const u8,
    end: []const u8,
    /// Its section has this symbol, and the linker keeps one of several.
    group: []const u8 = "",
    /// Bytes of its frame, and the register its variables count from; null: not known.
    frame: ?struct { size: u32, saved: u32, reg: u32 } = null,
    first_scope: u32 = 0,
    scopes: u32 = 0,
    first: u32 = 0,
    n: u32 = 0,
    file: u32 = 0,
    line: u32 = 0,
};

pub const Global = struct {
    name: []const u8,
    link: []const u8,
    type: u32,
    external: bool,
    thread_local: bool = false,
    group: []const u8 = "",
    file: u32 = 0,
    line: u32 = 0,
};

/// Whether block `x` is `of` or inside of it.
pub fn isInside(scopes: []const Scope, x: u32, of: u32) bool {
    var i = x;
    while (i != none and i < scopes.len) : (i = scopes[i].parent) if (i == of) return true;
    return false;
}

/// The code of block `scope` as `marks` tell it: calls `add` with each range. `end`: the
/// label behind the function. Ranges that follow each other become one.
pub fn rangesOf(scopes: []const Scope, scope: u32, marks: []const Mark, end: []const u8, ctx: anytype) !void {
    var from: ?[]const u8 = null;
    for (marks) |m| {
        const inside = isInside(scopes, m.scope, scope);
        if (inside and from == null) from = m.label;
        if (!inside) if (from) |start| {
            try ctx.add(.{ .start = start, .end = m.label });
            from = null;
        };
    }
    if (from) |start| try ctx.add(.{ .start = start, .end = end });
}

const std = @import("std");

test rangesOf {
    const scopes = [_]Scope{ .{}, .{ .parent = 0 }, .{ .parent = 1 }, .{ .parent = 0 } };
    const marks = [_]Mark{ .{ .scope = 0, .label = "a" }, .{ .scope = 1, .label = "b" }, .{ .scope = 2, .label = "c" }, .{ .scope = 3, .label = "d" }, .{ .scope = 1, .label = "e" } };
    const List = struct {
        items: [4]Range = undefined,
        n: usize = 0,
        fn add(l: *@This(), r: Range) error{NoSpace}!void {
            if (l.n == l.items.len) return error.NoSpace;
            l.items[l.n] = r;
            l.n += 1;
        }
    };
    var l: List = .{};
    try rangesOf(&scopes, 1, &marks, "end", &l);
    try std.testing.expectEqual(2, l.n);
    try std.testing.expectEqualStrings("b", l.items[0].start);
    try std.testing.expectEqualStrings("d", l.items[0].end);
    try std.testing.expectEqualStrings("e", l.items[1].start);
    try std.testing.expectEqualStrings("end", l.items[1].end);
}
