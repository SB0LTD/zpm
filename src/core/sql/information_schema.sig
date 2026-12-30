//! information_schema relations (B11 wave 5, catalog lane): their column
//! shapes as PostgreSQL 18 defines them (information_schema_data.sig) and
//! name lookup. Every relation is computed at scan time
//! (information_schema_rows.sig); none stores rows.
//!
//! Columns are typed by PostgreSQL's information_schema domains. A domain
//! column reports its base type and typmod on the wire, as PostgreSQL does:
//! sql_identifier is name, cardinal_number int4, character_data varchar,
//! yes_or_no varchar(3) (typmod 7) and time_stamp timestamptz(2).
const types = @import("types.sig");
const catalog = @import("catalog.sig");
pub const data = @import("information_schema_data.sig");

pub const Domain = data.Domain;

/// The schema's pg_namespace OID.
pub const namespace: u32 = catalog.information_namespace;

/// The domain's name, its base type and the base type's typmod.
pub fn domainName(domain: Domain) []const u8 {
    return switch (domain) {
        .id => "sql_identifier",
        .number => "cardinal_number",
        .chars => "character_data",
        .yes_no => "yes_or_no",
        .stamp => "time_stamp",
        .oid, .text_array, .name => "",
    };
}

/// A real information_schema domain (not a helper view's plain type).
pub fn isDomain(domain: Domain) bool {
    return switch (domain) {
        .oid, .text_array, .name => false,
        else => true,
    };
}

/// The domain named `name`, or null.
pub fn domainNamed(name: []const u8) ?Domain {
    for ([_]Domain{ .id, .number, .chars, .yes_no, .stamp }) |domain| if (types.same(domainName(domain), name)) return domain;
    return null;
}

/// The domains' pg_type OIDs, in information_schema.sql's order: each
/// domain, then its array type (as a user domain's follows it). initdb
/// assigns them in PostgreSQL, so no client may rely on their numbers;
/// they are fixed here, below every user OID, and stored in the columns
/// of the tables and views that use them.
pub const first_domain_oid: u32 = 13300;
pub const domains = [_]Domain{ .number, .chars, .id, .stamp, .yes_no };
const end_domain_oid: u32 = first_domain_oid + 2 * domains.len;

/// pg_constraint OIDs of the two CHECK constraints.
pub fn domainConstraintOid(domain: Domain) u32 {
    return end_domain_oid + @intFromBool(domain == .yes_no);
}

/// The OID of a real domain (isDomain); its array type's is one more.
pub fn domainOid(domain: Domain) u32 {
    return first_domain_oid + 2 * @as(u32, switch (domain) {
        .number => 0,
        .chars => 1,
        .id => 2,
        .stamp => 3,
        .yes_no => 4,
        .oid, .text_array, .name => unreachable,
    });
}

/// Whether `oid` is one of the domains or of their array types.
pub fn domainTypeOid(oid: u32) bool {
    return oid >= first_domain_oid and oid < end_domain_oid;
}

/// The domain whose OID is `oid`, or null.
pub fn domainOf(oid: u32) ?Domain {
    if (!domainTypeOid(oid) or (oid - first_domain_oid) % 2 != 0) return null;
    return domains[(oid - first_domain_oid) / 2];
}

/// The domain whose array type's OID is `oid`, or null.
pub fn arrayDomainOf(oid: u32) ?Domain {
    if (!domainTypeOid(oid) or (oid - first_domain_oid) % 2 == 0) return null;
    return domains[(oid - first_domain_oid) / 2];
}

/// The array type's own name (typname).
pub fn domainArrayName(domain: Domain) []const u8 {
    return switch (domain) {
        .id => "_sql_identifier",
        .number => "_cardinal_number",
        .chars => "_character_data",
        .yes_no => "_yes_or_no",
        .stamp => "_time_stamp",
        .oid, .text_array, .name => "",
    };
}

/// The type OID a type name of information_schema denotes: a domain's, or
/// its array type's by the name with the underscore; null for others.
pub fn domainTypeNamed(name: []const u8) ?u32 {
    if (domainNamed(name)) |domain| return domainOid(domain);
    if (name.len > 1 and name[0] == '_') if (domainNamed(name[1..])) |domain| return domainOid(domain) + 1;
    return null;
}

