//! The directives of GNU as and of Apple's assembler. Unwind tables are in cfi.sig, line numbers
//! in lines.sig.

const std = @import("std");
const types = @import("types.sig");
const core = @import("core.sig");
const cfi = @import("cfi.sig");
const lines = @import("lines.sig");
const codeview = @import("codeview.sig");
const x86 = @import("x86.sig");
const powerpc = @import("powerpc.sig");

const Asm = core.Asm;
const Lex = core.Lex;
const Source = core.Source;
const Error = types.Error;
const none = types.none;
const eql = std.mem.eql;
const startsWith = std.mem.startsWith;

const D = enum {
    // sections
    section,
    pushsection,
    popsection,
    previous,
    subsection,
    text,
    data,
    bss,
    rodata,
    tdata,
    tbss,
    linkonce,
    // symbols
    globl,
    weak,
    local,
    hidden,
    internal,
    protected,
    private_extern,
    weak_definition,
    weak_reference,
    weak_def_can_be_hidden,
    weak_anti_dep,
    weakref,
    no_dead_strip,
    alt_entry,
    lazy_reference,
    type,
    size,
    comm,
    lcomm,
    zerofill,
    set,
    equiv,
    symver,
    desc,
    // COFF
    def,
    endef,
    scl,
    secrel32,
    secidx,
    rva,
    symidx,
    // data
    byte,
    short,
    word,
    address,
    long,
    quad,
    octa,
    ascii,
    asciz,
    string16,
    string32,
    float,
    double,
    tfloat,
    uleb128,
    sleb128,
    incbin,
    // space
    @"align",
    balign,
    balignw,
    balignl,
    p2align,
    p2alignw,
    p2alignl,
    skip,
    zero,
    fill,
    org,
    nops,
    nop,
    dcb_b,
    dcb_w,
    dcb_l,
    // macros
    macro,
    endm,
    purgem,
    exitm,
    rept,
    irp,
    irpc,
    endr,
    include,
    altmacro,
    noaltmacro,
    // others
    file,
    loc,
    ident,
    version,
    reloc,
    subsections_via_symbols,
    build_version,
    version_min,
    ltorg,
    end,
    err,
    @"error",
    ignore,
    code16,
    code32,
    code64,
    intel_syntax,
    att_syntax,
    // Apple's sections
    m_const,
    m_const_data,
    m_static_const,
    m_static_data,
    m_cstring,
    m_literal4,
    m_literal8,
    m_literal16,
    m_mod_init_func,
    m_mod_term_func,
    m_tlv,
    m_thread_init_func,
};

const table = std.StaticStringMap(D).initComptime(.{
    .{ ".section", .section },
    .{ ".pushsection", .pushsection },
    .{ ".popsection", .popsection },
    .{ ".previous", .previous },
    .{ ".subsection", .subsection },
    .{ ".text", .text },
    .{ ".data", .data },
    .{ ".bss", .bss },
    .{ ".rodata", .rodata },
    .{ ".tdata", .tdata },
    .{ ".tbss", .tbss },
    .{ ".linkonce", .linkonce },
    .{ ".globl", .globl },
    .{ ".global", .globl },
    .{ ".weak", .weak },
    .{ ".local", .local },
    .{ ".hidden", .hidden },
    .{ ".internal", .internal },
    .{ ".protected", .protected },
    .{ ".private_extern", .private_extern },
    .{ ".weak_definition", .weak_definition },
    .{ ".weak_reference", .weak_reference },
    .{ ".weak_def_can_be_hidden", .weak_def_can_be_hidden },
    .{ ".weak_anti_dep", .weak_anti_dep },
    .{ ".weakref", .weakref },
    .{ ".no_dead_strip", .no_dead_strip },
    .{ ".alt_entry", .alt_entry },
    .{ ".lazy_reference", .lazy_reference },
    .{ ".reference", .lazy_reference },
    .{ ".type", .type },
    .{ ".size", .size },
    .{ ".comm", .comm },
    .{ ".common", .comm },
    .{ ".lcomm", .lcomm },
    .{ ".zerofill", .zerofill },
    .{ ".set", .set },
    .{ ".equ", .set },
    .{ ".equiv", .equiv },
    .{ ".eqv", .equiv },
    .{ ".symver", .symver },
    .{ ".desc", .desc },
    .{ ".def", .def },
    .{ ".endef", .endef },
    .{ ".scl", .scl },
    .{ ".secrel32", .secrel32 },
    .{ ".secidx", .secidx },
    .{ ".rva", .rva },
    .{ ".symidx", .symidx },
    .{ ".byte", .byte },
    .{ ".1byte", .byte },
    .{ ".dc.b", .byte },
    .{ ".short", .short },
    .{ ".hword", .short },
    .{ ".half", .short },
    .{ ".value", .short },
    .{ ".2byte", .short },
    .{ ".dc.w", .short },
    .{ ".word", .word },
    .{ ".dc.a", .address },
    .{ ".long", .long },
    .{ ".int", .long },
    .{ ".4byte", .long },
    .{ ".dc.l", .long },
    .{ ".quad", .quad },
    .{ ".8byte", .quad },
    .{ ".xword", .quad },
    .{ ".dword", .quad },
    // LLVM's names for WebAssembly.
    .{ ".int8", .byte },
    .{ ".int16", .short },
    .{ ".int32", .long },
    .{ ".int64", .quad },
    .{ ".octa", .octa },
    .{ ".16byte", .octa },
    .{ ".ascii", .ascii },
    .{ ".asciz", .asciz },
    .{ ".string", .asciz },
    .{ ".string8", .asciz },
    .{ ".string16", .string16 },
    .{ ".string32", .string32 },
    .{ ".float", .float },
    .{ ".single", .float },
    .{ ".dc.s", .float },
    .{ ".double", .double },
    .{ ".dc.d", .double },
    .{ ".tfloat", .tfloat },
    .{ ".uleb128", .uleb128 },
    .{ ".sleb128", .sleb128 },
    .{ ".incbin", .incbin },
    .{ ".align", .@"align" },
    .{ ".balign", .balign },
    .{ ".balignw", .balignw },
    .{ ".balignl", .balignl },
    .{ ".p2align", .p2align },
    .{ ".p2alignw", .p2alignw },
    .{ ".p2alignl", .p2alignl },
    .{ ".skip", .skip },
    .{ ".space", .skip },
    .{ ".zero", .zero },
    .{ ".fill", .fill },
    .{ ".org", .org },
    .{ ".nops", .nops },
    .{ ".nop", .nop },
    .{ ".dcb.b", .dcb_b },
    .{ ".dcb.w", .dcb_w },
    .{ ".dcb.l", .dcb_l },
    .{ ".macro", .macro },
    .{ ".endm", .endm },
    .{ ".endmacro", .endm },
    .{ ".purgem", .purgem },
    .{ ".exitm", .exitm },
    .{ ".rept", .rept },
    .{ ".rep", .rept },
    .{ ".irp", .irp },
    .{ ".irpc", .irpc },
    .{ ".endr", .endr },
    .{ ".include", .include },
    .{ ".altmacro", .altmacro },
    .{ ".noaltmacro", .noaltmacro },
    .{ ".file", .file },
    .{ ".loc", .loc },
    .{ ".ident", .ident },
    .{ ".version", .version },
    .{ ".reloc", .reloc },
    .{ ".subsections_via_symbols", .subsections_via_symbols },
    .{ ".build_version", .build_version },
    .{ ".macosx_version_min", .version_min },
    .{ ".ios_version_min", .version_min },
    .{ ".tvos_version_min", .version_min },
    .{ ".watchos_version_min", .version_min },
    .{ ".ltorg", .ltorg },
    .{ ".pool", .ltorg },
    .{ ".end", .end },
    .{ ".err", .err },
    .{ ".error", .@"error" },
    .{ ".code16", .code16 },
    .{ ".code16gcc", .code16 },
    .{ ".code32", .code32 },
    .{ ".code64", .code64 },
    .{ ".intel_syntax", .intel_syntax },
    .{ ".att_syntax", .att_syntax },
    .{ ".const", .m_const },
    .{ ".const_data", .m_const_data },
    .{ ".static_const", .m_static_const },
    .{ ".static_data", .m_static_data },
    .{ ".cstring", .m_cstring },
    .{ ".literal4", .m_literal4 },
    .{ ".literal8", .m_literal8 },
    .{ ".literal16", .m_literal16 },
    .{ ".mod_init_func", .m_mod_init_func },
    .{ ".mod_term_func", .m_mod_term_func },
    .{ ".tlv", .m_tlv },
    .{ ".thread_init_func", .m_thread_init_func },
    // Listings and hints: nothing in the object depends on them.
    .{ ".title", .ignore },
    .{ ".sbttl", .ignore },
    .{ ".list", .ignore },
    .{ ".nolist", .ignore },
    .{ ".psize", .ignore },
    .{ ".eject", .ignore },
    .{ ".print", .ignore },
    .{ ".warning", .ignore },
    .{ ".addrsig", .ignore },
    .{ ".addrsig_sym", .ignore },
    .{ ".cg_profile", .ignore },
    .{ ".data_region", .ignore },
    .{ ".end_data_region", .ignore },
    .{ ".linker_optimization_hint", .ignore },
    .{ ".loh", .ignore },
    .{ ".gnu_attribute", .ignore },
    .{ ".ln", .ignore },
});

