# PDB files

`src/pdb/` writes the file in which Windows debuggers (Visual Studio, WinDbg) and `std.debug` find
the functions, variables, types and lines of a program. The Sig compiler uses it for programs it
builds without LLVM. It has no allocator and no state of its own: all memory is the caller's, and a
table that is full answers `error.NoSpace`.

| File | What |
|---|---|
| `cv.sig` | CodeView records: symbols, types, lines (C13), annotations of inlined code, register numbers of x86, x86-64 and ARM64 |
| `model.sig` | What a front end tells debuggers: tables of types, functions, blocks and variables |
| `codeview.sig` | A model as the `.debug$S` and `.debug$T` of an object, in assembly text |
| `dwarf.sig` | A model as DWARF 4 or 5 in assembly text, and the pieces for front ends that write entries themselves |
| `types.sig` | The tables of types and ids, each record once, and their hash streams |
| `names.sig` | `/names`, the strings that lines and files point into |
| `gsi.sig` | The indexes of symbols by name and by address |
| `merge.sig` | `.debug$T` and `.debug$S` of object files that other compilers made |
| `msf.sig` | The container: blocks, the maps of free blocks, the directory |
| `pdb.sig` | `Program`: the streams, their sizes and the whole file |

## For a front end that prints assembly

It fills a `model.Model` and calls `codeview.write` or `dwarf.write` behind its code. Lines are its own matter: `.file`
and `.loc`, or for CodeView `.cv_file`, `.cv_func_id` with the number of the function in the model, and `.cv_loc`.
The C and C++ front ends of the Sig compiler do this.

## How to use it for a PDB

1. Put types into a `Table` (one for types, one for ids) and paths into `Names`.
2. Write the symbols and lines of each module with `cv` into an `Out`. Every function gets a
   `lines` subsection of its own, or one per part if its code comes from several files. A module
   has exactly one `checksums` subsection, and lines name a file by the place of its entry there.
3. For an object file: apply the relocations to its debug sections, then `merge.addTypes` and
   `merge.Object`.
4. `cv.linkScopes` on the symbols of every module.
5. Write what debuggers look up by name into one more `Out`: `procref`, `data32`, `udt`,
   `constant`, then `pub32`. `gsi.Index.init` sorts each part.
6. `Program.layout` gives the size, `Program.write` writes the file from front to back. Only what
   goes into it is in memory, never the file.
7. The image gets a debug directory entry of type 2 with `rsds(guid, age)`, the path of the PDB and
   a zero. GUID and age have to be those of the PDB.

## The streams

| Number | What |
|---|---|
| 0 | the old directory, empty |
| 1 | GUID, age, the streams with names |
| 2, 4 | types, ids |
| 3 | modules, which part of a section is whose, sections, source files |
| 5 | `/names` |
| 6, 7 | hashes of types and ids |
| 8, 9, 10 | globals, publics, and the symbols both point into |
| 11 | the section headers of the image |
| 12 | `/LinkInfo`, empty |
| 13 on | the modules: symbols, then lines |

## Limits

- Files up to 3.75 GiB: more gives `error.TooLarge`.
- Names longer than 61440 bytes are cut.
- Objects whose types are in another PDB (`/Zi`) or a precompiled header are refused with
  `error.Unsupported`. So are records of unknown kinds among types.
- Symbols of unknown kinds in objects are left out.

`sig build test-pdb` writes files and reads them back.
