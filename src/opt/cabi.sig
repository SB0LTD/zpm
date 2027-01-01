//! How C functions pass arguments and results: System V x86-64, Windows x64, AAPCS64,
//! Apple's ARM64 and Windows on ARM64; the conventions of 32-bit x86, AAPCS for ARM of 32 bits,
//! those of RISC-V and LoongArch, of MIPS (o32, n64), of PowerPC (System V for 32 bits, ELFv1, ELFv2), of
//! z/Architecture, of SPARC (V9 and V8), of the 68000's family (System V, as Linux has it), of AVR
//! (avr-gcc's), of WebAssembly (the tool conventions' "BasicCABI") and of BPF (clang's).
//!
//! A front end describes a type by its size, its alignment and its scalar parts (`Type`),
//! and gets back where the bytes go. No allocator, no dependency on a front end's types.
//!
//!     var s: State = .init(.sysv, variadic);
//!     const r = s.ret(result_type);            // first: a hidden pointer takes a register
//!     for (params) |t| const a = s.arg(t, named);
//!     s.stack                                  // bytes of stack arguments
//!     s.pops()                                 // how many of them the callee takes off
//!
//! With words of 4 bytes, a part of 8 in a general register is in that and the next one (on x86
//! in eax and edx). AVR's registers are bytes: a part is in as many of them, the lowest one first.
//!
//! Where memory has the high byte first, a part that does not fill its register is its lower end,
//! or, if it says so (`Part.image`), its upper end. A scalar that is narrower than its word on the
//! stack is at the end of it (`State.inset`).

const std = @import("std");
const ir = @import("ir.sig");
const Loc = ir.Loc;

pub const Abi = enum {
    sysv,
    win64,
    aapcs64,
    apple_arm64,
    win_arm64,
    // RISC-V and LoongArch: the size of a word, and of the floats that have registers.
    lp64,
    lp64f,
    lp64d,
    ilp32,
    ilp32f,
    ilp32d,
    // ARM of 32 bits, without and with float registers.
    aapcs,
    aapcs_vfp,
    // x86 of 32 bits: whose structs, and who takes the arguments off the stack.
    sysv32_cdecl,
    sysv32_stdcall,
    sysv32_fastcall,
    sysv32_thiscall,
    msvc32_cdecl,
    msvc32_stdcall,
    msvc32_fastcall,
    msvc32_thiscall,
    mingw32_cdecl,
    mingw32_stdcall,
    mingw32_fastcall,
    mingw32_thiscall,
    // FreeBSD, OpenBSD and DragonFly: as `sysv32`, but small structs come back in registers.
    bsd32_cdecl,
    bsd32_stdcall,
    bsd32_fastcall,
    bsd32_thiscall,
    // MIPS, with float registers. `Loc.stack` counts from the caller's stack pointer: in o32 the
    // first 16 bytes there belong to the arguments in registers.
    o32,
    n64,
    // PowerPC, with float registers. `Loc.stack` counts from behind the caller's header (8, 32 and, in
    // ELFv1, 48 bytes); with 64 bits the first 64 bytes there belong to the arguments in registers, and
    // ELFv1 has them always. Vector register n is `Loc.sse(first_vr + n)`.
    ppc32,
    elfv2,
    elfv1,
    // z/Architecture and SPARC of 64 bits, with float registers. `Loc.stack` counts from where the
    // caller's words for the registers end (160 and 176 bytes above its stack pointer), and a number
    // on the stack is stored as 8 bytes: `Pass.parts` says so also there. SPARC: the registers have
    // the caller's names, and float register 16 + n is the first half of n, which has a float of 32
    // bits else in its second one.
    s390x,
    sparcv9,
    // SPARC of 32 bits: all arguments are words in a row, floats too, and a number of 8 bytes may
    // be parted. `Loc.stack` counts from 92 bytes above the caller's stack pointer. The address of a
    // result in memory is at `Loc.stack(sparc64.hidden)`, comes back as well, and `State.pops` is
    // what the word behind the call says.
    sparcv8,
    // The 68000's family with float registers: every argument is on the stack.
    m68k,
    // AVR: a word has 2 bytes, and `Loc.stack` counts bytes. A part in registers may be a byte
    // larger than what is left of the value.
    avr,
    // WebAssembly: every part is a parameter of its own, whatever its type, and they have one
    // count: `Loc.gp(k)` and, for floats, `Loc.sse(k)`. What stands for `...` is the front end's.
    wasm32,
    wasm64,
    // BPF: words of 8 bytes in r1 to r5, then on the stack, where `Loc.stack` counts from the first
    // one. A struct comes back in memory, one of more than two words is passed by its address.
    // A processor whose stack cannot be seen by the callee needs a register for its address; that
    // is the front end's.
    bpf,

    /// ARM64.
    pub fn isArm(a: Abi) bool {
        return switch (a) {
            .aapcs64, .apple_arm64, .win_arm64 => true,
            else => false,
        };
    }
    pub fn isArm32(a: Abi) bool {
        return a == .aapcs or a == .aapcs_vfp;
    }
    pub fn isX86(a: Abi) bool {
        return a.x86() != null;
    }
    /// Bytes of a general register.
    pub fn word(a: Abi) u32 {
        return switch (a) {
            .sysv, .win64, .aapcs64, .apple_arm64, .win_arm64, .lp64, .lp64f, .lp64d, .n64, .elfv2, .elfv1, .s390x, .sparcv9, .wasm64, .bpf => 8,
            .avr => 2,
            else => 4,
        };
    }
    /// What the stack pointer is a multiple of at a call.
    pub fn stackAlign(a: Abi) u32 {
        return if (a == .avr) 1 else if (a == .m68k) 4 else if (a.isArm32() or a == .o32 or a == .s390x or a == .sparcv8 or a == .bpf) 8 else 16;
    }

    pub const X86 = struct {
        system: enum { sysv, msvc, mingw, bsd },
        how: How,

        fn isUnix(x: X86) bool {
            return x.system == .sysv or x.system == .bsd;
        }
        pub const How = enum { cdecl, stdcall, fastcall, thiscall };
    };
    pub fn x86(a: Abi) ?X86 {
        return switch (a) {
            .sysv32_cdecl => .{ .system = .sysv, .how = .cdecl },
            .sysv32_stdcall => .{ .system = .sysv, .how = .stdcall },
            .sysv32_fastcall => .{ .system = .sysv, .how = .fastcall },
            .sysv32_thiscall => .{ .system = .sysv, .how = .thiscall },
            .msvc32_cdecl => .{ .system = .msvc, .how = .cdecl },
            .msvc32_stdcall => .{ .system = .msvc, .how = .stdcall },
            .msvc32_fastcall => .{ .system = .msvc, .how = .fastcall },
            .msvc32_thiscall => .{ .system = .msvc, .how = .thiscall },
            .mingw32_cdecl => .{ .system = .mingw, .how = .cdecl },
            .mingw32_stdcall => .{ .system = .mingw, .how = .stdcall },
            .mingw32_fastcall => .{ .system = .mingw, .how = .fastcall },
            .mingw32_thiscall => .{ .system = .mingw, .how = .thiscall },
            .bsd32_cdecl => .{ .system = .bsd, .how = .cdecl },
            .bsd32_stdcall => .{ .system = .bsd, .how = .stdcall },
            .bsd32_fastcall => .{ .system = .bsd, .how = .fastcall },
            .bsd32_thiscall => .{ .system = .bsd, .how = .thiscall },
            else => null,
        };
    }
    /// The same system's convention with another word for it.
    pub fn with(a: Abi, how: X86.How) Abi {
        const x = a.x86() orelse return a;
        return switch (x.system) {
            .sysv => switch (how) {
                .cdecl => .sysv32_cdecl,
                .stdcall => .sysv32_stdcall,
                .fastcall => .sysv32_fastcall,
                .thiscall => .sysv32_thiscall,
            },
            .msvc => switch (how) {
                .cdecl => .msvc32_cdecl,
                .stdcall => .msvc32_stdcall,
                .fastcall => .msvc32_fastcall,
                .thiscall => .msvc32_thiscall,
            },
            .mingw => switch (how) {
                .cdecl => .mingw32_cdecl,
                .stdcall => .mingw32_stdcall,
                .fastcall => .mingw32_fastcall,
                .thiscall => .mingw32_thiscall,
            },
            .bsd => switch (how) {
                .cdecl => .bsd32_cdecl,
                .stdcall => .bsd32_stdcall,
                .fastcall => .bsd32_fastcall,
                .thiscall => .bsd32_thiscall,
            },
        };
    }
    pub fn isRisc(a: Abi) bool {
        return switch (a) {
            .lp64, .lp64f, .lp64d, .ilp32, .ilp32f, .ilp32d => true,
            else => false,
        };
    }
    /// Bytes of the floats that RISC-V and LoongArch pass in float registers.
    fn flen(a: Abi) u32 {
        return switch (a) {
            .lp64f, .ilp32f => 4,
            .lp64d, .ilp32d => 8,
            else => 0,
        };
    }
};

/// PowerPC and z/Architecture: which float register stands for the first vector register.
pub const first_vr: u32 = 64;
/// z/Architecture: the vector registers that have arguments. The first one has a result.
const z_vectors = [8]u8{ 24, 26, 28, 30, 25, 27, 29, 31 };

/// Where 32-bit x86 gives back a float or a double.
pub const st0: u32 = @import("x86_32.sig").top;

/// A scalar inside a type. `size` 16 of kind `float` is binary128 or a vector.
pub const Leaf = struct {
    off: u32,
    size: u32,
    kind: Kind,
    /// It is no field of the struct itself but one of a struct, union or array in it. Only n64
    /// asks.
    deep: bool = false,

    pub const Kind = enum { int, float, vector, x87 };
};

pub const Type = struct {
    size: u32,
    alignment: u32,
    /// A struct, union or array, or a complex number.
    aggregate: bool = false,
    /// Parts in any order; of a union those of all its members. More than `max_leaves` are not
    /// needed: a type of more than 64 bytes goes through memory everywhere.
    leaves: []const Leaf,
    /// A field that is not where its alignment wants it (`packed`).
    unaligned: bool = false,
    /// A complex number: Windows and System V treat it as a struct, `complex long double` not.
    complex: bool = false,
    /// There is a union in it: RISC-V and LoongArch pass it as integers.
    has_union: bool = false,
    /// A struct with one field, which is a float or such a struct. z/Architecture and ELFv1 ask; for the
    /// latter an array of one and floats of 128 bits count as well. For
    /// WebAssembly the field may be any scalar, also in a union or an array of one, and is all of it.
    single: bool = false,
    /// What `vector` found for a vector that is no number of another kind to the convention.
    vector: enum {
        none,
        /// As an argument by its address.
        indirect,
        /// `count` arguments or results: the one leaf is the first of them, the others follow it.
        split,
        /// In vector registers, 16 bytes in each.
        simd,
        /// A result in memory of the caller, an argument (x86-64) on the stack, whatever its size is.
        memory,
    } = .none,
    count: u32 = 0,
    /// `vector` is what Windows on x86-64 does, which System V's functions know nothing of, and the other
    /// way round: between the two a vector is only its bytes.
    win: bool = false,
    /// Of a `vector` that is not in registers as it is in memory: its elements are so many bytes apart
    /// there, each an integer without a sign. `size` is that of these lanes then (a register may have
    /// something behind the last one). 0: as in memory.
    lane: u32 = 0,
    /// With `lane`, about the memory: bytes of an element, 0 for one bit, and of all of it.
    element: u32 = 0,
    whole: u32 = 0,

    /// One of the arguments a vector is `split` into.
    pub fn one(t: Type) Type {
        const n = t.leaves[0].size;
        return .{ .size = n, .alignment = n, .leaves = t.leaves, .win = t.win };
    }
};

pub const Vector = struct {
    size: u32,
    alignment: u32,
    /// Elements, bytes of each, and whether they are floats.
    count: u32,
    element: u32,
    float: bool,
    result: bool,
    /// The processor has the registers for vectors that its convention asks for: NEON, AltiVec or, for
    /// more than 16 bytes, AVX. On z/Architecture those of its vector facility.
    registers: bool,
    /// Elements of one bit: a vector of bool. `element` says nothing then.
    bits: bool = false,
    /// The highest byte of a number is first in memory.
    big: bool = false,
    /// x86: there are registers of 64 bytes (AVX-512).
    huge: bool = false,

    /// In a vector register, with `lane` bytes for each element. `size`: of the register's part that counts.
    fn lanes(v: Vector, leaf: *[1]Leaf, lane: u32, size: u32) Type {
        leaf[0] = .{ .off = 0, .size = size, .kind = .vector };
        return .{ .size = size, .alignment = size, .leaves = leaf, .count = v.count, .lane = lane, .element = if (v.bits) 0 else v.element, .whole = v.size };
    }
    /// Each element as a number of 32 bits in a place of its own.
    fn apart(v: Vector, leaf: *[1]Leaf) Type {
        var t = v.lanes(leaf, 4, 4 * v.count);
        leaf[0] = .{ .off = 0, .size = 4, .kind = .int };
        t.alignment = 4;
        t.vector = .split;
        return t;
    }
};
/// A vector of bool. One of a few bytes is a number to Clang, the bits of a larger one LLVM passes one by
/// one, unless a register for vectors has room for each of them.
fn mask(abi: Abi, v: Vector, leaf: *[1]Leaf) error{Unsupported}!Type {
    leaf[0] = .{ .off = 0, .size = v.size, .kind = .int };
    var t: Type = .{ .size = v.size, .alignment = v.alignment, .leaves = leaf };
    // Only the size counts.
    if (abi.isRisc()) return t;
    if (v.count < 2 or !std.math.isPowerOfTwo(v.count)) return error.Unsupported;
    var memory = t;
    memory.vector = .memory;
    switch (abi) {
        .sysv, .win64 => {
            if (abi == .sysv and (v.count == 128 or (v.count == 256 and v.registers) or (v.count == 512 and v.huge))) return if (v.result) memory else v.apart(leaf);
            if (v.size > 4) leaf[0].kind = .vector;
            return t;
        },
        .aapcs64, .apple_arm64, .win_arm64 => {
            if (v.result) return if (v.count <= 16) v.lanes(leaf, @max(8, v.count) / v.count, @max(8, v.count)) else memory;
            if (v.size <= 4) return t;
            if (v.size <= 16) return v.apart(leaf);
            t.vector = .indirect;
            return t;
        },
        .aapcs, .aapcs_vfp => {
            if (!v.result) return if (v.size <= 4) t else v.apart(leaf);
            if (!v.registers) return if (v.count <= 4) v.apart(leaf) else memory;
            if (v.count > 16) return memory;
            t = v.lanes(leaf, @max(8, v.count) / v.count, @max(8, v.count));
            t.alignment = 8;
            if (t.size == 8) leaf[0].kind = .float else t.vector = .simd;
            return t;
        },
        .ppc32 => {
            if (v.registers) return error.Unsupported;
            return if (v.result and v.count > 8) memory else v.apart(leaf);
        },
        .s390x => {
            if (!v.registers) return error.Unsupported;
            if (v.count <= 16) {
                t = v.lanes(leaf, 16 / v.count, 16);
                t.vector = .simd;
                return t;
            }
            if (v.result) return memory;
            if (v.count <= 128) return v.apart(leaf);
            t.vector = .indirect;
            return t;
        },
        else => {
            const x = abi.x86() orelse return error.Unsupported;
            if (!x.isUnix()) return error.Unsupported;
            if (v.count <= 16) {
                t = v.lanes(leaf, 16 / v.count, 16);
                t.vector = .simd;
                return t;
            }
            if (v.result) return memory;
            return if (v.count == 64) t else v.apart(leaf);
        },
    }
}
/// How a vector travels, by the rule Clang has for the processor. `leaf` lives as long as the type. An
/// error: the place depends on registers we make no code for, or nobody knows it.
pub fn vector(abi: Abi, v: Vector, leaf: *[1]Leaf) error{Unsupported}!Type {
    if (v.bits) return if (v.size == 0 or v.count == 0 or v.count > 8 * @as(u64, v.size)) error.Unsupported else mask(abi, v, leaf);
    if (v.size == 0 or v.count == 0 or v.element == 0 or v.count > v.size / v.element) return error.Unsupported;
    leaf[0] = .{ .off = 0, .size = v.size, .kind = .int };
    var t: Type = .{ .size = v.size, .alignment = v.alignment, .leaves = leaf };
    const even = std.math.isPowerOfTwo(v.count);
    var element = v.element;
    var count = v.count;
    var float = v.float;
    switch (abi) {
        // Only the size counts.
        .lp64, .lp64f, .lp64d, .ilp32, .ilp32f, .ilp32d => return t,
        .sysv => {
            // Those of a few bytes are a number.
            if (v.size > 4) leaf[0].kind = .vector;
            if (!v.result) {
                // So GCC has it.
                if (float and v.size == 8 and count == 1) t.vector = .memory;
                return t;
            }
            // With AVX one of 32 bytes has a register: see `isWide`.
            if (v.size <= 16 or (v.size == 32 and v.registers)) return t;
            if (element == 8 and count == 3) {
                t.vector = .split;
                t.count = 3;
                leaf[0] = .{ .off = 0, .size = 8, .kind = if (float) .float else .int };
            } else t.vector = if (even and count > 1 and element <= 8 and v.size <= 64) .simd else .memory;
            return t;
        },
        .win64 => {
            t.win = true;
            // The number itself.
            if (v.count == 1 and v.size <= 8) {
                if (float) leaf[0].kind = .float;
                return t;
            }
            leaf[0].kind = .vector;
            if (v.count == 1 or element > 8 or v.element * v.count > 64 * 8) return t;
            const bytes = element * count;
            const most: u32 = if (v.huge) 64 else if (v.registers) 32 else 16;
            if ((bytes <= 8 or bytes > most) and !even) {
                if (v.result and count > 3) {
                    t.vector = .memory;
                    return t;
                }
                if (float and element < 4) return error.Unsupported;
                t.vector = .split;
                t.count = count;
                leaf[0] = .{ .off = 0, .size = element, .kind = if (float) .float else .int };
                return t;
            }
            if (bytes <= most) {
                if (!v.result) t.vector = .indirect else if (bytes > 32) return error.Unsupported else if (v.size <= 8) leaf[0].kind = .float;
                return t;
            }
            // One address, or one register, for each part.
            if (v.result) {
                if (bytes > 4 * most) t.vector = .memory else if (v.huge) return error.Unsupported else t.vector = .simd;
                return t;
            }
            t.vector = .split;
            t.count = v.size / most;
            leaf[0].size = most;
            return t;
        },
        .aapcs64, .apple_arm64, .win_arm64 => {
            if (v.size > 4) leaf[0].kind = .vector else if (v.result) return fewBytes(v, leaf);
            if (v.size < 4 and v.big) {
                // As four bytes of memory, of which these are the first.
                t = v.lanes(leaf, element, 4);
                leaf[0].kind = .int;
            }
            return t;
        },
        .s390x => {
            leaf[0].kind = .vector;
            // By its address.
            if (!v.registers or v.size > 16) return t;
            if (even or v.size == 16) {
                if (v.size < 16) t = v.lanes(leaf, element, 16);
                t.vector = .simd;
                return t;
            }
            if (float) return error.Unsupported;
            t.vector = .memory;
            return if (v.result and count > 4) t else v.apart(leaf);
        },
        // As a struct of integers.
        .n64 => {
            t.aggregate = true;
            return t;
        },
        .o32 => {
            // Integers come back in registers, 16 bytes of them in four.
            if (v.result and !float and v.size == 16) {
                // Of 12 bytes the last register has nothing.
                if (!even and v.count * v.element != 12) return error.Unsupported;
                t.vector = .split;
                t.count = 4;
                leaf[0].size = 4;
                return t;
            }
            t.aggregate = !v.result or float or v.size > 16;
            return t;
        },
        // One parameter, if the engine has vectors.
        .wasm32, .wasm64 => {
            if (!v.registers or v.size != 16) return error.Unsupported;
            leaf[0].kind = .vector;
            t.vector = .simd;
            return t;
        },
        .elfv2, .elfv1 => {
            if (v.size == 16) {
                if (!v.registers) return error.Unsupported;
                leaf[0].kind = .vector;
            }
            if (v.size > 16) t.vector = .indirect;
            return t;
        },
        .ppc32 => if (v.registers) return error.Unsupported,
        .sparcv8, .m68k => {},
        .sparcv9 => if (v.size > @as(u32, if (v.result) 32 else 16)) return t,
        .aapcs, .aapcs_vfp => {
            const whole = v.size == 8 or v.size == 16;
            if (v.result) {
                if (v.size > 16) {
                    t.aggregate = true;
                    return t;
                }
                // Elements of a short one are made wider to fill the register.
                if (v.registers and !whole) {
                    t = fewBytes(v, leaf);
                    if (t.vector == .split) return t;
                    leaf[0].kind = .float;
                    return t;
                }
            } else {
                if (v.size <= 4) return t;
                if (!even and !whole) {
                    t.vector = .indirect;
                    return t;
                }
            }
            t.alignment = 8;
            if (v.registers) {
                if (v.size > 128) return error.Unsupported;
                if (v.size == 8) leaf[0].kind = .float else t.vector = .simd;
                return t;
            }
            if (!even and !v.result) {
                element = 4;
                count = v.size / 4;
                float = false;
            }
        },
        else => {
            const x = abi.x86() orelse return error.Unsupported;
            if (v.count == 1) {
                // The number itself.
                if (v.size > 8) return error.Unsupported;
                if (float) leaf[0].kind = .float;
                return t;
            }
            // What the registers of MMX held.
            if (!v.result and x.isUnix() and !float and v.element < 8 and v.count * v.element == 8) return t;
            if (v.size > 16 and v.registers) return error.Unsupported;
            if (even or v.size == 16) {
                // No room for all parts.
                if (v.size > 16 * max_parts) return error.Unsupported;
                leaf[0].kind = .vector;
                t.vector = .simd;
                return t;
            }
            // al, dl and cl, or what of their registers a number of this size has.
            if (v.result and (float or element > 4 or count > 3)) {
                t.vector = .memory;
                return t;
            }
        },
    }
    if (element > 8 or (float and element < 4)) return error.Unsupported;
    t.vector = .split;
    t.count = count;
    leaf[0] = .{ .off = 0, .size = element, .kind = if (float) .float else .int };
    return t;
}
/// ARM: up to four bytes that come back. The elements are made wider until they fill a register for
/// vectors; three have no such width, and come back one by one.
fn fewBytes(v: Vector, leaf: *[1]Leaf) Type {
    if (v.count == 3) return v.apart(leaf);
    return v.lanes(leaf, if (v.count == 1 or v.float) v.element else 8 / v.count, 8);
}
/// Whether `va_arg` finds a `vector` where a call puts it: its bytes are in a row.
pub fn vectorInRow(abi: Abi, t: Type) bool {
    if (t.win) return true;
    return t.lane == 0 and switch (t.vector) {
        .none, .indirect, .memory => true,
        .split => abi != .ppc32 and t.count <= 16 and t.leaves[0].size >= abi.word() and t.count * t.leaves[0].size == t.size,
        // Behind `...` they are always on the stack there.
        .simd => abi != .s390x and (!abi.isX86() or t.size == 16),
    };
}
/// A vector as its bytes, for a function of another system and for the arguments behind `...`, which
/// `va_arg` takes from where a struct would be.
fn plainVector(t: Type, leaf: *[1]Leaf) Type {
    var x = t;
    x.vector = .none;
    x.win = false;
    leaf[0] = .{ .off = 0, .size = t.size, .kind = if (t.size > 4) .vector else .int };
    x.leaves = leaf;
    return x;
}
/// PowerPC of 64 bits: whether an argument begins at a word with an even number.
pub fn evenPpc(abi: Abi, t: Type) bool {
    // A struct in ELFv1 is only words, unless it is one number.
    const words_ = abi == .elfv1 and t.aggregate and !t.single;
    if (!words_ and vectorsOf(t) != null) return true;
    return t.aggregate and !t.complex and t.alignment >= 16 and (words_ or floatsOf(t) == null);
}

