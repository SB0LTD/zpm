//! Index-key programs (B11 wave 6, planner lane; Layer 0).
//!
//! An ordered index orders its expression elements (`CREATE INDEX ON t
//! (lower(email))`, `((a + b))`) by their values. Storage computes those
//! values at every maintenance point (insert, reclamation, rebuild, replay)
//! where no statement pool exists, so each index keeps its expression
//! elements as one small postfix program compiled from the bound
//! expression. Storage runs it on a version row.
//!
//! The program covers an immutable subset whose every operation calls the
//! same kernel the expression evaluator (expr.sig) calls, so a program
//! value equals the evaluator's value of the same bound expression:
//! - column references of the indexed table (with a COLLATE clause too:
//!   every supported collation orders by code point, collation.sig);
//! - integer, boolean, NULL and text constants;
//! - casts among int2, int4, int8, numeric, text, varchar and bpchar, and
//!   boolean to text or varchar (Io.cast; none of them reads a session
//!   setting);
//! - unary minus and + - * / % over integers and numeric (expr.arithmetic,
//!   Io.arithmetic, Io.negate);
//! - `||` of text with text or integers (Io.appendCell);
//! - lower() and upper() under their input collation's ctype
//!   (functions_string.mapCaseCtype);
//! - COALESCE, evaluated lazily as the evaluator does.
//! B11 wave 7 (functions lane) adds btrim / ltrim / rtrim of one
//! argument, md5(text) and jsonb ->> / -> (a constant key or position),
//! and a partial index's predicate (U-10: unique partial indexes): column
//! references, constants, casts, comparisons of two operands of the same
//! type (= <> < <= > >=), IS [NOT] NULL, NOT, AND and OR under SQL's
//! three-valued logic; a row is in the predicate when it evaluates true.
//! An expression outside it compiles to no program: the index then keeps
//! expression elements out of its order, as before this lane, and the
//! planner does not use them.
//!
//! A program value's error (22003 integer out of range, 22012 division by
//! zero, 54000 text capacity) is raised where the row is admitted to the
//! index (storage.admitVersion, CREATE INDEX, ALTER COLUMN TYPE); a stored
//! version always evaluates. Inside the tree an error would order as NULL,
//! so the order stays a total order whatever happens.
const types = @import("types.sig");
const ast = @import("ast.sig");
const lexer = @import("lexer.sig");
const expr = @import("expr.sig");
const value_module = @import("value.sig");
const strings = @import("functions_string.sig");
const functions_builtin = @import("functions_builtin.sig");
const Error = types.Error;
const none = ast.none;

