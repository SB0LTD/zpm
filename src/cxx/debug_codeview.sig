//! @zpm/cxx: what debug.sig has collected, as the tables of `pdb.model`, from which `pdb.codeview`
//! makes the debug information of Windows.
//!
//! Names are written as Microsoft's compiler does, so that visualizers for its library fit: no space
//! behind the comma between arguments, `anonymous namespace' in quotes. A class that has no name, or
//! one inside of its own, gets a second name that no other file has.

const std = @import("std");
const pdb = @import("pdb");
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const lambda = @import("lambda.sig");
const module = @import("module.sig");
const lower = @import("lower.sig");
const debug = @import("debug.sig");
const ms_layout = @import("ms_layout.sig");
const ms_vtable = @import("ms_vtable.sig");

const none = base.none;
const Error = lower.Error;
const Type = types.Type;
const Module = module.Module;
const Debug = debug.Debug;
const model = pdb.model;

/// Longer than any name.
const max_text = 1 << 18;

/// Writes everything into the text of `m`. `room`: nobody else needs it now.
pub fn write(d: *Debug, m: *Module, room: base.Arena) Error!void {
    var a = room;
    const mem = a.mem;
    var nfuncs: usize = 0;
    var nglobals: usize = 0;
    for (d.items.slice()) |x| switch (x.kind) {
        .function => nfuncs += 1,
        .variable => nglobals += 1,
    };
    const total = mem.len;
    var b: Builder = .{
        .d = d,
        .m = m,
        .types = try .init(&a, total / 8 / @sizeOf(model.Type)),
        .members = try .init(&a, total / 8 / @sizeOf(model.Member)),
        .params = try .init(&a, total / 32 / @sizeOf(u32)),
        .functions = try .init(&a, nfuncs),
        .globals = try .init(&a, nglobals),
        .variables = try .init(&a, d.locals.len),
        .text = .{ .mem = std.mem.sliceAsBytes(try a.reserve(u128, total / 8 / 16)), .commit = a.commit },
    };
    for (d.items.slice()) |*x| {
        m.work.pos = 0;
        switch (x.kind) {
            .function => try b.function(x),
            .variable => try b.global(x),
        }
    }
    var i: u32 = 0;
    // Each may ask for more.
    while (i < d.wanted.len) : (i += 1) {
        m.work.pos = 0;
        _ = try b.types.add(try b.typeOf(d.wanted.at(i).*));
    }
    const all: model.Model = .{
        .language = if (m.u.options.c) .c else .cpp,
        .producer = d.c.producer,
        .version = d.c.producer_version,
        .path = m.path,
        .directory = d.c.directory,
        .types = b.types.slice(),
        .members = b.members.slice(),
        .params = b.params.slice(),
        .functions = b.functions.slice(),
        .scopes = d.blocks.slice(),
        .ranges = d.ranges.slice(),
        .pieces = d.pieces.slice(),
        .points = d.points.slice(),
        .variables = b.variables.slice(),
        .globals = b.globals.slice(),
    };
    const space = a.left();
    var last: base.Arena = .{ .mem = space[0..@min(space.len, 4 * pdb.codeview.memoryFor(&all)) & ~@as(usize, 15)], .commit = a.commit };
    pdb.codeview.write(&all, .{
        .w = m.out orelse return error.Unsupported,
        .cpu = d.c.codeview.?,
        .files = if (d.c.files) |f| f(d.c.ctx) else &.{},
        .mem = try last.rest(),
    }) catch |e| return switch (e) {
        error.NoSpace => error.NoSpace,
        error.TooLong, error.Invalid => m.fail(0, "a type of this file has too many parts for CodeView: compile with -gdwarf or -g1", none),
    };
}

