//! MySQL's INSERT, REPLACE, UPDATE and DELETE as PostgreSQL text
//! (dialect-only): ON DUPLICATE KEY UPDATE over every unique key, VALUES()
//! and row aliases, INSERT ... SET, multi-table forms through one source
//! query of row addresses, ORDER BY and LIMIT, ON UPDATE CURRENT_TIMESTAMP.
const std = @import("std");
const types = @import("types.sig");
const model = @import("mysql_types.sig");
const translate = @import("mysql_translate.sig");
const calls = @import("mysql_calls.sig");

const Translator = translate.Translator;
const Expr = translate.Expr;
const Name = Translator.Name;
const TableName = Translator.TableName;
const Error = types.Error;
const eql = std.ascii.eqlIgnoreCase;

/// Most target columns of one statement.
const target_columns = 256;
/// Most target tables of a multi-table UPDATE or DELETE.
const target_tables = 8;

fn column(self: *Translator, table: u32, index: usize) model.Column {
    var out: model.Column = .{};
    self.catalog.column(self.catalog.ptr, table, index, &out);
    return out;
}

fn findColumn(self: *Translator, table: u32, name: []const u8) Error!usize {
    for (0..self.catalog.columns(self.catalog.ptr, table)) |index| {
        if (eql(column(self, table, index).name, name)) return index;
    }
    return self.fail(error.ColumnNotFound, "Unknown column '{s}' in 'field list'", .{name});
}

/// What a NOT NULL column without a default gets outside strict mode.
fn implicitDefault(self: *Translator, target: *const model.Column) Error!void {
    switch (target.ty.class) {
        .integer, .decimal, .float => try self.put("0"),
        .enumeration => {
            var labels = self.labelsOf(target.ty.domain);
            try self.put("'");
            try self.put(labels.next() orelse "");
            try self.put("'");
        },
        .date, .datetime, .timestamp => try self.put("'-infinity'"),
        .time => try self.put("'00:00:00'"),
        .json => try self.put("'null'"),
        else => try self.put("''"),
    }
}

const Targets = struct {
    indexes: [target_columns]u16 = undefined,
    count: usize = 0,
    /// The statement's own columns; the rest get implicit defaults.
    given: usize = 0,

    fn add(targets: *Targets, self: *Translator, index: usize) Error!void {
        if (targets.count == targets.indexes.len) return self.fail(error.ColumnCapacity, "too many columns in one INSERT (maximum {d})", .{target_columns});
        targets.indexes[targets.count] = @intCast(index);
        targets.count += 1;
    }

    fn has(targets: *const Targets, index: usize) bool {
        for (targets.indexes[0..targets.count]) |existing| if (existing == index) return true;
        return false;
    }
};

/// Adds the NOT NULL columns the statement leaves out and that have no
/// default: an error in strict mode, a value of MySQL's own otherwise.
fn missingColumns(self: *Translator, table: u32, targets: *Targets) Error!void {
    targets.given = targets.count;
    for (0..self.catalog.columns(self.catalog.ptr, table)) |index| {
        const target = column(self, table, index);
        if (targets.has(index) or !target.not_null or target.has_default or target.auto_increment or target.generated) continue;
        if (self.session.mode.strict) return self.fail(error.NotNullViolation, "Field '{s}' doesn't have a default value", .{target.name});
        self.session.warn(1364, false, "Field doesn't have a default value");
        try targets.add(self, index);
    }
}

fn putColumns(self: *Translator, table: u32, targets: *const Targets) Error!void {
    try self.put(" (");
    for (targets.indexes[0..targets.count], 0..) |index, position| {
        if (position != 0) try self.put(", ");
        try self.putName(column(self, table, index).name);
    }
    try self.put(")");
}

/// One value of a VALUES row or of SET.
fn value(self: *Translator, target: *const model.Column) Error!void {
    if (self.isWord("DEFAULT") and !self.symbolAt(self.at + 1, .lparen)) {
        self.at += 1;
        return self.put("DEFAULT");
    }
    if (self.isWord("DEFAULT")) {
        // DEFAULT(c) of the column itself
        self.at += 2;
        var name: Name = .{};
        try self.takeName(&name);
        try self.expectSymbol(.rparen);
        if (!eql(name.slice(), target.name)) return self.unsupported("DEFAULT() of another column");
        return self.put("DEFAULT");
    }
    try self.assign(try self.expression(), target);
}

