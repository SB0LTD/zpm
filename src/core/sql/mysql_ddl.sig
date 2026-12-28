//! MySQL's data definition as PostgreSQL text (dialect-only;
//! docs/SQL_MYSQL_DIALECT.md): types PostgreSQL has no equal of are domains
//! of schema `ramsql_mysql` named as MySQL writes them, `_ci` collations are
//! collation objects there, keys over case-insensitive strings index
//! `lower(...)`. A definition may need several engine statements; they run
//! in one transaction.
const std = @import("std");
const types = @import("types.sig");
const model = @import("mysql_types.sig");
const translate = @import("mysql_translate.sig");
const functions = @import("mysql_functions.sig");

const Translator = translate.Translator;
const Name = Translator.Name;
const TableName = Translator.TableName;
const Error = types.Error;
const eql = std.ascii.eqlIgnoreCase;

pub const definition_capacity = 256;
/// Longest text of a domain's CHECK.
const check_bytes = 1000;

pub const Collate = enum(u8) { default, insensitive, binary };

/// A column definition, read before anything is emitted.
pub const Definition = struct {
    name: Name = .{},
    /// CHANGE's old name.
    old: Name = .{},
    /// Token after the column's name (its type).
    at: u32 = 0,
    /// Token after the whole definition.
    end: u32 = 0,
    /// PostgreSQL type, or the domain's base.
    base: [48]u8 = undefined,
    base_len: u8 = 0,
    /// Domain name ("": the base itself).
    domain: [64]u8 = undefined,
    domain_len: u8 = 0,
    /// CHECK of the domain, `VALUE` for the value; labels are at `labels`.
    check: Check = .none,
    low: i64 = 0,
    high: u64 = 0,
    /// Token of the first ENUM / SET label.
    labels: u32 = 0,
    ty: model.Ty = .{},
    length: u32 = 0,
    precision: u8 = 0,
    unsigned_big: bool = false,
    string: bool = false,
    collation: [64]u8 = undefined,
    collation_len: u8 = 0,
    not_null: bool = false,
    /// NULL written out.
    nullable: bool = false,
    auto_increment: bool = false,
    primary: bool = false,
    unique: bool = false,
    /// Part of a key or a foreign key.
    keyed: bool = false,
    on_update: bool = false,
    /// Token ranges.
    default_first: u32 = 0,
    default_last: u32 = 0,
    generated_first: u32 = 0,
    generated_last: u32 = 0,
    comment: u32 = 0,
    references: u32 = 0,
    checks: [4][2]u32 = undefined,
    check_count: u8 = 0,
    moved: bool = false,

    const Check = enum(u8) { none, range, not_negative, octets, labels, members, year };

    fn setBase(self: *Definition, text: []const u8) void {
        @memcpy(self.base[0..text.len], text);
        self.base_len = @intCast(text.len);
    }

    fn setDomain(self: *Definition, text: []const u8) void {
        @memcpy(self.domain[0..text.len], text);
        self.domain_len = @intCast(text.len);
    }

    fn column(self: *const Definition) model.Column {
        return .{
            .name = self.name.slice(),
            .ty = self.ty,
            .not_null = self.not_null or self.primary,
            .primary = self.primary,
            .auto_increment = self.auto_increment,
            .generated = self.generated_first != 0,
            .has_default = self.default_first != 0,
            .length = self.length,
            .domain = self.domain[0..self.domain_len],
            .precision = self.precision,
            .on_update = self.on_update,
        };
    }
};

/// Reads one statement of this file; false when it is none.
pub fn statement(self: *Translator) Error!bool {
    if (self.takeWord("CREATE")) {
        try create(self);
    } else if (self.takeWord("ALTER")) {
        if (self.isWord("DATABASE") or self.isWord("SCHEMA")) {
            // Only its default character set can change: utf8mb4 stays.
            self.kind = .done;
            self.session.warn(1105, true, "the database's default character set stays utf8mb4");
            return true;
        }
        _ = self.takeWord("ONLINE");
        try self.expectWord("TABLE");
        try alter(self);
    } else if (self.takeWord("DROP")) {
        try drop(self);
    } else if (self.takeWord("RENAME")) {
        try self.expectWord("TABLE");
        while (true) {
            var from: TableName = .{};
            try self.takeTable(&from);
            const slot = from.slot orelse return self.noTable(&from);
            try self.expectWord("TO");
            try rename(self, &from, slot);
            if (!self.takeSymbol(.comma)) break;
        }
        try self.expectEnd();
        self.kind = .definition;
    } else if (self.takeWord("TRUNCATE")) {
        _ = self.takeWord("TABLE");
        var name: TableName = .{};
        try self.takeTable(&name);
        if (name.slot == null) return self.noTable(&name);
        try self.expectEnd();
        try self.put("TRUNCATE TABLE ");
        try self.putTable(&name);
        try self.put(" RESTART IDENTITY");
        try self.endStep(.main);
        self.kind = .definition;
    } else return false;
    return true;
}

fn create(self: *Translator) Error!void {
    var replace = false;
    if (self.takeWords("OR", "REPLACE")) replace = true;
    // ALGORITHM = x, DEFINER = a@b, SQL SECURITY x stand before VIEW.
    while (true) {
        if (self.takeWord("ALGORITHM")) {
            try self.expectSymbol(.eq);
            self.at += 1;
        } else if (self.takeWord("DEFINER")) {
            try self.expectSymbol(.eq);
            self.at += 1;
            while (self.token().kind == .user_variable) self.at += 1;
            if (self.takeSymbol(.lparen)) try self.expectSymbol(.rparen);
        } else if (self.takeWords("SQL", "SECURITY")) {
            self.at += 1;
        } else break;
    }
    if (self.takeWord("VIEW")) return createView(self, replace);
    if (self.takeWord("DATABASE") or self.takeWord("SCHEMA")) {
        const quiet = try ifNotExists(self);
        var name: Name = .{};
        try self.takeName(&name);
        if (self.catalog.schema_exists(self.catalog.ptr, self.schemaOf(name.slice())) or eql(name.slice(), "information_schema")) {
            if (!quiet) return self.fail(error.DuplicateSchema, "Can't create database '{s}'; database exists", .{name.slice()});
            self.session.warn(1007, true, "Can't create database; database exists");
            self.kind = .done;
            return;
        }
        // (DEFAULT CHARACTER SET / COLLATE: the character set is utf8mb4)
        while (!self.atEnd()) self.at += 1;
        try self.put("CREATE SCHEMA ");
        try self.putName(name.slice());
        try self.endStep(.main);
        self.kind = .definition;
        return;
    }
    const temporary = self.takeWord("TEMPORARY");
    if (self.takeWord("TABLE")) return createTable(self, temporary);
    var unique = false;
    if (self.takeWord("UNIQUE")) unique = true else if (self.isWord("FULLTEXT") or self.isWord("SPATIAL")) return self.unsupported("FULLTEXT or SPATIAL index");
    if (self.takeWord("INDEX")) {
        var name: Name = .{};
        try self.takeName(&name);
        try indexType(self);
        try self.expectWord("ON");
        var table: TableName = .{};
        try self.takeTable(&table);
        self.target = table.slot orelse return self.noTable(&table);
        const open = self.at;
        try widenKeys(self, &table, open);
        self.at = open;
        try index(self, &table, name.slice(), unique, false);
        try indexOptions(self);
        while (self.takeWord("ALGORITHM") or self.takeWord("LOCK")) {
            _ = self.takeSymbol(.eq);
            self.at += 1;
        }
        try self.expectEnd();
        self.kind = .definition;
        return;
    }
    if (self.isWord("TRIGGER") or self.isWord("PROCEDURE") or self.isWord("FUNCTION") or self.isWord("EVENT")) return self.unsupported("CREATE TRIGGER, PROCEDURE, FUNCTION or EVENT");
    if (self.isWord("USER") or self.isWord("ROLE")) return self.unsupported("CREATE USER (create roles through the PostgreSQL listener)");
    return self.syntax();
}

fn ifNotExists(self: *Translator) Error!bool {
    if (!self.takeWord("IF")) return false;
    try self.expectWord("NOT");
    try self.expectWord("EXISTS");
    return true;
}

fn ifExists(self: *Translator) Error!bool {
    if (!self.takeWord("IF")) return false;
    try self.expectWord("EXISTS");
    return true;
}

fn createView(self: *Translator, replace: bool) Error!void {
    var name: TableName = .{};
    try self.takeTable(&name);
    try self.put(if (replace) "CREATE OR REPLACE VIEW " else "CREATE VIEW ");
    try self.putTable(&name);
    if (self.takeSymbol(.lparen)) {
        try self.put(" (");
        while (true) {
            var column: Name = .{};
            try self.takeName(&column);
            try self.putName(column.slice());
            if (!self.takeSymbol(.comma)) break;
            try self.put(", ");
        }
        try self.expectSymbol(.rparen);
        try self.put(")");
    }
    try self.expectWord("AS");
    try self.put(" AS ");
    // The engine keeps a view's text: no host function can be in it.
    self.stored = true;
    defer self.stored = false;
    try self.query(false);
    if (self.isWord("WITH")) return self.unsupported("WITH CHECK OPTION");
    try self.expectEnd();
    try self.endStep(.main);
    self.kind = .definition;
}

fn drop(self: *Translator) Error!void {
    self.kind = .definition;
    if (self.takeWord("DATABASE") or self.takeWord("SCHEMA")) {
        const quiet = try ifExists(self);
        var name: Name = .{};
        try self.takeName(&name);
        try self.expectEnd();
        const schema = self.schemaOf(name.slice());
        if (std.mem.eql(u8, schema, "public") or eql(schema, "information_schema") or eql(schema, model.layer_schema) or std.ascii.startsWithIgnoreCase(schema, "pg_"))
            return self.fail(error.InsufficientPrivilege, "Access denied: database '{s}' cannot be dropped", .{name.slice()});
        if (!self.catalog.schema_exists(self.catalog.ptr, schema)) {
            if (!quiet) return self.fail(error.UndefinedSchema, "Can't drop database '{s}'; database doesn't exist", .{name.slice()});
            self.session.warn(1008, true, "Can't drop database; database doesn't exist");
            self.kind = .done;
            return;
        }
        // Tables of other databases may reference this one's.
        if (checksKeys(self)) {
            var found: model.Reference = .{};
            if (self.catalog.referencing(self.catalog.ptr, null, schema, 0, &found))
                return self.fail(error.DependentObjects, "Cannot drop table '{s}' referenced by a foreign key constraint '{s}' on table '{s}'.", .{ found.key.other, found.key.name, self.catalog.table_name(self.catalog.ptr, found.table) });
        } else {
            var locked: usize = 0;
            try lockReferences(self, null, schema, &locked);
            if (locked != 0) {
                try self.put(" IN ACCESS EXCLUSIVE MODE");
                try self.endStep(.side);
            }
            try keepReferences(self, null, schema);
        }
        try self.put("DROP SCHEMA ");
        try self.putName(schema);
        try self.put(" CASCADE");
        return self.endStep(.main);
    }
    if (self.takeWord("INDEX")) {
        var name: Name = .{};
        try self.takeName(&name);
        try self.expectWord("ON");
        var table: TableName = .{};
        try self.takeTable(&table);
        const slot = table.slot orelse return self.noTable(&table);
        while (!self.atEnd()) self.at += 1;
        return dropIndex(self, &table, slot, name.slice());
    }
    if (self.takeWord("TEMPORARY")) self.kind = .statement;
    const view = self.takeWord("VIEW");
    if (!view and !self.takeWord("TABLE") and !self.takeWord("TABLES")) {
        if (self.isWord("USER") or self.isWord("TRIGGER") or self.isWord("PROCEDURE") or self.isWord("FUNCTION") or self.isWord("EVENT")) return self.unsupported("DROP of users and routines");
        return self.syntax();
    }
    const quiet = try ifExists(self);
    if (!view and !checksKeys(self)) {
        // foreign_key_checks = 0: a referenced table goes, and the foreign
        // keys that point at it wait for the next one of its name.
        const first = self.at;
        var locked: usize = 0;
        for ([_]bool{ true, false }) |lock| {
            self.at = first;
            while (true) {
                var name: TableName = .{};
                try self.takeTable(&name);
                if (name.slot) |slot| if (!name.temporary) {
                    if (lock) {
                        const before = locked;
                        try lockReferences(self, slot, "", &locked);
                        if (locked != before) {
                            try self.put(", ");
                            try self.putTable(&name);
                        }
                    } else try keepReferences(self, slot, "");
                };
                if (!self.takeSymbol(.comma)) break;
            }
            if (locked == 0) break;
            if (!lock) continue;
            try self.put(" IN ACCESS EXCLUSIVE MODE");
            try self.endStep(.side);
        }
        self.at = first;
    }
    var count: usize = 0;
    while (true) {
        var name: TableName = .{};
        try self.takeTable(&name);
        if (name.slot == null) {
            if (!quiet) return self.fail(error.TableNotFound, "Unknown table '{s}.{s}'", .{ if (name.database.len == 0) (if (self.session.database_len == 0) "ramsql" else self.session.databaseName()) else name.database.slice(), name.name.slice() });
            self.session.warn(1051, true, "Unknown table");
        } else {
            try self.put(if (count != 0) ", " else if (view) "DROP VIEW " else "DROP TABLE ");
            try self.putTable(&name);
            count += 1;
        }
        if (!self.takeSymbol(.comma)) break;
    }
    if (!self.takeWord("CASCADE")) _ = self.takeWord("RESTRICT");
    try self.expectEnd();
    if (count == 0) {
        self.kind = .done;
        return;
    }
    try self.endStep(.main);
}

