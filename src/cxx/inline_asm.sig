//! @zpm/cxx: `asm` statements as GCC has them, and `asm` outside of functions: from the tokens to
//! the code. The operands get their registers here, the assembler (src/assembler) puts them into
//! the text, and the whole becomes one step of the function that reads and writes those registers.
//!
//! The tree `asm_stmt`: `a` the text, `b` a list: how many outputs, inputs and clobbers, then
//! name, constraint and expression of each operand, then the clobbers, then the labels of `asm goto`.
//! `alt`: without operands, where `%` means nothing. `sub` 1 and 2: in the syntax of Intel (ms_asm.sig);
//! 2: the text uses the frame pointer.
//!
//! `asm goto`: its labels are numbers behind the text (`7700:`); each puts its place in the list into a
//! register, and the code after the `asm` looks at that. So what the text writes is there on all ways,
//! and what the blocks in between have to destroy is destroyed.
//!
//! Masks and vectors of a size that the code generator has no registers for go in and out through memory: text
//! next to that of the `asm` moves them (`choice` and `wideText` in asm_more.sig).
//!
//! Not done, with an error at its place: flags as outputs (`=@cc`) are only here for x86 and ARM64, and there is
//! no `asm goto` on WebAssembly and BPF. The processors besides x86-64 and ARM64 are in asm_more.sig.

const std = @import("std");
const opt = @import("opt");
const assembler = @import("assembler");
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const parser = @import("parser.sig");
const exprs = @import("expr.sig");
const checks = @import("check.sig");
const convert_ = @import("convert.sig");
const lower = @import("lower.sig");
const more = @import("asm_more.sig");
const stmts = @import("stmt.sig");
const registers = @import("registers.sig");

const expansion = assembler.inline_asm;
const V = opt.ir.V;
const Ty = opt.ir.Ty;
const Loc = opt.ir.Loc;
const none = base.none;
const Error = base.Error;
const Arch = @import("target.sig").Target.Arch;
const Type = types.Type;
const Parser = parser.Parser;
const Lower = lower.Lower;
const Ref = lower.Ref;
const Value = lower.Value;
const LVal = lower.LVal;
const at = lower.at;
const eql = std.mem.eql;

const max_operands = 30;
const max_labels = 30;
/// The number of the first label; no program has labels like that.
const first_label = 7700;

// ---- reading ----

/// A string without a prefix.
fn string(p: *Parser) Error!u32 {
    const where = p.loc();
    if (!p.at(.string_lit)) return p.fail("a string is expected here");
    const e = try exprs.readString(p);
    const x = p.u.tree(e);
    if (x.op != .string or p.u.types.kind(p.u.types.node(x.ty).a) != .char) return p.failAt(where, "this kind of string is not possible here", none);
    return e;
}
fn textOf(u: *const unit.Unit, e: u32) []const u8 {
    const x = u.tree(e);
    return u.strings.items[x.a..][0..x.b];
}

/// `asm("...");` outside of functions.
pub fn global(p: *Parser) Error!void {
    const u = p.u;
    p.next();
    try p.expect(.l_paren);
    const e = try string(p);
    try p.expect(.r_paren);
    try p.expect(.semi);
    if (u.last_asm == none) u.first_asm = e else u.tree(u.last_asm).c = e;
    u.last_asm = e;
    try @import("kept.sig").item(p, .{ .kind = .file_asm, .a = e, .loc = u.tree(e).loc, .scope = p.scope });
}

/// An `asm` statement.
pub fn statement(p: *Parser) Error!u32 {
    const u = p.u;
    const where = p.loc();
    p.next();
    var jumps = false;
    while (true) switch (p.kind()) {
        .kw_volatile, .kw_inline => p.next(),
        .kw_goto => {
            jumps = true;
            p.next();
        },
        else => break,
    };
    try p.expect(.l_paren);
    const template = try string(p);
    const mark = u.stack.len;
    _ = try u.stack.addAll(&.{ 0, 0, 0 });
    // Outputs, inputs, clobbers.
    var part: u32 = 0;
    var labels: u32 = 0;
    while (true) {
        part += if (p.eat(.colon)) @as(u32, 1) else if (p.eat(.colon_colon)) 2 else break;
        if (part > @as(u32, if (jumps) 4 else 3)) return p.fail("')' is expected here");
        if (p.at(.colon) or p.at(.colon_colon) or p.at(.r_paren)) continue;
        while (true) {
            if (part == 4) {
                if (!p.at(.ident)) return p.fail("the name of a label is expected here");
                _ = try u.stack.add(try stmts.label(p, p.token().sym));
                p.next();
                labels += 1;
                if (!p.eat(.comma)) break;
                continue;
            }
            if (part == 3) {
                _ = try u.stack.add(try string(p));
            } else try operand(p, part == 1);
            u.stack.items[mark + part - 1] += 1;
            if (!p.eat(.comma)) break;
        }
    }
    try p.expect(.r_paren);
    try p.expect(.semi);
    if (jumps and labels == 0) return p.failAt(where, "asm goto needs labels", none);
    if (labels > max_labels) return p.failAt(where, "asm goto with more than 30 labels is not supported", none);
    if (u.stack.items[mark] + u.stack.items[mark + 1] > max_operands) return p.failAt(where, "asm with more than 30 operands is not supported yet", none);
    return p.make(.{ .op = .asm_stmt, .a = template, .b = try u.popList(mark), .loc = where, .flags = .{ .alt = part == 0 } });
}

/// `[name] "constraint" (expression)`
fn operand(p: *Parser, is_output: bool) Error!void {
    const u = p.u;
    var name: base.Sym = none;
    if (p.eat(.l_square)) {
        name = p.token().sym;
        if (!p.at(.ident)) return p.fail("the name of the operand is expected here");
        p.next();
        try p.expect(.r_square);
    }
    const where = p.loc();
    const constraint = try string(p);
    const text = textOf(u, constraint);
    const writes = text.len != 0 and (text[0] == '=' or text[0] == '+');
    if (writes != is_output) return p.failAt(where, if (is_output) "the constraint of an output begins with '=' or '+'" else "only an output is written", none);
    try p.expect(.l_paren);
    var e = try exprs.expression(p);
    try p.expect(.r_paren);
    if (!p.isDependentTree(e)) {
        if (is_output) try checks.mustChange(p, e) else e = try convert_.rvalue(p, e);
        if (u.types.kind(u.tree(e).ty) == .void) return p.failAt(u.tree(e).loc, "a value is expected here", none);
    }
    _ = try u.stack.addAll(&.{ name, constraint, e });
}

// ---- constraints ----

/// What the first alternative of a constraint allows.
const Want = struct {
    gp: u32 = 0,
    sse: u32 = 0,
    mem: bool = false,
    /// Constants from `lo` to `hi`.
    imm: bool = false,
    lo: i64 = std.math.minInt(i64),
    hi: i64 = std.math.maxInt(i64),
    /// And only those an instruction can hold.
    form: more.Immediate = .any,
    /// Whatever is there.
    any: bool = false,
    tied: ?u32 = null,
    /// Read and written.
    both: bool = false,
    /// One register by name.
    fixed: bool = false,
    /// The top of the x87 stack, or the one below.
    st: ?u3 = null,
    /// `f`: any place of the x87 stack; `st` says which one it got.
    any_st: bool = false,
    /// eax and edx: together for two words, one of them for less.
    pair: bool = false,
    /// PowerPC: a register for vectors of 16 bytes; x86: one of MMX.
    wide: bool = false,
    /// x86: a mask; vectors in registers where no float is. See `Asked` in asm_more.sig.
    mask: u32 = 0,
    beside: u32 = 0,
    pin: ?more.Outside = null,
    /// BPF: see asm_more.sig.
    half: bool = false,
    /// `=@ccz`: not a register of the text, but whether this condition holds behind it.
    flag: []const u8 = "",
};

const Item = struct {
    tree: u32 = 0,
    name: []const u8 = "",
    want: Want = .{},
    ty: Type = .basic(.void),
    size: u32 = 0,
    out: bool = false,
    lval: LVal = undefined,
    /// Where it is during the text.
    reg: ?u32 = null,
    /// The rest of a value of two registers. Each of them has `half` bytes.
    second: ?u32 = null,
    half: u32 = 0,
    /// The code generator changes these registers between instructions, or they belong to the system: around
    /// the text the value is in these.
    via: [2]?u32 = .{ null, null },
    /// Text next to the asm moves it from memory and back: see `wideText` in asm_more.sig.
    wide: ?more.Wide = null,
    /// Its address is in `reg`.
    mem: bool = false,
    /// Its value is that far above the stack pointer: no register was left for an address.
    pushed: ?u32 = null,
    /// It is a copy, and there is the address to bring it back to.
    home: ?u32 = null,
    imm: ?expansion.Operand.Value = null,

    /// It is on the x87 stack.
    fn isApart(it: *const Item) bool {
        return it.want.st != null;
    }
    /// The bits of its registers.
    fn span(it: *const Item, arch: Arch) u32 {
        return if (it.second) |x| State.bit(it.reg.?) | State.bit(x) else State.span(arch, it.reg.?, it.size);
    }
    fn regs(it: *const Item) [2]?u32 {
        return .{ it.reg, it.second };
    }
    /// The register for the code generator.
    fn near(it: *const Item, k: usize) u32 {
        return it.via[k] orelse it.regs()[k].?;
    }
    fn hasRegister(it: *const Item) bool {
        return it.imm == null and !it.mem and it.pushed == null and !it.isApart() and it.wide == null;
    }
};

const x86_gp = [_][]const u8{ "rax", "rcx", "rdx", "rbx", "rsp", "rbp", "rsi", "rdi", "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15" };

