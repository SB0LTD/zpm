//! PostgreSQL 18.7's configuration parameters that this engine accepts
//! without behaviour of its own (U-16, B12 wave 7 wire lane): SET and
//! SHOW keep and report their values as PostgreSQL does, with its
//! validation, units and contexts. Generated from the native server's
//! pg_settings (boot values); settings the store or engine implement are
//! not listed here.

pub const Context = enum(u8) { internal, postmaster, sighup, superuser_backend, backend, superuser, user };
pub const Kind = enum(u8) { bool, integer, real, string, @"enum" };
pub const Unit = enum(u8) { none, bytes, kilobytes, blocks, megabytes, milliseconds, seconds, minutes };

pub const Guc = struct {
    name: []const u8,
    context: Context,
    kind: Kind,
    unit: Unit = .none,
    /// SHOW's text of the default.
    default: []const u8,
    /// Comma-separated values of an enum.
    values: []const u8 = "",
    min: f64 = 0,
    max: f64 = 0,
};

pub const gucs = [_]Guc{
    .{ .name = "allow_alter_system", .context = .sighup, .kind = .bool, .default = "on" },
    .{ .name = "allow_in_place_tablespaces", .context = .superuser, .kind = .bool, .default = "off" },
    .{ .name = "allow_system_table_mods", .context = .superuser, .kind = .bool, .default = "off" },
    .{ .name = "archive_cleanup_command", .context = .sighup, .kind = .string, .default = "" },
    .{ .name = "archive_command", .context = .sighup, .kind = .string, .default = "" },
    .{ .name = "archive_library", .context = .sighup, .kind = .string, .default = "" },
    .{ .name = "archive_mode", .context = .postmaster, .kind = .@"enum", .default = "off", .values = "always,on,off" },
    .{ .name = "archive_timeout", .context = .sighup, .kind = .integer, .unit = .seconds, .default = "0", .min = 0, .max = 1073741823 },
    .{ .name = "array_nulls", .context = .user, .kind = .bool, .default = "on" },
    .{ .name = "authentication_timeout", .context = .sighup, .kind = .integer, .unit = .seconds, .default = "1min", .min = 1, .max = 600 },
    .{ .name = "autovacuum", .context = .sighup, .kind = .bool, .default = "on" },
    .{ .name = "autovacuum_analyze_scale_factor", .context = .sighup, .kind = .real, .default = "0.1", .min = 0, .max = 100 },
    .{ .name = "autovacuum_analyze_threshold", .context = .sighup, .kind = .integer, .default = "50", .min = 0, .max = 2147483647 },
    .{ .name = "autovacuum_freeze_max_age", .context = .postmaster, .kind = .integer, .default = "200000000", .min = 100000, .max = 2000000000 },
    .{ .name = "autovacuum_max_workers", .context = .sighup, .kind = .integer, .default = "3", .min = 1, .max = 262143 },
    .{ .name = "autovacuum_multixact_freeze_max_age", .context = .postmaster, .kind = .integer, .default = "400000000", .min = 10000, .max = 2000000000 },
    .{ .name = "autovacuum_naptime", .context = .sighup, .kind = .integer, .unit = .seconds, .default = "1min", .min = 1, .max = 2147483 },
    .{ .name = "autovacuum_vacuum_cost_delay", .context = .sighup, .kind = .real, .unit = .milliseconds, .default = "2ms", .min = -1, .max = 100 },
    .{ .name = "autovacuum_vacuum_cost_limit", .context = .sighup, .kind = .integer, .default = "-1", .min = -1, .max = 10000 },
    .{ .name = "autovacuum_vacuum_insert_scale_factor", .context = .sighup, .kind = .real, .default = "0.2", .min = 0, .max = 100 },
    .{ .name = "autovacuum_vacuum_insert_threshold", .context = .sighup, .kind = .integer, .default = "1000", .min = -1, .max = 2147483647 },
    .{ .name = "autovacuum_vacuum_max_threshold", .context = .sighup, .kind = .integer, .default = "100000000", .min = -1, .max = 2147483647 },
    .{ .name = "autovacuum_vacuum_scale_factor", .context = .sighup, .kind = .real, .default = "0.2", .min = 0, .max = 100 },
    .{ .name = "autovacuum_vacuum_threshold", .context = .sighup, .kind = .integer, .default = "50", .min = 0, .max = 2147483647 },
    .{ .name = "autovacuum_work_mem", .context = .sighup, .kind = .integer, .unit = .kilobytes, .default = "-1", .min = -1, .max = 2147483647 },
    .{ .name = "autovacuum_worker_slots", .context = .postmaster, .kind = .integer, .default = "16", .min = 1, .max = 262143 },
    .{ .name = "backend_flush_after", .context = .user, .kind = .integer, .unit = .blocks, .default = "0", .min = 0, .max = 256 },
    .{ .name = "backslash_quote", .context = .user, .kind = .@"enum", .default = "safe_encoding", .values = "safe_encoding,on,off" },
    .{ .name = "backtrace_functions", .context = .superuser, .kind = .string, .default = "" },
    .{ .name = "bgwriter_delay", .context = .sighup, .kind = .integer, .unit = .milliseconds, .default = "200ms", .min = 10, .max = 10000 },
    .{ .name = "bgwriter_flush_after", .context = .sighup, .kind = .integer, .unit = .blocks, .default = "512kB", .min = 0, .max = 256 },
    .{ .name = "bgwriter_lru_maxpages", .context = .sighup, .kind = .integer, .default = "100", .min = 0, .max = 1073741823 },
    .{ .name = "bgwriter_lru_multiplier", .context = .sighup, .kind = .real, .default = "2", .min = 0, .max = 10 },
    .{ .name = "block_size", .context = .internal, .kind = .integer, .default = "8192", .min = 8192, .max = 8192 },
    .{ .name = "bonjour", .context = .postmaster, .kind = .bool, .default = "off" },
    .{ .name = "bonjour_name", .context = .postmaster, .kind = .string, .default = "" },
    .{ .name = "bytea_output", .context = .user, .kind = .@"enum", .default = "hex", .values = "escape,hex" },
    .{ .name = "checkpoint_completion_target", .context = .sighup, .kind = .real, .default = "0.9", .min = 0, .max = 1 },
    .{ .name = "checkpoint_flush_after", .context = .sighup, .kind = .integer, .unit = .blocks, .default = "256kB", .min = 0, .max = 256 },
    .{ .name = "checkpoint_timeout", .context = .sighup, .kind = .integer, .unit = .seconds, .default = "5min", .min = 30, .max = 86400 },
    .{ .name = "checkpoint_warning", .context = .sighup, .kind = .integer, .unit = .seconds, .default = "30s", .min = 0, .max = 2147483647 },
    .{ .name = "client_connection_check_interval", .context = .user, .kind = .integer, .unit = .milliseconds, .default = "0", .min = 0, .max = 2147483647 },
    .{ .name = "cluster_name", .context = .postmaster, .kind = .string, .default = "" },
    .{ .name = "commit_delay", .context = .superuser, .kind = .integer, .default = "0", .min = 0, .max = 100000 },
    .{ .name = "commit_siblings", .context = .user, .kind = .integer, .default = "5", .min = 0, .max = 1000 },
    .{ .name = "commit_timestamp_buffers", .context = .postmaster, .kind = .integer, .unit = .blocks, .default = "0", .min = 0, .max = 131072 },
    .{ .name = "composite_type_mismatch", .context = .superuser, .kind = .@"enum", .default = "error", .values = "error,warn,disabled" },
    .{ .name = "compute_query_id", .context = .superuser, .kind = .@"enum", .default = "auto", .values = "auto,regress,on,off" },
    .{ .name = "config_file", .context = .postmaster, .kind = .string, .default = "" },
    .{ .name = "constraint_exclusion", .context = .user, .kind = .@"enum", .default = "partition", .values = "partition,on,off" },
    .{ .name = "cpu_index_tuple_cost", .context = .user, .kind = .real, .default = "0.005", .min = 0, .max = 1.79769e+308 },
    .{ .name = "cpu_operator_cost", .context = .user, .kind = .real, .default = "0.0025", .min = 0, .max = 1.79769e+308 },
    .{ .name = "cpu_tuple_cost", .context = .user, .kind = .real, .default = "0.01", .min = 0, .max = 1.79769e+308 },
    .{ .name = "cursor_tuple_fraction", .context = .user, .kind = .real, .default = "0.1", .min = 0, .max = 1 },
    .{ .name = "data_checksums", .context = .internal, .kind = .bool, .default = "off" },
    .{ .name = "data_directory", .context = .postmaster, .kind = .string, .default = "" },
    .{ .name = "data_directory_mode", .context = .internal, .kind = .integer, .default = "448", .min = 0, .max = 511 },
    .{ .name = "data_sync_retry", .context = .postmaster, .kind = .bool, .default = "off" },
    .{ .name = "debug_assertions", .context = .internal, .kind = .bool, .default = "off" },
    .{ .name = "debug_discard_caches", .context = .superuser, .kind = .integer, .default = "0", .min = 0, .max = 0 },
    .{ .name = "debug_io_direct", .context = .postmaster, .kind = .string, .default = "" },
    .{ .name = "debug_logical_replication_streaming", .context = .user, .kind = .@"enum", .default = "buffered", .values = "buffered,immediate" },
    .{ .name = "debug_parallel_query", .context = .user, .kind = .@"enum", .default = "off", .values = "off,on,regress" },
    .{ .name = "debug_pretty_print", .context = .user, .kind = .bool, .default = "on" },
    .{ .name = "debug_print_parse", .context = .user, .kind = .bool, .default = "off" },
    .{ .name = "debug_print_plan", .context = .user, .kind = .bool, .default = "off" },
    .{ .name = "debug_print_rewritten", .context = .user, .kind = .bool, .default = "off" },
    .{ .name = "default_statistics_target", .context = .user, .kind = .integer, .default = "100", .min = 1, .max = 10000 },
    .{ .name = "default_toast_compression", .context = .user, .kind = .@"enum", .default = "pglz", .values = "pglz,lz4" },
    .{ .name = "dynamic_library_path", .context = .superuser, .kind = .string, .default = "$libdir" },
    .{ .name = "dynamic_shared_memory_type", .context = .postmaster, .kind = .@"enum", .default = "posix", .values = "posix,sysv,mmap" },
    .{ .name = "effective_cache_size", .context = .user, .kind = .integer, .unit = .blocks, .default = "4GB", .min = 1, .max = 2147483647 },
    .{ .name = "effective_io_concurrency", .context = .user, .kind = .integer, .default = "16", .min = 0, .max = 1000 },
    .{ .name = "enable_async_append", .context = .user, .kind = .bool, .default = "on" },
    .{ .name = "enable_bitmapscan", .context = .user, .kind = .bool, .default = "on" },
    .{ .name = "enable_distinct_reordering", .context = .user, .kind = .bool, .default = "on" },
    .{ .name = "enable_gathermerge", .context = .user, .kind = .bool, .default = "on" },
    .{ .name = "enable_group_by_reordering", .context = .user, .kind = .bool, .default = "on" },
    .{ .name = "enable_hashagg", .context = .user, .kind = .bool, .default = "on" },
    .{ .name = "enable_hashjoin", .context = .user, .kind = .bool, .default = "on" },
    .{ .name = "enable_incremental_sort", .context = .user, .kind = .bool, .default = "on" },
    .{ .name = "enable_indexonlyscan", .context = .user, .kind = .bool, .default = "on" },
    .{ .name = "enable_indexscan", .context = .user, .kind = .bool, .default = "on" },
    .{ .name = "enable_material", .context = .user, .kind = .bool, .default = "on" },
    .{ .name = "enable_memoize", .context = .user, .kind = .bool, .default = "on" },
    .{ .name = "enable_mergejoin", .context = .user, .kind = .bool, .default = "on" },
    .{ .name = "enable_nestloop", .context = .user, .kind = .bool, .default = "on" },
    .{ .name = "enable_parallel_append", .context = .user, .kind = .bool, .default = "on" },
    .{ .name = "enable_parallel_hash", .context = .user, .kind = .bool, .default = "on" },
    .{ .name = "enable_partition_pruning", .context = .user, .kind = .bool, .default = "on" },
    .{ .name = "enable_partitionwise_aggregate", .context = .user, .kind = .bool, .default = "off" },
    .{ .name = "enable_partitionwise_join", .context = .user, .kind = .bool, .default = "off" },
    .{ .name = "enable_presorted_aggregate", .context = .user, .kind = .bool, .default = "on" },
    .{ .name = "enable_self_join_elimination", .context = .user, .kind = .bool, .default = "on" },
    .{ .name = "enable_seqscan", .context = .user, .kind = .bool, .default = "on" },
    .{ .name = "enable_sort", .context = .user, .kind = .bool, .default = "on" },
    .{ .name = "enable_tidscan", .context = .user, .kind = .bool, .default = "on" },
    .{ .name = "escape_string_warning", .context = .user, .kind = .bool, .default = "on" },
    .{ .name = "event_source", .context = .postmaster, .kind = .string, .default = "PostgreSQL" },
    .{ .name = "event_triggers", .context = .superuser, .kind = .bool, .default = "on" },
    .{ .name = "exit_on_error", .context = .user, .kind = .bool, .default = "off" },
    .{ .name = "extension_control_path", .context = .superuser, .kind = .string, .default = "$system" },
    .{ .name = "external_pid_file", .context = .postmaster, .kind = .string, .default = "" },
    .{ .name = "file_copy_method", .context = .user, .kind = .@"enum", .default = "copy", .values = "copy,clone" },
    .{ .name = "file_extend_method", .context = .sighup, .kind = .@"enum", .default = "posix_fallocate", .values = "posix_fallocate,write_zeros" },
    .{ .name = "from_collapse_limit", .context = .user, .kind = .integer, .default = "8", .min = 1, .max = 2147483647 },
    .{ .name = "fsync", .context = .sighup, .kind = .bool, .default = "on" },
    .{ .name = "full_page_writes", .context = .sighup, .kind = .bool, .default = "on" },
    .{ .name = "geqo", .context = .user, .kind = .bool, .default = "on" },
    .{ .name = "geqo_effort", .context = .user, .kind = .integer, .default = "5", .min = 1, .max = 10 },
    .{ .name = "geqo_generations", .context = .user, .kind = .integer, .default = "0", .min = 0, .max = 2147483647 },
    .{ .name = "geqo_pool_size", .context = .user, .kind = .integer, .default = "0", .min = 0, .max = 2147483647 },
    .{ .name = "geqo_seed", .context = .user, .kind = .real, .default = "0", .min = 0, .max = 1 },
    .{ .name = "geqo_selection_bias", .context = .user, .kind = .real, .default = "2", .min = 1.5, .max = 2 },
    .{ .name = "geqo_threshold", .context = .user, .kind = .integer, .default = "12", .min = 2, .max = 2147483647 },
    .{ .name = "gin_fuzzy_search_limit", .context = .user, .kind = .integer, .default = "0", .min = 0, .max = 2147483647 },
    .{ .name = "gin_pending_list_limit", .context = .user, .kind = .integer, .unit = .kilobytes, .default = "4MB", .min = 64, .max = 2147483647 },
    .{ .name = "gss_accept_delegation", .context = .sighup, .kind = .bool, .default = "off" },
    .{ .name = "hash_mem_multiplier", .context = .user, .kind = .real, .default = "2", .min = 1, .max = 1000 },
    .{ .name = "hba_file", .context = .postmaster, .kind = .string, .default = "" },
    .{ .name = "hot_standby", .context = .postmaster, .kind = .bool, .default = "on" },
    .{ .name = "hot_standby_feedback", .context = .sighup, .kind = .bool, .default = "off" },
    .{ .name = "huge_page_size", .context = .postmaster, .kind = .integer, .unit = .kilobytes, .default = "0", .min = 0, .max = 2147483647 },
    .{ .name = "huge_pages", .context = .postmaster, .kind = .@"enum", .default = "try", .values = "off,on,try" },
    .{ .name = "huge_pages_status", .context = .internal, .kind = .@"enum", .default = "unknown", .values = "off,on,unknown" },
    .{ .name = "icu_validation_level", .context = .user, .kind = .@"enum", .default = "warning", .values = "disabled,debug5,debug4,debug3,debug2,debug1,log,notice,warning,error" },
    .{ .name = "ident_file", .context = .postmaster, .kind = .string, .default = "" },
    .{ .name = "idle_replication_slot_timeout", .context = .sighup, .kind = .integer, .unit = .seconds, .default = "0", .min = 0, .max = 2147483647 },
    .{ .name = "idle_session_timeout", .context = .user, .kind = .integer, .unit = .milliseconds, .default = "0", .min = 0, .max = 2147483647 },
    .{ .name = "ignore_checksum_failure", .context = .superuser, .kind = .bool, .default = "off" },
    .{ .name = "ignore_invalid_pages", .context = .postmaster, .kind = .bool, .default = "off" },
    .{ .name = "ignore_system_indexes", .context = .backend, .kind = .bool, .default = "off" },
    .{ .name = "in_hot_standby", .context = .internal, .kind = .bool, .default = "off" },
    .{ .name = "io_combine_limit", .context = .user, .kind = .integer, .unit = .blocks, .default = "128kB", .min = 1, .max = 128 },
    .{ .name = "io_max_combine_limit", .context = .postmaster, .kind = .integer, .unit = .blocks, .default = "128kB", .min = 1, .max = 128 },
    .{ .name = "io_max_concurrency", .context = .postmaster, .kind = .integer, .default = "-1", .min = -1, .max = 1024 },
    .{ .name = "io_method", .context = .postmaster, .kind = .@"enum", .default = "worker", .values = "sync,worker,io_uring" },
    .{ .name = "io_workers", .context = .sighup, .kind = .integer, .default = "3", .min = 1, .max = 32 },
    .{ .name = "jit", .context = .user, .kind = .bool, .default = "on" },
    .{ .name = "jit_above_cost", .context = .user, .kind = .real, .default = "100000", .min = -1, .max = 1.79769e+308 },
    .{ .name = "jit_debugging_support", .context = .superuser_backend, .kind = .bool, .default = "off" },
    .{ .name = "jit_dump_bitcode", .context = .superuser, .kind = .bool, .default = "off" },
    .{ .name = "jit_expressions", .context = .user, .kind = .bool, .default = "on" },
    .{ .name = "jit_inline_above_cost", .context = .user, .kind = .real, .default = "500000", .min = -1, .max = 1.79769e+308 },
    .{ .name = "jit_optimize_above_cost", .context = .user, .kind = .real, .default = "500000", .min = -1, .max = 1.79769e+308 },
    .{ .name = "jit_profiling_support", .context = .superuser_backend, .kind = .bool, .default = "off" },
    .{ .name = "jit_provider", .context = .postmaster, .kind = .string, .default = "llvmjit" },
    .{ .name = "jit_tuple_deforming", .context = .user, .kind = .bool, .default = "on" },
    .{ .name = "join_collapse_limit", .context = .user, .kind = .integer, .default = "8", .min = 1, .max = 2147483647 },
    .{ .name = "krb_caseins_users", .context = .sighup, .kind = .bool, .default = "off" },
    .{ .name = "krb_server_keyfile", .context = .sighup, .kind = .string, .default = "FILE:/etc/postgresql-common/krb5.keytab" },
    .{ .name = "lc_messages", .context = .superuser, .kind = .string, .default = "C.UTF-8" },
    .{ .name = "lc_monetary", .context = .user, .kind = .string, .default = "C.UTF-8" },
    .{ .name = "lc_numeric", .context = .user, .kind = .string, .default = "C.UTF-8" },
    .{ .name = "lc_time", .context = .user, .kind = .string, .default = "C.UTF-8" },
    .{ .name = "listen_addresses", .context = .postmaster, .kind = .string, .default = "localhost" },
    .{ .name = "lo_compat_privileges", .context = .superuser, .kind = .bool, .default = "off" },
    .{ .name = "local_preload_libraries", .context = .user, .kind = .string, .default = "" },
    .{ .name = "log_autovacuum_min_duration", .context = .sighup, .kind = .integer, .unit = .milliseconds, .default = "10min", .min = -1, .max = 2147483647 },
    .{ .name = "log_checkpoints", .context = .sighup, .kind = .bool, .default = "on" },
    .{ .name = "log_connections", .context = .superuser_backend, .kind = .string, .default = "" },
    .{ .name = "log_destination", .context = .sighup, .kind = .string, .default = "stderr" },
    .{ .name = "log_directory", .context = .sighup, .kind = .string, .default = "log" },
    .{ .name = "log_disconnections", .context = .superuser_backend, .kind = .bool, .default = "off" },
    .{ .name = "log_duration", .context = .superuser, .kind = .bool, .default = "off" },
    .{ .name = "log_error_verbosity", .context = .superuser, .kind = .@"enum", .default = "default", .values = "terse,default,verbose" },
    .{ .name = "log_executor_stats", .context = .superuser, .kind = .bool, .default = "off" },
    .{ .name = "log_file_mode", .context = .sighup, .kind = .integer, .default = "384", .min = 0, .max = 511 },
    .{ .name = "log_filename", .context = .sighup, .kind = .string, .default = "postgresql-%Y-%m-%d_%H%M%S.log" },
    .{ .name = "log_hostname", .context = .sighup, .kind = .bool, .default = "off" },
    .{ .name = "log_line_prefix", .context = .sighup, .kind = .string, .default = "%m [%p] " },
    .{ .name = "log_lock_failures", .context = .superuser, .kind = .bool, .default = "off" },
    .{ .name = "log_lock_waits", .context = .superuser, .kind = .bool, .default = "off" },
    .{ .name = "log_min_duration_sample", .context = .superuser, .kind = .integer, .unit = .milliseconds, .default = "-1", .min = -1, .max = 2147483647 },
    .{ .name = "log_min_duration_statement", .context = .superuser, .kind = .integer, .unit = .milliseconds, .default = "-1", .min = -1, .max = 2147483647 },
    .{ .name = "log_min_error_statement", .context = .superuser, .kind = .@"enum", .default = "error", .values = "debug5,debug4,debug3,debug2,debug1,info,notice,warning,error,log,fatal,panic" },
    .{ .name = "log_min_messages", .context = .superuser, .kind = .@"enum", .default = "warning", .values = "debug5,debug4,debug3,debug2,debug1,info,notice,warning,error,log,fatal,panic" },
    .{ .name = "log_parameter_max_length", .context = .superuser, .kind = .integer, .unit = .bytes, .default = "-1", .min = -1, .max = 1073741823 },
    .{ .name = "log_parameter_max_length_on_error", .context = .user, .kind = .integer, .unit = .bytes, .default = "0", .min = -1, .max = 1073741823 },
    .{ .name = "log_parser_stats", .context = .superuser, .kind = .bool, .default = "off" },
    .{ .name = "log_planner_stats", .context = .superuser, .kind = .bool, .default = "off" },
    .{ .name = "log_recovery_conflict_waits", .context = .sighup, .kind = .bool, .default = "off" },
    .{ .name = "log_replication_commands", .context = .superuser, .kind = .bool, .default = "off" },
    .{ .name = "log_rotation_age", .context = .sighup, .kind = .integer, .unit = .minutes, .default = "1d", .min = 0, .max = 35791394 },
    .{ .name = "log_rotation_size", .context = .sighup, .kind = .integer, .unit = .kilobytes, .default = "10MB", .min = 0, .max = 2147483647 },
    .{ .name = "log_startup_progress_interval", .context = .sighup, .kind = .integer, .unit = .milliseconds, .default = "10s", .min = 0, .max = 2147483647 },
    .{ .name = "log_statement", .context = .superuser, .kind = .@"enum", .default = "none", .values = "none,ddl,mod,all" },
    .{ .name = "log_statement_sample_rate", .context = .superuser, .kind = .real, .default = "1", .min = 0, .max = 1 },
    .{ .name = "log_statement_stats", .context = .superuser, .kind = .bool, .default = "off" },
    .{ .name = "log_temp_files", .context = .superuser, .kind = .integer, .unit = .kilobytes, .default = "-1", .min = -1, .max = 2147483647 },
    .{ .name = "log_timezone", .context = .sighup, .kind = .string, .default = "UTC" },
    .{ .name = "log_transaction_sample_rate", .context = .superuser, .kind = .real, .default = "0", .min = 0, .max = 1 },
    .{ .name = "log_truncate_on_rotation", .context = .sighup, .kind = .bool, .default = "off" },
    .{ .name = "logging_collector", .context = .postmaster, .kind = .bool, .default = "off" },
    .{ .name = "logical_decoding_work_mem", .context = .user, .kind = .integer, .unit = .kilobytes, .default = "64MB", .min = 64, .max = 2147483647 },
    .{ .name = "maintenance_io_concurrency", .context = .user, .kind = .integer, .default = "16", .min = 0, .max = 1000 },
    .{ .name = "maintenance_work_mem", .context = .user, .kind = .integer, .unit = .kilobytes, .default = "64MB", .min = 64, .max = 2147483647 },
    .{ .name = "max_active_replication_origins", .context = .postmaster, .kind = .integer, .default = "10", .min = 0, .max = 262143 },
    .{ .name = "max_connections", .context = .postmaster, .kind = .integer, .default = "100", .min = 1, .max = 262143 },
    .{ .name = "max_files_per_process", .context = .postmaster, .kind = .integer, .default = "1000", .min = 64, .max = 2147483647 },
    .{ .name = "max_function_args", .context = .internal, .kind = .integer, .default = "100", .min = 100, .max = 100 },
    .{ .name = "max_identifier_length", .context = .internal, .kind = .integer, .default = "63", .min = 63, .max = 63 },
    .{ .name = "max_index_keys", .context = .internal, .kind = .integer, .default = "32", .min = 32, .max = 32 },
    .{ .name = "max_locks_per_transaction", .context = .postmaster, .kind = .integer, .default = "64", .min = 10, .max = 2147483647 },
    .{ .name = "max_logical_replication_workers", .context = .postmaster, .kind = .integer, .default = "4", .min = 0, .max = 262143 },
    .{ .name = "max_notify_queue_pages", .context = .postmaster, .kind = .integer, .default = "1048576", .min = 64, .max = 2147483647 },
    .{ .name = "max_parallel_apply_workers_per_subscription", .context = .sighup, .kind = .integer, .default = "2", .min = 0, .max = 1024 },
    .{ .name = "max_parallel_maintenance_workers", .context = .user, .kind = .integer, .default = "2", .min = 0, .max = 1024 },
    .{ .name = "max_parallel_workers", .context = .user, .kind = .integer, .default = "8", .min = 0, .max = 1024 },
    .{ .name = "max_parallel_workers_per_gather", .context = .user, .kind = .integer, .default = "2", .min = 0, .max = 1024 },
    .{ .name = "max_pred_locks_per_page", .context = .sighup, .kind = .integer, .default = "2", .min = 0, .max = 2147483647 },
    .{ .name = "max_pred_locks_per_relation", .context = .sighup, .kind = .integer, .default = "-2", .min = -2147483648, .max = 2147483647 },
    .{ .name = "max_pred_locks_per_transaction", .context = .postmaster, .kind = .integer, .default = "64", .min = 10, .max = 2147483647 },
    .{ .name = "max_prepared_transactions", .context = .postmaster, .kind = .integer, .default = "0", .min = 0, .max = 262143 },
    .{ .name = "max_replication_slots", .context = .postmaster, .kind = .integer, .default = "10", .min = 0, .max = 262143 },
    .{ .name = "max_slot_wal_keep_size", .context = .sighup, .kind = .integer, .unit = .megabytes, .default = "-1", .min = -1, .max = 2147483647 },
    .{ .name = "max_stack_depth", .context = .superuser, .kind = .integer, .unit = .kilobytes, .default = "100kB", .min = 100, .max = 2147483647 },
    .{ .name = "max_standby_archive_delay", .context = .sighup, .kind = .integer, .unit = .milliseconds, .default = "30s", .min = -1, .max = 2147483647 },
    .{ .name = "max_standby_streaming_delay", .context = .sighup, .kind = .integer, .unit = .milliseconds, .default = "30s", .min = -1, .max = 2147483647 },
    .{ .name = "max_sync_workers_per_subscription", .context = .sighup, .kind = .integer, .default = "2", .min = 0, .max = 262143 },
    .{ .name = "max_wal_senders", .context = .postmaster, .kind = .integer, .default = "10", .min = 0, .max = 262143 },
    .{ .name = "max_wal_size", .context = .sighup, .kind = .integer, .unit = .megabytes, .default = "1GB", .min = 2, .max = 2147483647 },
    .{ .name = "max_worker_processes", .context = .postmaster, .kind = .integer, .default = "8", .min = 0, .max = 262143 },
    .{ .name = "md5_password_warnings", .context = .user, .kind = .bool, .default = "on" },
    .{ .name = "min_dynamic_shared_memory", .context = .postmaster, .kind = .integer, .unit = .megabytes, .default = "0", .min = 0, .max = 2147483647 },
    .{ .name = "min_parallel_index_scan_size", .context = .user, .kind = .integer, .unit = .blocks, .default = "512kB", .min = 0, .max = 715827882 },
    .{ .name = "min_parallel_table_scan_size", .context = .user, .kind = .integer, .unit = .blocks, .default = "8MB", .min = 0, .max = 715827882 },
    .{ .name = "min_wal_size", .context = .sighup, .kind = .integer, .unit = .megabytes, .default = "80MB", .min = 2, .max = 2147483647 },
    .{ .name = "multixact_member_buffers", .context = .postmaster, .kind = .integer, .unit = .blocks, .default = "256kB", .min = 16, .max = 131072 },
    .{ .name = "multixact_offset_buffers", .context = .postmaster, .kind = .integer, .unit = .blocks, .default = "128kB", .min = 16, .max = 131072 },
    .{ .name = "notify_buffers", .context = .postmaster, .kind = .integer, .unit = .blocks, .default = "128kB", .min = 16, .max = 131072 },
    .{ .name = "num_os_semaphores", .context = .internal, .kind = .integer, .default = "0", .min = 0, .max = 2147483647 },
    .{ .name = "oauth_validator_libraries", .context = .sighup, .kind = .string, .default = "" },
    .{ .name = "output_plugin_libraries", .context = .superuser, .kind = .string, .default = "pgoutput, test_decoding" },
    .{ .name = "parallel_leader_participation", .context = .user, .kind = .bool, .default = "on" },
    .{ .name = "parallel_setup_cost", .context = .user, .kind = .real, .default = "1000", .min = 0, .max = 1.79769e+308 },
    .{ .name = "parallel_tuple_cost", .context = .user, .kind = .real, .default = "0.1", .min = 0, .max = 1.79769e+308 },
    .{ .name = "password_encryption", .context = .user, .kind = .@"enum", .default = "scram-sha-256", .values = "md5,scram-sha-256" },
    .{ .name = "plan_cache_mode", .context = .user, .kind = .@"enum", .default = "auto", .values = "auto,force_generic_plan,force_custom_plan" },
    .{ .name = "port", .context = .postmaster, .kind = .integer, .default = "5432", .min = 1, .max = 65535 },
    .{ .name = "post_auth_delay", .context = .backend, .kind = .integer, .unit = .seconds, .default = "0", .min = 0, .max = 2147 },
    .{ .name = "pre_auth_delay", .context = .sighup, .kind = .integer, .unit = .seconds, .default = "0", .min = 0, .max = 60 },
    .{ .name = "primary_conninfo", .context = .sighup, .kind = .string, .default = "" },
    .{ .name = "primary_slot_name", .context = .sighup, .kind = .string, .default = "" },
    .{ .name = "random_page_cost", .context = .user, .kind = .real, .default = "4", .min = 0, .max = 1.79769e+308 },
    .{ .name = "recovery_end_command", .context = .sighup, .kind = .string, .default = "" },
    .{ .name = "recovery_init_sync_method", .context = .sighup, .kind = .@"enum", .default = "fsync", .values = "fsync,syncfs" },
    .{ .name = "recovery_min_apply_delay", .context = .sighup, .kind = .integer, .unit = .milliseconds, .default = "0", .min = 0, .max = 2147483647 },
    .{ .name = "recovery_prefetch", .context = .sighup, .kind = .@"enum", .default = "try", .values = "off,on,try" },
    .{ .name = "recovery_target", .context = .postmaster, .kind = .string, .default = "" },
    .{ .name = "recovery_target_action", .context = .postmaster, .kind = .@"enum", .default = "pause", .values = "pause,promote,shutdown" },
    .{ .name = "recovery_target_inclusive", .context = .postmaster, .kind = .bool, .default = "on" },
    .{ .name = "recovery_target_lsn", .context = .postmaster, .kind = .string, .default = "" },
    .{ .name = "recovery_target_name", .context = .postmaster, .kind = .string, .default = "" },
    .{ .name = "recovery_target_time", .context = .postmaster, .kind = .string, .default = "" },
    .{ .name = "recovery_target_timeline", .context = .postmaster, .kind = .string, .default = "latest" },
    .{ .name = "recovery_target_xid", .context = .postmaster, .kind = .string, .default = "" },
    .{ .name = "recursive_worktable_factor", .context = .user, .kind = .real, .default = "10", .min = 0.001, .max = 1e+06 },
    .{ .name = "remove_temp_files_after_crash", .context = .sighup, .kind = .bool, .default = "on" },
    .{ .name = "reserved_connections", .context = .postmaster, .kind = .integer, .default = "0", .min = 0, .max = 262143 },
    .{ .name = "restart_after_crash", .context = .sighup, .kind = .bool, .default = "on" },
    .{ .name = "restore_command", .context = .sighup, .kind = .string, .default = "" },
    .{ .name = "scram_iterations", .context = .user, .kind = .integer, .default = "4096", .min = 1, .max = 2147483647 },
    .{ .name = "segment_size", .context = .internal, .kind = .integer, .unit = .blocks, .default = "1GB", .min = 131072, .max = 131072 },
    .{ .name = "send_abort_for_crash", .context = .sighup, .kind = .bool, .default = "off" },
    .{ .name = "send_abort_for_kill", .context = .sighup, .kind = .bool, .default = "off" },
    .{ .name = "seq_page_cost", .context = .user, .kind = .real, .default = "1", .min = 0, .max = 1.79769e+308 },
    .{ .name = "serializable_buffers", .context = .postmaster, .kind = .integer, .unit = .blocks, .default = "256kB", .min = 16, .max = 131072 },
    .{ .name = "session_preload_libraries", .context = .superuser, .kind = .string, .default = "" },
    .{ .name = "session_replication_role", .context = .superuser, .kind = .@"enum", .default = "origin", .values = "origin,replica,local" },
    .{ .name = "shared_buffers", .context = .postmaster, .kind = .integer, .unit = .blocks, .default = "128MB", .min = 16, .max = 1073741823 },
    .{ .name = "shared_memory_size", .context = .internal, .kind = .integer, .unit = .megabytes, .default = "0", .min = 0, .max = 2147483647 },
    .{ .name = "shared_memory_size_in_huge_pages", .context = .internal, .kind = .integer, .default = "-1", .min = -1, .max = 2147483647 },
    .{ .name = "shared_memory_type", .context = .postmaster, .kind = .@"enum", .default = "mmap", .values = "sysv,mmap" },
    .{ .name = "shared_preload_libraries", .context = .postmaster, .kind = .string, .default = "" },
    .{ .name = "ssl", .context = .sighup, .kind = .bool, .default = "off" },
    .{ .name = "ssl_ca_file", .context = .sighup, .kind = .string, .default = "" },
    .{ .name = "ssl_cert_file", .context = .sighup, .kind = .string, .default = "server.crt" },
    .{ .name = "ssl_ciphers", .context = .sighup, .kind = .string, .default = "HIGH:MEDIUM:+3DES:!aNULL" },
    .{ .name = "ssl_crl_dir", .context = .sighup, .kind = .string, .default = "" },
    .{ .name = "ssl_crl_file", .context = .sighup, .kind = .string, .default = "" },
    .{ .name = "ssl_dh_params_file", .context = .sighup, .kind = .string, .default = "" },
    .{ .name = "ssl_groups", .context = .sighup, .kind = .string, .default = "X25519:prime256v1" },
    .{ .name = "ssl_key_file", .context = .sighup, .kind = .string, .default = "server.key" },
    .{ .name = "ssl_library", .context = .internal, .kind = .string, .default = "OpenSSL" },
    .{ .name = "ssl_max_protocol_version", .context = .sighup, .kind = .@"enum", .default = "", .values = ",TLSv1,TLSv1.1,TLSv1.2,TLSv1.3" },
    .{ .name = "ssl_min_protocol_version", .context = .sighup, .kind = .@"enum", .default = "TLSv1.2", .values = "TLSv1,TLSv1.1,TLSv1.2,TLSv1.3" },
    .{ .name = "ssl_passphrase_command", .context = .sighup, .kind = .string, .default = "" },
    .{ .name = "ssl_passphrase_command_supports_reload", .context = .sighup, .kind = .bool, .default = "off" },
    .{ .name = "ssl_prefer_server_ciphers", .context = .sighup, .kind = .bool, .default = "on" },
    .{ .name = "ssl_tls13_ciphers", .context = .sighup, .kind = .string, .default = "" },
    .{ .name = "stats_fetch_consistency", .context = .user, .kind = .@"enum", .default = "cache", .values = "none,cache,snapshot" },
    .{ .name = "subtransaction_buffers", .context = .postmaster, .kind = .integer, .unit = .blocks, .default = "0", .min = 0, .max = 131072 },
    .{ .name = "summarize_wal", .context = .sighup, .kind = .bool, .default = "off" },
    .{ .name = "superuser_reserved_connections", .context = .postmaster, .kind = .integer, .default = "3", .min = 0, .max = 262143 },
    .{ .name = "sync_replication_slots", .context = .sighup, .kind = .bool, .default = "off" },
    .{ .name = "synchronized_standby_slots", .context = .sighup, .kind = .string, .default = "" },
    .{ .name = "synchronous_commit", .context = .user, .kind = .@"enum", .default = "on", .values = "local,remote_write,remote_apply,on,off" },
    .{ .name = "synchronous_standby_names", .context = .sighup, .kind = .string, .default = "" },
    .{ .name = "syslog_facility", .context = .sighup, .kind = .@"enum", .default = "local0", .values = "local0,local1,local2,local3,local4,local5,local6,local7" },
    .{ .name = "syslog_ident", .context = .sighup, .kind = .string, .default = "postgres" },
    .{ .name = "syslog_sequence_numbers", .context = .sighup, .kind = .bool, .default = "on" },
    .{ .name = "syslog_split_messages", .context = .sighup, .kind = .bool, .default = "on" },
    .{ .name = "tcp_keepalives_count", .context = .user, .kind = .integer, .default = "0", .min = 0, .max = 2147483647 },
    .{ .name = "tcp_keepalives_idle", .context = .user, .kind = .integer, .unit = .seconds, .default = "0", .min = 0, .max = 2147483647 },
    .{ .name = "tcp_keepalives_interval", .context = .user, .kind = .integer, .unit = .seconds, .default = "0", .min = 0, .max = 2147483647 },
    .{ .name = "tcp_user_timeout", .context = .user, .kind = .integer, .unit = .milliseconds, .default = "0", .min = 0, .max = 2147483647 },
    .{ .name = "temp_buffers", .context = .user, .kind = .integer, .unit = .blocks, .default = "8MB", .min = 100, .max = 1073741823 },
    .{ .name = "temp_file_limit", .context = .superuser, .kind = .integer, .unit = .kilobytes, .default = "-1", .min = -1, .max = 2147483647 },
    .{ .name = "temp_tablespaces", .context = .user, .kind = .string, .default = "" },
    .{ .name = "timezone_abbreviations", .context = .user, .kind = .string, .default = "" },
    .{ .name = "trace_connection_negotiation", .context = .postmaster, .kind = .bool, .default = "off" },
    .{ .name = "trace_notify", .context = .user, .kind = .bool, .default = "off" },
    .{ .name = "trace_sort", .context = .user, .kind = .bool, .default = "off" },
    .{ .name = "track_activities", .context = .superuser, .kind = .bool, .default = "on" },
    .{ .name = "track_activity_query_size", .context = .postmaster, .kind = .integer, .unit = .bytes, .default = "1kB", .min = 100, .max = 1048576 },
    .{ .name = "track_commit_timestamp", .context = .postmaster, .kind = .bool, .default = "off" },
    .{ .name = "track_cost_delay_timing", .context = .superuser, .kind = .bool, .default = "off" },
    .{ .name = "track_counts", .context = .superuser, .kind = .bool, .default = "on" },
    .{ .name = "track_functions", .context = .superuser, .kind = .@"enum", .default = "none", .values = "none,pl,all" },
    .{ .name = "track_io_timing", .context = .superuser, .kind = .bool, .default = "off" },
    .{ .name = "track_wal_io_timing", .context = .superuser, .kind = .bool, .default = "off" },
    .{ .name = "transaction_buffers", .context = .postmaster, .kind = .integer, .unit = .blocks, .default = "0", .min = 0, .max = 131072 },
    .{ .name = "transform_null_equals", .context = .user, .kind = .bool, .default = "off" },
    .{ .name = "unix_socket_directories", .context = .postmaster, .kind = .string, .default = "/var/run/postgresql" },
    .{ .name = "unix_socket_group", .context = .postmaster, .kind = .string, .default = "" },
    .{ .name = "unix_socket_permissions", .context = .postmaster, .kind = .integer, .default = "511", .min = 0, .max = 511 },
    .{ .name = "update_process_title", .context = .superuser, .kind = .bool, .default = "on" },
    .{ .name = "vacuum_buffer_usage_limit", .context = .user, .kind = .integer, .unit = .kilobytes, .default = "2MB", .min = 0, .max = 16777216 },
    .{ .name = "vacuum_cost_delay", .context = .user, .kind = .real, .unit = .milliseconds, .default = "0", .min = 0, .max = 100 },
    .{ .name = "vacuum_cost_limit", .context = .user, .kind = .integer, .default = "200", .min = 1, .max = 10000 },
    .{ .name = "vacuum_cost_page_dirty", .context = .user, .kind = .integer, .default = "20", .min = 0, .max = 10000 },
    .{ .name = "vacuum_cost_page_hit", .context = .user, .kind = .integer, .default = "1", .min = 0, .max = 10000 },
    .{ .name = "vacuum_cost_page_miss", .context = .user, .kind = .integer, .default = "2", .min = 0, .max = 10000 },
    .{ .name = "vacuum_failsafe_age", .context = .user, .kind = .integer, .default = "1600000000", .min = 0, .max = 2100000000 },
    .{ .name = "vacuum_freeze_min_age", .context = .user, .kind = .integer, .default = "50000000", .min = 0, .max = 1000000000 },
    .{ .name = "vacuum_freeze_table_age", .context = .user, .kind = .integer, .default = "150000000", .min = 0, .max = 2000000000 },
    .{ .name = "vacuum_max_eager_freeze_failure_rate", .context = .user, .kind = .real, .default = "0.03", .min = 0, .max = 1 },
    .{ .name = "vacuum_multixact_failsafe_age", .context = .user, .kind = .integer, .default = "1600000000", .min = 0, .max = 2100000000 },
    .{ .name = "vacuum_multixact_freeze_min_age", .context = .user, .kind = .integer, .default = "5000000", .min = 0, .max = 1000000000 },
    .{ .name = "vacuum_multixact_freeze_table_age", .context = .user, .kind = .integer, .default = "150000000", .min = 0, .max = 2000000000 },
    .{ .name = "vacuum_truncate", .context = .user, .kind = .bool, .default = "on" },
    .{ .name = "wal_block_size", .context = .internal, .kind = .integer, .default = "8192", .min = 8192, .max = 8192 },
    .{ .name = "wal_buffers", .context = .postmaster, .kind = .integer, .unit = .blocks, .default = "-1", .min = -1, .max = 262143 },
    .{ .name = "wal_compression", .context = .superuser, .kind = .@"enum", .default = "off", .values = "pglz,lz4,zstd,on,off" },
    .{ .name = "wal_consistency_checking", .context = .superuser, .kind = .string, .default = "" },
    .{ .name = "wal_decode_buffer_size", .context = .postmaster, .kind = .integer, .unit = .bytes, .default = "512kB", .min = 65536, .max = 1073741823 },
    .{ .name = "wal_init_zero", .context = .superuser, .kind = .bool, .default = "on" },
    .{ .name = "wal_keep_size", .context = .sighup, .kind = .integer, .unit = .megabytes, .default = "0", .min = 0, .max = 2147483647 },
    .{ .name = "wal_level", .context = .postmaster, .kind = .@"enum", .default = "replica", .values = "minimal,replica,logical" },
    .{ .name = "wal_log_hints", .context = .postmaster, .kind = .bool, .default = "off" },
    .{ .name = "wal_receiver_create_temp_slot", .context = .sighup, .kind = .bool, .default = "off" },
    .{ .name = "wal_receiver_status_interval", .context = .sighup, .kind = .integer, .unit = .seconds, .default = "10s", .min = 0, .max = 2147483 },
    .{ .name = "wal_receiver_timeout", .context = .sighup, .kind = .integer, .unit = .milliseconds, .default = "1min", .min = 0, .max = 2147483647 },
    .{ .name = "wal_recycle", .context = .superuser, .kind = .bool, .default = "on" },
    .{ .name = "wal_retrieve_retry_interval", .context = .sighup, .kind = .integer, .unit = .milliseconds, .default = "5s", .min = 1, .max = 2147483647 },
    .{ .name = "wal_segment_size", .context = .internal, .kind = .integer, .unit = .bytes, .default = "16MB", .min = 1048576, .max = 1073741824 },
    .{ .name = "wal_sender_timeout", .context = .user, .kind = .integer, .unit = .milliseconds, .default = "1min", .min = 0, .max = 2147483647 },
    .{ .name = "wal_skip_threshold", .context = .user, .kind = .integer, .unit = .kilobytes, .default = "2MB", .min = 0, .max = 2147483647 },
    .{ .name = "wal_summary_keep_time", .context = .sighup, .kind = .integer, .unit = .minutes, .default = "10d", .min = 0, .max = 35791394 },
    .{ .name = "wal_sync_method", .context = .sighup, .kind = .@"enum", .default = "fdatasync", .values = "fsync,fdatasync,open_sync,open_datasync" },
    .{ .name = "wal_writer_delay", .context = .sighup, .kind = .integer, .unit = .milliseconds, .default = "200ms", .min = 1, .max = 10000 },
    .{ .name = "wal_writer_flush_after", .context = .sighup, .kind = .integer, .unit = .blocks, .default = "1MB", .min = 0, .max = 2147483647 },
    .{ .name = "work_mem", .context = .user, .kind = .integer, .unit = .kilobytes, .default = "4MB", .min = 64, .max = 2147483647 },
    .{ .name = "zero_damaged_pages", .context = .superuser, .kind = .bool, .default = "off" },
};

