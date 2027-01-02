//! Tests of the whole assembler: known encodings, everything the assembly files of Sig's lib/
//! directory use (musl, mingw, glibc and BSD start files, libunwind, libtsan, compiler_rt and the
//! inline assembly of std), everything Sig's C compiler writes, and what must be refused.

const std = @import("std");
const types = @import("types.sig");
const root = @import("assembler.sig");

const testing = std.testing;
const Target = types.Target;

const elf64: Target = .{ .arch = .x86_64, .format = .elf };
const elf32: Target = .{ .arch = .x86, .format = .elf };
const coff64: Target = .{ .arch = .x86_64, .format = .coff };
const macho64: Target = .{ .arch = .x86_64, .format = .macho };
const arm_elf: Target = .{ .arch = .aarch64, .format = .elf };
const arm_coff: Target = .{ .arch = .aarch64, .format = .coff };
const arm_macho: Target = .{ .arch = .aarch64, .format = .macho };
const rv64: Target = .{ .arch = .riscv64, .format = .elf };

/// Large enough for each of the tests.
const Room = struct {
    var mem: [4 << 20]u8 align(16) = undefined;
    var file: [1 << 20]u8 = undefined;
};

fn run(source: []const u8, target: Target) !types.Output {
    var diag: types.Diag = .{};
    return root.assemble(source, .{ .target = target }, &Room.mem, &diag) catch |err| {
        std.debug.print("{t}, {t}, line {d}: {s}\n", .{ target.arch, target.format, diag.line, diag.message() });
        return err;
    };
}
/// Assembles and writes the object file too.
fn whole(source: []const u8, target: Target) !types.Output {
    const out = try run(source, target);
    const file = root.object.write(&out, target, &Room.file) catch |err| {
        std.debug.print("{t}, {t}: the object file\n", .{ target.arch, target.format });
        return err;
    };
    const magic: []const u8 = switch (target.format) {
        .elf => "\x7fELF",
        .macho => "\xcf\xfa\xed\xfe",
        .coff => if (target.arch == .aarch64) "\x64\xaa" else "\x64\x86",
    };
    try testing.expect(std.mem.startsWith(u8, file, magic));
    return out;
}
fn refused(source: []const u8, target: Target) !void {
    var diag: types.Diag = .{};
    if (root.assemble(source, .{ .target = target }, &Room.mem, &diag)) |_| {
        std.debug.print("not refused: {s}\n", .{source});
        return error.TestUnexpectedResult;
    } else |err| {
        try testing.expect(err != error.NoSpace);
        try testing.expect(diag.message().len > 0 and diag.line > 0);
    }
}
fn expectBytes(want: []const u8, source: []const u8, target: Target) !void {
    const out = try run(source, target);
    testing.expectEqualSlices(u8, want, out.sections[0].bytes) catch |err| {
        std.debug.print("{s}\n", .{source});
        return err;
    };
}

test "x86-64 encodings" {
    const all = [_]struct { []const u8, []const u8 }{
        .{ "ret", "\xc3" },
        .{ "endbr64", "\xf3\x0f\x1e\xfa" },
        .{ "pushq %rbp", "\x55" },
        .{ "push %r12", "\x41\x54" },
        .{ "movq %rsp, %rbp", "\x48\x89\xe5" },
        .{ "xorl %eax, %eax", "\x31\xc0" },
        .{ "syscall", "\x0f\x05" },
        .{ "movl $1, %eax", "\xb8\x01\x00\x00\x00" },
        .{ "movq $-1, %rax", "\x48\xc7\xc0\xff\xff\xff\xff" },
        .{ "addq $8, %rsp", "\x48\x83\xc4\x08" },
        .{ "leaq 8(%rsp), %rsi", "\x48\x8d\x74\x24\x08" },
        .{ "movq %fs:0, %rax", "\x64\x48\x8b\x04\x25\x00\x00\x00\x00" },
        .{ "testb $1, %al", "\xa8\x01" },
        .{ "shlq $3, %rdx", "\x48\xc1\xe2\x03" },
        .{ "rep movsq", "\xf3\x48\xa5" },
        .{ "lock cmpxchgl %ecx, (%rdi)", "\xf0\x0f\xb1\x0f" },
        .{ "movzbl %al, %eax", "\x0f\xb6\xc0" },
        .{ "movslq %edi, %rax", "\x48\x63\xc7" },
        .{ "imulq %rsi, %rdi", "\x48\x0f\xaf\xfe" },
        .{ "sarq %rax", "\x48\xd1\xf8" },
        .{ "jmp *%rax", "\xff\xe0" },
        .{ "call *8(%rax)", "\xff\x50\x08" },
        .{ "movaps %xmm0, (%rsp)", "\x0f\x29\x04\x24" },
        .{ "movq %xmm0, %rax", "\x66\x48\x0f\x7e\xc0" },
        .{ "fldt 8(%rsp)", "\xdb\x6c\x24\x08" },
        .{ "fstpt (%rsp)", "\xdb\x3c\x24" },
        .{ "cpuid", "\x0f\xa2" },
        .{ "ud2", "\x0f\x0b" },
        .{ "int3", "\xcc" },
        .{ "int $0x80", "\xcd\x80" },
        .{ "movabsq $0x1122334455667788, %rax", "\x48\xb8\x88\x77\x66\x55\x44\x33\x22\x11" },
        .{ "pause", "\xf3\x90" },
        .{ "mfence", "\x0f\xae\xf0" },
        .{ "sete %al", "\x0f\x94\xc0" },
        .{ "bswapq %rax", "\x48\x0f\xc8" },
        .{ "vaddps %ymm2, %ymm1, %ymm0", "\xc5\xf4\x58\xc2" },
        .{ "divq %rcx", "\x48\xf7\xf1" },
        .{ "1: jmp 1b", "\xeb\xfe" },
        .{ "jz 1f; nop; 1:", "\x74\x01\x90" },
        .{ ".intel_syntax noprefix; mov eax, dword ptr [rdi+4]; xor ecx, ecx; .att_syntax; ret", "\x8b\x47\x04\x31\xc9\xc3" },
        .{ ".byte 1, 'a', 0x10; .short 2; .ascii \"x\\n\"; .asciz \"\"; .quad -1", "\x01a\x10\x02\x00x\n\x00\xff\xff\xff\xff\xff\xff\xff\xff" },
    };
    for (all) |x| try expectBytes(x[1], x[0], elf64);
    try expectBytes("\x55\x89\xe5\x8b\x45\x08\xcd\x80\x40", "pushl %ebp; movl %esp, %ebp; movl 8(%ebp), %eax; int $0x80; incl %eax", elf32);
    // A segment's register with the whole of a general one, or 16 bits.
    try expectBytes("\x8e\xe8\x8c\xe8\x66\x8c\xe8\x8e\x28", "movl %eax, %gs; movl %gs, %eax; movw %gs, %ax; movw (%eax), %gs", elf32);
}

test "differences" {
    // Known at once, over a jump whose length comes later, backwards, negated, through a name.
    const out = try run("a: jmp c; .zero 128; b: nop; c: .byte b-a, a-b+134, -(a-b)-1, c-b; .set d, c-a; .long d; .if .-c == 8; .byte 7; .endif", elf64);
    const b = out.sections[0].bytes;
    try testing.expectEqualSlices(u8, "\x85\x01\x84\x01\x86\x00\x00\x00\x07", b[b.len - 9 ..]);
    try testing.expectEqual(@as(usize, 0), out.relocs.len);
}

test "long and short jumps" {
    // 127 bytes away and one more.
    const near = try run("jmp 1f; .zero 127; 1:", elf64);
    try testing.expectEqual(@as(u64, 129), near.sections[0].size);
    const far = try run("jmp 1f; .zero 128; 1:", elf64);
    try testing.expectEqual(@as(u64, 133), far.sections[0].size);
    try testing.expectEqualSlices(u8, "\xe9\x80\x00\x00\x00", far.sections[0].bytes[0..5]);
    const cond = try run("jne 1f; .zero 128; 1:", elf64);
    try testing.expectEqual(@as(u64, 134), cond.sections[0].size);
}

test "ARM64 encodings" {
    const all = [_]struct { []const u8, u32 }{
        .{ "ret", 0xd65f03c0 },
        .{ "nop", 0xd503201f },
        .{ "mov x0, x1", 0xaa0103e0 },
        .{ "mov w0, #1", 0x52800020 },
        .{ "mov x0, #-1", 0x92800000 },
        .{ "mov x29, sp", 0x910003fd },
        .{ "movk x0, #1, lsl #16", 0xf2a00020 },
        .{ "add x0, x1, #1", 0x91000420 },
        .{ "add sp, sp, #16", 0x910043ff },
        .{ "sub sp, sp, #16", 0xd10043ff },
        .{ "stp x29, x30, [sp, #-16]!", 0xa9bf7bfd },
        .{ "ldp x29, x30, [sp], #16", 0xa8c17bfd },
        .{ "ldr x0, [x1]", 0xf9400020 },
        .{ "ldr x0, [x1, #8]", 0xf9400420 },
        .{ "ldr x0, [x1, #-8]", 0xf85f8020 },
        .{ "ldr x0, [x1, x2, lsl #3]", 0xf8627820 },
        .{ "str w0, [sp, #4]", 0xb90007e0 },
        .{ "ldr q0, [x0]", 0x3dc00000 },
        .{ "cmp x0, #0", 0xf100001f },
        .{ "cmp x0, x1", 0xeb01001f },
        .{ "svc #0", 0xd4000001 },
        .{ "mrs x0, tpidr_el0", 0xd53bd040 },
        .{ "msr tpidr_el0, x0", 0xd51bd040 },
        .{ "mrs x0, s3_3_c13_c0_2", 0xd53bd040 },
        .{ "mul x0, x1, x2", 0x9b027c20 },
        .{ "lsl x0, x1, #3", 0xd37df020 },
        .{ "lsr x0, x1, #3", 0xd343fc20 },
        .{ "ubfx x0, x1, #4, #8", 0xd3442c20 },
        .{ "uxtb w0, w1", 0x53001c20 },
        .{ "sxtw x0, w1", 0x93407c20 },
        .{ "and x0, x0, #0xff", 0x92401c00 },
        .{ "br x16", 0xd61f0200 },
        .{ "blr x8", 0xd63f0100 },
        .{ "b #8", 0x14000002 },
        .{ "cbz x0, #8", 0xb4000040 },
        .{ "tbz w0, #3, #8", 0x36180040 },
        .{ "b.ne #-4", 0x54ffffe1 },
        .{ "cset w0, eq", 0x1a9f17e0 },
        .{ "csel x0, x1, x2, ne", 0x9a821020 },
        .{ "dmb ish", 0xd5033bbf },
        .{ "isb", 0xd5033fdf },
        .{ "ldaxr x0, [x1]", 0xc85ffc20 },
        .{ "stlxr w2, x0, [x1]", 0xc802fc20 },
        .{ "ldadd x0, x1, [x2]", 0xf8200041 },
        .{ "cas x0, x1, [x2]", 0xc8a07c41 },
        .{ "casal x0, x1, [x2]", 0xc8e0fc41 },
        .{ "fmov d0, x0", 0x9e670000 },
        .{ "fmov d0, #1.0", 0x1e6e1000 },
        .{ "fadd d0, d1, d2", 0x1e622820 },
        .{ "add v0.4s, v1.4s, v2.4s", 0x4ea28420 },
        .{ "add.4s v0, v1, v2", 0x4ea28420 },
        .{ "movi v0.16b, #0", 0x4f00e400 },
        .{ "dup v0.16b, w1", 0x4e010c20 },
        .{ "umov w0, v1.b[3]", 0x0e073c20 },
        .{ "ld1 {v0.16b}, [x0]", 0x4c407000 },
        .{ "ld1 {v0.16b-v3.16b}, [x0], #64", 0x4cdf2000 },
        .{ "aese v0.16b, v1.16b", 0x4e284820 },
        .{ "sha256h q0, q1, v2.4s", 0x5e024020 },
        .{ "sha256h.4s v0, v1, v2", 0x5e024020 },
        .{ "pmull v0.1q, v1.1d, v2.1d", 0x0ee2e020 },
        .{ "bti c", 0xd503245f },
        .{ "hint #34", 0xd503245f },
        .{ "paciasp", 0xd503233f },
        .{ "chkfeat x16", 0xd503251f },
        .{ "gcspushm x0", 0xd50b7700 },
        .{ ".inst 0xd503201f", 0xd503201f },
    };
    for (all) |x| {
        var want: [4]u8 = undefined;
        std.mem.writeInt(u32, &want, x[1], .little);
        try expectBytes(&want, x[0], arm_elf);
    }
}