/// The processors this file knows by itself.
fn hasOwn(l: *const Lower) bool {
    return l.m.arch == .x86_64 or l.m.arch == .aarch64;
}
/// The most bytes in one register.
fn most(l: *const Lower, is_vector: bool) u32 {
    if (!is_vector) return if (l.m.arch == .avr) 8 else l.word();
    return if (hasOwn(l) or l.m.arch == .x86) 16 else 8;
}

pub fn regName(l: *Lower, loc: u32) lower.Error![]const u8 {
    var buf: [8]u8 = undefined;
    return l.format("{s}", .{try more.regName(l.m.arch, loc, &buf)});
}

/// The same for a value of `size` bytes.
fn sizedName(l: *Lower, loc: u32, size: u32) lower.Error![]const u8 {
    var buf: [8]u8 = undefined;
    return l.format("{s}", .{try more.sizedName(l.m.arch, loc, size, &buf)});
}

/// A register to memory `off` bytes behind the address in another.
fn storeText(l: *Lower, loc: u32, size: u32, to: u32, off: u32) lower.Error![]const u8 {
    var buf: [160]u8 = undefined;
    return l.format("{s}", .{try more.storeText(l.m.arch, loc, size, to, off, &buf)});
}
fn moveText(l: *Lower, to: u32, from: u32, size: u32) lower.Error![]const u8 {
    var buf: [160]u8 = undefined;
    return l.format("{s}", .{try more.moveText(l.m.arch, to, from, size, &buf)});
}
fn wideText(l: *Lower, w: more.Wide, p: u32, store: bool) lower.Error![]const u8 {
    var buf: [160]u8 = undefined;
    return l.format("{s}", .{try more.wideText(l.m.arch, w, p, store, &buf)});
}
fn wideName(l: *Lower, w: more.Wide) lower.Error![]const u8 {
    var buf: [8]u8 = undefined;
    return l.format("{s}", .{try more.wideName(w, &buf)});
}

const Named = union(enum) { loc: u32, nothing };

/// A register by any of its names, for clobbers and register variables.
fn named(l: *const Lower, name0: []const u8) ?Named {
    var name = name0;
    while (name.len != 0 and (name[0] == '%' or name[0] == '#')) name = name[1..];
    for ([_][]const u8{ "memory", "cc", "flags", "dirflag", "fpsr", "fpcr", "mxcsr", "redzone" }) |x| if (eql(u8, name, x)) return .nothing;
    if (!hasOwn(l)) return switch (more.named(l.m.arch, name) orelse return null) {
        .loc => |loc| .{ .loc = loc },
        .nothing => .nothing,
    };
    if (l.m.arch == .x86_64) {
        for (x86_gp, 0..) |x, n| {
            const loc: Named = .{ .loc = Loc.gp(@intCast(n)) };
            if (eql(u8, name, x)) return loc;
            if (n < 8) {
                // ax, eax; al, ah; sil.
                if (eql(u8, name, x[1..])) return loc;
                if (name.len == 3 and name[0] == 'e' and eql(u8, name[1..], x[1..])) return loc;
                if (n < 4 and name.len == 2 and name[0] == x[1] and (name[1] == 'l' or name[1] == 'h')) return loc;
                if (n >= 4 and name.len == 3 and name[2] == 'l' and eql(u8, name[0..2], x[1..])) return loc;
            } else if (name.len == x.len + 1 and std.mem.startsWith(u8, name, x) and std.mem.findScalar(u8, "dwb", name[name.len - 1]) != null) return loc;
        }
        for ([_][]const u8{ "xmm", "ymm", "zmm" }) |x| if (std.mem.cutPrefix(u8, name, x)) |rest| {
            const n = std.fmt.parseInt(u32, rest, 10) catch return null;
            return if (n < 16) .{ .loc = Loc.sse(n) } else if (n < 32) .nothing else null;
        };
        // No value stays on the x87 stack between two steps of a function.
        if (eql(u8, name, "st") or (name.len == 5 and std.mem.startsWith(u8, name, "st(")) or (name.len == 3 and std.mem.startsWith(u8, name, "mm"))) return .nothing;
        // Masks of AVX-512 are in general registers everywhere else.
        if (name.len == 2 and name[0] == 'k' and name[1] >= '0' and name[1] <= '7') return .nothing;
        return null;
    }
    if (name.len < 2) return null;
    if (eql(u8, name, "lr")) return .{ .loc = Loc.gp(30) };
    if (eql(u8, name, "fp")) return .{ .loc = Loc.gp(29) };
    if (eql(u8, name, "sp")) return .{ .loc = Loc.gp(31) };
    for ([_][]const u8{ "nzcv", "ffr", "za", "zt0" }) |x| if (eql(u8, name, x)) return .nothing;
    const n = std.fmt.parseInt(u32, name[1..], 10) catch return null;
    if (n > 31) return null;
    return switch (name[0]) {
        'x', 'w', 'r' => if (n < 31) .{ .loc = Loc.gp(n) } else null,
        'v', 'q', 'd', 's', 'h', 'b', 'z' => .{ .loc = Loc.sse(n) },
        // The predicates of SVE, which nothing else uses.
        'p' => if (n < 16) .nothing else null,
        else => null,
    };
}

pub fn locOf(l: *const Lower, name: []const u8) ?u32 {
    return switch (named(l, name) orelse return null) {
        .loc => |loc| loc,
        .nothing => null,
    };
}

/// Registers an operand may be given where the constraint names none: not the stack and frame
/// pointers, and not those the code generator uses between instructions.
fn general(l: *const Lower) u32 {
    if (!hasOwn(l)) return more.general(l.m.arch);
    // Without vector registers there are two of x86-64 that it uses.
    const second: u32 = if (l.m.o.general_only or !l.m.o.implicit_float) 1 << 11 else 0;
    return if (l.m.arch == .x86_64) 0xffff & ~@as(u32, (1 << 4) | (1 << 5) | (1 << 10) | second) else 0x1ff8_ffff;
}
fn vectors(l: *const Lower) u32 {
    if (!hasOwn(l)) return more.vectors(l.m.arch);
    return if (l.m.arch == .x86_64) 0x1fff else 0x3fff_ffff;
}

/// One of the alternatives of a constraint, which stand between commas.
fn choice(text: []const u8, number: u32) []const u8 {
    var parts = std.mem.splitScalar(u8, text, ',');
    var last = parts.first();
    for (0..number) |_| last = parts.next() orelse return last;
    return last;
}

/// Which alternative to take: the first one where every input that has to be a constant is one.
fn alternative(l: *Lower, list: []const u32, count: usize) lower.Error!u32 {
    if (count == 0) return 0;
    const n = 1 + std.mem.count(u8, textOf(l.u, list[4]), ",");
    if (n == 1) return 0;
    search: for (0..n) |k| {
        for (list[0]..count) |i| {
            const o = list[3 + 3 * i ..][0..3];
            const w = try parse(l, o[1], @intCast(k));
            if (w.tied != null or w.gp != 0 or w.sse != 0 or w.mem or w.st != null or w.any_st or w.wide or w.mask != 0 or w.beside != 0) continue;
            const it: Item = .{ .tree = o[2], .want = w, .ty = l.u.tree(o[2]).ty.bare() };
            if (!w.imm or try constantOf(l, &it) == null) continue :search;
        }
        return @intCast(k);
    }
    return 0;
}