pub const max_leaves = 64;

/// Bytes [off, off + size) of a value and where they are.
pub const Part = struct {
    off: u32,
    size: u32,
    loc: u32,
    /// The word is as it would be loaded from memory at once. That is another one than the bytes
    /// alone only where the high byte comes first and `size` is less than a word.
    image: bool = false,
};

pub const Pass = struct {
    kind: Kind,
    /// Of an argument the last one may be all the rest, on the stack (ARM of 32 bits, MIPS,
    /// ELFv2). Two may overlap (ELFv2, SPARC): the later one counts.
    parts: [max_parts]Part = undefined,
    n: u8 = 0,
    /// Windows x64, floats in a call of a variadic function: the same bits in this register too.
    also: u32 = ir.none,

    pub const Kind = enum {
        /// No bytes.
        ignore,
        /// In `parts`.
        parts,
        /// The value's bytes themselves on the stack, at the one part's location.
        stack,
        /// A pointer to a copy the caller made; its place is the one part's.
        pointer,
        /// Results only, 80 bits: st(0), and st(1) for the second half of a complex number.
        x87,
    };
    pub fn slice(p: *const Pass) []const Part {
        return p.parts[0..p.n];
    }
    fn one(kind: Kind, size: u32, loc: u32) Pass {
        var p: Pass = .{ .kind = kind, .n = 1 };
        p.parts[0] = .{ .off = 0, .size = size, .loc = loc };
        return p;
    }
    fn add(p: *Pass, off: u32, size: u32, loc: u32) void {
        p.parts[p.n] = .{ .off = off, .size = size, .loc = loc };
        p.n += 1;
    }
};
/// The elements of a vector of 32 are the most.
pub const max_parts = 34;

const sysv_gp = [_]u8{ 7, 6, 2, 1, 8, 9 };
const win_gp = [_]u8{ 1, 2, 8, 9 };