test "RISC-V" {
    const all = [_]struct { []const u8, u32 }{
        .{ "ret", 0x00008067 },         .{ "ecall", 0x00000073 },         .{ "addi sp, sp, -16", 0xff010113 },
        .{ "sd ra, 8(sp)", 0x00113423 }, .{ "ld a0, (a1)", 0x0005b503 },   .{ "mv a0, a1", 0x00058513 },
        .{ "add a0, a0, a1", 0x00b50533 }, .{ "li a7, 93", 0x05d00893 }, .{ "lr.w.aq a0, (a1)", 0x1405a52f },
    };
    for (all) |x| {
        var want: [4]u8 = undefined;
        std.mem.writeInt(u32, &want, x[1], .little);
        try expectBytes(&want, x[0], rv64);
    }
    const out = try whole("f: la a0, x; call g; beqz a0, f; tail f; li a1, 0x123456789abc", rv64);
    try testing.expect(out.relocs.len >= 3);
}

const Kinds = []const struct { []const u8, u32, i64 };
fn expectKinds(all: Kinds, target: Target) !void {
    for (all) |x| {
        const out = try run(x[0], target);
        testing.expectEqual(@as(usize, 1), out.relocs.len) catch |err| {
            std.debug.print("{s}\n", .{x[0]});
            return err;
        };
        const r = &out.relocs[0];
        testing.expect(r.kind == x[1] and r.addend == x[2]) catch |err| {
            std.debug.print("{s}: {d} {d}\n", .{ x[0], r.kind, r.addend });
            return err;
        };
    }
}
test "a name for a symbol of another file" {
    // As libtsan has it: calls of `memcpy` go to its own function, and no symbol `memcpy` is left.
    const calls = [_]struct { []const u8, Target }{
        .{ "call memcpy@PLT\n", elf64 },
        .{ "bl memcpy\n", arm_elf },
        .{ "call memcpy@plt\n", rv64 },
    };
    for (calls) |x| {
        var buf: [600]u8 = undefined;
        const out = try whole(try std.fmt.bufPrint(&buf, "memcpy = __sanitizer_internal_memcpy\nmemset = __sanitizer_internal_memset\n.text\n{s}", .{x[0]}), x[1]);
        try testing.expect(out.relocs.len != 0);
        try testing.expectEqualStrings("__sanitizer_internal_memcpy", out.symbols[out.relocs[0].target.symbol].name);
        for (out.symbols) |s| try testing.expect(!std.mem.eql(u8, s.name, "memcpy") and std.mem.indexOf(u8, s.name, "memset") == null);
    }
    // Others cannot be told that one of their names is somebody else's.
    try refused(".globl f\n.set f, g\n", elf64);
    // Its interceptors: the names of the C library lead to a jump to a function that may be replaced.
    const out = try whole(
        \\.weak __interceptor_read
        \\.set __interceptor_read, ___interceptor_read
        \\.text
        \\.weak read
        \\.set read, __interceptor_trampoline_read
        \\.globl __interceptor_trampoline_read
        \\.type  __interceptor_trampoline_read, @function
        \\__interceptor_trampoline_read:
        \\.cfi_startproc
        \\jmp __interceptor_read@plt
        \\.cfi_endproc
        \\.size  __interceptor_trampoline_read, .-__interceptor_trampoline_read
        \\.globl ___interceptor_read
        \\.type ___interceptor_read, @function
        \\___interceptor_read:
        \\ret
        \\
    , elf64);
    var weak: u32 = 0;
    for (out.symbols) |s| if (s.binding == .weak) {
        weak += 1;
        try testing.expect(s.place == .section and s.kind == .func);
    };
    try testing.expectEqual(2, weak);
    var jumps: u32 = 0;
    for (out.relocs) |r| if (r.target == .symbol and std.mem.eql(u8, out.symbols[r.target.symbol].name, "__interceptor_read")) {
        jumps += 1;
    };
    try testing.expectEqual(1, jumps);
}
test "relocations" {
    try expectKinds(&.{
        .{ "call f", 4, -4 },
        .{ "call f@PLT", 4, -4 },
        .{ "jmp f", 4, -4 },
        .{ "leaq x(%rip), %rax", 2, -4 },
        .{ "leaq x+8(%rip), %rax", 2, 4 },
        .{ "cmpl $1, x(%rip)", 2, -5 },
        .{ "movq x@GOTPCREL(%rip), %rax", 42, -4 },
        .{ "movq x@GOTTPOFF(%rip), %rax", 22, -4 },
        .{ "leaq x@TPOFF(%rax), %rax", 23, 0 },
        .{ "leaq x@TLSGD(%rip), %rdi", 19, -4 },
        .{ ".quad x+3", 1, 3 },
        .{ ".long x", 10, 0 },
        .{ ".long x-.", 2, 0 },
        .{ ".quad x-.", 24, 0 },
        .{ "nop; 1: nop; .long x+2-1b", 2, 3 },
        .{ "movabsq $x, %rax", 1, 0 },
    }, elf64);
    try expectKinds(&.{
        .{ "bl f", 283, 0 },
        .{ "b f", 282, 0 },
        .{ "b.eq f", 280, 0 },
        .{ "tbz x0, #1, f", 279, 0 },
        .{ "adrp x0, x", 275, 0 },
        .{ "adrp x0, x+16", 275, 16 },
        .{ "add x0, x0, :lo12:x+16", 277, 16 },
        .{ "ldrb w0, [x0, :lo12:x]", 278, 0 },
        .{ "ldr x0, [x0, :lo12:x]", 286, 0 },
        .{ "adrp x0, :got:x", 311, 0 },
        .{ "ldr x0, [x0, :got_lo12:x]", 312, 0 },
        .{ "add x0, x0, :tprel_hi12:x", 549, 0 },
        .{ "add x0, x0, :tprel_lo12_nc:x", 551, 0 },
        .{ "adrp x0, :gottprel:x", 541, 0 },
        .{ "ldr x0, [x0, :gottprel_lo12:x]", 542, 0 },
        .{ "adrp x0, :tlsdesc:x", 562, 0 },
        .{ "ldr x1, [x0, :tlsdesc_lo12:x]", 563, 0 },
        .{ "add x0, x0, :tlsdesc_lo12:x", 564, 0 },
        .{ "movz x0, #:abs_g3:x", 269, 0 },
        .{ ".xword x", 257, 0 },
        .{ ".word x-.", 261, 0 },
    }, arm_elf);
    try expectKinds(&.{
        .{ "adrp x0, _x@PAGE", 275, 0 },
        .{ "add x0, x0, _x@PAGEOFF", 277, 0 },
        .{ "adrp x0, _x@GOTPAGE", 311, 0 },
        .{ "ldr x0, [x0, _x@GOTPAGEOFF]", 312, 0 },
    }, arm_macho);
}
test "relocations only some formats have" {
    const all = [_]struct { []const u8, Target, types.Special }{
        .{ ".secrel32 x", coff64, .secrel32 },
        .{ ".secidx x", coff64, .secidx },
        .{ ".rva x", coff64, .imgrel32 },
        .{ "leaq x@SECREL32(%rax), %rax", coff64, .secrel32 },
        .{ "add x0, x0, :secrel_hi12:x", arm_coff, .secrel_hi12 },
        .{ "add x0, x0, :secrel_lo12:x", arm_coff, .secrel_lo12 },
        .{ "movq _x@TLVP(%rip), %rdi", macho64, .tlv },
        .{ "adrp x0, _x@TLVPPAGE", arm_macho, .tlv_page },
        .{ "ldr x0, [x0, _x@TLVPPAGEOFF]", arm_macho, .tlv_pageoff },
    };
    for (all) |x| {
        const out = try whole(x[0], x[1]);
        try testing.expectEqual(@as(usize, 1), out.relocs.len);
        try testing.expectEqual(x[2], out.relocs[0].special);
    }
}

// -------------------------------------------------------------------- what lib/ uses

/// Every instruction of the .s and .S files and of the inline assembly for x86-64.
const lib_x86_64 =
    \\.text
    \\.globl f
    \\.type f,@function
    \\f:
    \\adc %rax, %rbx; add %rax, %rbx; addl $1, %eax; addq $1, %rax; and $-16, %rsp; andb $1, %al; andl $1, %eax; andq $-16, %rsp
    \\call g; callq g; call *%rax; cmp %rax, %rbx; cmpb $0, (%rsi); cmpl $1, %eax; endbr64
    \\f2xm1; fabs; fadd %st(1); fadd %st, %st(1); faddp; fchs; fdiv %st(1), %st; fildl (%rsp); fistl (%rsp); fld %st(1); fld1; fldcw (%rsp); fldenv (%rsp)
    \\fldl 8(%rsp); fldl2e; fldln2; flds 8(%rsp); fldt 8(%rsp); fldz; fmulp; fnclex; fnstcw (%rsp); fnstenv (%rsp); fnstsw %ax
    \\fpatan; fprem; fprem1; frndint; fscale; fsqrt; fstp %st(1); fstpl (%rsp); fstps (%rsp); fstpt (%rsp); fsts (%rsp); fstsw %ax; fsub %st(1); fsubr %st(1); fsubrp
    \\fucomi %st(1); fucomip; fxam; fxch; fxch %st(1); fyl2x; fyl2xp1; fistpll (%rsp); fildll (%rsp)
    \\hlt; inc %rax; int3
    \\1: ja 1b; jae 1b; jb 1b; je 1b; jmp 1b; jmpq *%rax; jnz 1b; jz 1b; jnc 1b; jc 1b; jns 1b; js 1b; jp 1b; jnp 1b; jbe 1b; jge 1b; jg 1b; jl 1b; jle 1b; jne 1b
    \\ldmxcsr (%rsp); lea 8(%rsp), %rax; leaq 8(%rsp), %rax; mov %rax, %rbx; mov $1, %eax; mov (%rsp), %rdi; movabsq $0x123456789a, %rax; movb $1, (%rax)
    \\movd %xmm0, %eax; movdqa %xmm0, %xmm1; movdqu (%rax), %xmm0; movl $1, %eax; movq %rax, %rbx; movq %xmm0, %rax; movslq %eax, %rax; movw %ax, (%rax); movzwl %ax, %eax
    \\movaps %xmm0, 16(%rsp); movups %xmm0, 16(%rsp)
    \\nop; not %rax; or %rax, %rbx; orb $1, %al; pop %rax; popq %rax; push %rax; pushq %rax; pushq $0; ret; retq; shl $1, %rax; shl $4, %rax; shr $3, %rcx; stmxcsr (%rsp)
    \\sub $8, %rsp; subq $8, %rsp; syscall; test %rax, %rax; testl %eax, %eax; testb $1, %al; xor %eax, %eax; xorl %eax, %eax; xorq %rax, %rax
    \\cld; std; rep; movsq; rep movsb; rep stosb; rep stosq; repz cmpsb
    \\addss %xmm0, %xmm1; cvtsd2si %xmm0, %rax; cvtss2si %xmm0, %eax; sqrtsd %xmm0, %xmm0; sqrtss %xmm0, %xmm0
    \\cpuid; xgetbv; pause; rdtsc; rdtscp; crc32b %al, %ecx; crc32q %rax, %rcx; divq %rcx; negq %rax; rcr $1, %rax; rcrq $1, %rax; sbb %rax, %rbx; sar $1, %rax; setb %al; setc %al; sete %al
    \\pushfq; popfq; xchg %rax, (%rcx); lock xaddq %rax, (%rcx); lock cmpxchg16b (%rdi); lock cmpxchgq %rcx, (%rdi); lock; orl $0, (%rsp); mfence; lfence; sfence
    \\bswap %eax; bsfq %rax, %rcx; bsrl %eax, %ecx; bt $3, %eax; btsl $3, (%rdi); mulq %rcx; imul $3, %rax, %rcx; cmovne %rax, %rcx; prefetchw (%rax); prefetcht0 (%rax)
    \\aesenc %xmm0, %xmm1; aesenclast %xmm0, %xmm1; aesdec %xmm0, %xmm1; aesdeclast %xmm0, %xmm1; aesimc %xmm0, %xmm1; aeskeygenassist $1, %xmm0, %xmm1
    \\vaesenc %xmm0, %xmm1, %xmm2; vaesenclast %xmm0, %xmm1, %xmm2; vaesdec %xmm0, %xmm1, %xmm2; vaesdeclast %xmm0, %xmm1, %xmm2; vaesimc %xmm0, %xmm2; vaeskeygenassist $1, %xmm0, %xmm2
    \\pclmulqdq $0, %xmm0, %xmm1; vpclmulqdq $0x11, %xmm0, %xmm1, %xmm2; vpshufd $0x1b, %xmm0, %xmm1; vpslldq $4, %xmm0, %xmm1; vpxor %xmm0, %xmm1, %xmm2; vpalignr $8, %xmm0, %xmm1, %xmm2
    \\sha256rnds2 %xmm2, %xmm1; sha256rnds2 %xmm0, %xmm2, %xmm1; sha256msg1 %xmm2, %xmm1; sha256msg2 %xmm2, %xmm1; paddd %xmm0, %xmm1; palignr $4, %xmm0, %xmm1; pshufd $0xb1, %xmm0, %xmm1; punpcklqdq %xmm0, %xmm1
    \\fxsave (%rdi); fxrstor (%rdi); xsave (%rdi); xsavec (%rdi); xrstor (%rdi); wrfsbase %rax; rdfsbase %rax; swapgs; iretq; sysretq; lgdt (%rax); lidt (%rax); invlpg (%rax); wrmsr; rdmsr; cli; sti
    \\mov %cr3, %rax; mov %rax, %cr3; mov %ax, %ds; mov %fs:0, %rax; movq %gs:0x30, %rax; in %dx, %al; out %al, %dx; inb %dx, %al; outb %al, %dx; ud2
    \\.size f, .-f
    \\.weak g
    \\.hidden g
    \\.section .note.GNU-stack,"",@progbits
