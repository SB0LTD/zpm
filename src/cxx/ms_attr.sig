//! @zpm/cxx: `__declspec(...)`, the words of 32-bit x86 for the ways to call a function, and
//! `[[msvc::...]]`.

const std = @import("std");
const base = @import("base.sig");
const types = @import("types.sig");
const decls = @import("decl.sig");
const exprs = @import("expr.sig");
const constant = @import("constant.sig");
const Parser = @import("parser.sig").Parser;

const none = base.none;
const Error = base.Error;
const Attributes = decls.Attributes;

const eql = std.mem.eql;

/// One word inside of `__declspec( )` that other attributes do not have, with its arguments. False,
/// and nothing read, for the others.
pub fn declspec(p: *Parser, a: *Attributes) Error!bool {
    if (p.token().sym == none) return false;
    const n = p.u.text(p.token().sym);
    const where = p.loc();
    const open = p.peek(1) == .l_paren;
    if (eql(u8, n, "align") and open) {
        p.next();
        p.next();
        try decls.alignment(p, a);
        try p.expect(.r_paren);
        return true;
    }
    if (eql(u8, n, "uuid") and open) {
        p.next();
        p.next();
        a.linkage.uuid = try uuid(p);
        a.links = true;
        try p.expect(.r_paren);
        return true;
    }
    // The section of a variable, or of a function's code.
    if ((eql(u8, n, "allocate") or eql(u8, n, "code_seg")) and open) {
        p.next();
        p.next();
        const s = p.u.text(p.token().sym);
        if (!p.at(.string_lit) or s.len < 3 or s[0] != '"') return p.fail("the name of a section is expected here");
        a.linkage.section = try p.u.symbols.intern(s[1 .. s.len - 1]);
        a.links = true;
        p.next();
        try p.expect(.r_paren);
        return true;
    }
    const Flag = struct { []const u8, []const u8 };
    inline for ([_]Flag{
        .{ "thread", "thread" },
        .{ "selectany", "selectany" },
        .{ "novtable", "novtable" },
        .{ "empty_bases", "empty_bases" },
    }) |f| if (eql(u8, n, f[0])) {
        p.next();
        @field(a, f[1]) = true;
        return true;
    };
    if (eql(u8, n, "naked")) {
        p.next();
        a.linkage.naked = true;
        a.links = true;
        a.no_inline = true;
        return true;
    }
    // They change what the program does, and are not carried out.
    for ([_][]const u8{ "property", "appdomain", "process", "dynamicbase" }) |x| {
        if (eql(u8, n, x)) return p.failAt(where, "__declspec({s}) is not supported", p.token().sym);
    }
    return false;
}

/// `"{...}"`, `"..."`: lower case and without braces, as `__uuidof` finds it.
fn uuid(p: *Parser) Error!base.Sym {
    const s = p.u.text(p.token().sym);
    if (!p.at(.string_lit) or s.len < 2 or s[0] != '"') return p.fail("a GUID in quotes is expected here");
    var x = s[1 .. s.len - 1];
    if (x.len == 38 and x[0] == '{' and x[37] == '}') x = x[1..37];
    if (x.len != 36) return p.fail("this is no GUID");
    var buf: [36]u8 = undefined;
    for (x, &buf, 0..) |c, *to, i| {
        const dash = i == 8 or i == 13 or i == 18 or i == 23;
        if (if (dash) c != '-' else !std.ascii.isHex(c)) return p.fail("this is no GUID");
        to.* = std.ascii.toLower(c);
    }
    p.next();
    return p.u.symbols.intern(&buf);
}