pub fn start(a: *Asm) Error!void {
    const i = try a.findSection(named(a, .text), 0);
    // Before the first section there is none to go back to.
    _ = try a.chains.add(&a.arena, .{ .section = i, .number = 0 });
    a.sections.at(i).chain = 0;
    a.cur = 0;
    a.previous = 0;
}

/// False when the directive is not one of these.
pub fn run(a: *Asm, s: *Source, w: []const u8, l: *Lex) Error!bool {
    if (startsWith(u8, w, ".cfi_")) {
        try cfi.directive(a, w, l);
        return true;
    }
    if (startsWith(u8, w, ".seh_")) {
        try cfi.sehDirective(a, w, l);
        return true;
    }
    if (startsWith(u8, w, ".cv_")) return codeview.directive(a, w, l);
    const d = table.get(w) orelse return false;
    switch (d) {
        .section => try section(a, l),
        .pushsection => {
            try push(a);
            try section(a, l);
        },
        .popsection => {
            if (a.stack_len == 0) return a.fail(".popsection without .pushsection", .{});
            a.stack_len -= 1;
            a.cur = a.stack[a.stack_len][0];
            a.previous = a.stack[a.stack_len][1];
        },
        .previous => {
            const p = a.previous;
            a.previous = a.cur;
            a.cur = p;
        },
        .subsection => try a.enterSection(a.chains.at(a.cur).section, if (l.done()) 0 else try a.absolute(l)),
        .text, .data, .bss, .rodata, .tdata, .m_const, .m_const_data, .m_static_const, .m_static_data, .m_cstring, .m_literal4, .m_literal8, .m_literal16, .m_mod_init_func, .m_mod_term_func, .m_tlv, .m_thread_init_func => {
            const n = if (l.done()) 0 else try a.absolute(l);
            try a.enterSection(try a.findSection(named(a, d), 0), n);
        },
        .tbss => if (a.macho()) {
            // .tbss symbol, size, align
            const nm = try a.name(l);
            if (!l.eat(',')) return a.fail(".tbss needs a size", .{});
            const size = try a.absolute(l);
            const p = if (l.eat(',')) try a.absolute(l) else 0;
            try zeroSymbol(a, .{ .name = "__thread_bss", .segment = "__DATA", .kind = 0x12, .nobits = true }, nm, size, p);
        } else {
            const n = if (l.done()) 0 else try a.absolute(l);
            try a.enterSection(try a.findSection(named(a, d), 0), n);
        },
        .linkonce => {
            const o = &a.section().out;
            o.selection = 2;
            if (!l.done()) o.selection = selection(l.word()) orelse return a.fail("unknown kind of .linkonce", .{});
            o.flags |= 0x1000;
        },

        .globl, .weak, .local, .hidden, .internal, .protected, .private_extern, .weak_definition, .weak_reference, .weak_def_can_be_hidden, .no_dead_strip, .alt_entry, .lazy_reference, .weak_anti_dep => while (true) {
            const i = try a.symbol(try a.name(l));
            const y = a.symbols.at(i);
            y.known = true;
            switch (d) {
                .globl => {
                    if (y.binding != .weak) y.binding = .global;
                    y.binding_set = true;
                },
                .weak, .weak_anti_dep => {
                    y.binding = .weak;
                    y.binding_set = true;
                    if (a.macho()) y.desc |= if (y.state == .undefined) 0x40 else 0x80;
                    if (a.coff()) y.other = @intFromBool(d == .weak_anti_dep);
                },
                .local => {
                    y.binding = .local;
                    y.binding_set = false;
                    // `.local x` before `.comm x`
                    y.class = if (a.elf()) 0xff else y.class;
                },
                .hidden => y.visibility = .hidden,
                .internal => y.visibility = .internal,
                .protected => y.visibility = .protected,
                .private_extern => {
                    y.visibility = .hidden;
                    if (y.binding == .local) y.binding = .global;
                    y.binding_set = true;
                },
                .weak_definition => {
                    y.desc |= 0x80;
                    y.binding = .weak;
                    y.binding_set = true;
                },
                .weak_def_can_be_hidden => {
                    y.desc |= 0x80 | 0x40;
                    y.binding = .weak;
                    y.binding_set = true;
                },
                .weak_reference => {
                    y.desc |= 0x40;
                    y.binding = .weak;
                    y.binding_set = true;
                },
                .no_dead_strip => y.desc |= 0x20,
                .alt_entry => y.desc |= 0x200,
                .lazy_reference => y.needed = true,
                else => {},
            }
            if (!l.eat(',')) break;
        },
        .weakref => {
            const x = try a.symbol(try a.name(l));
            if (!l.eat(',')) return a.fail(".weakref needs two names", .{});
            const t = try a.symbol(try a.name(l));
            const y = a.symbols.at(x);
            if (y.state != .undefined) return a.fail("'{s}' is already defined", .{y.name});
            y.state = .value;
            y.weakref = true;
            y.expr = try a.refer(t);
            const z = a.symbols.at(t);
            if (!z.known) {
                z.binding = .weak;
                z.binding_set = false;
            }
        },
        .type => try symbolType(a, l),
        .size => {
            const i = try a.symbol(try a.name(l));
            _ = l.eat(',');
            a.symbols.at(i).size_expr = try a.expr(l);
        },
        .comm => {
            const i = try a.symbol(try a.name(l));
            _ = l.eat(',');
            const size = try a.absolute(l);
            const y = a.symbols.at(i);
            if (size < 0) return a.fail("{d} is no size", .{size});
            var alignment: i64 = 1;
            if (l.eat(',')) {
                alignment = try a.absolute(l);
                if (!a.elf()) alignment = try power(a, alignment);
            }
            if (alignment <= 0 or alignment > (1 << 31) or !std.math.isPowerOfTwo(@as(u64, @intCast(alignment)))) return a.fail("{d} is no alignment", .{alignment});
            if (y.class == 0xff) return localCommon(a, i, size, alignment);
            if (y.state != .undefined and y.state != .common) return a.fail("'{s}' is already defined", .{y.name});
            y.state = .common;
            y.known = true;
            if (y.binding == .local) y.binding = .global;
            if (y.kind == .none) y.kind = .object;
            y.size = @max(y.size, @as(u64, @intCast(size)));
            y.alignment = @max(y.alignment, @as(u32, @intCast(alignment)));
        },
        .lcomm => {
            const nm = try a.name(l);
            _ = l.eat(',');
            const size = try a.absolute(l);
            var alignment: i64 = if (l.eat(',')) try a.absolute(l) else if (a.elf()) (if (size >= 16) 16 else if (size >= 8) 8 else if (size >= 4) 4 else 1) else 0;
            if (a.macho()) return zeroSymbolDone(a, .{ .name = "__bss", .segment = "__DATA", .kind = 1, .nobits = true }, nm, size, alignment);
            if (a.coff() and alignment != 0) alignment = try power(a, alignment);
            _ = try localCommon(a, try a.symbol(nm), size, @max(alignment, 1));
        },
        .zerofill => {
            // .zerofill segment, section[, symbol, size[, align]]
            const seg = l.word();
            if (!l.eat(',')) return a.fail(".zerofill needs a section", .{});
            const sec = l.word();
            const want: types.Section = .{ .name = sec, .segment = seg, .kind = if (eql(u8, sec, "__thread_bss")) 0x12 else 1, .nobits = true };
            if (!l.eat(',')) {
                _ = try a.findSection(want, 0);
                return true;
            }
            const nm = try a.name(l);
            if (!l.eat(',')) return a.fail(".zerofill needs a size", .{});
            const size = try a.absolute(l);
            const p = if (l.eat(',')) try a.absolute(l) else 0;
            try zeroSymbol(a, want, nm, size, p);
        },
        .set, .equiv => {
            const nm = try a.name(l);
            if (!l.eat(',')) return a.fail("{s} needs a name and a value", .{w});
            try assign(a, nm, l, if (d == .set) .set else .equiv);
        },
        .symver => {
            const i = try a.symbol(try a.name(l));
            if (!l.eat(',')) return a.fail(".symver needs two names", .{});
            l.skip();
            const from = l.i;
            while (l.i < l.s.len and l.s[l.i] != ',' and l.s[l.i] != ' ' and l.s[l.i] != '\t') l.i += 1;
            const nm = std.mem.trimEnd(u8, l.s[from..l.i], "\r");
            const p = std.mem.indexOfScalar(u8, nm, '@') orelse return a.fail(".symver: '{s}' has no version", .{nm});
            if (p == 0) return a.fail(".symver: '{s}' has no name", .{nm});
            const y = a.symbols.at(i);
            y.known = true;
            var keep = std.mem.indexOf(u8, nm, "@@@") == null;
            if (l.eat(',')) {
                const x = l.word();
                if (eql(u8, x, "remove")) keep = false else if (eql(u8, x, "local")) y.version_local = true else if (eql(u8, x, "hidden")) y.version_hidden = true else return a.fail(".symver: unknown '{s}'", .{x});
            }
            _ = try a.versions.add(&a.arena, .{ .sym = i, .name = nm, .keep = keep });
        },
        .desc => {
            const i = try a.symbol(try a.name(l));
            if (!l.eat(',')) return a.fail(".desc needs a number", .{});
            const v = try a.absolute(l);
            a.symbols.at(i).desc = @truncate(@as(u64, @bitCast(v)));
        },

        .def => {
            a.coff_def = try a.symbol(try a.name(l));
        },
        .endef => a.coff_def = none,
        .scl => {
            const v = try a.absolute(l);
            if (a.coff_def == none) return a.fail(".scl outside of .def", .{});
            const y = a.symbols.at(a.coff_def);
            if (v < 0 or v > 255) return a.fail("{d} is no storage class", .{v});
            y.class = @intCast(v);
        },
        .secrel32, .secidx, .rva, .symidx => while (true) {
            const e = try a.expr(l);
            const size: u32 = if (d == .secidx) 2 else 4;
            try a.int(0, size);
            try a.fixup(switch (d) {
                .secrel32 => .secrel32,
                .secidx => .secidx,
                .rva => .imgrel32,
                else => .symidx,
            }, size, e, 0, 0);
            if (!l.eat(',')) break;
        },

        .byte => try numbers(a, l, 1),
        .short => try numbers(a, l, 2),
        .word => try numbers(a, l, if (a.arch().isX86() or a.arch() == .s390x or a.arch() == .avr or a.arch() == .m68k or a.arch().isPpc()) 2 else 4),
        .long => try numbers(a, l, 4),
        .quad => try numbers(a, l, 8),
        // As wide as an address.
        .address => try numbers(a, l, if (a.arch().is64()) 8 else 4),
        .octa => while (!l.done()) {
            const neg = l.eat('-');
            const x = l.word();
            var v = std.fmt.parseInt(u128, x, 0) catch return a.fail("not a number: '{s}'", .{x});
            if (neg) v = 0 -% v;
            try a.int(@truncate(v), 8);
            try a.int(@truncate(v >> 64), 8);
            if (!l.eat(',')) break;
        },
        .ascii => try strings(a, l, false, 1),
        .asciz => try strings(a, l, true, 1),
        .string16 => try strings(a, l, true, 2),
        .string32 => try strings(a, l, true, 4),
        .float, .double, .tfloat => while (!l.done()) {
            const v = try float(a, l);
            switch (d) {
                .float => try a.int(@as(u32, @bitCast(@as(f32, @floatCast(v)))), 4),
                .double => try a.int(@as(u64, @bitCast(@as(f64, @floatCast(v)))), 8),
                else => {
                    const x: u80 = @bitCast(@as(f80, @floatCast(v)));
                    try a.int(@truncate(x), 8);
                    try a.int(@as(u16, @truncate(x >> 64)), 2);
                },
            }
            if (!l.eat(',')) break;
        },
        .uleb128, .sleb128 => while (true) {
            try a.lebExpr(try a.expr(l), d == .sleb128);
            if (!l.eat(',')) break;
        },
        .incbin => {
            var b = try open(a, l);
            if (l.eat(',')) {
                const skip = if (l.peek() == ',') 0 else try a.absolute(l);
                if (skip < 0 or skip > b.len) return a.fail("the file has only {d} bytes", .{b.len});
                b = b[@intCast(skip)..];
                if (l.eat(',')) {
                    const n = try a.absolute(l);
                    if (n < 0 or n > b.len) return a.fail("the file has only {d} bytes there", .{b.len});
                    b = b[0..@intCast(n)];
                }
            }
            try a.kept(b);
        },

        .@"align" => try alignment_(a, l, a.macho() or !(a.arch().isX86() or a.arch() == .s390x or a.arch().isSparc() or a.arch() == .m68k), 1),
        .balign => try alignment_(a, l, false, 1),
        .balignw => try alignment_(a, l, false, 2),
        .balignl => try alignment_(a, l, false, 4),
        .p2align => try alignment_(a, l, true, 1),
        .p2alignw => try alignment_(a, l, true, 2),
        .p2alignl => try alignment_(a, l, true, 4),
        .skip, .zero => {
            const n = try a.expr(l);
            const v = if (l.eat(',')) try a.absolute(l) else 0;
            try a.fillExpr(n, 1, @as(u64, @bitCast(v)) & 0xff);
        },
        .fill => {
            const n = try a.expr(l);
            const size = if (l.eat(',')) try a.absolute(l) else 1;
            const v = if (l.eat(',')) try a.absolute(l) else 0;
            if (size < 0) return a.fail("{d} is no size", .{size});
            // Elements have at most 8 bytes, and of the value only 4 count.
            const width: u8 = @intCast(@min(size, 8));
            if (width == 0) return true;
            try a.fillExpr(n, width, if (width > 4) @as(u32, @truncate(@as(u64, @bitCast(v)))) else @bitCast(v));
        },
        .org => {
            const e = try a.expr(l);
            const v = if (l.eat(',')) try a.absolute(l) else 0;
            try a.orgTo(e, @as(u64, @bitCast(v)) & 0xff);
        },
        .nops => {
            const n = try a.absolute(l);
            if (l.eat(',')) _ = try a.absolute(l);
            if (n < 0 or n > 4096 or !a.arch().isX86()) return a.unsupported(".nops {d} is not supported here", .{n});
            const b = try a.room(@intCast(n));
            x86.nops(b);
            a.advance(@intCast(n));
        },
        .nop => try a.instruction("nop", l),
        .dcb_b, .dcb_w, .dcb_l => {
            const n = try a.expr(l);
            const v = if (l.eat(',')) try a.absolute(l) else 0;
            try a.fillExpr(n, switch (d) {
                .dcb_b => 1,
                .dcb_w => 2,
                else => 4,
            }, @bitCast(v));
        },

        .macro => try a.defineMacro(s, l),
        .endm => return a.fail("{s} without .macro", .{w}),
        .endr => return a.fail(".endr without .rept or .irp", .{}),
        .purgem => while (true) {
            try a.purgeMacro(l.word());
            if (!l.eat(',')) break;
        },
        .exitm => {
            if (a.in_macro == 0) return a.fail(".exitm outside of a macro", .{});
            a.leave_macro = true;
            return true;
        },
        .rept, .irp, .irpc => {
            try repeat(a, s, l, d);
            return true;
        },
        .include => {
            const t = try open(a, l);
            const line = a.line;
            try a.run(t, false);
            a.line = line;
        },
        .altmacro => return a.unsupported(".altmacro is not supported", .{}),
        .noaltmacro => {},

        .file => try lines.file(a, l),
        .loc => try lines.loc(a, l),
        .ident => {
            var buf: [512]u8 = undefined;
            const t = try string(a, l, &buf);
            if (!a.elf()) return true;
            const old = .{ a.cur, a.previous };
            const i = try a.findSection(.{ .name = ".comment", .kind = 1, .flags = 0x30, .entsize = 1 }, 0);
            const fresh = a.sections.at(i).chain == none;
            try a.enterSection(i, 0);
            if (fresh) try a.int(0, 1);
            try a.bytes(t);
            try a.int(0, 1);
            a.cur = old[0];
            a.previous = old[1];
        },
        .version => {
            var buf: [512]u8 = undefined;
            const t = try string(a, l, &buf);
            if (!a.elf()) return true;
            const old = .{ a.cur, a.previous };
            try a.enterSection(try a.findSection(.{ .name = ".note", .kind = 7 }, 0), 0);
            try a.int(t.len + 1, 4);
            try a.int(0, 4);
            try a.int(1, 4);
            try a.bytes(t);
            try a.int(0, 1);
            try a.alignTo(4, 0, 1, 0);
            a.cur = old[0];
            a.previous = old[1];
        },
        .reloc => try reloc(a, l),
        .subsections_via_symbols => a.atoms = a.macho(),
        .build_version => {
            const p = l.word();
            a.platform = for (platforms) |x| {
                if (std.ascii.eqlIgnoreCase(x[0], p)) break x[1];
            } else return a.fail("unknown platform '{s}'", .{p});
            if (!l.eat(',')) return a.fail(".build_version needs a version", .{});
            a.min_version = try version(a, l);
            if (l.eatWord("sdk_version")) a.sdk_version = try version(a, l);
        },
        .version_min => {
            a.platform = switch (w[1]) {
                'm' => 1,
                'i' => 2,
                't' => 3,
                else => 4,
            };
            a.min_version = try version(a, l);
            if (l.eatWord("sdk_version")) a.sdk_version = try version(a, l);
        },
        .ltorg => try a.flushLiterals(),
        .end => a.ended = true,
        .err => return a.fail(".err", .{}),
        .@"error" => {
            var buf: [200]u8 = undefined;
            const t = if (l.done()) ".error" else try string(a, l, &buf);
            return a.fail("{s}", .{t});
        },
        .ignore => _ = l.rest(),

        .code16 => return a.unsupported("16-bit code is not supported", .{}),
        .code32, .code64 => {
            if (!a.arch().isX86()) return false;
            a.code32 = d == .code32;
        },
        .intel_syntax, .att_syntax => {
            if (!a.arch().isX86()) return false;
            a.intel = d == .intel_syntax;
            const x = l.word();
            a.prefix = if (x.len == 0) d == .att_syntax else eql(u8, x, "prefix");
            if (d == .att_syntax and !a.prefix) return a.unsupported(".att_syntax noprefix is not supported", .{});
        },
    }
    if (!l.done()) return a.fail("unexpected '{s}' after {s}", .{ l.rest(), w });
    return true;
}

