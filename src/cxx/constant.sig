//! @zpm/cxx: the values of constant expressions: checked trees are carried out, constexpr
//! functions included. Objects are kept as cells, one for every number, pointer and reference in
//! them, found by their place; so members, bases and elements are read and written like variables.
//! Memory of `new` and the search for whole objects are in memory.sig, vectors and complex numbers in wide.sig.

const std = @import("std");
const base = @import("base.sig");
const lex = @import("lex.sig");
const site_ = @import("site.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const lambdas = @import("lambda.sig");
const layout = @import("layout.sig");
const vectors = @import("vectors.sig");
const decls = @import("decl.sig");
const wide = @import("wide.sig");
const memory = @import("memory.sig");
const builtins = @import("builtins.sig");
const overflow = @import("overflow.sig");
const features = @import("features.sig");
const parser = @import("parser.sig");
const exprs = @import("expr.sig");
const stmts = @import("stmt.sig");
const classes = @import("class.sig");
const traits = @import("traits.sig");
const template = @import("template.sig");
const check = @import("check.sig");
const rules = @import("rules.sig");
const number_table = @import("number_table.sig");
const convert_ = @import("convert.sig");
const bindings = @import("bindings.sig");

const none = base.none;
const Error = base.Error;
const Kind = lex.Kind;
const Parser = parser.Parser;
const blocks = @import("blocks.sig");
const Type = types.Type;

pub const Address = struct {
    base: enum(u8) {
        /// The null pointer.
        nothing,
        /// `x`: a declaration: a variable, a function; a data member when it is a pointer to one.
        decl,
        /// `x`: the tree of the string.
        string,
        /// `x`: the place in `Parser.locals`.
        local,
        /// `x`: in `Unit.objects`: a temporary that lives as long as the program.
        object,
        /// `x`: a type, whose std::type_info it is.
        type_info,
        /// `x`: the place in `Parser.heap`. It never is in a finished constant.
        heap,
        /// `x`: in `Unit.records`.
        record,
    } = .nothing,
    x: u32 = none,
    /// Of a local one, or one from `new`: which it was. Its place is used again after its end.
    serial: u32 = 0,
    /// Of a bit-field: its first bit, counted from `offset`.
    bit: u16 = 0,
    /// Bytes from the start of the object.
    offset: i64 = 0,

    pub fn sameObject(a: Address, b: Address) bool {
        return a.base == b.base and a.x == b.x and a.serial == b.serial;
    }
    pub fn isNull(a: Address) bool {
        return a.base == .nothing;
    }
    pub fn plus(a: Address, bytes: u64) Address {
        var b = a;
        b.offset +|= @intCast(@min(bytes, std.math.maxInt(i64)));
        return b;
    }
};

pub const Value = union(enum) {
    /// As wide as its type and extended: with the sign for signed types.
    int: i128,
    real: f128,
    /// A pointer's value, or where an lvalue is.
    address: Address,
    nothing,
};

/// A weak function or variable has the address 0 when nobody defines it.
fn mayBeMissing(u: *const unit.Unit, a: Address) bool {
    if (a.base != .decl or a.offset != 0) return false;
    const d = u.decl(a.x);
    return d.flags.weak and (d.kind == .function or d.kind == .variable);
}

/// One number, pointer or reference in an object.
pub const Cell = struct {
    value: Value = .nothing,
    /// Bits from the start of the object; its width.
    at: u64,
    bits: u32,
    ty: Type,
    /// In a union: writing it ends the others that lie there.
    shared: bool = false,
    is_bits: bool = false,
    set: bool = false,
};

/// A variable, a parameter or a temporary (then `decl` is none) of the functions being run.
pub const Local = struct {
    decl: u32,
    ty: Type,
    /// 0: it is over.
    serial: u32,
    /// Its cells in `Parser.cells`, in the order of their places.
    first: u32,
    n: u32,
    /// In `Unit.objects`, once it was kept.
    object: u32 = none,
};

/// A constexpr variable that is a class or an array, or a temporary it points to. Its cells are
/// in `Unit.constants`. `Decl.x` of the variable is its number.
pub const Object = struct { decl: u32, ty: Type, first: u32, n: u32 };

/// What a computation may cost before it is an error.
const max_steps = 4_000_000;
const max_depth = 200;

/// How much there is of what is being computed.
const Mark = struct {
    locals: u32,
    cells: u32,
    room: []Cell,
    heap: u32,

    fn of(p: *const Parser) Mark {
        return .{ .locals = p.locals.len, .cells = p.cells.len, .room = p.cells.items, .heap = p.heap.len };
    }
    fn back(m: *const Mark, p: *Parser) void {
        p.locals.len = m.locals;
        p.cells.len = m.cells;
        p.cells.items = m.room;
        p.heap.len = m.heap;
    }
};

// ---- asking ----

/// The value of an expression; for one of class type only that it has one.
pub fn value(p: *Parser, e: u32) Error!Value {
    const m: Mark = .of(p);
    defer m.back(p);
    var r: Runner = .{ .p = p, .frame = m.locals, .floor = m.heap };
    const v = try r.eval(e);
    if (p.heap.len != m.heap) {
        // The temporaries give back what they have, but not the object that is the result.
        const x = p.u.tree(e).*;
        const made = x.category == .prvalue and wide.isObject(&p.u.types, x.ty) and v == .address and v.address.base == .local;
        try r.end(e, if (made) v.address.x + 1 else m.locals);
        try memory.allBack(&r, e, m.heap);
    }
    if (v == .address and v.address.base == .heap) return r.fail(e, "a pointer to memory from new is no constant");
    return v;
}

/// The object in `Unit.objects` that the initializer of variable `d` makes.
pub fn object(p: *Parser, d: u32) Error!u32 {
    const m: Mark = .of(p);
    defer m.back(p);
    var r: Runner = .{ .p = p, .frame = m.locals, .floor = m.heap };
    return r.objectOf(p.u.decl(d).init, d);
}

/// The object in `Unit.objects` that the prvalue `e` of a class makes.
pub fn objectMade(p: *Parser, e: u32) Error!u32 {
    const m: Mark = .of(p);
    defer m.back(p);
    var r: Runner = .{ .p = p, .frame = m.locals, .floor = m.heap };
    const x = p.u.tree(e).*;
    const at = try r.newLocal(x.loc, none, x.ty);
    try r.init(e, at, x.ty);
    const o = try r.keep(e, at.x);
    if (p.heap.len != m.heap) {
        try r.end(e, at.x + 1);
        try memory.allBack(&r, e, m.heap);
    }
    return o;
}

/// Whether the conditions of `enable_if` hold for a call of `f` with `args`: with what of those is
/// not known they do not.
pub fn enabled(p: *Parser, f: u32, args: []const u32) Error!bool {
    const u = p.u;
    const conditions = u.funcOf(f).conditions;
    if (conditions == none) return true;
    const params = u.paramsOf(f);
    const tys = u.types.params_of(u.decl(f).ty);
    const n = @min(args.len, params.len, tys.len);
    var places: [64]u32 = undefined;
    if (n > places.len) return false;
    const m: Mark = .of(p);
    defer m.back(p);
    // That something is not constant is no error here.
    const refused = u.log.refused;
    u.log.quiet += 1;
    defer {
        u.log.quiet -= 1;
        u.log.refused = refused;
    }
    var r: Runner = .{ .p = p, .frame = m.locals, .floor = m.heap };
    for (0..n) |k| {
        const ty = u.types.params_of(u.decl(f).ty)[k];
        const at = r.newLocal(u.tree(args[k]).loc, none, ty) catch |x| return if (x == error.NoSpace) x else false;
        places[k] = at.x;
        const e = convert_.into(p, args[k], ty, .{}) catch |x| if (x == error.NoSpace) return x else continue;
        r.init(e, at, ty) catch |x| if (x == error.NoSpace) return x;
    }
    // Only now they have names: the arguments may have those of a caller that is the same function.
    for (u.paramsOf(f)[0..n], places[0..n]) |d, i| p.locals.at(i).decl = d;
    const l = u.list(conditions);
    var k: usize = 0;
    while (k < l.len) : (k += 3) {
        const v = r.eval(u.list(conditions)[k]) catch |x| return if (x == error.NoSpace) x else false;
        if (v != .int or v.int == 0) return false;
    }
    return true;
}

pub fn integer(p: *Parser, e: u32) Error!i128 {
    const where = p.u.tree(e).loc;
    // A variable stands for its value here, and a class for the integer it converts to.
    const c = if (p.u.types.kind(p.u.tree(e).ty) == .record) try check.toSwitch(p, e) else try convert_.rvalue(p, e);
    const v = try value(p, c);
    if (v != .int) return p.failAt(where, "an integer is expected here", none);
    return v.int;
}

pub fn unsigned(p: *Parser, e: u32) Error!u64 {
    const n = try integer(p, e);
    if (n < 0 or n > std.math.maxInt(u64)) return p.failAt(p.u.tree(e).loc, "this number is out of range", none);
    return @intCast(n);
}

pub fn truth(p: *Parser, e: u32) Error!bool {
    const c = try check.toBool(p, e);
    return try integer(p, c) != 0;
}

/// A number brought to the width and sign of type `t`.
pub fn wrap(p: *const Parser, t: Type, x: i128) i128 {
    const v = check.valueType(p, t);
    const bits = p.u.types.intBits(v);
    if (p.u.types.kind(v) == .bool) return @intFromBool(x != 0);
    if (bits == 0 or bits >= 128) return x;
    const n: u7 = @intCast(128 - bits);
    if (p.u.types.isSigned(v)) return (x << n) >> n;
    return @bitCast((@as(u128, @bitCast(x)) << n) >> n);
}

fn isUnsigned128(p: *const Parser, t: Type) bool {
    const v = check.valueType(p, t);
    return p.u.types.intBits(v) == 128 and !p.u.types.isSigned(v);
}

/// The call operator of a lambda without captures.
fn isPlainLambda(u: *const unit.Unit, f: u32) bool {
    const c = u.memberOf(f) orelse return false;
    return u.classOf(c).lambda and u.classOf(c).nfields == 0 and u.funcOf(f).role == .operator;
}

/// Whether objects of this class have a vtable pointer.
fn hasTable(c: *const unit.Class) bool {
    return c.polymorphic or c.nvbases != 0;
}

/// Not a bit-field without a name, which only takes room.
fn isMember(u: *const unit.Unit, d: u32) bool {
    return !(u.fieldOf(d).is_bits and u.decl(d).name == none);
}

const Flow = enum { next, breaks, continues, returns };

/// Computes one constant.
pub const Runner = struct {
    p: *Parser,
    /// The variables of the function being run begin here in `Parser.locals`.
    frame: u32,
    steps: u32 = 0,
    depth: u32 = 0,
    /// The class whose constructor or destructor is being run.
    making: u32 = none,
    /// What was being run when this was called.
    outer: ?*const Runner = null,
    /// Of a constructor: its object is a base. The same for the object that is made next.
    is_part: bool = false,
    next_part: bool = false,
    /// The function being run, and whether std::allocator is one of those around it.
    function: u32 = none,
    allocating: bool = false,
    /// What is before it in `Parser.heap` is not of this constant.
    floor: u32 = 0,
    result: Value = .nothing,
    /// Where the function being run puts its result, if that is an object.
    dest: ?Address = null,
    /// `*this`
    self: ?Address = null,
    /// The label a switch goes to; until it is reached nothing is done.
    seek: u32 = none,

    pub fn fail(r: *Runner, e: u32, message: []const u8) error{Invalid} {
        return r.p.failAt(r.p.u.tree(e).loc, message, none);
    }
    pub fn step(r: *Runner, e: u32) Error!void {
        r.steps += 1;
        if (r.steps > max_steps) return r.fail(e, "this constant takes too long to compute");
    }
    /// Back to the state `saved`; the work done counts on.
    fn restore(r: *Runner, saved: Runner) void {
        const steps = r.steps;
        r.* = saved;
        r.steps = steps;
    }

    // ---- objects ----

    fn cell(r: *Runner, where: u32, ty: Type, at: u64, bits: u64, shared: bool, is_bits: bool) Error!void {
        _ = r.p.cells.add(.{ .at = at, .bits = @intCast(bits), .ty = ty.bare(), .shared = shared, .is_bits = is_bits }) catch return r.p.failAt(where, "this object is too large for a constant", none);
    }

    /// Adds the cells of an object of type `ty` that lies `at` bits from the start of its whole.
    pub fn shape(r: *Runner, where: u32, ty: Type, at: u64, shared: bool) Error!void {
        const p = r.p;
        const u = p.u;
        const t = &u.types;
        switch (t.kind(ty)) {
            .array => {
                const of = t.node(ty).a;
                if (t.node(ty).flags.unknown) {
                    // A flexible array member: rules.sig refuses values for it.
                    if (u.options.c) return;
                    return p.failAt(where, "an array of unknown length in a constant", none);
                }
                const len = t.arrayLen(ty);
                const size = (try layout.sizeOf(u, of, where)).size;
                if (len > 1 << 24) return p.failAt(where, "this object is too large for a constant", none);
                for (0..@intCast(len)) |k| try r.shape(where, of, at + k * size * 8, shared);
            },
            .record => {
                const class = t.node(ty).b;
                _ = try layout.sizeOf(u, ty, where);
                const c = u.classOf(class).*;
                if (c.nvbases != 0 and u.options.standard < 26) return p.failAt(where, "a class with virtual bases is no constant before C++26", none);
                try r.shapeParts(where, class, at, shared);
                for (0..c.nvbases) |k| {
                    const v = u.extra.items[c.vbases + 3 * k];
                    try r.shapeParts(where, v, at + layout.virtualBase(u, class, v).? * 8, shared);
                }
            },
            .vector, .complex => {
                const v: wide.Lanes = try .get(u, ty, where);
                for (0..v.n) |k| try r.cell(where, v.of, at + v.place(@intCast(k)), if (v.bits) 1 else v.size * 8, shared, v.bits);
            },
            .atomic => {
                if (wide.isObject(t, ty)) return r.shape(where, t.node(ty).a, at, shared);
                try r.cell(where, ty, at, (try layout.sizeOf(u, ty, where)).size * 8, shared, false);
            },
            else => try r.cell(where, ty, at, (try layout.sizeOf(u, ty, where)).size * 8, shared, false),
        }
    }

    /// The members of the `class` that lies at `at`, and of its bases that are not virtual.
    fn shapeParts(r: *Runner, where: u32, class: u32, at: u64, shared: bool) Error!void {
        const p = r.p;
        const u = p.u;
        const c = u.classOf(class).*;
        for (0..c.nbases) |k| {
            const b = u.basesOf(class)[k];
            if (!b.virtual) try r.shapeParts(where, b.class, at + b.offset * 8, shared);
        }
        // In a union the cell of an object with a vtable says that it is the one that is there.
        if (shared and hasTable(&c)) try r.cell(where, u.decl(class).ty, at, @as(u64, u.target.word()) * 8, true, false);
        const inside = shared or c.key == .@"union";
        for (0..c.nfields) |k| {
            const d = u.fieldsOf(class)[k];
            const f = u.fieldOf(d).*;
            if (!isMember(u, d)) continue;
            if (f.is_bits) try r.cell(where, u.decl(d).ty, at + f.offset * 8 + f.bit, f.bits, inside, true) else try r.shape(where, u.decl(d).ty, at + f.offset * 8, inside);
        }
    }
    /// The cells of a whole object, in the order of their places.
    pub fn shapeOf(r: *Runner, where: u32, ty: Type) Error!void {
        const first = r.p.cells.len;
        try r.shape(where, ty, 0, false);
        const cells = r.p.cells.from(first);
        for (1..@max(cells.len, 1)) |k| if (cells[k].at < cells[k - 1].at) {
            std.mem.sort(Cell, cells, {}, before);
            break;
        };
    }

    /// A new object whose cells have no values yet.
    pub fn newLocal(r: *Runner, where: u32, d: u32, ty: Type) Error!Address {
        const p = r.p;
        if (p.u.classType(ty)) |c| try template.complete(p, c, where);
        const first = p.cells.len;
        try r.shapeOf(where, ty);
        p.serial += 1;
        const l = p.locals.add(.{ .decl = d, .ty = ty, .serial = p.serial, .first = first, .n = p.cells.len - first }) catch return p.failAt(where, "this constant needs too many variables", none);
        return .{ .base = .local, .x = l, .serial = p.serial };
    }
    fn before(_: void, a: Cell, b: Cell) bool {
        return a.at < b.at;
    }

    /// Ends the variables and temporaries from `mark` on, the last first.
    pub fn end(r: *Runner, i: u32, mark: u32) Error!void {
        const p = r.p;
        var k = p.locals.len;
        while (k > mark) {
            k -= 1;
            try r.finish(i, k);
        }
        r.drop(mark);
    }
    /// Ends one; its place is kept.
    fn finish(r: *Runner, i: u32, k: u32) Error!void {
        const l = r.p.locals.at(k).*;
        if (l.serial == 0) return;
        if (r.hasDestructor(l.ty)) try r.destroy(i, .{ .base = .local, .x = k, .serial = l.serial }, l.ty, false);
        r.p.locals.at(k).serial = 0;
        r.p.locals.at(k).decl = none;
    }
    fn drop(r: *Runner, mark: u32) void {
        const p = r.p;
        if (mark >= p.locals.len) return;
        p.cells.len = p.locals.at(mark).first;
        p.locals.len = mark;
    }

    /// Whether a static object of C may use the value of a variable of type `ty`: Clang reads those that
    /// are const.
    fn isFixed(r: *const Runner, ty: Type) bool {
        const cv = r.p.u.types.cvOf(ty);
        return r.p.folding and r.p.u.options.c and cv.is_const and !cv.is_volatile;
    }
    /// The same for variable `d`. What static data has from an object `(T){...}` outside of functions is what
    /// that begins with.
    fn isFixedVariable(r: *const Runner, d: u32) bool {
        const u = r.p.u;
        const x = u.decl(d);
        if (r.isFixed(x.ty)) return true;
        if (!r.p.folding or !u.options.c or x.asm_name == none or u.types.cvOf(x.ty).is_volatile) return false;
        return std.mem.startsWith(u8, u.text(x.asm_name), rules.literal_prefix);
    }

    /// The cells of the object `a` points into.
    pub fn cellsOf(r: *Runner, i: u32, a: Address, writes: bool) Error![]Cell {
        const p = r.p;
        const u = p.u;
        if (writes and (a.base == .decl or a.base == .object or a.base == .type_info)) return r.fail(i, "a constant changes something outside of itself");
        switch (a.base) {
            .nothing => return r.fail(i, "a null pointer is followed"),
            .string => return r.fail(i, "a string is no object that can be used here"),
            .type_info => return r.fail(i, "what a std::type_info has in it is no constant"),
            .record => return r.fail(i, "what is in an object of the runtime is no constant"),
            .local => {
                if (a.x >= p.locals.len or p.locals.at(a.x).serial != a.serial) return r.fail(i, "an object is used after its end");
                const l = p.locals.at(a.x);
                return p.cells.items[l.first..][0..l.n];
            },
            .heap => {
                const m = try memory.at(r, i, a);
                if (m.ty == types.no_type) return r.fail(i, "memory is used that is not of any type yet");
                return m.cells;
            },
            .object, .decl => {
                if (a.base == .decl) {
                    if (u.decl(a.x).kind != .variable) return r.fail(i, "this is no constant");
                    if (!u.decl(a.x).flags.constexpr and !r.isFixedVariable(a.x)) return r.fail(i, "this variable is no constant");
                }
                const o = u.objects.at(if (a.base == .object) a.x else try r.objectOf(i, a.x)).*;
                return u.constants.items[o.first..][0..o.n];
            },
        }
    }

    /// The cell of type `ty` at `a`.
    pub fn find(r: *Runner, i: u32, cells: []Cell, a: Address, ty: Type) Error!*Cell {
        if (a.offset < 0 or a.offset >= 1 << 60) return r.fail(i, "this is outside of the object");
        const at = @as(u64, @intCast(a.offset)) * 8 + a.bit;
        var low: usize = 0;
        var high = cells.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (cells[middle].at < at) low = middle + 1 else high = middle;
        }
        if (low == cells.len or cells[low].at != at) return r.fail(i, "this is outside of the object");
        while (low < cells.len and cells[low].at == at) : (low += 1) if (cells[low].ty.sameBare(ty)) return &cells[low];
        return r.fail(i, "the variable is read as another type than its own");
    }

    /// The value of type `ty` at `v`; of a reference: what it refers to.
    pub fn load(r: *Runner, i: u32, v: Value, ty: Type) Error!Value {
        const p = r.p;
        const u = p.u;
        if (v != .address) return r.fail(i, "this is no constant");
        const a = v.address;
        if (vectors.isWide(&u.types, ty)) {
            const to = try r.newLocal(u.tree(i).loc, none, ty.bare());
            try wide.copy(r, i, to, a, ty);
            return .{ .address = to };
        }
        if (a.base == .string) {
            const s = u.tree(a.x).*;
            const size: i64 = @intCast((try layout.sizeOf(u, ty, s.loc)).size);
            if (a.offset < 0 or a.offset > s.b or @mod(a.offset, size) != 0) return r.fail(i, "this is outside of the string");
            // The zero at the end is not stored.
            if (a.offset == s.b) return .{ .int = 0 };
            var x: u128 = 0;
            for (0..@intCast(size)) |k| x |= @as(u128, u.strings.items[s.a + @as(usize, @intCast(a.offset)) + k]) << @intCast(8 * k);
            return .{ .int = wrap(p, ty, @bitCast(x)) };
        }
        if (a.base == .decl) {
            try decls.needInitializer(r.p, a.x);
            const d = u.decl(a.x).*;
            const k = u.types.kind(d.ty);
            if (d.kind == .variable and !wide.isObject(&u.types, d.ty)) {
                const plain = d.ty.is_const and !d.ty.is_volatile and (u.types.isInteger(d.ty) or k == .enum_);
                if (!d.flags.constexpr and !plain and !r.isFixedVariable(a.x)) return r.fail(i, "this variable is no constant");
                if (d.init == none) return r.fail(i, "the value of this variable is not known here");
                if (a.offset != 0) return r.fail(i, "this is outside of the object");
                if (!d.ty.sameBare(ty)) return r.fail(i, "the variable is read as another type than its own");
                return r.outside(i, d.init);
            }
        }
        if (a.base == .decl) if (try r.inLarge(i, a, ty)) |x| return x;
        const c = try r.find(i, try r.cellsOf(i, a, false), a, ty);
        if (!c.set) return r.fail(i, "a variable without a value is read");
        return c.value;
    }
    /// The value of type `ty` at `a`, in a variable that is too large for cells; null: the cells have it.
    fn inLarge(r: *Runner, i: u32, a: Address, ty: Type) Error!?Value {
        const u = r.p.u;
        const d = u.decl(a.x).*;
        if (d.kind != .variable or d.x != none or d.init == none or a.offset < 0 or a.bit != 0) return null;
        if (!d.flags.constexpr and !r.isFixedVariable(a.x)) return null;
        switch (u.tree(d.init).op) {
            .bytes => {},
            .braced, .construct => if ((try layout.sizeOf(u, d.ty, d.loc)).size <= number_table.large) return null,
            else => return null,
        }
        return switch (try number_table.find(r.p, d.init, d.ty, @intCast(a.offset), ty) orelse return null) {
            .value => |v| v,
            .tree => |e| try r.outside(i, e),
        };
    }

    /// The value of an expression that belongs to no function being run.
    fn outside(r: *Runner, i: u32, e: u32) Error!Value {
        if (r.depth >= max_depth) return r.fail(i, "this constant needs itself");
        const saved = r.*;
        r.frame = r.p.locals.len;
        r.self = null;
        r.making = none;
        r.outer = &saved;
        r.depth += 1;
        const v = try r.eval(e);
        r.restore(saved);
        return v;
    }

    pub fn store(r: *Runner, i: u32, at: Value, ty: Type, v: Value) Error!void {
        if (at != .address or at.address.base == .string) return r.fail(i, "a constant changes something outside of itself");
        if (vectors.isWide(&r.p.u.types, ty)) return if (v == .address) wide.copy(r, i, at.address, v.address, ty) else r.fail(i, "this is no constant");
        const cells = try r.cellsOf(i, at.address, true);
        const c = try r.find(i, cells, at.address, ty);
        c.value = v;
        if (c.is_bits and v == .int and c.bits < 128) {
            const n: u7 = @intCast(128 - c.bits);
            const shifted: u128 = @as(u128, @bitCast(v.int)) << n;
            c.value = .{ .int = if (r.p.u.types.isSigned(check.valueType(r.p, ty))) @as(i128, @bitCast(shifted)) >> n else @bitCast(shifted >> n) };
        }
        c.set = true;
        if (!c.shared) return;
        for (cells) |*o| {
            if (o != c and o.shared and o.at < c.at + c.bits and c.at < o.at + o.bits) o.set = false;
        }
    }

    /// The object of a class with a vtable at `a` is there, instead of another member of a union.
    fn begins(r: *Runner, i: u32, a: Address, class: u32) Error!void {
        const u = r.p.u;
        if (!hasTable(u.classOf(class)) or (a.base != .local and a.base != .heap) or a.offset < 0) return;
        const cells = try r.cellsOf(i, a, true);
        const at = @as(u64, @intCast(a.offset)) * 8;
        const own = for (cells) |*c| {
            if (c.at == at and c.ty.sameBare(u.decl(class).ty)) break c;
        } else return;
        own.set = true;
        for (cells) |*o| {
            if (o != own and o.shared and o.at < own.at + own.bits and own.at < o.at + o.bits) o.set = false;
        }
    }

    /// Where member `d` of the object at `a` is.
    fn fieldAt(r: *Runner, a: Address, d: u32) Error!Address {
        const u = r.p.u;
        try layout.layOut(u, u.memberOf(d).?);
        const f = u.fieldOf(d);
        var b = a.plus(f.offset);
        if (f.is_bits) b.bit = @intCast(f.bit);
        return b;
    }

    /// The variable's object, kept for the rest of the program.
    fn objectOf(r: *Runner, i: u32, d: u32) Error!u32 {
        const p = r.p;
        const u = p.u;
        try decls.needInitializer(p, d);
        const x = u.decl(d).*;
        if (x.x != none) return x.x;
        if (x.init == none) return r.fail(i, "the value of this variable is not known here");
        if (r.depth >= max_depth) return r.fail(i, "this constant needs itself");
        const saved = r.*;
        const mark = p.locals.len;
        const heap = p.heap.len;
        r.frame = mark;
        r.self = null;
        r.dest = null;
        r.seek = none;
        r.making = none;
        r.outer = &saved;
        r.function = none;
        r.allocating = false;
        r.depth += 1;
        const at = try r.newLocal(x.loc, d, x.ty);
        try r.init(x.init, at, x.ty);
        const o = try r.keep(i, at.x);
        if (p.heap.len != heap) {
            // The temporaries give back what they have.
            try r.end(i, at.x + 1);
            try memory.allBack(r, i, heap);
        }
        r.drop(mark);
        r.restore(saved);
        u.decl(d).x = o;
        return o;
    }

    /// Copies local `l`, and the temporaries it points to, to where they stay.
    fn keep(r: *Runner, i: u32, l: u32) Error!u32 {
        const p = r.p;
        const u = p.u;
        const x = p.locals.at(l).*;
        if (x.object != none) return x.object;
        const first = try u.constants.addAll(p.cells.items[x.first..][0..x.n]);
        const o = try u.objects.add(.{ .decl = x.decl, .ty = x.ty, .first = first, .n = x.n });
        p.locals.at(l).object = o;
        for (0..x.n) |k| {
            const c = u.constants.at(first + @as(u32, @intCast(k)));
            if (!c.set or c.value != .address) continue;
            if (c.value.address.base == .heap) return r.fail(i, "a pointer to memory from new is no constant");
            if (c.value.address.base != .local) continue;
            var a = c.value.address;
            if (a.x >= p.locals.len or p.locals.at(a.x).serial != a.serial) return r.fail(i, "this constant points to an object that is over");
            const d = p.locals.at(a.x).decl;
            const to = try r.keep(i, a.x);
            a.base = if (d == none) .object else .decl;
            a.x = if (d == none) to else d;
            a.serial = 0;
            c.value = .{ .address = a };
        }
        return o;
    }

    // ---- making objects ----

    /// Gives the object, number or reference of type `ty` at `at` the value of tree `e`; none: it keeps none.
    pub fn init(r: *Runner, e: u32, at: Address, to: Type) Error!void {
        if (e == none) return;
        const t = &r.p.u.types;
        const ty = wide.valueType(t, to);
        switch (t.kind(ty)) {
            .record, .array => return r.make(e, at, ty),
            else => {
                const v = try r.eval(e);
                if (t.isRef(ty) and v != .address) return r.fail(e, "this is no constant");
                return r.store(e, .{ .address = at }, ty, v);
            },
        }
    }

    fn make(r: *Runner, e: u32, at: Address, ty: Type) Error!void {
        const p = r.p;
        const u = p.u;
        try r.step(e);
        const x = u.tree(e).*;
        const part = r.next_part;
        r.next_part = false;
        if (x.flags.dependent) return r.fail(e, "this value depends on a template parameter");
        const instead = switch (x.op) {
            .paren => x.a,
            .default_arg => u.decl(x.a).init,
            .conditional => if (try r.truthOf(x.a)) x.b else x.c,
            else => none,
        };
        if (instead != none) {
            r.next_part = part;
            return r.make(instead, at, ty);
        }
        if (u.types.kind(ty) == .array) return r.makeArray(e, &x, at, ty);
        switch (x.op) {
            .binary => {
                if (x.sub != @backingInt(Kind.comma)) return r.fail(e, "this is no constant");
                _ = try r.eval(x.a);
                return r.make(x.b, at, ty);
            },
            .call => _ = try r.call(e, &x, at),
            .statement_expr => {
                const mark = p.locals.len;
                try r.statements(e, &x);
                try r.make(x.a, at, ty);
                try r.end(e, mark);
            },
            .cast => {
                if (x.sub == @backingInt(unit.CastKind.bit)) {
                    _ = try memory.bitCast(r, e, &x, at);
                    return;
                }
                const from = u.tree(x.a);
                if (!wide.valueType(&u.types, from.ty).sameBare(ty)) return r.fail(e, "this cast in a constant is not supported yet");
                if (from.category != .prvalue) {
                    if (u.options.c and p.folding) {
                        // `(T){ ... }` as the value of a member, and a copy of an object that is const.
                        if (rules.literalValue(p, x.a, ty)) |v| return r.make(v, at, ty);
                        const v = try r.eval(x.a);
                        if (v != .address) return r.fail(e, "this is no constant");
                        return r.copyCells(e, at, v.address, ty);
                    }
                    // The value of an _Atomic object.
                    if (u.types.kind(from.ty) != .atomic) return r.fail(e, "this cast in a constant is not supported yet");
                    const v = try r.eval(x.a);
                    if (v != .address) return r.fail(e, "this is no constant");
                    return r.copyPart(e, false, false, at, v.address, ty, false);
                }
                return r.make(x.a, at, ty);
            },
            .lambda => for (u.list(x.b), 0..) |v, k| {
                const f = u.fieldsOf(x.a)[k];
                try r.init(v, try r.fieldAt(at, f), u.decl(f).ty);
            },
            .braced => return r.makeList(e, &x, at, ty),
            .construct => {
                if (x.a == none) return r.makeAggregate(e, &x, at, ty);
                if (x.flags.alt) try r.clearAs(e, at, ty, part);
                _ = try r.callWith(e, x.a, at, null, x.b, part);
            },
            .throw => _ = try r.eval(e),
            else => return r.fail(e, "an object made this way in a constant is not supported yet"),
        }
    }

    pub fn makeArray(r: *Runner, e: u32, x: *const unit.Tree, at: Address, ty: Type) Error!void {
        const u = r.p.u;
        const of = u.types.node(ty).a;
        const size = (try layout.sizeOf(u, of, x.loc)).size;
        const len: usize = @intCast(u.types.arrayLen(ty));
        switch (x.op) {
            .string => for (0..len) |k| {
                const v: Value = if (k * size < x.b) try r.load(e, .{ .address = .{ .base = .string, .x = e, .offset = @intCast(k * size) } }, of) else .{ .int = 0 };
                try r.store(e, .{ .address = at.plus(k * size) }, of, v);
            },
            .bytes => {
                const inner = number_table.elementOf(u, ty);
                const width = (try layout.sizeOf(u, inner, x.loc)).size;
                for (0..@intCast(len * size / width)) |k| {
                    const v = number_table.valueAt(r.p, x, inner, width, k) orelse try r.eval(x.c);
                    try r.store(e, .{ .address = at.plus(k * width) }, inner, v);
                }
            },
            .braced => {
                const xs = u.list(x.b);
                for (0..len) |k| {
                    const to = at.plus(k * size);
                    if (k < xs.len) try r.init(xs[k], to, of) else if (x.c != none) try r.init(x.c, to, of) else try r.clear(e, to, of);
                }
            },
            else => {
                if (x.category != .prvalue) {
                    // A copy: what a lambda or a structured binding keeps.
                    const from = try r.eval(e);
                    if (from != .address) return r.fail(e, "this is no constant");
                    return r.copyPart(e, false, x.category == .xvalue, at, from.address, ty, false);
                }
                // One constructor for every element.
                if (u.classType(x.ty) == null) return r.fail(e, "an array made this way in a constant is not supported yet");
                for (0..len) |k| try r.make(e, at.plus(k * size), of);
            },
        }
    }

    /// A std::initializer_list: a pointer to an array, and its length or its end.
    fn makeList(r: *Runner, e: u32, x: *const unit.Tree, at: Address, ty: Type) Error!void {
        const p = r.p;
        const u = p.u;
        const class = u.classType(ty).?;
        const of = traits.initializerListOf(p, class) orelse return r.fail(e, "this is no constant");
        const n = u.list(x.b).len;
        const array = try u.types.array(of, n);
        const items = try r.newLocal(x.loc, none, array);
        const size = (try layout.sizeOf(u, of, x.loc)).size;
        for (0..n) |k| try r.init(u.list(x.b)[k], items.plus(k * size), of);
        const fs = u.fieldsOf(class);
        if (fs.len != 2 or u.types.kind(u.decl(fs[0]).ty) != .pointer) return r.fail(e, "std::initializer_list has other members than known here");
        try r.store(e, .{ .address = try r.fieldAt(at, fs[0]) }, u.decl(fs[0]).ty, .{ .address = items });
        const last: Value = if (u.types.kind(u.decl(fs[1]).ty) == .pointer) .{ .address = items.plus(n * size) } else .{ .int = @intCast(n) };
        try r.store(e, .{ .address = try r.fieldAt(at, fs[1]) }, u.decl(fs[1]).ty, last);
    }

    fn makeAggregate(r: *Runner, e: u32, x: *const unit.Tree, at: Address, ty: Type) Error!void {
        const p = r.p;
        const u = p.u;
        const class = u.classType(ty).?;
        const c = u.classOf(class).*;
        const xs = u.list(x.b);
        for (0..c.nbases) |k| {
            const b = u.basesOf(class)[k];
            try r.init(xs[k], at.plus(b.offset), b.ty);
        }
        var given = false;
        for (0..c.nfields) |k| {
            const d = u.fieldsOf(class)[k];
            const v = xs[c.nbases + k];
            if (v == none) continue;
            given = true;
            // A union has one member; the others of a class come in their order below.
            if (c.key == .@"union") try r.init(v, try r.fieldAt(at, d), u.decl(d).ty);
        }
        if (c.key == .@"union") {
            if (given) return;
            for (0..c.nfields) |k| {
                const d = u.fieldsOf(class)[k];
                if (!u.decl(d).init_tokens.empty()) return r.memberDefault(e, d, at);
            }
            return r.clear(e, at, ty);
        }
        for (0..c.nfields) |k| {
            const d = u.fieldsOf(class)[k];
            const v = xs[c.nbases + k];
            if (!isMember(u, d)) continue;
            if (v != none) {
                try r.init(v, try r.fieldAt(at, d), u.decl(d).ty);
            } else if (!u.decl(d).init_tokens.empty()) {
                try r.memberDefault(e, d, at);
            } else try r.clear(e, try r.fieldAt(at, d), u.decl(d).ty);
        }
    }

    /// `int a = 3;` in the class of the object at `at`.
    fn memberDefault(r: *Runner, e: u32, d: u32, at: Address) Error!void {
        const v = try check.fieldDefault(r.p, d, site_.ofList(r.p.u.tree(e)));
        const saved = r.*;
        r.self = at;
        r.making = none;
        r.outer = &saved;
        r.frame = r.p.locals.len;
        try r.init(v, try r.fieldAt(at, d), r.p.u.decl(d).ty);
        r.restore(saved);
    }

    /// Makes everything zero; of a union the first member.
    fn clear(r: *Runner, i: u32, at: Address, ty: Type) Error!void {
        return r.clearAs(i, at, ty, false);
    }
    /// `part`: a base, which leaves its virtual bases to the whole object.
    fn clearAs(r: *Runner, i: u32, at: Address, whole_: Type, part: bool) Error!void {
        const u = r.p.u;
        const ty = wide.valueType(&u.types, whole_);
        switch (u.types.kind(ty)) {
            .array => {
                if (u.types.node(ty).flags.unknown) return;
                const of = u.types.node(ty).a;
                const size = (try layout.sizeOf(u, of, u.tree(i).loc)).size;
                for (0..@intCast(u.types.arrayLen(ty))) |k| try r.clear(i, at.plus(k * size), of);
            },
            .record => {
                const class = u.types.node(ty).b;
                const c = u.classOf(class).*;
                for (0..c.nbases) |k| {
                    const b = u.basesOf(class)[k];
                    if (!b.virtual) try r.clearAs(i, at.plus(b.offset), b.ty, true);
                }
                if (!part) for (0..c.nvbases) |k| {
                    const v = u.extra.items[c.vbases + 3 * k];
                    try r.clearAs(i, at.plus(layout.virtualBase(u, class, v).?), u.decl(v).ty, true);
                };
                for (0..c.nfields) |k| {
                    const d = u.fieldsOf(class)[k];
                    if (!isMember(u, d)) continue;
                    try r.clear(i, try r.fieldAt(at, d), u.decl(d).ty);
                    if (c.key == .@"union") break;
                }
            },
            .vector, .complex => return wide.clear(r, i, at, ty),
            // Its constructor will say what it refers to.
            .lref, .rref => {},
            else => try r.store(i, .{ .address = at }, ty, try r.zero(i, ty)),
        }
    }

    // ---- copying and destroying ----

    fn copyCell(r: *Runner, i: u32, to: Address, from: Address, ty: Type) Error!void {
        const a = (try r.find(i, try r.cellsOf(i, from, false), from, ty)).*;
        if (!a.set) return;
        return r.store(i, .{ .address = to }, ty, a.value);
    }

    /// Copies all cells of an object of type `ty`, also those without a value.
    fn copyCells(r: *Runner, i: u32, to: Address, from: Address, ty: Type) Error!void {
        const p = r.p;
        const source = try r.cellsOf(i, from, false);
        const target = try r.cellsOf(i, to, true);
        const mark = p.cells.len;
        try r.shape(p.u.tree(i).loc, ty, 0, false);
        const n = p.cells.len - mark;
        for (0..n) |k| {
            const c = p.cells.items[mark + k];
            var a = from.plus(c.at / 8);
            var b = to.plus(c.at / 8);
            a.bit = @intCast(c.at % 8);
            b.bit = a.bit;
            const x = try r.find(i, source, a, c.ty);
            const y = try r.find(i, target, b, c.ty);
            y.value = x.value;
            y.set = x.set;
        }
        p.cells.len = mark;
    }

    /// `n` bytes from `from` to `to`, which may overlap: whole numbers and pointers, each to one of its type.
    fn moveBytes(r: *Runner, i: u32, to: Address, from: Address, n: u64) Error!void {
        const target = try r.cellsOf(i, to, true);
        if (to.offset < 0 or target.len == 0) return r.fail(i, "this is outside of the object");
        const low = @as(u64, @intCast(to.offset)) * 8;
        const high = low + n * 8;
        var first: usize = 0;
        while (first < target.len and target[first].at < low) first += 1;
        var last = first;
        while (last < target.len and target[last].at < high) last += 1;
        if (first != 0 and target[first - 1].at + target[first - 1].bits > low) return r.fail(i, "a part of a number is copied");
        if (last == first) return r.fail(i, "this is outside of the object");
        if (target[last - 1].at + target[last - 1].bits > high) return r.fail(i, "a part of a number is copied");
        if (last == target.len) {
            // Behind the last one is at most what fills the object up.
            var widest: u64 = 8;
            for (target) |c| widest = @max(widest, c.bits);
            if (high > std.mem.alignForward(u64, target[last - 1].at + target[last - 1].bits, std.math.ceilPowerOfTwoAssert(u64, widest))) return r.fail(i, "this is outside of the object");
        }
        const back = to.sameObject(from) and to.offset > from.offset;
        for (0..last - first) |k| {
            try r.step(i);
            const y = &target[if (back) last - 1 - k else first + k];
            var a = from.plus((y.at - low) / 8);
            a.bit = @intCast(y.at % 8);
            if (a.base == .string or a.base == .decl) {
                y.value = try r.load(i, .{ .address = a }, y.ty);
                y.set = true;
                continue;
            }
            const x = (try r.find(i, try r.cellsOf(i, a, false), a, y.ty)).*;
            y.value = x.value;
            y.set = x.set;
        }
    }

    /// The copying or moving constructor or assignment `f`, from an object that is there.
    fn copyWith(r: *Runner, i: u32, f: u32, to: Address, from: Address, part: bool) Error!void {
        const p = r.p;
        const u = p.u;
        const x = u.funcOf(f).*;
        const class = u.memberOf(f).?;
        const c = u.classOf(class).*;
        if (x.deleted) return r.fail(i, "an object is copied whose copying is deleted");
        const first = u.types.params_of(u.decl(f).ty)[0];
        if (!x.synthesized) {
            if (x.nparams != 1) return r.fail(i, "a copy constructor with more parameters in a constant is not supported yet");
            const start = p.locals.len;
            const l = try r.newLocal(u.tree(i).loc, none, first);
            if (u.types.isRef(first)) {
                try r.store(i, .{ .address = l }, first, .{ .address = from });
            } else return r.fail(i, "an assignment by value of a member in a constant is not supported yet");
            _ = try r.invoke(i, f, to, null, start, &.{l.x}, part);
            return;
        }
        if (x.trivial or c.key == .@"union") return r.copyCells(i, to, from, u.decl(class).ty);
        if (!u.decl(f).flags.constexpr) return p.failAt(u.tree(i).loc, "copying a '{s}' is not constexpr", u.decl(class).name);
        const moves = u.types.kind(first) == .rref;
        const assigns = x.role != .constructor;
        _ = try layout.sizeOf(u, u.decl(class).ty, u.tree(i).loc);
        if (c.nvbases != 0 and !assigns and !part) {
            const mark = u.stack.len;
            defer u.stack.len = mark;
            try layout.makeOrder(u, class, mark);
            for (0..u.stack.len - mark) |k| {
                const v = u.stack.items[mark + k];
                try r.copyPart(i, false, moves, try memory.reach(r, i, to, class, v), try memory.reach(r, i, from, class, v), u.decl(v).ty, true);
            }
        }
        for (0..c.nbases) |k| {
            const b = u.basesOf(class)[k];
            // An assignment does it for virtual ones too, as often as they come.
            if (!b.virtual) {
                try r.copyPart(i, assigns, moves, to.plus(b.offset), from.plus(b.offset), b.ty, true);
            } else if (assigns) try r.copyPart(i, true, moves, try memory.reach(r, i, to, class, b.class), try memory.reach(r, i, from, class, b.class), b.ty, true);
        }
        for (0..c.nfields) |k| {
            const d = u.fieldsOf(class)[k];
            if (isMember(u, d)) try r.copyPart(i, assigns, moves, try r.fieldAt(to, d), try r.fieldAt(from, d), u.decl(d).ty, false);
        }
        if (!assigns) try r.begins(i, to, class);
    }
    fn copyPart(r: *Runner, i: u32, assigns: bool, moves: bool, to: Address, from: Address, whole_: Type, part: bool) Error!void {
        const u = r.p.u;
        const ty = wide.valueType(&u.types, whole_);
        switch (u.types.kind(ty)) {
            .array => {
                const of = u.types.node(ty).a;
                if (u.classType(u.types.cvOf(ty)) == null) return r.copyCells(i, to, from, ty);
                const size = (try layout.sizeOf(u, of, u.tree(i).loc)).size;
                for (0..@intCast(u.types.arrayLen(ty))) |k| try r.copyPart(i, assigns, moves, to.plus(k * size), from.plus(k * size), of, false);
            },
            .record => {
                const m = moves and !ty.is_const;
                const which: classes.Which = if (assigns) (if (m) .move_assignment else .copy_assignment) else if (m) .move_constructor else .copy_constructor;
                const f = try classes.special(r.p, u.types.node(ty).b, which);
                if (f == none) return r.fail(i, "a part of this object cannot be copied");
                return r.copyWith(i, f, to, from, part);
            },
            .vector, .complex => return r.copyCells(i, to, from, ty),
            else => return r.copyCell(i, to, from, ty),
        }
    }

    fn hasDestructor(r: *const Runner, ty: Type) bool {
        const u = r.p.u;
        const c = u.classType(u.types.cvOf(ty)) orelse return false;
        // The program destroys what is in an unnamed union itself.
        if (u.decl(c).flags.anonymous and u.classOf(c).key == .@"union") return false;
        return u.classOf(c).complete and !u.classOf(c).trivial_destructor;
    }

    /// `part`: a base, which leaves its virtual bases to the whole object.
    pub fn destroy(r: *Runner, i: u32, at: Address, ty: Type, part: bool) Error!void {
        const p = r.p;
        const u = p.u;
        if (!r.hasDestructor(ty)) return;
        if (u.types.kind(ty) == .array) {
            const of = u.types.node(ty).a;
            const size = (try layout.sizeOf(u, of, u.tree(i).loc)).size;
            var k: usize = @intCast(u.types.arrayLen(ty));
            while (k != 0) {
                k -= 1;
                try r.destroy(i, at.plus(k * size), of, false);
            }
            return;
        }
        const class = u.classType(ty).?;
        const c = u.classOf(class).*;
        const f = try classes.special(p, class, .destructor);
        if (f == none) return;
        if (!u.decl(f).flags.constexpr) return p.failAt(u.tree(i).loc, "the destructor of '{s}' is not constexpr", u.decl(class).name);
        if (!u.funcOf(f).synthesized) _ = try r.invoke(i, f, at, null, p.locals.len, &.{}, part);
        if (c.key == .@"union") return;
        var k = c.nfields;
        while (k != 0) {
            k -= 1;
            const d = u.fieldsOf(class)[k];
            if (isMember(u, d)) try r.destroy(i, try r.fieldAt(at, d), u.decl(d).ty, false);
        }
        k = c.nbases;
        while (k != 0) {
            k -= 1;
            const b = u.basesOf(class)[k];
            if (!b.virtual) try r.destroy(i, at.plus(b.offset), b.ty, true);
        }
        if (part or c.nvbases == 0) return;
        const mark = u.stack.len;
        defer u.stack.len = mark;
        try layout.makeOrder(u, class, mark);
        var n = u.stack.len;
        while (n != mark) {
            n -= 1;
            const v = u.stack.items[n];
            try r.destroy(i, at.plus(layout.virtualBase(u, class, v) orelse return r.fail(i, "this is no constant")), u.decl(v).ty, true);
        }
    }

    // ---- expressions ----

    /// The value, or for an lvalue where it is. A prvalue of class or array type is made as a
    /// temporary: then where that is.
    pub fn eval(r: *Runner, i: u32) Error!Value {
        const p = r.p;
        const u = p.u;
        try r.step(i);
        var t = u.tree(i).*;
        if (t.flags.dependent) return r.fail(i, "this value depends on a template parameter");
        if (t.category == .prvalue) t.ty = wide.valueType(&u.types, t.ty);
        if (t.op == .postfix or (t.op == .assign and t.category == .prvalue)) if (u.types.kind(u.tree(t.a).ty) == .atomic) return r.fail(i, "changing an _Atomic object in a constant is not supported yet");
        const is_object = u.types.kind(t.ty) == .record or u.types.kind(t.ty) == .array;
        if (is_object and t.category == .prvalue and t.op != .paren and t.op != .throw) {
            const at = try r.newLocal(t.loc, none, t.ty);
            try r.make(i, at, t.ty);
            return .{ .address = at };
        }
        if (t.category == .prvalue and vectors.isWide(&u.types, t.ty) and t.op != .paren and t.op != .throw) {
            const at = try r.newLocal(t.loc, none, t.ty.bare());
            try wide.make(r, i, &t, at);
            return .{ .address = at };
        }
        switch (t.op) {
            .int => return .{ .int = wrap(p, t.ty, @bitCast(exprs.integerOf(&t))) },
            .real => return .{ .real = u.reals.at(t.a).* },
            .null_ptr => return .{ .address = .{} },
            .label_address => return .{ .address = .{ .offset = u.decl(t.a).x } },
            .string => return .{ .address = .{ .base = .string, .x = i } },
            .paren => return r.eval(t.a),
            .name => return r.name(i, t.a),
            .member => {
                if (t.flags.set) return r.fail(i, "this is no constant");
                // Of a static member the object says nothing.
                if (u.decl(t.b).kind != .field) return r.name(i, t.b);
                const o = try r.eval(t.a);
                if (o != .address) return r.fail(i, "this is no constant");
                // `(size_t)&((T *)0)->x` only counts; nothing is read there.
                if (o.address.isNull() and !((u.options.c or p.folding) and !u.types.isRef(u.decl(t.b).ty))) return r.fail(i, "a null pointer is followed");
                return r.fieldOf(i, o.address, t.b);
            },
            .unary => return r.unary(i, &t),
            .postfix => {
                const ty = u.tree(t.a).ty;
                const at = try r.eval(t.a);
                const old = try r.load(t.a, at, ty);
                if (vectors.isWide(&u.types, ty)) {
                    // What was read is a copy.
                    try wide.step(r, i, at.address, ty, t.sub == @backingInt(Kind.plus_plus));
                    return old;
                }
                try r.store(i, at, ty, try r.stepped(i, old, ty, t.sub == @backingInt(Kind.plus_plus)));
                return old;
            },
            .binary => return r.binary(i, &t),
            .index => return wide.index(r, i, &t),
            .assign => {
                const v = try r.eval(t.b);
                const at = try r.eval(t.a);
                const k: Kind = @fromBackingInt(t.sub);
                const ty = u.tree(t.a).ty;
                if (k == .equal) {
                    try r.store(i, at, ty, v);
                    return at;
                }
                if (vectors.isWide(&u.types, ty)) {
                    try wide.assign(r, i, &t, compound(k), at, v);
                    return at;
                }
                // check.sig left the common type in `c`.
                const old = try r.load(t.a, at, ty);
                const common: Type = .of(t.c);
                const x = if (u.types.kind(ty) == .pointer) old else try r.convert(i, old, ty, common);
                const y = try r.arithmetic(i, compound(k), x, v, common, common);
                try r.store(i, at, ty, if (u.types.kind(ty) == .pointer) y else try r.convert(i, y, common, ty));
                return at;
            },
            .conditional => return r.eval(if (try r.truthOf(t.a)) t.b else t.c),
            .cast => return r.cast(i, &t),
            .materialize => {
                const v = try r.eval(t.a);
                const ty = u.tree(t.a).ty;
                // Classes and arrays are somewhere already.
                if (wide.isObject(&u.types, ty)) return v;
                const at = try r.newLocal(t.loc, none, ty);
                try r.store(i, .{ .address = at }, ty, v);
                return .{ .address = at };
            },
            .record => return .{ .address = .{ .base = .record, .x = t.a } },
            .block_literal => return if (blocks.isGlobal(u, t.a)) .{ .address = .{ .base = .record, .x = try u.record(.block_literal, t.a, 0) } } else r.fail(i, "a block that captures something is no constant"),
            .compound_literal => return if (u.decl(t.a).flags.static) .{ .address = .{ .base = .decl, .x = t.a } } else r.fail(i, "this is no constant"),
            .default_arg => return r.eval(u.decl(t.a).init),
            .call => return r.call(i, &t, null),
            // Of type void: an empty pack over a comma.
            .construct => return .nothing,
            .pseudo_destroy => {
                _ = try r.eval(t.a);
                return .nothing;
            },
            .throw => return r.fail(i, "an exception is thrown while a constant is computed"),
            .this => return if (r.self) |a| .{ .address = a } else r.fail(i, "'this' is no constant"),
            // Of an expression it may be another one each time.
            .type_id => return if (t.b == none) .{ .address = .{ .base = .type_info, .x = t.a } } else r.fail(i, "this is no constant"),
            .new => return memory.new(r, i, &t),
            .delete => return memory.delete(r, i, &t),
            .statement_expr => {
                const mark = p.locals.len;
                try r.statements(i, &t);
                const v: Value = if (t.a == none) .nothing else try r.eval(t.a);
                // A vector is somewhere among them, until the whole expression ends.
                if (!vectors.isWide(&u.types, t.ty)) try r.end(i, mark);
                return v;
            },
            else => return r.fail(i, "this is no constant"),
        }
    }

    /// Member `d` of the object at `a`, or what it refers to.
    fn fieldOf(r: *Runner, i: u32, a: Address, d: u32) Error!Value {
        const at: Value = .{ .address = try r.fieldAt(a, d) };
        const ty = r.p.u.decl(d).ty;
        return if (r.p.u.types.isRef(ty)) r.load(i, at, ty) else at;
    }

    fn name(r: *Runner, i: u32, d: u32) Error!Value {
        const p = r.p;
        const u = p.u;
        const x = u.decl(d).*;
        switch (x.kind) {
            .enumerator => {
                const bits: u128 = x.a | (@as(u64, x.b) << 32);
                return .{ .int = wrap(p, x.ty, @bitCast(bits)) };
            },
            // A field alone: for a pointer to it.
            .function, .field => return .{ .address = .{ .base = .decl, .x = d } },
            .variable, .parameter => {
                // Of the function being run.
                var k = p.locals.len;
                while (k > r.frame) {
                    k -= 1;
                    const l = p.locals.at(k);
                    if (l.decl != d) continue;
                    const at: Value = .{ .address = .{ .base = .local, .x = k, .serial = l.serial } };
                    // A reference is what it refers to.
                    return if (u.types.isRef(x.ty)) r.load(i, at, x.ty) else at;
                }
                if (x.kind == .parameter) return r.fail(i, "a parameter is no constant");
                if (x.flags.thread_local and !x.flags.constexpr) return r.fail(i, "a thread_local variable is another one in every thread");
                if (u.types.isRef(x.ty)) {
                    try decls.needInitializer(p, d);
                    const from = u.decl(d).init;
                    if (from == none) return r.fail(i, "this reference is no constant");
                    return r.outside(i, from);
                }
                return .{ .address = .{ .base = .decl, .x = d } };
            },
            .binding => {
                const o = try r.name(i, x.a);
                if (x.b == bindings.by_reference) return o;
                if (o != .address) return r.fail(i, "this is no constant");
                const ty = u.types.deref(u.decl(x.a).ty);
                if (u.types.kind(ty) == .array) {
                    const size = (try layout.sizeOf(u, u.types.node(ty).a, x.loc)).size;
                    return .{ .address = o.address.plus(x.b * size) };
                }
                const class = u.classType(ty) orelse return r.fail(i, "this is no constant");
                const from = bindings.holder(u, class);
                const f = bindings.memberOf(u, from, x.b) orelse return r.fail(i, "this is no constant");
                return r.fieldOf(i, try memory.reach(r, i, o.address, class, from), f);
            },
            else => return r.fail(i, "this is no constant"),
        }
    }

    pub fn zero(r: *Runner, i: u32, ty: Type) Error!Value {
        const t = &r.p.u.types;
        if (t.isFloat(ty)) return .{ .real = 0 };
        if (t.isInteger(ty) or t.kind(ty) == .enum_) return .{ .int = 0 };
        if (t.kind(ty) == .pointer or t.kind(ty) == .nullptr or t.kind(ty) == .member_ptr) return .{ .address = .{} };
        return r.fail(i, "this type in a constant is not supported yet");
    }

    pub fn truthOf(r: *Runner, i: u32) Error!bool {
        const v = try r.eval(i);
        return switch (v) {
            .int => |x| x != 0,
            .address => |a| if (mayBeMissing(r.p.u, a)) r.fail(i, "whether this weak symbol is there is known only when the program runs") else !a.isNull() or a.offset != 0,
            else => r.fail(i, "this is no constant"),
        };
    }

    fn stepped(r: *Runner, i: u32, v: Value, ty: Type, up: bool) Error!Value {
        return switch (v) {
            .int => |x| blk: {
                const y, const over = if (up) @addWithOverflow(x, 1) else @subWithOverflow(x, 1);
                if (over != 0 and !isUnsigned128(r.p, ty)) break :blk r.fail(i, "this overflows");
                break :blk r.whole(i, ty, y);
            },
            .real => |x| .{ .real = r.round(ty, if (up) x + 1 else x - 1) },
            .address => |a| blk: {
                const size: i64 = @intCast((try layout.sizeOf(r.p.u, r.p.u.types.pointee(ty), r.p.u.tree(i).loc)).size);
                var b = a;
                b.offset +|= if (up) size else -size;
                break :blk .{ .address = b };
            },
            .nothing => r.fail(i, "this is no constant"),
        };
    }

    /// The result of an operation on integers: outside of a signed type it is no constant.
    pub fn whole(r: *Runner, i: u32, ty: Type, x: i128) Error!Value {
        const y = wrap(r.p, ty, x);
        const v = check.valueType(r.p, ty);
        // In C it is only a bad idea: the value is what the processor gives.
        if (r.p.u.types.isSigned(v) and y != x and r.p.u.types.rank(v) >= 4 and !r.p.u.options.c) return r.fail(i, "this overflows");
        return .{ .int = y };
    }

    pub fn round(r: *const Runner, ty: Type, x: f128) f128 {
        return switch (r.p.u.types.kind(ty)) {
            .fp16, .float16 => @floatCast(@as(f16, @floatCast(x))),
            .float => @floatCast(@as(f32, @floatCast(x))),
            .double => if (r.p.u.target.doubleSize() == 4) @floatCast(@as(f32, @floatCast(x))) else @floatCast(@as(f64, @floatCast(x))),
            .ldouble => switch (r.p.u.target.longDoubleBits()) {
                32 => @floatCast(@as(f32, @floatCast(x))),
                64 => @floatCast(@as(f64, @floatCast(x))),
                80 => @floatCast(@as(f80, @floatCast(x))),
                else => if (r.p.u.target.twoDoubles()) blk: {
                    const high: f64 = @floatCast(x);
                    if (!std.math.isFinite(high)) break :blk high;
                    break :blk @as(f128, high) + @as(f64, @floatCast(x - high));
                } else x,
            },
            else => x,
        };
    }

    fn unary(r: *Runner, i: u32, t: *const unit.Tree) Error!Value {
        const u = r.p.u;
        const k: Kind = @fromBackingInt(t.sub);
        const v = try r.eval(t.a);
        switch (k) {
            .kw___real__, .kw___imag__ => return wide.half(r, i, t, v),
            .plus => return v,
            .minus => return switch (v) {
                .int => |x| r.whole(i, t.ty, -%x),
                .real => |x| .{ .real = -x },
                else => r.fail(i, "this is no constant"),
            },
            .tilde => return if (v == .int) .{ .int = wrap(r.p, t.ty, ~v.int) } else r.fail(i, "this is no constant"),
            .bang => return if (v == .int) .{ .int = @intFromBool(v.int == 0) } else r.fail(i, "this is no constant"),
            // Between a pointer's value and an lvalue's place there is no difference here.
            .amp, .star => return if (v == .address) v else r.fail(i, "this is no constant"),
            .plus_plus, .minus_minus => {
                const ty = u.tree(t.a).ty;
                if (u.types.kind(ty) == .atomic) return r.fail(i, "changing an _Atomic object in a constant is not supported yet");
                if (vectors.isWide(&u.types, ty)) {
                    if (v != .address) return r.fail(i, "this is no constant");
                    try wide.step(r, i, v.address, ty, k == .plus_plus);
                    return v;
                }
                const old = try r.load(t.a, v, ty);
                try r.store(i, v, ty, try r.stepped(i, old, ty, k == .plus_plus));
                return v;
            },
            else => return r.fail(i, "this is no constant"),
        }
    }

    fn compound(k: Kind) Kind {
        return switch (k) {
            .plus_equal => .plus,
            .minus_equal => .minus,
            .star_equal => .star,
            .slash_equal => .slash,
            .percent_equal => .percent,
            .caret_equal => .caret,
            .amp_equal => .amp,
            .pipe_equal => .pipe,
            .less_less_equal => .less_less,
            else => .greater_greater,
        };
    }

    fn binary(r: *Runner, i: u32, t: *const unit.Tree) Error!Value {
        const u = r.p.u;
        const k: Kind = @fromBackingInt(t.sub);
        switch (k) {
            .comma => {
                _ = try r.eval(t.a);
                return r.eval(t.b);
            },
            .amp_amp => return .{ .int = @intFromBool(try r.truthOf(t.a) and try r.truthOf(t.b)) },
            .pipe_pipe => return .{ .int = @intFromBool(try r.truthOf(t.a) or try r.truthOf(t.b)) },
            .dot_star, .arrow_star => {
                const o = try r.eval(t.a);
                const m = try r.eval(t.b);
                if (o != .address or m != .address or o.address.isNull() or m.address.isNull()) return r.fail(i, "a null pointer is followed");
                const d = m.address.x;
                if (u.decl(d).kind != .field) return r.fail(i, "this is no constant");
                // The object has been brought to the class of the pointer; the member may be in a base of it.
                const a = try memory.reach(r, i, o.address, u.classType(u.types.memberClass(u.tree(t.b).ty)).?, u.memberOf(d).?);
                return r.fieldOf(i, a, d);
            },
            else => {},
        }
        const a = try r.eval(t.a);
        const b = try r.eval(t.b);
        const ta = u.tree(t.a).ty;
        const tb = u.tree(t.b).ty;
        // Of vectors the result is one too, and not computed here.
        if (vectors.isWide(&u.types, ta) or vectors.isWide(&u.types, tb)) return .{ .int = @intFromBool(try wide.same(r, i, a, ta, b, tb) == (k == .equal_equal)) };
        return r.arithmetic(i, k, a, b, ta, t.ty);
    }

    /// Both sides have been brought to one type, `ty`, except in shifts and with pointers.
    pub fn arithmetic(r: *Runner, i: u32, k: Kind, a: Value, b: Value, ty: Type, result: Type) Error!Value {
        const p = r.p;
        const u = p.u;
        if (a == .address or b == .address) {
            if (u.types.isInteger(ty) or u.types.kind(ty) == .enum_) return r.linked(i, k, a, b, result);
            return r.pointers(i, k, a, b, ty);
        }
        if (a == .real and b == .real) {
            const x = a.real;
            const y = b.real;
            const v: f128 = switch (k) {
                .plus => x + y,
                .minus => x - y,
                .star => x * y,
                // Static data has what the processor gives: infinity, or no number.
                .slash => if (y == 0 and !p.folding) return r.fail(i, "a division by zero") else x / y,
                .equal_equal => return .{ .int = @intFromBool(x == y) },
                .bang_equal => return .{ .int = @intFromBool(x != y) },
                .less => return .{ .int = @intFromBool(x < y) },
                .less_equal => return .{ .int = @intFromBool(x <= y) },
                .greater => return .{ .int = @intFromBool(x > y) },
                .greater_equal => return .{ .int = @intFromBool(x >= y) },
                else => return r.fail(i, "this is no constant"),
            };
            return .{ .real = r.round(result, v) };
        }
        if (a != .int or b != .int) return r.fail(i, "this is no constant");
        const x = a.int;
        const y = b.int;
        const big = isUnsigned128(p, ty);
        const ux: u128 = @bitCast(x);
        const uy: u128 = @bitCast(y);
        switch (k) {
            .equal_equal => return .{ .int = @intFromBool(x == y) },
            .bang_equal => return .{ .int = @intFromBool(x != y) },
            .less => return .{ .int = @intFromBool(if (big) ux < uy else x < y) },
            .less_equal => return .{ .int = @intFromBool(if (big) ux <= uy else x <= y) },
            .greater => return .{ .int = @intFromBool(if (big) ux > uy else x > y) },
            .greater_equal => return .{ .int = @intFromBool(if (big) ux >= uy else x >= y) },
            .amp => return .{ .int = wrap(p, result, x & y) },
            .pipe => return .{ .int = wrap(p, result, x | y) },
            .caret => return .{ .int = wrap(p, result, x ^ y) },
            .slash, .percent => {
                if (y == 0) return r.fail(i, "a division by zero");
                if (big) return .{ .int = @bitCast(if (k == .slash) ux / uy else ux % uy) };
                if (y == -1) return if (k == .slash) r.whole(i, result, -%x) else .{ .int = 0 };
                return .{ .int = if (k == .slash) @divTrunc(x, y) else @rem(x, y) };
            },
            .less_less, .greater_greater => {
                const bits = u.types.intBits(check.valueType(p, result));
                const far = y < 0 or y >= bits;
                // As Clang has it in static data of C.
                if (far and !(u.options.c and p.folding and std.math.isPowerOfTwo(bits))) return r.fail(i, "a shift by more bits than the number has");
                const n: u7 = @intCast(if (far) y & (bits - 1) else y);
                if (k == .less_less) return .{ .int = wrap(p, result, @bitCast(ux << n)) };
                return .{ .int = if (isUnsigned128(p, result)) @bitCast(ux >> n) else x >> n };
            },
            .plus, .minus, .star => {
                const signed128 = u.types.intBits(check.valueType(p, result)) == 128 and !isUnsigned128(p, result);
                const v, const over = switch (k) {
                    .plus => @addWithOverflow(x, y),
                    .minus => @subWithOverflow(x, y),
                    else => @mulWithOverflow(x, y),
                };
                // Products of two 64-bit unsigned numbers do not fit i128, but wrap right.
                if (over != 0 and signed128) return r.fail(i, "this overflows");
                return r.whole(i, result, v);
            },
            else => return r.fail(i, "this is no constant"),
        }
    }

    /// `a` and `b` are integers, and at least one is an address: see `folded`.
    fn linked(r: *Runner, i: u32, k: Kind, a: Value, b: Value, result: Type) Error!Value {
        const p = r.p;
        const t = &p.u.types;
        if (a == .address and b == .address) {
            if (!a.address.sameObject(b.address)) return r.fail(i, "how far apart these addresses are is no constant");
            const x = a.address.offset;
            const y = b.address.offset;
            return .{ .int = switch (k) {
                .minus => wrap(p, result, @as(i128, x) - y),
                .caret => if (x == y) 0 else return r.fail(i, "this is no constant"),
                .equal_equal => @intFromBool(x == y),
                .bang_equal => @intFromBool(x != y),
                .less => @intFromBool(x < y),
                .less_equal => @intFromBool(x <= y),
                .greater => @intFromBool(x > y),
                .greater_equal => @intFromBool(x >= y),
                else => return r.fail(i, "this is no constant"),
            } };
        }
        const at = if (a == .address) a.address else b.address;
        const other = if (a == .address) b else a;
        if (other != .int) return r.fail(i, "this is no constant");
        const n: i64 = @truncate(wrap(p, t.differenceType(), other.int));
        var x = at;
        switch (k) {
            .plus => x.offset +%= n,
            .minus => if (a == .address) {
                x.offset -%= n;
            } else return r.fail(i, "this is no constant"),
            .pipe, .caret => if (n != 0) return r.fail(i, "the bits of an address are no constant"),
            .star => if (n != 1) return r.fail(i, "this is no constant"),
            .equal_equal, .bang_equal => {
                if (n != 0 or at.offset != 0) return r.fail(i, "this is no constant");
                if (mayBeMissing(p.u, at)) return r.fail(i, "whether this weak symbol is there is known only when the program runs");
                return .{ .int = @intFromBool(k == .bang_equal) };
            },
            else => return r.fail(i, "this is no constant"),
        }
        return .{ .address = x };
    }

    fn pointers(r: *Runner, i: u32, k: Kind, a: Value, b: Value, ty: Type) Error!Value {
        const u = r.p.u;
        const where = u.tree(i).loc;
        if (a == .address and b == .address) {
            const x = a.address;
            const y = b.address;
            const same = x.sameObject(y);
            switch (k) {
                .equal_equal, .bang_equal => {
                    if ((x.isNull() and mayBeMissing(u, y)) or (y.isNull() and mayBeMissing(u, x))) return r.fail(i, "whether this weak symbol is there is known only when the program runs");
                    const equal = same and x.offset == y.offset;
                    return .{ .int = @intFromBool(equal == (k == .equal_equal)) };
                },
                else => {},
            }
            if (!same) return r.fail(i, "pointers into different objects have no order");
            switch (k) {
                .less => return .{ .int = @intFromBool(x.offset < y.offset) },
                .less_equal => return .{ .int = @intFromBool(x.offset <= y.offset) },
                .greater => return .{ .int = @intFromBool(x.offset > y.offset) },
                .greater_equal => return .{ .int = @intFromBool(x.offset >= y.offset) },
                .minus => {
                    const size: i64 = @intCast((try layout.sizeOf(u, u.types.pointee(ty), where)).size);
                    return .{ .int = @divTrunc(x.offset -| y.offset, @max(size, 1)) };
                },
                else => return r.fail(i, "this is no constant"),
            }
        }
        // `n + p`: check.sig puts the pointer first.
        if (a != .address or b != .int) return r.fail(i, "this is no constant");
        const size: i64 = @intCast((try layout.sizeOf(u, u.types.pointee(ty), where)).size);
        if (b.int > 1 << 40 or b.int < -(1 << 40) or size > 1 << 20) return r.fail(i, "this is outside of the object");
        var x = a.address;
        const n = @as(i64, @intCast(b.int)) * size;
        x.offset +|= if (k == .plus) n else if (k == .minus) -n else return r.fail(i, "this is no constant");
        return .{ .address = x };
    }

    pub fn convert(r: *Runner, i: u32, v: Value, from_: Type, to_: Type) Error!Value {
        const p = r.p;
        const u = p.u;
        const t = &u.types;
        const from = t.valueOf(from_);
        const to = t.valueOf(to_);
        const stored = t.unatomic(to_);
        if (t.kind(stored) == .other_pointer) {
            var x = try r.convert(i, v, from, to);
            if (x != .address) return x;
            if (!x.address.isNull()) return r.fail(i, "an address in a constant pointer of another width is not supported");
            const low: u32 = @truncate(@as(u64, @bitCast(x.address.offset)));
            x.address.offset = if (t.node(stored).flags.unsigned) low else @as(i32, @bitCast(low));
            return x;
        }
        if (from.sameBare(to)) return v;
        if (t.kind(to) == .void) return .nothing;
        if (vectors.isWide(t, from)) return wide.number(r, i, v, from, to);
        const integral = t.isInteger(to) or t.kind(to) == .enum_;
        switch (v) {
            .int => |x| {
                if (integral) return .{ .int = wrap(p, to, x) };
                if (t.isFloat(to)) {
                    const y: f128 = if (isUnsigned128(p, from)) @floatFromInt(@as(u128, @bitCast(x))) else @floatFromInt(x);
                    return .{ .real = r.round(to, y) };
                }
                if ((t.kind(to) == .pointer or t.kind(to) == .nullptr) and x == 0) return .{ .address = .{} };
            },
            .real => |x| {
                if (t.isFloat(to)) return .{ .real = r.round(to, x) };
                if (t.kind(to) == .bool) return .{ .int = @intFromBool(x != 0) };
                if (integral) {
                    const y = @trunc(x);
                    if (u.options.c and p.folding) return .{ .int = nearest(p, to, y) };
                    if (!(y > -0x1p127 and y < 0x1p127)) return r.fail(i, "this number is out of range");
                    const n: i128 = @intFromFloat(y);
                    if (wrap(p, to, n) != n) return r.fail(i, "this number is out of range");
                    return .{ .int = n };
                }
            },
            .address => |a| {
                if (t.kind(to) == .bool and mayBeMissing(u, a)) return r.fail(i, "whether this weak symbol is there is known only when the program runs");
                if (t.kind(to) == .bool) return .{ .int = @intFromBool(!a.isNull() or a.offset != 0) };
                if (t.kind(to) == .pointer or t.kind(to) == .nullptr or t.kind(to) == .member_ptr) return v;
            },
            .nothing => {},
        }
        return r.fail(i, "this conversion in a constant is not supported");
    }

    /// The number of type `ty` next to `x`, a whole one; 0 for what is no number.
    fn nearest(p: *const Parser, ty: Type, x: f128) i128 {
        const v = check.valueType(p, ty);
        const signed = p.u.types.isSigned(v);
        const bits: u8 = @intCast(@min(p.u.types.intBits(v) - @intFromBool(signed), 127));
        const high = @as(i128, @intCast((@as(u128, 1) << @intCast(bits)) - 1));
        const low = if (signed) -high - 1 else 0;
        if (std.math.isNan(x)) return 0;
        if (x >= @as(f128, @floatFromInt(high))) return high;
        if (x <= @as(f128, @floatFromInt(low))) return low;
        return @intFromFloat(x);
    }

    fn cast(r: *Runner, i: u32, t: *const unit.Tree) Error!Value {
        const u = r.p.u;
        if (t.sub == @backingInt(unit.CastKind.bit)) return memory.bitCast(r, i, t, null);
        const from = u.tree(t.a);
        const v = try r.eval(t.a);
        if ((r.p.folding or u.options.c) and from.category == .prvalue and t.category == .prvalue) {
            if (try r.folded(v, from.ty, t.ty, t.sub == @backingInt(unit.CastKind.reinterpret))) |x| return x;
        }
        if (t.sub == @backingInt(unit.CastKind.reinterpret) or t.sub == @backingInt(unit.CastKind.dynamic)) return r.fail(i, "this cast is not allowed in a constant");
        if (u.types.kind(t.ty) == .void) return .nothing;
        // Arrays and functions become pointers.
        const k = u.types.kind(from.ty);
        if (t.category == .prvalue and (k == .array or k == .func)) return v;
        if (from.category == .prvalue and t.category == .prvalue) {
            if (k == .pointer and v == .address and u.types.kind(t.ty) == .pointer) try memory.typed(r, i, v.address, u.types.pointee(t.ty));
            if (k == .pointer and u.types.kind(t.ty) == .pointer) return r.moved(i, v, u.types.pointee(from.ty), u.types.pointee(t.ty));
            return r.convert(i, v, from.ty, t.ty);
        }
        // Lvalues stay where they are, or give their value.
        if (t.category != .prvalue) return r.moved(i, v, from.ty, t.ty);
        if (r.p.folding and u.options.c) if (rules.literalValue(r.p, t.a, from.ty)) |e| return r.convert(i, try r.eval(e), from.ty, t.ty);
        return r.convert(i, try r.load(t.a, v, from.ty), from.ty, t.ty);
    }

    /// The casts between numbers and pointers that need no code: `(void *)-1`, `(long)(void *)1`,
    /// and with `again` those from one pointer to another. Null: another cast.
    ///
    /// An address may also be an integer as wide as a pointer, but only in static data, `Parser.folding`:
    /// there the linker writes it. It stays an `address` then, and `linked` computes with it.
    fn folded(r: *Runner, v: Value, from: Type, to: Type, again: bool) Error!?Value {
        const p = r.p;
        const t = &p.u.types;
        const pointer = t.kind(to) == .pointer;
        switch (v) {
            .int => |x| {
                if (!pointer or !(t.isInteger(from) or t.kind(from) == .enum_)) return null;
                return .{ .address = .{ .offset = @truncate(wrap(p, t.differenceType(), x)) } };
            },
            .address => |a| {
                const number = t.isInteger(from) or t.kind(from) == .enum_;
                if (t.kind(from) != .pointer and !number) return null;
                if (pointer) return if (again or number) v else null;
                if (t.kind(to) == .bool or !(t.isInteger(to) or t.kind(to) == .enum_)) return null;
                if (!a.isNull()) {
                    // What it is is known to the linker only.
                    return if (p.folding and t.intBits(check.valueType(p, to)) == @as(u32, p.u.target.word()) * 8) v else null;
                }
                return .{ .int = wrap(p, to, wrap(p, t.sizeType(), a.offset)) };
            },
            else => return null,
        }
    }

    /// An address of a `from`, now of a `to`: a base, a class made from it, or the same with other qualifiers.
    fn moved(r: *Runner, i: u32, v: Value, from: Type, to: Type) Error!Value {
        if (v != .address) return r.fail(i, "this is no constant");
        const a = r.p.u.classType(from) orelse return v;
        const b = r.p.u.classType(to) orelse return v;
        if (v.address.isNull() or from.sameBare(to)) return v;
        return .{ .address = try memory.reach(r, i, v.address, a, b) };
    }

    // ---- calls ----

    /// `dest`: where the object goes that the function returns.
    pub fn call(r: *Runner, i: u32, t: *const unit.Tree, dest: ?Address) Error!Value {
        const p = r.p;
        const u = p.u;
        const callee = u.tree(t.a).*;
        if (callee.op == .nothing) return r.builtin(i, t, @fromBackingInt(@as(u8, @intCast(callee.a))));
        var f: u32 = none;
        var self: ?Address = null;
        if (callee.op == .name and u.decl(callee.a).kind == .function) {
            f = callee.a;
        } else if (callee.op == .member and u.decl(callee.b).kind == .function) {
            f = callee.b;
            // Without captures the object of a lambda says nothing: it may be no constant.
            const plain = isPlainLambda(u, f) and u.tree(callee.a).op == .name;
            if (!u.decl(f).flags.static and !plain) {
                const o = try r.eval(callee.a);
                if (o != .address) return r.fail(i, "this is no constant");
                if (o.address.isNull()) return r.fail(i, "a null pointer is followed");
                self = o.address;
                if (u.funcOf(f).virtual and !callee.flags.qualified) try r.overrider(i, &f, &self.?);
            }
        } else if (callee.op == .binary and u.types.kind(callee.ty) == .bound_member) {
            const o = try r.eval(callee.a);
            const m = try r.eval(callee.b);
            if (o != .address or m != .address or o.address.isNull() or m.address.isNull()) return r.fail(i, "a null pointer is followed");
            f = m.address.x;
            if (u.decl(f).kind != .function) return r.fail(i, "this function is not known");
            self = try memory.reach(r, i, o.address, u.classType(u.types.memberClass(u.tree(callee.b).ty)).?, u.memberOf(f).?);
            if (u.funcOf(f).virtual) try r.overrider(i, &f, &self.?);
        } else {
            const v = try r.eval(t.a);
            if (v != .address or v.address.base != .decl or u.decl(v.address.x).kind != .function) return r.fail(i, "this function is not known");
            f = v.address.x;
        }
        if (u.funcOf(f).role == .destructor) {
            try r.destroy(i, self orelse return r.fail(i, "this is no constant"), u.decl(u.memberOf(f).?).ty, false);
            return .nothing;
        }
        if (memory.isLibrary(u, f)) |is_new| return memory.library(r, i, is_new, u.list(t.b));
        return r.callWith(i, f, self, dest, t.b, false);
    }

    /// The function a virtual call of `f` on the object at `self` ends in.
    fn overrider(r: *Runner, i: u32, f: *u32, self: *Address) Error!void {
        const u = r.p.u;
        const w = try memory.dynamicOf(r, i, self.*, u.memberOf(f.*).?) orelse return r.fail(i, "of which class the object of this virtual call is, is not known in this constant");
        f.* = classes.finalOverrider(r.p, w.class, f.*);
        if (u.funcOf(f.*).pure) return r.fail(i, "a pure virtual function is called");
        self.* = try memory.reach(r, i, w.at, w.class, u.memberOf(f.*).?);
    }

    /// Calls `f` with the arguments in list `l` of trees.
    fn callWith(r: *Runner, i: u32, f: u32, self: ?Address, dest: ?Address, l: u32, part: bool) Error!Value {
        const p = r.p;
        const u = p.u;
        const x = u.funcOf(f).*;
        const args = u.list(l);
        if (x.deleted) return r.fail(i, "a deleted function is called");
        // A lambda as a pointer to a function.
        if (lambdas.wayOf(u, f)) |way| if (way != .usual and way != u.types.funcInfo(u.decl(u.decl(f).a).ty).convention) return r.fail(i, "this is no constant");
        if (x.synthesized and x.role == .conversion) return .{ .address = .{ .base = .decl, .x = u.decl(f).a } };
        const inherited = u.decl(f).a != none;
        if (x.synthesized and !inherited and classes.isCopyLike(u, f)) {
            const from = try r.eval(args[0]);
            if (from != .address or self == null) return r.fail(i, "this is no constant");
            try r.copyWith(i, f, self.?, from.address, part);
            return .{ .address = self.? };
        }
        if (x.synthesized and x.trivial) return .nothing;
        // The arguments belong to the caller's variables, so they are computed first.
        const start = p.locals.len;
        const mark = u.stack.len;
        defer u.stack.len = mark;
        const params = u.types.params_of(u.decl(f).ty);
        for (args, 0..) |a, k| {
            const ty = if (k < params.len) params[k] else u.tree(a).ty.bare();
            const at = try r.newLocal(u.tree(a).loc, none, ty);
            try r.init(a, at, ty);
            // Temporaries of the arguments stand between.
            _ = try u.stack.add(at.x);
        }
        return r.invoke(i, f, self, dest, start, u.stack.from(mark), part);
    }

    /// Runs `f`. Its arguments are the variables `args`; they and their temporaries begin at `start`.
    /// `part`: the object it makes is a base.
    fn invoke(r: *Runner, i: u32, f: u32, self: ?Address, dest: ?Address, start: u32, args: []const u32, part: bool) Error!Value {
        const p = r.p;
        const u = p.u;
        const where = u.tree(i).loc;
        if (!u.decl(f).flags.constexpr) return p.failAt(where, if (u.options.c) "a call of '{s}' is no constant" else "'{s}' is not constexpr", u.decl(f).name);
        if (r.depth >= max_depth) return r.fail(i, "functions call each other too deeply in this constant");
        try template.define(p, f, where);
        if (u.funcOf(f).body == none) try stmts.functionBody(p, f);
        const x = u.funcOf(f).*;
        if (x.body == none) return p.failAt(where, "'{s}' has no body here", u.decl(f).name);
        if (x.co != none) return p.failAt(where, "'{s}' is a coroutine: its call is no constant", u.decl(f).name);
        // Only now they have names: in a recursion the caller's parameters have the same.
        const params = u.paramsOf(f);
        for (args, 0..) |l, k| if (k < params.len) {
            p.locals.at(l).decl = params[k];
        };
        const saved = r.*;
        r.frame = start;
        r.depth += 1;
        r.self = self;
        r.dest = dest;
        r.seek = none;
        r.result = .nothing;
        r.making = if (x.role == .constructor or x.role == .destructor) u.memberOf(f).? else none;
        r.outer = &saved;
        r.is_part = part;
        r.next_part = false;
        r.function = f;
        r.allocating = r.allocating or memory.isAllocator(u, f);
        if (x.role == .constructor) {
            const at = self orelse return r.fail(i, "this is no constant");
            try r.members(i, f, at);
            try r.begins(i, at, u.memberOf(f).?);
        }
        const flow = try r.run(x.body);
        const v = r.result;
        r.restore(saved);
        const gives = x.role != .constructor and x.role != .destructor and u.types.kind(u.types.node(u.decl(f).ty).a) != .void;
        if (gives and flow != .returns) return r.fail(i, "the function ends without a value");
        // The parameters are over.
        var k = args.len;
        while (k != 0) {
            k -= 1;
            try r.finish(i, args[k]);
        }
        // What the result may point to, a temporary among the arguments, lives on until the
        // caller's expression ends.
        if (v != .address and dest == null and x.role != .constructor) try r.end(i, start);
        return v;
    }

    /// Makes the bases and members, in the way the constructor `f` says.
    fn members(r: *Runner, i: u32, f: u32, self: Address) Error!void {
        const p = r.p;
        const u = p.u;
        const class = u.memberOf(f).?;
        const l = u.list(u.funcOf(f).inits);
        var k: usize = 0;
        while (k < l.len) : (k += 2) {
            const d = l[k];
            const e = l[k + 1];
            if (e == none) continue;
            const mark = p.locals.len;
            if (d == class) {
                // Another constructor of the class does it.
                r.next_part = r.is_part;
                try r.make(e, self, u.decl(d).ty);
            } else if (u.decl(d).kind == .class) {
                _ = try layout.sizeOf(u, u.decl(class).ty, u.tree(i).loc);
                if (layout.virtualBase(u, class, d)) |off| {
                    // Virtual bases are made by the constructor of the whole object.
                    if (r.is_part) continue;
                    r.next_part = true;
                    try r.make(e, self.plus(off), u.decl(d).ty);
                } else {
                    const b = for (u.basesOf(class)) |q| {
                        if (q.class == d) break q;
                    } else return r.fail(i, "this is no constant");
                    r.next_part = true;
                    try r.make(e, self.plus(b.offset), b.ty);
                }
            } else try r.init(e, try r.fieldAt(self, d), u.decl(d).ty);
            try r.end(e, mark);
        }
    }

    fn builtin(r: *Runner, i: u32, t: *const unit.Tree, b: features.Builtin) Error!Value {
        const p = r.p;
        const u = p.u;
        const args = u.list(t.b);
        if (builtins.has(b)) return builtins.value(r, i, t, b);
        if (try wide.reduce(r, i, t, b)) |v| return v;
        if (b == .general_function) return wide.elementwise(r, i, t, null);
        if (b == .__builtin_add_overflow or b == .__builtin_sub_overflow or b == .__builtin_mul_overflow) return overflow.value(r, i, t, b);
        switch (b) {
            .__builtin_is_constant_evaluated => return .{ .int = 1 },
            .__builtin_constant_p => {
                u.log.quiet += 1;
                const saved = r.*;
                const mark: Mark = .of(p);
                r.floor = mark.heap;
                defer {
                    u.log.quiet -= 1;
                    r.restore(saved);
                    mark.back(p);
                }
                const v = r.eval(args[0]) catch |e| return if (e == error.NoSpace) e else .{ .int = 0 };
                return .{ .int = @intFromBool(v == .int or v == .real) };
            },
            // In a constant what is promised is looked at.
            .__builtin_assume => {
                if (!try r.truthOf(args[0])) return r.fail(i, "what __builtin_assume promises is not so");
                return .nothing;
            },
            // The same as an ordinary use of the memory: nothing is promised here.
            .__builtin_assume_dereferenceable => return .nothing,
            .__builtin_operator_new => return memory.library(r, i, true, args),
            .__builtin_operator_delete => return memory.library(r, i, false, args),
            .__builtin_expect, .__builtin_launder, .__builtin_assume_aligned => return r.eval(args[0]),
            .__builtin_addressof => return r.eval(args[0]),
            .__builtin_unreachable, .__builtin_trap, .__builtin_abort => return r.fail(i, "the end of what is allowed is reached in this constant"),
            .__builtin_huge_val, .__builtin_huge_valf, .__builtin_huge_vall => return .{ .real = std.math.inf(f128) },
            .__builtin_nan, .__builtin_nanf, .__builtin_nanl => return .{ .real = std.math.nan(f128) },
            .__atomic_always_lock_free, .__atomic_is_lock_free, .__c11_atomic_is_lock_free => {
                // Those that take instructions alone; atomics.sig.
                const n = try r.eval(args[0]);
                if (n != .int) return r.fail(i, "this is no constant");
                return .{ .int = @intFromBool(!r.p.u.target.locks and (n.int == 1 or n.int == 2 or n.int == 4 or n.int == 8)) };
            },
            .__builtin_strlen => {
                const v = try r.eval(args[0]);
                if (v != .address) return r.fail(i, "this is no constant");
                var a = v.address;
                var n: i128 = 0;
                while (true) : (n += 1) {
                    try r.step(i);
                    const c = try r.load(i, .{ .address = a }, .basic(.char));
                    if (c != .int) return r.fail(i, "this is no constant");
                    if (c.int == 0) return .{ .int = n };
                    a.offset += 1;
                }
            },
            .__builtin_memcmp => {
                const a = try r.eval(args[0]);
                const other = try r.eval(args[1]);
                const n = try r.eval(args[2]);
                if (a != .address or other != .address or n != .int) return r.fail(i, "this is no constant");
                for (0..@intCast(std.math.clamp(n.int, 0, max_steps))) |k| {
                    try r.step(i);
                    const x = try r.byte(i, a.address.plus(k));
                    const y = try r.byte(i, other.address.plus(k));
                    if (x != y) return .{ .int = @as(i128, if (x < y) -1 else 1) };
                }
                return .{ .int = 0 };
            },
            .__builtin_memcpy, .__builtin_memmove => {
                const to = try r.eval(args[0]);
                const from = try r.eval(args[1]);
                const n = try r.eval(args[2]);
                if (to != .address or from != .address or n != .int or n.int < 0 or n.int > max_steps) return r.fail(i, "this is no constant");
                if (n.int != 0) try r.moveBytes(i, to.address, from.address, @intCast(n.int));
                return to;
            },
            .__builtin_memchr => {
                const a = try r.eval(args[0]);
                const c = try r.eval(args[1]);
                const n = try r.eval(args[2]);
                if (a != .address or c != .int or n != .int) return r.fail(i, "this is no constant");
                for (0..@intCast(std.math.clamp(n.int, 0, max_steps))) |k| {
                    try r.step(i);
                    if (try r.byte(i, a.address.plus(k)) == @as(u8, @truncate(@as(u128, @bitCast(c.int))))) return .{ .address = a.address.plus(k) };
                }
                return .{ .address = .{} };
            },
            else => {},
        }
        if (args.len != 1) return r.fail(i, "this function is no constant");
        const v = try r.eval(args[0]);
        if (v != .int) return r.fail(i, "this is no constant");
        const ty = u.tree(args[0]).ty;
        const bits = u.types.intBits(ty);
        const x: u128 = @as(u128, @bitCast(v.int)) & exprs.maskOf(bits);
        switch (b) {
            .__builtin_bswap16 => return .{ .int = @byteSwap(@as(u16, @truncate(x))) },
            .__builtin_bswap32 => return .{ .int = @byteSwap(@as(u32, @truncate(x))) },
            .__builtin_bswap64 => return .{ .int = @byteSwap(@as(u64, @truncate(x))) },
            .__builtin_clz, .__builtin_clzl, .__builtin_clzll => {
                if (x == 0) return r.fail(i, "zero has no first bit");
                return .{ .int = @as(i128, @clz(x)) - (128 - @as(i128, bits)) };
            },
            .__builtin_ctz, .__builtin_ctzl, .__builtin_ctzll => {
                if (x == 0) return r.fail(i, "zero has no last bit");
                return .{ .int = @ctz(x) };
            },
            .__builtin_popcount, .__builtin_popcountl, .__builtin_popcountll => return .{ .int = @popCount(x) },
            .__builtin_parity, .__builtin_parityl, .__builtin_parityll => return .{ .int = @popCount(x) & 1 },
            .__builtin_ffs, .__builtin_ffsl, .__builtin_ffsll => return .{ .int = if (x == 0) 0 else @as(i128, @ctz(x)) + 1 },
            else => return r.fail(i, "this function is no constant"),
        }
    }

    /// The byte at `a`, of a string or an array of characters.
    fn byte(r: *Runner, i: u32, a: Address) Error!u8 {
        if (a.base == .string) return @intCast((try r.load(i, .{ .address = a }, .basic(.uchar))).int);
        const cells = try r.cellsOf(i, a, false);
        for ([_]types.Kind{ .char, .uchar, .schar, .char8 }) |k| {
            r.p.u.log.quiet += 1;
            const c = r.find(i, cells, a, .basic(k));
            r.p.u.log.quiet -= 1;
            const x = c catch continue;
            if (!x.set or x.value != .int) return r.fail(i, "a variable without a value is read");
            return @truncate(@as(u128, @bitCast(x.value.int)));
        }
        return r.fail(i, "memory of this type in a constant is not supported yet");
    }

    // ---- statements ----

    fn run(r: *Runner, s: u32) Error!Flow {
        const p = r.p;
        const u = p.u;
        if (s == none) return .next;
        try r.step(s);
        const t = u.tree(s).*;
        if (r.seek != none) switch (t.op) {
            .compound, .case, .default, .label => {},
            .decl_stmt => {
                // The variable is there behind the label, without a value.
                for (u.list(t.b)) |d| try r.variable(d, false);
                return .next;
            },
            else => return .next,
        };
        switch (t.op) {
            .empty => return .next,
            .compound => {
                const mark = p.locals.len;
                var f: Flow = .next;
                for (u.list(t.b)) |x| {
                    f = try r.run(x);
                    if (f != .next) break;
                }
                try r.end(s, mark);
                return f;
            },
            .expr_stmt => {
                const mark = p.locals.len;
                _ = try r.eval(t.a);
                try r.end(s, mark);
                return .next;
            },
            .decl_stmt => {
                for (u.list(t.b)) |d| try r.variable(d, true);
                return .next;
            },
            .@"return" => {
                if (t.a == none) return .returns;
                if (r.dest) |to| {
                    try r.init(t.a, to, u.tree(t.a).ty);
                } else r.result = try r.eval(t.a);
                return .returns;
            },
            .@"if" => {
                const mark = p.locals.len;
                const f = try r.run(if (try r.condition(t.a)) t.b else t.c);
                try r.end(s, mark);
                return f;
            },
            .@"while", .do => {
                var first = t.op == .do;
                while (true) {
                    try r.step(s);
                    const mark = p.locals.len;
                    if (!first and !try r.condition(t.a)) {
                        try r.end(s, mark);
                        return .next;
                    }
                    first = false;
                    const f = try r.run(t.b);
                    try r.end(s, mark);
                    if (f == .returns) return f;
                    if (f == .breaks) return .next;
                }
            },
            .@"for" => {
                const mark = p.locals.len;
                const xs = u.list(t.b);
                _ = try r.run(xs[0]);
                while (true) {
                    try r.step(s);
                    const inside = p.locals.len;
                    var f: Flow = .breaks;
                    if (xs[1] == none or try r.condition(xs[1])) {
                        f = try r.run(xs[3]);
                        if (f == .next or f == .continues) {
                            if (xs[2] != none) _ = try r.eval(xs[2]);
                        }
                    }
                    try r.end(s, inside);
                    if (f == .next or f == .continues) continue;
                    try r.end(s, mark);
                    return if (f == .returns) f else .next;
                }
            },
            .range_for => {
                const mark = p.locals.len;
                const xs = u.list(t.b);
                _ = try r.run(xs[0]);
                for (xs[1..4]) |d| try r.variable(d, true);
                while (true) {
                    try r.step(s);
                    const inside = p.locals.len;
                    var f: Flow = .breaks;
                    if (try r.truthOf(xs[4])) {
                        try r.variable(xs[6], true);
                        f = try r.run(xs[7]);
                        if (f == .next or f == .continues) _ = try r.eval(xs[5]);
                    }
                    try r.end(s, inside);
                    if (f == .next or f == .continues) continue;
                    try r.end(s, mark);
                    return if (f == .returns) f else .next;
                }
            },
            .@"switch" => {
                const mark = p.locals.len;
                _ = try r.run(t.c);
                var e = t.a;
                if (u.tree(e).op == .decl_stmt) {
                    for (u.list(u.tree(e).b)) |d| try r.variable(d, true);
                    e = u.tree(e).a;
                }
                const v = try r.eval(e);
                if (v != .int) return r.fail(s, "this is no constant");
                var other: u32 = none;
                var to = try r.labelFor(t.b, v.int, &other);
                if (to == none) to = other;
                var f: Flow = .next;
                if (to != none) {
                    r.seek = to;
                    f = try r.run(t.b);
                    if (r.seek != none) return r.fail(to, "a label inside of another statement of the switch is not supported yet in a constant");
                }
                try r.end(s, mark);
                return if (f == .breaks) .next else f;
            },
            .case, .default => {
                if (r.seek == s) r.seek = none;
                return r.run(t.c);
            },
            .label => return r.run(t.c),
            // What throws is no constant.
            .try_block => return r.run(t.a),
            .@"break" => return .breaks,
            .@"continue" => return .continues,
            else => return r.fail(s, "this statement in a constant is not supported yet"),
        }
    }

    /// The `case` in statement `s` for value `v`, or none; `other` becomes the `default`.
    fn labelFor(r: *Runner, s: u32, v: i128, other: *u32) Error!u32 {
        if (s == none) return none;
        const u = r.p.u;
        const t = u.tree(s).*;
        switch (t.op) {
            .compound => for (u.list(t.b)) |x| {
                const c = try r.labelFor(x, v, other);
                if (c != none) return c;
            },
            .case => {
                const low = try r.eval(t.a);
                const high = if (t.b == none) low else try r.eval(t.b);
                if (low != .int or high != .int) return r.fail(s, "this is no constant");
                if (v >= low.int and v <= high.int) return s;
                return r.labelFor(t.c, v, other);
            },
            .default => {
                other.* = s;
                return r.labelFor(t.c, v, other);
            },
            .label => return r.labelFor(t.c, v, other),
            .@"if" => {
                const c = try r.labelFor(t.b, v, other);
                return if (c != none) c else r.labelFor(t.c, v, other);
            },
            .@"while", .do => return r.labelFor(t.b, v, other),
            .@"for" => return r.labelFor(u.list(t.b)[3], v, other),
            .range_for => return r.labelFor(u.list(t.b)[7], v, other),
            .try_block => return r.labelFor(t.a, v, other),
            else => {},
        }
        return none;
    }

    fn condition(r: *Runner, e: u32) Error!bool {
        const t = r.p.u.tree(e).*;
        if (t.op != .decl_stmt) return r.truthOf(e);
        for (r.p.u.list(t.b)) |d| try r.variable(d, true);
        return r.truthOf(t.a);
    }

    fn variable(r: *Runner, d: u32, reached: bool) Error!void {
        try r.oneVariable(d, reached);
        for (bindings.others(r.p.u, d)) |k| try r.oneVariable(k, reached);
    }
    /// Those in front of the value of `({ ... })`.
    pub fn statements(r: *Runner, i: u32, t: *const unit.Tree) Error!void {
        for (r.p.u.list(t.b)) |s| if (try r.run(s) != .next) return r.fail(i, "a way out of an expression in a constant is not supported yet");
    }
    fn oneVariable(r: *Runner, d: u32, reached: bool) Error!void {
        const p = r.p;
        const u = p.u;
        const x = u.decl(d).*;
        if (x.flags.static or x.flags.thread_local) {
            // A constexpr one has its value everywhere.
            if (x.flags.constexpr) return;
            return p.failAt(x.loc, "a static variable in a constant", none);
        }
        const at = try r.newLocal(x.loc, d, x.ty);
        if (!reached or x.init == none) return;
        const mark = p.locals.len;
        try r.init(x.init, at, x.ty);
        // What a reference or a std::initializer_list is bound to lives as long as it does.
        if (u.types.isRef(x.ty)) return;
        if (u.classType(x.ty)) |c| if (traits.initializerListOf(p, c) != null) return;
        try r.end(x.init, mark);
    }
};