pub const State = struct {
    abi: Abi,
    variadic: bool,
    gp: u32 = 0,
    sse: u32 = 0,
    stack: u32 = 0,
    /// ARM of 32 bits: s0 to s15 that are free.
    free: u32 = 0xffff,
    /// The address of the result's memory is the first argument on the stack.
    hidden: bool = false,
    /// SPARC of 32 bits: the size of the structure that comes back, as far as an instruction has
    /// room for it; never 0.
    returned: u32 = 0,
    /// Windows, x86 of 32 bits: vectors that had registers.
    vectors: u32 = 0,
    /// x86 of 32 bits: the words of integers that eax, edx and ecx still have room for.
    regparm: u8 = 0,
    /// x86-64: the function has AVX, and vectors of 32 bytes have registers.
    avx: bool = false,
    /// Floats and vectors travel in general registers, as the integers of their bytes: no other
    /// ones may be used. The conventions without float registers (`lp64`, `aapcs`) are so anyway.
    soft: bool = false,
    /// The highest byte comes first. Only ARM of 32 bits asks: two floats of four bytes are no double then.
    big: bool = false,
    /// PowerPC of 64 bits and z/Architecture: vector registers that are used, from v2 on or in the order
    /// of `z_vectors`.
    vr: u32 = 0,
    /// RISC-V and LoongArch: the first register for words and for floats; `loongarch`
    /// changes them, the conventions are the same.
    word0: u32 = 10,
    sse0: u32 = 10,

    /// x86-64: where the third of three doubles comes back stands for the top of the x87's stack.
    pub const third_double = Loc.sse(7);

    pub fn init(abi: Abi, variadic: bool) State {
        return .{ .abi = abi, .variadic = variadic, .stack = switch (abi) {
            .win64 => 32,
            .o32 => 16,
            // The callee may store its registers there only if it was told that there is room.
            .elfv2 => if (variadic) 64 else 0,
            .elfv1 => 64,
            else => 0,
        } };
    }

    /// `init` for LoongArch: a0 is r4 and fa0 is f0.
    pub fn loongarch(abi: Abi) State {
        var s: State = .init(abi, false);
        s.word0 = 4;
        s.sse0 = 0;
        return s;
    }

    /// After all arguments: how many bytes of them the callee takes off the stack.
    pub fn pops(s: *const State) u32 {
        const x = s.abi.x86() orelse return s.returned;
        if (x.how != .cdecl and !s.variadic) return s.stack;
        return if (s.hidden and x.isUnix()) 4 else 0;
    }

    /// High byte first: by how much what `arg` put on the stack stands behind the place it said.
    pub fn inset(abi: Abi, t: Type) u32 {
        const w = abi.word();
        if (t.size == 0 or t.size >= w) return 0;
        return switch (abi) {
            .o32, .sparcv9, .aapcs64, .aapcs, .aapcs_vfp => if (t.aggregate) 0 else w - t.size,
            // Floats begin their word.
            .n64 => if (t.aggregate or (t.leaves[0].kind == .float and t.size >= 4)) 0 else w - t.size,
            .lp64, .lp64f, .lp64d, .ilp32, .ilp32f, .ilp32d => if (t.aggregate or t.complex) 0 else w - t.size,
            else => w - t.size,
        };
    }

    /// Whether what is known about the vector `t` is for functions of another system.
    pub fn isOther(s: *const State, t: Type) bool {
        if (t.win) return s.abi != .win64 or s.soft;
        return s.abi == .win64 and t.vector != .none;
    }

    /// Where the result is. `pointer`: the caller passes the address of memory for it, at the
    /// part's location, and on x86-64 the callee gives that address back in rax.
    pub fn ret(s: *State, t0: Type) Pass {
        if (t0.size == 0) return .{ .kind = .ignore };
        var bytes: [1]Leaf = undefined;
        if (s.isOther(t0)) return s.ret(plainVector(t0, &bytes));
        if (t0.vector == .memory) {
            // As a struct that is large everywhere.
            const first_: [1]Leaf = .{.{ .off = 0, .size = 8, .kind = .int }};
            return s.ret(.{ .size = 128, .alignment = t0.alignment, .aggregate = true, .leaves = &first_ });
        }
        var leaf: [1]Leaf = undefined;
        const t = if (s.soft) integers(s.abi, t0, &leaf) else t0;
        if (s.soft and t.size == 16) switch (s.abi) {
            // Two doubles: as many registers as arguments of the library have.
            .o32 => if (t0.complex and t0.leaves[0].kind == .float) return s.row(t, 0, 4, 2, 0, false),
            // The second half in $4, not in $3: so GCC has it.
            .n64 => if (isFloat(t0) and !t0.complex) {
                var p: Pass = .{ .kind = .parts };
                p.add(0, 8, Loc.gp(2));
                p.add(8, 8, Loc.gp(4));
                return p;
            },
            // Only structures come back in memory.
            .sparcv8 => if (t0.complex and t0.leaves[0].kind == .float) return s.row(t, 0, 4, 8, 0, false),
            else => {},
        };
        switch (t.vector) {
            .none, .indirect, .memory => {},
            .split => return s.retSplit(t),
            .simd => return s.retSimd(t),
        }
        // Windows does so for the vector itself, not for a struct around it.
        if (s.avx and isWide(t) and (s.abi == .sysv or (s.abi == .win64 and !t.aggregate))) return .one(.parts, 32, Loc.sse(0));
        switch (s.abi) {
            .sysv => {
                if (isX87(t)) return .{ .kind = .x87, .n = if (t.complex) 2 else 1 };
                var class: [2]Class = undefined;
                if (!classify(t, &class)) {
                    s.gp = 1;
                    return .one(.pointer, 8, Loc.gp(7));
                }
                var g: u32 = 0;
                var x: u32 = 0;
                return eightbytes(t, &class, &.{ 0, 2 }, &g, &x);
            },
            .win64 => {
                if (!t.aggregate) {
                    const l = t.leaves[0];
                    if ((l.kind == .float and t.size <= 8) or (l.kind == .vector and t.size == 16)) return .one(.parts, t.size, Loc.sse(0));
                    // A 128-bit integer comes back in xmm0.
                    if (l.kind == .int and t.size == 16 and !s.soft) return .one(.parts, 16, Loc.sse(0));
                }
                if (winDirect(t)) return .one(.parts, t.size, Loc.gp(0));
                s.gp = 1;
                return .one(.pointer, 8, Loc.gp(1));
            },
            .lp64, .lp64f, .lp64d, .ilp32, .ilp32f, .ilp32d => {
                const w = s.abi.word();
                var r: State = .init(s.abi, false);
                r.word0 = s.word0;
                r.sse0 = s.sse0;
                if (r.floats(t)) |p| return p;
                if (t.size > 2 * w) {
                    s.gp = 1;
                    return .one(.pointer, w, Loc.gp(s.first()));
                }
                return r.argRisc(t, true);
            },
            .aapcs, .aapcs_vfp => return s.retArm32(t),
            .o32, .n64 => return s.retMips(t),
            .ppc32, .elfv2, .elfv1 => return s.retPpc(t),
            .s390x => {
                if (t.aggregate or t.complex or t.size > 8 or t.leaves[0].kind == .vector) {
                    s.gp = 1;
                    return .one(.pointer, 8, Loc.gp(2));
                }
                return .one(.parts, t.size, if (isFloat(t)) Loc.sse(0) else Loc.gp(2));
            },
            .sparcv9 => {
                if (t.size > 32) {
                    // Its address comes back as well.
                    s.gp = 1;
                    return .one(.pointer, 8, Loc.gp(8));
                }
                // %f0, the first half of its register.
                if (isFloat(t) and t.size <= 4) return .one(.parts, t.size, Loc.sse(16));
                return sparcWords(t, 0, true);
            },
            .sparcv8 => {
                const float: u32 = if (t.leaves.len != 0 and t.leaves[0].kind == .float) t.leaves[0].size else 0;
                if (t.complex and (float == 4 or float == 8)) {
                    // %f0 and %f1, or %d0 and %d2.
                    var p: Pass = .{ .kind = .parts };
                    p.add(0, float, Loc.sse(if (float == 4) 16 else 0));
                    p.add(float, float, Loc.sse(if (float == 4) 0 else 1));
                    return p;
                }
                if (t.aggregate or t.size > 8) {
                    s.returned = if (t.size & 0xfff != 0) t.size & 0xfff else 0x1000;
                    return .one(.pointer, 4, Loc.stack(@import("sparc64.sig").hidden));
                }
                if (float != 0) return .one(.parts, t.size, Loc.sse(if (float == 4) 16 else 0));
                return .one(.parts, t.size, Loc.gp(8));
            },
            .m68k => return retM68k(t),
            .wasm32, .wasm64 => {
                if (wasmScalar(t) == null or t.size > 8) {
                    s.gp = 1;
                    return .one(.pointer, s.abi.word(), Loc.gp(0));
                }
                var r: State = .init(s.abi, false);
                return r.argWasm(t);
            },
            .avr => {
                if (t.size > 8) {
                    // The first argument.
                    var pointer: Type = t;
                    pointer.size = 2;
                    var p = s.argAvr(pointer);
                    p.kind = .pointer;
                    return p;
                }
                const n = std.math.ceilPowerOfTwoAssert(u32, t.size);
                return .one(.parts, t.size, Loc.gp(if (n <= 2) 24 else if (n == 4) 22 else 18));
            },
            .bpf => {
                if (t.aggregate or t.complex or t.size > 16) {
                    // The first argument.
                    s.gp = 1;
                    return .one(.pointer, 8, Loc.gp(1));
                }
                var p: Pass = .{ .kind = .parts };
                var off: u32 = 0;
                while (off < t.size) : (off += 8) p.add(off, @min(8, t.size - off), Loc.gp(p.n));
                return p;
            },
            .aapcs64, .apple_arm64, .win_arm64 => {
                // Results are never treated as those of variadic functions.
                if (hfa(t)) |size| {
                    var p: Pass = .{ .kind = .parts };
                    var off: u32 = 0;
                    while (off < t.size) : (off += size) p.add(off, size, Loc.sse(p.n));
                    return p;
                }
                if (t.size > 16) return .one(.pointer, 8, Loc.gp(8));
                var p: Pass = .{ .kind = .parts };
                var off: u32 = 0;
                while (off < t.size) : (off += 8) {
                    p.add(off, @min(8, t.size - off), Loc.gp(p.n));
                    p.parts[p.n - 1].image = t.aggregate;
                }
                return p;
            },
            else => return s.retX86(t),
        }
    }

    /// `named`: a parameter of the prototype, not one behind `...`.
    pub fn arg(s: *State, t0: Type, named: bool) Pass {
        if (t0.size == 0) return .{ .kind = .ignore };
        var bytes: [1]Leaf = undefined;
        if (s.isOther(t0) or (t0.win and !named)) return s.arg(plainVector(t0, &bytes), named);
        var leaf: [1]Leaf = undefined;
        // On x86 of 32 bits only vectors would have registers, and what they are decides about the
        // place on the stack.
        const t = if (!s.soft) t0 else if (!s.abi.isX86()) integers(s.abi, t0, &leaf) else x: {
            var x = t0;
            if (x.vector == .simd) x.vector = .none;
            break :x x;
        };
        switch (t.vector) {
            .none => {},
            .indirect => {
                const w = s.abi.word();
                const one = [1]Leaf{.{ .off = 0, .size = w, .kind = .int }};
                var p = s.arg(.{ .size = w, .alignment = w, .leaves = &one }, named);
                p.kind = .pointer;
                return p;
            },
            .split => return s.argSplit(t, named),
            .simd => return s.argSimd(t, named),
            .memory => return s.onStack(t, @max(8, t.alignment), 8),
        }
        return switch (s.abi) {
            .sysv => if (s.avx and named and s.sse < 8 and isWide(t)) blk: {
                s.sse += 1;
                break :blk .one(.parts, 32, Loc.sse(s.sse - 1));
            } else s.argSysV(t),
            .win64 => s.argWin64(t),
            .aapcs64, .apple_arm64, .win_arm64 => s.argArm(t, named),
            .lp64, .lp64f, .lp64d, .ilp32, .ilp32f, .ilp32d => s.argRisc(t, named),
            .aapcs, .aapcs_vfp => s.argArm32(t),
            .o32 => s.argO32(t),
            .n64 => s.argN64(t, named),
            .ppc32 => s.argPpc32(t),
            .elfv2, .elfv1 => s.argPpc64(t, named),
            .s390x => s.argS390(t),
            .sparcv9 => s.argSparc(t, named),
            .sparcv8 => s.argSparc32(t),
            .m68k => s.onStack(t, 4, 4),
            .avr => s.argAvr(t),
            .bpf => s.argBpf(t),
            .wasm32, .wasm64 => s.argWasm(t),
            else => s.argX86(t),
        };
    }

    fn argBpf(s: *State, t: Type) Pass {
        if (t.size > 16) return .one(.pointer, 8, s.placeBpf());
        var p: Pass = .{ .kind = .parts };
        var off: u32 = 0;
        while (off < t.size) : (off += 8) {
            p.add(off, @min(8, t.size - off), s.placeBpf());
            // The second word of a struct is what memory has there.
            if (off != 0 and t.aggregate) p.parts[p.n - 1].image = true;
        }
        return p;
    }
    fn placeBpf(s: *State) u32 {
        if (s.gp < 5) {
            s.gp += 1;
            return Loc.gp(s.gp);
        }
        s.stack += 8;
        return Loc.stack(s.stack - 8);
    }

    // Vectors.

    /// Every element is an argument of its own; the first one begins where a number of 8 bytes would
    /// (SPARC V9: of 16). Call this, then `arg` with `Type.one` for each of the elements: `arg` with
    /// all of a vector can only name the parts of a small one, `max_parts` of them.
    pub fn begin(s: *State, t: Type) void {
        const e = t.leaves[0];
        if (t.count > 1) switch (s.abi) {
            .ppc32 => if (e.kind == .int or s.soft) {
                s.gp = std.mem.alignForward(u32, s.gp, 2);
                if (s.gp >= 8) s.stack = std.mem.alignForward(u32, s.stack, 8);
            },
            .aapcs, .aapcs_vfp => if (e.kind == .int or s.abi == .aapcs or s.variadic) {
                s.gp = std.mem.alignForward(u32, s.gp, 2);
                if (s.gp >= 4) s.stack = std.mem.alignForward(u32, s.stack, 8);
            },
            .sparcv9 => s.gp = std.mem.alignForward(u32, s.gp, 2),
            else => {},
        };
    }
    fn argSplit(s: *State, t: Type, named: bool) Pass {
        const e = t.leaves[0];
        const one = t.one();
        s.begin(t);
        var p: Pass = .{ .kind = .parts };
        for (0..t.count) |i| {
            const off = @as(u32, @intCast(i)) * e.size;
            const q = s.arg(one, named);
            for (q.parts[0..q.n]) |x| if (p.n < max_parts) p.add(off + x.off, x.size, x.loc);
        }
        return p;
    }
    /// Each in the next register for its kind, or all in memory.
    fn retSplit(s: *State, t: Type) Pass {
        const e = t.leaves[0];
        const n = t.count;
        // Registers for one element.
        const k = (e.size + s.abi.word() - 1) / s.abi.word();
        const hard = e.kind == .float and switch (s.abi) {
            .aapcs, .m68k => false,
            .aapcs_vfp => !s.variadic,
            else => true,
        };
        const most: u32 = switch (s.abi) {
            .ppc32 => 8,
            .sparcv8 => if (!hard) 6 else 16 / e.size,
            .sparcv9 => if (!hard) 6 else 32 / e.size,
            // LLVM has registers for integers only.
            .m68k => if (e.kind == .float) 0 else 2,
            .aapcs64, .apple_arm64, .win_arm64 => 8,
            else => if (hard) 16 / e.size else 4,
        };
        if (s.abi == .sysv or (s.abi == .win64 and e.kind == .float and e.size == 8 and n == 3)) {
            // rax, rdx, rcx, or xmm0, xmm1 and the x87's stack.
            var p: Pass = .{ .kind = .parts };
            if (e.kind == .float) {
                for ([_]u32{ Loc.sse(0), Loc.sse(1), third_double }, 0..) |r, i| p.add(@intCast(8 * i), 8, r);
                return p;
            }
            for ([_]u32{ 0, 2, 1 }, 0..) |r, i| p.add(@intCast(8 * i), 8, Loc.gp(r));
            return p;
        }
        if (s.abi.isX86() or s.abi == .win64) {
            // At most three, each in one register.
            var p: Pass = .{ .kind = .parts };
            for ([_]u32{ 0, 2, 1 }, 0..) |r, i| {
                if (i < n) p.add(@as(u32, @intCast(i)) * e.size, e.size, Loc.gp(r));
            }
            return p;
        }
        const from: u32 = switch (s.abi) {
            .ppc32 => 3,
            .sparcv8, .sparcv9 => 8,
            .o32, .s390x => 2,
            else => 0,
        };
        if (n * (if (hard) @as(u32, 1) else k) > most) {
            if (s.abi == .sparcv8) {
                s.returned = if (t.size & 0xfff != 0) t.size & 0xfff else 0x1000;
                return .one(.pointer, 4, Loc.stack(@import("sparc64.sig").hidden));
            }
            if (s.abi != .m68k) s.gp = 1;
            return .one(.pointer, s.abi.word(), Loc.gp(if (s.abi == .m68k) 9 else from));
        }
        var p: Pass = .{ .kind = .parts };
        if (hard and s.abi == .aapcs_vfp) {
            // As a struct of them: see `retArm32`.
            var off: u32 = 0;
            while (off < n * e.size) {
                const part: u32 = if (n > 2 and n * e.size - off >= 8 and !s.big) 8 else e.size;
                p.add(off, part, armFloat(off / 4, part));
                off += part;
            }
            return p;
        }
        for (0..n) |j| {
            const i: u32 = @intCast(j);
            const loc = if (!hard) Loc.gp(from + i * k) else if (s.abi == .ppc32) Loc.sse(1 + i) else if (e.size == 8) Loc.sse(i)
                // SPARC: %f0 is the first half of a register, %f1 its second one.
                else Loc.sse(if (i % 2 == 0) 16 + i / 2 else i / 2);
            p.add(i * e.size, e.size, loc);
        }
        return p;
    }
    fn argSimd(s: *State, t: Type, named: bool) Pass {
        if (s.abi == .s390x) {
            if (named and s.vr < z_vectors.len) {
                s.vr += 1;
                return .one(.parts, 16, Loc.sse(first_vr + z_vectors[s.vr - 1]));
            }
            // A word is enough for one of up to 8 bytes.
            const n: u32 = if (t.count != 0 and t.count * t.lane <= 8) 8 else 16;
            return .one(.parts, n, Loc.stack(s.take(n, 8, 8)));
        }
        if (s.abi == .wasm32 or s.abi == .wasm64) {
            s.gp += 1;
            return .one(.parts, t.size, Loc.sse(s.gp - 1));
        }
        var p: Pass = .{ .kind = .parts };
        var off: u32 = 0;
        if (s.abi.isArm32()) {
            if (s.abi == .aapcs or s.variadic) {
                // The same words as a struct of doubles has.
                var u = t;
                u.vector = .none;
                u.aggregate = true;
                return s.argArm32(u);
            }
            while (off < t.size) : (off += 16) {
                if (s.singles(4, 4)) |k| {
                    p.add(off, 8, armFloat(k, 8));
                    p.add(off + 8, 8, armFloat(k + 2, 8));
                } else p.add(off, 16, Loc.stack(s.take(16, 8, 4)));
            }
            return p;
        }
        if (!s.abi.x86().?.isUnix() and !s.variadic) {
            if (s.vectors == 3) return .one(.pointer, 4, Loc.stack(s.take(4, 4, 4)));
            s.vectors += 1;
        }
        while (off < t.size) : (off += 16) {
            const size = @min(16, t.size - off);
            if (!s.variadic and s.sse < 3) {
                p.add(off, size, Loc.sse(s.sse));
                s.sse += 1;
            } else p.add(off, size, Loc.stack(s.take(16, 16, 4)));
        }
        return p;
    }
    fn retSimd(s: *State, t: Type) Pass {
        if (s.abi == .wasm32 or s.abi == .wasm64) return .one(.parts, t.size, Loc.sse(0));
        if (s.abi == .s390x) {
            // A struct around one comes back in memory.
            if (!t.aggregate) return .one(.parts, 16, Loc.sse(first_vr + z_vectors[0]));
            s.gp = 1;
            return .one(.pointer, 8, Loc.gp(2));
        }
        var p: Pass = .{ .kind = .parts };
        var off: u32 = 0;
        if (s.abi.isArm32()) {
            const w: u32 = if (s.abi == .aapcs or s.variadic) 4 else 8;
            while (off < t.size) : (off += w) p.add(off, w, if (w == 4) Loc.gp(p.n) else Loc.sse(p.n));
            return p;
        }
        const step: u32 = if (s.avx) 32 else 16;
        if (t.size > @as(u32, if (t.win) 4 * step else 64)) {
            var u = t;
            u.vector = .none;
            return if (s.abi == .sysv) s.ret(u) else s.retX86(u);
        }
        while (off < t.size) : (off += step) p.add(off, @min(step, t.size - off), Loc.sse(p.n));
        return p;
    }

    /// The number that is all of `t`.
    fn wasmScalar(t: Type) ?Leaf {
        if (t.complex or (t.aggregate and !t.single) or t.leaves.len == 0) return null;
        return t.leaves[0];
    }
    fn argWasm(s: *State, t: Type) Pass {
        const l = wasmScalar(t) orelse {
            s.gp += 1;
            return .one(.pointer, s.abi.word(), Loc.gp(s.gp - 1));
        };
        var p: Pass = .{ .kind = .parts };
        // An integer or a float of 128 bits is two of 64.
        var off: u32 = 0;
        while (off < t.size) : (off += 8) {
            const float = l.kind == .float and t.size <= 8;
            p.add(off, @min(8, t.size - off), if (float) Loc.sse(s.gp) else Loc.gp(s.gp));
            s.gp += 1;
        }
        return p;
    }

    /// In a data register what has the size of a number and its alignment, in fp0 a float, also one
    /// that is all of a struct; else a1 has the address, which comes back in d0 and a0.
    fn retM68k(t: Type) Pass {
        // One of 80 bits fills fp0.
        if (!t.aggregate and !t.complex and isX87(t)) return .{ .kind = .x87, .n = 1 };
        const l: Leaf = if (t.leaves.len != 0) t.leaves[0] else .{ .off = 0, .size = 0, .kind = .int };
        const float = l.kind == .float and l.off == 0 and l.size == t.size and t.leaves.len == 1 and !t.has_union;
        if (float and (t.size == 4 or t.size == 8) and t.alignment >= 2) return .one(.parts, t.size, Loc.sse(0));
        if (t.size > 8 or !std.math.isPowerOfTwo(t.size) or t.alignment < @min(2, t.size)) return .one(.pointer, 4, Loc.gp(9));
        return .one(.parts, t.size, Loc.gp(0));
    }
    /// Downwards from r25, each at an even register and none below r8; behind the first one that
    /// does not fit all are on the stack, and there are all of a variadic function. `gp` counts
    /// the registers that are gone.
    fn argAvr(s: *State, t: Type) Pass {
        const even = std.mem.alignForward(u32, t.size, 2);
        if (s.variadic or s.gp + even > 18) {
            s.gp = 18;
            return s.onStack(t, 1, 1);
        }
        s.gp += even;
        var p: Pass = .{ .kind = .parts };
        var off: u32 = 0;
        while (off < t.size) {
            // As many bytes as one number can have there.
            var n: u32 = @min(8, t.size - off);
            if (std.math.ceilPowerOfTwoAssert(u32, n) > even - off) n = std.math.floorPowerOfTwo(u32, n);
            p.add(off, n, Loc.gp(26 - s.gp + off));
            off += n;
        }
        return p;
    }

    fn argSysV(s: *State, t: Type) Pass {
        var class: [2]Class = undefined;
        if (!isX87(t) and classify(t, &class)) {
            var g: u32 = 0;
            var x: u32 = 0;
            const n = words(t);
            for (class[0..n]) |c| switch (c) {
                .int => g += 1,
                .sse, .sse16 => x += 1,
                .up => {},
            };
            if (s.gp + g <= 6 and s.sse + x <= 8) return eightbytes(t, &class, &sysv_gp, &s.gp, &s.sse);
        }
        return s.onStack(t, @max(8, t.alignment), 8);
    }

    fn argWin64(s: *State, t: Type) Pass {
        const k = s.gp;
        s.gp += 1;
        const direct = winDirect(t);
        const kind: Pass.Kind = if (direct) .parts else .pointer;
        const size: u32 = if (direct) t.size else 8;
        if (k >= 4) {
            s.stack = 32 + 8 * (k - 4) + 8;
            return .one(kind, size, Loc.stack(s.stack - 8));
        }
        if (direct and !t.aggregate and t.leaves[0].kind == .float) {
            var p: Pass = .one(.parts, size, Loc.sse(k));
            if (s.variadic) p.also = Loc.gp(win_gp[k]);
            return p;
        }
        return .one(kind, size, Loc.gp(win_gp[k]));
    }

    fn argArm(s: *State, t: Type, named: bool) Pass {
        const apple = s.abi == .apple_arm64;
        const as_ints = s.abi == .win_arm64 and s.variadic;
        if (apple and !named) {
            if (t.size > 16 and hfa(t) == null) return .one(.pointer, 8, Loc.stack(s.take(8, 8, 8)));
            return s.onStack(t, @max(8, t.alignment), 8);
        }
        if (!as_ints) if (hfa(t)) |size| {
            const n = t.size / size;
            if (s.sse + n <= 8) {
                var p: Pass = .{ .kind = .parts };
                for (0..n) |_| {
                    p.add(p.n * size, size, Loc.sse(s.sse));
                    s.sse += 1;
                }
                return p;
            }
            s.sse = 8;
            if (apple) return s.onStack(t, t.alignment, 1);
            return s.onStack(t, @max(8, @min(16, t.alignment)), 8);
        };
        if (t.size > 16) {
            if (s.gp < 8) {
                s.gp += 1;
                return .one(.pointer, 8, Loc.gp(s.gp - 1));
            }
            return .one(.pointer, 8, Loc.stack(s.take(8, 8, 8)));
        }
        const n = (t.size + 7) / 8;
        const wide = t.alignment >= 16;
        if (wide and !apple) s.gp = std.mem.alignForward(u32, s.gp, 2);
        if (s.gp + n <= 8) {
            var p: Pass = .{ .kind = .parts };
            for (0..n) |_| {
                p.add(8 * p.n, @min(8, t.size - 8 * p.n), Loc.gp(s.gp));
                p.parts[p.n - 1].image = t.aggregate;
                s.gp += 1;
            }
            return p;
        }
        if (as_ints and s.gp == 7 and !wide) {
            // The registers are the first 64 bytes of one area of arguments.
            s.gp = 8;
            var p: Pass = .{ .kind = .parts };
            p.add(0, 8, Loc.gp(7));
            p.add(8, t.size - 8, Loc.stack(s.take(8, 8, 8)));
            return p;
        }
        s.gp = 8;
        if (apple and !t.aggregate) return s.onStack(t, t.alignment, 1);
        return s.onStack(t, if (wide) 16 else 8, 8);
    }

    // RISC-V and LoongArch: eight registers for words and eight for floats.

    /// The first of the registers for words.
    fn first(s: *const State) u32 {
        return s.word0;
    }
    fn argRisc(s: *State, t: Type, named: bool) Pass {
        const w = s.abi.word();
        const a0 = s.first();
        // Before its size counts: two doubles are four words of a processor of 32 bits.
        if (named) if (s.floats(t)) |p| return p;
        if (t.size > 2 * w) {
            if (s.gp < 8) {
                s.gp += 1;
                return .one(.pointer, w, Loc.gp(a0 + s.gp - 1));
            }
            return .one(.pointer, w, Loc.stack(s.take(w, w, w)));
        }
        const wide = t.alignment >= 2 * w;
        // Only a variable argument begins at an even register.
        if (wide and !named) s.gp = std.mem.alignForward(u32, s.gp, 2);
        if (s.gp >= 8) return s.onStack(t, if (wide) 2 * w else w, w);
        const n = (t.size + w - 1) / w;
        if (w == 4 and !t.aggregate and n == 2 and s.gp + 2 <= 8) {
            s.gp += 2;
            return .one(.parts, 8, Loc.gp(a0 + s.gp - 2));
        }
        var p: Pass = .{ .kind = .parts };
        for (0..n) |_| {
            const off = w * p.n;
            const size = @min(w, t.size - off);
            if (s.gp < 8) {
                p.add(off, size, Loc.gp(a0 + s.gp));
                s.gp += 1;
            } else p.add(off, size, Loc.stack(s.take(w, w, w)));
            p.parts[p.n - 1].image = t.aggregate or t.complex;
        }
        return p;
    }
    /// One or two floats, or a float and an integer, each in a register of its own; null: not so.
    fn floats(s: *State, t: Type) ?Pass {
        const w = s.abi.word();
        const f = s.abi.flen();
        if (f == 0 or t.has_union or t.unaligned or t.leaves.len == 0 or t.leaves.len > 2) return null;
        var n: u32 = 0;
        for (t.leaves) |l| switch (l.kind) {
            .float => {
                if (l.size > f) return null;
                n += 1;
            },
            .int => if (l.size > w) return null,
            .vector, .x87 => return null,
        };
        const g = @as(u32, @intCast(t.leaves.len)) - n;
        if (n == 0 or s.sse + n > 8 or s.gp + g > 8) return null;
        var p: Pass = .{ .kind = .parts };
        for (t.leaves) |l| if (l.kind == .float) {
            p.add(l.off, l.size, Loc.sse(s.sse0 + s.sse));
            s.sse += 1;
        } else {
            p.add(l.off, l.size, Loc.gp(s.first() + s.gp));
            s.gp += 1;
        };
        return p;
    }

    // ARM of 32 bits.

    /// `n` single registers next to each other, the first a multiple of `step`; null: from now
    /// on floats go to the stack.
    fn singles(s: *State, n: u32, step: u32) ?u32 {
        const set = (@as(u32, 1) << @intCast(n)) - 1;
        var k: u32 = 0;
        while (k + n <= 16) : (k += step) {
            const m = set << @intCast(k);
            if (s.free & m != m) continue;
            s.free &= ~m;
            return k;
        }
        s.free = 0;
        return null;
    }
    fn argArm32(s: *State, t: Type) Pass {
        const wide = t.alignment >= 8;
        if (s.abi == .aapcs_vfp and !s.variadic) if (armVectors(t)) |size| {
            const k = s.singles(t.size / 4, size / 4) orelse return s.onStack(t, 8, 4);
            return doubles(t.size, k);
        };
        if (s.abi == .aapcs_vfp and !s.variadic) if (armFloats(t)) |size| {
            const n = t.size / size;
            // A half is alone in a single register.
            const one = @max(1, size / 4);
            const k = s.singles(n * one, one) orelse return s.onStack(t, if (wide) 8 else 4, 4);
            var p: Pass = .{ .kind = .parts };
            for (0..n) |i| p.add(@intCast(i * size), size, armFloat(k + one * @as(u32, @intCast(i)), size));
            return p;
        };
        if (wide) s.gp = std.mem.alignForward(u32, s.gp, 2);
        const n = (t.size + 3) / 4;
        // What does not fit is divided, but only when nothing is on the stack yet.
        if (s.gp >= 4 or (s.gp + n > 4 and s.stack != 0)) {
            s.gp = 4;
            return s.onStack(t, if (wide) 8 else 4, 4);
        }
        if (!t.aggregate and t.size == 8) {
            s.gp += 2;
            return .one(.parts, 8, Loc.gp(s.gp - 2));
        }
        var p: Pass = .{ .kind = .parts };
        var off: u32 = 0;
        while (off < t.size and s.gp < 4) : (off += 4) {
            p.add(off, @min(4, t.size - off), Loc.gp(s.gp));
            s.gp += 1;
        }
        if (off < t.size) p.add(off, t.size - off, Loc.stack(s.take(t.size - off, 4, 4)));
        // As a load of the whole word would have it.
        for (p.parts[0..p.n]) |*x| x.image = t.aggregate;
        return p;
    }
    /// `size` bytes from single float register `k` on, 8 in each part.
    fn doubles(size: u32, k: u32) Pass {
        var p: Pass = .{ .kind = .parts };
        var off: u32 = 0;
        while (off < size) : (off += 8) p.add(off, 8, armFloat(k + off / 4, 8));
        return p;
    }
    fn retArm32(s: *State, t: Type) Pass {
        if (s.abi == .aapcs_vfp and !s.variadic and armVectors(t) != null) return doubles(t.size, 0);
        if (s.abi == .aapcs_vfp and !s.variadic) if (armFloats(t)) |size| {
            var p: Pass = .{ .kind = .parts };
            // Three or four single ones are two double registers, as far as they are whole.
            const join = size == 4 and t.size > 8 and !s.big;
            var off: u32 = 0;
            while (off < t.size) {
                const part: u32 = if (join and t.size - off >= 8) 8 else size;
                p.add(off, part, armFloat(off / 4, part));
                off += part;
            }
            return p;
        };
        if (t.size <= 4) {
            var p: Pass = .one(.parts, t.size, Loc.gp(0));
            p.parts[0].image = t.aggregate;
            return p;
        }
        if (t.size <= 8 and !t.aggregate) return .one(.parts, t.size, Loc.gp(0));
        s.gp = 1;
        return .one(.pointer, 4, Loc.gp(0));
    }

    // MIPS and ELFv2: the arguments are words in a row (`gp` counts them), and the first ones are in
    // registers.

    /// The words of `t` from number `k` on, of which `n` are in registers from `reg` on. On the stack
    /// word `k` is at `k` times its size, less `less`.
    fn row(s: *const State, t: Type, k: u32, n: u32, reg: u32, less: u32, image: bool) Pass {
        const w = s.abi.word();
        if (k >= n) return .one(.stack, t.size, Loc.stack(k * w - less));
        if (w == 4 and !t.aggregate and t.size == 8 and k + 2 <= n) return .one(.parts, 8, Loc.gp(reg + k));
        var p: Pass = .{ .kind = .parts };
        var off: u32 = 0;
        var i = k;
        while (off < t.size and i < n) : (off += w) {
            p.add(off, @min(w, t.size - off), Loc.gp(reg + i));
            i += 1;
        }
        if (off < t.size) p.add(off, t.size - off, Loc.stack(i * w - less));
        for (p.parts[0..p.n]) |*x| x.image = image;
        return p;
    }

    /// `sse`: how many of the first two arguments were floats; 2 once one was not.
    fn argO32(s: *State, t: Type) Pass {
        if (t.alignment >= 8) s.gp = std.mem.alignForward(u32, s.gp, 2);
        const k = s.gp;
        s.gp += (t.size + 3) / 4;
        s.stack = @max(16, 4 * s.gp);
        if (isFloat(t) and t.size >= 4 and t.size <= 8 and !s.variadic) {
            if (s.sse < 2) {
                s.sse += 1;
                return .one(.parts, t.size, Loc.sse(12 + 2 * (s.sse - 1)));
            }
        }
        s.sse = 2;
        return s.row(t, k, 4, 4, 0, t.aggregate);
    }
    fn argN64(s: *State, t: Type, named: bool) Pass {
        if (t.alignment >= 16) s.gp = std.mem.alignForward(u32, s.gp, 2);
        const k = s.gp;
        if (named and t.complex and t.leaves[0].kind == .float and t.leaves[0].size <= 8) {
            // Two arguments: as a struct of two floats it would be one word of integers.
            const half = t.size / 2;
            s.gp += 2;
            s.stack = 8 * (s.gp -| 8);
            var p: Pass = .{ .kind = .parts };
            for ([2]u32{ 0, 1 }) |i| p.add(i * half, half, if (k + i < 8) Loc.sse(12 + k + i) else Loc.stack(8 * (k + i) - 64));
            // `State.inset`: floats begin their word.
            for (p.parts[0..2]) |*x| x.image = half < 8 and k + (x.off / half) >= 8;
            return p;
        }
        s.gp += (t.size + 7) / 8;
        s.stack = 8 * (s.gp -| 8);
        if (named and isFloat(t) and t.size >= 4 and t.size <= 8 and k < 8) return .one(.parts, t.size, Loc.sse(12 + k));
        var p = s.row(t, k, 8, 4, 64, t.aggregate);
        if (!named or p.kind != .parts) return p;
        // A double that is a field, and the halves of a `long double`, go to the float register
        // with the word's number.
        const quad = isFloat(t) and t.size == 16;
        for (p.parts[0..p.n]) |*x| {
            const loc: Loc = @bitCast(x.loc);
            if (loc.kind != .gp) continue;
            const float = quad or for (t.leaves) |l| {
                if (l.off == x.off and l.kind == .float and l.size == 8 and !l.deep) break true;
            } else false;
            if (float) x.loc = Loc.sse(loc.n + 8);
        }
        return p;
    }
    fn retMips(s: *State, t: Type) Pass {
        const w = s.abi.word();
        const wide = s.abi == .n64;
        const float = t.leaves.len != 0 and t.leaves[0].kind == .float;
        var p: Pass = .{ .kind = .parts };
        if (!t.aggregate and float and t.size >= 4 and t.size <= 8) return .one(.parts, t.size, Loc.sse(0));
        if (float and t.complex and t.size <= 16) {
            p.add(0, t.size / 2, Loc.sse(0));
            p.add(t.size / 2, t.size / 2, Loc.sse(2));
            return p;
        }
        if (t.size > 2 * w or (!wide and t.aggregate and !t.complex)) {
            s.gp = 1;
            s.sse = 2;
            return .one(.pointer, w, Loc.gp(4));
        }
        if (!wide or !float) return s.row(t, 0, 2, 2, 0, t.aggregate);
        if (t.leaves[0].size == 16 and t.leaves.len == 1 and !t.leaves[0].deep) {
            p.add(0, 8, Loc.sse(0));
            p.add(8, 8, Loc.sse(2));
            return p;
        }
        // One or two fields, floats both.
        if (t.leaves.len <= 2) for (t.leaves) |l| {
            if (l.kind != .float or l.deep or l.size < 4 or l.size > 8) break;
            p.add(l.off, l.size, Loc.sse(2 * p.n));
        } else return p;
        return s.row(t, 0, 2, 2, 0, t.aggregate);
    }

    // PowerPC.

    fn argPpc32(s: *State, t: Type) Pass {
        if (isPair(t)) {
            if (s.sse + 2 <= 8) {
                s.sse += 2;
                var p: Pass = .{ .kind = .parts };
                p.add(0, 8, Loc.sse(s.sse - 1));
                p.add(8, 8, Loc.sse(s.sse));
                return p;
            }
            // What does not fit leaves no register to those behind it.
            s.sse = 8;
            return s.onStack(t, 8, 8);
        }
        if (t.aggregate or t.size > 8) {
            if (s.gp < 8) {
                s.gp += 1;
                return .one(.pointer, 4, Loc.gp(2 + s.gp));
            }
            return .one(.pointer, 4, Loc.stack(s.take(4, 4, 4)));
        }
        if (isFloat(t) and t.size >= 4) {
            if (s.sse < 8) {
                s.sse += 1;
                return .one(.parts, t.size, Loc.sse(s.sse));
            }
        } else if (t.size > 4) {
            // r3, r5, r7 or r9; what does not fit leaves no register to those behind it.
            s.gp = std.mem.alignForward(u32, s.gp, 2);
            if (s.gp < 8) {
                s.gp += 2;
                return .one(.parts, 8, Loc.gp(1 + s.gp));
            }
        } else if (s.gp < 8) {
            s.gp += 1;
            return .one(.parts, t.size, Loc.gp(2 + s.gp));
        }
        const n: u32 = if (t.size > 4) 8 else 4;
        return s.onStack(t, n, n);
    }
    fn argPpc64(s: *State, t: Type, named: bool) Pass {
        // A complex number is two arguments there.
        if (s.abi == .elfv1 and t.complex) {
            const n = t.size / 2;
            const one: Type = .{ .size = n, .alignment = n, .leaves = t.leaves[0 .. t.leaves.len / 2] };
            var p = s.argPpc64(one, named);
            const q = s.argPpc64(one, named);
            p.kind = .parts;
            for (q.slice()) |x| {
                p.parts[p.n] = x;
                p.parts[p.n].off += n;
                p.n += 1;
            }
            return p;
        }
        if (evenPpc(s.abi, t)) s.gp = std.mem.alignForward(u32, s.gp, 2);
        const k = s.gp;
        s.gp += words(t);
        if (s.gp > 8) s.stack = 8 * s.gp;
        // The last word of a large one is as in memory; a small one is the lower end of its word.
        const image = t.aggregate and t.size > 8;
        const is_words = s.abi == .elfv1 and t.aggregate and !t.single;
        if (named and !is_words and s.vr < 12) if (vectorsOf(t)) |n| {
            const have = @min(n, 12 - s.vr);
            var p: Pass = .{ .kind = .parts };
            // Those before it have used up all words in registers.
            if (have < n) p.add(16 * have, t.size - 16 * have, Loc.stack(8 * (k + 2 * have)));
            for (0..have) |i| {
                p.add(@intCast(16 * i), 16, Loc.sse(first_vr + 2 + s.vr));
                s.vr += 1;
            }
            return p;
        };
        if (named and !is_words and s.sse < 13) if (floatsOf(t)) |size| {
            // Each float has its register besides, as far as they last.
            const n = t.size / size;
            const have = @min(n, 13 - s.sse);
            var p: Pass = .{ .kind = .parts };
            if (have < n) {
                var i = have * size / 8;
                // Two small ones share a word, of which one may be in a float register.
                while (8 * i < t.size and k + i < 8) : (i += 1) p.add(8 * i, @min(8, t.size - 8 * i), Loc.gp(3 + k + i));
                if (8 * i < t.size) p.add(8 * i, t.size - 8 * i, Loc.stack(8 * (k + i)));
                for (p.parts[0..p.n]) |*x| x.image = image;
            }
            for (0..have) |i| {
                s.sse += 1;
                p.add(@intCast(i * size), size, Loc.sse(s.sse));
            }
            return p;
        };
        return s.row(t, k, 8, 3, 0, image);
    }
    fn retPpc(s: *State, t: Type) Pass {
        if (s.abi == .ppc32) {
            if (isPair(t)) {
                var p: Pass = .{ .kind = .parts };
                p.add(0, 8, Loc.sse(1));
                p.add(8, 8, Loc.sse(2));
                return p;
            }
            if (t.aggregate or t.size > 8) {
                s.gp = 1;
                return .one(.pointer, 4, Loc.gp(3));
            }
            return .one(.parts, t.size, if (isFloat(t) and t.size >= 4) Loc.sse(1) else Loc.gp(3));
        }
        if (s.abi == .elfv1 and t.aggregate and !t.complex) {
            s.gp = 1;
            return .one(.pointer, 8, Loc.gp(3));
        }
        if (floatsOf(t)) |size| {
            var p: Pass = .{ .kind = .parts };
            var off: u32 = 0;
            while (off < t.size) : (off += size) p.add(off, size, Loc.sse(p.n + 1));
            return p;
        }
        if (vectorsOf(t)) |n| {
            var p: Pass = .{ .kind = .parts };
            for (0..n) |i| p.add(@intCast(16 * i), 16, Loc.sse(first_vr + 2 + @as(u32, @intCast(i))));
            return p;
        }
        if (t.size > 16) {
            s.gp = 1;
            return .one(.pointer, 8, Loc.gp(3));
        }
        if (s.abi == .elfv1 and t.complex) {
            var p: Pass = .{ .kind = .parts };
            p.add(0, t.size / 2, Loc.gp(3));
            p.add(t.size / 2, t.size / 2, Loc.gp(4));
            return p;
        }
        return s.row(t, 0, 2, 3, 0, t.aggregate and t.size > 8);
    }

    // z/Architecture: r2 to r6, and f0, f2, f4 and f6.

    fn argS390(s: *State, t: Type) Pass {
        const direct = t.size <= 8 and std.math.isPowerOfTwo(t.size) and !t.complex and t.leaves[0].kind != .vector;
        if (direct and (isFloat(t) or t.single)) {
            if (s.sse < 4) {
                s.sse += 1;
                return .one(.parts, t.size, Loc.sse(2 * (s.sse - 1)));
            }
        } else if (s.gp < 5) {
            s.gp += 1;
            const loc = Loc.gp(1 + s.gp);
            return if (direct) .one(.parts, t.size, loc) else .one(.pointer, 8, loc);
        }
        const loc = Loc.stack(s.take(8, 8, 8));
        return if (direct) .one(.parts, t.size, loc) else .one(.pointer, 8, loc);
    }

    // SPARC V9: the arguments are words in a row, of which the first 6 are in general registers, and
    // the floats among the first 16 in the float register with their number.

    fn sparcPlace(n: u32) u32 {
        return if (n < 6) Loc.gp(8 + n) else Loc.stack(8 * (n - 6));
    }
    fn argSparc(s: *State, t: Type, named: bool) Pass {
        const large = t.size > 16;
        if (!large and t.alignment >= 16) s.gp = std.mem.alignForward(u32, s.gp, 2);
        const k = s.gp;
        s.gp += if (large) 1 else words(t);
        s.stack = 8 * (s.gp -| 6);
        if (large) return .one(.pointer, 8, sparcPlace(k));
        return sparcWords(t, k, named);
    }
    /// Structures, and what is larger than two words, by their address.
    fn argSparc32(s: *State, t: Type) Pass {
        const k = s.gp;
        const large = t.aggregate or t.size > 8;
        s.gp += if (large or t.size <= 4) 1 else 2;
        s.stack = 4 * (s.gp -| 6);
        const S = struct {
            fn place(n: u32) u32 {
                return if (n < 6) Loc.gp(8 + n) else Loc.stack(4 * (n - 6));
            }
        };
        if (large) return .one(.pointer, 4, S.place(k));
        // In two registers it is one number.
        if (t.size <= 4 or k < 5) return .one(.parts, t.size, S.place(k));
        var p: Pass = .{ .kind = .parts };
        p.add(0, 4, S.place(k));
        p.add(4, 4, S.place(k + 1));
        return p;
    }
    /// The words of `t`, of which there are no more than 4, from number `k` on.
    fn sparcWords(t: Type, k: u32, named: bool) Pass {
        var p: Pass = .{ .kind = .parts };
        for (0..words(t)) |i| {
            const off: u32 = @intCast(8 * i);
            const n = k + @as(u32, @intCast(i));
            const size = @min(8, t.size - off);
            const floating = named and n < 16;
            if (!t.aggregate) {
                p.add(off, size, if (floating and t.leaves[0].kind == .float) Loc.sse(n) else sparcPlace(n));
                continue;
            }
            // Which bytes of the word are floats: 1 the first half, 2 the second one, and what else
            // there is.
            var halves: u32 = 0;
            var other = false;
            for (t.leaves) |l| {
                if (l.off >= off + 8 or l.off + l.size <= off) continue;
                if (l.kind == .float and l.size == 4 and l.off % 4 == 0) {
                    halves |= if (l.off == off) 1 else 2;
                } else if (l.kind == .float and l.size >= 8 and l.off % 8 == 0) {
                    halves |= 3;
                } else other = true;
            }
            if (!floating or t.unaligned) halves = 0;
            if (halves == 0 or other) {
                p.add(off, size, sparcPlace(n));
                p.parts[p.n - 1].image = true;
            }
            switch (halves) {
                1 => p.add(off, 4, Loc.sse(16 + n)),
                2 => p.add(off + 4, 4, Loc.sse(n)),
                3 => p.add(off, 8, Loc.sse(n)),
                else => {},
            }
        }
        return p;
    }

    // x86 of 32 bits.

    fn argX86(s: *State, t: Type) Pass {
        const x = s.abi.x86().?;
        var wide = false;
        // A structure is not aligned because of what is in it: so Clang has it, unlike GCC.
        if (!t.aggregate or x.system == .msvc) for (t.leaves) |l| {
            if (l.size == 16 and (l.kind == .vector or l.kind == .float)) wide = true;
        };
        if (s.regparm != 0 and t.size != 0 and !t.complex and !(t.leaves.len != 0 and t.leaves[0].size == t.size and t.leaves[0].kind != .int) and (t.aggregate or t.leaves[0].kind == .int)) {
            const n = (t.size + 3) / 4;
            if (n > s.regparm) {
                // What does not fit leaves nothing for those behind it.
                s.regparm = 0;
            } else {
                var p: Pass = .{ .kind = .parts };
                for (0..n) |i| p.add(@intCast(4 * i), @min(4, t.size - 4 * @as(u32, @intCast(i))), s.word32());
                return p;
            }
        }
        if (!s.variadic) {
            if (!t.aggregate and t.leaves[0].kind == .vector and t.size == 16 and s.sse < 3 and !s.soft) {
                s.sse += 1;
                return .one(.parts, 16, Loc.sse(s.sse - 1));
            }
            const n: u32 = switch (x.how) {
                .cdecl, .stdcall => 0,
                .fastcall => 2,
                .thiscall => 1,
            };
            if (s.gp < n and !t.aggregate and t.size <= 4 and t.leaves[0].kind == .int) {
                s.gp += 1;
                // ecx, then edx.
                return .one(.parts, t.size, Loc.gp(s.gp));
            }
        }
        return s.onStack(t, if (wide) 16 else 4, 4);
    }
    /// `regparm`: eax, then edx, then ecx.
    fn word32(s: *State) u32 {
        s.regparm -= 1;
        s.gp += 1;
        return Loc.gp(([_]u32{ 0, 2, 1 })[s.gp - 1]);
    }
    fn retX86(s: *State, t: Type) Pass {
        const x = s.abi.x86().?;
        const kind = if (t.leaves.len == 0) Leaf.Kind.int else t.leaves[0].kind;
        if (kind == .x87 and !t.aggregate) return .{ .kind = .x87, .n = 1 };
        if (!t.aggregate) switch (kind) {
            .float => {
                if (t.size == 2) return .one(.parts, 2, Loc.sse(0));
                if (t.size <= 8) return .one(.parts, t.size, st0);
            },
            .vector => if (t.size == 16) return .one(.parts, 16, Loc.sse(0)),
            .int => if (t.size <= 8) return .one(.parts, t.size, Loc.gp(0)),
            .x87 => {},
        } else if (x.system != .sysv or t.complex) {
            // Vectors in structs stay in memory there.
            const in_memory = x.system == .bsd and for (t.leaves) |l| {
                if (l.kind == .vector) break true;
            } else false;
            if (x.system != .msvc and t.leaves.len == 1 and kind == .float and t.leaves[0].size == t.size and (t.size == 4 or t.size == 8))
                return .one(.parts, t.size, st0);
            if (!in_memory) switch (t.size) {
                1, 2, 4, 8 => return .one(.parts, t.size, Loc.gp(0)),
                else => {},
            };
        }
        // With MinGW the first of all arguments of `thiscall` goes in the register, and that is this one.
        if ((x.how == .fastcall or (x.how == .thiscall and x.system == .mingw)) and !s.variadic) {
            s.gp = 1;
            return .one(.pointer, 4, Loc.gp(1));
        }
        if (s.regparm != 0) return .one(.pointer, 4, s.word32());
        s.hidden = true;
        s.stack = 4;
        return .one(.pointer, 4, Loc.stack(0));
    }

    fn take(s: *State, size: u32, alignment: u32, round: u32) u32 {
        const at = std.mem.alignForward(u32, s.stack, alignment);
        s.stack = std.mem.alignForward(u32, at + size, round);
        return at;
    }
    fn onStack(s: *State, t: Type, alignment: u32, round: u32) Pass {
        return .one(.stack, t.size, Loc.stack(s.take(t.size, alignment, round)));
    }
};

