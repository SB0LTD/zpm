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
| `simplify.sig` | constants, algebra, repeated work, loads already known, copies seen through, branches with known results, small branches to selects |
| `loops.sig` | loop rotation, moving fixed work out of loops |
| `vector.sig` | counting loops over arrays run on 16 or 32 byte vectors, with overlap checked at run time |
| `select.sig` | x86-64: addressing modes, operations on memory, compare and branch |
| `regalloc.sig` | registers by weight over live ranges, for both processors; a loop's variable and its next value share one; spilling |
| `emit.sig` | block layout, parallel moves; x86-64: frame, instructions |
| `arm64.sig` | ARM64: addresses and constants made to fit, selection, frame, pairs of loads and stores, instructions |
| `arm64_asm.sig` | ARM64: encoding |

## Tests

`testing.sig` writes random programs, runs them in an interpreter as written, again after every
pass, and once more on a simulated processor after code generation. All must agree on the result,
on memory and on every call. Every program goes through both processors. `sig build test-opt` runs 300 of them.

## Not there yet

- Other processors than x86-64 and ARM64.
- Vector shifts, comparisons and minimum/maximum; loops with more than one block.
- 128-bit values: the front end splits an integer into two halves. There is no 16-byte atomic.