fn parse(l: *Lower, i: u32, which: u32) lower.Error!Want {
    const all = textOf(l.u, i);
    const text = choice(all, which);
    const x86 = l.m.arch == .x86_64;
    const unknown = "this constraint is not supported yet";
    if (std.mem.cutPrefix(u8, all, "=@cc")) |c| {
        const known = switch (l.m.arch) {
            .x86_64, .x86 => "a ae b be c e g ge l le na nae nb nbe nc ne ng nge nl nle no np ns nz o p pe po s z",
            .aarch64 => "eq ne cs hs cc lo mi pl vs vc hi ls ge lt gt le",
            else => return l.no(i, unknown),
        };
        var words = std.mem.tokenizeScalar(u8, known, ' ');
        // On 32-bit x86 only the first four have a byte.
        const set = if (l.m.arch == .x86) general(l) & 0xf else general(l);
        while (words.next()) |x| if (eql(u8, x, c)) return .{ .gp = set, .flag = c };
        return l.no(i, "this is no condition of the processor");
    }
    const both = all.len != 0 and all[0] == '+';
    if (!hasOwn(l)) {
        const c = more.letters(l.m.arch, text) orelse return l.no(i, unknown);
        return .{ .gp = c.gp, .sse = c.sse, .mem = c.mem, .imm = c.imm, .form = c.form, .lo = c.lo, .hi = c.hi, .both = both, .tied = c.tied, .half = c.half, .pair = c.pair, .st = c.st, .any_st = c.any_st, .wide = c.wide, .mask = c.mask, .beside = c.beside };
    }
    var w: Want = .{ .both = both };
    var k: usize = 0;
    while (k < text.len) : (k += 1) switch (text[k]) {
        // No input ever shares a register with an output that is not tied to it, so `&` says nothing new.
        '=', '+', '%', '*', '?', '!', '^', '$', ' ', '&' => {},
        '#' => break,
        '0'...'9' => {
            var n: u32 = 0;
            while (k < text.len and text[k] >= '0' and text[k] <= '9') : (k += 1) n = 10 * (n % 1000) + (text[k] - '0');
            k -= 1;
            w.tied = n;
        },
        'r', 'p' => w.gp |= general(l),
        'm', 'o', 'V', '<', '>' => w.mem = true,
        'g' => {
            w.gp |= general(l);
            w.mem = true;
            w.imm = true;
        },
        'X' => {
            w.gp |= general(l);
            w.mem = true;
            w.imm = true;
            w.any = true;
        },
        'i', 'n', 's', 'E', 'F' => w.imm = true,
        else => |c| if (x86) switch (c) {
            'a' => w.gp |= 1 << 0,
            'b' => w.gp |= 1 << 3,
            'c' => w.gp |= 1 << 1,
            'd' => w.gp |= 1 << 2,
            'A' => {
                w.gp |= (1 << 0) | (1 << 2);
                w.pair = true;
            },
            't' => w.st = 0,
            'u' => w.st = 1,
            'f' => w.any_st = true,
            'y' => w.wide = true,
            'S' => w.gp |= 1 << 6,
            'D' => w.gp |= 1 << 7,
            'Q' => w.gp |= 0xf,
            'q', 'R', 'l' => w.gp |= general(l),
            'x' => w.sse |= vectors(l),
            'v' => {
                w.sse |= vectors(l);
                w.beside |= 0xffff_0000;
            },
            'k' => w.mask |= 0xff,
            'e' => range(&w, std.math.minInt(i32), std.math.maxInt(i32)),
            'Z' => range(&w, 0, std.math.maxInt(u32)),
            'I' => range(&w, 0, 31),
            'J' => range(&w, 0, 63),
            'K' => range(&w, -128, 127),
            'M' => range(&w, 0, 3),
            'N' => range(&w, 0, 255),
            'O' => range(&w, 0, 127),
            'L' => {
                w.imm = true;
                w.form = .zero_extension;
            },
            // Numbers that are made without memory; there is always another choice.
            'G', 'C' => {},
            'U' => w.gp |= 0x0fc7 & general(l),
            // `Yz`: the first one; `Yi` and others: what a certain processor has, which all of them are.
            'Y' => {
                k += 1;
                if (k == text.len) return l.no(i, unknown);
                switch (text[k]) {
                    'z' => w.sse |= 1,
                    'i', '2', 't' => w.sse |= vectors(l),
                    'm' => w.wide = true,
                    'k' => w.mask |= 0xfe,
                    else => return l.no(i, unknown),
                }
            },
            else => return l.no(i, unknown),
        } else switch (c) {
            'w' => w.sse |= vectors(l),
            'x' => w.sse |= 0xffff,
            'y' => w.sse |= 0xff,
            'Q' => w.mem = true,
            'I' => range(&w, 0, 4095),
            'J' => range(&w, -4095, 0),
            'S' => w.imm = true,
            // Addresses of a certain form: all of them are only a register here.
            'U' => {
                const forms = [_][]const u8{ "Ump", "Uml", "Uma", "Umn", "Utf", "Utv", "Uty", "Utr" };
                for (forms) |x| {
                    if (std.mem.startsWith(u8, text[k..], x)) break;
                } else return l.no(i, unknown);
                w.mem = true;
                k += 2;
            },
            // What an instruction can hold is not checked here but by the assembler: a register
            // is taken where one will do.
            'K', 'L', 'M', 'N' => if (std.mem.findScalar(u8, text, 'r') == null) {
                w.imm = true;
            },
            'Y', 'Z' => range(&w, 0, 0),
            else => return l.no(i, unknown),
        },
    };
    return w;
}

/// 1 in general register `n` if the condition holds, or else 0. The flags stay as they are.
fn conditionText(x86: bool, condition: []const u8, n: u32, buf: *[80]u8) []const u8 {
    if (!x86) return std.fmt.bufPrint(buf, "\tcset w{d}, {s}\n", .{ n, condition }) catch unreachable;
    const name = x86_gp[n];
    if (n >= 8) return std.fmt.bufPrint(buf, "\tset{s} %{s}b\n\tmovzbl %{s}b, %{s}d\n", .{ condition, name, name, name }) catch unreachable;
    const low = if (n < 4) name[1..2] else name[1..];
    return std.fmt.bufPrint(buf, "\tset{s} %{s}l\n\tmovzbl %{s}l, %e{s}\n", .{ condition, low, low, name[1..] }) catch unreachable;
}

test "conditions as outputs" {
    var buf: [80]u8 = undefined;
    try std.testing.expectEqualStrings("\tsetz %al\n\tmovzbl %al, %eax\n", conditionText(true, "z", 0, &buf));
    try std.testing.expectEqualStrings("\tsetnbe %sil\n\tmovzbl %sil, %esi\n", conditionText(true, "nbe", 6, &buf));
    try std.testing.expectEqualStrings("\tsetc %r9b\n\tmovzbl %r9b, %r9d\n", conditionText(true, "c", 9, &buf));
    try std.testing.expectEqualStrings("\tcset w3, ne\n", conditionText(false, "ne", 3, &buf));
}

fn range(w: *Want, lo: i64, hi: i64) void {
    if (w.imm) {
        w.lo = @min(w.lo, lo);
        w.hi = @max(w.hi, hi);
        return;
    }
    w.imm = true;
    w.lo = lo;
    w.hi = hi;
}

// ---- operands ----

/// What `e` reads: without the casts that make a value of a variable.
fn objectOf(l: *const Lower, i: u32) u32 {
    const u = l.u;
    var e = i;
    while (true) {
        const x = u.tree(e);
        if (x.op == .paren) {
            e = x.a;
            continue;
        }
        if (x.op != .cast or x.sub != @backingInt(unit.CastKind.implicit) or u.tree(x.a).category == .prvalue) return e;
        // Reading it, or an array that became a pointer.
        const from = u.tree(x.a).ty;
        const k = u.types.kind(from);
        if (k != .array and k != .func and !u.types.unatomic(from).sameBare(x.ty)) return e;
        e = x.a;
    }
}

const Pin = union(enum) {
    loc: u32,
    /// Of the system or of the function: the stack pointer, that of the thread.
    kept: u32,
    outside: more.Outside,
};

/// `register long x asm("r10")`: only in such a statement is the register certain.
fn pinned(l: *Lower, i: u32) lower.Error!?Pin {
    const u = l.u;
    const e = objectOf(l, i);
    const x = u.tree(e);
    if (x.op != .name) return null;
    const d = u.decl(x.a);
    if (d.kind != .variable or d.asm_name == none or !lower.isAutomatic(u, x.a)) return null;
    const own = std.mem.trimStart(u8, u.text(d.asm_name), "\x01");
    if (more.outside(l.m.arch, std.mem.trimStart(u8, own, "%"))) |o| return .{ .outside = o };
    const n = named(l, own) orelse return l.no(i, "this register is not known");
    switch (n) {
        .loc => |loc| {
            const r: Loc = @bitCast(loc);
            if (isFrame(l, loc) and movesFrame(l)) return .{ .loc = loc };
            if (r.kind != .gp or r.n != more.pointers(l.m.arch).frame) return if (isKept(l, loc)) .{ .kept = loc } else .{ .loc = loc };
        },
        .nothing => {},
    }
    return l.no(i, "a variable in this register is not supported");
}

/// The frame pointer, which gets its value back behind the text.
fn isFrame(l: *const Lower, loc: u32) bool {
    const r: Loc = @bitCast(loc);
    return r.kind == .gp and r.n == more.pointers(l.m.arch).frame;
}
fn movesFrame(l: *const Lower) bool {
    var buf: [160]u8 = undefined;
    return more.frameText(l.m.arch, true, 0, &buf) != null;
}
fn frameText(l: *Lower, store: bool, off: u32) lower.Error![]const u8 {
    var buf: [160]u8 = undefined;
    return l.format("{s}", .{more.frameText(l.m.arch, store, off, &buf) orelse return error.Unsupported});
}

/// A register that has the same meaning everywhere in the program, besides the pointer to the frame.
/// Brings a copy back, for a text of Visual C++: nothing is in ecx behind it.
fn homeText(l: *Lower, size: u32, off: u32, home: u32) lower.Error![]const u8 {
    const long = l.word() == 8;
    const r: []const u8 = if (long) "r" else "e";
    const s: []const u8 = if (long) "q" else "l";
    var text = try l.format("\tmov{s} {d}(%{s}sp), %{s}cx\n", .{ s, home, r, r });
    if (size < l.word()) return l.format("{s}\tpush{s} %{s}ax\n\tmov{s} {d}(%{s}sp), %{s}ax\n\tmov %{s}, (%{s}cx)\n\tpop{s} %{s}ax\n", .{
        text, s, r, s, off + l.word(), r, r, switch (size) {
            1 => "al",
            2 => "ax",
            else => "eax",
        }, r, s, r,
    });
    var k: u32 = 0;
    while (k < size) : (k += l.word()) text = try l.format("{s}\tpush{s} {d}(%{s}sp)\n\tpop{s} {d}(%{s}cx)\n", .{ text, s, off + k, r, s, k, r });
    return text;
}

fn isKept(l: *const Lower, loc: u32) bool {
    const r: Loc = @bitCast(loc);
    // Only some systems keep x18.
    if (r.kind != .gp or r.n == more.pointers(l.m.arch).frame or (l.m.arch == .aarch64 and r.n == 18)) return false;
    return std.mem.findScalar(u8, registers.kept(l.m.arch), @intCast(r.n)) != null;
}

/// A variable of registers.sig, where any register will do: the text names its own.
fn inRegister(l: *Lower, it: *Item) lower.Error!bool {
    const e = objectOf(l, it.tree);
    const x = l.u.tree(e);
    if (x.op != .name or !registers.isRegister(l.u, x.a)) return false;
    if (it.want.tied != null) return false;
    if (@popCount(it.want.gp) < 2) {
        if (it.out) return l.no(it.tree, "a variable in this register is not supported");
        return false;
    }
    it.imm = .{ .reg = try registers.nameOf(l, x.a) };
    return true;
}

