//! Shared SQL configuration, errors, command tags and cell values (Layer 0).
//! Sub-files of `sql.sig` import each other relatively; nothing outside the
//! `sql` module imports this file directly.
const std = @import("std");
const numeric = @import("numeric.sig");
const temporal = @import("temporal.sig");
const jsonb = @import("jsonb.sig");
const character = @import("character.sig");
const uuid = @import("uuid.sig");
const time_of_day = @import("time_of_day.sig");
const bit_string = @import("bit_string.sig");
const array_module = @import("array.sig");
const range_module = @import("range.sig");
const network = @import("network.sig");
const geometric = @import("geometric.sig");
const jsonpath_module = @import("jsonpath.sig");
const text_search = @import("text_search.sig");

pub const Config = struct {
    /// Embedding product and version (for example "RamSQL 0.5.0"). When set,
    /// version() reads "<product> (PostgreSQL 18.7 protocol) on ..." and the
    /// server_version parameter "18.7 (<product>)": clients that parse the
    /// leading release number (libpq, JDBC, pg_dump) keep working, as with
    /// distribution builds of PostgreSQL. Empty keeps PostgreSQL's own text.
    product: []const u8 = "",
    /// Count the steps of point reads (primary-key lookups, version visits,
    /// hash probes) in Storage.path_stats, for contracts that keep the
    /// point-read path proven. Off in production builds: no code at all.
    path_stats: bool = false,
    /// TEST BUILDS ONLY (RamSQL -Dregress-helpers): LANGUAGE C functions of
    /// PostgreSQL's regression-test library (`.../regress.so`) run the
    /// pure-Sig helpers of regress_helpers.sig, after src/test/regress/
    /// regress.c. Off in every product build: no code at all, and LANGUAGE
    /// C stays 58P01 as without it.
    regress_helpers: bool = false,
    /// Caller supplies row/version/index buffers and query reference workspace.
    /// Stored-row capacity then comes from those buffers, not rows_per_table.
    /// Cells/results/schema/transaction capacities remain separately budgeted.
    external_storage: bool = false,
    /// Place dense row values in a separate caller-owned external span.
    split_external_versions: bool = false,
    /// Pack committed CSNs and pending transaction references into shared
    /// words in split external version headers. The logical WAL is identical.
    compact_external_version_stamps: bool = false,
    /// Experimental integer/OID/DATE banks in split external storage.
    /// Mixed banks serialize table DDL and reject copy-on-write ALTER.
    integral_external_versions: bool = false,
    /// Query cells are a separately bound caller-owned runtime budget.
    external_workspace: bool = false,
    /// Schema memory is caller-owned (requires external_storage): the
    /// catalog relations and each table's column definitions and
    /// per-column state come from the region Database.bindSchemaMemory
    /// binds (schemaBytes sizes it from a SchemaBudget), so memory follows
    /// the schema actually defined instead of tables x columns. A table
    /// takes its definition block at CREATE (and the ALTER copy) and returns
    /// it when the slot is reclaimed; when the region is full the statement
    /// fails with CatalogCapacity (53200) and changes nothing. Until bound
    /// every CREATE is CatalogCapacity. `tables` and `columns` stay the
    /// compiled maximums. Off: static arrays sized by tables x columns.
    external_schema: bool = false,
    /// Table storage follows the tables actually created (requires
    /// external_storage): no slot is bound at startup. Database.bindBankMemory
    /// binds one region (query references, then a word arena) and a
    /// BankPolicy; CREATE TABLE, the ALTER copy (CREATE INDEX included),
    /// replay and copies take a table's row slots, versions, row and key
    /// indexes and one index run per index from it, and DROP / an aborted
    /// CREATE or ALTER / replay drop return them. A table that fills its
    /// storage moves to a larger block. When the arena cannot supply one
    /// the statement fails with VersionCapacity (53200), past
    /// BankPolicy.max_rows with RowCapacity (54000); either changes
    /// nothing. `tables` then only
    /// bounds the slot count (about 1 KB of inline state each).
    external_banks: bool = false,
    /// Fact-summary storage is caller-owned: `fact_summaries` is the most
    /// dictionary/summary pairs, and Database.bindFactSummaryMemory binds the
    /// runtime region (factSummaryBytes) that holds them. Off: static arrays.
    external_fact_summaries: bool = false,
    /// Result rows are bound independently by each serialized caller/session.
    external_results: bool = false,
    /// Optional caller-backed committed integral scan projection. Old snapshots
    /// and own writes retain MVCC row scans. Currently external storage only.
    /// TableBudget.omit_compact_scan leaves an individual table on MVCC scans.
    compact_integral_scans: bool = false,
    /// Optional conservative 256-bit presence summary per 64-row scan block
    /// and column. Borrowed external backing; exact comparisons remain required.
    block_presence_filters: bool = false,
    /// With block_presence_filters: the value hull [low, high] of every
    /// 1,024-slot zone per projected column, so comparisons skip (or accept
    /// without reading) whole zones. Borrowed external backing; hulls never
    /// narrow until the projection is rebuilt (docs/SQL_ZONE_MAPS.md).
    block_zone_maps: bool = true,
    /// Opt-in exact aggregate-before-unique-key-join execution. Unsupported
    /// expressions, visibility or caller-workspace budgets retain ordinary SQL.
    factorized_aggregates: bool = false,
    /// Caller-arena typed COUNT/SUM/AVG channels for committed integral GROUP
    /// BY. Unsupported expressions, visibility and budgets retain ordinary SQL.
    typed_grouped_aggregates: bool = false,
    /// Precontract a unique-key dimension to group IDs before combining one
    /// dimension label with one integral fact key in caller-owned group state.
    dimension_group_ids: bool = false,
    /// Typed grouped COUNT(DISTINCT fact integer) over unique dimension chains.
    /// Exact membership bitmaps borrow the query arena and remain per snapshot.
    dimension_distinct_groups: bool = false,
    /// Optional exact committed GROUP BY synopses per supported column. This
    /// budgets metadata groups, not SQL results: overflow retains scan paths.
    summary_groups: usize = 0,
    /// GROUP BY synopses a table keeps at most: one per key column, for its
    /// first `rollup_columns` columns of a supported key type. Each holds
    /// summary_groups groups of one summary per column of the table, in
    /// runtime memory sized by the table's own definition (typed slots take
    /// it with their rows; other slots from the storage backing).
    rollup_columns: usize = 16,
    /// Exact summaries of committed fact tables that readers build on first
    /// use and keep until the table's commit sequence moves
    /// (docs/SQL_FACT_SUMMARIES.md): how many summaries, and how many key
    /// dictionaries, stay in static storage. 0 compiles the feature out.
    /// Needs `summary_groups`, compact integral scans and at most 64 columns.
    fact_summaries: usize = 0,
    /// Static bytes of each retained summary and of each key dictionary.
    fact_summary_bytes: usize = 32 << 20,
    fact_dictionary_bytes: usize = 12 << 20,
    /// The fewest fact rows worth summarising.
    fact_summary_rows: usize = 65536,
    /// Speculative ordered hash probes on a proven dense integer primary-key
    /// domain. Budget exhaustion restarts the ordinary scan; 0 disables it.
    ordered_probe_rows: usize = 8192,
    /// Minimum row-directory span for synchronized PostgreSQL heap scans.
    /// This tunes locality without limiting the size or results of a scan.
    synchronized_scan_rows: usize = 16384,
    tables: usize = 4,
    columns: usize = 8,
    /// Bounded SELECT output width. Zero matches the stored table width.
    /// At most 1664 (PostgreSQL's target-list limit). Select lists and
    /// plan columns come from statement pools (statement_targets), so a
    /// wide build costs little more than a narrow one for narrow
    /// statements; Result column metadata (names, types, typmods) is still
    /// [projection_columns] per result. Result rows: see result_width.
    projection_columns: usize = 0,
    /// Cells per row that a query workspace sized in rows (work_rows,
    /// queryWorkspaceBytes) counts; 0 counts rows of `columns` cells. Rows
    /// take their own width in the workspace, so a narrower count gives the
    /// same bytes to as many rows of up to that width and proportionally
    /// fewer wider ones, instead of reserving the widest row for each.
    workspace_row_cells: usize = 0,
    rows_per_table: usize = 128,
    name_bytes: usize = 32,
    text_bytes: usize = 128,
    /// The MySQL dialect layer (docs/SQL_MYSQL_DIALECT.md): MySQL
    /// connections of a Store bound to a MysqlLayer.Workspace are
    /// translated. Off, a MySQL connection reads the engine's own small
    /// MySQL subset. PostgreSQL and TDS statements never enter it.
    mysql_dialect: bool = false,
    /// Maximum boolean leaf predicates (comparison, IS, IN, BETWEEN, LIKE)
    /// in one WHERE clause; more raise PredicateCapacity (54000).
    predicates: usize = 8,
    /// MySQL-style ordering by default; PostgreSQL uses false (ASC NULLS LAST).
    nulls_first_ascending: bool = true,
    /// What an unqualified INTEGER means outside the PostgreSQL dialect (MySQL
    /// and TDS sessions) and in legacy_alpha replay. On the PostgreSQL path
    /// INTEGER/INT/INT4 is always int4; BIGINT/INT8 is always int8.
    integer_bits: u8 = 64,
    /// Row-version arena slots per table. 0 selects 2 x rows_per_table; an
    /// explicit value must exceed rows_per_table.
    versions_per_table: usize = 0,
    /// Write-set entries per transaction (row versions, row marks and catalog
    /// versions it created or marked). 0 selects 2 x rows_per_table (at least
    /// 64); RAMSQL sets 4096. Exceeding it is WriteSetCapacity (53200) with
    /// the statement rolled back.
    tx_writes: usize = 0,
    /// Write sets are a caller-bound runtime budget (capacity lane, B12
    /// wave 7): Database.bindWriteSets carves `entries` per transaction slot
    /// from caller memory (writeSetBytes counts it), so a server sizes them
    /// from its startup options instead of tx_writes. Until bound every
    /// write is WriteSetCapacity (53200). tx_writes still sizes replay's
    /// large-object page overlay.
    external_write_sets: bool = false,
    /// Statement-scoped expression node pool inside Database.workspace.
    expr_nodes: usize = 512,
    /// Maximum parser nesting depth.
    expr_depth: usize = 64,
    /// Concurrent transaction slots (RAMSQL: clients + 2). Exhaustion is
    /// TransactionCapacity (53200).
    transactions: usize = 8,
    /// User savepoints per transaction; one more slot is reserved for the
    /// running statement's subtransaction.
    savepoints: usize = 32,
    /// FOR UPDATE / FOR SHARE row-lock entries shared by all transactions;
    /// exhaustion is LockCapacity (53200).
    row_locks: usize = 256,
    /// FOR SHARE holders per locked row.
    share_holders: usize = 8,
    /// Sequence catalog capacity (cat_sequences; sequences arrive with FEAT-007).
    sequences: usize = 16,
    /// NUMERIC inline coefficient capacity in decimal digits (1..76).
    /// Values with more digits (or a display scale above 120) are kept out
    /// of line like long text, up to PostgreSQL's limits (131072 digits
    /// before the point, display scale 16383); without bound value memory,
    /// or when the statement value region is full, they raise
    /// NumericCapacity (54000).
    numeric_digits: usize = 64,
    /// JSONB nesting depth; deeper documents raise StatementTooComplex (54001).
    json_depth: usize = 64,
    /// Query workspace row slots (design §4.9): sorts, groups, joins, CTEs,
    /// derived tables and set operations of one statement share
    /// work_rows x 2 x columns cells. 0 selects rows_per_table. Exhaustion is
    /// WorkspaceCapacity (54000) before anything is published.
    work_rows: usize = 0,
    /// Rows one statement can return (Result.rows). 0 selects rows_per_table.
    /// Counted at result_width cells per row: a result holds
    /// result_rows x result_width cells, and a statement of N output
    /// columns gets (result_rows x result_width) / N rows from them.
    result_rows: usize = 0,
    /// Cells per row that result_rows, Result.rowBytes and Result.bindMemory
    /// count (the sizing width of result memory). 0 selects
    /// projection_columns. A narrower width keeps result memory small while
    /// projection_columns allows wide select lists: wide results get fewer
    /// rows per result (or per portal batch), never more memory.
    result_width: usize = 0,
    /// FROM items (tables, derived tables, CTE references) per query block.
    relations: usize = 4,
    /// Query blocks per statement (subqueries, CTE bodies, set-operation
    /// branches); more raise StatementTooComplex (54001).
    subqueries: usize = 16,
    /// Window definitions of one statement (each OVER and WINDOW entry),
    /// and the PARTITION BY and ORDER BY keys they share. More raise
    /// StatementTooComplex (54001). Independent of table width.
    windows: usize = 32,
    window_key_pool: usize = 256,
    /// PARTITION BY keys, and ORDER BY keys, of one window.
    window_keys: usize = 32,
    /// Window functions of one query block, and the keys they share.
    block_windows: usize = 8,
    block_window_keys: usize = 64,
    /// GROUP BY, ORDER BY, DISTINCT ON and WITH TIES keys of one query
    /// block (also the items of one ROLLUP or CUBE). More raise
    /// ColumnCapacity (54000), as the columns limit did. Independent of
    /// table width; GROUPING SETS, ROLLUP and CUBE still cover at most 64
    /// keys (the group_keys limit). Defaults are small so embedded
    /// configs stay within their workspace budget; servers set their own.
    list_keys: usize = 16,
    /// Aggregate calls of one query block (equal calls count once). More
    /// raise StatementTooComplex (54001). Independent of table width.
    block_aggregates: usize = 16,
    /// Entries of the column-name and SET lists one statement holds
    /// together (Ast.Pool names and assignments: CREATE TABLE AS, view,
    /// CTE, INSERT, COPY and ON CONFLICT column lists, constraint keys,
    /// USING lists, index INCLUDE columns, UPDATE / ON CONFLICT / MERGE
    /// SET items). Each list still holds at most `columns` entries. 0
    /// selects 4 x columns + 64. More raise StatementTooComplex (54001).
    statement_lists: usize = 0,
    /// Select-list entries and output columns of every query block of one
    /// statement together: the parsed targets of each block (Ast.Pool
    /// targets) and each bound plan's output columns (Plans column pool,
    /// a plan's hidden sort and window inputs taking twice as many). One
    /// block still holds at most projection_columns of them. Memory
    /// follows the statement's real width, not projection_columns for
    /// every block. 0 selects 4 x projection_columns + 4 x subqueries;
    /// statements that nest many full-width blocks (a stack of SELECT *
    /// views over a wide table: depth x width) need more.
    /// More raise StatementTooComplex (54001).
    statement_targets: usize = 0,
    /// Common table expressions per statement (StatementTooComplex beyond).
    ctes: usize = 4,
    /// COPY FROM: longest data row (text/CSV line or binary tuple) a codec
    /// carries across CopyData messages; longer rows are TextCapacity (54000).
    copy_line_bytes: usize = 8192,
    /// Table-level constraints per table beyond NOT NULL and a single-column
    /// PRIMARY KEY: CHECK, UNIQUE and composite PRIMARY KEY. More raise
    /// ColumnCapacity (54000) and change nothing.
    table_constraints: usize = 8,
    /// User schemas (CREATE SCHEMA) beyond pg_catalog, public and
    /// information_schema. More raise TableCapacity (54000).
    schemas: usize = 4,
    /// Secondary indexes per table (CREATE INDEX). More raise IndexCapacity
    /// (54000) and change nothing.
    table_indexes: usize = 4,
    /// Key columns of one index or constraint (UNIQUE, PRIMARY KEY, FOREIGN
    /// KEY, EXCLUDE) and INCLUDE columns of one index; PostgreSQL's
    /// INDEX_MAX_KEYS is 32. 0 selects `columns`. Each table slot keeps
    /// table_constraints + table_indexes of these lists, so a wide `columns`
    /// limit need not widen them. More raise ColumnCapacity (54000).
    key_columns: usize = 0,
    /// Relations one view or materialized view depends on (the relations
    /// and views it reads); 0 selects `tables`. Each table slot keeps the
    /// list. More raise TableCapacity (54000).
    view_dependencies: usize = 0,
    /// Entries one secondary index can hold: every row version of its table
    /// (pending and dead ones until reclaimed). 0 selects the version arena
    /// capacity (versions_per_table) with inline storage. External storage
    /// must leave it 0 and size index storage at runtime (external_indexes,
    /// Backing.index_slots). A write past it, after reclamation, is IndexCapacity
    /// (54000) with the statement rolled back. Entries live inline in the
    /// table: table_indexes x 2 x index_entries u32 per table (power of two).
    index_entries: usize = 0,
    /// Ordered (btree) secondary indexes (B11 wave 5): entries per B+tree
    /// node (even, 8..1024). A node is 4 + 4 x fanout u32 words; an
    /// index's node arena holds the worst case (every non-root node half
    /// full) for its entry capacity, so a write that fits the entries never
    /// runs out of nodes.
    index_fanout: usize = 32,
    /// Tree height limit of an ordered index; 0 derives one that every
    /// addressable entry count fits. A smaller limit caps the entries at
    /// 2 x (fanout / 2)^depth - 1 per index: more raise IndexCapacity (54000).
    index_depth: usize = 0,
    /// Bytes of an ordered index entry's key and INCLUDE values (fixed-width
    /// values count their width, text-like values their bytes); PostgreSQL's
    /// btree tuple limit by default. A larger entry is IndexCapacity (54000).
    index_key_bytes: usize = 2704,
    /// Statement text plus the view, inheritance and partition expansions
    /// it reads, copied into the statement workspace. A statement that reads
    /// a view, an inheritance parent or a partitioned table and needs more
    /// is TextCapacity (54000).
    expansion_bytes: usize = 4096,
    /// SET CONSTRAINTS name lists remembered per transaction (names beyond
    /// it are TableCapacity, 54000).
    constraint_modes: usize = 8,
    /// external_storage only: secondary indexes per table whose entry
    /// hashes Database.bindMemory/bindMemoryFor carve from the caller's
    /// region (backingBytes/backingBytesFor count them), at most
    /// table_indexes. Each takes key_index-sized storage, pow2(2 x the
    /// table's runtime versions) u32, so its entries cover every version
    /// (no cap below the version arena). 0 binds none: CREATE INDEX is
    /// IndexCapacity (54000) and memory plans are unchanged. bindStorage
    /// callers bind hash runs through Backing.index_slots and may admit scan
    /// fallback with Backing.scan_index_limit. A smaller
    /// TableBudget.secondary_hashes trades hash allocation for scans of the
    /// MVCC version arena.
    external_indexes: usize = 0,
    /// Tx-session lane (session.sig). Every limit below is SessionCapacity
    /// (54000) when exceeded, with nothing changed.
    /// Declared parameters of one SQL prepared statement (PREPARE).
    statement_parameters: usize = 100,
    /// SQL prepared statements per session and the text bytes of each
    /// (LIM-21, B12 wave 7 wire lane: the protocol's default frame), and
    /// the bytes all of one session's texts share.
    prepared_statements: usize = 64,
    prepared_bytes: usize = 65536,
    prepared_text_bytes: usize = 65536,
    /// Open cursors of all sessions, and the materialized rows they share
    /// (inline in the Database; 0 selects result_rows).
    cursors: usize = 4,
    cursor_rows: usize = 64,
    /// Cursor cells, their rows' rowids and value bytes are a caller-bound
    /// runtime budget (capacity lane, B12 wave 7, LIM-14): Database.
    /// bindCursorMemory carves them (cursorBytes counts them), so a server
    /// sizes the shared cursor pool from its startup options instead of
    /// cursor_rows. The pool is a cell budget: a cursor's row takes its
    /// own column count of cells, so narrow cursors hold many rows. Until
    /// bound every DECLARE is SessionCapacity (54000).
    external_cursors: bool = false,
    /// Placeholder (`prefix.name`) settings per session, and the bytes of
    /// an engine setting name or value (search_path, placeholders).
    custom_settings: usize = 32,
    setting_bytes: usize = 64,
    /// Bytes of one session's placeholder and no-op parameter names and
    /// values (LIM-19, B12 wave 7 wire lane; JWT claims GUCs): shared by
    /// its saved settings, reclaimed between transactions.
    setting_text_bytes: usize = 8192,
    /// Bytes of search_path's text (LIM-19).
    search_path_bytes: usize = 512,
    /// Savepoint levels of one transaction that can change engine
    /// settings (each keeps the level's starting values).
    setting_snapshots: usize = 4,
    /// Schemas the search path resolves (ddl-dml, wave 4). The resolver
    /// holds at least `schemas + 1` (every user schema and public), so every
    /// existing schema search_path lists is searched (B12 wave 7, LIM-40).
    search_path_schemas: usize = 8,
    /// Elements of one CREATE SCHEMA statement (ddl-alter, wave 5; more
    /// is 54000).
    schema_elements: usize = 16,
    /// Objects one DROP statement names (B12 wave 7, ddl-compat; more is
    /// 54001), and the bytes of one item's DROP command.
    drop_list_items: usize = 64,
    drop_item_bytes: usize = 2048,
    /// Relations a CREATE VIEW names unqualified that resolve outside
    /// public: the stored text qualifies them (ddl-alter; more is 54000).
    view_qualifiers: usize = 16,
    /// LISTEN channels per session (also its pending LISTEN/UNLISTEN
    /// actions), listening sessions, committed notifications not yet read
    /// by every listener, uncommitted NOTIFY entries of all transactions
    /// and the payload bytes of one notification.
    listen_channels: usize = 8,
    listeners: usize = 8,
    notify_queue: usize = 32,
    notify_pending: usize = 16,
    notify_payload_bytes: usize = 256,
    /// Advisory-lock keys held or awaited at once (all sessions).
    advisory_locks: usize = 32,
    /// Fair shares of the database-wide pools (capacity lane, B12 wave 7,
    /// RB-15): row locks (per transaction), advisory locks and cursors
    /// with their rows (per session). Once no more than pool / this many
    /// entries are free, a holder that already has that many gets the
    /// pool's capacity error (53200 row locks, 54000 advisory locks and
    /// cursors) instead of taking the rest, so one client cannot deny the
    /// others. A single client still reaches about (1 - 1/N) of a pool.
    /// 0 (the default for embedded, single-client callers) disables the
    /// reserve; RAMSQL serves many clients and sets 4.
    pool_reserve_divisor: usize = 0,
    /// SERIALIZABLE transaction records (active, and committed ones that
    /// overlap an active one); 0 selects 2 x transactions.
    serializable_transactions: usize = 0,
    // Routines, triggers and rules (B11 wave 3, routine_catalog.sig).
    /// Function and procedure versions (CREATE [OR REPLACE] FUNCTION /
    /// PROCEDURE); more are TableCapacity (54000).
    routines: usize = 8,
    /// Trigger versions (CREATE TRIGGER); more are TableCapacity (54000).
    triggers: usize = 8,
    /// Rewrite-rule versions (CREATE RULE); more are TableCapacity (54000).
    rules: usize = 4,
    /// User cast versions (CREATE CAST, B11 wave 5 composite lane); more
    /// are TableCapacity (54000).
    casts: usize = 4,
    /// Arguments per routine and CALL (more are ColumnCapacity, 54000).
    routine_args: usize = 8,
    /// Explicit EXECUTE grantees per routine, excluding the owner and PUBLIC.
    routine_acl_entries: u8 = 16,
    /// A routine body, trigger WHEN condition or rule qualification
    /// (decoded text); longer ones are TextCapacity (54000).
    routine_bytes: usize = 1024,
    /// Nested routine calls and trigger firings (functions calling
    /// functions, triggers fired by routines); deeper is 54001.
    routine_depth: usize = 16,
    /// Bound CREATE / ALTER definitions alive at once: a DDL statement
    /// whose evaluation (a DEFAULT, CREATE TABLE AS's query) runs a routine
    /// that runs DDL holds one each (54001 deeper). Each holds a table
    /// definition (about columns x 480 bytes), kept off the native stack.
    ddl_depth: usize = 3,
    /// PL/pgSQL variables per routine frame (parameters, DECLAREd
    /// variables, FOUND, loop variables, TG_*); more are ColumnCapacity.
    routine_variables: usize = 24,
    /// Row shapes (field names and types) of PL/pgSQL `record` variables
    /// one routine frame holds at once (B11 wave 5, composite lane); more
    /// are ColumnCapacity (54000).
    routine_records: usize = 4,
    /// SQL/JSON path (B11 json-agg lane): parsed nodes of one jsonpath
    /// (more is StatementTooComplex, 54001) and the items one evaluation
    /// holds at once for predicate operands and subscripts (more is
    /// ProgramLimitExceeded, 54000).
    jsonpath_nodes: usize = 128,
    jsonpath_items: usize = 128,
    /// Catalog object versions (catalog_objects.sig): roles, memberships,
    /// table grants, table owners/RLS flags, policies, comments, foreign-data
    /// wrappers, servers and publications, including uncommitted and dead
    /// versions until reclaimed. More raise TableCapacity (54000).
    catalog_objects: usize = 32,
    /// Inline text of one catalog object (a comment, or a policy's USING
    /// plus WITH CHECK canonical text). Longer is TextCapacity (54000).
    object_text_bytes: usize = 256,
    /// Roles one policy names (TO ...). More raise ProgramLimitExceeded (54000).
    policy_roles: usize = 4,
    /// Instructions of one compiled regular expression (regex.sig, B11
    /// text): bounds expand into copies; a larger program is
    /// ProgramLimitExceeded (54000). Bracket sets and their non-ASCII
    /// ranges are sized from it. 1024 holds PostgreSQL's regex test of
    /// five nested capturing `(...)+` (each copies its atom once).
    regex_states: usize = 1024,
    /// Statements running inside an executing statement at once (B11 wave
    /// 4, nested.sig): the SQL of trigger functions and of functions called
    /// from expressions, and rule actions. Deeper is StackDepthExceeded
    /// (54001). Each one keeps the suspended statement's node pool, plans
    /// and expansion text in the free query workspace (WorkspaceCapacity,
    /// 54000, when they do not fit).
    nested_statements: usize = 8,
    /// SQL/XML (B11 wave 5 xml lane, xml_tree.sig / xpath.sig / xml_eval.sig):
    /// nodes of one parsed XML document (elements, attributes, text,
    /// comments, processing instructions, namespace declarations and the
    /// namespace-axis nodes XPath materializes), the nodes and syntax depth
    /// of one compiled XPath expression, and the scratch bytes one XML
    /// operation uses at once (decoded values, node sets, XPath strings,
    /// serialized results and table-mapping output). Going over any of
    /// them is ProgramLimitExceeded (54000). The Database keeps
    /// xml_nodes x node + xpath_nodes x expression + xml_bytes bytes.
    xml_nodes: usize = 1024,
    xpath_nodes: usize = 256,
    xpath_depth: usize = 64,
    xml_bytes: usize = 65536,
    /// Nesting of record values (B11 wave 6, records lane): a record whose
    /// field is a record counts 2. Deeper is StatementTooComplex (54001).
    record_depth: usize = 8,
    /// Client messages (B11 wave 6, messages lane, messages.sig): bytes of
    /// the running statement's error description (message, DETAIL, HINT,
    /// CONTEXT and object names together) and of one notice being built;
    /// the notices a session queues per statement and their text bytes.
    /// Text past these is cut at a UTF-8 boundary and notices past the
    /// queue are dropped: a diagnostic never fails a statement.
    message_bytes: usize = 2048,
    notices: usize = 16,
    notice_bytes: usize = 4096,
    /// Temporary relations (B11 wave 5, F531): tables, views and sequences
    /// one session's pg_temp_N schema holds at once (more are
    /// SessionCapacity, 54000), and the sessions holding such a schema at
    /// once (one more is SessionCapacity). They share the table and
    /// sequence slots with permanent relations.
    temp_relations: usize = 8,
    temp_sessions: usize = 8,
    /// Index-key programs (B11 wave 6 planner, index_key.sig): ops of one
    /// ordered index's compiled expression elements and the expression
    /// elements one program covers. An index whose expressions need more
    /// keeps them out of its order (the planner does not use them); no
    /// statement fails.
    index_key_ops: usize = 16,
    index_key_expressions: usize = 2,
    /// Out-of-line values (B12 wave 7, value-heap lane; docs/SQL_VALUE_HEAP.md):
    /// the largest single text, json, jsonb or bytea value a caller may
    /// allow through Database.bindValueMemory (PostgreSQL's 1 GB). Text
    /// longer than text_bytes lives out of line; without bound value memory
    /// it stays TextCapacity (54000) as before.
    max_value_bytes: usize = 1 << 30,
    /// Declarative partitioning (round 2, partitioning lane): bytes of one
    /// partition's encoded bound values (FOR VALUES IN / FROM ... TO, each
    /// value a tag and its payload; partition_key.sig). A bound needing
    /// more is ProgramLimitExceeded (54000) at CREATE / ATTACH.
    partition_bound_bytes: usize = 256,
};

