//! @zpm/cxx: what the runtime of Objective-C reads: classes, categories, protocols, lists of methods,
//! instance variables and properties, references, strings. This is Apple's format for 64 bits,
//! "non-fragile ABI version 2", as <objc/runtime.h> and the runtime describe it.
//!
//! Each thing is a record of `Unit.records`. `describe` says how it is called and where it goes,
//! `write` makes the bytes when something needs it, and `roots` names what is there in any case.

const std = @import("std");
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const layout = @import("layout.sig");
const encode = @import("encode.sig");
const module = @import("module.sig");
const records = @import("records.sig");
const objc = @import("objc.sig");
const lower = @import("lower.sig");

const none = base.none;
const Sym = base.Sym;
const Type = types.Type;
const Unit = unit.Unit;
const Module = module.Module;
const Global = module.Global;
const Error = module.Error;
const Kind = records.Kind;
const Out = records.Out;

/// `b` of a `text`: the section its characters go to.
pub const Where = enum(u32) { selector, class_name, type_, string };

fn get(m: *Module, kind: Kind, a: u32, b: u32) Error!*Global {
    return m.recordOf(try m.u.record(kind, a, b));
}
fn text(o: *Out, s: []const u8, where: Where) Error!void {
    return o.global(try get(o.m, .text, try o.m.u.symbols.intern(s), @backingInt(where)));
}

// ---- names and places ----

const data_section = "__DATA,__objc_const";

fn named(m: *Module, comptime format: []const u8, args: anytype) Error![]const u8 {
    const u = m.u;
    var buf: [1024]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, format, args) catch return error.NoSpace;
    return u.text(try u.symbols.intern(s));
}
fn className(u: *const Unit, d: u32) []const u8 {
    return objc.runtimeName(u, objc.infoOf(u, d).?);
}
fn protocolName(u: *const Unit, i: u32) []const u8 {
    const x = u.objc.protocols.at(i);
    return u.text(if (x.runtime_name != none) x.runtime_name else x.name);
}
/// Whether this file has the `@implementation` of class `d`.
fn isHere(u: *const Unit, d: u32) bool {
    return objc.infoOf(u, d).?.implementation != none;
}
fn isHidden(m: *const Module, d: u32) bool {
    const u = m.u;
    return objc.infoOf(u, d).?.hidden or u.decl(d).flags.visibility == .hidden or m.o.hidden;
}

