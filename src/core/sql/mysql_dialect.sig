//! Runs MySQL statements on the engine (dialect-only, opt-in with
//! Config.mysql_dialect; docs/SQL_MYSQL_DIALECT.md).
//!
//! A MySQL statement is translated to one or more PostgreSQL statements
//! (mysql_translate.sig) and those run through the connection's ordinary
//! path with Session.mysql set. This file joins the two: the translator's
//! view of the catalog, the order and atomicity of the steps, transaction
//! control, and what the session remembers afterwards.
//!
//! All storage is the Workspace the embedding program owns; one statement
//! uses it at a time, under the store's writer gate. Nothing here runs for
//! a PostgreSQL or TDS connection.
const std = @import("std");
const types = @import("types.sig");
const value_module = @import("value.sig");
const ruleutils = @import("ruleutils.sig");
const dates = @import("mysql_datetime.sig");
const functions = @import("mysql_functions.sig");
const session_module = @import("mysql_session.sig");
const model = @import("mysql_types.sig");
const translate = @import("mysql_translate.sig");
const codes = @import("mysql_codes.sig");
const show = @import("mysql_show.sig");

const class_relation = 1259;
const public_namespace = 2200;
/// Text one host function call may make.
const scratch_bytes = 256 * 1024;
const savepoint = "\"$mysql\"";

