//! Functions in a file, for optimization over the files of a program: what `inline.sig` takes
//! copies of (`Body`) as bytes, and back.
//!
//! A package holds the functions of one object file that others may take a copy of. The compiler
//! puts it into the section `.sig_lto`, which no linker copies into a program. Packages may stand
//! behind each other, with zeros between them, as when a linker joins objects.
//!
//!   "SIGL"  version  3 zeros  u32 length of the rest  u64 XxHash64 of the rest   (little endian)
//!   the rest: 16 bytes of key: whose code may be mixed (processor, system, options)
//!             symbols: how many, then each: kind, alignment (its logarithm), length, bytes
//!             functions: how many, then each: symbol, wish, cost, length, body
//!
//! Numbers are LEB128. A body lists its slots, then its blocks with their instructions in order;
//! an operand says how many instructions back its value is made, so there are no lists to repair.
//! The reader trusts nothing: `decode` ends in `error.Invalid` unless every number is in range, every
//! operand has the type its instruction wants, and every value is made on all ways to its use.

const std = @import("std");
const ir = @import("ir.sig");
const cfg = @import("cfg.sig");
const inliner = @import("inline.sig");
const whole = @import("whole.sig");
const Func = ir.Func;
const Inst = ir.Inst;
const Ty = ir.Ty;
const V = ir.V;
const none = ir.none;

pub const magic = "SIGL";
/// Changes whenever `ir.Op`, `ir.Ty`, `ir.Cc` or anything below does.
pub const version = 3;
const header = 20;
/// More of anything in one body is no function anybody copies.
const most = 1 << 20;

pub const Invalid = error{Invalid};
pub const Key = [16]u8;

pub const Kind = enum(u8) {
    /// A function that is called.
    callee,
    /// The address of a function or variable.
    address,
    /// Bytes nobody writes to; the name is the bytes.
    bytes,
};
pub const Symbol = struct { kind: Kind, log2_align: u8 = 0, name: []const u8 };

// ---- writing ----

/// Bytes that become longer in the caller's memory.
pub const Out = struct {
    mem: []u8,
    n: usize = 0,

    pub fn bytes(o: *Out, x: []const u8) ir.Error!void {
        if (o.mem.len - o.n < x.len) return error.NoSpace;
        @memcpy(o.mem[o.n..][0..x.len], x);
        o.n += x.len;
    }
    pub fn byte(o: *Out, x: u8) ir.Error!void {
        return o.bytes(&.{x});
    }
    pub fn num(o: *Out, x: u64) ir.Error!void {
        var y = x;
        while (y >= 0x80) : (y >>= 7) try o.byte(@as(u8, @truncate(y)) | 0x80);
        try o.byte(@truncate(y));
    }
    pub fn signed(o: *Out, x: i64) ir.Error!void {
        return o.num(@as(u64, @bitCast(x << 1)) ^ @as(u64, @bitCast(x >> 63)));
    }
    pub fn slice(o: *const Out) []const u8 {
        return o.mem[0..o.n];
    }
};

/// A package that is being made. `symbols` and `functions` are the caller's memory too, since how many
/// there are stands in front of them.
pub const Builder = struct {
    symbols: Out,
    nsymbols: u32 = 0,
    functions: Out,
    nfunctions: u32 = 0,

    /// The number of a new symbol. The caller keeps those it has.
    pub fn symbol(b: *Builder, x: Symbol) ir.Error!u32 {
        const mark = b.symbols.n;
        errdefer b.symbols.n = mark;
        try b.symbols.byte(@backingInt(x.kind));
        try b.symbols.byte(x.log2_align);
        try b.symbols.num(x.name.len);
        try b.symbols.bytes(x.name);
        b.nsymbols += 1;
        return b.nsymbols - 1;
    }
    /// `name`: its symbol. `numbers`: for each symbol of `k` the one of the package, or none, which is
    /// `Unsupported` where the body has it. `ptr`: `Func.ptr`.
    pub fn function(b: *Builder, s: *ir.Scratch, name: u32, k: *const whole.Kept, ptr: Ty, numbers: []const u32) ir.Error!void {
        const o = &b.functions;
        const mark = o.n;
        errdefer o.n = mark;
        try o.num(name);
        try o.byte(@backingInt(k.wish));
        try o.num(k.cost);
        // Four bytes of length, filled in behind the body.
        const at = o.n;
        try o.bytes(&.{ 0, 0, 0, 0 });
        try encode(o, s, k.body, ptr, numbers);
        std.mem.writeInt(u32, o.mem[at..][0..4], @intCast(o.n - at - 4), .little);
        b.nfunctions += 1;
    }
    pub fn finish(b: *const Builder, key: Key, out: *Out) ir.Error!void {
        const start = out.n;
        try out.bytes(magic);
        try out.bytes(&.{ version, 0, 0, 0 });
        try out.bytes(&@as([12]u8, @splat(0)));
        const first = out.n;
        try out.bytes(&key);
        try out.num(b.nsymbols);
        try out.bytes(b.symbols.slice());
        try out.num(b.nfunctions);
        try out.bytes(b.functions.slice());
        const rest = out.mem[first..out.n];
        std.mem.writeInt(u32, out.mem[start + 8 ..][0..4], std.math.cast(u32, rest.len) orelse return error.NoSpace, .little);
        std.mem.writeInt(u64, out.mem[start + 12 ..][0..8], std.hash.XxHash64.hash(0, rest), .little);
    }
};