pub fn describe(m: *Module, x: *const records.Record) Error!Global {
    const u = m.u;
    if (m.format != .macho) return m.fail(0, "Objective-C is supported only for macOS so far", none);
    var g: Global = .{ .link = "", .name = "", .kind = .variable, .what = .record, .defined = true };
    switch (x.kind) {
        .block_literal, .block_descriptor, .library => return error.Unsupported,
        .text => {
            const w: Where = @fromBackingInt(x.b);
            g.section = switch (w) {
                .selector => "__TEXT,__objc_methname,cstring_literals",
                .class_name => "__TEXT,__objc_classname,cstring_literals",
                .type_ => "__TEXT,__objc_methtype,cstring_literals",
                .string => if (isWide(u.text(x.a))) "__TEXT,__ustring" else "__TEXT,__cstring,cstring_literals",
            };
            g.link = try m.own("objc_text");
        },
        .string => {
            g.section = "__DATA,__cfstring";
            g.link = try m.own("objc_string");
        },
        .selector_reference => {
            g.section = "__DATA,__objc_selrefs,literal_pointers,no_dead_strip";
            g.link = try m.own("objc_selector");
        },
        .class_reference => {
            g.section = "__DATA,__objc_classrefs,regular,no_dead_strip";
            g.link = try m.own("objc_class_reference");
        },
        .super_reference => {
            g.section = "__DATA,__objc_superrefs,regular,no_dead_strip";
            g.link = try m.own("objc_super_reference");
        },
        .class, .metaclass => {
            const d = x.a;
            const info = objc.infoOf(u, d).?;
            g.link = try m.kept(try named(m, "OBJC_{s}_$_{s}", .{ if (x.kind == .class) "CLASS" else "METACLASS", className(u, d) }));
            g.defined = isHere(u, d);
            g.binding = if (!g.defined and info.weak) .weak else .external;
            g.decl = d;
            g.section = "__DATA,__objc_data";
        },
        .class_info => {
            g.section = data_section;
            g.link = try m.own(if (x.b != 0) "objc_metaclass_info" else "objc_class_info");
        },
        .ivar_offset => {
            const d = u.memberOf(x.a).?;
            g.link = try m.kept(try named(m, "OBJC_IVAR_$_{s}.{s}", .{ className(u, d), u.text(u.decl(x.a).name) }));
            g.defined = isHere(u, d);
            g.binding = .external;
            g.section = "__DATA,__objc_ivar";
            g.decl = d;
        },
        .protocol => {
            g.link = try m.kept(try named(m, "_OBJC_PROTOCOL_$_{s}", .{protocolName(u, x.a)}));
            g.binding = .weak;
            g.section = "__DATA,__data";
        },
        .protocol_label => {
            g.link = try m.kept(try named(m, "_OBJC_LABEL_PROTOCOL_$_{s}", .{protocolName(u, x.a)}));
            g.binding = .weak;
            g.section = "__DATA,__objc_protolist,coalesced,no_dead_strip";
        },
        .protocol_reference => {
            g.link = try m.kept(try named(m, "_OBJC_PROTOCOL_REFERENCE_$_{s}", .{protocolName(u, x.a)}));
            g.binding = .weak;
            g.section = "__DATA,__objc_protorefs,coalesced,no_dead_strip";
        },
        .category => {
            g.section = data_section;
            g.link = try m.own("objc_category");
        },
        .methods, .protocol_methods, .protocol_types, .ivars, .properties, .protocols => {
            g.section = data_section;
            g.link = try m.own(try named(m, "objc_{s}", .{@tagName(x.kind)}));
        },
        .eh_type => {
            const info = objc.infoOf(u, x.a).?;
            if (info.what == .id) {
                g.link = try m.kept("OBJC_EHTYPE_id");
                g.defined = false;
                g.binding = .external;
                return g;
            }
            const d = objc.plain(u, info).decl;
            const strong = objc.infoOf(u, d).?.exception;
            g.link = try m.kept(try named(m, "OBJC_EHTYPE_$_{s}", .{className(u, d)}));
            g.defined = !strong or isHere(u, d);
            g.binding = if (strong) .external else .weak;
            g.decl = d;
            g.section = if (strong) data_section else "__DATA,__data";
        },
        .list => {
            g.section = switch (@as(List, @fromBackingInt(x.a))) {
                .classes => "__DATA,__objc_classlist,regular,no_dead_strip",
                .loading_classes => "__DATA,__objc_nlclslist,regular,no_dead_strip",
                .categories => "__DATA,__objc_catlist,regular,no_dead_strip",
                .loading_categories => "__DATA,__objc_nlcatlist,regular,no_dead_strip",
            };
            g.link = try m.own("objc_list");
        },
        .image_info => {
            g.section = "__DATA,__objc_imageinfo,regular,no_dead_strip";
            g.link = try m.own("objc_image_info");
        },
    }
    return g;
}

/// `a` of a `list`.
pub const List = enum(u32) { classes, loading_classes, categories, loading_categories };

