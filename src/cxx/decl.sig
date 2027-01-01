//! @zpm/cxx: declarations: specifiers, declarators, functions, variables, namespaces, using,
//! enumerations. Classes are in class.sig, templates in template.sig.

const std = @import("std");
const base = @import("base.sig");
const lex = @import("lex.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const kept = @import("kept.sig");
const features = @import("features.sig");
const layout = @import("layout.sig");
const blocks = @import("blocks.sig");
const parser = @import("parser.sig");
const mangle = @import("mangle.sig");
const exprs = @import("expr.sig");
const inline_asm = @import("inline_asm.sig");
const stmts = @import("stmt.sig");
const classes = @import("class.sig");
const template = @import("template.sig");
const traits = @import("traits.sig");
const check = @import("check.sig");
const constant = @import("constant.sig");
const arg_pack = @import("arg_pack.sig");
const variadic = @import("variadic.sig");
const old_c = @import("old_c.sig");
const gnu = @import("gnu.sig");
const guides = @import("guides.sig");
const ms_attr = @import("ms_attr.sig");
const attr_more = @import("attr_more.sig");
const ms_syntax = @import("ms_syntax.sig");
const ms_layout = @import("ms_layout.sig");
const bindings = @import("bindings.sig");
const access_ = @import("access.sig");
const written = @import("written.sig");
const x86_vectors = @import("x86_vectors.sig");
const sve = @import("sve.sig");
const ubsan = @import("opt").ubsan;
const objc = @import("objc.sig");
const pragmas = @import("pragmas.sig");
const modules = @import("modules.sig");
const pp_modules = @import("pp_modules.sig");
const vla = @import("vla.sig");
const registers = @import("registers.sig");
const objc_decl = @import("objc_decl.sig");

const none = base.none;
const Error = base.Error;
const Sym = base.Sym;
const Kind = lex.Kind;
const Parser = parser.Parser;
const Name = parser.Name;
const Type = types.Type;
const Range = unit.Range;

pub const Attributes = struct {
    noreturn: bool = false,
    /// `__ptr32`, `__ptr64`, `__uptr` of Visual C++.
    pointer_size: u8 = 0,
    uptr: bool = false,
    weak: bool = false,
    used: bool = false,
    deprecated: bool = false,
    always_inline: bool = false,
    no_inline: bool = false,
    gnu_inline: bool = false,
    no_unique_address: bool = false,
    /// Of a using-declaration: there may be nothing of that name.
    if_exists: bool = false,
    is_packed: bool = false,
    transparent: bool = false,
    /// `static T f() __attribute__((weakref("g")))`: another name of `g`, which may be missing.
    weakref: bool = false,
    excluded: bool = false,
    /// C: there may be several of this name, as in C++.
    overloadable: bool = false,
    /// Of `enable_if`: what is between its brackets.
    conditions: [6]Range = @splat(.{}),
    conditions_n: u8 = 0,
    marks: Marks = .{},
    objc: objc.Marks = .{},
    /// alignas and aligned: the strictest, or 0.
    alignment: u32 = 0,
    abi_tag: Sym = none,
    asm_name: Sym = none,
    /// The text of `target("...")`, on an x86.
    target: Sym = none,
    /// Of `vector_size` the bytes, of `ext_vector_type` and those of NEON the elements, of SVE the bits, or the tree that says how many
    /// there are. `vectorType` carries it out where `takes_vector` is set.
    vector: enum { none, bytes, elements, dependent, dependent_bytes, neon, polynomial, scalable } = .none,
    vector_n: u32 = 0,
    /// Of `mode`: the name of the machine's type.
    mode: Sym = none,
    takes_vector: bool = false,
    /// `__stdcall` and the like.
    convention: types.Convention = .usual,
    /// Of `__declspec`: a variable of each thread, a definition that several files may have, a class
    /// nobody makes objects of, one whose empty bases all take no room.
    thread: bool = false,
    selectany: bool = false,
    novtable: bool = false,
    empty_bases: bool = false,
    visibility: unit.Visibility = .none,
    linkage: unit.Linkage = .{},
    /// Something in `linkage` was given.
    links: bool = false,

    /// Adds those of `b`, which stand further behind.
    pub fn join(a: *Attributes, b: *const Attributes) void {
        inline for (.{ "noreturn", "weak", "used", "deprecated", "always_inline", "no_inline", "gnu_inline", "no_unique_address", "is_packed", "transparent", "weakref", "excluded", "overloadable", "thread", "selectany", "novtable", "empty_bases" }) |f| {
            @field(a, f) = @field(a, f) or @field(b, f);
        }
        for (b.conditions[0..b.conditions_n]) |c| if (a.conditions_n < a.conditions.len) {
            a.conditions[a.conditions_n] = c;
            a.conditions_n += 1;
        };
        a.marks.join(b.marks);
        a.objc.join(&b.objc);
        a.alignment = @max(a.alignment, b.alignment);
        if (b.abi_tag != none) a.abi_tag = b.abi_tag;
        if (b.asm_name != none) a.asm_name = b.asm_name;
        if (b.target != none) a.target = b.target;
        if (b.visibility != .none) a.visibility = b.visibility;
        if (b.convention != .usual) a.convention = b.convention;
        if (!b.links) return;
        a.links = true;
        const x = &a.linkage;
        const y = &b.linkage;
        if (y.alias != none) x.alias = y.alias;
        if (y.section != none) x.section = y.section;
        if (y.tls_model) |k| x.tls_model = k;
        x.constructor = y.constructor orelse x.constructor;
        x.destructor = y.destructor orelse x.destructor;
        x.init_priority = @min(x.init_priority, y.init_priority);
        x.dllexport = x.dllexport or y.dllexport;
        x.no_ubsan |= y.no_ubsan;
        x.nonnull |= y.nonnull;
        if (y.nonnull_loc != 0) x.nonnull_loc = y.nonnull_loc;
        inline for (.{ "no_tsan", "no_coverage", "returns_nonnull", "returns_twice", "exact_math", "in_register", "naked", "force_align", "weak_import", "internal" }) |f| @field(x, f) = @field(x, f) or @field(y, f);
        if (y.cleanup != none) x.cleanup = y.cleanup;
        x.ifunc = x.ifunc or y.ifunc;
        if (y.interrupt != .no) {
            x.interrupt = y.interrupt;
            x.interrupt_kind = y.interrupt_kind;
        }
        x.versions.join(y.versions);
        x.common = y.common orelse x.common;
        x.unprotected = x.unprotected or y.unprotected;
        x.dllimport = x.dllimport or y.dllimport;
        if (y.uuid != none) x.uuid = y.uuid;
        inline for (.{ "import_module", "import_name", "export_name" }) |f| {
            if (@field(y, f) != none) @field(x, f) = @field(y, f);
        }
    }
};

/// What attributes say about a variable that no type can: they may stand among its pointers.
pub const Marks = struct {
    /// `__block`
    byref: bool = false,

    fn join(a: *Marks, b: Marks) void {
        a.byref = a.byref or b.byref;
    }
};

pub const Spec = struct {
    loc: u32 = 0,
    ty: Type = types.no_type,
    flags: unit.DeclFlags = .{},
    typedef: bool = false,
    virtual: bool = false,
    explicit: bool = false,
    /// Of `explicit(...)`: read when the arguments are known.
    explicit_condition: Range = .{},
    /// No type because a constructor, destructor, conversion or deduction guide follows.
    no_type: bool = false,
    /// A class or enumeration was defined or declared here.
    tag: u32 = none,
    /// In front of `auto`.
    concept: Range = .{},
    /// `register`: with `asm` behind it a variable of a function is in that register.
    register: bool = false,
    /// The typedef that was named has an alignment of its own, or 0.
    aligned_type: u32 = 0,
    /// kept.sig: the shape of `ty`, or none.
    written: u32 = none,
    attributes: Attributes = .{ .takes_vector = true },

    /// The alignment that a variable or member of type `ty` has from the typedef: not one that is a
    /// pointer to it.
    pub fn alignmentOf(s: *const Spec, p: *const Parser, ty: Type) u32 {
        return if (s.aligned_type != 0 and p.u.types.cvOf(ty).sameBare(p.u.types.cvOf(s.ty))) s.aligned_type else 0;
    }
};

/// The alignment of the typedef `d`, or 0.
fn alignedAlias(p: *const Parser, d: u32) u32 {
    if (d == none) return 0;
    const x = p.u.decl(p.u.target_of(d));
    return if (x.kind == .alias) x.alignment else 0;
}

pub const FuncPart = struct {
    /// Declarations of the parameters: a list in `extra`.
    params: u32,
    scope: u32,
    noexcept_tokens: Range = .{},
    requires_tokens: Range = .{},
    explicit_this: bool = false,
    /// `f(a, b)` of old C: the types of the parameters follow.
    names_only: bool = false,
};

pub const Declarator = struct {
    name: Name = .{},
    ty: Type,
    loc: u32 = 0,
    /// The parameter list next to the name: the declarator is a function's.
    func: ?FuncPart = null,
    /// Behind the parameters.
    attributes: Attributes = .{},
    /// Of a lambda's call operator: the parameters can be missing, and other words follow them.
    closure: ?Closure = null,
    marks: Marks = .{},
    /// kept.sig: the shape of `ty`, or none.
    written: u32 = none,

    pub const Closure = struct { is_static: bool = false, is_consteval: bool = false };
};

pub const Mode = enum { named, abstract, either };

// ---- attributes ----

/// At `[[`, which begins attributes, and not a message to the result of a message.
pub fn atBrackets(p: *Parser) bool {
    if (!p.at(.l_square) or p.peek(1) != .l_square) return false;
    if (!p.u.options.objc) return true;
    const m = p.mark();
    defer p.back(m);
    p.u.log.quiet += 1;
    defer p.u.log.quiet -= 1;
    p.next();
    p.skipBalanced() catch return true;
    return p.at(.r_square);
}

pub fn attributes(p: *Parser, a: *Attributes) Error!void {
    const shape = p.written;
    defer p.written = shape;
    while (true) switch (p.kind()) {
        .l_square => {
            if (!atBrackets(p)) return;
            p.next();
            p.next();
            var scope: Sym = none;
            if (p.at(.kw_using)) {
                p.next();
                scope = p.token().sym;
                p.next();
                try p.expect(.colon);
            }
            while (!p.at(.r_square)) {
                if (p.eat(.comma)) continue;
                try attribute(p, a, scope);
                _ = p.eat(.ellipsis);
            }
            p.next();
            try p.expect(.r_square);
        },
        .kw___attribute__ => {
            p.next();
            try p.expect(.l_paren);
            try p.expect(.l_paren);
            while (!p.at(.r_paren)) {
                if (p.eat(.comma)) continue;
                try attribute(p, a, try p.u.symbols.intern("gnu"));
            }
            p.next();
            try p.expect(.r_paren);
        },
        .kw___declspec => {
            p.next();
            try p.expect(.l_paren);
            while (!p.at(.r_paren)) {
                if (p.at(.eof)) return p.fail("')' is expected here");
                if (p.eat(.comma)) continue;
                if (try ms_attr.declspec(p, a)) continue;
                try attribute(p, a, try p.u.symbols.intern("gnu"));
            }
            p.next();
        },
        .kw_alignas => {
            p.next();
            try p.expect(.l_paren);
            if (try tryTypeId(p, .paren)) |t| {
                if (p.u.types.isDependent(t)) {
                    try p.expect(.r_paren);
                    continue;
                }
                if (p.u.classType(p.u.types.cvOf(t))) |c| try template.complete(p, c, p.loc());
                a.alignment = @max(a.alignment, (try layout.sizeOf(p.u, t, p.loc())).alignment);
            } else try alignment(p, a);
            try p.expect(.r_paren);
        },
        else => return,
    };
}

pub fn alignment(p: *Parser, a: *Attributes) Error!void {
    const where = p.loc();
    const e = try exprs.constantExpression(p);
    if (p.isDependentTree(e)) return;
    const n = try constant.unsigned(p, e);
    if (n != 0 and (!std.math.isPowerOfTwo(n) or n > 1 << 28)) return p.failAt(where, "an alignment must be a power of two", none);
    a.alignment = @max(a.alignment, @as(u32, @intCast(n)));
}

fn attribute(p: *Parser, a: *Attributes, outer: Sym) Error!void {
    const u = p.u;
    const where = p.loc();
    if (p.token().sym == none) return p.fail("the name of an attribute is expected here");
    var scope = outer;
    var word = p.token().sym;
    p.next();
    if (p.eat(.colon_colon)) {
        scope = word;
        word = p.token().sym;
        p.next();
    }
    var n = u.text(word);
    if (n.len > 4 and std.mem.startsWith(u8, n, "__") and std.mem.endsWith(u8, n, "__")) n = n[2 .. n.len - 2];
    const eql = std.mem.eql;
    const open = p.at(.l_paren);
    if (try ms_attr.word(p, a, u.text(scope), n)) return;
    // Those that read their arguments.
    if (open and eql(u8, n, "aligned")) {
        p.next();
        try alignment(p, a);
        return p.expect(.r_paren);
    }
    if (open and (eql(u8, n, "vector_size") or eql(u8, n, "ext_vector_type"))) {
        const ext = n[0] == 'e';
        if (!a.takes_vector) return p.failAt(where, "the attribute '{s}' is not supported here", word);
        if (a.vector != .none) return p.failAt(where, "a type is a vector only once", none);
        p.next();
        const e = try exprs.constantExpression(p);
        if (p.isDependentTree(e)) {
            a.vector = if (ext) .dependent else .dependent_bytes;
            a.vector_n = e;
        } else {
            const size = try constant.unsigned(p, e);
            if (size == 0 or size > 1 << 16) return p.failAt(where, "a vector of this size is not possible", none);
            a.vector = if (ext) .elements else .bytes;
            a.vector_n = @intCast(size);
        }
        return p.expect(.r_paren);
    }
    if (open and (eql(u8, n, "neon_vector_type") or eql(u8, n, "neon_polyvector_type"))) {
        if (!a.takes_vector or a.vector != .none) return p.failAt(where, "the attribute '{s}' is not supported here", word);
        p.next();
        a.vector_n = @intCast(@min(try constant.unsigned(p, try exprs.constantExpression(p)), 1 << 16));
        a.vector = if (eql(u8, n, "neon_vector_type")) .neon else .polynomial;
        return p.expect(.r_paren);
    }
    if (open and eql(u8, n, "arm_sve_vector_bits")) {
        if (!a.takes_vector or a.vector != .none) return p.failAt(where, "the attribute '{s}' is not supported here", word);
        p.next();
        a.vector_n = @intCast(@min(try constant.unsigned(p, try exprs.constantExpression(p)), 1 << 16));
        a.vector = .scalable;
        return p.expect(.r_paren);
    }
    if (open and eql(u8, n, "mode")) {
        if (!a.takes_vector) return p.failAt(where, "the attribute '{s}' is not supported here", word);
        p.next();
        if (!p.at(.ident)) return p.fail("the name of a mode is expected here");
        a.mode = p.token().sym;
        p.next();
        return p.expect(.r_paren);
    }
    if (open and eql(u8, n, "target")) {
        a.target = try x86_vectors.readTarget(p);
        return;
    }
    if (open and eql(u8, n, "blocks")) {
        p.next();
        if (!p.at(.ident) or !eql(u8, u.text(p.token().sym), "byref")) return p.fail("this kind of variable for blocks is not known");
        p.next();
        a.marks.byref = true;
        return p.expect(.r_paren);
    }
    if (open and eql(u8, n, "abi_tag")) {
        p.next();
        var buf: [256]u8 = undefined;
        var len: usize = 0;
        while (!p.at(.r_paren)) {
            if (p.eat(.comma)) continue;
            const s = u.text(p.token().sym);
            if (!p.at(.string_lit) or s.len < 2) return p.fail("abi_tag takes strings");
            if (len + s.len > buf.len) return error.NoSpace;
            if (len != 0) {
                buf[len] = ',';
                len += 1;
            }
            @memcpy(buf[len..][0 .. s.len - 2], s[1 .. s.len - 1]);
            len += s.len - 2;
            p.next();
        }
        p.next();
        a.abi_tag = try u.symbols.intern(buf[0..len]);
        return;
    }
    if (u.options.objc and try objc_decl.attribute(p, a, n, open, where)) return;
    if (try linking(p, a, n, open, where)) return;
    if (try sanitizing(p, a, n, open, where)) return;
    if (try attr_more.word(p, a, n, open, where)) return;
    if (open and eql(u8, n, "enable_if")) {
        const start = p.pos + 1;
        try p.skipBalanced();
        if (a.conditions_n == a.conditions.len) return p.failAt(where, "there are too many attributes 'enable_if'", none);
        a.conditions[a.conditions_n] = .{ .start = start, .end = p.pos - 1 };
        a.conditions_n += 1;
        return;
    }
    if (open and eql(u8, n, "address_space")) {
        p.next();
        const space = try constant.integer(p, try exprs.constantExpression(p));
        // Number 0 is where everything else is.
        if (space != 0) return p.failAt(where, "the attribute '{s}' is not supported yet", word);
        return p.expect(.r_paren);
    }
    if (open) try p.skipBalanced();
    const Flag = struct { []const u8, []const u8 };
    inline for ([_]Flag{
        .{ "noreturn", "noreturn" },
        .{ "weak", "weak" },
        .{ "used", "used" },
        .{ "retain", "used" },
        .{ "deprecated", "deprecated" },
        .{ "always_inline", "always_inline" },
        .{ "exclude_from_explicit_instantiation", "excluded" },
        .{ "noinline", "no_inline" },
        .{ "gnu_inline", "gnu_inline" },
        .{ "no_unique_address", "no_unique_address" },
        .{ "packed", "is_packed" },
        .{ "using_if_exists", "if_exists" },
        .{ "transparent_union", "transparent" },
        .{ "overloadable", "overloadable" },
    }) |f| if (eql(u8, n, f[0])) {
        @field(a, f[1]) = true;
        return;
    };
    if (eql(u8, n, "aligned")) {
        a.alignment = @max(a.alignment, 16);
        return;
    }
    // Those that change what the program does, and are not carried out.
    for ([_][]const u8{ "address_space", "enable_if" }) |x| {
        if (eql(u8, n, x)) return p.failAt(where, "the attribute '{s}' needs arguments", word);
    }
    const arch = u.target.arch;
    const refused = if (eql(u8, n, "force_align_arg_pointer")) arch == .x86_64 else if (eql(u8, n, "ms_struct")) !u.target.msBitfields() else eql(u8, n, "gcc_struct") and u.target.msBitfields();
    if (refused) return p.failAt(where, "the attribute '{s}' is not supported yet", word);
    // The others only advise.
}

/// Attributes for the linker, with their arguments. False when `n` is none of them.
fn linking(p: *Parser, a: *Attributes, n: []const u8, open: bool, where: u32) Error!bool {
    const Which = enum { alias, section, tls_model, visibility, type_visibility, constructor, destructor, init_priority, dllexport, no_stack_protector, import_module, import_name, export_name, dllimport, cleanup, weakref, ifunc };
    const x = &a.linkage;
    const which = std.meta.stringToEnum(Which, n) orelse return false;
    switch (which) {
        .cleanup => {
            try p.expect(.l_paren);
            const f = try p.name(.{});
            if (f.decl == none or p.u.decl(p.u.target_of(f.decl)).kind != .function) return p.failAt(where, "cleanup needs the name of one function", none);
            try p.expect(.r_paren);
            x.cleanup = p.u.target_of(f.decl);
        },
        .weakref => {
            if (p.u.target.os == .macos or p.u.target.os == .windows) return p.failAt(where, "'weakref' is not supported for this system", none);
            try p.expect(.l_paren);
            const s = p.u.text(p.token().sym);
            if (!p.at(.string_lit) or s.len < 3 or s[0] != '"') return p.fail("a name in quotes is expected here");
            a.asm_name = try p.u.symbols.intern(s[1 .. s.len - 1]);
            a.weak = true;
            a.weakref = true;
            p.next();
            try p.expect(.r_paren);
            return true;
        },
        .alias, .ifunc, .section, .tls_model, .visibility, .type_visibility, .import_module, .import_name, .export_name => {
            try p.expect(.l_paren);
            const s = p.u.text(p.token().sym);
            if (!p.at(.string_lit) or s.len < 3 or s[0] != '"') return p.fail("a name in quotes is expected here");
            const text = s[1 .. s.len - 1];
            var links = true;
            switch (which) {
                // They say nothing to the others.
                inline .import_module, .import_name, .export_name => |k| {
                    links = p.u.target.arch.isWasm();
                    if (links) @field(x, @tagName(k)) = try p.u.symbols.intern(text);
                },
                .alias => x.alias = try p.u.symbols.intern(text),
                .ifunc => {
                    if (p.u.target.os != .linux or p.u.target.arch.isWasm() or p.u.target.arch.isBpf() or p.u.target.arch == .avr) return p.failAt(where, "'ifunc' is not possible on this system", none);
                    x.alias = try p.u.symbols.intern(text);
                    x.ifunc = true;
                },
                .tls_model => {
                    const eql = std.mem.eql;
                    x.tls_model = if (eql(u8, text, "local-exec")) .local_exec else if (eql(u8, text, "initial-exec")) .initial_exec else if (eql(u8, text, "local-dynamic") or eql(u8, text, "global-dynamic")) .dynamic else return p.fail("this is no model for variables of a thread");
                },
                .section => x.section = try p.u.symbols.intern(text),
                else => {
                    // What only this program sees is hidden everywhere.
                    const how: unit.Visibility = if (std.mem.eql(u8, text, "internal")) .hidden else std.meta.stringToEnum(unit.Visibility, text) orelse .none;
                    if (how == .none) return p.fail("this is no visibility");
                    // That of the type information alone gives way.
                    if (which == .visibility or a.visibility == .none) a.visibility = how;
                    links = false;
                },
            }
            p.next();
            try p.expect(.r_paren);
            a.links = a.links or links;
            return true;
        },
        .constructor, .destructor, .init_priority => {
            var order: u16 = 65535;
            if (open) {
                p.next();
                const v = try constant.unsigned(p, try exprs.constantExpression(p));
                if (v > 65535) return p.failAt(where, "a priority is at most 65535", none);
                order = @intCast(v);
                try p.expect(.r_paren);
            } else if (which == .init_priority) return p.fail("'(' is expected here");
            switch (which) {
                .constructor => x.constructor = order,
                .destructor => x.destructor = order,
                else => x.init_priority = order,
            }
        },
        .dllexport => x.dllexport = true,
        .no_stack_protector => x.unprotected = true,
        .dllimport => x.dllimport = true,
    }
    a.links = true;
    return true;
}

/// Attributes about checks of the program while it runs, and returns_twice. False when `n` is none of them.
fn sanitizing(p: *Parser, a: *Attributes, n: []const u8, open: bool, where: u32) Error!bool {
    const eql = std.mem.eql;
    const x = &a.linkage;
    if (eql(u8, n, "returns_twice")) {
        if (open) return false;
        x.returns_twice = true;
    } else if (eql(u8, n, "naked")) {
        if (open) return false;
        x.naked = true;
        // Whoever calls it knows nothing of what it does.
        a.no_inline = true;
    } else if (eql(u8, n, "force_align_arg_pointer") and p.u.target.arch == .x86) {
        if (open) return false;
        x.force_align = true;
    } else if (eql(u8, n, "no_sanitize_thread")) {
        x.no_tsan = true;
    } else if (eql(u8, n, "no_sanitize_coverage")) {
        x.no_coverage = true;
    } else if (eql(u8, n, "no_sanitize_undefined")) {
        x.no_ubsan |= ubsan.Set.all.bits;
    } else if (open and eql(u8, n, "no_sanitize")) {
        p.next();
        while (!p.at(.r_paren)) {
            if (p.eat(.comma)) continue;
            const s = p.u.text(p.token().sym);
            if (!p.at(.string_lit) or s.len < 2 or s[0] != '"') return p.fail("no_sanitize takes the names of sanitizers in quotes");
            const name = s[1 .. s.len - 1];
            const all = eql(u8, name, "all");
            if (all or eql(u8, name, "thread")) x.no_tsan = true;
            if (all or eql(u8, name, "coverage")) x.no_coverage = true;
            // Of the others there is nothing to switch off.
            switch (ubsan.named(name)) {
                .set => |k| x.no_ubsan |= k.bits,
                .absent, .unknown => {},
            }
            p.next();
        }
        p.next();
    } else if (eql(u8, n, "returns_nonnull") and p.u.options.nonnull) {
        x.returns_nonnull = true;
        x.nonnull_loc = where;
    } else if (eql(u8, n, "nonnull") and p.u.options.nonnull) {
        x.nonnull_loc = where;
        if (open) {
            p.next();
            while (!p.at(.r_paren)) {
                if (p.eat(.comma)) continue;
                const e = try exprs.constantExpression(p);
                if (p.isDependentTree(e)) continue;
                const k = try constant.unsigned(p, e);
                // Those behind are not looked at.
                if (k >= 1 and k <= 32) x.nonnull |= @as(u32, 1) << @intCast(k - 1);
            }
            p.next();
        } else x.nonnull = std.math.maxInt(u32);
    } else return false;
    a.links = true;
    return true;
}

/// Remembers what the attributes say to the linker about `d`.
pub fn setLinkage(p: *Parser, d: u32, a: *const Attributes) Error!void {
    const u = p.u;
    const x = u.decl(d);
    if (a.visibility != .none) x.flags.visibility = a.visibility;
    if (!a.links) return;
    if (a.linkage.internal) x.flags.internal = true;
    if (u.linkageOf(d)) |old| {
        var both: Attributes = .{ .linkage = old.*, .links = true };
        both.join(a);
        if (both.linkage.versions.full) return p.failAt(x.loc, "'{s}' has too many versions", x.name);
        old.* = both.linkage;
        old.decl = d;
        return;
    }
    var y = a.linkage;
    y.decl = d;
    _ = try u.linkages.add(y);
    x.flags.linkage = true;
}

/// The attributes in front of the `=` of an alias.
pub fn aliasAttributes(p: *Parser) Error!Attributes {
    var a: Attributes = .{ .takes_vector = true };
    try attributes(p, &a);
    return a;
}

/// `ty` in the size that `mode` asks for: `__attribute__((mode(DI)))`.
fn modeType(p: *Parser, mode: Sym, ty: Type, where: u32) Error!Type {
    const t = &p.u.types;
    var n = p.u.text(mode);
    if (n.len > 4 and std.mem.startsWith(u8, n, "__") and std.mem.endsWith(u8, n, "__")) n = n[2 .. n.len - 2];
    // V4SF: so many of the mode behind the number.
    var count: u32 = 0;
    if (n.len > 3 and n[0] == 'V' and std.ascii.isDigit(n[1])) {
        const end = std.mem.indexOfNonePos(u8, n, 1, "0123456789") orelse n.len;
        count = std.fmt.parseInt(u16, n[1..end], 10) catch 0;
        n = n[end..];
        if (count == 0 or !std.math.isPowerOfTwo(count) or n.len != 2) n = "";
    }
    // In front of `mode(SC)` and the like is `_Complex float`, or any other complex type.
    const complex = n.len == 2 and n[1] == 'C' and count == 0;
    const Machine = enum { QI, byte, HI, SI, DI, word, pointer, unwind_word, TI, BF, HF, SF, DF, XF, TF, KF, IF, HC, SC, DC, XC, TC, KC, IC };
    const m = std.meta.stringToEnum(Machine, n) orelse return p.failAt(where, "the mode '{s}' is not supported", mode);
    if (count != 0) switch (m) {
        .QI, .HI, .SI, .DI, .TI, .BF, .HF, .SF, .DF => {},
        else => return p.failAt(where, "the mode '{s}' is not supported", mode),
    };
    const real = @backingInt(m) >= @backingInt(Machine.BF) and !complex;
    if (t.isDependent(ty)) return p.failAt(where, "the mode '{s}' does not fit this type", mode);
    // The elements of a vector may be asked for with any number.
    const good = if (complex) t.kind(ty) == .complex and t.isFloat(t.node(ty).a) else if (count != 0) t.isInteger(ty) or t.isFloat(ty) else if (real) t.isFloat(ty) else t.isInteger(ty);
    if (!good) return p.failAt(where, "the mode '{s}' does not fit this type", mode);
    const bits = p.u.target.longDoubleBits();
    if ((m == .XF or m == .XC) and bits != 80) return p.failAt(where, "there are no numbers of the mode '{s}' on this processor", mode);
    if (m == .TI and !p.u.target.hasInt128()) return p.failAt(where, "the mode '{s}' is not supported on this processor", mode);
    const long = p.u.target.longSize() == 8;
    const k: types.Kind = switch (m) {
        .QI, .byte => .schar,
        .HI => .short,
        .SI => .int,
        .DI => if (long) .long else .llong,
        // As wide as a pointer.
        .word, .pointer, .unwind_word => if (p.u.target.word() < 8) .int else if (long) .long else .llong,
        .TI => .int128,
        .BF => .bf16,
        .HF, .HC => .float16,
        .SF, .SC => .float,
        .DF, .DC => .double,
        .XF, .XC => .ldouble,
        // long double where that is one.
        .TF, .TC => if (bits == 128) .ldouble else .float128,
        // IBM's, which only is a type here where `long double` is that.
        .IF, .IC => if (p.u.target.twoDoubles()) .ldouble else return p.failAt(where, "there are no numbers of the mode '{s}' on this processor", mode),
        .KF, .KC => if (bits == 128 and !p.u.target.twoDoubles()) .ldouble else .float128,
    };
    var r: Type = if (real or complex or t.isSigned(ty) or t.isFloat(ty)) .basic(k) else try t.makeUnsigned(.basic(k));
    if (complex) r = try t.complex(r);
    if (count != 0) r = try t.vector(r, count, false);
    return t.withCv(r, ty.is_const, ty.is_volatile);
}

/// `ty` as an element of the vector that an attribute asked for, or `ty` itself.
pub fn vectorType(p: *Parser, a: *Attributes, given: Type, where: u32) Error!Type {
    const t = &p.u.types;
    const ty = if (a.mode != none) try modeType(p, a.mode, given, where) else given;
    a.mode = none;
    const how = a.vector;
    if (how == .none) return ty;
    a.vector = .none;
    const n = a.vector_n;
    var r: Type = undefined;
    if (how == .neon or how == .polynomial) {
        const z = t.scalarSize(ty);
        const good = z != null and !t.isDependent(ty) and switch (t.kind(ty)) {
            .schar, .uchar, .short, .ushort, .int, .uint, .long, .ulong, .llong, .ullong => how == .neon or !t.isSigned(ty) or t.scalarSize(ty).?.size == 8 or p.u.target.arch != .aarch64,
            .fp16, .float16, .bf16, .float, .double => how == .neon,
            else => false,
        };
        if (!good or (z.?.size * n != 8 and z.?.size * n != 16)) return p.failAt(where, "there are no vectors of NEON of this type and length", none);
        r = try t.neonVector(ty, n, if (how == .neon) .vector else .polynomial);
        return t.withCv(r, ty.is_const, ty.is_volatile);
    }
    if (how == .scalable) return t.withCv(try sve.fixed(p, ty, n, where), ty.is_const, ty.is_volatile);
    if (how == .dependent_bytes or (how == .bytes and t.isDependent(ty))) {
        // As many elements as fit: the size divided by theirs.
        const size = if (how == .bytes) try exprs.integer(p, where, n, t.sizeType()) else n;
        const each = try p.over(.sizeof_type, where, &.{}, .{ .op = .sizeof_type, .a = ty.raw(), .flags = .{ .dependent = true, .open_pack = t.node(ty).open_pack } });
        const count = try p.over(.binary, where, &.{ size, each }, .{ .op = .binary, .sub = @backingInt(Kind.slash), .a = size, .b = each });
        r = try t.vectorByExpr(ty, count, p.isOpen(count), false);
    } else if (t.isDependent(ty) or how == .dependent) {
        r = if (how == .dependent) try t.vectorByExpr(ty, n, p.isOpen(n), true) else try t.vector(ty, n, true);
    } else {
        const k = t.kind(ty);
        const possible = (t.isInteger(ty) and k != .bitint and (k != .bool or how == .elements)) or k == .float or k == .double or k == .float16 or k == .fp16 or k == .bf16;
        if (!possible) return p.failAt(where, "there are no vectors of this type", none);
        const size = t.scalarSize(ty).?.size;
        if (how == .bytes and n % size != 0) return p.failAt(where, "vector_size must be a multiple of the size of an element", none);
        r = try t.vector(ty, if (how == .bytes) @intCast(n / size) else n, how == .elements);
    }
    return t.withCv(r, ty.is_const, ty.is_volatile);
}

/// `asm("name")` after a declarator.
fn asmName(p: *Parser, a: *Attributes) Error!void {
    if (!p.eat(.kw_asm)) return;
    try p.expect(.l_paren);
    // Neighbours are one string. `\x01`: as it stands, without the underscore in front.
    var buf: [1024]u8 = undefined;
    const mac = p.u.target.isPrefixed();
    buf[0] = 1;
    var n: usize = @intFromBool(mac);
    if (!p.at(.string_lit)) return p.fail("a name in quotes is expected here");
    while (p.at(.string_lit)) : (p.next()) {
        const s = p.u.text(p.token().sym);
        if (s.len < 2 or s[0] != '"') return p.fail("a name in quotes is expected here");
        if (s.len > buf.len - n) return error.NoSpace;
        @memcpy(buf[n..][0 .. s.len - 2], s[1 .. s.len - 1]);
        n += s.len - 2;
    }
    const first: usize = if (mac and n > 1 and buf[1] == '_') 2 else 0;
    if (n <= first) return p.fail("a name in quotes is expected here");
    a.asm_name = try p.u.symbols.intern(buf[first..n]);
    return p.expect(.r_paren);
}

// ---- specifiers ----

const Basic = struct {
    signed: bool = false,
    unsigned: bool = false,
    short: bool = false,
    long: u8 = 0,
    complex: bool = false,
    kind: ?types.Kind = null,

    fn any(b: Basic) bool {
        return b.signed or b.unsigned or b.short or b.long != 0 or b.kind != null or b.complex;
    }
    fn resolve(b: Basic) ?types.Kind {
        const k = b.kind orelse (if (b.complex and !b.short and b.long == 0) types.Kind.double else types.Kind.int);
        const unsaid = !b.signed and !b.unsigned;
        const sized = b.short or b.long != 0;
        return switch (k) {
            .int => if (b.short) (if (b.long != 0) null else if (b.unsigned) .ushort else .short) else switch (b.long) {
                0 => if (b.unsigned) .uint else .int,
                1 => if (b.unsigned) .ulong else .long,
                2 => if (b.unsigned) .ullong else .llong,
                else => null,
            },
            .char => if (sized) null else if (b.unsigned) .uchar else if (b.signed) .schar else .char,
            .int128 => if (sized) null else if (b.unsigned) .uint128 else .int128,
            .double => if (!unsaid or b.short or b.long > 1) null else if (b.long == 1) .ldouble else .double,
            else => if (!unsaid or sized) null else k,
        };
    }
};

/// Whether a token can only begin a type or a declaration.
fn isSpecifier(k: Kind) bool {
    return switch (k) {
        .kw_auto, .kw_bool, .kw_char, .kw_char8_t, .kw_char16_t, .kw_char32_t, .kw_class, .kw_const, .kw_consteval, .kw_constexpr, .kw_constinit, .kw_double, .kw_enum, .kw_explicit, .kw_extern, .kw_float, .kw_friend, .kw_inline, .kw_int, .kw_long, .kw_mutable, .kw_register, .kw_short, .kw_signed, .kw_static, .kw_struct, .kw_thread_local, .kw_typedef, .kw_typename, .kw_union, .kw_unsigned, .kw_virtual, .kw_void, .kw_volatile, .kw_wchar_t, .kw___complex__, .kw___float128, .kw___int128, .kw___restrict, .kw___thread, .kw___typeof__, .kw__Atomic, .kw__BitInt, .kw__Float16, .kw___fp16, .kw___bf16, .kw___attribute__, .kw_alignas, .kw__Noreturn => true,
        else => false,
    };
}

/// The trait written at a token that gives a type, like `__remove_cv`.
pub fn traitAt(p: *const Parser) ?features.Trait {
    if (!p.at(.ident)) return null;
    const s = p.u.text(p.token().sym);
    if (s.len < 6 or s[0] != '_' or s[1] != '_' or (p.peek(1) != .l_paren and p.peek(1) != .less)) return null;
    const t = std.meta.stringToEnum(features.Trait, s) orelse return null;
    return if (t.takesAngles() == (p.peek(1) == .less)) t else null;
}

/// Whether a type specifier starts here.
pub fn atType(p: *Parser) Error!bool {
    const k = p.kind();
    if (k == .kw_decltype) return true;
    if (isSpecifier(k)) return k != .kw___attribute__ and k != .kw_alignas;
    if (traitAt(p)) |t| return t.givesType();
    if (k != .ident and k != .colon_colon) return false;
    const m = p.mark();
    defer p.back(m);
    p.u.log.quiet += 1;
    defer p.u.log.quiet -= 1;
    const n = p.name(.{}) catch |e| return if (e == error.NoSpace) e else false;
    // `pair p(1, 2);`: guides.sig finds the arguments.
    if (n.args == none and guides.canFind(p, n.decl) and p.at(.ident)) return true;
    return try typeOfName(p, &n) != null or conceptOf(p, &n) != none;
}

/// The type a name without `typename` stands for, or null.
pub fn typeOfName(p: *Parser, n: *const Name) Error!?Type {
    if (n.as_type != types.no_type) return n.as_type;
    if (n.special != .plain or n.decl == none or n.args != none) return null;
    return p.typeOfDecl(n.decl);
}

pub fn conceptOf(p: *Parser, n: *const Name) u32 {
    if (n.decl == none or p.u.decl(n.decl).kind != .template) return none;
    return if (p.u.templateOf(n.decl).concept) n.decl else none;
}

/// Whether a dependent name that begins a declaration here is a type without `typename` (C++20): for
/// namespaces, classes and the parameters of their members. `only`: nothing else can stand here.
fn impliesType(p: *const Parser, only: bool) bool {
    const u = p.u;
    if (u.options.c or u.options.standard < 20) return false;
    if (only) return true;
    var in_params = false;
    var i = p.scope;
    while (i != none) : (i = u.scope(i).parent) switch (u.scope(i).kind) {
        .template => {},
        .params => in_params = true,
        .class => return true,
        .global, .namespace => return !in_params,
        .enumeration, .function, .block => return false,
    };
    return false;
}

/// decl-specifier-seq. `member`: directly inside a class, where its name begins a constructor.
pub fn specifiers(p: *Parser, member: bool) Error!Spec {
    const u = p.u;
    var s: Spec = .{ .loc = p.loc() };
    const only_type = p.only_type;
    p.only_type = false;
    var b: Basic = .{};
    var is_const = false;
    var is_volatile = false;
    var is_atomic = false;
    // The `auto` of C, which says something only without a type.
    var automatic = false;
    p.written = none;
    // Changes only with `s.ty`.
    var shape: u32 = none;
    while (true) {
        const has_type = s.ty != types.no_type or b.any();
        const k = p.kind();
        switch (k) {
            .l_square => if (p.peek(1) == .l_square) {
                try attributes(p, &s.attributes);
                continue;
            } else break,
            .kw___attribute__, .kw___declspec, .kw_alignas => {
                try attributes(p, &s.attributes);
                continue;
            },
            .kw___extension__ => {},
            .kw__Noreturn => s.attributes.noreturn = true,
            .kw_register => s.register = true,
            .kw_static => s.flags.static = true,
            .kw_extern => s.flags.@"extern" = true,
            .kw_inline => s.flags.@"inline" = true,
            .kw_constexpr => s.flags.constexpr = true,
            .kw_consteval => {
                // What must run while compiling can.
                s.flags.consteval = true;
                s.flags.constexpr = true;
            },
            .kw_constinit => s.flags.constinit = true,
            .kw_thread_local => s.flags.thread_local = true,
            .kw___thread => {
                // The older one never needs code to begin.
                s.flags.thread_local = true;
                s.flags.constinit = true;
            },
            .kw_mutable => s.flags.mutable = true,
            .kw_friend => s.flags.friend = true,
            .kw_typedef => s.typedef = true,
            .kw_virtual => s.virtual = true,
            .kw_explicit => {
                s.explicit = true;
                if (p.peek(1) == .l_paren) {
                    p.next();
                    const start = p.pos;
                    try p.skipBalanced();
                    s.explicit_condition = .{ .start = start, .end = p.pos };
                    continue;
                }
            },
            .kw_const => is_const = true,
            .kw_volatile => is_volatile = true,
            .kw_signed => b.signed = true,
            .kw_unsigned => b.unsigned = true,
            .kw_short => b.short = true,
            .kw_long => b.long += 1,
            .kw___complex__ => b.complex = true,
            .kw_void, .kw_bool, .kw_char, .kw_char8_t, .kw_char16_t, .kw_char32_t, .kw_wchar_t, .kw_int, .kw_float, .kw_double, .kw___int128, .kw___float128, .kw__Float16, .kw___fp16, .kw___bf16 => {
                if (b.kind != null or s.ty != types.no_type) return p.fail("two types in one declaration");
                if (k == .kw___int128 and !p.u.target.hasInt128()) return p.fail("__int128 is not supported on this processor");
                b.kind = switch (k) {
                    .kw_void => .void,
                    .kw_bool => .bool,
                    .kw_char => .char,
                    .kw_char8_t => .char8,
                    .kw_char16_t => .char16,
                    .kw_char32_t => .char32,
                    .kw_wchar_t => .wchar,
                    .kw_int => .int,
                    .kw_float => .float,
                    .kw_double => .double,
                    .kw___int128 => .int128,
                    .kw___float128 => p.u.types.quad(),
                    .kw___fp16 => .fp16,
                    .kw___bf16 => .bf16,
                    else => .float16,
                };
            },
            .kw__BitInt => {
                p.next();
                if (s.ty != types.no_type) return p.fail("two types in one declaration");
                try p.expect(.l_paren);
                const e = try exprs.constantExpression(p);
                if (p.isDependentTree(e)) {
                    s.ty = try u.types.bitIntByExpr(e, b.unsigned, p.isOpen(e));
                } else {
                    const n = try constant.unsigned(p, e);
                    if (n == 0 or (n == 1 and !b.unsigned)) return p.fail("this number is out of range");
                    if (n > 128) return p.fail("_BitInt of more than 128 bits is not supported");
                    s.ty = try u.types.bitInt(@intCast(n), b.unsigned);
                }
                try p.expect(.r_paren);
                b = .{};
                continue;
            },
            .kw__Atomic => {
                p.next();
                if (p.eat(.l_paren)) {
                    s.ty = try u.types.atomic(try typeId(p));
                    try kept.around(p, .atomic);
                    shape = p.written;
                    try p.expect(.r_paren);
                } else is_atomic = true;
                continue;
            },
            .kw_auto => if (u.options.c and std.mem.eql(u8, u.text(p.token().sym), "auto")) {
                automatic = true;
            } else {
                if (has_type) return p.fail("two types in one declaration");
                s.ty = .basic(.auto);
            },
            .kw_decltype => {
                if (has_type) break;
                const m = p.mark();
                const t = try decltypeSpecifier(p);
                if (p.at(.colon_colon)) {
                    p.back(m);
                    const n = try p.name(.{ .want_type = true });
                    s.ty = try typeOfName(p, &n) orelse return p.failAt(n.loc, "'{s}' is no type", n.sym);
                } else s.ty = t;
                continue;
            },
            .kw___typeof__ => {
                if (has_type) return p.fail("two types in one declaration");
                const no_cv = std.mem.indexOf(u8, u.text(p.token().sym), "unqual") != null;
                p.next();
                try p.expect(.l_paren);
                if (try tryTypeId(p, .paren)) |t| {
                    s.ty = t;
                    shape = p.written;
                } else {
                    const e = try exprs.unevaluated(p);
                    try kept.from(p, .value_of, e);
                    shape = p.written;
                    // As of a template's parameter: it is read again when that is known.
                    s.ty = if (p.isDependentTree(e)) try u.types.decltypeOf(e, p.isOpen(e)) else u.types.deref(try check.decltypeOf(p, e, true));
                }
                if (no_cv) {
                    s.ty = try unqualified(u, u.types.unatomic(s.ty));
                    shape = none;
                }
                try p.expect(.r_paren);
                continue;
            },
            .kw_class, .kw_struct, .kw_union => {
                if (has_type) return p.fail("two types in one declaration");
                s.tag = try classes.classSpecifier(p, &s);
                s.ty = if (s.tag != none) u.decl(s.tag).ty else s.ty;
                continue;
            },
            .kw_enum => {
                if (has_type) return p.fail("two types in one declaration");
                s.tag = try enumSpecifier(p, &s);
                s.ty = u.decl(s.tag).ty;
                continue;
            },
            .kw_typename => {
                if (has_type) return p.fail("two types in one declaration");
                p.next();
                const n = try p.name(.{ .want_type = true });
                s.ty = try typeOfName(p, &n) orelse return p.failAt(n.loc, "'{s}' is no type", n.sym);
                continue;
            },
            .ident, .colon_colon => {
                if (has_type) break;
                if (traitAt(p)) |t| {
                    if (!t.givesType()) break;
                    s.ty = try traits.traitType(p);
                    continue;
                }
                const m = p.mark();
                const n = try p.name(.{});
                if (conceptOf(p, &n) != none) {
                    // `Concept auto`
                    if (!p.at(.kw_auto) and !p.at(.kw_decltype)) return p.failAt(n.loc, "'{s}' is a concept, not a type", n.sym);
                    s.concept = .{ .start = m.pos, .end = p.pos };
                    continue;
                }
                const t = try typeOfName(p, &n) orelse {
                    if (n.args == none and n.special == .plain and guides.canFind(p, n.decl) and p.at(.ident)) {
                        s.ty = try u.types.classOf(n.decl);
                        continue;
                    }
                    if (n.dependent(u) and n.qualified and (only_type or !p.at(.l_paren)) and impliesType(p, only_type or member)) {
                        p.back(m);
                        const w = try p.name(.{ .want_type = true });
                        if (try typeOfName(p, &w)) |x| {
                            s.ty = x;
                            continue;
                        }
                    }
                    // A constructor's template or a deduction guide: a class template's name and `(`.
                    if (p.at(.l_paren) and n.decl != none and u.decl(n.decl).kind == .template) s.no_type = true;
                    p.back(m);
                    if (!s.no_type and !(p.at(.ident) or p.at(.colon_colon))) return p.fail("a type is expected here");
                    break;
                };
                // Class::Class( and, inside the class, Class(.
                if (p.at(.l_paren) and n.args == none) if (u.classType(t)) |c| {
                    const own = member and !n.qualified and c == p.class;
                    const outside = n.qualified and n.qualifier != types.no_type and n.qualifier.sameBare(t);
                    if (own or outside) {
                        s.no_type = true;
                        p.back(m);
                        break;
                    }
                };
                s.ty = if (u.options.objc and p.at(.less)) try objc_decl.angled(p, t) else t;
                s.aligned_type = alignedAlias(p, n.decl);
                if (n.decl != none) {
                    try kept.named(p, u.target_of(n.decl));
                    shape = p.written;
                }
                continue;
            },
            else => break,
        }
        p.next();
    }
    if (b.any()) {
        if (s.ty != types.no_type) return p.failAt(s.loc, "these words make no type", none);
        const k = b.resolve() orelse return p.failAt(s.loc, "these words make no type", none);
        s.ty = .basic(k);
        if (b.complex) s.ty = try u.types.complex(s.ty);
    }
    // Of C23: the type is that of the value.
    if (automatic and s.ty == types.no_type and !s.no_type and u.options.standard >= 23) s.ty = .basic(.auto);
    if (s.ty != types.no_type) {
        if (is_atomic) s.ty = try u.types.atomic(s.ty);
        s.ty = try vectorType(p, &s.attributes, s.ty, s.loc);
        ms_attr.storage(&s);
        s.ty = objc_decl.withOwner(p, try u.types.withCv(s.ty, is_const, is_volatile), &s.attributes);
    } else if (u.options.old == .c90 and !s.no_type and (is_const or is_volatile or automatic or s.flags.static or s.flags.@"extern" or s.flags.@"inline" or s.register or s.typedef)) {
        // `static x;`
        s.ty = try u.types.withCv(.basic(.int), is_const, is_volatile);
    } else if (is_const or is_volatile) return p.failAt(s.loc, "a type is expected here", none);
    p.written = shape;
    if (is_atomic) try kept.around(p, .atomic);
    s.written = p.written;
    return s;
}

/// `typeof_unqual`: without `const` and `volatile`, which an array has in its elements.
fn unqualified(u: *unit.Unit, ty: Type) Error!Type {
    if (u.types.kind(ty) != .array) return .{ .id = ty.id, .loose = ty.loose };
    const n = u.types.node(ty).*;
    const e = try unqualified(u, n.a);
    if (e == n.a) return ty.bare();
    if (n.flags.unknown and n.flags.by_expr) return u.types.arrayVariable(e, n.b);
    return if (n.flags.unknown) u.types.arrayUnknown(e) else u.types.array(e, u.types.arrayLen(ty));
}

/// `decltype(expression)`, `decltype(auto)`.
pub fn decltypeSpecifier(p: *Parser) Error!Type {
    const u = p.u;
    p.next();
    try p.expect(.l_paren);
    if (p.at(.kw_auto) and p.peek(1) == .r_paren) {
        p.next();
        p.next();
        return .basic(.decltype_auto);
    }
    const saved = p.greater_closes;
    p.greater_closes = false;
    defer p.greater_closes = saved;
    // A name without parentheses gives its declared type.
    const paren = p.at(.l_paren);
    const e = try exprs.unevaluated(p);
    try p.expect(.r_paren);
    if (p.isDependentTree(e)) return u.types.decltypeOf(e, p.isOpen(e));
    return check.decltypeOf(p, e, paren);
}

/// The type of `operator T`.
pub fn conversionType(p: *Parser) Error!Type {
    p.only_type = true;
    const s = try specifiers(p, false);
    if (s.ty == types.no_type) return p.fail("a type is expected after 'operator'");
    var how: types.Convention = s.attributes.convention;
    const t = try pointers(p, s.ty, &how);
    if (how.isForeign() or (how != .usual and p.u.target.hasConventions())) return p.unsupported("a conversion that is called in another way is not supported yet");
    return t;
}

/// `typeId` where nothing but a type can stand.
pub fn typeAlone(p: *Parser) Error!Type {
    p.only_type = true;
    return typeId(p);
}
pub fn typeId(p: *Parser) Error!Type {
    const s = try specifiers(p, false);
    if (s.ty == types.no_type) return p.fail("a type is expected here");
    var d = try declarator(p, s.ty, .abstract);
    try conventions(p, &s.attributes, &d, true);
    return d.ty;
}

pub const Closer = enum { argument, paren };

/// A type if one can be read here up to what closes it; otherwise nothing is consumed.
pub fn tryTypeId(p: *Parser, closer: Closer) Error!?Type {
    if (!try atType(p)) return null;
    const m = p.mark();
    p.u.log.quiet += 1;
    const t = typeId(p);
    p.u.log.quiet -= 1;
    const ty = t catch |e| {
        if (e == error.NoSpace) return e;
        p.back(m);
        // If it is no expression either, the reason shall be seen.
        return null;
    };
    const ends = switch (closer) {
        .argument => p.at(.comma) or p.at(.greater) or p.at(.ellipsis),
        .paren => p.at(.r_paren) or p.at(.ellipsis),
    };
    if (ends) return ty;
    p.back(m);
    return null;
}

// ---- declarators ----

/// `ty` with the word for its calls that stood in front of `*`, of `C::*` (`member`) or the name.
fn called(p: *Parser, ty: Type, how: *types.Convention, member: bool) Error!Type {
    if (how.* == .usual or p.u.types.kind(ty) != .func) return ty;
    defer how.* = .usual;
    return p.u.types.withConvention(ty, how.*, member);
}

/// The word for its calls that stood in front of a declarator, or in it, goes to the function that
/// the declarator is a pointer to. A function itself keeps it for `declareFunction`, unless it is
/// only a type (`alone`).
pub fn conventions(p: *Parser, a: *const Attributes, d: *Declarator, alone: bool) Error!void {
    const how = if (d.attributes.convention != .usual) d.attributes.convention else a.convention;
    if (how == .usual or (p.u.types.kind(d.ty) == .func and !alone)) return;
    d.ty = try p.u.types.withConvention(d.ty, how, false);
}

/// `*`, `&`, `&&`, `C::*` with their qualifiers. `how`: a word for calls that nothing here took.
fn pointers(p: *Parser, from: Type, how: *types.Convention) Error!Type {
    const u = p.u;
    var t = from;
    var word: types.Convention = .usual;
    defer {
        if (word != .usual) how.* = word;
    }
    while (true) {
        switch (p.kind()) {
            .star => {
                p.next();
                try kept.around(p, .pointer);
                t = try qualified(p, try objc_decl.pointerTo(p, try called(p, t, &word, false)), &word);
            },
            .amp => {
                p.next();
                t = try u.types.lref(try called(p, t, &word, false));
                while (p.eat(.kw___restrict)) {}
            },
            .amp_amp => {
                p.next();
                t = try u.types.rref(try called(p, t, &word, false));
                while (p.eat(.kw___restrict)) {}
            },
            .kw___attribute__ => {
                var a: Attributes = .{};
                try attributes(p, &a);
                if (a.convention != .usual) word = a.convention;
                p.marks.join(a.marks);
                t = objc_decl.withOwner(p, t, &a);
            },
            .caret => {
                if (!u.options.blocks) return p.fail("blocks are switched off: -fblocks");
                t = try objc_decl.blockPointerTo(p, try old_c.said(u, try called(p, t, &word, false)));
                p.next();
                t = try qualified(p, t, &word);
            },
            .ident, .colon_colon => {
                const c = try memberPointerClass(p) orelse return called(p, t, &word, false);
                t = try qualified(p, try u.types.memberPointer(c, try called(p, t, &word, true)), &word);
            },
            else => return called(p, t, &word, false),
        }
    }
}

fn qualified(p: *Parser, from: Type, word: *types.Convention) Error!Type {
    var t = from;
    while (true) switch (p.kind()) {
        .kw_const => {
            t.is_const = true;
            p.next();
        },
        .kw_volatile => {
            t.is_volatile = true;
            p.next();
        },
        .kw___restrict => {
            t.is_restrict = true;
            p.next();
        },
        .kw___attribute__ => {
            var a: Attributes = .{};
            try attributes(p, &a);
            if (a.convention != .usual) word.* = a.convention;
            p.marks.join(a.marks);
            t = objc_decl.withOwner(p, t, &a);
            if (a.pointer_size != 0 and a.pointer_size != p.u.target.word() and p.u.types.kind(t) == .pointer)
                t = try p.u.types.withCv(try p.u.types.otherPointer(t, a.uptr and a.pointer_size == 4), t.is_const, t.is_volatile);
        },
        else => return t,
    };
}

/// The class of `C::*`; null, and nothing read, when this is something else.
pub fn memberPointerClass(p: *Parser) Error!?Type {
    // Only tokens first: names, `::`, `<...>` up to `::*`.
    const m = p.mark();
    var last: u32 = none;
    while (true) switch (p.kind()) {
        .ident, .kw_template => p.next(),
        .colon_colon => {
            last = p.pos;
            p.next();
            if (p.at(.star)) break;
        },
        .less => if (!try p.skipAngles()) {
            p.back(m);
            return null;
        },
        else => {
            p.back(m);
            return null;
        },
    };
    p.back(m);
    var n: Name = undefined;
    // The name before the last `::`.
    n = try p.name(.{ .want_type = true, .filter = .before_colons, .stop = last });
    const t = try typeOfName(p, &n) orelse return p.failAt(n.loc, "'{s}' is no class", n.sym);
    try p.expect(.colon_colon);
    try p.expect(.star);
    return t;
}

pub fn declarator(p: *Parser, from: Type, mode: Mode) Error!Declarator {
    const u = p.u;
    const around = p.marks;
    defer p.marks = around;
    p.marks = .{};
    var how: types.Convention = .usual;
    var d: Declarator = .{ .ty = try pointers(p, from, &how), .loc = p.loc() };
    d.attributes.convention = how;
    d.marks = p.marks;
    if (p.at(.l_paren) and nestedDeclarator(p, mode)) {
        // What follows the parentheses binds first: read it, then the inside.
        const open = p.pos;
        try p.skipBalanced();
        var outer: Declarator = .{ .ty = d.ty };
        try suffixes(p, &outer, mode, false);
        const end = p.pos;
        p.pos = open + 1;
        var inner = try declarator(p, outer.ty, mode);
        try p.expect(.r_paren);
        p.pos = end;
        // `(f)(int)` is a function like `f(int)`.
        if (inner.func == null and inner.ty == outer.ty) inner.func = outer.func;
        if (inner.attributes.convention == .usual) inner.attributes.convention = how;
        inner.marks.join(d.marks);
        inner.written = p.written;
        return inner;
    }
    if (mode != .abstract and (p.at(.ident) or p.at(.colon_colon) or p.at(.kw_operator) or p.at(.tilde) or p.at(.kw_decltype))) {
        d.loc = p.loc();
        d.name = try p.name(.{ .declaring = true });
        if (d.name.dependent(u)) return p.failAt(d.loc, "'{s}' is declared inside something that is not known", d.name.sym);
    } else if (mode == .named) return p.fail("a name is expected here");
    var a: Attributes = .{};
    if (p.at(.l_square) and p.peek(1) == .l_square) try attributes(p, &a);
    try suffixes(p, &d, mode, true);
    d.written = p.written;
    return d;
}

/// At `(`: whether it encloses a declarator rather than parameters.
fn nestedDeclarator(p: *Parser, mode: Mode) bool {
    switch (p.peek(1)) {
        .star, .amp, .amp_amp, .caret => return true,
        .l_paren => return mode != .abstract or p.peek(2) == .star or p.peek(2) == .amp,
        .kw___attribute__ => return true,
        .ident, .colon_colon => {
            // C::*, or a name that is no type.
            const m = p.mark();
            defer p.back(m);
            p.next();
            const c = blk: {
                p.u.log.quiet += 1;
                defer p.u.log.quiet -= 1;
                break :blk memberPointerClass(p) catch null;
            };
            if (c != null) return true;
            if (mode == .abstract) return false;
            p.back(m);
            p.next();
            return !(atType(p) catch return false);
        },
        else => return false,
    }
}

/// Parameters and array bounds after a name.
fn suffixes(p: *Parser, d: *Declarator, mode: Mode, near: bool) Error!void {
    const u = p.u;
    switch (p.kind()) {
        .l_square => {
            if (p.peek(1) == .l_square) return;
            p.next();
            var len: u32 = none;
            const shape = p.written;
            const where = p.loc();
            // `int a[static 3]`, `int a[*]`: of a parameter, which is a pointer.
            while (p.at(.kw_static) or p.at(.kw_const) or p.at(.kw_volatile) or p.at(.kw___restrict)) p.next();
            if (p.at(.star) and p.peek(1) == .r_square) p.next();
            if (!p.at(.r_square)) {
                const saved = p.greater_closes;
                p.greater_closes = false;
                len = if (p.lengths == .refuse) try exprs.constantExpression(p) else try exprs.assignment(p);
                p.greater_closes = saved;
            }
            try p.expect(.r_square);
            // `T a[2][3]` is an array of 2 arrays: the right ones first.
            var rest: Declarator = .{ .ty = d.ty };
            p.written = shape;
            try suffixes(p, &rest, mode, false);
            try kept.around(p, .array);
            if (u.types.kind(rest.ty) == .func or u.types.isRef(rest.ty)) return p.failAt(where, "there are no arrays of functions or references", none);
            if (len == none) {
                d.ty = try u.types.arrayUnknown(rest.ty);
            } else if (p.isDependentTree(len)) {
                d.ty = try u.types.arrayByExpr(rest.ty, try template.sharedTree(p, len), p.isOpen(len));
            } else if (try vla.length(p, len, where)) |v| {
                d.ty = try u.types.arrayVariable(rest.ty, v);
            } else {
                const n = try constant.integer(p, len);
                if (n < 0 or n > 1 << 60) return p.failAt(where, "the length of an array must not be negative or this large", none);
                d.ty = try u.types.array(rest.ty, @intCast(n));
            }
        },
        .l_paren => {
            // `T x(1)` is a variable; `T x(int)`, `T x()` a function.
            // There are no variables of type void: what is wrong with its parameters is said then.
            if (near and !u.options.c and mode != .abstract and d.name.sym != none and d.name.special == .plain and u.types.kind(d.ty) != .void and !try atParameters(p, d.name.scope)) return;
            try functionSuffix(p, d);
        },
        else => {},
    }
}

/// At `(` behind a name: whether parameters stand inside. `of`: the scope before its last `::`, or
/// none; what follows the name is looked for there first.
fn atParameters(p: *Parser, of: u32) Error!bool {
    const m = p.mark();
    defer p.back(m);
    if (of != none) p.scope = try inside(p, p.scope, of);
    p.next();
    if (p.at(.r_paren) or p.at(.ellipsis)) return true;
    if (p.at(.kw_this)) {
        // `T x(this)` is a variable, `f(this T x)` a function.
        p.next();
        return atType(p);
    }
    if (p.at(.l_square) and p.peek(1) == .l_square) return true;
    // No expression begins with an attribute of GCC.
    if (p.at(.kw_auto) or p.at(.kw___attribute__)) return true;
    if (!try atType(p)) return false;
    // `T x(U(y))` and `T x(U())` are functions, `T x(U(1))` and `T x(U{})` are not.
    p.u.log.quiet += 1;
    defer p.u.log.quiet -= 1;
    const scope = p.u.newScope(.params, p.scope, none) catch |e| return e;
    p.scope = scope;
    var a: ParamContext = .{};
    while (true) {
        parameter(&a, p) catch |e| return if (e == error.NoSpace) e else false;
        // An expansion, with or without a name.
        if (p.eat(.ellipsis)) _ = p.eat(.ident);
        if (p.at(.r_paren) or p.at(.ellipsis)) return true;
        if (!p.eat(.comma)) return false;
        if (p.at(.ellipsis)) return true;
    }
}

const ParamContext = struct {
    count: u32 = 0,
    explicit_this: bool = false,
    /// `T...` where T is no pack: more arguments of any type.
    variadic: bool = false,
    of_lambda: bool = false,
};

/// Reads one parameter and pushes its declaration on the stack.
fn parameter(c: *ParamContext, p: *Parser) Error!void {
    const u = p.u;
    if (p.at(.kw_this)) {
        if (c.count != 0) return p.fail("only the first parameter can be the object");
        p.next();
        c.explicit_this = true;
    }
    const start = p.pos;
    const lengths = p.lengths;
    p.lengths = if (u.options.c) .declare else .refuse;
    defer p.lengths = lengths;
    const around = p.strong_said;
    defer p.strong_said = around;
    p.strong_said = false;
    p.only_type = c.of_lambda;
    const s = try specifiers(p, false);
    if (s.ty == types.no_type) return p.fail("the type of a parameter is expected here");
    if (u.types.classToFind(s.ty)) |t| return p.failAt(s.loc, "the type of a parameter needs the arguments of the template '{s}'", u.decl(t).name);
    const from = if (u.types.kind(s.ty) != .auto) s.ty else try u.types.withCv(try template.autoParameter(p, start), s.ty.is_const, s.ty.is_volatile);
    var d = try declarator(p, from, .either);
    var a = s.attributes;
    try attributes(p, &a);
    try conventions(p, &a, &d, true);
    var t = try vectorType(p, &a, d.ty, d.loc);
    switch (u.types.kind(t)) {
        .array => t = try u.types.pointer(u.types.node(t).a),
        .func => t = try u.types.pointer(t),
        .void => if (d.name.sym != none or c.count != 0 or !p.at(.r_paren)) return p.failAt(s.loc, "a parameter cannot be void", none),
        .pointer => t = try objc_decl.outParameter(p, t),
        else => {},
    }
    // The function puts it where it wants.
    t = t.tight();
    var x: unit.Decl = .{ .kind = .parameter, .name = d.name.sym, .loc = d.loc, .scope = p.scope, .ty = t, .a = c.count };
    if (p.eat(.equal)) x.init_tokens = try p.skipInitializer();
    c.count += 1;
    const i = if (p.pack.counting) try u.declareUnnamed(x) else try u.declare(x);
    kept.declared(p, i, d.written);
    // A list with `...` in it is read more than once: only the last time the name is declared.
    _ = try u.stack.add(i);
}

fn parameterOpen(c: *ParamContext, p: *Parser, from: u32) Error!void {
    for (p.u.stack.from(from)) |i| {
        const d = p.u.decl(i);
        if (!p.u.types.node(d.ty).open_pack) {
            c.variadic = true;
            continue;
        }
        d.ty = try p.u.types.expansion(d.ty);
        d.flags.pack = true;
    }
}

/// Scope `scope` with the template parameters or arguments around `from` before it: where what
/// follows a name with `::` is read.
pub fn inside(p: *Parser, from: u32, scope: u32) Error!u32 {
    const u = p.u;
    const x = u.scope(from).*;
    if (x.kind == .class) {
        // A friend of a class: what its scope does not know is looked for in the class, [basic.lookup.unqual].
        if (from == scope or u.scope(scope).decl == x.decl) return from;
        if (u.scope(scope).kind == .class) return u.newScope(.class, from, u.scope(scope).decl);
        const s = try u.newScope(.block, from, none);
        try u.addLink(s, scope, false);
        return s;
    }
    if (x.kind != .template) return scope;
    const s = try u.newScope(.template, try inside(p, x.parent, scope), x.decl);
    var d = x.first;
    // Every name is there once, so the chains of equal names are not touched.
    while (d != none) : (d = u.decl(d).sibling) if (u.decl(d).name != none) try u.makeVisible(s, u.decl(d).name, d);
    // So that this one can be copied too.
    u.scope(s).first = x.first;
    return s;
}

/// `( parameters ) const & noexcept -> T requires ...`
pub fn functionSuffix(p: *Parser, d: *Declarator) Error!void {
    const u = p.u;
    const mark = u.stack.len;
    defer u.stack.len = mark;
    const shape = p.written;
    const saved_scope = p.scope;
    const saved_greater = p.greater_closes;
    p.greater_closes = false;
    defer p.scope = saved_scope;
    // Names after `C::f` are looked for in C first.
    const around = if (d.name.scope != none) try inside(p, p.scope, d.name.scope) else p.scope;
    const scope = try u.newScope(.params, around, none);
    p.scope = scope;
    const missing = d.closure != null and !p.at(.l_paren);
    if (!missing) try p.expect(.l_paren);
    var c: ParamContext = .{ .of_lambda = d.closure != null };
    var f: types.Types.Func = .{};
    f.unsaid = !missing and p.at(.r_paren) and d.closure == null and old_c.isVague(&u.options);
    const names_only = !missing and d.closure == null and try old_c.atNames(p);
    if (names_only) try old_c.names(p);
    while (!missing and !p.at(.r_paren)) {
        if (p.eat(.ellipsis)) {
            f.variadic = true;
            break;
        }
        const before = u.stack.len;
        try p.element(&c, parameter, parameterOpen);
        if (c.variadic) {
            f.variadic = true;
            break;
        }
        // `Ts... name`: the name stands behind the dots.
        if (u.tokens[p.pos - 1].kind == .ellipsis and p.at(.ident)) try nameParameters(p, scope, before);
        if (p.eat(.ellipsis)) {
            // `int...`: the comma before it is optional.
            f.variadic = true;
            break;
        }
        if (!p.eat(.comma)) break;
    }
    if (!missing) try p.expect(.r_paren);
    p.greater_closes = saved_greater;
    // `(void)`
    const all = u.stack.from(mark);
    if (all.len == 1 and u.types.kind(u.decl(all[0]).ty) == .void and u.decl(all[0]).name == none) u.stack.len = mark;
    try kept.function(p, shape, u.stack.from(mark));

    var part: FuncPart = .{ .params = none, .scope = scope, .explicit_this = c.explicit_this, .names_only = names_only };
    const this = p.this_type;
    defer p.this_type = this;
    if (d.closure) |*k| {
        // `[](int x) __attribute__((always_inline)) noexcept { }`
        try attributes(p, &d.attributes);
        // Its object is const unless `mutable` says otherwise.
        f.cv = 1;
        while (true) : (p.next()) switch (p.kind()) {
            .kw_mutable => f.cv = 0,
            .kw_static => {
                f.cv = 0;
                k.is_static = true;
            },
            .kw_consteval => k.is_consteval = true,
            .kw_constexpr => {},
            else => break,
        };
    } else while (true) switch (p.kind()) {
        .kw_const => {
            f.cv |= 1;
            p.next();
        },
        .kw_volatile => {
            f.cv |= 2;
            p.next();
        },
        .amp => {
            f.ref = .l;
            p.next();
        },
        .amp_amp => {
            f.ref = .r;
            p.next();
        },
        .kw___restrict => p.next(),
        else => break,
    };
    if (c.explicit_this) {
        if (d.closure != null) f.cv = 0;
        if (f.cv != 0 or f.ref != .none) return p.failAt(d.loc, "a function whose object is a parameter has no qualifiers behind it", none);
    }
    // In what follows `this` can be used.
    const class = if (d.name.scope != none and u.scope(d.name.scope).kind == .class) u.scope(d.name.scope).decl else p.class;
    if (c.explicit_this) {
        p.this_type = types.no_type;
    } else if (class != none and d.closure == null) p.this_type = try u.types.pointer(try u.types.withCv(u.decl(class).ty, f.cv & 1 != 0, f.cv & 2 != 0));
    if (p.eat(.kw_noexcept)) {
        f.noexcept = true;
        if (p.at(.l_paren)) {
            const start = p.pos + 1;
            try p.skipBalanced();
            part.noexcept_tokens = .{ .start = start, .end = p.pos - 1 };
            // Not a part of the type until it is read: that needs the complete class.
            f.noexcept = false;
        }
    } else if (p.eat(.kw_throw)) {
        try p.expect(.l_paren);
        if (!p.at(.r_paren)) return p.fail("exception specifications with types are not in C++ any more");
        p.next();
        f.noexcept = true;
    }
    try attributes(p, &d.attributes);
    var result = d.ty;
    if (p.eat(.arrow)) {
        // void: a deduction guide.
        if (u.types.kind(d.ty) != .auto and u.types.kind(d.ty) != .void) return p.fail("a function with '->' is declared with 'auto'");
        result = try typeAlone(p);
    }
    if (p.at(.kw_requires)) {
        p.next();
        const start = p.pos;
        try skipConstraint(p);
        part.requires_tokens = .{ .start = start, .end = p.pos };
    }
    if (u.types.kind(result) == .array or u.types.kind(result) == .func) return p.fail("a function cannot return an array or a function");
    const list = u.stack.from(mark);
    var buf: [512]Type = undefined;
    if (list.len > buf.len) return error.NoSpace;
    for (list, buf[0..list.len], 0..) |i, *t, k| {
        t.* = u.decl(i).ty;
        u.decl(i).a = @intCast(k);
    }
    part.params = try u.makeList(list);
    d.ty = try u.types.func(result, buf[0..list.len], f);
    d.func = part;
}

/// The parameters from `before` on the stack are one pack: it gets its name.
fn nameParameters(p: *Parser, scope: u32, before: u32) Error!void {
    const u = p.u;
    const name = p.token().sym;
    const where = p.loc();
    p.next();
    const xs = u.stack.from(before);
    if (xs.len == 1 and u.decl(xs[0]).flags.pack) {
        // Not instantiated: the pack is one parameter.
        u.decl(xs[0]).name = name;
        return u.makeVisible(scope, name, xs[0]);
    }
    const elements = try u.makeList(xs);
    _ = try u.declare(.{ .kind = .parameter, .name = name, .loc = where, .scope = scope, .flags = .{ .pack = true }, .b = elements });
}

/// `(T a, U b)` of a requires-expression: the scope with the parameters.
pub fn parameters(p: *Parser) Error!u32 {
    var d: Declarator = .{ .ty = .basic(.void) };
    try functionSuffix(p, &d);
    return d.func.?.scope;
}

/// A constraint-logical-or-expression: primary expressions joined by && and ||.
pub fn skipConstraint(p: *Parser) Error!void {
    while (true) {
        if (p.at(.kw_requires)) {
            p.next();
            if (p.at(.l_paren)) try p.skipBalanced();
            try p.skipBalanced();
        } else if (p.at(.l_paren)) {
            try p.skipBalanced();
        } else {
            _ = p.eat(.bang);
            _ = p.eat(.colon_colon);
            var any = false;
            while (true) {
                if (p.at(.less) and any) {
                    if (!try p.skipAngles()) return p.fail("'>' is missing");
                } else if (p.at(.ident) or p.at(.colon_colon) or (p.at(.kw_template) and p.u.tokens[p.pos - 1].kind == .colon_colon) or p.at(.kw_true) or p.at(.kw_false) or p.at(.number)) {
                    // Two names in a row: the second belongs to the declaration.
                    if (p.at(.ident) and any and p.u.tokens[p.pos - 1].kind != .colon_colon and p.u.tokens[p.pos - 1].kind != .kw_template) break;
                    p.next();
                } else if (p.at(.l_paren) and any and p.u.tokens[p.pos - 1].kind == .ident and traitName(p, p.pos - 1)) {
                    try p.skipBalanced();
                } else break;
                any = true;
            }
            if (!any) return p.fail("a constraint is expected here");
        }
        if (!p.eat(.amp_amp) and !p.eat(.pipe_pipe)) return;
    }
}

fn traitName(p: *const Parser, i: u32) bool {
    return std.meta.stringToEnum(features.Trait, p.u.text(p.u.tokens[i].sym)) != null;
}

// ---- enumerations ----

fn enumSpecifier(p: *Parser, s: *Spec) Error!u32 {
    const u = p.u;
    const where = p.loc();
    p.next();
    const scoped = p.eat(.kw_class) or p.eat(.kw_struct);
    var a: Attributes = .{};
    try attributes(p, &a);
    var n: Name = .{ .loc = where };
    if (p.at(.ident) or p.at(.colon_colon)) n = try p.name(.{ .filter = .types, .declaring = true });
    var under: Type = types.no_type;
    if (p.at(.colon) and p.peek(1) != .colon) {
        // `enum E : int`; in a class `enum E : 3` would be a bit-field without a type before it.
        p.next();
        const t = try typeAlone(p);
        under = t.bare();
        if (u.types.kind(under) == .enum_) under = .of(u.decl(u.types.node(under).b).a);
        if (!u.types.isInteger(under) and !u.types.isDependent(under)) return p.failAt(where, "an enumeration is made of integers", none);
    } else if (scoped) under = .basic(.int);
    const defines = p.at(.l_brace);
    var d = n.decl;
    if (d != none and u.decl(d).kind != .enumeration) d = none;
    const scope = if (n.scope != none) n.scope else if (u.options.c) classes.placeFor(p) else p.scope;
    if (d != none and defines and !n.qualified and u.decl(d).scope != scope) d = none;
    const declares = defines or under != types.no_type;
    if (d == none and declares and u.mods != null and n.sym != none) {
        // Another file's, which this one has not seen yet.
        d = u.nextSame(u.named(scope, n.sym));
        while (d != none and u.decl(d).kind != .enumeration) d = u.nextSame(u.decl(d).next);
    }
    if (d != none and declares) try modules.again(u, d);
    if (d == none) {
        if (!defines and under == types.no_type and !u.options.c) return p.failAt(where, "the enumeration '{s}' is not declared", n.sym);
        d = try u.declare(.{ .kind = .enumeration, .name = n.sym, .loc = n.loc, .scope = scope });
        u.decl(d).ty = try u.types.enumeration(d);
        u.decl(d).inner = try u.newScope(.enumeration, scope, d);
        u.decl(d).abi_tag = a.abi_tag;
        // `flags.constexpr` marks a scoped one, `flags.static` one whose type was given.
        u.decl(d).flags.constexpr = scoped;
        if (n.sym == none) {
            u.decl(d).b = u.scope(scope).count;
            u.scope(scope).count += 1;
        }
    }
    const x = u.decl(d);
    // Not declared here: `enum E e;`
    if (d == n.decl and !defines) try access_.named(p, &n);
    if (under != types.no_type) {
        x.a = under.raw();
        x.flags.static = true;
    }
    s.flags.deprecated = s.flags.deprecated or a.deprecated;
    if (!defines) {
        if (d != n.decl) try kept.item(p, .{ .kind = .enumeration, .a = d, .loc = n.loc, .scope = scope });
        return d;
    }
    if (x.flags.defined) return p.failAt(where, "the enumeration '{s}' is defined twice", n.sym);
    p.next();
    var after: Attributes = .{};
    try enumerators(p, d, scoped, a.is_packed or u.options.short_enums, &after);
    // The size is the enumeration's; everything else belongs to what is declared with it.
    after.is_packed = false;
    s.attributes.join(&after);
    u.decl(d).flags.defined = true;
    try kept.item(p, .{ .kind = .enumeration, .a = d, .loc = n.loc, .scope = scope, .defines = true });
    return d;
}

fn enumerators(p: *Parser, d: u32, scoped: bool, short: bool, after: *Attributes) Error!void {
    const u = p.u;
    const x = u.decl(d);
    const saved = p.scope;
    p.scope = x.inner;
    defer p.scope = saved;
    const fixed: ?Type = if (x.flags.static) Type.of(x.a) else null;
    var value: i128 = 0;
    var first = true;
    var low: i128 = 0;
    var high: i128 = 0;
    // While it is read an enumerator has the type of its value.
    var ty: Type = fixed orelse .basic(.int);
    while (!p.at(.r_brace)) {
        if (!p.at(.ident)) return p.fail("the name of an enumerator is expected here");
        const name = p.token().sym;
        const where = p.loc();
        p.next();
        var a: Attributes = .{};
        try attributes(p, &a);
        if (p.eat(.equal)) {
            const e = try exprs.constantExpression(p);
            if (p.isDependentTree(e)) return p.failAt(where, "the value of '{s}' is not known", name);
            value = try constant.integer(p, e);
            if (fixed == null) ty = try check.promoted(p, u.tree(e).ty);
        } else if (!first) {
            value += 1;
            if (fixed == null and !fits(p, value, ty)) ty = holder(p, value, value) orelse return p.failAt(where, "the value of '{s}' is too large", name);
        }
        if (fixed) |t| if (!fits(p, value, t)) return p.failAt(where, "the value of '{s}' does not fit the enumeration's type", name);
        first = false;
        low = @min(low, value);
        high = @max(high, value);
        const bits: u64 = @truncate(@as(u128, @bitCast(value)));
        const e = try u.declare(.{
            .kind = .enumerator,
            .name = name,
            .loc = where,
            .scope = x.inner,
            // Behind the closing brace they get the type of the enumeration.
            .ty = fixed orelse ty,
            .a = @truncate(bits),
            .b = @truncate(bits >> 32),
        });
        // Those without `class` are also names of the scope around.
        if (!scoped) _ = try u.declare(.{ .kind = .using_shadow, .name = name, .loc = where, .scope = x.scope, .a = e });
        if (!p.eat(.comma)) break;
    }
    try p.expect(.r_brace);
    try attributes(p, after);
    const tight = short or after.is_packed;
    // For Visual C++ it is always int, and larger values lose their upper bits.
    const is_int = fixed == null and u.target.msvc();
    const least: ?Type = if (tight) tightHolder(p, low, high) else null;
    const all: ?Type = if (least) |t| t else holder(p, low, high);
    if (is_int) {
        x.a = Type.basic(.int).raw();
    } else if (fixed == null) {
        const chosen: Type = all orelse return p.failAt(x.loc, "no integer type holds all values of '{s}'", x.name);
        x.a = chosen.raw();
    }
    var e = u.scope(x.inner).first;
    // In C they are numbers: an int if all of them fit.
    const small = fits(p, low, .basic(.int)) and fits(p, high, .basic(.int));
    const usual: Type = if (small) .basic(.int) else .of(x.a);
    const own: Type = if (!u.options.c) x.ty else (fixed orelse usual);
    while (e != none) : (e = u.decl(e).sibling) {
        u.decl(e).ty = own;
        if (is_int) u.decl(e).b = if (u.decl(e).a >> 31 != 0) ~@as(u32, 0) else 0;
    }
}

fn fits(p: *const Parser, v: i128, t: Type) bool {
    const bits = p.u.types.intBits(t);
    if (bits == 0 or bits >= 128) return true;
    const s: u7 = @intCast(bits);
    if (p.u.types.isSigned(t)) return v >= -(@as(i128, 1) << (s - 1)) and v < @as(i128, 1) << (s - 1);
    return v >= 0 and v < @as(i128, 1) << s;
}
fn tightHolder(p: *const Parser, low: i128, high: i128) ?Type {
    const choices = if (low < 0) [_]types.Kind{ .schar, .short } else [_]types.Kind{ .uchar, .ushort };
    for (choices) |k| if (fits(p, low, .basic(k)) and fits(p, high, .basic(k))) return .basic(k);
    return null;
}
fn holder(p: *const Parser, low: i128, high: i128) ?Type {
    // An unsigned type when no value is negative, as GCC and Clang choose.
    const choices = if (low < 0) [_]types.Kind{ .int, .long, .llong } else [_]types.Kind{ .uint, .ulong, .ullong };
    for (choices) |k| if (fits(p, low, .basic(k)) and fits(p, high, .basic(k))) return .basic(k);
    return null;
}

// ---- declarations ----

fn inBlock(p: *const Parser) bool {
    const k = p.u.scope(p.scope).kind;
    return k == .block or k == .function or k == .params;
}

/// Everything up to the end of the file.
pub fn translationUnit(p: *Parser) Error!void {
    if (p.u.options.c) p.c_linkage = true;
    try variadic.declare(p);
    if (p.u.options.objc) try objc.declare(p.u);
    try @import("special.sig").declare(p.u);
    // Clang knows these two without a header.
    if (p.u.target.hasInt128()) for ([_][]const u8{ "__int128_t", "__uint128_t" }, [_]types.Kind{ .int128, .uint128 }) |text, k| {
        const name = p.u.symbols.find(text) orelse continue;
        _ = try p.u.declare(.{ .kind = .alias, .name = name, .loc = 0, .scope = unit.Unit.global, .ty = .basic(k) });
    };
    while (!p.at(.eof)) {
        const start = p.pos;
        declaration(p) catch |e| {
            if (e == error.NoSpace) return e;
            try recover(p, start);
        };
    }
    try template.finish(p);
    // Its message is in the log, as those of the declarations.
    pragmas.finish(p) catch |e| if (e == error.NoSpace) return e;
}

/// After an error: goes to where the next declaration can start.
fn recover(p: *Parser, start: u32) Error!void {
    p.scope = p.u.namespaceAround(p.scope);
    p.class = none;
    p.function = none;
    p.greater_closes = false;
    p.unbound = 0;
    p.pack = .{};
    p.this_type = types.no_type;
    p.u.log.quiet = 0;
    p.open_classes = 0;
    p.late.len = 0;
    p.limit = parser.no_limit;
    p.making = none;
    p.detached = none;
    p.access = .now;
    p.who = none;
    p.pending.len = 0;
    p.open_bases = false;
    p.aside = false;
    p.finally = false;
    // From its beginning: brackets are counted right only from there.
    p.pos = start;
    if (objc_decl.skipWhole(p)) return;
    while (true) switch (p.kind()) {
        .eof => return,
        .semi => {
            p.next();
            return;
        },
        .l_brace => {
            p.skipBalanced() catch return;
            _ = p.eat(.semi);
            return;
        },
        .r_brace => {
            // The end of the namespace around, if there is one.
            if (p.pos == start) p.next();
            return;
        },
        .l_paren, .l_square => p.skipBalanced() catch return,
        else => p.next(),
    };
}

/// A declaration of a namespace or block.
pub fn declaration(p: *Parser) Error!void {
    if (p.u.mods) |m| if (modules.wants(p, m)) return modules.declaration(p, m);
    return plain(p);
}
/// The same, whoever has it.
pub fn plain(p: *Parser) Error!void {
    const u = p.u;
    if (try ms_syntax.condition(p)) |reads| {
        if (!reads) return;
        while (!p.at(.r_brace)) {
            if (p.at(.eof)) return p.fail("'}' is missing");
            try declaration(p);
        }
        return p.next();
    }
    switch (p.kind()) {
        .semi => return p.next(),
        .pragma => return pragma(p),
        .kw___extension__ => {
            p.next();
            return declaration(p);
        },
        .at => return objc_decl.directive(p, &.{}),
        .kw___attribute__ => if (u.options.objc) {
            // In front of `@interface`.
            const m = p.mark();
            var a: Attributes = .{};
            try attributes(p, &a);
            if (p.at(.at)) return objc_decl.directive(p, &a);
            p.back(m);
        },
        .kw_namespace => return namespace(p, false),
        .kw_inline => if (p.peek(1) == .kw_namespace) {
            p.next();
            return namespace(p, true);
        },
        .kw_using => return using(p, .public),
        .kw_static_assert => return staticAssert(p),
        .kw_template => return template.declaration(p, .public),
        .kw_asm => return inline_asm.global(p),
        .kw_export => return p.fail("'export' stands in the interface of a module only"),
        .kw_extern => {
            if (p.peek(1) == .kw_template) {
                p.next();
                return template.explicitInstantiation(p, true);
            }
            if (p.peek(1) == .string_lit) {
                const s = u.text(u.tokens[p.pos + 1].sym);
                const c = std.mem.eql(u8, s, "\"C\"");
                if (!c and !std.mem.eql(u8, s, "\"C++\"")) return p.fail("this language linkage is not known");
                p.next();
                p.next();
                const saved = p.c_linkage;
                p.c_linkage = c;
                defer p.c_linkage = saved;
                if (p.at(.kw_template)) return declaration(p);
                if (!p.at(.l_brace)) return simpleDeclaration(p, true);
                p.next();
                while (!p.at(.r_brace)) {
                    if (p.at(.eof)) return p.fail("'}' is missing");
                    try declaration(p);
                }
                return p.next();
            }
        },
        else => {},
    }
    // A function in a block cannot be a template.
    if (p.scope == u.namespaceAround(p.scope) and try template.abbreviated(p, .public)) return;
    return simpleDeclaration(p, false);
}

pub fn pragma(p: *Parser) Error!void {
    const text = p.u.text(p.token().sym);
    // Where a module begins and ends: modules.sig has read it.
    if (std.mem.startsWith(u8, text, pp_modules.mark_prefix)) return p.next();
    if (std.mem.cutPrefix(u8, text, "vtordisp")) |rest| {
        if (!ms_layout.pragma(&p.vtordisp, rest)) return p.unsupported("this #pragma vtordisp is not supported");
        return p.next();
    }
    if (!std.mem.startsWith(u8, text, "pack")) return pragmas.take(p);
    var it = std.mem.tokenizeAny(u8, text[4..], "(), \t");
    var n: ?u32 = null;
    var pushes = false;
    var pops = false;
    var name: Sym = none;
    while (it.next()) |w| {
        if (std.mem.eql(u8, w, "push")) pushes = true else if (std.mem.eql(u8, w, "pop")) pops = true else if (pushes or (pops and !std.ascii.isDigit(w[0]))) {
            if (std.ascii.isDigit(w[0])) n = std.fmt.parseInt(u32, w, 0) catch return p.unsupported("this #pragma pack is not supported") else name = try p.u.symbols.intern(w);
        } else n = std.fmt.parseInt(u32, w, 0) catch return p.unsupported("this #pragma pack is not supported");
    }
    if (pushes) {
        if (p.packing_depth == p.packing_stack.len) return error.NoSpace;
        p.packing_stack[p.packing_depth] = p.packing;
        p.packing_names[p.packing_depth] = name;
        p.packing_depth += 1;
    }
    if (pops and name != none) {
        // Up to the one with that name; nothing when there is none.
        const at = std.mem.lastIndexOfScalar(Sym, p.packing_names[0..p.packing_depth], name);
        p.packing_depth = if (at) |i| @intCast(i + 1) else 0;
        if (at == null) return p.unsupported("#pragma pack(pop) with a name that was not pushed is not supported");
    }
    if (pops and p.packing_depth > 0) {
        p.packing_depth -= 1;
        p.packing = p.packing_stack[p.packing_depth];
    }
    if (n) |x| p.packing = if (x > 16) 0 else x else if (!pushes and !pops) p.packing = 0;
    p.next();
}

fn namespace(p: *Parser, is_inline: bool) Error!void {
    const u = p.u;
    const where = p.loc();
    p.next();
    var a: Attributes = .{};
    try attributes(p, &a);
    if (p.at(.ident) and p.peek(1) == .equal) {
        const name = p.token().sym;
        p.next();
        p.next();
        const n = try p.name(.{ .filter = .namespaces });
        if (n.decl == none) return p.failAt(n.loc, "'{s}' is no namespace", n.sym);
        _ = try u.declare(.{ .kind = .namespace_alias, .name = name, .loc = where, .scope = p.scope, .a = n.decl });
        return p.expect(.semi);
    }
    const outer = p.scope;
    defer p.scope = outer;
    var inl = is_inline;
    while (true) {
        var name: Sym = none;
        if (p.at(.ident)) {
            name = p.token().sym;
            p.next();
        }
        try attributes(p, &a);
        p.scope = try openNamespace(p, name, inl, where);
        if (a.visibility != .none) u.decl(u.scope(p.scope).decl).flags.visibility = a.visibility;
        if (name == none or !p.eat(.colon_colon)) break;
        inl = p.eat(.kw_inline);
    }
    try p.expect(.l_brace);
    while (!p.at(.r_brace)) {
        if (p.at(.eof)) return p.fail("'}' is missing");
        const start = p.pos;
        const space = p.scope;
        declaration(p) catch |e| {
            if (e == error.NoSpace or p.u.log.quiet != 0) return e;
            try recover(p, start);
            p.scope = space;
        };
    }
    p.next();
}

fn openNamespace(p: *Parser, name: Sym, is_inline: bool, where: u32) Error!u32 {
    const u = p.u;
    // Opened before?
    if (name != none) {
        var d = u.named(p.scope, name);
        while (d != none) : (d = u.decl(d).next) {
            const t = u.target_of(d);
            if (u.decl(t).kind == .namespace) return u.decl(t).inner;
        }
    } else {
        var l = u.scope(p.scope).links;
        while (l != none) : (l = u.links.at(l).next) {
            const s = u.links.at(l).scope;
            const o = u.decl(u.scope(s).decl);
            if (o.name == none and o.scope == p.scope and u.links.at(l).by == modules.current(u)) return s;
        }
    }
    return u.decl(try u.newNamespace(p.scope, name, is_inline, where)).inner;
}

/// using namespace, using-declarations, using enum and aliases.
pub fn using(p: *Parser, access: unit.Access) Error!void {
    const u = p.u;
    const where = p.loc();
    p.next();
    if (p.eat(.kw_namespace)) {
        const n = try p.name(.{ .filter = .namespaces });
        if (n.decl == none) return p.failAt(n.loc, "'{s}' is no namespace", n.sym);
        try u.addLink(p.scope, u.decl(n.decl).inner, false);
        return p.expect(.semi);
    }
    if (p.eat(.kw_enum)) {
        const n = try p.name(.{ .filter = .types });
        const t = try typeOfName(p, &n) orelse return p.failAt(n.loc, "'{s}' is no enumeration", n.sym);
        if (u.types.kind(t) != .enum_) return p.failAt(n.loc, "'{s}' is no enumeration", n.sym);
        var e = u.scope(u.decl(u.types.node(t).b).inner).first;
        while (e != none) : (e = u.decl(e).sibling) {
            _ = try u.declare(.{ .kind = .using_shadow, .name = u.decl(e).name, .loc = where, .scope = p.scope, .a = e, .flags = .{ .access = access } });
        }
        return p.expect(.semi);
    }
    // using X = T;
    if (p.at(.ident) and (p.peek(1) == .equal or p.peek(1) == .l_square or p.peek(1) == .kw___attribute__)) {
        const name = p.token().sym;
        p.next();
        var a = try aliasAttributes(p);
        try p.expect(.equal);
        const t = try vectorType(p, &a, try typeAlone(p), where);
        try declareAlias(p, name, t, where, access, a.alignment, none);
        return p.expect(.semi);
    }
    var c: UsingContext = .{ .access = access };
    while (true) {
        try p.element(&c, usingItem, usingOpen);
        if (!p.eat(.comma)) break;
    }
    return p.expect(.semi);
}

const UsingContext = struct { access: unit.Access };

fn usingOpen(_: *UsingContext, p: *Parser, _: u32) Error!void {
    return p.unsupported("a pack of using-declarations is not supported here");
}

fn usingItem(c: *UsingContext, p: *Parser) Error!void {
    const u = p.u;
    _ = p.eat(.kw_typename);
    const n = try p.name(.{});
    if (!n.qualified) return p.failAt(n.loc, "a using-declaration needs a name with '::'", none);
    const end = p.pos;
    var a: Attributes = .{};
    try attributes(p, &a);
    // While packs are being counted there may be nothing to find yet.
    if (n.dependent(u) or p.pack.counting) return;
    const flags: unit.DeclFlags = .{ .access = c.access };
    // The constructors of a base.
    if (n.scope != none and u.scope(n.scope).kind == .class and u.classType(n.qualifier) != null) {
        // `using Base = A<int>; using Base::Base;`: the name of the alias once more.
        const again = end >= 3 and u.tokens[end - 1].kind == .ident and namedBefore(u, end - 2, n.sym);
        if ((n.decl != none and n.decl == u.scope(n.scope).decl) or (again and n.special == .plain)) {
            if (p.class == none) return p.failAt(n.loc, "constructors can only be inherited in a class", none);
            return classes.inheritConstructors(p, u.scope(n.scope).decl, n.loc);
        }
    }
    // Whoever uses the name is told that nobody declared it.
    if (!n.found() and a.if_exists) return;
    if (!n.found()) return p.failAt(n.loc, "'{s}' is not declared there", n.sym);
    // Types were asked about when the name was read; of functions every one is named.
    const one = [1]u32{n.decl};
    const all: []const u32 = if (n.decl != none) &one else u.list(n.set);
    if (n.naming != none) for (all) |d| if (!u.isType(d)) try access_.ask(p, .{ .d = d, .naming = n.naming, .where = n.loc });
    if (n.decl != none) {
        _ = try u.declare(.{ .kind = .using_shadow, .name = n.sym, .loc = n.loc, .scope = p.scope, .a = n.decl, .flags = flags });
        return;
    }
    for (0..u.list(n.set).len) |i| {
        _ = try u.declare(.{ .kind = .using_shadow, .name = n.sym, .loc = n.loc, .scope = p.scope, .a = u.list(n.set)[i], .flags = flags });
    }
}

/// Whether the name before the `::` at `at` is `name`, with or without template arguments.
fn namedBefore(u: *const unit.Unit, at: u32, name: Sym) bool {
    var i = at;
    var open: u32 = 0;
    while (i > 0) {
        i -= 1;
        switch (u.tokens[i].kind) {
            .greater => open += 1,
            .greater_greater => open += 2,
            .less => {
                if (open == 0) return false;
                open -= 1;
                continue;
            },
            .semi, .l_brace, .r_brace => return false,
            else => {},
        }
        if (open == 0) return u.tokens[i].kind == .ident and u.tokens[i].sym == name;
    }
    return false;
}

/// The type `t` of a typedef with an alignment of its own. Memory behind a pointer to a smaller one is
/// read as its type says.
fn loosened(p: *Parser, t: Type, own_alignment: u32, where: u32) Error!Type {
    const u = p.u;
    if (own_alignment == 0 or u.types.isDependent(t)) return t;
    const cares = u.options.strict_align or switch (u.target.arch) {
        .arm, .thumb, .riscv64, .riscv32, .mips, .mipsel, .mips64, .mips64el, .sparc, .sparc64, .bpfel, .bpfeb => true,
        else => false,
    };
    if (!cares) return t;
    const of = u.types.cvOf(t);
    switch (u.types.kind(of)) {
        .void, .func, .lref, .rref, .auto, .decltype_auto => return t,
        else => {},
    }
    if (own_alignment < 8) {
        const class = u.classType(of);
        if (class != null and !u.classOf(class.?).complete) return u.types.withLoose(t, .of(own_alignment));
        if (own_alignment < (try layout.sizeOf(u, of.tight(), where)).alignment) return u.types.withLoose(t, .of(own_alignment));
    }
    return if (of.loose == .none) t else u.types.withLoose(t, .none);
}

fn declareAlias(p: *Parser, name: Sym, spelled: Type, where: u32, access: unit.Access, own_alignment: u32, shape: u32) Error!void {
    const u = p.u;
    const t = try loosened(p, spelled, own_alignment, where);
    // The same again is allowed, outside of classes.
    var d = u.nextSame(u.named(p.scope, name));
    while (d != none) : (d = u.nextSame(u.decl(d).next)) {
        const x = u.decl(d);
        if (x.kind == .alias) {
            if (u.types.same(x.ty, t)) return modules.again(u, d);
            return p.failAt(where, "'{s}' was declared as another type", name);
        }
        // typedef struct S S;
        if ((x.kind == .class or x.kind == .enumeration) and x.ty == t) return kept.sameName(p, d, where);
    }
    const own = try u.declare(.{ .kind = .alias, .name = name, .loc = where, .scope = p.scope, .ty = t, .alignment = own_alignment, .flags = .{ .access = access } });
    kept.declared(p, own, shape);
    try kept.item(p, .{ .kind = .alias, .a = own, .loc = where, .scope = p.scope });
    // typedef struct { } S; gives the class its name for linkage.
    if (u.types.declOf(t)) |c| {
        const y = u.decl(c);
        if (y.name == none and !t.hasCv() and !(y.kind == .class and u.classOf(c).lambda)) {
            y.name = name;
            y.flags.names_unnamed = true;
        }
    }
}

pub fn staticAssert(p: *Parser) Error!void {
    const where = p.loc();
    p.next();
    try p.expect(.l_paren);
    const e = try exprs.constantExpression(p);
    var text: Sym = none;
    if (p.eat(.comma)) {
        if (!p.at(.string_lit)) return p.unsupported("the text of static_assert must be a string");
        text = p.token().sym;
        while (p.at(.string_lit)) p.next();
    }
    try p.expect(.r_paren);
    try p.expect(.semi);
    if (p.isDependentTree(e)) return;
    try kept.item(p, .{ .kind = .static_assert, .a = e, .b = text, .loc = where, .scope = p.scope });
    if (!try constant.truth(p, e)) return p.failAt(where, "static assertion failed: {s}", text);
}

/// The flags of a new declaration from its specifiers.
pub fn flagsOf(p: *const Parser, s: *const Spec) unit.DeclFlags {
    var f = s.flags;
    const a = &s.attributes;
    f.noreturn = a.noreturn;
    f.weak = a.weak;
    f.used = a.used;
    if (a.weakref) f.static = false;
    // `extern inline` of C is a definition for everybody; `inline` alone may stand elsewhere too.
    // GNU C had it the other way round.
    const of_old = a.gnu_inline or p.u.options.gnu_inline or p.u.options.old == .c90;
    if (p.u.options.c and f.@"inline" and !f.static and f.@"extern" != of_old) f.@"inline" = false;
    f.deprecated = f.deprecated or a.deprecated;
    f.always_inline = a.always_inline;
    // Nobody puts it where its instructions are not allowed.
    f.no_inline = a.no_inline or (a.target != none and !a.always_inline);
    f.c_linkage = p.c_linkage and !(a.overloadable and p.u.options.c);
    f.internal = p.u.decl(p.u.scope(p.u.namespaceAround(p.scope)).decl).flags.internal;
    return f;
}

/// Whether a body behind these is only for copies: `extern inline` of GNU C.
fn isBorrowed(p: *const Parser, s: *const Spec) bool {
    const o = &p.u.options;
    if (!o.c or !s.flags.@"inline" or !s.flags.@"extern" or s.flags.static) return false;
    return s.attributes.gnu_inline or o.gnu_inline or o.old == .c90;
}
/// What another declaration of the C function `f` says about where its body is. A name declared once
/// without `inline` belongs to a function of this file.
fn joinInline(p: *Parser, f: u32, s: *const Spec) void {
    const u = p.u;
    const x = u.decl(f);
    const o = u.funcOf(f);
    const here = flagsOf(p, s).@"inline";
    const body = p.at(.l_brace);
    if (body and isBorrowed(p, s)) {
        if (x.flags.defined) return;
        o.borrowed = true;
        x.flags.@"inline" = true;
    } else if (body and o.borrowed) {
        // The function itself: what was there is forgotten.
        o.borrowed = false;
        o.body = none;
        o.body_tokens = .{};
        o.pack_tokens = .{};
        x.flags.defined = false;
        x.flags.always_inline = false;
        x.flags.@"inline" = here;
    } else if (!o.borrowed and !inBlock(p)) x.flags.@"inline" = x.flags.@"inline" and here;
}

/// Specifiers and declarators up to `;` or the end of a function's body.
/// `one`: after `extern "C"` without braces: a variable is only declared.
pub fn simpleDeclaration(p: *Parser, one: bool) Error!void {
    const u = p.u;
    // In front of a member or friend stand names that only it may use.
    const held = access_.hold(p, !inBlock(p));
    defer access_.release(p, &held);
    const lengths = p.lengths;
    p.lengths = if (u.options.c and inBlock(p)) .declare else .refuse;
    defer p.lengths = lengths;
    var s = try specifiers(p, false);
    if (one) s.flags.@"extern" = true;
    if (p.at(.semi)) {
        // struct S { }; union { };
        p.next();
        try access_.settle(p, &held, s.tag);
        if (s.tag == none and s.ty == types.no_type) return p.failAt(s.loc, "this declares nothing", none);
        if (s.tag == none and u.options.c and !s.typedef) u.log.note(.warning, s.loc, "this declares nothing", none);
        if (s.tag != none and u.decl(s.tag).kind == .class and u.decl(s.tag).name == none and u.classOf(s.tag).key == .@"union" and u.classOf(s.tag).complete) {
            _ = try classes.anonymousUnion(p, s.tag, flagsOf(p, &s), s.loc);
        }
        return;
    }
    if (s.ty == types.no_type and !s.no_type and !p.at(.tilde) and !p.at(.kw_operator)) {
        // `A::~A()`, `A::operator int()`: a name follows.
        if (!p.at(.ident) and !p.at(.colon_colon)) return p.fail("a declaration is expected here");
        // `main() { }`
        if (u.options.old == .c90 and !inBlock(p)) s.ty = .basic(.int);
    }
    if ((p.at(.l_square) and u.types.kind(s.ty) == .auto) or (u.types.kind(s.ty) == .auto and (p.at(.amp) or p.at(.amp_amp)) and p.peek(1) == .l_square)) {
        try access_.settle(p, &held, none);
        return structuredBinding(p, &s);
    }
    const ty = if (s.ty == types.no_type) Type.basic(.void) else s.ty;
    while (true) {
        p.written = s.written;
        const d = try declarator(p, ty, .named);
        if (try declareOne(p, &s, d, &held)) return;
        if (!p.eat(.comma)) break;
        access_.again(p, &held);
    }
    return p.expect(.semi);
}

/// One declarator with its initializer or body. True when the declaration ends with a body.
fn declareOne(p: *Parser, s: *const Spec, from: Declarator, held: *const access_.Held) Error!bool {
    const u = p.u;
    var spec = s.*;
    var d = from;
    try asmName(p, &spec.attributes);
    try attributes(p, &spec.attributes);
    try conventions(p, &spec.attributes, &d, s.typedef);
    d.ty = try vectorType(p, &spec.attributes, d.ty, d.loc);
    if (d.func) |f| if (f.names_only) try old_c.declarations(p, &d);
    if (s.typedef) {
        if (d.name.sym == none or d.name.qualified) return p.failAt(d.loc, "a name is expected here", none);
        try access_.settle(p, held, none);
        if (spec.attributes.transparent) {
            const c = u.classType(d.ty) orelse return p.failAt(d.loc, "'transparent_union' is for unions", none);
            u.classOf(c).transparent = true;
            try gnu.checkTransparent(p, c, d.loc);
        }
        try declareAlias(p, d.name.sym, d.ty, d.loc, .public, if (spec.attributes.alignment != 0) spec.attributes.alignment else s.alignmentOf(p, d.ty), d.written);
        return false;
    }
    if (u.types.kind(d.ty) == .func) {
        const f = try declareFunction(p, &spec, d, .public);
        const again = !u.funcOf(f).body_tokens.empty() or u.funcOf(f).body != none;
        if (!again) kept.declared(p, f, d.written);
        try access_.settle(p, held, f);
        if (u.options.c and p.at(.l_brace) and inBlock(p)) return p.failAt(d.loc, "the function '{s}' is defined inside of another one, which is not supported", d.name.sym);
        const has_body = try functionEnd(p, f);
        try kept.item(p, .{ .kind = .function, .a = f, .loc = d.loc, .scope = p.scope, .defines = has_body, .says_inline = s.flags.@"inline" });
        try classes.defaultedOutside(p, f, d.loc);
        return has_body;
    }
    if (s.ty == types.no_type) return p.failAt(d.loc, "'{s}' is declared without a type", d.name.sym);
    spec.attributes.alignment = @max(spec.attributes.alignment, s.alignmentOf(p, d.ty));
    const v = try declareVariable(p, &spec, d);
    try access_.settle(p, held, v);
    kept.declared(p, v, d.written);
    // The initializer of a static member sees the names of its class.
    const saved = p.scope;
    defer p.scope = saved;
    if (d.name.scope != none) p.scope = try inside(p, p.scope, d.name.scope);
    const has_value = p.at(.equal);
    try initializer(p, v);
    try kept.item(p, .{ .kind = .variable, .a = v, .loc = d.loc, .scope = p.scope, .defines = has_value });
    return false;
}

/// `A(T) -> A<T>;`: the name of a class template, outside of a class of that name.
pub fn isGuide(p: *const Parser, s: *const Spec, d: *const Declarator) bool {
    const u = p.u;
    if (!s.no_type or d.name.decl == none or u.types.kind(d.ty) != .func) return false;
    const k = u.decl(d.name.decl).kind;
    return k == .template and u.templateOf(d.name.decl).kind == .class;
}

/// After a function's declarator: `= default`, `= delete`, `= 0` or a body.
pub fn functionEnd(p: *Parser, f: u32) Error!bool {
    const u = p.u;
    const x = u.funcOf(f);
    if (u.mods != null) switch (p.kind()) {
        .equal, .l_brace, .colon, .kw_try => try modules.defines(u, f),
        else => {},
    };
    if (p.eat(.equal)) {
        if (p.eat(.kw_default)) {
            if (x.explicit_this and x.role == .operator and x.op == .equal) return p.failAt(u.decl(f).loc, "an assignment whose object is a parameter cannot be defaulted here yet: it is not supported", none);
            x.defaulted = true;
            u.decl(f).flags.defined = true;
            if (x.role == .operator and x.op != .equal) {
                // A comparison: compare.sig makes its body when somebody needs it.
                u.decl(f).flags.constexpr = true;
                u.decl(f).flags.@"inline" = true;
                if (x.op == .spaceship and p.open_classes != 0) u.classOf(p.class).ordered = true;
            }
            if (p.open_classes != 0) u.decl(f).flags.@"inline" = true;
        } else if (p.eat(.kw_delete)) {
            x.deleted = true;
            u.decl(f).flags.defined = true;
            // The reason.
            if (p.at(.l_paren)) try p.skipBalanced();
        } else if (p.at(.number) and std.mem.eql(u8, u.text(p.token().sym), "0")) {
            p.next();
            if (!x.virtual) return p.fail("only a virtual function can be pure");
            x.pure = true;
        } else return p.fail("'default', 'delete' or '0' is expected here");
        return false;
    }
    if (!p.at(.l_brace) and !p.at(.colon) and !p.at(.kw_try)) return false;
    if (u.decl(f).flags.defined) return p.failAt(p.loc(), "the function '{s}' is defined twice", u.decl(f).name);
    const first = p.pos;
    const guarded = p.eat(.kw_try);
    if (p.at(.colon)) {
        const start = p.pos + 1;
        p.next();
        // `name(...)`, `name<...>{...}`, separated by commas.
        while (true) {
            while (!p.at(.l_paren) and !p.at(.l_brace)) {
                if (p.at(.eof) or p.at(.semi)) return p.fail("the initializer of a member is expected here");
                if (p.at(.less)) {
                    if (!try p.skipAngles()) return p.fail("'>' is missing");
                } else p.next();
            }
            try p.skipBalanced();
            _ = p.eat(.ellipsis);
            if (!p.eat(.comma)) break;
        }
        x.init_tokens = .{ .start = start, .end = p.pos };
        if (!p.at(.l_brace)) return p.fail("the body of the constructor is expected here");
    }
    const start = if (guarded) first else p.pos;
    if (guarded) {
        // The handlers belong to it.
        if (!p.at(.l_brace)) return p.fail("'{' is expected here");
        try p.skipBalanced();
        if (!p.at(.kw_catch)) return p.fail("'catch' is expected here");
        while (p.eat(.kw_catch)) {
            if (!p.at(.l_paren)) return p.fail("'(' is expected here");
            try p.skipBalanced();
            if (!p.at(.l_brace)) return p.fail("'{' is expected here");
            try p.skipBalanced();
        }
    } else try p.skipBalanced();
    x.body_tokens = .{ .start = start, .end = p.pos };
    if (u.options.c) arg_pack.look(p, f, x.body_tokens);
    u.decl(f).flags.defined = true;
    if (p.exact_math) try pragmas.markExact(p, f);
    if (p.aside) {
        if (p.open_classes != 0) u.decl(f).flags.@"inline" = true;
        _ = try p.late.add(.{ .kind = .body, .decl = f });
        return true;
    }
    // Inside a class bodies wait until it is complete.
    if (p.open_classes != 0) {
        if (modules.staysInline(p)) u.decl(f).flags.@"inline" = true;
        _ = try p.late.add(.{ .kind = .body, .decl = f });
        return true;
    }
    // Inline functions of the system's headers are read when they are used.
    const system = u.tokens[start].flags.system;
    const flags = u.decl(f).flags;
    const local = flags.@"inline" or flags.constexpr or flags.static or u.decl(f).from != none;
    // What names the arguments behind its parameters has a meaning only in its copies (arg_pack.sig).
    const waits = !u.options.keep and local and (system or !x.pack_tokens.empty());
    if (waits) classes.keepView(p, f);
    if (!waits and p.u.log.quiet == 0 and p.depth == 0 and p.unbound == 0) try stmts.functionBody(p, f);
    return true;
}

/// Whether two functions have the same parameters and qualifiers of the object.
pub fn sameSignature(p: *const Parser, a: Type, b: Type) bool {
    const t = &p.u.types;
    const x = t.node(a);
    const y = t.node(b);
    if (x.cv != y.cv or x.flags.ref != y.flags.ref or x.flags.variadic != y.flags.variadic) return false;
    // Equal parameter lists have one place.
    if (x.b == y.b) return true;
    const xs = t.params_of(a);
    const ys = t.params_of(b);
    if (xs.len != ys.len) return false;
    // Expressions in types are equal when they are written alike.
    for (xs, ys) |c, d| if (!mangle.sameSpelling(p.u, c, d)) return false;
    return true;
}

/// The parameters, without names, of a function that is declared with the name of its type.
fn partOf(p: *Parser, ty: Type, where: u32) Error!FuncPart {
    const u = p.u;
    const scope = try u.newScope(.params, p.scope, none);
    const mark = u.stack.len;
    for (0..u.types.params_of(ty).len) |i| {
        const x = try u.declare(.{ .kind = .parameter, .loc = where, .scope = scope, .ty = u.types.params_of(ty)[i], .a = @intCast(i) });
        _ = try u.stack.add(x);
    }
    return .{ .params = try u.popList(mark), .scope = scope };
}

/// Declares a function, or finds the declaration it repeats.
pub fn declareFunction(p: *Parser, spec: *const Spec, d: Declarator, access: unit.Access) Error!u32 {
    const u = p.u;
    const inner = p.scope;
    const f = try declareAround(p, spec, d, access);
    if (u.options.c or !inBlock(p) or spec.flags.friend or d.name.special != .plain or d.name.qualified or d.name.sym == none) return f;
    // `int f(int);` in a block: one of the namespace around, known here, and here it hides others.
    var old = u.named(inner, d.name.sym);
    while (old != none) : (old = u.decl(old).next) if (u.target_of(old) == f) return f;
    _ = try u.declare(.{ .kind = .using_shadow, .name = d.name.sym, .loc = d.loc, .scope = inner, .a = f });
    return f;
}
fn declareAround(p: *Parser, spec: *const Spec, d: Declarator, access: unit.Access) Error!u32 {
    const u = p.u;
    const part = d.func orelse try partOf(p, d.ty, d.loc);
    var whole = spec.*;
    whole.attributes.join(&d.attributes);
    const s = &whole;
    const n = &d.name;
    if (s.flags.friend and n.args != none and p.detached == none) {
        // `friend void f<>(A<T>);`: what the template makes for these arguments.
        return try template.functionOfTemplate(p, &d, d.ty) orelse p.failAt(d.loc, "no template '{s}' makes this function", n.sym);
    }
    var name = n.sym;
    var role: unit.Role = switch (n.special) {
        .plain => .plain,
        .destructor => .destructor,
        .operator => .operator,
        .conversion => .conversion,
        .literal => .literal,
    };
    const in_class = p.class != none and p.scope == u.decl(p.class).inner and !s.flags.friend;
    // An instance is a member of what its template is a member of.
    var scope = if (p.detached != none) u.decl(p.detached).scope else if (n.scope != none) n.scope else if (in_class) p.scope else u.namespaceAround(p.scope);
    const class: u32 = if (u.scope(scope).kind == .class) u.scope(scope).decl else none;
    var ty = d.ty;
    if (s.no_type and role == .plain) {
        if (class != none and name == u.decl(class).name) {
            role = .constructor;
        } else if (isGuide(p, s, &d)) {
            role = .guide;
            name = try guides.symbol(p, name);
            if (u.types.kind(u.types.node(ty).a) == .void) return p.failAt(d.loc, "a deduction guide needs '->' and a class", none);
        } else return p.failAt(d.loc, "'{s}' is declared without a type", name);
    }
    if (s.ty == types.no_type and role != .constructor and role != .guide and role != .destructor and role != .conversion) return p.failAt(d.loc, "the function '{s}' is declared without a result type", name);
    if (role == .constructor) name = try constructorName(p);
    if (role == .conversion) ty = try u.types.func(n.ty, u.types.params_of(ty), u.types.funcInfo(ty));
    // Destructors do not throw unless they say so.
    if (role == .destructor and part.noexcept_tokens.empty()) {
        var i = u.types.funcInfo(ty);
        i.noexcept = true;
        ty = try u.types.func(.basic(.void), &.{}, i);
    }
    if (s.attributes.convention != .usual) ty = try u.types.withConvention(ty, s.attributes.convention, class != none and !s.flags.static and !part.explicit_this);
    if (class == none and (u.types.node(ty).cv != 0 or u.types.node(ty).flags.ref != .none)) return p.failAt(d.loc, "only member functions have qualifiers", none);

    if (part.explicit_this) {
        if (class == none) return p.failAt(d.loc, "only member functions have an object as a parameter", none);
        if (s.virtual or (s.flags.static and p.detached == none)) return p.failAt(d.loc, "a function whose object is a parameter is not virtual or static", none);
        switch (role) {
            .plain, .operator, .conversion => {},
            else => return p.failAt(d.loc, "this function cannot have its object as a parameter", none),
        }
    }

    const detached = p.detached;
    p.detached = none;
    if (n.qualified and detached == none) scope = u.home(scope, name);
    // Declared before?
    var old = if (detached != none) none else u.nextSame(u.named(scope, name));
    // With the same parameters, but constraints that are spelled in another way.
    var similar: u32 = none;
    var several = false;
    while (old != none) : (old = u.nextSame(u.decl(old).next)) {
        const x = u.decl(old);
        if (x.kind != .function or x.from != none) continue;
        const both_c = p.c_linkage and x.flags.c_linkage and !s.attributes.overloadable;
        if (!sameSignature(p, x.ty, ty) and !both_c) continue;
        if (!sameConditions(p, old, &s.attributes)) continue;
        if (role == .conversion and !u.types.same(u.types.node(x.ty).a, u.types.node(ty).a)) continue;
        const constraint = u.funcOf(old).requires_tokens;
        // A friend with a constraint is another function for every instance of its class, [temp.friend].
        if (!constraint.empty() and x.b != (if (s.flags.friend) p.class else none) and isInInstance(u, if (x.b != none) x.b else p.class)) continue;
        if (!try written.same(p, .{ .range = constraint, .scope = x.inner }, .{ .range = part.requires_tokens, .scope = part.scope })) {
            if (!constraint.empty() and !part.requires_tokens.empty()) {
                several = similar != none;
                similar = old;
            }
            continue;
        }
        break;
    }
    // The header of a definition outside of the class can name the parameters otherwise.
    if (old == none and n.qualified and !several) old = similar;
    if (old != none) {
        const x = u.decl(old);
        try modules.again(u, old);
        // `int f();` says nothing about the parameters.
        var vague = false;
        var fresh = false;
        const said = u.types.node(x.ty).convention;
        const now = u.types.node(ty).convention;
        if (now == .usual and said != .usual) {
            if (u.options.c) ty = try u.types.withConvention(ty, said, false);
        } else if (now != said and @backingInt(now) > @backingInt(types.Convention.vectorcall)) return p.failAt(d.loc, "'{s}' was declared without this way to call it", name);
        if (u.options.c and x.ty != ty) {
            const results = old_c.compatible(p, u.types.node(x.ty).a, u.types.node(ty).a);
            if (results and !old_c.compatible(p, x.ty, ty)) return p.failAt(d.loc, "'{s}' was declared with other parameters", name);
            const o = u.funcOf(old);
            vague = u.list(part.params).len != o.nparams and old_c.isUnsaid(u, ty);
            fresh = u.list(part.params).len != o.nparams;
            // One with a body keeps the type it was written with.
            if (results and !o.reading and o.body == none and o.body_tokens.empty()) x.ty = old_c.fuller(p, x.ty, ty);
        }
        if (in_class) return p.failAt(d.loc, "'{s}' is declared twice in the class", name);
        if (!u.types.same(u.types.node(x.ty).a, u.types.node(ty).a) and role != .constructor and role != .destructor) {
            const waiting = check.hasAuto(p, u.types.node(ty).a) or u.funcOf(old).deduce_result or (u.options.c and old_c.compatible(p, u.types.node(x.ty).a, u.types.node(ty).a));
            if (!waiting) return p.failAt(d.loc, "'{s}' was declared with another result type", name);
        }
        const by_c = u.options.c and !x.flags.static;
        if (by_c) joinInline(p, old, s);
        const @"inline" = !by_c and (s.flags.@"inline" or s.flags.constexpr);
        if (@"inline" and !x.flags.@"inline" and u.memberOf(old) != null) u.funcOf(old).inline_later = true;
        x.flags.@"inline" = x.flags.@"inline" or @"inline";
        x.flags.constexpr = x.flags.constexpr or s.flags.constexpr;
        x.flags.weak = x.flags.weak or s.attributes.weak;
        x.flags.noreturn = x.flags.noreturn or s.attributes.noreturn;
        x.flags.used = x.flags.used or s.attributes.used;
        if (!s.flags.friend or n.qualified) x.flags.hidden = false;
        x.flags.always_inline = x.flags.always_inline or s.attributes.always_inline;
        x.flags.no_inline = x.flags.no_inline or s.attributes.no_inline;
        if (s.attributes.asm_name != none) x.asm_name = s.attributes.asm_name;
        try setLinkage(p, old, &s.attributes);
        const o = u.funcOf(old);
        const own_target = if (s.attributes.target != none) s.attributes.target else if (o.target == none) x86_vectors.regionOf(p) else none;
        if (own_target != none) {
            o.target = own_target;
            x.flags.no_inline = x.flags.no_inline or !x.flags.always_inline;
        }
        o.returns_retained = o.returns_retained or s.attributes.objc.returns_retained;
        if (o.reading or o.body != none or !o.body_tokens.empty()) {
            // The body names the parameters it was written with: a friend declaration in a class that is
            // completed in the middle of it, for one.
            const new = u.list(part.params);
            for (0..@min(new.len, o.nparams)) |k| {
                const y = u.decl(u.paramsOf(old)[k]);
                const z = u.decl(new[k]);
                if (z.init_tokens.empty() or !y.init_tokens.empty()) continue;
                y.init_tokens = z.init_tokens;
                y.init = z.init;
                y.b = if (z.b != none) z.b else part.scope;
            }
        } else if (!vague) {
            try adoptParameters(p, old, part, !fresh);
            try readConditions(p, old, &s.attributes, part.scope);
        }
        return old;
    }
    if (n.qualified and !n.global and detached == none) return p.failAt(d.loc, "'{s}' is not declared there with these parameters", name);
    if (n.global and detached == none) scope = unit.Unit.global;

    const wants = if (s.attributes.target != none) s.attributes.target else x86_vectors.regionOf(p);
    var flags = flagsOf(p, s);
    if (wants != none and !flags.always_inline) flags.no_inline = true;
    flags.access = access;
    flags.@"extern" = false;
    if (class == none and flags.static) flags.internal = true;
    if (class != none) {
        flags.c_linkage = false;
        // operator new and delete are static without saying so.
        if (role == .operator and (n.op == .kw_new or n.op == .kw_delete)) flags.static = true;
    }
    if (role == .literal) flags.c_linkage = false;
    // Apart from its calls it is a function like others.
    if (part.explicit_this) flags.static = true;
    if (flags.constexpr or flags.consteval) flags.@"inline" = true;
    // A friend declared here for the first time is found only by its arguments.
    flags.hidden = s.flags.friend;
    flags.friend = false;
    const own: unit.Decl = .{
        .kind = .function,
        .from = detached,
        .name = name,
        .loc = d.loc,
        .scope = scope,
        .ty = ty,
        .flags = flags,
        .b = if (s.flags.friend) p.class else none,
        .asm_name = s.attributes.asm_name,
        .abi_tag = s.attributes.abi_tag,
        .alignment = s.attributes.alignment,
    };
    const how: unit.Func = .{
        .role = role,
        .op = n.op,
        .array = n.array,
        .virtual = s.virtual,
        .explicit = s.explicit,
        .excluded = s.attributes.excluded,
        .target = wants,
        .explicit_this = part.explicit_this,
        .deduce_result = check.hasAuto(p, u.types.node(ty).a),
        .noexcept_tokens = part.noexcept_tokens,
        .requires_tokens = part.requires_tokens,
        .returns_retained = s.attributes.objc.returns_retained,
    };
    const f = if (detached != none) try newDetached(u, own, how) else try u.newFunction(own, how);
    if (isBorrowed(p, s) and p.at(.l_brace)) u.funcOf(f).borrowed = true;
    if (!s.explicit_condition.empty()) u.funcOf(f).explicit = try readCondition(p, s.explicit_condition);
    u.decl(f).inner = part.scope;
    try setLinkage(p, f, &s.attributes);
    try adoptParameters(p, f, part, false);
    try readConditions(p, f, &s.attributes, part.scope);
    if (!part.noexcept_tokens.empty() and p.unbound == 0) {
        if (!part.requires_tokens.empty() and p.isInstance()) {
            // Where its constraints do not hold it need not make sense: when somebody asks.
        } else if (p.open_classes != 0) {
            _ = try p.late.add(.{ .kind = .noexcept_spec, .decl = f });
        } else if (detached == none) try readNoexcept(p, f);
        // Of an instance only when somebody asks.
    }
    return f;
}

/// Whether class `c` is made from a template, or inside of one that is.
pub fn isInInstance(u: *const unit.Unit, c: u32) bool {
    if (c == none) return false;
    var s = u.decl(c).inner;
    if (u.decl(c).from != none) return true;
    while (s != none) : (s = u.scope(s).parent) if (u.scope(s).kind == .template and u.scope(s).first != none) return true;
    return false;
}

// ---- enable_if ----

/// The conditions of function `f`, which name its parameters.
fn readConditions(p: *Parser, f: u32, a: *const Attributes, scope: u32) Error!void {
    const u = p.u;
    const all = a.conditions[0..a.conditions_n];
    if (all.len == 0) return;
    if (p.unbound != 0 or isInInstance(u, u.memberOf(f) orelse none)) return p.failAt(u.decl(f).loc, "the attribute 'enable_if' is not supported in templates", none);
    var list: [3 * 6]u32 = undefined;
    for (all, 0..) |r, i| list[3 * i ..][0..3].* = .{ try elsewhere(p, r, scope, u32, condition), r.start, r.end };
    u.funcOf(f).conditions = try u.makeList(list[0 .. 3 * all.len]);
}
/// `x > 3, "x is too small"`
fn condition(p: *Parser) Error!u32 {
    const e = try check.toBool(p, try exprs.assignment(p));
    try p.expect(.comma);
    while (p.at(.string_lit) or p.at(.comma)) p.next();
    return e;
}
/// Functions that differ in them only are not the same.
fn sameConditions(p: *const Parser, f: u32, a: *const Attributes) bool {
    const old = p.u.list(p.u.funcOf(f).conditions);
    // Where there is only one of a name, it need not be said again.
    if (a.conditions_n == 0 and p.u.decl(f).flags.c_linkage) return true;
    if (old.len != 3 * @as(usize, a.conditions_n)) return false;
    for (a.conditions[0..a.conditions_n], 0..) |r, i| {
        if (!template.sameTokens(p, r, .{ .start = old[3 * i + 1], .end = old[3 * i + 2] })) return false;
    }
    return true;
}

fn newDetached(u: *unit.Unit, d: unit.Decl, f: unit.Func) Error!u32 {
    var y = d;
    y.x = try u.funcs.add(f);
    return u.declareUnnamed(y);
}

/// Constructors have one name in every class.
pub fn constructorName(p: *Parser) Error!Sym {
    return p.u.symbols.intern("{}");
}

/// Reads tokens elsewhere with `f(p)` and comes back. `this` and the class are the caller's to set.
pub fn elsewhere(p: *Parser, r: Range, scope: u32, comptime T: type, comptime f: fn (*Parser) Error!T) Error!T {
    const saved = p.*;
    const mark = p.u.stack.len;
    p.enterScope(scope);
    p.pos = r.start;
    p.unbound = 0;
    p.unevaluated = 0;
    p.lambda = none;
    p.detached = none;
    p.making = none;
    const x = f(p);
    const end = p.pos;
    p.* = saved;
    p.u.stack.len = mark;
    const y = try x;
    if (end != r.end) return p.failAt(p.u.tokens[@min(end, p.u.tokens.len - 1)].loc, "something else is expected here", none);
    return y;
}

fn conditionValue(p: *Parser) Error!bool {
    const e = try exprs.constantExpression(p);
    if (p.isDependentTree(e)) return false;
    return constant.truth(p, e);
}
pub fn readCondition(p: *Parser, r: Range) Error!bool {
    return elsewhere(p, r, p.scope, bool, conditionValue);
}

/// [temp.inst]: the initializer of a static member in the instance of a class template is only read
/// when the member is used, and has to be right only then.
pub fn needInitializer(p: *Parser, v: u32) Error!void {
    const u = p.u;
    const range = u.decl(v).init_tokens;
    if (u.decl(v).kind != .variable or range.empty()) return;
    // Who asks again while it is read finds none.
    u.decl(v).init_tokens = .{};
    if (p.depth >= Parser.max_depth) return p.failAt(u.decl(v).loc, "templates need each other too deeply", none);
    const saved = p.*;
    const mark = u.stack.len;
    const quiet = u.log.quiet;
    u.log.quiet = 0;
    defer {
        p.* = saved;
        u.stack.len = mark;
        u.log.quiet = quiet;
    }
    p.enterScope(u.decl(v).scope);
    p.who = v;
    p.depth += 1;
    p.class = u.memberOf(v).?;
    p.this_type = types.no_type;
    p.pos = range.start;
    p.unbound = 0;
    p.unevaluated = 0;
    p.lambda = none;
    p.function = none;
    p.detached = none;
    p.making = none;
    u.decl(v).flags.defined = false;
    try initializer(p, v);
    if (p.pos != range.end) return p.failAt(u.tokens[@min(p.pos, u.tokens.len - 1)].loc, "something else is expected here", none);
}

/// `noexcept(...)` of a function, now that its class is complete.
pub fn readNoexcept(p: *Parser, f: u32) Error!void {
    const u = p.u;
    const x = u.funcOf(f);
    if (x.noexcept_tokens.empty()) return;
    // Who asks again while it is read is told no.
    const range = x.noexcept_tokens;
    x.noexcept_tokens = .{};
    const saved = .{ p.this_type, p.class };
    defer {
        p.this_type = saved[0];
        p.class = saved[1];
    }
    const cv = u.types.node(u.decl(f).ty).cv;
    if (u.memberOf(f)) |c| {
        p.class = c;
        p.this_type = try u.types.pointer(try u.types.withCv(u.decl(c).ty, cv & 1 != 0, cv & 2 != 0));
    }
    const yes = try elsewhere(p, range, u.decl(f).inner, bool, conditionValue);
    var i = u.types.funcInfo(u.decl(f).ty);
    i.noexcept = yes;
    u.decl(f).ty = try u.types.func(u.types.node(u.decl(f).ty).a, u.types.params_of(u.decl(f).ty), i);
}

/// The parameters of a declarator become the function's. `again`: default arguments that were
/// given before stay, names are those of the newest declaration.
pub fn adoptParameters(p: *Parser, f: u32, part: FuncPart, again: bool) Error!void {
    const u = p.u;
    const x = u.funcOf(f);
    const new = u.list(part.params);
    if (again) for (new, u.paramsOf(f)) |a, b| {
        const y = u.decl(b);
        const z = u.decl(a);
        if (!y.init_tokens.empty() and z.init_tokens.empty()) {
            z.init_tokens = y.init_tokens;
            z.init = y.init;
            // It was written where the first declaration's names were seen.
            z.b = if (y.b != none) y.b else u.decl(f).inner;
        }
    };
    const s = u.scope(part.scope);
    s.kind = .function;
    s.decl = f;
    u.decl(f).inner = part.scope;
    x.params = part.params + 1;
    x.nparams = @intCast(new.len);
}

/// Declares a variable, or finds the declaration it repeats (`extern`, static members).
pub fn declareVariable(p: *Parser, s: *const Spec, d: Declarator) Error!u32 {
    const u = p.u;
    const n = &d.name;
    if (n.special != .plain or n.sym == none) return p.failAt(d.loc, "a name is expected here", none);
    // In C one of another file can be: only its address means something.
    if (u.types.kind(d.ty) == .void and !(u.options.c and s.flags.@"extern")) return p.failAt(d.loc, "the variable '{s}' cannot be void", n.sym);
    const detached = p.detached;
    p.detached = none;
    if (s.flags.@"extern" and !n.qualified and inBlock(p)) {
        // One of the namespace around, known here.
        const inner = p.scope;
        p.scope = u.namespaceAround(inner);
        defer p.scope = inner;
        const v = try declareVariable(p, s, d);
        _ = try u.declare(.{ .kind = .using_shadow, .name = n.sym, .loc = d.loc, .scope = inner, .a = v });
        return v;
    }
    const scope = if (n.scope != none) u.home(n.scope, n.sym) else if (detached != none) u.decl(detached).scope else p.scope;
    var old = if (detached != none) none else u.nextSame(u.named(scope, n.sym));
    while (old != none and u.decl(old).kind != .variable) old = u.nextSame(u.decl(old).next);
    const local = inBlock(p) and !n.qualified;
    if (old != none and !(local and !s.flags.@"extern")) {
        const x = u.decl(old);
        try modules.again(u, old);
        const grows = u.types.kind(x.ty) == .array and u.types.kind(d.ty) == .array and u.types.node(x.ty).flags.unknown and u.types.same(u.types.node(x.ty).a, u.types.node(d.ty).a);
        const again = if (s.flags.constexpr and u.types.kind(d.ty) != .auto) try u.types.withCv(d.ty, true, false) else d.ty;
        const same = u.options.c and old_c.compatible(p, x.ty, again);
        if (!u.types.same(x.ty, again) and !same and !grows and !(u.types.kind(d.ty) == .array and u.types.node(d.ty).flags.unknown) and u.types.kind(d.ty) != .auto) return p.failAt(d.loc, "'{s}' was declared with another type", n.sym);
        if (grows) x.ty = d.ty else if (same) x.ty = old_c.fuller(p, x.ty, again);
        x.loc = d.loc;
        // The definition of a static member, or of what `extern` announced.
        if (!s.flags.@"extern") x.flags.@"extern" = false;
        x.flags.@"inline" = x.flags.@"inline" or s.flags.@"inline";
        x.flags.constinit = x.flags.constinit or s.flags.constinit;
        // `static const T x;` in the class of T, a constant when it is defined behind it.
        x.flags.constexpr = x.flags.constexpr or s.flags.constexpr;
        x.alignment = @max(x.alignment, s.attributes.alignment);
        x.flags.weak = x.flags.weak or s.attributes.weak;
        x.flags.used = x.flags.used or s.attributes.used;
        try setLinkage(p, old, &s.attributes);
        const is_register = registers.isRegister(u, old);
        if (is_register != (s.register and s.attributes.asm_name != none)) return p.failAt(d.loc, "'{s}' is in a register in one declaration only", n.sym);
        if (is_register) x.flags.@"extern" = true;
        return old;
    }
    if (old != none) return p.failAt(d.loc, "'{s}' is declared twice", n.sym);
    if (n.qualified and !n.global and detached == none) return p.failAt(d.loc, "'{s}' is not declared there", n.sym);
    var ty = d.ty;
    // Its place in the frame is as good as any.
    if (local and !s.flags.static and !s.flags.thread_local and u.types.kind(ty) != .array) ty = ty.tight();
    if (s.flags.constexpr) ty = try u.types.withCv(ty, true, false);
    var flags = flagsOf(p, s);
    try vla.checkDeclared(p, ty, flags, local, d.loc);
    // const at namespace scope is static, unless it says otherwise.
    const cv = u.types.cvOf(ty);
    if (!local and !u.options.c and cv.is_const and !cv.is_volatile and !flags.@"extern" and !flags.@"inline" and u.scope(scope).kind != .class and !modules.sharesConstants(u)) flags.static = true;
    // That of C23 is another one in every file too.
    if (!local and u.options.c and s.flags.constexpr) flags.static = true;
    // A static member is as visible as its class.
    if (!local and flags.static and u.scope(scope).kind != .class) flags.internal = true;
    if (local) flags.c_linkage = false;
    if (local and flags.thread_local and !flags.@"extern") flags.static = true;
    var x: unit.Decl = .{
        .kind = .variable,
        .name = n.sym,
        .loc = d.loc,
        .scope = scope,
        .ty = ty,
        .flags = flags,
        .alignment = s.attributes.alignment,
        .asm_name = s.attributes.asm_name,
        .abi_tag = s.attributes.abi_tag,
    };
    const in_register = s.register and x.asm_name != none and !local;
    if (s.register and x.asm_name != none and local and flags.static) return p.failAt(d.loc, "a static variable is in no register", none);
    if (local and flags.static) x.b = try localNumber(p, n.sym);
    x.from = detached;
    const v = if (detached != none) try u.declareUnnamed(x) else try u.declare(x);
    try setLinkage(p, v, &s.attributes);
    if (in_register) try registers.declared(p, v);
    if (s.attributes.marks.byref or d.marks.byref) try blocks.declareByref(p, v, local);
    return v;
}

/// How many static variables named `name` the function has already: their names in the object file differ.
fn localNumber(p: *Parser, name: Sym) Error!u32 {
    const u = p.u;
    if (p.function == none) return 0;
    const f = u.decl(p.function).inner;
    var n: u32 = 0;
    // Declarations of this function's scopes are the newest.
    var d = u.decls.len;
    while (d > p.function) {
        d -= 1;
        const x = u.decl(d);
        if (x.kind != .variable or x.name != name or !x.flags.static) continue;
        var s = x.scope;
        while (s != none and s != f) s = u.scope(s).parent;
        if (s == f) n += 1;
    }
    return n;
}

/// `= x`, `(x, y)`, `{x, y}` or nothing after a variable.
pub fn initializer(p: *Parser, v: u32) Error!void {
    const u = p.u;
    const where = p.loc();
    var form: check.Form = .none;
    var e: u32 = none;
    switch (p.kind()) {
        .equal => {
            p.next();
            form = .copy;
            e = if (p.at(.l_brace)) try exprs.listFor(p, u.decl(v).ty) else try exprs.assignment(p);
        },
        .l_brace => {
            form = .direct;
            e = try exprs.listFor(p, u.decl(v).ty);
        },
        .l_paren => {
            form = .direct;
            p.next();
            const mark = u.stack.len;
            try exprs.expressionList(p, .r_paren);
            try p.expect(.r_paren);
            const l = try u.popList(mark);
            e = try p.over(.construct, where, u.list(l), .{ .op = .construct, .b = l, .ty = u.decl(v).ty });
        },
        else => {},
    }
    const d = u.decl(v);
    if (form == .none and d.flags.@"extern") return;
    if (u.mods != null) try modules.defines(u, v);
    // With a value it is the definition: `extern` only says that other files may see it.
    if (form != .none and !inBlock(p)) d.flags.@"extern" = false;
    if (registers.isRegister(u, v)) return p.failAt(where, "a register of the whole file is given no value here", none);
    if (u.options.c and !inBlock(p)) {
        // `int x;` defines it only when nothing else in the file does: `outside` says so.
        if (form == .none and d.flags.defined) return;
        if (form != .none and d.flags.defined and d.flags.outside) d.flags.defined = false;
        d.flags.outside = form == .none;
        if (form == .none and isOpen(u, d.ty)) {
            // `static const int a[];`: what follows says how large it is; an array that stays like
            // this has one element (module.sig).
            d.flags.defined = true;
            return;
        }
    }
    if (form == .none and u.memberOf(v) != null and p.class != none) return;
    if (form == .none and u.memberOf(v) != null and d.flags.static and d.flags.defined and !d.flags.outside) {
        // `const int A::n;`: the value stands in the class.
        d.flags.outside = true;
        return;
    }
    if (d.flags.defined) return p.failAt(where, "'{s}' is defined twice", d.name);
    if (p.isDependentTree(e) or u.types.isDependent(d.ty)) {
        d.init = e;
        return;
    }
    try check.initialize(p, v, form, e, where);
    u.decl(v).flags.defined = true;
    if (blocks.isByref(u, v)) try blocks.checkByref(p, v);
}

/// An array of unknown length, or a class whose members nobody has said yet.
fn isOpen(u: *const unit.Unit, ty: Type) bool {
    if (u.types.kind(ty) == .array and u.types.node(ty).flags.unknown and !u.types.isVariable(ty)) return true;
    const class = u.classType(ty) orelse return false;
    return !u.classOf(class).complete;
}

/// `auto [a, b] = x;`
fn structuredBinding(p: *Parser, s: *const Spec) Error!void {
    _ = try bindingFrom(p, s, none);
    return p.expect(.semi);
}

/// The hidden variable of a structured binding, whose names are declared here. `from`: what it is
/// initialized with in a loop over a range; otherwise an initializer follows.
pub fn bindingFrom(p: *Parser, s: *const Spec, from: u32) Error!u32 {
    const u = p.u;
    var ty = s.ty;
    if (p.eat(.amp)) ty = try u.types.lref(ty) else if (p.eat(.amp_amp)) ty = try u.types.rref(ty);
    const where = p.loc();
    p.next();
    const hidden = try u.declare(.{ .kind = .variable, .loc = where, .scope = p.scope, .ty = ty, .flags = flagsOf(p, s) });
    const mark = u.stack.len;
    defer u.stack.len = mark;
    while (true) {
        if (!p.at(.ident)) return p.fail("a name is expected here");
        // Seen only after the initializer.
        _ = try u.stack.addAll(&.{ p.token().sym, p.loc() });
        p.next();
        if (!p.eat(.comma)) break;
    }
    const n = (u.stack.len - mark) / 2;
    try p.expect(.r_square);
    if (from != none) {
        try check.initialize(p, hidden, .copy, from, where);
        u.decl(hidden).flags.defined = true;
    } else {
        if (!p.at(.equal) and !p.at(.l_brace) and !p.at(.l_paren)) return p.fail("a structured binding needs an initializer");
        try initializer(p, hidden);
    }
    try bindings.declare(p, hidden, mark, n);
    return hidden;
}
