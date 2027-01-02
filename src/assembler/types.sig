//! What goes into the assembler and what comes out of it.
//!
//! `Output` is a relocatable object in memory: sections, symbols and relocations as plain
//! slices. object.sig writes it as ELF, COFF or Mach-O; a compiler may fill one itself.

const std = @import("std");

/// `Invalid` and `Unsupported`: the diagnostic says where and why. `NoSpace`: the memory was too
/// small; nothing else is wrong, call again with more.
pub const Error = error{ Invalid, Unsupported, NoSpace };

pub const none: u32 = 0xffff_ffff;

pub const Arch = enum {
    x86_64,
    x86,
    aarch64,
    arm,
    thumb,
    riscv64,
    riscv32,
    s390x,
    mips,
    mipsel,
    mips64,
    mips64el,
    loongarch64,
    loongarch32,
    powerpc64,
    powerpc64le,
    powerpc,
    powerpcle,
    sparc64,
    /// SPARC of 32 bits, V8 and V8+.
    sparc,
    avr,
    m68k,
    /// eBPF and Solana's sBPF: `Target.bpf`.
    bpfel,
    bpfeb,
    /// Their format is called `elf` here; object.sig writes an object of WebAssembly.
    wasm32,
    wasm64,

    pub fn is64(a: Arch) bool {
        return switch (a) {
            .x86_64, .aarch64, .riscv64, .loongarch64, .s390x, .mips64, .mips64el, .powerpc64, .powerpc64le, .sparc64, .wasm64, .bpfel, .bpfeb => true,
            else => false,
        };
    }
    /// The most significant byte of a number comes first.
    pub fn isBig(a: Arch) bool {
        return a == .s390x or a == .mips or a == .mips64 or a == .powerpc64 or a == .powerpc or a.isSparc() or a == .m68k or a == .bpfeb;
    }
    pub fn isLoong(a: Arch) bool {
        return a == .loongarch64 or a == .loongarch32;
    }
    pub fn isSparc(a: Arch) bool {
        return a == .sparc64 or a == .sparc;
    }
    pub fn isPpc(a: Arch) bool {
        return switch (a) {
            .powerpc64, .powerpc64le, .powerpc, .powerpcle => true,
            else => false,
        };
    }
    pub fn isBpf(a: Arch) bool {
        return a == .bpfel or a == .bpfeb;
    }
    pub fn isWasm(a: Arch) bool {
        return a == .wasm32 or a == .wasm64;
    }
    pub fn isX86(a: Arch) bool {
        return a == .x86_64 or a == .x86;
    }
    pub fn isArm32(a: Arch) bool {
        return a == .arm or a == .thumb;
    }
    pub fn isMips(a: Arch) bool {
        return switch (a) {
            .mips, .mipsel, .mips64, .mips64el => true,
            else => false,
        };
    }
    pub fn isRiscv(a: Arch) bool {
        return a == .riscv64 or a == .riscv32;
    }
};
pub const Format = enum { elf, coff, macho };
pub const Target = struct {
    arch: Arch,
    format: Format,
    /// MIPS: release 6, whose words are other ones.
    release6: bool = false,
    /// LoongArch of 32 bits: without the feature 32s (LA32R).
    la32r: bool = false,
    /// 32-bit ARM: Thumb has only its short instructions (ARMv6 and ARMv6-M), or those and the
    /// few long ones of ARMv8-M baseline. `.cpu` and `.arch` in the source decide anew.
    thumb: enum { all, v6, v8m_base } = .all,
    /// SPARC of 32 bits: the object needs a V9 processor.
    v8plus: bool = false,
    /// BPF: the kernel's processor, or a version of Solana's, which is the number in the header.
    bpf: enum { kernel, sbpf0, sbpf1, sbpf2, sbpf3 } = .kernel,
    /// ARM, ARM64 and RISC-V whose data has the most significant byte first. Instructions of ARM64 and
    /// RISC-V stay as they are; those of ARM turn too, until a linker makes a program of them (BE8).
    big: bool = false,

    pub fn isBig(t: Target) bool {
        return t.big or t.arch.isBig();
    }
};

pub const Diag = struct {
    /// Line of the source, from 1; 0: none.
    line: u32 = 0,
    len: usize = 0,
    buf: [256]u8 = @splat(' '),

    pub fn message(d: *const Diag) []const u8 {
        return d.buf[0..d.len];
    }
    pub fn set(d: *Diag, line: u32, comptime fmt: []const u8, args: anytype) void {
        d.line = line;
        d.buf = @splat(' ');
        const s = std.fmt.bufPrint(&d.buf, fmt, args) catch {
            d.len = d.buf.len;
            return;
        };
        d.len = s.len;
    }
};

