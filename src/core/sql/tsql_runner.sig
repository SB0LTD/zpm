//! Runs T-SQL batches (Layer 0, tsql lane): control flow, variables,
//! procedures, transactions and errors, one statement at a time.
//!
//! A batch is read from its text as it runs; no tree is kept. Each data
//! statement and each definition is translated (tsql_translate.sig,
//! tsql_ddl.sig) and run by the engine as PostgreSQL's SQL, conditions and
//! assigned values as small SELECTs.
//!
//! `next` returns after every event a wire layer has to tell its client. A
//! statement that has to wait for a lock returns error.WouldBlock with
//! everything kept: call `next` again when the connection is ready. So all
//! that outlives a call is in Runner; what only one call needs is in
//! Scratch, which every session of a thread can share.
//!
//! The caller owns both and the Buffers, none may move while a batch runs,
//! and the batch's text has to stay until `.finished`.
//!
//! The runner can also tell what a text would answer without running it: SET
//! FMTONLY ON does so for a session, `Request.preview` for one text. Each
//! SELECT then answers with its columns and no rows, both branches of an IF
//! and one pass of a WHILE are read, and nothing is written.
const std = @import("std");
const lexer = @import("tsql_lexer.sig");
const blocks_of = @import("tsql_blocks.sig");
const tsql_types = @import("tsql_types.sig");
const translate = @import("tsql_translate.sig");
const catalog = @import("tsql_catalog.sig");
const errors = @import("tsql_errors.sig");
const Lexer = lexer.Lexer;
const Token = lexer.Token;
const Spec = tsql_types.Spec;
const Out = translate.Out;

pub const Failure = errors.Failure;

pub const Options = struct {
    /// One translated statement (the engine takes 65536 bytes).
    text_bytes: usize = 65536,
    /// The procedures and dynamic statements being run.
    source_bytes: usize = 65536,
    /// Names and values of all variables.
    value_bytes: usize = 65536,
    /// One argument of an EXEC or a built-in procedure.
    argument_bytes: usize = 36864,
    /// A request has up to 2100 parameters.
    variables: usize = 2112,
    /// SQL Server's nesting limit is 32.
    frames: usize = 33,
    blocks: usize = 128,
    /// CATCH blocks inside one another.
    catches: usize = 8,
};

pub const Isolation = enum {
    read_committed,
    repeatable_read,
    serializable,

    pub fn begin(self: Isolation) []const u8 {
        return switch (self) {
            .read_committed => "BEGIN ISOLATION LEVEL READ COMMITTED",
            .repeatable_read => "BEGIN ISOLATION LEVEL REPEATABLE READ",
            .serializable => "BEGIN ISOLATION LEVEL SERIALIZABLE",
        };
    }
};

pub const Event = union(enum) {
    /// The result holds a result set's columns and first rows. Send them,
    /// then those of every `moreRows` that answers true.
    rows,
    /// A statement ended. `count` is null where SQL Server sends none (a
    /// definition, or SET NOCOUNT ON).
    done: struct { count: ?u64 },
    /// PRINT, or RAISERROR of a severity below 11 (TDS INFO).
    message: *const Failure,
    /// An error no TRY took (TDS ERROR).
    failure: *const Failure,
    /// What a procedure the batch itself called returned.
    return_status: i32,
    /// The statement that comes next answers with rows, and the client wants
    /// to know more of its columns (SET NO_BROWSETABLE ON, FOR BROWSE, a
    /// preview): its text as the engine reads it, between `open` and
    /// `close`. It runs with the next call of `next`.
    statement: Statement,
    /// EXEC sp_unprepare: set `known` to whether the wire layer had such a
    /// handle.
    unprepare: i64,
    /// The client's transaction began, or ended; true: it was rolled back.
    /// One that ends without this was rolled back by an error.
    transaction: bool,
    /// A long loop lets others run: call `next` again.
    paused,
    finished,
};

pub const Statement = struct {
    text: []const u8,
    /// The client asked for the tables and keys (browse mode).
    browse: bool,
    /// Nothing follows in the batch.
    last: bool,
};

/// Engine statements one `next` runs before it pauses.
const pause_after = 256;
const max_arguments = 256;
const max_outputs = 256;

