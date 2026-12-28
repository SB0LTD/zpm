//! User types of routine signatures (B11 wave 6, domain-routines lane).
//!
//! A routine's argument, OUT and result type OIDs are what pg_proc shows:
//! built-in types, composite or table row types, domains (and their array
//! types) and enum types (and their array types). This resolves such an
//! OID to the value a call carries: its value type and typmod, and for a
//! domain the domain OID that CoerceToDomain checks. A domain's base type
//! and typmod and an enum's identity never change after CREATE, so any
//! catalog version of the type answers (a routine keeps its types alive).
const types = @import("types.sig");
const row_types = @import("row_types.sig");
const ast = @import("ast.sig");
const information_schema = @import("information_schema.sig");

pub const Kind = enum { builtin, composite, domain, domain_array, enum_type, enum_array, base_type, base_array, composite_array };

pub const ValueType = struct {
    kind: Kind = .builtin,
    ty: types.Type = .unknown,
    typmod: i32 = -1,
    /// The domain (or domain array type) whose constraints a value of this
    /// type passes; 0 for any other type.
    domain: u32 = 0,

    /// A composite or table row type (a record of that type).
    pub fn composite(self: *const ValueType) bool {
        return self.kind == .composite;
    }

    /// A domain or enum type, or an array of one.
    pub fn scalarUser(self: *const ValueType) bool {
        return self.kind != .builtin and self.kind != .composite;
    }
};

const first_oid: u32 = 16384;

fn find(items: anytype, comptime kind: anytype, oid: u32) ?usize {
    for (items, 0..) |*o, index| if (o.used and o.kind == kind and o.oid == oid) return index;
    return null;
}

/// The value type of signature type `oid` (`typmod`: the declared one of a
/// built-in type) in catalog objects `items`; null for no value type.
pub fn resolve(items: anytype, oid: u32, typmod: i32) ?ValueType {
    if (regType(oid)) |typed| return .{ .ty = typed.ty, .typmod = typed.typmod };
    if (types.typeFromOid(oid) == null and oid >= first_oid and oid != 0xffffffff) {
        if (find(items, .domain, oid)) |index| {
            const info = &items[index].domain;
            return .{ .kind = .domain, .ty = info.base, .typmod = info.typmod, .domain = oid };
        }
        if (find(items, .enum_type, oid) != null) return .{ .kind = .enum_type, .ty = .enum_value, .typmod = @intCast(oid) };
        // A user base (or shell) type (round 4, ddl lane): its
        // representation's value type with the type's OID as typmod.
        if (find(items, .base_type, oid) != null) return .{ .kind = .base_type, .ty = baseValueOf(items, oid), .typmod = @intCast(oid) };
        // A user range or multirange type (or an array of one): its value
        // type with the range type's OID as typmod, as a column of it.
        if (userRange(items, oid)) |typed| return typed;
        if (oid > first_oid) if (userRange(items, oid - 1)) |typed| {
            const array = types.arrayType(typed.ty) orelse return null;
            return .{ .ty = array, .typmod = typed.typmod };
        };
        if (oid > first_oid) {
            if (find(items, .domain, oid - 1)) |index| {
                const info = &items[index].domain;
                if (types.isArray(info.base)) return null;
                const array = types.arrayType(info.base) orelse return null;
                return .{ .kind = .domain_array, .ty = array, .typmod = info.typmod, .domain = oid };
            }
            if (find(items, .enum_type, oid - 1) != null) return .{ .kind = .enum_array, .ty = types.arrayType(.enum_value).?, .typmod = @intCast(oid - 1) };
            if (find(items, .base_type, oid - 1) != null) return .{ .kind = .base_array, .ty = types.arrayType(baseValueOf(items, oid - 1)).?, .typmod = @intCast(oid - 1) };
            // An array of a composite type or of a table's row type: a
            // record[] whose typmod is the element type (as such a column).
            if (find(items, .composite_type, oid - 1) != null) return .{ .kind = .composite_array, .ty = types.arrayType(.record).?, .typmod = @intCast(oid - 1) };
        }
        if (row_types.relationOfArrayType(oid)) |relation| return .{ .kind = .composite_array, .ty = types.arrayType(.record).?, .typmod = @intCast(row_types.rowTypeOf(relation)) };
    }
    if (information_schema.domainTypeOid(oid)) return informationDomain(oid);
    const typed = types.oidType(oid, typmod) orelse return null;
    const user = typed.ty == .record and oid >= first_oid;
    return .{ .kind = if (user) .composite else .builtin, .ty = typed.ty, .typmod = typed.typmod };
}

/// One of information_schema's own domains, or its array type: they have
/// fixed OIDs and no catalog object.
fn informationDomain(oid: u32) ?ValueType {
    if (information_schema.domainOf(oid)) |domain|
        return .{ .kind = .domain, .ty = information_schema.domainType(domain), .typmod = information_schema.domainTypmod(domain), .domain = oid };
    const domain = information_schema.arrayDomainOf(oid) orelse return null;
    const array = types.arrayType(information_schema.domainType(domain)) orelse return null;
    return .{ .kind = .domain_array, .ty = array, .typmod = information_schema.domainTypmod(domain), .domain = oid };
}

/// A reg type OID of a signature (regclass, regprocedure, ...; round 15,
/// plpgsql lane): an OID value printed as that kind of object, as an
/// expression of the type (`::regclass`: oid with the reg typmod).
pub fn regType(oid: u32) ?types.OidType {
    const reg = ast.regFromOid(oid);
    if (reg == .none) return null;
    return .{ .ty = .oid, .typmod = ast.regTypmod(reg) };
}

/// The value type of user range or multirange type `oid` (typmod: the
/// range type's OID); null for any other OID.
fn userRange(items: anytype, oid: u32) ?ValueType {
    var range_oid = oid;
    var multi = false;
    if (find(items, .multirange_type, oid)) |index| {
        range_oid = items[index].multirangeRange();
        multi = true;
    }
    const index = find(items, .range_type, range_oid) orelse return null;
    const value = items[index].rangeInfo().value;
    const position = types.userRangeIndex(value) orelse return null;
    const data = types.userRangeData(types.userRangeSubtype(position), multi) orelse return null;
    return .{ .ty = types.typeOfData(data), .typmod = @intCast(range_oid) };
}

/// The value type of base type `oid` (a shell type's: text). Its shell
/// version may still be kept beside the defined one: any defined version
/// answers (the representation never changes after CREATE TYPE).
fn baseValueOf(items: anytype, oid: u32) types.Type {
    for (items) |*o| {
        if (!o.used or o.kind != .base_type or o.oid != oid) continue;
        const info = o.baseInfo() orelse continue;
        return types.typeOfData(types.userBaseData(info.repr) orelse .ub_text);
    }
    return .ub_text;
}

/// Whether `oid` is a user type OID that names a composite or table row
/// type rather than a domain or enum (or an array of one).
pub fn compositeOid(items: anytype, oid: u32) bool {
    if (types.typeFromOid(oid) != null or oid < first_oid or oid == 0xffffffff) return false;
    const typed = resolve(items, oid, -1) orelse return false;
    return typed.composite();
}
