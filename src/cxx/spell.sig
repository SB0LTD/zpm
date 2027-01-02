//! @zpm/cxx: types and declarations in words, as Clang writes them: `__PRETTY_FUNCTION__`,
//! `__func__`, and the names of instances in messages.
//!
//! Differences to Clang: template arguments that are the default ones are written too, aliases are
//! written as what they stand for, and lambdas and unnamed classes do not say where they stand.
//! debug.sig has its own spelling, that of debuggers.

const std = @import("std");
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const Special = @import("special.sig").Special;

const none = base.none;
const Unit = unit.Unit;
const Type = types.Type;
const Writer = std.Io.Writer;
const Error = Writer.Error;

/// Nothing is written deeper than that.
const deepest = 30;

pub const Speller = struct {
    u: *const Unit,
    w: *Writer,
    /// The template whose parameters have names here.
    template: u32 = none,
    depth: u32 = 0,
    /// Something could not be written: an expression that depends on a parameter.
    rough: bool = false,

    fn put(s: *Speller, text: []const u8) Error!void {
        return s.w.writeAll(text);
    }
    fn unknown(s: *Speller) Error!void {
        s.rough = true;
        return s.put("...");
    }
    fn last(s: *const Speller) u8 {
        return if (s.w.end == 0) ' ' else s.w.buffer[s.w.end - 1];
    }

    pub fn ofType(s: *Speller, ty: Type) Error!void {
        try s.before(ty);
        if (s.u.types.kind(ty) == .func) try s.put(" ");
        return s.behind(ty);
    }

    /// What stands in front of a name of this type.
    fn before(s: *Speller, ty: Type) Error!void {
        if (s.depth >= deepest) return s.unknown();
        s.depth += 1;
        defer s.depth -= 1;
        const u = s.u;
        const t = &u.types;
        const n = t.node(ty).*;
        switch (n.kind) {
            .pointer, .lref, .rref, .member_ptr => {
                try s.before(n.a);
                const k = t.kind(n.a);
                if (k == .func or k == .array) {
                    try s.put(" (");
                } else if (s.last() != '*' and s.last() != '&') try s.put(" ");
                if (n.kind == .member_ptr) {
                    try s.ofType(t.memberClass(ty));
                    try s.put("::");
                }
                try s.put(switch (n.kind) {
                    .lref => "&",
                    .rref => "&&",
                    else => "*",
                });
                if (ty.is_const) try s.put("const");
                if (ty.is_volatile) try s.put(if (ty.is_const) " volatile" else "volatile");
                if (ty.is_restrict) try s.put(if (ty.is_const or ty.is_volatile) " __restrict" else "__restrict");
                return;
            },
            .func, .array => return s.before(n.a),
            else => {},
        }
        if (ty.is_const) try s.put("const ");
        if (ty.is_volatile) try s.put("volatile ");
        switch (n.kind) {
            .record, .enum_ => return s.qualified(n.b),
            .vector => {
                try s.put("__attribute__((__vector_size__(");
                if (n.flags.by_expr) try s.unknown() else try s.w.print("{d}", .{n.b});
                try s.put(" * sizeof(");
                try s.ofType(n.a);
                try s.put(")))) ");
                return s.ofType(n.a);
            },
            .complex => {
                try s.put("_Complex ");
                return s.ofType(n.a);
            },
            .other_pointer => {
                try s.ofType(n.a);
                return s.put(if (s.u.target.word() == 8) " __ptr32" else " __ptr64");
            },
            .atomic => {
                try s.put("_Atomic(");
                try s.ofType(n.a);
                return s.put(")");
            },
            .bitint => {
                if (n.flags.by_expr) return s.unknown();
                return s.w.print("{s}_BitInt({d})", .{ if (n.flags.unsigned) "unsigned " else "", n.b });
            },
            .special => {
                var buf: [40]u8 = undefined;
                return s.put(Special.of(n.b).name(&buf));
            },
            .param => return s.parameter(n.b >> 16, n.b & 0xffff),
            .template_id => {
                try s.qualified(n.b);
                return s.withArgs(n.hi);
            },
            .member_of => {
                try s.put("typename ");
                try s.ofType(n.a);
                try s.put("::");
                try s.put(u.text(n.b));
                if (n.hi != none) try s.withArgs(n.hi);
            },
            .expansion => {
                try s.ofType(n.a);
                try s.put("...");
            },
            .auto => try s.put("auto"),
            .decltype_auto => try s.put("decltype(auto)"),
            else => try s.put(simple(n.kind) orelse return s.unknown()),
        }
    }

    /// The name of a parameter of `template`. Equal types of several templates are one, with the names of the first.
    fn parameter(s: *Speller, depth: u32, index: u32) Error!void {
        const u = s.u;
        if (s.template == none) return s.unknown();
        const x = u.templateOf(s.template).*;
        for (0..x.nparams) |i| {
            const q = u.template_params.at(x.params + @as(u32, @intCast(i))).*;
            if (q.depth != depth or q.index != index) continue;
            if (q.decl == none or u.decl(q.decl).name == none) break;
            return s.put(u.text(u.decl(q.decl).name));
        }
        return s.unknown();
    }

    /// What stands behind the name.
    fn behind(s: *Speller, ty: Type) Error!void {
        if (s.depth >= deepest) return;
        s.depth += 1;
        defer s.depth -= 1;
        const t = &s.u.types;
        const n = t.node(ty).*;
        switch (n.kind) {
            .pointer, .lref, .rref, .member_ptr => {
                const k = t.kind(n.a);
                if (k == .func or k == .array) try s.put(")");
                return s.behind(n.a);
            },
            .array => {
                if (n.flags.by_expr) {
                    try s.put("[");
                    const e = s.u.tree(n.b);
                    if (e.op == .name and s.u.decl(e.a).kind == .template_param) {
                        const q = s.u.paramOf(e.a);
                        try s.parameter(q.depth, q.index);
                    } else try s.unknown();
                    try s.put("]");
                } else if (n.flags.unknown) try s.put("[]") else try s.w.print("[{d}]", .{t.arrayLen(ty)});
                return s.behind(n.a);
            },
            .func => {
                try s.parameters(ty);
                return s.behind(n.a);
            },
            else => {},
        }
    }

    /// `(int, char) const &`
    fn parameters(s: *Speller, ty: Type) Error!void {
        const t = &s.u.types;
        const f = t.funcInfo(ty);
        try s.put("(");
        for (t.params_of(ty), 0..) |x, i| {
            if (i != 0) try s.put(", ");
            try s.ofType(x);
        }
        if (f.variadic) try s.put(if (t.params_of(ty).len == 0) "..." else ", ...");
        try s.put(")");
        if (f.cv & 1 != 0) try s.put(" const");
        if (f.cv & 2 != 0) try s.put(" volatile");
        switch (f.ref) {
            .none => {},
            .l => try s.put(" &"),
            .r => try s.put(" &&"),
        }
    }

    pub fn withArgs(s: *Speller, args: types.Args) Error!void {
        try s.put("<");
        var first = true;
        try s.list(args, &first);
        try s.put(">");
    }
    fn list(s: *Speller, args: types.Args, first: *bool) Error!void {
        for (s.u.types.argsOf(args)) |a| {
            if (a.kind == .pack) {
                try s.list(a.x, first);
                continue;
            }
            if (!first.*) try s.put(", ");
            first.* = false;
            try s.argument(a);
        }
    }

    fn argument(s: *Speller, a: types.Arg) Error!void {
        const u = s.u;
        switch (a.kind) {
            .type => return s.ofType(a.ty),
            .value => return s.value(a),
            .address => {
                if (a.x == none) return s.w.print("{d}", .{a.lo});
                if (!u.types.isRef(a.ty) and u.types.kind(a.ty) != .record) try s.put("&");
                return s.qualified(a.x);
            },
            .template => return s.qualified(a.x),
            .pack => return s.withArgs(a.x),
            .expr => {
                const x = u.tree(if (u.tree(a.x).op == .expansion) u.tree(a.x).a else a.x);
                if (x.op != .name or u.decl(x.a).kind != .template_param) return s.unknown();
                try s.parameter(u.paramOf(x.a).depth, u.paramOf(x.a).index);
                if (u.tree(a.x).op == .expansion) try s.put("...");
            },
        }
    }

    fn value(s: *Speller, a: types.Arg) Error!void {
        const u = s.u;
        const v: i128 = @bitCast(a.lo | (@as(u128, a.hi) << 64));
        var ty = a.ty;
        switch (u.types.kind(ty)) {
            .bool => return s.put(if (a.lo != 0) "true" else "false"),
            .nullptr, .pointer, .member_ptr => return s.put("nullptr"),
            .char => if (a.lo >= 32 and a.lo < 127) {
                const c: u8 = @intCast(a.lo);
                return s.w.print("'{s}{c}'", .{ if (c == '\'' or c == '\\') "\\" else "", c });
            },
            .float => return s.w.print("{e}", .{@as(f32, @bitCast(@as(u32, @truncate(a.lo))))}),
            .double => return s.w.print("{e}", .{@as(f64, @bitCast(a.lo))}),
            .float16, .fp16 => return s.w.print("{e}", .{@as(f16, @bitCast(@as(u16, @truncate(a.lo))))}),
            .enum_ => {
                const e = u.types.node(a.ty).b;
                ty = if (u.decl(e).a == none) .basic(.int) else .of(u.decl(e).a);
                // The value of an enumerator is as wide as a register, that of an argument as its type.
                const wide = u.types.intBits(ty);
                const mask: u64 = if (wide == 0 or wide >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(wide)) - 1;
                var d = if (u.decl(e).inner != none) u.scope(u.decl(e).inner).first else none;
                while (d != none) : (d = u.decl(d).sibling) {
                    const x = u.decl(d);
                    if (x.kind != .enumerator or (x.a | (@as(u64, x.b) << 32)) & mask != a.lo & mask) continue;
                    try s.owner(u.decl(e).scope);
                    if (u.decl(e).flags.constexpr) {
                        try s.name(e);
                        try s.put("::");
                    }
                    return s.put(u.text(x.name));
                }
                try s.put("(");
                try s.qualified(e);
                try s.put(")");
            },
            else => {},
        }
        // The bits are those of the type; a sign is spread over all of them.
        const bits = u.types.intBits(ty);
        if (!u.types.isSigned(ty) or bits == 0 or bits >= 128) return s.w.print("{d}", .{v});
        const up: u7 = @intCast(128 - bits);
        return s.w.print("{d}", .{(v << up) >> up});
    }

    /// The name behind those of what it is in: `ns::A<int>::f`.
    pub fn qualified(s: *Speller, d: u32) Error!void {
        try s.owner(s.u.decl(d).scope);
        return s.name(d);
    }

    fn owner(s: *Speller, scope: u32) Error!void {
        if (scope == none) return;
        if (s.depth >= deepest) return s.unknown();
        s.depth += 1;
        defer s.depth -= 1;
        const u = s.u;
        const x = u.scope(scope).*;
        try s.owner(x.parent);
        switch (x.kind) {
            .class => try s.name(x.decl),
            .namespace => {
                if (x.is_inline) return;
                const n = u.decl(x.decl).name;
                try s.put(if (n == none) "(anonymous namespace)" else u.text(n));
            },
            .function => {
                if (x.decl == none or u.decl(x.decl).kind != .function) return;
                try s.name(x.decl);
                try s.parameters(u.decl(x.decl).ty);
            },
            else => return,
        }
        try s.put("::");
    }

    /// Without what it is in. A class has its arguments behind it, a function has not.
    pub fn name(s: *Speller, d: u32) Error!void {
        const u = s.u;
        const x = u.decl(d).*;
        if (x.kind == .function) switch (u.funcOf(d).role) {
            .constructor => return s.put(plainName(u, u.memberOf(d) orelse none)),
            .destructor => {
                try s.put("~");
                return s.put(plainName(u, u.memberOf(d) orelse none));
            },
            .conversion => {
                try s.put("operator ");
                return s.ofType(u.types.node(x.ty).a);
            },
            else => {},
        };
        try s.put(plainName(u, d));
        if (x.kind == .class and x.from != none and x.args != none and u.decl(x.from).kind == .template) try s.withArgs(x.args);
    }

    /// `T = int, U = char` for every template that something around `d`, or `d` itself, is made from.
    fn bindings(s: *Speller, d: u32, first: *bool) Error!void {
        const u = s.u;
        if (s.depth >= deepest) return;
        s.depth += 1;
        defer s.depth -= 1;
        const x = u.decl(d).*;
        var scope = x.scope;
        while (scope != none) : (scope = u.scope(scope).parent) if (u.scope(scope).kind == .class or u.scope(scope).kind == .function) {
            if (u.scope(scope).decl != none) try s.bindings(u.scope(scope).decl, first);
            break;
        };
        if (x.from == none or x.args == none or u.decl(x.from).kind != .template) return;
        if (x.kind == .class) if (u.instance(x.from, x.args)) |i| if (u.instances.at(i).state == .explicit) return;
        const t = u.templateOf(x.from).*;
        for (u.types.argsOf(x.args), 0..) |a, i| {
            if (i >= t.nparams) break;
            const q = u.template_params.at(t.params + @as(u32, @intCast(i))).*;
            if (q.decl == none or u.decl(q.decl).name == none) continue;
            try s.put(if (first.*) " [" else ", ");
            first.* = false;
            try s.put(u.text(u.decl(q.decl).name));
            try s.put(" = ");
            try s.argument(a);
        }
    }
};

