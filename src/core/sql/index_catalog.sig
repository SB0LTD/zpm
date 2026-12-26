//! Index catalog identities (B11 wave 6, catalog lane): the pg_class OID of
//! the index behind a UNIQUE constraint and the default operator classes
//! pg_index.indclass lists.
//!
//! Table definitions store no OID for a UNIQUE constraint's index (the
//! primary key's is Table.primary_index_oid). Like the NOT NULL constraint
//! rows of pg_constraint, the index OID is derived from the constraint's
//! own OID, in a range the OID counter never reaches, so it is the same on
//! every replica and after a restart without any change record. A
//! constraint from a definition logged before constraint OIDs has no index
//! row.
const types = @import("types.sig");
const index_operator_catalog = @import("index_operator_catalog.sig");

pub const first_oid: u32 = 16384;
pub const unique_index_oid_base: u32 = 0xb000_0000;

pub fn uniqueIndexOid(constraint_oid: u32) u32 {
    if (constraint_oid < first_oid) return 0;
    const relative = constraint_oid - first_oid;
    if (relative >= 1 << 28) return 0;
    return unique_index_oid_base | relative;
}

/// The default btree operator class of a key type (varchar and name
/// columns use text_ops, as in PostgreSQL); 0 when there is none.
pub fn btreeClass(data_type: types.DataType) u32 {
    return switch (data_type) {
        .varchar => 3126,
        .name => 10028,
        .integer32 => 1978,
        // btree range_ops / multirange_ops (anyrange, anymultirange).
        // btree array_ops (anyarray).
        else => if (types.isRange(types.typeOfData(data_type))) 10076 else if (types.isArray(types.typeOfData(data_type))) 10000 else switch (types.typeOfData(data_type)) {
            .int4multirange, .int8multirange, .nummultirange, .datemultirange, .tsmultirange, .tstzmultirange => 10080,
            else => index_operator_catalog.lookupDefaultBtreeOid(data_type) orelse 0,
        },
    };
}

// ---- B11 wave 7 (functions lane): access methods, operator classes ----

/// Index.method: 0 is btree (hash when Index.hash). gin, gist, brin and
/// spgist definitions are catalog-only: their indexes hold no entries and
/// the planner never uses them (queries scan instead), so results stay
/// exact; pg_am / pg_class.relam / pg_index.indclass report them as they
/// are.
pub const Method = enum(u8) { btree = 0, gin = 1, gist = 2, brin = 3, spgist = 4, _ };
pub const method_count: u8 = 5;
const method_names = [_][]const u8{ "btree", "gin", "gist", "brin", "spgist" };
const method_oids = [_]u32{ 403, 2742, 783, 3580, 4000 };

pub fn methodByName(name: []const u8) ?Method {
    for (method_names, 0..) |known, index| if (types.same(name, known)) return @enumFromInt(index);
    return null;
}

pub fn methodName(method: Method, hash: bool) []const u8 {
    if (hash) return "hash";
    const index = @intFromEnum(method);
    return if (index < method_names.len) method_names[index] else "btree";
}

pub fn methodOid(method: Method, hash: bool) u32 {
    if (hash) return 405;
    const index = @intFromEnum(method);
    return if (index < method_oids.len) method_oids[index] else 403;
}

/// Index.opclasses: a key element's non-default operator class.
pub const Opclass = enum(u8) { default = 0, text_pattern = 1, varchar_pattern = 2, bpchar_pattern = 3, jsonb_path = 4, gin_trgm = 5, gist_trgm = 6, inet = 7, bpchar = 8, record_image = 9, _ };
pub const opclass_count: u8 = 10;
/// `bpchar`: bpchar_ops over text or varchar (binary coercible to bpchar,
/// ResolveOpClass); over bpchar itself it is the default class.
/// `record_image`: a composite value ordered by its bytes, so values equal
/// as records (1.0 and 1.00) are different keys.
const opclass_names = [_][]const u8{ "", "text_pattern_ops", "varchar_pattern_ops", "bpchar_pattern_ops", "jsonb_path_ops", "gin_trgm_ops", "gist_trgm_ops", "inet_ops", "bpchar_ops", "record_image_ops" };