pub fn insert(self: *Translator) Error!void {
    const replace = self.isWord("REPLACE");
    self.at += 1;
    var ignore = false;
    while (true) {
        if (self.takeWord("IGNORE")) ignore = true else if (!(self.takeWord("LOW_PRIORITY") or self.takeWord("DELAYED") or self.takeWord("HIGH_PRIORITY"))) break;
    }
    _ = self.takeWord("INTO");
    var name: TableName = .{};
    try self.takeTable(&name);
    const table = name.slot orelse return self.noTable(&name);
    self.target = table;
    if (self.isWord("PARTITION")) return self.unsupported("PARTITION selection");
    // IGNORE turns the strict mode's errors into warnings.
    const strict = self.session.mode.strict;
    if (ignore) self.session.mode.strict = false;
    defer self.session.mode.strict = strict;

    // The upsert decides how conflicts are met; it stands after the rows.
    const upsert_at = findUpsert(self);
    if (replace and upsert_at != null) return self.syntax();
    try self.put(if (replace) "INSERT OR REPLACE INTO " else if (ignore and upsert_at == null) "INSERT OR IGNORE INTO " else "INSERT INTO ");
    try self.putTable(&name);

    var targets: Targets = .{};
    var listed = false;
    if (self.isSymbol(.lparen) and !self.queryAt(self.at)) {
        listed = true;
        self.at += 1;
        while (!self.isSymbol(.rparen)) {
            var target: Name = .{};
            try self.takeName(&target);
            while (self.takeSymbol(.dot)) try self.takeName(&target);
            const index = try findColumn(self, table, target.slice());
            if (targets.has(index)) return self.fail(error.DuplicateColumn, "Column '{s}' specified twice", .{target.slice()});
            try targets.add(self, index);
            if (!self.takeSymbol(.comma)) break;
        }
        try self.expectSymbol(.rparen);
        // `()` with VALUES () means every default.
        if (targets.count == 0) listed = false;
    }
    if (self.takeWord("SET")) {
        if (listed) return self.syntax();
        const first = self.at;
        while (true) {
            var target: Name = .{};
            try self.takeName(&target);
            while (self.takeSymbol(.dot)) try self.takeName(&target);
            const index = try findColumn(self, table, target.slice());
            if (targets.has(index)) return self.fail(error.DuplicateColumn, "Column '{s}' specified twice", .{target.slice()});
            try targets.add(self, index);
            if (!self.isSymbol(.eq) and !self.isSymbol(.assign)) return self.syntax();
            self.at = try skipValue(self, self.at + 1);
            if (!self.takeSymbol(.comma)) break;
        }
        try missingColumns(self, table, &targets);
        try putColumns(self, table, &targets);
        try self.put(" VALUES (");
        self.at = first;
        for (targets.indexes[0..targets.given], 0..) |index, position| {
            if (position != 0) {
                try self.put(", ");
                self.at += 1;
            }
            while (!self.isSymbol(.eq) and !self.isSymbol(.assign)) self.at += 1;
            self.at += 1;
            const target = column(self, table, index);
            try value(self, &target);
        }
        for (targets.indexes[targets.given..targets.count]) |index| {
            const target = column(self, table, index);
            try self.put(", ");
            try implicitDefault(self, &target);
        }
        try self.put(")");
        try rowAlias(self);
    } else if ((self.isWord("VALUES") or self.isWord("VALUE")) and !self.wordAt(self.at + 1, "ROW")) {
        self.at += 1;
        const every = !listed and self.isSymbol(.lparen) and self.symbolAt(self.at + 1, .rparen);
        if (!listed and !every) for (0..self.catalog.columns(self.catalog.ptr, table)) |index| try targets.add(self, index);
        if (every or listed) try missingColumns(self, table, &targets) else targets.given = targets.count;
        if (targets.count == 0) {
            // INSERT INTO t () VALUES (), (): one DEFAULT for each row.
            try targets.add(self, 0);
            try putColumns(self, table, &targets);
            targets.count = 0;
        } else try putColumns(self, table, &targets);
        try self.put(" VALUES ");
        var rows: usize = 0;
        while (true) {
            rows += 1;
            const row_start = self.len;
            try self.expectSymbol(.lparen);
            try self.put("(");
            var count: usize = 0;
            while (!self.isSymbol(.rparen)) {
                if (count == targets.given) return wrongCount(self, rows);
                if (count != 0) try self.put(", ");
                const target = column(self, table, targets.indexes[count]);
                try value(self, &target);
                count += 1;
                if (!self.takeSymbol(.comma)) break;
            }
            try self.expectSymbol(.rparen);
            if (count != targets.given) return wrongCount(self, rows);
            for (targets.indexes[targets.given..targets.count]) |index| {
                const target = column(self, table, index);
                if (count != 0) try self.put(", ");
                try implicitDefault(self, &target);
                count += 1;
            }
            if (count == 0) try self.put("DEFAULT");
            try self.put(")");
            if (self.split_rows and upsert_at != null) {
                // Each row its own statement: a later row may meet an
                // earlier one's key.
                const resume_at = self.at;
                self.at = upsert_at.?;
                try rowAliasAt(self, upsert_at.?);
                try upsert(self, table, &name);
                const more = self.symbolAt(resume_at, .comma);
                const head = row_start - self.step_start;
                if (head > self.temp.len) return self.fail(error.ProgramLimitExceeded, "the statement is too long", .{});
                @memcpy(self.temp[0..head], self.out[self.step_start..row_start]);
                try self.endStep(.row);
                if (!more) {
                    self.at = upsert_at.?;
                    try skipUpsert(self);
                    return self.expectEnd();
                }
                try self.put(self.temp[0..head]);
                self.at = resume_at + 1;
                continue;
            }
            if (!self.takeSymbol(.comma)) break;
            try self.put(", ");
        }
        self.upsert_rows = if (upsert_at != null) rows else 0;
        try rowAlias(self);
    } else {
        if (!listed) for (0..self.catalog.columns(self.catalog.ptr, table)) |index| {
            if (!column(self, table, index).generated) try targets.add(self, index);
        };
        targets.given = targets.count;
        try putColumns(self, table, &targets);
        try self.put(" ");
        try insertQuery(self, table, &targets);
    }
    if (upsert_at != null) try upsert(self, table, &name);
    try self.expectEnd();
    try self.endStep(.main);
}