pub fn Layer(comptime Raw: type) type {
    return struct {
        pub const Session = session_module.Session;

        /// One connection's session. They live outside the connections, so
        /// a PostgreSQL connection is no larger for them.
        pub const SessionSlot = struct {
            taken: std.atomic.Value(bool) = .init(false),
            session: Session = .{},
        };

        const Objects = @FieldType(Raw, "catalog_objects");
        const Report = Raw.MessageReport;

        /// The memory of the statement at hand.
        pub const Workspace = struct {
            translator: translate.Translator,
            sessions: []SessionSlot,
            adapter: Adapter,
            host: functions.Host,
            hook: value_module.HostFunctionHook,
            scratch: [scratch_bytes]u8,
            /// The session as it was before a Describe.
            session: Session,
            /// The error report while an undo runs.
            report: [4096]u8,

            /// Prepares the few fields that outlive a statement. The rest
            /// is written before it is read.
            /// `sessions` has one entry for each MySQL connection there can
            /// be; a connection takes one with its first statement.
            pub fn init(self: *Workspace, sessions: []SessionSlot) void {
                self.sessions = sessions;
                for (sessions) |*slot| slot.taken = .init(false);
            }
        };

        // ---- the catalog ------------------------------------------------

        const Adapter = struct {
            raw: *Raw,
            snap: Raw.Snapshot,
            schema_name: [64]u8 = undefined,
            other_name: [64]u8 = undefined,

            fn catalog(self: *Adapter) model.Catalog {
                return .{
                    .ptr = @ptrCast(self),
                    .find = &find,
                    .table_name = &tableName,
                    .schema = &schema,
                    .relkind = &relkind,
                    .columns = &columns,
                    .column = &column,
                    .index = &index,
                    .schema_exists = &schemaExists,
                    .domain_exists = &domainExists,
                    .collation_exists = &collationExists,
                    .sequence_exists = &sequenceExists,
                    .column_type = &columnType,
                    .comment = &comment,
                    .key = &key,
                    .waiting = &waiting,
                    .referencing = &referencing,
                    .labels = &labels,
                };
            }

            fn of(ptr: *anyopaque) *Adapter {
                return @ptrCast(@alignCast(ptr));
            }

            fn namespaceOf(self: *const Adapter, name: []const u8) ?u32 {
                if (std.mem.eql(u8, name, "public")) return public_namespace;
                if (self.raw.catalog.findSchema(name, self.snap)) |found| return found.oid;
                return null;
            }

            fn layer(self: *const Adapter) u32 {
                return self.namespaceOf(model.layer_schema) orelse 0;
            }

            fn find(ptr: *anyopaque, name: []const u8, relation: []const u8) ?u32 {
                const self = of(ptr);
                const namespace = if (name.len == 0) self.raw.ownTempNamespace() else self.namespaceOf(name) orelse return null;
                if (namespace == 0) return null;
                const found = self.raw.catalog.findIn(namespace, relation, self.snap) orelse return null;
                return switch (found.kind) {
                    'r', 'p', 'v', 'm' => @intCast(found.slot),
                    else => null,
                };
            }

            fn tableName(ptr: *anyopaque, table: u32) []const u8 {
                return of(ptr).raw.tables[table].name.slice();
            }

            fn schema(ptr: *anyopaque, table: u32) []const u8 {
                const self = of(ptr);
                const namespace = self.raw.tables[table].namespace;
                if (namespace == public_namespace) return "public";
                return self.raw.catalog.schemaName(namespace, self.snap, &self.schema_name) orelse "";
            }

            fn relkind(ptr: *anyopaque, table: u32) u8 {
                return of(ptr).raw.tables[table].relkind;
            }

            fn columns(ptr: *anyopaque, table: u32) usize {
                return of(ptr).raw.tables[table].column_count;
            }

            fn indexedColumn(table: anytype, position: usize) bool {
                const name = table.columns[position].name.slice();
                for (table.constraints[0..table.constraint_count]) |*constraint| {
                    if (constraint.kind == .check) continue;
                    for (constraint.columns[0..constraint.column_count]) |number| if (number == position) return true;
                }
                for (table.indexes[0..table.index_count]) |*entry| {
                    for (entry.keys[0..entry.key_count]) |number| if (number == position) return true;
                    if (std.mem.indexOf(u8, entry.expressions.slice(), name) != null) return true;
                }
                return false;
            }

            fn primaryColumn(table: anytype, position: usize) bool {
                if (table.columns[position].primary_key) return true;
                if (table.primary_column) |number| if (number == position) return true;
                for (table.constraints[0..table.constraint_count]) |*constraint| {
                    if (constraint.kind != .primary) continue;
                    for (constraint.columns[0..constraint.column_count]) |number| if (number == position) return true;
                }
                return false;
            }

            /// `(n` of a type name.
            fn modifier(name: []const u8) u32 {
                const paren = std.mem.indexOfScalar(u8, name, '(') orelse return 0;
                var end = paren + 1;
                while (end < name.len and std.ascii.isDigit(name[end])) end += 1;
                return std.fmt.parseInt(u32, name[paren + 1 .. end], 10) catch 0;
            }

            fn column(ptr: *anyopaque, table_index: u32, position: usize, out: *model.Column) void {
                const self = of(ptr);
                const table = &self.raw.tables[table_index];
                const from = &table.columns[position];
                out.* = .{
                    .name = from.name.slice(),
                    .not_null = from.not_null,
                    .primary = primaryColumn(table, position),
                    .auto_increment = from.default_kind == .identity_by_default or from.default_kind == .identity_always or from.default_kind == .mysql_auto_increment,
                    .generated = from.default_kind == .generated,
                    .has_default = from.default_kind == .default,
                    .default_text = if (from.default_kind == .default or from.default_kind == .generated) from.expression.slice() else "",
                    .indexed = indexedColumn(table, position),
                };
                out.not_null = out.not_null or out.primary;
                const modified = from.typmod >= 4;
                switch (from.data_type) {
                    .integer => {
                        out.ty = .{ .class = .integer, .wide = true, .scale = 0 };
                        out.low = std.math.minInt(i64);
                        out.high = std.math.maxInt(i64);
                    },
                    .integer32, .smallint => {
                        out.ty = .{ .class = .integer, .scale = 0 };
                        out.low = if (from.data_type == .smallint) -32768 else -2147483648;
                        out.high = if (from.data_type == .smallint) 32767 else 2147483647;
                    },
                    .boolean => out.ty = .{ .class = .boolean },
                    .numeric => out.ty = .{ .class = .decimal, .scale = if (modified) @intCast(@min((from.typmod - 4) & 0x3ff, 127)) else -1 },
                    .real, .double => out.ty = .{ .class = .float },
                    .text, .varchar, .bpchar => {
                        // A string of a PostgreSQL-made table compares by
                        // its bytes, as its own collation says.
                        out.ty = .{ .class = .string, .collation = .binary };
                        if (modified and from.data_type != .text) out.length = @intCast(from.typmod - 4);
                    },
                    .date => out.ty = .{ .class = .date },
                    .timestamp => out.ty = .{ .class = .datetime },
                    .timestamptz => out.ty = .{ .class = .timestamp },
                    .time => out.ty = .{ .class = .time },
                    .json, .jsonb => out.ty = .{ .class = .json },
                    .bytea => out.ty = .{ .class = .binary },
                    .mysql_bigint_unsigned => {
                        out.ty = .{ .class = .decimal, .scale = 0 };
                        out.big_unsigned = true;
                        out.high = std.math.maxInt(u64);
                    },
                    else => {},
                }
                if (out.ty.class == .datetime or out.ty.class == .timestamp or out.ty.class == .time) {
                    out.precision = if (from.typmod < 0) 6 else @intCast(@min(from.typmod, 6));
                    if (from.typmod >= 0) out.ty.scale = @intCast(out.precision);
                }
                const objects = &self.raw.catalog_objects;
                const own = self.layer();
                if (own == 0) return;
                if (from.domain != 0) if (objects.byOid(.domain, from.domain, self.snap)) |at| {
                    const domain = &objects.items[at];
                    if (domain.target == own) {
                        const name = domain.name.slice();
                        model.domainType(name, from.domain, out);
                        const size = modifier(name);
                        if (out.ty.class == .string and std.mem.indexOf(u8, name, "char(") != null) out.length = size;
                        if (out.ty.class == .datetime or out.ty.class == .timestamp) {
                            out.precision = @intCast(@min(size, 6));
                            out.ty.scale = @intCast(out.precision);
                        }
                    }
                };
                const collation = from.collationOid();
                if (collation == 0) return;
                const at = objects.byOid(.collation, collation, self.snap) orelse return;
                if (objects.items[at].target != own) return;
                out.collation = objects.items[at].name.slice();
                out.ty.collation = if (translate.Translator.binaryCollation(out.collation)) .binary else .insensitive;
            }

            fn index(ptr: *anyopaque, table_index: u32, position: usize, out: *model.Index) bool {
                const table = &of(ptr).raw.tables[table_index];
                var at: usize = 0;
                for (table.constraints[0..table.constraint_count]) |*constraint| {
                    if (constraint.kind != .unique and constraint.kind != .primary) continue;
                    if (at == position) {
                        out.* = .{ .name = constraint.name.slice(), .unique = true, .primary = constraint.kind == .primary, .constraint = true };
                        return true;
                    }
                    at += 1;
                }
                if (position - at >= table.index_count) return false;
                const entry = &table.indexes[position - at];
                out.* = .{ .name = entry.name.slice(), .unique = entry.unique };
                return true;
            }

            fn schemaExists(ptr: *anyopaque, name: []const u8) bool {
                return of(ptr).namespaceOf(name) != null;
            }

            fn domainExists(ptr: *anyopaque, name: []const u8) bool {
                const self = of(ptr);
                const own = self.layer();
                return own != 0 and self.raw.catalog_objects.byName(.domain, own, name, self.snap) != null;
            }

            fn collationExists(ptr: *anyopaque, name: []const u8) bool {
                const self = of(ptr);
                const own = self.layer();
                return own != 0 and self.raw.catalog_objects.byName(.collation, own, name, self.snap) != null;
            }

            fn sequenceExists(ptr: *anyopaque, name: []const u8, sequence: []const u8) bool {
                const self = of(ptr);
                const found = self.raw.catalog.findIn(self.namespaceOf(name) orelse return false, sequence, self.snap) orelse return false;
                return found.kind == 'S';
            }

            fn columnType(ptr: *anyopaque, table_index: u32, position: usize, out: []u8) []const u8 {
                const self = of(ptr);
                const from = &self.raw.tables[table_index].columns[position];
                var domain: []const u8 = "";
                if (from.domain != 0) if (self.raw.catalog_objects.byOid(.domain, from.domain, self.snap)) |at| {
                    const object = &self.raw.catalog_objects.items[at];
                    if (object.target == self.layer()) domain = object.name.slice();
                };
                var base: [128]u8 = undefined;
                var text: ruleutils.Out = .{ .buf = &base };
                ruleutils.formatType(types.columnTypeOid(from.data_type, from.typmod), @max(from.typmod, -1), &text) catch {};
                var writer: dates.Writer = .{ .buffer = out };
                functions.columnType(domain, base[0..text.len], if (domain.len == 0) "" else labels(ptr, from.domain), &writer);
                return writer.slice();
            }

            fn comment(ptr: *anyopaque, table_index: u32, position: usize) []const u8 {
                const self = of(ptr);
                const table = &self.raw.tables[table_index];
                const sub: i32 = if (position >= table.column_count) 0 else @intCast(position + 1);
                return self.raw.catalog_objects.description(table.oid, class_relation, sub, self.snap) orelse "";
            }

            fn labels(ptr: *anyopaque, domain: u32) []const u8 {
                const self = of(ptr);
                for (&self.raw.catalog_objects.items) |*object| {
                    if (object.kind == .domain_constraint and object.target == domain and Objects.visible(object, self.snap)) return object.textSlice();
                }
                return "";
            }

            /// Keys in SHOW CREATE TABLE's order: the primary key, unique
            /// keys, other keys, foreign keys, checks.
            fn key(ptr: *anyopaque, table_index: u32, position: usize, out: *model.Key) bool {
                const self = of(ptr);
                const table = &self.raw.tables[table_index];
                var at: usize = 0;
                var named = false;
                for (table.constraints[0..table.constraint_count]) |*constraint| {
                    if (constraint.kind != .primary) continue;
                    named = true;
                    if (at == position) return self.constraintKey(table, constraint, .primary, out);
                    at += 1;
                }
                if (!named) if (table.primary_column) |only| {
                    if (at == position) {
                        out.* = .{ .kind = .primary, .count = 1 };
                        out.elements[0] = table.columns[only].name.slice();
                        return true;
                    }
                    at += 1;
                };
                for (table.constraints[0..table.constraint_count]) |*constraint| {
                    if (constraint.kind != .unique) continue;
                    if (at == position) return self.constraintKey(table, constraint, .unique, out);
                    at += 1;
                }
                for ([_]bool{ true, false }) |unique| for (table.indexes[0..table.index_count]) |*entry| {
                    if (entry.unique != unique) continue;
                    if (at == position) {
                        out.* = .{ .kind = if (unique) .unique else .plain, .name = entry.name.slice() };
                        var texts = std.mem.splitScalar(u8, entry.expressions.slice(), 0);
                        for (entry.keys[0..entry.key_count], 0..) |number, element| {
                            if (element == out.elements.len) break;
                            out.plain[element] = number < table.column_count;
                            out.elements[element] = if (out.plain[element]) table.columns[number].name.slice() else texts.next() orelse "";
                            out.count += 1;
                        }
                        return true;
                    }
                    at += 1;
                };
                for (table.constraints[0..table.constraint_count]) |*constraint| {
                    if (constraint.kind != .foreign and !waitingKey(constraint, out)) continue;
                    if (at == position) return if (constraint.kind == .foreign) self.constraintKey(table, constraint, .foreign, out) else true;
                    at += 1;
                }
                for (table.constraints[0..table.constraint_count]) |*constraint| {
                    if (constraint.kind != .check or waitingKey(constraint, out)) continue;
                    if (at == position) {
                        out.* = .{ .kind = .check, .name = constraint.name.slice(), .expression = constraint.expression.slice(), .enforced = !constraint.not_enforced };
                        return true;
                    }
                    at += 1;
                }
                return false;
            }

            /// A foreign key that waits for its table (mysql_functions.sig,
            /// waiting_mark).
            fn waitingKey(constraint: anytype, out: *model.Key) bool {
                if (constraint.kind != .check or !constraint.not_enforced or !functions.foreignKey(constraint.expression.slice(), out)) return false;
                out.name = constraint.name.slice();
                return out.waiting;
            }

            /// Whether the statement sees the table of a slot.
            fn seen(self: *Adapter, slot: usize) bool {
                const table = &self.raw.tables[slot];
                const found = self.raw.catalog.findIn(table.namespace, table.name.slice(), self.snap) orelse return false;
                return found.slot == slot;
            }

            fn waiting(ptr: *anyopaque, schema_name: []const u8, name: []const u8, position: usize, out: *model.Reference) bool {
                const self = of(ptr);
                var at: usize = 0;
                for (&self.raw.tables, 0..) |*table, slot| {
                    if (!table.live) continue;
                    for (table.constraints[0..table.constraint_count]) |*constraint| {
                        if (!waitingKey(constraint, &out.key)) continue;
                        if (!std.mem.eql(u8, out.key.other_schema, schema_name) or !std.mem.eql(u8, out.key.other, name)) continue;
                        if (!self.seen(slot)) break;
                        if (at == position) {
                            out.table = @intCast(slot);
                            return true;
                        }
                        at += 1;
                    }
                }
                return false;
            }

            fn referencing(ptr: *anyopaque, parent: ?u32, schema_name: []const u8, position: usize, out: *model.Reference) bool {
                const self = of(ptr);
                var at: usize = 0;
                for (&self.raw.tables, 0..) |*table, slot| {
                    if (!table.live) continue;
                    for (table.constraints[0..table.constraint_count]) |*constraint| {
                        if (constraint.kind != .foreign) continue;
                        if (parent) |wanted| {
                            if (slot == wanted or constraint.ref_oid != self.raw.tables[wanted].oid) continue;
                        }
                        _ = self.constraintKey(table, constraint, .foreign, &out.key);
                        if (parent == null and (!std.mem.eql(u8, out.key.other_schema, schema_name) or std.mem.eql(u8, schema(ptr, @intCast(slot)), schema_name))) continue;
                        if (!self.seen(slot)) break;
                        if (at == position) {
                            out.table = @intCast(slot);
                            return true;
                        }
                        at += 1;
                    }
                }
                return false;
            }

            fn constraintKey(self: *Adapter, table: anytype, constraint: anytype, kind: model.KeyKind, out: *model.Key) bool {
                out.* = .{ .kind = kind, .name = constraint.name.slice() };
                const count = @min(constraint.column_count, out.elements.len);
                for (constraint.columns[0..count], 0..) |number, element| out.elements[element] = table.columns[number].name.slice();
                out.count = @intCast(count);
                if (kind != .foreign) return true;
                out.on_delete = action(constraint.on_delete);
                out.on_update = action(constraint.on_update);
                for (&self.raw.tables) |*other| {
                    if (other.oid != constraint.ref_oid or !other.live) continue;
                    out.other = other.name.slice();
                    out.other_schema = if (other.namespace == public_namespace) "public" else self.raw.catalog.schemaName(other.namespace, self.snap, &self.other_name) orelse "";
                    for (constraint.ref_columns[0..count], 0..) |number, element| out.other_elements[element] = other.columns[number].name.slice();
                    return true;
                }
                return true;
            }

            fn action(value: anytype) []const u8 {
                return switch (value) {
                    .cascade => "CASCADE",
                    .set_null => "SET NULL",
                    .set_default => "SET DEFAULT",
                    .restrict => "RESTRICT",
                    else => "",
                };
            }
        };

        // ---- translation ------------------------------------------------

        /// Readies the translator for `source` over what the statement sees.
        fn prepare(work: *Workspace, conn: anytype, source: []const u8) void {
            // The session's temporary schema and role are the engine's
            // current ones from here on.
            conn.installSession();
            const session: *Session = conn.mysql.?;
            const raw: *Raw = &conn.store.database;
            session.last_insert_id = conn.mysql_last_insert_id;
            var snap: Raw.Snapshot = .{ .csn = raw.csn };
            if (session.step_own) if (conn.tx) |slot| if (raw.active(slot)) {
                snap = .{ .csn = raw.csn, .slot = slot, .epoch = raw.txs[slot].epoch, .cid = session.step_cid };
            };
            work.adapter = .{ .raw = raw, .snap = snap };
            const t = &work.translator;
            t.reset(source, session, work.adapter.catalog());
            // The thread id of the handshake, which KILL names too.
            t.connection_id = if (conn.engine_session.pid != 0) conn.engine_session.pid else conn.id;
            t.user = raw.catalog_objects.roleName(conn.engine_session.sessionUser(), snap) orelse "";
            t.autocommit = conn.autocommit;
            t.in_transaction = conn.in_transaction;
            work.host = .{ .state = &session.state, .scratch = &work.scratch };
            work.hook = work.host.hook();
        }

        /// The translation starts from what the open transaction has done.
        fn anchor(conn: anytype) void {
            const session: *Session = conn.mysql.?;
            const raw: *Raw = &conn.store.database;
            session.step_own = false;
            if (conn.tx) |slot| if (raw.active(slot)) {
                session.step_own = true;
                session.step_cid = raw.txs[slot].cid +% 1;
            };
        }

        fn failure(work: *Workspace, conn: anytype, err: types.Error) types.Error {
            const t = &work.translator;
            const raw: *Raw = &conn.store.database;
            if (t.message_len != 0) return raw.raiseWith(err).message("{s}", .{t.message[0..t.message_len]}).raise();
            return err;
        }

        fn raise(conn: anytype, comptime err: types.Error, comptime format: []const u8, args: anytype) types.Error {
            const raw: *Raw = &conn.store.database;
            return raw.raiseWith(err).message(format, args).raise();
        }

        fn stepText(work: *Workspace, position: usize) []const u8 {
            const step = &work.translator.steps[position];
            return work.translator.out[step.start..][0..step.len];
        }

        fn hashSteps(work: *Workspace) u64 {
            const t = &work.translator;
            var hash = std.hash.Wyhash.init(t.step_count);
            for (0..t.step_count) |position| hash.update(stepText(work, position));
            return hash.final();
        }

        // ---- running ----------------------------------------------------

        /// SHOW WARNINGS and its relatives leave the list as it is.
        fn readsWarnings(source: []const u8) bool {
            const head = source[0..@min(source.len, 256)];
            for ([_][]const u8{ "warnings", "errors", "warning_count", "error_count" }) |word| {
                if (std.ascii.findIgnoreCase(head, word)) |at| {
                    const text = std.mem.trimStart(u8, head, " \t\r\n(");
                    if (std.ascii.startsWithIgnoreCase(text, "show") or (std.ascii.startsWithIgnoreCase(text, "select") and at > 2 and std.mem.indexOf(u8, head[0..at], "@@") != null)) return true;
                }
            }
            return false;
        }

        /// One MySQL statement of `conn`.
        pub fn execute(work: *Workspace, conn: anytype, source: []const u8, result: *Raw.Result, stream: bool) anyerror!void {
            try conn.mysqlAttach();
            const session: *Session = conn.mysql.?;
            const resuming = conn.pending.active;
            if (!resuming) {
                if (!readsWarnings(source)) session.warning_len = 0;
                session.step = 0;
                session.step_affected = 0;
                session.step_insert_id = 0;
                session.step_unchanged = 0;
                session.step_command = .none;
                session.step_mode = .single;
                session.step_split = false;
                session.step_counted = false;
                session.state.set_insert_id = null;
                session.state.clamped_count = 0;
                anchor(conn);
            }
            run(work, conn, source, result, stream, resuming) catch |err| {
                if (err == error.WouldBlock) return err;
                const reported = undo(work, conn, err, result);
                session.step = 0;
                session.row_count = -1;
                conn.mysql_keep_zero = session.mode.no_auto_value_on_zero;
                const raw: *Raw = &conn.store.database;
                const message = if (raw.messages.describes(reported)) raw.messages.text(.message) else @errorName(reported);
                session.failed(code(reported, message), message);
                return reported;
            };
            session.step = 0;
            conn.mysql_keep_zero = session.mode.no_auto_value_on_zero;
        }

        fn run(work: *Workspace, conn: anytype, source: []const u8, result: *Raw.Result, stream: bool, resuming: bool) anyerror!void {
            const session: *Session = conn.mysql.?;
            const t = &work.translator;
            prepare(work, conn, source);
            t.split_rows = session.step_split;
            t.translate() catch |err| return failure(work, conn, err);
            if (t.kind == .definition and !resuming and conn.in_transaction) {
                // MySQL commits before a definition; it then sees what is
                // committed.
                try conn.commitTransaction();
                anchor(conn);
                prepare(work, conn, source);
                t.translate() catch |err| return failure(work, conn, err);
            }
            switch (t.kind) {
                .done => {
                    result.clear(0);
                    session.row_count = 0;
                    return;
                },
                .control => return control(work, conn, t.control, result),
                .definition => if (!resuming) {
                    try conn.mysqlEngine("BEGIN", result, false);
                    session.step_mode = .transaction;
                },
                .statement => if (t.calc_found_rows and !session.step_counted) {
                    try countRows(work, conn, source, result, resuming);
                    return run(work, conn, source, result, stream, false);
                },
            }
            const hash = hashSteps(work);
            if (resuming) {
                if (hash != session.step_source or session.step >= t.step_count) return raise(conn, error.SerializationFailure, "the tables of the statement changed while it waited", .{});
            } else {
                session.step_source = hash;
                if (t.kind == .statement) try open(work, conn, result);
            }
            steps(work, conn, result, stream) catch |err| {
                if (err != error.CardinalityViolation or t.upsert_rows < 2 or session.step_split) return err;
                // Rows of one INSERT ... ON DUPLICATE KEY UPDATE met each
                // other: they run one by one.
                try rewind(work, conn, result);
                session.step = 0;
                session.step_affected = 0;
                session.step_insert_id = 0;
                session.step_unchanged = 0;
                session.step_split = true;
                anchor(conn);
                return run(work, conn, source, result, false, false);
            };
        }

        /// SELECT SQL_CALC_FOUND_ROWS: counts the rows without the LIMIT.
        fn countRows(work: *Workspace, conn: anytype, source: []const u8, result: *Raw.Result, resuming: bool) anyerror!void {
            const session: *Session = conn.mysql.?;
            const t = &work.translator;
            prepare(work, conn, source);
            t.count_only = true;
            t.translate() catch |err| return failure(work, conn, err);
            if (!resuming and !conn.in_transaction and !conn.autocommit) try begin(conn, result, false);
            try conn.mysqlEngine(stepText(work, 0), result, false);
            const cell = &result.row(0)[0];
            session.step_rows = if (cell.* == .integer) cell.integer else 0;
            session.step_counted = true;
        }

        fn begin(conn: anytype, result: *Raw.Result, read_only: bool) anyerror!void {
            const session: *Session = conn.mysql.?;
            const only = read_only or (session.next_read_only orelse (session.integerVariable("transaction_read_only") != 0));
            const level = session.next_isolation orelse session.isolation;
            var text: [80]u8 = undefined;
            const source = std.fmt.bufPrint(&text, "BEGIN ISOLATION LEVEL {s}{s}", .{ switch (level) {
                .read_uncommitted => "READ UNCOMMITTED",
                .read_committed => "READ COMMITTED",
                .repeatable_read => "REPEATABLE READ",
                .serializable => "SERIALIZABLE",
            }, if (only) " READ ONLY" else "" }) catch unreachable;
            try conn.mysqlEngine(source, result, false);
            session.next_isolation = null;
            session.next_read_only = null;
        }

        /// Opens what the steps need to be one statement.
        fn open(work: *Workspace, conn: anytype, result: *Raw.Result) anyerror!void {
            const session: *Session = conn.mysql.?;
            const t = &work.translator;
            const read_only = session.integerVariable("transaction_read_only") != 0;
            // SET TRANSACTION is for the next one, which this may be.
            const next = session.next_isolation != null or session.next_read_only != null;
            if (!conn.in_transaction and !conn.autocommit) {
                try begin(conn, result, false);
            } else if (!conn.in_transaction and (t.step_count > 1 or read_only or next)) {
                // (SET statements are no transaction)
                for (t.steps[0..t.step_count]) |*step| {
                    if (step.kind != .side and step.kind != .variable) break;
                } else return;
                try begin(conn, result, false);
                session.step_mode = .transaction;
                return;
            }
            if (t.step_count > 1 and conn.in_transaction) {
                try conn.mysqlEngine("SAVEPOINT " ++ savepoint, result, false);
                session.step_mode = .savepoint;
            }
        }

        fn steps(work: *Workspace, conn: anytype, result: *Raw.Result, stream: bool) anyerror!void {
            const session: *Session = conn.mysql.?;
            const t = &work.translator;
            var variable: [256]u8 = undefined;
            var variable_len: ?usize = null;
            while (session.step < t.step_count) : (session.step += 1) {
                const step = &t.steps[session.step];
                const last = session.step + 1 == t.step_count;
                const text = stepText(work, session.step);
                // The savepoint goes before a final read, whose rows are
                // the answer.
                if (last and session.step_mode == .savepoint and std.mem.startsWith(u8, text, "SELECT") and step.kind == .main) {
                    if (!conn.pending.active) {
                        try conn.mysqlEngine("RELEASE SAVEPOINT " ++ savepoint, result, false);
                        session.step_mode = .single;
                    }
                }
                try conn.mysqlEngine(text, result, stream and t.step_count == 1 and step.kind == .main and session.step_mode == .single);
                switch (step.kind) {
                    .main, .row => {
                        session.step_affected += result.affected_rows;
                        if (comptime @hasField(Raw.Result, "mysql_unchanged_rows")) session.step_unchanged += result.mysql_unchanged_rows;
                        if (session.step_insert_id == 0) session.step_insert_id = result.mysql_generated_id;
                        session.step_command = result.command;
                    },
                    .variable => {
                        if (result.row_count == 0 or result.row(0)[0] == .null_value) return raise(conn, error.InvalidSettingValue, "Variable '{s}' can't be set to the value of 'NULL'", .{session_module.variables[t.variable].name});
                        var buffer: [Raw.Io.format_bytes]u8 = undefined;
                        const value = try Raw.Io.format(&result.row(0)[0], false, Raw.Result.default_session, &buffer);
                        if (value.len > variable.len) return raise(conn, error.InvalidSettingValue, "the value for variable '{s}' is too long", .{session_module.variables[t.variable].name});
                        @memcpy(variable[0..value.len], value);
                        variable_len = value.len;
                    },
                    .side, .count => {},
                }
            }
            const count = t.step_count;
            const answered = count != 0 and t.steps[count - 1].kind == .main;
            switch (session.step_mode) {
                .single => {},
                .savepoint => {
                    try conn.mysqlEngine("RELEASE SAVEPOINT " ++ savepoint, result, false);
                    result.clear(session.step_affected);
                },
                .transaction => {
                    session.step_mode = .single;
                    try conn.commitTransaction();
                },
            }
            const pending_control = t.control;
            if (variable_len) |size| try assign(work, conn, t.variable, variable[0..size], result) else if (pending_control != .none) try control(work, conn, pending_control, result);
            if (!answered) result.clear(session.step_affected);
            remember(work, conn, result);
        }

        /// The value a SET computed, given to its variable.
        fn assign(work: *Workspace, conn: anytype, index: u16, value: []const u8, result: *Raw.Result) anyerror!void {
            const t = &work.translator;
            const before = t.control;
            t.len = 0;
            t.step_start = 0;
            t.step_count = 0;
            t.control = .none;
            show.apply(t, index, value) catch |err| return failure(work, conn, err);
            for (0..t.step_count) |position| try conn.mysqlEngine(stepText(work, position), result, false);
            if (t.control != .none) try control(work, conn, t.control, result);
            if (before != .none) try control(work, conn, before, result);
        }

        /// LAST_INSERT_ID, ROW_COUNT and FOUND_ROWS of the statement.
        fn remember(work: *Workspace, conn: anytype, result: *Raw.Result) void {
            const session: *Session = conn.mysql.?;
            const t = &work.translator;
            for (session.state.clamped[0..session.state.clamped_count]) |*name| {
                var warning: [160]u8 = undefined;
                const told = std.fmt.bufPrint(&warning, "Out of range value for column '{s}' at row 1", .{name.bytes[0..name.len]}) catch continue;
                session.warnOnce(1264, told);
            }
            session.state.clamped_count = 0;
            if (t.step_count > 1 and session.step_affected != 0) result.affected_rows = session.step_affected;
            if (session.step_insert_id != 0) {
                conn.mysql_last_insert_id = session.step_insert_id;
                result.mysql_generated_id = session.step_insert_id;
                result.mysql_insert_id = session.step_insert_id;
            }
            if (session.state.set_insert_id) |id| {
                conn.mysql_last_insert_id = id;
                result.mysql_insert_id = id;
                session.state.set_insert_id = null;
            }
            if (comptime @hasField(Raw.Result, "mysql_unchanged_rows")) result.mysql_unchanged_rows = std.math.lossyCast(u32, session.step_unchanged);
            if (result.column_count != 0) {
                session.step_rows = if (session.step_counted) session.step_rows else @intCast(result.row_count);
                // An open stream reads its text again for every batch:
                // what it may contain changes when the last one is read.
                if (conn.resultStreamActive()) return;
                session.found_rows = session.step_rows;
                session.row_count = -1;
            } else {
                result.command = session.step_command;
                session.row_count = @intCast(result.affected_rows -| (if (conn.mysql_found_rows) 0 else session.step_unchanged));
            }
        }

        /// The next rows of an open stream.
        pub fn nextBatch(work: *Workspace, conn: anytype, source: []const u8, result: *Raw.Result, maximum: usize) anyerror!bool {
            const session: *Session = conn.mysql.?;
            prepare(work, conn, source);
            work.translator.translate() catch |err| {
                conn.abortResultStream();
                return failure(work, conn, err);
            };
            const more = try conn.mysqlBatch(stepText(work, 0), result, maximum);
            if (!session.step_counted) session.step_rows += @intCast(result.row_count);
            if (!more) {
                session.found_rows = session.step_rows;
                session.row_count = -1;
            }
            return more;
        }

        /// Columns of the statement, without running it: nothing it would
        /// change in the session stays.
        pub fn describe(work: *Workspace, conn: anytype, source: []const u8, result: *Raw.Result) anyerror!void {
            try conn.mysqlAttach();
            work.session = conn.mysql.?.*;
            defer conn.mysql.?.* = work.session;
            anchor(conn);
            prepare(work, conn, source);
            const t = &work.translator;
            t.translate() catch |err| return failure(work, conn, err);
            result.clear(0);
            if (t.kind != .statement or t.step_count == 0 or t.steps[t.step_count - 1].kind != .main) return;
            // A step before it may make what it reads.
            try conn.mysqlDescribe(stepText(work, t.step_count - 1), result);
        }

        /// Gives a session variable the value the protocol keeps for it.
        pub fn setVariable(conn: anytype, name: []const u8, value: []const u8) void {
            conn.mysqlAttach() catch return;
            const index = session_module.variableIndex(name) orelse return;
            _ = conn.mysql.?.setVariable(index, value);
        }

        /// The MySQL type name a column's domain keeps ("" for a type that
        /// needs none, and for a domain of PostgreSQL's), valid while the
        /// caller holds the engine.
        pub fn typeName(conn: anytype, domain: u32) []const u8 {
            if (domain == 0) return "";
            const raw: *Raw = &conn.store.database;
            const layer = raw.catalog.findSchema(model.layer_schema, .{ .csn = raw.csn }) orelse return "";
            const at = raw.catalog_objects.byOid(.domain, domain, .{ .csn = raw.csn }) orelse return "";
            const object = &raw.catalog_objects.items[at];
            return if (object.target == layer.oid) object.name.slice() else "";
        }

        /// The engine's text of a one-step query (null: any other).
        pub fn queryText(work: *Workspace, conn: anytype, source: []const u8) ?[]const u8 {
            conn.mysqlAttach() catch return null;
            work.session = conn.mysql.?.*;
            defer conn.mysql.?.* = work.session;
            anchor(conn);
            prepare(work, conn, source);
            const t = &work.translator;
            t.translate() catch return null;
            if (t.kind != .statement or t.step_count != 1 or t.steps[0].kind != .main) return null;
            return stepText(work, 0);
        }

        // ---- transactions -----------------------------------------------

        fn control(work: *Workspace, conn: anytype, what: translate.Control, result: *Raw.Result) anyerror!void {
            const session: *Session = conn.mysql.?;
            switch (what) {
                .none => {},
                .begin, .begin_read_only => {
                    try conn.commitTransaction();
                    try begin(conn, result, what == .begin_read_only);
                },
                .commit => try conn.commitTransaction(),
                .rollback => {
                    try conn.rollbackTransaction();
                    try restore(work, conn, result);
                },
                .commit_chain => {
                    try conn.commitTransaction();
                    try begin(conn, result, false);
                },
                .rollback_chain => {
                    try conn.rollbackTransaction();
                    try restore(work, conn, result);
                    try begin(conn, result, false);
                },
                .autocommit_on => try conn.setAutocommit(true),
                .autocommit_off => try conn.setAutocommit(false),
            }
            result.clear(0);
            session.row_count = 0;
        }

        /// SET in MySQL outlives the transaction it ran in; the engine's
        /// settings came back with its rollback, so they are set again.
        fn restore(work: *Workspace, conn: anytype, result: *Raw.Result) anyerror!void {
            const session: *Session = conn.mysql.?;
            for ([_][]const u8{ "time_zone", "foreign_key_checks", "innodb_lock_wait_timeout", "max_execution_time" }) |name| {
                const index = session_module.variableIndex(name).?;
                for (&session.overrides) |*entry| {
                    if (!entry.used or entry.index != index) continue;
                    var value: [96]u8 = undefined;
                    const size = entry.len;
                    @memcpy(value[0..size], entry.text[0..size]);
                    const t = &work.translator;
                    t.len = 0;
                    t.step_start = 0;
                    t.step_count = 0;
                    show.apply(t, index, value[0..size]) catch |err| return failure(work, conn, err);
                    for (0..t.step_count) |position| try conn.mysqlEngine(stepText(work, position), result, false);
                    break;
                }
            }
        }

        /// Undoes the steps that ran, keeping the transaction around them.
        fn rewind(work: *Workspace, conn: anytype, result: *Raw.Result) anyerror!void {
            const session: *Session = conn.mysql.?;
            switch (session.step_mode) {
                .single => {},
                .transaction => {
                    try conn.rollbackTransaction();
                    try restore(work, conn, result);
                },
                .savepoint => {
                    try conn.mysqlEngine("ROLLBACK TO SAVEPOINT " ++ savepoint, result, false);
                    try conn.mysqlEngine("RELEASE SAVEPOINT " ++ savepoint, result, false);
                },
            }
            session.step_mode = .single;
        }

        /// The statement failed: it is undone, the transaction stays (as in
        /// InnoDB) unless the failure is one that ends it. Returns the error
        /// to report, with MySQL's meaning.
        fn undo(work: *Workspace, conn: anytype, err: anyerror, result: *Raw.Result) anyerror {
            const raw: *Raw = &conn.store.database;
            // The undoing statements clear the report.
            const saved: Report = raw.messages;
            const size = @min(@as(usize, saved.used), work.report.len);
            @memcpy(work.report[0..size], saved.bytes[0..size]);
            const ends = err == error.DeadlockDetected or err == error.SerializationFailure or err == error.TransactionTimeout or err == error.TransactionFailed;
            var broken = ends;
            if (!ends) rewind(work, conn, result) catch {
                broken = true;
            };
            if (broken) {
                conn.rollbackTransaction() catch {};
                restore(work, conn, result) catch {};
                conn.mysql.?.step_mode = .single;
            }
            raw.messages = saved;
            @memcpy(raw.messages.bytes[0..size], work.report[0..size]);
            if (!raw.messages.describes(err)) return err;
            raw.messages.position = 0;
            if (err == error.CheckViolation) return rangeFailure(conn, raw.messages.text(.message));
            return err;
        }

        /// A MySQL type is a domain: its CHECK failing is a value the
        /// column cannot hold.
        fn rangeFailure(conn: anytype, message: []const u8) anyerror {
            const prefix = "value for domain ";
            if (!std.mem.startsWith(u8, message, prefix)) return error.CheckViolation;
            const end = std.mem.lastIndexOf(u8, message, " violates check constraint") orelse return error.CheckViolation;
            var name = message[prefix.len..end];
            const mark = std.mem.indexOf(u8, name, model.layer_schema ++ ".") orelse return error.CheckViolation;
            name = std.mem.trim(u8, name[mark + model.layer_schema.len + 1 ..], "\"");
            var buffer: [96]u8 = undefined;
            const kept = @min(name.len, buffer.len);
            @memcpy(buffer[0..kept], name[0..kept]);
            const declared = buffer[0 .. std.mem.indexOfScalar(u8, buffer[0..kept], '#') orelse kept];
            if (std.mem.startsWith(u8, declared, "enum") or std.mem.startsWith(u8, declared, "set")) return raise(conn, error.InvalidTextRepresentation, "Data truncated: the value is not one of the column's {s}", .{declared});
            for ([_][]const u8{ "tinytext", "tinyblob", "char", "varchar", "binary", "varbinary" }) |word| {
                if (std.mem.startsWith(u8, declared, word)) return raise(conn, error.StringDataRightTruncation, "Data too long for a {s} column", .{declared});
            }
            return raise(conn, error.NumericValueOutOfRange, "Out of range value for a {s} column", .{declared});
        }

        /// The number SHOW WARNINGS lists an error under. The protocol puts
        /// what it sent in its place (Connection.mysqlDiagnostic).
        fn code(err: anyerror, message: []const u8) u16 {
            if (codes.number(err, message)) |found| return found.code;
            if (err == error.ForeignKeyViolation and std.mem.startsWith(u8, message, "update or delete")) return 1451;
            return switch (err) {
                error.Syntax => 1064,
                error.UnsupportedStatement => 1235,
                error.TableNotFound => 1146,
                error.TableExists => 1050,
                error.ColumnNotFound => 1054,
                error.DuplicateColumn => 1060,
                error.AmbiguousColumn => 1052,
                error.UndefinedFunction => 1305,
                error.UndefinedObject => 1091,
                error.DuplicateObject => 1061,
                error.UndefinedSchema => 1049,
                error.DuplicateSchema => 1007,
                error.UndefinedSetting => 1193,
                error.InvalidSettingValue => 1231,
                error.SavepointNotFound => 1305,
                error.PrimaryKeyViolation => 1062,
                error.NotNullViolation => 1048,
                error.ForeignKeyViolation => 1452,
                error.RestrictViolation => 1451,
                error.CheckViolation => 3819,
                error.NumericValueOutOfRange, error.IntegerOverflow, error.TypeMismatch => 1264,
                error.StringDataRightTruncation => 1406,
                error.InvalidTextRepresentation => 1366,
                error.InvalidDatetimeFormat => 1292,
                error.DivisionByZero => 1365,
                error.GroupingError => 1055,
                error.CardinalityViolation => 1242,
                error.LockNotAvailable => 1205,
                error.DeadlockDetected, error.SerializationFailure => 1213,
                error.QueryCanceled => 1317,
                error.ReadOnlyTransaction => 1792,
                error.InsufficientPrivilege => 1142,
                else => 1105,
            };
        }

        // ---- the connection's hooks ---------------------------------------

        /// COM_INIT_DB and the database of a login.
        pub fn useDatabase(conn: anytype, name: []const u8) anyerror!void {
            conn.installSession();
            try conn.mysqlAttach();
            const session: *Session = conn.mysql.?;
            const raw: *Raw = &conn.store.database;
            const known = std.ascii.eqlIgnoreCase(name, "ramsql") or std.ascii.eqlIgnoreCase(name, "information_schema") or
                (!std.mem.eql(u8, name, model.layer_schema) and raw.catalog.findSchema(name, .{ .csn = raw.csn }) != null);
            if (!known or !session.setDatabase(name)) return raise(conn, error.UndefinedSchema, "Unknown database '{s}'", .{name[0..@min(name.len, 64)]});
        }

        /// The number and SQLSTATE of a failure the layer worded.
        pub const errorNumber = codes.number;
        pub const Number = codes.Number;

        /// COM_RESET_CONNECTION: the session as a login makes it, in the
        /// same database.
        pub fn resetSession(conn: anytype) void {
            const session: *Session = conn.mysql orelse return;
            const database = session.database;
            const len = session.database_len;
            const set = session.database_set;
            session.* = .{};
            session.database = database;
            session.database_len = len;
            session.database_set = set;
            conn.mysql_keep_zero = false;
        }
    };
}
