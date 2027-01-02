//! Tests of the code that programs become: a program is read, every function it needs is made as
//! IR, and a small machine runs that from `main` on. Each one runs for System V x86-64, plain and
//! optimized, and for ARM64 of Linux and of Apple: they differ in how things are passed.
//!
//! The library is in the machine: memory, guards of static variables, destructors at the end,
//! exceptions with what the unwinder and the personality function do, and
//! `extern "C" void note(int)`, which writes numbers down. What `main` returns has to be 0.

const std = @import("std");
const opt = @import("opt");
const base = @import("base.sig");
const pp = @import("pp.sig");
const unit = @import("unit.sig");
const parser = @import("parser.sig");
const decls = @import("decl.sig");
const target = @import("target.sig");
const module = @import("module.sig");
const lower = @import("lower.sig");
const gen_unwind = @import("gen_unwind.sig");
const testkit = @import("testkit.sig");
const cpu = @import("cpu.sig");
const features = @import("features.sig");

const ir = opt.ir;
const kit = opt.testing;
const Val = kit.Val;
const Loc = ir.Loc;
const none = base.none;

const Failure = kit.Failure || base.Error || error{
    NoFunction,
    Aborted,
    /// An exception is on its way (`Machine.flying`).
    Thrown,
    /// std::terminate was called.
    Terminated,
};

const mem_base: u64 = 0x10000;
const code_base: u64 = 0x4000_0000;
const library_base: u64 = 0x5000_0000;

/// What the machine has instead of a C and C++ library.
const Library = enum(u8) {
    note,
    _Znwm,
    _Znam,
    _ZdlPv,
    _ZdaPv,
    _ZnwmSt11align_val_t,
    _ZnamSt11align_val_t,
    _ZdlPvSt11align_val_t,
    _ZdaPvSt11align_val_t,
    memcpy,
    memmove,
    memset,
    memcmp,
    strlen,
    abort,
    __cxa_guard_acquire,
    __cxa_guard_release,
    __cxa_guard_abort,
    __cxa_atexit,
    __cxa_allocate_exception,
    __cxa_free_exception,
    __cxa_throw,
    __cxa_rethrow,
    __cxa_begin_catch,
    __cxa_end_catch,
    __cxa_get_exception_ptr,
    _Unwind_Resume,
    _ZSt9terminatev,
    __dynamic_cast,
    __cxa_pure_virtual,
    __cxa_bad_cast,
    __cxa_bad_typeid,
    __cxa_throw_bad_array_new_length,
    __cxa_thread_atexit,
    _tlv_atexit,
    __atomic_load,
    __atomic_store,
    __atomic_exchange,
    __atomic_compare_exchange,
    __mulsc3,
    __divsc3,
    __muldc3,
    __divdc3,
    objc_msgSend,
    objc_msgSend_stret,
    objc_msgSend_fpret,
    objc_msgSend_fp2ret,
    objc_msgSendSuper2,
    objc_msgSendSuper2_stret,
    objc_exception_throw,
    objc_exception_rethrow,
    objc_begin_catch,
    objc_end_catch,
    objc_terminate,
};

const Function = struct {
    link: []const u8,
    f: ir.Func,
    quiet: bool,
    // What gen_unwind.sig noted.
    actions: []const gen_unwind.Action,
    chain: []const u32,
    filters: []const gen_unwind.Filter,
};
const Data = struct { link: []const u8, at: u64 };
const Fix = struct { at: u64, link: []const u8, add: i64 };
/// A register or place on the stack with what is in it.
const Held = struct { loc: u32, v: Val };

const Machine = struct {
    a: *base.Arena,
    mem: []u8,
    /// Up from the start: static data, then what `new` gave.
    low: u64 = 16,
    /// Down from the end.
    high: u64,
    arm: bool,
    apple: bool,
    syms: []const module.Sym = &.{},
    functions: base.List(Function),
    data: base.List(Data),
    fixes: base.List(Fix),
    starts: base.List(u64),
    ends: base.List([2]u64),
    /// The same for the only thread.
    thread_ends: base.List([2]u64),
    notes: base.List(i32),
    /// Blocks from `new` that are still there.
    blocks: i64 = 0,
    steps: u64 = 20_000_000,
    depth: u32 = 0,
    /// An exception: where its type, its destructor, how many handlers have it (less than 0: it was
    /// thrown again) and the address the handler gets are, in front of the object.
    flying: u64 = 0,
    selector: u32 = 0,
    /// Those that handlers have now.
    caught: base.List(u64),
    /// Every access must be aligned.
    strict: bool = false,
    /// Other names of functions and variables, and what they name.
    names: base.List([2][]const u8),

    fn init(a: *base.Arena, t: target.Target) !Machine {
        const mem = try a.take(u8, 4 << 20);
        @memset(mem, 0xaa);
        return .{
            .a = a,
            .mem = mem,
            .high = mem.len,
            .arm = t.arch == .aarch64,
            .apple = t.os == .macos,
            .functions = try .init(a, 1000),
            .data = try .init(a, 4000),
            .fixes = try .init(a, 8000),
            .starts = try .init(a, 8),
            .ends = try .init(a, 100),
            .thread_ends = try .init(a, 100),
            .notes = try .init(a, 1000),
            .caught = try .init(a, 20),
            .names = try .init(a, 20),
        };
    }

    // ---- the backend ----

    pub fn function(m: *Machine, l: *lower.Lower, _: *ir.Scratch) module.Error!void {
        // The memory of the function is used again for the next one.
        var f = l.f.*;
        f.insts = try m.kept(ir.Inst, f.insts[0..f.n]);
        f.blocks = try m.kept(ir.Block, f.blocks[0..f.nb]);
        f.extra = try m.kept(u32, f.extra[0..f.ne]);
        f.slots = try m.kept(ir.Slot, f.slots[0..f.ns]);
        // So is the text of its blobs.
        for (f.insts) |*i| if (i.op == .call and i.a == none) {
            const s = l.m.syms.at(i.aux);
            if (s.kind == .blob) s.text = try m.kept(u8, s.text);
        };
        _ = try m.functions.add(.{
            .link = l.g.link,
            .f = f,
            .quiet = l.quiet,
            .actions = try m.kept(gen_unwind.Action, l.m.actions.slice()),
            .chain = try m.kept(u32, l.m.chain.slice()),
            .filters = try m.kept(gen_unwind.Filter, l.m.filters.slice()),
        });
    }
    pub fn object(m: *Machine, _: *module.Module, x: *const module.Object) module.Error!void {
        const at = try m.room(@max(1, x.size), x.alignment);
        const to = m.mem[@intCast(at - mem_base)..][0..@intCast(x.size)];
        @memcpy(to[0..x.bytes.len], x.bytes);
        for (to[x.bytes.len..], 0..) |*b, k| b.* = if (x.width == 0) 0 else @truncate(x.fill >> @intCast(8 * (k % x.width)));
        for (x.relocs) |r| _ = try m.fixes.add(.{ .at = at + r.at, .link = r.link, .add = r.add });
        if (x.kind == .init) {
            _ = try m.starts.add(at);
        } else _ = try m.data.add(.{ .link = x.link, .at = at });
    }
    fn kept(m: *Machine, comptime T: type, xs: []const T) base.Error![]T {
        const r = try m.a.take(T, xs.len);
        @memcpy(r, xs);
        return r;
    }

    // ---- memory ----

    fn room(m: *Machine, size: u64, alignment: u64) base.Error!u64 {
        m.low = std.mem.alignForward(u64, m.low, @max(1, alignment));
        const at = m.low;
        m.low += size;
        if (m.low + (1 << 20) > m.high) return error.NoSpace;
        return mem_base + at;
    }
    fn bytes(m: *Machine, at: u64, n: u64) Failure![]u8 {
        const o = at -% mem_base;
        if (o > m.mem.len or n > m.mem.len - o) return error.BadAddress;
        return m.mem[@intCast(o)..][0..@intCast(n)];
    }
    fn load(m: *Machine, at: u64, ty: ir.Ty) Failure!Val {
        var r = kit.zero;
        @memcpy(std.mem.asBytes(&r)[0..ty.size()], try m.bytes(at, ty.size()));
        return r;
    }
    fn store(m: *Machine, at: u64, ty: ir.Ty, v: Val) Failure!void {
        @memcpy(try m.bytes(at, ty.size()), std.mem.asBytes(&v)[0..ty.size()]);
    }

    /// What the program does itself, not the machine for it.
    fn aligned(m: *const Machine, at: u64, ty: ir.Ty) Failure!void {
        if (!m.strict or at % @min(8, ty.size()) == 0) return;
        std.debug.print("an access of {d} bytes at 0x{x}\n", .{ ty.size(), at });
        return error.BadAddress;
    }

    fn address(m: *Machine, link: []const u8) Failure!u64 {
        for (m.names.slice()) |x| if (std.mem.eql(u8, x[0], link)) return m.address(x[1]);
        for (m.functions.slice(), 0..) |x, i| if (std.mem.eql(u8, x.link, link)) return code_base + 16 * i;
        for (m.data.slice()) |x| if (std.mem.eql(u8, x.link, link)) return x.at;
        const name = if (m.apple and link.len != 0) link[1..] else link;
        if (std.mem.eql(u8, name, "__dso_handle")) return mem_base;
        if (std.meta.stringToEnum(Library, name)) |x| return library_base + 16 * @as(u64, @backingInt(x));
        // Of these only the address matters.
        const objects = for ([_][]const u8{ "OBJC_EHTYPE_id", "objc_ehtype_vtable", "_objc_empty_cache", "_NSConcreteStackBlock", "_NSConcreteGlobalBlock" }) |x| {
            if (std.mem.eql(u8, name, x)) break true;
        } else false;
        if (objects or std.mem.startsWith(u8, name, "_ZTVN10__cxxabiv1") or std.mem.startsWith(u8, name, "_ZTI")) {
            const at = try m.room(64, 16);
            _ = try m.data.add(.{ .link = link, .at = at });
            return at;
        }
        std.debug.print("nobody has '{s}'\n", .{link});
        return error.NoFunction;
    }

    // ---- running ----

    /// Links, starts and runs the program.
    fn main(m: *Machine) Failure!i32 {
        return m.program() catch |e| return if (e == error.Thrown) error.Terminated else e;
    }
    fn program(m: *Machine) Failure!i32 {
        for (m.fixes.slice()) |x| try m.store(x.at, .i64, .{ try m.address(x.link) +% @as(u64, @bitCast(x.add)), 0, 0, 0 });
        for (m.starts.slice()) |x| _ = try m.call((try m.load(x, .i64))[0], &.{});
        const r = try m.call(try m.address(if (m.apple) "_main" else "main"), &.{});
        for ([_]*base.List([2]u64){ &m.thread_ends, &m.ends }) |list| while (list.len != 0) {
            list.len -= 1;
            const x = list.items[list.len];
            _ = try m.call(x[0], &.{.{ .loc = m.place(0), .v = .{ x[1], 0, 0, 0 } }});
        };
        return @bitCast(@as(u32, @truncate(r[0].v[0])));
    }

    /// Where argument `k` of a simple function is.
    fn place(m: *const Machine, k: u32) u32 {
        return Loc.gp(if (m.arm) k else ([_]u32{ 7, 6, 2, 1, 8, 9 })[k]);
    }

    fn call(m: *Machine, to: u64, args: []const Held) Failure![4]Held {
        if (to >= library_base and to < library_base + 16 * std.enums.values(Library).len) return m.library(@fromBackingInt(@as(u8, @intCast((to - library_base) / 16))), args);
        if (to < code_base or ((to - code_base) / 16) >= m.functions.len or ((to - code_base) % 16) != 0) {
            const name = for (m.data.slice()) |x| {
                if (x.at == to) break x.link;
            } else "nothing";
            std.debug.print("a call of 0x{x}, where {s} is and no function\n", .{ to, name });
            return error.NoFunction;
        }
        if (m.depth == 400) return error.TooLong;
        m.depth += 1;
        defer m.depth -= 1;
        return m.run(m.functions.at(@intCast((to - code_base) / 16)), args);
    }

    fn library(m: *Machine, x: Library, args: []const Held) Failure![4]Held {
        var a: [6]u64 = @splat(0);
        for (&a, 0..) |*v, k| for (args) |h| {
            if (h.loc == m.place(@intCast(k))) v.* = h.v[0];
        };
        var r: u64 = a[0];
        switch (x) {
            .note => _ = try m.notes.add(@bitCast(@as(u32, @truncate(a[0])))),
            ._Znwm, ._Znam, ._ZnwmSt11align_val_t, ._ZnamSt11align_val_t => {
                if (a[0] > 1 << 20) return error.NoSpace;
                m.blocks += 1;
                r = try m.room(@max(1, a[0]), if (x == ._Znwm or x == ._Znam) 16 else a[1]);
            },
            ._ZdlPv, ._ZdaPv, ._ZdlPvSt11align_val_t, ._ZdaPvSt11align_val_t => if (a[0] != 0) {
                _ = try m.bytes(a[0], 1);
                m.blocks -= 1;
            },
            .memcpy, .memmove => @memmove(try m.bytes(a[0], a[2]), try m.bytes(a[1], a[2])),
            .memset => @memset(try m.bytes(a[0], a[2]), @truncate(a[1])),
            .memcmp => {
                r = 0;
                for (try m.bytes(a[0], a[2]), try m.bytes(a[1], a[2])) |p, q| if (p != q) {
                    r = if (p < q) ~@as(u64, 0) else 1;
                    break;
                };
            },
            .strlen => {
                r = 0;
                while ((try m.bytes(a[0] + r, 1))[0] != 0) r += 1;
            },
            .abort, .__cxa_pure_virtual, .__cxa_bad_cast, .__cxa_bad_typeid => {
                std.debug.print("{s} was called\n", .{@tagName(x)});
                return error.Aborted;
            },
            .__dynamic_cast => r = try m.dynamicCast(a[0], a[1], a[2], @bitCast(a[3])),
            .__cxa_guard_acquire => r = @intFromBool((try m.bytes(a[0], 1))[0] == 0),
            .__cxa_guard_release => (try m.bytes(a[0], 1))[0] = 1,
            .__cxa_guard_abort => {},
            .__cxa_allocate_exception => {
                m.blocks += 1;
                const e = try m.room(32 + a[0], 16);
                @memset(try m.bytes(e, 32), 0);
                r = e + 32;
            },
            .__cxa_free_exception => m.blocks -= 1,
            .__cxa_throw => {
                m.flying = a[0] - 32;
                try m.store(m.flying, .i64, .{ a[1], 0, 0, 0 });
                try m.store(m.flying + 8, .i64, .{ a[2], 0, 0, 0 });
                return error.Thrown;
            },
            .__cxa_rethrow, .objc_exception_rethrow => {
                if (m.caught.len == 0) return error.Terminated;
                m.flying = m.caught.items[m.caught.len - 1];
                try m.count(m.flying, -try m.handlers(m.flying));
                return error.Thrown;
            },
            .__cxa_begin_catch, .objc_begin_catch => {
                const n = try m.handlers(a[0]);
                try m.count(a[0], if (n < 0) 1 - n else n + 1);
                if (m.caught.len == 0 or m.caught.items[m.caught.len - 1] != a[0]) _ = try m.caught.add(a[0]);
                r = try m.word(a[0] + 24);
            },
            .__cxa_end_catch, .objc_end_catch => {
                if (m.caught.len == 0) return error.BadReturn;
                const e = m.caught.items[m.caught.len - 1];
                const n = try m.handlers(e);
                const left = if (n < 0) n + 1 else n - 1;
                try m.count(e, left);
                if (left == 0) {
                    m.caught.len -= 1;
                    // One that was thrown again lives on.
                    if (n > 0) {
                        const end = try m.word(e + 8);
                        if (end != 0) _ = try m.call(end, &.{.{ .loc = m.place(0), .v = .{ e + 32, 0, 0, 0 } }});
                        m.blocks -= 1;
                    }
                }
            },
            .__cxa_get_exception_ptr => r = try m.word(a[0] + 24),
            ._Unwind_Resume => {
                m.flying = a[0];
                return error.Thrown;
            },
            ._ZSt9terminatev, .objc_terminate => return error.Terminated,
            .__cxa_atexit => {
                _ = try m.ends.add(.{ a[0], a[1] });
                r = 0;
            },
            .__cxa_thread_atexit, ._tlv_atexit => {
                _ = try m.thread_ends.add(.{ a[0], a[1] });
                r = 0;
            },
            .__cxa_throw_bad_array_new_length => {
                // Of a type that only `catch (...)` gets.
                m.blocks += 1;
                m.flying = try m.room(48, 16);
                @memset(try m.bytes(m.flying, 48), 0);
                return error.Thrown;
            },
            .__atomic_load => @memmove(try m.bytes(a[2], a[0]), try m.bytes(a[1], a[0])),
            .__atomic_store => @memmove(try m.bytes(a[1], a[0]), try m.bytes(a[2], a[0])),
            .__atomic_exchange => {
                @memmove(try m.bytes(a[3], a[0]), try m.bytes(a[1], a[0]));
                @memmove(try m.bytes(a[1], a[0]), try m.bytes(a[2], a[0]));
            },
            .__atomic_compare_exchange => {
                const there = try m.bytes(a[1], a[0]);
                const want = try m.bytes(a[2], a[0]);
                r = @intFromBool(std.mem.eql(u8, there, want));
                if (r != 0) @memmove(there, try m.bytes(a[3], a[0])) else @memmove(want, there);
            },
            .__mulsc3, .__divsc3, .__muldc3, .__divdc3 => return m.complex(x, args),
            .objc_exception_throw => {
                m.blocks += 1;
                m.flying = try m.room(48, 16);
                @memset(try m.bytes(m.flying, 48), 0);
                try m.store(m.flying, .i64, .{ of_objc, 0, 0, 0 });
                try m.store(m.flying + 32, .i64, .{ a[0], 0, 0, 0 });
                return error.Thrown;
            },
            .objc_msgSend, .objc_msgSend_fpret, .objc_msgSend_fp2ret => return m.send(0, false, args),
            .objc_msgSend_stret => return m.send(1, false, args),
            .objc_msgSendSuper2 => return m.send(0, true, args),
            .objc_msgSendSuper2_stret => return m.send(1, true, args),
        }
        return .{ .{ .loc = Loc.gp(0), .v = .{ r, 0, 0, 0 } }, empty, empty, empty };
    }
    /// In the place of the type of an exception: an object of Objective-C.
    const of_objc = 1;

    /// A message, as the runtime of Objective-C does it, from the data that objc_data.sig made.
    /// `first`: the argument with the object.
    fn send(m: *Machine, first: u32, super: bool, args: []const Held) Failure![4]Held {
        var xs: [64]Held = undefined;
        if (args.len > xs.len) return error.NoSpace;
        @memcpy(xs[0..args.len], args);
        var self: u64 = 0;
        var selector: u64 = 0;
        var class: u64 = 0;
        for (xs[0..args.len]) |*h| {
            if (h.loc == m.place(first + 1)) selector = h.v[0];
            if (h.loc != m.place(first)) continue;
            if (super) {
                class = try m.word(try m.word(h.v[0] + 8) + 8);
                h.v[0] = try m.word(h.v[0]);
            }
            self = h.v[0];
        }
        if (self == 0) return .{ .{ .loc = Loc.gp(0), .v = kit.zero }, .{ .loc = Loc.gp(if (m.arm) 1 else 2), .v = kit.zero }, .{ .loc = Loc.sse(0), .v = kit.zero }, .{ .loc = Loc.sse(1), .v = kit.zero } };
        if (!super) class = try m.word(self);
        while (class != 0) : (class = try m.word(class + 8)) {
            // Those of categories win.
            for (m.data.slice()) |x| {
                if (std.mem.indexOf(u8, x.link, "objc_category") == null) continue;
                const of = try m.word(x.at + 8);
                const list = if (of == class) try m.word(x.at + 16) else if (try m.word(of) == class) try m.word(x.at + 24) else 0;
                if (try m.methodIn(list, selector)) |f| return m.call(f, xs[0..args.len]);
            }
            if (try m.methodIn(try m.word(try m.word(class + 32) + 32), selector)) |f| return m.call(f, xs[0..args.len]);
        }
        std.debug.print("no class has the method '{s}'\n", .{try m.string(selector)});
        return error.NoFunction;
    }
    fn methodIn(m: *Machine, list: u64, selector: u64) Failure!?u64 {
        if (list == 0) return null;
        const head = try m.word(list);
        if (head & 0xffff_ffff != 24) return error.BadAddress;
        for (0..@intCast(head >> 32)) |k| {
            const at = list + 8 + 24 * k;
            if (std.mem.eql(u8, try m.string(try m.word(at)), try m.string(selector))) return try m.word(at + 16);
        }
        return null;
    }
    fn string(m: *Machine, at: u64) Failure![]const u8 {
        var n: u64 = 0;
        while ((try m.bytes(at + n, 1))[0] != 0) n += 1;
        return m.bytes(at, n);
    }

    /// Division as in school. A product is only asked for when it is no number: then it is 42 + 43i.
    fn complex(m: *Machine, x: Library, args: []const Held) [4]Held {
        const ty: ir.Ty = if (x == .__mulsc3 or x == .__divsc3) .f32 else .f64;
        var n: [4]f64 = @splat(0);
        for (&n, 0..) |*v, k| for (args) |h| {
            if (h.loc == Loc.sse(@intCast(k))) v.* = kit.toF(ty, h.v[0]);
        };
        var re: f64 = 42;
        var im: f64 = 43;
        if (x == .__divsc3 or x == .__divdc3) {
            const d = n[2] * n[2] + n[3] * n[3];
            re = (n[0] * n[2] + n[1] * n[3]) / d;
            im = (n[1] * n[2] - n[0] * n[3]) / d;
        }
        const a = kit.fromF(ty, re);
        const b = kit.fromF(ty, im);
        // Two floats share a register on x86-64.
        if (ty == .f32 and !m.arm) return .{ .{ .loc = Loc.sse(0), .v = .{ (a & 0xffff_ffff) | (b << 32), 0, 0, 0 } }, empty, empty, empty };
        return .{ .{ .loc = Loc.sse(0), .v = .{ a, 0, 0, 0 } }, .{ .loc = Loc.sse(1), .v = .{ b, 0, 0, 0 } }, empty, empty };
    }
    const empty: Held = .{ .loc = none, .v = kit.zero };

    fn word(m: *Machine, at: u64) Failure!u64 {
        return (try m.load(at, .i64))[0];
    }

    // ---- exceptions ----

    fn handlers(m: *Machine, e: u64) Failure!i64 {
        return @bitCast(try m.word(e + 16));
    }
    fn count(m: *Machine, e: u64, n: i64) Failure!void {
        return m.store(e + 16, .i64, .{ @bitCast(n), 0, 0, 0 });
    }
    /// What the personality function says about the exception and action `k` of `x`: whether it
    /// goes to the landing pad, with `selector` set.
    fn lands(m: *Machine, x: *const Function, k: u32) Failure!bool {
        const y = x.actions[k];
        for (x.chain[y.first..][0..y.n]) |f| {
            const link = x.filters[f - 1].link;
            if (link.len != 0 and !try m.matches(try m.address(link))) continue;
            if (link.len == 0) try m.store(m.flying + 24, .i64, .{ m.flying + 32, 0, 0, 0 });
            m.selector = f;
            return true;
        }
        m.selector = 0;
        return y.cleanup;
    }
    fn linkAt(m: *Machine, at: u64) []const u8 {
        for (m.data.slice()) |x| if (x.at == at) return if (m.apple) x.link[1..] else x.link;
        return "";
    }
    /// Whether a handler for type `want` gets the exception; then its address is noted.
    fn matches(m: *Machine, want: u64) Failure!bool {
        const have = try m.word(m.flying);
        const h = m.linkAt(want);
        if (have == of_objc or std.mem.startsWith(u8, h, "OBJC_EHTYPE_")) {
            if (have != of_objc or !std.mem.startsWith(u8, h, "OBJC_EHTYPE_")) return false;
            const object_ = try m.word(m.flying + 32);
            if (!std.mem.eql(u8, h, "OBJC_EHTYPE_id")) {
                const class = try m.word(want + 16);
                var c = try m.word(object_);
                while (c != 0 and c != class) c = try m.word(c + 8);
                if (c == 0) return false;
            }
            try m.store(m.flying + 24, .i64, .{ object_, 0, 0, 0 });
            return true;
        }
        const t = m.linkAt(have);
        var p = m.flying + 32;
        const pointers = std.mem.startsWith(u8, h, "_ZTIP") and std.mem.startsWith(u8, t, "_ZTIP");
        if (pointers) p = try m.word(p);
        if (want == have or (pointers and (std.mem.eql(u8, h, "_ZTIPv") or (std.mem.startsWith(u8, h, "_ZTIPK") and std.mem.eql(u8, h[6..], t[5..]))))) {
            try m.store(m.flying + 24, .i64, .{ p, 0, 0, 0 });
            return true;
        }
        var to = want;
        var from = have;
        if (pointers) {
            if (!m.isClass(want, "__pointer_type") or !m.isClass(have, "__pointer_type")) return false;
            if (try m.word(have + 16) & ~try m.word(want + 16) & 7 != 0) return false;
            to = try m.word(want + 24);
            from = try m.word(have + 24);
        }
        if (!m.isClass(from, "class_type") or !m.isClass(to, "class_type")) return false;
        var all: Objects = .{ .want = to };
        try all.walk(m, from, p, true);
        if (all.n != 1 or !all.items[0].public) return false;
        try m.store(m.flying + 24, .i64, .{ all.items[0].at, 0, 0, 0 });
        return true;
    }
    /// Whether the type information at `info` is of a class with this in its name.
    fn isClass(m: *Machine, info: u64, name: []const u8) bool {
        const table = m.word(info) catch return false;
        return std.mem.indexOf(u8, m.linkAt(table -% 16), name) != null;
    }

    /// The objects of one class inside another: where, and whether all bases on the way are public.
    const Objects = struct {
        want: u64,
        items: [16]struct { at: u64, public: bool } = undefined,
        n: usize = 0,

        fn walk(o: *Objects, m: *Machine, info: u64, at: u64, public: bool) Failure!void {
            if (info == o.want) {
                for (o.items[0..o.n]) |*x| if (x.at == at) {
                    x.public = x.public or public;
                    return;
                };
                if (o.n == o.items.len) return error.NoSpace;
                o.items[o.n] = .{ .at = at, .public = public };
                o.n += 1;
                return;
            }
            const table = try m.word(info) - 16;
            const kind = for (m.data.slice()) |x| {
                if (x.at == table) break x.link;
            } else return error.BadAddress;
            if (std.mem.indexOf(u8, kind, "__si_class") != null) return o.walk(m, try m.word(info + 16), at, public);
            if (std.mem.indexOf(u8, kind, "__vmi_class") == null) return;
            const n = try m.word(info + 16) >> 32;
            for (0..@intCast(n)) |k| {
                const flags: i64 = @bitCast(try m.word(info + 32 + 16 * k));
                var off: u64 = @bitCast(flags >> 8);
                if (flags & 1 != 0) off = try m.word(try m.word(at) +% off);
                try o.walk(m, try m.word(info + 24 + 16 * k), at +% off, public and flags & 2 != 0);
            }
        }
    };
    fn dynamicCast(m: *Machine, p: u64, from: u64, to: u64, hint: i64) Failure!u64 {
        const table = try m.word(p);
        const whole = p +% try m.word(table - 16);
        const info = try m.word(table - 8);
        var all: Objects = .{ .want = to };
        try all.walk(m, info, whole, true);
        // Down: an object of class `to` around this one.
        for (all.items[0..all.n]) |x| {
            var inside: Objects = .{ .want = from };
            try inside.walk(m, to, x.at, true);
            for (inside.items[0..inside.n]) |y| if (y.at == p and y.public) {
                if (hint >= 0 and x.at +% @as(u64, @bitCast(hint)) != p) return error.BadReturn;
                if (hint == -2) return error.BadReturn;
                return x.at;
            };
        }
        // Across: the only one, when both are public in the whole object.
        var own: Objects = .{ .want = from };
        try own.walk(m, info, whole, true);
        for (own.items[0..own.n]) |y| if (y.at == p and y.public) return if (all.n == 1 and all.items[0].public) all.items[0].at else 0;
        return 0;
    }

    /// A call as text, after which floats are joined (`Lower.callManyFloats`).
    fn joined(m: *Machine, text: []const u8, args: []const Held, info: *align(4) const ir.Call) Failure![4]Held {
        // The start of a landing pad.
        if (text.len == 0) return .{ .{ .loc = Loc.gp(0), .v = .{ m.flying, 0, 0, 0 } }, .{ .loc = Loc.gp(if (m.arm) 1 else 2), .v = .{ m.selector, 0, 0, 0 } }, empty, empty };
        for ([_][2][]const u8{ .{ "\tleaq ", "@TPOFF" }, .{ ":tprel_hi12:", ", lsl" }, .{ "\tadrp x0, ", "@TLVPPAGE" } }) |x| {
            // The address of a thread_local variable.
            const from = (std.mem.indexOf(u8, text, x[0]) orelse continue) + x[0].len;
            const to = std.mem.indexOfPos(u8, text, from, x[1]) orelse continue;
            const where = try m.address(std.mem.trim(u8, text[from..to], "\""));
            return .{ .{ .loc = Loc.gp(0), .v = .{ where, 0, 0, 0 } }, empty, empty, empty };
        }
        const has = std.mem.startsWith;
        if (has(u8, text, "\tmovq %rsp, %rax") or has(u8, text, "\tmov x0, sp")) return .{ .{ .loc = Loc.gp(0), .v = .{ mem_base + m.high, 0, 0, 0 } }, empty, empty, empty };
        if (has(u8, text, "\tmovq %rax, %rsp") or has(u8, text, "\tmov sp, x0")) {
            m.high = args[0].v[0] - mem_base;
            return .{ empty, empty, empty, empty };
        }
        if (std.mem.indexOf(u8, text, "@OUT@") != null) {
            // Memory of the stack.
            const n = args[0].v[0];
            if (n > m.high - m.low or m.high - n < m.low + (1 << 16)) return error.NoSpace;
            m.high -= n;
            @memset(m.mem[@intCast(m.high)..][0..@intCast(n)], 0xaa);
            return .{ .{ .loc = Loc.gp(0), .v = .{ mem_base + m.high, 0, 0, 0 } }, empty, empty, empty };
        }
        var lines = std.mem.splitScalar(u8, text, '\n');
        const first = lines.next().?;
        var to: u64 = 0;
        if (std.mem.startsWith(u8, first, "\tbl ")) {
            to = try m.address(first[4..]);
        } else if (std.mem.eql(u8, first, "\tblr x15")) {
            for (args) |h| if (h.loc == Loc.gp(15)) {
                to = h.v[0];
            };
        } else {
            return Asm.run(m, text, args, info);
        }
        const xs = try m.call(to, args);
        var v: [4]Val = @splat(kit.zero);
        for (xs) |h| for (&v, 0..) |*x, k| {
            if (h.loc == Loc.sse(@intCast(k))) x.* = h.v;
        };
        while (lines.next()) |s| {
            // `ins v0.s[1], v1.s[0]`
            if (s.len == 21 and std.mem.startsWith(u8, s, "\tins v")) {
                const size: usize = if (s[8] == 's') 4 else 8;
                const from = v[s[15] - '0'];
                @memcpy(std.mem.asBytes(&v[s[6] - '0'])[size * (s[10] - '0') ..][0..size], std.mem.asBytes(&from)[0..size]);
            } else if (std.mem.eql(u8, s, "\tmov v1.16b, v2.16b")) {
                v[1] = v[2];
            } else if (s.len != 0) return error.Unsupported;
        }
        return .{ .{ .loc = Loc.sse(0), .v = v[0] }, .{ .loc = Loc.sse(1), .v = v[1] }, empty, empty };
    }

    fn run(m: *Machine, fun: *const Function, args: []const Held) Failure![4]Held {
        const f = &fun.f;
        const mark = m.a.pos;
        const high = m.high;
        defer {
            m.a.pos = mark;
            m.high = high;
        }
        const val = try m.a.fill(Val, f.n, kit.zero);
        const tmp = try m.a.fill(Val, f.n, kit.zero);
        // The caller's words above the frame pointer, then the slots.
        var stack: u64 = 0;
        for (args) |h| {
            const loc: Loc = @bitCast(h.loc);
            if (loc.kind == .stack) stack = @max(stack, @as(u64, loc.n) + 16);
        }
        m.high = std.mem.alignBackward(u64, m.high - stack - 32, 128);
        const fp = mem_base + m.high;
        for (args) |h| {
            const loc: Loc = @bitCast(h.loc);
            if (loc.kind == .stack) try m.store(fp + 16 + loc.n, .i64, h.v);
        }
        const at = try m.a.take(u64, f.ns);
        for (f.slots[0..f.ns], at) |x, *o| {
            m.high = std.mem.alignBackward(u64, m.high - x.size, @as(u64, 1) << @intCast(x.log2_align));
            o.* = mem_base + m.high;
        }
        if (m.high < m.low + (1 << 16)) return error.NoSpace;
        // What nobody wrote is not zero.
        @memset(m.mem[@intCast(m.high)..@intCast(fp - mem_base)], 0xaa);
        return m.steps_of(fun, args, val, tmp, at, fp) catch |e| {
            if (e != error.Thrown and e != error.Terminated) std.debug.print("  in {s}\n", .{fun.link});
            return e;
        };
    }

    fn reach(m: *Machine, i: *const ir.Inst, to: u64, args: []const Held, info: *align(4) const ir.Call) Failure![4]Held {
        if (i.a != none) return m.call(to, args);
        const s = m.syms[i.aux];
        return if (s.kind == .blob) m.joined(s.text, args, info) else m.call(try m.address(s.link), args);
    }

    fn steps_of(m: *Machine, fun: *const Function, args: []const Held, val: []Val, tmp: []Val, at: []const u64, fp: u64) Failure![4]Held {
        const f = &fun.f;
        var b: u32 = 0;
        var from: u32 = none;
        while (true) {
            var v = f.blocks[b].first;
            if (from != none) {
                // All phis at once.
                var k: usize = 0;
                for (f.preds(b), 0..) |p, i| if (p == from) {
                    k = i;
                };
                while (v != none and f.insts[v].op == .phi) : (v = f.insts[v].next) tmp[v] = val[f.inputs(v)[k]];
                v = f.blocks[b].first;
                while (v != none and f.insts[v].op == .phi) : (v = f.insts[v].next) val[v] = tmp[v];
            }
            from = b;
            next: while (true) : (v = f.insts[v].next) {
                if (v == none) return error.BadReturn;
                if (m.steps == 0) return error.TooLong;
                m.steps -= 1;
                const i = &f.insts[v];
                const a = if (i.a != none) val[i.a] else kit.zero;
                const y: Val = if (i.b != none) val[i.b] else if (i.ty == .void) kit.zero else kit.mask(.{ @bitCast(i.imm), @bitCast(i.imm), 0, 0 }, i.ty);
                const c = if (i.c != none) val[i.c] else kit.zero;
                const where = a[0] +% (if (i.b != none) val[i.b][0] << @intCast(i.scale) else 0) +% @as(u64, @bitCast(i.imm));
                var r = kit.zero;
                switch (i.op) {
                    .nop, .phi, .fence => continue,
                    .param => {
                        const loc: Loc = @bitCast(i.aux);
                        if (loc.kind == .stack) r = try m.load(fp + 16 + loc.n, i.ty) else for (args) |h| if (h.loc == i.aux) {
                            r = h.v;
                        };
                    },
                    .iconst => r = y,
                    .sym => {
                        const s = m.syms[i.aux];
                        if (s.kind == .blob) return error.Unsupported;
                        r[0] = try m.address(s.link) +% @as(u64, @bitCast(i.imm));
                    },
                    .slot => r[0] = at[i.aux] +% @as(u64, @bitCast(i.imm)),
                    .frame => r[0] = if (i.imm == 1) fp else 0,
                    .icmp => r[0] = @intFromBool(i.cc.eval(@bitCast(a[0]), @bitCast(y[0]), i.ty.bits())),
                    .fcmp => r[0] = @intFromBool(kit.fcompare(i.cc, kit.toF(i.ty, a[0]), kit.toF(i.ty, y[0]))),
                    .select => r = if (@as(u8, @truncate(a[0])) != 0) y else c,
                    .mask => r = kit.maskOf(i.cc, i.ty, a, y),
                    .blend => r = kit.blend(a, y, c),
                    .machine => r[0..2].* = try kit.vector_sim.run(i.imm, i.scale, .{ a[0..2].*, if (i.b != none) y[0..2].* else .{ 0, 0 }, c[0..2].* }),
                    // mem2reg.sig reads an element of a vector like this.
                    .extract => r[0] = kit.lane(a, i.from.elem(), @intCast(i.imm)),
                    .splat => for (0..i.ty.lanes()) |k| kit.put(&r, i.ty.elem(), @intCast(k), a[0]),
                    .zext => r = kit.mask(a, i.from),
                    .sext => r[0] = @bitCast(ir.signExtend(@bitCast(a[0]), i.from.bits())),
                    .trunc, .bitcast, .copy => r = a,
                    .sitofp => {
                        const n = ir.signExtend(@bitCast(a[0]), i.from.bits());
                        r[0] = if (i.ty == .f32) @as(u32, @bitCast(@as(f32, @floatFromInt(n)))) else @bitCast(@as(f64, @floatFromInt(n)));
                    },
                    .fptosi => r[0] = kit.toInt(i.ty, kit.toF(i.from, a[0]), m.arm),
                    .fpext, .fptrunc => r[0] = kit.fromF(i.ty, kit.toF(i.from, a[0])),
                    .load => {
                        try m.aligned(where, i.ty);
                        r = try m.load(where, i.ty);
                    },
                    .lea => r[0] = where,
                    .swap, .fetchadd, .cas => {
                        r = try m.load(a[0], i.ty);
                        switch (i.op) {
                            .swap => try m.store(a[0], i.ty, c),
                            .fetchadd => try m.store(a[0], i.ty, .{ r[0] +% c[0], 0, 0, 0 }),
                            else => if (kit.mask(c, i.ty)[0] == r[0]) try m.store(a[0], i.ty, y),
                        }
                    },
                    .store => {
                        try m.aligned(where, i.ty);
                        try m.store(where, i.ty, c);
                        continue;
                    },
                    .memcpy, .memmove, .memset => {
                        const n: u64 = if (i.c != none) c[0] else @bitCast(i.imm);
                        const to = try m.bytes(a[0], n);
                        if (i.op == .memset) @memset(to, @truncate(val[i.b][0])) else @memmove(to, try m.bytes(val[i.b][0], n));
                        continue;
                    },
                    .call => {
                        const list = f.args(v);
                        var held: [160]Held = undefined;
                        if (list.len / 2 > held.len) return error.NoSpace;
                        for (0..list.len / 2) |k| held[k] = .{ .loc = list[2 * k + 1], .v = kit.mask(val[list[2 * k]], f.typeOf(list[2 * k])) };
                        const given = held[0 .. list.len / 2];
                        const x = m.reach(i, a[0], given, f.call(v)) catch |e| {
                            if (e != error.Thrown) return e;
                            if (f.guarded(b) != v) return if (fun.quiet) error.Terminated else e;
                            if (!try m.lands(fun, f.insts[f.term(b)].aux)) return e;
                            b = f.blocks[b].succ[1];
                            break :next;
                        };
                        for (x) |h| {
                            if (f.call(v).ret[0] != none and h.loc == f.call(v).ret[0]) r = h.v;
                        }
                        // The other results stand right behind the call.
                        var other = i.next;
                        while (other != none and f.insts[other].op == .callres) : (other = f.insts[other].next) {
                            const loc = f.call(v).place(1 + @as(usize, @intCast(f.insts[other].imm)));
                            for (x) |h| {
                                if (h.loc == loc) tmp[other] = h.v;
                            }
                        }
                        if (i.ty == .void) continue;
                    },
                    .callres => r = tmp[v],
                    .br, .invoke => {
                        b = f.blocks[b].succ[0];
                        break :next;
                    },
                    .cbr => {
                        b = f.blocks[b].succ[if (@as(u8, @truncate(a[0])) != 0) 0 else 1];
                        break :next;
                    },
                    .table => {
                        const list = f.entries(v);
                        const at_ = kit.mask(a, i.ty)[0];
                        b = f.succs(b)[if (at_ < list.len) list[@intCast(at_)] else 0];
                        break :next;
                    },
                    .ret => {
                        const rs = f.rets(v);
                        var out: [4]Held = @splat(empty);
                        if (i.imm == 2) {
                            // The last pair is where it goes on.
                            const n = rs.len / 2 - 1;
                            for (out[0..n], 0..) |*o, k| o.* = .{ .loc = rs[2 * k + 1], .v = val[rs[2 * k]] };
                            return m.call(val[rs[2 * n]][0], out[0..n]);
                        }
                        for (0..rs.len / 2) |k| out[k] = .{ .loc = rs[2 * k + 1], .v = kit.mask(val[rs[2 * k]], f.typeOf(rs[2 * k])) };
                        return out;
                    },
                    .unreach, .trap => return error.Trap,
                    else => r = kit.alu(i.op, i.ty, a, y, c) catch |e| {
                        if (e == error.Unsupported) std.debug.print("the machine has no {s}\n", .{@tagName(i.op)});
                        return e;
                    },
                }
                val[v] = if (i.op == .icmp or i.op == .fcmp) r else kit.mask(r, i.ty);
            }
        }
    }
};