;
const lib_x86 =
    \\.text
    \\.globl f
    \\f: calll g; call g; cmpl $1, %eax; fclex; fcompl (%esp); fcompp; fdiv %st(1), %st; fldl 4(%esp); fmul %st(1), %st; fstpl (%esp); fsubl (%esp); fucom; fucomp; fwait; fxtract
    \\int $128; int $0x80; 1: jc 1b; jecxz 1b; jnc 1b; jns 1b; jp 1b; leal 4(%esp), %eax; movsbl %al, %eax; neg %eax; negl %eax; orl $1, %eax; popl %eax; pushl %eax; pushl $1; pushl 4(%esp); sahf; sar $1, %eax
    \\shll $2, %eax; shrl $2, %eax; subl $4, %esp; xorl %eax, %eax; sbbl %eax, %eax; adcl $0, %eax; mull %ecx; mov %gs:0, %eax; movw %ax, %gs; pusha; popa; pushal; popal; ret $4; retl; lret; iret; fstcw (%esp)
    \\call *%gs:16; jmp *%eax; pushf; popf; setc %al; movzbl %al, %eax; rep movsl; ljmp *(%eax); xchgl %ebx, %edi; aaa; hlt
    \\leal x@TLSGD(,%ebx,1), %eax; movl x@GOTOFF(%ebx), %eax; movl x@GOT(%ebx), %eax; addl $_GLOBAL_OFFSET_TABLE_, %ebx; movl x@NTPOFF, %eax; movl x@INDNTPOFF, %eax
    \\.data
    \\.long f, f-., 1, x
