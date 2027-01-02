//! @zpm/cxx: types, each once: two types are the same exactly when their `Type` values are equal.
//!
//! `Type` is an index with const, volatile and restrict beside it. Aliases leave no trace. In
//! templates that are not instantiated there are dependent types too; the mangler and deduction
//! need them, everything else refuses them.
//!
//!   kind          a               b              more
//!   pointer       pointee
//!   lref rref     referent
//!   member_ptr    pointee         class
//!   array         element         length         hi: upper half of the length; flags unknown, by_expr (b: node),
//!                                                both (b: the variable with the length, vla.sig)
//!   func          result          parameters     flags; hi: node of a dependent noexcept, or none
//!   record enum_  -               declaration
//!   vector        element         count          flag unsigned: one of `ext_vector_type`; by_expr (b: node); hi: `Neon`
//!   complex       element
//!   atomic        value
//!   bitint        -               bits           flag unsigned; by_expr (b: node)
//!   special       -               a `Special`    a type of the processor: special.sig
//!   param         -               depth << 16 | index    flag pack
//!   template_id   -               template       hi: arguments
//!   member_of     qualifier       name           hi: arguments or none
//!   decltype_     -               node
//!   trait         -               arguments      hi: features.Trait
//!   expansion     pattern

const std = @import("std");
const base = @import("base.sig");
const Target = @import("target.sig").Target;
const Special = @import("special.sig").Special;

const none = base.none;
const Error = base.Error;

pub const Kind = enum(u8) {
    void,
    bool,
    char,
    schar,
    uchar,
    wchar,
    char8,
    char16,
    char32,
    short,
    ushort,
    int,
    uint,
    long,
    ulong,
    llong,
    ullong,
    int128,
    uint128,
    /// `__bf16`: only moved around, no number.
    bf16,
    /// `__fp16`: a number in memory, a float in arithmetic.
    fp16,
    float16,
    float,
    double,
    ldouble,
    float128,
    nullptr,
    /// What the compiler has yet to find out: `auto`, `decltype(auto)`.
    auto,
    decltype_auto,
    /// Of an expression that depends on a template parameter.
    dependent,
    /// Of an expression: the name of overloaded functions; `{...}`; `x.f` of a member function.
    overloaded,
    braced,
    bound_member,

    pointer,
    lref,
    rref,
    member_ptr,
    array,
    func,
    record,
    enum_,
    vector,
    complex,
    atomic,
    /// A pointer of Visual C++ of the other width, `T *__ptr32` with 64 bits and `T *__ptr64` with 32:
    /// it is only kept, `a` is the pointer that it is when it is read. Widening one repeats its
    /// highest bit, or not (`__uptr`: `unsigned`).
    other_pointer,
    bitint,
    special,

    param,
    template_id,
    member_of,
    decltype_,
    trait,
    expansion,

    pub const first_compound: Kind = .pointer;
};

/// Who keeps the object that a pointer of Objective-C points to, where the compiler counts (ARC).
pub const Own = enum(u2) { strong, weak, autoreleasing, unsafe };

/// What an object is a multiple of in memory when a typedef says that it is less than its type wants:
/// `typedef unsigned u32u __attribute__((aligned(1)))`. Only where the processor cares (decl.sig). It
/// goes with the type through pointers, arrays, `typeof` and `auto`, and makes no other type:
/// `Types.same` compares without it, and names, parameters and template arguments are `Types.plain`.
pub const Loose = enum(u2) {
    none,
    one,
    two,
    four,

    /// 0: as the type wants.
    pub fn bytes(x: Loose) u32 {
        return switch (x) {
            .none => 0,
            .one => 1,
            .two => 2,
            .four => 4,
        };
    }
    /// Of an alignment below 8.
    pub fn of(n: u32) Loose {
        return if (n >= 4) .four else if (n >= 2) .two else .one;
    }
    fn isBelow(x: Loose, y: Loose) bool {
        return x != .none and (y == .none or x.bytes() < y.bytes());
    }
    pub fn least(x: Loose, y: Loose) Loose {
        return if (x.isBelow(y)) x else y;
    }
};

pub const Type = packed struct(u32) {
    is_restrict: bool = false,
    is_volatile: bool = false,
    is_const: bool = false,
    /// Of variables that hold objects; values have none.
    own: Own = .strong,
    /// Of places too.
    loose: Loose = .none,
    id: u25,

    pub fn basic(k: Kind) Type {
        return .{ .id = @backingInt(k) };
    }
    /// Without its own const and volatile.
    pub fn bare(t: Type) Type {
        return .{ .id = t.id };
    }
    /// As its type wants it in memory.
    pub fn tight(t: Type) Type {
        var r = t;
        r.loose = .none;
        return r;
    }
    pub fn hasCv(t: Type) bool {
        return t.is_const or t.is_volatile;
    }
    pub fn sameBare(t: Type, u: Type) bool {
        return t.id == u.id;
    }
    /// Has every qualifier of `u`.
    pub fn covers(t: Type, u: Type) bool {
        return (t.is_const or !u.is_const) and (t.is_volatile or !u.is_volatile) and (t.is_restrict or !u.is_restrict);
    }
    pub fn raw(t: Type) u32 {
        return @bitCast(t);
    }
    pub fn of(x: u32) Type {
        return @bitCast(x);
    }
};

/// Kept at a place that has no type.
pub const no_type: Type = .{ .id = std.math.maxInt(u25) };

pub const Flags = packed struct(u8) {
    unknown: bool = false,
    by_expr: bool = false,
    variadic: bool = false,
    noexcept: bool = false,
    unsigned: bool = false,
    pack: bool = false,
    ref: Ref = .none,

    pub const Ref = enum(u2) { none, l, r };
};