/// Runs the few instructions that the tests of inline assembly have, and holds the code to the
/// registers it said it writes.
const Asm = struct {
    m: *Machine,
    gp: [32]u64 = @splat(0xdead_beef_dead_beef),
    v: [32]Val = @splat(@splat(0xdead_beef_dead_beef)),
    wrote_gp: u32 = 0,
    wrote_v: u32 = 0,
    /// The x87 stack: numbers of 64 bits are enough here.
    st: [8]f64 = undefined,
    depth: u32 = 0,

    const Reg = struct { n: u8, size: u8, vector: bool = false };
    const Operand = union(enum) { imm: u64, reg: Reg, mem: u64 };

    fn run(m: *Machine, text: []const u8, args: []const Held, info: *align(4) const ir.Call) Failure![4]Held {
        var x: Asm = .{ .m = m };
        // What has no register is at the stack pointer.
        const high = m.high;
        defer m.high = high;
        m.high = std.mem.alignBackward(u64, m.high - info.stack_size, 16);
        if (!m.arm) x.gp[4] = mem_base + m.high;
        for (args) |h| {
            const loc: Loc = @bitCast(h.loc);
            switch (loc.kind) {
                .gp => x.gp[loc.n] = h.v[0],
                .stack => try m.store(mem_base + m.high + loc.n, .i64, h.v),
                else => x.v[loc.n] = h.v,
            }
        }
        var lines = std.mem.tokenizeAny(u8, text, "\n;");
        // The label that is jumped to: forwards.
        var target_label: ?[]const u8 = null;
        while (lines.next()) |line| {
            var s = std.mem.trim(u8, line, " \t");
            if (std.mem.indexOfScalar(u8, s, ':')) |k| if (std.fmt.parseInt(u32, s[0..k], 10)) |_| {
                if (target_label) |t| if (std.mem.eql(u8, t, s[0..k])) {
                    target_label = null;
                };
                s = std.mem.trim(u8, s[k + 1 ..], " \t");
            } else |_| {};
            if (target_label != null) continue;
            if (std.mem.cutPrefix(u8, s, if (m.arm) "b " else "jmp ")) |to| {
                target_label = to[0 .. to.len - 1];
                continue;
            }
            if (s.len == 0 or s[0] == '#' or std.mem.startsWith(u8, s, "//")) continue;
            x.step(s) catch |e| {
                std.debug.print("the machine does not know '{s}' of: {s}\n", .{ s, text });
                return e;
            };
        }
        if (target_label != null or x.depth != 0) {
            std.debug.print("a jump to nowhere, or something is left on the x87 stack: {s}\n", .{text});
            return error.Unsupported;
        }
        // The text may use the frame pointer if it gives that its value back.
        if (!m.arm and x.gp[5] == 0xdead_beef_dead_beef) x.wrote_gp &= ~@as(u32, 1 << 5);
        if (x.wrote_gp & ~info.gp_clobber != 0 or x.wrote_v & ~info.sse_clobber != 0) {
            std.debug.print("a register is written that the code does not name: {s}\n", .{text});
            return error.BadRegister;
        }
        var out: [4]Held = @splat(Machine.empty);
        for (info.ret, 0..) |r, k| if (r != none) {
            const loc: Loc = @bitCast(r);
            out[k] = .{ .loc = r, .v = if (loc.kind == .gp) .{ x.gp[loc.n], 0, 0, 0 } else x.v[loc.n] };
        };
        return out;
    }

    fn step(x: *Asm, s: []const u8) Failure!void {
        const end = std.mem.indexOfAny(u8, s, " \t") orelse s.len;
        const word = s[0..end];
        if (!x.m.arm and word[0] == 'f') return x.float(word, std.mem.trim(u8, s[end..], " \t"));
        var ops: [3]Operand = undefined;
        var n: usize = 0;
        // Commas inside of brackets do not count.
        var depth: u32 = 0;
        var from = end;
        for (s[end..], end..) |c, k| switch (c) {
            '(', '[' => depth += 1,
            ')', ']' => depth -= 1,
            ',' => if (depth == 0) {
                if (n == 2) return error.Unsupported;
                ops[n] = try x.operand(s[from..k]);
                n += 1;
                from = k + 1;
            },
            else => {},
        };
        if (std.mem.trim(u8, s[from..], " \t").len != 0) {
            ops[n] = try x.operand(s[from..]);
            n += 1;
        }
        if (std.mem.eql(u8, word, "nop") or std.mem.startsWith(u8, word, "prefetch") or std.mem.eql(u8, word, "prfm")) return;
        if (n < 2) return error.Unsupported;
        if (x.m.arm) {
            if (ops[0] != .reg) return error.Unsupported;
            const size = ops[0].reg.size;
            if (std.mem.eql(u8, word, "str")) return x.write(ops[1], size, try x.read(ops[0], size));
            const a = try x.read(ops[1], size);
            if (n == 2) {
                if (!std.mem.eql(u8, word, "mov") and !std.mem.eql(u8, word, "ldr")) return error.Unsupported;
                return x.write(ops[0], size, a);
            }
            const b = try x.read(ops[2], size);
            return x.write(ops[0], size, .{ try calc(word, a[0], b[0]), 0, 0, 0 });
        }
        if (n != 2) return error.Unsupported;
        if (std.mem.eql(u8, word, "movups") or std.mem.eql(u8, word, "movaps")) return x.write(ops[1], 16, try x.read(ops[0], 16));
        for ([_][]const u8{ "bsr", "bsf" }) |name| {
            const rest = std.mem.cutPrefix(u8, word, name) orelse continue;
            const size: u8 = if (std.mem.eql(u8, rest, "l")) 4 else if (std.mem.eql(u8, rest, "q")) 8 else return error.Unsupported;
            const a = (try x.read(ops[0], size))[0];
            // Of 0 the result is not known: something that no code may count on.
            if (a == 0) return x.write(ops[1], size, .{ 0x5a5a5a5a, 0, 0, 0 });
            const bit: u64 = if (name[2] == 'r') 63 - @as(u64, @clz(a)) else @ctz(a);
            return x.write(ops[1], size, .{ bit, 0, 0, 0 });
        }
        for ([_][]const u8{ "mov", "add", "sub", "and", "xor", "xchg", "or" }) |name| {
            const rest = std.mem.cutPrefix(u8, word, name) orelse continue;
            const size: u8 = if (ops[1] == .reg) ops[1].reg.size else if (ops[0] == .reg) ops[0].reg.size else if (rest.len == 0) return error.Unsupported else switch (rest[0]) {
                'b' => 1,
                'w' => 2,
                'l' => 4,
                'q' => 8,
                else => return error.Unsupported,
            };
            const a = try x.read(ops[0], size);
            const b = try x.read(ops[1], size);
            if (std.mem.eql(u8, name, "xchg")) try x.write(ops[0], size, b);
            if (std.mem.eql(u8, name, "xchg") or std.mem.eql(u8, name, "mov")) return x.write(ops[1], size, a);
            return x.write(ops[1], size, .{ try calc(name, b[0], a[0]), 0, 0, 0 });
        }
        return error.Unsupported;
    }
    fn float(x: *Asm, word: []const u8, rest: []const u8) Failure!void {
        if (std.mem.eql(u8, word, "fldl") or std.mem.eql(u8, word, "flds") or std.mem.eql(u8, word, "fld")) {
            if (x.depth == x.st.len) return error.Unsupported;
            x.st[x.depth] = if (word.len == 3) try x.place(rest) else if (word[3] == 'l') @bitCast((try x.read(try x.operand(rest), 8))[0]) else @as(f32, @bitCast(@as(u32, @truncate((try x.read(try x.operand(rest), 4))[0]))));
            x.depth += 1;
            return;
        }
        if (x.depth == 0) return error.Unsupported;
        const top = &x.st[x.depth - 1];
        if (std.mem.eql(u8, word, "fchs")) {
            top.* = -top.*;
            return;
        }
        if (std.mem.eql(u8, word, "fadd") or std.mem.eql(u8, word, "fsub")) {
            const from = std.mem.cutSuffix(u8, rest, ", %st") orelse return error.Unsupported;
            const b = try x.place(from);
            top.* = if (word[1] == 'a') top.* + b else top.* - b;
            return;
        }
        if (std.mem.eql(u8, word, "fstpl")) {
            try x.write(try x.operand(rest), 8, .{ @bitCast(top.*), 0, 0, 0 });
        } else if (std.mem.eql(u8, word, "fsubp")) {
            if (x.depth < 2) return error.Unsupported;
            x.st[x.depth - 2] = top.* - x.st[x.depth - 2];
        } else if (!std.mem.eql(u8, word, "fstp") or !std.mem.eql(u8, rest, "%st(0)")) return error.Unsupported;
        x.depth -= 1;
    }
    /// The number at `%st(n)`.
    fn place(x: *const Asm, name: []const u8) Failure!f64 {
        const n: u32 = if (std.mem.eql(u8, name, "%st")) 0 else if (name.len == 6 and std.mem.startsWith(u8, name, "%st(")) name[4] -% '0' else return error.Unsupported;
        return if (n < x.depth) x.st[x.depth - 1 - n] else error.Unsupported;
    }
    fn calc(word: []const u8, a: u64, b: u64) Failure!u64 {
        if (std.mem.eql(u8, word, "add")) return a +% b;
        if (std.mem.eql(u8, word, "sub")) return a -% b;
        if (std.mem.eql(u8, word, "and")) return a & b;
        if (std.mem.eql(u8, word, "or")) return a | b;
        if (std.mem.eql(u8, word, "xor") or std.mem.eql(u8, word, "eor")) return a ^ b;
        return error.Unsupported;
    }

    fn operand(x: *Asm, text: []const u8) Failure!Operand {
        const s = std.mem.trim(u8, text, " \t");
        if (s.len == 0) return error.Unsupported;
        if (x.m.arm and s[0] >= '0' and s[0] <= '9') return .{ .imm = std.fmt.parseInt(u64, s, 0) catch return error.Unsupported };
        if (s[0] == '$' or s[0] == '#') return .{ .imm = @bitCast(std.fmt.parseInt(i64, s[1..], 0) catch return error.Unsupported) };
        if (x.m.arm) {
            if (s[0] != '[') return .{ .reg = reg(true, s) orelse return error.Unsupported };
            // `[x3]` or `[x3, #32]`
            const inside = s[1 .. s.len - 1];
            const comma = std.mem.indexOf(u8, inside, ", #") orelse inside.len;
            const r = reg(true, inside[0..comma]) orelse return error.Unsupported;
            const off: i64 = if (comma == inside.len) 0 else std.fmt.parseInt(i64, inside[comma + 3 ..], 0) catch return error.Unsupported;
            return .{ .mem = x.gp[r.n] +% @as(u64, @bitCast(off)) };
        }
        if (s[0] == '%') return .{ .reg = reg(false, s[1..]) orelse return error.Unsupported };
        const open = std.mem.indexOf(u8, s, "(%") orelse return error.Unsupported;
        const off: i64 = if (open == 0) 0 else std.fmt.parseInt(i64, s[0..open], 0) catch return error.Unsupported;
        const r = reg(false, s[open + 2 .. s.len - 1]) orelse return error.Unsupported;
        return .{ .mem = x.gp[r.n] +% @as(u64, @bitCast(off)) };
    }
    fn reg(arm: bool, name: []const u8) ?Reg {
        if (name.len < 2) return null;
        if (arm) {
            const n = std.fmt.parseInt(u8, name[1..], 10) catch return null;
            if (n > 31) return null;
            return switch (name[0]) {
                'x' => .{ .n = n, .size = 8 },
                'w' => .{ .n = n, .size = 4 },
                'q' => .{ .n = n, .size = 16, .vector = true },
                'd' => .{ .n = n, .size = 8, .vector = true },
                's' => .{ .n = n, .size = 4, .vector = true },
                else => null,
            };
        }
        if (std.mem.cutPrefix(u8, name, "xmm")) |k| return .{ .n = std.fmt.parseInt(u8, k, 10) catch return null, .size = 16, .vector = true };
        for ([_][]const u8{ "ax", "cx", "dx", "bx", "sp", "bp", "si", "di" }, 0..) |w, k| {
            const n: u8 = @intCast(k);
            if (std.mem.eql(u8, name, w)) return .{ .n = n, .size = 2 };
            if (name.len == 3 and std.mem.eql(u8, name[1..], w)) return .{ .n = n, .size = if (name[0] == 'r') 8 else 4 };
            if (k < 4 and name.len == 2 and name[0] == w[0] and name[1] == 'l') return .{ .n = n, .size = 1 };
            if (k >= 4 and name.len == 3 and name[2] == 'l' and std.mem.eql(u8, name[0..2], w)) return .{ .n = n, .size = 1 };
        }
        if (name[0] != 'r') return null;
        const size: u8 = switch (name[name.len - 1]) {
            'd' => 4,
            'w' => 2,
            'b' => 1,
            else => 8,
        };
        const digits = name[1 .. name.len - @intFromBool(size != 8)];
        return .{ .n = std.fmt.parseInt(u8, digits, 10) catch return null, .size = size };
    }
    fn typeOf(size: u8) ir.Ty {
        return if (size == 16) .v2i64 else .int(size);
    }
    fn read(x: *Asm, o: Operand, size: u8) Failure!Val {
        return switch (o) {
            .imm => |n| .{ n, 0, 0, 0 },
            .reg => |r| if (r.vector) x.v[r.n] else kit.mask(.{ x.gp[r.n], 0, 0, 0 }, typeOf(size)),
            .mem => |at| x.m.load(at, typeOf(size)),
        };
    }
    fn write(x: *Asm, o: Operand, size: u8, v: Val) Failure!void {
        switch (o) {
            .imm => return error.Unsupported,
            .mem => |at| try x.m.store(at, typeOf(size), v),
            .reg => |r| {
                const bit = @as(u32, 1) << @intCast(r.n);
                if (r.vector) {
                    x.wrote_v |= bit;
                    x.v[r.n] = kit.mask(v, typeOf(size));
                    return;
                }
                x.wrote_gp |= bit;
                // Four bytes clear the rest, fewer keep it.
                const new = kit.mask(v, typeOf(size))[0];
                x.gp[r.n] = if (size >= 4) new else (x.gp[r.n] & ~((@as(u64, 1) << @intCast(8 * @as(u32, size))) - 1)) | new;
            },
        }
    }
};

