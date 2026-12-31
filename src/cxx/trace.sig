//! @zpm/cxx: which instances of templates an error is in, and who needs them.
//!
//! `Instance.by` is the function or class whose text asked for an instance first. An error in the
//! text of a template is followed by notes from the innermost instance to the code of the program.

const base = @import("base.sig");
const unit = @import("unit.sig");
const parser = @import("parser.sig");
const spell = @import("spell.sig");

const none = base.none;
const Unit = unit.Unit;
const Parser = parser.Parser;

/// More notes than that help nobody.
const most = 10;

/// What is being read: a function, a class, or none.
pub fn reader(p: *const Parser) u32 {
    return if (p.function != none) p.function else p.class;
}

/// The instance that `d` is, or whose member it is.
fn instanceOf(u: *const Unit, d: u32) ?u32 {
    var x = d;
    for (0..32) |_| {
        if (x == none) return null;
        const y = u.decl(x).*;
        if (y.from != none and y.args != none and u.decl(y.from).kind == .template) {
            const i = u.instance(y.from, y.args) orelse return null;
            return if (u.instances.at(i).state == .explicit) null else i;
        }
        if (y.kind == .class and u.classOf(x).lambda) {
            x = u.classOf(x).outer_function;
        } else x = u.memberOf(x) orelse return null;
    }
    return null;
}

/// Notes for the errors since there were `before`: they are in the text of `d`.
pub fn note(p: *Parser, d: u32, before: u32) void {
    const log = p.u.log;
    if (log.quiet != 0 or log.errors == before or log.errors == log.traced) return;
    const u = p.u;
    var x = d;
    for (0..most) |_| {
        const i = instanceOf(u, x) orelse break;
        const y = u.instances.at(i).*;
        var buf: [300]u8 = undefined;
        const name = u.symbols.intern(spell.instance(u, x, &buf)) catch break;
        log.note(.note, y.loc, "this is in '{s}', which is needed here", name);
        x = y.by;
    }
    log.traced = log.errors;
}