fn plainName(u: *const Unit, d: u32) []const u8 {
    if (d == none) return "(unnamed)";
    const x = u.decl(d);
    if (x.kind == .class and u.classOf(d).lambda) return "(lambda)";
    if (x.name != none) return u.text(x.name);
    return switch (x.kind) {
        .class => switch (u.classOf(d).key) {
            .class => "(unnamed class)",
            .@"struct" => "(unnamed struct)",
            .@"union" => "(unnamed union)",
        },
        .enumeration => "(unnamed enum)",
        else => "(unnamed)",
    };
}

fn simple(k: types.Kind) ?[]const u8 {
    return switch (k) {
        .void => "void",
        .bool => "bool",
        .char => "char",
        .schar => "signed char",
        .uchar => "unsigned char",
        .wchar => "wchar_t",
        .char8 => "char8_t",
        .char16 => "char16_t",
        .char32 => "char32_t",
        .short => "short",
        .ushort => "unsigned short",
        .int => "int",
        .uint => "unsigned int",
        .long => "long",
        .ulong => "unsigned long",
        .llong => "long long",
        .ullong => "unsigned long long",
        .int128 => "__int128",
        .uint128 => "unsigned __int128",
        .float16 => "_Float16",
        .fp16 => "__fp16",
        .bf16 => "__bf16",
        .float => "float",
        .double => "double",
        .ldouble => "long double",
        .float128 => "__float128",
        .nullptr => "std::nullptr_t",
        else => null,
    };
}