pub fn workRows(comptime config: Config) usize {
    return if (config.work_rows == 0) config.rows_per_table else config.work_rows;
}

/// Cells a work row counts (Config.workspace_row_cells).
pub fn workRowCells(comptime config: Config) usize {
    if (config.workspace_row_cells == 0 or config.workspace_row_cells >= config.columns) return config.columns;
    return config.workspace_row_cells;
}

/// A stored column's number where catalogs keep one (keys, INCLUDE
/// columns, partition keys, ALTER TABLE sources, sequence owners, trigger
/// column lists): a byte up to 255 columns (its top values are sentinels),
/// 16 bits beyond (change-log definition format 10).
pub fn ColumnNumber(comptime config: Config) type {
    return if (config.columns <= 255) u8 else u16;
}

/// A table slot where transactions keep one (write sets, waits, locks): a
/// byte up to 256 tables, 16 bits beyond.
pub fn TableSlot(comptime config: Config) type {
    return if (config.tables <= 256) u8 else u16;
}

/// The slot a write-set entry names (mvcc.Write.table): a table, sequence,
/// schema, catalog relation or catalog object slot. A byte while tables and
/// sequences fit one, 16 bits otherwise (more than 255 sequences, SERIAL and
/// IDENTITY columns included).
pub fn WriteSlot(comptime config: Config) type {
    return if (config.tables <= 256 and config.sequences <= 256) u8 else u16;
}

pub fn projectionColumns(comptime config: Config) usize {
    if (config.projection_columns == 0) return config.columns;
    if (config.projection_columns < config.columns or config.projection_columns > 1664)
        @compileError("projection_columns must cover stored columns and stay within PostgreSQL's 1664 target columns");
    return config.projection_columns;
}

/// Pooled list entries of one statement (Config.statement_lists).
pub fn statementLists(comptime config: Config) usize {
    return if (config.statement_lists == 0) 4 * config.columns + 64 else config.statement_lists;
}

/// Select-list entries and plan output columns of one statement
/// (Config.statement_targets).
pub fn statementTargets(comptime config: Config) usize {
    const targets = comptime if (config.statement_targets == 0) 4 * projectionColumns(config) + 4 * config.subqueries else config.statement_targets;
    comptime {
        if (targets < projectionColumns(config)) @compileError("statement_targets must hold one full select list (projection_columns)");
    }
    return targets;
}

/// Cells per row that result memory is sized at (Config.result_width).
pub fn resultWidth(comptime config: Config) usize {
    if (config.result_width == 0) return projectionColumns(config);
    if (config.result_width > projectionColumns(config)) @compileError("result_width must not exceed projection_columns");
    return config.result_width;
}

pub fn resultRows(comptime config: Config) usize {
    return if (config.result_rows == 0) config.rows_per_table else config.result_rows;
}