/// A constant operand, or null if it is none that fits.
fn constantOf(l: *Lower, it: *const Item) lower.Error!?expansion.Operand.Value {
    const w = &it.want;
    const v = try l.m.tryValue(it.tree) orelse return null;
    switch (v) {
        .int => |n| {
            const x: i64 = @truncate(n);
            return if (x >= w.lo and x <= w.hi and w.form.fits(x)) .{ .imm = x } else null;
        },
        .address => |a| {
            if (l.repOf(it.ty) != .int) return null;
            if (a.isNull()) return if (a.offset >= w.lo and a.offset <= w.hi) .{ .imm = a.offset } else null;
            // With a register to choose, only numbers: an address needs an instruction of its own.
            if (w.lo != std.math.minInt(i64) or w.form != .any or (w.gp != 0 and !w.any)) return null;
            return .{ .symbol = .{ .name = try l.m.quoted(try l.m.linkOf(a, l.u.tree(it.tree).loc)), .addend = a.offset } };
        },
        else => return null,
    }
}

/// AVR: r0, r1 and Y belong to the code around the text.
const not_there: u32 = 0x3000_0003;

const State = struct {
    /// Taken by an input, by an output, by the text.
    in: [2]u32 = .{ 0, 0 },
    out: [2]u32 = .{ 0, 0 },
    clobber: [2]u32 = .{ 0, 0 },

    fn index(loc: u32) usize {
        return if (@as(Loc, @bitCast(loc)).kind == .gp) 0 else 1;
    }
    fn bit(loc: u32) u32 {
        return @as(u32, 1) << @intCast(@as(Loc, @bitCast(loc)).n);
    }
    /// The registers `size` bytes take from this one on: AVR has one for each byte.
    fn span(arch: Arch, loc: u32, size: u32) u32 {
        if (arch != .avr or size <= 1) return bit(loc);
        // More than that is no operand in registers.
        if (size > 8) return std.math.maxInt(u32);
        const n = std.math.ceilPowerOfTwoAssert(u32, size);
        return @truncate(((@as(u64, 1) << @intCast(n)) - 1) << @intCast(@as(Loc, @bitCast(loc)).n));
    }
    /// AVR: from an even register on if there are more than one. `mask`: the letter's registers, of
    /// pointers only the lower one of each. Constants go to the upper half, so those come first.
    fn pickSpan(s: *const State, mask: u32, size0: u32) ?u32 {
        const size = std.math.ceilPowerOfTwoAssert(u32, @max(1, size0));
        const used = s.in[0] | s.out[0] | s.clobber[0] | not_there;
        const ways: u32 = if (size == 1) 2 else 1;
        for ([_]u8{ 24, 22, 20, 18, 30, 26, 16, 14, 12, 10, 8, 6, 4, 2 }) |g| for (0..ways) |k| {
            const n = g + @as(u32, @intCast(k));
            if (n + size > 32) continue;
            const m = span(.avr, Loc.gp(n), size);
            if (m & used != 0 or (mask >> @intCast(n)) & 1 == 0) continue;
            if ((m & mask) == m or (size == 2 and ((mask >> @intCast(n)) & 3) == 1)) return Loc.gp(n);
        };
        return null;
    }
    /// A register for the address of an operand in memory.
    fn pickPointer(s: *const State, l: *const Lower) ?u32 {
        return if (l.m.arch == .avr) s.pickSpan(0x4400_0000, 2) else s.pick(.{ if (hasOwn(l)) general(l) else more.addresses(l.m.arch), 0 });
    }
    fn pick(s: *const State, mask: [2]u32) ?u32 {
        for (0..2) |k| {
            const free = mask[k] & ~(s.in[k] | s.out[k] | s.clobber[k]);
            if (free == 0) continue;
            const n: u32 = @ctz(free);
            return if (k == 0) Loc.gp(n) else Loc.sse(n);
        }
        return null;
    }
    /// The first one of two.
    fn pickPair(s: *const State, mask: u32, is_vector: bool, how: more.Pairs) ?u32 {
        const k = @intFromBool(is_vector);
        const free = mask & ~(s.in[k] | s.out[k] | s.clobber[k]);
        for (0..32 - how.step) |n| {
            const all = (@as(u32, 1) | (@as(u32, 1) << @intCast(how.step))) << @intCast(n);
            if (n & how.zero != 0 or free & all != all) continue;
            return if (is_vector) Loc.sse(@intCast(n)) else Loc.gp(@intCast(n));
        }
        return null;
    }
};

fn regType(size: u32, is_vector: bool) Ty {
    if (is_vector) return if (size == 4) .f32 else if (size == 8) .f64 else .v2i64;
    return if (size <= 1) .i8 else if (size <= 2) .i16 else if (size <= 4) .i32 else .i64;
}

/// The value as a register of its kind takes it.
fn bitsOf(l: *Lower, it: *const Item, v: Value, is_vector: bool) lower.Error!V {
    const ty = regType(it.size, is_vector);
    if (is_vector and it.size < 4) return l.no(it.tree, "this operand in a vector register is not supported yet");
    const x0 = try plainBits(l, it, v, is_vector, ty);
    return if (is_vector) x0 else l.widened(x0, l.isSigned(it.ty));
}
fn plainBits(l: *Lower, it: *const Item, v: Value, is_vector: bool, ty: Ty) lower.Error!V {
    switch (v) {
        .none => return error.Unsupported,
        .v => |x| {
            const from = l.f.typeOf(x);
            // The registers have no more bytes than the value.
            if (l.m.arch == .avr) return if (from.isFloat()) l.conv(.bitcast, ty, from, x) else x;
            if (from.isSse() != is_vector) return l.conv(.bitcast, ty, from, x);
            if (is_vector or from.size() >= 4) return x;
            return l.conv(if (l.isSigned(it.ty)) .sext else .zext, .i32, from, x);
        },
        .at => |r| {
            if (!std.math.isPowerOfTwo(it.size)) return l.no(it.tree, "an operand of this size in a register is not supported");
            const x = try l.load(ty, r, false);
            if (l.m.arch == .avr) return x;
            return if (ty.isInt() and ty.size() < 4) l.conv(.zext, .i32, ty, x) else x;
        },
        .pair => |p| {
            const t = try l.temp(16, 16);
            try l.store(.i64, at(t, if (l.isBig()) 8 else 0), p[0], false);
            try l.store(.i64, at(t, if (l.isBig()) 0 else 8), p[1], false);
            return l.load(.v2i64, t, false);
        },
    }
}
fn valueOf(l: *Lower, it: *const Item, ty: Ty, v: V) lower.Error!Value {
    const own = l.u.types.unatomic(it.ty).bare();
    switch (l.repOf(own)) {
        .int => |i| if (ty == i.ty) return .{ .v = v },
        .flt => |t| if (ty == t) return .{ .v = v },
        else => {},
    }
    // The same bytes under another name.
    const t = try l.temp(16, 16);
    try l.store(ty, t, v, false);
    return l.read(own, t);
}

// ---- code ----

const too_many = "asm with more operands than registers";

/// Takes the registers that `it` has to be in.
fn occupy(l: *Lower, s: *State, it: *const Item) lower.Error!void {
    if (it.second) |loc| {
        const own = more.pointers(l.m.arch);
        const n = @as(Loc, @bitCast(loc)).n;
        if (State.index(loc) == 0 and (n == own.frame or n == own.stack or isKept(l, loc))) return l.no(it.tree, "an operand in this register is not supported yet");
    }
    const k = State.index(it.reg.?);
    const own = it.span(l.m.arch);
    const side = if (it.out) &s.out[k] else &s.in[k];
    if (side.* & own != 0) return l.no(it.tree, "two operands of the asm are in one register");
    side.* |= own;
    if (it.out and it.want.both) s.in[k] |= own;
}

/// Which registers of the file the text changes.
fn wideClobbers(l: *const Lower, list: []const u32, count: usize, file: more.File) u32 {
    var set: u32 = 0;
    for (list[3 + 3 * count ..][0..list[2]]) |c| {
        const o = more.outside(l.m.arch, std.mem.trimStart(u8, textOf(l.u, c), "%")) orelse continue;
        if (o.file == file) set |= @as(u32, 1) << o.n;
    }
    return set;
}
/// What the constraint and the type of an operand ask for.
fn askedOf(l: *const Lower, it: *const Item) more.Asked {
    const w = &it.want;
    const own = l.u.types.unatomic(it.ty).bare();
    return .{
        .size = it.size,
        .kind = if (l.u.types.kind(own) == .vector) .vector else if (l.repOf(own) == .x87) .extended else .other,
        .gp = w.gp,
        .sse = w.sse,
        .wide = w.wide,
        .mask = w.mask,
        .beside = w.beside,
        .pin = w.pin,
    };
}
/// The registers of the file, and of the code generator's in it, that some operand has to be in.
fn fixedOf(items: []const Item, c: more.Choice) u32 {
    var set: u32 = 0;
    for (items) |*it| {
        if (it.want.pin) |p| if (p.file == c.file) {
            set |= @as(u32, 1) << p.n;
        };
        if (it.want.fixed and it.want.tied == null) set |= it.want.sse & lowOf(c);
    }
    return set;
}
/// Those registers of the file that have one of the code generator in them.
fn lowOf(c: more.Choice) u32 {
    return @intCast((@as(u64, 1) << @intCast(c.shared)) - 1);
}
/// The register for it. `used`: by inputs and by outputs, of those that are only in this file. `fixed`: those that
/// belong to other operands if this one has a choice.
fn wideOf(l: *Lower, s: *State, it: *const Item, c: more.Choice, used: *[2]u32, clobbered: u32, fixed: u32) lower.Error!more.Wide {
    const w = &it.want;
    const low = lowOf(c);
    // An input and an output may name the same one.
    const alone = @popCount(c.set) == 1;
    var taken = clobbered | (s.clobber[1] & low);
    if (!alone) taken |= fixed;
    if (!alone or it.out) taken |= used[1] | (s.out[1] & low);
    if (!alone or !it.out or w.both) taken |= used[0] | (s.in[1] & low);
    const free = c.set & ~taken;
    if (free == 0) return l.no(it.tree, too_many);
    const n: u32 = @ctz(if (free & ~c.last != 0) free & ~c.last else free);
    const bit = @as(u32, 1) << @intCast(n);
    const outer = bit & ~low;
    if (it.out) {
        s.out[1] |= bit & low;
        used[1] |= outer;
    }
    if (!it.out or w.both) {
        s.in[1] |= bit & low;
        used[0] |= outer;
    }
    return .{ .file = c.file, .n = n, .size = it.size };
}
/// The value in memory, at an address with the alignment that `wideText` needs.
fn wideRef(l: *Lower, it: *const Item, w: more.Wide, v: Value) lower.Error!Ref {
    const t = try wideTemp(l, w);
    // The least that is read of a mask are 2 bytes.
    if (w.file == .mask and w.size == 1) try l.store(.i32, t, try l.con(.i32, 0), false);
    try l.write(it.ty.bare(), t, v);
    return t;
}
fn wideTemp(l: *Lower, w: more.Wide) lower.Error!Ref {
    return l.temp(@max(16, w.size), @max(16, w.size));
}

