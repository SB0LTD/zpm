//! Session-scoped engine state (Layer 0, tx-session lane): engine
//! settings, SQL prepared statements, cursors and LISTEN/NOTIFY.
//!
//! A session's state (State) belongs to its connection: the caller owns it
//! and installs it as Database.session_state before every call (callers
//! without connections use Database.default_session_state). Nothing here
//! allocates; every capacity is a Config constant and exceeding one is
//! SessionCapacity (54000) with nothing changed.
//!
//! Settings (SET / SET LOCAL / SHOW / RESET, current_setting, set_config)
//! held here are search_path, default_transaction_isolation,
//! default_transaction_read_only, default_transaction_deferrable and
//! placeholder (`prefix.name`) settings; the transaction_* settings read and
//! write the running transaction's modes. They are transactional like
//! PostgreSQL's (guc.c): `values` is in effect, `base` is what a plain SET
//! wrote (kept at commit), `tx_start` is restored by ROLLBACK and each
//! savepoint saves both (restored by ROLLBACK TO, kept by RELEASE). SET
//! LOCAL changes `values` only, so it ends with the transaction.
//!
//! Prepared statements are not transactional (PostgreSQL's are not either):
//! PREPARE stores the statement text and declared parameter types, EXECUTE
//! re-parses and re-binds it with the arguments as parameter values.
//!
//! Cursors are materialized at DECLARE under the statement snapshot into a
//! row pool shared by every session (Config.cursors, Config.cursor_rows);
//! FETCH / MOVE then move over those rows in either direction. A cursor
//! without WITH HOLD ends with its transaction; WITH HOLD cursors survive
//! COMMIT; a cursor declared in a transaction (or subtransaction) that is
//! rolled back is dropped.
//!
//! LISTEN / UNLISTEN take effect at commit; NOTIFY entries are queued per
//! transaction (deduplicated) and appended to the shared notification ring
//! at commit, in commit order. A listener reads from its own position;
//! the ring's tail is the slowest listener, and NOTIFY fails with
//! SessionCapacity (54000, "too many notifications in the NOTIFY queue")
//! when the committed entries still unread plus every pending one would
//! not fit, so publication never fails.
const std = @import("std");
const types = @import("types.sig");
const mvcc = @import("mvcc.sig");
const Error = types.Error;
const RelationKinds = @import("value.sig").RestrictedRelationKinds;

