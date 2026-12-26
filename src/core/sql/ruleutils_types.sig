//! Type resolution for the deparser (B11 wave 6, catalog lane): the subset
//! of PostgreSQL's parse_coerce.c, parse_oper.c and parse_func.c that
//! decides which implicit casts a stored expression carries, so that
//! ruleutils.sig prints them as PostgreSQL 18 does (`(1)::numeric`,
//! `(code)::text`, `'x'::text`). Types are PostgreSQL type OIDs.
//!
//! Implicit casts and type categories are PostgreSQL 18's pg_cast
//! (castcontext 'i') and pg_type rows for the built-in types this engine
//! implements. Operators are operator_catalog.sig plus the LIKE / ILIKE
//! family; functions are the built-ins listed below. Candidate selection is
//! func_select_candidate: exact matches, then preferred types, then the
//! unknown-literal category rules, then the "unknown = known" rule.
const types = @import("types.sig");
const operator_catalog = @import("operator_catalog.sig");

pub const BOOL: u32 = 16;
pub const BYTEA: u32 = 17;
pub const CHAR: u32 = 18;
pub const NAME: u32 = 19;
pub const INT8: u32 = 20;
pub const INT2: u32 = 21;
pub const INT4: u32 = 23;
pub const REGPROC: u32 = 24;
pub const TEXT: u32 = 25;
pub const OID: u32 = 26;
pub const JSON: u32 = 114;
pub const XML: u32 = 142;
pub const PG_NODE_TREE: u32 = 194;
pub const FLOAT4: u32 = 700;
pub const FLOAT8: u32 = 701;
pub const UNKNOWN: u32 = 705;
pub const MONEY: u32 = 790;
pub const INET: u32 = 869;
pub const CIDR: u32 = 650;
pub const BPCHAR: u32 = 1042;
pub const VARCHAR: u32 = 1043;
pub const DATE: u32 = 1082;
pub const TIME: u32 = 1083;
pub const TIMESTAMP: u32 = 1114;
pub const TIMESTAMPTZ: u32 = 1184;
pub const INTERVAL: u32 = 1186;
pub const TIMETZ: u32 = 1266;
pub const BIT: u32 = 1560;
pub const VARBIT: u32 = 1562;
pub const NUMERIC: u32 = 1700;
pub const REGCLASS: u32 = 2205;
pub const REGTYPE: u32 = 2206;
pub const RECORD: u32 = 2249;
pub const ANYARRAY: u32 = 2277;
pub const ANYELEMENT: u32 = 2283;
pub const UUID: u32 = 2950;
pub const JSONB: u32 = 3802;
pub const JSONPATH: u32 = 4072;
pub const REGNAMESPACE: u32 = 4089;
pub const REGPROCEDURE: u32 = 2202;
pub const REGROLE: u32 = 4096;
/// "any" (pg_proc's VARIADIC "any"); never an expression's type.
pub const ANY: u32 = 2276;

/// TypeCategory and typispreferred.
pub fn category(oid: u32) u8 {
    return switch (oid) {
        BOOL => 'B',
        INT2, INT4, INT8, NUMERIC, FLOAT4, FLOAT8, OID, REGPROC, REGCLASS, REGTYPE, REGNAMESPACE, REGROLE, MONEY => 'N',
        TEXT, VARCHAR, BPCHAR, NAME => 'S',
        DATE, TIME, TIMESTAMP, TIMESTAMPTZ, TIMETZ => 'D',
        INTERVAL => 'T',
        BIT, VARBIT => 'V',
        INET, CIDR => 'I',
        UNKNOWN => 'X',
        CHAR, PG_NODE_TREE => 'Z',
        ANYARRAY, ANYELEMENT, RECORD, ANY => 'P',
        else => if (arrayElement(oid) != null) 'A' else 'U',
    };
}

pub fn preferred(oid: u32) bool {
    return switch (oid) {
        BOOL, FLOAT8, OID, TEXT, TIMESTAMPTZ, INTERVAL, VARBIT, INET => true,
        else => false,
    };
}

fn isPreferredType(slot_category: u8, oid: u32) bool {
    return category(oid) == slot_category and preferred(oid);
}

/// The element type of an array type OID (null for a non-array).
pub fn arrayElement(oid: u32) ?u32 {
    const data_type = types.typeFromOid(oid) orelse return null;
    const element = types.elementData(data_type) orelse return null;
    return types.typeOid(element);
}

pub fn arrayOf(element: u32) ?u32 {
    const data_type = types.typeFromOid(element) orelse return null;
    const array = types.arrayData(data_type) orelse return null;
    return types.typeOid(array);
}

pub const Method = enum { none, function, binary };