const platforms = [_]struct { []const u8, u32 }{
    .{ "macos", 1 },           .{ "ios", 2 },               .{ "tvos", 3 },
    .{ "watchos", 4 },         .{ "bridgeos", 5 },          .{ "maccatalyst", 6 },
    .{ "macCatalyst", 6 },     .{ "iossimulator", 7 },      .{ "tvossimulator", 8 },
    .{ "watchossimulator", 9 }, .{ "driverkit", 10 },       .{ "xros", 11 },
    .{ "visionos", 11 },       .{ "xrossimulator", 12 },
};
fn version(a: *Asm, l: *Lex) Error!u32 {
    var v: u32 = 0;
    for ([_]u5{ 16, 8, 0 }) |sh| {
        const x = try a.absolute(l);
        if (x < 0 or x > (if (sh == 16) @as(i64, 0xffff) else 255)) return a.fail("{d} is no version", .{x});
        v |= @as(u32, @intCast(x)) << sh;
        if (!l.eat(',')) break;
    }
    return v;
}
fn power(a: *Asm, n: i64) Error!i64 {
    if (n < 0 or n > 31) return a.fail("2 to the power of {d} is no alignment", .{n});
    return @as(i64, 1) << @intCast(n);
}

// -------------------------------------------------------------------- sections