/// Finds the files of `.include` and `.incbin`. The bytes must stay until the output is used.
pub const Include = struct {
    context: *anyopaque,
    open: *const fn (context: *anyopaque, path: []const u8) ?[]const u8,
};

pub const Options = struct {
    target: Target,
    /// x86: start as after `.intel_syntax noprefix`.
    intel: bool = false,
    /// MIPS: start as after `.abicalls`. SPARC: `%hi(x)` and `%lo(x)` are those of its entry in the
    /// GOT, as GNU as reads them after -KPIC.
    pic: bool = false,
    include: ?Include = null,
};

pub const Binding = enum { local, global, weak, unique };
pub const Visibility = enum { default, internal, hidden, protected };
pub const Kind = enum { none, object, func, tls, ifunc, common };
pub const Place = enum {
    undefined,
    absolute,
    common,
    /// In `section`, at `value`.
    section,
};

pub const Section = struct {
    name: []const u8,
    /// Mach-O.
    segment: []const u8 = "",
    /// ELF: sh_type. Mach-O: the section type.
    kind: u32 = 0,
    /// ELF: sh_flags. COFF: characteristics without the alignment. Mach-O: attributes.
    flags: u64 = 0,
    entsize: u64 = 0,
    /// Mach-O symbol stubs: their size.
    stub_size: u32 = 0,
    alignment: u32 = 1,
    size: u64 = 0,
    /// `size` bytes, or empty when `nobits`.
    bytes: []const u8 = "",
    nobits: bool = false,
    /// ELF: the signature of the group. COFF: the COMDAT symbol.
    group: []const u8 = "",
    /// ELF: 1 when the group is a COMDAT. COFF: IMAGE_COMDAT_SELECT_*, 0 without.
    selection: u8 = 0,
    /// ELF: SHF_LINK_ORDER. COFF: the section this one follows.
    link: ?u32 = null,
    first_reloc: u32 = 0,
    reloc_count: u32 = 0,
};

pub const Symbol = struct {
    name: []const u8,
    place: Place = .undefined,
    section: u32 = none,
    value: u64 = 0,
    size: u64 = 0,
    binding: Binding = .local,
    kind: Kind = .none,
    visibility: Visibility = .default,
    /// A `.L` label that no relocation needs: leave it out of the symbol table.
    temporary: bool = false,
    /// Of a common symbol.
    alignment: u32 = 1,
    /// ELF st_other beyond the visibility (STO_AARCH64_VARIANT_PCS, ...). COFF: 1 for a weak
    /// symbol that only prevents a dependency.
    other: u8 = 0,
    /// Mach-O n_desc bits (N_WEAK_DEF, N_NO_DEAD_STRIP, ...).
    desc: u16 = 0,
    /// COFF storage class and type; 0: the usual ones.
    class: u8 = 0,
    coff_type: u16 = 0,
    /// COFF weak external: the symbol to take instead.
    fallback: ?u32 = null,
    /// ARM: a Thumb function; bit 0 of its address is set when linked.
    thumb: bool = false,
};

/// Relocations that ELF has no number for.
pub const Special = enum {
    none,
    /// COFF: offset in the section, 32 bits.
    secrel32,
    /// COFF: number of the section, 16 bits.
    secidx,
    /// COFF: address without the image base, 32 bits.
    imgrel32,
    /// COFF: index in the symbol table, 32 bits.
    symidx,
    /// Mach-O unwind tables: target - place, which is written into the bytes once the sections
    /// have addresses. Not a relocation in the file. `kind` is the number of bytes, 4 or 8.
    in_place,
    /// COFF ARM64: offset in the section, for `add` and for loads.
    secrel_lo12,
    secrel_hi12,
    secrel_ldst,
    /// Mach-O x86-64: thread-local variable descriptor, PC-relative.
    tlv,
    /// Mach-O ARM64: page of the variable's descriptor, and the offset in it.
    tlv_page,
    tlv_pageoff,
};

pub const Ref = union(enum) {
    /// No symbol: an absolute address.
    none,
    symbol: u32,
    /// The start of a section.
    section: u32,
};

pub const Reloc = struct {
    section: u32,
    offset: u64,
    /// The ELF number for this processor, whatever the format is.
    kind: u32,
    special: Special = .none,
    target: Ref,
    addend: i64 = 0,
    /// `target - minus`, for the formats that can do it.
    minus: ?u32 = null,
};