const Setting = struct { t: target.Target, optimize: bool, cpu: ?*const cpu.Cpu = null, x86: opt.x86_lower.Set = .{} };
const settings = [_]Setting{
    .{ .t = .{}, .optimize = false },
    .{ .t = .{}, .optimize = true },
    .{ .t = .{ .arch = .aarch64 }, .optimize = false },
    .{ .t = .{ .arch = .aarch64, .os = .macos }, .optimize = false },
};

const Outcome = struct {
    arena: base.Arena,
    bench: testkit.Bench,
    u: unit.Unit,
    p: parser.Parser,
    m: module.Module,
    machine: Machine,

    /// Reads the program and makes its code. False: it has errors.
    fn compile(x: *Outcome, src: []const u8, s: Setting) !bool {
        x.arena = .{ .mem = &testkit.memory };
        var options: pp.Options = .{ .tables = true };
        options.features = language;
        options.features.x86 = s.t.arch == .x86_64;
        const o = &options.features;
        // Their programs need the macros of the language and the target: `__block`, `__APPLE__`.
        if (o.c or o.objc or o.blocks) {
            var w: std.Io.Writer = .fixed(try x.arena.take(u8, 1 << 15));
            try target.predefined(s.t, o.*, &w);
            options.predefined = w.buffered();
        }
        try x.bench.setup(&x.arena, &.{.{ "main.cc", src }}, options);
        try x.bench.p.run("main.cc");
        x.u = try .init(&x.arena, &x.bench.symbols, &x.bench.log, s.t, options.features, x.bench.p.out.slice(), .small);
        x.u.lines = &x.bench.p;
        x.p = try .init(&x.arena, &x.u);
        try decls.translationUnit(&x.p);
        if (x.bench.log.errors != 0) return false;
        x.machine = try .init(&x.arena, s.t);
        x.machine.strict = o.strict_align;
        // `small`: no vectors, which the machine does not have.
        const mem = try x.arena.take(u128, (12 << 20) / 16);
        const inlining = try x.arena.take(u128, (2 << 20) / 16);
        x.m = try .init(&x.arena, &x.p, .{ .o = .{ .optimize = s.optimize, .small = true, .strict_align = o.strict_align }, .mem = std.mem.sliceAsBytes(mem), .path = "main.cc", .caps = .small, .cpu = s.cpu, .x86 = s.x86, .features = if (s.x86.bits != 0) s.x86.generator() else .{}, .inlining = std.mem.sliceAsBytes(inlining) });
        x.m.out = outcome_text;
        x.m.run(&x.machine) catch |e| {
            if (e != error.Invalid) return e;
            return false;
        };
        x.machine.syms = x.m.syms.slice();
        for (x.m.globals.slice()) |*g| if (g.needed) if (g.alias) |to| {
            _ = try x.machine.names.add(.{ g.link, try x.m.kept(to) });
        };
        return true;
    }
    fn print(x: *Outcome) void {
        // An error that was found while errors were not wanted must not come this far.
        if (x.bench.log.list.len == 0) std.debug.print("it was refused without a message\n", .{});
        for (x.bench.log.list.slice()) |e| {
            var buf: [512]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buf);
            base.Log.write(e, &x.bench.symbols, &w) catch {};
            std.debug.print("line {d}: {s}\n", .{ x.bench.p.where(e.loc).line, w.buffered() });
        }
    }
};

/// Too large for the stack of a test.
var outcome: Outcome = undefined;
/// Where text goes that only an assembler reads.
var outcome_text: ?*std.Io.Writer = null;

/// Of the programs that are compiled next.
var language: features.Options = .{};

/// The same as `runs` with another standard.
pub fn runsAs(version: u8, src: []const u8, notes: []const i32) !void {
    return runsIn(.{ .standard = version }, src, notes);
}
/// In another language: C, Objective-C.
pub fn runsIn(o: features.Options, src: []const u8, notes: []const i32) !void {
    language = o;
    defer language = .{};
    return runs(src, notes);
}
/// On a processor where every access has to be aligned.
pub fn runsStrict(o: features.Options, src: []const u8, notes: []const i32) !void {
    language = o;
    language.strict_align = true;
    defer language = .{};
    return runs(src, notes);
}
/// How many warnings there were about the program that was compiled last.
pub fn warned() usize {
    return outcome.bench.log.list.len;
}
/// It is compiled, without and with the optimizer, and `part` is in the text for the assembler.
pub fn writes(o: features.Options, src: []const u8, part: []const u8) !void {
    language = o;
    defer language = .{};
    var buf: [1 << 14]u8 = undefined;
    for (settings[0..2]) |s| {
        var w: std.Io.Writer = .fixed(&buf);
        outcome_text = &w;
        defer outcome_text = null;
        if (!try outcome.compile(src, s)) {
            outcome.print();
            return error.TestUnexpectedResult;
        }
        try outcome.m.finishText();
        if (std.mem.indexOf(u8, w.buffered(), part) != null) continue;
        // The code of functions goes to the machine; only what is text in it can be looked at.
        const found = for (outcome.machine.syms) |y| {
            if (y.kind == .blob and std.mem.indexOf(u8, y.text, part) != null) break true;
        } else false;
        if (found) continue;
        std.debug.print("not found: {s}\nin: {s}\n", .{ part, w.buffered() });
        return error.TestUnexpectedResult;
    }
}
/// No function of its own is made of `link`, without and with the optimizer.
pub fn copiedAway(o: features.Options, src: []const u8, link: []const u8) !void {
    language = o;
    defer language = .{};
    for (settings[0..2]) |s| {
        if (!try outcome.compile(src, s)) {
            outcome.print();
            return error.TestUnexpectedResult;
        }
        for (outcome.machine.functions.slice()) |*y| if (std.mem.eql(u8, y.link, link)) {
            std.debug.print("'{s}' was made{s}\n", .{ link, if (s.optimize) ", optimized" else "" });
            return error.TestUnexpectedResult;
        };
        try std.testing.expectEqual(0, try outcome.machine.main());
    }
}
pub fn refusedIn(o: features.Options, src: []const u8, part: []const u8) !void {
    language = o;
    defer language = .{};
    return refused(src, part);
}

/// `main` returns 0, all memory was given back, and these are the notes.
pub fn runs(src: []const u8, notes: []const i32) !void {
    return runsOn(src, notes, null);
}
/// Only for macOS, on both processors.
pub fn runsOnApple(o: features.Options, src: []const u8, notes: []const i32) !void {
    language = o;
    defer language = .{};
    return runsWith(src, notes, null, &.{
        .{ .t = .{ .os = .macos }, .optimize = false },
        .{ .t = .{ .os = .macos }, .optimize = true },
        .{ .t = .{ .arch = .aarch64, .os = .macos }, .optimize = false },
    });
}
/// It is refused there with this in the message.
pub fn refusedOnApple(o: features.Options, src: []const u8, part: []const u8) !void {
    language = o;
    defer language = .{};
    return refusedAt(src, part, .{ .t = .{ .os = .macos }, .optimize = false });
}
/// `arch`: only there.
pub fn runsOn(src: []const u8, notes: []const i32, arch: ?target.Target.Arch) !void {
    return runsWith(src, notes, arch, &settings);
}
fn runsWith(src: []const u8, notes: []const i32, arch: ?target.Target.Arch, list: []const Setting) !void {
    for (list) |s| {
        if (arch != null and s.t.arch != arch.?) continue;
        errdefer std.debug.print("for {s} {s}{s}, the source:\n{s}\n", .{ @tagName(s.t.arch), @tagName(s.t.os), if (s.optimize) ", optimized" else "", src });
        const x = &outcome;
        if (!try x.compile(src, s)) {
            x.print();
            return error.TestUnexpectedResult;
        }
        const status = try x.machine.main();
        if (status != 0) {
            std.debug.print("main returned {d}\n", .{status});
            return error.TestExpectedEqual;
        }
        try std.testing.expectEqualSlices(i32, notes, x.machine.notes.slice());
        try std.testing.expectEqual(0, x.machine.blocks);
    }
}

/// The program ends by std::terminate, after these notes.
fn terminates(src: []const u8, notes: []const i32) !void {
    for (settings) |s| {
        errdefer std.debug.print("for {s} {s}{s}, the source:\n{s}\n", .{ @tagName(s.t.arch), @tagName(s.t.os), if (s.optimize) ", optimized" else "", src });
        const x = &outcome;
        if (!try x.compile(src, s)) {
            x.print();
            return error.TestUnexpectedResult;
        }
        try std.testing.expectError(error.Terminated, x.machine.main());
        try std.testing.expectEqualSlices(i32, notes, x.machine.notes.slice());
    }
}

/// PowerPC: what `compiles` has as `long double`.
pub var long_doubles: enum { short, twin, ieee } = .short;
/// The code is made for another processor, with the calls of `abi`; nobody runs it.
pub fn compiles(src: []const u8, arch: target.Target.Arch, abi: opt.cabi.Abi, first: u8) !void {
    errdefer std.debug.print("for {s}, the source:\n{s}\n", .{ @tagName(arch), src });
    const S = struct {
        fn halves(_: *anyopaque, _: *module.Module) module.Error!ir.Halves {
            return error.Unsupported;
        }
        fn threadLocal(_: *anyopaque, _: *module.Module, _: []const u8, _: cpu.Model) module.Error!cpu.Tls {
            return error.Unsupported;
        }
    };
    var nothing: u8 = 0;
    const facts: cpu.Cpu = .{
        .abi = abi,
        .first = first,
        .clobbers = .{ .gp = 0xffff, .sse = 0xffff },
        .stack_align = 16,
        .vectors = abi == .elfv2 or abi == .elfv1 or abi == .s390x,
        .has_base = false,
        .get_stack = "",
        .set_stack = "",
        .end_stack = "",
        .allocate = "",
        .ctx = &nothing,
        .halves = S.halves,
        .threadLocal = S.threadLocal,
    };
    const x = &outcome;
    // As the GNU library has it: two of `double`, or the one of IEEE.
    if (!try x.compile(src, .{ .t = .{ .arch = arch, .long_double = if (arch.isPpc() and long_doubles != .short) 128 else 0, .ieee_long_double = long_doubles == .ieee, .elfv1 = abi == .elfv1 }, .optimize = false, .cpu = &facts })) {
        x.print();
        return error.TestUnexpectedResult;
    }
}

/// The features `names`, as in `target("...")`, over those that every x86-64 has.
fn setOf(names: []const u8) !opt.x86_lower.Set {
    var s: opt.x86_lower.Set = .{};
    s.add(.sse2);
    var wrong: []const u8 = "";
    return s.target(names, &wrong) orelse error.TestUnexpectedResult;
}
/// The code is made for an x86-64 with these features, and nobody runs it: the machine has no
/// vectors. `whole`: a function that keeps its vectors in registers.
pub fn compilesWith(names: []const u8, src: []const u8, whole: []const u8) !void {
    for ([_]bool{ false, true }) |optimize| {
        errdefer std.debug.print("with {s}, the source:\n{s}\n", .{ names, src });
        const x = &outcome;
        if (!try x.compile(src, .{ .t = .{}, .optimize = optimize, .x86 = try setOf(names) })) {
            x.print();
            return error.TestUnexpectedResult;
        }
        if (whole.len == 0 or !optimize) continue;
        const f = for (x.machine.functions.slice()) |*y| {
            if (std.mem.eql(u8, y.link, whole)) break &y.f;
        } else {
            std.debug.print("no function '{s}' was made\n", .{whole});
            return error.NoFunction;
        };
        var found = false;
        for (0..f.nb) |b| {
            var v = f.blocks[b].first;
            while (v != ir.none) : (v = f.insts[v].next) {
                if (f.insts[v].op == .x86) found = true;
                try std.testing.expect(f.insts[v].op != .slot);
            }
        }
        try std.testing.expect(found);
    }
}
/// The program has this error with these features.
pub fn refusedWith(names: []const u8, src: []const u8, part: []const u8) !void {
    errdefer std.debug.print("with {s}, the source:\n{s}\n", .{ names, src });
    const x = &outcome;
    if (!try x.compile(src, .{ .t = .{}, .optimize = false, .x86 = try setOf(names) })) for (x.bench.log.list.slice()) |e| {
        var buf: [512]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try base.Log.write(e, &x.bench.symbols, &w);
        if (std.mem.indexOf(u8, w.buffered(), part) != null) return;
    };
    x.print();
    return error.TestUnexpectedResult;
}

/// The program is right, but this part of it has no code yet.
pub fn refused(src: []const u8, part: []const u8) !void {
    return refusedAt(src, part, settings[0]);
}
pub fn refusedOn(arch: target.Target.Arch, src: []const u8, part: []const u8) !void {
    return refusedAt(src, part, .{ .t = .{ .arch = arch }, .optimize = false });
}
fn refusedAt(src: []const u8, part: []const u8, s: Setting) !void {
    errdefer std.debug.print("the source:\n{s}\n", .{src});
    const x = &outcome;
    if (!try x.compile(src, s)) for (x.bench.log.list.slice()) |e| {
        var buf: [512]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try base.Log.write(e, &x.bench.symbols, &w);
        if (std.mem.indexOf(u8, w.buffered(), part) != null) return;
    };
    x.print();
    return error.TestUnexpectedResult;
}