pub fn Keys(comptime config: types.Config) type {
    const V = types.Values(config);
    const Io = value_module.Io(config);
    return struct {
        /// Ops of one index's program (Config.index_key_ops) and expression
        /// elements a program covers (Config.index_key_expressions).
        pub const op_capacity: usize = config.index_key_ops;
        pub const element_capacity: usize = config.index_key_expressions;
        /// Integer and text constants of one program.
        pub const integer_capacity: usize = 4;
        pub const text_capacity: usize = 32;
        /// Values a program holds at once while it runs.
        pub const stack_capacity: usize = 4;

        comptime {
            if (op_capacity > 255 or element_capacity > 255) @compileError("index_key_ops and index_key_expressions must stay below 256");
        }

        pub const Tag = enum(u8) {
            null_value,
            column,
            integer,
            boolean,
            text,
            cast,
            arithmetic,
            negate,
            concat,
            lower,
            upper,
            /// COALESCE: a non-NULL top jumps to `arg`; else it is dropped.
            skip_present,
            // B11 wave 7 (functions lane).
            /// IS NULL (`arg` 0) / IS NOT NULL (`arg` 1).
            is_null,
            not_op,
            and_op,
            or_op,
            /// `op` = <> < <= > >= of the top two values.
            compare,
            /// btrim (`arg` 0), ltrim (1), rtrim (2) of spaces.
            trim,
            md5,
            /// jsonb `op` (arrow / arrow_text) of the top two values.
            json_get,
            // Round 2 (partitioning lane): partition key expressions.
            /// abs() of an integer of type `ty`.
            abs,
            /// char_length() / length() of text.
            char_length,
            /// substring(text, start [, count]): `arg` 1 when a count is on
            /// the stack.
            substring,
            /// btrim (`arg` 0), ltrim (1), rtrim (2) of the characters on top.
            trim_set,
            /// [NOT] [I]LIKE of the top two values in a predicate: `arg`
            /// bit 0 NOT, bit 1 ILIKE (no ESCAPE).
            like,
        };

        pub const Op = struct {
            tag: Tag = .null_value,
            op: ast.Op = .add,
            /// Result type (arithmetic, negate, cast target).
            ty: ast.Type = .unknown,
            /// Cast source type.
            from: ast.Type = .unknown,
            /// Column, constant index, text offset << 8 | length, jump target.
            arg: u16 = 0,
            typmod: i32 = -1,
        };

        pub const Program = struct {
            /// Expression elements compiled (0: no program).
            elements: u8 = 0,
            /// First op of each element.
            starts: [element_capacity]u8 = @splat(0),
            len: u8 = 0,
            ops: [op_capacity]Op = @splat(.{}),
            integers: [integer_capacity]i64 = @splat(0),
            integer_len: u8 = 0,
            text: [text_capacity]u8 = @splat(0),
            text_len: u8 = 0,
            /// A partial index's predicate (B11 wave 7): ops
            /// [predicate_start, len) after the elements' ops.
            has_predicate: bool = false,
            predicate_start: u8 = 0,

            /// Whether the program orders the index's expression elements.
            pub fn ready(self: *const Program) bool {
                return self.elements != 0;
            }
        };

        /// The value of expression element `element` of `row` (a version
        /// row in column order).
        pub noinline fn eval(program: *const Program, element: usize, row: []const V.Cell) Error!V.Cell {
            const end: usize = if (element + 1 < program.elements) program.starts[element + 1] else if (program.has_predicate) program.predicate_start else program.len;
            return run(program, program.starts[element], end, row);
        }

        /// Whether `row` is in the index's predicate (true without one).
        pub fn predicateHolds(program: *const Program, row: []const V.Cell) Error!bool {
            if (!program.has_predicate) return true;
            const value = try run(program, program.predicate_start, program.len, row);
            return value == .boolean and value.boolean;
        }

        fn run(program: *const Program, start: usize, end: usize, row: []const V.Cell) Error!V.Cell {
            var stack: [stack_capacity]V.Cell = undefined;
            var top: usize = 0;
            var at: usize = start;
            const session = &value_module.default_session;
            while (at < end) : (at += 1) {
                const op = &program.ops[at];
                switch (op.tag) {
                    .null_value => {
                        stack[top] = .null_value;
                        top += 1;
                    },
                    .column => {
                        stack[top] = if (op.arg < row.len) row[op.arg] else .null_value;
                        top += 1;
                    },
                    .integer => {
                        stack[top] = .{ .integer = program.integers[op.arg] };
                        top += 1;
                    },
                    .boolean => {
                        stack[top] = .{ .boolean = op.arg != 0 };
                        top += 1;
                    },
                    .text => {
                        const offset: usize = op.arg >> 8;
                        const length: usize = op.arg & 0xff;
                        var text: V.Text = .{ .len = length };
                        @memcpy(text.bytes[0..length], program.text[offset..][0..length]);
                        stack[top] = .{ .text = text };
                        top += 1;
                    },
                    .cast => stack[top - 1] = try Io.cast(stack[top - 1], op.from, op.ty, op.typmod, session),
                    .arithmetic => {
                        top -= 1;
                        const left = &stack[top - 1];
                        const right = &stack[top];
                        if (left.* == .null_value or right.* == .null_value) {
                            left.* = .null_value;
                        } else if (left.* == .integer and right.* == .integer and value_module.integral(op.ty)) {
                            left.* = .{ .integer = try expr.arithmetic(op.op, op.ty, left.integer, right.integer) };
                        } else left.* = try Io.arithmetic(op.op, left, right, op.ty, session);
                    },
                    .negate => {
                        const value = &stack[top - 1];
                        if (value.* != .null_value) value.* = try Io.negate(value, op.ty);
                    },
                    .concat => {
                        top -= 1;
                        const left = &stack[top - 1];
                        const right = &stack[top];
                        if (left.* == .null_value or right.* == .null_value) {
                            left.* = .null_value;
                        } else {
                            var text: V.Text = .{};
                            try Io.appendCell(&text, left, true, session);
                            try Io.appendCell(&text, right, true, session);
                            left.* = .{ .text = text };
                        }
                    },
                    .lower, .upper => {
                        const value = &stack[top - 1];
                        if (value.* != .null_value) {
                            const input = switch (value.*) {
                                .bpchar => |*text| text.slice(),
                                else => value.text.slice(),
                            };
                            var result: V.Text = .{};
                            var out: strings.Out = .{ .bytes = &result.bytes };
                            // arg 1: the input collation's C ctype (ASCII only).
                            try strings.mapCaseCtype(input, if (op.tag == .lower) .lower else .upper, op.arg == 1, &out, null);
                            result.len = out.len;
                            value.* = .{ .text = result };
                        }
                    },
                    .skip_present => {
                        if (stack[top - 1] != .null_value) {
                            at = @as(usize, op.arg) - 1;
                            continue;
                        }
                        top -= 1;
                    },
                    .is_null => {
                        const absent = stack[top - 1] == .null_value;
                        stack[top - 1] = .{ .boolean = if (op.arg == 0) absent else !absent };
                    },
                    .not_op => {
                        if (stack[top - 1] == .boolean) stack[top - 1] = .{ .boolean = !stack[top - 1].boolean };
                    },
                    .and_op, .or_op => {
                        top -= 1;
                        const left = stack[top - 1];
                        const right = stack[top];
                        const decisive = op.tag == .or_op;
                        // false AND x = false, true OR x = true; NULL else.
                        if ((left == .boolean and left.boolean == decisive) or (right == .boolean and right.boolean == decisive)) {
                            stack[top - 1] = .{ .boolean = decisive };
                        } else if (left == .null_value or right == .null_value) {
                            stack[top - 1] = .null_value;
                        } else stack[top - 1] = .{ .boolean = !decisive };
                    },
                    .like => {
                        top -= 1;
                        const left = &stack[top - 1];
                        const right = &stack[top];
                        if (left.* == .null_value or right.* == .null_value) {
                            left.* = .null_value;
                        } else {
                            const input = switch (left.*) {
                                .bpchar => |*text| text.slice(),
                                else => left.text.slice(),
                            };
                            const pattern = switch (right.*) {
                                .bpchar => |*text| text.slice(),
                                else => right.text.slice(),
                            };
                            const matched = try expr.like(input, pattern, op.arg & 2 != 0);
                            left.* = .{ .boolean = matched != (op.arg & 1 != 0) };
                        }
                    },
                    .compare => {
                        top -= 1;
                        const left = &stack[top - 1];
                        const right = &stack[top];
                        if (left.* == .null_value or right.* == .null_value) {
                            left.* = .null_value;
                        } else {
                            const order = V.compare(left, right);
                            left.* = .{ .boolean = switch (op.op) {
                                .eq => order == 0,
                                .ne => order != 0,
                                .lt => order < 0,
                                .le => order <= 0,
                                .gt => order > 0,
                                else => order >= 0,
                            } };
                        }
                    },
                    .trim => {
                        const value = &stack[top - 1];
                        if (value.* != .null_value) {
                            const input = switch (value.*) {
                                .bpchar => |*text| text.slice(),
                                else => value.text.slice(),
                            };
                            const trimmed = try strings.trim(input, " ", op.arg != 2, op.arg != 1, null);
                            var result: V.Text = .{ .len = trimmed.len };
                            @memcpy(result.bytes[0..trimmed.len], trimmed);
                            value.* = .{ .text = result };
                        }
                    },
                    .md5 => {
                        const value = &stack[top - 1];
                        if (value.* != .null_value) {
                            var digest: [64]u8 = undefined;
                            const input = switch (value.*) {
                                .bpchar => |*text| text.slice(),
                                else => value.text.slice(),
                            };
                            const length = functions_builtin.digest(.md5, input, &digest);
                            var result: V.Text = .{};
                            var out: strings.Out = .{ .bytes = &result.bytes };
                            try functions_builtin.hexEncode(digest[0..length], &out);
                            result.len = out.len;
                            value.* = .{ .text = result };
                        }
                    },
                    .abs => {
                        const value = &stack[top - 1];
                        if (value.* == .integer) {
                            if (value.integer == (-0x7fffffffffffffff - 1)) return error.IntegerOverflow;
                            value.* = .{ .integer = try expr.arithmetic(.sub, op.ty, 0, if (value.integer < 0) value.integer else -value.integer) };
                        }
                    },
                    .char_length => {
                        const value = &stack[top - 1];
                        if (value.* != .null_value) {
                            const input = switch (value.*) {
                                .bpchar => |*text| text.slice(),
                                else => value.text.slice(),
                            };
                            value.* = .{ .integer = @intCast(try strings.charLength(input, null)) };
                        }
                    },
                    .substring => {
                        const counted = op.arg == 1;
                        const count_cell: V.Cell = if (counted) stack[top - 1] else .null_value;
                        if (counted) top -= 1;
                        top -= 1;
                        const start_cell = stack[top];
                        const value = &stack[top - 1];
                        if (value.* == .null_value or start_cell == .null_value or (counted and count_cell == .null_value)) {
                            value.* = .null_value;
                        } else {
                            const input = switch (value.*) {
                                .bpchar => |*text| text.slice(),
                                else => value.text.slice(),
                            };
                            const part = try strings.substring(input, start_cell.integer, if (counted) count_cell.integer else null, null);
                            var result: V.Text = .{ .len = part.len };
                            @memcpy(result.bytes[0..part.len], part);
                            value.* = .{ .text = result };
                        }
                    },
                    .trim_set => {
                        top -= 1;
                        const set = stack[top];
                        const value = &stack[top - 1];
                        if (value.* == .null_value or set == .null_value) {
                            value.* = .null_value;
                        } else {
                            const input = switch (value.*) {
                                .bpchar => |*text| text.slice(),
                                else => value.text.slice(),
                            };
                            const trimmed = try strings.trim(input, set.text.slice(), op.arg != 2, op.arg != 1, null);
                            var result: V.Text = .{ .len = trimmed.len };
                            @memcpy(result.bytes[0..trimmed.len], trimmed);
                            value.* = .{ .text = result };
                        }
                    },
                    .json_get => {
                        top -= 1;
                        const left = &stack[top - 1];
                        const right = &stack[top];
                        if (left.* == .null_value or right.* == .null_value) {
                            left.* = .null_value;
                        } else {
                            const J = Io.Documents;
                            const bytes = left.jsonb.slice();
                            const found = if (right.* == .integer) J.element(bytes, right.integer) else J.field(bytes, right.text.slice());
                            if (found) |position| {
                                if (op.op == .arrow_text) {
                                    var text: V.Text = .{};
                                    var out: J.Text = .{ .bytes = &text.bytes };
                                    if (try J.renderText(bytes, position, &out)) {
                                        text.len = out.len;
                                        left.* = .{ .text = text };
                                    } else left.* = .null_value;
                                } else {
                                    var text: V.Text = .{};
                                    text.len = J.copyValue(bytes, position, &text.bytes).len;
                                    left.* = .{ .jsonb = text };
                                }
                            } else left.* = .null_value;
                        }
                    },
                }
            }
            return if (top == 1) stack[0] else error.InvalidChangeRecord;
        }

        /// Compiles a partial index's bound predicate after the elements
        /// (B11 wave 7); false (and no predicate) outside the subset.
        pub fn compilePredicate(pool: anytype, source: []const u8, root: u16, out: *Program) bool {
            const mark = out.*;
            var builder: Builder = .{ .out = out, .predicate = true };
            out.predicate_start = out.len;
            var depth: usize = 0;
            if (!builder.emit(pool, source, root, &depth, 0) or depth != 1) {
                out.* = mark;
                out.has_predicate = false;
                return false;
            }
            out.has_predicate = true;
            return true;
        }

        /// The value inside the tree: an evaluation error orders as NULL
        /// (admission keeps it from any stored version).
        pub fn orderValue(program: *const Program, element: usize, row: []const V.Cell) V.Cell {
            return eval(program, element, row) catch .null_value;
        }

        /// Compiles the bound roots of an index's expression elements, in
        /// key order (`sources[e]` is the text root `e` was parsed from).
        /// False when any element is outside the subset or over a capacity:
        /// `out` is then left empty.
        pub fn compile(pool: anytype, sources: []const []const u8, roots: []const u16, out: *Program) bool {
            out.* = .{};
            if (roots.len == 0 or roots.len > element_capacity) return false;
            var builder: Builder = .{ .out = out };
            for (roots, sources, 0..) |root, source, element| {
                out.starts[element] = out.len;
                var depth: usize = 0;
                if (!builder.emit(pool, source, root, &depth, 0) or depth != 1) {
                    out.* = .{};
                    return false;
                }
            }
            out.elements = @intCast(roots.len);
            return true;
        }

        fn keyType(ty: ast.Type) bool {
            return switch (ty) {
                .int2, .int4, .int8, .numeric, .text, .varchar, .bpchar => true,
                else => false,
            };
        }

        /// Types whose predicate comparisons V.compare orders as their
        /// operators do (B11 wave 7).
        fn comparableType(ty: ast.Type) bool {
            return switch (ty) {
                .int2, .int4, .int8, .numeric, .text, .varchar, .boolean, .date, .timestamp, .timestamptz, .uuid, .oid => true,
                else => false,
            };
        }

        /// The wider of two numeric operand types (int2 < int4 < int8 <
        /// numeric), or null when either is not numeric.
        fn numericRank(a: ast.Type, b: ast.Type) ?ast.Type {
            const ra = rank(a) orelse return null;
            const rb = rank(b) orelse return null;
            return if (ra >= rb) a else b;
        }

        fn rank(ty: ast.Type) ?u2 {
            return switch (ty) {
                .int2 => 0,
                .int4 => 1,
                .int8 => 2,
                .numeric => 3,
                else => null,
            };
        }

        fn arithmeticType(ty: ast.Type) bool {
            return switch (ty) {
                .int2, .int4, .int8, .numeric => true,
                else => false,
            };
        }

        const Builder = struct {
            out: *Program,
            /// Compiling a predicate: boolean operations are allowed.
            predicate: bool = false,

            fn push(self: *Builder, op: Op) bool {
                if (self.out.len == op_capacity) return false;
                self.out.ops[self.out.len] = op;
                self.out.len += 1;
                return true;
            }

            fn grow(depth: *usize, by: usize) bool {
                depth.* += by;
                return depth.* <= stack_capacity;
            }

            fn emit(self: *Builder, pool: anytype, source: []const u8, id: u16, depth: *usize, nesting: usize) bool {
                if (id == none or nesting > 16) return false;
                const n = &pool.nodes[id];
                if (n.domain_cast or n.flat_record_cast or n.date_bound or n.enum_cast or n.planned_null) return false;
                switch (n.kind) {
                    .null_literal => return self.push(.{ .tag = .null_value }) and grow(depth, 1),
                    .bool_literal => return self.push(.{ .tag = .boolean, .arg = @intFromBool(n.boolean) }) and grow(depth, 1),
                    .int_literal => {
                        if (self.out.integer_len == integer_capacity) return false;
                        self.out.integers[self.out.integer_len] = n.integer;
                        self.out.integer_len += 1;
                        return self.push(.{ .tag = .integer, .arg = self.out.integer_len - 1 }) and grow(depth, 1);
                    },
                    .text_literal => {
                        if (n.ty != .text and n.ty != .unknown and !(self.predicate and n.ty == .varchar)) return false;
                        const length: usize = n.text.len;
                        if (length > text_capacity - self.out.text_len) return false;
                        lexer.decodeQuoted(source, n.text, self.out.text[self.out.text_len..][0..length]);
                        const offset: u16 = self.out.text_len;
                        self.out.text_len += @intCast(length);
                        return self.push(.{ .tag = .text, .arg = (offset << 8) | @as(u16, @intCast(length)) }) and grow(depth, 1);
                    },
                    .column => {
                        if (n.level != 0 or n.relation != 0 or n.column >= config.columns) return false;
                        return self.push(.{ .tag = .column, .arg = n.column }) and grow(depth, 1);
                    },
                    // Predicates (B11 wave 7).
                    .test_op => {
                        if (!self.predicate or (n.test_kind != .is_null and n.test_kind != .is_not_null)) return false;
                        if (pool.nodes[n.a].kind == .row_constructor or pool.nodes[n.a].ty == .record) return false;
                        if (!self.emit(pool, source, n.a, depth, nesting + 1)) return false;
                        return self.push(.{ .tag = .is_null, .arg = @intFromBool(n.test_kind == .is_not_null) });
                    },
                    // `text [NOT] [I]LIKE pattern` in a predicate (no ESCAPE).
                    .like => {
                        if (!self.predicate or n.op == .regex_match or n.c != none) return false;
                        for ([_]u16{ n.a, n.b }) |side| {
                            const ty = pool.nodes[side].ty;
                            if (ty != .text and ty != .varchar and !(side == n.b and ty == .unknown)) return false;
                        }
                        if (!self.emit(pool, source, n.a, depth, nesting + 1) or !self.emit(pool, source, n.b, depth, nesting + 1)) return false;
                        depth.* -= 1;
                        return self.push(.{ .tag = .like, .arg = @as(u16, @intFromBool(n.negated)) | (@as(u16, @intFromBool(n.insensitive)) << 1), .ty = .boolean });
                    },
                    .not_op => {
                        if (!self.predicate or pool.nodes[n.a].ty != .boolean) return false;
                        if (!self.emit(pool, source, n.a, depth, nesting + 1)) return false;
                        return self.push(.{ .tag = .not_op });
                    },
                    .and_op, .or_op => {
                        if (!self.predicate or pool.nodes[n.a].ty != .boolean or pool.nodes[n.b].ty != .boolean) return false;
                        if (!self.emit(pool, source, n.a, depth, nesting + 1) or !self.emit(pool, source, n.b, depth, nesting + 1)) return false;
                        depth.* -= 1;
                        return self.push(.{ .tag = if (n.kind == .and_op) .and_op else .or_op });
                    },
                    .cast => {
                        const from = pool.nodes[n.a].ty;
                        // boolean to text is booltext's 'true' / 'false'.
                        const boolean_text = from == .boolean and (n.cast_type == .text or n.cast_type == .varchar);
                        if (n.typmod == ast.mysql_integer_cast_typmod or !(keyType(from) or boolean_text) or !keyType(n.cast_type)) return false;
                        if (!self.emit(pool, source, n.a, depth, nesting + 1)) return false;
                        return self.push(.{ .tag = .cast, .from = from, .ty = n.cast_type, .typmod = n.typmod });
                    },
                    .unary => {
                        if (n.op != .neg and n.op != .pos) return false;
                        if (!arithmeticType(n.ty) or !self.emit(pool, source, n.a, depth, nesting + 1)) return false;
                        return n.op == .pos or self.push(.{ .tag = .negate, .ty = n.ty });
                    },
                    .binary => switch (n.op) {
                        .add, .sub, .mul, .div, .mod => {
                            if (!arithmeticType(n.ty) or !arithmeticType(pool.nodes[n.a].ty) or !arithmeticType(pool.nodes[n.b].ty)) return false;
                            if (!self.emit(pool, source, n.a, depth, nesting + 1) or !self.emit(pool, source, n.b, depth, nesting + 1)) return false;
                            depth.* -= 1;
                            return self.push(.{ .tag = .arithmetic, .op = n.op, .ty = n.ty });
                        },
                        .concat => {
                            if (n.ty != .text) return false;
                            for ([_]u16{ n.a, n.b }) |side| if (!keyType(pool.nodes[side].ty)) return false;
                            if (!self.emit(pool, source, n.a, depth, nesting + 1) or !self.emit(pool, source, n.b, depth, nesting + 1)) return false;
                            depth.* -= 1;
                            return self.push(.{ .tag = .concat, .ty = .text });
                        },
                        // Comparisons in a predicate (B11 wave 7), and as a
                        // boolean key element (`((total > 0))`, matview.sql):
                        // operands of one type whose order V.compare gives.
                        .eq, .ne, .lt, .le, .gt, .ge => {
                            const left_ty = pool.nodes[n.a].ty;
                            const right_ty = pool.nodes[n.b].ty;
                            // Mixed numeric operands meet at the wider type
                            // (the binder leaves `bigint > 0` uncast).
                            const ty = if (left_ty == right_ty) left_ty else numericRank(left_ty, right_ty) orelse return false;
                            if (!comparableType(ty)) return false;
                            if (!self.emit(pool, source, n.a, depth, nesting + 1)) return false;
                            if (left_ty != ty and !self.push(.{ .tag = .cast, .from = left_ty, .ty = ty, .typmod = -1 })) return false;
                            if (!self.emit(pool, source, n.b, depth, nesting + 1)) return false;
                            if (right_ty != ty and !self.push(.{ .tag = .cast, .from = right_ty, .ty = ty, .typmod = -1 })) return false;
                            depth.* -= 1;
                            return self.push(.{ .tag = .compare, .op = n.op, .ty = .boolean });
                        },
                        // jsonb ->> / -> with a text or integer key (B11 wave 7);
                        // -> only inside another element.
                        .arrow, .arrow_text => {
                            if (pool.nodes[n.a].ty != .jsonb) return false;
                            if (n.op == .arrow and nesting == 0) return false;
                            const key_ty = pool.nodes[n.b].ty;
                            if (key_ty != .text and key_ty != .int4 and key_ty != .int2 and key_ty != .unknown) return false;
                            if (!self.emit(pool, source, n.a, depth, nesting + 1) or !self.emit(pool, source, n.b, depth, nesting + 1)) return false;
                            depth.* -= 1;
                            return self.push(.{ .tag = .json_get, .op = n.op, .ty = n.ty });
                        },
                        else => return false,
                    },
                    .function => {
                        // Round 2 (partitioning lane): abs of an integer,
                        // char_length, substring and trims of a character set.
                        switch (n.func) {
                            .abs => {
                                const argument = n.b;
                                if (argument == none or pool.nodes[argument].next != none) return false;
                                switch (n.ty) {
                                    .int2, .int4, .int8 => {},
                                    else => return false,
                                }
                                if (pool.nodes[argument].ty != n.ty or !self.emit(pool, source, argument, depth, nesting + 1)) return false;
                                return self.push(.{ .tag = .abs, .ty = n.ty });
                            },
                            .char_length => {
                                const argument = n.b;
                                if (argument == none or pool.nodes[argument].next != none) return false;
                                switch (pool.nodes[argument].ty) {
                                    .text, .varchar => {},
                                    else => return false,
                                }
                                if (!self.emit(pool, source, argument, depth, nesting + 1)) return false;
                                return self.push(.{ .tag = .char_length, .ty = .int4 });
                            },
                            .substring => {
                                const argument = n.b;
                                if (argument == none) return false;
                                const start = pool.nodes[argument].next;
                                if (start == none) return false;
                                const count = pool.nodes[start].next;
                                if (count != none and pool.nodes[count].next != none) return false;
                                switch (pool.nodes[argument].ty) {
                                    .text, .varchar => {},
                                    else => return false,
                                }
                                if (pool.nodes[start].ty != .int4 or (count != none and pool.nodes[count].ty != .int4)) return false;
                                if (!self.emit(pool, source, argument, depth, nesting + 1) or !self.emit(pool, source, start, depth, nesting + 1)) return false;
                                if (count != none and !self.emit(pool, source, count, depth, nesting + 1)) return false;
                                depth.* -= if (count != none) 2 else 1;
                                return self.push(.{ .tag = .substring, .ty = .text, .arg = @intFromBool(count != none) });
                            },
                            .btrim, .ltrim, .rtrim => if (n.b != none and pool.nodes[n.b].next != none) {
                                const argument = n.b;
                                const set = pool.nodes[argument].next;
                                if (pool.nodes[set].next != none) return false;
                                switch (pool.nodes[argument].ty) {
                                    .text, .varchar => {},
                                    else => return false,
                                }
                                switch (pool.nodes[set].ty) {
                                    .text, .varchar, .unknown => {},
                                    else => return false,
                                }
                                if (!self.emit(pool, source, argument, depth, nesting + 1) or !self.emit(pool, source, set, depth, nesting + 1)) return false;
                                depth.* -= 1;
                                return self.push(.{ .tag = .trim_set, .ty = .text, .arg = switch (n.func) {
                                    .btrim => 0,
                                    .ltrim => 1,
                                    else => 2,
                                } });
                            },
                            else => {},
                        }
                        // textcat(text, text): the `||` program (both strict).
                        if (n.func == .builtin_immutable and functions_builtin.of(n) == .textcat) {
                            const left = n.b;
                            if (left == none) return false;
                            const right = pool.nodes[left].next;
                            if (right == none or pool.nodes[right].next != none) return false;
                            for ([_]u16{ left, right }) |side| switch (pool.nodes[side].ty) {
                                .text, .varchar, .bpchar => {},
                                else => return false,
                            };
                            if (!self.emit(pool, source, left, depth, nesting + 1) or !self.emit(pool, source, right, depth, nesting + 1)) return false;
                            depth.* -= 1;
                            return self.push(.{ .tag = .concat, .ty = .text });
                        }
                        // B11 wave 7: btrim / ltrim / rtrim of one argument
                        // and md5(text).
                        if (n.func == .btrim or n.func == .ltrim or n.func == .rtrim or
                            (n.func == .builtin_immutable and functions_builtin.of(n) == .md5))
                        {
                            const argument = n.b;
                            if (argument == none or pool.nodes[argument].next != none) return false;
                            switch (pool.nodes[argument].ty) {
                                .text, .varchar, .bpchar => {},
                                else => return false,
                            }
                            if (!self.emit(pool, source, argument, depth, nesting + 1)) return false;
                            if (n.func == .builtin_immutable) return self.push(.{ .tag = .md5, .ty = .text });
                            return self.push(.{ .tag = .trim, .ty = .text, .arg = switch (n.func) {
                                .btrim => 0,
                                .ltrim => 1,
                                else => 2,
                            } });
                        }
                        const tag: Tag = switch (n.func) {
                            .lower => .lower,
                            .upper => .upper,
                            else => return false,
                        };
                        const argument = n.b;
                        if (argument == none or pool.nodes[argument].next != none) return false;
                        switch (pool.nodes[argument].ty) {
                            .text, .varchar, .bpchar => {},
                            else => return false,
                        }
                        // The ctype of the input collation (collations lane):
                        // C maps ASCII only; conflicting ones raise 42P22 when
                        // the evaluator runs, so they compile to no program.
                        const ascii = switch (n.input_ctype) {
                            .utf8 => false,
                            .c => true,
                            // pg_c_utf8's mapping runs in the evaluator.
                            .indeterminate, .builtin_utf8, .unicode_fast => return false,
                        };

                        if (!self.emit(pool, source, argument, depth, nesting + 1)) return false;
                        return self.push(.{ .tag = tag, .ty = .text, .arg = @intFromBool(ascii) });
                    },
                    .coalesce => {
                        if (!keyType(n.ty)) return false;
                        var jumps: [stack_capacity * 4]u8 = undefined;
                        var jump_count: usize = 0;
                        var item = n.b;
                        const base = depth.*;
                        while (item != none) : (item = pool.nodes[item].next) {
                            // A narrower numeric argument (`coalesce(bigint_col,
                            // 0)`: the binder leaves the 0 an integer) widens
                            // to the result type, as the evaluator does.
                            const item_ty = pool.nodes[item].ty;
                            const widened = item_ty != n.ty and pool.nodes[item].kind != .null_literal;
                            if (widened and (!arithmeticType(n.ty) or numericRank(item_ty, n.ty) != n.ty)) return false;
                            if (!self.emit(pool, source, item, depth, nesting + 1) or depth.* != base + 1) return false;
                            if (widened and !self.push(.{ .tag = .cast, .from = item_ty, .ty = n.ty, .typmod = -1 })) return false;
                            if (pool.nodes[item].next == none) break;
                            if (jump_count == jumps.len) return false;
                            jumps[jump_count] = self.out.len;
                            jump_count += 1;
                            if (!self.push(.{ .tag = .skip_present })) return false;
                            depth.* -= 1;
                        }
                        if (depth.* != base + 1) return false;
                        for (jumps[0..jump_count]) |at| self.out.ops[at].arg = self.out.len;
                        return true;
                    },
                    else => return false,
                }
            }
        };
    };
}