/// The parameter `name` (any case), by binary search.
pub fn find(name: []const u8) ?*const Guc {
    var low: usize = 0;
    var high: usize = gucs.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        const order = compare(name, gucs[middle].name);
        if (order == 0) return &gucs[middle];
        if (order > 0) low = middle + 1 else high = middle;
    }
    return null;
}

fn lower(byte: u8) u8 {
    return if (byte >= 'A' and byte <= 'Z') byte + 32 else byte;
}

fn compare(a: []const u8, b: []const u8) i32 {
    const n = @min(a.len, b.len);
    for (a[0..n], b[0..n]) |x, y| {
        const left = lower(x);
        if (left != y) return if (left < y) -1 else 1;
    }
    return if (a.len == b.len) 0 else if (a.len < b.len) -1 else 1;
}

pub const ValueError = error{ InvalidSettingValue, OutOfRange };

/// SHOW's text for a new value of `guc` written into `out`, with
/// PostgreSQL's validation (parse_bool, parse_int / parse_real with
/// units, enum names). OutOfRange: outside min .. max.
pub fn canonical(guc: *const Guc, input: []const u8, out: *[96]u8) ValueError![]const u8 {
    const text = trimmed(input);
    switch (guc.kind) {
        .string => {
            if (listParameter(guc.name) and !listSyntaxValid(input)) return error.InvalidSettingValue;
            // As given, whatever its length.
            return input;
        },
        .bool => return if (parseBool(text) orelse return error.InvalidSettingValue) "on" else "off",
        .@"enum" => {
            var rest = guc.values;
            while (rest.len != 0) {
                const end = indexOfComma(rest);
                if (equalInsensitive(rest[0..end], text)) return rest[0..end];
                rest = if (end < rest.len) rest[end + 1 ..] else rest[rest.len..];
            }
            // Hidden boolean spellings of on/off enums (synchronous_commit).
            if (hasValue(guc.values, "on") and hasValue(guc.values, "off")) {
                if (parseBool(text)) |value| return if (value) "on" else "off";
            }
            return error.InvalidSettingValue;
        },
        .integer, .real => {
            const base = try numberInBase(text, guc.unit);
            const value = if (guc.kind == .integer) @round(base) else base;
            if (!(value >= guc.min and value <= guc.max)) return error.OutOfRange;
            if (guc.kind == .integer) return formatInteger(@intFromFloat(value), guc.unit, out);
            return formatReal(value, guc.unit, out);
        },
    }
}

