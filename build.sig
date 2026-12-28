// ZPM's canonical zero-allocation Sig build graph.
//
// `build.zig` remains the transitional upstream-Zig graph. This file uses the
// bounded sig_build API exclusively so `sig build` never falls back to Zig's
// allocator-backed std.Build implementation.
const sig_build = @import("sig_build");
const builtin = @import("builtin");

fn noopStep(ctx: *sig_build.Step_Context) sig_build.SigError!void {
    _ = ctx;
}

fn importEntry(name: []const u8, path: []const u8) sig_build.Import_Entry {
    var entry: sig_build.Import_Entry = .{};
    @memcpy(entry.name[0..name.len], name);
    entry.name_len = name.len;
    @memcpy(entry.path[0..path.len], path);
    entry.path_len = path.len;
    return entry;
}

fn wire(ctx: *sig_build.Build_Context, module: sig_build.Module_Handle, name: []const u8, path: []const u8) !void {
    try ctx.addImport(module, name, path);
}

fn addTest(
    ctx: *sig_build.Build_Context,
    aggregate: sig_build.Step_Handle,
    name: []const u8,
    source_path: []const u8,
    imports: []const sig_build.Import_Entry,
) !sig_build.Step_Handle {
    const step = try ctx.addTestStep(.{
        .name = name,
        .source_path = source_path,
        .imports = imports,
    });
    try ctx.addDependency(aggregate, step);
    return step;
}

// These contracts have runnable mains and assertion counters. A compiler that
// discovers zero `test` declarations cannot accidentally accept this suite.
fn runContract(ctx: *sig_build.Step_Context) sig_build.SigError!void {
    const entry = &ctx.build_ctx.steps.entries[ctx.step_handle];
    const name = entry.desc[0..entry.desc_len];
    const prefix = ctx.build_ctx.install_prefix[0..ctx.build_ctx.install_prefix_len];
    const suffix = if (builtin.os.tag == .windows) ".exe" else "";
    var path: [sig_build.PATH_BUF_SIZE]u8 = undefined;
    const len = prefix.len + 5 + name.len + suffix.len;
    if (len > path.len) return error.BufferTooSmall;
    @memcpy(path[0..prefix.len], prefix);
    @memcpy(path[prefix.len..][0..5], "/bin/");
    @memcpy(path[prefix.len + 5 ..][0..name.len], name);
    @memcpy(path[prefix.len + 5 + name.len ..][0..suffix.len], suffix);
    var cmd: sig_build.Command_Buffer = .{};
    try cmd.appendArg(path[0..len]);
    const step_name = entry.name[0..entry.name_len];
    const negative = namesEqual(step_name, "prove-now-assertions");
    if (negative) try cmd.appendArg("--prove-failure");
    try cmd.setCwd(ctx.build_ctx.build_root[0..ctx.build_ctx.build_root_len]);
    var errors: [sig_build.STDERR_CAPTURE_SIZE]u8 = undefined;
    var errors_len: usize = 0;
    const status = try sig_build.runCommand(&cmd, &errors, &errors_len, ctx.io);
    if (negative) {
        if (status == 0) return error.BufferTooSmall;
        sig_build.printMsg(ctx.io, "PASS intentional assertion failure detected", .{});
    } else {
        if (errors_len != 0) sig_build.printMsg(ctx.io, "{s}", .{errors[0..errors_len]});
        if (status != 0) return error.BufferTooSmall;
    }
}

fn namesEqual(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| if (left != right) return false;
    return true;
}

fn addContract(ctx: *sig_build.Build_Context, aggregate: sig_build.Step_Handle, comptime name: []const u8, source: []const u8, imports: []const sig_build.Import_Entry) !sig_build.Step_Handle {
    const compiled = try ctx.addCompileStep(.{
        .source_path = source,
        .output_name = name,
        .cache_dir = ctx.cache_dir[0..ctx.cache_dir_len],
        .optimize = ctx.optimize,
        .target = null,
        .imports = imports,
        .compiler_path = "",
    });
    const run = try ctx.addStep("run-" ++ name, name, &runContract);
    try ctx.addDependency(run, compiled);
    try ctx.addDependency(aggregate, run);
    return compiled;
}

