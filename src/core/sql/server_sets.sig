//! PostgreSQL's functions over the server's own files and state (genfile.c,
//! pg_controldata.c, mcxtfuncs.c, pg_timezone_names): their names, result
//! columns and the rows. The rows come from the server's file streams
//! (large_object_file.Access) and from what the server tells about itself
//! (activity.ServerStats.files); what neither tells is NULL or an error,
//! never an invented value.
const std = @import("std");
const types = @import("types.sig");
const temporal = @import("temporal.sig");
const tzif = @import("tzif.sig");
const activity = @import("activity.sig");
const files_module = @import("large_object_file.sig");
const Field = @import("sequence_data.sig").ParameterField;
const Error = types.Error;

/// The set-returning functions; each may stand in FROM or a select list.
pub const Set = enum(u8) {
    archive_status, summaries, logical_snapshots, logical_mappings, replslot,
    waldir, logdir, tmpdir, dir, timezone_names,
};

/// The functions returning one record.
pub const Record = enum(u8) { stat_file, checkpoint, init, recovery, system };

const file_fields = [_]Field{ .{ .name = "name", .ty = .text }, .{ .name = "size", .ty = .int8 }, .{ .name = "modification", .ty = .timestamptz } };
const zone_fields = [_]Field{ .{ .name = "name", .ty = .text }, .{ .name = "abbrev", .ty = .text }, .{ .name = "utc_offset", .ty = .interval }, .{ .name = "is_dst", .ty = .boolean } };

const Entry = struct { name: []const u8, set: Set };
const entries = [_]Entry{
    .{ .name = "pg_ls_archive_statusdir", .set = .archive_status }, .{ .name = "pg_ls_summariesdir", .set = .summaries },
    .{ .name = "pg_ls_logicalsnapdir", .set = .logical_snapshots }, .{ .name = "pg_ls_logicalmapdir", .set = .logical_mappings },
    .{ .name = "pg_ls_replslotdir", .set = .replslot },             .{ .name = "pg_ls_waldir", .set = .waldir },
    .{ .name = "pg_ls_logdir", .set = .logdir },                    .{ .name = "pg_ls_tmpdir", .set = .tmpdir },
    .{ .name = "pg_ls_dir", .set = .dir },                          .{ .name = "pg_timezone_names", .set = .timezone_names },
};

pub fn lookup(name: []const u8) ?Set {
    if (name.len < 9 or !types.same(name[0..3], "pg_")) return null;
    for (entries) |entry| if (types.same(name, entry.name)) return entry.set;
    return null;
}

pub fn nameOf(set: Set) []const u8 {
    for (entries) |entry| if (entry.set == set) return entry.name;
    unreachable;
}

/// The OUT columns; null: a setof text function (pg_ls_dir).
pub fn fields(set: Set) ?[]const Field {
    return switch (set) {
        .dir => null,
        .timezone_names => &zone_fields,
        else => &file_fields,
    };
}

/// The argument types of a call with `count` arguments; null: no such
/// function.
pub fn arguments(set: Set, count: usize) ?[]const @import("ast.sig").Type {
    return switch (set) {
        .replslot => if (count == 1) &.{.text} else null,
        .tmpdir => switch (count) {
            0 => &.{},
            1 => &.{.oid},
            else => null,
        },
        .dir => switch (count) {
            1 => &.{.text},
            3 => &.{ .text, .boolean, .boolean },
            else => null,
        },
        else => if (count == 0) &.{} else null,
    };
}

/// pg_proc's OID (0: PUBLIC may execute it).
pub fn restrictedOid(set: Set, count: usize) u32 {
    return switch (set) {
        .archive_status => 5031,
        .summaries => 6400,
        .logical_snapshots => 6270,
        .logical_mappings => 6271,
        .replslot => 6272,
        .waldir => 3354,
        .logdir => 3353,
        .tmpdir => if (count == 0) 5029 else 5030,
        .dir => if (count == 1) 2625 else 3297,
        .timezone_names => 0,
    };
}

