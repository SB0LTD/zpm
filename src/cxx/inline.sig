//! @zpm/cxx: small functions are copied to where they are called (src/opt/whole.sig).
//!
//! A function that is about to be made asks for those it calls (`isMissing`). They are lowered
//! first, and what they call, and kept as they are (`keep`); then the function is lowered once more
//! and gets its copies (`run`). A callee is only made for itself when a call or its address is left
//! (`needLeft`), so what is inlined everywhere is not in the object file.
//!
//! Symbols have the same numbers in the whole file; only instructions as text are new in every
//! function.
//!
//! A call with a landing pad gets a copy only if no exception leaves the callee. Which functions
//! those are is found here too: `noexcept`, or nothing in them throws.

const std = @import("std");
const opt = @import("opt");
const base = @import("base.sig");
const module = @import("module.sig");
const lower = @import("lower.sig");
const lto_ = @import("lto.sig");
const ubsan = @import("ubsan.sig");
const gen_unwind = @import("gen_unwind.sig");

const ir = opt.ir;
const whole = opt.whole;
const none = base.none;
const Module = module.Module;
const Global = module.Global;
const Lower = lower.Lower;
const Error = module.Error;

pub const Blob = struct { sym: u32, text: []const u8 };

pub const Fn = struct {
    kept: whole.Kept,
    blobs: []const Blob,
    /// The symbols of its calls that an exception may leave; none: a call by address.
    throwing: []const u32,
    /// What the `invoke`s in it mean by their numbers.
    undo: []const gen_unwind.Undo = &.{},
    never: bool = false,
    leaves_out: u3 = 0,
    /// What of an x86 it may use.
    x86: opt.x86_lower.Set = .{},
    state: enum { unknown, busy, quiet, throws } = .unknown,
};

pub const State = struct {
    /// Where functions are kept. When it is full, no more are. Empty: nothing is inlined.
    room: base.Arena = .{ .mem = &.{} },
    fns: base.List(Fn) = .{ .items = &.{} },
    /// Globals that somebody calls and nobody has looked at.
    wanted: base.List(u32) = .{ .items = &.{} },
    /// As `Fn.throwing`, of the function being lowered.
    throwing: base.List(u32) = .{ .items = &.{} },
    /// Every symbol's own number, but for text while a copy with it is made.
    same: []u32 = &.{},
    nsame: usize = 0,
    changed: []const Blob = &.{},
    /// `Module.symOf` and `calleeOf` leave it to `needLeft` to say what is needed.
    later: bool = false,
    /// Without `optimize`: the function being made did not work with copies in it.
    alone: bool = false,

    pub fn init(a: *base.Arena, mem: []align(16) u8, commit: ?base.Commit, globals: u32, syms: u32, calls: u32) Error!State {
        if (mem.len == 0) return .{};
        return .{
            .room = .{ .mem = mem, .commit = commit },
            .fns = try .init(a, globals),
            .wanted = try .init(a, globals),
            .throwing = try .init(a, calls),
            .same = try a.take(u32, syms),
        };
    }
    pub fn isOn(x: *const State) bool {
        return x.same.len != 0;
    }
};

/// Called for every call that an exception may leave without a landing pad.
pub fn throws(l: *Lower, sym: u32) void {
    const x = &l.m.inl;
    if (!x.isOn()) return;
    // A full list means that the function is not kept.
    if (x.throwing.len < x.throwing.items.len) _ = x.throwing.add(sym) catch {
        x.throwing.len = @intCast(x.throwing.items.len);
    };
}

pub fn globalOf(m: *Module, sym: u32) ?*Global {
    if (sym >= m.syms.len) return null;
    const s = m.syms.at(sym);
    if (s.kind == .blob) return null;
    const y = m.u.symbols.find(s.link) orelse return null;
    return m.globals.at(m.links.get(y) orelse return null);
}

/// Whether the function that runs is this one, and may be copied.
pub fn isEligible(m: *Module, g: *const Global) bool {
    if (g.kind != .function or !g.defined or g.alias != null or g.noreturn_) return false;
    switch (g.what) {
        .function => {
            const x = m.u.decl(g.decl);
            if (x.flags.no_inline) return false;
        },
        .invoker => {},
        else => return false,
    }
    return switch (g.binding) {
        .local, .once => true,
        .weak => false,
        // In a shared library another one may come before it.
        .external => m.format != .elf or !m.o.pic or m.o.pie or g.visibility != .default,
    };
}