pub fn checksKeys(self: *const Translator) bool {
    return self.session.integerVariable("foreign_key_checks") != 0;
}

// ---- names of indexes ---------------------------------------------------

/// An index is named `table.index`: MySQL's names are unique in a table,
/// PostgreSQL's in a schema.
fn indexName(self: *Translator, table: []const u8, name: []const u8, out: *Name) Error!void {
    if (table.len + name.len + 1 <= 63) {
        const text = std.fmt.bufPrint(&out.bytes, "{s}.{s}", .{ table, name }) catch unreachable;
        out.len = text.len;
        return;
    }
    if (name.len > 52) return self.fail(error.NameCapacity, "Identifier name '{s}' is too long (maximum 52 bytes for a key)", .{name});
    const hash: u32 = @truncate(std.hash.Wyhash.hash(0, table));
    const text = std.fmt.bufPrint(&out.bytes, "#{x:0>8}.{s}", .{ hash, name }) catch unreachable;
    out.len = text.len;
}

/// The catalog's index of a table by its MySQL name.
fn findIndex(self: *Translator, table: []const u8, slot: u32, name: []const u8, out: *model.Index) Error!bool {
    var full: Name = .{};
    try indexName(self, table, name, &full);
    for ([_][]const u8{ full.slice(), name }) |wanted| {
        var position: usize = 0;
        while (self.catalog.index(self.catalog.ptr, slot, position, out)) : (position += 1) {
            if (eql(out.name, wanted)) return true;
        }
    }
    return false;
}

/// The engine's name of a foreign key or CHECK by its MySQL name. A key of
/// the same table may have the same name: they are told apart by kind.
fn findConstraint(self: *Translator, slot: u32, name: []const u8, references: bool, checks: bool) ?[]const u8 {
    var position: usize = 0;
    while (true) : (position += 1) {
        var key: model.Key = .{};
        if (!self.catalog.key(self.catalog.ptr, slot, position, &key)) return null;
        const wanted = (references and key.kind == .foreign) or (checks and key.kind == .check);
        if (wanted and eql(key.name, name)) return key.name;
    }
}

fn dropIndex(self: *Translator, table: *const TableName, slot: u32, name: []const u8) Error!void {
    var found: model.Index = .{};
    if (eql(name, "PRIMARY")) return dropPrimary(self, table, slot);
    if (!try findIndex(self, table.name.slice(), slot, name, &found)) return self.fail(error.UndefinedObject, "Can't DROP '{s}'; check that column/key exists", .{name});
    if (found.constraint) {
        try self.put("ALTER TABLE ");
        try self.putTable(table);
        try self.put(" DROP CONSTRAINT ");
        try self.putName(found.name);
    } else {
        try self.put("DROP INDEX ");
        try self.putName(self.catalog.schema(self.catalog.ptr, slot));
        try self.put(".");
        try self.putName(found.name);
    }
    try self.endStep(.main);
}

fn dropPrimary(self: *Translator, table: *const TableName, slot: u32) Error!void {
    var found: model.Index = .{};
    var position: usize = 0;
    var any = false;
    while (self.catalog.index(self.catalog.ptr, slot, position, &found)) : (position += 1) {
        if (!found.primary) continue;
        try self.put("ALTER TABLE ");
        try self.putTable(table);
        try self.put(" DROP CONSTRAINT ");
        try self.putName(found.name);
        try self.endStep(.main);
        any = true;
    }
    if (!any) return self.fail(error.UndefinedObject, "Can't DROP 'PRIMARY'; check that column/key exists", .{});
    // Its case-insensitive companion.
    if (try findIndex(self, table.name.slice(), slot, "PRIMARY", &found)) {
        try self.put("DROP INDEX ");
        try self.putName(self.catalog.schema(self.catalog.ptr, slot));
        try self.put(".");
        try self.putName(found.name);
        try self.endStep(.side);
    }
}

/// `ALTER TABLE from RENAME TO <name at the token>` with its indexes.
fn rename(self: *Translator, from: *const TableName, slot: u32) Error!void {
    var to: TableName = .{};
    try self.takeTable(&to);
    if (to.slot != null) return self.fail(error.TableExists, "Table '{s}' already exists", .{to.name.slice()});
    if (!from.temporary) try lockWaiting(self, &to);
    const old_schema = self.catalog.schema(self.catalog.ptr, slot);
    const new_schema = self.schemaOf(to.database.slice());
    if (!from.temporary and !std.mem.eql(u8, old_schema, new_schema)) {
        try self.put("ALTER TABLE ");
        try self.putTable(from);
        try self.put(" SET SCHEMA ");
        try self.putName(new_schema);
        try self.endStep(.side);
    }
    const schema = if (from.temporary) "pg_temp" else new_schema;
    if (!std.mem.eql(u8, from.name.slice(), to.name.slice())) {
        try self.put("ALTER TABLE ");
        try self.putQualified(schema, from.name.slice());
        try self.put(" RENAME TO ");
        try self.putName(to.name.slice());
        try self.endStep(.main);
        var found: model.Index = .{};
        var position: usize = 0;
        while (self.catalog.index(self.catalog.ptr, slot, position, &found)) : (position += 1) {
            const dot = std.mem.indexOfScalar(u8, found.name, '.') orelse continue;
            var next: Name = .{};
            try indexName(self, to.name.slice(), found.name[dot + 1 ..], &next);
            try self.put("ALTER INDEX ");
            try self.putQualified(schema, found.name);
            try self.put(" RENAME TO ");
            try self.putName(next.slice());
            try self.endStep(.side);
        }
        // The AUTO_INCREMENT sequence follows, so its old name is free.
        for (0..self.catalog.columns(self.catalog.ptr, slot)) |place| {
            var column: model.Column = .{};
            self.catalog.column(self.catalog.ptr, slot, place, &column);
            if (!column.auto_increment) continue;
            if (from.name.len + column.name.len + 5 > 63 or to.name.len + column.name.len + 5 > 63) continue;
            var buffer: [64]u8 = undefined;
            const sequence = std.fmt.bufPrint(&buffer, "{s}_{s}_seq", .{ from.name.slice(), column.name }) catch unreachable;
            if (!self.catalog.sequence_exists(self.catalog.ptr, new_schema, sequence)) continue;
            try self.put("ALTER SEQUENCE ");
            try self.putQualified(schema, sequence);
            try self.put(" RENAME TO ");
            const renamed = std.fmt.bufPrint(&buffer, "{s}_{s}_seq", .{ to.name.slice(), column.name }) catch unreachable;
            try self.putName(renamed);
            try self.endStep(.side);
        }
    }
    if (!from.temporary) try resolveWaiting(self, &to, slot);
}

// ---- column definitions -------------------------------------------------

fn modifier(self: *Translator, second: *?u32) Error!?u32 {
    if (!self.takeSymbol(.lparen)) return null;
    if (self.token().kind != .number) return self.syntax();
    const first = std.fmt.parseInt(u32, self.text(self.at), 10) catch return self.syntax();
    self.at += 1;
    if (self.takeSymbol(.comma)) {
        if (self.token().kind != .number) return self.syntax();
        second.* = std.fmt.parseInt(u32, self.text(self.at), 10) catch return self.syntax();
        self.at += 1;
    }
    try self.expectSymbol(.rparen);
    return first;
}

fn unsignedWord(self: *Translator) bool {
    var unsigned = false;
    while (true) {
        if (self.takeWord("UNSIGNED")) unsigned = true else if (self.takeWord("ZEROFILL")) unsigned = true else if (!self.takeWord("SIGNED")) return unsigned;
    }
}

const Integer = struct { word: []const u8, name: []const u8, base: []const u8, low: i64, high: u64, unsigned_base: []const u8, unsigned_high: u64, domain: bool };
const integers = [_]Integer{
    .{ .word = "TINYINT", .name = "tinyint", .base = "smallint", .low = -128, .high = 127, .unsigned_base = "smallint", .unsigned_high = 255, .domain = true },
    .{ .word = "SMALLINT", .name = "smallint", .base = "smallint", .low = 0, .high = 0, .unsigned_base = "integer", .unsigned_high = 65535, .domain = false },
    .{ .word = "MEDIUMINT", .name = "mediumint", .base = "integer", .low = -8388608, .high = 8388607, .unsigned_base = "integer", .unsigned_high = 16777215, .domain = true },
    .{ .word = "INT", .name = "int", .base = "integer", .low = 0, .high = 0, .unsigned_base = "bigint", .unsigned_high = 4294967295, .domain = false },
    .{ .word = "INTEGER", .name = "int", .base = "integer", .low = 0, .high = 0, .unsigned_base = "bigint", .unsigned_high = 4294967295, .domain = false },
    .{ .word = "BIGINT", .name = "bigint", .base = "bigint", .low = 0, .high = 0, .unsigned_base = "bigint", .unsigned_high = 0, .domain = false },
};

fn setFormat(buffer: []u8, len: *u8, comptime format: []const u8, args: anytype) void {
    const text = std.fmt.bufPrint(buffer, format, args) catch buffer[0..0];
    len.* = @intCast(text.len);
}

fn range(definition: *Definition, low: i64, high: u64) void {
    definition.check = .range;
    definition.low = low;
    definition.high = high;
}