/// What only WebAssembly has: its functions have types, and are more than a place in a section.
pub const Wasm = struct {
    /// The bytes of value types.
    pub const Type = struct { params: []const u8, results: []const u8 };
    /// A body: the types of its locals, the instructions, the last `end`.
    pub const Func = struct { section: u32, start: u64, end: u64, type: u32 };
    pub const Kind = enum(u8) { data, func, global, table, tag };
    pub const Extra = struct {
        kind: Wasm.Kind = .data,
        /// Of functions and tags.
        type: u32 = none,
        /// Of globals and tables.
        val: u8 = 0,
        mutable: bool = true,
        import_module: []const u8 = "",
        import_name: []const u8 = "",
        export_name: []const u8 = "",
    };

    types: []const Wasm.Type = &.{},
    /// By section, then place.
    funcs: []const Func = &.{},
    /// One for each of `Output.symbols`.
    symbols: []const Extra = &.{},
};

pub const Output = struct {
    sections: []const Section = &.{},
    symbols: []const Symbol = &.{},
    /// Sorted by section, then offset.
    relocs: []const Reloc = &.{},
    /// ELF: e_flags. Mach-O: bit 0 is `.subsections_via_symbols`.
    flags: u32 = 0,
    /// Mach-O: platform, minimum version, SDK version, as in LC_BUILD_VERSION; 0: none given.
    platform: u32 = 0,
    min_version: u32 = 0,
    sdk_version: u32 = 0,
    /// `.file` of the source.
    file: []const u8 = "",
    wasm: Wasm = .{},

    pub fn relocsOf(o: *const Output, section: u32) []const Reloc {
        const s = &o.sections[section];
        return o.relocs[s.first_reloc..][0..s.reloc_count];
    }
    pub fn find(o: *const Output, name: []const u8) ?*const Symbol {
        for (o.symbols) |*s| if (std.mem.eql(u8, s.name, name)) return s;
        return null;
    }
};

/// Memory given by the caller, handed out from the start.
pub const Arena = struct {
    buf: []align(16) u8,
    end: usize = 0,

    pub fn alloc(a: *Arena, comptime T: type, n: usize) error{NoSpace}![]T {
        const start = std.mem.alignForward(usize, a.end, @alignOf(T));
        const size = std.math.mul(usize, n, @sizeOf(T)) catch return error.NoSpace;
        if (start > a.buf.len or size > a.buf.len - start) return error.NoSpace;
        a.end = start + size;
        const p: [*]T = @ptrCast(@alignCast(a.buf.ptr + start));
        return p[0..n];
    }
    pub fn dupe(a: *Arena, s: []const u8) error{NoSpace}![]const u8 {
        const m = try a.alloc(u8, s.len);
        @memcpy(m, s);
        return m;
    }
};

/// A list that grows inside an arena and never moves its elements.
pub fn Pool(comptime T: type, comptime first_log2: u5) type {
    return struct {
        chunks: [28][*]T = undefined,
        len: u32 = 0,

        const Self = @This();
        const first: u32 = 1 << first_log2;
        const Where = struct { chunk: u5, at: u32 };

        fn where(i: u32) Where {
            const x = i + first;
            const top: u5 = @intCast(31 - @clz(x));
            return .{ .chunk = top - first_log2, .at = x - (@as(u32, 1) << top) };
        }
        pub fn at(p: *const Self, i: u32) *T {
            const w = where(i);
            return &p.chunks[w.chunk][w.at];
        }
        pub fn add(p: *Self, arena: *Arena, v: T) error{NoSpace}!u32 {
            if (p.len >= (1 << 27)) return error.NoSpace;
            const w = where(p.len);
            if (w.at == 0) p.chunks[w.chunk] = (try arena.alloc(T, @as(usize, first) << w.chunk)).ptr;
            p.chunks[w.chunk][w.at] = v;
            p.len += 1;
            return p.len - 1;
        }
    };
}

test "pool" {
    var mem: [4096]u8 align(16) = undefined;
    var arena: Arena = .{ .buf = &mem };
    var p: Pool(u32, 2) = .{};
    for (0..300) |i| try std.testing.expectEqual(@as(u32, @intCast(i)), try p.add(&arena, @intCast(i * 7)));
    for (0..300) |i| try std.testing.expectEqual(@as(u32, @intCast(i * 7)), p.at(@intCast(i)).*);
    while (true) _ = p.add(&arena, 1) catch break;
    try std.testing.expect(p.len > 400);
}