/// Only what a front end makes, before any pass.
fn isKnown(op: ir.Op) bool {
    return switch (op) {
        .nop, .frame, .phi, .adc, .sbb, .icmpc, .pack, .unpack, .cmpf, .testf, .fcmpf, .setcc, .selcc, .brcc, .reload, .spill, .madd, .extr, .msub, .addf, .subf, .sbcf, .invoke, .lengthen, .pairs => false,
        else => true,
    };
}

fn encode(o: *Out, s: *ir.Scratch, b: inliner.Body, ptr: Ty, numbers: []const u32) ir.Error!void {
    const mark = s.pos;
    defer s.pos = mark;
    // In the order of the code: every block that is reached, and what is in it.
    const nb: u32 = @intCast(b.blocks.len);
    const block = try s.fill(u32, nb, none);
    const order = try s.take(u32, nb);
    const value = try s.fill(u32, b.insts.len, none);
    const view: Func = .{ .insts = @constCast(b.insts), .n = @intCast(b.insts.len), .blocks = @constCast(b.blocks), .nb = nb, .extra = @constCast(b.extra), .ne = @intCast(b.extra.len), .slots = @constCast(b.slots), .ns = @intCast(b.slots.len), .rpo = &.{}, .ptr = ptr };
    if (nb == 0 or !try isSound(&view, s)) return error.Unsupported;
    // Reverse postorder, so that values come before their uses.
    var reached: u32 = 0;
    {
        const stack = try s.take([2]u32, nb);
        var sp: usize = 1;
        stack[0] = .{ 0, 0 };
        block[0] = 0;
        while (sp > 0) {
            const top = &stack[sp - 1];
            const to = view.succs(top[0]);
            if (top[1] < to.len) {
                const t = to[to.len - 1 - top[1]];
                top[1] += 1;
                if (block[t] != none) continue;
                block[t] = 0;
                stack[sp] = .{ t, 0 };
                sp += 1;
            } else {
                sp -= 1;
                reached += 1;
                order[nb - reached] = top[0];
            }
        }
    }
    const list = order[nb - reached ..];
    var n: u32 = 0;
    for (list, 0..) |x, k| {
        block[x] = @intCast(k);
        var v = b.blocks[x].first;
        while (v != none) : (v = b.insts[v].next) {
            if (b.insts[v].op == .nop) continue;
            value[v] = n;
            n += 1;
        }
    }
    try o.num(b.slots.len);
    for (b.slots) |x| {
        try o.num(x.size);
        try o.byte(x.log2_align | @as(u8, if (x.keep) 0x40 else 0) | @as(u8, if (x.top) 0x80 else 0));
        try o.byte(@backingInt(x.holds));
    }
    try o.num(n);
    try o.num(list.len);
    for (list) |x| {
        const blk = &b.blocks[x];
        var count: u32 = 0;
        var v = blk.first;
        while (v != none) : (v = b.insts[v].next) count += @intFromBool(b.insts[v].op != .nop);
        try o.num(count);
        try o.byte(blk.hint);
        v = blk.first;
        while (v != none) : (v = b.insts[v].next) {
            const i = &b.insts[v];
            if (i.op == .nop) continue;
            try instruction(o, &view, v, value, block, numbers);
        }
    }
}

fn back(o: *Out, value: []const u32, at: u32, v: V) ir.Error!void {
    if (value[v] == none or value[v] >= at) return error.Unsupported;
    return o.num(at - value[v]);
}

/// Whether the reader takes `x` as the place of an argument (`stack`) or a result.
fn isPlace(x: u32, stack: bool) bool {
    // Registers are bits of a set.
    return if (x >> 24 < 2) x & 0xff_ffff < 32 else stack and x >> 24 == 2;
}