/// pg_cast with castcontext 'i' (implicit) among the built-in types, plus
/// the binary-coercible length self-casts.
pub fn implicitCast(source: u32, target: u32) Method {
    if (source == target) return .binary;
    return switch (source) {
        CHAR => if (target == TEXT) .function else .none,
        NAME => if (target == TEXT) .function else .none,
        INT8 => switch (target) {
            REGPROC, OID, FLOAT4, FLOAT8, NUMERIC, REGCLASS, REGTYPE, REGNAMESPACE, REGPROCEDURE, REGROLE => .function,
            else => .none,
        },
        INT2 => switch (target) {
            INT8, INT4, REGPROC, OID, FLOAT4, FLOAT8, NUMERIC, REGCLASS, REGTYPE, REGNAMESPACE, REGPROCEDURE, REGROLE => .function,
            else => .none,
        },
        INT4 => switch (target) {
            INT8, FLOAT4, FLOAT8, NUMERIC => .function,
            REGPROC, OID, REGCLASS, REGTYPE, REGNAMESPACE, REGPROCEDURE, REGROLE => .binary,
            else => .none,
        },
        REGPROC => if (target == OID or target == REGPROCEDURE) .binary else .none,
        TEXT => switch (target) {
            NAME, REGCLASS => .function,
            BPCHAR, VARCHAR => .binary,
            else => .none,
        },
        OID => switch (target) {
            REGPROC, REGCLASS, REGTYPE, REGNAMESPACE, REGPROCEDURE, REGROLE => .binary,
            else => .none,
        },
        PG_NODE_TREE => if (target == TEXT) .binary else .none,
        CIDR => if (target == INET) .binary else .none,
        FLOAT4 => if (target == FLOAT8) .function else .none,
        BPCHAR => switch (target) {
            NAME, TEXT, VARCHAR => .function,
            else => .none,
        },
        VARCHAR => switch (target) {
            NAME, REGCLASS => .function,
            TEXT, BPCHAR => .binary,
            else => .none,
        },
        DATE => if (target == TIMESTAMP or target == TIMESTAMPTZ) .function else .none,
        TIME => if (target == INTERVAL or target == TIMETZ) .function else .none,
        TIMESTAMP => if (target == TIMESTAMPTZ) .function else .none,
        BIT => if (target == VARBIT) .binary else .none,
        VARBIT => if (target == BIT) .binary else .none,
        NUMERIC => if (target == FLOAT4 or target == FLOAT8) .function else .none,
        REGCLASS, REGTYPE, REGNAMESPACE, REGROLE => if (target == OID) .binary else .none,
        REGPROCEDURE => if (target == OID or target == REGPROC) .binary else .none,
        else => .none,
    };
}

/// The node an explicit cast becomes: a function cast (FuncExpr), a
/// binary-coercible relabel (RelabelType) or an I/O conversion
/// (CoerceViaIO); deparse treats the last two alike.
pub fn castMethod(source: u32, target: u32) Method {
    const implicit = implicitCast(source, target);
    if (implicit != .none) return implicit;
    const by_function = switch (source) {
        NUMERIC => target == INT2 or target == INT4 or target == INT8,
        INT8 => target == INT2 or target == INT4,
        INT4 => target == INT2 or target == BOOL or target == CHAR,
        FLOAT4, FLOAT8 => target == INT2 or target == INT4 or target == INT8 or target == NUMERIC or target == FLOAT4,
        BOOL => target == INT4,
        TIMESTAMP => target == DATE or target == TIME,
        TIMESTAMPTZ => target == DATE or target == TIME or target == TIMESTAMP or target == TIMETZ,
        INTERVAL => target == TIME,
        TIMETZ => target == TIME,
        else => false,
    };
    return if (by_function) .function else .binary;
}

/// can_coerce_type for one argument: unknown literals coerce to anything,
/// polymorphic parameters accept their family.
pub fn canCoerce(source: u32, target: u32) bool {
    if (source == target or source == UNKNOWN) return true;
    switch (target) {
        ANY, ANYELEMENT => return true,
        ANYARRAY => return category(source) == 'A',
        else => {},
    }
    return implicitCast(source, target) != .none;
}

/// The operator family the deparser resolves: operator_catalog.sig and
/// LIKE / ILIKE, which the binder evaluates through its own nodes.
pub const Operator = struct { name: []const u8, left: u32, right: u32, result: u32 };

