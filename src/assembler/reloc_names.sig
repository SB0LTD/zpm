//! Names of relocations for `.reloc`: those that hand-written code asks for. Every other one can
//! be given by its number.

const std = @import("std");
const types = @import("types.sig");

const Name = struct { []const u8, u32 };

/// Those whose number does not depend on the processor are `BFD_RELOC_*`.
pub fn number(target: types.Target, w: []const u8) ?u32 {
    // Every processor has it as its first one.
    if (std.mem.endsWith(u8, w, "_NONE")) return 0;
    if (target.format != .elf) return null;
    const list: []const Name = switch (target.arch) {
        .x86_64 => &.{
            .{ "R_X86_64_64", 1 },            .{ "R_X86_64_PC32", 2 },           .{ "R_X86_64_PLT32", 4 },
            .{ "R_X86_64_GOTPCREL", 9 },      .{ "R_X86_64_32", 10 },            .{ "R_X86_64_32S", 11 },
            .{ "R_X86_64_16", 12 },           .{ "R_X86_64_PC16", 13 },          .{ "R_X86_64_8", 14 },
            .{ "R_X86_64_PC8", 15 },          .{ "R_X86_64_DTPMOD64", 16 },      .{ "R_X86_64_DTPOFF64", 17 },
            .{ "R_X86_64_TPOFF64", 18 },      .{ "R_X86_64_TLSGD", 19 },         .{ "R_X86_64_TLSLD", 20 },
            .{ "R_X86_64_DTPOFF32", 21 },     .{ "R_X86_64_GOTTPOFF", 22 },      .{ "R_X86_64_TPOFF32", 23 },
            .{ "R_X86_64_PC64", 24 },         .{ "R_X86_64_GOTPC32", 26 },       .{ "R_X86_64_GOTPCRELX", 41 },
            .{ "R_X86_64_REX_GOTPCRELX", 42 }, .{ "BFD_RELOC_64", 1 },           .{ "BFD_RELOC_32", 10 },
            .{ "BFD_RELOC_16", 12 },          .{ "BFD_RELOC_8", 14 },
        },
        .x86 => &.{
            .{ "R_386_32", 1 },       .{ "R_386_PC32", 2 },      .{ "R_386_GOT32", 3 },    .{ "R_386_PLT32", 4 },
            .{ "R_386_GOTOFF", 9 },   .{ "R_386_GOTPC", 10 },    .{ "R_386_16", 20 },      .{ "R_386_PC16", 21 },
            .{ "R_386_8", 22 },       .{ "R_386_PC8", 23 },      .{ "R_386_GOT32X", 43 },  .{ "BFD_RELOC_32", 1 },
            .{ "BFD_RELOC_16", 20 },  .{ "BFD_RELOC_8", 22 },
        },
        .aarch64 => &.{
            .{ "R_AARCH64_ABS64", 257 },          .{ "R_AARCH64_ABS32", 258 },             .{ "R_AARCH64_ABS16", 259 },
            .{ "R_AARCH64_PREL64", 260 },         .{ "R_AARCH64_PREL32", 261 },            .{ "R_AARCH64_ADR_PREL_PG_HI21", 275 },
            .{ "R_AARCH64_ADD_ABS_LO12_NC", 277 }, .{ "R_AARCH64_LDST8_ABS_LO12_NC", 278 }, .{ "R_AARCH64_JUMP26", 282 },
            .{ "R_AARCH64_CALL26", 283 },         .{ "R_AARCH64_LDST16_ABS_LO12_NC", 284 }, .{ "R_AARCH64_LDST32_ABS_LO12_NC", 285 },
            .{ "R_AARCH64_LDST64_ABS_LO12_NC", 286 }, .{ "BFD_RELOC_64", 257 },            .{ "BFD_RELOC_32", 258 },
            .{ "BFD_RELOC_16", 259 },
        },
        .arm, .thumb => &.{
            .{ "R_ARM_ABS32", 2 },     .{ "R_ARM_REL32", 3 },      .{ "R_ARM_THM_CALL", 10 }, .{ "R_ARM_CALL", 28 },
            .{ "R_ARM_JUMP24", 29 },   .{ "R_ARM_THM_JUMP24", 30 }, .{ "R_ARM_TARGET1", 38 }, .{ "R_ARM_PREL31", 42 },
            .{ "BFD_RELOC_32", 2 },
        },
        .riscv64, .riscv32 => &.{
            .{ "R_RISCV_32", 1 },           .{ "R_RISCV_64", 2 },           .{ "R_RISCV_BRANCH", 16 },      .{ "R_RISCV_JAL", 17 },
            .{ "R_RISCV_CALL", 18 },        .{ "R_RISCV_CALL_PLT", 19 },    .{ "R_RISCV_GOT_HI20", 20 },    .{ "R_RISCV_PCREL_HI20", 23 },
            .{ "R_RISCV_PCREL_LO12_I", 24 }, .{ "R_RISCV_PCREL_LO12_S", 25 }, .{ "R_RISCV_HI20", 26 },       .{ "R_RISCV_LO12_I", 27 },
            .{ "R_RISCV_LO12_S", 28 },      .{ "R_RISCV_ADD8", 33 },        .{ "R_RISCV_ADD16", 34 },       .{ "R_RISCV_ADD32", 35 },
            .{ "R_RISCV_ADD64", 36 },       .{ "R_RISCV_SUB8", 37 },        .{ "R_RISCV_SUB16", 38 },       .{ "R_RISCV_SUB32", 39 },
            .{ "R_RISCV_SUB64", 40 },       .{ "R_RISCV_ALIGN", 43 },       .{ "R_RISCV_RELAX", 51 },       .{ "R_RISCV_SUB6", 52 },
            .{ "R_RISCV_SET6", 53 },        .{ "R_RISCV_SET8", 54 },        .{ "R_RISCV_SET16", 55 },       .{ "R_RISCV_SET32", 56 },
            .{ "R_RISCV_32_PCREL", 57 },    .{ "BFD_RELOC_32", 1 },         .{ "BFD_RELOC_64", 2 },
        },
        .mips, .mipsel, .mips64, .mips64el => &.{
            .{ "R_MIPS_16", 1 },       .{ "R_MIPS_32", 2 },      .{ "R_MIPS_REL32", 3 },  .{ "R_MIPS_26", 4 },
            .{ "R_MIPS_HI16", 5 },     .{ "R_MIPS_LO16", 6 },    .{ "R_MIPS_GPREL16", 7 }, .{ "R_MIPS_GOT16", 9 },
            .{ "R_MIPS_PC16", 10 },    .{ "R_MIPS_CALL16", 11 }, .{ "R_MIPS_GPREL32", 12 }, .{ "R_MIPS_64", 18 },
            .{ "R_MIPS_GOT_DISP", 19 }, .{ "R_MIPS_GOT_PAGE", 20 }, .{ "R_MIPS_GOT_OFST", 21 }, .{ "R_MIPS_JALR", 37 },
            .{ "BFD_RELOC_32", 2 },    .{ "BFD_RELOC_64", 18 },
        },
        .powerpc64, .powerpc64le => &.{
            .{ "R_PPC64_ADDR32", 1 },    .{ "R_PPC64_ADDR16", 3 },     .{ "R_PPC64_REL24", 10 },    .{ "R_PPC64_REL14", 11 },
            .{ "R_PPC64_REL32", 26 },    .{ "R_PPC64_ADDR64", 38 },    .{ "R_PPC64_REL64", 44 },    .{ "R_PPC64_TOC16", 47 },
            .{ "R_PPC64_TOC16_LO", 48 }, .{ "R_PPC64_TOC16_HA", 50 },  .{ "R_PPC64_TOC", 51 },      .{ "R_PPC64_TOC16_DS", 63 },
            .{ "R_PPC64_TOC16_LO_DS", 64 }, .{ "R_PPC64_TLS", 67 },    .{ "R_PPC64_TLSGD", 107 },   .{ "R_PPC64_TLSLD", 108 },
            .{ "BFD_RELOC_32", 1 },      .{ "BFD_RELOC_64", 38 },
        },
        .powerpc, .powerpcle => &.{
            .{ "R_PPC_ADDR32", 1 },     .{ "R_PPC_ADDR16", 3 },     .{ "R_PPC_ADDR16_LO", 4 }, .{ "R_PPC_ADDR16_HI", 5 },
            .{ "R_PPC_ADDR16_HA", 6 },  .{ "R_PPC_REL24", 10 },     .{ "R_PPC_REL14", 11 },    .{ "R_PPC_PLTREL24", 18 },
            .{ "R_PPC_LOCAL24PC", 23 }, .{ "R_PPC_REL32", 26 },     .{ "R_PPC_TLS", 67 },      .{ "R_PPC_TLSGD", 95 },
            .{ "R_PPC_TLSLD", 96 },     .{ "BFD_RELOC_32", 1 },
        },
        .s390x => &.{
            .{ "R_390_16", 3 },     .{ "R_390_32", 4 },      .{ "R_390_PC32", 5 },   .{ "R_390_PLT32", 8 },
            .{ "R_390_PC16DBL", 17 }, .{ "R_390_PLT16DBL", 18 }, .{ "R_390_PC32DBL", 19 }, .{ "R_390_PLT32DBL", 20 },
            .{ "R_390_64", 22 },    .{ "R_390_PC64", 23 },   .{ "R_390_GOTENT", 26 }, .{ "BFD_RELOC_32", 4 },
            .{ "BFD_RELOC_64", 22 },
        },
        .sparc64, .sparc => &.{
            .{ "R_SPARC_32", 3 },    .{ "R_SPARC_DISP32", 6 }, .{ "R_SPARC_WDISP30", 7 }, .{ "R_SPARC_WDISP22", 8 },
            .{ "R_SPARC_HI22", 9 },  .{ "R_SPARC_LO10", 12 },  .{ "R_SPARC_WPLT30", 18 }, .{ "R_SPARC_64", 32 },
            .{ "R_SPARC_JMP_IREL", 248 }, .{ "BFD_RELOC_32", 3 }, .{ "BFD_RELOC_64", 32 },
        },
        .loongarch64, .loongarch32 => &.{
            .{ "R_LARCH_32", 1 },    .{ "R_LARCH_64", 2 },     .{ "R_LARCH_B16", 64 },   .{ "R_LARCH_B21", 65 },
            .{ "R_LARCH_B26", 66 },  .{ "R_LARCH_PCALA_HI20", 71 }, .{ "R_LARCH_PCALA_LO12", 72 }, .{ "R_LARCH_32_PCREL", 99 },
            .{ "R_LARCH_RELAX", 100 }, .{ "R_LARCH_ALIGN", 102 }, .{ "R_LARCH_CALL36", 110 }, .{ "BFD_RELOC_32", 1 },
            .{ "BFD_RELOC_64", 2 },
        },
        .m68k => &.{
            .{ "R_68K_32", 1 }, .{ "R_68K_16", 2 }, .{ "R_68K_8", 3 }, .{ "R_68K_PC32", 4 }, .{ "R_68K_PC16", 5 }, .{ "R_68K_PC8", 6 }, .{ "BFD_RELOC_32", 1 },
        },
        else => &.{},
    };
    for (list) |x| if (std.mem.eql(u8, x[0], w)) return x[1];
    return null;
}

test "names of relocations" {
    const t = std.testing;
    try t.expectEqual(@as(?u32, 37), number(.{ .arch = .mips, .format = .elf }, "R_MIPS_JALR"));
    try t.expectEqual(@as(?u32, 0), number(.{ .arch = .x86_64, .format = .elf }, "R_X86_64_NONE"));
    try t.expectEqual(@as(?u32, null), number(.{ .arch = .x86_64, .format = .elf }, "R_MIPS_JALR"));
}