/// The attribute `n` of `scope`, which has been read; its arguments have not. False: another one.
pub fn word(p: *Parser, a: *Attributes, scope: []const u8, n: []const u8) Error!bool {
    const t = p.u.target;
    if (eql(u8, scope, "msvc")) {
        if (eql(u8, n, "no_unique_address")) a.no_unique_address = t.msvc();
        if (eql(u8, n, "forceinline")) a.always_inline = true;
        if (eql(u8, n, "noinline")) a.no_inline = true;
        if (p.at(.l_paren)) try p.skipBalanced();
        return true;
    }
    // Of the standard: Visual C++ and Clang for it do as if it were not there, and libraries know.
    if (t.msvc() and eql(u8, n, "no_unique_address")) return true;
    if (t.os == .windows and eql(u8, n, "selectany")) {
        a.selectany = true;
        return true;
    }
    if (t.msvc()) if (std.meta.stringToEnum(enum { ptr32, ptr64, sptr, uptr }, n)) |w| {
        switch (w) {
            .ptr32 => a.pointer_size = 4,
            .ptr64 => a.pointer_size = 8,
            .sptr, .uptr => a.uptr = w == .uptr,
        }
        return true;
    };
    if (try others(p, a, n)) return true;
    if (!t.hasConventions() and !(t.msvc() and eql(u8, n, "vectorcall"))) return false;
    const c = std.meta.stringToEnum(types.Convention, n) orelse return false;
    if (@backingInt(c) > @backingInt(types.Convention.vectorcall) or c == .usual) return false;
    switch (a.convention) {
        .regparm1, .regparm2, .regparm3 => {
            if (c == .cdecl) return true;
            return p.fail("regparm together with another way to call a function is not supported");
        },
        else => {},
    }
    a.convention = c;
    return true;
}

/// Ways to call a function that have no keyword.
fn others(p: *Parser, a: *Attributes, n: []const u8) Error!bool {
    const where = p.loc();
    if (eql(u8, n, "ms_abi") or eql(u8, n, "sysv_abi")) {
        a.convention = if (n[0] == 'm') .ms_abi else .sysv_abi;
        return true;
    }
    if (eql(u8, n, "regparm") and p.at(.l_paren)) {
        p.next();
        const k = try constant.unsigned(p, try exprs.constantExpression(p));
        try p.expect(.r_paren);
        if (p.u.target.arch != .x86) return true;
        if (k > 3) return p.failAt(where, "regparm takes a number from 0 to 3", none);
        if (k == 0) return true;
        if (a.convention != .usual and a.convention != .cdecl) return p.failAt(where, "regparm together with another way to call a function is not supported", none);
        a.convention = ([_]types.Convention{ .regparm1, .regparm2, .regparm3 })[@intCast(k - 1)];
        return true;
    }
    if (eql(u8, n, "pcs") and p.at(.l_paren)) {
        p.next();
        const s = p.u.text(p.token().sym);
        if (!p.at(.string_lit)) return p.fail("a string is expected here");
        p.next();
        try p.expect(.r_paren);
        if (!p.u.target.arch.isArm()) return true;
        if (!eql(u8, s, "\"aapcs\"")) return p.failAt(where, "of 'pcs' only \"aapcs\" is supported", none);
        a.convention = .aapcs;
        return true;
    }
    if (p.u.target.arch == .aarch64 and (eql(u8, n, "aarch64_vector_pcs") or eql(u8, n, "aarch64_sve_pcs"))) {
        a.convention = if (n[8] == 'v') .vector_pcs else .sve_pcs;
        return true;
    }
    for ([_][]const u8{ "aarch64_vector_pcs", "aarch64_sve_pcs", "preserve_most", "preserve_all", "preserve_none", "swiftcall", "swiftasynccall", "regcall", "pascal" }) |x| {
        if (eql(u8, n, x)) return p.failAt(where, "this way to call a function is not supported", none);
    }
    return false;
}

/// What `__declspec` says about the storage of a variable.
pub fn storage(s: *decls.Spec) void {
    if (s.attributes.thread) {
        // As `__thread`: it never needs code to begin.
        s.flags.thread_local = true;
        s.flags.constinit = true;
    }
    if (s.attributes.selectany) {
        // Every file that has it brings it along, and the linker takes one.
        s.flags.@"inline" = true;
        s.attributes.used = true;
    }
}
