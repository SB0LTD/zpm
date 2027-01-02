//! @zpm/cxx: the code of one translation unit: which functions and variables it has, their names
//! and what they mean to the linker, and the values of static data. lower.sig makes the functions.
//!
//! It starts from what other files can see and follows the references: inline functions, instances
//! of templates and members made by the compiler are made once somebody uses them.
//!
//! The result goes to a `backend`, any value with
//!
//!     fn function(b, l: *Lower, s: *opt.ir.Scratch) Error!void   the function `l.g` in `l.f`
//!     fn object(b, m: *Module, x: *const Object) Error!void      static data
//!
//! For text for an assembler the first is the writer of the processor and the second is
//! `Module.writeObject`; fields and functions here have the names of the C front end's module
//! (cfront/Module.sig in Sig), so that one writer serves both.
//!
//! Dynamic initialization: one function for every variable, called in the order of their
//! definitions by one that the C library runs before `main`. debug.sig writes what debuggers read.
//!
//! `thread_local` variables that need code begin in every thread when it first uses one of them.
//! A program reaches them through a function that begins them first and gives back the address
//! (`_ZTW...`, `thread_wrapper`); every file that names such a variable has that function, except
//! on macOS, where only the file with the variable has it. It calls `_ZTH...` (`thread_init`),
//! which only exists where there is something to do: it begins all such variables of its file
//! (`thread_start`), or its own one if that is a member of a template or inline. Those of functions
//! begin at their declaration.

const std = @import("std");
const opt = @import("opt");
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const layout = @import("layout.sig");
const literal = @import("literal.sig");
const mangle = @import("mangle.sig");
const modules = @import("modules.sig");
const pp_modules = @import("pp_modules.sig");
const parser = @import("parser.sig");
const stmts = @import("stmt.sig");
const classes = @import("class.sig");
const template = @import("template.sig");
const constant_ = @import("constant.sig");
const check = @import("check.sig");
const vtable = @import("vtable.sig");
const tables = @import("tables.sig");
const lower = @import("lower.sig");
const vectors = @import("vectors.sig");
const twin = @import("twin.sig");
const wide = @import("wide.sig");
const static_data = @import("static_data.sig");
const number_table = @import("number_table.sig");
const gen_unwind = @import("gen_unwind.sig");
const debug_ = @import("debug.sig");
const ubsan = @import("ubsan.sig");
const records_ = @import("records.sig");
const objc_data = @import("objc_data.sig");
const cpu_ = @import("cpu.sig");
const wasm_calls = @import("wasm_calls.sig");
const inline_ = @import("inline.sig");
const lto_ = @import("lto.sig");
const ms_tables = @import("ms_tables.sig");
const ms_member = @import("ms_member.sig");
const ms_vtable = @import("ms_vtable.sig");
const ms_mangle = @import("ms_mangle.sig");
const recipes = @import("recipes.sig");
const sve = @import("sve.sig");

const none = base.none;
const Type = types.Type;
const Lower = lower.Lower;

pub const Error = error{ NoSpace, Invalid, Unsupported };

pub const Format = enum { elf, coff, macho };
pub const Arch = @import("target.sig").Target.Arch;

pub const Options = struct {
    pic: bool = false,
    pie: bool = false,
    optimize: bool = false,
    small: bool = false,
    function_sections: bool = false,
    data_sections: bool = false,
    omit_frame_pointer: bool = true,
    /// Large frames and `alloca` touch every page of the stack in turn.
    probe: bool = false,
    /// Return addresses in memory are signed (ARM64): `__builtin_return_address` takes that off.
    signed_returns: bool = false,
    unwind_tables: bool = true,
    /// Without `optimize`, variables stay where a debugger finds them.
    debug_lines: bool = false,
    /// -fsanitize=undefined
    ubsan: opt.ubsan.Options = .{},
    /// -fsanitize=thread
    tsan: bool = false,
    /// -fsanitize-coverage=
    coverage: opt.coverage.Options = .{},
    /// -ftrapv: only where a signed result does not fit.
    trap_overflow: bool = false,
    wrapv: bool = false,
    /// Functions with the names of the C library's are those; not with -fno-builtin.
    builtins: bool = true,
    /// -ftls-model=
    tls_model: ?@import("cpu.sig").Model = null,
    strict_align: bool = false,
    /// -fvisibility=hidden
    hidden: bool = false,
    /// There is a C library that calls `main`.
    hosted: bool = true,
    /// Without it only what says `always_inline` is copied to its callers.
    inlining: bool = true,
    vectorize: bool = true,
    /// `switch` may jump through a table.
    jump_tables: bool = true,
    /// A product and a sum of one expression in one step.
    contract: opt.fuse.Allowed = .none,
    /// Passes of the optimizer to leave out.
    off: opt.passes.Off = .{},
    /// -femulated-tls, and systems without another way: see `emulated_prefix`.
    emulated_tls: bool = false,
    /// -fcommon: C variables without a value may be in several files.
    common: bool = false,
    /// Only general registers are used.
    general_only: bool = false,
    /// So it is in the whole program: floats and vectors are arguments as integers.
    soft: bool = false,
    /// The processor computes with floats and has no instruction for a square root: the C library does it.
    no_fsqrt: bool = false,
    /// Registers for floats only where the program computes with floats.
    implicit_float: bool = true,
    /// RISC-V: the bytes of a register for floating point, 0 without any.
    float_registers: u32 = 0,
    /// ARM: one that keeps the registers of a function itself when an interrupt comes.
    microcontroller: bool = false,
    /// ARM: how many registers of 8 bytes for floating point: 0, 16 or 32.
    doubles: u8 = 0,
    /// MIPS: the release of its instructions, and which registers for floating point there are: none,
    /// the even ones, or all.
    mips_release: u8 = 1,
    /// MIPS: a NaN is quiet where the first bit of its fraction is set, as everywhere else. Before the
    /// standard of 2008 it was the other way around there.
    mips_nan2008: bool = false,
    mips_floats: enum { none, even, all } = .none,
};

/// The system knows no thread-local variables: `__emutls_get_address` of compiler-rt finds those of
/// a thread, and what it gets has the name of the variable behind this. It is four words: size and
/// alignment, one of the function's, and the address of the first contents, or zero.
pub const emulated_prefix = "__emutls_v.";

/// What `aux` of a symbol or of a call names.
pub const Sym = struct {
    kind: Kind,
    /// The name as the assembler wants it, or the instructions of a blob, one a line.
    text: []const u8,
    /// The name without quotes.
    link: []const u8 = "",
    pub const Kind = enum {
        /// Its address is a fixed distance away.
        direct,
        /// Its address is in the global offset table.
        indirect,
        /// Instructions to put where a call would be.
        blob,
    };
};

pub const What = enum(u8) {
    function,
    variable,
    /// Says whether the variable `decl` has been initialized.
    guard,
    /// Bound to a reference that lives as long as the program: the `n`th of variable `decl`.
    temporary,
    /// `Unit.objects[n]`: part of a constant.
    object,
    /// Initializes variable `decl`.
    initializer,
    /// Destroys the object of `decl`, or its `n`th temporary (0: itself).
    destroyer,
    /// Calls the initializers.
    start,
    /// Has `decl` called when the program ends.
    at_exit,
    /// The function a lambda without captures is as a pointer: calls `decl`.
    invoker,
    // Of thread_local variables.
    /// Gives the address of `decl`, which has begun then.
    thread_wrapper,
    /// Has `decl` begin if it has not.
    thread_init,
    /// Has all of this file begin, and says whether they have.
    thread_start,
    thread_guard,
    // Of class `decl`; tables.sig.
    vtable,
    vtt,
    /// Its vtables while its base `sub` at `at` is made.
    construction,
    /// std::type_info of type `ty`, and its name.
    type_info,
    type_name,
    /// Calls `decl` with `this` moved by `this`, and moves what it returns by `result`.
    thunk,
    // gen_coroutine.sig
    /// The body of the coroutine `decl`, and what destroys it.
    coroutine,
    coroutine_end,
    /// The frame of std::noop_coroutine(), and its two functions, which are one.
    noop_frame,
    noop,
    // Of Visual C++: ms_tables.sig. Those of class `decl` with pointer `n`, its description, and
    // what that says of base `n`.
    vftable,
    vbtable,
    locator,
    hierarchy,
    base_array,
    base_descriptor,
    // ms_eh.sig: what a handler wants of type `ty`; that type as it is thrown, and its `n`th way to be caught.
    handler,
    throw_info,
    catchables,
    catchable,
    /// ms_member.sig: calls the virtual function in place `n`, for pointers to members.
    virtual_call,
    /// `Unit.records[n]`: records.sig.
    record,
    /// Copies what the block of class `decl` captures, and destroys it: gen_block.sig.
    block_copy,
    block_destroy,
    /// The same for the `__block` variable `decl` that ARC counts.
    byref_copy,
    byref_destroy,
};

pub const Global = struct {
    /// Of the assembler, unquoted.
    link: []const u8,
    name: []const u8,
    kind: enum { function, variable },
    what: What,
    decl: u32 = none,
    variant: mangle.Variant = .plain,
    n: u32 = 0,
    /// Of variables.
    ty: Type = types.no_type,
    binding: Binding = .local,
    needed: bool = false,
    defined: bool = false,
    thread_local: bool = false,
    noreturn_: bool = false,
    used: bool = false,
    /// `binding` is `once`: every file that needs it has it, the linker keeps one.
    selectany: bool = false,
    dllexport: bool = false,
    section: ?[]const u8 = null,
    visibility: unit.Visibility = .default,
    /// Another name of this one: nothing is made for it.
    alias: ?[]const u8 = null,
    alignment: u32 = 0,
    sub: u32 = none,
    at: u64 = 0,
    /// Of `coroutine`: the size of its frame, once it is made.
    frame: u64 = 0,
    /// Of a thread_local variable: whether it takes code to begin or end it, when that is known.
    lively: ?bool = null,
    is_virtual: bool = false,
    this: mangle.Mangler.Adjust = .{},
    result: ?mangle.Mangler.Adjust = null,
    /// inline.sig: its entry in `State.fns`; whether anybody has looked at it.
    kept: u32 = none,
    seen: bool = false,
    /// Of a function whose code is under another name (sve.sig): that name, its own one and its binding,
    /// which `link` and `binding` are not while the code is made.
    body: []const u8 = "",
    entry: []const u8 = "",
    own_binding: Binding = .local,

    pub const Binding = enum { local, external, weak, once };

    pub fn isLocal(g: *const Global) bool {
        return g.binding == .local;
    }
    pub fn isDefined(g: *const Global) bool {
        return g.defined;
    }
};

pub const Reloc = struct {
    at: u64,
    link: []const u8,
    add: i64,
    /// 32 bits; with addresses of 64, counted from the start of the program (Windows).
    short: bool = false,

    fn before(_: void, a: Reloc, b: Reloc) bool {
        return a.at < b.at;
    }
};

/// Static data as it goes to the object file.
pub const Object = struct {
    /// None for constants without a name.
    g: ?*const Global,
    link: []const u8,
    size: u64,
    kind: Kind,
    alignment: u32,
    thread_local: bool = false,
    /// Empty when everything is zero.
    bytes: []const u8 = &.{},
    /// Addresses of `Module.wordSize` bytes, in the order of their places.
    relocs: []const Reloc = &.{},
    /// What is behind `bytes`, up to `size`, has this value of `width` bytes again and again; 0: it is zero.
    width: u8 = 0,
    fill: u64 = 0,
    /// The bytes stay where they are until the text is assembled.
    stays: bool = false,
    /// So many of the bytes stand in front of its name.
    front: u32 = 0,
    /// Of `init`: it is only there when this one is, which every file may have.
    with: []const u8 = "",
    /// Of `init`: when a thread begins.
    each_thread: bool = false,
    /// Of `init` and `fini`: 65535 for those without one.
    priority: u16 = 65535,

    pub const Kind = enum {
        data,
        rodata,
        /// Never changes, but has addresses.
        relro,
        bss,
        /// The address of a function to be run before `main`, and after it.
        init,
        fini,
    };
};

/// How a variable begins.
/// `tree`: a large object of C, whose initializer static_data.sig writes.
pub const Start = union(enum) { zero, object: u32, value: constant_.Value, tree, dynamic };

/// So many bytes, or more, are not written as text where `Config.blocks` is there.
const least_block = 1 << 16;

/// Keys of 64 bits to numbers.
pub const Table = struct {
    keys: []u64,
    vals: []u32,
    used: usize = 0,

    const empty: u64 = std.math.maxInt(u64);

    pub fn init(a: *base.Arena, cap: usize) base.Error!Table {
        const n = std.math.ceilPowerOfTwo(usize, @max(16, cap * 2)) catch return error.NoSpace;
        return .{ .keys = try a.fill(u64, n, empty), .vals = try a.take(u32, n) };
    }
    fn place(t: *const Table, key: u64) usize {
        const mask = t.keys.len - 1;
        var i = @as(usize, @truncate((key *% 0x9e3779b97f4a7c15) >> 20)) & mask;
        while (t.keys[i] != empty and t.keys[i] != key) i = (i + 1) & mask;
        return i;
    }
    pub fn get(t: *const Table, key: u64) ?u32 {
        const i = t.place(key);
        return if (t.keys[i] == key) t.vals[i] else null;
    }
    pub fn put(t: *Table, key: u64, v: u32) base.Error!void {
        const i = t.place(key);
        if (t.keys[i] != key) {
            if (t.used >= t.keys.len / 2) return error.NoSpace;
            t.used += 1;
            t.keys[i] = key;
        }
        t.vals[i] = v;
    }
    /// Only in the opposite order of `put`: then nobody else's way led over this place.
    pub fn remove(t: *Table, key: u64) void {
        const i = t.place(key);
        if (t.keys[i] != key) return;
        t.keys[i] = empty;
        t.used -= 1;
    }
};

pub const Caps = struct {
    globals: u32 = 200_000,
    syms: u32 = 600_000,
    constants: u32 = 200_000,
    /// Text of the names with quotes, and of labels.
    text: u32 = 16_000_000,
    /// Assembler text that stands for calls, of one function.
    blobs: u32 = 1_000_000,
    /// Variables of one function; things to destroy; labels of switches.
    locals: u32 = 60_000,
    /// Working room of one statement.
    work: u32 = 4_000_000,

    pub const small: Caps = .{
        .globals = 2000,
        .syms = 10_000,
        .constants = 1000,
        .text = 200_000,
        .blobs = 50_000,
        .locals = 2000,
        .work = 400_000,
    };
};

