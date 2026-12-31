//! An assembler: GNU syntax for x86-64 and x86 (AT&T and Intel), ARM64, 32-bit ARM (A32 and
//! Thumb), RISC-V, LoongArch, MIPS, PowerPC, SPARC, s390x, AVR and 68020, for ELF, COFF and Mach-O,
//! and WebAssembly in the syntax of LLVM. No allocator, no state outside of the memory the
//! caller gives, no panics on bad input.
//!
//!     var diag: Diag = .{};
//!     const out = try assemble(source, .{ .target = .{ .arch = .x86_64, .format = .elf } }, mem, &diag);
//!     const file = try object.write(&out, target, buffer);
//!
//! inline_asm.sig puts operands into the template of one `asm` and assembles it; constraints.sig
//! reads the constraints of GCC and of Sig.

const std = @import("std");
const core = @import("core.sig");
const types = @import("types.sig");

pub const object = @import("object.sig");
pub const inline_asm = @import("inline_asm.sig");
pub const constraints = @import("constraints.sig");
pub const arm_attributes = @import("arm_attributes.sig");
pub const powerpc = @import("powerpc.sig");
pub const wasm = @import("wasm.sig");
pub const split = @import("split.sig");

pub const Error = types.Error;
pub const Arch = types.Arch;
pub const Format = types.Format;
pub const Target = types.Target;
pub const Diag = types.Diag;
pub const Arena = types.Arena;
pub const Include = types.Include;
pub const Options = types.Options;
pub const Output = types.Output;
pub const Section = types.Section;
pub const Symbol = types.Symbol;
pub const Reloc = types.Reloc;
pub const Ref = types.Ref;
pub const Special = types.Special;
pub const Binding = types.Binding;
pub const Visibility = types.Visibility;
pub const Kind = types.Kind;
pub const Place = types.Place;
pub const none = types.none;

/// Assembles what comes after the preprocessor. The output points into `mem` and `source`.
pub fn assemble(source: []const u8, o: Options, mem: []align(16) u8, diag: *Diag) Error!Output {
    diag.* = .{};
    var a = try core.init(o, mem, diag);
    try a.run(source, true);
    return a.finish();
}

/// A first guess for the size of `mem`; twice as much after `NoSpace`.
pub fn memoryFor(source_len: usize) usize {
    return (256 << 10) +| (source_len *| 24);
}

test {
    _ = types;
    _ = core;
    _ = @import("directives.sig");
    _ = @import("cfi.sig");
    _ = @import("lines.sig");
    _ = @import("codeview.sig");
    _ = @import("x86.sig");
    _ = @import("arm64.sig");
    _ = @import("arm64_simd.sig");
    _ = @import("arm64_vector_test.sig");
    _ = @import("arm.sig");
    _ = @import("arm_simd.sig");
    _ = arm_attributes;
    _ = @import("riscv.sig");
    _ = @import("riscv_more.sig");
    _ = @import("s390x.sig");
    _ = @import("s390x_more.sig");
    _ = @import("loongarch_more.sig");
    _ = @import("powerpc_more.sig");
    _ = @import("mips_more.sig");
    _ = @import("arm_more.sig");
    _ = @import("arm64_sve.sig");
    _ = @import("mips.sig");
    _ = @import("loongarch.sig");
    _ = @import("powerpc.sig");
    _ = @import("sparc64.sig");
    _ = @import("avr.sig");
    _ = @import("m68k.sig");
    _ = @import("bpf.sig");
    _ = @import("wasm.sig");
    _ = @import("wasm_object.sig");
    _ = @import("wasm_tests.sig");
    _ = @import("reloc_names.sig");
    _ = object;
    _ = split;
    _ = inline_asm;
    _ = constraints;
    _ = @import("tests.sig");
    _ = @import("vectors_test.sig");
}