fn putPlace(o: *Out, x: u32) ir.Error!void {
    if (!isPlace(x, true)) return error.Unsupported;
    return o.num(x);
}

fn instruction(o: *Out, f: *const Func, v: V, value: []const u32, block: []const u32, numbers: []const u32) ir.Error!void {
    const i = &f.insts[v];
    // What the reader would refuse is not written.
    if (!isKnown(i.op) or !isShaped(f, v) or i.flags.mem or i.flags.mark) return error.Unsupported;
    const at = value[v];
    const misc = i.cc != .eq or i.scale != 0 or i.from != .void or @as(u8, @bitCast(i.flags)) != 0;
    var mask: u8 = 0;
    if (i.a != none) mask |= 1;
    if (i.b != none) mask |= 2;
    if (i.c != none) mask |= 4;
    if (i.imm != 0) mask |= 8;
    if (misc) mask |= 16;
    if ((i.op == .sym or i.op == .slot or i.op == .param or i.op == .call) and i.aux != none) mask |= 32;
    try o.byte(@backingInt(i.op));
    try o.byte(@backingInt(i.ty));
    try o.byte(mask);
    for ([_]V{ i.a, i.b, i.c }) |x| if (x != none) try back(o, value, at, x);
    if (mask & 8 != 0) try o.signed(i.imm);
    if (misc) try o.bytes(&.{ @backingInt(i.cc), i.scale, @backingInt(i.from), @bitCast(i.flags) });
    if (mask & 32 != 0) switch (i.op) {
        .sym, .call => {
            const x = if (i.aux < numbers.len) numbers[i.aux] else none;
            if (x == none) return error.Unsupported;
            try o.num(x);
        },
        .param => try putPlace(o, i.aux),
        else => try o.num(i.aux),
    };
    switch (i.op) {
        .call => {
            if (f.call(v).more[0] != none) return error.Unsupported;
            for (f.call(v).ret) |x| if (x != none and !isPlace(x, false)) return error.Unsupported;
            for (f.extra[i.info..][0..ir.Call.words]) |x| try o.num(x);
            for (f.args(v), 0..) |x, k| if (k % 2 == 0) try back(o, value, at, x) else try putPlace(o, x);
        },
        .ret => {
            const list = f.rets(v);
            try o.num(list.len / 2);
            for (list, 0..) |x, k| if (k % 2 == 0) try back(o, value, at, x) else try putPlace(o, x);
        },
        .table => {
            const to = f.succs(i.block);
            const entries = f.entries(v);
            try o.num(to.len);
            try o.num(entries.len);
            for (to) |x| try o.num(block[x]);
            for (entries) |x| try o.num(x);
        },
        .br => try o.num(block[f.blocks[i.block].succ[0]]),
        .cbr => for (f.blocks[i.block].succ) |x| try o.num(block[x]),
        else => {},
    }
}

// ---- reading ----

pub const In = struct {
    bytes: []const u8,
    at: usize = 0,

    pub fn take(x: *In, n: u64) Invalid![]const u8 {
        if (n > x.bytes.len - x.at) return error.Invalid;
        const r = x.bytes[x.at..][0..@intCast(n)];
        x.at += r.len;
        return r;
    }
    pub fn byte(x: *In) Invalid!u8 {
        return (try x.take(1))[0];
    }
    pub fn num(x: *In) Invalid!u64 {
        var r: u64 = 0;
        for (0..10) |k| {
            const b = try x.byte();
            if (k == 9 and b > 1) return error.Invalid;
            r |= @as(u64, b & 0x7f) << @intCast(7 * k);
            if (b < 0x80) return r;
        }
        return error.Invalid;
    }
    /// A number below `limit`.
    pub fn below(x: *In, limit: u64) Invalid!u32 {
        const r = try x.num();
        if (r >= limit) return error.Invalid;
        return @intCast(r);
    }
    pub fn word(x: *In) Invalid!u32 {
        return std.math.cast(u32, try x.num()) orelse error.Invalid;
    }
    pub fn signed(x: *In) Invalid!i64 {
        const r = try x.num();
        return @as(i64, @bitCast(r >> 1)) ^ -@as(i64, @intCast(r & 1));
    }
    fn tag(x: *In, comptime E: type) Invalid!E {
        return std.enums.fromInt(E, try x.byte()) orelse error.Invalid;
    }
};

