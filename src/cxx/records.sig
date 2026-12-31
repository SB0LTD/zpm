//! @zpm/cxx: static data that the runtimes of blocks and Objective-C read, which no variable of the
//! program is. `Unit.records` says which there are: a kind and what it is about. Each becomes a
//! global when something needs it, and here its bytes.

const std = @import("std");
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const layout = @import("layout.sig");
const blocks = @import("blocks.sig");
const encode = @import("encode.sig");
const objc_data = @import("objc_data.sig");
const module = @import("module.sig");
const lower = @import("lower.sig");

const none = base.none;
const Type = types.Type;
const Module = module.Module;
const Global = module.Global;
const Error = module.Error;

pub const Kind = enum(u8) {
    /// `a`: the class of a block without captures: the block itself.
    block_literal,
    /// `a`: the class of a block: what the library wants to know about it.
    block_descriptor,
    /// A function or variable of the runtime with the name `a`: it is not made here. `b` 1: it sends a
    /// message, 2: one to the class above; code gives it the form that the result needs.
    library,

    // Of Objective-C, objc_data.sig. Classes and fields are declarations; protocols and
    // implementations are numbers in `Unit.objc`.
    /// `a`: characters, `b`: a `objc_data.Where`.
    text,
    /// `@"a"`
    string,
    /// `a`: a name.
    selector_reference,
    class_reference,
    /// `a`: the class whose superclass gets the message; `b` 1: the message is one to the class.
    super_reference,
    class,
    metaclass,
    /// `b` 1: of the metaclass.
    class_info,
    /// `a`: a field.
    ivar_offset,
    protocol,
    protocol_label,
    protocol_reference,
    /// `a`: an implementation.
    category,
    /// `a`: an implementation; `b` 1: methods of the class.
    methods,
    /// `a`: a protocol; `b`: `objc_data.groupOf`.
    protocol_methods,
    protocol_types,
    /// `a`: a class.
    ivars,
    /// `a`: an implementation, or with 2 in `b` a protocol; 1 in `b`: of the class itself.
    properties,
    /// `a`: a list in `Unit.extra`.
    protocols,
    /// `a`: the class, or that of `id`.
    eh_type,
    /// `a`: a `objc_data.List`.
    list,
    image_info,
};

pub const Record = struct { kind: Kind, a: u32, b: u32 };

/// Words, numbers and addresses in a row.
pub const Out = struct {
    m: *Module,
    bytes: base.List(u8),
    relocs: base.List(module.Reloc),

    pub fn init(m: *Module, a: *base.Arena, bytes: u32) Error!Out {
        const n = std.mem.alignForward(u32, bytes, 16);
        return .{ .m = m, .bytes = .{ .items = try a.fill(u8, n, 0) }, .relocs = try .init(a, n / m.wordSize()) };
    }
    fn number(o: *Out, size: u32, x: i64) Error!void {
        const at = try o.bytes.grow(size);
        o.m.writeWord(o.bytes.items[at..][0..size], x);
    }
    pub fn word(o: *Out, x: i64) Error!void {
        return o.number(o.m.wordSize(), x);
    }
    pub fn int(o: *Out, x: i64) Error!void {
        return o.number(4, x);
    }
    /// The address of the symbol `link`.
    pub fn address(o: *Out, link: []const u8) Error!void {
        const at = o.bytes.len;
        try o.word(0);
        _ = try o.relocs.add(.{ .at = at, .link = link, .add = 0 });
    }
    pub fn global(o: *Out, g: *Global) Error!void {
        try o.m.need(g);
        return o.address(g.link);
    }
    pub fn library(o: *Out, name: []const u8) Error!void {
        return o.address(o.m.syms.at(try o.m.outside(name)).link);
    }
    pub fn text(o: *Out, bytes: []const u8) Error!void {
        const u = o.m.u;
        const mark = u.strings.len;
        defer u.strings.len = mark;
        const at = try u.strings.addAll(bytes);
        _ = try u.strings.add(0);
        return o.address(o.m.syms.at(try o.m.constant(u.strings.items[at..u.strings.len], 1)).link);
    }
    pub fn object(o: *const Out, g: *const Global, kind: module.Object.Kind) module.Object {
        return .{ .g = g, .link = g.link, .size = o.bytes.len, .kind = kind, .alignment = o.m.wordSize(), .bytes = o.bytes.slice(), .relocs = o.relocs.slice() };
    }
};

/// Gives the backend the record `g`.
pub fn write(m: *Module, g: *const Global, backend: anytype) Error!void {
    const u = m.u;
    var a: base.Arena = .{ .mem = m.mem };
    const x = u.records.at(g.n).*;
    switch (x.kind) {
        .block_literal => {
            var o: Out = try .init(m, &a, 64);
            try o.library("_NSConcreteGlobalBlock");
            try o.int(try blockFlags(m, x.a, true));
            try o.int(0);
            try o.global(try m.functionOf(u.classOf(x.a).call, .plain));
            try o.global(try m.recordOf(try u.record(.block_descriptor, x.a, 0)));
            return backend.object(m, &o.object(g, .relro));
        },
        .block_descriptor => {
            var o: Out = try .init(m, &a, 128);
            const loc = u.decl(x.a).loc;
            const size = (try layout.sizeOf(u, u.decl(x.a).ty, loc)).size;
            try o.word(0);
            try o.word(@intCast(size));
            if (blocks.helpers(u, x.a).any) {
                try o.global(try m.blockHelper(x.a, true));
                try o.global(try m.blockHelper(x.a, false));
            }
            var buf: [4096]u8 = undefined;
            var e: encode.Encoder = .init(m.p, &buf);
            try e.block(u.classOf(x.a).block_of, loc);
            try o.text(e.text());
            // No description of the captures: they are not described to the leak finder.
            try o.word(0);
            return backend.object(m, &o.object(g, .relro));
        },
        else => return objc_data.write(m, g, &x, backend),
    }
}

/// The second word of a block.
pub fn blockFlags(m: *Module, class: u32, global: bool) Error!i64 {
    const u = m.u;
    const h = blocks.helpers(u, class);
    var f: u32 = 1 << 30;
    if (h.any) f |= 1 << 25;
    if (h.class) f |= 1 << 26;
    if (global) f |= 1 << 28;
    if (try inMemory(m, u.types.node(u.classOf(class).block_of).a)) f |= 1 << 29;
    return @as(i32, @bitCast(f));
}
/// Whether x86-64 returns a value of this type through a pointer that comes first.
pub fn inMemory(m: *Module, ty: Type) Error!bool {
    if (m.arch != .x86_64 or m.u.types.kind(ty) == .void) return false;
    const mark = m.work.pos;
    defer m.work.pos = mark;
    return lower.returnsInMemory(m, ty);
}

/// The global of record `n`, whose bytes `write` makes later.
pub fn describe(m: *Module, n: u32) Error!Global {
    const x = m.u.records.at(n).*;
    if (x.kind != .block_literal and x.kind != .block_descriptor) return objc_data.describe(m, &x);
    return .{
        .link = try m.own(@tagName(x.kind)),
        .name = "",
        .kind = .variable,
        .what = .record,
        .n = n,
        .defined = true,
    };
}