/// How a function is called where processors have more than one way: 32-bit x86, and
/// `__vectorcall` with 64 bits. `usual` is what a function has without a word for it: `__cdecl`,
/// or on Windows `__thiscall` for member functions without `...`.
///
/// Those behind `vectorcall` are attributes: the way of Windows on x86-64 elsewhere and the other
/// way round, the first arguments in eax, edx and ecx on 32-bit x86, floats in general registers on ARM,
/// more registers that keep their values on ARM64.
pub const Convention = enum(u8) {
    usual,
    cdecl,
    stdcall,
    fastcall,
    thiscall,
    vectorcall,
    ms_abi,
    sysv_abi,
    regparm1,
    regparm2,
    regparm3,
    aapcs,
    /// ARM64: the function keeps more registers than others. For its caller it is like any other.
    vector_pcs,
    sve_pcs,

    /// The whole function is made for another ABI, not only its calls.
    pub fn isForeign(c: Convention) bool {
        return c == .ms_abi or c == .sysv_abi or c == .aapcs;
    }
};

pub const Node = struct {
    kind: Kind,
    flags: Flags = .{},
    /// Of member functions.
    cv: u8 = 0,
    /// Of functions.
    convention: Convention = .usual,
    /// Depends on a template parameter; names a pack that is not expanded yet.
    dependent: bool = false,
    open_pack: bool = false,
    a: Type = no_type,
    b: u32 = 0,
    hi: u32 = 0,
};

/// One template argument.
pub const Arg = struct {
    kind: enum(u8) {
        type,
        /// A constant: `lo` and `hi` are its bits, `ty` its type. As it is written, `x` can be the
        /// variable that has the value: a parameter that is a reference takes that.
        value,
        /// The address of declaration `x` (or the reference to it), `lo` bytes further.
        address,
        /// A template: `x`.
        template,
        /// Several arguments: the list `x`.
        pack,
        /// An expression that depends on parameters: the node `x`. Or, with `pending` in `lo`, one that
        /// needs the type of the parameter to mean something: functions with one name, an object.
        expr,
    },
    ty: Type = no_type,
    x: u32 = none,
    lo: u64 = 0,
    hi: u64 = 0,

    pub const pending: u64 = 2;
};

/// A list of template arguments, each list once: equal lists have equal numbers. 0 is the empty one.
pub const Args = u32;

const ArgList = struct { first: u32, len: u32, hash: u32 };

pub const Caps = struct {
    types: u32 = 400_000,
    params: u32 = 800_000,
    args: u32 = 800_000,
    lists: u32 = 400_000,
};

fn mix(h: u32, x: u32) u32 {
    const y = (h ^ x) *% 0x9e3779b1;
    return y ^ (y >> 15);
}

