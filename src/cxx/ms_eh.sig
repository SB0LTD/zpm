//! @zpm/cxx: exceptions of Visual C++: what describes a thrown type for
//! `_CxxThrowException`, what a handler wants, and the functions that stand for those of the
//! Itanium ABI. They, and how it all works while the program runs, are in the header
//! `__msvc_exceptions.h`, which whoever calls this front end puts in front of the source.
//!
//! The code of a function is the same as elsewhere (gen_unwind.sig): landing pads in the function,
//! found through the tables of landing.sig. What makes this possible is a personality function of
//! our own; the exceptions themselves are those of Visual C++, so its library throws and catches
//! them as well. A landing pad may run with the stack pointer further down than the function left
//! it: slots have to be found from the frame pointer (`landing.byFrame`).
//!
//! 32-bit x86 has no tables that say where functions are. There each function that needs it puts
//! itself into a list while it runs (`landing.inList`), and notes before a call where it is.

const std = @import("std");
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const layout = @import("layout.sig");
const classes = @import("class.sig");
const module = @import("module.sig");
const lower = @import("lower.sig");
const ms_tables = @import("ms_tables.sig");

const none = base.none;
const Error = module.Error;
const Type = types.Type;
const Module = module.Module;
const Global = module.Global;
const Lower = lower.Lower;

pub const personality = "__sig_eh_personality";
/// Bytes in front of a thrown object: `flight` of the header.
pub const front = 256;

/// The function of the library that does here what `itanium` does elsewhere.
pub fn nameOf(l: *Lower, itanium: []const u8) Error![]const u8 {
    if (!l.u.target.msvc()) return itanium;
    const Name = struct { []const u8, []const u8, bool };
    for ([_]Name{
        .{ "__cxa_allocate_exception", "__sig_eh_allocate", true },
        .{ "__cxa_free_exception", "__sig_eh_free", true },
        .{ "__cxa_begin_catch", "__sig_eh_begin", true },
        .{ "__cxa_end_catch", "__sig_eh_end", true },
        .{ "__cxa_get_exception_ptr", "__sig_eh_part", true },
        .{ "__cxa_rethrow", "__sig_eh_rethrow", true },
        // That of the library has the convention of Windows, with a name of its own on 32-bit x86.
        if (l.m.arch == .x86) .{ "__cxa_throw", "__sig_eh_throw", true } else .{ "__cxa_throw", "_CxxThrowException", false },
        .{ "_Unwind_Resume", "__sig_eh_resume", false },
        .{ "_ZSt9terminatev", "__std_terminate", false },
        .{ "__cxa_guard_abort", "_Init_thread_abort", false },
    }) |x| if (std.mem.eql(u8, x[0], itanium)) {
        if (x[2]) try need(l, x[1]);
        return x[1];
    };
    return error.Unsupported;
}
/// Has the header's function `name` made in this file.
pub fn need(l: *Lower, name: []const u8) Error!void {
    const d = l.u.named(unit.Unit.global, try l.u.symbols.intern(name));
    if (d == none or l.u.decl(d).kind != .function) return l.fail("exceptions of Visual C++ need the compiler's header <__msvc_exceptions.h>");
    return l.m.need(try l.m.functionOf(d, .plain));
}

// ---- types ----

const is_const = 1;
const is_volatile = 2;
const is_reference = 8;
/// Our own: the handler gets the pointer itself.
const is_pointer = 256;

/// A type as descriptors have it, and what they leave out.
const Split = struct { ty: Type, flags: u32 };
fn split(m: *Module, given: Type) Error!Split {
    const t = &m.u.types;
    const of = try t.plain(given);
    var flags: u32 = if (t.isRef(of)) is_reference else 0;
    const x = t.deref(of);
    var q = x;
    var ty = x;
    if (t.kind(x) == .pointer) {
        q = t.pointee(x);
        ty = try t.pointer(try t.withoutCv(q));
        flags |= is_pointer;
    }
    if (q.is_const) flags |= is_const;
    if (q.is_volatile) flags |= is_volatile;
    return .{ .ty = try t.withoutCv(ty), .flags = flags };
}

fn own(m: *Module, what: module.What, ty: Type, n: u32, name: []const u8) Error!*Global {
    const key = Module.keyOf(what, ty.id, n);
    if (m.known.get(key)) |g| return m.globals.at(g);
    return m.add(key, .{ .link = try m.own(name), .name = "", .kind = .variable, .what = what, .ty = ty, .n = n, .defined = true });
}

