//! In-place default initialisation (src/core/mem_init.sig, B12 wave 7).
//!
//! initInPlace(T, ptr) must give the value `.{}` gives without embedding
//! T's default image. Each target is initialised in place over garbage
//! bytes and compared, field by field, with a `.{}` copy the compiler built
//! itself: every scalar, pointer, slice, optional and union tag must match;
//! only `undefined` defaults are free. The classification helpers are
//! checked on known values, and a database initialised in place runs SQL.
const std = @import("std");
const sql = @import("sql");
const db_store = @import("db_store");
const postgres = @import("postgres");
const mysql = @import("mysql");
const tds = @import("tds");
const mem_init = sql.mem_init;

var assertions: usize = 0;
var compared: usize = 0;
/// Print where a comparison differs (off where a difference is expected).
var report = true;

fn check(ok: bool, what: []const u8) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("init-in-place assertion {d} failed: {s}\n", .{ assertions, what });
        return error.InitInPlaceContractFailed;
    }
}

// ---- every kind of default ---------------------------------------------

const Small = struct { a: u8 = 0, b: u16 = 7 };
const Zeroes = struct { a: u32 = 0, b: bool = false, c: ?u8 = null };
const Tag = enum(u8) { first, second, third };
const Late = enum(u8) { one = 1, two = 2 };
const Choice = union(enum) { none, number: u32, text: [4]u8 };
const Count = union(enum) { count: u32, other: u8 };
const Bits = packed struct(u16) { low: u8 = 0, high: u8 = 0 };
const Flags = packed struct(u16) { low: u8 = 3, high: u8 = 0 };
const Wire = extern struct { a: u32 = 9, b: u16 = 0, c: u16 = 0xffff };
const Hooks = struct { call: *const fn (u32) u32 = twice, maybe: ?*const fn (u32) u32 = null };
const Failure = error{ Broken, Worse };

fn twice(value: u32) u32 {
    return value * 2;
}

const Kinds = struct {
    zero_int: u64 = 0,
    one_int: u64 = 1,
    negative: i32 = -1,
    wide: u128 = 1 << 100,
    plus_zero: f64 = 0.0,
    minus_zero: f64 = -0.0,
    real: f32 = 1.5,
    yes: bool = true,
    no: bool = false,
    tag_zero: Tag = .first,
    tag_two: Tag = .third,
    late: Late = .one,
    none: ?u32 = null,
    some: ?u32 = 0,
    some_struct: ?Small = .{},
    empty: []const u8 = &.{},
    text: []const u8 = "abc",
    empty_mutable: []u8 = &.{},
    hooks: Hooks = .{},
    small: Small = .{},
    zeroes: Zeroes = .{},
    nested: struct { inner: Small = .{ .a = 4 }, more: [3]Small = @splat(.{}) } = .{},
    splat_ones: [64]u16 = @splat(0xffff),
    splat_zero: [64]u16 = @splat(0),
    splat_negative: [32]i32 = @splat(-1),
    splat_structs: [16]Small = @splat(.{}),
    splat_zero_structs: [16]Zeroes = @splat(.{}),
    splat_rows: [4][8]u8 = @splat(@splat(5)),
    splat_slices: [8][]const u8 = @splat(&.{}),
    splat_tags: [8]Tag = @splat(.second),
    splat_optional: [8]?u16 = @splat(3),
    listed: [4]u8 = .{ 1, 2, 3, 4 },
    listed_equal: [4]u8 = .{ 6, 6, 6, 6 },
    listed_structs: [2]Small = .{ .{}, .{ .a = 1 } },
    sentinel: [3:0]u8 = .{ 1, 2, 3 },
    no_bytes: [0]u32 = .{},
    undefined_int: u32 = undefined,
    undefined_bytes: [256]u8 = undefined,
    undefined_struct: Small = undefined,
    undefined_tag: Tag = undefined,
    choice_none: Choice = .none,
    choice_zero: Choice = .{ .number = 0 },
    count_zero: Count = .{ .count = 0 },
    count_one: Count = .{ .count = 1 },
    choice_number: Choice = .{ .number = 42 },
    choice_text: Choice = .{ .text = .{ 0, 0, 0, 1 } },
    bits_zero: Bits = .{},
    bits_set: Flags = .{},
    wire: Wire = .{},
    failure: Failure = error.Worse,
    result: Failure!u32 = 5,
    vector: @Vector(4, u32) = .{ 0, 1, 0, 1 },
    void_field: void = {},
    comptime fixed: u32 = 77,
    bitset: std.StaticBitSet(100) = .empty,
    bitset_full: std.StaticBitSet(100) = .full,
    optional_slice: ?[]const u8 = &.{},
};