test "numbers, loops and calls" {
    try runs("int main() { return 0; }", &.{});
    // A declaration without braces lives as long as its branch or round.
    try runs(
        \\extern "C" void note(int);
        \\struct L { int n; explicit L(int k) : n(k) { note(k); } ~L() { note(-n); } };
        \\int main(int c, char **) {
        \\  if (0) L a(1);
        \\  if (c < 0) L b(2); else L d(3);
        \\  for (int i = 4; i < 6; i++) L e(i);
        \\  while (c < 0) L f(6);
        \\  do L g(7); while (0);
        \\  switch (c) default: L h(8);
        \\  note(9);
        \\  return 0;
        \\}
    , &.{ 3, -3, 4, -4, 5, -5, 7, -7, 8, -8, 9 });
    try runs(
        \\int fib(int n) { return n < 2 ? n : fib(n - 1) + fib(n - 2); }
        \\long sum(int n) { long s = 0; for (int i = 0; i < n; i++) s += i; return s; }
        \\int main() { return !(fib(12) == 144 && sum(100) == 4950); }
    , &.{});
    try runs(
        \\unsigned mix(unsigned char a, signed char b, short c, unsigned long long d) {
        \\  a += 200; b -= 100; c *= 3;
        \\  return a + (unsigned)b + c + (unsigned)(d >> 40);
        \\}
        \\int main() {
        \\  if (mix(100, -100, 10000, 0x12345600000000ull) != (300u & 255) + 56 + 30000 + 0x1234) return 1;
        \\  int k = 0;
        \\  do { if (k == 3) { k += 10; continue; } if (k > 20) break; k++; } while (k < 100);
        \\  if (k != 21) return 2;
        \\  int m = 7; m <<= 3; m |= 1; m ^= 0x10; m %= 40;
        \\  return m == 1 || m == 33 ? 0 : 3;
        \\}
    , &.{});
    try runs(
        \\double half(float x) { return x / 2; }
        \\int main() {
        \\  double d = half(5.0f); float f = 1.5f; f += d;
        \\  return !(d == 2.5 && f == 4.0f && (int)-d == -2 && (unsigned)d == 2 && !(d != d));
        \\}
    , &.{});
    try runs(
        \\__int128 wide(__int128 a, long b) { return a * b + 1; }
        \\int main() { __int128 x = wide((__int128)1 << 90, 6); return !((long)(x >> 90) == 6 && (long)x == 1); }
    , &.{});
}

test "switch and goto" {
    try runs(
        \\int f(int x) {
        \\  switch (x) {
        \\    case 1: return 10;
        \\    case 2: x += 5;
        \\    case 3: x++; break;
        \\    case -7: case 100: return 3;
        \\    case 40 ... 50: return 4;
        \\    default: return 99;
        \\  }
        \\  return x;
        \\}
        \\int main() {
        \\  if (f(1) != 10 || f(2) != 8 || f(3) != 4 || f(-7) != 3 || f(100) != 3) return 1;
        \\  if (f(40) != 4 || f(50) != 4 || f(51) != 99 || f(39) != 99) return 2;
        \\  int n = 0;
        \\again:
        \\  if (++n < 5) goto again;
        \\  return n - 5;
        \\}
    , &.{});
}

test "pointers, arrays and references" {
    try runs(
        \\void swap(int &a, int &b) { int t = a; a = b; b = t; }
        \\int &pick(int *p, int i) { return p[i]; }
        \\const char *text = "hello";
        \\int table[4] = {1, 2, 3};
        \\int *second = &table[1];
        \\int main() {
        \\  int a[5] = {5, 6};
        \\  swap(a[0], a[1]);
        \\  pick(a, 4) = 9;
        \\  if (a[0] != 6 || a[1] != 5 || a[2] != 0 || a[4] != 9) return 1;
        \\  if (text[4] != 'o' || text[5] != 0) return 2;
        \\  if (*second != 2 || second - table != 1 || table[3] != 0) return 3;
        \\  const int &r = 7 + a[0];
        \\  int m[2][3] = {{1, 2, 3}, {4, 5, 6}};
        \\  int s = 0;
        \\  for (auto &row : m) for (int x : row) s += x;
        \\  char c[8] = "abc";
        \\  return !(r == 13 && s == 21 && c[2] == 'c' && c[7] == 0);
        \\}
    , &.{});
}

test "overloads and defaults" {
    try runs(
        \\int f(int) { return 1; }
        \\int f(double) { return 2; }
        \\int f(const char *) { return 3; }
        \\int g(int a, int b = 20, int c = f(1.0)) { return a + b + c; }
        \\namespace n { struct T { int v; }; int operator+(T a, T b) { return a.v * b.v; } }
        \\int main() {
        \\  n::T a{6}, b{7};
        \\  return !(f(1) == 1 && f(1.0) == 2 && f("") == 3 && g(1) == 23 && g(1, 2, 3) == 6 && a + b == 42);
        \\}
    , &.{});
}

test "classes are passed as the ABI says" {
    try runs(
        \\struct A { int x, y; };
        \\struct B { double a; int b; };
        \\struct C { long v[5]; };
        \\struct D { float x, y, z; };
        \\struct E {};
        \\struct F { char c[3]; };
        \\A twice(A a) { return {a.x * 2, a.y * 2}; }
        \\B half(B b) { b.a /= 2; b.b /= 2; return b; }
        \\C more(C c, int n) { for (long &x : c.v) x += n; return c; }
        \\D turn(D d) { return {d.y, d.z, d.x}; }
        \\int none(E, int x, E) { return x; }
        \\F up(F f) { for (char &c : f.c) c++; return f; }
        \\long many(int a, int b, int c, int d, int e, int f, int g, A h, int i, B j) { return a + b + c + d + e + f + g + h.x + h.y + i + j.b + (long)j.a; }
        \\int main() {
        \\  A a = twice({3, 4});
        \\  B b = half({5, 6});
        \\  C c = more({{1, 2, 3, 4, 5}}, 10);
        \\  D d = turn({1, 2, 3});
        \\  F f = up({{1, 2, 3}});
        \\  if (a.x != 6 || a.y != 8 || b.a != 2.5 || b.b != 3) return 1;
        \\  if (c.v[0] != 11 || c.v[4] != 15) return 2;
        \\  if (d.x != 2 || d.y != 3 || d.z != 1) return 3;
        \\  if (none({}, 8, {}) != 8) return 4;
        \\  if (f.c[0] != 2 || f.c[2] != 4) return 5;
        \\  return many(1, 2, 3, 4, 5, 6, 7, {8, 9}, 10, {11, 12}) == 78 ? 0 : 6;
        \\}
    , &.{});
}

const counted =
    \\extern "C" void note(int);
    \\struct T {
    \\  int n;
    \\  T(int n) : n(n) { note(n); }
    \\  T(const T &o) : n(o.n + 100) { note(n); }
    \\  T(T &&o) : n(o.n + 200) { o.n = 0; note(n); }
    \\  T &operator=(const T &o) { n = o.n; note(1000 + n); return *this; }
    \\  ~T() { note(-n); }
    \\};
    \\
;

test "constructors and destructors" {
    try runs(counted ++
        \\int main() { T a(1); { T b(2); } T c(3); return 0; }
    , &.{ 1, 2, -2, 3, -3, -1 });
    try runs(counted ++
        \\int main() { for (int i = 1; i < 4; i++) { T a(i); if (i == 2) continue; T b(i * 10); if (i == 3) break; } return 0; }
    , &.{ 1, 10, -10, -1, 2, -2, 3, 30, -30, -3 });
    try runs(counted ++
        \\int f(int k) { T a(1); { T b(2); if (k) return a.n + b.n; } T c(3); return 0; }
        \\int main() { return f(1) - 3; }
    , &.{ 1, 2, -2, -1 });
    try runs(counted ++
        \\T make(int n) { return T(n); }
        \\int look(const T &t) { return t.n; }
        \\int take(T t) { return t.n; }
        \\int main() {
        \\  T a = make(5);
        \\  if (look(T(6)) != 6) return 1;
        \\  if (take(a) != 105) return 2;
        \\  T b = static_cast<T &&>(a);
        \\  b = make(7);
        \\  return b.n - 7;
        \\}
    , &.{ 5, 6, -6, 105, -105, 205, 7, 1007, -7, -7, 0 });
}

test "temporaries on some ways only" {
    try runs(counted ++
        \\int main() {
        \\  for (int i = 0; i < 2; i++) {
        \\    if (i && T(1).n == 1) note(50);
        \\    int k = i ? T(2).n : 9;
        \\    note(k + 60);
        \\  }
        \\  return 0;
        \\}
    , &.{ 69, 1, -1, 50, 2, -2, 62 });
    try runs(counted ++
        \\int main() {
        \\  const T &r = T(1);
        \\  struct P { const T &a; T b; };
        \\  P p{T(2), T(3)};
        \\  note(40);
        \\  return r.n + p.a.n + p.b.n - 6;
        \\}
    , &.{ 1, 2, 3, 40, -3, -2, -1 });
}

test "goto out of blocks" {
    try runs(counted ++
        \\int main() {
        \\  T a(1);
        \\  int n = 0;
        \\again: {
        \\    T b(2);
        \\    if (n++ == 0) goto again;
        \\  }
        \\  return 0;
        \\}
    , &.{ 1, 2, -2, 2, -2, -1 });
    try refused("struct T { ~T() {} }; int main(int c, char **) { if (c) goto end; { T t; end:; } return 0; }", "a jump past");
}

test "bases and members" {
    try runs(counted ++
        \\struct B : T { T m; int k = 9; B(int n) : T(n), m(n + 1) { note(n + 2); } ~B() { note(-99); } };
        \\struct C : B { using B::B; T l{30}; };
        \\int main() { C c(10); return c.k - 9 + c.n - 10 + c.m.n - 11; }
    , &.{ 10, 11, 12, 30, -30, -99, -11, -10 });
    try runs(counted ++
        \\struct B { T a, b[2]; int k; };
        \\int main() { B x{1, {2, 3}, 7}; B y = x; note(50); y = x; return y.k - 7 + y.b[1].n - 3; }
    , &.{ 1, 2, 3, 101, 102, 103, 50, 1001, 1002, 1003, -3, -2, -1, -3, -2, -1 });
    try runs(
        \\struct A { int a; int get() const { return a; } };
        \\struct B { int b; int two() { return b * 2; } };
        \\struct C : A, B { int c; };
        \\int main() {
        \\  C c; c.a = 1; c.b = 2; c.c = 3;
        \\  B *b = &c; A &a = c;
        \\  C *back = static_cast<C *>(b);
        \\  B *null = static_cast<C *>(nullptr);
        \\  int C::*p = &C::b;
        \\  int (C::*f)() = &C::two;
        \\  int (C::*g)() const = &C::get;
        \\  if (null) return 1;
        \\  if (b->b != 2 || a.get() != 1 || back != &c) return 2;
        \\  return !(c.*p == 2 && (c.*f)() == 4 && (back->*g)() == 1 && f && c.two() == 4);
        \\}
    , &.{});
}

test "bit-fields and unions" {
    try runs(
        \\struct S { unsigned a : 3; int b : 5; unsigned long long c : 40; bool d : 1; };
        \\union U { int i; unsigned char c[4]; };
        \\int main() {
        \\  S s{}; s.a = 9; s.b = -3; s.c = 0x123456789aull; s.d = true; s.b--;
        \\  if (s.a != 1 || s.b != -4 || s.c != 0x123456789aull || !s.d) return 1;
        \\  U u; u.i = 0x01020304;
        \\  return u.c[0] - 4 + u.c[3] - 1;
        \\}
    , &.{});
}

test "templates" {
    try runs(
        \\template <class T> T biggest(T a, T b) { return a < b ? b : a; }
        \\template <class T, int N> struct Array {
        \\  T v[N];
        \\  static int made;
        \\  constexpr int size() const { return N; }
        \\  T &operator[](int i) { return v[i]; }
        \\  T sum() const { T s{}; for (const T &x : v) s += x; return s; }
        \\};
        \\template <class T, int N> int Array<T, N>::made = N * 2;
        \\template <class... Ts> int count(Ts... xs) { return (xs + ... + 0); }
        \\template <class T> int kind(T) { if constexpr (sizeof(T) == 1) return 1; else return 2; }
        \\int main() {
        \\  Array<int, 3> a{{1, 2, 3}};
        \\  a[1] = 10;
        \\  Array<double, 2> d{{0.5, 1.5}};
        \\  if (a.sum() != 14 || d.sum() != 2.0 || a.size() != 3) return 1;
        \\  if (Array<int, 3>::made != 6) return 2;
        \\  return !(biggest(3, 4) == 4 && biggest(2.5, 1.0) == 2.5 && count(1, 2, 3) == 6 && kind('a') == 1 && kind(1) == 2);
        \\}
    , &.{});
}

test "lambdas" {
    try runs(
        \\template <class F> int apply(F f, int x) { return f(x); }
        \\int call(int (*f)(int), int x) { return f(x); }
        \\int main() {
        \\  int k = 3;
        \\  auto add = [k](int x) { return x + k; };
        \\  auto count = [&](int x) { k += x; return k; };
        \\  if (apply(add, 4) != 7 || apply(count, 10) != 13 || k != 13) return 1;
        \\  if (call([](int x) { return x * x; }, 9) != 81) return 2;
        \\  auto twice = [](auto x) { return x + x; };
        \\  return twice(2.5) == 5.0 && twice(3) == 6 ? 0 : 3;
        \\}
    , &.{});
}

test "new and delete" {
    try runs(counted ++
        \\int main() {
        \\  T *p = new T(1); int n = p->n; delete p;
        \\  int *q = new int[10](); for (int i = 0; i < 10; i++) n += q[i]; delete[] q;
        \\  int *z = nullptr; delete z;
        \\  return n - 1;
        \\}
    , &.{ 1, -1 });
    try runs(
        \\extern "C" void note(int);
        \\int made;
        \\struct E { int k; E() : k(++made) { note(k); } ~E() { note(-k); } };
        \\int main(int c, char **) { int n = 5; E *e = new E[n]; int k = e[4].k; delete[] e; E a[2]; return k - 5; }
    , &.{ 1, 2, 3, 4, 5, -5, -4, -3, -2, -1, 6, 7, -7, -6 });
    try runs(
        \\using size_t = decltype(sizeof 0);
        \\inline void *operator new(size_t, void *p) noexcept { return p; }
        \\struct S { int a; S(int a) : a(a) {} };
        \\int main() { alignas(S) unsigned char b[sizeof(S)]; S *s = new (b) S(4); return s->a - 4 + ((void *)s != (void *)b); }
    , &.{});
}

test "values for the elements of a new array" {
    try runs(
        \\struct P { int x, y; };
        \\int calls;
        \\int next() { return ++calls; }
        \\int main() {
        \\  int n = 5;
        \\  int *a = new int[n]{next(), next(), 30};
        \\  if (a[0] != 1 || a[1] != 2 || a[2] != 30 || a[3] != 0 || a[4] != 0) return 1;
        \\  char *s = new char[]{"abc"};
        \\  if (s[0] != 'a' || s[2] != 'c' || s[3] != 0) return 2;
        \\  char *r = new char[n + 3]{"xy"};
        \\  if (r[1] != 'y' || r[2] != 0 || r[3] != 0 || r[7] != 0) return 3;
        \\  P *p = new P[n]{{1, 2}, {3}};
        \\  if (p[0].y != 2 || p[1].x != 3 || p[1].y != 0 || p[4].x != 0 || p[4].y != 0) return 4;
        \\  int (*m)[2] = new int[3][2]{{1, 2}, {3}};
        \\  if (m[0][1] != 2 || m[1][0] != 3 || m[1][1] != 0 || m[2][0] != 0 || m[2][1] != 0) return 5;
        \\  using Four = int[4];
        \\  int *z = new int[]{7, 8, 9}, *f = new Four{1, 2}, *q = new int[2](4, 5);
        \\  if (z[2] != 9 || f[1] != 2 || f[3] != 0 || q[1] != 5) return 6;
        \\  P *v = new P[3]();
        \\  if (v[0].x || v[2].x || v[2].y) return 7;
        \\  int (*w)[2] = new int[3][2]();
        \\  if (w[0][0] || w[2][1]) return 8;
        \\  using Member = int P::*; Member *o = new Member[n]{&P::y};
        \\  if (o[0] != &P::y || o[1] != nullptr || o[4] != nullptr) return 9;
        \\  delete[] a; delete[] s; delete[] r; delete[] p; delete[] m; delete[] z; delete[] f; delete[] q; delete[] v; delete[] w; delete[] o;
        \\  return 0;
        \\}
    , &.{});
    try runs(
        \\extern "C" void note(int);
        \\struct N { int n; N() : n(9) { note(n); } N(int n) : n(n) { note(n); } ~N() { note(-n); } };
        \\int main() { int n = 3; N *p = new N[n]{1}; delete[] p; N *q = new N[]{4, 5}; delete[] q; return 0; }
    , &.{ 1, 9, 9, -9, -9, -1, 4, 5, -5, -4 });
    // One that throws, behind some with values.
    try runs(throwing ++
        \\int made = 0;
        \\struct N { int n; N(int n) : n(n) { note(n); } N() : n(100 + ++made) { if (made == 3) throw n; note(n); } ~N() { note(-n); } };
        \\int main() { int k = 6; try { new N[k]{1, 2}; return 1; } catch (int n) { return n - 103; } }
    , &.{ 1, 2, 101, 102, -102, -101, -2, -1 });
}

test "lengths of new arrays that cannot be" {
    try runs(
        \\int main() {
        \\  int n = 2, bad = 0, minus = -1;
        \\  try { new int[n]{1, 2, 3}; bad += 1; } catch (...) {}
        \\  try { new long[minus]; bad += 2; } catch (...) {}
        \\  try { new char[minus]; bad += 4; } catch (...) {}
        \\  try { delete[] new int[n - 2]{}; delete[] new int[n]{1, 2}; } catch (...) { bad += 8; }
        \\  return bad;
        \\}
    , &.{});
    // An operator new that does not throw is asked for more than there is.
    try runs(
        \\extern "C" void note(int);
        \\using size_t = decltype(sizeof 0);
        \\struct Q { int v; static void *operator new[](size_t n) noexcept { note(n > 1000); return nullptr; } static void operator delete[](void *) {} };
        \\int main() { int n = -1; Q *a = new Q[n]{{1}}; n = 2; Q *b = new Q[n]{{1}}; return a || b; }
    , &.{ 1, 0 });
    try refused("int main() { new int[1]{1, 2}; return 0; }", "more values than elements");
    try refused("int main() { new int[]; return 0; }", "length");
}

test "thread_local variables" {
    try runs(counted ++
        \\thread_local T one(1);
        \\thread_local T two(one.n + 1);
        \\static thread_local int plain = 7;
        \\T &get() { thread_local T inner(3); return inner; }
        \\int main() {
        \\  note(50);
        \\  plain++;
        \\  if (plain != 8) return 1;
        \\  note(51);
        \\  if (two.n != 2) return 2;
        \\  note(52);
        \\  return get().n + get().n - 6 + one.n - 1;
        \\}
    , &.{ 50, 51, 1, 2, 52, 3, -3, -2, -1 });
    // Inline ones and members of templates begin on their own.
    try runs(counted ++
        \\template <class X> struct S { static thread_local T t; };
        \\template <class X> thread_local T S<X>::t(4);
        \\inline thread_local T shared(5);
        \\int main() { note(50); note(shared.n + 1); return S<int>::t.n - 4; }
    , &.{ 50, 5, 6, 4, -4, -5 });
    // References, their temporaries, arrays, numbers that take code.
    try runs(counted ++
        \\int calls;
        \\int compute() { return ++calls; }
        \\thread_local const T &bound = T(6);
        \\thread_local T many[2] = {7, 8};
        \\thread_local int number = compute();
        \\thread_local int a = 3;
        \\int *p = &a;
        \\int main() { return bound.n - 6 + many[1].n - 8 + number - 1 + number - 1 + calls - 1 + *p - 3; }
    , &.{ 6, 7, 8, -8, -7, -6 });
    try runs(throwing ++
        \\int once(int n) { thread_local T t(n); return t.n; }
        \\int main() {
        \\  try { once(-3); return 1; } catch (int n) { if (n != -3) return 2; }
        \\  return once(4) - 4 + once(5) - 4;
        \\}
    , &.{ 4, -4 });
}

test "templates made here, and members written for one instance" {
    const src =
        \\template <class C, class R> void s(R a, R b, C c); extern template void s<int &, char *>(char *, char *, int &); template <class C, class R> void s(R a, R b, C c) { a = b; } template void s<int &, char *>(char *, char *, int &);
        \\template <class T> struct M { void ex(int) const; void in() {} static int n; static int k; }; template <> void M<char>::ex(int) const; template <> void M<char>::ex(int) const {} template <> inline void M<char>::in() {} template <> int M<char>::n = 4;
        \\template <class T> struct A { A() {} void f() {} void g() requires (sizeof(T) == 1) { T::none; } __attribute__((exclude_from_explicit_instantiation)) void h() {} }; template struct A<int>; template struct A<long>;
        \\int main() { return 0; }
    ;
    const x = &outcome;
    try std.testing.expect(try x.compile(src, settings[0]));
    for ([_]struct { []const u8, module.Global.Binding }{ .{ "_Z1sIRiPcEvT0_S2_T_", .once }, .{ "_ZNK1MIcE2exEi", .external }, .{ "_ZN1MIcE1nE", .external }, .{ "_ZN1AIiEC1Ev", .once }, .{ "_ZN1AIlE1fEv", .once } }) |k| {
        const g = x.m.globals.at(x.m.links.get(try x.bench.symbols.intern(k[0])) orelse return error.TestUnexpectedResult);
        try std.testing.expect(g.defined and g.needed and g.binding == k[1]);
    }
    for ([_][]const u8{ "_ZN1MIcE2inEv", "_ZN1MIcE1kE", "_ZN1AIiE1hEv" }) |n| try std.testing.expectEqual(null, x.m.links.get(try x.bench.symbols.intern(n)));
}

test "thread_local variables of other files" {
    const src = "extern thread_local int far; extern __thread int near; extern thread_local constinit int quick; thread_local int mine = 1; int main() { return far + near + quick + mine; }";
    const x = &outcome;
    try std.testing.expect(try x.compile(src, settings[0]));
    const wrapper = x.m.globals.at(x.m.links.get(try x.bench.symbols.intern("_ZTW3far")).?);
    try std.testing.expect(wrapper.binding == .once and wrapper.defined);
    const init = x.m.globals.at(x.m.links.get(try x.bench.symbols.intern("_ZTH3far")).?);
    try std.testing.expect(init.binding == .weak and !init.defined and init.needed);
    for ([_][]const u8{ "_ZTW4near", "_ZTW5quick", "_ZTW4mine", "_ZTH4mine" }) |n| try std.testing.expectEqual(null, x.m.links.get(try x.bench.symbols.intern(n)));
    // On macOS the file with the variable has the function, always.
    try std.testing.expect(try x.compile(src, settings[3]));
    try std.testing.expect(!x.m.globals.at(x.m.links.get(try x.bench.symbols.intern("__ZTW3far")).?).defined);
    const own = x.m.globals.at(x.m.links.get(try x.bench.symbols.intern("__ZTW4mine")).?);
    try std.testing.expect(own.defined and own.binding == .external);
}