pub const Error = error{
    Syntax,
    UnsupportedStatement,
    TableCapacity,
    ColumnCapacity,
    RowCapacity,
    NameCapacity,
    TextCapacity,
    PredicateCapacity,
    TableExists,
    TableNotFound,
    ColumnNotFound,
    DuplicateColumn,
    TypeMismatch,
    NotNullViolation,
    PrimaryKeyViolation,
    IntegerOverflow,
    /// SQLSTATE 54001: node pool or parser depth exhausted.
    StatementTooComplex,
    /// SQLSTATE 53200: no reclaimable row version or directory slot remains.
    VersionCapacity,
    /// SQLSTATE 53200: a change record does not fit its caller-owned buffer.
    TransactionLogCapacity,
    /// Unknown change-record version or a legacy SQL record outside the alpha grammar.
    UnsupportedLogVersion,
    /// Truncated, corrupt or structurally invalid change record.
    InvalidChangeRecord,
    /// A change record names an unknown OID, a conflicting rowid or exceeds capacity.
    ChangeRecordConflict,
    /// SQLSTATE 42883: no operator or function matches the argument types.
    UndefinedFunction,
    /// SQLSTATE 42725: an operator over untyped literals is ambiguous.
    AmbiguousFunction,
    /// SQLSTATE 42846: no cast exists between the two types.
    CannotCoerce,
    /// SQLSTATE 22P02: text is not valid input for the target type.
    InvalidTextRepresentation,
    InvalidName,
    /// SQLSTATE 22012.
    DivisionByZero,
    /// SQLSTATE2201F: square root/power domain error.
    InvalidArgumentForPowerFunction,
    /// SQLSTATE 22025: invalid LIKE escape string or reached trailing escape.
    InvalidEscapeSequence,
    /// SQLSTATE 22021: bytes that are not valid UTF-8 (pg_verifymbstr).
    CharacterNotInRepertoire,
    /// SQLSTATE 22011: negative substring length.
    SubstringError,
    /// SQLSTATE 2201E: logarithm of zero or a negative number.
    InvalidArgumentForLogarithm,
    /// SQLSTATE 54000: a requested character or value exceeds a fixed limit
    /// (chr of 0, a surrogate or a code point above U+10FFFF).
    ProgramLimitExceeded,
    /// SQLSTATE 42P02: a $n placeholder reached the engine unbound.
    UndefinedParameter,
    /// SQLSTATE 42P10: invalid ORDER BY reference or window-frame variable.
    InvalidColumnReference,
    /// Not an error for subtransaction purposes: the statement met a lock held
    /// by a live transaction and is parked (design §4.4/§4.5). Resume it by
    /// re-delivering the same statement.
    WouldBlock,
    /// SQLSTATE 40001: interim same-row conflict (unused once locks wait).
    SerializationFailure,
    /// SQLSTATE 40P01.
    DeadlockDetected,
    /// SQLSTATE 55P03: NOWAIT or lock_timeout.
    LockNotAvailable,
    /// SQLSTATE 57014: cancel request or statement_timeout.
    QueryCanceled,
    /// SQLSTATE 25P04: session termination at the transaction deadline.
    TransactionTimeout,
    /// SQLSTATE 53200: the transaction table is full.
    TransactionCapacity,
    /// SQLSTATE 53200: a transaction's write set (Config.tx_writes) is full.
    WriteSetCapacity,
    /// SQLSTATE 53200: the row-lock table or a lock's share holders are full.
    LockCapacity,
    /// SQLSTATE 53200: a catalog relation has no free version or row.
    CatalogCapacity,
    /// SQLSTATE 53200: too many savepoints in one transaction.
    SavepointCapacity,
    /// SQLSTATE 3B001.
    SavepointNotFound,
    /// SQLSTATE 25P01: SAVEPOINT/RELEASE/ROLLBACK TO outside a block.
    NoActiveTransaction,
    /// SQLSTATE 25006: the caller does not permit writes (storage unavailable).
    ReadOnlyTransaction,
    /// SQLSTATE 42704: unrecognized configuration parameter.
    UndefinedSetting,
    /// SQLSTATE 58P01: the requested tablespace has no location.
    UndefinedFile,
    /// SQLSTATE 58030: an operating-system file transfer failed.
    FileAccessFailure,
    /// SQLSTATE 22023: invalid value for a configuration parameter.
    InvalidSettingValue,
    /// SQLSTATE 22003: a NUMERIC, REAL/DOUBLE or SMALLINT value is out of range.
    NumericValueOutOfRange,
    /// SQLSTATE 54000: a NUMERIC result past the inline coefficient
    /// (Config.numeric_digits digits, display scale 120) has no out-of-line
    /// value memory to live in (none bound, or the region is full).
    NumericCapacity,
    /// SQLSTATE 22023: invalid type modifier or function argument.
    InvalidParameterValue,
    /// SQLSTATE 22007: text is not a valid date/time/interval.
    InvalidDatetimeFormat,
    /// SQLSTATE 22008: a date/time field or value is out of range.
    DatetimeFieldOverflow,
    /// SQLSTATE 22015: an input interval field is out of range.
    IntervalFieldOverflow,
    /// SQLSTATE 22P05: \u0000 in JSONB.
    UntranslatableCharacter,
    /// SQLSTATE 0A000: the statement needs a wall clock and none is available.
    ClockUnavailable,
    /// SQLSTATE 54000: the statement's query workspace (Config.work_rows) is full.
    WorkspaceCapacity,
    /// SQLSTATE 42803: an ungrouped column or misplaced aggregate.
    GroupingError,
    /// SQLSTATE 42P20: misplaced or nested window function.
    WindowingError,
    /// SQLSTATE 22013: negative window frame offset.
    InvalidWindowFrameOffset,
    /// SQLSTATE 22014: NTILE bucket count must be positive.
    InvalidArgumentForNtile,
    InvalidArgumentForNthValue,
    /// SQLSTATE 22004: NULL window frame offset.
    NullWindowFrameOffset,
    /// SQLSTATE 42702: an unqualified column name matches several relations.
    AmbiguousColumn,
    /// SQLSTATE 21000: a scalar subquery returned more than one row.
    CardinalityViolation,
    /// SQLSTATE 2201W: LIMIT is negative.
    InvalidRowCountInLimit,
    /// SQLSTATE 2201X: OFFSET is negative.
    InvalidRowCountInResultOffset,
    /// SQLSTATE 428C9: a value assigned to a GENERATED ALWAYS column.
    GeneratedAlways,
    /// SQLSTATE 42P17: invalid generated-column definition.
    InvalidObjectDefinition,
    /// SQLSTATE 2200H: nextval reached the sequence bound without CYCLE.
    SequenceLimit,
    /// SQLSTATE 55000: currval/lastval before nextval in this session.
    SequenceNotReady,
    /// SQLSTATE 42809: the relation is not of the expected kind.
    WrongObjectType,
    /// SQLSTATE 2BP01: an identity column owns the sequence.
    DependentObjects,
    /// SQLSTATE 42704: a named constraint (ON CONFLICT ON CONSTRAINT) does not exist.
    UndefinedObject,
    /// SQLSTATE 22P04: malformed COPY data (field count, quoting, header,
    /// binary signature).
    BadCopyFormat,
    /// SQLSTATE 22P03: a binary COPY field has the wrong length or layout.
    InvalidBinaryRepresentation,
    /// SQLSTATE 54000: the configured statement work budget was exhausted.
    QueryWorkLimit,
    /// SQLSTATE 22001: a value is longer than its declared length
    /// (VARCHAR(n)/CHAR(n) assignment or input).
    StringDataRightTruncation,
    /// SQLSTATE 22009: a time zone displacement beyond +-15:59:59.
    InvalidTimeZoneDisplacement,
    /// SQLSTATE 22026: a BIT(n) value does not have exactly n bits.
    StringDataLengthMismatch,
    /// SQLSTATE 23514: a row fails a CHECK constraint.
    CheckViolation,
    /// SQLSTATE 42710: a constraint or schema name is already in use.
    DuplicateObject,
    /// SQLSTATE 42P16: invalid table definition (several primary keys).
    InvalidTableDefinition,
    /// SQLSTATE 3F000: a schema name does not exist.
    UndefinedSchema,
    /// SQLSTATE 42P06: CREATE SCHEMA of an existing name.
    DuplicateSchema,
    /// SQLSTATE 42P18: the type of an expression (an empty ARRAY[]) cannot
    /// be determined.
    IndeterminateDatatype,
    /// SQLSTATE 2202E: mismatched array dimensions or subscripts.
    ArraySubscriptError,
    /// SQLSTATE 22000: invalid data (array_append to a multi-dimensional array).
    DataException,
    /// SQLSTATE 2200N: text is not well-formed XML content.
    InvalidXmlContent,
    /// SQLSTATE 2200M: text is not a well-formed XML document.
    InvalidXmlDocument,
    /// SQLSTATE 2200L: XMLSERIALIZE(DOCUMENT ...) of a value that is not one.
    NotAnXmlDocument,
    /// SQLSTATE 23503: a row violates a FOREIGN KEY constraint.
    ForeignKeyViolation,
    /// SQLSTATE 23P01: a row conflicts with an EXCLUDE constraint.
    ExclusionViolation,
    /// SQLSTATE 54000: a table's secondary indexes (Config.table_indexes)
    /// or a secondary index's entries (Config.index_entries) are full, or an
    /// ordered index reached its depth (index_depth) or entry size
    /// (index_key_bytes) limit.
    IndexCapacity,
    /// SQLSTATE 42830: a FOREIGN KEY whose referenced columns are not a
    /// primary key or unique constraint of the referenced table.
    InvalidForeignKey,
    /// SQLSTATE 55000: a materialized view that has not been populated.
    ObjectNotInPrerequisiteState,
    RestrictedNonSystemView,
    RestrictedNonSystemForeignTable,
    /// SQLSTATE 2202H: invalid TABLESAMPLE argument (B11).
    InvalidTablesampleArgument,
    /// SQLSTATE 2202G: NULL TABLESAMPLE REPEATABLE seed (B11).
    InvalidTablesampleRepeat,
    /// SQLSTATE 25001: a transaction mode set after the first query or in
    /// a subtransaction.
    ActiveSqlTransaction,
    /// SQLSTATE 26000: no such SQL prepared statement.
    StatementNotFound,
    /// SQLSTATE 34000: no such cursor.
    PortalNotFound,
    /// SQLSTATE 42P05: the prepared statement name is taken.
    DuplicateStatement,
    /// SQLSTATE 42P03: the cursor name is taken.
    DuplicatePortal,
    /// SQLSTATE 54000: a tx-session capacity (cursors, prepared statements,
    /// settings, LISTEN, NOTIFY queue, advisory locks, SERIALIZABLE records).
    SessionCapacity,
    // Routines, triggers and rules (B11 wave 3).
    /// SQLSTATE 42723: a function or procedure with this signature exists.
    DuplicateFunction,
    /// SQLSTATE 42P13: invalid function definition (return type, body).
    InvalidFunctionDefinition,
    /// SQLSTATE P0001: PL/pgSQL RAISE EXCEPTION.
    RaiseException,
    /// SQLSTATE P0002: SELECT ... INTO STRICT found no row.
    NoDataFound,
    /// SQLSTATE P0003: SELECT ... INTO STRICT found more than one row.
    TooManyRows,
    /// SQLSTATE 2F005: control reached the end of a function without RETURN.
    FunctionExecutedNoReturn,
    /// SQLSTATE 20000: CASE statement without a matching branch or ELSE.
    CaseNotFound,
    /// SQLSTATE 54001: routine or trigger nesting beyond Config.routine_depth.
    StackDepthExceeded,
    /// SQLSTATE 22004: NULL assigned to a NOT NULL PL/pgSQL variable.
    NullValueNotAllowed,
    /// SQLSTATE 22005: assignment to a CONSTANT PL/pgSQL variable.
    ErrorInAssignment,
    // SQL/JSON path errors (B11 json-agg lane, jsonpath_exec.c).
    /// SQLSTATE 22039: an array accessor or .size() on a non-array (strict).
    SqlJsonArrayNotFound,
    /// SQLSTATE 2203A: a missing key or a member accessor on a non-object (strict).
    SqlJsonMemberNotFound,
    /// SQLSTATE 2203C: a wildcard member accessor on a non-object (strict).
    SqlJsonObjectNotFound,
    /// SQLSTATE 22033: an invalid or out-of-bounds array subscript.
    InvalidSqlJsonSubscript,
    /// SQLSTATE 22038: an operand that is not a single numeric item, or a
    /// jsonb_path_match result that is not a single boolean.
    SingletonSqlJsonItemRequired,
    /// SQLSTATE 22036: an item method over a value of the wrong type.
    NonNumericSqlJsonItem,
    /// SQLSTATE 2203B: a unary operator over a non-numeric item.
    SqlJsonNumberNotFound,
    /// SQLSTATE 2203F: a JSON_TABLE column needs a scalar.
    SqlJsonScalarRequired,
    /// SQLSTATE 2203G: a SQL/JSON item cannot be cast to the column type.
    SqlJsonItemCannotBeCast,
    /// SQLSTATE 22034: a column path returned more than one item.
    MoreThanOneSqlJsonItem,
    /// SQLSTATE 22035: a column path returned no item (ERROR ON EMPTY).
    NoSqlJsonItem,
    /// SQLSTATE 42501: missing privilege, ownership or role attribute, or a
    /// new row violating a row-level security policy (B11 wave 3).
    InsufficientPrivilege,
    /// SQLSTATE 42939: a reserved role name (public, none, pg_*).
    ReservedName,
    /// SQLSTATE 55006: the object is in use (DROP ROLE of the current user).
    ObjectInUse,
    /// SQLSTATE 0LP01: a role grant that would make a role its own member.
    InvalidGrantOperation,
    /// SQLSTATE 42P21: two different explicit collations (COLLATE) meet in
    /// one expression (B11 text).
    CollationMismatch,
    /// SQLSTATE 2201B: a malformed regular expression (B11 text).
    InvalidRegularExpression,
    /// SQLSTATE 2200C: more than two escape-double-quote separators in a
    /// SIMILAR TO pattern (B11 text).
    InvalidEscapeCharacterUse,
    // Routines (B11 wave 4, routines-sig lane).
    /// SQLSTATE P0004: a PL/pgSQL ASSERT whose condition is false or NULL.
    AssertFailure,
    /// SQLSTATE 0Z002: GET STACKED DIAGNOSTICS outside an exception handler.
    StackedDiagnosticsAccessedWithoutActiveHandler,
    /// SQLSTATE 2D000: COMMIT / ROLLBACK inside a procedure where it is
    /// not allowed (a transaction block, or below a function call).
    InvalidTransactionTermination,
    /// SQLSTATE 2200T: XMLPI target "xml" or content with "?>" (B11 wave 4).
    InvalidXmlProcessingInstruction,
    /// SQLSTATE 2200S: XMLCOMMENT text with "--" or a trailing "-".
    InvalidXmlComment,
    /// SQLSTATE 27000: an UPDATE or DELETE target row was already changed
    /// by a statement its own triggers or functions ran (B11 wave 4).
    TriggeredDataChangeViolation,
    /// SQLSTATE 44000: a new row of an auto-updatable view violates its
    /// WITH CHECK OPTION (B11 wave 4).
    WithCheckOptionViolation,
    /// SQLSTATE 23001: a key an ON DELETE / ON UPDATE RESTRICT foreign key
    /// still references when the statement ends (ddl-dml, wave 4).
    RestrictViolation,
    /// SQLSTATE 22030: a duplicate key where JSON object keys must be
    /// unique (wave 4 text-json).
    DuplicateJsonObjectKeyValue,
    /// SQLSTATE 2200F: an empty string where one is not allowed
    /// (array_to_tsvector lexemes; wave 4 text-json).
    ZeroLengthCharacterString,
    /// SQLSTATE 24000: WHERE CURRENT OF names a cursor that is not on a
    /// row, not a simply updatable scan of the table, or held from a
    /// previous transaction (B11 wave 5).
    InvalidCursorState,
    /// SQLSTATE 10608: an invalid or failing XPath expression (B11 wave 5
    /// xml: libxml2's compile and evaluation errors).
    InvalidArgumentForXquery,
    /// SQLSTATE XX000: an internal error PostgreSQL raises without a code
    /// (an XPath namespace with an empty name cannot be registered; B11
    /// wave 5 xml).
    InternalError,
    /// SQLSTATE 42611: an invalid column definition, such as USING on a
    /// generated column's ALTER COLUMN TYPE (ddl-alter, wave 5).
    InvalidColumnDefinition,
    /// SQLSTATE 42P15: a CREATE SCHEMA element names another schema
    /// (ddl-alter, wave 5).
    InvalidSchemaDefinition,
    /// SQLSTATE 2201G: width_bucket count, bounds or NaN operands (wave 5
    /// text-json-time).
    InvalidArgumentForWidthBucket,
    /// SQLSTATE 42712: a JSON_TABLE column or path name used twice.
    DuplicateAlias,
    /// SQLSTATE 22031: a jsonpath datetime method's input is not a string
    /// or matches no datetime format.
    InvalidArgumentForSqlJsonDatetimeFunction,
    /// SQLSTATE 42P22: conflicting implicit collations reach a comparison
    /// or a ctype function (B11 wave 6, collations).
    IndeterminateCollation,
    /// SQLSTATE 3D000: a database name that does not exist (GRANT ON
    /// DATABASE, has_database_privilege; privileges lane, wave 6).
    DatabaseNotFound,
    DuplicateDatabase,
    /// SQLSTATE 42809: DROP DATABASE of a template database.
    DropTemplateDatabase,
    /// SQLSTATE 42P09: a whole-row reference names two FROM items (B11
    /// wave 6, records lane).
    AmbiguousAlias,
    /// SQLSTATE 55P04: an enum label this transaction added to an enum
    /// type created before it (domains lane, B11 wave 6).
    UnsafeNewEnumValueUsage,
    /// A PL/pgSQL RAISE of a SQLSTATE no engine error has (B11 wave 6,
    /// routines lane): the code is the database's raisedState().
    RaisedCondition,
    /// SQLSTATE 42P11: a statement that cannot be opened as a cursor (an
    /// INSERT / UPDATE / DELETE without RETURNING; B11 wave 6).
    InvalidCursorDefinition,
    /// SQLSTATE XX000: a value the change-log replay decoder would reject
    /// or read back differently; the statement fails instead of writing an
    /// unreplayable record (B12 wave 7, safety lane, RB-02).
    UnreplayableValue,
    /// SQLSTATE 42P19: an ill-formed WITH RECURSIVE query (parse_cte.c's
    /// checkWellFormedRecursion; B12 wave 7, RB-26).
    InvalidRecursion,
    /// SQLSTATE 53200: the value heap holds no room for an out-of-line value
    /// after collection (B12 wave 7, value-heap lane).
    ValueHeapCapacity,
};

/// Caller-owned execution accounting and interrupt polling. This is independent
/// of clocks/platforms: the caller's poll hook can enforce deadlines or cancel.
/// A hook must not execute SQL or mutate database storage. It may only inspect
/// time/interrupt state and return a terminal error. Checks never run during
/// rollback or durable publication, so cleanup/publication stay infallible.
pub const ExecutionControl = struct {
    context: ?*anyopaque = null,
    poll: ?*const fn (?*anyopaque) Error!void = null,
    max_work: u64 = 0,
    used: u64 = 0,
    poll_interval: u32 = 256,
    until_poll: u32 = 0,

    pub fn reset(self: *ExecutionControl, limit: u64) void {
        self.max_work = limit;
        self.used = 0;
        self.until_poll = 0;
    }

    pub fn checkpoint(self: *ExecutionControl) Error!void {
        if (self.max_work != 0 and self.used >= self.max_work) return error.QueryWorkLimit;
        if (self.used != 0xffffffffffffffff) self.used += 1;
        if (self.until_poll == 0) {
            if (self.poll) |poll| try poll(self.context);
            self.until_poll = @max(self.poll_interval, 1);
        }
        self.until_poll -= 1;
    }

    /// Equivalent to count checkpoint calls, including exact work-limit and
    /// callback positions. Jump only over the interval with no observable poll.
    pub fn advance(self:*ExecutionControl,count:usize) Error!void {
        var remaining=count;
        while(remaining!=0) {
            if(self.until_poll==0) {
                try self.checkpoint();remaining-=1;continue;
            }
            var steps=@min(remaining,@as(usize,self.until_poll));
            if(self.max_work!=0) {
                if(self.used>=self.max_work) return error.QueryWorkLimit;
                steps=@intCast(@min(@as(u64,@intCast(steps)),self.max_work-self.used));
            }
            self.used+|=@intCast(steps);
            self.until_poll-=@intCast(steps);remaining-=steps;
        }
    }
};

/// Session dialect. It changes only assignment coercion (MySQL/TDS BIT
/// clients send booleans as integer 0/1) and what an unqualified INTEGER
/// means (Config.integer_bits outside PostgreSQL). Expression typing is the
/// same in every dialect.
pub const Dialect = enum { postgres, mysql, tds };

/// Stored column / result types. `integer` is int8 (BIGINT) and
/// `integer32` int4 (INTEGER); the others are named after PostgreSQL.
/// The unnamed values are array types: the element's ordinal with
/// array_bit set (arrayData/elementData); there are no arrays of arrays.
pub const DataType = enum(u8) { integer, integer32, boolean, text, smallint, numeric, real, double, name, oid, date, timestamp, timestamptz, interval, json, jsonb, varchar, bpchar, uuid, bytea, time, timetz, bit, varbit, money, pg_lsn, xid8, int4range, int8range, numrange, daterange, tsrange, tstzrange, inet, cidr, macaddr, point, box, xml, jsonpath, regtype, tsvector, tsquery, mysql_bigint_unsigned, pg_internal_char, aclitem, xid, regproc,
    // B11 wave-4 types-ext: the void pseudo-type (function results only).
    void,
    macaddr8,
    lseg, line, path, polygon, circle,
    int4multirange, int8multirange, nummultirange, datemultirange, tsmultirange, tstzmultirange,
    // B11 wave 5 (composite lane): composite (row) values. The typmod holds
    // the composite type's OID, or -1 for an anonymous record.
    record,
    // B11 wave 6 (domains lane): enum values. The typmod holds the enum
    // type's OID.
    enum_value,
    // B11 wave 6 (routines lane): refcursor, a portal name stored as text.
    refcursor,
    // User range types (CREATE TYPE ... AS RANGE): one range and one
    // multirange value type per supported subtype (user_range_subtypes);
    // the typmod holds the range type's OID.
    ur_int2, ur_int4, ur_int8, ur_numeric, ur_float4, ur_float8, ur_text, ur_varchar, ur_bpchar, ur_name, ur_oid, ur_date, ur_timestamp, ur_timestamptz, ur_time, ur_timetz, ur_interval, ur_uuid, ur_inet, ur_bit, ur_varbit, ur_bytea, ur_money, ur_macaddr,
    umr_int2, umr_int4, umr_int8, umr_numeric, umr_float4, umr_float8, umr_text, umr_varchar, umr_bpchar, umr_name, umr_oid, umr_date, umr_timestamp, umr_timestamptz, umr_time, umr_timetz, umr_interval, umr_uuid, umr_inet, umr_bit, umr_varbit, umr_bytea, umr_money, umr_macaddr,
    // Transaction snapshots (xid8funcs.c / txid.c): canonical text cells.
    pg_snapshot, txid_snapshot,
    // User base types (CREATE TYPE name (INPUT = ..., OUTPUT = ...)): one
    // value type per built-in representation its I/O functions read and
    // write (user_base_reprs); the typmod holds the base type's OID.
    ub_int4, ub_int8, ub_text, ub_bool,
    // System column ctid (tid.c): a heap block and line pointer.
    tid,
    // User ranges and multiranges over user_range_extra_subtypes (round 15,
    // types lane): appended so the stored ordinals above stay as they are.
    ur_record, ur_int4array, umr_record, umr_int4array,
    // Over arrays of a composite or row type (round 23), appended too.
    ur_recordarray, umr_recordarray, _ };

