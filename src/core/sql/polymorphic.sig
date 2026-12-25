//! Polymorphic routine signatures (Layer 0, regression round 2, routines
//! lane): PostgreSQL's polymorphic pseudo-types in user function and
//! procedure signatures, after parse_coerce.c.
//!
//! Family 1 (anyelement, anyarray, anynonarray, anyenum, anyrange,
//! anymultirange) names one element type that every family-1 argument
//! must agree on exactly (check_generic_type_consistency); family 2
//! (anycompatible, anycompatiblearray, anycompatiblenonarray,
//! anycompatiblerange, anycompatiblemultirange) takes the common type of
//! its arguments (select_common_type), or the subtype of its range
//! argument. A call whose arguments disagree is no candidate (the call is
//! 42883); the chosen routine's unknown arguments and polymorphic results
//! are resolved by enforce_generic_type_consistency, whose 42804 errors
//! (an input of type unknown only) are returned as `Failure`. CREATE checks
//! that every polymorphic result has an input to deduce it from
//! (check_valid_polymorphic_signature, 42P13).
//!
//! A polymorphic routine's body is bound per call with the resolved types
//! (the Database copies the routine with concrete OIDs), as PostgreSQL
//! plans a polymorphic function per call signature. Nothing allocates.
const types = @import("types.sig");
const value_module = @import("value.sig");
const multirange = @import("multirange.sig");
const routine_types = @import("routine_types.sig");

const Type = types.Type;

pub const anyelement: u32 = 2283;
pub const anyarray: u32 = 2277;
pub const anynonarray: u32 = 2776;
pub const anyenum: u32 = 3500;
pub const anyrange: u32 = 3831;
pub const anymultirange: u32 = 4537;
pub const anycompatible: u32 = 5077;
pub const anycompatiblearray: u32 = 5078;
pub const anycompatiblenonarray: u32 = 5079;
pub const anycompatiblerange: u32 = 5080;
pub const anycompatiblemultirange: u32 = 4538;

const Entry = struct { name: []const u8, oid: u32 };
const names = [_]Entry{
    .{ .name = "anyelement", .oid = anyelement },
    .{ .name = "anyarray", .oid = anyarray },
    .{ .name = "anynonarray", .oid = anynonarray },
    .{ .name = "anyenum", .oid = anyenum },
    .{ .name = "anyrange", .oid = anyrange },
    .{ .name = "anymultirange", .oid = anymultirange },
    .{ .name = "anycompatible", .oid = anycompatible },
    .{ .name = "anycompatiblearray", .oid = anycompatiblearray },
    .{ .name = "anycompatiblenonarray", .oid = anycompatiblenonarray },
    .{ .name = "anycompatiblerange", .oid = anycompatiblerange },
    .{ .name = "anycompatiblemultirange", .oid = anycompatiblemultirange },
};

/// The OID of a polymorphic pseudo-type name (case-insensitive).
pub fn oidOfName(name: []const u8) ?u32 {
    for (names) |entry| if (types.same(entry.name, name)) return entry.oid;
    return null;
}

/// The pseudo-type an unquoted word names (`ANYARRAY`: case folded).
pub fn oidOfWord(word: []const u8) ?u32 {
    for (names) |entry| if (types.keyword(word, entry.name)) return entry.oid;
    return null;
}

pub fn nameOf(oid: u32) []const u8 {
    for (names) |entry| if (entry.oid == oid) return entry.name;
    return "";
}

pub fn family1(oid: u32) bool {
    return oid == anyelement or oid == anyarray or oid == anynonarray or oid == anyenum or oid == anyrange or oid == anymultirange;
}

pub fn family2(oid: u32) bool {
    return oid == anycompatible or oid == anycompatiblearray or oid == anycompatiblenonarray or oid == anycompatiblerange or oid == anycompatiblemultirange;
}

pub fn isPolymorphic(oid: u32) bool {
    return family1(oid) or family2(oid);
}

/// Whether any of `oids` is polymorphic.
pub fn anyPolymorphic(oids: []const u32) bool {
    for (oids) |oid| if (isPolymorphic(oid)) return true;
    return false;
}

/// A call argument: its type (with the identity typmod of enums, records
/// and user ranges) or an untyped literal / NULL.
pub const Arg = struct { ty: Type = .unknown, typmod: i32 = -1, unknown: bool = true };

pub fn known(ty: Type, typmod: i32) Arg {
    return .{ .ty = ty, .typmod = typmod, .unknown = ty == .unknown };
}

/// Types whose typmod names the type (enum, composite, user range).
fn identity(ty: Type) bool {
    return types.enumType(ty) or ty == .record or types.recordArray(ty) or types.userRangeType(ty);
}

