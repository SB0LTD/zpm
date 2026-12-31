//! @zpm/cxx: which warnings are on: the `-W` flags and `#pragma GCC diagnostic`, and where in the
//! tokens each of these pragmas stands. What the warnings are about is in warnings.sig.

const std = @import("std");
const base = @import("base.sig");

/// The names are those of Clang.
pub const Group = enum {
    // On without being asked for.
    return_type,
    @"switch",
    format,
    format_security,
    division_by_zero,
    unused_value,
    unused_comparison,
    parentheses,
    delete_abstract_non_virtual_dtor,
    // -Wall
    logical_op_parentheses,
    bitwise_op_parentheses,
    delete_non_virtual_dtor,
    unused_variable,
    uninitialized,
    self_assign,
    reorder_ctor,
    // -Wextra; -Wsign-compare is part of -Wall in C++ for GCC only.
    sign_compare,
    unused_parameter,
    // Only by name.
    shadow,

    /// `-Wsign-compare` is `sign_compare`.
    fn is(g: Group, name: []const u8) bool {
        const own = @tagName(g);
        if (own.len != name.len) return false;
        for (own, name) |a, b| if (a != b and !(a == '_' and b == '-')) return false;
        return true;
    }
};

const Groups = std.EnumSet(Group);

fn upTo(last: Group) Groups {
    var r: Groups = .empty;
    for (std.enums.values(Group)) |g| if (@backingInt(g) <= @backingInt(last)) r.insert(g);
    return r;
}
fn only(list: []const Group) Groups {
    var r: Groups = .empty;
    for (list) |g| r.insert(g);
    return r;
}

/// What `-W...` or a pragma names; null: nothing this compiler warns about.
fn named(name: []const u8) ?Groups {
    const eql = std.mem.eql;
    if (eql(u8, name, "all") or eql(u8, name, "most")) return upTo(.reorder_ctor);
    if (eql(u8, name, "extra")) return only(&.{ .sign_compare, .unused_parameter });
    if (eql(u8, name, "everything")) return .full;
    if (eql(u8, name, "unused")) return only(&.{ .unused_variable, .unused_value, .unused_comparison });
    if (eql(u8, name, "parentheses")) return only(&.{ .parentheses, .logical_op_parentheses, .bitwise_op_parentheses });
    if (eql(u8, name, "reorder")) return only(&.{.reorder_ctor});
    if (eql(u8, name, "delete-non-virtual-dtor")) return only(&.{ .delete_non_virtual_dtor, .delete_abstract_non_virtual_dtor });
    if (eql(u8, name, "unused-value")) return only(&.{ .unused_value, .unused_comparison });
    if (eql(u8, name, "format") or std.mem.startsWith(u8, name, "format=")) return only(&.{ .format, .format_security });
    for (std.enums.values(Group)) |g| if (g.is(name)) return only(&.{g});
    return null;
}

pub const Set = struct {
    on: Groups = upTo(.delete_abstract_non_virtual_dtor),
    /// Those that are errors when they are on.
    fatal: Groups = .empty,
    /// -Werror: all that are on, but not these.
    all_fatal: bool = false,
    spared: Groups = .empty,
    /// -w
    silent: bool = false,

    pub fn has(s: *const Set, g: Group) bool {
        return !s.silent and s.on.contains(g);
    }
    pub fn isFatal(s: *const Set, g: Group) bool {
        return s.fatal.contains(g) or (s.all_fatal and !s.spared.contains(g));
    }

    /// Takes one flag of the command line. False: it is none of these, or names no warning known here.
    pub fn flag(s: *Set, arg: []const u8) bool {
        if (std.mem.eql(u8, arg, "-w")) {
            s.silent = true;
            return true;
        }
        const name = std.mem.cutPrefix(u8, arg, "-W") orelse return false;
        if (name.len == 0) return s.flag("-Wextra");
        if (std.mem.eql(u8, name, "error") or std.mem.eql(u8, name, "no-error")) {
            s.all_fatal = name[0] == 'e';
            if (!s.all_fatal) s.fatal = .empty;
            return true;
        }
        if (std.mem.cutPrefix(u8, name, "error=")) |x| {
            const g = named(x) orelse return false;
            s.on.setUnion(g);
            s.fatal.setUnion(g);
            s.spared = s.spared.differenceWith(g);
            return true;
        }
        if (std.mem.cutPrefix(u8, name, "no-error=")) |x| {
            const g = named(x) orelse return false;
            s.fatal = s.fatal.differenceWith(g);
            s.spared.setUnion(g);
            return true;
        }
        if (std.mem.cutPrefix(u8, name, "no-")) |x| {
            s.on = s.on.differenceWith(named(x) orelse return false);
            return true;
        }
        s.on.setUnion(named(name) orelse return false);
        return true;
    }
};

