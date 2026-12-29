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
| `mem2reg.sig` | stack slots, and the fields of structs in them, become values |
| `simplify.sig` | constants, algebra, divisions by constants as multiplications, repeated work, loads already known (also from before a branch or a loop that does not touch them), copies seen through, branches with known results, small branches to selects, minimum and maximum of floats |
| `loops.sig` | loop rotation, moving fixed work out of loops |
| `vector.sig` | counting loops over arrays run on 16 or 32 byte vectors, with overlap checked at run time |
| `select.sig` | x86-64: addressing modes, operations on memory, compare and branch |
| `regalloc.sig` | registers by weight over live ranges, for both processors; a loop's variable and its next value share one; spilling |
| `emit.sig` | block layout, parallel moves; x86-64: frame, instructions |
| `arm64.sig` | ARM64: addresses and constants made to fit, selection, frame, pairs of loads and stores, instructions |
| `arm64_asm.sig` | ARM64: encoding |
| `riscv64.sig` | RISC-V, 64 bits: selection, atomics, frame, instructions; a sink that shortens and lengthens branches. No vectors |
| `riscv64_asm.sig` | RISC-V: encoding, 32 and 16 bits (RV64GC, Zba, Zbb, Zbs) |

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
  text as the call's. The processor writes the text where the call would be. Up to two outputs,
  each in a register.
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

### Error return traces

`Ctx.trace` names the register that the address of the trace travels in, between functions with the
compiler's own convention: one that no argument of theirs uses. A register that calls keep needs
nothing else (x28 on ARM64, s11 on RISC-V). One that they do not keep is given back on every return, with
`back = true` (r9 on x86-64, as the older backend does). `src/target.sig` lists the backends that
support traces.
| `x86_32.sig` | 32-bit x86 with SSE2: selection, what the allocator has to know, frame, instructions; needs `split64.sig` |
| `x86_32_asm.sig` | 32-bit x86: encoding, short and long jumps, what the linker fills in |
| `testing_x86_32.sig` | the random functions on a simulated 32-bit x86 |
| `bpf.sig`, `bpf_asm.sig` | BPF (Solana's sBPF version 3 and the Linux kernel's eBPF): selection for ten registers and two operands, output, encoding, decoding |
| `softfloat.sig` | processors without floating point: f32 and f64 become integers, their operations calls of compiler_rt |

## Tests

`testing.sig` writes random programs, runs them in an interpreter as written, again after every
pass, and once more on a simulated processor after code generation. All must agree on the result,
on memory and on every call. Every program goes through both processors. `sig build test-opt` runs 300 of them.
`riscv64_testing.sig` does the same, without vectors, on a simulated RISC-V processor.
`bpf_testing.sig` does the same for BPF, on the bytes, after the checks of Solana's loader.

## Not there yet

- Other processors than x86-64, ARM64 and 64-bit RISC-V.
- Vector shifts by amounts that differ, vector comparisons, minimum/maximum of integers; vector
  loops with more than one block.
- Jump tables: a block has two successors, so a `switch` is a tree of comparisons.
- 128-bit values: the front end splits an integer into two halves. There is no 16-byte atomic.