/// One package of a section. `next` gives them all.
pub const Package = struct {
    key: Key,
    /// Behind the key.
    rest: []const u8,

    /// The next package in `in`; null: that was all. One of another version of the compiler is passed
    /// over.
    pub fn next(in: *In) Invalid!?Package {
        while (true) {
            while (in.at < in.bytes.len and in.bytes[in.at] == 0) in.at += 1;
            if (in.at == in.bytes.len) return null;
            const h = try in.take(header);
            if (!std.mem.eql(u8, h[0..4], magic) or h[5] != 0 or h[6] != 0 or h[7] != 0) return error.Invalid;
            const rest = try in.take(std.mem.readInt(u32, h[8..12], .little));
            if (h[4] != version) continue;
            if (std.hash.XxHash64.hash(0, rest) != std.mem.readInt(u64, h[12..20], .little)) return error.Invalid;
            if (rest.len < 16) return error.Invalid;
            return .{ .key = rest[0..16].*, .rest = rest[16..] };
        }
    }
};

/// A function of a package that nobody has decoded.
pub const Packed = struct { symbol: u32, wish: whole.Wish, cost: u32, body: []const u8 };

/// Goes through the symbols and then the functions of a package:
/// `while (try r.symbol()) |x| ...; while (try r.function()) |x| ...;`
pub const Reader = struct {
    in: In,
    nsymbols: u32 = 0,
    left: u32,
    state: enum { symbols, functions } = .symbols,

    pub fn init(p: Package) Invalid!Reader {
        var in: In = .{ .bytes = p.rest };
        // Every symbol takes three bytes at least.
        const n = try in.below(p.rest.len + 1);
        return .{ .in = in, .left = n, .nsymbols = n };
    }
    pub fn symbol(r: *Reader) Invalid!?Symbol {
        if (r.state != .symbols) return null;
        if (r.left == 0) {
            r.state = .functions;
            r.left = try r.in.below(r.in.bytes.len + 1);
            return null;
        }
        r.left -= 1;
        const kind = try r.in.tag(Kind);
        const al = try r.in.byte();
        if (al > 12) return error.Invalid;
        const name = try r.in.take(try r.in.num());
        // It goes into assembly text.
        if (kind != .bytes) {
            if (name.len == 0) return error.Invalid;
            for (name) |c| if (c < ' ' or c == '"' or c == '\\' or c == 0x7f) return error.Invalid;
        }
        return .{ .kind = kind, .log2_align = al, .name = name };
    }
    pub fn function(r: *Reader) Invalid!?Packed {
        if (r.state != .functions) return error.Invalid;
        if (r.left == 0) return if (r.in.at == r.in.bytes.len) null else error.Invalid;
        r.left -= 1;
        const sym = try r.in.below(r.nsymbols);
        const wish = try r.in.tag(whole.Wish);
        const cost = try r.in.word();
        const n = std.mem.readInt(u32, (try r.in.take(4))[0..4], .little);
        return .{ .symbol = sym, .wish = wish, .cost = cost, .body = try r.in.take(n) };
    }
};

/// The body in memory of `s`, which it keeps. Its symbols are the package's, of which `kinds` says what
/// they are. `ptr` is the type of an address here.
pub fn decode(bytes: []const u8, s: *ir.Scratch, ptr: Ty, kinds: []const Kind) (Invalid || error{ NoSpace, Unsupported })!inliner.Body {
    var in: In = .{ .bytes = bytes };
    const ns = try in.below(most);
    // What one byte cannot say is not taken memory for.
    if (ns > bytes.len) return error.Invalid;
    const slots = try s.take(ir.Slot, ns);
    for (slots) |*x| {
        const size = try in.num();
        if (size > 1 << 30) return error.Invalid;
        const al = try in.byte();
        if (al & 0x3f > 12) return error.Invalid;
        x.* = .{ .size = @intCast(size), .log2_align = al & 0x3f, .keep = al & 0x40 != 0, .top = al & 0x80 != 0, .holds = try in.tag(@FieldType(ir.Slot, "holds")) };
    }
    const n = try in.below(most);
    const nb = try in.below(most);
    // An instruction takes three bytes at least.
    if (n > bytes.len or nb > n or nb == 0) return error.Invalid;
    const insts = try s.take(Inst, n);
    const blocks = try s.take(ir.Block, nb);
    // Every word of `extra` is a number in the bytes.
    const extra = try s.take(u32, bytes.len);
    @memset(blocks, .{});
    var f: Func = .{ .insts = insts, .blocks = blocks, .nb = nb, .extra = extra, .slots = slots, .ns = ns, .rpo = &.{}, .ptr = ptr };
    for (blocks, 0..) |*blk, b| {
        const count = try in.below(n - f.n + 1);
        blk.hint = try in.byte();
        if (count == 0 or blk.hint > 2) return error.Invalid;
        for (0..count) |k| {
            const v = f.n;
            const i: Inst = try one(&in, &f, @intCast(b), v, nb, kinds);
            if (i.op.isTerm() != (k + 1 == count)) return error.Invalid;
            insts[v] = i;
            f.n += 1;
            f.linkLast(@intCast(b), v);
            if (!isShaped(&f, v)) return error.Invalid;
        }
    }
    if (f.n != n or in.at != bytes.len) return error.Invalid;
    if (!try isSound(&f, s)) return error.Invalid;
    return .{ .insts = insts, .blocks = blocks, .extra = extra[0..f.ne], .slots = slots };
}