fn wrongCount(self: *Translator, row: usize) Error {
    return self.fail(error.Syntax, "Column count doesn't match value count at row {d}", .{row});
}

/// The token of ON DUPLICATE, outside every parenthesis.
fn findUpsert(self: *const Translator) ?usize {
    var depth: usize = 0;
    var index = self.at;
    while (index < self.token_count) : (index += 1) {
        if (self.symbolAt(index, .lparen)) depth += 1;
        if (self.symbolAt(index, .rparen)) depth -|= 1;
        if (depth == 0 and self.wordAt(index, "ON") and self.wordAt(index + 1, "DUPLICATE")) return index;
    }
    return null;
}

/// The token after an expression: the next comma, ON or end outside every
/// parenthesis.
fn skipValue(self: *const Translator, first: usize) Error!usize {
    var depth: usize = 0;
    var index = first;
    while (index < self.token_count) : (index += 1) {
        if (self.symbolAt(index, .lparen)) depth += 1;
        if (self.symbolAt(index, .rparen)) {
            if (depth == 0) return index;
            depth -= 1;
        }
        if (depth != 0) continue;
        if (self.symbolAt(index, .comma) or self.symbolAt(index, .semicolon)) return index;
        if (self.wordAt(index, "ON") or self.wordAt(index, "WHERE") or self.wordAt(index, "ORDER") or self.wordAt(index, "LIMIT")) return index;
        // INSERT ... SET a = 1 AS new
        if (self.wordAt(index, "AS") and self.isName(index + 1)) return index;
    }
    return index;
}

/// `AS new` after the rows: the inserted row's name in the upsert.
fn rowAlias(self: *Translator) Error!void {
    if (!self.takeWord("AS")) return;
    if (!self.isName(self.at)) return self.syntax();
    self.row_alias = plainName(self, self.at) orelse return self.unsupported("quoted row alias with escapes");
    self.at += 1;
    if (self.isSymbol(.lparen)) return self.unsupported("column aliases in a row alias");
}

