//! @zpm/cxx: what the lowering has to know of a processor besides its calling convention, for all
//! but x86-64 and ARM64, whose facts lower.sig has. The user of the module fills it in: C's front
//! end has the same facts and instructions.

const opt = @import("opt");
const target = @import("target.sig");
const module = @import("module.sig");

const ir = opt.ir;
const Arch = target.Target.Arch;

/// Registers by their bits.
pub const Clobbers = struct { gp: u32 = 0, sse: u32 = 0 };
pub const Model = enum { local_exec, initial_exec, dynamic };
/// Instructions that leave the address the thread's variables are found from (ELF) in the first
/// register. Null: this processor has none to tell.
pub fn threadPointer(arch: Arch) ?[]const u8 {
    return switch (arch) {
        .x86_64 => "\tmovq %fs:0, %rax\n",
        .x86 => "\tmovl %gs:0, %eax\n",
        .aarch64 => "\tmrs x0, tpidr_el0\n",
        .riscv64, .riscv32 => "\tmv a0, tp\n",
        .loongarch64, .loongarch32 => "\tmove $a0, $tp\n",
        .mips, .mipsel, .mips64, .mips64el => "\trdhwr $4, $29\n",
        .powerpc64, .powerpc64le => "\tmr 3, 13\n",
        .powerpc => "\tmr 3, 2\n",
        .s390x => "\tear %r2, %a0\n\tsllg %r2, %r2, 32\n\tear %r2, %a1\n",
        .sparc, .sparc64 => "\tmov %g7, %o0\n",
        else => null,
    };
}
/// Instructions that leave the address of a variable of the thread in the first register.
pub const Tls = struct { text: []const u8, changed: Clobbers = .{}, stack: u32 = 0 };

pub const Cpu = struct {
    abi: opt.cabi.Abi,
    /// The register of the first argument that is no float, and of the instructions below.
    first: u8,
    /// What a function may leave changed.
    clobbers: Clobbers,
    /// Registers for floats that are among those only because half of each comes back: for the
    /// caller's own caller this is enough.
    halves_kept: u32 = 0,
    /// What the stack pointer is a multiple of.
    stack_align: u32,
    /// It has the registers for vectors that Clang would use for arguments, though no code is made
    /// for them: NEON, AltiVec, AVX. See `opt.cabi.vector`.
    vectors: bool = false,
    /// Registers of 64 bits have numbers of 32 with copies of the sign above them; those without a
    /// sign with zeros?
    extends: bool = false,
    extends_zero: bool = false,
    /// A function with `alloca` keeps the stack pointer it began with in a register: this puts it back.
    has_base: bool,
    /// BPF: a function has five registers for arguments, and those behind them in memory of the
    /// caller whose address is the fifth. See `inArea` in lower.sig.
    area: bool = false,
    /// BPF in the kernel: a constant that is `volatile` is what the program is given when it is
    /// loaded, and which it only reads.
    kernel: bool = false,
    /// The stack pointer to the first register; `@OUT@` in `allocate`: see `Lower.allocate`.
    get_stack: []const u8,
    /// The first register to the stack pointer.
    set_stack: []const u8,
    end_stack: []const u8,
    allocate: []const u8,
    ctx: *anyopaque,
    /// Of processors with 32 bits: the functions that calculate with 64.
    halves: *const fn (ctx: *anyopaque, m: *module.Module) module.Error!ir.Halves,
    /// The text lives as long as the function being made.
    threadLocal: *const fn (ctx: *anyopaque, m: *module.Module, name: []const u8, model: Model) module.Error!Tls,
    wasm: ?Wasm = null,
};

/// The type of a parameter or a result on WebAssembly.
pub const Val = opt.wasm.as.Val;
/// The type of a function there: its definition and all calls of it have the same one.
pub const Signature = struct { params: []const Val, ret: ?Val = null };
/// What only WebAssembly has; wasm_calls.sig uses it.
pub const Wasm = struct {
    /// Threads are possible: variables of one have memory of their own.
    threads: bool,
    /// Notes the type of the function with this name (the assembler's) if none is known, and gives
    /// the known one. `here`: this file defines it.
    sign: *const fn (ctx: *anyopaque, name: []const u8, s: Signature, here: bool) module.Error!Signature,
    /// The number of a type for a call through an address.
    typeNumber: *const fn (ctx: *anyopaque, s: Signature) module.Error!u32,
};

/// Where the unwinder puts the exception and the number of its type for a landing pad:
/// `__builtin_eh_return_data_regno`.
pub fn landing(a: Arch) [2]u8 {
    return switch (a) {
        .x86_64, .x86 => .{ 0, 2 },
        .aarch64, .arm, .thumb, .m68k, .wasm32, .wasm64 => .{ 0, 1 },
        // No unwinder comes there.
        .avr, .bpfel, .bpfeb => .{ 0, 1 },
        .riscv64, .riscv32 => .{ 10, 11 },
        .loongarch64, .loongarch32, .mips, .mipsel, .mips64, .mips64el => .{ 4, 5 },
        .powerpc, .powerpc64, .powerpc64le => .{ 3, 4 },
        .s390x => .{ 6, 7 },
        // %i0 and %i1.
        .sparc, .sparc64 => .{ 24, 25 },
    };
}
