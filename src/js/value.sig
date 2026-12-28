//! Values and the cells behind them. A value is 64 bits: a double, or one of
//! the patterns that no double uses, with a tag in the top 16 bits and an
//! integer or an address below.
const std = @import("std");
const heap = @import("heap.sig");
pub const Cell = heap.Cell;

pub const Value = extern struct {
    bits: u64,

    const T_INT: u64 = 0xFFF9;
    const T_MISC: u64 = 0xFFFA;
    const T_OBJECT: u64 = 0xFFFB;
    const T_STRING: u64 = 0xFFFC;
    const T_SYMBOL: u64 = 0xFFFD;
    const T_BIGINT: u64 = 0xFFFE;
    /// Never seen by scripts: a cell, or a mark on the stack.
    const T_INNER: u64 = 0xFFFF;

    pub const undef = misc(0);
    pub const nil = misc(1);
    pub const no = misc(2);
    pub const yes = misc(3);
    /// A gap in an array, a variable before its declaration, "nothing".
    pub const hole = misc(4);

    fn misc(n: u64) Value {
        return .{ .bits = (T_MISC << 48) | n };
    }
    pub inline fn tag(v: Value) u64 {
        return v.bits >> 48;
    }
    pub inline fn eql(a: Value, b: Value) bool {
        return a.bits == b.bits;
    }
    pub inline fn int(i: i32) Value {
        return .{ .bits = (T_INT << 48) | @as(u32, @bitCast(i)) };
    }
    pub inline fn boolean(b: bool) Value {
        return if (b) yes else no;
    }
    pub fn num(x: f64) Value {
        // A whole number that fits is kept as an integer, -0 is not one.
        if (x >= -2147483648 and x <= 2147483647) {
            const i: i32 = @intFromFloat(x);
            if (@as(f64, @floatFromInt(i)) == x and (i != 0 or @as(u64, @bitCast(x)) == 0)) return int(i);
        }
        if (x != x) return .{ .bits = 0x7FF8_0000_0000_0000 };
        return .{ .bits = @bitCast(x) };
    }
    pub const nan = Value{ .bits = 0x7FF8_0000_0000_0000 };
    pub fn count(n: anytype) Value {
        return num(@floatFromInt(n));
    }
    pub inline fn obj(o: anytype) Value {
        return .{ .bits = (T_OBJECT << 48) | @intFromPtr(o) };
    }
    pub inline fn str(s: *String) Value {
        return .{ .bits = (T_STRING << 48) | @intFromPtr(s) };
    }
    pub inline fn sym(s: *Symbol) Value {
        return .{ .bits = (T_SYMBOL << 48) | @intFromPtr(s) };
    }
    pub inline fn big(b: *BigInt) Value {
        return .{ .bits = (T_BIGINT << 48) | @intFromPtr(b) };
    }
    pub inline fn cell(c: anytype) Value {
        return .{ .bits = (T_INNER << 48) | @intFromPtr(c) };
    }
    /// A mark on the stack: an address in the code, with a kind in bit 40.
    pub inline fn marker(kind: u8, pc: u32) Value {
        return .{ .bits = (T_INNER << 48) | (@as(u64, 1) << 47) | (@as(u64, kind) << 40) | pc };
    }

    pub inline fn isInt(v: Value) bool {
        return v.tag() == T_INT;
    }
    pub inline fn isDouble(v: Value) bool {
        return v.tag() < T_INT;
    }
    pub inline fn isNumber(v: Value) bool {
        return v.tag() <= T_INT;
    }
    pub inline fn isObject(v: Value) bool {
        return v.tag() == T_OBJECT;
    }
    pub inline fn isString(v: Value) bool {
        return v.tag() == T_STRING;
    }
    pub inline fn isSymbol(v: Value) bool {
        return v.tag() == T_SYMBOL;
    }
    pub inline fn isBig(v: Value) bool {
        return v.tag() == T_BIGINT;
    }
    pub inline fn isBool(v: Value) bool {
        return v.bits | 1 == yes.bits;
    }
    pub inline fn isUndef(v: Value) bool {
        return v.bits == undef.bits;
    }
    pub inline fn isNil(v: Value) bool {
        return v.bits == nil.bits;
    }
    pub inline fn isNullish(v: Value) bool {
        return v.bits | 1 == nil.bits;
    }
    pub inline fn isHole(v: Value) bool {
        return v.bits == hole.bits;
    }
    pub inline fn isCell(v: Value) bool {
        return v.tag() >= T_OBJECT and !v.isMarker() and v.bits != 0;
    }
    pub inline fn isMarker(v: Value) bool {
        return v.bits >> 47 == 0x1FFFF;
    }
    pub inline fn asInt(v: Value) i32 {
        return @bitCast(@as(u32, @truncate(v.bits)));
    }
    /// Of a number.
    pub inline fn asNum(v: Value) f64 {
        return if (v.isInt()) @floatFromInt(v.asInt()) else @bitCast(v.bits);
    }
    inline fn addr(v: Value) usize {
        return @intCast(v.bits & 0xFFFF_FFFF_FFFF);
    }
    pub inline fn asObj(v: Value) *Object {
        return @ptrFromInt(v.addr());
    }
    pub inline fn asStr(v: Value) *String {
        return @ptrFromInt(v.addr());
    }
    pub inline fn asSym(v: Value) *Symbol {
        return @ptrFromInt(v.addr());
    }
    pub inline fn asBig(v: Value) *BigInt {
        return @ptrFromInt(v.addr());
    }
    pub inline fn asCell(v: Value) *Cell {
        return @ptrFromInt(v.addr());
    }
    pub inline fn asBox(v: Value) *Box {
        return @ptrFromInt(v.addr());
    }
    pub fn isBox(v: Value) bool {
        return v.tag() == T_INNER and v.isCell() and v.asCell().kind == .box;
    }
    pub inline fn markerKind(v: Value) u8 {
        return @truncate((v.bits >> 40) & 0x7F);
    }
    pub inline fn markerPc(v: Value) u32 {
        return @truncate(v.bits);
    }
    pub fn object(v: Value) ?*Object {
        return if (v.isObject()) v.asObj() else null;
    }
    pub fn isCallable(v: Value) bool {
        return v.isObject() and v.asObj().flags.callable;
    }
    /// The object if it is of the class.
    pub fn as(v: Value, class: Class) ?*Object {
        return if (v.isObject() and v.asObj().class == class) v.asObj() else null;
    }
    pub fn truthy(v: Value) bool {
        return switch (v.tag()) {
            T_INT => v.asInt() != 0,
            T_MISC => v.bits == yes.bits,
            T_OBJECT, T_SYMBOL => true,
            T_STRING => v.asStr().len != 0,
            T_BIGINT => v.asBig().len != 0,
            else => blk: {
                const x: f64 = @bitCast(v.bits);
                break :blk x == x and x != 0;
            },
        };
    }
};

