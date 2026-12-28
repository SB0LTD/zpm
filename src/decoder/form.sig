//! Answers held to a form while they are written.
//!
//! A JSON schema becomes a small machine that reads an answer byte by byte
//! and knows at each byte whether a valid answer can still come of it. Before
//! a token is chosen, those that the machine would not read are taken out.
//! What the machine reads is always valid; it is a little stricter than the
//! schema where that is simpler (blanks, escapes in names, long numbers).
//!
//! Where a schema has choices that begin alike, the machine is in several
//! places at once: its threads.
const std = @import("std");
const Value = @import("train").json.Value;

const none = std.math.maxInt(u32);
const no_node = std.math.maxInt(u16);
/// Objects and lists inside each other.
pub const most_depth = 32;
const most_threads = 8;
const most_props = 64;
/// Bytes of a name in an object.
const most_name = 200;
/// Tokens longer than this are never offered.
const most_bytes = 120;
/// Longest numbers, in digits: those with limits must be exact.
const digits_bounded = 15;
const digits_free = 18;
const too_deep = 1000;
/// The score of a token that must not be chosen.
pub const never: f32 = -1e30;

const Span = struct { at: u32 = 0, len: u32 = 0 };
const Bounds = struct {
    low: f64 = -std.math.inf(f64),
    high: f64 = std.math.inf(f64),
    /// The limit itself is not allowed.
    open_low: bool = false,
    open_high: bool = false,

    fn there(b: *const Bounds) bool {
        return std.math.isFinite(b.low) or std.math.isFinite(b.high);
    }
    /// m / 10^scale, below zero when `minus`, is too near to zero.
    fn under(b: *const Bounds, minus: bool, m: u64, scale: usize) bool {
        const v = @as(f64, @floatFromInt(m)) / tens[scale];
        return if (minus) -v > b.high or (b.open_high and -v == b.high) else v < b.low or (b.open_low and v == b.low);
    }
    /// It is too far from zero.
    fn over(b: *const Bounds, minus: bool, m: u64, scale: usize) bool {
        const v = @as(f64, @floatFromInt(m)) / tens[scale];
        return if (minus) -v < b.low or (b.open_low and -v == b.low) else v > b.high or (b.open_high and v == b.high);
    }
    /// One of the `count` numbers from `from` on is inside.
    fn meets(b: *const Bounds, minus: bool, from: u64, count: u64, scale: usize) bool {
        if (!b.under(minus, from, scale)) return !b.over(minus, from, scale);
        if (b.under(minus, from + count - 1, scale)) return false;
        var a = from;
        var z = from + count - 1;
        while (a < z) {
            const m = a + (z - a) / 2;
            if (b.under(minus, m, scale)) a = m + 1 else z = m;
        }
        return !b.over(minus, a, scale);
    }
};
const tens = powers: {
    var all: [digits_free + 1]f64 = undefined;
    var x: f64 = 1;
    for (&all) |*to| {
        to.* = x;
        x *= 10;
    }
    break :powers all;
};
fn power(n: usize) u64 {
    var x: u64 = 1;
    for (0..n) |_| x *= 10;
    return x;
}

const TextNode = struct { least: u32 = 0, most: u32 = none, pattern: Span = .{} };
const NumberNode = struct { integral: bool, bounds: Bounds = .{}, below_zero: bool = true };
const ListNode = struct {
    /// Those with a place of their own, then all others.
    first: Span = .{},
    rest: u16 = no_node,
    least: u32 = 0,
    most: u32 = none,
};
const ObjectNode = struct {
    names: Span = .{},
    must: u64 = 0,
    extra: u16 = no_node,
    /// These come before all others.
    first: u64 = 0,
    /// A tool call: the tool that is named says what its arguments are.
    call: bool = false,

    fn allows(o: *const ObjectNode, seen: u64, i: usize) bool {
        const bit = @as(u64, 1) << @intCast(i);
        return seen & bit == 0 and (o.first & bit != 0 or o.first & ~seen == 0);
    }
};
/// How a model writes a call after its mark: an object with "arguments",
/// a list of such, or an object with "parameters".
pub const Way = enum { one, list, parameters };
/// Values one after another, and with `again` all of them once more after ";".
const RowNode = struct { parts: Span, again: bool = false };
const Node = union(enum) {
    /// One of several, by `links`.
    choice: Span,
    /// One of some values written out, sorted.
    words: Span,
    text: TextNode,
    number: NumberNode,
    list: ListNode,
    object: ObjectNode,
    row: RowNode,
};
const Prop = struct { text: Span, node: u16 };
/// One sign of a pattern: which ones, may it be left out, may it come again.
const Atom = struct {
    set: u128 = 0,
    /// Also all signs beyond ASCII.
    rest: bool = false,
    skip: bool = false,
    again: bool = false,
    /// Signs from here to the end of the pattern.
    least: u32 = 0,
    most: u32 = 0,

    fn has(a: *const Atom, c: u8) bool {
        return if (c < 0x80) (a.set >> @as(u7, @intCast(c))) & 1 != 0 else a.rest;
    }
};
const Kind = enum { string, number, integer, boolean, null, array, object };
const Kinds = std.EnumSet(Kind);
const Word = enum {
    title,
    description,
    default,
    examples,
    example,
    deprecated,
    readOnly,
    writeOnly,
    @"$schema",
    @"$id",
    @"$comment",
    @"$defs",
    definitions,
    // From here on they say what a value may be.
    type,
    @"enum",
    @"const",
    properties,
    required,
    additionalProperties,
    items,
    prefixItems,
    minItems,
    maxItems,
    uniqueItems,
    minLength,
    maxLength,
    pattern,
    format,
    minimum,
    maximum,
    exclusiveMinimum,
    exclusiveMaximum,
    @"$ref",
    allOf,
    anyOf,
    oneOf,
};
const Words = std.EnumSet(Word);

pub const Error = error{Refused};