const like_operators = [_]Operator{
    .{ .name = "~~", .left = TEXT, .right = TEXT, .result = BOOL },
    .{ .name = "~~", .left = NAME, .right = TEXT, .result = BOOL },
    .{ .name = "~~", .left = BPCHAR, .right = TEXT, .result = BOOL },
    .{ .name = "~~", .left = BYTEA, .right = BYTEA, .result = BOOL },
    .{ .name = "!~~", .left = TEXT, .right = TEXT, .result = BOOL },
    .{ .name = "!~~", .left = NAME, .right = TEXT, .result = BOOL },
    .{ .name = "!~~", .left = BPCHAR, .right = TEXT, .result = BOOL },
    .{ .name = "!~~", .left = BYTEA, .right = BYTEA, .result = BOOL },
    .{ .name = "~~*", .left = TEXT, .right = TEXT, .result = BOOL },
    .{ .name = "~~*", .left = NAME, .right = TEXT, .result = BOOL },
    .{ .name = "~~*", .left = BPCHAR, .right = TEXT, .result = BOOL },
    .{ .name = "!~~*", .left = TEXT, .right = TEXT, .result = BOOL },
    .{ .name = "!~~*", .left = NAME, .right = TEXT, .result = BOOL },
    .{ .name = "!~~*", .left = BPCHAR, .right = TEXT, .result = BOOL },
};

fn operatorAt(index: usize) Operator {
    if (index < operator_catalog.operators.len) {
        const op = operator_catalog.operators[index];
        return .{ .name = op.name, .left = op.left, .right = op.right, .result = op.result };
    }
    return like_operators[index - operator_catalog.operators.len];
}

const operator_count = operator_catalog.operators.len + like_operators.len;

pub const max_arguments = 8;

/// A candidate signature (operator or function).
pub const Signature = struct {
    args: [max_arguments]u32 = @splat(0),
    count: usize = 0,
    result: u32 = 0,
    /// A polymorphic result: the type of the first polymorphic argument.
    polymorphic: bool = false,
    variadic: bool = false,
};

const max_candidates = 64;

const Candidates = struct {
    items: [max_candidates]Signature = undefined,
    len: usize = 0,

    fn add(self: *Candidates, signature: Signature) bool {
        if (self.len == max_candidates) return false;
        self.items[self.len] = signature;
        self.len += 1;
        return true;
    }
};

/// oper_select_candidate / func_select_candidate over `inputs`.
fn select(candidates: *Candidates, inputs: []const u32) ?Signature {
    if (candidates.len == 0) return null;
    if (candidates.len == 1) return candidates.items[0];
    const count = inputs.len;
    var unknowns: usize = 0;
    for (inputs) |input| unknowns += @intFromBool(input == UNKNOWN);
    // Most exact matches.
    keepBest(candidates, inputs, false);
    if (candidates.len == 1) return candidates.items[0];
    // Most exact-or-preferred matches.
    keepBest(candidates, inputs, true);
    if (candidates.len == 1) return candidates.items[0];
    if (unknowns == 0) return null;
    // Unknown literals: the candidates' categories at each unknown slot.
    var slot_category: [max_arguments]u8 = @splat(0);
    var slot_preferred: [max_arguments]bool = @splat(false);
    var resolved = true;
    for (0..count) |slot| {
        if (inputs[slot] != UNKNOWN) continue;
        var conflict = false;
        for (candidates.items[0..candidates.len]) |*candidate| {
            const current = candidate.args[slot];
            const current_category = category(current);
            if (slot_category[slot] == 0) {
                slot_category[slot] = current_category;
                slot_preferred[slot] = preferred(current);
            } else if (current_category == slot_category[slot]) {
                slot_preferred[slot] = slot_preferred[slot] or preferred(current);
            } else if (current_category == 'S') {
                slot_category[slot] = 'S';
                slot_preferred[slot] = preferred(current);
            } else conflict = true;
        }
        if (conflict and slot_category[slot] != 'S') {
            resolved = false;
            break;
        }
    }
    if (resolved) {
        var kept: usize = 0;
        for (candidates.items[0..candidates.len]) |candidate| {
            var keep = true;
            for (0..count) |slot| {
                if (inputs[slot] != UNKNOWN) continue;
                const current = candidate.args[slot];
                if (category(current) != slot_category[slot] or (slot_preferred[slot] and !preferred(current))) keep = false;
            }
            if (keep) {
                candidates.items[kept] = candidate;
                kept += 1;
            }
        }
        if (kept != 0) candidates.len = kept;
        if (candidates.len == 1) return candidates.items[0];
    }
    // Some inputs unknown, the known ones all one type: assume the
    // unknowns are that type too.
    if (unknowns < count) {
        var known: u32 = UNKNOWN;
        for (inputs) |input| {
            if (input == UNKNOWN) continue;
            if (known == UNKNOWN) known = input else if (known != input) {
                known = UNKNOWN;
                break;
            }
        }
        if (known != UNKNOWN) {
            var found: ?Signature = null;
            var matches: usize = 0;
            for (candidates.items[0..candidates.len]) |candidate| {
                var all = true;
                for (candidate.args[0..count]) |arg| all = all and canCoerce(known, arg);
                if (all) {
                    found = candidate;
                    matches += 1;
                }
            }
            if (matches == 1) return found;
        }
    }
    return null;
}