/// What a string is made of: one byte a unit when all are below 256.
pub const Chars = union(enum) {
    a: []const u8,
    w: []const u16,

    pub inline fn len(c: Chars) usize {
        return switch (c) {
            inline else => |s| s.len,
        };
    }
    pub inline fn at(c: Chars, i: usize) u16 {
        return switch (c) {
            inline else => |s| s[i],
        };
    }
    pub fn sub(c: Chars, from: usize, to: usize) Chars {
        return switch (c) {
            .a => |s| .{ .a = s[from..to] },
            .w => |s| .{ .w = s[from..to] },
        };
    }
    /// The character at i, a pair of surrogates taken together.
    pub fn point(c: Chars, i: usize) struct { cp: u32, n: u8 } {
        const u = c.at(i);
        if (u & 0xFC00 == 0xD800 and i + 1 < c.len()) {
            const lo = c.at(i + 1);
            if (lo & 0xFC00 == 0xDC00) return .{ .cp = 0x10000 + (((@as(u32, u) & 0x3FF) << 10) | (lo & 0x3FF)), .n = 2 };
        }
        return .{ .cp = u, .n = 1 };
    }
    pub fn eql(x: Chars, y: Chars) bool {
        if (x.len() != y.len()) return false;
        if (x == .a and y == .a) return std.mem.eql(u8, x.a, y.a);
        if (x == .w and y == .w) return std.mem.eql(u16, x.w, y.w);
        for (0..x.len()) |i| if (x.at(i) != y.at(i)) return false;
        return true;
    }
    pub fn is(x: Chars, s: []const u8) bool {
        return x.eql(.{ .a = s });
    }
    pub fn order(x: Chars, y: Chars) std.math.Order {
        const n = @min(x.len(), y.len());
        for (0..n) |i| {
            const p = x.at(i);
            const q = y.at(i);
            if (p != q) return if (p < q) .lt else .gt;
        }
        return std.math.order(x.len(), y.len());
    }
    pub fn indexOf(x: Chars, y: Chars, from: usize) ?usize {
        const n = y.len();
        if (n > x.len()) return null;
        if (n == 0) return if (from <= x.len()) from else null;
        if (x == .a and y == .a) {
            if (from > x.a.len) return null;
            return std.mem.indexOfPos(u8, x.a, from, y.a);
        }
        var i = from;
        const first = y.at(0);
        while (i + n <= x.len()) : (i += 1) {
            if (x.at(i) == first and x.sub(i, i + n).eql(y)) return i;
        }
        return null;
    }
    pub fn hash(c: Chars) u32 {
        var h: u32 = 2166136261;
        switch (c) {
            inline else => |s| for (s) |u| {
                h = (h ^ u) *% 16777619;
            },
        }
        return h ^ (h >> 15);
    }
};