/// Whether every value is made on all ways to its uses.
fn isSound(f0: *const Func, s: *ir.Scratch) error{ NoSpace, Unsupported }!bool {
    const mark = s.pos;
    defer s.pos = mark;
    // `analyze` writes to blocks and behind `extra`.
    var f = f0.*;
    var edges: usize = 0;
    for (0..f.nb) |b| edges += f0.succs(@intCast(b)).len;
    f.extra = try s.take(u32, f0.ne + edges + 1);
    @memcpy(f.extra[0..f0.ne], f0.extra[0..f0.ne]);
    // 0 means that there is no place for predecessors yet.
    f.ne = @max(1, f0.ne);
    f.blocks = try s.take(ir.Block, f.nb);
    @memcpy(f.blocks, f0.blocks[0..f.nb]);
    for (f.blocks) |*x| x.* = .{ .first = x.first, .last = x.last, .succ = x.succ };
    f.rpo = try s.take(u32, f.nb);
    cfg.analyze(&f, s) catch |e| return if (e == error.NoSpace) error.NoSpace else false;
    // The place in its block.
    const place = try s.fill(u32, f.n, 0);
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        var n: u32 = 1;
        while (v != none) : (v = f.insts[v].next) {
            place[v] = n;
            n += 1;
        }
    }
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            var k: u32 = 0;
            while (f.operand(v, k)) |x| : (k += 1) if (x.* != none) {
                if (place[x.*] == 0) return false;
                const from = f.insts[x.*].block;
                if (if (from == b) place[x.*] >= place[v] else !f.dominates(from, b)) return false;
            };
        }
    }
    return true;
}

fn earlier(in: *In, v: V) Invalid!V {
    const x = try in.num();
    if (x == 0 or x > v) return error.Invalid;
    return v - @as(u32, @intCast(x));
}
fn location(in: *In) Invalid!u32 {
    const x = try in.word();
    return if (isPlace(x, true)) x else error.Invalid;
}
fn put(f: *Func, x: u32) Invalid!void {
    if (f.ne == f.extra.len) return error.Invalid;
    f.extra[f.ne] = x;
    f.ne += 1;
}

fn one(in: *In, f: *Func, b: u32, v: V, nb: u32, kinds: []const Kind) Invalid!Inst {
    var i: Inst = .{ .op = try in.tag(ir.Op), .ty = try in.tag(Ty) };
    if (!isKnown(i.op)) return error.Invalid;
    const mask = try in.byte();
    if (mask & 1 != 0) i.a = try earlier(in, v);
    if (mask & 2 != 0) i.b = try earlier(in, v);
    if (mask & 4 != 0) i.c = try earlier(in, v);
    if (mask & 8 != 0) i.imm = try in.signed();
    if (mask & 16 != 0) {
        i.cc = try in.tag(ir.Cc);
        i.scale = try in.byte();
        i.from = try in.tag(Ty);
        i.flags = @bitCast(try in.byte());
        if (i.scale > 3 or i.flags.mem or i.flags.mark) return error.Invalid;
    }
    if (mask & 0xc0 != 0) return error.Invalid;
    const named = mask & 32 != 0;
    switch (i.op) {
        .sym => {
            if (!named) return error.Invalid;
            i.aux = try in.below(kinds.len);
            if (kinds[i.aux] == .callee) return error.Invalid;
        },
        .slot => {
            if (!named) return error.Invalid;
            i.aux = try in.below(f.ns);
        },
        .param => {
            if (!named) return error.Invalid;
            i.aux = try location(in);
        },
        .call => {
            if (named) {
                i.aux = try in.below(kinds.len);
                if (kinds[i.aux] != .callee) return error.Invalid;
            }
            // Either a name or an address.
            if (named == (i.a != none)) return error.Invalid;
            i.info = f.ne;
            var words: [ir.Call.words]u32 = undefined;
            for (&words) |*x| x.* = try in.word();
            const c: *align(4) const ir.Call = @ptrCast(&words);
            for (c.more) |x| if (x != none) return error.Invalid;
            for (c.ret) |x| if (x != none and !isPlace(x, false)) return error.Invalid;
            if (c.noreturn_ > 1 or c.stack_size > 1 << 24 or c.nargs > in.bytes.len) return error.Invalid;
            for (words) |x| try put(f, x);
            for (0..c.nargs) |_| {
                try put(f, try earlier(in, v));
                try put(f, try location(in));
            }
        },
        .ret => {
            i.aux = f.ne;
            const n = try in.below(in.bytes.len);
            if (i.imm != 0) return error.Invalid;
            try put(f, n);
            for (0..n) |_| {
                try put(f, try earlier(in, v));
                try put(f, try location(in));
            }
        },
        .table => {
            i.aux = f.ne;
            const n = try in.below(in.bytes.len);
            const m = try in.below(in.bytes.len);
            if (n == 0) return error.Invalid;
            try put(f, n);
            try put(f, m);
            for (0..n) |_| try put(f, try in.below(nb));
            for (0..m) |_| try put(f, try in.below(n));
        },
        .br => {
            f.blocks[b].succ[0] = try in.below(nb);
        },
        .cbr => {
            for (&f.blocks[b].succ) |*x| x.* = try in.below(nb);
        },
        else => {},
    }
    if (named and i.op != .sym and i.op != .slot and i.op != .param and i.op != .call) return error.Invalid;
    return i;
}