/// What this file watches or protects its functions with and `g` does not want: such code and other code
/// are not mixed, unless one has to be copied.
pub fn leavesOut(m: *Module, g: *const Global) u3 {
    if (g.decl == none or (g.what != .function and g.what != .coroutine and g.what != .coroutine_end)) return 0;
    var r: u3 = 0;
    if (m.o.tsan or m.o.coverage.any()) {
        const asked = ubsan.asked(m.u, g.decl);
        if (m.o.tsan and asked.no_tsan) r |= 1;
        if (m.o.coverage.any() and asked.no_coverage) r |= 2;
    }
    if (m.protect != null and g.what == .function) if (m.u.linkageOf(g.decl)) |k| if (k.unprotected) {
        r |= 4;
    };
    return r;
}

/// Asks for the callees in `l` that nobody has looked at.
fn want(l: *Lower) Error!void {
    const m = l.m;
    for (l.f.insts[0..l.f.n]) |*i| {
        if (i.op != .call or i.aux == none or i.block == none) continue;
        const g = globalOf(m, i.aux) orelse continue;
        if (g.seen or !isEligible(m, g)) continue;
        // Without optimizing nothing else is copied, and to look at the others takes time.
        if (!m.o.optimize and (g.what != .function or !m.u.decl(g.decl).flags.always_inline)) continue;
        g.seen = true;
        _ = try m.inl.wanted.add(m.indexOf(g));
    }
}

/// The function in `l` calls some that `summarize` has to look at first.
pub fn isMissing(l: *Lower) Error!bool {
    try want(l);
    return l.m.inl.wanted.len != 0;
}

/// Looks at all functions that are asked for, and at those they call.
pub fn summarize(m: *Module) Error!void {
    const x = &m.inl;
    const first = x.fns.len;
    while (x.wanted.len != 0) {
        x.wanted.len -= 1;
        const g = m.globals.at(x.wanted.items[x.wanted.len]);
        if (g.what == .function) {
            const f = m.u.funcOf(g.decl).*;
            if (!f.synthesized and f.role != .constructor and f.role != .destructor) {
                try m.readBody(g.decl);
                // Its frame has to be known before anything of it is made.
                if (m.u.funcOf(g.decl).co != none) continue;
            }
        }
        const now = m.now;
        defer m.now = now;
        m.now = g;
        lower.keepFunction(m, g) catch |e| switch (e) {
            error.Invalid => return error.Invalid,
            // It is called as before.
            error.NoSpace, error.Unsupported => {},
        };
    }
    if (m.o.optimize and m.o.inlining) try shrink(m, first);
}