pub const Form = struct {
    nodes: [1024]Node = undefined,
    node_count: usize = 0,
    /// Objects and lists that a value has at least, itself included.
    levels: [1024]u16 = undefined,
    links: [2048]u16 = undefined,
    link_count: usize = 0,
    spans: [1024]Span = undefined,
    span_count: usize = 0,
    props: [1024]Prop = undefined,
    prop_count: usize = 0,
    atoms: [512]Atom = undefined,
    atom_count: usize = 0,
    bytes: [64 << 10]u8 = undefined,
    byte_count: usize = 0,
    root: u16 = no_node,
    tools: [128]Prop = undefined,
    tool_count: usize = 0,
    bare: [128]u16 = undefined,
    /// A call of one of the tools, for each `Way`.
    calls: [3]u16 = @splat(no_node),
    /// The mark after a call that is written `Way.one`.
    closing: u16 = no_node,
    /// Tells its masks from those of others.
    serial: u64 = 0,

    // While it is made.
    top: Value = .{},
    free: ?u16 = null,
    refs: [256]struct { name: []const u8, node: u16 } = undefined,
    ref_count: usize = 0,
    strict: [128]u16 = undefined,
    strict_count: usize = 0,
    room: [8192]u8 = undefined,
    tool: []const u8 = "",
    why: [400]u8 = undefined,
    why_len: usize = 0,

    pub fn problem(f: *const Form) []const u8 {
        return f.why[0..f.why_len];
    }
    fn no(f: *Form, comptime format: []const u8, args: anytype) Error {
        const in_tool = f.tool.len > 0;
        const head = std.fmt.bufPrint(&f.why, "{s}{s}{s}", .{ if (in_tool) "the parameters of the tool \"" else "this form can not be kept to: ", f.tool[0..@min(f.tool.len, 64)], if (in_tool) "\" can not be kept to: " else "" }) catch unreachable;
        const tail = std.fmt.bufPrint(f.why[head.len..], format, args) catch f.why[head.len..];
        f.why_len = head.len + tail.len;
        // Parts of names may have been cut inside a sign.
        for (f.why[0..f.why_len]) |*c| if (c.* < 0x20 or c.* >= 0x7f) {
            c.* = '?';
        };
        return error.Refused;
    }

    // ── From a schema ───────────────────────────────────────────────────

    pub fn reset(f: *Form) void {
        const serial = f.serial + 1;
        inline for (.{ "node_count", "link_count", "span_count", "prop_count", "atom_count", "byte_count", "tool_count", "ref_count", "strict_count", "why_len" }) |name| @field(f, name) = 0;
        f.root = no_node;
        f.free = null;
        f.tool = "";
        f.serial = serial;
    }
    /// `raw` is a schema, or {"type":"json_object"} for an object of any kind.
    pub fn open(f: *Form, raw: []const u8) Error!void {
        const v = Value.parse(raw);
        if (!v.isObject()) return f.no("a form is a JSON schema in an object", .{});
        f.top = v;
        f.root = if (v.get("type").is("json_object")) try f.openObject() else try f.compile(v, 0);
        try f.settle(f.root);
    }
    /// Calls of the tools in the request's list. `held`: also what a tool is
    /// given must fit its parameters; else it is any object.
    pub fn openTools(f: *Form, raw: []const u8, held: bool) Error!void {
        var names: [128]Value = undefined;
        var it = Value.parse(raw).items();
        while (it.next()) |t| {
            const inner = t.get("function");
            const v = if (inner.there()) inner else t;
            f.tool = v.get("name").word();
            if (f.tool.len == 0 or f.tool.len > Watch.most) return f.no("a tool needs a name of at most {d} letters", .{Watch.most});
            if (f.tool_count == f.tools.len) return f.no("there are more than {d} tools", .{f.tools.len});
            f.top = v.get("parameters");
            f.ref_count = 0;
            const i = if (held and f.top.there()) try f.compile(f.top, 0) else try f.openObject();
            if (f.nodes[i] != .object) return f.no("they must be an object", .{});
            const name = try f.nameOf(v.get("name"));
            if (f.toolNamed(f.textOf(name)) != null) return f.no("there are two tools of this name", .{});
            names[f.tool_count] = v.get("name");
            // What a call without a mark has after its name: with its end.
            const brace = try f.literals(&.{.{ .raw = "}" }});
            f.bare[f.tool_count] = try f.add(.{ .row = .{ .parts = try f.addLinks(&.{ i, brace }) } });
            f.tools[f.tool_count] = .{ .text = name, .node = i };
            f.tool_count += 1;
            try f.settle(i);
            // A call puts it into an object, in a list.
            if (f.levels[i] > most_depth - 2) return f.no("they are nested too deep", .{});
        }
        f.tool = "";
        if (f.tool_count == 0) return f.no("the list of tools is empty", .{});
        const name = try f.literals(names[0..f.tool_count]);
        const any = try f.openObject();
        const one = try f.callOf("arguments", any, name);
        f.closing = try f.literals(&.{.{ .raw = "</tool_call>" }});
        f.calls[@backingInt(Way.one)] = try f.add(.{ .row = .{ .parts = try f.addLinks(&.{ one, f.closing }) } });
        const other = try f.callOf("parameters", any, name);
        f.calls[@backingInt(Way.parameters)] = try f.add(.{ .row = .{ .parts = try f.addLinks(&.{other}), .again = true } });
        const list = try f.add(.{ .list = .{ .rest = one, .least = 1 } });
        f.calls[@backingInt(Way.list)] = list;
        try f.settle(list);
    }
    fn callOf(f: *Form, key: []const u8, any: u16, name: u16) Error!u16 {
        if (f.props.len - f.prop_count < 2) return f.no("it is too large", .{});
        const given: Prop = .{ .text = try f.keep(key), .node = any };
        const named: Prop = .{ .text = try f.keep("name"), .node = name };
        const early = std.mem.lessThan(u8, key, "name");
        f.props[f.prop_count..][0..2].* = if (early) .{ given, named } else .{ named, given };
        f.prop_count += 2;
        return f.add(.{ .object = .{ .names = .{ .at = @intCast(f.prop_count - 2), .len = 2 }, .must = 3, .first = if (early) 2 else 1, .call = true } });
    }
    fn toolNamed(f: *const Form, name: []const u8) ?usize {
        for (f.tools[0..f.tool_count], 0..) |t, i| if (std.mem.eql(u8, f.textOf(t.text), name)) return i;
        return null;
    }

    fn textOf(f: *const Form, s: Span) []const u8 {
        return f.bytes[s.at..][0..s.len];
    }
    fn add(f: *Form, n: Node) Error!u16 {
        if (f.node_count == f.nodes.len) return f.no("it is too large", .{});
        f.nodes[f.node_count] = n;
        f.node_count += 1;
        return @intCast(f.node_count - 1);
    }
    fn addLinks(f: *Form, all: []const u16) Error!Span {
        if (all.len > f.links.len - f.link_count) return f.no("it is too large", .{});
        @memcpy(f.links[f.link_count..][0..all.len], all);
        f.link_count += all.len;
        return .{ .at = @intCast(f.link_count - all.len), .len = @intCast(all.len) };
    }
    fn keep(f: *Form, s: []const u8) Error!Span {
        if (s.len > f.bytes.len - f.byte_count) return f.no("it has too much text", .{});
        @memcpy(f.bytes[f.byte_count..][0..s.len], s);
        f.byte_count += s.len;
        return .{ .at = @intCast(f.byte_count - s.len), .len = @intCast(s.len) };
    }
    /// The text of a JSON string, with only the escapes that it must have:
    /// models write it so.
    fn keepText(f: *Form, v: Value) Error!void {
        const s = v.text(&f.room) catch return f.no("a text in it is broken or too long", .{});
        for (s) |c| {
            var b: [6]u8 = undefined;
            _ = try f.keep(switch (c) {
                '"' => "\\\"",
                '\\' => "\\\\",
                '\n' => "\\n",
                '\r' => "\\r",
                '\t' => "\\t",
                8 => "\\b",
                12 => "\\f",
                0...7, 11, 14...31 => std.fmt.bufPrint(&b, "\\u{x:0>4}", .{c}) catch unreachable,
                else => (&c)[0..1],
            });
        }
    }
    /// A value as a model would write it, without blanks.
    fn keepValue(f: *Form, raw: []const u8) Error!Span {
        const at = f.byte_count;
        var i: usize = 0;
        while (i < raw.len) {
            if (raw[i] != '"') {
                if (!std.ascii.isWhitespace(raw[i])) _ = try f.keep(raw[i..][0..1]);
                i += 1;
                continue;
            }
            var end = i + 1;
            while (raw[end] != '"') end += if (raw[end] == '\\') 2 else 1;
            _ = try f.keep("\"");
            try f.keepText(.{ .raw = raw[i .. end + 1] });
            _ = try f.keep("\"");
            i = end + 1;
        }
        return .{ .at = @intCast(at), .len = @intCast(f.byte_count - at) };
    }

    fn openObject(f: *Form) Error!u16 {
        return f.add(.{ .object = .{ .extra = try f.anything() } });
    }
    fn anything(f: *Form) Error!u16 {
        if (f.free) |i| return i;
        const i = try f.add(.{ .choice = .{} });
        f.free = i;
        const all = [_]u16{
            try f.add(.{ .object = .{ .extra = i } }),
            try f.add(.{ .list = .{ .rest = i } }),
            try f.add(.{ .text = .{} }),
            try f.add(.{ .number = .{ .integral = false } }),
            try f.literals(&.{ .{ .raw = "true" }, .{ .raw = "false" }, .{ .raw = "null" } }),
        };
        f.nodes[i].choice = try f.addLinks(&all);
        return i;
    }
    fn literals(f: *Form, all: []const Value) Error!u16 {
        if (all.len > f.spans.len - f.span_count) return f.no("it lists too many values", .{});
        const list = f.spans[f.span_count..][0..all.len];
        for (all, list) |v, *to| to.* = try f.keepValue(v.raw);
        std.sort.pdq(Span, list, f, struct {
            fn less(form: *Form, a: Span, b: Span) bool {
                return std.mem.lessThan(u8, form.textOf(a), form.textOf(b));
            }
        }.less);
        var n: usize = 0;
        for (list) |s| {
            if (n > 0 and std.mem.eql(u8, f.textOf(s), f.textOf(list[n - 1]))) continue;
            list[n] = s;
            n += 1;
        }
        const at = f.span_count;
        f.span_count += n;
        return f.add(.{ .words = .{ .at = @intCast(at), .len = @intCast(n) } });
    }

    fn compile(f: *Form, v: Value, deep: usize) Error!u16 {
        if (deep > 48) return f.no("its parts are nested too deep", .{});
        if (std.mem.eql(u8, v.raw, "true")) return f.anything();
        if (std.mem.eql(u8, v.raw, "false")) return f.no("a part of it is \"false\", which no value fits", .{});
        if (!v.isObject()) return f.no("each part of a schema must be an object", .{});
        var has: Words = .empty;
        var it = v.members();
        while (it.next()) |m| {
            const name = m.key.word();
            if (std.mem.startsWith(u8, name, "x-")) continue;
            const w = std.meta.stringToEnum(Word, name) orelse return f.no("\"{s}\" is not done here", .{name[0..@min(name.len, 60)]});
            if (@backingInt(w) >= @backingInt(Word.type)) has.insert(w);
        }
        const others = has.count() > 1;
        if (has.contains(.@"$ref")) {
            if (others) return f.no("\"$ref\" together with other rules is not done here", .{});
            return f.refer(v.get("$ref"), deep);
        }
        if (has.contains(.allOf)) {
            var parts = v.get("allOf").items();
            const one = parts.next();
            if (others or one == null or parts.next() != null) return f.no("\"allOf\" is only done with one part and no other rules", .{});
            return f.compile(one.?, deep + 1);
        }
        for ([_]Word{ .anyOf, .oneOf }) |w| if (has.contains(w)) {
            if (others) return f.no("\"{t}\" together with other rules is not done here", .{w});
            return f.choiceOf(v.get(@tagName(w)), w == .oneOf, deep);
        };

        const kinds = try f.kindsOf(v, has);
        if (has.contains(.@"const") or has.contains(.@"enum")) {
            for ([_]Word{ .type, .@"enum", .@"const" }) |w| has.remove(w);
            if (has.count() > 0) return f.no("\"enum\" and \"const\" together with other rules are not done here", .{});
            return f.listed(v, kinds);
        }
        if (kinds.count() == Kinds.full.count() and has.count() <= @intFromBool(has.contains(.type))) return f.anything();
        var all: [8]u16 = undefined;
        var n: usize = 0;
        var each = kinds.iterator();
        while (each.next()) |kind| {
            // Every whole number is a number.
            if (kind == .integer and kinds.contains(.number)) continue;
            all[n] = switch (kind) {
                .string => try f.textNode(v, has),
                .number, .integer => try f.numberNode(v, has, kind == .integer),
                .boolean => try f.literals(&.{ .{ .raw = "true" }, .{ .raw = "false" } }),
                .null => try f.literals(&.{.{ .raw = "null" }}),
                .array => try f.listNode(v, has, deep),
                .object => try f.objectNode(v, has, deep),
            };
            n += 1;
        }
        if (n == 1) return all[0];
        return f.add(.{ .choice = try f.addLinks(all[0..n]) });
    }
    /// By its type, or by the rules it has: those for a kind of value only
    /// make sense when that kind is meant.
    fn kindsOf(f: *Form, v: Value, has: Words) Error!Kinds {
        var out: Kinds = .empty;
        if (has.contains(.type)) {
            const t = v.get("type");
            var it = t.items();
            var one: ?Value = if (t.isArray()) it.next() else t;
            while (one) |x| : (one = if (t.isArray()) it.next() else null) {
                out.insert(std.meta.stringToEnum(Kind, x.word()) orelse return f.no("the type {s} is not known", .{x.raw[0..@min(x.raw.len, 60)]}));
            }
            if (out.count() == 0) return f.no("its list of types is empty", .{});
            return out;
        }
        inline for (.{
            .{ Kind.object, .{ Word.properties, Word.required, Word.additionalProperties } },
            .{ Kind.array, .{ Word.items, Word.prefixItems, Word.minItems, Word.maxItems, Word.uniqueItems } },
            .{ Kind.string, .{ Word.minLength, Word.maxLength, Word.pattern, Word.format } },
            .{ Kind.number, .{ Word.minimum, Word.maximum, Word.exclusiveMinimum, Word.exclusiveMaximum } },
        }) |rule| {
            inline for (rule[1]) |w| if (has.contains(w)) out.insert(rule[0]);
        }
        return if (out.count() == 0) Kinds.full else out;
    }
    /// The values of "enum" or "const" that are of the right kind.
    fn listed(f: *Form, v: Value, kinds: Kinds) Error!u16 {
        var list: Value = .{};
        var only: ?Value = null;
        // (`get` takes null for nothing)
        var it = v.members();
        while (it.next()) |m| if (m.key.is("enum")) {
            list = m.value;
        } else if (m.key.is("const")) {
            only = m.value;
        };
        if (only == null and !list.isArray()) return f.no("\"enum\" must be a list", .{});
        var all: [512]Value = undefined;
        var n: usize = 0;
        var values = list.items();
        while (if (only != null) only else values.next()) |x| {
            const right = switch (x.raw[0]) {
                '"' => kinds.contains(.string),
                '{' => kinds.contains(.object),
                '[' => kinds.contains(.array),
                't', 'f' => kinds.contains(.boolean),
                'n' => kinds.contains(.null),
                else => kinds.contains(.number) or (kinds.contains(.integer) and x.int() != null),
            };
            if (right) {
                if (n == all.len) return f.no("it lists more than {d} values", .{all.len});
                all[n] = x;
                n += 1;
            }
            if (only != null) break;
        }
        if (n == 0) return f.no("its list of values is empty, or none is of the right type", .{});
        return f.literals(all[0..n]);
    }
    fn choiceOf(f: *Form, v: Value, strict: bool, deep: usize) Error!u16 {
        var all: [64]u16 = undefined;
        var n: usize = 0;
        var it = v.items();
        while (it.next()) |x| : (n += 1) {
            if (n == all.len) return f.no("it has more than {d} choices in one place", .{all.len});
            all[n] = try f.compile(x, deep + 1);
        }
        if (n == 0) return f.no("a list of choices is empty", .{});
        const i = try f.add(.{ .choice = try f.addLinks(all[0..n]) });
        if (strict and n > 1) {
            if (f.strict_count == f.strict.len) return f.no("it is too large", .{});
            f.strict[f.strict_count] = i;
            f.strict_count += 1;
        }
        return i;
    }
    fn refer(f: *Form, v: Value, deep: usize) Error!u16 {
        const name = v.word();
        for (f.refs[0..f.ref_count]) |r| if (std.mem.eql(u8, r.name, name)) return r.node;
        const shown = name[0..@min(name.len, 80)];
        if (name.len == 0 or name[0] != '#') return f.no("\"$ref\" only leads to other parts of the same schema, not to \"{s}\"", .{shown});
        if (std.mem.findAny(u8, name, "~%\\") != null) return f.no("the name in \"$ref\" has signs that are not done here: \"{s}\"", .{shown});
        var to = f.top;
        var parts = std.mem.splitScalar(u8, name[1..], '/');
        if (parts.next().?.len > 0) return f.no("\"$ref\" to \"{s}\" is not done here", .{shown});
        while (parts.next()) |part| to = to.get(part);
        if (!to.there()) return f.no("\"$ref\" to \"{s}\" leads nowhere", .{shown});
        if (f.ref_count == f.refs.len) return f.no("it is too large", .{});
        // It is known before it is made, so that it can lead to itself.
        const i = try f.add(.{ .choice = .{} });
        f.refs[f.ref_count] = .{ .name = name, .node = i };
        f.ref_count += 1;
        const it = try f.compile(to, deep + 1);
        f.nodes[i].choice = try f.addLinks(&.{it});
        return i;
    }

    fn countOf(f: *Form, v: Value, has: Words, w: Word, usual: u32) Error!u32 {
        if (!has.contains(w)) return usual;
        const x = v.get(@tagName(w)).int() orelse -1;
        if (x < 0) return f.no("\"{t}\" must be a whole number from 0 on", .{w});
        return @intCast(@min(x, none - 1));
    }
    fn listNode(f: *Form, v: Value, has: Words, deep: usize) Error!u16 {
        if (v.get("uniqueItems").yes(false)) return f.no("\"uniqueItems\" is not done here", .{});
        var out: ListNode = .{ .least = try f.countOf(v, has, .minItems, 0), .most = try f.countOf(v, has, .maxItems, none) };
        var all: [64]u16 = undefined;
        var n: usize = 0;
        var it = v.get("prefixItems").items();
        while (it.next()) |x| : (n += 1) {
            if (n == all.len) return f.no("\"prefixItems\" has more than {d} parts", .{all.len});
            all[n] = try f.compile(x, deep + 1);
        }
        out.first = try f.addLinks(all[0..n]);
        const items = v.get("items");
        if (std.mem.eql(u8, items.raw, "false")) out.most = @min(out.most, @as(u32, @intCast(n))) else out.rest = if (items.there()) try f.compile(items, deep + 1) else try f.anything();
        if (out.least > out.most) return f.no("a list must have more items than it may have", .{});
        return f.add(.{ .list = out });
    }
    fn objectNode(f: *Form, v: Value, has: Words, deep: usize) Error!u16 {
        var all: [most_props]Prop = undefined;
        var n: usize = 0;
        const extra = v.get("additionalProperties");
        var out: ObjectNode = .{};
        if (!std.mem.eql(u8, extra.raw, "false")) out.extra = if (extra.there()) try f.compile(extra, deep + 1) else try f.anything();
        if (has.contains(.properties) and !v.get("properties").isObject()) return f.no("\"properties\" must be an object", .{});
        var it = v.get("properties").members();
        while (it.next()) |m| {
            const name = try f.nameOf(m.key);
            if (find(f, all[0..n], name) != null) return f.no("a property is there twice", .{});
            if (n == all.len) return f.no("an object has more than {d} properties", .{all.len});
            all[n] = .{ .text = name, .node = try f.compile(m.value, deep + 1) };
            n += 1;
        }
        var must = v.get("required").items();
        while (must.next()) |x| {
            const name = try f.nameOf(x);
            if (find(f, all[0..n], name) != null) continue;
            if (out.extra == no_node) return f.no("\"required\" names \"{s}\", but no such property is allowed", .{f.textOf(name)});
            if (n == all.len) return f.no("an object has more than {d} properties", .{all.len});
            all[n] = .{ .text = name, .node = out.extra };
            n += 1;
        }
        std.sort.pdq(Prop, all[0..n], f, struct {
            fn less(form: *Form, a: Prop, b: Prop) bool {
                return std.mem.lessThan(u8, form.textOf(a.text), form.textOf(b.text));
            }
        }.less);
        must = v.get("required").items();
        while (must.next()) |x| out.must |= @as(u64, 1) << @intCast(find(f, all[0..n], try f.nameOf(x)).?);
        if (n > f.props.len - f.prop_count) return f.no("it is too large", .{});
        @memcpy(f.props[f.prop_count..][0..n], all[0..n]);
        out.names = .{ .at = @intCast(f.prop_count), .len = @intCast(n) };
        f.prop_count += n;
        return f.add(.{ .object = out });
    }
    fn nameOf(f: *Form, v: Value) Error!Span {
        if (!v.isString()) return f.no("the name of a property must be a text", .{});
        const at = f.byte_count;
        try f.keepText(v);
        if (f.byte_count - at > most_name) return f.no("the name of a property is too long", .{});
        return .{ .at = @intCast(at), .len = @intCast(f.byte_count - at) };
    }
    fn find(f: *const Form, all: []const Prop, name: Span) ?usize {
        for (all, 0..) |p, i| if (std.mem.eql(u8, f.textOf(p.text), f.textOf(name))) return i;
        return null;
    }

    fn numberNode(f: *Form, v: Value, has: Words, integral: bool) Error!u16 {
        var b: Bounds = .{};
        for ([_]Word{ .minimum, .exclusiveMinimum, .maximum, .exclusiveMaximum }) |w| if (has.contains(w)) {
            const x = v.get(@tagName(w)).float() orelse return f.no("\"{t}\" must be a number", .{w});
            switch (w) {
                .minimum => b.low = x,
                .maximum => b.high = x,
                .exclusiveMinimum => if (x >= b.low) {
                    b.low = x;
                    b.open_low = true;
                },
                else => if (x <= b.high) {
                    b.high = x;
                    b.open_high = true;
                },
            }
        };
        const i = try f.add(.{ .number = .{ .integral = integral, .bounds = b } });
        if (!b.there()) return i;
        var some: [2]bool = @splat(false);
        for (&some, 0..) |*to, minus| for ('0'..'9' + 1) |c| {
            var t: Thread = .{ .now = .{ .mode = .minus, .node = i, .minus = minus == 1 } };
            if (f.numeral(&t, @intCast(c), false)) to.* = true;
        };
        const x = &f.nodes[i].number;
        x.below_zero = some[1] and b.low < 0;
        if (!some[0] and !x.below_zero) return f.no("its limits leave no number of at most {d} digits", .{digits_bounded});
        return i;
    }

    fn textNode(f: *Form, v: Value, has: Words) Error!u16 {
        var out: TextNode = .{ .least = try f.countOf(v, has, .minLength, 0), .most = try f.countOf(v, has, .maxLength, none) };
        if (out.least > out.most) return f.no("a text must be longer than it may be", .{});
        var pattern: []const u8 = "";
        if (has.contains(.pattern)) {
            const p = v.get("pattern");
            if (!p.isString()) return f.no("\"pattern\" must be a text", .{});
            pattern = p.text(&f.room) catch return f.no("its pattern is too long", .{});
        }
        if (has.contains(.format)) {
            const name = v.get("format").word();
            if (!std.mem.eql(u8, name, "uuid") or pattern.len > 0) return f.no("the format \"{s}\" is not done here; a pattern may say the same", .{name[0..@min(name.len, 60)]});
            pattern = "^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$";
        }
        if (pattern.len > 0) {
            out.pattern = try f.patternOf(pattern);
            if (f.closure(&out, 1, 0) == 0) return f.no("the pattern and the lengths of a text leave nothing", .{});
        }
        return f.add(.{ .text = out });
    }

    /// Controls that have no short escape can not be asked for.
    const writable: u128 = ~(@as(u128, 0xffff_ffff) & ~((@as(u128, 1) << 8) | (1 << 9) | (1 << 10) | (1 << 12) | (1 << 13)));
    fn range(from: u8, to: u8) u128 {
        var set: u128 = 0;
        for (from..@as(usize, to) + 1) |c| set |= @as(u128, 1) << @intCast(c);
        return set;
    }
    const numerals = range('0', '9');
    const letters = numerals | range('a', 'z') | range('A', 'Z') | range('_', '_');
    const spaces = range(9, 13) | range(' ', ' ');

    fn addAtom(f: *Form, a: Atom) Error!void {
        if (f.atom_count == f.atoms.len) return f.no("its patterns are too long", .{});
        f.atoms[f.atom_count] = a;
        f.atom_count += 1;
    }
    /// Signs and classes of signs in a row, each with how often it comes. No
    /// groups, no choices.
    fn patternOf(f: *Form, p: []const u8) Error!Span {
        const at = f.atom_count;
        const any: Atom = .{ .set = ~@as(u128, 0), .rest = true, .skip = true, .again = true };
        var i: usize = 0;
        if (p[0] == '^') i = 1 else try f.addAtom(any);
        var closed = false;
        while (i < p.len) {
            if (p[i] == '$' and i + 1 == p.len) {
                closed = true;
                break;
            }
            var a = try f.atomOf(p, &i);
            a.set &= writable;
            if (a.set == 0 and !a.rest) return f.no("a part of the pattern fits no sign", .{});
            var least: usize = 1;
            var most: usize = 1;
            const many = i < p.len and std.mem.findScalar(u8, "*+?{", p[i]) != null;
            if (many) {
                i += 1;
                switch (p[i - 1]) {
                    '*' => {
                        least = 0;
                        most = none;
                    },
                    '+' => most = none,
                    '?' => least = 0,
                    else => {
                        const end = std.mem.findScalarPos(u8, p, i, '}') orelse return f.no("a number in the pattern is not closed", .{});
                        const comma = std.mem.findScalarPos(u8, p[0..end], i, ',') orelse end;
                        least = std.fmt.parseInt(u16, p[i..comma], 10) catch return f.no("a number in the pattern can not be read", .{});
                        most = if (comma == end) least else if (comma + 1 == end) none else std.fmt.parseInt(u16, p[comma + 1 .. end], 10) catch return f.no("a number in the pattern can not be read", .{});
                        if (least > most) return f.no("the numbers in the pattern are the wrong way round", .{});
                        i = end + 1;
                    },
                }
                // The same signs, only as few as possible.
                if (i < p.len and p[i] == '?') i += 1;
            }
            for (0..least -| @intFromBool(most == none)) |_| try f.addAtom(a);
            if (most == none) {
                a.again = true;
                a.skip = least == 0;
                try f.addAtom(a);
            } else {
                a.skip = true;
                for (least..most) |_| try f.addAtom(a);
            }
        }
        if (!closed) try f.addAtom(any);
        const all = f.atoms[at..f.atom_count];
        if (all.len == 0) return f.no("a pattern for an empty text is not done here; \"maxLength\" 0 says the same", .{});
        if (all.len > 63) return f.no("a pattern is longer than 63 signs", .{});
        var least: u32 = 0;
        var most: u32 = 0;
        var n = all.len;
        while (n > 0) {
            n -= 1;
            least += @intFromBool(!all[n].skip);
            most = if (all[n].again or most == none) none else most + 1;
            all[n].least = least;
            all[n].most = most;
        }
        return .{ .at = @intCast(at), .len = @intCast(all.len) };
    }
    fn atomOf(f: *Form, p: []const u8, i: *usize) Error!Atom {
        const c = p[i.*];
        i.* += 1;
        switch (c) {
            '.' => return .{ .set = ~(range('\n', '\n') | range('\r', '\r')), .rest = true },
            '\\' => return .{ .set = try f.escapeOf(p, i, null) },
            '(', ')', '|' => return f.no("groups and choices in a pattern are not done here", .{}),
            '^', '$', '*', '+', '?', '{' => return f.no("the pattern has \"{c}\" where it is not done here", .{c}),
            '[' => {},
            0x80...0xff => return f.no("a pattern may only name signs of ASCII", .{}),
            else => return .{ .set = range(c, c) },
        }
        const not = i.* < p.len and p[i.*] == '^';
        if (not) i.* += 1;
        var set: u128 = 0;
        var classes = false;
        while (true) {
            if (i.* >= p.len) return f.no("a class in the pattern is not closed", .{});
            const from = p[i.*];
            i.* += 1;
            if (from == ']') break;
            if (from >= 0x80) return f.no("a pattern may only name signs of ASCII", .{});
            const before = classes;
            const one = if (from == '\\') try f.escapeOf(p, i, &classes) else range(from, from);
            if (i.* + 1 < p.len and p[i.*] == '-' and p[i.* + 1] != ']') {
                i.* += 1;
                const to = p[i.*];
                i.* += 1;
                const last = if (to == '\\') try f.escapeOf(p, i, &classes) else if (to < 0x80) range(to, to) else 0;
                if (@popCount(one) != 1 or @popCount(last) != 1 or @ctz(one) > @ctz(last) or classes != before) return f.no("a range in the pattern can not be read", .{});
                set |= range(@ctz(one), @ctz(last));
            } else set |= one;
        }
        // What lies beyond ASCII may belong to a class like \w in one
        // program and not in another: then it is left out.
        return .{ .set = if (not) ~set else set, .rest = not and !classes };
    }
    fn escapeOf(f: *Form, p: []const u8, i: *usize, classes: ?*bool) Error!u128 {
        if (i.* >= p.len) return f.no("the pattern ends in a \"\\\"", .{});
        const c = p[i.*];
        i.* += 1;
        const set: ?u128 = switch (c) {
            'd' => numerals,
            'D' => ~numerals,
            'w' => letters,
            'W' => ~letters,
            's' => spaces,
            'S' => ~spaces,
            else => null,
        };
        if (set) |x| {
            if (classes) |to| to.* = true;
            return x;
        }
        return switch (c) {
            't' => range(9, 9),
            'n' => range(10, 10),
            'r' => range(13, 13),
            'f' => range(12, 12),
            'a'...'e', 'g'...'m', 'o'...'q', 'u', 'v', 'x'...'z', 'A'...'Z', '0'...'9', 0x80...0xff => f.no("\"\\{c}\" in a pattern is not done here", .{if (c < 0x80) c else '?'}),
            else => range(c, c),
        };
    }

    /// What only shows once all parts are there.
    fn settle(f: *Form, root: u16) Error!void {
        const nodes = f.nodes[0..f.node_count];
        // A choice that comes back to itself without a sign in between.
        var plain: [1024]bool = undefined;
        for (nodes, plain[0..nodes.len]) |n, *to| to.* = n != .choice;
        var more = true;
        while (more) {
            more = false;
            for (nodes, plain[0..nodes.len]) |n, *to| if (!to.*) {
                to.* = for (f.linked(n.choice)) |i| {
                    if (!plain[i]) break false;
                } else true;
                if (to.*) more = true;
            };
        }
        if (std.mem.findScalar(bool, plain[0..nodes.len], false) != null) return f.no("a \"$ref\" leads to itself", .{});

        @memset(f.levels[0..nodes.len], too_deep);
        more = true;
        while (more) {
            more = false;
            for (0..nodes.len) |i| {
                const x = f.levelsOf(&nodes[i]);
                if (x < f.levels[i]) {
                    f.levels[i] = x;
                    more = true;
                }
            }
        }
        if (f.levels[root] > most_depth) return f.no("a value would never end, or be nested more than {d} deep", .{most_depth});
        for (f.strict[0..f.strict_count]) |i| {
            const all = f.linked(f.nodes[i].choice);
            for (all, 0..) |a, k| for (all[0..k]) |b| {
                if (!f.apart(a, b, 0)) return f.no("a value might fit two choices of a \"oneOf\"; \"anyOf\" is done", .{});
            };
        }
    }
    fn linked(f: *const Form, s: Span) []const u16 {
        return f.links[s.at..][0..s.len];
    }
    fn levelsOf(f: *const Form, n: *const Node) u16 {
        var x: u16 = 0;
        switch (n.*) {
            .words, .text, .number => return 0,
            .choice => |s| {
                x = too_deep;
                for (f.linked(s)) |i| x = @min(x, f.levels[i]);
                return x;
            },
            .row => |*o| for (f.linked(o.parts)) |i| {
                x = @max(x, f.levels[i]);
            },
            .list => |*l| {
                for (f.linked(l.first)[0..@min(l.least, l.first.len)]) |i| x = @max(x, f.levels[i]);
                if (l.least > l.first.len) x = @max(x, f.levels[l.rest]);
            },
            .object => |*o| for (f.props[o.names.at..][0..o.names.len], 0..) |p, i| {
                if ((o.must >> @intCast(i)) & 1 != 0) x = @max(x, f.levels[p.node]);
            },
        }
        return @min(x + 1, too_deep);
    }
    /// No value fits both, for certain.
    fn apart(f: *const Form, a: u16, b: u16, deep: usize) bool {
        if (deep > 6) return false;
        const x = &f.nodes[a];
        const y = &f.nodes[b];
        if (x.* == .choice) return for (f.linked(x.choice)) |i| {
            if (!f.apart(i, b, deep + 1)) break false;
        } else true;
        if (y.* == .choice) return f.apart(b, a, deep);
        if (y.* == .words and x.* != .words) return f.apart(b, a, deep);
        if (x.* == .words) return for (f.spans[x.words.at..][0..x.words.len]) |s| {
            const one = f.textOf(s);
            const same = switch (y.*) {
                .choice, .row => unreachable,
                .words => |o| for (f.spans[o.at..][0..o.len]) |other| {
                    if (std.mem.eql(u8, one, f.textOf(other))) break true;
                } else false,
                .text => one[0] == '"',
                .number => one[0] == '-' or std.ascii.isDigit(one[0]),
                .list => one[0] == '[',
                .object => one[0] == '{',
            };
            if (same) break false;
        } else true;
        if (std.meta.activeTag(x.*) != std.meta.activeTag(y.*)) return true;
        if (x.* != .object) return false;
        return f.tells(&x.object, &y.object, deep) or f.tells(&y.object, &x.object, deep);
    }
    /// A property that `a` must have makes it no `b`.
    fn tells(f: *const Form, a: *const ObjectNode, b: *const ObjectNode, deep: usize) bool {
        const others = f.props[b.names.at..][0..b.names.len];
        for (f.props[a.names.at..][0..a.names.len], 0..) |p, i| if ((a.must >> @intCast(i)) & 1 != 0) {
            const at = find(f, others, p.text) orelse if (b.extra == no_node) return true else continue;
            if (f.apart(p.node, others[at].node, deep + 1)) return true;
        };
        return false;
    }

    // ── Reading ─────────────────────────────────────────────────────────

    fn fits(f: *const Form, depth: u8, node: u16) bool {
        return node != no_node and depth + f.levels[node] <= most_depth;
    }
    /// What the list's next item is.
    fn itemOf(f: *const Form, l: *const ListNode, i: u32) u16 {
        if (i >= l.most) return no_node;
        return if (i < l.first.len) f.links[l.first.at + i] else l.rest;
    }

    fn feed(f: *const Form, t: *const Thread, c: u8, to: *State) void {
        const now = &t.now;
        if (isBlank(c) or (now.mode == .first_item and c == ']') or (now.mode != .value and now.mode != .first_item)) {
            const n = to.put(t) orelse return;
            if (!f.go(n, c, to.loose)) to.n -= 1;
        } else f.begin(t, now.node, c, to);
    }
    fn begin(f: *const Form, t: *const Thread, node: u16, c: u8, to: *State) void {
        if (!f.fits(t.now.depth, node)) return;
        switch (f.nodes[node]) {
            .choice => |s| for (f.linked(s)) |i| f.begin(t, i, c, to),
            .row => |*o| {
                var inner: Thread = undefined;
                inner.copy(t);
                inner.push(node);
                f.begin(&inner, f.links[o.parts.at], c, to);
            },
            else => {
                const n = to.put(t) orelse return;
                n.now.node = node;
                if (!f.start(n, c)) to.n -= 1;
            },
        }
    }
    fn start(f: *const Form, t: *Thread, c: u8) bool {
        const now = &t.now;
        now.blanks = 0;
        switch (f.nodes[now.node]) {
            .choice, .row => unreachable,
            .words => |s| {
                now.mode = .word;
                now.lo = @intCast(s.at);
                now.hi = @intCast(s.at + s.len);
                return f.go(t, c, false);
            },
            .text => |*x| {
                now.mode = .text;
                if (x.pattern.len > 0) now.set = f.closure(x, 1, 0);
                return c == '"';
            },
            .number => |*x| {
                now.mode = .minus;
                if (c != '-') return f.go(t, c, false);
                now.minus = true;
                return x.below_zero;
            },
            .list => |*l| {
                if (c != '[') return false;
                t.push(now.node);
                now.mode = .first_item;
                now.node = f.itemOf(l, 0);
                return true;
            },
            .object => {
                if (c != '{') return false;
                t.push(now.node);
                now.mode = .first_key;
                return true;
            },
        }
    }
    /// A value is complete.
    fn ended(f: *const Form, t: *Thread) void {
        const depth = t.now.depth;
        t.now = .{ .mode = if (depth == 0) .end else .after, .depth = depth };
        if (depth == 0) return;
        const frame = &t.frames[depth - 1];
        switch (f.nodes[frame.node]) {
            // Beyond what counts all states are the same one.
            .list => |*l| if (l.most != none or frame.count < @max(l.least, l.first.len)) {
                frame.count += 1;
            },
            .row => |*o| {
                frame.count += 1;
                if (frame.count < o.parts.len) {
                    t.now.mode = .value;
                    t.now.node = f.links[o.parts.at + frame.count];
                } else if (!o.again) {
                    t.now.depth -= 1;
                    f.ended(t);
                }
            },
            else => {},
        }
    }
    fn shut(f: *const Form, t: *Thread) bool {
        t.now.depth -= 1;
        f.ended(t);
        return true;
    }
    fn canName(f: *const Form, t: *const Thread) bool {
        const frame = &t.frames[t.now.depth - 1];
        const o = &f.nodes[frame.node].object;
        return f.fits(t.now.depth, o.extra) or f.wanted(t, o, o.names.at, o.names.at + o.names.len);
    }
    /// One of these names is still to be written.
    fn wanted(f: *const Form, t: *const Thread, o: *const ObjectNode, lo: usize, hi: usize) bool {
        const seen = t.frames[t.now.depth - 1].seen;
        return for (f.props[lo..hi], lo..) |p, i| {
            if (o.allows(seen, i - o.names.at) and f.fits(t.now.depth, p.node)) break true;
        } else false;
    }
    /// Leaves those of lo..hi that go on with `c`.
    fn narrow(f: *const Form, all: anytype, now: *Now, c: u8) void {
        while (now.lo < now.hi and !f.goesOn(all[now.lo], now.at, c)) now.lo += 1;
        while (now.lo < now.hi and !f.goesOn(all[now.hi - 1], now.at, c)) now.hi -= 1;
    }
    fn goesOn(f: *const Form, x: anytype, at: u16, c: u8) bool {
        const s = f.textOf(if (@TypeOf(x) == Prop) x.text else x);
        return s.len > at and s[at] == c;
    }

    fn go(f: *const Form, t: *Thread, c: u8, loose: bool) bool {
        const now = &t.now;
        switch (now.mode) {
            .end => return loose,
            .value => return now.blank(c),
            .first_item => {
                if (c != ']') return now.blank(c);
                return f.nodes[t.frames[now.depth - 1].node].list.least == 0 and f.shut(t);
            },
            .first_key, .next_key => {
                const frame = &t.frames[now.depth - 1];
                const o = &f.nodes[frame.node].object;
                if (isBlank(c)) return now.blank(c);
                if (c == '}' and now.mode == .first_key) return o.must & ~frame.seen == 0 and f.shut(t);
                if (c != '"' or !f.canName(t)) return false;
                now.* = .{ .mode = .name, .depth = now.depth, .lo = @intCast(o.names.at), .hi = @intCast(o.names.at + o.names.len), .own = f.fits(now.depth, o.extra) };
                return true;
            },
            .name => return f.naming(t, c),
            .colon => {
                now.mode = .value;
                return c == ':';
            },
            .after => {
                const frame = &t.frames[now.depth - 1];
                if (f.nodes[frame.node] == .row) {
                    frame.count = 0;
                    now.mode = .value;
                    now.node = f.links[f.nodes[frame.node].row.parts.at];
                    return c == ';';
                }
                const list = f.nodes[frame.node] == .list;
                const whole = switch (f.nodes[frame.node]) {
                    .list => |*l| frame.count >= l.least,
                    .object => |*o| o.must & ~frame.seen == 0,
                    else => unreachable,
                };
                if (isBlank(c)) return whole and now.blank(c);
                if (c == @as(u8, if (list) ']' else '}')) return whole and f.shut(t);
                // A break only comes before the end.
                if (c != ',' or now.blanks > 0) return false;
                if (!list) {
                    now.mode = .next_key;
                    return f.canName(t);
                }
                now.mode = .value;
                now.node = f.itemOf(&f.nodes[frame.node].list, frame.count);
                return f.fits(now.depth, now.node);
            },
            .word => {
                const before = now.*;
                f.narrow(&f.spans, now, c);
                if (now.lo == now.hi) {
                    // 1 is complete where 12 is another value.
                    if (f.spans[before.lo].len != before.at) return false;
                    f.ended(t);
                    return f.go(t, c, loose);
                }
                now.at += 1;
                if (now.hi - now.lo == 1 and f.spans[now.lo].len == now.at) {
                    const which = now.lo;
                    f.ended(t);
                    if (now.depth > 0) {
                        const frame = &t.frames[now.depth - 1];
                        const o = &f.nodes[frame.node];
                        // Which tool it is.
                        if (o.* == .object and o.object.call) frame.count = which;
                    }
                }
                return true;
            },
            .text, .escape, .hex, .pair, .pair_u => return f.writing(t, c),
            .minus, .zero, .whole, .dot, .part, .e, .sign, .power => return f.numeral(t, c, loose),
        }
    }
    fn naming(f: *const Form, t: *Thread, c: u8) bool {
        const now = &t.now;
        const frame = &t.frames[now.depth - 1];
        const o = &f.nodes[frame.node].object;
        const before = now.*;
        f.narrow(&f.props, now, c);
        // A quote that goes on with a name has its \ before it.
        if (c == '"' and now.left == 0 and now.lo == now.hi) {
            const known = before.lo < before.hi and f.props[before.lo].text.len == before.at;
            var node = if (known) f.props[before.lo].node else o.extra;
            if (known) {
                const i = before.lo - o.names.at;
                const bit = @as(u64, 1) << @intCast(i);
                if (!o.allows(frame.seen, i) or !f.fits(now.depth, node)) return false;
                frame.seen |= bit;
                if (o.call and o.first & bit == 0) {
                    const tool = f.textOf(f.spans[frame.count]);
                    node = f.tools[f.toolNamed(tool[1 .. tool.len - 1]).?].node;
                }
            } else if (!before.own or before.at == 0) return false;
            now.* = .{ .mode = .colon, .depth = now.depth, .node = node };
            return true;
        }
        now.at += 1;
        now.own = now.own and c >= 0x20 and c != '"' and c != '\\' and (now.left > 0 or before.at < most_name) and now.utf8(c);
        if (!now.own) now.left = 0;
        return now.own or f.wanted(t, o, now.lo, now.hi);
    }

    // A text.

    fn writing(f: *const Form, t: *Thread, c: u8) bool {
        const now = &t.now;
        const x = &f.nodes[now.node].text;
        const patterned = x.pattern.len > 0;
        switch (now.mode) {
            .text => {
                if (now.left > 0) {
                    return now.further(c);
                }
                switch (c) {
                    '"' => {
                        const good = if (patterned) (now.set >> @intCast(x.pattern.len)) & 1 != 0 else now.count >= x.least;
                        if (good) f.ended(t);
                        return good;
                    },
                    '\\' => {
                        now.mode = .escape;
                        if (!patterned) return now.count < x.most;
                        return for ("\"\\/\x08\x0c\n\r\t") |one| {
                            if (f.advance(x, now.set, one, now.count + 1) != 0) break true;
                        } else false;
                    },
                    0...0x1f => return false,
                    else => {
                        if (c >= 0x80 and patterned) now.value = c;
                        if (!now.utf8(c)) return false;
                        return f.signed(now, x, c);
                    },
                }
            },
            .escape => {
                const one: u8 = switch (c) {
                    '"', '\\', '/' => c,
                    'b' => 8,
                    'f' => 12,
                    'n' => 10,
                    'r' => 13,
                    't' => 9,
                    'u' => {
                        now.mode = .hex;
                        return !patterned;
                    },
                    else => return false,
                };
                now.mode = .text;
                return f.signed(now, x, one);
            },
            .hex => {
                now.value = now.value * 16 + (std.fmt.charToDigit(c, 16) catch return false);
                now.digits += 1;
                // The second half of a pair, and only there.
                const second = now.minus;
                switch (now.digits) {
                    1 => return !second or now.value == 0xd,
                    2 => return second == (now.value >= 0xdc and now.value <= 0xdf),
                    3 => return true,
                    else => {},
                }
                const first = !second and now.value >= 0xd800 and now.value < 0xdc00;
                now.value = 0;
                now.digits = 0;
                now.minus = false;
                now.mode = if (first) .pair else .text;
                return first or f.signed(now, x, 0x80);
            },
            .pair => {
                now.mode = .pair_u;
                return c == '\\';
            },
            .pair_u => {
                now.mode = .hex;
                now.minus = true;
                return c == 'u';
            },
            else => unreachable,
        }
    }
    /// One sign more; from 0x80 on for all beyond ASCII.
    fn signed(f: *const Form, now: *Now, x: *const TextNode, c: u8) bool {
        if (now.count >= x.most) return false;
        if (x.most != none or now.count < x.least) now.count += 1;
        if (x.pattern.len == 0) return true;
        now.set = f.advance(x, now.set, c, now.count);
        return now.set != 0;
    }
    /// The places in the pattern after one sign more: a bit for each part
    /// that may come next, the last one for its end.
    fn advance(f: *const Form, x: *const TextNode, set: u64, c: u8, count: u32) u64 {
        var next: u64 = 0;
        var left = set & ~(@as(u64, 1) << @intCast(x.pattern.len));
        while (left != 0) : (left &= left - 1) {
            const i: u6 = @intCast(@ctz(left));
            const a = &f.atoms[x.pattern.at + i];
            if (!a.has(c)) continue;
            next |= @as(u64, 2) << i;
            if (a.again) next |= @as(u64, 1) << i;
        }
        return f.closure(x, next, count);
    }
    /// With what may be left out, and without what can no longer come to an
    /// end within the lengths.
    fn closure(f: *const Form, x: *const TextNode, from: u64, count: u32) u64 {
        var set = from;
        const all = f.atoms[x.pattern.at..][0..x.pattern.len];
        for (all, 0..) |*a, i| {
            const bit = @as(u64, 1) << @intCast(i);
            if (set & bit == 0) continue;
            if (a.skip) set |= bit << 1;
            if (count +| a.least > x.most or count +| a.most < x.least) set &= ~bit;
        }
        if (count > x.most or count < x.least) set &= ~(@as(u64, 1) << @intCast(all.len));
        return set;
    }

    // A number.

    fn numeral(f: *const Form, t: *Thread, c: u8, loose: bool) bool {
        const now = &t.now;
        const x = &f.nodes[now.node].number;
        const bounded = x.bounds.there();
        const most: u8 = if (bounded) digits_bounded else digits_free;
        const digit = std.ascii.isDigit(c);
        switch (now.mode) {
            .minus => {
                if (!digit) return false;
                now.mode = if (c == '0') .zero else .whole;
            },
            .zero, .whole => if (digit) {
                if (now.mode == .zero or now.digits == most) return false;
            } else if (c == '.') {
                now.mode = .dot;
                return !x.integral and now.digits < most and (!bounded or f.reaches(now, x));
            },
            .dot, .part => if (digit) {
                if (now.digits == most) return false;
                now.mode = .part;
                now.places += 1;
            } else if (now.mode == .dot) return false,
            .e, .sign => {
                if (!digit) {
                    const first = now.mode == .e;
                    now.mode = .sign;
                    return first and (c == '-' or c == '+');
                }
                now.mode = .power;
                now.count = 1;
                return true;
            },
            .power => if (digit) {
                now.count += 1;
                return now.count <= 2;
            },
            else => unreachable,
        }
        if (digit) {
            now.digits += 1;
            now.value = now.value * 10 + (c - '0');
            return !bounded or f.reaches(now, x);
        }
        if ((c == 'e' or c == 'E') and now.mode != .power) {
            now.mode = .e;
            return !x.integral and !bounded;
        }
        if (!f.numbered(t)) return false;
        f.ended(t);
        return f.go(t, c, loose);
    }
    /// The number may end here.
    fn numbered(f: *const Form, t: *const Thread) bool {
        const now = &t.now;
        const b = &f.nodes[now.node].number.bounds;
        return switch (now.mode) {
            .zero, .whole, .part => !b.there() or (!b.under(now.minus, now.value, now.places) and !b.over(now.minus, now.value, now.places)),
            .power => true,
            else => false,
        };
    }
    /// It can still become a number within its limits.
    fn reaches(_: *const Form, now: *const Now, x: *const NumberNode) bool {
        const left: usize = digits_bounded - now.digits;
        if (now.mode == .dot or now.mode == .part) return x.bounds.meets(now.minus, now.value * power(left), power(left), now.places + left);
        // More digits before the point, the others after it.
        const ways = if (now.mode == .zero) 1 else left + 1;
        for (0..ways) |more| {
            const size = power(if (x.integral) more else left);
            if (x.bounds.meets(now.minus, now.value * size, size, if (x.integral) 0 else left - more)) return true;
        }
        return false;
    }

    /// How many signs of any kind may follow, when the answer is inside a
    /// text or a name that is free: null when it is not.
    fn freedom(f: *const Form, s: *const State) ?u32 {
        var most: u32 = 0;
        var all = true;
        for (s.threads[0..s.n]) |*t| {
            const now = &t.now;
            if (now.left == 0 and now.mode == .name and now.own and now.at + most_bytes < most_name) return none;
            if (now.left == 0 and now.mode == .text and f.nodes[now.node].text.pattern.len == 0) {
                const x = &f.nodes[now.node].text;
                if (x.most == none) return none;
                most = @max(most, x.most - now.count);
            } else all = false;
        }
        return if (all and s.n > 0) most else null;
    }
};

