//! Writes an `Output` as an object of WebAssembly, after "Linking" of the tool conventions,
//! version 2: a module whose addresses, numbers of functions and types are relocated.
//!
//! What has no place there is not written: labels inside of functions become a function and a
//! distance, `.init_array` a list of functions, and sections are named only where something
//! points into them.

const std = @import("std");
const types = @import("types.sig");
const object = @import("object.sig");

const Error = types.Error;
const Output = types.Output;
const Section = types.Section;
const Symbol = types.Symbol;
const Reloc = types.Reloc;
const Writer = object.Writer;
const List = object.List;
const none = types.none;
const eql = std.mem.eql;
const startsWith = std.mem.startsWith;

const Role = enum { none, code, data, init, custom };
const custom_prefix = ".custom_section.";

fn roleOf(s: *const Section) Role {
    if (s.flags & 4 != 0) return .code;
    if (s.flags & 2 == 0) return if (s.size == 0 or s.nobits or startsWith(u8, s.name, ".note.GNU-stack")) .none else .custom;
    if (isInit(s.name)) return .init;
    return .data;
}
pub fn isInit(name: []const u8) bool {
    return eql(u8, name, ".init_array") or startsWith(u8, name, ".init_array.");
}
fn customName(s: *const Section) []const u8 {
    return if (startsWith(u8, s.name, custom_prefix)) s.name[custom_prefix.len..] else s.name;
}
/// They come after everything else.
fn isLast(s: *const Section) bool {
    const n = customName(s);
    return eql(u8, n, "producers") or eql(u8, n, "target_features");
}
fn hasAddend(kind: u32) bool {
    return switch (kind) {
        3, 4, 5, 8, 9, 11, 14, 15, 16, 17, 21, 22, 23, 25 => true,
        else => false,
    };
}
/// The function goes into the table.
fn isTaken(kind: u32) bool {
    return switch (kind) {
        1, 2, 12, 18, 19, 24 => true,
        else => false,
    };
}