/// `t` where every byte is that of an integer.
fn integers(abi: Abi, t0: Type, leaf: *[1]Leaf) Type {
    var t = t0;
    t.single = false;
    if (t.vector == .split and abi != .sysv) {
        leaf[0] = .{ .off = 0, .size = t.leaves[0].size, .kind = .int };
    } else {
        // Neither the third number of three nor one alone has a place of its own then.
        if (t.vector != .indirect) t.vector = .none;
        if (!t.aggregate) t.unaligned = false;
        leaf[0] = .{ .off = 0, .size = t.size, .kind = .int };
    }
    t.leaves = leaf;
    return t;
}

fn isFloat(t: Type) bool {
    return !t.aggregate and t.leaves.len != 0 and t.leaves[0].kind == .float;
}
/// Two floats of 64 bits that are one number: a long double of PowerPC.
fn isPair(t: Type) bool {
    return !t.aggregate and t.size == 16 and t.leaves.len == 2 and t.leaves[0].kind == .float and t.leaves[1].kind == .float;
}
/// PowerPC of 64 bits: one to eight vectors of 16 bytes and nothing else: how many.
fn vectorsOf(t: Type) ?u32 {
    if (t.leaves.len == 0 or t.leaves[0].kind != .vector or t.leaves[0].size != 16) return null;
    return if (same(t, 8) == null) null else t.size / 16;
}
/// ELFv2: one to eight floats of 32 or 64 bits and nothing else.
fn floatsOf(t: Type) ?u32 {
    const size = same(t, 8) orelse return null;
    return if (t.leaves[0].kind == .float and (size == 4 or size == 8)) size else null;
}

