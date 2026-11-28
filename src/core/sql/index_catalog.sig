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
        else => index_operator_catalog.lookupDefaultBtreeOid(data_type) orelse 0,
    };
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