/// A string. Joining makes a rope, which becomes flat when it is read.
pub const String = extern struct {
    kind: heap.Kind,
    mark: u8,
    flags: String.Flags,
    b: u8,
    len: u32,
    hash: u32,
    _: u32,
    /// Flat: the units follow. Rope: two strings; once flattened the first
    /// is the flat one and the second is null.
    left: ?*String,
    right: ?*String,

    pub const Flags = packed struct(u8) { wide: bool = false, rope: bool = false, atom: bool = false, _: u5 = 0 };
    pub const head = 16;

    pub fn data(s: *String) [*]u8 {
        return @as([*]u8, @ptrCast(s)) + head;
    }
    /// Of a flat string.
    pub inline fn chars(s0: *String) Chars {
        const s = if (s0.flags.rope) s0.left.? else s0;
        if (s.flags.wide) return .{ .w = @as([*]const u16, @ptrCast(@alignCast(s.data())))[0..s.len] };
        return .{ .a = s.data()[0..s.len] };
    }
    pub fn isFlat(s: *const String) bool {
        return !s.flags.rope or s.right == null;
    }
};

pub const Symbol = extern struct {
    kind: heap.Kind,
    mark: u8,
    /// 1: a private name, 2: from Symbol.for.
    how: u8,
    b: u8,
    hash: u32,
    name: Value,
};

/// Sign in b, 32-bit digits from the lowest behind the head.
pub const BigInt = extern struct {
    kind: heap.Kind,
    mark: u8,
    a: u8,
    neg: u8,
    len: u32,
    pub fn digits(x: *BigInt) []u32 {
        return @as([*]u32, @ptrCast(@alignCast(@as([*]u8, @ptrCast(x)) + 8)))[0..x.len];
    }
};

/// A variable that a closure shares.
/// Whether this build looks for faults of its own.
pub const safe = switch (@import("builtin").mode) {
    .Debug, .ReleaseSafe => true,
    else => false,
};
pub const Box = extern struct { cell: Cell, v: Value };

pub const Prop = extern struct {
    key: Value,
    v: Value,
    flags: PropFlags,
    _: u32 = 0,
};
pub const PropFlags = packed struct(u32) {
    writable: bool = true,
    enumerable: bool = true,
    configurable: bool = true,
    /// The value is a `Pair` cell.
    accessor: bool = false,
    _: u28 = 0,
    pub const all = PropFlags{};
    pub fn plain(f: PropFlags) bool {
        return f.writable and f.enumerable and f.configurable and !f.accessor;
    }
    /// Methods of built-in objects.
    pub const hidden = PropFlags{ .enumerable = false };
    pub const frozen = PropFlags{ .writable = false, .enumerable = false, .configurable = false };
};
pub const Pair = extern struct { cell: Cell, get: Value, set: Value };

pub const Class = enum(u8) {
    object,
    array,
    function,
    native,
    bound,
    @"error",
    arguments,
    boolean,
    number,
    string,
    symbol,
    bigint,
    date,
    regexp,
    map,
    set,
    weak,
    iterator,
    generator,
    promise,
    proxy,
    buffer,
    typed,
    view,
    /// Of the user of the engine: a DOM node and the like.
    host,
    _,
};

pub const Flags = packed struct(u8) {
    callable: bool = false,
    constructor: bool = false,
    fixed: bool = false, // not extensible
    /// A function whose name, length and prototype are not made yet.
    lazy: bool = false,
    /// Lookups must ask the class: strings, typed arrays, proxies, hosts.
    exotic: bool = false,
    /// Array: length may not change.
    length_fixed: bool = false,
    /// Elements may not be changed one by one without a look (frozen arrays).
    frozen: bool = false,
    /// Free for the host.
    host: bool = false,
};

