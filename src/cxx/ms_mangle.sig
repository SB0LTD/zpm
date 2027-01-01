//! @zpm/cxx: the names of functions, variables and class data in object files as Visual C++
//! writes them ("decorated names"): `?f@N@@YAXH@Z` is `void N::f(int)`.
//!
//! A name is written from the inside out and ends with an empty part. The first ten different
//! parts are called by a digit when they come again, and so are the first ten types of parameters
//! that take more than one letter. The name of a template with its arguments counts for itself:
//! inside of it both lists start empty.
//!
//! Functions that differ only in their constraints get a hash of the constraint behind the name;
//! Visual C++ has nothing for them.

const std = @import("std");
const base = @import("base.sig");
const lex = @import("lex.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const layout = @import("layout.sig");
const mangle = @import("mangle.sig");
const constant_ = @import("constant.sig");
const site_ = @import("site.sig");

const none = base.none;
const Error = base.Error;
const Unit = unit.Unit;
const Type = types.Type;
const Variant = mangle.Variant;

/// How pointers to members of a class are made (ms_layout.sig).
pub const Inheritance = enum(u8) { single, multiple, virtual, unspecified };

const Part = struct { start: u32, end: u32 };

/// What is known at one level of template arguments.
const Known = struct {
    names: [10]Part = undefined,
    nnames: u32 = 0,
    params: [10]u32 = undefined,
    nparams: u32 = 0,
};

/// What stands in front of a type when it has const or volatile.
const Place = enum {
    /// Behind a pointer: always a letter.
    whole,
    /// A parameter: they do not matter.
    drop,
    /// A template argument, an element.
    escape,
    result,
};

pub const Mangler = struct {
    u: *Unit,
    out: []u8,
    len: usize = 0,
    known: Known = .{},
    loc: u32 = 0,

    pub fn init(u: *Unit, out: []u8) Mangler {
        return .{ .u = u, .out = out };
    }

    // ---- writing ----

    fn put(m: *Mangler, s: []const u8) Error!void {
        if (s.len > m.out.len - m.len) return error.NoSpace;
        @memcpy(m.out[m.len..][0..s.len], s);
        m.len += s.len;
    }
    fn print(m: *Mangler, comptime f: []const u8, args: anytype) Error!void {
        const s = std.fmt.bufPrint(m.out[m.len..], f, args) catch return error.NoSpace;
        m.len += s.len;
    }
    fn refuse(m: *Mangler, what: []const u8) error{Invalid} {
        return m.u.fail(m.loc, what, none);
    }
    fn done(m: *Mangler) []const u8 {
        return m.out[0..m.len];
    }

    /// 1 to 10 are one digit, others are hexadecimal with the letters A to P and an end.
    fn number(m: *Mangler, n: i128) Error!void {
        var x: u128 = @abs(n);
        if (n < 0) try m.put("?");
        if (x == 0) return m.put("A@");
        if (x <= 10) return m.put(&.{'0' + @as(u8, @intCast(x - 1))});
        var digits: [32]u8 = undefined;
        var k: usize = digits.len;
        while (x != 0) : (x >>= 4) {
            k -= 1;
            digits[k] = 'A' + @as(u8, @intCast(x & 15));
        }
        try m.put(digits[k..]);
        try m.put("@");
    }

    /// What has been written from `start` on is a part of a name: it gets its end, or becomes a digit.
    fn part(m: *Mangler, start: usize) Error!void {
        const s = m.out[start..m.len];
        for (m.known.names[0..m.known.nnames], 0..) |x, i| {
            if (!std.mem.eql(u8, m.out[x.start..x.end], s)) continue;
            m.len = start;
            return m.put(&.{'0' + @as(u8, @intCast(i))});
        }
        if (m.known.nnames < 10) {
            m.known.names[m.known.nnames] = .{ .start = @intCast(start), .end = @intCast(m.len) };
            m.known.nnames += 1;
        }
        try m.put("@");
    }
    fn source(m: *Mangler, s: []const u8) Error!void {
        const start = m.len;
        try m.put(s);
        try m.part(start);
    }

    // ---- entry points ----

    pub fn symbol(m: *Mangler, d: u32, v: Variant) Error![]const u8 {
        const x = m.u.decl(d);
        m.loc = x.loc;
        if (x.asm_name != none) {
            try m.put(m.u.text(x.asm_name));
        } else if (isPlain(m.u, d)) {
            try m.plain(d);
        } else try m.encoding(d, v);
        return m.done();
    }
    /// What the assembler calls a name of C: on x86 the way it is called is part of it.
    fn plain(m: *Mangler, d: u32) Error!void {
        const u = m.u;
        const x = u.decl(d);
        const name = u.text(x.name);
        if (u.target.arch != .x86) return m.put(name);
        const how = if (x.kind == .function) u.types.conventionOf(x.ty, false) else .cdecl;
        switch (how) {
            .stdcall, .fastcall => {},
            .vectorcall => return m.refuse("a C function with '__vectorcall' is not supported on 32-bit Windows"),
            else => return m.print("_{s}", .{name}),
        }
        var bytes: u64 = 0;
        for (0..u.types.params_of(x.ty).len) |i| {
            const p = u.types.params_of(x.ty)[i];
            bytes += if (u.types.isRef(p)) 4 else std.mem.alignForward(u64, (try layout.sizeOf(u, p, x.loc)).size, 4);
        }
        return m.print("{c}{s}@{d}", .{ @as(u8, if (how == .stdcall) '_' else '@'), name, bytes });
    }

    /// Names that C knows as well.
    fn isPlain(u: *const Unit, d: u32) bool {
        const x = u.decl(d);
        if (u.memberOf(d) != null) return false;
        return x.flags.c_linkage or (x.kind == .function and x.scope == Unit.global and x.name == u.known.main);
    }

    /// The object that is a template argument and has its value for a name.
    pub fn ofObject(m: *Mangler, d: u32) Error![]const u8 {
        m.loc = m.u.decl(d).loc;
        try m.put("??__N");
        try m.objectValue(d);
        try m.put("@");
        return m.done();
    }

    /// `.?AUA@@`, `.H`: the name in the `type_info` of a type.
    pub fn typeText(m: *Mangler, t: Type) Error![]const u8 {
        try m.put(".");
        try m.typeName(t, .result);
        return m.done();
    }
    /// `??_R0`: its `type_info`.
    pub fn typeDescriptor(m: *Mangler, t: Type) Error![]const u8 {
        try m.put("??_R0");
        try m.typeName(t, .result);
        try m.put("@8");
        return m.done();
    }

    pub const Table = enum {
        /// Of virtual functions.
        vftable,
        /// Of the places of virtual bases.
        vbtable,
        /// What the word in front of a vftable leads to.
        locator,
    };

    /// `??_7`, `??_8` and `??_R4` of a class. `path`: the bases that tell which, when there are several.
    pub fn table(m: *Mangler, what: Table, class: u32, path: []const u32) Error![]const u8 {
        try m.put(switch (what) {
            .vftable => "??_7",
            .vbtable => "??_8",
            .locator => "??_R4",
        });
        try m.nested(class, .plain);
        try m.put(if (what == .vbtable) "7B" else "6B");
        for (path) |b| try m.nested(b, .plain);
        try m.put("@");
        return m.done();
    }

    /// `??_R1`: what a class says of one of its bases, or of itself: where it is and how it is seen.
    pub fn baseDescriptor(m: *Mangler, class: u32, at: i32, vbptr: i32, entry: i32, flags: u32) Error![]const u8 {
        try m.put("??_R1");
        try m.number(at);
        try m.number(vbptr);
        try m.number(entry);
        try m.number(flags);
        try m.nested(class, .plain);
        try m.put("8");
        return m.done();
    }
    /// `??_R2`: the list of those; `??_R3`: what leads to the list.
    pub fn baseArray(m: *Mangler, class: u32) Error![]const u8 {
        try m.put("??_R2");
        try m.nested(class, .plain);
        try m.put("8");
        return m.done();
    }
    pub fn hierarchy(m: *Mangler, class: u32) Error![]const u8 {
        try m.put("??_R3");
        try m.nested(class, .plain);
        try m.put("8");
        return m.done();
    }

    /// `??_C@`: a string of units of `unit_size` bytes, the lowest byte first, with its zero.
    pub fn string(m: *Mangler, bytes: []const u8, unit_size: u32, wide: bool) Error![]const u8 {
        try m.put(if (wide) "??_C@_1" else "??_C@_0");
        try m.number(@intCast(bytes.len));
        const crc = ~std.hash.Crc32.hash(bytes);
        try m.number(crc);
        const n = @min(bytes.len, if (wide) @as(usize, 64) else 32);
        for (0..n) |i| {
            // The highest byte of each unit comes first.
            const at = i - i % unit_size + (unit_size - 1 - i % unit_size);
            try m.byte(bytes[at]);
        }
        try m.put("@");
        return m.done();
    }
    fn byte(m: *Mangler, c: u8) Error!void {
        if (std.ascii.isAlphanumeric(c) or c == '_' or c == '$') return m.put(&.{c});
        if (std.ascii.isAlphabetic(c & 0x7f)) return m.put(&.{ '?', c & 0x7f });
        if (std.mem.indexOfScalar(u8, ",/\\:. \n\t'-", c)) |i| return m.put(&.{ '?', '0' + @as(u8, @intCast(i)) });
        try m.put(&.{ '?', '$', 'A' + (c >> 4), 'A' + (c & 15) });
    }

    /// The word that counts how far the start of the `n`th static variable of a block has come.
    pub fn guard(m: *Mangler, d: u32, n: u32) Error![]const u8 {
        m.loc = m.u.decl(d).loc;
        try m.print("?$TSS{d}@", .{n});
        try m.qualifiers(d);
        try m.put("4HA");
        return m.done();
    }

    /// The object number `n` that a reference in the start of the variable `d` keeps alive.
    pub fn referenceTemporary(m: *Mangler, d: u32, n: u32) Error![]const u8 {
        try m.print("?$RT{d}@", .{n + 1});
        try m.encodingOf(d, .plain);
        return m.done();
    }

    /// How a thunk changes `this`: `fixed` bytes; or first by the word `vtordisp` in front of it.
    pub const Adjust = struct {
        fixed: i32 = 0,
        /// Where that word is from `this`, or 0.
        vtordisp: i32 = 0,
        /// With `vtordisp`: also over a virtual base: where the vbtable's pointer is, and the entry.
        vbptr: i32 = 0,
        entry: i32 = 0,
    };

    /// A thunk to `d`. `result`: the function it overrides, whose other result it gives; or none.
    pub fn thunk(m: *Mangler, d: u32, v: Variant, a: Adjust, result: u32) Error![]const u8 {
        const u = m.u;
        m.loc = u.decl(d).loc;
        try m.put("?");
        try m.nested(d, v);
        const access: u8 = if (result != none) 2 else switch (u.decl(d).flags.access) {
            .private => 0,
            .protected => 1,
            .public => 2,
        };
        if (a.vtordisp != 0) {
            try m.put("$");
            if (a.vbptr != 0) {
                try m.put("R");
                try m.put(&.{'0' + 2 * access});
                try m.number(a.vbptr);
                try m.number(a.entry);
                try m.number(a.vtordisp);
            } else {
                try m.put(&.{'0' + 2 * access});
                try m.number(@as(u32, @bitCast(a.vtordisp)));
            }
            try m.number(@as(u32, @bitCast(-a.fixed)));
        } else if (a.fixed != 0) {
            try m.put(&.{"GOW"[access]});
            try m.number(@as(u32, @bitCast(-a.fixed)));
        } else try m.put(&.{"AIQ"[access]});
        try m.functionType(u.decl(if (result != none) result else d).ty, d, v, true);
        return m.done();
    }

    /// `??_9`: calls the function at `offset` of the vftable of the object it gets.
    pub fn virtualCall(m: *Mangler, class: u32, offset: u64, how: types.Convention) Error![]const u8 {
        try m.put("?");
        try m.virtualCallPart(class, offset, how);
        return m.done();
    }
    fn virtualCallPart(m: *Mangler, class: u32, offset: u64, how: types.Convention) Error!void {
        try m.put("?_9");
        try m.nested(class, .plain);
        try m.put("$B");
        try m.number(offset);
        try m.put("A");
        try m.convention(how);
    }

    // ---- functions and variables ----

    fn encoding(m: *Mangler, d: u32, v: Variant) Error!void {
        try m.put("?");
        try m.encodingOf(d, v);
    }
    fn encodingOf(m: *Mangler, d: u32, v: Variant) Error!void {
        const u = m.u;
        const x = u.decl(d);
        try m.nested(d, v);
        if (x.kind != .function) return m.variable(d);
        if (isPlain(u, d)) return m.put("9");
        const f = u.funcOf(d);
        const has_object = u.memberOf(d) != null and !x.flags.static and !f.explicit_this;
        if (u.memberOf(d) == null) {
            try m.put("Y");
        } else {
            const letters: []const u8 = if (!has_object) "CKS" else if (f.virtual) "EMU" else "AIQ";
            try m.put(&.{letters[2 - @as(usize, @backingInt(x.flags.access))]});
        }
        try m.functionType(x.ty, d, v, has_object);
        if (f.conditions != none) try m.print("$enable_if{d}", .{u.list(f.conditions)[1]});
        var w: mangle.Mangler = .init(u, &.{});
        if (w.constraintOf(d)) |h| try m.print("$requires{x:0>10}", .{h & 0xff_ffff_ffff});
    }

    fn variable(m: *Mangler, d: u32) Error!void {
        const u = m.u;
        const x = u.decl(d);
        if (u.memberOf(d) != null) {
            try m.put(&.{"012"[2 - @as(usize, @backingInt(x.flags.access))]});
        } else try m.put(if (m.blockOf(d) != null) "4" else "3");
        const t = &u.types;
        switch (t.kind(x.ty)) {
            .pointer, .lref, .rref, .member_ptr => |k| {
                try m.typeName(x.ty, .drop);
                try m.extended(x.ty, false);
                if (k == .member_ptr) {
                    try m.memberQualifiers(t.node(x.ty).a);
                    return m.nested(t.node(t.memberClass(x.ty)).b, .plain);
                }
                return m.constness(t.cvOf(t.node(x.ty).a));
            },
            .array => {
                // As a pointer to the first element, without the letter for 64 bits.
                const e = t.node(x.ty).a;
                try m.pointerLetter(t.cvOf(e));
                try m.typeName(e, .whole);
                if (t.kind(e) == .array) return m.put("A");
                return m.constness(e);
            },
            else => {
                try m.typeName(x.ty, .drop);
                return m.constness(x.ty);
            },
        }
    }

    /// `object`: the letters for the object that a member function is called for are written.
    fn functionType(m: *Mangler, ty: Type, d: u32, v: Variant, object: bool) Error!void {
        const u = m.u;
        const t = &u.types;
        const n = t.node(ty).*;
        if (object) {
            if (u.target.word() == 8) try m.put("E");
            switch (n.flags.ref) {
                .none => {},
                .l => try m.put("G"),
                .r => try m.put("H"),
            }
            try m.put(&.{"ABCD"[n.cv & 3]});
        }
        try m.convention(t.conventionOf(ty, object));
        const role: unit.Role = if (d == none) .plain else u.funcOf(d).role;
        switch (role) {
            .constructor => try m.put("@"),
            .destructor => {
                // What the compiler makes of a destructor has another type.
                switch (v) {
                    .deleting, .vector_deleting => return m.put(if (u.target.word() == 8) "PEAXI@Z" else "PAXI@Z"),
                    .complete => return m.put("XXZ"),
                    else => {},
                }
                try m.put("@");
            },
            else => {
                const written = if (d == none) .void else u.funcOf(d).auto_result;
                const in_lambda = d != none and role != .conversion and if (u.memberOf(d)) |c| u.classOf(c).lambda else false;
                if (in_lambda) {
                    try m.put("@");
                } else if (written == .auto or written == .decltype_auto) {
                    try m.put("?A?");
                    try m.source(if (written == .auto) "<auto>" else "<decltype-auto>");
                    try m.put("@");
                } else {
                    const r = n.a;
                    try m.typeName(if (t.kind(r) == .void) r.bare() else r, .result);
                }
            },
        }
        const ps = t.params_of(ty);
        if (ps.len == 0 and !n.flags.variadic) {
            try m.put("X");
        } else {
            for (0..ps.len) |i| {
                if (i == 0 and d != none and u.funcOf(d).explicit_this) try m.put("_V");
                try m.parameter(t.params_of(ty)[i]);
            }
            try m.put(if (n.flags.variadic) "Z" else "@");
        }
        // A declared function does not tell; a type does.
        try m.put(if (d == none and n.flags.noexcept) "_E" else "Z");
    }

    fn parameter(m: *Mangler, t: Type) Error!void {
        for (m.known.params[0..m.known.nparams], 0..) |x, i| {
            if (x == t.raw()) return m.put(&.{'0' + @as(u8, @intCast(i))});
        }
        const start = m.len;
        try m.typeName(t, .drop);
        if (m.len - start > 1 and m.known.nparams < 10) {
            m.known.params[m.known.nparams] = t.raw();
            m.known.nparams += 1;
        }
    }

    fn convention(m: *Mangler, c: types.Convention) Error!void {
        try m.put(switch (c) {
            .usual, .cdecl => "A",
            .thiscall => "E",
            .stdcall => "G",
            .fastcall => "I",
            .vectorcall => "Q",
            else => return m.refuse("a C++ function that is called as on another system is not supported here"),
        });
    }

    // ---- names ----

    fn templateFor(m: *Mangler, d: u32) ?u32 {
        const x = m.u.decl(d);
        if (x.from == none or x.args == none or m.u.decl(x.from).kind != .template) return null;
        return x.from;
    }

    /// The name of `d` and of all it is in, with the end.
    fn nested(m: *Mangler, d: u32, v: Variant) Error!void {
        try m.unqualified(d, v);
        try m.qualifiers(d);
    }

    const Block = struct { function: u32, scope: u32 };
    /// The function whose body `d` is declared in itself, not as a member of something in it.
    fn blockOf(m: *const Mangler, d: u32) ?Block {
        const u = m.u;
        var s = u.decl(d).scope;
        const first = s;
        while (s != none) : (s = u.scope(s).parent) switch (u.scope(s).kind) {
            .function => return if (u.scope(s).decl == none) null else .{ .function = u.scope(s).decl, .scope = first },
            .block, .template, .params => {},
            else => return null,
        };
        return null;
    }
    /// The body of a function is its second scope, the first has the parameters; the blocks in it are
    /// counted as they come.
    fn blockNumber(m: *const Mangler, b: Block) u32 {
        const u = m.u;
        const top = u.decl(b.function).inner;
        if (top == none or b.scope <= top) return 2;
        var n: u32 = 2;
        var s = top + 1;
        while (s <= b.scope) : (s += 1) {
            if (u.scope(s).kind != .block) continue;
            var x = s;
            while (x != none and u.scope(x).kind == .block) x = u.scope(x).parent;
            if (x == top) n += 1;
        }
        return n;
    }

    fn qualifiers(m: *Mangler, of: u32) Error!void {
        const u = m.u;
        var d = of;
        while (true) {
            if (m.blockOf(d)) |b| {
                const lambda = u.decl(d).kind == .class and u.classOf(d).lambda;
                try m.put("?");
                // They have numbers of their own.
                try m.number(if (lambda) 1 else m.blockNumber(b));
                try m.put("?");
                try m.encoding(b.function, if (u.funcOf(b.function).role == .destructor) .base else .plain);
                break;
            }
            var s = u.decl(d).scope;
            while (s != none) : (s = u.scope(s).parent) switch (u.scope(s).kind) {
                .template, .params, .block, .function => {},
                .namespace => {
                    const y = u.decl(u.scope(s).decl);
                    if (!y.flags.c_linkage or y.name != none) break;
                },
                else => break,
            };
            if (s == none or u.scope(s).kind == .global) break;
            d = u.scope(s).decl;
            try m.unqualified(d, .plain);
        }
        try m.put("@");
    }

    fn unqualified(m: *Mangler, d: u32, v: Variant) Error!void {
        const u = m.u;
        const x = u.decl(d);
        const t = m.templateFor(d) orelse return m.simple(d, v);
        const start = m.len;
        const outer = m.known;
        m.known = .{};
        try m.put("?$");
        try m.simple(d, v);
        try m.arguments(t, x.args);
        m.known = outer;
        // Only those of classes are looked for when they come again.
        if (x.kind == .class) return m.part(start);
        try m.put("@");
    }

    fn simple(m: *Mangler, d: u32, v: Variant) Error!void {
        const u = m.u;
        const x = u.decl(d);
        switch (x.kind) {
            .function => {
                const f = u.funcOf(d);
                switch (f.role) {
                    .constructor => try m.put("?0"),
                    .destructor => try m.put(switch (v) {
                        .complete => "?_D",
                        .deleting => "?_G",
                        .vector_deleting => "?_E",
                        else => "?1",
                    }),
                    .conversion => try m.put("?B"),
                    .operator => try m.put(operatorName(f.op, f.array) orelse return m.refuse("this operator has no name in object files")),
                    .literal => {
                        try m.put("?__K");
                        // The name is `""_x`.
                        const n = u.text(x.name);
                        try m.source(if (n.len > 2) n[2..] else n);
                    },
                    .guide => return m.refuse("a deduction guide has no name in object files"),
                    .plain => try m.source(u.text(x.name)),
                }
            },
            .class => {
                const c = u.classOf(d);
                if (c.lambda) {
                    const start = m.len;
                    const n = m.lambdaNumber(d);
                    if (c.outer_function == none) try m.print("<lambda_{x:0>8}_{d}>", .{ m.fileHash(), n }) else try m.print("<lambda_{d}>", .{n});
                    try m.part(start);
                } else if (x.name == none) {
                    const start = m.len;
                    try m.print("<unnamed-type-$S{d}>", .{c.number + 1});
                    try m.part(start);
                } else try m.source(u.text(x.name));
            },
            .enumeration => if (x.name == none) {
                const start = m.len;
                try m.print("<unnamed-enum-$S{d}>", .{(if (x.b == none) 0 else x.b) + 1});
                try m.part(start);
            } else try m.source(u.text(x.name)),
            .namespace => if (x.name == none) try m.print("?A0x{x:0>8}@", .{m.fileHash()}) else try m.source(u.text(x.name)),
            else => {
                if (x.name == none) return m.refuse("something without a name needs one in the object file");
                try m.source(u.text(x.name));
            },
        }
    }

    /// The first of a function is 1.
    fn lambdaNumber(m: *const Mangler, d: u32) u32 {
        const u = m.u;
        const own = u.classOf(d);
        var n: u32 = 1;
        for (u.classes.slice()[0..u.decl(d).x]) |*y| {
            if (y.lambda and y.complete and y.outer_function == own.outer_function) n += 1;
        }
        return n;
    }
    /// Tells unnamed namespaces of one file from those of others: types are compared by their names.
    fn fileHash(m: *Mangler) u32 {
        const u = m.u;
        if (u.file_hash == 0) {
            var h: std.hash.Fnv1a_64 = .init();
            for (u.tokens) |t| {
                h.update(std.mem.asBytes(&std.mem.nativeToLittle(u32, t.loc)));
                if (t.sym != none) h.update(u.text(t.sym));
            }
            const x = h.final();
            u.file_hash = @max(1, @as(u32, @truncate(x ^ (x >> 32))));
        }
        return u.file_hash;
    }

    // ---- types ----

    fn builtin(k: types.Kind) ?[]const u8 {
        return switch (k) {
            .void => "X",
            .bool => "_N",
            .char => "D",
            .schar => "C",
            .uchar => "E",
            .wchar => "_W",
            .char8 => "_Q",
            .char16 => "_S",
            .char32 => "_U",
            .short => "F",
            .ushort => "G",
            .int => "H",
            .uint => "I",
            .long => "J",
            .ulong => "K",
            .llong => "_J",
            .ullong => "_K",
            .int128 => "_L",
            .uint128 => "_M",
            .float => "M",
            .double => "N",
            .ldouble => "O",
            .nullptr => "$$T",
            .auto => "_P",
            .decltype_auto => "_T",
            else => null,
        };
    }

    fn constness(m: *Mangler, t: Type) Error!void {
        try m.put(&.{"ABCD"[@as(usize, @intFromBool(t.is_const)) + 2 * @as(usize, @intFromBool(t.is_volatile))]});
    }
    fn memberQualifiers(m: *Mangler, t: Type) Error!void {
        try m.put(&.{"QRST"[@as(usize, @intFromBool(t.is_const)) + 2 * @as(usize, @intFromBool(t.is_volatile))]});
    }
    fn pointerLetter(m: *Mangler, t: Type) Error!void {
        try m.put(&.{"PQRS"[@as(usize, @intFromBool(t.is_const)) + 2 * @as(usize, @intFromBool(t.is_volatile))]});
    }
    /// `E` for 64 bits, `I` for restrict. `code`: it leads to a function.
    fn extended(m: *Mangler, t: Type, code: bool) Error!void {
        if (m.u.target.word() == 8 and !code) try m.put("E");
        if (t.is_restrict) try m.put("I");
    }

    fn typeName(m: *Mangler, ty: Type, place: Place) Error!void {
        const u = m.u;
        const t = &u.types;
        const k = t.kind(ty);
        const n = t.node(ty).*;
        if (n.dependent) return m.refuse("a type that depends on a template parameter has no name in object files");
        if (k == .array) {
            switch (place) {
                .whole => try m.put("A"),
                .escape, .result => try m.put("$$B"),
                .drop => {},
            }
            var dims: u32 = 0;
            var e = ty;
            while (t.kind(e) == .array) : (e = t.node(e).a) dims += 1;
            try m.put("Y");
            try m.number(dims);
            e = ty;
            while (t.kind(e) == .array) : (e = t.node(e).a) {
                try m.number(if (t.node(e).flags.unknown) 0 else t.arrayLen(e));
            }
            return m.typeName(e, .escape);
        }
        const points = k == .pointer or k == .member_ptr;
        const has = ty.is_const or ty.is_volatile;
        switch (place) {
            .drop => {},
            .whole => {
                if (k == .func) {
                    try m.put("6");
                    return m.functionType(ty, none, .plain, false);
                }
                try m.constness(ty);
            },
            .escape => if (!points and has) {
                try m.put("$$C");
                try m.constness(ty);
            },
            .result => if ((!points and has) or k == .record or k == .enum_ or k == .vector or k == .complex or k == .atomic or k == .bitint or k == .float16 or k == .fp16 or k == .bf16) {
                try m.put("?");
                try m.constness(ty);
            },
        }
        if (builtin(k)) |s| return m.put(s);
        switch (k) {
            .pointer => {
                try m.pointerLetter(ty);
                try m.extended(ty, t.kind(n.a) == .func);
                try m.typeName(n.a, .whole);
            },
            .other_pointer => {
                try m.pointerLetter(ty);
                if (u.target.word() == 4) try m.put("E");
                if (ty.is_restrict) try m.put("I");
                try m.typeName(t.pointee(n.a), .whole);
            },
            .lref, .rref => {
                try m.put(if (k == .lref) "A" else "$$Q");
                try m.extended(ty, t.kind(n.a) == .func);
                try m.typeName(n.a, .whole);
            },
            .member_ptr => {
                try m.pointerLetter(ty);
                const code = t.kind(n.a) == .func;
                try m.extended(ty, code);
                const class = t.node(t.memberClass(ty)).b;
                if (code) {
                    try m.put("8");
                    try m.nested(class, .plain);
                    return m.functionType(n.a, none, .plain, true);
                }
                try m.memberQualifiers(t.cvOf(n.a));
                try m.nested(class, .plain);
                try m.typeName(n.a, .drop);
            },
            .func => {
                const object = n.cv != 0 or n.flags.ref != .none;
                try m.put(if (object) "$$A8@@" else "$$A6");
                try m.functionType(ty, none, .plain, object);
            },
            .record => {
                try m.put(switch (u.classOf(n.b).key) {
                    .@"union" => "T",
                    .@"struct" => "U",
                    .class => "V",
                });
                try m.nested(n.b, .plain);
            },
            .enum_ => {
                try m.put("W4");
                try m.nested(n.b, .plain);
            },
            .vector => {
                if (m.registerName(ty)) |s| {
                    try m.put(s);
                    return m.put("@@");
                }
                const start = try m.special("?$__vector@");
                try m.typeName(n.a, .escape);
                try m.put("$0");
                try m.number(n.b);
                try m.endSpecial(start);
            },
            .complex, .atomic => {
                const start = try m.special(if (k == .complex) "?$_Complex@" else "?$_Atomic@");
                try m.typeName(n.a, .escape);
                try m.endSpecial(start);
            },
            .bitint => {
                const start = try m.special(if (n.flags.unsigned) "?$_UBitInt@" else "?$_BitInt@");
                try m.put("$0");
                try m.number(n.b);
                try m.endSpecial(start);
            },
            .float16, .fp16, .bf16 => {
                try m.put("U");
                try m.source(if (k == .fp16) "_Half" else if (k == .bf16) "__bf16" else "_Float16");
                try m.source("__clang");
                try m.put("@");
            },
            else => return m.refuse("this type has no name in object files"),
        }
    }

    /// Types that Visual C++ does not have are written as templates, as Clang does.
    const Special = struct { start: usize, outer: Known };
    fn special(m: *Mangler, name: []const u8) Error!Special {
        try m.put("U");
        const s: Special = .{ .start = m.len, .outer = m.known };
        m.known = .{};
        try m.put(name);
        return s;
    }
    fn endSpecial(m: *Mangler, s: Special) Error!void {
        m.known = s.outer;
        try m.part(s.start);
        try m.source("__clang");
        try m.put("@");
    }
    /// The vectors that <intrin.h> calls by a name.
    fn registerName(m: *Mangler, ty: Type) ?[]const u8 {
        const t = &m.u.types;
        if (m.u.target.arch != .x86_64 and m.u.target.arch != .x86) return null;
        const z = t.scalarSize(ty) orelse return null;
        const e = t.kind(t.node(ty).a);
        if (z.size == 8) return if (e == .llong) "T__m64" else null;
        return switch (e) {
            .float => switch (z.size) {
                16 => "T__m128",
                32 => "T__m256",
                64 => "T__m512",
                else => null,
            },
            .double => switch (z.size) {
                16 => "U__m128d",
                32 => "U__m256d",
                64 => "U__m512d",
                else => null,
            },
            .llong => switch (z.size) {
                16 => "T__m128i",
                32 => "T__m256i",
                64 => "T__m512i",
                else => null,
            },
            else => null,
        };
    }

    // ---- template arguments ----

    fn arguments(m: *Mangler, template: u32, args: types.Args) Error!void {
        const u = m.u;
        const n = u.types.argsOf(args).len;
        for (0..n) |i| {
            const a = u.types.argsOf(args)[i];
            if (i > 0 and a.kind == .pack and u.types.argsOf(args)[i - 1].kind == .pack) try m.put("$$Z");
            const x = u.templateOf(template);
            const q: ?*unit.TemplateParam = if (i < x.nparams) u.template_params.at(x.params + @as(u32, @intCast(i))) else null;
            try m.argument(a, q);
        }
    }

    fn isAuto(m: *const Mangler, param: ?*unit.TemplateParam) bool {
        const q = param orelse return false;
        if (q.kind != .value or q.decl == none) return false;
        const ty = m.u.decl(q.decl).ty;
        if (ty == types.no_type) return false;
        const k = m.u.types.kind(ty);
        return k == .auto or k == .decltype_auto;
    }
    /// The kind of a constant; its type in front where the parameter is `auto`.
    fn kindOf(m: *Mangler, a: types.Arg, param: ?*unit.TemplateParam, code: []const u8) Error!void {
        try m.put("$");
        if (m.isAuto(param)) {
            try m.put("M");
            try m.typeName(a.ty, .drop);
        }
        try m.put(code);
    }

    fn argument(m: *Mangler, a: types.Arg, param: ?*unit.TemplateParam) Error!void {
        const u = m.u;
        const t = &u.types;
        switch (a.kind) {
            .type => try m.typeName(a.ty, .escape),
            .value => {
                if (t.kind(a.ty) == .member_ptr) {
                    const how = ms_layout.inheritance(u, t.memberClass(a.ty));
                    if (t.kind(t.node(a.ty).a) == .func) {
                        if (how == .single) return m.kindOf(a, param, "0A@");
                        try m.kindOf(a, param, memberCode(how));
                        try m.number(0);
                        if (how == .unspecified) try m.number(0);
                        if (how != .multiple) try m.number(if (how == .unspecified) -1 else 0);
                        return;
                    }
                    try m.kindOf(a, param, dataCode(how));
                    try m.number(ms_layout.nullPlace(u, a.ty));
                    if (how == .unspecified) try m.number(0);
                    if (how == .virtual or how == .unspecified) try m.number(-1);
                    return;
                }
                if (t.isFloat(a.ty)) {
                    try m.kindOf(a, param, switch (t.kind(a.ty)) {
                        .float => "A",
                        .double, .ldouble => "B",
                        else => return m.refuse("a template argument of this type is not supported with the names of Visual C++"),
                    });
                    return m.number(a.lo);
                }
                try m.kindOf(a, param, "0");
                try m.number(m.valueOf(a.ty, a.lo, a.hi));
            },
            .address => {
                if (t.kind(a.ty) == .record) {
                    try m.put("$");
                    return m.objectValue(a.x);
                }
                if (a.lo != 0) return m.refuse("a template argument that points into an object is not supported");
                const x = u.decl(a.x);
                const class = u.memberOf(a.x);
                if (x.kind == .field) {
                    const how = ms_layout.inheritance(u, u.decl(class.?).ty);
                    try m.kindOf(a, param, dataCode(how));
                    // The place counts from the part that has the pointer to the vbtable.
                    try m.number(@as(i64, @intCast(u.fieldOf(a.x).offset)) - if (how == .virtual) try holderOf(u, class.?) else 0);
                    if (how == .unspecified) try m.number(0);
                    if (how == .virtual or how == .unspecified) try m.number(0);
                    return;
                }
                if (x.kind == .function and class != null and !x.flags.static) {
                    const how = ms_layout.inheritance(u, u.decl(class.?).ty);
                    try m.kindOf(a, param, memberCode(how));
                    try m.put("?");
                    if (u.funcOf(a.x).virtual) {
                        const s = try virtualSlot(u, a.x, m.loc);
                        try m.virtualCallPart(class.?, s, t.conventionOf(x.ty, true));
                    } else try m.encodingOf(a.x, .plain);
                    if (how != .single) try m.number(0);
                    if (how == .unspecified) try m.number(0);
                    if (how == .virtual or how == .unspecified) try m.number(0);
                    return;
                }
                try m.kindOf(a, param, if (t.isRef(a.ty)) "E" else "1");
                try m.encoding(a.x, .plain);
            },
            .template => {
                const x = u.decl(a.x);
                if (x.kind != .template) return m.refuse("this template argument has no name in object files");
                switch (u.templateOf(a.x).kind) {
                    .class => {
                        try m.put(switch (u.templateKey(a.x)) {
                            .@"union" => "T",
                            .@"struct" => "U",
                            .class => "V",
                        });
                    },
                    else => try m.put("$$Y"),
                }
                try m.source(u.text(x.name));
                try m.qualifiers(a.x);
            },
            .pack => {
                const n = t.argsOf(a.x).len;
                if (n == 0) return m.put(if (param != null and param.?.kind == .value) "$S" else "$$V");
                for (0..n) |i| try m.argument(t.argsOf(a.x)[i], param);
            },
            .expr => return m.refuse("a template argument that depends on a parameter has no name in object files"),
        }
    }

    fn valueOf(m: *Mangler, t: Type, lo: u64, hi: u64) i128 {
        const u = m.u;
        const x: i128 = @bitCast(lo | (@as(u128, hi) << 64));
        const v = if (u.types.kind(t) == .enum_) Type.of(u.decl(u.types.node(t).b).a) else t;
        const bits = u.types.intBits(v);
        if (bits == 0 or bits >= 128) return x;
        const n: u7 = @intCast(128 - bits);
        return if (u.types.isSigned(v)) (x << n) >> n else @bitCast((@as(u128, @bitCast(x)) << n) >> n);
    }

    // ---- objects as template arguments ----

    fn objectValue(m: *Mangler, d: u32) Error!void {
        const u = m.u;
        const o = u.objects.at(u.decl(d).x).*;
        try m.piece(u.constants.items[o.first..][0..o.n], u.decl(d).ty.bare(), 0, false);
    }

    /// The part of type `ty` that begins `at` bits from the start. `typed`: scalars tell their type.
    fn piece(m: *Mangler, cells: []const constant_.Cell, ty: Type, at: u64, typed: bool) Error!void {
        const u = m.u;
        const t = &u.types;
        switch (t.kind(ty)) {
            .array => {
                const of = t.node(ty).a;
                const bits = (try layout.sizeOf(u, of, m.loc)).size * 8;
                try m.put("3");
                try m.typeName(of, .escape);
                for (0..@intCast(t.arrayLen(ty))) |i| try m.piece(cells, of, at + i * bits, false);
                return m.put("@");
            },
            .record => {
                const class = t.node(ty).b;
                const c = u.classOf(class).*;
                try m.put(if (c.key == .@"union") "7" else "2");
                try m.typeName(ty.bare(), .drop);
                if (c.key != .@"union") for (0..c.nbases) |i| {
                    const b = u.basesOf(class)[i];
                    try m.piece(cells, b.ty, at + b.offset * 8, false);
                };
                for (0..c.nfields) |i| {
                    const d = u.fieldsOf(class)[i];
                    const f = u.fieldOf(d).*;
                    const name = u.decl(d).name;
                    // Bit-fields without a name are no members.
                    if (f.is_bits and name == none) continue;
                    const start = at + f.offset * 8 + f.bit;
                    const own = u.decl(d).ty;
                    if (c.key == .@"union") {
                        // The member that has a value.
                        const has = for (cells) |x| {
                            if (x.set and x.at == start and (t.kind(own) == .record or t.kind(own) == .array or x.ty.sameBare(own))) break true;
                        } else false;
                        if (!has) continue;
                        if (name == none) return m.refuse("an object with an unnamed union as a template argument is not supported yet");
                        try m.source(u.text(name));
                        try m.piece(cells, own, start, true);
                        break;
                    }
                    try m.piece(cells, own, start, true);
                }
                return m.put("@");
            },
            else => {
                const v: constant_.Value = for (cells) |c| {
                    if (c.set and c.at == at and c.ty.sameBare(ty)) break c.value;
                } else .nothing;
                if (typed) try m.typeName(ty.bare(), .escape);
                switch (v) {
                    .nothing => return m.put("0A@"),
                    .int => |x| {
                        const bits: u128 = @bitCast(x);
                        try m.put("0");
                        return m.number(m.valueOf(ty, @truncate(bits), @truncate(bits >> 64)));
                    },
                    .real => |r| switch (t.kind(ty)) {
                        .float => {
                            try m.put("A");
                            return m.number(@as(u32, @bitCast(@as(f32, @floatCast(r)))));
                        },
                        .double, .ldouble => {
                            try m.put("B");
                            return m.number(@as(u64, @bitCast(@as(f64, @floatCast(r)))));
                        },
                        else => return m.refuse("a template argument of this type is not supported with the names of Visual C++"),
                    },
                    .address => |a| {
                        if (a.isNull()) return m.put("0A@");
                        if (a.base != .decl or a.offset != 0 or site_.isNameless(m.u, a.x)) return m.refuse("an object with this address in it cannot be a template argument");
                        try m.put(if (t.isRef(ty)) "E" else "1");
                        return m.encoding(a.x, .plain);
                    },
                }
            },
        }
    }
};

fn dataCode(how: Inheritance) []const u8 {
    return switch (how) {
        .single, .multiple => "0",
        .virtual => "F",
        .unspecified => "G",
    };
}
fn memberCode(how: Inheritance) []const u8 {
    return switch (how) {
        .single => "1",
        .multiple => "H",
        .virtual => "I",
        .unspecified => "J",
    };
}

// What only the layout knows.
const ms_layout = @import("ms_layout.sig");
const ms_vtable = @import("ms_vtable.sig");
fn holderOf(u: *Unit, class: u32) Error!i64 {
    try layout.layOut(u, class);
    return ms_layout.vbptrHolder(u, class);
}
/// Bytes from the start of the vftable that has it first.
fn virtualSlot(u: *Unit, f: u32, loc: u32) Error!u64 {
    const at = try ms_vtable.placeOf(u, f, loc);
    return @as(u64, at.index) * u.target.word();
}

fn operatorName(k: lex.Kind, array: bool) ?[]const u8 {
    return switch (k) {
        .kw_new => if (array) "?_U" else "?2",
        .kw_delete => if (array) "?_V" else "?3",
        .kw_co_await => "?__L",
        .equal => "?4",
        .greater_greater => "?5",
        .less_less => "?6",
        .bang => "?7",
        .equal_equal => "?8",
        .bang_equal => "?9",
        .l_square => "?A",
        .arrow => "?C",
        .star => "?D",
        .plus_plus => "?E",
        .minus_minus => "?F",
        .minus => "?G",
        .plus => "?H",
        .amp => "?I",
        .arrow_star => "?J",
        .slash => "?K",
        .percent => "?L",
        .less => "?M",
        .less_equal => "?N",
        .greater => "?O",
        .greater_equal => "?P",
        .comma => "?Q",
        .l_paren => "?R",
        .tilde => "?S",
        .caret => "?T",
        .pipe => "?U",
        .amp_amp => "?V",
        .pipe_pipe => "?W",
        .star_equal => "?X",
        .plus_equal => "?Y",
        .minus_equal => "?Z",
        .slash_equal => "?_0",
        .percent_equal => "?_1",
        .greater_greater_equal => "?_2",
        .less_less_equal => "?_3",
        .amp_equal => "?_4",
        .pipe_equal => "?_5",
        .caret_equal => "?_6",
        .spaceship => "?__M",
        else => null,
    };
}
