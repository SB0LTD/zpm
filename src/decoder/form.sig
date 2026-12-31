//! Answers held to a form while they are written.
//!
//! A JSON schema becomes a small machine that reads an answer byte by byte
//! and knows at each byte whether a valid answer can still come of it. Before
//! a token is chosen, those that the machine would not read are taken out.
//! What the machine reads is always valid; it is a little stricter than the
//! schema where that is simpler (blanks, escapes in names, long numbers).
//! Rules that meet ("allOf", "$ref" and what stands beside it) are made one
//! before that, and patterns are tables of `pattern.sig`.
//!
//! Where a schema has choices that begin alike, the machine is in several
//! places at once: its threads.
const std = @import("std");
const Value = @import("train").json.Value;
const patterns = @import("pattern.sig");

const none = std.math.maxInt(u32);
pub const no_node = std.math.maxInt(u16);
pub const no_table = std.math.maxInt(u16);
/// Objects and lists inside each other.
pub const most_depth = 32;
const most_threads = 8;
const most_props = 64;
/// Bytes of a name in an object.
const most_name = 200;
/// Tokens longer than this are never offered.
pub const most_bytes = 120;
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
    /// As `meets`, for a number that is a multiple of `step`.
    fn hits(b: *const Bounds, minus: bool, from: u64, count: u64, scale: usize, step: u64) bool {
        const last = from + count - 1;
        var a = from;
        if (b.under(minus, a, scale)) {
            if (b.under(minus, last, scale)) return false;
            var z = last;
            while (a < z) {
                const m = a + (z - a) / 2;
                if (b.under(minus, m, scale)) a = m + 1 else z = m;
            }
        }
        a = (a + step - 1) / step * step;
        return a <= last and !b.over(minus, a, scale);
    }
    /// One limit more: the closer one counts.
    fn limit(b: *Bounds, low: bool, x: f64, open: bool) void {
        if (low) {
            if (x > b.low or (x == b.low and open)) b.open_low = open;
            b.low = @max(b.low, x);
        } else {
            if (x < b.high or (x == b.high and open)) b.open_high = open;
            b.high = @min(b.high, x);
        }
    }
};
/// Numbers are multiples of size / 10^places.
const Step = struct {
    size: u64 = 1,
    places: u8 = 0,
    any: bool = true,

    const most_places = 9;
    const most_size = 1_000_000_000_000_000;

    /// From a number as it is written: 0.05, 1e-3.
    fn of(v: Value) ?Step {
        var out: Step = .{ .size = 0, .any = false };
        var power_of: i32 = 0;
        var point = false;
        for (v.raw, 0..) |c, i| switch (c) {
            '0'...'9' => {
                if (out.size > most_size) return null;
                out.size = out.size * 10 + (c - '0');
                power_of -= @intFromBool(point);
            },
            '.' => point = true,
            'e', 'E' => {
                power_of += std.fmt.parseInt(i8, v.raw[i + 1 ..], 10) catch return null;
                break;
            },
            else => return null,
        };
        while (power_of < 0 and out.size % 10 == 0 and out.size > 0) {
            out.size /= 10;
            power_of += 1;
        }
        while (power_of > 0) : (power_of -= 1) {
            if (out.size > most_size) return null;
            out.size *= 10;
        }
        if (out.size == 0 or out.size > most_size or power_of < -most_places) return null;
        out.places = @intCast(-power_of);
        return out;
    }
    /// Multiples of both.
    fn with(a: Step, b: Step) ?Step {
        if (b.size == 0) return null;
        if (a.any) return b;
        const deep = @max(a.places, b.places);
        const x = std.math.mul(u64, a.size, power(deep - a.places)) catch return null;
        const y = std.math.mul(u64, b.size, power(deep - b.places)) catch return null;
        const size = std.math.mul(u64, x / std.math.gcd(x, y), y) catch return null;
        return if (size > most_size) null else .{ .size = size, .places = deep, .any = false };
    }
    /// Those of them that are whole.
    fn wholes(a: Step) Step {
        return .{ .size = a.size / std.math.gcd(a.size, power(a.places)), .any = a.any };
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

/// The table says which signs may come; it may have the lengths in it.
const TextNode = struct { least: u32 = 0, most: u32 = none, table: u16 = no_table };
const NumberNode = struct {
    integral: bool,
    bounds: Bounds = .{},
    below_zero: bool = true,
    /// Only multiples of step / 10^places; 0: any.
    step: u64 = 0,
    places: u8 = 0,
};
const ListNode = struct {
    /// Those with a place of their own, then all others.
    first: Span = .{},
    rest: u16 = no_node,
    least: u32 = 0,
    most: u32 = none,
    /// So many of the others must be of this kind. `Frame.seen` counts them.
    wish: u16 = no_node,
    wish_least: u32 = 0,
    wish_most: u32 = none,
    /// No value twice. `Frame.seen` has a bit for each.
    unique: bool = false,

    fn whole(l: *const ListNode, frame: *const Frame) bool {
        return frame.count >= l.least and (l.wish == no_node or frame.seen >= l.wish_least);
    }
};
pub const ObjectNode = struct {
    /// Those without a node are not allowed.
    names: Span = .{},
    must: u64 = 0,
    /// For names that are not among them.
    extra: u16 = no_node,
    /// With rules for those: which may be, and for each set of patterns that
    /// a name fits its node, in `links`.
    table: u16 = no_table,
    tags: Span = .{},
    /// How many properties, and whether some names ask for others.
    least: u32 = 0,
    most: u32 = none,
    tied: bool = false,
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
const Kind = enum { string, number, integer, boolean, null, array, object };
const Kinds = std.EnumSet(Kind);
/// The words that say what a value may be; all others are remarks.
const Word = enum {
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
    not,
    @"if",
    then,
    @"else",
    nullable,
    multipleOf,
    minProperties,
    maxProperties,
    patternProperties,
    propertyNames,
    dependentRequired,
    dependentSchemas,
    dependencies,
    unevaluatedProperties,
    additionalItems,
    unevaluatedItems,
    contains,
    minContains,
    maxContains,
};
const Words = std.EnumSet(Word);
/// One set of rules, with those of its words that are still to be looked at.
const Part = struct {
    v: Value,
    has: Words = .empty,
    /// The part that named it.
    from: u8 = top,

    const top = 255;
};
/// All that must hold for one value.
const Parts = struct {
    all: [24]Part = undefined,
    n: usize = 0,
    looked: usize = 0,
    /// A "$ref" led here.
    led: bool = false,

    /// `at` is `above` or was named by it, by way of others or not.
    fn under(p: *const Parts, at: usize, above: usize) bool {
        var i = at;
        while (i != above) {
            if (p.all[i].from == Part.top) return false;
            i = p.all[i].from;
        }
        return true;
    }
    /// One of the parts with a bit was named by `at`.
    fn covered(p: *const Parts, bits: u64, at: usize) bool {
        return for (0..p.n) |i| {
            if ((bits >> @intCast(i)) & 1 != 0 and p.under(i, at)) break true;
        } else false;
    }
};
const Named = struct { text: Span, key: Value };
const Names = struct { all: [most_props]Named = undefined, n: usize = 0 };

/// A member, also when it is null, and when its name is written with escapes.
fn memberOf(v: Value, key: []const u8) ?Value {
    var it = v.members();
    while (it.next()) |m| if (nameIs(m.key, key)) return m.value;
    return null;
}
fn nameIs(v: Value, name: []const u8) bool {
    var b: [4 * most_name]u8 = undefined;
    return std.mem.eql(u8, v.text(&b) catch return false, name);
}
fn nth(list: Value, i: usize) ?Value {
    var it = list.items();
    var n: usize = 0;
    while (it.next()) |x| : (n += 1) if (n == i) return x;
    return null;
}
fn sizeOf(v: Value) usize {
    var n: usize = 0;
    var it = v.items();
    while (it.next()) |_| n += 1;
    var of = v.members();
    while (of.next()) |_| n += 1;
    return n;
}
fn kindOf(v: Value) Kinds {
    return switch (v.raw[0]) {
        '"' => .initOne(.string),
        '{' => .initOne(.object),
        '[' => .initOne(.array),
        't', 'f' => .initOne(.boolean),
        'n' => .initOne(.null),
        else => if (v.int() != null) .initMany(&.{ .number, .integer }) else .initOne(.number),
    };
}
/// The same value, however it is written.
fn equal(a: Value, b: Value) bool {
    if (a.raw.len == 0 or b.raw.len == 0) return false;
    if (a.float()) |x| return if (b.float()) |y| x == y else false;
    if (a.raw[0] != b.raw[0]) return false;
    if (a.isString()) {
        var x: [4096]u8 = undefined;
        var y: [4096]u8 = undefined;
        return std.mem.eql(u8, a.text(&x) catch return false, b.text(&y) catch return false);
    }
    if (a.isArray()) {
        var x = a.items();
        var y = b.items();
        while (x.next()) |v| if (!equal(v, y.next() orelse return false)) return false;
        return y.next() == null;
    }
    if (a.isObject()) {
        if (sizeOf(a) != sizeOf(b)) return false;
        var x = a.members();
        while (x.next()) |m| {
            var name: [1024]u8 = undefined;
            const other = memberOf(b, m.key.text(&name) catch return false) orelse return false;
            if (!equal(m.value, other)) return false;
        }
        return true;
    }
    return std.mem.eql(u8, a.raw, b.raw);
}
/// "node", or "https://x.org/node" where only "node" is written.
fn sameId(v: Value, name: []const u8) bool {
    const id = std.mem.trimEnd(u8, v.word(), "#");
    if (id.len == 0) return false;
    return std.mem.eql(u8, id, name) or (id.len > name.len and std.mem.endsWith(u8, id, name) and (id[id.len - name.len - 1] == '/' or name[0] == '/'));
}
/// The part of the schema that calls itself so by one of the `keys`.
fn seek(v: Value, keys: []const []const u8, name: []const u8, deep: usize) ?Value {
    if (deep > 40) return null;
    for (keys) |key| if (sameId(v.get(key), name)) return v;
    var it = v.items();
    while (it.next()) |x| if (seek(x, keys, name, deep + 1)) |found| return found;
    var of = v.members();
    while (of.next()) |m| if (seek(m.value, keys, name, deep + 1)) |found| return found;
    return null;
}

pub const Error = error{Refused};
/// `Nothing`: no value fits, which may be well for one of several choices.
const Halt = error{ Refused, Nothing };

const most_nodes = 2048;
pub const Form = struct {
    nodes: [most_nodes]Node = undefined,
    node_count: usize = 0,
    /// Objects and lists that a value has at least, itself included.
    levels: [most_nodes]u16 = undefined,
    links: [8192]u16 = undefined,
    link_count: usize = 0,
    spans: [2048]Span = undefined,
    span_count: usize = 0,
    props: [2048]Prop = undefined,
    /// For each property those that must come with it.
    needs: [2048]u64 = undefined,
    prop_count: usize = 0,
    store: patterns.Store = .{},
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
    maker: patterns.Maker = .{},
    /// What a "$ref" led to, by all the rules that meet there. Without a
    /// node: nothing fits.
    refs: [512]struct { key: u64, node: u16 } = undefined,
    ref_count: usize = 0,
    strict: [128]struct { node: u16, key: u64 } = undefined,
    strict_count: usize = 0,
    /// The "oneOf" whose choices are not apart by themselves.
    overlaps: [32]u64 = undefined,
    overlap_count: usize = 0,
    /// Rules that were written out of others.
    made: [64 << 10]u8 = undefined,
    made_count: usize = 0,
    room: [8192]u8 = undefined,
    path: [2048]u8 = undefined,
    hint: [200]u8 = undefined,
    hint_len: usize = 0,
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
        inline for (.{ "node_count", "link_count", "span_count", "prop_count", "byte_count", "tool_count", "ref_count", "strict_count", "why_len" }) |name| @field(f, name) = 0;
        f.root = no_node;
        f.free = null;
        f.tool = "";
        f.serial = serial;
        f.store.reset();
    }
    /// `raw` is a schema, or {"type":"json_object"} for an object of any kind.
    pub fn open(f: *Form, raw: []const u8) Error!void {
        const v = Value.parse(raw);
        if (!v.isObject()) return f.no("a form is a JSON schema in an object", .{});
        f.top = v;
        if (v.get("type").is("json_object")) {
            f.root = try f.openObject();
            _ = try f.settle(f.root);
        } else f.root = try f.make(v);
    }
    /// Calls of the tools in the request's list. `held`: also what a tool is
    /// given must fit its parameters; else it is any object.
    pub fn openTools(f: *Form, raw: []const u8, held: bool) Error!void {
        return f.openToolsBut(raw, held, "");
    }
    /// `only`: the one tool that may be called; empty: all.
    pub fn openToolsBut(f: *Form, raw: []const u8, held: bool, only: []const u8) Error!void {
        var names: [128]Value = undefined;
        var it = Value.parse(raw).items();
        while (it.next()) |t| {
            const inner = t.get("function");
            const v = if (inner.there()) inner else t;
            f.tool = v.get("name").word();
            if (f.tool.len == 0 or f.tool.len > Watch.most) return f.no("a tool needs a name of at most {d} letters", .{Watch.most});
            if (only.len > 0 and !std.mem.eql(u8, f.tool, only)) continue;
            if (f.tool_count == f.tools.len) return f.no("there are more than {d} tools", .{f.tools.len});
            f.top = v.get("parameters");
            const i = if (held and f.top.there()) try f.make(f.top) else try f.openObject();
            if (!f.areObjects(i, 0)) return f.no("they must be an object", .{});
            const name = try f.nameOf(v.get("name"));
            if (f.toolNamed(f.textOf(name)) != null) return f.no("there are two tools of this name", .{});
            names[f.tool_count] = v.get("name");
            // What a call without a mark has after its name: with its end.
            const brace = try f.literals(&.{.{ .raw = "}" }});
            f.bare[f.tool_count] = try f.add(.{ .row = .{ .parts = try f.addLinks(&.{ i, brace }) } });
            f.tools[f.tool_count] = .{ .text = name, .node = i };
            f.tool_count += 1;
            _ = try f.settle(i);
            // A call puts it into an object, in a list.
            if (f.levels[i] > most_depth - 2) return f.no("they are nested too deep", .{});
        }
        f.tool = "";
        if (f.tool_count == 0) return if (only.len > 0) f.no("there is no tool of the name that must be called", .{}) else f.no("the list of tools is empty", .{});
        const name = try f.literals(names[0..f.tool_count]);
        const any = try f.openObject();
        const one = try f.callOf("arguments", any, name);
        f.closing = try f.literals(&.{.{ .raw = "</tool_call>" }});
        f.calls[@backingInt(Way.one)] = try f.add(.{ .row = .{ .parts = try f.addLinks(&.{ one, f.closing }) } });
        const other = try f.callOf("parameters", any, name);
        f.calls[@backingInt(Way.parameters)] = try f.add(.{ .row = .{ .parts = try f.addLinks(&.{other}), .again = true } });
        const list = try f.add(.{ .list = .{ .rest = one, .least = 1 } });
        f.calls[@backingInt(Way.list)] = list;
        _ = try f.settle(list);
    }
    fn areObjects(f: *const Form, i: u16, deep: usize) bool {
        return switch (f.nodes[i]) {
            .object => true,
            .choice => |s| deep < 32 and for (f.linked(s)) |k| {
                if (!f.areObjects(k, deep + 1)) break false;
            } else true,
            else => false,
        };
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

    pub fn textOf(f: *const Form, s: Span) []const u8 {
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

    /// The node for a schema and all that it leads to. Where two choices of a
    /// "oneOf" might both fit it is made once more, now with the rule that
    /// the others do not fit.
    fn make(f: *Form, v: Value) Error!u16 {
        const before = f.counts();
        f.overlap_count = 0;
        while (true) {
            f.ref_count = 0;
            f.strict_count = 0;
            f.made_count = 0;
            f.hint_len = 0;
            const i = f.compile(v, 0) catch |err| {
                if (f.overlap_count > 0) return f.no("a value might fit two choices of a \"oneOf\", and no rule can keep them apart; \"anyOf\" is done", .{});
                if (err == error.Nothing) return f.no("no value fits it: {s}", .{f.hint[0..f.hint_len]});
                return error.Refused;
            };
            const twice = try f.settle(i) orelse return i;
            if (f.overlap_count == f.overlaps.len) return f.no("it is too large", .{});
            f.overlaps[f.overlap_count] = twice;
            f.overlap_count += 1;
            f.restore(before);
        }
    }
    const Counts = struct { nodes: usize, links: usize, spans: usize, props: usize, bytes: usize, tables: usize, rows: usize, marks: usize, free: ?u16 };
    fn counts(f: *const Form) Counts {
        return .{ .nodes = f.node_count, .links = f.link_count, .spans = f.span_count, .props = f.prop_count, .bytes = f.byte_count, .tables = f.store.table_count, .rows = f.store.row_count, .marks = f.store.mark_count, .free = f.free };
    }
    fn restore(f: *Form, c: Counts) void {
        f.node_count = c.nodes;
        f.link_count = c.links;
        f.span_count = c.spans;
        f.prop_count = c.props;
        f.byte_count = c.bytes;
        f.store.table_count = c.tables;
        f.store.row_count = c.rows;
        f.store.mark_count = c.marks;
        f.free = c.free;
    }
    /// No value can fit; said to the person only when it is so for the whole.
    fn nothing(f: *Form, comptime format: []const u8, args: anytype) Halt {
        const s = std.fmt.bufPrint(&f.hint, format, args) catch &f.hint;
        f.hint_len = s.len;
        return error.Nothing;
    }
    fn tell(f: *Form, err: patterns.Error) Halt {
        return switch (err) {
            error.Refused => f.no("{s}", .{f.maker.why}),
            error.TooLarge => f.no("a pattern, or it together with the lengths, is too large to be kept to", .{}),
            error.Nothing => f.nothing("no text fits its patterns and lengths", .{}),
        };
    }

    // Parts that must all hold are looked at together: those of an "allOf",
    // what a "$ref" leads to, and the rules beside them.

    fn compile(f: *Form, v: Value, deep: usize) Halt!u16 {
        var p: Parts = .{};
        try f.join(&p, v, null);
        return f.together(&p, deep);
    }
    fn together(f: *Form, p: *Parts, deep: usize) Halt!u16 {
        if (deep > 48) return f.no("its parts are nested too deep", .{});
        try f.expand(p);
        if (!p.led) return f.chosen(p, deep);
        // It is known before it is made, so that it can lead to itself.
        var key: u64 = 0;
        for (p.all[0..p.n]) |*x| key +%= std.hash.Wyhash.hash(3, x.v.raw);
        for (f.refs[0..f.ref_count]) |r| if (r.key == key) return if (r.node == no_node) error.Nothing else r.node;
        if (f.ref_count == f.refs.len) return f.no("it is too large", .{});
        const at = f.ref_count;
        const i = try f.add(.{ .choice = .{} });
        f.refs[at] = .{ .key = key, .node = i };
        f.ref_count += 1;
        const to = f.chosen(p, deep) catch |err| {
            f.refs[at].node = no_node;
            return err;
        };
        f.nodes[i].choice = try f.addLinks(&.{to});
        return i;
    }
    /// One more that must hold; `from` is the part that names it.
    fn join(f: *Form, p: *Parts, v: Value, from: ?usize) Halt!void {
        for (p.all[0..p.n], 0..) |*x, i| if (std.mem.eql(u8, x.v.raw, v.raw)) {
            if (from) |at| if (p.under(at, i)) return f.no("a \"$ref\" leads to itself", .{});
            return;
        };
        if (p.n == p.all.len) return f.no("more than {d} sets of rules meet in one place", .{p.all.len});
        p.all[p.n] = .{ .v = v, .from = if (from) |at| @intCast(at) else Part.top };
        p.n += 1;
    }
    fn wordsOf(f: *Form, v: Value) Error!Words {
        var out: Words = .empty;
        var it = v.members();
        while (it.next()) |m| {
            const name = m.key.word();
            const w = std.meta.stringToEnum(Word, name) orelse {
                // Rules of old or rare kinds; all else is a remark.
                for ([_][]const u8{ "$dynamicRef", "$recursiveRef", "extends", "disallow", "divisibleBy" }) |x| if (std.mem.eql(u8, x, name)) return f.no("\"{s}\" is not done here", .{x});
                continue;
            };
            if (w == .@"const" or !std.mem.eql(u8, m.value.raw, "null")) out.insert(w);
        }
        return out;
    }
    fn expand(f: *Form, p: *Parts) Halt!void {
        while (p.looked < p.n) : (p.looked += 1) {
            const at = p.looked;
            const v = p.all[at].v;
            if (std.mem.eql(u8, v.raw, "true")) continue;
            if (std.mem.eql(u8, v.raw, "false")) return f.nothing("a part of it is \"false\"", .{});
            if (!v.isObject()) return f.no("each part of a schema must be an object", .{});
            var has = try f.wordsOf(v);
            if (has.contains(.@"$ref")) {
                p.led = true;
                try f.join(p, try f.refer(v.get("$ref")), at);
            }
            var parts = v.get("allOf").items();
            while (parts.next()) |x| try f.join(p, x, at);
            for ([_][]const u8{ "dependentSchemas", "dependencies" }) |key| {
                var it = v.get(key).members();
                while (it.next()) |m| if (!m.value.isArray()) {
                    const from = f.made_count;
                    try f.write("{{\"anyOf\":[{{\"properties\":{{{s}:false}}}},{{\"allOf\":[{{\"required\":[{s}]}},{s}]}}]}}", .{ m.key.raw, m.key.raw, m.value.raw });
                    try f.join(p, f.written(from), at);
                };
            }
            if (has.contains(.@"if") and (has.contains(.then) or has.contains(.@"else"))) {
                const when = v.get("if").raw;
                const then = v.get("then");
                const other = v.get("else");
                const from = f.made_count;
                try f.write("{{\"anyOf\":[{{\"allOf\":[{s},{s}]}},{{\"allOf\":[{{\"not\":{s}}},{s}]}}]}}", .{ when, if (then.there()) then.raw else "true", when, if (other.there()) other.raw else "true" });
                try f.join(p, f.written(from), at);
            }
            if (has.contains(.not)) if (try f.opposite(v.get("not"))) |x| {
                has.remove(.not);
                try f.join(p, x, at);
            };
            for ([_]Word{ .@"$ref", .allOf, .dependentSchemas, .@"if", .then, .@"else" }) |w| has.remove(w);
            p.all[at].has = has;
        }
    }
    fn write(f: *Form, comptime format: []const u8, args: anytype) Error!void {
        const s = std.fmt.bufPrint(f.made[f.made_count..], format, args) catch return f.no("it is too large", .{});
        f.made_count += s.len;
    }
    fn written(f: *const Form, from: usize) Value {
        return .{ .raw = f.made[from..f.made_count] };
    }
    /// A schema for what does not fit `x`: one of its rules is not kept.
    /// Null when it is a rule that is looked at where it is needed.
    fn opposite(f: *Form, x: Value) Halt!?Value {
        if (std.mem.eql(u8, x.raw, "false")) return .{ .raw = "true" };
        if (std.mem.eql(u8, x.raw, "true")) return f.nothing("a \"not\" takes all values away", .{});
        if (!x.isObject()) return f.no("\"not\" must be a schema", .{});
        const has = try f.wordsOf(x);
        const plain: Words = .initMany(&.{ .type, .@"enum", .@"const", .pattern, .format });
        if (has.count() == 1 and has.subsetOf(plain)) return null;
        // (each piece is written behind the one before it)
        const from = f.made_count;
        try f.write("{{\"anyOf\":[", .{});
        const open_len = f.made_count;
        var it = has.iterator();
        while (it.next()) |w| {
            const r = memberOf(x, @tagName(w)).?;
            const kind: []const u8 = switch (w) {
                .minLength, .maxLength => "string",
                .minItems, .maxItems => "array",
                else => "object",
            };
            switch (w) {
                .type, .@"enum", .@"const", .pattern, .format => try f.either(open_len, "{{\"not\":{{\"{t}\":{s}}}}}", .{ w, r.raw }),
                .minimum => try f.either(open_len, "{{\"type\":\"number\",\"exclusiveMaximum\":{s}}}", .{r.raw}),
                .exclusiveMinimum => try f.either(open_len, "{{\"type\":\"number\",\"maximum\":{s}}}", .{r.raw}),
                .maximum => try f.either(open_len, "{{\"type\":\"number\",\"exclusiveMinimum\":{s}}}", .{r.raw}),
                .exclusiveMaximum => try f.either(open_len, "{{\"type\":\"number\",\"minimum\":{s}}}", .{r.raw}),
                .minLength, .minItems, .minProperties => {
                    const n = r.int() orelse return f.no("\"{t}\" must be a whole number from 0 on", .{w});
                    if (n > 0) try f.either(open_len, "{{\"type\":\"{s}\",\"max{s}\":{d}}}", .{ kind, @tagName(w)[3..], n - 1 });
                },
                .maxLength, .maxItems, .maxProperties => {
                    const n = r.int() orelse return f.no("\"{t}\" must be a whole number from 0 on", .{w});
                    try f.either(open_len, "{{\"type\":\"{s}\",\"min{s}\":{d}}}", .{ kind, @tagName(w)[3..], n +| 1 });
                },
                .required => {
                    var names = r.items();
                    while (names.next()) |k| try f.either(open_len, "{{\"type\":\"object\",\"properties\":{{{s}:false}}}}", .{k.raw});
                },
                .properties => {
                    var names = r.members();
                    while (names.next()) |m| try f.either(open_len, "{{\"type\":\"object\",\"required\":[{s}],\"properties\":{{{s}:{{\"not\":{s}}}}}}}", .{ m.key.raw, m.key.raw, m.value.raw });
                },
                .items => if (r.isArray()) return f.no("the opposite of a list of \"items\" is not done here", .{}) else try f.either(open_len, "{{\"type\":\"array\",\"contains\":{{\"not\":{s}}}}}", .{r.raw}),
                .contains => {
                    if (has.contains(.minContains) or has.contains(.maxContains)) return f.no("the opposite of \"minContains\" and \"maxContains\" is not done here", .{});
                    try f.either(open_len, "{{\"type\":\"array\",\"items\":{{\"not\":{s}}}}}", .{r.raw});
                },
                .allOf => {
                    var parts = r.items();
                    while (parts.next()) |k| try f.either(open_len, "{{\"not\":{s}}}", .{k.raw});
                },
                .anyOf, .oneOf => {
                    var parts = r.items();
                    var n: usize = 0;
                    try f.either(open_len, "{{\"allOf\":[", .{});
                    while (parts.next()) |k| : (n += 1) try f.write("{s}{{\"not\":{s}}}", .{ if (n == 0) "" else ",", k.raw });
                    try f.write("]}}", .{});
                    if (w == .oneOf and n > 1) return f.no("the opposite of \"oneOf\" is not done here", .{});
                },
                .not => try f.either(open_len, "{s}", .{r.raw}),
                .@"$ref" => try f.either(open_len, "{{\"not\":{s}}}", .{(try f.refer(r)).raw}),
                .nullable => if (r.yes(false)) return f.no("the opposite of \"nullable\" is not done here", .{}),
                .uniqueItems, .additionalProperties, .unevaluatedProperties, .additionalItems, .unevaluatedItems => if (!std.mem.eql(u8, r.raw, if (w == .uniqueItems) "false" else "true")) return f.no("the opposite of \"{t}\" is not done here", .{w}),
                .minContains, .maxContains => {},
                else => return f.no("the opposite of \"{t}\" is not done here", .{w}),
            }
        }
        if (f.made_count == open_len) return f.nothing("a \"not\" takes all values away", .{});
        try f.write("]}}", .{});
        return f.written(from);
    }
    fn either(f: *Form, open_len: usize, comptime format: []const u8, args: anytype) Error!void {
        if (f.made_count > open_len) try f.write(",", .{});
        try f.write(format, args);
    }

    fn chosen(f: *Form, p: *Parts, deep: usize) Halt!u16 {
        for (p.all[0..p.n], 0..) |*x, at| for ([_]Word{ .anyOf, .oneOf }) |w| if (x.has.contains(w)) {
            x.has.remove(w);
            return f.choiceOf(p, at, w, deep);
        };
        return f.single(p, deep);
    }
    /// Each choice together with all that stands beside it.
    fn choiceOf(f: *Form, p: *const Parts, at: usize, w: Word, deep: usize) Halt!u16 {
        const v = p.all[at].v.get(@tagName(w));
        const key = std.hash.Wyhash.hash(4, v.raw);
        const strict = w == .oneOf;
        const split = strict and std.mem.findScalar(u64, f.overlaps[0..f.overlap_count], key) != null;
        var all: [64]u16 = undefined;
        var n: usize = 0;
        var seen: usize = 0;
        var it = v.items();
        while (it.next()) |x| : (seen += 1) {
            if (n == all.len) return f.no("it has more than {d} choices in one place", .{all.len});
            all[n] = f.branch(p, x, at, if (split) v else .{}, seen, deep) catch |err| switch (err) {
                error.Nothing => continue,
                error.Refused => return error.Refused,
            };
            n += 1;
        }
        if (seen == 0) return f.no("a list of choices is empty", .{});
        if (n == 0) return error.Nothing;
        if (n == 1) return all[0];
        const i = try f.add(.{ .choice = try f.addLinks(all[0..n]) });
        if (strict and !split) {
            if (f.strict_count == f.strict.len) return f.no("it is too large", .{});
            f.strict[f.strict_count] = .{ .node = i, .key = key };
            f.strict_count += 1;
        }
        return i;
    }
    fn branch(f: *Form, p: *const Parts, x: Value, at: usize, rivals: Value, own: usize, deep: usize) Halt!u16 {
        var q = p.*;
        q.led = false;
        try f.join(&q, x, at);
        var it = rivals.items();
        var i: usize = 0;
        while (it.next()) |r| : (i += 1) if (i != own) {
            const from = f.made_count;
            try f.write("{{\"not\":{s}}}", .{r.raw});
            try f.join(&q, f.written(from), at);
        };
        return f.together(&q, deep + 1);
    }

    /// No choices are left: a node for each kind of value.
    fn single(f: *Form, p: *Parts, deep: usize) Halt!u16 {
        const kinds = try f.kindsOf(p);
        var has: Words = .empty;
        for (p.all[0..p.n]) |*x| has.setUnion(x.has);
        if (has.contains(.@"enum") or has.contains(.@"const")) return f.listed(p, kinds);
        has.remove(.type);
        has.remove(.nullable);
        if (has.count() == 0 and kinds.count() == Kinds.full.count()) return f.anything();
        if (kinds.contains(.number) and !kinds.contains(.integer)) return f.no("a number that must not be a whole one is not done here", .{});
        var all: [8]u16 = undefined;
        var n: usize = 0;
        var each = kinds.iterator();
        while (each.next()) |kind| {
            // Every whole number is a number.
            if (kind == .integer and kinds.contains(.number)) continue;
            const got: Halt!u16 = switch (kind) {
                .string => f.textNode(p),
                .number, .integer => f.numberNode(p, kind == .integer),
                .boolean => f.scalars(p, &.{ .{ .raw = "true" }, .{ .raw = "false" } }),
                .null => f.scalars(p, &.{.{ .raw = "null" }}),
                .array => f.listNode(p, deep),
                .object => f.objectNode(p, deep),
            };
            all[n] = got catch |err| switch (err) {
                error.Nothing => continue,
                error.Refused => return error.Refused,
            };
            n += 1;
        }
        if (n == 0) return error.Nothing;
        if (n == 1) return all[0];
        return f.add(.{ .choice = try f.addLinks(all[0..n]) });
    }
    /// By its types, or by the rules it has: those for a kind of value only
    /// make sense when that kind is meant.
    fn kindsOf(f: *Form, p: *const Parts) Halt!Kinds {
        var out: Kinds = .full;
        var meant: Kinds = .empty;
        var said = false;
        for (p.all[0..p.n]) |*x| {
            if (x.has.contains(.type)) {
                said = true;
                out.setIntersection(try f.typesOf(x.v.get("type"), x.v.get("nullable").yes(false)));
            }
            if (x.has.contains(.@"enum") or x.has.contains(.@"const")) said = true;
            if (x.has.contains(.not)) {
                said = true;
                const no_such = x.v.get("not");
                const t = no_such.get("type");
                if (t.there()) out = out.differenceWith(try f.typesOf(t, false));
                if (no_such.get("pattern").there() or no_such.get("format").there()) out.setIntersection(.initOne(.string));
            }
            inline for (.{
                .{ Kind.object, .{ Word.properties, Word.required, Word.additionalProperties, Word.minProperties, Word.maxProperties, Word.patternProperties, Word.propertyNames, Word.dependentRequired, Word.dependencies, Word.unevaluatedProperties } },
                .{ Kind.array, .{ Word.items, Word.prefixItems, Word.minItems, Word.maxItems, Word.uniqueItems, Word.contains, Word.additionalItems, Word.unevaluatedItems } },
                .{ Kind.string, .{ Word.minLength, Word.maxLength, Word.pattern, Word.format } },
                .{ Kind.number, .{ Word.minimum, Word.maximum, Word.exclusiveMinimum, Word.exclusiveMaximum, Word.multipleOf } },
            }) |rule| {
                inline for (rule[1]) |w| if (x.has.contains(w)) meant.insert(rule[0]);
            }
        }
        if (meant.contains(.number)) meant.insert(.integer);
        if (!said and meant.count() > 0) out = meant;
        if (out.count() == 0) return f.nothing("its types exclude each other", .{});
        return out;
    }
    fn typesOf(f: *Form, t: Value, or_null: bool) Error!Kinds {
        var out: Kinds = .empty;
        var it = t.items();
        var one: ?Value = if (t.isArray()) it.next() else t;
        while (one) |x| : (one = if (t.isArray()) it.next() else null) {
            const kind = std.meta.stringToEnum(Kind, x.word()) orelse return f.no("the type {s} is not known", .{x.raw[0..@min(x.raw.len, 60)]});
            out.insert(kind);
            if (kind == .number) out.insert(.integer);
        }
        if (out.count() == 0) return f.no("its list of types is empty", .{});
        if (or_null) out.insert(.null);
        return out;
    }
    /// The values of an "enum" or "const" that keep all other rules.
    fn listed(f: *Form, p: *const Parts, kinds: Kinds) Halt!u16 {
        const own = for (p.all[0..p.n]) |*x| {
            if (x.has.contains(.@"const") or x.has.contains(.@"enum")) break x;
        } else unreachable;
        const only: ?Value = if (own.has.contains(.@"const")) memberOf(own.v, "const") else null;
        const list = own.v.get("enum");
        if (only == null and !list.isArray()) return f.no("\"enum\" must be a list", .{});
        var all: [512]Value = undefined;
        var n: usize = 0;
        var values = list.items();
        while (if (only != null) only else values.next()) |x| {
            const right = for (p.all[0..p.n]) |*part| {
                if (!try f.holds(part.v, x, 0)) break false;
            } else kinds.intersectWith(kindOf(x)).count() > 0;
            if (right) {
                if (n == all.len) return f.no("it lists more than {d} values", .{all.len});
                all[n] = x;
                n += 1;
            }
            if (only != null) break;
        }
        if (n == 0) return f.nothing("its list of values is empty, or none of them keeps the other rules", .{});
        return f.literals(all[0..n]);
    }
    /// What the "not" beside it takes out one by one.
    fn takenOut(f: *Form, p: *const Parts, out: []Value) Error![]Value {
        var n: usize = 0;
        for (p.all[0..p.n]) |*x| if (x.has.contains(.not)) {
            const v = x.v.get("not");
            const one = memberOf(v, "const");
            var it = v.get("enum").items();
            while (if (one != null) one else it.next()) |k| {
                if (n == out.len) return f.no("a \"not\" lists more than {d} values", .{out.len});
                out[n] = k;
                n += 1;
                if (one != null) break;
            }
        };
        return out[0..n];
    }
    fn scalars(f: *Form, p: *const Parts, all: []const Value) Halt!u16 {
        var room: [64]Value = undefined;
        const out = try f.takenOut(p, &room);
        var left: [2]Value = undefined;
        var n: usize = 0;
        for (all) |x| {
            for (out) |k| {
                if (std.mem.eql(u8, k.raw, x.raw)) break;
            } else {
                left[n] = x;
                n += 1;
            }
        }
        if (n == 0) return f.nothing("a \"not\" takes all values away", .{});
        return f.literals(left[0..n]);
    }

    /// Where a "$ref" leads: only inside of this schema.
    fn refer(f: *Form, v: Value) Error!Value {
        const said = v.text(&f.room) catch return f.no("a \"$ref\" is broken or too long", .{});
        if (said.len > f.path.len) return f.no("a \"$ref\" is broken or too long", .{});
        const name = f.path[0..said.len];
        @memcpy(name, said);
        const shown = name[0..@min(name.len, 80)];
        const hash = std.mem.findScalar(u8, name, '#') orelse name.len;
        var to = f.top;
        if (hash > 0 and !sameId(f.top.get("$id"), name[0..hash]) and !sameId(f.top.get("id"), name[0..hash])) to = seek(f.top, &.{ "$id", "id" }, name[0..hash], 0) orelse return f.no("\"$ref\" only leads to other parts of the same schema, not to \"{s}\"", .{shown});
        if (hash + 1 >= name.len) return to;
        // Written as in a URL.
        const part = f.path[hash + 1 .. name.len];
        var n: usize = 0;
        var i: usize = 0;
        while (i < part.len) : (n += 1) {
            const coded = part[i] == '%' and part.len - i > 2;
            part[n] = if (coded) std.fmt.parseInt(u8, part[i + 1 ..][0..2], 16) catch part[i] else part[i];
            i += if (coded) 3 else 1;
        }
        if (part[0] != '/') return seek(to, &.{ "$anchor", "$dynamicAnchor" }, part[0..n], 0) orelse return f.no("\"$ref\" to \"{s}\" leads nowhere", .{shown});
        var names = std.mem.splitScalar(u8, part[1..n], '/');
        while (names.next()) |x| {
            var b: [most_name]u8 = undefined;
            if (x.len > b.len) return f.no("a name in \"$ref\" is too long", .{});
            var len: usize = 0;
            var k: usize = 0;
            while (k < x.len) : (len += 1) {
                const special = x[k] == '~' and k + 1 < x.len;
                b[len] = if (special) (if (x[k + 1] == '1') '/' else '~') else x[k];
                k += if (special) 2 else 1;
            }
            const next = if (to.isArray()) nth(to, std.fmt.parseInt(usize, b[0..len], 10) catch none) else memberOf(to, b[0..len]);
            to = next orelse .{};
        }
        if (!to.there()) return f.no("\"$ref\" to \"{s}\" leads nowhere", .{shown});
        return to;
    }

    /// The largest (or smallest) of what the parts say.
    fn countOf(f: *Form, p: *const Parts, w: Word, usual: u32) Error!u32 {
        var out: ?u32 = null;
        for (p.all[0..p.n]) |*x| if (x.has.contains(w)) {
            const got = x.v.get(@tagName(w));
            const n = got.int() orelse -1;
            if (n < 0) return f.no("\"{t}\" must be a whole number from 0 on", .{w});
            const v: u32 = @intCast(@min(n, none - 1));
            const old = out orelse v;
            out = if (usual == none) @min(v, old) else @max(v, old);
        };
        return out orelse usual;
    }

    // Lists.

    /// The items that a part has a place for, and the rule for the others.
    fn places(v: Value) Value {
        const own = v.get("prefixItems");
        if (own.there()) return own;
        const old = v.get("items");
        return if (old.isArray()) old else .{};
    }
    fn restOf(v: Value) Value {
        const x = v.get("items");
        return if (x.isArray()) v.get("additionalItems") else x;
    }
    /// The rules for item `i`; null: for all behind those with a place.
    fn itemRules(f: *Form, p: *const Parts, i: ?usize, to: *Parts) Halt!void {
        var covers: u64 = 0;
        for (p.all[0..p.n], 0..) |*x, at| {
            const own: ?Value = if (i) |k| nth(places(x.v), k) else null;
            const rule = own orelse restOf(x.v);
            if (!rule.there()) continue;
            covers |= @as(u64, 1) << @intCast(at);
            try f.join(to, rule, null);
        }
        for (p.all[0..p.n], 0..) |*x, at| if (x.has.contains(.unevaluatedItems) and !p.covered(covers, at)) try f.join(to, x.v.get("unevaluatedItems"), null);
    }
    fn orNone(got: Halt!u16) Error!u16 {
        return got catch |err| switch (err) {
            error.Nothing => no_node,
            error.Refused => error.Refused,
        };
    }
    fn listNode(f: *Form, p: *const Parts, deep: usize) Halt!u16 {
        var out: ListNode = .{ .least = try f.countOf(p, .minItems, 0), .most = try f.countOf(p, .maxItems, none) };
        var long: usize = 0;
        for (p.all[0..p.n]) |*x| {
            var n: usize = 0;
            var it = places(x.v).items();
            while (it.next()) |_| n += 1;
            long = @max(long, n);
        }
        var all: [64]u16 = undefined;
        if (long > all.len) return f.no("a list has more than {d} items with a place of their own", .{all.len});
        for (0..long) |i| {
            var sub: Parts = .{};
            try f.itemRules(p, i, &sub);
            all[i] = try orNone(f.together(&sub, deep + 1));
            if (all[i] != no_node) continue;
            out.most = @min(out.most, @as(u32, @intCast(i)));
            long = i;
            break;
        }
        out.first = try f.addLinks(all[0..long]);
        var rest: Parts = .{};
        try f.itemRules(p, null, &rest);
        out.rest = if (out.most <= long) no_node else try orNone(f.compiled(&rest, .{}, deep));
        try f.wishOf(p, &rest, &out, deep);
        if (out.rest == no_node) out.most = @min(out.most, @as(u32, @intCast(long)));
        for (p.all[0..p.n]) |*x| if (x.v.get("uniqueItems").yes(false)) {
            out.unique = true;
        };
        if (out.unique and out.most > 1) {
            var i = out.rest;
            while (i != no_node and f.nodes[i] == .choice and f.nodes[i].choice.len == 1) i = f.links[f.nodes[i].choice.at];
            if (long > 0 or out.wish != no_node or i == no_node or f.nodes[i] != .words or f.nodes[i].words.len > 64)
                return f.no("\"uniqueItems\" is only done for items of at most 64 values that are listed: a form does not remember what was written before", .{});
            out.most = @min(out.most, f.nodes[i].words.len);
        } else out.unique = false;
        if (out.least > out.most) return f.nothing("a list must have more items than it may have", .{});
        return f.add(.{ .list = out });
    }
    fn compiled(f: *Form, p: *const Parts, more: Value, deep: usize) Halt!u16 {
        var q = p.*;
        if (more.there()) try f.join(&q, more, null);
        return f.together(&q, deep + 1);
    }
    /// "contains": some items must also fit another rule.
    fn wishOf(f: *Form, p: *const Parts, rest: *const Parts, out: *ListNode, deep: usize) Halt!void {
        var rule: ?*const Part = null;
        for (p.all[0..p.n]) |*x| if (x.has.contains(.contains)) {
            if (rule != null) return f.no("two \"contains\" for one list are not done here", .{});
            rule = x;
        };
        const v = (rule orelse return).v;
        const least = v.get("minContains").int() orelse 1;
        const most = v.get("maxContains").int() orelse none;
        if (least < 0 or most < 0) return f.no("\"minContains\" and \"maxContains\" must be whole numbers from 0 on", .{});
        if (least > most) return f.nothing("a list must contain more than it may", .{});
        if (least == 0 and most >= none) return;
        out.wish_least = @intCast(@min(least, none - 1));
        out.wish_most = @intCast(@min(most, none));
        const what = v.get("contains");
        const wish = if (out.rest == no_node) no_node else try orNone(f.compiled(rest, what, deep));
        if (wish == no_node) {
            if (least > 0 and out.first.len > 0) return f.no("\"contains\" is only done for items that have no place of their own", .{});
            if (least > 0) return f.nothing("a list must contain what it may not have", .{});
            return;
        }
        if (most < none) {
            const from = f.made_count;
            try f.write("{{\"not\":{s}}}", .{what.raw});
            out.rest = try orNone(f.compiled(rest, f.written(from), deep));
        }
        const long: u32 = out.first.len;
        out.least = @max(out.least, long +| out.wish_least);
        if (out.rest == no_node) {
            // Each item is one of them.
            out.rest = wish;
            out.most = @min(out.most, long +| out.wish_most);
            out.wish_least = 0;
            return;
        }
        out.wish = wish;
    }

    // Objects.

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
    /// The place of a name among those that are known; new ones are added.
    fn placeOf(f: *Form, names: *Names, key: Value) Error!usize {
        const at = f.byte_count;
        const text = try f.nameOf(key);
        for (names.all[0..names.n], 0..) |x, i| if (std.mem.eql(u8, f.textOf(x.text), f.textOf(text))) {
            f.byte_count = at;
            return i;
        };
        if (names.n == names.all.len) return f.no("an object has more than {d} properties", .{names.all.len});
        names.all[names.n] = .{ .text = text, .key = key };
        names.n += 1;
        return names.n - 1;
    }
    /// The lists of names that a name asks for; "dependencies" is their old
    /// word.
    const tying = [_][]const u8{ "dependentRequired", "dependencies" };

    fn objectNode(f: *Form, p: *const Parts, deep: usize) Halt!u16 {
        var names: Names = .{};
        var patterned = false;
        var closed = false;
        for (p.all[0..p.n]) |*x| {
            if (x.has.contains(.properties) and !x.v.get("properties").isObject()) return f.no("\"properties\" must be an object", .{});
            var it = x.v.get("properties").members();
            while (it.next()) |m| _ = try f.placeOf(&names, m.key);
            var must = x.v.get("required").items();
            while (must.next()) |k| _ = try f.placeOf(&names, k);
            for (tying) |key| {
                var ties = x.v.get(key).members();
                while (ties.next()) |m| if (m.value.isArray()) {
                    _ = try f.placeOf(&names, m.key);
                    var asks = m.value.items();
                    while (asks.next()) |k| _ = try f.placeOf(&names, k);
                };
            }
            if (x.v.get("patternProperties").isObject()) patterned = true;
            if (x.has.contains(.propertyNames)) {
                const rule = try f.nameRule(x.v);
                if (rule.isObject()) patterned = true else closed = closed or std.mem.eql(u8, rule.raw, "false");
                if (memberOf(rule, "const")) |one| {
                    closed = true;
                    if (one.isString()) _ = try f.placeOf(&names, one);
                }
                if (rule.get("enum").isArray()) {
                    closed = true;
                    var list = rule.get("enum").items();
                    while (list.next()) |k| if (k.isString()) {
                        _ = try f.placeOf(&names, k);
                    };
                }
            }
        }
        const n = names.n;
        std.sort.pdq(Named, names.all[0..n], f, struct {
            fn less(form: *Form, a: Named, b: Named) bool {
                return std.mem.lessThan(u8, form.textOf(a.text), form.textOf(b.text));
            }
        }.less);

        var out: ObjectNode = .{ .least = try f.countOf(p, .minProperties, 0), .most = try f.countOf(p, .maxProperties, none) };
        var nodes: [most_props]u16 = undefined;
        for (names.all[0..n], nodes[0..n]) |*x, *to| {
            to.* = no_node;
            const may = for (p.all[0..p.n]) |*part| {
                if (part.has.contains(.propertyNames) and !try f.holds(part.v.get("propertyNames"), x.key, 0)) break false;
            } else true;
            if (!may) continue;
            var sub: Parts = .{};
            try f.valueRules(p, x.key, 0, &sub);
            to.* = try orNone(f.together(&sub, deep + 1));
        }
        if (!closed and patterned) try f.extras(p, &names, &out, deep);
        if (!closed and !patterned) {
            var sub: Parts = .{};
            try f.valueRules(p, null, 0, &sub);
            out.extra = try orNone(f.together(&sub, deep + 1));
        }

        var needs: [most_props]u64 = @splat(0);
        for (p.all[0..p.n]) |*x| {
            var must = x.v.get("required").items();
            while (must.next()) |k| out.must |= @as(u64, 1) << @intCast(try f.placeOf(&names, k));
            for (tying) |key| {
                var ties = x.v.get(key).members();
                while (ties.next()) |m| if (m.value.isArray()) {
                    const i = try f.placeOf(&names, m.key);
                    var asks = m.value.items();
                    while (asks.next()) |k| needs[i] |= @as(u64, 1) << @intCast(try f.placeOf(&names, k));
                };
            }
        }
        // With what the names that are asked for ask for.
        for (0..n) |_| for (0..n) |i| {
            var left = needs[i];
            while (left != 0) : (left &= left - 1) needs[i] |= needs[@ctz(left)];
        };
        for (0..n) |i| if ((out.must >> @intCast(i)) & 1 != 0) {
            out.must |= needs[i];
        };
        var barred: u64 = 0;
        for (nodes[0..n], 0..) |node, i| if (node == no_node) {
            barred |= @as(u64, 1) << @intCast(i);
        };
        const gone = barred;
        for (0..n) |i| {
            const bit = @as(u64, 1) << @intCast(i);
            if (needs[i] & gone == 0 and @popCount(out.must | needs[i] | bit) <= out.most) continue;
            barred |= bit;
            nodes[i] = no_node;
        }
        if (out.must & barred != 0) return f.nothing("\"required\" names \"{s}\", but no such property is allowed", .{f.textOf(names.all[@ctz(out.must & barred)].text)});
        for (needs[0..n], 0..) |x, i| if (x != 0 and nodes[i] != no_node) {
            out.tied = true;
        };
        if (@popCount(out.must) > out.most or out.least > out.most) return f.nothing("an object must have more properties than it may have", .{});
        if (out.least > @popCount(out.must)) {
            const known = n - @popCount(barred);
            if (out.least > known + @intFromBool(out.extra != no_node)) {
                if (out.extra == no_node) return f.nothing("an object must have more properties than there are names", .{});
                return f.no("\"minProperties\" is only done up to one more than there are names in \"properties\": a form does not remember free names", .{});
            }
            if (out.tied and out.most != none) return f.no("\"minProperties\" and \"maxProperties\" together with names that ask for others are not done here", .{});
        }
        if (n > f.props.len - f.prop_count) return f.no("it is too large", .{});
        for (f.props[f.prop_count..][0..n], f.needs[f.prop_count..][0..n], names.all[0..n], nodes[0..n], needs[0..n]) |*to, *need, *x, node, k| {
            to.* = .{ .text = x.text, .node = node };
            need.* = k;
        }
        out.names = .{ .at = @intCast(f.prop_count), .len = @intCast(n) };
        f.prop_count += n;
        return f.add(.{ .object = out });
    }
    fn nameRule(f: *Form, v: Value) Error!Value {
        const rule = v.get("propertyNames");
        return if (rule.get("$ref").there()) f.refer(rule.get("$ref")) else rule;
    }
    /// The rules for the value of a property: of this name, or of one that
    /// fits the patterns whose bits are in `fits_which`, by their order.
    fn valueRules(f: *Form, p: *const Parts, key: ?Value, fits_which: u32, to: *Parts) Halt!void {
        var covers: u64 = 0;
        var i: usize = 0;
        for (p.all[0..p.n], 0..) |*x, at| {
            const bit = @as(u64, 1) << @intCast(at);
            if (key) |k| if (f.memberLike(x.v.get("properties"), k)) |own| {
                covers |= bit;
                try f.join(to, own, null);
            };
            var it = x.v.get("patternProperties").members();
            while (it.next()) |m| : (i += 1) {
                if (!(if (key) |k| try f.nameFits(m.key, k) else i < 32 and (fits_which >> @intCast(i)) & 1 != 0)) continue;
                covers |= bit;
                try f.join(to, m.value, null);
            }
            const rest = x.v.get("additionalProperties");
            if (covers & bit != 0 or !rest.there()) continue;
            covers |= bit;
            try f.join(to, rest, null);
        }
        for (p.all[0..p.n], 0..) |*x, at| if (x.has.contains(.unevaluatedProperties) and !p.covered(covers, at)) try f.join(to, x.v.get("unevaluatedProperties"), null);
    }
    fn memberLike(f: *Form, v: Value, key: Value) ?Value {
        if (!v.isObject()) return null;
        return memberOf(v, key.text(&f.room) catch return null);
    }
    fn nameFits(f: *Form, rule: Value, key: Value) Halt!bool {
        return f.textFits(rule.text(&f.path) catch return f.no("a pattern is broken or too long", .{}), key);
    }
    /// The text in `x` fits the pattern.
    fn textFits(f: *Form, rule: []const u8, x: Value) Halt!bool {
        const m = &f.maker;
        m.reset();
        m.add(rule, false) catch |err| return f.tell(err);
        m.build(true) catch |err| return if (err == error.Nothing) false else f.tell(err);
        return m.takes(x.text(&f.room) catch return f.no("a text in it is broken or too long", .{}));
    }
    /// Names that are not known, when there are rules for them: one table
    /// says of each which patterns it fits.
    fn extras(f: *Form, p: *const Parts, names: *const Names, out: *ObjectNode, deep: usize) Halt!void {
        const most_rules = 8;
        const m = &f.maker;
        m.reset();
        // The parts of the table that belong to each pattern.
        var ends: [most_rules + 1]u8 = @splat(0);
        var n: usize = 0;
        for (p.all[0..p.n]) |*x| {
            var it = x.v.get("patternProperties").members();
            while (it.next()) |member| {
                const rule = member.key.text(&f.path) catch return f.no("a pattern is broken or too long", .{});
                m.add(rule, false) catch |err| return f.tell(err);
                if (n == most_rules or m.part_count > most_rules) return f.no("there are too many patterns for names", .{});
                n += 1;
                ends[n] = @intCast(m.part_count);
            }
        }
        // From here on all must fit.
        for (p.all[0..p.n]) |*x| if (x.has.contains(.propertyNames)) {
            const rule = try f.nameRule(x.v);
            const has = try f.wordsOf(rule);
            for ([_]Word{ .pattern, .format }) |w| if (has.contains(w)) {
                const text = rule.get(@tagName(w)).text(&f.path) catch return f.no("a pattern is broken or too long", .{});
                m.add(if (w == .pattern) text else patterns.ofFormat(text) orelse continue, false) catch |err| return f.tell(err);
            };
            var q: Parts = .{};
            try f.join(&q, rule, null);
            q.all[0].has = has;
            const least = try f.countOf(&q, .minLength, 0);
            const most = try f.countOf(&q, .maxLength, none);
            if (least > 0 or most != none) m.addLengths(least, if (most == none) null else most) catch |err| return f.tell(err);
            var it = has.iterator();
            while (it.next()) |w| switch (w) {
                .pattern, .format, .minLength, .maxLength, .type => {},
                else => return f.no("\"propertyNames\" with \"{t}\" is not done here", .{w}),
            };
        };
        var known: struct {
            form: *Form,
            names: []const Named,
            pub fn next(k: *@This()) patterns.Error!?[]const u8 {
                if (k.names.len == 0) return null;
                defer k.names = k.names[1..];
                return k.names[0].key.text(&k.form.room) catch return error.TooLarge;
            }
        } = .{ .form = f, .names = names.all[0..names.n] };
        m.addNone(&known) catch |err| return f.tell(err);
        const count = m.part_count;
        if (count > most_rules) return f.no("there are too many patterns for names", .{});
        var not: u32 = 0;
        for (m.parts[0..count], 0..) |x, i| not |= @as(u32, @intFromBool(x.not)) << @intCast(i);
        m.build(false) catch |err| return f.tell(err);
        const table = m.keep(&f.store, m.key.final()) catch |err| return f.tell(err);

        // The values for each set of patterns that some name fits.
        var there: [256]bool = @splat(false);
        const t = f.store.tables[table];
        for (f.store.marks[t.marks..][0..t.states]) |x| there[x.tag] = true;
        const no_nodes: [256]u16 = @splat(no_node);
        const tags = try f.addLinks(no_nodes[0 .. @as(usize, 1) << @intCast(count)]);
        var good: [256]bool = @splat(false);
        for (0..tags.len) |tag| if (there[tag]) {
            // A bit for each part that is as it should be.
            const kept = @as(u32, @intCast(tag)) ^ not;
            const rest = (@as(u32, 1) << @intCast(count)) - (@as(u32, 1) << @intCast(ends[n]));
            if (kept & rest != rest) continue;
            var which: u32 = 0;
            for (0..n) |i| {
                const own = (@as(u32, 1) << @intCast(ends[i + 1])) - (@as(u32, 1) << @intCast(ends[i]));
                if (kept & own == own) which |= @as(u32, 1) << @intCast(i);
            }
            var sub: Parts = .{};
            try f.valueRules(p, null, which, &sub);
            const node = try orNone(f.together(&sub, deep + 1));
            f.links[tags.at + tag] = node;
            if (node == no_node) continue;
            good[tag] = true;
            out.extra = node;
        };
        f.store.prune(table, &good) catch |err| {
            if (err != error.Nothing) return f.tell(err);
            out.extra = no_node;
            return;
        };
        if (4 * @as(usize, f.store.tables[table].mark(&f.store, 0).least) > most_name) return f.no("names of properties must be too long", .{});
        out.table = table;
        out.tags = tags;
    }

    // Numbers.

    fn numberNode(f: *Form, p: *const Parts, whole: bool) Halt!u16 {
        var b: Bounds = .{};
        var step: Step = .{};
        for (p.all[0..p.n]) |*x| {
            for ([_]Word{ .minimum, .exclusiveMinimum, .maximum, .exclusiveMaximum }) |w| if (x.has.contains(w)) {
                const got = x.v.get(@tagName(w));
                const low = w == .minimum or w == .exclusiveMinimum;
                // The old way: a yes beside the other limit.
                if (got.raw[0] == 't' or got.raw[0] == 'f') {
                    if (got.raw[0] == 't') if (x.v.get(if (low) "minimum" else "maximum").float()) |n| b.limit(low, n, true);
                    continue;
                }
                b.limit(low, got.float() orelse return f.no("\"{t}\" must be a number", .{w}), w == .exclusiveMinimum or w == .exclusiveMaximum);
            };
            if (x.has.contains(.multipleOf)) step = step.with(Step.of(x.v.get("multipleOf")) orelse .{ .size = 0 }) orelse return f.no("\"multipleOf\" must be a number above 0 of at most {d} digits", .{Step.most_places});
            if (whole and x.v.get("format").is("int32")) {
                b.limit(true, -2147483648, false);
                b.limit(false, 2147483647, false);
            }
        }
        if (whole) step = step.wholes();
        var room: [64]Value = undefined;
        const out = try f.takenOut(p, &room);
        var gaps: [64]f64 = undefined;
        var n: usize = 0;
        for (out) |x| if (x.float()) |v| {
            gaps[n] = v;
            n += 1;
        };
        std.mem.sort(f64, gaps[0..n], {}, std.sort.asc(f64));
        // Between the numbers that are taken out.
        var all: [65]u16 = undefined;
        var count: usize = 0;
        for (0..n + 1) |i| {
            var part = b;
            if (i > 0) part.limit(true, gaps[i - 1], true);
            if (i < n) part.limit(false, gaps[i], true);
            all[count] = f.numbersIn(part, step, whole) catch |err| switch (err) {
                error.Nothing => continue,
                error.Refused => return error.Refused,
            };
            count += 1;
        }
        if (count == 0) return error.Nothing;
        if (count == 1) return all[0];
        return f.add(.{ .choice = try f.addLinks(all[0..count]) });
    }
    fn numbersIn(f: *Form, b: Bounds, step: Step, whole: bool) Halt!u16 {
        // Steps of whole numbers are written without a point.
        const each = step.any or (step.places == 0 and step.size == 1);
        const i = try f.add(.{ .number = .{ .integral = whole or (!step.any and step.places == 0), .bounds = b, .step = if (each) 0 else step.size, .places = step.places } });
        if (!b.there() and each) return i;
        var some: [2]bool = @splat(false);
        for (&some, 0..) |*to, minus| for ('0'..'9' + 1) |c| {
            var t: Thread = .{ .now = .{ .mode = .minus, .node = i, .minus = minus == 1 } };
            if (f.numeral(&t, @intCast(c), false)) to.* = true;
        };
        const x = &f.nodes[i].number;
        x.below_zero = some[1] and b.low < 0;
        if (!some[0] and !x.below_zero) return f.nothing("its limits leave no number of at most {d} digits", .{digits_bounded});
        return i;
    }

    // Texts.

    fn textNode(f: *Form, p: *const Parts) Halt!u16 {
        var out: TextNode = .{ .least = try f.countOf(p, .minLength, 0), .most = try f.countOf(p, .maxLength, none) };
        const m = &f.maker;
        m.reset();
        for (p.all[0..p.n]) |*x| {
            try f.shape(x.v, &out, false);
            if (x.has.contains(.not)) try f.shape(x.v.get("not"), &out, true);
        }
        if (out.least > out.most) return f.nothing("a text must be longer than it may be", .{});
        var room: [128]Value = undefined;
        const taken = try f.takenOut(p, &room);
        var words: struct {
            form: *Form,
            left: []const Value,
            pub fn next(w: *@This()) patterns.Error!?[]const u8 {
                while (w.left.len > 0) {
                    const x = w.left[0];
                    w.left = w.left[1..];
                    if (x.isString()) return x.text(&w.form.room) catch return error.TooLarge;
                }
                return null;
            }
        } = .{ .form = f, .left = taken };
        m.addNone(&words) catch |err| return f.tell(err);
        if (m.part_count == 0) return f.add(.{ .text = out });
        m.build(true) catch |err| return f.tell(err);
        // The lengths are counted beside the table, or where some lengths
        // are not there at all are a part of it.
        if ((out.least > 0 or out.most != none) and (m.gaps() or m.table.states > 255)) {
            m.addLengths(out.least, if (out.most == none) null else out.most) catch |err| return f.tell(err);
            m.build(true) catch |err| return f.tell(err);
            out.least = 0;
            out.most = none;
        }
        const key = m.key.final();
        out.table = f.store.known(key) orelse (m.keep(&f.store, key) catch |err| return f.tell(err));
        const first = f.store.tables[out.table].mark(&f.store, 0);
        if (first.least > out.most or (first.most != patterns.endless and first.most < out.least)) return f.nothing("the pattern and the lengths of a text exclude each other", .{});
        return f.add(.{ .text = out });
    }
    /// Its "pattern" and "format", which must fit or must not.
    fn shape(f: *Form, v: Value, out: *TextNode, not: bool) Halt!void {
        const m = &f.maker;
        const own = v.get("pattern");
        if (own.there()) {
            if (!own.isString()) return f.no("\"pattern\" must be a text", .{});
            const rule = own.text(&f.room) catch return f.no("its pattern is too long", .{});
            // One kind of sign and how often: the number is a length.
            const row = if (not) null else m.row(rule);
            if (row) |r| {
                var b: [600]u8 = undefined;
                m.add(std.fmt.bufPrint(&b, "^{s}*$", .{r.sign}) catch return f.no("its pattern is too long", .{}), false) catch |err| return f.tell(err);
                out.least = @max(out.least, r.least);
                if (r.most) |n| out.most = @min(out.most, n);
            } else m.add(rule, not) catch |err| return f.tell(err);
        }
        const name = v.get("format").text(&f.room) catch return;
        // One that is not known is a remark.
        if (patterns.ofFormat(name)) |rule| m.add(rule, not) catch |err| return f.tell(err);
    }

    // Does a value that is written out keep the rules?

    fn holds(f: *Form, v: Value, x: Value, deep: usize) Halt!bool {
        if (deep > 48) return f.no("its parts are nested too deep", .{});
        if (std.mem.eql(u8, v.raw, "true")) return true;
        if (std.mem.eql(u8, v.raw, "false")) return false;
        var it = (try f.wordsOf(v)).iterator();
        while (it.next()) |w| if (!try f.keeps(v, w, memberOf(v, @tagName(w)).?, x, deep + 1)) return false;
        return true;
    }
    fn keeps(f: *Form, v: Value, w: Word, r: Value, x: Value, deep: usize) Halt!bool {
        const n: usize = switch (x.raw[0]) {
            '"' => std.unicode.utf8CountCodepoints(x.text(&f.room) catch return f.no("a text in it is broken or too long", .{})) catch return false,
            '[', '{' => sizeOf(x),
            else => 0,
        };
        const amount: f64 = @floatFromInt(n);
        switch (w) {
            .type => return (try f.typesOf(r, v.get("nullable").yes(false))).intersectWith(kindOf(x)).count() > 0,
            .@"const" => return equal(r, x),
            .@"enum" => {
                var it = r.items();
                while (it.next()) |k| if (equal(k, x)) return true;
                return false;
            },
            .minLength => return !x.isString() or amount >= (r.float() orelse 0),
            .maxLength => return !x.isString() or amount <= (r.float() orelse amount),
            .minItems => return !x.isArray() or amount >= (r.float() orelse 0),
            .maxItems => return !x.isArray() or amount <= (r.float() orelse amount),
            .minProperties => return !x.isObject() or amount >= (r.float() orelse 0),
            .maxProperties => return !x.isObject() or amount <= (r.float() orelse amount),
            .pattern => return !x.isString() or try f.nameFits(r, x),
            .format => return !x.isString() or try f.textFits(patterns.ofFormat(r.word()) orelse return true, x),
            .minimum, .maximum, .exclusiveMinimum, .exclusiveMaximum, .multipleOf => {
                const a = x.float() orelse return true;
                const limit = r.float() orelse (if (r.yes(false)) v.get(if (w == .exclusiveMinimum) "minimum" else "maximum").float() else null) orelse return true;
                return switch (w) {
                    .minimum => a >= limit,
                    .maximum => a <= limit,
                    .exclusiveMinimum => a > limit,
                    .exclusiveMaximum => a < limit,
                    else => @abs(a / limit - @round(a / limit)) < 1e-9,
                };
            },
            .allOf, .anyOf, .oneOf => {
                var good: usize = 0;
                var all: usize = 0;
                var it = r.items();
                while (it.next()) |k| : (all += 1) good += @intFromBool(try f.holds(k, x, deep));
                return if (w == .allOf) good == all else if (w == .anyOf) good > 0 else good == 1;
            },
            .not => return !try f.holds(r, x, deep),
            .@"if" => {
                const then = v.get(if (try f.holds(r, x, deep)) "then" else "else");
                return !then.there() or try f.holds(then, x, deep);
            },
            .@"$ref" => return f.holds(try f.refer(r), x, deep),
            .required => {
                if (!x.isObject()) return true;
                var it = r.items();
                while (it.next()) |k| if (f.memberLike(x, k) == null) return false;
                return true;
            },
            .properties => {
                if (!x.isObject()) return true;
                var it = r.members();
                while (it.next()) |m| if (f.memberLike(x, m.key)) |own| {
                    if (!try f.holds(m.value, own, deep)) return false;
                };
                return true;
            },
            .patternProperties, .additionalProperties, .propertyNames => {
                if (!x.isObject()) return true;
                var it = x.members();
                while (it.next()) |m| {
                    if (w == .propertyNames) {
                        if (!try f.holds(r, m.key, deep)) return false;
                        continue;
                    }
                    var known = f.memberLike(v.get("properties"), m.key) != null;
                    var rules = v.get("patternProperties").members();
                    while (rules.next()) |rule| if (try f.nameFits(rule.key, m.key)) {
                        known = true;
                        if (!try f.holds(rule.value, m.value, deep)) return false;
                    };
                    if (w == .additionalProperties and !known and !try f.holds(r, m.value, deep)) return false;
                }
                return true;
            },
            .items, .prefixItems, .contains, .uniqueItems => {
                if (!x.isArray()) return true;
                var own = places(v).items();
                var it = x.items();
                var fit: i64 = 0;
                var i: usize = 0;
                while (it.next()) |k| : (i += 1) switch (w) {
                    .contains => fit += @intFromBool(try f.holds(r, k, deep)),
                    .uniqueItems => {
                        var before = x.items();
                        for (0..i) |_| if (r.yes(false) and equal(before.next().?, k)) return false;
                    },
                    else => {
                        const place = own.next();
                        const rule = place orelse restOf(v);
                        if (rule.there() and (w == .items or place != null) and !try f.holds(rule, k, deep)) return false;
                    },
                };
                return w != .contains or (fit >= (v.get("minContains").int() orelse 1) and fit <= (v.get("maxContains").int() orelse none));
            },
            // (are looked at with the others)
            .nullable, .then, .@"else", .minContains, .maxContains, .additionalItems => return true,
            .dependentRequired, .dependentSchemas, .dependencies, .unevaluatedProperties => return if (!x.isObject()) true else f.no("\"{t}\" for objects that are listed is not done here", .{w}),
            .unevaluatedItems => return if (!x.isArray()) true else f.no("\"{t}\" for lists that are listed is not done here", .{w}),
        }
    }

    /// What only shows once all parts are there.
    /// Gives the first "oneOf" whose choices might both fit.
    fn settle(f: *Form, root: u16) Error!?u64 {
        const nodes = f.nodes[0..f.node_count];
        // A choice that comes back to itself without a sign in between.
        var plain: [most_nodes]bool = undefined;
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
        for (f.strict[0..f.strict_count]) |x| {
            const all = f.linked(f.nodes[x.node].choice);
            for (all, 0..) |a, k| for (all[0..k]) |b| {
                if (!f.apart(a, b, 0)) return x.key;
            };
        }
        return null;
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
                if (l.least > l.first.len and l.rest != no_node) x = @max(x, f.levels[l.rest]);
                if (l.wish != no_node and l.wish_least > 0) x = @max(x, f.levels[l.wish]);
            },
            .object => |*o| {
                const names = f.props[o.names.at..][0..o.names.len];
                for (names, 0..) |p, i| {
                    if ((o.must >> @intCast(i)) & 1 != 0) x = @max(x, f.levels[p.node]);
                }
                // The simplest of the others, as many as there must be.
                const more = o.least -| @popCount(o.must);
                if (more > 0) {
                    const from = x;
                    x = for (from..too_deep) |deep| {
                        var fit: usize = @intFromBool(o.extra != no_node and f.levels[o.extra] <= deep);
                        for (names, 0..) |p, i| fit += @intFromBool((o.must >> @intCast(i)) & 1 == 0 and p.node != no_node and f.levels[p.node] <= deep);
                        if (fit >= more) break @as(u16, @intCast(deep));
                    } else too_deep;
                }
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
                .text => |*o| one[0] == '"' and f.textTakes(o, one),
                .number => |*o| if ((Value{ .raw = one }).float()) |v|
                    !(v < o.bounds.low or v > o.bounds.high or (o.bounds.open_low and v == o.bounds.low) or (o.bounds.open_high and v == o.bounds.high) or (o.integral and v != @floor(v)))
                else
                    false,
                .list => one[0] == '[',
                .object => one[0] == '{',
            };
            if (same) break false;
        } else true;
        if (std.meta.activeTag(x.*) != std.meta.activeTag(y.*)) return true;
        switch (x.*) {
            .number => |*o| {
                const low = &y.number.bounds;
                const high = &o.bounds;
                return high.high < low.low or low.high < high.low or (high.high == low.low and (high.open_high or low.open_low)) or (low.high == high.low and (low.open_high or high.open_low));
            },
            .text => |*o| return o.most < y.text.least or y.text.most < o.least,
            .list => |*o| {
                if (o.most < y.list.least or y.list.most < o.least) return true;
                const one = f.itemOf(o, 0);
                const two = f.itemOf(&y.list, 0);
                return o.least > 0 and y.list.least > 0 and one != no_node and two != no_node and f.apart(one, two, deep + 1);
            },
            .object => {},
            else => return false,
        }
        return f.tells(&x.object, &y.object, deep) or f.tells(&y.object, &x.object, deep);
    }
    /// The text in quotes fits.
    fn textTakes(f: *const Form, x: *const TextNode, quoted: []const u8) bool {
        var b: [4096]u8 = undefined;
        const s = (Value{ .raw = quoted }).text(&b) catch return true;
        const n = std.unicode.utf8CountCodepoints(s) catch return true;
        if (n < x.least or n > x.most) return false;
        if (x.table == no_table) return true;
        const at = f.store.after(x.table, s);
        return at != patterns.dead and f.store.tables[x.table].mark(&f.store, at).tag != 0;
    }
    /// A property that `a` must have makes it no `b`.
    fn tells(f: *const Form, a: *const ObjectNode, b: *const ObjectNode, deep: usize) bool {
        const others = f.props[b.names.at..][0..b.names.len];
        for (f.props[a.names.at..][0..a.names.len], 0..) |p, i| if ((a.must >> @intCast(i)) & 1 != 0) {
            const at = find(f, others, p.text) orelse if (b.extra == no_node) return true else continue;
            if (others[at].node == no_node or f.apart(p.node, others[at].node, deep + 1)) return true;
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
            return;
        }
        const frame = if (now.depth > 0) &t.frames[now.depth - 1] else return f.begin(t, now.node, c, to);
        const l = switch (f.nodes[frame.node]) {
            .list => |*x| x,
            else => return f.begin(t, now.node, c, to),
        };
        if (l.wish == no_node or frame.count < l.first.len) return f.begin(t, now.node, c, to);
        // An item of the kind that some must have, or one of any kind while
        // there is room for those that are missing.
        if (l.most == none or l.most - frame.count > l.wish_least -| frame.seen) f.begin(t, now.node, c, to);
        if (l.wish_most != none and frame.seen >= l.wish_most) return;
        var one: Thread = undefined;
        one.copy(t);
        const seen = &one.frames[now.depth - 1].seen;
        if (seen.* < @as(u64, if (l.wish_most != none) l.wish_most else l.wish_least)) seen.* += 1;
        f.begin(&one, l.wish, c, to);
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
            .text => {
                now.mode = .text;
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
        return f.mayAdd(o, frame, t.now.depth) or f.wanted(t, o, o.names.at, o.names.at + o.names.len);
    }
    /// One of these names is still to be written.
    fn wanted(f: *const Form, t: *const Thread, o: *const ObjectNode, lo: usize, hi: usize) bool {
        const frame = &t.frames[t.now.depth - 1];
        return for (lo..hi) |i| {
            if (f.mayName(o, frame, i - o.names.at, t.now.depth)) break true;
        } else false;
    }
    /// The names that are still to come when these are there.
    pub fn asked(f: *const Form, o: *const ObjectNode, seen: u64) u64 {
        var out = o.must;
        if (o.tied) {
            var left = seen;
            while (left != 0) : (left &= left - 1) out |= f.needs[o.names.at + @as(usize, @ctz(left))];
        }
        return out & ~seen;
    }
    pub fn complete(f: *const Form, o: *const ObjectNode, frame: *const Frame) bool {
        return f.asked(o, frame.seen) == 0 and @as(u32, @popCount(frame.seen)) + @min(frame.count, 1) >= o.least;
    }
    /// With these names and so many free ones there is room for the rest.
    fn leaves(f: *const Form, o: *const ObjectNode, seen: u64, free: u32) bool {
        const n: u32 = @popCount(seen);
        const missing = @max(@popCount(f.asked(o, seen)), o.least -| (n + @min(free, 1)));
        return n + free + missing <= o.most;
    }
    /// The name at `i` may come now.
    pub fn mayName(f: *const Form, o: *const ObjectNode, frame: *const Frame, i: usize, depth: u8) bool {
        if (!o.allows(frame.seen, i) or !f.fits(depth, f.props[o.names.at + i].node)) return false;
        const seen = frame.seen | (@as(u64, 1) << @intCast(i));
        if (o.most != none and !f.leaves(o, seen, frame.count)) return false;
        if (!o.tied) return true;
        // Those that it asks for must fit in here too.
        var left = f.asked(o, seen);
        while (left != 0) : (left &= left - 1) if (!f.fits(depth, f.props[o.names.at + @as(usize, @ctz(left))].node)) return false;
        return true;
    }
    /// A name that is not known may come now.
    pub fn mayAdd(f: *const Form, o: *const ObjectNode, frame: *const Frame, depth: u8) bool {
        if (o.table == no_table) {
            if (!f.fits(depth, o.extra)) return false;
        } else for (f.linked(o.tags)) |node| if (node != no_node and !f.fits(depth, node)) return false;
        return o.extra != no_node and (o.most == none or f.leaves(o, frame.seen, frame.count + 1));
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
                const frame = &t.frames[now.depth - 1];
                return f.nodes[frame.node].list.whole(frame) and f.shut(t);
            },
            .first_key, .next_key => {
                const frame = &t.frames[now.depth - 1];
                const o = &f.nodes[frame.node].object;
                if (isBlank(c)) return now.blank(c);
                if (c == '}' and now.mode == .first_key) return f.complete(o, frame) and f.shut(t);
                if (c != '"' or !f.canName(t)) return false;
                now.* = .{ .mode = .name, .depth = now.depth, .lo = @intCast(o.names.at), .hi = @intCast(o.names.at + o.names.len), .own = f.mayAdd(o, frame, now.depth) };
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
                    .list => |*l| l.whole(frame),
                    .object => |*o| f.complete(o, frame),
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
                    if (f.spans[before.lo].len != before.at or !f.fresh(t, before.lo, before.lo + 1)) return false;
                    f.noteValue(t, before.lo);
                    f.ended(t);
                    return f.go(t, c, loose);
                }
                now.at += 1;
                if (!f.fresh(t, now.lo, now.hi)) return false;
                if (now.hi - now.lo == 1 and f.spans[now.lo].len == now.at) {
                    const which = now.lo;
                    f.noteValue(t, which);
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
    /// The list whose items may not come twice, when a value of it is read.
    fn once(f: *const Form, t: *Thread) ?*Frame {
        if (t.now.depth == 0) return null;
        const frame = &t.frames[t.now.depth - 1];
        return switch (f.nodes[frame.node]) {
            .list => |*l| if (l.unique) frame else null,
            else => null,
        };
    }
    /// One of these values was not there before.
    fn fresh(f: *const Form, t: *Thread, lo: usize, hi: usize) bool {
        const frame = f.once(t) orelse return true;
        const first = f.nodes[t.now.node].words.at;
        return for (lo..hi) |i| {
            if ((frame.seen >> @intCast(i - first)) & 1 == 0) break true;
        } else false;
    }
    fn noteValue(f: *const Form, t: *Thread, i: usize) void {
        const frame = f.once(t) orelse return;
        frame.seen |= @as(u64, 1) << @intCast(i - f.nodes[t.now.node].words.at);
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
            var node = if (known) f.props[before.lo].node else if (o.table == no_table) o.extra else f.links[o.tags.at + f.store.tables[o.table].mark(&f.store, before.state).tag];
            if (known) {
                const i = before.lo - o.names.at;
                const bit = @as(u64, 1) << @intCast(i);
                if (!f.mayName(o, frame, i, now.depth)) return false;
                frame.seen |= bit;
                if (o.call and o.first & bit == 0) {
                    const tool = f.textOf(f.spans[frame.count]);
                    node = f.tools[f.toolNamed(tool[1 .. tool.len - 1]).?].node;
                }
            } else {
                if (!before.own or before.at == 0 or node == no_node) return false;
                // Beyond what counts all states are the same one.
                if (o.most != none) frame.count += 1 else if (o.least > 0) frame.count = 1;
            }
            now.* = .{ .mode = .colon, .depth = now.depth, .node = node };
            return true;
        }
        now.at += 1;
        now.own = now.own and c >= 0x20 and c != '"' and c != '\\' and (now.left > 0 or before.at < most_name) and
            (if (o.table == no_table) now.utf8(c) else f.sign(now, o.table, c, (most_name -| now.at) / 4, 0));
        if (!now.own) {
            now.left = 0;
            now.value = 0;
            now.state = 0;
        }
        return now.own or f.wanted(t, o, now.lo, now.hi);
    }

    // A text.

    fn writing(f: *const Form, t: *Thread, c: u8) bool {
        const now = &t.now;
        const x = &f.nodes[now.node].text;
        const patterned = x.table != no_table;
        switch (now.mode) {
            .text => {
                if (now.left > 0) return if (patterned) f.lettered(now, x, c) else now.utf8(c);
                switch (c) {
                    '"' => {
                        const good = now.count >= x.least and (!patterned or f.store.tables[x.table].mark(&f.store, now.state).tag != 0);
                        if (good) f.ended(t);
                        return good;
                    },
                    '\\' => {
                        now.mode = .escape;
                        if (!patterned) return now.count < x.most;
                        return for ("\"\\/\x08\x0c\n\r\t") |one| {
                            var trial = now.*;
                            if (f.signed(&trial, x, one)) break true;
                        } else false;
                    },
                    0...0x1f => return false,
                    else => {
                        if (patterned) return f.lettered(now, x, c);
                        return now.utf8(c) and f.signed(now, x, c);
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
    /// One sign more; a pattern only asks for those of ASCII here.
    fn signed(f: *const Form, now: *Now, x: *const TextNode, c: u8) bool {
        if (x.table != no_table) return f.lettered(now, x, c);
        if (now.count >= x.most) return false;
        if (x.most != none or now.count < x.least) now.count += 1;
        return true;
    }
    /// One byte more of a text with a pattern.
    fn lettered(f: *const Form, now: *Now, x: *const TextNode, c: u8) bool {
        if (now.count >= x.most) return false;
        const n = now.count + 1;
        if (!f.sign(now, x.table, c, if (x.most == none) none else x.most - n, x.least -| n)) return false;
        if (now.left == 0 and (x.most != none or now.count < x.least)) now.count = n;
        return true;
    }
    /// One byte more of what a table reads. After the whole sign an end must
    /// be at most `most` signs away, and one at least `least`.
    fn sign(f: *const Form, now: *Now, table: u16, c: u8, most: u32, least: u32) bool {
        const t = &f.store.tables[table];
        const first = now.left == 0;
        if (!now.utf8(c)) return false;
        if (first) now.value = if (c < 0x80) c else c & (@as(u8, 0x3f) >> @intCast(now.left)) else now.value = (now.value << 6) | (c & 0x3f);
        if (now.left == 0) {
            now.state = t.next(&f.store, now.state, @intCast(now.value));
            now.value = 0;
            return f.leads(t, now.state, most, least);
        }
        // Some sign that begins so must fit.
        const size = @as(u64, 1) << @intCast(6 * @as(u32, now.left));
        var lo = now.value * size;
        var hi = lo + size - 1;
        if (first) switch (c) {
            0xe0 => lo = 0x800,
            0xed => hi = 0xd7ff,
            0xf0 => lo = 0x10000,
            0xf4 => hi = 0x10ffff,
            else => {},
        };
        return for (t.from[0..t.pieces], 0..) |from, i| {
            const to: u32 = if (i + 1 < t.pieces) t.from[i + 1] - 1 else 0x10ffff;
            if (to < lo or from > hi) continue;
            if (f.leads(t, t.next(&f.store, now.state, from), most, least)) break true;
        } else false;
    }
    fn leads(f: *const Form, t: *const patterns.Table, state: u16, most: u32, least: u32) bool {
        if (state == patterns.dead) return false;
        const m = t.mark(&f.store, state);
        return m.least <= most and (m.most == patterns.endless or m.most >= least);
    }
    // A number.

    fn numeral(f: *const Form, t: *Thread, c: u8, loose: bool) bool {
        const now = &t.now;
        const x = &f.nodes[now.node].number;
        const bounded = x.bounds.there() or x.step > 0;
        const most: u8 = if (bounded) digits_bounded else digits_free;
        const digit = std.ascii.isDigit(c);
        switch (now.mode) {
            .minus => {
                if (!digit) return false;
                now.mode = if (c == '0') .zero else .whole;
            },
            .zero, .whole => if (digit) {
                if (now.mode == .zero or now.digits == most - x.places) return false;
            } else if (c == '.') {
                now.mode = .dot;
                return !x.integral and now.digits < most and (!bounded or f.reaches(now, x));
            },
            .dot, .part => if (digit) {
                if (now.digits == most or (x.step > 0 and now.places == x.places)) return false;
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
    pub fn numbered(f: *const Form, t: *const Thread) bool {
        const now = &t.now;
        const x = &f.nodes[now.node].number;
        const b = &x.bounds;
        return switch (now.mode) {
            .zero, .whole, .part => (!b.there() or (!b.under(now.minus, now.value, now.places) and !b.over(now.minus, now.value, now.places))) and
                (x.step == 0 or (now.value * power(x.places - now.places)) % x.step == 0),
            .power => true,
            else => false,
        };
    }
    /// It can still become a number within its limits.
    fn reaches(_: *const Form, now: *const Now, x: *const NumberNode) bool {
        if (x.step > 0) {
            if (now.mode == .dot or now.mode == .part) {
                const more = power(x.places - now.places);
                return x.bounds.hits(now.minus, now.value * more, more, x.places, x.step);
            }
            const most: usize = if (now.mode == .zero) 0 else digits_bounded - x.places - now.digits;
            return for (0..most + 1) |more| {
                const size = power(more + x.places);
                if (x.bounds.hits(now.minus, now.value * size, size, x.places, x.step)) break true;
            } else false;
        }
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
            if (now.left == 0 and now.mode == .name and now.own and now.at + most_bytes < most_name and f.nodes[t.frames[now.depth - 1].node].object.table == no_table) return none;
            if (now.left == 0 and now.mode == .text and f.nodes[now.node].text.table == no_table) {
                const x = &f.nodes[now.node].text;
                if (x.most == none) return none;
                most = @max(most, x.most - now.count);
            } else all = false;
        }
        return if (all and s.n > 0) most else null;
    }
};

/// Signs of which many in a row fit from one place in a pattern on, and how
/// many: most tokens are made of one kind of signs.
const Run = struct {
    set: u128 = 0,
    /// Also all beyond ASCII but the breaks of lines and parts, U+2028 and
    /// U+2029, which patterns often leave out.
    rest: bool = false,
    limit: usize = 0,

    fn of(f: *const Form, x: *const TextNode, now: *const Now) Run {
        const t = &f.store.tables[x.table];
        var best: Run = .{};
        // All that may come next; or only what leads back to the same place.
        for ([_]bool{ false, true }) |stay| {
            var columns: u64 = 0;
            for (f.store.rows[t.rows + @as(usize, now.state) * t.columns ..][0..t.columns], 0..) |to, k| {
                if (to != patterns.dead and (!stay or to == now.state)) columns |= @as(u64, 1) << @intCast(k);
            }
            const n = length(f, x, now, columns);
            if (n <= best.limit) continue;
            best = .{ .limit = n, .rest = true };
            for (t.ascii, 0..) |k, c| if ((columns >> @intCast(k)) & 1 != 0) {
                best.set |= @as(u128, 1) << @intCast(c);
            };
            for (t.from[0..t.pieces], t.column[0..t.pieces], 0..) |from, k, i| {
                const to: u32 = if (i + 1 < t.pieces) t.from[i + 1] - 1 else 0x10ffff;
                if (from >= 0x2028 and to <= 0x2029) continue;
                if ((columns >> @intCast(k)) & 1 == 0) best.rest = false;
            }
            if (n == most_bytes) break;
        }
        return best;
    }
    /// So many signs of these columns fit, whichever they are.
    fn length(f: *const Form, x: *const TextNode, now: *const Now, columns: u64) usize {
        const t = &f.store.tables[x.table];
        if (columns == 0) return 0;
        var spots: [32]u16 = undefined;
        var count: usize = 1;
        spots[0] = now.state;
        for (1..most_bytes + 1) |n| {
            const signs = now.count + @as(u32, @intCast(n));
            if (signs > x.most) return n - 1;
            const most = if (x.most == none) none else x.most - signs;
            var next: [32]u16 = undefined;
            var many: usize = 0;
            for (spots[0..count]) |state| {
                const row = f.store.rows[t.rows + @as(usize, state) * t.columns ..][0..t.columns];
                var left = columns;
                while (left != 0) : (left &= left - 1) {
                    const to = row[@ctz(left)];
                    if (!f.leads(t, to, most, x.least -| signs)) return n - 1;
                    if (std.mem.findScalar(u16, next[0..many], to) != null) continue;
                    if (many == next.len) return n - 1;
                    next[many] = to;
                    many += 1;
                }
            }
            if (x.most == none and signs >= x.least and many == count and std.mem.eql(u16, next[0..many], spots[0..count])) return most_bytes;
            spots = next;
            count = many;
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
    /// Where in the table of a pattern.
    state: u16 = 0,
    /// All digits of a number as one, how many, and how many after the point;
    /// what is known of a sign that is not whole.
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
pub const Frame = struct { node: u16 = 0, count: u32 = 0, seen: u64 = 0 };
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
        if (s.n == 1 and now.mode == .text and f.nodes[now.node].text.table != no_table) {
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
        const run: Run = if (thread.now.left == 0) .of(f, x, &thread.now) else .{};
        const kind: ?*const Alike = if (run.limit < 4) null else t.alike(run.set, run.rest);
        if (kind) |k| t.unhindered(k.signs, @intCast(run.limit), bits);

        var spots: [most_bytes + 1]Now = undefined;
        spots[0] = thread.now;
        var i: usize = 0;
        while (i < t.size) {
            if (kind) |k| if (k.below[i] <= run.limit) {
                i = t.after[i];
                continue;
            };
            const d = t.depth[i] & 0x7f;
            const c = t.letter[i];
            const from = &spots[d];
            if (from.left == 0 and (c == '"' or c == '\\')) {
                t.path[0].copy(s);
                t.path[0].threads[0].now = from.*;
                t.walk(f, false, i, t.after[i], bits);
                i = t.after[i];
                continue;
            }
            const to = &spots[d + 1];
            to.* = from.*;
            if (c >= 0x20 and f.lettered(to, x, c)) {
                t.setAll(bits, t.token[i]);
                i += 1;
            } else i = t.after[i];
        }
    }
    fn alike(t: *Table, kind_set: u128, rest: bool) *const Alike {
        for (&t.kinds) |*k| if (k.made and k.set == kind_set and k.rest == rest) return k;
        const k = &t.kinds[t.kind_turn];
        t.kind_turn = (t.kind_turn + 1) % t.kinds.len;
        k.made = true;
        k.set = kind_set;
        k.rest = rest;
        for (k.signs, t.signs, 0..) |*to, n, id| {
            to.* = n;
            if (n == 255) continue;
            const s = t.of(@intCast(id));
            for (s, 0..) |c, at| {
                const broken = c >= 0xa8 and at >= 2 and s[at - 1] == 0x80 and s[at - 2] == 0xe2;
                const good = if (c < 0x80) (kind_set >> @intCast(c)) & 1 != 0 else rest;
                if (!good or broken) {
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
    /// Nothing is set in it. Good until the next mask is asked for.
    pub fn empty(t: *Table) []u64 {
        const m = &t.masks[t.turn];
        m.key = 0;
        @memset(m.bits, 0);
        return m.bits;
    }
    pub fn setAll(t: *const Table, bits: []u64, first: u32) void {
        var id = first;
        while (id != none) : (id = t.twins[id]) set(bits, id);
    }
    pub fn set(bits: []u64, id: usize) void {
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
        /// Nothing but the mark of a call, which must come.
        mark,
    } = .none,
    /// Nothing is written yet.
    fresh: bool = true,
    /// Instead of an answer in its form a tool may be called.
    may_call: bool = false,
    /// Blanks before a call that must come.
    blanks: u8 = 0,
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
    /// After `begin`: the answer is a call. Only for models that mark theirs.
    pub fn demand(h: *Held) void {
        h.mode = .mark;
        h.blanks = 0;
    }
    /// Only some tokens may come next, by `apply`. Else they are free but
    /// for a few, which `fits` finds.
    pub fn narrow(h: *const Held) bool {
        return h.mode == .form or h.mode == .call or h.mode == .arguments or h.mode == .mark;
    }
    pub fn mayEnd(h: *const Held) bool {
        return switch (h.mode) {
            // (a call that has a mark at its end is not whole without it)
            .form, .call => h.state.whole(h.form),
            .arguments, .mark => false,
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
                .none, .watch, .mark => {},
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
            .mark => {
                h.blanks += 1;
                return isBlank(c) and h.blanks <= 2;
            },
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
        if (h.mode == .mark) {
            var kept: [4]f32 = undefined;
            const marks = h.table.marks[0..h.table.mark_count];
            for (marks, kept[0..marks.len]) |id, *to| to.* = scores[id];
            @memset(scores, never);
            for (marks, kept[0..marks.len]) |id, x| scores[id] = x;
            return;
        }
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
    _ = patterns;
    _ = @import("form_tests.sig");
}