/// Reads a type; the token after it is next.
fn typeOf(self: *Translator, out: *Definition) Error!void {
    var second: ?u32 = null;
    for (&integers) |*entry| {
        if (!self.takeWord(entry.word)) continue;
        const width = try modifier(self, &second);
        const unsigned = unsignedWord(self);
        out.ty = .{ .class = .integer, .wide = std.mem.eql(u8, if (unsigned) entry.unsigned_base else entry.base, "bigint") };
        if (!unsigned) {
            out.setBase(entry.base);
            if (!entry.domain) return;
            out.setDomain(if (width != null and width.? == 1 and entry.low == -128) "tinyint(1)" else entry.name);
            range(out, entry.low, entry.high);
            return;
        }
        out.setBase(entry.unsigned_base);
        setFormat(&out.domain, &out.domain_len, "{s} unsigned", .{entry.name});
        if (entry.unsigned_high == 0) {
            out.unsigned_big = true;
            out.check = .not_negative;
        } else range(out, 0, entry.unsigned_high);
        return;
    }
    if (self.takeWord("BOOL") or self.takeWord("BOOLEAN")) {
        out.ty = .{ .class = .integer };
        out.setBase("smallint");
        out.setDomain("tinyint(1)");
        range(out, -128, 127);
        return;
    }
    if (self.takeWord("SERIAL")) {
        out.ty = .{ .class = .integer, .wide = true };
        out.setBase("bigint");
        out.setDomain("bigint unsigned");
        out.check = .not_negative;
        out.unsigned_big = true;
        out.not_null = true;
        out.auto_increment = true;
        out.unique = true;
        return;
    }
    if (self.takeWord("DECIMAL") or self.takeWord("NUMERIC") or self.takeWord("DEC") or self.takeWord("FIXED")) {
        const precision = try modifier(self, &second) orelse 10;
        const scale = second orelse 0;
        if (precision == 0 or precision > 65 or scale > 30 or scale > precision) return self.fail(error.InvalidParameterValue, "Too-big precision or scale specified for '{s}'", .{out.name.slice()});
        out.ty = .{ .class = .decimal, .scale = @intCast(scale) };
        setFormat(&out.base, &out.base_len, "numeric({d},{d})", .{ precision, scale });
        if (unsignedWord(self)) {
            setFormat(&out.domain, &out.domain_len, "decimal({d},{d}) unsigned", .{ precision, scale });
            out.check = .not_negative;
        }
        return;
    }
    const float = self.isWord("FLOAT");
    if (float or self.isWord("DOUBLE") or self.isWord("REAL")) {
        self.at += 1;
        _ = self.takeWord("PRECISION");
        const bits = try modifier(self, &second);
        const double = !float or (second == null and bits != null and bits.? > 24);
        out.ty = .{ .class = .float };
        out.setBase(if (double) "double precision" else "real");
        if (unsignedWord(self)) {
            out.setDomain(if (double) "double unsigned" else "float unsigned");
            out.check = .not_negative;
        }
        return;
    }
    if (self.takeWord("BIT")) {
        const bits = try modifier(self, &second) orelse 1;
        if (bits == 0 or bits > 64) return self.fail(error.InvalidParameterValue, "Display width out of range for column '{s}' (max = 64)", .{out.name.slice()});
        if (bits == 64) return self.unsupported("BIT(64) (the widest here is BIT(63))");
        out.ty = .{ .class = .integer, .wide = true };
        out.setBase("bigint");
        setFormat(&out.domain, &out.domain_len, "bit({d})", .{bits});
        range(out, 0, (@as(u64, 1) << @intCast(bits)) - 1);
        return;
    }
    if (self.takeWord("YEAR")) {
        _ = try modifier(self, &second);
        out.ty = .{ .class = .integer };
        out.setBase("smallint");
        out.setDomain("year");
        out.check = .year;
        return;
    }
    if (self.takeWord("DATE")) {
        out.ty = .{ .class = .date };
        out.setBase("date");
        return;
    }
    const stamp = self.isWord("TIMESTAMP");
    if (stamp or self.isWord("DATETIME") or self.isWord("TIME")) {
        const time = self.isWord("TIME");
        self.at += 1;
        const digits = try modifier(self, &second) orelse 0;
        if (digits > 6) return self.fail(error.InvalidParameterValue, "Too-big precision {d} specified for '{s}'. Maximum is 6", .{ digits, out.name.slice() });
        out.precision = @intCast(digits);
        out.ty = .{ .class = if (time) .time else if (stamp) .timestamp else .datetime, .scale = @intCast(digits) };
        setFormat(&out.base, &out.base_len, "{s}({d}){s}", .{ if (time) "time" else "timestamp", digits, if (stamp) " with time zone" else "" });
        return;
    }
    const national = self.takeWord("NATIONAL");
    if (self.isWord("CHAR") or self.isWord("CHARACTER") or self.isWord("NCHAR") or self.isWord("VARCHAR") or self.isWord("NVARCHAR") or self.isWord("VARCHARACTER")) {
        var varying = self.isWord("VARCHAR") or self.isWord("NVARCHAR") or self.isWord("VARCHARACTER");
        self.at += 1;
        varying = self.takeWord("VARYING") or varying;
        const length = try modifier(self, &second) orelse if (varying) return self.syntax() else 1;
        if (length > (if (varying) @as(u32, 16383) else 255)) return self.fail(error.InvalidParameterValue, "Column length too big for column '{s}' (max = {d}); use BLOB or TEXT instead", .{ out.name.slice(), if (varying) @as(u32, 16383) else 255 });
        out.string = true;
        out.length = length;
        if (length == 0) {
            // PostgreSQL has no varchar(0).
            out.setBase("text");
            out.setDomain(if (varying) "varchar(0)" else "char(0)");
            range(out, 0, 0);
            out.check = .octets;
            return;
        }
        setFormat(&out.base, &out.base_len, "varchar({d})", .{length});
        if (!varying) setFormat(&out.domain, &out.domain_len, "char({d})", .{length});
        return;
    }
    if (national) return self.syntax();
    const texts = [_]struct { word: []const u8, name: []const u8, limit: u64 }{
        .{ .word = "TINYTEXT", .name = "tinytext", .limit = 255 },
        .{ .word = "TEXT", .name = "", .limit = 0 },
        .{ .word = "MEDIUMTEXT", .name = "mediumtext", .limit = 0 },
        .{ .word = "LONGTEXT", .name = "longtext", .limit = 0 },
    };
    for (&texts) |*entry| {
        if (!self.takeWord(entry.word)) continue;
        _ = try modifier(self, &second);
        out.string = true;
        out.setBase("text");
        out.setDomain(entry.name);
        if (entry.limit != 0) {
            out.check = .octets;
            out.high = entry.limit;
        }
        return;
    }
    const blobs = [_]struct { word: []const u8, name: []const u8, limit: u64 }{
        .{ .word = "TINYBLOB", .name = "tinyblob", .limit = 255 },
        .{ .word = "BLOB", .name = "", .limit = 0 },
        .{ .word = "MEDIUMBLOB", .name = "mediumblob", .limit = 0 },
        .{ .word = "LONGBLOB", .name = "longblob", .limit = 0 },
    };
    for (&blobs) |*entry| {
        if (!self.takeWord(entry.word)) continue;
        _ = try modifier(self, &second);
        out.ty = .{ .class = .binary };
        out.setBase("bytea");
        out.setDomain(entry.name);
        if (entry.limit != 0) {
            out.check = .octets;
            out.high = entry.limit;
        }
        return;
    }
    if (self.isWord("BINARY") or self.isWord("VARBINARY")) {
        const varying = self.isWord("VARBINARY");
        self.at += 1;
        const length = try modifier(self, &second) orelse if (varying) return self.syntax() else 1;
        out.ty = .{ .class = .binary };
        out.setBase("bytea");
        setFormat(&out.domain, &out.domain_len, "{s}({d})", .{ if (varying) "varbinary" else "binary", length });
        out.check = .octets;
        out.high = length;
        return;
    }
    if (self.isWord("ENUM") or self.isWord("SET")) {
        const set = self.isWord("SET");
        self.at += 1;
        try self.expectSymbol(.lparen);
        out.labels = @intCast(self.at);
        out.ty = .{ .class = if (set) .set else .enumeration, .collation = .insensitive };
        out.setBase("text");
        out.check = if (set) .members else .labels;
        try labelsDomain(self, out, set);
        return;
    }
    if (self.takeWord("JSON")) {
        out.ty = .{ .class = .json };
        out.setBase("jsonb");
        return;
    }
    if (self.isWord("GEOMETRY") or self.isWord("POINT") or self.isWord("LINESTRING") or self.isWord("POLYGON") or self.isWord("VECTOR")) return self.unsupported("spatial or VECTOR type");
    return self.syntax();
}

/// Reads the labels to their parenthesis and names the domain:
/// `enum('a','b')`, or `enum#<hash>` past 63 bytes.
fn labelsDomain(self: *Translator, out: *Definition, set: bool) Error!void {
    const start = self.len;
    try self.put(if (set) "set(" else "enum(");
    var count: usize = 0;
    while (true) : (count += 1) {
        if (self.token().kind != .string) return self.syntax();
        const label = try self.stringAt(self.at);
        if (set and std.mem.indexOfScalar(u8, label, ',') != null) return self.fail(error.InvalidParameterValue, "Illegal set value found during parsing", .{});
        if (count != 0) try self.put(",");
        try self.putString(std.mem.trimEnd(u8, label, " "));
        self.at += 1;
        if (!self.takeSymbol(.comma)) break;
    }
    try self.expectSymbol(.rparen);
    try self.put(")");
    const text = self.out[start..self.len];
    if (text.len > check_bytes - 80) return self.fail(error.ProgramLimitExceeded, "the labels of column '{s}' are too long (maximum {d} bytes)", .{ out.name.slice(), check_bytes - 80 });
    if (set and count >= 64) return self.fail(error.ProgramLimitExceeded, "Too many strings for column {s} and SET", .{out.name.slice()});
    // (a '#' marks the short form and the variants)
    if (text.len <= 63 and std.mem.indexOfScalar(u8, text, '#') == null) {
        out.setDomain(text);
    } else setFormat(&out.domain, &out.domain_len, "{s}#{x:0>16}", .{ if (set) "set" else "enum", std.hash.Wyhash.hash(0, text) });
    self.len = start;
}

/// Tokens of one expression: up to a comma, the closing parenthesis or a
/// word that starts another column attribute.
fn defaultEnd(self: *Translator, first: usize) Error!usize {
    if (self.symbolAt(first, .lparen)) return self.closing(first);
    var at = first;
    if (self.symbolAt(at, .minus) or self.symbolAt(at, .plus)) at += 1;
    // Introducer or typed literal: two tokens.
    if (self.tokens[at].kind == .word and (self.tokens[at + 1].kind == .string or self.tokens[at + 1].kind == .bits or self.tokens[at + 1].kind == .hex) and !self.wordAt(at, "NULL") and !self.wordAt(at, "TRUE") and !self.wordAt(at, "FALSE")) return at + 2;
    if (self.tokens[at].kind == .word and self.symbolAt(at + 1, .lparen)) return self.closing(at + 1);
    return at + 1;
}

/// Reads a definition after its name.
fn define(self: *Translator, out: *Definition) Error!void {
    out.at = @intCast(self.at);
    try typeOf(self, out);
    if (out.string) out.ty = .{ .class = .string, .collation = .insensitive };
    var binary = false;
    while (true) {
        if (self.takeWord("NOT")) {
            try self.expectWord("NULL");
            out.not_null = true;
        } else if (self.takeWord("NULL")) {
            out.nullable = true;
        } else if (self.takeWord("DEFAULT")) {
            out.default_first = @intCast(self.at);
            self.at = try defaultEnd(self, self.at);
            out.default_last = @intCast(self.at);
        } else if (self.takeWords("ON", "UPDATE")) {
            self.at = try defaultEnd(self, self.at);
            if (out.ty.class != .datetime and out.ty.class != .timestamp) return self.fail(error.InvalidColumnDefinition, "Invalid ON UPDATE clause for '{s}' column", .{out.name.slice()});
            out.on_update = true;
            setFormat(&out.domain, &out.domain_len, "{s}({d})#u", .{ if (out.ty.class == .timestamp) "timestamp" else "datetime", out.precision });
            if (out.precision == 0) setFormat(&out.domain, &out.domain_len, "{s}#u", .{if (out.ty.class == .timestamp) "timestamp" else "datetime"});
        } else if (self.takeWord("AUTO_INCREMENT")) {
            out.auto_increment = true;
        } else if (self.takeWord("PRIMARY")) {
            try self.expectWord("KEY");
            out.primary = true;
        } else if (self.takeWord("UNIQUE")) {
            _ = self.takeWord("KEY");
            out.unique = true;
        } else if (self.takeWord("KEY")) {
            out.primary = true;
        } else if (self.takeWord("COMMENT")) {
            if (self.token().kind != .string) return self.syntax();
            out.comment = @intCast(self.at);
            self.at += 1;
        } else if (self.takeWord("COLLATE")) {
            _ = self.takeSymbol(.eq);
            var name: Name = .{};
            try self.nameAt(self.at, &name);
            self.at += 1;
            @memcpy(out.collation[0..name.len], name.slice());
            out.collation_len = @intCast(name.len);
        } else if (self.takeWords("CHARACTER", "SET") or self.takeWord("CHARSET")) {
            _ = self.takeSymbol(.eq);
            var name: Name = .{};
            try self.nameAt(self.at, &name);
            self.at += 1;
            try charset(self, name.slice());
        } else if (self.takeWord("BINARY")) {
            binary = true;
        } else if (self.takeWord("ASCII") or self.takeWord("UNICODE")) {
            // (an old spelling of CHARACTER SET)
        } else if (self.isWord("GENERATED") or self.isWord("AS")) {
            if (self.takeWord("GENERATED")) try self.expectWord("ALWAYS");
            try self.expectWord("AS");
            if (!self.isSymbol(.lparen)) return self.syntax();
            out.generated_first = @intCast(self.at);
            self.at = try self.closing(self.at);
            out.generated_last = @intCast(self.at);
        } else if (self.takeWord("STORED") or self.takeWord("PERSISTENT") or self.takeWord("VIRTUAL")) {
            // Both kinds are kept in the row: the values are the same.
        } else if (self.isWord("REFERENCES")) {
            // MySQL reads an inline REFERENCES and ignores it.
            out.references = @intCast(self.at);
            try skipReference(self);
            self.session.warn(1105, false, "an inline REFERENCES makes no foreign key in MySQL");
        } else if (self.isWord("CHECK") or (self.isWord("CONSTRAINT") and (self.wordAt(self.at + 1, "CHECK") or self.wordAt(self.at + 2, "CHECK")))) {
            if (self.takeWord("CONSTRAINT")) if (!self.isWord("CHECK")) {
                self.at += 1;
            };
            self.at += 1;
            if (out.check_count == out.checks.len) return self.fail(error.ProgramLimitExceeded, "too many CHECKs on one column", .{});
            const first = self.at;
            self.at = try self.closing(self.at);
            const enforced = !self.takeWords("NOT", "ENFORCED");
            _ = self.takeWord("ENFORCED");
            if (enforced) {
                out.checks[out.check_count] = .{ @intCast(first), @intCast(self.at) };
                out.check_count += 1;
            }
        } else if (self.takeWord("COLUMN_FORMAT") or self.takeWord("STORAGE") or self.takeWord("ENGINE_ATTRIBUTE")) {
            _ = self.takeSymbol(.eq);
            self.at += 1;
        } else if (self.takeWord("INVISIBLE")) {
            return self.unsupported("INVISIBLE column");
        } else if (self.takeWord("VISIBLE")) {
            // the default
        } else break;
    }
    if (self.takeWord("FIRST")) {
        out.moved = true;
    } else if (self.takeWord("AFTER")) {
        self.at += 1;
        out.moved = true;
    }
    if (out.string and binary and out.collation_len == 0) {
        const name = "utf8mb4_bin";
        @memcpy(out.collation[0..name.len], name);
        out.collation_len = name.len;
    }
    if (out.string and out.collation_len != 0 and Translator.binaryCollation(out.collation[0..out.collation_len])) out.ty.collation = .binary;
    if (out.auto_increment and out.ty.class != .integer) return self.fail(error.InvalidColumnDefinition, "Incorrect column specifier for column '{s}'", .{out.name.slice()});
    out.keyed = out.keyed or out.primary or out.unique or out.auto_increment;
}

