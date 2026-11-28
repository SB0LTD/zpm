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

pub const Kind = enum { builtin, composite, domain, domain_array, enum_type, enum_array };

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
    if (types.typeFromOid(oid) == null and oid >= first_oid and oid != 0xffffffff) {
        if (find(items, .domain, oid)) |index| {
            const info = &items[index].domain;
            return .{ .kind = .domain, .ty = info.base, .typmod = info.typmod, .domain = oid };
        }
        if (find(items, .enum_type, oid) != null) return .{ .kind = .enum_type, .ty = .enum_value, .typmod = @intCast(oid) };
        if (oid > first_oid) {
            if (find(items, .domain, oid - 1)) |index| {
                const info = &items[index].domain;
                if (types.isArray(info.base) or info.base == .record) return null;
                const array = types.arrayType(info.base) orelse return null;
                return .{ .kind = .domain_array, .ty = array, .typmod = info.typmod, .domain = oid };
            }
            if (find(items, .enum_type, oid - 1) != null) return .{ .kind = .enum_array, .ty = types.arrayType(.enum_value).?, .typmod = @intCast(oid - 1) };
        }
    }
    const typed = types.oidType(oid, typmod) orelse return null;
    const user = typed.ty == .record and oid >= first_oid;
    return .{ .kind = if (user) .composite else .builtin, .ty = typed.ty, .typmod = typed.typmod };
}

/// Whether `oid` is a user type OID that names a composite or table row
/// type rather than a domain or enum (or an array of one).
pub fn compositeOid(items: anytype, oid: u32) bool {
    if (types.typeFromOid(oid) != null or oid < first_oid or oid == 0xffffffff) return false;
    const typed = resolve(items, oid, -1) orelse return false;
    return typed.composite();
}
