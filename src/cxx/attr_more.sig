//! @zpm/cxx: attributes of GNU C for systems and boards: functions that an interrupt calls, names
//! with versions, memory that is not cleared, variables that several files begin.

const std = @import("std");
const base = @import("base.sig");
const unit = @import("unit.sig");
const exprs = @import("expr.sig");
const constant = @import("constant.sig");
const decls = @import("decl.sig");
const Parser = @import("parser.sig").Parser;

const none = base.none;
const Error = base.Error;
const Sym = base.Sym;
const Attributes = decls.Attributes;
const eql = std.mem.eql;

/// How a processor comes to a function.
pub const Interrupt = enum {
    no,
    yes,
    /// RISC-V: in the supervisor's mode.
    supervisor,
    /// AVR: others wait for its end.
    signal,
};

/// Names of one function with versions: `name@VERSION`, `name@@VERSION`.
pub const Versions = struct {
    list: [8]Sym = @splat(none),
    len: u8 = 0,
    /// More than there is room for: an error where they are written.
    full: bool = false,

    pub fn add(v: *Versions, s: Sym) void {
        for (v.list[0..v.len]) |x| if (x == s) return;
        if (v.len == v.list.len) {
            v.full = true;
            return;
        }
        v.list[v.len] = s;
        v.len += 1;
    }
    pub fn join(v: *Versions, other: Versions) void {
        for (other.list[0..other.len]) |s| v.add(s);
        v.full = v.full or other.full;
    }
};

const Word = enum {
    interrupt,
    interrupt_handler,
    signal,
    symver,
    availability,
    common,
    nocommon,
    weak_import,
    internal_linkage,
    optnone,
    progmem,
    noinit,
    persistent,
    scalar_storage_order,
    patchable_function_entry,
};

/// ARM: 0 for those that go on at the instruction before the address they are given, 1 for the others.
/// MIPS: 0 when the interrupt controller says how urgent it is, otherwise the number of its line and 1.
fn kindOf(arm: bool, s: []const u8) ?u8 {
    if (s.len == 0) return 0;
    if (arm) {
        for ([_][]const u8{ "IRQ", "FIQ", "ABORT", "SWI", "UNDEF" }, [_]u8{ 0, 0, 0, 1, 1 }) |name, k| if (eql(u8, s, name)) return k;
        return null;
    }
    if (eql(u8, s, "eic")) return 0;
    const line = std.mem.cutPrefix(u8, s, "vector=") orelse s;
    for ([_][]const u8{ "sw0", "sw1", "hw0", "hw1", "hw2", "hw3", "hw4", "hw5" }, 1..) |name, k| if (eql(u8, line, name)) return @intCast(k);
    return null;
}

