//! @zpm/cxx: which `operator delete` of a class is used, [basic.stc.dynamic.deallocation] and
//! [expr.delete]. check.sig asks for `delete`, the lowering again for what it takes.

const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const lookup = @import("lookup.sig");
const layout = @import("layout.sig");
const target_more = @import("target_more.sig");
const parser = @import("parser.sig");
const check = @import("check.sig");

const Error = base.Error;
const Type = types.Type;
const Unit = unit.Unit;
const none = base.none;

/// An operator delete and what it takes behind the address.
pub const Form = struct {
    /// none: the global one, which is told the alignment if it is not that of every object.
    f: u32 = none,
    /// It destroys the object itself: the second argument says so.
    destroying: bool = false,
    sized: bool = false,
    aligned: bool = false,
};

/// Whether `ty` is `std::name`, a class or an enumeration.
pub fn isStd(u: *const Unit, ty: Type, name: base.Sym) bool {
    const k = u.types.kind(ty);
    const d = if (k == .record) u.classType(ty) orelse return false else if (k == .enum_) u.types.node(ty).b else return false;
    const x = u.decl(d);
    return x.name == name and u.std_scope != none and x.scope == u.std_scope;
}

/// What the ordinary operator delete `f` takes; null: it is one for a `new` with arguments, or a template.
pub fn formOf(u: *const Unit, f: u32) ?Form {
    if (u.decl(f).kind != .function) return null;
    const ps = u.types.params_of(u.decl(f).ty);
    if (ps.len == 0 or u.types.node(u.decl(f).ty).flags.variadic) return null;
    var y: Form = .{ .f = f };
    var k: usize = 1;
    if (ps.len > k and isStd(u, ps[k], u.known.destroying_delete_t)) {
        y.destroying = true;
        k += 1;
    }
    if (ps.len > k and u.types.isInteger(ps[k])) {
        y.sized = true;
        k += 1;
    }
    if (ps.len > k and isStd(u, ps[k], u.known.align_val_t)) {
        y.aligned = true;
        k += 1;
    }
    return if (k == ps.len) y else null;
}

/// The operator delete for an object of `class`, or for an array of them; `f` is none when the class
/// has none of its own. Null: it has some, but none for this. `failed`: for a `new` that cannot make
/// its object, which a destroying one cannot take back.
pub fn usual(u: *Unit, class: u32, array: bool, alignment: u32, failed: bool) Error!?Form {
    const mark = u.stack.len;
    defer u.stack.len = mark;
    const found = try lookup.inClass(u, class, try u.symbols.intern(if (array) "operator delete[]" else "operator delete"), .any);
    if (u.stack.len == mark) return .{};
    if (found.ambiguous) return null;
    const over = alignment > target_more.newAlign(u.target);
    var best: ?Form = null;
    for (u.stack.from(mark)) |f| {
        const y = formOf(u, f) orelse continue;
        if (failed and y.destroying) continue;
        const b = best orelse {
            best = y;
            continue;
        };
        const better = if (y.destroying != b.destroying) y.destroying else if (y.aligned != b.aligned) y.aligned == over else b.sized and !y.sized;
        if (better) best = y;
    }
    return best;
}

/// That of the virtual destructor of `class`: the vtable has a function that needs it.
pub fn wantOf(p: *parser.Parser, class: u32) Error!void {
    if (!p.u.classOf(class).complete) return;
    try layout.layOut(p.u, class);
    const y = try usual(p.u, class, false, p.u.classOf(class).full_align, false) orelse return;
    if (y.f != none) check.want(p, y.f);
}