/// `__PRETTY_FUNCTION__` in `f`: `T *ns::A<int>::f(T, int) const [T = char]`. What does not fit is left out.
pub fn pretty(u: *const Unit, f: u32, buf: []u8) []const u8 {
    const x = u.decl(f).*;
    const t = if (x.from != none and x.args != none and u.decl(x.from).kind == .template) x.from else none;
    if (t != none and u.templateOf(t).pattern != none and u.types.kind(u.decl(u.templateOf(t).pattern).ty) == .func) {
        // With the types as the template has them, if all of them have a name.
        var w: Writer = .fixed(buf);
        var s: Speller = .{ .u = u, .w = &w, .template = t };
        head(&s, f, u.decl(u.templateOf(t).pattern).ty) catch return w.buffered();
        if (!s.rough) return w.buffered();
    }
    var w: Writer = .fixed(buf);
    var s: Speller = .{ .u = u, .w = &w };
    head(&s, f, x.ty) catch {};
    return w.buffered();
}
fn head(s: *Speller, f: u32, ty: Type) Error!void {
    const u = s.u;
    const x = u.funcOf(f);
    if (x.virtual) try s.put("virtual ");
    if (u.memberOf(f) != null and u.decl(f).flags.static and !x.explicit_this) try s.put("static ");
    const result = u.types.node(ty).a;
    const has_result = x.role != .constructor and x.role != .destructor;
    if (has_result) {
        try s.before(result);
        if (s.last() != '*' and s.last() != '&') try s.put(" ");
    }
    try s.qualified(f);
    try s.parameters(ty);
    if (has_result) try s.behind(result);
    var first = true;
    try s.bindings(f, &first);
    if (!first) try s.put("]");
}

/// `__func__`.
pub fn short(u: *const Unit, f: u32, buf: []u8) []const u8 {
    var w: Writer = .fixed(buf);
    var s: Speller = .{ .u = u, .w = &w };
    s.name(f) catch {};
    return w.buffered();
}

/// `A<int>::f<char>`: an instance in a message.
pub fn instance(u: *const Unit, d: u32, buf: []u8) []const u8 {
    var w: Writer = .fixed(buf);
    var s: Speller = .{ .u = u, .w = &w };
    s.qualified(d) catch {};
    const x = u.decl(d).*;
    if (x.kind != .class and x.from != none and x.args != none and u.decl(x.from).kind == .template) s.withArgs(x.args) catch {};
    return w.buffered();
}
