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
/// Instructions that leave the address of a variable of the thread in the first register.
pub const Tls = struct { text: []const u8, changed: Clobbers = .{}, stack: u32 = 0 };

pub const Cpu = struct {
    abi: opt.cabi.Abi,
    /// The register of the first argument that is no float, and of the instructions below.
    first: u8,
    /// What a function may leave changed.
    clobbers: Clobbers,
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
    /// The stack pointer to the first register; `@OUT@` in `allocate`: see `Lower.allocate`.
    get_stack: []const u8,
    end_stack: []const u8,
    allocate: []const u8,
    ctx: *anyopaque,
    /// Of processors with 32 bits: the functions that calculate with 64.
    halves: *const fn (ctx: *anyopaque, m: *module.Module) module.Error!ir.Halves,
    /// The text lives as long as the function being made.
    threadLocal: *const fn (ctx: *anyopaque, m: *module.Module, name: []const u8, model: Model) module.Error!Tls,
};

/// Where the unwinder puts the exception and the number of its type for a landing pad:
/// `__builtin_eh_return_data_regno`.
pub fn landing(a: Arch) [2]u8 {
    return switch (a) {
        .x86_64, .x86 => .{ 0, 2 },
        .aarch64, .arm, .thumb, .m68k, .wasm32 => .{ 0, 1 },
        .riscv64, .riscv32 => .{ 10, 11 },
        .loongarch64, .mips, .mipsel, .mips64, .mips64el => .{ 4, 5 },
        .powerpc, .powerpc64, .powerpc64le => .{ 3, 4 },
        .s390x => .{ 6, 7 },
        // %i0 and %i1.
        .sparc, .sparc64 => .{ 24, 25 },
    };
}