/// The same, read backwards from the upsert.
fn rowAliasAt(self: *Translator, upsert_at: usize) Error!void {
    if (upsert_at >= 2 and self.wordAt(upsert_at - 2, "AS") and self.isName(upsert_at - 1)) {
        self.row_alias = plainName(self, upsert_at - 1) orelse return self.unsupported("quoted row alias with escapes");
    } else if (upsert_at > 0 and self.symbolAt(upsert_at - 1, .rparen)) {
        // VALUES (...) AS new(a, b)
        var index = upsert_at - 1;
        while (index > 2 and !self.symbolAt(index, .lparen)) index -= 1;
        if (index > 2 and self.wordAt(index - 2, "AS")) return self.unsupported("column aliases in a row alias");
    }
}

fn plainName(self: *const Translator, index: usize) ?[]const u8 {
    const raw = self.text(index);
    if (self.tokens[index].kind != .quoted) return raw;
    const inner = raw[1 .. raw.len - 1];
    return if (std.mem.indexOfScalar(u8, inner, raw[0]) != null) null else inner;
}

/// INSERT ... SELECT: the query's columns converted to their targets'.
fn insertQuery(self: *Translator, table: u32, targets: *const Targets) Error!void {
    const start = self.len;
    const first = self.column_count;
    if (self.isSymbol(.lparen) and self.queryAt(self.at)) {
        self.at += 1;
        try self.query(false);
        try self.expectSymbol(.rparen);
    } else try self.query(false);
    const made = self.column_count - first;
    if (made != targets.count) return wrongCount(self, 1);
    var differs = false;
    for (targets.indexes[0..made], self.columns[first..][0..made]) |index, *source| {
        const target = column(self, table, index);
        differs = differs or !assignable(source.ty.class, target.ty.class);
        differs = differs or (!self.session.mode.strict and (target.length != 0 or target.low != target.high));
        differs = differs or target.stripped();
    }
    if (!differs) return;
    const end = self.len;
    try self.put("SELECT ");
    for (targets.indexes[0..made], 0..) |index, position| {
        if (position != 0) try self.put(", ");
        const target = column(self, table, index);
        const at = self.len;
        const source = self.columns[first + position].ty;
        try self.print("\"${d}\"", .{position + 1});
        try self.assign(.{ .start = at, .ty = source }, &target);
        // A bare NULL or parameter is text in a subquery, which the
        // column's type may not take.
        if (source.class == .param or source.class == .null_value) try castTo(self, at, &target);
    }
    try self.put(" FROM (");
    std.mem.rotate(u8, self.out[start..self.len], end - start);
    try self.put(") AS \"$insert\"(");
    for (0..made) |position| {
        if (position != 0) try self.put(", ");
        try self.print("\"${d}\"", .{position + 1});
    }
    try self.put(")");
}

/// Whether PostgreSQL's assignment cast is MySQL's conversion.
fn assignable(source: model.Class, target: model.Class) bool {
    if (source == target) return source != .enumeration and source != .set;
    if (source == .null_value or source == .param or source == .unknown) return true;
    if (source.number() and target.number()) return true;
    return (source == .date and target == .datetime) or (source == .datetime and target == .date);
}

/// ON DUPLICATE KEY UPDATE.
fn upsert(self: *Translator, table: u32, name: *const TableName) Error!void {
    if (!self.takeWords("ON", "DUPLICATE")) return self.syntax();
    try self.expectWord("KEY");
    try self.expectWord("UPDATE");
    try self.put(" ON CONFLICT DO UPDATE SET ");
    self.upsert = true;
    defer self.upsert = false;
    const frame = try self.openFrame();
    defer self.closeFrame(frame);
    const relation = try self.addRelation(name.name.slice());
    relation.table = table;
    try assignments(self, table, name.name.slice());
    self.assigned_count = 0;
}

fn skipUpsert(self: *Translator) Error!void {
    self.at += 4;
    while (true) {
        self.at = try skipValue(self, self.at);
        if (!self.takeSymbol(.comma)) return;
    }
}