/// Gives the number that says which label of `asm goto` it jumps to, from 1, or 0 for none of them; `none`
/// for an asm without labels.
pub fn code(l: *Lower, i: u32) lower.Error!V {
    const u = l.u;
    const x = u.tree(i).*;
    const template = textOf(u, x.a);
    if (!hasOwn(l) and !more.isKnown(l.m.arch) and !x.flags.alt) return l.no(i, "asm with operands is not supported yet on this processor");
    const special = more.pointers(l.m.arch);
    // The text uses the frame pointer for something else.
    var framed = false;
    if (x.flags.alt) {
        const own = l.m.marks();
        _ = try l.blob(try l.format("{s}{s}\n{s}", .{ own[0], template, own[1] }), &.{}, .{});
        return none;
    }
    const list = u.list(x.b);
    const nout = list[0];
    const count = nout + list[1];
    const labels = labelsOf(list);
    if (labels.len != 0 and (l.m.arch.isWasm() or l.m.arch.isBpf())) return l.no(i, "asm goto is not supported yet on this processor");
    if (l.m.arch.isWasm()) {
        try stackMachine(l, i, x.loc, template, list);
        return none;
    }
    var store: [max_operands]Item = @splat(.{});
    const items = store[0..count];
    var s: State = .{};
    var popped: [8]bool = @splat(false);
    for (list[3 + 3 * count ..][0..list[2]]) |c| {
        const name = textOf(u, c);
        if (eql(u8, name, "st")) popped[0] = true;
        if (name.len == 5 and std.mem.startsWith(u8, name, "st(") and name[3] >= '0' and name[3] < '8') popped[name[3] - '0'] = true;
    }
    for (list[3 + 3 * count ..][0..list[2]]) |c| {
        if (more.quad(l.m.arch, textOf(u, c))) |set| {
            s.clobber[1] |= set;
            continue;
        }
        switch (named(l, textOf(u, c)) orelse return l.no(c, "this register is not known")) {
            .nothing => {},
            .loc => |loc| {
                const n = @as(Loc, @bitCast(loc)).n;
                const is_gp = State.index(loc) == 0;
                if (is_gp and (n == special.frame or (l.m.arch == .avr and n == 29))) {
                    if (!movesFrame(l)) return l.no(c, "asm that overwrites the frame pointer is not supported");
                    framed = true;
                    continue;
                }
                // The stack pointer is as it was afterwards.
                if (is_gp and n == special.stack) continue;
                if (l.m.arch == .powerpc64 or l.m.arch == .powerpc64le) if (is_gp and n == 2) return l.no(c, "asm that overwrites the pointer to the table of contents is not supported");
                if (l.m.arch.isMips() and l.m.arch.word() == 8 and is_gp and n == 28 and (l.m.o.pic or l.m.o.pie)) return l.no(c, "asm that overwrites the global pointer is not supported");
                // Whoever changes the pointer of the thread wants it changed.
                if (isKept(l, loc)) continue;
                if ((l.m.arch == .sparc64 or l.m.arch == .sparc) and is_gp and n == 31) return l.no(c, "asm that overwrites the return address is not supported");
                s.clobber[State.index(loc)] |= State.bit(loc);
            },
        }
    }
    const which = try alternative(l, list, count);
    for (items, 0..) |*it, k| {
        const o = list[3 + 3 * k ..][0..3];
        it.* = .{
            .tree = o[2],
            .name = if (o[0] == none) "" else u.text(o[0]),
            .want = try parse(l, o[1], which),
            .ty = u.tree(o[2]).ty.bare(),
            .out = k < nout,
        };
        const w = &it.want;
        if (it.out) {
            it.lval = try l.place(it.tree);
            if (w.flag.len != 0 and l.repOf(u.types.unatomic(it.ty).bare()) != .int) return l.no(it.tree, "a condition is put into an integer");
            if (it.lval.bits != null and w.gp == 0) return l.no(it.tree, "a bit-field here is not supported");
        }
        // A string or an array that has to be in memory is that itself.
        if (!it.out and w.mem and w.gp == 0 and w.sse == 0 and !w.imm) it.ty = u.tree(objectOf(l, it.tree)).ty.bare();
        it.size = if (u.types.kind(it.ty) == .func) 1 else std.math.cast(u32, try l.sizeOf(it.ty)) orelse return error.Unsupported;
        if (try inRegister(l, it)) continue;
        if (w.gp != 0 or w.sse != 0 or w.wide or w.mask != 0 or w.beside != 0) if (try pinned(l, it.tree)) |pin| switch (pin) {
            .outside => |o_| {
                w.gp = 0;
                w.pin = o_;
            },
            .loc => |loc| {
                if (State.index(loc) == 1 and w.beside != 0) w.beside = State.bit(loc);
                w.wide = false;
                w.mask = 0;
                w.gp = 0;
                w.sse = 0;
                w.pair = false;
                if (State.index(loc) == 0) w.gp = State.bit(loc) else w.sse = State.bit(loc);
                if (l.m.arch == .avr and State.span(.avr, loc, it.size) & not_there != 0) return l.no(it.tree, "a variable in this register is not supported");
            },
            .kept => |loc| {
                if (it.size != l.word() or w.tied != null) return l.no(it.tree, "a variable in this register is not supported");
                it.reg = loc;
                if (!it.out) {
                    // Nobody can put anything there, but it can be named.
                    if (u.decl(u.tree(objectOf(l, it.tree)).a).init != none) return l.no(it.tree, "this register belongs to the system or to the function: nothing can be put there");
                    it.imm = .{ .reg = try regName(l, loc) };
                    continue;
                }
                // Only its value behind the text is wanted.
                w.gp = 0;
                w.sse = 0;
                continue;
            },
        };
        w.fixed = @popCount(w.gp) + @popCount(w.sse) == 1;
        if (w.tied) |t| if (it.out or t >= nout) return l.no(o[1], "this is not the number of an output");
    }

    // `f`: the first free places of the x87 stack, behind those that have one by their constraint.
    var filled: u8 = 0;
    for (items) |*it| {
        const st = if (it.want.tied) |t| items[t].want.st else if (it.out and !it.want.both) null else it.want.st;
        if (st) |k| filled |= @as(u8, 1) << k;
    }
    for (items) |*it| if (it.want.any_st) {
        if (it.out) return l.no(it.tree, "an output on the x87 stack needs the constraint 't' or 'u'");
        // Another alternative takes what is no floating point number.
        if (x87Size(l, it) == null and (it.want.gp != 0 or it.want.mem)) continue;
        const k = @ctz(~filled);
        if (k > 7) return l.no(it.tree, too_many);
        it.want.st = @intCast(k);
        filled |= @as(u8, 1) << @intCast(k);
    };

    // Constants, and what must be in memory.
    var wide_used: std.enums.EnumArray(more.File, [2]u32) = .initFill(.{ 0, 0 });
    // What the text around the asm fills besides.
    var filled_sse: u32 = 0;
    for (items) |*it| {
        const w = &it.want;
        if (it.imm != null or it.reg != null) continue;
        if (w.tied) |k| {
            if (items[k].imm != null or (items[k].reg != null and isKept(l, items[k].reg.?))) return l.no(it.tree, "this operand shares a register with a variable of the whole file: that is not supported");
            continue;
        }
        if (!it.out and w.imm) if (try constantOf(l, it)) |v| {
            it.imm = v;
            continue;
        };
        if (it.isApart()) {
            if (x87Size(l, it) == null) return l.no(it.tree, "only a floating point number can be on the x87 stack");
            continue;
        }
        const x86 = l.m.arch == .x86_64 or l.m.arch == .x86;
        if (more.choice(l.m.arch, askedOf(l, it))) |c| {
            if (x86 and l.m.o.general_only) return l.no(it.tree, "an operand in a register for vectors or a mask, and the target or the options allow only general ones");
            const w_ = try wideOf(l, &s, it, c, wide_used.getPtr(c.file), wideClobbers(l, list, count, c.file), fixedOf(items, c));
            it.wide = w_;
            if (w_.n < c.shared) filled_sse |= @as(u32, 1) << @intCast(w_.n);
            continue;
        }
        if (w.pin != null) return l.no(it.tree, "a variable in this register is not supported");
        if (w.pair and it.size == 2 * l.word()) {
            // Not a choice of two, but both.
            it.reg = Loc.gp(0);
            it.second = Loc.gp(2);
            it.half = l.word();
            try occupy(l, &s, it);
            continue;
        }
        if (w.gp != 0 or w.sse != 0) continue;
        if (!w.mem) return l.no(it.tree, if (w.mask != 0)
            "this constraint is only for values of 1, 2, 4 or 8 bytes"
        else if (w.wide and x86)
            "this constraint is only for values of 8 bytes"
        else if (w.wide)
            "this constraint is only for vectors of 16 bytes"
        else if (w.beside != 0)
            "this constraint is only for vectors of at most 16 bytes"
        else
            "this operand must be a constant");
        it.mem = true;
    }
    // Those with a single choice, then the others.
    for (items) |*it| if (it.reg == null and it.hasRegister() and it.want.tied == null and it.want.fixed) {
        const loc = if (it.want.gp != 0) Loc.gp(@ctz(it.want.gp)) else Loc.sse(@ctz(it.want.sse));
        const k = State.index(loc);
        it.reg = loc;
        if (it.size > most(l, k == 1)) {
            const how = more.pairs(l.m.arch, k == 1);
            const unit_size: u32 = if (k == 1) 8 else l.word();
            const n = @as(Loc, @bitCast(loc)).n;
            if (how == null or it.size != 2 * unit_size or n + how.?.step > 31) return l.no(it.tree, "an operand of more than one register is not supported yet");
            it.second = if (k == 1) Loc.sse(n + how.?.step) else Loc.gp(n + how.?.step);
            it.half = unit_size;
        }
        if (l.m.arch == .avr and State.span(.avr, loc, it.size) & not_there != 0) return l.no(it.tree, "an operand in r0, r1 or Y is not supported");
        try occupy(l, &s, it);
    };
    // Around the text those are in others.
    for (items) |*it| if (it.reg != null and it.hasRegister() and it.want.tied == null) for (it.regs(), 0..) |maybe, k| {
        const loc = maybe orelse continue;
        const i_ = State.index(loc);
        if (!isKept(l, loc) and !isFrame(l, loc) and !more.passing(l.m.arch, loc)) continue;
        if (isFrame(l, loc)) {
            if (it.second != null) return l.no(it.tree, "an operand in this register is not supported yet");
            framed = true;
            // What goes in is on the stack until the text begins.
            if (!it.out) continue;
        }
        const near = s.pick(if (i_ == 0) .{ general(l), 0 } else .{ 0, vectors(l) }) orelse return l.no(it.tree, too_many);
        if (it.out) s.out[i_] |= State.bit(near);
        if (!isFrame(l, loc) and (!it.out or it.want.both)) s.in[i_] |= State.bit(near);
        it.via[k] = near;
    };
    for (items) |*it| if (it.reg == null and it.hasRegister() and it.want.tied == null) {
        // Floats go where they are at home if there is a choice.
        const is_vector = it.want.sse != 0 and (it.want.gp == 0 or l.repOf(it.ty) == .flt);
        const unit_size: u32 = if (is_vector) 8 else l.word();
        const single = it.size <= most(l, is_vector) and it.size != 0;
        const how = if (!single and it.size == 2 * unit_size) more.pairs(l.m.arch, is_vector) else null;
        const fits = single or how != null;
        // Of esi and edi there is no byte.
        const gps = if (l.m.arch == .x86 and it.size == 1) it.want.gp & 0xf else it.want.gp;
        const loc = if (how) |two|
            s.pickPair(if (is_vector) it.want.sse else gps, is_vector, two)
        else if (!fits)
            null
        else if (l.m.arch == .avr)
            s.pickSpan(gps, it.size)
        else
            s.pick(if (is_vector) .{ 0, it.want.sse } else .{ gps, 0 });
        it.reg = loc orelse {
            if (!it.want.mem) return l.no(it.tree, if (fits) too_many else "an operand of more than one register is not supported yet");
            it.mem = true;
            continue;
        };
        if (how) |two| {
            const n = @as(Loc, @bitCast(it.reg.?)).n + two.step;
            it.second = if (is_vector) Loc.sse(n) else Loc.gp(n);
            it.half = unit_size;
        }
        const k = State.index(it.reg.?);
        const own = it.span(l.m.arch);
        if (it.out) s.out[k] |= own;
        if (!it.out or it.want.both) s.in[k] |= own;
    };

    // Says which label it was. Variables of a text of Visual C++ can do without a register, this cannot.
    const way: ?u32 = if (x.sub != 0 and labels.len != 0) s.pick(.{ general(l), 0 }) orelse return l.no(i, too_many) else null;
    if (way) |loc| s.out[0] |= State.bit(loc);

    // What goes in.
    var args: [2 * max_operands][2]u32 = undefined;
    var n: usize = 0;
    // What is on the x87 stack: the text that puts it there, and whether the text of the asm takes it away.
    var loads: [8][]const u8 = @splat("");
    // Values that go to their register right before the text.
    var before: []const u8 = "";
    // Values on the stack.
    var above: u32 = 0;
    for (items) |*it| {
        if (it.imm != null) continue;
        const as = if (it.want.tied) |t| &items[t] else it;
        if (as.isApart()) {
            if (it.out and !it.want.both) continue;
            const v = if (it.out) try l.get(it.lval) else try l.expr(it.tree);
            if (as.want.st) |k| {
                const size = x87Size(l, it) orelse return l.no(it.tree, "only a floating point number can be on the x87 stack");
                if (loads[k].len != 0) return l.no(it.tree, "two operands of the asm are in one register");
                const loc = s.pick(.{ general(l), 0 }) orelse return l.no(it.tree, too_many);
                s.in[0] |= State.bit(loc);
                args[n] = .{ try l.addr(try l.inMemory(it.ty, v)), loc };
                n += 1;
                loads[k] = try l.format("\tfld{c} (%{s})\n", .{ size, try regName(l, loc) });
                if (it.out or it.want.tied != null) popped[k] = true;
                continue;
            }
            return error.Unsupported;
        }
        if (as.wide) |w| {
            if (it.out and !it.want.both) continue;
            if (it.size != as.size) return l.no(it.tree, "this input has another size than its output");
            const v = if (it.out) try l.get(it.lval) else try l.expr(it.tree);
            const p = s.pickPointer(l) orelse return l.no(it.tree, too_many);
            s.in[0] |= State.bit(p);
            args[n] = .{ try l.addr(try wideRef(l, it, w, v)), p };
            n += 1;
            before = try l.format("{s}{s}", .{ before, try wideText(l, w, p, false) });
            continue;
        }
        if (it.mem) {
            const r = if (it.out) it.lval.ref else blk: {
                const o = objectOf(l, it.tree);
                if (u.tree(o).category == .prvalue) break :blk try l.inMemory(it.ty, try l.expr(it.tree));
                const p = try l.place(o);
                if (p.bits != null) return l.no(it.tree, "a bit-field here is not supported");
                break :blk p.ref;
            };
            const loc = s.pickPointer(l) orelse {
                // On an x86 the text can name memory without a register.
                const chunk = @min(it.size, l.word());
                if (x.sub == 2) return l.no(it.tree, "this __asm uses the frame pointer, and has too many variables for the registers it leaves");
                if (it.out or (l.m.arch != .x86 and l.m.arch != .x86_64) or it.size == 0 or it.size > 16 or !std.math.isPowerOfTwo(it.size)) return l.no(it.tree, too_many);
                it.pushed = above;
                var done: u32 = 0;
                while (done < it.size) : (done += chunk) {
                    const x_ = try l.load(.int(chunk), at(r, done), false);
                    args[n] = .{ if (chunk < 4) try l.conv(.zext, .i32, .int(chunk), x_) else x_, Loc.stack(above) };
                    n += 1;
                    above += l.word();
                }
                it.mem = false;
                if (x.sub != 0) {
                    framed = true;
                    it.home = above;
                    args[n] = .{ try l.addr(r), Loc.stack(above) };
                    n += 1;
                    above += l.word();
                }
                continue;
            };
            s.in[0] |= State.span(l.m.arch, loc, 2);
            it.reg = loc;
            args[n] = .{ try l.addr(r), loc };
            n += 1;
            continue;
        }
        if (it.out and !it.want.both) continue;
        if (it.out and it.reg != null and isKept(l, it.reg.?)) continue;
        const v = if (it.out) try l.get(it.lval) else try l.expr(it.tree);
        if (it.want.tied) |t| {
            const to = &items[t];
            it.reg = to.reg;
            it.second = to.second;
            it.half = to.half;
            it.via = to.via;
            if (to.mem) {
                // The same memory: nothing to do but to fill it.
                if (!u.types.unatomic(to.lval.ty).sameBare(it.ty)) return l.no(it.tree, "this operand has another type than the output it shares memory with");
                it.mem = true;
                _ = try l.set(to.lval, v);
                continue;
            }
            if (to.second != null) {
                if (it.size != to.size) return l.no(it.tree, "this input has another size than its output");
            } else if (it.size > most(l, State.index(to.reg.?) == 1)) return l.no(it.tree, "an operand of more than one register is not supported yet");
            if (l.m.arch == .avr and it.size > to.size) return l.no(it.tree, "this input has another size than its output");
        }
        const is_vector = State.index(it.reg.?) == 1;
        if (isFrame(l, it.reg.?)) {
            if (it.want.tied != null) {
                if (s.in[0] & State.bit(it.reg.?) != 0) return l.no(it.tree, "two operands of the asm are in one register");
                s.in[0] |= State.bit(it.reg.?);
            }
            args[n] = .{ try bitsOf(l, it, v, false), Loc.stack(above) };
            n += 1;
            before = try l.format("{s}{s}", .{ before, try frameText(l, false, above) });
            above += l.word();
            continue;
        }
        // It shares them with an output, and another input may not be there.
        if (it.want.tied != null) {
            const own = it.span(l.m.arch);
            const k = @intFromBool(is_vector);
            if (s.in[k] & own != 0) return l.no(it.tree, "two operands of the asm are in one register");
            s.in[k] |= own;
            for (it.via) |p| if (p) |loc| {
                s.in[k] |= State.bit(loc);
            };
        }
        if (it.second != null) {
            const from = try l.inMemory(it.ty, v);
            const ty: Ty = if (is_vector) .f64 else .int(it.half);
            for (0..2) |k| {
                args[n] = .{ try l.load(ty, at(from, @intCast(k * it.half)), false), it.near(k) };
                n += 1;
            }
        } else {
            args[n] = .{ try bitsOf(l, it, v, is_vector), it.near(0) };
            n += 1;
        }
        for (it.via, 0..) |p, k| if (p) |loc| {
            before = try l.format("{s}{s}", .{ before, try moveText(l, it.regs()[k].?, loc, if (it.second != null) it.half else it.size) });
        };
    }

    // The last one first.
    var pushes: []const u8 = "";
    for (loads, 0..) |load, k| {
        if (load.len != 0 and k != 0 and loads[k - 1].len == 0) return l.no(i, "a place of the x87 stack is filled, but not the one before it");
        if (load.len != 0) pushes = try l.format("{s}{s}", .{ load, pushes });
    }

    var restore: []const u8 = "";
    if (framed) {
        before = try l.format("{s}{s}", .{ try frameText(l, true, above), before });
        restore = try frameText(l, false, above);
        above += l.word();
        // The text may push something: its copies are found from the frame pointer.
        if (x.sub != 0) before = try l.format("{s}\tmov{s}\n", .{ before, if (l.word() == 8) "q %rsp, %rbp" else "l %esp, %ebp" });
    }
    // What comes out: two in registers the code generator knows, the others through memory.
    var o: lower.Blob = .{ .gp = s.clobber[0] | s.out[0], .sse = s.clobber[1] | s.out[1] | filled_sse, .stack = std.mem.alignForward(u32, above, 16) };
    if (movesFrame(l)) o.gp &= ~(@as(u32, 1) << @intCast(special.frame));
    var nret: usize = 0;
    var ways: []const u8 = "";
    if (labels.len != 0) {
        const loc = way orelse (switch (l.m.arch) {
            // `ldi` and `move.l #` are not for every register.
            .avr => s.pickSpan(general(l) & 0xffff_0000, 1),
            .m68k => s.pick(.{ general(l) & 0xff, 0 }),
            else => s.pick(.{ general(l), 0 }),
        }) orelse return l.no(i, too_many);
        s.out[0] |= State.bit(loc);
        o.gp |= State.bit(loc);
        o.ret[0] = .{ .ty = if (l.m.arch == .avr) .i8 else .i32, .loc = loc };
        nret = 1;
        ways = try waysText(l, @intCast(labels.len), try regName(l, loc));
    }
    var kept: [max_operands]?Ref = @splat(null);
    var after: []const u8 = "";
    var conditions: []const u8 = "";
    var stores: [2][]const u8 = .{ "", "" };
    // One register has the address of all that goes through memory.
    var area: ?struct { p: u32, r: Ref } = null;
    const slot: u32 = if (l.m.arch == .avr) 8 else 16;
    for (items[0..nout], kept[0..nout], 0..) |*it, *k, i_| {
        if (it.mem or it.imm != null) continue;
        const loc = it.reg orelse 0;
        if (it.hasRegister() and it.want.flag.len != 0) {
            var buf: [80]u8 = undefined;
            conditions = try l.format("{s}{s}", .{ conditions, conditionText(l.m.arch != .aarch64, it.want.flag, @as(Loc, @bitCast(loc)).n, &buf) });
        }
        if (nret < 2 and it.hasRegister() and it.second == null) {
            o.ret[nret] = .{ .ty = regType(it.size, State.index(loc) == 1), .loc = it.near(0) };
            nret += 1;
            if (it.via[0]) |p| after = try l.format("{s}{s}", .{ after, try moveText(l, p, loc, it.size) });
            continue;
        }
        if (it.wide) |w| {
            const p = s.pickPointer(l) orelse return l.no(it.tree, too_many);
            s.in[0] |= State.bit(p);
            const t = try wideTemp(l, w);
            k.* = t;
            args[n] = .{ try l.addr(t), p };
            n += 1;
            after = try l.format("{s}{s}", .{ after, try wideText(l, w, p, true) });
            continue;
        }
        if (area == null) {
            // Only Z has an offset for each byte.
            const p = (if (l.m.arch == .avr) s.pickSpan(0x4000_0000, 2) else s.pickPointer(l)) orelse return l.no(it.tree, too_many);
            s.in[0] |= State.span(l.m.arch, p, 2);
            const t = try l.temp(slot * nout, 16);
            area = .{ .p = p, .r = t };
            args[n] = .{ try l.addr(t), p };
            n += 1;
        }
        const p = area.?.p;
        const off: u32 = @intCast(slot * i_);
        k.* = at(area.?.r, off);
        if (it.isApart()) {
            const q = it.want.st.?;
            if (q > 1) return error.Unsupported;
            if (stores[q].len != 0) return l.no(it.tree, "two operands of the asm are in one register");
            stores[q] = try l.format("\tfstp{c} {d}(%{s})\n", .{ x87Size(l, it).?, off, try regName(l, p) });
            continue;
        }
        // Of the stack pointer there is no store everywhere.
        const from = if (it.second == null and (isKept(l, loc) or isFrame(l, loc))) it.near(0) else loc;
        if (from != loc) after = try l.format("{s}{s}", .{ after, try moveText(l, from, loc, it.size) });
        after = try l.format("{s}{s}", .{ after, try storeText(l, from, if (it.second != null) it.half else it.size, p, off) });
        if (it.second) |x_| after = try l.format("{s}{s}", .{ after, try storeText(l, x_, it.half, p, off + it.half) });
    }

    if (stores[1].len != 0 and stores[0].len == 0) return l.no(i, "the second place of the x87 stack is read, but not the first");
    // The outputs leave the stack, then the inputs that the text did not take.
    after = try l.format("{s}{s}{s}", .{ stores[0], stores[1], after });
    for (loads, popped) |load, gone| if (load.len != 0 and !gone) {
        after = try l.format("{s}\tfstp %st(0)\n", .{after});
    };

    for (items) |*it| if (it.home) |home| {
        after = try l.format("{s}{s}", .{ try homeText(l, it.size, it.pushed.?, home), after });
    };

    var ops: [2 * max_operands + max_labels]expansion.Operand = undefined;
    for (ops[0..count], items) |*to, *it| to.* = .{
        .name = it.name,
        .size = if (it.want.st != null) 0 else if (tiedTo(items, it).want.pair and tiedTo(items, it).second != null) @intCast(it.half) else if (it.size <= 64) @intCast(it.size) else 0,
        .value = if (it.imm) |v| v else if (tiedTo(items, it).want.st) |k|
            .{ .reg = if (k == 0) "st" else try l.format("st({d})", .{k}) }
        else if (tiedTo(items, it).wide) |w|
            .{ .reg = try wideName(l, w) }
        else if (it.pushed) |off|
            .{ .mem = .{ .base = try regName(l, Loc.gp(if (it.home != null) special.frame else special.stack)), .disp = off } }
        else if (it.mem)
            .{ .mem = .{ .base = try regName(l, it.reg.?) } }
        else if (tiedTo(items, it).want.half)
            .{ .reg = try l.format("w{d}", .{@as(Loc, @bitCast(it.reg.?)).n}) }
        else if (it.second != null and State.index(it.reg.?) == 1 and l.m.arch.isArm())
            .{ .reg = try l.format("q{d}", .{@as(Loc, @bitCast(it.reg.?)).n / 2}) }
        else
            .{ .reg = try sizedName(l, it.reg.?, it.size) },
    };
    var total = count;
    if (labels.len != 0) {
        // As with GCC, an operand that is read and written counts twice before the labels have their numbers.
        for (items[0..nout], 0..) |*it, k| if (it.want.both) {
            ops[total] = ops[k];
            ops[total].name = "";
            total += 1;
        };
        for (labels, 0..) |d, k| {
            ops[total] = .{ .name = u.text(u.decl(d).name)[1..], .value = .{ .label = try l.format("{d}f", .{first_label + k}) } };
            total += 1;
        }
    }
    const text = try expanded(l, x.loc, template, ops[0..total], x.sub != 0);
    const own = l.m.marks();
    const r = try l.blob(try l.format("{s}{s}{s}{s}\n{s}{s}{s}{s}{s}", .{ pushes, before, own[0], text, own[1], ways, conditions, after, restore }), args[0..n], o);

    nret = @intFromBool(labels.len != 0);
    for (items[0..nout], kept[0..nout]) |*it, k| {
        if (it.mem or it.imm != null) continue;
        if (it.isApart() or it.wide != null or it.second != null) {
            _ = try l.set(it.lval, try l.read(u.types.unatomic(it.ty).bare(), k.?));
            continue;
        }
        const ty = regType(it.size, State.index(it.reg.?) == 1);
        // The text stored a whole register.
        const behind = if (l.isBig() and ty.isInt()) l.word() - ty.size() else 0;
        const v = if (k) |t| try l.load(ty, at(t, behind), false) else blk: {
            nret += 1;
            break :blk r[nret - 1];
        };
        _ = try l.set(it.lval, try valueOf(l, it, ty, v));
    }
    return if (labels.len != 0) r[0] else none;
}