pub fn push(a: *Asm) Error!void {
    if (a.stack_len == a.stack.len) return a.fail("too many .pushsection", .{});
    a.stack[a.stack_len] = .{ a.cur, a.previous };
    a.stack_len += 1;
}

const code = 0x6000_0020;
const readonly = 0x4000_0040;
const writable = 0xc000_0040;
const uninit = 0xc000_0080;

fn mach(seg: []const u8, name: []const u8, kind: u32, flags: u64) types.Section {
    return .{ .name = name, .segment = seg, .kind = kind, .flags = flags };
}
/// The sections that have directives of their own.
fn named(a: *Asm, d: D) types.Section {
    switch (a.target.format) {
        .elf => return byName(switch (d) {
            .data => ".data",
            .bss => ".bss",
            .rodata => ".rodata",
            .tdata => ".tdata",
            .tbss => ".tbss",
            .m_const => ".rodata",
            else => ".text",
        }),
        .coff => return switch (d) {
            .data => .{ .name = ".data", .flags = writable },
            .bss => .{ .name = ".bss", .flags = uninit, .nobits = true },
            .rodata, .m_const => .{ .name = ".rdata", .flags = readonly },
            .tdata, .tbss => .{ .name = ".tls$", .flags = writable },
            else => .{ .name = ".text", .flags = code },
        },
        .macho => return switch (d) {
            .data => mach("__DATA", "__data", 0, 0),
            .bss => .{ .name = "__bss", .segment = "__DATA", .kind = 1, .nobits = true },
            .rodata, .m_const, .m_static_const => mach("__TEXT", if (d == .m_static_const) "__static_const" else "__const", 0, 0),
            .m_const_data => mach("__DATA", "__const", 0, 0),
            .m_static_data => mach("__DATA", "__static_data", 0, 0),
            .m_cstring => mach("__TEXT", "__cstring", 2, 0),
            .m_literal4 => mach("__TEXT", "__literal4", 3, 0),
            .m_literal8 => mach("__TEXT", "__literal8", 4, 0),
            .m_literal16 => mach("__TEXT", "__literal16", 14, 0),
            .m_mod_init_func => mach("__DATA", "__mod_init_func", 9, 0),
            .m_mod_term_func => mach("__DATA", "__mod_term_func", 10, 0),
            .tdata => mach("__DATA", "__thread_data", 0x11, 0),
            .m_tlv => mach("__DATA", "__thread_vars", 0x13, 0),
            .m_thread_init_func => mach("__DATA", "__thread_init", 0x15, 0),
            else => mach("__TEXT", "__text", 0, 0x8000_0000),
        },
    }
}

