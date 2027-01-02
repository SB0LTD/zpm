//! @zpm/cxx: pragmas that change what the program does, besides `pack` (decl.sig) and those of the
//! preprocessor: `weak`, `redefine_extname`, access to the floating-point environment, and the
//! options of GCC. What is not carried out here and would change the program is an error; the
//! others are for other compilers, or advice.

const std = @import("std");
const base = @import("base.sig");
const unit = @import("unit.sig");
const parser = @import("parser.sig");
const decls = @import("decl.sig");
const x86_vectors = @import("x86_vectors.sig");

const none = base.none;
const Error = base.Error;
const Parser = parser.Parser;
const eql = std.mem.eql;

const Words = struct {
    it: std.mem.TokenIterator(u8, .any),
    first: []const u8,
    second: []const u8,

    fn of(text: []const u8) Words {
        var it = std.mem.tokenizeAny(u8, text, " \t(,)=");
        const first = it.next() orelse "";
        return .{ .first = first, .second = it.next() orelse "", .it = it };
    }
    fn next(w: *Words) []const u8 {
        return w.it.next() orelse "";
    }
};
const Word = struct { []const u8, []const u8 };
fn isIn(w: *const Words, list: []const Word) bool {
    for (list) |x| if (eql(u8, w.first, x[0]) and (x[1].len == 0 or eql(u8, w.second, x[1]))) return true;
    return false;
}

/// Whether the parser has to see it. The preprocessor asks.
pub fn reaches(text: []const u8) bool {
    const w: Words = .of(text);
    return changesCode(text) or isIn(&w, &.{
        .{ "STDC", "FENV_ACCESS" }, .{ "fenv_access", "" }, .{ "float_control", "" },
        .{ "GCC", "push_options" }, .{ "GCC", "pop_options" }, .{ "GCC", "reset_options" }, .{ "GCC", "target" },
    });
}

/// Whether the pragma `text`, which nothing here carries out, would change what the program does.
fn changesCode(text: []const u8) bool {
    var w: Words = .of(text);
    if (isIn(&w, &.{.{ "ms_struct", "" }})) return !std.ascii.eqlIgnoreCase(w.second, "off") and !eql(u8, w.second, "reset");
    if (isIn(&w, &.{.{ "STDC", "FENV_ROUND" }})) return !eql(u8, w.next(), "FE_DYNAMIC");
    return isIn(&w, &.{
        .{ "clang", "section" }, .{ "clang", "fp" }, .{ "scalar_storage_order", "" }, .{ "init_seg", "" }, .{ "code_seg", "" },
        .{ "data_seg", "" },     .{ "bss_seg", "" }, .{ "const_seg", "" },            .{ "alloc_text", "" }, .{ "options", "align" },
        .{ "extern_prefix", "" },
    }) and !(eql(u8, w.first, "clang") and eql(u8, w.second, "fp") and isContract(text));
}
/// `clang fp contract(...)` only allows, or forbids what is not done: the preprocessor has read it.
fn isContract(text: []const u8) bool {
    for ([_][]const u8{ "reassociate", "exceptions", "eval_method", "reciprocal" }) |x| if (std.mem.find(u8, text, x) != null) return false;
    return true;
}

/// `text` changes whether the code after it reads or sets the floating-point environment. Null: it
/// says nothing about that.
fn exactness(text: []const u8) ?bool {
    var w: Words = .of(text);
    var state = w.second;
    if (eql(u8, w.first, "STDC") and eql(u8, w.second, "FENV_ACCESS")) state = w.next() else if (eql(u8, w.first, "float_control")) {
        // `precise, off` allows more than is done, and `push` and `pop` are about that.
        if (!eql(u8, w.second, "except")) return null;
        state = w.next();
    } else if (!eql(u8, w.first, "fenv_access")) return null;
    return std.ascii.eqlIgnoreCase(state, "on");
}

/// Its code stays as it was written: nothing is computed before the program runs, moved or left out.
pub fn markExact(p: *Parser, f: u32) Error!void {
    p.u.decl(f).flags.no_inline = true;
    return decls.setLinkage(p, f, &.{ .links = true, .linkage = .{ .exact_math = true } });
}

/// Whether `GCC target("+sve", "arch=armv8-a+crc")` only asks for more than the processor has. On ARM64 that
/// changes nothing: the functions of the headers and the assembler do not ask what there is.
fn addsOnly(text: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, text[(std.mem.findScalar(u8, text, '(') orelse return false) + 1 ..], ",\" )");
    var n: u32 = 0;
    while (it.next()) |x| : (n += 1) {
        if ((x[0] != '+' and !std.mem.startsWith(u8, x, "arch=")) or std.mem.indexOf(u8, x, "+no") != null) return false;
    }
    return n != 0;
}
test "options of ARM64 that only add" {
    try std.testing.expect(addsOnly("GCC target(\"+sve\")") and addsOnly("GCC target (\"arch=armv8-a+crc\", \"+sve2\")"));
    for ([_][]const u8{ "GCC target(\"+nosimd\")", "GCC target(\"general-regs-only\")", "GCC target()", "GCC target" }) |x| try std.testing.expect(!addsOnly(x));
}

