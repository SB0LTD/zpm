//! The tree into bytecode for a stack machine, a function at a time.
const std = @import("std");
const val = @import("value.sig");
const heap = @import("heap.sig");
const parser = @import("parser.sig");
const strings = @import("strings.sig");
const lex = @import("lexer.sig");
const Vm = @import("vm.sig").Vm;
const Value = val.Value;
const String = val.String;
const Code = val.Code;
const Parser = parser.Parser;
const NONE = parser.NONE;
const T = lex.T;
const Error = parser.Error;

/// The number is what an instruction adds to the stack; `x`: the compiler says.
const x: i8 = 100;
pub const Op = enum(u8) {
    undef, nil, yes, no, hole, int, konst, this, callee, home, new_target, arguments, rest, import_meta,
    loc, put_loc, set_loc, loc_check, put_loc_check, uninit,
    box, put_box, set_box, box_check, put_box_check, new_box, wrap_box, copy_box, module_box,
    up, put_up, set_up, up_check, put_up_check, set_up_check,
    global, global_typeof, put_global, init_lexical, declare_var, declare_lexical, declare_func, delete_global,
    member, member2, put_member, index, index2, put_index, to_key, super_get, super_put, delete_member, delete_index,
    private_name, private_get, private_put, private_in,
    define, define_key, define_method, define_method_key, set_proto, copy_props, object, omit,
    array, push, push_hole, push_spread, regexp, template_object, closure, class_make, field, static_field, default_ctor,
    call, call_method, apply, new, new_apply, super_new, super_apply, bind_this, eval,
    ret, or_this, throw, jmp, jt, jf, jt_keep, jf_keep, jnn_keep, opt, jundef,
    for_in, for_in_next, iter, iter_async, iter_next, iter_take, iter_rest, iter_finish, iter_close, iter_close_under, async_next, async_result, async_close,
    @"try", gosub, ret_sub, start, yield, await, delegate,
    dup, dup2, drop, swap, rot, rot4, nip, nip2, cat, to_numeric, need_object,
    add, sub, mul, div, mod, pow, shl, shr, ushr, band, bor, bxor, lt, gt, le, ge, eq, ne, seq, sne, in, instanceof,
    neg, plus, not, tilde, typeof, inc, dec, inc_loc, const_error, lt_jf, import_call, with_get, with_put,

    fn effect(o: Op) i8 {
        return switch (o) {
            .undef, .nil, .yes, .no, .hole, .int, .konst, .this, .callee, .home, .new_target, .arguments, .rest, .import_meta => 1,
            .loc, .loc_check, .box, .box_check, .up, .up_check, .global, .global_typeof, .private_name, .object, .regexp, .template_object, .closure, .dup, .delete_global => 1,
            .put_loc, .put_loc_check, .put_box, .put_box_check, .put_up, .put_up_check, .init_lexical, .declare_func, .drop, .nip, .push, .define, .define_method, .set_proto, .copy_props, .push_spread, .throw, .ret, .const_error => -1,
            .set_loc, .uninit, .set_box, .new_box, .wrap_box, .copy_box, .module_box, .set_up, .set_up_check, .put_global, .declare_var, .declare_lexical, .member, .to_key, .delete_member, .push_hole, .class_make, .default_ctor, .bind_this, .or_this => 0,
            .member2, .dup2 => 1 + @as(i8, @intFromBool(o == .dup2)),
            .put_member, .index, .delete_index, .private_get, .private_in, .super_new => -1,
            .index2 => 0,
            .put_index, .private_put, .define_key, .define_method_key, .field, .static_field => -2,
            .super_get => -2,
            .super_put => -3,
            .nip2 => -2,
            .jmp, .swap, .rot, .rot4, .to_numeric, .need_object, .neg, .plus, .not, .tilde, .typeof, .inc, .dec, .inc_loc, .await, .yield, .start, .import_call, .delegate => 0,
            .jt, .jf => -1,
            .lt_jf => -2,
            .jt_keep, .jf_keep, .jnn_keep => -1, // when it goes on
            .opt, .jundef => 0,
            .for_in => 0,
            .for_in_next, .iter_next, .iter_take, .iter_rest, .async_next => 1,
            .iter, .iter_async => 2,
            .iter_finish, .iter_close, .iter_close_under => -3,
            .async_result => 0,
            .async_close => 1,
            .@"try" => 1,
            .gosub => 0,
            .ret_sub => -1,
            .add, .sub, .mul, .div, .mod, .pow, .shl, .shr, .ushr, .band, .bor, .bxor, .lt, .gt, .le, .ge, .eq, .ne, .seq, .sne, .in, .instanceof => -1,
            .omit, .array, .call, .call_method, .apply, .new, .new_apply, .super_apply, .cat, .eval, .with_get, .with_put => x,
        };
    }
};

const Label = struct { at: u32 = NONE, first: u32 = NONE, depth: u32 = 0 };
const Patch = struct { pos: u32, next: u32 };

const Ctl = struct {
    kind: enum { loop, breakable, @"try", finally, in_finally, iter, async_iter, for_in },
    label: Value = Value.undef,
    brk: ?*Label = null,
    cont: ?*Label = null,
    /// finally: where its code is.
    sub: ?*Label = null,
};