/// The attribute `n`, which has been read, with its arguments. False when it is none of these.
pub fn word(p: *Parser, a: *Attributes, n: []const u8, open: bool, where: u32) Error!bool {
    const t = p.u.target;
    // What the loader or the kernel would look for: without it the program would read other places
    // than it means.
    if (t.arch.isBpf()) for ([_][]const u8{ "preserve_access_index", "preserve_static_offset", "btf_type_tag", "btf_decl_tag" }) |tag|
        if (eql(u8, n, tag)) return p.failAt(where, "the attribute '{s}' of programs for BPF is not supported", try p.u.symbols.intern(n));
    const which = std.meta.stringToEnum(Word, n) orelse return false;
    const x = &a.linkage;
    const elf = t.os == .linux and !t.arch.isWasm();
    switch (which) {
        .interrupt, .interrupt_handler => {
            x.interrupt = .yes;
            // ARM's says which of its interrupts it is, RISC-V's in which mode it comes.
            if (open) {
                p.next();
                if (!p.at(.r_paren)) {
                    const s = try text(p);
                    if (t.arch == .riscv32 or t.arch == .riscv64) {
                        if (eql(u8, s, "supervisor")) x.interrupt = .supervisor else if (!eql(u8, s, "machine")) return p.failAt(where, "this kind of interrupt is not known", none);
                    }
                    if (t.arch.isArm() or t.arch.isMips()) x.interrupt_kind = kindOf(t.arch.isArm(), s) orelse return p.failAt(where, "this kind of interrupt is not known", none);
                }
                try p.expect(.r_paren);
            }
            // It begins and ends as no other function does.
            a.no_inline = true;
        },
        .signal => {
            if (t.arch != .avr) return p.failAt(where, "functions that an interrupt calls are not supported on this processor", none);
            x.interrupt = .signal;
            a.no_inline = true;
        },
        .symver => {
            if (!elf) return p.failAt(where, "versions of names are known on ELF targets only", none);
            if (!open) return p.fail("'(' is expected here");
            p.next();
            while (true) {
                const s = try text(p);
                if (std.mem.indexOfScalar(u8, s, '@') == null) return p.failAt(where, "a name with a version is 'name@VERSION' or 'name@@VERSION'", none);
                x.versions.add(try p.u.symbols.intern(s));
                if (!p.eat(.comma)) break;
            }
            try p.expect(.r_paren);
        },
        .availability => {
            if (!open) return p.fail("'(' is expected here");
            if (!try isNewer(p)) return true;
            // The system the program runs on may not have it: its address is 0 then.
            x.weak_import = true;
            a.objc.weak_import = true;
        },
        .common => x.common = true,
        .nocommon => x.common = false,
        .weak_import => x.weak_import = true,
        .internal_linkage => x.internal = true,
        // Its code is as it was written.
        .optnone => {
            x.exact_math = true;
            a.no_inline = true;
        },
        .progmem => {
            if (t.arch != .avr) return false;
            x.section = try p.u.symbols.intern(".progmem.data");
        },
        .noinit, .persistent => {
            if (!elf) return p.failAt(where, "there is no memory of this kind on this system", none);
            x.section = try p.u.symbols.intern(if (which == .noinit) ".noinit" else ".persistent");
        },
        .scalar_storage_order => {
            if (!open) return p.fail("'(' is expected here");
            p.next();
            const s = try text(p);
            const big = eql(u8, s, "big-endian");
            if (!big and !eql(u8, s, "little-endian")) return p.failAt(where, "this is no order of bytes", none);
            if (big != t.isBig()) return p.failAt(where, "numbers in the other order of bytes are not supported", none);
            try p.expect(.r_paren);
            return true;
        },
        .patchable_function_entry => {
            if (!open) return p.fail("'(' is expected here");
            p.next();
            while (true) {
                if (try constant.unsigned(p, try exprs.constantExpression(p)) != 0) return p.failAt(where, "room for instructions in front of a function is not supported", none);
                if (!p.eat(.comma)) break;
            }
            try p.expect(.r_paren);
            return true;
        },
    }
    if (open and p.at(.l_paren)) try p.skipBalanced();
    a.links = true;
    return true;
}

/// At `(macos, introduced=11.0, ...)`, which it steps over: whether this came after the oldest system
/// that the program is for.
fn isNewer(p: *Parser) Error!bool {
    const u = p.u;
    p.next();
    const system = if (p.at(.ident)) u.text(p.token().sym) else "";
    const here = u.target.oldest != 0 and (eql(u8, system, "macos") or eql(u8, system, "macosx"));
    var newer = false;
    var depth: u32 = 0;
    while (depth != 0 or !p.at(.r_paren)) {
        if (p.at(.eof)) return p.fail("')' is expected here");
        if (p.at(.l_paren)) depth += 1;
        if (p.at(.r_paren)) depth -= 1;
        const introduced = depth == 0 and p.at(.ident) and eql(u8, u.text(p.token().sym), "introduced");
        p.next();
        if (!introduced or !p.eat(.equal) or !p.at(.number)) continue;
        // `10.15.4` is one number to the preprocessor, `10_15` too.
        var parts: [3]u32 = .{ 0, 0, 0 };
        var k: usize = 0;
        for (u.text(p.token().sym)) |c| switch (c) {
            '0'...'9' => parts[k] = parts[k] *| 10 +| (c - '0'),
            '.', '_' => {
                k += 1;
                if (k == parts.len) return p.fail("a version has three numbers at most");
            },
            else => return p.fail("a version is expected here"),
        };
        p.next();
        const version = (@as(u32, @min(parts[0], 0xffff)) << 16) | (@as(u32, @min(parts[1], 0xff)) << 8) | @min(parts[2], 0xff);
        if (here and version > u.target.oldest) newer = true;
    }
    p.next();
    return newer;
}

/// A string in quotes, stepped over.
fn text(p: *Parser) Error![]const u8 {
    const s = p.u.text(p.token().sym);
    if (!p.at(.string_lit) or s.len < 3 or s[0] != '"') return p.fail("a name in quotes is expected here");
    p.next();
    return s[1 .. s.len - 1];
}

test "versions are kept once" {
    var v: Versions = .{};
    v.add(3);
    v.add(4);
    v.add(3);
    try std.testing.expectEqual(@as(u8, 2), v.len);
    var w: Versions = .{};
    for (0..9) |i| w.add(@intCast(i));
    try std.testing.expect(w.full and w.len == 8);
    v.join(w);
    try std.testing.expect(v.full);
}