/// What an ELF section is by its name alone.
fn byName(name: []const u8) types.Section {
    const T = struct { []const u8, u32, u64 };
    const known = [_]T{
        .{ ".text", 1, 6 },            .{ ".init_array", 14, 3 },  .{ ".fini_array", 15, 3 },
        .{ ".preinit_array", 16, 3 },  .{ ".init", 1, 6 },         .{ ".fini", 1, 6 },
        .{ ".data", 1, 3 },            .{ ".data1", 1, 3 },        .{ ".bss", 8, 3 },
        .{ ".rodata", 1, 2 },          .{ ".rodata1", 1, 2 },      .{ ".tdata", 1, 0x403 },
        .{ ".tbss", 8, 0x403 },        .{ ".note", 7, 0 },         .{ ".eh_frame", 1, 2 },
        .{ ".ctors", 1, 3 },           .{ ".dtors", 1, 3 },        .{ ".gcc_except_table", 1, 2 },
        .{ ".ldata", 1, 0x1000_0003 }, .{ ".lbss", 8, 0x1000_0003 }, .{ ".lrodata", 1, 0x1000_0002 },
    };
    for (known) |k| {
        if (!startsWith(u8, name, k[0])) continue;
        if (name.len > k[0].len and name[k[0].len] != '.') continue;
        return .{ .name = name, .kind = k[1], .flags = k[2], .nobits = k[1] == 8 };
    }
    return .{ .name = name, .kind = 1, .flags = 0 };
}

fn sectionName(a: *Asm, l: *Lex) Error![]const u8 {
    if (l.peek() == '"') return a.name(l);
    const from = l.i;
    while (l.i < l.s.len) : (l.i += 1) switch (l.s[l.i]) {
        ',', ' ', '\t', '\r' => break,
        else => {},
    };
    if (l.i == from) return a.fail("the section needs a name", .{});
    return l.s[from..l.i];
}

fn section(a: *Asm, l: *Lex) Error!void {
    switch (a.target.format) {
        .elf => try elfSection(a, l),
        .coff => try coffSection(a, l),
        .macho => try machoSection(a, l),
    }
}

fn elfSection(a: *Asm, l: *Lex) Error!void {
    const name = try sectionName(a, l);
    var s = byName(name);
    var unique: u32 = 0;
    var link: u32 = none;
    if (!l.eat(',')) {
        // Known already: with what it had.
        const found = for (0..a.sections.len) |i| {
            const x = a.sections.at(@intCast(i));
            if (x.unique == 0 and x.out.group.len == 0 and eql(u8, x.out.name, name)) break @as(u32, @intCast(i));
        } else null;
        return a.enterSection(found orelse try a.findSection(s, 0), 0);
    }
    if (l.peek() != '"') {
        // .section name, subsection
        const n = try a.absolute(l);
        return a.enterSection(try a.findSection(s, 0), n);
    }
    l.i += 1;
    var merge = false;
    var group = false;
    var linked = false;
    var flags: u64 = 0;
    const from = l.i;
    while (l.i < l.s.len and l.s[l.i] != '"') l.i += 1;
    if (l.i >= l.s.len) return a.fail("missing '\"'", .{});
    const f = l.s[from..l.i];
    l.i += 1;
    if (f.len > 0 and f[0] >= '0' and f[0] <= '9') {
        flags = core.Asm.parseNumber(f) orelse return a.fail("not flags: '{s}'", .{f});
    } else for (f) |c| switch (c) {
        'a' => flags |= 2,
        'w' => flags |= 1,
        'x' => flags |= 4,
        'M' => {
            flags |= 0x10;
            merge = true;
        },
        'S' => flags |= 0x20,
        'T' => flags |= 0x400,
        'G' => {
            flags |= 0x200;
            group = true;
        },
        'o' => {
            flags |= 0x80;
            linked = true;
        },
        'R' => flags |= 0x20_0000,
        'e' => flags |= 0x8000_0000,
        'l' => flags |= 0x1000_0000,
        '?' => if (a.section().out.group.len > 0) {
            flags |= 0x200;
            s.group = a.section().out.group;
            s.selection = a.section().out.selection;
        },
        else => return a.fail("unknown section flag '{c}'", .{c}),
    };
    // LLVM has no flags there for what the name says: `.section .data.x,"",@`.
    const by_name = a.arch().isWasm() and flags & 7 == 0;
    s.flags = if (by_name) flags | wasmFlags(&s) else flags;
    if (l.eat(',')) blk: {
        const c = l.peek();
        if (c == '@' or c == '%' or c == '#') {
            l.i += 1;
            const t = l.word();
            if (t.len == 0 and a.arch().isWasm()) break :blk;
            s.kind = elfType(t) orelse return a.fail("unknown section type '{s}'", .{t});
        } else if (c == '"') {
            const t = try a.name(l);
            s.kind = elfType(t) orelse return a.fail("unknown section type '{s}'", .{t});
        } else {
            // No type: `,unique,3` or a group follows.
            l.i -= 1;
            while (l.i > 0 and l.s[l.i] != ',') l.i -= 1;
            break :blk;
        }
    }
    if (merge) {
        if (!l.eat(',')) return a.fail("a section with the flag M needs the size of its elements", .{});
        const n = try a.absolute(l);
        if (n <= 0) return a.fail("{d} is no size", .{n});
        s.entsize = @intCast(n);
    }
    if (group) {
        if (!l.eat(',')) return a.fail("a section with the flag G needs the name of its group", .{});
        s.group = try a.name(l);
        const save = l.i;
        if (l.eat(',')) {
            if (l.eatWord("comdat")) s.selection = 1 else l.i = save;
        }
    }
    if (linked) {
        if (!l.eat(',')) return a.fail("a section with the flag o needs a symbol", .{});
        if (l.peek() == '0' and !core.isIdent(l.at(1))) l.i += 1 else link = try a.symbol(try a.name(l));
    }
    if (l.eat(',')) {
        if (!l.eatWord("unique")) return a.fail("unexpected '{s}' after the section", .{l.rest()});
        if (!l.eat(',')) return a.fail("unique needs a number", .{});
        const n = try a.absolute(l);
        if (n < 0 or n > 0xffff_fff0) return a.fail("{d} is no section number", .{n});
        unique = @intCast(n + 1);
    }
    s.nobits = s.kind == 8;
    const i = try a.findSection(s, unique);
    const x = a.sections.at(i);
    // The first statement about a section decides, except that .text and its like begin without one.
    if (x.chain == none) {
        x.out.kind = s.kind;
        x.out.flags = s.flags;
        x.out.entsize = s.entsize;
        x.out.nobits = s.nobits;
    }
    if (link != none) x.link_symbol = link;
    if (linked and link == none) x.out.flags &= ~@as(u64, 0x80);
    try a.enterSection(i, 0);
}
fn wasmFlags(s: *const types.Section) u64 {
    if (s.flags != 0) return s.flags;
    for ([_][]const u8{ ".custom_section.", ".debug_", ".comment", ".note", ".sig_lto" }) |x| if (startsWith(u8, s.name, x)) return 0;
    return 3;
}
fn elfType(t: []const u8) ?u32 {
    const known = [_]struct { []const u8, u32 }{
        .{ "progbits", 1 },             .{ "nobits", 8 },               .{ "note", 7 },
        .{ "init_array", 14 },          .{ "fini_array", 15 },          .{ "preinit_array", 16 },
        .{ "unwind", 0x7000_0001 },     .{ "llvm_odrtab", 0x6fff_4c00 }, .{ "llvm_linker_options", 0x6fff_4c01 },
        .{ "llvm_call_graph_profile", 0x6fff_4c09 }, .{ "llvm_dependent_libraries", 0x6fff_4c04 }, .{ "llvm_sympart", 0x6fff_4c05 },
        .{ "llvm_bb_addr_map", 0x6fff_4c0a }, .{ "llvm_offloading", 0x6fff_4c0b }, .{ "llvm_lto", 0x6fff_4c0c },
    };
    for (known) |k| if (eql(u8, k[0], t)) return k[1];
    return @intCast(@min(core.Asm.parseNumber(t) orelse return null, 0xffff_ffff));
}