/// C++ has functions that only call others, which only call others. What such a one costs shows when those
/// it calls are in it, so they are put there, the innermost first. It stays as it was where that makes it
/// larger: the caller decides then, and knows more.
fn shrink(m: *Module, first: u32) Error!void {
    const x = &m.inl;
    const n = x.fns.len - first;
    if (n == 0) return;
    var s: ir.Scratch = .{ .mem = m.mem };
    const seen = s.fill(bool, n, false) catch return;
    const Step = struct { f: u32, at: u32 };
    const stack = s.take(Step, n) catch return;
    for (0..n) |k| {
        if (seen[k]) continue;
        seen[k] = true;
        stack[0] = .{ .f = @intCast(k), .at = 0 };
        var depth: u32 = 1;
        while (depth != 0) {
            const top = &stack[depth - 1];
            const insts = x.fns.at(first + top.f).kept.body.insts;
            const next: ?u32 = while (top.at < insts.len) {
                const i = &insts[top.at];
                top.at += 1;
                if (i.op != .call or i.aux == none or i.block == none) continue;
                const g = globalOf(m, i.aux) orelse continue;
                if (g.kept == none or g.kept < first or seen[g.kept - first]) continue;
                break g.kept - first;
            } else null;
            if (next) |f| {
                seen[f] = true;
                stack[depth] = .{ .f = f, .at = 0 };
                depth += 1;
                continue;
            }
            depth -= 1;
            const mark = s.pos;
            defer s.pos = mark;
            shrinkOne(m, x.fns.at(first + top.f), &s) catch |e| switch (e) {
                error.Invalid => return error.Invalid,
                error.NoSpace, error.Unsupported => {},
            };
        }
    }
}
fn shrinkOne(m: *Module, x: *Fn, s: *ir.Scratch) Error!void {
    const b = x.kept.body;
    if (b.insts.len == 0 or x.kept.wish == .always) return;
    var host: Within = .{ .m = m, .of = x, .gp = x.kept.gp, .sse = x.kept.sse };
    for (b.insts) |*i| {
        if (i.op == .call and i.aux != none and i.block != none and try host.find(i.aux) != null) break;
    } else return;
    const n: u32 = @intCast(b.insts.len);
    const more = 4000;
    var f: ir.Func = try .init(s, .{ .insts = 2 * n + more, .blocks = @intCast(b.blocks.len + more / 4), .extra = @intCast(2 * b.extra.len + more), .slots = @intCast(b.slots.len + more / 4) });
    @memcpy(f.insts[0..n], b.insts);
    @memcpy(f.blocks[0..b.blocks.len], b.blocks);
    @memcpy(f.extra[0..b.extra.len], b.extra);
    @memcpy(f.slots[0..b.slots.len], b.slots);
    f.n = n;
    f.nb = @intCast(b.blocks.len);
    f.ne = @intCast(b.extra.len);
    f.ns = @intCast(b.slots.len);
    f.ptr = .int(m.wordSize());
    f.big = m.u.target.isBig();
    f.strict = m.o.strict_align;
    f.tables = m.knowsTables();
    f.apart = false;
    f.has_call = true;
    f.cheap_div = m.arch.isBpf();
    try whole.run(&f, s, x.kept.id, .{ .small = m.o.small, .growth = more / 2 }, &host);
    if (f.n == n) return;
    if (m.o.builtins and !m.arch.isWasm()) f.copiers = try m.copiers();
    if (!try opt.compact.run(&f, s)) return;
    const small = try opt.compact.body(&f, s);
    if (small.insts.len > whole.max_insts) return;
    try opt.optimize(&f, s, .{ .tables = f.tables });
    const cost = whole.cost(&f);
    if (cost > x.kept.cost) return;
    const room = &m.inl.room;
    const mark = room.pos;
    errdefer room.pos = mark;
    x.kept.body = .{
        .insts = try copy(&m.inl, ir.Inst, small.insts),
        .blocks = try copy(&m.inl, ir.Block, small.blocks),
        .extra = try copy(&m.inl, u32, small.extra),
        .slots = try copy(&m.inl, ir.Slot, small.slots),
    };
    x.kept.cost = cost;
    x.kept.gp = host.gp;
    x.kept.sse = host.sse;
    x.never = whole.neverReturns(&f);
}

/// For `shrinkOne`: the functions of this file without text of their own.
const Within = struct {
    m: *Module,
    of: *const Fn,
    gp: u32,
    sse: u32,

    pub fn find(h: *Within, sym: u32) ir.Error!?*const whole.Kept {
        const m = h.m;
        const g = globalOf(m, sym) orelse return null;
        if (!g.defined or g.kept == none) return null;
        const x = m.inl.fns.at(g.kept);
        if (x.kept.body.insts.len == 0 or x.blobs.len != 0 or x.leaves_out != h.of.leaves_out) return null;
        return if (h.of.x86.lacks(x.x86) != null) null else &x.kept;
    }
    pub fn isQuiet(h: *Within, sym: u32) bool {
        return isSilent(h.m, sym, 0);
    }
    pub fn symbols(h: *Within, _: *const whole.Kept) ir.Error![]const u32 {
        return numbersOfAll(h.m);
    }
    pub fn took(h: *Within, k: *const whole.Kept) void {
        h.gp |= k.gp;
        h.sse |= k.sse;
    }
};

