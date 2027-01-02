//! @zpm/cxx: the names of functions, variables and class data in object files, by the Itanium C++
//! ABI (section 5.1).
//!
//! What has been written once is written as a substitution (`S_`, `S0_`, ...) afterwards. The
//! parts that can be substituted are kept as keys: a type, a class or namespace by its
//! declaration, a template by its own.
//!
//! An instance of a function template is named after the template's signature with its dependent
//! types, so that two templates that give the same function type have two names.
//!
//! Constraints are written as Clang 18 and later do (`Q`, `Tk`, `Tn`, `Tt`, `Tp`, `Dk`, `rq`, `rQ`): the
//! trees come from written.sig. In them parameters have the depth they were written with; in the
//! rest of a name the templates around whose arguments are known do not count.

const std = @import("std");
const base = @import("base.sig");
const lex = @import("lex.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const features = @import("features.sig");
const layout = @import("layout.sig");
const constant_ = @import("constant.sig");
const site_ = @import("site.sig");
const ms = @import("ms_mangle.sig");
const objc = @import("objc.sig");
const blocks = @import("blocks.sig");
const modules = @import("modules.sig");
const processor = @import("special.sig");
const scalable = @import("sve.sig");

const none = base.none;
const Error = base.Error;
const Unit = unit.Unit;
const Type = types.Type;

/// Which of the functions made from one constructor or destructor.
pub const Variant = enum {
    /// The only one, of other functions.
    plain,
    /// The whole object with its virtual bases (C1, D1).
    complete,
    /// Without them (C2, D2).
    base,
    /// Also frees the memory (D0). Of Visual C++: where its argument says so.
    deleting,
    /// Of Visual C++ only: also of an array, if its argument says so.
    vector_deleting,
};

pub const max_subs = 512;

pub const Mangler = struct {
    u: *Unit,
    out: []u8,
    len: usize = 0,
    subs: [max_subs]u64 = undefined,
    nsubs: u32 = 0,
    loc: u32 = 0,
    /// The depth of the headers whose parameters are T_, T0_: those further out have their arguments.
    outer: u32 = 0,
    /// Parameter lists around what is written, and whether it is behind the innermost one: `fp_`, `fL0p_`.
    nest: u32 = 0,
    behind: bool = false,
    /// What `outer` is where a concept stands in front of a parameter.
    empty: u32 = 0,
    /// The concept in front of the next `auto`, and its arguments.
    concept: u32 = none,
    with: types.Args = none,
    /// Set: nothing is kept but what tells two texts apart, and namespaces that are only written once
    /// make no difference.
    digest: ?*Digest = null,

    const type_key: u64 = 1 << 32;
    const decl_key: u64 = 2 << 32;
    const template_key: u64 = 3 << 32;
    const param_key: u64 = 4 << 32;
    /// Or-ed to the key of the type.
    const owned_key: u64 = 5 << 32;
    /// The name of a module, and of a partition.
    const module_key: u64 = 6 << 32;
    const partition_key: u64 = 7 << 32;

    /// Of a type with parameters in it: the same with another depth is another.
    fn keyOf(m: *const Mangler, t: Type) u64 {
        const k = type_key | t.raw();
        return if (m.outer != 0 and m.u.types.isDependent(t)) k | (@as(u64, m.outer) << 40) else k;
    }

    pub fn init(u: *Unit, out: []u8) Mangler {
        return .{ .u = u, .out = out };
    }

    // ---- writing ----

    fn put(m: *Mangler, s: []const u8) Error!void {
        if (m.digest) |d| return d.add(s);
        if (s.len > m.out.len - m.len) return error.NoSpace;
        @memcpy(m.out[m.len..][0..s.len], s);
        m.len += s.len;
    }
    fn print(m: *Mangler, comptime f: []const u8, args: anytype) Error!void {
        if (m.digest) |d| {
            var buf: [256]u8 = undefined;
            return d.add(std.fmt.bufPrint(&buf, f, args) catch return error.NoSpace);
        }
        const s = std.fmt.bufPrint(m.out[m.len..], f, args) catch return error.NoSpace;
        m.len += s.len;
    }
    fn refuse(m: *Mangler, what: []const u8) error{Invalid} {
        return m.u.fail(m.loc, what, none);
    }
    fn source(m: *Mangler, s: []const u8) Error!void {
        try m.print("{d}", .{s.len});
        try m.put(s);
    }
    /// `_`, `0_`, `1_`, ... of counted things.
    fn seq(m: *Mangler, n: u32) Error!void {
        if (n != 0) try m.print("{d}", .{n - 1});
        try m.put("_");
    }

    fn substituted(m: *Mangler, key: u64) Error!bool {
        const i = std.mem.indexOfScalar(u64, m.subs[0..m.nsubs], key) orelse return false;
        try m.put("S");
        if (i != 0) {
            // In base 36, from the second on.
            var n = i - 1;
            var digits: [8]u8 = undefined;
            var k: usize = digits.len;
            while (true) {
                k -= 1;
                digits[k] = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"[n % 36];
                n /= 36;
                if (n == 0) break;
            }
            try m.put(digits[k..]);
        }
        try m.put("_");
        return true;
    }
    fn remember(m: *Mangler, key: u64) Error!void {
        if (m.nsubs == max_subs) return if (m.digest != null) {} else error.NoSpace;
        m.subs[m.nsubs] = key;
        m.nsubs += 1;
    }

    // ---- entry points ----

    /// The name of a function or variable in the object file.
    pub fn symbol(m: *Mangler, d: u32, v: Variant) Error![]const u8 {
        const x = m.u.decl(d);
        m.loc = x.loc;
        if (x.asm_name != none) {
            try m.put(m.u.text(x.asm_name));
            return m.out[0..m.len];
        }
        if (m.u.target.msvc()) {
            var w: ms.Mangler = .init(m.u, m.out);
            const s = try w.symbol(d, v);
            m.len = s.len;
            return s;
        }
        if (m.isPlain(d)) {
            try m.put(m.u.text(x.name));
            return m.out[0..m.len];
        }
        try m.put("_Z");
        try m.encoding(d, v);
        return m.out[0..m.len];
    }

    /// Names that C knows as well.
    fn isPlain(m: *Mangler, d: u32) bool {
        const u = m.u;
        const x = u.decl(d);
        if (u.memberOf(d) != null) return false;
        if (x.flags.c_linkage) return true;
        const at_global = x.scope == Unit.global;
        return switch (x.kind) {
            .variable => at_global and x.from == none and !x.flags.internal and !x.flags.static and x.abi_tag == none and modules.attachedTo(u, d) == none,
            .function => at_global and x.name == u.known.main,
            else => false,
        };
    }

    /// `_ZTA` and the value of the constexpr variable `d`, whose object is known: the name of an
    /// object that is a template argument.
    pub fn ofObject(m: *Mangler, d: u32) Error![]const u8 {
        if (m.u.target.msvc()) {
            var w: ms.Mangler = .init(m.u, m.out);
            return w.ofObject(d);
        }
        m.loc = m.u.decl(d).loc;
        try m.put("_ZTA");
        try m.objectArgument(d);
        return m.out[0..m.len];
    }

    pub const Special = enum { vtable, vtt, typeinfo, typeinfo_name };

    /// `_ZTV`, `_ZTT`, `_ZTI` or `_ZTS` of a type.
    pub fn ofType(m: *Mangler, what: Special, t: Type) Error![]const u8 {
        try m.put(switch (what) {
            .vtable => "_ZTV",
            .vtt => "_ZTT",
            .typeinfo => "_ZTI",
            .typeinfo_name => "_ZTS",
        });
        try m.typeName(t);
        return m.out[0..m.len];
    }

    /// `_ZTC`: the vtables of base `b` at `at` of `whole` while that is made or destroyed.
    pub fn ofConstruction(m: *Mangler, whole: Type, at: u64, b: Type) Error![]const u8 {
        try m.put("_ZTC");
        try m.typeName(whole);
        try m.print("{d}_", .{at});
        try m.typeName(b);
        return m.out[0..m.len];
    }

    const OfVariable = enum { guard, tls_wrapper, tls_init };

    pub fn ofVariable(m: *Mangler, what: OfVariable, d: u32) Error![]const u8 {
        m.loc = m.u.decl(d).loc;
        try m.put(switch (what) {
            .guard => "_ZGV",
            .tls_wrapper => "_ZTW",
            .tls_init => "_ZTH",
        });
        try m.nameOf(d, .plain);
        return m.out[0..m.len];
    }

    /// A temporary object bound to a reference that lives as long as the program: the `n`th of the variable.
    pub fn referenceTemporary(m: *Mangler, d: u32, n: u32) Error![]const u8 {
        try m.put("_ZGR");
        try m.nameOf(d, .plain);
        if (n != 0) try m.radix36(n - 1);
        try m.put("_");
        return m.out[0..m.len];
    }

    /// `_ZGIW1m`, `_ZGIW1mWP1p`: the function by which its importers have module `name`, or the partition
    /// `part` of it, begin.
    pub fn ofModule(m: *Mangler, name: base.Sym, part: base.Sym) Error![]const u8 {
        try m.put("_ZGI");
        try m.moduleName(m.u.text(name), false);
        if (part != none) try m.moduleName(m.u.text(part), true);
        return m.out[0..m.len];
    }
    /// `W1aW1b` of `a.b`.
    fn moduleName(m: *Mangler, text: []const u8, partition: bool) Error!void {
        const key = (if (partition) partition_key else module_key) | try m.u.symbols.intern(text);
        if (try m.substituted(key)) return;
        const dot = std.mem.lastIndexOfScalar(u8, text, '.');
        if (dot) |k| try m.moduleName(text[0..k], partition);
        try m.put(if (partition and dot == null) "WP" else "W");
        try m.source(if (dot) |k| text[k + 1 ..] else text);
        return m.remember(key);
    }
    /// The module that `d` belongs to, in front of its name.
    fn moduleOf(m: *Mangler, d: u32) Error!void {
        const y = modules.attachedTo(m.u, d);
        if (y != none and m.u.decl(d).name != none) try m.moduleName(m.u.text(y), false);
    }

    fn radix36(m: *Mangler, n: u32) Error!void {
        if (n >= 36) try m.radix36(n / 36);
        try m.put(&.{"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"[n % 36]});
    }

    /// Changes `this` by `fixed` bytes, then by what the vtable has at `vcall` (0: not), and calls the function.
    pub const Adjust = struct { fixed: i64 = 0, vcall: i64 = 0 };

    fn adjust(m: *Mangler, a: Adjust) Error!void {
        if (a.vcall == 0) {
            try m.put("h");
            try m.signed(a.fixed);
            try m.put("_");
        } else {
            try m.put("v");
            try m.signed(a.fixed);
            try m.put("_");
            try m.signed(a.vcall);
            try m.put("_");
        }
    }
    fn signed(m: *Mangler, n: i64) Error!void {
        if (n < 0) try m.put("n");
        try m.print("{d}", .{@abs(n)});
    }

    /// A thunk: `result` is there when the function returns another class than the one it overrides.
    pub fn thunk(m: *Mangler, d: u32, v: Variant, this: Adjust, result: ?Adjust) Error![]const u8 {
        m.loc = m.u.decl(d).loc;
        try m.put("_ZT");
        if (result) |r| {
            try m.put("c");
            try m.adjust(this);
            try m.adjust(r);
        } else try m.adjust(this);
        try m.encoding(d, v);
        return m.out[0..m.len];
    }

    // ---- functions and names ----

    /// The template a declaration is an instance of, or null.
    fn templateFor(m: *const Mangler, d: u32) ?u32 {
        const x = m.u.decl(d);
        if (x.from == none or x.args == none or m.u.decl(x.from).kind != .template) return null;
        return x.from;
    }

    fn encoding(m: *Mangler, d: u32, v: Variant) Error!void {
        const u = m.u;
        const x = u.decl(d);
        const saved = .{ m.outer, m.nest, m.behind };
        defer {
            m.outer, m.nest, m.behind = saved;
        }
        m.outer = 0;
        m.nest = 0;
        m.behind = false;
        if (m.templateFor(d)) |t| m.outer = u.templateOf(t).depth;
        try m.nameOf(d, v);
        if (x.kind != .function) return;
        if (m.isPlain(d)) return;
        var ty = x.ty;
        const f = u.funcOf(d);
        if (m.templateFor(d)) |t| {
            const p = u.templateOf(t).pattern;
            if (p == none) return m.refuse("this template's signature is not known");
            ty = u.decl(p).ty;
            if (f.role != .constructor and f.role != .destructor and f.role != .conversion) {
                if (m.saysOf(d)) |s| {
                    m.concept = s.result;
                    m.with = s.result_args;
                }
                defer m.concept = none;
                try m.behindParameters(u.types.node(ty).a);
            }
        }
        try m.enabling(d);
        try m.parameters(ty);
        try m.constraint(d);
    }

    /// `Ua9enable_ifI`, for every condition `X`, the expression and `E`, and `E`.
    fn enabling(m: *Mangler, d: u32) Error!void {
        const u = m.u;
        const l = u.list(u.funcOf(d).conditions);
        if (l.len == 0) return;
        try m.put("Ua9enable_ifI");
        if (u.decl(d).flags.internal or u.decl(d).flags.static) {
            // Nobody else reads it: where the conditions stand is enough.
            try m.print("Li{d}E", .{l[1]});
        } else {
            const saved = .{ m.nest, m.behind };
            defer {
                m.nest, m.behind = saved;
            }
            m.nest += 1;
            m.behind = false;
            var k: usize = 0;
            while (k < l.len) : (k += 3) {
                try m.put("X");
                try m.expression(l[k]);
                try m.put("E");
            }
        }
        return m.put("E");
    }

    /// The type of a result: parameters of the function in it are those of the list it stands behind.
    fn behindParameters(m: *Mangler, t: Type) Error!void {
        const saved = .{ m.nest, m.behind };
        defer {
            m.nest, m.behind = saved;
        }
        m.nest += 1;
        m.behind = true;
        return m.typeName(t);
    }

    /// What written.sig has read of the constraints of function `d`; null: there are none, or they cannot be written.
    fn saysOf(m: *const Mangler, d: u32) ?*const unit.Says {
        const u = m.u;
        var i = if (u.decl(d).kind == .function) u.funcOf(d).says else none;
        if (i == none) if (m.templateFor(d)) |t| {
            i = u.templateOf(t).says;
        };
        if (i == none) return null;
        const s = u.says.at(i);
        return if (s.failed) null else s;
    }

    /// `Q` and a constraint.
    fn required(m: *Mangler, e: u32, s: *const unit.Says) Error!void {
        if (e == none) return;
        const saved = .{ m.outer, m.nest, m.behind };
        defer {
            m.outer, m.nest, m.behind = saved;
        }
        m.outer = s.empty;
        m.nest += 1;
        m.behind = true;
        try m.put("Q");
        return m.expression(e);
    }

    /// Functions that differ in their constraints only have different names. Where an expression is one that
    /// nobody can write, `Q` is followed by a vendor's expression, `u <name> E`, whose name is a hash of the
    /// tokens: every file that sees the same text gets the same name, but another compiler does not.
    fn constraint(m: *Mangler, d: u32) Error!void {
        if (m.saysOf(d)) |s| return m.required(s.function, s);
        if (m.constraintOf(d)) |h| try m.print("Qu18requires{x:0>10}E", .{h & 0xff_ffff_ffff});
    }
    /// The hash of what is asked for, if anything is.
    pub fn constraintOf(m: *Mangler, d: u32) ?u64 {
        const u = m.u;
        var h: std.hash.Fnv1a_64 = .init();
        var some = false;
        if (m.templateFor(d)) |t| {
            const x = u.templateOf(t);
            for (0..x.nparams) |i| {
                const c = u.template_params.at(x.params + @as(u32, @intCast(i))).constraint;
                if (c.empty()) continue;
                h.update(std.mem.asBytes(&std.mem.nativeToLittle(u32, @intCast(i))));
                m.spelled(&h, c, &some);
            }
            m.spelled(&h, x.requires, &some);
        }
        m.spelled(&h, u.funcOf(d).requires_tokens, &some);
        return if (some) h.final() else null;
    }
    fn spelled(m: *Mangler, h: *std.hash.Fnv1a_64, r: unit.Range, some: *bool) void {
        if (r.empty()) return;
        some.* = true;
        for (m.u.tokens[r.start..r.end]) |t| {
            h.update(@tagName(t.kind));
            if (t.sym != none) h.update(m.u.text(t.sym));
            h.update(" ");
        }
        h.update(";");
    }

    fn parameters(m: *Mangler, ty: Type) Error!void {
        const u = m.u;
        const ps = u.types.params_of(ty);
        const saved = .{ m.nest, m.behind };
        defer {
            m.nest, m.behind = saved;
        }
        m.nest += 1;
        m.behind = false;
        for (ps) |p| try m.typeName(p);
        if (u.types.node(ty).flags.variadic) try m.put("z") else if (ps.len == 0) try m.put("v");
    }

    /// The function whose body holds `d`, maybe inside a local class, or null.
    fn functionAround(m: *Mangler, d: u32) ?u32 {
        const u = m.u;
        var s = u.decl(d).scope;
        while (s != none) : (s = u.scope(s).parent) switch (u.scope(s).kind) {
            .function, .block => {
                var i = s;
                while (u.scope(i).kind == .block) i = u.scope(i).parent;
                return if (u.scope(i).kind == .function) u.scope(i).decl else null;
            },
            .params, .template, .class, .enumeration => {},
            else => return null,
        };
        return null;
    }

    /// The scope the name is a member of, without those that leave no trace.
    fn context(m: *Mangler, d: u32) u32 {
        const u = m.u;
        var s = u.decl(d).scope;
        while (true) switch (u.scope(s).kind) {
            .template, .params, .block => s = u.scope(s).parent,
            // Enumerators of an unscoped enumeration are not mangled; those of others are members.
            .namespace => if (u.decl(u.scope(s).decl).flags.c_linkage) {
                s = u.scope(s).parent;
            } else return s,
            else => return s,
        };
    }

    fn isStd(m: *Mangler, s: u32) bool {
        return s != none and s == m.u.std_scope;
    }

    pub fn nameOf(m: *Mangler, d: u32, v: Variant) Error!void {
        const u = m.u;
        const x = u.decl(d);
        if (m.functionAround(d)) |f| {
            try m.put("Z");
            try m.encoding(f, m.outerVariant(f));
            try m.put("E");
            // Members of local classes are named from the class on.
            if (m.u.scope(m.context(d)).kind != .function) return m.nested(d, v);
            try m.unqualified(d, v);
            if (m.templateFor(d) != null) try m.argumentsOf(d);
            // Later ones of the same name are numbered (`b` of variables, set when it is declared).
            if (x.kind == .variable and x.b != none and x.b != 0) {
                if (x.b - 1 < 10) try m.print("_{d}", .{x.b - 1}) else try m.print("__{d}_", .{x.b - 1});
            }
            return;
        }
        const s = m.context(d);
        const t = m.templateFor(d);
        if (m.friendOf(d) == null and (u.scope(s).kind == .global or m.isStd(s))) {
            if (t) |tt| {
                if (!try m.substituted(template_key | tt)) {
                    if (m.isStd(s)) try m.put("St");
                    try m.unqualified(d, v);
                    try m.remember(template_key | tt);
                }
                try m.argumentsOf(d);
            } else {
                if (m.isStd(s)) try m.put("St");
                try m.unqualified(d, v);
            }
            return;
        }
        return m.nested(d, v);
    }

    fn isInInstance(u: *const Unit, c: u32) bool {
        if (u.decl(c).from != none) return true;
        var i = u.decl(c).inner;
        while (i != none) : (i = u.scope(i).parent) if (u.scope(i).kind == .template and u.scope(i).first != none) return true;
        return false;
    }

    /// The class whose constrained friend `d` is, when it is another function for every instance of that:
    /// then its name is that of a member with `F` in front.
    fn friendOf(m: *const Mangler, d: u32) ?u32 {
        const u = m.u;
        if (u.decl(d).kind != .function) return null;
        const t = m.templateFor(d);
        const c = u.decl(t orelse d).b;
        if (c == none or u.memberOf(d) != null) return null;
        const s = m.saysOf(d) orelse return null;
        return if (if (t == null) isInInstance(u, c) else s.around) c else null;
    }

    /// `N <qualifiers> <where> <name> E`
    fn nested(m: *Mangler, d: u32, v: Variant) Error!void {
        const u = m.u;
        const x = u.decl(d);
        const friend = m.friendOf(d);
        const around = friend orelse u.scope(m.context(d)).decl;
        try m.put("N");
        if (x.kind == .function) {
            const n = u.types.node(x.ty);
            if (u.funcOf(d).explicit_this) try m.put("H");
            if (n.cv & 2 != 0) try m.put("V");
            if (n.cv & 1 != 0) try m.put("K");
            switch (n.flags.ref) {
                .none => {},
                .l => try m.put("R"),
                .r => try m.put("O"),
            }
        }
        if (m.templateFor(d)) |tt| {
            if (!try m.substituted(template_key | tt)) {
                try m.prefix(around);
                if (friend != null) try m.put("F");
                try m.unqualified(d, v);
                try m.remember(template_key | tt);
            }
            try m.argumentsOf(d);
        } else {
            try m.prefix(around);
            if (friend != null) try m.put("F");
            try m.unqualified(d, v);
        }
        try m.put("E");
    }

    fn outerVariant(m: *Mangler, f: u32) Variant {
        return switch (m.u.funcOf(f).role) {
            .constructor, .destructor => .complete,
            else => .plain,
        };
    }

    /// A namespace or class as the first part of a longer name.
    fn prefix(m: *Mangler, d: u32) Error!void {
        const u = m.u;
        if (d == 0) return;
        const x = u.decl(d);
        // Of a local class: `Z...E` has said it.
        if (x.kind == .function) return;
        if (x.kind == .namespace and x.inner == u.std_scope) return m.put("St");
        if (x.kind == .namespace and x.flags.c_linkage and x.name == none) return m.prefix(u.scope(x.scope).decl);
        try m.classOrSpace(d, true);
    }

    /// A class or namespace with its substitution. `part`: inside `N...E`.
    fn classOrSpace(m: *Mangler, d: u32, part: bool) Error!void {
        const u = m.u;
        const x = u.decl(d);
        if (try m.substituted(decl_key | d)) return;
        if (!part and m.functionAround(d) != null) {
            try m.nameOf(d, .plain);
            return m.remember(decl_key | d);
        }
        const s = m.context(d);
        const outer = u.scope(s).decl;
        const in_std = m.isStd(s);
        const wrapped = !part and u.scope(s).kind != .global and !in_std;
        if (m.templateFor(d)) |t| {
            if (in_std) if (try m.standardInstance(d)) return;
            // The whole is `N <template> <arguments> E` even when the template is a substitution.
            if (wrapped) try m.put("N");
            if (if (in_std) m.standardTemplate(x.name) else null) |short| {
                try m.put(short);
            } else if (!try m.substituted(template_key | t)) {
                if (in_std) try m.put("St") else try m.prefix(outer);
                try m.unqualified(d, .plain);
                try m.remember(template_key | t);
            }
            try m.arguments(x.args);
            if (wrapped) try m.put("E");
        } else {
            if (wrapped) try m.put("N");
            if (in_std) try m.put("St") else try m.prefix(outer);
            try m.unqualified(d, .plain);
            if (wrapped) try m.put("E");
        }
        try m.remember(decl_key | d);
    }

    fn isKnown(m: *Mangler, key: u64) bool {
        return std.mem.indexOfScalar(u64, m.subs[0..m.nsubs], key) != null;
    }

    /// `Sa`, `Sb`: members of `std` itself; libc++ puts its own into an inline namespace.
    fn standardTemplate(m: *Mangler, name: base.Sym) ?[]const u8 {
        const n = m.u.text(name);
        if (std.mem.eql(u8, n, "allocator")) return "Sa";
        if (std.mem.eql(u8, n, "basic_string")) return "Sb";
        return null;
    }

    fn isStdOfChar(m: *Mangler, a: types.Arg, name: []const u8) bool {
        const u = m.u;
        if (a.kind != .type) return false;
        const d = u.classType(a.ty) orelse return false;
        const x = u.decl(d);
        if (a.ty.hasCv() or m.templateFor(d) == null or !m.isStd(m.context(d)) or !std.mem.eql(u8, u.text(x.name), name)) return false;
        const as = u.types.argsOf(x.args);
        return as.len == 1 and as[0].kind == .type and as[0].ty == Type.basic(.char);
    }

    /// `Ss`, `Si`, `So`, `Sd`.
    fn standardInstance(m: *Mangler, d: u32) Error!bool {
        const x = m.u.decl(d);
        const as = m.u.types.argsOf(x.args);
        if (as.len < 2 or as[0].kind != .type or as[0].ty != Type.basic(.char) or !m.isStdOfChar(as[1], "char_traits")) return false;
        const n = m.u.text(x.name);
        const eql = std.mem.eql;
        if (as.len == 3 and eql(u8, n, "basic_string") and m.isStdOfChar(as[2], "allocator")) {
            try m.put("Ss");
            return true;
        }
        if (as.len != 2) return false;
        const short = if (eql(u8, n, "basic_istream")) "Si" else if (eql(u8, n, "basic_ostream")) "So" else if (eql(u8, n, "basic_iostream")) "Sd" else return false;
        try m.put(short);
        return true;
    }

    fn unqualified(m: *Mangler, d: u32, v: Variant) Error!void {
        const u = m.u;
        const x = u.decl(d);
        if (u.mods != null) try m.moduleOf(d);
        switch (x.kind) {
            .function => {
                const f = u.funcOf(d);
                switch (f.role) {
                    .constructor => try m.put(switch (v) {
                        .base => "C2",
                        else => "C1",
                    }),
                    .destructor => try m.put(switch (v) {
                        .base => "D2",
                        .deleting => "D0",
                        else => "D1",
                    }),
                    .conversion => {
                        try m.put("cv");
                        // Of a template: the type as it was written.
                        const t = m.templateFor(d);
                        const from = if (t) |i| u.decl(u.templateOf(i).pattern).ty else x.ty;
                        try m.typeName(u.types.node(from).a);
                    },
                    .operator => {
                        const has_object = u.memberOf(d) != null and !x.flags.static and !f.explicit_this;
                        const n = u.types.params_of(x.ty).len + @intFromBool(has_object);
                        const s = operatorName(f.op, n == 1, f.array) orelse return m.refuse("this operator has no name in object files");
                        try m.put(s);
                    },
                    .literal => {
                        try m.put("li");
                        // The name is `""_x`.
                        const n = u.text(x.name);
                        try m.source(if (n.len > 2) n[2..] else n);
                    },
                    .guide => return m.refuse("a deduction guide has no name in object files"),
                    .plain => {
                        try m.internalMark(d);
                        try m.source(u.text(x.name));
                    },
                }
            },
            .class => {
                const c = u.classOf(d);
                if (c.lambda) {
                    try m.put("Ul");
                    if (c.call == none) return m.refuse("the lambda is not complete");
                    const call = u.decl(c.call);
                    const saved = .{ m.outer, m.nest, m.behind };
                    defer {
                        m.outer, m.nest, m.behind = saved;
                    }
                    m.nest = 0;
                    if (call.kind == .template) {
                        m.outer = u.templateOf(c.call).depth;
                        try m.lambdaHeader(c.call);
                        try m.parameters(u.decl(u.templateOf(c.call).pattern).ty);
                    } else try m.parameters(call.ty);
                    try m.put("E");
                    try m.seq(c.number);
                } else if (x.name == none) {
                    try m.put("Ut");
                    try m.seq(c.number);
                } else try m.source(u.text(x.name));
            },
            .enumeration => if (x.name == none) {
                try m.put("Ut");
                try m.seq(if (x.b == none) 0 else x.b);
            } else try m.source(u.text(x.name)),
            .namespace => if (x.name == none) try m.put("12_GLOBAL__N_1") else try m.source(u.text(x.name)),
            else => {
                if (x.name == none) return m.refuse("something without a name needs one in the object file");
                try m.internalMark(d);
                try m.source(u.text(x.name));
            },
        }
        if (x.abi_tag != none) {
            var tags = std.mem.splitScalar(u8, u.text(x.abi_tag), ',');
            while (tags.next()) |tag| {
                try m.put("B");
                try m.source(tag);
            }
        }
    }

    /// `L` before static functions and variables of a namespace.
    fn internalMark(m: *Mangler, d: u32) Error!void {
        const u = m.u;
        const x = u.decl(d);
        const s = u.scope(m.context(d)).kind;
        if (x.flags.static and (s == .global or s == .namespace) and m.functionAround(d) == null) try m.put("L");
    }

    // ---- types ----

    fn builtin(k: types.Kind) ?[]const u8 {
        return switch (k) {
            .void => "v",
            .bool => "b",
            .char => "c",
            .schar => "a",
            .uchar => "h",
            .wchar => "w",
            .char8 => "Du",
            .char16 => "Ds",
            .char32 => "Di",
            .short => "s",
            .ushort => "t",
            .int => "i",
            .uint => "j",
            .long => "l",
            .ulong => "m",
            .llong => "x",
            .ullong => "y",
            .int128 => "n",
            .uint128 => "o",
            .bf16 => "DF16b",
            .fp16 => "Dh",
            .float16 => "DF16_",
            .float => "f",
            .double => "d",
            .ldouble => "e",
            .float128 => "g",
            .nullptr => "Dn",
            .auto => "Da",
            .decltype_auto => "Dc",
            else => null,
        };
    }

    /// The vectors of `arm_neon.h`: as `__Int8x16_t` on ARM64, elsewhere and at Apple as `__simd128_int8_t`.
    fn neon(m: *Mangler, n: types.Node) Error!void {
        const u = m.u;
        if (scalable.ofFixed(&u.types, n)) |s| {
            var name: [40]u8 = undefined;
            const own = s.name(&name);
            const bytes = u.types.scalarSize(n.a).?.size * n.b;
            // As if it were a class template of the type and the size of the vector in bits.
            return m.print("9__SVE_VLSIu{d}{s}Lj{d}EE", .{ own.len, own, @as(u64, if (s.element == .bool) 64 else 8) * bytes });
        }
        const of = u.types.scalarSize(n.a).?.size;
        const with_sign = u.types.isSigned(n.a);
        const float = switch (u.types.kind(n.a)) {
            .bf16, .fp16, .float16, .float, .double => true,
            else => false,
        };
        const poly = n.hi == @backingInt(types.Types.Neon.polynomial);
        const new = u.target.arch == .aarch64 and u.target.os != .macos;
        const what: []const u8 = if (poly) "poly" else if (u.types.kind(n.a) == .bf16) "bfloat" else if (float) "float" else if (with_sign) "int" else "uint";
        var buf: [40]u8 = undefined;
        const s = (if (new)
            std.fmt.bufPrint(&buf, "__{c}{s}{d}x{d}_t", .{ std.ascii.toUpper(what[0]), what[1..], 8 * of, n.b })
        else
            std.fmt.bufPrint(&buf, "__simd{d}_{s}{d}_t", .{ 8 * of * n.b, what, 8 * of })) catch return error.NoSpace;
        try m.print("{d}{s}", .{ s.len, s });
    }

    /// A type inside of another one, or as an argument: who keeps the object is a part of it there.
    fn inner(m: *Mangler, t: Type) Error!void {
        const word = switch (objc.ownership(m.u, t) orelse return m.typeName(t)) {
            .strong => "U8__strong",
            .weak => "U6__weak",
            .autoreleasing => "U15__autoreleasing",
            .unsafe => return m.typeName(t),
        };
        if (m.u.types.kind(t) != .pointer) return m.typeName(t);
        const key = owned_key | m.keyOf(t);
        if (try m.substituted(key)) return;
        try m.put(word);
        if (t.is_restrict) try m.put("r");
        if (t.is_volatile) try m.put("V");
        if (t.is_const) try m.put("K");
        try m.typeName(t.bare());
        return m.remember(key);
    }

    pub fn typeName(m: *Mangler, given: Type) Error!void {
        const u = m.u;
        const t = try u.types.plain(given);
        const k = u.types.kind(t);
        // An array has none of its own: those of the elements are written with the elements.
        if (t.hasCv() or t.is_restrict) {
            if (try m.substituted(m.keyOf(t))) return;
            if (t.is_restrict) try m.put("r");
            if (t.is_volatile) try m.put("V");
            if (t.is_const) try m.put("K");
            try m.typeName(t.bare());
            return m.remember(m.keyOf(t));
        }
        if ((k == .auto or k == .decltype_auto) and m.concept != none) {
            const c = m.concept;
            m.concept = none;
            try m.put(if (k == .auto) "Dk" else "DK");
            return m.typeConstraint(c, m.with);
        }
        // A number of 128 bits: by what it is.
        const target = m.u.target;
        if (k == .ldouble and target.longDoubleBits() == 128) switch (target.arch) {
            .powerpc, .powerpc64, .powerpc64le => return m.put(if (target.twoDoubles()) "g" else "u9__ieee128"),
            .s390x, .sparc => return m.put("g"),
            else => {},
        };
        if (k == .float128 and target.arch.isPpc()) return m.put("u9__ieee128");
        if (builtin(k)) |s| return m.put(s);
        const n = u.types.node(t).*;
        switch (k) {
            .record, .enum_ => return m.classOrSpace(n.b, false),
            .bitint => {
                if (!n.flags.by_expr) return m.print("D{s}{d}_", .{ if (n.flags.unsigned) "U" else "B", n.b });
                try m.put(if (n.flags.unsigned) "DU" else "DB");
                try m.expression(n.b);
                return m.put("_");
            },
            .special => {
                const x = processor.Special.of(n.b);
                var buf: [40]u8 = undefined;
                const s = x.mangled(&buf);
                // Those of ARM64 are named by their place when they come again, the others are not.
                if (x.family == .sve and try m.substituted(m.keyOf(t))) return;
                if (s.vendor) try m.put("u");
                try m.source(s.name);
                if (x.family == .sve) try m.remember(m.keyOf(t));
                return;
            },
            .trait => {
                // A vendor's type with arguments.
                try m.put("u");
                try m.source(@tagName(@as(features.Trait, @fromBackingInt(@as(u8, @intCast(n.hi))))));
                return m.arguments(n.b);
            },
            else => {},
        }
        const key = if (k == .param) m.paramKey(n.b) else m.keyOf(t);
        if (try m.substituted(key)) return;
        switch (k) {
            .pointer => if (blocks.functionOf(u, t)) |f| {
                try m.put("U13block_pointer");
                try m.typeName(f);
            } else {
                try m.put("P");
                try m.inner(n.a);
            },
            .lref => {
                try m.put("R");
                try m.inner(n.a);
            },
            .rref => {
                try m.put("O");
                try m.inner(n.a);
            },
            .complex => {
                try m.put("C");
                try m.typeName(n.a);
            },
            .atomic => {
                try m.put("U7_Atomic");
                try m.typeName(n.a);
            },
            .vector => if (u.types.neonOf(t) != .none) try m.neon(n) else {
                // One of another kind of vector has the same name.
                if (n.flags.by_expr) {
                    try m.put("Dv_");
                    // Of `vector_size` the size as it is written; decl.sig divided it.
                    try m.expression(if (n.flags.unsigned) n.b else u.tree(n.b).a);
                    try m.put("_");
                } else try m.print("Dv{d}_", .{n.b});
                try m.typeName(n.a);
            },
            .member_ptr => {
                try m.put("M");
                try m.typeName(u.types.memberClass(t));
                try m.typeName(n.a);
            },
            .array => {
                try m.put("A");
                if (n.flags.by_expr) try m.expression(n.b) else if (!n.flags.unknown) try m.print("{d}", .{u.types.arrayLen(t)});
                try m.put("_");
                try m.inner(n.a);
            },
            .func => {
                // As Clang has it: nothing for the others.
                const windows = u.target.os == .windows;
                try m.put(switch (n.convention) {
                    .stdcall => "U7stdcall",
                    .fastcall => "U8fastcall",
                    .ms_abi => if (windows) "" else "U6ms_abi",
                    .sysv_abi => if (windows) "U8sysv_abi" else "",
                    else => "",
                });
                if (n.cv & 2 != 0) try m.put("V");
                if (n.cv & 1 != 0) try m.put("K");
                if (n.hi != none) {
                    const saved = .{ m.nest, m.behind };
                    defer {
                        m.nest, m.behind = saved;
                    }
                    m.nest += 1;
                    m.behind = true;
                    try m.put("DO");
                    try m.expression(n.hi);
                    try m.put("E");
                } else if (n.flags.noexcept) try m.put("Do");
                try m.put("F");
                try m.behindParameters(n.a);
                try m.parameters(t);
                switch (n.flags.ref) {
                    .none => {},
                    .l => try m.put("R"),
                    .r => try m.put("O"),
                }
                try m.put("E");
            },
            .param => try m.templateParam(n.b),
            .template_id => {
                const d = u.decl(n.b);
                if (d.kind == .template_param) {
                    // A template template parameter with arguments.
                    const p = u.paramOf(n.b);
                    const pk = m.paramKey((p.depth << 16) | p.index);
                    if (!try m.substituted(pk)) {
                        try m.templateParam((p.depth << 16) | p.index);
                        try m.remember(pk);
                    }
                    try m.arguments(n.hi);
                } else {
                    const s = m.context(n.b);
                    const wrapped = u.scope(s).kind != .global and !m.isStd(s);
                    if (wrapped) try m.put("N");
                    try m.templateName(n.b);
                    try m.arguments(n.hi);
                    if (wrapped) try m.put("E");
                }
            },
            .member_of => {
                try m.put("N");
                try m.dependentPrefix(n.a);
                try m.source(u.text(n.b));
                if (n.hi != none) try m.arguments(n.hi);
                try m.put("E");
            },
            .decltype_ => {
                const e = u.tree(n.b);
                const is_name = e.op == .name or e.op == .member or e.op == .dependent_name or e.op == .dependent_member;
                try m.put(if (is_name) "Dt" else "DT");
                try m.expression(n.b);
                try m.put("E");
            },
            .expansion => {
                try m.put("Dp");
                try m.typeName(n.a);
            },
            else => return m.refuse("this type has no name in object files"),
        }
        try m.remember(key);
    }

    fn paramKey(m: *const Mangler, at: u32) u64 {
        return param_key | (((at >> 16) -| m.outer) << 16) | (at & 0xffff);
    }

    fn templateParam(m: *Mangler, at: u32) Error!void {
        // Where headers are compared, one of those around is not one of them.
        if (m.digest != null and at >> 16 < m.outer) try m.put("?");
        const depth = (at >> 16) -| m.outer;
        const n = at & 0xffff;
        try m.put("T");
        if (depth != 0) try m.print("L{d}_", .{depth - 1});
        try m.seq(n);
    }

    /// The part before `::name` of a dependent name.
    fn dependentPrefix(m: *Mangler, t: Type) Error!void {
        const u = m.u;
        const n = u.types.node(t).*;
        switch (n.kind) {
            .record => return m.prefix(n.b),
            .member_of => {
                if (try m.substituted(m.keyOf(t))) return;
                try m.dependentPrefix(n.a);
                try m.source(u.text(n.b));
                if (n.hi != none) try m.arguments(n.hi);
            },
            .template_id => {
                if (u.decl(n.b).kind == .template_param) return m.typeName(t);
                if (try m.substituted(m.keyOf(t))) return;
                try m.templateName(n.b);
                try m.arguments(n.hi);
            },
            else => return m.typeName(t),
        }
        try m.remember(m.keyOf(t));
    }

    /// A template without arguments, inside `N...E` when it is nested.
    fn templateName(m: *Mangler, t: u32) Error!void {
        const u = m.u;
        const s = m.context(t);
        const in_std = m.isStd(s);
        if (in_std) if (m.standardTemplate(u.decl(t).name)) |short| return m.put(short);
        if (try m.substituted(template_key | t)) return;
        if (in_std) try m.put("St") else try m.prefix(u.scope(s).decl);
        if (u.mods != null) try m.moduleOf(t);
        try m.source(u.text(u.decl(t).name));
        try m.remember(template_key | t);
    }

    // ---- constraints ----

    /// The name of a concept with its arguments, if it has some besides the one it is about.
    fn typeConstraint(m: *Mangler, c: u32, args: types.Args) Error!void {
        const u = m.u;
        const s = m.context(c);
        const wrapped = u.scope(s).kind != .global and !m.isStd(s);
        if (wrapped) try m.put("N");
        if (args != none) {
            try m.templateName(c);
            try m.arguments(args);
        } else {
            if (m.isStd(s)) try m.put("St") else try m.prefix(u.scope(s).decl);
            try m.source(u.text(u.decl(c).name));
        }
        if (wrapped) try m.put("E");
    }

    /// Whether the kind of parameter cannot be told from its argument `a`: then it is written in front.
    fn needsParameter(m: *Mangler, q: *const unit.TemplateParam, a: types.Arg) Error!bool {
        const u = m.u;
        if (q.kind == .type) return !q.constraint.empty();
        if (a.kind == .pack) {
            const as = u.types.argsOf(a.x);
            return as.len == 0 or try m.needsParameter(q, as[0]);
        }
        if (q.kind == .value) return u.types.isDependent(u.decl(q.decl).ty) or hasAuto(u, u.decl(q.decl).ty);
        if (a.kind != .template or u.decl(a.x).kind != .template) return true;
        const t = u.templateOf(a.x);
        const e = if (t.requires.empty() or t.says == none) none else u.says.at(t.says).header;
        if (t.nparams != q.ninner or !isRead(u, t.params, t.nparams, t.requires, e)) return true;
        var x: Digest = .{};
        var y: Digest = .{};
        var one: Mangler = .init(u, &.{});
        one.digest = &x;
        one.outer = q.depth + 1;
        try one.parameterList(q.inner, q.ninner, q.inner_requires, q.inner_says);
        var two: Mangler = .init(u, &.{});
        two.digest = &y;
        two.outer = t.depth;
        try two.parameterList(t.params, t.nparams, t.requires, e);
        return !x.same(&y);
    }

    /// Whether written.sig has understood all constraints of a header.
    fn isRead(u: *const Unit, first: u32, n: u32, r: unit.Range, e: u32) bool {
        if (!r.empty() and e == none) return false;
        for (0..n) |i| {
            const q = u.template_params.at(first + @as(u32, @intCast(i)));
            if (!q.constraint.empty() and q.concept == none) return false;
            if (q.kind == .template and !isRead(u, q.inner, q.ninner, q.inner_requires, q.inner_says)) return false;
        }
        return true;
    }

    fn hasAuto(u: *const Unit, t: Type) bool {
        return switch (u.types.kind(t)) {
            .auto, .decltype_auto => true,
            .pointer, .lref, .rref, .expansion => hasAuto(u, u.types.node(t).a),
            else => false,
        };
    }

    /// `Ty`, `Tk <concept>`, `Tn <type>`, `Tt ... E`, with `Tp` in front of a pack.
    fn parameter(m: *Mangler, q: *const unit.TemplateParam) Error!void {
        const u = m.u;
        const saved = .{ m.nest, m.behind };
        defer {
            m.nest, m.behind = saved;
        }
        m.nest += 1;
        m.behind = false;
        if (q.pack) try m.put("Tp");
        switch (q.kind) {
            .type => {
                if (q.constraint.empty()) return m.put("Ty");
                if (q.concept == none) return m.refuse("a concept in this place is not supported in a name");
                try m.put("Tk");
                const outer = m.outer;
                defer m.outer = outer;
                m.outer = m.empty;
                try m.typeConstraint(q.concept, q.with);
            },
            .value => {
                if (!q.constraint.empty() and q.concept == none) return m.refuse("a concept in this place is not supported in a name");
                m.concept = q.concept;
                m.with = q.with;
                defer m.concept = none;
                try m.put("Tn");
                var t = u.decl(q.decl).ty;
                if (u.types.kind(t) == .expansion) t = u.types.node(t).a;
                try m.typeName(t);
            },
            .template => try m.parameterList(q.inner, q.ninner, q.inner_requires, q.inner_says),
        }
    }

    fn parameterList(m: *Mangler, first: u32, n: u32, r: unit.Range, e: u32) Error!void {
        try m.put("Tt");
        for (0..n) |i| try m.parameter(m.u.template_params.at(first + @as(u32, @intCast(i))));
        if (!r.empty()) {
            if (e == none) return m.refuse("a constraint in this place is not supported in a name");
            try m.put("Q");
            try m.expression(e);
        }
        try m.put("E");
    }

    /// The arguments of a function template's instance with what tells it from another template of that name.
    fn argumentsOf(m: *Mangler, d: u32) Error!void {
        const u = m.u;
        const t = m.templateFor(d).?;
        const args = u.decl(d).args;
        const x = u.templateOf(t);
        const as = u.types.argsOf(args);
        const of_lambda = if (u.memberOf(t)) |c| u.classOf(c).lambda else false;
        if (x.kind != .function or of_lambda or as.len != x.nparams) return m.arguments(args);
        const s = m.saysOf(d);
        const empty = m.empty;
        defer m.empty = empty;
        m.empty = if (s) |y| y.empty else 0;
        try m.put("I");
        for (0..as.len) |i| {
            const a = u.types.argsOf(args)[i];
            const q = u.template_params.at(x.params + @as(u32, @intCast(i)));
            // Constraints that cannot be written are all in the hash at the end.
            const plain = s == null and (!q.constraint.empty() or (q.kind == .template and !isRead(u, q.inner, q.ninner, q.inner_requires, q.inner_says)));
            if (!plain and try m.needsParameter(q, a)) try m.parameter(q);
            try m.argument(a);
        }
        if (s) |y| try m.required(y.header, y);
        try m.put("E");
    }

    /// The written parameters of a generic lambda and the constraint behind them.
    fn lambdaHeader(m: *Mangler, t: u32) Error!void {
        const u = m.u;
        const x = u.templateOf(t);
        const s: ?*const unit.Says = if (x.says == none or u.says.at(x.says).failed) null else u.says.at(x.says);
        const empty = m.empty;
        defer m.empty = empty;
        m.empty = if (s) |y| y.empty else 0;
        for (0..x.nparams) |i| {
            const q = u.template_params.at(x.params + @as(u32, @intCast(i)));
            // Made for an `auto`.
            if (std.mem.startsWith(u8, u.text(u.decl(q.decl).name), "auto@")) continue;
            if (s == null and (q.kind == .template or !q.constraint.empty())) {
                try m.put(if (q.pack) "TpTy" else "Ty");
                continue;
            }
            try m.parameter(q);
        }
        if (s) |y| try m.required(y.header, y);
    }

    fn requirements(m: *Mangler, e: *const unit.Tree) Error!void {
        const u = m.u;
        const saved = .{ m.nest, m.behind };
        defer {
            m.nest, m.behind = saved;
        }
        if (e.flags.alt) {
            try m.put("rQ");
            m.nest += 1;
            m.behind = false;
            const ps = u.list(e.a);
            for (ps) |d| try m.typeName(u.decl(d).ty.bare());
            if (ps.len == 0) try m.put("v");
            try m.put("_");
            m.behind = true;
        } else try m.put("rq");
        const qs = u.list(e.b);
        var i: usize = 0;
        while (i + 3 < qs.len) : (i += 4) {
            const r: unit.Requirement = @bitCast(@as(u8, @intCast(qs[i])));
            if (r.type) {
                try m.put("T");
                try m.typeName(.of(qs[i + 1]));
                continue;
            }
            try m.put(if (r.nested) "Q" else "X");
            try m.expression(qs[i + 1]);
            if (r.no_throw) try m.put("N");
            if (r.result) {
                try m.put("R");
                try m.typeConstraint(qs[i + 2], qs[i + 3]);
            }
        }
        return m.put("E");
    }

    // ---- template arguments ----

    pub fn arguments(m: *Mangler, args: types.Args) Error!void {
        try m.put("I");
        for (0..m.u.types.argsOf(args).len) |i| try m.argument(m.u.types.argsOf(args)[i]);
        try m.put("E");
    }

    fn argument(m: *Mangler, a: types.Arg) Error!void {
        const u = m.u;
        switch (a.kind) {
            .type => try m.inner(a.ty),
            .value => try m.constant(a.ty, a.lo, a.hi),
            .address => {
                if (u.types.kind(a.ty) == .record) return m.objectArgument(a.x);
                const by_ref = u.types.isRef(a.ty);
                if (a.lo != 0) return m.refuse("a template argument that points into an object is not supported");
                if (!by_ref) try m.put("Xad");
                try m.put("L");
                try m.linked(a.x);
                try m.put("E");
                if (!by_ref) try m.put("E");
            },
            .template => {
                const d = u.decl(a.x);
                if (d.kind == .template_param) {
                    const p = u.paramOf(a.x);
                    const key = m.paramKey((p.depth << 16) | p.index);
                    if (try m.substituted(key)) return;
                    try m.templateParam((p.depth << 16) | p.index);
                    return m.remember(key);
                }
                const s = m.context(a.x);
                const wrapped = u.scope(s).kind != .global and !m.isStd(s) and !m.isKnown(template_key | a.x);
                if (wrapped) try m.put("N");
                try m.templateName(a.x);
                if (wrapped) try m.put("E");
            },
            .pack => {
                try m.put("J");
                for (0..u.types.argsOf(a.x).len) |i| try m.argument(u.types.argsOf(a.x)[i]);
                try m.put("E");
            },
            .expr => {
                const e = u.tree(a.x);
                // Literals stand without X...E.
                if (e.op == .int) return m.constant(e.ty, e.value, 0);
                try m.put("X");
                try m.expression(a.x);
                try m.put("E");
            },
        }
    }

    /// `_Z` and the encoding, as they stand inside `L...E`.
    fn linked(m: *Mangler, d: u32) Error!void {
        try m.put("_Z");
        if (m.isPlain(d)) return m.source(m.u.text(m.u.decl(d).name));
        try m.encoding(d, m.outerVariantOf(d));
    }
    fn outerVariantOf(m: *Mangler, d: u32) Variant {
        return if (m.u.decl(d).kind == .function) m.outerVariant(d) else .plain;
    }

    fn constant(m: *Mangler, t: Type, lo: u64, hi: u64) Error!void {
        const u = m.u;
        try m.put("L");
        const k = u.types.kind(t);
        try m.typeName(t.bare());
        if (k == .nullptr) {
            // The type says it all.
        } else if (k == .bool) {
            try m.put(if (lo != 0) "1" else "0");
        } else if (u.types.isFloat(t)) {
            // The bits, in hexadecimal, without leading zeros left out.
            switch (k) {
                .fp16, .float16 => try m.print("{x:0>4}", .{lo}),
                .float => try m.print("{x:0>8}", .{lo}),
                .double => try m.print("{x:0>16}", .{lo}),
                else => return m.refuse("a long double as a template argument is not supported"),
            }
        } else {
            var x: i128 = @bitCast(lo | (@as(u128, hi) << 64));
            const v = if (k == .enum_) Type.of(u.decl(u.types.node(t).b).a) else t;
            const bits = u.types.intBits(v);
            const is_signed = u.types.isSigned(v);
            if (bits != 0 and bits < 128) {
                const n: u7 = @intCast(128 - bits);
                x = if (is_signed) (x << n) >> n else @bitCast((@as(u128, @bitCast(x)) << n) >> n);
            }
            if (is_signed and x < 0) try m.put("n");
            if (is_signed) try m.print("{d}", .{@abs(x)}) else try m.print("{d}", .{@as(u128, @bitCast(x))});
        }
        try m.put("E");
    }

    // ---- objects as template arguments ----

    fn objectArgument(m: *Mangler, d: u32) Error!void {
        const u = m.u;
        const o = u.objects.at(u.decl(d).x).*;
        try m.put("X");
        try m.piece(u.constants.items[o.first..][0..o.n], u.decl(d).ty, 0);
        try m.put("E");
    }

    /// Whether what lies in these bits of an object is zero.
    fn isZero(cells: []const constant_.Cell, at: u64, bits: u64) bool {
        for (cells) |c| {
            if (c.at < at or c.at >= at + bits or !c.set) continue;
            const zero = switch (c.value) {
                .int => |n| n == 0,
                // -0.0 is another value.
                .real => |r| r == 0 and !std.math.signbit(r),
                .address => |a| a.isNull(),
                .nothing => true,
            };
            if (!zero) return false;
        }
        return true;
    }

    /// The bits a member takes in its class.
    const Place = struct { ty: Type, at: u64, bits: u64 };
    fn placeOf(m: *Mangler, class: u32, i: usize) Error!?Place {
        const u = m.u;
        const c = u.classOf(class).*;
        if (i < c.nbases) {
            const b = u.basesOf(class)[i];
            return .{ .ty = b.ty, .at = b.offset * 8, .bits = (try layout.sizeOf(u, b.ty, m.loc)).size * 8 };
        }
        const d = u.fieldsOf(class)[i - c.nbases];
        const f = u.fieldOf(d).*;
        const ty = u.decl(d).ty;
        // Bit-fields without a name are no members.
        if (f.is_bits and u.decl(d).name == none) return null;
        return .{ .ty = ty, .at = f.offset * 8 + f.bit, .bits = if (f.is_bits) f.bits else (try layout.sizeOf(u, u.types.deref(ty), m.loc)).size * 8 };
    }

    /// The value of the part of type `ty` that begins `at` bits from the start of the object.
    fn piece(m: *Mangler, cells: []const constant_.Cell, ty: Type, at: u64) Error!void {
        const u = m.u;
        switch (u.types.kind(ty)) {
            .array => {
                const of = u.types.node(ty).a;
                const bits = (try layout.sizeOf(u, of, m.loc)).size * 8;
                try m.put("tl");
                try m.typeName(ty.bare());
                // Zeros at the end are left out.
                var n = u.types.arrayLen(ty);
                while (n > 0 and isZero(cells, at + (n - 1) * bits, bits)) n -= 1;
                for (0..@intCast(n)) |i| try m.piece(cells, of, at + i * bits);
            },
            .record => {
                const class = u.types.node(ty).b;
                const c = u.classOf(class).*;
                try m.put("tl");
                try m.typeName(ty.bare());
                var n: usize = c.nbases + c.nfields;
                if (c.key == .@"union") {
                    // The member that has a value.
                    for (0..n) |i| {
                        const q = try m.placeOf(class, i) orelse continue;
                        const has = for (cells) |x| {
                            if (x.set and x.at >= at + q.at and x.at < at + q.at + q.bits and isIn(u, q.ty, x.ty)) break true;
                        } else false;
                        if (!has or isZero(cells, at + q.at, q.bits)) continue;
                        const name = firstName(u, u.fieldsOf(class)[i], 0);
                        if (name == none) return m.refuse("an object with a union whose members have no names cannot be a template argument");
                        try m.put("di");
                        try m.source(u.text(name));
                        try m.piece(cells, q.ty, at + q.at);
                        break;
                    }
                    return m.put("E");
                }
                while (n > 0) : (n -= 1) {
                    const q = try m.placeOf(class, n - 1) orelse continue;
                    if (!isZero(cells, at + q.at, q.bits)) break;
                }
                for (0..n) |i| {
                    const q = try m.placeOf(class, i) orelse continue;
                    try m.piece(cells, q.ty, at + q.at);
                }
            },
            else => {
                const v: constant_.Value = for (cells) |c| {
                    if (c.set and c.at == at and c.ty.sameBare(ty)) break c.value;
                } else .nothing;
                return m.scalar(ty, v);
            },
        }
        return m.put("E");
    }
    /// The name of a member; of an unnamed class or union that of the first member in it that has one.
    fn firstName(u: *const Unit, d: u32, depth: u32) base.Sym {
        if (u.decl(d).name != none or u.fieldOf(d).is_bits or depth > 60) return u.decl(d).name;
        const c = u.classType(u.decl(d).ty) orelse return none;
        for (u.fieldsOf(c)) |f| {
            const s = firstName(u, f, depth + 1);
            if (s != none) return s;
        }
        return none;
    }
    /// Whether a number of type `ty` can be one of those in a `whole`.
    fn isIn(u: *const Unit, whole: Type, ty: Type) bool {
        return switch (u.types.kind(whole)) {
            .array => isIn(u, u.types.node(whole).a, ty),
            .record => true,
            else => whole.sameBare(ty),
        };
    }

    fn scalar(m: *Mangler, ty: Type, v: constant_.Value) Error!void {
        const u = m.u;
        switch (v) {
            .nothing => return m.constant(ty, 0, 0),
            .int => |n| {
                const bits: u128 = @bitCast(n);
                return m.constant(ty, @truncate(bits), @truncate(bits >> 64));
            },
            .real => |r| return m.constant(ty, switch (u.types.kind(ty)) {
                .fp16, .float16 => @as(u16, @bitCast(@as(f16, @floatCast(r)))),
                .float => @as(u32, @bitCast(@as(f32, @floatCast(r)))),
                .double => @as(u64, @bitCast(@as(f64, @floatCast(r)))),
                else => 0,
            }, 0),
            .address => |a| {
                if (a.isNull()) return m.constant(ty, 0, 0);
                if (a.base != .decl or a.offset != 0 or site_.isNameless(u, a.x)) return m.refuse("an object with this address in it cannot be a template argument");
                if (!u.types.isRef(ty)) try m.put("ad");
                try m.put("L");
                try m.linked(a.x);
                return m.put("E");
            },
        }
    }

    // ---- expressions of dependent types ----

    fn many(m: *Mangler, l: u32) Error!void {
        for (0..m.u.list(l).len) |i| try m.expression(m.u.list(l)[i]);
    }

    /// A name that is looked up later. `at`: 1 and its first token, or 0.
    fn unresolved(m: *Mangler, qualifier: u32, name: base.Sym, args: u32, at: u64) Error!void {
        if (qualifier != none) try m.qualifiers(.of(qualifier), at) else if (try m.namespaces(name, at, false)) try m.put("E");
        try m.source(m.u.text(name));
        if (args != none) try m.arguments(args);
    }

    /// `gs`, and `sr` with the namespaces that are written in front of `name` from token `at - 1` on. Whether there
    /// was one: then `E` follows. `more`: more than namespaces follow.
    fn namespaces(m: *Mangler, name: base.Sym, at: u64, more: bool) Error!bool {
        const u = m.u;
        if (at == 0 or m.digest != null) {
            if (more) try m.put("sr");
            return more;
        }
        const start: usize = @intCast(at - 1);
        var i = start;
        const global = u.tokens[i].kind == .colon_colon;
        if (global) i += 1;
        const first = i;
        while (i + 1 < u.tokens.len and u.tokens[i].kind == .ident and u.tokens[i + 1].kind == .colon_colon) i += 2;
        // An alias of a class can stand there as well: then no namespace is known.
        const fits = i < u.tokens.len and u.tokens[i].kind == .ident and u.tokens[i].sym == name;
        if (fits and global) try m.put("gs");
        const some = more or (fits and i != first);
        if (some) try m.put("sr");
        if (fits) {
            var k = first;
            while (k < i) : (k += 2) try m.source(u.text(u.tokens[k].sym));
        }
        return some;
    }

    /// The class in front of `::`, which depends on a parameter.
    fn qualifiers(m: *Mangler, t: Type, at: u64) Error!void {
        const u = m.u;
        // The member types behind the first one, from the last on.
        var levels: [32]Type = undefined;
        var n: usize = 0;
        var root = t.bare();
        while (u.types.kind(root) == .member_of) {
            if (n == levels.len) return error.NoSpace;
            levels[n] = root;
            n += 1;
            root = u.types.node(root).a.bare();
        }
        const r = u.types.node(root).*;
        const is_class = r.kind == .record or (r.kind == .template_id and u.decl(r.b).kind != .template_param);
        if (is_class) {
            const d = u.decl(r.b);
            _ = try m.namespaces(d.name, at, true);
            if (d.name == none) return m.refuse("a class without a name in a signature is not supported");
            try m.source(u.text(d.name));
            const args = if (r.kind == .template_id) r.hi else d.args;
            if (args != none) try m.arguments(args);
        } else {
            try m.put(if (n == 0) "sr" else "srN");
            try m.typeName(root);
        }
        while (n > 0) {
            n -= 1;
            const l = u.types.node(levels[n]).*;
            try m.source(u.text(l.b));
            if (l.hi != none) try m.arguments(l.hi);
        }
        if (is_class or u.types.kind(t) == .member_of) try m.put("E");
    }

    /// Parameter `i` of the function around, or of one that is further out.
    fn functionParam(m: *Mangler, i: u32) Error!void {
        const u = m.u;
        const d = u.decl(i);
        // The lists around that it is declared in, up to that of the function itself, whose scope says so.
        var depth: u32 = 0;
        var s = d.scope;
        while (s != none and u.scope(s).decl == none) {
            s = u.scope(s).parent;
            while (s != none and (u.scope(s).kind == .template or u.scope(s).kind == .block)) s = u.scope(s).parent;
            if (s == none or (u.scope(s).kind != .params and u.scope(s).kind != .function)) break;
            depth += 1;
        }
        const levels = m.nest -| depth -| @intFromBool(m.behind);
        if (levels == 0) try m.put("fp") else try m.print("fL{d}p", .{levels - 1});
        if (d.ty.is_restrict) try m.put("r");
        if (d.ty.is_volatile) try m.put("V");
        if (d.ty.is_const) try m.put("K");
        return m.seq(if (d.a == none) 0 else d.a);
    }

    pub fn expression(m: *Mangler, i: u32) Error!void {
        const u = m.u;
        const e = u.tree(i).*;
        switch (e.op) {
            .paren => return m.expression(e.a),
            .int => return m.constant(e.ty, e.value, if (u.types.isSigned(e.ty) and e.value >> 63 != 0) ~@as(u64, 0) else 0),
            .null_ptr => return m.put("LDnE"),
            .name => {
                const d = u.decl(e.a);
                switch (d.kind) {
                    .template_param => {
                        const p = u.paramOf(e.a);
                        return m.templateParam((p.depth << 16) | p.index);
                    },
                    // `a`: the parameter's number.
                    .parameter => return m.functionParam(e.a),
                    .enumerator => return m.constant(d.ty, d.a | (@as(u64, d.b) << 32), 0),
                    .function => if (e.c == none and u.memberOf(e.a) == null) {
                        // An unqualified name in a call may find more later.
                        return m.unresolved(none, d.name, e.b, 0);
                    },
                    // A variable template or a concept with arguments that are not known.
                    .template => return m.unresolved(none, d.name, e.b, e.value),
                    else => {},
                }
                if (e.c != none) return m.unresolved(e.c, d.name, e.b, 0);
                try m.put("L");
                try m.linked(e.a);
                return m.put("E");
            },
            .overloads => return m.unresolved(none, e.c, e.b, 0),
            .dependent_name => return m.unresolved(e.a, e.b, e.c, e.value),
            .requires => {
                if (e.b == none) return m.refuse("this expression in a signature is not supported");
                return m.requirements(&e);
            },
            .member, .dependent_member => {
                const is_this = u.tree(e.a).op == .this;
                try m.put(if (e.flags.arrow) "pt" else "dt");
                if (is_this) try m.put("fpT") else try m.expression(e.a);
                if (e.op == .dependent_member) return m.unresolved(none, e.b, e.c, 0);
                if (e.flags.set) return m.unresolved(none, u.decl(u.list(e.b)[0]).name, e.c, 0);
                return m.unresolved(none, u.decl(e.b).name, e.c, 0);
            },
            .this => return m.put("fpT"),
            .unary, .postfix => {
                const k: lex.Kind = @fromBackingInt(e.sub);
                const s = operatorName(k, true, false) orelse return m.refuse("this expression in a signature is not supported");
                try m.put(s);
                // The forms before the operand are marked.
                if (e.op == .unary and (k == .plus_plus or k == .minus_minus)) try m.put("_");
                return m.expression(e.a);
            },
            .binary, .assign => {
                const s = operatorName(@fromBackingInt(e.sub), false, false) orelse return m.refuse("this expression in a signature is not supported");
                try m.put(s);
                try m.expression(e.a);
                return m.expression(e.b);
            },
            .index => {
                if (e.b == none) return m.refuse("this expression in a signature is not supported");
                try m.put("ix");
                try m.expression(e.a);
                return m.expression(e.b);
            },
            .conditional => {
                if (e.b == none) return m.refuse("this expression in a signature is not supported");
                try m.put("qu");
                try m.expression(e.a);
                try m.expression(e.b);
                return m.expression(e.c);
            },
            .call => {
                try m.put("cl");
                try m.expression(e.a);
                try m.many(e.b);
                return m.put("E");
            },
            .cast => {
                const k: unit.CastKind = @fromBackingInt(e.sub);
                if (k == .implicit) return m.expression(e.a);
                try m.put(switch (k) {
                    .static => "sc",
                    .dynamic => "dc",
                    .constant => "cc",
                    .reinterpret => "rc",
                    .bit => return m.refuse("__builtin_bit_cast in a signature is not supported"),
                    .lanes => return m.refuse("__builtin_convertvector in a signature is not supported"),
                    else => "cv",
                });
                try m.typeName(e.ty);
                return m.expression(e.a);
            },
            .construct => {
                if (e.flags.braces) {
                    try m.put("tl");
                    try m.typeName(e.ty);
                    try m.many(e.b);
                    return m.put("E");
                }
                try m.put("cv");
                try m.typeName(e.ty);
                if (u.list(e.b).len == 1) return m.expression(u.list(e.b)[0]);
                try m.put("_");
                try m.many(e.b);
                return m.put("E");
            },
            .braced => {
                try m.put("il");
                try m.many(e.b);
                return m.put("E");
            },
            .sizeof_type, .alignof_type => {
                try m.put(if (e.op == .sizeof_type) "st" else "at");
                return m.typeName(.of(e.a));
            },
            .sizeof_value => {
                try m.put("sz");
                return m.expression(e.a);
            },
            .sizeof_pack => {
                try m.put("sZ");
                const d = u.decl(e.a);
                if (d.kind == .template_param) {
                    const p = u.paramOf(e.a);
                    return m.templateParam((p.depth << 16) | p.index);
                }
                return m.functionParam(e.a);
            },
            .noexcept_value => {
                try m.put("nx");
                return m.expression(e.a);
            },
            .expansion => {
                try m.put("sp");
                return m.expression(e.a);
            },
            .fold => {
                // `fl` and `fr` have one operand, `fL` and `fR` two. The pack's side: left folds have it right.
                const s = operatorName(@fromBackingInt(e.sub), false, false) orelse return m.refuse("this fold in a signature is not supported");
                const left = e.flags.alt;
                const both = e.a != none and e.b != none;
                try m.put(if (left) (if (both) "fL" else "fl") else (if (both) "fR" else "fr"));
                try m.put(s);
                if (e.a != none) try m.expression(e.a);
                if (e.b != none) try m.expression(e.b);
            },
            .trait => {
                try m.put("u");
                try m.source(@tagName(@as(features.Trait, @fromBackingInt(e.sub))));
                for (0..u.types.argsOf(e.b).len) |k| try m.argument(u.types.argsOf(e.b)[k]);
                return m.put("E");
            },
            .type_id => {
                if (e.b == none) {
                    try m.put("ti");
                    return m.typeName(.of(e.a));
                }
                try m.put("te");
                return m.expression(e.a);
            },
            .throw => {
                if (e.a == none) return m.put("tr");
                try m.put("tw");
                return m.expression(e.a);
            },
            else => return m.refuse("this expression in a signature is not supported"),
        }
    }
};

/// Whether two dependent types are spelled the same, whatever their parameters are called: they are
/// equal in the declarations of a template ([temp.over.link]).
pub fn sameSpelling(u: *Unit, a: Type, b: Type) bool {
    return sameSpellingIn(u, a, 0, b, 0);
}
/// The same for types from two headers that stand inside of so many others.
pub fn sameSpellingIn(u: *Unit, a: Type, outer_a: u32, b: Type, outer_b: u32) bool {
    if (a == b) return true;
    if (!u.types.isDependent(a) or !u.types.isDependent(b)) return false;
    if (u.types.kind(a) != u.types.kind(b) or a.is_const != b.is_const or a.is_volatile != b.is_volatile) return false;
    return spelledAlike(u, .{ .type = a }, outer_a, .{ .type = b }, outer_b);
}
/// The same for lists of template arguments.
pub fn sameArguments(u: *Unit, a: types.Args, b: types.Args) bool {
    if (a == b) return true;
    if (a == none or b == none or !u.types.argsDependent(a) or !u.types.argsDependent(b)) return false;
    if (u.types.argsOf(a).len != u.types.argsOf(b).len) return false;
    return spelledAlike(u, .{ .args = a }, 0, .{ .args = b }, 0);
}

const Spelled = union(enum) {
    type: Type,
    args: types.Args,

    fn put(s: Spelled, m: *Mangler) Error!void {
        switch (s) {
            .type => |t| try m.typeName(t),
            .args => |l| try m.arguments(l),
        }
    }
};

/// A text that is only compared: two sums over it and its length.
pub const Digest = struct {
    a: u64 = 0xcbf2_9ce4_8422_2325,
    b: u64 = 0x9e37_79b9_7f4a_7c15,
    len: u64 = 0,

    fn add(d: *Digest, s: []const u8) void {
        for (s) |c| {
            d.a = (d.a ^ c) *% 0x100_0000_01b3;
            d.b = std.math.rotl(u64, (d.b +% c) *% 0xff51_afd7_ed55_8ccd, 29);
        }
        d.len += s.len;
    }
    fn same(x: *const Digest, y: *const Digest) bool {
        return x.a == y.a and x.b == y.b and x.len == y.len;
    }
};

/// Writes `what` into a digest. Null: it has no name; nobody hears of that.
fn digestOf(u: *Unit, outer: u32, what: anytype) ?Digest {
    const log = u.log;
    const refused = .{ log.refused, log.refused_text, log.refused_loc, log.refused_arg };
    log.quiet += 1;
    defer {
        log.quiet -= 1;
        log.refused, log.refused_text, log.refused_loc, log.refused_arg = refused;
    }
    var x: Digest = .{};
    var m: Mangler = .init(u, &.{});
    m.digest = &x;
    m.outer = outer;
    what.put(&m) catch return null;
    return x;
}

fn spelledAlike(u: *Unit, a: Spelled, outer_a: u32, b: Spelled, outer_b: u32) bool {
    // What has no name is not equal to anything.
    const x = digestOf(u, outer_a, a) orelse return false;
    const y = digestOf(u, outer_b, b) orelse return false;
    return x.same(&y);
}

/// The same for lists from two headers that stand inside of so many others.
pub fn sameArgumentsIn(u: *Unit, a: types.Args, outer_a: u32, b: types.Args, outer_b: u32) bool {
    return a == b or spelledAlike(u, .{ .args = a }, outer_a, .{ .args = b }, outer_b);
}

/// The same for expressions; null when one of them cannot be written.
pub fn sameTrees(u: *Unit, a: u32, outer_a: u32, b: u32, outer_b: u32) ?bool {
    const x = digestOf(u, outer_a, Expression{ .tree = a }) orelse return null;
    const y = digestOf(u, outer_b, Expression{ .tree = b }) orelse return null;
    return x.same(&y);
}
const Expression = struct {
    tree: u32,
    fn put(e: Expression, m: *Mangler) Error!void {
        return m.expression(e.tree);
    }
};

/// Whether all that `s` says of template `t` (or none: of a function) can be written into a name.
pub fn hasNames(u: *Unit, t: u32, s: *const unit.Says) bool {
    const All = struct {
        t: u32,
        s: *const unit.Says,
        fn put(x: @This(), m: *Mangler) Error!void {
            if (x.s.header != none) try m.expression(x.s.header);
            if (x.s.function != none) try m.expression(x.s.function);
            if (x.s.result != none) try m.typeConstraint(x.s.result, x.s.result_args);
            if (x.t == none) return;
            const y = m.u.templateOf(x.t);
            for (0..y.nparams) |i| {
                const q = m.u.template_params.at(y.params + @as(u32, @intCast(i)));
                // The others are written as they always were.
                if (!q.constraint.empty() or q.kind == .template) try m.parameter(q);
            }
        }
    };
    return digestOf(u, 0, All{ .t = t, .s = s }) != null;
}

/// Whether the headers of two generic lambdas are written alike.
pub fn sameHead(u: *Unit, a: u32, b: u32) bool {
    const Head = struct {
        t: u32,
        fn put(x: @This(), m: *Mangler) Error!void {
            return m.lambdaHeader(x.t);
        }
    };
    const x = digestOf(u, u.templateOf(a).depth, Head{ .t = a }) orelse return true;
    const y = digestOf(u, u.templateOf(b).depth, Head{ .t = b }) orelse return true;
    return x.same(&y);
}

/// The two letters of an operator; `one`: it has one operand.
fn operatorName(k: lex.Kind, one: bool, array: bool) ?[]const u8 {
    if (one) switch (k) {
        .plus => return "ps",
        .minus => return "ng",
        .amp => return "ad",
        .star => return "de",
        else => {},
    };
    return switch (k) {
        .kw_new => if (array) "na" else "nw",
        .kw_delete => if (array) "da" else "dl",
        .kw_co_await => "aw",
        .tilde => "co",
        .bang => "nt",
        .plus => "pl",
        .minus => "mi",
        .star => "ml",
        .slash => "dv",
        .percent => "rm",
        .amp => "an",
        .pipe => "or",
        .caret => "eo",
        .equal => "aS",
        .plus_equal => "pL",
        .minus_equal => "mI",
        .star_equal => "mL",
        .slash_equal => "dV",
        .percent_equal => "rM",
        .amp_equal => "aN",
        .pipe_equal => "oR",
        .caret_equal => "eO",
        .less_less => "ls",
        .greater_greater => "rs",
        .less_less_equal => "lS",
        .greater_greater_equal => "rS",
        .equal_equal => "eq",
        .bang_equal => "ne",
        .less => "lt",
        .greater => "gt",
        .less_equal => "le",
        .greater_equal => "ge",
        .spaceship => "ss",
        .amp_amp => "aa",
        .pipe_pipe => "oo",
        .plus_plus => "pp",
        .minus_minus => "mm",
        .comma => "cm",
        .arrow_star => "pm",
        .dot_star => "ds",
        .arrow => "pt",
        .l_paren => "cl",
        .l_square => "ix",
        .question => "qu",
        else => null,
    };
}

// ---- tests ----

const testkit = @import("testkit.sig");

const Bench = struct {
    a: base.Arena,
    symbols: base.Symbols,
    log: base.Log,
    u: Unit,

    fn setup(b: *Bench) !void {
        b.a = .{ .mem = &testkit.memory };
        b.u = try unit.forTest(&b.a, &b.symbols, &b.log, .{});
    }
    fn name(b: *Bench, s: []const u8) !base.Sym {
        return b.symbols.intern(s);
    }
    fn func(b: *Bench, s: u32, n: []const u8, result: Type, params: []const Type, f: types.Types.Func) !u32 {
        return b.u.newFunction(.{ .kind = .function, .name = try b.name(n), .scope = s, .ty = try b.u.types.func(result, params, f) }, .{});
    }
    fn class(b: *Bench, s: u32, n: []const u8) !u32 {
        return b.u.newClass(s, try b.name(n), .class, 0);
    }
    /// A template named `n`; instances are made with `instanceOf`.
    fn template(b: *Bench, s: u32, n: []const u8) !u32 {
        const x = try b.u.templates.add(.{ .decl = b.u.decls.len });
        return b.u.declare(.{ .kind = .template, .name = try b.name(n), .scope = s, .x = x });
    }
    fn instanceOf(b: *Bench, t: u32, args: []const types.Arg) !u32 {
        const d = try b.u.newClass(b.u.decl(t).scope, b.u.decl(t).name, .class, 0);
        b.u.decl(d).from = t;
        b.u.decl(d).args = try b.u.types.list(args);
        return d;
    }
    fn expect(b: *Bench, want: []const u8, d: u32, v: Variant) !void {
        var buf: [512]u8 = undefined;
        var m: Mangler = .init(&b.u, &buf);
        try std.testing.expectEqualStrings(want, try m.symbol(d, v));
    }
    fn expectType(b: *Bench, want: []const u8, t: Type) !void {
        var buf: [512]u8 = undefined;
        var m: Mangler = .init(&b.u, &buf);
        try m.typeName(t);
        try std.testing.expectEqualStrings(want, buf[0..m.len]);
    }
};

const int: Type = .basic(.int);
const char: Type = .basic(.char);
const @"void": Type = .basic(.void);

fn typeArg(t: Type) types.Arg {
    return .{ .kind = .type, .ty = t };
}

test "functions and variables" {
    var b: Bench = undefined;
    try b.setup();
    const g = Unit.global;
    const t = &b.u.types;
    const char_ptr = try t.pointer(try t.withCv(char, true, false));
    try b.expect("_Z1fv", try b.func(g, "f", @"void", &.{}, .{}), .plain);
    try b.expect("_Z1fiz", try b.func(g, "f", int, &.{int}, .{ .variadic = true }), .plain);
    try b.expect("_Z1gPKcS0_S0_", try b.func(g, "g", @"void", &.{ char_ptr, char_ptr, char_ptr }, .{}), .plain);
    try b.expect("main", try b.func(g, "main", int, &.{}, .{}), .plain);
    const c_func = try b.func(g, "puts", int, &.{char_ptr}, .{});
    b.u.decl(c_func).flags.c_linkage = true;
    try b.expect("puts", c_func, .plain);
    const hidden = try b.func(g, "h", @"void", &.{}, .{});
    b.u.decl(hidden).flags.static = true;
    try b.expect("_ZL1hv", hidden, .plain);

    const ns = b.u.decl(try b.u.newNamespace(g, try b.name("ns"), false, 0)).inner;
    try b.expect("_ZN2ns1fEi", try b.func(ns, "f", @"void", &.{int}, .{}), .plain);
    const v = try b.u.declare(.{ .kind = .variable, .name = try b.name("v"), .scope = ns, .ty = int });
    try b.expect("_ZN2ns1vE", v, .plain);
    try b.expect("w", try b.u.declare(.{ .kind = .variable, .name = try b.name("w"), .scope = g, .ty = int }), .plain);
    const anon = b.u.decl(try b.u.newNamespace(ns, none, false, 0)).inner;
    try b.expect("_ZN2ns12_GLOBAL__N_11fEv", try b.func(anon, "f", @"void", &.{}, .{}), .plain);
    const tagged = try b.func(ns, "t", @"void", &.{}, .{});
    b.u.decl(tagged).abi_tag = try b.name("a,b");
    try b.expect("_ZN2ns1tB1aB1bEv", tagged, .plain);
}

test "members" {
    var b: Bench = undefined;
    try b.setup();
    const t = &b.u.types;
    const ns = b.u.decl(try b.u.newNamespace(Unit.global, try b.name("ns"), false, 0)).inner;
    const c = try b.class(ns, "Foo");
    const cs = b.u.decl(c).inner;
    const ty = b.u.decl(c).ty;
    const ref = try t.lref(try t.withCv(ty, true, false));
    // void ns::Foo::f(ns::Foo const&) const
    try b.expect("_ZNK2ns3Foo1fERKS0_", try b.func(cs, "f", @"void", &.{ref}, .{ .cv = 1 }), .plain);
    try b.expect("_ZNO2ns3Foo1fEv", try b.func(cs, "f", @"void", &.{}, .{ .ref = .r }), .plain);
    const ctor = try b.func(cs, "Foo", @"void", &.{int}, .{});
    b.u.funcOf(ctor).role = .constructor;
    try b.expect("_ZN2ns3FooC1Ei", ctor, .complete);
    try b.expect("_ZN2ns3FooC2Ei", ctor, .base);
    const dtor = try b.func(cs, "~Foo", @"void", &.{}, .{});
    b.u.funcOf(dtor).role = .destructor;
    try b.expect("_ZN2ns3FooD0Ev", dtor, .deleting);
    const plus = try b.func(cs, "operator+", ty, &.{ty}, .{});
    b.u.funcOf(plus).role = .operator;
    b.u.funcOf(plus).op = .plus;
    try b.expect("_ZN2ns3FooplES0_", plus, .plain);
    const pos = try b.func(cs, "operator+", ty, &.{}, .{ .cv = 1 });
    b.u.funcOf(pos).role = .operator;
    b.u.funcOf(pos).op = .plus;
    try b.expect("_ZNK2ns3FoopsEv", pos, .plain);
    const conv = try b.func(cs, "operator bool", .basic(.bool), &.{}, .{ .cv = 1 });
    b.u.funcOf(conv).role = .conversion;
    try b.expect("_ZNK2ns3FoocvbEv", conv, .plain);

    var buf: [128]u8 = undefined;
    var m: Mangler = .init(&b.u, &buf);
    try std.testing.expectEqualStrings("_ZTVN2ns3FooE", try m.ofType(.vtable, ty));
    m = .init(&b.u, &buf);
    try std.testing.expectEqualStrings("_ZThn16_N2ns3FooD1Ev", try m.thunk(dtor, .complete, .{ .fixed = -16 }, null));
    m = .init(&b.u, &buf);
    try std.testing.expectEqualStrings("_ZTv0_n24_N2ns3FooD0Ev", try m.thunk(dtor, .deleting, .{ .vcall = -24 }, null));

    // A pointer to a constant member function, and to a member.
    const mf = try t.memberPointer(ty, try t.func(@"void", &.{int}, .{ .cv = 1 }));
    try b.expectType("MN2ns3FooEKFviE", mf);
    try b.expectType("MN2ns3FooEi", try t.memberPointer(ty, int));
}

test "types" {
    var b: Bench = undefined;
    try b.setup();
    const t = &b.u.types;
    try b.expectType("PFivE", try t.pointer(try t.func(int, &.{}, .{})));
    try b.expectType("PDoFvPFviES0_E", try t.pointer(try t.func(@"void", &.{ try t.pointer(try t.func(@"void", &.{int}, .{})), try t.pointer(try t.func(@"void", &.{int}, .{})) }, .{ .noexcept = true })));
    try b.expectType("A3_A4_i", try t.array(try t.array(int, 4), 3));
    try b.expectType("RA5_Kc", try t.lref(try t.withCv(try t.array(char, 5), true, false)));
    try b.expectType("Dv4_f", try t.vector(.basic(.float), 4, false));
    try b.expectType("16__simd128_int8_t", try t.neonVector(.basic(.schar), 16, .vector));
    b.u.target.arch = .aarch64;
    try b.expectType("11__Int8x16_t", try t.neonVector(.basic(.schar), 16, .vector));
    try b.expectType("PFv12__Poly16x4_tS_E", try t.pointer(try t.func(@"void", &.{ try t.neonVector(.basic(.ushort), 4, .polynomial), try t.neonVector(.basic(.ushort), 4, .polynomial) }, .{})));
    try b.expectType("Dh", .basic(.fp16));
    const sve = try t.special(.{ .family = .sve, .element = .float32 });
    const pred = try t.special(.{ .family = .sve, .element = .bool });
    try b.expectType("PFu13__SVFloat32_tS_u10__SVBool_tS0_E", try t.pointer(try t.func(sve, &.{ sve, pred, pred }, .{})));
    try b.expectType("9__SVE_VLSIu12__SVUint16_tLj256EE", try t.neonVector(.basic(.ushort), 16, .scalable));
    try b.expectType("9__SVE_VLSIu10__SVBool_tLj256EE", try t.neonVector(.basic(.uchar), 4, .predicate));
    try b.expectType("10svint8x2_t", try t.special(.{ .family = .sve, .element = .int8, .count = 2 }));
    const rvv = try t.special(.{ .family = .rvv, .element = .int8, .group = -3 });
    try b.expectType("PFu15__rvv_int8mf8_tu15__rvv_int8mf8_tE", try t.pointer(try t.func(rvv, &.{rvv}, .{})));
    try b.expectType("u13__vector_pair", try t.special(.{ .family = .power, .element = .uint8, .count = 2 }));
    b.u.target.arch = .x86_64;
    try b.expectType("DB7_", try t.bitInt(7, false));
    try b.expectType("PVKi", try t.pointer(try t.withCv(int, true, true)));
}

test "templates" {
    var b: Bench = undefined;
    try b.setup();
    const g = Unit.global;
    const t = &b.u.types;
    const ns = b.u.decl(try b.u.newNamespace(g, try b.name("ns"), false, 0)).inner;
    // ns::vec<int>, ns::vec<ns::vec<int>>
    const vec = try b.template(ns, "vec");
    const vi = try b.instanceOf(vec, &.{typeArg(int)});
    const vvi = try b.instanceOf(vec, &.{typeArg(b.u.decl(vi).ty)});
    try b.expect("_Z1fN2ns3vecIiEE", try b.func(g, "f", @"void", &.{b.u.decl(vi).ty}, .{}), .plain);
    try b.expect("_Z1fN2ns3vecINS0_IiEEEES1_", try b.func(g, "f", @"void", &.{ b.u.decl(vvi).ty, b.u.decl(vi).ty }, .{}), .plain);
    try b.expect("_ZN2ns3vecIiE4pushEi", try b.func(b.u.decl(vi).inner, "push", @"void", &.{int}, .{}), .plain);
    // Constants.
    const arr = try b.template(g, "arr");
    const ai = try b.instanceOf(arr, &.{ typeArg(int), .{ .kind = .value, .ty = .basic(.ulong), .lo = 8 } });
    try b.expectType("3arrIiLm8EE", b.u.decl(ai).ty);
    const an = try b.instanceOf(arr, &.{ .{ .kind = .value, .ty = int, .lo = @bitCast(@as(i64, -3)), .hi = ~@as(u64, 0) }, .{ .kind = .value, .ty = .basic(.bool), .lo = 1 } });
    try b.expectType("3arrILin3ELb1EE", b.u.decl(an).ty);

    // template <class T> T max(T, T*), instance for int.
    const max = try b.template(g, "max");
    const tp = try t.param(0, 0, false);
    const pattern = try b.func(g, "max", tp, &.{ tp, try t.pointer(tp) }, .{});
    b.u.templateOf(max).pattern = pattern;
    const inst = try b.func(g, "max", int, &.{ int, try t.pointer(int) }, .{});
    b.u.decl(inst).from = max;
    b.u.decl(inst).args = try t.list(&.{typeArg(int)});
    try b.expect("_Z3maxIiET_S0_PS0_", inst, .plain);
    // template <class... Ts> void all(Ts&&...), instance for <int, char>.
    const all = try b.template(g, "all");
    const pack = try t.param(0, 0, true);
    b.u.templateOf(all).pattern = try b.func(g, "all", @"void", &.{try t.expansion(try t.rref(pack))}, .{});
    const all_i = try b.func(g, "all", @"void", &.{ try t.rref(int), try t.rref(char) }, .{});
    b.u.decl(all_i).from = all;
    b.u.decl(all_i).args = try t.list(&.{.{ .kind = .pack, .x = try t.list(&.{ typeArg(int), typeArg(char) }) }});
    try b.expect("_Z3allIJicEEvDpOT_", all_i, .plain);
    // typename T::type
    try b.expectType("NT_4typeE", try t.memberOf(tp, try b.name("type"), none));
}

test "std" {
    var b: Bench = undefined;
    try b.setup();
    const g = Unit.global;
    _ = try b.u.newNamespace(g, b.u.known.std, false, 0);
    const s = b.u.std_scope;
    const traits = try b.instanceOf(try b.template(s, "char_traits"), &.{typeArg(char)});
    const alloc_t = try b.template(s, "allocator");
    const alloc = try b.instanceOf(alloc_t, &.{typeArg(char)});
    const str_t = try b.template(s, "basic_string");
    const str = try b.instanceOf(str_t, &.{ typeArg(char), typeArg(b.u.decl(traits).ty), typeArg(b.u.decl(alloc).ty) });
    try b.expect("_Z1fSs", try b.func(g, "f", @"void", &.{b.u.decl(str).ty}, .{}), .plain);
    try b.expect("_ZNSs4sizeEv", try b.func(b.u.decl(str).inner, "size", @"void", &.{}, .{}), .plain);
    try b.expectType("SaIcE", b.u.decl(alloc).ty);
    try b.expectType("St11char_traitsIcE", b.u.decl(traits).ty);
    try b.expect("_ZSt4movev", try b.func(s, "move", @"void", &.{}, .{}), .plain);
    // libc++ has its names in std::__1.
    const one = b.u.decl(try b.u.newNamespace(s, try b.name("__1"), true, 0)).inner;
    const a1 = try b.instanceOf(try b.template(one, "allocator"), &.{typeArg(char)});
    try b.expect("_Z1gNSt3__19allocatorIcEES1_", try b.func(g, "g", @"void", &.{ b.u.decl(a1).ty, b.u.decl(a1).ty }, .{}), .plain);
}

test "local names" {
    var b: Bench = undefined;
    try b.setup();
    const f = try b.func(Unit.global, "f", @"void", &.{int}, .{});
    const fs = try b.u.newScope(.function, Unit.global, f);
    b.u.decl(f).inner = fs;
    const block = try b.u.newScope(.block, fs, none);
    const x = try b.u.declare(.{ .kind = .variable, .name = try b.name("x"), .scope = block, .ty = int, .flags = .{ .static = true } });
    try b.expect("_ZZ1fiE1x", x, .plain);
    b.u.decl(x).b = 1;
    try b.expect("_ZZ1fiE1x_0", x, .plain);
    var buf: [128]u8 = undefined;
    var m: Mangler = .init(&b.u, &buf);
    try std.testing.expectEqualStrings("_ZGVZ1fiE1x_0", try m.ofVariable(.guard, x));
    // The second lambda in f, with an int parameter.
    const l = try b.u.newClass(block, none, .class, 0);
    b.u.classOf(l).lambda = true;
    b.u.classOf(l).number = 1;
    const call = try b.func(b.u.decl(l).inner, "operator()", @"void", &.{int}, .{ .cv = 1 });
    b.u.funcOf(call).role = .operator;
    b.u.funcOf(call).op = .l_paren;
    b.u.classOf(l).call = call;
    try b.expect("_ZZ1fiENKUliE0_clEi", call, .plain);
}