const std = @import("std");

/// Parameters whose check hook splits the value as a list (SplitGUCList:
/// check_output_plugin_libraries), refusing bad syntax with the DETAIL
/// "List syntax is invalid.".
pub fn listParameter(name: []const u8) bool {
    return equalInsensitive(name, "output_plugin_libraries");
}

/// GUC_LIST_QUOTE: a list value's items are kept as quoted identifiers
/// (flatten_set_variable_args).
pub fn listQuoted(name: []const u8) bool {
    for ([_][]const u8{ "local_preload_libraries", "output_plugin_libraries", "search_path", "session_preload_libraries", "shared_preload_libraries", "temp_tablespaces", "unix_socket_directories" }) |known| if (equalInsensitive(name, known)) return true;
    return false;
}

/// SplitGUCList's syntax (varlena.c, separator ','): optional whitespace,
/// then elements, each a double-quoted name ("" for a quote) or a run
/// without whitespace and separators, separated by ',' with optional
/// whitespace; an empty element (a trailing comma) is invalid. An empty
/// value is an empty list.
pub fn listSyntaxValid(text: []const u8) bool {
    var at: usize = 0;
    const space = struct {
        fn is(byte: u8) bool {
            return byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r' or byte == 0x0b or byte == 0x0c;
        }
    };
    while (at < text.len and space.is(text[at])) at += 1;
    if (at == text.len) return true;
    while (true) {
        if (text[at] == '"') {
            at += 1;
            while (true) {
                if (at == text.len) return false;
                if (text[at] == '"') {
                    if (at + 1 < text.len and text[at + 1] == '"') {
                        at += 2;
                        continue;
                    }
                    break;
                }
                at += 1;
            }
            at += 1;
        } else {
            const start = at;
            while (at < text.len and text[at] != ',' and !space.is(text[at])) at += 1;
            if (at == start) return false;
        }
        while (at < text.len and space.is(text[at])) at += 1;
        if (at == text.len) return true;
        if (text[at] != ',') return false;
        at += 1;
        while (at < text.len and space.is(text[at])) at += 1;
        if (at == text.len) return false;
    }
}