fn sameType(a: Arg, b: Arg) bool {
    if (a.ty != b.ty) return false;
    return !identity(a.ty) or a.typmod == b.typmod;
}

fn rangeOf(ty: Type) ?Type {
    if (types.elementType(ty) != null) return null;
    if (multirange.isMultirange(ty)) return null;
    return if (types.rangeSubtype(ty) != null) ty else null;
}

fn multirangeRange(ty: Type) ?Type {
    if (types.elementType(ty) != null) return null;
    const range = multirange.rangeOf(types.dataTypeOf(ty)) orelse return null;
    return types.typeOfData(range);
}

fn multirangeOfRange(ty: Type) ?Type {
    const multi = multirange.ofRange(types.dataTypeOf(ty)) orelse return null;
    return types.typeOfData(multi);
}

/// The built-in range type over `element` (null: none).
fn rangeOfElement(element: Type) ?Type {
    const range = types.rangeOfData(types.dataTypeOf(element)) orelse return null;
    return types.typeOfData(range);
}

pub const Failure = enum {
    none,
    /// could not determine polymorphic type because input has type unknown
    unknown_family1,
    /// could not determine polymorphic type anycompatiblerange because ...
    unknown_compatible_range,
    /// ... anycompatiblemultirange because input has type unknown
    unknown_compatible_multirange,
    /// could not find array type for data type %s
    no_array,
    /// could not find range type for data type %s
    no_range,
    /// could not find multirange type for data type %s
    no_multirange,
    /// cannot determine element type of "anyarray" argument (an actual
    /// anyarray, from pg_statistic, with other family-1 inputs or a
    /// result needing its element type)
    anyarray_element,
};

/// The message of a resolution failure (`type_name`: the element type's
/// name for no_array / no_range).
pub fn failureMessage(failure: Failure) []const u8 {
    return switch (failure) {
        .none => "",
        .unknown_family1 => "could not determine polymorphic type because input has type unknown",
        .unknown_compatible_range => "could not determine polymorphic type anycompatiblerange because input has type unknown",
        .unknown_compatible_multirange => "could not determine polymorphic type anycompatiblemultirange because input has type unknown",
        .no_array => "could not find array type for data type",
        .no_range => "could not find range type for data type",
        .no_multirange => "could not find multirange type for data type",
        .anyarray_element => "cannot determine element type of \"anyarray\" argument",
    };
}

const compatible_slots = 32;

