//! Routine statements and the bounded PL/pgSQL interpreter (Layer 0,
//! conformance lane B11 wave 3, docs/SQL_ROUTINES.md).
//!
//! Statements: CREATE [OR REPLACE] FUNCTION / PROCEDURE, DROP FUNCTION /
//! PROCEDURE, CALL, DO, CREATE [OR REPLACE] TRIGGER, DROP TRIGGER, CREATE
//! [OR REPLACE] RULE ... DO [ALSO | INSTEAD] NOTHING and DROP RULE. They are
//! recognized by their leading words (classify) and parsed here into
//! definitions with decoded names and texts; the Database executes them.
//!
//! PL/pgSQL runs straight from the body text: statements are scanned with
//! the SQL tokenizer and every expression is parsed, bound and evaluated
//! at the top of the statement's node pool, which is restored afterwards
//! (Host.routineEvaluate). One recursive-descent walk serves three modes:
//! `check` (CREATE FUNCTION / DO validation: syntax of every statement and
//! expression), `run` and `skip` (an untaken branch). Blocks with DECLARE,
//! assignment, IF, CASE, LOOP, WHILE, integer FOR, EXIT / CONTINUE with
//! labels, RETURN, RAISE, PERFORM, ASSERT, GET DIAGNOSTICS, NULL, SQL
//! statements with INTO (procedures and DO blocks only: their statements
//! run one after another) and EXCEPTION handlers (the block's writes roll
//! back) are supported. Every statement and loop iteration is a work-control
//! checkpoint. Nothing allocates: frames, texts and captured rows are fixed
//! arrays on the caller's stack.
const std = @import("std");
const types = @import("types.sig");
const lexer = @import("lexer.sig");
const ast = @import("ast.sig");
const parser = @import("parser.sig");
const binder = @import("binder.sig");
const expr = @import("expr.sig");
const dml = @import("dml.sig");
const routine_catalog = @import("routine_catalog.sig");
const catalog_objects = @import("catalog_objects.sig");
const value_module = @import("value.sig");
const record_module = @import("record.sig");
const messages = @import("messages.sig");
const array_module = @import("array.sig");
const polymorphic = @import("polymorphic.sig");
const ruleutils = @import("ruleutils.sig");
const Error = types.Error;
const Token = lexer.Token;

pub fn Routines(comptime config: types.Config) type {
    const V = types.Values(config);
    const P = parser.Parser(config);
    const B = binder.Binder(config);
    const E = expr.Eval(config);
    const D = dml.Dml(config);
    const RC = routine_catalog.Catalog(config);
    const Io = value_module.Io(config);
    const text_limit = @max(config.text_bytes, config.routine_bytes);
    return struct {
        pub const Text = RC.Text;
        pub const Name = V.Name;

        /// CreateRoutine.language of a LANGUAGE C routine while it parses
        /// (B11 wave 5; never stored: it is 58P01).
        pub const c_language: u8 = 2;
        /// CreateRoutine.language of LANGUAGE internal (B11 wave 6): the body
        /// names a built-in C function; pg_proc reports language 12.
        pub const internal_language: u8 = routine_catalog.internal_language;
        /// A regression-test library function (Config.regress_helpers only).
        pub const regress_language: u8 = routine_catalog.regress_language;

        pub const internalBody = routine_catalog.internalBody;

        /// The "any" and internal pseudo-types (aggregate signatures).
        pub const any_oid: u32 = routine_catalog.any_oid;
        pub const internal_oid: u32 = routine_catalog.internal_oid;

        pub const Kind = enum { create_function, create_procedure, drop_function, drop_procedure, call, do_block, create_trigger, drop_trigger, create_rule, drop_rule, alter_rule, grant_execute, revoke_execute, alter_function, alter_procedure,
            // B11 wave 5 (composite lane).
            create_cast, drop_cast,
            // Round 2 (routines lane): ALTER TRIGGER ... RENAME TO.
            alter_trigger,
            // Round 2 (routines lane): user aggregates.
            create_aggregate, drop_aggregate, alter_aggregate,
            // Round 2 (routines lane): user operators.
            create_operator, drop_operator, alter_operator,
            // ALTER OPERATOR FAMILY ... ADD / DROP members (round 2).
            alter_opfamily };

        /// A byte range of the statement source.
        pub const Span = struct { start: usize = 0, end: usize = 0 };
        /// Types of one TRANSFORM clause (54000 beyond).
        pub const transform_capacity: usize = 8;

        /// A declared parameter: its mode ('i' IN, 'o' OUT, 'b' INOUT, 'v'
        /// VARIADIC, 't' a RETURNS TABLE column) and DEFAULT text.
        pub const Arg = struct { name: Name = .{}, oid: u32 = 0, typmod: i32 = -1, mode: u8 = 'i', default: Span = .{},
            /// A user type name (B11 wave 5, composite lane): `oid` is 0
            /// until CREATE resolves it to a composite type.
            user_type: UserType = .{},
            /// Where the parameter starts in the statement (round 2: the
            /// error position of a signature error).
            start: usize = 0 };

        /// A user type named in a DECLARE: its OID and where the name ends;
        /// the value type, typmod and domain of a domain or enum type
        /// (B11 wave 6, domain-routines lane; a composite type: record).
        pub const UserTypeAt = struct { oid: u32, end: usize, ty: types.Type = .record, typmod: i32 = -1, domain: u32 = 0 };

        /// `[schema.]name` of a user type, resolved when the statement runs.
        pub const UserType = struct { name: Name = .{}, schema: Name = .{}, has_schema: bool = false,
            /// `name[]`: the type's array type (B11 wave 6, domain-routines
            /// lane: domains and enums).
            array: bool = false,
            /// `table.column%TYPE` (`schema` holds the table): the column's
            /// type, resolved at CREATE.
            percent_type: bool = false,
            /// Source offset of the type name (parser_errposition).
            at: u32 = 0,
            /// `name(typmod, ...)`: a type modifier was written (checked
            /// against the type at CREATE, not stored; round 4, ddl lane).
            typmod: bool = false,
            pub fn named(self: *const UserType) bool {
                return self.name.len != 0;
            }
        };

        pub fn inputMode(mode: u8) bool {
            return mode == 'i' or mode == 'b' or mode == 'v';
        }

        pub fn outputMode(mode: u8) bool {
            return mode == 'o' or mode == 'b' or mode == 't';
        }

        /// Parameter-list errors of CREATE FUNCTION / PROCEDURE (42P13).
        pub const Invalid = enum { none, default_order, output_default, duplicate_name, variadic_last, variadic_array, result_mismatch, procedure_out_default, procedure_attribute, duplicate_body,
            /// interpret_AS_clause: `AS a, b` outside LANGUAGE C (42P13).
            extra_as_item };

        pub const CreateRoutine = struct {
            replace: bool = false,
            procedure: bool = false,
            has_schema: bool = false,
            schema: Name = .{},
            name: Name = .{},
            /// Every declared parameter (RETURNS TABLE columns last).
            args: [config.routine_args]Arg = @splat(.{}),
            arg_count: usize = 0,
            /// Why validateSignature refused the parameter list (42P13;
            /// round 2: the Database words it) and the parameter at fault.
            invalid: Invalid = .none,
            invalid_arg: usize = 0,
            /// procedure_attribute: the attribute's statement offset.
            invalid_at: usize = 0,
            return_oid: u32 = routine_catalog.void_oid,
            return_typmod: i32 = -1,
            /// 0 SQL, 1 PL/pgSQL.
            language: u8 = 0,
            volatility: u8 = 'v',
            strict: bool = false,
            body: Text = .{},
            /// 1 + the body's offset in the statement when it is dollar
            /// quoted (its text as written; 0 otherwise), for positions.
            body_at: usize = 0,
            /// B11 wave 4: RETURNS given, RETURNS SETOF / TABLE, RETURNS
            /// record, SECURITY DEFINER and SET clauses (`name=value`,
            /// NUL-terminated).
            returns: bool = false,
            retset: bool = false,
            record: bool = false,
            security_definer: bool = false,
            /// [NOT] LEAKPROOF (proleakproof; round 4, ddl lane).
            leakproof: bool = false,
            /// COST n (procost); null when not given.
            cost: ?f32 = null,
            /// PARALLEL (Routine.parallel) and SUPPORT.
            parallel: u8 = 0,
            support: ?OperatorName = null,
            /// The body is SQL-standard (RETURN / BEGIN ATOMIC).
            sql_body: bool = false,
            /// Its form (Routine.sql_form): 1 RETURN, 2 BEGIN ATOMIC, 3
            /// BEGIN ATOMIC whose last statement is a RETURN.
            sql_form: u8 = 0,
            /// WINDOW (prokind 'w'): only a CREATE OR REPLACE over a
            /// function of another kind is answered (its 42809).
            window: bool = false,
            /// TRANSFORM FOR TYPE t [, ...]: each type's text (protrftypes).
            transforms: [transform_capacity]Span = undefined,
            transform_count: usize = 0,
            settings: [RC.arg_bytes]u8 = @splat(0),
            settings_len: usize = 0,
            setting_count: usize = 0,
            /// RETURNS SETOF a table's row type (B11 wave 5): the host adds
            /// the table's columns as TABLE columns at CREATE.
            has_setof_table: bool = false,
            setof_table: TableName = .{},
            /// The TABLE columns came from that table (not variables).
            rowtype: bool = false,
            /// RETURNS [SETOF] a user type name (B11 wave 5, composite lane),
            /// resolved at CREATE: a composite type, or for SETOF a table.
            return_user: UserType = .{},

            /// The input types (the routine's signature).
            pub fn argOids(self: *const CreateRoutine, out: *[config.routine_args]u32) []const u32 {
                var count: usize = 0;
                for (self.args[0..self.arg_count]) |arg| {
                    if (!inputMode(arg.mode)) continue;
                    out[count] = arg.oid;
                    count += 1;
                }
                return out[0..count];
            }

            pub fn outputCount(self: *const CreateRoutine) usize {
                var count: usize = 0;
                for (self.args[0..self.arg_count]) |arg| count += @intFromBool(outputMode(arg.mode));
                return count;
            }
        };

        pub const DropRoutine = struct {
            procedure: bool = false,
            /// DROP / ALTER / COMMENT ON AGGREGATE (round 2): the signature
            /// may be `(*)` and hold ORDER BY; "any" and internal parse.
            aggregate: bool = false,
            any_kind: bool = false,
            has_schema: bool = false,
            schema: Name = .{},
            if_exists: bool = false,
            cascade: bool = false,
            name: Name = .{},
            /// An argument list was written (else the name must be unique).
            has_args: bool = false,
            /// A parameter mode (IN / OUT / INOUT / VARIADIC) was written
            /// in the list (LookupFuncWithArgs' have_param_mode).
            mode_marked: bool = false,
            args: [config.routine_args]u32 = @splat(0),
            arg_count: usize = 0,
            /// User type names of `args` (0 OIDs until resolved; B11 wave 5).
            arg_users: [config.routine_args]UserType = @splat(.{}),
        };

        /// A support function named in CREATE AGGREGATE (round 2).
        pub const AggregateFunc = struct { name: Name = .{}, schema: Name = .{}, has_schema: bool = false,
            pub fn named(self: *const AggregateFunc) bool {
                return self.name.len != 0;
            }
        };

        /// CREATE [OR REPLACE] AGGREGATE (round 2, routines lane): the
        /// definition list as PostgreSQL's DefineAggregate reads it.
        pub const CreateAggregate = struct {
            replace: bool = false,
            has_schema: bool = false,
            schema: Name = .{},
            name: Name = .{},
            /// The old syntax: no argument list, BASETYPE in the definition.
            old_style: bool = false,
            /// `(*)`: no inputs.
            star: bool = false,
            args: [config.routine_args]Arg = @splat(.{}),
            arg_count: usize = 0,
            /// ORDER BY was written: the arguments before it are direct
            /// (an ordered-set aggregate).
            ordered: bool = false,
            direct_count: usize = 0,
            sfunc: AggregateFunc = .{},
            finalfunc: AggregateFunc = .{},
            combinefunc: AggregateFunc = .{},
            serialfunc: AggregateFunc = .{},
            deserialfunc: AggregateFunc = .{},
            msfunc: AggregateFunc = .{},
            minvfunc: AggregateFunc = .{},
            mfinalfunc: AggregateFunc = .{},
            stype: Arg = .{},
            has_stype: bool = false,
            mstype: Arg = .{},
            has_mstype: bool = false,
            basetype: Arg = .{},
            has_basetype: bool = false,
            sspace: i32 = 0,
            msspace: i32 = 0,
            final_extra: bool = false,
            mfinal_extra: bool = false,
            /// 'r' read_only, 's' shareable, 'w' read_write; 0 unset.
            final_modify: u8 = 0,
            mfinal_modify: u8 = 0,
            /// The INITCOND / MINITCOND strings (spans of the source,
            /// decoded at CREATE).
            initcond: ?lexer.Quoted = null,
            minitcond: ?lexer.Quoted = null,
            /// SORTOP: an operator symbol.
            sortop: [8]u8 = @splat(0),
            sortop_len: u8 = 0,
            /// 's', 'r', 'u'; 0 unset; 'x' an unknown word (22023).
            parallel: u8 = 0,
            hypothetical: bool = false,
            /// Attribute names PostgreSQL does not recognize (WARNINGs).
            unknown: [8]Name = @splat(.{}),
            unknown_count: usize = 0,
        };

        /// `[schema.]op` of an operator (round 2, routines lane).
        pub const OperatorName = struct {
            has_schema: bool = false,
            schema: Name = .{},
            name: Name = .{},
            /// Where the name starts (error positions).
            start: usize = 0,
        };

        /// `name (left | NONE, right | NONE)` of DROP / ALTER OPERATOR.
        pub const OperatorSignature = struct {
            op: OperatorName = .{},
            left: Arg = .{},
            right: Arg = .{},
            left_none: bool = false,
            right_none: bool = false,
        };

        /// A qualified function name of CREATE OPERATOR (no arguments).
        pub const FunctionName = struct { has_schema: bool = false, schema: Name = .{}, name: Name = .{} };

        /// CREATE OPERATOR name (definition) as DefineOperator reads it.
        pub const CreateOperator = struct {
            op: OperatorName = .{},
            left: Arg = .{},
            has_left: bool = false,
            right: Arg = .{},
            has_right: bool = false,
            /// SETOF on an argument type: the error DefineOperator raises
            /// after the WARNINGs of the attributes before it (their count).
            setof_at: ?usize = null,
            function: FunctionName = .{},
            has_function: bool = false,
            commutator: OperatorName = .{},
            has_commutator: bool = false,
            negator: OperatorName = .{},
            has_negator: bool = false,
            restrict: FunctionName = .{},
            has_restrict: bool = false,
            join: FunctionName = .{},
            has_join: bool = false,
            hashes: bool = false,
            merges: bool = false,
            /// Attribute names PostgreSQL does not recognize (WARNINGs).
            unknown: [16]Name = @splat(.{}),
            unknown_count: usize = 0,
        };

        pub const DropOperator = struct {
            items: [4]OperatorSignature = @splat(.{}),
            count: usize = 0,
            if_exists: bool = false,
            cascade: bool = false,
        };

        /// ALTER OPERATOR sig OWNER TO / SET SCHEMA / SET (options).
        pub const AlterOperator = struct {
            signature: OperatorSignature = .{},
            action: enum { owner, set_schema, options } = .options,
            owner: catalog_objects.Grantee = .{},
            schema: Name = .{},
            /// SET (RESTRICT = f | NONE, JOIN = ..., COMMUTATOR = op,
            /// NEGATOR = op, MERGES [= bool], HASHES [= bool]).
            update_restrict: bool = false,
            restrict: ?FunctionName = null,
            update_join: bool = false,
            join: ?FunctionName = null,
            commutator: ?OperatorName = null,
            negator: ?OperatorName = null,
            update_merges: bool = false,
            merges: bool = false,
            update_hashes: bool = false,
            hashes: bool = false,
            /// The first attribute in error: one that cannot change
            /// (`fixed`) or an unknown one.
            bad: Name = .{},
            bad_fixed: bool = false,
        };

        pub const Call = struct {
            name: Name = .{},
            has_schema: bool = false,
            schema: Name = .{},
            args: [config.routine_args]Span = @splat(.{}),
            /// Named notation (`name => value`); empty when positional.
            names: [config.routine_args]Name = @splat(.{}),
            arg_count: usize = 0,
            /// The last argument is marked VARIADIC.
            variadic: bool = false,
        };

        pub const AlterOwner = struct {
            routine: DropRoutine = .{},
            owner: catalog_objects.Grantee = .{},
            /// The other ALTER FUNCTION / PROCEDURE forms (B12 wave 7,
            /// ddl-compat): RENAME TO, SET SCHEMA, or an action list
            /// (volatility, strictness, SECURITY, SET / RESET, and the
            /// planner hints LEAKPROOF, PARALLEL, COST, ROWS kept as no-ops).
            action: enum { owner, rename, set_schema, attributes } = .owner,
            new_name: Name = .{},
            /// 0 when unchanged, else 'i', 's' or 'v'.
            volatility: u8 = 0,
            strict: ?bool = null,
            security_definer: ?bool = null,
            /// The first attribute a procedure cannot take (offset + 1; 0
            /// none): 42P13 once the target is known to be a procedure.
            procedure_attribute: usize = 0,
            leakproof: ?bool = null,
            cost: ?f32 = null,
            parallel: ?u8 = null,
            support: ?OperatorName = null,
            /// SET name = value entries (`name=value`, NUL-terminated, a
            /// value of `\x00`-free DEFAULT text removes it), RESET names
            /// (`name=` with an empty value) and RESET ALL.
            reset_all: bool = false,
            settings: [RC.arg_bytes]u8 = @splat(0),
            settings_len: usize = 0,
            setting_count: usize = 0,
        };

        pub const ExecuteTarget = struct {
            routine: DropRoutine = .{},
            schema: Name = .{},
        };

        pub const ExecuteGrant = struct {
            targets: [catalog_objects.list_capacity]ExecuteTarget = @splat(.{}),
            target_count: usize = 0,
            grantees: [catalog_objects.list_capacity]catalog_objects.Grantee = @splat(.{}),
            grantee_count: usize = 0,
            grantor: ?catalog_objects.Grantee = null,
            option: bool = false,
            cascade: bool = false,
            /// A privilege routines lack (routine_privilege_words, 1-based).
            invalid_privilege: u8 = 0,
            /// ON ALL FUNCTIONS / PROCEDURES / ROUTINES IN SCHEMA (privileges
            /// lane, wave 6): the schemas, and the prokind ('f', 'p', or 0
            /// for every routine).
            schemas: [catalog_objects.list_capacity]Name = @splat(.{}),
            schema_count: usize = 0,
            all_kind: u8 = 0,
        };

        /// `body_at`: the body's statement offset + 1 when it is the text
        /// as written (0: unknown), for compile error positions.
        pub const DoBlock = struct { body: Text = .{}, body_at: usize = 0 };

        /// CREATE CAST (source AS target) {WITH FUNCTION f[(args)] | WITHOUT
        /// FUNCTION | WITH INOUT} [AS ASSIGNMENT | AS IMPLICIT] (B11 wave 5).
        pub const CreateCast = struct {
            source: Arg = .{},
            target: Arg = .{},
            /// 'f' WITH FUNCTION, 'i' WITH INOUT, 'b' WITHOUT FUNCTION.
            method: u8 = 'f',
            function: DropRoutine = .{},
            /// 'e' explicit, 'a' AS ASSIGNMENT, 'i' AS IMPLICIT.
            context: u8 = 'e',
        };

        /// DROP CAST [IF EXISTS] (source AS target) [CASCADE | RESTRICT].
        pub const DropCast = struct { source: Arg = .{}, target: Arg = .{}, if_exists: bool = false, cascade: bool = false };

        pub const TableName = struct { schema: Name = .{}, name: Name = .{} };

        pub const CreateTrigger = struct {
            replace: bool = false,
            has_function_schema: bool = false,
            function_schema: Name = .{},
            name: Name = .{},
            tgtype: u8 = 0,
            columns: [config.columns]Name = @splat(.{}),
            column_count: usize = 0,
            table: TableName = .{},
            /// WHEN (condition) text inside the parentheses.
            when: Span = .{},
            function: Name = .{},
            args: [RC.arg_bytes]u8 = @splat(0),
            args_len: usize = 0,
            nargs: usize = 0,
            /// B11 wave 5: REFERENCING transition tables (`old_row` /
            /// `new_row`: a ROW variable was named, 0A000), CREATE CONSTRAINT
            /// TRIGGER with FROM and its deferral; `repeated` names the
            /// transition listed twice (1 OLD, 2 NEW; 42P17).
            old_table: Name = .{},
            new_table: Name = .{},
            row_variable: bool = false,
            repeated: u8 = 0,
            /// Round 2: an event listed twice; the offset of the ON that
            /// ends the list (PostgreSQL's "duplicate trigger events
            /// specified at or near"), 0 when none.
            duplicate_events: usize = 0,
            constraint: bool = false,
            deferrable: bool = false,
            initially_deferred: bool = false,
            has_from: bool = false,
            from: TableName = .{},
        };

        pub const DropObject = struct { if_exists: bool = false, cascade: bool = false, name: Name = .{}, table: TableName = .{} };

        pub const CreateRule = struct {
            replace: bool = false,
            name: Name = .{},
            event: u8 = '4',
            table: TableName = .{},
            where: Span = .{},
            instead: bool = false,
            /// The action statements (B11 wave 4): empty for NOTHING; the
            /// text inside the parentheses of `( a; b )` (`multiple`).
            action: Span = .{},
            multiple: bool = false,
        };

        /// ALTER RULE name ON table RENAME TO new_name.
        pub const AlterRule = struct { name: Name = .{}, table: TableName = .{}, new_name: Name = .{},
            /// ALTER TABLE ... ENABLE / DISABLE TRIGGER (as .alter_trigger;
            /// round 2): the new tgenabled ('O', 'D', 'R', 'A'), 0 for a
            /// rename; an empty `name` is ALL / USER. As .alter_rule, ENABLE
            /// / DISABLE RULE's ev_enabled.
            enable: u8 = 0,
            /// ALTER TABLE ONLY: a partitioned table's partitions keep theirs.
            only: bool = false,
            /// DISABLE / ENABLE TRIGGER ALL: the internal triggers too
            /// (USER leaves them).
            system: bool = false,
            if_exists: bool = false };

        pub const Statement = union(Kind) {
            create_function: CreateRoutine,
            create_procedure: CreateRoutine,
            drop_function: DropRoutine,
            drop_procedure: DropRoutine,
            call: Call,
            do_block: DoBlock,
            create_trigger: CreateTrigger,
            drop_trigger: DropObject,
            create_rule: CreateRule,
            drop_rule: DropObject,
            alter_rule: AlterRule,
            grant_execute: ExecuteGrant,
            revoke_execute: ExecuteGrant,
            alter_function: AlterOwner,
            alter_procedure: AlterOwner,
            create_cast: CreateCast,
            drop_cast: DropCast,
            alter_trigger: AlterRule,
            create_aggregate: CreateAggregate,
            drop_aggregate: DropRoutine,
            alter_aggregate: AlterOwner,
            create_operator: CreateOperator,
            drop_operator: DropOperator,
            alter_operator: AlterOperator,
            alter_opfamily: AlterOpFamily,
        };

        // ---- tokens -------------------------------------------------------

        pub const Cursor = struct {
            source: []const u8,
            tokens: lexer.Tokenizer,
            current: Token = .{},

            pub fn init(source: []const u8, position: usize) Error!Cursor {
                var out = Cursor{ .source = source, .tokens = .{ .source = source, .position = position, .text_limit = @max(text_limit, source.len) } };
                try out.advance();
                return out;
            }

            pub fn advance(self: *Cursor) Error!void {
                self.current = try self.tokens.next();
            }

            pub fn peek(self: *const Cursor) Error!Token {
                var copy = self.tokens;
                return copy.next();
            }

            pub fn atEnd(self: *const Cursor) bool {
                return self.current.kind == .end;
            }

            pub fn is(self: *const Cursor, comptime wanted: []const u8) bool {
                return self.current.kind == .word and types.keyword(self.current.raw(self.source), wanted);
            }

            pub fn take(self: *Cursor, comptime wanted: []const u8) Error!bool {
                if (!self.is(wanted)) return false;
                try self.advance();
                return true;
            }

            pub fn expect(self: *Cursor, comptime wanted: []const u8) Error!void {
                if (!try self.take(wanted)) return error.Syntax;
            }

            pub fn symbol(self: *const Cursor, which: lexer.Symbol) bool {
                return self.current.kind == .symbol and self.current.symbol == which;
            }

            pub fn takeSymbol(self: *Cursor, which: lexer.Symbol) Error!bool {
                if (!self.symbol(which)) return false;
                try self.advance();
                return true;
            }

            pub fn expectSymbol(self: *Cursor, which: lexer.Symbol) Error!void {
                if (!try self.takeSymbol(which)) return error.Syntax;
            }

            /// Offset of the current token, its delimiters included.
            pub fn start(self: *const Cursor) usize {
                return self.current.start - self.current.prefix;
            }

            /// Offset after the current token, its delimiters included.
            pub fn after(self: *const Cursor) usize {
                return self.current.end + self.current.suffix;
            }

            /// An identifier (unquoted names fold to lower case).
            pub fn identifier(self: *Cursor) Error!Name {
                const token = self.current;
                var out: Name = .{};
                if (token.kind == .quoted_word) {
                    if (token.len > config.name_bytes) return error.NameCapacity;
                    lexer.decodeQuotedWith(self.source, token.quoted(), '"', &out.bytes);
                    out.len = token.len;
                } else if (token.kind == .word and !lexer.reserved(token.keyword)) {
                    if (token.len > config.name_bytes) return error.NameCapacity;
                    for (token.raw(self.source), 0..) |byte, index| out.bytes[index] = types.lower(byte);
                    out.len = token.len;
                } else return error.Syntax;
                try self.advance();
                return out;
            }

            /// A label: any word, reserved ones included.
            pub fn anyIdentifier(self: *Cursor) Error!Name {
                const token = self.current;
                if (token.kind != .word) return self.identifier();
                if (token.len > config.name_bytes) return error.NameCapacity;
                var out: Name = .{ .len = token.len };
                for (token.raw(self.source), 0..) |byte, index| out.bytes[index] = types.lower(byte);
                try self.advance();
                return out;
            }

            /// A string constant ('...', E'...', $$...$$), decoded into `out`.
            pub fn string(self: *Cursor, out: []u8) Error!usize {
                if (self.current.kind != .string) return error.Syntax;
                if (self.current.len > out.len) return error.TextCapacity;
                lexer.decodeQuoted(self.source, self.current.quoted(), out);
                const len = self.current.len;
                try self.advance();
                return len;
            }

            pub fn lexeme(self: *const Cursor) []const u8 {
                return self.current.raw(self.source);
            }
        };

        /// `ALTER TABLE [IF EXISTS] [ONLY] name {ENABLE [REPLICA | ALWAYS]
        /// | DISABLE} TRIGGER` (the cursor at TABLE).
        fn enableTriggerStatement(start: Cursor) Error!bool {
            var cursor = start;
            try cursor.advance();
            if (cursor.is("if")) {
                try cursor.advance();
                if (!cursor.is("exists")) return false;
                try cursor.advance();
            }
            if (cursor.is("only")) try cursor.advance();
            _ = try tableName(&cursor);
            if (cursor.is("disable")) {
                try cursor.advance();
            } else if (cursor.is("enable")) {
                try cursor.advance();
                if (cursor.is("replica") or cursor.is("always")) try cursor.advance();
            } else return false;
            return cursor.is("trigger") or cursor.is("rule");
        }

        /// The statement kind of `source` from its leading words; null for
        /// every other statement.
        pub fn classify(source: []const u8) ?Kind {
            var cursor = Cursor.init(source, 0) catch return null;
            if (cursor.is("call")) return .call;
            if (cursor.is("alter")) {
                cursor.advance() catch return null;
                if (cursor.is("rule")) return .alter_rule;
                if (cursor.is("trigger")) return .alter_trigger;
                // ALTER TABLE [IF EXISTS] [ONLY] t ENABLE / DISABLE ... TRIGGER.
                if (cursor.is("table")) {
                    if (enableTriggerStatement(cursor) catch false) return .alter_trigger;
                }
                if (cursor.is("function")) return .alter_function;
                if (cursor.is("aggregate")) return .alter_aggregate;
                if (cursor.is("procedure")) return .alter_procedure;
                // ALTER ROUTINE: a function or a procedure (any_kind).
                if (cursor.is("routine")) return .alter_function;
                if (cursor.is("operator") and plainOperator(cursor)) return .alter_operator;
                if (cursor.is("operator") and opFamilyMembers(cursor)) return .alter_opfamily;
                return null;
            }
            if (cursor.is("grant") or cursor.is("revoke")) {
                const grant = cursor.is("grant");
                cursor.advance() catch return null;
                if (!grant and cursor.is("grant")) {
                    cursor.advance() catch return null;
                    if (!cursor.is("option")) return null;
                    cursor.advance() catch return null;
                    if (!cursor.is("for")) return null;
                    cursor.advance() catch return null;
                }
                if (cursor.is("execute")) return if (grant) .grant_execute else .revoke_execute;
                // Another privilege ON FUNCTION / PROCEDURE / ROUTINE: the
                // executor reports it as ExecuteGrantStmt does (0LP01).
                if (routinePrivilegeIndex(cursor) != 0) {
                    cursor.advance() catch return null;
                    if (!cursor.is("on")) return null;
                    cursor.advance() catch return null;
                    if (!cursor.is("function") and !cursor.is("procedure") and !cursor.is("routine")) return null;
                    return if (grant) .grant_execute else .revoke_execute;
                }
                if (!cursor.is("all")) return null;
                cursor.advance() catch return null;
                if (cursor.is("privileges")) cursor.advance() catch return null;
                if (!cursor.is("on")) return null;
                cursor.advance() catch return null;
                if (cursor.is("all")) {
                    // ON ALL FUNCTIONS / PROCEDURES / ROUTINES IN SCHEMA.
                    cursor.advance() catch return null;
                    if (!cursor.is("functions") and !cursor.is("procedures") and !cursor.is("routines")) return null;
                    return if (grant) .grant_execute else .revoke_execute;
                }
                if (!cursor.is("function") and !cursor.is("procedure") and !cursor.is("routine")) return null;
                return if (grant) .grant_execute else .revoke_execute;
            }
            if (cursor.is("do")) {
                // A body that does not scan (an unterminated $$) is still a
                // DO statement: its parse reports scan.l's 42601 (RB-35).
                const next = cursor.peek() catch return .do_block;
                if (next.kind == .string or (next.kind == .word and types.keyword(next.raw(source), "language"))) return .do_block;
                return null;
            }
            const create = cursor.is("create");
            if (!create and !cursor.is("drop")) return null;
            cursor.advance() catch return null;
            if (create and cursor.is("or")) {
                cursor.advance() catch return null;
                if (!cursor.is("replace")) return null;
                cursor.advance() catch return null;
            }
            if (cursor.is("function")) return if (create) .create_function else .drop_function;
            if (cursor.is("procedure")) return if (create) .create_procedure else .drop_procedure;
            if (cursor.is("routine") and !create) return .drop_function;
            if (cursor.is("trigger")) return if (create) .create_trigger else .drop_trigger;
            if (cursor.is("constraint") and create) return .create_trigger;
            if (cursor.is("rule")) return if (create) .create_rule else .drop_rule;
            if (cursor.is("cast")) return if (create) .create_cast else .drop_cast;
            if (cursor.is("aggregate")) return if (create) .create_aggregate else .drop_aggregate;
            if (cursor.is("operator") and plainOperator(cursor)) return if (create) .create_operator else .drop_operator;
            return null;
        }

        /// OPERATOR not followed by CLASS / FAMILY (catalog_objects.sig
        /// reads those).
        fn plainOperator(cursor: Cursor) bool {
            const next = cursor.peek() catch return false;
            if (next.kind != .word) return true;
            const word = next.raw(cursor.source);
            return !types.keyword(word, "class") and !types.keyword(word, "family");
        }

        /// `OPERATOR FAMILY name USING method ADD | DROP` (the cursor at
        /// OPERATOR): the member forms; the others are catalog objects.
        fn opFamilyMembers(start: Cursor) bool {
            var cursor = start;
            cursor.advance() catch return false;
            if (!cursor.is("family")) return false;
            cursor.advance() catch return false;
            while (!cursor.atEnd() and !cursor.is("using")) cursor.advance() catch return false;
            if (cursor.atEnd()) return false;
            cursor.advance() catch return false;
            cursor.advance() catch return false;
            return cursor.is("add") or cursor.is("drop");
        }

        /// One OPERATOR / FUNCTION item of ALTER OPERATOR FAMILY.
        pub const OpFamilyMember = struct {
            function: bool = false,
            /// ADD STORAGE type (refused in ALTER OPERATOR FAMILY).
            storage: bool = false,
            number: i64 = 0,
            /// OPERATOR's name; FUNCTION's function and argument types.
            op: OperatorName = .{},
            func: FunctionName = .{},
            args: [3]Arg = @splat(.{}),
            arg_count: usize = 0,
            /// The (left [, right]) types; a count past 2 is an error.
            types: [3]Arg = @splat(.{}),
            type_count: usize = 0,
            /// FOR ORDER BY sort family.
            order_by: bool = false,
            sort_family: FunctionName = .{},
        };

        pub const opfamily_members = 8;

        /// ALTER OPERATOR FAMILY name USING method ADD | DROP items.
        pub const AlterOpFamily = struct {
            family: FunctionName = .{},
            method: Name = .{},
            drop: bool = false,
            members: [opfamily_members]OpFamilyMember = undefined,
            count: usize = 0,
        };

        /// `(type [, ...])`, at most three kept.
        fn memberTypes(cursor: *Cursor, pool: anytype, out: []Arg, count: *usize) Error!void {
            try cursor.expectSymbol(.lparen);
            if (cursor.symbol(.rparen)) {
                try cursor.advance();
                return;
            }
            while (true) {
                const typed = try typeOrUser(cursor, pool);
                if (count.* < out.len) out[count.*] = typed;
                count.* += 1;
                if (!try cursor.takeSymbol(.comma)) break;
            }
            try cursor.expectSymbol(.rparen);
        }

        fn alterOpFamily(cursor: *Cursor, pool: anytype, out: *AlterOpFamily) Error!void {
            try cursor.expect("alter");
            try cursor.expect("operator");
            try cursor.expect("family");
            out.family = try functionName(cursor);
            try cursor.expect("using");
            out.method = try cursor.identifier();
            if (try cursor.take("drop")) out.drop = true else try cursor.expect("add");
            while (true) {
                if (out.count == out.members.len) return error.ProgramLimitExceeded;
                var m: OpFamilyMember = .{};
                if (!out.drop and try cursor.take("storage")) {
                    m.storage = true;
                    m.types[0] = try typeOrUser(cursor, pool);
                    out.members[out.count] = m;
                    out.count += 1;
                    if (!try cursor.takeSymbol(.comma)) break;
                    continue;
                }
                m = try familyMember(cursor, pool, out.drop);
                out.members[out.count] = m;
                out.count += 1;
                if (!try cursor.takeSymbol(.comma)) break;
            }
            try finish(cursor);
        }

        /// One `OPERATOR n op [(types)] [FOR SEARCH | FOR ORDER BY family]`
        /// or `FUNCTION n [(types)] name(args)` item (gram.y opclass_item),
        /// the cursor at OPERATOR or FUNCTION; DROP items name no operator
        /// or function. ALTER OPERATOR FAMILY and CREATE OPERATOR CLASS.
        pub fn familyMember(cursor: *Cursor, pool: anytype, drop: bool) Error!OpFamilyMember {
            var m: OpFamilyMember = .{};
            if (try cursor.take("function")) m.function = true else try cursor.expect("operator");
            if (cursor.current.kind != .integer) return error.Syntax;
            m.number = std.math.cast(i64, cursor.current.integer) orelse return error.Syntax;
            try cursor.advance();
            if (!m.function) {
                if (!drop) m.op = try operatorName(cursor, pool);
                if (cursor.symbol(.lparen)) try memberTypes(cursor, pool, &m.types, &m.type_count);
                if (!drop and try cursor.take("for")) {
                    if (!try cursor.take("search")) {
                        try cursor.expect("order");
                        try cursor.expect("by");
                        m.order_by = true;
                        m.sort_family = try functionName(cursor);
                    }
                }
            } else {
                if (cursor.symbol(.lparen)) try memberTypes(cursor, pool, &m.types, &m.type_count);
                if (!drop) {
                    m.func = try functionName(cursor);
                    if (cursor.symbol(.lparen)) try memberTypes(cursor, pool, &m.args, &m.arg_count);
                    if (m.arg_count > m.args.len) return error.ProgramLimitExceeded;
                }
            }
            return m;
        }

        // ---- operators (round 2, routines lane) ---------------------------

        /// `[schema.]op`: any operator token (scan.l's Op or a named one);
        /// `=>` is not an operator name.
        fn operatorName(cursor: *Cursor, pool: anytype) Error!OperatorName {
            var out: OperatorName = .{ .start = cursor.start() };
            if (cursor.current.kind == .word or cursor.current.kind == .quoted_word) {
                const next = try cursor.peek();
                // any_operator: ColId '.' any_operator (gram.y wants the dot).
                if (next.kind != .symbol or next.symbol != .dot) {
                    try cursor.advance();
                    return error.Syntax;
                }
                out.schema = try cursor.identifier();
                out.has_schema = true;
                try cursor.expectSymbol(.dot);
            }
            if (cursor.current.kind != .symbol) return error.Syntax;
            switch (cursor.current.symbol) {
                .comma, .lparen, .rparen, .semicolon, .dot, .lbracket, .rbracket, .colon, .cast => return syntaxNear(pool, cursor.current.start, cursor.current.end),
                .eq => {
                    const next = try cursor.peek();
                    if (next.kind == .symbol and next.symbol == .gt and next.start == cursor.current.end) return syntaxNear(pool, cursor.current.start, next.end);
                },
                else => {},
            }
            const raw = cursor.lexeme();
            if (raw.len > config.name_bytes) return error.NameCapacity;
            @memcpy(out.name.bytes[0..raw.len], raw);
            out.name.len = raw.len;
            try cursor.advance();
            return out;
        }

        /// gram.y's syntax error at the bytes [start, end) (the statement's
        /// node pool carries it to the error report).
        fn syntaxNear(pool: anytype, start: usize, end: usize) Error {
            pool.syntax_kind = .token;
            pool.syntax_start = start;
            pool.syntax_end = end;
            return error.Syntax;
        }

        fn functionName(cursor: *Cursor) Error!FunctionName {
            var out: FunctionName = .{};
            out.name = try qualifiedName(cursor, &out.has_schema, &out.schema);
            return out;
        }

        /// `(left | NONE, right | NONE)`: PostgreSQL's oper_argtypes.
        fn operatorArgs(cursor: *Cursor, pool: anytype, out: *OperatorSignature) Error!void {
            try cursor.expectSymbol(.lparen);
            if (try cursor.take("none")) out.left_none = true else out.left = try typeOrUser(cursor, pool);
            // `(type)`: "missing argument" (42601) at the ")".
            if (cursor.symbol(.rparen)) {
                pool.syntax_kind = .missing_argument;
                pool.syntax_start = cursor.current.start;
                pool.syntax_end = cursor.current.end;
                return error.Syntax;
            }
            try cursor.expectSymbol(.comma);
            if (try cursor.take("none")) out.right_none = true else out.right = try typeOrUser(cursor, pool);
            try cursor.expectSymbol(.rparen);
            if (out.left_none and out.right_none) return error.Syntax;
        }

        fn operatorSignature(cursor: *Cursor, pool: anytype) Error!OperatorSignature {
            var out: OperatorSignature = .{ .op = try operatorName(cursor, pool) };
            try operatorArgs(cursor, pool, &out);
            return out;
        }

        fn createOperator(cursor: *Cursor, pool: anytype, out: *CreateOperator) Error!void {
            try cursor.expect("create");
            try cursor.expect("operator");
            out.op = try operatorName(cursor, pool);
            try cursor.expectSymbol(.lparen);
            while (true) {
                const key_token = cursor.current;
                if (key_token.kind != .word and key_token.kind != .quoted_word) return error.Syntax;
                const key = try cursor.anyIdentifier();
                const k = key.slice();
                // A quoted key is compared as written ("Leftarg" warns).
                const known = key_token.kind == .word;
                if (try cursor.takeSymbol(.eq)) {
                    if (known and (eq(k, "leftarg") or eq(k, "rightarg"))) {
                        if (try cursor.take("setof")) {
                            if (out.setof_at == null) out.setof_at = out.unknown_count;
                        }
                        const typed = try typeOrUser(cursor, pool);
                        if (eq(k, "leftarg")) {
                            out.left = typed;
                            out.has_left = true;
                        } else {
                            out.right = typed;
                            out.has_right = true;
                        }
                    } else if (known and (eq(k, "function") or eq(k, "procedure"))) {
                        out.function = try functionName(cursor);
                        out.has_function = true;
                    } else if (known and eq(k, "commutator")) {
                        out.commutator = try operatorName(cursor, pool);
                        out.has_commutator = true;
                    } else if (known and eq(k, "negator")) {
                        out.negator = try operatorName(cursor, pool);
                        out.has_negator = true;
                    } else if (known and eq(k, "restrict")) {
                        out.restrict = try functionName(cursor);
                        out.has_restrict = true;
                    } else if (known and eq(k, "join")) {
                        out.join = try functionName(cursor);
                        out.has_join = true;
                    } else if (known and eq(k, "hashes")) {
                        out.hashes = try booleanValue(cursor);
                    } else if (known and eq(k, "merges")) {
                        out.merges = try booleanValue(cursor);
                    } else if (known and (eq(k, "sort1") or eq(k, "sort2") or eq(k, "ltcmp") or eq(k, "gtcmp"))) {
                        try skipDefinitionValue(cursor);
                        out.merges = true;
                    } else {
                        try skipDefinitionValue(cursor);
                        try noteUnknownOperator(out, key);
                    }
                } else if (known and eq(k, "hashes")) {
                    out.hashes = true;
                } else if (known and (eq(k, "merges") or eq(k, "sort1") or eq(k, "sort2") or eq(k, "ltcmp") or eq(k, "gtcmp"))) {
                    out.merges = true;
                } else try noteUnknownOperator(out, key);
                if (try cursor.takeSymbol(.rparen)) break;
                try cursor.expectSymbol(.comma);
            }
            try finish(cursor);
        }

        fn noteUnknownOperator(out: *CreateOperator, key: Name) Error!void {
            if (out.unknown_count == out.unknown.len) return error.ProgramLimitExceeded;
            out.unknown[out.unknown_count] = key;
            out.unknown_count += 1;
        }

        fn dropOperator(cursor: *Cursor, pool: anytype, out: *DropOperator) Error!void {
            try cursor.expect("drop");
            try cursor.expect("operator");
            if (try cursor.take("if")) {
                try cursor.expect("exists");
                out.if_exists = true;
            }
            while (true) {
                if (out.count == out.items.len) return error.ProgramLimitExceeded;
                out.items[out.count] = try operatorSignature(cursor, pool);
                out.count += 1;
                if (!try cursor.takeSymbol(.comma)) break;
            }
            if (try cursor.take("cascade")) {
                out.cascade = true;
            } else _ = try cursor.take("restrict");
            try finish(cursor);
        }

        fn alterOperator(cursor: *Cursor, pool: anytype, out: *AlterOperator) Error!void {
            try cursor.expect("alter");
            try cursor.expect("operator");
            out.signature = try operatorSignature(cursor, pool);
            if (try cursor.take("owner")) {
                try cursor.expect("to");
                out.action = .owner;
                out.owner = try executeRole(cursor);
                return finish(cursor);
            }
            try cursor.expect("set");
            if (try cursor.take("schema")) {
                out.action = .set_schema;
                out.schema = try cursor.identifier();
                return finish(cursor);
            }
            try cursor.expectSymbol(.lparen);
            while (true) {
                const key_token = cursor.current;
                if (key_token.kind != .word and key_token.kind != .quoted_word) return error.Syntax;
                const key = try cursor.anyIdentifier();
                const k = key.slice();
                const known = key_token.kind == .word;
                const has_value = try cursor.takeSymbol(.eq);
                const none_value = has_value and cursor.is("none");
                if (none_value) try cursor.advance();
                if (known and (eq(k, "restrict") or eq(k, "join"))) {
                    const value: ?FunctionName = if (!has_value or none_value) null else try functionName(cursor);
                    if (eq(k, "restrict")) {
                        out.update_restrict = true;
                        out.restrict = value;
                    } else {
                        out.update_join = true;
                        out.join = value;
                    }
                } else if (known and (eq(k, "commutator") or eq(k, "negator"))) {
                    // defGetQualifiedName: a value is required.
                    if (!has_value or none_value) return error.Syntax;
                    const value = try operatorName(cursor, pool);
                    if (eq(k, "commutator")) out.commutator = value else out.negator = value;
                } else if (known and (eq(k, "merges") or eq(k, "hashes"))) {
                    const value = if (has_value and !none_value) try booleanValue(cursor) else true;
                    if (eq(k, "merges")) {
                        out.update_merges = true;
                        out.merges = value;
                    } else {
                        out.update_hashes = true;
                        out.hashes = value;
                    }
                } else {
                    if (has_value and !none_value) try skipDefinitionValue(cursor);
                    if (out.bad.len == 0) {
                        out.bad = key;
                        out.bad_fixed = known and (eq(k, "leftarg") or eq(k, "rightarg") or eq(k, "function") or eq(k, "procedure"));
                    }
                }
                if (try cursor.takeSymbol(.rparen)) break;
                try cursor.expectSymbol(.comma);
            }
            try finish(cursor);
        }

        /// `(source AS target)` of CREATE / DROP CAST.
        fn castTypes(cursor: *Cursor, pool: anytype, source: *Arg, target: *Arg) Error!void {
            try cursor.expectSymbol(.lparen);
            source.* = try typeOrUser(cursor, pool);
            try cursor.expect("as");
            target.* = try typeOrUser(cursor, pool);
            try cursor.expectSymbol(.rparen);
        }

        fn createCast(cursor: *Cursor, pool: anytype, out: *CreateCast) Error!void {
            out.* = .{};
            try cursor.expect("create");
            try cursor.expect("cast");
            try castTypes(cursor, pool, &out.source, &out.target);
            if (try cursor.take("without")) {
                try cursor.expect("function");
                out.method = 'b';
            } else {
                try cursor.expect("with");
                if (try cursor.take("inout")) {
                    out.method = 'i';
                } else {
                    try cursor.expect("function");
                    out.method = 'f';
                    out.function.name = try qualifiedName(cursor, &out.function.has_schema, &out.function.schema);
                    try routineSignature(cursor, pool, &out.function);
                }
            }
            if (try cursor.take("as")) {
                if (try cursor.take("assignment")) {
                    out.context = 'a';
                } else {
                    try cursor.expect("implicit");
                    out.context = 'i';
                }
            }
            try finish(cursor);
        }

        fn dropCast(cursor: *Cursor, pool: anytype, out: *DropCast) Error!void {
            out.* = .{};
            try cursor.expect("drop");
            try cursor.expect("cast");
            if (try cursor.take("if")) {
                try cursor.expect("exists");
                out.if_exists = true;
            }
            try castTypes(cursor, pool, &out.source, &out.target);
            if (try cursor.take("cascade")) {
                out.cascade = true;
            } else _ = try cursor.take("restrict");
            try finish(cursor);
        }

        // ---- routine statements -------------------------------------------

        fn finish(cursor: *Cursor) Error!void {
            _ = try cursor.takeSymbol(.semicolon);
            if (!cursor.atEnd()) return error.Syntax;
        }

        /// A type name at the cursor (Host-independent: the parser's own
        /// type grammar), as OID and typmod; a reg type (regclass,
        /// regprocedure, ...) is its own pg_type OID (round 15, plpgsql
        /// lane: routine_types resolves it to an OID value of that kind).
        fn typeAt(cursor: *Cursor, pool: anytype) Error!Arg {
            const at = try P.parseTypeAt(cursor.source, cursor.start(), pool);
            const reg = ast.regKind(at.spec.typmod);
            if (reg != .none) {
                cursor.* = try Cursor.init(cursor.source, at.end);
                return .{ .oid = ast.regOid(reg) };
            }
            cursor.* = try Cursor.init(cursor.source, at.end);
            return .{ .oid = types.typeOid(types.dataTypeOf(at.spec.ty)), .typmod = at.spec.typmod };
        }

        fn typeStart(cursor: *const Cursor) bool {
            return cursor.current.kind == .word;
        }

        /// A built-in type, else a user type name (B11 wave 5, composite
        /// lane: CREATE resolves it). No arrays of user types.
        fn typeOrUser(cursor: *Cursor, pool: anytype) Error!Arg {
            const before = cursor.*;
            // A polymorphic pseudo-type (round 2, routines lane), optionally
            // pg_catalog-qualified.
            if (cursor.current.kind == .word) {
                var probe = cursor.*;
                if (probe.is("pg_catalog")) {
                    try probe.advance();
                    if (try probe.takeSymbol(.dot)) {} else probe = cursor.*;
                }
                if (probe.current.kind == .word) if (polymorphic.oidOfWord(probe.lexeme())) |oid| {
                    try probe.advance();
                    if (!probe.symbol(.dot) and !probe.symbol(.lbracket) and !probe.symbol(.lparen)) {
                        cursor.* = probe;
                        return .{ .oid = oid };
                    }
                };
            }
            if (typeAt(cursor, pool)) |typed| return typed else |err| {
                if (before.current.kind != .word and before.current.kind != .quoted_word) return err;
                cursor.* = before;
                var out: Arg = .{};
                out.user_type.at = @intCast(cursor.start());
                out.user_type.name = cursor.identifier() catch return err;
                if (try cursor.takeSymbol(.dot)) {
                    out.user_type.has_schema = true;
                    out.user_type.schema = out.user_type.name;
                    out.user_type.name = try cursor.identifier();
                    // `schema.table.column%TYPE`: `schema` holds the schema
                    // and the table, NUL-separated (percentTypeOid).
                    if (cursor.symbol(.dot)) {
                        const peeked = try cursor.peek();
                        if (peeked.kind == .word or peeked.kind == .quoted_word) {
                            var probe = cursor.*;
                            try probe.advance();
                            const column = try probe.identifier();
                            if (probe.symbol(.percent)) {
                                const schema = out.user_type.schema;
                                const table = out.user_type.name;
                                if (schema.len + 1 + table.len > config.name_bytes) return error.NameCapacity;
                                @memcpy(out.user_type.schema.bytes[schema.len + 1 ..][0..table.len], table.slice());
                                out.user_type.schema.bytes[schema.len] = 0;
                                out.user_type.schema.len = schema.len + 1 + table.len;
                                out.user_type.name = column;
                                cursor.* = probe;
                            }
                        }
                    }
                }
                if (cursor.symbol(.lparen)) {
                    // A type modifier list of constants (typenameTypeMod).
                    try cursor.advance();
                    while (true) {
                        if (cursor.current.kind != .integer and cursor.current.kind != .word and cursor.current.kind != .string) return error.Syntax;
                        try cursor.advance();
                        if (try cursor.takeSymbol(.comma)) continue;
                        try cursor.expectSymbol(.rparen);
                        break;
                    }
                    out.user_type.typmod = true;
                }
                // `table.column%TYPE` (parse_type.c LookupTypeName).
                if (out.user_type.has_schema and cursor.symbol(.percent)) {
                    try cursor.advance();
                    if (!cursor.is("type")) return error.Syntax;
                    try cursor.advance();
                    out.user_type.percent_type = true;
                    return out;
                }
                // `name[]` (any bounds or dimensions name the array type, as
                // in PostgreSQL; domain-routines lane).
                try userArrayBounds(cursor, &out.user_type);
                return out;
            }
        }

        /// `[]`, `[n]` (repeated) after a user type name: its array type.
        pub fn userArrayBounds(cursor: *Cursor, user: *UserType) Error!void {
            while (cursor.symbol(.lbracket)) {
                try cursor.advance();
                if (cursor.current.kind == .integer) try cursor.advance();
                try cursor.expectSymbol(.rbracket);
                user.array = true;
            }
        }

        /// `[IN | OUT | INOUT | VARIADIC] [name] type [{DEFAULT | =} expr]`
        /// (a DEFAULT only where `defaults` allows it: CREATE).
        fn argument(cursor: *Cursor, pool: anytype, named: bool, defaults: bool) Error!Arg {
            const arg_start = cursor.start();
            var mode: u8 = 'i';
            var explicit_mode = false;
            if (cursor.is("in") or cursor.is("out") or cursor.is("inout") or cursor.is("variadic")) {
                const next = try cursor.peek();
                if (next.kind == .word or next.kind == .quoted_word) {
                    mode = if (cursor.is("in")) 'i' else if (cursor.is("out")) 'o' else if (cursor.is("inout")) 'b' else 'v';
                    explicit_mode = true;
                    try cursor.advance();
                }
            }
            var name: Name = .{};
            if (named) {
                // `name type` unless the first word is the whole type.
                var probe = cursor.*;
                const typed = typeOrUser(&probe, pool) catch null;
                const alone = if (typed != null) (probe.symbol(.comma) or probe.symbol(.rparen) or probe.is("default") or probe.symbol(.eq)) else false;
                if (!alone) name = try cursor.identifier();
                // `name mode type` (PostgreSQL accepts the mode after the
                // name too).
                if (!alone and mode == 'i' and !explicit_mode and (cursor.is("in") or cursor.is("out") or cursor.is("inout") or cursor.is("variadic"))) {
                    const next = try cursor.peek();
                    if (next.kind == .word or next.kind == .quoted_word) {
                        mode = if (cursor.is("in")) 'i' else if (cursor.is("out")) 'o' else if (cursor.is("inout")) 'b' else 'v';
                        try cursor.advance();
                    }
                }
            }
            var out = try typeOrUser(cursor, pool);
            out.name = name;
            out.mode = mode;
            out.start = arg_start;
            if (cursor.is("default") or cursor.symbol(.eq)) {
                if (!defaults) return error.Syntax;
                try cursor.advance();
                const begin = cursor.start();
                var depth: usize = 0;
                while (!cursor.atEnd()) {
                    if (cursor.symbol(.lparen) or cursor.symbol(.lbracket)) depth += 1;
                    if (cursor.symbol(.rparen) or cursor.symbol(.rbracket)) {
                        if (depth == 0) break;
                        depth -= 1;
                    }
                    if (depth == 0 and cursor.symbol(.comma)) break;
                    try cursor.advance();
                }
                const end = cursor.start();
                if (cursor.atEnd() or end == begin) return error.Syntax;
                out.default = .{ .start = begin, .end = end };
            }
            return out;
        }

        /// PostgreSQL's parameter-list rules (42P13): unique input names
        /// and unique output names, one VARIADIC array as the last input,
        /// DEFAULT only on inputs and on every input after the first one,
        /// and a result type that agrees with the OUT parameters.
        fn invalidArg(out: *CreateRoutine, why: Invalid, index: usize) Error {
            out.invalid = why;
            out.invalid_arg = index;
            return error.InvalidFunctionDefinition;
        }

        fn validateSignature(out: *CreateRoutine) Error!void {
            const params = out.args[0..out.arg_count];
            var seen_default = false;
            var inputs: usize = 0;
            var last_input: usize = 0;
            var variadic_seen = false;
            for (params, 0..) |arg, index| {
                // interpret_function_parameter_list: nothing after VARIADIC
                // but OUT parameters of a function.
                if (variadic_seen and (inputMode(arg.mode) or out.procedure)) return invalidArg(out, .variadic_last, index);
                if (arg.mode == 'v') variadic_seen = true;
                if (arg.name.len != 0) for (params[0..index]) |other| {
                    if (!types.same(other.name.slice(), arg.name.slice())) continue;
                    if ((inputMode(arg.mode) and inputMode(other.mode)) or (outputMode(arg.mode) and outputMode(other.mode))) return invalidArg(out, .duplicate_name, index);
                };
                // A procedure's OUT parameter after a defaulted input (42P13).
                if (out.procedure and arg.mode == 'o' and seen_default) return invalidArg(out, .procedure_out_default, index);
                if (inputMode(arg.mode)) {
                    inputs += 1;
                    last_input = index;
                    if (arg.default.end != 0) seen_default = true else if (seen_default) return invalidArg(out, .default_order, index);
                } else if (arg.default.end != 0) return invalidArg(out, .output_default, index);
            }
            for (params, 0..) |arg, index| {
                if (arg.mode != 'v') continue;
                if (index != last_input) return invalidArg(out, .variadic_last, index);
                // A user array type is checked at CREATE (domain-routines lane).
                if (arg.user_type.named()) continue;
                if (arg.oid == polymorphic.anyarray or arg.oid == polymorphic.anycompatiblearray) continue;
                const data = types.typeFromOid(arg.oid) orelse return invalidArg(out, .variadic_array, index);
                if (types.elementData(data) == null) return invalidArg(out, .variadic_array, index);
            }
            const outputs = out.outputCount();
            if (out.procedure) {
                if (outputs != 0) out.return_oid = routine_catalog.record_oid;
                return;
            }
            var table = false;
            for (params) |arg| table = table or arg.mode == 't';
            if (table) {
                for (params) |arg| if (arg.mode == 'o' or arg.mode == 'b') return error.InvalidFunctionDefinition;
            }
            if (outputs == 0) {
                // RETURNS record needs OUT parameters (or a column list).
                // A SQL function's record result takes its shape from
                // the call's column definition list; a PL/pgSQL function's
                // from the record it returns (each RETURN [NEXT] row).
                if (out.record and out.language != 0 and out.language != 1) return error.UnsupportedStatement;
                if (!out.returns) return error.InvalidFunctionDefinition;
                return;
            }
            var first: Arg = .{};
            for (params) |arg| if (outputMode(arg.mode)) {
                first = arg;
                break;
            };
            if (outputs == 1) {
                // A user type result and OUT parameter compare at CREATE,
                // once resolved (B11 wave 6, domain-routines lane).
                const deferred = out.return_user.named() and first.user_type.named();
                if (!deferred and out.returns and !table and (out.record or out.return_oid != first.oid)) {
                    for (params, 0..) |arg, index| if (outputMode(arg.mode)) return invalidArg(out, .result_mismatch, index);
                }
                out.return_oid = first.oid;
                out.return_typmod = first.typmod;
            } else {
                if (out.returns and !table and !out.record) {
                    out.invalid = .result_mismatch;
                    out.invalid_arg = std.math.maxInt(usize);
                    return error.InvalidFunctionDefinition;
                }
                out.return_oid = routine_catalog.record_oid;
                out.return_typmod = -1;
            }
        }

        fn createRoutine(cursor: *Cursor, pool: anytype, out: *CreateRoutine) Error!void {
            out.* = .{};
            _ = try cursor.take("create");
            if (try cursor.take("or")) {
                try cursor.expect("replace");
                out.replace = true;
            }
            out.procedure = try cursor.take("procedure");
            if (!out.procedure) try cursor.expect("function");
            out.name = try qualifiedName(cursor, &out.has_schema, &out.schema);
            try cursor.expectSymbol(.lparen);
            if (!try cursor.takeSymbol(.rparen)) while (true) {
                if (out.arg_count == config.routine_args) return error.ColumnCapacity;
                out.args[out.arg_count] = try argument(cursor, pool, true, true);
                out.arg_count += 1;
                if (try cursor.takeSymbol(.rparen)) break;
                try cursor.expectSymbol(.comma);
            };
            var returns = false;
            var language = false;
            var volatility = false;
            var strictness = false;
            var body = false;
            var c_symbol = false;
            var link_symbol: [RC.arg_bytes]u8 = undefined;
            var link_len: usize = 0;
            // compute_function_attributes: the first attribute a procedure
            // cannot have (42P13 at it); 0 none, else offset + 1.
            var procedure_attribute: usize = 0;
            while (!cursor.atEnd() and !cursor.symbol(.semicolon)) {
                if (out.procedure and procedure_attribute == 0 and (cursor.is("immutable") or cursor.is("stable") or cursor.is("volatile") or
                    cursor.is("strict") or cursor.is("called") or cursor.is("leakproof") or cursor.is("not") or
                    cursor.is("parallel") or cursor.is("cost") or cursor.is("rows") or cursor.is("window") or cursor.is("support"))) procedure_attribute = cursor.start() + 1;
                if (try cursor.take("returns")) {
                    if (cursor.is("null")) {
                        // RETURNS NULL ON NULL INPUT.
                        try cursor.advance();
                        try cursor.expect("on");
                        try cursor.expect("null");
                        try cursor.expect("input");
                        if (strictness) return error.Syntax;
                        strictness = true;
                        out.strict = true;
                        continue;
                    }
                    if (returns or out.procedure) return error.Syntax;
                    returns = true;
                    out.returns = true;
                    if (try cursor.take("table")) {
                        // RETURNS TABLE (name type, ...): TABLE columns.
                        out.retset = true;
                        try cursor.expectSymbol(.lparen);
                        while (true) {
                            if (out.arg_count == config.routine_args) return error.ColumnCapacity;
                            var column: Arg = .{ .mode = 't', .name = try cursor.identifier() };
                            const typed = try typeOrUser(cursor, pool);
                            column.oid = typed.oid;
                            column.typmod = typed.typmod;
                            column.user_type = typed.user_type;
                            out.args[out.arg_count] = column;
                            out.arg_count += 1;
                            if (try cursor.takeSymbol(.rparen)) break;
                            try cursor.expectSymbol(.comma);
                        }
                        continue;
                    }
                    if (try cursor.take("setof")) out.retset = true;
                    if (try cursor.take("trigger")) {
                        if (out.retset) return error.InvalidFunctionDefinition;
                        out.return_oid = routine_catalog.trigger_oid;
                    } else if (try cursor.take("event_trigger")) {
                        if (out.retset) return error.InvalidFunctionDefinition;
                        out.return_oid = routine_catalog.event_trigger_oid;
                    } else if (try cursor.take("void")) {
                        out.return_oid = routine_catalog.void_oid;
                    } else if (try cursor.take("record")) {
                        out.record = true;
                        out.return_oid = routine_catalog.record_oid;
                    } else {
                        const before = cursor.*;
                        var poly_probe = cursor.*;
                        const poly_ret: ?Arg = if (cursor.current.kind == .word) (typeOrUser(&poly_probe, pool) catch null) else null;
                        if (poly_ret != null and polymorphic.isPolymorphic(poly_ret.?.oid)) {
                            cursor.* = poly_probe;
                            out.return_oid = poly_ret.?.oid;
                            out.return_typmod = -1;
                        } else if (typeAt(cursor, pool)) |ret| {
                            out.return_oid = ret.oid;
                            out.return_typmod = ret.typmod;
                        } else |err| {
                            // A user type, or SETOF a relation's row type
                            // (resolved at CREATE; composite lane).
                            if (before.current.kind != .word and before.current.kind != .quoted_word) return err;
                            cursor.* = before;
                            const named = typeOrUser(cursor, pool) catch return err;
                            out.return_user = named.user_type;
                            if (out.retset) {
                                out.setof_table = .{ .schema = named.user_type.schema, .name = named.user_type.name };
                                out.has_setof_table = true;
                            }
                            out.return_oid = routine_catalog.record_oid;
                        }
                    }
                } else if (try cursor.take("language")) {
                    if (language) return error.Syntax;
                    language = true;
                    var name_buffer: [32]u8 = undefined;
                    var raw: []const u8 = undefined;
                    if (cursor.current.kind == .string) {
                        const len = try cursor.string(&name_buffer);
                        raw = name_buffer[0..len];
                    } else if (cursor.current.kind == .word) {
                        raw = cursor.lexeme();
                        try cursor.advance();
                    } else return error.Syntax;
                    // C (B11 wave 5): no library can be loaded here, so a C
                    // routine fails as PostgreSQL's does for a missing file.
                    if (types.keyword(raw, "sql")) out.language = 0 else if (types.keyword(raw, "plpgsql")) out.language = 1 else if (types.keyword(raw, "c")) out.language = c_language else if (types.keyword(raw, "internal")) out.language = internal_language else return error.UndefinedObject;
                } else if (cursor.is("immutable") or cursor.is("stable") or cursor.is("volatile")) {
                    if (volatility) return error.Syntax;
                    volatility = true;
                    out.volatility = if (cursor.is("immutable")) 'i' else if (cursor.is("stable")) 's' else 'v';
                    try cursor.advance();
                } else if (try cursor.take("strict")) {
                    if (strictness) return error.Syntax;
                    strictness = true;
                    out.strict = true;
                } else if (try cursor.take("called")) {
                    try cursor.expect("on");
                    try cursor.expect("null");
                    try cursor.expect("input");
                    if (strictness) return error.Syntax;
                    strictness = true;
                } else if (cursor.is("not") or cursor.is("leakproof")) {
                    const not = try cursor.take("not");
                    try cursor.expect("leakproof");
                    out.leakproof = !not;
                } else if (try cursor.take("security")) {
                    if (try cursor.take("definer")) {
                        out.security_definer = true;
                    } else try cursor.expect("invoker");
                } else if (cursor.is("external")) {
                    // [EXTERNAL] SECURITY { DEFINER | INVOKER }.
                    try cursor.advance();
                    try cursor.expect("security");
                    if (try cursor.take("definer")) {
                        out.security_definer = true;
                    } else try cursor.expect("invoker");
                } else if (try cursor.take("set")) {
                    try settingClause(cursor, out);
                } else if (try cursor.take("parallel")) {
                    out.parallel = if (try cursor.take("safe")) 2 else if (try cursor.take("restricted")) 1 else if (try cursor.take("unsafe")) 0 else return error.Syntax;
                } else if (cursor.is("cost") or cursor.is("rows")) {
                    const cost = cursor.is("cost");
                    try cursor.advance();
                    const number = try costValue(cursor);
                    if (cost) out.cost = number;
                } else if (try cursor.take("as")) {
                    if (body) return error.Syntax;
                    body = true;
                    // The body's statement offset (+1) when it is the text as
                    // written: dollar quoting, or '' quoting without a
                    // doubled quote (function_parse_error_transpose).
                    if (cursor.current.kind == .string and (cursor.current.form == .dollar or
                        (cursor.current.form == .standard and cursor.current.len == cursor.current.end - cursor.current.start))) out.body_at = cursor.current.start + 1;
                    out.body.len = try cursor.string(&out.body.bytes);
                    // AS 'obj_file', 'link_symbol' (C functions).
                    if (try cursor.takeSymbol(.comma)) {
                        link_len = try cursor.string(&link_symbol);
                        c_symbol = true;
                    }
                } else if (cursor.is("return") or cursor.is("begin")) {
                    // SQL-standard bodies (B11 wave 4): RETURN expression,
                    // kept as `SELECT expression`, and BEGIN ATOMIC
                    // statements END, kept as the statements. Both close
                    // the definition and imply LANGUAGE SQL. After AS:
                    // CreateFunction's 42601 (no position).
                    if (body) {
                        out.invalid = .duplicate_body;
                        return error.InvalidFunctionDefinition;
                    }
                    body = true;
                    out.sql_body = true;
                    try sqlBody(cursor, out);
                    break;
                } else if (cursor.is("support")) {
                    out.support = try supportName(cursor);
                } else if (cursor.is("window") or cursor.is("transform")) {
                    if (cursor.is("window")) {
                        if (procedure_attribute == 0) out.window = true;
                        try cursor.advance();
                        continue;
                    }
                    if (try cursor.take("transform")) {
                        if (out.transform_count != 0) return error.Syntax;
                        while (true) {
                            try cursor.expect("for");
                            try cursor.expect("type");
                            if (out.transform_count == out.transforms.len) return error.ProgramLimitExceeded;
                            out.transforms[out.transform_count] = try transformType(cursor);
                            out.transform_count += 1;
                            if (!try cursor.takeSymbol(.comma)) break;
                        }
                        continue;
                    }
                    return error.UnsupportedStatement;
                } else return error.Syntax;
            }
            try finish(cursor);
            if (procedure_attribute != 0) {
                out.invalid = .procedure_attribute;
                out.invalid_at = procedure_attribute - 1;
                return error.InvalidFunctionDefinition;
            }
            if (!body) return error.InvalidFunctionDefinition;
            // LANGUAGE C: the object file cannot be accessed (58P01, as
            // PostgreSQL for a missing library); a link symbol needs C.
            if (language and out.language == c_language) {
                // TEST BUILDS ONLY: the regression library's functions
                // (regress_helpers.sig); the symbol defaults to the name.
                if (comptime config.regress_helpers) regress: {
                    const helpers = @import("regress_helpers.sig");
                    if (!helpers.library(out.body.slice())) break :regress;
                    var symbol_text: [RC.arg_bytes]u8 = undefined;
                    const given = if (c_symbol) link_symbol[0..link_len] else out.name.slice();
                    if (given.len > symbol_text.len) break :regress;
                    @memcpy(symbol_text[0..given.len], given);
                    const helper = helpers.find(symbol_text[0..given.len]) orelse break :regress;
                    out.language = switch (helper.form) {
                        .native => regress_language,
                        .sql => 0,
                        .plpgsql => 1,
                    };
                    try out.body.set(if (helper.form == .native) symbol_text[0..given.len] else helper.body);
                    out.body_at = 0;
                    c_symbol = false;
                }
                if (out.language == c_language) return error.UndefinedFile;
            }
            if (c_symbol) {
                if (language and (out.language == 0 or out.language == 1 or out.language == internal_language)) out.invalid = .extra_as_item;
                return error.InvalidFunctionDefinition;
            }
            if (out.sql_body and language and out.language != 0) return error.InvalidFunctionDefinition;
            // LANGUAGE internal (B11 wave 6): the symbol must name a built-in
            // function (42883, "there is no built-in function named ...").
            if (language and out.language == internal_language and internalBody(out.body.slice()) == null) return error.UndefinedFunction;
            if (!language and !out.sql_body) return error.InvalidFunctionDefinition;
            try validateSignature(out);
        }

        /// A TRANSFORM clause's type name (func_type: words, a schema, a
        /// modifier and array bounds) as its span of the statement.
        fn transformType(cursor: *Cursor) Error!Span {
            var span: Span = .{ .start = cursor.start() };
            if (cursor.current.kind != .word and cursor.current.kind != .quoted_word) return error.Syntax;
            const double = cursor.is("double");
            const varying = cursor.is("character") or cursor.is("char") or cursor.is("bit");
            const zoned = cursor.is("time") or cursor.is("timestamp");
            span.end = cursor.after();
            try cursor.advance();
            if ((double and cursor.is("precision")) or (varying and cursor.is("varying"))) {
                span.end = cursor.after();
                try cursor.advance();
            } else if (cursor.symbol(.dot)) {
                try cursor.advance();
                if (cursor.current.kind != .word and cursor.current.kind != .quoted_word) return error.Syntax;
                span.end = cursor.after();
                try cursor.advance();
            }
            if (try cursor.takeSymbol(.lparen)) {
                while (!cursor.symbol(.rparen)) {
                    if (cursor.current.kind == .end) return error.Syntax;
                    try cursor.advance();
                }
                span.end = cursor.after();
                try cursor.advance();
            }
            if (zoned and (cursor.is("with") or cursor.is("without"))) {
                try cursor.advance();
                try cursor.expect("time");
                if (!cursor.is("zone")) return error.Syntax;
                span.end = cursor.after();
                try cursor.advance();
            }
            while (try cursor.takeSymbol(.lbracket)) {
                if (cursor.current.kind == .integer) try cursor.advance();
                if (!cursor.symbol(.rbracket)) return error.Syntax;
                span.end = cursor.after();
                try cursor.advance();
            }
            return span;
        }

        fn sqlBody(cursor: *Cursor, out: *CreateRoutine) Error!void {
            if (try cursor.take("return")) {
                const begin = cursor.start();
                var end = begin;
                while (!cursor.atEnd() and !cursor.symbol(.semicolon)) {
                    end = cursor.after();
                    try cursor.advance();
                }
                const expression = std.mem.trim(u8, cursor.source[begin..end], " \t\r\n");
                if (expression.len == 0) return error.Syntax;
                if (expression.len + 7 > out.body.bytes.len) return error.TextCapacity;
                // `SELECT ` stands before the expression as written.
                const expression_at = @intFromPtr(expression.ptr) - @intFromPtr(cursor.source.ptr);
                if (expression_at >= 7) out.body_at = expression_at - 7 + 1;
                @memcpy(out.body.bytes[0..7], "SELECT ");
                @memcpy(out.body.bytes[7..][0..expression.len], expression);
                out.body.len = expression.len + 7;
                out.sql_form = 1;
                return;
            }
            try cursor.expect("begin");
            try cursor.expect("atomic");
            out.sql_form = 2;
            const begin = cursor.start();
            var end = begin;
            var depth: usize = 0;
            var cases: usize = 0;
            // routine_body_stmt_list: the statements' starts (`;` at depth
            // 0 separates them); a RETURN statement and empty statements
            // (`;;`) make the kept text be rebuilt below.
            var starts: [64]usize = undefined;
            var stops: [64]usize = undefined;
            var count: usize = 0;
            var rebuild = false;
            var statement_start: ?usize = null;
            while (true) {
                if (cursor.atEnd()) return error.Syntax;
                if (cursor.symbol(.lparen)) depth += 1;
                if (cursor.symbol(.rparen) and depth > 0) depth -= 1;
                if (cursor.is("case")) cases += 1;
                if (cursor.is("end")) {
                    if (cases > 0) {
                        cases -= 1;
                    } else if (depth == 0) {
                        end = cursor.start();
                        try cursor.advance();
                        break;
                    }
                }
                if (depth == 0 and cases == 0 and cursor.symbol(.semicolon)) {
                    if (statement_start) |first| {
                        if (count < starts.len) {
                            starts[count] = first;
                            stops[count] = cursor.start();
                        }
                        count += 1;
                    } else rebuild = true;
                    statement_start = null;
                } else if (statement_start == null) {
                    statement_start = cursor.start();
                    if (cursor.is("return")) rebuild = true;
                }
                try cursor.advance();
            }
            if (statement_start) |first| {
                if (count < starts.len) {
                    starts[count] = first;
                    stops[count] = end;
                }
                count += 1;
            }
            if (rebuild and count <= starts.len) {
                // Each statement as written, `RETURN expr` kept as
                // `SELECT expr` (as a RETURN body is), `;` after each.
                var length: usize = 0;
                for (starts[0..count], stops[0..count]) |first, stop| {
                    var text = std.mem.trim(u8, cursor.source[first..stop], " \t\r\n");
                    var prefix: []const u8 = "";
                    out.sql_form = 2;
                    if (text.len > 6 and std.ascii.eqlIgnoreCase(text[0..6], "return") and std.ascii.isWhitespace(text[6])) {
                        prefix = "SELECT ";
                        text = std.mem.trim(u8, text[6..], " \t\r\n");
                        out.sql_form = 3;
                    }
                    const separator: []const u8 = if (length == 0) "" else "\n";
                    if (length + separator.len + prefix.len + text.len + 1 > out.body.bytes.len) return error.TextCapacity;
                    for ([_][]const u8{ separator, prefix, text, ";" }) |part| {
                        @memcpy(out.body.bytes[length..][0..part.len], part);
                        length += part.len;
                    }
                }
                out.body.len = length;
                return;
            }
            const statements = std.mem.trim(u8, cursor.source[begin..end], " \t\r\n");
            if (statements.len > out.body.bytes.len) return error.TextCapacity;
            @memcpy(out.body.bytes[0..statements.len], statements);
            out.body.len = statements.len;
            out.body_at = @intFromPtr(statements.ptr) - @intFromPtr(cursor.source.ptr) + 1;
        }

        /// The value text of `SET name FROM CURRENT` until CREATE replaces
        /// it with the session's current value (B11 wave 5).
        pub const from_current = "FROM CURRENT";

        /// NumericOnly after COST / ROWS, as the float4 pg_proc keeps.
        fn costValue(cursor: *Cursor) Error!f32 {
            const negative = try cursor.takeSymbol(.minus);
            if (!negative) _ = try cursor.takeSymbol(.plus);
            const token = cursor.current;
            if (token.kind != .integer and token.kind != .decimal) return error.Syntax;
            const number = std.fmt.parseFloat(f32, token.raw(cursor.source)) catch return error.Syntax;
            try cursor.advance();
            return if (negative) -number else number;
        }

        /// `SET name { TO | = } value [, ...]` or `SET name FROM CURRENT`:
        /// kept as `name=value`, the value's source text (a custom
        /// `prefix.name` too, B11 wave 5).
        fn settingClause(cursor: *Cursor, out: anytype) Error!void {
            var name = try cursor.anyIdentifier();
            if (try cursor.takeSymbol(.dot)) {
                const field = try cursor.anyIdentifier();
                if (name.len + 1 + field.len > config.name_bytes) return error.NameCapacity;
                name.bytes[name.len] = '.';
                @memcpy(name.bytes[name.len + 1 ..][0..field.len], field.slice());
                name.len += 1 + field.len;
            }
            var value: []const u8 = undefined;
            if (try cursor.take("from")) {
                try cursor.expect("current");
                value = from_current;
            } else {
                if (!try cursor.take("to")) try cursor.expectSymbol(.eq);
                const begin = cursor.start();
                var end = begin;
                while (true) {
                    _ = try cursor.takeSymbol(.minus);
                    const kind = cursor.current.kind;
                    if (kind != .word and kind != .quoted_word and kind != .string and kind != .integer and kind != .decimal) return error.Syntax;
                    end = cursor.after();
                    try cursor.advance();
                    if (!try cursor.takeSymbol(.comma)) break;
                }
                value = std.mem.trim(u8, cursor.source[begin..end], " \t\r\n");
            }
            const length = name.len + 1 + value.len + 1;
            if (out.settings_len + length > out.settings.len or out.setting_count == 255) return error.TextCapacity;
            @memcpy(out.settings[out.settings_len..][0..name.len], name.slice());
            out.settings[out.settings_len + name.len] = '=';
            @memcpy(out.settings[out.settings_len + name.len + 1 ..][0..value.len], value);
            out.settings[out.settings_len + length - 1] = 0;
            out.settings_len += length;
            out.setting_count += 1;
        }

        fn dropRoutine(cursor: *Cursor, pool: anytype, out: *DropRoutine) Error!void {
            out.* = .{};
            try cursor.expect("drop");
            out.aggregate = try cursor.take("aggregate");
            out.procedure = !out.aggregate and try cursor.take("procedure");
            out.any_kind = !out.procedure and !out.aggregate and try cursor.take("routine");
            if (!out.procedure and !out.aggregate and !out.any_kind) try cursor.expect("function");
            if (cursor.is("if")) {
                try cursor.advance();
                try cursor.expect("exists");
                out.if_exists = true;
            }
            out.name = try qualifiedName(cursor, &out.has_schema, &out.schema);
            try routineSignature(cursor, pool, out);
            if (cursor.symbol(.comma)) return error.UnsupportedStatement;
            if (try cursor.take("cascade")) out.cascade = true else _ = try cursor.take("restrict");
            try finish(cursor);
        }

        fn alterOwner(cursor: *Cursor, pool: anytype, out: *AlterOwner) Error!void {
            out.* = .{};
            try cursor.expect("alter");
            out.routine.aggregate = try cursor.take("aggregate");
            out.routine.procedure = !out.routine.aggregate and try cursor.take("procedure");
            out.routine.any_kind = !out.routine.procedure and !out.routine.aggregate and try cursor.take("routine");
            if (!out.routine.procedure and !out.routine.aggregate and !out.routine.any_kind) try cursor.expect("function");
            out.routine.name = try qualifiedName(cursor, &out.routine.has_schema, &out.routine.schema);
            try routineSignature(cursor, pool, &out.routine);
            if (try cursor.take("owner")) {
                try cursor.expect("to");
                out.owner = try executeRole(cursor);
                return finish(cursor);
            }
            if (try cursor.take("rename")) {
                try cursor.expect("to");
                out.action = .rename;
                out.new_name = try cursor.anyIdentifier();
                return finish(cursor);
            }
            if (cursor.is("set") and wordAt(cursor, "schema")) {
                try cursor.advance();
                try cursor.advance();
                out.action = .set_schema;
                out.new_name = try cursor.anyIdentifier();
                return finish(cursor);
            }
            if (cursor.is("depends") or cursor.is("no")) return error.UnsupportedStatement;
            // The action list (PostgreSQL alterfunc_opt_list), then RESTRICT.
            out.action = .attributes;
            var any = false;
            while (true) {
                if (out.procedure_attribute == 0 and (cursor.is("immutable") or cursor.is("stable") or cursor.is("volatile") or cursor.is("strict") or
                    cursor.is("called") or cursor.is("returns") or cursor.is("leakproof") or cursor.is("not") or cursor.is("parallel") or
                    cursor.is("cost") or cursor.is("rows") or cursor.is("support"))) out.procedure_attribute = cursor.start() + 1;
                if (cursor.is("immutable") or cursor.is("stable") or cursor.is("volatile")) {
                    out.volatility = if (cursor.is("immutable")) 'i' else if (cursor.is("stable")) 's' else 'v';
                    try cursor.advance();
                } else if (try cursor.take("strict")) {
                    out.strict = true;
                } else if (try cursor.take("called")) {
                    try cursor.expect("on");
                    try cursor.expect("null");
                    try cursor.expect("input");
                    out.strict = false;
                } else if (try cursor.take("returns")) {
                    try cursor.expect("null");
                    try cursor.expect("on");
                    try cursor.expect("null");
                    try cursor.expect("input");
                    out.strict = true;
                } else if (cursor.is("not") or cursor.is("leakproof")) {
                    const not = try cursor.take("not");
                    try cursor.expect("leakproof");
                    out.leakproof = !not;
                } else if (cursor.is("external") or cursor.is("security")) {
                    if (try cursor.take("external")) try cursor.expect("security") else try cursor.expect("security");
                    const definer = try cursor.take("definer");
                    if (!definer) try cursor.expect("invoker");
                    out.security_definer = definer;
                } else if (try cursor.take("parallel")) {
                    out.parallel = if (try cursor.take("safe")) 2 else if (try cursor.take("restricted")) 1 else if (try cursor.take("unsafe")) 0 else return error.Syntax;
                } else if (cursor.is("support")) {
                    out.support = try supportName(cursor);
                } else if (cursor.is("cost") or cursor.is("rows")) {
                    const cost = cursor.is("cost");
                    try cursor.advance();
                    const number = try costValue(cursor);
                    if (cost) out.cost = number;
                } else if (try cursor.take("set")) {
                    try settingClause(cursor, out);
                } else if (try cursor.take("reset")) {
                    if (try cursor.take("all")) {
                        out.reset_all = true;
                    } else {
                        var name = try cursor.anyIdentifier();
                        if (try cursor.takeSymbol(.dot)) {
                            const field = try cursor.anyIdentifier();
                            if (name.len + 1 + field.len > config.name_bytes) return error.NameCapacity;
                            name.bytes[name.len] = '.';
                            @memcpy(name.bytes[name.len + 1 ..][0..field.len], field.slice());
                            name.len += 1 + field.len;
                        }
                        try appendSetting(out, name.slice(), "");
                    }
                } else break;
                any = true;
            }
            if (!any) return error.Syntax;
            _ = try cursor.take("restrict");
            try finish(cursor);
        }

        /// SUPPORT any_name.
        fn supportName(cursor: *Cursor) Error!OperatorName {
            try cursor.advance();
            var out: OperatorName = .{ .start = cursor.start() };
            out.name = try qualifiedName(cursor, &out.has_schema, &out.schema);
            return out;
        }

        fn wordAt(cursor: *Cursor, word: []const u8) bool {
            const next = cursor.peek() catch return false;
            return next.kind == .word and types.keyword(next.raw(cursor.source), word);
        }

        /// One `name=value` setting entry (an empty value: RESET name).
        fn appendSetting(out: anytype, name: []const u8, value: []const u8) Error!void {
            const length = name.len + 1 + value.len + 1;
            if (out.settings_len + length > out.settings.len or out.setting_count == 255) return error.TextCapacity;
            @memcpy(out.settings[out.settings_len..][0..name.len], name);
            out.settings[out.settings_len + name.len] = '=';
            @memcpy(out.settings[out.settings_len + name.len + 1 ..][0..value.len], value);
            out.settings[out.settings_len + length - 1] = 0;
            out.settings_len += length;
            out.setting_count += 1;
        }

        fn routineSignature(cursor: *Cursor, pool: anytype, out: *DropRoutine) Error!void {
            if (out.aggregate) return aggregateSignature(cursor, pool, out);
            if (try cursor.takeSymbol(.lparen)) {
                out.has_args = true;
                if (!try cursor.takeSymbol(.rparen)) while (true) {
                    if (out.arg_count == config.routine_args) return error.ColumnCapacity;
                    // Only inputs identify a routine (OUT ones are skipped).
                    const leading_mode = cursor.is("in") or cursor.is("out") or cursor.is("inout") or cursor.is("variadic");
                    const arg = try argument(cursor, pool, true, false);
                    if (leading_mode or arg.mode != 'i') out.mode_marked = true;
                    if (!inputMode(arg.mode)) {
                        if (try cursor.takeSymbol(.rparen)) break;
                        try cursor.expectSymbol(.comma);
                        continue;
                    }
                    out.args[out.arg_count] = arg.oid;
                    out.arg_users[out.arg_count] = arg.user_type;
                    out.arg_count += 1;
                    if (try cursor.takeSymbol(.rparen)) break;
                    try cursor.expectSymbol(.comma);
                };
            }
        }

        /// An aggregate argument's type: `"any"` and `internal` beside the
        /// types a function takes (round 2).
        fn aggregateType(cursor: *Cursor, pool: anytype) Error!Arg {
            if (cursor.current.kind == .quoted_word and std.mem.eql(u8, cursor.lexeme(), "any")) {
                try cursor.advance();
                return .{ .oid = any_oid };
            }
            if (cursor.is("internal")) {
                try cursor.advance();
                return .{ .oid = internal_oid };
            }
            return typeOrUser(cursor, pool);
        }

        /// `[IN | VARIADIC] [name] type` of an aggregate's argument list.
        fn aggregateArgument(cursor: *Cursor, pool: anytype) Error!Arg {
            const arg_start = cursor.start();
            var mode: u8 = 'i';
            if (cursor.is("in") or cursor.is("variadic")) {
                const next = try cursor.peek();
                if (next.kind == .word or next.kind == .quoted_word) {
                    mode = if (cursor.is("in")) 'i' else 'v';
                    try cursor.advance();
                }
            }
            if (cursor.is("out") or cursor.is("inout")) return error.UnsupportedStatement;
            var probe = cursor.*;
            const typed = aggregateType(&probe, pool) catch null;
            const alone = typed != null and (probe.symbol(.comma) or probe.symbol(.rparen) or probe.is("order"));
            var name: Name = .{};
            if (!alone) name = try cursor.identifier();
            var arg = try aggregateType(cursor, pool);
            arg.name = name;
            arg.mode = mode;
            arg.start = arg_start;
            return arg;
        }

        /// `(*)`, `(args)`, `(args ORDER BY args)` or `(ORDER BY args)`.
        fn aggregateArguments(cursor: *Cursor, pool: anytype, args: *[config.routine_args]Arg, count: *usize, star: *bool, ordered: *bool, direct: *usize) Error!void {
            try cursor.expectSymbol(.lparen);
            if (try cursor.takeSymbol(.star)) {
                star.* = true;
                return cursor.expectSymbol(.rparen);
            }
            if (try cursor.takeSymbol(.rparen)) return error.Syntax;
            while (true) {
                if (!ordered.* and try cursor.take("order")) {
                    try cursor.expect("by");
                    ordered.* = true;
                    direct.* = count.*;
                }
                if (count.* == config.routine_args) return error.ColumnCapacity;
                args[count.*] = try aggregateArgument(cursor, pool);
                count.* += 1;
                if (try cursor.takeSymbol(.rparen)) break;
                if (cursor.is("order")) continue;
                try cursor.expectSymbol(.comma);
            }
            // makeOrderedSetArgs: a VARIADIC last direct argument takes one
            // VARIADIC aggregated argument of its type, kept once.
            if (ordered.* and direct.* != 0 and args[direct.* - 1].mode == 'v') {
                const last = &args[direct.* - 1];
                if (count.* - direct.* != 1 or args[direct.*].mode != 'v' or args[direct.*].oid != last.oid) return error.Syntax;
                count.* -= 1;
            }
        }

        fn aggregateSignature(cursor: *Cursor, pool: anytype, out: *DropRoutine) Error!void {
            var args: [config.routine_args]Arg = undefined;
            var count: usize = 0;
            var star = false;
            var ordered = false;
            var direct: usize = 0;
            if (!cursor.symbol(.lparen)) return error.Syntax;
            try aggregateArguments(cursor, pool, &args, &count, &star, &ordered, &direct);
            out.has_args = true;
            for (args[0..count]) |arg| {
                out.args[out.arg_count] = arg.oid;
                out.arg_users[out.arg_count] = arg.user_type;
                out.arg_count += 1;
            }
        }

        /// A support function name (`[schema.]name`).
        fn aggregateFunc(cursor: *Cursor) Error!AggregateFunc {
            var out: AggregateFunc = .{};
            out.name = try qualifiedName(cursor, &out.has_schema, &out.schema);
            // def_arg's func_type: `name(expr, ...)` parses as a type name
            // with modifiers, whose list defGetQualifiedName ignores
            // (`SFUNC = int4_sum(int8, int4)`).
            if (cursor.symbol(.lparen)) {
                try cursor.advance();
                if (cursor.symbol(.rparen)) return error.Syntax;
                var depth: usize = 1;
                while (!cursor.atEnd()) {
                    if (cursor.symbol(.lparen)) depth += 1;
                    if (cursor.symbol(.rparen)) {
                        depth -= 1;
                        if (depth == 0) {
                            try cursor.advance();
                            return out;
                        }
                    }
                    try cursor.advance();
                }
                return error.Syntax;
            }
            return out;
        }

        /// CREATE [OR REPLACE] AGGREGATE name (args) (definition) or the old
        /// form name (definition with BASETYPE).
        fn createAggregate(cursor: *Cursor, pool: anytype, out: *CreateAggregate) Error!void {
            try cursor.expect("create");
            if (try cursor.take("or")) {
                try cursor.expect("replace");
                out.replace = true;
            }
            try cursor.expect("aggregate");
            out.name = try qualifiedName(cursor, &out.has_schema, &out.schema);
            // The new form has two parenthesized lists.
            var probe = cursor.*;
            if (!probe.symbol(.lparen)) return error.Syntax;
            try probe.advance();
            const word = probe.current.kind == .word or probe.current.kind == .quoted_word;
            var old = false;
            if (word) {
                const next = try probe.peek();
                old = next.kind == .symbol and next.symbol == .eq;
            }
            if (old) {
                out.old_style = true;
            } else try aggregateArguments(cursor, pool, &out.args, &out.arg_count, &out.star, &out.ordered, &out.direct_count);
            try cursor.expectSymbol(.lparen);
            while (true) {
                const key_token = cursor.current;
                if (key_token.kind != .word and key_token.kind != .quoted_word) return error.Syntax;
                const key = try cursor.anyIdentifier();
                // A quoted key is compared as written (PostgreSQL warns
                // about "Sfunc").
                const k = key.slice();
                const quoted = key_token.kind == .quoted_word;
                const known = !quoted;
                if (try cursor.takeSymbol(.eq)) {
                    if (known and (eq(k, "sfunc") or eq(k, "sfunc1"))) {
                        out.sfunc = try aggregateFunc(cursor);
                    } else if (known and (eq(k, "stype") or eq(k, "stype1"))) {
                        out.stype = try aggregateType(cursor, pool);
                        out.has_stype = true;
                    } else if (known and eq(k, "basetype")) {
                        if (cursor.current.kind == .string) {
                            var buffer: [64]u8 = undefined;
                            const len = try cursor.string(&buffer);
                            if (types.keyword(buffer[0..len], "any")) {
                                out.basetype = .{ .oid = any_oid };
                            } else return error.UnsupportedStatement;
                        } else out.basetype = try aggregateType(cursor, pool);
                        out.has_basetype = true;
                    } else if (known and (eq(k, "initcond") or eq(k, "initcond1") or eq(k, "minitcond"))) {
                        var quoted_value: lexer.Quoted = undefined;
                        if (cursor.current.kind == .string) {
                            quoted_value = cursor.current.quoted();
                        } else if (cursor.symbol(.minus) or cursor.symbol(.plus)) {
                            // A signed number (def_arg NumericOnly).
                            const start = cursor.current.start;
                            try cursor.advance();
                            if (cursor.current.kind != .integer and cursor.current.kind != .decimal) return error.Syntax;
                            quoted_value = .{ .start = start, .end = cursor.current.end, .len = cursor.current.end - start, .form = .standard };
                        } else {
                            // A bare word or number stands for its text.
                            quoted_value = .{ .start = cursor.current.start, .end = cursor.current.end, .len = cursor.current.end - cursor.current.start, .form = .standard };
                        }
                        try cursor.advance();
                        if (eq(k, "minitcond")) out.minitcond = quoted_value else out.initcond = quoted_value;
                    } else if (known and eq(k, "finalfunc")) {
                        out.finalfunc = try aggregateFunc(cursor);
                    } else if (known and eq(k, "combinefunc")) {
                        out.combinefunc = try aggregateFunc(cursor);
                    } else if (known and eq(k, "serialfunc")) {
                        out.serialfunc = try aggregateFunc(cursor);
                    } else if (known and eq(k, "deserialfunc")) {
                        out.deserialfunc = try aggregateFunc(cursor);
                    } else if (known and eq(k, "msfunc")) {
                        out.msfunc = try aggregateFunc(cursor);
                    } else if (known and eq(k, "minvfunc")) {
                        out.minvfunc = try aggregateFunc(cursor);
                    } else if (known and eq(k, "mfinalfunc")) {
                        out.mfinalfunc = try aggregateFunc(cursor);
                    } else if (known and eq(k, "mstype")) {
                        out.mstype = try aggregateType(cursor, pool);
                        out.has_mstype = true;
                    } else if (known and (eq(k, "sspace") or eq(k, "msspace"))) {
                        if (cursor.current.kind != .integer) return error.Syntax;
                        const value: i32 = @intCast(@min(cursor.current.integer, std.math.maxInt(i32)));
                        try cursor.advance();
                        if (eq(k, "sspace")) out.sspace = value else out.msspace = value;
                    } else if (known and (eq(k, "finalfunc_extra") or eq(k, "mfinalfunc_extra"))) {
                        const value = try booleanValue(cursor);
                        if (eq(k, "finalfunc_extra")) out.final_extra = value else out.mfinal_extra = value;
                    } else if (known and (eq(k, "finalfunc_modify") or eq(k, "mfinalfunc_modify"))) {
                        const word_value = try cursor.anyIdentifier();
                        const mode: u8 = if (eq(word_value.slice(), "read_only")) 'r' else if (eq(word_value.slice(), "shareable")) 's' else if (eq(word_value.slice(), "read_write")) 'w' else return error.InvalidParameterValue;
                        if (eq(k, "finalfunc_modify")) out.final_modify = mode else out.mfinal_modify = mode;
                    } else if (known and eq(k, "sortop")) {
                        // An operator symbol, or OPERATOR(schema.op).
                        if (cursor.current.kind == .word and cursor.is("operator")) return error.UnsupportedStatement;
                        const raw = cursor.current.whole(cursor.source);
                        if (raw.len == 0 or raw.len > out.sortop.len) return error.Syntax;
                        @memcpy(out.sortop[0..raw.len], raw);
                        out.sortop_len = @intCast(raw.len);
                        try cursor.advance();
                    } else if (known and eq(k, "parallel")) {
                        const word_value = try cursor.anyIdentifier();
                        out.parallel = if (eq(word_value.slice(), "safe")) 's' else if (eq(word_value.slice(), "restricted")) 'r' else if (eq(word_value.slice(), "unsafe")) 'u' else 'x';
                    } else if (known and eq(k, "hypothetical")) {
                        out.hypothetical = try booleanValue(cursor);
                    } else {
                        try skipDefinitionValue(cursor);
                        try noteUnknown(out, key);
                    }
                } else if (known and eq(k, "hypothetical")) {
                    out.hypothetical = true;
                } else if (known and (eq(k, "finalfunc_extra") or eq(k, "mfinalfunc_extra"))) {
                    if (eq(k, "finalfunc_extra")) out.final_extra = true else out.mfinal_extra = true;
                } else try noteUnknown(out, key);
                if (try cursor.takeSymbol(.rparen)) break;
                try cursor.expectSymbol(.comma);
            }
            try finish(cursor);
        }

        fn eq(a: []const u8, comptime b: []const u8) bool {
            return std.mem.eql(u8, a, b);
        }

        fn noteUnknown(out: *CreateAggregate, key: Name) Error!void {
            if (out.unknown_count == out.unknown.len) return error.ProgramLimitExceeded;
            out.unknown[out.unknown_count] = key;
            out.unknown_count += 1;
        }

        /// true / false / on / off / 1 / 0 (PostgreSQL's defGetBoolean).
        fn booleanValue(cursor: *Cursor) Error!bool {
            if (cursor.current.kind == .integer) {
                const value = cursor.current.integer;
                try cursor.advance();
                if (value > 1) return error.InvalidParameterValue;
                return value == 1;
            }
            const word_value = try cursor.anyIdentifier();
            const text = word_value.slice();
            if (eq(text, "true") or eq(text, "on")) return true;
            if (eq(text, "false") or eq(text, "off")) return false;
            return error.InvalidParameterValue;
        }

        /// One definition value of an unrecognized attribute: a word, a
        /// qualified name, a type with brackets, a string or a number.
        fn skipDefinitionValue(cursor: *Cursor) Error!void {
            var depth: usize = 0;
            while (!cursor.atEnd()) {
                if (depth == 0 and (cursor.symbol(.comma) or cursor.symbol(.rparen))) return;
                if (cursor.symbol(.lparen) or cursor.symbol(.lbracket)) depth += 1;
                if ((cursor.symbol(.rparen) or cursor.symbol(.rbracket)) and depth > 0) depth -= 1;
                try cursor.advance();
            }
        }

        /// Privilege words other than EXECUTE (1-based into
        /// routine_privilege_words; 0 for none).
        pub const routine_privilege_words = [_][]const u8{ "USAGE", "SELECT", "INSERT", "UPDATE", "DELETE", "TRUNCATE", "REFERENCES", "TRIGGER", "CREATE", "CONNECT", "TEMPORARY", "TEMP", "MAINTAIN" };

        fn routinePrivilegeIndex(cursor: Cursor) u8 {
            if (cursor.current.kind != .word) return 0;
            const raw = cursor.current.raw(cursor.source);
            for (routine_privilege_words, 1..) |word, index| {
                if (std.ascii.eqlIgnoreCase(raw, word)) return @intCast(index);
            }
            return 0;
        }

        fn executeGrant(cursor: *Cursor, pool: anytype, out: *ExecuteGrant, comptime revoke: bool) Error!void {
            try cursor.expect(if (revoke) "revoke" else "grant");
            if (revoke and try cursor.take("grant")) {
                try cursor.expect("option");
                try cursor.expect("for");
                out.option = true;
            }
            if (try cursor.take("all")) {
                _ = try cursor.take("privileges");
            } else if (routinePrivilegeIndex(cursor.*) != 0) {
                out.invalid_privilege = routinePrivilegeIndex(cursor.*);
                try cursor.advance();
            } else try cursor.expect("execute");
            try cursor.expect("on");
            if (try cursor.take("all")) {
                out.all_kind = if (try cursor.take("functions")) 'f' else if (try cursor.take("procedures")) 'p' else blk: {
                    try cursor.expect("routines");
                    break :blk 0;
                };
                try cursor.expect("in");
                try cursor.expect("schema");
                while (true) {
                    if (out.schema_count == out.schemas.len) return error.ProgramLimitExceeded;
                    out.schemas[out.schema_count] = try cursor.identifier();
                    out.schema_count += 1;
                    if (!try cursor.takeSymbol(.comma)) break;
                }
            }
            const any_kind = out.schema_count == 0 and try cursor.take("routine");
            const procedure = out.schema_count == 0 and !any_kind and try cursor.take("procedure");
            if (out.schema_count == 0 and !procedure and !any_kind) try cursor.expect("function");
            while (out.schema_count == 0) {
                if (out.target_count == out.targets.len) return error.ProgramLimitExceeded;
                const target = &out.targets[out.target_count];
                target.routine.procedure = procedure;
                target.routine.any_kind = any_kind;
                target.routine.name = try cursor.identifier();
                if (try cursor.takeSymbol(.dot)) {
                    target.routine.has_schema = true;
                    target.schema = target.routine.name;
                    target.routine.schema = target.schema;
                    if (!types.same(target.schema.slice(), "public") and !types.same(target.schema.slice(), "pg_catalog")) return error.UnsupportedStatement;
                    target.routine.name = try cursor.identifier();
                }
                try routineSignature(cursor, pool, &target.routine);
                out.target_count += 1;
                if (!try cursor.takeSymbol(.comma)) break;
            }
            try cursor.expect(if (revoke) "from" else "to");
            while (true) {
                if (out.grantee_count == out.grantees.len) return error.ProgramLimitExceeded;
                out.grantees[out.grantee_count] = try executeRole(cursor);
                out.grantee_count += 1;
                if (!try cursor.takeSymbol(.comma)) break;
            }
            if (!revoke and try cursor.take("with")) {
                try cursor.expect("grant");
                try cursor.expect("option");
                out.option = true;
            }
            if (try cursor.take("granted")) {
                try cursor.expect("by");
                out.grantor = try executeRole(cursor);
            }
            if (revoke) {
                out.cascade = try cursor.take("cascade");
                if (!out.cascade) _ = try cursor.take("restrict");
            }
            try finish(cursor);
        }

        fn executeRole(cursor: *Cursor) Error!catalog_objects.Grantee {
            if (cursor.current.kind == .word) {
                const kind: ?catalog_objects.GranteeKind = if (cursor.is("public")) .public
                    else if (cursor.is("current_user")) .current_user
                    else if (cursor.is("current_role")) .current_role
                    else if (cursor.is("session_user")) .session_user else null;
                if (kind) |special| {
                    try cursor.advance();
                    return .{ .kind = special };
                }
                _ = try cursor.take("group");
                if (cursor.is("user") or cursor.is("none")) return error.Syntax;
            }
            const token = cursor.current;
            _ = try cursor.identifier();
            return .{ .name = .{
                .span = .{ .start = token.start, .len = token.end - token.start },
                .quoted = token.kind == .quoted_word, .len = token.len,
            } };
        }

        /// The end of an expression starting at the cursor: the first `,`
        /// or `)` at depth 0 (CALL arguments). Leaves the cursor there.
        fn argumentEnd(cursor: *Cursor) Error!usize {
            var depth: usize = 0;
            while (!cursor.atEnd()) {
                if (cursor.symbol(.lparen) or cursor.symbol(.lbracket)) depth += 1;
                if (cursor.symbol(.rparen) or cursor.symbol(.rbracket)) {
                    if (depth == 0) return cursor.start();
                    depth -= 1;
                }
                if (depth == 0 and cursor.symbol(.comma)) return cursor.start();
                try cursor.advance();
            }
            return error.Syntax;
        }

        /// `[schema.]name`: the schema is resolved when the statement runs.
        fn qualifiedName(cursor: *Cursor, has_schema: *bool, schema: *Name) Error!Name {
            // SET is an unreserved keyword in PostgreSQL: a routine may be
            // named set (fast_default's set(tabname)).
            var name = if (cursor.current.kind == .word and cursor.current.keyword == .set) try cursor.anyIdentifier() else try cursor.identifier();
            if (try cursor.takeSymbol(.dot)) {
                has_schema.* = true;
                schema.* = name;
                name = try cursor.identifier();
            }
            return name;
        }

        fn call(cursor: *Cursor, out: *Call) Error!void {
            out.* = .{};
            try cursor.expect("call");
            out.name = try qualifiedName(cursor, &out.has_schema, &out.schema);
            try cursor.expectSymbol(.lparen);
            var named = false;
            if (!try cursor.takeSymbol(.rparen)) while (true) {
                if (out.arg_count == config.routine_args) return error.ColumnCapacity;
                // VARIADIC only on the last argument; no positional one
                // after a named one (42601).
                if (out.variadic) return error.Syntax;
                if (cursor.is("variadic")) {
                    try cursor.advance();
                    out.variadic = true;
                }
                if (try namedAhead(cursor)) {
                    out.names[out.arg_count] = try cursor.identifier();
                    try cursor.advance();
                    try cursor.advance();
                    named = true;
                } else if (named) return error.Syntax;
                const begin = cursor.start();
                if (cursor.symbol(.comma) or cursor.symbol(.rparen)) return error.Syntax;
                const end = try argumentEnd(cursor);
                out.args[out.arg_count] = .{ .start = begin, .end = end };
                out.arg_count += 1;
                if (try cursor.takeSymbol(.rparen)) break;
                try cursor.expectSymbol(.comma);
            };
            try finish(cursor);
        }

        /// `name =>` or `name :=` (adjacent symbols) at the cursor.
        fn namedAhead(cursor: *const Cursor) Error!bool {
            if (cursor.current.kind != .word and cursor.current.kind != .quoted_word) return false;
            var copy = cursor.tokens;
            const second = try copy.next();
            if (second.kind != .symbol or (second.symbol != .eq and second.symbol != .colon)) return false;
            const third = try copy.next();
            if (third.kind != .symbol or third.start != second.end) return false;
            return (second.symbol == .eq and third.symbol == .gt) or (second.symbol == .colon and third.symbol == .eq);
        }

        fn doBlock(cursor: *Cursor, out: *DoBlock) Error!void {
            out.* = .{};
            try cursor.expect("do");
            var language = false;
            var body = false;
            while (!cursor.atEnd() and !cursor.symbol(.semicolon)) {
                if (try cursor.take("language")) {
                    if (language) return error.Syntax;
                    language = true;
                    var buffer: [32]u8 = undefined;
                    if (cursor.current.kind == .string) {
                        const len = try cursor.string(&buffer);
                        if (types.keyword(buffer[0..len], "sql")) return error.UnsupportedStatement;
                        if (!types.keyword(buffer[0..len], "plpgsql")) return error.UndefinedObject;
                    } else {
                        if (cursor.is("sql")) return error.UnsupportedStatement;
                        if (!cursor.is("plpgsql")) return error.UndefinedObject;
                        try cursor.advance();
                    }
                } else if (cursor.current.kind == .string) {
                    if (body) return error.Syntax;
                    body = true;
                    if (cursor.current.form == .dollar or (cursor.current.form == .standard and cursor.current.len == cursor.current.end - cursor.current.start)) out.body_at = cursor.current.start + 1;
                    out.body.len = try cursor.string(&out.body.bytes);
                } else return error.Syntax;
            }
            try finish(cursor);
            if (!body) return error.Syntax;
        }

        fn tableName(cursor: *Cursor) Error!TableName {
            var out: TableName = .{ .name = try cursor.identifier() };
            if (try cursor.takeSymbol(.dot)) {
                out.schema = out.name;
                out.name = try cursor.identifier();
            }
            return out;
        }

        /// The text inside a parenthesized condition; the cursor ends after `)`.
        fn parenthesized(cursor: *Cursor) Error!Span {
            try cursor.expectSymbol(.lparen);
            const begin = cursor.start();
            var depth: usize = 0;
            while (!cursor.atEnd()) {
                if (cursor.symbol(.lparen)) depth += 1;
                if (cursor.symbol(.rparen)) {
                    if (depth == 0) {
                        const end = cursor.start();
                        try cursor.advance();
                        if (end == begin) return error.Syntax;
                        return .{ .start = begin, .end = end };
                    }
                    depth -= 1;
                }
                try cursor.advance();
            }
            return error.Syntax;
        }

        fn createTrigger(cursor: *Cursor, out: *CreateTrigger) Error!void {
            out.* = .{};
            try cursor.expect("create");
            if (try cursor.take("or")) {
                try cursor.expect("replace");
                out.replace = true;
            }
            // CREATE OR REPLACE CONSTRAINT TRIGGER is 0A000 in PostgreSQL.
            if (out.replace and cursor.is("constraint")) return error.UnsupportedStatement;
            out.constraint = try cursor.take("constraint");
            try cursor.expect("trigger");
            out.name = try cursor.identifier();
            if (out.constraint) {
                // A constraint trigger is AFTER ... FOR EACH ROW (grammar).
                try cursor.expect("after");
            } else if (try cursor.take("before")) {
                out.tgtype |= routine_catalog.tg_before;
            } else if (try cursor.take("instead")) {
                try cursor.expect("of");
                out.tgtype |= routine_catalog.tg_instead;
            } else try cursor.expect("after");
            var duplicate = false;
            while (true) {
                const bit: u8 = if (try cursor.take("insert")) routine_catalog.tg_insert else if (try cursor.take("delete")) routine_catalog.tg_delete else if (try cursor.take("truncate")) routine_catalog.tg_truncate else blk: {
                    try cursor.expect("update");
                    if (try cursor.take("of")) while (true) {
                        if (out.column_count == config.columns) return error.ColumnCapacity;
                        out.columns[out.column_count] = try cursor.identifier();
                        out.column_count += 1;
                        if (!try cursor.takeSymbol(.comma)) break;
                    };
                    break :blk routine_catalog.tg_update;
                };
                // An event listed twice is a syntax error in PostgreSQL,
                // reported at the ON after the list.
                if (out.tgtype & bit != 0) duplicate = true;
                out.tgtype |= bit;
                if (!try cursor.take("or")) break;
            }
            if (duplicate) {
                if (!cursor.is("on")) return error.Syntax;
                out.duplicate_events = cursor.start() + 1;
            }
            try cursor.expect("on");
            out.table = try tableName(cursor);
            if (out.constraint) {
                if (try cursor.take("from")) {
                    out.from = try tableName(cursor);
                    out.has_from = true;
                }
                // [NOT] DEFERRABLE and INITIALLY IMMEDIATE / DEFERRED, in
                // any order; INITIALLY DEFERRED alone is DEFERRABLE.
                var not_deferrable = false;
                var said_deferrable = false;
                while (true) {
                    if (try cursor.take("deferrable")) {
                        said_deferrable = true;
                    } else if (cursor.is("not")) {
                        try cursor.advance();
                        try cursor.expect("deferrable");
                        not_deferrable = true;
                    } else if (try cursor.take("initially")) {
                        if (try cursor.take("deferred")) {
                            out.initially_deferred = true;
                        } else try cursor.expect("immediate");
                    } else break;
                }
                if (not_deferrable and (said_deferrable or out.initially_deferred)) return error.Syntax;
                out.deferrable = said_deferrable or out.initially_deferred;
                try cursor.expect("for");
                _ = try cursor.take("each");
                try cursor.expect("row");
                out.tgtype |= routine_catalog.tg_row;
            } else {
                if (try cursor.take("referencing")) while (true) {
                    const new = try cursor.take("new");
                    if (!new) try cursor.expect("old");
                    if (try cursor.take("row")) {
                        out.row_variable = true;
                    } else try cursor.expect("table");
                    _ = try cursor.take("as");
                    const name = try cursor.identifier();
                    const slot = if (new) &out.new_table else &out.old_table;
                    if (slot.len != 0 and out.repeated == 0) out.repeated = if (new) 2 else 1;
                    if (slot.len == 0) slot.* = name;
                    if (!cursor.is("old") and !cursor.is("new")) break;
                };
                if (try cursor.take("for")) {
                    _ = try cursor.take("each");
                    if (try cursor.take("row")) {
                        out.tgtype |= routine_catalog.tg_row;
                    } else try cursor.expect("statement");
                }
            }
            if (try cursor.take("when")) out.when = try parenthesized(cursor);
            try cursor.expect("execute");
            if (!try cursor.take("function")) try cursor.expect("procedure");
            out.function = try qualifiedName(cursor, &out.has_function_schema, &out.function_schema);
            if (cursor.symbol(.dot)) return error.UnsupportedStatement;
            try cursor.expectSymbol(.lparen);
            if (!try cursor.takeSymbol(.rparen)) while (true) {
                // Arguments are literal strings, numbers or simple names.
                var buffer: [RC.arg_bytes]u8 = undefined;
                var len: usize = 0;
                switch (cursor.current.kind) {
                    .string => len = try cursor.string(&buffer),
                    .integer, .decimal, .word, .quoted_word => {
                        const raw = cursor.lexeme();
                        if (raw.len > buffer.len) return error.TextCapacity;
                        @memcpy(buffer[0..raw.len], raw);
                        len = raw.len;
                        try cursor.advance();
                    },
                    else => return error.Syntax,
                }
                for (buffer[0..len]) |byte| if (byte == 0) return error.CharacterNotInRepertoire;
                if (out.args_len + len + 1 > out.args.len or out.nargs == 255) return error.TextCapacity;
                @memcpy(out.args[out.args_len..][0..len], buffer[0..len]);
                out.args[out.args_len + len] = 0;
                out.args_len += len + 1;
                out.nargs += 1;
                if (try cursor.takeSymbol(.rparen)) break;
                try cursor.expectSymbol(.comma);
            };
            try finish(cursor);
        }

        fn dropObject(cursor: *Cursor, comptime what: []const u8, out: *DropObject) Error!void {
            out.* = .{};
            try cursor.expect("drop");
            try cursor.expect(what);
            if (cursor.is("if")) {
                try cursor.advance();
                try cursor.expect("exists");
                out.if_exists = true;
            }
            out.name = try cursor.identifier();
            try cursor.expect("on");
            out.table = try tableName(cursor);
            if (try cursor.take("cascade")) out.cascade = true else _ = try cursor.take("restrict");
            try finish(cursor);
        }

        fn createRule(cursor: *Cursor, out: *CreateRule) Error!void {
            out.* = .{};
            try cursor.expect("create");
            if (try cursor.take("or")) {
                try cursor.expect("replace");
                out.replace = true;
            }
            try cursor.expect("rule");
            out.name = try cursor.identifier();
            try cursor.expect("as");
            try cursor.expect("on");
            // ON SELECT rules: only a view's own (DefineQueryRewrite refuses
            // them on other relations; replacing a view's is outside the
            // subset). The action is not parsed further.
            if (try cursor.take("select")) {
                out.event = '1';
                try cursor.expect("to");
                out.table = try tableName(cursor);
                while (!cursor.atEnd() and !cursor.symbol(.semicolon)) try cursor.advance();
                return finish(cursor);
            }
            out.event = if (try cursor.take("insert")) '3' else if (try cursor.take("update")) '2' else blk: {
                try cursor.expect("delete");
                break :blk '4';
            };
            try cursor.expect("to");
            out.table = try tableName(cursor);
            if (try cursor.take("where")) {
                const begin = cursor.start();
                var end = begin;
                while (!cursor.atEnd() and !cursor.is("do")) {
                    end = cursor.after();
                    try cursor.advance();
                }
                if (cursor.atEnd() or end == begin) return error.Syntax;
                out.where = .{ .start = begin, .end = end };
            }
            try cursor.expect("do");
            if (try cursor.take("instead")) {
                out.instead = true;
            } else _ = try cursor.take("also");
            if (try cursor.take("nothing")) return finish(cursor);
            // One action statement (gram.y RuleActionStmt: SELECT, VALUES,
            // INSERT, UPDATE, DELETE or NOTIFY), or several in parentheses.
            if (cursor.symbol(.lparen)) {
                out.action = try parenthesized(cursor);
                out.multiple = true;
            } else {
                const begin = cursor.start();
                var end = begin;
                var depth: usize = 0;
                while (!cursor.atEnd()) {
                    if (cursor.symbol(.lparen)) depth += 1;
                    if (cursor.symbol(.rparen) and depth > 0) depth -= 1;
                    if (depth == 0 and cursor.symbol(.semicolon)) break;
                    end = cursor.after();
                    try cursor.advance();
                }
                if (end == begin) return error.Syntax;
                out.action = .{ .start = begin, .end = end };
            }
            try finish(cursor);
            if (out.action.end == out.action.start) return error.Syntax;
            var statements: Statements = .{ .source = cursor.source[0..out.action.end], .position = out.action.start };
            var count: usize = 0;
            while (try statements.next()) |span| {
                const text = cursor.source[span.start..span.end];
                const word = firstWordOf(text);
                // NOTIFY actions (B11 wave 6) run once per statement, so a
                // conditional rule cannot have one (42P17).
                if (types.keyword(word, "notify")) {
                    if (out.where.end != out.where.start) return error.InvalidObjectDefinition;
                    count += 1;
                    continue;
                }
                const known = types.keyword(word, "insert") or types.keyword(word, "update") or types.keyword(word, "delete") or types.keyword(word, "with") or
                    types.keyword(word, "select") or types.keyword(word, "values");
                if (!known) return error.Syntax;
                // RETURNING in non-INSTEAD or conditional rules: worded by
                // Database.ruleReturningList.
                count += 1;
            }
            if (count == 0) return error.Syntax;
        }

        /// `word` outside parentheses in a statement's text.
        fn topLevelWord(text: []const u8, comptime word: []const u8) Error!bool {
            var cursor = try Cursor.init(text, 0);
            var depth: usize = 0;
            while (!cursor.atEnd()) {
                if (cursor.symbol(.lparen)) depth += 1;
                if (cursor.symbol(.rparen) and depth > 0) depth -= 1;
                if (depth == 0 and cursor.is(word)) return true;
                try cursor.advance();
            }
            return false;
        }

        /// The keyword of a statement's own command: the first word, or the
        /// word after a WITH list ("" when the text has none).
        pub fn commandWordOf(text: []const u8) []const u8 {
            const first = firstWordOf(text);
            if (!types.keyword(first, "with")) return first;
            var cursor = Cursor.init(text, 0) catch return "";
            var depth: usize = 0;
            while (!cursor.atEnd()) {
                if (cursor.symbol(.lparen)) depth += 1;
                if (cursor.symbol(.rparen) and depth > 0) depth -= 1;
                if (depth == 0) inline for (.{ "select", "values", "insert", "update", "delete", "merge" }) |word| {
                    if (cursor.is(word)) return word;
                };
                cursor.advance() catch return "";
            }
            return "";
        }

        pub fn firstWordOf(text: []const u8) []const u8 {
            var at: usize = 0;
            while (at < text.len and !types.letter(text[at])) at += 1;
            var end = at;
            while (end < text.len and (types.letter(text[end]) or types.digit(text[end]))) end += 1;
            return text[at..end];
        }

        /// Parses a routine statement (`classify` returned its kind).
        pub fn parse(source: []const u8, pool: anytype, out: *Statement) Error!void {
            var cursor = try Cursor.init(source, 0);
            parseAt(source, pool, out, &cursor) catch |err| {
                // gram.y reports the lookahead token of a syntax error.
                if (err == error.Syntax and pool.syntax_kind == .none) {
                    if (cursor.atEnd()) {
                        pool.syntax_kind = .end_of_input;
                        pool.syntax_start = source.len;
                        pool.syntax_end = source.len;
                    } else return syntaxNear(pool, cursor.current.start - cursor.current.prefix, cursor.current.end + cursor.current.suffix);
                }
                return err;
            };
        }

        fn parseAt(source: []const u8, pool: anytype, out: *Statement, cursor: *Cursor) Error!void {
            const kind = classify(source) orelse return error.Syntax;
            switch (kind) {
                .create_function, .create_procedure => {
                    out.* = if (kind == .create_function) .{ .create_function = .{} } else .{ .create_procedure = .{} };
                    try createRoutine(cursor, pool, if (kind == .create_function) &out.create_function else &out.create_procedure);
                },
                .drop_function, .drop_procedure => {
                    out.* = if (kind == .drop_function) .{ .drop_function = .{} } else .{ .drop_procedure = .{} };
                    try dropRoutine(cursor, pool, if (kind == .drop_function) &out.drop_function else &out.drop_procedure);
                },
                .alter_function, .alter_procedure => {
                    out.* = if (kind == .alter_function) .{ .alter_function = .{} } else .{ .alter_procedure = .{} };
                    try alterOwner(cursor, pool, if (kind == .alter_function) &out.alter_function else &out.alter_procedure);
                },
                .call => {
                    out.* = .{ .call = .{} };
                    try call(cursor, &out.call);
                },
                .do_block => {
                    out.* = .{ .do_block = .{} };
                    try doBlock(cursor, &out.do_block);
                },
                .create_trigger => {
                    out.* = .{ .create_trigger = .{} };
                    try createTrigger(cursor, &out.create_trigger);
                },
                .drop_trigger => {
                    out.* = .{ .drop_trigger = .{} };
                    try dropObject(cursor, "trigger", &out.drop_trigger);
                },
                .create_rule => {
                    out.* = .{ .create_rule = .{} };
                    try createRule(cursor, &out.create_rule);
                },
                .drop_rule => {
                    out.* = .{ .drop_rule = .{} };
                    try dropObject(cursor, "rule", &out.drop_rule);
                },
                .alter_trigger => {
                    out.* = .{ .alter_trigger = .{} };
                    try cursor.expect("alter");
                    if (try cursor.take("table")) {
                        const target = &out.alter_trigger;
                        if (try cursor.take("if")) {
                            try cursor.expect("exists");
                            target.if_exists = true;
                        }
                        target.only = try cursor.take("only");
                        target.table = try tableName(cursor);
                        if (try cursor.take("disable")) {
                            target.enable = 'D';
                        } else {
                            try cursor.expect("enable");
                            target.enable = if (try cursor.take("replica")) 'R' else if (try cursor.take("always")) 'A' else 'O';
                        }
                        // ALTER TABLE ... ENABLE / DISABLE RULE name.
                        if (try cursor.take("rule")) {
                            const rule = target.*;
                            out.* = .{ .alter_rule = rule };
                            out.alter_rule.name = try cursor.identifier();
                            try finish(cursor);
                            return;
                        }
                        try cursor.expect("trigger");
                        target.system = try cursor.take("all");
                        if (!target.system and !(try cursor.take("user"))) target.name = try cursor.identifier();
                        try finish(cursor);
                        return;
                    }
                    try cursor.expect("trigger");
                    out.alter_trigger.name = try cursor.identifier();
                    try cursor.expect("on");
                    out.alter_trigger.table = try tableName(cursor);
                    // ALTER TRIGGER ... [NO] DEPENDS ON EXTENSION: no
                    // extensions own triggers here.
                    if (cursor.is("depends") or cursor.is("no")) return error.UnsupportedStatement;
                    try cursor.expect("rename");
                    try cursor.expect("to");
                    out.alter_trigger.new_name = try cursor.identifier();
                    try finish(cursor);
                },
                .alter_rule => {
                    out.* = .{ .alter_rule = .{} };
                    try cursor.expect("alter");
                    try cursor.expect("rule");
                    out.alter_rule.name = try cursor.identifier();
                    try cursor.expect("on");
                    out.alter_rule.table = try tableName(cursor);
                    try cursor.expect("rename");
                    try cursor.expect("to");
                    out.alter_rule.new_name = try cursor.identifier();
                    try finish(cursor);
                },
                .grant_execute => {
                    out.* = .{ .grant_execute = .{} };
                    try executeGrant(cursor, pool, &out.grant_execute, false);
                },
                .revoke_execute => {
                    out.* = .{ .revoke_execute = .{} };
                    try executeGrant(cursor, pool, &out.revoke_execute, true);
                },
                .create_cast => {
                    out.* = .{ .create_cast = .{} };
                    try createCast(cursor, pool, &out.create_cast);
                },
                .drop_cast => {
                    out.* = .{ .drop_cast = .{} };
                    try dropCast(cursor, pool, &out.drop_cast);
                },
                .create_aggregate => {
                    out.* = .{ .create_aggregate = .{} };
                    try createAggregate(cursor, pool, &out.create_aggregate);
                },
                .drop_aggregate => {
                    out.* = .{ .drop_aggregate = .{} };
                    try dropRoutine(cursor, pool, &out.drop_aggregate);
                },
                .alter_aggregate => {
                    out.* = .{ .alter_aggregate = .{} };
                    try alterOwner(cursor, pool, &out.alter_aggregate);
                },
                .create_operator => {
                    out.* = .{ .create_operator = .{} };
                    try createOperator(cursor, pool, &out.create_operator);
                },
                .drop_operator => {
                    out.* = .{ .drop_operator = .{} };
                    try dropOperator(cursor, pool, &out.drop_operator);
                },
                .alter_operator => {
                    out.* = .{ .alter_operator = .{} };
                    try alterOperator(cursor, pool, &out.alter_operator);
                },
                .alter_opfamily => {
                    out.* = .{ .alter_opfamily = .{} };
                    try alterOpFamily(cursor, pool, &out.alter_opfamily);
                },
            }
        }

        pub fn command(kind: Kind) types.CommandTag {
            return switch (kind) {
                .create_function => .create_function,
                .create_procedure => .create_procedure,
                .drop_function => .drop_function,
                .drop_procedure => .drop_procedure,
                .alter_function => .alter_function,
                .alter_procedure => .alter_procedure,
                .call => .call,
                .do_block => .do_block,
                .create_trigger => .create_trigger,
                .drop_trigger => .drop_trigger,
                .create_rule => .create_rule,
                .drop_rule => .drop_rule,
                .alter_rule => .alter_rule,
                .alter_trigger => .alter_trigger,
                .grant_execute => .grant,
                .revoke_execute => .revoke,
                .create_cast => .create_cast,
                .drop_cast => .drop_cast,
                .create_aggregate => .create_aggregate,
                .drop_aggregate => .drop_aggregate,
                .alter_aggregate => .alter_aggregate,
                .create_operator => .create_operator,
                .drop_operator => .drop_operator,
                .alter_operator => .alter_operator,
                .alter_opfamily => .alter_operator_family,
            };
        }

        /// The statements of a SQL routine body (split at top-level `;`).
        pub const Statements = struct {
            source: []const u8,
            position: usize = 0,

            pub fn next(self: *Statements) Error!?Span {
                var cursor = try Cursor.init(self.source, self.position);
                while (cursor.symbol(.semicolon)) try cursor.advance();
                if (cursor.atEnd()) {
                    self.position = self.source.len;
                    return null;
                }
                const begin = cursor.start();
                var depth: usize = 0;
                while (!cursor.atEnd()) {
                    if (cursor.symbol(.lparen)) depth += 1;
                    if (cursor.symbol(.rparen) and depth > 0) depth -= 1;
                    if (depth == 0 and cursor.symbol(.semicolon)) break;
                    try cursor.advance();
                }
                const end = if (cursor.atEnd()) self.source.len else cursor.start();
                self.position = if (cursor.atEnd()) self.source.len else cursor.after();
                return .{ .start = begin, .end = end };
            }
        };

        // ---- PL/pgSQL ---------------------------------------------------

        /// Values of a running routine: variables (bound by name through
        /// `variables`, read by routine_param nodes through `frame`).
        pub const Frame = struct {
            variables: B.RoutineVariables = .{},
            cells: [config.routine_variables]V.Cell = @splat(.null_value),
            constant: [config.routine_variables]bool = @splat(false),
            not_null: [config.routine_variables]bool = @splat(false),
            /// A bound cursor variable: 1 + the offset of its declaration's
            /// `[NO] SCROLL CURSOR ...` text (0: none; B11 wave 6).
            cursor_decl: [config.routine_variables]u32 = @splat(0),
            new: ?*E.Row = null,
            old: ?*E.Row = null,
            /// A DELETE row trigger's room for NEW: assigning a field of
            /// the NULL NEW makes it a row of NULLs first, as plpgsql's
            /// instantiate_empty_record_variable (round 14).
            new_spare: ?*E.Row = null,
            /// FOUND's variable index.
            found: usize = 0,
            row_count: usize = 0,
            /// An event trigger function's firing state (Database.EventState):
            /// pg_event_trigger_dropped_objects and its siblings read it.
            event: ?*const anyopaque = null,
            eframe: E.Frame = undefined,
            /// An inlined SQL body's arguments still to be evaluated.
            lazy: ?*E.LazyArguments = null,

            pub fn evalFrame(self: *Frame) *const E.Frame {
                self.eframe = .{ .cells = &self.cells, .count = self.variables.count, .new = self.new, .old = self.old, .lazy = self.lazy };
                return &self.eframe;
            }

            pub fn declare(self: *Frame, name: []const u8, ty: types.Type, typmod: i32) Error!usize {
                const count = self.variables.count;
                if (count == config.routine_variables) return error.ColumnCapacity;
                if (name.len > config.name_bytes) return error.NameCapacity;
                self.variables.items[count] = .{ .ty = ty, .typmod = typmod };
                self.variables.items[count].name.len = name.len;
                @memcpy(self.variables.items[count].name.bytes[0..name.len], name);
                self.cells[count] = .null_value;
                self.constant[count] = false;
                self.not_null[count] = false;
                self.cursor_decl[count] = 0;
                self.variables.count = count + 1;
                return count;
            }

            pub fn set(self: *Frame, index: usize, cell: V.Cell) void {
                self.cells[index] = cell;
            }
        };

        /// A row a statement with INTO returned (its first row).
        pub const Capture = struct {
            cells: [config.columns]V.Cell = @splat(.null_value),
            tys: [config.columns]types.Type = @splat(.unknown),
            /// Column names (a `record` INTO target's row shape).
            names: [config.columns]Name = @splat(.{}),
            count: usize = 0,
            rows: usize = 0,
            /// Only the row count is wanted (PERFORM): no value is kept.
            rows_only: bool = false,
        };

        /// A portal a PL/pgSQL statement opened (B11 wave 6): its slot in the
        /// session cursor pool and the open's sequence number.
        pub const PortalHandle = struct { index: usize = 0, sequence: u64 = 0 };

        pub const Mode = enum { check, run, skip };

        /// What a running PL/pgSQL body does now (B11 wave 5): PG_CONTEXT
        /// and PG_EXCEPTION_CONTEXT render it as PostgreSQL's
        /// plpgsql_exec_error_callback does ("line N at KIND").
        pub const Current = struct {
            start: usize = 0,
            kind: []const u8 = "statement block",
            /// DECLARE initialization of the block at `start`.
            during: bool = false,
            /// No statement runs (err_stmt NULL: the end of the body was
            /// reached); the context names the function only.
            outside: bool = false,
            /// PostgreSQL's err_text once no statement runs (err_stmt
            /// NULL): "while casting return value to function's return
            /// type", "during function exit". Empty: a statement runs.
            err_text: []const u8 = "",
            /// The function has returned its value and the caller reads it
            /// (a trigger's row): the context does not name the function.
            hidden: bool = false,
            /// The expression being evaluated (an assignment's text runs
            /// from its target).
            expr_start: usize = 0,
            expr_end: usize = 0,
            assignment: bool = false,
            /// The expression's text when it is not a span of the body: a
            /// bound cursor's arguments, which read_cursor_args joins into
            /// one query ("42/0 AS p1, 77 AS p2").
            expr_text: []const u8 = "",
        };

        /// One line of the routine error context, innermost last: a
        /// PL/pgSQL body (`current` of its interpreter), a SQL statement it
        /// runs through SPI, an expression it evaluates as a query, or a
        /// statement of a SQL function.
        pub const ContextKind = enum { plpgsql, statement, expression, sql_function, sql_inlining };
        pub const ContextItem = struct {
            kind: ContextKind,
            current: ?*const Current = null,
            source: []const u8 = "",
            /// The routine's slot (null: a DO block).
            routine: ?usize = null,
            number: usize = 0,
        };

        /// Receives one result row (B11 wave 4: set-returning routines).
        pub const Emit = struct { ptr: *anyopaque, call: *const fn (ptr: *anyopaque, cells: *const anyopaque) Error!void };

        pub const Purpose = enum { function, procedure, do_block, trigger };

        /// What RETURN produced in a trigger function.
        pub const Record = enum { none, new, old, null_row };

        pub const Signal = union(enum) {
            normal: void,
            exit: Name,
            next: Name,
            returned: void,
        };

        /// One INTO target or assignment target.
        const Target = struct {
            /// 0 variable, 1 NEW field, 2 OLD field.
            record: u8 = 0,
            index: usize = 0,
            ty: types.Type = .unknown,
            typmod: i32 = -1,
            /// A field of a composite or `record` variable (composite lane).
            field: ?usize = null,
            /// `variable[...]`: the target's text, assigned through
            /// array_set (exec_assign_expr over a subscripted target).
            subscript: ?Span = null,
        };

        /// Exception condition names (PostgreSQL's plerrcodes.h) and the
        /// SQLSTATE of each engine error, for handlers, RAISE, SQLSTATE /
        /// SQLERRM and GET STACKED DIAGNOSTICS. The first entry of an error
        /// is its SQLSTATE; the first entry of a state is the error RAISE
        /// SQLSTATE / ERRCODE raises. `message` is PostgreSQL's fixed
        /// message text where it has no variable parts (else empty: SQLERRM
        /// reports the engine's diagnostic text). Unknown names are 42704.
        const Condition = struct { name: []const u8, state: []const u8, err: Error, message: []const u8 = "" };
        const conditions = [_]Condition{
            .{ .name = "division_by_zero", .state = "22012", .err = error.DivisionByZero, .message = "division by zero" },
            .{ .name = "unique_violation", .state = "23505", .err = error.PrimaryKeyViolation },
            .{ .name = "not_null_violation", .state = "23502", .err = error.NotNullViolation },
            .{ .name = "check_violation", .state = "23514", .err = error.CheckViolation },
            .{ .name = "foreign_key_violation", .state = "23503", .err = error.ForeignKeyViolation },
            .{ .name = "exclusion_violation", .state = "23P01", .err = error.ExclusionViolation },
            .{ .name = "raise_exception", .state = "P0001", .err = error.RaiseException },
            .{ .name = "no_data_found", .state = "P0002", .err = error.NoDataFound, .message = "query returned no rows" },
            .{ .name = "too_many_rows", .state = "P0003", .err = error.TooManyRows, .message = "query returned more than one row" },
            .{ .name = "assert_failure", .state = "P0004", .err = error.AssertFailure, .message = "assertion failed" },
            .{ .name = "numeric_value_out_of_range", .state = "22003", .err = error.NumericValueOutOfRange },
            .{ .name = "numeric_value_out_of_range", .state = "22003", .err = error.IntegerOverflow },
            .{ .name = "invalid_text_representation", .state = "22P02", .err = error.InvalidTextRepresentation },
            .{ .name = "string_data_right_truncation", .state = "22001", .err = error.StringDataRightTruncation },
            .{ .name = "null_value_not_allowed", .state = "22004", .err = error.NullValueNotAllowed },
            .{ .name = "null_value_not_allowed", .state = "22004", .err = error.NullWindowFrameOffset },
            .{ .name = "case_not_found", .state = "20000", .err = error.CaseNotFound, .message = "case not found" },
            .{ .name = "cardinality_violation", .state = "21000", .err = error.CardinalityViolation },
            .{ .name = "undefined_table", .state = "42P01", .err = error.TableNotFound },
            .{ .name = "undefined_column", .state = "42703", .err = error.ColumnNotFound },
            .{ .name = "undefined_function", .state = "42883", .err = error.UndefinedFunction },
            .{ .name = "datatype_mismatch", .state = "42804", .err = error.TypeMismatch },
            .{ .name = "invalid_parameter_value", .state = "22023", .err = error.InvalidParameterValue },
            .{ .name = "invalid_parameter_value", .state = "22023", .err = error.InvalidSettingValue },
            .{ .name = "program_limit_exceeded", .state = "54000", .err = error.ProgramLimitExceeded },
            .{ .name = "program_limit_exceeded", .state = "54000", .err = error.TableCapacity },
            .{ .name = "program_limit_exceeded", .state = "54000", .err = error.ColumnCapacity },
            .{ .name = "program_limit_exceeded", .state = "54000", .err = error.RowCapacity },
            .{ .name = "program_limit_exceeded", .state = "54000", .err = error.NameCapacity },
            .{ .name = "program_limit_exceeded", .state = "54000", .err = error.TextCapacity },
            .{ .name = "program_limit_exceeded", .state = "54000", .err = error.WorkspaceCapacity },
            .{ .name = "program_limit_exceeded", .state = "54000", .err = error.NumericCapacity },
            .{ .name = "program_limit_exceeded", .state = "54000", .err = error.IndexCapacity },
            .{ .name = "program_limit_exceeded", .state = "54000", .err = error.SessionCapacity },
            .{ .name = "statement_too_complex", .state = "54001", .err = error.StatementTooComplex },
            .{ .name = "statement_too_complex", .state = "54001", .err = error.StackDepthExceeded },
            .{ .name = "out_of_memory", .state = "53200", .err = error.WriteSetCapacity },
            .{ .name = "out_of_memory", .state = "53200", .err = error.LockCapacity },
            .{ .name = "out_of_memory", .state = "53200", .err = error.VersionCapacity },
            .{ .name = "out_of_memory", .state = "53200", .err = error.ValueHeapCapacity },
            .{ .name = "feature_not_supported", .state = "0A000", .err = error.UnsupportedStatement },
            .{ .name = "data_exception", .state = "22000", .err = error.DataException },
            .{ .name = "error_in_assignment", .state = "22005", .err = error.ErrorInAssignment },
            .{ .name = "invalid_datetime_format", .state = "22007", .err = error.InvalidDatetimeFormat },
            .{ .name = "datetime_field_overflow", .state = "22008", .err = error.DatetimeFieldOverflow },
            .{ .name = "invalid_time_zone_displacement_value", .state = "22009", .err = error.InvalidTimeZoneDisplacement },
            .{ .name = "invalid_use_of_escape_character", .state = "2200C", .err = error.InvalidEscapeCharacterUse },
            .{ .name = "sequence_generator_limit_exceeded", .state = "2200H", .err = error.SequenceLimit },
            .{ .name = "not_an_xml_document", .state = "2200L", .err = error.NotAnXmlDocument },
            .{ .name = "invalid_xml_document", .state = "2200M", .err = error.InvalidXmlDocument },
            .{ .name = "invalid_xml_content", .state = "2200N", .err = error.InvalidXmlContent },
            .{ .name = "invalid_xml_comment", .state = "2200S", .err = error.InvalidXmlComment },
            .{ .name = "invalid_xml_processing_instruction", .state = "2200T", .err = error.InvalidXmlProcessingInstruction },
            .{ .name = "invalid_argument_for_xquery", .state = "10608", .err = error.InvalidArgumentForXquery },
            .{ .name = "substring_error", .state = "22011", .err = error.SubstringError },
            .{ .name = "invalid_preceding_or_following_size", .state = "22013", .err = error.InvalidWindowFrameOffset },
            .{ .name = "invalid_argument_for_ntile_function", .state = "22014", .err = error.InvalidArgumentForNtile },
            .{ .name = "interval_field_overflow", .state = "22015", .err = error.IntervalFieldOverflow },
            .{ .name = "invalid_argument_for_nth_value_function", .state = "22016", .err = error.InvalidArgumentForNthValue },
            .{ .name = "invalid_regular_expression", .state = "2201B", .err = error.InvalidRegularExpression },
            .{ .name = "invalid_argument_for_logarithm", .state = "2201E", .err = error.InvalidArgumentForLogarithm },
            .{ .name = "invalid_argument_for_power_function", .state = "2201F", .err = error.InvalidArgumentForPowerFunction },
            .{ .name = "invalid_row_count_in_limit_clause", .state = "2201W", .err = error.InvalidRowCountInLimit },
            .{ .name = "invalid_row_count_in_result_offset_clause", .state = "2201X", .err = error.InvalidRowCountInResultOffset },
            .{ .name = "character_not_in_repertoire", .state = "22021", .err = error.CharacterNotInRepertoire },
            .{ .name = "invalid_escape_sequence", .state = "22025", .err = error.InvalidEscapeSequence },
            .{ .name = "string_data_length_mismatch", .state = "22026", .err = error.StringDataLengthMismatch },
            .{ .name = "array_subscript_error", .state = "2202E", .err = error.ArraySubscriptError },
            .{ .name = "invalid_tablesample_repeat", .state = "2202G", .err = error.InvalidTablesampleRepeat },
            .{ .name = "invalid_tablesample_argument", .state = "2202H", .err = error.InvalidTablesampleArgument },
            .{ .name = "invalid_sql_json_subscript", .state = "22033", .err = error.InvalidSqlJsonSubscript },
            .{ .name = "more_than_one_sql_json_item", .state = "22034", .err = error.MoreThanOneSqlJsonItem },
            .{ .name = "no_sql_json_item", .state = "22035", .err = error.NoSqlJsonItem },
            .{ .name = "non_numeric_sql_json_item", .state = "22036", .err = error.NonNumericSqlJsonItem },
            .{ .name = "singleton_sql_json_item_required", .state = "22038", .err = error.SingletonSqlJsonItemRequired },
            .{ .name = "sql_json_array_not_found", .state = "22039", .err = error.SqlJsonArrayNotFound },
            .{ .name = "sql_json_member_not_found", .state = "2203A", .err = error.SqlJsonMemberNotFound },
            .{ .name = "sql_json_number_not_found", .state = "2203B", .err = error.SqlJsonNumberNotFound },
            .{ .name = "sql_json_object_not_found", .state = "2203C", .err = error.SqlJsonObjectNotFound },
            .{ .name = "sql_json_scalar_required", .state = "2203F", .err = error.SqlJsonScalarRequired },
            .{ .name = "sql_json_item_cannot_be_cast_to_target_type", .state = "2203G", .err = error.SqlJsonItemCannotBeCast },
            .{ .name = "invalid_binary_representation", .state = "22P03", .err = error.InvalidBinaryRepresentation },
            .{ .name = "bad_copy_file_format", .state = "22P04", .err = error.BadCopyFormat },
            .{ .name = "untranslatable_character", .state = "22P05", .err = error.UntranslatableCharacter },
            .{ .name = "active_sql_transaction", .state = "25001", .err = error.ActiveSqlTransaction },
            .{ .name = "read_only_sql_transaction", .state = "25006", .err = error.ReadOnlyTransaction },
            .{ .name = "no_active_sql_transaction", .state = "25P01", .err = error.NoActiveTransaction },
            .{ .name = "invalid_sql_statement_name", .state = "26000", .err = error.StatementNotFound },
            .{ .name = "dependent_objects_still_exist", .state = "2BP01", .err = error.DependentObjects },
            .{ .name = "function_executed_no_return_statement", .state = "2F005", .err = error.FunctionExecutedNoReturn, .message = "control reached end of function without RETURN" },
            .{ .name = "invalid_cursor_name", .state = "34000", .err = error.PortalNotFound },
            .{ .name = "invalid_savepoint_specification", .state = "3B001", .err = error.SavepointNotFound },
            .{ .name = "invalid_schema_name", .state = "3F000", .err = error.UndefinedSchema },
            .{ .name = "serialization_failure", .state = "40001", .err = error.SerializationFailure },
            .{ .name = "deadlock_detected", .state = "40P01", .err = error.DeadlockDetected },
            .{ .name = "insufficient_privilege", .state = "42501", .err = error.InsufficientPrivilege },
            .{ .name = "syntax_error", .state = "42601", .err = error.Syntax },
            .{ .name = "invalid_name", .state = "42602", .err = error.InvalidName },
            .{ .name = "duplicate_column", .state = "42701", .err = error.DuplicateColumn },
            .{ .name = "ambiguous_column", .state = "42702", .err = error.AmbiguousColumn },
            .{ .name = "undefined_object", .state = "42704", .err = error.UndefinedObject },
            .{ .name = "undefined_object", .state = "42704", .err = error.UndefinedSetting },
            .{ .name = "duplicate_object", .state = "42710", .err = error.DuplicateObject },
            .{ .name = "duplicate_function", .state = "42723", .err = error.DuplicateFunction },
            .{ .name = "ambiguous_function", .state = "42725", .err = error.AmbiguousFunction },
            .{ .name = "grouping_error", .state = "42803", .err = error.GroupingError },
            .{ .name = "wrong_object_type", .state = "42809", .err = error.WrongObjectType },
            .{ .name = "invalid_foreign_key", .state = "42830", .err = error.InvalidForeignKey },
            .{ .name = "cannot_coerce", .state = "42846", .err = error.CannotCoerce },
            .{ .name = "generated_always", .state = "428C9", .err = error.GeneratedAlways },
            .{ .name = "reserved_name", .state = "42939", .err = error.ReservedName },
            .{ .name = "undefined_parameter", .state = "42P02", .err = error.UndefinedParameter },
            .{ .name = "duplicate_cursor", .state = "42P03", .err = error.DuplicatePortal },
            .{ .name = "duplicate_prepared_statement", .state = "42P05", .err = error.DuplicateStatement },
            .{ .name = "duplicate_schema", .state = "42P06", .err = error.DuplicateSchema },
            .{ .name = "duplicate_table", .state = "42P07", .err = error.TableExists },
            .{ .name = "invalid_column_reference", .state = "42P10", .err = error.InvalidColumnReference },
            .{ .name = "invalid_function_definition", .state = "42P13", .err = error.InvalidFunctionDefinition },
            .{ .name = "invalid_table_definition", .state = "42P16", .err = error.InvalidTableDefinition },
            .{ .name = "invalid_object_definition", .state = "42P17", .err = error.InvalidObjectDefinition },
            .{ .name = "indeterminate_datatype", .state = "42P18", .err = error.IndeterminateDatatype },
            .{ .name = "windowing_error", .state = "42P20", .err = error.WindowingError },
            .{ .name = "collation_mismatch", .state = "42P21", .err = error.CollationMismatch },
            .{ .name = "indeterminate_collation", .state = "42P22", .err = error.IndeterminateCollation },
            .{ .name = "object_not_in_prerequisite_state", .state = "55000", .err = error.ObjectNotInPrerequisiteState },
            .{ .name = "object_not_in_prerequisite_state", .state = "55000", .err = error.SequenceNotReady },
            .{ .name = "object_in_use", .state = "55006", .err = error.ObjectInUse },
            .{ .name = "unsafe_new_enum_value_usage", .state = "55P04", .err = error.UnsafeNewEnumValueUsage },
            .{ .name = "lock_not_available", .state = "55P03", .err = error.LockNotAvailable },
            .{ .name = "query_canceled", .state = "57014", .err = error.QueryCanceled },
            .{ .name = "invalid_grant_operation", .state = "0LP01", .err = error.InvalidGrantOperation },
            .{ .name = "stacked_diagnostics_accessed_without_active_handler", .state = "0Z002", .err = error.StackedDiagnosticsAccessedWithoutActiveHandler },
            .{ .name = "invalid_transaction_termination", .state = "2D000", .err = error.InvalidTransactionTermination },
            // The other condition names: RAISE keeps the code in the host.
            .{ .name = "sql_statement_not_yet_complete", .state = "03000", .err = error.RaisedCondition },
            .{ .name = "connection_exception", .state = "08000", .err = error.RaisedCondition },
            .{ .name = "connection_does_not_exist", .state = "08003", .err = error.RaisedCondition },
            .{ .name = "connection_failure", .state = "08006", .err = error.RaisedCondition },
            .{ .name = "sqlclient_unable_to_establish_sqlconnection", .state = "08001", .err = error.RaisedCondition },
            .{ .name = "sqlserver_rejected_establishment_of_sqlconnection", .state = "08004", .err = error.RaisedCondition },
            .{ .name = "transaction_resolution_unknown", .state = "08007", .err = error.RaisedCondition },
            .{ .name = "protocol_violation", .state = "08P01", .err = error.RaisedCondition },
            .{ .name = "triggered_action_exception", .state = "09000", .err = error.RaisedCondition },
            .{ .name = "invalid_transaction_initiation", .state = "0B000", .err = error.RaisedCondition },
            .{ .name = "locator_exception", .state = "0F000", .err = error.RaisedCondition },
            .{ .name = "invalid_locator_specification", .state = "0F001", .err = error.RaisedCondition },
            .{ .name = "invalid_grantor", .state = "0L000", .err = error.RaisedCondition },
            .{ .name = "invalid_role_specification", .state = "0P000", .err = error.RaisedCondition },
            .{ .name = "diagnostics_exception", .state = "0Z000", .err = error.RaisedCondition },
            .{ .name = "escape_character_conflict", .state = "2200B", .err = error.RaisedCondition },
            .{ .name = "indicator_overflow", .state = "22022", .err = error.RaisedCondition },
            .{ .name = "invalid_argument_for_width_bucket_function", .state = "2201G", .err = error.RaisedCondition },
            .{ .name = "invalid_character_value_for_cast", .state = "22018", .err = error.RaisedCondition },
            .{ .name = "invalid_escape_character", .state = "22019", .err = error.RaisedCondition },
            .{ .name = "invalid_escape_octet", .state = "2200D", .err = error.RaisedCondition },
            .{ .name = "nonstandard_use_of_escape_character", .state = "22P06", .err = error.RaisedCondition },
            .{ .name = "invalid_indicator_parameter_value", .state = "22010", .err = error.RaisedCondition },
            .{ .name = "most_specific_type_mismatch", .state = "2200G", .err = error.RaisedCondition },
            .{ .name = "null_value_no_indicator_parameter", .state = "22002", .err = error.RaisedCondition },
            .{ .name = "trim_error", .state = "22027", .err = error.RaisedCondition },
            .{ .name = "unterminated_c_string", .state = "22024", .err = error.RaisedCondition },
            .{ .name = "zero_length_character_string", .state = "2200F", .err = error.RaisedCondition },
            .{ .name = "floating_point_exception", .state = "22P01", .err = error.RaisedCondition },
            .{ .name = "datum_version_mismatch", .state = "22P07", .err = error.RaisedCondition },
            .{ .name = "duplicate_json_object_key_value", .state = "22030", .err = error.RaisedCondition },
            .{ .name = "invalid_argument_for_sql_json_datetime_function", .state = "22031", .err = error.RaisedCondition },
            .{ .name = "invalid_json_text", .state = "22032", .err = error.RaisedCondition },
            .{ .name = "non_unique_keys_in_a_json_object", .state = "22037", .err = error.RaisedCondition },
            .{ .name = "too_many_json_array_elements", .state = "2203D", .err = error.RaisedCondition },
            .{ .name = "too_many_json_object_members", .state = "2203E", .err = error.RaisedCondition },
            .{ .name = "integrity_constraint_violation", .state = "23000", .err = error.RaisedCondition },
            .{ .name = "restrict_violation", .state = "23001", .err = error.RaisedCondition },
            .{ .name = "invalid_cursor_state", .state = "24000", .err = error.RaisedCondition },
            .{ .name = "invalid_transaction_state", .state = "25000", .err = error.RaisedCondition },
            .{ .name = "branch_transaction_already_active", .state = "25002", .err = error.RaisedCondition },
            .{ .name = "held_cursor_requires_same_isolation_level", .state = "25008", .err = error.RaisedCondition },
            .{ .name = "inappropriate_access_mode_for_branch_transaction", .state = "25003", .err = error.RaisedCondition },
            .{ .name = "inappropriate_isolation_level_for_branch_transaction", .state = "25004", .err = error.RaisedCondition },
            .{ .name = "no_active_sql_transaction_for_branch_transaction", .state = "25005", .err = error.RaisedCondition },
            .{ .name = "schema_and_data_statement_mixing_not_supported", .state = "25007", .err = error.RaisedCondition },
            .{ .name = "in_failed_sql_transaction", .state = "25P02", .err = error.RaisedCondition },
            .{ .name = "idle_in_transaction_session_timeout", .state = "25P03", .err = error.RaisedCondition },
            .{ .name = "transaction_timeout", .state = "25P04", .err = error.RaisedCondition },
            .{ .name = "triggered_data_change_violation", .state = "27000", .err = error.RaisedCondition },
            .{ .name = "invalid_authorization_specification", .state = "28000", .err = error.RaisedCondition },
            .{ .name = "invalid_password", .state = "28P01", .err = error.RaisedCondition },
            .{ .name = "dependent_privilege_descriptors_still_exist", .state = "2B000", .err = error.RaisedCondition },
            .{ .name = "sql_routine_exception", .state = "2F000", .err = error.RaisedCondition },
            .{ .name = "modifying_sql_data_not_permitted", .state = "2F002", .err = error.RaisedCondition },
            .{ .name = "prohibited_sql_statement_attempted", .state = "2F003", .err = error.RaisedCondition },
            .{ .name = "reading_sql_data_not_permitted", .state = "2F004", .err = error.RaisedCondition },
            .{ .name = "external_routine_exception", .state = "38000", .err = error.RaisedCondition },
            .{ .name = "containing_sql_not_permitted", .state = "38001", .err = error.RaisedCondition },
            .{ .name = "external_routine_invocation_exception", .state = "39000", .err = error.RaisedCondition },
            .{ .name = "invalid_sqlstate_returned", .state = "39001", .err = error.RaisedCondition },
            .{ .name = "trigger_protocol_violated", .state = "39P01", .err = error.RaisedCondition },
            .{ .name = "srf_protocol_violated", .state = "39P02", .err = error.RaisedCondition },
            .{ .name = "event_trigger_protocol_violated", .state = "39P03", .err = error.RaisedCondition },
            .{ .name = "savepoint_exception", .state = "3B000", .err = error.RaisedCondition },
            .{ .name = "invalid_catalog_name", .state = "3D000", .err = error.RaisedCondition },
            .{ .name = "transaction_rollback", .state = "40000", .err = error.RaisedCondition },
            .{ .name = "transaction_integrity_constraint_violation", .state = "40002", .err = error.RaisedCondition },
            .{ .name = "statement_completion_unknown", .state = "40003", .err = error.RaisedCondition },
            .{ .name = "syntax_error_or_access_rule_violation", .state = "42000", .err = error.RaisedCondition },
            .{ .name = "invalid_recursion", .state = "42P19", .err = error.RaisedCondition },
            .{ .name = "name_too_long", .state = "42622", .err = error.RaisedCondition },
            .{ .name = "duplicate_database", .state = "42P04", .err = error.RaisedCondition },
            .{ .name = "duplicate_alias", .state = "42712", .err = error.RaisedCondition },
            .{ .name = "ambiguous_parameter", .state = "42P08", .err = error.RaisedCondition },
            .{ .name = "ambiguous_alias", .state = "42P09", .err = error.RaisedCondition },
            .{ .name = "invalid_column_definition", .state = "42611", .err = error.RaisedCondition },
            .{ .name = "invalid_cursor_definition", .state = "42P11", .err = error.RaisedCondition },
            .{ .name = "invalid_database_definition", .state = "42P12", .err = error.RaisedCondition },
            .{ .name = "invalid_prepared_statement_definition", .state = "42P14", .err = error.RaisedCondition },
            .{ .name = "invalid_schema_definition", .state = "42P15", .err = error.RaisedCondition },
            .{ .name = "with_check_option_violation", .state = "44000", .err = error.RaisedCondition },
            .{ .name = "insufficient_resources", .state = "53000", .err = error.RaisedCondition },
            .{ .name = "disk_full", .state = "53100", .err = error.RaisedCondition },
            .{ .name = "too_many_connections", .state = "53300", .err = error.RaisedCondition },
            .{ .name = "configuration_limit_exceeded", .state = "53400", .err = error.RaisedCondition },
            .{ .name = "too_many_columns", .state = "54011", .err = error.RaisedCondition },
            .{ .name = "too_many_arguments", .state = "54023", .err = error.RaisedCondition },
            .{ .name = "cant_change_runtime_param", .state = "55P02", .err = error.RaisedCondition },
            .{ .name = "operator_intervention", .state = "57000", .err = error.RaisedCondition },
            .{ .name = "admin_shutdown", .state = "57P01", .err = error.RaisedCondition },
            .{ .name = "crash_shutdown", .state = "57P02", .err = error.RaisedCondition },
            .{ .name = "cannot_connect_now", .state = "57P03", .err = error.RaisedCondition },
            .{ .name = "database_dropped", .state = "57P04", .err = error.RaisedCondition },
            .{ .name = "idle_session_timeout", .state = "57P05", .err = error.RaisedCondition },
            .{ .name = "system_error", .state = "58000", .err = error.RaisedCondition },
            .{ .name = "io_error", .state = "58030", .err = error.RaisedCondition },
            .{ .name = "undefined_file", .state = "58P01", .err = error.UndefinedFile },
            .{ .name = "duplicate_file", .state = "58P02", .err = error.RaisedCondition },
            .{ .name = "file_name_too_long", .state = "58P03", .err = error.RaisedCondition },
            .{ .name = "config_file_error", .state = "F0000", .err = error.RaisedCondition },
            .{ .name = "lock_file_exists", .state = "F0001", .err = error.RaisedCondition },
            .{ .name = "fdw_error", .state = "HV000", .err = error.RaisedCondition },
            .{ .name = "fdw_column_name_not_found", .state = "HV005", .err = error.RaisedCondition },
            .{ .name = "fdw_dynamic_parameter_value_needed", .state = "HV002", .err = error.RaisedCondition },
            .{ .name = "fdw_function_sequence_error", .state = "HV010", .err = error.RaisedCondition },
            .{ .name = "fdw_inconsistent_descriptor_information", .state = "HV021", .err = error.RaisedCondition },
            .{ .name = "fdw_invalid_attribute_value", .state = "HV024", .err = error.RaisedCondition },
            .{ .name = "fdw_invalid_column_name", .state = "HV007", .err = error.RaisedCondition },
            .{ .name = "fdw_invalid_column_number", .state = "HV008", .err = error.RaisedCondition },
            .{ .name = "fdw_invalid_data_type", .state = "HV004", .err = error.RaisedCondition },
            .{ .name = "fdw_invalid_data_type_descriptors", .state = "HV006", .err = error.RaisedCondition },
            .{ .name = "fdw_invalid_descriptor_field_identifier", .state = "HV091", .err = error.RaisedCondition },
            .{ .name = "fdw_invalid_handle", .state = "HV00B", .err = error.RaisedCondition },
            .{ .name = "fdw_invalid_option_index", .state = "HV00C", .err = error.RaisedCondition },
            .{ .name = "fdw_invalid_option_name", .state = "HV00D", .err = error.RaisedCondition },
            .{ .name = "fdw_invalid_string_length_or_buffer_length", .state = "HV090", .err = error.RaisedCondition },
            .{ .name = "fdw_invalid_string_format", .state = "HV00A", .err = error.RaisedCondition },
            .{ .name = "fdw_invalid_use_of_null_pointer", .state = "HV009", .err = error.RaisedCondition },
            .{ .name = "fdw_too_many_handles", .state = "HV014", .err = error.RaisedCondition },
            .{ .name = "fdw_out_of_memory", .state = "HV001", .err = error.RaisedCondition },
            .{ .name = "fdw_no_schemas", .state = "HV00P", .err = error.RaisedCondition },
            .{ .name = "fdw_option_name_not_found", .state = "HV00J", .err = error.RaisedCondition },
            .{ .name = "fdw_reply_handle", .state = "HV00K", .err = error.RaisedCondition },
            .{ .name = "fdw_schema_not_found", .state = "HV00Q", .err = error.RaisedCondition },
            .{ .name = "fdw_table_not_found", .state = "HV00R", .err = error.RaisedCondition },
            .{ .name = "fdw_unable_to_create_execution", .state = "HV00L", .err = error.RaisedCondition },
            .{ .name = "fdw_unable_to_create_reply", .state = "HV00M", .err = error.RaisedCondition },
            .{ .name = "fdw_unable_to_establish_connection", .state = "HV00N", .err = error.RaisedCondition },
            .{ .name = "plpgsql_error", .state = "P0000", .err = error.RaisedCondition },
            .{ .name = "internal_error", .state = "XX000", .err = error.RaisedCondition },
            .{ .name = "data_corrupted", .state = "XX001", .err = error.RaisedCondition },
            .{ .name = "index_corrupted", .state = "XX002", .err = error.RaisedCondition },
        };

        /// What a handler sees of the error it caught (SQLSTATE, SQLERRM and
        /// GET STACKED DIAGNOSTICS). RAISE and ASSERT fill one in the host
        /// (routineRaise) before raising; other errors are described from
        /// the conditions table (routineDiagnostics).
        /// plpgsql.extra_warnings / extra_errors checks (plpgsql_extra_checks).
        pub const extra_shadowed_variables: u8 = 1;
        pub const extra_too_many_rows: u8 = 2;
        pub const extra_strict_multi_assignment: u8 = 4;

        pub const Diagnostics = struct {
            active: bool = false,
            err: Error = error.RaiseException,
            state: [5]u8 = "P0001".*,
            message: V.Text = .{},
            detail: V.Text = .{},
            hint: V.Text = .{},
            column: V.Text = .{},
            constraint: V.Text = .{},
            datatype: V.Text = .{},
            table: V.Text = .{},
            schema: V.Text = .{},
            /// PG_EXCEPTION_CONTEXT (B11 wave 5); longer than a text value
            /// it is 54000 when read.
            context: V.Text = .{},
            context_overflow: bool = false,

            /// The error's own description (no RAISE text).
            pub fn describe(err: Error, out: *Diagnostics) void {
                out.* = .{ .err = err };
                const found = errorIndex(err);
                out.state = if (found) |index| conditions[index].state[0..5].* else "XX000".*;
                const message = if (found) |index| (if (conditions[index].message.len != 0) conditions[index].message else @errorName(err)) else @errorName(err);
                setText(&out.message, message);
            }
        };

        pub fn setText(out: *V.Text, bytes: []const u8) void {
            const length = @min(bytes.len, config.text_bytes);
            @memcpy(out.bytes[0..length], bytes[0..length]);
            out.len = length;
        }

        fn errorIndex(err: Error) ?usize {
            if (err == error.RaisedCondition) return null;
            for (conditions, 0..) |entry, index| if (entry.err == err) return index;
            return null;
        }

        /// A condition's SQLSTATE matches the error's own, or its class when
        /// the condition is a class (`data_exception`, SQLSTATE '22000').
        fn stateCovers(condition: []const u8, err: Error) bool {
            const index = errorIndex(err) orelse return false;
            const state = conditions[index].state;
            if (types.same(condition, state)) return true;
            return types.same(condition[2..5], "000") and types.same(condition[0..2], state[0..2]);
        }

        /// A condition's SQLSTATE covers `state`: the same code, or its
        /// class when the condition is one (`22000`).
        fn coversState(condition: []const u8, state: []const u8) bool {
            if (types.same(condition, state)) return true;
            return types.same(condition[2..5], "000") and types.same(condition[0..2], state[0..2]);
        }

        /// A SQLSTATE as PostgreSQL accepts one: five digits or upper-case
        /// letters (anything else in SQLSTATE '...' is 42601).
        fn validState(state: []const u8) bool {
            if (state.len != 5) return false;
            for (state) |byte| if (!((byte >= '0' and byte <= '9') or (byte >= 'A' and byte <= 'Z'))) return false;
            return true;
        }

        /// The error RAISE raises for a SQLSTATE: the engine's own error for
        /// it, else RaisedCondition (the host keeps the code; B11 wave 6).
        fn stateError(state: []const u8) Error {
            for (conditions) |entry| if (types.same(entry.state, state)) return entry.err;
            return error.RaisedCondition;
        }

        /// Errors an EXCEPTION handler never catches (PostgreSQL: cancel
        /// and the work budget end the statement; a lock wait restarts it).
        fn uncatchable(err: Error) bool {
            return err == error.QueryCanceled or err == error.QueryWorkLimit or err == error.WouldBlock;
        }

        pub fn Interpreter(comptime Host: type) type {
            return struct {
                const Self = @This();
                host: *Host,
                source: []const u8,
                frame: *Frame,
                purpose: Purpose,
                cursor: Cursor = undefined,
                /// Function / trigger result.
                return_column: V.Column = .{},
                void_result: bool = false,
                returned: bool = false,
                result: V.Cell = .null_value,
                /// The value region below `values_low` is not this routine's
                /// to reuse; past `values_full` a statement boundary keeps
                /// only its variables' long values (compactValues).
                values_low: usize = 0,
                values_full: usize = 0,
                record: Record = .none,
                /// The error a running handler caught (RAISE without arguments).
                handling: ?Error = null,
                /// Its description (GET STACKED DIAGNOSTICS, re-RAISE).
                diag: ?*const Diagnostics = null,
                /// A set-returning function (B11 wave 4): RETURN NEXT emits
                /// a row through `rows` (the expression, or the OUT / TABLE
                /// variables `outputs` in result-column order).
                retset: bool = false,
                outputs: [config.routine_args]u8 = undefined,
                output_count: usize = 0,
                rows: ?Emit = null,
                /// Blocks with an EXCEPTION clause around the running
                /// statement (transaction control is 2D000 inside one).
                atomic_depth: usize = 0,
                /// The routine's slot and OID (PG_CONTEXT, PG_ROUTINE_OID;
                /// null / 0 for a DO block) and the statement it runs.
                routine_index: ?usize = null,
                routine_oid: u32 = 0,
                current: Current = .{},
                /// `#print_strict_params on|off` of the body (null: the
                /// plpgsql.print_strict_params setting decides).
                print_strict: ?bool = null,
                /// 1 + the body's offset in the CREATE statement (0: none),
                /// for compile-time positions.
                body_at: usize = 0,
                /// The body line of a compile error that PostgreSQL reports
                /// with plpgsql_compile_error_callback's CONTEXT (0: none).
                compile_line: usize = 0,

                /// Validates (`check`) or runs the routine body.
                pub fn execute(self: *Self, mode: Mode) Error!void {
                    if (mode != .run) return self.executeBody(mode);
                    try self.host.routineContextEnter(.{ .kind = .plpgsql, .current = &self.current, .source = self.source, .routine = self.routine_index });
                    defer self.host.routineContextLeave();
                    if (Io.spillRegion(self.host.routineSession())) |region| {
                        self.values_low = region.used;
                        self.values_full = region.used + (region.bytes.len - region.used) / 2;
                    }
                    self.executeBody(mode) catch |err| {
                        self.host.routineContextCapture(err);
                        return err;
                    };
                }

                fn executeBody(self: *Self, mode: Mode) Error!void {
                    self.cursor = try Cursor.init(self.source, self.compileOptions());
                    const name = try self.label();
                    if (!self.cursor.is("declare") and !self.cursor.is("begin")) return error.Syntax;
                    const signal = try self.block(mode, name, true);
                    if (!self.cursor.atEnd()) return error.Syntax;
                    if (mode != .run) return;
                    switch (signal) {
                        .exit, .next => return error.Syntax,
                        else => {},
                    }
                    if (self.returned) return;
                    switch (self.purpose) {
                        .trigger, .function => if (self.purpose == .trigger or !self.void_result) {
                            self.current.outside = true;
                            return error.FunctionExecutedNoReturn;
                        },
                        else => {},
                    }
                }

                fn voidResult(self: *const Self) bool {
                    return self.void_result;
                }

                fn checkpoint(self: *Self, mode: Mode) Error!void {
                    if (mode == .run) try self.host.routineCheckpoint();
                }

                /// Between two statements only the variables (and a trigger's
                /// rows) hold long values of this routine: once half of the
                /// region is taken, they slide together and the rest of it
                /// is free again. A set-returning routine's emitted rows
                /// still refer to theirs, so it keeps everything.
                fn compactValues(self: *Self) Error!void {
                    if (self.rows != null) return;
                    const region = Io.spillRegion(self.host.routineSession()) orelse return;
                    if (region.used <= self.values_full or region.used <= self.values_low) return;
                    const frame = self.frame;
                    try V.settle(region, self.values_low, region.used, &.{
                        frame.cells[0..frame.variables.count],
                        if (frame.new) |row| row[0..] else &.{},
                        if (frame.old) |row| row[0..] else &.{},
                    });
                    self.values_full = region.used + (region.bytes.len - region.used) / 2;
                }

                fn atBlockEnd(self: *const Self) bool {
                    const c = &self.cursor;
                    return c.atEnd() or c.is("end") or c.is("else") or c.is("elsif") or c.is("elseif") or c.is("when") or c.is("exception");
                }

                /// Statements until END / ELSE / ELSIF / WHEN / EXCEPTION.
                /// After a signal the rest are skipped.
                fn statementList(self: *Self, mode: Mode) Error!Signal {
                    var signal: Signal = .normal;
                    while (!self.atBlockEnd()) {
                        try self.checkpoint(mode);
                        if (mode == .run) try self.compactValues();
                        const effective: Mode = if (mode == .run and signal != .normal) .skip else mode;
                        const outcome = try self.statement(effective);
                        if (effective == .run and outcome != .normal) signal = outcome;
                    }
                    if (self.cursor.atEnd()) return error.Syntax;
                    return signal;
                }

                fn label(self: *Self) Error!Name {
                    if (!self.cursor.symbol(.shift_left)) return .{};
                    try self.cursor.advance();
                    const name = try self.cursor.anyIdentifier();
                    try self.cursor.expectSymbol(.shift_right);
                    return name;
                }

                fn endLabel(self: *Self, wanted: Name) Error!void {
                    if (self.cursor.current.kind == .word or self.cursor.current.kind == .quoted_word) {
                        const name = try self.cursor.anyIdentifier();
                        if (wanted.len == 0 or !types.same(name.slice(), wanted.slice())) return error.Syntax;
                    }
                }

                fn statement(self: *Self, mode: Mode) Error!Signal {
                    if (mode != .run) return self.statementKind(mode);
                    // PostgreSQL's err_stmt: the innermost statement, the
                    // enclosing one again once it completed.
                    const saved = self.current;
                    const signal = self.statementKind(mode) catch |err| {
                        self.host.routineContextCapture(err);
                        return err;
                    };
                    self.current = saved;
                    return signal;
                }

                /// PostgreSQL's plpgsql_stmt_typename of the statement at the
                /// cursor (after its label).
                fn kindName(self: *Self) Error![]const u8 {
                    const c = &self.cursor;
                    if (c.is("declare") or c.is("begin")) return "statement block";
                    if (c.is("loop")) return "LOOP";
                    if (c.is("while")) return "WHILE";
                    if (c.is("for")) return "FOR with integer loop variable";
                    if (c.is("foreach")) return "FOREACH over array";
                    if (c.is("open")) return "OPEN";
                    if (c.is("fetch")) return "FETCH";
                    if (c.is("move")) return "MOVE";
                    if (c.is("close")) return "CLOSE";
                    if (c.is("if")) return "IF";
                    if (c.is("case")) return "CASE";
                    if (c.is("exit")) return "EXIT";
                    if (c.is("continue")) return "CONTINUE";
                    if (c.is("raise")) return "RAISE";
                    if (c.is("perform")) return "PERFORM";
                    if (c.is("assert")) return "ASSERT";
                    if (c.is("commit")) return "COMMIT";
                    if (c.is("rollback")) return "ROLLBACK";
                    if (c.is("execute")) return "EXECUTE";
                    if (c.is("call")) return "CALL";
                    if (c.is("do")) return "DO";
                    if (c.is("return")) {
                        const next = try c.peek();
                        if (next.kind == .word and types.same(self.source[next.start..next.end], "next")) return "RETURN NEXT";
                        if (next.kind == .word and types.same(self.source[next.start..next.end], "query")) return "RETURN QUERY";
                        return "RETURN";
                    }
                    if (c.is("get")) {
                        const next = try c.peek();
                        if (next.kind == .word and types.same(self.source[next.start..next.end], "stacked")) return "GET STACKED DIAGNOSTICS";
                        return "GET DIAGNOSTICS";
                    }
                    if (sqlWord(c)) return "SQL statement";
                    return "assignment";
                }

                fn statementKind(self: *Self, mode: Mode) Error!Signal {
                    const name = try self.label();
                    const c = &self.cursor;
                    if (mode == .run) self.current = .{ .start = c.start(), .kind = if (assignmentAhead(c)) "assignment" else try self.kindName() };
                    // pl_scanner.c: an unreserved keyword followed by `:=`
                    // is a variable being assigned (`return := return + 1`).
                    if (name.len == 0 and assignmentAhead(c)) return self.assignment(mode);
                    if (c.is("declare") or c.is("begin")) return self.block(mode, name, false);
                    if (c.is("loop") or c.is("while") or c.is("for") or c.is("foreach")) return self.loopStatement(mode, name);
                    if (name.len != 0) return error.Syntax;
                    if (c.is("if")) return self.ifStatement(mode);
                    if (c.is("case")) return self.caseStatement(mode);
                    if (c.is("exit") or c.is("continue")) return self.exitStatement(mode);
                    if (c.is("return")) return self.returnStatement(mode);
                    if (c.is("raise")) return self.raiseStatement(mode);
                    if (c.is("perform")) return self.performStatement(mode);
                    if (c.is("assert")) return self.assertStatement(mode);
                    if (c.is("get")) return self.diagnosticsStatement(mode);
                    if (c.is("null")) {
                        const next = try c.peek();
                        if (next.kind == .symbol and next.symbol == .semicolon) {
                            try c.advance();
                            try c.advance();
                            return .normal;
                        }
                    }
                    if (c.is("commit") or c.is("rollback")) return self.transactionStatement(mode);
                    if (c.is("execute")) return self.dynamicStatement(mode);
                    if (c.is("open")) return self.openStatement(mode);
                    if (c.is("fetch")) return self.fetchStatement(mode, false);
                    if (c.is("move")) return self.fetchStatement(mode, true);
                    if (c.is("close")) return self.closeStatement(mode);
                    if (sqlWord(c)) return self.sqlStatement(mode);
                    return self.assignment(mode);
                }

                /// A word followed by `:=` (an assignment's target).
                fn assignmentAhead(c: *const Cursor) bool {
                    if (c.current.kind != .word) return false;
                    var probe = c.*;
                    probe.advance() catch return false;
                    if (!probe.symbol(.colon)) return false;
                    const next = probe.peek() catch return false;
                    return next.kind == .symbol and next.symbol == .eq and next.start == probe.current.end;
                }

                fn sqlWord(c: *const Cursor) bool {
                    inline for (.{ "select", "insert", "update", "delete", "with", "values", "merge", "create", "drop", "alter", "truncate", "table", "call", "do", "lock", "set", "reset", "show" }) |word| {
                        if (c.is(word)) return true;
                    }
                    // Utility statements PL/pgSQL passes to the SQL engine,
                    // unless the word starts an assignment to a variable.
                    inline for (.{ "analyze", "vacuum", "notify", "listen", "unlisten", "grant", "revoke", "comment", "reindex", "cluster", "discard", "refresh" }) |word| {
                        if (c.is(word)) {
                            const next = c.peek() catch return false;
                            return next.kind != .symbol or next.symbol == .semicolon;
                        }
                    }
                    return false;
                }

                // ---- expressions ------------------------------------------

                const Stops = struct { then: bool = false, loop: bool = false, comma: bool = false, dots: bool = false, when: bool = false, into: bool = false, semicolon: bool = true, using: bool = false, from_in: bool = false, rparen: bool = false };

                /// Scans one expression from the cursor; the cursor stops at
                /// the terminating token. Returns its span.
                fn expression(self: *Self, comptime stops: Stops) Error!Span {
                    const c = &self.cursor;
                    const begin = c.start();
                    var depth: usize = 0;
                    var cases: usize = 0;
                    while (!c.atEnd()) {
                        if (depth == 0 and cases == 0) {
                            if (stops.semicolon and c.symbol(.semicolon)) break;
                            if (stops.comma and c.symbol(.comma)) break;
                            if (stops.then and c.is("then")) break;
                            if (stops.loop and c.is("loop")) break;
                            if (stops.when and c.is("when")) break;
                            if (stops.into and c.is("into")) break;
                            if (stops.using and c.is("using")) break;
                            if (stops.from_in and (c.is("from") or c.is("in"))) break;
                            if (stops.rparen and c.symbol(.rparen)) break;
                            if (stops.dots) if (dotsAt(c)) |at| {
                                if (at == begin) return error.Syntax;
                                c.* = try Cursor.init(c.source, at + 2);
                                return .{ .start = begin, .end = at };
                            };
                        }
                        if (c.symbol(.lparen) or c.symbol(.lbracket)) depth += 1;
                        if ((c.symbol(.rparen) or c.symbol(.rbracket))) {
                            if (depth == 0) return error.Syntax;
                            depth -= 1;
                        }
                        if (c.is("case")) cases += 1;
                        if (c.is("end") and cases > 0) cases -= 1;
                        try c.advance();
                    }
                    if (c.atEnd()) return error.Syntax;
                    const end = c.start();
                    if (end == begin) return error.Syntax;
                    return .{ .start = begin, .end = end };
                }

                /// A `..` inside or right after the current token.
                fn dotsAt(c: *const Cursor) ?usize {
                    const t = c.current;
                    switch (t.kind) {
                        .integer, .decimal, .symbol => {},
                        else => return null,
                    }
                    var at = t.start;
                    while (at < t.end) : (at += 1) {
                        if (c.source[at] == '.' and at + 1 < c.source.len and c.source[at + 1] == '.') return at;
                    }
                    return null;
                }

                fn evaluate(self: *Self, span: Span, mode: Mode, goal: ?*const V.Column) Error!V.Cell {
                    switch (mode) {
                        .skip => return .null_value,
                        .check => {
                            try self.host.routineCheck(self.source, span.start, span.end);
                            return .null_value;
                        },
                        .run => {
                            self.noteExpression(span, false);
                            return self.host.routineEvaluate(self.frame, self.source, span.start, span.end, goal);
                        },
                    }
                }

                /// The expression a query-evaluated (or constant) expression
                /// error reports: "PL/pgSQL expression" or, from the
                /// assignment's target on, "PL/pgSQL assignment".
                fn noteExpression(self: *Self, span: Span, assigned: bool) void {
                    self.current.expr_start = if (assigned) self.current.start else span.start;
                    self.current.expr_end = span.end;
                    self.current.assignment = assigned;
                    self.current.expr_text = "";
                }

                /// A condition (IF, ELSIF, WHILE, EXIT / CONTINUE WHEN):
                /// exec_eval_boolean casts the value to boolean as
                /// exec_cast_value does (`IF 1` is true, `WHILE 3` is 22P02).
                fn boolean(self: *Self, span: Span, mode: Mode) Error!bool {
                    if (mode != .run) {
                        _ = try self.evaluate(span, mode, null);
                        return false;
                    }
                    self.noteExpression(span, false);
                    var from: types.Type = .unknown;
                    const value = try self.host.routineEvaluateTyped(self.frame, self.source, span.start, span.end, null, &from);
                    const cell = try self.castValue(value, from, .boolean, -1);
                    return cell == .boolean and cell.boolean;
                }

                fn columnOf(ty: types.Type, typmod: i32) V.Column {
                    return .{ .data_type = types.dataTypeOf(ty), .typmod = typmod };
                }

                // ---- statements -------------------------------------------

                fn block(self: *Self, mode: Mode, name: Name, top: bool) Error!Signal {
                    const c = &self.cursor;
                    const saved = self.frame.variables.count;
                    defer self.frame.variables.count = saved;
                    // A labeled block qualifies its variables (`label.name`).
                    if (name.len != 0) _ = try self.frame.variables.markBlock(name.slice());
                    const statement_current = self.current;
                    if (mode == .run) self.current = .{ .start = c.start(), .during = true };
                    if (try c.take("declare")) {
                        while (!c.is("begin")) {
                            if (c.atEnd()) return error.Syntax;
                            try self.declaration(mode);
                        }
                    }
                    if (mode == .run) self.current = statement_current;
                    try c.expect("begin");
                    const body = c.*;
                    const mark = if (mode == .run) self.host.routineMark() else undefined;
                    var signal: Signal = .normal;
                    var caught: ?Error = null;
                    // A block with handlers is a subtransaction: COMMIT and
                    // ROLLBACK are not allowed inside it (PostgreSQL 2D000).
                    const atomic = mode == .run and (self.purpose == .procedure or self.purpose == .do_block) and try self.hasHandlers();
                    if (atomic) {
                        self.atomic_depth += 1;
                        // Routines it calls cannot end the transaction either.
                        self.host.routineAtomic(true);
                    }
                    defer if (atomic) {
                        self.atomic_depth -= 1;
                        self.host.routineAtomic(false);
                    };
                    if (mode == .run) {
                        signal = self.statementList(.run) catch |err| blk: {
                            if (uncatchable(err)) return err;
                            caught = err;
                            break :blk .normal;
                        };
                    } else signal = try self.statementList(mode);
                    if (caught != null) {
                        // Find the handlers: skip the rest of the body.
                        self.cursor = body;
                        _ = try self.statementList(.skip);
                    }
                    if (try c.take("exception")) {
                        if (caught != null) self.host.routineRollback(mark);
                        var handled = false;
                        while (try c.take("when")) {
                            var matches = false;
                            while (true) {
                                if (try c.take("sqlstate")) {
                                    var buffer: [8]u8 = undefined;
                                    const len = try c.string(&buffer);
                                    if (len != 5 or !validState(buffer[0..5])) return error.Syntax;
                                    if (caught) |err| matches = matches or self.stateMatches(buffer[0..5], err);
                                } else {
                                    const condition = try c.identifier();
                                    if (types.same(condition.slice(), "others")) {
                                        // OTHERS excludes ASSERT_FAILURE (and QUERY_CANCELED).
                                        matches = matches or (caught != null and caught.? != error.AssertFailure);
                                    } else {
                                        if (!knownCondition(condition.slice())) return error.UndefinedObject;
                                        if (caught) |err| matches = matches or self.nameMatches(condition.slice(), err);
                                    }
                                }
                                if (!try c.take("or")) break;
                            }
                            try c.expect("then");
                            const run_handler = mode == .run and caught != null and matches and !handled;
                            if (run_handler) {
                                handled = true;
                                // The block's subtransaction is gone: its
                                // handler may end the transaction (PostgreSQL).
                                if (atomic) {
                                    self.atomic_depth -= 1;
                                    self.host.routineAtomic(false);
                                }
                                defer if (atomic) {
                                    self.atomic_depth += 1;
                                    self.host.routineAtomic(true);
                                };
                                signal = try self.handler(caught.?);
                            } else _ = try self.statementList(if (mode == .check) .check else .skip);
                        }
                        if (caught) |err| if (!handled) return err;
                    } else if (caught) |err| return err;
                    try c.expect("end");
                    try self.endLabel(name);
                    if (top) {
                        _ = try c.takeSymbol(.semicolon);
                    } else try c.expectSymbol(.semicolon);
                    return self.consume(signal, name);
                }

                /// A labeled EXIT ends at its own block or loop.
                fn consume(self: *Self, signal: Signal, name: Name) Signal {
                    _ = self;
                    return switch (signal) {
                        .exit => |wanted| if (name.len != 0 and types.same(wanted.slice(), name.slice())) .normal else signal,
                        else => signal,
                    };
                }

                /// The SQLSTATE of a caught error: a RAISE of a code the engine
                /// has no error for keeps it in the host (B11 wave 6).
                fn errorState(self: *Self, err: Error) [5]u8 {
                    if (err == error.RaisedCondition) return self.host.routineRaisedState();
                    const index = errorIndex(err) orelse return "XX000".*;
                    return conditions[index].state[0..5].*;
                }

                fn stateMatches(self: *Self, state: []const u8, err: Error) bool {
                    const actual = self.errorState(err);
                    return coversState(state, &actual);
                }

                fn nameMatches(self: *Self, name: []const u8, err: Error) bool {
                    const actual = self.errorState(err);
                    for (conditions) |entry| if (types.same(entry.name, name) and coversState(entry.state, &actual)) return true;
                    return false;
                }

                /// Runs a matching handler: SQLSTATE and SQLERRM are its own
                /// variables and GET STACKED DIAGNOSTICS reads `diag`. Kept
                /// out of block() so only a running handler holds them.
                noinline fn handler(self: *Self, err: Error) Error!Signal {
                    var diag: Diagnostics = undefined;
                    self.host.routineDiagnostics(err, &diag);
                    const previous_diag = self.diag;
                    const previous = self.handling;
                    self.diag = &diag;
                    self.handling = err;
                    const saved = self.frame.variables.count;
                    defer {
                        self.diag = previous_diag;
                        self.handling = previous;
                        self.frame.variables.count = saved;
                    }
                    const state = try self.frame.declare("sqlstate", .text, -1);
                    var cell: V.Cell = .{ .text = .{} };
                    setText(&cell.text, &diag.state);
                    self.frame.cells[state] = cell;
                    const message = try self.frame.declare("sqlerrm", .text, -1);
                    self.frame.cells[message] = .{ .text = diag.message };
                    return self.statementList(.run);
                }

                fn knownCondition(name: []const u8) bool {
                    for (conditions) |entry| if (types.same(entry.name, name)) return true;
                    return false;
                }

                fn declaration(self: *Self, mode: Mode) Error!void {
                    const c = &self.cursor;
                    const name_at = c.start();
                    const name = try c.identifier();
                    if (mode == .check) try self.shadowCheck(name.slice(), name_at);
                    // ALIAS FOR and bound cursors (B11 wave 6).
                    if (c.is("alias")) return self.aliasDeclaration(name);
                    if (c.is("cursor") or c.is("scroll") or (c.is("no") and try self.nextWordIs("scroll"))) return self.cursorDeclaration(name, mode);
                    const constant = try c.take("constant");
                    // `record` and composite types (B11 wave 5, composite
                    // lane): a record variable takes the shape of each row.
                    var typed: parser.Parser(config).TypeAt = undefined;
                    if (try self.percentType(c.start())) |found| {
                        typed = found;
                    } else if (c.is("record")) {
                        try c.advance();
                        typed = .{ .spec = .{ .ty = .record, .typmod = -1 }, .end = c.start() };
                    } else if (try self.host.routinePercentType(self.source, c.start())) |copied| {
                        // %ROWTYPE / %TYPE (B11 wave 6, records lane).
                        typed = copied;
                    } else if (self.host.routineType(self.source, c.start())) |builtin| {
                        typed = builtin;
                    } else |err| {
                        const user = (try self.host.routineUserType(self.source, c.start())) orelse return err;
                        // A composite type's typmod is its OID; a domain's
                        // (over a composite type too) is its value typmod.
                        typed = .{ .spec = .{ .ty = user.ty, .typmod = if (user.ty == .record and user.domain == 0) @intCast(user.oid) else user.typmod }, .end = user.end, .domain = user.domain };
                    }
                    self.cursor = try Cursor.init(self.source, typed.end);
                    if (self.cursor.symbol(.percent)) return error.UnsupportedStatement;
                    if (self.cursor.is("collate")) {
                        try self.cursor.advance();
                        _ = try self.cursor.identifier();
                    }
                    var not_null = false;
                    if (self.cursor.is("not")) {
                        try self.cursor.advance();
                        try self.cursor.expect("null");
                        not_null = true;
                    }
                    var initial: ?Span = null;
                    if (try self.cursor.take("default") or try self.assignOperator()) {
                        initial = try self.expression(.{});
                    }
                    try self.cursor.expectSymbol(.semicolon);
                    if (not_null and initial == null) return error.NullValueNotAllowed;
                    // A CONSTANT without a default stays NULL (pl_gram.y
                    // asks a default only of NOT NULL).
                    const index = try self.frame.declare(name.slice(), typed.spec.ty, typed.spec.typmod);
                    self.frame.variables.items[index].domain = typed.domain;
                    self.frame.constant[index] = constant;
                    self.frame.not_null[index] = not_null;
                    // A domain variable without a default starts as NULL
                    // assigned through the domain (a NOT NULL domain is 23502;
                    // the domain's own DEFAULT is not used), as
                    // exec_stmt_block (B11 wave 6, domain-routines lane).
                    if (initial == null and typed.domain != 0 and mode == .run)
                        try self.store(.{ .index = index, .ty = typed.spec.ty, .typmod = typed.spec.typmod }, .null_value, true);
                    if (initial) |span| {
                        if (mode == .run) {
                            // The default sees the variables declared before it.
                            self.frame.variables.count = index;
                            self.noteExpression(span, false);
                            var from: types.Type = .unknown;
                            const value = self.host.routineEvaluateTyped(self.frame, self.source, span.start, span.end, null, &from) catch |err| {
                                self.frame.variables.count = index + 1;
                                return err;
                            };
                            self.frame.variables.count = index + 1;
                            try self.storeCast(.{ .index = index, .ty = typed.spec.ty, .typmod = typed.spec.typmod }, value, from);
                        } else {
                            self.frame.variables.count = index;
                            _ = try self.evaluate(span, mode, null);
                            self.frame.variables.count = index + 1;
                        }
                    }
                }

                fn nextWordIs(self: *Self, comptime word: []const u8) Error!bool {
                    const next = try self.cursor.peek();
                    return next.kind == .word and types.keyword(next.raw(self.source), word);
                }

                /// `name ALIAS FOR $n | variable;` (B11 wave 6): another name
                /// of the same variable.
                fn aliasDeclaration(self: *Self, name: Name) Error!void {
                    const c = &self.cursor;
                    try c.expect("alias");
                    try c.expect("for");
                    var aliased: usize = 0;
                    if (c.current.kind == .parameter) {
                        const lexeme = c.lexeme();
                        const number = std.fmt.parseInt(usize, lexeme[1..], 10) catch return error.Syntax;
                        if (number == 0 or number > self.frame.variables.parameters) return error.UndefinedObject;
                        aliased = number - 1;
                        try c.advance();
                    } else {
                        const other = try c.identifier();
                        // ALIAS FOR new / old: the trigger's row.
                        const row = if (self.purpose == .trigger) self.frame.variables.rowRecord(other.slice()) else 0;
                        if (row != 0 and self.frame.variables.find(other.slice()) == null) {
                            try c.expectSymbol(.semicolon);
                            const index = try self.frame.declare(name.slice(), .record, -1);
                            self.frame.variables.items[index].row_alias = row;
                            return;
                        }
                        aliased = self.frame.variables.find(other.slice()) orelse return error.Syntax;
                    }
                    try c.expectSymbol(.semicolon);
                    const item = self.frame.variables.items[aliased];
                    const index = try self.frame.declare(name.slice(), item.ty, item.typmod);
                    self.frame.variables.items[index].alias = @intCast(aliased + 1);
                    self.frame.variables.items[index].domain = item.domain;
                }

                /// `variable%TYPE` (B11 wave 6): the variable's type and the
                /// end of `%TYPE`; null for anything else (`table.column%TYPE`
                /// and `%ROWTYPE` are routinePercentType's).
                fn percentType(self: *Self, at: usize) Error!?parser.Parser(config).TypeAt {
                    var c = Cursor.init(self.source, at) catch return null;
                    const name = c.identifier() catch return null;
                    if (!c.symbol(.percent)) return null;
                    c.advance() catch return null;
                    if (!c.is("type")) return null;
                    try c.advance();
                    const index = self.frame.variables.find(name.slice()) orelse return error.UndefinedObject;
                    const item = self.frame.variables.items[index];
                    return .{ .spec = .{ .ty = item.ty, .typmod = item.typmod }, .end = c.start(), .domain = item.domain };
                }

                fn assignOperator(self: *Self) Error!bool {
                    const c = &self.cursor;
                    if (c.symbol(.colon)) {
                        const next = try c.peek();
                        if (next.kind == .symbol and next.symbol == .eq and next.start == c.current.end) {
                            try c.advance();
                            try c.advance();
                            return true;
                        }
                        return false;
                    }
                    return c.takeSymbol(.eq);
                }

                /// `name`, `record.field` (NEW / OLD in a trigger); a
                /// subscripted variable only as an assignment's target.
                fn target(self: *Self, mode: Mode) Error!Target {
                    const place = try self.assignTarget(mode);
                    if (place.subscript != null) return error.UnsupportedStatement;
                    return place;
                }

                fn assignTarget(self: *Self, mode: Mode) Error!Target {
                    const c = &self.cursor;
                    const begin = c.start();
                    if (c.current.kind == .parameter) {
                        // `$n := value`: parameter n (OUT ones included), as
                        // an expression's $n reads it.
                        const lexeme = c.lexeme();
                        const number = std.fmt.parseInt(usize, lexeme[1..], 10) catch return error.Syntax;
                        if (number == 0 or number > self.frame.variables.parameters) return error.Syntax;
                        try c.advance();
                        const index = number - 1;
                        const item = &self.frame.variables.items[index];
                        if (self.frame.constant[index]) return error.ErrorInAssignment;
                        return .{ .index = index, .ty = item.ty, .typmod = item.typmod };
                    }
                    const first = try c.identifier();
                    if (try c.takeSymbol(.dot)) {
                        const field = try c.identifier();
                        const record = self.frame.variables.rowRecord(first.slice());
                        if (record == 0) {
                            var place = try self.fieldTarget(first, field, mode);
                            // `record.field[...] := value`: array_set over the
                            // field's value, stored back into the field.
                            if (c.symbol(.lbracket)) {
                                place.subscript = .{ .start = begin, .end = try self.subscriptEnd(begin) };
                                if (c.symbol(.dot)) return error.UnsupportedStatement;
                            }
                            return place;
                        }
                        const table = self.frame.variables.record_table orelse {
                            if (mode == .check) return .{ .record = record };
                            return error.TableNotFound;
                        };
                        for (table.columns[0..table.column_count], 0..) |*column, index| {
                            if (types.same(column.name.slice(), field.slice())) return .{ .record = record, .index = index, .ty = types.typeOfData(column.data_type), .typmod = column.typmod };
                        }
                        return error.ColumnNotFound;
                    }
                    // An unknown target is a compile error in PostgreSQL (42601).
                    const index = self.frame.variables.find(first.slice()) orelse return error.Syntax;
                    const item = &self.frame.variables.items[index];
                    if (self.frame.constant[index]) return error.ErrorInAssignment;
                    if (c.symbol(.lbracket)) {
                        // `variable[...] := value`: the subscripts' text runs
                        // with the value through array_set (one or more
                        // bracketed subscripts; a field after them is 0A000).
                        if (item.alias != 0 or item.row_alias != 0) return error.UnsupportedStatement;
                        const end = try self.subscriptEnd(begin);
                        if (c.symbol(.dot)) return error.UnsupportedStatement;
                        return .{ .index = index, .ty = item.ty, .typmod = item.typmod, .subscript = .{ .start = begin, .end = end } };
                    }
                    return .{ .index = index, .ty = item.ty, .typmod = item.typmod };
                }

                /// The end of an assignment target's bracketed subscripts
                /// (one or more) at the cursor.
                fn subscriptEnd(self: *Self, begin: usize) Error!usize {
                    const c = &self.cursor;
                    var depth: usize = 0;
                    var end = begin;
                    while (true) {
                        if (c.atEnd() or c.symbol(.semicolon)) return error.Syntax;
                        if (c.symbol(.lbracket)) depth += 1;
                        if (c.symbol(.rbracket)) depth -= 1;
                        end = c.current.end;
                        try c.advance();
                        if (depth == 0 and !c.symbol(.lbracket)) break;
                    }
                    return end;
                }

                /// `variable.field` of a composite or `record` variable.
                fn fieldTarget(self: *Self, variable: Name, field: Name, mode: Mode) Error!Target {
                    const index = self.frame.variables.find(variable.slice()) orelse return error.Syntax;
                    const item = &self.frame.variables.items[index];
                    if (item.ty != .record) return error.UnsupportedStatement;
                    if (self.frame.constant[index]) return error.ErrorInAssignment;
                    var fields: catalog_objects.CompositeFields = .{ .bytes = &.{} };
                    if (item.typmod > 0) {
                        fields.bytes = value_module.compositeLayout(self.host.routineSession(), @intCast(item.typmod)) orelse return error.UndefinedObject;
                    } else if (item.shape != 0) {
                        fields.bytes = self.frame.variables.shapeBytes(item.shape - 1);
                    } else {
                        // A record variable's fields are known once assigned.
                        if (mode == .check) return .{ .index = index, .field = 0, .ty = .unknown };
                        return error.ObjectNotInPrerequisiteState;
                    }
                    var position: usize = 0;
                    while (fields.next()) |entry| : (position += 1) {
                        if (!types.same(entry.name, field.slice())) continue;
                        const typed = types.oidType(entry.oid, entry.typmod) orelse return error.UnsupportedStatement;
                        return .{ .index = index, .field = position, .ty = typed.ty, .typmod = typed.typmod };
                    }
                    return error.ColumnNotFound;
                }

                /// The row shape of `record` variable `index`: its slot of
                /// record_shapes (ColumnCapacity past Config.routine_records).
                fn shapeOf(self: *Self, index: usize) Error!B.ShapeWriter {
                    const variables = &self.frame.variables;
                    if (variables.items[index].shape == 0) {
                        if (variables.record_shape_count == variables.record_shapes.len) {
                            // A shape no live variable holds (a FOR loop's
                            // record variable after its loop) is reused.
                            const free = search: for (0..variables.record_shape_count) |shape| {
                                for (variables.items[0..variables.count]) |*item| {
                                    if (item.shape == shape + 1) continue :search;
                                }
                                break :search shape;
                            } else return error.ColumnCapacity;
                            variables.items[index].shape = @intCast(free + 1);
                            return variables.restartShape(free);
                        }
                        variables.record_shapes[variables.record_shape_count] = .{ .start = variables.record_bytes_len };
                        variables.record_shape_count += 1;
                        variables.items[index].shape = @intCast(variables.record_shape_count);
                    }
                    return variables.restartShape(variables.items[index].shape - 1);
                }

                fn shapeAppend(shape: B.ShapeWriter, name: []const u8, oid: u32, typmod: i32) Error!void {
                    if (name.len == 0 or name.len > 255) return error.ColumnCapacity;
                    var out: [1 + 255 + 8]u8 = undefined;
                    const length = 1 + name.len + 8;
                    out[0] = @intCast(name.len);
                    @memcpy(out[1..][0..name.len], name);
                    for ([_]u32{ oid, @bitCast(typmod) }, 0..) |word, part| {
                        for (0..4) |byte| out[1 + name.len + part * 4 + byte] = @truncate(word >> @intCast(byte * 8));
                    }
                    try shape.append(out[0..length]);
                }

                /// A `record` variable takes the shape of the record it is
                /// given: a composite type's fields, else f1, f2, ...
                fn takeShape(self: *Self, index: usize, value: *const V.Cell) Error!void {
                    if (value.* != .record) return;
                    const shape = try self.shapeOf(index);
                    const bytes = value.record.slice();
                    const oid = V.Records.typeOf(bytes);
                    if (oid != types.record_oid) if (value_module.compositeLayout(self.host.routineSession(), oid)) |layout| {
                        try shape.append(layout);
                        return;
                    };
                    var reader = V.Records.Reader.init(bytes);
                    var item: V.Records.Field = .{};
                    var digits: [8]u8 = undefined;
                    while (reader.next(&item)) {
                        const name = std.fmt.bufPrint(&digits, "f{d}", .{reader.index}) catch return error.ColumnCapacity;
                        try shapeAppend(shape, name, types.typeOid(item.data_type), item.typmod);
                    }
                }

                /// A record column bound for a field of another type converts
                /// through its text, as PL/pgSQL's I/O coercion (records lane:
                /// `SELECT row INTO composite` assigns the row to the first
                /// field).
                fn ioRecordColumns(self: *Self, place: Target, capture: *Capture) Error!void {
                    const item = &self.frame.variables.items[place.index];
                    const layout = value_module.compositeLayout(self.host.routineSession(), @intCast(item.typmod)) orelse return error.UndefinedObject;
                    var fields: catalog_objects.CompositeFields = .{ .bytes = layout };
                    var column: usize = 0;
                    // Missing columns are NULL, extra ones ignored
                    // (exec_move_row_from_fields).
                    defer capture.count = column;
                    while (fields.next()) |field| : (column += 1) {
                        if (column == capture.cells.len) return error.ColumnCapacity;
                        if (column >= capture.count) {
                            capture.cells[column] = .null_value;
                            capture.tys[column] = .unknown;
                            continue;
                        }
                        if (capture.tys[column] != .record or types.typeFromOid(field.oid) == null) continue;
                        if (capture.cells[column] != .null_value) capture.cells[column] = try E.cast(capture.cells[column], .record, .text, -1, self.host.routineSession());
                        capture.tys[column] = .unknown;
                    }
                }

                /// The record a SELECT INTO gives a lone composite or `record`
                /// target from separate columns: a composite variable's type,
                /// or the row's own shape for a `record` variable.
                fn rowRecord(self: *Self, place: Target, capture: *const Capture) Error!V.Cell {
                    const item = &self.frame.variables.items[place.index];
                    if (item.typmod > 0) return self.host.compositeOfColumns(item.typmod, capture.cells[0..capture.count], capture.tys[0..capture.count]);
                    // A wide row (pg_event_trigger_dropped_objects' twelve
                    // columns) outgrows a cell into the session's value
                    // region, as ownLong keeps a long value.
                    const session = self.host.routineSession();
                    var out: V.Text = .{};
                    var builder = try Io.recordBuilder(&out, types.record_oid, session);
                    errdefer builder.discard();
                    const shape = try self.shapeOf(place.index);
                    for (0..capture.count) |column| {
                        const ty: types.Type = if (capture.tys[column] == .unknown) .text else capture.tys[column];
                        if (ty == .record) {
                            // A record column is a nested record field (records
                            // lane) of its value's composite type.
                            const cell = &capture.cells[column];
                            const oid = if (cell.* == .record) V.Records.typeOf(cell.record.slice()) else types.record_oid;
                            const typmod: i32 = if (oid == types.record_oid) -1 else @intCast(oid);
                            try builder.append(.record, typmod, cell);
                            try shapeAppend(shape, capture.names[column].slice(), oid, typmod);
                            continue;
                        }
                        try builder.append(types.dataTypeOf(ty), -1, &capture.cells[column]);
                        try shapeAppend(shape, capture.names[column].slice(), types.typeOid(types.dataTypeOf(ty)), -1);
                    }
                    try Io.finishRecord(&builder, session);
                    return .{ .record = out };
                }

                /// NEW of a DELETE trigger as a row of NULLs (a field of it
                /// is being assigned).
                fn materializeNew(self: *Self) Error!*E.Row {
                    const spare = self.frame.new_spare orelse return error.ObjectNotInPrerequisiteState;
                    spare.* = @splat(.null_value);
                    self.frame.new = spare;
                    return spare;
                }

                /// Stores a value already converted to the target's type.
                fn store(self: *Self, place: Target, value: V.Cell, initializing: bool) Error!void {
                    _ = initializing;
                    if (place.field) |field| return self.storeField(place, field, value);
                    if (place.record == 0 and place.ty == .record and place.typmod <= 0) {
                        // A `record` variable takes any row and its shape.
                        try self.takeShape(place.index, &value);
                        self.frame.cells[place.index] = value;
                        return;
                    }
                    var column = columnOf(place.ty, place.typmod);
                    // A domain variable's value passes the domain's
                    // constraints (domain-routines lane).
                    if (place.record == 0) column.domain = self.frame.variables.items[place.index].domain;
                    switch (place.record) {
                        0 => {
                            const stored = try self.ownLong(try D.storeValue(&column, value, self.host.routineSession()));
                            if (stored == .null_value and self.frame.not_null[place.index]) return error.NullValueNotAllowed;
                            self.frame.cells[place.index] = stored;
                            return;
                        },
                        else => {},
                    }
                    const stored = try self.ownLong(try D.storeValue(&column, value, self.host.routineSession()));
                    switch (place.record) {
                        0 => unreachable,
                        1 => (self.frame.new orelse try self.materializeNew())[place.index] = stored,
                        else => (self.frame.old orelse return error.ObjectNotInPrerequisiteState)[place.index] = stored,
                    }
                }

                /// A variable's value longer than a cell (round 5): its bytes
                /// must live as long as the routine. Values computed at the
                /// routine's level are in the value region of the statement
                /// the routine runs under, below every nested statement's
                /// floor, and stay. Bytes elsewhere (a nested statement's
                /// region, which the next one reuses) are copied there
                /// first. Without bound value memory a long value is 54000,
                /// as before.
                fn ownLong(self: *Self, value: V.Cell) Error!V.Cell {
                    const bytes = V.outOfLine(&value) orelse return value;
                    const session = self.host.routineSession();
                    if (session.max_value_bytes == 0) return error.TextCapacity;
                    const region = session.value_bytes orelse return error.TextCapacity;
                    const base = @intFromPtr(region.bytes.ptr);
                    const at = @intFromPtr(bytes.ptr);
                    if (at >= base and at + bytes.len <= base + region.used) return value;
                    if (bytes.len > region.bytes.len - region.used) return error.TextCapacity;
                    // A nested statement's bytes lie above `used` and may
                    // overlap the destination: a forward copy is safe there.
                    const owned = region.bytes[region.used..][0..bytes.len];
                    std.mem.copyForwards(u8, owned, bytes);
                    region.used += bytes.len;
                    return V.relocated(&value, owned);
                }

                /// `variable.field := value`: the record with that field
                /// replaced (a NULL composite variable becomes a row of NULLs;
                /// an unassigned `record` variable is 55000).
                fn storeField(self: *Self, place: Target, field: usize, value: V.Cell) Error!void {
                    const column = columnOf(place.ty, place.typmod);
                    const session = self.host.routineSession();
                    const stored = try self.ownLong(try D.storeValue(&column, value, session));
                    const item = &self.frame.variables.items[place.index];
                    var current = self.frame.cells[place.index];
                    if (current == .null_value) {
                        if (item.typmod <= 0) return error.ObjectNotInPrerequisiteState;
                        const layout = value_module.compositeLayout(session, @intCast(item.typmod)) orelse return error.UndefinedObject;
                        var out: V.Text = .{};
                        var builder = try Io.recordBuilder(&out, @intCast(item.typmod), session);
                        errdefer builder.discard();
                        var fields: catalog_objects.CompositeFields = .{ .bytes = layout };
                        const nothing: V.Cell = .null_value;
                        while (fields.next()) |entry| {
                            const typed = types.oidType(entry.oid, entry.typmod) orelse return error.UnsupportedStatement;
                            try builder.append(types.dataTypeOf(typed.ty), typed.typmod, &nothing);
                        }
                        try Io.finishRecord(&builder, session);
                        current = .{ .record = out };
                    }
                    if (current != .record) return error.TypeMismatch;
                    current = try Io.currentValue(current, session);
                    var out: V.Text = .{};
                    const bytes = current.record.slice();
                    var builder = try Io.recordBuilder(&out, V.Records.typeOf(bytes), session);
                    errdefer builder.discard();
                    try V.Records.withField(bytes, field, &stored, &builder);
                    try Io.finishRecord(&builder, session);
                    self.frame.cells[place.index] = .{ .record = out };
                }

                /// Converts a value of type `from` to the target (assignment;
                /// without an assignment cast PL/pgSQL converts through the
                /// types' text forms, as exec_cast_value's I/O coercion).
                fn storeCast(self: *Self, place: Target, value: V.Cell, from: types.Type) Error!void {
                    var cell = value;
                    // A record into a composite variable takes its type
                    // (its fields must match; composite lane).
                    if (place.ty == .record and place.field == null) {
                        if (cell == .record and place.typmod > 0) cell = try self.moveRecord(cell, @intCast(place.typmod));
                        if (cell != .null_value and cell != .record) return error.TypeMismatch;
                        return self.store(place, cell, false);
                    }
                    cell = try self.castValue(cell, from, place.ty, place.typmod);
                    try self.store(place, cell, false);
                }

                /// exec_cast_value (COERCION_PLPGSQL): a value of type `from`
                /// becomes type `to` by an assignment cast, else through the
                /// types' text forms (I/O coercion: any type converts, the
                /// target's input function decides; B11 wave 6). The typmod
                /// and a domain's constraints are the caller's (D.store).
                fn castValue(self: *Self, value: V.Cell, from: types.Type, to: types.Type, typmod: i32) Error!V.Cell {
                    var cell = value;
                    // A row of another type: its fields by position.
                    if (cell == .record and to == .record and typmod > 0 and V.Records.typeOf(cell.record.slice()) != @as(u32, @intCast(typmod)))
                        return self.moveRecord(cell, @intCast(typmod));
                    // An enum's typmod is its type: labels are read with it
                    // (domain-routines lane); so are a composite type's, and
                    // an array of one's or a range over one's, fields.
                    const enum_typmod: i32 = if (types.enumType(to) or to == .record or types.recordArray(to) or types.recordRangeType(to)) typmod else -1;
                    // Another kind of array, or rows of another type, become
                    // an array of a composite type through array_in.
                    if (cell == .array and types.recordArray(to) and typmod > 0 and (!types.recordArray(from) or otherElements(&cell, @intCast(typmod)))) {
                        const session = self.host.routineSession();
                        const text = try E.cast(cell, from, .text, -1, session);
                        return E.cast(text, .text, to, typmod, session);
                    }
                    // Another enum type converts through its text, as
                    // PL/pgSQL's I/O coercion.
                    const other_enum = cell == .enum_value and to == .enum_value and typmod > 0 and @as(i64, cell.enum_value.type_oid) != typmod;
                    if (cell != .null_value and from != to and from != .unknown) {
                        if (try self.host.routineUserCast(cell, from, to, typmod)) |converted| return converted;
                    }
                    if (cell != .null_value and (from != to or other_enum) and from != .unknown) {
                        const session = self.host.routineSession();
                        if (!other_enum and (value_module.castable(from, to, .assignment) or (value_module.integral(from) and value_module.integral(to)))) {
                            cell = try E.cast(cell, from, to, enum_typmod, session);
                        } else {
                            const text = try E.cast(cell, from, .text, -1, session);
                            cell = try E.cast(text, .text, to, enum_typmod, session);
                        }
                    } else if (cell != .null_value and from == .unknown and cell == .text and to != .text) {
                        cell = try E.cast(cell, .text, to, enum_typmod, self.host.routineSession());
                    }
                    return cell;
                }

                /// Whether an array's rows are of another type than `oid`.
                fn otherElements(cell: *const V.Cell, oid: u32) bool {
                    var items = V.Arrays.Reader.init(cell.array.slice());
                    var element: V.Cell = undefined;
                    while (items.next(&element)) {
                        if (element == .record) return V.Records.typeOf(element.record.slice()) != oid;
                    }
                    return false;
                }

                /// The variable an expression consists of, if any.
                fn plainVariable(self: *const Self, span: Span) ?usize {
                    return self.frame.variables.find(std.mem.trim(u8, self.source[span.start..span.end], " \t\r\n"));
                }

                /// Whether an expression is one function call: PL/pgSQL
                /// takes over the row a function made without looking at it.
                fn loneCall(text: []const u8) bool {
                    var at: usize = 0;
                    while (at < text.len and (std.ascii.isAlphanumeric(text[at]) or text[at] == '_' or text[at] == '.')) at += 1;
                    if (at == 0 or at == text.len or text[at] != '(' or std.ascii.eqlIgnoreCase(text[0..at], "row")) return false;
                    var depth: usize = 0;
                    var quoted = false;
                    while (at < text.len) : (at += 1) {
                        if (text[at] == '\'') quoted = !quoted;
                        if (quoted) continue;
                        if (text[at] == '(') depth += 1;
                        if (text[at] == ')') {
                            depth -= 1;
                            if (depth == 0) return at + 1 == text.len;
                        }
                    }
                    return false;
                }

                /// exec_move_row_from_datum of a row of a named type into a
                /// record variable. The variable keeps the definition its
                /// type had when it was first used: another variable's row
                /// must have the same one (check_record_tupdescs_match,
                /// 55000), a value formed later than it is outdated
                /// (heap_datum_check, 22P07). False: the variable has the
                /// value already.
                noinline fn moveNamed(self: *Self, place: Target, value: *V.Cell, span: Span) Error!bool {
                    const bytes = value.record.slice();
                    const oid = V.Records.typeOf(bytes);
                    if (oid == types.record_oid) return true;
                    const session = self.host.routineSession();
                    const source = self.plainVariable(span);
                    if (source != null and source.? == place.index) return false;
                    const held = &self.frame.cells[place.index];
                    const same = held.* == .record and V.Records.typeOf(held.record.slice()) == oid;
                    if (same or (place.typmod > 0 and @as(u32, @intCast(place.typmod)) == oid)) {
                        const given = record_module.stampOf(bytes);
                        const kept = if (same) record_module.stampOf(held.record.slice()) else Io.typeStamp(session, oid);
                        if (!given.eql(kept)) {
                            if (source != null) {
                                if (given.dropped != kept.dropped or !sameFields(session, bytes, oid, if (same) held.record.slice() else null)) return self.incompatible();
                            } else if (same and given.version > kept.version and !loneCall(std.mem.trim(u8, self.source[span.start..span.end], " \t\r\n")))
                                try Io.recordMismatch(session, "using outdated tuple descriptor when deforming row type");
                        } else if (same and place.typmod > 0) {
                            try self.store(place, value.*, false);
                            return false;
                        }
                    }
                    // A `record` variable's fields are read by today's names.
                    if (place.typmod <= 0) value.* = try Io.currentValue(value.*, session);
                    return true;
                }

                /// compatible_tupdescs: the fields of row `bytes` are those
                /// of `held`, else of type `oid` as it is now.
                fn sameFields(session: anytype, bytes: []const u8, oid: u32, held: ?[]const u8) bool {
                    var given = V.Records.Reader.init(bytes);
                    var item: V.Records.Field = .{};
                    if (held) |row| {
                        var kept = V.Records.Reader.init(row);
                        var other: V.Records.Field = .{};
                        if (given.total != kept.total) return false;
                        while (given.next(&item) and kept.next(&other)) {
                            if (item.data_type != other.data_type or (item.typmod != other.typmod and other.typmod >= 0)) return false;
                        }
                        return true;
                    }
                    const layout = value_module.compositeLayout(session, oid) orelse return false;
                    var fields: catalog_objects.CompositeFields = .{ .bytes = layout };
                    while (fields.next()) |field| {
                        if (!given.next(&item)) return false;
                        const typed = types.oidType(field.oid, field.typmod) orelse return false;
                        if (item.data_type != types.dataTypeOf(typed.ty) or (item.typmod != typed.typmod and typed.typmod >= 0)) return false;
                    }
                    return given.index == given.total;
                }

                noinline fn incompatible(self: *Self) Error {
                    var diag: Diagnostics = .{ .active = true, .err = error.ObjectNotInPrerequisiteState, .state = "55000".* };
                    setText(&diag.message, "assigned value is incompatible with the variable's type");
                    setText(&diag.detail, "A variable can retain the type definition established when it was first used.");
                    self.host.routineRaise(&diag);
                    return error.ObjectNotInPrerequisiteState;
                }

                /// exec_move_row into a variable of composite type `oid`: the
                /// record's fields by position, each converted as
                /// exec_cast_value does (missing ones NULL, extra ones
                /// ignored).
                noinline fn moveRecord(self: *Self, cell: V.Cell, oid: u32) Error!V.Cell {
                    const session = self.host.routineSession();
                    const current = try Io.currentValue(cell, session);
                    const bytes = current.record.slice();
                    if (V.Records.typeOf(bytes) == oid) return current;
                    const layout = value_module.compositeLayout(session, oid) orelse return error.UndefinedObject;
                    var fields: catalog_objects.CompositeFields = .{ .bytes = layout };
                    var reader = V.Records.Reader.init(bytes);
                    var item: V.Records.Field = .{};
                    var out: V.Text = .{};
                    var builder = try Io.recordBuilder(&out, oid, session);
                    errdefer builder.discard();
                    while (fields.next()) |entry| {
                        const typed = types.oidType(entry.oid, entry.typmod) orelse return error.UnsupportedStatement;
                        var value: V.Cell = .null_value;
                        builder.hold();
                        if (reader.next(&item) and item.cell != .null_value) {
                            const converted = try self.castValue(item.cell, types.typeOfData(item.data_type), typed.ty, typed.typmod);
                            var column = columnOf(typed.ty, typed.typmod);
                            column.domain = entry.domain;
                            value = try D.storeValue(&column, converted, session);
                        }
                        try builder.rejoin();
                        try builder.append(types.dataTypeOf(typed.ty), typed.typmod, &value);
                    }
                    try Io.finishRecord(&builder, session);
                    return .{ .record = out };
                }

                const casting_text = "while casting return value to function's return type";

                /// The record a RETURN / RETURN NEXT gives a function
                /// returning a composite type or `record`: a non-composite
                /// value is 42804 (exec_stmt_return / exec_stmt_return_next);
                /// a record of another type converts by position when its
                /// field types are the result's (convert_tuples_by_position),
                /// at the end of the function for RETURN ("while casting
                /// return value to function's return type").
                noinline fn recordResult(self: *Self, span: Span, next: bool) Error!V.Cell {
                    const column = &self.return_column;
                    const session = self.host.routineSession();
                    self.noteExpression(span, false);
                    if (try self.host.routineExpressionType(self.frame, self.source, span.start, span.end)) |ty| {
                        if (ty != .record and ty != .unknown)
                            return self.runFailure(error.TypeMismatch, "42804", "cannot return non-composite value from function returning composite type", .{});
                    }
                    var anonymous = column.*;
                    anonymous.typmod = -1;
                    anonymous.domain = 0;
                    const value = try self.host.routineEvaluate(self.frame, self.source, span.start, span.end, &anonymous);
                    if (value != .record) return self.ownLong(try D.storeValue(column, value, session));
                    // The error context is captured after this returns: an
                    // error keeps "while casting return value" (as
                    // resultValue does), success clears it.
                    if (!next) self.current.err_text = casting_text;
                    var cell = value;
                    // RETURN of a value of the result's own type hands it
                    // over unread: the caller finds out what an ALTER TYPE
                    // did to it (the host makes it current).
                    if (column.typmod > 0 and (next or V.Records.typeOf(value.record.slice()) != @as(u32, @intCast(column.typmod)))) {
                        const text = std.mem.trim(u8, self.source[span.start..span.end], " \t\r\n");
                        const variable = next and self.frame.variables.find(text) != null;
                        const message: []const u8 = if (variable) "wrong record type supplied in RETURN NEXT" else "returned record type does not match expected record type";
                        cell = try self.positionalRecord(cell, @intCast(column.typmod), message, text);
                    }
                    const stored = try D.storeValue(column, cell, session);
                    self.current.err_text = "";
                    return self.ownLong(stored);
                }

                /// A trigger's RETURN of a row value (plpgsql_exec_trigger):
                /// NULL skips the row; a record's fields must be the
                /// triggering table's column types in order
                /// (convert_tuples_by_position), then they are NEW's
                /// columns. Not a record: 42804.
                noinline fn triggerRowResult(self: *Self, span: Span) Error!Record {
                    self.noteExpression(span, false);
                    const returned = try self.host.routineEvaluate(self.frame, self.source, span.start, span.end, null);
                    // plpgsql_exec_trigger looks at the row after the body
                    // ("during function exit"); a variable's row is only
                    // read once the function is over.
                    self.current.err_text = "during function exit";
                    self.current.hidden = self.plainVariable(span) != null;
                    const value = try Io.currentValue(returned, self.host.routineSession());
                    self.current.hidden = false;
                    if (value == .null_value) {
                        self.current.err_text = "";
                        return .null_row;
                    }
                    if (value != .record) return self.runFailure(error.TypeMismatch, "42804", "cannot return non-composite value from function returning composite type", .{});
                    const table = self.frame.variables.record_table orelse return error.UnsupportedStatement;
                    const message = "returned row structure does not match the structure of the triggering table";
                    const bytes = value.record.slice();
                    const given = V.Records.count(bytes);
                    if (given != table.column_count) {
                        var detail: [160]u8 = undefined;
                        return self.recordMismatch(message, std.fmt.bufPrint(&detail, "Number of returned columns ({d}) does not match expected column count ({d}).", .{ given, table.column_count }) catch "");
                    }
                    var reader = V.Records.Reader.init(bytes);
                    var item: V.Records.Field = .{};
                    var position: usize = 0;
                    while (reader.next(&item)) : (position += 1) {
                        const column = &table.columns[position];
                        const given_oid = types.typeOid(item.data_type);
                        const wanted_oid = types.typeOid(column.data_type);
                        if (given_oid != wanted_oid) {
                            var given_name: [96]u8 = undefined;
                            var wanted_name: [96]u8 = undefined;
                            var detail: [400]u8 = undefined;
                            return self.recordMismatch(message, std.fmt.bufPrint(&detail, "Returned type {s} does not match expected type {s} in column \"{s}\" (position {d}).", .{
                                typeText(given_oid, item.typmod, &given_name), typeText(wanted_oid, column.typmod, &wanted_name), column.name.slice(), position + 1,
                            }) catch "");
                        }
                    }
                    self.current.err_text = "";
                    // DELETE has no NEW: a row only says the delete goes on.
                    if (self.frame.new == null) return .old;
                    reader = V.Records.Reader.init(bytes);
                    position = 0;
                    while (reader.next(&item)) : (position += 1) {
                        const column = &table.columns[position];
                        try self.storeCast(.{ .record = 1, .index = position, .ty = types.typeOfData(column.data_type), .typmod = column.typmod }, item.cell, types.typeOfData(item.data_type));
                    }
                    return .new;
                }

                /// build_attrmap_by_position: the record's fields have the
                /// composite type's field types in order (a typmod where the
                /// result's field has one) and their number; then the record
                /// is of that type.
                noinline fn positionalRecord(self: *Self, value: V.Cell, oid: u32, message: []const u8, source: []const u8) Error!V.Cell {
                    const cell = try Io.currentValue(value, self.host.routineSession());
                    const bytes = cell.record.slice();
                    if (V.Records.typeOf(bytes) == oid) return cell;
                    const layout = value_module.compositeLayout(self.host.routineSession(), oid) orelse return error.UndefinedObject;
                    var fields: catalog_objects.CompositeFields = .{ .bytes = layout };
                    var reader = V.Records.Reader.init(bytes);
                    var item: V.Records.Field = .{};
                    var expected: usize = 0;
                    var same = true;
                    while (fields.next()) |entry| {
                        expected += 1;
                        if (!reader.next(&item)) {
                            same = false;
                            continue;
                        }
                        const record_typmod = item.data_type == .record and item.typmod > 0;
                        const given_oid: u32 = if (record_typmod) @intCast(item.typmod) else types.typeOid(item.data_type);
                        const given_typmod: i32 = if (record_typmod) -1 else item.typmod;
                        if (given_oid != entry.oid or (given_typmod != entry.typmod and entry.typmod >= 0)) {
                            var given_name: [96]u8 = undefined;
                            var wanted_name: [96]u8 = undefined;
                            var detail: [400]u8 = undefined;
                            // A row constructor keeps an untyped literal
                            // `unknown` (transformRowExpr); RamSQL's record
                            // holds it as text.
                            const literal = given_oid == 25 and rowItemIsLiteral(source, expected - 1);
                            const given_text = if (literal) "unknown" else typeText(given_oid, given_typmod, &given_name);
                            const text = std.fmt.bufPrint(&detail, "Returned type {s} does not match expected type {s} in column \"{s}\" (position {d}).", .{
                                given_text, typeText(entry.oid, entry.typmod, &wanted_name), entry.name, expected,
                            }) catch "";
                            return self.recordMismatch(message, text);
                        }
                    }
                    const given = V.Records.count(bytes);
                    if (!same or given != expected) {
                        var detail: [160]u8 = undefined;
                        const text = std.fmt.bufPrint(&detail, "Number of returned columns ({d}) does not match expected column count ({d}).", .{ given, expected }) catch "";
                        return self.recordMismatch(message, text);
                    }
                    return .{ .record = try V.Records.retyped(bytes, oid, Io.typeStamp(self.host.routineSession(), oid), Io.spillRegion(self.host.routineSession())) };
                }

                /// Whether item `position` of the row constructor `source`
                /// ("(1, 'a')" or "ROW(1, 'a')") is a bare string literal.
                fn rowItemIsLiteral(source: []const u8, position: usize) bool {
                    var text = std.mem.trim(u8, source, " \t\r\n");
                    if (text.len >= 3 and std.ascii.eqlIgnoreCase(text[0..3], "row")) text = std.mem.trimStart(u8, text[3..], " \t\r\n");
                    if (text.len < 2 or text[0] != '(' or text[text.len - 1] != ')') return false;
                    const inner = text[1 .. text.len - 1];
                    var depth: usize = 0;
                    var quoted = false;
                    var item: usize = 0;
                    var start: usize = 0;
                    for (inner, 0..) |byte, at| {
                        if (quoted) {
                            if (byte == '\'') quoted = false;
                            continue;
                        }
                        switch (byte) {
                            '\'' => quoted = true,
                            '(' => depth += 1,
                            ')' => {
                                if (depth == 0) return false;
                                depth -= 1;
                            },
                            ',' => if (depth == 0) {
                                if (item == position) return bareLiteral(inner[start..at]);
                                item += 1;
                                start = at + 1;
                            },
                            else => {},
                        }
                    }
                    return item == position and item != 0 and bareLiteral(inner[start..]);
                }

                fn bareLiteral(item: []const u8) bool {
                    const text = std.mem.trim(u8, item, " \t\r\n");
                    if (text.len < 2 or text[0] != '\'' or text[text.len - 1] != '\'') return false;
                    // One literal ('a''b' doubles its quotes), nothing after it.
                    var at: usize = 1;
                    while (at < text.len - 1) : (at += 1) {
                        if (text[at] == '\'') {
                            if (text[at + 1] != '\'') return false;
                            at += 1;
                        }
                    }
                    return true;
                }

                /// format_type_with_typemod of a built-in type ("record" for
                /// others).
                fn typeText(oid: u32, typmod: i32, buffer: []u8) []const u8 {
                    var out: ruleutils.Out = .{ .buf = buffer };
                    ruleutils.formatType(oid, typmod, &out) catch return "record";
                    return buffer[0..out.len];
                }

                noinline fn recordMismatch(self: *Self, message: []const u8, detail: []const u8) Error {
                    var diag: Diagnostics = .{ .active = true, .err = error.TypeMismatch, .state = "42804".* };
                    setText(&diag.message, message);
                    setText(&diag.detail, detail);
                    self.host.routineRaise(&diag);
                    return error.TypeMismatch;
                }

                /// A RETURN / RETURN NEXT value of the function's result
                /// column: exec_cast_value to the result type (I/O coercion
                /// where no assignment cast exists), then the column's
                /// domain. A composite result binds against its type.
                fn resultValue(self: *Self, span: Span, next: bool) Error!V.Cell {
                    const column = &self.return_column;
                    const to = types.typeOfData(column.data_type);
                    if (to == .record) return self.recordResult(span, next);
                    if (types.recordArray(to)) {
                        const value = try self.evaluate(span, .run, column);
                        return self.ownLong(try D.storeValue(column, value, self.host.routineSession()));
                    }
                    self.noteExpression(span, false);
                    var from: types.Type = .unknown;
                    const value = try self.host.routineEvaluateTyped(self.frame, self.source, span.start, span.end, null, &from);
                    // plpgsql_exec_function casts the result after the body.
                    self.current.err_text = casting_text;
                    const stored = try D.storeValue(column, try self.castValue(value, from, to, column.typmod), self.host.routineSession());
                    self.current.err_text = "";
                    return self.ownLong(stored);
                }

                fn assignment(self: *Self, mode: Mode) Error!Signal {
                    try self.unknownStatement();
                    const place = try self.assignTarget(mode);
                    if (!try self.assignOperator()) return error.Syntax;
                    const span = try self.expression(.{});
                    try self.cursor.expectSymbol(.semicolon);
                    if (mode != .run) {
                        _ = try self.evaluate(span, mode, null);
                        return .normal;
                    }
                    var from: types.Type = .unknown;
                    self.noteExpression(span, true);
                    if (place.subscript) |subscripted| {
                        // The array with the element (or slice) replaced, in
                        // the variable's type; then the variable's domain.
                        const value = try self.host.routineAssignSubscript(self.frame, self.source, subscripted, span);
                        var whole = place;
                        whole.subscript = null;
                        try self.store(whole, value, false);
                        return .normal;
                    }
                    // A reg-typed value (`TG_RELID::regclass`) into a string
                    // variable is its output function's text, the object's
                    // name (exec_cast_value's I/O conversion).
                    var value = if (place.field == null and value_module.stringType(place.ty))
                        try self.host.routineEvaluateOutput(self.frame, self.source, span.start, span.end, &from)
                    else
                        try self.host.routineEvaluateTyped(self.frame, self.source, span.start, span.end, null, &from);
                    if (place.ty == .record and place.record == 0 and place.field == null) {
                        // transformPLAssignStmt: a value that is no row is
                        // coerced to the variable's type, by I/O conversion
                        // where there is no cast (record_in reads a string).
                        if (value != .null_value and value != .record and place.typmod > 0) {
                            value = try self.castValue(value, if (from == .unknown and value == .text) .text else from, .record, place.typmod);
                            from = .record;
                        }
                        if (value == .record and !try self.moveNamed(place, &value, span)) return .normal;
                    }
                    try self.storeCast(place, value, from);
                    return .normal;
                }

                /// A statement that starts with a word that names no variable
                /// and is no assignment is SQL to PostgreSQL
                /// (make_execsql_stmt), whose parser stops at that word.
                noinline fn unknownStatement(self: *Self) Error!void {
                    const c = &self.cursor;
                    if (c.current.kind != .word) return;
                    var probe = c.*;
                    const word = probe.identifier() catch return;
                    if (self.frame.variables.find(word.slice()) != null) return;
                    if (probe.symbol(.colon) or probe.symbol(.eq) or probe.symbol(.lbracket) or probe.symbol(.dot)) return;
                    var buffer: [config.name_bytes + 32]u8 = undefined;
                    const message = std.fmt.bufPrint(&buffer, "syntax error at or near \"{s}\"", .{c.lexeme()}) catch "syntax error";
                    return self.syntaxFailureAt(message, c.start());
                }

                fn ifStatement(self: *Self, mode: Mode) Error!Signal {
                    const c = &self.cursor;
                    try c.expect("if");
                    var taken = false;
                    var signal: Signal = .normal;
                    while (true) {
                        const condition = try self.expression(.{ .then = true, .semicolon = false });
                        try c.expect("then");
                        const hit = !taken and mode != .skip and (mode == .check or try self.boolean(condition, mode));
                        if (mode == .check) _ = try self.evaluate(condition, mode, null);
                        const branch: Mode = if (mode == .check) .check else if (hit and mode == .run) .run else .skip;
                        const outcome = try self.statementList(branch);
                        if (branch == .run) {
                            taken = true;
                            signal = outcome;
                        }
                        if (try c.take("elsif") or try c.take("elseif")) continue;
                        break;
                    }
                    if (try c.take("else")) {
                        const branch: Mode = if (mode == .check) .check else if (!taken and mode == .run) .run else .skip;
                        const outcome = try self.statementList(branch);
                        if (branch == .run) signal = outcome;
                    }
                    try c.expect("end");
                    try c.expect("if");
                    try c.expectSymbol(.semicolon);
                    return signal;
                }

                fn caseStatement(self: *Self, mode: Mode) Error!Signal {
                    const c = &self.cursor;
                    try c.expect("case");
                    var operand: ?Span = null;
                    if (!c.is("when")) operand = try self.expression(.{ .when = true, .semicolon = false });
                    if (mode == .check) if (operand) |span| {
                        _ = try self.evaluate(span, .check, null);
                    };
                    var taken = false;
                    var signal: Signal = .normal;
                    if (!c.is("when")) return error.Syntax;
                    while (try c.take("when")) {
                        var hit = false;
                        while (true) {
                            const value = try self.expression(.{ .then = true, .comma = true, .semicolon = false });
                            if (mode == .check) {
                                _ = try self.evaluate(value, .check, null);
                            } else if (mode == .run and !taken and !hit) {
                                hit = try self.caseMatch(operand, value);
                            }
                            if (!try c.takeSymbol(.comma)) break;
                        }
                        try c.expect("then");
                        const branch: Mode = if (mode == .check) .check else if (hit and mode == .run) .run else .skip;
                        const outcome = try self.statementList(branch);
                        if (branch == .run) {
                            taken = true;
                            signal = outcome;
                        }
                    }
                    var has_else = false;
                    if (try c.take("else")) {
                        has_else = true;
                        const branch: Mode = if (mode == .check) .check else if (!taken and mode == .run) .run else .skip;
                        const outcome = try self.statementList(branch);
                        if (branch == .run) {
                            taken = true;
                            signal = outcome;
                        }
                    }
                    try c.expect("end");
                    try c.expect("case");
                    try c.expectSymbol(.semicolon);
                    if (mode == .run and !taken and !has_else) return error.CaseNotFound;
                    return signal;
                }

                /// `operand = value` (searched CASE: `value` is the condition).
                fn caseMatch(self: *Self, operand: ?Span, value: Span) Error!bool {
                    const left = operand orelse return self.boolean(value, .run);
                    // Compare through one expression: (operand) = (value).
                    return self.host.routineCompare(self.frame, self.source, left, value);
                }

                fn loopStatement(self: *Self, mode: Mode, name: Name) Error!Signal {
                    const c = &self.cursor;
                    if (c.is("for")) return self.forStatement(mode, name);
                    if (c.is("foreach")) return self.foreachStatement(mode, name);
                    var condition: ?Span = null;
                    if (try c.take("while")) {
                        condition = try self.expression(.{ .loop = true, .semicolon = false });
                        if (mode == .check) _ = try self.evaluate(condition.?, .check, null);
                    }
                    try c.expect("loop");
                    const body = c.*;
                    var signal: Signal = .normal;
                    if (mode == .run) {
                        while (true) {
                            try self.host.routineCheckpoint();
                            if (condition) |span| if (!try self.boolean(span, .run)) break;
                            self.cursor = body;
                            const outcome = try self.statementList(.run);
                            switch (outcome) {
                                .normal => {},
                                .next => |wanted| if (wanted.len != 0 and !types.same(wanted.slice(), name.slice())) {
                                    signal = outcome;
                                    break;
                                },
                                .exit => |wanted| {
                                    if (wanted.len != 0 and !types.same(wanted.slice(), name.slice())) signal = outcome;
                                    break;
                                },
                                .returned => {
                                    signal = outcome;
                                    break;
                                },
                            }
                        }
                    }
                    self.cursor = body;
                    _ = try self.statementList(if (mode == .check) .check else .skip);
                    try c.expect("end");
                    try c.expect("loop");
                    try self.endLabel(name);
                    try c.expectSymbol(.semicolon);
                    return signal;
                }

                /// FOR: an integer range (`a .. b [BY c]`), a query, EXECUTE
                /// or a bound cursor (B11 wave 6; PostgreSQL's FORI, FORS,
                /// DYNFORS and FORC, told apart as pl_gram.y does).
                fn forStatement(self: *Self, mode: Mode, name: Name) Error!Signal {
                    const c = &self.cursor;
                    try c.expect("for");
                    const head = c.*;
                    _ = try c.identifier();
                    var list = false;
                    while (try c.takeSymbol(.comma)) {
                        list = true;
                        _ = try c.identifier();
                    }
                    try c.expect("in");
                    if (c.is("execute")) return self.queryLoop(mode, name, head, true);
                    if (!list) if (try self.cursorLoopVariable()) |variable| return self.cursorLoop(mode, name, head, variable);
                    if (!list and (c.is("reverse") or try self.rangeAhead())) {
                        self.cursor = head;
                        return self.integerLoop(mode, name);
                    }
                    return self.queryLoop(mode, name, head, false);
                }

                /// A `..` at the top level before the LOOP that ends the
                /// FOR header (an integer loop).
                fn rangeAhead(self: *Self) Error!bool {
                    var probe = self.cursor;
                    var depth: usize = 0;
                    while (!probe.atEnd()) {
                        if (depth == 0 and probe.is("loop")) return false;
                        if (depth == 0 and dotsAt(&probe) != null) return true;
                        if (probe.symbol(.lparen) or probe.symbol(.lbracket)) depth += 1;
                        if ((probe.symbol(.rparen) or probe.symbol(.rbracket)) and depth > 0) depth -= 1;
                        try probe.advance();
                    }
                    return error.Syntax;
                }

                /// The cursor variable a FOR loops over: a refcursor variable
                /// named after IN and followed by its arguments or LOOP. An
                /// unbound one is 42601 ("cursor FOR loop must use a bound
                /// cursor variable").
                fn cursorLoopVariable(self: *Self) Error!?usize {
                    const c = &self.cursor;
                    if (c.current.kind != .word and c.current.kind != .quoted_word) return null;
                    const index = self.variableAt(c) orelse return null;
                    if (self.frame.variables.items[index].ty != .refcursor) return null;
                    const next = try c.peek();
                    const follows = (next.kind == .symbol and next.symbol == .lparen) or (next.kind == .word and types.keyword(next.raw(self.source), "loop"));
                    if (!follows) return null;
                    if (self.frame.cursor_decl[index] == 0) return self.syntaxFailureAt("cursor FOR loop must use a bound cursor variable", c.current.start);
                    return index;
                }

                /// The variable the current word names (null: none).
                fn variableAt(self: *Self, c: *const Cursor) ?usize {
                    var probe = c.*;
                    const word = probe.identifier() catch return null;
                    return self.frame.variables.find(word.slice());
                }

                /// What a loop body's signal does to its loop: null goes on;
                /// else the loop stops with the signal it passes outward
                /// (`.normal` when the loop itself was the target).
                fn loopOutcome(outcome: Signal, name: Name) ?Signal {
                    return switch (outcome) {
                        .normal => null,
                        .next => |wanted| if (wanted.len != 0 and !types.same(wanted.slice(), name.slice())) outcome else null,
                        .exit => |wanted| if (wanted.len != 0 and !types.same(wanted.slice(), name.slice())) outcome else .normal,
                        .returned => outcome,
                    };
                }

                /// The loop targets of a FOR over rows: a record variable or
                /// a list of scalar variables (42601 for an unknown name).
                const LoopTargets = struct {
                    items: [config.columns]Target = undefined,
                    count: usize = 0,
                };

                fn loopTargets(self: *Self, mode: Mode, out: *LoopTargets) Error!void {
                    while (true) {
                        if (out.count == out.items.len) return error.ColumnCapacity;
                        out.items[out.count] = try self.target(mode);
                        out.count += 1;
                        if (!try self.cursor.takeSymbol(.comma)) break;
                    }
                }

                /// FOR targets IN query LOOP / FOR targets IN EXECUTE command
                /// [USING values] LOOP: the query runs once, its rows are
                /// kept as a portal (an unnamed one, visible in pg_cursors
                /// and kept across COMMIT / ROLLBACK in a procedure, as
                /// PostgreSQL pins it) and each row is assigned in turn. The
                /// targets keep the last row; FOUND tells whether any came.
                noinline fn queryLoop(self: *Self, mode: Mode, name: Name, head: Cursor, dynamic: bool) Error!Signal {
                    const c = &self.cursor;
                    self.cursor = head;
                    var targets: LoopTargets = .{};
                    try self.loopTargets(mode, &targets);
                    try c.expect("in");
                    if (mode == .run) self.current.kind = if (dynamic) "FOR over EXECUTE statement" else "FOR over SELECT rows";
                    var parts: Dynamic = .{};
                    var query: Span = .{};
                    if (dynamic) {
                        try c.expect("execute");
                        try self.dynamicClauses(mode, &parts, false, true);
                    } else {
                        query.start = c.start();
                        var depth: usize = 0;
                        while (!c.atEnd()) {
                            if (depth == 0 and c.is("loop")) break;
                            if (c.symbol(.lparen)) depth += 1;
                            if (c.symbol(.rparen) and depth > 0) depth -= 1;
                            try c.advance();
                        }
                        query.end = c.start();
                        if (query.end == query.start) return error.Syntax;
                    }
                    try c.expect("loop");
                    const body = c.*;
                    var signal: Signal = .normal;
                    if (mode == .check and !dynamic) try self.checkStatement(self.source[query.start..query.end]);
                    if (mode == .run) {
                        var portal: V.Text = .{};
                        const handle = if (dynamic)
                            try self.openDynamic(&parts, null, &portal, false, true)
                        else
                            try self.openQuery(self.frame, self.source[query.start..query.end], null, &portal, false, true);
                        defer self.host.routineCursorRelease(handle);
                        var iterated = false;
                        while (true) {
                            try self.host.routineCheckpoint();
                            if (!try self.fetchInto(handle, targets.items[0..targets.count])) break;
                            iterated = true;
                            self.cursor = body;
                            if (loopOutcome(try self.statementList(.run), name)) |stop| {
                                signal = stop;
                                break;
                            }
                        }
                        self.frame.cells[self.frame.found] = .{ .boolean = iterated };
                    }
                    self.cursor = body;
                    _ = try self.statementList(if (mode == .check) .check else .skip);
                    try c.expect("end");
                    try c.expect("loop");
                    try self.endLabel(name);
                    try c.expectSymbol(.semicolon);
                    return signal;
                }

                /// FOR record IN bound_cursor [(arguments)] LOOP: the cursor
                /// opens (42P03 when its portal is open already), the loop
                /// variable is a new record variable, and the cursor variable
                /// names the portal while the loop runs (NULL again after it
                /// when it was NULL before).
                noinline fn cursorLoop(self: *Self, mode: Mode, name: Name, head: Cursor, variable: usize) Error!Signal {
                    const c = &self.cursor;
                    self.cursor = head;
                    const record = try c.identifier();
                    try c.expect("in");
                    _ = try c.identifier();
                    if (mode == .run) self.current.kind = "FOR over cursor";
                    var actuals: CursorActuals = .{};
                    try self.cursorActuals(&actuals);
                    try c.expect("loop");
                    const body = c.*;
                    const spec = try self.cursorSpec(self.frame.cursor_decl[variable] - 1);
                    try self.checkActuals(&spec, &actuals, variable);
                    const saved = self.frame.variables.count;
                    defer self.frame.variables.count = saved;
                    var signal: Signal = .normal;
                    if (mode == .run) {
                        const was_null = self.frame.cells[variable] == .null_value;
                        const handle = try self.openBound(variable, &spec, &actuals, true);
                        defer {
                            self.host.routineCursorRelease(handle);
                            if (was_null) self.frame.cells[variable] = .null_value;
                        }
                        const index = try self.frame.declare(record.slice(), .record, -1);
                        const targets = [_]Target{.{ .index = index, .ty = .record, .typmod = -1 }};
                        var iterated = false;
                        while (true) {
                            try self.host.routineCheckpoint();
                            if (!try self.fetchInto(handle, &targets)) break;
                            iterated = true;
                            self.cursor = body;
                            if (loopOutcome(try self.statementList(.run), name)) |stop| {
                                signal = stop;
                                break;
                            }
                        }
                        self.frame.cells[self.frame.found] = .{ .boolean = iterated };
                    } else _ = try self.frame.declare(record.slice(), .record, -1);
                    self.cursor = body;
                    _ = try self.statementList(if (mode == .check) .check else .skip);
                    try c.expect("end");
                    try c.expect("loop");
                    try self.endLabel(name);
                    try c.expectSymbol(.semicolon);
                    return signal;
                }

                /// The next row of a loop's portal into its targets (false:
                /// no row left; the targets keep their values).
                noinline fn fetchInto(self: *Self, handle: PortalHandle, targets: []const Target) Error!bool {
                    var capture: Capture = .{};
                    const rows = try self.host.routineCursorNext(handle, &capture);
                    if (rows == 0) return false;
                    try self.assignRow(targets, &capture);
                    return true;
                }

                /// A fetched row into targets, as exec_move_row: a lone
                /// record variable takes the whole row (and its shape);
                /// otherwise columns go to the targets in order, missing
                /// ones NULL and extra ones ignored. No row: NULLs.
                fn assignRow(self: *Self, targets: []const Target, capture: *Capture) Error!void {
                    const lone = targets[0];
                    if (targets.len == 1 and lone.record == 0 and lone.field == null and lone.ty == .record) {
                        // A row value as the only column is the first field,
                        // as for SELECT INTO.
                        if (lone.typmod > 0 and capture.rows != 0) try self.ioRecordColumns(lone, capture);
                        const row = if (capture.rows == 0) V.Cell.null_value else try self.rowRecord(lone, capture);
                        if (lone.typmod <= 0) {
                            self.frame.cells[lone.index] = row;
                        } else try self.storeCast(lone, row, .record);
                        return;
                    }
                    for (targets, 0..) |place, index| {
                        const value: V.Cell = if (capture.rows == 0 or index >= capture.count) .null_value else capture.cells[index];
                        try self.storeCast(place, value, if (index < capture.count) capture.tys[index] else .unknown);
                    }
                }

                /// Runs `text` with `frame`'s variables and keeps its rows as
                /// a portal named `given` (null: a new "<unnamed portal N>");
                /// the portal's name is left in `name`.
                fn openQuery(self: *Self, frame: *Frame, text: []const u8, given: ?[]const u8, name: *V.Text, scroll: ?bool, pinned: bool) Error!PortalHandle {
                    try self.host.routineContextEnter(.{ .kind = .statement, .source = std.mem.trimEnd(u8, text, " \t\r\n") });
                    defer self.host.routineContextLeave();
                    return self.host.routineCursorOpen(frame, text, given, name, scroll, pinned) catch |err| {
                        // PostgreSQL finds a row of an altered type while
                        // the portal runs, outside the statement's context.
                        if (self.host.routineSession().report) |report| if (report.describes(err)) if (report.sqlstate()) |state| {
                            if (std.mem.eql(u8, state, "22P07")) return err;
                        };
                        self.host.routineContextCapture(err);
                        return err;
                    };
                }

                /// OPEN ... FOR EXECUTE / FOR ... IN EXECUTE: the command
                /// with its USING values as $1..$n (a frame of their own).
                noinline fn openDynamic(self: *Self, parts: *const Dynamic, given: ?[]const u8, name: *V.Text, scroll: ?bool, pinned: bool) Error!PortalHandle {
                    var frame: Frame = .{};
                    var string: V.Cell = .null_value;
                    try self.dynamicPrepare(parts, &frame, &string);
                    const text = string.text.slice();
                    var statements: Statements = .{ .source = text };
                    const span = (try statements.next()) orelse return error.Syntax;
                    if ((try statements.next()) != null) return error.Syntax;
                    return self.openQuery(&frame, text[span.start..span.end], given, name, scroll, pinned);
                }

                // ---- bound cursors ------------------------------------------

                const CursorArg = struct { name: Name = .{}, ty: types.Type = .unknown, typmod: i32 = -1, at: usize = 0 };

                /// A bound cursor's declaration: `[NO] SCROLL CURSOR [(name
                /// type, ...)] FOR | IS query ;`.
                const CursorSpec = struct {
                    scroll: ?bool = null,
                    args: [config.routine_args]CursorArg = undefined,
                    arg_count: usize = 0,
                    query: Span = .{},
                };

                fn cursorSpec(self: *Self, at: usize) Error!CursorSpec {
                    var c = try Cursor.init(self.source, at);
                    var spec: CursorSpec = .{};
                    try self.cursorSpecAt(&c, &spec);
                    return spec;
                }

                fn cursorSpecAt(self: *Self, c: *Cursor, spec: *CursorSpec) Error!void {
                    if (c.is("no")) {
                        try c.advance();
                        try c.expect("scroll");
                        spec.scroll = false;
                    } else if (try c.take("scroll")) spec.scroll = true;
                    try c.expect("cursor");
                    if (try c.takeSymbol(.lparen)) {
                        while (true) {
                            if (spec.arg_count == spec.args.len) return error.ColumnCapacity;
                            const arg_at = c.start();
                            const arg = try c.identifier();
                            const typed = try self.host.routineType(self.source, c.start());
                            c.* = try Cursor.init(self.source, typed.end);
                            spec.args[spec.arg_count] = .{ .name = arg, .ty = typed.spec.ty, .typmod = typed.spec.typmod, .at = arg_at };
                            spec.arg_count += 1;
                            if (!try c.takeSymbol(.comma)) break;
                        }
                        try c.expectSymbol(.rparen);
                    }
                    if (!try c.take("for")) try c.expect("is");
                    spec.query.start = c.start();
                    var depth: usize = 0;
                    while (!c.atEnd()) {
                        if (depth == 0 and c.symbol(.semicolon)) break;
                        if (c.symbol(.lparen)) depth += 1;
                        if (c.symbol(.rparen) and depth > 0) depth -= 1;
                        try c.advance();
                    }
                    if (c.atEnd()) return error.Syntax;
                    spec.query.end = c.start();
                    if (spec.query.end == spec.query.start) return error.Syntax;
                    try c.expectSymbol(.semicolon);
                }

                /// `name [NO] SCROLL CURSOR ...`: a refcursor variable that
                /// remembers where its declaration is (OPEN re-reads it).
                fn cursorDeclaration(self: *Self, name: Name, mode: Mode) Error!void {
                    const at = self.cursor.start();
                    var spec: CursorSpec = .{};
                    try self.cursorSpecAt(&self.cursor, &spec);
                    if (mode == .check) {
                        // The query sees the arguments as variables.
                        const saved = self.frame.variables.count;
                        defer self.frame.variables.count = saved;
                        // decl_cursor_arg's decl_varname: shadowed_variables.
                        for (spec.args[0..spec.arg_count]) |arg| try self.shadowCheck(arg.name.slice(), arg.at);
                        for (spec.args[0..spec.arg_count]) |arg| _ = try self.frame.declare(arg.name.slice(), arg.ty, arg.typmod);
                        try self.checkStatement(self.source[spec.query.start..spec.query.end]);
                    }
                    const index = try self.frame.declare(name.slice(), .refcursor, -1);
                    self.frame.cursor_decl[index] = @intCast(at + 1);
                }

                /// The actual arguments of OPEN c(...) / FOR r IN c(...):
                /// positional, or `name := value` / `name => value`.
                const CursorActuals = struct {
                    present: bool = false,
                    spans: [config.routine_args]Span = undefined,
                    names: [config.routine_args]Name = undefined,
                    /// Where each argument starts (its name when named), and
                    /// the `,` or `)` after it.
                    starts: [config.routine_args]usize = undefined,
                    ends: [config.routine_args]usize = undefined,
                    /// The `(`.
                    open_at: usize = 0,
                    count: usize = 0,
                };

                fn cursorActuals(self: *Self, out: *CursorActuals) Error!void {
                    const c = &self.cursor;
                    out.open_at = c.current.start;
                    if (!try c.takeSymbol(.lparen)) return;
                    out.present = true;
                    while (true) {
                        if (out.count == out.spans.len) return error.ColumnCapacity;
                        out.names[out.count] = .{};
                        out.starts[out.count] = c.current.start;
                        if (try namedAhead(c)) {
                            out.names[out.count] = try c.identifier();
                            // `:=` or `=>` (two adjacent symbols).
                            try c.advance();
                            try c.advance();
                        }
                        const span = try self.expression(.{ .comma = true, .semicolon = false, .rparen = true });
                        out.spans[out.count] = span;
                        out.ends[out.count] = c.current.start;
                        out.count += 1;
                        if (!try c.takeSymbol(.comma)) break;
                    }
                    try c.expectSymbol(.rparen);
                }

                /// 42601 as PostgreSQL's read_cursor_args: arguments for a
                /// cursor without them, none (or too few / many) for one
                /// with them, a name given twice or not an argument, each
                /// with its message and position.
                fn checkActuals(self: *Self, spec: *const CursorSpec, actuals: *const CursorActuals, variable: usize) Error!void {
                    const cursor_name = self.frame.variables.items[variable].name.slice();
                    var text: [256]u8 = undefined;
                    if (spec.arg_count == 0) {
                        if (actuals.present) return self.syntaxFailureAt(std.fmt.bufPrint(&text, "cursor \"{s}\" has no arguments", .{cursor_name}) catch "syntax error", actuals.open_at);
                        return;
                    }
                    if (!actuals.present) return self.syntaxFailureAt(std.fmt.bufPrint(&text, "cursor \"{s}\" has arguments", .{cursor_name}) catch "syntax error", actuals.open_at);
                    var seen: u64 = 0;
                    for (0..actuals.count) |index| {
                        const position = actualPosition(spec, actuals, index) catch
                            return self.syntaxFailureAt(std.fmt.bufPrint(&text, "cursor \"{s}\" has no argument named \"{s}\"", .{ cursor_name, actuals.names[index].slice() }) catch "syntax error", actuals.starts[index]);
                        if (position >= spec.arg_count or seen & (@as(u64, 1) << @intCast(position)) != 0) {
                            if (position >= spec.arg_count) return self.syntaxFailureAt(std.fmt.bufPrint(&text, "too many arguments for cursor \"{s}\"", .{cursor_name}) catch "syntax error", actuals.ends[index - 1]);
                            return self.syntaxFailureAt(std.fmt.bufPrint(&text, "value for parameter \"{s}\" of cursor \"{s}\" specified more than once", .{ spec.args[position].name.slice(), cursor_name }) catch "syntax error", actuals.starts[index]);
                        }
                        seen |= @as(u64, 1) << @intCast(position);
                        const last = index + 1 == actuals.count;
                        if (last and index + 1 != spec.arg_count) return self.syntaxFailureAt(std.fmt.bufPrint(&text, "not enough arguments for cursor \"{s}\"", .{cursor_name}) catch "syntax error", actuals.ends[index]);
                        if (!last and index + 1 == spec.arg_count) return self.syntaxFailureAt(std.fmt.bufPrint(&text, "too many arguments for cursor \"{s}\"", .{cursor_name}) catch "syntax error", actuals.ends[index]);
                    }
                }

                fn actualPosition(spec: *const CursorSpec, actuals: *const CursorActuals, index: usize) Error!usize {
                    const named = actuals.names[index];
                    if (named.len == 0) return index;
                    for (spec.args[0..spec.arg_count], 0..) |arg, position| {
                        if (types.same(arg.name.slice(), named.slice())) return position;
                    }
                    return error.Syntax;
                }

                /// Opens a bound cursor: its arguments are evaluated in the
                /// routine's scope, then the query runs seeing them as
                /// variables. The portal is the variable's value, or a new
                /// unnamed one that the variable then names.
                noinline fn openBound(self: *Self, variable: usize, spec: *const CursorSpec, actuals: *const CursorActuals, pinned: bool) Error!PortalHandle {
                    const saved = self.frame.variables.count;
                    defer self.frame.variables.count = saved;
                    var values: [config.routine_args]V.Cell = undefined;
                    var from: [config.routine_args]types.Type = undefined;
                    // read_cursor_args evaluates the arguments as one query,
                    // "SELECT a1 AS p1, a2 AS p2", in the cursor's parameter
                    // order: an error's context quotes all of it.
                    var joined: [512]u8 = undefined;
                    var joined_out: ruleutils.Out = .{ .buf = &joined };
                    var joined_ok = true;
                    for (spec.args[0..spec.arg_count], 0..) |arg, position| {
                        for (0..actuals.count) |index| {
                            if ((actualPosition(spec, actuals, index) catch continue) != position) continue;
                            const span = actuals.spans[index];
                            if (position != 0) joined_out.add(", ") catch {
                                joined_ok = false;
                            };
                            joined_out.add(std.mem.trim(u8, self.source[span.start..span.end], " \t\r\n")) catch {
                                joined_ok = false;
                            };
                            joined_out.add(" AS ") catch {
                                joined_ok = false;
                            };
                            joined_out.ident(arg.name.slice(), false) catch {
                                joined_ok = false;
                            };
                        }
                    }
                    for (0..actuals.count) |index| {
                        const position = try actualPosition(spec, actuals, index);
                        const span = actuals.spans[index];
                        self.noteExpression(span, false);
                        if (joined_ok) self.current.expr_text = joined_out.slice();
                        from[position] = .unknown;
                        values[position] = self.host.routineEvaluateTyped(self.frame, self.source, span.start, span.end, null, &from[position]) catch |err| {
                            self.current.expr_text = "";
                            return err;
                        };
                    }
                    self.current.expr_text = "";
                    for (spec.args[0..spec.arg_count], 0..) |arg, position| {
                        const index = try self.frame.declare(arg.name.slice(), arg.ty, arg.typmod);
                        try self.storeCast(.{ .index = index, .ty = arg.ty, .typmod = arg.typmod }, values[position], from[position]);
                    }
                    var given: ?[]const u8 = null;
                    const current = self.frame.cells[variable];
                    var given_text: V.Text = .{};
                    if (current == .text) {
                        given_text = current.text;
                        given = given_text.slice();
                    }
                    var portal: V.Text = .{};
                    const handle = try self.openQuery(self.frame, self.source[spec.query.start..spec.query.end], given, &portal, spec.scroll, pinned);
                    self.frame.cells[variable] = .{ .text = portal };
                    return handle;
                }

                /// The cursor variable a statement names (42601 unless it is
                /// a refcursor variable).
                fn cursorVariable(self: *Self) Error!usize {
                    const name = try self.cursor.identifier();
                    const index = self.frame.variables.find(name.slice()) orelse return error.Syntax;
                    if (self.frame.variables.items[index].ty != .refcursor) return error.TypeMismatch;
                    return index;
                }

                /// The portal a cursor variable names (22004 when NULL).
                fn portalName(self: *Self, variable: usize, out: *V.Text) Error!void {
                    const value = self.frame.cells[variable];
                    if (value != .text) return error.NullValueNotAllowed;
                    out.* = value.text;
                }

                /// OPEN bound_cursor [(arguments)]; OPEN unbound [[NO]
                /// SCROLL] FOR query | FOR EXECUTE command [USING values];
                noinline fn openStatement(self: *Self, mode: Mode) Error!Signal {
                    const c = &self.cursor;
                    try c.expect("open");
                    const variable = try self.cursorVariable();
                    const decl = self.frame.cursor_decl[variable];
                    if (decl != 0) {
                        var actuals: CursorActuals = .{};
                        try self.cursorActuals(&actuals);
                        try c.expectSymbol(.semicolon);
                        const spec = try self.cursorSpec(decl - 1);
                        try self.checkActuals(&spec, &actuals, variable);
                        if (mode == .check) for (actuals.spans[0..actuals.count]) |span| {
                            _ = try self.evaluate(span, .check, null);
                        };
                        if (mode == .run) _ = try self.openBound(variable, &spec, &actuals, false);
                        return .normal;
                    }
                    var scroll: ?bool = null;
                    if (c.is("no")) {
                        try c.advance();
                        try c.expect("scroll");
                        scroll = false;
                    } else if (try c.take("scroll")) scroll = true;
                    try c.expect("for");
                    if (try c.take("execute")) {
                        var parts: Dynamic = .{};
                        try self.dynamicClauses(mode, &parts, false, false);
                        if (mode != .run) return .normal;
                        var given_text: V.Text = .{};
                        const given = try self.givenPortal(variable, &given_text);
                        var portal: V.Text = .{};
                        _ = try self.openDynamic(&parts, given, &portal, scroll, false);
                        self.frame.cells[variable] = .{ .text = portal };
                        return .normal;
                    }
                    const begin = c.start();
                    var depth: usize = 0;
                    while (!c.atEnd()) {
                        if (depth == 0 and c.symbol(.semicolon)) break;
                        if (c.symbol(.lparen)) depth += 1;
                        if (c.symbol(.rparen) and depth > 0) depth -= 1;
                        try c.advance();
                    }
                    if (c.atEnd()) return error.Syntax;
                    const end = c.start();
                    if (end == begin) return error.Syntax;
                    try c.expectSymbol(.semicolon);
                    switch (mode) {
                        .check => try self.checkStatement(self.source[begin..end]),
                        .run => {
                            var given_text: V.Text = .{};
                            const given = try self.givenPortal(variable, &given_text);
                            var portal: V.Text = .{};
                            _ = try self.openQuery(self.frame, self.source[begin..end], given, &portal, scroll, false);
                            self.frame.cells[variable] = .{ .text = portal };
                        },
                        .skip => {},
                    }
                    return .normal;
                }

                /// The portal name an OPEN uses: the variable's value, else
                /// null (a new unnamed portal), which the variable then
                /// names (exec_check_assignable: 22005 for a CONSTANT).
                fn givenPortal(self: *Self, variable: usize, out: *V.Text) Error!?[]const u8 {
                    const value = self.frame.cells[variable];
                    if (value != .text and self.frame.constant[variable]) {
                        var text: [128]u8 = undefined;
                        const message = std.fmt.bufPrint(&text, "variable \"{s}\" is declared CONSTANT", .{self.frame.variables.items[variable].name.slice()}) catch "variable is declared CONSTANT";
                        return self.raiseFailure(error.ErrorInAssignment, "22005", message);
                    }
                    if (value != .text) return null;
                    out.* = value.text;
                    return out.slice();
                }

                /// FETCH [direction {FROM | IN}] cursor INTO targets; and
                /// MOVE [direction {FROM | IN}] cursor; FOUND and ROW_COUNT
                /// tell whether a row was fetched (moved over). A FETCH that
                /// could return several rows is 0A000.
                noinline fn fetchStatement(self: *Self, mode: Mode, move: bool) Error!Signal {
                    const c = &self.cursor;
                    try c.advance();
                    var direction: ast.FetchDirection = .forward;
                    var count_span: ?Span = null;
                    var count: i64 = 1;
                    var all = false;
                    var multiple = false;
                    if (try c.take("next")) {} else if (try c.take("prior")) {
                        direction = .backward;
                    } else if (try c.take("first")) {
                        direction = .absolute;
                    } else if (try c.take("last")) {
                        direction = .absolute;
                        count = -1;
                    } else if (try c.take("absolute")) {
                        direction = .absolute;
                        count_span = try self.expression(.{ .from_in = true, .semicolon = false });
                    } else if (try c.take("relative")) {
                        direction = .relative;
                        count_span = try self.expression(.{ .from_in = true, .semicolon = false });
                    } else if (c.is("forward") or c.is("backward")) {
                        if (c.is("backward")) direction = .backward;
                        try c.advance();
                        if (try c.take("all")) {
                            all = true;
                            multiple = true;
                        } else if (!c.is("from") and !c.is("in")) {
                            count_span = try self.expression(.{ .from_in = true, .semicolon = false });
                            multiple = true;
                        }
                    } else if (try c.take("all")) {
                        all = true;
                        multiple = true;
                    } else if (self.variableAt(c) == null) {
                        count_span = try self.expression(.{ .from_in = true, .semicolon = false });
                        multiple = true;
                    }
                    if (!try c.take("from")) _ = try c.take("in");
                    const variable = try self.cursorVariable();
                    var targets: LoopTargets = .{};
                    if (!move) {
                        try c.expect("into");
                        try self.loopTargets(mode, &targets);
                    }
                    try c.expectSymbol(.semicolon);
                    if (!move and multiple) return error.UnsupportedStatement;
                    if (mode == .check) {
                        if (count_span) |span| _ = try self.evaluate(span, .check, null);
                        return .normal;
                    }
                    if (mode != .run) return .normal;
                    if (count_span) |span| {
                        const column: V.Column = .{ .data_type = .integer };
                        const value = try self.evaluate(span, .run, &column);
                        if (value != .integer) return error.NullValueNotAllowed;
                        count = value.integer;
                    }
                    var portal: V.Text = .{};
                    try self.portalName(variable, &portal);
                    const rows = if (move)
                        try self.host.routineCursorFetch(portal.slice(), direction, count, all, null)
                    else
                        try self.fetchRow(portal.slice(), direction, count, targets.items[0..targets.count]);
                    self.frame.cells[self.frame.found] = .{ .boolean = rows != 0 };
                    self.frame.row_count = rows;
                    return .normal;
                }

                noinline fn fetchRow(self: *Self, portal: []const u8, direction: ast.FetchDirection, count: i64, targets: []const Target) Error!usize {
                    var capture: Capture = .{};
                    const rows = try self.host.routineCursorFetch(portal, direction, count, false, &capture);
                    try self.assignRow(targets, &capture);
                    return rows;
                }

                /// CLOSE cursor; (34000 when its portal is not open).
                noinline fn closeStatement(self: *Self, mode: Mode) Error!Signal {
                    const c = &self.cursor;
                    try c.expect("close");
                    const variable = try self.cursorVariable();
                    try c.expectSymbol(.semicolon);
                    if (mode != .run) return .normal;
                    var portal: V.Text = .{};
                    try self.portalName(variable, &portal);
                    try self.host.routineCursorClose(portal.slice());
                    return .normal;
                }

                /// FOREACH target [SLICE n] IN ARRAY expression LOOP: each
                /// element (SLICE 0) or each n-dimensional slice in storage
                /// order. A NULL array is 22004, a non-array 42804; a slice
                /// needs an array variable and n up to the dimensions
                /// (2202E); without one the variable must not be an array.
                noinline fn foreachStatement(self: *Self, mode: Mode, name: Name) Error!Signal {
                    const c = &self.cursor;
                    try c.expect("foreach");
                    const place = try self.target(mode);
                    // `FOREACH a, b IN ARRAY`: a row of variables, each
                    // element's fields moved into them (exec_move_row).
                    var row: [config.routine_args]Target = undefined;
                    row[0] = place;
                    var row_count: usize = 1;
                    while (try c.takeSymbol(.comma)) {
                        if (row_count == row.len) return error.ColumnCapacity;
                        row[row_count] = try self.target(mode);
                        row_count += 1;
                    }
                    var slice: usize = 0;
                    if (try c.take("slice")) {
                        if (c.current.kind != .integer) return error.Syntax;
                        const lexeme = c.lexeme();
                        slice = std.fmt.parseInt(usize, lexeme, 10) catch return error.Syntax;
                        try c.advance();
                    }
                    try c.expect("in");
                    try c.expect("array");
                    const span = try self.expression(.{ .loop = true, .semicolon = false });
                    try c.expect("loop");
                    const body = c.*;
                    var signal: Signal = .normal;
                    if (mode == .check) _ = try self.evaluate(span, .check, null);
                    if (mode == .run) {
                        var ty: types.Type = .unknown;
                        self.noteExpression(span, false);
                        const value = try self.host.routineEvaluateTyped(self.frame, self.source, span.start, span.end, null, &ty);
                        if (value == .null_value) return self.runFailure(error.NullValueNotAllowed, "22004", "FOREACH expression must not be null", .{});
                        const element = types.elementType(ty) orelse return error.TypeMismatch;
                        if (value != .array) return error.TypeMismatch;
                        // A long array's bytes stay the routine's while the
                        // body's statements run.
                        const owned = try self.ownLong(value);
                        const values_low = self.values_low;
                        defer self.values_low = values_low;
                        if (Io.spillRegion(self.host.routineSession())) |region| self.values_low = region.used;
                        const target_array = row_count == 1 and types.elementType(place.ty) != null;
                        const layout = V.Arrays.shape(owned.array.slice());
                        // exec_stmt_foreach_a's order: the slice, then the
                        // loop variable.
                        if (slice > layout.ndim) return self.runFailure(error.ArraySubscriptError, "2202E", "slice dimension ({d}) is out of the valid range 0..{d}", .{ slice, layout.ndim });
                        if (slice > 0 and !target_array) return self.runFailure(error.TypeMismatch, "42804", "FOREACH ... SLICE loop variable must be of an array type", .{});
                        if (slice == 0 and target_array) return self.runFailure(error.TypeMismatch, "42804", "FOREACH loop variable must not be of an array type", .{});
                        var reader = V.Arrays.Reader.init(owned.array.slice());
                        var iterated = false;
                        while (reader.index < reader.total) {
                            try self.host.routineCheckpoint();
                            if (row_count > 1) {
                                var cell: V.Cell = .null_value;
                                _ = reader.next(&cell);
                                try self.moveFields(row[0..row_count], cell);
                            } else try self.foreachAssign(place, &reader, &layout, slice, element, ty);
                            iterated = true;
                            self.cursor = body;
                            if (loopOutcome(try self.statementList(.run), name)) |stop| {
                                signal = stop;
                                break;
                            }
                        }
                        self.frame.cells[self.frame.found] = .{ .boolean = iterated };
                    }
                    self.cursor = body;
                    _ = try self.statementList(if (mode == .check) .check else .skip);
                    try c.expect("end");
                    try c.expect("loop");
                    try self.endLabel(name);
                    try c.expectSymbol(.semicolon);
                    return signal;
                }

                /// A composite value into a row of variables by position
                /// (exec_move_row_from_datum): missing fields give NULL,
                /// extra ones are ignored; NULL gives NULLs.
                noinline fn moveFields(self: *Self, places: []const Target, cell: V.Cell) Error!void {
                    if (cell != .null_value and cell != .record)
                        return self.runFailure(error.TypeMismatch, "42804", "cannot assign non-composite value to a row variable", .{});
                    if (cell == .null_value) {
                        for (places) |place| try self.store(place, .null_value, false);
                        return;
                    }
                    const current = try Io.currentValue(cell, self.host.routineSession());
                    var reader = V.Records.Reader.init(current.record.slice());
                    var field: V.Records.Field = .{};
                    for (places) |place| {
                        if (reader.next(&field)) {
                            try self.storeCast(place, field.cell, types.typeOfData(field.data_type));
                        } else try self.store(place, .null_value, false);
                    }
                }

                /// The next element (or slice: the last `slice` dimensions'
                /// elements as an array with lower bounds 1) into `place`.
                noinline fn foreachAssign(self: *Self, place: Target, reader: *V.Arrays.Reader, layout: *const array_module.Shape, slice: usize, element: types.Type, ty: types.Type) Error!void {
                    var cell: V.Cell = .null_value;
                    if (slice == 0) {
                        _ = reader.next(&cell);
                        return self.storeCast(place, cell, element);
                    }
                    var shape: array_module.Shape = .{ .element = layout.element, .ndim = slice };
                    for (0..slice) |dim| shape.dims[dim] = layout.dims[layout.ndim - slice + dim];
                    var out: V.Text = .{};
                    const session = self.host.routineSession();
                    var writer = try Io.arrayWriter(&out, &shape, session);
                    errdefer writer.discard();
                    for (0..shape.count()) |_| {
                        _ = reader.next(&cell);
                        try writer.append(&cell);
                    }
                    try Io.finishArray(&writer, session);
                    return self.storeCast(place, .{ .array = out }, ty);
                }

                fn integerLoop(self: *Self, mode: Mode, name: Name) Error!Signal {
                    const c = &self.cursor;
                    const variable = try c.identifier();
                    try c.expect("in");
                    const reverse = try c.take("reverse");
                    const low = try self.expression(.{ .dots = true, .semicolon = false });
                    const high = try self.expression(.{ .loop = true, .semicolon = false });
                    var step_span: ?Span = null;
                    var high_span = high;
                    // `a .. b BY c`: BY splits the upper bound.
                    if (findWord(self.source, high, "by")) |at| {
                        high_span = .{ .start = high.start, .end = at };
                        step_span = .{ .start = at + 2, .end = high.end };
                    }
                    try c.expect("loop");
                    const body = c.*;
                    const saved = self.frame.variables.count;
                    defer self.frame.variables.count = saved;
                    const index = try self.frame.declare(variable.slice(), .int4, -1);
                    var signal: Signal = .normal;
                    if (mode == .check) {
                        _ = try self.evaluate(low, .check, null);
                        _ = try self.evaluate(high_span, .check, null);
                        if (step_span) |span| _ = try self.evaluate(span, .check, null);
                    }
                    if (mode == .run) {
                        const int_column: V.Column = .{ .data_type = .integer32 };
                        self.frame.variables.count = saved;
                        const first = try self.evaluate(low, .run, &int_column);
                        const last = try self.evaluate(high_span, .run, &int_column);
                        const step_value: V.Cell = if (step_span) |span| try self.evaluate(span, .run, &int_column) else .{ .integer = 1 };
                        self.frame.variables.count = saved + 1;
                        if (first == .null_value) return error.NullValueNotAllowed;
                        if (last == .null_value) return error.NullValueNotAllowed;
                        if (step_value == .null_value) return error.NullValueNotAllowed;
                        if (step_value.integer <= 0) return error.InvalidParameterValue;
                        var current = first.integer;
                        var iterated = false;
                        while (if (reverse) current >= last.integer else current <= last.integer) {
                            try self.host.routineCheckpoint();
                            iterated = true;
                            self.frame.cells[index] = .{ .integer = current };
                            self.cursor = body;
                            const outcome = try self.statementList(.run);
                            var stop = false;
                            switch (outcome) {
                                .normal => {},
                                .next => |wanted| if (wanted.len != 0 and !types.same(wanted.slice(), name.slice())) {
                                    signal = outcome;
                                    stop = true;
                                },
                                .exit => |wanted| {
                                    if (wanted.len != 0 and !types.same(wanted.slice(), name.slice())) signal = outcome;
                                    stop = true;
                                },
                                .returned => {
                                    signal = outcome;
                                    stop = true;
                                },
                            }
                            if (stop) break;
                            const moved = if (reverse) @subWithOverflow(current, step_value.integer) else @addWithOverflow(current, step_value.integer);
                            if (moved[1] != 0 or moved[0] > 2147483647 or moved[0] < -2147483648) break;
                            current = moved[0];
                        }
                        self.frame.cells[self.frame.found] = .{ .boolean = iterated };
                    }
                    self.cursor = body;
                    _ = try self.statementList(if (mode == .check) .check else .skip);
                    try c.expect("end");
                    try c.expect("loop");
                    try self.endLabel(name);
                    try c.expectSymbol(.semicolon);
                    return signal;
                }

                /// The offset of a top-level word inside a span.
                fn findWord(source: []const u8, span: Span, comptime word: []const u8) ?usize {
                    var cursor = Cursor.init(source[0..span.end], span.start) catch return null;
                    var depth: usize = 0;
                    while (!cursor.atEnd()) {
                        if (cursor.symbol(.lparen)) depth += 1;
                        if (cursor.symbol(.rparen) and depth > 0) depth -= 1;
                        if (depth == 0 and cursor.is(word)) return cursor.start();
                        cursor.advance() catch return null;
                    }
                    return null;
                }

                /// Whether `span` has a top-level `name.*` (a select list's
                /// expansion: PERFORM runs it as a query, B11 wave 6).
                fn qualifiedStar(source: []const u8, span: Span) bool {
                    var cursor = Cursor.init(source[0..span.end], span.start) catch return false;
                    var depth: usize = 0;
                    var dot = false;
                    while (!cursor.atEnd()) {
                        if (cursor.symbol(.lparen)) depth += 1;
                        if (cursor.symbol(.rparen) and depth > 0) depth -= 1;
                        if (depth == 0 and dot and cursor.symbol(.star)) return true;
                        dot = cursor.symbol(.dot);
                        cursor.advance() catch return false;
                    }
                    return false;
                }

                fn exitStatement(self: *Self, mode: Mode) Error!Signal {
                    const c = &self.cursor;
                    const leave = c.is("exit");
                    try c.advance();
                    var name: Name = .{};
                    if ((c.current.kind == .word and !c.is("when")) or c.current.kind == .quoted_word) name = try c.anyIdentifier();
                    var condition: ?Span = null;
                    if (try c.take("when")) condition = try self.expression(.{});
                    try c.expectSymbol(.semicolon);
                    if (mode == .check) {
                        if (condition) |span| _ = try self.evaluate(span, .check, null);
                        return .normal;
                    }
                    if (mode != .run) return .normal;
                    if (condition) |span| if (!try self.boolean(span, .run)) return .normal;
                    return if (leave) .{ .exit = name } else .{ .next = name };
                }

                fn returnStatement(self: *Self, mode: Mode) Error!Signal {
                    const c = &self.cursor;
                    try c.expect("return");
                    if (c.is("next")) return self.returnNext(mode);
                    if (c.is("query")) return self.returnQuery(mode);
                    if (c.symbol(.semicolon)) {
                        const semicolon_at = c.current.start;
                        try c.advance();
                        // read_sql_expression's yyerror at the `;`.
                        if (self.purpose == .function and !self.voidResult()) return self.returnClauseFailure(error.Syntax, "missing expression at or near \";\"", semicolon_at);
                        if (self.purpose == .trigger) return error.Syntax;
                        if (mode == .run) self.returned = true;
                        return if (mode == .run) .returned else .normal;
                    }
                    // make_return_stmt: a parameter where none is allowed,
                    // at the token after RETURN.
                    if (self.purpose == .procedure) return self.returnClauseFailure(error.Syntax, "RETURN cannot have a parameter in a procedure", c.current.start);
                    if (self.purpose == .do_block or (self.purpose == .function and self.voidResult())) {
                        const message: []const u8 = if (self.retset) "RETURN cannot have a parameter in function returning set" else if (self.output_count != 0) "RETURN cannot have a parameter in function with OUT parameters" else "RETURN cannot have a parameter in function returning void";
                        return self.returnClauseFailure(error.TypeMismatch, message, c.current.start);
                    }
                    if (self.purpose == .trigger) {
                        // RETURN NEW / OLD / NULL.
                        var probe = c.*;
                        const row: u8 = if (c.is("new")) 1 else if (c.is("old")) 2 else if (probe.identifier()) |word| self.frame.variables.rowRecord(word.slice()) else |_| 0;
                        var after = c.*;
                        try after.advance();
                        const plain = after.symbol(.semicolon) and (row != 0 or c.is("null"));
                        if (!plain) {
                            // Any other row value (ROW(...)::type, a
                            // composite variable) becomes the trigger's row.
                            const span = try self.expression(.{});
                            try c.expectSymbol(.semicolon);
                            if (mode != .run) {
                                _ = try self.evaluate(span, mode, null);
                                return .normal;
                            }
                            self.record = try self.triggerRowResult(span);
                            self.returned = true;
                            return .returned;
                        }
                        var which: Record = if (row == 1) .new else if (row == 2) .old else .null_row;
                        // DELETE has no NEW: an assigned one (a row) only
                        // says the delete goes on.
                        if (which == .new and self.frame.new != null and self.frame.new == self.frame.new_spare) which = .old;
                        try c.advance();
                        try c.expectSymbol(.semicolon);
                        if (mode == .run) {
                            self.record = which;
                            self.returned = true;
                            return .returned;
                        }
                        return .normal;
                    }
                    const span = try self.expression(.{});
                    try c.expectSymbol(.semicolon);
                    if (mode != .run) {
                        _ = try self.evaluate(span, mode, null);
                        return .normal;
                    }
                    self.result = try self.resultValue(span, false);
                    self.returned = true;
                    return .returned;
                }

                /// A run-time error of a PL/pgSQL statement with its message.
                noinline fn runFailure(self: *Self, err: Error, comptime state: *const [5]u8, comptime pattern: []const u8, args: anytype) Error {
                    var diag: Diagnostics = .{ .active = true, .err = err, .state = state.* };
                    var text: [160]u8 = undefined;
                    setText(&diag.message, std.fmt.bufPrint(&text, pattern, args) catch pattern);
                    self.host.routineRaise(&diag);
                    return err;
                }

                /// A compile error (42601) without a position: the host adds
                /// "compilation of PL/pgSQL function ... near line N" for the
                /// body line of offset `at`.
                noinline fn compileFailure(self: *Self, message: []const u8, at: usize) Error {
                    var diag: Diagnostics = .{ .active = true, .err = error.Syntax, .state = "42601".* };
                    setText(&diag.message, message);
                    self.host.routineRaise(&diag);
                    self.compile_line = 1 + std.mem.count(u8, self.source[0..@min(at, self.source.len)], "\n");
                    return error.Syntax;
                }

                /// A compile error (42601) at body offset `at` (pl_gram.y's
                /// parser_errposition).
                /// A SQL statement's syntax (CREATE FUNCTION / DO); a text
                /// inside the body being created keeps its errors' positions
                /// in the CREATE statement.
                fn checkStatement(self: *Self, text: []const u8) Error!void {
                    const base = @intFromPtr(self.source.ptr);
                    const at = @intFromPtr(text.ptr);
                    const inside = self.body_at != 0 and at >= base and at + text.len <= base + self.source.len;
                    return self.host.routineCheckStatementAt(text, if (inside) self.body_at - 1 + (at - base) else null);
                }

                noinline fn syntaxFailureAt(self: *Self, message: []const u8, at: usize) Error {
                    var diag: Diagnostics = .{ .active = true, .err = error.Syntax, .state = "42601".* };
                    setText(&diag.message, message);
                    self.host.routineRaiseAt(&diag, if (self.body_at != 0) self.body_at - 1 + at else null);
                    return error.Syntax;
                }

                /// A RETURN statement's compile error (pl_gram.y) at body
                /// offset `at`: 42601 or 42804, the set-returning one with
                /// its hint.
                noinline fn returnClauseFailure(self: *Self, err: Error, message: []const u8, at: usize) Error {
                    var diag: Diagnostics = .{ .active = true, .err = err, .state = if (err == error.Syntax) "42601".* else "42804".* };
                    setText(&diag.message, message);
                    if (err == error.TypeMismatch and self.retset) setText(&diag.hint, "Use RETURN NEXT or RETURN QUERY.");
                    self.host.routineRaiseAt(&diag, if (self.body_at != 0) self.body_at - 1 + at else null);
                    return err;
                }

                /// Whether the block at the cursor (after BEGIN) has an
                /// EXCEPTION clause: its statements are scanned, not run.
                fn hasHandlers(self: *Self) Error!bool {
                    const saved = self.cursor;
                    defer self.cursor = saved;
                    _ = try self.statementList(.skip);
                    return self.cursor.is("exception");
                }

                /// COMMIT / ROLLBACK [AND [NO] CHAIN] in a procedure or DO
                /// block: the host decides (2D000 where PostgreSQL forbids
                /// it; else the transaction ends and the next one begins,
                /// B11 wave 5 proc-tx). Variables keep their values.
                noinline fn transactionStatement(self: *Self, mode: Mode) Error!Signal {
                    const c = &self.cursor;
                    const commit = c.is("commit");
                    try c.advance();
                    _ = try c.take("transaction") or try c.take("work");
                    var chain = false;
                    if (try c.take("and")) {
                        chain = !try c.take("no");
                        try c.expect("chain");
                    }
                    try c.expectSymbol(.semicolon);
                    if (mode != .run) return .normal;
                    if (self.purpose != .procedure and self.purpose != .do_block) return error.InvalidTransactionTermination;
                    try self.host.routineTransaction(self.frame, self.atomic_depth != 0, commit, chain);
                    return .normal;
                }

                /// RETURN NEXT [expression]: one more row of a set-returning
                /// function (42804 outside one, or with an expression beside
                /// OUT parameters; 42601 without one and without them).
                noinline fn returnNext(self: *Self, mode: Mode) Error!Signal {
                    const c = &self.cursor;
                    try c.expect("next");
                    if (self.purpose != .function or !self.retset) return error.TypeMismatch;
                    var row: [config.routine_args]V.Cell = undefined;
                    if (c.symbol(.semicolon)) {
                        try c.advance();
                        if (self.output_count == 0) return error.Syntax;
                        if (mode != .run) return .normal;
                        for (self.outputs[0..self.output_count], 0..) |variable, column| row[column] = self.frame.cells[variable];
                    } else {
                        if (self.output_count != 0) return error.TypeMismatch;
                        const span = try self.expression(.{});
                        try c.expectSymbol(.semicolon);
                        if (mode != .run) {
                            _ = try self.evaluate(span, mode, null);
                            return .normal;
                        }
                        row[0] = try self.resultValue(span, true);
                    }
                    const sink = self.rows orelse return error.UnsupportedStatement;
                    try sink.call(sink.ptr, &row);
                    return .normal;
                }

                /// RETURN QUERY runs a query inside the running statement as a
                /// nested statement and adds its rows (B11 wave 4).
                noinline fn returnQuery(self: *Self, mode: Mode) Error!Signal {
                    const c = &self.cursor;
                    try c.expect("query");
                    if (self.purpose != .function or !self.retset) return error.TypeMismatch;
                    if (c.is("execute")) return self.returnQueryExecute(mode);
                    const begin = c.start();
                    var depth: usize = 0;
                    while (!c.atEnd()) {
                        if (c.symbol(.lparen)) depth += 1;
                        if (c.symbol(.rparen) and depth > 0) depth -= 1;
                        if (depth == 0 and c.symbol(.semicolon)) break;
                        try c.advance();
                    }
                    if (c.atEnd()) return error.Syntax;
                    const end = c.start();
                    try c.expectSymbol(.semicolon);
                    switch (mode) {
                        .check => try self.checkStatement(self.source[begin..end]),
                        .run => {
                            // The query runs as a nested statement (B11
                            // wave 4); its rows become rows of the function.
                            const sink = self.rows orelse return error.UnsupportedStatement;
                            var columns: [config.routine_args]V.Column = undefined;
                            var count: usize = 1;
                            if (self.output_count != 0) {
                                count = self.output_count;
                                for (self.outputs[0..count], 0..) |variable, column| {
                                    const item = &self.frame.variables.items[variable];
                                    columns[column] = columnOf(item.ty, item.typmod);
                                    columns[column].domain = item.domain;
                                }
                            } else columns[0] = self.return_column;
                            try self.host.routineContextEnter(.{ .kind = .statement, .source = self.source[begin..end] });
                            defer self.host.routineContextLeave();
                            const rows = self.host.routineReturnQuery(self.frame, self.source[begin..end], sink, columns[0..count]) catch |err| {
                                self.host.routineContextCapture(err);
                                return err;
                            };
                            self.frame.row_count = rows;
                            self.frame.cells[self.frame.found] = .{ .boolean = rows != 0 };
                        },
                        .skip => {},
                    }
                    return .normal;
                }

                noinline fn raiseStatement(self: *Self, mode: Mode) Error!Signal {
                    const c = &self.cursor;
                    try c.expect("raise");
                    if (c.symbol(.semicolon)) {
                        try c.advance();
                        if (mode == .run) {
                            // Re-raise: the caught error keeps its description.
                            const err = self.handling orelse return self.raiseFailure(stateError("0Z002"), "0Z002", "RAISE without parameters cannot be used outside an exception handler");
                            if (self.diag) |diag| {
                                self.host.routineRaise(diag);
                                self.host.routineContextRethrow(err, diag);
                            }
                            return err;
                        }
                        return .normal;
                    }
                    var level: ?messages.Level = null;
                    inline for (.{ "debug", "log", "info", "notice", "warning" }) |name| {
                        if (c.is(name)) level = @field(messages.Level, name);
                    }
                    const exception = level == null;
                    if (!exception or c.is("exception")) try c.advance();
                    // A raised error's description, or the notice sent to
                    // the session (messages lane, B11 wave 6).
                    const describe = mode == .run;
                    var has_errcode = false;
                    var diag: Diagnostics = .{ .active = true };
                    var raised: Error = error.RaiseException;
                    var has_message = false;
                    var format_given = false;
                    var condition_text: ?[]const u8 = null;
                    if (c.current.kind == .string) {
                        // standard_conforming_strings off: the format
                        // '...' reads backslash escapes (plpgsql's scanner
                        // is the core one; round 14).
                        if (self.host.routineSession().nonstandard_strings and c.current.form == .standard) {
                            c.tokens.position = c.start();
                            c.tokens.standard_strings = false;
                            defer c.tokens.standard_strings = true;
                            try c.advance();
                        }
                        var buffer: [config.text_bytes]u8 = undefined;
                        const len = try c.string(&buffer);
                        var placeholders: usize = 0;
                        var at: usize = 0;
                        while (at < len) : (at += 1) {
                            if (buffer[at] != '%') continue;
                            if (at + 1 < len and buffer[at + 1] == '%') {
                                at += 1;
                                continue;
                            }
                            placeholders += 1;
                        }
                        var given: usize = 0;
                        var spans: [config.routine_args]Span = undefined;
                        while (try c.takeSymbol(.comma)) {
                            const span = try self.expression(.{ .comma = true, .using = true });
                            if (given < spans.len) spans[given] = span;
                            given += 1;
                        }
                        // check_raise_parameters (42601).
                        if (given != placeholders) return self.compileFailure(if (given > placeholders) "too many parameters specified for RAISE" else "too few parameters specified for RAISE", c.current.start);
                        if (given > spans.len) return error.ColumnCapacity;
                        has_message = true;
                        format_given = true;
                        if (describe) {
                            // A notice's text may pass a value's inline
                            // bytes (PG_CONTEXT of nested calls): format
                            // keeps it in the session's value region.
                            try self.format(buffer[0..len], spans[0..given], &diag.message, level != null);
                        } else for (spans[0..given]) |span| {
                            _ = try self.evaluate(span, mode, null);
                        }
                    } else if (try c.take("sqlstate")) {
                        var buffer: [8]u8 = undefined;
                        const len = try c.string(&buffer);
                        if (len != 5 or !validState(buffer[0..5])) return error.Syntax;
                        raised = stateError(buffer[0..5]);
                        diag.state = buffer[0..5].*;
                        has_errcode = true;
                        setText(&diag.message, buffer[0..5]);
                        has_message = true;
                    } else if (c.current.kind == .word and !c.is("using")) {
                        const condition = try c.identifier();
                        const found = conditionIndex(condition.slice()) orelse return error.UndefinedObject;
                        raised = conditions[found].err;
                        condition_text = conditions[found].name;
                        diag.state = conditions[found].state[0..5].*;
                        has_errcode = true;
                    }
                    // exec_stmt_raise: each option once, the format string
                    // counting as MESSAGE and the condition as ERRCODE.
                    var seen_message = format_given;
                    var seen_errcode = has_errcode;
                    var seen_fields: u8 = 0;
                    if (try c.take("using")) while (true) {
                        const option = try c.anyIdentifier();
                        if (!try c.takeSymbol(.eq)) {
                            if (!try self.assignOperator()) return error.Syntax;
                        }
                        const span = try self.expression(.{ .comma = true });
                        const o = option.slice();
                        if (types.same(o, "errcode")) {
                            // A condition name or SQLSTATE, evaluated when
                            // the RAISE runs (B11 wave 6: any five-character
                            // code; an unknown name is 42704 then).
                            if (describe) {
                                const text_column: V.Column = .{ .data_type = .text };
                                const value = try self.evaluate(span, mode, &text_column);
                                if (value != .text) return error.NullValueNotAllowed;
                                const code = value.text.slice();
                                if (code.len == 5 and validState(code)) {
                                    raised = stateError(code);
                                    diag.state = code[0..5].*;
                                } else {
                                    const found = conditionIndex(code) orelse return error.UndefinedObject;
                                    raised = conditions[found].err;
                                    diag.state = conditions[found].state[0..5].*;
                                }
                            } else _ = try self.evaluate(span, mode, null);
                            if (describe and seen_errcode) return self.raiseFailure(error.Syntax, "42601", "RAISE option already specified: ERRCODE");
                            seen_errcode = true;
                            has_errcode = true;
                        } else {
                            const field: ?*V.Text = if (types.same(o, "message")) &diag.message else if (types.same(o, "detail")) &diag.detail else if (types.same(o, "hint")) &diag.hint else if (types.same(o, "column")) &diag.column else if (types.same(o, "constraint")) &diag.constraint else if (types.same(o, "datatype")) &diag.datatype else if (types.same(o, "table")) &diag.table else if (types.same(o, "schema")) &diag.schema else null;
                            const out = field orelse return error.UnsupportedStatement;
                            if (describe) {
                                const text_column: V.Column = .{ .data_type = .text };
                                const value = try self.evaluate(span, mode, &text_column);
                                // A NULL option is 22004 in PostgreSQL.
                                if (value != .text) return error.NullValueNotAllowed;
                                // An option given twice (MESSAGE beside a
                                // format string too) is 42601 when it runs.
                                const names = [_][]const u8{ "detail", "hint", "column", "constraint", "datatype", "table", "schema" };
                                const labels = [_][]const u8{ "DETAIL", "HINT", "COLUMN", "CONSTRAINT", "DATATYPE", "TABLE", "SCHEMA" };
                                if (types.same(o, "message")) {
                                    if (seen_message) return self.raiseFailure(error.Syntax, "42601", "RAISE option already specified: MESSAGE");
                                    seen_message = true;
                                } else for (names, labels, 0..) |name, option_label, bit| if (types.same(o, name)) {
                                    if (seen_fields & (@as(u8, 1) << @intCast(bit)) != 0) {
                                        var text: [64]u8 = undefined;
                                        const message = std.fmt.bufPrint(&text, "RAISE option already specified: {s}", .{option_label}) catch unreachable;
                                        return self.raiseFailure(error.Syntax, "42601", message);
                                    }
                                    seen_fields |= @as(u8, 1) << @intCast(bit);
                                };
                                out.* = value.text;
                            } else _ = try self.evaluate(span, mode, null);
                            if (types.same(o, "message")) has_message = true;
                        }
                        if (!try c.takeSymbol(.comma)) break;
                    };
                    try c.expectSymbol(.semicolon);
                    if (describe) {
                        diag.err = raised;
                        // Without a message: the condition name, else the SQLSTATE.
                        if (!has_message) {
                            if (condition_text) |name| setText(&diag.message, name) else if (raised == error.RaiseException and types.same(&diag.state, "P0001")) setText(&diag.message, "raise_exception") else setText(&diag.message, &diag.state);
                        }
                        if (level) |notice_level| {
                            // RAISE NOTICE ... is sent to the session (filtered
                            // by client_min_messages there) and execution
                            // continues; its SQLSTATE is 00000 (01000 for a
                            // WARNING) unless one is given.
                            self.host.routineNotice(notice_level, &diag, has_errcode);
                            return .normal;
                        }
                        self.host.routineRaise(&diag);
                        return raised;
                    }
                    return .normal;
                }

                /// RAISE's message: each `%` takes the next argument's text
                /// (`<NULL>` for NULL), `%%` is a literal `%`.
                /// A notice's text is cut where it does not fit (`cut`): a
                /// diagnostic never fails the statement.
                fn format(self: *Self, pattern: []const u8, spans: []const Span, out: *V.Text, cut: bool) Error!void {
                    out.* = .{};
                    // A message past a cell's inline bytes is built here and
                    // kept in the session's value region (exec_stmt_raise's
                    // message has no length limit).
                    var wide: [@max(config.text_bytes, 2048)]u8 = undefined;
                    var used: usize = 0;
                    var next: usize = 0;
                    var at: usize = 0;
                    while (at < pattern.len) : (at += 1) {
                        var piece: []const u8 = pattern[at .. at + 1];
                        var value: V.Cell = .null_value;
                        if (pattern[at] == '%') {
                            if (at + 1 < pattern.len and pattern[at + 1] == '%') {
                                at += 1;
                            } else {
                                // exec_stmt_raise prints each argument with its
                                // type's output function (a boolean is t / f,
                                // not the text cast's true / false).
                                self.noteExpression(spans[next], false);
                                var from: types.Type = .unknown;
                                const raw = try self.host.routineEvaluateOutput(self.frame, self.source, spans[next].start, spans[next].end, &from);
                                next += 1;
                                if (raw == .boolean) {
                                    piece = if (raw.boolean) "t" else "f";
                                } else if (raw == .bpchar) {
                                    // bpcharout keeps the padding the text cast drops.
                                    value = raw;
                                    piece = value.bpchar.slice();
                                } else {
                                    value = if (raw == .null_value) raw else try self.castValue(raw, from, .text, -1);
                                    piece = if (value == .text) value.text.slice() else "<NULL>";
                                }
                            }
                        }
                        if (piece.len > wide.len - used) {
                            if (!cut) return error.TextCapacity;
                            piece = piece[0..messages.utf8Prefix(piece, wide.len - used)];
                        }
                        @memcpy(wide[used..][0..piece.len], piece);
                        used += piece.len;
                    }
                    if (used > out.bytes.len) {
                        if (Io.textIn(wide[0..used], self.host.routineSession())) |long| {
                            out.* = long;
                            return;
                        } else |err| {
                            if (!cut) return err;
                            used = messages.utf8Prefix(wide[0..used], out.bytes.len);
                        }
                    }
                    @memcpy(out.bytes[0..used], wide[0..used]);
                    out.len = used;
                }

                fn conditionIndex(name: []const u8) ?usize {
                    for (conditions, 0..) |entry, index| if (types.same(entry.name, name)) return index;
                    return null;
                }

                fn stateIndex(state: []const u8) ?usize {
                    for (conditions, 0..) |entry, index| if (types.same(entry.state, state)) return index;
                    return null;
                }

                fn performStatement(self: *Self, mode: Mode) Error!Signal {
                    const c = &self.cursor;
                    try c.expect("perform");
                    const begin = c.start();
                    const span = try self.expression(.{});
                    try c.expectSymbol(.semicolon);
                    // PERFORM runs `SELECT query` and discards it.
                    var buffer: [config.routine_bytes + 8]u8 = undefined;
                    const text = self.source[begin..span.end];
                    if (text.len + 7 > buffer.len) return error.TextCapacity;
                    @memcpy(buffer[0..7], "SELECT ");
                    @memcpy(buffer[7..][0..text.len], text);
                    if (findWord(self.source, span, "from") != null or findWord(self.source, span, "where") != null or qualifiedStar(self.source, span)) {
                        if (mode == .skip) return .normal;
                        if (mode == .check) {
                            try self.checkStatement(buffer[0 .. 7 + text.len]);
                            return .normal;
                        }
                        return self.performQuery(buffer[0 .. 7 + text.len]);
                    }
                    if (mode == .run) {
                        try self.host.routineContextEnter(.{ .kind = .statement, .source = buffer[0 .. 7 + text.len] });
                        defer self.host.routineContextLeave();
                        _ = self.evaluate(span, mode, null) catch |err| {
                            self.host.routineContextCapture(err);
                            return err;
                        };
                    } else _ = try self.evaluate(span, mode, null);
                    if (mode == .run) {
                        self.frame.cells[self.frame.found] = .{ .boolean = true };
                        self.frame.row_count = 1;
                    }
                    return .normal;
                }

                fn assertStatement(self: *Self, mode: Mode) Error!Signal {
                    const c = &self.cursor;
                    try c.expect("assert");
                    const condition = try self.expression(.{ .comma = true });
                    var message: ?Span = null;
                    if (try c.takeSymbol(.comma)) message = try self.expression(.{});
                    try c.expectSymbol(.semicolon);
                    if (mode == .check) {
                        _ = try self.evaluate(condition, .check, null);
                        if (message) |span| _ = try self.evaluate(span, .check, null);
                        return .normal;
                    }
                    if (mode != .run) return .normal;
                    // plpgsql.check_asserts = off skips the test (B11 wave 6).
                    if (!self.host.routineCheckAsserts()) return .normal;
                    // NULL or false: assert_failure (P0004), with the message
                    // (its text) or PostgreSQL's "assertion failed".
                    if (try self.boolean(condition, .run)) return .normal;
                    return self.assertFailed(message);
                }

                /// STRICT INTO with no row (P0002) or several (P0003): the
                /// statement form adds exec_stmt_execsql's HINT, EXECUTE none.
                /// A RAISE statement's own run-time error (exec_stmt_raise).
                noinline fn raiseFailure(self: *Self, err: Error, state: *const [5]u8, message: []const u8) Error {
                    var diag: Diagnostics = .{ .active = true, .err = err, .state = state.* };
                    setText(&diag.message, message);
                    self.host.routineRaise(&diag);
                    return err;
                }

                noinline fn strictFailure(self: *Self, err: Error, hint: bool, params: StrictParams) Error {
                    var diag: Diagnostics = .{ .active = true, .err = err, .state = if (err == error.NoDataFound) "P0002".* else "P0003".* };
                    setText(&diag.message, if (err == error.NoDataFound) "query returned no rows" else "query returned more than one row");
                    if (hint) setText(&diag.hint, "Make sure the query returns a single row, or use LIMIT 1.");
                    if (self.print_strict orelse self.host.routinePrintStrictParams()) try self.strictDetail(params, &diag.detail);
                    self.host.routineRaise(&diag);
                    return err;
                }

                /// shadowed_variables (compile time): a declaration whose
                /// name an outer block or a parameter already declares is
                /// 42712 under extra_errors, else a WARNING.
                fn shadowCheck(self: *Self, name: []const u8, name_at: usize) Error!void {
                    const errors = self.host.routineExtraChecks(true);
                    const warnings = self.host.routineExtraChecks(false);
                    if ((errors | warnings) & extra_shadowed_variables == 0) return;
                    const variables = &self.frame.variables;
                    var shadows = false;
                    for (variables.items[0..variables.count]) |*item| {
                        if (types.same(item.name.slice(), name)) shadows = true;
                    }
                    if (!shadows) return;
                    var diag: Diagnostics = .{ .active = true, .err = error.DuplicateAlias, .state = "42712".* };
                    var writer: std.Io.Writer = .fixed(&diag.message.bytes);
                    writer.print("variable \"{s}\" shadows a previously defined variable", .{name}) catch {};
                    diag.message.len = writer.end;
                    const at: ?usize = if (self.body_at != 0) self.body_at - 1 + name_at else null;
                    if (errors & extra_shadowed_variables != 0) {
                        self.host.routineRaiseAt(&diag, at);
                        return error.DuplicateAlias;
                    }
                    self.host.routineNoticeAt(.warning, &diag, at);
                }

                /// strict_multi_assignment: an error (42804) under
                /// extra_errors, else a WARNING.
                fn multiAssignment(self: *Self, errors: u8) Error!void {
                    const fatal = errors & extra_strict_multi_assignment != 0;
                    var diag: Diagnostics = .{ .active = true, .err = error.TypeMismatch, .state = "42804".* };
                    setText(&diag.message, "number of source and target fields in assignment does not match");
                    setText(&diag.detail, if (fatal) "strict_multi_assignment check of extra_errors is active." else "strict_multi_assignment check of extra_warnings is active.");
                    setText(&diag.hint, "Make sure the query returns the exact list of columns.");
                    if (fatal) {
                        self.host.routineRaise(&diag);
                        return error.TypeMismatch;
                    }
                    self.host.routineNotice(.warning, &diag, true);
                }

                /// The parameters a STRICT failure's DETAIL lists: the
                /// variables a static statement reads (the text outside
                /// INTO), or the USING values of an EXECUTE.
                const StrictParams = union(enum) {
                    static: struct { begin: usize, end: usize, into_start: usize, into_end: usize },
                    dynamic: struct { frame: *Frame, count: usize },
                };

                /// The compiler options before the body (pl_comp.c's
                /// `#option`): `#print_strict_params on|off` is kept,
                /// `#variable_conflict ...` and `#option dump` are accepted.
                /// The offset after them.
                fn compileOptions(self: *Self) usize {
                    const text = self.source;
                    var at: usize = 0;
                    while (true) {
                        while (at < text.len and std.ascii.isWhitespace(text[at])) at += 1;
                        if (at + 1 < text.len and text[at] == '-' and text[at + 1] == '-') {
                            while (at < text.len and text[at] != '\n') at += 1;
                            continue;
                        }
                        if (at >= text.len or text[at] != '#') return at;
                        const word_at = at + 1;
                        var end = word_at;
                        while (end < text.len and (types.letter(text[end]) or text[end] == '_')) end += 1;
                        const word = text[word_at..end];
                        at = end;
                        while (at < text.len and (text[at] == ' ' or text[at] == '\t')) at += 1;
                        var value_end = at;
                        while (value_end < text.len and (types.letter(text[value_end]) or text[value_end] == '_')) value_end += 1;
                        const value = text[at..value_end];
                        if (types.same(word, "print_strict_params")) {
                            if (types.same(value, "on")) self.print_strict = true else if (types.same(value, "off")) self.print_strict = false else return word_at - 1;
                        } else if (types.same(word, "variable_conflict")) {
                            // error (the default), use_variable or use_column.
                            const variables = &self.frame.variables;
                            if (types.same(value, "error")) {
                                variables.conflict_error = true;
                                variables.conflict_variable = false;
                            } else if (types.same(value, "use_variable")) {
                                variables.conflict_error = false;
                                variables.conflict_variable = true;
                            } else if (types.same(value, "use_column")) {
                                variables.conflict_error = false;
                                variables.conflict_variable = false;
                            } else return word_at - 1;
                        } else if (!types.same(word, "option")) return word_at - 1;
                        at = value_end;
                    }
                }

                /// exec_get_query_params / format_preparedparamsdata_err:
                /// `parameters: name = 'value', ...` (quotes doubled, NULL
                /// bare), in declaration order.
                fn strictDetail(self: *Self, params: StrictParams, out: *V.Text) Error!void {
                    var writer: std.Io.Writer = .fixed(&out.bytes);
                    const text_column: V.Column = .{ .data_type = .text };
                    var listed: usize = 0;
                    switch (params) {
                        .static => |s| {
                            const variables = &self.frame.variables;
                            for (0..variables.count) |index| {
                                const name = variables.items[index].name.slice();
                                // An inner declaration hides an outer one.
                                var hidden = false;
                                for (index + 1..variables.count) |later| {
                                    if (types.same(variables.items[later].name.slice(), name)) hidden = true;
                                }
                                if (hidden or name.len == 0) continue;
                                const span = identifierIn(self.source, s.begin, s.into_start, name) orelse identifierIn(self.source, s.into_end, s.end, name) orelse continue;
                                const cell = try self.host.routineEvaluate(self.frame, self.source, span.start, span.end, &text_column);
                                writeParam(&writer, listed, name, cell);
                                listed += 1;
                            }
                        },
                        .dynamic => |d| {
                            for (0..d.count) |index| {
                                var name_bytes: [8]u8 = undefined;
                                const name = std.fmt.bufPrint(&name_bytes, "${d}", .{index + 1}) catch unreachable;
                                const cell = try self.host.routineEvaluate(d.frame, name, 0, name.len, &text_column);
                                writeParam(&writer, listed, name, cell);
                                listed += 1;
                            }
                        },
                    }
                    out.len = if (listed == 0) 0 else writer.end;
                }

                fn writeParam(writer: *std.Io.Writer, listed: usize, name: []const u8, cell: V.Cell) void {
                    writer.writeAll(if (listed == 0) "parameters: " else ", ") catch return;
                    writer.print("{s} = ", .{name}) catch return;
                    if (cell != .text) {
                        writer.writeAll("NULL") catch return;
                        return;
                    }
                    writer.writeByte('\'') catch return;
                    for (cell.text.slice()) |byte| {
                        if (byte == '\'') writer.writeByte('\'') catch return;
                        writer.writeByte(byte) catch return;
                    }
                    writer.writeByte('\'') catch return;
                }

                /// The first unqualified identifier `name` in source[start..end]
                /// outside literals, quoted names and comments.
                fn identifierIn(source: []const u8, start: usize, end: usize, name: []const u8) ?Span {
                    var at = start;
                    while (at < end) {
                        const byte = source[at];
                        if (byte == '\'' or byte == '"') {
                            at += 1;
                            while (at < end and source[at] != byte) at += 1;
                            at += 1;
                        } else if (byte == '-' and at + 1 < end and source[at + 1] == '-') {
                            while (at < end and source[at] != '\n') at += 1;
                        } else if (byte == '/' and at + 1 < end and source[at + 1] == '*') {
                            at += 2;
                            while (at + 1 < end and !(source[at] == '*' and source[at + 1] == '/')) at += 1;
                            at += 2;
                        } else if (byte == '$' and at + 1 < end and !types.digit(source[at + 1])) {
                            // A dollar quote: $tag$ ... $tag$.
                            var tag_end = at + 1;
                            while (tag_end < end and source[tag_end] != '$') tag_end += 1;
                            const tag = source[at..@min(tag_end + 1, end)];
                            at = tag_end + 1;
                            while (at < end and !std.mem.startsWith(u8, source[at..end], tag)) at += 1;
                            at += tag.len;
                        } else if (types.letter(byte) or byte == '_') {
                            var word_end = at;
                            while (word_end < end and (types.letter(source[word_end]) or types.digit(source[word_end]) or source[word_end] == '_' or source[word_end] == '$')) word_end += 1;
                            const qualified = at > 0 and source[at - 1] == '.';
                            if (!qualified and types.same(source[at..word_end], name)) return .{ .start = at, .end = word_end };
                            at = word_end;
                        } else at += 1;
                    }
                    return null;
                }

                noinline fn assertFailed(self: *Self, message: ?Span) Error {
                    var diag: Diagnostics = .{ .active = true, .err = error.AssertFailure, .state = "P0004".* };
                    setText(&diag.message, "assertion failed");
                    if (message) |span| {
                        const text_column: V.Column = .{ .data_type = .text };
                        const text = try self.evaluate(span, .run, &text_column);
                        if (text == .text) diag.message = text.text;
                    }
                    self.host.routineRaise(&diag);
                    return error.AssertFailure;
                }

                /// GET [CURRENT] DIAGNOSTICS (ROW_COUNT) and GET STACKED
                /// DIAGNOSTICS inside a handler (the caught error's SQLSTATE,
                /// message, detail, hint and RAISE USING names; 0Z002 outside
                /// a handler). PG_CONTEXT renders the routine context now,
                /// PG_EXCEPTION_CONTEXT the one the caught error had and
                /// PG_ROUTINE_OID is the routine's OID (0 in DO; B11 wave 5).
                fn diagnosticsStatement(self: *Self, mode: Mode) Error!Signal {
                    const c = &self.cursor;
                    try c.expect("get");
                    const stacked = try c.take("stacked");
                    if (!stacked) _ = try c.take("current");
                    try c.expect("diagnostics");
                    if (stacked and mode == .run and self.diag == null) return error.StackedDiagnosticsAccessedWithoutActiveHandler;
                    while (true) {
                        const target_at = c.start();
                        var probe = c.*;
                        const target_name = probe.identifier() catch Name{};
                        const place = try self.target(mode);
                        // getdiag_target: only scalar variables (42601 at
                        // the target).
                        if (place.record == 0 and place.field == null and place.ty == .record) {
                            var text: [config.name_bytes + 32]u8 = undefined;
                            const message = std.fmt.bufPrint(&text, "\"{s}\" is not a scalar variable", .{target_name.slice()}) catch "target is not a scalar variable";
                            return self.returnClauseFailure(error.Syntax, message, target_at);
                        }
                        if (!try c.takeSymbol(.eq)) {
                            if (!try self.assignOperator()) return error.Syntax;
                        }
                        const item = try c.anyIdentifier();
                        const i = item.slice();
                        if (!stacked) {
                            if (types.same(i, "row_count")) {
                                if (mode == .run) try self.storeCast(place, .{ .integer = @intCast(self.frame.row_count) }, .int8);
                            } else if (types.same(i, "pg_routine_oid")) {
                                if (mode == .run) try self.storeCast(place, .{ .integer = self.routine_oid }, .oid);
                            } else if (types.same(i, "pg_context")) {
                                if (mode == .run) {
                                    var cell: V.Cell = .{ .text = .{} };
                                    try self.host.routineContextText(&cell.text);
                                    try self.storeCast(place, cell, .text);
                                }
                            } else return error.Syntax;
                        } else {
                            const diag = self.diag;
                            if (types.same(i, "pg_exception_context") and mode == .run and diag != null and diag.?.context_overflow) return error.TextCapacity;
                            const value: ?*const V.Text = if (diag == null) null else if (types.same(i, "pg_exception_context")) &diag.?.context else if (types.same(i, "message_text")) &diag.?.message else if (types.same(i, "pg_exception_detail")) &diag.?.detail else if (types.same(i, "pg_exception_hint")) &diag.?.hint else if (types.same(i, "column_name")) &diag.?.column else if (types.same(i, "constraint_name")) &diag.?.constraint else if (types.same(i, "pg_datatype_name")) &diag.?.datatype else if (types.same(i, "table_name")) &diag.?.table else if (types.same(i, "schema_name")) &diag.?.schema else null;
                            const known = types.same(i, "returned_sqlstate") or types.same(i, "pg_exception_context") or types.same(i, "message_text") or types.same(i, "pg_exception_detail") or types.same(i, "pg_exception_hint") or types.same(i, "column_name") or types.same(i, "constraint_name") or types.same(i, "pg_datatype_name") or types.same(i, "table_name") or types.same(i, "schema_name");
                            if (!known) return error.Syntax;
                            if (mode == .run) {
                                var cell: V.Cell = .{ .text = .{} };
                                if (value) |text| cell.text = text.* else setText(&cell.text, &diag.?.state);
                                try self.storeCast(place, cell, .text);
                            }
                        }
                        if (!try c.takeSymbol(.comma)) break;
                    }
                    try c.expectSymbol(.semicolon);
                    return .normal;
                }

                /// PERFORM of a query: counts its rows (FOUND). Out of line so
                /// its capture is off statementKind's frame.
                noinline fn performQuery(self: *Self, text: []const u8) Error!Signal {
                    var capture: Capture = .{ .rows_only = true };
                    const rows = try self.spiStatement(self.frame, text, &capture);
                    self.frame.cells[self.frame.found] = .{ .boolean = rows != 0 };
                    self.frame.row_count = rows;
                    return .normal;
                }

                /// A SQL statement: runs as its own statement (procedures and
                /// DO blocks only); `INTO [STRICT] targets` takes the first row.
                fn sqlStatement(self: *Self, mode: Mode) Error!Signal {
                    const c = &self.cursor;
                    const begin = c.start();
                    const dml_into = c.is("insert") or c.is("merge");
                    var into_start: ?usize = null;
                    var into_end: usize = 0;
                    var strict = false;
                    var targets: [config.columns]Target = undefined;
                    var target_count: usize = 0;
                    var depth: usize = 0;
                    var seen_insert_into = false;
                    while (!c.atEnd()) {
                        if (c.symbol(.lparen)) depth += 1;
                        if (c.symbol(.rparen) and depth > 0) depth -= 1;
                        if (depth == 0 and c.symbol(.semicolon)) break;
                        if (depth == 0 and c.is("into") and into_start == null) {
                            if (dml_into and !seen_insert_into) {
                                seen_insert_into = true;
                            } else {
                                into_start = c.start();
                                try c.advance();
                                strict = try c.take("strict");
                                while (true) {
                                    if (target_count == targets.len) return error.ColumnCapacity;
                                    targets[target_count] = try self.target(mode);
                                    target_count += 1;
                                    if (!try c.takeSymbol(.comma)) break;
                                }
                                into_end = c.start();
                                continue;
                            }
                        }
                        try c.advance();
                    }
                    if (c.atEnd()) return error.Syntax;
                    const end = c.start();
                    try c.expectSymbol(.semicolon);
                    var buffer: [config.routine_bytes]u8 = undefined;
                    var text: []const u8 = self.source[begin..end];
                    if (into_start) |at| {
                        const head = self.source[begin..at];
                        const tail = self.source[into_end..end];
                        // make_execsql_stmt blanks the clause out: positions
                        // and the error context keep its width.
                        const gap = into_end - at;
                        if (head.len + gap + tail.len > buffer.len) return error.TextCapacity;
                        @memcpy(buffer[0..head.len], head);
                        @memset(buffer[head.len..][0..gap], ' ');
                        @memcpy(buffer[head.len + gap ..][0..tail.len], tail);
                        text = buffer[0 .. head.len + gap + tail.len];
                    }
                    switch (mode) {
                        .skip => return .normal,
                        .check => {
                            try self.checkStatement(text);
                            return .normal;
                        },
                        .run => {},
                    }
                    const select = types.keyword(firstWord(text), "select") or types.keyword(firstWord(text), "with") or types.keyword(firstWord(text), "values");
                    if (select and into_start == null) return error.Syntax;
                    if (into_start == null) {
                        const rows = try self.spiStatement(self.frame, text, null);
                        self.frame.row_count = rows;
                        self.frame.cells[self.frame.found] = .{ .boolean = rows != 0 };
                        return .normal;
                    }
                    return self.intoStatement(text, strict, targets[0..target_count], .{ .static = .{ .begin = begin, .end = end, .into_start = into_start.?, .into_end = into_end } });
                }

                /// sqlStatement's INTO: its row capture (columns x ~220
                /// bytes) stays off the frame of every statement without one,
                /// which nested calls and triggers run under.
                noinline fn intoStatement(self: *Self, text: []const u8, strict: bool, targets: []const Target, params: StrictParams) Error!Signal {
                    const target_count = targets.len;
                    var capture: Capture = .{};
                    const rows = try self.spiStatement(self.frame, text, &capture);
                    self.frame.row_count = rows;
                    self.frame.cells[self.frame.found] = .{ .boolean = rows != 0 };
                    if (strict and capture.rows == 0) return self.strictFailure(error.NoDataFound, false, params);
                    // INSERT / UPDATE / DELETE / MERGE ... RETURNING INTO
                    // takes at most one row, STRICT or not (mod_stmt).
                    const first = firstWord(text);
                    const modifying = params == .static and (types.keyword(first, "insert") or types.keyword(first, "update") or types.keyword(first, "delete") or types.keyword(first, "merge"));
                    if ((strict or modifying) and capture.rows > 1) return self.strictFailure(error.TooManyRows, true, params);
                    // plpgsql.extra_warnings / extra_errors run-time checks.
                    const errors = self.host.routineExtraChecks(true);
                    const warnings = self.host.routineExtraChecks(false);
                    if (!strict and capture.rows > 1 and (errors | warnings) & extra_too_many_rows != 0) {
                        var diag: Diagnostics = .{ .active = true, .err = error.TooManyRows, .state = "P0003".* };
                        setText(&diag.message, "query returned more than one row");
                        setText(&diag.hint, "Make sure the query returns a single row, or use LIMIT 1.");
                        if (errors & extra_too_many_rows != 0) {
                            self.host.routineRaise(&diag);
                            return error.TooManyRows;
                        }
                        self.host.routineNotice(.warning, &diag, true);
                    }
                    const lone = targets[0];
                    // A composite variable takes the columns as its fields
                    // even from one record column (records lane: PostgreSQL
                    // assigns that record to the first field).
                    if (target_count == 1 and lone.record == 0 and lone.field == null and lone.ty == .record) {
                        if (lone.typmod > 0 and capture.rows != 0 and (errors | warnings) & extra_strict_multi_assignment != 0) {
                            const item = &self.frame.variables.items[lone.index];
                            if (item.typmod > 0) {
                                const layout = value_module.compositeLayout(self.host.routineSession(), @intCast(item.typmod)) orelse return error.UndefinedObject;
                                var fields: catalog_objects.CompositeFields = .{ .bytes = layout };
                                var count: usize = 0;
                                while (fields.next()) |_| count += 1;
                                if (count != capture.count) try self.multiAssignment(errors);
                            }
                        }
                        if (lone.typmod > 0 and capture.rows != 0) try self.ioRecordColumns(lone, &capture);
                        const row = if (capture.rows == 0) V.Cell.null_value else try self.rowRecord(lone, &capture);
                        // A record variable keeps the row's own shape.
                        if (lone.typmod <= 0) {
                            self.frame.cells[lone.index] = row;
                        } else try self.storeCast(lone, row, .record);
                        return .normal;
                    }
                    // Missing columns leave NULL, extra ones are ignored,
                    // unless strict_multi_assignment checks (exec_move_row).
                    if (capture.count != target_count and capture.rows != 0 and (errors | warnings) & extra_strict_multi_assignment != 0) try self.multiAssignment(errors);
                    for (targets[0..target_count], 0..) |place, index| {
                        const value: V.Cell = if (capture.rows == 0 or index >= capture.count) .null_value else capture.cells[index];
                        try self.storeCast(place, value, if (index < capture.count) capture.tys[index] else .unknown);
                    }
                    return .normal;
                }

                /// The parts of EXECUTE: the command expression, INTO targets
                /// and USING expressions (either clause first, each once).
                const Dynamic = struct {
                    command: Span = .{},
                    into: bool = false,
                    strict: bool = false,
                    targets: [config.columns]Target = undefined,
                    target_count: usize = 0,
                    using: [config.routine_variables]Span = undefined,
                    using_count: usize = 0,
                };

                /// `until_loop`: a FOR ... IN EXECUTE header, ended by LOOP (left
                /// for the caller) instead of a semicolon.
                fn dynamicClauses(self: *Self, mode: Mode, out: *Dynamic, comptime allow_into: bool, comptime until_loop: bool) Error!void {
                    const c = &self.cursor;
                    out.command = try self.expression(.{ .into = allow_into, .using = true, .loop = until_loop, .semicolon = !until_loop });
                    var has_using = false;
                    while (if (until_loop) !c.is("loop") else !c.symbol(.semicolon)) {
                        if (allow_into and !out.into and c.is("into")) {
                            out.into = true;
                            try c.advance();
                            out.strict = try c.take("strict");
                            while (true) {
                                if (out.target_count == out.targets.len) return error.ColumnCapacity;
                                out.targets[out.target_count] = try self.target(mode);
                                out.target_count += 1;
                                if (!try c.takeSymbol(.comma)) break;
                            }
                            continue;
                        }
                        if (!has_using and c.is("using")) {
                            has_using = true;
                            try c.advance();
                            while (true) {
                                if (out.using_count == out.using.len) return error.ColumnCapacity;
                                out.using[out.using_count] = try self.expression(.{ .comma = true, .into = allow_into, .loop = until_loop, .semicolon = !until_loop });
                                out.using_count += 1;
                                if (!try c.takeSymbol(.comma)) break;
                            }
                            continue;
                        }
                        return error.Syntax;
                    }
                    if (!until_loop) try c.expectSymbol(.semicolon);
                    if (mode == .check) {
                        _ = try self.evaluate(out.command, .check, null);
                        for (out.using[0..out.using_count]) |span| _ = try self.evaluate(span, .check, null);
                    }
                }

                /// The command string (22004 when NULL) and a frame holding
                /// the USING values as $1..$n: dynamic SQL sees no routine
                /// variables, as in PostgreSQL (an untyped literal is text).
                fn dynamicPrepare(self: *Self, parts: *const Dynamic, frame: *Frame, string: *V.Cell) Error!void {
                    const text_column: V.Column = .{ .data_type = .text };
                    string.* = try self.evaluate(parts.command, .run, &text_column);
                    if (string.* == .null_value) return error.NullValueNotAllowed;
                    if (string.* != .text) return error.TypeMismatch;
                    for (parts.using[0..parts.using_count]) |span| {
                        var ty: types.Type = .unknown;
                        self.noteExpression(span, false);
                        const value = try Io.currentValue(try self.host.routineEvaluateTyped(self.frame, self.source, span.start, span.end, null, &ty), self.host.routineSession());
                        const index = try frame.declare("", if (ty == .unknown) .text else ty, -1);
                        frame.cells[index] = value;
                    }
                    frame.variables.parameters = frame.variables.count;
                    // A trigger's transition tables stay visible (SPI).
                    frame.variables.transition_old = self.frame.variables.transition_old;
                    frame.variables.transition_new = self.frame.variables.transition_new;
                    frame.variables.transition = self.frame.variables.transition;
                    frame.variables.transition_table = self.frame.variables.transition_table;
                }

                /// EXECUTE command [INTO [STRICT] targets] [USING values]
                /// (T653, B11 wave 5): every statement of the string runs as
                /// a statement of the routine (nested inside a running
                /// statement); the last one's first row fills INTO and its
                /// row count is ROW_COUNT. FOUND does not change. INTO with a
                /// command that returns no data is 42601.
                noinline fn dynamicStatement(self: *Self, mode: Mode) Error!Signal {
                    try self.cursor.expect("execute");
                    var parts: Dynamic = .{};
                    try self.dynamicClauses(mode, &parts, true, false);
                    if (mode != .run) return .normal;
                    var frame: Frame = .{};
                    var string: V.Cell = .null_value;
                    try self.dynamicPrepare(&parts, &frame, &string);
                    const text = string.text.slice();
                    var statements: Statements = .{ .source = text };
                    var capture: Capture = .{};
                    var rows: usize = 0;
                    var any = false;
                    while (try statements.next()) |span| {
                        capture = .{};
                        any = true;
                        rows = try self.spiStatement(&frame, text[span.start..span.end], if (parts.into) &capture else null);
                    }
                    if (!any) return error.Syntax;
                    self.frame.row_count = rows;
                    if (parts.into) {
                        if (capture.count == 0) return error.Syntax;
                        const params: StrictParams = .{ .dynamic = .{ .frame = &frame, .count = parts.using_count } };
                        if (parts.strict and capture.rows == 0) return self.strictFailure(error.NoDataFound, false, params);
                        if (parts.strict and capture.rows > 1) return self.strictFailure(error.TooManyRows, false, params);
                        // A lone `record` variable takes the row and its shape,
                        // a composite one the columns as its fields, as with
                        // a static INTO (exec_move_row).
                        const lone = parts.targets[0];
                        if (parts.target_count == 1 and lone.record == 0 and lone.field == null and lone.ty == .record) {
                            if (lone.typmod > 0 and capture.rows != 0) try self.ioRecordColumns(lone, &capture);
                            const row = if (capture.rows == 0) V.Cell.null_value else try self.rowRecord(lone, &capture);
                            if (lone.typmod <= 0) {
                                self.frame.cells[lone.index] = row;
                            } else try self.storeCast(lone, row, .record);
                            return .normal;
                        }
                        for (parts.targets[0..parts.target_count], 0..) |place, index| {
                            const value: V.Cell = if (capture.rows == 0 or index >= capture.count) .null_value else capture.cells[index];
                            try self.storeCast(place, value, if (index < capture.count) capture.tys[index] else .unknown);
                        }
                    }
                    return .normal;
                }

                /// RETURN QUERY EXECUTE command [USING values].
                noinline fn returnQueryExecute(self: *Self, mode: Mode) Error!Signal {
                    try self.cursor.expect("execute");
                    var parts: Dynamic = .{};
                    try self.dynamicClauses(mode, &parts, false, false);
                    if (mode != .run) return .normal;
                    var frame: Frame = .{};
                    var string: V.Cell = .null_value;
                    try self.dynamicPrepare(&parts, &frame, &string);
                    const sink = self.rows orelse return error.UnsupportedStatement;
                    var columns: [config.routine_args]V.Column = undefined;
                    var count: usize = 1;
                    if (self.output_count != 0) {
                        count = self.output_count;
                        for (self.outputs[0..count], 0..) |variable, column| {
                            const item = &self.frame.variables.items[variable];
                            columns[column] = columnOf(item.ty, item.typmod);
                            columns[column].domain = item.domain;
                        }
                    } else columns[0] = self.return_column;
                    const text = string.text.slice();
                    var statements: Statements = .{ .source = text };
                    const span = (try statements.next()) orelse return error.Syntax;
                    if ((try statements.next()) != null) return error.Syntax;
                    try self.host.routineContextEnter(.{ .kind = .statement, .source = text[span.start..span.end] });
                    defer self.host.routineContextLeave();
                    const rows = self.host.routineReturnQuery(&frame, text[span.start..span.end], sink, columns[0..count]) catch |err| {
                        self.host.routineContextCapture(err);
                        return err;
                    };
                    self.frame.row_count = rows;
                    self.frame.cells[self.frame.found] = .{ .boolean = rows != 0 };
                    return .normal;
                }

                /// A statement run through SPI: 'SQL statement "text"' in the
                /// error context (trailing blanks trimmed, as PostgreSQL's
                /// make_execsql_stmt does).
                fn spiStatement(self: *Self, frame: *Frame, text: []const u8, capture: ?*Capture) Error!usize {
                    try self.host.routineContextEnter(.{ .kind = .statement, .source = std.mem.trimEnd(u8, text, " \t\r\n") });
                    defer self.host.routineContextLeave();
                    return self.host.routineStatement(frame, text, capture) catch |err| {
                        self.host.routineContextCapture(err);
                        return err;
                    };
                }

                fn firstWord(text: []const u8) []const u8 {
                    var at: usize = 0;
                    while (at < text.len and !types.letter(text[at])) at += 1;
                    var end = at;
                    while (end < text.len and (types.letter(text[end]) or types.digit(text[end]))) end += 1;
                    return text[at..end];
                }
            };
        }
    };
}