/// What the runtime has to find though nothing in the program names it.
pub fn roots(m: *Module) Error!void {
    const u = m.u;
    if (!u.options.objc) return;
    if (m.format != .macho) {
        if (u.objc.implementations.len != 0) return m.fail(u.objc.implementations.at(0).loc, "Objective-C is supported only for macOS so far", none);
        return;
    }
    if (m.wordSize() != 8) return m.fail(0, "Objective-C needs a processor with 64 bits", none);
    try m.need(try get(m, .image_info, 0, 0));
    for (std.enums.values(List)) |l| {
        for (u.objc.implementations.slice()) |*im| if (isIn(u, im, l)) {
            try m.need(try get(m, .list, @backingInt(l), 0));
            break;
        };
    }
    for (u.objc.implementations.slice()) |*im| if (im.ended and im.category == none) {
        // Other files may use them.
        for (u.fieldsOf(im.class)) |f| if (u.decl(f).name != none) try m.need(try get(m, .ivar_offset, f, 0));
        if (objc.infoOf(u, im.class).?.exception) try m.need(try get(m, .eh_type, im.class, 0));
    };
}
fn isIn(u: *const Unit, im: *const objc.Implementation, l: List) bool {
    if (!im.ended) return false;
    const loads = l == .loading_classes or l == .loading_categories;
    const of_class = l == .classes or l == .loading_classes;
    if ((im.category == none) != of_class) return false;
    if (!loads) return true;
    var k = im.members.first_method;
    while (k != none) : (k = u.objc.methods.at(k).next) {
        if (u.objc.methods.at(k).class_method and std.mem.eql(u8, u.text(u.objc.methods.at(k).selector), "load")) return true;
    }
    return false;
}

// ---- contents ----

/// In the first word of what is known about a class.
const Flags = struct {
    const meta = 1;
    const root = 2;
    const hidden = 0x10;
    const exception = 0x20;
    /// It has a method `.cxx_destruct`, and none that makes its variables.
    const destroys = 0x104;
    const arc = 0x80;
    const weak = 0x200;
};
const word = 8;