/// Bound expression type. `unknown` is an untyped string or NULL literal
/// that has not been resolved by context yet. Unnamed values are array
/// types, encoded like DataType's (arrayType/elementType).
pub const Type = enum(u8) { unknown, int2, int4, int8, numeric, float4, float8, boolean, text, name, oid, date, timestamp, timestamptz, interval, json, jsonb, varchar, bpchar, uuid, bytea, time, timetz, bit, varbit, money, pg_lsn, xid8, int4range, int8range, numrange, daterange, tsrange, tstzrange, inet, cidr, macaddr, point, box, xml, jsonpath, regtype, tsvector, tsquery, mysql_bigint_unsigned, pg_internal_char, aclitem, xid, regproc,
    void,
    macaddr8,
    lseg, line, path, polygon, circle,
    int4multirange, int8multirange, nummultirange, datemultirange, tsmultirange, tstzmultirange,
    record,
    // B11 wave 6 (domains lane): enum values (typmod: the enum type's OID).
    enum_value,
    refcursor,
    ur_int2, ur_int4, ur_int8, ur_numeric, ur_float4, ur_float8, ur_text, ur_varchar, ur_bpchar, ur_name, ur_oid, ur_date, ur_timestamp, ur_timestamptz, ur_time, ur_timetz, ur_interval, ur_uuid, ur_inet, ur_bit, ur_varbit, ur_bytea, ur_money, ur_macaddr,
    umr_int2, umr_int4, umr_int8, umr_numeric, umr_float4, umr_float8, umr_text, umr_varchar, umr_bpchar, umr_name, umr_oid, umr_date, umr_timestamp, umr_timestamptz, umr_time, umr_timetz, umr_interval, umr_uuid, umr_inet, umr_bit, umr_varbit, umr_bytea, umr_money, umr_macaddr,
    // Transaction snapshots (xid8funcs.c / txid.c): canonical text cells.
    pg_snapshot, txid_snapshot,
    // User base types (CREATE TYPE name (INPUT = ..., OUTPUT = ...)): one
    // value type per built-in representation its I/O functions read and
    // write (user_base_reprs); the typmod holds the base type's OID.
    ub_int4, ub_int8, ub_text, ub_bool,
    // System column ctid (tid.c): a heap block and line pointer.
    tid,
    // User ranges and multiranges over user_range_extra_subtypes (round 15,
    // types lane): appended so the stored ordinals above stay as they are.
    ur_record, ur_int4array, umr_record, umr_int4array,
    // Over arrays of a composite or row type (round 23), appended too.
    ur_recordarray, umr_recordarray, _ };

/// Array types set this bit over the element type's ordinal.
pub const array_bit: u8 = 0x80;
/// pg_type `record` (RECORDOID): anonymous composite values.
pub const record_oid: u32 = 2249;
/// pg_type `anyenum`: the identity enum values carry where no enum type
/// names them (change records; domains lane).
pub const anyenum_oid: u32 = 3500;

/// An enum value (domains lane, B11 wave 6): its enum type and the
/// label's immutable sort key (catalog_objects enum labels). Values of one
/// type order by key; the label text comes from the catalog.
pub const EnumValue = struct { type_oid: u32 = 0, key: u64 = 0 };

/// An enum type's value type or its array type.
pub fn enumType(ty: Type) bool {
    return ty == .enum_value or elementType(ty) == .enum_value;
}

/// The type OID a record type and typmod report: the composite type's
/// OID, or `record` for an anonymous record (composite lane, B11 wave 5).
pub fn recordTypeOid(typmod: i32) u32 {
    return if (typmod > 0) @intCast(typmod) else record_oid;
}

/// The value type of a routine parameter or result type OID: a built-in
/// type, or an allocated OID taken as a composite type (record with the OID
/// as its typmod; composite lane). Null for anything else.
pub const OidType = struct { ty: Type, typmod: i32 };
pub fn oidType(oid: u32, typmod: i32) ?OidType {
    if (typeFromOid(oid)) |data_type| return .{ .ty = typeOfData(data_type), .typmod = typmod };
    if (oid >= 16384 and oid <= 0x7fffffff) {
        // A composite field of a user base type (baseFieldTypmod): its
        // value type with the base type's OID as typmod.
        if (baseFieldData(typmod)) |data_type| return .{ .ty = typeOfData(data_type), .typmod = @intCast(oid) };
        return .{ .ty = .record, .typmod = @intCast(oid) };
    }
    return null;
}
const data_type_count = @typeInfo(DataType).@"enum".field_names.len;
const type_count = @typeInfo(Type).@"enum".field_names.len;

// NULL-only catalog output for pg_attribute.attmissingval. Keep this
// pseudo-type out of the concrete type registry and the array encodings.
pub const catalog_anyarray: Type = @enumFromInt(127);
const catalog_anyarray_data: DataType = @enumFromInt(127);
pub const catalog_anyarray_oid: u32 = 2277;

// The anonymous record (2249) of a SEARCH BREADTH FIRST sequence column is
// the composite lane's record value (Type.record, typmod -1, a record cell;
// B11 wave 5). The record[] pseudo-type (2287) of DEPTH FIRST sequences and
// CYCLE paths (T133, proc-tx) is its PostgreSQL text form in a text cell:
// no table or view column has it (42P16) and, like catalog_anyarray, it
// stays out of the registry and the array encodings.
pub const record_type: Type = .record;
pub const record_array_type: Type = @enumFromInt(126);
const record_array_data: DataType = @enumFromInt(126);
pub const record_array_oid: u32 = 2287;

/// record[] (a pseudo-type no table column can have; its text form has no
/// record operators). Composite values are ordinary `record` values.
pub fn pseudoRecord(ty: Type) bool {
    return ty == record_array_type;
}

/// A column type no table may have: record[] (the pseudo-type, or an array
/// of anonymous records), or an anonymous record (42P16, "column has
/// pseudo-type record" / "record[]").
pub fn pseudoColumn(ty: Type, typmod: i32) bool {
    return ty == record_array_type or ((ty == .record or recordArray(ty)) and typmod <= 0);
}

/// The array type of a named element type (null for an array).
pub fn arrayData(element: DataType) ?DataType {
    const raw = @intFromEnum(element);
    // record[] (B11 wave 6, records lane): arrays of composite values; the
    // typmod holds the element's composite type OID.
    if (element == .mysql_bigint_unsigned or element == .void or raw >= data_type_count) return null;
    return @enumFromInt(raw | array_bit);
}

/// The element type of an array type (null for a scalar type).
pub fn elementData(data_type: DataType) ?DataType {
    const raw = @intFromEnum(data_type);
    if (raw < array_bit or raw & ~array_bit >= data_type_count) return null;
    const element: DataType = @enumFromInt(raw & ~array_bit);
    return if (element == .mysql_bigint_unsigned or element == .void) null else element;
}

pub fn arrayType(element: Type) ?Type {
    const raw = @intFromEnum(element);
    if (element == .unknown or element == .mysql_bigint_unsigned or element == .void or raw >= type_count) return null;
    return @enumFromInt(raw | array_bit);
}

pub fn elementType(ty: Type) ?Type {
    const raw = @intFromEnum(ty);
    if (raw < array_bit or raw & ~array_bit >= type_count or raw & ~array_bit == 0) return null;
    const element: Type = @enumFromInt(raw & ~array_bit);
    return if (element == .mysql_bigint_unsigned or element == .void) null else element;
}

pub fn isArray(ty: Type) bool {
    return elementType(ty) != null;
}

/// An array of composite values (records lane): its typmod is the element
/// composite type's OID, -1 for record[].
pub fn recordArray(ty: Type) bool {
    return elementType(ty) == .record;
}

/// Types of the B11 wave-4 types-ext lane without a btree or hash
/// operator class: ORDER BY, GROUP BY and DISTINCT over them are 42883.
pub fn unorderable(ty: Type) bool {
    return switch (ty) {
        .void, .lseg, .line, .path, .polygon, .circle => true,
        else => false,
    };
}

/// The subtypes a user range type (CREATE TYPE ... AS RANGE) may have, in
/// the order of the ur_* / umr_* value types. A user range over a domain
/// takes its base type.
pub const user_range_subtypes = [_]DataType{ .smallint, .integer32, .integer, .numeric, .real, .double, .text, .varchar, .bpchar, .name, .oid, .date, .timestamp, .timestamptz, .time, .timetz, .interval, .uuid, .inet, .bit, .varbit, .bytea, .money, .macaddr };
/// More subtypes (round 15, types lane), whose value types follow tid:
/// composite types (`record`; the bounds' composite type is the range
/// type's subtype OID), int4[], and arrays of a composite type (record[];
/// the subtype OID is the array type's).
pub const user_range_extra_subtypes = [_]DataType{ .record, arrayData(.integer32).?, arrayData(.record).? };
/// The extra subtypes whose value types stand next to each other
/// (ur_record, ur_int4array); ur_recordarray came later.
const user_range_extra_run = 2;
pub const user_range_count = user_range_subtypes.len + user_range_extra_subtypes.len;

/// The subtype of user range value types at `index` (userRangeIndex).
pub fn userRangeSubtype(index: usize) DataType {
    if (index < user_range_subtypes.len) return user_range_subtypes[index];
    return user_range_extra_subtypes[index - user_range_subtypes.len];
}

/// The user range value type (`multi`: multirange) over `subtype`.
pub fn userRangeData(subtype: DataType, multi: bool) ?DataType {
    for (user_range_subtypes, 0..) |candidate, index| if (candidate == subtype) {
        const first = if (multi) @intFromEnum(DataType.umr_int2) else @intFromEnum(DataType.ur_int2);
        return @enumFromInt(first + index);
    };
    for (user_range_extra_subtypes, 0..) |candidate, index| if (candidate == subtype) {
        if (index >= user_range_extra_run) return if (multi) .umr_recordarray else .ur_recordarray;
        const first = if (multi) @intFromEnum(DataType.umr_record) else @intFromEnum(DataType.ur_record);
        return @enumFromInt(first + index);
    };
    return null;
}

/// The index into user_range_subtypes of a user range (or multirange)
/// value type.
pub fn userRangeIndex(data_type: DataType) ?usize {
    const raw = @intFromEnum(data_type);
    if (raw >= @intFromEnum(DataType.ur_int2) and raw <= @intFromEnum(DataType.ur_macaddr)) return raw - @intFromEnum(DataType.ur_int2);
    if (raw >= @intFromEnum(DataType.umr_int2) and raw <= @intFromEnum(DataType.umr_macaddr)) return raw - @intFromEnum(DataType.umr_int2);
    if (raw >= @intFromEnum(DataType.ur_record) and raw <= @intFromEnum(DataType.ur_int4array)) return user_range_subtypes.len + raw - @intFromEnum(DataType.ur_record);
    if (raw >= @intFromEnum(DataType.umr_record) and raw <= @intFromEnum(DataType.umr_int4array)) return user_range_subtypes.len + raw - @intFromEnum(DataType.umr_record);
    if (data_type == .ur_recordarray or data_type == .umr_recordarray) return user_range_subtypes.len + user_range_extra_run;
    return null;
}

/// A user range or multirange value type (not an array of one).
pub fn userRangeValue(data_type: DataType) bool {
    return userRangeIndex(data_type) != null;
}

/// A user range or multirange value type or an array of one; its typmod
/// is the range type's OID (-1: unknown).
pub fn userRangeType(ty: Type) bool {
    return userRangeValue(dataTypeOf(elementType(ty) orelse ty));
}

/// A user range or multirange over a composite type or an array of one
/// (or an array of such ranges): its input function reads the bounds' row
/// type from the typmod, the range type's OID.
pub fn recordRangeType(ty: Type) bool {
    return switch (dataTypeOf(elementType(ty) orelse ty)) {
        .ur_record, .umr_record, .ur_recordarray, .umr_recordarray => true,
        else => false,
    };
}

/// The typmod the text of a value of type `ty` is read with: a type whose
/// typmod names the type itself (an array of composites, an enum, a range
/// over composites) needs it; any other takes its modifier afterwards.
pub fn inputTypmod(ty: Type, typmod: i32) i32 {
    return if (recordArray(ty) or enumType(ty) or recordRangeType(ty)) typmod else -1;
}

pub fn userMultirangeData(data_type: DataType) bool {
    const raw = @intFromEnum(data_type);
    return (raw >= @intFromEnum(DataType.umr_int2) and raw <= @intFromEnum(DataType.umr_macaddr)) or
        (raw >= @intFromEnum(DataType.umr_record) and raw <= @intFromEnum(DataType.umr_int4array)) or data_type == .umr_recordarray;
}

/// The built-in representations of user base types (ub_int4 ...): the
/// value types of the internal I/O functions a base type may name.
pub const user_base_reprs = [_]DataType{ .integer32, .integer, .text, .boolean };

/// The user base value type stored like `repr` (null: none).
pub fn userBaseData(repr: DataType) ?DataType {
    for (user_base_reprs, 0..) |candidate, index| if (candidate == repr) return @enumFromInt(@intFromEnum(DataType.ub_int4) + index);
    return null;
}

/// A user base value type (not an array of one): its representation.
pub fn userBaseRepr(data_type: DataType) ?DataType {
    const raw = @intFromEnum(data_type);
    if (raw >= @intFromEnum(DataType.ub_int4) and raw <= @intFromEnum(DataType.ub_bool)) return user_base_reprs[raw - @intFromEnum(DataType.ub_int4)];
    return null;
}

pub fn userBaseValue(data_type: DataType) bool {
    return userBaseRepr(data_type) != null;
}

/// A user base value type or an array of one; its typmod is the base
/// type's OID.
pub fn userBaseType(ty: Type) bool {
    return userBaseValue(dataTypeOf(elementType(ty) orelse ty));
}

/// The built-in value type a user base value is stored as (itself
/// otherwise; arrays map their elements).
pub fn userBaseReprType(ty: Type) Type {
    if (elementType(ty)) |element| {
        const repr = userBaseRepr(dataTypeOf(element)) orelse return ty;
        return arrayType(typeOfData(repr)) orelse ty;
    }
    const repr = userBaseRepr(dataTypeOf(ty)) orelse return ty;
    return typeOfData(repr);
}

/// pg_type OID of a user base value type whose typmod is the base type's
/// OID: the type and its array type take two consecutive OIDs.
pub fn userBaseOid(data_type: DataType, typmod: i32) u32 {
    if (typmod <= 0) return 0;
    return @as(u32, @intCast(typmod)) + @intFromBool(elementData(data_type) != null);
}

/// A composite attribute of a user base type (round 17, types lane): the
/// field names the base type's OID (atttypid) and marks its typmod with
/// the representation, -2 - its index in user_base_reprs (a base type's
/// representation never changes after CREATE TYPE). Composite and row
/// type fields of other user OIDs keep typmod -1.
pub fn baseFieldTypmod(data_type: DataType) ?i32 {
    const raw = @intFromEnum(data_type);
    if (raw < @intFromEnum(DataType.ub_int4) or raw > @intFromEnum(DataType.ub_bool)) return null;
    return -2 - @as(i32, raw - @intFromEnum(DataType.ub_int4));
}

/// The user base value type a composite field's typmod marks (null: not
/// a base type field).
pub fn baseFieldData(typmod: i32) ?DataType {
    if (typmod > -2 or typmod < -1 - @as(i32, user_base_reprs.len)) return null;
    return @enumFromInt(@intFromEnum(DataType.ub_int4) + @as(u8, @intCast(-2 - typmod)));
}

/// pg_type OID of a user range value type whose typmod is the range type's
/// OID: the range, its array, the multirange and its array take four
/// consecutive OIDs.
pub fn userRangeOid(data_type: DataType, typmod: i32) u32 {
    if (typmod <= 0) return typeOid(data_type);
    const base: u32 = @intCast(typmod);
    if (elementData(data_type)) |element| return base + if (userMultirangeData(element)) @as(u32, 3) else 1;
    return base + if (userMultirangeData(data_type)) @as(u32, 2) else 0;
}

/// The subtype of a range type (null otherwise).
pub fn rangeSubtype(ty: Type) ?Type {
    {
        const raw = @intFromEnum(ty);
        if (raw >= @intFromEnum(Type.ur_int2) and raw <= @intFromEnum(Type.ur_macaddr))
            return typeOfData(user_range_subtypes[raw - @intFromEnum(Type.ur_int2)]);
        if (raw >= @intFromEnum(Type.ur_record) and raw <= @intFromEnum(Type.ur_int4array))
            return typeOfData(user_range_extra_subtypes[raw - @intFromEnum(Type.ur_record)]);
        if (ty == .ur_recordarray) return arrayType(.record);
    }
    return switch (ty) {
        .int4range => .int4,
        .int8range => .int8,
        .numrange => .numeric,
        .daterange => .date,
        .tsrange => .timestamp,
        .tstzrange => .timestamptz,
        else => null,
    };
}

/// The range type over a subtype stored as `subtype` (one per subtype).
pub fn rangeOfData(subtype: DataType) ?DataType {
    return switch (subtype) {
        .integer32 => .int4range,
        .integer => .int8range,
        .numeric => .numrange,
        .date => .daterange,
        .timestamp => .tsrange,
        .timestamptz => .tstzrange,
        else => null,
    };
}

pub fn isRange(ty: Type) bool {
    return rangeSubtype(ty) != null;
}

pub inline fn dataTypeOf(ty: Type) DataType {
    return data_types_of[@intFromEnum(ty)];
}

/// dataTypeMapped of every representable type: read many times while a
/// statement is planned.
const data_types_of = blk: {
    @setEvalBranchQuota(100_000);
    var out: [256]DataType = undefined;
    for (&out, 0..) |*entry, raw| entry.* = dataTypeMapped(@enumFromInt(raw));
    break :blk out;
};

fn dataTypeMapped(ty: Type) DataType {
    {
        const raw = @intFromEnum(ty);
        if (raw >= @intFromEnum(Type.ur_int2) and raw <= @intFromEnum(Type.umr_macaddr))
            return @enumFromInt(raw - @intFromEnum(Type.ur_int2) + @intFromEnum(DataType.ur_int2));
        if (raw >= @intFromEnum(Type.ur_record) and raw <= @intFromEnum(Type.umr_int4array))
            return @enumFromInt(raw - @intFromEnum(Type.ur_record) + @intFromEnum(DataType.ur_record));
    }
    return switch (ty) {
        catalog_anyarray => catalog_anyarray_data,
        record_array_type => record_array_data,
        .ur_recordarray => .ur_recordarray,
        .umr_recordarray => .umr_recordarray,
        .int2 => .smallint,
        .int4 => .integer32,
        .int8 => .integer,
        .numeric => .numeric,
        .mysql_bigint_unsigned => .mysql_bigint_unsigned,
        .float4 => .real,
        .float8 => .double,
        .boolean => .boolean,
        .text, .unknown => .text,
        .name => .name,
        .oid => .oid,
        .xid => .xid,
        .date => .date,
        .timestamp => .timestamp,
        .timestamptz => .timestamptz,
        .interval => .interval,
        .json => .json,
        .jsonb => .jsonb,
        .varchar => .varchar,
        .bpchar => .bpchar,
        .uuid => .uuid,
        .bytea => .bytea,
        .time => .time,
        .timetz => .timetz,
        .bit => .bit,
        .varbit => .varbit,
        .money => .money,
        .pg_lsn => .pg_lsn,
        .xid8 => .xid8,
        .int4range => .int4range,
        .int8range => .int8range,
        .numrange => .numrange,
        .daterange => .daterange,
        .tsrange => .tsrange,
        .tstzrange => .tstzrange,
        .inet => .inet,
        .cidr => .cidr,
        .macaddr => .macaddr,
        .point => .point,
        .box => .box,
        .xml => .xml,
        .jsonpath => .jsonpath,
        .regtype => .regtype,
        .regproc => .regproc,
        .tsvector => .tsvector,
        .tsquery => .tsquery,
        .pg_internal_char => .pg_internal_char,
        .aclitem => .aclitem,
        .void => .void,
        .macaddr8 => .macaddr8,
        .lseg => .lseg,
        .line => .line,
        .path => .path,
        .polygon => .polygon,
        .circle => .circle,
        .int4multirange => .int4multirange,
        .int8multirange => .int8multirange,
        .nummultirange => .nummultirange,
        .datemultirange => .datemultirange,
        .tsmultirange => .tsmultirange,
        .tstzmultirange => .tstzmultirange,
        .record => .record,
        .enum_value => .enum_value,
        .refcursor => .refcursor,
        .pg_snapshot => .pg_snapshot,
        .txid_snapshot => .txid_snapshot,
        .ub_int4 => .ub_int4,
        .ub_int8 => .ub_int8,
        .ub_text => .ub_text,
        .ub_bool => .ub_bool,
        .tid => .tid,
        else => if (elementType(ty)) |element| arrayData(dataTypeMapped(element)) orelse .text else .text,
    };
}