/// `c = expr, ...` for one table, and its ON UPDATE CURRENT_TIMESTAMP
/// columns. Later assignments read the values of earlier ones.
fn assignments(self: *Translator, table: u32, alias: []const u8) Error!void {
    self.assigned_count = 0;
    var count: usize = 0;
    while (true) : (count += 1) {
        if (count != 0) try self.put(", ");
        var name: Name = .{};
        try self.takeName(&name);
        while (self.takeSymbol(.dot)) try self.takeName(&name);
        const index = try findColumn(self, table, name.slice());
        const target = column(self, table, index);
        if (!self.takeSymbol(.eq)) try self.expectSymbol(.assign);
        try self.putName(target.name);
        try self.put(" = ");
        const start = self.len;
        try value(self, &target);
        if (self.assigned_count == self.assigned.len) return self.fail(error.ColumnCapacity, "too many assignments in one statement (maximum {d})", .{self.assigned.len});
        self.assigned[self.assigned_count] = .{ .column = @intCast(index), .start = start, .end = self.len };
        self.assigned_count += 1;
        if (!self.takeSymbol(.comma)) break;
    }
    // Columns ON UPDATE CURRENT_TIMESTAMP change when another one does.
    for (0..self.catalog.columns(self.catalog.ptr, table)) |index| {
        const target = column(self, table, index);
        if (!target.on_update) continue;
        var explicit = false;
        for (self.assigned[0..self.assigned_count]) |*done| explicit = explicit or done.column == index;
        if (explicit) continue;
        try self.put(", ");
        try self.putName(target.name);
        try self.put(" = CASE WHEN ");
        for (self.assigned[0..self.assigned_count], 0..) |*done, position| {
            if (position != 0) try self.put(" OR ");
            try self.putName(alias);
            try self.put(".");
            try self.putName(column(self, table, done.column).name);
            try self.put(" IS DISTINCT FROM (");
            const size = done.end - done.start;
            if (size > self.temp.len) return self.fail(error.ProgramLimitExceeded, "an expression is too long", .{});
            @memcpy(self.temp[0..size], self.out[done.start..done.end]);
            if (std.mem.eql(u8, self.temp[0..size], "DEFAULT")) try self.put(if (column(self, table, done.column).has_default) column(self, table, done.column).default_text else "NULL") else try self.put(self.temp[0..size]);
            try self.put(")");
        }
        try self.put(" THEN ");
        _ = try calls.clock(self, self.len, .now, target.precision);
        try self.put(" ELSE ");
        try self.putName(alias);
        try self.put(".");
        try self.putName(target.name);
        try self.put(" END");
    }
}

/// Whether the table references are one plain table.
fn single(self: *const Translator, first: usize, end: usize) bool {
    var index = first;
    while (index < end) : (index += 1) {
        if (self.symbolAt(index, .comma) or self.symbolAt(index, .lparen) or self.wordAt(index, "JOIN") or self.wordAt(index, "STRAIGHT_JOIN")) return false;
    }
    return true;
}

fn findWord(self: *const Translator, first: usize, word: []const u8) ?usize {
    var depth: usize = 0;
    var index = first;
    while (index < self.token_count) : (index += 1) {
        if (self.symbolAt(index, .lparen)) depth += 1;
        if (self.symbolAt(index, .rparen)) depth -|= 1;
        if (depth == 0 and self.wordAt(index, word) and !(index > first and self.symbolAt(index - 1, .dot))) return index;
    }
    return null;
}

/// The single target table of UPDATE or DELETE with its alias.
const Single = struct {
    name: TableName = .{},
    alias: Name = .{},

    fn read(target: *Single, self: *Translator) Error!u32 {
        try self.takeTable(&target.name);
        const table = target.name.slot orelse return self.noTable(&target.name);
        target.alias = target.name.name;
        if (self.takeWord("AS")) try self.takeName(&target.alias) else if (self.isName(self.at) and !self.reserved(self.at)) try self.takeName(&target.alias);
        return table;
    }

    fn put(target: *const Single, self: *Translator) Error!void {
        try self.putTable(&target.name);
        try self.put(" AS ");
        try self.putName(target.alias.slice());
    }
};

/// WHERE, ORDER BY and LIMIT of a single-table UPDATE or DELETE.
fn restriction(self: *Translator, target: *const Single) Error!void {
    const limited = findWord(self, self.at, "LIMIT") != null;
    if (limited) {
        // The rows are chosen, and locked, by their address.
        try self.put(" WHERE ");
        try self.putName(target.alias.slice());
        try self.put(".ctid IN (SELECT ");
        try self.putName(target.alias.slice());
        try self.put(".ctid FROM ");
        try target.put(self);
    }
    if (self.takeWord("WHERE")) {
        try self.put(" WHERE ");
        try self.convert(try self.expression(), .boolean);
    }
    if (self.takeWords("ORDER", "BY")) {
        // Without LIMIT every row is changed: the order does not matter.
        const from = self.len;
        try self.put(" ORDER BY ");
        while (true) {
            try self.orderKey(try self.expression());
            try self.direction(false);
            if (!self.takeSymbol(.comma)) break;
            try self.put(", ");
        }
        if (!limited) self.len = from;
    }
    if (limited) {
        try self.limitClause();
        try self.put(" FOR UPDATE)");
    }
}