/// Whether the operands of `v` are what its instruction wants. The passes and the code generators count
/// on it.
pub fn isShaped(f: *const Func, v: V) bool {
    const i = &f.insts[v];
    const ty = i.ty;
    const A: ?Ty = if (i.a == none) null else f.typeOf(i.a);
    const Y: ?Ty = if (i.b == none) null else f.typeOf(i.b);
    const C: ?Ty = if (i.c == none) null else f.typeOf(i.c);
    const ints = !ty.isFloat() and ty != .void;
    switch (i.op) {
        .param, .iconst => return ty != .void and A == null and Y == null and C == null,
        .sym, .slot => return ty == f.ptr and A == null and Y == null and C == null,
        .add, .sub, .mul, .@"and", .@"or", .xor, .mulhu, .mulhs => return ints and A == ty and (Y == null or Y == ty) and C == null,
        // The count of a vector is one number for all lanes, or a constant.
        .shl, .shr, .sar => return ints and A == ty and (Y == null or (Y == ty and ty.isInt())) and C == null,
        .udiv, .sdiv, .urem, .srem => return ty.isInt() and A == ty and (Y == null or Y == ty) and C == null,
        .neg, .not => return ints and A == ty and Y == null and C == null,
        .clz, .ctz, .popcnt, .bswap => return ty.isInt() and A == ty and Y == null and C == null,
        .fadd, .fsub, .fmul, .fdiv => return ty.isFloat() and A == ty and (Y == null or Y == ty) and C == null,
        .fmin, .fmax => return ty.isFloat() and A == ty and Y == ty and C == null,
        .fma => return ty.isFloat() and A == ty and Y == ty and C == ty and i.imm >= 0 and i.imm <= 3,
        .fneg, .fabs, .fsqrt => return ty.isFloat() and A == ty and Y == null and C == null,
        .fround => return ty.isFloat() and A == ty and Y == null and C == null and @backingInt(i.cc) >= 1 and @backingInt(i.cc) <= 3,
        .icmp => return ty.isInt() and A == ty and (Y == null or Y == ty) and C == null,
        .fcmp => return ty.isFloat() and !ty.isVec() and A == ty and Y == ty and C == null,
        .select => return ty != .void and !ty.isVec() and A == .i8 and Y == ty and C == ty,
        .zext, .sext => return ty.isInt() and i.from.isInt() and A == i.from and ty.size() > i.from.size() and Y == null and C == null,
        .trunc => return ty.isInt() and i.from.isInt() and A == i.from and ty.size() < i.from.size() and Y == null and C == null,
        .bitcast => return ty != .void and A == i.from and ty.size() == i.from.size() and Y == null and C == null,
        .sitofp => return ty.isFloat() and !ty.isVec() and i.from.isInt() and i.from.size() >= 4 and A == i.from and Y == null and C == null,
        .fptosi => return ty.isInt() and ty.size() >= 4 and i.from.isFloat() and !i.from.isVec() and A == i.from and Y == null and C == null,
        // An f16 is an `.i16`.
        .fpext => return ((ty == .f64 and i.from == .f32) or (ty.isFloat() and !ty.isVec() and i.from == .i16)) and A == i.from and Y == null and C == null,
        .fptrunc => return ((ty == .f32 and i.from == .f64) or (ty == .i16 and i.from.isFloat() and !i.from.isVec())) and A == i.from and Y == null and C == null,
        .splat => return ty.isVec() and A == ty.elem() and Y == null and C == null,
        .extract => return i.from.isVec() and A == i.from and ty == i.from.elem() and i.imm >= 0 and i.imm < i.from.lanes() and Y == null and C == null,
        .copy => return ty != .void and A == ty and Y == null and C == null,
        .load => return ty != .void and A == f.ptr and (Y == null or Y == f.ptr) and C == null,
        .store => return ty != .void and A == f.ptr and (Y == null or Y == f.ptr) and C == ty,
        .lea => return ty == f.ptr and A == ty and (Y == null or Y == ty) and C == null,
        .memcpy, .memmove => return A == f.ptr and Y == f.ptr and (C == null or C == f.ptr) and (C != null or i.imm >= 0),
        .memset => return A == f.ptr and Y == .i8 and (C == null or C == f.ptr) and (C != null or i.imm >= 0),
        .swap, .fetchadd => return ty.isInt() and A == f.ptr and Y == null and C == ty,
        .cas => return ty.isInt() and A == f.ptr and Y == ty and C == ty,
        .fence => return A == null and Y == null and C == null,
        .call => {
            const c = f.call(v);
            if ((ty != .void) != (c.ret[0] != none) and ty != .void) return false;
            for (f.args(v), 0..) |x, k| if (k % 2 == 0 and f.typeOf(x) == .void) return false;
            return (A == null or A == f.ptr) and Y == null and C == null;
        },
        // Right behind its call.
        .callres => return ty != .void and i.a != none and i.prev == i.a and f.insts[i.a].op == .call and f.call(i.a).ret[1] != none and Y == null and C == null,
        .cbr => return A == .i8 and Y == null and C == null,
        .table => return (ty == .i32 or ty == .i64) and A == ty and Y == null and C == null,
        .ret => {
            // A tail call names its function elsewhere, and nobody wants a copy of one.
            if (i.imm != 0) return false;
            for (f.rets(v), 0..) |x, k| if (k % 2 == 0 and f.typeOf(x) == .void) return false;
            return A == null and Y == null and C == null;
        },
        .br, .unreach, .trap => return A == null and Y == null and C == null,
        // `hadd`, `smin` and the others for vectors only come from passes.
        else => return false,
    }
}