fn kindsClassified() !void {
    try check(comptime mem_init.isUndefined(u32, undefined), "undefined u32 is undefined");
    try check(comptime !mem_init.isUndefined(u32, 0), "zero u32 is defined");
    try check(comptime mem_init.isUndefined([256]u8, undefined), "undefined bytes are undefined");
    try check(comptime !mem_init.isUndefined([4]u8, @splat(0)), "zero bytes are defined");
    try check(comptime mem_init.isUndefined(Small, undefined), "undefined struct is undefined");
    try check(comptime !mem_init.isUndefined(Small, .{}), "default struct is defined");
    try check(comptime (mem_init.isZero(u64, 0) and !mem_init.isZero(u64, 1)), "integers");
    try check(comptime (mem_init.isZero(f64, 0.0) and !mem_init.isZero(f64, -0.0)), "floats compare bits");
    try check(comptime (mem_init.isZero(Tag, .first) and !mem_init.isZero(Tag, .third)), "enum tags");
    try check(comptime !mem_init.isZero(Late, .one), "an enum without a zero value");
    try check(comptime (mem_init.isZero(?u32, null) and !mem_init.isZero(?u32, 0)), "optionals");
    try check(comptime !mem_init.isZero([]const u8, &.{}), "an empty slice is not null");
    try check(comptime mem_init.isZero(?[]const u8, null), "a null slice is zero");
    try check(comptime (mem_init.isZero(Zeroes, .{}) and !mem_init.isZero(Small, .{})), "structs");
    try check(comptime (mem_init.isZero([64]u16, @splat(0)) and !mem_init.isZero([64]u16, @splat(1))), "splat arrays");
    try check(comptime mem_init.isSplat([4]u8, .{ 6, 6, 6, 6 }), "a listed array of equal elements is a splat");
    try check(comptime !mem_init.isSplat([4]u8, .{ 1, 2, 3, 4 }), "a listed array of differing elements is not");
    try check(comptime mem_init.isSplat([16]Small, @splat(.{})), "a splat of structs");
    try check(comptime (mem_init.isZero(Choice, .none) and mem_init.isZero(Count, .{ .count = 0 })), "tag-0 unions");
    try check(comptime (!mem_init.isZero(Choice, .{ .number = 0 }) and !mem_init.isZero(Count, .{ .count = 1 }) and !mem_init.isZero(Choice, .{ .text = @splat(0) })), "other unions");
    try check(comptime (mem_init.isZero(Bits, .{}) and !mem_init.isZero(Flags, .{})), "packed structs");
    try check(comptime (mem_init.isZero(u32, undefined) and mem_init.isZero([256]u8, undefined)), "undefined is left zero");
}

// ---- comparison with `.{}` ----------------------------------------------

/// Whether `actual` (initialised in place) holds the value `reference`
/// (assigned `.{}`) holds, for every part `expected` (T's default) defines.
fn same(comptime F: type, comptime expected: F, actual: *const F, reference: *const F) bool {
    if (@sizeOf(F) == 0) return true;
    if (comptime mem_init.isUndefined(F, expected)) return true;
    compared += 1;
    switch (@typeInfo(F)) {
        .@"struct" => |info| if (comptime (info.layout == .auto or info.layout == .@"extern")) {
            inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
                if (attrs.@"comptime") continue;
                if (!same(Field, @field(expected, name), &@field(actual.*, name), &@field(reference.*, name))) {
                    if (report) std.debug.print("  differs in field {s} of {s}\n", .{ name, @typeName(F) });
                    return false;
                }
            }
            return true;
        },
        .array => |info| {
            if (comptime mem_init.isSplat(F, expected)) {
                for (actual, reference, 0..) |*left, *right, index| if (!same(info.child, expected[0], left, right)) {
                    if (report) std.debug.print("  differs at element {d} of {s}\n", .{ index, @typeName(F) });
                    return false;
                };
                return true;
            }
            inline for (0..info.len) |index| if (!same(info.child, expected[index], &actual[index], &reference[index])) return false;
            if (info.sentinel_ptr != null) return actual[info.len] == reference[info.len];
            return true;
        },
        .@"union" => |info| if (info.tag_type) |Tag_| {
            const want: Tag_ = expected;
            const left: Tag_ = actual.*;
            const right: Tag_ = reference.*;
            if (left != want or right != want) return false;
            inline for (info.field_names, info.field_types) |name, Field| {
                if (want == @field(Tag_, name)) return same(Field, @field(expected, name), &@field(actual.*, name), &@field(reference.*, name));
            }
            return false;
        },
        .optional => |info| {
            if (comptime expected == null) return actual.* == null and reference.* == null;
            if (actual.* == null or reference.* == null) return false;
            return same(info.child, expected.?, &actual.*.?, &reference.*.?);
        },
        .pointer => |info| if (info.size == .slice) {
            return actual.len == reference.len and @intFromPtr(actual.ptr) == @intFromPtr(reference.ptr);
        } else return actual.* == reference.*,
        .float => |info| {
            const Bits_ = @Int(.unsigned, info.bits);
            return @as(Bits_, @bitCast(actual.*)) == @as(Bits_, @bitCast(reference.*));
        },
        .vector => return @reduce(.And, actual.* == reference.*),
        .error_union => {
            const left = actual.* catch |err| return if (reference.*) |_| false else |other| err == other;
            const right = reference.* catch return false;
            return left == right;
        },
        else => {},
    }
    return actual.* == reference.*;
}