/// A pattern laid out for many tokens at once: a bit for each of its parts,
/// as in `Form.advance`, which says the same slowly.
const Laid = struct {
    len: u6,
    /// Which parts take a sign; the last is for all beyond ASCII.
    takes: [129]u64 = @splat(0),
    again: u64 = 0,
    skip: u64 = 0,
    /// The parts that can still end within the lengths, after so many signs.
    keep: [most_bytes + 1]u64 = undefined,
    counts: [most_bytes + 1]u32 = undefined,

    fn init(x: *const TextNode, atoms: []const Atom, count: u32) Laid {
        var l: Laid = .{ .len = @intCast(atoms.len) };
        for (atoms, 0..) |*a, i| {
            const bit = @as(u64, 1) << @intCast(i);
            for (l.takes[0..128], 0..) |*to, c| if (a.has(@intCast(c))) {
                to.* |= bit;
            };
            if (a.rest) l.takes[128] |= bit;
            if (a.again) l.again |= bit;
            if (a.skip) l.skip |= bit;
        }
        for (&l.keep, &l.counts, 0..) |*to, *n, i| {
            const all = count + @as(u32, @intCast(i));
            n.* = if (x.most == none) @min(all, x.least) else all;
            to.* = 0;
            for (0..atoms.len + 1) |k| {
                const least = if (k < atoms.len) atoms[k].least else 0;
                const most = if (k < atoms.len) atoms[k].most else 0;
                if (n.* +| least <= x.most and n.* +| most >= x.least) to.* |= @as(u64, 1) << @intCast(k);
            }
        }
        return l;
    }
    /// After the sign `c`, the `n`th.
    fn step(l: *const Laid, set: u64, c: u8, n: usize) u64 {
        const hit = set & l.takes[@min(c, 128)];
        var next = (hit << 1) | (hit & l.again);
        while (true) {
            const more = ((next & l.skip) << 1) & ~next;
            if (more == 0) return next & l.keep[n];
            next |= more;
        }
    }
    /// Any text of up to so many signs fits when all are of this part's kind.
    fn reach(l: *const Laid, atoms: []const Atom, from: usize) usize {
        var at = from;
        for (1..most_bytes + 1) |n| {
            const again = atoms[at].again;
            if ((l.keep[n] >> @intCast(at + 1)) & 1 == 0 and !(again and (l.keep[n] >> @intCast(at)) & 1 != 0)) return n - 1;
            if (again) continue;
            at += 1;
            if (at == atoms.len or atoms[at].set != atoms[from].set or atoms[at].rest != atoms[from].rest) return n;
        }
        return most_bytes;
    }
};