pub const stat_file_fields = [_]Field{
    .{ .name = "size", .ty = .int8 },          .{ .name = "access", .ty = .timestamptz },
    .{ .name = "modification", .ty = .timestamptz }, .{ .name = "change", .ty = .timestamptz },
    .{ .name = "creation", .ty = .timestamptz },     .{ .name = "isdir", .ty = .boolean },
};
pub const checkpoint_fields = [_]Field{
    .{ .name = "checkpoint_lsn", .ty = .pg_lsn },      .{ .name = "redo_lsn", .ty = .pg_lsn },
    .{ .name = "redo_wal_file", .ty = .text },         .{ .name = "timeline_id", .ty = .int4 },
    .{ .name = "prev_timeline_id", .ty = .int4 },      .{ .name = "full_page_writes", .ty = .boolean },
    .{ .name = "next_xid", .ty = .text },              .{ .name = "next_oid", .ty = .oid },
    .{ .name = "next_multixact_id", .ty = .xid },      .{ .name = "next_multi_offset", .ty = .xid },
    .{ .name = "oldest_xid", .ty = .xid },             .{ .name = "oldest_xid_dbid", .ty = .oid },
    .{ .name = "oldest_active_xid", .ty = .xid },      .{ .name = "oldest_multi_xid", .ty = .xid },
    .{ .name = "oldest_multi_dbid", .ty = .oid },      .{ .name = "oldest_commit_ts_xid", .ty = .xid },
    .{ .name = "newest_commit_ts_xid", .ty = .xid },   .{ .name = "checkpoint_time", .ty = .timestamptz },
};
pub const init_fields = [_]Field{
    .{ .name = "max_data_alignment", .ty = .int4 },    .{ .name = "database_block_size", .ty = .int4 },
    .{ .name = "blocks_per_segment", .ty = .int4 },    .{ .name = "wal_block_size", .ty = .int4 },
    .{ .name = "bytes_per_wal_segment", .ty = .int4 }, .{ .name = "max_identifier_length", .ty = .int4 },
    .{ .name = "max_index_columns", .ty = .int4 },     .{ .name = "max_toast_chunk_size", .ty = .int4 },
    .{ .name = "large_object_chunk_size", .ty = .int4 }, .{ .name = "float8_pass_by_value", .ty = .boolean },
    .{ .name = "data_page_checksum_version", .ty = .int4 }, .{ .name = "default_char_signedness", .ty = .boolean },
};
pub const recovery_fields = [_]Field{
    .{ .name = "min_recovery_end_lsn", .ty = .pg_lsn }, .{ .name = "min_recovery_end_timeline", .ty = .int4 },
    .{ .name = "backup_start_lsn", .ty = .pg_lsn },     .{ .name = "backup_end_lsn", .ty = .pg_lsn },
    .{ .name = "end_of_backup_record_required", .ty = .boolean },
};
pub const system_fields = [_]Field{
    .{ .name = "pg_control_version", .ty = .int4 }, .{ .name = "catalog_version_no", .ty = .int4 },
    .{ .name = "system_identifier", .ty = .int8 },  .{ .name = "pg_control_last_modified", .ty = .timestamptz },
};

pub fn recordFields(record: Record) []const Field {
    return switch (record) {
        .stat_file => &stat_file_fields,
        .checkpoint => &checkpoint_fields,
        .init => &init_fields,
        .recovery => &recovery_fields,
        .system => &system_fields,
    };
}

/// Receives a function's rows as cells (Values(config).Cell); false ends
/// them. SessionCall.server_rows passes its address in `out`.
pub fn Sink(comptime Cell: type) type {
    return struct {
        context: *anyopaque,
        row: *const fn (context: *anyopaque, cells: []const Cell) Error!bool,
    };
}

/// SessionCall.server_rows' `x`: a Set, or a Record from 100.
pub const record_base: i64 = 100;