/// Initialises `actual` in place over garbage with `init` and compares it
/// with `reference`, which the compiler sets to `.{}`.
fn equalsDefault(comptime T: type, comptime init: fn (*T) void, actual: *T, reference: *T, what: []const u8) !void {
    const bytes: [*]u8 = @ptrCast(actual);
    @memset(bytes[0..@sizeOf(T)], 0xa5);
    init(actual);
    reference.* = .{};
    const before = compared;
    const ok = same(T, comptime mem_init.defaultOf(T), actual, reference);
    try check(ok and compared > before, what);
}

/// Zero bytes alone are not `.{}`: the comparator sees the difference
/// (every target has defaults that are not zero bytes).
fn zeroesDiffer(comptime T: type, actual: *T, reference: *T, what: []const u8) !void {
    const bytes: [*]u8 = @ptrCast(actual);
    @memset(bytes[0..@sizeOf(T)], 0);
    reference.* = .{};
    report = false;
    defer report = true;
    try check(!same(T, comptime mem_init.defaultOf(T), actual, reference), what);
}

fn generic(comptime T: type) fn (*T) void {
    return struct {
        fn init(ptr: *T) void {
            mem_init.initInPlace(T, ptr);
        }
    }.init;
}

var kinds_actual: Kinds = undefined;
var kinds_reference: Kinds = undefined;

fn kindsEqual() !void {
    try equalsDefault(Kinds, generic(Kinds), &kinds_actual, &kinds_reference, "every kind of default");
    // Spot checks against literal values, independent of the comparator.
    const k = &kinds_actual;
    try check(k.zero_int == 0 and k.one_int == 1 and k.negative == -1 and k.wide == 1 << 100, "integers in place");
    try check(@as(u64, @bitCast(k.minus_zero)) == 0x8000000000000000 and k.real == 1.5, "floats in place");
    try check(k.yes and !k.no and k.tag_two == .third and k.late == .one, "bools and enums in place");
    try check(k.none == null and k.some.? == 0 and k.some_struct.?.b == 7, "optionals in place");
    try check(k.empty.len == 0 and @intFromPtr(k.empty.ptr) != 0 and std.mem.eql(u8, k.text, "abc"), "slices in place");
    try check(k.empty_mutable.len == 0 and @intFromPtr(k.empty_mutable.ptr) != 0, "mutable empty slice in place");
    try check(k.optional_slice != null and k.optional_slice.?.len == 0, "an empty optional slice stays non-null");
    try check(k.hooks.call(21) == 42 and k.hooks.maybe == null, "function pointers in place");
    try check(k.nested.inner.a == 4 and k.nested.more[2].b == 7, "nested structs in place");
    for (k.splat_ones) |value| try check(value == 0xffff, "scalar splat in place");
    for (k.splat_negative) |value| try check(value == -1, "negative splat in place");
    for (k.splat_structs) |value| try check(value.a == 0 and value.b == 7, "struct splat in place");
    for (k.splat_rows) |row| for (row) |value| try check(value == 5, "2-D splat in place");
    for (k.splat_slices) |value| try check(value.len == 0 and @intFromPtr(value.ptr) != 0, "slice splat in place");
    for (k.splat_optional) |value| try check(value.? == 3, "optional splat in place");
    try check(std.mem.eql(u8, &k.listed, &.{ 1, 2, 3, 4 }) and k.listed_structs[1].a == 1, "listed arrays in place");
    try check(k.sentinel[3] == 0 and k.sentinel[2] == 3, "sentinel array in place");
    try check(k.choice_none == .none and k.choice_zero.number == 0 and k.choice_number.number == 42 and k.choice_text.text[3] == 1, "unions in place");
    try check(k.count_zero.count == 0 and k.count_one.count == 1, "tag-0 unions in place");
    try check(k.bits_set.low == 3 and k.wire.c == 0xffff and k.failure == error.Worse, "packed, extern and error values in place");
    try check((k.result catch 0) == 5 and k.vector[3] == 1, "error unions and vectors in place");
    try check(k.bitset.count() == 0 and k.bitset_full.count() == 100, "bit sets in place");
    // The image is exactly what `.{}` gives in every defined byte of an
    // extern struct (no padding, nothing undefined).
    try check(std.mem.eql(u8, std.mem.asBytes(&k.wire), std.mem.asBytes(&kinds_reference.wire)), "extern struct bytes");
}