fn isBlank(c: u8) bool {
    return c == ' ' or c == '\n' or c == '\t';
}

const Mode = enum(u8) { value, first_item, first_key, next_key, name, colon, after, word, text, escape, hex, pair, pair_u, minus, zero, whole, dot, part, e, sign, power, end };
/// Where a thread is; what a mode does not use stays as it is made here.
const Now = struct {
    mode: Mode = .value,
    depth: u8 = 0,
    /// 0: none yet, 1: one blank, from 2 on: a new line and its indent.
    blanks: u8 = 0,
    /// Bytes of a UTF-8 sign that are to come, and the limits of the next.
    left: u8 = 0,
    low: u8 = 0x80,
    high: u8 = 0xbf,
    /// Of the value that is read or comes next.
    node: u16 = no_node,
    /// The written-out values or names that still fit, and where in them.
    lo: u16 = 0,
    hi: u16 = 0,
    at: u16 = 0,
    /// It may be a name that the form does not know.
    own: bool = false,
    /// Signs of a text, digits of a power.
    count: u32 = 0,
    set: u64 = 0,
    /// All digits of a number as one, how many, and how many after the point.
    value: u64 = 0,
    digits: u8 = 0,
    places: u8 = 0,
    minus: bool = false,

    /// One blank, or a new line and blanks up to a wide indent.
    fn blank(now: *Now, c: u8) bool {
        if (c == '\n' or now.blanks == 0) {
            if (now.blanks > 0 or c == '\t') return false;
            now.blanks = if (c == '\n') 2 else 1;
            return true;
        }
        if (now.blanks == 1) return false;
        now.blanks += if (c == '\t') 4 else 1;
        return now.blanks - 2 <= 4 * now.depth;
    }
    /// One more byte of a sign. In a pattern `value` is the sign's first.
    fn further(now: *Now, c: u8) bool {
        if (!now.utf8(c)) return false;
        // Not the breaks of lines and parts, E2 80 A8 and A9.
        if (now.value == 0xe2 and c == 0x80) now.high = 0xa7;
        now.value = 0;
        return true;
    }
    fn utf8(now: *Now, c: u8) bool {
        if (now.left > 0) {
            if (c < now.low or c > now.high) return false;
            now.left -= 1;
            now.low = 0x80;
            now.high = 0xbf;
            return true;
        }
        switch (c) {
            0...0x7f => {},
            0xc2...0xdf => now.left = 1,
            0xe0...0xef => now.left = 2,
            0xf0...0xf4 => now.left = 3,
            else => return false,
        }
        switch (c) {
            0xe0 => now.low = 0xa0,
            0xed => now.high = 0x9f,
            0xf0 => now.low = 0x90,
            0xf4 => now.high = 0x8f,
            else => {},
        }
        return true;
    }
};
/// An object or list that is open.
const Frame = struct { node: u16 = 0, count: u32 = 0, seen: u64 = 0 };
const Thread = struct {
    now: Now = .{},
    frames: [most_depth]Frame = undefined,

    /// `fits` has said that there is room.
    fn push(t: *Thread, node: u16) void {
        t.frames[t.now.depth] = .{ .node = node };
        t.now.depth += 1;
    }
    fn copy(to: *Thread, t: *const Thread) void {
        to.now = t.now;
        @memcpy(to.frames[0..t.now.depth], t.frames[0..t.now.depth]);
    }
    fn same(a: *const Thread, b: *const Thread) bool {
        if (!std.meta.eql(a.now, b.now)) return false;
        return for (a.frames[0..a.now.depth], b.frames[0..a.now.depth]) |x, y| {
            if (!std.meta.eql(x, y)) break false;
        } else true;
    }
};