/// The rows, over the database `Db` (sql.sig's Database).
pub fn Rows(comptime Db: type, comptime Cell: type) type {
    return struct {
        const RowSink = Sink(Cell);

        /// `which` and `count` as the call has them; `text` its first text
        /// argument, `number` its oid one; flags 1 missing_ok, 2
        /// include_dot_dirs.
        pub noinline fn run(db: *Db, which: i64, text: []const u8, number: i64, flags: u8, sink: *const RowSink) Error!void {
            if (which >= record_base) return switch (@as(Record, @enumFromInt(which - record_base))) {
                .stat_file => statFile(db, text, flags & 1 != 0, sink),
                .checkpoint => checkpoint(db, sink),
                .init => initial(sink),
                .recovery => recovery(sink),
                .system => system(db, sink),
            };
            return switch (@as(Set, @enumFromInt(which))) {
                // RamSQL archives and summarizes no WAL (missing_ok in
                // PostgreSQL too), and decodes none.
                .archive_status, .summaries => {},
                .logical_snapshots => openFailure(db, "pg_logical/snapshots", error.UndefinedFile),
                .logical_mappings => openFailure(db, "pg_logical/mappings", error.UndefinedFile),
                .replslot => db.raiseWith(error.UndefinedObject).message("replication slot \"{s}\" does not exist", .{text}).raise(),
                .waldir => walFiles(db, sink),
                .logdir => logFiles(db, sink),
                .tmpdir => temporaryFiles(db, number, sink),
                .dir => directory(db, text, flags & 1 != 0, flags & 2 != 0, sink),
                .timezone_names => zoneNames(db, sink),
            };
        }

        fn access(db: *Db) Error!*const files_module.Access.More {
            if (db.large_object_files) |*files| if (files.more) |more| if (more.status != null and more.list != null) return more;
            return db.raiseWith(error.UnsupportedStatement).message("reading server directories is not supported by this server", .{}).raise();
        }

        fn told(db: *Db) activity.ServerStats {
            var stats: activity.ServerStats = .{};
            if (db.activity_registry) |registry| if (registry.server_stats) |fill| fill(registry.ptr, &stats);
            return stats;
        }

        fn reasonOf(err: Error) []const u8 {
            return switch (err) {
                error.UndefinedFile => "No such file or directory",
                error.InsufficientPrivilege => "Permission denied",
                error.WrongObjectType => "Not a directory",
                error.NameCapacity => "File name too long",
                else => "Input/output error",
            };
        }

        /// errcode_for_file_access.
        fn codeOf(err: Error) Error {
            return switch (err) {
                error.UndefinedFile, error.InsufficientPrivilege, error.WrongObjectType => err,
                else => error.FileAccessFailure,
            };
        }

        /// ReadDir's report for a directory that did not open.
        fn openFailure(db: *Db, path: []const u8, err: Error) Error {
            return db.raiseWith(codeOf(err)).message("could not open directory \"{s}\": {s}", .{ path, reasonOf(err) }).raise();
        }

        fn statFailure(db: *Db, path: []const u8, err: Error) Error {
            return db.raiseWith(codeOf(err)).message("could not stat file \"{s}\": {s}", .{ path, reasonOf(err) }).raise();
        }

        /// A directory walk: the caller's visitor, and its own failure
        /// kept apart from the directory's.
        const Walk = struct {
            db: *Db,
            context: *anyopaque,
            entry: *const fn (context: *anyopaque, name: []const u8) Error!bool,
            failed: bool = false,

            fn each(context: *anyopaque, name: []const u8) Error!bool {
                const walk: *Walk = @ptrCast(@alignCast(context));
                errdefer walk.failed = true;
                try walk.db.session.checkpoint();
                return walk.entry(walk.context, name);
            }
        };

        fn list(db: *Db, path: []const u8, missing_ok: bool, context: *anyopaque, entry: *const fn (context: *anyopaque, name: []const u8) Error!bool) Error!void {
            const more = try access(db);
            var walk: Walk = .{ .db = db, .context = context, .entry = entry };
            more.list.?(if (path.len == 0) "." else path, .{ .context = &walk, .each = &Walk.each }) catch |err| {
                if (walk.failed) return err;
                if (missing_ok and err == error.UndefinedFile) return;
                return openFailure(db, path, err);
            };
        }

        /// pg_ls_dir.
        fn directory(db: *Db, path: []const u8, missing_ok: bool, dots: bool, sink: *const RowSink) Error!void {
            try db.checkServerPath(path);
            const Visitor = struct {
                sink: *const RowSink,
                dots: bool,
                fn entry(context: *anyopaque, name: []const u8) Error!bool {
                    const visitor: *@This() = @ptrCast(@alignCast(context));
                    if (!visitor.dots and (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, ".."))) return true;
                    return visitor.sink.row(visitor.sink.context, &.{try Db.serverRowText(name)});
                }
            };
            var visitor: Visitor = .{ .sink = sink, .dots = dots };
            return list(db, path, missing_ok, &visitor, &Visitor.entry);
        }

        /// pg_ls_dir_files: the regular files of `path`, hidden ones left
        /// out; with `suffix`, only the names that end in it.
        fn regularFiles(db: *Db, path: []const u8, missing_ok: bool, suffix: []const u8, sink: *const RowSink) Error!void {
            const Visitor = struct {
                db: *Db,
                more: *const files_module.Access.More,
                path: []const u8,
                suffix: []const u8,
                sink: *const RowSink,
                fn entry(context: *anyopaque, name: []const u8) Error!bool {
                    const visitor: *@This() = @ptrCast(@alignCast(context));
                    if (name.len == 0 or name[0] == '.' or !std.mem.endsWith(u8, name, visitor.suffix)) return true;
                    var buffer: [8192]u8 = undefined;
                    const full = std.fmt.bufPrint(&buffer, "{s}/{s}", .{ if (visitor.path.len == 0) "." else visitor.path, name }) catch return error.NameCapacity;
                    const status = visitor.more.status.?(full) catch |err| {
                        // A file deleted meanwhile.
                        if (err == error.UndefinedFile) return true;
                        return statFailure(visitor.db, full, err);
                    };
                    if (!status.regular) return true;
                    return visitor.sink.row(visitor.sink.context, &.{ try Db.serverRowText(name), .{ .integer = std.math.cast(i64, status.size) orelse return error.NumericValueOutOfRange }, seconds(status.modified_us) });
                }
            };
            var visitor: Visitor = .{ .db = db, .more = try access(db), .path = path, .suffix = suffix, .sink = sink };
            return list(db, path, missing_ok, &visitor, &Visitor.entry);
        }

        /// The write-ahead log files: those beside the server's log that
        /// share its file type (every generation, and other databases').
        fn walFiles(db: *Db, sink: *const RowSink) Error!void {
            const path = told(db).files.wal_path;
            if (path.len == 0) return db.raiseWith(error.UnsupportedStatement).message("this server keeps no write-ahead log files", .{}).raise();
            const parent = std.fs.path.dirname(path) orelse "";
            return regularFiles(db, parent, false, std.fs.path.extension(path), sink);
        }

        /// pg_ls_logdir: log_directory, as the setting names it.
        fn logFiles(db: *Db, sink: *const RowSink) Error!void {
            var buffer: [1024]u8 = undefined;
            const length = try db.serverSetting("log_directory", &buffer);
            return regularFiles(db, buffer[0..length], false, "", sink);
        }

        /// pg_ls_tmpdir: the tablespace's pgsql_tmp (missing_ok). Sorts and
        /// hash tables spill to no file here, so it is normally not there.
        fn temporaryFiles(db: *Db, tablespace: i64, sink: *const RowSink) Error!void {
            var buffer: [64]u8 = undefined;
            const oid: u32 = std.math.cast(u32, tablespace) orelse return error.UndefinedObject;
            if (oid != 1663 and oid != 1664 and !db.tablespaceExists(oid))
                return db.raiseWith(error.UndefinedObject).message("tablespace with OID {d} does not exist", .{oid}).raise();
            const path = if (oid == 1663 or oid == 1664) "base/pgsql_tmp" else std.fmt.bufPrint(&buffer, "pg_tblspc/{d}/pgsql_tmp", .{oid}) catch unreachable;
            return regularFiles(db, path, true, "", sink);
        }

        /// time_t_to_timestamptz: whole seconds.
        fn seconds(us: ?i64) Cell {
            const value = us orelse return .null_value;
            return .{ .timestamptz = @divFloor(value, temporal.usecs_per_second) * temporal.usecs_per_second };
        }

        /// pg_stat_file: no row for a missing file with `missing_ok`.
        fn statFile(db: *Db, path: []const u8, missing_ok: bool, sink: *const RowSink) Error!void {
            try db.checkServerPath(path);
            const more = try access(db);
            const status = more.status.?(path) catch |err| {
                if (missing_ok and err == error.UndefinedFile) return;
                return statFailure(db, path, err);
            };
            _ = try sink.row(sink.context, &.{
                .{ .integer = std.math.cast(i64, status.size) orelse return error.NumericValueOutOfRange },
                seconds(status.accessed_us), seconds(status.modified_us), seconds(status.changed_us), seconds(status.created_us),
                .{ .boolean = status.directory },
            });
        }

        /// pg_control_checkpoint. The transaction and object counters are
        /// the database's; the checkpoint's own values are the server's.
        /// There are no multixacts, commit timestamps or full-page images.
        fn checkpoint(db: *Db, sink: *const RowSink) Error!void {
            const control = told(db).files.control;
            var next: [24]u8 = undefined;
            const xid = try db.nextTransaction();
            const next_xid = std.fmt.bufPrint(&next, "{d}:{d}", .{ xid >> 32, xid & 0xffff_ffff }) catch unreachable;
            const location: Cell = if (control.checkpoint_lsn) |lsn| .{ .pg_lsn = lsn } else .null_value;
            _ = try sink.row(sink.context, &.{
                location, location, .null_value,
                // Timeline 1: RamSQL never forks one.
                .{ .integer = 1 }, .{ .integer = 1 }, .null_value,
                try Db.serverRowText(next_xid), .{ .integer = db.nextObject() },
                .null_value, .null_value, .null_value, .null_value, .null_value, .null_value, .null_value, .null_value, .null_value,
                seconds(control.checkpoint_us),
            });
        }

        /// pg_control_init: the constants of this engine, as its preset
        /// settings report them. A long value is stored whole, not in
        /// TOAST chunks, and there is no data page checksum version.
        fn initial(sink: *const RowSink) Error!void {
            _ = try sink.row(sink.context, &.{
                .{ .integer = 8 }, .{ .integer = 8192 }, .{ .integer = 131072 }, .{ .integer = 8192 }, .{ .integer = 16777216 },
                .{ .integer = 64 }, .{ .integer = 32 }, .null_value, .{ .integer = @import("large_object_pages.sig").page_bytes },
                .{ .boolean = true }, .null_value, .{ .boolean = true },
            });
        }

        /// pg_control_recovery: a running server is not in archive
        /// recovery or restoring a backup (0/0, as PostgreSQL then has).
        fn recovery(sink: *const RowSink) Error!void {
            _ = try sink.row(sink.context, &.{ .{ .pg_lsn = 0 }, .{ .integer = 0 }, .{ .pg_lsn = 0 }, .{ .pg_lsn = 0 }, .{ .boolean = false } });
        }

        /// pg_control_system: there is no pg_control file, so no version
        /// of its format.
        fn system(db: *Db, sink: *const RowSink) Error!void {
            const control = told(db).files.control;
            _ = try sink.row(sink.context, &.{
                .null_value, .null_value,
                if (control.system_identifier) |identifier| .{ .integer = identifier } else .null_value,
                seconds(control.modified_us),
            });
        }

        const zone_depth = 10;
        const zone_bytes = 16384;

        /// pg_timezone_names: the zones of the server's zone directory with
        /// their offset at the transaction's start, and UTC, which needs no
        /// file.
        fn zoneNames(db: *Db, sink: *const RowSink) Error!void {
            const root = told(db).files.zone_directory;
            var zones: Zones = .{ .db = db, .sink = sink, .now = db.session.transaction_us orelse db.session.statement_us orelse 0 };
            if (root.len != 0) {
                zones.more = try access(db);
                if (root.len > zones.path.len - 64) return error.NameCapacity;
                @memcpy(zones.path[0..root.len], root);
                zones.root = root.len;
                zones.length = root.len;
                try zones.walk();
            }
            if (!zones.utc and !zones.ended) try zones.add("UTC", &.{});
        }

        const Zones = struct {
            db: *Db,
            sink: *const RowSink,
            now: i64,
            more: *const files_module.Access.More = undefined,
            path: [4096]u8 = undefined,
            root: usize = 0,
            length: usize = 0,
            depth: usize = 0,
            utc: bool = false,
            ended: bool = false,

            fn walk(self: *Zones) Error!void {
                if (self.depth == zone_depth) return;
                self.depth += 1;
                defer self.depth -= 1;
                try list(self.db, self.path[0..self.length], false, self, &entry);
            }

            fn entry(context: *anyopaque, name: []const u8) Error!bool {
                const self: *Zones = @ptrCast(@alignCast(context));
                // pg_tzenumerate_next: hidden names are skipped.
                if (name.len == 0 or name[0] == '.') return true;
                const parent = self.length;
                defer self.length = parent;
                if (parent + 1 + name.len > self.path.len) return true;
                self.path[parent] = '/';
                @memcpy(self.path[parent + 1 ..][0..name.len], name);
                self.length = parent + 1 + name.len;
                const full = self.path[0..self.length];
                const status = self.more.status.?(full) catch return true;
                if (status.directory) {
                    try self.walk();
                    return !self.ended;
                }
                if (!status.regular or status.size > zone_bytes) return true;
                const files = &self.db.large_object_files.?;
                const handle = files.open(full, false) catch return true;
                var bytes: [zone_bytes]u8 = undefined;
                var used: usize = 0;
                {
                    defer files.close(handle) catch {};
                    while (used < bytes.len) {
                        const count = files.read(handle, bytes[used..]) catch return true;
                        if (count == 0) break;
                        used += count;
                    }
                }
                // Not a zone file (a table or an index of zones).
                tzif.validate(bytes[0..used]) catch return true;
                try self.add(full[self.root + 1 ..], bytes[0..used]);
                return !self.ended;
            }

            fn add(self: *Zones, name: []const u8, bytes: []const u8) Error!void {
                const zone: temporal.Zone = if (bytes.len == 0) .{} else .{ .kind = .tzif, .bytes = bytes };
                var abbrev: tzif.Name = .{};
                temporal.zoneAbbrev(&zone, self.now, &abbrev);
                var info: tzif.Info = .{ .offset = 0, .dst = false };
                if (bytes.len != 0) {
                    const v = tzif.view(bytes) catch return;
                    info = tzif.infoAt(&v, @divFloor(self.now, temporal.usecs_per_second) + 946684800);
                }
                if (std.mem.eql(u8, name, "UTC")) self.utc = true;
                self.ended = !try self.sink.row(self.sink.context, &.{
                    try Db.serverRowText(name), try Db.serverRowText(abbrev.slice()),
                    .{ .interval = .{ .us = @as(i64, info.offset) * temporal.usecs_per_second } },
                    .{ .boolean = info.dst },
                });
            }
        };
    };
}
