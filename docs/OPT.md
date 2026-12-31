# opt: an optimizing code generator

`src/opt/` turns one function at a time into good x86-64 or ARM64 machine code. The Sig compiler uses it
for release builds without LLVM. It allocates nothing: the caller gives each function a block of
memory (`Scratch`), so functions can be compiled on any number of threads.

## Use

1. Fill an `ir.Func`: blocks, instructions, stack slots. Variables may live in slots; the
   optimizer moves them to registers. `ir.sig` says what each operation means.
2. `opt.optimize(&f, &scratch, options)`: the machine-independent passes.
3. `opt.generate(&f, &scratch, config, sink)` for x86-64, `opt.arm64.generate` for ARM64:
   instruction selection, register allocation and output. The sink receives machine
   instructions (`emit.M`, or `arm64_asm.M`, which `arm64_asm.encode` turns into words) and
   encodes them as it likes.

`error.NoSpace` (more memory needed) and `error.Unsupported` leave nothing behind, so the caller
can retry or take another way.

## Lines

`Inst.loc` goes with every instruction to the sink; the passes only copy it. A front end that wants
the chain of calls of inlined code gives `Func.places` and `Func.scopes` memory and makes `loc` a
number from `newPlace`: line, column, and the inlined copy the place is in (`newScope`: the place of
the call and the function). `inline.sig` adds those of a body it copies when `Body.func` names it.
`nextScope` gives a sink the way from one scope to another, one function to leave or to enter at a time.

## Passes