pub const Types = struct {
    target: Target,
    nodes: base.List(Node),
    table: []u32,
    /// Parameters of functions: the count, then the types.
    params: base.List(u32),
    args: base.List(Arg),
    lists: base.List(ArgList),
    list_table: []u32,
    /// Some type is `loose`.
    has_loose: bool = false,

    fn tableFor(a: *base.Arena, n: u32) Error![]u32 {
        var size: u32 = 1024;
        while (size < @as(u64, n) * 2) size *= 2;
        return a.fill(u32, size, none);
    }

    pub fn init(a: *base.Arena, target: Target, caps: Caps) Error!Types {
        var t: Types = .{
            .target = target,
            .nodes = try .init(a, caps.types),
            .table = try tableFor(a, caps.types),
            .params = try .init(a, caps.params),
            .args = try .init(a, caps.args),
            .lists = try .init(a, caps.lists),
            .list_table = try tableFor(a, caps.lists + caps.types),
        };
        for (std.enums.values(Kind)) |k| {
            if (@backingInt(k) >= @backingInt(Kind.first_compound)) break;
            _ = try t.nodes.add(.{ .kind = k, .dependent = k == .dependent });
        }
        _ = try t.lists.add(.{ .first = 0, .len = 0, .hash = 0 });
        return t;
    }

    pub fn node(s: *const Types, t: Type) *const Node {
        return s.nodes.at(t.id);
    }
    pub fn kind(s: *const Types, t: Type) Kind {
        return if (t == no_type) .void else s.node(t).kind;
    }

    fn intern(s: *Types, n: Node) Error!Type {
        const flags: u8 = @bitCast(n.flags);
        var h: u32 = @as(u32, @backingInt(n.kind)) | (@as(u32, flags) << 8) | (@as(u32, n.cv) << 16) | (@as(u32, @backingInt(n.convention)) << 24);
        h = mix(mix(mix(mix(7, h), n.a.raw()), n.b), n.hi);
        const mask: u32 = @intCast(s.table.len - 1);
        var i = h & mask;
        while (s.table[i] != none) : (i = (i + 1) & mask) {
            const m = s.nodes.at(s.table[i]);
            if (m.kind == n.kind and @as(u8, @bitCast(m.flags)) == flags and m.cv == n.cv and m.convention == n.convention and m.a == n.a and m.b == n.b and m.hi == n.hi) {
                return .{ .id = @intCast(s.table[i]) };
            }
        }
        const id = try s.nodes.add(n);
        s.table[i] = id;
        return .{ .id = @intCast(id) };
    }

    // ---- making types ----

    fn wrap(s: *Types, k: Kind, of: Type) Error!Type {
        const n = s.node(of);
        return s.intern(.{ .kind = k, .a = of, .dependent = n.dependent, .open_pack = n.open_pack and k != .expansion });
    }

    pub fn pointer(s: *Types, to: Type) Error!Type {
        return s.wrap(.pointer, to);
    }
    /// `T&`, with references collapsed.
    pub fn lref(s: *Types, to: Type) Error!Type {
        return switch (s.kind(to)) {
            .lref => to.bare(),
            .rref => s.wrap(.lref, s.node(to).a),
            else => s.wrap(.lref, to),
        };
    }
    pub fn rref(s: *Types, to: Type) Error!Type {
        return switch (s.kind(to)) {
            .lref, .rref => to.bare(),
            else => s.wrap(.rref, to),
        };
    }
    pub fn complex(s: *Types, of: Type) Error!Type {
        return s.wrap(.complex, of.bare());
    }
    pub fn atomic(s: *Types, of: Type) Error!Type {
        return s.wrap(.atomic, of.bare());
    }
    pub fn otherPointer(s: *Types, of: Type, unsigned: bool) Error!Type {
        const n = s.node(of);
        return s.intern(.{ .kind = .other_pointer, .a = of.bare(), .flags = .{ .unsigned = unsigned }, .dependent = n.dependent, .open_pack = n.open_pack });
    }
    /// The type of what is read from a scalar object, and of what is written to it.
    pub fn valueOf(s: *const Types, t: Type) Type {
        const x = s.unatomic(t);
        return if (s.kind(x) == .other_pointer) s.node(x).a else x;
    }
    /// What an `_Atomic(T)` holds; other types are themselves.
    pub fn unatomic(s: *const Types, t: Type) Type {
        return if (s.kind(t) == .atomic) s.node(t).a else t;
    }
    pub fn expansion(s: *Types, pattern: Type) Error!Type {
        return s.wrap(.expansion, pattern);
    }
    pub fn memberPointer(s: *Types, class: Type, to: Type) Error!Type {
        const c = s.node(class);
        const n = s.node(to);
        return s.intern(.{ .kind = .member_ptr, .a = to, .b = class.bare().raw(), .dependent = c.dependent or n.dependent, .open_pack = c.open_pack or n.open_pack });
    }
    /// The class of a pointer to member.
    pub fn memberClass(s: *const Types, t: Type) Type {
        return .of(s.node(t).b);
    }
    pub fn array(s: *Types, of: Type, len: u64) Error!Type {
        const n = s.node(of);
        return s.intern(.{ .kind = .array, .a = of, .b = @truncate(len), .hi = @intCast(len >> 32), .dependent = n.dependent, .open_pack = n.open_pack });
    }
    pub fn arrayUnknown(s: *Types, of: Type) Error!Type {
        const n = s.node(of);
        return s.intern(.{ .kind = .array, .flags = .{ .unknown = true }, .a = of, .dependent = n.dependent, .open_pack = n.open_pack });
    }
    pub fn arrayByExpr(s: *Types, of: Type, expr: u32, open_pack: bool) Error!Type {
        return s.intern(.{ .kind = .array, .flags = .{ .by_expr = true }, .a = of, .b = expr, .dependent = true, .open_pack = open_pack or s.node(of).open_pack });
    }
    /// Of C: the variable `decl` has the length.
    pub fn arrayVariable(s: *Types, of: Type, decl: u32) Error!Type {
        return s.intern(.{ .kind = .array, .flags = .{ .unknown = true, .by_expr = true }, .a = of, .b = decl });
    }
    /// An array with such a length, its own or that of its elements.
    pub fn isVariable(s: *const Types, t: Type) bool {
        var x = t;
        while (s.kind(x) == .array) : (x = s.node(x).a) if (s.node(x).flags.unknown and s.node(x).flags.by_expr) return true;
        return false;
    }
    /// The type has such an array in it.
    pub fn isModified(s: *const Types, t: Type) bool {
        var x = t;
        while (true) : (x = s.node(x).a) switch (s.kind(x)) {
            .array => if (s.node(x).flags.unknown and s.node(x).flags.by_expr) return true,
            .pointer, .func, .atomic => {},
            else => return false,
        };
    }
    /// The type without the variables: `int (*)[]` for `int (*)[n]`. As the type of a parameter it says
    /// the same to everybody.
    fn withoutVariables(s: *Types, t: Type) Error!Type {
        if (!s.isModified(t)) return t;
        var n = s.node(t).*;
        n.a = try s.withoutVariables(n.a);
        if (n.kind == .array and n.flags.by_expr) {
            n.flags.by_expr = false;
            n.b = 0;
        }
        var r = t;
        r.id = (try s.intern(n)).id;
        return r;
    }
    pub fn arrayLen(s: *const Types, t: Type) u64 {
        const n = s.node(t);
        return n.b | (@as(u64, n.hi) << 32);
    }
    /// `ext`: made by `ext_vector_type`, which converts more.
    pub fn vector(s: *Types, of: Type, count: u32, ext: bool) Error!Type {
        const n = s.node(of);
        return s.intern(.{ .kind = .vector, .flags = .{ .unsigned = ext }, .a = of.bare(), .b = count, .dependent = n.dependent, .open_pack = n.open_pack });
    }
    /// What `hi` of a vector says: made by `neon_vector_type` or `neon_polyvector_type`, which are
    /// other types than those of GCC with the same elements, and have other names.
    /// `scalable`, `predicate`: a type of SVE that `arm_sve_vector_bits` gave a size (sve.sig).
    pub const Neon = enum(u32) { none, vector, polynomial, scalable, predicate };
    pub fn neonVector(s: *Types, of: Type, count: u32, kind_: Neon) Error!Type {
        return s.intern(.{ .kind = .vector, .a = of.bare(), .b = count, .hi = @backingInt(kind_) });
    }
    pub fn neonOf(s: *const Types, t: Type) Neon {
        return @fromBackingInt(s.node(t).hi);
    }
    /// An ext vector whose count depends on a template parameter.
    pub fn vectorByExpr(s: *Types, of: Type, expr: u32, open_pack: bool, ext: bool) Error!Type {
        return s.intern(.{ .kind = .vector, .flags = .{ .unsigned = ext, .by_expr = true }, .a = of.bare(), .b = expr, .dependent = true, .open_pack = open_pack or s.node(of).open_pack });
    }
    pub fn isExt(s: *const Types, t: Type) bool {
        return s.kind(t) == .vector and s.node(t).flags.unsigned;
    }
    pub fn bitInt(s: *Types, bits: u32, unsigned: bool) Error!Type {
        return s.intern(.{ .kind = .bitint, .flags = .{ .unsigned = unsigned }, .b = bits });
    }
    /// A _BitInt whose width depends on a template parameter.
    pub fn bitIntByExpr(s: *Types, expr: u32, unsigned: bool, open_pack: bool) Error!Type {
        return s.intern(.{ .kind = .bitint, .flags = .{ .unsigned = unsigned, .by_expr = true }, .b = expr, .dependent = true, .open_pack = open_pack });
    }
    pub fn special(s: *Types, x: Special) Error!Type {
        return s.intern(.{ .kind = .special, .b = x.raw() });
    }
    pub fn record(s: *Types, decl: u32) Error!Type {
        return s.intern(.{ .kind = .record, .b = decl });
    }
    pub fn enumeration(s: *Types, decl: u32) Error!Type {
        return s.intern(.{ .kind = .enum_, .b = decl });
    }
    /// The declaration of a class or enumeration.
    pub fn declOf(s: *const Types, t: Type) ?u32 {
        return switch (s.kind(t)) {
            .record, .enum_ => s.node(t).b,
            else => null,
        };
    }

    /// `auto` for the class template `template` without its arguments: guides.sig finds them.
    pub fn classOf(s: *Types, template: u32) Error!Type {
        return s.intern(.{ .kind = .auto, .b = template, .hi = 1 });
    }
    /// The template of such a type.
    pub fn classToFind(s: *const Types, t: Type) ?u32 {
        if (t == no_type) return null;
        const n = s.node(t);
        return if (n.kind == .auto and n.hi == 1) n.b else null;
    }

    pub const Func = struct {
        variadic: bool = false,
        noexcept: bool = false,
        /// 1: const, 2: volatile, of the object.
        cv: u8 = 0,
        ref: Flags.Ref = .none,
        noexcept_expr: u32 = none,
        convention: Convention = .usual,
        /// `int f();` of C: nobody said what the parameters are (old_c.sig). `flags.unknown` in the node.
        unsaid: bool = false,
    };

    /// The parameters' own const and volatile are no part of the type.
    pub fn func(s: *Types, result: Type, params: []const Type, f: Func) Error!Type {
        const gives = result.tight();
        var dependent = s.node(result).dependent or f.noexcept_expr != none;
        var open = s.node(result).open_pack;
        const at = s.params.len;
        _ = try s.params.add(@intCast(params.len));
        for (params) |param_| {
            const p = try s.plain(try s.withoutVariables(param_));
            const n = s.node(p);
            dependent = dependent or n.dependent;
            open = open or n.open_pack;
            _ = try s.params.add(p.bare().raw());
        }
        // The parameter lists are shared too.
        const words = s.params.from(at);
        const known = s.findParams(words);
        if (known != at) s.params.len = at;
        return s.intern(.{
            .kind = .func,
            .flags = .{ .unknown = f.unsaid, .variadic = f.variadic, .noexcept = f.noexcept, .ref = f.ref },
            .cv = f.cv,
            .convention = f.convention,
            .a = gives,
            .b = known,
            .hi = f.noexcept_expr,
            .dependent = dependent,
            .open_pack = open,
        });
    }

    /// Where an equal parameter list is; this one, at the end of `params`, if it is new.
    fn findParams(s: *Types, words: []const u32) u32 {
        var h: u32 = 99;
        for (words) |w| h = mix(h, w);
        const mask: u32 = @intCast(s.list_table.len - 1);
        var i = h & mask;
        // Parameter lists are marked by the top bit in the table they share with argument lists.
        while (s.list_table[i] != none) : (i = (i + 1) & mask) {
            const x = s.list_table[i];
            if (x & 0x8000_0000 == 0) continue;
            const at = x & 0x7fff_ffff;
            const n = s.params.items[at];
            if (n + 1 == words.len and std.mem.eql(u32, s.params.items[at..][0 .. n + 1], words)) return at;
        }
        const at: u32 = @intCast((@intFromPtr(words.ptr) - @intFromPtr(s.params.items.ptr)) / @sizeOf(u32));
        s.list_table[i] = at | 0x8000_0000;
        return at;
    }

    pub fn params_of(s: *const Types, t: Type) []const Type {
        const at = s.node(t).b;
        const n = s.params.items[at];
        return @ptrCast(s.params.items[at + 1 ..][0..n]);
    }
    /// A function type's qualities, to make another like it.
    pub fn funcInfo(s: *const Types, t: Type) Func {
        const n = s.node(t);
        return .{ .variadic = n.flags.variadic, .noexcept = n.flags.noexcept, .cv = n.cv, .ref = n.flags.ref, .noexcept_expr = n.hi, .convention = n.convention, .unsaid = n.flags.unknown };
    }

    /// The function type `t`, or what the pointer or reference `t` leads to, called in the way `c`.
    /// Other types stay as they are. `member`: of a member function with an object.
    pub fn withConvention(s: *Types, t: Type, c: Convention, member: bool) Error!Type {
        switch (s.kind(t)) {
            .func => {
                var f = s.funcInfo(t);
                f.convention = s.conventionFor(c, member, f.variadic);
                return s.func(s.node(t).a, s.params_of(t), f);
            },
            .pointer, .lref, .rref, .member_ptr => |k| {
                var n = s.node(t).*;
                const to = try s.withConvention(n.a, c, k == .member_ptr);
                if (to == n.a) return t;
                n.a = to;
                var r = try s.intern(n);
                r.is_const = t.is_const;
                r.is_volatile = t.is_volatile;
                r.is_restrict = t.is_restrict;
                r.loose = t.loose;
                return r;
            },
            else => return t,
        }
    }
    /// `usual` where the word says what goes without saying, or where the processor ignores it.
    fn conventionFor(s: *const Types, c: Convention, member: bool, variadic: bool) Convention {
        const windows = s.target.os == .windows;
        switch (c) {
            .ms_abi => return if (s.target.arch == .x86_64 and !windows) c else .usual,
            .sysv_abi => return if (s.target.arch == .x86_64 and windows) c else .usual,
            .aapcs => return if (s.target.arch.isArm()) c else .usual,
            .vector_pcs, .sve_pcs => return if (s.target.arch == .aarch64) c else .usual,
            .regparm1, .regparm2, .regparm3 => return if (s.target.arch == .x86 and !variadic) c else .usual,
            else => {},
        }
        if (!s.target.hasConventions()) return if (c == .vectorcall and s.target.msvc() and !variadic) c else .usual;
        // The caller has to know how much it gave.
        if (variadic) return .usual;
        return if (c == s.usualConvention(member)) .usual else c;
    }
    fn usualConvention(s: *const Types, member: bool) Convention {
        return if (member and s.target.os == .windows) .thiscall else .cdecl;
    }
    /// How functions of type `t` are really called; never `usual`.
    pub fn conventionOf(s: *const Types, t: Type, member: bool) Convention {
        const n = s.node(t);
        if (n.convention != .usual) return n.convention;
        return if (s.target.hasConventions() and !n.flags.variadic) s.usualConvention(member) else .cdecl;
    }

    pub fn param(s: *Types, depth: u32, index: u32, pack: bool) Error!Type {
        return s.intern(.{ .kind = .param, .flags = .{ .pack = pack }, .b = (depth << 16) | index, .dependent = true, .open_pack = pack });
    }
    pub fn templateId(s: *Types, template: u32, args: Args) Error!Type {
        return s.intern(.{ .kind = .template_id, .b = template, .hi = args, .dependent = true, .open_pack = s.argsOpen(args) });
    }
    pub fn memberOf(s: *Types, qualifier: Type, name: base.Sym, args: Args) Error!Type {
        const open = s.node(qualifier).open_pack or (args != none and s.argsOpen(args));
        return s.intern(.{ .kind = .member_of, .a = qualifier, .b = name, .hi = args, .dependent = true, .open_pack = open });
    }
    pub fn decltypeOf(s: *Types, expr: u32, open_pack: bool) Error!Type {
        return s.intern(.{ .kind = .decltype_, .b = expr, .dependent = true, .open_pack = open_pack });
    }
    pub fn traitOf(s: *Types, trait: u8, args: Args) Error!Type {
        return s.intern(.{ .kind = .trait, .b = args, .hi = trait, .dependent = true, .open_pack = s.argsOpen(args) });
    }

    // ---- template arguments ----

    fn sameArg(x: Arg, y: Arg) bool {
        return x.kind == y.kind and x.ty == y.ty and x.x == y.x and x.lo == y.lo and x.hi == y.hi;
    }

    pub fn list(s: *Types, given: []const Arg) Error!Args {
        if (given.len == 0) return 0;
        const first = try s.args.addAll(given);
        const xs = s.args.items[first..][0..given.len];
        for (xs) |*x| x.ty = try s.plain(x.ty);
        var h: u32 = @intCast(xs.len);
        for (xs) |x| {
            h = mix(mix(h, @backingInt(x.kind)), x.ty.raw());
            h = mix(mix(h, x.x), @truncate(x.lo));
            h = mix(mix(h, @truncate(x.lo >> 32)), @truncate(x.hi));
        }
        const mask: u32 = @intCast(s.list_table.len - 1);
        var i = h & mask;
        next: while (s.list_table[i] != none) : (i = (i + 1) & mask) {
            if (s.list_table[i] & 0x8000_0000 != 0) continue;
            const e = s.lists.at(s.list_table[i]);
            if (e.hash != h or e.len != xs.len) continue;
            for (s.args.items[e.first..][0..e.len], xs) |x, y| if (!sameArg(x, y)) continue :next;
            s.args.len = first;
            return s.list_table[i];
        }
        const id = try s.lists.add(.{ .first = first, .len = @intCast(xs.len), .hash = h });
        s.list_table[i] = id;
        return id;
    }
    pub fn argsOf(s: *const Types, l: Args) []const Arg {
        const e = s.lists.at(l);
        return s.args.items[e.first..][0..e.len];
    }

    pub fn argsDependent(s: *const Types, l: Args) bool {
        for (s.argsOf(l)) |x| if (s.argDependent(x)) return true;
        return false;
    }
    pub fn argDependent(s: *const Types, x: Arg) bool {
        return switch (x.kind) {
            .type => s.node(x.ty).dependent,
            .expr => x.lo & Arg.pending == 0,
            .pack => s.argsDependent(x.x),
            else => false,
        };
    }
    pub fn argsOpen(s: *const Types, l: Args) bool {
        for (s.argsOf(l)) |x| switch (x.kind) {
            .type => if (s.node(x.ty).open_pack) return true,
            .pack => if (s.argsOpen(x.x)) return true,
            // Expressions say so with `lo`.
            .expr => if (x.lo & 1 != 0) return true,
            else => {},
        };
        return false;
    }

    // ---- asking ----

    pub fn isDependent(s: *const Types, t: Type) bool {
        return t != no_type and s.node(t).dependent;
    }
    pub fn isRef(s: *const Types, t: Type) bool {
        const k = s.kind(t);
        return k == .lref or k == .rref;
    }
    /// The type referred to, or the type itself.
    pub fn deref(s: *const Types, t: Type) Type {
        return if (s.isRef(t)) s.node(t).a else t;
    }
    /// `__float128`
    pub fn quad(s: *const Types) Kind {
        return if (s.target.quadIsLong()) .ldouble else .float128;
    }
    pub fn pointee(s: *const Types, t: Type) Type {
        return s.node(t).a;
    }
    pub fn isInteger(s: *const Types, t: Type) bool {
        const k = s.kind(t);
        return (@backingInt(k) >= @backingInt(Kind.bool) and @backingInt(k) <= @backingInt(Kind.uint128)) or k == .bitint;
    }
    pub fn isFloat(s: *const Types, t: Type) bool {
        const k = s.kind(t);
        return @backingInt(k) >= @backingInt(Kind.fp16) and @backingInt(k) <= @backingInt(Kind.float128);
    }
    pub fn isArithmetic(s: *const Types, t: Type) bool {
        return s.isInteger(t) or s.isFloat(t);
    }
    pub fn isScalar(s: *const Types, t: Type) bool {
        return s.isArithmetic(t) or switch (s.kind(t)) {
            .pointer, .other_pointer, .member_ptr, .enum_, .nullptr, .bf16 => true,
            else => false,
        };
    }
    /// Without classes: what can be copied as bytes.
    pub fn isPlain(s: *const Types, t: Type) bool {
        return s.isScalar(t) or switch (s.kind(t)) {
            .vector, .complex, .special => true,
            else => false,
        };
    }
    pub fn isFuncPointer(s: *const Types, t: Type) bool {
        return s.kind(t) == .pointer and s.kind(s.pointee(t)) == .func;
    }
    pub fn isSigned(s: *const Types, t: Type) bool {
        return switch (s.kind(t)) {
            .char => s.target.charSigned(),
            .wchar => s.target.wcharSigned(),
            .schar, .short, .int, .long, .llong, .int128, .fp16, .float16, .float, .double, .ldouble, .float128 => true,
            .bitint => !s.node(t).flags.unsigned,
            else => false,
        };
    }

    pub const Size = struct { size: u64, alignment: u32 };

    /// Of the types that have a size of their own; null for classes, enumerations, arrays and what has none.
    pub fn scalarSize(s: *const Types, t: Type) ?Size {
        const n: u32 = switch (s.kind(t)) {
            .bool, .char, .schar, .uchar, .char8 => 1,
            .char16, .short, .ushort, .bf16, .fp16, .float16 => 2,
            .wchar => s.target.wcharSize(),
            .char32, .float => 4,
            .int, .uint => s.target.intSize(),
            .long, .ulong => s.target.longSize(),
            .llong, .ullong => return .{ .size = 8, .alignment = s.target.wideAlign() },
            .double => return .{ .size = s.target.doubleSize(), .alignment = s.target.wideAlign() },
            .pointer, .lref, .rref, .nullptr => s.target.word(),
            .other_pointer => return if (s.target.word() == 8) .{ .size = 4, .alignment = 4 } else .{ .size = 8, .alignment = s.target.wideAlign() },
            .int128, .uint128, .float128 => 16,
            .ldouble => {
                const z = s.target.longDoubleSize();
                return .{ .size = z.size, .alignment = z.alignment };
            },
            .member_ptr => {
                // The class decides: layout.sizeOf.
                if (s.target.msvc()) return null;
                const w = s.target.word();
                return .{ .size = if (s.kind(s.node(t).a) == .func) 2 * w else w, .alignment = @min(w, s.target.plainAlign()) };
            },
            .bitint => {
                const bits = s.node(t).b;
                // x86-64 aligns the long ones by words, AAPCS64 by 16 bytes.
                const most = s.target.bitIntAlign();
                if (bits > 64) return .{ .size = std.mem.alignForward(u64, (bits + 7) / 8, most[0]), .alignment = most[0] };
                const z = std.math.ceilPowerOfTwo(u32, (bits + 7) / 8) catch return null;
                return .{ .size = z, .alignment = @min(z, most[1]) };
            },
            .vector => {
                const e = s.scalarSize(s.node(t).a) orelse return null;
                const count = s.node(t).b;
                // Of bool: one bit for each.
                const bytes = if (s.kind(s.node(t).a) == .bool) (@as(u64, count) + 7) / 8 else e.size * count;
                const z = std.math.ceilPowerOfTwo(u64, bytes) catch return null;
                const most: u32 = switch (s.neonOf(t)) {
                    .scalable => 16,
                    .predicate => 2,
                    else => s.target.vectorAlign(),
                };
                return .{ .size = z, .alignment = @intCast(@min(z, most)) };
            },
            .special => {
                const z = Special.of(s.node(t).b).size() orelse return null;
                return .{ .size = z, .alignment = z };
            },
            .complex, .atomic => {
                const e = s.scalarSize(s.node(t).a) orelse return null;
                if (s.kind(t) == .atomic) return .{ .size = e.size, .alignment = @intCast(@max(e.alignment, if (e.size <= s.target.atomicAlign() and std.math.isPowerOfTwo(e.size)) e.size else 1)) };
                return .{ .size = 2 * e.size, .alignment = e.alignment };
            },
            else => return null,
        };
        return .{ .size = n, .alignment = @min(n, s.target.plainAlign()) };
    }
    /// The type of sizes, and with a sign that of differences.
    pub fn sizeType(s: *const Types) Type {
        return .basic(switch (s.target.sizeWord()) {
            .int => .uint,
            .long => .ulong,
            .llong => .ullong,
        });
    }
    pub fn differenceType(s: *const Types) Type {
        return .basic(switch (s.target.sizeWord()) {
            .int => .int,
            .long => .long,
            .llong => .llong,
        });
    }
    /// Bits of an integer's value.
    pub fn intBits(s: *const Types, t: Type) u32 {
        return switch (s.kind(t)) {
            .bool => 1,
            .bitint => s.node(t).b,
            else => if (s.scalarSize(t)) |z| @intCast(z.size * 8) else 0,
        };
    }
    /// The conversion rank of integers, [conv.rank].
    pub fn rank(s: *const Types, t: Type) u32 {
        return switch (s.kind(t)) {
            .bool => 1,
            .char, .schar, .uchar, .char8 => 2,
            .short, .ushort, .char16 => 3,
            .int, .uint, .char32 => 4,
            .wchar => if (s.target.wcharSize() < s.target.intSize()) 3 else 4,
            .long, .ulong => 5,
            .llong, .ullong => 6,
            .int128, .uint128 => 7,
            else => 0,
        };
    }

    // ---- changing ----

    /// Adds const and volatile. Those of an array are its elements'; functions and references have none.
    pub fn withCv(s: *Types, t: Type, c: bool, v: bool) Error!Type {
        if (!c and !v) return t;
        switch (s.kind(t)) {
            .func, .lref, .rref => return t,
            .array => {
                const n = s.node(t).*;
                const e = try s.withCv(n.a, c, v);
                if (e == n.a) return t;
                var m = n;
                m.a = e;
                return s.intern(m);
            },
            else => return .{ .id = t.id, .is_const = t.is_const or c, .is_volatile = t.is_volatile or v, .is_restrict = t.is_restrict, .own = t.own, .loose = t.loose },
        }
    }
    /// `t` whose objects are a multiple of so much; an array has it in its elements.
    pub fn withLoose(s: *Types, t: Type, loose: Loose) Error!Type {
        if (loose != .none) s.has_loose = true;
        if (s.kind(t) != .array) {
            var r = t;
            r.loose = loose;
            return r;
        }
        var n = s.node(t).*;
        n.a = try s.withLoose(n.a, loose);
        var r = t;
        r.id = (try s.intern(n)).id;
        return r;
    }
    /// The type without any `loose`, at the top or behind pointers.
    pub fn plain(s: *Types, t: Type) Error!Type {
        if (!s.has_loose or t == no_type) return t;
        var r = t.tight();
        switch (s.kind(t)) {
            .pointer, .lref, .rref, .member_ptr, .array, .func, .expansion => {},
            else => return r,
        }
        var n = s.node(t).*;
        const a = try s.plain(n.a);
        if (a == n.a) return r;
        n.a = a;
        r.id = (try s.intern(n)).id;
        return r;
    }
    /// Whether the two are one type when `loose` does not count.
    pub fn same(s: *const Types, a: Type, b: Type) bool {
        if (a == b) return true;
        if (!s.has_loose or a == no_type or b == no_type) return false;
        var x = a.tight();
        var y = b.tight();
        while (x != y) {
            const n = s.node(x).*;
            var m = s.node(y).*;
            // Everything but what they are made of.
            const id = x.id;
            x.id = y.id;
            if (x != y) return false;
            x.id = id;
            switch (n.kind) {
                .pointer, .lref, .rref, .member_ptr, .array, .func, .expansion => {},
                else => return false,
            }
            const inner = m.a;
            m.a = n.a;
            if (!std.meta.eql(n, m)) return false;
            x = n.a.tight();
            y = inner.tight();
        }
        return true;
    }
    /// Of two types that are the `same`, the one that promises less about memory.
    pub fn looser(s: *const Types, a: Type, b: Type) Type {
        var x = a;
        var y = b;
        while (x != y) {
            if (x.loose != y.loose) return if (y.loose.isBelow(x.loose)) b else a;
            if (x.id == y.id) return a;
            switch (s.kind(x)) {
                .pointer, .lref, .rref, .member_ptr, .array, .func => {},
                else => return a,
            }
            if (s.kind(y) != s.kind(x)) return a;
            x = s.node(x).a;
            y = s.node(y).a;
        }
        return a;
    }
    /// Without const and volatile at the top, for arrays without those of the elements.
    pub fn withoutCv(s: *Types, t: Type) Error!Type {
        if (s.kind(t) != .array) return t.bare();
        const n = s.node(t).*;
        var e = try s.withoutCv(n.a);
        e.loose = n.a.loose;
        if (e == n.a) return t.bare();
        var m = n;
        m.a = e;
        return s.intern(m);
    }
    /// const and volatile of the type, for an array of its elements.
    pub fn cvOf(s: *const Types, t: Type) Type {
        var x = t;
        while (s.kind(x) == .array) x = s.node(x).a;
        return x;
    }
    /// What a parameter or a value of this type becomes: arrays and functions are pointers.
    pub fn decay(s: *Types, t: Type) Error!Type {
        const x = s.deref(t);
        return switch (s.kind(x)) {
            .array => s.pointer(s.node(x).a),
            .func => s.pointer(x),
            else => x.bare(),
        };
    }
    pub fn makeUnsigned(s: *Types, t: Type) Error!Type {
        return switch (s.kind(t)) {
            .char, .schar, .uchar, .char8 => .basic(.uchar),
            .short, .ushort, .char16 => .basic(.ushort),
            .int, .uint, .char32 => .basic(.uint),
            .wchar => .basic(if (s.target.wcharSize() < s.target.intSize()) .ushort else .uint),
            .long, .ulong => .basic(.ulong),
            .llong, .ullong => .basic(.ullong),
            .int128, .uint128 => .basic(.uint128),
            .bitint => s.bitInt(s.node(t).b, true),
            else => t.bare(),
        };
    }
    pub fn makeSigned(s: *Types, t: Type) Error!Type {
        return switch (s.kind(t)) {
            .char, .schar, .uchar, .char8 => .basic(.schar),
            .short, .ushort, .char16 => .basic(.short),
            .int, .uint, .char32 => .basic(.int),
            .wchar => .basic(if (s.target.wcharSize() < s.target.intSize()) .short else .int),
            .long, .ulong => .basic(.long),
            .llong, .ullong => .basic(.llong),
            .int128, .uint128 => .basic(.int128),
            .bitint => s.bitInt(s.node(t).b, false),
            else => t.bare(),
        };
    }
};