pub fn selection(w: []const u8) ?u8 {
    const known = [_]struct { []const u8, u8 }{
        .{ "one_only", 1 },      .{ "discard", 2 },     .{ "same_size", 3 },
        .{ "same_contents", 4 }, .{ "associative", 5 }, .{ "largest", 6 },
        .{ "newest", 7 },
    };
    for (known) |k| if (eql(u8, k[0], w)) return k[1];
    return null;
}

fn coffSection(a: *Asm, l: *Lex) Error!void {
    const name = try sectionName(a, l);
    const base = if (std.mem.indexOfScalar(u8, name, '$')) |p| name[0..p] else name;
    var s: types.Section = .{ .name = name, .flags = writable };
    if (eql(u8, base, ".text") or startsWith(u8, base, ".text.")) s.flags = code;
    if (eql(u8, base, ".rdata") or eql(u8, base, ".pdata") or eql(u8, base, ".xdata") or eql(u8, base, ".idata") or eql(u8, base, ".eh_frame")) s.flags = readonly;
    if (eql(u8, base, ".bss")) s.flags = uninit;
    if (startsWith(u8, base, ".debug_")) s.flags = 0x4200_0040;
    if (eql(u8, base, ".drectve")) s.flags = 0x0010_0a00;
    var link: u32 = none;
    if (l.eat(',')) {
        if (!l.eat('"')) return a.fail("the flags of a section stand in quotes", .{});
        var x = false;
        var init_ = false;
        var bss = false;
        var remove = false;
        var write = true;
        var read = true;
        var kept = false;
        var more: u64 = 0;
        while (l.i < l.s.len and l.s[l.i] != '"') : (l.i += 1) switch (l.s[l.i]) {
            'a' => {},
            'b' => bss = true,
            'd' => init_ = true,
            'n' => remove = true,
            'r' => {
                write = false;
                kept = false;
            },
            's' => {
                more |= 0x1000_0000;
                init_ = true;
                write = true;
                kept = true;
            },
            'w' => {
                write = true;
                kept = true;
            },
            'x' => {
                x = true;
                if (!kept) write = false;
            },
            'y' => {
                read = false;
                write = false;
            },
            'D' => more |= 0x0200_0000,
            'i' => more |= 0x0000_0200,
            else => return a.fail("unknown section flag '{c}'", .{l.s[l.i]}),
        };
        if (l.i >= l.s.len) return a.fail("missing '\"'", .{});
        l.i += 1;
        if (!x and !bss and !remove) init_ = true;
        if (x) more |= 0x2000_0020;
        if (init_ and !x) more |= 0x40;
        if (bss) more |= 0x80;
        if (remove) more |= 0x800;
        if (read) more |= 0x4000_0000;
        if (write) more |= 0x8000_0000;
        // What only debuggers read is never loaded.
        if (startsWith(u8, base, ".debug_")) more |= 0x0200_0000;
        s.flags = more;
        if (l.eat(',')) {
            const w = l.word();
            s.selection = selection(w) orelse return a.fail("unknown kind of COMDAT '{s}'", .{w});
            s.flags |= 0x1000;
            if (!l.eat(',')) return a.fail("a COMDAT section needs a symbol", .{});
            s.group = try a.name(l);
            if (s.selection == 5) link = try a.symbol(s.group);
        }
    }
    s.nobits = s.flags & 0x80 != 0;
    const i = try a.findSection(s, 0);
    if (link != none) a.sections.at(i).link_symbol = link;
    try a.enterSection(i, 0);
}

fn machoSection(a: *Asm, l: *Lex) Error!void {
    const kinds = [_]struct { []const u8, u32 }{
        .{ "regular", 0 },                    .{ "zerofill", 1 },
        .{ "cstring_literals", 2 },           .{ "4byte_literals", 3 },
        .{ "8byte_literals", 4 },             .{ "literal_pointers", 5 },
        .{ "non_lazy_symbol_pointers", 6 },   .{ "lazy_symbol_pointers", 7 },
        .{ "symbol_stubs", 8 },               .{ "mod_init_funcs", 9 },
        .{ "mod_term_funcs", 10 },            .{ "coalesced", 11 },
        .{ "interposing", 13 },               .{ "16byte_literals", 14 },
        .{ "thread_local_regular", 0x11 },    .{ "thread_local_zerofill", 0x12 },
        .{ "thread_local_variables", 0x13 },  .{ "thread_local_variable_pointers", 0x14 },
        .{ "thread_local_init_function_pointers", 0x15 }, .{ "init_func_offsets", 0x16 },
    };
    const attributes = [_]struct { []const u8, u32 }{
        .{ "pure_instructions", 0x8000_0000 },   .{ "no_toc", 0x4000_0000 },
        .{ "strip_static_syms", 0x2000_0000 },   .{ "no_dead_strip", 0x1000_0000 },
        .{ "live_support", 0x0800_0000 },        .{ "self_modifying_code", 0x0400_0000 },
        .{ "debug", 0x0200_0000 },               .{ "some_instructions", 0x400 },
        .{ "none", 0 },
    };
    const seg = try sectionName(a, l);
    if (!l.eat(',')) return a.fail("a Mach-O section has two names", .{});
    const name = try sectionName(a, l);
    if (seg.len > 16 or name.len > 16) return a.fail("a name of a Mach-O section has at most 16 characters", .{});
    var s = mach(seg, name, 0, 0);
    if (eql(u8, seg, "__TEXT") and eql(u8, name, "__text")) s.flags = 0x8000_0000;
    if (eql(u8, seg, "__DATA") and (eql(u8, name, "__bss") or eql(u8, name, "__common"))) s.kind = 1;
    var given = false;
    if (l.eat(',')) {
        given = true;
        const k = l.word();
        s.kind = for (kinds) |x| {
            if (eql(u8, x[0], k)) break x[1];
        } else return a.fail("unknown section type '{s}'", .{k});
        if (l.eat(',')) {
            s.flags = 0;
            while (true) {
                const w = l.word();
                s.flags |= for (attributes) |x| {
                    if (eql(u8, x[0], w)) break x[1];
                } else return a.fail("unknown section attribute '{s}'", .{w});
                if (!l.eat('+')) break;
            }
            if (l.eat(',')) {
                const n = try a.absolute(l);
                if (n < 0 or n > 0xffff) return a.fail("{d} is no size", .{n});
                s.stub_size = @intCast(n);
            }
        }
    }
    s.nobits = s.kind == 1 or s.kind == 0x12;
    const i = try a.findSection(s, 0);
    const x = a.sections.at(i);
    if (given and x.chain == none) {
        x.out.kind = s.kind;
        x.out.flags = s.flags;
        x.out.stub_size = s.stub_size;
        x.out.nobits = s.nobits;
    }
    try a.enterSection(i, 0);
}