// ---- the ZPM types --------------------------------------------------------

const Plain = sql.Database(.{ .tables = 2, .columns = 4, .rows_per_table = 4, .name_bytes = 32, .text_bytes = 64, .predicates = 8 });
const External = sql.Database(.{
    .external_storage = true,
    .external_workspace = true,
    .external_results = true,
    .tables = 4,
    .columns = 8,
    .rows_per_table = 64,
    .name_bytes = 63,
    .text_bytes = 128,
    .integer_bits = 32,
    .cursors = 8,
    .catalog_objects = 64,
});
const PlainStore = db_store.Store(Plain);
const ExternalStore = db_store.Store(External);
const Connection = PlainStore.Connection;
const PgSession = postgres.Session(Connection);
const PgAdmission = postgres.SessionWithAdmission(Connection, true);
const MySqlSession = mysql.Session(Connection);
const TdsSession = tds.Session(Connection);

fn Pair(comptime T: type) type {
    return struct {
        var actual: T = undefined;
        var reference: T = undefined;
    };
}

/// The type's own initInPlace equals `.{}`, so does the generic helper,
/// and zero bytes alone do not.
fn typeEquals(comptime T: type, what: []const u8) !void {
    const pair = Pair(T);
    try equalsDefault(T, T.initInPlace, &pair.actual, &pair.reference, what);
    try equalsDefault(T, generic(T), &pair.actual, &pair.reference, what);
    try zeroesDiffer(T, &pair.actual, &pair.reference, what);
}

var plain_store: PlainStore = undefined;
var connection_actual: Connection = undefined;
var connection_reference: Connection = undefined;

/// Connection.initInPlace(store, id) equals `.{ .store = store, .id = id }`.
fn connectionEquals() !void {
    const bytes: [*]u8 = @ptrCast(&connection_actual);
    @memset(bytes[0..@sizeOf(Connection)], 0xa5);
    connection_actual.initInPlace(&plain_store, 7);
    connection_reference = .{ .store = &plain_store, .id = 7 };
    // The two named fields have no default: compare them directly.
    const expected = comptime Connection{ .store = undefined, .id = undefined };
    try check(connection_actual.store == &plain_store and connection_actual.id == 7, "connection named fields");
    try check(same(Connection, expected, &connection_actual, &connection_reference), "connection defaults");
    @memset(bytes[0..@sizeOf(Connection)], 0);
    report = false;
    defer report = true;
    try check(!same(Connection, expected, &connection_actual, &connection_reference), "connection zero bytes differ");
}

fn zpmTypesEqual() !void {
    try typeEquals(Plain, "Database (inline storage)");
    try typeEquals(External, "Database (external storage)");
    try typeEquals(Plain.ReadContext, "ReadContext (inline)");
    try typeEquals(External.ReadContext, "ReadContext (external)");
    try typeEquals(Plain.Result, "Result (inline rows)");
    try typeEquals(External.Result, "Result (external rows)");
    try typeEquals(PlainStore, "Store (inline storage)");
    try typeEquals(ExternalStore, "Store (external storage)");
    try typeEquals(PgSession, "PostgreSQL session");
    try typeEquals(PgAdmission, "PostgreSQL session with admission");
    try typeEquals(MySqlSession, "MySQL session");
    try typeEquals(TdsSession, "TDS session");
    try connectionEquals();
}