fn keepBest(candidates: *Candidates, inputs: []const u32, allow_preferred: bool) void {
    var best: usize = 0;
    var kept: usize = 0;
    for (candidates.items[0..candidates.len]) |candidate| {
        var matches: usize = 0;
        for (inputs, 0..) |input, slot| {
            if (input == UNKNOWN) continue;
            if (candidate.args[slot] == input or (allow_preferred and isPreferredType(category(input), candidate.args[slot]))) matches += 1;
        }
        if (kept == 0 or matches > best) {
            best = matches;
            candidates.items[0] = candidate;
            kept = 1;
        } else if (matches == best) {
            candidates.items[kept] = candidate;
            kept += 1;
        }
    }
    candidates.len = kept;
}

/// The operator `name` chosen for (left, right) (left 0: prefix).
pub fn operator(name: []const u8, left: u32, right: u32) ?Signature {
    // binary_oper_exact: an exact match, or with one unknown input the
    // other input's type on both sides.
    var exact_left = left;
    var exact_right = right;
    if (left == UNKNOWN and right != UNKNOWN) exact_left = right;
    if (right == UNKNOWN and left != UNKNOWN and left != 0) exact_right = left;
    var candidates: Candidates = .{};
    for (0..operator_count) |index| {
        const op = operatorAt(index);
        if (!same(op.name, name) or (op.left == 0) != (left == 0)) continue;
        if (op.left == exact_left and op.right == exact_right) return signature2(op);
    }
    for (0..operator_count) |index| {
        const op = operatorAt(index);
        if (!same(op.name, name) or (op.left == 0) != (left == 0)) continue;
        if (left != 0 and !canCoerce(left, op.left)) continue;
        if (!canCoerce(right, op.right)) continue;
        if (!candidates.add(signature2(op))) return null;
    }
    const inputs = [_]u32{ left, right };
    return select(&candidates, if (left == 0) inputs[1..] else &inputs);
}

fn signature2(op: Operator) Signature {
    var out: Signature = .{ .result = op.result };
    if (op.left == 0) {
        out.args[0] = op.right;
        out.count = 1;
    } else {
        out.args[0] = op.left;
        out.args[1] = op.right;
        out.count = 2;
    }
    return out;
}

/// A built-in function signature the deparser resolves.
pub const Function = struct {
    name: []const u8,
    args: []const u32,
    result: u32,
    variadic: bool = false,
    /// The result is the type of the first argument (min, max, ...).
    polymorphic: bool = false,
    /// A VARIADIC "any" function's leading fixed parameters (`args`
    /// holds their types; B11 wave 7: format(text, VARIADIC "any")).
    variadic_from: u8 = 0,
    aggregate: bool = false,
};