test "a smaller alignment goes with a type and makes no other" {
    const testkit = @import("testkit.sig");
    var a: base.Arena = .{ .mem = &testkit.memory };
    var s = try Types.init(&a, .{}, small);
    const int: Type = .basic(.int);
    const one = try s.withLoose(int, .one);
    const p = try s.pointer(one);
    const q = try s.pointer(int);
    try std.testing.expect(p != q and s.same(p, q) and s.same(try s.pointer(p), try s.pointer(q)) and !s.same(p, try s.pointer(.basic(.uint))));
    try std.testing.expect(!s.same(p, try s.pointer(try s.withCv(int, true, false))) and !s.same(p, int) and !s.same(try s.array(one, 2), try s.array(int, 3)));
    try std.testing.expect(try s.plain(p) == q and try s.plain(try s.array(p, 3)) == try s.array(q, 3));
    try std.testing.expect(s.looser(p, q) == p and s.looser(q, p) == p);
    try std.testing.expect((try s.withCv(one, true, false)).loose == .one and one.bare() == int);
    // Parameters and template arguments have none.
    try std.testing.expect(try s.func(int, &.{p}, .{}) == try s.func(one, &.{q}, .{}));
    const l = try s.list(&.{.{ .kind = .type, .ty = q }});
    const n = s.args.len;
    try std.testing.expect(try s.list(&.{.{ .kind = .type, .ty = p }}) == l and s.args.len == n);
    const arr = try s.withLoose(try s.array(int, 4), .two);
    try std.testing.expect(s.node(arr).a.loose == .two and s.node(try s.withoutCv(try s.withCv(arr, true, false))).a.loose == .two);
}

