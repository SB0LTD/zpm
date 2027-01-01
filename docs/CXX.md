# cxx: a C++ front end

`src/cxx/` reads C++, checks it and makes functions of the optimizer (`src/opt/ir.sig`), so that the Sig compiler can compile C++ without
Clang. It allocates nothing: the caller gives one block of memory (`base.Arena`), lists have a fixed
capacity, things refer to each other by index, and `error.NoSpace` says that more memory is needed.

**State:** the front end, constants of classes, and code for functions, objects, virtual functions, type
information, exceptions, thread_local variables, arguments behind `...` and atomic operations are there. What the table at the end lists is not.

## What it must be able to do

The C++ that Sig ships (`lib/libcxx`, `lib/libcxxabi`, `lib/libunwind`, `lib/libtsan`: 1690 files,
391,000 lines) and ordinary C++17/20 programs, with exceptions and RTTI, first for the Itanium ABI
(Linux, macOS, MinGW), then with the library of Visual C++. libc++ is built as C++26 and asks for a compiler that says it is Clang 21.

How often these libraries use a feature (matching lines; include, src of libc++, then the others):

| Feature | libcxx include | libcxx src | libcxxabi | libunwind | libtsan |
|---|---|---|---|---|---|
| `template` | 14884 | 202 | 190 | 125 | 279 |
| `constexpr` | 12390 | 170 | 40 | 36 | 199 |
| `noexcept` | 4520 | 373 | 67 | 0 | 3 |
| alias declarations | 2685 | 55 | 17 | 0 | 62 |
| specializations | 2124 | 76 | 5 | 0 | 23 |
| `requires` / `concept` | 2015 / 445 | 15 | 14 | 7 | 24 |
| `enable_if`, `void_t` | 1540 | | | | |
| `friend` | 1212 | 1 | 3 | 0 | 14 |
| `#pragma`, `_Pragma` | 1098 | 21 | 26 | 8 | 58 |
| `__has_*` | 791 | 27 | 41 | 30 | 42 |
| `if constexpr` | 713 | 38 | | | |
| `decltype` | 668 | 15 | 15 | 3 | 31 |
| lambdas | 432 | 40 | 16 | 1 | 45 |
| `virtual` | 304 | 19 | 70 | 53 | 88 |
| `<=>` | 243 | 5 | 1 | 0 | 2 |
| fold expressions | 217 | 8 | 4 | 10 | 135 |
| `explicit(bool)` | 177 | 2 | | | |
| deduction guides | 158 | | | | |
| `throw` / `try` | 109 / 91 | 20 / 19 | 48 / 16 | 6 / 1 | 2 / 34 |
| pointers to members | 75 | 0 | 5 | 0 | 18 |
| explicit object parameter | 53 | 4 | 5 | 2 | 3 |
| structured bindings | 38 | 1 | 0 | 0 | 2 |
| `typeid` / `dynamic_cast` | 27 / 6 | 5 / 3 | 12 / 73 | | |
| coroutines | 13 | 0 | 1 | | |
| inline assembly | 3 | 5 | 1 | 21 | 326 |
| `if consteval` | 2 | | | | |
| modules | 0 | | | | |

So templates, constant evaluation and constraints come before everything else. The easiest library to
finish first is libunwind (few templates, no concepts), then libcxxabi, libcxx/src, libtsan.

## Files, from the bottom up