pub const functions = [_]Function{
    .{ .name = "lower", .args = &.{TEXT}, .result = TEXT },
    .{ .name = "upper", .args = &.{TEXT}, .result = TEXT },
    .{ .name = "initcap", .args = &.{TEXT}, .result = TEXT },
    .{ .name = "length", .args = &.{TEXT}, .result = INT4 },
    .{ .name = "length", .args = &.{BYTEA}, .result = INT4 },
    .{ .name = "char_length", .args = &.{TEXT}, .result = INT4 },
    .{ .name = "character_length", .args = &.{TEXT}, .result = INT4 },
    .{ .name = "octet_length", .args = &.{TEXT}, .result = INT4 },
    .{ .name = "md5", .args = &.{TEXT}, .result = TEXT },
    .{ .name = "xmlcomment", .args = &.{TEXT}, .result = XML },
    .{ .name = "xmlconcat2", .args = &.{ XML, XML }, .result = XML },
    .{ .name = "xmltext", .args = &.{TEXT}, .result = XML },
    .{ .name = "textcat", .args = &.{ TEXT, TEXT }, .result = TEXT },
    .{ .name = "btrim", .args = &.{TEXT}, .result = TEXT },
    .{ .name = "ltrim", .args = &.{TEXT}, .result = TEXT },
    .{ .name = "rtrim", .args = &.{TEXT}, .result = TEXT },
    .{ .name = "btrim", .args = &.{ TEXT, TEXT }, .result = TEXT },
    .{ .name = "substr", .args = &.{ TEXT, INT4 }, .result = TEXT },
    .{ .name = "substr", .args = &.{ TEXT, INT4, INT4 }, .result = TEXT },
    .{ .name = "replace", .args = &.{ TEXT, TEXT, TEXT }, .result = TEXT },
    .{ .name = "left", .args = &.{ TEXT, INT4 }, .result = TEXT },
    .{ .name = "right", .args = &.{ TEXT, INT4 }, .result = TEXT },
    .{ .name = "repeat", .args = &.{ TEXT, INT4 }, .result = TEXT },
    .{ .name = "concat", .args = &.{ANY}, .result = TEXT, .variadic = true },
    // B11 wave 7 (functions lane): functions_builtin.sig.
    .{ .name = "md5", .args = &.{BYTEA}, .result = TEXT },
    .{ .name = "sha224", .args = &.{BYTEA}, .result = BYTEA },
    .{ .name = "sha256", .args = &.{BYTEA}, .result = BYTEA },
    .{ .name = "sha384", .args = &.{BYTEA}, .result = BYTEA },
    .{ .name = "sha512", .args = &.{BYTEA}, .result = BYTEA },
    .{ .name = "encode", .args = &.{ BYTEA, TEXT }, .result = TEXT },
    .{ .name = "decode", .args = &.{ TEXT, TEXT }, .result = BYTEA },
    .{ .name = "format", .args = &.{TEXT}, .result = TEXT },
    .{ .name = "format", .args = &.{ TEXT, ANY }, .result = TEXT, .variadic = true, .variadic_from = 1 },
    .{ .name = "num_nulls", .args = &.{ANY}, .result = INT4, .variadic = true },
    .{ .name = "num_nonnulls", .args = &.{ANY}, .result = INT4, .variadic = true },
    .{ .name = "quote_nullable", .args = &.{TEXT}, .result = TEXT },
    .{ .name = "json_typeof", .args = &.{JSON}, .result = TEXT },
    .{ .name = "json_array_length", .args = &.{JSON}, .result = INT4 },
    .{ .name = "make_interval", .args = &.{ INT4, INT4, INT4, INT4, INT4, INT4, FLOAT8 }, .result = INTERVAL },
    .{ .name = "random", .args = &.{ INT4, INT4 }, .result = INT4 },
    .{ .name = "random", .args = &.{ INT8, INT8 }, .result = INT8 },
    .{ .name = "random", .args = &.{ NUMERIC, NUMERIC }, .result = NUMERIC },
    .{ .name = "random_normal", .args = &.{ FLOAT8, FLOAT8 }, .result = FLOAT8 },
    .{ .name = "uuidv4", .args = &.{}, .result = UUID },
    .{ .name = "uuidv7", .args = &.{}, .result = UUID },
    .{ .name = "uuidv7", .args = &.{INTERVAL}, .result = UUID },
    .{ .name = "uuid_extract_version", .args = &.{UUID}, .result = INT2 },
    .{ .name = "uuid_extract_timestamp", .args = &.{UUID}, .result = TIMESTAMPTZ },
    .{ .name = "txid_current", .args = &.{}, .result = INT8 },
    .{ .name = "txid_current_if_assigned", .args = &.{}, .result = INT8 },
    .{ .name = "int2larger", .args = &.{ INT2, INT2 }, .result = INT2 },
    .{ .name = "int2smaller", .args = &.{ INT2, INT2 }, .result = INT2 },
    .{ .name = "int4larger", .args = &.{ INT4, INT4 }, .result = INT4 },
    .{ .name = "int4smaller", .args = &.{ INT4, INT4 }, .result = INT4 },
    .{ .name = "int8larger", .args = &.{ INT8, INT8 }, .result = INT8 },
    .{ .name = "int8smaller", .args = &.{ INT8, INT8 }, .result = INT8 },
    .{ .name = "abs", .args = &.{INT2}, .result = INT2 },
    .{ .name = "abs", .args = &.{INT4}, .result = INT4 },
    .{ .name = "abs", .args = &.{INT8}, .result = INT8 },
    .{ .name = "abs", .args = &.{NUMERIC}, .result = NUMERIC },
    .{ .name = "abs", .args = &.{FLOAT4}, .result = FLOAT4 },
    .{ .name = "abs", .args = &.{FLOAT8}, .result = FLOAT8 },
    .{ .name = "round", .args = &.{NUMERIC}, .result = NUMERIC },
    .{ .name = "round", .args = &.{FLOAT8}, .result = FLOAT8 },
    .{ .name = "round", .args = &.{ NUMERIC, INT4 }, .result = NUMERIC },
    .{ .name = "trunc", .args = &.{NUMERIC}, .result = NUMERIC },
    .{ .name = "trunc", .args = &.{FLOAT8}, .result = FLOAT8 },
    .{ .name = "floor", .args = &.{NUMERIC}, .result = NUMERIC },
    .{ .name = "floor", .args = &.{FLOAT8}, .result = FLOAT8 },
    .{ .name = "ceil", .args = &.{NUMERIC}, .result = NUMERIC },
    .{ .name = "ceil", .args = &.{FLOAT8}, .result = FLOAT8 },
    .{ .name = "now", .args = &.{}, .result = TIMESTAMPTZ },
    .{ .name = "clock_timestamp", .args = &.{}, .result = TIMESTAMPTZ },
    .{ .name = "statement_timestamp", .args = &.{}, .result = TIMESTAMPTZ },
    .{ .name = "transaction_timestamp", .args = &.{}, .result = TIMESTAMPTZ },
    .{ .name = "timeofday", .args = &.{}, .result = TEXT },
    .{ .name = "random", .args = &.{}, .result = FLOAT8 },
    .{ .name = "gen_random_uuid", .args = &.{}, .result = UUID },
    .{ .name = "nextval", .args = &.{REGCLASS}, .result = INT8 },
    .{ .name = "currval", .args = &.{REGCLASS}, .result = INT8 },
    .{ .name = "date_trunc", .args = &.{ TEXT, TIMESTAMP }, .result = TIMESTAMP },
    .{ .name = "date_trunc", .args = &.{ TEXT, TIMESTAMPTZ }, .result = TIMESTAMPTZ },
    .{ .name = "date_trunc", .args = &.{ TEXT, INTERVAL }, .result = INTERVAL },
    // `x AT TIME ZONE z` is timezone(z, x), `x AT LOCAL` timezone(x)
    // (parse_expr.c transformAExprOp / transformAtLocal).
    .{ .name = "timezone", .args = &.{ TEXT, TIMESTAMPTZ }, .result = TIMESTAMP },
    .{ .name = "timezone", .args = &.{ TEXT, TIMESTAMP }, .result = TIMESTAMPTZ },
    .{ .name = "timezone", .args = &.{ TEXT, TIMETZ }, .result = TIMETZ },
    .{ .name = "timezone", .args = &.{ INTERVAL, TIMESTAMPTZ }, .result = TIMESTAMP },
    .{ .name = "timezone", .args = &.{ INTERVAL, TIMESTAMP }, .result = TIMESTAMPTZ },
    .{ .name = "timezone", .args = &.{ INTERVAL, TIMETZ }, .result = TIMETZ },
    .{ .name = "timezone", .args = &.{TIMESTAMPTZ}, .result = TIMESTAMP },
    .{ .name = "timezone", .args = &.{TIMESTAMP}, .result = TIMESTAMPTZ },
    .{ .name = "timezone", .args = &.{TIMETZ}, .result = TIMETZ },
    .{ .name = "current_setting", .args = &.{TEXT}, .result = TEXT },
    .{ .name = "current_setting", .args = &.{ TEXT, BOOL }, .result = TEXT },
    .{ .name = "to_char", .args = &.{ TIMESTAMP, TEXT }, .result = TEXT },
    .{ .name = "to_char", .args = &.{ TIMESTAMPTZ, TEXT }, .result = TEXT },
    .{ .name = "to_char", .args = &.{ NUMERIC, TEXT }, .result = TEXT },
    .{ .name = "count", .args = &.{ANY}, .result = INT8, .aggregate = true },
    .{ .name = "sum", .args = &.{INT2}, .result = INT8, .aggregate = true },
    .{ .name = "sum", .args = &.{INT4}, .result = INT8, .aggregate = true },
    .{ .name = "sum", .args = &.{INT8}, .result = NUMERIC, .aggregate = true },
    .{ .name = "sum", .args = &.{NUMERIC}, .result = NUMERIC, .aggregate = true },
    .{ .name = "sum", .args = &.{FLOAT4}, .result = FLOAT4, .aggregate = true },
    .{ .name = "sum", .args = &.{FLOAT8}, .result = FLOAT8, .aggregate = true },
    .{ .name = "sum", .args = &.{INTERVAL}, .result = INTERVAL, .aggregate = true },
    .{ .name = "avg", .args = &.{INT2}, .result = NUMERIC, .aggregate = true },
    .{ .name = "avg", .args = &.{INT4}, .result = NUMERIC, .aggregate = true },
    .{ .name = "avg", .args = &.{INT8}, .result = NUMERIC, .aggregate = true },
    .{ .name = "avg", .args = &.{NUMERIC}, .result = NUMERIC, .aggregate = true },
    .{ .name = "avg", .args = &.{FLOAT8}, .result = FLOAT8, .aggregate = true },
    .{ .name = "min", .args = &.{ANYELEMENT}, .result = ANYELEMENT, .polymorphic = true, .aggregate = true },
    .{ .name = "max", .args = &.{ANYELEMENT}, .result = ANYELEMENT, .polymorphic = true, .aggregate = true },
    .{ .name = "bool_and", .args = &.{BOOL}, .result = BOOL, .aggregate = true },
    .{ .name = "bool_or", .args = &.{BOOL}, .result = BOOL, .aggregate = true },
    .{ .name = "every", .args = &.{BOOL}, .result = BOOL, .aggregate = true },
    .{ .name = "string_agg", .args = &.{ TEXT, TEXT }, .result = TEXT, .aggregate = true },
    .{ .name = "array_agg", .args = &.{ANYELEMENT}, .result = ANYARRAY, .polymorphic = true, .aggregate = true },
    .{ .name = "stddev", .args = &.{INT2}, .result = NUMERIC, .aggregate = true },
    .{ .name = "stddev", .args = &.{INT4}, .result = NUMERIC, .aggregate = true },
    .{ .name = "stddev", .args = &.{INT8}, .result = NUMERIC, .aggregate = true },
    .{ .name = "stddev", .args = &.{NUMERIC}, .result = NUMERIC, .aggregate = true },
    .{ .name = "stddev", .args = &.{FLOAT4}, .result = FLOAT8, .aggregate = true },
    .{ .name = "stddev", .args = &.{FLOAT8}, .result = FLOAT8, .aggregate = true },
    .{ .name = "stddev_pop", .args = &.{INT2}, .result = NUMERIC, .aggregate = true },
    .{ .name = "stddev_pop", .args = &.{INT4}, .result = NUMERIC, .aggregate = true },
    .{ .name = "stddev_pop", .args = &.{INT8}, .result = NUMERIC, .aggregate = true },
    .{ .name = "stddev_pop", .args = &.{NUMERIC}, .result = NUMERIC, .aggregate = true },
    .{ .name = "stddev_pop", .args = &.{FLOAT4}, .result = FLOAT8, .aggregate = true },
    .{ .name = "stddev_pop", .args = &.{FLOAT8}, .result = FLOAT8, .aggregate = true },
    .{ .name = "stddev_samp", .args = &.{INT2}, .result = NUMERIC, .aggregate = true },
    .{ .name = "stddev_samp", .args = &.{INT4}, .result = NUMERIC, .aggregate = true },
    .{ .name = "stddev_samp", .args = &.{INT8}, .result = NUMERIC, .aggregate = true },
    .{ .name = "stddev_samp", .args = &.{NUMERIC}, .result = NUMERIC, .aggregate = true },
    .{ .name = "stddev_samp", .args = &.{FLOAT4}, .result = FLOAT8, .aggregate = true },
    .{ .name = "stddev_samp", .args = &.{FLOAT8}, .result = FLOAT8, .aggregate = true },
    .{ .name = "variance", .args = &.{INT2}, .result = NUMERIC, .aggregate = true },
    .{ .name = "variance", .args = &.{INT4}, .result = NUMERIC, .aggregate = true },
    .{ .name = "variance", .args = &.{INT8}, .result = NUMERIC, .aggregate = true },
    .{ .name = "variance", .args = &.{NUMERIC}, .result = NUMERIC, .aggregate = true },
    .{ .name = "variance", .args = &.{FLOAT4}, .result = FLOAT8, .aggregate = true },
    .{ .name = "variance", .args = &.{FLOAT8}, .result = FLOAT8, .aggregate = true },
    .{ .name = "var_pop", .args = &.{INT2}, .result = NUMERIC, .aggregate = true },
    .{ .name = "var_pop", .args = &.{INT4}, .result = NUMERIC, .aggregate = true },
    .{ .name = "var_pop", .args = &.{INT8}, .result = NUMERIC, .aggregate = true },
    .{ .name = "var_pop", .args = &.{NUMERIC}, .result = NUMERIC, .aggregate = true },
    .{ .name = "var_pop", .args = &.{FLOAT4}, .result = FLOAT8, .aggregate = true },
    .{ .name = "var_pop", .args = &.{FLOAT8}, .result = FLOAT8, .aggregate = true },
    .{ .name = "var_samp", .args = &.{INT2}, .result = NUMERIC, .aggregate = true },
    .{ .name = "var_samp", .args = &.{INT4}, .result = NUMERIC, .aggregate = true },
    .{ .name = "var_samp", .args = &.{INT8}, .result = NUMERIC, .aggregate = true },
    .{ .name = "var_samp", .args = &.{NUMERIC}, .result = NUMERIC, .aggregate = true },
    .{ .name = "var_samp", .args = &.{FLOAT4}, .result = FLOAT8, .aggregate = true },
    .{ .name = "var_samp", .args = &.{FLOAT8}, .result = FLOAT8, .aggregate = true },
    .{ .name = "bit_and", .args = &.{INT2}, .result = INT2, .aggregate = true },
    .{ .name = "bit_and", .args = &.{INT4}, .result = INT4, .aggregate = true },
    .{ .name = "bit_and", .args = &.{INT8}, .result = INT8, .aggregate = true },
    .{ .name = "bit_or", .args = &.{INT2}, .result = INT2, .aggregate = true },
    .{ .name = "bit_or", .args = &.{INT4}, .result = INT4, .aggregate = true },
    .{ .name = "bit_or", .args = &.{INT8}, .result = INT8, .aggregate = true },
    .{ .name = "bit_xor", .args = &.{INT2}, .result = INT2, .aggregate = true },
    .{ .name = "bit_xor", .args = &.{INT4}, .result = INT4, .aggregate = true },
    .{ .name = "bit_xor", .args = &.{INT8}, .result = INT8, .aggregate = true },
    .{ .name = "avg", .args = &.{FLOAT4}, .result = FLOAT8, .aggregate = true },
    .{ .name = "avg", .args = &.{INTERVAL}, .result = INTERVAL, .aggregate = true },
    .{ .name = "string_agg", .args = &.{ BYTEA, BYTEA }, .result = BYTEA, .aggregate = true },
    .{ .name = "any_value", .args = &.{ANYELEMENT}, .result = ANYELEMENT, .polymorphic = true, .aggregate = true },
    .{ .name = "json_agg", .args = &.{ANYELEMENT}, .result = JSON, .aggregate = true },
    .{ .name = "jsonb_agg", .args = &.{ANYELEMENT}, .result = JSONB, .aggregate = true },
    .{ .name = "json_object_agg", .args = &.{ ANY, ANY }, .result = JSON, .aggregate = true },
    .{ .name = "jsonb_object_agg", .args = &.{ ANY, ANY }, .result = JSONB, .aggregate = true },
    .{ .name = "xmlagg", .args = &.{XML}, .result = XML, .aggregate = true },
    .{ .name = "to_json", .args = &.{ANYELEMENT}, .result = JSON },
    .{ .name = "to_jsonb", .args = &.{ANYELEMENT}, .result = JSONB },
};