/// One to four floats of 32 or 64 bits and nothing else, or one of 16: that size.
fn armFloats(t: Type) ?u32 {
    const size = hfa(t) orelse return null;
    if (t.leaves[0].kind != .float) return null;
    return switch (size) {
        2 => if (t.size == 2 and !t.aggregate) 2 else null,
        4, 8 => size,
        else => null,
    };
}
/// One to four vectors of 8 or of 16 bytes and nothing else: that size.
fn armVectors(t: Type) ?u32 {
    const size = hfa(t) orelse return null;
    return if (t.leaves[0].kind == .vector and size >= 8) size else null;
}
/// The float register of ARM that begins with s`k`, as the optimizer names it.
fn armFloat(k: u32, size: u32) u32 {
    return if (size == 8) Loc.sse(k / 2) else Loc.sse(32 + k);
}

fn words(t: Type) u32 {
    return (t.size + 7) / 8;
}

/// `long double`, alone or complex or as all there is in a struct (for results).
fn isX87(t: Type) bool {
    if (t.leaves.len == 0 or t.leaves[0].kind != .x87) return false;
    if (t.complex) return true;
    if (t.size > 16) return false;
    for (t.leaves) |l| if (l.kind != .x87) return false;
    return true;
}

const Class = enum { int, sse, sse16, up };

/// The classes of the eightbytes, or false for memory.
fn classify(t: Type, class: *[2]Class) bool {
    if (t.size > 16 or t.unaligned) return false;
    var seen: [2]bool = .{ false, false };
    class.* = .{ .sse, .sse };
    for (t.leaves) |l| {
        if (l.size == 0) continue;
        switch (l.kind) {
            .x87 => return false,
            .int => {
                var k = l.off / 8;
                while (k <= (l.off + l.size - 1) / 8) : (k += 1) {
                    class[k] = .int;
                    seen[k] = true;
                }
            },
            .float, .vector => {
                if (l.size == 16) {
                    if (!seen[0] or class[0] != .int) class[0] = .sse16;
                    if (!seen[1]) class[1] = .up;
                    seen = .{ true, true };
                } else {
                    seen[l.off / 8] = true;
                    if (class[l.off / 8] == .up) class[l.off / 8] = .sse;
                }
            },
        }
    }
    // A union of a 16-byte vector and integers: each half by itself.
    if (class[0] == .sse16 and class[1] != .up) class[0] = .sse;
    if (class[1] == .up and class[0] != .sse16) class[1] = .sse;
    return true;
}

fn eightbytes(t: Type, class: *const [2]Class, gps: []const u8, g: *u32, x: *u32) Pass {
    var p: Pass = .{ .kind = .parts };
    for (class[0..words(t)], 0..) |c, k| {
        const off: u32 = @intCast(8 * k);
        switch (c) {
            .int => {
                p.add(off, @min(8, t.size - off), Loc.gp(gps[g.*]));
                g.* += 1;
            },
            .sse, .sse16 => {
                p.add(off, if (c == .sse16) 16 else @min(8, t.size - off), Loc.sse(x.*));
                x.* += 1;
            },
            .up => {},
        }
    }
    return p;
}

/// One vector of 32 bytes and nothing else.
fn isWide(t: Type) bool {
    if (t.size != 32 or t.unaligned or t.leaves.len == 0) return false;
    for (t.leaves) |l| if (l.kind != .vector or l.size != 32 or l.off != 0) return false;
    return true;
}

/// Windows x64 passes 1, 2, 4 and 8 bytes as they are.
fn winDirect(t: Type) bool {
    if (!t.aggregate and t.leaves[0].kind == .x87) return false;
    return switch (t.size) {
        1, 2, 4, 8 => true,
        // An odd _BitInt is as wide as its register.
        else => false,
    };
}

/// One to four floats (or vectors) of one size and nothing else: that size.
fn hfa(t: Type) ?u32 {
    return same(t, 4);
}
fn same(t: Type, most: u32) ?u32 {
    if (t.leaves.len == 0) return null;
    const size = t.leaves[0].size;
    const kind = t.leaves[0].kind;
    if (size == 0 or size > 16 or t.size > most * size or t.size % size != 0) return null;
    // Smaller ones are numbers.
    if (kind == .vector and size < 8) return null;
    // Every place must be taken: padding is not part of such a type.
    var taken: u32 = 0;
    for (t.leaves) |l| {
        if (l.kind != kind or l.kind == .int or l.kind == .x87 or l.size != size or l.off % size != 0) return null;
        taken |= @as(u32, 1) << @intCast(l.off / size);
    }
    if (taken != (@as(u32, 1) << @intCast(t.size / size)) - 1) return null;
    return size;
}

const testing = std.testing;
fn int(size: u32) Type {
    return .{ .size = size, .alignment = size, .leaves = switch (size) {
        1 => &.{.{ .off = 0, .size = 1, .kind = .int }},
        4 => &.{.{ .off = 0, .size = 4, .kind = .int }},
        8 => &.{.{ .off = 0, .size = 8, .kind = .int }},
        else => &.{.{ .off = 0, .size = 16, .kind = .int }},
    } };
}
const f64_: Type = .{ .size = 8, .alignment = 8, .leaves = &.{.{ .off = 0, .size = 8, .kind = .float }} };
const f80_: Type = .{ .size = 16, .alignment = 16, .leaves = &.{.{ .off = 0, .size = 10, .kind = .x87 }} };
/// struct { double a; int b; }
const mixed: Type = .{ .size = 16, .alignment = 8, .aggregate = true, .leaves = &.{
    .{ .off = 0, .size = 8, .kind = .float },
    .{ .off = 8, .size = 4, .kind = .int },
} };
/// struct { float x, y, z; }
const three: Type = .{ .size = 12, .alignment = 4, .aggregate = true, .leaves = &.{
    .{ .off = 0, .size = 4, .kind = .float },
    .{ .off = 4, .size = 4, .kind = .float },
    .{ .off = 8, .size = 4, .kind = .float },
} };
const big: Type = .{ .size = 24, .alignment = 8, .aggregate = true, .leaves = &.{
    .{ .off = 0, .size = 8, .kind = .int },
    .{ .off = 8, .size = 8, .kind = .int },
    .{ .off = 16, .size = 8, .kind = .int },
} };

test "System V" {
    var s: State = .init(.sysv, false);
    const r = s.ret(big);
    try testing.expectEqual(Pass.Kind.pointer, r.kind);
    const a = s.arg(mixed, true);
    try testing.expectEqual(@as(u8, 2), a.n);
    try testing.expectEqual(Loc.sse(0), a.parts[0].loc);
    try testing.expectEqual(Loc.gp(6), a.parts[1].loc);
    try testing.expectEqual(@as(u32, 8), a.parts[1].size);
    const b = s.arg(f80_, true);
    try testing.expectEqual(Pass.Kind.stack, b.kind);
    const c = s.arg(big, true);
    try testing.expectEqual(Loc.stack(16), c.parts[0].loc);
    const d = s.arg(three, true);
    try testing.expectEqual(Loc.sse(1), d.parts[0].loc);
    try testing.expectEqual(@as(u32, 4), d.parts[1].size);
    for (0..3) |_| _ = s.arg(int(8), true);
    // One register is left: a pair goes to the stack whole, and the next one still gets it.
    try testing.expectEqual(Pass.Kind.stack, s.arg(int(16), true).kind);
    try testing.expectEqual(Loc.gp(9), s.arg(int(4), true).parts[0].loc);
    var q: State = .init(.sysv, false);
    try testing.expectEqual(Pass.Kind.x87, q.ret(f80_).kind);
}

test "floats in general registers" {
    const long: Type = .{ .size = 16, .alignment = 16, .leaves = &.{.{ .off = 0, .size = 16, .kind = .float }} };
    const four: Type = .{ .size = 16, .alignment = 16, .leaves = &.{.{ .off = 0, .size = 16, .kind = .vector }} };
    const Case = struct { abi: Abi, first: [6]u32, back: u32 };
    // A double, a struct of a double and an int, a number of 128 bits: where their words are.
    for ([_]Case{
        .{ .abi = .sysv, .first = .{ Loc.gp(7), Loc.gp(6), Loc.gp(2), Loc.gp(1), Loc.gp(8), ir.none }, .back = Loc.gp(0) },
        .{ .abi = .aapcs64, .first = .{ Loc.gp(0), Loc.gp(1), Loc.gp(2), Loc.gp(4), Loc.gp(5), ir.none }, .back = Loc.gp(0) },
        .{ .abi = .win64, .first = .{ Loc.gp(1), Loc.gp(2), Loc.gp(8), ir.none, ir.none, ir.none }, .back = Loc.gp(0) },
    }) |x| {
        var s: State = .init(x.abi, false);
        s.soft = true;
        try testing.expectEqual(x.back, s.ret(f64_).parts[0].loc);
        var n: usize = 0;
        for ([_]Type{ f64_, mixed, long }) |t| for (s.arg(t, true).slice()) |part| {
            try testing.expectEqual(x.first[n], part.loc);
            n += 1;
        };
        try testing.expectEqual(ir.none, x.first[n]);
        try testing.expectEqual(0, s.sse);
        for ([_]Type{ long, four }) |t| {
            var q: State = .init(x.abi, false);
            q.soft = true;
            const p = q.ret(t);
            if (x.abi == .win64) {
                try testing.expectEqual(Pass.Kind.pointer, p.kind);
                continue;
            }
            try testing.expectEqual(2, p.n);
            for (p.slice()) |part| try testing.expectEqual(.gp, @as(Loc, @bitCast(part.loc)).kind);
        }
    }
    // MIPS: a double from an even register on, the result in $2 and $3; two of them in $2 to $5.
    var o: State = .init(.o32, false);
    o.soft = true;
    try testing.expectEqual(Loc.gp(2), o.ret(f64_).parts[0].loc);
    try testing.expectEqual(Loc.gp(4), o.arg(int(4), true).parts[0].loc);
    try testing.expectEqual(Loc.gp(6), o.arg(f64_, true).parts[0].loc);
    try testing.expectEqual(Loc.stack(16), o.arg(f64_, true).parts[0].loc);
    const two: Type = .{ .size = 16, .alignment = 8, .complex = true, .leaves = &.{ .{ .off = 0, .size = 8, .kind = .float }, .{ .off = 8, .size = 8, .kind = .float } } };
    try testing.expectEqual(4, o.ret(two).n);
    try testing.expectEqual(Loc.gp(5), o.ret(two).parts[3].loc);
    var w: State = .init(.n64, false);
    w.soft = true;
    try testing.expectEqual(Loc.gp(4), w.ret(long).parts[1].loc);
    try testing.expectEqual(Loc.gp(4), w.arg(f64_, true).parts[0].loc);
    try testing.expectEqual(Loc.gp(6), w.arg(long, true).parts[0].loc);
    // PowerPC: r3 and r4 or r5 and r6, as a number of 64 bits. SPARC: %o0 on, also in the middle.
    var p32: State = .init(.ppc32, false);
    p32.soft = true;
    try testing.expectEqual(Loc.gp(3), p32.ret(f64_).parts[0].loc);
    try testing.expectEqual(Loc.gp(3), p32.arg(int(4), true).parts[0].loc);
    try testing.expectEqual(Loc.gp(5), p32.arg(f64_, true).parts[0].loc);
    try testing.expectEqual(0, p32.sse);
    var p64: State = .init(.elfv2, false);
    p64.soft = true;
    try testing.expectEqual(Loc.gp(3), p64.ret(f64_).parts[0].loc);
    try testing.expectEqual(Loc.gp(4), p64.ret(two).parts[1].loc);
    try testing.expectEqual(Loc.gp(3), p64.arg(f64_, true).parts[0].loc);
    var v8: State = .init(.sparcv8, false);
    v8.soft = true;
    try testing.expectEqual(Loc.gp(8), v8.ret(f64_).parts[0].loc);
    try testing.expectEqual(Loc.gp(11), v8.ret(two).parts[3].loc);
    try testing.expectEqual(Loc.gp(8), v8.arg(int(4), true).parts[0].loc);
    try testing.expectEqual(Loc.gp(9), v8.arg(f64_, true).parts[0].loc);
    var v9: State = .init(.sparcv9, false);
    v9.soft = true;
    try testing.expectEqual(Loc.gp(9), v9.ret(long).parts[1].loc);
    try testing.expectEqual(Loc.gp(8), v9.arg(f64_, true).parts[0].loc);
    var z: State = .init(.s390x, false);
    z.soft = true;
    try testing.expectEqual(Loc.gp(2), z.ret(f64_).parts[0].loc);
    try testing.expectEqual(Loc.gp(2), z.arg(f64_, true).parts[0].loc);
    try testing.expectEqual(Pass.Kind.pointer, z.ret(long).kind);
    var k68: State = .init(.m68k, false);
    k68.soft = true;
    try testing.expectEqual(Loc.gp(0), k68.ret(f64_).parts[0].loc);
    var q: State = .init(.sysv, false);
    q.soft = true;
    try testing.expectEqual(2, q.ret(f80_).n);
    try testing.expectEqual(Loc.gp(6), q.arg(f80_, true).parts[1].loc);
    // x86 of 32 bits: eax, eax and edx, or memory.
    var x: State = .init(.sysv32_cdecl, false);
    x.soft = true;
    try testing.expectEqual(Loc.gp(0), x.ret(f64_).parts[0].loc);
    try testing.expectEqual(Loc.stack(0), x.arg(f64_, true).parts[0].loc);
    try testing.expectEqual(Loc.stack(16), x.arg(four, true).parts[0].loc);
    var y: State = .init(.sysv32_cdecl, false);
    y.soft = true;
    try testing.expectEqual(Pass.Kind.pointer, y.ret(f80_).kind);
}
test "Windows x64" {
    var s: State = .init(.win64, true);
    try testing.expectEqual(Loc.gp(1), s.ret(mixed).parts[0].loc);
    const a = s.arg(f64_, true);
    try testing.expectEqual(Loc.sse(1), a.parts[0].loc);
    try testing.expectEqual(Loc.gp(2), a.also);
    try testing.expectEqual(Pass.Kind.pointer, s.arg(three, true).kind);
    _ = s.arg(int(4), true);
    try testing.expectEqual(Loc.stack(32), s.arg(int(4), true).parts[0].loc);
    try testing.expectEqual(@as(u32, 40), s.stack);
}