pub fn Sessions(comptime config: types.Config) type {
    if (config.setting_bytes < 16 or config.setting_bytes > 0xffff) @compileError("setting_bytes must be 16..65535");
    if (config.listeners > 0xfffe or config.cursors > 0xfffe) @compileError("listeners and cursors must fit u16");
    const V = types.Values(config);
    const Level = mvcc.Mvcc(config).Level;
    const cursor_rows = if (config.cursor_rows == 0) types.resultRows(config) else config.cursor_rows;
    return struct {
        pub const Name = V.Name;
        pub const Row = V.Row;
        pub const cursor_row_capacity = cursor_rows;

        fn spanText(text: []const u8, span: Span) []const u8 {
            if (span.start > text.len or span.len > text.len - span.start) return "";
            return text[span.start..][0..span.len];
        }

        /// search_path (LIM-19: longer than other setting texts).
        pub const PathText = struct {
            bytes: [config.search_path_bytes]u8 = @splat(0),
            len: u16 = 0,
            /// What detached reads need of the path, classified when it is
            /// set (never rescanned per statement).
            class: PathClass = .{},

            pub fn slice(self: *const PathText) []const u8 {
                return self.bytes[0..self.len];
            }

            pub fn set(self: *PathText, text: []const u8) Error!void {
                if (text.len > config.search_path_bytes) return error.SessionCapacity;
                @memcpy(self.bytes[0..text.len], text);
                self.len = @intCast(text.len);
                self.class = PathClass.of(text);
            }

            fn literal(comptime text: []const u8) PathText {
                var out: PathText = .{};
                for (text, 0..) |byte, index| out.bytes[index] = byte;
                out.len = text.len;
                out.class = comptime PathClass.of(text);
                return out;
            }
        };

        /// A search_path's shape: whether it lists only "$user", public,
        /// pg_catalog and pg_temp (the resolution detached reads
        /// implement, ddl-dml wave 4), whether public is on it, and its
        /// first schema after "$user" (current_schema of a detached read;
        /// none when pg_temp or a user schema comes first).
        pub const PathClass = packed struct(u8) {
            simple: bool = true,
            public_on_path: bool = true,
            first: @import("value.sig").PathFirst = .public,
            unused: u4 = 0,

            fn of(text: []const u8) PathClass {
                var out: PathClass = .{ .public_on_path = false, .first = .none };
                var first_seen = false;
                var rest: []const u8 = text;
                while (rest.len != 0) {
                    const end = Values.indexOfSeparator(rest);
                    var item: []const u8 = rest[0..end];
                    if (item.len >= 2 and item[0] == '"' and item[item.len - 1] == '"') item = item[1 .. item.len - 1];
                    const public = types.same(item, "public");
                    const catalog_schema = types.same(item, "pg_catalog");
                    if (public) out.public_on_path = true;
                    if (item.len != 0 and !public and !catalog_schema and !types.same(item, "$user") and !types.same(item, "pg_temp")) out.simple = false;
                    if (!first_seen and (public or catalog_schema)) {
                        first_seen = true;
                        out.first = if (public) .public else .pg_catalog;
                    } else if (!first_seen and item.len != 0 and !types.same(item, "$user")) {
                        // pg_temp first: current_schema() makes the session's
                        // temporary schema, which a detached read cannot.
                        first_seen = true;
                    }
                    rest = if (end + 2 <= rest.len) rest[end + 2 ..] else rest[rest.len..];
                }
                return out;
            }
        };

        /// A bounded setting name or value.
        pub const SettingText = struct {
            bytes: [config.setting_bytes]u8 = @splat(0),
            len: u16 = 0,

            pub fn slice(self: *const SettingText) []const u8 {
                return self.bytes[0..self.len];
            }

            pub fn set(self: *SettingText, text: []const u8) Error!void {
                if (text.len > config.setting_bytes) return error.SessionCapacity;
                @memcpy(self.bytes[0..text.len], text);
                self.len = @intCast(text.len);
            }

            fn literal(comptime text: []const u8) SettingText {
                var out: SettingText = .{};
                for (text, 0..) |byte, index| out.bytes[index] = byte;
                out.len = text.len;
                return out;
            }
        };

        /// Bytes in State.custom_text (LIM-19): spans are copied with the
        /// Values that hold them; the bytes are only appended, so every
        /// saved copy stays valid until compactCustom.
        pub const Span = struct { start: u32 = 0, len: u32 = 0 };
        /// A placeholder (`prefix.name`) or an accepted PostgreSQL
        /// parameter without behaviour here (U-16): name and value text.
        pub const Custom = struct { used: bool = false, name: Span = .{}, value: Span = .{} };

        /// The engine settings of a session.
        pub const Values = struct {
            isolation: Level = .read_committed,
            read_only: bool = false,
            deferrable: bool = false,
            check_function_bodies: bool = true,
            row_security: bool = true,
            synchronize_seqscans: bool = true,
            quote_all_identifiers: bool = false,
            restricted_relation_kinds: RelationKinds = .{},
            restriction_text: SettingText = .{},
            search_path: PathText = PathText.literal("\"$user\", public"),
            /// default_text_search_config, canonical (wave 4 text-json).
            text_search_config: SettingText = SettingText.literal("pg_catalog.english"),
            /// createrole_self_grant (PostgreSQL 16+, privileges lane): the
            /// text as set; empty, or `set` and / or `inherit`.
            createrole_self_grant: SettingText = .{},
            /// Origin bits for the named engine settings in pg_settings.
            client_settings: u8 = 0,
            session_settings: u8 = 0,
            role_settings: u8 = 0,
            custom: [config.custom_settings]Custom = @splat(.{}),
            /// SET ROLE (catalog-security lane): the role OID, 0 for NONE
            /// (current_user is then the session user).
            role: u32 = 0,
            /// Zero retains the authenticated session user.
            authorization: u32 = 0,

            /// `public` is an element of search_path (ddl-dml, wave 4: other
            /// schemas resolve through Database.pathNamespaces).
            pub fn publicSchemaOnPath(self: *const Values) bool {
                return self.search_path.class.public_on_path;
            }

            /// search_path lists only "$user", public, pg_catalog and pg_temp:
            /// the resolution detached reads implement (ddl-dml, wave 4).
            pub fn simplePath(self: *const Values) bool {
                return self.search_path.class.simple;
            }

            fn indexOfSeparator(text: []const u8) usize {
                var quoted = false;
                for (text, 0..) |byte, index| {
                    if (byte == '"') quoted = !quoted;
                    if (!quoted and byte == ',' and index + 1 < text.len and text[index + 1] == ' ') return index;
                }
                return text.len;
            }

            pub fn findCustom(self: *const Values, text: []const u8, name: []const u8) ?usize {
                for (&self.custom, 0..) |*entry, index| {
                    if (entry.used and sameInsensitive(spanText(text, entry.name), name)) return index;
                }
                return null;
            }
        };

        /// Settings at the start of savepoint level `level` (taken lazily,
        /// before the first change made at that level; guc.c's stack).
        const Saved = struct { level: usize = 0, values: Values = .{}, base: Values = .{} };

        /// A SQL prepared statement: its text is in State.prepared_text
        /// (LIM-21, wave 7 wire lane).
        pub const Prepared = struct {
            used: bool = false,
            name: Name = .{},
            text: Span = .{},
            count: usize = 0,
            types: [config.statement_parameters]types.Type = undefined,
            typmods: [config.statement_parameters]i32 = undefined,
            /// pg_prepared_statements: `text` holds the client's whole
            /// PREPARE statement, then one DataType byte per result column
            /// (`result_count`); the statement EXECUTE runs starts at
            /// `body` within it.
            body: u32 = 0,
            result_count: u16 = 0,
            /// PREPARE (true) or a named protocol Parse (false; the wire
            /// session registers it, registerProtocolStatement).
            from_sql: bool = true,
            prepared_us: ?i64 = null,
        };

        pub const ListenKind = enum(u8) { listen, unlisten, unlisten_all };
        pub const ListenAction = struct { kind: ListenKind = .listen, channel: Name = .{}, depth: usize = 0 };

        pub const State = struct {
            /// Engine-assigned identity (0 until first use).
            id: u64 = 0,
            /// Backend process id reported with this session's notifications.
            pid: u32 = 0,
            values: Values = .{},
            base: Values = .{},
            tx_start: Values = .{},
            /// RESET / DEFAULT restore these.
            startup: Values = .{},
            /// GUCs from the wire's startup options override role defaults.
            client_role_booleans: u32 = 0,
            /// Authenticated role OID (catalog-security lane): the
            /// bootstrap superuser (10) unless the caller installs another.
            session_role: u32 = 10,
            /// The client proved that role's password (SYSTEM_USER).
            authenticated: bool = false,
            /// Savepoint level of the open transaction and the settings saved
            /// for levels that changed them (Config.setting_snapshots).
            level: usize = 0,
            saved: [config.setting_snapshots]Saved = undefined,
            saved_len: usize = 0,
            /// Epoch of the transaction the settings stack follows (0: none).
            tx_epoch: u32 = 0,
            prepared: [config.prepared_statements]Prepared = @splat(.{}),
            /// LISTEN / UNLISTEN of the open transaction, applied at commit.
            listen_actions: [config.listen_channels]ListenAction = undefined,
            listen_action_count: usize = 0,
            /// Index in Notify.listeners once a LISTEN committed.
            listener: ?u16 = null,
            /// The session's temporary schema (pg_temp_N, B11 wave 5): its
            /// OID once the session claimed one, 0 before.
            temp_namespace: u32 = 0,
            /// PL/pgSQL portals named "<unnamed portal N>" so far (B11 wave
            /// 6; PostgreSQL's per-backend CreateNewPortal counter).
            unnamed_portals: u32 = 0,
            /// Custom setting names and values (LIM-19), shared by every
            /// Values copy through spans; reclaimed outside transactions.
            custom_text: [config.setting_text_bytes]u8 = undefined,
            custom_used: u32 = 0,
            /// SQL prepared statements' texts (LIM-21).
            prepared_text: [config.prepared_text_bytes]u8 = undefined,
            prepared_used: u32 = 0,
            /// tx_start (and base) were taken for the open transaction:
            /// a transaction that changes no setting copies none (lazy).
            tx_snapshot: bool = false,
            /// LOAD 'plpgsql' ran (r15 security): "plpgsql" is a reserved
            /// custom-setting prefix from then on (MarkGUCPrefixReserved).
            plpgsql_loaded: bool = false,
            /// random() / random(min, max) / random_normal() / setseed()
            /// state (B11 wave 7, functions lane): PostgreSQL's per-backend
            /// pg_prng state, seeded from the entropy hook on first use.
            prng: @import("pg_prng.sig").State = .{},

            pub fn customName(self: *const State, entry: *const Custom) []const u8 {
                return spanText(&self.custom_text, entry.name);
            }

            pub fn customValue(self: *const State, entry: *const Custom) []const u8 {
                return spanText(&self.custom_text, entry.value);
            }

            /// `bytes` in the custom text; outside a transaction a full
            /// arena is compacted first. SessionCapacity (54000) when even
            /// that cannot hold them.
            pub fn appendCustom(self: *State, bytes: []const u8) Error!Span {
                if (bytes.len > config.setting_text_bytes - self.custom_used) {
                    if (self.tx_epoch == 0) self.compactCustom();
                    if (bytes.len > config.setting_text_bytes - self.custom_used) return error.SessionCapacity;
                }
                const start = self.custom_used;
                @memcpy(self.custom_text[start..][0..bytes.len], bytes);
                self.custom_used += @intCast(bytes.len);
                return .{ .start = start, .len = @intCast(bytes.len) };
            }

            /// Slides the texts `values`, `base` and `startup` use to the
            /// front, in their order (no transaction holds other copies).
            fn compactCustom(self: *State) void {
                const lists = [_]*Values{ &self.values, &self.base, &self.startup };
                var write: u32 = 0;
                var done_below: u32 = 0;
                var first = true;
                while (true) {
                    // The lowest span start not yet moved.
                    var lowest: ?u32 = null;
                    for (lists) |list| for (&list.custom) |*entry| {
                        if (!entry.used) continue;
                        for ([_]Span{ entry.name, entry.value }) |span| {
                            if (span.len == 0 or (!first and span.start <= done_below)) continue;
                            if (lowest == null or span.start < lowest.?) lowest = span.start;
                        }
                    };
                    const start = lowest orelse break;
                    var length: u32 = 0;
                    for (lists) |list| for (&list.custom) |*entry| {
                        if (!entry.used) continue;
                        if (entry.name.len != 0 and entry.name.start == start) length = @max(length, entry.name.len);
                        if (entry.value.len != 0 and entry.value.start == start) length = @max(length, entry.value.len);
                    };
                    std.mem.copyForwards(u8, self.custom_text[write..][0..length], self.custom_text[start..][0..length]);
                    for (lists) |list| for (&list.custom) |*entry| {
                        if (!entry.used) continue;
                        if (entry.name.len != 0 and entry.name.start == start) entry.name.start = write;
                        if (entry.value.len != 0 and entry.value.start == start) entry.value.start = write;
                    };
                    done_below = start;
                    first = false;
                    write += length;
                }
                self.custom_used = write;
            }

            /// Before the open transaction's first setting change: keep the
            /// values ROLLBACK restores (beginTransaction no longer copies).
            pub fn touch(self: *State) void {
                if (self.tx_epoch == 0 or self.tx_snapshot) return;
                self.tx_start = self.values;
                self.base = self.values;
                self.tx_snapshot = true;
            }

            pub fn sessionUser(self: *const State) u32 {
                return if (self.values.authorization == 0) self.session_role else self.values.authorization;
            }

            /// Whether pg_stat_activity shows this session's query_id:
            /// compute_query_id on or regress (auto computes none, no
            /// module asks for it) while track_activities is on.
            pub fn reportsQueryId(self: *const State) bool {
                const compute = self.values.findCustom(&self.custom_text, "compute_query_id") orelse return false;
                const mode = self.customValue(&self.values.custom[compute]);
                if (!types.same(mode, "on") and !types.same(mode, "regress")) return false;
                const track = self.values.findCustom(&self.custom_text, "track_activities") orelse return true;
                return types.same(self.customValue(&self.values.custom[track]), "on");
            }

            /// The statement EXECUTE runs (the PREPARE body).
            pub fn preparedSource(self: *const State, entry: *const Prepared) []const u8 {
                const whole = spanText(&self.prepared_text, entry.text);
                const end = whole.len -| entry.result_count;
                return whole[@min(entry.body, end)..end];
            }

            /// The client's PREPARE statement (pg_prepared_statements.statement).
            pub fn preparedStatement(self: *const State, entry: *const Prepared) []const u8 {
                const whole = spanText(&self.prepared_text, entry.text);
                return whole[0 .. whole.len -| entry.result_count];
            }

            /// The result columns' DataType bytes.
            pub fn preparedResults(self: *const State, entry: *const Prepared) []const u8 {
                const whole = spanText(&self.prepared_text, entry.text);
                return whole[whole.len -| entry.result_count ..];
            }

            /// Room for `bytes` in prepared_text (compacting the texts of
            /// live statements first when needed); SessionCapacity beyond.
            pub fn appendPrepared(self: *State, bytes: []const u8) Error!Span {
                return self.appendPreparedParts(bytes, "");
            }

            /// appendPrepared of `bytes` then `tail` as one span.
            pub fn appendPreparedParts(self: *State, head: []const u8, tail: []const u8) Error!Span {
                const total = head.len + tail.len;
                if (total > config.prepared_text_bytes - self.prepared_used) {
                    // Slide live texts down in their order (PREPARE is not
                    // transactional: no other copy refers to them).
                    var write: u32 = 0;
                    var floor: u32 = 0;
                    var first = true;
                    while (true) {
                        var next: ?*Prepared = null;
                        for (&self.prepared) |*entry| {
                            if (!entry.used or entry.text.len == 0 or (!first and entry.text.start <= floor)) continue;
                            if (next == null or entry.text.start < next.?.text.start) next = entry;
                        }
                        const entry = next orelse break;
                        floor = entry.text.start;
                        first = false;
                        std.mem.copyForwards(u8, self.prepared_text[write..][0..entry.text.len], self.prepared_text[entry.text.start..][0..entry.text.len]);
                        entry.text.start = write;
                        write += entry.text.len;
                    }
                    self.prepared_used = write;
                    if (total > config.prepared_text_bytes - self.prepared_used) return error.SessionCapacity;
                }
                const start = self.prepared_used;
                @memcpy(self.prepared_text[start..][0..head.len], head);
                @memcpy(self.prepared_text[start + head.len ..][0..tail.len], tail);
                self.prepared_used += @intCast(total);
                return .{ .start = start, .len = @intCast(total) };
            }

            pub fn findPrepared(self: *const State, name: []const u8) ?usize {
                for (&self.prepared, 0..) |*entry, index| {
                    if (entry.used and types.same(entry.name.slice(), name)) return index;
                }
                return null;
            }

            /// A named extended-protocol statement (Parse) as PostgreSQL's
            /// StorePreparedStatement keeps it: one namespace with PREPARE
            /// (42P05 for a taken name), listed by pg_prepared_statements
            /// with from_sql false, executable by EXECUTE. The wire session
            /// keeps its own copy for Bind; this one is the catalog's.
            pub fn registerProtocolStatement(self: *State, name: []const u8, source: []const u8, oids: []const u32, now_us: ?i64) Error!void {
                if (name.len == 0) return;
                if (name.len > config.name_bytes) return error.NameCapacity;
                if (self.findPrepared(name) != null) return error.DuplicateStatement;
                if (oids.len > config.statement_parameters) return error.SessionCapacity;
                if (source.len > config.prepared_bytes) return error.SessionCapacity;
                var slot_index: ?usize = null;
                for (&self.prepared, 0..) |*entry, index| if (!entry.used) {
                    slot_index = index;
                    break;
                };
                const index = slot_index orelse return error.SessionCapacity;
                // The statement is its own body; result types are not known
                // before Bind (result_types NULL).
                const stored = try self.appendPrepared(source);
                const entry = &self.prepared[index];
                entry.* = .{ .used = true, .count = oids.len, .text = stored, .body = 0, .result_count = 0, .from_sql = false, .prepared_us = now_us };
                @memcpy(entry.name.bytes[0..name.len], name);
                entry.name.len = name.len;
                for (oids, 0..) |oid, position| {
                    entry.types[position] = if (oid == 0) .unknown else if (types.typeFromOid(oid)) |data_type| types.typeOfData(data_type) else .unknown;
                    entry.typmods[position] = -1;
                }
            }

            /// Close of a named protocol statement (or its replacement):
            /// the catalog entry goes with the wire session's.
            pub fn dropProtocolStatement(self: *State, name: []const u8) void {
                if (name.len == 0) return;
                const index = self.findPrepared(name) orelse return;
                if (!self.prepared[index].from_sql) self.prepared[index].used = false;
            }

            /// Transaction start: empty savepoint stack; the settings
            /// snapshot is taken by the first change (touch).
            pub fn beginTransaction(self: *State, epoch: u32) void {
                self.tx_snapshot = false;
                self.level = 0;
                self.saved_len = 0;
                self.tx_epoch = epoch;
                self.listen_action_count = 0;
            }

            pub fn endTransaction(self: *State, committed: bool) void {
                if (self.tx_snapshot) {
                    self.values = if (committed) self.base else self.tx_start;
                    self.base = self.values;
                }
                self.tx_snapshot = false;
                self.level = 0;
                self.saved_len = 0;
                self.tx_epoch = 0;
                self.listen_action_count = 0;
                // Old copies are gone: reclaim custom text past half.
                if (self.custom_used > config.setting_text_bytes / 2) self.compactCustom();
            }

            /// Before changing settings inside a savepoint: keep the level's
            /// starting values once (SessionCapacity when the stack is full).
            pub fn preserve(self: *State) Error!void {
                self.touch();
                if (self.tx_epoch == 0 or self.level == 0) return;
                if (self.saved_len != 0 and self.saved[self.saved_len - 1].level == self.level) return;
                if (self.saved_len == config.setting_snapshots) return error.SessionCapacity;
                self.saved[self.saved_len] = .{ .level = self.level, .values = self.values, .base = self.base };
                self.saved_len += 1;
            }

            pub fn savepoint(self: *State) void {
                self.level += 1;
            }

            /// RELEASE of savepoint index `index` (and newer ones): their
            /// changes belong to the enclosing level now.
            pub fn release(self: *State, index: usize) void {
                if (index >= self.level) return;
                var first: ?usize = null;
                for (self.saved[0..self.saved_len], 0..) |entry, position| {
                    if (entry.level >= index + 1) {
                        first = position;
                        break;
                    }
                }
                if (first) |position| {
                    const parent_saved = position != 0 and self.saved[position - 1].level == index;
                    if (parent_saved or index == 0) {
                        self.saved_len = position;
                    } else {
                        self.saved[position].level = index;
                        self.saved_len = position + 1;
                    }
                }
                self.level = index;
            }

            /// ROLLBACK TO savepoint index `index`: settings as it began.
            pub fn rollbackTo(self: *State, index: usize) void {
                self.restoreFrom(index + 1);
                self.level = index + 1;
            }

            /// Restores the values saved for level `level` or deeper (the
            /// state when that level began) and forgets those levels.
            fn restoreFrom(self: *State, level: usize) void {
                for (self.saved[0..self.saved_len], 0..) |entry, position| {
                    if (entry.level < level) continue;
                    self.values = entry.values;
                    self.base = entry.base;
                    self.saved_len = position;
                    return;
                }
            }

            /// An error inside the block: back to the innermost savepoint
            /// (or the transaction start), as AtEOXact_GUC.
            pub fn failScope(self: *State) void {
                if (self.level > 0) {
                    self.restoreFrom(self.level);
                } else if (self.tx_snapshot) {
                    self.values = self.tx_start;
                    self.base = self.tx_start;
                }
            }

            /// Drops LISTEN/UNLISTEN actions taken at savepoint depth >= `min_depth`.
            pub fn discardListen(self: *State, min_depth: usize) void {
                var kept: usize = 0;
                for (self.listen_actions[0..self.listen_action_count]) |action| {
                    if (action.depth >= min_depth) continue;
                    self.listen_actions[kept] = action;
                    kept += 1;
                }
                self.listen_action_count = kept;
            }

            pub fn pushListen(self: *State, kind: ListenKind, channel: []const u8, depth: usize) Error!void {
                if (self.listen_action_count == config.listen_channels) return error.SessionCapacity;
                var action: ListenAction = .{ .kind = kind, .depth = depth };
                if (channel.len > config.name_bytes) return error.NameCapacity;
                @memcpy(action.channel.bytes[0..channel.len], channel);
                action.channel.len = channel.len;
                self.listen_actions[self.listen_action_count] = action;
                self.listen_action_count += 1;
            }
        };

        // ---- cursors ----------------------------------------------------

        pub const Cursor = struct {
            used: bool = false,
            session: u64 = 0,
            name: Name = .{},
            hold: bool = false,
            /// Backward movement allowed (not NO SCROLL).
            scroll: bool = true,
            /// The declaring transaction and its savepoint depth; a held
            /// cursor whose transaction committed has `committed` set.
            epoch: u32 = 0,
            slot: u16 = 0,
            depth: u32 = 0,
            committed: bool = false,
            column_count: usize = 0,
            names: [config.columns]Name = @splat(.{}),
            column_types: [config.columns]types.DataType = @splat(.integer),
            typmods: [config.columns]i32 = @splat(-1),
            has_nominal_types: bool = false,
            nominal_types: [config.columns]types.NominalColumnType = undefined,
            /// The cursor's first row among the pool's rows (its rowids) and
            /// its first cell among the pool's cells: `count` rows of
            /// column_count cells each, row-major.
            base: usize = 0,
            cell_base: usize = 0,
            count: usize = 0,
            value_base: usize = 0,
            value_len: usize = 0,
            /// 0 before the first row, 1..count on a row, count+1 after the last.
            position: usize = 0,
            /// Positioned UPDATE / DELETE (B11 wave 5): the table index a
            /// simply updatable cursor scans (its rows' rowids are kept in
            /// Cursors.rowids), or null.
            table: ?usize = null,
            table_oid: u32 = 0,
            /// Rows of a family scan, or of a FOR UPDATE / SHARE query over
            /// several FROM items: each keeps `carried` entries in
            /// Cursors.rowids (table index << 48 | rowid; 0: no row), one
            /// per FROM item WHERE CURRENT OF can reach, after one entry
            /// per item with the topmost ancestor's OID of its table.
            carried: u8 = 0,
            /// DECLARE ... FOR UPDATE / SHARE (WHERE CURRENT OF's 24000
            /// wording for another table).
            locking: bool = false,
            /// DECLARE ... BINARY (pg_cursors.is_binary; rows still go out
            /// in the client's format).
            binary: bool = false,
            /// DECLARE bound its query but did not run it (PortalStart
            /// without a run): the first FETCH or MOVE runs it at the
            /// DECLARE snapshot (Database.cursor_streams keeps that
            /// snapshot, the parse mode and the query's offset).
            pending: bool = false,
            /// A FETCH or MOVE failed in it (MarkPortalFailed): it can no
            /// longer run, even after ROLLBACK TO a savepoint it outlived.
            failed: bool = false,
            /// pg_cursors (E121-08): the DECLARE text, kept in the cursor's
            /// value bytes at this offset from value_base, and its time.
            statement_offset: usize = 0,
            statement_len: usize = 0,
            created_us: ?i64 = null,
            /// Opened by PL/pgSQL (B11 wave 6): `sequence` orders the opens
            /// (an EXCEPTION block closes the ones opened inside it) and a
            /// pinned portal (a FOR loop's) outlives COMMIT / ROLLBACK in a
            /// procedure until the loop releases it.
            sequence: u64 = 0,
            pinned: bool = false,
            /// Identity of this open (Cursors.takeSerial): a result stream
            /// of a FETCH names the cursor by slot and serial.
            serial: u64 = 0,
            /// Non-zero: the cursor keeps no rows; its query streams from a
            /// scan continuation the database holds under this id (count
            /// stays 0, the rows are read again at the DECLARE snapshot).
            stream: u64 = 0,
        };

        /// Out-of-cell value bytes of the cursor pool (the same area with
        /// Config.external_cursors, whose rows are bound at run time).
        pub const cursor_value_bytes = types.catalogValueBytes(config) / 2;
        const external = config.external_cursors;
        pub const Cursors = struct {
            slots: [config.cursors]Cursor = @splat(.{}),
            /// The materialized rows of every cursor, flat: a cursor's rows
            /// take column_count cells each, so the pool is a cell budget
            /// (narrow cursors hold many rows, wide ones few). Inline: room
            /// for cursor_rows rows of config.columns cells.
            cells: if (external) []V.Cell else [cursor_rows * config.columns]V.Cell = if (external) &.{} else undefined,
            /// Source rowid of each row of a simply updatable cursor (one
            /// per row: the pool's row budget).
            rowids: if (external) []u64 else [cursor_rows]u64 = if (external) &.{} else undefined,
            used_rows: usize = 0,
            used_cells: usize = 0,

            value_backing: if (external) []u8 else [cursor_value_bytes]u8 = if (external) &.{} else undefined,
            value_used: usize = 0,
            /// The next PL/pgSQL open's sequence number (B11 wave 6).
            next_sequence: u64 = 1,
            next_serial: u64 = 0,
            /// One past the highest open slot (B12 wave 7, per-statement
            /// cost): every used slot lies below it, so the per-transaction
            /// and per-statement scans cover open cursors, not the pool.
            slot_end: usize = 0,

            /// Row `index` (0-based) of an open cursor.
            pub fn rowCells(self: anytype, cursor: *const Cursor, index: usize) switch (@TypeOf(self)) {
                *Cursors => []V.Cell,
                else => []const V.Cell,
            } {
                return self.cells[cursor.cell_base + index * cursor.column_count ..][0..cursor.column_count];
            }

            /// Whether `rows` more rows of `width` cells fit the pool.
            pub fn fits(self: *const Cursors, rows: usize, width: usize) bool {
                if (rows > self.rowids.len - @min(self.used_rows, self.rowids.len)) return false;
                const cells = std.math.mul(usize, rows, width) catch return false;
                return cells <= self.cells.len - @min(self.used_cells, self.cells.len);
            }
            /// Slot `index` (from free()) now holds an open cursor.
            pub fn occupy(self: *Cursors, index: usize) void {
                self.slot_end = @max(self.slot_end, index + 1);
            }

            /// A fresh cursor identity (never 0).
            pub fn takeSerial(self: *Cursors) u64 {
                self.next_serial +%= 1;
                if (self.next_serial == 0) self.next_serial = 1;
                return self.next_serial;
            }

            pub fn find(self: *const Cursors, session: u64, name: []const u8) ?usize {
                for (self.slots[0..self.slot_end], 0..) |*cursor, index| {
                    if (cursor.used and cursor.session == session and types.same(cursor.name.slice(), name)) return index;
                }
                return null;
            }

            pub fn free(self: *const Cursors) ?usize {
                for (&self.slots, 0..) |*cursor, index| if (!cursor.used) return index;
                return null;
            }

            /// Entries of the rowid pool `cursor` holds.
            fn rowidCount(cursor: *const Cursor) usize {
                return if (cursor.carried == 0) cursor.count else (cursor.count + 1) * cursor.carried;
            }

            /// Takes `count` rows from row `first` (0-based) out of a
            /// cursor that names one base row per row, and out of the pool.
            pub fn removeRows(self: *Cursors, index: usize, first: usize, count: usize) void {
                const cursor = &self.slots[index];
                if (count == 0 or cursor.carried != 0) return;
                const base = cursor.base;
                const cell_base = cursor.cell_base;
                const id_at = base + first;
                const cell_at = cell_base + first * cursor.column_count;
                const cells = count * cursor.column_count;
                std.mem.copyForwards(u64, self.rowids[id_at .. self.used_rows - count], self.rowids[id_at + count .. self.used_rows]);
                std.mem.copyForwards(V.Cell, self.cells[cell_at .. self.used_cells - cells], self.cells[cell_at + cells .. self.used_cells]);
                self.used_rows -= count;
                self.used_cells -= cells;
                cursor.count -= count;
                for (self.slots[0..self.slot_end], 0..) |*other, position| if (other.used and position != index) {
                    if (other.base > base) other.base -= count;
                    if (cells != 0 and other.cell_base > cell_base) other.cell_base -= cells;
                };
            }

            /// Releases a cursor and compacts the shared row pool.
            pub fn close(self: *Cursors, index: usize) void {
                const cursor = &self.slots[index];
                if (!cursor.used) return;
                const base = cursor.base;
                const count = cursor.count;
                const ids = rowidCount(cursor);
                const cell_base = cursor.cell_base;
                const cells = count * cursor.column_count;
                const value_base = cursor.value_base;
                const value_len = cursor.value_len;
                cursor.* = .{};
                while (self.slot_end != 0 and !self.slots[self.slot_end - 1].used) self.slot_end -= 1;
                // A cursor without rows (an empty or streamed one) still
                // owns its statement text in the value bytes.
                if (ids != 0) {
                    std.mem.copyForwards(u64, self.rowids[base .. self.used_rows - ids], self.rowids[base + ids .. self.used_rows]);
                    self.used_rows -= ids;
                }
                if (cells != 0) {
                    std.mem.copyForwards(V.Cell, self.cells[cell_base .. self.used_cells - cells], self.cells[cell_base + cells .. self.used_cells]);
                    self.used_cells -= cells;
                }
                if (value_len != 0) {
                    const tail = self.value_backing[value_base + value_len .. self.value_used];
                    std.mem.copyForwards(u8, self.value_backing[value_base .. value_base + tail.len], tail);
                    self.value_used -= value_len;
                }
                if (ids == 0 and value_len == 0) return;
                for (self.slots[0..self.slot_end]) |*other| if (other.used) {
                    // Rows and value bytes are each allocated in open
                    // order, but a cursor without rows shares its base
                    // with the next one: move each area on its own.
                    if (ids != 0 and other.base > base) other.base -= ids;
                    if (cells != 0 and other.cell_base > cell_base) other.cell_base -= cells;
                    if (value_len == 0 or other.value_base < value_base + value_len) continue;
                    for (self.cells[other.cell_base..][0 .. other.count * other.column_count]) |*cell| {
                        if (V.outOfLine(cell)) |bytes| {
                            const offset = @intFromPtr(bytes.ptr) - @intFromPtr(self.value_backing[0..].ptr);
                            cell.* = V.relocated(cell, self.value_backing[offset - value_len ..][0..bytes.len]);
                        }
                    }
                    other.value_base -= value_len;
                };
            }

            pub fn closeSession(self: *Cursors, session: u64) void {
                // close() may lower slot_end past freed trailing slots.
                var index: usize = 0;
                while (index < self.slot_end) : (index += 1) {
                    if (self.slots[index].used and self.slots[index].session == session) self.close(index);
                }
            }

            /// Transaction end: non-held cursors close; on abort so does
            /// every cursor declared in it.
            pub fn endTransaction(self: *Cursors, slot: u16, epoch: u32, committed: bool) void {
                var index: usize = 0;
                while (index < self.slot_end) : (index += 1) {
                    const cursor = &self.slots[index];
                    if (!cursor.used or cursor.committed or cursor.slot != slot or cursor.epoch != epoch) continue;
                    if (committed and cursor.hold) cursor.committed = true else self.close(index);
                }
            }

            /// ROLLBACK TO / a failed scope: cursors this transaction
            /// declared at savepoint depth >= `min_depth` are dropped.
            pub fn rollbackTo(self: *Cursors, slot: u16, epoch: u32, min_depth: usize) void {
                var index: usize = 0;
                while (index < self.slot_end) : (index += 1) {
                    const cursor = &self.slots[index];
                    if (cursor.used and !cursor.committed and cursor.slot == slot and cursor.epoch == epoch and cursor.depth >= min_depth) self.close(index);
                }
            }

            /// Fair share of the cursor slots, rows and cells (Config.
            /// pool_reserve_divisor, RB-15): once few are free, a session
            /// that already holds its share opens no more. `rows` rows of
            /// `width` cells must fit the pool.
            pub fn admit(self: *const Cursors, session: u64, rows: usize, width: usize) bool {
                if (!self.fits(rows, width)) return false;
                if (config.pool_reserve_divisor == 0) return true;
                const slot_reserve = @max(1, config.cursors / config.pool_reserve_divisor);
                var free_slots: usize = 0;
                var held_slots: usize = 0;
                var held_rows: usize = 0;
                var held_cells: usize = 0;
                for (&self.slots) |*cursor| {
                    if (!cursor.used) {
                        free_slots += 1;
                    } else if (cursor.session == session) {
                        held_slots += 1;
                        held_rows += cursor.count;
                        held_cells += cursor.count * cursor.column_count;
                    }
                }
                if (free_slots <= slot_reserve and held_slots >= slot_reserve) return false;
                return fairShare(self.rowids.len, self.used_rows, held_rows, rows) and
                    fairShare(self.cells.len, self.used_cells, held_cells, rows * width);
            }

            /// `wanted` more of a pool of `capacity` (`used` taken, `held`
            /// by this session) leaves the reserve free or stays within it.
            fn fairShare(capacity: usize, used: usize, held: usize, wanted: usize) bool {
                const reserve = @max(1, capacity / config.pool_reserve_divisor);
                const left = capacity - @min(used, capacity);
                if (wanted > left) return false;
                return left - wanted >= reserve or held + wanted <= reserve;
            }

            pub fn openCount(self: *const Cursors) usize {
                var count: usize = 0;
                for (self.slots[0..self.slot_end]) |*cursor| if (cursor.used) {
                    count += 1;
                };
                return count;
            }
        };

        /// One FETCH/MOVE step over `count` rows: the rows to return (in
        /// order, 1-based indices from `first` stepping by `step`) and the
        /// new position. PostgreSQL's PortalRunSelect / DoPortalRunFetch.
        pub const Move = struct { first: usize = 0, rows: usize = 0, backward: bool = false, position: usize = 0 };

        pub fn relativeMove(position: usize, total: usize, forward: bool, wanted: u64) Move {
            var out: Move = .{ .position = position, .backward = !forward };
            if (forward) {
                const available: u64 = if (position >= total) 0 else total - position;
                const take: u64 = @min(wanted, available);
                out.first = position + 1;
                out.rows = @intCast(take);
                out.position = if (take < wanted) total + 1 else position + @as(usize, @intCast(take));
            } else {
                const start = if (position > total) total + 1 else position;
                const available: u64 = if (start <= 1) 0 else start - 1;
                const take: u64 = @min(wanted, available);
                out.first = if (start == 0) 0 else start - 1;
                out.rows = @intCast(take);
                out.position = if (take < wanted) 0 else start - @as(usize, @intCast(take));
            }
            return out;
        }

        /// ABSOLUTE n (negative from the end; 0 is before the first row).
        pub fn absoluteMove(total: usize, target: i64) Move {
            if (target == 0) return .{ .position = 0 };
            if (target > 0) {
                const wanted: u64 = @intCast(target);
                if (wanted > total) return .{ .position = total + 1 };
                return .{ .first = @intCast(wanted), .rows = 1, .position = @intCast(wanted) };
            }
            const back: u64 = @abs(target);
            if (back > total) return .{ .position = 0 };
            const row: usize = total + 1 - @as(usize, @intCast(back));
            return .{ .first = row, .rows = 1, .position = row };
        }

        /// RELATIVE n; RELATIVE 0 returns the current row (if any).
        pub fn relativePosition(position: usize, total: usize, offset: i64) Move {
            if (offset == 0) {
                if (position >= 1 and position <= total) return .{ .first = position, .rows = 1, .position = position };
                return .{ .position = position };
            }
            const signed: i128 = @as(i128, position) + offset;
            if (signed <= 0) return .{ .position = 0 };
            if (signed > total) return .{ .position = total + 1 };
            const row: usize = @intCast(signed);
            return .{ .first = row, .rows = 1, .position = row };
        }

        // ---- LISTEN / NOTIFY ----------------------------------------------

        pub const Note = struct {
            channel: Name = .{},
            payload: [config.notify_payload_bytes]u8 = undefined,
            payload_len: usize = 0,
            pid: u32 = 0,

            pub fn payloadSlice(self: *const Note) []const u8 {
                return self.payload[0..self.payload_len];
            }
        };

        pub const PendingNote = struct {
            used: bool = false,
            slot: u16 = 0,
            epoch: u32 = 0,
            /// User savepoint depth and command id of the NOTIFY.
            depth: usize = 0,
            cid: u32 = 0,
            seq: u64 = 0,
            note: Note = .{},
        };

        pub const Listener = struct {
            used: bool = false,
            session: u64 = 0,
            position: u64 = 0,
            channels: [config.listen_channels]Name = undefined,
            count: usize = 0,

            pub fn listening(self: *const Listener, channel: []const u8) bool {
                for (self.channels[0..self.count]) |*name| if (types.same(name.slice(), channel)) return true;
                return false;
            }
        };

        pub const Notify = struct {
            queue: [config.notify_queue]Note = undefined,
            /// Position of the next committed entry.
            head: u64 = 0,
            pending: [config.notify_pending]PendingNote = @splat(.{}),
            pending_seq: u64 = 0,
            /// One past the highest used pending entry (B12 wave 7,
            /// per-statement cost): every commit and failed statement scans
            /// the pending NOTIFYs, which are almost always none, so scans
            /// stop here instead of at Config.notify_pending.
            pending_end: usize = 0,
            /// One past the highest listener slot taken (B12 wave 7): a
            /// listener holds every channel name it listens on, so the
            /// listener lookup each commit makes scans the slots taken,
            /// not Config.listeners of them.
            listener_end: usize = 0,
            listeners: [config.listeners]Listener = @splat(.{}),

            pub fn tail(self: *const Notify) u64 {
                var out = self.head;
                for (self.listeners[0..self.listener_end]) |*listener| if (listener.used) {
                    out = @min(out, listener.position);
                };
                return out;
            }

            pub fn pendingCount(self: *const Notify) usize {
                var count: usize = 0;
                for (self.pending[0..self.pending_end]) |*entry| if (entry.used) {
                    count += 1;
                };
                return count;
            }

            /// Queues one NOTIFY of transaction `slot` (dropped when an
            /// identical one is already pending, as PostgreSQL folds them).
            pub fn enqueue(self: *Notify, slot: u16, epoch: u32, depth: usize, cid: u32, channel: []const u8, payload: []const u8, pid: u32) Error!void {
                if (channel.len == 0 or channel.len > config.name_bytes) return error.InvalidParameterValue;
                // PostgreSQL: the payload must be shorter than 8000 bytes.
                if (payload.len >= 8000) return error.InvalidParameterValue;
                if (payload.len > config.notify_payload_bytes) return error.SessionCapacity;
                for (self.pending[0..self.pending_end]) |*entry| {
                    if (entry.used and entry.slot == slot and entry.epoch == epoch and types.same(entry.note.channel.slice(), channel) and types.same(entry.note.payloadSlice(), payload)) return;
                }
                const used = self.pendingCount();
                const unread = self.head - self.tail();
                if (unread + used + 1 > config.notify_queue) return error.SessionCapacity;
                for (&self.pending, 0..) |*entry, index| if (!entry.used) {
                    self.pending_end = @max(self.pending_end, index + 1);
                    self.pending_seq += 1;
                    entry.* = .{ .used = true, .slot = slot, .epoch = epoch, .depth = depth, .cid = cid, .seq = self.pending_seq };
                    @memcpy(entry.note.channel.bytes[0..channel.len], channel);
                    entry.note.channel.len = channel.len;
                    @memcpy(entry.note.payload[0..payload.len], payload);
                    entry.note.payload_len = payload.len;
                    entry.note.pid = pid;
                    return;
                };
                return error.SessionCapacity;
            }

            /// Commit: appends the transaction's entries in NOTIFY order
            /// (space was reserved when each was queued).
            pub fn publish(self: *Notify, slot: u16, epoch: u32) void {
                defer self.trimPending();
                while (true) {
                    var best: ?usize = null;
                    for (self.pending[0..self.pending_end], 0..) |*entry, index| {
                        if (!entry.used or entry.slot != slot or entry.epoch != epoch) continue;
                        if (best == null or entry.seq < self.pending[best.?].seq) best = index;
                    }
                    const index = best orelse return;
                    const entry = &self.pending[index];
                    if (self.head - self.tail() < config.notify_queue) {
                        self.queue[@intCast(self.head % config.notify_queue)] = entry.note;
                        self.head += 1;
                    }
                    entry.used = false;
                }
            }

            /// Abort (all), a rolled-back savepoint (depth > `depth`) or a
            /// failed statement (command id `cid`).
            pub fn discard(self: *Notify, slot: u16, epoch: u32, min_depth: usize, cid: ?u32) void {
                defer self.trimPending();
                for (self.pending[0..self.pending_end]) |*entry| {
                    if (!entry.used or entry.slot != slot or entry.epoch != epoch) continue;
                    if (cid) |statement| {
                        if (entry.cid == statement) entry.used = false;
                    } else if (entry.depth >= min_depth) entry.used = false;
                }
            }

            /// Lowers pending_end past freed trailing entries.
            fn trimPending(self: *Notify) void {
                while (self.pending_end != 0 and !self.pending[self.pending_end - 1].used) self.pending_end -= 1;
            }

            pub fn findListener(self: *const Notify, session: u64) ?usize {
                for (self.listeners[0..self.listener_end], 0..) |*listener, index| if (listener.used and listener.session == session) return index;
                return null;
            }

            /// Applies a session's committed LISTEN/UNLISTEN actions. A new
            /// listener starts at the head (entries committed later).
            pub fn applyListen(self: *Notify, state: *State) void {
                for (state.listen_actions[0..state.listen_action_count]) |*action| {
                    const existing = self.findListener(state.id);
                    switch (action.kind) {
                        .listen => {
                            const index = existing orelse blk: {
                                for (&self.listeners, 0..) |*listener, candidate| if (!listener.used) {
                                    listener.* = .{ .used = true, .session = state.id, .position = self.head };
                                    self.listener_end = @max(self.listener_end, candidate + 1);
                                    break :blk candidate;
                                };
                                continue; // capacity was checked when LISTEN ran
                            };
                            const listener = &self.listeners[index];
                            if (listener.listening(action.channel.slice())) continue;
                            if (listener.count == config.listen_channels) continue;
                            listener.channels[listener.count] = action.channel;
                            listener.count += 1;
                        },
                        .unlisten => if (existing) |index| {
                            const listener = &self.listeners[index];
                            var position: usize = 0;
                            while (position < listener.count) {
                                if (types.same(listener.channels[position].slice(), action.channel.slice())) {
                                    for (position + 1..listener.count) |next| listener.channels[next - 1] = listener.channels[next];
                                    listener.count -= 1;
                                } else position += 1;
                            }
                        },
                        .unlisten_all => if (existing) |index| {
                            self.listeners[index].count = 0;
                        },
                    }
                }
                state.listen_action_count = 0;
                if (self.findListener(state.id)) |index| {
                    if (self.listeners[index].count == 0) self.listeners[index] = .{};
                }
                state.listener = if (self.findListener(state.id)) |index| @intCast(index) else null;
            }

            /// Can a LISTEN of `channel` by `session` be honoured at commit?
            pub fn listenRoom(self: *const Notify, state: *const State, channel: []const u8) bool {
                var channels: usize = 0;
                if (self.findListener(state.id)) |index| {
                    const listener = &self.listeners[index];
                    if (listener.listening(channel)) return true;
                    channels = listener.count;
                } else {
                    var free_listener = false;
                    for (&self.listeners) |*listener| free_listener = free_listener or !listener.used;
                    if (!free_listener) return false;
                }
                for (state.listen_actions[0..state.listen_action_count]) |*action| if (action.kind == .listen) {
                    channels += 1;
                };
                return channels < config.listen_channels;
            }

            /// The next committed notification for a listening session.
            pub fn take(self: *Notify, session: u64, out: *Note) bool {
                const index = self.findListener(session) orelse return false;
                const listener = &self.listeners[index];
                if (self.head - listener.position > config.notify_queue) listener.position = self.head - config.notify_queue;
                while (listener.position < self.head) {
                    const entry = &self.queue[@intCast(listener.position % config.notify_queue)];
                    listener.position += 1;
                    if (listener.listening(entry.channel.slice())) {
                        out.* = entry.*;
                        return true;
                    }
                }
                return false;
            }

            pub fn removeListener(self: *Notify, session: u64) void {
                if (self.findListener(session)) |index| self.listeners[index] = .{};
            }
        };

        pub fn sameInsensitive(a: []const u8, b: []const u8) bool {
            if (a.len != b.len) return false;
            for (a, b) |x, y| if (types.lower(x) != types.lower(y)) return false;
            return true;
        }
    };
}
