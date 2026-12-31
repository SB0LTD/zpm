//! @zpm/cxx: `private` and `protected` where a program can ask about them: in the quiet reads behind
//! `requires`, `decltype` in a signature and partial specializations, a member that may not be named
//! here is no answer, [temp.deduct]. A program that names one elsewhere is wrong and is not told so.
//!
//! Not sure means open: a class with any friend is, and so is a member that comes through a
//! using-declaration to somebody who derives from its class.

const base = @import("base.sig");
const unit = @import("unit.sig");
const lookup = @import("lookup.sig");
const parser = @import("parser.sig");

const none = base.none;
const Error = base.Error;
const Parser = parser.Parser;

/// An error, for the one who asks quietly, when member `d` may not be named at this place. `object`: the
/// class it was looked for in, or none.
pub fn check(p: *Parser, d: u32, object: u32, where: u32) Error!void {
    if (p.u.log.quiet == 0 or isOpen(p, d, object)) return;
    return p.failAt(where, "'{s}' is private or protected", p.u.decl(d).name);
}

fn isOpen(p: *const Parser, d: u32, object: u32) bool {
    const u = p.u;
    if (u.decl(d).flags.access == .public) return true;
    const own = u.memberOf(d) orelse return true;
    if (u.decl(own).flags.anonymous or u.classOf(own).has_friends) return true;
    // A using-declaration may have given it another access.
    if (object != none and object != own) return true;
    if (isInside(u, p.class, own)) return true;
    if (p.function != none) if (u.memberOf(p.function)) |c| if (isInside(u, c, own)) return true;
    var s = p.scope;
    while (s != none) : (s = u.scope(s).parent) switch (u.scope(s).kind) {
        .class => if (isInside(u, u.scope(s).decl, own)) return true,
        .function => if (u.memberOf(u.scope(s).decl)) |c| if (isInside(u, c, own)) return true,
        else => {},
    };
    return false;
}

/// Whether `c` is `own`, stands inside of it or derives from it. A lambda belongs to what is around it.
fn isInside(u: *const unit.Unit, c: u32, own: u32) bool {
    var k = c;
    while (k != none) {
        if (k == own or lookup.derives(u, k, own)) return true;
        const x = u.classOf(k);
        if (x.lambda and x.outer_class != none) {
            k = x.outer_class;
            continue;
        }
        k = u.memberOf(k) orelse return false;
    }
    return false;
}