test "ARM64" {
    var s: State = .init(.aapcs64, false);
    try testing.expectEqual(Loc.gp(8), s.ret(big).parts[0].loc);
    _ = s.arg(int(4), true);
    try testing.expectEqual(Loc.gp(2), s.arg(int(16), true).parts[0].loc);
    const h = s.arg(three, true);
    try testing.expectEqual(@as(u8, 3), h.n);
    try testing.expectEqual(Loc.sse(2), h.parts[2].loc);
    try testing.expectEqual(Pass.Kind.pointer, s.arg(big, true).kind);
    var a: State = .init(.apple_arm64, true);
    _ = a.arg(int(8), true);
    try testing.expectEqual(Loc.stack(0), a.arg(int(4), false).parts[0].loc);
    try testing.expectEqual(Loc.stack(8), a.arg(f64_, false).parts[0].loc);
    var w: State = .init(.win_arm64, true);
    try testing.expectEqual(Loc.gp(0), w.arg(f64_, true).parts[0].loc);
    for (0..6) |_| _ = w.arg(int(8), true);
    const split = w.arg(mixed, false);
    try testing.expectEqual(Loc.gp(7), split.parts[0].loc);
    try testing.expectEqual(Loc.stack(0), split.parts[1].loc);
}

const i64_4: Type = .{ .size = 8, .alignment = 4, .leaves = &.{.{ .off = 0, .size = 8, .kind = .int }} };
const f32_: Type = .{ .size = 4, .alignment = 4, .leaves = &.{.{ .off = 0, .size = 4, .kind = .float }} };

test "ARM with the highest byte first" {
    const small: Type = .{ .size = 3, .alignment = 1, .aggregate = true, .leaves = &.{ .{ .off = 0, .size = 1, .kind = .int }, .{ .off = 1, .size = 1, .kind = .int }, .{ .off = 2, .size = 1, .kind = .int } } };
    for ([_]Abi{ .aapcs64, .aapcs, .aapcs_vfp }) |abi| {
        var s: State = .init(abi, false);
        s.big = true;
        // A struct is in a register as a load of the word has it, a number is a number.
        try testing.expect(s.ret(small).parts[0].image);
        try testing.expect(s.arg(small, true).parts[0].image);
        try testing.expect(!s.arg(int(4), true).parts[0].image);
        try testing.expectEqual(@as(u32, 0), State.inset(abi, small));
        try testing.expectEqual(abi.word() - 2, State.inset(abi, int(2)));
    }
    // Three floats come back in s0 to s2 one by one.
    var v: State = .init(.aapcs_vfp, false);
    try testing.expectEqual(@as(u8, 2), v.ret(three).n);
    v.big = true;
    try testing.expectEqual(@as(u8, 3), v.ret(three).n);
}

test "RISC-V with the highest byte first" {
    const small: Type = .{ .size = 3, .alignment = 1, .aggregate = true, .leaves = &.{ .{ .off = 0, .size = 1, .kind = .int }, .{ .off = 1, .size = 1, .kind = .int }, .{ .off = 2, .size = 1, .kind = .int } } };
    for ([_]Abi{ .lp64d, .ilp32d }) |abi| {
        var s: State = .init(abi, false);
        s.big = true;
        try testing.expect(s.ret(small).parts[0].image);
        try testing.expect(s.arg(small, true).parts[0].image);
        try testing.expect(!s.arg(int(4), true).parts[0].image);
        try testing.expectEqual(@as(u32, 0), State.inset(abi, small));
        try testing.expectEqual(abi.word() - 2, State.inset(abi, int(2)));
    }
}

test "ARM64: vectors larger than a register" {
    var s: State = .init(.aapcs64, false);
    const wide: Type = .{ .size = 32, .alignment = 16, .leaves = &.{.{ .off = 0, .size = 32, .kind = .vector }} };
    try testing.expectEqual(Pass.Kind.pointer, s.ret(wide).kind);
    try testing.expectEqual(Pass.Kind.pointer, s.arg(wide, true).kind);
    const one: Type = .{ .size = 16, .alignment = 16, .leaves = &.{.{ .off = 0, .size = 16, .kind = .vector }} };
    try testing.expectEqual(Loc.sse(0), s.arg(one, true).parts[0].loc);
}

test "RISC-V and LoongArch" {
    var s: State = .init(.lp64d, true);
    try testing.expectEqual(Loc.gp(10), s.ret(big).parts[0].loc);
    // A double and an int, each where it is at home.
    const a = s.arg(mixed, true);
    try testing.expectEqual(Loc.sse(10), a.parts[0].loc);
    try testing.expectEqual(Loc.gp(11), a.parts[1].loc);
    // Three floats are 12 bytes of integers.
    const b = s.arg(three, true);
    try testing.expectEqual(Loc.gp(12), b.parts[0].loc);
    try testing.expectEqual(@as(u32, 4), b.parts[1].size);
    try testing.expectEqual(Loc.gp(14), s.arg(f64_, false).parts[0].loc);
    // A variable argument of 16 bytes begins at an even register.
    try testing.expectEqual(Loc.gp(16), s.arg(int(16), false).parts[0].loc);
    try testing.expectEqual(Pass.Kind.stack, s.arg(int(8), false).kind);
    var l: State = .loongarch(.lp64d);
    try testing.expectEqual(Loc.sse(0), l.ret(mixed).parts[0].loc);
    try testing.expectEqual(Loc.gp(4), l.arg(int(8), true).parts[0].loc);
    var w: State = .init(.ilp32d, false);
    for (0..7) |_| _ = w.arg(int(4), true);
    // Half of it in a7, half on the stack.
    const d = w.arg(int(8), true);
    try testing.expectEqual(@as(u8, 2), d.n);
    try testing.expectEqual(Loc.gp(17), d.parts[0].loc);
    try testing.expectEqual(Loc.stack(0), d.parts[1].loc);
    // Two doubles have a register each, here too.
    const doubles: Type = .{ .size = 16, .alignment = 8, .aggregate = true, .leaves = &.{ .{ .off = 0, .size = 8, .kind = .float }, .{ .off = 8, .size = 8, .kind = .float } } };
    for ([_]Pass{ w.arg(doubles, true), w.ret(doubles) }) |p| {
        try testing.expectEqual(@as(u8, 2), p.n);
        try testing.expectEqual(Loc.sse(11), p.parts[1].loc);
    }
    try testing.expectEqual(Pass.Kind.pointer, w.arg(doubles, false).kind);
}

/// `count` elements of `element` bytes, integers.
fn row32(count: u32, element: u32, result: bool, registers: bool) Vector {
    const size = std.math.ceilPowerOfTwoAssert(u32, count * element);
    return .{ .size = size, .alignment = size, .count = count, .element = element, .float = false, .result = result, .registers = registers };
}

test "vectors where nothing has registers for them" {
    var leaf: [1]Leaf = undefined;
    // By their address: 32 chars, and what comes back as large.
    for ([_]Abi{ .lp64d, .ilp32d, .s390x, .elfv2, .sparcv9 }) |abi| {
        var s: State = .init(abi, false);
        try testing.expectEqual(Pass.Kind.pointer, s.arg(try vector(abi, row32(32, 1, false, false), &leaf), true).kind);
    }
    for ([_]Abi{ .lp64d, .ilp32d, .s390x, .elfv2, .sparcv9, .sparcv8, .ppc32, .m68k, .aapcs, .aapcs_vfp, .o32, .n64 }) |abi| {
        var s: State = .init(abi, false);
        try testing.expectEqual(Pass.Kind.pointer, s.ret(try vector(abi, row32(32, 1, true, false), &leaf)).kind);
    }
    // Words of a struct.
    var m: State = .init(.o32, false);
    const a = m.arg(try vector(.o32, row32(32, 1, false, false), &leaf), true);
    try testing.expectEqual(@as(u8, 5), a.n);
    try testing.expectEqual(@as(u32, 16), a.parts[4].size);
    const four = m.ret(try vector(.o32, row32(4, 4, true, false), &leaf));
    try testing.expectEqual(@as(u8, 4), four.n);
    try testing.expectEqual(Loc.gp(5), four.parts[3].loc);
    try testing.expectEqual(Loc.gp(2), m.ret(try vector(.o32, row32(2, 4, true, false), &leaf)).parts[0].loc);
    // Each element in a word of its own.
    var p: State = .init(.ppc32, false);
    _ = p.arg(int(4), true);
    const b = p.arg(try vector(.ppc32, row32(32, 1, false, false), &leaf), true);
    try testing.expectEqual(@as(u8, 32), b.n);
    try testing.expectEqual(Loc.gp(5), b.parts[0].loc);
    try testing.expectEqual(Loc.gp(10), b.parts[5].loc);
    try testing.expectEqual(Loc.stack(0), b.parts[6].loc);
    try testing.expectEqual(Loc.stack(100), b.parts[31].loc);
    try testing.expectEqual(@as(u32, 31), b.parts[31].off);
    const c = p.ret(try vector(.ppc32, row32(8, 1, true, false), &leaf));
    try testing.expectEqual(@as(u8, 8), c.n);
    try testing.expectEqual(Loc.gp(10), c.parts[7].loc);
    try testing.expectError(error.Unsupported, vector(.ppc32, row32(4, 4, false, true), &leaf));
    var v: State = .init(.sparcv8, false);
    var q = row32(4, 4, true, false);
    q.float = true;
    const d = v.ret(try vector(.sparcv8, q, &leaf));
    try testing.expectEqual(@as(u8, 4), d.n);
    try testing.expectEqual(Loc.sse(16), d.parts[0].loc);
    try testing.expectEqual(Loc.sse(1), d.parts[3].loc);
    var w: State = .init(.sparcv9, false);
    _ = w.arg(int(8), true);
    // The first one begins at an even word.
    try testing.expectEqual(Loc.gp(10), w.arg(try vector(.sparcv9, row32(2, 4, false, false), &leaf), true).parts[0].loc);
    var k: State = .init(.m68k, false);
    try testing.expectEqual(Loc.stack(4), k.arg(try vector(.m68k, row32(4, 1, false, false), &leaf), true).parts[1].loc);
    try testing.expectEqual(Loc.gp(1), k.ret(try vector(.m68k, row32(2, 4, true, false), &leaf)).parts[1].loc);
    try testing.expectEqual(Pass.Kind.pointer, k.ret(try vector(.m68k, row32(4, 1, true, false), &leaf)).kind);
}

fn bits(count: u32, result: bool, registers: bool) Vector {
    const size = @max(1, count / 8);
    return .{ .size = size, .alignment = size, .count = count, .element = 0, .float = false, .result = result, .registers = registers, .bits = true };
}
// What Clang makes of them was read in its assembler for test/c_abi of Sig.
test "vectors: results of x86-64" {
    var leaf: [1]Leaf = undefined;
    var s: State = .init(.sysv, false);
    const two = s.ret(try vector(.sysv, row32(8, 4, true, false), &leaf));
    try testing.expectEqual(@as(u8, 2), two.n);
    try testing.expectEqual(Loc.sse(1), two.parts[1].loc);
    try testing.expectEqual(@as(u8, 4), s.ret(try vector(.sysv, row32(8, 8, true, false), &leaf)).n);
    const three_ = s.ret(try vector(.sysv, row32(3, 8, true, false), &leaf));
    try testing.expectEqual(@as(u8, 3), three_.n);
    try testing.expectEqual(Loc.gp(1), three_.parts[2].loc);
    try testing.expectEqual(@as(u32, 0), s.gp);
    try testing.expectEqual(Pass.Kind.pointer, s.ret(try vector(.sysv, row32(6, 4, true, false), &leaf)).kind);
    try testing.expectEqual(Pass.Kind.pointer, s.ret(try vector(.sysv, row32(32, 4, true, false), &leaf)).kind);
    var a: State = .init(.sysv, false);
    a.avx = true;
    try testing.expectEqual(@as(u8, 1), a.ret(try vector(.sysv, row32(8, 4, true, true), &leaf)).n);
    const large = a.ret(try vector(.sysv, row32(8, 8, true, true), &leaf));
    try testing.expectEqual(@as(u8, 2), large.n);
    try testing.expectEqual(@as(u32, 32), large.parts[1].size);
    // One double is in memory as an argument.
    var d = row32(1, 8, false, false);
    d.float = true;
    try testing.expectEqual(Pass.Kind.stack, a.arg(try vector(.sysv, d, &leaf), true).kind);
}

test "vectors of bool" {
    var leaf: [1]Leaf = undefined;
    // x86-64: 128 bits are 128 arguments.
    var s: State = .init(.sysv, false);
    try testing.expectEqual(Pass.Kind.pointer, s.ret(try vector(.sysv, bits(128, true, false), &leaf)).kind);
    const t = try vector(.sysv, bits(128, false, false), &leaf);
    try testing.expectEqual(@as(u32, 128), t.count);
    s.begin(t);
    // rdi has the result's address.
    for (0..5) |_| try testing.expectEqual(Pass.Kind.parts, s.arg(t.one(), true).kind);
    for (0..123) |i| try testing.expectEqual(Loc.stack(@intCast(8 * i)), s.arg(t.one(), true).parts[0].loc);
    // ARM64: a d register with lanes of 1, 2 or 4 bytes comes back.
    var a: State = .init(.aapcs64, false);
    const four = try vector(.aapcs64, bits(4, true, true), &leaf);
    try testing.expectEqual(@as(u32, 2), four.lane);
    try testing.expectEqual(Loc.sse(0), a.ret(four).parts[0].loc);
    try testing.expectEqual(@as(u32, 8), a.ret(four).parts[0].size);
    try testing.expectEqual(Loc.gp(8), a.ret(try vector(.aapcs64, bits(32, true, true), &leaf)).parts[0].loc);
    try testing.expectEqual(Loc.gp(0), a.arg(try vector(.aapcs64, bits(32, false, true), &leaf), true).parts[0].loc);
    try testing.expectEqual(@as(u32, 64), (try vector(.aapcs64, bits(64, false, true), &leaf)).count);
    try testing.expectEqual(Pass.Kind.pointer, a.arg(try vector(.aapcs64, bits(256, false, true), &leaf), true).kind);
    // ARM without NEON.
    var h: State = .init(.aapcs_vfp, false);
    try testing.expectEqual(@as(u8, 4), h.ret(try vector(.aapcs_vfp, bits(4, true, false), &leaf)).n);
    try testing.expectEqual(Pass.Kind.pointer, h.ret(try vector(.aapcs_vfp, bits(8, true, false), &leaf)).kind);
    // PowerPC: r3 to r10.
    var p: State = .init(.ppc32, false);
    try testing.expectEqual(@as(u8, 8), p.ret(try vector(.ppc32, bits(8, true, false), &leaf)).n);
    try testing.expectEqual(Pass.Kind.pointer, p.ret(try vector(.ppc32, bits(16, true, false), &leaf)).kind);
    // Only the size counts.
    var r: State = .init(.lp64d, false);
    try testing.expectEqual(@as(u8, 2), r.arg(try vector(.lp64d, bits(128, false, false), &leaf), true).n);
    try testing.expectEqual(Pass.Kind.pointer, r.arg(try vector(.lp64d, bits(256, false, false), &leaf), true).kind);
    // x86.
    var x: State = .init(.sysv32_cdecl, false);
    const two = try vector(.sysv32_cdecl, bits(2, false, false), &leaf);
    try testing.expectEqual(@as(u32, 8), two.lane);
    try testing.expectEqual(Loc.sse(0), x.arg(two, true).parts[0].loc);
    try testing.expectEqual(Pass.Kind.stack, x.arg(try vector(.sysv32_cdecl, bits(64, false, false), &leaf), true).kind);
    try testing.expectEqual(@as(u8, 32), x.arg(try vector(.sysv32_cdecl, bits(32, false, false), &leaf), true).n);
    try testing.expectError(error.Unsupported, vector(.sparcv9, bits(8, false, false), &leaf));
}

test "vectors: z/Architecture" {
    var leaf: [1]Leaf = undefined;
    var s: State = .init(.s390x, false);
    try testing.expectEqual(Loc.sse(first_vr + 24), s.ret(try vector(.s390x, row32(4, 4, true, true), &leaf)).parts[0].loc);
    const short = try vector(.s390x, row32(2, 2, false, true), &leaf);
    try testing.expectEqual(@as(u32, 2), short.lane);
    for ([_]u32{ 24, 26, 28, 30, 25, 27, 29, 31 }) |n| try testing.expectEqual(Loc.sse(first_vr + n), s.arg(short, true).parts[0].loc);
    // A word of the stack, then two.
    const on = s.arg(short, true);
    try testing.expectEqual(@as(u32, 8), on.parts[0].size);
    try testing.expectEqual(Loc.stack(0), on.parts[0].loc);
    const q = s.arg(try vector(.s390x, row32(2, 8, false, true), &leaf), true);
    try testing.expectEqual(Loc.stack(8), q.parts[0].loc);
    try testing.expectEqual(@as(u32, 24), s.stack);
    // Three elements of a few bytes are three numbers.
    const three_ = s.arg(try vector(.s390x, row32(3, 1, false, true), &leaf), true);
    try testing.expectEqual(@as(u8, 3), three_.n);
    try testing.expectEqual(Loc.gp(2), three_.parts[0].loc);
    try testing.expectEqual(Pass.Kind.pointer, s.arg(try vector(.s390x, row32(8, 4, false, true), &leaf), true).kind);
    try testing.expectEqual(@as(u8, 3), s.ret(try vector(.s390x, row32(3, 2, true, true), &leaf)).n);
    try testing.expectEqual(Pass.Kind.pointer, s.ret(try vector(.s390x, row32(6, 1, true, true), &leaf)).kind);
    try testing.expectEqual(@as(u32, 1), (try vector(.s390x, bits(16, false, true), &leaf)).lane);
}