/// Collects declared/actual pairs (check_generic_type_consistency) and
/// resolves every polymorphic type of the signature.
pub const Resolver = struct {
    elem: ?Arg = null,
    array: ?Arg = null,
    range: ?Arg = null,
    multi: ?Arg = null,
    have_family1: bool = false,
    have_nonarray: bool = false,
    have_enum: bool = false,
    compatible: [compatible_slots]Arg = undefined,
    compatible_count: usize = 0,
    have_family2: bool = false,
    have_compatible_nonarray: bool = false,
    compatible_range: ?Arg = null,
    compatible_multi: ?Arg = null,
    need_compatible_range: bool = false,
    need_compatible_multi: bool = false,
    /// After finish: the family-2 common type.
    common: ?Arg = null,
    /// An actual anyarray (a pg_statistic column) for an anyarray input
    /// (check_generic_type_consistency allows it), the family-1 inputs
    /// counted, and a family-1 result other than anyarray noted.
    pseudo_array: bool = false,
    family1_count: usize = 0,
    result_needs_element: bool = false,

    /// Adds one argument for declared type `oid`; false when it
    /// contradicts an earlier one (the routine is no candidate).
    pub fn add(self: *Resolver, oid: u32, actual: Arg) bool {
        if (family1(oid)) self.family1_count += 1;
        switch (oid) {
            anyelement, anynonarray, anyenum => {
                self.have_family1 = true;
                if (oid == anynonarray) self.have_nonarray = true;
                if (oid == anyenum) self.have_enum = true;
                if (actual.unknown) return true;
                if (self.elem) |elem| if (!sameType(elem, actual)) return false;
                self.elem = actual;
            },
            anyarray => {
                self.have_family1 = true;
                if (actual.unknown) return true;
                if (actual.ty == types.catalog_anyarray) {
                    if (self.array) |array| if (!sameType(array, actual)) return false;
                    self.pseudo_array = true;
                    self.array = actual;
                    return true;
                }
                if (types.elementType(actual.ty) == null) return false;
                if (self.array) |array| if (!sameType(array, actual)) return false;
                self.array = actual;
            },
            anyrange => {
                self.have_family1 = true;
                if (actual.unknown) return true;
                if (rangeOf(actual.ty) == null) return false;
                if (self.range) |range| if (!sameType(range, actual)) return false;
                self.range = actual;
            },
            anymultirange => {
                self.have_family1 = true;
                if (actual.unknown) return true;
                if (multirangeRange(actual.ty) == null) return false;
                if (self.multi) |multi| if (!sameType(multi, actual)) return false;
                self.multi = actual;
            },
            anycompatible, anycompatiblenonarray => {
                self.have_family2 = true;
                if (oid == anycompatiblenonarray) self.have_compatible_nonarray = true;
                if (actual.unknown) return true;
                return self.addCompatible(actual);
            },
            anycompatiblearray => {
                self.have_family2 = true;
                if (actual.unknown) return true;
                const element = types.elementType(actual.ty) orelse return false;
                return self.addCompatible(.{ .ty = element, .typmod = actual.typmod, .unknown = false });
            },
            anycompatiblerange => {
                self.have_family2 = true;
                self.need_compatible_range = true;
                if (actual.unknown) return true;
                if (rangeOf(actual.ty) == null) return false;
                if (self.compatible_range) |range| if (!sameType(range, actual)) return false;
                self.compatible_range = actual;
            },
            anycompatiblemultirange => {
                self.have_family2 = true;
                self.need_compatible_multi = true;
                if (actual.unknown) return true;
                const range_ty = multirangeRange(actual.ty) orelse return false;
                if (self.compatible_multi) |multi| if (!sameType(multi, actual)) return false;
                self.compatible_multi = actual;
                const range: Arg = .{ .ty = range_ty, .typmod = actual.typmod, .unknown = false };
                if (self.compatible_range) |earlier| if (!sameType(earlier, range)) return false;
                self.compatible_range = range;
            },
            else => {},
        }
        return true;
    }

    fn addCompatible(self: *Resolver, actual: Arg) bool {
        if (self.compatible_count == compatible_slots) return false;
        self.compatible[self.compatible_count] = actual;
        self.compatible_count += 1;
        return true;
    }

    /// Notes a polymorphic result type (OUT parameter or RETURNS).
    pub fn noteResult(self: *Resolver, oid: u32) void {
        if (family1(oid) and oid != anyarray) self.result_needs_element = true;
        if (oid == anycompatiblerange) self.need_compatible_range = true;
        if (oid == anycompatiblemultirange) self.need_compatible_multi = true;
    }

    /// Cross-checks the families (false: no candidate).
    pub fn consistent(self: *Resolver) bool {
        if (self.array) |array| {
            if (!self.pseudo_array) {
                const element: Arg = .{ .ty = types.elementType(array.ty) orelse return false, .typmod = array.typmod, .unknown = false };
                if (self.elem) |elem| {
                    if (!sameType(elem, element)) return false;
                } else self.elem = element;
            }
        }
        if (self.multi) |multi| {
            const range: Arg = .{ .ty = multirangeRange(multi.ty) orelse return false, .typmod = multi.typmod, .unknown = false };
            if (self.range) |earlier| {
                if (!sameType(earlier, range)) return false;
            } else self.range = range;
        }
        if (self.range) |range| {
            const element: Arg = .{ .ty = types.rangeSubtype(range.ty) orelse return false, .typmod = -1, .unknown = false };
            if (self.elem) |elem| {
                if (!sameType(elem, element)) return false;
            } else self.elem = element;
        }
        if (self.elem) |elem| {
            if (self.have_nonarray and types.elementType(elem.ty) != null) return false;
            if (self.have_enum and elem.ty != .enum_value) return false;
        }
        if (self.compatible_range) |range| {
            const subtype = types.rangeSubtype(range.ty) orelse return false;
            for (self.compatible[0..self.compatible_count]) |actual| {
                if (actual.ty != subtype and !value_module.castable(actual.ty, subtype, .implicit)) return false;
            }
            self.common = .{ .ty = subtype, .typmod = -1, .unknown = false };
        } else if (self.compatible_count != 0) {
            var common = self.compatible[0];
            for (self.compatible[1..self.compatible_count]) |actual| {
                if (sameType(common, actual)) continue;
                if (identity(common.ty) or identity(actual.ty)) return false;
                const ty = value_module.common(common.ty, actual.ty) orelse return false;
                common = .{ .ty = ty, .typmod = -1, .unknown = false };
            }
            for (self.compatible[0..self.compatible_count]) |actual| {
                if (!sameType(common, actual) and !value_module.castable(actual.ty, common.ty, .implicit)) return false;
            }
            if (self.have_compatible_nonarray and types.elementType(common.ty) != null) return false;
            self.common = common;
        }
        return true;
    }

    /// enforce_generic_type_consistency's errors for the chosen routine.
    pub fn enforce(self: *Resolver) Failure {
        if (self.pseudo_array) {
            if (self.family1_count != 1 or self.result_needs_element) return .anyarray_element;
        } else if (self.have_family1 and self.elem == null) return .unknown_family1;
        if (self.have_family2) {
            if (self.need_compatible_range and self.compatible_range == null) return .unknown_compatible_range;
            if (self.need_compatible_multi and self.compatible_multi == null and self.compatible_range == null) return .unknown_compatible_multirange;
            // Untyped inputs only: text (select_common_type of unknowns).
            if (self.common == null) self.common = .{ .ty = .text, .typmod = -1, .unknown = false };
        }
        return .none;
    }

    /// The concrete type of declared type `oid` (itself when it is not
    /// polymorphic: `fallback`).
    pub fn resolve(self: *const Resolver, oid: u32, failure: *Failure) ?Arg {
        failure.* = .none;
        switch (oid) {
            anyelement, anynonarray, anyenum => return self.elem orelse fail(failure, .unknown_family1),
            anyarray => {
                if (self.array) |array| return array;
                const elem = self.elem orelse return fail(failure, .unknown_family1);
                const array = types.arrayType(elem.ty) orelse return fail(failure, .no_array);
                return .{ .ty = array, .typmod = elem.typmod, .unknown = false };
            },
            anyrange => {
                if (self.range) |range| return range;
                const elem = self.elem orelse return fail(failure, .unknown_family1);
                const range = rangeOfElement(elem.ty) orelse return fail(failure, .no_range);
                return .{ .ty = range, .typmod = -1, .unknown = false };
            },
            anymultirange => {
                if (self.multi) |multi| return multi;
                var range: Arg = undefined;
                if (self.range) |known_range| range = known_range else {
                    const elem = self.elem orelse return fail(failure, .unknown_family1);
                    range = .{ .ty = rangeOfElement(elem.ty) orelse return fail(failure, .no_multirange), .typmod = -1, .unknown = false };
                }
                const multi = multirangeOfRange(range.ty) orelse return fail(failure, .no_multirange);
                return .{ .ty = multi, .typmod = range.typmod, .unknown = false };
            },
            anycompatible, anycompatiblenonarray => return self.common orelse fail(failure, .unknown_compatible_range),
            anycompatiblearray => {
                const common = self.common orelse return fail(failure, .unknown_compatible_range);
                const array = types.arrayType(common.ty) orelse return fail(failure, .no_array);
                return .{ .ty = array, .typmod = common.typmod, .unknown = false };
            },
            anycompatiblerange => {
                if (self.compatible_range) |range| return range;
                const common = self.common orelse return fail(failure, .unknown_compatible_range);
                const range = rangeOfElement(common.ty) orelse return fail(failure, .unknown_compatible_range);
                return .{ .ty = range, .typmod = -1, .unknown = false };
            },
            anycompatiblemultirange => {
                if (self.compatible_multi) |multi| return multi;
                const range = self.compatible_range orelse return fail(failure, .unknown_compatible_multirange);
                const multi = multirangeOfRange(range.ty) orelse return fail(failure, .no_multirange);
                return .{ .ty = multi, .typmod = range.typmod, .unknown = false };
            },
            else => return null,
        }
    }

    /// The element type a failure names (no_array / no_range).
    pub fn failedElement(self: *const Resolver) Type {
        if (self.elem) |elem| return elem.ty;
        if (self.common) |common| return common.ty;
        return .unknown;
    }
};