pub fn opclassName(opclass: Opclass) []const u8 {
    const index = @intFromEnum(opclass);
    return if (index < opclass_names.len) opclass_names[index] else "";
}

fn textual(ty: types.Type) bool {
    return ty == .text or ty == .varchar;
}

/// Whether `opclass` is valid under `method` (hash for Index.hash).
pub fn opclassMethod(opclass: Opclass, method: Method, hash: bool) bool {
    return switch (opclass) {
        .default => true,
        .text_pattern, .varchar_pattern, .bpchar_pattern, .bpchar => method == .btree,
        .jsonb_path, .gin_trgm => method == .gin and !hash,
        .gist_trgm, .inet => method == .gist and !hash,
        .record_image => method == .btree and !hash,
        _ => false,
    };
}

/// Whether `opclass` accepts key type `ty`.
pub fn opclassAccepts(opclass: Opclass, ty: types.Type) bool {
    return switch (opclass) {
        .default => true,
        .text_pattern, .varchar_pattern, .gin_trgm, .gist_trgm, .bpchar => textual(ty),
        .bpchar_pattern => ty == .bpchar,
        .jsonb_path => ty == .jsonb,
        .inet => ty == .inet or ty == .cidr,
        .record_image => ty == .record,
        _ => false,
    };
}

/// The default operator class of key type `ty` under a method; 0 when
/// there is none (42704 at CREATE INDEX).
pub fn defaultClass(method: Method, hash: bool, ty: types.Type) u32 {
    const data_type = types.dataTypeOf(ty);
    if (hash) return hashClass(data_type);
    return switch (method) {
        .btree => btreeClass(data_type),
        .gin => if (types.isArray(ty)) 10064 else switch (ty) {
            .jsonb => 10090,
            .tsvector => 10073,
            else => 0,
        },
        .gist => if (types.isRange(ty)) 10078 else switch (ty) {
            .tsvector => 10072,
            .tsquery => 10075,
            .box => 10060,
            .point => 10061,
            .polygon => 10062,
            .circle => 10063,
            .int4multirange, .int8multirange, .nummultirange, .datemultirange, .tsmultirange, .tstzmultirange => 10082,
            else => 0,
        },
        .brin => if (types.isRange(ty)) 10159 else switch (ty) {
            .bytea => 10092,
            .name => 10096,
            .int8 => 10098,
            .int2 => 10101,
            .int4 => 10104,
            .text => 10107,
            .oid => 10109,
            .float4 => 10115,
            .float8 => 10118,
            .macaddr => 10121,
            .macaddr8 => 10124,
            .inet, .cidr => 10130,
            .bpchar => 10131,
            .time => 10133,
            .date => 10136,
            .timestamp => 10139,
            .timestamptz => 10142,
            .interval => 10145,
            .timetz => 10148,
            .bit => 10151,
            .varbit => 10152,
            .numeric => 10153,
            .uuid => 10156,
            .pg_lsn => 10160,
            .box => 10163,
            else => 0,
        },
        .spgist => if (types.isRange(ty)) 10079 else switch (ty) {
            .text => 10086,
            .inet, .cidr => 10018,
            .point => 10084,
            .box => 10083,
            .polygon => 10087,
            else => 0,
        },
        _ => 0,
    };
}

/// btree record_ops, the default class of composite index keys.
const record_class: u32 = 10034;