// ---- tests ----

const kit = @import("testing.sig");

const sample_sizes: ir.Caps = .{ .insts = 60000, .blocks = 2000, .extra = 60000, .slots = 4000 };

/// A random function, as a front end makes it.
fn sample(s: *ir.Scratch, seed: u64) !Func {
    var prng: std.Random.DefaultPrng = .init(seed);
    var f: Func = try .init(s, sample_sizes);
    var g: kit.Gen = .{ .f = &f, .r = prng.random(), .big = seed % 5 == 0 };
    try g.run();
    return f;
}
/// What `testing.interpret` knows as 5 is symbol 1 of the package.
const sample_numbers = [_]u32{ none, none, none, none, none, 1 };

fn packed_(s: *ir.Scratch, f: *const Func, out: *Out) !void {
    var b: Builder = .{ .symbols = .{ .mem = try s.take(u8, 1000) }, .functions = .{ .mem = try s.take(u8, 1 << 20) } };
    _ = try b.symbol(.{ .kind = .callee, .name = "whole" });
    _ = try b.symbol(.{ .kind = .callee, .name = "five" });
    _ = try b.symbol(.{ .kind = .bytes, .log2_align = 3, .name = "\x00\"\xff" });
    const k: whole.Kept = .{ .body = inliner.body(f), .cost = 77, .id = 0, .wish = .hinted };
    try b.function(s, 0, &k, .i64, &sample_numbers);
    try b.finish(@splat(9), out);
}