fn skipReference(self: *Translator) Error!void {
    self.at += 1;
    var name: TableName = .{};
    try self.takeTable(&name);
    if (self.isSymbol(.lparen)) self.at = try self.closing(self.at);
    while (true) {
        if (self.takeWord("MATCH")) {
            self.at += 1;
        } else if (self.isWord("ON") and (self.wordAt(self.at + 1, "DELETE") or self.wordAt(self.at + 1, "UPDATE")) and !self.wordAt(self.at + 2, "CURRENT_TIMESTAMP")) {
            self.at += 2;
            // SET NULL, SET DEFAULT, NO ACTION; CASCADE, RESTRICT
            if (!self.takeWord("SET")) _ = self.takeWord("NO");
            self.at += 1;
        } else return;
    }
}

/// Text is UTF-8 whatever the character set says; one that has other
/// bytes for the same text is still loaded as utf8mb4.
fn charset(self: *Translator, name: []const u8) Error!void {
    const known = [_][]const u8{ "utf8mb4", "utf8mb3", "utf8", "latin1", "ascii", "binary", "ucs2", "utf16", "utf32", "cp1251", "cp1252", "latin2", "big5", "gbk", "gb2312", "gb18030", "sjis", "euckr", "ujis", "koi8r", "hebrew", "greek", "tis620" };
    for (&known) |entry| {
        if (!eql(entry, name)) continue;
        if (!std.ascii.startsWithIgnoreCase(name, "utf8") and !eql(name, "ascii") and !eql(name, "binary")) self.session.warn(1105, true, "the text is kept as utf8mb4");
        return;
    }
    return self.fail(error.UndefinedObject, "Unknown character set: '{s}'", .{name});
}

/// Adds a definition to the statement's list.
fn addDefinition(self: *Translator) Error!*Definition {
    if (self.definition_count == self.definitions.len) return self.fail(error.ColumnCapacity, "too many columns (maximum {d})", .{definition_capacity});
    const out = &self.definitions[self.definition_count];
    out.* = .{};
    self.definition_count += 1;
    return out;
}

/// A column by name: one this statement defines, else the table's.
fn lookup(self: *Translator, name: []const u8, out: *model.Column) Error!void {
    for (self.definitions[0..self.definition_count]) |*definition| {
        if (!eql(definition.name.slice(), name)) continue;
        out.* = definition.column();
        return;
    }
    if (self.target != std.math.maxInt(u32)) for (0..self.catalog.columns(self.catalog.ptr, self.target)) |position| {
        self.catalog.column(self.catalog.ptr, self.target, position, out);
        if (eql(out.name, name)) return;
    };
    return self.fail(error.ColumnNotFound, "Key column '{s}' doesn't exist in table", .{name});
}

/// Schema, collation and domain objects a definition needs, once each.
fn prepare(self: *Translator, definition: *Definition, table_collation: []const u8) Error!void {
    if (definition.unsigned_big and !definition.keyed) {
        // All 64 bits: an exact number (a key stays an integer).
        definition.setBase("numeric(20,0)");
        definition.setDomain("bigint unsigned#64");
        definition.ty = .{ .class = .decimal, .scale = 0 };
        range(definition, 0, std.math.maxInt(u64));
    } else if (definition.unsigned_big) {
        definition.setBase("bigint");
        definition.setDomain("bigint unsigned");
        definition.ty = .{ .class = .integer, .wide = true };
        definition.check = .not_negative;
    }
    if (definition.string and definition.collation_len == 0) {
        @memcpy(definition.collation[0..table_collation.len], table_collation);
        definition.collation_len = @intCast(table_collation.len);
        definition.ty.collation = if (Translator.binaryCollation(table_collation)) .binary else .insensitive;
    }
    if (definition.string) try collation(self, definition.collation[0..definition.collation_len]);
    if (definition.domain_len == 0) return;
    const name = definition.domain[0..definition.domain_len];
    if (self.catalog.domain_exists(self.catalog.ptr, name) or made(self, name)) return;
    try layerSchema(self);
    try self.put("CREATE DOMAIN ");
    try self.putQualified(model.layer_schema, name);
    try self.put(" AS ");
    try self.put(definition.base[0..definition.base_len]);
    switch (definition.check) {
        .none => {},
        .range => try self.print(" CHECK (VALUE BETWEEN {d} AND {d})", .{ definition.low, definition.high }),
        .not_negative => try self.put(" CHECK (VALUE >= 0)"),
        .octets => try self.print(" CHECK (octet_length(VALUE) <= {d})", .{definition.high}),
        .year => try self.put(" CHECK (VALUE = 0 OR VALUE BETWEEN 1901 AND 2155)"),
        .labels, .members => {
            const set = definition.check == .members;
            // (the labels are read back from this text, in order)
            try self.put(if (set) " CHECK (ARRAY[" else " CHECK (VALUE IN (");
            var at: usize = definition.labels;
            while (true) {
                try self.putString(std.mem.trimEnd(u8, try self.stringAt(at), " "));
                at += 1;
                if (!self.symbolAt(at, .comma)) break;
                at += 1;
                try self.put(", ");
            }
            try self.put(if (set) "] @> string_to_array(VALUE, chr(44)))" else "))");
        },
    }
    try self.endStep(.side);
}

fn made(self: *Translator, name: []const u8) bool {
    const hash = std.hash.Wyhash.hash(1, name);
    for (self.made[0..self.made_count]) |earlier| if (earlier == hash) return true;
    if (self.made_count < self.made.len) {
        self.made[self.made_count] = hash;
        self.made_count += 1;
    }
    return false;
}

fn layerSchema(self: *Translator) Error!void {
    if (self.catalog.schema_exists(self.catalog.ptr, model.layer_schema) or made(self, "#schema")) return;
    try self.put("CREATE SCHEMA IF NOT EXISTS " ++ model.layer_schema);
    try self.endStep(.side);
    try self.put("GRANT USAGE ON SCHEMA " ++ model.layer_schema ++ " TO PUBLIC");
    try self.endStep(.side);
}

fn collation(self: *Translator, name: []const u8) Error!void {
    if (std.ascii.startsWithIgnoreCase(name, "utf8") or std.ascii.startsWithIgnoreCase(name, "latin1") or std.ascii.startsWithIgnoreCase(name, "ascii") or std.mem.indexOfScalar(u8, name, '_') != null or eql(name, "binary")) {} else return self.fail(error.UndefinedObject, "Unknown collation: '{s}'", .{name});
    if (self.catalog.collation_exists(self.catalog.ptr, name) or made(self, name)) return;
    try layerSchema(self);
    try self.put("CREATE COLLATION ");
    try self.putQualified(model.layer_schema, name);
    try self.put(" (provider = libc, locale = 'C.UTF-8')");
    try self.endStep(.side);
}

fn putType(self: *Translator, definition: *const Definition) Error!void {
    if (definition.domain_len != 0) {
        try self.putQualified(model.layer_schema, definition.domain[0..definition.domain_len]);
    } else try self.put(definition.base[0..definition.base_len]);
    if (definition.string) {
        try self.put(" COLLATE ");
        try self.putQualified(model.layer_schema, definition.collation[0..definition.collation_len]);
    }
}

/// Emits tokens [first, last) as an expression the engine stores.
fn storedExpression(self: *Translator, first: usize, last: usize, target: ?*const model.Column, condition: bool) Error!void {
    const resume_at = self.at;
    const end_token = self.tokens[last];
    self.at = first;
    self.tokens[last] = .{ .kind = .end, .start = end_token.start, .end = end_token.start };
    self.stored = true;
    defer {
        self.stored = false;
        self.tokens[last] = end_token;
        self.at = resume_at;
    }
    const expr = try self.expression();
    if (self.token().kind != .end) return self.syntax();
    if (condition) try self.convert(expr, .boolean) else if (target) |column| try self.assign(expr, column);
}

/// The definitions as a relation, for generated columns and CHECKs.
fn openDefinitions(self: *Translator, name: []const u8) Error!u16 {
    const frame = try self.openFrame();
    const relation = try self.addRelation(name);
    relation.first = @intCast(self.column_count);
    for (self.definitions[0..self.definition_count]) |*definition| try self.addColumn(definition.name.slice(), definition.ty);
    if (self.target != std.math.maxInt(u32)) for (0..self.catalog.columns(self.catalog.ptr, self.target)) |position| {
        var column: model.Column = .{};
        self.catalog.column(self.catalog.ptr, self.target, position, &column);
        for (self.definitions[0..self.definition_count]) |*definition| {
            if (eql(definition.name.slice(), column.name)) break;
        } else try self.addColumn(column.name, column.ty);
    };
    relation.count = @intCast(self.column_count - relation.first);
    return frame;
}

/// Emits `"name" type ...` with every attribute but keys.
fn putColumn(self: *Translator, table: []const u8, definition: *const Definition, start_with: ?u64) Error!void {
    const column = definition.column();
    try self.putName(definition.name.slice());
    try self.put(" ");
    try putType(self, definition);
    if (definition.generated_first != 0) {
        const frame = try openDefinitions(self, table);
        defer self.closeFrame(frame);
        try self.put(" GENERATED ALWAYS AS (");
        try storedExpression(self, definition.generated_first, definition.generated_last, &column, false);
        try self.put(") STORED");
    } else if (definition.auto_increment) {
        try self.put(" GENERATED BY DEFAULT AS IDENTITY");
        if (start_with) |value| try self.print(" (START WITH {d})", .{value});
    } else if (definition.default_first != 0 and !(self.wordAt(definition.default_first, "NULL") and definition.default_last == definition.default_first + 1)) {
        try self.put(" DEFAULT ");
        try putDefault(self, definition, &column);
    }
    if (definition.not_null or definition.primary or definition.auto_increment) try self.put(" NOT NULL");
    for (definition.checks[0..definition.check_count]) |bounds| {
        const frame = try openDefinitions(self, table);
        defer self.closeFrame(frame);
        try self.put(" CHECK (");
        try storedExpression(self, bounds[0], bounds[1], null, true);
        try self.put(")");
    }
}

fn putDefault(self: *Translator, definition: *const Definition, column: *const model.Column) Error!void {
    const first = definition.default_first;
    // Zero dates are allowed as a default outside NO_ZERO_DATE only.
    if (column.ty.class == .enumeration or column.ty.class == .set) {
        if (self.tokens[first].kind == .string) {
            // The domain may be made by this very statement.
            const value = try self.stringAt(first);
            if (column.ty.class == .set) return self.putString(value);
            var buffer: [256]u8 = undefined;
            if (value.len > buffer.len) return self.fail(error.InvalidColumnDefinition, "Invalid default value for '{s}'", .{definition.name.slice()});
            const wanted = buffer[0..value.len];
            @memcpy(wanted, value);
            var at: usize = definition.labels;
            while (true) : (at += 2) {
                const found = std.mem.trimEnd(u8, try self.stringAt(at), " ");
                if (eql(found, wanted)) return self.putString(found);
                if (!self.symbolAt(at + 1, .comma)) break;
            }
            return self.fail(error.InvalidColumnDefinition, "Invalid default value for '{s}'", .{definition.name.slice()});
        }
    }
    try storedExpression(self, first, definition.default_last, column, false);
}

// ---- keys ---------------------------------------------------------------

fn indexType(self: *Translator) Error!void {
    if (!self.takeWord("USING") and !self.takeWord("TYPE")) return;
    if (!self.takeWord("BTREE") and !self.takeWord("HASH")) return self.syntax();
}

fn indexOptions(self: *Translator) Error!void {
    while (true) {
        if (self.takeWord("USING")) {
            self.at += 1;
        } else if (self.takeWord("COMMENT")) {
            self.at += 1;
        } else if (self.takeWord("KEY_BLOCK_SIZE") or self.takeWord("ENGINE_ATTRIBUTE")) {
            _ = self.takeSymbol(.eq);
            self.at += 1;
        } else if (self.takeWord("WITH")) {
            return self.unsupported("index parser plugin");
        } else if (self.takeWord("INVISIBLE")) {
            return self.unsupported("INVISIBLE index");
        } else if (!self.takeWord("VISIBLE")) return;
    }
}

const Key = struct {
    /// Every element is a plain column (no expression, no prefix, no
    /// case-insensitive string).
    plain: bool = true,
    first: Name = .{},
};

/// Reads a key's columns at the token, only to look at them.
fn inspect(self: *Translator) Error!Key {
    var out: Key = .{};
    try self.expectSymbol(.lparen);
    var count: usize = 0;
    while (true) : (count += 1) {
        if (self.isSymbol(.lparen)) {
            self.at = try self.closing(self.at);
            out.plain = false;
        } else {
            var name: Name = .{};
            try self.takeName(&name);
            if (count == 0) out.first = name;
            var second: ?u32 = null;
            const prefix = try modifier(self, &second);
            var column: model.Column = .{};
            try lookup(self, name.slice(), &column);
            if (column.ty.class == .string and column.ty.collation == .insensitive) out.plain = false;
            if (prefix != null and (column.length == 0 or prefix.? < column.length)) out.plain = false;
        }
        if (self.takeWord("DESC")) out.plain = false else _ = self.takeWord("ASC");
        if (!self.takeSymbol(.comma)) break;
    }
    try self.expectSymbol(.rparen);
    return out;
}