const Builder = struct {
    d: *Debug,
    m: *Module,
    types: base.List(model.Type),
    members: base.List(model.Member),
    params: base.List(u32),
    functions: base.List(model.Function),
    globals: base.List(model.Global),
    variables: base.List(model.Variable),
    text: base.Arena,

    // ---- names ----

    /// What `f` writes, with the spaces of Microsoft.
    fn keep(b: *Builder, comptime f: anytype, args: anytype) Error![]const u8 {
        var w: std.Io.Writer = .fixed(try b.text.ahead(max_text));
        @call(.auto, f, .{ b.m.u, &w } ++ args) catch return error.NoSpace;
        const s = w.buffered();
        var n: usize = 0;
        var i: usize = 0;
        const plain = "(anonymous namespace)";
        while (i < s.len) {
            if (std.mem.startsWith(u8, s[i..], plain)) {
                // Both have 21 letters.
                @memcpy(s[n..][0..plain.len], "`anonymous namespace'");
                i += plain.len;
                n += plain.len;
                continue;
            }
            s[n] = s[i];
            n += 1;
            i += 1;
            if (s[i - 1] == ',' and i < s.len and s[i] == ' ') i += 1;
        }
        b.text.pos += n;
        return s[0..n];
    }
    fn whole(u: *const unit.Unit, w: *std.Io.Writer, x: u32) std.Io.Writer.Error!void {
        try debug.writeOwner(u, w, u.decl(x).scope, true, 0);
        try debug.writeName(u, w, x, 0);
    }
    fn space(u: *const unit.Unit, w: *std.Io.Writer, x: u32) std.Io.Writer.Error!void {
        const from = w.end;
        try debug.writeOwner(u, w, u.decl(x).scope, true, 0);
        // Without the last "::".
        if (w.end - from >= 2) w.end -= 2;
    }
    fn named(b: *Builder, x: u32) Error![]const u8 {
        return b.keep(whole, .{x});
    }
    fn unique(b: *Builder, name: []const u8, x: u32) Error![]const u8 {
        const u = b.m.u;
        for ([_][]const u8{ "(lambda)", "(unnamed)", "`anonymous namespace'" }) |part| {
            if (std.mem.indexOf(u8, name, part) == null) continue;
            const s = std.fmt.bufPrint(try b.text.ahead(max_text), "{s}@{s}@{d}@{d}", .{ name, b.m.path, u.decl(x).loc, x }) catch return error.NoSpace;
            b.text.pos += s.len;
            return s;
        }
        return "";
    }

    // ---- functions and variables ----

    fn num(b: *Builder, ty: Type) Error!u32 {
        if (b.m.u.types.kind(ty) == .void and !ty.hasCv()) return none;
        return b.d.numberOf(ty);
    }
    fn place(b: *Builder, loc: u32) Error!debug.Place {
        const nowhere: debug.Place = .{ .file = 0, .line = 0 };
        if (loc == 0) return nowhere;
        return try b.d.c.place(b.d.c.ctx, loc) orelse nowhere;
    }

    fn function(b: *Builder, x: *const debug.Item) Error!void {
        const m = b.m;
        const u = m.u;
        const d = b.d;
        var f: model.Function = .{
            .name = x.link,
            .link = x.link,
            .external = x.external,
            .artificial = x.decl == none and x.body_of == none,
            .optimized = m.o.optimize,
            .start = x.start,
            .end = x.end,
            .group = x.group,
            .first_scope = x.first_block,
            .scopes = x.blocks,
            .first = b.variables.len,
        };
        if (x.frame_size) |y| f.frame = .{ .size = y.size, .saved = y.saved, .reg = y.reg };
        if (x.decl != none) {
            const y = u.decl(x.decl).*;
            f.name = try b.keep(debug.writeFunction, .{x.decl});
            f.space = try b.keep(space, .{x.decl});
            const at = try b.place(y.loc);
            f.file = at.file;
            f.line = at.line;
            if (d.c.types) {
                f.type = try b.num(y.ty);
                if (u.memberOf(x.decl)) |owner| {
                    f.class = try b.num(u.decl(owner).ty);
                    if (lower.hasThis(u, x.decl)) f.this = try b.num(try Debug.thisType(m, x.decl));
                    f.constructor = u.funcOf(x.decl).role == .constructor;
                }
            }
        }
        if (x.body_of != none) {
            f.name = try b.keep(debug.writeFunction, .{x.body_of});
            f.space = try b.keep(space, .{x.body_of});
            const at = try b.place(u.decl(x.body_of).loc);
            f.file = at.file;
            f.line = at.line;
        }
        for (d.locals.items[x.first..][0..x.count]) |*y| {
            const at: model.Place.At = .{ .reg = y.from.reg, .off = y.from.off };
            var v: model.Variable = .{ .name = "this", .type = undefined, .parameter = true, .artificial = true, .scope = y.block, .place = if (y.after != none)
                // These records cannot say so.
                .gone
            else switch (y.how) {
                .gone => .gone,
                .moving => .{ .pieces = y.pieces },
                .there => .{ .memory = at },
                .behind => .{ .behind = at },
            } };
            if (y.decl == none) {
                v.type = try b.num(try Debug.thisType(m, if (x.body_of != none) x.body_of else x.decl));
            } else {
                const z = u.decl(y.decl).*;
                v.name = u.text(z.name);
                v.type = try b.num(z.ty);
                v.parameter = z.kind == .parameter;
                v.artificial = false;
            }
            _ = try b.variables.add(v);
        }
        f.n = b.variables.len - f.first;
        _ = try b.functions.add(f);
    }
    fn global(b: *Builder, x: *const debug.Item) Error!void {
        const u = b.m.u;
        const y = u.decl(x.decl).*;
        if (y.name == none) return;
        const at = try b.place(y.loc);
        _ = try b.globals.add(.{
            .name = try b.named(x.decl),
            .link = x.link,
            .type = try b.num(y.ty),
            .external = x.external,
            .thread_local = x.thread_local,
            .group = x.group,
            .file = at.file,
            .line = at.line,
        });
    }

    // ---- types ----

    fn typeOf(b: *Builder, ty: Type) Error!model.Type {
        const u = b.m.u;
        const t = &u.types;
        if (ty.hasCv()) return .{
            .kind = .qualified,
            .of = try b.num(.{ .id = ty.id }),
            .is_const = ty.is_const,
            .is_volatile = ty.is_volatile,
        };
        const n = t.node(ty).*;
        const size = try Debug.sizeOf(b.m, ty) orelse 0;
        switch (n.kind) {
            .record => return b.class(n.b),
            .enum_ => return b.enumeration(n.b),
            .pointer, .lref, .rref => return .{
                .kind = switch (n.kind) {
                    .pointer => .pointer,
                    .lref => .reference,
                    else => .rvalue_reference,
                },
                .of = try b.num(n.a),
                .size = b.m.wordSize(),
            },
            .other_pointer => return .{ .kind = .pointer, .of = try b.num(t.pointee(n.a)), .size = size },
            .atomic => return .{ .kind = .atomic, .of = try b.num(n.a), .size = size },
            .member_ptr => return .{ .kind = .member_pointer, .of = try b.num(n.a), .class = try b.num(t.memberClass(ty)), .size = size },
            .array => {
                const known = !n.flags.unknown and !n.flags.by_expr;
                return .{ .kind = .array, .of = try b.num(n.a), .size = size, .count = if (known) t.arrayLen(ty) else null };
            },
            .vector => return .{ .kind = .vector, .of = try b.num(n.a), .size = size, .count = n.b },
            .func => {
                const params = t.params_of(ty).len;
                const first = b.params.len;
                for (0..params) |k| {
                    const p = try b.num(t.params_of(ty)[k]);
                    _ = try b.params.add(p);
                }
                return .{ .kind = .function, .of = try b.num(n.a), .first = first, .n = @intCast(params), .variadic = t.funcInfo(ty).variadic };
            },
            else => return .{
                .kind = .base,
                .name = try b.keep(debug.writeType, .{ ty, 0 }),
                .size = size,
                .long = n.kind == .long or n.kind == .ulong,
                .encoding = switch (n.kind) {
                    .bool => .boolean,
                    .char => .char,
                    .schar => .signed_char,
                    .uchar => .unsigned_char,
                    .char8, .char16, .char32 => .utf,
                    .wchar => .wide,
                    .nullptr => .nullptr,
                    .complex => if (t.isFloat(n.a)) .complex else .unknown,
                    else => if (t.isFloat(ty)) .float else if (!t.isInteger(ty)) .unknown else if (t.isSigned(ty)) .signed else .unsigned,
                },
            },
        }
    }

    fn enumeration(b: *Builder, decl: u32) Error!model.Type {
        const u = b.m.u;
        const x = u.decl(decl).*;
        const under: Type = if (x.a == none) .basic(.int) else .of(x.a);
        const name = try b.named(decl);
        const at = try b.place(x.loc);
        const signed = u.types.isSigned(under);
        const first = b.members.len;
        var i = if (x.inner == none) none else u.scope(x.inner).first;
        while (i != none) : (i = u.decl(i).sibling) {
            const y = u.decl(i);
            if (y.kind != .enumerator) continue;
            const v = y.a | (@as(u64, y.b) << 32);
            _ = try b.members.add(.{ .kind = .enumerator, .name = u.text(y.name), .value = if (signed) .{ .i = @bitCast(v) } else .{ .u = v } });
        }
        return .{
            .kind = .enumeration,
            .name = name,
            .unique = try b.unique(name, decl),
            .of = try b.num(under),
            .size = if (u.types.scalarSize(under)) |z| z.size else 0,
            .first = first,
            .n = b.members.len - first,
            .file = at.file,
            .line = at.line,
        };
    }

    fn access(a: unit.Access) model.Access {
        return switch (a) {
            .private => .private,
            .protected => .protected,
            else => .public,
        };
    }
    fn class(b: *Builder, decl: u32) Error!model.Type {
        const m = b.m;
        const u = m.u;
        const x = u.decl(decl).*;
        const size = if (u.classOf(decl).complete) try Debug.sizeOf(m, x.ty) else null;
        const c = u.classOf(decl).*;
        const name = try b.named(decl);
        const at = try b.place(x.loc);
        const first = b.members.len;
        if (size != null) {
            const visual = u.target.msvc();
            var virtual: u32 = 0;
            for (0..c.nbases) |k| {
                const y = u.basesOf(decl)[k];
                if (y.virtual) virtual += 1;
                _ = try b.members.add(.{
                    .kind = if (y.virtual) .virtual_base else .base,
                    .type = try b.num(y.ty.bare()),
                    .offset = if (!y.virtual) y.offset else if (visual) try ms_vtable.entryOf(u, decl, y.class, x.loc) else virtual,
                    .bit = if (y.virtual and visual) @intCast(8 * ms_layout.vbptrOffset(u, decl)) else 0,
                    .access = access(y.access),
                });
            }
            if (c.own_vptr) _ = try b.members.add(.{ .kind = .table });
            for (0..c.nfields) |k| {
                const f = u.fieldsOf(decl)[k];
                if (!lower.isMember(u, f)) continue;
                const y = u.decl(f).*;
                const z = u.fieldOf(f).*;
                // A captured variable; `this`.
                const is_this = y.name == none and c.lambda and y.a == lambda.this_mark;
                const label = if (y.name != none) y.name else if (c.lambda and y.a != none and !is_this) u.decl(y.a).name else none;
                _ = try b.members.add(.{
                    .kind = if (z.is_bits) .bits else .field,
                    .name = if (is_this) "this" else if (label != none and !y.flags.anonymous) u.text(label) else "",
                    .type = try b.num(y.ty),
                    .offset = z.offset,
                    .bit = z.offset * 8 + z.bit,
                    .bits = z.bits,
                    .access = access(y.flags.access),
                });
            }
        }
        try b.membersOf(decl);
        return .{
            .kind = switch (c.key) {
                .@"union" => .@"union",
                .class => .class,
                else => .structure,
            },
            .name = name,
            .unique = try b.unique(name, decl),
            .size = size orelse 0,
            .complete = size != null,
            .first = first,
            .n = b.members.len - first,
            .file = at.file,
            .line = at.line,
        };
    }
    /// The members of the class that this file defines.
    fn membersOf(b: *Builder, decl: u32) Error!void {
        const d = b.d;
        const u = b.m.u;
        var i = d.members.get(decl) orelse return;
        while (i != none) : (i = d.items.at(i).next) {
            const x = d.items.at(i).*;
            // Constructors come more than once.
            if (d.declared.get(x.decl) != null) continue;
            try d.declared.put(x.decl, 1);
            const y = u.decl(x.decl).*;
            if (x.kind == .variable) {
                _ = try b.members.add(.{ .kind = .static, .name = u.text(y.name), .type = try b.num(y.ty), .access = access(y.flags.access) });
                continue;
            }
            const f = u.funcOf(x.decl).*;
            const has_this = lower.hasThis(u, x.decl);
            _ = try b.members.add(.{
                .kind = .method,
                .name = try b.keep(debug.writeFunction, .{x.decl}),
                .type = try b.num(y.ty),
                .access = access(y.flags.access),
                .virtual = f.virtual,
                .static = !has_this,
                .constructor = f.role == .constructor,
                .artificial = f.implicit,
                .this = if (has_this) try b.num(try Debug.thisType(b.m, x.decl)) else none,
            });
        }
    }
};