pub const Compiler = struct {
    vm: *Vm,
    p: *Parser,
    kind: parser.Kind,
    source: *val.Source,
    a: *heap.Arena,
    // the function under way
    fi: u32 = 0,
    code: heap.List(u8) = .{},
    consts: heap.List(Value) = .{},
    lines: heap.List(u32) = .{},
    patches: heap.List(Patch) = .{},
    ctl: heap.List(Ctl) = .{},
    depth: u32 = 0,
    max: u32 = 0,
    dead: bool = false,
    /// The statement's label, for the loop that follows.
    label: Value = Value.undef,
    completion: u32 = NONE,
    n_slots: u32 = 0,
    codes: []?*Code = &.{},
    /// Terms that wait for the ones before them.
    row: heap.List(u32) = .{},
    /// Slots of a loop's variables that closures hold.
    const C = @This();

    pub fn program(c: *C) Error!*Code {
        const p = c.p;
        c.codes = try c.a.alloc(?*Code, p.funcs.n + p.nodes.n / 8 + 16);
        @memset(c.codes, null);
        const main = try c.codeOf(0);
        var i: u32 = 0;
        while (i < p.funcs.n) : (i += 1) try c.function(i);
        return main;
    }
    fn codeOf(c: *C, f: u32) Error!*Code {
        if (c.codes[f]) |k| return k;
        const k: *Code = @ptrCast(@alignCast(try c.vm.alloc(.code, @sizeOf(Code))));
        k.source = c.source;
        k.name = Value.undef;
        c.codes[f] = k;
        return k;
    }

    // ── Output ──────────────────────────────────────────────────────────────

    fn byte(c: *C, b: u8) Error!void {
        _ = try c.code.add(c.a, b);
    }
    fn word(c: *C, v: u32) Error!void {
        const b: [4]u8 = @bitCast(v);
        for (b) |o| try c.byte(o);
    }
    fn change(c: *C, d: i32) void {
        const n = @as(i32, @intCast(c.depth)) + d;
        std.debug.assert(n >= 0 or c.dead);
        c.depth = @intCast(@max(0, n));
        c.max = @max(c.max, c.depth);
    }
    fn op(c: *C, o: Op) Error!void {
        try c.byte(@intFromEnum(o));
        const e = o.effect();
        if (e != x) c.change(e);
        if (o == .ret or o == .throw or o == .ret_sub) c.dead = true;
    }
    fn op1(c: *C, o: Op, v: u32) Error!void {
        try c.op(o);
        try c.word(v);
    }
    /// With the change to the stack said here.
    fn opn(c: *C, o: Op, v: u32, d: i32) Error!void {
        try c.byte(@intFromEnum(o));
        try c.word(v);
        c.change(d);
    }
    fn konst(c: *C, v: Value) Error!u32 {
        const s = c.consts.slice();
        const from = if (s.len > 64) s.len - 64 else 0;
        for (s[from..], from..) |k, i| if (k.eql(v)) return @intCast(i);
        return c.consts.add(c.a, v);
    }
    /// A name with room behind it for what a lookup remembers.
    fn globalRef(c: *C, name: Value) Error!u32 {
        const s = c.consts.slice();
        if (s.len > 1) {
            const from = if (s.len > 400) s.len - 400 else 0;
            for (from..s.len - 1) |i| if (s[i].eql(name) and s[i + 1].isHole()) return @intCast(i);
        }
        const i = try c.consts.add(c.a, name);
        _ = try c.consts.add(c.a, Value.hole);
        return i;
    }
    fn at(c: *C, pos: u32, len: u32) Error!void {
        const n = c.lines.n;
        if (n >= 3 and c.lines.items[n - 3] == c.code.n) c.lines.n -= 3;
        _ = try c.lines.add(c.a, c.code.n);
        _ = try c.lines.add(c.a, pos);
        _ = try c.lines.add(c.a, len);
    }
    /// The text of node i, for a message.
    fn here(c: *C, i: u32, subject: u32) Error!void {
        const n = c.p.node(i);
        const s = if (subject == NONE) n else c.p.node(subject);
        try c.at(s.pos, if (s.end > s.pos) s.end - s.pos else 0);
    }

    fn jump(c: *C, o: Op, l: *Label) Error!void {
        try c.op(o);
        const taken: u32 = switch (o) {
            .jt_keep, .jf_keep, .jnn_keep => c.depth + 1,
            else => c.depth,
        };
        try c.target(l, taken);
        if (o == .jmp) c.dead = true;
    }
    fn target(c: *C, l: *Label, depth: u32) Error!void {
        if (!c.dead or l.first == NONE) l.depth = depth;
        l.first = try c.patches.add(c.a, .{ .pos = c.code.n, .next = l.first });
        try c.word(l.at);
    }
    fn bind(c: *C, l: *Label) void {
        l.at = c.code.n;
        if (c.dead and l.first != NONE) c.depth = l.depth;
        c.dead = false;
        l.depth = c.depth;
        // (a line belongs to one place only)
    }
    fn patchAll(c: *C, l: *const Label) void {
        var i = l.first;
        while (i != NONE) {
            const q = c.patches.items[i];
            const b: [4]u8 = @bitCast(l.at);
            @memcpy(c.code.items[q.pos..][0..4], &b);
            i = q.next;
        }
    }

    // ── Functions ───────────────────────────────────────────────────────────

    fn function(c: *C, fi: u32) Error!void {
        const p = c.p;
        c.fi = fi;
        c.code = .{};
        c.consts = .{};
        c.lines = .{};
        c.patches = .{};
        c.ctl = .{};
        c.depth = 0;
        c.max = 0;
        c.dead = false;
        c.completion = NONE;
        const f = p.funcs.items[fi];
        c.n_slots = f.n_params;
        if (fi == 0 and c.kind == .eval) {
            c.completion = c.n_slots;
            c.n_slots += 1;
        }
        const k = try c.codeOf(fi);
        if (f.default_ctor) {
            try c.op(.undef);
            try c.op(.default_ctor);
            try c.op(.ret);
        } else {
            if (f.name_scope != NONE) {
                const v = p.scopes.items[f.name_scope].first;
                try c.slot(v);
                if (p.vars.items[v].captured) try c.newBox(v, false);
                try c.op(.callee);
                try c.store(v, true);
            }
            // Parameters
            const list = p.list(f.params, f.n_params);
            for (list, 0..) |n, i| {
                const q = p.node(n);
                const id = if (q.k == .ident) q else if (q.k == .pat_default and p.node(q.a).k == .ident) p.node(q.a) else continue;
                const v = &p.vars.items[id.a];
                // (of two with one name the last counts)
                if (v.of == i and v.kind == .param) v.slot = @intCast(i);
            }
            try c.specials(f.scope);
            try c.enterScope(f.scope, true);
            for (list, 0..) |n, i| {
                const q = p.node(n);
                if (q.k == .ident and p.vars.items[q.a].slot == i) continue;
                if (q.k == .pat_rest) {
                    try c.op1(.rest, @intCast(i));
                    try c.assignTo(q.a, true);
                    continue;
                }
                const boxed = q.k == .pat_default and p.node(q.a).k == .ident and p.vars.items[p.node(q.a).a].slot == i and p.vars.items[p.node(q.a).a].captured;
                try c.op1(if (boxed) .box else .loc, @intCast(i));
                try c.assignTo(n, true);
            }
            try c.functions(f.scope);
            if (f.flags.generator) try c.op(.start);
            if (f.expr != NONE) {
                try c.expr(f.expr);
                try c.op(.ret);
            } else {
                for (p.list(f.body, f.n_body)) |s| try c.statement(s);
                if (c.completion != NONE) try c.op1(.loc, c.completion) else try c.op(.undef);
                try c.give();
            }
        }
        // Into its cell.
        const vm = c.vm;
        const code = try vm.alloc(.raw, 8 + @as(usize, c.code.n));
        k.bytes = @as([*]u8, @ptrCast(code)) + 8;
        @memcpy(k.bytes[0..c.code.n], c.code.slice());
        k.len = c.code.n;
        if (c.consts.n > 0) {
            const cell = try vm.alloc(.values, 8 + 8 * @as(usize, c.consts.n));
            cell.n = c.consts.n;
            k.consts = @ptrFromInt(@intFromPtr(cell) + 8);
            @memcpy(k.consts.?[0..c.consts.n], c.consts.slice());
        }
        k.n_consts = c.consts.n;
        if (c.lines.n > 0) {
            const cell = try vm.alloc(.raw, 8 + 4 * @as(usize, c.lines.n));
            k.lines = @ptrFromInt(@intFromPtr(cell) + 8);
            @memcpy(k.lines.?[0..c.lines.n], c.lines.slice());
        }
        k.n_lines = c.lines.n;
        k.n_params = @intCast(f.n_params);
        k.length = f.length;
        k.n_locals = c.n_slots;
        k.max_stack = c.max + 4;
        k.flags = f.flags;
        if (!f.name.isUndef()) k.name = f.name;
        k.from = f.from;
        k.to = f.to;
        p.funcs.items[fi].n_slots = c.n_slots;
        // Which boxes its closures take along. (The functions that make them
        // come first, so their variables have places.)
        const ups = p.funcs.items[fi].ups.slice();
        if (ups.len > 0) {
            const cell = try vm.alloc(.raw, 8 + 4 * ups.len);
            const out: [*]u32 = @ptrFromInt(@intFromPtr(cell) + 8);
            for (ups, 0..) |v, i| {
                const w = p.vars.items[v];
                out[i] = if (w.func == f.parent) w.slot | 0x8000_0000 else try p.upIndex(f.parent, v);
            }
            k.ups = out;
            k.n_ups = @intCast(ups.len);
        }
    }

    fn give(c: *C) Error!void {
        const f = c.p.funcs.items[c.fi];
        if (f.flags.derived) try c.op1(.or_this, c.p.vars.items[c.p.lookup(f.scope, c.vm.a.this)].slot);
        try c.op(.ret);
    }
    fn slot(c: *C, v: u32) Error!void {
        const w = &c.p.vars.items[v];
        if (w.slot == NONE) {
            w.slot = c.n_slots;
            c.n_slots += 1;
        }
    }
    fn isGlobal(c: *const C, w: *const parser.Var) bool {
        return c.kind == .script and w.scope == 0 and w.kind != .special;
    }

    /// this, arguments and the like, for closures that use them.
    fn specials(c: *C, scope: u32) Error!void {
        const p = c.p;
        const a = &c.vm.a;
        var v = p.scopes.items[scope].first;
        while (v != NONE) : (v = p.vars.items[v].next) {
            const w = p.vars.items[v];
            if (w.kind != .special) continue;
            const derived_this = w.name == a.this and p.funcs.items[c.fi].flags.derived;
            if (!w.captured and !derived_this and w.name != a.arguments) continue;
            try c.slot(v);
            if (w.captured) try c.newBox(v, derived_this);
            if (derived_this) {
                if (!w.captured) try c.op1(.uninit, p.vars.items[v].slot);
                continue;
            }
            try c.op(if (w.name == a.this) .this else if (w.name == a.arguments) .arguments else if (w.name == a.@"%fn") .callee else if (w.name == a.@"%home") .home else .new_target);
            try c.store(v, true);
        }
    }
    fn newBox(c: *C, v: u32, empty: bool) Error!void {
        try c.op1(.new_box, c.p.vars.items[v].slot);
        try c.byte(@intFromBool(empty));
    }

    /// Places for the variables of a scope, and what they hold at first.
    fn enterScope(c: *C, scope: u32, is_function: bool) Error!void {
        const p = c.p;
        var v = p.scopes.items[scope].first;
        while (v != NONE) : (v = p.vars.items[v].next) {
            const w = p.vars.items[v];
            if (w.dead or w.kind == .special) continue;
            if (c.isGlobal(&p.vars.items[v])) {
                try c.op1(if (w.lexical()) .declare_lexical else .declare_var, try c.konst(Value.str(w.name)));
                if (w.lexical()) try c.byte(@intFromBool(w.kind == .@"const"));
                continue;
            }
            const is_param = w.kind == .param and w.slot != NONE;
            try c.slot(v);
            const s = p.vars.items[v].slot;
            if (w.box != NONE) {
                try c.op1(.module_box, s);
                try c.word(w.box);
            } else if (w.captured) {
                if (is_param) try c.op1(.wrap_box, s) else try c.newBox(v, w.lexical());
            } else if (w.lexical()) {
                if (w.check) try c.op1(.uninit, s);
            } else if (!is_function and w.kind == .@"catch") {} else if (!is_param and !is_function) {
                // (a var in a loop keeps its value; a function starts with undefined)
            }
        }
        if (!is_function) try c.functions(scope);
        // Private names of a class.
        v = p.scopes.items[scope].first;
        while (v != NONE) : (v = p.vars.items[v].next) {
            const w = p.vars.items[v];
            if (w.dead or w.kind != .@"const" or w.name.len == 0 or w.name.chars().at(0) != '#') continue;
            try c.op1(.private_name, try c.konst(Value.str(w.name)));
            try c.store(v, true);
        }
    }
    /// The functions declared in a scope exist from its start.
    fn functions(c: *C, scope: u32) Error!void {
        const p = c.p;
        var v = p.scopes.items[scope].first;
        while (v != NONE) : (v = p.vars.items[v].next) {
            const w = p.vars.items[v];
            if (w.dead or w.of == NONE or w.kind == .param) continue;
            try c.closure(w.of);
            if (c.isGlobal(&p.vars.items[v])) {
                try c.op1(.declare_func, try c.konst(Value.str(w.name)));
            } else try c.store(v, true);
        }
    }
    fn closure(c: *C, f: u32) Error!void {
        try c.op1(.closure, try c.consts.add(c.a, Value.cell(try c.codeOf(f))));
    }

    // ── Variables ───────────────────────────────────────────────────────────

    fn load(c: *C, i: u32) Error!void {
        const n = c.p.node(i);
        if (n.a == NONE) {
            const a = &c.vm.a;
            const s = n.v.asStr();
            if (s == a.this) return c.op(.this);
            if (s == a.@"%new") return c.op(.new_target);
            if (n.v.asStr() == a.undefined) return c.op(.undef);
            try c.here(i, NONE);
            return c.op1(.global, try c.globalRef(n.v));
        }
        const w = &c.p.vars.items[n.a];
        if (c.isGlobal(w)) {
            try c.here(i, NONE);
            return c.op1(.global, try c.globalRef(n.v));
        }
        if (n.check) try c.here(i, NONE);
        if (w.func != c.fi) {
            try c.op1(if (n.check) .up_check else .up, try c.p.upIndex(c.fi, n.a));
            if (n.check) try c.word(try c.konst(n.v));
            return;
        }
        if (w.kind == .special and !w.captured) {
            const a = &c.vm.a;
            if (w.name == a.this and !c.p.funcs.items[c.fi].flags.derived) return c.op(.this);
            if (w.name == a.@"%fn") return c.op(.callee);
            if (w.name == a.@"%home") return c.op(.home);
            if (w.name == a.@"%new") return c.op(.new_target);
        }
        const boxed = w.captured or w.box != NONE;
        try c.op1(if (boxed) (if (n.check) .box_check else .box) else if (n.check) .loc_check else .loc, w.slot);
        if (n.check) try c.word(try c.konst(n.v));
    }
    /// Pops into variable v of this function, or of one outside.
    fn store(c: *C, v: u32, first: bool) Error!void {
        const w = &c.p.vars.items[v];
        _ = first;
        if (w.func != c.fi) return c.op1(.put_up, try c.p.upIndex(c.fi, v));
        try c.op1(if (w.captured or w.box != NONE) .put_box else .put_loc, w.slot);
    }
    /// Pops into the variable of an identifier.
    fn storeIdent(c: *C, i: u32, first: bool) Error!void {
        const n = c.p.node(i);
        if (n.a == NONE or c.isGlobal(&c.p.vars.items[n.a])) {
            const w = if (n.a == NONE) null else &c.p.vars.items[n.a];
            if (first and w != null and w.?.lexical()) return c.op1(.init_lexical, try c.konst(n.v));
            try c.here(i, NONE);
            try c.op1(.put_global, try c.globalRef(n.v));
            return c.op(.drop);
        }
        const w = &c.p.vars.items[n.a];
        if (!first) switch (w.kind) {
            .@"const", .import => {
                try c.here(i, NONE);
                return c.op1(.const_error, try c.konst(n.v));
            },
            .fn_name => {
                return if (c.p.funcs.items[c.fi].flags.strict) c.op1(.const_error, try c.konst(n.v)) else c.op(.drop);
            },
            else => {},
        };
        if (!first and n.check) {
            try c.here(i, NONE);
            const up = w.func != c.fi;
            try c.op1(if (up) .put_up_check else if (w.captured or w.box != NONE) .put_box_check else .put_loc_check, if (up) try c.p.upIndex(c.fi, n.a) else w.slot);
            return c.word(try c.konst(n.v));
        }
        try c.store(n.a, first);
    }

    /// Pops a value into a target or takes it apart. `first`: a declaration.
    fn assignTo(c: *C, i: u32, first: bool) Error!void {
        const p = c.p;
        const n = p.node(i).*;
        switch (n.k) {
            .ident => try c.storeIdent(i, first),
            .pat_default => {
                var l = Label{};
                try c.jump(.jundef, &l); // goes on, popping, when undefined
                c.change(-1);
                try c.expr(n.b);
                c.bind(&l);
                c.patchAll(&l);
                try c.assignTo(n.a, first);
            },
            .pat_array => {
                try c.here(i, NONE);
                try c.op(.iter);
                _ = try c.ctl.add(c.a, .{ .kind = .iter });
                for (p.list(n.a, n.b)) |e| {
                    const m = p.node(e);
                    if (m.k == .hole) {
                        try c.op(.iter_take);
                        try c.op(.drop);
                    } else if (m.k == .pat_rest) {
                        try c.op(.iter_rest);
                        try c.assignTo(m.a, first);
                    } else {
                        try c.op(.iter_take);
                        try c.assignTo(e, first);
                    }
                }
                c.ctl.n -= 1;
                try c.op(.iter_finish);
            },
            .pat_object => {
                try c.here(i, NONE);
                try c.op(.need_object);
                const list = p.list(n.a, n.b);
                const has_rest = list.len > 0 and p.node(list[list.len - 1]).k == .pat_rest;
                var keys: u32 = 0;
                for (list) |e| {
                    const m = p.node(e).*;
                    if (m.k == .pat_rest) {
                        // The object is `keys` deep; the keys go away with it.
                        try c.opn(.omit, keys, -@as(i32, @intCast(keys)));
                        keys = 0;
                        try c.assignTo(m.a, first);
                        try c.op(.undef);
                        break;
                    }
                    if (has_rest) {
                        // Keys stay below: [k1 k2 .. object]
                        if (m.computed) {
                            try c.expr(m.a);
                            try c.op(.to_key);
                        } else try c.value(p.node(m.a).v);
                        keys += 1;
                        try c.op(.swap); // [.. key object]
                        try c.op(.dup2); // [.. key object key object]
                        try c.op(.swap);
                        try c.op(.index);
                        try c.assignTo(m.b, first);
                        continue;
                    }
                    try c.op(.dup);
                    if (m.computed) {
                        try c.expr(m.a);
                        try c.op(.index);
                    } else try c.member(p.node(m.a).v, .member);
                    try c.assignTo(m.b, first);
                }
                try c.op(.drop);
            },
            .member => {
                try c.expr(n.a);
                try c.op(.swap);
                try c.here(i, n.a);
                try c.member(n.v, .put_member);
                try c.op(.drop);
            },
            .index => {
                try c.expr(n.a);
                try c.expr(n.b);
                try c.op(.rot); // value object key -> object key value
                try c.here(i, n.a);
                try c.op(.put_index);
                try c.op(.drop);
            },
            .private => {
                try c.expr(n.a);
                try c.load(n.b);
                try c.op(.rot);
                try c.op(.private_put);
                try c.op(.drop);
            },
            .super_member, .super_index => {
                try c.load(n.c);
                try c.load(n.d);
                if (n.k == .super_member) try c.value(n.v) else try c.expr(n.a);
                try c.op(.rot4);
                try c.op(.super_put);
                try c.op(.drop);
            },
            else => return c.p.l.fail(n.pos, "Invalid destructuring assignment target", .{}),
        }
    }
    fn member(c: *C, name: Value, o: Op) Error!void {
        const k = try strings.key(c.vm, name.asStr());
        if (k.isInt()) {
            // (a class or object may have members named by numbers)
            switch (o) {
                .member => {
                    try c.value(k);
                    return c.op(.index);
                },
                .member2 => {
                    try c.op(.dup);
                    try c.value(k);
                    return c.op(.index);
                },
                else => {
                    try c.value(k);
                    try c.op(.swap);
                    return c.op(.put_index);
                },
            }
        }
        try c.op1(o, try c.konst(k));
        try c.byte(0); // where it was found last
    }

    // ── Statements ──────────────────────────────────────────────────────────

    fn exprDrop(c: *C, i: u32) Error!void {
        const n = c.p.node(i);
        // i++ needs no old value.
        if (n.k == .update and !n.flag) n.flag = true;
        try c.expr(i);
        try c.op(.drop);
    }

    fn scoped(c: *C, scope: u32) Error!void {
        try c.enterScope(scope, false);
    }

    fn statement(c: *C, i: u32) Error!void {
        const p = c.p;
        const n = p.node(i).*;
        const label = c.label;
        c.label = Value.undef;
        switch (n.k) {
            .empty => {},
            .expr => {
                if (c.completion != NONE) {
                    try c.expr(n.a);
                    try c.op1(.put_loc, c.completion);
                } else try c.exprDrop(n.a);
            },
            .vars => for (p.list(n.a, n.b)) |d| {
                const m = p.node(d).*;
                const lexical = n.op != @intFromEnum(parser.Var.Kind.@"var");
                if (m.b == NONE) {
                    if (!lexical or p.node(m.a).k != .ident) continue;
                    try c.op(.undef);
                } else try c.expr(m.b);
                try c.assignTo(m.a, lexical);
            },
            .func_decl => {
                // In a block: the name of the whole function gets it here.
                if (n.flag) return;
                const id = p.node(n.b);
                const v = p.vars.items[id.a];
                if (v.kind != .func) return;
                var s = p.scopes.items[v.scope].parent;
                while (s != NONE) : (s = p.scopes.items[s].parent) {
                    const o = p.lookup(s, v.name);
                    if (o == NONE) {
                        if (p.scopes.items[s].kind == .function) return;
                        continue;
                    }
                    const w = &p.vars.items[o];
                    if (w.func != c.fi or w.kind != .@"var") return;
                    try c.load(n.b);
                    if (c.isGlobal(w)) {
                        try c.op1(.put_global, try c.globalRef(Value.str(w.name)));
                        try c.op(.drop);
                    } else try c.store(o, true);
                    return;
                }
            },
            .block => {
                var end = Label{};
                const named = !label.isUndef();
                if (named) _ = try c.ctl.add(c.a, .{ .kind = .breakable, .label = label, .brk = &end });
                try c.scoped(n.x);
                for (p.list(n.a, n.b)) |s| try c.statement(s);
                if (named) {
                    c.ctl.n -= 1;
                    c.bind(&end);
                    c.patchAll(&end);
                }
            },
            .@"if" => {
                var other = Label{};
                var end = Label{};
                try c.condition(n.a, &other);
                try c.statement(n.b);
                if (n.c != NONE) {
                    if (!c.dead) try c.jump(.jmp, &end);
                    c.bind(&other);
                    try c.statement(n.c);
                    c.bind(&end);
                    c.patchAll(&end);
                } else c.bind(&other);
                c.patchAll(&other);
            },
            .@"while" => {
                var top = Label{};
                var end = Label{};
                _ = try c.ctl.add(c.a, .{ .kind = .loop, .label = label, .brk = &end, .cont = &top });
                c.bind(&top);
                try c.condition(n.a, &end);
                try c.statement(n.b);
                try c.jump(.jmp, &top);
                c.endLoop(&end, &top);
            },
            .do => {
                var top = Label{};
                var cont = Label{};
                var end = Label{};
                _ = try c.ctl.add(c.a, .{ .kind = .loop, .label = label, .brk = &end, .cont = &cont });
                c.bind(&top);
                try c.statement(n.a);
                c.bind(&cont);
                try c.expr(n.b);
                try c.jump(.jt, &top);
                c.patchAll(&top);
                c.endLoop(&end, &cont);
            },
            .@"for" => {
                var top = Label{};
                var cont = Label{};
                var end = Label{};
                try c.scoped(n.x);
                if (n.a != NONE) {
                    if (p.node(n.a).k == .vars) try c.statement(n.a) else try c.exprDrop(p.node(n.a).a);
                }
                try c.copyBoxes(n.x);
                _ = try c.ctl.add(c.a, .{ .kind = .loop, .label = label, .brk = &end, .cont = &cont });
                c.bind(&top);
                if (n.b != NONE) try c.condition(n.b, &end);
                try c.statement(n.d);
                c.bind(&cont);
                try c.copyBoxes(n.x);
                if (n.c != NONE) try c.exprDrop(n.c);
                try c.jump(.jmp, &top);
                c.patchAll(&top);
                c.endLoop(&end, &cont);
            },
            .for_in, .for_of => try c.forEach(n, label),
            .@"switch" => {
                var end = Label{};
                try c.expr(n.a);
                try c.scoped(n.x);
                const list = p.list(n.b, n.c);
                const labels = try c.a.alloc(Label, list.len + 1);
                @memset(labels, .{});
                var default: ?usize = null;
                for (list, 0..) |k, j| {
                    const m = p.node(k);
                    if (m.a == NONE) {
                        default = j;
                        continue;
                    }
                    try c.op(.dup);
                    try c.expr(m.a);
                    try c.op(.seq);
                    try c.jump(.jt, &labels[j]);
                }
                try c.op(.drop);
                const depth = c.depth;
                try c.jump(.jmp, if (default) |d| &labels[d] else &end);
                _ = try c.ctl.add(c.a, .{ .kind = .breakable, .brk = &end });
                for (list, 0..) |k, j| {
                    // A match still has the value on the stack: drop it on the way.
                    const m = p.node(k);
                    if (default == null or default.? != j) {
                        var over = Label{};
                        if (!c.dead) try c.jump(.jmp, &over);
                        c.bind(&labels[j]);
                        c.depth = depth + 1;
                        try c.op(.drop);
                        if (over.first != NONE) {
                            c.bind(&over);
                            c.patchAll(&over);
                        }
                    } else c.bind(&labels[j]);
                    c.patchAll(&labels[j]);
                    for (p.list(m.b, m.c)) |s| try c.statement(s);
                }
                c.ctl.n -= 1;
                c.bind(&end);
                c.depth = depth;
                c.patchAll(&end);
            },
            .@"try" => try c.tryStatement(n),
            .@"return" => {
                const depth = c.depth;
                defer c.depth = depth;
                if (n.a != NONE) try c.expr(n.a) else try c.op(.undef);
                const f = c.p.funcs.items[c.fi].flags;
                if (f.async and f.generator and c.fi != 0 and n.a != NONE) try c.op(.await);
                try c.leave(0, true);
                try c.give();
            },
            .throw => {
                try c.expr(n.a);
                try c.here(i, NONE);
                try c.op(.throw);
            },
            .@"break", .@"continue" => {
                var j = c.ctl.n;
                while (j > 0) {
                    j -= 1;
                    const t = c.ctl.items[j];
                    const hit = if (n.k == .@"break")
                        t.brk != null and (if (n.v.isUndef()) t.kind == .loop or (t.kind == .breakable and t.label.isUndef()) else t.label.eql(n.v))
                    else
                        t.cont != null and (n.v.isUndef() or t.label.eql(n.v));
                    if (!hit) continue;
                    const depth = c.depth;
                    try c.leave(j + 1, false);
                    try c.jump(.jmp, if (n.k == .@"break") t.brk.? else t.cont.?);
                    c.depth = depth;
                    return;
                }
                if (!n.v.isUndef()) return p.l.fail(n.pos, "Undefined label '{s}'", .{p.nameText(n.v.asStr())});
                return p.l.fail(n.pos, "Illegal {s} statement", .{if (n.k == .@"break") "break" else "continue: no surrounding iteration"});
            },
            .labeled => {
                const k = p.node(n.a).k;
                switch (k) {
                    .@"for", .for_in, .for_of, .@"while", .do, .block => {
                        c.label = n.v;
                        try c.statement(n.a);
                    },
                    else => {
                        var end = Label{};
                        _ = try c.ctl.add(c.a, .{ .kind = .breakable, .label = n.v, .brk = &end });
                        try c.statement(n.a);
                        c.ctl.n -= 1;
                        c.bind(&end);
                        c.patchAll(&end);
                    },
                }
            },
            .with => if (c.vm.reads) {
                try c.expr(n.a);
                try c.op(.drop);
                try c.statement(n.b);
            } else return p.l.fail(n.pos, "The with statement is not supported", .{}),
            else => return p.l.fail(n.pos, "Not a statement", .{}),
        }
    }
    fn endLoop(c: *C, end: *Label, cont: *Label) void {
        c.ctl.n -= 1;
        c.bind(end);
        c.patchAll(end);
        c.patchAll(cont);
    }
    /// Each round of a for loop has its own variables, for closures.
    fn copyBoxes(c: *C, scope: u32) Error!void {
        const p = c.p;
        var v = p.scopes.items[scope].first;
        while (v != NONE) : (v = p.vars.items[v].next) {
            const w = p.vars.items[v];
            if (!w.dead and w.captured and w.kind == .let) try c.op1(.copy_box, w.slot);
        }
    }

    /// Code that takes back what lies on the stack from control level `to` up.
    fn leave(c: *C, to: u32, with_value: bool) Error!void {
        var j = c.ctl.n;
        const all = c.ctl.n;
        while (j > to) {
            j -= 1;
            const t = c.ctl.items[j];
            // Code of a finally block sees only the levels around it.
            switch (t.kind) {
                .loop, .breakable => {},
                .@"try" => try c.op(if (with_value) .nip else .drop),
                .finally => {
                    try c.op(if (with_value) .nip else .drop);
                    if (!with_value) try c.op(.undef);
                    try c.gosub(t.sub.?);
                    if (!with_value) try c.op(.drop);
                },
                .in_finally => if (with_value) try c.op(.nip2) else {
                    try c.op(.drop);
                    try c.op(.drop);
                },
                .iter => if (with_value) try c.op(.iter_close_under) else try c.op(.iter_close),
                .async_iter => {
                    if (!with_value) try c.op(.undef);
                    try c.op(.async_close); // [iterator next mark value promise]
                    try c.op(.await);
                    try c.op(.drop);
                    try c.op(.iter_close_under);
                    if (!with_value) try c.op(.drop);
                },
                .for_in => try c.op(if (with_value) .nip else .drop),
            }
        }
        c.ctl.n = all;
    }
    fn gosub(c: *C, l: *Label) Error!void {
        try c.op(.gosub);
        c.max = @max(c.max, c.depth + 1);
        try c.target(l, c.depth + 1);
    }

    fn tryStatement(c: *C, n: parser.Node) Error!void {
        const p = c.p;
        var end = Label{};
        var sub = Label{};
        var thrown = Label{};
        const depth = c.depth;
        const fin = n.d != NONE;
        if (fin) {
            try c.op(.@"try");
            try c.target(&thrown, c.depth);
            _ = try c.ctl.add(c.a, .{ .kind = .finally, .sub = &sub });
        }
        if (n.c != NONE) {
            var caught = Label{};
            var after = Label{};
            try c.op(.@"try");
            try c.target(&caught, c.depth);
            _ = try c.ctl.add(c.a, .{ .kind = .@"try" });
            try c.statement(n.a);
            c.ctl.n -= 1;
            if (!c.dead) {
                try c.op(.drop);
                try c.jump(.jmp, &after);
            }
            c.dead = false;
            c.depth = depth + @intFromBool(fin) + 1;
            caught.at = c.code.n;
            c.patchAll(&caught);
            try c.scoped(n.x);
            if (n.b != NONE) try c.assignTo(n.b, true) else try c.op(.drop);
            try c.statement(n.c);
            if (after.first != NONE) {
                c.bind(&after);
                c.patchAll(&after);
                c.depth = depth + @intFromBool(fin);
            }
        } else try c.statement(n.a);
        if (!fin) return;
        c.ctl.n -= 1;
        if (!c.dead) {
            try c.op(.drop);
            try c.op(.undef);
            try c.gosub(&sub);
            try c.op(.drop);
            try c.jump(.jmp, &end);
        }
        c.dead = false;
        c.depth = depth + 1;
        thrown.at = c.code.n;
        c.patchAll(&thrown);
        try c.gosub(&sub);
        try c.op(.throw);
        // [value, way back]
        c.dead = false;
        c.depth = depth + 2;
        c.max = @max(c.max, c.depth);
        sub.at = c.code.n;
        _ = try c.ctl.add(c.a, .{ .kind = .in_finally });
        const completion = c.completion;
        c.completion = NONE;
        try c.statement(n.d);
        c.completion = completion;
        c.ctl.n -= 1;
        if (!c.dead) try c.op(.ret_sub);
        c.patchAll(&sub);
        c.dead = end.first == NONE;
        if (!c.dead) c.bind(&end);
        c.depth = depth;
        c.patchAll(&end);
        _ = p;
    }

    fn forEach(c: *C, n: parser.Node, label: Value) Error!void {
        const p = c.p;
        var top = Label{};
        var end = Label{};
        var done = Label{};
        const depth = c.depth;
        // (the variables are in sight of the right side, but not yet set)
        try c.scoped(n.x);
        try c.expr(n.b);
        const kind: @FieldType(Ctl, "kind") = if (n.k == .for_in) .for_in else if (n.flag) .async_iter else .iter;
        try c.here(n.b, NONE);
        try c.op(if (n.k == .for_in) .for_in else if (n.flag) .iter_async else .iter);
        _ = try c.ctl.add(c.a, .{ .kind = .loop, .label = label, .brk = &end });
        _ = try c.ctl.add(c.a, .{ .kind = kind });
        _ = try c.ctl.add(c.a, .{ .kind = .loop, .label = label, .cont = &top });
        c.bind(&top);
        const inner = c.depth;
        if (kind == .async_iter) {
            try c.op(.async_next);
            try c.op(.await);
            try c.op(.async_result);
            try c.target(&done, inner);
        } else {
            try c.op(if (kind == .for_in) .for_in_next else .iter_next);
            try c.target(&done, inner);
        }
        // New variables each round.
        const head = p.node(n.a).*;
        if (head.k == .vars) {
            var v = p.scopes.items[n.x].first;
            while (v != NONE) : (v = p.vars.items[v].next) {
                const w = p.vars.items[v];
                if (!w.dead and w.captured and w.lexical()) try c.newBox(v, true);
            }
            try c.assignTo(p.node(p.list(head.a, head.b)[0]).a, head.op != @intFromEnum(parser.Var.Kind.@"var"));
        } else try c.assignTo(n.a, false);
        try c.statement(n.c);
        try c.jump(.jmp, &top);
        c.patchAll(&top);
        done.at = c.code.n;
        c.patchAll(&done);
        c.dead = false;
        c.depth = inner;
        while (c.depth > depth) try c.op(.drop);
        c.ctl.n -= 3;
        c.bind(&end);
        c.depth = depth;
        c.patchAll(&end);
    }

    /// Goes on when it is true, else to `other`.
    fn condition(c: *C, i: u32, other: *Label) Error!void {
        const n = c.p.node(i).*;
        if (n.k == .logical and n.op == @intFromEnum(T.land)) {
            try c.condition(n.a, other);
            return c.condition(n.b, other);
        }
        if (n.k == .binary and n.op == @intFromEnum(T.lt)) {
            try c.expr(n.a);
            try c.expr(n.b);
            return c.jump(.lt_jf, other);
        }
        if (n.k == .unary and n.op == @intFromEnum(Parser.U.not)) {
            try c.expr(n.a);
            return c.jump(.jt, other);
        }
        try c.expr(i);
        try c.jump(.jf, other);
    }

    // ── Expressions ─────────────────────────────────────────────────────────

    fn value(c: *C, v: Value) Error!void {
        if (v.isUndef()) return c.op(.undef);
        if (v.isNil()) return c.op(.nil);
        if (v.isBool()) return c.op(if (v.eql(Value.yes)) .yes else .no);
        if (v.isInt()) return c.op1(.int, @bitCast(v.asInt()));
        try c.op1(.konst, try c.konst(v));
    }

    const OpT = @typeInfo(T).@"enum";
    fn binOp(op_: u8) Op {
        if (op_ == Parser.op_in) return .in;
        if (op_ == Parser.op_instanceof) return .instanceof;
        return switch (@as(T, @enumFromInt(op_))) {
            .add, .add_as => .add,
            .sub, .sub_as => .sub,
            .mul, .mul_as => .mul,
            .div, .div_as => .div,
            .mod, .mod_as => .mod,
            .pow, .pow_as => .pow,
            .shl, .shl_as => .shl,
            .shr, .shr_as => .shr,
            .ushr, .ushr_as => .ushr,
            .band, .band_as => .band,
            .bor, .bor_as => .bor,
            .bxor, .bxor_as => .bxor,
            .lt => .lt,
            .gt => .gt,
            .le => .le,
            .ge => .ge,
            .eq => .eq,
            .ne => .ne,
            .seq => .seq,
            .sne => .sne,
            else => unreachable,
        };
    }

    pub fn expr(c: *C, i: u32) Error!void {
        const p = c.p;
        const n = p.node(i).*;
        if (@frameAddress() < c.vm.stack_low) return p.l.fail(n.pos, "Too much nesting", .{});
        switch (n.k) {
            .value => try c.value(n.v),
            .ident => try c.load(i),
            .template => {
                const list = p.list(n.a, n.b);
                var count: u32 = 0;
                for (list, 0..) |e, j| {
                    if (j % 2 == 0 and p.node(e).v.asStr().len == 0 and (list.len > 1 or false)) continue;
                    try c.expr(e);
                    count += 1;
                }
                if (count == 0) return c.value(Value.str(c.vm.empty));
                try c.opn(.cat, count, 1 - @as(i32, @intCast(count)));
            },
            .tagged => {
                try c.calleeThis(n.a);
                const list = p.list(n.b, n.c);
                // The strings, made once.
                const count: u32 = @intCast((list.len + 1) / 3);
                const first = try c.consts.add(c.a, Value.undef);
                _ = try c.consts.add(c.a, Value.int(@intCast(count)));
                for (0..count) |j| {
                    _ = try c.consts.add(c.a, p.node(list[j * 3]).v);
                    _ = try c.consts.add(c.a, p.node(list[j * 3 + 1]).v);
                }
                try c.op1(.template_object, first);
                for (1..count) |j| try c.expr(list[j * 3 - 1]);
                try c.here(i, n.a);
                try c.opn(.call_method, count, -@as(i32, @intCast(count)) - 1);
            },
            .regex => {
                if (c.vm.reads) _ = @import("regexp.sig").create(c.vm, n.v.asStr(), p.node(n.a).v.asStr(), c.vm.proto.regexp) catch |e| {
                    if (e != error.Throw) return e;
                    var b: [160]u8 = undefined;
                    return p.l.fail(n.pos, "{s}", .{try c.vm.utf8(try c.vm.getName(c.vm.exception, "message"), &b)});
                };
                try c.at(n.pos, 0);
                try c.op1(.regexp, try c.konst(n.v));
                try c.word(try c.konst(p.node(n.a).v));
            },
            .array => try c.array(p.list(n.a, n.b)),
            .object => try c.object(n),
            .func => try c.closure(n.a),
            .class => try c.class(n),
            .unary => switch (@as(Parser.U, @enumFromInt(n.op))) {
                .typeof => {
                    const m = p.node(n.a).*;
                    if (m.k == .ident and (m.a == NONE or c.isGlobal(&p.vars.items[m.a]))) {
                        try c.op1(.global_typeof, try c.globalRef(m.v));
                    } else try c.expr(n.a);
                    try c.op(.typeof);
                },
                .delete => {
                    const m = p.node(n.a).*;
                    switch (m.k) {
                        .member => {
                            try c.expr(m.a);
                            try c.here(n.a, m.a);
                            try c.op1(.delete_member, try c.konst(try strings.key(c.vm, m.v.asStr())));
                        },
                        .index => {
                            try c.expr(m.a);
                            try c.expr(m.b);
                            try c.here(n.a, m.a);
                            try c.op(.delete_index);
                        },
                        .chain => {
                            // delete a?.b
                            const q = p.node(m.a).*;
                            if (q.k == .member) {
                                var end = Label{};
                                try c.expr(q.a);
                                if (q.flag) try c.optional(&end, 0);
                                try c.op1(.delete_member, try c.konst(q.v));
                                c.bind(&end);
                                c.patchAll(&end);
                            } else {
                                try c.exprDrop(n.a);
                                try c.op(.yes);
                            }
                        },
                        .ident => if (m.a == NONE) try c.op1(.delete_global, try c.konst(m.v)) else try c.op(.no),
                        else => {
                            try c.exprDrop(n.a);
                            try c.op(.yes);
                        },
                    }
                },
                .void => {
                    try c.exprDrop(n.a);
                    try c.op(.undef);
                },
                .not => {
                    try c.expr(n.a);
                    try c.op(.not);
                },
                else => |u| {
                    try c.expr(n.a);
                    try c.here(i, NONE);
                    try c.op(switch (u) {
                        .neg => .neg,
                        .plus => .plus,
                        else => .tilde,
                    });
                },
            },
            .update => try c.update(i, n),
            .binary => {
                // A row of terms hangs down on the left, and may be long.
                const from = c.row.n;
                var j = i;
                while (p.node(j).k == .binary) : (j = p.node(j).a) _ = try c.row.add(c.a, j);
                try c.expr(j);
                while (c.row.n > from) {
                    c.row.n -= 1;
                    const m = p.node(c.row.items[c.row.n]).*;
                    try c.expr(m.b);
                    try c.at(m.pos, m.end - m.pos);
                    try c.op(binOp(m.op));
                }
            },
            .private_in => {
                try c.expr(n.b);
                try c.load(n.a);
                try c.op(.private_in);
            },
            .logical => {
                var end = Label{};
                try c.expr(n.a);
                try c.jump(switch (@as(T, @enumFromInt(n.op))) {
                    .land => .jf_keep,
                    .lor => .jt_keep,
                    else => .jnn_keep,
                }, &end);
                try c.expr(n.b);
                c.bind(&end);
                c.patchAll(&end);
            },
            .assign => try c.assign(i, n),
            .cond => {
                var other = Label{};
                var end = Label{};
                try c.condition(n.a, &other);
                try c.expr(n.b);
                try c.jump(.jmp, &end);
                c.bind(&other);
                c.patchAll(&other);
                try c.expr(n.c);
                c.bind(&end);
                c.patchAll(&end);
            },
            .seq => {
                const list = p.list(n.a, n.b);
                for (list[0 .. list.len - 1]) |e| try c.exprDrop(e);
                try c.expr(list[list.len - 1]);
            },
            .chain, .member, .index, .private, .call => {
                var end = Label{};
                try c.link(if (n.k == .chain) n.a else i, &end);
                if (end.first != NONE) {
                    c.bind(&end);
                    c.patchAll(&end);
                }
            },
            .super_member, .super_index => {
                try c.load(n.c);
                try c.load(n.d);
                if (n.k == .super_member) try c.value(n.v) else try c.expr(n.a);
                try c.op(.super_get);
            },
            .new => {
                try c.expr(n.a);
                const list = p.list(n.b, n.c);
                if (c.spreads(list)) {
                    try c.array(list);
                    try c.here(i, n.a);
                    try c.op(.new_apply);
                    c.change(-1);
                } else {
                    for (list) |e| try c.expr(e);
                    try c.here(i, n.a);
                    try c.opn(.new, @intCast(list.len), -@as(i32, @intCast(list.len)));
                }
            },
            .super_call => {
                try c.load(n.d);
                try c.load(n.x);
                try c.array(p.list(n.a, n.b));
                try c.here(i, NONE);
                try c.op(.super_apply);
                c.change(-2);
                // Bound once, then the fields are made.
                try c.op(.dup);
                const w = p.node(n.c).a;
                const k = &p.vars.items[w];
                const up = k.func != c.fi;
                try c.op1(if (up) .put_up_check else if (k.captured) .put_box_check else .put_loc_check, if (up) try p.upIndex(c.fi, w) else k.slot);
                try c.word(NONE); // must be empty until now
                try c.load(n.d);
                try c.op(.bind_this);
                try c.op(.drop);
            },
            .new_target => try c.load(n.a),
            .spread => return p.l.fail(n.pos, "Unexpected token '...'", .{}),
            .yield => {
                if (n.a != NONE) try c.expr(n.a) else try c.op(.undef);
                const async = p.funcs.items[c.fi].flags.async;
                if (n.flag) {
                    if (async and !c.vm.reads) return p.l.fail(n.pos, "yield* is not supported in async generators", .{});
                    try c.here(n.a, NONE);
                    try c.op(.iter); // [iterator next mark]
                    try c.op(.undef);
                    try c.op(.delegate); // stays until it is done
                    try c.op(.swap);
                    try c.op(.drop);
                    try c.op(.nip);
                    try c.op(.nip);
                } else {
                    if (async) try c.op(.await);
                    try c.op(.yield);
                }
            },
            .await => {
                try c.expr(n.a);
                try c.op(.await);
            },
            .import_call => {
                try c.expr(n.a);
                try c.op(.import_call);
            },
            .import_meta => try c.op(.import_meta),
            else => return p.l.fail(n.pos, "Unexpected token", .{}),
        }
    }

    fn spreads(c: *C, list: []const u32) bool {
        for (list) |e| if (c.p.node(e).k == .spread) return true;
        return false;
    }

    fn array(c: *C, list: []const u32) Error!void {
        // A run of plain values at once, the rest one by one.
        var n: u32 = 0;
        while (n < list.len and n < 32 and c.p.node(list[n]).k != .spread and c.p.node(list[n]).k != .hole) : (n += 1) try c.expr(list[n]);
        try c.opn(.array, n, 1 - @as(i32, @intCast(n)));
        for (list[n..]) |e| {
            const m = c.p.node(e).*;
            if (m.k == .hole) {
                try c.op(.push_hole);
            } else if (m.k == .spread) {
                try c.expr(m.a);
                try c.here(m.a, NONE);
                try c.op(.push_spread);
            } else {
                try c.expr(e);
                try c.op(.push);
            }
        }
    }

    fn object(c: *C, n: parser.Node) Error!void {
        const p = c.p;
        try c.op(.object);
        for (p.list(n.a, n.b)) |e| {
            const m = p.node(e).*;
            const kind: parser.PropOp = @enumFromInt(m.op);
            if (kind == .spread) {
                try c.expr(m.b);
                try c.op(.copy_props);
                continue;
            }
            if (kind == .init or kind == .shorthand) {
                if (p.node(m.b).k == .pat_default) return p.l.fail(p.node(m.b).pos, "Invalid shorthand property initializer", .{});
                if (m.computed) {
                    try c.expr(m.a);
                    try c.op(.to_key);
                    try c.expr(m.b);
                    try c.op(.define_key);
                    try c.byte(@intFromBool(p.node(m.b).k == .func or p.node(m.b).k == .class));
                    continue;
                }
                const k = p.node(m.a).v;
                try c.expr(m.b);
                if (kind == .init and k.asStr() == c.vm.a.__proto__) {
                    try c.op(.set_proto);
                } else try c.op1(.define, try c.konst(try strings.key(c.vm, k.asStr())));
                continue;
            }
            // Methods, getters, setters.
            try c.method(m, true);
        }
    }
    /// [target] stays.
    fn method(c: *C, m: parser.Node, enumerable: bool) Error!void {
        const p = c.p;
        const kind: parser.PropOp = @enumFromInt(m.op);
        const how: u8 = @as(u8, switch (kind) {
            .get => 1,
            .set => 2,
            else => 0,
        }) | @as(u8, if (enumerable) 4 else 0);
        if (m.computed or p.node(m.a).k == .ident) {
            if (m.computed) {
                try c.expr(m.a);
                try c.op(.to_key);
            } else try c.load(m.a);
            try c.closure(p.node(m.b).a);
            try c.op(.define_method_key);
        } else {
            try c.closure(p.node(m.b).a);
            try c.op1(.define_method, try c.konst(try strings.key(c.vm, p.node(m.a).v.asStr())));
        }
        try c.byte(how);
    }

    fn class(c: *C, n: parser.Node) Error!void {
        const p = c.p;
        try c.scoped(n.x);
        if (n.b != NONE) try c.expr(n.b) else try c.op(.hole);
        const list = p.list(n.c, n.d);
        var ctor: u32 = NONE;
        for (list) |e| {
            const m = p.node(e);
            if (m.b != NONE and m.k == .member_def and p.funcs.items[p.node(m.b).a].flags.class) ctor = p.node(m.b).a;
        }
        if (ctor == NONE) {
            ctor = try p.funcs.add(c.a, .{ .parent = c.fi, .default_ctor = true, .flags = .{ .class = true, .derived = n.b != NONE, .strict = true, .method = true } });
        }
        const f = &p.funcs.items[ctor];
        f.from = n.pos;
        f.to = n.end;
        f.name = if (n.a != NONE) p.node(n.a).v else if (n.v.isString()) n.v else Value.str(c.vm.empty);
        try c.closure(ctor);
        try c.here(if (n.b != NONE) n.b else ctor, NONE);
        try c.op(.class_make); // [constructor prototype]
        for (list) |e| {
            const m = p.node(e).*;
            const kind: parser.PropOp = @enumFromInt(m.op);
            const private = m.a != NONE and !m.computed and p.node(m.a).k == .ident;
            if (kind == .static_block or (kind == .field and m.flag)) continue;
            if (m.b != NONE and p.node(m.b).a == ctor) continue;
            if (kind == .field or (private and !m.flag)) {
                try c.fieldKey(m);
                if (m.b != NONE) try c.closure(p.node(m.b).a) else try c.op(.undef);
                try c.op(.field);
                try c.byte(switch (kind) {
                    .field => 0,
                    .get => 2,
                    .set => 3,
                    else => 1,
                });
                continue;
            }
            if (m.flag) try c.op(.swap);
            try c.method(m, false);
            if (m.flag) try c.op(.swap);
        }
        // The name inside is set before the static parts run.
        if (n.a != NONE) {
            try c.op(.swap);
            try c.op(.dup);
            try c.store(p.lookup(n.x, p.node(n.a).v.asStr()), true);
            try c.op(.swap);
        }
        for (list) |e| {
            const m = p.node(e).*;
            const kind: parser.PropOp = @enumFromInt(m.op);
            if (!(kind == .static_block or (kind == .field and m.flag))) continue;
            if (kind == .static_block) try c.op(.hole) else try c.fieldKey(m);
            if (m.b != NONE) try c.closure(p.node(m.b).a) else try c.op(.undef);
            try c.op(.static_field);
        }
        try c.op(.drop);
    }
    fn fieldKey(c: *C, m: parser.Node) Error!void {
        if (m.computed) {
            try c.expr(m.a);
            try c.op(.to_key);
        } else if (c.p.node(m.a).k == .ident) {
            try c.load(m.a);
        } else try c.value(try strings.key(c.vm, c.p.node(m.a).v.asStr()));
    }

    fn optional(c: *C, end: *Label, below: u8) Error!void {
        try c.op(.opt);
        try c.byte(below);
        const depth = c.depth;
        try c.target(end, depth - below);
    }

    /// A member, index or call, with the ways out of ?. going to `end`.
    fn link(c: *C, i: u32, end: *Label) Error!void {
        const p = c.p;
        const n = p.node(i).*;
        switch (n.k) {
            .member => {
                try c.link(n.a, end);
                if (n.flag) try c.optional(end, 0);
                try c.here(i, n.a);
                try c.member(n.v, .member);
            },
            .index => {
                try c.link(n.a, end);
                if (n.flag) try c.optional(end, 0);
                try c.expr(n.b);
                try c.here(i, n.a);
                try c.op(.index);
            },
            .private => {
                try c.link(n.a, end);
                if (n.flag) try c.optional(end, 0);
                try c.load(n.b);
                try c.here(i, n.a);
                try c.op(.private_get);
            },
            .call => {
                const list = p.list(n.b, n.c);
                const count: i32 = @intCast(list.len);
                const m = p.node(n.a).*;
                const direct_eval = m.k == .ident and m.a == NONE and m.v.asStr() == c.vm.a.eval and p.scopes.items[n.d].eval;
                const with_this = switch (m.k) {
                    .member, .index, .private, .super_member, .super_index => true,
                    .chain => blk: {
                        const q = p.node(m.a).k;
                        break :blk q == .member or q == .index;
                    },
                    else => false,
                };
                if (with_this) try c.calleeLink(n.a, end) else try c.link(n.a, end);
                if (n.flag) try c.optional(end, @intFromBool(with_this));
                if (c.spreads(list)) {
                    if (!with_this) {
                        try c.op(.undef);
                        try c.op(.swap);
                    }
                    try c.array(list);
                    try c.here(i, n.a);
                    try c.op(.apply);
                    c.change(-2);
                    return;
                }
                for (list) |e| try c.expr(e);
                try c.here(i, n.a);
                if (direct_eval) {
                    try c.opn(.eval, @intCast(count), -count);
                    try c.word(n.d);
                    return;
                }
                try c.opn(if (with_this) .call_method else .call, @intCast(count), -count - @as(i32, @intFromBool(with_this)));
            },
            else => try c.expr(i),
        }
    }
    /// [this function]
    fn calleeLink(c: *C, i: u32, end: *Label) Error!void {
        const p = c.p;
        const n = p.node(i).*;
        switch (n.k) {
            .member => {
                try c.link(n.a, end);
                if (n.flag) try c.optional(end, 0);
                try c.here(i, n.a);
                try c.member(n.v, .member2);
            },
            .index => {
                try c.link(n.a, end);
                if (n.flag) try c.optional(end, 0);
                try c.expr(n.b);
                try c.here(i, n.a);
                try c.op(.index2);
            },
            .private => {
                try c.link(n.a, end);
                if (n.flag) try c.optional(end, 0);
                try c.op(.dup);
                try c.load(n.b);
                try c.here(i, n.a);
                try c.op(.private_get);
            },
            .super_member, .super_index => {
                try c.load(n.c);
                try c.expr(i);
            },
            .chain => {
                // (a?.b)(): the object is `this`, undefined when cut short.
                var inner = Label{};
                try c.calleeLink(n.a, &inner);
                if (inner.first != NONE) {
                    var over = Label{};
                    try c.jump(.jmp, &over);
                    const depth = c.depth;
                    c.bind(&inner);
                    c.patchAll(&inner);
                    c.depth = depth - 1;
                    try c.op(.dup);
                    c.bind(&over);
                    c.patchAll(&over);
                }
            },
            else => unreachable,
        }
    }
    fn calleeThis(c: *C, i: u32) Error!void {
        const k = c.p.node(i).k;
        var end = Label{};
        if (k == .member or k == .index or k == .private or k == .super_member or k == .super_index) return c.calleeLink(i, &end);
        try c.op(.undef);
        try c.expr(i);
    }

    fn update(c: *C, i: u32, n: parser.Node) Error!void {
        const p = c.p;
        const o: Op = if (n.op == @intFromEnum(T.inc)) .inc else .dec;
        const t = p.node(n.a).*;
        // The most common of all: i++ of a plain local.
        if (t.k == .ident and n.flag and t.a != NONE and !t.check) {
            const w = &p.vars.items[t.a];
            if (w.func == c.fi and !w.captured and w.box == NONE and (w.kind == .let or w.kind == .@"var" or w.kind == .param) and !c.isGlobal(w)) {
                try c.op1(.inc_loc, w.slot);
                try c.byte(if (o == .inc) 1 else 255);
                return c.op1(.loc, w.slot);
            }
        }
        try c.reference(n.a);
        try c.fetch(n.a, t);
        try c.here(i, NONE);
        if (!n.flag) {
            try c.op(.to_numeric);
            // The old value goes below what the target needs.
            const under = refSize(t.k);
            if (under == 0) {
                try c.op(.dup);
                try c.op(o);
                try c.storeIdent(n.a, false);
                return;
            }
            // [refs.. old]: keep old, work on a copy
            try c.op1(.set_loc, try c.temp());
            const s = c.n_slots - 1;
            try c.op(o);
            try c.put(n.a, t);
            try c.op(.drop);
            return c.op1(.loc, s);
        }
        try c.op(o);
        try c.put(n.a, t);
    }
    fn temp(c: *C) Error!u32 {
        c.n_slots += 1;
        return c.n_slots - 1;
    }
    fn refSize(k: parser.K) u32 {
        return switch (k) {
            .ident => 0,
            .member => 1,
            .index, .private => 2,
            else => 3,
        };
    }
    /// What a target needs on the stack to be read and written.
    fn reference(c: *C, i: u32) Error!void {
        const n = c.p.node(i).*;
        switch (n.k) {
            .member => try c.expr(n.a),
            .index => {
                try c.expr(n.a);
                try c.expr(n.b);
                try c.op(.to_key);
            },
            .private => {
                try c.expr(n.a);
                try c.load(n.b);
            },
            .super_member, .super_index => {
                try c.load(n.c);
                try c.load(n.d);
                if (n.k == .super_member) try c.value(n.v) else {
                    try c.expr(n.a);
                    try c.op(.to_key);
                }
            },
            else => {},
        }
    }
    fn fetch(c: *C, i: u32, n: parser.Node) Error!void {
        switch (n.k) {
            .member => {
                try c.op(.dup);
                try c.here(i, n.a);
                try c.member(n.v, .member);
            },
            .index => {
                try c.op(.dup2);
                try c.here(i, n.a);
                try c.op(.index);
            },
            .private => {
                try c.op(.dup2);
                try c.op(.private_get);
            },
            .super_member, .super_index => {
                // [this home key] three deep
                const s = c.n_slots;
                c.n_slots += 3;
                try c.op1(.put_loc, s + 2);
                try c.op1(.put_loc, s + 1);
                try c.op1(.put_loc, s);
                for (0..2) |_| for (0..3) |k| try c.op1(.loc, s + @as(u32, @intCast(k)));
                try c.op(.super_get);
            },
            else => try c.load(i),
        }
    }
    /// Stores and leaves the value.
    fn put(c: *C, i: u32, n: parser.Node) Error!void {
        switch (n.k) {
            .member => {
                try c.here(i, n.a);
                try c.member(n.v, .put_member);
            },
            .index => {
                try c.here(i, n.a);
                try c.op(.put_index);
            },
            .private => try c.op(.private_put),
            .super_member, .super_index => try c.op(.super_put),
            else => {
                try c.op(.dup);
                try c.storeIdent(i, false);
            },
        }
    }

    fn assign(c: *C, i: u32, n: parser.Node) Error!void {
        const p = c.p;
        const t = p.node(n.a).*;
        const o: T = @enumFromInt(n.op);
        _ = i;
        if (o == .assign) {
            if (t.k == .pat_array or t.k == .pat_object) {
                try c.expr(n.b);
                try c.op(.dup);
                return c.assignTo(n.a, false);
            }
            // (no name lookup or key conversion before the value is known)
            if (t.k == .index) {
                try c.expr(t.a);
                try c.expr(t.b);
            } else try c.reference(n.a);
            try c.expr(n.b);
            return c.put(n.a, t);
        }
        try c.reference(n.a);
        try c.fetch(n.a, t);
        if (o == .land_as or o == .lor_as or o == .nullish_as) {
            var short = Label{};
            var end = Label{};
            const depth = c.depth;
            try c.jump(switch (o) {
                .land_as => .jf_keep,
                .lor_as => .jt_keep,
                else => .jnn_keep,
            }, &short);
            try c.expr(n.b);
            try c.put(n.a, t);
            try c.jump(.jmp, &end);
            c.bind(&short);
            c.patchAll(&short);
            c.depth = depth;
            for (0..refSize(t.k)) |_| try c.op(.nip);
            c.bind(&end);
            c.patchAll(&end);
            return;
        }
        try c.expr(n.b);
        try c.at(n.pos, n.end - n.pos);
        try c.op(binOp(n.op));
        try c.put(n.a, t);
    }
};
