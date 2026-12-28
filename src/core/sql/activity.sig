//! Server activity for the monitoring views (B12 wave 7, ddl-compat):
//! pg_stat_activity, pg_locks, pg_stat_database and the backend signal
//! functions (pg_cancel_backend, pg_terminate_backend), and the server's
//! own statistics views ramsql_stat_server and ramsql_stat_memory.
//!
//! The engine knows its own transactions, locks and the running session;
//! the server knows every connection. A server installs a `Registry` on
//! each database (Database.activity_registry): `sessions` reports every
//! client session of the whole server once per call, and `signal`
//! delivers a cancel or terminate request to one backend. Store.Connection
//! fills most of a `Session` from its own state (activitySession); the
//! server adds what only it knows (client address and port, connection
//! start). Without a registry the views show the running session alone.
//!
//! The per-table counters of pg_stat_*_tables live in the Database
//! (`TableStats`, one per table slot, reset when the slot holds another
//! table and carried to the copy an ALTER TABLE makes): statistics, not durable state, as PostgreSQL's cumulative
//! statistics are.
const types = @import("types.sig");

pub const Error = types.Error;

/// pg_stat_activity.state.
pub const State = enum { active, idle, idle_in_transaction, idle_in_transaction_aborted, fastpath_function_call, disabled };

pub fn stateText(state: State) []const u8 {
    return switch (state) {
        .active => "active",
        .idle => "idle",
        .idle_in_transaction => "idle in transaction",
        .idle_in_transaction_aborted => "idle in transaction (aborted)",
        .fastpath_function_call => "fastpath function call",
        .disabled => "disabled",
    };
}

/// An open COPY FROM as pg_stat_progress_copy shows it.
pub const Copy = struct {
    relation: u32 = 0,
    /// FROM 'file' (its size in bytes_total); else the client's stream.
    file: bool = false,
    bytes_processed: u64 = 0,
    bytes_total: u64 = 0,
    tuples_processed: u64 = 0,
    /// Rows its WHERE refused, and rows ON_ERROR IGNORE skipped.
    tuples_excluded: u64 = 0,
    tuples_skipped: u64 = 0,
};

/// One client session as pg_stat_activity shows it. Slices stay valid
/// during the `Visit` call that receives the session.
pub const Session = struct {
    /// Backend process id (the BackendKeyData pid).
    pid: i32 = 0,
    /// The engine session's id (Database session state `id`): owner of its
    /// session-level advisory locks; 0 when unknown.
    engine_session: u64 = 0,
    database_oid: u32 = 0,
    database: []const u8 = "",
    /// Session user OID (usesysid).
    role: u32 = 0,
    application_name: []const u8 = "",
    /// Client address text (inet input syntax); empty for a Unix socket or
    /// unknown (NULL).
    client_addr: []const u8 = "",
    client_hostname: []const u8 = "",
    /// -1 for a Unix socket, as PostgreSQL; null when unknown.
    client_port: ?i32 = null,
    /// PostgreSQL-epoch microseconds.
    backend_start_us: ?i64 = null,
    xact_start_us: ?i64 = null,
    query_start_us: ?i64 = null,
    state_change_us: ?i64 = null,
    state: State = .idle,
    /// The running or last statement (track_activity_query_size bytes).
    query: []const u8 = "",
    /// Whether the session reports its statements' identifiers
    /// (compute_query_id on or regress, with track_activities on): they
    /// are computed from `query` when the view is read.
    query_id: bool = false,
    /// The engine transaction slot of the session's open or parked
    /// transaction in `database_oid`'s engine (pg_locks pid, wait events).
    slot: ?u16 = null,
    /// The session's open COPY FROM.
    copy: ?Copy = null,
    backend_type: []const u8 = "client backend",
};

/// Receives the sessions of one `Registry.sessions` call.
pub const Visit = struct {
    context: *anyopaque,
    each: *const fn (context: *anyopaque, session: *const Session) Error!void,
};

pub const Signal = enum { cancel, terminate };