fn trimmed(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t\r\n\x0b\x0c");
}

fn indexOfComma(text: []const u8) usize {
    return std.mem.indexOfScalar(u8, text, ',') orelse text.len;
}

fn hasValue(values: []const u8, wanted: []const u8) bool {
    var rest = values;
    while (rest.len != 0) {
        const end = indexOfComma(rest);
        if (std.mem.eql(u8, rest[0..end], wanted)) return true;
        rest = if (end < rest.len) rest[end + 1 ..] else rest[rest.len..];
    }
    return false;
}

fn equalInsensitive(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (lower(x) != lower(y)) return false;
    return true;
}

/// parse_bool: true/false/yes/no/on/off/1/0 and unique prefixes.
pub fn parseBool(text: []const u8) ?bool {
    if (text.len == 0) return null;
    const words = [_]struct { word: []const u8, value: bool, shortest: usize }{
        .{ .word = "true", .value = true, .shortest = 1 },  .{ .word = "false", .value = false, .shortest = 1 },
        .{ .word = "yes", .value = true, .shortest = 1 },   .{ .word = "no", .value = false, .shortest = 1 },
        .{ .word = "on", .value = true, .shortest = 2 },    .{ .word = "off", .value = false, .shortest = 2 },
        .{ .word = "1", .value = true, .shortest = 1 },     .{ .word = "0", .value = false, .shortest = 1 },
    };
    for (words) |entry| {
        if (text.len < entry.shortest or text.len > entry.word.len) continue;
        if (equalInsensitive(text, entry.word[0..text.len])) return entry.value;
    }
    return null;
}