| File | What it does |
|---|---|
| `base.sig` | arena, lists, symbols, messages |
| `lex.sig`, `literal.sig` | tokens; values of numbers, characters and strings |
| `features.sig`, `target.sig` | answers for `__has_*`, traits, built-in functions; sizes and predefined macros of a machine |
| `pp.sig` | the preprocessor: macros, includes, conditions, pragmas |
| `types.sig` | types, each stored once, so equal types have equal numbers |
| `unit.sig` | declarations, scopes, trees and the table of template instances |
| `layout.sig` | sizes, offsets, bases, vtable pointers (Itanium ABI) |
| `access.sig` | who may name private and protected members, and friends |
| `mangle.sig` | names in object files (Itanium ABI) |
| `lookup.sig` | names in scopes, classes, by using-directives and by arguments |
| `parser.sig` | place in the tokens, going back, names, template argument lists, packs |
| `decl.sig`, `class.sig`, `stmt.sig`, `expr.sig` | the grammar, by its chapters |
| `check.sig` | types and conversions of a tree once it is read; initialization, returns, loops over ranges |
| `convert.sig` | conversion sequences, overload resolution, constructors, aggregates |
| `constant.sig` | values of constant expressions |
| `memory.sig` | in constants: memory of `new`, whole objects and their virtual bases, `__builtin_bit_cast` |
| `dealloc.sig` | which `operator delete` of a class is used |
| `template.sig`, `deduce.sig`, `traits.sig` | instances; deduction and partial order; traits, constraints, concepts |
| `constraints.sig` | which of two constraints says more |
| `written.sig` | constraints as they are written: for names, and to compare declarations |
| `guides.sig` | arguments of class templates found from an initializer, deduction guides |
| `compare.sig` | `<=>` of numbers and pointers, comparisons by `= default`, `a ?: b` |
| `bindings.sig` | structured bindings: arrays, classes, tuples |
| `builtins.sig` | the built-in functions that C has too, `__builtin_offsetof`, bits of integers |
| `gnu.sig`, `gnu_names.sig` | what GNU C has besides: the library by its built-in names, sizes of objects, bits and carries, transparent unions, `__builtin_choose_expr` |
| `old_c.sig` | C before C23: `int f();`, types of parameters behind the parentheses, calls without a declaration |
| `overflow.sig` | `__builtin_add_overflow` and its two siblings |
| `lambda.sig` | lambdas and their captures |
| `coroutine.sig` | which calls `co_await`, `co_yield`, `co_return` and the start of a coroutine stand for |
| `vtable.sig` | what is in vtables and VTTs, thunks, key functions |
| `module.sig` | what one file defines: names, linkage, sections, data, the queue of functions |
| `tables.sig` | data of vtables, VTTs and type information |
| `lower.sig` | one function: types of the machine, calls by the ABI, variables, cleanups |
| `arith.sig` | arithmetic and conversions |
| `gen_expr.sig`, `gen_stmt.sig` | code for expressions and statements |
| `gen_coroutine.sig` | the function that starts a coroutine, its body, and the frame |
| `gen_object.sig` | constructors, destructors, copies, `new`, `delete`, static variables |
| `gen_virtual.sig` | virtual calls and bases, thunks, `typeid`, `dynamic_cast` |
| `gen_unwind.sig` | `throw`, `try`, landing pads, what an exception destroys |
| `landing.sig` | the tables of the personality function, as text |
| `debug.sig` | DWARF 4 and 5 as text: types, functions, blocks, variables |
| `debug_codeview.sig` | The same as tables of `src/pdb/model.sig`, for CodeView |
| `variadic.sig` | `va_list`, `va_start`, `va_arg`, `va_copy`: checks and code |
| `atomics.sig` | `_Atomic(T)` and the built-in functions `__c11_atomic_`, `__atomic_`, `__sync_`: checks and code |
| `vectors.sig` | vectors of GCC and Clang and `_Complex`: conversions, operators, built-in functions, and their code |
| `inline.sig`, `lto.sig` | which functions are copied to their callers; those of other files with `-flto` (`module.Module.lto.config`) |
| `diagnostic.sig` | which warnings are on: the `-W` flags, `#pragma GCC diagnostic` |
| `warnings.sig` | the warnings, from the finished tree and the tokens of a function |
| `result.sig` | variables made in the place of the result; results when a destructor throws |
| `x86_vectors.sig` | x86: vectors in registers, the `__builtin_ia32_` functions under `<immintrin.h>`, `target("...")`, and `__builtin_elementwise_`, `__builtin_cpu_supports` and others |
| `inline_asm.sig` | `asm` in and outside of functions: constraints, registers, the text for `src/assembler` |