pub fn write(m: *Module, g: *const Global, x: *const records.Record, backend: anytype) Error!void {
    const u = m.u;
    var a: base.Arena = .{ .mem = m.mem };
    switch (x.kind) {
        .block_literal, .block_descriptor, .library => return error.Unsupported,
        .text => return writeText(m, &a, g, u.text(x.a), @fromBackingInt(x.b), backend),
        .string => {
            const s = u.text(x.a);
            const wide = isWide(s);
            var o: Out = try .init(m, &a, 32);
            try o.library("__CFConstantStringClassReference");
            try o.int(if (wide) 0x7d0 else 0x7c8);
            try o.int(0);
            try text(&o, s, .string);
            try o.word(@intCast(if (wide) std.unicode.calcUtf16LeLen(s) catch return badText(m) else s.len));
            return backend.object(m, &o.object(g, .data));
        },
        .selector_reference => {
            var o: Out = try .init(m, &a, 16);
            try text(&o, u.text(x.a), .selector);
            return backend.object(m, &o.object(g, .data));
        },
        .class_reference, .super_reference => {
            var o: Out = try .init(m, &a, 16);
            try o.global(try get(m, if (x.kind == .super_reference and x.b != 0) .metaclass else .class, x.a, 0));
            return backend.object(m, &o.object(g, .data));
        },
        .class, .metaclass => {
            const meta = x.kind == .metaclass;
            const info = objc.infoOf(u, x.a).?;
            var o: Out = try .init(m, &a, 48);
            if (meta) {
                // The class of all metaclasses is that of the root.
                var top = x.a;
                while (objc.infoOf(u, top).?.super != none) top = objc.infoOf(u, top).?.super;
                try o.global(try get(m, .metaclass, top, 0));
                try o.global(if (info.super != none) try get(m, .metaclass, info.super, 0) else try get(m, .class, x.a, 0));
            } else {
                try o.global(try get(m, .metaclass, x.a, 0));
                if (info.super != none) try o.global(try get(m, .class, info.super, 0)) else try o.word(0);
            }
            try o.library("_objc_empty_cache");
            try o.word(0);
            try o.global(try get(m, .class_info, x.a, @intFromBool(meta)));
            return backend.object(m, &o.object(g, .data));
        },
        .class_info => return writeInfo(m, &a, g, x.a, x.b != 0, backend),
        .ivar_offset => {
            const d = u.memberOf(x.a).?;
            _ = try layout.sizeOf(u, u.decl(d).ty, u.decl(d).loc);
            const f = u.fieldOf(x.a);
            const at = f.offset + f.bit / 8;
            var o: Out = try .init(m, &a, 16);
            // Code loads as much on each processor.
            if (m.arch == .x86_64) try o.word(@intCast(at)) else try o.int(@intCast(at));
            var y = o.object(g, .data);
            y.alignment = @intCast(o.bytes.len);
            return backend.object(m, &y);
        },
        .protocol => return writeProtocol(m, &a, g, x.a, backend),
        .protocol_label, .protocol_reference => {
            var o: Out = try .init(m, &a, 16);
            try o.global(try get(m, .protocol, x.a, 0));
            // The list of all protocols is what makes it known.
            if (x.kind == .protocol_reference) try m.need(try get(m, .protocol_label, x.a, 0));
            return backend.object(m, &o.object(g, .data));
        },
        .category => {
            const im = u.objc.implementations.at(x.a).*;
            const c = u.objc.categories.at(im.category).*;
            var o: Out = try .init(m, &a, 64);
            try text(&o, u.text(c.name), .class_name);
            try o.global(try get(m, .class, im.class, 0));
            try list(&o, .methods, x.a, 0, countMethods(u, im.members.first_method, false));
            try list(&o, .methods, x.a, 1, countMethods(u, im.members.first_method, true));
            try list(&o, .protocols, c.members.protocols, 0, u.list(c.members.protocols).len);
            try list(&o, .properties, x.a, 0, try countProperties(m, x.a, false));
            try list(&o, .properties, x.a, 1, try countProperties(m, x.a, true));
            try o.int(64);
            try o.int(0);
            return backend.object(m, &o.object(g, .data));
        },
        .methods => {
            const im = u.objc.implementations.at(x.a).*;
            const n = countMethods(u, im.members.first_method, x.b != 0);
            var o: Out = try .init(m, &a, 8 + 24 * n);
            try o.int(24);
            try o.int(n);
            var k = im.members.first_method;
            while (k != none) : (k = u.objc.methods.at(k).next) {
                const y = u.objc.methods.at(k).*;
                if (y.class_method != (x.b != 0)) continue;
                try text(&o, u.text(y.selector), .selector);
                try methodType(&o, &y, false);
                try o.global(try m.functionOf(y.function, .plain));
            }
            return backend.object(m, &o.object(g, .data));
        },
        .protocol_methods => {
            const y = u.objc.protocols.at(x.a).members;
            const n = countOf(u, y.first_method, x.b);
            var o: Out = try .init(m, &a, 8 + 24 * n);
            try o.int(24);
            try o.int(n);
            var k = y.first_method;
            while (k != none) : (k = u.objc.methods.at(k).next) if (groupOf(u.objc.methods.at(k)) == x.b) {
                try text(&o, u.text(u.objc.methods.at(k).selector), .selector);
                try methodType(&o, u.objc.methods.at(k), false);
                try o.word(0);
            };
            return backend.object(m, &o.object(g, .data));
        },
        .protocol_types => {
            const y = u.objc.protocols.at(x.a).members;
            var n: u32 = 0;
            for (0..4) |i| n += countOf(u, y.first_method, @intCast(i));
            var o: Out = try .init(m, &a, 8 * n);
            for (0..4) |i| {
                var k = y.first_method;
                while (k != none) : (k = u.objc.methods.at(k).next) if (groupOf(u.objc.methods.at(k)) == i) try methodType(&o, u.objc.methods.at(k), true);
            }
            return backend.object(m, &o.object(g, .data));
        },
        .protocols => {
            // A list of numbers; a zero ends it as well.
            const n: u32 = @intCast(u.list(x.a).len);
            var o: Out = try .init(m, &a, 16 + 8 * n);
            try o.word(n);
            for (0..n) |i| {
                const k = u.list(x.a)[i];
                try m.need(try get(m, .protocol_label, k, 0));
                try o.global(try get(m, .protocol, k, 0));
            }
            try o.word(0);
            return backend.object(m, &o.object(g, .data));
        },
        .ivars => return writeIvars(m, &a, g, x.a, backend),
        .properties => {
            const mark = u.stack.len;
            defer u.stack.len = mark;
            try propertiesOf(m, x.a, x.b);
            const n = u.stack.len - mark;
            var o: Out = try .init(m, &a, 8 + 16 * n);
            try o.int(16);
            try o.int(n);
            const class = if (x.b & 2 != 0) none else u.objc.implementations.at(x.a).class;
            for (0..n) |i| {
                const y = u.objc.properties.at(u.stack.items[mark + i]).*;
                try text(&o, u.text(y.name), .selector);
                try propertyType(&o, &y, class);
            }
            return backend.object(m, &o.object(g, .data));
        },
        .eh_type => {
            const d = objc.plain(u, objc.infoOf(u, x.a).?).decl;
            var o: Out = try .init(m, &a, 32);
            try o.library("objc_ehtype_vtable");
            // Behind the offset and the type.
            o.relocs.items[0].add = 2 * word;
            try text(&o, className(u, d), .class_name);
            try o.global(try get(m, .class, d, 0));
            return backend.object(m, &o.object(g, .data));
        },
        .list => {
            const l: List = @fromBackingInt(x.a);
            var o: Out = try .init(m, &a, 8 * u.objc.implementations.len);
            for (0..u.objc.implementations.len) |i| {
                const im = u.objc.implementations.at(@intCast(i)).*;
                if (!isIn(u, &im, l)) continue;
                try o.global(if (im.category == none) try get(m, .class, im.class, 0) else try get(m, .category, @intCast(i), 0));
            }
            return backend.object(m, &o.object(g, .data));
        },
        .image_info => {
            var o: Out = try .init(m, &a, 8);
            try o.int(0);
            // Categories have lists of properties of the class.
            try o.int(64);
            var y = o.object(g, .data);
            y.alignment = 4;
            return backend.object(m, &y);
        },
    }
}