pub fn update(self: *Translator) Error!void {
    self.at += 1;
    var ignore = false;
    while (true) {
        if (self.takeWord("IGNORE")) ignore = true else if (!self.takeWord("LOW_PRIORITY")) break;
    }
    const strict = self.session.mode.strict;
    if (ignore) self.session.mode.strict = false;
    defer self.session.mode.strict = strict;
    const first = self.at;
    const set = findWord(self, first, "SET") orelse {
        self.at = self.token_count - 1;
        return self.syntax();
    };
    if (!single(self, first, set)) return updateJoined(self, first, set, ignore);
    var target: Single = .{};
    const table = try target.read(self);
    self.target = table;
    try self.expectWord("SET");
    try self.put(if (ignore) "UPDATE OR IGNORE " else "UPDATE ");
    try target.put(self);
    try self.put(" SET ");
    const frame = try self.openFrame();
    defer self.closeFrame(frame);
    const relation = try self.addRelation(target.alias.slice());
    relation.table = table;
    try assignments(self, table, target.alias.slice());
    self.assigned_count = 0;
    try restriction(self, &target);
    try self.expectEnd();
    try self.endStep(.main);
}

const Joined = struct {
    /// Relation index and catalog slot of each target table.
    relations: [target_tables]u16 = undefined,
    tables: [target_tables]u32 = undefined,
    count: usize = 0,

    fn add(self: *Joined, translator: *Translator, relation: u16) Error!usize {
        for (self.relations[0..self.count], 0..) |existing, index| if (existing == relation) return index;
        if (self.count == target_tables) return translator.fail(error.ProgramLimitExceeded, "too many target tables (maximum {d})", .{target_tables});
        self.relations[self.count] = relation;
        self.tables[self.count] = translator.relations[relation].table;
        self.count += 1;
        return self.count - 1;
    }
};

/// `"schema"."table"` of a catalog slot.
fn putSlot(self: *Translator, slot: u32) Error!void {
    try self.putName(self.catalog.schema(self.catalog.ptr, slot));
    try self.put(".");
    try self.putName(self.catalog.table_name(self.catalog.ptr, slot));
}

