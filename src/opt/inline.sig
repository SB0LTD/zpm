//! Puts the body of a called function in place of the call.
//!
//! Works on a caller as the front end built it, before any pass: its values cross blocks only
//! through stack slots, so nothing has to be repaired; mem2reg then sees caller and
//! callee as one. The callee may be simplified already (compact.sig) and have phis. Arguments meet parameters, and results meet the call's, by the place the
//! calling convention gives them.

const std = @import("std");
const ir = @import("ir.sig");
const Func = ir.Func;
const Inst = ir.Inst;
const Error = ir.Error;
const Ty = ir.Ty;
const V = ir.V;
const B = ir.B;
const none = ir.none;

/// A function to take copies of. Its memory is the front end's.
pub const Body = struct {
    insts: []const Inst,
    blocks: []const ir.Block,
    extra: []const u32,
    slots: []const ir.Slot,
    /// The front end's name for the function. Without it the copy has the place of the call.
    func: u32 = none,
    places: []const ir.Place = &.{},
    scopes: []const ir.Scope = &.{},
};

pub fn body(f: *const Func) Body {
    return .{
        .insts = f.insts[0..f.n],
        .blocks = f.blocks[0..f.nb],
        .extra = f.extra[0..f.ne],
        .slots = f.slots[0..f.ns],
        .places = f.places[0..f.np],
        .scopes = f.scopes[0..f.nsc],
    };
}

/// Integers and bits pass between different types of the same place; anything else does not.
fn fits(from: Ty, to: Ty) bool {
    if (from == to) return true;
    return from.isInt() and to.isInt();
}
fn convert(i: *Inst, x: V, from: Ty, to: Ty) void {
    i.ty = to;
    i.a = x;
    i.from = from;
    i.op = if (from == to) .copy else if (from.size() < to.size()) .zext else .trunc;
    if (from == to) i.from = .void;
}

fn argument(f: *const Func, call: V, loc: u32) ?V {
    const ar = f.args(call);
    var k: usize = 0;
    while (k < ar.len) : (k += 2) if (ar[k + 1] == loc) return ar[k];
    return null;
}

const most = ir.Call.max_results;
/// The call, and the instructions that name its other results.
fn resultsOf(f: *const Func, call: V) [most]V {
    var out: [most]V = @splat(none);
    out[0] = call;
    var v = f.insts[call].next;
    while (v != none and f.insts[v].op == .callres) : (v = f.insts[v].next) out[1 + @as(usize, @intCast(f.insts[v].imm))] = v;
    return out;
}

/// The predecessor `from` of `b`, if `b` has phis, is `to` now.
fn renamed(f: *Func, b: B, from: B, to: B) void {
    const first = f.blocks[b].first;
    if (first == none or f.insts[first].op != .phi) return;
    for (f.preds(b)) |*p| if (p.* == from) {
        p.* = to;
    };
}

/// Whether a copy leaves the passes the memory they need.
pub fn hasRoom(f: *const Func, g: Body) bool {
    return f.n + g.insts.len <= f.insts.len / 4 * 3 and f.nb + g.blocks.len <= f.blocks.len / 4 * 3 and
        f.ne + g.extra.len <= f.extra.len / 4 * 3 and f.ns + g.slots.len <= f.slots.len / 4 * 3;
}

/// Whether `expand` can do it. Nothing is changed.
pub fn possible(f: *const Func, call: V, g: Body) bool {
    const c = f.call(call);
    if (c.noreturn_ != 0) return false;
    const results = resultsOf(f, call);
    for (g.insts) |*i| switch (i.op) {
        .param => {
            const x = argument(f, call, i.aux) orelse return false;
            if (!fits(f.typeOf(x), i.ty)) return false;
        },
        .ret => {
            if (i.imm != 0) return false;
            const n = g.extra[i.aux];
            for (results, 0..) |x0, r| {
                const loc = c.place(r);
                if (loc == none or x0 == none) continue;
                const want = f.insts[x0].ty;
                for (0..n) |k| {
                    if (g.extra[i.aux + 2 + 2 * k] != loc) continue;
                    const x = &g.insts[g.extra[i.aux + 1 + 2 * k]];
                    const ty: Ty = if (x.op == .icmp or x.op == .fcmp) .i8 else x.ty;
                    if (!fits(ty, want)) return false;
                    break;
                } else return false;
            }
        },
        // It asks about its own call.
        .frame => return false,
        else => {},
    };
    return true;
}

/// Copies the places of `g`, called at `loc`, and says what to add to its numbers for them.
/// null: everything is at the call.
fn copyPlaces(f: *Func, g: Body, loc: u32) ?u32 {
    if (g.func == none or loc == 0 or loc > f.np) return null;
    if (f.places.len - f.np < g.places.len or f.scopes.len - f.nsc < g.scopes.len + 1) return null;
    const first = f.np;
    const scope = f.newScope(.{ .parent = f.places[loc - 1].scope, .loc = loc, .func = g.func }) orelse return null;
    for (g.scopes) |x| _ = f.newScope(.{ .parent = x.parent + scope, .loc = x.loc + first, .func = x.func });
    for (g.places) |x| _ = f.newPlace(.{ .line = x.line, .column = x.column, .scope = x.scope + scope });
    return first;
}