pub const Registry = struct {
    ptr: *anyopaque,
    /// Every client session of the server, each passed to `visit.each`.
    sessions: *const fn (ptr: *anyopaque, visit: Visit) Error!void,
    /// Delivers the request to backend `pid` (the engine checked the
    /// caller's privileges); false when no such backend exists. Cancel
    /// interrupts the running statement (57014); terminate ends the
    /// connection (FATAL 57P01) after its current statement is aborted.
    signal: *const fn (ptr: *anyopaque, pid: i32, signal: Signal) bool,
    /// ramsql_stat_server: the server's counters (null: the view is empty).
    server_stats: ?*const fn (ptr: *anyopaque, out: *ServerStats) void = null,
    /// ramsql_stat_memory: every memory region of the server, each passed
    /// to `visit.each` (null: the view is empty).
    memory: ?*const fn (ptr: *anyopaque, visit: MemoryVisit) Error!void = null,
};

/// Server-wide counters (ramsql_stat_server, operations lane 0.5.0): what
/// only the server knows. Cumulative counters start at zero when the
/// server starts; they are statistics, not durable state.
pub const ServerStats = struct {
    /// PostgreSQL-epoch microseconds of the server start (null: unknown).
    start_us: ?i64 = null,
    uptime_us: i64 = 0,
    connections: i64 = 0,
    max_connections: i64 = 0,
    connections_total: i64 = 0,
    admission_rejections: i64 = 0,
    auth_failures: i64 = 0,
    statements: i64 = 0,
    xact_commit: i64 = 0,
    xact_rollback: i64 = 0,
    wal_bytes: i64 = 0,
    wal_fsyncs: i64 = 0,
    wal_fsync_avg_us: i64 = 0,
    wal_fsync_max_us: i64 = 0,
    checkpoints: i64 = 0,
    checkpoints_abandoned: i64 = 0,
    checkpoint_last_duration_us: ?i64 = null,
    checkpoint_last_stall_us: ?i64 = null,
    memory_refusals: i64 = 0,
    /// What pg_ls_waldir, pg_timezone_names, pg_control_* and
    /// pg_log_backend_memory_contexts read (server_sets.sig).
    files: ServerFiles = .{},
};

/// The server's own files and state; empty or null: not told. Paths are
/// as the server's file streams open them, and stay valid while the
/// statement runs.
pub const ServerFiles = struct {
    /// The write-ahead log written now ("": none).
    wal_path: []const u8 = "",
    /// The zoneinfo directory of named time zones ("": none).
    zone_directory: []const u8 = "",
    /// Appends one line to the server's log.
    log: ?*const fn (line: []const u8) void = null,
    control: Control = .{},

    pub const Control = struct {
        system_identifier: ?i64 = null,
        /// PostgreSQL-epoch microseconds.
        modified_us: ?i64 = null,
        checkpoint_lsn: ?u64 = null,
        checkpoint_us: ?i64 = null,
    };
};

/// One memory region (ramsql_stat_memory). Slices stay valid during the
/// `MemoryVisit` call that receives the region.
pub const MemoryRegion = struct {
    /// The database the region belongs to; 0 for a server-wide region.
    database_oid: u32 = 0,
    database: []const u8 = "",
    region: []const u8,
    /// Bytes in use; null when the region does not track its use.
    used_bytes: ?i64 = null,
    capacity_bytes: i64 = 0,
};

/// Receives the regions of one `Registry.memory` call.
pub const MemoryVisit = struct {
    context: *anyopaque,
    each: *const fn (context: *anyopaque, region: *const MemoryRegion) Error!void,
};

/// track_activity_query_size: bytes of statement text kept per session.
pub const query_bytes = 1024;

/// The longest prefix of `text` below track_activity_query_size that ends
/// on a UTF-8 character boundary (PostgreSQL pg_mbcliplen).
pub fn clipQuery(text: []const u8) []const u8 {
    if (text.len < query_bytes) return text;
    var end: usize = query_bytes - 1;
    while (end > 0 and text[end] & 0xc0 == 0x80) end -= 1;
    return text[0..end];
}