/// The built-in function `name` chosen for `inputs`.
pub fn function(name: []const u8, inputs: []const u32) ?Function {
    if (inputs.len > max_arguments) return null;
    var candidates: Candidates = .{};
    var indexes: [max_candidates]usize = undefined;
    for (functions, 0..) |candidate, index| {
        if (!same(candidate.name, name)) continue;
        if (candidate.variadic) {
            if (candidates.len == max_candidates) return null;
            indexes[candidates.len] = index;
            if (inputs.len <= candidate.variadic_from) continue;
            var sig: Signature = .{ .count = inputs.len, .result = candidate.result };
            for (sig.args[0..inputs.len], 0..) |*arg, position| arg.* = if (position < candidate.variadic_from) candidate.args[position] else ANY;
            _ = candidates.add(sig);
            continue;
        }
        if (candidate.args.len != inputs.len) continue;
        var fits = true;
        for (candidate.args, inputs) |arg, input| fits = fits and canCoerce(input, arg);
        if (!fits) continue;
        var sig: Signature = .{ .count = inputs.len, .result = candidate.result };
        @memcpy(sig.args[0..inputs.len], candidate.args);
        indexes[candidates.len] = index;
        if (!candidates.add(sig)) return null;
    }
    if (candidates.len == 0) return null;
    // An exact match wins outright.
    for (candidates.items[0..candidates.len], 0..) |candidate, position| {
        var exact = true;
        for (candidate.args[0..inputs.len], inputs) |arg, input| exact = exact and arg == input;
        if (exact) return functions[indexes[position]];
    }
    const chosen = select(&candidates, inputs) orelse return null;
    for (candidates.items[0..candidates.len], 0..) |candidate, position| {
        if (candidate.result != chosen.result) continue;
        if (!std_eql(candidate.args[0..inputs.len], chosen.args[0..inputs.len])) continue;
        // `select` rebuilt the list: find the original row by signature.
        for (functions) |row| {
            if (!same(row.name, name) or row.args.len != inputs.len) continue;
            if (std_eql(row.args, chosen.args[0..inputs.len]) and row.result == chosen.result) return row;
        }
        return functions[indexes[position]];
    }
    return null;
}

fn std_eql(a: []const u32, b: []const u32) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x != y) return false;
    return true;
}

/// select_common_type (CASE, COALESCE, IN lists, UNION columns): the
/// first non-unknown type, preferring a preferred type of its category
/// that every other input coerces to; text when all are unknown.
pub fn commonType(inputs: []const u32) ?u32 {
    var chosen: u32 = UNKNOWN;
    for (inputs) |input| {
        if (input == UNKNOWN) continue;
        if (chosen == UNKNOWN) {
            chosen = input;
            continue;
        }
        if (input == chosen) continue;
        if (category(input) != category(chosen)) return null;
        // Move to a type the current one coerces to but not back,
        // unless the current one is preferred.
        if (!preferred(chosen) and canCoerce(chosen, input) and !canCoerce(input, chosen)) chosen = input;
    }
    if (chosen == UNKNOWN) return TEXT;
    for (inputs) |input| {
        if (!canCoerce(input, chosen)) return null;
    }
    return chosen;
}

fn same(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x != y) return false;
    return true;
}
