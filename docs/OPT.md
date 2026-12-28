# opt: an optimizing code generator

`src/opt/` turns one function at a time into good x86-64 machine code. The Sig compiler uses it
for release builds without LLVM. It allocates nothing: the caller gives each function a block of
memory (`Scratch`), so functions can be compiled on any number of threads.

## Use

1. Fill an `ir.Func`: blocks, instructions, stack slots. Variables may live in slots; the
   optimizer moves them to registers. `ir.sig` says what each operation means.
2. `opt.optimize(&f, &scratch, options)`: the machine-independent passes.
3. `opt.generate(&f, &scratch, config, sink)`: instruction selection, register allocation and
   output. The sink receives machine instructions (`emit.M`) and encodes them as it likes.

`error.NoSpace` (more memory needed) and `error.Unsupported` leave nothing behind, so the caller
can retry or take another way.

## Passes

| File | What it does |
|---|---|
| `cfg.sig` | block order, predecessors, dominators, loops, merging of blocks |
| `inline.sig` | puts a callee's body in place of a call; the front end decides which |
| `mem2reg.sig` | stack slots, and the fields of structs in them, become values |
| `simplify.sig` | constants, algebra, repeated work, loads already known, copies seen through, branches with known results, small branches to selects |
| `loops.sig` | loop rotation, moving fixed work out of loops |
| `vector.sig` | counting loops over arrays run on 16 or 32 byte vectors, with overlap checked at run time |
| `select.sig` | addressing modes, operations on memory, compare and branch |
| `regalloc.sig` | linear scan over live intervals, with spilling |
| `emit.sig` | block layout, parallel moves, frame, instructions |

## Tests

`testing.sig` writes random programs, runs them in an interpreter as written, again after every
pass, and once more on a simulated processor after code generation. All must agree on the result,
on memory and on every call. `sig build test-opt` runs 300 of them.

## Not there yet

- Other processors than x86-64.
- Vector shifts, comparisons and minimum/maximum; loops with more than one block.
- Operations on 128-bit integers and atomics: the Sig compiler sends functions with those to its
  older code generator.