test "arguments behind ..." {
    try runs(
        \\using va_list = __builtin_va_list;
        \\int sum(int n, ...) { va_list ap; __builtin_va_start(ap, n); int s = 0; while (n--) s += __builtin_va_arg(ap, int); __builtin_va_end(ap); return s; }
        \\double mixed(const char *how, ...) {
        \\  va_list ap;
        \\  __builtin_va_start(ap, how);
        \\  double s = 0;
        \\  for (; *how; how++) switch (*how) {
        \\    case 'i': s += __builtin_va_arg(ap, int); break;
        \\    case 'd': s += __builtin_va_arg(ap, double); break;
        \\    case 'l': s += __builtin_va_arg(ap, long); break;
        \\    case 's': s += *__builtin_va_arg(ap, const char *); break;
        \\  }
        \\  __builtin_va_end(ap);
        \\  return s;
        \\}
        \\int deep(int a, int b, int c, int d, int e, int f, int g, int h, int i, int j, ...) {
        \\  va_list ap; __builtin_va_start(ap, j);
        \\  int k = __builtin_va_arg(ap, int), l = __builtin_va_arg(ap, int);
        \\  __builtin_va_end(ap);
        \\  return a + b + c + d + e + f + g + h + i * 10 + j * 100 + k * 1000 + l * 10000;
        \\}
        \\int main() {
        \\  if (sum(3, 1, 2, 3) != 6 || sum(0) != 0 || sum(10, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10) != 55) return 1;
        \\  char c = 5; float f = 0.5f;
        \\  if (mixed("idls", c, f, 1000000000000l, "A") != 1000000000070.5) return 2;
        \\  if (mixed("dididididididididid", 1.0, 1, 2.0, 2, 3.0, 3, 4.0, 4, 5.0, 5, 6.0, 6, 7.0, 7, 8.0, 8, 9.0, 9, 10.0) != 100) return 3;
        \\  return deep(1, 1, 1, 1, 1, 1, 1, 1, 2, 3, 4, 5) == 54328 ? 0 : 4;
        \\}
    , &.{});
    // Structures: in registers of both kinds, on the stack, and by address.
    try runs(
        \\struct A { int x, y; }; struct B { double a; long b; }; struct C { long v[4]; }; struct D { float x, y, z; }; struct E { double a, b, c, d; };
        \\double take(int n, ...) {
        \\  __builtin_va_list ap; __builtin_va_start(ap, n);
        \\  double s = 0;
        \\  while (n--) {
        \\    A a = __builtin_va_arg(ap, A);
        \\    B b = __builtin_va_arg(ap, B);
        \\    C c = __builtin_va_arg(ap, C);
        \\    D d = __builtin_va_arg(ap, D);
        \\    s += a.x * a.y + b.a * b.b + c.v[0] * c.v[3] + d.x * d.z + __builtin_va_arg(ap, E).d + __builtin_va_arg(ap, int);
        \\  }
        \\  __builtin_va_end(ap);
        \\  return s;
        \\}
        \\int main() {
        \\  A a{1, 2}; B b{3, 4}; C c{{5, 6, 7, 8}}; D d{9, 10, 11}; E e{12, 13, 14, 15};
        \\  const double one = 2 + 12 + 40 + 99 + 15 + 16;
        \\  return take(1, a, b, c, d, e, 16) == one && take(3, a, b, c, d, e, 16, a, b, c, d, e, 16, a, b, c, d, e, 16) == 3 * one ? 0 : 1;
        \\}
    , &.{});
    try runs(
        \\int rest(int n, __builtin_va_list ap) { int s = 0; while (n--) s = s * 2 + __builtin_va_arg(ap, int); return s; }
        \\struct M { int k; int both(int n, ...) {
        \\  __builtin_va_list a, b;
        \\  __builtin_va_start(a, n);
        \\  k += __builtin_va_arg(a, int);
        \\  __builtin_va_copy(b, a);
        \\  int x = rest(n, a), y = rest(n, b);
        \\  __builtin_va_end(a); __builtin_va_end(b);
        \\  return x == y ? x + k : -1;
        \\} };
        \\int main() { M m{1}; return m.both(9, 4, 1, 1, 1, 1, 1, 1, 1, 1, 1) - 511 - 5; }
    , &.{});
    try refused("int main() { __builtin_va_list ap; __builtin_va_start(ap, ap); return 0; }", "without variable arguments");
    try refused("int f(int n, ...) { return __builtin_va_arg(n, int); } int main() { return f(1); }", "va_list");
}

test "atomic operations of GCC" {
    try runs(
        \\static_assert(__atomic_always_lock_free(4, 0) && __atomic_is_lock_free(8, nullptr) && !__atomic_always_lock_free(3, 0));
        \\int main() {
        \\  int a = 5, e = 1;
        \\  if (__atomic_fetch_add(&a, 3, 5) != 5 || __atomic_add_fetch(&a, 2, 5) != 10 || __atomic_sub_fetch(&a, 4, 0) != 6) return 1;
        \\  if (__atomic_fetch_or(&a, 9, 5) != 6 || a != 15 || __atomic_and_fetch(&a, 12, 5) != 12 || __atomic_xor_fetch(&a, 5, 5) != 9) return 2;
        \\  if (__atomic_fetch_nand(&a, 1, 5) != 9 || a != -2) return 3;
        \\  if (__atomic_compare_exchange_n(&a, &e, 7, false, 5, 5) || e != -2) return 4;
        \\  if (!__atomic_compare_exchange_n(&a, &e, 7, false, 5, 5) || a != 7) return 5;
        \\  unsigned char c = 250;
        \\  if (__atomic_fetch_add(&c, 10, 5) != 250 || c != 4) return 6;
        \\  long v[3] = {1, 2, 3}, *p = v;
        \\  if (__atomic_fetch_add(&p, 8, 5) != v || p != v + 1) return 7;
        \\  if (__atomic_exchange_n(&p, v + 2, 5) != v + 1 || *__atomic_load_n(&p, 2) != 3) return 8;
        \\  float f = 1.5f, g = 2, h = 0;
        \\  __atomic_exchange(&f, &g, &h, 5);
        \\  if (h != 1.5f || f != 2) return 9;
        \\  __atomic_load(&f, &g, 5); g += 1; __atomic_store(&f, &g, 5);
        \\  if (f != 3) return 10;
        \\  bool flag = false;
        \\  if (__atomic_test_and_set(&flag, 2) || !__atomic_test_and_set(&flag, 2)) return 11;
        \\  __atomic_clear(&flag, 3);
        \\  __atomic_thread_fence(5); __atomic_signal_fence(5);
        \\  __atomic_store_n(&a, 20, 3);
        \\  return flag || a != 20 ? 12 : 0;
        \\}
    , &.{});
    try runs(
        \\int main() {
        \\  int a = 1;
        \\  if (__sync_fetch_and_add(&a, 4) != 1 || __sync_add_and_fetch(&a, 1) != 6 || __sync_sub_and_fetch(&a, 2) != 4) return 1;
        \\  if (!__sync_bool_compare_and_swap(&a, 4, 9) || __sync_val_compare_and_swap(&a, 1, 2) != 9 || a != 9) return 2;
        \\  if (__sync_lock_test_and_set(&a, 3) != 9 || __sync_fetch_and_or(&a, 4) != 3) return 3;
        \\  __sync_synchronize();
        \\  __sync_lock_release(&a);
        \\  return a;
        \\}
    , &.{});
    // Structures, also those that no instruction takes at once.
    try runs(
        \\struct R { char c[3]; }; struct Big { long v[3]; };
        \\template <class T> bool swaps(T a, T b) {
        \\  T x = a, y, e = b;
        \\  __atomic_load(&x, &y, 5);
        \\  if (__atomic_compare_exchange(&x, &e, &b, false, 5, 5)) return false;
        \\  if (!__atomic_compare_exchange(&x, &e, &b, false, 5, 5)) return false;
        \\  __atomic_exchange(&x, &a, &e, 5);
        \\  __atomic_store(&x, &e, 5);
        \\  return __builtin_memcmp(&y, &a, sizeof(T)) == 0 && __builtin_memcmp(&x, &b, sizeof(T)) == 0;
        \\}
        \\int main() { return swaps(R{{1, 2, 3}}, R{{1, 2, 4}}) && swaps(Big{{1, 2, 3}}, Big{{1, 5, 3}}) && swaps((__int128)1 << 70, (__int128)5) ? 0 : 1; }
    , &.{});
    try refused("int main() { int a = 0; int *const p = &a; __atomic_fetch_add(&p, 1, 5); return 0; }", "const");
    try refused("struct S { ~S(); int n; }; int main() { S a, b; __atomic_store(&a, &b, 5); return 0; }", "copied as bytes");
}

test "_Atomic objects" {
    try runs(
        \\template <class T> struct atomic {
        \\  _Atomic(T) a;
        \\  constexpr atomic(T v) : a(v) {}
        \\  T load(int order = 5) const { return __c11_atomic_load(&a, order); }
        \\  void store(T v) { __c11_atomic_store(&a, v, 3); }
        \\  T exchange(T v) { return __c11_atomic_exchange(&a, v, 4); }
        \\  T fetch_add(T v) { return __c11_atomic_fetch_add(&a, v, 5); }
        \\  bool compare_exchange(T &e, T d) { return __c11_atomic_compare_exchange_strong(&a, __builtin_addressof(e), d, 5, 5); }
        \\};
        \\atomic<int> counter(4);
        \\atomic<double> real(0.5);
        \\atomic<const char *> text("abc");
        \\int main() {
        \\  if (counter.fetch_add(3) != 4 || counter.load() != 7) return 1;
        \\  int e = 1;
        \\  if (counter.compare_exchange(e, 2) || e != 7 || !counter.compare_exchange(e, 2) || counter.exchange(8) != 2) return 2;
        \\  if (real.fetch_add(2) != 0.5 || real.load() != 2.5 || text.load()[2] != 'c') return 3;
        \\  _Atomic(int) i = 5;
        \\  int j = i;
        \\  i = 8;
        \\  if (j != 5 || i != 8 || i + 1 != 9) return 4;
        \\  __c11_atomic_init(&i, 3);
        \\  if (__c11_atomic_fetch_max(&i, 10, 5) != 3 || __c11_atomic_fetch_min(&i, -4, 5) != 10 || i != -4) return 5;
        \\  long v[3] = {1, 2, 3};
        \\  _Atomic(long *) p = v;
        \\  if (__c11_atomic_fetch_add(&p, 2, 5) != v || p != v + 2) return 6;
        \\  return 0;
        \\}
    , &.{});
    // A class is as large as the integer that holds it; what is behind it is compared too.
    try runs(
        \\struct R { char c[3]; }; struct Big { long v[3]; };
        \\static_assert(sizeof(_Atomic(R)) == 4 && alignof(_Atomic(R)) == 4 && sizeof(_Atomic(Big)) == 24);
        \\int main() {
        \\  _Atomic(R) r = R{{1, 2, 3}};
        \\  R old = __c11_atomic_exchange(&r, R{{4, 5, 6}}, 5), e = {{4, 5, 6}};
        \\  if (old.c[2] != 3 || !__c11_atomic_compare_exchange_strong(&r, &e, R{{7, 8, 9}}, 5, 5)) return 1;
        \\  if (__c11_atomic_compare_exchange_weak(&r, &e, old, 5, 5) || e.c[1] != 8) return 2;
        \\  R now = r;
        \\  if (now.c[0] != 7 || __c11_atomic_load(&r, 5).c[2] != 9) return 3;
        \\  _Atomic(Big) b = Big{{1, 2, 3}};
        \\  Big x = __c11_atomic_load(&b, 5);
        \\  __c11_atomic_store(&b, Big{{4, 5, x.v[2]}}, 5);
        \\  return __c11_atomic_exchange(&b, x, 5).v[1] == 5 && __c11_atomic_load(&b, 0).v[2] == 3 ? 0 : 4;
        \\}
    , &.{});
    // In constants they are their values.
    try runs(
        \\struct R { char c[3]; constexpr int sum() const { return c[0] + c[1] + c[2]; } }; struct P { int x; long *p; }; long v;
        \\template <class T> struct atom { mutable _Atomic(T) a; constexpr atom() noexcept(__is_nothrow_constructible(T)) : a(T()) {} constexpr atom(T t) noexcept : a(t) {} };
        \\constinit _Atomic(R) r = R{{1, 2, 3}}; constinit atom<P> p{P{7, &v}}; constinit atom<R> z; constinit _Atomic(R) rs[2] = {R{{4, 5, 6}}, R{{7, 8, 9}}};
        \\constexpr int get() { _Atomic(R) x = R{{1, 2, 3}}; R y = x; return y.sum(); } static_assert(get() == 6);
        \\int main() {
        \\  if (__c11_atomic_load(&r, 5).sum() != 6 || __c11_atomic_load(&p.a, 5).p != &v || __c11_atomic_load(&p.a, 5).x != 7) return 1;
        \\  R e = {{4, 5, 6}}; if (!__c11_atomic_compare_exchange_strong(&rs[0], &e, R{{1, 1, 1}}, 5, 5)) return 2;
        \\  return __c11_atomic_load(&z.a, 0).sum() == 0 && __c11_atomic_load(&rs[1], 0).sum() == 24 && __c11_atomic_load(&rs[0], 0).sum() == 3 ? 0 : 3;
        \\}
    , &.{});
    try refused("int main() { int a = 0; return __c11_atomic_load(&a, 5); }", "_Atomic");
}

test "_Atomic objects are changed in one step" {
    try runs(
        \\int main() {
        \\  _Atomic(int) i = 5;
        \\  if (++i != 6 || i++ != 6 || i != 7 || --i != 6 || i-- != 6) return 1;
        \\  if ((i += 3) != 8 || (i -= 10) != -2 || (i *= -7) != 14 || (i /= 3) != 4 || (i %= 3) != 1) return 2;
        \\  i = 12;
        \\  if ((i <<= 2) != 48 || (i >>= 1) != 24 || (i |= 3) != 27 || (i &= 10) != 10 || (i ^= 2) != 8) return 3;
        \\  _Atomic(unsigned char) c = 250;
        \\  c += 10; c++;
        \\  if (c != 5) return 4;
        \\  c *= 1.5;
        \\  if (c != 7) return 5;
        \\  _Atomic(double) d = 1.5;
        \\  d += 2;
        \\  if (d++ != 3.5 || (d /= 2) != 2.25) return 6;
        \\  long v[4];
        \\  _Atomic(long *) p = v;
        \\  if (p++ != v || (p += 2) != v + 3 || --p != v + 2 || (p -= 1L) != v + 1) return 7;
        \\  _Atomic(bool) b = false;
        \\  b |= true;
        \\  if (!b || (b ^= true)) return 8;
        \\  return 0;
        \\}
    , &.{});
    // Those that only the library changes.
    try runs(
        \\int main() {
        \\  _Atomic(__int128) w = 1;
        \\  w <<= 100;
        \\  if ((long)((w += 1) >> 100) != 1 || (long)w-- != 1 || (long)w != 0) return 1;
        \\  return (long)(++w >> 100) == 1 && (long)w == 1 ? 0 : 2;
        \\}
    , &.{});
    // Everywhere a value is wanted the object is read.
    try runs(
        \\int twice(int n) { return 2 * n; }
        \\int look(const int &n) { return n; }
        \\_Atomic(int) i = 3;
        \\int get() { return i; }
        \\int main() {
        \\  int a[5] = {1, 2, 3, 4, 5}, n = 0;
        \\  if (twice(i) != 6 || look(i) != 3 || get() != 3 || a[i] != 4 || -i != -3 || !i || ~i != -4) return 1;
        \\  while (i) { i--; n++; }
        \\  if (n != 3 || (i ? 1 : 2) != 2 || (i || n) != 1) return 2;
        \\  i = 2;
        \\  switch (i) { case 2: break; default: return 3; }
        \\  double d = i;
        \\  long l = 1L + i;
        \\  auto copy = i + 0;
        \\  a[0] += i;
        \\  int k{i};
        \\  return d == 2 && l == 3 && copy == 2 && a[0] == 3 && k == 2 && static_cast<char>(i) == 2 && (n < i) == false ? 0 : 4;
        \\}
    , &.{});
    try refused("int main() { const _Atomic(int) a = 0; a += 1; return a; }", "const");
}

test "vectors" {
    try runs(
        \\typedef int v4 __attribute__((vector_size(16)));
        \\typedef float f4 __attribute__((ext_vector_type(4)));
        \\typedef unsigned char b8 __attribute__((vector_size(8)));
        \\static_assert(sizeof(v4) == 16 && alignof(v4) == 16 && sizeof(f4) == 16 && sizeof(b8) == 8);
        \\v4 mul(v4 a, v4 b, int k) { return a * b + k; }
        \\b8 half(b8 x) { return x / 2; }
        \\f4 swap(f4 x) { return __builtin_shufflevector(x, x, 3, 2, 1, 4); }
        \\v4 table[2] = {{1, 2, 3, 4}, {5, 6}};
        \\v4 nothing;
        \\struct P { char c; v4 v; } where = {1, {7, 8, 9, 10}};
        \\static_assert(sizeof(P) == 32);
        \\int last(P p) { return p.v[3] + p.c; }
        \\int main() {
        \\  v4 a = {1, 2, 3, 4}, b = {10, 20, 30};
        \\  v4 c = mul(a, b, 1);
        \\  if (c[0] != 11 || c[1] != 41 || c[2] != 91 || c[3] != 1) return 1;
        \\  c[2] = 5; c += a; c[3]++;
        \\  if (c[2] != 8 || c[3] != 6) return 2;
        \\  v4 m = c > b;
        \\  if (m[0] != -1 || m[1] != -1 || m[2] != 0 || m[3] != -1) return 3;
        \\  v4 n = (m & c) | (~m & b);
        \\  if (n[0] != 12 || n[1] != 43 || n[2] != 30 || n[3] != 6) return 4;
        \\  n = -n << 1;
        \\  int i = 3;
        \\  if (n[i] != -12 || (n >> 2)[0] != -6) return 5;
        \\  f4 f = 1.5f;
        \\  f *= 2; f[1] = 0;
        \\  f4 g = f / f4{1, 2, 4, 8};
        \\  if (g[0] != 3 || g[1] != 0 || g[2] != 0.75f || g[3] != 0.375f) return 6;
        \\  g = swap(g);
        \\  if (g[0] != 0.375f || g[1] != 0.75f || g[2] != 0 || g[3] != 3) return 7;
        \\  b8 x = {255, 7, 1, 0, 0, 0, 0, 200};
        \\  x = half(x);
        \\  if (x[0] != 127 || x[1] != 3 || x[2] != 0 || x[7] != 100) return 8;
        \\  x += (unsigned char)200;
        \\  if (x[0] != 71 || x[7] != 44) return 9;
        \\  if (table[1][1] != 6 || table[1][2] != 0 || table[0][3] != 4 || nothing[2] != 0 || last(where) != 11) return 10;
        \\  v4 bits = (v4)f4{1, 0, 0, 0};
        \\  long whole = (long)x;
        \\  if (bits[0] != 0x3f800000 || (whole & 255) != 71) return 11;
        \\  const v4 &r = c;
        \\  v4 *p = &a;
        \\  (*p)[1] = r[0];
        \\  return a[1] == 12 && __builtin_reduce_add(a) == 20 && __builtin_reduce_max(a) == 12 && __builtin_reduce_min(-a) == -12 ? 0 : 12;
        \\}
    , &.{});
    // As libc++ has them (__algorithm/simd_utils.h).
    try runs(
        \\using size_t = decltype(sizeof 0);
        \\template <class T, size_t N> using vec __attribute__((__ext_vector_type__(N))) = T;
        \\template <class T> constexpr size_t size_of = 0;
        \\template <class T, size_t N> constexpr size_t size_of<vec<T, N>> = N;
        \\static_assert(size_of<vec<int, 4>> == 4 && size_of<vec<char, 32>> == 32 && size_of<int> == 0 && sizeof(vec<bool, 8>) == 1);
        \\template <class T, size_t N> bool any(vec<T, N> v) { return __builtin_reduce_or(__builtin_convertvector(v, vec<bool, N>)); }
        \\template <class T, size_t N> bool all(vec<T, N> v) { return __builtin_reduce_and(__builtin_convertvector(v, vec<bool, N>)); }
        \\template <class V, size_t... I> V load(const int *p) { return V{p[I]...}; }
        \\int main() {
        \\  int from[4] = {0, 0, 1, 0};
        \\  auto a = load<vec<int, 4>, 0, 1, 2, 3>(from);
        \\  if (!any(a) || all(a) || any(a - a) || !all(a == a)) return 1;
        \\  auto m = a == 1;
        \\  if (m[2] != -1 || m[0] != 0) return 2;
        \\  vec<int, 8> c = {1, 0, 5, 1};
        \\  auto mask = __builtin_convertvector(c, vec<bool, 8>);
        \\  if (__builtin_bit_cast(unsigned char, mask) != 13 || !mask[2] || mask[1]) return 3;
        \\  auto wide = __builtin_convertvector(c, vec<double, 8>);
        \\  return wide[2] == 5 && sizeof(wide) == 64 ? 0 : 4;
        \\}
    , &.{});
    try refused("typedef int v4 __attribute__((vector_size(16))); int main() { v4 a = {1, 2, 3, 4, 5}; return a[0]; }", "more initializers");
    try refused("typedef float f4 __attribute__((vector_size(16))); int main() { f4 a = {1}; a = a % a; return 0; }", "integers");
}

test "complex numbers" {
    try runs(
        \\using cd = _Complex double; using cf = _Complex float;
        \\static_assert(sizeof(cd) == 16 && alignof(cd) == 8 && sizeof(cf) == 8);
        \\cd mul(cd a, cd b) { return a * b; }
        \\cf sum(cf a, float b) { return a + b; }
        \\struct S { cf z; int n; };
        \\S twice(S s) { s.z *= 2; s.n *= 2; return s; }
        \\cd start = 1.0 + 2.0i;
        \\cd nothing;
        \\int main() {
        \\  cd a = __builtin_complex(1.0, 2.0), b = 3.0 + 4.0i;
        \\  cd c = mul(a, b);
        \\  if (__real__ c != -5 || __imag__ c != 10) return 1;
        \\  if (c / b != a || c / 5 != -1.0 + 2.0i) return 2;
        \\  __imag__ c = 1; c += 2;
        \\  if (c != -3.0 + 1.0i || c == a) return 3;
        \\  if (~a != 1.0 - 2.0i || -a != -1.0 - 2.0i || a - 1 != 2.0i || 1 - a != -2.0i) return 4;
        \\  cf f = sum(a, 0.5f);
        \\  if (__real f != 1.5f || __imag f != 2 || (float)f != 1.5f) return 5;
        \\  f /= 0.5f + 0.0if;
        \\  if (__real f != 3 || __imag f != 4) return 6;
        \\  S s = twice({f, 7});
        \\  if (__imag s.z != 8 || s.n != 14) return 7;
        \\  if (!a || nothing || start != a || __imag__ 5 != 0 || __real__ 5 != 5) return 8;
        \\  cd r = a == b ? a : 2.0;
        \\  double *half = &__imag__ r;
        \\  *half = 6;
        \\  if (r != 2.0 + 6.0i) return 9;
        \\  cd z = {3};
        \\  _Complex int k = {2, 3};
        \\  k = k * k;
        \\  if (z != 3.0 || __real__ k != -5 || __imag__ k != 12) return 10;
        \\  // Where the ordinary product is no number, the library has another look.
        \\  cd far = __builtin_complex(__builtin_huge_val(), __builtin_huge_val());
        \\  return mul(far, __builtin_complex(1.0, 0.0)) == 42.0 + 43.0i ? 0 : 11;
        \\}
    , &.{});
    try refused("int main() { _Complex double a = 1.0; return a < a; }", "do not have this operator");
}

