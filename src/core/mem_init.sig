//! In-place default initialisation without the default image (Layer 0).
//!
//! `x.* = .{}` (or `var x: T = .{}`) on a large struct makes the compiler
//! build T's complete default value as one constant and copy it, so every
//! binary that does it carries the whole image in .rodata (or .data), even
//! when nearly every byte of it is zero. `initInPlace(T, ptr)` produces the
//! same value with no image: it zero-fills `ptr`, then stores only the parts
//! of T's default that are not zero bytes, walking T's fields at comptime:
//!
//! - zero defaults (0, +0.0, false, an enum or tagged-union tag whose value
//!   is 0 with a zero payload, null optionals, all-zero arrays and structs)
//!   and `undefined` defaults are left as the zero fill (any value refines
//!   `undefined`; zero is what the image held);
//! - structs (auto and extern layout) recurse into each field; comptime and
//!   zero-size fields are skipped;
//! - an array whose elements all equal one value (`@splat(x)`) is filled by
//!   a run-time loop that initialises each element from that one value
//!   (recursively for struct elements, `@memset` for the rest), so only the
//!   element's value is embedded, never the array's;
//! - everything else that is not zero (scalars, pointers and slices, which
//!   are never null, non-null optionals, non-zero unions, packed structs,
//!   vectors, error values and arrays of differing elements) is assigned
//!   from its default directly, which embeds only that small value.
//!
//! `undefined` is recognised without reading it: a type that captures the
//! value is the same type as one capturing `undefined` exactly when the
//! value is `undefined` (branching on an undefined value would not compile).
//! Splat arrays are recognised the same way, against `@splat(value[0])`.
//! `initInPlaceWith(T, ptr, .{ .a = x })` does the same for a literal that
//! names some fields with run-time values (`ptr.* = .{ .a = x }`).
//!
//! The result is the value `.{}` gives (tests/test_init_in_place.sig checks
//! it field by field against `.{}` for the database, store, connection,
//! read context, result and protocol sessions). Nothing here allocates,
//! iterates a comptime slice at run time or uses std. This file belongs to
//! the `sql` module (sql.sig imports it); callers reach it as
//! `sql.mem_init`, or as the `mem_init` declaration of a database, store or
//! connection type, never as a second module.

/// Initialises `ptr.*` to T's default value (`.{}`) in place.
pub noinline fn initInPlace(comptime T: type, ptr: *T) void {
    const bytes: [*]u8 = @ptrCast(ptr);
    @memset(bytes[0..@sizeOf(T)], 0);
    fill(T, comptime defaultOf(T), ptr);
}

/// `initInPlace` for memory the caller guarantees already holds only zero
/// bytes: a fresh .bss global, a newly mapped region. Stores only the parts
/// of T's default that are not zero bytes and never writes the rest, so
/// pages whose default is zero are never touched and stay unbacked: a
/// process does not fault in a megabyte-scale store or read context at
/// startup. On memory that may hold anything, use initInPlace.
pub noinline fn initFresh(comptime T: type, ptr: *T) void {
    fill(T, comptime defaultOf(T), ptr);
}

/// Initialises `ptr.*` in place to the value `.{ .a = x, ... }` gives with
/// `values` = `.{ .a = x, ... }` (run-time values): fields named in
/// `values` take those values, every other field its default. Fields
/// without a default must be named.
pub noinline fn initInPlaceWith(comptime T: type, ptr: *T, values: anytype) void {
    const Values = @TypeOf(values);
    inline for (@typeInfo(Values).@"struct".field_names) |name| {
        if (!@hasField(T, name)) @compileError(@typeName(T) ++ " has no field " ++ name);
    }
    const bytes: [*]u8 = @ptrCast(ptr);
    @memset(bytes[0..@sizeOf(T)], 0);
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
        if (attrs.@"comptime") continue;
        if (@hasField(Values, name)) {
            @field(ptr.*, name) = @field(values, name);
        } else {
            const default = comptime attrs.defaultValue(Field) orelse
                @compileError(@typeName(T) ++ "." ++ name ++ " has no default: name it in values");
            fill(Field, default, &@field(ptr.*, name));
        }
    }
}