pub const small: Caps = .{ .types = 20_000, .params = 20_000, .args = 20_000, .lists = 10_000 };

test "each type once" {
    const testkit = @import("testkit.sig");
    var a: base.Arena = .{ .mem = &testkit.memory };
    var s = try Types.init(&a, .{}, small);
    const int: Type = .basic(.int);
    const p = try s.pointer(int);
    try std.testing.expect(p == try s.pointer(int));
    try std.testing.expect(p != try s.pointer(try s.withCv(int, true, false)));
    // int& && is int&, int&& && is int&&.
    const l = try s.lref(int);
    const r = try s.rref(int);
    try std.testing.expect(l != r and try s.rref(l) == l and try s.lref(r) == l and try s.rref(r) == r);
    const f = try s.func(int, &.{ p, try s.withCv(int, true, false) }, .{});
    const g = try s.func(int, &.{ p, int }, .{});
    try std.testing.expect(f == g);
    try std.testing.expect(f != try s.func(int, &.{ p, int }, .{ .variadic = true }));
    try std.testing.expectEqual(@as(usize, 2), s.params_of(f).len);
    try std.testing.expect(s.params_of(f)[0] == p);
    const arr = try s.withCv(try s.array(int, 5), true, false);
    try std.testing.expect(arr == try s.array(try s.withCv(int, true, false), 5));
    try std.testing.expect(try s.withoutCv(arr) == try s.array(int, 5));
    try std.testing.expect(try s.decay(arr) == try s.pointer(try s.withCv(int, true, false)));
    try std.testing.expectEqual(@as(u64, 1 << 40), s.arrayLen(try s.array(int, 1 << 40)));
}