test "inline assembly for x86-64" {
    try runsOn(
        \\int add(int a, int b) { int r; __asm__("movl %1, %0\n\taddl %2, %0" : "=&r"(r) : "r"(a), "r"(b) : "cc"); return r; }
        \\template <class T> T keep(T v) { asm volatile("" : "+r"(v) : : "memory"); return v; }
        \\int main() {
        \\  asm("nop");
        \\  if (add(3, 4) != 7 || keep(5) != 5 || keep("ab")[1] != 'b') return 1;
        \\  long a = 1, b = 2;
        \\  asm volatile("xchgq %0, %1" : "+r"(a), "+r"(b));
        \\  if (a != 2 || b != 1) return 2;
        \\  unsigned char c = 255;
        \\  asm("addb $2, %0" : "+q"(c));
        \\  int m = 5;
        \\  asm("addl %1, %0" : "+m"(m) : "i"(7));
        \\  if (c != 1 || m != 12) return 3;
        \\  long l;
        \\  asm("movl %[v], %k[o]" : [o] "=a"(l) : [v] "m"(m));
        \\  int x, y, z, w[2] = {8, 9};
        \\  asm("movl $1, %0; movl $2, %1; movl $3, %2" : "=r"(x), "=r"(y), "=r"(z));
        \\  if (l != 12 || x != 1 || y != 2 || z != 3) return 4;
        \\  asm("addl $2, %0" : "=r"(x) : "0"(y));
        \\  asm("movl 4%1, %0" : "=r"(y) : "m"(w));
        \\  if (x != 4 || y != 9) return 5;
        \\  register long pinned asm("r10") = 6;
        \\  asm("addq %%r10, %0" : "+r"(l) : "r"(pinned));
        \\  asm("movl $9, %%ecx\n\tmovl %%ecx, %0" : "=r"(x) : : "ecx", "cc");
        \\  if (l != 18 || x != 9) return 6;
        \\  double d = 0, e = 2.5;
        \\  asm("movaps %1, %0" : "=x"(d) : "x"(e));
        \\  struct { int p : 4, q : 4; } bits = {1, 2};
        \\  asm("addl $1, %0" : "=r"(bits.q) : "0"(bits.p));
        \\  return d == 2.5 && bits.p == 1 && bits.q == 2 ? 0 : 7;
        \\}
    , &.{}, .x86_64);
}

test "inline assembly for ARM64" {
    try runsOn(
        \\int add(int a, int b) { int r; __asm__("add %w0, %w1, %w2" : "=r"(r) : "r"(a), "r"(b)); return r; }
        \\template <class T> T keep(T v) { asm volatile("" : "+r"(v) : : "memory"); return v; }
        \\int main() {
        \\  asm("nop");
        \\  if (add(3, 4) != 7 || keep(5) != 5) return 1;
        \\  long a = 1, r;
        \\  asm("mov x9, %1\n\tadd %0, x9, #1" : "=r"(r) : "r"(a) : "x9");
        \\  int m = 5, n;
        \\  asm("ldr %w0, %1" : "=r"(n) : "m"(m));
        \\  asm("str %w1, %0" : "=m"(m) : "r"(9));
        \\  if (r != 2 || n != 5 || m != 9) return 2;
        \\  int x, y, z;
        \\  asm("mov %w0, #1\n mov %w1, #2\n mov %w2, #3" : "=r"(x), "=r"(y), "=r"(z));
        \\  if (x != 1 || y != 2 || z != 3) return 3;
        \\  asm("add %w0, %w0, %2" : "=r"(x) : "0"(y), "I"(40));
        \\  register long pinned asm("x8") = 6;
        \\  asm("add %0, %0, x8" : "+r"(a) : "r"(pinned));
        \\  double d = 0, e = 2.5;
        \\  asm("" : "=w"(d) : "0"(e));
        \\  return x == 42 && a == 7 && d == 2.5 ? 0 : 4;
        \\}
    , &.{}, .aarch64);
}

test "asm goto" {
    // The way out of a block destroys what is in it, and what the text writes is there on every way.
    try runsOn(talking ++
        \\struct G { int n; G(int n) : n(n) {} ~G() { note(n); } };
        \\int main() {
        \\  int r = 0;
        \\  { G g(1); asm goto("jmp %l[b]" : : : : a, b); return 1; }
        \\a: return 2;
        \\b:
        \\  { G g(2); asm goto volatile("nop" : : : "memory" : a); note(3); }
        \\  asm goto("movl %1, %0; jmp %l3" : "+r"(r) : "r"(7) : : c);
        \\  return 3;
        \\c: return r - 7;
        \\}
    , &.{ 1, 3, 2 }, .x86_64);
    try runsOn(talking ++
        \\struct G { int n; G(int n) : n(n) {} ~G() { note(n); } };
        \\int main() {
        \\  int r = 0;
        \\  { G g(1); asm goto("b %l[b]" : : : : a, b); return 1; }
        \\a: return 2;
        \\b:
        \\  asm goto("mov %w0, %w1; b %l2" : "=r"(r) : "r"(7) : : c);
        \\  return 3;
        \\c: return r - 7;
        \\}
    , &.{1}, .aarch64);
    try refused("int main() { asm goto(\"nop\" : : : : ); return 0; }", "needs labels");
}

test "asm with the x87 stack and with two registers for a value" {
    try runsOn(
        \\int main() {
        \\  double a = 3, b = 5, r;
        \\  asm("fchs" : "=t"(r) : "0"(a));
        \\  if (r != -3) return 1;
        \\  asm("fchs" : "=t"(r) : "0"(a), "u"(b));
        \\  if (r != -3) return 2;
        \\  asm("fsubp" : "=t"(r) : "0"(a), "u"(b) : "st(1)");
        \\  if (r != -2) return 3;
        \\  asm("fchs" : "+t"(a));
        \\  if (a != -3) return 4;
        \\  a = 3; asm("fadd %1, %0" : "+t"(a) : "f"(b));
        \\  if (a != 8) return 6;
        \\  asm("fld %1\n\tfadd %2, %0" : "=&t"(r) : "f"(a), "f"(b));
        \\  if (r != 16) return 7;
        \\  asm("fsub %3, %0" : "=t"(r) : "0"(a), "u"(1.0), "fm"(2.5f));
        \\  if (r != 5.5) return 8;
        \\  unsigned __int128 w = ((unsigned __int128)7 << 64) | 9;
        \\  asm("xchgq %%rax, %%rdx" : "+A"(w));
        \\  if ((unsigned long)w != 7 || (unsigned long)(w >> 64) != 9) return 5;
        \\  asm("addq $1, %%rax" : "=A"(w) : "0"(w));
        \\  return (unsigned long)w != 8;
        \\}
    , &.{}, .x86_64);
    try refused("int main() { double r; asm(\"\" : \"=u\"(r)); return 0; }", "but not the first");
    try refused("int main() { double r; asm(\"\" : \"=f\"(r)); return 0; }", "needs the constraint 't' or 'u'");
    try refused("int main() { int r; asm(\"\" : \"=t\"(r)); return 0; }", "floating point number");
}

test "asm that chooses, and registers with a meaning of their own" {
    try runsOn(
        \\int main() {
        \\  int a = 5, r;
        \\  // Of `i,r` the first one is only for constants.
        \\  asm("movl %1, %0" : "=r,r"(r) : "i,r"(a));
        \\  if (r != 5) return 1;
        \\  asm("movl %1, %0" : "=r,r"(r) : "i,r"(7));
        \\  if (r != 7) return 2;
        \\  register unsigned long long sp asm("rsp"); unsigned long long now;
        \\  asm("" : "=r"(sp));
        \\  asm("movq %%rsp, %0" : "=r"(now));
        \\  if (!sp || sp - now + 4096 > 8192) return 3;
        \\  asm("movq %1, %0" : "=r"(now) : "r"(sp) : "k1");
        \\  if (sp - now + 4096 > 8192) return 4;
        \\  double d = 2, e; asm("movaps %1, %0" : "=Yz"(e) : "x"(d));
        \\  if (e != 2) return 5;
        \\  long long x, y, z, w;
        \\  asm("movq $1, %0; movq $2, %1; movq $3, %2; movq $4, %3" : "=a"(x), "=r"(y), "=r"(z), "=c"(w));
        \\  return x + 10 * y + 100 * z + 1000 * w != 4321;
        \\}
    , &.{}, .x86_64);
    // Not one register is left for the address of the last one.
    try runsOn(
        \\int main() {
        \\  long long r, m = 9;
        \\  asm("movq %1, %0" : "=a"(r) : "m"(*&m) : "rbx", "rcx", "rdx", "rsi", "rdi", "r8", "r9", "r11", "r12", "r13", "r14", "r15");
        \\  asm("addq %2, %0" : "=a"(r) : "0"(r), "g"(m) : "rbx", "rcx", "rdx", "rsi", "rdi", "r8", "r9", "r11", "r12", "r13", "r14", "r15");
        \\  return r != 18;
        \\}
    , &.{}, .x86_64);
    // The frame pointer for something else: it gets its value back, on whatever way the text ends.
    try runsOn(
        \\long long all(long long a) {
        \\  register long long p asm("rbp") = a; long long r, q;
        \\  asm("movq %%rdi, %%rax; addq %%rsi, %%rax; addq %%rdx, %%rax; addq %%rcx, %%rax; addq %%rbx, %%rax; addq %%rbp, %%rax; movq $0, %%rbp"
        \\    : "=a"(r) : "D"(1ll), "S"(2ll), "d"(3ll), "c"(4ll), "b"(5ll), "r"(p) : "r8", "r9", "r11", "r12", "r13", "r14", "r15");
        \\  asm("addq $7, %0" : "+r"(p));
        \\  asm("movq $3, %%rbp; movq %%rbp, %0" : "=r"(q) : : "rbp");
        \\  return 100 * r + 10 * q + p; }
        \\int main() { long long k = 6; k = all(k); return k != 2100 + 30 + 13; }
    , &.{}, .x86_64);
    try refused("int main() { register long long s asm(\"rsp\") = 1; asm(\"\" : : \"r\"(s)); return 0; }", "nothing can be put there");
}

test "inline assembly that is wrong or not supported" {
    try refused("int main() { int x; __asm__(\"\" : \"=f\"(x)); return x; }", "constraint");
    try refused("int main() { __asm__(\"nop\" : : : \"r77\"); return 0; }", "not known");
    try refused("int n; int main() { __asm__(\"nop\" : : \"i\"(n)); return 0; }", "must be a constant");
    try refused("int main() { int x; __asm__(\"movl %7, %0\" : \"=r\"(x)); return x; }", "asm: ");
    try refused("int main() { const int x = 1; __asm__(\"nop\" : \"=r\"(x)); return x; }", "const");
    try refused("int main() { int x = 1; __asm__(\"nop\" : \"r\"(x)); return x; }", "begins with");
    try refused("int main() { long v[3] = {}; __asm__(\"nop\" : : \"a\"(1), \"a\"(2)); return 0; }", "one register");
    try refused("int main() { __int128 x = 0; __asm__(\"\" : : \"k\"(x)); return 0; }", "values of 1, 2, 4 or 8 bytes");
    try refused("int main() { register int x asm(\"k1\") = 1; __asm__(\"\" : : \"r\"(x)); return 0; }", "a variable in this register");
    try refused("int main() { register int x asm(\"k0\") = 1; __asm__(\"\" : : \"Yk\"(x)); return 0; }", "a variable in this register");
    try refused("typedef int v __attribute__((vector_size(32))); int main() { register v x asm(\"ymm3\") = {}; __asm__(\"\" : : \"x\"(x) : \"xmm3\"); return 0; }", "more operands than registers");
    try refused("register long x asm(\"r12\"); int main() { return x; }", "outside of functions");
}

test "assembly outside of functions" {
    const x = &outcome;
    const src = "asm(\".globl twice\\ntwice: ret\"); int main() { return 0; } __asm__(\"nop\");";
    // Without a file to write to there is nobody to assemble it.
    try refused(src, "outside of functions");
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    outcome_text = &w;
    defer outcome_text = null;
    try std.testing.expect(try x.compile(src, settings[0]));
    try std.testing.expectEqualStrings("\t.text\n.globl twice\ntwice: ret\n\t.text\nnop\n", w.buffered());
}

test "static variables" {
    try runs(counted ++
        \\T first(1);
        \\int compute() { return 41; }
        \\int number = compute() + 1;
        \\const T &bound = T(2);
        \\T &once() { static T t(3); static int calls = 10; calls++; note(calls); return t; }
        \\int main() { once(); once(); note(50); return number - 42 + bound.n - 2 + once().n - 3; }
    , &.{ 1, 2, 3, 11, 12, 50, 13, -3, -2, -1 });
    try runs(
        \\struct P { int x, y; constexpr P(int a) : x(a), y(a * 2) {} };
        \\constexpr P p(4);
        \\const P *where = &p;
        \\inline int shared = 5;
        \\struct S { static const int n = 3; static inline int m = 4; int S::*f = &S::a; int a = 2; };
        \\S s;
        \\int main() { return where->y - 8 + shared - 5 + S::n - 3 + S::m - 4 + s.*s.f - 2; }
    , &.{});
}

test "built-in functions" {
    try runs(
        \\int main() {
        \\  char a[4] = "abc", b[4];
        \\  __builtin_memcpy(b, a, 4);
        \\  if (__builtin_memcmp(a, b, 4) || __builtin_strlen(b) != 3) return 1;
        \\  if (__builtin_ctz(40) != 3 || __builtin_popcountll(0xff00ff) != 16) return 2;
        \\  if (__builtin_bswap32(0x01020304) != 0x04030201) return 3;
        \\  static_assert(__builtin_ffs(0) == 0 && __builtin_ffs(-2) == 2 && __builtin_ffsll(1LL << 40) == 41 && __builtin_parity(7) == 1);
        \\  int bits = 40, none = 0;
        \\  if (__builtin_ffs(bits) != 4 || __builtin_ffs(none) != 0 || __builtin_ffsll((long long)bits << 32) != 36 || __builtin_ffsl(none) != 0) return 6;
        \\  if (__builtin_parity(bits) != 0 || __builtin_parityll(bits + 1) != 1) return 7;
        \\  if (__builtin_is_constant_evaluated()) return 4;
        \\  int n = 3;
        \\  return __builtin_expect(n == 3, 1) ? 0 : 5;
        \\}
    , &.{});
}

test "a list class" {
    try runs(
        \\template <class T> class List {
        \\  struct Node { T value; Node *next; };
        \\  Node *head = nullptr;
        \\  int n = 0;
        \\public:
        \\  List() = default;
        \\  List(const List &) = delete;
        \\  ~List() { while (head) { Node *x = head; head = x->next; delete x; } }
        \\  void push(const T &v) { head = new Node{v, head}; n++; }
        \\  struct Iterator {
        \\    Node *at;
        \\    T &operator*() const { return at->value; }
        \\    Iterator &operator++() { at = at->next; return *this; }
        \\    bool operator!=(const Iterator &o) const { return at != o.at; }
        \\  };
        \\  Iterator begin() { return {head}; }
        \\  Iterator end() { return {nullptr}; }
        \\  int size() const { return n; }
        \\};
        \\int main() {
        \\  List<long> l;
        \\  for (int i = 1; i <= 10; i++) l.push(i * i);
        \\  long s = 0;
        \\  for (long &x : l) { x++; s += x; }
        \\  return !(s == 395 && l.size() == 10);
        \\}
    , &.{});
}

test "virtual functions" {
    try runs(
        \\struct A { int k = 1; virtual int f() { return k; } virtual int g(int x) { return x + f(); } virtual ~A() {} };
        \\struct B : A { int m = 20; int f() override { return m; } };
        \\struct C final : B { int g(int x) override { return B::g(x) * 2; } };
        \\int call(A &a) { return a.g(3); }
        \\int main() {
        \\  A a; B b; C c;
        \\  if (call(a) != 4 || call(b) != 23 || call(c) != 46) return 1;
        \\  A copy = b;
        \\  if (call(copy) != 4) return 2;
        \\  copy = c;
        \\  A *p = &c;
        \\  return !(call(copy) == 4 && p->g(1) == 42 && p->A::f() == 1 && c.g(0) == 40 && sizeof(B) == 16);
        \\}
    , &.{});
    // The table is where the key function is; a function with several floats goes through it too.
    try runs(
        \\struct V { float x, y, z; };
        \\struct Shape { virtual V corner(V by) const = 0; virtual int sides() const; int n; Shape(int n) : n(n) {} };
        \\int Shape::sides() const { return n; }
        \\struct Box : Shape { V at; Box(V at) : Shape(4), at(at) {} V corner(V by) const override { return {at.x + by.x, at.y + by.y, at.z + by.z}; } };
        \\int main() { Box b({1, 2, 3}); const Shape &s = b; V v = s.corner({10, 20, 30}); return !(v.x == 11 && v.y == 22 && v.z == 33 && s.sides() == 4); }
    , &.{});
    // A constant object has its table as well.
    try runs(
        \\struct A { int n; constexpr A(int n) : n(n) {} virtual int f() const { return n; } };
        \\struct B : A { constexpr B() : A(7) {} int f() const override { return n + 1; } };
        \\B one; const B many[2]; constexpr B fixed;
        \\int main() { const A *p[4] = {&one, &many[0], &many[1], &fixed}; int s = 0; for (const A *a : p) s += a->f(); return s - 32; }
    , &.{});
}

const talking =
    \\extern "C" void note(int);
    \\
;

test "virtual functions while an object is made and destroyed" {
    try runs(talking ++
        \\struct A { A() { say(); } virtual ~A() { say(); } void say() { note(id()); } virtual int id() { return 1; } };
        \\struct M { int n; M(int n) : n(n) { note(n); } ~M() { note(-n); } };
        \\struct B : A { M m; B() : m(50) { say(); } ~B() override { say(); } int id() override { return 2; } };
        \\struct C : B { C() { say(); } ~C() { say(); } int id() override { return 3; } };
        \\int main() { A *p = new C; note(100); delete p; A *q = new A; delete q; delete (A *)nullptr; return 0; }
    , &.{ 1, 50, 2, 3, 100, 3, 2, -50, 1, 1, 1 });
    try runs(talking ++
        \\using size_t = decltype(sizeof 0);
        \\void operator delete(void *) noexcept;
        \\struct A { virtual ~A() {} static void operator delete(void *p, size_t n) { note(n); ::operator delete(p); } long a; };
        \\struct B : A { long b[3]; };
        \\int main() { A *p = new B; delete p; B *q = new B; q->~B(); A::operator delete(q, 5); return 0; }
    , &.{ 40, 5 });
}

test "several bases, thunks and covariant results" {
    try runs(talking ++
        \\struct A { long a = 1; virtual int f() { return 1; } virtual ~A() { note(1); } };
        \\struct B { long b = 2; virtual int g(int x) { return x; } virtual B *self() { return this; } virtual ~B() { note(2); } };
        \\struct C : A, B { long c = 3; int f() override { return 10 + c; } int g(int x) override { return x * c; } C *self() override { return this; } ~C() { note(3); } };
        \\struct D : C { D *self() override { return this; } int g(int x) override { return x - 1; } };
        \\int main() {
        \\  C c; D d;
        \\  B *b = &c, *e = &d; A *a = &c;
        \\  if ((void *)b == (void *)&c || a->f() != 13 || b->g(5) != 15 || e->g(5) != 4) return 1;
        \\  if (b->self() != b || c.self() != &c || e->self() != e || d.self() != &d) return 2;
        \\  B *h = new D; delete h;
        \\  return b->b - 2 + ((C *)b)->c - 3;
        \\}
    , &.{ 3, 2, 1, 3, 2, 1, 3, 2, 1 });
}

test "virtual bases" {
    try runs(talking ++
        \\struct V { int v; V(int v) : v(v) { note(v); } ~V() { note(-v); } };
        \\struct L : virtual V { int l; L() : V(100), l(2) { note(l + v); } ~L() { note(-2); } };
        \\struct R : virtual V { int r; R() : V(200), r(3) { note(r + v); } ~R() { note(-3); } };
        \\struct D : L, R { int d; D() : V(1), d(4) { note(d + v); } ~D() { note(-4); } };
        \\int get(V &v) { return v.v; }
        \\int left(L *l) { return l->v + l->l; }
        \\int main() {
        \\  { D d; d.v = 7; if (get(d) != 7 || left(&d) != 9 || (V *)(L *)&d != (V *)(R *)&d) return 1; D e = d; e.v = 8; d = e; if (d.v != 8) return 2; }
        \\  L l; V *n = (L *)nullptr;
        \\  return left(&l) - 102 + (n != nullptr);
        \\}
    , &.{ 1, 3, 4, 5, -4, -3, -2, -8, -4, -3, -2, -8, 100, 102, -2, -100 });
    // Which function is called while a base with virtual bases is made: that of the base.
    try runs(talking ++
        \\struct I { virtual int id() = 0; virtual ~I() {} void say() { note(id()); } };
        \\struct V : virtual I { int x = 5; int id() override { return 1; } V() { say(); } ~V() { say(); } };
        \\struct W : virtual V { int y = 6; int id() override { return y; } W() { say(); } ~W() { say(); } };
        \\struct X : virtual V { int z = 7; X() { V::say(); } virtual int more() { return z + x; } };
        \\struct Z : W, X { int w = 8; int id() override { return w; } int more() override { return w * 10; } Z() { say(); } ~Z() { say(); } };
        \\int main() {
        \\  I *p = new Z; p->say();
        \\  X *x = static_cast<Z *>(dynamic_cast<W *>(p));
        \\  note(x->more()); x->say(); V &v = *x; v.say();
        \\  delete p; X only; note(only.more());
        \\  return 0;
        \\}
    , &.{ 1, 6, 1, 8, 8, 80, 8, 8, 8, 6, 1, 1, 1, 12, 1 });
    try runs(
        \\struct A { int a = 1; virtual A *self() { return this; } };
        \\struct B : virtual A { int b = 2; B *self() override { return this; } };
        \\struct C : B { long c = 3; C *self() override { return this; } };
        \\int main() { C c; A &a = c; B &b = c; B plain; A &p = plain; return !(a.self() == &a && b.self() == &b && c.self() == &c && p.self() == &p && b.self()->a == 1); }
    , &.{});
}

test "pointers to virtual functions" {
    try runs(
        \\struct A { int k = 3; virtual int f(int x) { return x; } virtual int g(int x) { return x + k; } int h(int x) { return x - k; } };
        \\struct P { long p = 9; virtual int o() { return 1; } };
        \\struct B : P, A { int g(int x) override { return x * k; } };
        \\int (A::*const table[3])(int) = {&A::f, &A::g, &A::h};
        \\int main() {
        \\  B b; A a; A *p = &b; int s = 0;
        \\  for (auto m : table) s = s * 100 + (p->*m)(10) + (a.*m)(1);
        \\  int (B::*n)(int) = &A::g; int (A::*first)(int) = &A::f, (A::*null)(int) = nullptr;
        \\  if (s != 113405 || (b.*n)(5) != 15 || !first || null || first == null || first == &A::g) return 1;
        \\  return first == table[0] ? 0 : 2;
        \\}
    , &.{});
}