pub inline fn typeOfData(data_type: DataType) Type {
    return types_of_data[@intFromEnum(data_type)];
}

/// typeMapped of every representable data type.
const types_of_data = blk: {
    @setEvalBranchQuota(100_000);
    var out: [256]Type = undefined;
    for (&out, 0..) |*entry, raw| entry.* = typeMapped(@enumFromInt(raw));
    break :blk out;
};

fn typeMapped(data_type: DataType) Type {
    {
        const raw = @intFromEnum(data_type);
        if (raw >= @intFromEnum(DataType.ur_int2) and raw <= @intFromEnum(DataType.umr_macaddr))
            return @enumFromInt(raw - @intFromEnum(DataType.ur_int2) + @intFromEnum(Type.ur_int2));
        if (raw >= @intFromEnum(DataType.ur_record) and raw <= @intFromEnum(DataType.umr_int4array))
            return @enumFromInt(raw - @intFromEnum(DataType.ur_record) + @intFromEnum(Type.ur_record));
    }
    return switch (data_type) {
        catalog_anyarray_data => catalog_anyarray,
        record_array_data => record_array_type,
        .ur_recordarray => .ur_recordarray,
        .umr_recordarray => .umr_recordarray,
        .smallint => .int2,
        .integer32 => .int4,
        .integer => .int8,
        .numeric => .numeric,
        .mysql_bigint_unsigned => .mysql_bigint_unsigned,
        .real => .float4,
        .double => .float8,
        .boolean => .boolean,
        .text => .text,
        .name => .name,
        .oid => .oid,
        .xid => .xid,
        .date => .date,
        .timestamp => .timestamp,
        .timestamptz => .timestamptz,
        .interval => .interval,
        .json => .json,
        .jsonb => .jsonb,
        .varchar => .varchar,
        .bpchar => .bpchar,
        .uuid => .uuid,
        .bytea => .bytea,
        .time => .time,
        .timetz => .timetz,
        .bit => .bit,
        .varbit => .varbit,
        .money => .money,
        .pg_lsn => .pg_lsn,
        .xid8 => .xid8,
        .int4range => .int4range,
        .int8range => .int8range,
        .numrange => .numrange,
        .daterange => .daterange,
        .tsrange => .tsrange,
        .tstzrange => .tstzrange,
        .inet => .inet,
        .cidr => .cidr,
        .macaddr => .macaddr,
        .point => .point,
        .box => .box,
        .xml => .xml,
        .jsonpath => .jsonpath,
        .regtype => .regtype,
        .regproc => .regproc,
        .tsvector => .tsvector,
        .tsquery => .tsquery,
        .pg_internal_char => .pg_internal_char,
        .aclitem => .aclitem,
        .void => .void,
        .macaddr8 => .macaddr8,
        .lseg => .lseg,
        .line => .line,
        .path => .path,
        .polygon => .polygon,
        .circle => .circle,
        .int4multirange => .int4multirange,
        .int8multirange => .int8multirange,
        .nummultirange => .nummultirange,
        .datemultirange => .datemultirange,
        .tsmultirange => .tsmultirange,
        .tstzmultirange => .tstzmultirange,
        .record => .record,
        .enum_value => .enum_value,
        .pg_snapshot => .pg_snapshot,
        .txid_snapshot => .txid_snapshot,
        .refcursor => .refcursor,
        .ub_int4 => .ub_int4,
        .ub_int8 => .ub_int8,
        .ub_text => .ub_text,
        .ub_bool => .ub_bool,
        .tid => .tid,
        else => if (elementData(data_type)) |element| arrayType(typeMapped(element)) orelse .text else .text,
    };
}

/// Static type table (pg_type subset): OID, typname, typlen, typcategory,
/// array type OID (arrays are reported for catalog fidelity only).
/// PostgreSQL type ABI metadata. Alignment does not describe the Cell layout.
pub const pg_name_bytes = 64;
pub const TypeInfo = struct { oid: u32, name: []const u8, len: i16, category: u8, array: u32, alignment: u8 = 'i' };

/// Catalog identity of a projected nominal type, separate from its value
/// representation. A zero OID denotes ordinary built-in metadata.
pub const NominalColumnType = struct {
    oid: u32 = 0,
    len: i16 = 0,
    /// regclass / regtype / regnamespace: an OID value that prints as the
    /// object's name; vector: an int2vector / oidvector array (catalog
    /// lane, B11 wave 6).
    representation: enum(u8) { scalar, flat_record, regclass, regtype, regnamespace, vector, regprocedure, regrole, regoper, regoperator, regcollation, regconfig, regdictionary } = .scalar,
};

/// A column of a reg type (an OID whose typmod names the type), int2vector
/// or oidvector: the typmod is ast.sig's marker.
pub fn markedColumn(data_type: DataType, typmod: i32) bool {
    const ast = @import("ast.sig");
    if (data_type == .oid) return ast.regKind(typmod) != .none;
    if (data_type == comptime arrayData(.smallint).?) return typmod == ast.int2vector_typmod;
    if (data_type == comptime arrayData(.oid).?) return typmod == ast.oidvector_typmod;
    return false;
}

/// The pg_type OID a marked column shows (0 for any other column).
pub fn markedTypeOid(data_type: DataType, typmod: i32) u32 {
    if (typmod >= -1 or !markedColumn(data_type, typmod)) return 0;
    const ast = @import("ast.sig");
    return switch (typmod) {
        ast.int2vector_typmod => 22,
        ast.oidvector_typmod => 30,
        else => ast.regOid(ast.regKind(typmod)),
    };
}

/// The pg_type OID of a column's type, built-in or marked.
pub fn columnTypeOid(data_type: DataType, typmod: i32) u32 {
    const marked = markedTypeOid(data_type, typmod);
    return if (marked != 0) marked else typeOid(data_type);
}

/// The durable typmod constraints shared by table and composite definitions.
/// An array's typmod belongs to its element type.
pub fn validTypeTypmod(comptime config: Config, data_type: DataType, typmod: i32) bool {
    if (typmod < -1 and markedColumn(data_type, typmod)) return true;
    return switch (elementData(data_type) orelse data_type) {
        .mysql_bigint_unsigned => typmod == -1 and config.numeric_digits >= 20,
        .numeric => typmod == -1 or blk: {
            const decoded = numeric.Ops(config.numeric_digits).decodeTypmod(typmod) orelse break :blk false;
            break :blk decoded.precision >= 1 and decoded.precision <= 1000 and decoded.scale >= -1000 and decoded.scale <= 1000;
        },
        .timestamp, .timestamptz, .time, .timetz => typmod >= -1 and typmod <= 6,
        // INTERVAL fields / precision (wave 5).
        .interval => @import("interval_text.sig").validTypmod(typmod),
        .varchar, .bpchar => character.validTypmod(typmod),
        .bit, .varbit => bit_string.validTypmod(typmod),
        // A composite column's typmod is its type's OID (composite lane);
        // so is an enum column's (domains lane).
        .record, .enum_value, .ub_int4, .ub_int8, .ub_text, .ub_bool => typmod > 0,
        else => typmod == -1 or (userRangeValue(elementData(data_type) orelse data_type) and typmod > 0),
    };
}

pub inline fn typeInfo(data_type: DataType) TypeInfo {
    return type_infos[@intFromEnum(data_type)];
}

/// typeInfoOf every representable data type.
const type_infos = blk: {
    @setEvalBranchQuota(200_000);
    var out: [256]TypeInfo = undefined;
    for (&out, 0..) |*entry, raw| entry.* = typeInfoOf(@enumFromInt(raw));
    break :blk out;
};

fn typeInfoOf(data_type: DataType) TypeInfo {
    if (elementData(data_type)) |element| {
        const base = baseInfo(element);
        return .{ .oid = base.array, .name = array_names[@intFromEnum(element)], .len = -1, .category = 'A', .array = 0, .alignment = if (base.alignment == 'd') 'd' else 'i' };
    }
    return baseInfo(data_type);
}

/// typname of each named type's array type: `_` + the element typname.
const array_names = blk: {
    const fields = @typeInfo(DataType).@"enum".field_names;
    var names: [fields.len][]const u8 = undefined;
    for (fields, 0..) |field, index| names[index] = "_" ++ baseInfo(@field(DataType, field)).name;
    break :blk names;
};

/// SQL spelling of each named type's array type (`integer[]`).
const array_sql_names = blk: {
    const fields = @typeInfo(DataType).@"enum".field_names;
    var names: [fields.len][]const u8 = undefined;
    for (fields, 0..) |field, index| names[index] = baseSqlName(@field(DataType, field)) ++ "[]";
    break :blk names;
};

fn baseInfo(data_type: DataType) TypeInfo {
    return switch (data_type) {
        catalog_anyarray_data => .{ .oid = catalog_anyarray_oid, .name = "anyarray", .len = -1, .category = 'P', .array = 0, .alignment = 'd' },
        record_array_data => .{ .oid = record_array_oid, .name = "_record", .len = -1, .category = 'P', .array = 0, .alignment = 'd' },
        .aclitem => .{ .oid = 1033, .name = "aclitem", .len = 16, .category = 'U', .array = 1034, .alignment = 'd' },
        .pg_internal_char => .{ .oid = 18, .name = "char", .len = 1, .category = 'Z', .array = 1002, .alignment = 'c' },
        .boolean => .{ .oid = 16, .name = "bool", .len = 1, .category = 'B', .array = 1000, .alignment = 'c' },
        .name => .{ .oid = 19, .name = "name", .len = pg_name_bytes, .category = 'S', .array = 1003, .alignment = 'c' },
        .integer => .{ .oid = 20, .name = "int8", .len = 8, .category = 'N', .array = 1016, .alignment = 'd' },
        .smallint => .{ .oid = 21, .name = "int2", .len = 2, .category = 'N', .array = 1005, .alignment = 's' },
        .integer32 => .{ .oid = 23, .name = "int4", .len = 4, .category = 'N', .array = 1007 },
        .text => .{ .oid = 25, .name = "text", .len = -1, .category = 'S', .array = 1009 },
        .xid => .{ .oid = 28, .name = "xid", .len = 4, .category = 'U', .array = 1011 },
        .tid => .{ .oid = 27, .name = "tid", .len = 6, .category = 'U', .array = 1010, .alignment = 's' },
        .oid => .{ .oid = 26, .name = "oid", .len = 4, .category = 'N', .array = 1028 },
        .json => .{ .oid = 114, .name = "json", .len = -1, .category = 'U', .array = 199 },
        .real => .{ .oid = 700, .name = "float4", .len = 4, .category = 'N', .array = 1021 },
        .double => .{ .oid = 701, .name = "float8", .len = 8, .category = 'N', .array = 1022, .alignment = 'd' },
        .date => .{ .oid = 1082, .name = "date", .len = 4, .category = 'D', .array = 1182 },
        .timestamp => .{ .oid = 1114, .name = "timestamp", .len = 8, .category = 'D', .array = 1115, .alignment = 'd' },
        .timestamptz => .{ .oid = 1184, .name = "timestamptz", .len = 8, .category = 'D', .array = 1185, .alignment = 'd' },
        .interval => .{ .oid = 1186, .name = "interval", .len = 16, .category = 'T', .array = 1187, .alignment = 'd' },
        .numeric => .{ .oid = 1700, .name = "numeric", .len = -1, .category = 'N', .array = 1231 },
        // PostgreSQL wire and catalog columns expose the exact NUMERIC
        // representation. The change log encodes the unsigned type separately.
        .mysql_bigint_unsigned => .{ .oid = 1700, .name = "numeric", .len = -1, .category = 'N', .array = 0 },
        .jsonb => .{ .oid = 3802, .name = "jsonb", .len = -1, .category = 'U', .array = 3807 },
        .bpchar => .{ .oid = 1042, .name = "bpchar", .len = -1, .category = 'S', .array = 1014 },
        .varchar => .{ .oid = 1043, .name = "varchar", .len = -1, .category = 'S', .array = 1015 },
        .uuid => .{ .oid = 2950, .name = "uuid", .len = 16, .category = 'U', .array = 2951, .alignment = 'c' },
        .bytea => .{ .oid = 17, .name = "bytea", .len = -1, .category = 'U', .array = 1001 },
        .time => .{ .oid = 1083, .name = "time", .len = 8, .category = 'D', .array = 1183, .alignment = 'd' },
        .timetz => .{ .oid = 1266, .name = "timetz", .len = 12, .category = 'D', .array = 1270, .alignment = 'd' },
        .bit => .{ .oid = 1560, .name = "bit", .len = -1, .category = 'V', .array = 1561 },
        .varbit => .{ .oid = 1562, .name = "varbit", .len = -1, .category = 'V', .array = 1563 },
        .money => .{ .oid = 790, .name = "money", .len = 8, .category = 'N', .array = 791, .alignment = 'd' },
        .pg_lsn => .{ .oid = 3220, .name = "pg_lsn", .len = 8, .category = 'U', .array = 3221, .alignment = 'd' },
        .xid8 => .{ .oid = 5069, .name = "xid8", .len = 8, .category = 'U', .array = 271, .alignment = 'd' },
        .int4range => .{ .oid = 3904, .name = "int4range", .len = -1, .category = 'R', .array = 3905 },
        .int8range => .{ .oid = 3926, .name = "int8range", .len = -1, .category = 'R', .array = 3927, .alignment = 'd' },
        .numrange => .{ .oid = 3906, .name = "numrange", .len = -1, .category = 'R', .array = 3907 },
        .daterange => .{ .oid = 3912, .name = "daterange", .len = -1, .category = 'R', .array = 3913 },
        .tsrange => .{ .oid = 3908, .name = "tsrange", .len = -1, .category = 'R', .array = 3909, .alignment = 'd' },
        .tstzrange => .{ .oid = 3910, .name = "tstzrange", .len = -1, .category = 'R', .array = 3911, .alignment = 'd' },
        .inet => .{ .oid = 869, .name = "inet", .len = -1, .category = 'I', .array = 1041 },
        .cidr => .{ .oid = 650, .name = "cidr", .len = -1, .category = 'I', .array = 651 },
        .macaddr => .{ .oid = 829, .name = "macaddr", .len = 6, .category = 'U', .array = 1040 },
        .point => .{ .oid = 600, .name = "point", .len = 16, .category = 'G', .array = 1017, .alignment = 'd' },
        .box => .{ .oid = 603, .name = "box", .len = 32, .category = 'G', .array = 1020, .alignment = 'd' },
        .xml => .{ .oid = 142, .name = "xml", .len = -1, .category = 'U', .array = 143 },
        .jsonpath => .{ .oid = 4072, .name = "jsonpath", .len = -1, .category = 'U', .array = 4073 },
        .regproc => .{ .oid = 24, .name = "regproc", .len = 4, .category = 'N', .array = 1008 },
        .regtype => .{ .oid = 2206, .name = "regtype", .len = 4, .category = 'N', .array = 2211 },
        .tsvector => .{ .oid = 3614, .name = "tsvector", .len = -1, .category = 'U', .array = 3643 },
        .tsquery => .{ .oid = 3615, .name = "tsquery", .len = -1, .category = 'U', .array = 3645 },
        .void => .{ .oid = 2278, .name = "void", .len = 4, .category = 'P', .array = 0 },
        .macaddr8 => .{ .oid = 774, .name = "macaddr8", .len = 8, .category = 'U', .array = 775 },
        .lseg => .{ .oid = 601, .name = "lseg", .len = 32, .category = 'G', .array = 1018, .alignment = 'd' },
        .line => .{ .oid = 628, .name = "line", .len = 24, .category = 'G', .array = 629, .alignment = 'd' },
        .path => .{ .oid = 602, .name = "path", .len = -1, .category = 'G', .array = 1019, .alignment = 'd' },
        .polygon => .{ .oid = 604, .name = "polygon", .len = -1, .category = 'G', .array = 1027, .alignment = 'd' },
        .circle => .{ .oid = 718, .name = "circle", .len = 24, .category = 'G', .array = 719, .alignment = 'd' },
        .int4multirange => .{ .oid = 4451, .name = "int4multirange", .len = -1, .category = 'R', .array = 6150 },
        .int8multirange => .{ .oid = 4536, .name = "int8multirange", .len = -1, .category = 'R', .array = 6157, .alignment = 'd' },
        .nummultirange => .{ .oid = 4532, .name = "nummultirange", .len = -1, .category = 'R', .array = 6151 },
        .datemultirange => .{ .oid = 4535, .name = "datemultirange", .len = -1, .category = 'R', .array = 6155 },
        .tsmultirange => .{ .oid = 4533, .name = "tsmultirange", .len = -1, .category = 'R', .array = 6152, .alignment = 'd' },
        .tstzmultirange => .{ .oid = 4534, .name = "tstzmultirange", .len = -1, .category = 'R', .array = 6153, .alignment = 'd' },
        .record => .{ .oid = record_oid, .name = "record", .len = -1, .category = 'P', .array = record_array_oid, .alignment = 'd' },
        // Enum values (domains lane): a pseudo identity; their enum type's
        // OID is the typmod. Arrays of them have none either.
        .enum_value => .{ .oid = anyenum_oid, .name = "anyenum", .len = 4, .category = 'E', .array = 0 },
        .refcursor => .{ .oid = 1790, .name = "refcursor", .len = -1, .category = 'U', .array = 2201 },
        .pg_snapshot => .{ .oid = 5038, .name = "pg_snapshot", .len = -1, .category = 'U', .array = 5039, .alignment = 'd' },
        .txid_snapshot => .{ .oid = 2970, .name = "txid_snapshot", .len = -1, .category = 'U', .array = 2949, .alignment = 'd' },
        // User base values: no identity of their own; the base type's OID
        // is the typmod (userBaseOid).
        .ub_int4 => .{ .oid = 0, .name = "", .len = 4, .category = 'U', .array = 0 },
        .ub_int8 => .{ .oid = 0, .name = "", .len = 8, .category = 'U', .array = 0, .alignment = 'd' },
        .ub_text => .{ .oid = 0, .name = "", .len = -1, .category = 'U', .array = 0 },
        .ub_bool => .{ .oid = 0, .name = "", .len = 1, .category = 'U', .array = 0, .alignment = 'c' },
        // User range values: pseudo identities; the range type's OID is
        // the typmod (userRangeOid).
        else => if (userRangeIndex(data_type) != null)
            (if (userMultirangeData(data_type)) .{ .oid = 4537, .name = "anymultirange", .len = -1, .category = 'R', .array = 0 } else .{ .oid = 3831, .name = "anyrange", .len = -1, .category = 'R', .array = 0 })
        else
            .{ .oid = 0, .name = "", .len = -1, .category = 'A', .array = 0 },
    };
}