/// Emits a key's columns; `expressions` for an index, names for a
/// constraint.
fn putKey(self: *Translator, table: []const u8, unique: bool, expressions: bool) Error!void {
    try self.expectSymbol(.lparen);
    try self.put(" (");
    while (true) {
        if (self.isSymbol(.lparen)) {
            const first = self.at + 1;
            const last = try self.closing(self.at) - 1;
            const frame = try openDefinitions(self, table);
            defer self.closeFrame(frame);
            try self.put("(");
            try storedExpression(self, first, last, null, false);
            try self.put(")");
            self.at = last + 1;
        } else {
            var name: Name = .{};
            try self.takeName(&name);
            var second: ?u32 = null;
            const prefix = try modifier(self, &second);
            var column: model.Column = .{};
            try lookup(self, name.slice(), &column);
            const start = self.len;
            try self.putName(column.name);
            if (expressions) {
                const long = column.length == 0 and (column.ty.class == .string or column.ty.class == .binary);
                if (prefix) |size| if (long or (unique and size < column.length)) {
                    try self.insertAt(start, "substring(");
                    try self.print(", 1, {d})", .{size});
                };
                if (long and prefix == null) return self.fail(error.InvalidObjectDefinition, "BLOB/TEXT column '{s}' used in key specification without a key length", .{column.name});
                if (column.ty.class == .string and column.ty.collation == .insensitive) _ = try self.wrap(start, self.len, "lower(", ")");
                const descending = self.takeWord("DESC");
                if (!descending) _ = self.takeWord("ASC");
                if (descending) try self.put(" DESC");
                if (!column.not_null) try self.put(if (descending) " NULLS LAST" else " NULLS FIRST");
            } else {
                if (!self.takeWord("DESC")) _ = self.takeWord("ASC");
            }
        }
        if (!self.takeSymbol(.comma)) break;
        try self.put(", ");
    }
    try self.expectSymbol(.rparen);
    try self.put(")");
}

/// CREATE [UNIQUE] INDEX for the key at the token, as its own step.
fn index(self: *Translator, table: *const TableName, name: []const u8, unique: bool, companion: bool) Error!void {
    var full: Name = .{};
    try indexName(self, table.name.slice(), name, &full);
    try self.put(if (unique) "CREATE UNIQUE INDEX " else "CREATE INDEX ");
    try self.putName(full.slice());
    try self.put(" ON ");
    try self.putTable(table);
    try putKey(self, table.name.slice(), unique, true);
    try self.endStep(if (companion) .side else .main);
}

/// Turns 64-bit unsigned columns of a key added later into integers.
fn widenKeys(self: *Translator, table: *const TableName, open: usize) Error!void {
    if (self.target == std.math.maxInt(u32)) return;
    var at = open + 1;
    const last = try self.closing(open);
    while (at < last) : (at += 1) {
        if (!self.isName(at) or !(self.symbolAt(at - 1, .lparen) or self.symbolAt(at - 1, .comma))) continue;
        var name: Name = .{};
        try self.nameAt(at, &name);
        for (0..self.catalog.columns(self.catalog.ptr, self.target)) |position| {
            var column: model.Column = .{};
            self.catalog.column(self.catalog.ptr, self.target, position, &column);
            if (!column.big_unsigned or !eql(column.name, name.slice())) continue;
            var key: [80]u8 = undefined;
            const mark = std.fmt.bufPrint(&key, "#wide.{s}", .{column.name}) catch unreachable;
            if (made(self, mark)) continue;
            if (!self.catalog.domain_exists(self.catalog.ptr, "bigint unsigned") and !made(self, "bigint unsigned")) {
                try self.put("CREATE DOMAIN " ++ model.layer_schema ++ ".\"bigint unsigned\" AS bigint CHECK (VALUE >= 0)");
                try self.endStep(.side);
            }
            try self.put("ALTER TABLE ");
            try self.putTable(table);
            try self.put(" ALTER COLUMN ");
            try self.putName(column.name);
            try self.put(" TYPE " ++ model.layer_schema ++ ".\"bigint unsigned\"");
            try self.endStep(.side);
        }
    }
}

/// A name for a key without one: its first column, numbered when taken.
fn freeName(self: *Translator, table: *const TableName, base: []const u8, out: *Name) Error!void {
    var number: usize = 1;
    while (number < 64) : (number += 1) {
        const text = if (number == 1)
            std.fmt.bufPrint(&out.bytes, "{s}", .{base}) catch unreachable
        else
            std.fmt.bufPrint(&out.bytes, "{s}_{d}", .{ base[0..@min(base.len, 58)], number }) catch unreachable;
        out.len = text.len;
        var found: model.Index = .{};
        if (self.target != std.math.maxInt(u32) and try findIndex(self, table.name.slice(), self.target, out.slice(), &found)) continue;
        var key: [80]u8 = undefined;
        const mark = std.fmt.bufPrint(&key, "#key.{s}", .{out.slice()}) catch unreachable;
        if (!made(self, mark)) return;
    }
    return self.fail(error.ProgramLimitExceeded, "too many keys on one column", .{});
}

const KeyKind = enum { primary, unique, plain, foreign, check };

/// What starts at the token, when it is a key or a table constraint;
/// `name` gets CONSTRAINT's.
fn keyKind(self: *Translator, name: *Name) Error!?KeyKind {
    name.len = 0;
    if (self.isWord("CONSTRAINT")) {
        self.at += 1;
        if (!self.isWord("PRIMARY") and !self.isWord("UNIQUE") and !self.isWord("FOREIGN") and !self.isWord("CHECK")) try self.takeName(name);
    }
    if (self.takeWords("PRIMARY", "KEY")) return .primary;
    if (self.isWord("UNIQUE")) {
        self.at += 1;
        if (!self.takeWord("KEY")) _ = self.takeWord("INDEX");
        return .unique;
    }
    if (self.isWord("FULLTEXT") or self.isWord("SPATIAL")) return self.unsupported("FULLTEXT or SPATIAL index");
    if (self.takeWords("FOREIGN", "KEY")) return .foreign;
    if (self.isWord("CHECK") and self.symbolAt(self.at + 1, .lparen)) {
        self.at += 1;
        return .check;
    }
    if (self.isWord("KEY") or self.isWord("INDEX")) {
        self.at += 1;
        return .plain;
    }
    if (name.len != 0) return self.syntax();
    return null;
}

/// Emits one key or constraint. `inside`: an element of CREATE TABLE's
/// list (true is returned when it was one); indexes become steps later.
fn putConstraint(self: *Translator, table: *const TableName, kind: KeyKind, name: *Name, inside: bool, indexes: bool) Error!bool {
    const start = self.len;
    if (!inside and !indexes) {
        try self.put("ALTER TABLE ");
        try self.putTable(table);
        try self.put(" ADD ");
    }
    switch (kind) {
        .primary => {
            if (self.isName(self.at) and !self.isWord("USING")) self.at += 1;
            try indexType(self);
            const open = self.at;
            const key = try inspect(self);
            if (indexes) {
                if (!key.plain) {
                    const after = self.at;
                    self.at = open;
                    try index(self, table, "PRIMARY", true, true);
                    self.at = after;
                }
            } else {
                self.at = open;
                try self.put("PRIMARY KEY");
                try putKey(self, table.name.slice(), true, false);
                if (!inside) {
                    try self.endStep(.main);
                    if (!key.plain) {
                        self.at = open;
                        try index(self, table, "PRIMARY", true, true);
                    }
                }
            }
            try indexOptions(self);
            return !indexes;
        },
        .unique, .plain => {
            if (self.isName(self.at) and !self.isWord("USING")) try self.takeName(name);
            try indexType(self);
            const open = self.at;
            const key = try inspect(self);
            const after = self.at;
            const constraint = kind == .unique and key.plain;
            if (constraint == indexes) {
                // The other pass makes it.
                self.len = start;
                try indexOptions(self);
                return false;
            }
            if (name.len == 0) try freeName(self, table, if (key.first.len != 0) key.first.slice() else "functional_index", name) else {
                var mark_buffer: [80]u8 = undefined;
                const mark = std.fmt.bufPrint(&mark_buffer, "#key.{s}", .{name.slice()}) catch unreachable;
                if (made(self, mark)) return self.fail(error.DuplicateObject, "Duplicate key name '{s}'", .{name.slice()});
            }
            self.at = open;
            if (constraint) {
                var full: Name = .{};
                try indexName(self, table.name.slice(), name.slice(), &full);
                try self.put("CONSTRAINT ");
                try self.putName(full.slice());
                try self.put(" UNIQUE");
                try putKey(self, table.name.slice(), true, false);
                if (!inside) try self.endStep(.main);
            } else {
                self.len = start;
                try index(self, table, name.slice(), kind == .unique, false);
            }
            self.at = after;
            try indexOptions(self);
            return constraint;
        },
        .foreign => {
            if (indexes) {
                self.at = try foreignEnd(self);
                return false;
            }
            return foreign(self, table, name, inside);
        },
        .check => {
            const first = self.at;
            const last = try self.closing(first);
            self.at = last;
            const enforced = !self.takeWords("NOT", "ENFORCED");
            _ = self.takeWord("ENFORCED");
            if (indexes) {
                self.len = start;
                return false;
            }
            if (name.len != 0) {
                try self.put("CONSTRAINT ");
                try self.putName(name.slice());
                try self.put(" ");
            }
            const frame = try openDefinitions(self, table.name.slice());
            defer self.closeFrame(frame);
            try self.put("CHECK (");
            try storedExpression(self, first, last, null, true);
            try self.put(if (enforced) ")" else ") NOT ENFORCED");
            if (!inside) try self.endStep(.main);
            return true;
        },
    }
}

fn foreignEnd(self: *Translator) Error!usize {
    if (self.isName(self.at)) self.at += 1;
    self.at = try self.closing(self.at);
    if (!self.isWord("REFERENCES")) return self.syntax();
    try skipReference(self);
    return self.at;
}

/// The highest n of the `table_ibfk_n` constraints the table has.
fn lastForeign(self: *Translator, table: *const TableName) usize {
    const slot = table.slot orelse return 0;
    var last: usize = 0;
    var key: model.Key = .{};
    var position: usize = 0;
    while (self.catalog.key(self.catalog.ptr, slot, position, &key)) : (position += 1) {
        if (key.kind != .foreign) continue;
        const mark = std.mem.lastIndexOf(u8, key.name, "_ibfk_") orelse continue;
        last = @max(last, std.fmt.parseInt(usize, key.name[mark + 6 ..], 10) catch 0);
    }
    return last;
}

fn foreign(self: *Translator, table: *const TableName, name: *Name, inside: bool) Error!bool {
    if (self.isName(self.at)) {
        // An index name: used when the constraint has none.
        if (name.len == 0) try self.takeName(name) else self.at += 1;
    }
    if (name.len == 0) {
        // The next number after the table's own, as MySQL counts.
        if (!inside and self.foreign_count == 0) self.foreign_count = lastForeign(self, table);
        self.foreign_count += 1;
        const text = std.fmt.bufPrint(&name.bytes, "{s}_ibfk_{d}", .{ table.name.slice()[0..@min(table.name.len, 50)], self.foreign_count }) catch unreachable;
        name.len = text.len;
    }
    try self.put("CONSTRAINT ");
    try self.putName(name.slice());
    const named = self.len;
    try self.put(" FOREIGN KEY");
    try putKey(self, table.name.slice(), false, false);
    try self.expectWord("REFERENCES");
    try self.put(" ");
    const reference = self.len;
    try self.put("REFERENCES ");
    var other: TableName = .{};
    try self.takeTable(&other);
    // A name without a database is in the table's own.
    if (other.database.len == 0 and table.database.len != 0) {
        other.database = table.database;
        other.slot = self.catalog.find(self.catalog.ptr, self.schemaOf(other.database.slice()), other.name.slice());
    }
    try self.putTable(&other);
    const listed = self.isSymbol(.lparen);
    if (listed) {
        self.at += 1;
        try self.put(" (");
        while (true) {
            var column: Name = .{};
            try self.takeName(&column);
            try self.putName(column.slice());
            if (!self.takeSymbol(.comma)) break;
            try self.put(", ");
        }
        try self.expectSymbol(.rparen);
        try self.put(")");
    }
    while (true) {
        if (self.takeWord("MATCH")) {
            if (!self.takeWord("SIMPLE")) return self.unsupported("MATCH FULL or PARTIAL");
        } else if (self.isWord("ON") and (self.wordAt(self.at + 1, "DELETE") or self.wordAt(self.at + 1, "UPDATE"))) {
            try self.put(if (self.wordAt(self.at + 1, "DELETE")) " ON DELETE " else " ON UPDATE ");
            self.at += 2;
            if (self.takeWord("CASCADE")) try self.put("CASCADE") else if (self.takeWord("RESTRICT")) try self.put("RESTRICT") else if (self.takeWords("NO", "ACTION")) try self.put("NO ACTION") else if (self.takeWords("SET", "NULL")) try self.put("SET NULL") else if (self.takeWords("SET", "DEFAULT")) return self.unsupported("ON DELETE SET DEFAULT") else return self.syntax();
        } else break;
    }
    const itself = other.database.len == table.database.len and eql(other.name.slice(), table.name.slice());
    if (other.slot == null and !itself) {
        if (checksKeys(self)) return self.fail(error.TableNotFound, "Failed to open the referenced table '{s}'", .{other.name.slice()});
        // Kept until the referenced table is made.
        if (!listed) return self.fail(error.InvalidColumnDefinition, "Incorrect foreign key definition for '{s}': Key reference and table reference don't match", .{name.slice()});
        if (table.temporary) return self.unsupported("a foreign key of a temporary table to a table that does not exist");
        try makeWaiting(self, named, reference);
        if (!inside) try self.endStep(.main);
        return true;
    }
    if (!checksKeys(self) and !inside) try self.put(" NOT VALID");
    if (!inside) try self.endStep(.main);
    return true;
}