const typeinfo =
    \\namespace std { class type_info { public: virtual ~type_info(); const char *name() const { return __name; } bool operator==(const type_info &o) const { return __name == o.__name; } protected: const char *__name; }; }
    \\
;

test "dynamic_cast and typeid" {
    try runs(typeinfo ++
        \\struct A { long a; virtual ~A() {} };
        \\struct B { long b; virtual ~B() {} };
        \\struct C : A, B { long c; };
        \\struct D : C { };
        \\struct E : private A { virtual void e() {} };
        \\struct V : virtual A { }; struct W : virtual A { }; struct X : V, W, B { };
        \\int main() {
        \\  C c; D d; A a; X x; E e;
        \\  A *p = &c; B *q = &d; A *none = nullptr; A *y = &x;
        \\  if (dynamic_cast<C *>(p) != &c || dynamic_cast<D *>(p) || dynamic_cast<D *>(q) != &d) return 1;
        \\  if (dynamic_cast<A *>(q) != (A *)&d || dynamic_cast<B *>(&a) || dynamic_cast<C *>(none)) return 2;
        \\  if (dynamic_cast<void *>(q) != (void *)&d || &dynamic_cast<const C &>(*q) != &d) return 3;
        \\  if (dynamic_cast<X *>(y) != &x || dynamic_cast<W *>(y) != (W *)&x || dynamic_cast<B *>(y) != (B *)&x) return 4;
        \\  if (dynamic_cast<B *>(&e)) return 5;
        \\  if (!(typeid(*p) == typeid(C)) || typeid(*q) == typeid(C) || !(typeid(a) == typeid(const A &)) || &typeid(int) != &typeid(const int)) return 6;
        \\  const char *n = typeid(*q).name(), *m = typeid(C *const *).name();
        \\  return n[0] == '1' && n[1] == 'D' && n[2] == 0 && m[0] == 'P' && m[1] == 'K' && m[2] == 'P' && m[3] == '1' && m[4] == 'C' ? 0 : 7;
        \\}
    , &.{});
}

const throwing =
    \\extern "C" void note(int);
    \\struct G { int n; G(int n) : n(n) { note(n); } G(const G &o) : n(o.n + 1) { note(n); } ~G() { note(-n); } };
    \\struct T { int n; T(int n) : n(n) { if (n < 0) throw n; note(n); } ~T() { note(-n); } };
    \\void fail(int n) { throw n; }
    \\
;

test "throw and catch" {
    try runs(
        \\struct A { int a; }; struct B { virtual ~B() {} int b = 7; }; struct C : A, B { int c = 9; };
        \\int f(int k) {
        \\  try {
        \\    switch (k) {
        \\      case 0: throw 5;
        \\      case 1: throw 2.5;
        \\      case 2: throw A{4};
        \\      case 3: throw C{};
        \\      case 4: { static int x = 3; throw &x; }
        \\      case 5: throw "abc";
        \\      case 6: { static C c; throw &c; }
        \\      case 7: throw 'c';
        \\      case 8: throw nullptr;
        \\    }
        \\  } catch (int i) { return i; }
        \\  catch (const double &d) { return d * 4; }
        \\  catch (B &b) { return b.b; }
        \\  catch (A a) { return a.a * 10; }
        \\  catch (int *p) { return *p + 100; }
        \\  catch (const char *s) { return s[2]; }
        \\  catch (B *b) { return b->b + 200; }
        \\  catch (...) { return 77; }
        \\  return -1;
        \\}
        \\int main() {
        \\  const int want[] = {5, 10, 40, 7, 103, 'c', 207, 77};
        \\  for (int i = 0; i < 8; i++) if (f(i) != want[i]) return i + 1;
        \\  return f(9) == -1 ? 0 : 20;
        \\}
    , &.{});
    try runs(throwing ++
        \\int g(int n) { try { G a(1); fail(n); } catch (long) { return 1; } catch (char) { return 2; } return 3; }
        \\int main() { try { G b(2); return g(8); } catch (int n) { return n - 8; } }
    , &.{ 2, 1, -1, -2 });
}

test "exception objects live as long as their handlers" {
    try runs(throwing ++
        \\int main() {
        \\  try { throw G(1); } catch (G &g) { note(100 + g.n); }
        \\  note(0);
        \\  try { throw G(5); } catch (G g) { note(100 + g.n); }
        \\  note(0);
        \\  try { try { throw G(9); } catch (G &g) { g.n = 20; throw; } } catch (const G &g) { note(g.n + 1); }
        \\  try { try { fail(3); } catch (int n) { throw G(n * 10); } } catch (G &) { return 0; }
        \\  return 1;
        \\}
    , &.{ 1, 101, -1, 0, 5, 6, 106, -6, -5, 0, 9, 21, -20, 30, -30 });
}

test "what an exception destroys" {
    // Members, bases, elements, temporaries, memory: only what is there.
    try runs(throwing ++
        \\struct M { T a, b, c; M(int n) : a(1), b(2), c(n) { note(50); } };
        \\struct D : T { T m; D(int n) : T(4), m(5) { note(6); fail(n); } ~D() { note(99); } };
        \\struct L : T { T m; L() : L(1) { fail(3); } L(int n) : T(n), m(7) {} ~L() { note(98); } };
        \\template <class F> int in(F f) { try { f(); } catch (int n) { note(1000 + n); return 0; } return 1; }
        \\int sum(const T &a, const T &b, int c) { return c; }
        \\int main() {
        \\  int bad = 0;
        \\  bad += in([] { M m(-1); });
        \\  bad += in([] { D d(2); });
        \\  bad += in([] { L l; });
        \\  bad += in([] { T a[3] = {11, 12, -13}; });
        \\  bad += in([] { sum(T(14), T(15), (fail(4), 1)); });
        \\  bad += in([] { new M(-2); });
        \\  bad += in([] { T *p = new T[3]{16, 17, -18}; });
        \\  bad += in([] { T a(19); { T b(20); } T c(-21); });
        \\  return bad;
        \\}
    , &.{ 1, 2, -2, -1, 999, 4, 5, 6, -5, -4, 1002, 1, 7, 98, -7, -1, 1003, 11, 12, -12, -11, 987, 14, 15, -15, -14, 1004, 1, 2, -2, -1, 998, 16, 17, -17, -16, 982, 19, 20, -20, -19, 979 });
    try runs(throwing ++
        \\int made = 0;
        \\struct N { int n; N() : n(++made) { if (n == 7) throw n; note(n); } ~N() { note(-n); } };
        \\int main() { try { N *p = new N[9]; return 1; } catch (int n) { return n - 7; } }
    , &.{ 1, 2, 3, 4, 5, 6, -6, -5, -4, -3, -2, -1 });
}

test "ways out of try and handlers" {
    try runs(throwing ++
        \\int f(int k) {
        \\  for (int i = 0; i < 4; i++) {
        \\    try { G g(i + 1); if (i == k) break; if (i == 1) continue; fail(i); }
        \\    catch (int n) { G h(10 + n); if (n == 0) continue; if (k == 9) goto out; return n; }
        \\  }
        \\  return 50;
        \\out:
        \\  return 60;
        \\}
        \\int main() { return f(0) == 50 && f(9) == 60 && f(5) == 2 ? 0 : 1; }
    , &.{ 1, -1, 1, -1, 10, -10, 2, -2, 3, -3, 12, -12, 1, -1, 10, -10, 2, -2, 3, -3, 12, -12 });
    try runs(throwing ++
        \\int once(int n) { static T t(n); return t.n; }
        \\int whole(int n) try { T t(n); return n; } catch (int k) { return k * 2; }
        \\int main() {
        \\  try { once(-3); return 1; } catch (int n) { if (n != -3) return 2; }
        \\  if (once(4) != 4 || once(-5) != 4) return 3;
        \\  return whole(6) == 6 && whole(-6) == -12 ? 0 : 4;
        \\}
    , &.{ 4, 6, -6, -4 });
}

test "variables changed before an exception" {
    try runs(throwing ++
        \\int main() {
        \\  int a = 1, s = 0;
        \\  for (int i = 0; i < 5; i++) try { a += i; if (i & 1) fail(a); a *= 2; } catch (int n) { s += n + a; a++; }
        \\  return s == 36 && a == 40 ? 0 : 1;
        \\}
    , &.{});
}

test "operator delete of the class, and with the arguments of new" {
    try runs(throwing ++
        \\using size_t = decltype(sizeof 0);
        \\void *operator new(size_t); void operator delete(void *) noexcept;
        \\struct Pool { char mem[64]; };
        \\void *operator new(size_t n, Pool &p) { note(1); return p.mem; }
        \\void operator delete(void *q, Pool &p) { note(q == p.mem ? 2 : 3); }
        \\struct A { A(int n) { fail(n); } static void *operator new(size_t n) { note(n); return ::operator new(n); } static void operator delete(void *p) { note(5); ::operator delete(p); } long a; };
        \\int main() {
        \\  Pool p;
        \\  try { new (p) T(-1); return 1; } catch (int) {}
        \\  try { new A(1); return 2; } catch (int) {}
        \\  return 0;
        \\}
    , &.{ 1, 2, 8, 5 });
}

test "destructors that throw" {
    try runs(throwing ++
        \\struct X { T a, b; X() : a(1), b(2) {} ~X() noexcept(false) { fail(3); } };
        \\int main() { try { X x; } catch (int n) { return n - 3; } return 1; }
    , &.{ 1, 2, -2, -1 });
    try terminates(throwing ++
        \\struct X { ~X() noexcept(false) { fail(3); } };
        \\int main() { try { X x; fail(1); } catch (int n) { note(n); } return 1; }
    , &.{});
}

test "functions that must not throw" {
    try terminates(throwing ++
        \\void f() noexcept { note(1); fail(2); }
        \\int main() { try { f(); } catch (int) { note(3); } return 1; }
    , &.{1});
    try runs(throwing ++
        \\int f(int n) noexcept { try { fail(n); } catch (int k) { return k; } return 0; }
        \\int main() { return f(4) - 4; }
    , &.{});
    try terminates(throwing ++
        \\void f() noexcept { try { fail(2); } catch (char) { note(1); } }
        \\int main() { try { f(); } catch (int) { note(3); } return 1; }
    , &.{});
    try terminates("struct D { ~D() { throw 1; } }; int main() { try { D d; } catch (int) { return 1; } return 2; }", &.{});
    try terminates("int main() { throw 1; }", &.{});
}

test "a try around a constructor or destructor" {
    try runs(counted ++
        \\struct A {
        \\  T a, b;
        \\  A(int k) try : a(k), b((k > 5 ? throw 7 : k) + 1) { note(100 + k); if (k == 2) throw 8; if (k == 3) return; note(99); }
        \\  catch (int e) { note(500 + e); }
        \\};
        \\int main() {
        \\  { A a(1); }
        \\  try { A a(2); } catch (int e) { note(e); }
        \\  { A a(3); }
        \\  try { A a(6); } catch (int e) { note(e); }
        \\  return 0;
        \\}
    , &.{ 1, 2, 101, 99, -2, -1, 2, 3, 102, -3, -2, 508, 8, 3, 4, 103, -4, -3, 6, -6, 507, 7 });
    // The parts are gone when a handler runs; without `return` it throws again.
    try runs(counted ++
        \\struct V { int k; V(int k) : k(k) {} ~V() { note(70 + k); } };
        \\struct B : virtual V {
        \\  T a; bool stays;
        \\  B(int k, bool s) : V(k), a(k), stays(s) {}
        \\  ~B() noexcept(false) try { note(40); throw 5; } catch (int e) { note(e); if (e == 5 && kept) return; }
        \\  static bool kept;
        \\};
        \\bool B::kept = true;
        \\int main() {
        \\  { B b(1, true); }
        \\  B::kept = false;
        \\  try { B b(2, false); } catch (int e) { note(e + 1); }
        \\  return 0;
        \\}
    , &.{ 1, 40, -1, 71, 5, 2, 40, -2, 72, 5, 6 });
    // One that must not throw may still handle what its body throws.
    try runs(counted ++
        \\struct D { T a{1}; ~D() try { throw 1; } catch (int) { note(50); return; } };
        \\template <class U> struct E { U u; E() try : u(9) { throw 'c'; } catch (char) { note(60); } };
        \\int main() { { D d; } try { E<T> e; } catch (char c) { return c - 'c'; } return 1; }
    , &.{ 1, -1, 50, 9, -9, 60 });
    try terminates("struct D { ~D() try { throw 1; } catch (int) {} }; int main() { D d; return 0; }", &.{});
}

test "what is wrong or has no code yet is said" {
    try refused("struct A { int n; A() try : n(1) { throw 1; } catch (...) { return; } }; int main() { A a; return a.n; }", "cannot return");
    try refused("int main() { try { } catch (int &&x) { } return 0; }", "rvalue");
    try refused("struct A; int main() { try { } catch (A &) { } return 0; }", "not complete");
    try refused("void f(); int main() { throw f(); }", "void");
    try refused("void f(); int main() { goto in; try { f(); in:; } catch (...) { } return 0; }", "a jump into");
}

test "functions of the C library by their other names" {
    try runs(
        \\#define INF __builtin_huge_val()
        \\#define NAN __builtin_nan("")
        \\static_assert(__builtin_isnan(NAN) && !__builtin_isnan(1.0) && __builtin_isinf(-INF) && __builtin_isfinite(3) && __builtin_signbit(-0.0f));
        \\static_assert(__builtin_isnormal(1e-300) && !__builtin_isnormal(1e-40f) && __builtin_isunordered(1, NAN) && __builtin_islessgreater(1, 2.5));
        \\static_assert(__builtin_fpclassify(1, 2, 3, 4, 5, 0.0) == 5 && __builtin_fpclassify(1, 2, 3, 4, 5, 1.5) == 3 && __builtin_fpclassify(1, 2, 3, 4, 5, NAN) == 1);
        \\static_assert(__builtin_fabs(-2.5) == 2.5 && __builtin_floorf(-1.5f) == -2 && __builtin_copysign(3.0, -0.0) == -3 && __builtin_sqrt(6.25) == 2.5);
        \\static_assert(__builtin_strcmp("abc", "abd") < 0 && __builtin_strncmp("abc", "abd", 2) == 0 && __builtin_wcslen(L"four") == 4 && *__builtin_strchr("xyz", 'y') == 'y');
        \\static_assert(*__builtin_char_memchr("xyz", 'z', 3) == 'z' && ::__builtin_abs(-5) == 5);
        \\int kind(double d) { return __builtin_fpclassify(1, 2, 3, 4, 5, d); }
        \\int kinds(float d) { return (__builtin_isnan(d) ? 1 : 0) | (__builtin_isinf(d) ? 2 : 0) | (__builtin_isfinite(d) ? 4 : 0) | (__builtin_isnormal(d) ? 8 : 0) | (__builtin_signbit(d) ? 16 : 0); }
        \\int main() {
        \\  double zero = 0, nan = NAN; float tiny = 1e-40f;
        \\  if (kind(nan) != 1 || kind(-INF) != 2 || kind(-7) != 3 || kind(5e-324) != 4 || kind(-0.0) != 5) return 1;
        \\  if (kinds(NAN) & ~16 & ~1 || kinds(INF) != 2 || kinds(-INF) != 18 || kinds(1) != 12 || kinds(-tiny) != 20 || kinds(-0.0f) != 20) return 2;
        \\  if (__builtin_fabs(zero - 3) != 3 || __builtin_copysign(5.0, zero - 1) != -5 || __builtin_copysign(-5.0, zero) != 5) return 3;
        \\  if (__builtin_sqrt(zero + 9) != 3 || __builtin_abs(-4) != 4 || __builtin_llabs(-(1ll << 40)) != 1ll << 40) return 4;
        \\  if (__builtin_isgreater(nan, 1) || !__builtin_isless(zero, 1) || !__builtin_isunordered(zero, nan)) return 5;
        \\  double s = __builtin_nans("");
        \\  return __builtin_isnan(s) ? 0 : 6;
        \\}
    , &.{});
}

test "bits of integers of every width" {
    try runs(
        \\typedef unsigned __int128 W; typedef unsigned _BitInt(21) B; typedef unsigned char C;
        \\static_assert(__builtin_clzg((C)1) == 7 && __builtin_ctzg((C)0, 9) == 9 && __builtin_popcountg((W)-1) == 128 && __builtin_clzg((B)1) == 20);
        \\static_assert(__builtin_bswapg((unsigned short)0x1234) == 0x3412);
        \\template <class T> bool is(T x, int first, int last, int n) { return __builtin_clzg(x, 1000) == first && __builtin_ctzg(x, 1000) == last && __builtin_popcountg(x) == n; }
        \\int main() {
        \\  if (!is((C)0x18, 3, 3, 2) || !is((unsigned short)0, 1000, 1000, 0) || !is(0x80000000u, 0, 31, 1)) return 1;
        \\  if (!is((W)3 << 100, 26, 100, 2) || !is((W)5, 125, 0, 2) || !is((W)0, 1000, 1000, 0)) return 2;
        \\  if (!is((B)6, 18, 1, 2) || !is(1ull << 33, 30, 33, 1)) return 3;
        \\  W w = ((W)0x0102030405060708 << 64) | 0x1112131415161718;
        \\  if ((unsigned long long)__builtin_bswap128(w) != 0x0807060504030201 || __builtin_bswapg(0x01020304u) != 0x04030201u) return 4;
        \\  return 0;
        \\}
    , &.{});
}

test "offsets of members" {
    try runs(
        \\struct A { int a; struct { char x; union { short s; char c[6]; }; } in; };
        \\struct B : A { long b[3]; union { int u; float f; }; };
        \\static_assert(__builtin_offsetof(A, in.c[3]) == 9 && __builtin_offsetof(B, b[2]) == 32 && __builtin_offsetof(B, f) == 40 && __builtin_offsetof(B, in) == 4);
        \\template <class T> struct Tail { struct S { [[no_unique_address]] T t; char first; }; static const unsigned long size = __builtin_offsetof(S, first); };
        \\struct P { P(); int i; char c; };
        \\static_assert(Tail<int>::size == 4 && Tail<P>::size == 5);
        \\int main() { return 0; }
    , &.{});
    try refused("struct A { int n : 3; }; int main() { return __builtin_offsetof(A, n); }", "has no offset");
}

test "attributes for the linker" {
    var buf: [1 << 16]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    outcome_text = &w;
    defer outcome_text = null;
    const x = &outcome;
    try std.testing.expect(try x.compile(
        \\extern "C" {
        \\int real_one(int n) { return n + 1; }
        \\extern __typeof(real_one) other __attribute__((weak, alias("real_one")));
        \\int third(int) __attribute__((visibility("hidden"), alias("real_one")));
        \\__attribute__((section("notes"))) int kept = 5;
        \\void first() __attribute__((constructor(200)));
        \\void first() { }
        \\__attribute__((destructor)) static void last() { }
        \\}
        \\struct S { S(); int n; };
        \\S late;
        \\S early __attribute__((init_priority(101)));
        \\namespace __attribute__((visibility("hidden"))) inside { struct T { void f(); }; void T::f() {} void g() {} }
        \\int main() { return other(1) + third(2) + kept; }
    , settings[0]));
    const m = &x.m;
    const Got = struct {
        fn of(y: *const module.Module, z: *Outcome, name: []const u8) !*module.Global {
            return y.globals.at(y.links.get(try z.bench.symbols.intern(name)) orelse return error.Missing);
        }
    };
    try std.testing.expectEqualStrings("notes", (try Got.of(m, x, "kept")).section.?);
    for ([_][]const u8{ "third", "_ZN6inside1T1fEv", "_ZN6inside1gEv" }) |name| try std.testing.expectEqual(unit.Visibility.hidden, (try Got.of(m, x, name)).visibility);
    try std.testing.expectEqual(unit.Visibility.default, (try Got.of(m, x, "real_one")).visibility);
    try std.testing.expectEqual(@as(u32, 2), m.starts);
    try m.finishText();
    const text = w.buffered();
    for ([_][]const u8{ "\t.weak other\n", "\t.set other, real_one\n", "\t.hidden third\n", "\t.set third, real_one\n" }) |s| {
        if (std.mem.indexOf(u8, text, s) == null) {
            std.debug.print("'{s}' is not in:\n{s}", .{ s, text });
            return error.TestExpectedEqual;
        }
    }
    // What an alias stands for is known at the end of the text.
    try std.testing.expect(try x.compile("extern \"C\" int f() __attribute__((alias(\"g\"))); int main() { return f(); }", settings[0]));
    try std.testing.expectError(error.Invalid, x.m.finishText());
    try std.testing.expectEqual(1, x.bench.log.errors);
}