test "vectors: ARM of 32 bits and x86" {
    var leaf: [1]Leaf = undefined;
    // With NEON: d and q registers, and a q one is not divided.
    var s: State = .init(.aapcs_vfp, false);
    try testing.expectEqual(Loc.sse(0), s.arg(try vector(.aapcs_vfp, row32(8, 1, false, true), &leaf), true).parts[0].loc);
    const a = s.arg(try vector(.aapcs_vfp, row32(32, 1, false, true), &leaf), true);
    try testing.expectEqual(@as(u8, 4), a.n);
    try testing.expectEqual(Loc.sse(2), a.parts[0].loc);
    try testing.expectEqual(Loc.sse(5), a.parts[3].loc);
    const b = s.arg(try vector(.aapcs_vfp, row32(32, 1, false, true), &leaf), true);
    try testing.expectEqual(Loc.sse(7), b.parts[1].loc);
    try testing.expectEqual(Loc.stack(0), b.parts[2].loc);
    try testing.expectEqual(@as(u32, 16), b.parts[2].size);
    // A structure of three q ones, then one that has no room, and nobody comes behind it.
    const three_q = [3]Leaf{ .{ .off = 0, .size = 16, .kind = .vector }, .{ .off = 16, .size = 16, .kind = .vector }, .{ .off = 32, .size = 16, .kind = .vector } };
    const all: Type = .{ .size = 48, .alignment = 8, .aggregate = true, .leaves = &three_q };
    var g: State = .init(.aapcs_vfp, false);
    try testing.expectEqual(Loc.sse(32), g.arg(f32_, true).parts[0].loc);
    const h = g.arg(all, true);
    try testing.expectEqual(@as(u8, 6), h.n);
    try testing.expectEqual(Loc.sse(2), h.parts[0].loc);
    try testing.expectEqual(Loc.sse(7), h.parts[5].loc);
    try testing.expectEqual(Loc.stack(0), g.arg(all, true).parts[0].loc);
    try testing.expectEqual(Loc.stack(48), g.arg(f64_, true).parts[0].loc);
    const back = g.ret(all);
    try testing.expectEqual(@as(u8, 6), back.n);
    try testing.expectEqual(Loc.sse(5), back.parts[5].loc);
    // Without: words.
    var q: State = .init(.aapcs_vfp, false);
    _ = q.arg(int(4), true);
    const c = q.arg(try vector(.aapcs_vfp, row32(32, 1, false, false), &leaf), true);
    try testing.expectEqual(@as(u8, 32), c.n);
    try testing.expectEqual(Loc.gp(2), c.parts[0].loc);
    try testing.expectEqual(Loc.stack(0), c.parts[2].loc);
    try testing.expectEqual(Pass.Kind.pointer, q.ret(try vector(.aapcs_vfp, row32(16, 1, true, false), &leaf)).kind);
    try testing.expectEqual(@as(u8, 4), q.ret(try vector(.aapcs_vfp, row32(4, 4, true, false), &leaf)).n);
    // x86: three registers for arguments, 16 bytes in each.
    var x: State = .init(.sysv32_cdecl, false);
    try testing.expectEqual(@as(u8, 2), x.ret(try vector(.sysv32_cdecl, row32(32, 1, true, false), &leaf)).n);
    try testing.expectEqual(Pass.Kind.stack, x.arg(try vector(.sysv32_cdecl, row32(8, 1, false, false), &leaf), true).kind);
    _ = x.arg(try vector(.sysv32_cdecl, row32(32, 1, false, false), &leaf), true);
    const d = x.arg(try vector(.sysv32_cdecl, row32(32, 1, false, false), &leaf), true);
    try testing.expectEqual(Loc.sse(2), d.parts[0].loc);
    try testing.expectEqual(Loc.stack(16), d.parts[1].loc);
    // Three chars: al, dl and cl, and three words of the stack.
    var y: State = .init(.sysv32_cdecl, false);
    const bytes = y.ret(try vector(.sysv32_cdecl, row32(3, 1, true, false), &leaf));
    try testing.expectEqual(@as(u8, 3), bytes.n);
    try testing.expectEqual(Loc.gp(1), bytes.parts[2].loc);
    try testing.expectEqual(Loc.stack(8), y.arg(try vector(.sysv32_cdecl, row32(3, 1, false, false), &leaf), true).parts[2].loc);
    try testing.expectEqual(@as(u8, 4), y.ret(try vector(.sysv32_cdecl, row32(64, 1, true, false), &leaf)).n);
    try testing.expectEqual(Pass.Kind.pointer, y.ret(try vector(.sysv32_cdecl, row32(6, 4, true, false), &leaf)).kind);
    try testing.expectError(error.Unsupported, vector(.sysv32_cdecl, row32(32, 1, false, true), &leaf));
    var w: State = .init(.msvc32_cdecl, false);
    for (0..3) |_| _ = w.arg(try vector(.msvc32_cdecl, row32(4, 4, false, false), &leaf), true);
    try testing.expectEqual(Pass.Kind.pointer, w.arg(try vector(.msvc32_cdecl, row32(4, 4, false, false), &leaf), true).kind);
}

test "ARM of 32 bits" {
    var s: State = .init(.aapcs, false);
    _ = s.arg(int(4), true);
    try testing.expectEqual(Loc.gp(2), s.arg(int(8), true).parts[0].loc);
    try testing.expectEqual(Loc.stack(0), s.arg(int(4), true).parts[0].loc);
    var q: State = .init(.aapcs, false);
    try testing.expectEqual(Pass.Kind.pointer, q.ret(three).kind);
    const a = q.arg(big, true);
    // r1 is skipped for its alignment; r2 and r3, then the stack.
    try testing.expectEqual(@as(u8, 3), a.n);
    try testing.expectEqual(Loc.gp(2), a.parts[0].loc);
    try testing.expectEqual(@as(u32, 16), a.parts[2].size);
    var h: State = .init(.aapcs_vfp, false);
    const r = h.ret(three);
    try testing.expectEqual(Loc.sse(0), r.parts[0].loc);
    try testing.expectEqual(Loc.sse(34), r.parts[1].loc);
    try testing.expectEqual(Loc.sse(32), h.arg(f32_, true).parts[0].loc);
    try testing.expectEqual(Loc.sse(1), h.arg(f64_, true).parts[0].loc);
    // The hole before the double is filled.
    try testing.expectEqual(Loc.sse(33), h.arg(f32_, true).parts[0].loc);
}

test "x86 of 32 bits" {
    var s: State = .init(.sysv32_cdecl, false);
    try testing.expectEqual(Loc.stack(0), s.ret(mixed).parts[0].loc);
    try testing.expectEqual(Loc.stack(4), s.arg(int(4), true).parts[0].loc);
    try testing.expectEqual(Loc.stack(8), s.arg(i64_4, true).parts[0].loc);
    try testing.expectEqual(@as(u32, 16), s.stack);
    try testing.expectEqual(@as(u32, 4), s.pops());
    var f: State = .init(.mingw32_fastcall, false);
    try testing.expectEqual(st0, f.ret(f64_).parts[0].loc);
    try testing.expectEqual(Loc.gp(1), f.arg(int(4), true).parts[0].loc);
    try testing.expectEqual(Loc.gp(2), f.arg(int(1), true).parts[0].loc);
    try testing.expectEqual(Loc.stack(0), f.arg(int(4), true).parts[0].loc);
    try testing.expectEqual(@as(u32, 4), f.pops());
    try testing.expectEqual(Abi.msvc32_stdcall, Abi.msvc32_cdecl.with(.stdcall));
    // What comes back in memory: with MinGW its address is the first argument of `thiscall`.
    var m: State = .init(.mingw32_thiscall, false);
    const large: Type = .{ .size = 20, .alignment = 4, .aggregate = true, .leaves = &.{.{ .off = 0, .size = 4, .kind = .int }} };
    try testing.expectEqual(Loc.gp(1), m.ret(large).parts[0].loc);
    try testing.expectEqual(Loc.stack(0), m.arg(int(4), true).parts[0].loc);

    // Structs of 8 bytes, of one float and of 12 bytes on FreeBSD; the callee takes the address away.
    var b: State = .init(.bsd32_cdecl, false);
    const eight: Type = .{ .size = 8, .alignment = 4, .aggregate = true, .leaves = &.{ .{ .off = 0, .size = 4, .kind = .int }, .{ .off = 4, .size = 4, .kind = .float } } };
    const single: Type = .{ .size = 4, .alignment = 4, .aggregate = true, .leaves = &.{.{ .off = 0, .size = 4, .kind = .float }} };
    const twelve: Type = .{ .size = 12, .alignment = 4, .aggregate = true, .leaves = &.{ .{ .off = 0, .size = 8, .kind = .int }, .{ .off = 8, .size = 4, .kind = .int } } };
    try testing.expectEqual(Loc.gp(0), b.ret(eight).parts[0].loc);
    try testing.expectEqual(Pass.Kind.parts, b.ret(eight).kind);
    try testing.expectEqual(st0, b.ret(single).parts[0].loc);
    try testing.expectEqual(@as(u32, 0), b.pops());
    try testing.expectEqual(Pass.Kind.pointer, b.ret(twelve).kind);
    try testing.expectEqual(@as(u32, 4), b.pops());
    var linux: State = .init(.sysv32_cdecl, false);
    try testing.expectEqual(Pass.Kind.pointer, linux.ret(eight).kind);
    try testing.expectEqual(Abi.bsd32_fastcall, Abi.bsd32_cdecl.with(.fastcall));

    // regparm(3): one word, then two, and nothing for the next.
    var g: State = .init(.sysv32_cdecl, false);
    g.regparm = 3;
    const word: Type = .{ .size = 4, .alignment = 4, .leaves = &.{.{ .off = 0, .size = 4, .kind = .int }} };
    const pair: Type = .{ .size = 8, .alignment = 4, .leaves = &.{.{ .off = 0, .size = 8, .kind = .int }} };
    try testing.expectEqual(Loc.gp(0), g.arg(word, true).parts[0].loc);
    const two = g.arg(pair, true);
    try testing.expectEqual(2, two.n);
    try testing.expectEqual(Loc.gp(2), two.parts[0].loc);
    try testing.expectEqual(Loc.gp(1), two.parts[1].loc);
    try testing.expectEqual(Pass.Kind.stack, g.arg(word, true).kind);
}

/// struct { float x, y; }
const two_floats: Type = .{ .size = 8, .alignment = 4, .aggregate = true, .leaves = &.{
    .{ .off = 0, .size = 4, .kind = .float },
    .{ .off = 4, .size = 4, .kind = .float },
} };

test "MIPS" {
    // int f(double, float, double, int): the third goes to the stack behind the registers' room.
    var s: State = .init(.o32, false);
    try testing.expectEqual(Loc.gp(2), s.ret(int(4)).parts[0].loc);
    try testing.expectEqual(Loc.sse(12), s.arg(f64_, true).parts[0].loc);
    try testing.expectEqual(Loc.sse(14), s.arg(f32_, true).parts[0].loc);
    const a = s.arg(f64_, true);
    try testing.expectEqual(Pass.Kind.stack, a.kind);
    try testing.expectEqual(Loc.stack(16), a.parts[0].loc);
    try testing.expectEqual(Loc.stack(24), s.arg(int(4), true).parts[0].loc);
    try testing.expectEqual(@as(u32, 28), s.stack);
    // An integer first: every float behind it is one too. A struct is divided.
    var q: State = .init(.o32, false);
    try testing.expectEqual(Pass.Kind.pointer, q.ret(two_floats).kind);
    const b = q.arg(f64_, true);
    try testing.expectEqual(Loc.gp(6), b.parts[0].loc);
    try testing.expectEqual(@as(u32, 8), b.parts[0].size);
    var o: State = .init(.o32, false);
    _ = o.arg(int(4), true);
    const c = o.arg(big, true);
    try testing.expectEqual(@as(u8, 3), c.n);
    try testing.expectEqual(Loc.gp(6), c.parts[0].loc);
    try testing.expectEqual(Loc.stack(16), c.parts[2].loc);
    try testing.expectEqual(@as(u32, 16), c.parts[2].size);
    try testing.expect(c.parts[2].image);

    var n: State = .init(.n64, true);
    const r = n.ret(two_floats);
    try testing.expectEqual(Loc.sse(0), r.parts[0].loc);
    try testing.expectEqual(Loc.sse(2), r.parts[1].loc);
    const d = n.arg(mixed, true);
    try testing.expectEqual(Loc.sse(12), d.parts[0].loc);
    try testing.expectEqual(Loc.gp(5), d.parts[1].loc);
    try testing.expectEqual(Loc.sse(14), n.arg(f32_, true).parts[0].loc);
    try testing.expectEqual(Loc.gp(7), n.arg(f64_, false).parts[0].loc);
    _ = n.arg(int(8), false);
    // Sixteen bytes begin at an even word.
    try testing.expectEqual(Loc.gp(10), n.arg(int(16), false).parts[0].loc);
    try testing.expectEqual(Loc.stack(0), n.arg(int(4), false).parts[0].loc);
    try testing.expectEqual(@as(u32, 8), n.stack);
    try testing.expectEqual(@as(u32, 4), State.inset(.n64, int(4)));
    try testing.expectEqual(@as(u32, 0), State.inset(.n64, f32_));
}

test "PowerPC" {
    var s: State = .init(.ppc32, false);
    try testing.expectEqual(Loc.gp(3), s.ret(mixed).parts[0].loc);
    // r4 stays empty.
    try testing.expectEqual(Loc.gp(5), s.arg(int(8), true).parts[0].loc);
    try testing.expectEqual(Loc.sse(1), s.arg(f64_, true).parts[0].loc);
    try testing.expectEqual(Pass.Kind.pointer, s.arg(three, true).kind);
    _ = s.arg(int(4), true);
    _ = s.arg(int(4), true);
    try testing.expectEqual(Loc.stack(0), s.arg(int(8), true).parts[0].loc);
    try testing.expectEqual(Loc.stack(8), s.arg(int(4), true).parts[0].loc);

    var e: State = .init(.elfv2, false);
    const r = e.ret(three);
    try testing.expectEqual(@as(u8, 3), r.n);
    try testing.expectEqual(Loc.sse(3), r.parts[2].loc);
    try testing.expectEqual(Loc.sse(1), e.arg(f64_, true).parts[0].loc);
    // The float took the first word too.
    try testing.expectEqual(Loc.gp(4), e.arg(int(4), true).parts[0].loc);
    const m = e.arg(mixed, true);
    try testing.expectEqual(Loc.gp(5), m.parts[0].loc);
    try testing.expect(m.parts[1].image);
    _ = e.arg(big, true);
    try testing.expectEqual(@as(u32, 0), e.stack);
    const rest = e.arg(big, true);
    try testing.expectEqual(@as(u8, 2), rest.n);
    try testing.expectEqual(Loc.gp(10), rest.parts[0].loc);
    try testing.expectEqual(Loc.stack(64), rest.parts[1].loc);
    try testing.expectEqual(@as(u32, 80), e.stack);
    // Of twelve floats and three, the last two have no register of their own.
    var f: State = .init(.elfv2, false);
    for (0..12) |_| _ = f.arg(f32_, true);
    const p = f.arg(three, true);
    try testing.expectEqual(Pass.Kind.parts, p.kind);
    try testing.expectEqual(Loc.stack(96), p.parts[0].loc);
    try testing.expectEqual(Loc.sse(13), p.parts[1].loc);
}

test "PowerPC: numbers of 128 bits and vectors" {
    const pair: Type = .{ .size = 16, .alignment = 16, .leaves = &.{ .{ .off = 0, .size = 8, .kind = .float }, .{ .off = 8, .size = 8, .kind = .float } } };
    const quad: Type = .{ .size = 16, .alignment = 16, .leaves = &.{.{ .off = 0, .size = 16, .kind = .vector }} };
    var s: State = .init(.ppc32, false);
    try testing.expectEqual(Loc.sse(2), s.ret(pair).parts[1].loc);
    try testing.expectEqual(Pass.Kind.pointer, s.ret(quad).kind);
    s = .init(.ppc32, false);
    for (0..3) |_| _ = s.arg(pair, true);
    _ = s.arg(f64_, true);
    // One register is left: none is used any more.
    try testing.expectEqual(Pass.Kind.stack, s.arg(pair, true).kind);
    try testing.expectEqual(@as(u32, 16), s.stack);
    try testing.expectEqual(Pass.Kind.stack, s.arg(f64_, true).kind);

    var e: State = .init(.elfv2, false);
    try testing.expectEqual(Loc.sse(first_vr + 2), e.ret(quad).parts[0].loc);
    _ = e.arg(int(4), true);
    // It begins at any word, a vector and a number of 128 bits only at every second one.
    const a = e.arg(pair, true);
    try testing.expectEqual(Loc.sse(2), a.parts[1].loc);
    try testing.expectEqual(@as(u32, 3), e.gp);
    try testing.expectEqual(Loc.sse(first_vr + 2), e.arg(quad, true).parts[0].loc);
    try testing.expectEqual(@as(u32, 6), e.gp);
    try testing.expectEqual(Loc.gp(9), e.arg(quad, false).parts[0].loc);
    for (0..11) |_| _ = e.arg(quad, true);
    const last = e.arg(quad, true);
    try testing.expectEqual(Pass.Kind.stack, last.kind);
    try testing.expectEqual(Loc.stack(8 * 30), last.parts[0].loc);
}

test "PowerPC: ELFv1" {
    var s: State = .init(.elfv1, false);
    try testing.expectEqual(@as(u32, 64), s.stack);
    try testing.expectEqual(Pass.Kind.pointer, s.ret(three).kind);
    // Three floats are words, one of which has two.
    const a = s.arg(three, true);
    try testing.expectEqual(Loc.gp(4), a.parts[0].loc);
    try testing.expect(a.parts[1].image);
    try testing.expectEqual(Loc.sse(1), s.arg(f64_, true).parts[0].loc);
    var one = f64_;
    one.aggregate = true;
    one.single = true;
    try testing.expectEqual(Loc.sse(2), s.arg(one, true).parts[0].loc);
    // Two arguments: r8 and r9.
    const z: Type = .{ .size = 8, .alignment = 4, .aggregate = true, .complex = true, .leaves = &.{ .{ .off = 0, .size = 4, .kind = .float }, .{ .off = 4, .size = 4, .kind = .float } } };
    const c = s.arg(z, false);
    try testing.expectEqual(@as(u8, 2), c.n);
    try testing.expectEqual(Loc.gp(9), c.parts[1].loc);
    try testing.expectEqual(@as(u32, 4), c.parts[1].off);
    try testing.expectEqual(Loc.sse(3), s.arg(z, true).parts[0].loc);
    try testing.expectEqual(@as(u32, 72), s.stack);
    try testing.expectEqual(Pass.Kind.pointer, s.ret(one).kind);
    try testing.expectEqual(Loc.sse(2), s.ret(z).parts[1].loc);
}