/// The template with its operands.
fn expanded(l: *Lower, loc: u32, template: []const u8, ops: []const expansion.Operand, intel: bool) lower.Error![]const u8 {
    l.m.number += 1;
    var diag: assembler.Diag = .{};
    const w = &l.m.work;
    const text = expansion.expand(template, ops, .{
        .target = .{
            .arch = more.archOf(l.m.arch) orelse return error.Unsupported,
            .big = l.u.target.big,
            .format = switch (l.m.format) {
                .elf => .elf,
                .coff => .coff,
                .macho => .macho,
            },
        },
        .unique = l.m.number,
        .intel = intel,
    }, w.mem[w.pos..], &diag) catch |e| switch (e) {
        error.NoSpace => return error.NoSpace,
        else => return l.m.fail(if (loc != 0) loc else l.loc, "asm: {s}", l.u.symbols.intern(diag.message()) catch none),
    };
    w.pos += text.len;
    return if (intel) l.format("\t.intel_syntax noprefix\n{s}\n\t.att_syntax prefix\n", .{text}) else text;
}

/// The text of an `asm` in a function that has nothing else: its operands may only be constants.
pub fn naked(l: *Lower, i: u32) lower.Error![]const u8 {
    const u = l.u;
    const x = u.tree(i).*;
    const template = textOf(u, x.a);
    if (x.flags.alt) return template;
    const list = u.list(x.b);
    if (list[0] != 0 or labelsOf(list).len != 0) return l.no(i, "outputs or labels of asm in a naked function are not supported");
    var ops: [max_operands]expansion.Operand = undefined;
    for (ops[0..list[1]], 0..) |*to, k| {
        const o = list[3 + 3 * k ..][0..3];
        const it: Item = .{ .tree = o[2], .want = try parse(l, o[1], 0), .ty = u.tree(o[2]).ty.bare() };
        const v = if (it.want.imm) try constantOf(l, &it) else null;
        to.* = .{
            .name = if (o[0] == none) "" else u.text(o[0]),
            .size = @intCast(@min(try l.sizeOf(it.ty), 16)),
            .value = v orelse return l.no(o[2], "an operand that is not constant in a naked function"),
        };
    }
    return expanded(l, x.loc, template, ops[0..list[1]], x.sub != 0);
}