// ---- CREATE TABLE -------------------------------------------------------

const Options = struct {
    collation: Name = .{},
    auto_increment: ?u64 = null,
    comment: usize = 0,
};

/// Table options after the list (or ALTER TABLE's): false at a word that is
/// none.
fn tableOption(self: *Translator, out: *Options) Error!bool {
    _ = self.takeWord("DEFAULT");
    if (self.takeWords("CHARACTER", "SET") or self.takeWord("CHARSET")) {
        _ = self.takeSymbol(.eq);
        var name: Name = .{};
        try self.nameAt(self.at, &name);
        self.at += 1;
        try charset(self, name.slice());
        if (eql(name.slice(), "binary")) try self.nameAt(self.at - 1, &out.collation);
        return true;
    }
    if (self.takeWord("COLLATE")) {
        _ = self.takeSymbol(.eq);
        try self.nameAt(self.at, &out.collation);
        self.at += 1;
        return true;
    }
    if (self.takeWord("AUTO_INCREMENT")) {
        _ = self.takeSymbol(.eq);
        if (self.token().kind != .number) return self.syntax();
        out.auto_increment = std.fmt.parseInt(u64, self.text(self.at), 10) catch return self.syntax();
        self.at += 1;
        return true;
    }
    if (self.takeWord("COMMENT")) {
        _ = self.takeSymbol(.eq);
        if (self.token().kind != .string) return self.syntax();
        out.comment = self.at;
        self.at += 1;
        return true;
    }
    if (self.takeWord("ENGINE")) {
        _ = self.takeSymbol(.eq);
        var name: Name = .{};
        try self.nameAt(self.at, &name);
        self.at += 1;
        const engines = [_][]const u8{ "InnoDB", "MyISAM", "Aria", "MEMORY", "HEAP", "ARCHIVE", "MRG_MYISAM", "CSV", "BLACKHOLE", "FEDERATED" };
        for (engines, 0..) |engine, position| {
            if (!eql(engine, name.slice())) continue;
            if (position > 5) return self.fail(error.UnsupportedStatement, "storage engine '{s}' is not supported", .{name.slice()});
            if (position != 0) self.session.warn(1266, false, "every table is stored as InnoDB tables are: transactional and durable");
            return true;
        }
        return self.fail(error.UndefinedObject, "Unknown storage engine '{s}'", .{name.slice()});
    }
    const others = [_][]const u8{ "ROW_FORMAT", "KEY_BLOCK_SIZE", "STATS_PERSISTENT", "STATS_AUTO_RECALC", "STATS_SAMPLE_PAGES", "PACK_KEYS", "CHECKSUM", "DELAY_KEY_WRITE", "MAX_ROWS", "MIN_ROWS", "AVG_ROW_LENGTH", "INSERT_METHOD", "COMPRESSION", "ENCRYPTION", "TABLE_CHECKSUM" };
    for (&others) |word| {
        if (!self.takeWord(word)) continue;
        _ = self.takeSymbol(.eq);
        self.at += 1;
        return true;
    }
    if (self.isWord("PARTITION")) return self.unsupported("PARTITION BY");
    if (self.isWord("TABLESPACE") or self.isWord("DATA") or self.isWord("CONNECTION") or self.isWord("UNION")) return self.unsupported("table option of this kind");
    return false;
}

const default_collation = "utf8mb4_0900_ai_ci";

fn createTable(self: *Translator, temporary: bool) Error!void {
    // CREATE TEMPORARY TABLE does not end the transaction.
    self.kind = if (temporary) .statement else .definition;
    const quiet = try ifNotExists(self);
    var table: TableName = .{};
    try self.takeTable(&table);
    if (temporary) {
        table.temporary = true;
        table.slot = self.catalog.find(self.catalog.ptr, "", table.name.slice());
    } else if (table.temporary) {
        // The temporary table of that name does not stand in the way.
        table.temporary = false;
        table.slot = self.catalog.find(self.catalog.ptr, self.schemaOf(table.database.slice()), table.name.slice());
    }
    if (table.slot != null) {
        if (!quiet) return self.fail(error.TableExists, "Table '{s}' already exists", .{table.name.slice()});
        self.session.warn(1050, true, "Table already exists");
        self.kind = .done;
        return;
    }
    if (!temporary and !self.catalog.schema_exists(self.catalog.ptr, self.schemaOf(table.database.slice()))) return self.fail(error.UndefinedSchema, "Unknown database '{s}'", .{table.database.slice()});
    const create_words: []const u8 = if (temporary) "CREATE TEMPORARY TABLE " else "CREATE TABLE ";
    try lockWaiting(self, &table);
    // LIKE
    const parenthesised = self.isSymbol(.lparen) and self.wordAt(self.at + 1, "LIKE") and self.isName(self.at + 2);
    if (parenthesised) self.at += 1;
    if (self.takeWord("LIKE")) {
        var source: TableName = .{};
        try self.takeTable(&source);
        if (source.slot == null) return self.noTable(&source);
        if (parenthesised) try self.expectSymbol(.rparen);
        try self.expectEnd();
        try self.put(create_words);
        try self.putNew(&table);
        try self.put(" (LIKE ");
        try self.putTable(&source);
        try self.put(" INCLUDING ALL)");
        try self.endStep(.main);
        // LIKE copies CHECK constraints, never foreign keys.
        var key: model.Key = .{};
        var place: usize = 0;
        while (self.catalog.key(self.catalog.ptr, source.slot.?, place, &key)) : (place += 1) {
            if (!key.waiting) continue;
            try self.put("ALTER TABLE ");
            try self.putTable(&table);
            try self.put(" DROP CONSTRAINT ");
            try self.putName(key.name);
            try self.endStep(.side);
        }
        return resolveWaiting(self, &table, null);
    }
    if (self.isWord("AS") or self.queryAt(self.at)) return createAs(self, &table, create_words);

    // First reading: every column and the keys over them.
    const open = self.at;
    try self.expectSymbol(.lparen);
    self.definition_count = 0;
    while (true) {
        var name: Name = .{};
        if (try keyKind(self, &name) != null) {
            try skipElement(self);
        } else {
            const definition = try addDefinition(self);
            try self.takeName(&definition.name);
            for (self.definitions[0 .. self.definition_count - 1]) |*other| {
                if (eql(other.name.slice(), definition.name.slice())) return self.fail(error.DuplicateColumn, "Duplicate column name '{s}'", .{definition.name.slice()});
            }
            try define(self, definition);
        }
        if (!self.takeSymbol(.comma)) break;
    }
    try self.expectSymbol(.rparen);
    var options: Options = .{};
    while (try tableOption(self, &options)) _ = self.takeSymbol(.comma);
    if (self.isWord("AS") or self.queryAt(self.at) or self.isWord("IGNORE") or self.isWord("REPLACE")) return self.unsupported("CREATE TABLE with columns and a query");
    try self.expectEnd();
    const end = self.at;
    if (options.collation.len == 0) {
        @memcpy(options.collation.bytes[0..default_collation.len], default_collation);
        options.collation.len = default_collation.len;
    }
    // The key columns are known now: which of them stay integers, and
    // what the primary key makes NOT NULL.
    self.at = open + 1;
    while (true) {
        var name: Name = .{};
        if (try keyKind(self, &name)) |kind| {
            if (kind != .check) try markKeys(self, kind == .primary);
            try skipElement(self);
        } else try skipElement(self);
        if (!self.takeSymbol(.comma)) break;
    }
    for (self.definitions[0..self.definition_count]) |*definition| try prepare(self, definition, options.collation.slice());

    // Second reading: the table itself.
    try self.put(create_words);
    try self.putNew(&table);
    try self.put(" (");
    self.at = open + 1;
    var position: usize = 0;
    var elements: usize = 0;
    while (true) {
        const before = self.len;
        if (elements != 0) try self.put(", ");
        var name: Name = .{};
        if (try keyKind(self, &name)) |kind| {
            if (try putConstraint(self, &table, kind, &name, true, false)) elements += 1 else self.len = before;
        } else {
            const definition = &self.definitions[position];
            position += 1;
            try putColumn(self, table.name.slice(), definition, options.auto_increment);
            if (definition.primary) try self.put(" PRIMARY KEY");
            elements += 1;
            try skipElement(self);
        }
        if (!self.takeSymbol(.comma)) break;
    }
    try self.put(")");
    try self.endStep(.main);

    // Keys that are indexes, in their order.
    self.at = open + 1;
    position = 0;
    while (true) {
        var name: Name = .{};
        if (try keyKind(self, &name)) |kind| {
            _ = try putConstraint(self, &table, kind, &name, true, true);
        } else {
            const definition = &self.definitions[position];
            position += 1;
            try inlineKeys(self, &table, definition);
            try skipElement(self);
        }
        if (!self.takeSymbol(.comma)) break;
    }
    if (options.comment != 0) try comment(self, &table, null, options.comment);
    for (self.definitions[0..self.definition_count]) |*definition| {
        if (definition.comment != 0) try comment(self, &table, definition.name.slice(), definition.comment);
    }
    try resolveWaiting(self, &table, null);
    self.at = end;
}

/// PRIMARY KEY and UNIQUE written with a column, as far as they are
/// indexes of their own.
fn inlineKeys(self: *Translator, table: *const TableName, definition: *const Definition) Error!void {
    const folded = definition.ty.class == .string and definition.ty.collation == .insensitive;
    if (!definition.unique and !(definition.primary and folded)) return;
    var name: Name = .{};
    if (definition.primary) {
        @memcpy(name.bytes[0..7], "PRIMARY");
        name.len = 7;
    } else try freeName(self, table, definition.name.slice(), &name);
    var full: Name = .{};
    try indexName(self, table.name.slice(), name.slice(), &full);
    if (folded) {
        try self.put("CREATE UNIQUE INDEX ");
        try self.putName(full.slice());
        try self.put(" ON ");
        try self.putTable(table);
        try self.put(" (lower(");
        try self.putName(definition.name.slice());
        try self.put("))");
    } else {
        try self.put("ALTER TABLE ");
        try self.putTable(table);
        try self.put(" ADD CONSTRAINT ");
        try self.putName(full.slice());
        try self.put(" UNIQUE (");
        try self.putName(definition.name.slice());
        try self.put(")");
    }
    try self.endStep(.side);
}

/// Moves past one element of the list: to its comma or the parenthesis.
fn skipElement(self: *Translator) Error!void {
    while (true) {
        if (self.isSymbol(.comma) or self.isSymbol(.rparen)) return;
        if (self.isSymbol(.lparen)) {
            self.at = try self.closing(self.at);
            continue;
        }
        if (self.token().kind == .end) return self.syntax();
        self.at += 1;
    }
}

/// Marks the columns of the key at the token.
fn markKeys(self: *Translator, primary: bool) Error!void {
    var at = self.at;
    while (!self.symbolAt(at, .lparen)) : (at += 1) if (self.tokens[at].kind == .end) return self.syntax();
    const last = try self.closing(at);
    while (at < last) : (at += 1) {
        if (!self.isName(at) or !(self.symbolAt(at - 1, .lparen) or self.symbolAt(at - 1, .comma))) continue;
        var name: Name = .{};
        try self.nameAt(at, &name);
        for (self.definitions[0..self.definition_count]) |*definition| {
            if (!eql(definition.name.slice(), name.slice())) continue;
            definition.keyed = true;
            if (primary) definition.not_null = true;
        }
    }
}

fn createAs(self: *Translator, table: *const TableName, words: []const u8) Error!void {
    _ = self.takeWord("AS");
    try self.put(words);
    try self.putNew(table);
    try self.put(" AS ");
    if (self.isSymbol(.lparen)) {
        self.at += 1;
        try self.query(false);
        try self.expectSymbol(.rparen);
    } else try self.query(false);
    try self.expectEnd();
    try self.endStep(.main);
    return resolveWaiting(self, table, null);
}