/// Keeps the function in `l`, which is as it was built, if a caller may want it.
pub fn keep(l: *Lower, s: *ir.Scratch) Error!void {
    const m = l.m;
    const x = &m.inl;
    const f = l.f;
    const g = m.globals.at(m.indexOf(l.g));
    // What an exception does in it depends on where it is.
    if (l.foreign != null or (l.guards != 0 and !canMove(l)) or l.strict or l.dynamic or l.va.on or l.volatile_locals) return;
    if (x.throwing.len == x.throwing.items.len) return;
    var wish: whole.Wish = .plain;
    if (g.what == .function) {
        const d = m.u.decl(g.decl).flags;
        if (d.always_inline) wish = .always else if (d.@"inline" or d.constexpr) wish = .hinted;
    }
    if (f.n > @as(u32, if (wish == .always) whole.max_always else whole.max_insts)) return;
    const mark = x.room.pos;
    errdefer x.room.pos = mark;
    const undo = try x.room.take(gen_unwind.Undo, if (l.guards != 0) m.actions.len else 0);
    for (undo, 0..) |*y, k| {
        const from = m.actions.at(@intCast(k));
        y.* = .{ .all = from.n, .cleanup = from.cleanup };
    }
    var blobs: u32 = 0;
    for (f.insts[0..f.n]) |*i| {
        if (i.op == .frame) return;
        if (i.op == .call and i.aux != none and m.syms.at(i.aux).kind == .blob) {
            if (!whole.isMovable(m.syms.at(i.aux).text)) return;
            blobs += 1;
        }
    }
    // Those it calls may come along with it.
    try want(l);
    // Copies of something small are cheap, and the caller has room for more of them.
    const mark2 = s.pos;
    const small = if (wish != .always and try opt.compact.run(f, s)) try opt.compact.body(f, s) else opt.inliner.body(f);
    const list = try x.room.take(Blob, blobs);
    var n: usize = 0;
    for (small.insts) |*i| if (i.op == .call and i.aux != none and m.syms.at(i.aux).kind == .blob) {
        list[n] = .{ .sym = i.aux, .text = try copy(x, u8, m.syms.at(i.aux).text) };
        n += 1;
    };
    var r: Fn = .{
        .kept = .{
            .body = .{
                .insts = try copy(x, ir.Inst, small.insts),
                .blocks = try copy(x, ir.Block, small.blocks),
                .extra = try copy(x, u32, small.extra),
                .slots = try copy(x, ir.Slot, small.slots),
            },
            .cost = 0,
            .id = m.indexOf(g),
            .wish = wish,
            .gp = l.touched_gp,
            .sse = l.touched_sse,
        },
        .blobs = list[0..n],
        .undo = undo,
        .leaves_out = leavesOut(m, g),
        .x86 = m.x86,
        .throwing = try copy(x, u32, x.throwing.slice()),
    };
    s.pos = mark2;
    if (wish != .always) {
        try opt.optimize(f, s, .{ .tables = f.tables });
        r.kept.cost = whole.cost(f);
        r.never = whole.neverReturns(f);
        if (r.kept.cost > whole.max_cost) {
            // Too much to copy; it may still be known not to throw.
            x.room.pos = mark;
            r.kept.body = .{ .insts = &.{}, .blocks = &.{}, .extra = &.{}, .slots = &.{} };
            r.blobs = &.{};
            r.undo = &.{};
            r.throwing = try copy(x, u32, x.throwing.slice());
        }
    }
    g.kept = try x.fns.add(r);
}
/// Its landing pads may be in another function: no handler asks for a type by this function's numbers.
fn canMove(l: *const Lower) bool {
    if (!gen_unwind.mayMove(l)) return false;
    for (l.m.filters.slice()) |x| if (x.link.len != 0) return false;
    return true;
}
fn copy(x: *State, comptime T: type, from: []const T) Error![]const T {
    const to = try x.room.take(T, from.len);
    @memcpy(to, from);
    return to;
}

/// Puts copies in place of the calls in `l` that are worth it.
pub fn run(l: *Lower, s: *ir.Scratch) Error!void {
    var host: Host = .{ .l = l, .leaves_out = leavesOut(l.m, l.g) };
    return whole.run(l.f, s, l.m.indexOf(l.g), .{ .small = l.m.o.small, .growth = 2000 }, &host);
}