/// UPDATE of joined tables: one source query yields each target row's
/// address and the new values; every target is updated once from it.
fn updateJoined(self: *Translator, first: usize, set: usize, ignore: bool) Error!void {
    const frame = try self.openFrame();
    defer self.closeFrame(frame);
    self.at = first;
    const start = self.len;
    try self.put(" FROM ");
    try self.tableReferences();
    if (self.at != set) return self.syntax();
    const where = findWord(self, set, "WHERE");
    if (where) |position| {
        self.at = position + 1;
        try self.put(" WHERE ");
        try self.convert(try self.expression(), .boolean);
        try self.expectEnd();
    }
    if (findWord(self, set, "LIMIT") != null or (where == null and findWord(self, set, "ORDER") != null)) return self.fail(error.Syntax, "Incorrect usage of UPDATE and ORDER BY or LIMIT", .{});
    const items = self.len;
    var joined: Joined = .{};
    var owners: [128]u8 = undefined;
    var columns: [128]u16 = undefined;
    var count: usize = 0;
    self.at = set + 1;
    while (true) {
        var name: Name = .{};
        var qualifier: Name = .{};
        var qualified = false;
        try self.takeName(&name);
        while (self.takeSymbol(.dot)) {
            qualifier = name;
            qualified = true;
            try self.takeName(&name);
        }
        const found = self.resolve(if (qualified) qualifier.slice() else null, name.slice()) orelse
            return self.fail(error.ColumnNotFound, "Unknown column '{s}' in 'field list'", .{name.slice()});
        if (found.ambiguous) return self.fail(error.AmbiguousColumn, "Column '{s}' in field list is ambiguous", .{name.slice()});
        const relation = &self.relations[found.relation];
        if (relation.table == std.math.maxInt(u32)) return self.fail(error.WrongObjectType, "The target table {s} of the UPDATE is not updatable", .{relation.name[0..relation.len]});
        if (count == owners.len) return self.fail(error.ColumnCapacity, "too many assignments in one statement (maximum {d})", .{owners.len});
        owners[count] = @intCast(try joined.add(self, found.relation));
        columns[count] = found.column;
        if (!self.takeSymbol(.eq)) try self.expectSymbol(.assign);
        const target = column(self, relation.table, found.column);
        if (self.isWord("DEFAULT") and !self.symbolAt(self.at + 1, .lparen)) return self.unsupported("DEFAULT in a multi-table UPDATE");
        try self.put(", ");
        const at = self.len;
        try self.assign(try self.expression(), &target);
        // A bare literal has no type of its own in a subquery.
        if (target.ty.class != .unknown) try castTo(self, at, &target);
        try self.print(" AS \"$v{d}\"", .{count});
        count += 1;
        if (!self.takeSymbol(.comma)) break;
    }
    if (where == null) try self.expectEnd() else if (self.at != where.?) return self.syntax();
    // Addresses first, then the values.
    const values = self.len;
    for (joined.relations[0..joined.count], 0..) |relation, index| {
        if (index != 0) try self.put(", ");
        try self.putName(self.relations[relation].name[0..self.relations[relation].len]);
        try self.print(".ctid AS \"$c{d}\"", .{index});
    }
    std.mem.rotate(u8, self.out[items..self.len], values - items);
    try self.insertAt(items, "SELECT ");
    std.mem.rotate(u8, self.out[start..self.len], items - start);
    if (joined.count > 1) {
        try self.insertAt(start, "WITH \"$s\" AS MATERIALIZED (");
        try self.put(")");
    }
    for (0..joined.count) |which| {
        const last = which + 1 == joined.count;
        const table = joined.tables[which];
        const source_len = self.len - start;
        if (joined.count == 1) {} else if (!last) try self.print(", \"$u{d}\" AS (", .{which}) else try self.put(" ");
        try self.put(if (ignore) "UPDATE OR IGNORE " else "UPDATE ");
        try putSlot(self, table);
        try self.put(" AS \"$t\" SET ");
        var assigned: usize = 0;
        for (owners[0..count], columns[0..count], 0..) |owner, index, position| {
            if (owner != which) continue;
            if (assigned != 0) try self.put(", ");
            try self.putName(column(self, table, index).name);
            try self.print(" = \"$s\".\"$v{d}\"", .{position});
            assigned += 1;
        }
        for (0..self.catalog.columns(self.catalog.ptr, table)) |index| {
            const target = column(self, table, index);
            if (!target.on_update) continue;
            var explicit = false;
            for (owners[0..count], columns[0..count]) |owner, other| explicit = explicit or (owner == which and other == index);
            if (explicit) continue;
            try self.put(", ");
            try self.putName(target.name);
            try self.put(" = CASE WHEN ");
            var compared: usize = 0;
            for (owners[0..count], columns[0..count], 0..) |owner, other, position| {
                if (owner != which) continue;
                if (compared != 0) try self.put(" OR ");
                compared += 1;
                try self.put("\"$t\".");
                try self.putName(column(self, table, other).name);
                try self.print(" IS DISTINCT FROM \"$s\".\"$v{d}\"", .{position});
            }
            try self.put(" THEN ");
            _ = try calls.clock(self, self.len, .now, target.precision);
            try self.put(" ELSE \"$t\".");
            try self.putName(target.name);
            try self.put(" END");
        }
        // A row several source rows match is updated once.
        try self.print(" FROM (SELECT DISTINCT ON (\"$c{d}\") * FROM ", .{which});
        if (joined.count == 1) {
            // The source query stands before this text: it goes last.
            try self.put("(");
            std.mem.rotate(u8, self.out[start..self.len], source_len);
            try self.put(") AS \"$q\"");
        } else try self.put("\"$s\"");
        try self.print(") AS \"$s\" WHERE \"$t\".ctid = \"$s\".\"$c{d}\"", .{which});
        if (!last) try self.put(" RETURNING 1)");
    }
    self.at = self.token_count - 1;
    try self.endStep(.main);
}