| File | What it does |
|---|---|
| `cfg.sig` | block order, predecessors, dominators, loops, merging of blocks |
| `inline.sig` | puts a callee's body in place of a call; the front end decides which |
| `whole.sig` | which callees are worth a copy, by size, known arguments, loops and rare places, and larger ones with a single call; nothing stays behind a call that never returns; for all front ends |
| `lto.sig` | functions as checked bytes with a version, for copies between the files of a program |
| `mem2reg.sig` | stack slots, and the fields of structs in them, become values |
| `simplify.sig` | constants, algebra, divisions by constants as multiplications, repeated work, loads already known (also from before a branch or a loop that does not touch them), copies seen through, branches with known results, small branches to selects, minimum and maximum of floats |
| `loops.sig` | loop rotation, moving fixed work out of loops, products of a counter as counters of their own, values that one round leaves in memory for the next kept in registers |
| `dse.sig` | stores that are overwritten in the same block, or that go to a local nobody reads again, are left out |
| `combine.sig` | a number read or written byte by byte, in either order, becomes one access (`Options.unaligned`) |
| `counters.sig` | loop counters of 32 bits that index memory get 64 |
| `pointers.sig` | loops that walk with pointers, or count down, get one counter; taken back when the loop does not become vectors |
| `shape.sig` | what C wrote as `if (c) sum += x`, or computes in `int` for bytes, in the form vectors want |
| `vector.sig` | counting loops over arrays run on 16 or 32 byte vectors, with overlap checked at run time; choices between two values become masks (`Options.masks`), sums, minima and maxima are gathered per lane; loads of shorter elements are lengthened (`Options.widen`), sums of products of short numbers use `pairs` (`Options.dot`, x86-64) |
| `slp.sig` | neighbours that are written one after the other with the same computation: one vector of 16 bytes (x86-64, ARM64) |
| `fuse.sig` | a product and a sum in one step: within an expression when the front end asks (`join`), or of operations marked `fast` (`Options.fma`) |
| `tails.sig` | blocks that do the same and go on to the same place become one |
| `passes.sig` | names of the passes that `Options.off` leaves out; the Sig compiler reads them from the environment: `SIG_OPT_OFF=slp,tails` |
| `placement.sig` | code that runs rarely stands last and weighs less in the choice of registers (x86-64, ARM64: the order; all: the weight) |
| `protect.sig` | the stack protector, for a function with `Func.canary`: a value above its variables, looked at before every return (tail calls too) and, where asked, before calls that only an exception leaves. It chooses the functions as `-fstack-protector`, `-strong` or `-all` do, by what is still in memory, and puts arrays (`Slot.holds`) next to the value |
| (`landing`, `twice`, `sign` of a processor's `Config`) | `endbr` on x86 and `bti` on ARM64 wherever an indirect branch may go; return addresses signed on ARM64 |
| `select.sig` | x86-64: addressing modes, operations on memory, compare and branch |
| `x86_vector.sig` | the operation `x86`: one instruction with vectors, as a row of `x86_rows.sig` says: its operands, whether it is pure, its encoding for SSE, VEX and EVEX |
| `x86_lower.sig` | for front ends: what `__builtin_ia32_` functions (`x86_builtins.sig`), the operators of vectors, shuffles and conversions are in such instructions, by the features (`x86_features.sig`) of the function |
| `regalloc.sig` | registers by weight over live ranges, for both processors; a loop's variable and its next value share one; spilling |
| `emit.sig` | block layout, parallel moves; x86-64: frame, instructions |
| `arm64.sig` | ARM64: addresses and constants made to fit, selection (an index may be the lower half of a register), accesses that touch moved together, frame, `ldp`/`stp`, pre- and post-increment, instructions |
| `arm64_asm.sig` | ARM64: encoding |
| `arm64_vector.sig` | ARM64: the table of vector instructions for `Op.machine`, their operands and words (`arm64_vector_sim.sig`: what they do, for the tests) |
| `arm32_vector.sig` | the same for NEON on 32-bit ARM, by the names of ARM64 (`arm32_vector_sim.sig`: the few that ARM64 does not have) |
| `wasm_vector.sig` | the same for WebAssembly, whose table is `wasm_asm.sig` (`wasm_vector_sim.sig`: what they do, for the tests) |
| `machine.sig` | recipes: a function of a header (`arm_neon.h`, `wasm_simd128.h`) as a few of these instructions, written in its assembly label |
| `loongarch64.sig` | LoongArch, 64 bits: selection, atomics, frame, instructions, tail calls; a sink that lengthens branches. No vectors |
| `loongarch64_asm.sig` | LoongArch: encoding and decoding |
| `ppc64.sig` | PowerPC, 64 bits (ELFv2) and 32, either order of bytes: selection, atomics, frame, instructions, tail calls; a sink that lengthens branches. No vectors |
| `ppc64_asm.sig` | PowerPC: encoding and decoding |
| `s390x.sig` | z/Architecture, from the z10 on: the same steps, with condition codes. No vectors |
| `s390x_asm.sig` | z/Architecture: encoding and decoding |
| `sparc64.sig` | SPARC V9: register windows, leaves without one, what waits behind jumps. No vectors. `Config.model` makes it one of 32 bits: V8, or V8+ on a V9 processor |
| `sparc64_asm.sig` | SPARC V9: encoding and decoding |
| `m68k.sig` | Motorola 68020 and later: data and address registers, operands from memory, floats of 80 bits rounded to size |
| `m68k_asm.sig` | Motorola 68020 and later: encoding |
| `riscv64.sig` | RISC-V, 64 and 32 bits (`Config.rv32`), also with 16 registers and without M: selection, atomics, frame, instructions; a sink that shortens and lengthens branches. No vectors |
| `riscv64_asm.sig` | RISC-V: encoding, 32 and 16 bits (RV64GC, RV32GC, Zba, Zbb, Zbs) |
| `split64.sig` | for a processor with registers of 32 bits: 64-bit integers become halves |
| `softfloat32.sig` | ARM without (all) float registers: floats become integers and library calls |
| `arm32.sig` | 32-bit ARM, as A32 (ARMv6 on) and Thumb-2: selection, frame, instructions |
| `arm32_asm.sig` | 32-bit ARM: encoding of both |
| `x86_32.sig` | 32-bit x86 with SSE2: selection, what the allocator has to know, frame, instructions; needs `split64.sig` |
| `x86_32_asm.sig` | 32-bit x86: encoding, short and long jumps, what the linker fills in |
| `testing_x86_32.sig` | the random functions on a simulated 32-bit x86 |
| `bpf.sig`, `bpf_asm.sig` | BPF (Solana's sBPF versions 0 to 3 and the Linux kernel's eBPF versions 1 to 4, `Config.sbpf` and `Config.ebpf`): selection for ten registers and two operands, output, encoding, decoding |
| `wasm.sig`, `wasm_asm.sig` | WebAssembly with 32- and 64-bit addresses: values on the operand stack, locals shared by values that are not needed at the same time, blocks, loops and ifs from the control-flow graph (loops with several entries get one); encoding, and what each instruction takes and leaves |
| `softfloat.sig` | processors without floating point: f32 and f64 become integers, their operations calls of compiler_rt |

## What the front end does without new operations

The Sig compiler's front end (`src/codegen/opt.sig` there) turns everything the IR has no operation
for into calls, driven by what the processor says it can do (`Ctx.Can`):

- f16, f80 and f128 are integers of their bits; compiler_rt computes with them. Without `float`,
  so are f32 and f64. `round`, `sqrt`, `fma`, and functions like `@sin` are calls where there is no
  instruction.
- Integers of 65 to 128 bits are two values, longer ones live in memory and compiler_rt's
  functions for limbs compute with them. Bit counts and byte swaps without an instruction are
  written out.
- `Ctx.Can.half = true` leaves functions with f16 to an older backend; a processor without one
  keeps `false`, and passes `legalize` (vectors in loops over elements, checks written out) to
  `Air.Legalize`.
- Inline assembly is a `.call` whose symbol is `Sym.assembly`: arguments and results in the
  registers that the constraints name, or free ones of `AsmRegisters`, and the clobbers of the
  text as the call's. The processor writes the text where the call would be. A processor
  that sets `AsmRegisters.memory` gets operands in memory as `reg.mem`: the register holds their
  address. One that sets `saves` gets more than two outputs: after the text it stores those with
  `reg.save` that far behind the address in the register `Assembly.save_at`.
- Atomics of 16 bytes are `Sym.cas16` on x86-64 (`lock cmpxchg16b`) and calls of compiler_rt
  (`__atomic_*_16`) elsewhere, the same as the older ARM64 backend makes.
- `@breakpoint` is a call of `Sym.breakpoint` that changes no register.
- A thread-local variable is the address of `Sym.tls`; the processor adds what its system needs.
- In a function with the calling convention `naked` the processor writes no prologue.

### Variable arguments

A processor describes them in two places of the front end:

- `Ctx.va_list`: what `std.lang.VaList` is. `pointer`: the address of the next argument, in memory
  that has a whole register's width for each (32-bit x86 with `max_align = 4`, ARM, RISC-V, Windows,
  Apple's ARM64). `x86_64_sysv` and `aapcs64`: the structures those two ABIs define. Null: refused.
- `Conv.va`, which `convention` fills in for a function with variable arguments (`info.is_var_args`):
  `stack`, from the frame's address (`frame` with imm 1) to the first argument on the stack;
  `named`, the bytes there that the named arguments take; the registers arguments come in, and how
  many of them the named ones used; and where the others go (`home`): `none`, there are none;
  `stack`, the caller left room for them in front of the arguments on the stack; `prologue`, the
  processor stores all of them right below the arguments on the stack and answers `frame` with
  imm 2 with the address of the first (`Config.varargs`, as on ARM64 and RISC-V).

`@cVaArg` asks the same `convention` where a lone variable argument of the type would be, so
arguments passed by address and structures in several registers need nothing more.

### Tail calls

`Ctx.tail` is the register in which a processor takes the target of an indirect tail call; null:
calls that must be tail calls are refused. (32-bit x86 may have none left: `x86_32.tail` stands for
one that has no argument, or a place in the frame from which a return goes there.) In the IR such a call is a `ret` with `imm` 1 or 2 whose
pairs are the arguments (ir.sig). It needs no more room on the stack than this function's own
arguments took, and no argument in this function's frame; anything else is refused with the reason.

### Error return traces

`Ctx.trace` names the register that the address of the trace travels in, between functions with the
compiler's own convention: one that no argument of theirs uses. A register that calls keep needs
nothing else (x28 on ARM64, s11 on RISC-V, s8 on LoongArch, r30 on PowerPC, r10 on z/Architecture). One that they do not keep is given back on every return, with
`back = true` (r9 on x86-64, as the older backend does). `src/target.sig` lists the backends that
support traces.

## Branches with many successors

`table` ends a block with an index and a list of entries, each the number of one of its successors;
an index past the last entry goes to successor 0. Successors of such a block are not in
`Block.succ`: ask `Func.succs`, which knows every block. A processor file says `Options.tables` when
it can emit one. For all others `switches.lower` makes comparisons of it before anything else runs,
so they never see the operation. x86-64 emits `jump_table` and one `jump_entry` per entry, which the
sink turns into a table of addresses or a row of jumps; ARM64 jumps into a row of `b`.

## Tests

`testing.sig` writes random programs, runs them in an interpreter as written, again after every
pass, and once more on a simulated processor after code generation. All must agree on the result,
on memory and on every call. Every program goes through both processors. `sig build test-opt` runs 300 of them.
`loongarch64_testing.sig` does the same, without vectors, on a simulated LoongArch processor, and decodes
every word of every program again. `s390x_testing.sig` is the same for z/Architecture, with the most significant byte of memory first. `sparc64_testing.sig` is the same for SPARC V9, `sparc32_testing.sig` for V8, V8 with LEON's compare and swap, and V8+.
`ppc64_testing.sig` does the same, without vectors, on a simulated PowerPC of 64 and of 32 bits, little-endian and
big-endian.
`riscv64_testing.sig` does the same, without vectors, on a simulated RISC-V processor of 64 and of 32 bits.
`testing32.sig` does the same with addresses of 32 bits: programs before and after `split64`, and on
a simulated ARM in both instruction sets, with 64-bit, 32-bit and no float registers.
`bpf_testing.sig` does the same for all eight versions of BPF, on the bytes, after the checks of a loader.
`wasm_testing.sig` does the same for WebAssembly, on the bytes, after the specification's check of the operand
stack, and with random control-flow graphs of any shape.
`x86_vector_test.sig` checks encodings and what front ends get for the x86's vector instructions.

## Not there yet

- x86: vectors of 64 bytes, AMX, AVX10.2, AVX512-FP16, XOP.
- LoongArch: vectors (LSX, LASX), 32 bits.
- PowerPC: vectors (AltiVec, VSX), the ELFv1 convention, SPE.
- z/Architecture: vectors, operands in memory, 128-bit floats in registers.
- 32-bit ARM: Thumb-1 (ARMv6-M, ARMv8-M baseline), big-endian, vectors.
- Other processors than x86, ARM, RISC-V, LoongArch, PowerPC, z/Architecture, BPF and WebAssembly.
- WebAssembly: exceptions, vectors other than those of loops, relaxed SIMD.
- Vector shifts by amounts that differ; elements of 8 bits
  lengthened to 64 with 16-byte vectors; `pmaddwd` and dot-product instructions; vector loops with more than one block.
- Constants, unused arguments and `noreturn` are not passed on between functions other than by copies.
- 128-bit values in the IR: the front end splits an integer into two halves. A 16-byte atomic is a call
  (`Sym.cas16` or compiler_rt).