pub const Config = struct {
    o: Options = .{},
    features: opt.select.Features = .{},
    /// x86: all the features of the processor, for its built-in functions and vectors in registers;
    /// `features` has to say the same. Without them vectors stay in memory.
    x86: opt.x86_lower.Set = .{},
    lse: bool = false,
    /// What the optimizer's user knows about the other processors than x86-64 and ARM64.
    cpu: ?*const cpu_.Cpu = null,
    /// -fstack-protector: which functions get one, and where the value is.
    protect: ?opt.protect.Source = null,
    /// Where text goes: a fixed buffer. A backend that makes no text needs none.
    out: ?*std.Io.Writer = null,
    /// For one function or variable at a time; its size limits theirs. 64 MB is plenty.
    mem: []align(16) u8,
    /// Bytes of large objects: the text has `.incbin "<n>"` for number n of this list. Null: they are text too.
    blocks: ?*base.List([]const u8) = null,
    /// Only for the name of the function that starts the file.
    path: []const u8 = "",
    /// What a debugger wants to know is written too.
    debug: ?debug_.Config = null,
    /// Where places in the source are, for the reports of -fsanitize=undefined.
    sites: ?ubsan.Sites = null,
    caps: Caps = .{},
    /// For functions that are copied to where they are called; empty: none are. 64 MB is plenty,
    /// and less only means fewer copies.
    inlining: []align(16) u8 = &.{},
    /// For `inlining`: it is only reserved.
    commit: ?base.Commit = null,
    lto: lto_.Config = .{},
};

pub const Constant = struct { link: []const u8, bytes: []const u8, alignment: u32 };
pub const Word = struct { label: []const u8, link: []const u8 };

const max_name = 1 << 16;