/// The address of a list, or 0 when nothing is in it.
fn list(o: *Out, kind: Kind, x: u32, b: u32, n: usize) Error!void {
    if (n == 0) return o.word(0);
    return o.global(try get(o.m, kind, x, b));
}
fn badText(m: *Module) Error {
    return m.fail(0, "a string of Objective-C must be UTF-8", none);
}
/// Whether the characters go to the file with 16 bits each.
fn isWide(s: []const u8) bool {
    for (s) |c| if (c == 0 or c >= 0x80) return true;
    return false;
}
fn writeText(m: *Module, a: *base.Arena, g: *const Global, s: []const u8, where: Where, backend: anytype) Error!void {
    if (where == .string and isWide(s)) {
        const n = std.unicode.calcUtf16LeLen(s) catch return badText(m);
        const units = try a.fill(u16, n + 1, 0);
        _ = std.unicode.utf8ToUtf16Le(units, s) catch return badText(m);
        return backend.object(m, &module.Object{ .g = g, .link = g.link, .size = 2 * (n + 1), .kind = .rodata, .alignment = 2, .bytes = std.mem.sliceAsBytes(units) });
    }
    const bytes = try a.fill(u8, s.len + 1, 0);
    @memcpy(bytes[0..s.len], s);
    return backend.object(m, &module.Object{ .g = g, .link = g.link, .size = bytes.len, .kind = .rodata, .alignment = 1, .bytes = bytes });
}

fn writeInfo(m: *Module, a: *base.Arena, g: *const Global, d: u32, meta: bool, backend: anytype) Error!void {
    const u = m.u;
    const x = objc.infoOf(u, d).?.*;
    const im = x.implementation;
    const members = u.objc.implementations.at(im).members;
    const c = u.classOf(d);
    _ = try layout.sizeOf(u, u.decl(d).ty, u.decl(d).loc);
    var flags: i64 = 0;
    if (meta) flags |= Flags.meta;
    if (x.super == none) flags |= Flags.root;
    if (isHidden(m, d)) flags |= Flags.hidden;
    if (x.exception) flags |= Flags.exception;
    if (u.options.arc) flags |= Flags.arc;
    if (!meta) for (u.fieldsOf(d)) |f| if (objc.isManaged(u, u.decl(f).ty)) {
        flags |= Flags.destroys;
        if (!u.options.arc) flags |= Flags.weak;
        break;
    };
    var size: u64 = 5 * word;
    var start = size;
    if (!meta) {
        size = c.data_size;
        start = size;
        for (u.fieldsOf(d)) |f| {
            start = u.fieldOf(f).offset + u.fieldOf(f).bit / 8;
            break;
        }
    }
    var o: Out = try .init(m, a, 72);
    try o.int(flags);
    try o.int(@intCast(start));
    try o.int(@intCast(size));
    try o.int(0);
    if (meta) try o.word(0) else try variableLayout(&o, d, start, size, .strong);
    try text(&o, className(u, d), .class_name);
    try list(&o, .methods, im, @intFromBool(meta), countMethods(u, members.first_method, meta));
    // Those of the extensions count too.
    const all = try protocolsOf(m, d);
    try list(&o, .protocols, all, 0, u.list(all).len);
    if (meta) try o.word(0) else try list(&o, .ivars, d, 0, countIvars(u, d));
    if (meta) try o.word(0) else try variableLayout(&o, d, start, size, .weak);
    try list(&o, .properties, im, @intFromBool(meta), try countProperties(m, im, meta));
    return backend.object(m, &o.object(g, .data));
}