/// PostgreSQL type OIDs carried by change records and descriptions.
pub fn typeOid(data_type: DataType) u32 {
    return typeInfo(data_type).oid;
}

/// PostgreSQL's default storage policy for catalog output.
pub fn typeStorage(data_type: DataType) u8 {
    return switch (data_type) {
        .numeric, .mysql_bigint_unsigned, .cidr, .inet => 'm',
        .tsquery => 'p',
        else => if (typeInfo(data_type).len < 0) 'x' else 'p',
    };
}

/// BIGINT UNSIGNED deliberately reuses the exact Numeric cell format.
/// A zero-scale finite value in the u64 range is its canonical representation.
pub fn mysqlUnsignedValue(value: *const numeric.Numeric) ?u64 {
    if (value.special != .finite or value.negative or value.dscale != 0 or value.long) return null;
    const magnitude = value.coef();
    if (magnitude > 18446744073709551615) return null;
    return @intCast(magnitude);
}

/// SQL spelling of a type (format_type with no typmod, regtype output,
/// information_schema.columns.data_type).
pub fn sqlTypeName(data_type: DataType) []const u8 {
    if (elementData(data_type)) |element| return array_sql_names[@intFromEnum(element)];
    return baseSqlName(data_type);
}

fn baseSqlName(data_type: DataType) []const u8 {
    return switch (data_type) {
        record_array_data => "record[]",
        .integer => "bigint",
        .integer32 => "integer",
        .smallint => "smallint",
        .boolean => "boolean",
        .text => "text",
        .numeric, .mysql_bigint_unsigned => "numeric",
        .real => "real",
        .double => "double precision",
        .name => "name",
        .oid => "oid",
        .xid => "xid",
        .tid => "tid",
        .date => "date",
        .timestamp => "timestamp without time zone",
        .timestamptz => "timestamp with time zone",
        .interval => "interval",
        .json => "json",
        .jsonb => "jsonb",
        .varchar => "character varying",
        .bpchar => "character",
        .uuid => "uuid",
        .bytea => "bytea",
        .time => "time without time zone",
        .timetz => "time with time zone",
        .bit => "bit",
        .varbit => "bit varying",
        .money => "money",
        .pg_lsn => "pg_lsn",
        .xid8 => "xid8",
        .int4range => "int4range",
        .int8range => "int8range",
        .numrange => "numrange",
        .daterange => "daterange",
        .tsrange => "tsrange",
        .tstzrange => "tstzrange",
        .inet => "inet",
        .cidr => "cidr",
        .macaddr => "macaddr",
        .point => "point",
        .box => "box",
        .xml => "xml",
        .jsonpath => "jsonpath",
        .regtype => "regtype",
        .regproc => "regproc",
        .tsvector => "tsvector",
        .tsquery => "tsquery",
        .aclitem => "aclitem",
        .pg_internal_char => "\"char\"",
        .void => "void",
        .macaddr8 => "macaddr8",
        .lseg => "lseg",
        .line => "line",
        .path => "path",
        .polygon => "polygon",
        .circle => "circle",
        .int4multirange => "int4multirange",
        .int8multirange => "int8multirange",
        .nummultirange => "nummultirange",
        .datemultirange => "datemultirange",
        .tsmultirange => "tsmultirange",
        .tstzmultirange => "tstzmultirange",
        .record => "record",
        .enum_value => "anyenum",
        .refcursor => "refcursor",
        .pg_snapshot => "pg_snapshot",
        .txid_snapshot => "txid_snapshot",
        else => if (userRangeIndex(data_type) != null) (if (userMultirangeData(data_type)) "anymultirange" else "anyrange") else "",
    };
}

/// pg_type.typinput (input function name).
pub fn typeInputName(data_type: DataType) []const u8 {
    return switch (data_type) {
        .integer => "int8in",
        .integer32 => "int4in",
        .smallint => "int2in",
        .boolean => "boolin",
        .text => "textin",
        .numeric, .mysql_bigint_unsigned => "numeric_in",
        .real => "float4in",
        .double => "float8in",
        .name => "namein",
        .oid => "oidin",
        .xid => "xidin",
        .tid => "tidin",
        .date => "date_in",
        .timestamp => "timestamp_in",
        .timestamptz => "timestamptz_in",
        .interval => "interval_in",
        .json => "json_in",
        .jsonb => "jsonb_in",
        .varchar => "varcharin",
        .bpchar => "bpcharin",
        .uuid => "uuid_in",
        .bytea => "byteain",
        .time => "time_in",
        .timetz => "timetz_in",
        .bit => "bit_in",
        .varbit => "varbit_in",
        .money => "cash_in",
        .pg_lsn => "pg_lsn_in",
        .xid8 => "xid8in",
        .int4range, .int8range, .numrange, .daterange, .tsrange, .tstzrange => "range_in",
        .inet => "inet_in",
        .cidr => "cidr_in",
        .macaddr => "macaddr_in",
        .point => "point_in",
        .box => "box_in",
        .xml => "xml_in",
        .jsonpath => "jsonpath_in",
        .regtype => "regtypein",
        .regproc => "regprocin",
        .tsvector => "tsvectorin",
        .tsquery => "tsqueryin",
        .aclitem => "aclitemin",
        .pg_internal_char => "charin",
        .void => "void_in",
        .macaddr8 => "macaddr8_in",
        .lseg => "lseg_in",
        .line => "line_in",
        .path => "path_in",
        .polygon => "poly_in",
        .circle => "circle_in",
        .int4multirange, .int8multirange, .nummultirange, .datemultirange, .tsmultirange, .tstzmultirange => "multirange_in",
        .record => "record_in",
        .enum_value => "enum_in",
        .refcursor => "textin",
        .pg_snapshot => "pg_snapshot_in",
        .txid_snapshot => "txid_snapshot_in",
        else => if (userRangeIndex(data_type) != null) (if (userMultirangeData(data_type)) "multirange_in" else "range_in") else "array_in",
    };
}

/// regtype input: type names and aliases, optionally pg_catalog-qualified
/// or quoted, any typmod suffix ignored. null when unknown.
pub fn typeByName(input: []const u8) ?DataType {
    var trimmed = input;
    while (trimmed.len != 0 and (trimmed[trimmed.len - 1] == ' ' or trimmed[trimmed.len - 1] == '\t')) trimmed = trimmed[0 .. trimmed.len - 1];
    // `element[]` (any number of bracket pairs: arrays have no dimension type).
    if (trimmed.len > 2 and trimmed[trimmed.len - 1] == ']') {
        var end = trimmed.len;
        while (end > 0 and trimmed[end - 1] == ']') {
            var open = end - 1;
            while (open > 0 and trimmed[open - 1] != '[') open -= 1;
            if (open == 0) return null;
            for (trimmed[open .. end - 1]) |byte| if (!digit(byte)) return null;
            end = open - 1;
            while (end > 0 and trimmed[end - 1] == ' ') end -= 1;
        }
        const element = scalarByName(trimmed[0..end]) orelse return null;
        return arrayData(element);
    }
    return scalarByName(trimmed);
}

/// An already decoded PostgreSQL catalog identifier. Qualified lookups use
/// pg_type names, including `_int2`, without SQL aliases such as `smallint`.
pub fn typeByCatalogName(name: []const u8) ?DataType {
    const array = name.len > 0 and name[0] == '_';
    const base = if (array) name[1..] else name;
    inline for (@typeInfo(DataType).@"enum".field_names) |field| {
        const data_type = @field(DataType, field);
        if (data_type != .mysql_bigint_unsigned and data_type != .enum_value and !userRangeValue(data_type) and !userBaseValue(data_type) and same(base, typeInfo(data_type).name)) {
            return if (array) arrayData(data_type) else data_type;
        }
    }
    return null;
}

fn scalarByName(input: []const u8) ?DataType {
    var text = input;
    while (text.len != 0 and (text[0] == ' ' or text[0] == '\t')) text = text[1..];
    while (text.len != 0 and (text[text.len - 1] == ' ' or text[text.len - 1] == '\t')) text = text[0 .. text.len - 1];
    const catalog_qualified = text.len > 11 and keyword(text[0..11], "pg_catalog.");
    if (catalog_qualified) text = text[11..];
    var buffer: [40]u8 = undefined;
    var length: usize = 0;
    var quoted = false;
    if (text.len >= 2 and text[0] == '"' and text[text.len - 1] == '"') {
        quoted = true;
        text = text[1 .. text.len - 1];
    }
    if ((quoted and same(text, "char")) or (catalog_qualified and !quoted and keyword(text, "char"))) return .pg_internal_char;
    for (text) |byte| {
        if (byte == '(' and !quoted) break;
        if (length == buffer.len) return null;
        buffer[length] = if (quoted) byte else lower(byte);
        length += 1;
    }
    while (length != 0 and buffer[length - 1] == ' ') length -= 1;
    const name = buffer[0..length];
    const aliases = [_]struct { name: []const u8, data_type: DataType }{
        .{ .name = "integer", .data_type = .integer32 },     .{ .name = "int", .data_type = .integer32 },
        .{ .name = "bigint", .data_type = .integer },        .{ .name = "smallint", .data_type = .smallint },
        .{ .name = "boolean", .data_type = .boolean },       .{ .name = "real", .data_type = .real },
        .{ .name = "double precision", .data_type = .double }, .{ .name = "decimal", .data_type = .numeric },
        .{ .name = "timestamp without time zone", .data_type = .timestamp }, .{ .name = "timestamp with time zone", .data_type = .timestamptz },
        .{ .name = "character varying", .data_type = .varchar }, .{ .name = "char varying", .data_type = .varchar },
        .{ .name = "character", .data_type = .bpchar },      .{ .name = "char", .data_type = .bpchar },
        .{ .name = "time without time zone", .data_type = .time }, .{ .name = "time with time zone", .data_type = .timetz },
        .{ .name = "bit varying", .data_type = .varbit },
    };
    for (aliases) |alias| if (same(name, alias.name)) return alias.data_type;
    inline for (@typeInfo(DataType).@"enum".field_names) |field| {
        const data_type = @field(DataType, field);
        // anyenum is a pseudo-type, not a cast target (domains lane).
        if (comptime (data_type == .enum_value or userRangeValue(data_type) or userBaseValue(data_type))) continue;
        if (same(name, typeInfo(data_type).name)) return data_type;
        // `_element`: the array type's typname.
        if (name.len > 1 and name[0] == '_' and same(name[1..], typeInfo(data_type).name)) return arrayData(data_type);
    }
    return null;
}

/// regtypeout: the SQL name of a type OID ("-" for 0), including the
/// pseudo/catalog types an expression can report without a DataType.
pub fn regtypeName(oid: u32) ?[]const u8 {
    switch (oid) {
        0 => return "-",
        705 => return "unknown",
        2205 => return "regclass",
        catalog_anyarray_oid => return "anyarray",
        record_oid => return "record",
        record_array_oid => return "record[]",
        4089 => return "regnamespace",
        2202 => return "regprocedure",
        4096 => return "regrole",
        2203 => return "regoper",
        2204 => return "regoperator",
        4191 => return "regcollation",
        3734 => return "regconfig",
        3769 => return "regdictionary",
        2208 => return "regoper[]",
        2209 => return "regoperator[]",
        4192 => return "regcollation[]",
        3735 => return "regconfig[]",
        3770 => return "regdictionary[]",
        // Catalog-only types (B11 wave 6, catalog lane).
        22 => return "int2vector",
        27 => return "tid",
        29 => return "cid",
        30 => return "oidvector",
        194 => return "pg_node_tree",
        1006 => return "int2vector[]",
        1010 => return "tid[]",
        1012 => return "cid[]",
        1013 => return "oidvector[]",
        2210 => return "regclass[]",
        4090 => return "regnamespace[]",
        2207 => return "regprocedure[]",
        4097 => return "regrole[]",
        // Pseudo-types of routine results.
        2278 => return "void",
        2279 => return "trigger",
        3838 => return "event_trigger",
        else => {},
    }
    const data_type = typeFromOid(oid) orelse return switch (oid) {
        // Pseudo-types of routine and aggregate signatures (round 2).
        2275 => "cstring",
        2276 => "\"any\"",
        2281 => "internal",
        2283 => "anyelement",
        2776 => "anynonarray",
        3500 => "anyenum",
        3831 => "anyrange",
        4537 => "anymultirange",
        4538 => "anycompatiblemultirange",
        5077 => "anycompatible",
        5078 => "anycompatiblearray",
        5079 => "anycompatiblenonarray",
        5080 => "anycompatiblerange",
        else => null,
    };
    return sqlTypeName(data_type);
}

/// regtypein: a numeric OID, "-" (0) or a type name (42704 when unknown).
pub fn regtypeInput(input: []const u8) error{ UndefinedObject, NumericValueOutOfRange }!u32 {
    if (input.len != 0 and input.len <= 10) {
        var value: u64 = 0;
        for (input) |byte| {
            if (!digit(byte)) break;
            value = value * 10 + (byte - '0');
        } else {
            if (value > 0xffffffff) return error.NumericValueOutOfRange;
            return @intCast(value);
        }
    }
    if (input.len == 1 and input[0] == '-') return 0;
    // pg_catalog's types qualified (psql's 'pg_catalog.trigger'::regtype).
    const qualifier = "pg_catalog.";
    if (input.len > qualifier.len and std.ascii.eqlIgnoreCase(input[0..qualifier.len], qualifier)) {
        const rest = input[qualifier.len..];
        if (std.mem.indexOfScalar(u8, rest, '.') == null and rest[0] != '"') return regtypeInput(rest);
    }
    if (keyword(input, "unknown")) return 705;
    if (keyword(input, "regclass")) return 2205;
    if (keyword(input, "anyarray")) return catalog_anyarray_oid;
    if (keyword(input, "regnamespace")) return 4089;
    if (keyword(input, "regprocedure")) return 2202;
    if (keyword(input, "regrole")) return 4096;
    if (keyword(input, "regoper")) return 2203;
    if (keyword(input, "regoperator")) return 2204;
    if (keyword(input, "regcollation")) return 4191;
    if (keyword(input, "regconfig")) return 3734;
    if (keyword(input, "regdictionary")) return 3769;
    if (keyword(input, "void")) return 2278;
    if (keyword(input, "trigger")) return 2279;
    if (keyword(input, "event_trigger")) return 3838;
    const data_type = typeByName(input) orelse return error.UndefinedObject;
    return typeOid(data_type);
}

pub fn typeFromOid(oid: u32) ?DataType {
    inline for (@typeInfo(DataType).@"enum".field_names) |field| {
        if (!userRangeValue(@field(DataType, field)) and typeInfo(@field(DataType, field)).oid == oid) return @field(DataType, field);
    }
    inline for (@typeInfo(DataType).@"enum".field_names) |field| {
        if (oid != 0 and baseInfo(@field(DataType, field)).array == oid) return arrayData(@field(DataType, field));
    }
    return null;
}

/// How a column gets a value it is not assigned (design §4.11).
pub const DefaultKind = enum(u8) { none = 0, default = 1, identity_always = 2, identity_by_default = 3, generated = 4, mysql_auto_increment = 5 };

/// Statement kind of a completed (or described) statement.
pub const CommandTag = enum { none, select, insert, update, delete, create_table, drop_table, begin, commit, rollback, savepoint, release, set, show, reset, create_sequence, drop_sequence, copy, truncate, alter_table, alter_sequence, create_schema, drop_schema, create_index, drop_index, create_view, drop_view, create_materialized_view, drop_materialized_view, refresh_materialized_view, merge, set_constraints, create_table_as, lock_table, declare_cursor, fetch, move, close_cursor, prepare, deallocate, listen, notify, unlisten, create_function, drop_function, create_procedure, drop_procedure, call, do_block, create_trigger, drop_trigger, create_rule, drop_rule, alter_rule,
    // Catalog objects (B11 wave 3).
    create_role, alter_role, drop_role, grant, revoke, grant_role, revoke_role, create_policy, alter_policy, drop_policy, comment,
    alter_default_privileges,
    create_foreign_data_wrapper, drop_foreign_data_wrapper, create_tablespace, drop_tablespace, create_server, drop_server, create_publication, drop_publication, create_extension, explain, create_domain, drop_domain, vacuum, analyze, create_type, drop_type, create_statistics, alter_statistics, drop_statistics, alter_schema, alter_large_object,
    prepare_transaction, commit_prepared, rollback_prepared, alter_function, alter_procedure,
    // B11 wave 5 (composite lane).
    create_cast, drop_cast,
    // B11 wave 6 (collations lane).
    create_collation, alter_collation, drop_collation,
    // B11 wave 6 (privileges lane): ALTER VIEW / MATERIALIZED VIEW OWNER TO,
    // DROP OWNED, REASSIGN OWNED.
    alter_view, alter_materialized_view, drop_owned, reassign_owned,
    // B11 wave 6 (records lane).
    alter_type,
    // B11 wave 6 (domains lane).
    alter_domain,
    // B12 wave 7 (wire lane): DISCARD ALL / TEMP / PLANS / SEQUENCES.
    discard_all, discard_temp, discard_plans, discard_sequences,
    // B12 wave 7 (ddl-compat lane): REINDEX, CLUSTER, CHECKPOINT.
    reindex, cluster, checkpoint,
    // B11 wave 7 (functions lane).
    drop_extension,
    // DDL-objects lane.
    create_operator_family, alter_operator_family, drop_operator_family, create_operator_class, alter_operator_class, drop_operator_class, create_text_search_parser, alter_text_search_parser, drop_text_search_parser, create_text_search_template, alter_text_search_template, drop_text_search_template, create_text_search_dictionary, alter_text_search_dictionary, drop_text_search_dictionary, create_text_search_configuration, alter_text_search_configuration, drop_text_search_configuration, create_conversion, alter_conversion, drop_conversion, create_language, alter_language, drop_language,
    // Event triggers.
    create_event_trigger, alter_event_trigger, drop_event_trigger,
    // Round 2 (routines lane).
    alter_trigger, create_aggregate, drop_aggregate, alter_aggregate, create_operator, drop_operator, alter_operator,
    // Round 5 (errors lane): DROP DATABASE outside a cluster.
    drop_database, drop_access_method, create_access_method, alter_database,
    // Round 6 (catalog lane).
    alter_foreign_data_wrapper, alter_server, alter_publication, create_user_mapping, alter_user_mapping, drop_user_mapping,
    create_subscription, alter_subscription, drop_subscription, create_transform, drop_transform,
    // Round 11 (deps lane).
    drop_foreign_table,
    // Round 15 (security lane).
    load,
    // Round 21 (values lane).
    create_foreign_table,
    // Round 22 (limits lane).
    alter_foreign_table };

pub fn lower(byte: u8) u8 {
    return if (byte >= 'A' and byte <= 'Z') byte + ('a' - 'A') else byte;
}