Use: `pp.Preprocessor.run`, `unit.Unit.init` with its tokens, `parser.Parser.init`,
`decl.translationUnit`. The program is good when `log.errors` is 0; `parse_test.sig` shows it. Then
`module.Module.init` and `run(backend)`: the backend gets every function (`function`) and piece of data
(`object`), and prints or keeps it. `run_test.sig` has one that runs the code; the compiler's is
`src/cfront/cpp.sig` in the Sig repository.

## Decisions

**An own preprocessor.** The C lane keeps Aro. Aro's preprocessor allocates everywhere and has no C++ mode:
no raw strings, literal suffixes of the program, `<=>`, `->*`, `::`, alternative words. To change that means
most of its 6600 lines. `pp.sig` and `lex.sig` are 2100, and give the parser a plain array of tokens, which
going back and templates need. Macros, `__has_*`, `_Pragma`, `push_macro`, `#pragma pack` and
`system_header` are there; `#pragma GCC diagnostic` changes the warnings from its place on.

**Going back.** Where C++ is ambiguous the parser reads one way with messages off, looks at what it got, and
returns to a saved place (`Parser.mark`, `back`). What can be a declaration is one, what can be a function
is one.

**Templates are text.** A template is kept as a range of tokens. An instance is made by reading them again in
a scope where the parameters are aliases, constants or packs that are known. So there is one parser and one
checker, not a second pass over dependent trees. What follows from that:

- Dependent types exist only where something must be compared or deduced: signatures of function
  templates and arguments of partial specializations.
- Classes declared in an instance of a class template are only stepped over (`Class.later`) and defined when
  somebody needs them ([temp.inst]): their members can have the type of the class around them.
- What could be a type or an expression is read more than once. `Parser.names` remembers the names read last,
  with what they meant, so that nested template arguments are not read twice for every level.
- Names of a template's own surroundings are looked up again for an instance. `Template.seen_until` hides
  what was declared later in namespaces; lookup by arguments sees everything, as it must.
- An expansion reads its pattern once for every element.
- Substitution that fails is a read with messages off. Errors in the body of a class or function are errors.
- Mistakes in a template that is never used are not reported.

**Nothing unsupported passes.** A message with "not supported" that comes up in a quiet read is counted. If the
program then goes another way because of it (another overload, a trait that says no), `Log.blame` makes it a
real error at its place.

**The tree after checking** (more at the top of `check.sig`): the type of an expression is never a reference,
its category says that; every read of a value and every conversion is a `cast`; overloaded operators are
calls; calls have all arguments, default ones included; objects are made by `construct` with their
constructor, or with one value for every base and field; temporaries are `materialize`; a lambda is its
class and the values of its fields.

**Exceptions.** A call that an exception may leave with something to do here ends its block with `invoke`
(`src/opt/ir.sig`): successor 1 is its landing pad, `aux` an action (which types are caught, whether something is
destroyed). `Module.cleanups` is one stack for all ways out; entries for parts of unfinished objects, memory of
`new` and `try` itself matter to exceptions only. Each entry has at most one piece of code for exceptions, which goes on to
the entry below. The backend puts labels around those calls and has `landing.write` make the table. The
personality functions are those of the C++ library: `__gxx_personality_v0`, and `__gxx_personality_seh0` on
Windows. Functions that must not throw leave calls out of the table, which ends the program.

**Visual C++** (`Target.libc = .msvc`: x86-64, ARM64 and 32-bit x86) has an ABI of its own, in the files `ms_*.sig`: names
(`ms_mangle`), places in classes and pointers to members (`ms_layout`, `ms_member`), tables (`ms_vtable`, `ms_tables`), calls
and code (`ms_gen`), exceptions (`ms_eh`), `__declspec` and other words (`ms_attr`, `ms_syntax`), macros (`ms_target`), the
functions of `<intrin.h>` that are no functions (`ms_intrinsics`), `__asm { }` (`ms_asm`). Exceptions are thrown with `_CxxThrowException` and its
descriptions of types, so they pass to and from code of `cl`; the functions made here catch them with landing pads and a
personality function of their own, `__sig_eh_personality`, which the header `__msvc_exceptions.h` of the caller has. On 32-bit
x86 an object that cannot be copied as bytes is made right among the arguments of the call: the top of `ms_member.sig` has the
rules. `T *__ptr32` with 64 bits and `T *__ptr64` with 32 are types of their own (`types.Kind.other_pointer`) that are only kept:
read, they are the usual pointer. `__asm` becomes an `asm` of GCC in the syntax of Intel; variables of the file are in its
text, others get a register for their address, or a copy on the stack when there is none left.