/// The value type a resolved argument or result carries (enums and
/// composites keep their identity typmod).
pub fn valueType(arg: Arg) routine_types.ValueType {
    const kind: routine_types.Kind = if (arg.ty == .enum_value) .enum_type else if (types.enumType(arg.ty)) .enum_array else if (arg.ty == .record) .composite else .builtin;
    return .{ .kind = kind, .ty = arg.ty, .typmod = arg.typmod };
}

/// Every input added, cross-checked and enforced: the resolver of a call
/// whose (already converted) argument types are `args`, one per input.
pub fn fromInputs(oids: []const u32, args: []const Arg) Resolver {
    var r: Resolver = .{};
    for (oids, args) |oid, arg| _ = r.add(oid, arg);
    _ = r.consistent();
    _ = r.enforce();
    return r;
}

/// The concrete type OID of a resolved type (an enum or composite by its
/// identity typmod).
pub fn typeOidOf(arg: Arg) u32 {
    if (arg.ty == .record) return types.recordTypeOid(arg.typmod);
    if (types.enumType(arg.ty)) return if (arg.typmod > 0) @as(u32, @intCast(arg.typmod)) + @intFromBool(arg.ty != .enum_value) else 0;
    if (types.userRangeType(arg.ty)) return types.userRangeOid(types.dataTypeOf(arg.ty), arg.typmod);
    return types.typeOid(types.dataTypeOf(arg.ty));
}