/// pg_index.indclass of a key element; `extension_class` is the OID the
/// installed pg_trgm extension gave gin_trgm_ops / gist_trgm_ops.
pub fn classOid(method: Method, hash: bool, opclass: Opclass, ty: types.Type, extension_class: u32) u32 {
    return switch (opclass) {
        // Composite values order as records without btreeClass naming a
        // class: partition keys have no such default here.
        .default => if (method == .btree and !hash and ty == .record) record_class else defaultClass(method, hash, ty),
        .record_image => 10036,
        .text_pattern => if (hash) 10056 else 4217,
        .varchar_pattern => if (hash) 10057 else 4218,
        .bpchar_pattern => if (hash) 10058 else 4219,
        .bpchar => if (hash) 10005 else 10004,
        .jsonb_path => 10091,
        .inet => 10017,
        .gin_trgm, .gist_trgm => extension_class,
        _ => 0,
    };
}

/// Explicit names of default operator classes (CREATE INDEX ... (c
/// text_ops)): the default class's OID each stands for.
const default_names = [_]struct { name: []const u8, oid: u32 }{
    .{ .name = "text_ops", .oid = 3126 },       .{ .name = "int4_ops", .oid = 1978 },     .{ .name = "int8_ops", .oid = 3124 },
    .{ .name = "int2_ops", .oid = 1979 },       .{ .name = "numeric_ops", .oid = 3125 },  .{ .name = "float4_ops", .oid = 10012 },
    .{ .name = "float8_ops", .oid = 3123 },     .{ .name = "bool_ops", .oid = 10003 },    .{ .name = "date_ops", .oid = 3122 },
    .{ .name = "timestamp_ops", .oid = 3128 },  .{ .name = "timestamptz_ops", .oid = 3127 }, .{ .name = "uuid_ops", .oid = 10065 },
    .{ .name = "bpchar_ops", .oid = 10004 },    .{ .name = "jsonb_ops", .oid = 10088 },   .{ .name = "bytea_ops", .oid = 10006 },
    .{ .name = "oid_ops", .oid = 1981 },        .{ .name = "interval_ops", .oid = 10022 }, .{ .name = "time_ops", .oid = 10038 },
    .{ .name = "name_ops", .oid = 10028 },      .{ .name = "array_ops", .oid = 10000 },
    // gin, gist, spgist defaults.
    .{ .name = "array_ops", .oid = 10064 },     .{ .name = "jsonb_ops", .oid = 10090 },   .{ .name = "tsvector_ops", .oid = 10073 },
    .{ .name = "tsvector_ops", .oid = 10072 },  .{ .name = "tsquery_ops", .oid = 10075 }, .{ .name = "range_ops", .oid = 10078 },
    .{ .name = "box_ops", .oid = 10060 },       .{ .name = "point_ops", .oid = 10061 },   .{ .name = "poly_ops", .oid = 10062 },
    .{ .name = "circle_ops", .oid = 10063 },    .{ .name = "multirange_ops", .oid = 10082 }, .{ .name = "text_ops", .oid = 10086 },
    .{ .name = "inet_ops", .oid = 10018 },      .{ .name = "quad_point_ops", .oid = 10084 }, .{ .name = "range_ops", .oid = 10079 },
    .{ .name = "box_ops", .oid = 10083 },       .{ .name = "poly_ops", .oid = 10087 },
    // hash defaults.
    .{ .name = "text_ops", .oid = 10037 },      .{ .name = "int4_ops", .oid = 10020 },    .{ .name = "int8_ops", .oid = 10021 },
    .{ .name = "bpchar_ops", .oid = 10005 },    .{ .name = "char_ops", .oid = 10008 },    .{ .name = "date_ops", .oid = 10011 },
    .{ .name = "float4_ops", .oid = 10013 },    .{ .name = "float8_ops", .oid = 10014 },  .{ .name = "inet_ops", .oid = 10016 },
    .{ .name = "int2_ops", .oid = 10019 },      .{ .name = "interval_ops", .oid = 10023 }, .{ .name = "macaddr_ops", .oid = 10025 },
    .{ .name = "macaddr8_ops", .oid = 10027 },  .{ .name = "name_ops", .oid = 10029 },    .{ .name = "numeric_ops", .oid = 10030 },
    .{ .name = "oid_ops", .oid = 10031 },       .{ .name = "time_ops", .oid = 10039 },    .{ .name = "timestamptz_ops", .oid = 10040 },
    .{ .name = "timetz_ops", .oid = 10042 },    .{ .name = "timestamp_ops", .oid = 10046 }, .{ .name = "bool_ops", .oid = 10048 },
    .{ .name = "bytea_ops", .oid = 10049 },     .{ .name = "xid_ops", .oid = 10051 },     .{ .name = "xid8_ops", .oid = 10052 },
    .{ .name = "uuid_ops", .oid = 10066 },      .{ .name = "pg_lsn_ops", .oid = 10068 },  .{ .name = "jsonb_ops", .oid = 10089 },
};