Refused: `__try`, `__vectorcall` with more floats than fit; on 32-bit x86 a `try` within an argument of a call with such an
object, and covariant results of functions that take one.

**thread_local variables** that need code are reached through a function that has them begin (`_ZTW...`), as the ABI
says; `_ZTH...` exists where a file has something to do for them. All of a file begin when a thread first uses one of
them, those of templates and inline ones each alone, those of functions at their declaration. `constinit` and `__thread`
promise that there is no code. More at the top of `module.sig`.

**Atomic operations** on 1, 2, 4 and 8 bytes are instructions, all others calls of `__atomic_load`, `__atomic_store`,
`__atomic_exchange` and `__atomic_compare_exchange`; `__atomic_always_lock_free` says the same. All are sequentially
consistent, except relaxed and release stores. An `_Atomic` class of at most 16 bytes is as large as a power of two, and
the bytes behind its value are zero. `++x` and `x += 1` of an `_Atomic` object are one step and give the new value, not
the variable: reading it again could give what somebody else wrote.

**Vectors and `_Complex`** stay in memory between operations, and a vector is worked on element by element; joining them
is left to the optimizer. On an x86 with `module.Config.x86` set, vectors of 16 bytes, and of 32 with AVX, are loaded,
worked on and stored whole, so that `mem2reg` keeps them in registers. A function with `__attribute__((target("avx2")))`
is compiled for such a processor, is not put in place in others, and clears the upper halves of the registers at its end;
using a built-in function without its feature is an error. Integers in vectors wrap around. A vector of bool (`ext_vector_type`) has one bit for each
element. The product of complex numbers is computed in place and by `__muldc3` only when both halves are no numbers;
quotients come from `__divdc3`. Static variables of these types with a value get it when the program starts.

**Inline assembly**: the operands get registers in `inline_asm.sig`, the text is filled in by `assembler.inline_asm.expand`,
and the function has one step that reads and writes these registers. Without operands the text goes out as it is.

**Coroutines** are two functions and a frame. The function itself takes the memory, copies the parameters, makes the
promise and the result, and calls the body, `void body(void *frame)`. The body is lowered as every function is; then
`gen_coroutine.move` puts its slots and all values that are needed after a stop into the frame, and a number there says
where it goes on. The first two words of the frame (go on, destroy) and the place of the promise are those of other
compilers, so handles can be shared with their objects. Destroying goes on with the body, which sees a flag and leaves
all blocks. The body is compiled first: only then its frame has a size. Going on with another coroutine
(`await_suspend` that returns a handle) is a jump; only on WebAssembly it is a call, and a long
chain needs stack. Numbers and pointers whose address nobody takes and that are not read after a stop stay out of the
frame; all other variables are there. The memory is always taken, never the caller's stack: the frame's address goes to the
awaiters, which may keep it, and nothing here follows where it goes, so it is not known that the caller outlives it. Refused: more alignment than `new` gives, `alloca`, and a function
in which only a branch that `if constexpr` leaves out has one of the three words.

## What is an error, and what is not right yet

Errors that say "not supported": modules, an assignment whose object is a parameter and that is defaulted, objects with
addresses of parts as template arguments, those of the `__builtin_ia32_` functions with vectors of 64
bytes or for AMX, AVX10.2, AVX512-FP16 and XOP, `asm goto` elsewhere than on x86-64, AArch64
and RISC-V, operands of `asm` on the x87 stack or in two registers elsewhere than on x86-64, flags as outputs elsewhere
than on x86-64 and AArch64, default arguments in more than two declarations of a function template. In constants: `++`
and `+=` of `_Atomic` objects.