test "a function comes back from its bytes and does the same" {
    const mem = try std.testing.allocator.alignedAlloc(u8, .@"16", 64 << 20);
    defer std.testing.allocator.free(mem);
    var ran: u32 = 0;
    for (0..150) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        var s: ir.Scratch = .{ .mem = mem };
        var f = try sample(&s, seed);
        var out: Out = .{ .mem = try s.take(u8, 1 << 20) };
        // Between packages there may be zeros.
        try packed_(&s, &f, &out);
        try out.bytes(&.{ 0, 0, 0 });
        try packed_(&s, &f, &out);
        var in: In = .{ .bytes = out.slice() };
        var count: u32 = 0;
        var body: inliner.Body = undefined;
        while (try Package.next(&in)) |p| : (count += 1) {
            try std.testing.expectEqual(@as(Key, @splat(9)), p.key);
            var r: Reader = try .init(p);
            var kinds: [3]Kind = undefined;
            var n: usize = 0;
            while (try r.symbol()) |x| : (n += 1) {
                kinds[n] = x.kind;
                try std.testing.expectEqualStrings(([_][]const u8{ "whole", "five", "\x00\"\xff" })[n], x.name);
            }
            const x = (try r.function()).?;
            try std.testing.expect(x.symbol == 0 and x.wish == .hinted and x.cost == 77);
            body = try decode(x.body, &s, .i64, &kinds);
            try std.testing.expectEqual(null, try r.function());
        }
        try std.testing.expectEqual(2, count);
        var g: Func = try .init(&s, sample_sizes);
        @memcpy(g.insts[0..body.insts.len], body.insts);
        @memcpy(g.blocks[0..body.blocks.len], body.blocks);
        @memcpy(g.extra[0..body.extra.len], body.extra);
        @memcpy(g.slots[0..body.slots.len], body.slots);
        g.n = @intCast(body.insts.len);
        g.nb = @intCast(body.blocks.len);
        g.ne = @intCast(body.extra.len);
        g.ns = @intCast(body.slots.len);
        g.has_call = true;
        for (g.insts[0..g.n]) |*i| if (i.op == .call) {
            i.aux = 5;
        };
        const input: kit.Inputs = .{ @bitCast(kit.base), 3, seed *% 0x9e3779b97f4a7c15, 200, @as(u32, @bitCast(@as(f32, 2.5))), @bitCast(@as(f64, -7)), seed, 9 };
        try cfg.analyze(&f, &s);
        const want = kit.interpret(&f, &s, input, 400_000, false) catch |e| switch (e) {
            error.TooLong, error.Trap => continue,
            else => return e,
        };
        try cfg.analyze(&g, &s);
        try std.testing.expectEqual(want, try kit.interpret(&g, &s, input, 400_000, false));
        ran += 1;
    }
    try std.testing.expect(ran > 100);
}

test "bytes that are wrong are an error" {
    const mem = try std.testing.allocator.alignedAlloc(u8, .@"16", 64 << 20);
    defer std.testing.allocator.free(mem);
    for (0..20) |seed| {
        var s: ir.Scratch = .{ .mem = mem };
        const f = try sample(&s, seed);
        var out: Out = .{ .mem = try s.take(u8, 1 << 20) };
        try packed_(&s, &f, &out);
        const mark = s.pos;
        var prng: std.Random.DefaultPrng = .init(seed);
        const r = prng.random();
        for (0..200) |k| {
            s.pos = mark;
            const bytes = try s.take(u8, out.n);
            @memcpy(bytes, out.slice());
            var cut: usize = bytes.len;
            if (k % 8 == 0) cut = r.uintLessThan(usize, bytes.len) else bytes[r.uintLessThan(usize, bytes.len)] ^= @as(u8, 1) << r.int(u3);
            var in: In = .{ .bytes = bytes[0..cut] };
            // A changed length may give no package at all; nothing may give a good one.
            if (Package.next(&in)) |p| {
                try std.testing.expect(p == null or std.mem.eql(u8, bytes, out.slice()));
            } else |e| try std.testing.expectEqual(error.Invalid, e);
            // Behind the sum, which anybody can compute, the reader still has to look at everything.
            var in2: In = .{ .bytes = out.slice() };
            const p = (try Package.next(&in2)).?;
            const rest = try s.take(u8, p.rest.len);
            @memcpy(rest, p.rest);
            for (0..1 + r.uintLessThan(usize, 3)) |_| rest[r.uintLessThan(usize, rest.len)] = r.int(u8);
            readAll(.{ .key = p.key, .rest = rest }, &s) catch |e| try std.testing.expect(e == error.Invalid or e == error.NoSpace);
        }
    }
}
fn readAll(p: Package, s: *ir.Scratch) !void {
    var r: Reader = try .init(p);
    var kinds: [300]Kind = undefined;
    var n: usize = 0;
    while (try r.symbol()) |x| : (n += 1) {
        if (n == kinds.len) return;
        kinds[n] = x.kind;
    }
    while (try r.function()) |x| _ = try decode(x.body, s, .i64, kinds[0..n]);
}