const Object = struct {
    out: *const Output,
    w: *Writer,
    wide: bool,
    /// By symbol: its number in its index space; for data the number of the segment.
    index: List,
    /// By symbol: its number in the symbol table.
    number: List,
    /// By symbol: not defined here, and nothing needs it.
    idle: List,
    /// By section: the number of the segment.
    segment: List,
    /// By section: the symbol of its own.
    own: List,
    /// By section: where its bytes are, from the start of the contents of the section of the module.
    place: List,
    /// By section: which section of the module it is.
    module: List,
    /// By function of `Output.wasm`: where its body is, from the start of the contents of the code.
    body: List,
    /// By function: one of its symbols.
    name: List,
    /// How many sections the module has so far.
    sections: u32 = 0,
    code: u32 = none,
    data: u32 = none,
    /// How many functions are imported: the first ones.
    imported: u32 = 0,

    fn uleb(o: *Object, v0: u64) Error!void {
        var v = v0;
        while (v >= 128) : (v >>= 7) try o.w.put(&.{@as(u8, @truncate(v)) | 128});
        try o.w.put(&.{@truncate(v)});
    }
    fn sleb(o: *Object, v0: i64) Error!void {
        var v = v0;
        while (true) {
            const low: u8 = @intCast(v & 127);
            v >>= 7;
            if ((v == 0 and low & 64 == 0) or (v == -1 and low & 64 != 0)) return o.w.put(&.{low});
            try o.w.put(&.{low | 128});
        }
    }
    fn text(o: *Object, s: []const u8) Error!void {
        try o.uleb(s.len);
        try o.w.put(s);
    }
    /// Five bytes for a length that `end` puts in.
    fn length(o: *Object) Error!usize {
        const at = try o.w.skip(5);
        return at + 5;
    }
    fn end(o: *Object, start: usize) Error!void {
        var n = o.w.pos - start;
        if (n > 0xffff_ffff) return error.Unsupported;
        for (o.w.buf[start - 5 ..][0..5], 0..) |*p, k| {
            p.* = @as(u8, @intCast(n & 127)) | @as(u8, if (k < 4) 128 else 0);
            n >>= 7;
        }
    }
    fn begin(o: *Object, id: u8) Error!usize {
        try o.w.put(&.{id});
        o.sections += 1;
        return o.length();
    }
    /// A section with a name; where its contents begin behind that.
    fn beginCustom(o: *Object, nm: []const u8) Error!usize {
        const start = try o.begin(0);
        try o.text(nm);
        return start;
    }

    /// The function around a place in the code.
    fn funcAt(o: *Object, section: u32, at: u64) ?u32 {
        var last: ?u32 = null;
        for (o.out.wasm.funcs, 0..) |*f, i| {
            if (f.section != section) continue;
            if (at >= f.start and at < f.end) return @intCast(i);
            if (at == f.end) last = @intCast(i);
        }
        return last;
    }
    fn isFunction(o: *const Object, i: usize) bool {
        return o.out.wasm.symbols[i].kind == .func;
    }

    const To = struct { index: u32, addend: i64 };
    /// The symbol, or the type, a relocation names in the object.
    fn target(o: *Object, r: *const Reloc) Error!To {
        const out = o.out;
        if (r.kind == 6) {
            if (r.addend < 0 or r.addend >= out.wasm.types.len) return error.Invalid;
            return .{ .index = @intCast(r.addend), .addend = 0 };
        }
        var section: u32 = none;
        var at = r.addend;
        switch (r.target) {
            .none => return error.Invalid,
            .symbol => |i| {
                if (o.number[i] != none) return .{ .index = o.number[i], .addend = r.addend };
                const s = &out.symbols[i];
                if (s.place != .section) return error.Invalid;
                section = s.section;
                at +%= @bitCast(s.value);
            },
            .section => |i| section = i,
        }
        if (roleOf(&out.sections[section]) == .code) {
            if (at < 0) return error.Invalid;
            const f = o.funcAt(section, @intCast(at)) orelse return error.Invalid;
            if (o.name[f] == none) return error.Unsupported;
            return .{ .index = o.number[o.name[f]], .addend = at - @as(i64, @intCast(out.wasm.funcs[f].start)) };
        }
        if (o.own[section] == none) return error.Invalid;
        return .{ .index = o.own[section], .addend = at };
    }

    fn relocs(o: *Object, section: u32, base: u32) Error!void {
        for (o.out.relocsOf(section)) |*r| {
            const t = try o.target(r);
            try o.w.put(&.{@intCast(r.kind)});
            try o.uleb(base + r.offset);
            try o.uleb(t.index);
            if (hasAddend(r.kind)) try o.sleb(t.addend);
        }
    }
};