**Aliases without arguments** (`B b(1);` with `template <class T> using B = A<T, int>;`): the guides are those of `A`. What `B`
fixes counts as written, the rest of `A`'s arguments comes from those of `B` once these are found, and guides whose class `B`
cannot give are left out. Refused: `B<T> = A<other<T>>` with an object of a class made from `other<T>`.

**Thunks of variadic functions** are the function once more, with `this` moved at the start and the result at every `return`.

A class with a base that has virtual bases is no aggregate, as with GCC; Clang takes it for one.

**`consteval`**: `gen_expr.immediate` computes such a call when the code around it is made, and writes down the result; an
object is copied from a constant. When it is no constant, the error says which rule was broken and names the call. Inside
of functions that become consteval themselves (lambdas, defaulted functions, instances of constexpr templates) it is an
ordinary call. A function that is never compiled is not checked.

**Memory in constants** has its cells at the end of the room of `Parser.cells`, because it outlives the variables of the
function that asked for it. All of it must be given back before the constant is finished. Memory of `operator new` (only
in `std::allocator`) has no type until its `void *` becomes a pointer to one. Objects with virtual bases are constants
since C++26; where such a base is in a variable is known in every standard.

**Computed goto**: `&&x` is a number, and all `goto *` of a function meet in one switch over the labels whose address is
taken. It is refused where it could leave a block with objects that are destroyed.

**Vectors** (`elements.sig`): those of `ext_vector_type` have elements with names (`.x`, `.xyz`, `.rgba`, `.s01`, `.lo`,
`.hi`, `.even`, `.odd`). `__builtin_elementwise_` functions work on numbers and vectors, `__builtin_reduce_max` and `_min`
on floating point too, where one that is no number loses; `__builtin_ordered_reduce_fadd` and
`__builtin_reduce_assoc_fadd` add from the first element to the last.

**`_Float16`** is computed with as `float` and rounded after every step (`FLT_EVAL_METHOD` 0 for it), with conversions of
16 bits that need neither the processor nor a library.

**`(int[]){1, 2}`** lives until the end of the whole expression as in Clang's C++, outside of functions as long as the program.

Differences without an error at the place:

- Access (`private`, `protected`) is checked everywhere (`access.sig`), after the choice between overloads, and counts in SFINAE.
  A friend that depends on parameters of its own template (`template <class T> friend class A<T>::B;`) opens the class to
  everybody. Not asked about: the destructor of a temporary, and the `operator delete` that a `new` would call.
- Names of constrained functions are those of Clang 18 and later (`Q`, `Tk`, `Tn`, `Tt`, `rq`; `written.sig` reads the
  constraints for them). Where a constraint has something in it that cannot be written (a lambda, `new`), a hash of its
  tokens stands for it: then objects of this front end fit each other, but not those of other compilers. GCC writes
  qualified names in expressions in another way than Clang.
- `C... Ts` and `C auto n` are taken as a whole when constraints are compared.
- A constructor whose parameters need members of the class other than aliases gives no deduction guide.
- Signatures of redeclared templates are not seen to be the same when a dependent type in them has an expression that has
  no name (a lambda). Constraints are compared as expressions, whatever the parameters are called.
- `__PRETTY_FUNCTION__` (`spell.sig`) is Clang's, but default template arguments are written too, aliases are written as
  what they stand for, and lambdas and unnamed classes do not say where they stand.
- The type of a handler is not checked against those before it, which may take everything.
- In constants, operands of an overloaded `=` are not evaluated from right to left; in code they are.
- A returned variable is made in the place of the result (`result.sig`) when its class is returned in memory and every
  `return` in the rest of its block names it; a parameter never is. Constants always move or copy it.
- The key function of a class can be one that becomes inline outside of it, as with Clang and GCC: then every file with
  that function has the vtable. On ARM, WebAssembly and Apple's ARM64 it is the next function.
- Debug information of optimized code tells where variables are, in registers too, for x86-64 and ARM64; for other
  processors only of those in memory. CodeView has no places for the variables of coroutines that stay in memory.