pub const Named = union(enum) { class: Opclass, mismatch, unknown };

/// Whether `name` is a built-in operator class of any access method (a
/// user class cannot take one of these names in pg_catalog's place).
pub fn builtinClassName(name: []const u8) bool {
    for (opclass_names[1..]) |known| if (types.same(name, known)) return true;
    for (default_names) |entry| if (types.same(entry.name, name)) return true;
    return types.same(name, "record_ops");
}

/// A named operator class under a method for key type `ty`.
pub fn namedClass(method: Method, hash: bool, name: []const u8, ty: types.Type) Named {
    for (opclass_names[1..], 1..) |known, index| {
        if (!types.same(name, known)) continue;
        const opclass: Opclass = @enumFromInt(index);
        if (!opclassMethod(opclass, method, hash)) break;
        // bpchar_ops over bpchar is its default class (below).
        if (opclass == .bpchar and !textual(ty)) break;
        return if (opclassAccepts(opclass, ty)) .{ .class = opclass } else .mismatch;
    }
    if (method == .btree and !hash and types.same(name, "record_ops")) return if (ty == .record) .{ .class = .default } else .mismatch;
    const wanted = defaultClass(method, hash, ty);
    var known_name = false;
    for (default_names) |entry| {
        if (!types.same(entry.name, name)) continue;
        known_name = true;
        if (entry.oid == wanted) return .{ .class = .default };
    }
    // A default class of another type under this method: its type does
    // not match (an unrelated name does not exist).
    return if (known_name and methodHasClassNamed(method, hash, name)) .mismatch else .unknown;
}

fn methodHasClassNamed(method: Method, hash: bool, name: []const u8) bool {
    const probes = [_]types.Type{ .text, .int4, .int8, .int2, .numeric, .float4, .float8, .boolean, .date, .timestamp, .timestamptz, .uuid, .bpchar, .jsonb, .bytea, .oid, .interval, .time, .name, .tsvector, .tsquery, .int4range, .box, .point, .polygon, .circle, .inet, types.arrayType(.int4).? };
    for (probes) |probe| {
        const oid = defaultClass(method, hash, probe);
        if (oid == 0) continue;
        for (default_names) |entry| if (entry.oid == oid and types.same(entry.name, name)) return true;
    }
    return false;
}

/// The default hash operator class of a key type; 0 when there is none.
pub fn hashClass(data_type: types.DataType) u32 {
    return switch (data_type) {
        .bpchar => 10005,
        .pg_internal_char => 10008,
        .date => 10011,
        .real => 10013,
        .double => 10014,
        .inet, .cidr => 10016,
        .smallint => 10019,
        .integer32 => 10020,
        .integer => 10021,
        .interval => 10023,
        .macaddr => 10025,
        .macaddr8 => 10027,
        .name => 10029,
        .numeric => 10030,
        .oid => 10031,
        .text, .varchar => 10037,
        .time => 10039,
        .timestamptz => 10040,
        .timetz => 10042,
        .timestamp => 10046,
        .boolean => 10048,
        .bytea => 10049,
        .xid => 10051,
        .xid8 => 10052,
        .uuid => 10066,
        .pg_lsn => 10068,
        .jsonb => 10089,
        else => 0,
    };
}
