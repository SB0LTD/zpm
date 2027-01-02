//! @zpm/cxx: statements and the bodies of functions.

const std = @import("std");
const base = @import("base.sig");
const lex = @import("lex.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const kept = @import("kept.sig");
const parser = @import("parser.sig");
const decls = @import("decl.sig");
const exprs = @import("expr.sig");
const inline_asm = @import("inline_asm.sig");
const ms_asm = @import("ms_asm.sig");
const template = @import("template.sig");
const classes = @import("class.sig");
const check = @import("check.sig");
const constant = @import("constant.sig");
const comparisons = @import("compare.sig");
const coroutines = @import("coroutine.sig");
const trace = @import("trace.sig");
const warnings = @import("warnings.sig");
const ms_syntax = @import("ms_syntax.sig");
const objc_decl = @import("objc_decl.sig");
const objc_stmt = @import("objc_stmt.sig");
const old_c = @import("old_c.sig");

const none = base.none;
const Error = base.Error;
const Sym = base.Sym;
const Kind = lex.Kind;
const Parser = parser.Parser;
const Type = types.Type;

/// A constructor without arguments, or an inherited one, that the program did not write: what it
/// does stands in `Func.inits` all the same.
pub fn isMade(u: *const unit.Unit, f: u32) bool {
    const x = u.funcOf(f);
    if (!x.synthesized or x.deleted or x.role != .constructor or x.reading) return false;
    return u.decl(f).a != none or !classes.isCopyLike(u, f);
}

/// Reads the body of `f`, whose tokens were put aside. The parser's place does not change.
pub fn functionBody(p: *Parser, f: u32) Error!void {
    const u = p.u;
    const x = u.funcOf(f);
    const compares = x.body_tokens.empty() and x.body == none and comparisons.isDefaulted(u, f);
    const made = x.body_tokens.empty() and isMade(u, f);
    if (x.body != none or (x.body_tokens.empty() and !made and !compares)) return;
    if (!x.noexcept_tokens.empty() and p.open_classes == 0) try decls.readNoexcept(p, f);
    const range = x.body_tokens;
    const inits = x.init_tokens;
    if (p.depth >= Parser.max_depth) return p.failAt(u.decl(f).loc, "functions need each other too deeply", none);
    // A body that needs itself while it is read (constexpr recursion) finds these gone.
    x.body_tokens = .{};
    x.reading = true;
    defer x.reading = false;
    // What is wrong in a body is an error even where a wrong type would only be passed over.
    const quiet = u.log.quiet;
    if (!compares) u.log.quiet = 0;
    defer u.log.quiet = quiet;
    const errors = u.log.errors;
    defer trace.note(p, f, errors);
    const saved = p.*;
    defer p.* = saved;
    const mark = u.stack.len;
    defer u.stack.len = mark;
    p.enterScope(u.decl(f).inner);
    p.who = f;
    if (x.sees != none) p.limit = x.sees;
    p.depth += 1;
    p.function = f;
    p.site = .{};
    p.deduced = none;
    p.detached = none;
    p.open_classes = 0;
    if (u.options.c) p.c_linkage = true;
    p.unbound = 0;
    p.unevaluated = 0;
    p.making = none;
    p.class = u.memberOf(f) orelse none;
    p.this_type = types.no_type;
    if (p.class != none and !u.decl(f).flags.static and !x.explicit_this) {
        const cv = u.types.node(u.decl(f).ty).cv;
        p.this_type = try u.types.pointer(try u.types.withCv(u.decl(p.class).ty, cv & 1 != 0, cv & 2 != 0));
    }
    p.lambda = none;
    if (p.class != none and u.classOf(p.class).lambda) {
        // Names and `this` are those of the text around it.
        const k = u.classOf(p.class);
        p.lambda = p.class;
        p.class = k.outer_class;
        p.this_type = k.outer_this;
        if (u.decl(f).from == none) p.pack.index = k.at_index;
    }
    if (x.method != none) try objc_decl.enterMethod(p, f);
    p.aside = false;
    p.finally = false;
    p.loops = 0;
    p.inside = 0;
    p.switches = 0;
    p.catching = false;
    p.try_scope = none;
    p.returns = none;
    p.left_out = none;
    for (u.paramsOf(f)) |d| {
        const t = u.decl(d).ty;
        if (u.classType(t)) |c| if (!u.classOf(c).complete) try template.complete(p, c, u.decl(d).loc);
    }
    if (x.role == .constructor) {
        p.pos = inits.start;
        const l = try check.memberInitializers(p, f, inits.end);
        u.funcOf(f).inits = l;
    }
    if (compares) {
        const b = try comparisons.body(p, f);
        u.funcOf(f).body = b;
        return;
    }
    const before = u.decls.len;
    p.pos = range.start;
    const guards = p.at(.kw_try) and (x.role == .constructor or x.role == .destructor);
    var body = if (made) try p.make(.{ .op = .compound, .b = try u.makeList(&.{}), .loc = u.decl(f).loc }) else if (p.at(.kw_try)) try p.make(.{ .op = .compound, .b = try u.makeList(&.{try tryStatement(p)}), .loc = u.decl(f).loc }) else try compound(p, false);
    // What it guards begins with the bases and members, and its handlers throw again at their end.
    if (guards) u.tree(u.list(u.tree(body).b)[0]).flags.alt = true;
    // Labels that were only gone to.
    var d = u.scope(u.decl(f).inner).first;
    while (d != none) : (d = u.decl(d).sibling) {
        if (u.decl(d).kind == .label and !u.decl(d).flags.defined) return p.failAt(u.decl(d).loc, "there is no label with this name in the function", none);
    }
    const left = u.funcOf(f).asm_result;
    if (left != none) {
        const where = u.decl(f).loc;
        const made_ = try p.make(.{ .op = .decl_stmt, .b = try u.makeList(&.{left}), .loc = where });
        const e = try check.returned(p, try check.nameOf(p, left, where), where);
        body = try p.make(.{ .op = .compound, .b = try u.makeList(&.{ made_, body, try p.make(.{ .op = .@"return", .a = e, .loc = where }) }), .loc = where });
    }
    if (u.options.c) body = try old_c.withVariables(p, f, before, body);
    if (u.funcOf(f).method != none) body = try objc_stmt.wholeBody(p, f, body);
    const y = u.funcOf(f);
    if (y.co != none) {
        body = try coroutines.finish(p, body);
    } else if (p.left_out != none) return p.failAt(p.left_out, "whether the function is a coroutine depends on a branch that is not taken: this is not supported yet", none);
    if (y.deduce_result) try check.setResult(p, f, .basic(.void));
    y.body = body;
    if (!made) warnings.body(p, f, inits, range);
}

/// `({ ... })` at the brace: statements, and the value of the last one.
pub fn statementExpression(p: *Parser) Error!u32 {
    const u = p.u;
    const where = p.loc();
    if (p.function == none) return p.fail("statements stand only in functions");
    p.inside += 1;
    defer p.inside -= 1;
    const c = try compound(p, true);
    const l = u.list(u.tree(c).b);
    var n = l.len;
    var last: u32 = none;
    if (n != 0 and u.tree(l[n - 1]).op == .expr_stmt) {
        last = u.tree(l[n - 1]).a;
        n -= 1;
    } else if (n != 0) {
        // `out: x;` has the value of x.
        var i = l[n - 1];
        while (u.tree(i).op == .label) {
            const next = u.tree(i).c;
            if (u.tree(next).op == .expr_stmt) {
                last = u.tree(next).a;
                const nothing = try p.make(.{ .op = .empty, .loc = u.tree(next).loc });
                u.tree(i).c = nothing;
            }
            i = u.tree(i).c;
        }
    }
    const t: unit.Tree = .{ .op = .statement_expr, .a = last, .b = try u.makeList(l[0..n]), .loc = where };
    if (last == none) return p.over(.statement_expr, where, &.{}, t);
    return p.over(.statement_expr, where, &.{last}, t);
}

/// `{ ... }`. `opens`: with a scope of its own (a function's body has its parameters').
pub fn compound(p: *Parser, opens: bool) Error!u32 {
    const u = p.u;
    const where = p.loc();
    try p.expect(.l_brace);
    const saved = p.scope;
    defer p.scope = saved;
    if (opens) p.scope = try u.newScope(.block, p.scope, none);
    return compoundRest(p, where);
}
/// The statements up to `}`, in the scope that is open.
fn compoundRest(p: *Parser, where: u32) Error!u32 {
    const u = p.u;
    const mark = u.stack.len;
    while (!p.at(.r_brace)) {
        if (p.at(.eof)) return p.failAt(where, "this block has no '}'", none);
        const s = try statement(p);
        _ = try u.stack.add(s);
    }
    p.next();
    return p.make(.{ .op = .compound, .b = try u.popList(mark), .loc = where });
}

/// A statement with a scope of its own, as the branches of `if` are.
fn inner(p: *Parser) Error!u32 {
    const u = p.u;
    const saved = p.scope;
    defer p.scope = saved;
    p.scope = try u.newScope(.block, p.scope, none);
    const where = p.loc();
    const s = try statement(p);
    // What it declares without braces ends with it as well: `if (x) Lock l(m);`.
    var last = s;
    while (true) switch (u.tree(last).op) {
        .label, .case, .default => last = u.tree(last).c,
        .decl_stmt => return p.make(.{ .op = .compound, .b = try u.makeList(&.{s}), .loc = where }),
        else => return s,
    };
}

/// Whether what stands here is a declaration. What could be both is one.
pub fn atDeclaration(p: *Parser) Error!bool {
    switch (p.kind()) {
        .kw_using, .kw_static_assert, .kw_namespace, .kw_typedef, .kw_template, .kw_extern => return true,
        .kw_static, .kw_constexpr, .kw_constinit, .kw_thread_local, .kw___thread, .kw_register, .kw_inline, .kw_const, .kw_volatile, .kw_class, .kw_struct, .kw_union, .kw_enum, .kw_friend, .kw_alignas => return true,
        .kw___extension__ => {
            const m = p.mark();
            defer p.back(m);
            p.next();
            return atDeclaration(p);
        },
        .l_square, .kw___attribute__ => {
            // `[[maybe_unused]] int x;` but `[[fallthrough]];`
            const m = p.mark();
            defer p.back(m);
            var a: decls.Attributes = .{};
            try decls.attributes(p, &a);
            return p.pos != m.pos and !p.at(.semi) and try atDeclaration(p);
        },
        else => {},
    }
    if (!try decls.atType(p)) return false;
    const m = p.mark();
    defer p.back(m);
    // Over the type.
    var words = false;
    while (true) switch (p.kind()) {
        .kw_unsigned, .kw_signed, .kw_short, .kw_long, .kw_int, .kw_char, .kw_double, .kw_const, .kw_volatile, .kw_auto, .kw_void, .kw_bool, .kw_float, .kw_wchar_t, .kw_char8_t, .kw_char16_t, .kw_char32_t, .kw___int128, .kw___float128, .kw__Float16, .kw___fp16, .kw___bf16, .kw___complex__ => {
            words = true;
            p.next();
        },
        .kw_decltype, .kw___typeof__, .kw__Atomic, .kw__BitInt => {
            // `unsigned _BitInt(9)`
            if (words and !p.at(.kw__BitInt)) break;
            words = true;
            p.next();
            if (p.at(.l_paren)) try p.skipBalanced();
            if (p.at(.colon_colon)) {
                p.back(m);
                _ = try p.name(.{});
            }
        },
        .kw_typename => {
            p.next();
            _ = try p.name(.{ .want_type = true });
            words = true;
        },
        .ident, .colon_colon => {
            if (words) break;
            words = true;
            if (decls.traitAt(p)) |t| {
                p.next();
                if (t.takesAngles()) {
                    if (!try p.skipAngles()) return p.fail("'>' is missing");
                } else try p.skipBalanced();
            } else {
                const n = try p.name(.{});
                // A concept: `auto` follows.
                if (decls.conceptOf(p, &n) != none) return p.at(.kw_auto) or p.at(.kw_decltype);
                // `NSArray<NSString *> *x`
                if (p.u.options.objc and p.at(.less) and !try p.skipAngles()) return false;
            }
        },
        else => break,
    };
    return switch (p.kind()) {
        .ident, .star, .amp, .amp_amp, .l_square, .kw_operator, .kw_static, .kw_constexpr, .semi, .kw___attribute__ => true,
        .colon_colon => true,
        .caret => p.u.options.blocks,
        .l_paren => declaratorInside(p),
        else => false,
    };
}

/// At `(` after a type: whether what is inside has the form of a declarator, `(x)`, `(*x)[2]`.
fn declaratorInside(p: *Parser) bool {
    var n: u32 = 1;
    while (true) : (n += 1) switch (p.peek(n)) {
        .star, .amp, .amp_amp, .kw_const, .kw_volatile, .l_paren => {},
        // `void (^b)(int)`
        .caret => return p.u.options.blocks,
        .ident, .colon_colon => {
            // `(C::*f)()`: nothing else has `::*`.
            if (p.peek(n + 1) == .colon_colon or p.peek(n + 1) == .less or p.peek(n) == .colon_colon) {
                const m = p.mark();
                defer p.back(m);
                p.u.log.quiet += 1;
                defer p.u.log.quiet -= 1;
                for (0..n) |_| p.next();
                if (decls.memberPointerClass(p) catch null) |_| return true;
            }
            if (p.peek(n) == .colon_colon) return false;
            break;
        },
        else => return false,
    };
    switch (p.peek(n + 1)) {
        .l_square, .l_paren => {},
        .r_paren => {
            var k = n + 1;
            while (p.peek(k) == .r_paren) k += 1;
            return switch (p.peek(k)) {
                .semi, .equal, .comma, .l_brace, .l_square, .l_paren, .colon => true,
                else => false,
            };
        },
        else => return false,
    }
    // `T(f(x))`: a call, unless a pointer stands before the name.
    return p.peek(1) == .star or p.peek(1) == .amp;
}

/// The variables a declaration in this scope adds, as a tree.
pub fn declarationStatement(p: *Parser) Error!u32 {
    // Such a block is read twice.
    if (p.finally and (p.at(.kw_static) or p.at(.kw_typedef) or p.at(.kw_extern))) return p.fail("this declaration in a @finally block is not supported");
    const u = p.u;
    const where = p.loc();
    const scope = p.scope;
    const before = u.scope(scope).last;
    const items = u.kept.items.len;
    try decls.declaration(p);
    const mark = u.stack.len;
    var d = if (before == none) u.scope(scope).first else u.decl(before).sibling;
    while (d != none) : (d = u.decl(d).sibling) if (u.decl(d).kind == .variable) {
        if (!u.decl(d).flags.@"extern") _ = try u.stack.add(d);
        if (u.linkageOf(d)) |k| if (k.cleanup != none and k.at_end == none) try callAtEnd(p, d);
    };
    var x: unit.Tree = .{ .op = .decl_stmt, .b = try u.popList(mark), .loc = where };
    if (u.options.keep) {
        // The items of kept.sig between these two that belong to this scope.
        x.c = scope;
        x.value = items | (@as(u64, u.kept.items.len) << 32);
    }
    return p.make(x);
}

/// The variable `d` with `__attribute__((cleanup(f)))`: `f(&d);` waits for the end of the block.
fn callAtEnd(p: *Parser, d: u32) Error!void {
    const u = p.u;
    const x = u.decl(d).*;
    if (x.flags.static or x.flags.thread_local) return p.failAt(x.loc, "'cleanup' is for variables of a block", none);
    if (u.types.isDependent(x.ty) or u.types.isRef(x.ty)) return p.failAt(x.loc, "'cleanup' is not supported for a variable of this type", none);
    const f = u.linkageOf(d).?.cleanup;
    const name = try p.make(.{ .op = .name, .a = d, .ty = x.ty, .category = .lvalue, .loc = x.loc, .flags = .{ .checked = true } });
    const at = try p.make(.{ .op = .unary, .sub = @backingInt(Kind.amp), .a = name, .ty = try u.types.pointer(x.ty), .loc = x.loc, .flags = .{ .checked = true } });
    var y = try check.callFunction(p, f, &.{at}, x.loc);
    y.flags.checked = true;
    const s = try p.make(.{ .op = .expr_stmt, .a = try p.make(y), .loc = x.loc });
    // It is used, whatever the rest says.
    u.decl(d).flags.used = true;
    u.linkageOf(d).?.at_end = s;
}

/// `x` or `T x = ...`: of if, while, switch. A declaration is wrapped in a tree `decl_stmt`.
fn condition(p: *Parser, as_bool: bool) Error!u32 {
    const u = p.u;
    const where = p.loc();
    if (!try atDeclaration(p)) {
        const e = try exprs.expression(p);
        if (p.isDependentTree(e)) return e;
        return if (as_bool) check.toBool(p, e) else check.toSwitch(p, e);
    }
    const s = try decls.specifiers(p, false);
    const d = try decls.declarator(p, s.ty, .named);
    const v = try decls.declareVariable(p, &s, d);
    if (!p.at(.equal) and !p.at(.l_brace)) return p.fail("a condition that declares a variable needs an initializer");
    try decls.initializer(p, v);
    const name = try p.over(.name, where, &.{}, .{ .op = .name, .a = v, .ty = u.types.deref(u.decl(v).ty), .category = .lvalue });
    try check.settle(p, name);
    const value = if (p.isDependentTree(name)) name else if (as_bool) try check.toBool(p, name) else try check.toSwitch(p, name);
    return p.make(.{ .op = .decl_stmt, .a = value, .b = try u.makeList(&.{v}), .loc = where });
}

/// Whether `init;` stands in front of a condition.
fn hasInit(p: *const Parser) bool {
    var depth: u32 = 0;
    var i = p.pos;
    while (i < p.u.tokens.len) : (i += 1) switch (p.u.tokens[i].kind) {
        .l_paren, .l_brace, .l_square => depth += 1,
        .r_paren, .r_brace, .r_square => {
            if (depth == 0) return false;
            depth -= 1;
        },
        .semi => if (depth == 0) return true,
        .eof => return false,
        else => {},
    };
    return false;
}

fn simple(p: *Parser) Error!u32 {
    if (try atDeclaration(p)) return declarationStatement(p);
    const where = p.loc();
    if (p.eat(.semi)) return p.make(.{ .op = .empty, .loc = where });
    const e = try exprs.expression(p);
    try p.expect(.semi);
    return p.make(.{ .op = .expr_stmt, .a = e, .loc = where });
}

pub fn statement(p: *Parser) Error!u32 {
    const u = p.u;
    const where = p.loc();
    switch (p.kind()) {
        .l_brace => return compound(p, true),
        .semi => {
            p.next();
            return p.make(.{ .op = .empty, .loc = where });
        },
        .kw_if => return ifStatement(p),
        .kw_while => {
            p.next();
            const saved = p.scope;
            defer p.scope = saved;
            p.scope = try u.newScope(.block, p.scope, none);
            try p.expect(.l_paren);
            const c = try condition(p, true);
            try p.expect(.r_paren);
            const b = try loopBody(p);
            return p.make(.{ .op = .@"while", .a = c, .b = b, .loc = where });
        },
        .kw_do => {
            p.next();
            const b = try loopBody(p);
            try p.expect(.kw_while);
            try p.expect(.l_paren);
            const e = try exprs.expression(p);
            try p.expect(.r_paren);
            try p.expect(.semi);
            return p.make(.{ .op = .do, .a = try check.toBool(p, e), .b = b, .loc = where });
        },
        .kw_for => return forStatement(p),
        .kw_switch => {
            p.next();
            const saved = p.scope;
            defer p.scope = saved;
            p.scope = try u.newScope(.block, p.scope, none);
            try p.expect(.l_paren);
            const first = if (hasInit(p)) try simple(p) else none;
            const c = try condition(p, false);
            try p.expect(.r_paren);
            const outer = p.switch_type;
            p.switch_type = u.tree(if (u.tree(c).op == .decl_stmt) u.tree(c).a else c).ty;
            p.switches += 1;
            const b = try inner(p);
            p.switches -= 1;
            p.switch_type = outer;
            return p.make(.{ .op = .@"switch", .a = c, .b = b, .c = first, .loc = where });
        },
        .kw_case => {
            if (p.switches == 0) return p.fail("'case' stands outside of a switch");
            p.next();
            const a = try caseValue(p);
            const b = if (p.eat(.ellipsis)) try caseValue(p) else none;
            try p.expect(.colon);
            const s = try labelled(p);
            return p.make(.{ .op = .case, .a = a, .b = b, .c = s, .loc = where });
        },
        .kw_default => {
            if (p.switches == 0) return p.fail("'default' stands outside of a switch");
            p.next();
            try p.expect(.colon);
            return p.make(.{ .op = .default, .c = try labelled(p), .loc = where });
        },
        .kw_break, .kw_continue => {
            const stops = p.at(.kw_break);
            if (p.loops == 0 and !(stops and p.switches != 0)) return p.fail("this stands outside of a loop");
            p.next();
            try p.expect(.semi);
            return p.make(.{ .op = if (stops) .@"break" else .@"continue", .loc = where });
        },
        .kw_return => {
            if (p.finally) return p.fail("a @finally block cannot be left here");
            p.next();
            const e = if (p.at(.semi)) none else if (p.at(.l_brace)) try exprs.bracedList(p) else try exprs.assignmentOrComma(p);
            try p.expect(.semi);
            if (p.inside != 0) u.funcOf(p.function).returns_inside = true;
            return p.make(.{ .op = .@"return", .a = try check.returned(p, e, where), .loc = where });
        },
        .kw_goto => {
            if (p.finally) return p.fail("a @finally block cannot be left here");
            p.next();
            if (p.eat(.star)) {
                var e = try exprs.expression(p);
                try p.expect(.semi);
                if (!p.isDependentTree(e)) e = try check.convert(p, e, try u.types.pointer(try u.types.withCv(.basic(.void), true, false)));
                return p.make(.{ .op = .goto, .a = none, .b = e, .loc = where });
            }
            if (!p.at(.ident)) return p.fail("the name of a label is expected here");
            const l = try label(p, p.token().sym);
            p.next();
            try p.expect(.semi);
            return p.make(.{ .op = .goto, .a = l, .loc = where });
        },
        .kw_try => return tryStatement(p),
        .at => if (try objc_stmt.statement(p)) |s| return s,
        .kw_asm => return if (ms_asm.isHere(p)) ms_asm.statement(p) else inline_asm.statement(p),
        .kw_co_return => {
            p.next();
            const e = if (p.at(.semi)) none else if (p.at(.l_brace)) try exprs.bracedList(p) else try exprs.assignmentOrComma(p);
            try p.expect(.semi);
            return coroutines.returning(p, e, where);
        },
        .kw___label__ => {
            p.next();
            while (true) {
                if (!p.at(.ident)) return p.fail("the name of a label is expected here");
                const own = try labelName(p, p.token().sym);
                if (u.named(p.scope, own) != none) return p.fail("this label is declared twice");
                // The function has it; this block knows its name.
                const l = try u.declare(.{ .kind = .label, .name = none, .loc = p.loc(), .scope = u.decl(p.function).inner });
                try u.makeVisible(p.scope, own, l);
                p.next();
                if (!p.eat(.comma)) break;
            }
            try p.expect(.semi);
            return p.make(.{ .op = .empty, .loc = where });
        },
        .pragma => {
            try decls.pragma(p);
            return p.make(.{ .op = .empty, .loc = where });
        },
        .ident => if (p.peek(1) == .colon) {
            if (p.finally) return p.fail("a label in a @finally block is not supported");
            const l = try label(p, p.token().sym);
            if (u.decl(l).flags.defined) return p.failAt(where, "the label '{s}' stands twice in the function", p.token().sym);
            u.decl(l).flags.defined = true;
            p.next();
            p.next();
            return p.make(.{ .op = .label, .a = l, .c = try labelled(p), .loc = where });
        } else {
            try ms_syntax.refuseTry(p);
            if (try ms_syntax.condition(p)) |reads| {
                if (!reads) return p.make(.{ .op = .empty, .loc = where });
                const all = try compoundRest(p, where);
                // These braces are no block: a variable in them would live on behind them.
                for (u.list(u.tree(all).b)) |s| if (u.tree(s).op == .decl_stmt and u.list(u.tree(s).b).len != 0) return p.failAt(u.tree(s).loc, "a variable directly in __if_exists is not supported in a function", none);
                return all;
            }
        },
        else => {},
    }
    if (try atDeclaration(p)) return declarationStatement(p);
    var a: decls.Attributes = .{};
    const start = p.pos;
    try decls.attributes(p, &a);
    if (p.pos != start) return statement(p);
    return simple(p);
}

/// What follows a label: a statement, or since C++23 the end of the block.
fn labelled(p: *Parser) Error!u32 {
    if (p.at(.r_brace)) return p.make(.{ .op = .empty, .loc = p.loc() });
    return statement(p);
}

fn caseValue(p: *Parser) Error!u32 {
    const e = try exprs.constantExpression(p);
    if (p.isDependentTree(e) or p.switch_type == types.no_type) return e;
    const c = try check.convert(p, e, p.switch_type);
    const n = try constant.integer(p, c);
    const v = try exprs.integer(p, p.u.tree(e).loc, @as(u128, @bitCast(n)) & exprs.maskOf(p.u.types.intBits(check.valueType(p, p.switch_type))), p.switch_type);
    // What was written there.
    if (p.u.options.keep) p.u.kept.originals[v] = c;
    return v;
}

fn labelName(p: *Parser, name: Sym) Error!Sym {
    var buf: [512]u8 = undefined;
    return p.u.symbols.intern(std.fmt.bufPrint(&buf, ":{s}", .{p.u.text(name)}) catch return error.NoSpace);
}
/// Labels have names of their own, `:x`.
/// The function takes the address of label `d`, which is a number: the next one from 1 on, so that a jump
/// to any of them needs a small table.
pub fn number(u: *unit.Unit, d: u32) void {
    if (u.decl(d).flags.used) return;
    var n: u32 = 1;
    var other = u.scope(u.decl(d).scope).first;
    while (other != none) : (other = u.decl(other).sibling) {
        if (u.decl(other).kind == .label and u.decl(other).flags.used) n += 1;
    }
    u.decl(d).flags.used = true;
    u.decl(d).x = n;
}
pub fn label(p: *Parser, name: Sym) Error!u32 {
    const u = p.u;
    const own = try labelName(p, name);
    const scope = u.decl(p.function).inner;
    // One of `__label__` in a block around.
    var s = p.scope;
    while (s != none) : (s = u.scope(s).parent) {
        const d = u.named(s, own);
        if (d != none) return d;
        if (s == scope) break;
    }
    return u.declare(.{ .kind = .label, .name = own, .loc = p.loc(), .scope = scope });
}

pub fn loopBody(p: *Parser) Error!u32 {
    p.loops += 1;
    const s = try inner(p);
    p.loops -= 1;
    return s;
}

fn ifStatement(p: *Parser) Error!u32 {
    const u = p.u;
    const where = p.loc();
    p.next();
    const saved = p.scope;
    defer p.scope = saved;
    p.scope = try u.newScope(.block, p.scope, none);
    if (p.at(.kw_consteval) or (p.at(.bang) and p.peek(1) == .kw_consteval)) {
        // As `if (__builtin_is_constant_evaluated())`.
        const not = p.eat(.bang);
        p.next();
        const c = try check.builtinCall(p, &.{ .op = .call, .loc = where }, .__builtin_is_constant_evaluated, &.{}, .basic(.bool));
        const e = try p.make(c);
        u.tree(e).flags.checked = true;
        if (!p.at(.l_brace)) return p.fail("'{' is expected here");
        const yes = try inner(p);
        const no = if (p.eat(.kw_else)) try inner(p) else none;
        return p.make(.{ .op = .@"if", .a = e, .b = if (not) no else yes, .c = if (not) yes else no, .loc = where });
    }
    const known = p.eat(.kw_constexpr);
    try p.expect(.l_paren);
    const first = if (hasInit(p)) try simple(p) else none;
    const c = try condition(p, true);
    try p.expect(.r_paren);
    var then: u32 = none;
    var other: u32 = none;
    if (known and !p.isDependentTree(c)) {
        const yes = try constant.truth(p, if (u.tree(c).op == .decl_stmt) u.tree(c).a else c);
        // In a template the branch not taken is not read at all.
        const drops = p.isInstance();
        if (yes or !drops) then = try inner(p) else try leaveOut(p);
        if (p.eat(.kw_else)) {
            if (!yes or !drops) other = try inner(p) else try leaveOut(p);
        }
        if (then == none) then = try p.make(.{ .op = .empty, .loc = where });
    } else {
        then = try inner(p);
        if (p.eat(.kw_else)) other = try inner(p);
    }
    const e = try p.make(.{ .op = .@"if", .a = c, .b = then, .c = other, .loc = where, .flags = .{ .alt = known } });
    if (first == none) return e;
    return p.make(.{ .op = .compound, .b = try u.makeList(&.{ first, e }), .loc = where });
}

fn leaveOut(p: *Parser) Error!void {
    const from = p.pos;
    try skipStatement(p);
    if (p.left_out == none and coroutines.isNamed(p, from, p.pos)) p.left_out = p.u.tokens[from].loc;
}

/// Steps over one statement without reading it.
fn skipStatement(p: *Parser) Error!void {
    while (true) switch (p.kind()) {
        .l_brace => return p.skipBalanced(),
        .kw_if => {
            p.next();
            _ = p.eat(.bang);
            if (!p.eat(.kw_constexpr)) _ = p.eat(.kw_consteval);
            if (p.at(.l_paren)) try p.skipBalanced();
            try skipStatement(p);
            if (!p.eat(.kw_else)) return;
        },
        .kw_for, .kw_while, .kw_switch => {
            p.next();
            try p.skipBalanced();
        },
        .kw_do => {
            p.next();
            try skipStatement(p);
            try p.expect(.kw_while);
            try p.skipBalanced();
            return p.expect(.semi);
        },
        .kw_try => {
            p.next();
            try p.skipBalanced();
            while (p.eat(.kw_catch)) {
                try p.skipBalanced();
                try p.skipBalanced();
            }
            return;
        },
        else => {
            // Up to the `;`; labels have their statement behind them.
            while (!p.at(.semi)) switch (p.kind()) {
                .l_paren, .l_brace, .l_square => try p.skipBalanced(),
                .r_paren, .r_brace, .r_square, .eof => return p.fail("';' is expected here"),
                else => p.next(),
            };
            p.next();
            return;
        },
    };
}

/// At what follows `for (`: whether it is `declaration : range`.
fn isRange(p: *const Parser) bool {
    var depth: u32 = 0;
    var questions: u32 = 0;
    var i = p.pos;
    while (i < p.u.tokens.len) : (i += 1) switch (p.u.tokens[i].kind) {
        .l_paren, .l_brace, .l_square => depth += 1,
        .r_paren, .r_brace, .r_square => {
            if (depth == 0) return false;
            depth -= 1;
        },
        .question => if (depth == 0) {
            questions += 1;
        },
        .colon => if (depth == 0) {
            if (questions == 0) return true;
            questions -= 1;
        },
        .semi => if (depth == 0) return false,
        .eof => return false,
        else => {},
    };
    return false;
}

fn forStatement(p: *Parser) Error!u32 {
    const u = p.u;
    const where = p.loc();
    p.next();
    const saved = p.scope;
    defer p.scope = saved;
    p.scope = try u.newScope(.block, p.scope, none);
    try p.expect(.l_paren);
    if (u.options.objc) if (try objc_stmt.enumeration(p, where)) |s| return s;
    if (isRange(p)) return rangeFor(p, none, where);
    const first = try simple(p);
    if (isRange(p)) return rangeFor(p, first, where);
    const c = if (p.at(.semi)) none else try condition(p, true);
    try p.expect(.semi);
    const step = if (p.at(.r_paren)) none else try exprs.expression(p);
    try p.expect(.r_paren);
    const b = try loopBody(p);
    return p.make(.{ .op = .@"for", .b = try u.makeList(&.{ first, c, step, b }), .loc = where });
}

fn rangeFor(p: *Parser, first: u32, where: u32) Error!u32 {
    const u = p.u;
    // The range is read first, but its names do not see the variable: remember the declaration.
    const start = p.pos;
    while (!p.at(.colon)) switch (p.kind()) {
        .l_paren, .l_brace, .l_square => try p.skipBalanced(),
        else => p.next(),
    };
    const colon = p.pos;
    p.next();
    const range = if (p.at(.l_brace)) try exprs.bracedList(p) else try exprs.expression(p);
    const close = p.pos;
    if (p.isDependentTree(range)) return p.failAt(where, "the range of this loop is not known", none);
    const hidden = try check.rangeVariables(p, range, where);
    p.pos = start;
    const s = try decls.specifiers(p, false);
    const element = try p.over(.unary, where, &.{}, .{ .op = .unary, .sub = @backingInt(Kind.star), .a = try check.nameOf(p, hidden.begin, where) });
    const v = blk: {
        if (p.at(.l_square) or ((p.at(.amp) or p.at(.amp_amp)) and p.peek(1) == .l_square)) break :blk try decls.bindingFrom(p, &s, element);
        const d = try decls.declarator(p, s.ty, .named);
        const x = try decls.declareVariable(p, &s, d);
        try check.initialize(p, x, .copy, element, where);
        u.decl(x).flags.defined = true;
        break :blk x;
    };
    if (p.pos != colon) return p.fail("':' is expected here");
    p.pos = close;
    try p.expect(.r_paren);
    const b = try loopBody(p);
    return p.make(.{ .op = .range_for, .b = try u.makeList(&.{ first, hidden.range, hidden.begin, hidden.end, hidden.condition, hidden.step, v, b }), .loc = where });
}

/// Whether a handler can be for type `ty`.
fn mustCatch(p: *Parser, ty: Type, where: u32) Error!void {
    const u = p.u;
    if (u.types.isDependent(ty)) return;
    if (u.types.kind(ty) == .rref) return p.failAt(where, "a handler takes no rvalue reference", none);
    const of = u.types.deref(ty);
    if (u.types.kind(of) == .void) return p.failAt(where, "there are no objects of type void", none);
    const c = u.classType(of) orelse return;
    if (!u.classOf(c).complete) try template.complete(p, c, where);
    if (!u.classOf(c).complete) return p.failAt(where, "the class '{s}' is not complete here", u.decl(c).name);
    if (u.classOf(c).abstract and !u.types.isRef(ty)) return p.failAt(where, "'{s}' has pure virtual functions: there are no objects of it", u.decl(c).name);
}

fn tryStatement(p: *Parser) Error!u32 {
    const u = p.u;
    const where = p.loc();
    if (!u.options.exceptions) return p.fail("exceptions are switched off");
    p.next();
    // Of a constructor: read already.
    if (p.at(.colon) and p.function != none and !u.funcOf(p.function).init_tokens.empty()) p.pos = u.funcOf(p.function).init_tokens.end;
    const outer = p.try_scope;
    p.try_scope = p.scope;
    const block = try compound(p, true);
    p.try_scope = outer;
    const mark = u.stack.len;
    if (!p.at(.kw_catch)) return p.fail("'catch' is expected here");
    while (p.at(.kw_catch)) {
        const at = p.loc();
        p.next();
        const saved = p.scope;
        defer p.scope = saved;
        p.scope = try u.newScope(.block, p.scope, none);
        try p.expect(.l_paren);
        var v: u32 = none;
        if (!p.eat(.ellipsis)) {
            const s = try decls.specifiers(p, false);
            if (s.ty == types.no_type) return p.fail("a type or '...' is expected here");
            const d = try decls.declarator(p, s.ty, .either);
            const t = if (u.types.isRef(d.ty)) d.ty else switch (u.types.kind(d.ty)) {
                .array, .func => try u.types.decay(d.ty),
                else => d.ty,
            };
            try mustCatch(p, t, d.loc);
            v = try u.declare(.{ .kind = .variable, .name = d.name.sym, .loc = d.loc, .scope = p.scope, .ty = t, .flags = .{ .defined = true } });
        }
        try p.expect(.r_paren);
        const around = p.catching;
        p.catching = true;
        const b = try compound(p, true);
        p.catching = around;
        _ = try u.stack.add(try p.make(.{ .op = .handler, .a = v, .b = b, .loc = at }));
        if (v == none and p.at(.kw_catch)) return p.fail("nothing can follow 'catch (...)'");
    }
    return p.make(.{ .op = .try_block, .a = block, .b = try u.popList(mark), .loc = where });
}