/// The pragma at hand, outside of a function or inside one.
pub fn take(p: *Parser) Error!void {
    const u = p.u;
    const text = u.text(p.token().sym);
    const where = p.loc();
    var w: Words = .of(text);
    if (exactness(text)) |on| {
        p.exact_math = on;
        if (on and p.function != none) try markExact(p, p.function);
        return p.next();
    }
    if (eql(u8, w.first, "weak")) return weak(p, text);
    if (eql(u8, w.first, "redefine_extname")) {
        const to = w.next();
        if (to.len == 0) return p.fail("#pragma redefine_extname needs two names");
        const from = try u.symbols.intern(w.second);
        if (u.rename_count == u.renames.len) return p.unsupported("this many #pragma redefine_extname are not supported");
        u.renames[u.rename_count] = .{ from, try u.symbols.intern(to) };
        u.rename_count += 1;
        for (0..u.decls.len) |d| u.rename(@intCast(d));
        return p.next();
    }
    if (eql(u8, w.first, "GCC")) {
        const Which = enum { push_options, pop_options, reset_options, target };
        if (std.meta.stringToEnum(Which, w.second)) |which| {
            // Without `target` the options are advice.
            const x86 = u.target.arch == .x86 or u.target.arch == .x86_64;
            const more = u.target.arch == .aarch64 and addsOnly(text);
            if (!x86 and which == .target and !more) return p.unsupported("#pragma GCC target is not supported for this processor");
            if (x86) switch (which) {
                .push_options => try x86_vectors.addRegion(p, .push, x86_vectors.regionOf(p)),
                .pop_options => x86_vectors.endOptions(p),
                .reset_options => try x86_vectors.addRegion(p, .option, none),
                .target => try x86_vectors.optionRegion(p, text),
            };
            return p.next();
        }
    }
    // Visual C++ wants a section announced; what is put into one says what it is made for.
    if (changesCode(text)) return p.failAt(where, "this pragma is not supported yet", none);
    if (std.mem.cutPrefix(u8, text, "clang attribute")) |rest| try x86_vectors.region(p, rest);
    return p.next();
}

/// `weak a` and `weak a = b`.
fn weak(p: *Parser, text: []const u8) Error!void {
    const u = p.u;
    const rest = text["weak".len..];
    const equal = std.mem.indexOfScalar(u8, rest, '=');
    const name = std.mem.trim(u8, rest[0 .. equal orelse rest.len], " \t");
    if (name.len == 0 or std.mem.indexOfAny(u8, name, " \t,()") != null) return p.unsupported("#pragma weak with anything but a name is not supported");
    // Names of C++ are not looked up by what the linker calls them.
    if (std.mem.startsWith(u8, name, "_Z")) return p.unsupported("#pragma weak with a mangled name is not supported");
    if (u.weak_count == u.weak_names.len) return p.unsupported("this many #pragma weak are not supported");
    const sym = try u.symbols.intern(name);
    if (equal) |i| {
        const to = std.mem.trim(u8, rest[i + 1 ..], " \t");
        if (to.len == 0 or std.mem.indexOfAny(u8, to, " \t,()") != null) return p.unsupported("#pragma weak with anything but a name is not supported");
        if (u.weak_alias_count == u.weak_aliases.len) return p.unsupported("this many #pragma weak are not supported");
        u.weak_aliases[u.weak_alias_count] = .{ .name = sym, .to = try u.symbols.intern(to), .loc = p.loc() };
        u.weak_alias_count += 1;
    }
    u.weak_names[u.weak_count] = sym;
    u.weak_count += 1;
    for (0..u.decls.len) |d| u.weaken(@intCast(d));
    return p.next();
}

/// At the end of the file: the second names of `#pragma weak a = b`.
pub fn finish(p: *Parser) Error!void {
    const u = p.u;
    const global = unit.Unit.global;
    for (u.weak_aliases[0..u.weak_alias_count]) |k| {
        const b = u.named(global, k.to);
        const to = if (b == none) none else u.target_of(b);
        if (to == none or !u.decl(to).flags.defined or (u.decl(to).kind != .function and u.decl(to).kind != .variable) or (u.decl(to).kind == .function and !u.decl(to).flags.c_linkage)) return p.failAt(k.loc, "#pragma weak: '{s}' is not defined in this file", k.to);
        const x = u.decl(to).*;
        const a = u.named(global, k.name);
        var d = if (a == none) none else u.target_of(a);
        if (d == none) {
            d = try u.declare(.{ .kind = x.kind, .name = k.name, .loc = k.loc, .scope = global, .ty = x.ty, .flags = .{ .c_linkage = true, .@"extern" = x.kind == .variable, .weak = true } });
            if (x.kind == .function) u.decl(d).x = try u.funcs.add(.{});
        } else if (u.decl(d).kind != x.kind or u.decl(d).flags.defined) return p.failAt(k.loc, "#pragma weak: '{s}' is defined itself", k.name);
        try decls.setLinkage(p, d, &.{ .links = true, .linkage = .{ .alias = k.to } });
    }
}

test "pragmas the parser sees" {
    for ([_][]const u8{ "STDC FENV_ACCESS OFF", "fenv_access (on)", "ms_struct on", "clang section bss=\"x\"", "GCC target(\"avx2\")", "clang fp exceptions(strict)" }) |x| try std.testing.expect(reaches(x));
    for ([_][]const u8{ "STDC FP_CONTRACT ON", "ms_struct off", "GCC optimize(\"O3\")", "clang fp contract(fast)", "omp parallel", "STDC FENV_ROUND FE_DYNAMIC", "" }) |x| try std.testing.expect(!reaches(x));
    try std.testing.expectEqual(true, exactness("STDC FENV_ACCESS ON"));
    try std.testing.expectEqual(false, exactness("fenv_access(off)"));
    try std.testing.expectEqual(true, exactness("float_control(except, on)"));
    try std.testing.expectEqual(null, exactness("float_control(precise, off, push)"));
}