/// The unit's size in bytes or milliseconds.
fn unitScale(unit: Unit) f64 {
    return switch (unit) {
        .none => 1,
        .bytes => 1,
        .kilobytes => 1024,
        .blocks => 8192,
        .megabytes => 1024 * 1024,
        .milliseconds => 1,
        .seconds => 1000,
        .minutes => 60000,
    };
}

fn memoryUnit(unit: Unit) bool {
    return unit == .bytes or unit == .kilobytes or unit == .blocks or unit == .megabytes;
}

fn unitName(unit: Unit) []const u8 {
    return switch (unit) {
        .none => "",
        .bytes => "B",
        .kilobytes => "kB",
        .blocks => "8kB",
        .megabytes => "MB",
        .milliseconds => "ms",
        .seconds => "s",
        .minutes => "min",
    };
}

/// A number with an optional unit (convert_to_base_unit), in `unit`.
fn numberInBase(text: []const u8, unit: Unit) ValueError!f64 {
    var end: usize = 0;
    while (end < text.len and (std.ascii.isDigit(text[end]) or text[end] == '.' or text[end] == '-' or text[end] == '+' or
        ((text[end] == 'e' or text[end] == 'E') and end != 0 and end + 1 < text.len and (std.ascii.isDigit(text[end + 1]) or text[end + 1] == '-' or text[end + 1] == '+')))) end += 1;
    if (end == 0) return error.InvalidSettingValue;
    const number = std.fmt.parseFloat(f64, text[0..end]) catch return error.InvalidSettingValue;
    if (!std.math.isFinite(number)) return error.InvalidSettingValue;
    const suffix = trimmed(text[end..]);
    if (suffix.len == 0) return number;
    if (unit == .none) return error.InvalidSettingValue;
    const memory = [_]struct { name: []const u8, bytes: f64 }{
        .{ .name = "B", .bytes = 1 }, .{ .name = "kB", .bytes = 1024 }, .{ .name = "MB", .bytes = 1024 * 1024 },
        .{ .name = "GB", .bytes = 1024 * 1024 * 1024 }, .{ .name = "TB", .bytes = 1024.0 * 1024 * 1024 * 1024 },
    };
    const times = [_]struct { name: []const u8, ms: f64 }{
        .{ .name = "us", .ms = 0.001 }, .{ .name = "ms", .ms = 1 }, .{ .name = "s", .ms = 1000 },
        .{ .name = "min", .ms = 60000 }, .{ .name = "h", .ms = 3600000 }, .{ .name = "d", .ms = 86400000 },
    };
    if (memoryUnit(unit)) {
        for (memory) |entry| if (std.mem.eql(u8, suffix, entry.name)) return number * entry.bytes / unitScale(unit);
    } else {
        for (times) |entry| if (std.mem.eql(u8, suffix, entry.name)) return number * entry.ms / unitScale(unit);
    }
    return error.InvalidSettingValue;
}