/// Mach-O: a symbol with room in a section without contents. `p`: log2 of the alignment.
fn zeroSymbol(a: *Asm, want: types.Section, nm: []const u8, size: i64, p: i64) Error!void {
    const old = .{ a.cur, a.previous };
    try a.enterSection(try a.findSection(want, 0), 0);
    try a.alignTo(@intCast(try power(a, p)), 0, 1, 0);
    try a.defineLabel(nm);
    try a.fillExpr(try a.constant(size), 1, 0);
    a.cur = old[0];
    a.previous = old[1];
}
fn zeroSymbolDone(a: *Asm, want: types.Section, nm: []const u8, size: i64, p: i64) Error!bool {
    try zeroSymbol(a, want, nm, size, p);
    return true;
}
fn localCommon(a: *Asm, i: u32, size: i64, alignment: i64) Error!bool {
    const old = .{ a.cur, a.previous };
    try a.enterSection(try a.findSection(named(a, .bss), 0), 0);
    try a.alignTo(@intCast(alignment), 0, 1, 0);
    try a.defineHere(i);
    try a.fillExpr(try a.constant(size), 1, 0);
    a.cur = old[0];
    a.previous = old[1];
    const y = a.symbols.at(i);
    y.kind = .object;
    y.size = @intCast(@max(size, 0));
    y.class = 0;
    return true;
}

fn symbolType(a: *Asm, l: *Lex) Error!void {
    if (a.coff_def != none) {
        // .def x; .type 32; .endef
        const v = try a.absolute(l);
        a.symbols.at(a.coff_def).coff_type = @truncate(@as(u64, @bitCast(v)));
        return;
    }
    const i = try a.symbol(try a.name(l));
    _ = l.eat(',');
    const c = l.peek();
    if (c == '@' or c == '%' or c == '#') l.i += 1;
    const t = if (c == '"') try a.name(l) else l.word();
    const y = a.symbols.at(i);
    const known = [_]struct { []const u8, types.Kind }{
        .{ "function", .func },      .{ "STT_FUNC", .func },     .{ "object", .object },
        .{ "STT_OBJECT", .object },  .{ "tls_object", .tls },    .{ "STT_TLS", .tls },
        .{ "notype", .none },        .{ "STT_NOTYPE", .none },   .{ "common", .common },
        .{ "STT_COMMON", .common },  .{ "gnu_indirect_function", .ifunc }, .{ "STT_GNU_IFUNC", .ifunc },
        .{ "gnu_unique_object", .object },
    };
    for (known) |k| if (eql(u8, k[0], t)) {
        y.kind = k[1];
        if (eql(u8, t, "gnu_unique_object")) y.binding = .unique;
        return;
    };
    return a.fail("unknown type '{s}'", .{t});
}

pub const Assign = enum { set, equiv };
pub fn assign(a: *Asm, nm: []const u8, l: *Lex, how: Assign) Error!void {
    if (eql(u8, nm, ".")) {
        try a.orgTo(try a.expr(l), 0);
        if (!l.done()) return a.fail("unexpected '{s}'", .{l.rest()});
        return;
    }
    const e = try a.expr(l);
    if (!l.done()) return a.fail("unexpected '{s}'", .{l.rest()});
    var i = try a.symbol(nm);
    var y = a.symbols.at(i);
    if (y.state == .value and how == .set and y.changeable) {
        // Uses before this keep the old value.
        const old = y.*;
        y.old = true;
        i = try a.symbol(nm);
        y = a.symbols.at(i);
        const next = y.next;
        y.* = old;
        y.next = next;
        y.old = false;
        y.state = .undefined;
    }
    if (y.state != .undefined) return a.fail("'{s}' is already defined", .{nm});
    // Before `y` is a value: an expression with its own name must fail.
    y.state = .value;
    y.expr = e;
    y.known = true;
    y.changeable = how == .set;
    y.line = a.line;
}

// -------------------------------------------------------------------- data

fn numbers(a: *Asm, l: *Lex, size: u8) Error!void {
    if (l.done()) return;
    while (true) {
        // .word %pltpcrel(f)
        if (!a.arch().isX86() and l.peek() == '%') return a.unsupported("relocation operators with '%' are not supported in data", .{});
        const e = try a.expr(l);
        try a.data(if (a.arch().isPpc()) try powerpc.suffix(a, l, e) else e, size);
        if (!l.eat(',')) break;
    }
}

/// A string in quotes, with its escapes read.
pub fn string(a: *Asm, l: *Lex, buf: []u8) Error![]const u8 {
    var n: usize = 0;
    if (!l.eat('"')) return a.fail("expected a string", .{});
    while (true) {
        const c = try char(a, l) orelse return buf[0..n];
        if (n == buf.len) return a.fail("the string is too long", .{});
        buf[n] = c;
        n += 1;
    }
}
/// The next character of a string, null at its end.
fn char(a: *Asm, l: *Lex) Error!?u8 {
    if (l.i >= l.s.len) return a.fail("a string has no end", .{});
    const c = l.s[l.i];
    l.i += 1;
    if (c == '"') return null;
    if (c != '\\') return c;
    const d = l.at(0);
    l.i += 1;
    switch (d) {
        'b' => return 8,
        'f' => return 12,
        'n' => return '\n',
        'r' => return '\r',
        't' => return '\t',
        'v' => return 11,
        'x', 'X' => {
            var v: u8 = 0;
            var n: u32 = 0;
            while (std.fmt.charToDigit(l.at(0), 16)) |x| {
                v = (v << 4) | x;
                l.i += 1;
                n += 1;
            } else |_| {}
            if (n == 0) return a.fail("\\x without digits", .{});
            return v;
        },
        '0'...'7' => {
            var v: u32 = d - '0';
            var n: u32 = 1;
            while (n < 3 and l.at(0) >= '0' and l.at(0) <= '7') : (n += 1) {
                v = v * 8 + (l.at(0) - '0');
                l.i += 1;
            }
            return @truncate(v);
        },
        0 => return a.fail("a string has no end", .{}),
        else => return d,
    }
}
fn strings(a: *Asm, l: *Lex, zero: bool, width: u8) Error!void {
    if (l.done()) return;
    while (true) {
        if (l.peek() != '"') return a.fail("expected a string", .{});
        // Strings next to each other are one.
        while (l.eat('"')) {
            while (try char(a, l)) |c| try a.int(c, width);
        }
        if (zero) try a.int(0, width);
        if (!l.eat(',')) break;
    }
}
fn float(a: *Asm, l: *Lex) Error!f128 {
    l.skip();
    const from = l.i;
    while (l.i < l.s.len and l.s[l.i] != ',' and l.s[l.i] != ' ' and l.s[l.i] != '\t' and l.s[l.i] != '\r') l.i += 1;
    var t = l.s[from..l.i];
    // 0f1.5, 0d1.5
    if (t.len > 2 and t[0] == '0' and (t[1] == 'f' or t[1] == 'd' or t[1] == 'e' or t[1] == 'F' or t[1] == 'D')) t = t[2..];
    return std.fmt.parseFloat(f128, t) catch return a.fail("not a number: '{s}'", .{t});
}