/// The labels at the end of the list of an `asm_stmt`.
pub fn labelsOf(list: []const u32) []const u32 {
    return list[3 + 3 * (list[0] + list[1]) + list[2] ..];
}

/// The operand whose place `it` shares, or itself.
fn tiedTo(items: []const Item, it: *const Item) *const Item {
    return if (it.want.tied) |t| &items[t] else it;
}

/// The letter of `fld` and `fstp` for this operand; null: it is no floating point number.
fn x87Size(l: *Lower, it: *const Item) ?u8 {
    return switch (l.repOf(l.u.types.unatomic(it.ty).bare())) {
        .flt => |t| if (t == .f32) 's' else 'l',
        .x87 => 't',
        else => null,
    };
}

/// Behind the text of an `asm goto`: register `r` becomes 0, or the number of the label from 1. Moves leave the
/// flags as they are.
fn waysText(l: *Lower, n: u32, r: []const u8) lower.Error![]const u8 {
    const end = first_label + n;
    var s: []const u8 = "";
    for (0..n + 1) |k| {
        if (k != 0) s = try l.format("{s}{d}:\n", .{ s, first_label + k - 1 });
        s = switch (l.m.arch) {
            .x86_64 => try l.format("{s}\tmovq ${d}, %{s}\n", .{ s, k, r }),
            .x86 => try l.format("{s}\tmovl ${d}, %{s}\n", .{ s, k, r }),
            .aarch64, .arm => try l.format("{s}\tmov {s}, #{d}\n", .{ s, r, k }),
            .thumb => try l.format("{s}\tmovs {s}, #{d}\n", .{ s, r, k }),
            .riscv64, .riscv32, .powerpc, .powerpc64, .powerpc64le => try l.format("{s}\tli {s}, {d}\n", .{ s, r, k }),
            .loongarch64, .loongarch32 => try l.format("{s}\taddi.w {s}, $zero, {d}\n", .{ s, r, k }),
            .mips, .mipsel, .mips64, .mips64el => try l.format("{s}\taddiu {s}, $0, {d}\n", .{ s, r, k }),
            .sparc, .sparc64 => try l.format("{s}\tmov {d}, %{s}\n", .{ s, k, r }),
            .s390x => try l.format("{s}\tlghi %{s}, {d}\n", .{ s, r, k }),
            .m68k => try l.format("{s}\tmove.l #{d}, %{s}\n", .{ s, k, r }),
            .avr => try l.format("{s}\tldi {s}, {d}\n", .{ s, r, k }),
            .wasm32, .wasm64, .bpfel, .bpfeb => return error.Unsupported,
        };
        if (k != n) s = try l.format("{s}\t{s} {d}f\n{s}", .{
            s, switch (l.m.arch) {
                .x86_64, .x86 => "jmp",
                .riscv64, .riscv32, .s390x => "j",
                .sparc, .sparc64 => "ba",
                .m68k => "bra",
                .avr => "rjmp",
                else => "b",
            },
            // Behind a jump there is one more instruction.
            end,
            if (l.m.arch.isMips() or l.m.arch == .sparc or l.m.arch == .sparc64) "\tnop\n" else "",
        });
    }
    return l.format("{s}{d}:\n", .{ s, end });
}