fn comment(self: *Translator, table: *const TableName, column: ?[]const u8, token: usize) Error!void {
    try self.put(if (column != null) "COMMENT ON COLUMN " else "COMMENT ON TABLE ");
    try self.putTable(table);
    if (column) |name| {
        try self.put(".");
        try self.putName(name);
    }
    try self.put(" IS ");
    try self.putString(try self.stringAt(token));
    try self.endStep(.side);
}

/// Locks the tables whose foreign keys wait for this one, before the first
/// change: a statement that waits after one is read again and finds other
/// steps.
fn lockWaiting(self: *Translator, table: *const TableName) Error!void {
    if (table.temporary) return;
    const catalog = &self.catalog;
    var found: model.Reference = .{};
    var position: usize = 0;
    while (catalog.waiting(catalog.ptr, self.schemaOf(table.database.slice()), table.name.slice(), position, &found)) : (position += 1) {
        try self.put(if (position == 0) "LOCK TABLE " else ", ");
        try self.putQualified(catalog.schema(catalog.ptr, found.table), catalog.table_name(catalog.ptr, found.table));
    }
    if (position == 0) return;
    try self.put(" IN ACCESS EXCLUSIVE MODE");
    try self.endStep(.side);
}

/// Adds the tables that keepReferences changes to a LOCK TABLE list.
fn lockReferences(self: *Translator, parent: ?u32, schema: []const u8, count: *usize) Error!void {
    const catalog = &self.catalog;
    var found: model.Reference = .{};
    var position: usize = 0;
    while (catalog.referencing(catalog.ptr, parent, schema, position, &found)) : (position += 1) {
        try self.put(if (count.* == 0) "LOCK TABLE " else ", ");
        try self.putQualified(catalog.schema(catalog.ptr, found.table), catalog.table_name(catalog.ptr, found.table));
        count.* += 1;
    }
}

/// The foreign keys that waited for this table become foreign keys.
/// `child`: the statement gives this name to the table of that slot.
fn resolveWaiting(self: *Translator, table: *const TableName, child: ?u32) Error!void {
    if (table.temporary) return;
    const schema = self.schemaOf(table.database.slice());
    const catalog = &self.catalog;
    var found: model.Reference = .{};
    var position: usize = 0;
    while (catalog.waiting(catalog.ptr, schema, table.name.slice(), position, &found)) : (position += 1) {
        const key = &found.key;
        const itself = if (child) |slot| slot == found.table else false;
        for ([_]bool{ true, false }) |old| {
            try self.put("ALTER TABLE ");
            if (itself) {
                try self.putQualified(schema, table.name.slice());
            } else try self.putQualified(catalog.schema(catalog.ptr, found.table), catalog.table_name(catalog.ptr, found.table));
            try self.put(if (old) " DROP CONSTRAINT " else " ADD CONSTRAINT ");
            try self.putName(key.name);
            if (!old) {
                try self.put(" FOREIGN KEY (");
                try putNames(self, key.elements[0..key.count]);
                try self.put(") ");
                try putReference(self, key);
                // As MySQL: rows that are there are not looked at.
                try self.put(" NOT VALID");
            }
            try self.endStep(.side);
        }
    }
}

fn putNames(self: *Translator, names: []const []const u8) Error!void {
    for (names, 0..) |name, position| {
        if (position != 0) try self.put(", ");
        try self.putName(name);
    }
}

/// `REFERENCES "schema"."table" (columns) ON ...`.
fn putReference(self: *Translator, key: *const model.Key) Error!void {
    try self.put("REFERENCES ");
    try self.putQualified(key.other_schema, key.other);
    try self.put(" (");
    try putNames(self, key.other_elements[0..key.count]);
    try self.put(")");
    if (key.on_delete.len != 0) {
        try self.put(" ON DELETE ");
        try self.put(key.on_delete);
    }
    if (key.on_update.len != 0) {
        try self.put(" ON UPDATE ");
        try self.put(key.on_update);
    }
}

/// The foreign keys of other tables that reference table `parent` (null:
/// those of other databases into `schema`) wait for it from now on: MySQL
/// keeps them when foreign_key_checks is 0 and the table is dropped.
fn keepReferences(self: *Translator, parent: ?u32, schema: []const u8) Error!void {
    const catalog = &self.catalog;
    var found: model.Reference = .{};
    var position: usize = 0;
    while (catalog.referencing(catalog.ptr, parent, schema, position, &found)) : (position += 1) {
        const key = &found.key;
        for ([_]bool{ true, false }) |old| {
            try self.put("ALTER TABLE ");
            try self.putQualified(catalog.schema(catalog.ptr, found.table), catalog.table_name(catalog.ptr, found.table));
            try self.put(if (old) " DROP CONSTRAINT " else " ADD CONSTRAINT ");
            try self.putName(key.name);
            if (!old) {
                const named = self.len;
                try self.put(" (");
                try putNames(self, key.elements[0..key.count]);
                try self.put(")");
                const reference = self.len;
                try putReference(self, key);
                try makeWaiting(self, named, reference);
            }
            try self.endStep(.side);
        }
    }
}

/// The text from `named` on is ` ... (columns)` and, from `reference` on,
/// `REFERENCES ...`: it becomes the CHECK that keeps a foreign key whose
/// table does not exist (mysql_functions.sig, waiting_mark).
fn makeWaiting(self: *Translator, named: usize, reference: usize) Error!void {
    const size = self.len - named;
    if (size > self.temp.len) return self.fail(error.ProgramLimitExceeded, "a foreign key's definition is too long", .{});
    const text = self.temp[0..size];
    @memcpy(text, self.out[named..self.len]);
    if (std.mem.indexOfScalar(u8, text, '\'') != null or std.mem.indexOf(u8, text, "\"\"") != null)
        return self.unsupported("a foreign key to a table that does not exist yet, with a quote in a name");
    const open = std.mem.indexOfScalar(u8, text, '(') orelse return self.syntax();
    self.len = named;
    try self.put(" CHECK (" ++ functions.waiting_mark);
    try self.put(text[reference - named ..]);
    try self.put("' <> '' AND ROW ");
    try self.put(std.mem.trim(u8, text[open .. reference - named], " "));
    try self.put(" IS NOT NULL) NOT ENFORCED");
}

// ---- ALTER TABLE --------------------------------------------------------

fn alterHead(self: *Translator, table: *const TableName) Error!void {
    try self.put("ALTER TABLE ");
    try self.putTable(table);
    try self.put(" ");
}

fn tableCollation(self: *Translator, out: *Name) void {
    for (0..self.catalog.columns(self.catalog.ptr, self.target)) |position| {
        var column: model.Column = .{};
        self.catalog.column(self.catalog.ptr, self.target, position, &column);
        if (column.collation.len == 0) continue;
        @memcpy(out.bytes[0..column.collation.len], column.collation);
        out.len = column.collation.len;
        return;
    }
    @memcpy(out.bytes[0..default_collation.len], default_collation);
    out.len = default_collation.len;
}

fn existing(self: *Translator, name: []const u8) Error!model.Column {
    for (0..self.catalog.columns(self.catalog.ptr, self.target)) |position| {
        var column: model.Column = .{};
        self.catalog.column(self.catalog.ptr, self.target, position, &column);
        if (eql(column.name, name)) return column;
    }
    return self.fail(error.ColumnNotFound, "Unknown column '{s}' in the table", .{name});
}

fn alter(self: *Translator) Error!void {
    self.kind = .definition;
    var table: TableName = .{};
    try self.takeTable(&table);
    const slot = table.slot orelse return self.noTable(&table);
    self.target = slot;
    // The locks are taken at once: nothing waits after the first change.
    try self.put("LOCK TABLE ");
    try self.putTable(&table);
    try self.put(" IN ACCESS EXCLUSIVE MODE");
    try self.endStep(.side);
    self.definition_count = 0;
    const first = self.at;
    var pass: usize = 0;
    // Pass 0 reads the definitions, so a key may name a column that the
    // same statement adds; pass 1 emits.
    while (pass < 2) : (pass += 1) {
        self.at = first;
        self.definition_at = 0;
        while (true) {
            try action(self, &table, slot, pass == 1);
            if (!self.takeSymbol(.comma)) break;
        }
        if (pass == 0) {
            try self.expectEnd();
            var collation_name: Name = .{};
            tableCollation(self, &collation_name);
            for (self.definitions[0..self.definition_count]) |*definition| try prepare(self, definition, collation_name.slice());
        }
    }
    if (self.step_count == 1) {
        // Nothing but options without an effect here.
        self.step_count = 0;
        self.len = 0;
        self.step_start = 0;
        self.kind = .done;
    }
}

/// Reads (and, in the second pass, takes) the next definition.
fn nextDefinition(self: *Translator, emit: bool, old: ?*const Name) Error!*Definition {
    if (emit) {
        const out = &self.definitions[self.definition_at];
        self.definition_at += 1;
        // Move past what the first pass read.
        self.at = out.end;
        return out;
    }
    const out = try addDefinition(self);
    try self.takeName(&out.name);
    if (old) |name| out.old = name.* else out.old = out.name;
    try define(self, out);
    // A column of an existing key stays an integer.
    if (out.unsigned_big and old != null) for (0..self.catalog.columns(self.catalog.ptr, self.target)) |position| {
        var column: model.Column = .{};
        self.catalog.column(self.catalog.ptr, self.target, position, &column);
        if (eql(column.name, out.old.slice()) and column.ty.class == .integer) out.keyed = true;
    };
    out.end = @intCast(self.at);
    return out;
}

