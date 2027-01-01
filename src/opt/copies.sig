//! `memcpy`, `memmove` and `memset` whose size is only known now, after copies of functions and
//! constants have met: a few loads and stores do what the call would.
//!
//! The front end says which symbols these functions are (`Func.copiers`). All is loaded before
//! anything is stored, so the two places may overlap.

const std = @import("std");
const ir = @import("ir.sig");
const Func = ir.Func;
const Inst = ir.Inst;
const Error = ir.Error;
const Ty = ir.Ty;
const V = ir.V;
const none = ir.none;

/// Loads, and as many stores, that one call may become.
const most = 4;

pub fn run(f: *Func) Error!bool {
    if (!f.copiers.any() or f.threads != null) return false;
    var changed = false;
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) {
            const next = f.insts[v].next;
            if (f.insts[v].op == .call and try inPlace(f, v)) changed = true;
            v = next;
        }
    }
    return changed;
}

fn inPlace(f: *Func, v: V) Error!bool {
    const sym = f.insts[v].aux;
    if (sym == none) return false;
    const fills = has(&f.copiers.fill, sym);
    if (!fills and !has(&f.copiers.copy, sym)) return false;
    const ar = f.args(v);
    if (ar.len != 6 or f.guarded(f.insts[v].block) == v) return false;
    const to = ar[0];
    const from = ar[2];
    const n = f.constOf(ar[4]) orelse return false;
    const word: i64 = f.ptr.size();
    if (n < 0 or n > most * word or (f.strict and n > 1)) return false;
    if (f.typeOf(to) != f.ptr or (!fills and f.typeOf(from) != f.ptr)) return false;
    const byte: u64 = if (fills) @as(u8, @truncate(@as(u64, @bitCast(f.constOf(from) orelse return false)))) else 0;
    const result = f.insts[v].ty;
    if (result != .void and result != f.ptr) return false;
    const after = f.insts[v].next;
    if (after != none and f.insts[after].op == .callres) return false;

    // The last piece may lie over the one before it.
    var at: [most]i64 = undefined;
    var k: usize = 0;
    const w: i64 = if (n >= word) word else if (n == 0) 1 else @as(i64, 1) << std.math.log2_int(u64, @intCast(n));
    var off: i64 = 0;
    while (off < n) : (off += w) {
        at[k] = @min(off, n - w);
        k += 1;
    }
    const ty: Ty = .int(@intCast(w));
    var x: [most]V = undefined;
    if (fills) {
        const c = try f.before(v, .{ .op = .iconst, .ty = ty, .imm = ir.signExtend(@bitCast(byte *% 0x0101_0101_0101_0101), ty.bits()) });
        @memset(&x, c);
    } else for (at[0..k], x[0..k]) |o, *y| {
        y.* = try f.before(v, .{ .op = .load, .ty = ty, .a = from, .imm = o });
    }
    for (at[0..k], x[0..k]) |o, y| _ = try f.before(v, .{ .op = .store, .ty = ty, .a = to, .c = y, .imm = o });
    const i = &f.insts[v];
    if (result == .void) {
        f.remove(v);
    } else {
        i.op = .copy;
        i.a = to;
        i.aux = none;
        i.info = 0;
    }
    return true;
}

fn has(list: []const u32, sym: u32) bool {
    return std.mem.findScalar(u32, list, sym) != null;
}