pub fn letter(byte: u8) bool {
    return (byte >= 'a' and byte <= 'z') or (byte >= 'A' and byte <= 'Z') or byte == '_';
}

pub fn digit(byte: u8) bool {
    return byte >= '0' and byte <= '9';
}

pub fn same(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| if (left != right) return false;
    return true;
}

/// The names of a comptime list (`.name`) with their `field`, compared only
/// with those of the same length: a list walk costs every statement that
/// calls a function more with each function added.
pub fn NameMap(comptime V: type, comptime field: []const u8, comptime list: anytype) type {
    @setEvalBranchQuota(4_000_000);
    const longest = blk: {
        var length: usize = 0;
        for (list) |entry| length = @max(length, entry.name.len);
        break :blk length;
    };
    const Pair = struct { name: []const u8, value: V };
    const Built = struct { pairs: [list.len]Pair, starts: [longest + 2]u16 };
    const built = blk: {
        var out: Built = undefined;
        var used: usize = 0;
        for (0..longest + 1) |length| {
            out.starts[length] = used;
            for (list) |entry| if (entry.name.len == length) {
                out.pairs[used] = .{ .name = entry.name, .value = @field(entry, field) };
                used += 1;
            };
        }
        out.starts[longest + 1] = used;
        break :blk out;
    };
    return struct {
        pub fn get(name: []const u8) ?V {
            if (name.len > longest) return null;
            for (built.pairs[built.starts[name.len]..built.starts[name.len + 1]]) |*pair| if (same(name, pair.name)) return pair.value;
            return null;
        }
    };
}

pub fn keyword(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| if (lower(left) != lower(right)) return false;
    return true;
}

pub fn bytesOrder(a: []const u8, b: []const u8) i8 {
    const count = @min(a.len, b.len);
    for (0..count) |index| {
        if (a[index] < b[index]) return -1;
        if (a[index] > b[index]) return 1;
    }
    return if (a.len < b.len) -1 else if (a.len > b.len) 1 else 0;
}

/// Caller-owned bytes for values that outgrow a cell during query execution.
/// References into this region remain valid until its owning scope resets it.
pub const ValueBytes = struct {
    bytes: []u8 = &.{},
    used: usize = 0,

    pub fn available(self: *const ValueBytes) []u8 {
        return self.bytes[self.used..];
    }

    pub fn copy(self: *ValueBytes, value: []const u8) Error![]const u8 {
        if (value.len > self.bytes.len - self.used) return error.WorkspaceCapacity;
        const out = self.available()[0..value.len];
        @memcpy(out, value);
        self.used += out.len;
        return out;
    }

    /// Half of what is left, held for a text whose writer evaluates values
    /// of its own (deparsing a literal): those go above it. `settle` keeps
    /// what was written and gives back the rest.
    pub fn hold(self: *ValueBytes) []u8 {
        const room = self.available();
        const held = room[0 .. room.len - room.len / 2];
        self.used += held.len;
        return held;
    }

    pub fn settle(self: *ValueBytes, held: []const u8, written: usize) void {
        self.used = @intFromPtr(held.ptr) - @intFromPtr(self.bytes.ptr) + written;
    }
};

/// Budget for an ordered snapshot of the catalog's large-object ACLs.
/// A grant can split into two entries, names can double their quote bytes,
/// and array_out may escape the ACL item again. Include sort keys and the
/// owner default arrays. Other operators share this ordinary byte workspace.
pub fn catalogValueBytes(comptime config: Config) usize {
    const escaped_item = 8 * @as(usize, @min(config.name_bytes, pg_name_bytes - 1)) + 24;
    return (config.catalog_objects + 1) * (8 * escaped_item + 64);
}

pub fn Values(comptime config: Config) type {
    return struct {
        pub const Name = struct {
            bytes: [config.name_bytes]u8 = @splat(0),
            len: usize = 0,

            pub fn slice(self: *const Name) []const u8 {
                return self.bytes[0..self.len];
            }
        };

        pub const Text = struct {
            pub const inline_capacity = config.text_bytes;
            bytes: [config.text_bytes]u8 = @splat(0),
            len: usize = 0,

            /// Large read-only payloads use the initial bytes for a pointer.
            /// The length carries the discriminator, preserving the cell size.
            pub fn indirect(self: *const Text) bool {
                return self.len > config.text_bytes;
            }

            pub fn slice(self: *const Text) []const u8 {
                if (comptime config.text_bytes >= @sizeOf(usize)) {
                    if (self.indirect()) {
                        const address = std.mem.readInt(usize, self.bytes[0..@sizeOf(usize)], .little);
                        const ptr: [*]const u8 = @ptrFromInt(address);
                        return ptr[0..self.len];
                    }
                }
                return self.bytes[0..self.len];
            }

            /// Small payloads remain self-contained. A large payload's
            /// owner must keep the bytes stable for the lifetime of the cell.
            pub fn fromValueBytes(value: []const u8) Text {
                var out: Text = .{ .len = value.len };
                if (value.len <= config.text_bytes) {
                    @memcpy(out.bytes[0..value.len], value);
                } else if (comptime config.text_bytes >= @sizeOf(usize)) {
                    std.mem.writeInt(usize, out.bytes[0..@sizeOf(usize)], @intFromPtr(value.ptr), .little);
                } else unreachable;
                return out;
            }
        };

        pub fn largeBytes(value: *const Cell) ?[]const u8 {
            return switch (value.*) {
                // xml: wide SQL/XML results (B11 wave 5 xml lane).
                .text, .array, .bpchar, .xml => |*text| if (text.indirect()) text.slice() else null,
                else => null,
            };
        }

        /// The bytes of any out-of-line (indirect) text-like value: the
        /// value heap, statement scratch or a result's value bytes hold them.
        pub fn outOfLine(value: *const Cell) ?[]const u8 {
            switch (value.*) {
                // Long numerics keep their coefficient limbs out of line.
                .numeric => |*number| if (number.long) return number.longBytes(),
                inline else => |*payload| if (@TypeOf(payload.*) == Text) {
                    if (payload.indirect()) return payload.slice();
                },
            }
            return null;
        }

        /// Bytes of an out-of-line Text up to the end of its packed mark.
        pub const packed_mark_end: usize = @sizeOf(usize) + 2;

        /// A compressed value on its way to or from the change log
        /// (compression_store.sig): its cell says so beside the pointer,
        /// with the zero bytes that fill the value up. Stored cells carry
        /// no mark; the value heap's block has it.
        pub fn markPacked(cell: *Cell, padding: usize) void {
            if (comptime config.text_bytes < packed_mark_end) return;
            switch (cell.*) {
                .text, .jsonb, .bpchar, .bytea, .xml => |*text| std.mem.writeInt(u16, text.bytes[@sizeOf(usize)..packed_mark_end], @intCast(padding + 1), .little),
                else => {},
            }
        }

        /// The padding a cell's packed mark gives; null: not marked.
        pub fn packedMark(cell: *const Cell) ?usize {
            if (comptime config.text_bytes < packed_mark_end) return null;
            switch (cell.*) {
                .text, .jsonb, .bpchar, .bytea, .xml => |*text| {
                    if (!text.indirect()) return null;
                    const mark = std.mem.readInt(u16, text.bytes[@sizeOf(usize)..packed_mark_end], .little);
                    return if (mark == 0) null else mark - 1;
                },
                else => return null,
            }
        }

        /// `value` with its payload bytes at `bytes` (same kind and length).
        pub fn relocated(value: *const Cell, bytes: []const u8) Cell {
            var out = value.*;
            switch (out) {
                .numeric => |*number| number.* = number.relocated(bytes),
                inline else => |*payload| if (@TypeOf(payload.*) == Text) {
                    payload.* = Text.fromValueBytes(bytes);
                },
            }
            return out;
        }

        /// Slides the out-of-line values of `groups` that lie in `values` at
        /// or above `low` down to `low`, in address order, and leaves
        /// `values.used` at their end: whatever else was above `low` is
        /// free. Values that share or overlap bytes keep sharing them.
        pub fn settle(values: *ValueBytes, low: usize, limit: usize, groups: []const []Cell) Error!void {
            var end = low;
            if (values.bytes.len != 0) {
                const base = @intFromPtr(values.bytes.ptr);
                const last = base + limit;
                var from = base + low;
                while (true) {
                    // The next value, and every one that overlaps its bytes.
                    var start = last;
                    for (groups) |cells| for (cells) |*cell| if (outOfLine(cell)) |bytes| {
                        const at = @intFromPtr(bytes.ptr);
                        if (at >= from and at < start) start = at;
                    };
                    if (start == last) break;
                    var stop = start;
                    var grew = true;
                    while (grew) {
                        grew = false;
                        for (groups) |cells| for (cells) |*cell| if (outOfLine(cell)) |bytes| {
                            const at = @intFromPtr(bytes.ptr);
                            if (at < start or (at >= stop and at != start) or at + bytes.len <= stop) continue;
                            stop = at + bytes.len;
                            grew = true;
                        };
                    }
                    const length = stop - start;
                    if (length > values.bytes.len - end) return error.WorkspaceCapacity;
                    const to = values.bytes.ptr + end;
                    const source: [*]const u8 = @ptrFromInt(start);
                    if (@intFromPtr(to) != start) {
                        std.mem.copyForwards(u8, to[0..length], source[0..length]);
                        for (groups) |cells| for (cells) |*cell| if (outOfLineAt(cell)) |span| {
                            if (span.at < start or span.at >= stop) continue;
                            cell.* = relocated(cell, (to + (span.at - start))[0..span.len]);
                        };
                    }
                    end += length;
                    from = stop;
                }
            }
            values.used = end;
        }

        /// Where an out-of-line value's bytes are.
        fn outOfLineAt(value: *const Cell) ?struct { at: usize, len: usize } {
            const bytes = outOfLine(value) orelse return null;
            return .{ .at = @intFromPtr(bytes.ptr), .len = bytes.len };
        }

        /// Kinds a table stores out of line (value tag 51 carries them;
        /// arrays and records keep their element-wise tags 21, 57 and 49,
        /// ranges and multiranges (round 18, types lane) 22 and 40).
        pub fn storableOutOfLine(value: *const Cell) bool {
            return switch (value.*) {
                .text, .jsonb, .bpchar, .bytea, .xml, .array, .record, .numeric, .tsvector, .tsquery, .geo, .range, .multirange => true,
                else => false,
            };
        }

        pub fn largeCell(value: *const Cell, bytes: []const u8) Cell {
            const text = Text.fromValueBytes(bytes);
            return switch (value.*) {
                .text => .{ .text = text },
                .array => .{ .array = text },
                .bpchar => .{ .bpchar = text },
                .xml => .{ .xml = text },
                else => unreachable,
            };
        }

        /// BIT and BIT VARYING values (bit_string.sig).
        pub const BitString = bit_string.Bits(config.text_bytes);

        /// smallint/int4/int8/oid are `integer`; text/name/json are `text`;
        /// `jsonb` holds the canonical binary (jsonb.sig) in a Text.
        /// varchar is `text`; `bpchar` (CHAR(n)) holds its padded bytes and
        /// compares/hashes without trailing spaces.
        pub const CellTag = enum { null_value, integer, boolean, text, float4, float8, numeric, date, timestamp, timestamptz, interval, jsonb, bpchar, uuid, bytea, time, timetz, bits, money, pg_lsn, xid8, array, range, inet, macaddr, point, box, xml, regtype, tsvector, tsquery, pg_internal_char, regproc,
            // B11 wave-4 types-ext.
            macaddr8, geo, multirange,
            // B11 wave 5 (composite lane): record.sig layout.
            record,
            // B11 wave 6 (domains lane): enum values.
            enum_value,
            // ctid (tid.c): block << 16 | line pointer.
            tid };

        pub const Cell = union(CellTag) {
            null_value: void,
            integer: i64,
            boolean: bool,
            text: Text,
            float4: f32,
            float8: f64,
            numeric: numeric.Numeric,
            date: i32,
            timestamp: i64,
            timestamptz: i64,
            interval: temporal.Interval,
            jsonb: Text,
            bpchar: Text,
            uuid: uuid.Uuid,
            /// BYTEA raw bytes (not text).
            bytea: Text,
            /// TIME: microseconds since midnight (0 through 24:00:00).
            time: i64,
            timetz: time_of_day.TimeTz,
            /// BIT and BIT VARYING.
            bits: BitString,
            /// MONEY: cents (money.sig).
            money: i64,
            /// pg_lsn: a 64-bit WAL position (catalog_ids.sig).
            pg_lsn: u64,
            /// xid8: a 64-bit full transaction id (catalog_ids.sig).
            xid8: u64,
            /// Arrays of every element type (array.sig layout).
            array: Text,
            /// Built-in ranges (range.sig layout).
            range: Text,
            /// inet and cidr (network.sig; `cidr` marks a cidr value).
            inet: network.Inet,
            macaddr: network.Mac,
            point: geometric.Point,
            box: geometric.Box,
            /// XML: the stored (validated) text.
            xml: Text,
            /// regtype (pg_typeof): a type OID that prints as the type name.
            regtype: u32,
            /// tsvector / tsquery: their canonical output text
            /// (text_search.sig).
            tsvector: Text,
            tsquery: Text,
            pg_internal_char: u8,
            regproc: u32,
            /// macaddr8: eight bytes (network.sig).
            macaddr8: network.Mac8,
            /// lseg, line, path, polygon and circle (geometry.sig layout).
            geo: Text,
            /// Built-in multiranges (multirange.sig layout).
            multirange: Text,
            /// Composite (row) values (record.sig layout).
            record: Text,
            /// Enum values: type and label sort key (domains lane).
            enum_value: EnumValue,
            /// tid: the block number in the high 32 bits, the line pointer
            /// (OffsetNumber) in the low 16: orders as tid's comparisons.
            tid: u64,
        };

        /// Range values of these cells (range.sig).
        pub const Ranges = range_module.Ranges(@This());

        /// Array values of these cells (array.sig).
        pub const Arrays = array_module.Arrays(@This());

        /// Multirange values of these cells (multirange.sig).
        pub const Multiranges = @import("multirange.sig").Multiranges(@This());

        /// Composite values of these cells (record.sig).
        /// Every element of an array of records has no record or record[]
        /// field (records lane).
        fn flatElements(bytes: []const u8) Error!void {
            var reader = Arrays.Reader.init(bytes);
            var element: Cell = undefined;
            while (reader.next(&element)) {
                if (element != .record) continue;
                var fields = Records.Reader.init(element.record.slice());
                var item: Records.Field = .{};
                while (fields.next(&item)) {
                    if (item.data_type == .record or elementData(item.data_type) == .record) return error.UnsupportedStatement;
                }
            }
        }

        pub const Records = @import("record.sig").Records(@This());
        /// Nesting of record values (records lane).
        pub const record_depth = config.record_depth;

        pub const Row = struct {
            cells: [config.columns]Cell = @splat(.null_value),
        };

        pub const Column = struct {
            name: Name = .{},
            data_type: DataType = .integer,
            /// PostgreSQL atttypmod: NUMERIC(p,s) ((p << 16) | s) + 4,
            /// TIMESTAMP[TZ](p) p, VARCHAR(n)/CHAR(n) n + 4; -1 when absent.
            typmod: i32 = -1,
            not_null: bool = false,
            primary_key: bool = false,
            /// DEFAULT, identity (owned sequence) or GENERATED ... STORED.
            default_kind: DefaultKind = .none,
            /// Catalog identity for a DEFAULT or generation expression.
            default_oid: u32 = 0,
            /// Source text of the DEFAULT or generation expression.
            expression: Text = .{},
            /// GENERATED ALWAYS AS (expr) VIRTUAL (default_kind generated):
            /// catalogs report 'v'. The immutable expression is evaluated
            /// when a row is written, so reads equal evaluation on read.
            virtual: bool = false,
            /// Definition format 8 (ddl-alter, wave 5): the column's
            /// pg_collation OID (0: its type's default), the name of its NOT
            /// NULL constraint when not `<table>_<column>_not_null` as the
            /// current names spell it, and a domain type OID (0: none).
            collation: u32 = 0,
            not_null_name: Name = .{},
            domain: u32 = 0,
            /// Inheritance (definition format 11): the column exists only
            /// because a parent has it (pg_attribute.attislocal false).
            /// attinhcount is derived from the current parents.
            inherited: bool = false,
            /// NOT NULL ... NO INHERIT (pg_constraint.connoinherit).
            not_null_no_inherit: bool = false,
            /// conislocal / convalidated of the NOT NULL constraint, packed
            /// into one byte (the column keeps its 128-byte size).
            not_null_state: NotNullState = .{},

            /// A user base type column's atttypmod, which its type's
            /// typmod_in made (`widget(42,13)`): `typmod` holds the type's
            /// OID, and the type has no collation, so `collation` keeps the
            /// modifier with this bit set (collation OIDs stay below it).
            const user_typmod_bit: u32 = 1 << 31;

            pub fn setUserTypmod(self: *Column, modifier: i32) void {
                self.collation = if (modifier < 0) 0 else user_typmod_bit | @as(u32, @intCast(modifier));
            }

            pub fn userTypmod(self: *const Column) i32 {
                return if (self.collation & user_typmod_bit != 0) @intCast(self.collation & ~user_typmod_bit) else -1;
            }

            /// The column's own collation (0: its type's default).
            pub fn collationOid(self: *const Column) u32 {
                return if (self.collation & user_typmod_bit != 0) 0 else self.collation;
            }
        };

        pub const NotNullState = packed struct(u8) {
            /// The NOT NULL constraint exists only because a parent's is
            /// inherited (pg_constraint.conislocal false; coninhcount is
            /// derived from the current parents).
            inherited_only: bool = false,
            /// NOT NULL ... NOT VALID (pg_constraint.convalidated false):
            /// new rows are checked, existing ones not yet.
            invalid: bool = false,
            /// The column's stored values may be compressed ones
            /// (compression_store.sig): a reference to it restores them.
            /// Derived from the table's settings, never logged.
            packs: bool = false,
            _: u5 = 0,
        };

        pub fn cellTag(data_type: DataType) CellTag {
            return switch (data_type) {
                .integer, .integer32, .smallint, .oid, .xid => .integer,
                .boolean => .boolean,
                .text, .name, .json, .varchar, .jsonpath, .aclitem, .refcursor, .pg_snapshot, .txid_snapshot => .text,
                .real => .float4,
                .double => .float8,
                .numeric, .mysql_bigint_unsigned => .numeric,
                .date => .date,
                .timestamp => .timestamp,
                .timestamptz => .timestamptz,
                .interval => .interval,
                .jsonb => .jsonb,
                .bpchar => .bpchar,
                .uuid => .uuid,
                .bytea => .bytea,
                .time => .time,
                .timetz => .timetz,
                .bit, .varbit => .bits,
                .money => .money,
                .pg_lsn => .pg_lsn,
                .xid8 => .xid8,
                .int4range, .int8range, .numrange, .daterange, .tsrange, .tstzrange => .range,
                .inet, .cidr => .inet,
                .macaddr => .macaddr,
                .point => .point,
                .box => .box,
                .xml => .xml,
                .regtype => .regtype,
                .regproc => .regproc,
                .tsvector => .tsvector,
                .tsquery => .tsquery,
                .pg_internal_char => .pg_internal_char,
                // void values are the empty text (void_out).
                .void => .text,
                .macaddr8 => .macaddr8,
                .lseg, .line, .path, .polygon, .circle => .geo,
                .int4multirange, .int8multirange, .nummultirange, .datemultirange, .tsmultirange, .tstzmultirange => .multirange,
                .record => .record,
                .enum_value => .enum_value,
                .ub_int4, .ub_int8 => .integer,
                .ub_text => .text,
                .ub_bool => .boolean,
                .tid => .tid,
                else => if (userRangeIndex(data_type) != null) (if (userMultirangeData(data_type)) CellTag.multirange else CellTag.range) else .array,
            };
        }

        /// NULL sorts first for ASC, last for DESC. Values have strict schema
        /// types (the binder inserts every implicit cast), so both sides carry
        /// the same tag; different tags order by tag.
        pub fn compare(left: *const Cell, right: *const Cell) i8 {
            if (left.* == .null_value) return if (right.* == .null_value) 0 else -1;
            if (right.* == .null_value) return 1;
            const lt = @intFromEnum(@as(CellTag, left.*));
            const rt = @intFromEnum(@as(CellTag, right.*));
            if (lt != rt) return if (lt < rt) -1 else 1;
            return switch (left.*) {
                .null_value => 0,
                .integer => |value| order(i64, value, right.integer),
                .boolean => |value| if (value == right.boolean) 0 else if (value) 1 else -1,
                .text => |*value| bytesOrder(value.slice(), right.text.slice()),
                .float4 => |value| floatOrder(f32, value, right.float4),
                .float8 => |value| floatOrder(f64, value, right.float8),
                .numeric => |*value| numeric.compareValues(value, &right.numeric),
                .date => |value| order(i32, value, right.date),
                .timestamp => |value| order(i64, value, right.timestamp),
                .timestamptz => |value| order(i64, value, right.timestamptz),
                .interval => |value| temporal.compareInterval(value, right.interval),
                .jsonb => |*value| J.compare(value.slice(), right.jsonb.slice()),
                .bpchar => |*value| bytesOrder(character.trimmed(value.slice()), character.trimmed(right.bpchar.slice())),
                .uuid => |*value| bytesOrder(value, &right.uuid),
                .bytea => |*value| bytesOrder(value.slice(), right.bytea.slice()),
                .time => |value| order(i64, value, right.time),
                .timetz => |value| time_of_day.compareTimeTz(value, right.timetz),
                .bits => |*value| BitString.compare(value, &right.bits),
                .money => |value| order(i64, value, right.money),
                .pg_lsn => |value| order(u64, value, right.pg_lsn),
                .tid => |value| order(u64, value, right.tid),
                .xid8 => |value| order(u64, value, right.xid8),
                .array => |*value| Arrays.compare(value.slice(), right.array.slice()),
                .range => |*value| Ranges.compare(value.slice(), right.range.slice()),
                .inet => |*value| network.compare(value, &right.inet),
                .macaddr => |*value| bytesOrder(value, &right.macaddr),
                .macaddr8 => |*value| bytesOrder(value, &right.macaddr8),
                // No ordering operators (42883); bytes keep internal equality.
                .geo => |*value| bytesOrder(value.slice(), right.geo.slice()),
                .multirange => |*value| Multiranges.compare(value.slice(), right.multirange.slice()),
                .record => |*value| Records.compare(value.slice(), right.record.slice()),
                // One enum type's labels order by their sort key.
                .enum_value => |label| if (label.type_oid != right.enum_value.type_oid) order(u32, label.type_oid, right.enum_value.type_oid) else order(u64, label.key, right.enum_value.key),
                .point => |value| geometric.comparePoints(value, right.point),
                .box => |value| geometric.compareBoxes(value, right.box),
                .xml => |*value| bytesOrder(value.slice(), right.xml.slice()),
                // regtype sorts with oid's operators (binary coercible).
                .regtype => |value| order(u32, value, right.regtype),
                .regproc => |value| order(u32, value, right.regproc),
                // tsvector_cmp and tsquery_cmp (B11 wave 7, U-30).
                .tsvector => |*value| text_search.compareVectors(value.slice(), right.tsvector.slice()),
                .tsquery => |*value| text_search.TextSearch(config.text_bytes, config.expr_depth).compareQueries(value.slice(), right.tsquery.slice()),
                .pg_internal_char => |value| order(u8, value, right.pg_internal_char),
            };
        }

        const J = jsonb.Jsonb(config.text_bytes, config.json_depth, config.numeric_digits);

        fn order(comptime T: type, a: T, b: T) i8 {
            return if (a < b) -1 else if (a > b) 1 else 0;
        }

        fn floatOrder(comptime T: type, a: T, b: T) i8 {
            const a_nan = a != a;
            const b_nan = b != b;
            if (a_nan or b_nan) return if (a_nan and b_nan) 0 else if (a_nan) 1 else -1;
            return order(T, a, b);
        }

        fn mix(code: *u64, bits_in: u64) void {
            var bits = bits_in;
            for (0..8) |_| {
                code.* = (code.* ^ @as(u8, @truncate(bits))) *% 1099511628211;
                bits >>= 8;
            }
        }

        /// Consistent with compare: equal values hash equally.
        fn wordHash(bits: u64, tag: u64) usize {
            var code = bits ^ (tag *% 0x9e3779b97f4a7c15);
            // Full 64-bit avalanche; unlike bytewise FNV this has no serial
            // dependency chain proportional to the fixed key's byte width.
            code ^= code >> 33;
            code *%= 0xff51afd7ed558ccd;
            code ^= code >> 33;
            code *%= 0xc4ceb9fe1a85ec53;
            code ^= code >> 33;
            return @truncate(code);
        }

        pub fn hash(value: *const Cell) usize {
            var code: u64 = 14695981039346656037;
            const tag: u64 = @intFromEnum(@as(CellTag, value.*));
            // Fixed-width keys do not need a serial byte-at-a-time FNV chain.
            // Include the type domain, then avalanche the normalized word below.
            // Variable/composite representations retain their canonical hashing.
            switch (value.*) {
                .integer => |integer| return wordHash(@bitCast(integer), tag),
                .pg_internal_char => |byte| return wordHash(byte, tag),
                .text, .bytea, .xml, .tsvector => |*text| {
                    mix(&code, tag);
                    for (text.slice()) |byte| code = (code ^ byte) *% 1099511628211;
                },
                // tsquery equality ignores operand weights and prefixes.
                .tsquery => |*text| {
                    mix(&code, tag);
                    var bytes: text_search.QueryKeyBytes = .{ .text = text.slice() };
                    while (bytes.next()) |byte| code = (code ^ byte) *% 1099511628211;
                },
                .boolean => |boolean| return wordHash(@intFromBool(boolean), tag),
                .float4 => |float| return wordHash(@bitCast(normalFloat(@floatCast(float))), tag),
                .float8 => |float| return wordHash(@bitCast(normalFloat(float)), tag),
                .numeric => |*number| {
                    mix(&code, tag);
                    for (numeric.numeric_hash(number)) |limb| mix(&code, limb);
                },
                .date => |days| return wordHash(@bitCast(@as(i64, days)), tag),
                .timestamp, .timestamptz, .time, .money => |us| return wordHash(@bitCast(us), tag),
                .pg_lsn, .xid8, .tid => |word| return wordHash(word, tag),
                .regtype, .regproc => |oid| return wordHash(oid, tag),
                .array => |*items| return wordHash(Arrays.hash(items.slice()), tag),
                .range => |*span| return wordHash(Ranges.hash(span.slice()), tag),
                // network_cmp ignores the cidr flag; so does the hash.
                .inet => |*address| {
                    mix(&code, tag);
                    mix(&code, (@as(u64, address.family) << 8) | address.bits);
                    for (address.address) |byte| code = (code ^ byte) *% 1099511628211;
                },
                .macaddr => |*bytes| {
                    mix(&code, tag);
                    for (bytes) |byte| code = (code ^ byte) *% 1099511628211;
                },
                .macaddr8 => |*bytes| {
                    mix(&code, tag);
                    for (bytes) |byte| code = (code ^ byte) *% 1099511628211;
                },
                .geo => |*bytes| {
                    mix(&code, tag);
                    for (bytes.slice()) |byte| code = (code ^ byte) *% 1099511628211;
                },
                .multirange => |*set| return wordHash(Multiranges.hash(set.slice()), tag),
                .record => |*fields| return wordHash(Records.hash(fields.slice()), tag),
                .enum_value => |label| return wordHash(label.key ^ (@as(u64, label.type_oid) *% 0x9e3779b97f4a7c15), tag),
                .point => |point| {
                    mix(&code, tag);
                    mix(&code, @bitCast(normalFloat(point.x)));
                    mix(&code, @bitCast(normalFloat(point.y)));
                },
                .box => |box| {
                    mix(&code, tag);
                    for ([_]f64{ box.high.x, box.high.y, box.low.x, box.low.y }) |coordinate| mix(&code, @bitCast(normalFloat(coordinate)));
                },
                .timetz => |time| {
                    mix(&code, tag);
                    mix(&code, @bitCast(time.us));
                    mix(&code, @as(u32, @bitCast(time.zone)));
                },
                .bits => |*bits| {
                    mix(&code, tag);
                    mix(&code, bits.len);
                    for (bits.slice()) |byte| code = (code ^ byte) *% 1099511628211;
                },
                .interval => |span| {
                    mix(&code, tag);
                    const total = temporal.intervalSpan(span);
                    mix(&code, @truncate(@as(u128, @bitCast(total))));
                    mix(&code, @truncate(@as(u128, @bitCast(total)) >> 64));
                },
                .jsonb => |*document| {
                    mix(&code, tag);
                    J.hash(document.slice(), 0, &code);
                },
                .bpchar => |*text| {
                    mix(&code, tag);
                    for (character.trimmed(text.slice())) |byte| code = (code ^ byte) *% 1099511628211;
                },
                .uuid => |*bytes| {
                    mix(&code, tag);
                    for (bytes) |byte| code = (code ^ byte) *% 1099511628211;
                },
                .null_value => unreachable,
            }
            // Mix low bits before the power-of-two table mask.
            code ^= code >> 33;
            code *%= 0xff51afd7ed558ccd;
            code ^= code >> 33;
            return @truncate(code);
        }

        fn normalFloat(value: f64) f64 {
            if (value != value) return @bitCast(@as(u64, 0x7ff8000000000000));
            return if (value == 0) 0 else value;
        }

        /// Stored-value checks: NOT NULL, exact type tag and integer ranges.
        pub fn validate(column: *const Column, value: *const Cell) Error!void {
            // Values outside the value heap's ownership own their bytes inline.
            if (largeBytes(value) != null) return error.TextCapacity;
            return validateValue(column, value);
        }

        /// validate() for a value that may be out of line (a table row the
        /// Database moves into its value heap before storing it).
        pub fn validateValue(column: *const Column, value: *const Cell) Error!void {
            if (outOfLine(value) != null and !storableOutOfLine(value)) return error.TextCapacity;
            if (value.* == .null_value) {
                if (column.not_null) return error.NotNullViolation;
                return;
            }
            if (@as(CellTag, value.*) != cellTag(column.data_type)) return error.TypeMismatch;
            if (value.* == .inet and value.inet.cidr != (column.data_type == .cidr)) return error.TypeMismatch;
            if (value.* == .range) {
                const subtype = typeOfData(Ranges.subtypeOf(value.range.slice()));
                if (rangeSubtype(typeOfData(column.data_type)) != subtype) return error.TypeMismatch;
                return;
            }
            if (value.* == .array) {
                // The element type and every element's own checks (CHAR(n),
                // VARCHAR(n) and BIT(n) lengths apply to elements).
                const element = elementData(column.data_type) orelse return error.TypeMismatch;
                if (Arrays.elementType(value.array.slice()) != element) return error.TypeMismatch;
                const member: Column = .{ .data_type = element, .typmod = column.typmod };
                // An element longer than a cell lies inside the array's own
                // bytes (an array out of line), so it is checked as stored.
                var reader = Arrays.Reader.init(value.array.slice());
                var cell: Cell = undefined;
                while (reader.next(&cell)) try validateValue(&member, &cell);
                return;
            }
            if (value.* == .record) {
                // A composite column (B11 wave 5): the value's type and
                // every field's own checks (CHAR(n), VARCHAR(n), BIT(n)).
                if (column.typmod > 0 and Records.typeOf(value.record.slice()) != recordTypeOid(column.typmod)) return error.TypeMismatch;
                var reader = Records.Reader.init(value.record.slice());
                var item: Records.Field = .{};
                while (reader.next(&item)) {
                    // An array of records inside a record holds flat records
                    // (records lane: what the change log carries; 0A000).
                    if (item.cell == .array and elementData(item.data_type) == .record) try flatElements(item.cell.array.slice());
                    const member: Column = .{ .data_type = item.data_type, .typmod = item.typmod };
                    try validateValue(&member, &item.cell);
                }
                return;
            }
            // A replayed compressed value was checked before it was stored.
            if (packedMark(value) != null) return;
            switch (column.data_type) {
                .mysql_bigint_unsigned => if (mysqlUnsignedValue(&value.numeric) == null) return error.IntegerOverflow,
                .varchar => {
                    try character.validateText(value.text.slice());
                    if (!character.fits(value.text.slice(), column.typmod)) return error.StringDataRightTruncation;
                },
                .bpchar => {
                    try character.validateBpchar(value.bpchar.slice());
                    if (!character.fitsBpchar(value.bpchar.slice(), column.typmod)) return error.StringDataRightTruncation;
                },
                .bit, .varbit => {
                    _ = try bit_string.coercedLength(value.bits.len, column.typmod, column.data_type == .bit, .implicit);
                },
                // A stored jsonpath is its own canonical text (B11).
                .jsonpath => if (!jsonpath_module.Engine(config).validStored(value.text.slice())) return error.InvalidTextRepresentation,
                else => {},
            }
            if (value.* == .integer) {
                const integer = value.integer;
                switch (column.data_type) {
                    .integer32 => if (integer < -2147483648 or integer > 2147483647) return error.IntegerOverflow,
                    .smallint => if (integer < -32768 or integer > 32767) return error.NumericValueOutOfRange,
                    .oid, .xid => if (integer < 0 or integer > 4294967295) return error.NumericValueOutOfRange,
                    else => {},
                }
            }
        }
    };
}

