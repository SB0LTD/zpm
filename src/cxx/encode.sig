//! @zpm/cxx: types as the text that `@encode` gives, and the signatures of methods and blocks.
//! The rules are those of the NeXT runtime, with their old habits: `r` for const stands only in
//! front, a struct behind a pointer shows its members only once, and `BOOL *` is told from `char *`
//! where BOOL is a signed char.

const std = @import("std");
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const parser = @import("parser.sig");
const layout = @import("layout.sig");
const blocks = @import("blocks.sig");
const objc = @import("objc.sig");

const none = base.none;
const Error = base.Error;
const Type = types.Type;

const How = packed struct {
    /// What a pointer points to shows its members; a class shows its members.
    pointed: bool = false,
    members: bool = false,
    /// Nothing is around it.
    outer: bool = false,
    /// The names of classes and protocols; the signatures of blocks.
    names: bool = false,
    blocks: bool = false,
    /// Of a member of a class.
    member: bool = false,
};
const whole: How = .{ .pointed = true, .members = true, .outer = true };

pub const Encoder = struct {
    p: *parser.Parser,
    buf: []u8,
    len: usize = 0,

    pub fn init(p: *parser.Parser, buf: []u8) Encoder {
        return .{ .p = p, .buf = buf };
    }
    pub fn text(e: *const Encoder) []const u8 {
        return e.buf[0..e.len];
    }
    pub fn put(e: *Encoder, s: []const u8) Error!void {
        if (s.len > e.buf.len - e.len) return error.NoSpace;
        @memcpy(e.buf[e.len..][0..s.len], s);
        e.len += s.len;
    }
    fn number(e: *Encoder, x: u64) Error!void {
        var b: [24]u8 = undefined;
        return e.put(std.fmt.bufPrint(&b, "{d}", .{x}) catch unreachable);
    }

    /// `@encode(ty)`
    pub fn ofType(e: *Encoder, ty: Type, loc: u32) Error!void {
        return e.any(ty, whole, loc);
    }
    /// Of a property or an instance variable: classes have their names.
    pub fn named(e: *Encoder, ty: Type, loc: u32) Error!void {
        var h = whole;
        h.names = true;
        return e.any(ty, h, loc);
    }

    /// What an argument of this type adds to the number of bytes in a signature.
    fn sizeOf(e: *const Encoder, ty: Type, loc: u32) Error!u64 {
        const t = &e.p.u.types;
        if (t.kind(ty) == .void) return 0;
        if (t.isRef(ty)) return e.p.u.target.word();
        const z = (try layout.sizeOf(e.p.u, ty, loc)).size;
        return if (t.isInteger(ty) or t.kind(ty) == .enum_) @max(z, 4) else z;
    }

    /// The signature of a method: result, all bytes, the object and the selector, then the arguments,
    /// each with its place. `qualifiers`: masks of `in`, `out` ..., the result's first.
    pub fn method(e: *Encoder, result: Type, params: []const u32, qualifiers: []const u32, extended: bool, loc: u32) Error!void {
        const w = e.p.u.target.word();
        var total: u64 = 2 * w;
        for (params) |r| total += try e.sizeOf(.of(r), loc);
        try e.passed(result, if (qualifiers.len != 0) qualifiers[0] else 0, extended, loc);
        try e.number(total);
        try e.put("@0:");
        try e.number(w);
        var at: u64 = 2 * w;
        for (params, 0..) |r, i| {
            try e.passed(.of(r), if (qualifiers.len != 0) qualifiers[i + 1] else 0, extended, loc);
            try e.number(at);
            at += try e.sizeOf(.of(r), loc);
        }
    }
    fn passed(e: *Encoder, ty: Type, mask: u32, extended: bool, loc: u32) Error!void {
        for (objc.qualifier_letters, 0..) |c, i| if (((mask >> @intCast(i)) & 1) != 0) try e.put(&.{c});
        var h = whole;
        h.names = extended;
        h.blocks = extended;
        return e.any(ty, h, loc);
    }

    /// The signature of a block whose function has type `fty`. On macOS it names classes.
    pub fn block(e: *Encoder, fty: Type, loc: u32) Error!void {
        const u = e.p.u;
        const extended = u.target.os == .macos;
        const w = u.target.word();
        const params = u.types.params_of(fty);
        var total: u64 = w;
        for (params) |t| total += try e.sizeOf(t, loc);
        try e.passed(u.types.node(fty).a, 0, extended, loc);
        try e.number(total);
        try e.put("@?0");
        var at: u64 = w;
        for (params) |t| {
            try e.passed(t, 0, extended, loc);
            try e.number(at);
            at += try e.sizeOf(t, loc);
        }
    }

    fn object(e: *Encoder, x: *const objc.Interface, h: How) Error!void {
        const u = e.p.u;
        const protocols = u.list(x.protocols);
        switch (x.what) {
            .meta => return e.put("#"),
            .selector => return e.put(":"),
            .param => return e.pointer(x.bound, h, 0),
            .instance => return e.put("@"),
            .id, .class => {},
        }
        try e.put("@");
        if (!h.names or (x.what == .id and protocols.len == 0)) return;
        try e.put("\"");
        if (x.what == .class) try e.put(objc.runtimeName(u, x));
        for (protocols) |k| {
            const y = u.objc.protocols.at(k);
            try e.put("<");
            try e.put(u.text(if (y.runtime_name != none) y.runtime_name else y.name));
            try e.put(">");
        }
        return e.put("\"");
    }

    fn pointer(e: *Encoder, ty: Type, h: How, loc: u32) Error!void {
        const u = e.p.u;
        const t = &u.types;
        const to = t.node(ty).a;
        if (blocks.functionOf(u, ty)) |f| {
            try e.put("@?");
            if (!h.blocks) return;
            var inner = h;
            inner.outer = true;
            try e.put("<");
            try e.any(t.node(f).a, inner, loc);
            try e.put("@?");
            for (t.params_of(f)) |a| try e.any(a, inner, loc);
            return e.put(">");
        }
        if (objc.info(u, to)) |x| return e.object(x, h);
        if (h.outer) {
            var last = to;
            while (t.kind(last) == .pointer) last = t.node(last).a;
            if (last.is_const) {
                // `in const char *`
                if (e.len != 0 and e.buf[e.len - 1] == 'n') {
                    e.buf[e.len - 1] = 'r';
                    try e.put("n");
                } else try e.put("r");
            }
        }
        switch (t.kind(to)) {
            .char, .uchar => return e.put("*"),
            .record => {
                const y = u.decl(u.classType(to).?);
                const name = if (y.name == none) "" else u.text(y.name);
                if (std.mem.eql(u8, name, "objc_class")) return e.put("#");
                if (std.mem.eql(u8, name, "objc_object")) return e.put("@");
                // An instance of a class template is too long to be of use.
                if (y.args != none) return e.put("^v");
            },
            else => {},
        }
        try e.put("^");
        return e.any(to, .{ .members = h.pointed }, loc);
    }

    fn any(e: *Encoder, ty: Type, h: How, loc: u32) Error!void {
        const u = e.p.u;
        const t = &u.types;
        const n = t.node(ty).*;
        switch (t.kind(ty)) {
            .void => return e.put("v"),
            .bool => return e.put("B"),
            .char, .schar => return e.put("c"),
            .uchar, .char8 => return e.put("C"),
            .short => return e.put("s"),
            .ushort, .char16 => return e.put("S"),
            .int => return e.put("i"),
            .uint, .char32 => return e.put("I"),
            .wchar => return e.put(if (u.target.wcharSize() == 2) "S" else if (u.target.wcharSigned()) "i" else "I"),
            .long => return e.put(if (u.target.longSize() == 4) "l" else "q"),
            .ulong => return e.put(if (u.target.longSize() == 4) "L" else "Q"),
            .llong => return e.put("q"),
            .ullong => return e.put("Q"),
            .int128 => return e.put("t"),
            .uint128 => return e.put("T"),
            .float => return e.put("f"),
            .double => return e.put("d"),
            .ldouble => return e.put("D"),
            .float16, .float128 => return e.put(" "),
            .nullptr => return e.put("*"),
            .complex => {
                try e.put("j");
                return e.any(n.a, .{}, loc);
            },
            .atomic => {
                try e.put("A");
                return e.any(n.a, .{}, loc);
            },
            // An enumeration without a type of its own is an int, whatever its values are.
            .enum_ => return if (u.decl(n.b).flags.static) e.any(.of(u.decl(n.b).a), .{}, loc) else e.put("i"),
            .pointer, .lref, .rref => return e.pointer(ty, h, loc),
            .func => return e.put("?"),
            .array => {
                const inner: How = .{ .members = h.members };
                if (n.flags.unknown and !h.member) {
                    try e.put("^");
                    return e.any(n.a, inner, loc);
                }
                try e.put("[");
                try e.number(if (n.flags.unknown) 0 else t.arrayLen(ty));
                try e.any(n.a, inner, loc);
                return e.put("]");
            },
            .record => return e.class(n.b, h, loc),
            // There is no letter for vectors and pointers to members.
            .vector, .member_ptr => return,
            else => return e.p.failAt(loc, "this type has no encoding", none),
        }
    }

    fn class(e: *Encoder, d: u32, h: How, loc: u32) Error!void {
        const u = e.p.u;
        const x = u.decl(d).*;
        const c = u.classOf(d).*;
        if (c.objc != none) return if (objc.infoOf(u, d).?.what == .class) e.interface(d, h, loc) else e.put("{?}");
        const brackets = if (c.key == .@"union") "()" else "{}";
        try e.put(brackets[0..1]);
        // A name that only a typedef gives does not count.
        if (x.name == none or x.flags.names_unnamed) try e.put("?") else {
            try e.put(u.text(x.name));
            if (x.args != none) return e.p.failAt(loc, "@encode of an instance of a class template is not supported yet", none);
        }
        if (h.members) {
            try e.put("=");
            if (c.complete) try e.members(d, loc);
        }
        return e.put(brackets[1..2]);
    }
    fn members(e: *Encoder, d: u32, loc: u32) Error!void {
        const u = e.p.u;
        try layout.layOut(u, d);
        const c = u.classOf(d).*;
        if (c.nvbases != 0) return e.p.failAt(loc, "@encode of a class with virtual bases is not supported yet", none);
        if (c.own_vptr) try e.put("^^?");
        for (0..c.nbases) |k| {
            const b = u.basesOf(d)[k].class;
            if (!u.classOf(b).empty) try e.members(b, loc);
        }
        for (0..c.nfields) |k| {
            const f = u.fieldsOf(d)[k];
            const y = u.fieldOf(f).*;
            if (y.is_bits) {
                try e.bitField(u.decl(f).ty, &y, loc);
            } else try e.any(u.decl(f).ty, .{ .members = true, .member = true }, loc);
        }
    }
    /// The GNU runtimes also want to know where it is.
    pub fn bitField(e: *Encoder, ty: Type, f: *const unit.Field, loc: u32) Error!void {
        try e.put("b");
        if (e.p.u.target.os != .macos) {
            try e.number(8 * f.offset + f.bit);
            try e.any(ty, .{}, loc);
        }
        return e.number(f.bits);
    }
    /// An object as such: all instance variables, those of the classes above first.
    fn interface(e: *Encoder, d: u32, h: How, loc: u32) Error!void {
        const u = e.p.u;
        try e.put("{");
        try e.put(objc.runtimeName(u, objc.infoOf(u, d).?));
        if (h.members) {
            try e.put("=");
            try e.ivars(d, loc);
        }
        return e.put("}");
    }
    fn ivars(e: *Encoder, d: u32, loc: u32) Error!void {
        const u = e.p.u;
        const x = objc.infoOf(u, d).?;
        if (x.super != none) try e.ivars(x.super, loc);
        for (0..u.classOf(d).nfields) |k| {
            const f = u.fieldsOf(d)[k];
            const y = u.fieldOf(f).*;
            if (y.is_bits) try e.bitField(u.decl(f).ty, &y, loc) else try e.any(u.decl(f).ty, .{ .members = true, .member = true }, loc);
        }
    }
};