pub const State = struct {
    threads: [most_threads]Thread = undefined,
    n: usize = 0,
    /// Whatever comes after the value is no matter of the form.
    loose: bool = false,

    pub fn begin(s: *State, node: u16, loose: bool) void {
        s.threads[0].now = .{ .node = node };
        s.n = 1;
        s.loose = loose;
    }
    pub fn copy(to: *State, s: *const State) void {
        for (to.threads[0..s.n], s.threads[0..s.n]) |*a, *b| a.copy(b);
        to.n = s.n;
        to.loose = s.loose;
    }
    /// With more threads than there is room for some choices are lost; what
    /// is left is still valid.
    fn put(s: *State, t: *const Thread) ?*Thread {
        if (s.n == s.threads.len) return null;
        s.n += 1;
        s.threads[s.n - 1].copy(t);
        return &s.threads[s.n - 1];
    }
    /// False when no valid answer goes on so; `to` is another state.
    pub fn step(from: *const State, f: *const Form, c: u8, to: *State) bool {
        to.n = 0;
        to.loose = from.loose;
        for (from.threads[0..from.n]) |*t| f.feed(t, c, to);
        // Choices that have come to the same place.
        var i: usize = 1;
        while (i < to.n) {
            const twice = for (to.threads[0..i]) |*t| {
                if (t.same(&to.threads[i])) break true;
            } else false;
            if (twice) {
                to.n -= 1;
                if (i < to.n) to.threads[i].copy(&to.threads[to.n]);
            } else i += 1;
        }
        return to.n > 0;
    }
    /// The value may end here.
    pub fn whole(s: *const State, f: *const Form) bool {
        return for (s.threads[0..s.n]) |*t| {
            const good = switch (t.now.mode) {
                .end => true,
                .word => f.spans[t.now.lo].len == t.now.at,
                .zero, .whole, .part, .power => f.numbered(t),
                else => false,
            };
            if (good and t.now.depth == 0) break true;
            // Between two calls.
            if (t.now.mode == .after and t.now.depth == 1 and f.nodes[t.frames[0].node] == .row) break true;
        } else false;
    }
    /// This part comes next, and nothing of it is written.
    fn awaits(s: *const State, node: u16) bool {
        return for (s.threads[0..s.n]) |*t| {
            if (t.now.mode == .value and t.now.node == node) break true;
        } else false;
    }
    /// It has ended, and nothing can follow.
    pub fn closed(s: *const State) bool {
        return for (s.threads[0..s.n]) |*t| {
            if (t.now.mode != .end) break false;
        } else true;
    }
    fn print(s: *const State, serial: u64) u64 {
        var h = std.hash.Wyhash.init(serial);
        std.hash.autoHash(&h, s.loose);
        for (s.threads[0..s.n]) |*t| {
            std.hash.autoHash(&h, t.now);
            for (t.frames[0..t.now.depth]) |x| std.hash.autoHash(&h, x);
        }
        return h.final() | 1;
    }
};