fn fail(failure: *Failure, which: Failure) ?Arg {
    failure.* = which;
    return null;
}

/// check_valid_polymorphic_signature: null when a polymorphic result
/// `result_oid` can be deduced from `inputs`, else the DETAIL text.
pub fn signatureDetail(result_oid: u32, inputs: []const u32) ?[]const u8 {
    if (family1(result_oid)) {
        if (result_oid == anyrange or result_oid == anymultirange) {
            for (inputs) |oid| if (oid == anyrange or oid == anymultirange) return null;
            return if (result_oid == anyrange)
                "A result of type anyrange requires at least one input of type anyrange or anymultirange."
            else
                "A result of type anymultirange requires at least one input of type anyrange or anymultirange.";
        }
        for (inputs) |oid| if (family1(oid)) return null;
        return switch (result_oid) {
            anyelement => "A result of type anyelement requires at least one input of type anyelement, anyarray, anynonarray, anyenum, anyrange, or anymultirange.",
            anyarray => "A result of type anyarray requires at least one input of type anyelement, anyarray, anynonarray, anyenum, anyrange, or anymultirange.",
            anynonarray => "A result of type anynonarray requires at least one input of type anyelement, anyarray, anynonarray, anyenum, anyrange, or anymultirange.",
            else => "A result of type anyenum requires at least one input of type anyelement, anyarray, anynonarray, anyenum, anyrange, or anymultirange.",
        };
    }
    if (family2(result_oid)) {
        if (result_oid == anycompatiblerange or result_oid == anycompatiblemultirange) {
            for (inputs) |oid| if (oid == anycompatiblerange or oid == anycompatiblemultirange) return null;
            return if (result_oid == anycompatiblerange)
                "A result of type anycompatiblerange requires at least one input of type anycompatiblerange or anycompatiblemultirange."
            else
                "A result of type anycompatiblemultirange requires at least one input of type anycompatiblerange or anycompatiblemultirange.";
        }
        for (inputs) |oid| if (family2(oid)) return null;
        return switch (result_oid) {
            anycompatible => "A result of type anycompatible requires at least one input of type anycompatible, anycompatiblearray, anycompatiblenonarray, anycompatiblerange, or anycompatiblemultirange.",
            anycompatiblearray => "A result of type anycompatiblearray requires at least one input of type anycompatible, anycompatiblearray, anycompatiblenonarray, anycompatiblerange, or anycompatiblemultirange.",
            else => "A result of type anycompatiblenonarray requires at least one input of type anycompatible, anycompatiblearray, anycompatiblenonarray, anycompatiblerange, or anycompatiblemultirange.",
        };
    }
    return null;
}

test "family 1 agreement and resolution" {
    var r: Resolver = .{};
    try @import("std").testing.expect(r.add(anyelement, known(.int4, -1)));
    try @import("std").testing.expect(r.add(anyarray, known(types.arrayType(.int4).?, -1)));
    try @import("std").testing.expect(r.consistent());
    try @import("std").testing.expect(r.enforce() == .none);
    var failure: Failure = .none;
    try @import("std").testing.expect(r.resolve(anyarray, &failure).?.ty == types.arrayType(.int4).?);
    var bad: Resolver = .{};
    _ = bad.add(anyelement, known(.int4, -1));
    try @import("std").testing.expect(!bad.add(anyelement, known(.numeric, -1)));
}

test "family 2 common type and unknown inputs" {
    var r: Resolver = .{};
    _ = r.add(anycompatible, known(.int4, -1));
    _ = r.add(anycompatible, known(.numeric, -1));
    try @import("std").testing.expect(r.consistent());
    try @import("std").testing.expect(r.common.?.ty == .numeric);
    var u: Resolver = .{};
    _ = u.add(anycompatible, .{});
    _ = u.add(anycompatible, .{});
    try @import("std").testing.expect(u.consistent());
    try @import("std").testing.expect(u.enforce() == .none);
    try @import("std").testing.expect(u.common.?.ty == .text);
    var e: Resolver = .{};
    _ = e.add(anyelement, .{});
    try @import("std").testing.expect(e.consistent());
    try @import("std").testing.expect(e.enforce() == .unknown_family1);
}