/// Replaces `call` by a copy of `g`, which must be `possible`. `symbols` gives this
/// function's number for each of g's. The new instructions are the last ones of `f`.
pub fn expand(f: *Func, call: V, g: Body, symbols: []const u32) Error!void {
    if (f.insts.len - f.n < g.insts.len + 16 or f.blocks.len - f.nb < g.blocks.len + 1 or
        f.extra.len - f.ne < g.extra.len or f.slots.len - f.ns < g.slots.len + 2) return error.NoSpace;
    const vs = f.n;
    const bs = f.nb;
    const es = f.ne;
    const ss = f.ns;
    const b = f.insts[call].block;
    const loc = f.insts[call].loc;
    const places = copyPlaces(f, g, loc);
    f.n += @intCast(g.insts.len);
    f.nb += @intCast(g.blocks.len);
    f.ne += @intCast(g.extra.len);
    f.ns += @intCast(g.slots.len);
    @memcpy(f.insts[vs..][0..g.insts.len], g.insts);
    @memcpy(f.blocks[bs..][0..g.blocks.len], g.blocks);
    @memcpy(f.extra[es..][0..g.extra.len], g.extra);
    @memcpy(f.slots[ss..][0..g.slots.len], g.slots);
    for (f.blocks[bs..][0..g.blocks.len]) |*x| {
        if (x.npreds != 0) x.preds += es;
        if (x.first != none) x.first += vs;
        if (x.last != none) x.last += vs;
        for (&x.succ) |*q| if (q.* != none) {
            q.* += bs;
        };
    }

    // What follows the call goes to a block of its own.
    const rest = try f.newBlock();
    f.blocks[rest].succ = f.blocks[b].succ;
    f.blocks[rest].hint = f.blocks[b].hint;
    // The phis of a copy made before know that block by its number.
    const last = f.blocks[b].last;
    if (last != none and f.insts[last].op == .table) {
        const at = f.insts[last].aux;
        for (f.extra[at + 2 ..][0..f.extra[at]]) |t| renamed(f, t, b, rest);
    } else for (f.blocks[b].succ) |t| {
        if (t != none) renamed(f, t, b, rest);
    }
    const results = resultsOf(f, call);
    {
        const first = f.insts[call].next;
        f.blocks[rest].first = first;
        f.blocks[rest].last = f.blocks[b].last;
        f.insts[first].prev = none;
        f.insts[call].next = none;
        f.blocks[b].last = call;
        var v = first;
        while (v != none) : (v = f.insts[v].next) f.insts[v].block = rest;
    }

    // The results travel through slots, like everything between blocks.
    const c = f.call(call).*;
    var out: [most]u32 = @splat(none);
    var want: [most]Ty = @splat(.void);
    for (&out, &want, results, 0..) |*o, *ty, x, r| {
        if (x == none or c.place(r) == none) continue;
        ty.* = f.insts[x].ty;
        o.* = try f.newSlot(ty.size(), @intCast(@ctz(ty.size())));
    }

    for (vs..vs + g.insts.len) |n| {
        const v: V = @intCast(n);
        const i = &f.insts[v];
        inline for (.{ "a", "b", "c", "prev", "next" }) |name| if (@field(i, name) != none) {
            @field(i, name) += vs;
        };
        if (i.block != none) i.block += bs;
        i.loc = if (i.loc == 0) loc else if (places) |first| i.loc + first else loc;
        switch (i.op) {
            .slot => i.aux += ss,
            .phi => {
                i.aux += es;
                const block = &g.blocks[g.insts[n - vs].block];
                for (f.extra[i.aux..][0..block.npreds]) |*q| q.* += vs;
                // Once for each block that has any.
                if (g.insts[n - vs].prev == none) for (f.extra[es + block.preds ..][0..block.npreds]) |*q| {
                    q.* += bs;
                };
            },
            .table => {
                i.aux += es;
                for (f.extra[i.aux + 2 ..][0..f.extra[i.aux]]) |*q| q.* += bs;
            },
            .sym => i.aux = symbols[i.aux],
            .call => {
                if (i.aux != none) i.aux = symbols[i.aux];
                i.info += es;
                const ar = f.args(v);
                var k: usize = 0;
                while (k < ar.len) : (k += 2) ar[k] += vs;
            },
            .param => {
                const x = argument(f, call, i.aux).?;
                i.aux = none;
                convert(i, x, f.typeOf(x), i.ty);
            },
            .ret => {
                const at = i.aux + es;
                const pairs = f.extra[at];
                for (0..most) |r| {
                    if (out[r] == none) continue;
                    for (0..pairs) |k| {
                        if (f.extra[at + 2 + 2 * k] != c.place(r)) continue;
                        const g_value = f.extra[at + 1 + 2 * k];
                        // Its own type is decided by the original: the copy may not be renumbered yet.
                        const o = &g.insts[g_value];
                        const from: Ty = if (o.op == .icmp or o.op == .fcmp) .i8 else o.ty;
                        var x: V = g_value + vs;
                        if (from != want[r]) {
                            var cv: Inst = .{};
                            convert(&cv, x, from, want[r]);
                            x = try f.before(v, cv);
                        }
                        const p = try f.before(v, .{ .op = .slot, .ty = f.ptr, .aux = out[r] });
                        _ = try f.before(v, .{ .op = .store, .ty = want[r], .a = p, .c = x });
                        break;
                    }
                }
                const j = &f.insts[v];
                j.op = .br;
                j.aux = none;
                f.blocks[j.block].succ = .{ rest, none };
            },
            else => {},
        }
    }

    // The call and its other results become loads.
    f.unlink(call);
    for (0..most) |back| {
        const r = most - 1 - back;
        const v = results[r];
        if (v == none) continue;
        if (r != 0) f.unlink(v);
        if (out[r] == none) {
            f.insts[v].op = .nop;
            continue;
        }
        f.insts[v] = .{ .op = .load, .ty = want[r], .loc = loc };
        f.linkFirst(rest, v);
        const p = try f.before(v, .{ .op = .slot, .ty = f.ptr, .aux = out[r] });
        f.insts[v].a = p;
    }
    _ = try f.append(b, .{ .op = .br, .loc = loc });
    f.blocks[b].succ = .{ bs, none };
    f.blocks[b].hint = 0;
}