/// A model's tokens as bytes, in a tree of their beginnings: a beginning that
/// does not fit rules out all tokens under it.
pub const Table = struct {
    ready: bool = false,
    count: usize = 0,
    starts: []u32 = &.{},
    bytes: []u8 = &.{},
    /// Signs of a token that may stand anywhere in a free text; 255: not one.
    signs: []u8 = &.{},
    /// Another token of the same bytes.
    twins: []u32 = &.{},
    order: []u32 = &.{},

    // The tree, each node before those under it.
    size: usize = 0,
    letter: []u8 = &.{},
    /// How deep, and in the high bit whether a token that is not free lies
    /// here or below.
    depth: []u8 = &.{},
    after: []u32 = &.{},
    token: []u32 = &.{},

    masks: [16]struct { key: u64 = 0, bits: []u64 = &.{} } = @splat(.{}),
    turn: usize = 0,
    path: []State = &.{},
    /// For parts of patterns: the tokens made only of signs of one kind.
    kinds: [4]Alike = @splat(.{}),
    kind_turn: usize = 0,
    /// Tokens that begin a tool call, and what follows each.
    marks: [4]u32 = undefined,
    ways: [4]Way = undefined,
    /// The mark at the end of a call, for each `Way`, when it is a token.
    closers: [3]?u32 = @splat(null),
    mark_count: usize = 0,

    const Alike = struct {
        made: bool = false,
        set: u128 = 0,
        rest: bool = false,
        /// As in the table; 255 also when another sign is in it.
        signs: []u8 = &.{},
        /// The most of these among the tokens at and below a part of the tree.
        below: []u8 = &.{},
    };

    /// Enough for `init`, by the model's own spelling of its tokens.
    pub fn bytesFor(texts: []const []const u8) usize {
        var all: usize = 0;
        for (texts) |s| all += s.len;
        return (13 + 4) * texts.len + (11 + 4) * all + 16 * (texts.len / 8 + 8) + (most_bytes + 1) * @sizeOf(State) + 1024;
    }
    pub fn init(t: *Table, texts: []const []const u8, space: anytype) !void {
        var all: usize = 0;
        for (texts) |s| all += s.len;
        t.* = .{ .count = texts.len };
        t.path = try space.take(State, most_bytes + 1);
        for (&t.masks) |*m| m.bits = try space.take(u64, (texts.len + 63) / 64);
        t.starts = try space.take(u32, texts.len + 1);
        t.twins = try space.take(u32, texts.len);
        t.order = try space.take(u32, texts.len);
        t.after = try space.take(u32, all);
        t.token = try space.take(u32, all);
        t.bytes = try space.take(u8, all);
        t.letter = try space.take(u8, all);
        t.depth = try space.take(u8, all);
        t.signs = try space.take(u8, texts.len);
        for (&t.kinds) |*k| {
            k.signs = try space.take(u8, texts.len);
            k.below = try space.take(u8, all);
        }
    }
    /// `source.of(id, out)`: the bytes of a token, none for those that are no
    /// text of an answer. Done once, when the first form comes.
    pub fn build(t: *Table, source: anytype) void {
        var used: usize = 0;
        var n: usize = 0;
        for (0..t.count) |id| {
            var b: [1024]u8 = undefined;
            var s: []const u8 = source.of(@intCast(id), &b);
            if (s.len > most_bytes or s.len > t.bytes.len - used) s = "";
            t.starts[id] = @intCast(used);
            @memcpy(t.bytes[used..][0..s.len], s);
            used += s.len;
            t.signs[id] = signsOf(s);
            t.twins[id] = none;
            if (s.len > 0) {
                t.order[n] = @intCast(id);
                n += 1;
            }
        }
        t.starts[t.count] = @intCast(used);
        std.sort.pdq(u32, t.order[0..n], @as(*const Table, t), struct {
            fn less(table: *const Table, a: u32, b: u32) bool {
                return std.mem.lessThan(u8, table.of(a), table.of(b));
            }
        }.less);

        var open: [most_bytes]u32 = undefined;
        var deep: usize = 0;
        var before: []const u8 = "";
        t.size = 0;
        for (t.order[0..n]) |id| {
            const s = t.of(id);
            const same = std.mem.findDiff(u8, before, s) orelse s.len;
            if (same == s.len) {
                const at = &t.token[t.size - 1];
                t.twins[id] = at.*;
                at.* = id;
                continue;
            }
            while (deep > same) {
                deep -= 1;
                t.after[open[deep]] = @intCast(t.size);
            }
            for (s[same..]) |c| {
                t.letter[t.size] = c;
                t.depth[t.size] = @intCast(deep);
                t.token[t.size] = none;
                open[deep] = @intCast(t.size);
                deep += 1;
                t.size += 1;
            }
            t.token[t.size - 1] = id;
            if (t.signs[id] == 255) for (open[0..deep]) |i| {
                t.depth[i] |= 0x80;
            };
            before = s;
        }
        for (open[0..deep]) |i| t.after[i] = @intCast(t.size);
        t.ready = true;
    }
    fn signsOf(s: []const u8) u8 {
        if (s.len == 0) return 255;
        for (s) |c| if (c < 0x20 or c == '"' or c == '\\') return 255;
        return @intCast(std.unicode.utf8CountCodepoints(s) catch return 255);
    }
    pub fn of(t: *const Table, id: u32) []const u8 {
        return t.bytes[t.starts[id]..t.starts[id + 1]];
    }

    /// A bit for each token that fits. It stays until some others were asked
    /// for: inside a free text all states are one.
    pub fn mask(t: *Table, f: *const Form, s: *const State) []const u64 {
        const key = s.print(f.serial);
        for (&t.masks) |*m| if (m.key == key) return m.bits;
        const to = &t.masks[t.turn];
        t.turn = (t.turn + 1) % t.masks.len;
        to.key = key;
        @memset(to.bits, 0);
        const now = &s.threads[0].now;
        if (s.n == 1 and now.mode == .text and f.nodes[now.node].text.pattern.len > 0) {
            t.walkPattern(f, s, to.bits);
            return to.bits;
        }
        const free = f.freedom(s);
        if (free) |signs| t.unhindered(t.signs, @intCast(@min(signs, 254)), to.bits);
        t.path[0].copy(s);
        t.walk(f, free != null, 0, t.size, to.bits);
        return to.bits;
    }
    /// The tokens without anything special, of at most so many signs.
    fn unhindered(t: *const Table, signs: []const u8, most: u8, bits: []u64) void {
        const V = @Vector(64, u8);
        const whole = t.count / 64;
        for (bits[0..whole], 0..) |*to, i| {
            const v: V = signs[64 * i ..][0..64].*;
            to.* = @bitCast(v <= @as(V, @splat(most)));
        }
        for (signs[64 * whole .. t.count], 64 * whole..) |x, id| if (x <= most) set(bits, id);
    }
    /// The part of the tree from `first` to `last`, with the state before it
    /// in path[0].
    fn walk(t: *Table, f: *const Form, special: bool, first: usize, last: usize, bits: []u64) void {
        var i = first;
        const base = if (first < last) t.depth[first] & 0x7f else 0;
        while (i < last) {
            const d = (t.depth[i] & 0x7f) - base;
            if ((special and t.depth[i] < 0x80) or !t.path[d].step(f, t.letter[i], &t.path[d + 1])) {
                i = t.after[i];
                continue;
            }
            t.setAll(bits, t.token[i]);
            i += 1;
        }
    }
    /// Inside a text with a pattern only the places in it count, until a
    /// quote or an escape comes.
    fn walkPattern(t: *Table, f: *const Form, s: *const State, bits: []u64) void {
        const thread = &s.threads[0];
        const x = &f.nodes[thread.now.node].text;
        const atoms = f.atoms[x.pattern.at..][0..x.pattern.len];
        const laid: Laid = .init(x, atoms, thread.now.count);
        var escapes: u64 = 0;
        for ("\"\\/\x08\x0c\n\r\t") |c| escapes |= laid.takes[c];

        // Most tokens are of one kind of signs, and often all these fit.
        var limit: usize = 0;
        var part: usize = 0;
        if (thread.now.left == 0) for (0..atoms.len) |i| if ((thread.now.set >> @intCast(i)) & 1 != 0) {
            const n = laid.reach(atoms, i);
            if (n > limit) {
                limit = n;
                part = i;
            }
        };
        const kind: ?*const Alike = if (limit < 4) null else t.alike(&atoms[part]);
        if (kind) |k| t.unhindered(k.signs, @intCast(limit), bits);

        var spots: [most_bytes + 1]Now = undefined;
        var counts: [most_bytes + 1]u8 = undefined;
        spots[0] = thread.now;
        counts[0] = 0;
        var i: usize = 0;
        while (i < t.size) {
            if (kind) |k| if (k.below[i] <= limit) {
                i = t.after[i];
                continue;
            };
            const d = t.depth[i] & 0x7f;
            const c = t.letter[i];
            const from = &spots[d];
            if (from.left == 0 and (c == '"' or c == '\\')) {
                const may = if (c == '"') (from.set >> laid.len) & 1 else from.set & escapes;
                if (may != 0) {
                    t.path[0].copy(s);
                    t.path[0].threads[0].now = from.*;
                    t.walk(f, false, i, t.after[i], bits);
                }
                i = t.after[i];
                continue;
            }
            const to = &spots[d + 1];
            to.* = from.*;
            counts[d + 1] = counts[d];
            const good = if (from.left > 0) to.further(c) else sign: {
                if (c < 0x20) break :sign false;
                if (c >= 0x80) {
                    to.value = c;
                    if (!to.utf8(c)) break :sign false;
                }
                counts[d + 1] += 1;
                to.count = laid.counts[counts[d + 1]];
                to.set = laid.step(from.set, c, counts[d + 1]);
                break :sign to.set != 0;
            };
            if (good) {
                t.setAll(bits, t.token[i]);
                i += 1;
            } else i = t.after[i];
        }
    }
    fn alike(t: *Table, a: *const Atom) *const Alike {
        for (&t.kinds) |*k| if (k.made and k.set == a.set and k.rest == a.rest) return k;
        const k = &t.kinds[t.kind_turn];
        t.kind_turn = (t.kind_turn + 1) % t.kinds.len;
        k.made = true;
        k.set = a.set;
        k.rest = a.rest;
        for (k.signs, t.signs, 0..) |*to, n, id| {
            to.* = n;
            if (n == 255) continue;
            const s = t.of(@intCast(id));
            for (s, 0..) |c, at| {
                const broken = c >= 0xa8 and at >= 2 and s[at - 1] == 0x80 and s[at - 2] == 0xe2;
                if (!a.has(c) or broken) {
                    to.* = 255;
                    break;
                }
            }
        }
        // From the end of the tree: all below a part come before it.
        var most: [most_bytes + 1]u8 = @splat(0);
        var i = t.size;
        while (i > 0) {
            i -= 1;
            const d = t.depth[i] & 0x7f;
            const own = if (t.token[i] == none) 0 else k.signs[t.token[i]];
            k.below[i] = @max(own, most[d + 1]);
            most[d + 1] = 0;
            most[d] = @max(most[d], k.below[i]);
        }
        return k;
    }
    fn setAll(t: *const Table, bits: []u64, first: u32) void {
        var id = first;
        while (id != none) : (id = t.twins[id]) set(bits, id);
    }
    fn set(bits: []u64, id: usize) void {
        bits[id / 64] |= @as(u64, 1) << @intCast(id % 64);
    }
};

