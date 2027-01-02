//! @zpm/cxx: `__asm` as Visual C++ has it, `__asm { mov eax, x }` and `__asm int 3`: read into the same
//! tree as an `asm` of GCC (inline_asm.sig), with `sub` 1. The text stays in Intel's syntax.
//!
//! A variable of the program is an operand in memory, `%a0`, and what the program adds to its name goes
//! into brackets behind that: `dword ptr [x + 4]` is `dword ptr %a0[+4]`. A function is a symbol, a name
//! with a value a number, a label of the function one of `asm goto`. Labels of the text get a number for
//! each copy of it.
//!
//! The registers that are named, and those that instructions use without saying so, are overwritten. A
//! function may end without `return` behind such a text: then its result is what was in eax (edx:eax,
//! st). That goes into a variable without a name, `Func.asm_result`.
//!
//! Not supported, with an error: a `goto` into the text, and members of a structure behind a register.

const std = @import("std");
const base = @import("base.sig");
const lex = @import("lex.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const parser = @import("parser.sig");
const exprs = @import("expr.sig");
const checks = @import("check.sig");
const constant = @import("constant.sig");
const convert_ = @import("convert.sig");
const layout = @import("layout.sig");
const stmts = @import("stmt.sig");

const none = base.none;
const Error = base.Error;
const Type = types.Type;
const Parser = parser.Parser;
const Sym = base.Sym;
const eql = std.mem.eql;

const max_operands = 30;
const max_labels = 30;

/// Whether `__asm` at the parser's place is one of these and not one of GCC.
pub fn isHere(p: *const Parser) bool {
    const t = p.u.target;
    if (!t.msvc() or !(t.arch == .x86 or t.arch == .x86_64)) return false;
    return switch (p.peek(1)) {
        .l_paren, .kw_volatile, .kw_inline, .kw_goto => false,
        else => true,
    };
}

pub fn statement(p: *Parser) Error!u32 {
    const u = p.u;
    const where = p.loc();
    var r: Reader = .{ .p = p };
    // Those that follow each other are one: registers keep their values from one to the next.
    while (p.at(.kw_asm) and isHere(p)) {
        p.next();
        if (p.at(.l_brace)) {
            p.next();
            r.braces = true;
            r.findLabels();
            while (!p.at(.r_brace)) {
                if (p.at(.eof)) return p.fail("'}' is expected here");
                try r.line();
            }
            p.next();
            _ = p.eat(.semi);
        } else {
            r.braces = false;
            r.labels_n = 0;
            try r.line();
        }
    }
    const result = try resultOf(p);
    const text = r.out[0..r.n];
    const at: u32 = @intCast(u.strings.len);
    _ = try u.strings.addAll(text);
    const template = try exprs.stringTree(p, where, at, r.n, .char);

    const mark = u.stack.len;
    _ = try u.stack.addAll(&.{ 0, 0, 0 });
    // Outputs first: the text has their numbers, so those that are only read have theirs behind.
    if (result) |v| {
        const wide = try sizeOf(p, u.decl(v).ty, where);
        const is_float = u.types.isFloat(u.decl(v).ty);
        _ = try u.stack.addAll(&.{ none, try word(p, if (is_float) "=t" else if (wide > u.target.word()) "=A" else "=a", where), try checks.nameOf(p, v, where) });
        u.stack.items[mark] = 1;
        if (!is_float) {
            r.touched &= ~@as(u32, 1);
            if (wide > u.target.word()) r.touched &= ~@as(u32, 4);
        }
    }
    for ([_]bool{ true, false }) |first| for (r.operands[0..r.operands_n]) |*o| if (o.first == first) {
        _ = try u.stack.addAll(&.{ o.name, try word(p, o.constraint, where), o.tree });
    };
    u.stack.items[mark + 1] = r.operands_n;
    const wide = u.target.word() == 8;
    for (general, 0..) |name, k| if ((r.touched >> @intCast(k)) & 1 != 0) {
        var buf: [3]u8 = .{ if (wide) 'r' else 'e', name[0], name[1] };
        _ = try u.stack.add(try word(p, &buf, where));
        u.stack.items[mark + 2] += 1;
    };
    for (0..8) |k| if (r.vectors) {
        _ = try u.stack.add(try word(p, &.{ 'x', 'm', 'm', '0' + @as(u8, @intCast(k)) }, where));
        u.stack.items[mark + 2] += 1;
    };
    for ([_][]const u8{ "memory", "cc" }) |name| _ = try u.stack.add(try word(p, name, where));
    u.stack.items[mark + 2] += 2;
    for (r.jumps[0..r.jumps_n]) |d| _ = try u.stack.add(d);
    return p.make(.{ .op = .asm_stmt, .sub = if (r.framed) 2 else 1, .a = template, .b = try u.popList(mark), .loc = where });
}

fn word(p: *Parser, s: []const u8, where: u32) Error!u32 {
    const at: u32 = @intCast(p.u.strings.len);
    _ = try p.u.strings.addAll(s);
    return exprs.stringTree(p, where, at, @intCast(s.len), .char);
}
fn sizeOf(p: *Parser, ty: Type, where: u32) Error!u64 {
    return (try layout.sizeOf(p.u, ty, where)).size;
}

/// The variable for what such a text leaves as the result of the function; null: it has none that
/// comes in registers.
fn resultOf(p: *Parser) Error!?u32 {
    const u = p.u;
    const t = &u.types;
    if (p.function == none) return null;
    const f = u.funcOf(p.function);
    if (f.asm_result != none) return f.asm_result;
    if (f.role == .constructor or f.role == .destructor or f.co != none) return null;
    if (u.linkageOf(p.function)) |k| if (k.naked) return null;
    const ty = t.node(u.decl(p.function).ty).a.bare();
    if (t.isDependent(ty)) return null;
    const k = t.kind(ty);
    if (!(t.isInteger(ty) or t.isFloat(ty) or k == .pointer or k == .enum_)) return null;
    if (t.isFloat(ty) and u.target.word() == 8) return null;
    if (try sizeOf(p, ty, p.loc()) > 8) return null;
    const v = try u.declareUnnamed(.{ .kind = .variable, .loc = p.loc(), .scope = p.scope, .ty = ty });
    u.decl(v).flags.defined = true;
    u.funcOf(p.function).asm_result = v;
    return v;
}

/// The general registers by their numbers.
const general = [8]*const [2]u8{ "ax", "cx", "dx", "bx", "sp", "bp", "si", "di" };

const Operand = struct {
    name: Sym,
    constraint: []const u8,
    tree: u32,
    /// It needs a register: no copy can stand for it.
    first: bool = false,
};

/// A register: its number if it is one of the first eight general ones, and what else it is.
const Register = struct { n: ?u5 = null, vector: bool = false, general: bool = false };
fn register(name: []const u8, wide: bool) ?Register {
    var s = name;
    if (s.len == 3 and (s[0] == 'e' or (wide and s[0] == 'r'))) s = s[1..];
    if (s.len == 2) {
        for (general, 0..) |g, k| if (eql(u8, s, g)) return .{ .n = @intCast(k), .general = true };
        if (name.len == 2 and (s[1] == 'l' or s[1] == 'h')) if (std.mem.findScalar(u8, "acdb", s[0])) |k| return .{ .n = @intCast(k), .general = true };
        if (name.len == 2 and s[1] == 's' and std.mem.findScalar(u8, "cdefgs", s[0]) != null) return .{};
        if (eql(u8, name, "st")) return .{};
    }
    if (wide and (eql(u8, name, "sil") or eql(u8, name, "dil"))) return .{ .n = if (name[0] == 's') 6 else 7, .general = true };
    if (wide and name.len >= 2 and name[0] == 'r' and std.ascii.isDigit(name[1])) return .{ .general = true };
    for ([_][]const u8{ "xmm", "ymm", "zmm", "mm", "cr", "dr" }) |x| if (std.mem.startsWith(u8, name, x) and name.len > x.len) {
        for (name[x.len..]) |c| if (!std.ascii.isDigit(c)) return null;
        return .{ .vector = x.len == 3 };
    };
    return null;
}

const Reader = struct {
    p: *Parser,
    braces: bool = false,
    out: [16_000]u8 = undefined,
    n: u32 = 0,
    operands: [max_operands]Operand = undefined,
    operands_n: u32 = 0,
    /// The names they were, or what stands for those.
    source: [max_operands]u32 = undefined,
    /// Labels of the function the text jumps to.
    jumps: [max_labels]u32 = undefined,
    jumps_n: u32 = 0,
    /// Labels in the text.
    labels: [64]Sym = undefined,
    labels_n: u32 = 0,
    /// eax, ecx and edx are nobody's.
    touched: u32 = 0b111,
    vectors: bool = false,
    /// It names the frame pointer.
    framed: bool = false,

    fn put(r: *Reader, s: []const u8) Error!void {
        if (s.len > r.out.len - r.n) return r.p.fail("this __asm is too long");
        @memcpy(r.out[r.n..][0..s.len], s);
        r.n += @intCast(s.len);
    }
    fn print(r: *Reader, comptime f: []const u8, args: anytype) Error!void {
        const s = std.fmt.bufPrint(r.out[r.n..], f, args) catch return r.p.fail("this __asm is too long");
        r.n += @intCast(s.len);
    }

    /// The name or number at the parser's place in small letters, "" for everything else.
    fn lowered(r: *const Reader, buf: *[64]u8) []const u8 {
        const t = r.p.token();
        // To C++ these words are operators.
        switch (t.kind) {
            .amp_amp => return "and",
            .pipe_pipe => return "or",
            .caret => return "xor",
            .bang => return "not",
            else => {},
        }
        if (t.sym == none or t.kind == .string_lit) return "";
        const s = r.p.u.text(t.sym);
        if (s.len > buf.len) return "";
        for (buf[0..s.len], s) |*to, c| to.* = std.ascii.toLower(c);
        return buf[0..s.len];
    }
    fn isLabel(r: *const Reader, s: Sym) bool {
        for (r.labels[0..r.labels_n]) |x| if (x == s) return true;
        return false;
    }
    /// The names with ':' behind them at the beginning of an instruction.
    fn findLabels(r: *Reader) void {
        const p = r.p;
        r.labels_n = 0;
        var k: u32 = 0;
        while (true) : (k += 1) {
            const i = p.pos + k;
            if (i + 1 >= p.u.tokens.len) return;
            const t = p.u.tokens[i];
            if (t.kind == .r_brace or t.kind == .eof) return;
            if (t.sym == none or p.u.tokens[i + 1].kind != .colon or r.labels_n == r.labels.len) continue;
            const begins = k == 0 or t.flags.bol or p.u.tokens[i - 1].kind == .kw_asm;
            if (!begins) continue;
            r.labels[r.labels_n] = t.sym;
            r.labels_n += 1;
        }
    }
    fn comment(r: *Reader) void {
        const p = r.p;
        p.next();
        while (!p.token().flags.bol and !p.at(.eof)) {
            // Without braces it ends with the block around, too: `{ __asm int 3; }`.
            if (!r.braces and (p.at(.r_brace) or p.at(.kw_asm))) return;
            p.next();
        }
    }
    /// Nothing more of this instruction; `first`: where it began.
    fn ended(r: *const Reader, first: u32) bool {
        const p = r.p;
        if (p.pos != first and p.token().flags.bol) return true;
        return switch (p.kind()) {
            .eof, .semi, .kw_asm, .r_brace => true,
            else => false,
        };
    }

    fn line(r: *Reader) Error!void {
        const p = r.p;
        if (p.at(.semi)) return r.comment();
        if (p.at(.kw_asm)) return p.next();
        const first = p.pos;
        var buf: [64]u8 = undefined;
        if (r.braces and p.token().sym != none and p.peek(1) == .colon) {
            try r.print(".Lasm%=_{s}:\n", .{p.u.text(p.token().sym)});
            p.next();
            p.next();
            return;
        }
        var name = r.lowered(&buf);
        for ([_][]const u8{ "rep", "repe", "repz", "repne", "repnz", "lock" }) |x| if (eql(u8, name, x)) {
            try r.print("{s} ", .{name});
            p.next();
            if (r.ended(first)) return r.put("\n");
            name = r.lowered(&buf);
            break;
        };
        if (name.len == 0 or (!std.ascii.isAlphabetic(name[0]) and name[0] != '_')) return p.fail("an instruction is expected here");
        p.next();
        r.hidden(name);
        if (eql(u8, name, "_emit") or eql(u8, name, "__emit")) try r.put("\t.byte ") else if (eql(u8, name, "align")) try r.put("\t.balign ") else if (eql(u8, name, "even")) try r.put("\t.balign 2") else try r.print("\t{s} ", .{name});
        try r.parts(name, first);
        try r.put("\n");
        if (p.at(.semi)) r.comment();
    }

    /// The registers an instruction uses without naming them.
    fn hidden(r: *Reader, name: []const u8) void {
        const starts = std.mem.startsWith;
        if (eql(u8, name, "cpuid")) r.touched |= 1 << 3;
        for ([_][]const u8{ "movs", "stos", "lods", "scas", "cmps", "ins", "outs" }) |x| if (starts(u8, name, x)) {
            r.touched |= (1 << 6) | (1 << 7);
        };
        if (eql(u8, name, "call")) r.vectors = true;
    }

    const Part = struct {
        /// The text without the name, and the number of the operand that is the name.
        text: [200]u8 = undefined,
        n: u32 = 0,
        size: [24]u8 = undefined,
        size_n: u32 = 0,
        variable: ?u32 = null,
        bytes: u64 = 0,
        is_register: bool = false,

        fn put(x: *Part, p: *Parser, s: []const u8) Error!void {
            if (s.len > x.text.len - x.n) return p.fail("this operand is too long");
            @memcpy(x.text[x.n..][0..s.len], s);
            x.n += @intCast(s.len);
        }
    };

    fn parts(r: *Reader, name: []const u8, first: u32) Error!void {
        var list: [5]Part = undefined;
        var count: usize = 0;
        while (!r.ended(first)) {
            if (count == list.len) return r.p.fail("an instruction with so many operands is not known");
            list[count] = .{};
            try r.part(&list[count], name, first);
            count += 1;
            if (!r.p.eat(.comma)) break;
        }
        if (!r.ended(first)) return r.p.fail("the end of the instruction is expected here");
        // The size of a variable counts where no register has one.
        const widens = std.mem.startsWith(u8, name, "movzx") or std.mem.startsWith(u8, name, "movsx");
        var sized = eql(u8, name, "lea");
        if (!widens) for (list[0..count], 0..) |*x, k| {
            if (x.is_register and !(k != 0 and eql(u8, x.text[0..x.n], "cl"))) sized = true;
        };
        for (list[0..count], 0..) |*x, k| {
            if (k != 0) try r.put(", ");
            try r.put(x.size[0..x.size_n]);
            const number = x.variable orelse {
                try r.put(x.text[0..x.n]);
                continue;
            };
            if (x.size_n == 0 and !sized) try r.put(switch (x.bytes) {
                1 => "byte ptr ",
                2 => "word ptr ",
                4 => "dword ptr ",
                8 => "qword ptr ",
                10 => "tbyte ptr ",
                16 => "xmmword ptr ",
                else => "",
            });
            try r.print("%a[{s}]", .{r.p.u.text(r.operands[number].name)});
            // `+4` outside of brackets.
            const rest = x.text[0..x.n];
            const open = std.mem.findScalar(u8, rest, '[') orelse rest.len;
            if (open != 0) try r.print("[{s}]", .{rest[0..open]});
            if (!std.mem.startsWith(u8, rest[open..], "[]")) try r.put(rest[open..]) else try r.put(rest[open + 2 ..]);
        }
    }

    fn part(r: *Reader, x: *Part, name: []const u8, first: u32) Error!void {
        const p = r.p;
        const u = p.u;
        var depth: u32 = 0;
        const from = p.pos;
        while (!r.ended(first)) {
            const k = p.kind();
            if (k == .comma and depth == 0) return;
            switch (k) {
                .l_square, .r_square, .l_paren, .r_paren, .plus, .minus, .star, .slash, .colon => {
                    if (k == .l_square or k == .l_paren) depth += 1;
                    if (k == .r_square or k == .r_paren) depth -|= 1;
                    try x.put(p, switch (k) {
                        .l_square => "[",
                        .r_square => "]",
                        .l_paren => "(",
                        .r_paren => ")",
                        .plus => "+",
                        .minus => "-",
                        .star => "*",
                        .slash => "/",
                        else => ":",
                    });
                    p.next();
                    continue;
                },
                .number => {
                    const s = u.text(p.token().sym);
                    const last = s[s.len - 1];
                    if ((last == 'h' or last == 'H') and !std.mem.startsWith(u8, s, "0x")) {
                        try x.put(p, "0x");
                        try x.put(p, s[0 .. s.len - 1]);
                    } else try x.put(p, s);
                    p.next();
                    continue;
                },
                .char_lit => {
                    try r.value(x, try exprs.constantExpression(p));
                    continue;
                },
                else => {},
            }
            var buf: [64]u8 = undefined;
            const w = r.lowered(&buf);
            if (w.len == 0) return p.fail("this is not supported in __asm");
            if (register(w, u.target.word() == 8)) |reg| {
                if (reg.n) |n| {
                    // The stack pointer and the frame are as they were afterwards, or nothing works.
                    if (n == 5) r.framed = true;
                    if (n != 4 and n != 5) r.touched |= @as(u32, 1) << n;
                }
                if (reg.vector) r.vectors = true;
                if (p.pos == from) x.is_register = true;
                try x.put(p, w);
                p.next();
                continue;
            }
            if (sizeWord(w) and depth == 0) {
                if (w.len + 1 > x.size.len - x.size_n) return p.fail("this operand is too long");
                @memcpy(x.size[x.size_n..][0..w.len], w);
                x.size[x.size_n + w.len] = ' ';
                x.size_n += @intCast(w.len + 1);
                p.next();
                continue;
            }
            const is_jump = name[0] == 'j' or std.mem.startsWith(u8, name, "loop");
            if (r.isLabel(p.token().sym)) {
                try x.put(p, ".Lasm%=_");
                try x.put(p, u.text(p.token().sym));
                p.next();
                continue;
            }
            const offset = eql(u8, w, "offset");
            const measure: enum { no, size, length, type } = if (eql(u8, w, "size")) .size else if (eql(u8, w, "length")) .length else if (eql(u8, w, "type")) .type else .no;
            if (offset or (measure != .no and p.peek(1) == .ident)) p.next();
            if (!p.at(.ident) and !p.at(.colon_colon) and !p.at(.kw_this)) return p.fail("a name is expected here");
            const where = p.loc();
            const s = p.token().sym;
            if (is_jump and x.n == 0 and p.peek(1) != .colon_colon and !try exprs.isKnown(p, s)) {
                const d = try stmts.label(p, s);
                for (r.jumps[0..r.jumps_n]) |old| {
                    if (old == d) break;
                } else {
                    if (r.jumps_n == max_labels) return p.fail("__asm that jumps to more than 30 labels is not supported");
                    r.jumps[r.jumps_n] = d;
                    r.jumps_n += 1;
                }
                try x.put(p, "%l[");
                try x.put(p, u.text(s));
                try x.put(p, "]");
                p.next();
                continue;
            }
            const e = try exprs.nameForAsm(p);
            if (p.isDependentTree(e)) return p.failAt(where, "a name in __asm that depends on a template parameter is not supported", none);
            const t = &u.types;
            const ty = u.tree(e).ty;
            if (measure != .no) {
                const one = if (t.kind(ty) == .array) t.node(ty).a else ty;
                const size = try sizeOf(p, one, where);
                const count = if (t.kind(ty) == .array) t.arrayLen(ty) else 1;
                try r.printTo(x, "{d}", .{switch (measure) {
                    .size => size * count,
                    .length => count,
                    else => size,
                }});
                continue;
            }
            const kind = t.kind(ty);
            if (kind == .func or kind == .overloaded) {
                const v = try convert_.rvalue(p, e);
                const n = try r.operand("i", v, none, where);
                // `%0` says `offset` itself.
                try x.put(p, if (offset) "%[" else "%P[");
                try x.put(p, u.text(r.operands[n].name));
                try x.put(p, "]");
                continue;
            }
            if (u.tree(e).category != .lvalue) {
                try r.value(x, e);
                continue;
            }
            if (offset) {
                const at = try p.make(.{ .op = .unary, .sub = @backingInt(lex.Kind.amp), .a = e, .loc = where });
                try checks.settle(p, at);
                const n = try r.operand("i", at, none, where);
                try x.put(p, "%[");
                try x.put(p, u.text(r.operands[n].name));
                try x.put(p, "]");
                continue;
            }
            if (x.variable != null) return p.failAt(where, "an operand with two variables is not possible", none);
            const whole = if (u.tree(e).op == .name) u.tree(e).a else none;
            if (u.target.arch == .x86 and isStatic(p, e)) {
                // Its address is in the instruction.
                const at = try p.make(.{ .op = .unary, .sub = @backingInt(lex.Kind.amp), .a = e, .loc = where });
                try checks.settle(p, at);
                x.variable = try r.operand("i", at, whole, where);
            } else x.variable = try r.operand("m", try convert_.rvalue(p, e), whole, where);
            const size = try sizeOf(p, ty, where);
            if (kind == .array or size > 16 or !std.math.isPowerOfTwo(size) or eql(u8, name, "lea")) r.operands[x.variable.?].first = true;
            var of = ty;
            while (t.kind(of) == .array) of = t.node(of).a;
            x.bytes = if (t.isScalar(of)) try sizeOf(p, of, where) else 0;
            // Without the name `4 + x` and `x + 4` are `4` and `+4`.
            if (x.n != 0 and x.text[x.n - 1] == '+') x.n -= 1 else if (x.n != 0 and x.text[x.n - 1] != '[' and x.text[x.n - 1] != ':') return p.failAt(where, "this use of a variable in __asm is not supported", none);
        }
    }
    fn printTo(r: *Reader, x: *Part, comptime f: []const u8, args: anytype) Error!void {
        var buf: [40]u8 = undefined;
        try x.put(r.p, std.fmt.bufPrint(&buf, f, args) catch return error.NoSpace);
    }
    fn value(r: *Reader, x: *Part, e: u32) Error!void {
        return r.printTo(x, "{d}", .{try constant.integer(r.p, e)});
    }

    /// The number of an operand, a new one unless variable `d` has one already.
    fn operand(r: *Reader, constraint: []const u8, e: u32, d: u32, where: u32) Error!u32 {
        const p = r.p;
        if (d != none) for (r.operands[0..r.operands_n], 0..) |*o, k| {
            const x = p.u.tree(r.source[k]);
            if (x.op == .name and x.a == d and eql(u8, o.constraint, constraint)) return @intCast(k);
        };
        if (r.operands_n == max_operands - 1) return p.failAt(where, "__asm with more than 29 variables is not supported", none);
        var buf: [16]u8 = undefined;
        const name = std.fmt.bufPrint(&buf, "v{d}", .{r.operands_n}) catch return error.NoSpace;
        r.operands[r.operands_n] = .{ .name = try p.u.symbols.intern(name), .constraint = constraint, .tree = e };
        r.source[r.operands_n] = if (d == none) e else try checks.nameOf(p, d, where);
        r.operands_n += 1;
        return r.operands_n - 1;
    }
};

/// Whether the place of `e` is known to the linker.
fn isStatic(p: *const Parser, e: u32) bool {
    const u = p.u;
    var x = u.tree(e);
    while (x.op == .paren or (x.op == .member and !x.flags.arrow)) x = u.tree(x.a);
    if (x.op != .name) return false;
    const d = u.decl(x.a);
    if (d.kind != .variable or d.flags.thread_local or u.types.isRef(d.ty)) return false;
    if (u.linkageOf(x.a)) |k| if (k.dllimport) return false;
    return @import("number_table.sig").isStatic(u, x.a);
}

fn sizeWord(w: []const u8) bool {
    for ([_][]const u8{ "ptr", "byte", "word", "dword", "fword", "qword", "tbyte", "oword", "xmmword", "ymmword", "mmword", "zmmword", "near", "far", "short" }) |x| if (eql(u8, w, x)) return true;
    return false;
}