pub const Array = extern struct { items: ?[*]Value, len: u32, used: u32, cap: u32 };
pub const Function = extern struct {
    code: *Code,
    ups: ?[*]*Box,
    home: ?*Object,
    /// Class constructor: the function that makes its fields.
    fields: ?*Object,
};
pub const Native = extern struct { f: *const anyopaque, data: Value, data2: Value, magic: u32, len: u16, _: u16 };
pub const Bound = extern struct { target: Value, this: Value, args: ?[*]Value, n: u32 };
pub const Boxed = extern struct { v: Value };
pub const Table = extern struct {
    /// Entries in the order of their making, behind them the index.
    store: ?*TableStore,
    n: u32,
};
pub const TableStore = extern struct {
    cell: Cell, // n: the capacity in entries
    used: u32,
    dead: u32,
    pub const Entry = extern struct { key: Value, v: Value };
    pub fn entries(s: *TableStore) [*]Entry {
        return @ptrCast(@alignCast(@as([*]u8, @ptrCast(s)) + 16));
    }
    pub fn index(s: *TableStore) []u32 {
        const p: [*]u32 = @ptrCast(@alignCast(s.entries() + s.cell.n));
        return p[0 .. s.cell.n * 2];
    }
};
pub const Iterator = extern struct { of: Value, at: u32, kind: u32, extra: Value };
pub const Generator = extern struct { frame: ?*Frame, state: u32, running: u32, link: Value };
pub const Promise = extern struct { result: Value, waiting: Value, state: u32, handled: u32 };
pub const Proxy = extern struct { target: Value, handler: Value };
/// No data: its bytes were given away. room: most bytes it may have, and one;
/// 0: its length is fixed.
pub const Buffer = extern struct { data: ?[*]u8, len: u32, room: u32 };
/// follows (1): it is as long as the buffer lets it be.
pub const Typed = extern struct { buffer: *Object, off: u32, len: u32, type: u32, follows: u32 = 0 };
pub const Regexp = extern struct { source: *String, program: ?*Cell, flags: u32, _: u32 };

pub const Object = extern struct {
    kind: heap.Kind,
    mark: u8,
    class: Class,
    flags: Flags,
    /// Places used in `props`, deleted ones too.
    n: u32,
    proto: ?*Object,
    props: ?[*]Prop,
    cap: u32,
    dead: u32,
    d: extern union {
        array: Array,
        function: Function,
        native: Native,
        bound: Bound,
        boxed: Boxed,
        table: Table,
        iterator: Iterator,
        generator: Generator,
        promise: Promise,
        proxy: Proxy,
        buffer: Buffer,
        typed: Typed,
        regexp: Regexp,
        raw: [4]u64,
    },
};

/// A function before it is a closure.
pub const Code = extern struct {
    cell: Cell,
    bytes: [*]u8, // raw cell
    len: u32,
    n_consts: u32,
    consts: ?[*]Value,
    /// For every variable shared from outside: its place in the parent, with
    /// the top bit when it is the parent's own.
    ups: ?[*]u32,
    n_ups: u32,
    n_params: u16,
    /// Parameters before the first with a default.
    length: u16,
    n_locals: u32,
    max_stack: u32,
    flags: CodeFlags,
    name: Value,
    source: ?*Source,
    from: u32,
    to: u32,
    /// Pairs of code address and source position, going up.
    lines: ?[*]u32,
    n_lines: u32,
};
pub const CodeFlags = packed struct(u32) {
    strict: bool = false,
    arrow: bool = false,
    generator: bool = false,
    async: bool = false,
    method: bool = false,
    class: bool = false,
    derived: bool = false,
    simple_params: bool = true,
    /// Gives a field its value, or is a static block: has no `arguments`.
    field: bool = false,
    _: u23 = 0,
};
/// Program text, for error messages and Function.prototype.toString.
pub const Source = extern struct {
    cell: Cell, // values: kept alive by its codes
    text: *String,
    name: *String,
    utf8: [*]const u8,
    len: u32,
    line: u32,
};

/// The saved state of a function that waits.
pub const Frame = extern struct {
    cell: Cell, // n: values that follow
    func: *Object,
    this: Value,
    pc: u32,
    /// 1: it has not begun.
    starts: u32,
    new_target: Value,
    pub fn values(f: *Frame) [*]Value {
        return @ptrCast(@alignCast(@as([*]u8, @ptrCast(f)) + @sizeOf(Frame)));
    }
};