/// guc.c's out-of-range message, in the parameter's base unit.
pub fn rangeMessage(guc: *const Guc, input: []const u8, out: *[160]u8) []const u8 {
    const value = numberInBase(trimmed(input), guc.unit) catch 0;
    const unit = unitName(guc.unit);
    const space: []const u8 = if (unit.len != 0) " " else "";
    if (guc.kind == .integer)
        return std.fmt.bufPrint(out, "{d}{s}{s} is outside the valid range for parameter \"{s}\" ({d}{s}{s} .. {d}{s}{s})", .{
            @as(i64, @intFromFloat(@round(std.math.clamp(value, -9.0e18, 9.0e18)))), space, unit, guc.name, @as(i64, @intFromFloat(guc.min)), space, unit, @as(i64, @intFromFloat(guc.max)), space, unit,
        }) catch "value is outside the valid range";
    return std.fmt.bufPrint(out, "{d}{s}{s} is outside the valid range for parameter \"{s}\" ({d}{s}{s} .. {d}{s}{s})", .{ value, space, unit, guc.name, guc.min, space, unit, guc.max, space, unit }) catch "value is outside the valid range";
}

/// ShowGUCOption of a real (convert_real_from_base_unit): the first unit,
/// largest first, that leaves a whole number within 1e-8; else the
/// smallest one.
pub fn formatReal(value: f64, unit: Unit, out: *[96]u8) ValueError![]const u8 {
    if (!(value > 0) or unit == .none or memoryUnit(unit)) return std.fmt.bufPrint(out, "{d}{s}", .{ value, if (value > 0) unitName(unit) else "" }) catch error.InvalidSettingValue;
    const units = [_]struct { name: []const u8, ms: f64 }{
        .{ .name = "d", .ms = 86400000 }, .{ .name = "h", .ms = 3600000 }, .{ .name = "min", .ms = 60000 }, .{ .name = "s", .ms = 1000 }, .{ .name = "ms", .ms = 1 }, .{ .name = "us", .ms = 0.001 },
    };
    const base = value * unitScale(unit);
    var shown = base;
    var name: []const u8 = "ms";
    for (units) |entry| {
        shown = base / entry.ms;
        name = entry.name;
        if (@abs(@round(shown) / shown - 1.0) <= 1e-8 and @abs(shown) < 9.0e15)
            return std.fmt.bufPrint(out, "{d}{s}", .{ @as(i64, @intFromFloat(@round(shown))), name }) catch error.InvalidSettingValue;
    }
    return std.fmt.bufPrint(out, "{d}{s}", .{ shown, name }) catch error.InvalidSettingValue;
}