// ---- initialised in place, they work -------------------------------------

var database: Plain = undefined;
var result: Plain.Result = undefined;
var connection: Connection = undefined;
var mysql_session: MySqlSession = undefined;
var greeting: [MySqlSession.responseCapacity()]u8 = undefined;

fn cellText(row: usize, column: usize) []const u8 {
    return switch (result.row(row)[column]) {
        .text => |*text| text.slice(),
        else => "",
    };
}

fn worksInPlace() !void {
    @memset(std.mem.asBytes(&database), 0x5a);
    database.initInPlace();
    result.initInPlace();
    try database.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, label TEXT)", &result);
    try database.execute("INSERT INTO t VALUES (1, 'one'), (2, 'two')", &result);
    try database.execute("SELECT label FROM t WHERE id = 2", &result);
    try check(result.row_count == 1 and std.mem.eql(u8, cellText(0, 0), "two"), "database initialised in place runs SQL");

    @memset(std.mem.asBytes(&plain_store), 0x5a);
    plain_store.initInPlace();
    connection.initInPlace(&plain_store, 1);
    try connection.execute("CREATE TABLE s (id INTEGER PRIMARY KEY, label TEXT)", &result);
    try connection.execute("BEGIN", &result);
    try connection.execute("INSERT INTO s VALUES (3, 'three')", &result);
    try connection.execute("COMMIT", &result);
    try connection.execute("SELECT label FROM s", &result);
    try check(result.row_count == 1 and std.mem.eql(u8, cellText(0, 0), "three"), "store and connection initialised in place run SQL");

    mysql_session.initInPlace();
    const written = try mysql_session.begin(&greeting);
    try check(written > 4 and std.mem.indexOf(u8, greeting[0..written], "RAMSQL") != null, "MySQL session initialised in place greets");
}

// ---- initFresh: zeroed memory, only the non-zero defaults written ------

/// initFresh on memory that holds only zero bytes equals `.{}`.
fn freshEquals(comptime T: type, what: []const u8) !void {
    const pair = Pair(T);
    const bytes: [*]u8 = @ptrCast(&pair.actual);
    @memset(bytes[0..@sizeOf(T)], 0);
    pair.actual.initFresh();
    pair.reference = .{};
    const before = compared;
    const ok = same(T, comptime mem_init.defaultOf(T), &pair.actual, &pair.reference);
    try check(ok and compared > before, what);
}

/// initFresh never writes a byte whose default is zero (so fresh pages stay
/// untouched): over a 0xa5 pattern, those bytes keep the pattern.
fn freshTouchesOnlyNonZero() !void {
    const bytes: [*]u8 = @ptrCast(&kinds_actual);
    @memset(bytes[0..@sizeOf(Kinds)], 0xa5);
    mem_init.initFresh(Kinds, &kinds_actual);
    for (std.mem.asBytes(&kinds_actual.zero_int)) |byte| try check(byte == 0xa5, "initFresh leaves a zero default unwritten");
    try check(kinds_actual.one_int == 1 and kinds_actual.negative == -1 and kinds_actual.nested.inner.a == 4, "initFresh writes the non-zero defaults");
    for (kinds_actual.splat_ones) |value| try check(value == 0xffff, "initFresh fills a non-zero splat");
}

fn freshTypesEqual() !void {
    try freshEquals(Plain, "Database initFresh (inline storage)");
    try freshEquals(External, "Database initFresh (external storage)");
    try freshEquals(Plain.ReadContext, "ReadContext initFresh (inline)");
    try freshEquals(External.ReadContext, "ReadContext initFresh (external)");
    try freshEquals(Plain.Result, "Result initFresh");
    try freshEquals(PlainStore, "Store initFresh (inline storage)");
    try freshEquals(ExternalStore, "Store initFresh (external storage)");
    try freshTouchesOnlyNonZero();
}

pub fn main() !void {
    try kindsClassified();
    try kindsEqual();
    try zpmTypesEqual();
    try freshTypesEqual();
    try worksInPlace();
    std.debug.print("init-in-place: {d} assertions, {d} values compared\n", .{ assertions, compared });
}