pub const Module = struct {
    p: *parser.Parser,
    u: *unit.Unit,
    arch: Arch,
    format: Format,
    abi: opt.cabi.Abi,
    features: opt.select.Features,
    /// x86: the features of the function at hand, and those of the command line.
    x86: opt.x86_lower.Set = .{},
    x86_all: opt.x86_lower.Set = .{},
    lse: bool,
    cpu: ?*const cpu_.Cpu = null,
    protect: ?opt.protect.Source = null,
    o: Options,
    out: ?*std.Io.Writer,
    mem: []align(16) u8,
    /// For objects that are too large for `mem`.
    arena: *base.Arena,
    large: ?*base.List([]const u8) = null,
    path: []const u8,
    debug: ?debug_.Debug = null,
    sites: ?ubsan.Sites = null,
    /// Some function has places that `coverage` counts.
    counted: bool = false,

    globals: base.List(Global),
    /// (what, declaration, ...) to the global; its name to the global; a symbol's name to the symbol.
    known: Table,
    links: Table,
    sym_index: Table,
    syms: base.List(Sym),
    /// Globals that have to be made.
    queue: base.List(u32),
    pool: base.List(Constant),
    constants: Table,
    /// Words with the address of something, where code and tables cannot name it themselves.
    words: base.List(Word),
    word_index: Table,
    /// Variables with code to run before `main`, and the functions that do so: `starts` from `start`
    /// on, one for each priority.
    starting: base.List(u32),
    start: u32 = none,
    starts: u32 = 0,
    /// thread_local ones that begin together, in the order of their definitions, and their function.
    threads: base.List(u32),
    thread_start: u32 = none,
    thread_made: bool = false,
    /// `registerEnds` was there.
    ends_made: bool = false,
    text_mem: base.Arena,
    name_buf: []u8,
    number: u32 = 0,
    failed: bool = false,
    /// What the backend cannot do, for the message of `lower.compile`.
    why: ?[]const u8 = null,
    /// This is the C++ library, which has the type information of `int` and the like.
    fundamentals: bool = false,
    /// What is being made: its section may be one of its own.
    now: ?*const Global = null,
    // Of the function being made; lower.sig.
    blobs: base.List(u8),
    locals: Table,
    local_list: base.List(lower.Local),
    /// Only for debuggers.
    spots: base.List(lower.Spot),
    blocks: base.List(lower.Block),
    cleanups: base.List(lower.Cleanup),
    /// Of one function.
    labels: base.List(struct { decl: u32, block: opt.ir.B, next: u32 }),
    cases: base.List(lower.Case),
    /// Where the coroutine being made goes on after its first stop, its second ...
    resumes: base.List(opt.ir.B),
    // gen_unwind.sig
    tries: base.List(gen_unwind.Try),
    catches: base.List(gen_unwind.Catch),
    filters: base.List(gen_unwind.Filter),
    actions: base.List(gen_unwind.Action),
    chain: base.List(u32),
    work: base.Arena,
    inl: inline_.State = .{},
    lto: lto_.State = .{},
    /// Of Visual C++: what the thunks do.
    ms_slots: base.List(ms_vtable.Slot),
    /// A variable begins with its thread.
    has_threads: bool = false,

    pub fn init(a: *base.Arena, p: *parser.Parser, c: Config) Error!Module {
        const t = p.u.target;
        const k = c.caps;
        if (c.cpu == null and t.arch != .x86_64 and t.arch != .aarch64) return error.Unsupported;
        return .{
            .p = p,
            .u = p.u,
            .arch = t.arch,
            .format = switch (t.os) {
                .linux => .elf,
                .macos => .macho,
                .windows => .coff,
            },
            .abi = if (c.cpu) |x|
                x.abi
            else if (t.arch == .x86_64)
                (if (t.os == .windows) .win64 else .sysv)
            else switch (t.os) {
                .linux => .aapcs64,
                .macos => .apple_arm64,
                .windows => .win_arm64,
            },
            .features = c.features,
            .x86 = c.x86,
            .x86_all = c.x86,
            .lse = c.lse,
            .cpu = c.cpu,
            .protect = c.protect,
            .o = c.o,
            .out = c.out,
            .mem = c.mem,
            .arena = a,
            .large = c.blocks,
            .path = c.path,
            .sites = c.sites,
            .debug = if (c.debug) |x| try .init(a, x, k) else null,
            .globals = try .init(a, k.globals),
            .known = try .init(a, k.globals),
            .links = try .init(a, k.globals),
            .sym_index = try .init(a, k.syms),
            .syms = try .init(a, k.syms),
            .queue = try .init(a, k.globals),
            .pool = try .init(a, k.constants),
            .constants = try .init(a, k.constants),
            .words = try .init(a, k.constants / 4),
            .word_index = try .init(a, k.constants / 4),
            .starting = try .init(a, k.globals),
            .threads = try .init(a, k.globals / 8),
            .text_mem = .{ .mem = std.mem.sliceAsBytes(try a.take(u128, k.text / 16)) },
            .name_buf = try a.take(u8, max_name),
            .blobs = try .init(a, k.blobs),
            .locals = try .init(a, k.locals),
            .local_list = try .init(a, k.locals),
            .spots = try .init(a, if (c.debug != null) k.syms else 0),
            .blocks = try .init(a, if (c.debug != null) k.locals else 1),
            .cleanups = try .init(a, k.locals),
            .labels = try .init(a, k.locals),
            .cases = try .init(a, k.locals),
            .resumes = try .init(a, k.locals / 4),
            .tries = try .init(a, k.locals / 8),
            .catches = try .init(a, k.locals / 4),
            .filters = try .init(a, k.locals / 8),
            .actions = try .init(a, k.locals),
            .chain = try .init(a, k.locals * 2),
            .work = .{ .mem = std.mem.sliceAsBytes(try a.take(u128, k.work / 16)) },
            .inl = try .init(a, c.inlining, c.commit, k.globals, k.syms, k.locals),
            .lto = .{ .config = c.lto },
            .ms_slots = try .init(a, if (t.msvc()) k.globals / 8 else 0),
        };
    }

    pub fn fail(m: *Module, loc: u32, message: []const u8, arg: base.Sym) error{Invalid} {
        return m.u.fail(loc, message, arg);
    }

    // ---- text ----

    pub fn print(m: *Module, comptime fmt: []const u8, args: anytype) Error!void {
        const w = m.out orelse return error.Unsupported;
        w.print(fmt, args) catch return error.NoSpace;
    }
    pub fn fmtText(m: *Module, comptime fmt: []const u8, args: anytype) Error![]const u8 {
        const s = std.fmt.bufPrint(m.text_mem.mem[m.text_mem.pos..], fmt, args) catch return error.NoSpace;
        m.text_mem.pos += s.len;
        return s;
    }
    /// Bytes of an address.
    /// Whether the processor's code can jump through a table.
    pub fn knowsTables(m: *const Module) bool {
        return m.arch.isWasm() or (m.cpu == null and m.o.jump_tables);
    }
    pub fn wordSize(m: *const Module) u32 {
        return m.arch.word();
    }
    /// The assembler's word for one.
    pub fn wordName(m: *const Module) []const u8 {
        return if (m.wordSize() == 8) ".quad" else if (m.arch == .avr) ".word" else ".long";
    }
    /// AVR: a pointer to a function counts words, and may go to a jump that the linker adds.
    pub fn isCode(m: *Module, link: []const u8) Error!bool {
        if (m.arch != .avr) return false;
        const g = m.links.get(try m.u.symbols.intern(std.mem.trim(u8, link, "\""))) orelse return false;
        return m.globals.at(g).kind == .function;
    }
    /// The assembler has an underscore in front of every name of C: Mach-O, and Windows on 32-bit x86.
    /// Names of Visual C++ have it already where they need it.
    pub fn isPrefixed(m: *const Module) bool {
        return m.u.target.isPrefixed();
    }
    /// Whether a variable of the thread has other memory in each of them: WebAssembly may have one.
    pub fn hasThreads(m: *const Module) bool {
        return if (wasm_calls.facts(m)) |w| w.threads else true;
    }
    /// In front of the type of a section or symbol: `@` begins a comment on ARM.
    pub fn sigil(m: *const Module) u8 {
        return if (m.arch.isArm()) '%' else '@';
    }
    /// The name with quotes where the assembler needs them.
    pub fn quoted(m: *Module, name: []const u8) Error![]const u8 {
        for (name) |c| switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '_', '.' => {},
            else => return m.fmtText("\"{s}\"", .{name}),
        };
        return name;
    }
    /// What the assembler calls the function `name` of C.
    pub fn linkName(m: *Module, name: []const u8) Error![]const u8 {
        if (m.format == .coff and m.arch == .x86 and name.len != 0 and name[0] != '?') return m.fmtText("_{s}", .{name});
        return if (m.format == .macho) m.fmtText("_{s}", .{name}) else name;
    }
    /// A label the linker never sees.
    pub fn localLabel(m: *Module, what: []const u8) Error![]const u8 {
        m.number += 1;
        return m.fmtText("{s}{s}{d}", .{ if (m.format == .macho) "L" else ".L", what, m.number });
    }

    // ---- symbols ----

    /// A symbol of the assembler by its (unquoted) name.
    pub fn symNamed(m: *Module, link: []const u8, indirect: bool) Error!u32 {
        const key = (@as(u64, try m.u.symbols.intern(link)) << 1) | @intFromBool(indirect);
        if (m.sym_index.get(key)) |s| return s;
        const s = try m.syms.add(.{ .kind = if (indirect) .indirect else .direct, .text = try m.quoted(link), .link = link });
        try m.sym_index.put(key, s);
        return s;
    }
    /// A function of the C library, of the C++ one or of compiler-rt, by its name in C.
    pub fn library(m: *Module, name: []const u8) Error!u32 {
        const link = m.u.text(try m.u.symbols.intern(try m.linkName(name)));
        if (m.links.get(try m.u.symbols.intern(link))) |g| try m.need(m.globals.at(g));
        return m.symNamed(link, m.callsByTable());
    }
    /// The symbols of what copies and fills memory, where the file has named them.
    pub fn copiers(m: *Module) Error!opt.ir.Copiers {
        var r: opt.ir.Copiers = .{};
        for ([_][]const u8{ "memcpy", "memmove", "memset" }, 0..) |name, k| {
            const y: u64 = try m.u.symbols.intern(try m.linkName(name));
            for (0..2) |indirect| {
                const s = m.sym_index.get((y << 1) | indirect) orelse continue;
                if (k < 2) r.copy[2 * k + indirect] = s else r.fill[indirect] = s;
            }
        }
        return r;
    }
    /// Instructions; they live as long as the function.
    pub fn blob(m: *Module, text: []const u8) Error!u32 {
        const at = try m.blobs.addAll(text);
        return m.syms.add(.{ .kind = .blob, .text = m.blobs.items[at..][0..text.len] });
    }

    /// Lines around an `asm` of the program where only general registers may be used: whoever looks for
    /// others in the text (driver.sig of the compiler) leaves out what the program wrote itself.
    pub fn marks(m: *const Module) [2][]const u8 {
        return if (m.o.general_only) .{ "#APP\n", "#NO_APP\n" } else .{ "", "" };
    }

    /// A variable of a library, by its name in C: the symbol gives its address.
    pub fn outside(m: *Module, name: []const u8) Error!u32 {
        const link = m.u.text(try m.u.symbols.intern(try m.linkName(name)));
        if (m.links.get(try m.u.symbols.intern(link))) |g| return m.symOf(m.globals.at(g));
        return m.symNamed(link, m.format != .coff and !m.arch.isWasm() and !m.arch.isBpf());
    }

    /// Whether the address must come from a table: the thing may be in another file of the program.
    fn isIndirect(m: *const Module, g: *const Global) bool {
        // On WebAssembly the linker decides all addresses, and nothing like that is on BPF.
        if (g.isLocal() or m.arch.isWasm() or m.arch.isBpf()) return false;
        switch (m.format) {
            .coff => return false,
            .macho => return !g.defined or g.binding == .once or g.binding == .weak,
            .elf => {
                if (g.defined) return m.o.pic and !m.o.pie and g.visibility == .default;
                // A weak symbol without a definition is 0, which no distance reaches.
                if (g.binding == .weak) return true;
                // The description of a function of a library is in the library.
                return (m.o.pic or m.o.pie or (m.u.target.elfv1 and g.kind == .function)) and g.visibility != .hidden;
            },
        }
    }
    pub fn symOf(m: *Module, g: *Global) Error!u32 {
        if (!m.inl.later) try m.need(g);
        if (g.body.len != 0) {
            var x = g.*;
            x.binding = g.own_binding;
            return m.symNamed(g.entry, m.isIndirect(&x));
        }
        return m.symNamed(g.link, m.isIndirect(g));
    }
    /// Whether calls of what may be in another file go through the table of addresses: the jumps that the
    /// linker makes for 32-bit x86 expect the address of that table in ebx, which nobody keeps there.
    fn callsByTable(m: *const Module) bool {
        return m.arch == .x86 and m.format == .elf and (m.o.pic or m.o.pie);
    }
    /// The same for a call: the linker makes a jump where one is needed.
    pub fn calleeOf(m: *Module, g: *Global) Error!u32 {
        if (!m.inl.later) try m.need(g);
        if (g.body.len == 0 and m.callsByTable()) return m.symNamed(g.link, m.isIndirect(g));
        if (g.body.len != 0) return m.symNamed(if (g.own_binding == .weak) g.entry else g.body, false);
        return m.symNamed(g.link, false);
    }
    pub fn need(m: *Module, g: *Global) Error!void {
        if (g.needed) return;
        g.needed = true;
        if (g.defined and g.alias == null) _ = try m.queue.add(m.indexOf(g));
    }
    pub fn indexOf(m: *const Module, g: *const Global) u32 {
        return @intCast((@intFromPtr(g) - @intFromPtr(m.globals.items.ptr)) / @sizeOf(Global));
    }

    // ---- functions and variables ----

    pub fn add(m: *Module, key: u64, g0: Global) Error!*Global {
        var g = g0;
        if (g.thread_local) g.link = try m.threadLink(g.link);
        const i = try m.globals.add(g);
        const x = m.globals.at(i);
        if (x.name.len == 0) x.name = x.link;
        x.selectany = x.binding == .once;
        x.visibility = m.visibilityOf(x);
        if (x.what == .function or x.what == .variable) if (m.u.linkageOf(x.decl)) |k| {
            if (k.section != none) x.section = m.u.text(k.section);
            x.dllexport = k.dllexport and m.format == .coff and x.defined;
        };
        try m.known.put(key, i);
        try m.links.put(try m.u.symbols.intern(x.link), i);
        return x;
    }
    /// What the program says of `g` or of what it is in, or the options say of all that is defined.
    fn visibilityOf(m: *const Module, g: *const Global) unit.Visibility {
        const u = m.u;
        if (m.format == .coff) return .default;
        // A protocol is there in every file that uses it, and each program has its own.
        if (g.what == .record and g.decl == none and g.binding == .weak) return .hidden;
        var d = if (g.what == .type_info or g.what == .type_name) u.types.declOf(g.ty) orelse none else g.decl;
        while (d != none) {
            const x = u.decl(d);
            if (x.flags.visibility != .none) return x.flags.visibility;
            var s = x.scope;
            while (s != none and switch (u.scope(s).kind) {
                .class, .function, .namespace => u.scope(s).decl == none,
                else => true,
            }) s = u.scope(s).parent;
            d = if (s == none) none else u.scope(s).decl;
        }
        return if (g.defined and m.o.hidden) .hidden else .default;
    }
    fn aliasOf(m: *const Module, d: u32) ?[]const u8 {
        const k = m.u.linkageOf(d) orelse return null;
        return if (k.alias == none) null else m.u.text(k.alias);
    }
    /// Lower numbers begin earlier.
    pub fn priorityOf(m: *const Module, d: u32) u16 {
        return if (m.u.linkageOf(d)) |k| k.init_priority else 65535;
    }
    fn beginsBefore(m: *Module, a: u32, b: u32) bool {
        const x = m.priorityOf(a);
        const y = m.priorityOf(b);
        return if (x != y) x < y else a < b;
    }

    pub fn keyOf(what: What, d: u32, more: u32) u64 {
        return (@as(u64, @backingInt(what)) << 56) | (@as(u64, more & 0xff_ffff) << 32) | d;
    }

    /// The text of a mangled name, kept.
    pub fn kept(m: *Module, name: []const u8) Error![]const u8 {
        // As it stands: `asm("name")`, and methods.
        if (name.len > 1 and name[0] == 1) return m.u.text(try m.u.symbols.intern(name[1..]));
        if (!m.isPrefixed()) return m.u.text(try m.u.symbols.intern(name));
        const at = try m.fmtText("_{s}", .{name});
        return m.u.text(try m.u.symbols.intern(at));
    }
    /// A name nobody else has, for things only this file sees.
    pub fn own(m: *Module, what: []const u8) Error![]const u8 {
        m.number += 1;
        return m.kept(try m.fmtText("{s}.{d}", .{ what, m.number }));
    }

    pub fn functionOf(m: *Module, d: u32, v_: mangle.Variant) Error!*Global {
        const v = if (m.u.target.msvc()) try m.variantOf(d, v_) else v_;
        const key = keyOf(.function, d, @backingInt(v));
        if (m.known.get(key)) |g| return m.globals.at(g);
        const x = m.u.decl(d).*;
        if (m.u.funcOf(d).deleted) return m.fail(x.loc, "the deleted function '{s}' is needed", x.name);
        if (recipes.of(m.u, d) != null) return m.fail(x.loc, "'{s}' has no address: it is no function but instructions", x.name);
        const alias = m.aliasOf(d);
        // Those that Visual C++ has besides the destructor itself are made by everybody who needs them.
        const added = v == .vector_deleting or (v == .complete and m.u.target.msvc() and m.u.funcOf(d).role == .destructor);
        const has = added or alias != null or try m.hasBody(d);
        const own_binding = try m.bindingOf(d);
        if (m.u.mods != null) try m.checkOwn(d);
        const binding = if (added and own_binding == .external) .once else own_binding;
        var g: Global = .{
            .alias = alias,
            .link = undefined,
            .name = m.u.text(x.name),
            .kind = .function,
            .what = .function,
            .decl = d,
            .variant = v,
            .binding = if (x.flags.weak and binding == .external) .weak else binding,
            .defined = has,
            .noreturn_ = x.flags.noreturn,
            .used = x.flags.used,
            .alignment = x.alignment,
        };
        // An inline function without a body here is somewhere else.
        if (!has and g.binding == .once) g.binding = .external;
        if (!has and g.binding == .external and m.mayMiss(d)) g.binding = .weak;
        if (!has and g.binding == .local) return m.fail(x.loc, "the function '{s}' is used and has no body", x.name);
        g.link = try m.functionName(d, v, g.binding == .local);
        // The name says to the library which `main` it is.
        if (m.arch.isWasm() and m.o.hosted and std.mem.eql(u8, g.link, "main") and m.u.types.params_of(x.ty).len == 2) g.link = "__main_argc_argv";
        // A function of this file only, and one with the same name elsewhere in it.
        if (g.binding == .local and m.links.get(try m.u.symbols.intern(g.link)) != null) g.link = try m.own(g.link);
        try sve.name(m, &g);
        const made = try m.add(key, g);
        if (made.body.len != 0) try m.links.put(try m.u.symbols.intern(made.body), m.indexOf(made));
        return made;
    }
    /// `weak_import`: what a system may not have.
    fn mayMiss(m: *const Module, d: u32) bool {
        return if (m.u.linkageOf(d)) |k| k.weak_import else false;
    }
    /// Which of its constructors or destructors Visual C++ has for `v`.
    fn variantOf(m: *Module, d: u32, v: mangle.Variant) Error!mangle.Variant {
        switch (m.u.funcOf(d).role) {
            .constructor => return .complete,
            .destructor => {
                if (v == .deleting or v == .vector_deleting) return .vector_deleting;
                if (v == .base) return .base;
                const c = m.u.memberOf(d).?;
                try layout.layOut(m.u, c);
                return if (m.u.classOf(c).nvbases == 0) .base else .complete;
            },
            else => return v,
        }
    }
    fn functionName(m: *Module, d: u32, v: mangle.Variant, local: bool) Error![]const u8 {
        var w: mangle.Mangler = .init(m.u, m.name_buf);
        if (!local) return m.withBytes(d, try w.symbol(d, v));
        // What only this file sees may have no name in the ABI: a lambda of a variable.
        m.u.log.quiet += 1;
        defer m.u.log.quiet -= 1;
        const name = w.symbol(d, v) catch |e| {
            if (e == error.NoSpace) return e;
            return m.own("function");
        };
        return m.kept(name);
    }

    /// The name `name` of function `d` for the linker. MinGW on 32-bit x86: as with Visual C++, how a
    /// function is called is a part of it, unless the program says the whole name.
    fn withBytes(m: *Module, d: u32, name: []const u8) Error![]const u8 {
        const u = m.u;
        const x = u.decl(d);
        if (m.format != .coff or m.arch != .x86 or u.target.msvc() or x.asm_name != none) return m.kept(name);
        const how = u.types.conventionOf(x.ty, lower.hasThis(u, d));
        if (how != .stdcall and how != .fastcall) return m.kept(name);
        var bytes: u64 = if (lower.hasThis(u, d)) 4 else 0;
        for (0..u.types.params_of(x.ty).len) |i| {
            const p = u.types.params_of(x.ty)[i];
            bytes += if (u.types.isRef(p)) 4 else std.mem.alignForward(u64, (try layout.sizeOf(u, p, x.loc)).size, 4);
        }
        return m.kept(if (how == .stdcall) try m.fmtText("{s}@{d}", .{ name, bytes }) else try m.fmtText("\x01@{s}@{d}", .{ name, bytes }));
    }

    /// Whether the code of `d` is made here.
    pub fn hasBody(m: *Module, d: u32) Error!bool {
        if (m.u.mods != null and try m.isOfOther(d)) return false;
        try template.define(m.p, d, m.u.decl(d).loc);
        const f = m.u.funcOf(d);
        return f.body != none or !f.body_tokens.empty() or f.synthesized or f.reading;
    }

    /// Whether a module has the code or the memory of `d` in its own file.
    fn isOfOther(m: *Module, d: u32) Error!bool {
        return modules.elsewhere(m.u, d) and try m.bindingOf(d) == .external;
    }
    /// `static` in a module: its inline functions and templates cannot take it along.
    fn checkOwn(m: *Module, d: u32) Error!void {
        const u = m.u;
        const x = u.decl(d);
        if (!modules.elsewhere(u, d) or !modules.isModules(u, d) or !x.flags.internal) return;
        if (x.kind == .variable and u.types.cvOf(x.ty).is_const) return;
        return m.fail(x.loc, "'{s}' is only for the file of its module, and is used outside of it by an inline function or a template", x.name);
    }

    /// The name of thread_local variable `link` for the linker.
    fn threadLink(m: *Module, link: []const u8) Error![]const u8 {
        if (!m.o.emulated_tls or std.mem.startsWith(u8, link, emulated_prefix)) return link;
        return m.kept(try m.fmtText(emulated_prefix ++ "{s}", .{link}));
    }
    /// Whether the linker knows `x`, a global or an object, as a thread_local variable.
    fn isTls(m: *const Module, x: anytype) bool {
        return x.thread_local and !m.o.emulated_tls and m.hasThreads();
    }

    /// A variable that lives as long as the program or thread.
    pub fn variableOf(m: *Module, d: u32) Error!*Global {
        const key = keyOf(.variable, d, 0);
        if (m.known.get(key)) |g| return m.globals.at(g);
        const u = m.u;
        if (!u.decl(d).flags.defined) if (u.memberOf(d)) |c| try template.defineMembers(m.p, c);
        if (u.options.c and u.decl(d).flags.defined and !u.decl(d).flags.@"extern") {
            const ty = u.decl(d).ty;
            // `int a[];` that nothing in the file completes.
            if (u.types.kind(ty) == .array and u.types.node(ty).flags.unknown) u.decl(d).ty = try u.types.array(u.types.node(ty).a, 1);
        }
        const x = u.decl(d).*;
        var alias = m.aliasOf(d);
        if (alias) |to| if (x.flags.thread_local) {
            alias = try m.threadLink(to);
        };
        if (u.mods != null) try m.checkOwn(d);
        const defined = alias != null or (x.flags.defined and !x.flags.@"extern" and !(u.mods != null and try m.isOfOther(d)));
        const k = u.scope(x.scope).kind;
        if (!defined and (k == .block or k == .function)) return m.fail(x.loc, "a declaration inside a function of a variable outside is not supported yet", none);
        var g: Global = .{
            .alias = alias,
            .link = undefined,
            .name = u.text(x.name),
            .kind = .variable,
            .what = .variable,
            .decl = d,
            .ty = x.ty,
            .binding = try m.bindingOf(d),
            .defined = defined,
            .thread_local = x.flags.thread_local,
            .used = x.flags.used,
            .alignment = x.alignment,
        };
        if (x.flags.weak and g.binding == .external) g.binding = .weak;
        if (!defined and g.binding == .once) g.binding = .external;
        if (!defined and g.binding == .external and m.mayMiss(d)) g.binding = .weak;
        if (!defined and g.binding == .local) return m.fail(x.loc, "the variable '{s}' is used and not defined", x.name);
        if (x.name == none or x.flags.anonymous) {
            // A structured binding, an unnamed union.
            g.binding = .local;
            g.link = try m.own("unnamed");
        } else {
            var w: mangle.Mangler = .init(u, m.name_buf);
            g.link = try m.kept(try w.symbol(d, .plain));
            if (g.thread_local) g.link = try m.threadLink(g.link);
            // Two functions of the file may have one of the same name.
            if (g.binding == .local) if (m.links.get(try u.symbols.intern(g.link)) != null) {
                g.link = try m.own(g.link);
            };
        }
        return m.add(key, g);
    }

    pub fn guardOf(m: *Module, d: u32) Error!*Global {
        const key = keyOf(.guard, d, 0);
        if (m.known.get(key)) |g| return m.globals.at(g);
        const v = (try m.variableOf(d)).*;
        const ms = m.u.target.msvc();
        var g: Global = .{ .link = undefined, .name = "", .kind = .variable, .what = .guard, .decl = d, .ty = .basic(if (ms) .int else if (m.u.target.armGuards()) .uint else .ullong), .binding = v.binding, .defined = true, .thread_local = v.thread_local };
        if (g.binding == .external or g.binding == .weak) g.binding = .local;
        if (g.binding == .local) {
            g.link = try m.own("guard");
        } else if (ms) {
            g.link = try m.kept(try m.guardName(d, v.thread_local));
        } else {
            var w: mangle.Mangler = .init(m.u, m.name_buf);
            g.link = try m.kept(try w.ofVariable(.guard, d));
        }
        return m.add(key, g);
    }

    /// The guards of a function are counted, in the order of its variables that need one.
    fn guardName(m: *Module, d: u32, in_thread: bool) Error![]const u8 {
        const u = m.u;
        var n: u32 = 0;
        for (0..m.globals.len) |i| {
            const g = m.globals.at(@intCast(i));
            if (g.what == .guard and g.decl != d and g.thread_local == in_thread and u.decl(g.decl).scope == u.decl(d).scope) n += 1;
        }
        var w: ms_mangle.Mangler = .init(u, m.name_buf);
        const name = try w.guard(d, n);
        // Another kind of guard, which Visual C++ shares between several.
        return if (in_thread) m.fmtText("{s}$thread", .{name}) else name;
    }

    /// The `n`th object that a reference in the initializer of `d` keeps alive.
    pub fn temporaryOf(m: *Module, d: u32, n: u32, ty: Type) Error!*Global {
        const key = keyOf(.temporary, d, n);
        if (m.known.get(key)) |g| return m.globals.at(g);
        const v = (try m.variableOf(d)).*;
        var g: Global = .{ .link = undefined, .name = "", .kind = .variable, .what = .temporary, .decl = d, .n = n, .ty = ty, .binding = v.binding, .defined = true, .thread_local = v.thread_local };
        if (g.binding == .external or g.binding == .weak) g.binding = .local;
        if (g.binding == .local) {
            g.link = try m.own("temporary");
        } else {
            var w: mangle.Mangler = .init(m.u, m.name_buf);
            var ms: ms_mangle.Mangler = .init(m.u, m.name_buf);
            g.link = try m.kept(if (m.u.target.msvc()) try ms.referenceTemporary(d, n) else try w.referenceTemporary(d, n));
        }
        return m.add(key, g);
    }

    /// The constant object number `o`.
    pub fn objectOf(m: *Module, o: u32) Error!*Global {
        const key = keyOf(.object, o, 0);
        if (m.known.get(key)) |g| return m.globals.at(g);
        return m.add(key, .{ .link = try m.own("constant"), .name = "", .kind = .variable, .what = .object, .n = o, .ty = m.u.objects.at(o).ty, .defined = true });
    }

    /// The function that destroys variable `d`, or its temporary `n` (counted from 1).
    pub fn destroyerOf(m: *Module, d: u32, n: u32, ty: Type) Error!*Global {
        const key = keyOf(.destroyer, d, n);
        if (m.known.get(key)) |g| return m.globals.at(g);
        return m.add(key, .{ .link = try m.own("destroy"), .name = "", .kind = .function, .what = .destroyer, .decl = d, .n = n, .ty = ty, .defined = true });
    }

    /// The function that starts variable `d` before `main`.
    pub fn initializerOf(m: *Module, d: u32) Error!*Global {
        const key = keyOf(.initializer, d, 0);
        if (m.known.get(key)) |g| return m.globals.at(g);
        return m.add(key, .{ .link = try m.own("initialize"), .name = "", .kind = .function, .what = .initializer, .decl = d, .defined = true });
    }

    /// Whether `d` belongs to a function.
    fn isOfFunction(m: *const Module, d: u32) bool {
        const u = m.u;
        const s = u.decl(d).scope;
        if (s == none) return false;
        return switch (u.scope(s).kind) {
            .block, .function, .params => true,
            else => false,
        };
    }
    /// Whether thread_local variable `d`, which is defined here, takes code to begin or end.
    pub fn isLively(m: *Module, d: u32) Error!bool {
        const g = try m.variableOf(d);
        if (g.lively == null) g.lively = lower.hasDestructor(m.u, m.u.decl(d).ty) or try m.startOf(d) == .dynamic;
        return g.lively.?;
    }
    /// The function that gives the address of variable `d`; null: the variable can be taken as it is.
    pub fn wrapperOf(m: *Module, d: u32) Error!?*Global {
        const x = m.u.decl(d).*;
        // A variable of C begins with a value that is known.
        if (m.u.options.c or !x.flags.thread_local or m.isOfFunction(d) or m.u.target.msvc()) return null;
        const v = try m.variableOf(d);
        if (v.defined) {
            if (!try m.isLively(d)) return null;
        } else if (x.flags.constinit) return null;
        return try m.threadWrapper(d);
    }
    /// Visual C++: whether variable `d` begins with its thread, which may have been there before it.
    pub fn beginsInThread(m: *Module, d: u32) Error!bool {
        const x = m.u.decl(d).*;
        if (!x.flags.thread_local or m.isOfFunction(d)) return false;
        const v = try m.variableOf(d);
        return if (v.defined) try m.isLively(d) else !x.flags.constinit;
    }
    /// Data of a DLL, which is reached through a word that the linker makes.
    pub fn isImported(m: *const Module, g: *const Global) bool {
        if (g.what != .variable or g.defined or m.u.target.os != .windows) return false;
        if (m.u.linkageOf(g.decl)) |k| if (k.dllimport) return true;
        const c = m.u.memberOf(g.decl) orelse return false;
        return if (m.u.linkageOf(c)) |k| k.dllimport else false;
    }
    pub fn importOf(m: *Module, g: *Global) Error![]const u8 {
        try m.need(g);
        return m.kept(try m.fmtText("__imp_{s}", .{g.link}));
    }
    /// Whether `g` can be data of a DLL although nothing says so, as MinGW allows. Its address may not fit
    /// into an instruction then: the code takes it from a word, `pointerTo`, which the C library fills in
    /// before the program starts. With 32 bits every address fits.
    pub fn mayBeImported(m: *const Module, g: *const Global) bool {
        return m.format == .coff and m.wordSize() == 8 and m.u.target.os == .windows and !m.u.target.msvc() and
            g.kind == .variable and !g.defined and !g.thread_local and g.visibility != .hidden and g.binding != .local;
    }
    const pointer_prefix = ".refptr.";
    pub fn pointerTo(m: *Module, g: *Global) Error!u32 {
        try m.need(g);
        return m.symNamed(try m.kept(try m.fmtText(pointer_prefix ++ "{s}", .{g.link})), false);
    }
    fn threadWrapper(m: *Module, d: u32) Error!*Global {
        const key = keyOf(.thread_wrapper, d, 0);
        if (m.known.get(key)) |g| return m.globals.at(g);
        const v = (try m.variableOf(d)).*;
        const mac = m.format == .macho;
        var w: mangle.Mangler = .init(m.u, m.name_buf);
        return m.add(key, .{
            .link = if (v.binding == .local) try m.own("wrapper") else try m.kept(try w.ofVariable(.tls_wrapper, d)),
            .name = "",
            .kind = .function,
            .what = .thread_wrapper,
            .decl = d,
            .binding = if (v.binding == .local) .local else if (mac and v.binding != .once) .external else .once,
            .defined = v.defined or !mac,
        });
    }
    /// The function that has variable `d` begin. Of one of another file: perhaps there is none.
    pub fn threadInit(m: *Module, d: u32) Error!*Global {
        const key = keyOf(.thread_init, d, 0);
        if (m.known.get(key)) |g| return m.globals.at(g);
        const v = (try m.variableOf(d)).*;
        var w: mangle.Mangler = .init(m.u, m.name_buf);
        return m.add(key, .{
            .link = if (v.binding == .local) try m.own("begin") else try m.kept(try w.ofVariable(.tls_init, d)),
            .name = "",
            .kind = .function,
            .what = .thread_init,
            .decl = d,
            .binding = if (v.defined) v.binding else .weak,
            .defined = v.defined,
        });
    }
    /// The function that has all of them begin. It is made at the end, when all are known.
    pub fn threadStart(m: *Module) Error!*Global {
        if (m.thread_start != none) return m.globals.at(m.thread_start);
        const g = try m.add(keyOf(.thread_start, 0, 0), .{ .link = try m.own("__tls_init"), .name = "", .kind = .function, .what = .thread_start, .needed = true, .defined = true });
        m.thread_start = m.indexOf(g);
        return g;
    }
    pub fn threadGuard(m: *Module) Error!*Global {
        const key = keyOf(.thread_guard, 0, 0);
        if (m.known.get(key)) |g| return m.globals.at(g);
        return m.add(key, .{ .link = try m.own("__tls_guard"), .name = "", .kind = .variable, .what = .thread_guard, .ty = .basic(.uchar), .defined = true, .thread_local = true });
    }

    /// `way`: how that function is called.
    pub fn invokerOf(m: *Module, d: u32, way: types.Convention) Error!*Global {
        const key = keyOf(.invoker, d, @backingInt(way));
        if (m.known.get(key)) |g| return m.globals.at(g);
        return m.add(key, .{ .link = try m.own("lambda"), .name = "", .kind = .function, .what = .invoker, .decl = d, .n = @backingInt(way), .defined = true });
    }

    /// The body of coroutine `d`: gen_coroutine.sig makes it before the function itself.
    pub fn coroutineOf(m: *Module, d: u32) Error!*Global {
        const key = keyOf(.coroutine, d, 0);
        if (m.known.get(key)) |g| return m.globals.at(g);
        return m.add(key, .{ .link = try m.own("coroutine"), .name = "", .kind = .function, .what = .coroutine, .decl = d, .needed = true, .defined = true });
    }
    pub fn coroutineEndOf(m: *Module, d: u32) Error!*Global {
        const key = keyOf(.coroutine_end, d, 0);
        if (m.known.get(key)) |g| return m.globals.at(g);
        return m.add(key, .{ .link = try m.own("coroutine_end"), .name = "", .kind = .function, .what = .coroutine_end, .decl = d, .defined = true });
    }
    pub fn noopFrame(m: *Module) Error!*Global {
        const key = keyOf(.noop_frame, 0, 0);
        if (m.known.get(key)) |g| return m.globals.at(g);
        return m.add(key, .{ .link = try m.own("noop_frame"), .name = "", .kind = .variable, .what = .noop_frame, .ty = .basic(.uchar), .defined = true });
    }
    fn noopFunction(m: *Module) Error!*Global {
        const key = keyOf(.noop, 0, 0);
        if (m.known.get(key)) |g| return m.globals.at(g);
        return m.add(key, .{ .link = try m.own("noop"), .name = "", .kind = .function, .what = .noop, .defined = true });
    }

    /// `Unit.records[n]`
    pub fn recordOf(m: *Module, n: u32) Error!*Global {
        const key = keyOf(.record, n, 0);
        if (m.known.get(key)) |g| return m.globals.at(g);
        var g = try records_.describe(m, n);
        g.kind = .variable;
        g.what = .record;
        g.n = n;
        return m.add(key, g);
    }
    pub fn blockHelper(m: *Module, class: u32, copies: bool) Error!*Global {
        const what: What = if (copies) .block_copy else .block_destroy;
        const key = keyOf(what, class, 0);
        if (m.known.get(key)) |g| return m.globals.at(g);
        return m.add(key, .{ .link = try m.own(if (copies) "block_copy" else "block_destroy"), .name = "", .kind = .function, .what = what, .decl = class, .defined = true });
    }

    pub fn byrefHelper(m: *Module, d: u32, copies: bool) Error!*Global {
        const what: What = if (copies) .byref_copy else .byref_destroy;
        const key = keyOf(what, d, 0);
        if (m.known.get(key)) |g| return m.globals.at(g);
        return m.add(key, .{ .link = try m.own(if (copies) "byref_copy" else "byref_destroy"), .name = "", .kind = .function, .what = what, .decl = d, .defined = true });
    }

    // ---- what the linker is told ----

    /// Whether `d` was made from a template and not written for these arguments.
    pub fn isTemplated(m: *const Module, d: u32) bool {
        const u = m.u;
        var x = d;
        while (true) {
            const y = u.decl(x);
            if (y.flags.specialized) return false;
            if (y.from != none) {
                if (y.args == none or u.decl(y.from).kind != .template) return true;
                const i = u.instance(y.from, y.args) orelse return true;
                if (u.instances.at(i).state != .explicit) return true;
            }
            // Of a local class: also what the function around is.
            x = m.around(x) orelse return false;
        }
    }
    /// The class or function whose scope `d` is in.
    fn around(m: *const Module, d: u32) ?u32 {
        const u = m.u;
        var s = u.decl(d).scope;
        while (s != none) : (s = u.scope(s).parent) switch (u.scope(s).kind) {
            .class, .function => return if (u.scope(s).decl == none) null else u.scope(s).decl,
            .global, .namespace => return null,
            else => {},
        };
        return null;
    }

    fn bindingOf(m: *Module, d: u32) Error!Global.Binding {
        const u = m.u;
        const x = u.decl(d).*;
        if (m.isInternal(d, 0)) return .local;
        // Members of classes inside of functions are as good as inline.
        if (x.flags.@"inline" or m.isTemplated(d)) return .once;
        if (x.kind == .function and u.funcOf(d).implicit) return .once;
        const o = m.around(d) orelse return .external;
        if (u.decl(o).kind == .function) {
            // A static variable is what its function is.
            const f = try m.bindingOf(o);
            return if (f == .once) .once else .local;
        }
        if (m.insideFunction(o)) return .once;
        // `static const int n = 3;` in a class whose definition is elsewhere.
        if (x.kind == .variable and x.flags.defined and x.flags.static) return if (!x.flags.outside and x.init != none and u.types.cvOf(x.ty).is_const and u.types.isScalar(u.types.cvOf(x.ty))) .once else .external;
        return .external;
    }
    pub fn insideFunction(m: *const Module, d: u32) bool {
        var x: ?u32 = d;
        while (x) |y| : (x = m.around(y)) if (m.u.decl(y).kind == .function) return true;
        return false;
    }

    /// Nobody outside of this file can name it: `static`, unnamed namespaces, types from there.
    pub fn isInternal(m: *const Module, d: u32, depth: u32) bool {
        const u = m.u;
        const x = u.decl(d);
        if (x.flags.internal) return true;
        if (depth > 20) return false;
        if (x.flags.c_linkage) return false;
        const outer = m.around(d);
        if (outer) |o| {
            if (m.isInternal(o, depth + 1)) return true;
        } else if (x.kind == .class and (x.name == none or u.classOf(d).lambda)) return true;
        if (x.args != none) for (u.types.argsOf(x.args)) |a| if (m.argInternal(a, depth + 1)) return true;
        if (x.kind == .function) {
            for (u.types.params_of(x.ty)) |t| if (m.typeInternal(t, depth + 1)) return true;
        } else if (x.kind == .variable) return m.typeInternal(x.ty, depth + 1);
        return false;
    }
    fn argInternal(m: *const Module, a: types.Arg, depth: u32) bool {
        return switch (a.kind) {
            .type => m.typeInternal(a.ty, depth),
            .address, .template => a.x != none and m.isInternal(a.x, depth),
            .pack => for (m.u.types.argsOf(a.x)) |b| {
                if (m.argInternal(b, depth)) break true;
            } else false,
            else => false,
        };
    }
    pub fn typeInternal(m: *const Module, ty: Type, depth: u32) bool {
        const t = &m.u.types;
        if (ty == types.no_type or depth > 20) return false;
        const n = t.node(ty);
        return switch (n.kind) {
            .pointer, .lref, .rref, .array => m.typeInternal(n.a, depth),
            .member_ptr => m.typeInternal(n.a, depth) or m.typeInternal(t.memberClass(ty), depth),
            .record => if (m.u.classOf(n.b).block_of != types.no_type) m.typeInternal(m.u.classOf(n.b).block_of, depth + 1) else m.isInternal(n.b, depth),
            .enum_ => m.isInternal(n.b, depth),
            .func => blk: {
                if (m.typeInternal(n.a, depth)) break :blk true;
                for (t.params_of(ty)) |p| if (m.typeInternal(p, depth + 1)) break :blk true;
                break :blk false;
            },
            else => false,
        };
    }

    // ---- the file ----

    pub fn run(m: *Module, backend: anytype) Error!void {
        var text = m.u.first_asm;
        while (text != none) {
            const x = m.u.tree(text).*;
            if (m.out == null) return m.fail(x.loc, "asm outside of functions needs an assembler, which is not supported here", none);
            const app_marks = m.marks();
            try m.print("\t.text\n{s}{s}\n{s}", .{ app_marks[0], m.u.strings.items[x.a..][0..x.b], app_marks[1] });
            text = x.c;
        }
        m.roots() catch |e| if (e != error.Invalid) return e else {
            m.failed = true;
        };
        try lto_.open(m);
        var i: u32 = 0;
        while (true) {
            while (i < m.queue.len) : (i += 1) {
                const g = m.globals.at(m.queue.at(i).*);
                m.now = g;
                defer m.now = null;
                const r = if (g.what == .virtual_call) ms_member.writeVirtualCall(m, g) else if (g.kind == .function) lower.compile(m, g, backend) else m.data(g, backend);
                if (g.what == .variable) if (m.debug) |*x| try x.variable(g);
                r catch |e| {
                    // The others may have something to say too.
                    if (e != error.Invalid) return e;
                    m.failed = true;
                };
            }
            if (m.thread_start != none and !m.thread_made) {
                m.thread_made = true;
                std.mem.sort(u32, m.threads.slice(), {}, std.sort.asc(u32));
                _ = try m.queue.add(m.thread_start);
                continue;
            }
            if (m.format == .macho and !m.ends_made) {
                m.ends_made = true;
                try m.registerEnds();
                continue;
            }
            const ours = if (m.u.mods) |x| x.starts() else false;
            if ((m.starting.len == 0 and !ours) or m.start != none) break;
            const file = if (std.mem.lastIndexOfAny(u8, m.path, "/\\")) |k| m.path[k + 1 ..] else m.path;
            // In the order of the definitions, where nothing else is said.
            std.mem.sort(u32, m.starting.slice(), m, beginsBefore);
            var last: ?u16 = null;
            for (m.starting.slice()) |d| {
                const n = m.priorityOf(d);
                if (last == n) continue;
                last = n;
                try m.addStart(file, n);
            }
            if (ours and last != @as(?u16, 65535)) try m.addStart(file, 65535);
        }
        if (m.failed or m.u.log.errors != 0) return error.Invalid;
        try lto_.end(m);
        for (m.pool.slice()) |*c| {
            try backend.object(m, &Object{ .g = null, .link = c.link, .size = c.bytes.len, .kind = .rodata, .alignment = c.alignment, .bytes = c.bytes, .stays = true });
        }
        const zeros: [8]u8 = @splat(0);
        const size = m.wordSize();
        const zero = zeros[0..size];
        for (m.words.slice()) |*w| {
            try backend.object(m, &Object{ .g = null, .link = w.label, .size = size, .kind = .relro, .alignment = size, .bytes = zero, .relocs = &.{.{ .at = 0, .link = w.link, .add = 0 }} });
        }
        if (m.format == .macho) return m.machStarts(zero, backend);
        for (0..m.starts) |k| {
            const f = m.globals.at(m.start + @as(u32, @intCast(k)));
            try backend.object(m, &Object{ .g = null, .link = "", .size = size, .kind = .init, .alignment = size, .bytes = zero, .relocs = &.{.{ .at = 0, .link = f.link, .add = 0 }}, .priority = @intCast(f.n) });
        }
        for (m.u.linkages.slice()) |k| inline for (.{ "constructor", "destructor" }) |which| if (@field(k, which)) |order| {
            const d = k.decl;
            if (m.u.decl(d).kind != .function) return m.fail(m.u.decl(d).loc, "only a function can run before or after 'main'", none);
            const here = m.u.mods == null or !modules.elsewhere(m.u, d);
            if (here) if (m.known.get(keyOf(.function, d, @backingInt(mangle.Variant.plain)))) |g| {
                const f = m.globals.at(g);
                if (m.arch.isWasm()) {
                    const ty = m.u.decl(d).ty;
                    if (m.u.types.params_of(ty).len != 0 or m.u.types.kind(m.u.types.node(ty).a) != .void) return m.fail(m.u.decl(d).loc, "a constructor or destructor function with parameters or a result is not supported on WebAssembly", none);
                }
                if (f.defined) try backend.object(m, &Object{ .g = null, .link = "", .size = size, .kind = if (which[0] == 'c') .init else .fini, .alignment = size, .bytes = zero, .relocs = &.{.{ .at = 0, .link = f.link, .add = 0 }}, .priority = order });
            };
        };
    }

    /// The function that starts the variables of priority `n`. The last one also has the imported modules
    /// begin, and is what the importers of this one call.
    fn addStart(m: *Module, file: []const u8, n: u16) Error!void {
        const called = if (m.u.mods) |x| n == 65535 and x.isInterface() else false;
        const link = if (called) try m.moduleStart(m.u.mods.?.own()) else try m.own(try m.fmtText("_GLOBAL__sub_I_{s}", .{file}));
        const g = try m.add(keyOf(.start, 0, n), .{ .link = link, .name = "", .kind = .function, .what = .start, .n = n, .defined = true, .binding = if (called) .external else .local });
        if (called) g.visibility = .default;
        if (m.start == none) m.start = m.indexOf(g);
        m.starts += 1;
        try m.need(g);
    }
    fn moduleStart(m: *Module, x: *const pp_modules.Unit) Error![]const u8 {
        var w: mangle.Mangler = .init(m.u, m.name_buf);
        return m.kept(try w.ofModule(x.name, x.part));
    }
    /// The same of module `x`, which this file imports.
    pub fn importedStart(m: *Module, x: *const pp_modules.Unit) Error!u32 {
        return m.symNamed(try m.moduleStart(x), false);
    }
    /// Set when the module has begun: it may have more than one importer.
    pub fn startGuard(m: *Module) Error!*Global {
        const key = keyOf(.thread_guard, 0, 1);
        if (m.known.get(key)) |g| return m.globals.at(g);
        return m.add(key, .{ .link = try m.own("begun"), .name = "", .kind = .variable, .what = .thread_guard, .ty = .basic(.uchar), .defined = true });
    }

    /// macOS runs nothing after `main` by itself: a function in front of it for each destructor asks for
    /// that. The first one that asks is the last one to be called.
    fn registerEnds(m: *Module) Error!void {
        var i: u32 = 0;
        while (i < m.u.linkages.len) : (i += 1) {
            const k = m.u.linkages.at(i).*;
            if (k.destructor == null or m.u.decl(k.decl).kind != .function) continue;
            const at = m.known.get(keyOf(.function, k.decl, @backingInt(mangle.Variant.plain))) orelse continue;
            if (!m.globals.at(at).defined) continue;
            try m.need(try m.add(keyOf(.at_exit, k.decl, 0), .{ .link = try m.own("at_exit"), .name = "", .kind = .function, .what = .at_exit, .decl = k.decl, .defined = true }));
        }
    }
    /// What runs in front of `main`, in the order of the priorities: the sections of macOS have none.
    fn machStarts(m: *Module, zero: []const u8, backend: anytype) Error!void {
        var from: u32 = 0;
        while (true) {
            var next: ?u32 = null;
            for (0..m.starts) |k| {
                const n: u32 = @intCast(m.globals.at(m.start + @as(u32, @intCast(k))).n);
                if (n >= from) next = @min(next orelse n, n);
            }
            for (m.u.linkages.slice()) |k| for ([_]?u16{ k.destructor, k.constructor }) |order| if (order) |n| {
                if (n >= from) next = @min(next orelse n, n);
            };
            const now = next orelse return;
            for (0..m.starts) |k| {
                const f = m.globals.at(m.start + @as(u32, @intCast(k)));
                if (f.n == now) try m.machStart(f, zero, backend);
            }
            for (m.u.linkages.slice()) |k| {
                if (m.u.decl(k.decl).kind != .function) {
                    if (k.constructor == null and k.destructor == null) continue;
                    return m.fail(m.u.decl(k.decl).loc, "only a function can run before or after 'main'", none);
                }
                if (k.destructor) |n| if (n == now) if (m.known.get(keyOf(.at_exit, k.decl, 0))) |g| try m.machStart(m.globals.at(g), zero, backend);
                if (k.constructor) |n| if (n == now) if (m.known.get(keyOf(.function, k.decl, @backingInt(mangle.Variant.plain)))) |g| {
                    const f = m.globals.at(g);
                    if (f.defined) try m.machStart(f, zero, backend);
                };
            }
            from = now + 1;
        }
    }
    fn machStart(m: *Module, f: *const Global, zero: []const u8, backend: anytype) Error!void {
        try backend.object(m, &Object{ .g = null, .link = "", .size = @intCast(zero.len), .kind = .init, .alignment = @intCast(zero.len), .bytes = zero, .relocs = &.{.{ .at = 0, .link = f.link, .add = 0 }} });
    }

    /// What has to be there though nobody here may use it.
    fn roots(m: *Module) Error!void {
        const u = m.u;
        var bad = false;
        // More declarations come while templates are read; none of those is a root.
        const n = u.decls.len;
        for (0..n) |k| {
            const d: u32 = @intCast(k);
            m.root(d) catch |e| {
                if (e != error.Invalid) return e;
                bad = true;
            };
        }
        // What has a second name may be known in this file only.
        for (u.linkages.slice()) |k| if (k.alias != none) for (0..n) |i| {
            const d: u32 = @intCast(i);
            const x = u.decl(d);
            if (x.name != k.alias or d == k.decl or u.memberOf(d) != null) continue;
            if (x.kind == .function and x.flags.c_linkage and x.flags.defined) try m.need(try m.functionOf(d, .plain));
            if (x.kind == .variable and x.flags.defined and u.scope(x.scope).kind == .global) try m.need(try m.variableOf(d));
        };
        if (bad) return error.Invalid;
        return objc_data.roots(m);
    }
    fn root(m: *Module, d: u32) Error!void {
        const u = m.u;
        const x = u.decl(d).*;
        if (x.flags.invalid or u.types.isDependent(x.ty)) return;
        // Of another module: only what is used, and what every file has of its own.
        if (u.mods != null and modules.elsewhere(u, d)) return;
        if (u.linkageOf(d)) |k| if (k.alias != none) {
            return m.need(if (x.kind == .function) try m.functionOf(d, .plain) else if (x.kind == .variable) try m.variableOf(d) else return);
        };
        switch (x.kind) {
            .function => {
                const f = u.funcOf(d).*;
                const runs = if (u.linkageOf(d)) |k| (k.constructor != null or k.destructor != null) and x.flags.defined else false;
                if (runs) return m.need(try m.functionOf(d, .plain));
                const written = f.body != none or (f.synthesized and !f.implicit and x.flags.defined);
                const wanted = x.flags.used or x.flags.made_here;
                if (!(written or wanted) or f.deleted) return;
                const b = try m.bindingOf(d);
                if (b != .external and !wanted) return;
                if (!try m.hasBody(d)) return;
                switch (f.role) {
                    .constructor, .destructor => if (u.target.msvc()) try m.need(try m.functionOf(d, .base)) else {
                        try m.need(try m.functionOf(d, .complete));
                        try m.need(try m.functionOf(d, .base));
                        if (f.virtual) try m.need(try m.functionOf(d, .deleting));
                    },
                    else => try m.need(try m.functionOf(d, .plain)),
                }
                if (f.virtual and !u.target.msvc()) try tables.needWith(m, d);
            },
            .variable => {
                if (x.scope == none) return;
                const k = u.scope(x.scope).kind;
                if (k != .global and k != .namespace and k != .class) return;
                if (!x.flags.defined or x.flags.@"extern") return;
                if (x.init != none and u.tree(x.init).flags.dependent) return;
                if (x.flags.used or x.flags.made_here) return m.need(try m.variableOf(d));
                // Members of templates only when they are used.
                if (m.isTemplated(d)) return;
                if (try m.bindingOf(d) != .external and !x.flags.outside and !lower.hasDestructor(u, x.ty) and try m.startOf(d) != .dynamic) return;
                try m.need(try m.variableOf(d));
            },
            else => {},
        }
    }

    // ---- static data ----

    /// Whether everything a static variable gets from this tree is zero.
    fn isZero(m: *const Module, e: u32) bool {
        const u = m.u;
        if (e == none) return true;
        const x = u.tree(e).*;
        return switch (x.op) {
            .int => x.value == 0 and x.a == 0 and x.b == 0,
            .bytes => m.isZero(x.c) and std.mem.allEqual(u8, u.strings.items[x.a..][0..x.b], 0),
            .braced => blk: {
                if (u.types.kind(x.ty) != .array and !vectors.isWide(&u.types, x.ty)) break :blk false;
                if (!m.isZero(x.c)) break :blk false;
                for (u.list(x.b)) |k| if (!m.isZero(k)) break :blk false;
                break :blk true;
            },
            .construct => blk: {
                if (x.a != none) break :blk u.funcOf(x.a).trivial and u.list(x.b).len == 0;
                // Elsewhere members may have values of their own.
                if (!u.options.c) break :blk false;
                for (u.list(x.b)) |k| if (k != none and !m.isZero(k)) break :blk false;
                break :blk true;
            },
            .null_ptr => u.options.c,
            .cast => u.options.c and x.category == .prvalue and u.tree(x.a).category == .prvalue and m.isZero(x.a),
            else => false,
        };
    }

    /// What static variable `d` begins with. In C it is never code: what is not constant is an error.
    pub fn startOf(m: *Module, d: u32) Error!Start {
        const s = try m.beginning(d);
        const u = m.u;
        if (s != .dynamic or !u.options.c) return s;
        // Once more, to say what it is.
        const folding = m.p.folding;
        m.p.folding = true;
        defer m.p.folding = folding;
        const x = u.decl(d).*;
        if (wide.isObject(&u.types, x.ty)) _ = try constant_.object(m.p, d) else _ = try constant_.value(m.p, x.init);
        return m.fail(x.loc, "the value of '{s}' is not known before the program runs", x.name);
    }

    fn beginning(m: *Module, d: u32) Error!Start {
        const u = m.u;
        const x = u.decl(d).*;
        if (x.init == none or m.isZero(x.init)) return .zero;
        const is_object = wide.isObject(&u.types, x.ty);
        if (is_object and x.x != none) return .{ .object = x.x };
        // What makes a constant too large, or is not constant, is code.
        const size = if (is_object) (try layout.sizeOf(u, x.ty, x.loc)).size else 0;
        if (size > static_data.limit and (u.options.c or try number_table.isData(m.p, x.init))) return .tree;
        if (is_object and u.tree(x.init).op == .bytes) return .tree;
        if (size > 1 << 20) return .dynamic;
        const mark = .{ u.objects.len, u.constants.len };
        const uses = u.site_uses;
        u.log.quiet += 1;
        defer u.log.quiet -= 1;
        const folding = m.p.folding;
        m.p.folding = true;
        defer m.p.folding = folding;
        if (is_object) {
            const o = constant_.object(m.p, d) catch {
                // The objects of site.sig stay.
                if (u.site_uses == uses) {
                    u.objects.len = mark[0];
                    u.constants.len = mark[1];
                }
                return .dynamic;
            };
            const y = u.objects.at(o).*;
            for (u.constants.items[y.first..][0..y.n]) |c| {
                if (c.set and try m.isElsewhere(c.value)) return .dynamic;
                // The linker writes whole words.
                if (c.set and c.is_bits and c.value == .address) return .dynamic;
            }
            return .{ .object = o };
        }
        const v = constant_.value(m.p, x.init) catch return .dynamic;
        if (v == .nothing or (v == .address and v.address.base == .local)) return .dynamic;
        if (try m.isElsewhere(v)) return .dynamic;
        return .{ .value = v };
    }
    /// Whether it is the address of a variable in a DLL, which only the running program knows.
    fn isElsewhere(m: *Module, v: constant_.Value) Error!bool {
        const u = m.u;
        if (u.target.os != .windows or v != .address or v.address.base != .decl) return false;
        const d = v.address.x;
        return u.decl(d).kind == .variable and !lower.isAutomatic(u, d) and m.isImported(try m.variableOf(d));
    }

    fn data(m: *Module, g: *Global, backend: anytype) Error!void {
        const u = m.u;
        switch (g.what) {
            .vtable, .vtt, .construction, .type_info, .type_name => return if (u.target.msvc()) ms_tables.write(m, g, backend) else tables.write(m, g, backend),
            .vftable, .vbtable, .locator, .hierarchy, .base_array, .base_descriptor, .handler, .throw_info, .catchables, .catchable => return ms_tables.write(m, g, backend),
            .record => return records_.write(m, g, backend),
            .noop_frame => {
                const f = try m.noopFunction();
                try m.need(f);
                const w = m.wordSize();
                const zeros: [16]u8 = @splat(0);
                return backend.object(m, &Object{ .g = g, .link = g.link, .size = 2 * w, .kind = .relro, .alignment = w, .bytes = zeros[0 .. 2 * w], .relocs = &.{ .{ .at = 0, .link = f.link, .add = 0 }, .{ .at = w, .link = f.link, .add = 0 } } });
            },
            else => {},
        }
        const loc = if (g.decl != none) u.decl(g.decl).loc else 0;
        const z = if (u.types.isRef(g.ty)) types.Types.Size{ .size = 8, .alignment = 8 } else try layout.sizeOf(u, g.ty, loc);
        var x: Object = .{
            .g = g,
            .link = g.link,
            .size = z.size,
            .kind = .bss,
            .alignment = @max(g.alignment, z.alignment),
            .thread_local = g.thread_local and m.hasThreads(),
        };
        var from: Start = .zero;
        switch (g.what) {
            .variable => {
                from = try m.startOf(g.decl);
                const local = m.isOfFunction(g.decl);
                const ends = lower.hasDestructor(u, g.ty);
                const lively = (from == .dynamic or ends) and !local;
                if (g.thread_local and u.target.msvc()) {
                    if (lively) {
                        m.has_threads = true;
                        try m.beginWith(g, true, backend);
                    }
                } else if (g.thread_local) {
                    if (g.binding == .external or g.binding == .weak) {
                        // Other files use these.
                        if (m.format == .macho) {
                            if (!local and !u.decl(g.decl).flags.constinit) try m.need(try m.threadWrapper(g.decl));
                        } else if (lively) try m.need(try m.threadInit(g.decl));
                    }
                    // Those that every file may have begin on their own.
                    if (lively and g.binding != .once) {
                        _ = try m.threads.add(g.decl);
                        try m.need(try m.initializerOf(g.decl));
                    }
                } else if (lively and g.binding == .once and u.target.msvc()) {
                    // Whoever has the variable that the linker keeps begins it.
                    try m.beginWith(g, false, backend);
                } else if (lively) {
                    _ = try m.starting.add(g.decl);
                    // Now, not when the list is made: it may need more variables that start.
                    try m.need(try m.initializerOf(g.decl));
                }
            },
            .object => from = .{ .object = g.n },
            else => {},
        }
        // What stands behind it: `Linkage.tail`.
        const tail: u32 = if (g.what == .variable) (if (u.linkageOf(g.decl)) |k| k.tail else none) else none;
        var behind: Start = .zero;
        var behind_at: u64 = 0;
        if (tail != none) {
            const fields = u.fieldsOf(u.classType(u.types.cvOf(g.ty)).?);
            behind_at = u.fieldOf(fields[fields.len - 1]).offset;
            behind = try m.startOf(tail);
            if (behind == .dynamic or from == .dynamic) return m.fail(loc, "the values for an array member without a length are not constant", none);
            x.size = @max(x.size, behind_at + (try layout.sizeOf(u, u.decl(tail).ty, loc)).size);
        }
        if ((from == .zero and behind == .zero) or from == .dynamic) {
            // Where the program says the section, and in the kernel, what is only read stands with the others.
            if (from == .zero and (g.section != null or m.inKernel()) and m.isFixed(g)) x.kind = .rodata;
            return backend.object(m, &x);
        }
        if (from == .tree and behind == .zero) if (try static_data.numbers(m, u.decl(g.decl).init, x.size, loc)) |w| {
            x.bytes = w.bytes;
            x.width = w.width;
            x.fill = w.fill;
            x.stays = true;
            x.kind = if (m.isFixed(g)) .rodata else .data;
            return backend.object(m, &x);
        };
        var small: base.Arena = .{ .mem = m.mem };
        x.stays = x.size > m.mem.len / 4 or (m.large != null and x.size >= least_block);
        const s = if (x.stays) m.arena else &small;
        const bytes = try s.fill(u8, @intCast(x.size), 0);
        // Every word may be an address.
        const more: u64 = if (behind == .object) u.objects.at(behind.object).n else 0;
        const most = more + x.size / m.wordSize() + 2 + (if (from == .object) u.objects.at(from.object).n else 0);
        // A table of numbers has none.
        var relocs: base.List(Reloc) = try .init(s, @intCast(@min(most, (s.mem.len - s.pos) / 2 / @sizeOf(Reloc))));
        switch (from) {
            .value => |v| {
                try m.writeCell(bytes, &relocs, &.{ .value = v, .at = 0, .bits = @intCast(x.size * 8), .ty = g.ty.bare(), .set = true }, loc);
            },
            .object => |o| {
                const y = u.objects.at(o).*;
                for (0..y.n) |k| {
                    const c = u.constants.at(y.first + @as(u32, @intCast(k))).*;
                    if (c.set and c.value != .nothing) try m.writeCell(bytes, &relocs, &c, loc);
                }
                try tables.pointersIn(m, &relocs, u.constants.items[y.first..][0..y.n], g.ty, 0, loc);
            },
            .tree => try static_data.write(m, bytes, &relocs, u.decl(g.decl).init, g.ty, 0, loc),
            else => {},
        }
        if (behind == .tree) try static_data.write(m, bytes, &relocs, u.decl(tail).init, u.decl(tail).ty, behind_at, loc);
        if (behind == .object) {
            const y = u.objects.at(behind.object).*;
            for (0..y.n) |k| {
                var c = u.constants.at(y.first + @as(u32, @intCast(k))).*;
                c.at += behind_at * 8;
                if (c.set and c.value != .nothing) try m.writeCell(bytes, &relocs, &c, loc);
            }
        }
        std.mem.sort(Reloc, relocs.slice(), {}, Reloc.before);
        x.bytes = bytes;
        x.relocs = relocs.slice();
        x.kind = if (!m.isFixed(g)) .data else if (x.relocs.len != 0) .relro else .rodata;
        return backend.object(m, &x);
    }

    fn inKernel(m: *const Module) bool {
        return if (m.cpu) |c| c.kernel else false;
    }
    /// Whether nothing changes the variable once the program runs.
    fn isFixed(m: *const Module, g: *const Global) bool {
        const u = m.u;
        const cv = u.types.cvOf(g.ty);
        return g.what == .object or u.types.isRef(g.ty) or (cv.is_const and (!cv.is_volatile or m.inKernel()) and !m.hasMutable(cv) and !lower.hasDestructor(u, g.ty));
    }

    /// Has the function that starts variable `g` called on its own: before `main` or by every thread.
    fn beginWith(m: *Module, g: *const Global, each_thread: bool, backend: anytype) Error!void {
        const f = try m.initializerOf(g.decl);
        try m.need(f);
        const zeros: [8]u8 = @splat(0);
        const size = m.wordSize();
        try backend.object(m, &Object{ .g = null, .link = "", .size = size, .kind = .init, .alignment = size, .bytes = zeros[0..size], .relocs = &.{.{ .at = 0, .link = f.link, .add = 0 }}, .with = if (g.binding == .once) g.link else "", .each_thread = each_thread, .priority = if (each_thread) 65535 else m.priorityOf(g.decl) });
    }

    fn hasMutable(m: *const Module, ty: Type) bool {
        const u = m.u;
        const c = u.classType(u.types.cvOf(ty)) orelse return false;
        for (u.basesOf(c)) |b| if (m.hasMutable(b.ty)) return true;
        for (u.fieldsOf(c)) |f| if (u.decl(f).flags.mutable or m.hasMutable(u.decl(f).ty)) return true;
        return false;
    }

    /// High byte first, bits count from the highest one of the first byte.
    fn writeBits(big: bool, bytes: []u8, at: u64, bits: u32, v: u128) void {
        for (0..@min(bits, 128)) |k| {
            const i = if (big) at + bits - 1 - k else at + k;
            const mask = if (big) @as(u8, 0x80) >> @intCast(i % 8) else @as(u8, 1) << @intCast(i % 8);
            const b = &bytes[@intCast(i / 8)];
            if ((v >> @intCast(k)) & 1 != 0) b.* |= mask else b.* &= ~mask;
        }
    }

    /// Whether the first bit of the fraction says that a NaN is signaling: `Options.mips_nan2008`.
    pub fn oldNans(m: *const Module) bool {
        return m.arch.isMips() and !m.o.mips_nan2008;
    }
    /// The bytes of a floating point number of type `ty`; at least 16.
    pub fn realBytes(m: *const Module, to: []u8, ty: Type, v: f128) void {
        const bits: u32 = switch (m.u.types.kind(ty)) {
            .bf16, .fp16, .float16 => 16,
            .float => 32,
            .double => 8 * m.u.target.doubleSize(),
            .ldouble => m.u.target.longDoubleBits(),
            else => 128,
        };
        var x: u128 = switch (bits) {
            16 => @as(u16, @bitCast(@as(f16, @floatCast(v)))),
            32 => @as(u32, @bitCast(@as(f32, @floatCast(v)))),
            64 => @as(u64, @bitCast(@as(f64, @floatCast(v)))),
            80 => @as(u80, @bitCast(@as(f80, @floatCast(v)))),
            else => if (bits == 128 and m.u.types.kind(ty) == .ldouble and m.u.target.twoDoubles()) twin.bitsOf(v, m.u.target.isBig()) else @bitCast(v),
        };
        if (m.oldNans() and std.math.isNan(v) and bits >= 32) {
            const quiet: u7 = switch (bits) {
                32 => 22,
                64 => 51,
                else => 111,
            };
            x = (x & ~(@as(u128, 1) << quiet)) | (@as(u128, 1) << (quiet - 1));
        }
        var b: [16]u8 = undefined;
        std.mem.writeInt(u128, &b, x, .little);
        const n = @min(to.len, 16);
        @memcpy(to[0..n], b[0..n]);
    }
    /// The same for memory: as the processor wants to read it. `to` is as long as the type.
    fn realInMemory(m: *const Module, to: []u8, ty: Type, v: f128) void {
        m.realBytes(to, ty, v);
        m.ordered(to);
    }
    /// Turns the bytes of a floating point number, the lowest one first, into those of memory.
    pub fn ordered(m: *const Module, b: []u8) void {
        if (!m.u.target.isBig()) return;
        // The 68881's number of 80 bits: the exponent, a gap of 16 bits, the fraction.
        if (b.len == 12) {
            const x = b[0..12].*;
            b[0..4].* = .{ x[9], x[8], 0, 0 };
            for (b[4..12], 0..) |*to, k| to.* = x[7 - k];
        } else std.mem.reverse(u8, b);
    }

    pub fn writeCell(m: *Module, bytes: []u8, relocs: *base.List(Reloc), c: *const constant_.Cell, loc: u32) Error!void {
        const u = m.u;
        const first: usize = @intCast(c.at / 8);
        const ty = u.types.unatomic(c.ty);
        switch (c.value) {
            .nothing => {},
            .int => |v| writeBits(m.u.target.isBig(), bytes, c.at, c.bits, @bitCast(v)),
            .real => |v| m.realInMemory(bytes[first..][0..@min(16, c.bits / 8)], ty, v),
            .address => |a| {
                const to = bytes[first..];
                const n = m.wordSize();
                if (u.types.kind(ty) == .other_pointer) return m.writeWord(to[0 .. c.bits / 8], a.offset);
                if (u.types.kind(ty) == .member_ptr and u.target.msvc()) return ms_member.write(m, bytes, relocs, first, ty, if (a.isNull()) none else a.x, loc);
                if (u.types.kind(ty) == .member_ptr) {
                    const w = try m.memberPointer(ty, if (a.isNull()) none else a.x, loc);
                    if (w.sym) |g| {
                        _ = try relocs.add(.{ .at = first, .link = g.link, .add = 0 });
                        m.writeWord(to[n..][0..n], w.offset);
                    } else if (w.slot) |k| {
                        m.writeWord(to[0..n], k);
                        m.writeWord(to[n..][0..n], w.offset);
                    } else m.writeWord(to[0..n], w.offset);
                    return;
                }
                if (a.isNull()) return m.writeWord(to[0..n], a.offset);
                _ = try relocs.add(.{ .at = first, .link = try m.linkOf(a, loc), .add = a.offset });
            },
        }
    }

    /// The low bytes of `x`.
    pub fn writeWord(m: *const Module, to: []u8, x: i64) void {
        var b: [8]u8 = undefined;
        if (m.u.target.isBig()) {
            std.mem.writeInt(i64, &b, x, .big);
            @memcpy(to, b[8 - to.len ..]);
        } else {
            std.mem.writeInt(i64, &b, x, .little);
            @memcpy(to, b[0..to.len]);
        }
    }

    pub const MemberPointer = struct {
        /// Of a function: its address goes first, `offset` follows. Else `offset` is all.
        sym: ?*Global = null,
        /// Of a virtual one: where it is in the vtable, instead of the address.
        slot: ?i64 = null,
        offset: i64,
    };

    /// A pointer to member of type `ty`, to field or function `d`; none: null.
    pub fn memberPointer(m: *Module, ty: Type, d: u32, loc: u32) Error!MemberPointer {
        const u = m.u;
        const is_function = u.types.kind(u.types.node(ty).a) == .func;
        if (d == none) return .{ .offset = @as(i64, if (is_function) 0 else -1) };
        const from = u.classType(u.types.memberClass(ty)) orelse return m.fail(loc, "a pointer to a member of this type is not supported yet", none);
        const off = try lower.baseOffset(u, from, u.memberOf(d).?, loc);
        if (is_function) {
            if (u.funcOf(d).virtual) {
                // On ARM functions may begin at odd addresses: there the other half says that it is virtual.
                const n = @as(i64, m.wordSize()) * try vtable.slotOf(m.p, d);
                return if (u.target.armMembers()) .{ .slot = n, .offset = 2 * off + 1 } else .{ .slot = n + 1, .offset = off };
            }
            const g = try m.functionOf(d, .plain);
            try m.need(g);
            return .{ .sym = g, .offset = if (u.target.armMembers()) 2 * off else off };
        }
        try layout.layOut(u, u.memberOf(d).?);
        return .{ .offset = off + @as(i64, @intCast(u.fieldOf(d).offset)) };
    }

    /// The name of what an address in a constant is counted from.
    pub fn linkOf(m: *Module, a: constant_.Address, loc: u32) Error![]const u8 {
        const u = m.u;
        switch (a.base) {
            .decl => {
                const g = if (u.decl(a.x).kind == .function) (if (m.isLambdaCall(a.x)) try m.invokerOf(a.x, m.usualWay(a.x)) else try m.functionOf(a.x, .plain)) else try m.staticOf(a.x);
                if (g.thread_local) return m.fail(loc, "the address of a thread_local variable is no constant", none);
                if (m.isImported(g)) return m.fail(loc, "the address of a variable of a DLL is no constant", none);
                try m.need(g);
                return if (g.body.len != 0) g.entry else g.link;
            },
            .string => return m.syms.at(try m.string(a.x)).link,
            .type_info => {
                const g = try tables.infoOf(m, .of(a.x));
                try m.need(g);
                return g.link;
            },
            .object => {
                const g = try m.objectOf(a.x);
                try m.need(g);
                return g.link;
            },
            .record => {
                const g = try m.recordOf(a.x);
                try m.need(g);
                return g.link;
            },
            else => return m.fail(loc, "the address of a temporary object here is not supported yet", none),
        }
    }
    /// A variable that a constant points to; one of a function that is constant is kept as an object.
    fn staticOf(m: *Module, d: u32) Error!*Global {
        if (lower.isAutomatic(m.u, d)) return m.objectOf(try constant_.object(m.p, d));
        return m.variableOf(d);
    }
    fn usualWay(m: *const Module, d: u32) types.Convention {
        const way = m.u.types.funcInfo(m.u.decl(d).ty).convention;
        return if (way == .cdecl) .usual else way;
    }
    fn isLambdaCall(m: *const Module, d: u32) bool {
        const c = m.u.memberOf(d) orelse return false;
        return m.u.classOf(c).lambda and m.u.funcOf(d).role == .operator and !m.u.decl(d).flags.static;
    }

    /// Bytes that never change, by their value.
    pub fn constant(m: *Module, bytes: []const u8, alignment: u32) Error!u32 {
        const y = try m.u.symbols.intern(bytes);
        const key = (@as(u64, alignment) << 32) | y;
        if (m.constants.get(key)) |s| return s;
        const link = try m.localLabel("C");
        _ = try m.pool.add(.{ .link = link, .bytes = m.u.text(y), .alignment = alignment });
        const s = try m.symNamed(link, false);
        try m.constants.put(key, s);
        return s;
    }
    /// The symbol of the first `size` bytes of the array of numbers `e`, a tree `bytes` without a tail of its own.
    pub fn numbers(m: *Module, e: u32, size: u64) Error!u32 {
        const u = m.u;
        const x = u.tree(e).*;
        const key = (@as(u64, 1) << 63) | (@as(u64, e) << 1) | @intFromBool(size > x.b);
        if (m.constants.get(key)) |s| return s;
        const alignment = (try layout.sizeOf(u, number_table.elementOf(u, x.ty), x.loc)).alignment;
        var bytes: []const u8 = u.strings.items[x.a..][0..@intCast(@min(size, x.b))];
        if (size > x.b) {
            // With the zeros behind them.
            if (size > std.math.maxInt(u32)) return error.NoSpace;
            const to = u.strings.items[try u.strings.grow(@intCast(size))..][0..@intCast(size)];
            @memcpy(to[0..x.b], u.strings.items[x.a..][0..x.b]);
            @memset(to[x.b..], 0);
            bytes = to;
        }
        const link = try m.localLabel("C");
        _ = try m.pool.add(.{ .link = link, .bytes = bytes, .alignment = alignment });
        const s = try m.symNamed(link, false);
        try m.constants.put(key, s);
        return s;
    }
    /// The label of a word with the address of `link`. It is written at the end of the file.
    pub fn wordFor(m: *Module, link: []const u8) Error![]const u8 {
        const y = try m.u.symbols.intern(link);
        if (m.word_index.get(y)) |i| return m.words.at(i).label;
        const label = try m.localLabel("W");
        try m.word_index.put(y, try m.words.add(.{ .label = label, .link = m.u.text(y) }));
        return label;
    }
    /// The symbol of the string literal `e`, with its zero.
    pub fn string(m: *Module, e: u32) Error!u32 {
        const u = m.u;
        const x = u.tree(e).*;
        const size = literal.unitSize(@fromBackingInt(x.sub), u.target.wcharSize());
        const mark = u.strings.len;
        defer u.strings.len = mark;
        const at = try u.strings.grow(x.b + size);
        const s = u.strings.items[at..][0 .. x.b + size];
        @memcpy(s[0..x.b], u.strings.items[x.a..][0..x.b]);
        @memset(s[x.b..], 0);
        // The front end keeps characters with the lowest byte first.
        if (m.u.target.isBig() and size > 1) {
            var k: usize = 0;
            while (k + size <= s.len) : (k += size) std.mem.reverse(u8, s[k..][0..size]);
        }
        return m.constant(s, size);
    }

    // ---- for the assembler ----

    /// Whether a directive says it. WebAssembly has no name for `protected`, which hides nothing.
    fn isShown(m: *const Module, v: unit.Visibility) bool {
        return v != .default and v != .none and !(v == .protected and m.arch.isWasm());
    }

    /// Global or local, weak, hidden.
    pub fn linkage(m: *Module, g: *const Global, name: []const u8) Error!void {
        if (g.isLocal()) return;
        const weak = g.binding == .weak or g.binding == .once;
        switch (m.format) {
            .elf => {
                try m.print("\t.{s} {s}\n", .{ if (weak) "weak" else "globl", name });
                if (m.isShown(g.visibility)) try m.print("\t.{s} {s}\n", .{ @tagName(g.visibility), name });
            },
            .macho => {
                try m.print("\t.globl {s}\n", .{name});
                if (weak) try m.print("\t.weak_definition {s}\n", .{name});
                if (g.visibility == .hidden) try m.print("\t.private_extern {s}\n", .{name});
                if (g.used) try m.print("\t.no_dead_strip {s}\n", .{name});
            },
            .coff => {
                try m.print("\t.{s} {s}\n", .{ if (g.binding == .weak) "weak" else "globl", name });
                // GNU's linker puts the underscore there itself.
                const seen = if (m.isPrefixed() and !m.u.target.msvc() and g.link[0] == '_') g.link[1..] else g.link;
                if (g.dllexport) try m.print("\t.section .drectve,\"yn\"\n\t.ascii \" -export:{s}{s}\"\n", .{ seen, if (g.kind == .variable) ",data" else "" });
            },
        }
    }

    /// The section a definition goes to. What every file may have goes to one that the linker
    /// keeps once.
    pub fn section(m: *Module, name: []const u8, kind: enum { text, data, rodata, relro, bss, tdata, tbss }, separate: bool, link: []const u8) Error!void {
        const once = m.now != null and m.now.?.selectany and std.mem.eql(u8, m.now.?.link, link);
        switch (m.format) {
            .elf => {
                const flags: []const u8, const ty: []const u8 = switch (kind) {
                    .text => .{ "ax", "progbits" },
                    .data, .relro => .{ "aw", "progbits" },
                    .rodata => .{ "a", "progbits" },
                    .bss => .{ "aw", "nobits" },
                    .tdata => .{ "awT", "progbits" },
                    .tbss => .{ "awT", "nobits" },
                };
                const of = if (name.len != 0) name else switch (kind) {
                    .text => ".text",
                    .data => ".data",
                    .relro => ".data.rel.ro",
                    .rodata => ".rodata",
                    .bss => ".bss",
                    .tdata => ".tdata",
                    .tbss => ".tbss",
                };
                const whole = if ((separate or once) and name.len == 0) try m.fmtText("{s}.{s}", .{ of, link }) else of;
                if (once) {
                    try m.print("\t.section {s},\"{s}G\",{c}{s},{s},comdat\n", .{ try m.quoted(whole), flags, m.sigil(), ty, try m.quoted(link) });
                } else try m.print("\t.section {s},\"{s}\",{c}{s}\n", .{ try m.quoted(whole), flags, m.sigil(), ty });
            },
            .macho => {
                if (name.len != 0) return m.print("\t.section {s}\n", .{name});
                try m.print("\t.section {s}\n", .{switch (kind) {
                    .text => "__TEXT,__text,regular,pure_instructions",
                    .data => "__DATA,__data",
                    .rodata => "__TEXT,__const",
                    .relro => "__DATA,__const",
                    .bss => "__DATA,__bss,zerofill",
                    .tdata => "__DATA,__thread_data,thread_local_regular",
                    .tbss => "__DATA,__thread_bss,thread_local_zerofill",
                }});
            },
            .coff => {
                const flags = switch (kind) {
                    .text => "xr",
                    .data => "dw",
                    .rodata, .relro => "dr",
                    .bss => "bw",
                    .tdata, .tbss => "dw",
                };
                const of = if (name.len != 0) name else switch (kind) {
                    .text => ".text",
                    .data => ".data",
                    .rodata, .relro => ".rdata",
                    .bss => ".bss",
                    .tdata, .tbss => ".tls$",
                };
                if (once) {
                    // The names Visual C++ makes are long and say nothing here. Of tables with and
                    // without type information the first are larger.
                    const ms = m.u.target.msvc();
                    const whole = if (!ms) try m.fmtText("{s}${s}", .{ of, link }) else if (name.len == 0 and kind == .text) ".text$mn" else of;
                    try m.print("\t.section {s},\"{s}\",{s},{s}\n", .{ try m.quoted(whole), flags, if (m.now.?.what == .vftable) "largest" else "discard", try m.quoted(link) });
                } else if (separate and name.len == 0 and kind != .tdata and kind != .tbss) {
                    // Only a section with a name that decides over it can be left out or merged by a linker.
                    const whole = if (m.u.target.msvc()) of else try m.fmtText("{s}${s}", .{ of, link });
                    try m.print("\t.section {s},\"{s}\",one_only,{s}\n", .{ try m.quoted(whole), flags, try m.quoted(link) });
                } else try m.print("\t.section {s},\"{s}\"\n", .{ try m.quoted(of), flags });
            },
        }
    }

    pub fn alignTo(m: *Module, alignment: u32) Error!void {
        if (alignment > 1) try m.print("\t.p2align {d}\n", .{std.math.log2_int(u32, alignment)});
    }

    /// Static data as text.
    pub fn writeObject(m: *Module, x: *const Object) Error!void {
        if (x.kind == .init or x.kind == .fini) {
            const first = x.kind == .init;
            if (m.arch.isWasm()) return m.beforeMain(x);
            if (m.arch == .avr or m.arch.isBpf()) return m.fail(0, "constructor and destructor functions, and variables that need code before 'main', are not supported on this processor", none);
            const plain = x.priority == 65535;
            switch (m.format) {
                .elf => {
                    const name = if (first) "init_array" else "fini_array";
                    if (plain) try m.print("\t.section .{s},\"aw\",{c}{s}\n", .{ name, m.sigil(), name }) else try m.print("\t.section .{s}.{d:0>5},\"aw\",{c}{s}\n", .{ name, x.priority, m.sigil(), name });
                },
                .macho => {
                    // `registerEnds` made those before this.
                    if (!first) return error.Unsupported;
                    try m.print("\t.section __DATA,__mod_init_func,mod_init_funcs\n", .{});
                },
                .coff => if (m.u.target.msvc()) try m.startSection(x) else {
                    const name = if (first) ".ctors" else ".dtors";
                    // These are walked from the end.
                    if (plain) try m.print("\t.section {s},\"dw\"\n", .{name}) else try m.print("\t.section {s}.{d:0>5},\"dw\"\n", .{ name, 65535 - x.priority });
                },
            }
            try m.alignTo(m.wordSize());
            return m.writeData(x);
        }
        const name = try m.quoted(x.link);
        const zero = x.bytes.len == 0 and x.width == 0;
        if (x.thread_local and m.arch.isBpf()) return m.fail(if (x.g) |g| (if (g.decl != none) m.u.decl(g.decl).loc else 0) else 0, "thread-local variables are not supported on this processor", none);
        if (x.thread_local and m.format == .macho) {
            // The name is that of a descriptor.
            const from = try m.quoted(try m.fmtText("{s}$tlv$init", .{x.link}));
            try m.section("", if (zero) .tbss else .tdata, false, "");
            try m.alignTo(x.alignment);
            try m.print("{s}:\n", .{from});
            try m.writeData(x);
            try m.print("\t.section __DATA,__thread_vars,thread_local_variables\n", .{});
            if (x.g) |g| try m.linkage(g, name);
            return m.print("\t.p2align 3\n{s}:\n\t.quad __tlv_bootstrap\n\t.quad 0\n\t.quad {s}\n", .{ name, from });
        }
        if (x.thread_local and m.o.emulated_tls) return m.writeEmulated(x, name, zero);
        if (x.g) |g| if (m.isCommon(x, g)) {
            if (m.format == .elf and m.isShown(g.visibility)) try m.print("\t.{s} {s}\n", .{ @tagName(g.visibility), name });
            // COFF gives the alignment as a power of two.
            return m.print("\t.comm {s}, {d}, {d}\n", .{ name, @max(x.size, 1), if (m.format == .coff) std.math.log2_int(u32, @max(x.alignment, 1)) else @max(x.alignment, 1) });
        };
        if (x.g) |g| try m.linkage(g, name);
        try m.section(if (x.g) |g| g.section orelse "" else "", if (x.thread_local) (if (zero and m.format != .coff) .tbss else .tdata) else switch (x.kind) {
            .data, .init, .fini => .data,
            .rodata => .rodata,
            .relro => .relro,
            // Of the sections that a program names only some take no room in the file.
            .bss => if (m.format == .elf and x.g != null and !takesNothing(x.g.?.section orelse ".bss")) .data else .bss,
        }, m.o.data_sections and x.g != null, x.link);
        // z/Architecture finds an address by its distance in halves: nothing may begin between two.
        try m.alignTo(if (m.arch == .s390x) @max(2, x.alignment) else x.alignment);
        if (m.format == .elf and x.g != null) {
            try m.print("\t.type {s},{c}{s}\n\t.size {s}, {d}\n", .{ name, m.sigil(), if (m.isTls(x)) "tls_object" else "object", name, x.size });
        }
        if (x.front != 0) {
            try m.writeRange(x, 0, x.front);
            try m.print("{s}:\n", .{name});
            return m.writeRange(x, x.front, x.bytes.len);
        }
        try m.print("{s}:\n", .{name});
        // Mach-O cuts sections at symbols, so two names must not share an address. Elsewhere such an
        // object takes nothing, as programs expect that put the ends of a table into its section.
        if (x.size == 0 and m.format == .macho) return m.print("\t.zero 1\n", .{});
        try m.writeData(x);
    }
    fn takesNothing(name: []const u8) bool {
        for ([_][]const u8{ ".bss", ".sbss", ".tbss", ".lbss", ".dynbss", ".noinit" }) |x| if (std.mem.startsWith(u8, name, x)) return true;
        return false;
    }
    /// Whether the linker makes `x`, once for all files that have it: a variable of C without a value.
    fn isCommon(m: *const Module, x: *const Object, g: *const Global) bool {
        if (g.what != .variable or g.binding != .external or x.thread_local or g.section != null or x.bytes.len != 0 or x.width != 0) return false;
        if (!m.u.options.c or m.format == .macho or m.arch.isWasm() or m.u.decl(g.decl).init != none) return false;
        const own_word = if (m.u.linkageOf(g.decl)) |k| k.common else null;
        return own_word orelse m.o.common;
    }
    /// What `__emutls_get_address` wants to know, and before it what the variable begins with.
    fn writeEmulated(m: *Module, x: *const Object, name: []const u8, zero: bool) Error!void {
        const section_name = if (x.g) |g| g.section orelse "" else "";
        const separate = m.o.data_sections and x.g != null;
        const from = try m.quoted(try m.fmtText("__emutls_t.{s}", .{x.link[emulated_prefix.len..]}));
        if (!zero) {
            try m.section(section_name, if (x.relocs.len != 0) .relro else .rodata, separate, x.link);
            try m.alignTo(x.alignment);
            if (m.format == .elf) try m.print("\t.type {s},{c}object\n\t.size {s}, {d}\n", .{ from, m.sigil(), from, x.size });
            try m.print("{s}:\n", .{from});
            try m.writeData(x);
        }
        if (x.g) |g| try m.linkage(g, name);
        const word = m.wordName();
        try m.section("", .data, separate, x.link);
        try m.alignTo(m.wordSize());
        if (m.format == .elf) try m.print("\t.type {s},{c}object\n\t.size {s}, {d}\n", .{ name, m.sigil(), name, 4 * m.wordSize() });
        return m.print("{s}:\n\t{s} {d}\n\t{s} {d}\n\t{s} 0\n\t{s} {s}\n", .{ name, word, x.size, word, @max(1, x.alignment), word, word, if (zero) "0" else from });
    }
    /// WebAssembly knows only functions for the start. One for the end becomes one that asks the
    /// library to call it then.
    fn beforeMain(m: *Module, x: *const Object) Error!void {
        const link = x.relocs[0].link;
        var name = try m.quoted(link);
        if (x.kind == .fini) {
            const at_end = try m.quoted(try m.fmtText("{s}.at_end", .{link}));
            const start_link = try m.fmtText("{s}.at_start", .{link});
            const at_start = try m.quoted(start_link);
            const ask = m.syms.at(try m.library("__cxa_atexit")).text;
            const address = wasm_calls.addressVal(m);
            const a = @tagName(address);
            try wasm_calls.library(m, ask, &.{ address, address, address }, .i32);
            try m.section("", .text, m.o.function_sections, start_link);
            try m.print("\t.type {s},@function\n{s}:\n\t.functype {s} ({s}) -> ()\n\tcall {s}\n\tend_function\n", .{ at_end, at_end, at_end, a, name });
            try m.print("\t.hidden __dso_handle\n\t.type {s},@function\n{s}:\n\t.functype {s} () -> ()\n\t{s}.const {s}\n\t{s}.const 0\n\t{s}.const __dso_handle\n\tcall {s}\n\tdrop\n\tend_function\n", .{ at_start, at_start, at_start, a, at_end, a, a, ask });
            name = at_start;
        }
        if (x.priority == 65535) try m.print("\t.section .init_array,\"aw\",@init_array\n", .{}) else try m.print("\t.section .init_array.{d:0>5},\"aw\",@init_array\n", .{x.priority});
        try m.alignTo(m.wordSize());
        return m.print("\t{s} {s}\n", .{ m.wordName(), name });
    }
    fn writeData(m: *Module, x: *const Object) Error!void {
        try m.writeRange(x, 0, x.bytes.len);
        const others = x.size -| x.bytes.len;
        if (others == 0) return;
        if (x.width == 0) return m.print("\t.zero {d}\n", .{others});
        return m.print("\t.fill {d}, {d}, 0x{x}\n", .{ others / x.width, x.width, x.fill });
    }
    /// Visual C++: the linker sorts these by what is behind the `$`, and the library calls all.
    fn startSection(m: *Module, x: *const Object) Error!void {
        const p = x.priority;
        const kind: []const u8 = if (x.each_thread) "D" else if (x.kind == .init) "C" else "T";
        const usual: []const u8 = if (x.kind == .init) "U" else "X";
        const name = if (p == 65535)
            try m.fmtText(".CRT$X{s}{s}", .{ kind, usual })
        else if (p == 200 or p == 400)
            try m.fmtText(".CRT$X{s}{s}", .{ kind, if (p == 200) "C" else "L" })
        else
            try m.fmtText(".CRT$X{s}{s}{d:0>5}", .{ kind, if (p < 200) "A" else if (p < 400) "C" else "T", p });
        if (x.with.len == 0) return m.print("\t.section {s},\"dr\"\n", .{try m.quoted(name)});
        return m.print("\t.section {s},\"dr\",associative,{s}\n", .{ try m.quoted(name), try m.quoted(x.with) });
    }
    /// The bytes and addresses from `from` to before `end`.
    fn writeRange(m: *Module, x: *const Object, from: usize, end: usize) Error!void {
        var at: usize = from;
        for (x.relocs) |r| {
            const to: usize = @intCast(r.at);
            if (to < from or to >= end) continue;
            try m.writePart(x, at, to);
            const name = try m.quoted(r.link);
            if (r.short) {
                try m.print("\t.long {s}{s}\n", .{ name, if (m.wordSize() == 8) "@IMGREL" else "" });
                at = to + 4;
                continue;
            }
            const word = m.wordName();
            if (try m.isCode(r.link)) {
                if (r.add != 0) return m.fail(0, "an address inside of a function is not supported in data on this processor", none);
                try m.print("\t{s} gs({s})\n", .{ word, name });
            } else if (r.add == 0) try m.print("\t{s} {s}\n", .{ word, name }) else if (r.add > 0) try m.print("\t{s} {s}+{d}\n", .{ word, name, r.add }) else try m.print("\t{s} {s}-{d}\n", .{ word, name, @abs(r.add) });
            at = to + m.wordSize();
        }
        return m.writePart(x, at, end);
    }
    fn writePart(m: *Module, x: *const Object, from: usize, end: usize) Error!void {
        if (x.stays and end - from >= least_block) if (m.large) |l| if (l.len < l.items.len) {
            const n = try l.add(x.bytes[from..end]);
            return m.print("\t.incbin \"<{d}>\"\n", .{n});
        };
        return m.writeBytes(x.bytes[from..end]);
    }
    pub fn writeBytes(m: *Module, bytes: []const u8) Error!void {
        var i: usize = 0;
        while (i < bytes.len) {
            var z = i;
            while (z < bytes.len and bytes[z] == 0) z += 1;
            if (z - i >= 16 or (z == bytes.len and z - i > 1)) {
                try m.print("\t.zero {d}\n", .{z - i});
                i = z;
            } else if (bytes.len - i >= 8) {
                try m.print("\t.quad 0x{x}\n", .{std.mem.readInt(u64, bytes[i..][0..8], if (m.u.target.isBig()) .big else .little)});
                i += 8;
            } else {
                try m.print("\t.byte 0x{x}\n", .{bytes[i]});
                i += 1;
            }
        }
    }

    /// The end of the text.
    pub fn finishText(m: *Module) Error!void {
        if (m.debug) |*x| try x.write(m);
        for (m.globals.slice()) |*g| {
            if (!g.needed) continue;
            const name = try m.quoted(g.link);
            if (g.alias) |to| {
                const loc = m.u.decl(g.decl).loc;
                if (m.format == .macho) return m.fail(loc, "there are no aliases on macOS", none);
                const target = m.links.get(try m.u.symbols.intern(try m.kept(if (m.u.target.msvc()) try m.linkName(to) else to)));
                if (target == null or !m.globals.at(target.?).defined) return m.fail(loc, "the alias '{s}' names nothing that is defined here", m.u.decl(g.decl).name);
                try m.linkage(g, name);
                if (m.format == .elf) try m.print("\t.type {s},{c}{s}\n", .{ name, m.sigil(), if (g.kind == .function) (if (m.u.linkageOf(g.decl).?.ifunc) "gnu_indirect_function" else "function") else if (m.isTls(g)) "tls_object" else "object" });
                if (g.kind == .function) try wasm_calls.declare(m, g, true);
                try m.print("\t.set {s}, {s}\n", .{ name, try m.quoted(m.globals.at(target.?).link) });
            } else if (!g.defined) {
                if (g.binding == .weak) try m.print("\t{s} {s}\n", .{ if (m.format == .macho) ".weak_reference" else ".weak", name });
                if (m.isShown(g.visibility) and m.format == .elf) try m.print("\t.{s} {s}\n", .{ @tagName(g.visibility), name });
                if (g.kind == .function) try wasm_calls.declare(m, g, false);
                if (g.what == .function and m.format == .elf and sve.isMarked(m, m.u.decl(g.decl).ty)) try m.print("\t.variant_pcs {s}\n", .{name});
            }
            if (m.arch.isWasm()) try m.aboutOutside(g, name);
            if (g.defined and (g.what == .function or g.what == .variable)) if (m.u.linkageOf(g.decl)) |k| {
                for (k.versions.list[0..k.versions.len]) |s| try m.print("\t.symver {s}, {s}\n", .{ name, m.u.text(s) });
            };
        }
        switch (m.format) {
            .elf => if (!m.arch.isWasm() and !m.arch.isBpf()) try m.print("\t.section .note.GNU-stack,\"\",{c}progbits\n", .{m.sigil()}),
            .macho => try m.print("\t.subsections_via_symbols\n", .{}),
            .coff => {
                if (m.u.lines) |x| for (x.for_linker.slice()) |s| {
                    try m.print("\t.section .drectve,\"yn\"\n\t.ascii \" ", .{});
                    for (m.u.text(s)) |c| try m.print("{s}{c}", .{ if (c == '"' or c == '\\') "\\" else "", c });
                    try m.print("\"\n", .{});
                };
                for (0..m.syms.len) |i| {
                    const x = m.syms.at(@intCast(i)).*;
                    if (x.kind != .direct or !std.mem.startsWith(u8, x.link, pointer_prefix)) continue;
                    try m.print("\t.section {s},\"dr\",discard,{s}\n\t.globl {s}\n\t.p2align 3\n{s}:\n\t.quad {s}\n", .{
                        try m.quoted(try m.fmtText(".rdata${s}", .{x.link})), x.text, x.text, x.text, try m.quoted(x.link[pointer_prefix.len..]),
                    });
                }
                if (m.has_threads) try m.print("\t.section .drectve,\"yn\"\n\t.ascii \" /INCLUDE:{s}\"\n", .{if (m.arch == .x86) "___dyn_tls_init@12" else "__dyn_tls_init"});
            },
        }
    }

    /// WebAssembly: what the linker wants to know about functions besides.
    fn aboutOutside(m: *Module, g: *const Global, name: []const u8) Error!void {
        if (g.used and g.defined) try m.print("\t.no_dead_strip {s}\n", .{name});
        if (g.what != .function) return;
        if (m.u.linkageOf(g.decl)) |k| inline for (.{ "import_module", "import_name", "export_name" }) |which| {
            const to = @field(k, which);
            if (to != none and g.defined == (which[0] == 'e')) try m.print("\t." ++ which ++ " {s}, \"{s}\"\n", .{ name, m.u.text(to) });
        };
        // Under this name the library looks for a `main` without parameters.
        if (g.defined and m.o.hosted and std.mem.eql(u8, g.link, "main") and m.u.types.params_of(m.u.decl(g.decl).ty).len == 0) try m.print("\t.globl __main_void\n\t.hidden __main_void\n\t.type __main_void,@function\n\t.set __main_void, main\n", .{});
    }

    /// The body of `d`, read if it has not been: `Func.body` is there afterwards.
    pub fn readBody(m: *Module, d: u32) Error!void {
        const f = m.u.funcOf(d);
        if (f.body == none) try stmts.functionBody(m.p, d);
        if (m.u.funcOf(d).body == none) return m.fail(m.u.decl(d).loc, "the body of '{s}' cannot be read", m.u.decl(d).name);
    }

    /// The special member of class `c`, whose code is about to be needed.
    pub fn special(m: *Module, c: u32, which: classes.Which, loc: u32) Error!u32 {
        const f = try classes.special(m.p, c, which);
        if ((f == none or m.u.funcOf(f).deleted) and m.u.decl(c).name == none) return m.fail(loc, "an object of an unnamed class cannot be copied, moved or destroyed", none);
        if (f == none or m.u.funcOf(f).deleted) return m.fail(loc, "an object of class '{s}' cannot be copied, moved or destroyed", m.u.decl(c).name);
        return f;
    }

    /// The constant value of tree `e`, if it has one.
    pub fn tryValue(m: *Module, e: u32) Error!?constant_.Value {
        m.u.log.quiet += 1;
        defer m.u.log.quiet -= 1;
        const v = constant_.value(m.p, e) catch |x| return if (x == error.NoSpace) x else null;
        if (v == .address and v.address.base == .local) return null;
        return v;
    }

    /// The type an enumeration has as a number.
    pub fn valueType(m: *const Module, ty: Type) Type {
        return check.valueType(m.p, ty);
    }
};

test "a table of keys" {
    var mem: [4096]u8 align(16) = undefined;
    var a: base.Arena = .{ .mem = &mem };
    var t: Table = try .init(&a, 20);
    for (0..20) |i| try t.put(i * 0x1_0000_0001, @intCast(i));
    for (0..20) |i| try std.testing.expectEqual(@as(?u32, @intCast(i)), t.get(i * 0x1_0000_0001));
    try std.testing.expectEqual(@as(?u32, null), t.get(5));
    for (0..10) |i| t.remove((19 - i) * 0x1_0000_0001);
    for (0..20) |i| try std.testing.expectEqual(if (i < 10) @as(?u32, @intCast(i)) else null, t.get(i * 0x1_0000_0001));
}