/// Query blocks a statement may be written in: twice Config.subqueries.
/// Config.subqueries bounds the plans a statement binds to; identical
/// uncorrelated subqueries share one plan, so more blocks can be written
/// than plans exist, and a parsed block is a fraction of a plan's size.
pub fn queryBlocks(comptime config: Config) usize {
    return 2 * config.subqueries;
}

/// A capacity a statement can meet (SQLSTATE 54000 / 54001). The place
/// that refuses records which one (the parser and the binder in the
/// parsed statement, Ast.Pool.limit; the executor in its workspace,
/// Work.limit) and the database words the refusal from it: what was
/// exceeded, by how much room, and which option raises it
/// (Database.limitFailure, docs/SQL_CAPACITY.md). `none`: not recorded;
/// the refusal is then worded from its error alone.
pub const Limit = enum(u8) {
    none,
    /// Config.expr_nodes: expression nodes of one statement (every
    /// operand, operator, list member and VALUES cell is one).
    expr_nodes,
    /// Config.expr_depth: nesting of expressions and of the parser.
    expr_depth,
    /// Twice Config.subqueries: query blocks as written.
    query_blocks,
    /// Config.subqueries: bound query blocks (plans).
    plans,
    /// Config.ctes: WITH queries of one statement.
    ctes,
    /// Config.relations: FROM items of one query block.
    relations,
    /// Config.columns: columns of a table, and every list sized like
    /// one (column lists of CREATE TABLE, INSERT, COPY and UPDATE, USING,
    /// index and constraint keys, CTE and view column names).
    columns,
    /// Config.projection_columns: output columns of one query block.
    projection_columns,
    /// Config.tables: tables, and lists of table names.
    tables,
    /// Config.table_constraints: constraints of one table.
    table_constraints,
    /// Config.table_indexes: secondary indexes of one table.
    table_indexes,
    /// Config.statement_parameters: declared parameters of PREPARE.
    statement_parameters,
    /// Config.predicates: leaf predicates of one WHERE.
    predicates,
    /// Config.windows: window definitions of a statement, and
    /// Config.block_windows: window functions of one query block.
    windows,
    /// 64 GROUP BY keys (fixed).
    group_keys,
    /// Grouping sets of one GROUP BY (fixed).
    grouping_sets,
    /// work_rows: cells of the query workspace (row values, group
    /// states, sort keys).
    work_cells,
    /// work_rows: references of the query workspace (row handles, join
    /// tuples, hash tables, sort orders).
    work_refs,
    /// result_rows: rows of one result.
    result_rows,
    /// work_rows: the rows a single-table query matched, all held until
    /// they are ordered and returned (Work.limit_count of them fit).
    matched_rows,
    /// The result's own region for values longer than text_bytes, which it
    /// keeps after the statement (Work.limit_count bytes; the server's
    /// --max-value-bytes sizes it).
    result_values,
    /// work_rows: something an operator names (Work.fit) fits the
    /// workspace in no form it can take.
    work_fit,
    /// work_rows: a correlated subquery that fits no memo read its tables
    /// whole for Work.limit_count outer rows.
    work_rescans,
    /// A list with no option of its own (Ast.Pool.limit_what names it,
    /// limit_max is its size).
    fixed,
    /// Config.window_keys / window_key_pool / block_window_keys: keys of
    /// one window, of a statement's windows, of one block's windows.
    window_keys,
    /// Config.list_keys: GROUP BY, ORDER BY, DISTINCT ON and WITH TIES
    /// keys of one query block.
    list_keys,
    /// Config.block_aggregates: aggregate calls of one query block.
    aggregates,
    /// Config.statement_lists: column-name and SET list entries of one
    /// statement together.
    statement_lists,
    /// Config.statement_targets: select-list entries and output columns
    /// of every query block of one statement together.
    statement_targets,
};

/// What a stage of the executor was holding when the query workspace
/// refused it room (Work.holding): the innermost stage's answer stands.
pub const Held = enum(u8) {
    none,
    /// The rows of one FROM item.
    rows,
    join,
    groups,
    order,
    /// The rows a query block returns.
    output,
    windows,
    set_operation,
    with_query,
    subquery,

    pub fn text(self: Held) []const u8 {
        return switch (self) {
            .none => "",
            .rows => " to hold the rows of a FROM item",
            .join => " to hold the rows of a join",
            .groups => " to hold the groups of a GROUP BY or DISTINCT",
            .order => " to sort its rows",
            .output => " to hold a query block's rows",
            .windows => " to hold the rows of a window",
            .set_operation => " to hold the rows of a set operation",
            .with_query => " to hold the rows of a WITH query",
            .subquery => " to hold the rows of a subquery",
        };
    }
};