;
const lib_arm64 =
    \\.arch armv8-a+crc
    \\.arch_extension memtag
    \\.text
    \\.balign 4
    \\.global f
    \\.type f,%function
    \\.variant_pcs f
    \\f:
    \\add x0, x1, x2; add x0, x1, w2, uxtw; add x0, x1, w2, uxtw #3; add x0, x1, :lo12:g; adrp x0, g; adr x0, f; and x0, x0, #-16; and sp, x0, #-16; autib x30, x16; autibsp
    \\b f; b.eq f; b.ne f; beq f; bne f; bcs f; bcc f; bhs f; blo f; bmi f; bpl f; bvs f; bvc f; bhi f; bls f; bge f; blt f; bgt f; ble f; bic x0, x1, x2; bl f; blr x1; br x1; bti c; bti j; bti jc
    \\cbnz x0, f; cbz w0, f; chkfeat x16; cmn w0, #1; cmp x0, #1; csinc w0, w1, w2, eq; gcspushm x1; gcspopm x1; gcsss1 x1; gcsss2 x1; hint #8; mrs x1, gcspr_el0
    \\ldp x0, x1, [sp]; ldp d8, d9, [x0, #64]; ldp q0, q1, [sp, #32]; ldr x0, [x1], #8; ldr w0, [x1, #4]!; ldr x0, [x0, #:lo12:g]; ldr x0, =g; ldr x0, =0x123456789abcdef; ldr w0, =1; ldrh w0, [x1]
    \\mov x0, x1; mov x0, #0; mov x8, #139; mov x0, #0xffff0000; movk x0, #1, lsl #16; movz x0, #1; mrs x0, tpidr_el0; mrs x0, fpcr; mrs x0, fpsr; msr fpcr, x0; msr nzcv, x0; mrs x0, nzcv; msr daifset, #2; mrs x0, daif; orr x0, x1, x2, lsl #3
    \\pacib x30, x16; pacibsp; ret; ret x1; retab; retaa; stp x0, x1, [sp, #-16]!; str x0, [x1, #8]; sub x0, x1, #1; subs x0, x0, #1; svc #0; svc 0; uxtw x0, w0; nop
    \\ccmp x0, x1, #0, eq; ccmp w0, #1, #4, ne; dc civac, x0; dc zva, x0; dc cvau, x0; ic ivau, x0; dsb ish; dsb ishst; dmb ishld; isb; isb sy
    \\ldaxp x0, x1, [x2]; ldaxr w0, [x1]; ldaxrb w0, [x1]; ldaxrh w0, [x1]; ldxp w0, w1, [x2]; ldxr x0, [x1]; ldxrb w0, [x1]; ldxrh w0, [x1]; ldrb w0, [x1, x2]; ldrsb x0, [x1]; ldrsw x0, [x1, #4]
    \\stlxp w0, x1, x2, [x3]; stlxr w0, x1, [x2]; stlxrb w0, w1, [x2]; stlxrh w0, w1, [x2]; stxp w0, x1, x2, [x3]; stxr w0, w1, [x2]; stxrb w0, w1, [x2]; stxrh w0, w1, [x2]; ldar x0, [x1]; stlr w0, [x1]
    \\mul x0, x1, x2; umulh x0, x1, x2; mvn x0, x1; neg x0, x1; eor x0, x1, x2; ror x0, x1, #7; lsl x0, x1, x2; asr w0, w1, #3; uxtb w0, w1; uxth w0, w1; clz x0, x1; rbit x0, x1; rev x0, x1; udiv x0, x1, x2; msub x0, x1, x2, x3
    \\aesd v0.16b, v1.16b; aese v0.16b, v1.16b; aesimc v0.16b, v1.16b; aesmc v0.16b, v1.16b; sha256h.4s q0, q1, v2; sha256h2.4s q0, q1, v2; sha256su0.4s v0, v1; sha256su1.4s v0, v1, v2; mov.4s v0, v1
    \\sha256h q0, q1, v2.4s; sha256h2 q0, q1, v2.4s; sha256su0 v0.4s, v1.4s; sha256su1 v0.4s, v1.4s, v2.4s; sha512h q0, q1, v2.2d; sha512su0 v0.2d, v1.2d
    \\pmull v0.1q, v1.1d, v2.1d; pmull2 v0.1q, v1.2d, v2.2d; pmull2.1q v0, v1, v2; mov v0.16b, v1.16b; mov v0.d[1], x1; mov x0, v0.d[1]; fmov x0, d0; eor v0.16b, v1.16b, v2.16b; ext v0.16b, v1.16b, v2.16b, #8
    \\yield; wfe; brk #0xf000; hlt #1; cas w0, w1, [x2]; casp x0, x1, x2, x3, [x4]; swpal x0, x1, [x2]; ldclrh w0, w1, [x2]; stadd x0, [x1]; crc32cx w0, w1, x2; prfm pldl1keep, [x0]; prfm pstl1strm, [x0, #64]
    \\fcvtzs x0, d0; scvtf d0, x0; fmadd d0, d1, d2, d3; fsqrt s0, s1; frintx d0, d1; fcmp d0, #0.0; fcsel d0, d1, d2, gt; fabs v0.4s, v1.4s; fmla v0.4s, v1.4s, v2.s[1]; addv b0, v1.8b; cnt v0.8b, v1.8b; cmeq v0.16b, v1.16b, #0; shrn v0.8b, v1.8h, #4
    \\tbl v0.16b, {v1.16b, v2.16b}, v3.16b; st1 {v0.4s, v1.4s}, [x0], #32; ld1r {v0.2d}, [x0]; st4 {v0.b, v1.b, v2.b, v3.b}[3], [x0]; ushll v0.8h, v1.8b, #0; zip1 v0.4s, v1.4s, v2.4s; ins v0.s[1], w1; smov x0, v1.h[2]
    \\.word 1; .4byte 2; .xword f; .hword 3; .dword 4
    \\.size f, .-f
    \\.data
    \\.quad f
    \\.section .note.GNU-stack,"",%progbits
;

test "the instructions of lib/" {
    _ = try whole(lib_x86_64, elf64);
    _ = try whole(lib_x86, elf32);
    _ = try whole(lib_arm64, arm_elf);
}

test "the directives of lib/" {
    const both =
        \\# 1 "file.S"
        \\.file "file.S"
        \\.macro ENTRY name, bias=4
        \\.global \name
        \\.hidden \name
        \\.p2align \bias
        \\\name:
        \\.endm
        \\ENTRY one
        \\ENTRY two, 3
        \\.cfi_startproc
        \\.cfi_undefined 30
        \\nop
        \\.cfi_adjust_cfa_offset 16
        \\.cfi_rel_offset 3, 0
        \\.cfi_def_cfa 3, 16
        \\.cfi_def_cfa_offset 32
        \\.cfi_def_cfa_register 6
        \\.cfi_offset 6, -16
        \\nop
        \\.cfi_restore 6
        \\.cfi_endproc
        \\.set alias, one
        \\.protected two
        \\.irp n,1,2,3
        \\.byte \n
        \\.endr
        \\.rept 3
        \\.byte 0
        \\.endr
        \\.align 8
        \\.pushsection .data
        \\.balign 8
        \\.long 1
        \\.4byte 2
        \\.quad one
        \\.double 1.5
        \\.ascii "a\0"
        \\.popsection
        \\.section .rodata
        \\.asciz "text"
        \\.previous
        \\.bss
        \\.comm buffer,16,8
        \\.lcomm local,4
        \\.section .init,"ax",%progbits
        \\nop
        \\.section .tdata,"awT",@progbits
        \\.long 5
        \\.section .init_array,"aw",@init_array
        \\.quad one
        \\.weak nothing
        \\.type nothing, @function
        \\.size one, 4
        \\.symver one, one@@V_1
        \\.if 1 == 2
        \\.error "no"
        \\.elseif 0
        \\.else
        \\.byte 1
        \\.endif
        \\.ifdef one
        \\.byte 2
        \\.endif
    ;
    const x = try whole(both, elf64);
    try testing.expect(x.find("one@@V_1") != null);
    _ = try whole(both, arm_elf);
    _ = try whole(".def _f; .scl 2; .type 32; .endef\n.globl _f\n_f: ret\n.weak_anti_dep h\n.set h, _f\n.section .drectve\n.ascii \" -export:f\"\n.section .xdata$x,\"dr\"\n.symidx _f\n", coff64);
}

// -------------------------------------------------------------------- what Sig's C compiler writes

const c_elf =
    \\.text
    \\.section .text.f,"axG",@progbits,f,comdat
    \\.weak f
    \\.hidden f
    \\.type f,@function
    \\.p2align 4
    \\f:
    \\.cfi_startproc
    \\.file 1 "a.c"
    \\.loc 1 3 0
    \\nop
    \\.cfi_def_cfa_offset 16
    \\.cfi_remember_state
    \\nop
    \\.loc 1 4 0
    \\.cfi_restore_state
    \\nop
    \\.cfi_endproc
    \\.size f, .-f
    \\.type v,@object
    \\.section .data.rel.ro.v,"aw",@progbits
    \\.globl v
    \\v: .quad f+8
    \\.byte 1
    \\.short 2
    \\.zero 5
    \\.size v, .-v
    \\.section .rodata.str1.1,"aMS",@progbits,1
    \\.LC0: .asciz "text"
    \\.section .tbss,"awT",@nobits
    \\.type t,@tls_object
    \\t: .zero 8
    \\.comm c,8,8
    \\.local l
    \\.comm l,4,4
    \\.type i,@gnu_indirect_function
    \\.set i, f
    \\.internal n
;
test "C for ELF" {
    for ([_]Target{ elf64, arm_elf }) |t| {
        const out = try whole(c_elf, t);
        const f = out.find("f").?;
        try testing.expectEqual(types.Binding.weak, f.binding);
        try testing.expectEqual(types.Visibility.hidden, f.visibility);
        try testing.expectEqual(@as(u8, 1), out.sections[f.section].selection);
        try testing.expectEqual(types.Kind.tls, out.find("t").?.kind);
        try testing.expectEqual(types.Kind.ifunc, out.find("i").?.kind);
        try testing.expectEqual(types.Place.common, out.find("c").?.place);
        var tables: u32 = 0;
        for (out.sections) |*s| {
            if (std.mem.eql(u8, s.name, ".eh_frame") or std.mem.eql(u8, s.name, ".debug_line")) tables += 1;
        }
        try testing.expectEqual(@as(u32, 2), tables);
    }
}

test "C for Windows" {
    const x86_64 =
        \\.section .text$f,"xr",discard,f
        \\.globl f
        \\.def f
        \\.scl 2
        \\.type 32
        \\.endef
        \\.p2align 4
        \\f:
        \\.seh_proc f
        \\pushq %rbp
        \\.seh_pushreg %rbp
        \\subq $48, %rsp
        \\.seh_stackalloc 48
        \\leaq 32(%rsp), %rbp
        \\.seh_setframe %rbp, 32
        \\movaps %xmm6, 16(%rsp)
        \\.seh_savexmm %xmm6, 16
        \\movq %rsi, 8(%rsp)
        \\.seh_savereg %rsi, 8
        \\.seh_endprologue
        \\call g
        \\addq $48, %rsp
        \\popq %rbp
        \\ret
        \\.seh_endproc
        \\.section .drectve,"yni"
        \\.ascii " /EXPORT:f"
        \\.section .tls$,"dw"
        \\t: .long 0
        \\.section .rdata$r,"dr",discard,r
        \\.globl r
        \\r: .quad f
        \\.weak w
        \\w: .long 4
    ;
    const out = try whole(x86_64, coff64);
    try testing.expectEqual(@as(u8, 2), out.sections[out.find("f").?.section].selection);
    var unwind: u32 = 0;
    for (out.sections) |*s| {
        if (std.mem.startsWith(u8, s.name, ".pdata")) {
            try testing.expectEqual(@as(u64, 12), s.size);
            try testing.expectEqual(@as(u32, 3), s.reloc_count);
            unwind += 1;
        }
        if (std.mem.startsWith(u8, s.name, ".xdata")) unwind += 1;
    }
    try testing.expectEqual(@as(u32, 2), unwind);

    _ = try whole(
        \\.globl f
        \\.def f
        \\.scl 2
        \\.type 32
        \\.endef
        \\f:
        \\.seh_proc f
        \\sub sp, sp, #64
        \\.seh_stackalloc 64
        \\stp x29, x30, [sp, #-16]!
        \\.seh_save_fplr_x 16
        \\mov x29, sp
        \\.seh_set_fp
        \\sub sp, sp, #32
        \\.seh_stackalloc 32
        \\stp x19, x20, [sp, #0]
        \\.seh_save_regp x19, 0
        \\str x21, [sp, #16]
        \\.seh_save_reg x21, 16
        \\str d8, [sp, #24]
        \\.seh_save_freg d8, 24
        \\add x29, sp, #32
        \\.seh_add_fp 32
        \\nop
        \\.seh_nop
        \\.seh_endprologue
        \\bl g
        \\.seh_startepilogue
        \\sub sp, x29, #32
        \\.seh_add_fp 32
        \\ldp x19, x20, [sp, #0]
        \\.seh_save_regp x19, 0
        \\ldp x29, x30, [sp], #16
        \\.seh_save_fplr_x 16
        \\add sp, sp, #64
        \\.seh_stackalloc 64
        \\.seh_endepilogue
        \\ret
        \\.seh_endproc
        \\adrp x0, x+4
        \\add x0, x0, :lo12:x+4
        \\ldr x1, [x0, :lo12:y]
    , arm_coff);
}

test "unwind information of ARM64 for a function with many ways out" {
    const out = try whole(
        "f:\n.seh_proc f\nstp x29, x30, [sp, #-16]!\n.seh_save_fplr_x 16\n.seh_endprologue\n" ++
            ".seh_startepilogue\nldp x29, x30, [sp], #16\n.seh_save_fplr_x 16\n.seh_endepilogue\nret\n" ** 40 ++
            ".seh_endproc\n",
        arm_coff,
    );
    for (out.sections) |s| {
        if (!std.mem.eql(u8, s.name, ".xdata")) continue;
        try testing.expectEqual(@as(usize, 4 * (2 + 40 + 1)), s.bytes.len);
        // The length; both numbers in a word of their own; then where each begins, all with the codes of
        // the prologue.
        for ([_]u32{ 1 + 2 * 40, 40 | (1 << 16), 1, 3 }, 0..) |want, k| try testing.expectEqual(want, std.mem.readInt(u32, s.bytes[4 * k ..][0..4], .little));
        try testing.expectEqualSlices(u8, "\x81\xe4\xe3\xe3", s.bytes[s.bytes.len - 4 ..]);
        return;
    }
    return error.TestUnexpectedResult;
}

test "C for the Mac" {
    const data =
        \\.section __TEXT,__text,regular,pure_instructions
        \\.build_version macos, 14, 0 sdk_version 14, 2
        \\.globl _f
        \\.weak_definition _f
        \\.private_extern _f
        \\.p2align 2
        \\_f:
        \\.cfi_startproc
        \\nop
        \\.cfi_def_cfa_offset 16
        \\nop
        \\.cfi_endproc
        \\Ltemp: nop
        \\.section __TEXT,__cstring,cstring_literals
        \\L_.str: .asciz "text"
        \\.section __DATA,__thread_vars,thread_local_variables
        \\.globl _t
        \\.p2align 3
        \\_t: .quad __tlv_bootstrap
        \\.quad 0
        \\.quad _t$tlv$init
        \\.tbss _t$tlv$init, 4, 2
        \\.section __DATA,__mod_init_func,mod_init_funcs
        \\.p2align 3
        \\.quad _f
        \\.section __DATA,__data
        \\_d: .quad L_.str
        \\.long _f-_d
        \\.no_dead_strip _d
        \\.zerofill __DATA,__bss,_z,16,3
        \\.comm _c,8,3
        \\.weak_reference _w
        \\.quad _w
        \\.section __DWARF,__debug_info,regular,debug
        \\.long Lend-Lstart
        \\Lstart: .quad _f
        \\Lend:
        \\.subsections_via_symbols
    ;
    for ([_]Target{ macho64, arm_macho }) |t| {
        const out = try whole(data, t);
        try testing.expectEqual(@as(u32, 1), out.flags & 1);
        try testing.expectEqual(@as(u32, 1), out.platform);
    }
    // The linker may move _b away from _a, but not the end of _a.
    const atoms = try whole("_a: .long 0\nLend:\n_b: .long Lend-_a\n.long _b-_a\n.subsections_via_symbols\n", macho64);
    try testing.expectEqualSlices(u8, "\x00\x00\x00\x00\x04\x00\x00\x00\x00\x00\x00\x00", atoms.sections[0].bytes);
    try testing.expectEqual(@as(usize, 1), atoms.relocs.len);
    try testing.expectEqual(@as(u64, 8), atoms.relocs[0].offset);
    try testing.expectEqualStrings("_a", atoms.symbols[atoms.relocs[0].minus.?].name);
    _ = try whole("_f: bl _g\nadrp x0, _x@PAGE+8\nadd x0, x0, _x@PAGEOFF+8\nldr x0, [x0, _y@GOTPAGEOFF]\n", arm_macho);
    _ = try whole("_f: call _g\nmovq _y@GOTPCREL(%rip), %rax\nleaq _x+8(%rip), %rax\nmovl $1, _x(%rip)\n", macho64);
}

test "refused" {
    for ([_][]const u8{
        "movq %rax, %eax",       "frobnicate %rax", "movb $1, %rax",       "jmp .Lnowhere", ".unknown 1", ".include \"x\"", "mov %rax",
        "leaq (%rax,%rsp), %rcx", "1f:",             ".macro m\nnop",       ".if 1",         ".byte 300",  ".quad a-b",      "x: nop\nx: nop",
        ".section .bss\n.long 1", ".cfi_startproc",  "vgatherdps %xmm0, (%rax), %xmm1",
    }) |x| try refused(x, elf64);
    for ([_][]const u8{
        "add x0, w1, w2", "mov x0, #0x12345678", "ldr x0, [x1, #3000001]", "add x0, x1, #5000", "ld1d {z0.d}, p8/z, [x0]", "stp x0, x1, [sp, #12]",
        "and x0, x1, #5", "b.xx f",             "mov x0",                 "adrp x0, #5",       "ldr x0, [w1]",
    }) |x| try refused(x, arm_elf);
}

test "too little memory" {
    var diag: types.Diag = .{};
    var k: usize = 256;
    while (true) : (k *= 2) {
        const out = root.assemble(lib_x86_64, .{ .target = elf64 }, Room.mem[0..k], &diag) catch |err| {
            try testing.expectEqual(error.NoSpace, err);
            continue;
        };
        var room: usize = 64;
        while (true) : (room *= 2) {
            _ = root.object.write(&out, elf64, Room.file[0..room]) catch |err| {
                try testing.expectEqual(error.NoSpace, err);
                continue;
            };
            break;
        }
        break;
    }
}

const z64: Target = .{ .arch = .s390x, .format = .elf };

test "s390x" {
    const all = [_]struct { []const u8, []const u8 }{
        .{ "lgr %r11,%r15", "\xb9\x04\x00\xbf" },
        .{ "aghi %r15,-160", "\xa7\xfb\xff\x60" },
        .{ "stmg %r6,%r15,48(%r15)", "\xeb\x6f\xf0\x30\x00\x24" },
        .{ "lmg %r11,%r15,248(%r11)", "\xeb\xbf\xb0\xf8\x00\x04" },
        .{ "br %r14", "\x07\xfe" },
        .{ "lg %r1,0(%r1)", "\xe3\x10\x10\x00\x00\x04" },
        .{ "la %r2,8(%r3)", "\x41\x20\x30\x08" },
        .{ "la %r1,0(%r2,%r3)", "\x41\x12\x30\x00" },
        .{ "lay %r1,-8(%r15)", "\xe3\x10\xff\xf8\xff\x71" },
        .{ "svc 1", "\x0a\x01" },
        .{ "ear %r1,%a0", "\xb2\x4f\x00\x10" },
        .{ "sllg %r1,%r1,32", "\xeb\x11\x00\x20\x00\x0d" },
        .{ "larl %r1,.", "\xc0\x10\x00\x00\x00\x00" },
        .{ "j .+4", "\xa7\xf4\x00\x02" },
        .{ "jgne .-2", "\xc0\x74\xff\xff\xff\xff" },
        .{ "cs %r1,%r2,0(%r3)", "\xba\x12\x30\x00" },
        .{ "mvc 0(8,%r1),4(%r2)", "\xd2\x07\x10\x00\x20\x04" },
        .{ "xc 160(8,%r15),160(%r15)", "\xd7\x07\xf0\xa0\xf0\xa0" },
        .{ "lghi %r2,0", "\xa7\x29\x00\x00" },
        .{ "cgrjne %r1,%r2,.+8", "\xec\x12\x00\x04\x60\x64" },
        .{ "cghi %r2,-4095", "\xa7\x2f\xf0\x01" },
        .{ "risbg %r1,%r2,32,191,0", "\xec\x12\x20\xbf\x00\x55" },
        .{ "adbr %f0,%f2", "\xb3\x1a\x00\x02" },
        .{ "cgdbr %r2,5,%f0", "\xb3\xa9\x50\x20" },
        .{ "madbr %f0,%f2,%f4", "\xb3\x1e\x00\x24" },
        .{ "locgrne %r1,%r2", "\xb9\xe2\x70\x12" },
        .{ "tm 7(%r2),128", "\x91\x80\x20\x07" },
        .{ "llilh %r1,0x1234", "\xa5\x1e\x12\x34" },
        .{ "iilf %r1,0x12345678", "\xc0\x19\x12\x34\x56\x78" },
        .{ ".long 1; .short 2; .byte 3; .quad 4", "\x00\x00\x00\x01\x00\x02\x03\x00\x00\x00\x00\x00\x00\x00\x04" },
    };
    for (all) |x| try expectBytes(x[1], x[0], z64);
    try expectKinds(&.{
        .{ "brasl %r14,f@PLT", 20, 2 },
        .{ "larl %r1,x+4", 19, 6 },
        .{ "lgrl %r1,x@GOTENT", 26, 2 },
        .{ "larl %r12,_GLOBAL_OFFSET_TABLE_", 21, 2 },
        .{ "lg %r1,x@GOT(%r12)", 58, 0 },
        .{ ".quad x@NTPOFF", 51, 0 },
        .{ ".quad x", 22, 0 },
        .{ ".long x-.", 5, 0 },
    }, z64);
    _ = try whole("f: .cfi_startproc; stmg %r11,%r15,88(%r15); .cfi_offset %r14,-48; aghi %r15,-160; .cfi_def_cfa_offset 320; jne f; brasl %r14,g@PLT; br %r14; .cfi_endproc; .align 8; x: .quad f", z64);
    for ([_][]const u8{ "lgr %r1", "lgr %r16,%r1", "la %r1,4096(%r2)", "aghi %r1,40000", "j .+1", "mvc 0(257,%r1),0(%r2)", "vl %v32,0(%r1)" }) |x| try refused(x, z64);
}

const mips32: Target = .{ .arch = .mips, .format = .elf };
const mips32el: Target = .{ .arch = .mipsel, .format = .elf };
const mips64: Target = .{ .arch = .mips64, .format = .elf };

test "MIPS" {
    const all = [_]struct { []const u8, []const u8 }{
        .{ "addiu $sp,$sp,-32", "\x27\xbd\xff\xe0" },
        .{ "move $fp,$zero", "\x00\x00\xf0\x25" },
        .{ "jr $ra", "\x03\xe0\x00\x08\x00\x00\x00\x00" },
        .{ ".set noreorder; jr $31", "\x03\xe0\x00\x08" },
        .{ ".set mips32r6; jr $ra", "\x03\xe0\x00\x09\x00\x00\x00\x00" },
        .{ "and $sp,-8", "\x24\x01\xff\xf8\x03\xa1\xe8\x24" },
        .{ "subu $sp,$sp,16", "\x27\xbd\xff\xf0" },
        .{ "lw $t9,0($sp)", "\x8f\xb9\x00\x00" },
        .{ "jalr $t9", "\x03\x20\xf8\x09\x00\x00\x00\x00" },
        .{ "beq $a3,$zero,.+8", "\x10\xe0\x00\x01\x00\x00\x00\x00" },
        .{ "bal .+12", "\x04\x11\x00\x02\x00\x00\x00\x00" },
        .{ "li $v0,4120", "\x24\x02\x10\x18" },
        .{ "li $2,0x12345678", "\x3c\x02\x12\x34\x34\x42\x56\x78" },
        .{ "syscall", "\x00\x00\x00\x0c" },
        .{ "break", "\x00\x00\x00\x0d" },
        .{ "ll $2,0($4)", "\xc0\x82\x00\x00" },
        .{ "sc $2,($4)", "\xe0\x82\x00\x00" },
        .{ "sync", "\x00\x00\x00\x0f" },
        .{ "mul $2,$4,$5", "\x70\x85\x10\x02" },
        .{ "add.d $f0,$f12,$f14", "\x46\x2e\x60\x00" },
        .{ "c.olt.d $f12,$f14", "\x46\x2e\x60\x34" },
        .{ "rdhwr $3,$29", "\x7c\x03\xe8\x3b" },
        .{ "sw $4,0x12344($5)", "\x3c\x01\x00\x01\x00\x25\x08\x21\xac\x24\x23\x44" },
        .{ "div $2,$4,$5", "\x00\x05\x01\xf4\x00\x85\x00\x1a\x00\x00\x10\x12" },
        .{ ".word 1; .half 2; .byte 3", "\x00\x00\x00\x01\x00\x02\x03" },
    };
    for (all) |x| try expectBytes(x[1], x[0], mips32);
    try expectBytes("\xe0\xff\xbd\x27", "addiu $sp,$sp,-32", mips32el);
    for ([_]struct { []const u8, []const u8 }{
        .{ "daddiu $sp,$sp,-16", "\x67\xbd\xff\xf0" },
        .{ "sd $gp,0($sp)", "\xff\xbc\x00\x00" },
        .{ "dli $2,0x123456789", "\x3c\x02\x00\x01\x34\x42\x23\x45\x00\x02\x14\x38\x34\x42\x67\x89" },
        .{ "dext $2,$3,0,32", "\x7c\x62\xf8\x03" },
        .{ "dsll $2,$2,40", "\x00\x02\x12\x3c" },
        .{ "move $t0,$a4", "\x01\x00\x60\x25" },
    }) |x| try expectBytes(x[1], x[0], mips64);
    try expectKinds(&.{
        .{ "lui $2,%hi(x)", 5, 0 },
        .{ "lw $2,%lo(x+4)($2)", 6, 4 },
        .{ "jal x", 4, 0 },
        .{ "b x", 10, -4 },
        .{ ".word x", 2, 0 },
        .{ ".gpword x", 12, 0 },
        .{ "lw $25,%call16(x)($gp)", 11, 0 },
        .{ ".set noreorder; .abicalls; jal x", 19, 0 },
        .{ ".word x-.", 248, 0 },
    }, mips32);
    try expectKinds(&.{
        .{ "lui $28,%hi(%neg(%gp_rel(f)))", 0x05_18_07, 0 },
        .{ "daddiu $28,$28,%lo(%neg(%gp_rel(f)))", 0x06_18_07, 0 },
        .{ ".gpdword x", 0x12_0c, 0 },
        .{ "ld $2,%got_page(x)($gp)", 20, 0 },
        .{ ".dword x", 18, 0 },
    }, mips64);
    _ = try whole(".set noreorder; .ent f; f: .frame $sp,0,$ra; .cfi_startproc; .cpload $25; addiu $sp,$sp,-32; .cfi_def_cfa_offset 32; sw $31,28($sp); .cfi_offset $31,-4; .set reorder; bnez $4,f; blt $4,$5,f; jr $31; .cfi_endproc; .end f; .set pic,1; .align 3; x: .dword 1", mips32);
    for ([_][]const u8{ "addu $1", "addu $2,$3,$32", "addiu $2,$3,40000", "daddu $2,$2,$2", ".set noat; blt $2,$3,.", "seleqz $2,$3,$4", "ll $2,x-y($2)", "lw $2,%hi(%lo(x))($2)" }) |x| try refused(x, mips32);
}

const p64: Target = .{ .arch = .powerpc64, .format = .elf };
const p64le: Target = .{ .arch = .powerpc64le, .format = .elf };
const p32: Target = .{ .arch = .powerpc, .format = .elf };

test "ARM64 with the most significant byte first" {
    var big = arm_elf;
    big.big = true;
    // Only the data turns.
    try expectBytes("\xc0\x03\x5f\xd6\x02\x00\x00\x14\x01\x02\x03\x04\x1f\x20\x03\xd5", "ret; b 1f; .long 0x01020304; 1: .inst 0xd503201f", big);
    try expectBytes("\x01\x02\x03\x04\x05\x06\x07\x08", ".quad 0x0102030405060708", big);
    const out = try run("bl f; .quad f", big);
    const file = try root.object.write(&out, big, &Room.file);
    try testing.expect(std.mem.startsWith(u8, file, "\x7fELF\x02\x02\x01"));
}

test "RISC-V with the most significant byte first" {
    for ([_]root.Arch{ .riscv64, .riscv32 }) |arch| {
        const big: Target = .{ .arch = arch, .format = .elf, .big = true };
        // Only the data turns.
        try expectBytes("\x67\x80\x00\x00\x01\x02\x03\x04\x13\x00\x00\x00\x01\x00\x01\x00", "ret; .long 0x01020304; .insn 4, 0x13; .insn 2, 1; c.nop", big);
        const out = try run("call f; .long f", big);
        const file = try root.object.write(&out, big, &Room.file);
        try testing.expect(std.mem.startsWith(u8, file, if (arch == .riscv64) "\x7fELF\x02\x02\x01" else "\x7fELF\x01\x02\x01"));
    }
}

test "PowerPC" {
    const all = [_]struct { []const u8, u32 }{
        .{ "mflr 0", 0x7c08_02a6 },             .{ "std 0,16(1)", 0xf801_0010 },         .{ "stdu %r1,-32(%r1)", 0xf821_ffe1 },
        .{ "blr", 0x4e80_0020 },                .{ "bctrl", 0x4e80_0421 },               .{ "mtctr r12", 0x7d89_03a6 },
        .{ "nop", 0x6000_0000 },                .{ "li 3,0", 0x3860_0000 },              .{ "lis r3,0x8000", 0x3c60_8000 },
        .{ "cmpwi cr7,3,0", 0x2f83_0000 },      .{ "cmpdi 3,0", 0x2c23_0000 },           .{ "cmpw 3,4", 0x7c03_2000 },
        .{ "bnelr cr7", 0x4c9e_0020 },          .{ "bns+ .+8", 0x40e3_0008 },            .{ "bne- cr0,.-8", 0x40c2_fff8 },
        .{ "bdnz .-4", 0x4200_fffc },           .{ "bcl 20,31,.+4", 0x429f_0005 },       .{ "b .+12", 0x4800_000c },
        .{ "clrrdi 1,1,4", 0x7821_06e4 },       .{ "sldi 3,3,3", 0x7863_1f24 },          .{ "srdi 3,3,32", 0x7863_0022 },
        .{ "clrldi 3,3,32", 0x7863_0020 },      .{ "slwi 3,3,2", 0x5463_103a },          .{ "srwi 3,3,31", 0x5463_0ffe },
        .{ "lwarx 5,0,3", 0x7ca0_1828 },        .{ "stwcx. 6,0,3", 0x7cc0_192d },        .{ "lwsync", 0x7c20_04ac },
        .{ "sync", 0x7c00_04ac },               .{ "isync", 0x4c00_012c },               .{ "trap", 0x7fe0_0008 },
        .{ "sc", 0x4400_0002 },                 .{ "crclr 4*cr1+eq", 0x4cc6_3182 },      .{ "fmr f1,f2", 0xfc20_1090 },
        .{ "fmadd 1,2,3,4", 0xfc22_20fa },      .{ "mfcr 3", 0x7c60_0026 },              .{ "mfocrf 3,128", 0x7c78_0026 },
        .{ "xxlor vs1,vs2,vs3", 0xf022_1c90 },  .{ "lxvd2x 0,0,3", 0x7c00_1e98 },        .{ "mr 3,4", 0x7c83_2378 },
        .{ "add. 3,4,5", 0x7c64_2a15 },         .{ "neg 3,3", 0x7c63_00d0 },             .{ "subf 3,4,5", 0x7c64_2850 },
        .{ "sub 3,5,4", 0x7c64_2850 },          .{ "isel 3,4,5,2", 0x7c64_289e },        .{ "lwz 3,4*2(1)", 0x8061_0008 },
        .{ "addis 3,4,(0x12348000)@ha", 0x3c64_1235 }, .{ "lwz 3,(8+8)(1)", 0x8061_0010 }, .{ "ld 3,-8(1)", 0xe861_fff8 },
    };
    for (all) |x| {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, x[1], .big);
        try expectBytes(&b, x[0], p64);
        std.mem.writeInt(u32, &b, x[1], .little);
        try expectBytes(&b, x[0], p64le);
    }
    try expectBytes("\x00\x00\x00\x01\x00\x02\x03", ".long 1; .short 2; .byte 3", p32);
    const kinds: Kinds = &.{
        .{ "bl f", 10, 0 },                     .{ "beq f", 11, 0 },                     .{ "addis 3,2,x@toc@ha", 50, 0 },
        .{ "ld 3,x@toc@l(3)", 64, 0 },          .{ "addi 3,3,x@toc@l", 48, 0 },          .{ "ld 3,x@got@l(3)", 59, 0 },
        .{ "addis 3,13,x@tprel@ha", 72, 0 },    .{ "ld 3,x@got@tprel@l(3)", 88, 0 },     .{ "add 3,3,x@tls", 67, 0 },
        .{ ".quad x", 38, 0 },                  .{ ".long x-.", 26, 0 },                 .{ "bl f@notoc", 116, 0 },
        .{ "lis 3,x+4@ha", 6, 4 },
    };
    try expectKinds(kinds, p64le);
    try expectKinds(kinds, p64);
    // Half an instruction sits at its end, and counts from there.
    try expectKinds(&.{ .{ "1: nop; addis 2,12,.TOC.-1b@ha", 252, 6 }, .{ "addi 2,2,.TOC.-.@l", 250, 2 } }, p64);
    try expectKinds(&.{.{ "1: nop; addis 2,12,.TOC.-1b@ha", 252, 4 }}, p64le);
    try expectKinds(&.{ .{ "lwz 3,x@got@tprel@l(3)", 88, 0 }, .{ "bl f@plt", 18, 0 }, .{ "bl f@local", 23, 0 }, .{ "lis 3,x@ha", 6, 0 } }, p32);
    _ = try whole(".abiversion 2; .globl f; .type f,@function; f: addis 2,12,.TOC.-f@ha; addi 2,2,.TOC.-f@l; .localentry f,.-f; .cfi_startproc; mflr 0; std 0,16(1); .cfi_offset lr,16; stdu 1,-32(1); .cfi_def_cfa_offset 32; bl g; nop; blr; .cfi_endproc", p64le);
    for ([_][]const u8{ "add 3,4", "addi 3,4,40000", "ld 3,2(1)", "lwz 3,4", "li 32,0", "slwi 3,3,32", "bogus 1", "b 4", "ld 3,x@nothing(2)" }) |x| try refused(x, p64le);
    for ([_][]const u8{ "ld 3,0(1)", "sldi 3,3,1" }) |x| try refused(x, p32);
}

const sparc: Target = .{ .arch = .sparc64, .format = .elf };

test "SPARC" {
    const all = [_]struct { []const u8, []const u8 }{
        .{ "save %sp,-176,%sp", "\x9d\xe3\xbf\x50" },
        .{ "ret", "\x81\xc7\xe0\x08" },
        .{ "retl", "\x81\xc3\xe0\x08" },
        .{ "restore", "\x81\xe8\x00\x00" },
        .{ "nop", "\x01\x00\x00\x00" },
        .{ "mov %i0,%o0", "\x90\x10\x00\x18" },
        .{ "mov 1, %g1 ! exit", "\x82\x10\x20\x01" },
        .{ "add %o0,%o1,%o0", "\x90\x02\x00\x09" },
        .{ "sub %i1, 192 + 2047, %o1", "\x92\x26\x68\xbf" },
        .{ "sethi %hi(0x12345678),%g1", "\x03\x04\x8d\x15" },
        .{ "or %g1,%lo(0x12345678),%o0", "\x90\x10\x62\x78" },
        .{ "set 0x12345678,%g1", "\x03\x04\x8d\x15\x82\x10\x62\x78" },
        .{ "cmp %o0,0", "\x80\xa2\x20\x00" },
        .{ "bne,pt %xcc,.+8", "\x12\x68\x00\x02" },
        .{ "bcs,pn %xcc, 1f; 1:", "\x0a\x60\x00\x01" },
        .{ "brz,pt %o0,.+8", "\x02\xca\x00\x02" },
        .{ "brnz %o1, .+8", "\x0a\xca\x40\x02" },
        .{ "ba,a .-4", "\x30\xbf\xff\xff" },
        .{ "fbe,a,pt %fcc1,.+8", "\x33\x58\x00\x02" },
        .{ "cas [%o0],%o1,%o2", "\xd5\xe2\x10\x09" },
        .{ "casa [%o0] #ASI_P,%o1,%o2", "\xd5\xe2\x10\x09" },
        .{ "ldxa [%g1] 0x88,%o0", "\xd0\xd8\x51\x00" },
        .{ "ldd [%sp+2175],%f0", "\xc1\x1b\xa8\x7f" },
        .{ "ldx [%fp + 176 + 2047], %o4", "\xd8\x5f\xa8\xaf" },
        .{ "stx %o0,[%g3-8]", "\xd0\x70\xff\xf8" },
        .{ "clr [%o0+%o1]", "\xc0\x22\x00\x09" },
        .{ "clr %o0", "\x90\x10\x00\x00" },
        .{ "dec %o1", "\x92\x22\x60\x01" },
        .{ "neg %o0", "\x90\x20\x00\x08" },
        .{ "faddd %f0,%f2,%f4", "\x89\xa0\x08\x42" },
        .{ "fmovd %f32,%f2", "\x85\xa0\x00\x41" },
        .{ "fcmpd %fcc0,%f0,%f2", "\x81\xa8\x0a\x42" },
        .{ "fmovdl %fcc0,%f2,%f0", "\x81\xa9\x00\x42" },
        .{ "move %icc,1,%o0", "\x91\x64\x60\x01" },
        .{ "movrz %o0,1,%o1", "\x93\x7a\x24\x01" },
        .{ "srax %o0,63,%o0", "\x91\x3a\x30\x3f" },
        .{ "t 0x6d", "\x91\xd0\x20\x6d" },
        .{ "ta 5", "\x91\xd0\x20\x05" },
        .{ "tne %xcc,6", "\x93\xd0\x30\x06" },
        .{ "rd %pc,%g5", "\x8b\x41\x40\x00" },
        .{ "rd %ccr,%g0", "\x81\x40\x80\x00" },
        .{ "membar #StoreLoad", "\x81\x43\xe0\x02" },
        .{ "membar #StoreLoad|#StoreStore", "\x81\x43\xe0\x0a" },
        .{ "flushw", "\x81\x58\x00\x00" },
        .{ "iflush %g2+0", "\x81\xd8\xa0\x00" },
        .{ "jmp %g4", "\x81\xc1\x00\x00" },
        .{ "call %g2", "\x9f\xc0\x80\x00" },
        .{ "illtrap 0", "\x00\x00\x00\x00" },
        .{ ".word 1; .half 2; .byte 3; .xword 4; .uaxword 5", "\x00\x00\x00\x01\x00\x02\x03\x00\x00\x00\x00\x00\x00\x00\x04\x00\x00\x00\x00\x00\x00\x00\x05" },
    };
    for (all) |x| try expectBytes(x[1], x[0], sparc);
    try expectKinds(&.{
        .{ "call f", 7, 0 },
        .{ "call f@PLT", 18, 0 },
        .{ "sethi %hi(x),%o0", 9, 0 },
        .{ "or %o0,%lo(x+4),%o0", 12, 4 },
        .{ "sethi %pc22(_DYNAMIC-4),%o0", 17, -4 },
        .{ "add %o0,%pc10(_DYNAMIC+4),%o0", 16, 4 },
        .{ "sethi %got22(x),%o0", 15, 0 },
        .{ "sethi %tle_hix22(x),%o0", 72, 0 },
        .{ "xor %o0,%tle_lox10(x),%o0", 73, 0 },
        .{ "bne %xcc,x", 41, 0 },
        .{ "brz %o0,x", 40, 0 },
        .{ ".xword x", 32, 0 },
        .{ ".word x-.", 6, 0 },
    }, sparc);
    _ = try whole("f: .cfi_startproc; save %sp,-176,%sp; .cfi_window_save; .cfi_register 15,31; .cfi_def_cfa_register 30; bne f; nop; ldx [%l7+%o0],%o0,%gdop(main); ret; restore; .cfi_endproc; .align 8; x: .xword f; .type f,#function", sparc);
    for ([_][]const u8{ "add %o0,%o1", "add %o0,4096,%o0", "mov %q1,%o0", "faddd %f0,%f1,%f2", "ldd [%o0],%o1", "sll %o0,32,%o0", "b .+2", "bne %fcc0,.", "vis %o0", "cas [%o0+8],%o1,%o2" }) |x| try refused(x, sparc);
}

const sparc32: Target = .{ .arch = .sparc, .format = .elf };

test "SPARC of 32 bits" {
    const all = [_]struct { []const u8, []const u8 }{
        .{ "save %sp,-96,%sp", "\x9d\xe3\xbf\xa0" },
        .{ "bne .+8", "\x12\x80\x00\x02" },
        .{ "bleu,a .+8", "\x28\x80\x00\x02" },
        .{ "fbue .+8", "\x15\x80\x00\x02" },
        .{ "unimp 12", "\x00\x00\x00\x0c" },
        .{ "jmp %i7+12", "\x81\xc7\xe0\x0c" },
        .{ "umul %o0,%o1,%o0", "\x90\x52\x00\x09" },
        .{ "udiv %o0,%o1,%o0", "\x90\x72\x00\x09" },
        .{ "rd %y,%o1", "\x93\x40\x00\x00" },
        .{ "wr %g0,%o0,%y", "\x81\x80\x00\x08" },
        .{ "ldstub [%sp-1],%g0", "\xc0\x6b\xbf\xff" },
        .{ "swap [%o0],%o1", "\xd2\x7a\x00\x00" },
        .{ "casa [%o0] 10,%o1,%o2", "\xd5\xe2\x01\x49" },
        .{ "ldd [%fp-8],%o0", "\xd0\x1f\xbf\xf8" },
        .{ "std %f0,[%sp+72]", "\xc1\x3b\xa0\x48" },
        .{ "ta 0x10", "\x91\xd0\x20\x10" },
        .{ ".word 1; .nword 2; .half 3", "\x00\x00\x00\x01\x00\x00\x00\x02\x00\x03" },
    };
    for (all) |x| try expectBytes(x[1], x[0], sparc32);
    try expectKinds(&.{
        .{ "ba,a x", 8, 0 },
        .{ "call x", 7, 0 },
        .{ "ld [%o0+%lo(x)],%o0", 12, 0 },
        .{ ".word x", 3, 0 },
        .{ ".word x-.", 6, 0 },
        .{ "sethi %tie_hi22(x),%o0", 67, 0 },
        .{ "ld [%o0+%o1],%o0,%tie_ld(x)", 69, 0 },
    }, sparc32);
    _ = try whole("f: .cfi_startproc; save %sp,-96,%sp; .cfi_window_save; .cfi_register 15,31; .cfi_def_cfa_register 30; call g; nop; unimp 8; jmp %i7+12; restore; .cfi_endproc; .word f", .{ .arch = .sparc, .format = .elf, .v8plus = true });
}

const avr_elf: Target = .{ .arch = .avr, .format = .elf };

test "AVR" {
    const all = [_]struct { []const u8, []const u8 }{
        .{ "ldi r24,0x10", "\x80\xe1" },         .{ "rjmp .", "\x00\xc0" },               .{ "rjmp .-2", "\xff\xcf" },
        .{ "brne .-4", "\xf1\xf7" },              .{ "push r28", "\xcf\x93" },             .{ "in r28,0x3d", "\xcd\xb7" },
        .{ "in r28,__SP_L__", "\xcd\xb7" },       .{ "out 0x3e,r29", "\xde\xbf" },         .{ "movw r30,r24", "\xfc\x01" },
        .{ "movw r31:r30,r25:r24", "\xfc\x01" },  .{ "adiw r24,1", "\x01\x96" },           .{ "adiw Z,1", "\x31\x96" },
        .{ "lds r24,0x100", "\x80\x91\x00\x01" }, .{ "sts 0x100,r24", "\x80\x93\x00\x01" }, .{ "ldd r24,Y+1", "\x89\x81" },
        .{ "std Y+1,r24", "\x89\x83" },           .{ "ld r24,X+", "\x8d\x91" },            .{ "st -Y,r24", "\x8a\x93" },
        .{ "ld r24,Z", "\x80\x81" },              .{ "cli", "\xf8\x94" },                  .{ "sei", "\x78\x94" },
        .{ "ret", "\x08\x95" },                   .{ "lpm r24,Z+", "\x85\x91" },           .{ "lpm", "\xc8\x95" },
        .{ "clr r1", "\x11\x24" },                .{ "clr __zero_reg__", "\x11\x24" },     .{ "sbi 5,5", "\x2d\x9a" },
        .{ "call 0x100", "\x0e\x94\x80\x00" },  .{ "sbiw r28,16", "\x60\x97" },          .{ "ser r16", "\x0f\xef" },
        .{ "ldi r24,lo8(0x1234)", "\x84\xe3" },   .{ "subi r24,lo8(-(1))", "\x8f\x5f" },   .{ "icall", "\x09\x95" },
        .{ ".word 1 $ .long 2", "\x01\x00\x02\x00\x00\x00" }, .{ "breq 1f $ nop $ 1:", "\x09\xf0\x00\x00" },
        .{ "ldi r24,lo8(b-a) $ a: nop $ b:", "\x82\xe0\x00\x00" }, .{ "nop ; what stands here", "\x00\x00" },
    };
    for (all) |x| try expectBytes(x[1], x[0], avr_elf);
    try expectKinds(&.{
        .{ "ldi r24,lo8(x)", 6, 0 },
        .{ "ldi r25,hi8(x+2)", 7, 2 },
        .{ "subi r24,lo8(-(x))", 9, 0 },
        .{ "sbci r25,hi8(-(x+1))", 10, 1 },
        .{ "ldi r30,lo8(gs(f))", 24, 0 },
        .{ "ldi r30,pm_lo8(f)", 12, 0 },
        .{ "ldi r31,hi8(pm(f))", 13, 0 },
        .{ "ldi r24,hhi8(x)", 22, 0 },
        .{ "call f", 18, 0 },
        .{ "rcall f", 3, 0 },
        .{ "brne f", 2, 0 },
        .{ "lds r24,x", 4, 0 },
        .{ "in r24,x", 34, 0 },
        .{ "sbi x,1", 35, 0 },
        .{ "ldd r24,Y+x", 20, 0 },
        .{ "adiw r24,x", 21, 0 },
        .{ ".word gs(f)", 5, 0 },
        .{ ".word x", 4, 0 },
        .{ ".long x", 1, 0 },
        .{ ".byte lo8(x)", 27, 0 },
    }, avr_elf);
    _ = try whole("f: .cfi_startproc $ push r28 $ .cfi_def_cfa_offset 4 $ .cfi_offset 28,-3 $ rcall f $ pop r28 $ ret $ .cfi_endproc $ .arch avr5", avr_elf);
    for ([_][]const u8{ "ldi r15,1", "adiw r23,1", "ldd r24,X+1", "in r1,64", "rjmp .+1", "movw r1,r2", "ld r26,X+", "mov r32,r0", "vadd r1,r2", "lpm r1,X" }) |x| try refused(x, avr_elf);
}

const bpf_elf: Target = .{ .arch = .bpfel, .format = .elf };

test "BPF" {
    const all = [_]struct { []const u8, []const u8 }{
        // As clang and the kernel spell them.
        .{ "r1 = r2", "\xbf\x21\x00\x00\x00\x00\x00\x00" },
        .{ "w1 = w2", "\xbc\x21\x00\x00\x00\x00\x00\x00" },
        .{ "r1 = -5", "\xb7\x01\x00\x00\xfb\xff\xff\xff" },
        .{ "r0 = 0", "\xb7\x00\x00\x00\x00\x00\x00\x00" },
        .{ "r1 = -r1", "\x87\x01\x00\x00\x00\x00\x00\x00" },
        .{ "w3 += 0xffffffff", "\x04\x03\x00\x00\xff\xff\xff\xff" },
        .{ "r3 -= r4", "\x1f\x43\x00\x00\x00\x00\x00\x00" },
        .{ "r3 <<= 32", "\x67\x03\x00\x00\x20\x00\x00\x00" },
        .{ "r3 s>>= 32", "\xc7\x03\x00\x00\x20\x00\x00\x00" },
        .{ "r3 s/= r4", "\x3f\x43\x01\x00\x00\x00\x00\x00" },
        .{ "r3 = (s8)r4", "\xbf\x43\x08\x00\x00\x00\x00\x00" },
        .{ "r3 = be16 r3", "\xdc\x03\x00\x00\x10\x00\x00\x00" },
        .{ "r3 = le64 r3", "\xd4\x03\x00\x00\x40\x00\x00\x00" },
        .{ "r3 = bswap32 r3", "\xd7\x03\x00\x00\x20\x00\x00\x00" },
        .{ "r1 = 0x1122334455667788 ll", "\x18\x01\x00\x00\x88\x77\x66\x55\x00\x00\x00\x00\x44\x33\x22\x11" },
        .{ "r1 = *(u8 *)(r2 + 0)", "\x71\x21\x00\x00\x00\x00\x00\x00" },
        .{ "w1 = *(u32 *)(r2 + 4)", "\x61\x21\x04\x00\x00\x00\x00\x00" },
        .{ "r1 = *(s16 *)(r2 - 4)", "\x89\x21\xfc\xff\x00\x00\x00\x00" },
        .{ "*(u64 *)(r10 - 8) = r1", "\x7b\x1a\xf8\xff\x00\x00\x00\x00" },
        .{ "*(u32 *)(r10 - 4) = 1", "\x62\x0a\xfc\xff\x01\x00\x00\x00" },
        .{ "lock *(u64 *)(r1 + 0) += r2", "\xdb\x21\x00\x00\x00\x00\x00\x00" },
        .{ "r2 = atomic_fetch_add((u64 *)(r1 + 0), r2)", "\xdb\x21\x00\x00\x01\x00\x00\x00" },
        .{ "r2 = xchg_64(r1 + 0, r2)", "\xdb\x21\x00\x00\xe1\x00\x00\x00" },
        .{ "w0 = cmpxchg32_32(r1 + 0, w0, w2)", "\xc3\x21\x00\x00\xf1\x00\x00\x00" },
        .{ "if r1 > 5 goto +1", "\x25\x01\x01\x00\x05\x00\x00\x00" },
        .{ "if w1 s<= w2 goto -1", "\xde\x21\xff\xff\x00\x00\x00\x00" },
        .{ "if r1 & 8 goto +0", "\x45\x01\x00\x00\x08\x00\x00\x00" },
        .{ "goto 1f; exit; 1: exit", "\x05\x00\x01\x00\x00\x00\x00\x00\x95\x00\x00\x00\x00\x00\x00\x00\x95\x00\x00\x00\x00\x00\x00\x00" },
        .{ "gotol 1f; 1:", "\x06\x00\x00\x00\x00\x00\x00\x00" },
        .{ "x: call x", "\x85\x10\x00\x00\xff\xff\xff\xff" },
        .{ "call 14 # bpf_get_current_pid_tgid", "\x85\x00\x00\x00\x0e\x00\x00\x00" },
        .{ "callx r3", "\x8d\x03\x00\x00\x00\x00\x00\x00" },
        // As Solana's tools print them.
        .{ "mov64 r1, r2", "\xbf\x21\x00\x00\x00\x00\x00\x00" },
        .{ "add32 r1, -1", "\x04\x01\x00\x00\xff\xff\xff\xff" },
        .{ "ldxdw r1, [r2+8]", "\x79\x21\x08\x00\x00\x00\x00\x00" },
        .{ "stxb [r10-1], r3", "\x73\x3a\xff\xff\x00\x00\x00\x00" },
        .{ "stw [r10-4], 7", "\x62\x0a\xfc\xff\x07\x00\x00\x00" },
        .{ "jne r1, 0, 1f; 1:", "\x55\x01\x00\x00\x00\x00\x00\x00" },
        .{ "be32 r4", "\xdc\x04\x00\x00\x20\x00\x00\x00" },
        .{ "lddw r1, 1", "\x18\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" },
    };
    for (all) |x| try expectBytes(x[1], x[0], bpf_elf);
    try expectBytes("\x7b\xa1\xff\xf8\x00\x00\x00\x00", "*(u64 *)(r10 - 8) = r1", .{ .arch = .bpfeb, .format = .elf });
    try expectKinds(&.{
        .{ "r1 = x ll", 1, 0 },
        .{ "r1 = x+8 ll", 1, 8 },
        .{ "call f", 10, 0 },
        .{ ".globl f; f: call f", 10, 0 },
        .{ ".quad x", 2, 0 },
        .{ ".long x", 3, 0 },
    }, bpf_elf);
    const v2: Target = .{ .arch = .bpfel, .format = .elf, .bpf = .sbpf2 };
    try expectBytes("\x9e\x21\x00\x00\x00\x00\x00\x00", "lmul64 r1, r2", v2);
    try expectBytes("\x17\x01\x00\x00\x05\x00\x00\x00", "sub64 r1, 5", v2);
    try testing.expectEqual(@as(u32, 2), (try whole("lddw r1, x; call sol_log_; exit", v2)).flags);
    _ = try whole("f: .cfi_startproc; r1 = x+8 ll; call g; call h; if r0 == 0 goto 1f; r0 = 0; 1: exit; .cfi_endproc; h: exit; .data; .quad f", bpf_elf);
    for ([_][]const u8{ "r11 = 0", "r10 = 0", "r1 = w2", "w1 = *(u32 *)(w2 + 0)", "r1 = -r2", "r1 = 0x1ffffffff", "if r1 > 5 goto x", "*(s8 *)(r1 + 0) = r2", "r1 = xchg_64(r1 + 0, r2)", "lmul64 r1, r2", "r1 ?= 5", "goto +40000", "add64 r1", "vadd r1, r2" }) |x| try refused(x, bpf_elf);
    try refused("mul64 r1, r2", v2);
}

const m68k_elf: Target = .{ .arch = .m68k, .format = .elf };

test "68020" {
    const all = [_]struct { []const u8, []const u8 }{
        .{ "nop", "\x4e\x71" },                                 .{ "rts", "\x4e\x75" },
        .{ "move.l 8(%a0),%d0", "\x20\x28\x00\x08" },           .{ "move.l (8,%a0),%d0", "\x20\x28\x00\x08" },
        .{ "movel %a0@(8),%d0", "\x20\x28\x00\x08" },           .{ "MOVE.L (8,A0),D0", "\x20\x28\x00\x08" },
        .{ "move.l %d0,-(%sp)", "\x2f\x00" },                   .{ "movel %d0,%sp@-", "\x2f\x00" },
        .{ "move.l (%sp)+,%d2", "\x24\x1f" },                   .{ "movel %sp@+,%d2", "\x24\x1f" },
        .{ "move.b %d0,-5(%fp)", "\x1d\x40\xff\xfb" },          .{ "moveq #-1,%d0", "\x70\xff" },
        .{ "move.w (4,%a0,%d1.l*4),%d0", "\x30\x30\x1c\x04" },  .{ "movew %a0@(4,%d1:l:4),%d0", "\x30\x30\x1c\x04" },
        .{ "lea 4(%sp),%sp", "\x4f\xef\x00\x04" },              .{ "link.w %fp,#-8", "\x4e\x56\xff\xf8" },
        .{ "unlk %fp", "\x4e\x5e" },                            .{ "addq.l #1,%d0", "\x52\x80" },
        .{ "add.l %d1,%d0", "\xd0\x81" },                       .{ "add.l #1000,%d0", "\x06\x80\x00\x00\x03\xe8" },
        .{ "cmp.l %d1,%d0", "\xb0\x81" },                       .{ "tst.l %d0", "\x4a\x80" },
        .{ "ext.l %d0", "\x48\xc0" },                           .{ "extb.l %d0", "\x49\xc0" },
        .{ "swap %d0", "\x48\x40" },                            .{ "lsl.l #2,%d0", "\xe5\x88" },
        .{ "asr.l %d1,%d0", "\xe2\xa0" },                       .{ "mulu.w %d1,%d0", "\xc0\xc1" },
        .{ "mulu.l %d1,%d0", "\x4c\x01\x00\x00" },              .{ "mulu.l %d1,%d2:%d0", "\x4c\x01\x04\x02" },
        .{ "divul.l %d1,%d2:%d0", "\x4c\x41\x00\x02" },         .{ "divu.l %d1,%d2:%d0", "\x4c\x41\x04\x02" },
        .{ "divsl %d1,%d0", "\x4c\x41\x08\x00" },               .{ "seq %d0", "\x57\xc0" },
        .{ "movem.l %d2-%d3/%a2,-(%sp)", "\x48\xe7\x30\x20" },  .{ "movem.l (%sp)+,%d2-%d3/%a2", "\x4c\xdf\x04\x0c" },
        .{ "bfextu %d0{#8:#4},%d1", "\xe9\xc0\x12\x04" },       .{ "bfffo %d0{#0:#32},%d1", "\xed\xc0\x10\x00" },
        .{ "btst #3,%d0", "\x08\x00\x00\x03" },                 .{ "cas.l %d0,%d1,(%a0)", "\x0e\xd0\x00\x40" },
        .{ "trap #0", "\x4e\x40" },                             .{ "jsr (%a0)", "\x4e\x90" },
        .{ "jmp %a0@", "\x4e\xd0" },                            .{ "move.w %sr,%d0", "\x40\xc0" },
        .{ "move.w #0x2700,%sr", "\x46\xfc\x27\x00" },          .{ "ori.w #0x700,%sr", "\x00\x7c\x07\x00" },
        .{ "move.l %usp,%a0", "\x4e\x68" },                     .{ "fmove.x %fp0,%fp1", "\xf2\x00\x00\x80" },
        .{ "fmove.d 8(%fp),%fp0", "\xf2\x2e\x54\x00\x00\x08" }, .{ "fadd.x %fp1,%fp0", "\xf2\x00\x04\x22" },
        .{ "fmove.l #0,%fpcr", "\xf2\x3c\x90\x00\x00\x00\x00\x00" }, .{ "fmove.l %fpsr,%d0", "\xf2\x00\xa8\x00" },
        .{ "fnop", "\xf2\x80\x00\x00" },                        .{ "nop | what stands here", "\x4e\x71" },
        .{ ".word 1; .long 2", "\x00\x01\x00\x00\x00\x02" },    .{ "1: bra 1b", "\x60\xfe" },
        .{ "bra 1f; 1: nop", "\x60\x00\x00\x02\x4e\x71" },      .{ "beq.s 1f; nop; 1:", "\x67\x02\x4e\x71" },
        .{ "jne 1f; .space 200; 1:", "\x66\x00\x00\xca" ++ "\x00" ** 200 }, .{ "bsr.w 1f; 1:", "\x61\x00\x00\x02" },
        .{ "bne.l 1f; 1:", "\x66\xff\x00\x00\x00\x04" },        .{ "fbeq 1f; nop; 1:", "\xf2\x81\x00\x04\x4e\x71" },
        .{ "1: dbra %d0,1b", "\x51\xc8\xff\xfe" },              .{ "fbne.l 1f; 1:", "\xf2\xce\x00\x00\x00\x04" },
        .{ "move.b 0x10.w,%d0", "\x10\x38\x00\x10" },           .{ "move.b (0x10).w,%d0", "\x10\x38\x00\x10" },
        .{ "jsr (%pc, %a0)", "\x4e\xbb\x88\x00" },              .{ "lea (%a0, %pc), %a0", "\x41\xfb\x88\x00" },
        .{ "lea.l (%pc), %a1", "\x43\xfa\x00\x00" },            .{ "move.l %a1, (%a0, 64)", "\x21\x49\x00\x40" },
        .{ "movem.l %d0 - %a7, (%a0)", "\x48\xd0\xff\xff" },    .{ "movem.l %d2-%d5, -(%sp) // sp -= 16", "\x48\xe7\x3c\x00" },
        .{ "move.l 16+4(%sp), %a0", "\x20\x6f\x00\x14" },
    };
    for (all) |x| try expectBytes(x[1], x[0], m68k_elf);
    try expectKinds(&.{
        .{ "move.l x,%d0", 1, 0 },
        .{ "move.l #x+4,%d0", 1, 4 },
        .{ "move.l x.w,%d0", 2, 0 },
        .{ "lea (x,%pc),%a0", 4, 2 },
        .{ "lea %pc@(x+4),%a0", 4, 6 },
        .{ "lea (x.w,%pc),%a0", 5, 0 },
        .{ "jsr f", 1, 0 },
        .{ "bsr.l f", 4, 0 },
        .{ "jbsr f", 4, 0 },
        .{ "bra.w f", 5, 0 },
        .{ "bne.s f", 6, -1 },
        .{ "bsr.l f@PLTPC", 13, 0 },
        .{ "bsr.l f@PLT", 13, 0 },
        .{ "lea (_GLOBAL_OFFSET_TABLE_@GOTPC,%pc),%a5", 7, 2 },
        .{ "move.l (x@GOTPCREL,%pc),%a0", 7, 2 },
        .{ "move.l x@GOT(%a5),%a0", 10, 0 },
        .{ "move.l x@GOT.w(%a5),%a0", 11, 0 },
        .{ "lea (x@TLSGD,%a5),%a0", 25, 0 },
        .{ "lea (x@TLSLDM,%a5),%a0", 28, 0 },
        .{ "lea (x@TLSLDO,%a5),%a0", 31, 0 },
        .{ "move.l (x@TLSIE,%a5),%a0", 34, 0 },
        .{ "add.l #x@TLSLE,%a0", 37, 0 },
        .{ ".long x", 1, 0 },
        .{ ".word x", 2, 0 },
        .{ ".long x-.", 4, 0 },
        // How a program without a table finds its own functions.
        .{ "lea x - . - 8, %a0", 4, -6 },
        .{ "lea #x - . - 8, %a0", 4, -6 },
        .{ "pea x-.", 4, 2 },
        .{ "move.l #x-.,%d0", 4, 2 },
        .{ "move.l x-.,%d0", 4, 2 },
        .{ "lea (x-.,%a1),%a0", 4, 4 },
    }, m68k_elf);
    _ = try whole("f: .cfi_startproc; link.w %fp,#0; .cfi_def_cfa 14,8; .cfi_offset 14,-8; jsr g; unlk %fp; .cfi_def_cfa %sp,4; rts; .cfi_endproc; .even; .align 4; .globl f; .type f,@function", m68k_elf);
    for ([_][]const u8{ "move.b %a0,%d0", "movem.b %d0,(%a0)", "lea %d0,%a0", "asl.l #9,%d0", "bra.s 1f; 1:", "bra 4", "move.l ([4,%a0]),%d0", "moveq #300,%d0", "fmove.d #1,%fp0", "fsin.x %fp0", "vadd %d0", "add.l (%a0,%d0*3),%d1", "mulu.l %d1,%d0:%d0", "cas.l %a0,%d0,(%a1)", ".cpu 68000" }) |x| try refused(x, m68k_elf);
}

/// As the drivers assemble a file with -fPIC.
fn pic(source: []const u8, target: Target) !types.Output {
    var diag: types.Diag = .{};
    return root.assemble(source, .{ .target = target, .pic = true }, &Room.mem, &diag) catch |err| {
        std.debug.print("{t}, line {d}: {s}\n", .{ target.arch, diag.line, diag.message() });
        return err;
    };
}
fn expectRelocs(out: types.Output, kinds: []const u32) !void {
    try testing.expectEqual(kinds.len, out.relocs.len);
    for (kinds, out.relocs) |k, r| try testing.expectEqual(k, r.kind);
}

test "start files with -fPIC" {
    // glibc on MIPS: $gp and every address come from the GOT; nothing says `.abicalls`.
    try expectRelocs(try pic(
        \\.text; .globl __start; .type __start,@function; __start:
        \\.set noreorder; move $0, $31; bal 10f; nop; 10: .cpload $31; move $31, $0; .set reorder
        \\la $4, main; lw $5, 0($29); addiu $6, $29, 4; and $29, -2 * 4; subu $29, 32
        \\la $25, __libc_start_main; jalr $25
        \\hlt: b hlt
    , mips32), &.{ 5, 6, 19, 19 });
    // NetBSD on MIPS: a hint at a place that comes later.
    const hint = try pic(".cpsetup $25, $15, f\n.globl f\nf: ld $25,%call16(g)($28)\n.reloc 1f,R_MIPS_JALR,g\n1: jr $25", mips64);
    try testing.expectEqual(@as(u32, 37), hint.relocs[hint.relocs.len - 1].kind);
    // glibc on SPARC.
    try expectRelocs(try pic(
        \\.ifndef thunk; .section .text.thunk,"axG",@progbits,thunk,comdat; .align 32; .weak thunk; .hidden thunk; .type thunk, #function; thunk: jmp %o7 + 8; add %o7, %l7, %l7; .previous; .endif
        \\sethi %hi(_GLOBAL_OFFSET_TABLE_-4), %l7; call thunk; or %l7, %lo(_GLOBAL_OFFSET_TABLE_+4), %l7
        \\sethi %gdop_hix22(main), %o0; xor %o0, %gdop_lox10(main), %o0; ld [%l7 + %o0], %o0, %gdop(main)
        \\sethi %hi(x), %o1; ld [%l7 + %lo(x)], %o1
        \\unimp
    , .{ .arch = .sparc, .format = .elf }), &.{ 17, 18, 16, 82, 83, 84, 15, 13 });
    // glibc on PowerPC of 64 bits and of 32.
    try expectRelocs(try pic(
        \\.section ".toc","aw"; .L01: .tc .Lstart_addresses[TC],.Lstart_addresses
        \\.section ".data.rel.ro.local","aw"; .align 3; .Lstart_addresses: .quad 0
    , p64le), &.{38});
    _ = try pic(
        \\.section ".data"; .align 2; .Lstart_addresses: .long _SDA_BASE_; .long main; .size .Lstart_addresses,.-.Lstart_addresses
        \\.section ".text"; bcl 20,31,got_label ; got_label: ; mflr (13)
        \\addis 30,13,_GLOBAL_OFFSET_TABLE_-got_label@ha; addis 8,13,.Lstart_addresses-got_label@ha
        \\addi 30,30,_GLOBAL_OFFSET_TABLE_-got_label@l; lwzu 13, .Lstart_addresses-got_label@l(8); b __libc_start_main@plt
    , p32);
}