test "conventions" {
    const testkit = @import("testkit.sig");
    var a: base.Arena = .{ .mem = &testkit.memory };
    var s = try Types.init(&a, .{ .arch = .x86, .os = .windows, .libc = .msvc }, small);
    const int: Type = .basic(.int);
    const f = try s.func(int, &.{int}, .{});
    const g = try s.withConvention(f, .stdcall, false);
    try std.testing.expect(f != g and s.params_of(g).len == 1);
    try std.testing.expect(f == try s.withConvention(f, .cdecl, false));
    try std.testing.expect(f == try s.withConvention(f, .thiscall, true));
    try std.testing.expect(f != try s.withConvention(f, .cdecl, true));
    try std.testing.expect(try s.pointer(g) == try s.withConvention(try s.pointer(f), .stdcall, false));
    try std.testing.expectEqual(Convention.thiscall, s.conventionOf(f, true));
    try std.testing.expectEqual(Convention.cdecl, s.conventionOf(try s.func(int, &.{}, .{ .variadic = true }), true));
    // With 64 bits only one word means something.
    a.pos = 0;
    s = try Types.init(&a, .{ .os = .windows, .libc = .msvc }, small);
    const h = try s.func(int, &.{int}, .{});
    try std.testing.expect(h == try s.withConvention(h, .stdcall, false) and h != try s.withConvention(h, .vectorcall, false));
}