fn action(self: *Translator, table: *const TableName, slot: u32, emit: bool) Error!void {
    if (self.takeWord("ADD")) {
        var name: Name = .{};
        if (try keyKind(self, &name)) |kind| {
            if (!emit) {
                if (kind != .check) try markKeys(self, false);
                if (kind == .foreign) {
                    self.at = try foreignEnd(self);
                } else while (!self.isSymbol(.comma) and !self.atEnd()) {
                    if (self.isSymbol(.lparen)) self.at = try self.closing(self.at) else self.at += 1;
                }
                return;
            }
            if (kind != .check) {
                var open = self.at;
                while (!self.symbolAt(open, .lparen)) open += 1;
                try widenKeys(self, table, open);
            }
            const at = self.at;
            if (!try putConstraint(self, table, kind, &name, false, false) and (kind == .unique or kind == .plain)) {
                name.len = 0;
                self.at = at;
                // (a CONSTRAINT name before UNIQUE is read again)
                if (self.wordAt(at - 1, "UNIQUE") or ((self.wordAt(at - 1, "KEY") or self.wordAt(at - 1, "INDEX")) and self.wordAt(at - 2, "UNIQUE"))) {
                    const before: usize = if (self.wordAt(at - 1, "UNIQUE")) at - 2 else at - 3;
                    if (self.isName(before) and self.wordAt(before - 1, "CONSTRAINT")) try self.nameAt(before, &name);
                }
                _ = try putConstraint(self, table, kind, &name, false, true);
            }
            return;
        }
        if (self.isWord("PARTITION")) return self.unsupported("partitions");
        _ = self.takeWord("COLUMN");
        const quiet = try ifNotExists(self);
        const list = self.takeSymbol(.lparen);
        while (true) {
            const definition = try nextDefinition(self, emit, null);
            if (emit) try addColumn(self, table, definition, quiet);
            if (!list or !self.takeSymbol(.comma)) break;
        }
        if (list) try self.expectSymbol(.rparen);
        return;
    }
    if (self.takeWord("DROP")) {
        if (self.takeWords("PRIMARY", "KEY")) {
            if (emit) try dropPrimary(self, table, slot);
            return;
        }
        if (self.takeWord("INDEX") or self.takeWord("KEY")) {
            var name: Name = .{};
            try self.takeName(&name);
            if (emit) try dropIndex(self, table, slot, name.slice());
            return;
        }
        const references = self.takeWords("FOREIGN", "KEY");
        const checks = !references and self.takeWord("CHECK");
        if (references or checks or self.takeWord("CONSTRAINT")) {
            var name: Name = .{};
            try self.takeName(&name);
            if (!emit) return;
            const either = !references and !checks;
            const found = findConstraint(self, slot, name.slice(), references or either, checks or either) orelse {
                // DROP CONSTRAINT names a primary or unique key too.
                if (either) return dropIndex(self, table, slot, name.slice());
                return self.fail(error.UndefinedObject, "Can't DROP '{s}'; check that column/key exists", .{name.slice()});
            };
            try alterHead(self, table);
            try self.put("DROP CONSTRAINT ");
            try self.putName(found);
            return self.endStep(.main);
        }
        if (self.isWord("PARTITION")) return self.unsupported("partitions");
        _ = self.takeWord("COLUMN");
        const quiet = try ifExists(self);
        var name: Name = .{};
        try self.takeName(&name);
        if (!emit) return;
        if (quiet) {
            for (0..self.catalog.columns(self.catalog.ptr, slot)) |position| {
                var column: model.Column = .{};
                self.catalog.column(self.catalog.ptr, slot, position, &column);
                if (eql(column.name, name.slice())) break;
            } else return;
        }
        const column = existing(self, name.slice()) catch |err| {
            if (err != error.ColumnNotFound) return err;
            return self.fail(error.ColumnNotFound, "Can't DROP '{s}'; check that column/key exists", .{name.slice()});
        };
        try alterHead(self, table);
        try self.put("DROP COLUMN ");
        try self.putName(column.name);
        return self.endStep(.main);
    }
    if (self.takeWord("MODIFY")) {
        _ = self.takeWord("COLUMN");
        var name: Name = .{};
        try self.nameAt(self.at, &name);
        const definition = try nextDefinition(self, emit, &name);
        if (emit) try changeColumn(self, table, definition);
        return;
    }
    if (self.takeWord("CHANGE")) {
        _ = self.takeWord("COLUMN");
        var name: Name = .{};
        try self.takeName(&name);
        const definition = try nextDefinition(self, emit, &name);
        if (emit) try changeColumn(self, table, definition);
        return;
    }
    if (self.takeWord("RENAME")) {
        if (self.takeWord("COLUMN")) {
            var from: Name = .{};
            var to: Name = .{};
            try self.takeName(&from);
            try self.expectWord("TO");
            try self.takeName(&to);
            if (!emit) return;
            const column = try existing(self, from.slice());
            return renameColumn(self, table, column.name, to.slice());
        }
        if (self.takeWord("INDEX") or self.takeWord("KEY")) {
            var from: Name = .{};
            var to: Name = .{};
            try self.takeName(&from);
            try self.expectWord("TO");
            try self.takeName(&to);
            if (!emit) return;
            var found: model.Index = .{};
            if (!try findIndex(self, table.name.slice(), slot, from.slice(), &found)) return self.fail(error.UndefinedObject, "Key '{s}' doesn't exist in table '{s}'", .{ from.slice(), table.name.slice() });
            var full: Name = .{};
            try indexName(self, table.name.slice(), to.slice(), &full);
            try self.put("ALTER INDEX ");
            try self.putQualified(self.catalog.schema(self.catalog.ptr, slot), found.name);
            try self.put(" RENAME TO ");
            try self.putName(full.slice());
            return self.endStep(.main);
        }
        if (!self.takeWord("TO")) _ = self.takeWord("AS");
        if (!emit) {
            var to: TableName = .{};
            return self.takeTable(&to);
        }
        return rename(self, table, slot);
    }
    if (self.takeWord("ALTER")) {
        if (self.takeWord("INDEX")) return self.unsupported("index visibility");
        _ = self.takeWord("COLUMN");
        var name: Name = .{};
        try self.takeName(&name);
        const column = try existing(self, name.slice());
        if (self.takeWords("DROP", "DEFAULT")) {
            if (!emit) return;
            try alterHead(self, table);
            try self.put("ALTER COLUMN ");
            try self.putName(column.name);
            try self.put(" DROP DEFAULT");
            return self.endStep(.main);
        }
        try self.expectWord("SET");
        try self.expectWord("DEFAULT");
        const first = self.at;
        const last = try defaultEnd(self, first);
        self.at = last;
        if (!emit) return;
        try alterHead(self, table);
        try self.put("ALTER COLUMN ");
        try self.putName(column.name);
        try self.put(" SET DEFAULT ");
        try storedExpression(self, first, last, &column, false);
        return self.endStep(.main);
    }
    if (self.takeWord("CONVERT")) {
        try self.expectWord("TO");
        if (!self.takeWord("CHARSET")) {
            try self.expectWord("CHARACTER");
            try self.expectWord("SET");
        }
        var name: Name = .{};
        try self.nameAt(self.at, &name);
        self.at += 1;
        try charset(self, name.slice());
        var wanted: Name = .{};
        if (self.takeWord("COLLATE")) {
            try self.nameAt(self.at, &wanted);
            self.at += 1;
        } else {
            @memcpy(wanted.bytes[0..default_collation.len], default_collation);
            wanted.len = default_collation.len;
        }
        if (emit) try convertCollation(self, table, slot, wanted.slice());
        return;
    }
    if (self.takeWords("DISABLE", "KEYS") or self.takeWords("ENABLE", "KEYS") or self.takeWord("FORCE")) return;
    if (self.takeWord("ALGORITHM") or self.takeWord("LOCK")) {
        _ = self.takeSymbol(.eq);
        self.at += 1;
        return;
    }
    if (self.isWord("ORDER")) return self.unsupported("ALTER TABLE ... ORDER BY");
    var options: Options = .{};
    if (!try tableOption(self, &options)) return self.syntax();
    if (!emit) return;
    if (options.comment != 0) try comment(self, table, null, options.comment);
    if (options.auto_increment) |value| try restart(self, table, slot, value);
    if (options.collation.len != 0) self.session.warn(1105, true, "the default collation of columns added later is the one the table's columns have");
    // `DEFAULT CHARSET=x COLLATE=y` without a comma is one action.
    while (self.isWord("DEFAULT") or self.isWord("COLLATE") or self.isWord("CHARSET") or self.isWord("CHARACTER")) if (!try tableOption(self, &options)) return self.syntax();
}

fn addColumn(self: *Translator, table: *const TableName, definition: *const Definition, quiet: bool) Error!void {
    for (0..self.catalog.columns(self.catalog.ptr, self.target)) |position| {
        var column: model.Column = .{};
        self.catalog.column(self.catalog.ptr, self.target, position, &column);
        if (!eql(column.name, definition.name.slice())) continue;
        if (!quiet) return self.fail(error.DuplicateColumn, "Duplicate column name '{s}'", .{definition.name.slice()});
        self.session.warn(1060, true, "Duplicate column name");
        return;
    }
    // Existing rows get MySQL's implicit default of a NOT NULL column.
    const implicit = definition.not_null and definition.default_first == 0 and !definition.auto_increment and definition.generated_first == 0;
    try alterHead(self, table);
    try self.put("ADD COLUMN ");
    if (implicit) {
        var nullable = definition.*;
        nullable.not_null = false;
        try putColumn(self, table.name.slice(), &nullable, null);
        try self.put(" DEFAULT ");
        try implicitText(self, definition);
        try self.put(" NOT NULL");
        try self.endStep(.main);
        try alterHead(self, table);
        try self.put("ALTER COLUMN ");
        try self.putName(definition.name.slice());
        try self.put(" DROP DEFAULT");
        try self.endStep(.side);
    } else {
        try putColumn(self, table.name.slice(), definition, null);
        if (definition.primary) try self.put(" PRIMARY KEY");
        try self.endStep(.main);
    }
    try inlineKeys(self, table, definition);
    if (definition.comment != 0) try comment(self, table, definition.name.slice(), definition.comment);
    if (definition.moved) self.session.warn(1105, false, "FIRST and AFTER do not change the order of columns here");
}

fn implicitText(self: *Translator, definition: *const Definition) Error!void {
    switch (definition.ty.class) {
        .integer, .decimal, .float => try self.put("0"),
        .enumeration => try self.putString(std.mem.trimEnd(u8, try self.stringAt(definition.labels), " ")),
        .date, .datetime, .timestamp => try self.put("'-infinity'"),
        .time => try self.put("'00:00:00'"),
        .json => try self.put("'null'"),
        else => try self.put("''"),
    }
}

fn renameColumn(self: *Translator, table: *const TableName, from: []const u8, to: []const u8) Error!void {
    if (std.mem.eql(u8, from, to)) return;
    try alterHead(self, table);
    try self.put("RENAME COLUMN ");
    try self.putName(from);
    try self.put(" TO ");
    try self.putName(to);
    try self.endStep(.main);
}

fn alterColumn(self: *Translator, table: *const TableName, definition: *const Definition, what: []const u8) Error!void {
    try alterHead(self, table);
    try self.put("ALTER COLUMN ");
    try self.putName(definition.name.slice());
    try self.put(what);
}

/// MODIFY and CHANGE: the column takes the new definition whole.
fn changeColumn(self: *Translator, table: *const TableName, definition: *const Definition) Error!void {
    const old = try existing(self, definition.old.slice());
    if (definition.generated_first != 0 or old.generated) return self.unsupported("change of a generated column (drop and add it)");
    try renameColumn(self, table, old.name, definition.name.slice());
    if (old.auto_increment and !definition.auto_increment) {
        try alterColumn(self, table, definition, " DROP IDENTITY");
        try self.endStep(.side);
    }
    if (old.has_default) {
        try alterColumn(self, table, definition, " DROP DEFAULT");
        try self.endStep(.side);
    }
    const target = definition.column();
    const same = std.mem.eql(u8, old.domain, definition.domain[0..definition.domain_len]) and old.ty.class == target.ty.class and definition.domain_len != 0 and !definition.string;
    if (!same) {
        try alterColumn(self, table, definition, " TYPE ");
        try putType(self, definition);
        try self.put(" USING ");
        const start = self.len;
        try self.putName(definition.name.slice());
        if (old.ty.class != target.ty.class) try self.assign(.{ .start = start, .ty = old.ty }, &target);
        try self.insertAt(start, "(");
        try self.put(")::");
        if (definition.domain_len != 0) {
            try self.putQualified(model.layer_schema, definition.domain[0..definition.domain_len]);
        } else try self.put(definition.base[0..definition.base_len]);
        try self.endStep(.main);
    }
    const not_null = definition.not_null or definition.primary or definition.auto_increment or old.primary;
    if (not_null != old.not_null) {
        try alterColumn(self, table, definition, if (not_null) " SET NOT NULL" else " DROP NOT NULL");
        try self.endStep(.main);
    }
    if (definition.default_first != 0) {
        try alterColumn(self, table, definition, " SET DEFAULT ");
        try putDefault(self, definition, &target);
        try self.endStep(.main);
    }
    if (definition.auto_increment and !old.auto_increment) {
        try alterColumn(self, table, definition, " ADD GENERATED BY DEFAULT AS IDENTITY");
        try self.endStep(.main);
        try advance(self, table, definition.name.slice(), 1);
    }
    if (definition.primary and !old.primary) {
        try alterHead(self, table);
        try self.put("ADD PRIMARY KEY (");
        try self.putName(definition.name.slice());
        try self.put(")");
        try self.endStep(.main);
    }
    if (definition.unique or (definition.primary and !old.primary)) try inlineKeys(self, table, definition);
    if (definition.comment != 0) try comment(self, table, definition.name.slice(), definition.comment);
    if (definition.moved) self.session.warn(1105, false, "FIRST and AFTER do not change the order of columns here");
}

/// Sets a sequence past the values the column holds.
fn advance(self: *Translator, table: *const TableName, column: []const u8, least: u64) Error!void {
    const start = self.len;
    try self.putTable(table);
    const qualified = self.len - start;
    var name: [280]u8 = undefined;
    if (qualified > name.len) return self.syntax();
    @memcpy(name[0..qualified], self.out[start..self.len]);
    self.len = start;
    try self.put("SELECT setval(pg_get_serial_sequence(");
    try self.putString(name[0..qualified]);
    try self.put(", ");
    try self.putString(column);
    try self.print("), greatest({d}, (SELECT coalesce(max(", .{least});
    try self.putName(column);
    try self.put("), 0) + 1 FROM ");
    try self.put(name[0..qualified]);
    try self.put("))::bigint, false)");
    try self.endStep(.side);
}

/// AUTO_INCREMENT = n.
fn restart(self: *Translator, table: *const TableName, slot: u32, value: u64) Error!void {
    // A column this statement made AUTO_INCREMENT comes first.
    for (self.definitions[0..self.definition_count]) |*definition| {
        if (definition.auto_increment) return advance(self, table, definition.name.slice(), @max(value, 1));
    }
    for (0..self.catalog.columns(self.catalog.ptr, slot)) |position| {
        var column: model.Column = .{};
        self.catalog.column(self.catalog.ptr, slot, position, &column);
        if (column.auto_increment) return advance(self, table, column.name, @max(value, 1));
    }
}

fn convertCollation(self: *Translator, table: *const TableName, slot: u32, name: []const u8) Error!void {
    try collation(self, name);
    for (0..self.catalog.columns(self.catalog.ptr, slot)) |position| {
        var column: model.Column = .{};
        self.catalog.column(self.catalog.ptr, slot, position, &column);
        if (column.ty.class != .string or eql(column.collation, name)) continue;
        // Its keys are over lower(...) or not: they would have to change.
        const was = column.ty.collation == .insensitive;
        if (was == Translator.binaryCollation(name)) {
            if (column.indexed) return self.unsupported("change between case-sensitive and case-insensitive collation of a key column (drop its keys first)");
        }
        try alterHead(self, table);
        try self.put("ALTER COLUMN ");
        try self.putName(column.name);
        try self.put(" TYPE ");
        if (column.domain.len != 0) try self.putQualified(model.layer_schema, column.domain) else if (column.length != 0) try self.print("varchar({d})", .{column.length}) else try self.put("text");
        try self.put(" COLLATE ");
        try self.putQualified(model.layer_schema, name);
        try self.endStep(.main);
    }
}