test "z/Architecture" {
    var s: State = .init(.s390x, false);
    // The address of the result is the first argument.
    try testing.expectEqual(Loc.gp(2), s.ret(mixed).parts[0].loc);
    try testing.expectEqual(Loc.gp(3), s.arg(int(4), true).parts[0].loc);
    try testing.expectEqual(Loc.sse(0), s.arg(f64_, true).parts[0].loc);
    try testing.expectEqual(Loc.sse(2), s.arg(f32_, true).parts[0].loc);
    // A struct of 8 bytes as they are, one of 12 by its address, and so a pair.
    const a = s.arg(two_floats, true);
    try testing.expectEqual(Pass.Kind.parts, a.kind);
    try testing.expectEqual(Loc.gp(4), a.parts[0].loc);
    const b = s.arg(three, true);
    try testing.expectEqual(Pass.Kind.pointer, b.kind);
    try testing.expectEqual(Loc.gp(5), b.parts[0].loc);
    try testing.expectEqual(Loc.gp(6), s.arg(int(16), true).parts[0].loc);
    const c = s.arg(int(1), true);
    try testing.expectEqual(Pass.Kind.parts, c.kind);
    try testing.expectEqual(Loc.stack(0), c.parts[0].loc);
    var one = f64_;
    one.aggregate = true;
    one.single = true;
    try testing.expectEqual(Loc.sse(4), s.arg(one, true).parts[0].loc);
    _ = s.arg(f64_, true);
    try testing.expectEqual(Loc.stack(8), s.arg(f64_, true).parts[0].loc);
    try testing.expectEqual(@as(u32, 16), s.stack);
    var r: State = .init(.s390x, false);
    try testing.expectEqual(Loc.sse(0), r.ret(f32_).parts[0].loc);
    try testing.expectEqual(Pass.Kind.pointer, r.ret(one).kind);
}

test "SPARC V9" {
    // void f(int, double, float, struct { double; int; }, struct { float x, y, z; }, long)
    var s: State = .init(.sparcv9, true);
    try testing.expectEqual(Loc.gp(8), s.arg(int(4), true).parts[0].loc);
    try testing.expectEqual(Loc.sse(1), s.arg(f64_, true).parts[0].loc);
    try testing.expectEqual(Loc.sse(2), s.arg(f32_, true).parts[0].loc);
    const a = s.arg(mixed, true);
    try testing.expectEqual(@as(u8, 2), a.n);
    try testing.expectEqual(Loc.sse(3), a.parts[0].loc);
    try testing.expectEqual(Loc.gp(12), a.parts[1].loc);
    try testing.expect(a.parts[1].image);
    const b = s.arg(three, true);
    try testing.expectEqual(Loc.sse(5), b.parts[0].loc);
    try testing.expectEqual(@as(u32, 8), b.parts[0].size);
    // The third one is alone in the first half of its word.
    try testing.expectEqual(Loc.sse(16 + 6), b.parts[1].loc);
    try testing.expectEqual(Loc.stack(8), s.arg(int(8), true).parts[0].loc);
    // Without a name a double is a word like others.
    try testing.expectEqual(Loc.stack(16), s.arg(f64_, false).parts[0].loc);
    // 16 bytes begin at an even word, more than that go by their address.
    try testing.expectEqual(Loc.stack(32), s.arg(int(16), false).parts[0].loc);
    try testing.expectEqual(Pass.Kind.pointer, s.arg(big, true).kind);
    try testing.expectEqual(@as(u32, 56), s.stack);
    var r: State = .init(.sparcv9, false);
    try testing.expectEqual(Loc.sse(16), r.ret(f32_).parts[0].loc);
    try testing.expectEqual(Loc.sse(0), r.ret(f64_).parts[0].loc);
    const c = r.ret(big);
    try testing.expectEqual(@as(u8, 3), c.n);
    try testing.expectEqual(Loc.gp(10), c.parts[2].loc);
    // struct { int a; float b; }: the word, and its float once more.
    const d = r.ret(.{ .size = 8, .alignment = 4, .aggregate = true, .leaves = &.{
        .{ .off = 0, .size = 4, .kind = .int },
        .{ .off = 4, .size = 4, .kind = .float },
    } });
    try testing.expectEqual(@as(u8, 2), d.n);
    try testing.expectEqual(Loc.gp(8), d.parts[0].loc);
    try testing.expectEqual(Loc.sse(0), d.parts[1].loc);
    try testing.expectEqual(@as(u32, 4), d.parts[1].off);
}

test "SPARC of 32 bits" {
    // struct { double a; int b; } f(int, double, long long, char, double, mixed, char)
    var s: State = .init(.sparcv8, false);
    const r = s.ret(mixed);
    try testing.expectEqual(Pass.Kind.pointer, r.kind);
    try testing.expectEqual(Loc.stack(@import("sparc64.sig").hidden), r.parts[0].loc);
    try testing.expectEqual(@as(u32, 16), s.pops());
    try testing.expectEqual(Loc.gp(8), s.arg(int(4), true).parts[0].loc);
    const a = s.arg(f64_, true);
    try testing.expectEqual(@as(u8, 1), a.n);
    try testing.expectEqual(Loc.gp(9), a.parts[0].loc);
    try testing.expectEqual(Loc.gp(11), s.arg(int(8), true).parts[0].loc);
    // Half of it is in the last register.
    const b = s.arg(f64_, true);
    try testing.expectEqual(@as(u8, 2), b.n);
    try testing.expectEqual(Loc.gp(13), b.parts[0].loc);
    try testing.expectEqual(Loc.stack(0), b.parts[1].loc);
    try testing.expectEqual(@as(u32, 4), b.parts[1].off);
    const c = s.arg(mixed, true);
    try testing.expectEqual(Pass.Kind.pointer, c.kind);
    try testing.expectEqual(Loc.stack(4), c.parts[0].loc);
    try testing.expectEqual(Loc.stack(8), s.arg(int(1), true).parts[0].loc);
    try testing.expectEqual(@as(u32, 3), State.inset(.sparcv8, int(1)));
    try testing.expectEqual(@as(u32, 12), s.stack);
    var q: State = .init(.sparcv8, false);
    try testing.expectEqual(Loc.gp(8), q.ret(int(8)).parts[0].loc);
    try testing.expectEqual(Loc.sse(16), q.ret(f32_).parts[0].loc);
    try testing.expectEqual(Loc.sse(0), q.ret(f64_).parts[0].loc);
    try testing.expectEqual(@as(u32, 0), q.pops());
    // double _Complex
    const z: Type = .{ .size = 16, .alignment = 8, .aggregate = true, .complex = true, .leaves = &.{
        .{ .off = 0, .size = 8, .kind = .float },
        .{ .off = 8, .size = 8, .kind = .float },
    } };
    const d = q.ret(z);
    try testing.expectEqual(@as(u8, 2), d.n);
    try testing.expectEqual(Loc.sse(1), d.parts[1].loc);
    try testing.expectEqual(Pass.Kind.pointer, q.arg(z, true).kind);
}

test "68000 family" {
    // struct { double a; int b; } f(char, double, struct { char a, b, c; }, ...)
    var s: State = .init(.m68k, true);
    const r = s.ret(mixed);
    try testing.expectEqual(Pass.Kind.pointer, r.kind);
    try testing.expectEqual(Loc.gp(9), r.parts[0].loc);
    const a = s.arg(int(1), true);
    try testing.expectEqual(Pass.Kind.stack, a.kind);
    try testing.expectEqual(Loc.stack(0), a.parts[0].loc);
    try testing.expectEqual(@as(u32, 3), State.inset(.m68k, int(1)));
    try testing.expectEqual(Loc.stack(4), s.arg(f64_, true).parts[0].loc);
    const bytes: Type = .{ .size = 3, .alignment = 1, .aggregate = true, .leaves = &.{.{ .off = 0, .size = 1, .kind = .int }} };
    try testing.expectEqual(Loc.stack(12), s.arg(bytes, true).parts[0].loc);
    try testing.expectEqual(@as(u32, 1), State.inset(.m68k, bytes));
    try testing.expectEqual(@as(u32, 16), s.stack);
    var q: State = .init(.m68k, false);
    try testing.expectEqual(Loc.sse(0), q.ret(f64_).parts[0].loc);
    try testing.expectEqual(Loc.gp(0), q.ret(int(8)).parts[0].loc);
    try testing.expectEqual(Pass.Kind.pointer, q.ret(bytes).kind);
    // long double f(long double, int)
    const long: Type = .{ .size = 12, .alignment = 4, .leaves = &.{.{ .off = 0, .size = 10, .kind = .x87 }} };
    try testing.expectEqual(Pass.Kind.x87, q.ret(long).kind);
    try testing.expectEqual(Loc.stack(0), q.arg(long, true).parts[0].loc);
    try testing.expectEqual(Loc.stack(12), q.arg(int(4), true).parts[0].loc);
}

test "WebAssembly" {
    // struct { double x, y; } f(int, double, struct { float x; }, __int128, struct { char a, b; })
    var s: State = .init(.wasm32, false);
    const two: Type = .{ .size = 16, .alignment = 8, .aggregate = true, .leaves = &.{ .{ .off = 0, .size = 8, .kind = .float }, .{ .off = 8, .size = 8, .kind = .float } } };
    try testing.expectEqual(Pass.Kind.pointer, s.ret(two).kind);
    try testing.expectEqual(Loc.gp(1), s.arg(int(4), true).parts[0].loc);
    try testing.expectEqual(Loc.sse(2), s.arg(.{ .size = 8, .alignment = 8, .leaves = &.{.{ .off = 0, .size = 8, .kind = .float }} }, true).parts[0].loc);
    const one: Type = .{ .size = 4, .alignment = 4, .aggregate = true, .single = true, .leaves = &.{.{ .off = 0, .size = 4, .kind = .float }} };
    try testing.expectEqual(Loc.sse(3), s.arg(one, true).parts[0].loc);
    const wide = s.arg(int(16), true);
    try testing.expectEqual(@as(u8, 2), wide.n);
    try testing.expectEqual(Loc.gp(5), wide.parts[1].loc);
    const bytes: Type = .{ .size = 2, .alignment = 1, .aggregate = true, .leaves = &.{ .{ .off = 0, .size = 1, .kind = .int }, .{ .off = 1, .size = 1, .kind = .int } } };
    const p = s.arg(bytes, true);
    try testing.expectEqual(Pass.Kind.pointer, p.kind);
    try testing.expectEqual(Loc.gp(6), p.parts[0].loc);
    try testing.expectEqual(@as(u32, 7), s.gp);
    var leaf: [1]Leaf = undefined;
    var v: Vector = .{ .size = 16, .alignment = 16, .count = 4, .element = 4, .float = false, .result = false, .registers = true };
    const simd = s.arg(try vector(.wasm32, v, &leaf), true);
    try testing.expectEqual(@as(u8, 1), simd.n);
    try testing.expectEqual(Loc.sse(7), simd.parts[0].loc);
    try testing.expectEqual(@as(u32, 16), simd.parts[0].size);
    v.registers = false;
    try testing.expectError(error.Unsupported, vector(.wasm32, v, &leaf));
    var q: State = .init(.wasm64, false);
    try testing.expectEqual(Loc.sse(0), q.ret(one).parts[0].loc);
    try testing.expectEqual(Pass.Kind.pointer, q.ret(int(16)).kind);
}

test "AVR" {
    // long long f(char, long, struct { char a, b, c; }, long long, char)
    var s: State = .init(.avr, false);
    try testing.expectEqual(Loc.gp(18), s.ret(int(8)).parts[0].loc);
    try testing.expectEqual(Loc.gp(24), s.arg(int(1), true).parts[0].loc);
    try testing.expectEqual(Loc.gp(20), s.arg(int(4), true).parts[0].loc);
    const bytes: Type = .{ .size = 3, .alignment = 1, .aggregate = true, .leaves = &.{.{ .off = 0, .size = 1, .kind = .int }} };
    const a = s.arg(bytes, true);
    try testing.expectEqual(@as(u8, 1), a.n);
    try testing.expectEqual(@as(u32, 3), a.parts[0].size);
    try testing.expectEqual(Loc.gp(16), a.parts[0].loc);
    try testing.expectEqual(Loc.gp(8), s.arg(int(8), true).parts[0].loc);
    // No register is left, and a byte takes one on the stack.
    try testing.expectEqual(Loc.stack(0), s.arg(int(1), true).parts[0].loc);
    try testing.expectEqual(Loc.stack(1), s.arg(int(2), true).parts[0].loc);
    try testing.expectEqual(@as(u32, 3), s.stack);
    // What does not fit ends the registers, also for those behind it.
    var q: State = .init(.avr, false);
    const r = q.ret(int(16));
    try testing.expectEqual(Pass.Kind.pointer, r.kind);
    try testing.expectEqual(Loc.gp(24), r.parts[0].loc);
    _ = q.arg(int(8), true);
    try testing.expectEqual(Pass.Kind.stack, q.arg(int(16), true).kind);
    try testing.expectEqual(Loc.stack(16), q.arg(int(1), true).parts[0].loc);
    // Five bytes: four of them and one.
    var o: State = .init(.avr, false);
    const five: Type = .{ .size = 5, .alignment = 1, .aggregate = true, .leaves = &.{.{ .off = 0, .size = 1, .kind = .int }} };
    const b = o.arg(five, true);
    try testing.expectEqual(@as(u8, 2), b.n);
    try testing.expectEqual(Loc.gp(24), b.parts[1].loc);
    var v: State = .init(.avr, true);
    try testing.expectEqual(Loc.stack(0), v.arg(int(2), true).parts[0].loc);
}

test "BPF" {
    // struct { long a; int b; } f(int, struct { long a; int b; }, struct { long a[3]; }, __int128, char)
    const pair: Type = .{ .size = 16, .alignment = 8, .aggregate = true, .leaves = &.{ .{ .off = 0, .size = 8, .kind = .int }, .{ .off = 8, .size = 4, .kind = .int } } };
    const large: Type = .{ .size = 24, .alignment = 8, .aggregate = true, .leaves = pair.leaves };
    var s: State = .init(.bpf, false);
    const r = s.ret(pair);
    try testing.expectEqual(Pass.Kind.pointer, r.kind);
    try testing.expectEqual(Loc.gp(1), r.parts[0].loc);
    try testing.expectEqual(Loc.gp(2), s.arg(int(4), true).parts[0].loc);
    const a = s.arg(pair, true);
    try testing.expectEqual(@as(u8, 2), a.n);
    try testing.expectEqual(Loc.gp(3), a.parts[0].loc);
    try testing.expectEqual(Loc.gp(4), a.parts[1].loc);
    const b = s.arg(large, true);
    try testing.expectEqual(Pass.Kind.pointer, b.kind);
    try testing.expectEqual(Loc.gp(5), b.parts[0].loc);
    const c = s.arg(int(16), true);
    try testing.expectEqual(Loc.stack(0), c.parts[0].loc);
    try testing.expectEqual(Loc.stack(8), c.parts[1].loc);
    try testing.expectEqual(Loc.stack(16), s.arg(int(1), true).parts[0].loc);
    try testing.expectEqual(@as(u32, 24), s.stack);
    // Half in a register.
    var q: State = .init(.bpf, false);
    try testing.expectEqual(@as(u8, 2), q.ret(int(16)).n);
    q.gp = 4;
    const d = q.arg(int(16), true);
    try testing.expectEqual(Loc.gp(5), d.parts[0].loc);
    try testing.expectEqual(Loc.stack(0), d.parts[1].loc);
}

test "vectors of 32 bytes have registers with AVX" {
    const leaf = [_]Leaf{.{ .off = 0, .size = 32, .kind = .vector }};
    const t: Type = .{ .size = 32, .alignment = 32, .leaves = &leaf };
    var s: State = .init(.sysv, false);
    try std.testing.expectEqual(Pass.Kind.stack, s.arg(t, true).kind);
    s = .init(.sysv, false);
    s.avx = true;
    try std.testing.expectEqual(Loc.sse(0), s.arg(t, true).parts[0].loc);
    try std.testing.expectEqual(@as(u32, 32), s.arg(t, true).parts[0].size);
    // Behind `...` they are in memory.
    try std.testing.expectEqual(Pass.Kind.stack, s.arg(t, false).kind);
    try std.testing.expectEqual(Loc.sse(0), s.ret(t).parts[0].loc);
    s = .init(.win64, false);
    s.avx = true;
    try std.testing.expectEqual(Pass.Kind.pointer, s.arg(t, true).kind);
    try std.testing.expectEqual(Loc.sse(0), s.ret(t).parts[0].loc);
}

test "vectors on Windows, x86-64" {
    const t = std.testing;
    const of = struct {
        fn f(count: u32, element: u32, float: bool, result: bool, avx: bool, leaf: *[1]Leaf) !Type {
            const size = std.math.ceilPowerOfTwoAssert(u32, count * element);
            return vector(.win64, .{ .size = size, .alignment = size, .count = count, .element = element, .float = float, .result = result, .registers = avx }, leaf);
        }
    }.f;
    var leaf: [1]Leaf = undefined;
    // Up to a register: an address, and xmm0 for a result, however small it is.
    for ([_][2]u32{ .{ 2, 1 }, .{ 8, 1 }, .{ 2, 4 }, .{ 12, 1 }, .{ 4, 4 } }) |x| {
        var s: State = .init(.win64, false);
        const p = s.arg(try of(x[0], x[1], false, false, false, &leaf), true);
        try t.expectEqual(Pass.Kind.pointer, p.kind);
        try t.expectEqual(Loc.gp(1), p.parts[0].loc);
        const r = s.ret(try of(x[0], x[1], false, true, false, &leaf));
        try t.expectEqual(Pass.Kind.parts, r.kind);
        try t.expectEqual(Loc.sse(0), r.parts[0].loc);
    }
    // One is the number itself.
    var s: State = .init(.win64, false);
    try t.expectEqual(Loc.sse(0), s.arg(try of(1, 4, true, false, false, &leaf), true).parts[0].loc);
    // Three of a few bytes, or of too many: one by one.
    const odd = try of(3, 1, false, false, false, &leaf);
    try t.expectEqual(3, odd.count);
    const p = s.arg(odd, true);
    try t.expectEqual(3, p.n);
    try t.expectEqual(Loc.gp(2), p.parts[0].loc);
    try t.expectEqual(Loc.gp(9), p.parts[2].loc);
    try t.expectEqual(Loc.gp(1), s.ret(try of(3, 1, false, true, false, &leaf)).parts[2].loc);
    try t.expectEqual(State.third_double, s.ret(try of(3, 8, true, true, false, &leaf)).parts[2].loc);
    try t.expectEqual(Pass.Kind.pointer, s.ret(try of(5, 1, false, true, false, &leaf)).kind);
    // Larger ones in parts, four registers of them at most when they come back.
    try t.expectEqual(4, (try of(16, 4, false, false, false, &leaf)).count);
    try t.expectEqual(2, (try of(16, 4, false, false, true, &leaf)).count);
    try t.expectEqual(4, s.ret(try of(16, 4, false, true, false, &leaf)).n);
    try t.expectEqual(Pass.Kind.pointer, s.ret(try of(32, 4, false, true, false, &leaf)).kind);
    s.avx = true;
    try t.expectEqual(4, s.ret(try of(32, 4, false, true, true, &leaf)).n);
    // To a function of System V it is the bytes.
    var v: State = .init(.sysv, false);
    try t.expectEqual(Loc.sse(0), v.arg(try of(4, 4, false, false, false, &leaf), true).parts[0].loc);
}