test "argument lists" {
    const testkit = @import("testkit.sig");
    var a: base.Arena = .{ .mem = &testkit.memory };
    var s = try Types.init(&a, .{ .os = .windows }, small);
    const int: Type = .basic(.int);
    const x = try s.list(&.{ .{ .kind = .type, .ty = int }, .{ .kind = .value, .ty = int, .lo = 3 } });
    try std.testing.expectEqual(x, try s.list(&.{ .{ .kind = .type, .ty = int }, .{ .kind = .value, .ty = int, .lo = 3 } }));
    try std.testing.expect(x != try s.list(&.{ .{ .kind = .type, .ty = int }, .{ .kind = .value, .ty = int, .lo = 4 } }));
    try std.testing.expectEqual(@as(Args, 0), try s.list(&.{}));
    try std.testing.expect(!s.argsDependent(x));
    const p = try s.param(0, 1, true);
    const y = try s.list(&.{.{ .kind = .type, .ty = try s.pointer(p) }});
    try std.testing.expect(s.argsDependent(y));
    const t = try s.templateId(4, y);
    try std.testing.expect(s.node(t).open_pack and !s.node(try s.expansion(t)).open_pack);
    try std.testing.expectEqual(@as(u64, 4), s.scalarSize(.basic(.long)).?.size);
    try std.testing.expectEqual(@as(u32, 16), s.intBits(.basic(.wchar)));
}