/// Which words of an object hold others that are kept this way: in each byte how many are stepped
/// over, and how many hold one. 0 where none does.
fn variableLayout(o: *Out, d: u32, start: u64, size: u64, which: types.Own) Error!void {
    const u = o.m.u;
    var holds: [4096]bool = @splat(false);
    const first = std.mem.alignForward(u64, start, word);
    const n = (std.mem.alignForward(u64, size, word) -| first) / word;
    var any = false;
    for (u.fieldsOf(d)) |f| if (try holder(o.m, u.decl(f).ty, u.fieldOf(f).offset, first, which, &holds)) {
        any = true;
    };
    if (!any) return o.word(0);
    var buf: [2 * holds.len]u8 = undefined;
    var len: usize = 0;
    var i: usize = 0;
    while (i < @min(n, holds.len)) {
        var skip: u8 = 0;
        while (i < n and i < holds.len and !holds[i] and skip < 15) : (i += 1) skip += 1;
        var take: u8 = 0;
        while (i < n and i < holds.len and holds[i] and take < 15) : (i += 1) take += 1;
        const rest = std.mem.indexOfScalar(bool, holds[i..], true) != null;
        if (take == 0 and !rest) break;
        buf[len] = (skip << 4) | take;
        len += 1;
    }
    return text(o, buf[0..len], .class_name);
}
/// Marks the words of a variable of type `ty` at `at`.
fn holder(m: *Module, ty: types.Type, at: u64, first: u64, which: types.Own, holds: []bool) Error!bool {
    const u = m.u;
    if (u.types.kind(ty) == .array) {
        const of = u.types.node(ty).a;
        if (!lower.needsDestroying(u, ty)) return false;
        const size = (try layout.sizeOf(u, of, 0)).size;
        var any = false;
        for (0..@min(u.types.arrayLen(ty), holds.len)) |i| any = try holder(m, of, at + i * size, first, which, holds) or any;
        return any;
    }
    if (u.classType(ty)) |c| {
        var any = false;
        if (u.classOf(c).objc == none and lower.needsDestroying(u, ty)) for (u.fieldsOf(c)) |f| {
            any = try holder(m, u.decl(f).ty, at + u.fieldOf(f).offset, first, which, holds) or any;
        };
        return any;
    }
    if (!objc.isManaged(u, ty) or ty.own != which or at < first) return false;
    const i = (at - first) / word;
    if (i >= holds.len) return error.NoSpace;
    holds[i] = true;
    return true;
}

/// The list of the protocols of class `d` and of its extensions, each once.
fn protocolsOf(m: *Module, d: u32) Error!u32 {
    const u = m.u;
    const x = objc.infoOf(u, d).?.*;
    var k = x.first_category;
    const has = while (k != none) : (k = u.objc.categories.at(k).next) {
        const c = u.objc.categories.at(k);
        if (c.name == none and u.list(c.members.protocols).len != 0) break true;
    } else false;
    if (!has) return x.members.protocols;
    const mark = u.stack.len;
    defer u.stack.len = mark;
    _ = try u.stack.addAll(u.list(x.members.protocols));
    k = x.first_category;
    while (k != none) : (k = u.objc.categories.at(k).next) {
        const c = u.objc.categories.at(k);
        if (c.name != none) continue;
        for (u.list(c.members.protocols)) |p| if (std.mem.indexOfScalar(u32, u.stack.from(mark), p) == null) {
            _ = try u.stack.add(p);
        };
    }
    return u.makeList(u.stack.from(mark));
}