/// The domain's COLLATE clause ("C"): character_data and yes_or_no.
/// sql_identifier has its base type's collation, which is "C" too.
pub fn domainCollates(domain: Domain) bool {
    return domain == .chars or domain == .yes_no;
}

/// The domain's DEFAULT expression ("" without one).
pub fn domainDefault(domain: Domain) []const u8 {
    return if (domain == .stamp) "CURRENT_TIMESTAMP(2)" else "";
}

/// The two domains with a CHECK, and character_data (COLLATE "C"), are
/// CoerceToDomain; the others only relabel their base type's value.
pub fn domainChecks(domain: Domain) bool {
    return domain == .number or domain == .chars or domain == .yes_no;
}

/// The name of the domain's CHECK constraint.
pub fn domainConstraint(domain: Domain) []const u8 {
    return if (domain == .number) "cardinal_number_domain_check" else "yes_or_no_check";
}

/// That CHECK's expression as pg_get_constraintdef parenthesizes it.
pub fn domainCheckClause(domain: Domain) []const u8 {
    return if (domain == .number) "(VALUE >= 0)" else "((VALUE)::text = ANY ((ARRAY['YES'::character varying, 'NO'::character varying])::text[]))";
}

pub fn domainType(domain: Domain) types.Type {
    return switch (domain) {
        .id, .name => .name,
        .number => .int4,
        .chars, .yes_no => .varchar,
        .stamp => .timestamptz,
        .oid => .oid,
        .text_array => types.arrayType(.text).?,
    };
}

pub fn domainTypmod(domain: Domain) i32 {
    return switch (domain) {
        .yes_no => 3 + 4,
        .stamp => 2,
        else => -1,
    };
}

fn relationName(index: usize) []const u8 {
    const relation = data.relations[index];
    return data.names[relation.name_start..][0..relation.name_len];
}

const view_columns = blk: {
    @setEvalBranchQuota(100_000);
    var out: [data.columns.len]catalog.ViewColumn = undefined;
    for (data.columns, &out) |column, *view_column| {
        view_column.* = .{
            .name = data.names[column.name_start..][0..column.name_len],
            .ty = domainType(column.domain),
            .typmod = domainTypmod(column.domain),
            .domain = if (isDomain(column.domain)) column.domain else null,
        };
    }
    break :blk out;
};

const view_count = @typeInfo(catalog.View).@"enum".field_names.len;
const no_relation: u8 = 0xff;

/// information_schema relation index of each View tag (0xff: none).
const relation_of = blk: {
    @setEvalBranchQuota(1_000_000);
    var out: [view_count]u8 = @splat(no_relation);
    for (0..data.relations.len) |index| {
        const name = relationName(index);
        var found = false;
        for (@typeInfo(catalog.View).@"enum".field_names, @typeInfo(catalog.View).@"enum".field_values) |field, tag| {
            if (types.same(field, name)) {
                out[tag] = index;
                found = true;
            }
        }
        if (!found) @compileError("information_schema relation without a View tag: " ++ name);
    }
    break :blk out;
};

/// The information_schema relation of `view`, if it is one.
pub fn relationIndex(view: catalog.View) ?usize {
    const index = relation_of[@intFromEnum(view)];
    return if (index == no_relation) null else index;
}

pub fn isInformationSchema(view: catalog.View) bool {
    return relationIndex(view) != null;
}

/// 'r' for the four tables (sql_features ...), 'v' for views.
pub fn relationKind(view: catalog.View) u8 {
    const index = relationIndex(view) orelse return 'v';
    return data.relations[index].kind;
}

pub fn columnsOf(view: catalog.View) []const catalog.ViewColumn {
    const index = relationIndex(view) orelse return &.{};
    const relation = data.relations[index];
    return view_columns[relation.first..][0..relation.count];
}

/// The information_schema relation named `name` (qualified lookups only).
pub fn find(name: []const u8) ?catalog.View {
    for (0..data.relations.len) |index| {
        if (!types.same(relationName(index), name)) continue;
        for (relation_of, 0..) |relation, tag| {
            if (relation == index) return @enumFromInt(tag);
        }
    }
    return null;
}

/// Every information_schema relation in name order.
pub fn viewAt(index: usize) catalog.View {
    for (relation_of, 0..) |relation, tag| {
        if (relation == index) return @enumFromInt(tag);
    }
    return .schemata;
}

pub const relation_count = data.relations.len;