pub fn Runner(comptime Store: type, comptime options: Options) type {
    return struct {
        const Self = @This();
        pub const Connection = Store.Connection;
        pub const Result = Connection.Result;
        const Raw = @FieldType(Store, "database");
        const Mode = @FieldType(Raw, "tsql_mode");

        /// What a running batch keeps its texts and values in. `start` takes
        /// them, and they are free again after `.finished` (an OUTPUT
        /// parameter's value is read before), so a wire layer can lend what
        /// it needs only between two batches.
        pub const Buffers = struct {
            text: *[options.text_bytes]u8,
            values: *[options.value_bytes]u8,
            sources: *[options.source_bytes]u8,
        };

        /// Buffers for a caller that has nothing to lend.
        pub const Memory = struct {
            text: [options.text_bytes]u8 = undefined,
            values: [options.value_bytes]u8 = undefined,
            sources: [options.source_bytes]u8 = undefined,

            pub fn buffers(self: *Memory) Buffers {
                return .{ .text = &self.text, .values = &self.values, .sources = &self.sources };
            }
        };

        /// How one text is run.
        pub const Request = struct {
            buffers: Buffers,
            /// A call's text: the SET options it changes come back after it.
            scoped: bool = false,
            /// Tell the columns of its answers, run nothing (always scoped).
            preview: bool = false,
            /// A preview up to the first statement that uses parameters:
            /// names nobody declared are written `$n` (`undeclaredName`).
            undeclared: bool = false,
        };

        pub const Translation = translate.Translator(Host);
        const Ddl = Translation.Ddl;

        /// What the translator asks of the session.
        pub const Host = struct {
            runner: *Self,
            conn: *Connection,

            fn raw(self: *const Host) *const Raw {
                return &self.conn.store.database;
            }

            pub fn variable(self: *Host, name: []const u8, out: *Out) translate.Error!void {
                const runner = self.runner;
                const index = runner.find(name) orelse blk: {
                    if (!runner.undeclared or runner.frame_count != 1) {
                        runner.missing.set(name);
                        return error.UndeclaredVariable;
                    }
                    const added = try runner.addVariable(0, name, .{}, std.math.maxInt(usize));
                    runner.undeclared_count += 1;
                    runner.variables[added].place = runner.undeclared_count;
                    break :blk added;
                };
                if (runner.variables[index].place != 0) return out.print(" ${d}", .{runner.variables[index].place});
                return runner.writeVariable(index, out);
            }

            pub fn variableSpec(self: *Host, name: []const u8) ?Spec {
                const index = self.runner.find(name) orelse return null;
                if (self.runner.variables[index].place != 0) return null;
                return self.runner.variables[index].spec;
            }

            pub fn system(self: *Host, name: []const u8, out: *Out) translate.Error!void {
                return self.runner.system(self, name, out);
            }

            pub fn table(self: *Host, schema: ?[]const u8, name: []const u8) ?usize {
                return self.raw().tsqlTable(self.conn.tx, schema, name);
            }

            pub fn tableName(self: *Host, index: usize) []const u8 {
                return self.raw().tsqlTableName(index);
            }

            pub fn tableSchema(self: *Host, index: usize) []const u8 {
                return self.raw().tsqlTableSchema(self.conn.tx, index);
            }

            pub fn column(self: *Host, index: usize, position: usize) ?Raw.TsqlColumn {
                return self.raw().tsqlColumn(self.conn.tx, index, position);
            }

            pub fn identityInsert(self: *Host, index: usize) bool {
                return self.runner.identity_insert != null and self.runner.identity_insert.? == index;
            }

            pub fn database(self: *Host) []const u8 {
                return self.conn.databaseName();
            }

            pub fn sequence(self: *Host, schema: []const u8, name: []const u8) ?[]const u8 {
                return self.raw().tsqlSequence(self.conn.tx, schema, name);
            }
        };

        /// What one call needs; nothing in it outlives the call.
        pub const Scratch = struct {
            translator: Translation = undefined,
            host: Host = undefined,
            out: Out = undefined,
            details: errors.Details = .{},
            arguments: [max_arguments]Argument = undefined,
            /// A parameter's or message's text.
            value: [options.argument_bytes]u8 = undefined,
        };

        const Call = struct { conn: *Connection, scratch: *Scratch, result: *Result };

        /// `values[start..][0..name_len]` is the name (without its @), the
        /// value's text in the engine's form follows it.
        const Variable = struct {
            frame: u8 = 0,
            spec: Spec = .{},
            is_null: bool = true,
            start: u32 = 0,
            name_len: u32 = 0,
            len: u32 = 0,
            room: u32 = 0,
            /// Where it is declared: a loop may pass there again.
            declared: u32 = 0,
            /// `$place` of a parameter nobody declared; 0 for the others.
            place: u16 = 0,
        };

        /// The SET options a procedure or a call's text gives back.
        const Settings = struct {
            nocount: bool = false,
            xact_abort: bool = false,
            implicit_transactions: bool = false,
            format_only: bool = false,
            no_browsetable: bool = false,
            close_cursors: bool = false,
            isolation: Isolation = .read_committed,
            text_size: i32 = std.math.maxInt(i32),
        };

        /// A table an identity value went into.
        const Filled = struct { table: usize, oid: u32 };

        const FrameKind = enum { batch, dynamic, procedure };

        const Frame = struct {
            kind: FrameKind = .batch,
            source: []const u8 = "",
            position: usize = 0,
            name: errors.Text(errors.name_bytes) = .{},
            variable_base: usize = 0,
            source_base: usize = 0,
            block_base: usize = 0,
            output_base: usize = 0,
            /// SCOPE_IDENTITY() of the caller.
            identity: ?Filled = null,
            /// EXEC @status = ...: the caller's variable.
            status: ?usize = null,
            /// The caller's SET options, which come back with it.
            kept: Settings = .{},
            /// Between the items of a DECLARE.
            declaring: bool = false,
            /// The item of a table variable to read once more.
            again: ?usize = null,
        };

        const BlockKind = enum { begin, then, loop, attempt, handler };
        const Block = struct { kind: BlockKind, start: usize = 0 };
        /// An OUTPUT parameter and the caller's variable for it.
        const Output = struct { from: usize, to: usize };

        pub const Argument = struct {
            name: Token = .{},
            value: Token = .{},
            negative: bool = false,
            output: bool = false,
            default: bool = false,
            used: bool = false,
        };

        const Phase = enum { check, interpret, execute, announce, rows, sending, done, message, failed, status, unprepare, unprepared, transaction, ending, finished };

        /// What follows the engine's last statement.
        const Action = enum {
            rows, dml, into, definition, quiet, select_into_variables, assign, condition, loop_condition, print, dynamic, returned,
            begin_tran, begin_implicit, commit_tran, rollback_tran, savepoint, probe, module, module_exists, status, executed, identity, wait,
        };

        // ---- the batch being run
        memory: Buffers = undefined,
        scoped: bool = false,
        preview: bool = false,
        undeclared: bool = false,
        undeclared_count: u16 = 0,
        phase: Phase = .finished,
        frames: [options.frames]Frame = undefined,
        frame_count: usize = 0,
        blocks: [options.blocks]Block = undefined,
        block_count: usize = 0,
        variables: [options.variables]Variable = undefined,
        variable_count: usize = 0,
        outputs: [max_outputs]Output = undefined,
        output_count: usize = 0,
        values_len: usize = 0,
        sources_len: usize = 0,
        /// The statement's first byte in its frame's text.
        statement_at: usize = 0,

        // ---- the engine statements of the current one
        steps: [translate.max_steps + 1]u32 = undefined,
        step_count: usize = 0,
        step_at: usize = 0,
        mode: Mode = .identity,
        action: Action = .quiet,
        begin_needed: bool = false,
        /// The unit runs in a transaction of its own.
        unit: bool = false,
        setup_at: ?usize = null,
        needs: [32]Spec = undefined,
        need_count: usize = 0,
        need_at: usize = 0,
        targets: [translate.max_targets]u16 = undefined,
        target_count: usize = 0,
        affected: usize = 0,
        inserted: ?usize = null,
        browse: bool = false,
        /// The caller has the statement's text (Event.statement).
        told: bool = false,
        streaming: bool = false,
        last_batch: bool = true,
        ran: usize = 0,
        verb: []const u8 = "",
        count: ?u64 = null,
        status: i32 = 0,
        handle: i64 = 0,
        /// Event.transaction's answer.
        undone: bool = false,
        /// Event.unprepare's answer.
        known: bool = false,
        exec_at: usize = 0,
        exec_status: ?usize = null,
        exec_name: errors.Text(errors.name_bytes) = .{},
        computed: [ddl_computed]translate.TypeText = undefined,
        computed_count: usize = 0,
        computed_for: usize = std.math.maxInt(usize),

        // ---- errors
        failure: Failure = .{},
        caught: [options.catches]Failure = undefined,
        caught_count: usize = 0,
        missing: errors.Text(errors.name_bytes) = .{},

        // ---- the session
        ready: bool = false,
        trancount: u32 = 0,
        tran_name: errors.Text(32) = .{},
        /// XACT_STATE() -1: an error undid the transaction and ROLLBACK is
        /// still owed. The engine's transaction is gone already.
        doomed: bool = false,
        rowcount: u64 = 0,
        error_number: i32 = 0,
        nocount: bool = false,
        xact_abort: bool = false,
        implicit_transactions: bool = false,
        /// SET FMTONLY ON: answers have their columns only.
        format_only: bool = false,
        /// SET NO_BROWSETABLE ON: answers name tables and keys.
        no_browsetable: bool = false,
        /// SET CURSOR_CLOSE_ON_COMMIT ON: for the wire layer's cursors.
        close_cursors: bool = false,
        isolation: Isolation = .read_committed,
        /// SET TEXTSIZE, which the wire layer cuts long values to.
        text_size: i32 = std.math.maxInt(i32),
        /// Milliseconds; -1 waits for ever.
        lock_timeout: i32 = -1,
        identity_insert: ?usize = null,
        /// Explicit identity values went in: move the sequence after them.
        follow_identity: ?usize = null,
        scope_identity: ?Filled = null,
        session_identity: ?Filled = null,
        /// What the client says of itself (LOGIN7), for HOST_NAME() and
        /// APP_NAME().
        workstation: errors.Text(errors.name_bytes) = .{},
        application: errors.Text(errors.name_bytes) = .{},

        const ddl_computed = @import("tsql_ddl.sig").max_computed;

        // ---- the caller's side -----------------------------------------------

        /// A new batch. Its parameters are declared next (`declare`), then
        /// `next` runs it.
        pub fn start(self: *Self, conn: *Connection, source: []const u8, request: Request) void {
            self.memory = request.buffers;
            self.preview = request.preview or request.undeclared;
            self.scoped = request.scoped or self.preview;
            self.undeclared = request.undeclared;
            self.undeclared_count = 0;
            self.unit = false;
            self.begin_needed = false;
            // A failed statement undoes itself only; what more has to go is
            // decided in `raise`.
            conn.statement_rollback = true;
            self.frames[0] = .{ .source = source, .kept = self.settings() };
            self.frame_count = 1;
            self.block_count = 0;
            self.variable_count = 0;
            self.output_count = 0;
            self.values_len = 0;
            self.sources_len = 0;
            self.caught_count = 0;
            self.computed_for = std.math.maxInt(usize);
            self.streaming = false;
            self.scope_identity = null;
            self.phase = .check;
        }

        /// A parameter of the batch: `type_text` as T-SQL writes the type,
        /// `given_text` as the engine writes such a value (null: NULL).
        pub fn declare(self: *Self, name: []const u8, type_text: []const u8, given_text: ?[]const u8) translate.Error!void {
            var lx: Lexer = .{ .source = type_text };
            const spec = try tsql_types.parse(&lx);
            const bare = if (name.len != 0 and name[0] == '@') name[1..] else name;
            const index = try self.addVariable(0, bare, spec, std.math.maxInt(usize));
            try self.setVariable(index, given_text);
        }

        /// `name` is without its @.
        pub const Value = struct { spec: Spec, text: ?[]const u8, name: []const u8 = "" };

        /// Parameter `index` in the order they were declared, while the batch
        /// runs and once it finished.
        pub fn parameterAt(self: *const Self, index: usize) Value {
            return .{ .spec = self.variables[index].spec, .text = self.textOf(index), .name = self.nameOf(index) };
        }

        /// The name (without its @) of `$n`, n from 1 to `undeclared_count`.
        pub fn undeclaredName(self: *const Self, n: usize) []const u8 {
            for (self.variables[0..self.variable_count], 0..) |*item, index| {
                if (item.place == n) return self.nameOf(index);
            }
            return "";
        }

        /// A variable of the batch itself, once it finished: OUTPUT
        /// parameters. The text is the engine's form.
        pub fn value(self: *const Self, name: []const u8) ?Value {
            const bare = if (name.len != 0 and name[0] == '@') name[1..] else name;
            for (self.variables[0..self.variable_count], 0..) |*item, index| {
                if (item.frame != 0 or !std.ascii.eqlIgnoreCase(self.nameOf(index), bare)) continue;
                return .{ .spec = item.spec, .text = self.textOf(index), .name = self.nameOf(index) };
            }
            return null;
        }

        /// sp_reset_connection: the session as it was after its login, but
        /// for its transaction when the client keeps that.
        pub fn reset(self: *Self, conn: *Connection, keep_transaction: bool) void {
            if (conn.resultStreamActive()) conn.closeResultStream();
            self.phase = .finished;
            self.frame_count = 0;
            self.ready = false;
            if (!keep_transaction) {
                conn.rollbackTransaction() catch {};
                self.trancount = 0;
                self.tran_name = .{};
                self.doomed = false;
            }
            self.rowcount = 0;
            self.error_number = 0;
            self.scoped = false;
            self.restore(.{});
            self.lock_timeout = -1;
            self.identity_insert = null;
            self.follow_identity = null;
            self.scope_identity = null;
            self.session_identity = null;
        }

        /// An attention: the batch ends where it is. An open transaction
        /// stays open, as SQL Server leaves it.
        pub fn cancel(self: *Self, conn: *Connection) void {
            if (self.streaming) conn.closeResultStream();
            if (self.unit) conn.rollbackTransaction() catch {};
            self.streaming = false;
            self.unit = false;
            self.begin_needed = false;
            self.unwind(0);
            self.phase = .finished;
        }

        fn settings(self: *const Self) Settings {
            return .{
                .nocount = self.nocount,
                .xact_abort = self.xact_abort,
                .implicit_transactions = self.implicit_transactions,
                .format_only = self.format_only,
                .no_browsetable = self.no_browsetable,
                .close_cursors = self.close_cursors,
                .isolation = self.isolation,
                .text_size = self.text_size,
            };
        }

        fn restore(self: *Self, kept: Settings) void {
            self.nocount = kept.nocount;
            self.xact_abort = kept.xact_abort;
            self.implicit_transactions = kept.implicit_transactions;
            self.format_only = kept.format_only;
            self.no_browsetable = kept.no_browsetable;
            self.close_cursors = kept.close_cursors;
            self.isolation = kept.isolation;
            self.text_size = kept.text_size;
        }

        /// The running text only tells what its statements would answer.
        fn shapes(self: *const Self) bool {
            return self.format_only or self.preview;
        }

        /// The batch's next event.
        pub fn next(self: *Self, conn: *Connection, scratch: *Scratch, result: *Result) error{WouldBlock}!Event {
            const call: Call = .{ .conn = conn, .scratch = scratch, .result = result };
            self.ran = 0;
            while (true) switch (self.phase) {
                .check => {
                    // The wire's transaction requests go past the runner.
                    if (conn.transactionStatus() == 'I') {
                        if (!self.doomed) self.trancount = 0;
                    } else if (self.trancount == 0) self.trancount = 1;
                    self.phase = .interpret;
                    var lx: Lexer = .{ .source = self.frames[0].source };
                    blocks_of.check(&lx) catch |err| {
                        self.syntax(&lx, err);
                        self.raise(&call, .batch);
                        continue;
                    };
                    self.prepare(&call) catch |err| {
                        if (err == error.WouldBlock) {
                            self.phase = .check;
                            return error.WouldBlock;
                        }
                        self.engineFailed(&call, err);
                    };
                },
                .interpret => {
                    self.ran += 1;
                    if (self.ran > pause_after) return .paused;
                    self.interpret(&call) catch |err| self.refused(&call, err);
                },
                .execute => self.execute(&call) catch |err| {
                    if (err == error.WouldBlock) return error.WouldBlock;
                    if (err == error.Raised) continue;
                    self.engineFailed(&call, err);
                },
                .announce => {
                    self.phase = .execute;
                    return .{ .statement = .{ .text = self.stepText(self.step_at), .browse = self.browse, .last = self.nothingFollows() } };
                },
                .rows => {
                    self.phase = .sending;
                    return .rows;
                },
                .sending => {
                    // Rows the caller did not ask for are not read.
                    if (self.streaming) {
                        self.streaming = false;
                        conn.closeResultStream();
                    }
                    self.rowcount = self.affected;
                    self.count = self.affected;
                    self.complete() catch |err| {
                        self.refused(&call, err);
                        continue;
                    };
                    self.phase = .done;
                },
                .done => {
                    self.phase = .interpret;
                    return .{ .done = .{ .count = if (self.nocount) null else self.count } };
                },
                .message => {
                    self.phase = .interpret;
                    return .{ .message = &self.failure };
                },
                .failed => {
                    self.phase = if (self.frame_count == 0) .ending else .interpret;
                    return .{ .failure = &self.failure };
                },
                .ending => self.endBatch(),
                .status => {
                    self.phase = .interpret;
                    return .{ .return_status = self.status };
                },
                .transaction => {
                    self.phase = .interpret;
                    return .{ .transaction = self.undone };
                },
                .unprepare => {
                    self.known = false;
                    self.phase = .unprepared;
                    return .{ .unprepare = self.handle };
                },
                .unprepared => {
                    self.phase = .interpret;
                    if (self.known) {
                        self.finishExec(0) catch |err| self.refused(&call, err);
                        continue;
                    }
                    self.failure = .{ .number = 8179, .severity = 16, .state = 2 };
                    self.failure.message.print("Could not find prepared statement with handle {d}.", .{self.handle});
                    self.raise(&call, .statement);
                },
                .finished => return .finished,
            };
        }

        /// The next rows of the result set `.rows` began, in the same
        /// result; false after its last. A failure is the next event.
        pub fn moreRows(self: *Self, conn: *Connection, scratch: *Scratch, result: *Result) bool {
            if (self.phase != .sending or !self.streaming) return false;
            const call: Call = .{ .conn = conn, .scratch = scratch, .result = result };
            const saved = self.enter(conn);
            const more = self.batch(conn, result);
            leave(conn, saved);
            return more catch |err| {
                self.streaming = false;
                self.engineFailed(&call, if (err == error.WouldBlock) error.LockNotAvailable else err);
                return false;
            };
        }

        fn batch(self: *Self, conn: *Connection, result: *Result) anyerror!bool {
            if (self.last_batch) {
                self.streaming = false;
                try conn.finishResultStream(result);
                return false;
            }
            self.last_batch = try conn.nextResultBatchFor(self.stepText(self.step_count - 1), result, result.rowCapacity());
            self.affected += result.row_count;
            blankNames(result);
            return true;
        }

        // ---- running the engine's statements ---------------------------------

        pub const Saved = @FieldType(Connection, "dialect");

        /// For a wire layer that asks the engine about a statement the runner
        /// gave it, or runs one (a cursor): between them the engine reads
        /// PostgreSQL's SQL and answers with SQL Server's types.
        pub fn open(self: *Self, conn: *Connection) Saved {
            self.mode = .identity;
            return self.enter(conn);
        }

        pub fn close(conn: *Connection, saved: Saved) void {
            leave(conn, saved);
        }

        /// Takes the engine's name of a column without one off a result a
        /// wire layer got itself.
        pub fn clean(result: *Result) void {
            blankNames(result);
        }

        /// The engine reads PostgreSQL's SQL with SQL Server's values while
        /// a statement of a batch runs.
        fn enter(self: *const Self, conn: *Connection) Saved {
            const saved = conn.dialect;
            conn.dialect = .postgres;
            conn.store.database.setTsql(self.mode);
            return saved;
        }

        fn leave(conn: *Connection, saved: Saved) void {
            conn.dialect = saved;
            conn.store.database.setTsql(.off);
        }

        fn run(self: *Self, call: *const Call, text: []const u8, stream: bool) anyerror!void {
            const conn = call.conn;
            const saved = self.enter(conn);
            defer leave(conn, saved);
            self.ran += 1;
            // PostgreSQL's notices are not SQL Server's messages.
            defer {
                while (conn.takeNotice() != null) {}
            }
            if (!stream) return conn.execute(text, call.result);
            try conn.executeStreaming(text, call.result);
            if (!conn.resultStreamActive()) return;
            self.last_batch = conn.nextResultBatchFor(text, call.result, call.result.rowCapacity()) catch |err| return if (err == error.WouldBlock) error.LockNotAvailable else err;
            self.streaming = true;
        }

        /// The session's settings, which SQL Server's values are written in.
        fn prepare(self: *Self, call: *const Call) anyerror!void {
            if (self.ready) return;
            self.mode = .plain;
            try self.run(call, "SET TimeZone = 'UTC'", false);
            try self.run(call, "SET DateStyle = 'ISO, MDY'", false);
            try self.run(call, "SET bytea_output = 'hex'", false);
            var buffer: [48]u8 = undefined;
            try self.run(call, self.lockTimeoutText(&buffer), false);
            // Set inside a transaction, a ROLLBACK would undo them.
            self.ready = !call.conn.in_transaction;
        }

        /// The engine's 0 waits for ever, SQL Server's not at all.
        fn lockTimeoutText(self: *const Self, buffer: *[48]u8) []const u8 {
            const milliseconds: i32 = if (self.lock_timeout < 0) 0 else @max(self.lock_timeout, 1);
            return std.fmt.bufPrint(buffer, "SET lock_timeout = {d}", .{milliseconds}) catch unreachable;
        }

        fn stepText(self: *const Self, index: usize) []const u8 {
            const from = if (index == 0) 0 else self.steps[index - 1];
            return std.mem.trim(u8, self.memory.text[from..self.steps[index]], " ");
        }

        fn execute(self: *Self, call: *const Call) anyerror!void {
            const conn = call.conn;
            if (self.begin_needed) {
                try self.run(call, "BEGIN", false);
                self.begin_needed = false;
                self.unit = true;
            }
            while (self.setup_at) |index| {
                if (index == catalog.setup.len) {
                    self.setup_at = null;
                    break;
                }
                self.run(call, catalog.setup[index], false) catch |err| if (!exists(err)) return err;
                self.setup_at = index + 1;
            }
            while (self.need_at < self.need_count) : (self.need_at += 1) {
                const spec = self.needs[self.need_at];
                var buffer: [160]u8 = undefined;
                var name: std.Io.Writer = .fixed(&buffer);
                try spec.writeDomainName(&name);
                if (conn.store.database.tsqlDomain(conn.tx, buffer[0..name.end])) continue;
                var writer: std.Io.Writer = .fixed(&buffer);
                try spec.writeDomain(&writer);
                self.run(call, buffer[0..writer.end], false) catch |err| if (!exists(err)) return err;
            }
            if (self.unit and self.step_count == 1) {
                // What had to be made first; the statement keeps its result.
                try self.run(call, "COMMIT", false);
                self.unit = false;
            }
            while (self.step_at < self.step_count) {
                const last = self.step_at + 1 == self.step_count;
                if (last and !self.told and self.tellsText()) {
                    self.told = true;
                    self.phase = .announce;
                    return;
                }
                const stream = last and self.action == .rows and !self.unit;
                if (last and self.action == .rows and self.shapes())
                    try self.describe(call, self.stepText(self.step_at))
                else
                    try self.run(call, self.stepText(self.step_at), stream);
                if (last) self.affected = switch (self.action) {
                    .rows => call.result.row_count,
                    else => call.result.affected_rows,
                };
                self.step_at += 1;
            }
            if (self.unit) {
                try self.run(call, "COMMIT", false);
                self.unit = false;
            }
            return self.completed(call);
        }

        /// Does the caller want the statement's text before it runs?
        fn tellsText(self: *const Self) bool {
            return switch (self.action) {
                .rows => self.browse or self.shapes(),
                .dml, .into => self.undeclared,
                else => false,
            };
        }

        /// The columns of a statement's answer, without its rows.
        fn describe(self: *Self, call: *const Call, text: []const u8) anyerror!void {
            const saved = self.enter(call.conn);
            defer leave(call.conn, saved);
            try call.conn.describe(text, call.result);
            call.result.row_count = 0;
        }

        /// The statement at hand is the batch's last.
        fn nothingFollows(self: *Self) bool {
            if (self.frame_count != 1 or self.block_count != 0) return false;
            var lx: Lexer = .{ .source = self.top().source, .position = self.top().position };
            while (true) {
                const token = lx.next() catch return false;
                if (token.kind == .eof) return true;
                if (!token.symbol(lx.source, ";")) return false;
            }
        }

        /// Another session made it first.
        fn exists(err: anyerror) bool {
            return switch (err) {
                error.DuplicateObject, error.DuplicateSchema, error.TableExists, error.PrimaryKeyViolation => true,
                else => false,
            };
        }

        /// Takes over what the translator wrote as the next work.
        fn seal(self: *Self, call: *const Call, action: Action) anyerror!void {
            const t = &call.scratch.translator;
            const written = call.scratch.out.len;
            for (t.steps[0..t.step_count], 0..) |end, index| self.steps[index] = @intCast(end);
            self.step_count = t.step_count;
            const tail = if (self.step_count == 0) 0 else self.steps[self.step_count - 1];
            if (std.mem.trim(u8, self.memory.text[tail..written], " ").len != 0) {
                self.steps[self.step_count] = @intCast(written);
                self.step_count += 1;
            }
            self.step_at = 0;
            self.need_at = 0;
            self.need_count = 0;
            for (t.needs[0..t.need_count]) |spec| if (spec.sized()) {
                self.needs[self.need_count] = spec;
                self.need_count += 1;
            };
            const uses_sys = t.need_count != 0 or std.mem.indexOf(u8, self.memory.text[0..written], "sys.") != null;
            self.setup_at = if (uses_sys and !self.hasSys(call.conn)) 0 else null;
            const alone = self.step_count == 1 and self.need_count == 0 and self.setup_at == null;
            self.begin_needed = !alone and !call.conn.in_transaction;
            self.unit = false;
            self.inserted = null;
            self.browse = false;
            self.told = false;
            self.affected = 0;
            self.mode = .identity;
            self.action = action;
            self.phase = if (self.step_count == 0) .interpret else .execute;
            if (self.step_count == 0) try self.complete();
        }

        fn hasSys(self: *const Self, conn: *Connection) bool {
            _ = self;
            return conn.store.database.tsqlTable(conn.tx, "sys", "tsql_defaults") != null;
        }

        /// One statement of the engine's as it is.
        fn command(self: *Self, call: *const Call, text: []const u8, action: Action) anyerror!void {
            call.scratch.translator.step_count = 0;
            call.scratch.translator.need_count = 0;
            call.scratch.out = .{ .bytes = self.memory.text };
            try call.scratch.out.put(text);
            try self.seal(call, action);
            // It opens or ends a transaction itself.
            self.begin_needed = false;
        }

        // ---- after them ------------------------------------------------------

        fn completed(self: *Self, call: *const Call) anyerror!void {
            const result = call.result;
            self.phase = .interpret;
            const before = self.error_number;
            self.error_number = 0;
            switch (self.action) {
                .rows => {
                    if (self.inserted) |table| {
                        if (self.affected != 0) self.identityUsed(call.conn, table);
                    }
                    blankNames(result);
                    self.phase = .rows;
                },
                .dml, .into => {
                    if (self.inserted) |table| {
                        if (self.affected != 0) self.identityUsed(call.conn, table);
                    }
                    self.rowcount = self.affected;
                    self.count = self.affected;
                    try self.complete();
                    self.phase = .done;
                },
                .definition => {
                    self.rowcount = 0;
                    self.count = null;
                    try self.complete();
                    self.phase = .done;
                },
                .quiet => {
                    if (!self.top().declaring) try self.complete();
                },
                .select_into_variables => {
                    self.rowcount = result.row_count;
                    self.count = result.row_count;
                    if (result.row_count > 1) try self.checkAccumulation();
                    if (result.row_count != 0) for (self.targets[0..self.target_count], 0..) |target, index| {
                        try self.setVariable(target, cellText(result, result.row_count - 1, index));
                    };
                    try self.complete();
                    self.phase = .done;
                },
                .assign => {
                    self.rowcount = 1;
                    try self.setVariable(self.targets[0], cellText(result, 0, 0));
                    if (!self.top().declaring) try self.complete();
                },
                .condition, .loop_condition => {
                    self.rowcount = 0;
                    const holds = std.mem.eql(u8, cellText(result, 0, 0) orelse "0", "1");
                    try self.branch(holds);
                },
                .print => {
                    self.rowcount = 0;
                    self.failure = .{ .number = 0, .severity = 0, .state = 1, .line = self.line() };
                    self.failure.procedure = self.procedure();
                    self.failure.message.set(cellText(result, 0, 0) orelse " ");
                    try self.complete();
                    self.phase = .message;
                },
                .dynamic => {
                    const text = try self.pushSource(cellText(result, 0, 0) orelse "");
                    try self.pushFrame(.dynamic, text, "", self.sources_len - text.len);
                    try self.checkText(call);
                },
                .returned => {
                    self.rowcount = 0;
                    const text = cellText(result, 0, 0) orelse "0";
                    try self.leaveFrame(std.fmt.parseInt(i32, text, 10) catch 0);
                },
                .begin_tran => {
                    self.rowcount = 0;
                    self.trancount = 1;
                    try self.complete();
                    self.turned(false);
                },
                .begin_implicit => {
                    // The statement that needed it comes now.
                    self.error_number = before;
                    self.trancount = 1;
                    self.turned(false);
                },
                .commit_tran => {
                    self.rowcount = 0;
                    self.trancount = 0;
                    self.tran_name = .{};
                    // COMMIT of a transaction the engine had given up.
                    if (result.command == .rollback) return self.refuse(call, 3930, 16, 1, "The current transaction cannot be committed: it failed before and was rolled back.", .{});
                    try self.complete();
                    self.turned(false);
                },
                .rollback_tran => {
                    self.rowcount = 0;
                    self.trancount = 0;
                    self.tran_name = .{};
                    self.prepareAfterRollback(call);
                    try self.complete();
                    self.turned(true);
                },
                .savepoint => {
                    self.rowcount = 0;
                    try self.complete();
                },
                .wait => {
                    self.rowcount = 0;
                    try self.complete();
                },
                .probe => {
                    self.error_number = before;
                    self.computed_count = @min(result.column_count, self.computed.len);
                    for (self.computed[0..self.computed_count], 0..) |*item, index| {
                        const name = cellText(result, 0, index) orelse "text";
                        item.len = @min(name.len, item.bytes.len);
                        @memcpy(item.bytes[0..item.len], name[0..item.len]);
                    }
                    self.computed_for = self.statement_at;
                },
                .module => try self.enterProcedure(call),
                .module_exists => try self.keepProcedure(call, result.row_count != 0),
                .status => {
                    const text = cellText(result, 0, 0) orelse "0";
                    try self.finishExec(std.fmt.parseInt(i32, text, 10) catch 0);
                },
                .executed => try self.finishExec(0),
                .identity => {
                    self.error_number = before;
                    // The sequence stands where it did: nothing says what the
                    // last row's value was.
                    if (result.row_count == 0) self.forgetIdentity();
                },
            }
        }

        fn turned(self: *Self, undone: bool) void {
            self.undone = undone;
            self.phase = .transaction;
        }

        /// Settings that a ROLLBACK took back. SET waits for nothing; if one
        /// fails the next batch sets them: the ROLLBACK itself is done.
        fn prepareAfterRollback(self: *Self, call: *const Call) void {
            const mode = self.mode;
            defer self.mode = mode;
            self.prepare(call) catch {};
        }

        fn identityUsed(self: *Self, conn: *const Connection, table: usize) void {
            const filled: Filled = .{ .table = table, .oid = conn.store.database.tsqlTableOid(table) };
            self.scope_identity = filled;
            self.session_identity = filled;
            if (self.identity_insert != null and self.identity_insert.? == table) self.follow_identity = table;
        }

        /// @@IDENTITY and SCOPE_IDENTITY() are NULL again.
        fn forgetIdentity(self: *Self) void {
            self.scope_identity = null;
            self.session_identity = null;
        }

        /// `SELECT @s = @s + x FROM t`: SQL Server documents its answer over
        /// several rows as undefined, so there is none to give.
        fn checkAccumulation(self: *Self) anyerror!void {
            const frame = self.top();
            var lx: Lexer = .{ .source = frame.source[0..frame.position], .position = self.statement_at };
            for (self.targets[0..self.target_count]) |target| {
                lx.position = self.statement_at;
                var seen: usize = 0;
                while (true) {
                    const token = try lx.next();
                    // Past the select list a use only filters.
                    if (token.kind == .eof or token.is(lx.source, "FROM")) break;
                    if (token.kind == .variable and std.ascii.eqlIgnoreCase(token.text(lx.source)[1..], self.nameOf(target))) seen += 1;
                }
                if (seen < 2) continue;
                self.failure = .{ .number = 40510, .severity = 15 };
                self.failure.message.print("SELECT @{s} = an expression of @{s} over several rows is not supported: its order is undefined. Use STRING_AGG or SUM.", .{ self.nameOf(target), self.nameOf(target) });
                return error.Described;
            }
        }

        fn blankNames(result: *Result) void {
            for (result.column_names[0..result.column_count]) |*name| {
                if (std.mem.eql(u8, name.slice(), translate.no_name)) name.len = 0;
            }
        }

        /// The cell's text; the statements that ask give text cells.
        fn cellText(result: *const Result, row: usize, column: usize) ?[]const u8 {
            if (row >= result.row_count or column >= result.column_count) return null;
            return switch (result.row(row)[column]) {
                .text => |*text| text.slice(),
                .bpchar => |*text| text.slice(),
                else => null,
            };
        }

        // ---- errors ----------------------------------------------------------

        fn line(self: *Self) u32 {
            return lexer.lineOf(self.top().source, self.statement_at);
        }

        /// The procedure running; a dynamic text has no name to tell.
        fn procedure(self: *Self) errors.Text(errors.name_bytes) {
            const frame = self.top();
            return if (frame.kind == .procedure) frame.name else .{};
        }

        fn syntax(self: *Self, lx: *const Lexer, err: anyerror) void {
            self.failure = .{ .number = 102, .severity = 15 };
            if (err != error.Syntax) {
                const none: errors.Details = .{};
                errors.describe(err, &none, &self.failure);
                self.statement_at = @min(lx.position, lx.source.len);
                return;
            }
            const token = lx.peek() catch {
                self.failure.number = 105;
                self.failure.message.set("Unclosed quotation mark, comment or name, or a character that no statement has.");
                self.statement_at = @min(lx.position, lx.source.len);
                return;
            };
            self.statement_at = token.start;
            const near = clip(token.text(lx.source), 64);
            if (token.kind == .word and lexer.isReserved(near)) {
                self.failure.number = 156;
                return self.failure.message.print("Incorrect syntax near the keyword '{s}'.", .{near});
            }
            self.failure.message.print("Incorrect syntax near '{s}'.", .{near});
        }

        /// A dynamic text is read whole before any of it runs; one that
        /// cannot be read fails its EXEC only.
        fn checkText(self: *Self, call: *const Call) anyerror!void {
            var lx: Lexer = .{ .source = self.top().source };
            blocks_of.check(&lx) catch |err| {
                const at = self.statement_at;
                self.syntax(&lx, err);
                self.failure.line = self.line();
                self.statement_at = at;
                self.dropFrame();
                self.raise(call, .statement);
                return error.Raised;
            };
        }

        fn clip(text: []const u8, most: usize) []const u8 {
            var length = @min(text.len, most);
            while (length != 0 and length < text.len and (text[length] & 0xc0) == 0x80) length -= 1;
            return text[0..length];
        }

        /// The statement was refused before the engine saw it.
        fn refused(self: *Self, call: *const Call, err: anyerror) void {
            switch (err) {
                error.Raised => return,
                error.Described => {},
                error.Unsupported => {
                    self.failure = .{ .number = 40510, .severity = 15 };
                    const what = call.scratch.translator.detail;
                    self.failure.message.print("{s} is not supported by this server.", .{if (what.len == 0) "This statement" else what});
                },
                error.UndeclaredVariable => {
                    self.failure = .{ .number = 137, .severity = 15, .state = 2 };
                    self.failure.message.print("Must declare the scalar variable \"@{s}\".", .{self.missing.slice()});
                },
                error.Syntax, error.NameCapacity => {
                    // The statement's own line stands for the error.
                    const at = self.statement_at;
                    self.syntax(&call.scratch.translator.lx, err);
                    self.statement_at = at;
                },
                else => {
                    const none: errors.Details = .{};
                    self.failure = .{};
                    errors.describe(err, &none, &self.failure);
                },
            }
            self.raise(call, self.reachOf());
        }

        /// A failure of the runner's own.
        fn refuse(self: *Self, call: *const Call, code: i32, severity: u8, state: u8, comptime format: []const u8, args: anytype) error{Raised} {
            self.failure = .{ .number = code, .severity = severity, .state = state };
            self.failure.message.print(format, args);
            self.raise(call, self.reachOf());
            return error.Raised;
        }

        fn engineFailed(self: *Self, call: *const Call, err: anyerror) void {
            if (err == error.Described or err == error.Raised or err == error.UndeclaredVariable or err == error.Unsupported) return self.refused(call, err);
            const conn = call.conn;
            const details = &call.scratch.details;
            details.* = .{};
            if (conn.errorReport(err)) |report| details.take(report);
            if (err == error.GeneratedAlways and details.table.len == 0) {
                // The engine does not say which table it is.
                if (self.inserted) |table| details.table.set(conn.store.database.tsqlTableName(table));
            }
            details.verb = if (self.verb.len == 0) "INSERT" else self.verb;
            details.database = conn.databaseName();
            if (err == error.PrimaryKeyViolation) {
                var name = details.constraint.slice();
                if (std.mem.endsWith(u8, name, "$ci")) name = name[0 .. name.len - 3];
                const database = &conn.store.database;
                if (database.tsqlTable(conn.tx, if (details.schema.len == 0) null else details.schema.slice(), details.table.slice())) |table| switch (database.tsqlUnique(table, name)) {
                    .index => {},
                    .constraint => details.is_constraint = true,
                    .primary => {
                        details.is_constraint = true;
                        details.is_primary = true;
                    },
                };
            }
            self.failure = .{};
            errors.describe(err, details, &self.failure);
            if (self.failure.number == 208 and std.mem.eql(u8, self.verb, "DROP")) {
                self.failure.number = 3701;
                self.failure.state = 5;
                self.failure.message.set("Cannot drop the object, because it does not exist or you do not have permission.");
            }
            if (err == error.QueryCanceled) {
                // An attention, or the time a client allowed: no TRY sees it.
                self.unwind(0);
                self.error_number = self.failure.number;
                self.settleEngine(conn, false);
                self.phase = .failed;
                return;
            }
            if (self.action == .identity and self.phase == .execute and (self.trancount == 0 or conn.transactionStatus() == 'T')) {
                // The runner's own work after an INSERT that is done: the
                // statement does not fail for it, and it is not tried again.
                self.settleEngine(conn, true);
                self.forgetIdentity();
                self.phase = .interpret;
                return;
            }
            if (self.action == .status and err == error.LockNotAvailable and self.phase == .execute) {
                // sp_getapplock answers a timeout, it does not fail.
                self.ready = false;
                self.settleEngine(conn, true);
                self.phase = .interpret;
                self.finishExec(-1) catch |other| self.refused(call, other);
                return;
            }
            self.raise(call, self.reachOf());
        }

        /// Ends the unit a failed statement ran in, and sees whether the
        /// engine still has the transaction.
        fn settleEngine(self: *Self, conn: *Connection, keep: bool) void {
            if (self.unit) {
                conn.rollbackTransaction() catch {};
            }
            self.unit = false;
            self.begin_needed = false;
            self.setup_at = null;
            self.streaming = false;
            if (!keep and self.trancount != 0 and !self.doomed and conn.transactionStatus() != 'T') {
                conn.rollbackTransaction() catch {};
                self.trancount = 0;
            }
        }

        /// What an error no TRY takes ends: its statement, the procedure or
        /// text it stands in, or the batch.
        const Reach = enum { statement, scope, batch };

        fn reachOf(self: *const Self) Reach {
            if (self.failure.statementOnly()) return .statement;
            // A call that did not come about.
            switch (self.failure.number) {
                2812, 3902, 3903, 201, 8144, 8145, 8162, 217, 1223, 18054, 2754 => return .statement,
                else => {},
            }
            return if (self.failure.endsTransaction() or self.failure.number == 3930) .batch else .scope;
        }

        /// `failure` goes to the TRY around it, or to the client.
        fn raise(self: *Self, call: *const Call, wanted: Reach) void {
            const conn = call.conn;
            if (self.failure.line == 1) self.failure.line = self.line();
            if (self.failure.procedure.len == 0) self.failure.procedure = self.procedure();
            self.error_number = self.failure.number;
            self.rowcount = 0;
            const attempt = self.findAttempt();
            const lost = self.trancount != 0 and !self.doomed and conn.transactionStatus() != 'T';
            self.settleEngine(conn, true);
            const raiserror = std.mem.eql(u8, self.verb, "RAISERROR");
            if (self.trancount != 0 and !self.doomed and (lost or self.failure.endsTransaction() or (self.xact_abort and !raiserror))) {
                conn.rollbackTransaction() catch {};
                if (attempt != null) self.doomed = true else self.trancount = 0;
            }
            if (attempt) |index| {
                self.phase = .interpret;
                if (self.enterHandler(index)) return else |_| {}
                self.unwind(0);
                self.phase = .failed;
                return;
            }
            switch (if (self.xact_abort and !raiserror) .batch else wanted) {
                .batch => self.unwind(0),
                .scope => {
                    self.exec_status = null;
                    self.dropFrame();
                    self.complete() catch self.unwind(0);
                },
                .statement => {
                    // The statement is over, whatever it did.
                    self.passOver() catch self.unwind(0);
                    self.complete() catch self.unwind(0);
                },
            }
            self.phase = .failed;
        }

        /// Goes on behind the failed statement, if reading it did not.
        fn passOver(self: *Self) anyerror!void {
            const frame = self.top();
            frame.declaring = false;
            frame.again = null;
            if (frame.position > self.statement_at) return;
            var lx: Lexer = .{ .source = frame.source, .position = self.statement_at };
            try blocks_of.skipStatement(&lx, 0);
            frame.position = lx.position;
        }

        /// The innermost TRY that is running its own block.
        fn findAttempt(self: *const Self) ?usize {
            var index = self.block_count;
            while (index != 0) {
                index -= 1;
                if (self.blocks[index].kind == .attempt) return index;
            }
            return null;
        }

        fn enterHandler(self: *Self, index: usize) anyerror!void {
            const at = self.blocks[index].start;
            var frame = self.frame_count - 1;
            while (self.frames[frame].block_base > index) frame -= 1;
            self.unwind(frame + 1);
            self.dropBlocks(index);
            const top_frame = self.top();
            top_frame.declaring = false;
            var lx: Lexer = .{ .source = top_frame.source, .position = at };
            try blocks_of.skipBlock(&lx, "TRY", 0);
            try blocks_of.enterCatch(&lx);
            if (self.caught_count == self.caught.len) return error.StatementTooDeep;
            self.caught[self.caught_count] = self.failure;
            self.caught_count += 1;
            try self.pushBlock(.handler, 0);
            top_frame.position = lx.position;
        }

        /// After the batch's last statement.
        fn endBatch(self: *Self) void {
            self.phase = .finished;
            if (!self.doomed) return;
            self.doomed = false;
            self.trancount = 0;
            self.failure = .{ .number = 3998 };
            self.failure.message.set("Uncommittable transaction is detected at the end of the batch. The transaction is rolled back.");
            self.phase = .failed;
        }

        // ---- frames and blocks -----------------------------------------------

        fn top(self: *Self) *Frame {
            // An error after the last frame is the batch's.
            return &self.frames[if (self.frame_count == 0) 0 else self.frame_count - 1];
        }

        /// Keeps a text for as long as its frame runs.
        fn pushSource(self: *Self, text: []const u8) anyerror![]const u8 {
            if (text.len > self.memory.sources.len - self.sources_len) return error.WorkspaceCapacity;
            const kept = self.memory.sources[self.sources_len..][0..text.len];
            @memcpy(kept, text);
            self.sources_len += text.len;
            return kept;
        }

        /// `source_base`: where the texts pushed for it begin.
        fn pushFrame(self: *Self, kind: FrameKind, source: []const u8, name: []const u8, source_base: usize) anyerror!void {
            if (self.frame_count == self.frames.len) {
                self.failure = .{ .number = 217 };
                self.failure.message.set("Maximum stored procedure, function, trigger, or view nesting level exceeded (limit 32).");
                return error.Described;
            }
            const frame = &self.frames[self.frame_count];
            frame.* = .{
                .kind = kind,
                .source = source,
                .variable_base = self.variable_count,
                .source_base = source_base,
                .block_base = self.block_count,
                .output_base = self.output_count,
                .identity = self.scope_identity,
                .status = self.exec_status,
                .kept = self.settings(),
            };
            frame.name.set(name);
            // Dynamic text reports the lines of its own.
            self.scope_identity = null;
            self.frame_count += 1;
        }

        fn dropFrame(self: *Self) void {
            const frame = self.top();
            self.dropBlocks(frame.block_base);
            self.output_count = frame.output_base;
            self.sources_len = frame.source_base;
            // The batch's own variables stay readable (`value`).
            if (self.frame_count > 1) {
                self.variable_count = frame.variable_base;
                self.scope_identity = frame.identity;
            }
            if (self.frame_count > 1 or self.scoped) self.restore(frame.kept);
            self.frame_count -= 1;
        }

        fn unwind(self: *Self, count: usize) void {
            while (self.frame_count > count) self.dropFrame();
        }

        fn dropBlocks(self: *Self, count: usize) void {
            while (self.block_count > count) {
                self.block_count -= 1;
                if (self.blocks[self.block_count].kind == .handler) self.caught_count -= 1;
            }
        }

        fn pushBlock(self: *Self, kind: BlockKind, at: usize) anyerror!void {
            if (self.block_count == self.blocks.len) return error.StatementTooDeep;
            self.blocks[self.block_count] = .{ .kind = kind, .start = at };
            self.block_count += 1;
        }

        fn topBlock(self: *Self) ?*Block {
            if (self.block_count == self.top().block_base) return null;
            return &self.blocks[self.block_count - 1];
        }

        /// The end of the frame's text, or RETURN.
        fn leaveFrame(self: *Self, returned: i32) anyerror!void {
            if (self.frame_count == 1) {
                self.dropFrame();
                self.endBatch();
                return;
            }
            const frame = self.top();
            const kind = frame.kind;
            self.exec_status = frame.status;
            for (self.outputs[frame.output_base..self.output_count]) |output| {
                // Its bytes would move if setVariable packed the values.
                const bytes = self.variables[output.from].len + self.variables[output.to].name_len;
                if (bytes > self.memory.values.len - self.values_len) self.pack();
                try self.setVariable(output.to, self.textOf(output.from));
            }
            self.dropFrame();
            if (kind == .dynamic and frame.name.len == 0) return self.complete();
            return self.finishExec(returned);
        }

        /// The end of an EXEC.
        fn finishExec(self: *Self, returned: i32) anyerror!void {
            if (self.exec_status) |index| {
                var buffer: [16]u8 = undefined;
                try self.setVariable(index, std.fmt.bufPrint(&buffer, "{d}", .{returned}) catch unreachable);
            }
            self.exec_status = null;
            self.status = returned;
            const tell = self.frame_count == 1;
            try self.complete();
            if (tell) self.phase = .status;
        }

        /// A statement is over: the IF or WHILE it was the body of too.
        fn complete(self: *Self) anyerror!void {
            if (self.frame_count == 0) return;
            const frame = self.top();
            while (self.topBlock()) |block| switch (block.kind) {
                .then => {
                    self.block_count -= 1;
                    var lx: Lexer = .{ .source = frame.source, .position = frame.position };
                    if (try blocks_of.takeElse(&lx)) {
                        if (self.shapes()) {
                            // Both branches are read.
                            frame.position = lx.position;
                            return;
                        }
                        try blocks_of.skipStatement(&lx, 0);
                        frame.position = lx.position;
                    }
                },
                .loop => {
                    self.block_count -= 1;
                    frame.position = block.start;
                    return;
                },
                else => return,
            };
        }

        /// After the condition of IF (action .condition) or WHILE.
        fn branch(self: *Self, holds: bool) anyerror!void {
            const frame = self.top();
            const loop = self.action == .loop_condition;
            if (holds) return self.pushBlock(if (loop) .loop else .then, self.statement_at);
            var lx: Lexer = .{ .source = frame.source, .position = frame.position };
            try blocks_of.skipStatement(&lx, 0);
            if (!loop and try blocks_of.takeElse(&lx)) {
                // The IF ends where its ELSE statement does.
                frame.position = lx.position;
                return;
            }
            frame.position = lx.position;
            try self.complete();
        }

        // ---- variables -------------------------------------------------------

        fn nameOf(self: *const Self, index: usize) []const u8 {
            const item = &self.variables[index];
            return self.memory.values[item.start..][0..item.name_len];
        }

        fn textOf(self: *const Self, index: usize) ?[]const u8 {
            const item = &self.variables[index];
            if (item.is_null) return null;
            return self.memory.values[item.start + item.name_len ..][0..item.len];
        }

        /// A variable of the running frame.
        fn find(self: *const Self, name: []const u8) ?usize {
            return self.findIn(self.frame_count - 1, name);
        }

        fn findIn(self: *const Self, frame: usize, name: []const u8) ?usize {
            var index = if (frame + 1 < self.frame_count) self.frames[frame + 1].variable_base else self.variable_count;
            while (index > self.frames[frame].variable_base) {
                index -= 1;
                if (std.ascii.eqlIgnoreCase(self.nameOf(index), name)) return index;
            }
            return null;
        }

        fn addVariable(self: *Self, frame: usize, name: []const u8, spec: Spec, at: usize) translate.Error!usize {
            if (self.variable_count == self.variables.len) return error.TooManyItems;
            try self.reserve(name.len);
            const index = self.variable_count;
            self.variables[index] = .{ .frame = @intCast(frame), .spec = spec, .start = @intCast(self.values_len), .name_len = @intCast(name.len), .room = 0, .declared = @intCast(@min(at, std.math.maxInt(u32))) };
            @memcpy(self.memory.values[self.values_len..][0..name.len], name);
            self.values_len += name.len;
            self.variable_count += 1;
            return index;
        }

        fn reserve(self: *Self, bytes: usize) translate.Error!void {
            if (bytes <= self.memory.values.len - self.values_len) return;
            self.pack();
            if (bytes > self.memory.values.len - self.values_len) return error.OutputFull;
        }

        /// Moves the values together, in the order they lie in.
        fn pack(self: *Self) void {
            var used: usize = 0;
            var floor: usize = 0;
            while (true) {
                var best: ?usize = null;
                for (self.variables[0..self.variable_count], 0..) |*item, index| {
                    if (item.name_len == 0 or item.start < floor) continue;
                    if (best == null or item.start < self.variables[best.?].start) best = index;
                }
                const item = &self.variables[best orelse break];
                const length = item.name_len + item.len;
                floor = item.start + item.name_len + item.room;
                std.mem.copyForwards(u8, self.memory.values[used..][0..length], self.memory.values[item.start..][0..length]);
                item.start = @intCast(used);
                item.room = item.len;
                used += length;
            }
            self.values_len = used;
        }

        /// `text` may not lie in `values`, unless they have room for it.
        fn setVariable(self: *Self, index: usize, text: ?[]const u8) translate.Error!void {
            const item = &self.variables[index];
            const whole = text orelse {
                item.is_null = true;
                item.len = 0;
                return;
            };
            const kept = shorten(item.spec, whole);
            if (kept.len > item.room) {
                try self.reserve(item.name_len + kept.len);
                const at = self.values_len;
                std.mem.copyForwards(u8, self.memory.values[at..][0..item.name_len], self.memory.values[item.start..][0..item.name_len]);
                item.start = @intCast(at);
                item.room = @intCast(kept.len);
                self.values_len = at + item.name_len + kept.len;
            }
            std.mem.copyForwards(u8, self.memory.values[item.start + item.name_len ..][0..kept.len], kept);
            item.len = @intCast(kept.len);
            item.is_null = false;
        }

        /// A string longer than its variable is cut, as SQL Server cuts it.
        fn shorten(spec: Spec, text: []const u8) []const u8 {
            const most: usize = switch (spec.kind) {
                .char, .varchar, .nchar, .nvarchar => if (spec.length == -1) return text else if (spec.length == 0) 1 else @intCast(spec.length),
                .sysname => 128,
                else => return text,
            };
            var characters: usize = 0;
            for (text, 0..) |byte, index| {
                if ((byte & 0xc0) == 0x80) continue;
                if (characters == most) return text[0..index];
                characters += 1;
            }
            return text;
        }

        /// The variable as a constant of the engine's SQL.
        fn writeVariable(self: *Self, index: usize, out: *Out) translate.Error!void {
            const item = &self.variables[index];
            const text = self.textOf(index) orelse {
                try out.put("CAST(NULL AS");
                try writeType(item.spec, out);
                return out.raw(")");
            };
            if (item.spec.kind.character()) return out.string(text);
            if (item.spec.kind == .int and text.len != 0 and text[0] != '-') return out.put(text);
            try out.put("CAST(");
            try out.string(text);
            try out.put("AS");
            try writeType(item.spec, out);
            try out.raw(")");
        }

        fn writeType(spec: Spec, out: *Out) translate.Error!void {
            try out.put("");
            var writer: std.Io.Writer = .fixed(out.bytes[out.len..]);
            spec.writeValue(&writer) catch return error.OutputFull;
            out.advance(&writer);
        }

        // ---- @@names and the ERROR_ functions ----------------------------------

        const System = enum {
            rowcount, @"error", trancount, identity, scope_identity, spid, version, servername, servicename, nestlevel, language, langid, max_precision, datefirst, lock_timeout, textsize,
            error_number, error_message, error_severity, error_state, error_line, error_procedure, xact_state,
            suser_sname, suser_name, original_login, user_name, host_name, app_name, getansinull,
        };

        fn system(self: *Self, host: *Host, name: []const u8, out: *Out) translate.Error!void {
            var lowered: [32]u8 = undefined;
            const known: System = blk: {
                if (name.len <= lowered.len) {
                    for (name, 0..) |byte, index| lowered[index] = std.ascii.toLower(byte);
                    if (std.meta.stringToEnum(System, lowered[0..name.len])) |found| break :blk found;
                }
                self.missing.print("@{s}", .{clip(name, 100)});
                return error.UndeclaredVariable;
            };
            const caught: ?*const Failure = if (self.caught_count == 0) null else &self.caught[self.caught_count - 1];
            switch (known) {
                .rowcount => try number(out, @intCast(@min(self.rowcount, std.math.maxInt(i32)))),
                .@"error" => try number(out, self.error_number),
                .trancount => try number(out, @intCast(self.trancount)),
                .identity => try identity(host, out, self.session_identity),
                .scope_identity => try identity(host, out, self.scope_identity),
                .spid => try out.print("CAST({d} AS smallint)", .{self.sessionNumber(host.conn)}),
                .version => try out.string("RamSQL, T-SQL of Microsoft SQL Server 2022 (16.0.1000.6)"),
                .servername, .servicename => try out.string("RAMSQL"),
                .nestlevel => {
                    var level: i32 = 0;
                    for (self.frames[1..self.frame_count]) |*frame| level += @intFromBool(frame.kind == .procedure);
                    try number(out, level);
                },
                .language => try out.string("us_english"),
                .langid => try out.put("CAST(0 AS smallint)"),
                .max_precision => try number(out, 38),
                .datefirst => try number(out, 7),
                .lock_timeout => try number(out, self.lock_timeout),
                .textsize => try number(out, self.text_size),
                .error_number => if (caught) |item| try number(out, item.number) else try out.put("CAST(NULL AS integer)"),
                .error_severity => if (caught) |item| try number(out, item.severity) else try out.put("CAST(NULL AS integer)"),
                .error_state => if (caught) |item| try number(out, item.state) else try out.put("CAST(NULL AS integer)"),
                .error_line => if (caught) |item| try number(out, @intCast(item.line)) else try out.put("CAST(NULL AS integer)"),
                .error_message => if (caught) |item| try out.string(item.message.slice()) else try out.put("CAST(NULL AS text)"),
                .error_procedure => if (caught != null and caught.?.procedure.len != 0) try out.string(caught.?.procedure.slice()) else try out.put("CAST(NULL AS text)"),
                .xact_state => try out.put(if (self.doomed) "CAST('-1' AS smallint)" else if (self.trancount != 0) "CAST(1 AS smallint)" else "CAST(0 AS smallint)"),
                .suser_sname, .suser_name, .original_login, .user_name => try out.put("CAST(CURRENT_USER AS text)"),
                .host_name => try loginText(out, &self.workstation),
                .app_name => try loginText(out, &self.application),
                .getansinull => try number(out, 1),
            }
        }

        fn sessionNumber(self: *const Self, conn: *const Connection) u15 {
            _ = self;
            return @truncate(conn.id);
        }

        fn loginText(out: *Out, text: *const errors.Text(errors.name_bytes)) translate.Error!void {
            if (text.len == 0) return out.put("CAST(NULL AS text)");
            return out.string(text.slice());
        }

        fn number(out: *Out, wanted: i32) translate.Error!void {
            if (wanted < 0) return out.print("CAST('{d}' AS integer)", .{wanted});
            return out.print("{d}", .{wanted});
        }

        /// The value this session's last INSERT into the table took, NULL
        /// once the table is gone.
        fn identity(host: *Host, out: *Out, filled: ?Filled) translate.Error!void {
            const last = filled orelse return out.put("CAST(NULL AS numeric)");
            const schema = host.tableSchema(last.table);
            const found = host.table(if (schema.len == 0) null else schema, host.tableName(last.table));
            if (found == null or found.? != last.table or host.raw().tsqlTableOid(last.table) != last.oid) return out.put("CAST(NULL AS numeric)");
            return translate.writeIdentity(host, out, last.table, "currval", "");
        }

        // ---- one statement ---------------------------------------------------

        const Verb = enum {
            select, insert, update, delete, merge, with, declare, set, @"if", @"while", begin, end, @"else", @"break", @"continue", @"return", print, exec, execute,
            create, alter, drop, truncate, commit, rollback, save, throw, raiserror, use, waitfor, grant, revoke,
            goto, deny, open, close, deallocate, fetch, checkpoint, dbcc, kill, bulk, backup, restore, reconfigure,
        };

        /// The translator at `position` of the running text, writing into `text`.
        fn translation(self: *Self, call: *const Call, position: usize) *Translation {
            const scratch = call.scratch;
            scratch.host = .{ .runner = self, .conn = call.conn };
            scratch.out = .{ .bytes = self.memory.text };
            const t = &scratch.translator;
            t.begin(&scratch.host, &scratch.out, self.top().source, position);
            t.statement_start = self.statement_at;
            if (self.computed_for == self.statement_at) {
                t.computed_count = self.computed_count;
                @memcpy(t.computed_types[0..self.computed_count], self.computed[0..self.computed_count]);
            }
            return t;
        }

        /// The statement has been read: what follows it has to be another.
        fn settle(self: *Self, t: *Translation) anyerror!void {
            const src = t.lx.source;
            const token = try t.lx.peek();
            const ended = token.kind == .eof or token.symbol(src, ";") or (token.kind == .word and lexer.isStarter(token.text(src)));
            if (!ended) return error.Syntax;
            self.top().position = t.lx.position;
        }

        fn interpret(self: *Self, call: *const Call) anyerror!void {
            if (self.follow_identity) |table| {
                // Whatever comes of it, once is enough.
                self.follow_identity = null;
                self.followIdentity(call, table) catch {
                    self.forgetIdentity();
                    self.phase = .interpret;
                };
                return;
            }
            const frame = self.top();
            var lx: Lexer = .{ .source = frame.source, .position = frame.position };
            // What an error message reads its place from.
            _ = self.translation(call, frame.position);
            if (frame.declaring) {
                if (frame.again) |at| {
                    frame.again = null;
                    return self.declareItem(call, at);
                }
                if (try lx.takeSymbol(",")) return self.declareItem(call, lx.position);
                frame.declaring = false;
                try self.settle(self.translation(call, frame.position));
                return self.complete();
            }
            while (try lx.takeSymbol(";")) {}
            const token = try lx.peek();
            const src = frame.source;
            if (token.start != self.computed_for) self.computed_for = std.math.maxInt(usize);
            self.statement_at = token.start;
            self.verb = "";
            if (token.kind == .eof) return self.leaveFrame(0);
            var lowered: [16]u8 = undefined;
            const word = token.text(src);
            const verb: ?Verb = if (token.kind == .word and word.len <= lowered.len) blk: {
                for (word, 0..) |byte, index| lowered[index] = std.ascii.toLower(byte);
                break :blk std.meta.stringToEnum(Verb, lowered[0..word.len]);
            } else null;
            const known = verb orelse {
                // The first statement of a batch may be a bare procedure name.
                const t = self.translation(call, token.start);
                const before = std.mem.trim(u8, src[0..token.start], " \t\r\n;");
                if (before.len == 0 and (token.kind == .word or token.kind == .quoted)) {
                    self.exec_status = null;
                    return self.execName(call, t);
                }
                if (token.symbol(src, "(")) return self.data(call, .select);
                return error.Syntax;
            };
            if (self.shapes() and try self.passed(known, lx)) return;
            switch (known) {
                .select, .insert, .update, .delete, .merge, .with => return self.data(call, known),
                .create, .alter, .drop, .truncate => return self.definition(call, known),
                else => {},
            }
            const t = self.translation(call, token.end);
            switch (known) {
                .select, .insert, .update, .delete, .merge, .with, .create, .alter, .drop, .truncate => unreachable,
                .declare => {
                    frame.declaring = true;
                    return self.declareItem(call, token.end);
                },
                .set => return self.set(call, t),
                .@"if", .@"while" => {
                    try t.put("SELECT CASE WHEN");
                    try t.condition();
                    try t.put("THEN '1' ELSE '0' END");
                    frame.position = t.lx.position;
                    if (self.shapes()) return self.pushBlock(.then, self.statement_at);
                    return self.seal(call, if (known == .@"if") .condition else .loop_condition);
                },
                .begin => {
                    const following = try t.lx.peek();
                    if (blocks_of.beginsTransaction(src, following)) return self.beginTran(call, t);
                    const attempt = try t.lx.take("TRY");
                    try self.pushBlock(if (attempt) .attempt else .begin, t.lx.position);
                    frame.position = t.lx.position;
                },
                .end => {
                    const block = self.topBlock() orelse return error.Syntax;
                    const kind = block.kind;
                    switch (kind) {
                        .begin => {},
                        .attempt => {
                            try t.lx.expect("TRY");
                            try blocks_of.enterCatch(&t.lx);
                            try blocks_of.skipBlock(&t.lx, "CATCH", 0);
                        },
                        .handler => try t.lx.expect("CATCH"),
                        .then, .loop => return error.Syntax,
                    }
                    self.dropBlocks(self.block_count - 1);
                    frame.position = t.lx.position;
                    return self.complete();
                },
                .@"else" => return error.Syntax,
                .@"break", .@"continue" => return self.leaveLoop(call, known == .@"continue"),
                .@"return" => {
                    const following = try t.lx.peek();
                    if (following.kind == .eof or following.symbol(src, ";") or (following.kind == .word and lexer.isStarter(following.text(src)))) return self.leaveFrame(0);
                    try t.put("SELECT CAST ( CAST (");
                    try t.expression();
                    try t.put("AS integer ) AS text )");
                    try self.settle(t);
                    return self.seal(call, .returned);
                },
                .print => {
                    try t.put("SELECT ( CAST (");
                    const mark = call.scratch.out.len;
                    try t.expression();
                    try t.convertTo(mark, .{ .kind = .nvarchar, .length = -1 }, null, false, true);
                    try t.put("AS text ) )");
                    try self.settle(t);
                    return self.seal(call, .print);
                },
                .exec, .execute => return self.exec(call, t),
                .commit => return self.commitTran(call, t),
                .rollback => return self.rollbackTran(call, t),
                .save => return self.saveTran(call, t),
                .throw => return self.throw(call, t),
                .raiserror => return self.raiserrorStatement(call, t),
                .use => return self.useDatabase(call, t),
                .waitfor => return self.waitFor(call, t),
                .grant, .revoke => return self.grant(call, t, known == .grant),
                .goto => return t.unsupported("GOTO"),
                .deny => return t.unsupported("DENY (REVOKE what was granted instead)"),
                .open, .close, .deallocate, .fetch => return t.unsupported("A T-SQL cursor"),
                .checkpoint, .dbcc, .kill, .bulk, .backup, .restore, .reconfigure => {
                    var name: [lowered.len]u8 = undefined;
                    for (word, 0..) |byte, index| name[index] = std.ascii.toUpper(byte);
                    return t.unsupported(name[0..word.len]);
                },
            }
        }

        /// While only the shapes of answers are told: reads over a statement
        /// that has none. `lx` stands before its first word.
        fn passed(self: *Self, known: Verb, lx: Lexer) anyerror!bool {
            const frame = self.top();
            var look = lx;
            _ = try look.next();
            switch (known) {
                .create, .alter, .drop, .truncate, .grant, .revoke => {
                    if (known == .create or known == .alter) {
                        if (try look.take("OR")) try look.expect("ALTER");
                        if (try look.take("PROCEDURE") or try look.take("PROC")) frame.position = frame.source.len;
                    }
                    try self.passOver();
                    try self.complete();
                    self.count = null;
                    self.phase = .done;
                    return true;
                },
                .begin => if (!blocks_of.beginsTransaction(frame.source, try look.peek())) return false,
                .print, .throw, .raiserror, .waitfor, .commit, .rollback, .save, .@"return", .@"break", .@"continue" => {},
                else => return false,
            }
            try self.passOver();
            try self.complete();
            return true;
        }

        fn leaveLoop(self: *Self, call: *const Call, again: bool) anyerror!void {
            const frame = self.top();
            while (self.topBlock()) |block| {
                const kind = block.kind;
                const at = block.start;
                self.dropBlocks(self.block_count - 1);
                if (kind != .loop) continue;
                frame.position = at;
                if (again) return;
                var lx: Lexer = .{ .source = frame.source, .position = at };
                try blocks_of.skipStatement(&lx, 0);
                frame.position = lx.position;
                return self.complete();
            }
            return self.refuse(call, 135, 15, 1, "Cannot use a BREAK or CONTINUE statement outside the scope of a WHILE statement.", .{});
        }

        // ---- SELECT, INSERT, UPDATE, DELETE, MERGE ------------------------------

        /// SET IMPLICIT_TRANSACTIONS ON: does this statement open one?
        fn implicit(self: *Self, call: *const Call, verb: Verb) anyerror!bool {
            if (!self.implicit_transactions or self.trancount != 0) return false;
            if (verb == .select) {
                // Only one that reads a table.
                var lx: Lexer = .{ .source = self.top().source, .position = self.statement_at };
                try blocks_of.skipStatement(&lx, 0);
                const end = lx.position;
                lx.position = self.statement_at;
                const reads = while (lx.position < end) {
                    if ((try lx.next()).is(lx.source, "FROM")) break true;
                } else false;
                if (!reads) return false;
            }
            try self.command(call, self.isolation.begin(), .begin_implicit);
            return true;
        }

        fn mayWrite(self: *Self, call: *const Call) anyerror!void {
            if (self.doomed) return self.refuse(call, 3930, 16, 1, "The current transaction cannot be committed and cannot support operations that write to the log file. Roll back the transaction.", .{});
        }

        fn data(self: *Self, call: *const Call, verb: Verb) anyerror!void {
            if (!self.shapes()) {
                if (try self.implicit(call, verb)) return;
                if (verb != .select and verb != .with) try self.mayWrite(call);
            }
            const t = self.translation(call, self.statement_at);
            const outcome = try t.statement();
            self.verb = switch (verb) {
                .insert => "INSERT",
                .update => "UPDATE",
                .delete => "DELETE",
                .merge => "MERGE",
                else => if (outcome.inserted != null) "INSERT" else "UPDATE",
            };
            try self.settle(t);
            if (self.shapes() and (outcome.targets != 0 or (!self.undeclared and (outcome.into or !outcome.rows)))) {
                // Nothing to describe, and nothing is written.
                self.rowcount = 0;
                self.count = null;
                try self.complete();
                self.phase = .done;
                return;
            }
            if (outcome.targets != 0) {
                self.target_count = outcome.targets;
                for (t.targets[0..outcome.targets], 0..) |token, index| {
                    const name = token.text(t.lx.source)[1..];
                    const found = self.find(name) orelse {
                        self.missing.set(name);
                        return error.UndeclaredVariable;
                    };
                    self.targets[index] = @intCast(found);
                }
                return self.seal(call, .select_into_variables);
            }
            if (!self.shapes() and (outcome.into or (verb == .with and !outcome.rows))) try self.mayWrite(call);
            const browsed = self.no_browsetable or t.browse;
            try self.seal(call, if (outcome.into) .into else if (outcome.rows) .rows else .dml);
            self.browse = browsed;
            if (outcome.into) self.mode = .plain;
            self.inserted = outcome.inserted;
        }

        fn followIdentity(self: *Self, call: *const Call, table: usize) anyerror!void {
            const t = self.translation(call, 0);
            const host = &call.scratch.host;
            var index: usize = 0;
            const column = while (host.column(table, index)) |item| : (index += 1) {
                if (item.identity) break item;
            } else return;
            const name: translate.Object = .{ .schema = host.tableSchema(table), .name = host.tableName(table) };
            // The farthest value of the table, when the sequence is not there
            // yet; one below the seed does not count, as in SQL Server.
            try t.put("SELECT setval ( CAST ( _s.s AS regclass ) , _s.m ) FROM ( SELECT _q.seqrelid AS s , _q.seqincrement AS i , _q.seqstart AS f , _q.seqmin AS a , _q.seqmax AS z , pg_sequence_last_value ( CAST ( _q.seqrelid AS regclass ) ) AS l ,");
            try t.put("CASE WHEN _q.seqincrement > 0 THEN");
            try self.farthest(call, t, name, column.name, "max");
            try t.put("ELSE");
            try self.farthest(call, t, name, column.name, "min");
            try t.put("END AS m FROM pg_catalog.pg_sequence _q WHERE _q.seqrelid = CAST ( CAST ( pg_get_serial_sequence (");
            try t.quotedObject(name, name.name);
            try t.put(",");
            try call.scratch.out.string(column.name);
            try t.put(") AS regclass ) AS oid ) ) _s WHERE _s.m BETWEEN _s.a AND _s.z AND");
            try t.put("( ( _s.i > 0 AND _s.m > COALESCE ( _s.l , _s.f - 1 ) ) OR ( _s.i < 0 AND _s.m < COALESCE ( _s.l , _s.f + 1 ) ) )");
            return self.seal(call, .identity);
        }

        /// ( SELECT max or min of the column, as bigint )
        fn farthest(self: *Self, call: *const Call, t: *Translation, name: translate.Object, column: []const u8, function: []const u8) anyerror!void {
            _ = self;
            try t.put("( SELECT CAST (");
            try t.put(function);
            try t.put("(");
            try call.scratch.out.name(column);
            try t.put(") AS bigint ) FROM");
            try t.tableName(name);
            try t.put(")");
        }

        // ---- definitions -----------------------------------------------------

        fn definition(self: *Self, call: *const Call, verb: Verb) anyerror!void {
            if (try self.implicit(call, verb)) return;
            try self.mayWrite(call);
            self.verb = switch (verb) {
                .create => "CREATE",
                .alter => "ALTER",
                .drop => "DROP",
                else => "TRUNCATE",
            };
            const src = self.top().source;
            var look: Lexer = .{ .source = src, .position = self.statement_at };
            _ = try look.next();
            var either = false;
            if (verb == .create and try look.take("OR")) {
                try look.expect("ALTER");
                either = true;
            }
            if (verb == .create or verb == .alter) if (try look.take("PROCEDURE") or try look.take("PROC")) return self.createProcedure(call, look.position);
            const t = self.translation(call, self.statement_at);
            const kind = try Ddl.statement(t);
            if (kind == .probe) return self.seal(call, .probe);
            try self.settle(t);
            return self.seal(call, .definition);
        }

        /// CREATE / ALTER PROCEDURE: is there one of that name?
        fn createProcedure(self: *Self, call: *const Call, position: usize) anyerror!void {
            const before = std.mem.trim(u8, self.top().source[0..self.statement_at], " \t\r\n;");
            if (before.len != 0 and !comments(before)) return self.refuse(call, 111, 15, 1, "'CREATE/ALTER PROCEDURE' must be the first statement in a query batch.", .{});
            const t = self.translation(call, position);
            var buffer: translate.NameBuffer = undefined;
            const name = try t.object(&buffer);
            try t.checkDatabase(name);
            if (Translation.temporary(name)) return t.unsupported("A temporary procedure");
            // Its body is read when it runs; what cannot be read is told now.
            var lx: Lexer = .{ .source = t.lx.source, .position = t.lx.position };
            try toBody(&lx);
            blocks_of.check(&lx) catch |err| {
                t.lx.position = lx.position;
                return err;
            };
            try t.put("SELECT name FROM sys.tsql_modules WHERE");
            try Ddl.moduleKey(t, name, "P");
            return self.seal(call, .module_exists);
        }

        /// Only comments and spaces?
        fn comments(text: []const u8) bool {
            const lx: Lexer = .{ .source = text };
            const token = lx.peek() catch return false;
            return token.kind == .eof;
        }

        /// From a procedure's name over its parameters and options, past AS.
        fn toBody(lx: *Lexer) anyerror!void {
            const src = lx.source;
            var parameter = false;
            while (true) {
                const token = try lx.next();
                if (token.kind == .eof) return error.Syntax;
                if (token.symbol(src, "(") and !parameter) {
                    // A list in parentheses, or a type's length.
                    _ = try lx.skipGroup();
                }
                // `@name AS type` is not the body's AS.
                if (token.is(src, "AS") and !parameter) return;
                // WITH EXECUTE AS OWNER.
                if (token.is(src, "EXECUTE") or token.is(src, "EXEC")) {
                    _ = try lx.take("AS");
                    _ = try lx.next();
                }
                parameter = token.kind == .variable;
            }
        }

        fn keepProcedure(self: *Self, call: *const Call, known: bool) anyerror!void {
            const src = self.top().source;
            var look: Lexer = .{ .source = src, .position = self.statement_at };
            const altering = (try look.next()).is(src, "ALTER");
            const either = try look.take("OR");
            if (either) try look.expect("ALTER");
            _ = try look.next();
            const t = self.translation(call, look.position);
            var buffer: translate.NameBuffer = undefined;
            const name = try t.object(&buffer);
            if (known and !altering and !either) return self.refuse(call, 2714, 16, 3, "There is already an object named '{s}' in the database.", .{name.name});
            if (!known and altering) return self.refuse(call, 208, 16, 6, "Invalid object name '{s}'.", .{name.name});
            try Ddl.keepModule(t, name, "P", src[self.statement_at..]);
            self.top().position = src.len;
            return self.seal(call, .definition);
        }

        fn grant(self: *Self, call: *const Call, t: *Translation, giving: bool) anyerror!void {
            try self.mayWrite(call);
            const src = t.lx.source;
            try t.put(if (giving) "GRANT" else "REVOKE");
            while (true) {
                const token = try t.lx.next();
                if (token.is(src, "ON")) break;
                const allowed = for ([_][]const u8{ "SELECT", "INSERT", "UPDATE", "DELETE", "REFERENCES", "ALL" }) |word| {
                    if (token.is(src, word)) break true;
                } else token.symbol(src, ",") or token.symbol(src, "(") or token.symbol(src, ")") or token.kind == .quoted;
                if (!allowed) return t.unsupported("GRANT or REVOKE of this permission");
                if (token.kind == .quoted) try t.columnName(null, token) else try t.put(token.text(src));
            }
            try t.put("ON");
            if (try t.lx.take("OBJECT")) try t.lx.expectSymbol("::");
            if (try t.lx.take("SCHEMA")) return t.unsupported("GRANT or REVOKE on a schema");
            var buffer: translate.NameBuffer = undefined;
            const name = try t.object(&buffer);
            try t.tableName(name);
            if (giving) try t.lx.expect("TO") else if (!try t.lx.take("TO")) try t.lx.expect("FROM");
            try t.put(if (giving) "TO" else "FROM");
            while (true) {
                try t.columnName(null, try t.identifier());
                if (!try t.lx.takeSymbol(",")) break;
                try t.put(",");
            }
            if (giving and try t.lx.take("WITH")) {
                try t.lx.expect("GRANT");
                try t.lx.expect("OPTION");
                try t.put("WITH GRANT OPTION");
            }
            try self.settle(t);
            return self.seal(call, .definition);
        }

        // ---- DECLARE and SET ---------------------------------------------------

        fn declareItem(self: *Self, call: *const Call, position: usize) anyerror!void {
            const frame = self.top();
            const t = self.translation(call, position);
            const src = t.lx.source;
            const token = try t.lx.next();
            if (token.kind != .variable) {
                if ((try t.lx.peek()).is(src, "CURSOR")) return t.unsupported("A T-SQL cursor");
                return error.Syntax;
            }
            const name = token.text(src)[1..];
            _ = try t.lx.take("AS");
            if (try t.lx.take("TABLE")) {
                const kind = try Ddl.createTable(t, .{ .name = name, .variable = true });
                if (kind == .probe) {
                    frame.again = position;
                    return self.seal(call, .probe);
                }
                self.computed_for = std.math.maxInt(usize);
                frame.position = t.lx.position;
                return self.seal(call, .quiet);
            }
            if (try t.lx.take("CURSOR")) return t.unsupported("A T-SQL cursor");
            const spec = try tsql_types.parse(&t.lx);
            const index = if (self.find(name)) |known| blk: {
                // A loop comes by again: the variable and its value stay.
                if (self.variables[known].declared != token.start) return self.refuse(call, 134, 15, 2, "The variable name '@{s}' has already been declared. Variable names must be unique within a query batch or stored procedure.", .{name});
                break :blk known;
            } else try self.addVariable(self.frame_count - 1, name, spec, token.start);
            if (!try t.lx.takeSymbol("=")) {
                frame.position = t.lx.position;
                return;
            }
            try self.valueOf(t, spec, null);
            frame.position = t.lx.position;
            if (self.shapes()) return;
            self.targets[0] = @intCast(index);
            self.target_count = 1;
            return self.seal(call, .assign);
        }

        /// SELECT of the expression that follows, as text of `spec`.
        fn valueOf(self: *Self, t: *Translation, spec: Spec, combined: ?struct { target: Token, operator: u8 }) anyerror!void {
            _ = self;
            try t.put("SELECT ( CAST (");
            const mark = t.out.len;
            if (combined) |item| try t.compound(item.target, null, item.operator) else try t.expression();
            try t.convertTo(mark, spec, null, false, true);
            try t.put("AS text ) )");
        }

        fn set(self: *Self, call: *const Call, t: *Translation) anyerror!void {
            const src = t.lx.source;
            const token = try t.lx.next();
            if (token.kind != .variable) return self.setOption(call, t, token);
            const name = token.text(src)[1..];
            const index = self.find(name) orelse {
                self.missing.set(name);
                return error.UndeclaredVariable;
            };
            const operator = try t.lx.next();
            const text = operator.text(src);
            const spec = self.variables[index].spec;
            if (operator.symbol(src, "=")) {
                if (try t.peekIs("CURSOR")) return t.unsupported("A T-SQL cursor");
                try self.valueOf(t, spec, null);
            } else if (operator.kind == .symbol and text.len == 2 and text[1] == '=' and std.mem.indexOfScalar(u8, "+-*/%&|^", text[0]) != null) {
                try self.valueOf(t, spec, .{ .target = token, .operator = text[0] });
            } else return error.Syntax;
            try self.settle(t);
            if (self.shapes()) return self.complete();
            self.targets[0] = @intCast(index);
            self.target_count = 1;
            return self.seal(call, .assign);
        }

        const Option = enum {
            nocount, xact_abort, implicit_transactions, transaction, identity_insert, lock_timeout, datefirst, dateformat, language, textsize, rowcount,
            ansi_nulls, quoted_identifier, ansi_padding, ansi_warnings, ansi_defaults, ansi_null_dflt_on, ansi_null_dflt_off, arithabort, arithignore, concat_null_yields_null, numeric_roundabort,
            cursor_close_on_commit, deadlock_priority, statistics, showplan_all, showplan_text, showplan_xml, fmtonly, noexec, parseonly, no_browsetable, remote_proc_transactions,
        };

        fn optionOf(token: Token, src: []const u8) ?Option {
            var lowered: [32]u8 = undefined;
            const word = token.text(src);
            if (token.kind != .word or word.len > lowered.len) return null;
            for (word, 0..) |byte, index| lowered[index] = std.ascii.toLower(byte);
            return std.meta.stringToEnum(Option, lowered[0..word.len]);
        }

        fn setOption(self: *Self, call: *const Call, t: *Translation, first: Token) anyerror!void {
            const src = t.lx.source;
            const option = optionOf(first, src) orelse return t.unsupported("This SET option");
            if (self.shapes() and (option == .identity_insert or option == .lock_timeout)) {
                // What it would change outlives a preview.
                try self.passOver();
                return self.complete();
            }
            switch (option) {
                .transaction => {
                    try t.lx.expect("ISOLATION");
                    try t.lx.expect("LEVEL");
                    if (try t.lx.take("READ")) {
                        // UNCOMMITTED may read what COMMITTED does.
                        if (!try t.lx.take("COMMITTED")) try t.lx.expect("UNCOMMITTED");
                        self.isolation = .read_committed;
                    } else if (try t.lx.take("REPEATABLE")) {
                        try t.lx.expect("READ");
                        self.isolation = .repeatable_read;
                    } else if (try t.lx.take("SNAPSHOT")) {
                        self.isolation = .repeatable_read;
                    } else {
                        try t.lx.expect("SERIALIZABLE");
                        self.isolation = .serializable;
                    }
                },
                .identity_insert => {
                    var buffer: translate.NameBuffer = undefined;
                    const name = try t.object(&buffer);
                    const table = t.lookup(name) orelse return self.refuse(call, 1088, 16, 11, "Cannot find the object \"{s}\" because it does not exist or you do not have permissions.", .{name.name});
                    if (try onOff(t)) {
                        if (self.identity_insert) |other| if (other != table) return self.refuse(call, 8107, 16, 1, "IDENTITY_INSERT is already ON for table '{s}'. Cannot perform SET operation for table '{s}'.", .{ call.scratch.host.tableName(other), name.name });
                        self.identity_insert = table;
                    } else if (self.identity_insert != null and self.identity_insert.? == table) self.identity_insert = null;
                },
                .lock_timeout => {
                    self.lock_timeout = try self.wholeNumber(t);
                    try self.settle(t);
                    if (call.conn.in_transaction) self.ready = false;
                    var buffer: [48]u8 = undefined;
                    return self.command(call, self.lockTimeoutText(&buffer), .quiet);
                },
                .datefirst => if (try self.wholeNumber(t) != 7) return t.unsupported("SET DATEFIRST other than 7"),
                .dateformat => {
                    const token = try t.lx.next();
                    if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, token.text(src), "'N"), "mdy")) return t.unsupported("SET DATEFORMAT other than mdy");
                },
                .language => {
                    const token = try t.lx.next();
                    const wanted = std.mem.trim(u8, token.text(src), "'[]\"");
                    if (!std.ascii.eqlIgnoreCase(wanted, "us_english") and !std.ascii.eqlIgnoreCase(wanted, "english")) return t.unsupported("SET LANGUAGE other than us_english");
                },
                // 0 is the default of 4096 bytes, a negative one no limit.
                .textsize => {
                    const size = try self.wholeNumber(t);
                    self.text_size = if (size < 0) std.math.maxInt(i32) else if (size == 0) 4096 else size;
                },
                .rowcount => if (try self.wholeNumber(t) != 0) return t.unsupported("SET ROWCOUNT (use TOP)"),
                .deadlock_priority => _ = try t.lx.next(),
                .statistics => {
                    _ = try t.identifier();
                    if (try onOff(t)) return t.unsupported("SET STATISTICS ON");
                },
                else => {
                    var chosen: [16]Option = undefined;
                    chosen[0] = option;
                    var count: usize = 1;
                    while (try t.lx.takeSymbol(",")) {
                        if (count == chosen.len) return error.TooManyItems;
                        chosen[count] = optionOf(try t.lx.next(), src) orelse return t.unsupported("This SET option");
                        count += 1;
                    }
                    const on = try onOff(t);
                    for (chosen[0..count]) |item| switch (item) {
                        .nocount => self.nocount = on,
                        .xact_abort => self.xact_abort = on,
                        .implicit_transactions => self.implicit_transactions = on,
                        // What this server always does.
                        .ansi_nulls, .quoted_identifier, .ansi_padding, .concat_null_yields_null => if (!on) return t.unsupported("SET ANSI_NULLS, QUOTED_IDENTIFIER, ANSI_PADDING or CONCAT_NULL_YIELDS_NULL OFF"),
                        .ansi_warnings, .ansi_defaults, .ansi_null_dflt_on => if (!on) return t.unsupported("SET ANSI_WARNINGS, ANSI_DEFAULTS or ANSI_NULL_DFLT_ON OFF"),
                        // Without a meaning while ANSI_WARNINGS is ON.
                        .arithabort, .remote_proc_transactions => {},
                        .cursor_close_on_commit => self.close_cursors = on,
                        .no_browsetable => self.no_browsetable = on,
                        .fmtonly => self.format_only = on,
                        .ansi_null_dflt_off, .numeric_roundabort, .arithignore, .showplan_all, .showplan_text, .showplan_xml, .noexec, .parseonly => if (on) return t.unsupported("This SET option ON"),
                        else => return error.Syntax,
                    };
                },
            }
            try self.settle(t);
            self.rowcount = 0;
            self.error_number = 0;
            return self.complete();
        }

        fn onOff(t: *Translation) anyerror!bool {
            if (try t.lx.take("ON")) return true;
            try t.lx.expect("OFF");
            return false;
        }

        fn wholeNumber(self: *Self, t: *Translation) anyerror!i32 {
            const negative = try t.lx.takeSymbol("-");
            const token = try t.lx.next();
            const src = t.lx.source;
            const text = switch (token.kind) {
                .integer => token.text(src),
                .variable => blk: {
                    const name = token.text(src)[1..];
                    const index = self.find(name) orelse {
                        self.missing.set(name);
                        return error.UndeclaredVariable;
                    };
                    break :blk self.textOf(index) orelse return error.Syntax;
                },
                else => return error.Syntax,
            };
            const wanted = std.fmt.parseInt(i32, text, 10) catch return error.Syntax;
            return if (negative) -wanted else wanted;
        }

        // ---- transactions ------------------------------------------------------

        /// TRAN[SACTION] [name | @variable].
        fn tranName(self: *Self, t: *Translation, out: []u8) anyerror![]const u8 {
            const src = t.lx.source;
            if (!try t.lx.take("TRANSACTION") and !try t.lx.take("TRAN")) {
                _ = try t.lx.take("WORK");
                return "";
            }
            const token = try t.lx.peek();
            if (token.kind == .variable) {
                _ = try t.lx.next();
                const name = token.text(src)[1..];
                const index = self.find(name) orelse {
                    self.missing.set(name);
                    return error.UndeclaredVariable;
                };
                const text = clip(self.textOf(index) orelse "", @min(out.len, 32));
                @memcpy(out[0..text.len], text);
                return out[0..text.len];
            }
            if (token.kind != .quoted and (token.kind != .word or lexer.isStarter(token.text(src)) or token.is(src, "WITH"))) return "";
            _ = try t.lx.next();
            return clip(try lexer.nameOf(token, src, out), 32);
        }

        fn beginTran(self: *Self, call: *const Call, t: *Translation) anyerror!void {
            if (try t.peekIs("DISTRIBUTED")) return t.unsupported("BEGIN DISTRIBUTED TRANSACTION");
            var buffer: [translate.name_bytes]u8 = undefined;
            const name = try self.tranName(t, &buffer);
            if (try t.lx.take("WITH")) {
                try t.lx.expect("MARK");
                if ((try t.lx.peek()).kind == .string) _ = try t.lx.next();
            }
            try self.settle(t);
            if (self.doomed) return self.refuse(call, 3930, 16, 1, "The current transaction cannot be committed and cannot support operations that write to the log file. Roll back the transaction.", .{});
            if (self.trancount != 0) {
                self.trancount += 1;
                self.rowcount = 0;
                self.error_number = 0;
                return self.complete();
            }
            self.tran_name.set(name);
            return self.command(call, self.isolation.begin(), .begin_tran);
        }

        fn commitTran(self: *Self, call: *const Call, t: *Translation) anyerror!void {
            var buffer: [translate.name_bytes]u8 = undefined;
            // SQL Server does not look at the name either.
            _ = try self.tranName(t, &buffer);
            if (try t.lx.take("WITH")) {
                try t.lx.expectSymbol("(");
                _ = try t.lx.skipGroup();
            }
            try self.settle(t);
            if (self.trancount == 0) return self.refuse(call, 3902, 16, 1, "The COMMIT TRANSACTION request has no corresponding BEGIN TRANSACTION.", .{});
            if (self.doomed) return self.refuse(call, 3930, 16, 1, "The current transaction cannot be committed and cannot support operations that write to the log file. Roll back the transaction.", .{});
            if (self.trancount > 1) {
                self.trancount -= 1;
                self.rowcount = 0;
                self.error_number = 0;
                return self.complete();
            }
            return self.command(call, "COMMIT", .commit_tran);
        }

        fn rollbackTran(self: *Self, call: *const Call, t: *Translation) anyerror!void {
            var buffer: [translate.name_bytes]u8 = undefined;
            const name = try self.tranName(t, &buffer);
            try self.settle(t);
            if (self.trancount == 0) return self.refuse(call, 3903, 16, 1, "The ROLLBACK TRANSACTION request has no corresponding BEGIN TRANSACTION.", .{});
            if (self.doomed) {
                if (name.len != 0 and !std.mem.eql(u8, name, self.tran_name.slice())) return self.refuse(call, 3931, 16, 1, "The current transaction cannot be committed and cannot be rolled back to a savepoint. Roll back the entire transaction.", .{});
                self.doomed = false;
                self.trancount = 0;
                self.tran_name = .{};
                self.rowcount = 0;
                self.error_number = 0;
                self.prepareAfterRollback(call);
                return self.complete();
            }
            if (name.len == 0 or std.mem.eql(u8, name, self.tran_name.slice())) return self.command(call, "ROLLBACK", .rollback_tran);
            try t.put("ROLLBACK TO SAVEPOINT");
            try call.scratch.out.name(name);
            try self.seal(call, .savepoint);
        }

        fn saveTran(self: *Self, call: *const Call, t: *Translation) anyerror!void {
            var buffer: [translate.name_bytes]u8 = undefined;
            const name = try self.tranName(t, &buffer);
            if (name.len == 0) return error.Syntax;
            try self.settle(t);
            if (self.trancount == 0) return self.refuse(call, 628, 16, 0, "Cannot issue SAVE TRANSACTION when there is no active transaction.", .{});
            try self.mayWrite(call);
            try t.put("SAVEPOINT");
            try call.scratch.out.name(name);
            try self.seal(call, .savepoint);
        }

        // ---- THROW, RAISERROR, USE, WAITFOR ------------------------------------

        fn throw(self: *Self, call: *const Call, t: *Translation) anyerror!void {
            const src = t.lx.source;
            const token = try t.lx.peek();
            if (token.kind == .eof or token.symbol(src, ";") or (token.kind == .word and lexer.isStarter(token.text(src)))) {
                if (self.caught_count == 0) return self.refuse(call, 10704, 15, 1, "To rethrow an error, a THROW statement must be used inside a CATCH block. Insert the THROW statement inside a CATCH block, or add error parameters to the THROW statement.", .{});
                self.failure = self.caught[self.caught_count - 1];
                self.raise(call, .batch);
                return;
            }
            const wanted = try self.wholeNumber(t);
            try t.lx.expectSymbol(",");
            const message = try self.constant(call, t) orelse "";
            try t.lx.expectSymbol(",");
            const state = try self.wholeNumber(t);
            try self.settle(t);
            if (wanted < 50000) return self.refuse(call, 35100, 16, 10, "Error number {d} in the THROW statement is outside the valid range. Specify an error number in the valid range of 50000 to 2147483647.", .{wanted});
            self.failure = .{ .number = wanted, .severity = 16, .state = @intCast(std.math.clamp(state, 0, 255)) };
            self.failure.message.set(message);
            self.raise(call, .batch);
        }

        /// A constant or variable as text, null for NULL.
        fn constant(self: *Self, call: *const Call, t: *Translation) anyerror!?[]const u8 {
            var argument: Argument = .{};
            argument.negative = try t.lx.takeSymbol("-");
            argument.value = try t.lx.next();
            return self.argumentText(&argument, t.lx.source, self.frame_count - 1, &call.scratch.value);
        }

        fn raiserrorStatement(self: *Self, call: *const Call, t: *Translation) anyerror!void {
            const src = t.lx.source;
            self.verb = "RAISERROR";
            try t.lx.expectSymbol("(");
            const format_token: Argument = .{ .value = try t.lx.next() };
            try t.lx.expectSymbol(",");
            const severity = try self.wholeNumber(t);
            try t.lx.expectSymbol(",");
            const state = try self.wholeNumber(t);
            const arguments = &call.scratch.arguments;
            var count: usize = 0;
            while (try t.lx.takeSymbol(",")) {
                if (count == 20) return error.TooManyItems;
                arguments[count] = .{};
                arguments[count].negative = try t.lx.takeSymbol("-");
                arguments[count].value = try t.lx.next();
                count += 1;
            }
            try t.lx.expectSymbol(")");
            if (try t.lx.take("WITH")) while (true) {
                _ = try t.identifier();
                if (!try t.lx.takeSymbol(",")) break;
            };
            try self.settle(t);
            if (severity > 18 or severity < 0) return self.refuse(call, 2754, 16, 1, "Error severity levels greater than 18 can only be specified by members of the sysadmin role, using the WITH LOG option.", .{});
            const by_number = format_token.value.kind == .integer or (format_token.value.kind == .variable and blk: {
                const spec = call.scratch.host.variableSpec(format_token.value.text(src)[1..]) orelse break :blk false;
                break :blk spec.kind.integral();
            });
            const scratch = &call.scratch.value;
            const format = try self.argumentText(&format_token, src, self.frame_count - 1, scratch[0 .. scratch.len / 2]) orelse "";
            if (by_number) return self.refuse(call, 18054, 16, 1, "Error {s}, severity {d}, state {d} was raised, but no message with that error number was found in sys.messages.", .{ format, severity, state });
            self.failure = .{ .number = 50000, .severity = @intCast(severity), .state = @intCast(std.math.clamp(state, 0, 255)) };
            try self.formatMessage(format, arguments[0..count], src, scratch[scratch.len / 2 ..]);
            if (severity > 10) return self.raise(call, .statement);
            self.failure.line = self.line();
            self.failure.procedure = self.procedure();
            self.rowcount = 0;
            self.error_number = 0;
            try self.complete();
            self.phase = .message;
        }

        /// RAISERROR's %s %d %i %u %o %x %X, with -, 0, width and precision.
        fn formatMessage(self: *Self, format: []const u8, arguments: []const Argument, src: []const u8, scratch: []u8) anyerror!void {
            const message = &self.failure.message;
            var used: usize = 0;
            var following: usize = 0;
            var index: usize = 0;
            while (index < format.len) {
                if (format[index] != '%' or index + 1 == format.len) {
                    append(message, &used, format[index..][0..1]);
                    index += 1;
                    continue;
                }
                index += 1;
                if (format[index] == '%') {
                    append(message, &used, "%");
                    index += 1;
                    continue;
                }
                var left = false;
                var zero = false;
                while (index < format.len and std.mem.indexOfScalar(u8, "-+0 #", format[index]) != null) : (index += 1) {
                    if (format[index] == '-') left = true;
                    if (format[index] == '0') zero = true;
                }
                var width: usize = 0;
                while (index < format.len and std.ascii.isDigit(format[index])) : (index += 1) width = @min(width * 10 + (format[index] - '0'), 400);
                var precision: ?usize = null;
                if (index < format.len and format[index] == '.') {
                    index += 1;
                    var digits: usize = 0;
                    while (index < format.len and std.ascii.isDigit(format[index])) : (index += 1) digits = @min(digits * 10 + (format[index] - '0'), 400);
                    precision = digits;
                }
                // l, h and I64 only name a size.
                while (index < format.len and (format[index] == 'l' or format[index] == 'h')) index += 1;
                if (std.mem.startsWith(u8, format[index..], "I64")) index += 3;
                if (index == format.len) break;
                const kind = format[index];
                index += 1;
                const supplied = if (following < arguments.len) try self.argumentText(&arguments[following], src, self.frame_count - 1, scratch) else null;
                following += 1;
                var digits_buffer: [32]u8 = undefined;
                var shown: []const u8 = supplied orelse "(null)";
                if (supplied) |text| switch (kind) {
                    's' => if (precision) |most| {
                        shown = clip(text, most);
                    },
                    'd', 'i', 'u' => {},
                    'o', 'x', 'X' => {
                        const wanted = std.fmt.parseInt(i64, text, 10) catch 0;
                        const bits: u64 = @bitCast(wanted);
                        shown = switch (kind) {
                            'o' => std.fmt.bufPrint(&digits_buffer, "{o}", .{bits}) catch unreachable,
                            'x' => std.fmt.bufPrint(&digits_buffer, "{x}", .{bits}) catch unreachable,
                            else => std.fmt.bufPrint(&digits_buffer, "{X}", .{bits}) catch unreachable,
                        };
                    },
                    else => {
                        self.failure = .{ .number = 2787 };
                        self.failure.message.print("Invalid format specification: '%{c}'.", .{kind});
                        return error.Described;
                    },
                };
                const fill = width -| shown.len;
                if (!left) for (0..fill) |_| append(message, &used, if (zero and kind != 's') "0" else " ");
                append(message, &used, shown);
                if (left) for (0..fill) |_| append(message, &used, " ");
            }
            message.len = used;
        }

        fn append(message: *errors.Text(errors.message_bytes), used: *usize, text: []const u8) void {
            const length = @min(text.len, message.bytes.len - used.*);
            @memcpy(message.bytes[used.*..][0..length], text[0..length]);
            used.* += length;
        }

        fn useDatabase(self: *Self, call: *const Call, t: *Translation) anyerror!void {
            var buffer: [translate.name_bytes]u8 = undefined;
            const name = try lexer.nameOf(try t.identifier(), t.lx.source, &buffer);
            try self.settle(t);
            if (!std.ascii.eqlIgnoreCase(name, call.conn.databaseName())) return self.refuse(call, 911, 16, 1, "Database '{s}' does not exist here: a connection stays in the database it logged in to ('{s}').", .{ name, call.conn.databaseName() });
            return self.complete();
        }

        fn waitFor(self: *Self, call: *const Call, t: *Translation) anyerror!void {
            if (!try t.lx.take("DELAY")) return t.unsupported("WAITFOR TIME or WAITFOR (statement)");
            const text = std.mem.trim(u8, try self.constant(call, t) orelse "", " ");
            try self.settle(t);
            var seconds: f64 = 0;
            var parts = std.mem.splitScalar(u8, text, ':');
            var count: usize = 0;
            while (parts.next()) |part| : (count += 1) {
                const amount = std.fmt.parseFloat(f64, part) catch return self.refuse(call, 148, 15, 1, "Incorrect time syntax in time string '{s}' used with WAITFOR.", .{text});
                seconds = seconds * 60 + amount;
            }
            // hh:mm, or hh:mm:ss.
            if (count == 2) seconds *= 60;
            if (count < 2 or count > 3 or !(seconds >= 0 and seconds < 86400)) return self.refuse(call, 148, 15, 1, "Incorrect time syntax in time string '{s}' used with WAITFOR.", .{text});
            try t.put("SELECT pg_sleep (");
            try call.scratch.out.print(" {d:.3} )", .{seconds});
            return self.seal(call, .wait);
        }

        // ---- EXEC --------------------------------------------------------------

        fn exec(self: *Self, call: *const Call, t: *Translation) anyerror!void {
            const src = t.lx.source;
            self.exec_status = null;
            if (try t.lx.takeSymbol("(")) {
                // EXEC ('text' + @more)
                try t.put("SELECT ( CAST (");
                const mark = call.scratch.out.len;
                try t.expression();
                try t.convertTo(mark, .{ .kind = .nvarchar, .length = -1 }, null, false, true);
                try t.put("AS text ) )");
                try t.lx.expectSymbol(")");
                if (try t.peekIs("AT")) return t.unsupported("EXEC ... AT a linked server");
                try self.settle(t);
                return self.seal(call, .dynamic);
            }
            const token = try t.lx.peek();
            if (token.kind == .variable) {
                _ = try t.lx.next();
                const name = token.text(src)[1..];
                const index = self.find(name) orelse {
                    self.missing.set(name);
                    return error.UndeclaredVariable;
                };
                if (!try t.lx.takeSymbol("=")) return t.unsupported("EXEC @procedure_name");
                self.exec_status = index;
            }
            return self.execName(call, t);
        }

        const Builtin = enum {
            sp_executesql, sp_rename, sp_addextendedproperty, sp_updateextendedproperty, sp_dropextendedproperty,
            sp_getapplock, sp_releaseapplock, sp_set_session_context, sp_unprepare, sp_cursorunprepare,
        };

        /// EXEC from the procedure's name on.
        fn execName(self: *Self, call: *const Call, t: *Translation) anyerror!void {
            var buffer: translate.NameBuffer = undefined;
            const name = try t.object(&buffer);
            self.exec_at = t.lx.position;
            const arguments = try readArguments(&t.lx, &call.scratch.arguments);
            try self.settle(t);
            self.exec_name.set(name.name);
            var lowered: [32]u8 = undefined;
            if (name.name.len <= lowered.len) {
                for (name.name, 0..) |byte, index| lowered[index] = std.ascii.toLower(byte);
                const plain = lowered[0..name.name.len];
                if (std.meta.stringToEnum(Builtin, plain)) |known| return self.builtin(call, t, known, arguments);
                for (&catalog.procedures_list) |*item| if (std.mem.eql(u8, item.name, plain)) return self.catalogProcedure(call, item, arguments);
            }
            if (!self.hasSys(call.conn)) return self.noProcedure(call);
            try t.checkDatabase(name);
            try t.put("SELECT definition , name FROM sys.tsql_modules WHERE");
            try Ddl.moduleKey(t, name, "P");
            return self.seal(call, .module);
        }

        fn noProcedure(self: *Self, call: *const Call) anyerror!void {
            return self.refuse(call, 2812, 16, 62, "Could not find stored procedure '{s}'.", .{self.exec_name.slice()});
        }

        fn readArguments(lx: *Lexer, out: *[max_arguments]Argument) anyerror![]Argument {
            const src = lx.source;
            var count: usize = 0;
            while (true) {
                const token = try lx.peek();
                if (token.kind == .eof or token.symbol(src, ";")) break;
                if (token.kind == .word and lexer.isStarter(token.text(src))) break;
                if (token.is(src, "WITH")) {
                    _ = try lx.next();
                    try lx.expect("RECOMPILE");
                    break;
                }
                if (count == out.len) return error.TooManyItems;
                const argument = &out[count];
                argument.* = .{};
                if (token.kind == .variable and (try lx.second()).symbol(src, "=")) {
                    argument.name = token;
                    _ = try lx.next();
                    _ = try lx.next();
                }
                argument.negative = try lx.takeSymbol("-");
                if (!argument.negative) _ = try lx.takeSymbol("+");
                argument.value = try lx.next();
                switch (argument.value.kind) {
                    .eof, .symbol => return error.Syntax,
                    .word => argument.default = argument.value.is(src, "DEFAULT"),
                    else => {},
                }
                argument.output = try lx.take("OUTPUT") or try lx.take("OUT");
                count += 1;
                if (!try lx.takeSymbol(",")) break;
            }
            return out[0..count];
        }

        /// The argument's value in the engine's text form; null for NULL.
        fn argumentText(self: *Self, argument: *const Argument, src: []const u8, frame: usize, out: []u8) anyerror!?[]const u8 {
            const token = argument.value;
            const text = token.text(src);
            var writer: Out = .{ .bytes = out };
            switch (token.kind) {
                .string => return try lexer.stringOf(token, src, out),
                .integer, .decimal => {
                    if (argument.negative) try writer.raw("-");
                    try writer.raw(if (text[0] == '$') text[1..] else text);
                },
                .binary => {
                    try writer.raw("\\x");
                    if (text.len % 2 == 1) try writer.raw("0");
                    try writer.raw(text[2..]);
                },
                .variable => {
                    const index = self.findIn(frame, text[1..]) orelse {
                        self.missing.set(text[1..]);
                        return error.UndeclaredVariable;
                    };
                    const known = self.textOf(index) orelse return null;
                    const minus = argument.negative and known.len != 0 and known[0] == '-';
                    if (argument.negative and !minus) try writer.raw("-");
                    try writer.raw(if (minus) known[1..] else known);
                },
                .system => {
                    const wanted: i64 = if (std.ascii.eqlIgnoreCase(text, "@@ROWCOUNT")) @intCast(self.rowcount) else if (std.ascii.eqlIgnoreCase(text, "@@ERROR")) self.error_number else if (std.ascii.eqlIgnoreCase(text, "@@TRANCOUNT")) self.trancount else {
                        self.failure = .{ .number = 40510, .severity = 15 };
                        self.failure.message.print("{s} as an argument is not supported: assign it to a variable first.", .{clip(text, 64)});
                        return error.Described;
                    };
                    try writer.print("{d}", .{wanted});
                },
                .word => {
                    if (token.is(src, "NULL")) return null;
                    // A bare word is a string here.
                    try writer.raw(text);
                },
                .quoted => return try lexer.nameOf(token, src, out),
                .eof, .symbol => return error.Syntax,
            }
            return writer.text();
        }

        /// The argument for a parameter: by its name, or by its place among
        /// those given without one.
        fn matching(arguments: []Argument, src: []const u8, name: []const u8, position: usize) ?*Argument {
            for (arguments) |*argument| if (argument.name.kind == .variable and std.ascii.eqlIgnoreCase(argument.name.text(src)[1..], name)) return argument;
            if (position < arguments.len and arguments[position].name.kind == .eof) return &arguments[position];
            return null;
        }

        /// A built-in's argument in a buffer of its own.
        fn given(self: *Self, arguments: []Argument, src: []const u8, name: []const u8, position: usize, out: []u8) anyerror!?[]const u8 {
            const argument = matching(arguments, src, name, position) orelse return null;
            if (argument.default) return null;
            const text = try self.argumentText(argument, src, self.frame_count - 1, out) orelse return null;
            if (text.ptr == out.ptr) return text;
            if (text.len > out.len) return error.NameCapacity;
            @memcpy(out[0..text.len], text);
            return out[0..text.len];
        }

        fn catalogProcedure(self: *Self, call: *const Call, item: *const catalog.Procedure, arguments: []Argument) anyerror!void {
            const caller = self.frame_count - 1;
            const src = self.top().source;
            try self.pushFrame(.procedure, item.body, item.name, self.sources_len);
            for (item.parameters, 0..) |name, position| {
                const index = try self.addVariable(self.frame_count - 1, name, .{ .kind = .nvarchar, .length = 4000 }, std.math.maxInt(usize));
                const argument = matching(arguments, src, name, position) orelse continue;
                if (argument.default) continue;
                try self.setVariable(index, try self.argumentText(argument, src, caller, &call.scratch.value));
            }
        }

        fn enterProcedure(self: *Self, call: *const Call) anyerror!void {
            if (call.result.row_count == 0) return self.noProcedure(call);
            const source_base = self.sources_len;
            const source = try self.pushSource(cellText(call.result, 0, 0) orelse "");
            const caller = self.frame_count - 1;
            const caller_source = self.top().source;
            var lx: Lexer = .{ .source = caller_source, .position = self.exec_at };
            const arguments = try readArguments(&lx, &call.scratch.arguments);
            // Lines count from the procedure's CREATE.
            self.pushFrame(.procedure, source, cellText(call.result, 0, 1) orelse self.exec_name.slice(), source_base) catch |err| {
                self.sources_len = source_base;
                return err;
            };
            var header: Lexer = .{ .source = source };
            self.bindProcedure(call, &header, arguments, caller_source, caller) catch |err| {
                // The call failed, not a statement of the procedure.
                if (err != error.Raised) self.unwind(caller + 1);
                return err;
            };
            self.top().position = header.position;
        }

        fn bindProcedure(self: *Self, call: *const Call, header: *Lexer, arguments: []Argument, caller_source: []const u8, caller: usize) anyerror!void {
            const src = header.source;
            _ = try header.next();
            if (try header.take("OR")) try header.expect("ALTER");
            _ = try header.next();
            while (true) {
                _ = try header.next();
                if (!try header.takeSymbol(".")) break;
            }
            const enclosed = try header.takeSymbol("(");
            try self.bindParameters(call, header, arguments, caller_source, caller, 0);
            if (enclosed) try header.expectSymbol(")");
            // WITH RECOMPILE, EXECUTE AS OWNER: AS is the first word that is
            // not theirs.
            while (true) {
                const token = try header.next();
                if (token.kind == .eof) return error.Syntax;
                if (token.is(src, "EXECUTE") or token.is(src, "EXEC")) {
                    try header.expect("AS");
                    _ = try header.next();
                } else if (token.is(src, "AS")) return;
            }
        }

        /// Declares the parameters `header` lists and gives them their
        /// arguments, those from `first` on.
        fn bindParameters(self: *Self, call: *const Call, header: *Lexer, arguments: []Argument, caller_source: []const u8, caller: usize, first: usize) anyerror!void {
            const src = header.source;
            var position = first;
            while ((try header.peek()).kind == .variable) : (position += 1) {
                const token = try header.next();
                const name = token.text(src)[1..];
                _ = try header.take("AS");
                const spec = try tsql_types.parse(header);
                _ = try header.take("NULL");
                const index = try self.addVariable(self.frame_count - 1, name, spec, std.math.maxInt(usize));
                var default: ?Argument = null;
                if (try header.takeSymbol("=")) {
                    var item: Argument = .{};
                    item.negative = try header.takeSymbol("-");
                    item.value = try header.next();
                    default = item;
                }
                const returns = try header.take("OUTPUT") or try header.take("OUT");
                if (try header.take("READONLY")) {
                    self.failure = .{ .number = 40510, .severity = 15 };
                    self.failure.message.set("A table-valued parameter is not supported by this server.");
                    return error.Described;
                }
                const argument = matching(arguments[first..], caller_source, name, position - first);
                if (argument) |item| item.used = true;
                if (argument != null and !argument.?.default) {
                    const item = argument.?;
                    try self.setVariable(index, try self.argumentText(item, caller_source, caller, &call.scratch.value));
                    if (item.output) {
                        if (item.value.kind != .variable) return error.Syntax;
                        if (!returns) {
                            self.failure = .{ .number = 8162, .severity = 16, .state = 2 };
                            self.failure.message.print("The formal parameter \"@{s}\" was not declared as an OUTPUT parameter, but the actual parameter passed in requested output.", .{name});
                            return error.Described;
                        }
                        const target = self.findIn(caller, item.value.text(caller_source)[1..]) orelse return error.Syntax;
                        if (self.output_count == self.outputs.len) return error.TooManyItems;
                        self.outputs[self.output_count] = .{ .from = index, .to = target };
                        self.output_count += 1;
                    }
                } else if (default) |*item| {
                    try self.setVariable(index, try self.argumentText(item, src, self.frame_count - 1, &call.scratch.value));
                } else {
                    self.failure = .{ .number = 201, .severity = 16, .state = 4 };
                    self.failure.message.print("Procedure or function '{s}' expects parameter '@{s}', which was not supplied.", .{ self.top().name.slice(), name });
                    return error.Described;
                }
                if (!try header.takeSymbol(",")) {
                    position += 1;
                    break;
                }
            }
            for (arguments[first..]) |*argument| if (!argument.used) {
                self.failure = .{ .number = if (argument.name.kind == .variable) 8145 else 8144, .severity = 16, .state = 2 };
                if (argument.name.kind == .variable)
                    self.failure.message.print("{s} is not a parameter for procedure {s}.", .{ argument.name.text(caller_source), self.top().name.slice() })
                else
                    self.failure.message.print("Procedure or function {s} has too many arguments specified.", .{self.top().name.slice()});
                return error.Described;
            };
        }

        fn builtin(self: *Self, call: *const Call, t: *Translation, known: Builtin, arguments: []Argument) anyerror!void {
            const src = self.top().source;
            const out = &call.scratch.out;
            // None of the others has an answer to describe.
            if (self.shapes() and known != .sp_executesql) return self.finishExec(0);
            switch (known) {
                .sp_unprepare, .sp_cursorunprepare => {
                    // The handles are the wire layer's.
                    var handle_bytes: [32]u8 = undefined;
                    const text = try self.given(arguments, src, "handle", 0, &handle_bytes) orelse return error.Syntax;
                    self.handle = std.fmt.parseInt(i64, text, 10) catch return error.Syntax;
                    self.phase = .unprepare;
                },
                .sp_executesql => {
                    const caller = self.frame_count - 1;
                    const source_base = self.sources_len;
                    if (arguments.len == 0) return self.refuse(call, 201, 16, 10, "Procedure or function 'sp_executesql' expects parameter '@statement', which was not supplied.", .{});
                    const text = try self.pushSource(try self.argumentText(&arguments[0], src, caller, &call.scratch.value) orelse "");
                    const parameters = if (arguments.len < 2) "" else try self.pushSource(try self.argumentText(&arguments[1], src, caller, &call.scratch.value) orelse "");
                    try self.pushFrame(.dynamic, text, "sp_executesql", source_base);
                    var header: Lexer = .{ .source = parameters };
                    self.bindParameters(call, &header, arguments, src, caller, @min(arguments.len, 2)) catch |err| {
                        self.unwind(caller + 1);
                        return err;
                    };
                    return self.checkText(call);
                },
                .sp_rename => {
                    try self.mayWrite(call);
                    self.verb = "ALTER";
                    var old: [translate.name_bytes * 2]u8 = undefined;
                    var new_bytes: [translate.name_bytes]u8 = undefined;
                    var type_bytes: [32]u8 = undefined;
                    const old_name = try self.given(arguments, src, "objname", 0, &old) orelse return error.Syntax;
                    const new_name = try self.given(arguments, src, "newname", 1, &new_bytes) orelse return error.Syntax;
                    const kind = try self.given(arguments, src, "objtype", 2, &type_bytes) orelse "OBJECT";
                    var buffer: translate.NameBuffer = undefined;
                    const after = t.lx;
                    t.lx = .{ .source = old_name };
                    const name = t.object(&buffer) catch |err| {
                        t.lx = after;
                        return err;
                    };
                    t.lx = after;
                    try self.rename(call, t, name, new_name, kind);
                    return self.seal(call, .executed);
                },
                .sp_addextendedproperty, .sp_updateextendedproperty, .sp_dropextendedproperty => {
                    try self.mayWrite(call);
                    const dropping = known == .sp_dropextendedproperty;
                    var name_bytes: [128]u8 = undefined;
                    const name = try self.given(arguments, src, "name", 0, &name_bytes) orelse return error.Syntax;
                    if (!std.ascii.eqlIgnoreCase(name, "MS_Description")) return t.unsupported("An extended property other than MS_Description");
                    const shift: usize = if (dropping) 1 else 0;
                    var schema_bytes: [translate.name_bytes]u8 = undefined;
                    var table_bytes: [translate.name_bytes]u8 = undefined;
                    var column_bytes: [translate.name_bytes]u8 = undefined;
                    var kind_bytes: [32]u8 = undefined;
                    const schema = try self.given(arguments, src, "level0name", 3 - shift, &schema_bytes) orelse return t.unsupported("An extended property of the database");
                    const kind = try self.given(arguments, src, "level1type", 4 - shift, &kind_bytes) orelse return t.unsupported("An extended property of a schema");
                    const table = try self.given(arguments, src, "level1name", 5 - shift, &table_bytes) orelse return error.Syntax;
                    const view = std.ascii.eqlIgnoreCase(kind, "VIEW");
                    if (!view and !std.ascii.eqlIgnoreCase(kind, "TABLE")) return t.unsupported("An extended property of this kind of object");
                    const column = try self.given(arguments, src, "level2name", 7 - shift, &column_bytes);
                    const object: translate.Object = .{ .schema = schema, .name = table };
                    try t.put(if (column != null) "COMMENT ON COLUMN" else if (view) "COMMENT ON VIEW" else "COMMENT ON TABLE");
                    try t.tableName(object);
                    if (column) |wanted| {
                        try out.raw(".");
                        try t.bareName(self.storedColumn(call, t.lookup(object), wanted));
                    }
                    try t.put("IS");
                    const value_argument = if (dropping) null else matching(arguments, src, "value", 1);
                    if (value_argument) |argument| {
                        const text = try self.argumentText(argument, src, self.frame_count - 1, &call.scratch.value);
                        if (text) |shown| try out.string(shown) else try t.put("NULL");
                    } else try t.put("NULL");
                    return self.seal(call, .executed);
                },
                .sp_getapplock, .sp_releaseapplock => {
                    const getting = known == .sp_getapplock;
                    var resource_bytes: [255 * 4]u8 = undefined;
                    var owner_bytes: [32]u8 = undefined;
                    var mode_bytes: [32]u8 = undefined;
                    var time_bytes: [32]u8 = undefined;
                    const resource = try self.given(arguments, src, "Resource", 0, &resource_bytes) orelse return error.Syntax;
                    const mode = if (getting) try self.given(arguments, src, "LockMode", 1, &mode_bytes) orelse return error.Syntax else "Exclusive";
                    const owner = try self.given(arguments, src, "LockOwner", if (getting) 2 else 1, &owner_bytes) orelse "Transaction";
                    const session = std.ascii.eqlIgnoreCase(owner, "Session");
                    if (!session and self.trancount == 0) return self.refuse(call, 1223, 16, 1, "Cannot take or release the application lock (Database Principal: 'public', Resource: '{s}') because there is no transaction: its owner is 'Transaction'.", .{resource});
                    const shared = std.ascii.eqlIgnoreCase(mode, "Shared") or std.ascii.eqlIgnoreCase(mode, "IntentShared");
                    if (!getting) {
                        if (!session) return t.unsupported("sp_releaseapplock of a transaction's lock (it goes with the transaction)");
                        try t.put("SELECT CASE WHEN pg_advisory_unlock ( hashtextextended (");
                        try out.string(resource);
                        try t.put(", 0 ) ) THEN '0' ELSE '-999' END");
                        return self.seal(call, .status);
                    }
                    const time_text = try self.given(arguments, src, "LockTimeout", 3, &time_bytes);
                    const timeout: i32 = if (time_text) |text| std.fmt.parseInt(i32, text, 10) catch return error.Syntax else self.lock_timeout;
                    const attempt = timeout == 0;
                    if (timeout > 0) {
                        try t.put("SET lock_timeout =");
                        try out.print(" {d}", .{timeout});
                        try t.step();
                        // The session's own time comes back with the next batch.
                        self.ready = false;
                    }
                    try t.put(if (attempt) "SELECT CASE WHEN pg_try_advisory" else "SELECT '0' , pg_advisory");
                    if (!session) try out.raw("_xact");
                    try out.raw(if (shared) "_lock_shared" else "_lock");
                    try t.put("( hashtextextended (");
                    try out.string(resource);
                    try t.put(if (attempt) ", 0 ) ) THEN '0' ELSE '-1' END" else ", 0 ) )");
                    try self.seal(call, .status);
                    // A session's lock does not belong to a unit.
                    self.begin_needed = false;
                    return;
                },
                .sp_set_session_context => {
                    var key_bytes: [128 * 4]u8 = undefined;
                    const key = try self.given(arguments, src, "key", 0, &key_bytes) orelse return error.Syntax;
                    const argument = matching(arguments, src, "value", 1) orelse return error.Syntax;
                    const text = try self.argumentText(argument, src, self.frame_count - 1, &call.scratch.value);
                    try t.put("SELECT '0' , set_config ( 'tsql_context.' || lower (");
                    try out.string(key);
                    try t.put(") ,");
                    try out.string(text orelse "");
                    try t.put(", false )");
                    return self.seal(call, .status);
                },
            }
        }

        /// The column's name in the letters it was made with.
        fn storedColumn(self: *Self, call: *const Call, table: ?usize, wanted: []const u8) []const u8 {
            _ = self;
            const known = table orelse return wanted;
            var index: usize = 0;
            while (call.scratch.host.column(known, index)) |item| : (index += 1) {
                // The catalog's own bytes, which outlive the statement.
                if (std.ascii.eqlIgnoreCase(item.name, wanted)) return item.name;
            }
            return wanted;
        }

        fn rename(self: *Self, call: *const Call, t: *Translation, name: translate.Object, wanted: []const u8, kind: []const u8) anyerror!void {
            const out = &call.scratch.out;
            const host = &call.scratch.host;
            var folded: [translate.name_bytes]u8 = undefined;
            var new_folded: [translate.name_bytes]u8 = undefined;
            if (std.ascii.eqlIgnoreCase(kind, "COLUMN")) {
                const table: translate.Object = .{ .schema = name.database, .name = name.schema };
                const index = t.lookup(table) orelse return self.refuse(call, 15248, 11, 1, "Either the parameter @objname is ambiguous or the claimed @objtype (COLUMN) is wrong.", .{});
                const column = self.storedColumn(call, index, name.name);
                try t.put("ALTER TABLE");
                try t.tableName(table);
                try t.put("RENAME COLUMN");
                try out.name(column);
                try t.put("TO");
                try out.name(wanted);
                try t.step();
                if (self.hasSys(call.conn)) {
                    try t.put("UPDATE sys.tsql_defaults SET column_name =");
                    try out.string(wanted);
                    try t.put("WHERE column_name =");
                    try out.string(column);
                    try t.put("AND table_id = CAST ( CAST (");
                    try t.quotedObject(table, host.tableName(index));
                    try t.put("AS regclass ) AS oid )");
                    try t.step();
                }
                return;
            }
            if (std.ascii.eqlIgnoreCase(kind, "INDEX")) {
                for ([_][]const u8{ name.name, Ddl.foldedName(name.name, &folded) }, [_][]const u8{ wanted, Ddl.foldedName(wanted, &new_folded) }, 0..) |from, to, index| {
                    try t.put(if (index == 0) "ALTER INDEX" else "ALTER INDEX IF EXISTS");
                    try t.schemaName(name.database);
                    try out.raw(".");
                    try t.bareName(from);
                    try t.put("RENAME TO");
                    try out.name(to);
                    try t.step();
                }
                return;
            }
            if (!std.ascii.eqlIgnoreCase(kind, "OBJECT")) return t.unsupported("sp_rename of this kind of object");
            if (t.lookup(name) != null) {
                try t.put("ALTER TABLE");
                try t.tableName(name);
                try t.put("RENAME TO");
                try out.name(wanted);
                return t.step();
            }
            if (host.sequence(name.schema, name.name)) |stored| {
                try t.put("ALTER SEQUENCE");
                try t.schemaName(name.schema);
                try out.raw(".");
                try t.bareName(stored);
                try t.put("RENAME TO");
                try out.name(wanted);
                return t.step();
            }
            // A constraint: its table is found by its name.
            try t.put("DO $_tsql_$ DECLARE _t text ; _c text ; BEGIN SELECT CAST ( CAST ( _k.conrelid AS regclass ) AS text ) , CAST ( _k.conname AS text ) INTO _t , _c FROM pg_catalog.pg_constraint _k WHERE _k.conrelid <> 0 AND lower ( CAST ( _k.conname AS text ) ) = lower (");
            try out.string(name.name);
            try t.put(") ; IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE = '42704' , MESSAGE =");
            try out.string("No item by the given name could be found in the current database: it cannot be renamed.");
            try t.put("; END IF ; EXECUTE format ( 'ALTER TABLE %s RENAME CONSTRAINT %I TO %I' , _t , _c ,");
            try out.string(wanted);
            try t.put(") ; END $_tsql_$");
            try t.step();
            try t.put("ALTER INDEX IF EXISTS");
            try t.schemaName(name.schema);
            try out.raw(".");
            try t.bareName(Ddl.foldedName(name.name, &folded));
            try t.put("RENAME TO");
            try out.name(Ddl.foldedName(wanted, &new_folded));
            try t.step();
        }
    };
}