const Host = struct {
    l: *Lower,
    leaves_out: u3,

    pub fn find(h: *Host, sym: u32) ir.Error!?*const whole.Kept {
        const m = h.l.m;
        const g = globalOf(m, sym) orelse return h.outside(sym, null);
        if (!g.defined) return h.outside(sym, g);
        if (g.kept == none) return null;
        const x = m.inl.fns.at(g.kept);
        const k = &x.kept;
        if (k.wish != .always and (!m.o.optimize or !m.o.inlining or x.leaves_out != h.leaves_out)) return null;
        // One that needs more of the processor than its caller has is called.
        if (m.x86.lacks(x.x86) != null) return null;
        return if (k.body.insts.len == 0) null else k;
    }
    pub fn isEnd(h: *Host, sym: u32) bool {
        const g = globalOf(h.l.m, sym) orelse return false;
        return g.kept != none and h.l.m.inl.fns.at(g.kept).never;
    }
    fn outside(h: *Host, sym: u32, g: ?*const Global) ?*const whole.Kept {
        const m = h.l.m;
        const k = lto_.find(m, sym, g) orelse return null;
        if (m.x86.lacks(m.x86_all) != null) return null;
        return if (k.wish != .always and (!m.o.optimize or !m.o.inlining or h.leaves_out != 0)) null else k;
    }
    pub fn isQuiet(h: *Host, sym: u32) bool {
        return isSilent(h.l.m, sym, 0);
    }
    pub fn symbols(h: *Host, k: *const whole.Kept) ir.Error![]const u32 {
        const m = h.l.m;
        const x = &m.inl;
        if (lto_.isForeign(m, k)) return lto_.numbers(m, k) catch |e| switch (e) {
            error.Invalid => error.Unsupported,
            else => |y| y,
        };
        _ = numbersOfAll(m);
        const known = m.syms.len;
        const list = m.inl.fns.at(m.globals.at(k.id).kept).blobs;
        x.changed = list;
        for (list) |y| x.same[y.sym] = m.blob(y.text) catch return error.NoSpace;
        return x.same[0..known];
    }
    /// The copy of `k` is what begins at `first`.
    pub fn moved(h: *Host, k: *const whole.Kept, first: u32) ir.Error!void {
        const m = h.l.m;
        if (lto_.isForeign(m, k)) return;
        const undo = m.inl.fns.at(m.globals.at(k.id).kept).undo;
        if (undo.len == 0) return;
        for (h.l.f.insts[first..h.l.f.n]) |*i| if (i.op == .invoke and i.block != none) {
            i.aux = gen_unwind.sameAction(h.l, undo[i.aux]) catch return error.NoSpace;
            h.l.guards += 1;
        };
    }
    pub fn took(h: *Host, k: *const whole.Kept) void {
        h.l.touched_gp |= k.gp;
        h.l.touched_sse |= k.sse;
        // It is not made for a debugger's sake: the code is the same with debug information and without.
    }
};

/// Every symbol's own number.
pub fn numbersOfAll(m: *Module) []const u32 {
    const x = &m.inl;
    for (x.changed) |y| x.same[y.sym] = y.sym;
    x.changed = &.{};
    const known = m.syms.len;
    for (x.nsame..@max(x.nsame, known)) |i| x.same[i] = @intCast(i);
    x.nsame = @max(x.nsame, known);
    return x.same[0..known];
}

/// No exception leaves the function `sym`.
fn isSilent(m: *Module, sym: u32, depth: u32) bool {
    if (sym == none or depth > 64) return false;
    const g = globalOf(m, sym) orelse return false;
    if (g.kept == none) return false;
    const x = m.inl.fns.at(g.kept);
    switch (x.state) {
        .quiet => return true,
        // One that calls itself by a detour: nobody knows yet.
        .throws, .busy => return false,
        .unknown => {},
    }
    x.state = .busy;
    for (x.throwing) |y| if (y != sym and !isSilent(m, y, depth + 1)) {
        x.state = .throws;
        return false;
    };
    x.state = .quiet;
    return true;
}

/// What the finished function in `l` names has to be made.
pub fn needLeft(l: *Lower) Error!void {
    const m = l.m;
    const f = l.f;
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != ir.none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            if ((i.op != .call and i.op != .sym) or i.aux == ir.none) continue;
            if (globalOf(m, i.aux)) |g| try m.need(g);
        }
    }
}