/// ShowGUCOption of an integer: the largest unit that divides it.
pub fn formatInteger(value: i64, unit: Unit, out: *[96]u8) ValueError![]const u8 {
    if (value <= 0 or unit == .none) return std.fmt.bufPrint(out, "{d}", .{value}) catch error.InvalidSettingValue;
    const total: i128 = @as(i128, value) * @as(i128, @intFromFloat(unitScale(unit)));
    if (memoryUnit(unit)) {
        const units = [_]struct { name: []const u8, bytes: i128 }{
            .{ .name = "TB", .bytes = 1 << 40 }, .{ .name = "GB", .bytes = 1 << 30 }, .{ .name = "MB", .bytes = 1 << 20 }, .{ .name = "kB", .bytes = 1 << 10 }, .{ .name = "B", .bytes = 1 },
        };
        for (units) |entry| {
            if (entry.bytes == 1 and unit != .bytes) break;
            if (@rem(total, entry.bytes) == 0) return std.fmt.bufPrint(out, "{d}{s}", .{ @divExact(total, entry.bytes), entry.name }) catch error.InvalidSettingValue;
        }
    } else {
        const units = [_]struct { name: []const u8, ms: i128 }{
            .{ .name = "d", .ms = 86400000 }, .{ .name = "h", .ms = 3600000 }, .{ .name = "min", .ms = 60000 }, .{ .name = "s", .ms = 1000 }, .{ .name = "ms", .ms = 1 },
        };
        for (units) |entry| {
            if (@rem(total, entry.ms) == 0) return std.fmt.bufPrint(out, "{d}{s}", .{ @divExact(total, entry.ms), entry.name }) catch error.InvalidSettingValue;
        }
    }
    return std.fmt.bufPrint(out, "{d}", .{value}) catch error.InvalidSettingValue;
}