test "weak names: attributes and #pragma weak" {
    var buf: [1 << 16]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    outcome_text = &w;
    defer outcome_text = null;
    const x = &outcome;
    try std.testing.expect(try x.compile(
        \\extern "C" int before(int);
        \\#pragma weak before
        \\#pragma weak behind
        \\extern "C" { int behind(int); int strong(int); extern int data __attribute__((weak)); }
        \\bool is_there = behind != nullptr;
        \\bool other_there = &data;
        \\int main() { return (before != nullptr ? before(1) : 2) + (behind ? behind(1) : 3) + strong(1); }
    , settings[0]));
    try x.m.finishText();
    const text = w.buffered();
    for ([_][]const u8{ "\t.weak before\n", "\t.weak behind\n", "\t.weak data\n" }) |s| try std.testing.expect(std.mem.indexOf(u8, text, s) != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\t.weak strong\n") == null);
    // Both variables get their values when the program runs.
    try std.testing.expect(x.m.starts != 0);
    try std.testing.expect(!try x.compile("extern \"C\" int f(); extern \"C\" int g();\n#pragma weak f = g\nint main() { return f(); }", settings[0]));
}

test "static data with numbers as pointers needs no code" {
    const x = &outcome;
    try std.testing.expect(try x.compile(
        \\typedef void (*handler)(int);
        \\void *const failed = (void *)-1;
        \\extern const unsigned long ignore, error;
        \\const unsigned long ignore = (unsigned long)(handler)1, error = (unsigned long)(handler)-1;
        \\int number;
        \\char *bytes = reinterpret_cast<char *>(&number);
        \\struct S { handler h; void *p; } s = { (handler)1, reinterpret_cast<void *>(16) };
        \\int main() {
        \\  if (failed != (void *)-1 || ignore != 1 || error != -1UL) return 1;
        \\  if (s.h != (handler)1 || (unsigned long)s.p != 16) return 2;
        \\  *bytes = 1;
        \\  return number == 0 ? 3 : 0;
        \\}
    , settings[0]));
    try std.testing.expectEqual(@as(u32, 0), x.m.starts);
    // In a constant expression they are not allowed.
    try std.testing.expect(!try x.compile("constexpr void *p = (void *)1; int main() { return p != nullptr; }", settings[0]));
}

test "templates of the compiler" {
    try runs(
        \\template <class T, T... I> struct Seq { static constexpr int n = sizeof...(I); static constexpr int sum = (0 + ... + (int)I); };
        \\template <class T, T N> using make = __make_integer_seq<Seq, T, N>;
        \\static_assert(make<int, 5>::sum == 10 && make<unsigned long, 0>::n == 0);
        \\template <unsigned long N, class... T> using at = __type_pack_element<N, T...>;
        \\static_assert(__is_same(at<1, char, int, long>, int) && __is_same(__type_pack_element<0, char>, char));
        \\template <class T> struct Two { T a, b; };
        \\static_assert(__has_unique_object_representations(int) && !__has_unique_object_representations(float) && __has_unique_object_representations(Two<int>));
        \\struct Gap { char c; int n; }; struct S { S(int); };
        \\static_assert(!__has_unique_object_representations(Gap) && !__has_unique_object_representations(Two<Gap>[2]));
        \\static_assert(__reference_constructs_from_temporary(const S &, int) && !__reference_constructs_from_temporary(const S &, S &) && __reference_converts_from_temporary(int &&, long));
        \\int main() { return 0; }
    , &.{});
}

/// What <compare>, <tuple> and <initializer_list> have, as small as it goes.
const library =
    \\namespace std {
    \\inline namespace v1 {
    \\struct Zero { constexpr Zero(int) {} };
    \\struct partial_ordering {
    \\  signed char v;
    \\  static const partial_ordering less, equivalent, greater, unordered;
    \\  friend constexpr bool operator==(partial_ordering a, Zero) { return a.v == 0; }
    \\  friend constexpr bool operator<(partial_ordering a, Zero) { return a.v == -1; }
    \\  friend constexpr bool operator>(partial_ordering a, Zero) { return a.v == 1; }
    \\  friend constexpr bool operator<=(partial_ordering a, Zero) { return a.v == 0 || a.v == -1; }
    \\  friend constexpr bool operator>=(partial_ordering a, Zero) { return a.v == 0 || a.v == 1; }
    \\  friend constexpr bool operator<(Zero, partial_ordering a) { return a.v == 1; }
    \\  friend constexpr bool operator>(Zero, partial_ordering a) { return a.v == -1; }
    \\  friend constexpr partial_ordering operator<=>(partial_ordering a, Zero) { return a; }
    \\  friend constexpr partial_ordering operator<=>(Zero, partial_ordering a) { return partial_ordering{(signed char)(a.v == 2 ? 2 : -a.v)}; }
    \\};
    \\inline constexpr partial_ordering partial_ordering::less{-1};
    \\inline constexpr partial_ordering partial_ordering::equivalent{0};
    \\inline constexpr partial_ordering partial_ordering::greater{1};
    \\inline constexpr partial_ordering partial_ordering::unordered{2};
    \\struct strong_ordering {
    \\  signed char v;
    \\  static const strong_ordering less, equal, equivalent, greater;
    \\  constexpr operator partial_ordering() const { return partial_ordering{v}; }
    \\  friend constexpr bool operator==(strong_ordering a, Zero) { return a.v == 0; }
    \\  friend constexpr bool operator<(strong_ordering a, Zero) { return a.v < 0; }
    \\  friend constexpr bool operator>(strong_ordering a, Zero) { return a.v > 0; }
    \\  friend constexpr bool operator<=(strong_ordering a, Zero) { return a.v <= 0; }
    \\  friend constexpr bool operator>=(strong_ordering a, Zero) { return a.v >= 0; }
    \\  friend constexpr bool operator<(Zero, strong_ordering a) { return a.v > 0; }
    \\  friend constexpr bool operator>(Zero, strong_ordering a) { return a.v < 0; }
    \\  friend constexpr strong_ordering operator<=>(strong_ordering a, Zero) { return a; }
    \\  friend constexpr strong_ordering operator<=>(Zero, strong_ordering a) { return strong_ordering{(signed char)-a.v}; }
    \\};
    \\inline constexpr strong_ordering strong_ordering::less{-1};
    \\inline constexpr strong_ordering strong_ordering::equal{0};
    \\inline constexpr strong_ordering strong_ordering::equivalent{0};
    \\inline constexpr strong_ordering strong_ordering::greater{1};
    \\template <class T> class initializer_list {
    \\  const T *p; unsigned long n;
    \\  constexpr initializer_list(const T *p, unsigned long n) : p(p), n(n) {}
    \\public:
    \\  constexpr initializer_list() : p(nullptr), n(0) {}
    \\  constexpr unsigned long size() const { return n; }
    \\  constexpr const T *begin() const { return p; }
    \\  constexpr const T *end() const { return p + n; }
    \\};
    \\template <class T> struct tuple_size;
    \\template <class T> struct tuple_size<const T> : tuple_size<T> {};
    \\template <unsigned long N, class T> struct tuple_element;
    \\template <unsigned long N, class T> struct tuple_element<N, const T> { using type = const typename tuple_element<N, T>::type; };
    \\}
    \\}
    \\
;

test "three-way comparisons of numbers" {
    try runs(library ++
        \\enum class E : unsigned char { a, b };
        \\static_assert((1 <=> 2) < 0 && (2 <=> 1) > 0 && (3 <=> 3) == 0 && ('a' <=> 98) < 0 && (E::b <=> E::a) > 0);
        \\static_assert(__is_same(decltype(1 <=> 2), std::strong_ordering) && __is_same(decltype(1 <=> 2.0), std::partial_ordering));
        \\int n = 0;
        \\int next() { return ++n; }
        \\int main() {
        \\  double nan = __builtin_nan(""); int xs[3];
        \\  auto o = nan <=> 1.0;
        \\  if (o == 0 || o < 0 || o > 0) return 1;
        \\  if ((next() <=> 1) != 0 || n != 1) return 2;
        \\  if (!((&xs[2] <=> xs) > 0) || (2.5 <=> 2.5) != 0) return 3;
        \\  return 0;
        \\}
    , &.{});
    try refused("int main() { return (1 <=> 2) < 0; }", "<compare>");
    try refused(library ++ "int main() { int a; void (*f)() = 0; a <=> f; return 0; }", "cannot compare");
}

test "comparisons by default" {
    try runs(library ++
        \\struct Base { int a; auto operator<=>(const Base &) const = default; };
        \\struct A : Base { char name[3]; long b; auto operator<=>(const A &) const = default; };
        \\constexpr A x{{1}, "ab", 5}, y{{1}, "ac", 4}, z{{1}, "ab", 6};
        \\static_assert(x < y && z > x && x <= x && x == x && x != z && !(x == y) && (y <=> x) > 0);
        \\static_assert(__is_same(decltype(x <=> y), std::strong_ordering));
        \\struct F { int a; double d; friend auto operator<=>(const F &, const F &) = default; };
        \\static_assert(__is_same(decltype(F{} <=> F{}), std::partial_ordering) && F{1, 2} < F{1, 3} && F{1, 2} == F{1, 2});
        \\struct Old { int n; bool operator==(const Old &o) const { return n == o.n; } bool operator<(const Old &o) const { return n < o.n; } };
        \\struct G { Old o; std::strong_ordering operator<=>(const G &) const = default; bool operator==(const G &) const = default; };
        \\struct Q { int n; bool operator==(const Q &) const = default; bool operator!=(const Q &) const = default; };
        \\template <class T> struct Two { T a, b; bool operator==(const Two &) const = default; };
        \\template <class T> concept same = requires(T a) { a == a; };
        \\struct None {};
        \\static_assert(same<Two<int>> && !same<Two<None>> && noexcept(x == y));
        \\struct Num { int n; constexpr std::strong_ordering operator<=>(int o) const { return n <=> o; } constexpr bool operator==(int o) const { return n == o; } };
        \\static_assert(Num{3} < 4 && 4 > Num{3} && (4 <=> Num{3}) > 0 && 3 == Num{3} && 2 != Num{3});
        \\int main() {
        \\  A a = x, b = y; F f{1, 2}, g{1, __builtin_nan("")}; G p{{1}}, q{{2}}; Q r{1}, s{2}; Two<A> t{x, y}, u{x, x};
        \\  if (!(a < b) || a == b || !(a <= a)) return 1;
        \\  if (f < g || f > g || f == g || !(f == f)) return 2;
        \\  if (!(p < q) || p == q || (q <=> p) < 0) return 3;
        \\  if (r == s || !(r != s) || !(t == t) || t == u) return 4;
        \\  return 0;
        \\}
    , &.{});
    try refused(library ++ "struct N {}; struct A { N n; bool operator==(const A &) const = default; }; int main() { A a; return a == a; }", "deleted");
}

test "arguments of class templates that are found" {
    try runs(library ++
        \\template <class A, class B> struct pair { A first; B second; pair(A a, B b) : first(a), second(b) {} };
        \\struct M { int locks = 0; void lock() { locks++; } void unlock() { locks--; } };
        \\template <class T> class guard { T &m; public: typedef T mutex_type; explicit guard(mutex_type &m) : m(m) { m.lock(); } ~guard() { m.unlock(); } guard(const guard &) = delete; };
        \\template <class F> struct at_end { F f; at_end(F f) : f(f) {} ~at_end() { f(); } };
        \\template <class T> struct vec { int n; T last; vec(std::initializer_list<T> l) : n(l.size()), last(l.end()[-1]) {} vec(int n, T x) : n(n), last(x) {} };
        \\template <class T> struct view { using pointer = const T *; pointer p; int n; constexpr view(pointer p, int n) : p(p), n(n) {} template <int N> constexpr view(const T (&a)[N]) : p(a), n(N) {} };
        \\template <class T> struct name { T t; name(T t) : t(t) {} };
        \\name(char) -> name<long>;
        \\template <class T> struct agg { T t; };
        \\template <class T> agg(T) -> agg<T>;
        \\template <class T = int> struct plain {};
        \\constexpr int raw[] = {1, 2, 3};
        \\constexpr view v = raw;
        \\static_assert(__is_same(decltype(v), const view<int>) && v.n == 3 && __is_same(decltype(view("ab", 1)), view<char>));
        \\int main() {
        \\  pair p(1, 2.5); pair q{'c', p}; auto r = pair(p.first, 3L); const pair s = r;
        \\  static_assert(__is_same(decltype(p), pair<int, double>) && __is_same(decltype(q), pair<char, pair<int, double>>) && __is_same(decltype(s), const pair<int, long>));
        \\  if (p.second != 2.5 || q.second.first != 1 || s.second != 3) return 1;
        \\  M m; int ended = 0;
        \\  { guard g(m); guard h{m}; at_end e([&] { ended++; }); if (m.locks != 2) return 2; }
        \\  if (m.locks || ended != 1) return 3;
        \\  vec a{1, 2, 3}, b(1, 2.5); vec c = a;
        \\  static_assert(__is_same(decltype(b), vec<double>) && __is_same(decltype(c), vec<int>));
        \\  if (a.n != 3 || a.last != 3 || b.n != 1 || c.n != 3) return 4;
        \\  name x('a'); name y(4); agg z{5}; plain w;
        \\  static_assert(__is_same(decltype(x), name<long>));
        \\  static_assert(__is_same(decltype(y), name<int>) && __is_same(decltype(z), agg<int>) && __is_same(decltype(w), plain<int>));
        \\  auto *n = new pair(7, 'x'); int f = n->first; delete n;
        \\  return f == 7 && z.t == 5 ? 0 : 5;
        \\}
    , &.{});
    try refused("template <class T> struct A { A(T, T); }; int main() { A a(1, 2.0); return 0; }", "cannot be found");
}

test "lists and copies for auto" {
    try runs(library ++
        \\struct S { int n; S(int n) : n(n) {} S(const S &o) : n(o.n + 1) {} };
        \\int take(S &&s) { return s.n; }
        \\int main() {
        \\  auto l = {1, 2, 3}; int sum = 0;
        \\  static_assert(__is_same(decltype(l), std::initializer_list<int>));
        \\  for (int x : l) sum += x;
        \\  for (auto x : {10, 20}) sum += x;
        \\  if (sum != 36) return 1;
        \\  S s(4);
        \\  return take(auto(s)) == 5 && auto{s.n} == 4 ? 0 : 2;
        \\}
    , &.{});
    try refused(library ++ "int main() { auto l = {1, 2.0}; return 0; }", "several types");
}

test "statements inside of expressions" {
    try runs(counted ++
        \\int calls = 0;
        \\int count(int n) { calls++; return n; }
        \\constexpr int sum(int n) { return ({ int s = 0; for (int i = 1; i <= n; i++) s += i; s; }); }
        \\static_assert(sum(4) == 10);
        \\int main() {
        \\  int a = ({ T t(3); t.n + 1; }) * 2;
        \\  note(a);
        \\  T b = ({ T t(5); T(6); });
        \\  ({ note(7); });
        \\  int c = count(0) ?: 9, d = count(4) ?: 9;
        \\  ({ if (c == 9) goto out; 1; });
        \\  return 1;
        \\out:
        \\  return calls == 2 && d == 4 && b.n == 6 ? 0 : 2;
        \\}
    , &.{ 3, -3, 8, 5, 6, -5, 7, -6 });
    try refused("int x = ({ 1; }); int main() { return x; }", "only in functions");
}

test "if consteval" {
    try runs(
        \\constexpr int where() { if consteval { return 1; } else { return 2; } }
        \\constexpr int other() { if !consteval { return 1; } return 2; }
        \\static_assert(where() == 1 && other() == 2);
        \\int main() { int n = where(), k = other(); constexpr int c = where(); return n == 2 && k == 1 && c == 1 ? 0 : 1; }
    , &.{});
}

test "taking tuples apart" {
    try runs(library ++
        \\struct A { int n; char c; };
        \\template <unsigned long N> auto &get(A &a) { if constexpr (N == 0) return a.n; else return a.c; }
        \\template <unsigned long N> auto get(A &&a) { if constexpr (N == 0) return a.n + 100; else return a.c; }
        \\struct B { int xs[2] = {1, 2}; template <unsigned long N> constexpr int get() const { return xs[N]; } };
        \\template <> struct std::tuple_size<A> { static constexpr unsigned long value = 2; };
        \\template <> struct std::tuple_element<0, A> { using type = int; };
        \\template <> struct std::tuple_element<1, A> { using type = char; };
        \\template <> struct std::tuple_size<B> { static constexpr unsigned long value = 2; };
        \\template <unsigned long N> struct std::tuple_element<N, B> { using type = int; };
        \\struct Base { int a, b; }; struct D : Base {};
        \\constexpr int all() { auto [x, y] = B(); return x * 10 + y; }
        \\static_assert(all() == 12);
        \\auto [gx, gy] = B();
        \\int main() {
        \\  A a{1, 'c'};
        \\  auto &[n, c] = a; n = 5; c = 'd';
        \\  if (a.n != 5 || a.c != 'd') return 1;
        \\  auto [m, d] = a; m++;
        \\  static_assert(__is_same(decltype(m), int) && __is_same(decltype(d), char));
        \\  if (m != 106 || a.n != 5 || d != 'd') return 2;
        \\  if ([m, &n] { n = 9; return m; }() != 106 || a.n != 9) return 3;
        \\  D ds[2] = {{{1, 2}}, {{3, 4}}}; int sum = 0;
        \\  for (auto &[x, y] : ds) { sum += x * y; x = 0; }
        \\  B bs[2]; for (auto [x, y] : bs) sum += x + y;
        \\  return sum == 20 && ds[1].a == 0 && gx == 1 && gy == 2 ? 0 : 4;
        \\}
    , &.{});
    try refused(library ++ "struct B {}; template <> struct std::tuple_size<B> { static constexpr int value = 2; }; int main() { auto [a] = B(); return 0; }", "another number");
}

test "initializers for members of unnamed unions" {
    try runs(
        \\struct A {
        \\  int k; union { int n; double d; struct { short a, b; }; };
        \\  constexpr A(int n) : k(1), n(n) {}
        \\  constexpr A(double d) : k(2), d(d) {}
        \\  constexpr A(short a, short b) : k(3), a(a), b(b) {}
        \\};
        \\constexpr A x(5), y(2.5), z((short)3, (short)4);
        \\static_assert(x.n == 5 && y.d == 2.5 && z.a == 3 && z.b == 4);
        \\int main() { int one = 1; A a(one + 1), b(one + 0.5), c((short)one, (short)(one + 6)); return a.n == 2 && b.d == 1.5 && c.a == 1 && c.b == 7 && c.k == 3 ? 0 : 1; }
    , &.{});
    try refused("struct A { union { int a, b; }; A() : a(1), b(2) {} }; int main() { A a; return 0; }", "another member");
    try refused("struct A { struct { int a, b; }; A() : a(1), b(2), a(3) {} }; int main() { A a; return 0; }", "initialized twice");
    // A "..." somewhere behind the list: the last of it is read more than once.
    try runs(
        \\template <class T> struct A {
        \\  int k; struct { int a; T b; }; struct { int c; T d; };
        \\  A(int n); A(int n, int m) : k(n), a(m), b(n + m), c(7), d(8) {}
        \\};
        \\template <class T> A<T>::A(int n) : k(n), b(n + 1), c(n + 2), d(n + 3) { a = 4; }
        \\template <class... Ts> int sum(Ts... x) { return (0 + ... + x); }
        \\int main() { A<long> a(1), b(2, 3); return a.k + a.a + a.b + a.c + a.d == 14 && b.a == 3 && b.b == 5 && b.c == 7 && b.d == 8 && sum(1, 2) == 3 ? 0 : 1; }
    , &.{});
}

test "constraints that say more" {
    try runs(
        \\template <class T> concept sized = sizeof(T) > 1;
        \\template <class T> concept number = sized<T> && (__is_integral(T) || __is_same(T, double));
        \\template <class T, class U> concept both = sized<T> && sized<U>;
        \\template <class T> concept any = number<T> || __is_pointer(T);
        \\template <class T> constexpr int f(T) { return 0; }
        \\template <sized T> constexpr int f(T) { return 1; }
        \\template <class T> requires (number<T>) constexpr int f(T) { return 2; }
        \\template <class T> requires number<T> && (sizeof(T) == 8) constexpr int f(T) { return 3; }
        \\static_assert(f('c') == 0 && f(nullptr) == 1 && f(1) == 2 && f(1.0) == 3);
        \\template <any T> constexpr int g(T) { return 1; }
        \\template <number T> constexpr int g(T) { return 2; }
        \\static_assert(g(1) == 2 && g("x") == 1);
        \\template <class T> struct S { static constexpr int n = 0; };
        \\template <sized T> struct S<T> { static constexpr int n = 1; };
        \\template <number T> struct S<T> { static constexpr int n = 2; };
        \\static_assert(S<char>::n == 0 && S<void *>::n == 1 && S<int>::n == 2);
        \\template <class T> struct M {
        \\  int n = 0;
        \\  int kind() { return 0; }
        \\  int kind() requires sized<T> { return 1; }
        \\  int kind() requires number<T> { return 2; }
        \\  ~M() requires number<T> = default;
        \\  ~M() {}
        \\};
        \\static_assert(__is_trivially_destructible(M<int>) && !__is_trivially_destructible(M<char>));
        \\template <class T> requires both<T, int> int h(T) { return 1; }
        \\template <class T> requires both<int, T> int h(T *) { return 2; }
        \\int main() {
        \\  M<char> a; M<void *> b; M<long> c; int x = 1; long y = 2; double z = 3;
        \\  if (a.kind() != 0 || b.kind() != 1 || c.kind() != 2) return 1;
        \\  return f(x) == 2 && f(y) == 3 && f(z) == 3 && f(&x) == 1 && h(1) == 1 && h(&y) == 2 ? 0 : 2;
        \\}
    , &.{});
    try refused("template <class T> concept a = sizeof(T) > 1; template <class T> concept b = sizeof(T) > 2; template <a T> int f(T) { return 1; } template <b T> int f(T) { return 2; } int main() { return f(1); }", "ambiguous");
}

test "constructor templates of the base" {
    try runs(
        \\struct tag {};
        \\template <class T> struct Base {
        \\  T t; int how;
        \\  constexpr Base() : t(), how(0) {}
        \\  template <class U> constexpr explicit Base(U u) : t(u), how(1) {}
        \\  template <class... A> constexpr Base(tag, A &&...a) : t(static_cast<A &&>(a)...), how(2) {}
        \\};
        \\template <class T> struct Mid : Base<T> { using Base<T>::Base; int more = 7; };
        \\template <class T> struct Top : Mid<T> { using Mid<T>::Mid; template <class U> constexpr Top(U *) : Mid<T>(3) {} Top() = default; };
        \\constexpr Mid<int> a(2.5), b(tag{}, 9), c;
        \\static_assert(a.t == 2 && a.how == 1 && b.t == 9 && b.how == 2 && c.how == 0 && b.more == 7);
        \\struct P { int x, y; constexpr P(int x, int &&y) : x(x), y(y) {} };
        \\int main() {
        \\  Mid<int> m(4); Top<P> p(tag{}, 5, 6); Top<long> q(&m), r('a'), s;
        \\  return m.t == 4 && m.more == 7 && p.t.x == 5 && p.t.y == 6 && q.t == 3 && r.t == 97 && s.how == 0 ? 0 : 1;
        \\}
    , &.{});
}

test "class templates of class templates, defined outside" {
    try runs(
        \\template <class V> struct view {
        \\  template <bool C> class iterator;
        \\  struct end_mark;
        \\  V v;
        \\  iterator<false> begin() { return iterator<false>(&v); }
        \\};
        \\template <class V> template <bool C> class view<V>::iterator {
        \\  V *p;
        \\public:
        \\  explicit iterator(V *p) : p(p) {}
        \\  static constexpr bool is_const = C;
        \\  V get() const;
        \\};
        \\template <class V> template <bool C> V view<V>::iterator<C>::get() const { return *p + 1; }
        \\template <class V> struct view<V>::end_mark { V last; };
        \\int main() {
        \\  view<int> w{4}; auto i = w.begin(); view<int>::end_mark e{3};
        \\  static_assert(!decltype(i)::is_const && view<int>::iterator<true>::is_const);
        \\  return i.get() == 5 && e.last == 3 ? 0 : 1;
        \\}
    , &.{});
}

test "static data as text" {
    const x = &outcome;
    try std.testing.expect(try x.compile("int a = 5; const char *s = \"hi\"; template <class T> struct Q { static int v; }; template <class T> int Q<T>::v = 3; int main() { return Q<int>::v; }", settings[0]));
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    x.m.out = &w;
    const g = x.m.globals.at(x.m.links.get(try x.bench.symbols.intern("_ZN1QIiE1vE")).?);
    x.m.now = g;
    try x.m.writeObject(&.{ .g = g, .link = g.link, .size = 4, .kind = .data, .alignment = 4, .bytes = &.{ 3, 0, 0, 0 } });
    try std.testing.expectEqualStrings(
        "\t.weak _ZN1QIiE1vE\n" ++
        "\t.section .data._ZN1QIiE1vE,\"awG\",@progbits,_ZN1QIiE1vE,comdat\n" ++
        "\t.p2align 2\n" ++
        "\t.type _ZN1QIiE1vE,@object\n" ++
        "\t.size _ZN1QIiE1vE, 4\n" ++
        "_ZN1QIiE1vE:\n" ++
        "\t.byte 0x3\n" ++
        "\t.zero 3\n" ++
        ""
    , w.buffered());
}
