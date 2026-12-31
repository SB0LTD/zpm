//! @zpm/cxx: how a program for BPF names a function of the system:
//! `static long (*const bpf_ktime_get_ns)(void) = (void *)5;`, with and without the `const`. There is
//! nothing at that address, and the program that is loaded has no table of functions: the call itself
//! has to say the number. As in cfront/Lower.sig in Sig.

const base = @import("base.sig");
const unit = @import("unit.sig");
const lower = @import("lower.sig");

const none = base.none;
const Lower = lower.Lower;

/// The number of the function that the callee `e` is, or null for one of the program and on every
/// other processor.
pub fn numberOf(l: *Lower, e: u32) lower.Error!?i64 {
    if (!l.m.arch.isBpf()) return null;
    const u = l.u;
    var i = e;
    while (true) {
        const x = u.tree(i);
        switch (x.op) {
            .paren, .cast => i = x.a,
            // `(*f)(x)`
            .unary => if (x.sub == @backingInt(@import("lex.sig").Kind.star)) {
                i = x.a;
            } else return null,
            .name => return of(l, x.a),
            else => return null,
        }
    }
}
fn of(l: *Lower, d: u32) lower.Error!?i64 {
    const u = l.u;
    const x = u.decl(d).*;
    if (x.kind != .variable or x.init == none or x.ty.is_volatile or x.flags.weak) return null;
    // A number that is made a pointer is constant where nothing is asked of the language.
    const folding = l.m.p.folding;
    l.m.p.folding = true;
    defer l.m.p.folding = folding;
    const n = switch (try l.m.tryValue(x.init) orelse return null) {
        .address => |a| if (a.isNull()) a.offset else return null,
        else => return null,
    };
    // One without `const` has always the same value when nobody in the file stores there.
    if (!x.ty.is_const and !(x.flags.static and isOnlyRead(u, x.name))) return null;
    return n;
}
/// Every mention of the name calls it or gives its value away.
fn isOnlyRead(u: *const unit.Unit, name: base.Sym) bool {
    if (name == none) return false;
    const all = u.tokens;
    for (all, 0..) |t, i| {
        if (t.kind != .ident or t.sym != name or i == 0 or i + 1 >= all.len) continue;
        const before = all[i - 1].kind;
        const good = switch (all[i + 1].kind) {
            .l_paren, .comma, .semi => before != .amp,
            // `(*f)`: its declaration, or a call.
            .r_paren => before == .star,
            else => false,
        };
        if (!good) return false;
    }
    return true;
}