/// Finds in the text of a tool call without a mark where the arguments
/// begin. Until then it may as well be some other JSON.
const Watch = struct {
    const most = 128;
    /// The answer is an object or a list.
    on: bool = false,
    begun: bool = false,
    depth: u8 = 0,
    quoted: bool = false,
    escaped: bool = false,
    text: [most]u8 = undefined,
    len: usize = 0,
    /// Inside a value, after its name.
    valued: bool = false,
    named: bool = false,
    name: [most]u8 = undefined,
    name_len: usize = 0,
    name_depth: u8 = 0,

    /// True when the arguments of the tool in `name` come next.
    fn push(w: *Watch, c: u8) bool {
        if (!w.on) {
            if (w.begun or std.ascii.isWhitespace(c)) return false;
            w.begun = true;
            w.on = c == '{' or c == '[';
            if (!w.on) return false;
        }
        if (w.quoted) {
            if (w.escaped) w.escaped = false else if (c == '\\') w.escaped = true else if (c == '"') {
                w.quoted = false;
                if (w.valued and w.named and w.len <= most) {
                    @memcpy(w.name[0..w.len], w.text[0..w.len]);
                    w.name_len = w.len;
                    w.name_depth = w.depth;
                }
                return false;
            }
            if (w.len < most) w.text[w.len] = c;
            w.len = @min(w.len + 1, most + 1);
            return false;
        }
        switch (c) {
            '"' => {
                w.quoted = true;
                w.len = 0;
            },
            '{', '[' => {
                w.depth +|= 1;
                w.valued = false;
                // Another call.
                if (w.depth <= w.name_depth) w.name_len = 0;
            },
            '}', ']' => {
                w.depth -|= 1;
                w.valued = false;
            },
            ',' => w.valued = false,
            ':' => if (w.len <= most) {
                const key = w.text[0..w.len];
                w.valued = true;
                w.named = std.mem.eql(u8, key, "name");
                return w.name_len > 0 and w.depth == w.name_depth and (std.mem.eql(u8, key, "arguments") or std.mem.eql(u8, key, "parameters"));
            },
            else => {},
        }
        return false;
    }
};

