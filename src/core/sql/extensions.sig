//! Built-in extensions (B11 wave 7, functions lane; production-readiness
//! finding U-11). CREATE EXTENSION installs one of the extensions below as
//! a catalog object (catalog_objects kind 107, change-record ops 70 / 71
//! like every other catalog object); its functions, operators and
//! operator classes are built into the engine and resolve only while it is
//! installed, in the schema it was installed into.
//!
//! OIDs: an installed extension owns a block of `oid_block` OIDs starting
//! at its own; its member objects (pg_proc rows, operator classes) are
//! numbered from it, so they are the same on every replica and after
//! replay without further change records.
const std = @import("std");
const types = @import("types.sig");
const functions_builtin = @import("functions_builtin.sig");
const Fn = functions_builtin.Fn;

/// The extensions CREATE EXTENSION installs besides plpgsql (which every
/// database has). citext and hstore are not provided (their types are
/// not built in): CREATE EXTENSION refuses them as PostgreSQL refuses an
/// extension that is not installed on the server.
pub const Extension = enum(u8) { pgcrypto = 0, uuid_ossp = 1, pg_trgm = 2, _ };
pub const Info = struct { name: []const u8, version: []const u8, comment: []const u8 };
pub const registry = [_]Info{
    .{ .name = "pgcrypto", .version = "1.4", .comment = "cryptographic functions" },
    .{ .name = "uuid-ossp", .version = "1.1", .comment = "generate universally unique identifiers (UUIDs)" },
    .{ .name = "pg_trgm", .version = "1.6", .comment = "text similarity measurement and index searching based on trigrams" },
};

pub fn lookup(name: []const u8) ?Extension {
    for (registry, 0..) |entry, index| if (types.same(entry.name, name)) return @enumFromInt(index);
    return null;
}

pub fn info(extension: Extension) Info {
    return registry[@intFromEnum(extension)];
}

/// A catalog object's extension name and version ordinal (0: the one
/// version each extension has here) are valid.
pub fn known(name: []const u8, version: u32) bool {
    return lookup(name) != null and version == 0;
}

/// OIDs an installed extension reserves, its own included.
pub const oid_block: u32 = 128;

/// Offsets of pg_trgm's operator classes in its OID block.
pub const trgm_gin_class_offset: u32 = 100;
pub const trgm_gist_class_offset: u32 = 101;

/// The OID of pg_trgm's gin_trgm_ops (gist: gist_trgm_ops) while the
/// extension is installed; 0 otherwise.
pub fn trgmClassOid(objects: anytype, gist: bool, snapshot: anytype) u32 {
    const index = objects.byName(.extension, 0, "pg_trgm", snapshot) orelse return 0;
    return objects.items[index].oid + (if (gist) trgm_gist_class_offset else trgm_gin_class_offset);
}

// ---- functions --------------------------------------------------------------

/// One function an extension provides: its pg_proc signature and the
/// built-in that evaluates it (null: not provided here, 0A000).
pub const Function = struct {
    extension: Extension,
    name: []const u8,
    f: ?Fn,
    args: []const u32 = &.{},
    result: u32 = 0,
    volatility: u8 = 'i',
    strict: bool = true,
};

const TEXT: u32 = 25;
const BYTEA: u32 = 17;
const INT4: u32 = 23;
const UUID: u32 = 2950;
const FLOAT4: u32 = 700;
const BOOL: u32 = 16;
const TEXT_ARRAY: u32 = 1009;