/// From object.sig, which has looked at the numbers in `out`.
pub fn write(out: *const Output, target: types.Target, w: *Writer) Error!void {
    const n = out.sections.len;
    const m = &out.wasm;
    if (m.symbols.len != out.symbols.len) return error.Invalid;
    for (m.funcs) |*f| {
        if (f.section >= n or f.start > f.end or f.end > out.sections[f.section].size or f.type >= m.types.len) return error.Invalid;
    }
    var o: Object = .{
        .out = out,
        .w = w,
        .wide = target.arch == .wasm64,
        .index = try w.list(out.symbols.len, none),
        .number = try w.list(out.symbols.len, none),
        .idle = try w.list(out.symbols.len, 0),
        .segment = try w.list(n, none),
        .own = try w.list(n, none),
        .place = try w.list(n, 0),
        .module = try w.list(n, none),
        .body = try w.list(m.funcs.len, 0),
        .name = try w.list(m.funcs.len, none),
    };

    // Undefined ones that only a directive names; `call_indirect` with the table 0 marks its own.
    for (out.symbols, o.idle) |*s, *x| x.* = @intFromBool(s.place == .undefined and s.desc & 0x20 == 0);
    for (out.relocs) |*r| switch (r.target) {
        .symbol => |i| o.idle[i] = 0,
        else => {},
    };

    // The numbers of what is imported come first, in the order of the symbols.
    var imports: [5]u32 = @splat(0);
    for (out.symbols, m.symbols, 0..) |*s, *x, i| {
        const kind = @backingInt(x.kind);
        switch (s.place) {
            .undefined => {
                if (x.kind == .data or o.idle[i] != 0) continue;
                if ((x.kind == .func or x.kind == .tag) and x.type >= m.types.len) return error.Invalid;
                o.index[i] = imports[kind];
                imports[kind] += 1;
            },
            // A number: nothing of it is left when it is only for this file.
            .absolute => if (s.binding != .local) return error.Unsupported,
            .common => return error.Unsupported,
            .section => {},
        }
    }
    const funcs = imports[@backingInt(types.Wasm.Kind.func)];
    o.imported = funcs;
    var tags: u32 = 0;
    for (out.symbols, m.symbols, 0..) |*s, *x, i| {
        if (s.place != .section) continue;
        switch (x.kind) {
            .func => {
                const f = for (m.funcs, 0..) |*f, k| {
                    if (f.section == s.section and f.start == s.value and f.start != f.end) break k;
                } else return error.Invalid;
                if (x.type != m.funcs[f].type) return error.Invalid;
                o.index[i] = funcs + @as(u32, @intCast(f));
                // Rather a name that others see.
                if (o.name[f] == none or (out.symbols[o.name[f]].binding == .local and s.binding != .local)) o.name[f] = @intCast(i);
            },
            .tag => {
                if (x.type >= m.types.len) return error.Invalid;
                o.index[i] = imports[@backingInt(types.Wasm.Kind.tag)] + tags;
                tags += 1;
            },
            // Their definitions are the linker's.
            .global, .table => return error.Unsupported,
            .data => {},
        }
    }

    // Segments: what has a size or a name.
    const named = try w.list(n, 0);
    for (out.symbols, m.symbols) |*s, *x| if (s.place == .section and x.kind == .data) {
        named[s.section] = 1;
    };
    var segments: u32 = 0;
    var total: u64 = 0;
    for (out.sections, 0..) |*s, i| {
        if (roleOf(s) != .data or (s.size == 0 and named[i] == 0)) continue;
        if (startsWith(u8, s.name, ".fini_array") or startsWith(u8, s.name, ".preinit_array")) return error.Unsupported;
        o.segment[i] = segments;
        segments += 1;
        total = std.mem.alignForward(u64, total, @max(s.alignment, 1)) + s.size;
    }
    for (out.symbols, m.symbols, 0..) |*s, *x, i| if (s.place == .section and x.kind == .data) {
        o.index[i] = o.segment[s.section];
    };

    try w.put(&.{ 0, 'a', 's', 'm', 1, 0, 0, 0 });
    if (m.types.len > 0) {
        const start = try o.begin(1);
        try o.uleb(m.types.len);
        for (m.types) |*t| {
            try w.put(&.{0x60});
            try o.text(t.params);
            try o.text(t.results);
        }
        try o.end(start);
    }
    {
        const start = try o.begin(2);
        var count: u64 = 1;
        for (imports) |x| count += x;
        try o.uleb(count);
        try o.text("env");
        try o.text("__linear_memory");
        try w.put(&.{ 2, if (o.wide) 4 else 0 });
        try o.uleb((total + 0xffff) >> 16);
        for (out.symbols, m.symbols, 0..) |*s, *x, i| {
            if (s.place != .undefined or o.index[i] == none) continue;
            try o.text(if (x.import_module.len > 0) x.import_module else "env");
            try o.text(importName(s, x));
            switch (x.kind) {
                .data => unreachable,
                .func => {
                    try w.put(&.{0});
                    try o.uleb(x.type);
                },
                .table => {
                    try w.put(&.{ 1, x.val, if (o.wide and eql(u8, s.name, "__indirect_function_table")) 4 else 0 });
                    try o.uleb(if (eql(u8, s.name, "__indirect_function_table")) 1 else 0);
                },
                .global => try w.put(&.{ 3, x.val, @intFromBool(x.mutable) }),
                .tag => {
                    try w.put(&.{ 4, 0 });
                    try o.uleb(x.type);
                },
            }
        }
        try o.end(start);
    }
    if (m.funcs.len > 0) {
        const start = try o.begin(3);
        try o.uleb(m.funcs.len);
        for (m.funcs) |*f| try o.uleb(f.type);
        try o.end(start);
    }
    if (tags > 0) {
        const start = try o.begin(13);
        try o.uleb(tags);
        for (out.symbols, m.symbols) |*s, *x| if (s.place == .section and x.kind == .tag) {
            try w.put(&.{0});
            try o.uleb(x.type);
        };
        try o.end(start);
    }
    var exports: u32 = 0;
    for (out.symbols, m.symbols) |*s, *x| {
        if (x.export_name.len == 0) continue;
        if (x.kind != .func or s.place != .section) return error.Unsupported;
        exports += 1;
    }
    if (exports > 0) {
        const start = try o.begin(7);
        try o.uleb(exports);
        for (m.symbols, 0..) |*x, i| if (x.export_name.len > 0) {
            try o.text(x.export_name);
            try w.put(&.{0});
            try o.uleb(o.index[i]);
        };
        try o.end(start);
    }
    // The functions whose addresses are taken, each once; 0 is no function.
    const taken = try w.list(out.symbols.len, 0);
    var elements: u32 = 0;
    for (out.relocs) |*r| {
        if (!isTaken(r.kind) or roleOf(&out.sections[r.section]) == .init) continue;
        const i = switch (r.target) {
            .symbol => |i| i,
            else => return error.Invalid,
        };
        if (!o.isFunction(i) or o.index[i] == none) return error.Invalid;
        if (taken[i] != 0) continue;
        taken[i] = 1;
        elements += 1;
    }
    if (elements > 0) {
        const table = for (out.symbols, m.symbols, 0..) |*s, *x, i| {
            if (x.kind == .table and eql(u8, s.name, "__indirect_function_table")) break o.index[i];
        } else return error.Invalid;
        const start = try o.begin(9);
        try w.put(&.{1});
        if (table == 0) try w.put(&.{0}) else {
            try w.put(&.{2});
            try o.uleb(table);
        }
        try w.put(&.{ if (o.wide) 0x42 else 0x41, 1, 0x0b });
        if (table != 0) try w.put(&.{0});
        try o.uleb(elements);
        for (taken, o.index) |t, i| if (t != 0) try o.uleb(i);
        try o.end(start);
    }
    if (m.funcs.len > 0) {
        const start = try o.begin(10);
        o.code = o.sections - 1;
        try o.uleb(m.funcs.len);
        for (m.funcs, 0..) |*f, k| {
            const bytes = out.sections[f.section].bytes[@intCast(f.start)..@intCast(f.end)];
            try o.uleb(bytes.len);
            o.body[k] = try w.small(w.pos - start);
            try w.put(bytes);
        }
        try o.end(start);
    }
    if (segments > 0) {
        const start = try o.begin(11);
        o.data = o.sections - 1;
        try o.uleb(segments);
        var at: u64 = 0;
        for (out.sections, 0..) |*s, i| {
            if (o.segment[i] == none) continue;
            at = std.mem.alignForward(u64, at, @max(s.alignment, 1));
            try w.put(&.{ 0, if (o.wide) 0x42 else 0x41 });
            if (!o.wide and at > 0xffff_ffff) return error.Unsupported;
            try o.sleb(if (o.wide) @intCast(at) else @as(i32, @bitCast(@as(u32, @intCast(at)))));
            try w.put(&.{0x0b});
            try o.uleb(s.size);
            o.place[i] = try w.small(w.pos - start);
            if (s.nobits) _ = try w.zeros(std.math.cast(usize, s.size) orelse return error.NoSpace) else try w.put(s.bytes);
            at += s.size;
        }
        try o.end(start);
    }
    for (out.sections, 0..) |*s, i| {
        if (roleOf(s) != .custom or isLast(s)) continue;
        const start = try o.beginCustom(customName(s));
        o.module[i] = o.sections - 1;
        try w.put(s.bytes);
        try o.end(start);
    }

    try linking(&o);

    for ([_]Role{ .code, .data }) |role| {
        var count: u64 = 0;
        for (out.sections, 0..) |*s, i| if (roleOf(s) == role and (role == .code or o.segment[i] != none)) {
            count += s.reloc_count;
        };
        if (count == 0) continue;
        const start = try o.beginCustom(if (role == .code) "reloc.CODE" else "reloc.DATA");
        try o.uleb(if (role == .code) o.code else o.data);
        try o.uleb(count);
        // Both the functions and the segments are in the order of the sections.
        for (out.sections, 0..) |*s, i| {
            if (roleOf(s) != role) continue;
            if (role == .data) {
                if (o.segment[i] != none) try o.relocs(@intCast(i), o.place[i]);
                continue;
            }
            for (out.relocsOf(@intCast(i))) |*r| {
                const f = o.funcAt(@intCast(i), r.offset) orelse return error.Invalid;
                const t = try o.target(r);
                try w.put(&.{@intCast(r.kind)});
                try o.uleb(o.body[f] + (r.offset - m.funcs[f].start));
                try o.uleb(t.index);
                if (hasAddend(r.kind)) try o.sleb(t.addend);
            }
        }
        try o.end(start);
    }
    for (out.sections, 0..) |*s, i| {
        if (o.module[i] == none or s.reloc_count == 0) continue;
        const nm = customName(s);
        const start = try o.begin(0);
        try o.uleb("reloc.".len + nm.len);
        try w.put("reloc.");
        try w.put(nm);
        try o.uleb(o.module[i]);
        try o.uleb(s.reloc_count);
        try o.relocs(@intCast(i), 0);
        try o.end(start);
    }
    for (out.sections) |*s| {
        if (roleOf(s) != .custom or !isLast(s)) continue;
        if (s.reloc_count != 0) return error.Unsupported;
        const start = try o.beginCustom(customName(s));
        try w.put(s.bytes);
        try o.end(start);
    }
}
fn importName(s: *const Symbol, x: *const types.Wasm.Extra) []const u8 {
    return if (x.import_name.len > 0) x.import_name else s.name;
}