pub fn build(ctx: *sig_build.Build_Context) !void {
    const test_all = try ctx.addStep("test", "Run all ZPM unit and compliance tests", &noopStep);

    // Core modules.
    // sql's normalize() reads the unicode module's tables: one module owns
    // them, so a program may link both.
    _ = try ctx.addModule("unicode", "src/core/unicode/unicode.sig");
    const sql_module = try ctx.addModule("sql", "src/core/sql.sig");
    try wire(ctx, sql_module, "unicode", "src/core/unicode/unicode.sig");
    _ = try ctx.addModule("db_store", "src/db/store.sig");
    // Contracts may import this public module; register it before those steps.
    _ = try ctx.addModule("math", "src/core/math.sig");
    _ = try ctx.addModule("page_region", "src/platform/page_region.sig");
    _ = try ctx.addModule("worker_thread", "src/platform/worker_thread.sig");
    const test_sql = try ctx.addStep("test-sql", "Execute bounded in-memory SQL contracts", &noopStep);
    try ctx.addDependency(test_all, test_sql);
    _ = try addContract(ctx, test_sql, "contract-sql", "tests/test_sql.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-index", "tests/test_sql_index.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-storage", "tests/test_sql_storage.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-large-object-pages", "tests/test_sql_large_object_pages.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-change-log", "tests/test_sql_change_log.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-base-snapshot", "tests/test_sql_base_snapshot.sig", &.{importEntry("sql", "src/core/sql.sig")});
    // More than 255 sequences: 16-bit write-set slots, replay and base images.
    _ = try addContract(ctx, test_sql, "contract-sql-sequences-wide", "tests/test_sql_sequences_wide.sig", &.{importEntry("sql", "src/core/sql.sig")});
    // Sequence slots are reclaimed: thousands of create / alter / drop cycles in 16 slots.
    _ = try addContract(ctx, test_sql, "contract-sql-sequence-slots", "tests/test_sql_sequence_slots.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-full-image", "tests/test_sql_full_image.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-two-phase", "tests/test_sql_two_phase.sig", &.{importEntry("sql", "src/core/sql.sig"), importEntry("db_store", "src/db/store.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-expr", "tests/test_sql_expr.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-distinct", "tests/test_sql_distinct.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-minmax", "tests/test_sql_minmax.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-quantified", "tests/test_sql_quantified.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-row-predicates", "tests/test_sql_row_predicates.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-row-membership", "tests/test_sql_row_membership.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-row-null-candidates", "tests/test_sql_row_null_candidates.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-between", "tests/test_sql_between.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-like-escape", "tests/test_sql_like_escape.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-like-scalar-validation", "tests/test_sql_like_scalar_validation.sig", &.{importEntry("sql_parts", "src/core/sql_parts.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-expression-sources", "tests/test_sql_expression_sources.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-generated-restrictions", "tests/test_sql_generated_restrictions.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-nullif-types", "tests/test_sql_nullif_types.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-mvcc", "tests/test_sql_mvcc.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-types", "tests/test_sql_types.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-types-core", "tests/test_sql_types_core.sig", &.{importEntry("sql", "src/core/sql.sig"), importEntry("pg_types", "src/db/pg_types.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-types-advanced", "tests/test_sql_types_advanced.sig", &.{importEntry("sql", "src/core/sql.sig"), importEntry("pg_types", "src/db/pg_types.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-types-ext", "tests/test_sql_types_ext.sig", &.{importEntry("sql", "src/core/sql.sig"), importEntry("pg_types", "src/db/pg_types.sig")});
    // Range types lane: CREATE TYPE ... AS RANGE.
    _ = try addContract(ctx, test_sql, "contract-sql-range-types", "tests/test_sql_range_types.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-xml", "tests/test_sql_xml.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-json-operators", "tests/test_sql_json_operators.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-json-canonical", "tests/test_sql_json_canonical.sig", &.{importEntry("sql_parts", "src/core/sql_parts.sig"), importEntry("worker_thread", "src/platform/worker_thread.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-query", "tests/test_sql_query.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-dml", "tests/test_sql_dml.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-dml-stream", "tests/test_sql_dml_stream.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-catalog", "tests/test_sql_catalog.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-pg-table-visibility", "tests/test_pg_table_visibility.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-pg-query-boundaries", "tests/test_pg_query_boundaries.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-external", "tests/test_sql_external.sig", &.{importEntry("sql", "src/core/sql.sig")});
    // B12 wave 7 capacity lane: runtime write sets, snapshot-interval
    // reclamation, per-session pool quotas and Config capacities.
    _ = try addContract(ctx, test_sql, "contract-sql-capacity", "tests/test_sql_capacity.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-wide-lists", "tests/test_sql_wide_lists.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-wide-stack", "tests/test_sql_wide_stack.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-wide-ddl", "tests/test_sql_wide_ddl.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-wide-results", "tests/test_sql_wide_results.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-wide-select", "tests/test_sql_wide_select.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-split-versions", "tests/test_sql_split_versions.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-integral-versions", "tests/test_sql_integral_versions.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-compact-version-stamps", "tests/test_sql_compact_version_stamps.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-external-hash-load", "tests/test_sql_external_hash_load.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-stream-group", "tests/test_sql_stream_group.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-stream-prefix", "tests/test_sql_stream_prefix.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-cursor-stream", "tests/test_sql_cursor_stream.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-joined-projection", "tests/test_sql_join_projection.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-factor-algebra", "tests/test_sql_factor_algebra.sig", &.{});
    _ = try addContract(ctx, test_sql, "contract-sql-factor-join", "tests/test_sql_factor_join.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-factor-cte", "tests/test_sql_factor_cte.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-block-presence", "tests/test_sql_block_presence.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-zone-maps", "tests/test_sql_zone_maps.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-linear-predicates", "tests/test_sql_linear_predicates.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-wide-dense", "tests/test_sql_wide_dense.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-typed-multi-group", "tests/test_sql_typed_multi_group.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-dimension-group-ids", "tests/test_sql_dimension_group_ids.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-to-char", "tests/test_sql_to_char.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-windows", "tests/test_sql_windows.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-window-frames", "tests/test_sql_window_frames.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-window-offsets", "tests/test_sql_window_offsets.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-query-lane", "tests/test_sql_query_lane.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-window-ranking", "tests/test_sql_window_ranking.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-window-values", "tests/test_sql_window_values.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-conditional-ddl", "tests/test_sql_conditional_ddl.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-numeric-functions", "tests/test_sql_numeric_functions.sig", &.{ importEntry("sql", "src/core/sql.sig"), importEntry("pg_types", "src/db/pg_types.sig") });
    _ = try addContract(ctx, test_sql, "contract-numeric-digit-count", "tests/test_numeric_digit_count.sig", &.{importEntry("sql_parts", "src/core/sql_parts.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-functions-core", "tests/test_sql_functions_core.sig", &.{importEntry("sql", "src/core/sql.sig")});
    // B12 wave 7 functions lane: built-ins, JSON set-returning functions,
    // extensions, index kinds and full-text ranking.
    _ = try addContract(ctx, test_sql, "contract-sql-functions", "tests/test_sql_functions.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-integer-square-root", "tests/test_integer_square_root.sig", &.{});
    _ = try addContract(ctx, test_sql, "contract-sql-square-root", "tests/test_sql_square_root.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-planner-demand", "tests/test_sql_planner_demand.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-aggregate-demand", "tests/test_sql_aggregate_demand.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-math-composition", "tests/test_sql_math_composition.sig", &.{importEntry("sql", "src/core/sql.sig"),importEntry("math", "src/core/math.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-named-windows", "tests/test_sql_named_windows.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-datetime-format", "tests/test_datetime_format.sig", &.{importEntry("sql_parts", "src/core/sql_parts.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-dimension-distinct", "tests/test_sql_dimension_distinct.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-projected-filter", "tests/test_sql_projected_filter.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-projected-cache", "tests/test_sql_projected_cache.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-work-control", "tests/test_sql_work_control.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-integer-topk", "tests/test_sql_integer_topk.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-layout-order", "tests/test_sql_layout_order.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-summary", "tests/test_sql_summary.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-dense-group", "tests/test_sql_dense_group.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-rollup", "tests/test_sql_rollup.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-grouping-rollup", "tests/test_sql_grouping_rollup.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-query-composition", "tests/test_sql_query_composition.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-ordered-probes", "tests/test_sql_ordered_probes.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-parameterized-lookup", "tests/test_sql_parameterized_lookup.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-pk-path", "tests/test_sql_pk_path.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-compact-scan", "tests/test_sql_compact_scan.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-narrow-scan", "tests/test_sql_narrow_scan.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-fact-summaries", "tests/test_sql_fact_summaries.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-wide-columns", "tests/test_sql_wide_columns.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-wide-log", "tests/test_sql_wide_log.sig", &.{ importEntry("sql", "src/core/sql.sig"), importEntry("page_region", "src/platform/page_region.sig") });
    _ = try addContract(ctx, test_sql, "contract-sql-detached-row-json", "tests/test_sql_detached_row_json.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-detached-catalog", "tests/test_sql_detached_catalog.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-radix-join", "tests/test_sql_radix_join.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-top-n", "tests/test_sql_top_n.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-scan-budget", "tests/test_sql_scan_budget.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-runtime-workspace", "tests/test_sql_runtime_workspace.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-runtime-schema", "tests/test_sql_runtime_schema.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-runtime-storage", "tests/test_sql_runtime_storage.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-bank-lean-growth", "tests/test_sql_bank_lean_growth.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-ddl-core", "tests/test_sql_ddl_core.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-schema-objects", "tests/test_sql_schema_objects.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-ddl-dml", "tests/test_sql_ddl_dml.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-ddl-alter", "tests/test_sql_ddl_alter.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-value-heap", "tests/test_sql_value_heap.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-jsonpath-long", "tests/test_sql_jsonpath_long.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-ddl-compat", "tests/test_sql_ddl_compat.sig", &.{importEntry("sql", "src/core/sql.sig")});
    // Regression round 2 (viewsdml lane): SELECT INTO, PREPARE, rules, cursors.
    _ = try addContract(ctx, test_sql, "contract-sql-viewsdml", "tests/test_sql_viewsdml.sig", &.{importEntry("sql", "src/core/sql.sig")});
    // B11 wave 6 (collations lane): CREATE / ALTER / DROP COLLATION, COLLATE
    // and collation derivation, checked against native PostgreSQL 18.7.
    _ = try addContract(ctx, test_sql, "contract-sql-collations", "tests/test_sql_collations.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-index-external", "tests/test_sql_index_external.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-btree", "tests/test_sql_btree.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-planner", "tests/test_sql_planner.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-explain-plans", "tests/test_sql_explain_plans.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-routines", "tests/test_sql_routines.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-routines-sig", "tests/test_sql_routines_sig.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-nested-stmts", "tests/test_sql_nested_stmts.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-routines-trig", "tests/test_sql_routines_trig.sig", &.{importEntry("sql", "src/core/sql.sig")});
    // Round 10 regress lane: PostgreSQL's regression-library functions as
    // test-only pure-Sig helpers (Config.regress_helpers).
    _ = try addContract(ctx, test_sql, "contract-sql-regress-helpers", "tests/test_sql_regress_helpers.sig", &.{importEntry("sql", "src/core/sql.sig")});
    // Functions the embedding program defines (docs/SQL_HOST_FUNCTIONS.md).
    _ = try addContract(ctx, test_sql, "contract-sql-host-functions", "tests/test_sql_host_functions.sig", &.{importEntry("sql", "src/core/sql.sig")});
    // WITH under PostgreSQL's and SQLite's rules (docs/sql.md "SQLite
    // semantics"), and host functions in SQLite's statement shapes.
    _ = try addContract(ctx, test_sql, "contract-sql-cte", "tests/test_sql_cte.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-appfunc", "tests/test_sql_appfunc.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-conflict", "tests/test_sql_conflict.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-json-agg", "tests/test_sql_json_agg.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-catalog-security", "tests/test_sql_catalog_security.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-row-security", "tests/test_sql_row_security.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-text", "tests/test_sql_text.sig", &.{importEntry("sql", "src/core/sql.sig"), importEntry("pg_types", "src/db/pg_types.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-fulltext", "tests/test_sql_fulltext.sig", &.{importEntry("fulltext", "src/core/sql/fulltext.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-text-json", "tests/test_sql_text_json.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-text-json-time", "tests/test_sql_text_json_time.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try ctx.addModule("packed_integer", "src/core/packed_integer.sig");
    const test_packed = try ctx.addStep("test-packed-integer", "Execute immutable packed integer column contracts", &noopStep);
    try ctx.addDependency(test_all, test_packed);
    _ = try addContract(ctx, test_packed, "contract-packed-integer", "tests/test_packed_integer.sig", &.{importEntry("packed_integer", "src/core/packed_integer.sig")});
    _ = try ctx.addModule("database_registry", "src/db/database_registry.sig");
    const pg_module = try ctx.addModule("postgres", "src/db/postgres.sig");
    try wire(ctx, pg_module, "scram", "src/db/scram.sig");
    try wire(ctx, pg_module, "sql", "src/core/sql.sig");
    const mysql_module = try ctx.addModule("mysql", "src/db/mysql.sig");
    try wire(ctx, mysql_module, "scram", "src/db/scram.sig");
    const tds_module = try ctx.addModule("tds", "src/db/tds.sig");
    try wire(ctx, tds_module, "scram", "src/db/scram.sig");
    _ = try ctx.addModule("tcp_server", "src/platform/tcp_server.sig");
    _ = try ctx.addModule("pg_client", "src/db/pg_client.sig");
    const test_pg_client = try ctx.addStep("test-pg-client", "Execute the PostgreSQL frontend contract against a scripted backend", &noopStep);
    try ctx.addDependency(test_all, test_pg_client);
    _ = try addContract(ctx, test_pg_client, "contract-pg-client", "tests/test_pg_client.sig", &.{importEntry("pg_client", "src/db/pg_client.sig")});
    _ = try ctx.addCompileStep(.{
        .source_path = "tools/tcp_loopback_probe.sig",
        .output_name = "tcp-loopback-probe",
        .cache_dir = ctx.cache_dir[0..ctx.cache_dir_len],
        .optimize = ctx.optimize,
        .target = null,
        .imports = &.{importEntry("tcp_loopback", "src/platform/tcp_loopback_linux.sig")},
        .compiler_path = "",
    });
    // Explicit opt-in: this fixture touches about 1.2 GB and checks 100M values
    // twice. Do not silently add its resource cost to the ordinary test graph.
    const test_packed_large = try ctx.addStep("test-packed-integer-100m", "Qualify 100M real packed values, with and without NULLs", &noopStep);
    _ = try addContract(ctx, test_packed_large, "contract-packed-integer-100m", "tests/test_packed_integer_100m.sig", &.{importEntry("packed_integer", "src/core/packed_integer.sig"), importEntry("page_region", "src/platform/page_region.sig")});
    // B12 wave 7 (safety lane): stack depth, replayable values, single
    // evaluation, sequence CACHE and the audit's wrong-result findings.
    _ = try addContract(ctx, test_sql, "contract-sql-safety", "tests/test_sql_safety.sig", &.{ importEntry("sql", "src/core/sql.sig"), importEntry("worker_thread", "src/platform/worker_thread.sig"), importEntry("pg_types", "src/db/pg_types.sig") });
    _ = try ctx.addModule("resource_budget", "src/core/resource_budget.sig");
    const test_resources = try ctx.addStep("test-resource-budget", "Execute machine-budget arithmetic and owned grant contracts", &noopStep);
    try ctx.addDependency(test_all, test_resources);
    _ = try addContract(ctx, test_resources, "contract-resource-budget", "tests/test_resource_budget.sig", &.{
        importEntry("resource_budget", "src/core/resource_budget.sig"), importEntry("worker_thread", "src/platform/worker_thread.sig") });
    const test_workers = try ctx.addStep("test-workers", "Execute native joined worker and synchronization contracts", &noopStep);
    try ctx.addDependency(test_all, test_workers);
    _ = try addContract(ctx, test_workers, "contract-worker-thread", "tests/test_worker_thread.sig", &.{importEntry("worker_thread", "src/platform/worker_thread.sig")});
    _ = try addContract(ctx, test_workers, "contract-rwlock", "tests/test_rwlock.sig", &.{importEntry("worker_thread", "src/platform/worker_thread.sig")});
    _ = try addContract(ctx, test_workers, "contract-reader-slots", "tests/test_reader_slots.sig", &.{importEntry("worker_thread", "src/platform/worker_thread.sig")});
    const lane_pool_module = try ctx.addModule("lane_pool", "src/platform/lane_pool.sig");
    try ctx.addImport(lane_pool_module, "worker_thread", "src/platform/worker_thread.sig");
    _ = try addContract(ctx, test_workers, "contract-lane-pool", "tests/test_lane_pool.sig", &.{
        importEntry("lane_pool", "src/platform/lane_pool.sig"), importEntry("worker_thread", "src/platform/worker_thread.sig") });
    const test_parallel=try ctx.addStep("test-parallel-read","Execute independent SQL read contexts over shared storage",&noopStep);
    try ctx.addDependency(test_all,test_parallel);
    _=try addContract(ctx,test_parallel,"contract-parallel-read","tests/test_sql_parallel_read.sig",&.{
        importEntry("sql","src/core/sql.sig"),importEntry("worker_thread","src/platform/worker_thread.sig"),importEntry("db_store","src/db/store.sig")});
    _ = try addContract(ctx, test_parallel, "contract-sql-scan-lanes", "tests/test_sql_scan_lanes.sig", &.{
        importEntry("sql", "src/core/sql.sig"), importEntry("lane_pool", "src/platform/lane_pool.sig"), importEntry("worker_thread", "src/platform/worker_thread.sig") });
    _ = try addContract(ctx, test_parallel, "contract-sql-parallel-scan", "tests/test_sql_parallel_scan.sig", &.{
        importEntry("sql", "src/core/sql.sig"), importEntry("lane_pool", "src/platform/lane_pool.sig"), importEntry("worker_thread", "src/platform/worker_thread.sig") });
    _ = try addContract(ctx, test_parallel, "contract-sql-filtered-dimensions", "tests/test_sql_filtered_dimensions.sig", &.{
        importEntry("sql", "src/core/sql.sig"), importEntry("lane_pool", "src/platform/lane_pool.sig"), importEntry("worker_thread", "src/platform/worker_thread.sig") });
    _ = try addContract(ctx, test_parallel, "contract-sql-star-groups", "tests/test_sql_star_groups.sig", &.{
        importEntry("sql", "src/core/sql.sig"), importEntry("lane_pool", "src/platform/lane_pool.sig"), importEntry("worker_thread", "src/platform/worker_thread.sig") });
    // Integration (bench/integration): the planner lane's stored-order filter
    // scan keeps its order when the scan lane splits it across lanes.
    _ = try addContract(ctx, test_parallel, "contract-sql-integration-order", "tests/test_sql_integration_order.sig", &.{
        importEntry("sql", "src/core/sql.sig"), importEntry("lane_pool", "src/platform/lane_pool.sig"), importEntry("worker_thread", "src/platform/worker_thread.sig") });
    _ = try addContract(ctx, test_parallel, "contract-sql-read-messages", "tests/test_sql_read_messages.sig", &.{
        importEntry("sql", "src/core/sql.sig"), importEntry("db_store", "src/db/store.sig"),
    });
    _ = try addContract(ctx, test_parallel, "contract-detached-temporal-zone", "tests/test_sql_detached_temporal_zone.sig", &.{
        importEntry("sql", "src/core/sql.sig"),
    });
    const test_db = try ctx.addStep("test-db", "Execute database wire, transaction and TCP contracts", &noopStep);
    try ctx.addDependency(test_all, test_db);
    _ = try addContract(ctx, test_db, "contract-db-registry", "tests/test_db_registry.sig", &.{
        importEntry("sql", "src/core/sql.sig"), importEntry("database_registry", "src/db/database_registry.sig"),
    });
    _ = try addContract(ctx, test_db, "contract-pg-settings", "tests/test_db_pg_settings.sig", &.{
        importEntry("sql", "src/core/sql.sig"), importEntry("db_store", "src/db/store.sig"),
    });
    _ = try addContract(ctx, test_db, "contract-snapshot-envelope", "tests/test_snapshot_envelope.sig", &.{
        importEntry("db_file", "src/platform/db_file.sig"), importEntry("snapshot_envelope", "src/db/snapshot_envelope.sig"),
    });
    _ = try addContract(ctx, test_db, "contract-native-store-checkpoint", "tests/test_native_store_checkpoint.sig", &.{
        importEntry("db_file", "src/platform/db_file.sig"), importEntry("durable_log", "src/db/durable_log.sig"),
        importEntry("snapshot_envelope", "src/db/snapshot_envelope.sig"), importEntry("sql", "src/core/sql.sig"),
        importEntry("db_store", "src/db/store.sig"), importEntry("checkpoint_manifest", "src/db/checkpoint_manifest.sig"),
    });
    if (builtin.os.tag == .linux) {
        _ = try addContract(ctx, test_db, "contract-tcp-completion", "tests/test_tcp_completion.sig", &.{
            importEntry("tcp_server", "src/platform/tcp_server.sig"), importEntry("tcp_completion", "src/platform/tcp_completion.sig"),
        });
    }
    // Service lifecycle: shutdown signals, Windows service control, systemd
    // readiness, and the bounded TCP client a health probe connects with.
    _ = try ctx.addModule("process_lifecycle", "src/platform/process_lifecycle.sig");
    const tcp_client_module = try ctx.addModule("tcp_client", "src/platform/tcp_client.sig");
    try ctx.addImport(tcp_client_module, "tcp_server", "src/platform/tcp_server.sig");
    _ = try addContract(ctx, test_db, "contract-process-lifecycle", "tests/test_process_lifecycle.sig", &.{
        importEntry("process_lifecycle", "src/platform/process_lifecycle.sig"), importEntry("tcp_server", "src/platform/tcp_server.sig"),
        importEntry("tcp_client", "src/platform/tcp_client.sig"),
    });
    _ = try ctx.addModule("wall_clock", "src/platform/wall_clock.sig");
    inline for (.{ "postgres", "mysql", "tds", "db_store", "tcp_server", "scram", "durable_log", "db_file", "entropy", "db_stream", "pg_stream", "wall_clock", "pg_copy", "pg_explain", "page_region" }) |name| {
        _ = try addContract(ctx, test_db, "contract-" ++ name, "tests/test_" ++ name ++ ".sig", &.{
            importEntry("sql", "src/core/sql.sig"),                   importEntry("db_store", "src/db/store.sig"),
            importEntry("scram", "src/db/scram.sig"),                 importEntry("durable_log", "src/db/durable_log.sig"),
            importEntry("db_file", "src/platform/db_file.sig"),       importEntry("entropy", "src/platform/entropy.sig"),
            importEntry("stream_server", "src/db/stream_server.sig"), importEntry("postgres", "src/db/postgres.sig"),
            importEntry("mysql", "src/db/mysql.sig"),                 importEntry("tds", "src/db/tds.sig"),
            importEntry("tcp_server", "src/platform/tcp_server.sig"), importEntry("wall_clock", "src/platform/wall_clock.sig"),
            importEntry("page_region", "src/platform/page_region.sig"),
        });
    }
    // Server lane (B12 wave 7): group commit, row-lock capacity, detached
    // session-function routing, gate yield and durable-log torn tails.
    _ = try addContract(ctx, test_db, "contract-sql-server", "tests/test_sql_server.sig", &.{
        importEntry("sql", "src/core/sql.sig"), importEntry("db_store", "src/db/store.sig"),
        importEntry("durable_log", "src/db/durable_log.sig"), importEntry("worker_thread", "src/platform/worker_thread.sig"),
    });
    _ = try addContract(ctx, test_sql, "contract-sql-tx-session", "tests/test_sql_tx_session.sig", &.{
        importEntry("sql", "src/core/sql.sig"),       importEntry("db_store", "src/db/store.sig"),
        importEntry("postgres", "src/db/postgres.sig"), importEntry("scram", "src/db/scram.sig"),
    });
    // B11 wave 5 proc-tx lane: COMMIT / ROLLBACK inside procedures and DO
    // blocks, SEARCH / CYCLE values (docs/SQL_PROC_TX.md).
    _ = try addContract(ctx, test_sql, "contract-sql-proc-tx", "tests/test_sql_proc_tx.sig", &.{
        importEntry("sql", "src/core/sql.sig"),       importEntry("db_store", "src/db/store.sig"),
        importEntry("postgres", "src/db/postgres.sig"), importEntry("scram", "src/db/scram.sig"),
    });
    // B11 wave 5 dml-temp lane: DML subqueries, query shapes, cursors,
    // AND CHAIN and WITH CHECK OPTION (docs/SQL_DML_TEMP.md).
    _ = try addContract(ctx, test_sql, "contract-sql-dml-temp", "tests/test_sql_dml_temp.sig", &.{
        importEntry("sql", "src/core/sql.sig"),       importEntry("db_store", "src/db/store.sig"),
        importEntry("postgres", "src/db/postgres.sig"), importEntry("scram", "src/db/scram.sig"),
    });
    // B11 wave 5 temp lane: temporary relations (F531) and DML gaps
    // (docs/SQL_TEMP.md).
    _ = try addContract(ctx, test_sql, "contract-sql-temp", "tests/test_sql_temp.sig", &.{
        importEntry("sql", "src/core/sql.sig"),       importEntry("db_store", "src/db/store.sig"),
        importEntry("postgres", "src/db/postgres.sig"), importEntry("scram", "src/db/scram.sig"),
    });
    _ = try addContract(ctx, test_db, "contract-pg-domain", "tests/test_pg_domain.sig", &.{
        importEntry("sql", "src/core/sql.sig"), importEntry("db_store", "src/db/store.sig"),
        importEntry("postgres", "src/db/postgres.sig"), importEntry("scram", "src/db/scram.sig"),
    });
    _ = try addContract(ctx, test_db, "contract-pg-enum", "tests/test_pg_enum.sig", &.{
        importEntry("sql", "src/core/sql.sig"), importEntry("db_store", "src/db/store.sig"),
        importEntry("postgres", "src/db/postgres.sig"), importEntry("scram", "src/db/scram.sig"),
    });
    _ = try addContract(ctx, test_sql, "contract-sql-composite-catalog", "tests/test_sql_composite_catalog.sig", &.{importEntry("sql", "src/core/sql.sig")});
    // B11 wave 6 domains lane: domains, enums and arrays of them as column types.
    _ = try addContract(ctx, test_db, "contract-sql-domains", "tests/test_sql_domains.sig", &.{
        importEntry("sql", "src/core/sql.sig"), importEntry("db_store", "src/db/store.sig"),
        importEntry("postgres", "src/db/postgres.sig"), importEntry("scram", "src/db/scram.sig"),
    });
    // B11 wave 6 domain-routines lane: domain and enum types in routine
    // signatures and PL/pgSQL (S211).
    _ = try addContract(ctx, test_db, "contract-sql-domain-routines", "tests/test_sql_domain_routines.sig", &.{
        importEntry("sql", "src/core/sql.sig"), importEntry("db_store", "src/db/store.sig"),
        importEntry("postgres", "src/db/postgres.sig"), importEntry("scram", "src/db/scram.sig"),
    });
    // B11 wave 5 composite lane: composite values, user casts, ProjectSet.
    _ = try addContract(ctx, test_sql, "contract-sql-composite", "tests/test_sql_composite.sig", &.{importEntry("sql", "src/core/sql.sig")});
    // B11 wave 6 records lane: table row types, nested records, arrays of
    // composite values, record operators, ALTER TYPE on composites.
    _ = try addContract(ctx, test_sql, "contract-sql-records", "tests/test_sql_records.sig", &.{importEntry("sql", "src/core/sql.sig")});
    // Privileges lane (B11 wave 5): programs recorded from native PostgreSQL 18.7.
    _ = try addContract(ctx, test_sql, "contract-sql-privileges", "tests/test_sql_privileges.sig", &.{
        importEntry("sql", "src/core/sql.sig"),       importEntry("db_store", "src/db/store.sig"),
        importEntry("postgres", "src/db/postgres.sig"), importEntry("scram", "src/db/scram.sig"),
    });
    // Roles and authentication (RamSQL 0.5.0): passwords, VALID UNTIL,
    // ALTER ROLE SET, pg_user / pg_shadow / pg_group, inquiry functions,
    // the login API.
    _ = try addContract(ctx, test_sql, "contract-sql-roles-auth", "tests/test_sql_roles_auth.sig", &.{
        importEntry("sql", "src/core/sql.sig"),       importEntry("db_store", "src/db/store.sig"),
        importEntry("postgres", "src/db/postgres.sig"), importEntry("scram", "src/db/scram.sig"),
    });
    // Messages lane (B11 wave 6): ErrorResponse / NoticeResponse fields
    // recorded from native PostgreSQL 18.7, checked as wire bytes.
    _ = try addContract(ctx, test_sql, "contract-sql-messages", "tests/test_sql_messages.sig", &.{
        importEntry("sql", "src/core/sql.sig"),       importEntry("db_store", "src/db/store.sig"),
        importEntry("postgres", "src/db/postgres.sig"), importEntry("scram", "src/db/scram.sig"),
    });
    // Generated SQL-standard feature probes (tests/sql_conformance/generate_feature_contract.py):
    // fails only when a probe the committed scoreboard records as passing regresses.
    // information_schema and CURRENT_CATALOG / CURRENT_SCHEMA (B11 wave 5,
    // catalog lane): native PostgreSQL 18.7 recordings plus snapshots, replay
    // and capacity.
    _ = try addContract(ctx, test_sql, "contract-sql-catalog-views", "tests/test_sql_catalog_views.sig", &.{
        importEntry("sql", "src/core/sql.sig"),       importEntry("db_store", "src/db/store.sig"),
        importEntry("postgres", "src/db/postgres.sig"), importEntry("scram", "src/db/scram.sig"),
    });
    // Client introspection and ruleutils-faithful deparse (B11 wave 6,
    // catalog lane): native PostgreSQL 18.7 recordings of the deparse
    // functions, index catalogs and real drivers' catalog queries.
    _ = try addContract(ctx, test_sql, "contract-sql-introspection", "tests/test_sql_introspection.sig", &.{
        importEntry("sql", "src/core/sql.sig"),       importEntry("db_store", "src/db/store.sig"),
        importEntry("postgres", "src/db/postgres.sig"), importEntry("scram", "src/db/scram.sig"),
    });
    // B11 wave 6 routines lane: PL/pgSQL cursors and loops, routine
    // leftovers, rules and views (docs/SQL_ROUTINES.md, "Wave 6").
    _ = try addContract(ctx, test_sql, "contract-sql-plpgsql", "tests/test_sql_plpgsql.sig", &.{
        importEntry("sql", "src/core/sql.sig"),       importEntry("db_store", "src/db/store.sig"),
        importEntry("postgres", "src/db/postgres.sig"), importEntry("scram", "src/db/scram.sig"),
    });
    // B12 wave 7 wire lane: drivers and poolers over the PostgreSQL wire.
    _ = try addContract(ctx, test_sql, "contract-sql-wire", "tests/test_sql_wire.sig", &.{
        importEntry("sql", "src/core/sql.sig"),       importEntry("db_store", "src/db/store.sig"),
        importEntry("postgres", "src/db/postgres.sig"), importEntry("scram", "src/db/scram.sig"),
    });
    // pg_get_sequence_data (PostgreSQL 18; pg_dump 18's sequence query) and
    // client_encoding's unsupported-conversion error, against native 18.7.
    _ = try addContract(ctx, test_sql, "contract-sql-sequence-data", "tests/test_sql_sequence_data.sig", &.{
        importEntry("sql", "src/core/sql.sig"),       importEntry("db_store", "src/db/store.sig"),
        importEntry("postgres", "src/db/postgres.sig"), importEntry("scram", "src/db/scram.sig"),
    });
    _ = try addContract(ctx, test_sql, "contract-sql-features", "tests/test_sql_features.sig", &.{
        importEntry("sql", "src/core/sql.sig"),       importEntry("db_store", "src/db/store.sig"),
        importEntry("postgres", "src/db/postgres.sig"), importEntry("scram", "src/db/scram.sig"),
    });
    // B12 wave 7 executor lane: hash joins, hashed IN, subquery memos and
    // index lists equal the nested loop and native PostgreSQL 18.7.
    _ = try addContract(ctx, test_sql, "contract-sql-executor", "tests/test_sql_executor.sig", &.{importEntry("sql", "src/core/sql.sig")});
    // Planner lane: decorrelated and key-memoized correlated blocks equal
    // the written form and native PostgreSQL 16, and cost near-linear work.
    _ = try addContract(ctx, test_sql, "contract-sql-decorrelate", "tests/test_sql_decorrelate.sig", &.{importEntry("sql", "src/core/sql.sig")});
    // Planner lane: equivalent spellings of one query return the same rows
    // for the same work on the same access path, at two table sizes.
    _ = try addContract(ctx, test_sql, "contract-sql-equivalent-forms", "tests/test_sql_equivalent_forms.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-limits", "tests/test_sql_limits.sig", &.{importEntry("sql", "src/core/sql.sig")});
    _ = try addContract(ctx, test_sql, "contract-sql-chains", "tests/test_sql_chains.sig", &.{importEntry("sql", "src/core/sql.sig")});
    // Planner lane: the in-process cost probe (work units and time per
    // query shape at two table sizes); not part of `test`.
    _ = try ctx.addCompileStep(.{
        .source_path = "tools/sql_planner_bench.sig",
        .output_name = "sql-planner-bench",
        .cache_dir = ctx.cache_dir[0..ctx.cache_dir_len],
        .optimize = ctx.optimize,
        .target = null,
        .compiler_path = "",
        .imports = &.{ importEntry("sql", "src/core/sql.sig"), importEntry("page_region", "src/platform/page_region.sig") },
    });
    // ORDER BY sort probe: merge sort vs pgSort vs abbreviated keys over
    // every input shape (exact-order check included); not part of `test`.
    _ = try ctx.addCompileStep(.{
        .source_path = "tools/sort_bench.sig",
        .output_name = "sort-bench",
        .cache_dir = ctx.cache_dir[0..ctx.cache_dir_len],
        .optimize = ctx.optimize,
        .target = null,
        .compiler_path = "",
        .imports = &.{ importEntry("sql", "src/core/sql.sig"), importEntry("page_region", "src/platform/page_region.sig") },
    });
    // Join probe: ordinary join shapes, work units and time per query; the
    // same source builds against older checkouts for comparisons.
    _ = try ctx.addCompileStep(.{
        .source_path = "tools/join_bench.sig",
        .output_name = "join-bench",
        .cache_dir = ctx.cache_dir[0..ctx.cache_dir_len],
        .optimize = ctx.optimize,
        .target = null,
        .compiler_path = "",
        .imports = &.{ importEntry("sql", "src/core/sql.sig"), importEntry("page_region", "src/platform/page_region.sig") },
    });
    // MIN/MAX through an ordered index under a WHERE against ordinary
    // aggregates (median times, fingerprints); not part of `test`.
    _ = try ctx.addCompileStep(.{
        .source_path = "tools/sql_minmax_bench.sig",
        .output_name = "sql-minmax-bench",
        .cache_dir = ctx.cache_dir[0..ctx.cache_dir_len],
        .optimize = ctx.optimize,
        .target = null,
        .compiler_path = "",
        .imports = &.{ importEntry("sql", "src/core/sql.sig"), importEntry("page_region", "src/platform/page_region.sig") },
    });
    // MIN/MAX through an ordered index equals the full aggregate pass.
    _ = try addContract(ctx, test_sql, "contract-sql-minmax-index", "tests/test_sql_minmax_index.sig", &.{importEntry("sql", "src/core/sql.sig")});
    // B12 wave 7: in-place default initialisation (src/core/mem_init.sig)
    // equals `.{}` for the database, store, read context and sessions.
    _ = try addContract(ctx, test_sql, "contract-init-in-place", "tests/test_init_in_place.sig", &.{
        importEntry("sql", "src/core/sql.sig"),       importEntry("db_store", "src/db/store.sig"),
        importEntry("postgres", "src/db/postgres.sig"), importEntry("scram", "src/db/scram.sig"),
        importEntry("mysql", "src/db/mysql.sig"),     importEntry("tds", "src/db/tds.sig"),
    });
    _ = try ctx.addModule("resource_observation", "src/core/resource_observation.sig");
    const machine_resources=try ctx.addModule("machine_resources", "src/platform/machine_resources.sig");
    try wire(ctx,machine_resources,"resource_observation","src/core/resource_observation.sig");
    try wire(ctx,machine_resources,"resource_budget","src/core/resource_budget.sig");
    const budgeted_region=try ctx.addModule("budgeted_region","src/platform/budgeted_region.sig");
    try wire(ctx,budgeted_region,"page_region","src/platform/page_region.sig");
    try wire(ctx,budgeted_region,"resource_budget","src/core/resource_budget.sig");
    const test_machine=try ctx.addStep("test-machine-resources","Execute native resource observation and constrained-scope contracts",&noopStep);
    try ctx.addDependency(test_all,test_machine);
    _=try addContract(ctx,test_machine,"contract-machine-resources","tests/test_machine_resources.sig",&.{
        importEntry("resource_observation","src/core/resource_observation.sig"),importEntry("resource_budget","src/core/resource_budget.sig"),
        importEntry("machine_resources","src/platform/machine_resources.sig")});
    _=try addContract(ctx,test_machine,"contract-budgeted-region","tests/test_budgeted_region.sig",&.{
        importEntry("resource_budget","src/core/resource_budget.sig"),importEntry("page_region","src/platform/page_region.sig"),
        importEntry("budgeted_region","src/platform/budgeted_region.sig")});
    _ = try ctx.addModule("solana_le", "src/solana/le.sig");
    _ = try ctx.addModule("solana_base58", "src/solana/base58.sig");
    _ = try ctx.addModule("solana_client","src/solana/client.sig");
    _ = try ctx.addModule("solana_rpc_json","src/solana/rpc_json.sig");
    const solana_rpc = try ctx.addModule("solana_rpc","src/solana/rpc.sig");
    try wire(ctx,solana_rpc,"solana_rpc_json","src/solana/rpc_json.sig");
    try wire(ctx,solana_rpc,"solana_base58","src/solana/base58.sig");
    _ = try ctx.addModule("solana_program_error", "src/solana/program_error.sig");
    const solana_input = try ctx.addModule("solana_entrypoint_input","src/solana/entrypoint_input.sig");
    try wire(ctx,solana_input,"solana_le","src/solana/le.sig");
    _ = try ctx.addModule("solana_syscalls","src/platform/solana/syscalls.sig");
    const solana_clock = try ctx.addModule("solana_clock","src/platform/solana/clock.sig");
    try wire(ctx,solana_clock,"solana_syscalls","src/platform/solana/syscalls.sig");
    try wire(ctx,solana_clock,"solana_base58","src/solana/base58.sig");
    const solana_cpi = try ctx.addModule("solana_cpi","src/platform/solana/cpi.sig");
    try wire(ctx,solana_cpi,"solana_syscalls","src/platform/solana/syscalls.sig");
    try wire(ctx,solana_cpi,"solana_entrypoint_input","src/solana/entrypoint_input.sig");
    const solana_rent = try ctx.addModule("solana_rent","src/platform/solana/rent.sig");
    try wire(ctx,solana_rent,"solana_syscalls","src/platform/solana/syscalls.sig");
    try wire(ctx,solana_rent,"solana_base58","src/solana/base58.sig");
    try wire(ctx,solana_rent,"solana_le","src/solana/le.sig");
    const solana_system = try ctx.addModule("solana_system_account","src/platform/solana/system_account.sig");
    try wire(ctx,solana_system,"solana_cpi","src/platform/solana/cpi.sig");
    try wire(ctx,solana_system,"solana_le","src/solana/le.sig");
    try wire(ctx,solana_system,"solana_entrypoint_input","src/solana/entrypoint_input.sig");
    try wire(ctx,solana_system,"solana_program_error","src/solana/program_error.sig");
    const solana_entrypoint = try ctx.addModule("solana_entrypoint","src/platform/solana/entrypoint.sig");
    try wire(ctx,solana_entrypoint,"solana_entrypoint_input","src/solana/entrypoint_input.sig");
    try wire(ctx,solana_entrypoint,"solana_le","src/solana/le.sig");
    try wire(ctx,solana_entrypoint,"solana_program_error","src/solana/program_error.sig");
    try wire(ctx,solana_entrypoint,"solana_clock","src/platform/solana/clock.sig");
    const test_solana = try ctx.addStep("test-solana", "Execute allocator-free Solana ABI contracts", &noopStep);
    try ctx.addDependency(test_all,test_solana);
    _ = try addContract(ctx,test_solana,"contract-solana-client","tests/test_solana_client.sig",&.{
        importEntry("solana_client","src/solana/client.sig"),
        importEntry("solana_rpc_json","src/solana/rpc_json.sig"),
        importEntry("solana_rpc","src/solana/rpc.sig"),
        importEntry("solana_base58","src/solana/base58.sig"),
    });
    _ = try addContract(ctx,test_solana,"contract-solana-cpi","tests/test_solana_cpi.sig",&.{
        importEntry("solana_cpi","src/platform/solana/cpi.sig"),
        importEntry("solana_rent","src/platform/solana/rent.sig"),
        importEntry("solana_system_account","src/platform/solana/system_account.sig"),
        importEntry("solana_syscalls","src/platform/solana/syscalls.sig"),
        importEntry("solana_entrypoint_input","src/solana/entrypoint_input.sig"),
        importEntry("solana_le","src/solana/le.sig"),
        importEntry("solana_program_error","src/solana/program_error.sig"),
    });
    _ = try addContract(ctx,test_solana,"contract-solana-runtime","tests/test_solana_runtime.sig",&.{
        importEntry("solana_syscalls","src/platform/solana/syscalls.sig"),
        importEntry("solana_clock","src/platform/solana/clock.sig"),
        importEntry("solana_entrypoint","src/platform/solana/entrypoint.sig"),
        importEntry("solana_entrypoint_input","src/solana/entrypoint_input.sig"),
        importEntry("solana_le","src/solana/le.sig"),
        importEntry("solana_base58","src/solana/base58.sig"),
        importEntry("solana_program_error","src/solana/program_error.sig"),
    });
    _ = try ctx.addModule("ledger_world", "src/game/ledger_world.sig");
    const action_wire = try ctx.addModule("action_wire", "src/game/action_wire.sig");
    try wire(ctx, action_wire, "ledger_world", "src/game/ledger_world.sig");
    const state_wire = try ctx.addModule("state_wire", "src/game/state_wire.sig");
    try wire(ctx, state_wire, "ledger_world", "src/game/ledger_world.sig");
    _ = try ctx.addModule("action_funding", "src/game/action_funding.sig");
    const game_token = try ctx.addModule("game_token", "src/game/game_token.sig");
    try wire(ctx, game_token, "ledger_world", "src/game/ledger_world.sig");
    try wire(ctx, game_token, "solana_le", "src/solana/le.sig");
    const mesh_wire = try ctx.addModule("mesh_wire", "src/game/mesh_wire.sig");
    try wire(ctx, mesh_wire, "ledger_world", "src/game/ledger_world.sig");
    try wire(ctx, mesh_wire, "action_wire", "src/game/action_wire.sig");
    try wire(ctx, mesh_wire, "solana_le", "src/solana/le.sig");
    const checkpoint_core = try ctx.addModule("checkpoint_core", "src/game/checkpoint_core.sig");
    try wire(ctx, checkpoint_core, "ledger_world", "src/game/ledger_world.sig");
    _ = try ctx.addModule("receipt_verifier", "src/game/receipt_verifier.sig");
    _ = try ctx.addModule("scene3d", "src/game/scene3d.sig");
    _ = try ctx.addModule("bitmap_font", "src/core/bitmap_font.sig");
    _ = try ctx.addModule("android_native", "src/platform/android/native_activity.sig");
    _ = try ctx.addModule("gles1", "src/platform/gles1.sig");
    const test_game = try ctx.addStep("test-game", "Execute deterministic ledger RPG and funding contracts", &noopStep);
    try ctx.addDependency(test_all, test_game);
    _ = try addContract(ctx, test_game, "contract-ledger-game", "tests/test_ledger_game.sig", &.{
        importEntry("ledger_world", "src/game/ledger_world.sig"),
        importEntry("action_wire", "src/game/action_wire.sig"),
        importEntry("action_funding", "src/game/action_funding.sig"),
        importEntry("scene3d", "src/game/scene3d.sig"),
        importEntry("state_wire", "src/game/state_wire.sig"),
    });
    _ = try addContract(ctx, test_game, "contract-game-token", "tests/test_game_token.sig", &.{
        importEntry("ledger_world", "src/game/ledger_world.sig"),
        importEntry("solana_le", "src/solana/le.sig"),
        importEntry("game_token", "src/game/game_token.sig"),
    });
    _ = try addContract(ctx, test_game, "contract-mesh-wire", "tests/test_mesh_wire.sig", &.{
        importEntry("ledger_world", "src/game/ledger_world.sig"),
        importEntry("action_wire", "src/game/action_wire.sig"),
        importEntry("solana_le", "src/solana/le.sig"),
        importEntry("mesh_wire", "src/game/mesh_wire.sig"),
    });
    _ = try addContract(ctx, test_game, "contract-checkpoint-core", "tests/test_checkpoint_core.sig", &.{
        importEntry("ledger_world", "src/game/ledger_world.sig"),
        importEntry("action_wire", "src/game/action_wire.sig"),
        importEntry("checkpoint_core", "src/game/checkpoint_core.sig"),
    });
    _ = try addContract(ctx, test_game, "contract-receipt-verifier", "tests/test_receipt_verifier.sig", &.{
        importEntry("receipt_verifier", "src/game/receipt_verifier.sig"),
    });
    _ = try ctx.addModule("sig_math", "src/core/sig_math.sig");
    const synth_voice = try ctx.addModule("synth_voice", "src/core/synth_voice.sig");
    try wire(ctx, synth_voice, "math", "src/core/math.sig");
    try wire(ctx, synth_voice, "sig_math", "src/core/sig_math.sig");
    _ = try ctx.addModule("sig_mem", "src/core/sig_mem.sig");
    _ = try ctx.addModule("sig_testing", "src/core/sig_testing.sig");
    const sig_text = try ctx.addModule("sig_text", "src/core/sig_text.sig");
    try wire(ctx, sig_text, "sig_mem", "src/core/sig_mem.sig");
    const safetensors = try ctx.addModule("safetensors", "src/core/safetensors.sig");
    try wire(ctx, safetensors, "sig_text", "src/core/sig_text.sig");
    _ = try ctx.addModule("asr_mel", "src/asr/mel.sig");
    const asr = try ctx.addModule("asr", "src/asr/root.sig");
    try wire(ctx, asr, "safetensors", "src/core/safetensors.sig");
    try wire(ctx, asr, "asr_mel", "src/asr/mel.sig");
    const test_asr = try ctx.addStep("test-asr", "Execute native ASR format and numerical contracts", &noopStep);
    try ctx.addDependency(test_all, test_asr);
    _ = try addContract(ctx, test_asr, "contract-safetensors", "tests/test_safetensors.sig", &.{importEntry("safetensors", "src/core/safetensors.sig")});
    _ = try addContract(ctx, test_asr, "contract-asr-mel", "tests/test_asr_mel.sig", &.{importEntry("asr_mel", "src/asr/mel.sig")});
    _ = try addContract(ctx, test_asr, "contract-asr-consumers", "tests/test_asr_frontend_consumers.sig", &.{importEntry("asr", "src/asr/root.sig")});
    // Moonshine Tiny Streaming on the CPU. The model contract needs the
    // published file (MOONSHINE_DIR) and says when it was skipped.
    const moonshine = try ctx.addModule("moonshine", "src/asr/moonshine/root.sig");
    try wire(ctx, moonshine, "safetensors", "src/core/safetensors.sig");
    _ = try addTest(ctx, test_asr, "test-moonshine", "src/asr/moonshine/root.sig", &.{importEntry("safetensors", "src/core/safetensors.sig")});
    _ = try addContract(ctx, test_asr, "contract-moonshine", "tests/test_moonshine.sig", &.{importEntry("moonshine", "src/asr/moonshine/root.sig")});
    _ = try addContract(ctx, test_asr, "contract-moonshine-model", "tests/test_moonshine_model.sig", &.{importEntry("moonshine", "src/asr/moonshine/root.sig")});

    inline for (.{ "ephemeral_scene", "now_voice_output", "device_control", "english_phonemes" }) |name| {
        const module = try ctx.addModule(name, "src/core/" ++ name ++ ".sig");
        try wire(ctx, module, "sig_mem", "src/core/sig_mem.sig");
        try wire(ctx, module, "sig_text", "src/core/sig_text.sig");
        try wire(ctx, module, "sig_testing", "src/core/sig_testing.sig");
    }
    const test_now = try ctx.addStep("test-now", "Execute bounded scene, voice, device and speech-text contracts", &noopStep);
    try ctx.addDependency(test_all, test_now);
    const scene_contract = try addContract(ctx, test_now, "contract-ephemeral-scene", "tests/test_ephemeral_scene.sig", &.{importEntry("ephemeral_scene", "src/core/ephemeral_scene.sig")});
    const negative = try ctx.addStep("prove-now-assertions", "contract-ephemeral-scene", &runContract);
    try ctx.addDependency(negative, scene_contract);
    try ctx.addDependency(test_now, negative);
    _ = try addContract(ctx, test_now, "contract-now-voice", "tests/test_now_voice_output.sig", &.{importEntry("now_voice_output", "src/core/now_voice_output.sig")});
    _ = try addContract(ctx, test_now, "contract-device-control", "tests/test_device_control.sig", &.{importEntry("device_control", "src/core/device_control.sig")});
    _ = try addContract(ctx, test_now, "contract-speech-text", "tests/test_speech_text.sig", &.{
        importEntry("english_phonemes", "src/core/english_phonemes.sig"),
        importEntry("sig_text", "src/core/sig_text.sig"),
        importEntry("sig_mem", "src/core/sig_mem.sig"),
    });
    const json = try ctx.addModule("json", "src/core/json.sig");
    try wire(ctx, json, "sig_mem", "src/core/sig_mem.sig");
    const sha256 = try ctx.addModule("sha256", "src/core/sha256.sig");
    try wire(ctx, sha256, "sig_mem", "src/core/sig_mem.sig");
    try wire(ctx, sha256, "sig_testing", "src/core/sig_testing.sig");
    const solana_pda = try ctx.addModule("solana_pda","src/solana/pda.sig");
    try wire(ctx,solana_pda,"sha256","src/core/sha256.sig");
    _ = try addContract(ctx,test_solana,"contract-solana-input","tests/test_solana_input.sig",&.{
        importEntry("solana_le","src/solana/le.sig"),
        importEntry("solana_entrypoint_input","src/solana/entrypoint_input.sig"),
        importEntry("solana_pda","src/solana/pda.sig"),
        importEntry("sha256","src/core/sha256.sig"),
        importEntry("sig_mem","src/core/sig_mem.sig"),
        importEntry("sig_testing","src/core/sig_testing.sig"),
    });
    var process_path: [sig_build.PATH_BUF_SIZE]u8 = undefined;
    const lib = ctx.sig_lib_dir[0..ctx.sig_lib_dir_len];
    const process_suffix = "/sig/process.sig";
    if (lib.len + process_suffix.len > process_path.len) return error.BufferTooSmall;
    @memcpy(process_path[0..lib.len], lib);
    @memcpy(process_path[lib.len..][0..process_suffix.len], process_suffix);
    const process_source = process_path[0 .. lib.len + process_suffix.len];
    _ = try ctx.addModule("sig_process", process_source);
    _ = try ctx.addCompileStep(.{
        .source_path = "tools/inspect_safetensors.sig",
        .output_name = "inspect-safetensors",
        .cache_dir = ctx.cache_dir[0..ctx.cache_dir_len],
        .optimize = ctx.optimize,
        .target = null,
        .compiler_path = "",
        .imports = &.{ importEntry("safetensors", "src/core/safetensors.sig"), importEntry("sha256", "src/core/sha256.sig"), importEntry("sig_process", process_source) },
    });
    _ = try ctx.addCompileStep(.{
        .source_path = "tools/moonshine_run.sig",
        .output_name = "moonshine-run",
        .cache_dir = ctx.cache_dir[0..ctx.cache_dir_len],
        .optimize = ctx.optimize,
        .target = null,
        .compiler_path = "",
        .imports = &.{
            importEntry("moonshine", "src/asr/moonshine/root.sig"),
            importEntry("worker_thread", "src/platform/worker_thread.sig"),
            importEntry("sig_process", process_source),
        },
    });

    const inflate = try ctx.addModule("inflate", "src/core/inflate.sig");
    try wire(ctx, inflate, "sig_mem", "src/core/sig_mem.sig");
    const opus = try ctx.addModule("opus", "src/core/opus.sig");
    try wire(ctx, opus, "sig_math", "src/core/sig_math.sig");
    try wire(ctx, opus, "sig_mem", "src/core/sig_mem.sig");
    try wire(ctx, opus, "sig_testing", "src/core/sig_testing.sig");

    // ── Apple LZFSE / LZVN codecs (Layer 0: pure computation) ──
    // compress.sig is the root; lzfse.sig imports lzvn.sig by relative path.
    _ = try ctx.addModule("compress", "src/compress/compress.sig");
    _ = try ctx.addModule("lzfse", "src/compress/lzfse.sig");
    _ = try ctx.addModule("lzvn", "src/compress/lzvn.sig");
    _ = try addTest(ctx, test_all, "test-compress", "src/compress/compress.sig", &.{});

    // ── Image analysis + Elementor (Layer 0: pure computation) ──
    const png_decode = try ctx.addModule("png_decode", "src/image/png_decode.sig");
    try wire(ctx, png_decode, "inflate", "src/core/inflate.sig");
    _ = try addTest(ctx, test_all, "test-png-decode", "src/image/png_decode.sig", &.{
        importEntry("inflate", "src/core/inflate.sig"),
    });
    // Apple asset catalogs (Assets.car). LZFSE/LZVN arrive through
    // assetcar.Codecs; src/image/assetcar/whatsapp_test.sig is the
    // real-catalog check (needs the compress module and local files).
    const assetcar = try ctx.addModule("assetcar", "src/image/assetcar/assetcar.sig");
    try wire(ctx, assetcar, "inflate", "src/core/inflate.sig");
    _ = try addTest(ctx, test_all, "test-assetcar", "src/image/assetcar/assetcar.sig", &.{
        importEntry("inflate", "src/core/inflate.sig"),
    });
    _ = try ctx.addModule("image", "src/image/image.sig");
    _ = try addTest(ctx, test_all, "test-image", "src/image/image.sig", &.{});
    const layout = try ctx.addModule("layout", "src/image/layout.sig");
    try wire(ctx, layout, "image", "src/image/image.sig");
    _ = try addTest(ctx, test_all, "test-layout", "src/image/layout.sig", &.{
        importEntry("image", "src/image/image.sig"),
    });
    const text_analyze = try ctx.addModule("text_analyze", "src/image/text_analyze.sig");
    try wire(ctx, text_analyze, "image", "src/image/image.sig");
    _ = try addTest(ctx, test_all, "test-text-analyze", "src/image/text_analyze.sig", &.{
        importEntry("image", "src/image/image.sig"),
    });
    // ── Fonts (Layer 0: pure computation) ──
    _ = try ctx.addModule("opentype", "src/font/opentype.sig");
    _ = try addTest(ctx, test_all, "test-font-opentype", "src/font/opentype.sig", &.{});
    // ── Vector rasteriser + SVG renderer (Layer 0: pure computation) ──
    _ = try ctx.addModule("vector", "src/image/vector/vector.sig");
    _ = try addTest(ctx, test_all, "test-vector", "src/image/vector/vector.sig", &.{});
    const svg = try ctx.addModule("svg", "src/image/svg/svg.sig");
    try wire(ctx, svg, "vector", "src/image/vector/vector.sig");
    try wire(ctx, svg, "png_decode", "src/image/png_decode.sig");
    _ = try addTest(ctx, test_all, "test-svg", "src/image/svg/svg.sig", &.{
        importEntry("vector", "src/image/vector/vector.sig"),
        importEntry("png_decode", "src/image/png_decode.sig"),
        importEntry("inflate", "src/core/inflate.sig"),
        importEntry("sig_mem", "src/core/sig_mem.sig"),
    });
    _ = try ctx.addModule("elementor_document", "src/elementor/document.sig");
    _ = try addTest(ctx, test_all, "test-elementor-document", "src/elementor/document.sig", &.{});

    // ── UI DSL component model + renderer (Layer 0: pure computation) ──
    // Platform-agnostic: draws only through a caller-supplied DrawVTable, so it
    // has no module deps and registers with an empty import list (like
    // `image`/`sb0x_format`). NO wire(). Its hermetic test{} blocks run
    // standalone via `sig test src/ui/ui_dsl.sig --test-filter ui_dsl` — the
    // same step-capacity treatment websocket/dom_import/cdp get (the fixed
    // build graph is already at its step capacity), so it is NOT added to the
    // `test` aggregate.
    _ = try ctx.addModule("ui_dsl", "src/ui/ui_dsl.sig");

    // ── OpenRouter LLM-over-HTTP client + folded STT/Ambient (transport seam) ──
    // All I/O crosses a caller-supplied Transport seam; the module imports no
    // nexus kernel module and no platform transport, so it registers dep-free.
    // NO wire(). Hermetic MockTransport test{} blocks run standalone via
    // `sig test src/net/openrouter.sig --test-filter openrouter` (not in the
    // `test` aggregate, per the step-capacity ceiling above).
    _ = try ctx.addModule("openrouter", "src/net/openrouter.sig");
    // NOTE: the web-automation stack's unit tests — websocket (RFC 6455),
    // dom_import (extractor + envelope), and cdp (target discovery, surrogate
    // decoding) — are run directly with `sig test src/net/websocket.sig`,
    // `sig test src/elementor/dom_import.sig`, and (with its deps) the stools
    // build. They are intentionally not added to this aggregate step because
    // the fixed build graph here is already at its step capacity.

    // win32 is registered here (ahead of the crypto tests) because the pure-Sig
    // TLS client and its `test-tls-client` step import it via importEntry, which
    // interns the module by name. Registering it up front keeps that early
    // reference and the later platform consumers pointing at one canonical
    // module (a second addModule would fail with a duplicate-name error).
    // Select the win32 seam by the REQUESTED target OS when cross-compiling
    // (-Dtarget=...), falling back to the host OS for a native build. A linux
    // or android target forces the pure-syscall linux_platform.sig shim across
    // the whole graph (that shim is the Android arm64 backend too), so a
    // cross-build does not drag in the real Windows win32.sig.
    const target_is_windows = if (ctx.target.os_len > 0)
        namesEqual(ctx.target.os[0..ctx.target.os_len], "windows")
    else
        builtin.os.tag == .windows;
    const win32_path = if (target_is_windows)
        "src/platform/win32.sig"
    else
        "src/transport/linux_platform.sig";
    _ = try ctx.addModule("win32", win32_path);

    // ── Crypto modules (Layer 0: pure computation, freestanding) ──
    const crypto_hmac = try ctx.addModule("hmac", "src/core/crypto/hmac.sig");
    try wire(ctx, crypto_hmac, "sha256", "src/core/sha256.sig");
    const crypto_hkdf = try ctx.addModule("hkdf", "src/core/crypto/hkdf.sig");
    try wire(ctx, crypto_hkdf, "hmac", "src/core/crypto/hmac.sig");
    _ = try ctx.addModule("aes", "src/core/crypto/aes.sig");
    const crypto_gcm = try ctx.addModule("gcm", "src/core/crypto/gcm.sig");
    try wire(ctx, crypto_gcm, "aes", "src/core/crypto/aes.sig");
    _ = try ctx.addModule("x25519", "src/core/crypto/x25519.sig");
    _ = try ctx.addModule("chacha20poly1305", "src/core/crypto/chacha20poly1305.sig");
    const crypto_p256 = try ctx.addModule("p256", "src/core/crypto/p256.sig");
    _ = try ctx.addModule("p384", "src/core/crypto/p384.sig");
    try wire(ctx, crypto_p256, "sha256", "src/core/sha256.sig");
    try wire(ctx, crypto_p256, "hmac", "src/core/crypto/hmac.sig");
    const crypto_tls13 = try ctx.addModule("tls13_keys", "src/core/crypto/tls13_keys.sig");
    try wire(ctx, crypto_tls13, "sha256", "src/core/sha256.sig");
    try wire(ctx, crypto_tls13, "hkdf", "src/core/crypto/hkdf.sig");
    try wire(ctx, crypto_tls13, "hmac", "src/core/crypto/hmac.sig");
    const crypto_quic_keys = try ctx.addModule("quic_keys", "src/core/crypto/quic_keys.sig");
    try wire(ctx, crypto_quic_keys, "sha256", "src/core/sha256.sig");
    try wire(ctx, crypto_quic_keys, "hkdf", "src/core/crypto/hkdf.sig");
    try wire(ctx, crypto_quic_keys, "aes", "src/core/crypto/aes.sig");
    // Pure-Sig TLS 1.3 client (ASN.1/DER, RSA, X.509, chain verify, record layer)
    // as one directory module — internal files import each other relatively.
    const tls_client = try ctx.addModule("tls_client", "src/core/crypto/tls/client.sig");
    try wire(ctx, tls_client, "sha256", "src/core/sha256.sig");
    try wire(ctx, tls_client, "p256", "src/core/crypto/p256.sig");
    try wire(ctx, tls_client, "p384", "src/core/crypto/p384.sig");
    try wire(ctx, tls_client, "hkdf", "src/core/crypto/hkdf.sig");
    try wire(ctx, tls_client, "gcm", "src/core/crypto/gcm.sig");
    try wire(ctx, tls_client, "chacha20poly1305", "src/core/crypto/chacha20poly1305.sig");
    try wire(ctx, tls_client, "x25519", "src/core/crypto/x25519.sig");
    try wire(ctx, tls_client, "tls13_keys", "src/core/crypto/tls13_keys.sig");
    // NOTE: the tls_client → win32 edge is wired further below, next to the
    // other platform consumers, using the win32_path/module registered up in
    // the crypto block. Wiring it here is unnecessary and the module already
    // exists by that point.

    // WebSocket (RFC 6455) framer + the wss:// composition over the pure-Sig
    // TLS stack. `websocket` is pure (std only); `wss` stacks websocket on a
    // tls_client Conn. These unify all app WebSocket usage onto one stack.
    _ = try ctx.addModule("websocket", "src/net/websocket.sig");
    const wss = try ctx.addModule("wss", "src/net/wss.sig");
    try wire(ctx, wss, "tls_client", "src/core/crypto/tls/client.sig");
    try wire(ctx, wss, "websocket", "src/net/websocket.sig");

    // HTTP client module - pure-Sig HTTP/1.1 client over tls_client stack
    const zpm_http = try ctx.addModule("zpm_http", "src/net/http/client.sig");
    try wire(ctx, zpm_http, "tls_client", "src/core/crypto/tls/client.sig");
    try wire(ctx, zpm_http, "win32", win32_path);
    _ = try addTest(ctx, test_all, "test-http-parse", "src/net/http/response.sig", &.{});
    _ = try addTest(ctx, test_all, "test-http-chunked", "src/net/http/body.sig", &.{ importEntry("tls_client", "src/core/crypto/tls/client.sig"), importEntry("win32", win32_path) });
    _ = try addTest(ctx, test_all, "test-http-url", "src/net/http/url.sig", &.{});
    _ = try addTest(ctx, test_all, "test-http-errors", "src/net/http/errors.sig", &.{});
    _ = try addTest(ctx, test_all, "test-http-transport", "src/net/http/transport.sig", &.{ importEntry("tls_client", "src/core/crypto/tls/client.sig"), importEntry("win32", win32_path) });
    _ = try addTest(ctx, test_all, "test-http-cookie", "src/net/http/cookie.sig", &.{});
    _ = try addTest(ctx, test_all, "test-http-request", "src/net/http/request.sig", &.{});
    _ = try addTest(ctx, test_all, "test-http-protocol", "src/net/http/protocol.sig", &.{ importEntry("tls_client", "src/core/crypto/tls/client.sig"), importEntry("win32", win32_path) });
    _ = try addTest(ctx, test_all, "test-http-retry", "src/net/http/retry.sig", &.{});
    _ = try addTest(ctx, test_all, "test-http-redirect", "src/net/http/redirect.sig", &.{});
    _ = try addTest(ctx, test_all, "test-http-socket-ext", "src/net/http/socket_ext.sig", &.{ importEntry("tls_client", "src/core/crypto/tls/client.sig"), importEntry("win32", win32_path) });
    _ = try addTest(ctx, test_all, "test-http-client", "src/net/http/client.sig", &.{ importEntry("tls_client", "src/core/crypto/tls/client.sig"), importEntry("win32", win32_path) });
    _ = try addTest(ctx, test_all, "test-http-noalloc", "src/net/http/no_alloc_test.sig", &.{});

    // ── SABR streaming client (protobuf/UMP/request/player-fields/loop) ──
    // Core protobuf codec is Layer-0 pure; the SABR youtube modules import it by
    // relative path (../../core/protobuf.sig) and have no name-based imports, so
    // their test steps take an empty import list.
    _ = try addTest(ctx, test_all, "test-protobuf", "src/core/protobuf.sig", &.{});
    _ = try addTest(ctx, test_all, "test-sabr-ump", "src/youtube/sabr/ump.sig", &.{
        importEntry("protobuf", "src/core/protobuf.sig"),
    });
    _ = try addTest(ctx, test_all, "test-sabr-request", "src/youtube/sabr/request.sig", &.{
        importEntry("protobuf", "src/core/protobuf.sig"),
    });
    _ = try addTest(ctx, test_all, "test-sabr-player-fields", "src/youtube/sabr/player_fields.sig", &.{});
    _ = try addTest(ctx, test_all, "test-sabr-loop", "src/youtube_sabr_test.sig", &.{
        importEntry("protobuf", "src/core/protobuf.sig"),
        importEntry("youtube_net", "src/youtube/net.sig"),
        importEntry("zpm_http", "src/net/http/client.sig"),
        importEntry("tls_client", "src/core/crypto/tls/client.sig"),
        importEntry("win32", win32_path),
    });
    _ = try addTest(ctx, test_all, "test-manifest-sabr", "src/youtube_manifest_test.sig", &.{});
    const jsonl = try ctx.addModule("jsonl", "src/core/jsonl.sig");
    try wire(ctx, jsonl, "json", "src/core/json.sig");
    try wire(ctx, jsonl, "sig_mem", "src/core/sig_mem.sig");
    try wire(ctx, jsonl, "sig_testing", "src/core/sig_testing.sig");
    const ai_core = try ctx.addModule("ai_core", "src/core/ai_core.sig");
    try wire(ctx, ai_core, "sig_testing", "src/core/sig_testing.sig");
    _ = try ctx.addModule("quantized_linear", "src/core/quantized_linear.sig");
    const transformer_ops = try ctx.addModule("transformer_ops", "src/core/transformer_ops.sig");
    try wire(ctx, transformer_ops, "sig_math", "src/core/sig_math.sig");
    const audio_dsp = try ctx.addModule("audio_dsp", "src/core/audio_dsp.sig");
    try wire(ctx, audio_dsp, "sig_math", "src/core/sig_math.sig");
    try wire(ctx, audio_dsp, "sig_mem", "src/core/sig_mem.sig");
    try wire(ctx, audio_dsp, "sig_testing", "src/core/sig_testing.sig");
    const vector_memory = try ctx.addModule("vector_memory", "src/core/vector_memory.sig");
    try wire(ctx, vector_memory, "sig_math", "src/core/sig_math.sig");
    try wire(ctx, vector_memory, "sig_mem", "src/core/sig_mem.sig");
    try wire(ctx, vector_memory, "sig_testing", "src/core/sig_testing.sig");
    const moment_activation = try ctx.addModule("moment_activation", "src/core/moment_activation.sig");
    try wire(ctx, moment_activation, "sig_math", "src/core/sig_math.sig");
    try wire(ctx, moment_activation, "sig_mem", "src/core/sig_mem.sig");
    try wire(ctx, moment_activation, "sig_testing", "src/core/sig_testing.sig");
    const agent_runtime = try ctx.addModule("agent_runtime", "src/core/agent_runtime.sig");
    try wire(ctx, agent_runtime, "sig_math", "src/core/sig_math.sig");
    try wire(ctx, agent_runtime, "sig_mem", "src/core/sig_mem.sig");
    try wire(ctx, agent_runtime, "sig_testing", "src/core/sig_testing.sig");
    const model_observability = try ctx.addModule("model_observability", "src/core/model_observability.sig");
    try wire(ctx, model_observability, "sig_math", "src/core/sig_math.sig");
    try wire(ctx, model_observability, "sig_testing", "src/core/sig_testing.sig");
    const multimodal_now = try ctx.addModule("multimodal_now", "src/core/multimodal_now.sig");
    try wire(ctx, multimodal_now, "sig_math", "src/core/sig_math.sig");
    try wire(ctx, multimodal_now, "sig_mem", "src/core/sig_mem.sig");
    try wire(ctx, multimodal_now, "sig_testing", "src/core/sig_testing.sig");

    // Context projection + history (model-independent context retention).
    const context_projection = try ctx.addModule("context_projection", "src/core/context_projection.sig");
    try wire(ctx, context_projection, "sig_mem", "src/core/sig_mem.sig");
    try wire(ctx, context_projection, "sig_testing", "src/core/sig_testing.sig");
    const context_history = try ctx.addModule("context_history", "src/core/context_history.sig");
    try wire(ctx, context_history, "context_projection", "src/core/context_projection.sig");
    try wire(ctx, context_history, "sig_testing", "src/core/sig_testing.sig");

    // Platform: SB0 native image format (Layer 1, pure byte encoder).
    _ = try ctx.addModule("sb0x_format", "src/platform/sb0x/format.sig");
    // Platform: the consolidated SB0 userspace ABI (Layer 1, wire contract)
    // and the app SDK over it. Kernels and apps import `sb0_abi` from here.
    _ = try ctx.addModule("sb0_abi", "src/platform/sb0/abi_v0.sig");
    const sb0_app = try ctx.addModule("sb0_app", "src/platform/sb0/app_v1.sig");
    try wire(ctx, sb0_app, "sb0_abi", "src/platform/sb0/abi_v0.sig");
    // Native SB0 platform backends: the syscall adapter every platform module
    // of an SB0 build imports as `sb0_sys`, and host contracts of its pure
    // parts (crash-atomic block store, page arena). The aarch64-sb0 compile
    // check is tools/check_sb0_platform.sh.
    const sb0_sys = try ctx.addModule("sb0_sys", "src/platform/sb0/sys.sig");
    try wire(ctx, sb0_sys, "sb0_abi", "src/platform/sb0/abi_v0.sig");
    const test_sb0_platform = try ctx.addStep("test-sb0-platform", "Execute SB0 block store crash and page arena contracts", &noopStep);
    try ctx.addDependency(test_all, test_sb0_platform);
    _ = try addContract(ctx, test_sb0_platform, "contract-sb0-block-fs", "tests/test_sb0_block_fs.sig", &.{importEntry("sb0_block_fs", "src/platform/sb0/block_fs.sig")});
    _ = try addContract(ctx, test_sb0_platform, "contract-sb0-page-arena", "tests/test_sb0_page_arena.sig", &.{importEntry("sb0_page_arena", "src/platform/sb0/page_arena.sig")});

    const cognitive_receipt = try ctx.addModule("cognitive_receipt", "src/core/cognitive_receipt.sig");
    try wire(ctx, cognitive_receipt, "vector_memory", "src/core/vector_memory.sig");
    try wire(ctx, cognitive_receipt, "moment_activation", "src/core/moment_activation.sig");
    try wire(ctx, cognitive_receipt, "agent_runtime", "src/core/agent_runtime.sig");
    try wire(ctx, cognitive_receipt, "model_observability", "src/core/model_observability.sig");
    try wire(ctx, cognitive_receipt, "multimodal_now", "src/core/multimodal_now.sig");
    try wire(ctx, cognitive_receipt, "sig_testing", "src/core/sig_testing.sig");
    const core = try ctx.addModule("core", "src/core/root.sig");
    try wire(ctx, core, "sql", "src/core/sql.sig");
    try wire(ctx, core, "sig_mem", "src/core/sig_mem.sig");
    inline for (.{ "sig_text", "safetensors", "ephemeral_scene", "now_voice_output", "device_control", "english_phonemes" }) |name|
        try wire(ctx, core, name, "src/core/" ++ name ++ ".sig");
    try wire(ctx, core, "math", "src/core/math.sig");
    try wire(ctx, core, "json", "src/core/json.sig");
    try wire(ctx, core, "sha256", "src/core/sha256.sig");
    try wire(ctx, core, "jsonl", "src/core/jsonl.sig");
    try wire(ctx, core, "ai_core", "src/core/ai_core.sig");
    try wire(ctx, core, "quantized_linear", "src/core/quantized_linear.sig");
    try wire(ctx, core, "transformer_ops", "src/core/transformer_ops.sig");
    try wire(ctx, core, "audio_dsp", "src/core/audio_dsp.sig");
    try wire(ctx, core, "vector_memory", "src/core/vector_memory.sig");
    try wire(ctx, core, "moment_activation", "src/core/moment_activation.sig");
    try wire(ctx, core, "agent_runtime", "src/core/agent_runtime.sig");
    try wire(ctx, core, "cognitive_receipt", "src/core/cognitive_receipt.sig");
    try wire(ctx, core, "model_observability", "src/core/model_observability.sig");
    try wire(ctx, core, "multimodal_now", "src/core/multimodal_now.sig");

    _ = try addTest(ctx, test_all, "test-ai-core", "src/core/ai_core.sig", &.{importEntry("sig_testing", "src/core/sig_testing.sig")});
    _ = try addTest(ctx, test_all, "test-quantized-linear", "src/core/quantized_linear.sig", &.{});
    _ = try addTest(ctx, test_all, "test-transformer-ops", "src/core/transformer_ops.sig", &.{
        importEntry("sig_math", "src/core/sig_math.sig"),
    });
    _ = try addTest(ctx, test_all, "test-audio-dsp", "src/core/audio_dsp.sig", &.{
        importEntry("sig_math", "src/core/sig_math.sig"), importEntry("sig_mem", "src/core/sig_mem.sig"), importEntry("sig_testing", "src/core/sig_testing.sig"),
    });
    _ = try addTest(ctx, test_all, "test-math", "src/core/math.sig", &.{});
    _ = try addTest(ctx, test_all, "test-sig-math", "src/core/sig_math.sig", &.{});
    _ = try addTest(ctx, test_all, "test-synth_voice", "src/core/synth_voice.sig", &.{
        importEntry("math", "src/core/math.sig"),
        importEntry("sig_math", "src/core/sig_math.sig"),
    });
    // WAV (PCM16 RIFF/WAVE) container writer — pure, std-only.
    _ = try addTest(ctx, test_all, "test-wav", "src/core/wav.sig", &.{});
    // AAC-LC encoder, and the live path it feeds: FLV bodies, an RTMP
    // publisher (tools/livepush.sig drives all three against a server).
    _ = try addTest(ctx, test_all, "test-aac", "src/core/aac.sig", &.{});
    // Sounds saved in other forms, each read back by our own reader or parts.
    _ = try addTest(ctx, test_all, "test-mp3-write", "src/audio/mp3_write.sig", &.{importEntry("mp3_read", "src/web/mp3.sig")});
    _ = try addTest(ctx, test_all, "test-flac-write", "src/core/flac_write.sig", &.{importEntry("flac_read", "src/core/flac_read.sig")});
    _ = try addTest(ctx, test_all, "test-opus-write", "src/audio/opus_write.sig", &.{});
    _ = try addTest(ctx, test_all, "test-flv", "src/live/flv.sig", &.{});
    _ = try addTest(ctx, test_all, "test-rtmp", "src/live/rtmp.sig", &.{importEntry("flv", "src/live/flv.sig")});
    // Phoneme → PCM16 narrator synthesizer (source-filter TTS voice).
    const tts_voice = try ctx.addModule("tts_voice", "src/core/tts_voice.sig");
    try wire(ctx, tts_voice, "math", "src/core/math.sig");
    try wire(ctx, tts_voice, "sig_math", "src/core/sig_math.sig");
    try wire(ctx, tts_voice, "english_phonemes", "src/core/english_phonemes.sig");
    _ = try addTest(ctx, test_all, "test-tts-voice", "src/core/tts_voice.sig", &.{
        importEntry("math", "src/core/math.sig"),
        importEntry("sig_math", "src/core/sig_math.sig"),
        importEntry("english_phonemes", "src/core/english_phonemes.sig"),
    });
    _ = try addTest(ctx, test_all, "test-vector-memory", "src/core/vector_memory.sig", &.{
        importEntry("sig_mem", "src/core/sig_mem.sig"),
        importEntry("sig_testing", "src/core/sig_testing.sig"),
        importEntry("sig_math", "src/core/sig_math.sig"),
    });
    _ = try addTest(ctx, test_all, "test-moment-activation", "src/core/moment_activation.sig", &.{
        importEntry("sig_math", "src/core/sig_math.sig"),       importEntry("sig_mem", "src/core/sig_mem.sig"),
        importEntry("sig_testing", "src/core/sig_testing.sig"),
    });
    _ = try addTest(ctx, test_all, "test-agent-runtime", "src/core/agent_runtime.sig", &.{
        importEntry("sig_math", "src/core/sig_math.sig"),       importEntry("sig_mem", "src/core/sig_mem.sig"),
        importEntry("sig_testing", "src/core/sig_testing.sig"),
    });
    _ = try addTest(ctx, test_all, "test-model-observability", "src/core/model_observability.sig", &.{
        importEntry("sig_math", "src/core/sig_math.sig"), importEntry("sig_testing", "src/core/sig_testing.sig"),
    });
    _ = try addTest(ctx, test_all, "test-context-projection", "src/core/context_projection.sig", &.{
        importEntry("sig_mem", "src/core/sig_mem.sig"),
        importEntry("sig_testing", "src/core/sig_testing.sig"),
    });
    _ = try addTest(ctx, test_all, "test-context-history", "src/core/context_history.sig", &.{
        importEntry("context_projection", "src/core/context_projection.sig"),
        importEntry("sig_mem", "src/core/sig_mem.sig"),
        importEntry("sig_testing", "src/core/sig_testing.sig"),
    });
    _ = try addTest(ctx, test_all, "test-multimodal-now", "src/core/multimodal_now.sig", &.{
        importEntry("sig_math", "src/core/sig_math.sig"),       importEntry("sig_mem", "src/core/sig_mem.sig"),
        importEntry("sig_testing", "src/core/sig_testing.sig"),
    });
    _ = try addTest(ctx, test_all, "test-sb0x-format", "src/platform/sb0x/format.sig", &.{});
    _ = try addTest(ctx, test_all, "test-sb0-abi", "src/platform/sb0/abi_v0.sig", &.{});
    _ = try addTest(ctx, test_all, "test-cognitive-receipt", "src/core/cognitive_receipt.sig", &.{
        importEntry("vector_memory", "src/core/vector_memory.sig"),
        importEntry("moment_activation", "src/core/moment_activation.sig"),
        importEntry("agent_runtime", "src/core/agent_runtime.sig"),
        importEntry("model_observability", "src/core/model_observability.sig"),
        importEntry("multimodal_now", "src/core/multimodal_now.sig"),
        importEntry("sig_testing", "src/core/sig_testing.sig"),
        importEntry("sig_math", "src/core/sig_math.sig"),
        importEntry("sig_mem", "src/core/sig_mem.sig"),
    });
    // Shared allocator-free C³ causal finance primitives.
    _ = try ctx.addModule("c3-capital", "src/c3.sig");
    _ = try ctx.addModule("c3-audit", "src/c3/audit.sig");
    _ = try ctx.addModule("c3-allocation", "src/c3/allocation.sig");
    _ = try ctx.addModule("c3-settlement", "src/c3/settlement.sig");
    _ = try ctx.addModule("c3-entity", "src/c3/entity.sig");
    const c3_wallet_auth = try ctx.addModule("c3-wallet-auth", "src/c3/wallet_auth.sig");
    _ = try ctx.addModule("c3-wallet", "src/c3/wallet.sig");
    try wire(ctx, c3_wallet_auth, "sig_testing", "src/core/sig_testing.sig");
    _ = try addContract(ctx,test_solana,"contract-solana-core","tests/test_solana_core.sig",&.{
        importEntry("solana_le","src/solana/le.sig"),
        importEntry("solana_base58","src/solana/base58.sig"),
        importEntry("solana_program_error","src/solana/program_error.sig"),
        importEntry("c3-wallet-auth","src/c3/wallet_auth.sig"),
        importEntry("sig_testing","src/core/sig_testing.sig"),
    });
    const c3_protocol = try ctx.addModule("c3", "src/c3/root.sig");
    try wire(ctx, c3_protocol, "capital", "src/c3.sig");
    try wire(ctx, c3_protocol, "audit", "src/c3/audit.sig");
    try wire(ctx, c3_protocol, "allocation", "src/c3/allocation.sig");
    try wire(ctx, c3_protocol, "settlement", "src/c3/settlement.sig");
    try wire(ctx, c3_protocol, "entity", "src/c3/entity.sig");
    try wire(ctx, c3_protocol, "wallet_auth", "src/c3/wallet_auth.sig");
    try wire(ctx, c3_protocol, "wallet", "src/c3/wallet.sig");
    _ = try addTest(ctx, test_all, "test-c3-capital", "src/c3.sig", &.{
        importEntry("sig_testing", "src/core/sig_testing.sig"),
    });
    _ = try addTest(ctx, test_all, "test-c3-audit", "src/c3/audit.sig", &.{
        importEntry("sig_testing", "src/core/sig_testing.sig"),
    });
    _ = try addTest(ctx, test_all, "test-c3-allocation", "src/c3/allocation.sig", &.{
        importEntry("sig_testing", "src/core/sig_testing.sig"),
    });
    _ = try addTest(ctx, test_all, "test-c3-settlement", "src/c3/settlement.sig", &.{
        importEntry("sig_testing", "src/core/sig_testing.sig"),
    });
    _ = try addTest(ctx, test_all, "test-c3-entity", "src/c3/entity.sig", &.{
        importEntry("sig_testing", "src/core/sig_testing.sig"),
    });
    _ = try addTest(ctx, test_all, "test-c3-wallet-auth", "src/c3/wallet_auth.sig", &.{
        importEntry("sig_testing", "src/core/sig_testing.sig"),
    });
    _ = try addTest(ctx, test_all, "test-sha256", "src/core/sha256.sig", &.{
        importEntry("sig_mem", "src/core/sig_mem.sig"), importEntry("sig_testing", "src/core/sig_testing.sig"),
    });
    _ = try addTest(ctx, test_all, "test-hmac", "src/core/crypto/hmac.sig", &.{
        importEntry("sha256", "src/core/sha256.sig"),
    });
    _ = try addTest(ctx, test_all, "test-hkdf", "src/core/crypto/hkdf.sig", &.{
        importEntry("hmac", "src/core/crypto/hmac.sig"),
        importEntry("sha256", "src/core/sha256.sig"),
    });
    _ = try addTest(ctx, test_all, "test-aes", "src/core/crypto/aes.sig", &.{});
    _ = try addTest(ctx, test_all, "test-gcm", "src/core/crypto/gcm.sig", &.{
        importEntry("aes", "src/core/crypto/aes.sig"),
    });
    _ = try addTest(ctx, test_all, "test-x25519", "src/core/crypto/x25519.sig", &.{});
    _ = try addTest(ctx, test_all, "test-chacha20poly1305", "src/core/crypto/chacha20poly1305.sig", &.{});
    _ = try addTest(ctx, test_all, "test-p384", "src/core/crypto/p384.sig", &.{});
    _ = try addTest(ctx, test_all, "test-p256", "src/core/crypto/p256.sig", &.{
        importEntry("sha256", "src/core/sha256.sig"),
        importEntry("hmac", "src/core/crypto/hmac.sig"),
    });
    _ = try addTest(ctx, test_all, "test-tls13-keys", "src/core/crypto/tls13_keys.sig", &.{
        importEntry("sha256", "src/core/sha256.sig"),
        importEntry("hmac", "src/core/crypto/hmac.sig"),
        importEntry("hkdf", "src/core/crypto/hkdf.sig"),
    });
    _ = try addTest(ctx, test_all, "test-tls-client", "src/core/crypto/tls/client.sig", &.{
        importEntry("sha256", "src/core/sha256.sig"),
        importEntry("p256", "src/core/crypto/p256.sig"),
        importEntry("p384", "src/core/crypto/p384.sig"),
        importEntry("hkdf", "src/core/crypto/hkdf.sig"),
        importEntry("gcm", "src/core/crypto/gcm.sig"),
        importEntry("chacha20poly1305", "src/core/crypto/chacha20poly1305.sig"),
        importEntry("x25519", "src/core/crypto/x25519.sig"),
        importEntry("tls13_keys", "src/core/crypto/tls13_keys.sig"),
        importEntry("win32", "src/platform/win32.sig"),
    });
    // WebSocket RFC 6455 framer unit tests (hermetic — MemTransport, no net).
    _ = try addTest(ctx, test_all, "test-websocket", "src/net/websocket.sig", &.{});

    // Live network harness for the pure-Sig TLS 1.3 client. NOT wired into the
    // `test` aggregate because it needs real egress to stream.binance.com:9443.
    // Run it explicitly with `sig build live-tls`. It imports tls_client (the
    // directory-module entry) plus win32 for the wall clock; tls_client pulls
    // its crypto deps in via its own registered imports.
    const live_all = try ctx.addStep("live-tls", "Live pure-Sig TLS 1.3 handshake against a real exchange endpoint", &noopStep);
    _ = try addContract(ctx, live_all, "live-tls-handshake", "tests/live_tls_handshake.sig", &.{
        importEntry("tls_client", "src/core/crypto/tls/client.sig"),
        importEntry("win32", "src/platform/win32.sig"),
    });

    // Live wss:// harness — full stack: DNS + TCP + TLS 1.3 + WebSocket upgrade
    // + a real market-data frame from Binance. Not in the `test` aggregate.
    const live_wss = try ctx.addStep("live-wss", "Live pure-Sig wss:// WebSocket against a real exchange stream", &noopStep);
    _ = try addContract(ctx, live_wss, "live-wss-stream", "tests/live_wss.sig", &.{
        importEntry("wss", "src/net/wss.sig"),
        importEntry("tls_client", "src/core/crypto/tls/client.sig"),
        importEntry("websocket", "src/net/websocket.sig"),
        importEntry("win32", "src/platform/win32.sig"),
    });

    // Live HTTP harness -- full stack: DNS + TCP + TLS 1.3 + HTTP/1.1 GET.
    const live_http = try ctx.addStep("live-http", "Live pure-Sig HTTPS GET against a stable endpoint", &noopStep);
    _ = try addContract(ctx, live_http, "live-http-get", "tests/live_http.sig", &.{
        importEntry("zpm_http", "src/net/http/client.sig"),
        importEntry("tls_client", "src/core/crypto/tls/client.sig"),
        importEntry("win32", "src/platform/win32.sig"),
    });

    const live_http_multi = try ctx.addStep("live-http-multi", "Live HTTPS against diverse CAs/ciphers", &noopStep);
    _ = try addContract(ctx, live_http_multi, "live-http-multi-get", "tests/live_http_multi.sig", &.{
        importEntry("zpm_http", "src/net/http/client.sig"),
        importEntry("tls_client", "src/core/crypto/tls/client.sig"),
        importEntry("win32", "src/platform/win32.sig"),
    });
    _ = try addTest(ctx, test_all, "test-quic-keys", "src/core/crypto/quic_keys.sig", &.{
        importEntry("sha256", "src/core/sha256.sig"),
        importEntry("hmac", "src/core/crypto/hmac.sig"),
        importEntry("hkdf", "src/core/crypto/hkdf.sig"),
        importEntry("aes", "src/core/crypto/aes.sig"),
    });
    _ = try addTest(ctx, test_all, "test-inflate", "src/core/inflate.sig", &.{
        importEntry("sig_mem", "src/core/sig_mem.sig"),
    });
    // PDF structure parser (xref, objects, page detection) — pure, std-only.
    _ = try addTest(ctx, test_all, "test-pdf-parser", "src/pdf_render/parser.sig", &.{});
    // PDF text extraction (content-stream Tj/TJ + FlateDecode). Consumes the
    // pdf parser (relative import) and the inflate module.
    _ = try addTest(ctx, test_all, "test-pdf-text", "src/pdf_render/text.sig", &.{
        importEntry("inflate", "src/core/inflate.sig"),
    });
    _ = try addTest(ctx, test_all, "test-jsonl", "src/core/jsonl.sig", &.{
        importEntry("json", "src/core/json.sig"),
        importEntry("sig_mem", "src/core/sig_mem.sig"),
        importEntry("sig_testing", "src/core/sig_testing.sig"),
    });

    // ── Inference pipeline modules (Layer 0 — pure computation, zero platform deps) ──
    const gguf = try ctx.addModule("gguf", "src/core/gguf.sig");
    try wire(ctx, gguf, "sig_math", "src/core/sig_math.sig");
    try wire(ctx, gguf, "sig_mem", "src/core/sig_mem.sig");
    _ = try ctx.addModule("gguf_file", "src/core/gguf_file.sig");
    const sampling = try ctx.addModule("sampling", "src/core/sampling.sig");
    try wire(ctx, sampling, "sig_math", "src/core/sig_math.sig");
    _ = try ctx.addModule("kv_cache", "src/core/kv_cache.sig");
    const tokenizer_index = try ctx.addModule("tokenizer_index", "src/core/tokenizer_index.sig");
    try wire(ctx, tokenizer_index, "gguf", "src/core/gguf.sig");
    try wire(ctx, tokenizer_index, "sig_math", "src/core/sig_math.sig");
    try wire(ctx, tokenizer_index, "sig_mem", "src/core/sig_mem.sig");
    const tokenizer = try ctx.addModule("tokenizer", "src/core/tokenizer.sig");
    try wire(ctx, tokenizer, "gguf", "src/core/gguf.sig");
    try wire(ctx, tokenizer, "sig_math", "src/core/sig_math.sig");
    try wire(ctx, tokenizer, "sig_mem", "src/core/sig_mem.sig");
    try wire(ctx, tokenizer, "tokenizer_index", "src/core/tokenizer_index.sig");
    const qwen3_decoder_plan = try ctx.addModule("qwen3_decoder_plan", "src/core/qwen3_decoder_plan.sig");
    try wire(ctx, qwen3_decoder_plan, "gguf", "src/core/gguf.sig");
    try wire(ctx, qwen3_decoder_plan, "sig_math", "src/core/sig_math.sig");
    try wire(ctx, qwen3_decoder_plan, "sig_mem", "src/core/sig_mem.sig");
    const qwen35_plan = try ctx.addModule("qwen35_plan", "src/core/qwen35_plan.sig");
    try wire(ctx, qwen35_plan, "gguf", "src/core/gguf.sig");
    try wire(ctx, qwen35_plan, "sig_math", "src/core/sig_math.sig");
    try wire(ctx, qwen35_plan, "sig_mem", "src/core/sig_mem.sig");
    const qwen35_gdn = try ctx.addModule("qwen35_gdn", "src/core/qwen35_gdn.sig");
    try wire(ctx, qwen35_gdn, "sig_math", "src/core/sig_math.sig");
    const qwen35_attn = try ctx.addModule("qwen35_attn", "src/core/qwen35_attn.sig");
    try wire(ctx, qwen35_attn, "sig_math", "src/core/sig_math.sig");
    const qwen3_executor = try ctx.addModule("qwen3_executor", "src/core/qwen3_executor.sig");
    try wire(ctx, qwen3_executor, "sig_math", "src/core/sig_math.sig");
    try wire(ctx, qwen3_executor, "gguf", "src/core/gguf.sig");
    try wire(ctx, qwen3_executor, "qwen3_decoder_plan", "src/core/qwen3_decoder_plan.sig");
    try wire(ctx, qwen3_executor, "quantized_linear", "src/core/quantized_linear.sig");
    try wire(ctx, qwen3_executor, "transformer_ops", "src/core/transformer_ops.sig");
    const inference_session = try ctx.addModule("inference_session", "src/core/inference_session.sig");
    try wire(ctx, inference_session, "gguf", "src/core/gguf.sig");
    try wire(ctx, inference_session, "qwen3_decoder_plan", "src/core/qwen3_decoder_plan.sig");
    try wire(ctx, inference_session, "qwen3_executor", "src/core/qwen3_executor.sig");
    try wire(ctx, inference_session, "tokenizer", "src/core/tokenizer.sig");
    try wire(ctx, inference_session, "tokenizer_index", "src/core/tokenizer_index.sig");
    try wire(ctx, inference_session, "sampling", "src/core/sampling.sig");
    try wire(ctx, inference_session, "kv_cache", "src/core/kv_cache.sig");

    // Inference pipeline tests
    const test_qwen = try ctx.addStep("test-qwen", "Execute resumable decoder numerical and cancellation contracts", &noopStep);
    try ctx.addDependency(test_all, test_qwen);
    _ = try addContract(ctx, test_qwen, "contract-qwen-executor", "tests/test_qwen_executor.sig", &.{
        importEntry("gguf", "src/core/gguf.sig"),
        importEntry("qwen3_decoder_plan", "src/core/qwen3_decoder_plan.sig"),
        importEntry("qwen3_executor", "src/core/qwen3_executor.sig"),
    });
    _ = try addContract(ctx, test_qwen, "contract-inference-session", "tests/test_inference_session_contract.sig", &.{
        importEntry("inference_session", "src/core/inference_session.sig"),
        importEntry("gguf", "src/core/gguf.sig"),
        importEntry("qwen3_executor", "src/core/qwen3_executor.sig"),
        importEntry("kv_cache", "src/core/kv_cache.sig"),
    });
    _ = try ctx.addCompileStep(.{
        .source_path = "tools/probe_qwen.sig",
        .output_name = "probe-qwen",
        .cache_dir = ctx.cache_dir[0..ctx.cache_dir_len],
        .optimize = ctx.optimize,
        .target = null,
        .compiler_path = "",
        .imports = &.{
            importEntry("gguf", "src/core/gguf.sig"),
            importEntry("qwen3_decoder_plan", "src/core/qwen3_decoder_plan.sig"),
            importEntry("qwen3_executor", "src/core/qwen3_executor.sig"),
            importEntry("tokenizer", "src/core/tokenizer.sig"),
            importEntry("tokenizer_index", "src/core/tokenizer_index.sig"),
            importEntry("sig_process", process_source),
            importEntry("sha256", "src/core/sha256.sig"),
        },
    });
    _ = try addTest(ctx, test_all, "test-gguf", "src/core/gguf.sig", &.{
        importEntry("sig_math", "src/core/sig_math.sig"), importEntry("sig_mem", "src/core/sig_mem.sig"),
    });
    _ = try addTest(ctx, test_all, "test-gguf-file", "src/core/gguf_file.sig", &.{
        importEntry("gguf", "src/core/gguf.sig"),
    });
    _ = try addTest(ctx, test_all, "test-sampling", "src/core/sampling.sig", &.{
        importEntry("sig_math", "src/core/sig_math.sig"),
    });
    _ = try addTest(ctx, test_all, "test-kv-cache", "src/core/kv_cache.sig", &.{});
    _ = try addTest(ctx, test_all, "test-tokenizer-index", "src/core/tokenizer_index.sig", &.{
        importEntry("gguf", "src/core/gguf.sig"),
        importEntry("sig_math", "src/core/sig_math.sig"),
        importEntry("sig_mem", "src/core/sig_mem.sig"),
    });
    _ = try addTest(ctx, test_all, "test-tokenizer", "src/core/tokenizer.sig", &.{
        importEntry("gguf", "src/core/gguf.sig"),
        importEntry("sig_math", "src/core/sig_math.sig"),
        importEntry("sig_mem", "src/core/sig_mem.sig"),
        importEntry("tokenizer_index", "src/core/tokenizer_index.sig"),
    });
    _ = try addTest(ctx, test_all, "test-qwen35-plan", "src/core/qwen35_plan.sig", &.{
        importEntry("gguf", "src/core/gguf.sig"),
        importEntry("sig_math", "src/core/sig_math.sig"),
        importEntry("sig_mem", "src/core/sig_mem.sig"),
    });
    _ = try addTest(ctx, test_all, "test-qwen35-gdn", "src/core/qwen35_gdn.sig", &.{
        importEntry("sig_math", "src/core/sig_math.sig"),
    });
    _ = try addTest(ctx, test_all, "test-qwen35-attn", "src/core/qwen35_attn.sig", &.{
        importEntry("sig_math", "src/core/sig_math.sig"),
    });
    _ = try addTest(ctx, test_all, "test-qwen3-plan", "src/core/qwen3_decoder_plan.sig", &.{
        importEntry("gguf", "src/core/gguf.sig"),
        importEntry("sig_math", "src/core/sig_math.sig"),
        importEntry("sig_mem", "src/core/sig_mem.sig"),
    });
    _ = try addTest(ctx, test_all, "test-qwen3-executor", "src/core/qwen3_executor.sig", &.{
        importEntry("gguf", "src/core/gguf.sig"),
        importEntry("sig_math", "src/core/sig_math.sig"),
        importEntry("qwen3_decoder_plan", "src/core/qwen3_decoder_plan.sig"),
        importEntry("quantized_linear", "src/core/quantized_linear.sig"),
        importEntry("transformer_ops", "src/core/transformer_ops.sig"),
    });
    _ = try addTest(ctx, test_all, "test-inference-session", "src/core/inference_session.sig", &.{
        importEntry("gguf", "src/core/gguf.sig"),
        importEntry("sig_math", "src/core/sig_math.sig"),
        importEntry("sig_mem", "src/core/sig_mem.sig"),
        importEntry("qwen3_decoder_plan", "src/core/qwen3_decoder_plan.sig"),
        importEntry("qwen3_executor", "src/core/qwen3_executor.sig"),
        importEntry("tokenizer", "src/core/tokenizer.sig"),
        importEntry("sampling", "src/core/sampling.sig"),
        importEntry("kv_cache", "src/core/kv_cache.sig"),
        importEntry("tokenizer_index", "src/core/tokenizer_index.sig"),
        importEntry("quantized_linear", "src/core/quantized_linear.sig"),
        importEntry("transformer_ops", "src/core/transformer_ops.sig"),
    });

    // ── Qwen3-TTS-12Hz-0.6B native speech synthesis (Layer 0 — pure, fixed
    //    storage). Text -> Talker/predictor acoustic codes -> RVQ + sliding
    //    transformer -> ConvNeXt/SnakeBeta vocoder -> 24 kHz PCM. Consumes the
    //    SB0M model container plus quantized_linear + transformer_ops. ──
    _ = try ctx.addModule("tts_model_container", "src/tts/model_container.sig");
    _ = try ctx.addModule("tts_talker_plan", "src/tts/talker_plan.sig");

    // Optional cuBLAS-resident weight cache (imports ../matmul/cuda.sig by
    // relative path). Consumed by both tensor backends; degrades to a no-op
    // when there is no CUDA device.
    _ = try ctx.addModule("matmul_cuda", "src/matmul/cuda.sig");
    // qwen35 GPU dequant kernels — registered after matmul_cuda so its import
    // interns the existing module rather than pre-registering a duplicate.
    const qwen35_kernels = try ctx.addModule("qwen35_kernels", "src/core/qwen35_kernels.sig");
    try wire(ctx, qwen35_kernels, "matmul_cuda", "src/matmul/cuda.sig");
    try wire(ctx, qwen35_kernels, "quantized_linear", "src/core/quantized_linear.sig");
    try wire(ctx, qwen35_kernels, "qwen35_gdn", "src/core/qwen35_gdn.sig");
    _ = try addTest(ctx, test_all, "test-qwen35-kernels", "src/core/qwen35_kernels.sig", &.{
        importEntry("matmul_cuda", "src/matmul/cuda.sig"),
        importEntry("quantized_linear", "src/core/quantized_linear.sig"),
        importEntry("qwen35_gdn", "src/core/qwen35_gdn.sig"),
    });
    _ = try ctx.addCompileStep(.{
        .source_path = "tools/probe_qwen35_dequant.sig",
        .output_name = "probe-qwen35-dequant",
        .cache_dir = ctx.cache_dir[0..ctx.cache_dir_len],
        .optimize = ctx.optimize,
        .target = null,
        .compiler_path = "",
        .imports = &.{
            importEntry("gguf", "src/core/gguf.sig"),
            importEntry("qwen35_kernels", "src/core/qwen35_kernels.sig"),
            importEntry("matmul_cuda", "src/matmul/cuda.sig"),
            importEntry("qwen35_gdn", "src/core/qwen35_gdn.sig"),
            importEntry("quantized_linear", "src/core/quantized_linear.sig"),
            importEntry("sig_mem", "src/core/sig_mem.sig"),
            importEntry("sig_process", process_source),
        },
    });
    const qwen35_executor = try ctx.addModule("qwen35_executor", "src/core/qwen35_executor.sig");
    try wire(ctx, qwen35_executor, "sig_math", "src/core/sig_math.sig");
    try wire(ctx, qwen35_executor, "gguf", "src/core/gguf.sig");
    try wire(ctx, qwen35_executor, "qwen35_plan", "src/core/qwen35_plan.sig");
    try wire(ctx, qwen35_executor, "qwen35_kernels", "src/core/qwen35_kernels.sig");
    try wire(ctx, qwen35_executor, "matmul_cuda", "src/matmul/cuda.sig");
    try wire(ctx, qwen35_executor, "qwen35_gdn", "src/core/qwen35_gdn.sig");
    try wire(ctx, qwen35_executor, "qwen35_attn", "src/core/qwen35_attn.sig");
    try wire(ctx, qwen35_executor, "quantized_linear", "src/core/quantized_linear.sig");
    _ = try ctx.addCompileStep(.{
        .source_path = "tools/probe_qwen35_gen.sig",
        .output_name = "probe-qwen35-gen",
        .cache_dir = ctx.cache_dir[0..ctx.cache_dir_len],
        .optimize = ctx.optimize,
        .target = null,
        .compiler_path = "",
        .imports = &.{
            importEntry("gguf", "src/core/gguf.sig"),
            importEntry("qwen35_plan", "src/core/qwen35_plan.sig"),
            importEntry("qwen35_executor", "src/core/qwen35_executor.sig"),
            importEntry("qwen35_attn", "src/core/qwen35_attn.sig"),
            importEntry("qwen35_gdn", "src/core/qwen35_gdn.sig"),
            importEntry("tokenizer", "src/core/tokenizer.sig"),
            importEntry("tokenizer_index", "src/core/tokenizer_index.sig"),
            importEntry("sampling", "src/core/sampling.sig"),
            importEntry("win32", win32_path),
            importEntry("sig_process", process_source),
        },
    });

    // ── Unicode text (UAX #29 characters, UAX #15 NFC/NFD, case mapping) ──
    // (the unicode module is registered with the core modules, before sql)
    const test_unicode = try ctx.addStep("test-unicode", "Execute Unicode character, normalization and case contracts", &noopStep);
    try ctx.addDependency(test_all, test_unicode);
    _ = try addTest(ctx, test_unicode, "test-unicode-text", "src/core/unicode/unicode.sig", &.{});

    // ── LFM3 (LFM3-Audio-2B text backbone): short-conv + GQA hybrid on CPU ──
    _ = try ctx.addModule("unicode_class", "src/core/unicode_class.sig");
    const lfm3_plan = try ctx.addModule("lfm3_plan", "src/core/lfm3_plan.sig");
    try wire(ctx, lfm3_plan, "gguf", "src/core/gguf.sig");
    try wire(ctx, lfm3_plan, "sig_math", "src/core/sig_math.sig");
    try wire(ctx, lfm3_plan, "sig_mem", "src/core/sig_mem.sig");
    const lfm3_executor = try ctx.addModule("lfm3_executor", "src/core/lfm3_executor.sig");
    try wire(ctx, lfm3_executor, "sig_math", "src/core/sig_math.sig");
    try wire(ctx, lfm3_executor, "gguf", "src/core/gguf.sig");
    try wire(ctx, lfm3_executor, "lfm3_plan", "src/core/lfm3_plan.sig");
    try wire(ctx, lfm3_executor, "quantized_linear", "src/core/quantized_linear.sig");
    try wire(ctx, lfm3_executor, "transformer_ops", "src/core/transformer_ops.sig");
    const lfm3_tokenizer = try ctx.addModule("lfm3_tokenizer", "src/core/lfm3_tokenizer.sig");
    try wire(ctx, lfm3_tokenizer, "sig_mem", "src/core/sig_mem.sig");
    try wire(ctx, lfm3_tokenizer, "gguf", "src/core/gguf.sig");
    try wire(ctx, lfm3_tokenizer, "tokenizer", "src/core/tokenizer.sig");
    try wire(ctx, lfm3_tokenizer, "unicode_class", "src/core/unicode_class.sig");
    const test_lfm3 = try ctx.addStep("test-lfm3", "Execute LFM3 schedule, conv-state, tokenizer and executor contracts", &noopStep);
    try ctx.addDependency(test_all, test_lfm3);
    _ = try addTest(ctx, test_lfm3, "test-unicode-class", "src/core/unicode_class.sig", &.{});
    _ = try addContract(ctx, test_lfm3, "contract-lfm3", "tests/test_lfm3.sig", &.{
        importEntry("gguf", "src/core/gguf.sig"),
        importEntry("lfm3_plan", "src/core/lfm3_plan.sig"),
        importEntry("lfm3_executor", "src/core/lfm3_executor.sig"),
        importEntry("lfm3_tokenizer", "src/core/lfm3_tokenizer.sig"),
        importEntry("tokenizer_index", "src/core/tokenizer_index.sig"),
        importEntry("quantized_linear", "src/core/quantized_linear.sig"),
    });

    // ── d1 (Liquid AI's decision models, System One) on the LFM3 backbone ──
    const d1_system_one = try ctx.addModule("d1_system_one", "src/core/d1_system_one.sig");
    try wire(ctx, d1_system_one, "gguf", "src/core/gguf.sig");
    try wire(ctx, d1_system_one, "lfm3_plan", "src/core/lfm3_plan.sig");
    try wire(ctx, d1_system_one, "lfm3_executor", "src/core/lfm3_executor.sig");
    try wire(ctx, d1_system_one, "quantized_linear", "src/core/quantized_linear.sig");
    try wire(ctx, d1_system_one, "json_pull", "src/core/json_pull.sig");
    const test_d1 = try ctx.addStep("test-d1", "Execute d1's prompt, option codes, request and answer contracts", &noopStep);
    try ctx.addDependency(test_all, test_d1);
    _ = try addTest(ctx, test_d1, "test-d1-system-one", "src/core/d1_system_one.sig", &.{
        importEntry("gguf", "src/core/gguf.sig"),
        importEntry("lfm3_plan", "src/core/lfm3_plan.sig"),
        importEntry("lfm3_executor", "src/core/lfm3_executor.sig"),
        importEntry("quantized_linear", "src/core/quantized_linear.sig"),
        importEntry("json_pull", "src/core/json_pull.sig"),
    });

    // ── LFM3-Audio: hearing (mel, encoder) and speaking (MaskGIT codes, codec) ──
    _ = try ctx.addModule("lfm3_audio_mel", "src/core/lfm3_audio_mel.sig");
    const lfm3_audio_ops = try ctx.addModule("lfm3_audio_ops", "src/core/lfm3_audio_ops.sig");
    try wire(ctx, lfm3_audio_ops, "gguf", "src/core/gguf.sig");
    try wire(ctx, lfm3_audio_ops, "quantized_linear", "src/core/quantized_linear.sig");
    try wire(ctx, lfm3_audio_ops, "lfm3_executor", "src/core/lfm3_executor.sig");
    try wire(ctx, lfm3_audio_ops, "lfm3_plan", "src/core/lfm3_plan.sig");
    const lfm3_audio_encoder = try ctx.addModule("lfm3_audio_encoder", "src/core/lfm3_audio_encoder.sig");
    try wire(ctx, lfm3_audio_encoder, "gguf", "src/core/gguf.sig");
    try wire(ctx, lfm3_audio_encoder, "lfm3_audio_ops", "src/core/lfm3_audio_ops.sig");
    const lfm3_audio_gen = try ctx.addModule("lfm3_audio_gen", "src/core/lfm3_audio_gen.sig");
    try wire(ctx, lfm3_audio_gen, "gguf", "src/core/gguf.sig");
    try wire(ctx, lfm3_audio_gen, "lfm3_audio_ops", "src/core/lfm3_audio_ops.sig");
    const test_lfm3_audio = try ctx.addStep("test-lfm3-audio", "Execute LFM3-Audio front end, encoder and speech generation contracts", &noopStep);
    try ctx.addDependency(test_all, test_lfm3_audio);
    _ = try addTest(ctx, test_lfm3_audio, "test-lfm3-audio-mel", "src/core/lfm3_audio_mel.sig", &.{});
    _ = try addTest(ctx, test_lfm3_audio, "test-lfm3-audio-ops", "src/core/lfm3_audio_ops.sig", &.{
        importEntry("gguf", "src/core/gguf.sig"),
        importEntry("quantized_linear", "src/core/quantized_linear.sig"),
        importEntry("lfm3_executor", "src/core/lfm3_executor.sig"),
        importEntry("lfm3_plan", "src/core/lfm3_plan.sig"),
    });
    _ = try addTest(ctx, test_lfm3_audio, "test-lfm3-audio-gen", "src/core/lfm3_audio_gen.sig", &.{
        importEntry("gguf", "src/core/gguf.sig"),
        importEntry("lfm3_audio_ops", "src/core/lfm3_audio_ops.sig"),
    });
    _ = try addContract(ctx, test_lfm3_audio, "contract-lfm3-audio", "tests/test_lfm3_audio.sig", &.{
        importEntry("gguf", "src/core/gguf.sig"),
        importEntry("quantized_linear", "src/core/quantized_linear.sig"),
        importEntry("lfm3_audio_ops", "src/core/lfm3_audio_ops.sig"),
        importEntry("lfm3_audio_encoder", "src/core/lfm3_audio_encoder.sig"),
        importEntry("lfm3_audio_gen", "src/core/lfm3_audio_gen.sig"),
    });
    _ = try ctx.addCompileStep(.{
        .source_path = "tools/lfm3_run.sig",
        .output_name = "lfm3-run",
        .cache_dir = ctx.cache_dir[0..ctx.cache_dir_len],
        .optimize = ctx.optimize,
        .target = null,
        .compiler_path = "",
        .imports = &.{
            importEntry("gguf", "src/core/gguf.sig"),
            importEntry("lfm3_plan", "src/core/lfm3_plan.sig"),
            importEntry("lfm3_executor", "src/core/lfm3_executor.sig"),
            importEntry("lfm3_tokenizer", "src/core/lfm3_tokenizer.sig"),
            importEntry("tokenizer_index", "src/core/tokenizer_index.sig"),
            importEntry("worker_thread", "src/platform/worker_thread.sig"),
            importEntry("sig_process", process_source),
            importEntry("lfm3_audio_mel", "src/core/lfm3_audio_mel.sig"),
            importEntry("lfm3_audio_ops", "src/core/lfm3_audio_ops.sig"),
            importEntry("lfm3_audio_encoder", "src/core/lfm3_audio_encoder.sig"),
            importEntry("lfm3_audio_gen", "src/core/lfm3_audio_gen.sig"),
        },
    });

    // ── Adreno a7xx compute: ir3 ISA and assembler, command streams,
    //    emulator, bring-up tests (one module, files import each other) ──
    _ = try ctx.addModule("adreno", "src/adreno/adreno.sig");
    const test_adreno = try ctx.addStep("test-adreno", "Execute the ir3 ISA vectors, the assembler, the emulator and the A7xx compute self-tests", &noopStep);
    try ctx.addDependency(test_all, test_adreno);
    _ = try addTest(ctx, test_adreno, "test-adreno-module", "src/adreno/adreno.sig", &.{});
    // ── NVIDIA sm_120 (Blackwell GeForce) compute: the SASS instruction set
    //    and an assembler for kernels (one module, files import each other) ──
    _ = try ctx.addModule("nvidia", "src/nvidia/nvidia.sig");
    const test_nvidia = try ctx.addStep("test-nvidia", "Encode ptxas's sm_120 vectors and assemble its kernels from their listings", &noopStep);
    try ctx.addDependency(test_all, test_nvidia);
    _ = try addTest(ctx, test_nvidia, "test-nvidia-module", "src/nvidia/nvidia.sig", &.{});
    // ── Intel's integrated GPUs, Gen8 to Gen12: engines, contexts, copies ──
    _ = try ctx.addModule("intel", "src/intel/intel.sig");
    const test_intel = try ctx.addStep("test-intel", "Run the Intel GPU driver on its simulated GPU", &noopStep);
    try ctx.addDependency(test_all, test_intel);
    _ = try addTest(ctx, test_intel, "test-intel-module", "src/intel/intel.sig", &.{});
    // ── NVIDIA GPUs through WSL's /dev/dxg (dxgkrnl): the calls, NVIDIA's
    //    private data, a Gpu and an nvidia Device over it ──
    const dxg_module = try ctx.addModule("dxg", "src/dxg/dxg.sig");
    try wire(ctx, dxg_module, "nvidia", "src/nvidia/nvidia.sig");
    const test_dxg = try ctx.addStep("test-dxg", "Check dxgkrnl's argument layouts and NVIDIA's private data for /dev/dxg", &noopStep);
    try ctx.addDependency(test_all, test_dxg);
    _ = try addTest(ctx, test_dxg, "test-dxg-module", "src/dxg/dxg.sig", &.{
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
    });
    // ── vhost-user device backends (QEMU's virtio devices served here) ──
    _ = try ctx.addModule("vhost", "src/vhost/vhost.sig");
    const test_vhost = try ctx.addStep("test-vhost", "Check the vhost-user protocol's layouts and guest memory lookups", &noopStep);
    try ctx.addDependency(test_all, test_vhost);
    _ = try addTest(ctx, test_vhost, "test-vhost-module", "src/vhost/vhost.sig", &.{});
    // ── AMD GCN3/GCN4 (gfx803, Polaris) compute: the ISA, a kernel assembler,
    //    the kernel descriptor and dispatch registers, a wave64 emulator ──
    _ = try ctx.addModule("amdgpu", "src/amdgpu/amdgpu.sig");
    const test_amdgpu = try ctx.addStep("test-amdgpu", "Execute LLVM's gfx803 vectors and kernels, the descriptor, and the wave64 emulator's copy and matmul", &noopStep);
    try ctx.addDependency(test_all, test_amdgpu);
    _ = try addTest(ctx, test_amdgpu, "test-amdgpu-module", "src/amdgpu/amdgpu.sig", &.{});
    // ── PlayStation 5 programs as programs: the names their linker uses
    //    (NIDs), their kernel's system call ABI as data, and a loader that
    //    reads their files and binds them ──
    _ = try ctx.addModule("ps5", "src/ps5/ps5.sig");
    const test_ps5 = try ctx.addStep("test-ps5", "Hash published names to their NIDs; check the PS5 kernel ABI's structures and conversions; load, link and run PS5 files made in memory", &noopStep);
    try ctx.addDependency(test_all, test_ps5);
    _ = try addTest(ctx, test_ps5, "test-ps5-module", "src/ps5/ps5.sig", &.{});

    // ── GPU-neutral compute: KIR, devices, the interpreter and EmuDevice
    //    (one module; the backends' files join it) ──
    const gpu_module = try ctx.addModule("gpu", "src/gpu/gpu.sig");
    // (kir_sm120, device.compile's sm_120 backend, assembles with nvidia;
    // the Adreno backend's files, kir_ir3 and adreno_device, use adreno)
    try wire(ctx, gpu_module, "nvidia", "src/nvidia/nvidia.sig");
    try wire(ctx, gpu_module, "adreno", "src/adreno/adreno.sig");
    // (kir_gcn4 and amd_device: the AMD backend, with amdgpu)
    try wire(ctx, gpu_module, "amdgpu", "src/amdgpu/amdgpu.sig");
    // (kir_eu and intel_device: Intel's integrated GPUs, with intel)
    try wire(ctx, gpu_module, "intel", "src/intel/intel.sig");
    const test_gpu = try ctx.addStep("test-gpu", "Execute KIR's verifier, interpreter, exact fdiv/fsqrt expansions and EmuDevice", &noopStep);
    try ctx.addDependency(test_all, test_gpu);
    _ = try addTest(ctx, test_gpu, "test-gpu-module", "src/gpu/gpu.sig", &.{
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("adreno", "src/adreno/adreno.sig"),
        importEntry("amdgpu", "src/amdgpu/amdgpu.sig"),
        importEntry("intel", "src/intel/intel.sig"),
    });
    _ = try addTest(ctx, test_gpu, "test-gpu-ops", "tests/test_gpu_ops.sig", &.{
        importEntry("gpu", "src/gpu/gpu.sig"),
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("adreno", "src/adreno/adreno.sig"),
        importEntry("amdgpu", "src/amdgpu/amdgpu.sig"),
    });
    _ = try addTest(ctx, test_gpu, "test-gpu-flow", "tests/test_gpu_flow.sig", &.{
        importEntry("gpu", "src/gpu/gpu.sig"),
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("adreno", "src/adreno/adreno.sig"),
        importEntry("amdgpu", "src/amdgpu/amdgpu.sig"),
    });
    _ = try addTest(ctx, test_gpu, "test-gpu-exact", "tests/test_gpu_exact.sig", &.{
        importEntry("gpu", "src/gpu/gpu.sig"),
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("adreno", "src/adreno/adreno.sig"),
        importEntry("amdgpu", "src/amdgpu/amdgpu.sig"),
    });
    _ = try addTest(ctx, test_gpu, "test-gpu-emu", "tests/test_gpu_emu.sig", &.{
        importEntry("gpu", "src/gpu/gpu.sig"),
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("adreno", "src/adreno/adreno.sig"),
        importEntry("amdgpu", "src/amdgpu/amdgpu.sig"),
    });
    // ── gfxapi: Galaxy's GPU driver for apps (OpenGL ES over KIR and gpu.Device,
    //    Galaxy's render node), on the CPU, KIR's interpreter and the emulated Adreno ──
    const gfxapi_module = try ctx.addModule("gfxapi", "src/gfxapi/gfxapi.sig");
    try wire(ctx, gfxapi_module, "gpu", "src/gpu/gpu.sig");
    try wire(ctx, gfxapi_module, "adreno", "src/adreno/adreno.sig");
    try wire(ctx, gfxapi_module, "nvidia", "src/nvidia/nvidia.sig");
    const test_gfxapi = try ctx.addStep("test-gfxapi", "Execute the app GPU driver's engine, GLES core, C ABI and render-node client on the CPU and emulated GPUs", &noopStep);
    try ctx.addDependency(test_all, test_gfxapi);
    _ = try addTest(ctx, test_gfxapi, "test-gfxapi-module", "src/gfxapi/gfxapi.sig", &.{
        importEntry("gpu", "src/gpu/gpu.sig"),
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("adreno", "src/adreno/adreno.sig"),
    });
    _ = try addTest(ctx, test_gfxapi, "test-gfxapi-libgles", "src/gfxapi/libgles.sig", &.{
        importEntry("gfxapi", "src/gfxapi/gfxapi.sig"),
        importEntry("gpu", "src/gpu/gpu.sig"),
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("adreno", "src/adreno/adreno.sig"),
    });
    _ = try addTest(ctx, test_gfxapi, "test-gfxapi-gpu", "tests/test_gfxapi.sig", &.{
        importEntry("gfxapi", "src/gfxapi/gfxapi.sig"),
        importEntry("gpu", "src/gpu/gpu.sig"),
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("adreno", "src/adreno/adreno.sig"),
    });
    _ = try addTest(ctx, test_gfxapi, "test-gfxapi-draw", "tests/test_gfxapi_draw.sig", &.{
        importEntry("gfxapi", "src/gfxapi/gfxapi.sig"),
        importEntry("va_tiling", "src/va/tiling.sig"),
        importEntry("gpu", "src/gpu/gpu.sig"),
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("adreno", "src/adreno/adreno.sig"),
    });
    _ = try addTest(ctx, test_gfxapi, "test-gfxapi-glsl", "tests/test_gfxapi_glsl.sig", &.{
        importEntry("gfxapi", "src/gfxapi/gfxapi.sig"),
        importEntry("gpu", "src/gpu/gpu.sig"),
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("adreno", "src/adreno/adreno.sig"),
    });
    _ = try addTest(ctx, test_gfxapi, "test-gfxapi-tex", "tests/test_gfxapi_tex.sig", &.{
        importEntry("gfxapi", "src/gfxapi/gfxapi.sig"),
        importEntry("gpu", "src/gpu/gpu.sig"),
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("adreno", "src/adreno/adreno.sig"),
    });
    _ = try addTest(ctx, test_gfxapi, "test-gfxapi-targets", "tests/test_gfxapi_targets.sig", &.{
        importEntry("gfxapi", "src/gfxapi/gfxapi.sig"),
        importEntry("gpu", "src/gpu/gpu.sig"),
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("adreno", "src/adreno/adreno.sig"),
    });
    _ = try addTest(ctx, test_gfxapi, "test-gfxapi-deriv", "tests/test_gfxapi_deriv.sig", &.{
        importEntry("gfxapi", "src/gfxapi/gfxapi.sig"),
        importEntry("gpu", "src/gpu/gpu.sig"),
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("adreno", "src/adreno/adreno.sig"),
    });
    _ = try addTest(ctx, test_gfxapi, "test-gfxapi-mip", "tests/test_gfxapi_mip.sig", &.{
        importEntry("gfxapi", "src/gfxapi/gfxapi.sig"),
        importEntry("gpu", "src/gpu/gpu.sig"),
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("adreno", "src/adreno/adreno.sig"),
    });
    _ = try addTest(ctx, test_gfxapi, "test-gfxapi-xfer", "tests/test_gfxapi_xfer.sig", &.{
        importEntry("gfxapi", "src/gfxapi/gfxapi.sig"),
        importEntry("gpu", "src/gpu/gpu.sig"),
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("adreno", "src/adreno/adreno.sig"),
    });
    _ = try addTest(ctx, test_gfxapi, "test-gfxapi-raster", "tests/test_gfxapi_raster.sig", &.{
        importEntry("gfxapi", "src/gfxapi/gfxapi.sig"),
        importEntry("gpu", "src/gpu/gpu.sig"),
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("adreno", "src/adreno/adreno.sig"),
    });
    // (skipped without GFXAPI_WR_RES: Firefox's gfx/wr/webrender/res)
    _ = try addTest(ctx, test_gfxapi, "test-gfxapi-webrender", "tests/test_gfxapi_webrender.sig", &.{
        importEntry("gfxapi", "src/gfxapi/gfxapi.sig"),
        importEntry("gpu", "src/gpu/gpu.sig"),
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("adreno", "src/adreno/adreno.sig"),
    });
    // The VA driver's GPU conversion for CPU readers (a KIR kernel over
    // gfxapi's blocklinear address math), on EmuDevice and the emulated RTX.
    _ = try addTest(ctx, test_gfxapi, "test-gfxapi-va-convert", "src/va/gpu_convert.sig", &.{
        importEntry("gfxapi", "src/gfxapi/gfxapi.sig"),
        importEntry("gpu", "src/gpu/gpu.sig"),
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("adreno", "src/adreno/adreno.sig"),
    });
    // The VA driver's VP8 and VP9 encoders: their kernels on KIR's
    // interpreter and the emulated RTX, byte for byte against the CPU's.
    _ = try addTest(ctx, test_gfxapi, "test-gfxapi-va-vpx", "src/va/vpx_gpu.sig", &.{
        importEntry("gfxapi", "src/gfxapi/gfxapi.sig"),
        importEntry("gpu", "src/gpu/gpu.sig"),
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("adreno", "src/adreno/adreno.sig"),
    });
    _ = try addTest(ctx, test_gfxapi, "test-gfxapi-egl", "tests/test_gfxapi_egl.sig", &.{
        importEntry("gfxapi", "src/gfxapi/gfxapi.sig"),
        importEntry("va_tiling", "src/va/tiling.sig"),
        importEntry("gpu", "src/gpu/gpu.sig"),
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("adreno", "src/adreno/adreno.sig"),
    });
    // EGL on X11 through a fake X server (PutImage, DRI3 and Present)
    _ = try addTest(ctx, test_gfxapi, "test-gfxapi-x11", "tests/test_gfxapi_x11.sig", &.{
        importEntry("gfxapi", "src/gfxapi/gfxapi.sig"),
        importEntry("gpu", "src/gpu/gpu.sig"),
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("adreno", "src/adreno/adreno.sig"),
    });
    _ = try addTest(ctx, test_gfxapi, "test-gfxapi-lib", "src/gfxapi/libgalaxy_gl.sig", &.{
        importEntry("gfxapi", "src/gfxapi/gfxapi.sig"),
        importEntry("gpu", "src/gpu/gpu.sig"),
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("adreno", "src/adreno/adreno.sig"),
    });
    // ── ps5gfx: a PS5 game's draws on gfxapi's engine: the GPU's state
    //    registers read as a draw, a shader's machine code recompiled to KIR,
    //    on the CPU (KIR's interpreter) in the tests ──
    const ps5gfx_module = try ctx.addModule("ps5gfx", "src/ps5gfx/ps5gfx.sig");
    try wire(ctx, ps5gfx_module, "ps5", "src/ps5/ps5.sig");
    try wire(ctx, ps5gfx_module, "amdgpu", "src/amdgpu/amdgpu.sig");
    try wire(ctx, ps5gfx_module, "gfxapi", "src/gfxapi/gfxapi.sig");
    try wire(ctx, ps5gfx_module, "gpu", "src/gpu/gpu.sig");
    const test_ps5gfx = try ctx.addStep("test-ps5gfx", "Read a PS5 draw's state from its registers, recompile gfx10 shaders to KIR and draw with them on the CPU engine", &noopStep);
    try ctx.addDependency(test_all, test_ps5gfx);
    _ = try addTest(ctx, test_ps5gfx, "test-ps5gfx-module", "src/ps5gfx/ps5gfx.sig", &.{
        importEntry("ps5", "src/ps5/ps5.sig"),
        importEntry("amdgpu", "src/amdgpu/amdgpu.sig"),
        importEntry("gfxapi", "src/gfxapi/gfxapi.sig"),
        importEntry("gpu", "src/gpu/gpu.sig"),
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("adreno", "src/adreno/adreno.sig"),
    });
    // ── wininput: Windows' input models (raw input; the game controllers'
    //    XInput and HID) that a user32, xinput and hid.dll answer from ──
    const test_wininput = try ctx.addStep("test-wininput", "Windows input models: raw input, XInput and HID layouts and rules", &noopStep);
    try ctx.addDependency(test_all, test_wininput);
    _ = try addTest(ctx, test_wininput, "test-wininput-module", "src/wininput/wininput.sig", &.{
        importEntry("hid", "src/hid/hid.sig"),
    });
    // ── hid: HID report descriptors and game controllers (HID, Xbox 360 and
    //    GIP pads), for kernels' USB drivers and Windows' hid.dll/xinput ──
    const test_hid = try ctx.addStep("test-hid", "HID descriptors and game controllers: fields, reports, pads", &noopStep);
    try ctx.addDependency(test_all, test_hid);
    _ = try addTest(ctx, test_hid, "test-hid-module", "src/hid/hid.sig", &.{});
    // ── hlsl: the HLSL compiler (HLSL to DXBC, as d3dcompiler_47 does), its
    //    own tests, and the oracle comparison with Microsoft's compiler
    //    (Windows hosts only: skipped elsewhere) ──
    const test_hlsl = try ctx.addStep("test-hlsl", "Compile HLSL to DXBC: the compiler's tests, and (on Windows) signatures, reflection and pixels against Microsoft's compiler", &noopStep);
    try ctx.addDependency(test_all, test_hlsl);
    _ = try addTest(ctx, test_hlsl, "test-hlsl-module", "src/hlsl/hlsl.sig", &.{});
    _ = try addTest(ctx, test_hlsl, "test-hlsl-oracle", "tests/test_hlsl_oracle.sig", &.{
        importEntry("hlsl", "src/hlsl/hlsl.sig"),
        importEntry("gfxapi", "src/gfxapi/gfxapi.sig"),
        importEntry("gpu", "src/gpu/gpu.sig"),
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("adreno", "src/adreno/adreno.sig"),
    });
    // ── va: Galaxy's VA-API driver for the RTX's video decoder (NVDEC,
    //    H.264), on the host against a fake render node and decoder. Its
    //    files import each other by path: no modules to register. ──
    const test_va = try ctx.addStep("test-va", "Execute Galaxy's VA-API driver (NVDEC H.264) against a fake render node and decoder", &noopStep);
    try ctx.addDependency(test_all, test_va);
    _ = try addTest(ctx, test_va, "test-va-module", "src/va/va.sig", &.{});
    _ = try addTest(ctx, test_va, "test-va-lib", "src/va/libgalaxy_va.sig", &.{});
    // ── vk: Galaxy's Vulkan driver (src/vk) and its SPIR-V front end
    //    (src/spirv), on KIR's interpreter and the emulated RTX ──
    const spirv_module = try ctx.addModule("spirv", "src/spirv/spirv.sig");
    try wire(ctx, spirv_module, "gpu", "src/gpu/gpu.sig");
    const test_vk = try ctx.addStep("test-vk", "Execute the Vulkan driver and its SPIR-V front end on KIR's interpreter and the emulated RTX", &noopStep);
    try ctx.addDependency(test_all, test_vk);
    _ = try addTest(ctx, test_vk, "test-spirv", "tests/test_spirv.sig", &.{
        importEntry("spirv", "src/spirv/spirv.sig"),
        importEntry("gpu", "src/gpu/gpu.sig"),
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("adreno", "src/adreno/adreno.sig"),
        importEntry("amdgpu", "src/amdgpu/amdgpu.sig"),
    });
    const vk_module = try ctx.addModule("vk", "src/vk/vk.sig");
    try wire(ctx, vk_module, "gpu", "src/gpu/gpu.sig");
    try wire(ctx, vk_module, "spirv", "src/spirv/spirv.sig");
    try wire(ctx, vk_module, "gfxapi", "src/gfxapi/gfxapi.sig");
    _ = try addTest(ctx, test_vk, "test-vk-module", "src/vk/vk.sig", &.{
        importEntry("gfxapi", "src/gfxapi/gfxapi.sig"),
        importEntry("spirv", "src/spirv/spirv.sig"),
        importEntry("gpu", "src/gpu/gpu.sig"),
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("adreno", "src/adreno/adreno.sig"),
        importEntry("amdgpu", "src/amdgpu/amdgpu.sig"),
    });
    _ = try addTest(ctx, test_vk, "test-vk-icd", "tests/test_vk.sig", &.{
        importEntry("gfxapi", "src/gfxapi/gfxapi.sig"),
        importEntry("vk", "src/vk/vk.sig"),
        importEntry("spirv", "src/spirv/spirv.sig"),
        importEntry("gpu", "src/gpu/gpu.sig"),
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("adreno", "src/adreno/adreno.sig"),
        importEntry("amdgpu", "src/amdgpu/amdgpu.sig"),
    });
    _ = try addTest(ctx, test_vk, "test-vk-wsi", "tests/test_vk_wsi.sig", &.{
        importEntry("gfxapi", "src/gfxapi/gfxapi.sig"),
        importEntry("vk", "src/vk/vk.sig"),
        importEntry("spirv", "src/spirv/spirv.sig"),
        importEntry("gpu", "src/gpu/gpu.sig"),
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("adreno", "src/adreno/adreno.sig"),
        importEntry("amdgpu", "src/amdgpu/amdgpu.sig"),
    });
    _ = try addTest(ctx, test_vk, "test-vk-lib", "src/vk/libgalaxy_vk.sig", &.{
        importEntry("vk", "src/vk/vk.sig"),
        importEntry("gfxapi", "src/gfxapi/gfxapi.sig"),
        importEntry("spirv", "src/spirv/spirv.sig"),
        importEntry("gpu", "src/gpu/gpu.sig"),
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("adreno", "src/adreno/adreno.sig"),
        importEntry("amdgpu", "src/amdgpu/amdgpu.sig"),
    });
    // LFM3's layer kernels on sm_120, in the emulated RTX against lfm3_executor.
    _ = try addTest(ctx, test_nvidia, "test-lfm3-nv-ops", "src/core/lfm3_nv_ops.sig", &.{
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("sig_math", "src/core/sig_math.sig"),
        importEntry("sig_mem", "src/core/sig_mem.sig"),
        importEntry("gguf", "src/core/gguf.sig"),
        importEntry("lfm3_plan", "src/core/lfm3_plan.sig"),
        importEntry("quantized_linear", "src/core/quantized_linear.sig"),
        importEntry("transformer_ops", "src/core/transformer_ops.sig"),
        importEntry("lfm3_executor", "src/core/lfm3_executor.sig"),
    });
    // LFM3's quantized matrix and quantization kernels on sm_120, in the
    // emulated RTX against quantized_linear, to the bit.
    _ = try addTest(ctx, test_nvidia, "test-lfm3-nv-matrix", "src/core/lfm3_nv_matrix.sig", &.{
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("quantized_linear", "src/core/quantized_linear.sig"),
    });
    // LFM3's forward pass on the RTX: the backend over an nvidia Device,
    // against lfm3_executor on the emulated RTX.
    const lfm3_nv_matrix = try ctx.addModule("lfm3_nv_matrix", "src/core/lfm3_nv_matrix.sig");
    try wire(ctx, lfm3_nv_matrix, "nvidia", "src/nvidia/nvidia.sig");
    try wire(ctx, lfm3_nv_matrix, "quantized_linear", "src/core/quantized_linear.sig");
    const lfm3_nv_ops = try ctx.addModule("lfm3_nv_ops", "src/core/lfm3_nv_ops.sig");
    try wire(ctx, lfm3_nv_ops, "nvidia", "src/nvidia/nvidia.sig");
    try wire(ctx, lfm3_nv_ops, "lfm3_executor", "src/core/lfm3_executor.sig");
    const lfm3_nv = try ctx.addModule("lfm3_nv", "src/core/lfm3_nv.sig");
    try wire(ctx, lfm3_nv, "gguf", "src/core/gguf.sig");
    try wire(ctx, lfm3_nv, "lfm3_plan", "src/core/lfm3_plan.sig");
    try wire(ctx, lfm3_nv, "lfm3_executor", "src/core/lfm3_executor.sig");
    try wire(ctx, lfm3_nv, "quantized_linear", "src/core/quantized_linear.sig");
    try wire(ctx, lfm3_nv, "nvidia", "src/nvidia/nvidia.sig");
    try wire(ctx, lfm3_nv, "lfm3_nv_matrix", "src/core/lfm3_nv_matrix.sig");
    try wire(ctx, lfm3_nv, "lfm3_nv_ops", "src/core/lfm3_nv_ops.sig");
    _ = try addTest(ctx, test_nvidia, "test-lfm3-nv", "tests/test_lfm3_nv.sig", &.{
        importEntry("sig_math", "src/core/sig_math.sig"),
        importEntry("sig_mem", "src/core/sig_mem.sig"),
        importEntry("gguf", "src/core/gguf.sig"),
        importEntry("lfm3_plan", "src/core/lfm3_plan.sig"),
        importEntry("quantized_linear", "src/core/quantized_linear.sig"),
        importEntry("transformer_ops", "src/core/transformer_ops.sig"),
        importEntry("lfm3_executor", "src/core/lfm3_executor.sig"),
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("lfm3_nv_matrix", "src/core/lfm3_nv_matrix.sig"),
        importEntry("lfm3_nv_ops", "src/core/lfm3_nv_ops.sig"),
        importEntry("lfm3_nv", "src/core/lfm3_nv.sig"),
    });
    // LFM3 on the Adreno: the kernels (each against quantized_linear and the
    // executor's arithmetic) and the backend against lfm3_executor.
    const lfm3_gpu_kernels = try ctx.addModule("lfm3_gpu_kernels", "src/core/lfm3_gpu_kernels.sig");
    try wire(ctx, lfm3_gpu_kernels, "adreno", "src/adreno/adreno.sig");
    try wire(ctx, lfm3_gpu_kernels, "quantized_linear", "src/core/quantized_linear.sig");
    const lfm3_gpu = try ctx.addModule("lfm3_gpu", "src/core/lfm3_gpu.sig");
    try wire(ctx, lfm3_gpu, "gguf", "src/core/gguf.sig");
    try wire(ctx, lfm3_gpu, "lfm3_plan", "src/core/lfm3_plan.sig");
    try wire(ctx, lfm3_gpu, "lfm3_executor", "src/core/lfm3_executor.sig");
    try wire(ctx, lfm3_gpu, "quantized_linear", "src/core/quantized_linear.sig");
    try wire(ctx, lfm3_gpu, "adreno", "src/adreno/adreno.sig");
    try wire(ctx, lfm3_gpu, "lfm3_gpu_kernels", "src/core/lfm3_gpu_kernels.sig");
    _ = try addTest(ctx, test_adreno, "test-lfm3-gpu-kernels", "src/core/lfm3_gpu_kernels.sig", &.{
        importEntry("adreno", "src/adreno/adreno.sig"),
        importEntry("amdgpu", "src/amdgpu/amdgpu.sig"),
        importEntry("quantized_linear", "src/core/quantized_linear.sig"),
    });
    _ = try addTest(ctx, test_adreno, "test-lfm3-gpu", "tests/test_lfm3_gpu.sig", &.{
        importEntry("sig_math", "src/core/sig_math.sig"),
        importEntry("sig_mem", "src/core/sig_mem.sig"),
        importEntry("gguf", "src/core/gguf.sig"),
        importEntry("lfm3_plan", "src/core/lfm3_plan.sig"),
        importEntry("quantized_linear", "src/core/quantized_linear.sig"),
        importEntry("transformer_ops", "src/core/transformer_ops.sig"),
        importEntry("lfm3_executor", "src/core/lfm3_executor.sig"),
        importEntry("adreno", "src/adreno/adreno.sig"),
        importEntry("amdgpu", "src/amdgpu/amdgpu.sig"),
        importEntry("lfm3_gpu_kernels", "src/core/lfm3_gpu_kernels.sig"),
        importEntry("lfm3_gpu", "src/core/lfm3_gpu.sig"),
    });
    // (the GPU backends' tests import lfm3_nv_matrix and lfm3_gpu_kernels,
    // so they come after those modules are added: an import registers its
    // name first, and addModule then refuses the duplicate)
    // kir_sm120 and nvidia_device: KIR on the emulated RTX against the
    // interpreter, and against lfm3_nv_matrix's hand-written Q4_K kernel.
    _ = try addTest(ctx, test_gpu, "test-gpu-sm120", "src/gpu/nvidia_device.sig", &.{
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("adreno", "src/adreno/adreno.sig"),
        importEntry("amdgpu", "src/amdgpu/amdgpu.sig"),
        importEntry("lfm3_nv_matrix", "src/core/lfm3_nv_matrix.sig"),
        importEntry("quantized_linear", "src/core/quantized_linear.sig"),
    });
    // The Adreno backend: every KIR op through ir3_emu against the
    // interpreter, and KIR rewrites of lfm3_gpu_kernels' kernels.
    const test_gpu_ir3 = try ctx.addStep("test-gpu-ir3", "Compile KIR for the Adreno and run it in ir3_emu against kir_interp and the hand-written kernels", &noopStep);
    try ctx.addDependency(test_all, test_gpu_ir3);
    _ = try addTest(ctx, test_gpu_ir3, "test-gpu-ir3-kernels", "tests/test_kir_ir3.sig", &.{
        importEntry("gpu", "src/gpu/gpu.sig"),
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("adreno", "src/adreno/adreno.sig"),
        importEntry("amdgpu", "src/amdgpu/amdgpu.sig"),
        importEntry("quantized_linear", "src/core/quantized_linear.sig"),
        importEntry("lfm3_gpu_kernels", "src/core/lfm3_gpu_kernels.sig"),
    });
    // The GPU self-test: every KIR op on a gpu.Device against the
    // interpreter, on the reference device (several caps), the emulated RTX
    // and the emulated Adreno, and a broken device reported, not a crash.
    const test_gpu_selftest = try ctx.addStep("test-gpu-selftest", "Run the GPU self-test (KIR on a Device against the interpreter) on EmuDevice, the emulated RTX and the emulated Adreno", &noopStep);
    try ctx.addDependency(test_all, test_gpu_selftest);
    _ = try addTest(ctx, test_gpu_selftest, "test-gpu-selftest-run", "tests/test_gpu_selftest.sig", &.{
        importEntry("gpu", "src/gpu/gpu.sig"),
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("adreno", "src/adreno/adreno.sig"),
    });
    // LFM3 on any GPU: the KIR kernels (each against quantized_linear and the
    // executor's arithmetic, on the interpreter) and the forward pass over a
    // gpu.Device against lfm3_executor.
    const lfm3_kir = try ctx.addModule("lfm3_kir", "src/core/lfm3_kir.sig");
    try wire(ctx, lfm3_kir, "gpu", "src/gpu/gpu.sig");
    try wire(ctx, lfm3_kir, "quantized_linear", "src/core/quantized_linear.sig");
    const qwen35_kir = try ctx.addModule("qwen35_kir", "src/core/qwen35_kir.sig");
    try wire(ctx, qwen35_kir, "gpu", "src/gpu/gpu.sig");
    try wire(ctx, qwen35_kir, "lfm3_kir", "src/core/lfm3_kir.sig");
    const qwen35_sm120_mma = try ctx.addModule("qwen35_sm120_mma", "src/core/qwen35_sm120_mma.sig");
    try wire(ctx, qwen35_sm120_mma, "gpu", "src/gpu/gpu.sig");
    try wire(ctx, qwen35_sm120_mma, "nvidia", "src/nvidia/nvidia.sig");
    const qwen35_any = try ctx.addModule("qwen35_any", "src/core/qwen35_any.sig");
    try wire(ctx, qwen35_any, "gpu", "src/gpu/gpu.sig");
    try wire(ctx, qwen35_any, "gguf", "src/core/gguf.sig");
    try wire(ctx, qwen35_any, "qwen35_plan", "src/core/qwen35_plan.sig");
    try wire(ctx, qwen35_any, "qwen35_kir", "src/core/qwen35_kir.sig");
    try wire(ctx, qwen35_any, "lfm3_kir", "src/core/lfm3_kir.sig");
    try wire(ctx, qwen35_any, "quantized_linear", "src/core/quantized_linear.sig");
    try wire(ctx, qwen35_any, "sig_math", "src/core/sig_math.sig");
    try wire(ctx, qwen35_any, "qwen35_sm120_mma", "src/core/qwen35_sm120_mma.sig");
    const lfm3_any = try ctx.addModule("lfm3_any", "src/core/lfm3_any.sig");
    try wire(ctx, lfm3_any, "gguf", "src/core/gguf.sig");
    try wire(ctx, lfm3_any, "lfm3_plan", "src/core/lfm3_plan.sig");
    try wire(ctx, lfm3_any, "lfm3_executor", "src/core/lfm3_executor.sig");
    try wire(ctx, lfm3_any, "quantized_linear", "src/core/quantized_linear.sig");
    try wire(ctx, lfm3_any, "gpu", "src/gpu/gpu.sig");
    try wire(ctx, lfm3_any, "lfm3_kir", "src/core/lfm3_kir.sig");
    const lfm3_any_audio = try ctx.addModule("lfm3_any_audio", "src/core/lfm3_any_audio.sig");
    try wire(ctx, lfm3_any_audio, "gguf", "src/core/gguf.sig");
    try wire(ctx, lfm3_any_audio, "gpu", "src/gpu/gpu.sig");
    try wire(ctx, lfm3_any_audio, "lfm3_audio_gen", "src/core/lfm3_audio_gen.sig");
    try wire(ctx, lfm3_any_audio, "lfm3_audio_ops", "src/core/lfm3_audio_ops.sig");
    try wire(ctx, lfm3_any_audio, "lfm3_kir", "src/core/lfm3_kir.sig");
    try wire(ctx, lfm3_any_audio, "lfm3_any", "src/core/lfm3_any.sig");
    const test_lfm3_any = try ctx.addStep("test-lfm3-any", "Execute LFM3's KIR kernels and its any-GPU forward pass against the CPU", &noopStep);
    try ctx.addDependency(test_all, test_lfm3_any);
    _ = try addTest(ctx, test_lfm3_any, "test-lfm3-kir", "src/core/lfm3_kir.sig", &.{
        importEntry("gpu", "src/gpu/gpu.sig"),
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("adreno", "src/adreno/adreno.sig"),
        importEntry("sig_math", "src/core/sig_math.sig"),
        importEntry("quantized_linear", "src/core/quantized_linear.sig"),
    });
    // (a GPU's row dot products against the CPU's, before it is trusted)
    const lfm3_rows = try ctx.addModule("lfm3_rows", "src/core/lfm3_rows.sig");
    try wire(ctx, lfm3_rows, "gpu", "src/gpu/gpu.sig");
    try wire(ctx, lfm3_rows, "lfm3_kir", "src/core/lfm3_kir.sig");
    try wire(ctx, lfm3_rows, "quantized_linear", "src/core/quantized_linear.sig");
    _ = try addTest(ctx, test_lfm3_any, "test-lfm3-rows", "src/core/lfm3_rows.sig", &.{
        importEntry("gpu", "src/gpu/gpu.sig"),
        importEntry("lfm3_kir", "src/core/lfm3_kir.sig"),
        importEntry("quantized_linear", "src/core/quantized_linear.sig"),
    });
    _ = try addTest(ctx, test_lfm3_any, "test-lfm3-any-forward", "tests/test_lfm3_any.sig", &.{
        importEntry("sig_math", "src/core/sig_math.sig"),
        importEntry("sig_mem", "src/core/sig_mem.sig"),
        importEntry("gguf", "src/core/gguf.sig"),
        importEntry("lfm3_plan", "src/core/lfm3_plan.sig"),
        importEntry("quantized_linear", "src/core/quantized_linear.sig"),
        importEntry("transformer_ops", "src/core/transformer_ops.sig"),
        importEntry("lfm3_executor", "src/core/lfm3_executor.sig"),
        importEntry("gpu", "src/gpu/gpu.sig"),
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("adreno", "src/adreno/adreno.sig"),
        importEntry("lfm3_kir", "src/core/lfm3_kir.sig"),
        importEntry("lfm3_any", "src/core/lfm3_any.sig"),
        importEntry("lfm3_audio_ops", "src/core/lfm3_audio_ops.sig"),
        importEntry("lfm3_audio_gen", "src/core/lfm3_audio_gen.sig"),
        importEntry("lfm3_any_audio", "src/core/lfm3_any_audio.sig"),
    });
    // d1's host runner (its `emu` mode runs d1's passes through lfm3_any on
    // the emulated GPU: after the modules it names).
    _ = try ctx.addCompileStep(.{
        .source_path = "tools/d1_run.sig",
        .output_name = "d1-run",
        .cache_dir = ctx.cache_dir[0..ctx.cache_dir_len],
        .optimize = ctx.optimize,
        .target = null,
        .compiler_path = "",
        .imports = &.{
            importEntry("gguf", "src/core/gguf.sig"),
            importEntry("lfm3_plan", "src/core/lfm3_plan.sig"),
            importEntry("lfm3_executor", "src/core/lfm3_executor.sig"),
            importEntry("lfm3_tokenizer", "src/core/lfm3_tokenizer.sig"),
            importEntry("tokenizer_index", "src/core/tokenizer_index.sig"),
            importEntry("worker_thread", "src/platform/worker_thread.sig"),
            importEntry("sig_process", process_source),
            importEntry("d1_system_one", "src/core/d1_system_one.sig"),
            importEntry("gpu", "src/gpu/gpu.sig"),
            importEntry("lfm3_any", "src/core/lfm3_any.sig"),
            importEntry("page_region", "src/platform/page_region.sig"),
        },
    });
    // brainbench: LFM3's brain on the real GPU behind /dev/dxg (WSL), its
    // weights in VRAM without a CPU view: checked against the CPU, prompt
    // reading and decode timed, a step and a prompt chunk profiled.
    _ = try ctx.addCompileStep(.{
        .source_path = "tools/brainbench.sig",
        .output_name = "brainbench",
        .cache_dir = ctx.cache_dir[0..ctx.cache_dir_len],
        .optimize = ctx.optimize,
        .target = null,
        .compiler_path = "",
        .imports = &.{
            importEntry("gguf", "src/core/gguf.sig"),
            importEntry("gpu", "src/gpu/gpu.sig"),
            importEntry("dxg", "src/dxg/dxg.sig"),
            importEntry("lfm3_plan", "src/core/lfm3_plan.sig"),
            importEntry("lfm3_executor", "src/core/lfm3_executor.sig"),
            importEntry("lfm3_any", "src/core/lfm3_any.sig"),
        },
    });
    // drawbench: a Direct3D 6 game's frame through gfxapi's engine on the
    // real GPU behind /dev/dxg (WSL), the 3D engine on: each draw's cost on
    // the CPU and the GPU, and the frame's readback.
    _ = try ctx.addCompileStep(.{
        .source_path = "tools/drawbench.sig",
        .output_name = "drawbench",
        .cache_dir = ctx.cache_dir[0..ctx.cache_dir_len],
        .optimize = ctx.optimize,
        .target = null,
        .compiler_path = "",
        .imports = &.{
            importEntry("gpu", "src/gpu/gpu.sig"),
            importEntry("dxg", "src/dxg/dxg.sig"),
            importEntry("gfxapi", "src/gfxapi/gfxapi.sig"),
        },
    });
    // mrtfault: a G-buffer pass's draw (five targets, one of floats, a
    // float depth image, many triangles) through gfxapi's engine on the
    // real GPU behind /dev/dxg (WSL), the emulated RTX or the CPU: a fault
    // the emulator does not show, found and named.
    _ = try ctx.addCompileStep(.{
        .source_path = "tools/mrtfault.sig",
        .output_name = "mrtfault",
        .cache_dir = ctx.cache_dir[0..ctx.cache_dir_len],
        .optimize = ctx.optimize,
        .target = null,
        .compiler_path = "",
        .imports = &.{
            importEntry("gpu", "src/gpu/gpu.sig"),
            importEntry("dxg", "src/dxg/dxg.sig"),
            importEntry("gfxapi", "src/gfxapi/gfxapi.sig"),
            importEntry("nvidia", "src/nvidia/nvidia.sig"),
        },
    });
    // voicebench: LFM3-Audio's depthformer on the real GPU behind /dev/dxg
    // (WSL), its weights in VRAM without a CPU view, timed and profiled.
    _ = try ctx.addCompileStep(.{
        .source_path = "tools/voicebench.sig",
        .output_name = "voicebench",
        .cache_dir = ctx.cache_dir[0..ctx.cache_dir_len],
        .optimize = ctx.optimize,
        .target = null,
        .compiler_path = "",
        .imports = &.{
            importEntry("gguf", "src/core/gguf.sig"),
            importEntry("gpu", "src/gpu/gpu.sig"),
            importEntry("dxg", "src/dxg/dxg.sig"),
            importEntry("lfm3_audio_gen", "src/core/lfm3_audio_gen.sig"),
            importEntry("lfm3_any", "src/core/lfm3_any.sig"),
            importEntry("lfm3_any_audio", "src/core/lfm3_any_audio.sig"),
        },
    });
    // LFM3-Audio's hearing encoder on any GPU (lfm3_any_hear, its kernels in
    // lfm3_kir_hear) against lfm3_audio_encoder; the new kernels on the
    // emulated RTX and Adreno against the interpreter.
    const lfm3_kir_hear = try ctx.addModule("lfm3_kir_hear", "src/core/lfm3_kir_hear.sig");
    try wire(ctx, lfm3_kir_hear, "gpu", "src/gpu/gpu.sig");
    try wire(ctx, lfm3_kir_hear, "lfm3_kir", "src/core/lfm3_kir.sig");
    const lfm3_any_hear = try ctx.addModule("lfm3_any_hear", "src/core/lfm3_any_hear.sig");
    try wire(ctx, lfm3_any_hear, "gguf", "src/core/gguf.sig");
    try wire(ctx, lfm3_any_hear, "gpu", "src/gpu/gpu.sig");
    try wire(ctx, lfm3_any_hear, "lfm3_audio_encoder", "src/core/lfm3_audio_encoder.sig");
    try wire(ctx, lfm3_any_hear, "lfm3_audio_ops", "src/core/lfm3_audio_ops.sig");
    try wire(ctx, lfm3_any_hear, "lfm3_kir", "src/core/lfm3_kir.sig");
    try wire(ctx, lfm3_any_hear, "lfm3_kir_hear", "src/core/lfm3_kir_hear.sig");
    try wire(ctx, lfm3_any_hear, "lfm3_any", "src/core/lfm3_any.sig");
    const test_lfm3_hear = try ctx.addStep("test-lfm3-hear", "Execute LFM3-Audio's hearing encoder on any GPU against the CPU's", &noopStep);
    try ctx.addDependency(test_all, test_lfm3_hear);
    _ = try addTest(ctx, test_lfm3_hear, "test-lfm3-hear-encoder", "tests/test_lfm3_hear.sig", &.{
        importEntry("sig_math", "src/core/sig_math.sig"),
        importEntry("sig_mem", "src/core/sig_mem.sig"),
        importEntry("gguf", "src/core/gguf.sig"),
        importEntry("lfm3_plan", "src/core/lfm3_plan.sig"),
        importEntry("quantized_linear", "src/core/quantized_linear.sig"),
        importEntry("transformer_ops", "src/core/transformer_ops.sig"),
        importEntry("lfm3_executor", "src/core/lfm3_executor.sig"),
        importEntry("gpu", "src/gpu/gpu.sig"),
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("adreno", "src/adreno/adreno.sig"),
        importEntry("lfm3_kir", "src/core/lfm3_kir.sig"),
        importEntry("lfm3_any", "src/core/lfm3_any.sig"),
        importEntry("lfm3_audio_ops", "src/core/lfm3_audio_ops.sig"),
        importEntry("lfm3_audio_mel", "src/core/lfm3_audio_mel.sig"),
        importEntry("lfm3_audio_encoder", "src/core/lfm3_audio_encoder.sig"),
        importEntry("lfm3_kir_hear", "src/core/lfm3_kir_hear.sig"),
        importEntry("lfm3_any_hear", "src/core/lfm3_any_hear.sig"),
    });

    // LFM3-Audio's speech codec on any GPU (up to its polar spectrum): its
    // KIR kernels and the codec over a gpu.Device against lfm3_audio_gen.
    const lfm3_kir_codec = try ctx.addModule("lfm3_kir_codec", "src/core/lfm3_kir_codec.sig");
    try wire(ctx, lfm3_kir_codec, "gpu", "src/gpu/gpu.sig");
    try wire(ctx, lfm3_kir_codec, "lfm3_kir", "src/core/lfm3_kir.sig");
    const lfm3_any_codec = try ctx.addModule("lfm3_any_codec", "src/core/lfm3_any_codec.sig");
    try wire(ctx, lfm3_any_codec, "gguf", "src/core/gguf.sig");
    try wire(ctx, lfm3_any_codec, "gpu", "src/gpu/gpu.sig");
    try wire(ctx, lfm3_any_codec, "lfm3_audio_gen", "src/core/lfm3_audio_gen.sig");
    try wire(ctx, lfm3_any_codec, "lfm3_audio_ops", "src/core/lfm3_audio_ops.sig");
    try wire(ctx, lfm3_any_codec, "lfm3_kir", "src/core/lfm3_kir.sig");
    try wire(ctx, lfm3_any_codec, "lfm3_kir_codec", "src/core/lfm3_kir_codec.sig");
    try wire(ctx, lfm3_any_codec, "lfm3_any", "src/core/lfm3_any.sig");
    const test_lfm3_codec = try ctx.addStep("test-lfm3-codec", "Execute LFM3-Audio's codec kernels and its any-GPU codec against the CPU", &noopStep);
    try ctx.addDependency(test_all, test_lfm3_codec);
    _ = try addTest(ctx, test_lfm3_codec, "test-lfm3-codec-run", "tests/test_lfm3_codec.sig", &.{
        importEntry("sig_math", "src/core/sig_math.sig"),
        importEntry("sig_mem", "src/core/sig_mem.sig"),
        importEntry("gguf", "src/core/gguf.sig"),
        importEntry("lfm3_plan", "src/core/lfm3_plan.sig"),
        importEntry("quantized_linear", "src/core/quantized_linear.sig"),
        importEntry("transformer_ops", "src/core/transformer_ops.sig"),
        importEntry("lfm3_executor", "src/core/lfm3_executor.sig"),
        importEntry("gpu", "src/gpu/gpu.sig"),
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("adreno", "src/adreno/adreno.sig"),
        importEntry("lfm3_kir", "src/core/lfm3_kir.sig"),
        importEntry("lfm3_any", "src/core/lfm3_any.sig"),
        importEntry("lfm3_audio_ops", "src/core/lfm3_audio_ops.sig"),
        importEntry("lfm3_audio_gen", "src/core/lfm3_audio_gen.sig"),
        importEntry("lfm3_kir_codec", "src/core/lfm3_kir_codec.sig"),
        importEntry("lfm3_any_codec", "src/core/lfm3_any_codec.sig"),
    });
    // speechbench: LFM3-Audio speaking a line on the real GPU behind
    // /dev/dxg (WSL), against the CPU frame by frame, each side's speech
    // to a WAV.
    _ = try ctx.addCompileStep(.{
        .source_path = "tools/speechbench.sig",
        .output_name = "speechbench",
        .cache_dir = ctx.cache_dir[0..ctx.cache_dir_len],
        .optimize = ctx.optimize,
        .target = null,
        .compiler_path = "",
        .imports = &.{
            importEntry("gguf", "src/core/gguf.sig"),
            importEntry("gpu", "src/gpu/gpu.sig"),
            importEntry("dxg", "src/dxg/dxg.sig"),
            importEntry("lfm3_plan", "src/core/lfm3_plan.sig"),
            importEntry("lfm3_executor", "src/core/lfm3_executor.sig"),
            importEntry("lfm3_any", "src/core/lfm3_any.sig"),
            importEntry("lfm3_any_audio", "src/core/lfm3_any_audio.sig"),
            importEntry("lfm3_any_codec", "src/core/lfm3_any_codec.sig"),
            importEntry("lfm3_audio_gen", "src/core/lfm3_audio_gen.sig"),
            importEntry("lfm3_tokenizer", "src/core/lfm3_tokenizer.sig"),
            importEntry("tokenizer_index", "src/core/tokenizer_index.sig"),
        },
    });
    // The Intel backend: every KIR op on the emulated GPUs, Gen8 to Gen12,
    // against the interpreter, and the GPU self-test on each.
    const test_gpu_eu = try ctx.addStep("test-gpu-eu", "Compile KIR for Intel's Gen8 to Gen12 and run it on their emulators against kir_interp", &noopStep);
    try ctx.addDependency(test_all, test_gpu_eu);
    _ = try addTest(ctx, test_gpu_eu, "test-gpu-eu-kernels", "tests/test_kir_eu.sig", &.{
        importEntry("gpu", "src/gpu/gpu.sig"),
        importEntry("intel", "src/intel/intel.sig"),
    });
    // The AMD backend: every KIR op through gcn3_emu against the interpreter.
    const test_gpu_gcn4 = try ctx.addStep("test-gpu-gcn4", "Compile KIR for GCN 4 (gfx803) and run it in gcn3_emu against kir_interp", &noopStep);
    try ctx.addDependency(test_all, test_gpu_gcn4);
    _ = try addTest(ctx, test_gpu_gcn4, "test-gpu-gcn4-kernels", "tests/test_kir_gcn4.sig", &.{
        importEntry("gpu", "src/gpu/gpu.sig"),
        importEntry("nvidia", "src/nvidia/nvidia.sig"),
        importEntry("adreno", "src/adreno/adreno.sig"),
        importEntry("amdgpu", "src/amdgpu/amdgpu.sig"),
    });

    const tts_gpu = try ctx.addModule("tts_gpu", "src/tts/gpu.sig");
    try wire(ctx, tts_gpu, "tts_model_container", "src/tts/model_container.sig");
    try wire(ctx, tts_gpu, "quantized_linear", "src/core/quantized_linear.sig");
    try wire(ctx, tts_gpu, "matmul_cuda", "src/matmul/cuda.sig");

    const tts_talker_native_plan = try ctx.addModule("tts_talker_native_plan", "src/tts/talker_native_plan.sig");
    try wire(ctx, tts_talker_native_plan, "tts_model_container", "src/tts/model_container.sig");
    try wire(ctx, tts_talker_native_plan, "tts_talker_plan", "src/tts/talker_plan.sig");

    const tts_talker_backend = try ctx.addModule("tts_talker_backend", "src/tts/talker_backend.sig");
    try wire(ctx, tts_talker_backend, "tts_model_container", "src/tts/model_container.sig");
    try wire(ctx, tts_talker_backend, "quantized_linear", "src/core/quantized_linear.sig");
    try wire(ctx, tts_talker_backend, "tts_gpu", "src/tts/gpu.sig");

    const tts_kernels = try ctx.addModule("tts_kernels", "src/tts/kernels.sig");
    try wire(ctx, tts_kernels, "matmul_cuda", "src/matmul/cuda.sig");
    try wire(ctx, tts_kernels, "quantized_linear", "src/core/quantized_linear.sig");
    try wire(ctx, tts_kernels, "tts_model_container", "src/tts/model_container.sig");

    const tts_talker_executor = try ctx.addModule("tts_talker_executor", "src/tts/talker_executor.sig");
    try wire(ctx, tts_talker_executor, "tts_talker_plan", "src/tts/talker_plan.sig");
    try wire(ctx, tts_talker_executor, "tts_talker_backend", "src/tts/talker_backend.sig");
    try wire(ctx, tts_talker_executor, "transformer_ops", "src/core/transformer_ops.sig");
    try wire(ctx, tts_talker_executor, "tts_kernels", "src/tts/kernels.sig");

    const tts_sampler = try ctx.addModule("tts_sampler", "src/tts/sampler.sig");
    try wire(ctx, tts_sampler, "tts_talker_plan", "src/tts/talker_plan.sig");

    const tts_synth = try ctx.addModule("tts_synth", "src/tts/synth.sig");
    try wire(ctx, tts_synth, "tts_talker_plan", "src/tts/talker_plan.sig");
    try wire(ctx, tts_synth, "tts_talker_backend", "src/tts/talker_backend.sig");
    try wire(ctx, tts_synth, "tts_talker_executor", "src/tts/talker_executor.sig");
    try wire(ctx, tts_synth, "tts_sampler", "src/tts/sampler.sig");

    const tts_codec_plan = try ctx.addModule("tts_codec_plan", "src/tts/codec_plan.sig");
    try wire(ctx, tts_codec_plan, "tts_model_container", "src/tts/model_container.sig");

    const tts_codec_backend = try ctx.addModule("tts_codec_backend", "src/tts/codec_backend.sig");
    try wire(ctx, tts_codec_backend, "tts_model_container", "src/tts/model_container.sig");
    try wire(ctx, tts_codec_backend, "quantized_linear", "src/core/quantized_linear.sig");
    try wire(ctx, tts_codec_backend, "tts_gpu", "src/tts/gpu.sig");

    const tts_codec_transformer = try ctx.addModule("tts_codec_transformer", "src/tts/codec_transformer.sig");
    try wire(ctx, tts_codec_transformer, "tts_model_container", "src/tts/model_container.sig");
    try wire(ctx, tts_codec_transformer, "tts_codec_plan", "src/tts/codec_plan.sig");
    try wire(ctx, tts_codec_transformer, "tts_codec_backend", "src/tts/codec_backend.sig");

    // Kokoro-82M speech on the CPU. The model contract needs the published
    // files (KOKORO_DIR) and says when it was skipped.
    const tts_kokoro = try ctx.addModule("tts_kokoro", "src/tts/kokoro/root.sig");
    try wire(ctx, tts_kokoro, "safetensors", "src/core/safetensors.sig");
    _ = try addTest(ctx, test_all, "test-kokoro", "src/tts/kokoro/root.sig", &.{importEntry("safetensors", "src/core/safetensors.sig")});
    _ = try addContract(ctx, test_all, "contract-kokoro", "tests/test_kokoro.sig", &.{importEntry("tts_kokoro", "src/tts/kokoro/root.sig")});
    _ = try addContract(ctx, test_all, "contract-kokoro-model", "tests/test_kokoro_model.sig", &.{ importEntry("tts_kokoro", "src/tts/kokoro/root.sig"), importEntry("safetensors", "src/core/safetensors.sig") });
    const kokoro_imports = [_]sig_build.Import_Entry{
        importEntry("tts_kokoro", "src/tts/kokoro/root.sig"),
        importEntry("safetensors", "src/core/safetensors.sig"),
        importEntry("worker_thread", "src/platform/worker_thread.sig"),
        importEntry("wav", "src/core/wav.sig"),
        importEntry("inflate", "src/core/inflate.sig"),
        importEntry("sig_process", process_source),
    };
    inline for (.{ .{ "kokoro-run", "tools/kokoro_run.sig" }, .{ "kokoro-lang", "tools/kokoro_lang.sig" } }) |tool| {
        _ = try ctx.addCompileStep(.{
            .source_path = tool[1],
            .output_name = tool[0],
            .cache_dir = ctx.cache_dir[0..ctx.cache_dir_len],
            .optimize = ctx.optimize,
            .target = null,
            .compiler_path = "",
            .imports = &kokoro_imports,
        });
    }

    const tts_vocoder = try ctx.addModule("tts_vocoder", "src/tts/vocoder.sig");
    try wire(ctx, tts_vocoder, "tts_model_container", "src/tts/model_container.sig");
    try wire(ctx, tts_vocoder, "tts_codec_plan", "src/tts/codec_plan.sig");
    try wire(ctx, tts_vocoder, "tts_codec_backend", "src/tts/codec_backend.sig");

    const tts_codec = try ctx.addModule("tts_codec", "src/tts/codec.sig");
    try wire(ctx, tts_codec, "tts_model_container", "src/tts/model_container.sig");
    try wire(ctx, tts_codec, "tts_codec_plan", "src/tts/codec_plan.sig");
    try wire(ctx, tts_codec, "tts_codec_transformer", "src/tts/codec_transformer.sig");
    try wire(ctx, tts_codec, "tts_vocoder", "src/tts/vocoder.sig");

    const tts = try ctx.addModule("tts", "src/tts/root.sig");
    inline for (.{
        .{ "tts_model_container", "src/tts/model_container.sig" },
        .{ "tts_talker_plan", "src/tts/talker_plan.sig" },
        .{ "tts_talker_native_plan", "src/tts/talker_native_plan.sig" },
        .{ "tts_talker_backend", "src/tts/talker_backend.sig" },
        .{ "tts_talker_executor", "src/tts/talker_executor.sig" },
        .{ "tts_sampler", "src/tts/sampler.sig" },
        .{ "tts_synth", "src/tts/synth.sig" },
        .{ "tts_codec_plan", "src/tts/codec_plan.sig" },
        .{ "tts_codec_backend", "src/tts/codec_backend.sig" },
        .{ "tts_codec_transformer", "src/tts/codec_transformer.sig" },
        .{ "tts_vocoder", "src/tts/vocoder.sig" },
        .{ "tts_codec", "src/tts/codec.sig" },
    }) |pair| try wire(ctx, tts, pair[0], pair[1]);

    // Per-module TTS tests. Each root seeds its direct imports; the runner
    // walks each registered module's own wired imports transitively.
    _ = try addTest(ctx, test_all, "test-tts-model-container", "src/tts/model_container.sig", &.{});
    _ = try addTest(ctx, test_all, "test-tts-talker-plan", "src/tts/talker_plan.sig", &.{});
    _ = try addTest(ctx, test_all, "test-tts-talker-native-plan", "src/tts/talker_native_plan.sig", &.{
        importEntry("tts_model_container", "src/tts/model_container.sig"),
        importEntry("tts_talker_plan", "src/tts/talker_plan.sig"),
    });
    _ = try addTest(ctx, test_all, "test-tts-gpu", "src/tts/gpu.sig", &.{
        importEntry("tts_model_container", "src/tts/model_container.sig"),
        importEntry("quantized_linear", "src/core/quantized_linear.sig"),
        importEntry("matmul_cuda", "src/matmul/cuda.sig"),
    });
    _ = try addTest(ctx, test_all, "test-tts-talker-backend", "src/tts/talker_backend.sig", &.{
        importEntry("tts_model_container", "src/tts/model_container.sig"),
        importEntry("quantized_linear", "src/core/quantized_linear.sig"),
        importEntry("tts_gpu", "src/tts/gpu.sig"),
        importEntry("matmul_cuda", "src/matmul/cuda.sig"),
    });
    _ = try addTest(ctx, test_all, "test-tts-talker-executor", "src/tts/talker_executor.sig", &.{
        importEntry("tts_talker_plan", "src/tts/talker_plan.sig"),
        importEntry("tts_talker_backend", "src/tts/talker_backend.sig"),
        importEntry("transformer_ops", "src/core/transformer_ops.sig"),
    });
    _ = try addTest(ctx, test_all, "test-tts-sampler", "src/tts/sampler.sig", &.{
        importEntry("tts_talker_plan", "src/tts/talker_plan.sig"),
    });
    _ = try addTest(ctx, test_all, "test-tts-synth", "src/tts/synth.sig", &.{
        importEntry("tts_talker_plan", "src/tts/talker_plan.sig"),
        importEntry("tts_talker_backend", "src/tts/talker_backend.sig"),
        importEntry("tts_talker_executor", "src/tts/talker_executor.sig"),
        importEntry("tts_sampler", "src/tts/sampler.sig"),
    });
    _ = try addTest(ctx, test_all, "test-tts-codec-plan", "src/tts/codec_plan.sig", &.{
        importEntry("tts_model_container", "src/tts/model_container.sig"),
    });
    _ = try addTest(ctx, test_all, "test-tts-codec-backend", "src/tts/codec_backend.sig", &.{
        importEntry("tts_model_container", "src/tts/model_container.sig"),
        importEntry("quantized_linear", "src/core/quantized_linear.sig"),
        importEntry("tts_gpu", "src/tts/gpu.sig"),
        importEntry("matmul_cuda", "src/matmul/cuda.sig"),
    });
    _ = try addTest(ctx, test_all, "test-tts-codec-transformer", "src/tts/codec_transformer.sig", &.{
        importEntry("tts_model_container", "src/tts/model_container.sig"),
        importEntry("tts_codec_plan", "src/tts/codec_plan.sig"),
        importEntry("tts_codec_backend", "src/tts/codec_backend.sig"),
    });
    _ = try addTest(ctx, test_all, "test-tts-vocoder", "src/tts/vocoder.sig", &.{
        importEntry("tts_model_container", "src/tts/model_container.sig"),
        importEntry("tts_codec_plan", "src/tts/codec_plan.sig"),
        importEntry("tts_codec_backend", "src/tts/codec_backend.sig"),
    });
    _ = try addTest(ctx, test_all, "test-tts-codec", "src/tts/codec.sig", &.{
        importEntry("tts_model_container", "src/tts/model_container.sig"),
        importEntry("tts_codec_plan", "src/tts/codec_plan.sig"),
        importEntry("tts_codec_transformer", "src/tts/codec_transformer.sig"),
        importEntry("tts_vocoder", "src/tts/vocoder.sig"),
    });

    // ── LSP modules (Layer 0 — reusable Language Server Protocol building
    //    blocks; pure, no allocator, no runtime std I/O). Registered under the
    //    import names the modules use so the runner resolves the transitive
    //    closure; a coarse `lsp` module re-exports them all. ──
    _ = try ctx.addModule("jwrite", "src/lsp/jwrite.sig");
    _ = try ctx.addModule("document", "src/lsp/document.sig");
    _ = try ctx.addModule("position", "src/lsp/position.sig");
    _ = try ctx.addModule("symbols", "src/lsp/symbols.sig");
    const lsp_message = try ctx.addModule("message", "src/lsp/message.sig");
    try wire(ctx, lsp_message, "json", "src/core/json.sig");
    const lsp_server = try ctx.addModule("server", "src/lsp/server.sig");
    try wire(ctx, lsp_server, "json", "src/core/json.sig");
    try wire(ctx, lsp_server, "message", "src/lsp/message.sig");
    try wire(ctx, lsp_server, "jwrite", "src/lsp/jwrite.sig");
    try wire(ctx, lsp_server, "document", "src/lsp/document.sig");
    try wire(ctx, lsp_server, "position", "src/lsp/position.sig");
    try wire(ctx, lsp_server, "symbols", "src/lsp/symbols.sig");
    const lsp_loop = try ctx.addModule("loop", "src/lsp/loop.sig");
    try wire(ctx, lsp_loop, "message", "src/lsp/message.sig");
    try wire(ctx, lsp_loop, "server", "src/lsp/server.sig");
    const lsp = try ctx.addModule("lsp", "src/lsp/root.sig");
    try wire(ctx, lsp, "message", "src/lsp/message.sig");
    try wire(ctx, lsp, "jwrite", "src/lsp/jwrite.sig");
    try wire(ctx, lsp, "document", "src/lsp/document.sig");
    try wire(ctx, lsp, "position", "src/lsp/position.sig");
    try wire(ctx, lsp, "symbols", "src/lsp/symbols.sig");
    try wire(ctx, lsp, "server", "src/lsp/server.sig");
    try wire(ctx, lsp, "loop", "src/lsp/loop.sig");

    // LSP module tests. Each test root seeds its direct imports; the runner
    // walks each registered module's own wired imports transitively.
    _ = try addTest(ctx, test_all, "test-lsp-jwrite", "src/lsp/jwrite.sig", &.{});
    _ = try addTest(ctx, test_all, "test-lsp-document", "src/lsp/document.sig", &.{});
    _ = try addTest(ctx, test_all, "test-lsp-position", "src/lsp/position.sig", &.{});
    _ = try addTest(ctx, test_all, "test-lsp-symbols", "src/lsp/symbols.sig", &.{});
    _ = try addTest(ctx, test_all, "test-lsp-message", "src/lsp/message.sig", &.{
        importEntry("json", "src/core/json.sig"),
    });
    _ = try addTest(ctx, test_all, "test-lsp-server", "src/lsp/server.sig", &.{
        importEntry("json", "src/core/json.sig"),
        importEntry("message", "src/lsp/message.sig"),
        importEntry("jwrite", "src/lsp/jwrite.sig"),
        importEntry("document", "src/lsp/document.sig"),
        importEntry("position", "src/lsp/position.sig"),
        importEntry("symbols", "src/lsp/symbols.sig"),
    });

    // Platform modules used by the portable and transport layers. The native
    // build host selects the same source split as the transitional graph.
    // (win32 / win32_path are registered up in the crypto block so the TLS
    // client's early test import interns the same canonical module.)
    // tls_client needs win32 for its Winsock transport.
    try wire(ctx, tls_client, "win32", win32_path);
    _ = try ctx.addModule("gl", "src/platform/gl.sig");

    // ── Network modules (Layer 0: pure computation, freestanding) ──
    _ = try ctx.addModule("net_checksum", "src/net/checksum.sig");
    _ = try ctx.addModule("net_ethernet", "src/net/ethernet.sig");
    _ = try ctx.addModule("net_interface", "src/net/interface.sig");

    const net_ipv4 = try ctx.addModule("net_ipv4", "src/net/ipv4.sig");
    try wire(ctx, net_ipv4, "net_checksum", "src/net/checksum.sig");

    const net_arp = try ctx.addModule("net_arp", "src/net/arp.sig");
    try wire(ctx, net_arp, "net_ethernet", "src/net/ethernet.sig");
    try wire(ctx, net_arp, "net_interface", "src/net/interface.sig");

    const net_icmp = try ctx.addModule("net_icmp", "src/net/icmp.sig");
    try wire(ctx, net_icmp, "net_checksum", "src/net/checksum.sig");
    try wire(ctx, net_icmp, "net_ipv4", "src/net/ipv4.sig");

    const net_udp = try ctx.addModule("net_udp", "src/net/udp.sig");
    try wire(ctx, net_udp, "net_checksum", "src/net/checksum.sig");
    try wire(ctx, net_udp, "net_ipv4", "src/net/ipv4.sig");

    const net_tcp = try ctx.addModule("net_tcp", "src/net/tcp.sig");
    try wire(ctx, net_tcp, "net_checksum", "src/net/checksum.sig");
    try wire(ctx, net_tcp, "net_ipv4", "src/net/ipv4.sig");

    const net_dhcp = try ctx.addModule("net_dhcp", "src/net/dhcp.sig");
    try wire(ctx, net_dhcp, "net_ethernet", "src/net/ethernet.sig");
    try wire(ctx, net_dhcp, "net_ipv4", "src/net/ipv4.sig");
    try wire(ctx, net_dhcp, "net_udp", "src/net/udp.sig");
    try wire(ctx, net_dhcp, "net_checksum", "src/net/checksum.sig");

    const net_dns = try ctx.addModule("net_dns", "src/net/dns.sig");
    try wire(ctx, net_dns, "net_udp", "src/net/udp.sig");
    try wire(ctx, net_dns, "net_ipv4", "src/net/ipv4.sig");

    const net_http = try ctx.addModule("net_http", "src/net/http.sig");
    try wire(ctx, net_http, "net_tcp", "src/net/tcp.sig");

    // Net module tests — each module tested individually with its own imports resolved
    _ = try addTest(ctx, test_all, "test-net-checksum", "src/net/checksum.sig", &.{});
    _ = try addTest(ctx, test_all, "test-net-ethernet", "src/net/ethernet.sig", &.{});
    _ = try addTest(ctx, test_all, "test-net-i219", "src/net/i219.sig", &.{});

    // Hyper-V guest support: VMBus and the synthetic devices over it (each
    // file imports vmbus.sig beside it)
    _ = try addTest(ctx, test_all, "test-hyperv-vmbus", "src/hyperv/vmbus.sig", &.{});
    _ = try addTest(ctx, test_all, "test-hyperv-keyboard", "src/hyperv/keyboard.sig", &.{});
    _ = try addTest(ctx, test_all, "test-hyperv-mouse", "src/hyperv/mouse.sig", &.{});
    _ = try addTest(ctx, test_all, "test-hyperv-storage", "src/hyperv/storage.sig", &.{});
    _ = try addTest(ctx, test_all, "test-hyperv-network", "src/hyperv/network.sig", &.{});
    _ = try addTest(ctx, test_all, "test-hyperv-gpu", "src/hyperv/gpu.sig", &.{});
    _ = try addTest(ctx, test_all, "test-hyperv-pci", "src/hyperv/pci.sig", &.{});
    _ = try addTest(ctx, test_all, "test-net-ipv4", "src/net/ipv4.sig", &.{
        importEntry("net_checksum", "src/net/checksum.sig"),
    });
    _ = try addTest(ctx, test_all, "test-net-arp", "src/net/arp.sig", &.{
        importEntry("net_ethernet", "src/net/ethernet.sig"),
        importEntry("net_interface", "src/net/interface.sig"),
    });
    _ = try addTest(ctx, test_all, "test-net-icmp", "src/net/icmp.sig", &.{
        importEntry("net_checksum", "src/net/checksum.sig"),
        importEntry("net_ipv4", "src/net/ipv4.sig"),
    });
    _ = try addTest(ctx, test_all, "test-net-udp", "src/net/udp.sig", &.{
        importEntry("net_checksum", "src/net/checksum.sig"),
        importEntry("net_ipv4", "src/net/ipv4.sig"),
    });
    _ = try addTest(ctx, test_all, "test-net-tcp", "src/net/tcp.sig", &.{
        importEntry("net_checksum", "src/net/checksum.sig"),
        importEntry("net_ipv4", "src/net/ipv4.sig"),
    });
    _ = try addTest(ctx, test_all, "test-net-dns", "src/net/dns.sig", &.{
        importEntry("net_udp", "src/net/udp.sig"),
        importEntry("net_ipv4", "src/net/ipv4.sig"),
    });
    _ = try addTest(ctx, test_all, "test-net-dhcp", "src/net/dhcp.sig", &.{
        importEntry("net_ethernet", "src/net/ethernet.sig"),
        importEntry("net_ipv4", "src/net/ipv4.sig"),
        importEntry("net_udp", "src/net/udp.sig"),
        importEntry("net_checksum", "src/net/checksum.sig"),
    });
    const window = try ctx.addModule("window", "src/platform/window.sig");
    try wire(ctx, window, "win32", win32_path);
    try wire(ctx, window, "gl", "src/platform/gl.sig");
    const timer = try ctx.addModule("timer", "src/platform/timer.sig");
    try wire(ctx, timer, "win32", win32_path);
    const seqlock = try ctx.addModule("seqlock", "src/platform/seqlock.sig");
    try wire(ctx, seqlock, "win32", win32_path);
    const crypto = try ctx.addModule("crypto", "src/platform/crypto.sig");
    try wire(ctx, crypto, "win32", win32_path);
    const file_io = try ctx.addModule("file_io", "src/platform/file.sig");
    try wire(ctx, file_io, "win32", win32_path);
    const threading = try ctx.addModule("threading", "src/platform/thread/run.sig");
    try wire(ctx, threading, "win32", win32_path);
    const logging = try ctx.addModule("logging", "src/platform/log/run.sig");
    try wire(ctx, logging, "win32", win32_path);
    try wire(ctx, logging, "core", "src/core/root.sig");
    const input = try ctx.addModule("input", "src/platform/input/run.sig");
    try wire(ctx, input, "win32", win32_path);
    try wire(ctx, input, "gl", "src/platform/gl.sig");
    try wire(ctx, input, "logging", "src/platform/log/run.sig");
    try wire(ctx, input, "core", "src/core/root.sig");
    const png = try ctx.addModule("png", "src/platform/png/encode.sig");
    try wire(ctx, png, "win32", win32_path);
    try wire(ctx, png, "gl", "src/platform/gl.sig");
    try wire(ctx, png, "logging", "src/platform/log/run.sig");
    const screenshot = try ctx.addModule("screenshot", "src/platform/screenshot.sig");
    try wire(ctx, screenshot, "png", "src/platform/png/encode.sig");
    const mcp = try ctx.addModule("mcp", "src/platform/mcp/run.sig");
    try wire(ctx, mcp, "win32", win32_path);
    try wire(ctx, mcp, "json", "src/core/json.sig");
    try wire(ctx, mcp, "core", "src/core/root.sig");
    try wire(ctx, mcp, "seqlock", "src/platform/seqlock.sig");
    try wire(ctx, mcp, "logging", "src/platform/log/run.sig");
    try wire(ctx, mcp, "png", "src/platform/png/encode.sig");
    _ = try ctx.addModule("subprocess", "src/platform/subprocess.sig");
    _ = try addTest(ctx, test_all, "test-subprocess", "src/platform/subprocess.sig", &.{});

    // ── UI automation: pure detection engine (Layer 0) + capture/input (Layer 1) ──
    _ = try ctx.addModule("ui_detect", "src/core/ui_detect.sig");
    _ = try addTest(ctx, test_all, "test-ui-detect", "src/core/ui_detect.sig", &.{});
    const screencap = try ctx.addModule("screencap", "src/platform/screencap.sig");
    try wire(ctx, screencap, "win32", win32_path);

    // Render and aggregate modules are registered so dependency closure is
    // complete for downstream package consumers even when they are not test
    // roots in this graph.
    _ = try ctx.addModule("color", "src/render/color.sig");
    const primitives = try ctx.addModule("primitives", "src/render/primitives.sig");
    try wire(ctx, primitives, "gl", "src/platform/gl.sig");
    try wire(ctx, primitives, "color", "src/render/color.sig");
    const text = try ctx.addModule("text", "src/render/text.sig");
    try wire(ctx, text, "gl", "src/platform/gl.sig");
    try wire(ctx, text, "win32", win32_path);
    try wire(ctx, text, "color", "src/render/color.sig");
    const icon = try ctx.addModule("icon", "src/render/icon.sig");
    try wire(ctx, icon, "gl", "src/platform/gl.sig");
    try wire(ctx, icon, "win32", win32_path);
    const render = try ctx.addModule("render", "src/render/root.sig");
    try wire(ctx, render, "color", "src/render/color.sig");
    try wire(ctx, render, "primitives", "src/render/primitives.sig");
    try wire(ctx, render, "text", "src/render/text.sig");
    try wire(ctx, render, "icon", "src/render/icon.sig");

    const platform = try ctx.addModule("platform", "src/platform/root.sig");
    try wire(ctx, platform, "core", "src/core/root.sig");
    try wire(ctx, platform, "win32", win32_path);
    try wire(ctx, platform, "gl", "src/platform/gl.sig");
    try wire(ctx, platform, "window", "src/platform/window.sig");
    try wire(ctx, platform, "input", "src/platform/input/run.sig");
    try wire(ctx, platform, "timer", "src/platform/timer.sig");
    try wire(ctx, platform, "threading", "src/platform/thread/run.sig");
    try wire(ctx, platform, "crypto", "src/platform/crypto.sig");
    try wire(ctx, platform, "file_io", "src/platform/file.sig");
    try wire(ctx, platform, "seqlock", "src/platform/seqlock.sig");
    try wire(ctx, platform, "screenshot", "src/platform/screenshot.sig");
    try wire(ctx, platform, "logging", "src/platform/log/run.sig");
    try wire(ctx, platform, "png", "src/platform/png/encode.sig");
    try wire(ctx, platform, "mcp", "src/platform/mcp/run.sig");
    try wire(ctx, platform, "subprocess", "src/platform/subprocess.sig");

    // QUIC transport modules.
    const udp = try ctx.addModule("udp", "src/transport/udp.sig");
    try wire(ctx, udp, "win32", win32_path);
    _ = try ctx.addModule("packet", "src/transport/packet.sig");
    const transport_crypto = try ctx.addModule("transport_crypto", "src/transport/crypto.sig");
    try wire(ctx, transport_crypto, "win32", win32_path);
    try wire(ctx, transport_crypto, "packet", "src/transport/packet.sig");
    try wire(ctx, transport_crypto, "crypto", "src/platform/crypto.sig");
    _ = try ctx.addModule("tls13", "src/transport/tls13.sig");
    // crypto.sig embeds a tls13.Tls13Engine (Option B — mesh handshake path).
    try wire(ctx, transport_crypto, "tls13", "src/transport/tls13.sig");
    const recovery = try ctx.addModule("recovery", "src/transport/recovery.sig");
    try wire(ctx, recovery, "packet", "src/transport/packet.sig");
    const streams = try ctx.addModule("streams", "src/transport/streams.sig");
    try wire(ctx, streams, "packet", "src/transport/packet.sig");
    _ = try ctx.addModule("crypto_stream", "src/transport/crypto_stream.sig");
    const datagram = try ctx.addModule("datagram", "src/transport/datagram.sig");
    try wire(ctx, datagram, "packet", "src/transport/packet.sig");
    _ = try ctx.addModule("telemetry", "src/transport/telemetry.sig");
    const conn = try ctx.addModule("conn", "src/transport/conn.sig");
    try wire(ctx, conn, "win32", win32_path);
    try wire(ctx, conn, "packet", "src/transport/packet.sig");
    try wire(ctx, conn, "transport_crypto", "src/transport/crypto.sig");
    try wire(ctx, conn, "recovery", "src/transport/recovery.sig");
    try wire(ctx, conn, "streams", "src/transport/streams.sig");
    try wire(ctx, conn, "datagram", "src/transport/datagram.sig");
    try wire(ctx, conn, "telemetry", "src/transport/telemetry.sig");
    try wire(ctx, conn, "udp", "src/transport/udp.sig");
    try wire(ctx, conn, "crypto_stream", "src/transport/crypto_stream.sig");
    const scheduler = try ctx.addModule("scheduler", "src/transport/scheduler.sig");
    try wire(ctx, scheduler, "win32", win32_path);
    try wire(ctx, scheduler, "packet", "src/transport/packet.sig");
    try wire(ctx, scheduler, "streams", "src/transport/streams.sig");
    try wire(ctx, scheduler, "datagram", "src/transport/datagram.sig");
    try wire(ctx, scheduler, "recovery", "src/transport/recovery.sig");
    try wire(ctx, scheduler, "transport_crypto", "src/transport/crypto.sig");
    try wire(ctx, scheduler, "udp", "src/transport/udp.sig");
    try wire(ctx, scheduler, "telemetry", "src/transport/telemetry.sig");
    const appmap = try ctx.addModule("appmap", "src/transport/appmap.sig");
    try wire(ctx, appmap, "streams", "src/transport/streams.sig");
    try wire(ctx, appmap, "datagram", "src/transport/datagram.sig");
    try wire(ctx, appmap, "packet", "src/transport/packet.sig");
    // Peer-to-peer mesh transport (composes conn + streams + datagram + packet,
    // like appmap). conn's full transitive closure must be reachable (win32 via
    // the comptime seam, packet, transport_crypto, recovery, telemetry, udp,
    // crypto_stream, tls13) — mirror the conn registration above.
    const mesh_transport = try ctx.addModule("mesh_transport", "src/transport/mesh_transport.sig");
    _ = try ctx.addModule("mesh_overlay", "src/core/mesh_overlay.sig");
    _ = try ctx.addModule("mesh_history", "src/core/mesh_history.sig");
    const mesh_sync = try ctx.addModule("mesh_sync", "src/core/mesh_sync.sig");
    try wire(ctx,mesh_sync,"mesh_history","src/core/mesh_history.sig");
    const mesh_file = try ctx.addModule("mesh_file", "src/platform/mesh_file.sig");
    _ = try addTest(ctx,test_all,"test-mesh-history","tests/test_mesh_history.sig",&.{importEntry("mesh_history","src/core/mesh_history.sig"),importEntry("mesh_sync","src/core/mesh_sync.sig")});
    const mesh_network = try ctx.addModule("mesh_network", "src/transport/mesh_network.sig");
    inline for (.{"mesh_overlay","mesh_transport","conn","streams","udp","win32"}, .{"src/core/mesh_overlay.sig","src/transport/mesh_transport.sig","src/transport/conn.sig","src/transport/streams.sig","src/transport/udp.sig",win32_path}) |name,path| try wire(ctx,mesh_network,name,path);
    const test_mesh = try ctx.addStep("test-mesh", "Bounded membership, fault simulation and real multi-peer QUIC", &noopStep);
    try ctx.addDependency(test_all,test_mesh);
    _ = try addContract(ctx,test_mesh,"contract-mesh-overlay","tests/test_mesh_overlay.sig",&.{importEntry("mesh_overlay","src/core/mesh_overlay.sig")});
    _ = try addContract(ctx,test_mesh,"contract-mesh-faults","tests/test_mesh_faults.sig",&.{importEntry("mesh_overlay","src/core/mesh_overlay.sig")});
    _ = try addContract(ctx,test_mesh,"contract-mesh-network","tests/test_mesh_network.sig",&.{
        importEntry("mesh_overlay","src/core/mesh_overlay.sig"),importEntry("mesh_network","src/transport/mesh_network.sig"),
        importEntry("udp","src/transport/udp.sig"),importEntry("win32",win32_path),
    });
    const local_rpc_http = try ctx.addModule("local_rpc_http", "src/platform/local_rpc_http.sig");
    try wire(ctx, local_rpc_http, "win32", win32_path);
    const fixed_journal = try ctx.addModule("fixed_journal", "src/platform/fixed_journal.sig");
    try wire(ctx,mesh_file,"fixed_journal","src/platform/fixed_journal.sig");
    try wire(ctx, fixed_journal, "win32", win32_path);
    try wire(ctx, mesh_transport, "conn", "src/transport/conn.sig");
    try wire(ctx, mesh_transport, "streams", "src/transport/streams.sig");
    try wire(ctx, mesh_transport, "datagram", "src/transport/datagram.sig");
    try wire(ctx, mesh_transport, "packet", "src/transport/packet.sig");
    try wire(ctx, mesh_transport, "win32", win32_path);
    try wire(ctx, mesh_transport, "transport_crypto", "src/transport/crypto.sig");
    try wire(ctx, mesh_transport, "recovery", "src/transport/recovery.sig");
    try wire(ctx, mesh_transport, "telemetry", "src/transport/telemetry.sig");
    try wire(ctx, mesh_transport, "udp", "src/transport/udp.sig");
    try wire(ctx, mesh_transport, "crypto_stream", "src/transport/crypto_stream.sig");
    _ = try ctx.addModule("h3", "src/transport/h3.sig");
    const h3_server = try ctx.addModule("h3_server", "src/transport/server.sig");
    try wire(ctx, h3_server, "conn", "src/transport/conn.sig");
    try wire(ctx, h3_server, "packet", "src/transport/packet.sig");
    try wire(ctx, h3_server, "streams", "src/transport/streams.sig");
    try wire(ctx, h3_server, "udp", "src/transport/udp.sig");
    try wire(ctx, h3_server, "h3", "src/transport/h3.sig");
    try wire(ctx, h3_server, "telemetry", "src/transport/telemetry.sig");
    const transport = try ctx.addModule("transport", "src/transport/root.sig");
    try wire(ctx, transport, "udp", "src/transport/udp.sig");
    try wire(ctx, transport, "packet", "src/transport/packet.sig");
    try wire(ctx, transport, "transport_crypto", "src/transport/crypto.sig");
    try wire(ctx, transport, "crypto_stream", "src/transport/crypto_stream.sig");
    try wire(ctx, transport, "recovery", "src/transport/recovery.sig");
    try wire(ctx, transport, "streams", "src/transport/streams.sig");
    try wire(ctx, transport, "datagram", "src/transport/datagram.sig");
    try wire(ctx, transport, "scheduler", "src/transport/scheduler.sig");
    try wire(ctx, transport, "conn", "src/transport/conn.sig");
    try wire(ctx, transport, "telemetry", "src/transport/telemetry.sig");
    try wire(ctx, transport, "appmap", "src/transport/appmap.sig");
    try wire(ctx, transport, "h3", "src/transport/h3.sig");
    try wire(ctx, transport, "h3_server", "src/transport/server.sig");

    _ = try addTest(ctx, test_all, "test-udp", "src/transport/udp.sig", &.{importEntry("win32", win32_path)});
    _ = try addTest(ctx, test_all, "test-packet", "src/transport/packet.sig", &.{});
    _ = try addTest(ctx, test_all, "test-transport-crypto", "src/transport/crypto.sig", &.{
        importEntry("win32", win32_path),
        importEntry("packet", "src/transport/packet.sig"),
        importEntry("crypto", "src/platform/crypto.sig"),
        importEntry("tls13", "src/transport/tls13.sig"),
    });
    _ = try addTest(ctx, test_all, "test-recovery", "src/transport/recovery.sig", &.{importEntry("packet", "src/transport/packet.sig")});
    _ = try addTest(ctx, test_all, "test-streams", "src/transport/streams.sig", &.{importEntry("packet", "src/transport/packet.sig")});
    _ = try addTest(ctx, test_all, "test-datagram", "src/transport/datagram.sig", &.{importEntry("packet", "src/transport/packet.sig")});
    _ = try addTest(ctx, test_all, "test-telemetry", "src/transport/telemetry.sig", &.{});
    _ = try addTest(ctx, test_all, "test-conn", "src/transport/conn.sig", &.{
        importEntry("win32", win32_path),                                importEntry("packet", "src/transport/packet.sig"),
        importEntry("transport_crypto", "src/transport/crypto.sig"),     importEntry("recovery", "src/transport/recovery.sig"),
        importEntry("streams", "src/transport/streams.sig"),             importEntry("datagram", "src/transport/datagram.sig"),
        importEntry("telemetry", "src/transport/telemetry.sig"),         importEntry("udp", "src/transport/udp.sig"),
        importEntry("crypto_stream", "src/transport/crypto_stream.sig"), importEntry("tls13", "src/transport/tls13.sig"),
    });
    _ = try addTest(ctx, test_all, "test-scheduler", "src/transport/scheduler.sig", &.{
        importEntry("win32", win32_path),                      importEntry("packet", "src/transport/packet.sig"),
        importEntry("streams", "src/transport/streams.sig"),   importEntry("datagram", "src/transport/datagram.sig"),
        importEntry("recovery", "src/transport/recovery.sig"), importEntry("transport_crypto", "src/transport/crypto.sig"),
        importEntry("udp", "src/transport/udp.sig"),           importEntry("telemetry", "src/transport/telemetry.sig"),
        importEntry("tls13", "src/transport/tls13.sig"),
    });
    _ = try addTest(ctx, test_all, "test-appmap", "src/transport/appmap.sig", &.{
        importEntry("streams", "src/transport/streams.sig"),
        importEntry("datagram", "src/transport/datagram.sig"),
        importEntry("packet", "src/transport/packet.sig"),
    });
    // Mirror the test-conn seam set (incl. win32 via win32_path) plus the mesh's
    // direct deps so the loopback test{} blocks compile across the socket seam.
    _ = try addTest(ctx, test_all, "test-mesh-transport", "src/transport/mesh_transport.sig", &.{
        importEntry("conn", "src/transport/conn.sig"),                   importEntry("streams", "src/transport/streams.sig"),
        importEntry("datagram", "src/transport/datagram.sig"),           importEntry("packet", "src/transport/packet.sig"),
        importEntry("win32", win32_path),                                importEntry("transport_crypto", "src/transport/crypto.sig"),
        importEntry("recovery", "src/transport/recovery.sig"),           importEntry("telemetry", "src/transport/telemetry.sig"),
        importEntry("udp", "src/transport/udp.sig"),                     importEntry("crypto_stream", "src/transport/crypto_stream.sig"),
        importEntry("tls13", "src/transport/tls13.sig"),
    });
    // AC1 names `sig build test-quic-loopback` as the M1 gate: a dedicated step
    // pointing at the SAME real-wire harness root (mesh_transport.sig) with the
    // full conn-closure seam (identical to test-mesh-transport).
    _ = try addTest(ctx, test_all, "test-quic-loopback", "src/transport/mesh_transport.sig", &.{
        importEntry("conn", "src/transport/conn.sig"),                   importEntry("streams", "src/transport/streams.sig"),
        importEntry("datagram", "src/transport/datagram.sig"),           importEntry("packet", "src/transport/packet.sig"),
        importEntry("win32", win32_path),                                importEntry("transport_crypto", "src/transport/crypto.sig"),
        importEntry("recovery", "src/transport/recovery.sig"),           importEntry("telemetry", "src/transport/telemetry.sig"),
        importEntry("udp", "src/transport/udp.sig"),                     importEntry("crypto_stream", "src/transport/crypto_stream.sig"),
        importEntry("tls13", "src/transport/tls13.sig"),
    });
    // Pure in-process TLS 1.3 client↔server handshake test (no sockets/QUIC).
    _ = try addTest(ctx, test_all, "test-tls13", "src/transport/tls13.sig", &.{});
    _ = try addTest(ctx, test_all, "test-h3", "src/transport/h3.sig", &.{});
    _ = try addTest(ctx, test_all, "test-h3-server", "src/transport/server.sig", &.{
        importEntry("conn", "src/transport/conn.sig"),       importEntry("packet", "src/transport/packet.sig"),
        importEntry("streams", "src/transport/streams.sig"), importEntry("udp", "src/transport/udp.sig"),
        importEntry("h3", "src/transport/h3.sig"),           importEntry("telemetry", "src/transport/telemetry.sig"),
    });

    // ── Mesh-node CLI harness executables (Windows + Android arm64) ──
    // Thin peer-to-peer mesh node over mesh_transport.Mesh. The full conn
    // transitive closure is supplied as imports; system libs (ws2_32, bcrypt,
    // secur32, kernel32) are auto-linked from win32.sig's `extern "<lib>"`
    // decls on Windows, and the Android/Linux build uses linux_platform.sig
    // (the win32 alias) which is pure kernel syscalls — no libc. The win32
    // alias follows the host for the native build; the Android build forces the
    // Linux shim and an aarch64-linux target (Android presents the same syscall
    // ABI as Linux, so linux_platform.sig is the Android backend).
    const mesh_node_imports = [_]sig_build.Import_Entry{
        importEntry("mesh_transport", "src/transport/mesh_transport.sig"),
        importEntry("conn", "src/transport/conn.sig"),
        importEntry("streams", "src/transport/streams.sig"),
        importEntry("datagram", "src/transport/datagram.sig"),
        importEntry("packet", "src/transport/packet.sig"),
        importEntry("win32", win32_path),
        importEntry("transport_crypto", "src/transport/crypto.sig"),
        importEntry("crypto", "src/platform/crypto.sig"),
        importEntry("recovery", "src/transport/recovery.sig"),
        importEntry("telemetry", "src/transport/telemetry.sig"),
        importEntry("udp", "src/transport/udp.sig"),
        importEntry("crypto_stream", "src/transport/crypto_stream.sig"),
        importEntry("tls13", "src/transport/tls13.sig"),
    };
    // One compile step for the mesh node; the win32 seam above already follows
    // the requested target (-Dtarget=...), so the SAME step builds:
    //   • Windows exe:   sig build mesh-node   (native host, win32.sig backend)
    //   • Android arm64: sig build mesh-node -Dtarget=aarch64-linux-musl
    //       (linux_platform.sig syscall backend; musl is statically linked but
    //        the socket/clock/random paths go through raw syscalls, so it runs
    //        on the device from /data/local/tmp exactly like a no-libc PIE).
    _ = try ctx.addCompileStep(.{
        .source_path = "src/mesh_node.sig",
        .output_name = "mesh-node",
        .cache_dir = ctx.cache_dir[0..ctx.cache_dir_len],
        .optimize = ctx.optimize,
        .target = null, // actual target comes from the global -Dtarget seam
        .compiler_path = "",
        .imports = &mesh_node_imports,
    });

    _ = try ctx.addModule("build_embed", "build_embed.sig");
    _ = try addTest(ctx, test_all, "test-no-alloc", "src/transport/no_alloc_test.sig", &.{importEntry("build_embed","build_embed.sig")});
    _ = try addTest(ctx, test_all, "test-comptime-sizes", "src/transport/comptime_sizes_test.sig", &.{});
    _ = try addTest(ctx, test_all, "test-layer", "src/transport/layer_test.sig", &.{});
    _ = try addTest(ctx, test_all, "test-domain-agnostic", "src/transport/domain_agnostic_test.sig", &.{});
    _ = try addTest(ctx, test_all, "test-shared-source", "src/transport/shared_source_test.sig", &.{
        importEntry("build_embed", "build_embed.sig"),
    });

    // Network integration tests remain explicit because they exercise sockets
    // rather than deterministic package units.
    _ = try ctx.addTestStep(.{
        .name = "test-integration",
        .source_path = "src/transport/integration_test.sig",
        .imports = &.{
            importEntry("conn", "src/transport/conn.sig"),         importEntry("telemetry", "src/transport/telemetry.sig"),
            importEntry("streams", "src/transport/streams.sig"),   importEntry("transport_crypto", "src/transport/crypto.sig"),
            importEntry("packet", "src/transport/packet.sig"),     importEntry("recovery", "src/transport/recovery.sig"),
            importEntry("datagram", "src/transport/datagram.sig"), importEntry("udp", "src/transport/udp.sig"),
            importEntry("win32", win32_path),                      importEntry("appmap", "src/transport/appmap.sig"),
            importEntry("tls13", "src/transport/tls13.sig"),
        },
    });
    _ = try ctx.addTestStep(.{
        .name = "test-server-initial",
        .source_path = "src/transport/server_initial_test.sig",
        .imports = &.{
            importEntry("conn", "src/transport/conn.sig"),       importEntry("telemetry", "src/transport/telemetry.sig"),
            importEntry("streams", "src/transport/streams.sig"), importEntry("transport_crypto", "src/transport/crypto.sig"),
            importEntry("packet", "src/transport/packet.sig"),   importEntry("datagram", "src/transport/datagram.sig"),
            importEntry("udp", "src/transport/udp.sig"),         importEntry("win32", win32_path),
            importEntry("tls13", "src/transport/tls13.sig"),
        },
    });
}