/// What a handler for `of`, the type it declares, wants.
pub fn wanted(m: *Module, of: Type) Error!*Global {
    const s = try split(m, of);
    return own(m, .handler, s.ty, s.flags, "handler");
}
/// The description of the thrown type `of` that goes with the object.
pub fn thrown(m: *Module, of: Type) Error!*Global {
    const s = try split(m, of);
    return own(m, .throw_info, s.ty, s.flags & (is_const | is_volatile), "throw");
}

/// One way to catch an object: its own type, or that of a base.
const Way = struct { ty: Type, at: i32 = 0, vbptr: i32 = -1, entry: i32 = 0 };

fn waysOf(m: *Module, a: *base.Arena, ty: Type) Error![]Way {
    const u = m.u;
    const pointer = u.types.kind(ty) == .pointer;
    const of = if (pointer) u.types.pointee(ty) else ty;
    const class = u.classType(of);
    const all: []const ms_tables.Base = if (class != null and u.classOf(class.?).complete) try ms_tables.basesOf(m, a, class.?) else &.{};
    var list: base.List(Way) = try .init(a, all.len + 2);
    _ = try list.add(.{ .ty = ty });
    for (all, 0..) |x, i| {
        if (i == 0 or x.flags & (ms_tables.Base.not_visible | ms_tables.Base.ambiguous) != 0) continue;
        const b = u.decl(x.class).ty.bare();
        const way: Way = .{ .ty = if (pointer) try u.types.pointer(b) else b, .at = x.at, .vbptr = x.vbptr, .entry = x.entry };
        // A virtual base is in the list for each class that has it.
        const old = for (list.slice()) |y| {
            if (y.ty.sameBare(way.ty)) break true;
        } else false;
        if (!old) _ = try list.add(way);
    }
    if ((pointer and u.types.kind(of) != .func and u.types.kind(of) != .void) or u.types.kind(ty) == .nullptr) _ = try list.add(.{ .ty = try u.types.pointer(.basic(.void)) });
    return list.slice();
}

/// Gives the bytes of one of these.
pub fn write(m: *Module, a: *base.Arena, g: *const Global) Error!ms_tables.Out {
    const u = m.u;
    var o: ms_tables.Out = undefined;
    switch (g.what) {
        .handler => {
            o = try .init(m, a, 3);
            o.int(g.n);
            o.int(0);
            try o.global(try ms_tables.descriptorOf(m, g.ty));
        },
        .throw_info => {
            o = try .init(m, a, 4);
            o.int(g.n);
            if (u.classType(g.ty) != null and lower.needsDestroying(u, g.ty)) {
                try o.short(try m.functionOf(try m.special(u.classType(g.ty).?, .destructor, 0), .complete));
            } else o.int(0);
            o.int(0);
            try o.short(try own(m, .catchables, g.ty, 0, "catchables"));
        },
        .catchables => {
            const n = (try waysOf(m, a, g.ty)).len;
            o = try .init(m, a, n + 1);
            o.int(@intCast(n));
            for (0..n) |k| try o.short(try own(m, .catchable, g.ty, @intCast(k), "catchable"));
        },
        .catchable => {
            const way = (try waysOf(m, a, g.ty))[g.n];
            o = try .init(m, a, 7);
            var flags: u32 = 1;
            var copy: ?*Global = null;
            if (u.classType(way.ty)) |c| {
                const k = u.classOf(c).*;
                flags = if (k.nvbases != 0) 4 else 0;
                // Objects of it can only be parts.
                if (k.abstract) flags |= 2;
                if (u.decl(c).name == u.known.bad_alloc and u.decl(c).scope == u.std_scope) flags |= 16;
                const f = try classes.special(m.p, c, .copy_constructor);
                if (f != none and !u.funcOf(f).deleted and !u.funcOf(f).trivial and !k.abstract) {
                    if (u.types.params_of(u.decl(f).ty).len != 1) return m.fail(u.decl(f).loc, "a copy constructor with more than one parameter is not supported for thrown objects of Visual C++", none);
                    copy = try m.functionOf(f, .complete);
                }
            }
            o.int(flags);
            try o.short(try ms_tables.descriptorOf(m, way.ty));
            o.int(way.at);
            o.int(way.vbptr);
            o.int(way.entry);
            o.int(@intCast((try layout.sizeOf(u, way.ty, 0)).size));
            if (copy) |f| try o.short(f) else o.int(0);
        },
        else => return error.Unsupported,
    }
    return o;
}