fn countMethods(u: *const Unit, first: u32, of_class: bool) u32 {
    var n: u32 = 0;
    var k = first;
    while (k != none) : (k = u.objc.methods.at(k).next) n += @intFromBool(u.objc.methods.at(k).class_method == of_class);
    return n;
}
/// The four lists of a protocol, in the order of their types.
fn groupOf(x: *const objc.Method) u32 {
    return @as(u32, @intFromBool(x.class_method)) + 2 * @as(u32, @intFromBool(x.optional));
}
fn countOf(u: *const Unit, first: u32, group: u32) u32 {
    var n: u32 = 0;
    var k = first;
    while (k != none) : (k = u.objc.methods.at(k).next) n += @intFromBool(groupOf(u.objc.methods.at(k)) == group);
    return n;
}
fn methodType(o: *Out, x: *const objc.Method, extended: bool) Error!void {
    const u = o.m.u;
    var buf: [8192]u8 = undefined;
    var e: encode.Encoder = .init(o.m.p, &buf);
    try e.method(x.result, u.list(x.params), u.list(x.qualifiers), extended, x.loc);
    return text(o, e.text(), .type_);
}

fn writeProtocol(m: *Module, a: *base.Arena, g: *const Global, i: u32, backend: anytype) Error!void {
    const u = m.u;
    const x = u.objc.protocols.at(i).*;
    if (!x.defined) return m.fail(x.loc, "the protocol '{s}' is only announced in this file", x.name);
    var o: Out = try .init(m, a, 96);
    try o.word(0);
    try text(&o, protocolName(u, i), .class_name);
    try list(&o, .protocols, x.members.protocols, 0, u.list(x.members.protocols).len);
    var all: u32 = 0;
    for (0..4) |k| {
        const n = countOf(u, x.members.first_method, @intCast(k));
        try list(&o, .protocol_methods, i, @intCast(k), n);
        all += n;
    }
    try list(&o, .properties, i, 2, try countOfProtocol(m, i, 2));
    try o.int(96);
    try o.int(0);
    try list(&o, .protocol_types, i, 0, all);
    try o.word(0);
    try list(&o, .properties, i, 3, try countOfProtocol(m, i, 3));
    return backend.object(m, &o.object(g, .data));
}

fn countIvars(u: *const Unit, d: u32) u32 {
    var n: u32 = 0;
    for (u.fieldsOf(d)) |f| n += @intFromBool(u.decl(f).name != none);
    return n;
}
fn writeIvars(m: *Module, a: *base.Arena, g: *const Global, d: u32, backend: anytype) Error!void {
    const u = m.u;
    const n = countIvars(u, d);
    var o: Out = try .init(m, a, 8 + 32 * n);
    try o.int(32);
    try o.int(n);
    for (0..u.fieldsOf(d).len) |i| {
        const f = u.fieldsOf(d)[i];
        const x = u.decl(f).*;
        if (x.name == none) continue;
        const y = u.fieldOf(f).*;
        const z = try layout.sizeOf(u, x.ty, x.loc);
        try o.global(try get(m, .ivar_offset, f, 0));
        try text(&o, u.text(x.name), .selector);
        var buf: [8192]u8 = undefined;
        var e: encode.Encoder = .init(m.p, &buf);
        if (y.is_bits) try e.bitField(x.ty, &y, x.loc) else try e.named(x.ty, x.loc);
        try text(&o, e.text(), .type_);
        try o.int(std.math.log2_int(u64, @max(1, z.alignment, x.alignment)));
        try o.int(@intCast(if (y.is_bits) (y.bits + 7) / 8 else z.size));
    }
    return backend.object(m, &o.object(g, .data));
}

// ---- properties ----