/// T's default value (`.{}`), at comptime.
pub fn defaultOf(comptime T: type) T {
    const value: T = .{};
    return value;
}

/// `bitpack` (Sig 0.7) or `packed` (0.6): the layout with a backing integer.
fn bitPacked(layout: anytype) bool {
    return layout != .auto and layout != .@"extern";
}

/// Stores the parts of `value` that are not zero bytes into `ptr`, which
/// already holds zero bytes.
fn fill(comptime F: type, comptime value: F, ptr: *F) void {
    if (comptime isZero(F, value)) return;
    switch (@typeInfo(F)) {
        .@"struct" => |info| if (comptime !bitPacked(info.layout)) {
            inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
                if (attrs.@"comptime") continue;
                fill(Field, @field(value, name), &@field(ptr.*, name));
            }
            return;
        },
        .array => |info| if (comptime isSplat(F, value)) {
            if (comptime recurses(info.child)) {
                for (ptr) |*element| fill(info.child, value[0], element);
            } else {
                @memset(ptr, value[0]);
            }
            return;
        },
        else => {},
    }
    ptr.* = value;
}

/// Struct elements are filled field by field; other elements are stored whole.
fn recurses(comptime F: type) bool {
    return switch (@typeInfo(F)) {
        .@"struct" => |info| !bitPacked(info.layout),
        .array => true,
        else => false,
    };
}

/// A type whose identity is the comptime value it captures: two values give
/// the same type exactly when they are the same interned value.
fn Probe(comptime F: type, comptime value: F) type {
    return struct {
        const captured = value;
    };
}

/// Whether `value` is `undefined` as a whole, decided without reading it
/// (branching on an undefined value is a compile error).
pub fn isUndefined(comptime F: type, comptime value: F) bool {
    return Probe(F, value) == Probe(F, undefined);
}

/// Whether every element of the array `value` is the same value.
pub fn isSplat(comptime F: type, comptime value: F) bool {
    const info = @typeInfo(F).array;
    if (info.len == 0 or info.sentinel_ptr != null) return false;
    const splat: F = @splat(value[0]);
    return Probe(F, value) == Probe(F, splat);
}

/// Whether zero bytes already represent `value` (or `value` is undefined,
/// where any bytes do).
pub fn isZero(comptime F: type, comptime value: F) bool {
    @setEvalBranchQuota(1_000_000);
    if (@sizeOf(F) == 0) return true;
    if (isUndefined(F, value)) return true;
    return switch (@typeInfo(F)) {
        .bool => !value,
        .int => value == 0,
        .float => |info| @as(@Int(.unsigned, info.bits), @bitCast(value)) == 0,
        .@"enum" => @intFromEnum(value) == 0,
        .optional => value == null,
        // Slices and ordinary pointers are never null; only C pointers are.
        .pointer => |info| info.size == .c and value == null,
        .array => |info| info.len == 0 or (isSplat(F, value) and isZero(info.child, value[0])),
        .@"struct" => |info| switch (info.layout) {
            else => if (comptime bitPacked(info.layout)) @as(info.backing_integer.?, @bitCast(value)) == 0 else inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
                if (!attrs.@"comptime" and !isZero(Field, @field(value, name))) break false;
            } else true,
        },
        .@"union" => |info| if (info.tag_type) |Tag| tagged: {
            const tag: Tag = value;
            if (@intFromEnum(tag) != 0) break :tagged false;
            inline for (info.field_names, info.field_types) |name, Field| {
                if (tag == @field(Tag, name)) break :tagged isZero(Field, @field(value, name));
            }
            break :tagged false;
        } else if (comptime bitPacked(info.layout)) @as(info.backing_integer.?, @bitCast(value)) == 0 else false,
        // Untagged auto unions carry a hidden safety tag in safe builds;
        // vectors, error sets and error unions are small: store them.
        else => false,
    };
}