/// The symbols, the segments, the functions to call first, the groups.
fn linking(o: *Object) Error!void {
    const out = o.out;
    const m = &out.wasm;
    const w = o.w;
    // Relocations by section and place need a symbol for the section.
    const wanted = try w.list(out.sections.len, 0);
    for (out.relocs) |*r| {
        if (r.kind == 6) continue;
        const section = switch (r.target) {
            .none => return error.Invalid,
            .section => |i| i,
            .symbol => |i| blk: {
                const s = &out.symbols[i];
                if (o.index[i] != none or s.place != .section) continue;
                break :blk s.section;
            },
        };
        switch (roleOf(&out.sections[section])) {
            .code => {},
            .data, .custom => wanted[section] = 1,
            .none, .init => return error.Unsupported,
        }
    }
    var count: u32 = 0;
    for (out.symbols, m.symbols, 0..) |*s, *x, i| {
        if (o.index[i] == none and !(s.place == .undefined and x.kind == .data and o.idle[i] == 0)) continue;
        o.number[i] = count;
        count += 1;
    }
    for (wanted, o.own) |x, *own| if (x != 0) {
        own.* = count;
        count += 1;
    };

    const start = try o.beginCustom("linking");
    try o.uleb(2);
    if (count > 0) {
        try w.put(&.{8});
        const part = try o.length();
        try o.uleb(count);
        for (out.symbols, m.symbols, 0..) |*s, *x, i| {
            if (o.number[i] == none) continue;
            const undefined_ = s.place == .undefined;
            var flags: u32 = switch (s.binding) {
                .global => 0,
                .weak => 1,
                .local => 2,
                .unique => return error.Unsupported,
            };
            if (s.visibility != .default) flags |= 4;
            if (undefined_) flags |= 0x10;
            if (x.export_name.len > 0) flags |= 0x20;
            if (s.desc & 0x20 != 0) flags |= 0x80;
            if (x.kind == .data and (s.kind == .tls or (!undefined_ and out.sections[s.section].flags & 0x400 != 0))) flags |= 0x100;
            const explicit = undefined_ and x.kind != .data and !eql(u8, importName(s, x), s.name);
            if (explicit) flags |= 0x40;
            try w.put(&.{@as(u8, switch (x.kind) {
                .func => 0,
                .data => 1,
                .global => 2,
                .tag => 4,
                .table => 5,
            })});
            try o.uleb(flags);
            if (x.kind == .data) {
                try o.text(s.name);
                if (undefined_) continue;
                try o.uleb(o.index[i]);
                try o.uleb(s.value);
                // As much as there is: an end has nothing behind it.
                try o.uleb(@min(s.size, out.sections[s.section].size -| s.value));
                continue;
            }
            try o.uleb(o.index[i]);
            if (!undefined_ or explicit) try o.text(s.name);
        }
        for (o.own, 0..) |own, i| {
            if (own == none) continue;
            const s = &out.sections[i];
            if (o.segment[i] == none) {
                if (o.module[i] == none) return error.Unsupported;
                try w.put(&.{ 3, 2 });
                try o.uleb(o.module[i]);
                continue;
            }
            try w.put(&.{1});
            try o.uleb(if (s.flags & 0x400 != 0) 0x102 else 2);
            try o.text(s.name);
            try o.uleb(o.segment[i]);
            try o.uleb(0);
            try o.uleb(s.size);
        }
        try o.end(part);
    }
    {
        var segments: u32 = 0;
        for (o.segment) |x| segments += @intFromBool(x != none);
        if (segments > 0) {
            try w.put(&.{5});
            const part = try o.length();
            try o.uleb(segments);
            for (out.sections, 0..) |*s, i| {
                if (o.segment[i] == none) continue;
                try o.text(s.name);
                try o.uleb(@ctz(@max(s.alignment, 1)));
                var flags: u32 = 0;
                if (s.flags & 0x30 == 0x30 and s.entsize == 1) flags |= 1;
                if (s.flags & 0x400 != 0) flags |= 2;
                if (s.flags & 0x20_0000 != 0) flags |= 4;
                try o.uleb(flags);
            }
            try o.end(part);
        }
    }
    {
        const word: u64 = if (o.wide) 8 else 4;
        var first: u64 = 0;
        for (out.sections, 0..) |*s, i| {
            if (roleOf(s) != .init) continue;
            const list = out.relocsOf(@intCast(i));
            // Each is the address of a function of this file.
            if (s.nobits or s.size != list.len * word) return error.Unsupported;
            first += list.len;
        }
        if (first > 0) {
            try w.put(&.{6});
            const part = try o.length();
            try o.uleb(first);
            for (out.sections, 0..) |*s, i| {
                if (roleOf(s) != .init) continue;
                const base = ".init_array.";
                const priority: u32 = if (s.name.len < base.len) 65535 else std.fmt.parseInt(u16, s.name[base.len..], 10) catch return error.Unsupported;
                for (out.relocsOf(@intCast(i))) |*r| {
                    const k = switch (r.target) {
                        .symbol => |k| k,
                        else => return error.Unsupported,
                    };
                    if (!o.isFunction(k) or out.symbols[k].place != .section or !isTaken(r.kind)) return error.Unsupported;
                    try o.uleb(priority);
                    try o.uleb(o.number[k]);
                }
            }
            try o.end(part);
        }
    }
    // Sections of a group that have come before are done.
    var groups: u32 = 0;
    for (out.sections, 0..) |*s, i| groups += @intFromBool(isFirst(out, s, i));
    if (groups > 0) {
        try w.put(&.{7});
        const part = try o.length();
        try o.uleb(groups);
        for (out.sections, 0..) |*g, k| {
            if (!isFirst(out, g, k)) continue;
            try o.text(g.group);
            try o.uleb(0);
            for (0..2) |pass| {
                var members: u32 = 0;
                for (out.sections, 0..) |*s, i| {
                    if (!eql(u8, s.group, g.group)) continue;
                    if (o.segment[i] != none) {
                        members += 1;
                        if (pass == 1) {
                            try w.put(&.{0});
                            try o.uleb(o.segment[i]);
                        }
                    }
                    if (o.module[i] != none) {
                        members += 1;
                        if (pass == 1) {
                            try w.put(&.{5});
                            try o.uleb(o.module[i]);
                        }
                    }
                    for (m.funcs, 0..) |*f, j| if (f.section == i) {
                        members += 1;
                        if (pass == 1) {
                            try w.put(&.{1});
                            try o.uleb(o.imported + j);
                        }
                    };
                }
                if (pass == 0) try o.uleb(members);
            }
        }
        try o.end(part);
    }
    try o.end(start);
}
/// The first section of its group.
fn isFirst(out: *const Output, s: *const Section, i: usize) bool {
    if (s.group.len == 0) return false;
    for (out.sections[0..i]) |*x| if (eql(u8, x.group, s.group)) return false;
    return true;
}