/// Gives a multi-table UPDATE's value its column's type.
fn castTo(self: *Translator, at: usize, target: *const model.Column) Error!void {
    const cast: []const u8 = switch (target.ty.class) {
        .integer => ")::bigint",
        .decimal => ")::numeric",
        .float => ")::float8",
        .string, .enumeration, .set => ")::text",
        .date => ")::date",
        .datetime => ")::timestamp",
        .timestamp => ")::timestamptz",
        .time => ")::time",
        .json => ")::jsonb",
        .binary => ")::bytea",
        else => return,
    };
    _ = try self.wrap(at, self.len, "(", cast);
}

pub fn delete(self: *Translator) Error!void {
    self.at += 1;
    while (self.takeWord("LOW_PRIORITY") or self.takeWord("QUICK")) {}
    if (self.isWord("IGNORE")) return self.unsupported("DELETE IGNORE");
    const from = self.takeWord("FROM");
    const first = self.at;
    // DELETE FROM t ... | DELETE t1, t2 FROM refs | DELETE FROM t1, t2 USING refs
    const using = if (from) findWord(self, first, "USING") else null;
    var stop = self.token_count;
    for ([_][]const u8{ "WHERE", "ORDER", "LIMIT" }) |word| if (findWord(self, first, word)) |position| {
        stop = @min(stop, position);
    };
    if (from and (using == null or using.? > stop)) {
        var target: Single = .{};
        const table = try target.read(self);
        self.target = table;
        try self.put("DELETE FROM ");
        try target.put(self);
        const frame = try self.openFrame();
        defer self.closeFrame(frame);
        const relation = try self.addRelation(target.alias.slice());
        relation.table = table;
        try restriction(self, &target);
        try self.expectEnd();
        return self.endStep(.main);
    }
    const refs = if (from) using.? else findWord(self, first, "FROM") orelse return self.syntax();
    const frame = try self.openFrame();
    defer self.closeFrame(frame);
    self.at = refs + 1;
    const start = self.len;
    try self.put(" FROM ");
    try self.tableReferences();
    if (self.takeWord("WHERE")) {
        try self.put(" WHERE ");
        try self.convert(try self.expression(), .boolean);
    }
    try self.expectEnd();
    const items = self.len;
    var joined: Joined = .{};
    self.at = first;
    try self.put("SELECT ");
    while (true) {
        var name: Name = .{};
        try self.takeName(&name);
        while (self.takeSymbol(.dot)) {
            if (self.takeSymbol(.star)) break;
            try self.takeName(&name);
        }
        const found: ?u16 = for (self.relations[self.frames[frame].relations..self.relation_count], self.frames[frame].relations..) |*relation, index| {
            if (relation.table != std.math.maxInt(u32) and eql(relation.name[0..relation.len], name.slice())) break @intCast(index);
        } else null;
        const which = try joined.add(self, found orelse return self.fail(error.TableNotFound, "Unknown table '{s}' in MULTI DELETE", .{name.slice()}));
        if (which + 1 == joined.count) {
            if (which != 0) try self.put(", ");
            try self.putName(name.slice());
            try self.print(".ctid AS \"$c{d}\"", .{which});
        }
        if (!self.takeSymbol(.comma)) break;
    }
    if (self.at != refs) return self.syntax();
    std.mem.rotate(u8, self.out[start..self.len], items - start);
    self.at = self.token_count - 1;
    if (joined.count == 1) {
        const size = self.len - start;
        try self.put("DELETE FROM ");
        try putSlot(self, joined.tables[0]);
        try self.put(" WHERE ctid IN (");
        std.mem.rotate(u8, self.out[start..self.len], size);
        try self.put(")");
        return self.endStep(.main);
    }
    try self.insertAt(start, "WITH \"$s\" AS MATERIALIZED (");
    try self.put(")");
    for (joined.tables[0..joined.count], 0..) |table, which| {
        const last = which + 1 == joined.count;
        if (last) try self.put(" ") else try self.print(", \"$d{d}\" AS (", .{which});
        try self.put("DELETE FROM ");
        try putSlot(self, table);
        try self.print(" WHERE ctid IN (SELECT \"$c{d}\" FROM \"$s\")", .{which});
        if (!last) try self.put(" RETURNING 1)");
    }
    try self.endStep(.main);
}