/// Cumulative counters of one table (pg_stat_all_tables).
pub const TableStats = struct {
    /// The table these counters belong to (0: none yet).
    oid: u32 = 0,
    seq_scan: i64 = 0,
    /// `never` until the first scan.
    last_seq_scan_us: i64 = never,
    seq_tup_read: i64 = 0,
    idx_scan: i64 = 0,
    last_idx_scan_us: i64 = never,
    n_tup_ins: i64 = 0,
    n_tup_upd: i64 = 0,
    n_tup_del: i64 = 0,
    mod_since_analyze: i64 = 0,
    ins_since_vacuum: i64 = 0,
    /// `never` until the first VACUUM / ANALYZE.
    last_vacuum_us: i64 = never,
    last_analyze_us: i64 = never,
    vacuum_count: u32 = 0,
    analyze_count: u32 = 0,
    /// What the last ANALYZE saw: the relation OIDs below this one and the
    /// columns numbered up to `analyzed_columns`. An index or a column made
    /// since has no statistics.
    analyzed_oids: u32 = 0,
    analyzed_columns: u16 = 0,
    /// Columns whose type changed since (RemoveStatistics): bit
    /// (number - 1) % 64, so past 64 columns another may share it and be
    /// without statistics too until the next ANALYZE.
    retyped: u64 = 0,
    /// pg_class.reltuples and relpages as a superuser's UPDATE of pg_class
    /// left them; VACUUM and ANALYZE go back to the defaults.
    size: RelationSize = .{},
    /// The sizes an open transaction wrote: its slot + 1 (0: none) and the
    /// savepoints it had then.
    pending: RelationSize = .{},
    pending_slot: u16 = 0,
    pending_depth: u8 = 0,

    pub const never: i64 = -0x8000000000000000;

    /// ANALYZE at `now_us` of a table with `columns` column numbers, when
    /// `next_oid` is the OID the next relation takes.
    pub fn analyzed(self: *TableStats, next_oid: u32, columns: usize, now_us: ?i64) void {
        self.analyze_count +%= 1;
        self.last_analyze_us = now_us orelse never;
        self.analyzed_oids = next_oid;
        self.analyzed_columns = @intCast(columns);
        self.retyped = 0;
    }

    fn columnBit(number: usize) u64 {
        return @as(u64, 1) << @intCast((number - 1) % 64);
    }

    /// The statistics of column `number` go with its old type.
    pub fn forgetColumn(self: *TableStats, number: usize) void {
        self.retyped |= columnBit(number);
    }

    /// Whether the last ANALYZE's statistics of column `number` stand.
    pub fn hasColumn(self: *const TableStats, number: usize) bool {
        return number <= self.analyzed_columns and self.retyped & columnBit(number) == 0;
    }

    /// The sizes the transaction in `slot` sees.
    pub fn sizeFor(self: *const TableStats, slot: u16) RelationSize {
        return if (self.pending_slot == @as(u32, slot) + 1) self.pending else self.size;
    }
};

pub const RelationSize = struct {
    tuples: f32 = -1,
    pages: i32 = 0,
};

/// Cumulative counters of the database (pg_stat_database).
pub const DatabaseStats = struct {
    /// Top-level statements this engine started (ramsql_stat_server).
    statements: i64 = 0,
    xact_commit: i64 = 0,
    xact_rollback: i64 = 0,
    deadlocks: i64 = 0,
};

/// PostgreSQL's lock mode name of one locks.TableMode bit.
pub fn tableModeName(bit: u8) []const u8 {
    return switch (bit) {
        1 => "AccessShareLock",
        2 => "RowExclusiveLock",
        4 => "AccessExclusiveLock",
        8 => "RowShareLock",
        16 => "ShareUpdateExclusiveLock",
        32 => "ShareLock",
        64 => "ShareRowExclusiveLock",
        else => "ExclusiveLock",
    };
}