fn alignment_(a: *Asm, l: *Lex, is_power: bool, width: u8) Error!void {
    if (l.done()) return a.alignTo(if (a.arch().isArm32()) 4 else 16, null, width, 0);
    var n = if (l.peek() == ',') 0 else try a.absolute(l);
    if (is_power) n = try power(a, n);
    if (n < 0) return a.fail("{d} is no alignment", .{n});
    var fill: ?u64 = null;
    var max: u32 = 0;
    if (l.eat(',')) {
        if (l.peek() != ',') fill = @bitCast(try a.absolute(l));
        if (l.eat(',')) {
            const m = try a.absolute(l);
            if (m < 0) return a.fail("{d} is no size", .{m});
            max = @intCast(@min(m, 0xffff_ffff));
        }
    }
    // 0x90 in x86 code asks for the usual instructions.
    if (fill) |x| if (width == 1 and x == 0x90 and a.arch().isX86() and a.isCode(a.section())) {
        fill = null;
    };
    try a.alignTo(@intCast(n), fill, width, max);
}

fn open(a: *Asm, l: *Lex) Error![]const u8 {
    var buf: [1024]u8 = undefined;
    const path = try string(a, l, &buf);
    const inc = a.opt.include orelse return a.unsupported("this assembly may not open the file '{s}'", .{path});
    return inc.open(inc.context, path) orelse return a.fail("the file '{s}' cannot be opened", .{path});
}

fn repeat(a: *Asm, s: *Source, l: *Lex, d: D) Error!void {
    const starts = &[_][]const u8{ ".rept", ".rep", ".irp", ".irpc" };
    if (d == .rept) {
        const n = try a.absolute(l);
        if (!l.done()) return a.fail("unexpected '{s}' after .rept", .{l.rest()});
        const body = try a.body(s, starts, ".endr");
        if (n < 0) return a.fail(".rept {d} times", .{n});
        for (0..@intCast(n)) |_| {
            try a.run(body, false);
            if (a.leave_macro or a.ended) return;
        }
        return;
    }
    const nm = l.word();
    if (nm.len == 0) return a.fail("a name is missing", .{});
    _ = l.eat(',');
    const text = l.rest();
    const body = try a.body(s, starts, ".endr");
    const params = [1]core.Param{.{ .name = nm }};
    if (d == .irpc) {
        const t = if (text.len >= 2 and text[0] == '"') text[1 .. text.len - 1] else text;
        for (0..t.len) |i| {
            try a.run(try a.substitute(body, &params, &.{t[i..][0..1]}, null), false);
            if (a.leave_macro or a.ended) return;
        }
        return;
    }
    var v: Lex = .{ .s = text };
    while (true) {
        const x = a.argument(&v);
        const t = if (x.len >= 2 and x[0] == '"' and x[x.len - 1] == '"') x[1 .. x.len - 1] else x;
        try a.run(try a.substitute(body, &params, &.{t}, null), false);
        if (a.leave_macro or a.ended) return;
        const comma = v.eat(',');
        if (v.done() and !comma) break;
        if (v.done()) break;
    }
}

fn reloc(a: *Asm, l: *Lex) Error!void {
    const at = try a.expr(l);
    if (!l.eat(',')) return a.fail(".reloc needs a kind", .{});
    const w = l.word();
    const kind: u32 = @import("reloc_names.sig").number(a.target, w) orelse blk: {
        const v = core.Asm.parseNumber(w) orelse return a.unsupported(".reloc does not know the name '{s}': use its number", .{w});
        break :blk @intCast(@min(v, 0xffff_ffff));
    };
    const e = if (l.eat(',')) try a.expr(l) else try a.constant(0);
    const v = try a.eval(at);
    var where: core.Loc = undefined;
    if (v.plus != none and v.minus == none and v.mod == .none) {
        where = a.locate(v.plus) orelse {
            // It comes later: `settlePlaces` looks for it.
            _ = try a.fixups.add(&a.arena, .{ .frag = a.section().chain, .at = 0, .kind = .raw, .aux32 = kind, .expr = e, .line = a.line, .place = at });
            return;
        };
        where.off +%= v.off;
    } else if (v.isConst()) {
        const c = a.section().chain;
        where = .{ .frag = a.chains.at(c).first, .off = v.off };
        if (where.frag == none) return a.fail(".reloc before the section has contents", .{});
    } else return a.fail(".reloc needs an offset", .{});
    if (where.off < 0 or where.off > 0xffff_ffff) return a.fail(".reloc outside of the section", .{});
    _ = try a.fixups.add(&a.arena, .{ .frag = where.frag, .at = @intCast(where.off), .kind = .raw, .aux32 = kind, .expr = e, .line = a.line });
}

// -------------------------------------------------------------------- conditions

/// `.if` and its family; anything else is skipped. `active`: this statement counts.
pub fn condition(a: *Asm, w: []const u8, l: *Lex, active: bool) Error!void {
    if (!startsWith(u8, w, ".if") and !startsWith(u8, w, ".else") and !eql(u8, w, ".endif")) return;
    if (eql(u8, w, ".endif")) {
        if (a.conds_len == 0) return a.fail(".endif without .if", .{});
        a.conds_len -= 1;
        return;
    }
    if (eql(u8, w, ".else") or eql(u8, w, ".elseif")) {
        if (a.conds_len == 0) return a.fail("{s} without .if", .{w});
        const c = &a.conds[a.conds_len - 1];
        if (c.seen_else) return a.fail("{s} after .else", .{w});
        if (eql(u8, w, ".else")) c.seen_else = true;
        if (!c.outer or c.taken) {
            c.active = false;
            _ = l.rest();
            return;
        }
        c.active = if (c.seen_else) true else (try a.absolute(l)) != 0;
        c.taken = c.active;
        return;
    }
    if (a.conds_len == a.conds.len) return a.fail(".if is nested too deeply", .{});
    var yes = false;
    if (active) yes = try holds(a, w[1..], l);
    a.conds[a.conds_len] = .{ .active = yes, .taken = yes, .outer = active };
    a.conds_len += 1;
}

fn holds(a: *Asm, w: []const u8, l: *Lex) Error!bool {
    if (eql(u8, w, "if") or eql(u8, w, "ifne")) return (try a.absolute(l)) != 0;
    if (eql(u8, w, "ifeq")) return (try a.absolute(l)) == 0;
    if (eql(u8, w, "ifgt")) return (try a.absolute(l)) > 0;
    if (eql(u8, w, "ifge")) return (try a.absolute(l)) >= 0;
    if (eql(u8, w, "iflt")) return (try a.absolute(l)) < 0;
    if (eql(u8, w, "ifle")) return (try a.absolute(l)) <= 0;
    if (eql(u8, w, "ifdef") or eql(u8, w, "ifndef") or eql(u8, w, "ifnotdef")) {
        const nm = try a.name(l);
        const defined = if (a.lookup(nm)) |i| a.symbols.at(i).state != .undefined else false;
        return defined == eql(u8, w, "ifdef");
    }
    if (eql(u8, w, "ifb")) return l.rest().len == 0;
    if (eql(u8, w, "ifnb")) return l.rest().len != 0;
    if (eql(u8, w, "ifc") or eql(u8, w, "ifnc")) {
        const t = l.rest();
        const p = std.mem.indexOfScalar(u8, t, ',') orelse return a.fail(".{s} needs two texts", .{w});
        const same = eql(u8, bare(t[0..p]), bare(t[p + 1 ..]));
        return same == eql(u8, w, "ifc");
    }
    if (eql(u8, w, "ifeqs") or eql(u8, w, "ifnes")) {
        var x: [512]u8 = undefined;
        var y: [512]u8 = undefined;
        const p = try string(a, l, &x);
        if (!l.eat(',')) return a.fail(".{s} needs two strings", .{w});
        const q = try string(a, l, &y);
        return eql(u8, p, q) == eql(u8, w, "ifeqs");
    }
    return a.unsupported("unknown condition '.{s}'", .{w});
}
fn bare(s: []const u8) []const u8 {
    const t = std.mem.trim(u8, s, " \t\r");
    return if (t.len >= 2 and t[0] == '\'' and t[t.len - 1] == '\'') t[1 .. t.len - 1] else t;
}