pub const functions = [_]Function{
    // pgcrypto 1.4.
    .{ .extension = .pgcrypto, .name = "digest", .f = .digest, .args = &.{ TEXT, TEXT }, .result = BYTEA },
    .{ .extension = .pgcrypto, .name = "digest", .f = .digest, .args = &.{ BYTEA, TEXT }, .result = BYTEA },
    .{ .extension = .pgcrypto, .name = "hmac", .f = .hmac, .args = &.{ TEXT, TEXT, TEXT }, .result = BYTEA },
    .{ .extension = .pgcrypto, .name = "hmac", .f = .hmac, .args = &.{ BYTEA, BYTEA, TEXT }, .result = BYTEA },
    .{ .extension = .pgcrypto, .name = "gen_random_bytes", .f = .gen_random_bytes, .args = &.{INT4}, .result = BYTEA, .volatility = 'v' },
    .{ .extension = .pgcrypto, .name = "gen_random_uuid", .f = .gen_random_uuid, .result = UUID, .volatility = 'v', .strict = false },
    .{ .extension = .pgcrypto, .name = "crypt", .f = .crypt, .args = &.{ TEXT, TEXT }, .result = TEXT },
    .{ .extension = .pgcrypto, .name = "gen_salt", .f = .gen_salt, .args = &.{TEXT}, .result = TEXT, .volatility = 'v' },
    .{ .extension = .pgcrypto, .name = "gen_salt", .f = .gen_salt, .args = &.{ TEXT, INT4 }, .result = TEXT, .volatility = 'v' },
    .{ .extension = .pgcrypto, .name = "armor", .f = null },
    .{ .extension = .pgcrypto, .name = "dearmor", .f = null },
    .{ .extension = .pgcrypto, .name = "encrypt", .f = null },
    .{ .extension = .pgcrypto, .name = "decrypt", .f = null },
    .{ .extension = .pgcrypto, .name = "encrypt_iv", .f = null },
    .{ .extension = .pgcrypto, .name = "decrypt_iv", .f = null },
    .{ .extension = .pgcrypto, .name = "fips_mode", .f = null },
    .{ .extension = .pgcrypto, .name = "pgp_armor_headers", .f = null },
    .{ .extension = .pgcrypto, .name = "pgp_key_id", .f = null },
    .{ .extension = .pgcrypto, .name = "pgp_pub_decrypt", .f = null },
    .{ .extension = .pgcrypto, .name = "pgp_pub_decrypt_bytea", .f = null },
    .{ .extension = .pgcrypto, .name = "pgp_pub_encrypt", .f = null },
    .{ .extension = .pgcrypto, .name = "pgp_pub_encrypt_bytea", .f = null },
    .{ .extension = .pgcrypto, .name = "pgp_sym_decrypt", .f = null },
    .{ .extension = .pgcrypto, .name = "pgp_sym_decrypt_bytea", .f = null },
    .{ .extension = .pgcrypto, .name = "pgp_sym_encrypt", .f = null },
    .{ .extension = .pgcrypto, .name = "pgp_sym_encrypt_bytea", .f = null },
    // uuid-ossp 1.1.
    .{ .extension = .uuid_ossp, .name = "uuid_nil", .f = .uuid_nil, .result = UUID },
    .{ .extension = .uuid_ossp, .name = "uuid_ns_dns", .f = .uuid_ns_dns, .result = UUID },
    .{ .extension = .uuid_ossp, .name = "uuid_ns_url", .f = .uuid_ns_url, .result = UUID },
    .{ .extension = .uuid_ossp, .name = "uuid_ns_oid", .f = .uuid_ns_oid, .result = UUID },
    .{ .extension = .uuid_ossp, .name = "uuid_ns_x500", .f = .uuid_ns_x500, .result = UUID },
    .{ .extension = .uuid_ossp, .name = "uuid_generate_v1", .f = .uuid_generate_v1, .result = UUID, .volatility = 'v' },
    .{ .extension = .uuid_ossp, .name = "uuid_generate_v1mc", .f = .uuid_generate_v1mc, .result = UUID, .volatility = 'v' },
    .{ .extension = .uuid_ossp, .name = "uuid_generate_v3", .f = .uuid_generate_v3, .args = &.{ UUID, TEXT }, .result = UUID },
    .{ .extension = .uuid_ossp, .name = "uuid_generate_v4", .f = .uuid_generate_v4, .result = UUID, .volatility = 'v' },
    .{ .extension = .uuid_ossp, .name = "uuid_generate_v5", .f = .uuid_generate_v5, .args = &.{ UUID, TEXT }, .result = UUID },
    // pg_trgm 1.6.
    .{ .extension = .pg_trgm, .name = "similarity", .f = .similarity, .args = &.{ TEXT, TEXT }, .result = FLOAT4 },
    .{ .extension = .pg_trgm, .name = "show_trgm", .f = .show_trgm, .args = &.{TEXT}, .result = TEXT_ARRAY },
    .{ .extension = .pg_trgm, .name = "show_limit", .f = .show_limit, .result = FLOAT4, .volatility = 's' },
    .{ .extension = .pg_trgm, .name = "set_limit", .f = .set_limit, .args = &.{FLOAT4}, .result = FLOAT4, .volatility = 'v' },
    .{ .extension = .pg_trgm, .name = "similarity_op", .f = .similarity_op, .args = &.{ TEXT, TEXT }, .result = BOOL, .volatility = 's' },
    .{ .extension = .pg_trgm, .name = "similarity_dist", .f = .similarity_dist, .args = &.{ TEXT, TEXT }, .result = FLOAT4 },
    .{ .extension = .pg_trgm, .name = "word_similarity", .f = null },
    .{ .extension = .pg_trgm, .name = "strict_word_similarity", .f = null },
    .{ .extension = .pg_trgm, .name = "word_similarity_op", .f = null },
    .{ .extension = .pg_trgm, .name = "strict_word_similarity_op", .f = null },
    .{ .extension = .pg_trgm, .name = "word_similarity_dist_op", .f = null },
    .{ .extension = .pg_trgm, .name = "strict_word_similarity_dist_op", .f = null },
};

/// The first function entry of `name` (null: no extension has it).
pub fn functionNamed(name: []const u8) ?*const Function {
    for (&functions) |*entry| if (types.same(entry.name, name)) return entry;
    return null;
}

/// pg_proc OID of function entry `index` of an extension installed at
/// `extension_oid`.
pub fn functionOid(extension_oid: u32, index: usize) u32 {
    return extension_oid + 1 + @as(u32, @intCast(index));
}

/// The first function of `extension` that `text` (a stored expression)
/// calls: a name followed by `(`, outside quotes. Stored definitions
/// depend on it as pg_depend would record (DROP EXTENSION's check).
pub fn calledIn(extension: Extension, text: []const u8) ?[]const u8 {
    var at: usize = 0;
    var quote: u8 = 0;
    while (at < text.len) : (at += 1) {
        const c = text[at];
        if (quote != 0) {
            if (c == quote) quote = 0;
            continue;
        }
        if (c == 0x27 or c == '"') {
            quote = c;
            continue;
        }
        if (!(std.ascii.isAlphabetic(c) or c == '_')) continue;
        if (at > 0 and (std.ascii.isAlphanumeric(text[at - 1]) or text[at - 1] == '_' or text[at - 1] == '$')) continue;
        var end = at;
        while (end < text.len and (std.ascii.isAlphanumeric(text[end]) or text[end] == '_')) end += 1;
        var next = end;
        while (next < text.len and (text[next] == ' ' or text[next] == '\n' or text[next] == '\t')) next += 1;
        if (next < text.len and text[next] == '(') {
            for (functions) |entry| if (entry.extension == extension and types.keyword(text[at..end], entry.name)) return entry.name;
        }
        at = end - 1;
    }
    return null;
}