/// WebAssembly: every operand is a local of its own, which is what `%0` stands for. The values come
/// from the operand stack and go back there. The first line asks whoever prints the function for
/// the locals: `@L0@` is the first of them (`with_locals` in cfront/wasm_text.sig in Sig).
fn stackMachine(l: *Lower, i: u32, loc: u32, template: []const u8, list: []const u32) lower.Error!void {
    const u = l.u;
    const nout = list[0];
    const count = nout + list[1];
    for (list[3 + 3 * count ..][0..list[2]]) |c| if ((named(l, textOf(u, c)) orelse return l.no(c, "this register is not known")) != .nothing) return l.no(c, "this clobber is not supported");
    if (nout > 2) return l.no(i, "asm with more than two outputs is not supported here");
    var store: [max_operands]Item = @splat(.{});
    const items = store[0..count];
    var ops: [max_operands]expansion.Operand = undefined;
    var args: [2 * max_operands][2]u32 = undefined;
    // Behind each other: the last one is on top of the stack.
    var pushed: [2 * max_operands]u32 = undefined;
    var n: u32 = 0;
    var numbers: [max_operands]u32 = @splat(0);
    var next: u32 = 0;
    var locals: []const u8 = "@LOCALS@";
    var o: lower.Blob = .{};
    for (items, ops[0..count], 0..) |*it, *op, k| {
        const own = list[3 + 3 * k ..][0..3];
        const out = k < nout;
        it.* = .{
            .tree = own[2],
            .name = if (own[0] == none) "" else u.text(own[0]),
            .want = try parse(l, own[1], 0),
            .ty = u.tree(own[2]).ty.bare(),
            .out = out,
        };
        const w = &it.want;
        if (!out and w.imm and w.tied == null) if (try constantOf(l, it)) |v| {
            op.* = .{ .name = it.name, .size = 4, .value = v };
            continue;
        };
        if (w.tied) |t| {
            if (out or t >= nout) return l.no(own[1], "this is not the number of an output");
        } else if (w.gp == 0) return l.no(it.tree, if (w.mem) "an operand in memory is not supported here: give its address" else "this operand must be a constant");
        const rep = l.repOf(u.types.unatomic(it.ty).bare());
        const ty: Ty = switch (rep) {
            .int => |x| x.ty,
            .flt => |x| x,
            else => return l.no(it.tree, "an operand of this type is not supported here"),
        };
        const number = if (w.tied) |t| numbers[t] else blk: {
            locals = try l.format("{s}{s}{s}", .{ locals, if (next == 0) "" else " ", switch (ty) {
                .f32 => "f32",
                .f64 => "f64",
                .i64 => "i64",
                else => "i32",
            } });
            next += 1;
            break :blk next - 1;
        };
        if (w.tied) |t| {
            const other = switch (l.repOf(u.types.unatomic(items[t].ty).bare())) {
                .int => |x| x.ty,
                .flt => |x| x,
                else => return error.Unsupported,
            };
            const same = if (ty.isInt() and other.isInt()) (ty.size() > 4) == (other.size() > 4) else ty == other;
            if (!same) return l.no(it.tree, "this input has another type than its output");
        }
        numbers[k] = number;
        op.* = .{ .name = it.name, .size = @intCast(ty.size()), .value = .{ .reg = try l.format("@L{d}@", .{number}) } };
        if (out) {
            it.lval = try l.place(it.tree);
            o.ret[k] = .{ .ty = ty, .loc = Loc.gp(@intCast(k)) };
            if (!w.both) continue;
        }
        const v = switch (if (out) try l.get(it.lval) else try l.expr(it.tree)) {
            .v => |v| if (rep == .int) try l.widened(v, l.isSigned(it.ty)) else v,
            else => return error.Unsupported,
        };
        args[n] = .{ v, Loc.gp(n) };
        pushed[n] = number;
        n += 1;
    }
    var before: []const u8 = "";
    var after: []const u8 = "";
    var k = n;
    while (k > 0) {
        k -= 1;
        before = try l.format("{s}\tlocal.set @L{d}@\n", .{ before, pushed[k] });
    }
    for (numbers[0..nout]) |x| after = try l.format("{s}\tlocal.get @L{d}@\n", .{ after, x });
    l.m.number += 1;
    var diag: assembler.Diag = .{};
    const w = &l.m.work;
    const text = expansion.expand(template, ops[0..count], .{
        .target = .{ .arch = more.archOf(l.m.arch) orelse return error.Unsupported, .format = .elf },
        .unique = l.m.number,
    }, w.mem[w.pos..], &diag) catch |e| switch (e) {
        error.NoSpace => return error.NoSpace,
        else => return l.m.fail(if (loc != 0) loc else l.loc, "asm: {s}", u.symbols.intern(diag.message()) catch none),
    };
    w.pos += text.len;
    const r = try l.blob(try l.format("{s}\n{s}{s}\n{s}", .{ locals, before, text, after }), args[0..n], o);
    for (items[0..nout], r[0..nout]) |*it, v| _ = try l.set(it.lval, .{ .v = v });
}