- macOS: the function of a thread_local variable keeps no more registers than others. Clang's callers in other files
  expect that it does (`cxx_fast_tlscc`), so a thread_local variable with code cannot be shared with their objects.
- Instances nest 400 deep, which needs a thread with a large stack.

**Warnings**: `features.Options.warnings.flag("-Wall")` takes the flags one by one, and `Unit.warnings` must point to
`Preprocessor.warnings`; without that there are none. On without a flag: `return-type`, `switch`, `format`,
`format-security`, `division-by-zero`, `unused-value`, `unused-comparison`, `parentheses` (assignments as conditions, comparisons
next to `&`), `delete-abstract-non-virtual-dtor`. `-Wall` adds the brackets around `&&` and `&`,
`delete-non-virtual-dtor`, `unused-variable`, `uninitialized`, `self-assign`, `reorder`; `-Wextra` adds `sign-compare` and
`unused-parameter`; `-Wshadow` stands alone. Other names are not known: `flag` says so. They look at functions that are no text of
system headers, and are silent when not sure: `uninitialized` finds only a value that is read before anything else happens to
the variable, not one that is missing on some ways; `return-type` says nothing where there are labels or `asm`; `unused-variable`
is about numbers and pointers; `format` knows the `printf` family by its names, not the attribute, and not `scanf`.

## C, blocks and Objective-C

`Options.c` makes it a front end of C (`language.sig` has the words, `rules.sig` the conversions, initializers and
`_Generic`). Arrays of variable length are in `vla.sig`: a hidden variable has each length, and the stack goes back when the
block ends. `registers.sig` has `naked` functions, which are only their `asm`, and `register` variables of the whole file, only
for registers that no function uses, like the stack pointer. `state_builtins.sig` has `__builtin_setjmp` and other built-in
functions about the processor and the stack.

`ms_abi`, `sysv_abi`, `regparm` and `pcs` are part of a function's type (`types.Convention`), as `__stdcall` is.
`Lower.foreign` is the convention of a function that is called as on another system, `Lower.abi` the one of what it calls. In a
variadic function with `ms_abi` only the `__builtin_ms_va_` functions find the arguments. Blocks (`blocks.sig`, `gen_block.sig`) are closures
with the layout of Apple's runtime. A block of the function's own is on the stack until somebody copies it.

Objective-C is read by `objc_decl.sig`, `objc_expr.sig` and `objc_stmt.sig`, which make trees of C++: a class is a class
whose fields the runtime places, a message is a call of `objc_msgSend`. `records.sig` and `objc_data.sig` write what the
runtime reads, only for macOS (ABI 2) so far. `encode.sig` has the type strings.

**ARC** (`gen_arc.sig`) is a matter of the types of variables: `Type.own` says who keeps the object. The value of an
expression is lent and lives until the expression ends; `owned` gives it retained and takes over what a call has just
made. Nothing is removed afterwards, so there are more calls of `objc_retain` than with Clang, never fewer.

Not there: other runtimes, `objc_direct`, class stubs, instance variables with constructors or destructors of C++,
structures with counted objects in C, `ns_consumed` parameters and coroutines with ARC, structures in `@( )`. A cast
between an object and another pointer without `__bridge` is taken for one with it.

## What is left

Lines are estimates.

| Work | Lines |
|---|---|
| The refusals above | 1000 |
| Coroutines: no memory where the caller could give it (needs their calls inlined, or Clang's `coro_await_elidable`) | 600 |
| The tests of libc++ | 3000 changed |
| Visual C++: `__try` in C++ | 700 |

All sources of libunwind (3), libc++abi (18) and libc++ (62) are read, and programs with iostreams, exceptions, threads,
containers, `std::format`, `<regex>`, `<filesystem>`, `<ranges>` and `std::async` print the same on 15 processors under Linux.

## Tests

`sig build test-cxx`. The lower files test themselves; `pp_test.sig` tests the preprocessor with the examples of
the standard, and `parse_test.sig` whole programs that ask with `static_assert` what they mean. `run_test.sig` compiles
programs, runs their functions (as `ir.Func`) in a small machine, and looks at the static data.