/// One answer and what it is held to. Its thinking is no part of it.
pub const Held = struct {
    table: *Table,
    form: *Form,
    mode: enum {
        none,
        /// All of the answer.
        form,
        /// Free, but a tool call may begin.
        watch,
        /// A call after its mark.
        call,
        /// The arguments of a call without one.
        arguments,
    } = .none,
    /// Nothing is written yet.
    fresh: bool = true,
    /// Instead of an answer in its form a tool may be called.
    may_call: bool = false,
    /// Of the call that is written.
    way: Way = .one,
    state: State = .{},
    watch: Watch = .{},

    pub fn begin(h: *Held, may_call: bool) void {
        h.mode = if (h.form.root != no_node) .form else if (h.form.tool_count > 0) .watch else .none;
        h.fresh = true;
        h.may_call = may_call;
        h.watch = .{};
        if (h.mode == .form) h.state.begin(h.form.root, false);
    }
    /// Only some tokens may come next, by `apply`. Else they are free but
    /// for a few, which `fits` finds.
    pub fn narrow(h: *const Held) bool {
        return h.mode == .form or h.mode == .call or h.mode == .arguments;
    }
    pub fn mayEnd(h: *const Held) bool {
        return switch (h.mode) {
            // (a call that has a mark at its end is not whole without it)
            .form, .call => h.state.whole(h.form),
            .arguments => false,
            .none, .watch => true,
        };
    }
    pub fn fits(h: *const Held, token: u32) bool {
        var trial = h.*;
        return trial.take(token);
    }
    /// How many of these tokens fit one after another.
    pub fn fitting(h: *const Held, tokens: []const u32) usize {
        var trial = h.*;
        return for (tokens, 0..) |token, i| {
            if (!trial.take(token)) break i;
        } else tokens.len;
    }
    /// The token is written. False: it does not fit, and `h` is of no use.
    pub fn take(h: *Held, token: u32) bool {
        const n = h.table.mark_count;
        if (h.mode != .none) for (h.table.marks[0..n], h.table.ways[0..n]) |mark, way| if (token == mark) {
            switch (h.mode) {
                .call, .arguments => return false,
                .form => if (!h.fresh or !h.may_call) return false,
                .none, .watch => {},
            }
            h.mode = .call;
            h.way = way;
            h.fresh = false;
            // Free after the mark at its end; without such a mark nothing
            // but the end of the answer follows.
            h.state.begin(h.form.calls[@backingInt(way)], way == .one);
            // Nothing more is looked for in the text after it.
            h.watch = .{ .begun = true };
            return true;
        };
        if (h.closer()) |id| if (token == id) {
            h.mode = .watch;
            return true;
        };
        const s = if (token < h.table.count) h.table.of(token) else "";
        if (s.len == 0) return !h.narrow();
        for (s) |c| if (!h.feed(c)) return false;
        return true;
    }
    /// The token that marks the end of the call, where it may stand now.
    fn closer(h: *const Held) ?u32 {
        if (h.mode != .call) return null;
        const now = switch (h.way) {
            .one => h.state.awaits(h.form.closing),
            .list => h.state.closed(),
            .parameters => false,
        };
        return if (now) h.table.closers[@backingInt(h.way)] else null;
    }
    fn feed(h: *Held, c: u8) bool {
        h.fresh = false;
        switch (h.mode) {
            .none => return true,
            .watch => {
                if (h.watch.push(c)) if (h.form.toolNamed(h.watch.name[0..h.watch.name_len])) |i| {
                    h.mode = .arguments;
                    h.state.begin(h.form.bare[i], true);
                };
                return true;
            },
            .form, .call, .arguments => {
                var next: State = undefined;
                if (!h.state.step(h.form, c, &next)) return false;
                h.state.copy(&next);
                if (h.state.closed()) switch (h.mode) {
                    .arguments => {
                        // The end of the call was read here.
                        h.watch.depth -|= 1;
                        h.watch.valued = false;
                        h.mode = .watch;
                    },
                    .call => if (h.way == .one) {
                        h.mode = .watch;
                    },
                    else => {},
                };
                return true;
            },
        }
    }
    /// As much of `text` as fits, taken.
    pub fn prefix(h: *Held, text: []const u8) []const u8 {
        for (text, 0..) |c, i| if (!h.feed(c)) return text[0..i];
        return text;
    }
    /// Takes the tokens out of `scores` that do not fit. `end` ends an answer.
    pub fn apply(h: *Held, scores: []f32, end: u32) void {
        const bits = h.table.mask(h.form, &h.state);
        const calls = h.mode == .form and h.fresh and h.may_call;
        const closes = h.closer();
        for (bits, 0..) |word, i| {
            var out = ~word;
            if (h.mayEnd() and end / 64 == i) out &= ~(@as(u64, 1) << @intCast(end % 64));
            if (closes) |id| if (id / 64 == i) {
                out &= ~(@as(u64, 1) << @intCast(id % 64));
            };
            if (calls) for (h.table.marks[0..h.table.mark_count]) |mark| if (mark / 64 == i) {
                out &= ~(@as(u64, 1) << @intCast(mark % 64));
            };
            while (out != 0) : (out &= out - 1) {
                const id = 64 * i + @ctz(out);
                if (id >= scores.len) return;
                scores[id] = never;
            }
        }
    }
};

test {
    _ = @import("form_tests.sig");
}