/// Puts the properties of a class or category on the stack, each name once; `b` as in the record:
/// 1: of the class itself, 2: of protocol `x` and not of implementation `x`.
fn propertiesOf(m: *Module, x: u32, b: u32) Error!void {
    const u = m.u;
    const mark = u.stack.len;
    const of_class = b & 1 != 0;
    if (b & 2 != 0) return addProperties(m, mark, u.objc.protocols.at(x).members.first_property, of_class);
    const im = u.objc.implementations.at(x).*;
    if (im.category != none) {
        const c = u.objc.categories.at(im.category).members;
        try addProperties(m, mark, c.first_property, of_class);
        return addOfProtocols(m, mark, c.protocols, of_class, 0);
    }
    const info = objc.infoOf(u, im.class).?.*;
    // An extension says more about the same one.
    var k = info.first_category;
    while (k != none) : (k = u.objc.categories.at(k).next) if (u.objc.categories.at(k).name == none) try addProperties(m, mark, u.objc.categories.at(k).members.first_property, of_class);
    try addProperties(m, mark, info.members.first_property, of_class);
    return addOfProtocols(m, mark, try protocolsOf(m, im.class), of_class, 0);
}
fn addProperties(m: *Module, mark: u32, first: u32, of_class: bool) Error!void {
    const u = m.u;
    var k = first;
    next: while (k != none) : (k = u.objc.properties.at(k).next) {
        const x = u.objc.properties.at(k);
        if (x.class_property != of_class) continue;
        for (u.stack.from(mark)) |y| if (u.objc.properties.at(y).name == x.name) continue :next;
        _ = try u.stack.add(k);
    }
}
fn addOfProtocols(m: *Module, mark: u32, l: u32, of_class: bool, depth: u32) Error!void {
    const u = m.u;
    if (depth > 60) return error.NoSpace;
    for (0..u.list(l).len) |i| {
        const x = u.objc.protocols.at(u.list(l)[i]).members;
        try addOfProtocols(m, mark, x.protocols, of_class, depth + 1);
        try addProperties(m, mark, x.first_property, of_class);
    }
}
fn countProperties(m: *Module, im: u32, of_class: bool) Error!u32 {
    return countOfProtocol(m, im, @intFromBool(of_class));
}
fn countOfProtocol(m: *Module, x: u32, b: u32) Error!u32 {
    const mark = m.u.stack.len;
    defer m.u.stack.len = mark;
    try propertiesOf(m, x, b);
    return m.u.stack.len - mark;
}

/// `T@"NSString",&,N,V_name`. `class`: whose variables hold it, or none.
fn propertyType(o: *Out, x: *const objc.Property, class: u32) Error!void {
    const u = o.m.u;
    var buf: [8192]u8 = undefined;
    var e: encode.Encoder = .init(o.m.p, &buf);
    try e.put("T");
    try e.named(x.ty, x.loc);
    if (x.optional) try e.put(",?");
    if (x.read_only) try e.put(",R");
    try e.put(switch (x.memory) {
        .assign, .unsafe => "",
        .retain => if (x.implied and x.read_only) "" else ",&",
        .copy => ",C",
        .weak => ",W",
    });
    if (x.dynamic and class != none) try e.put(",D");
    if (x.nonatomic) try e.put(",N");
    if (x.own_getter) {
        try e.put(",G");
        try e.put(u.text(x.getter));
    }
    if (x.own_setter and !x.read_only) {
        try e.put(",S");
        try e.put(u.text(x.setter));
    }
    if (class != none and x.ivar != none) if (try holderOf(o.m, class, x)) |f| {
        try e.put(",V");
        try e.put(u.text(u.decl(f).name));
    };
    return text(o, e.text(), .selector);
}
/// The variable of the property in `class`: one of a protocol has another in each class.
fn holderOf(m: *Module, class: u32, x: *const objc.Property) Error!?u32 {
    const u = m.u;
    var c = class;
    while (c != none) : (c = objc.infoOf(u, c).?.super) if (u.memberOf(x.ivar).? == c) return x.ivar;
    const own = try u.symbols.intern(try named(m, "_{s}", .{u.text(x.name)}));
    for ([_]Sym{ own, x.name }) |s| for (u.fieldsOf(class)) |f| if (u.decl(f).name == s) return f;
    return null;
}