const Change = struct { token: u32, set: Set };

pub const State = struct {
    first: Set,
    changes: base.List(Change),
    saved: [64]Set = undefined,
    depth: u32 = 0,

    pub fn init(a: *base.Arena, set: Set, cap: u32) base.Error!State {
        return .{ .first = set, .changes = try .init(a, cap) };
    }

    fn now(s: *const State) Set {
        return if (s.changes.len == 0) s.first else s.changes.at(s.changes.len - 1).set;
    }

    /// What holds at token `i`.
    pub fn at(s: *const State, i: u32) *const Set {
        var lo: u32 = 0;
        var hi = s.changes.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (s.changes.at(mid).token <= i) lo = mid + 1 else hi = mid;
        }
        return if (lo == 0) &s.first else &s.changes.at(lo - 1).set;
    }

    /// `#pragma GCC diagnostic` with these words, in front of token `token`: `push`, `pop`, or
    /// `ignored`, `warning`, `error` with `"-Wname"`. Others do nothing, as Clang only warns about them.
    pub fn pragma(s: *State, what: []const u8, name: []const u8, token: u32) base.Error!void {
        const eql = std.mem.eql;
        var x = s.now();
        if (eql(u8, what, "push")) {
            if (s.depth == s.saved.len) return error.NoSpace;
            s.saved[s.depth] = x;
            s.depth += 1;
            return;
        }
        if (eql(u8, what, "pop")) {
            if (s.depth == 0) return;
            s.depth -= 1;
            x = s.saved[s.depth];
        } else {
            const g = named(std.mem.cutPrefix(u8, name, "-W") orelse return) orelse return;
            if (eql(u8, what, "ignored")) {
                x.on = x.on.differenceWith(g);
            } else if (eql(u8, what, "warning")) {
                x.on.setUnion(g);
                x.fatal = x.fatal.differenceWith(g);
                x.spared.setUnion(g);
            } else if (eql(u8, what, "error") or eql(u8, what, "fatal")) {
                x.on.setUnion(g);
                x.fatal.setUnion(g);
            } else return;
        }
        _ = try s.changes.add(.{ .token = token, .set = x });
    }
};

test "flags of warnings" {
    var s: Set = .{};
    try std.testing.expect(s.has(.return_type) and !s.has(.unused_variable) and !s.has(.shadow));
    try std.testing.expect(s.flag("-Wall") and s.has(.unused_variable) and !s.has(.unused_parameter));
    try std.testing.expect(s.flag("-Wextra") and s.has(.sign_compare) and !s.has(.shadow) and s.flag("-Wshadow") and s.has(.shadow));
    try std.testing.expect(s.flag("-Wno-unused") and !s.has(.unused_variable) and s.has(.unused_parameter));
    try std.testing.expect(s.flag("-Werror") and s.flag("-Wno-error=format") and s.isFatal(.shadow) and !s.isFatal(.format));
    try std.testing.expect(!s.flag("-Wno-such-thing") and !s.flag("-O2") and !s.flag("-Wa,-x"));
    try std.testing.expect(s.flag("-w") and !s.has(.return_type));
}
