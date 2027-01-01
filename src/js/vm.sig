//! The engine: all of its state in one `Vm`, so that several can live side by
//! side and any can be stopped. Conversions, calls, errors and the collector's
//! view of what is alive; run.sig has the instructions.
const std = @import("std");
const builtin = @import("builtin");
const heap = @import("heap.sig");
const val = @import("value.sig");
const strings = @import("strings.sig");
const object = @import("object.sig");
const parser = @import("parser.sig");
const compiler = @import("compiler.sig");
const run = @import("run.sig");
const promise = @import("promise.sig");
const bigint = @import("bigint.sig");
const builtins = @import("builtins.sig");
const Value = val.Value;
const Object = val.Object;
const String = val.String;

/// `Throw`: `vm.exception` has the value. `Stop`: the script was ended for
/// time or memory; scripts cannot catch it.
pub const Error = error{ Throw, Stop };

pub const NativeFn = *const fn (vm: *Vm, this: Value, args: []const Value) Error!Value;

const Atoms = struct {
    length: *String,
    prototype: *String,
    name: *String,
    constructor: *String,
    get: *String,
    set: *String,
    has: *String,
    value: *String,
    done: *String,
    next: *String,
    @"return": *String,
    throw: *String,
    this: *String,
    arguments: *String,
    eval: *String,
    undefined: *String,
    @"%new": *String,
    @"%fn": *String,
    @"%home": *String,
    @"%with": *String,
    @"%vars": *String,
    __proto__: *String,
    message: *String,
    stack: *String,
    cause: *String,
    toString: *String,
    valueOf: *String,
    toJSON: *String,
    index: *String,
    input: *String,
    groups: *String,
    indices: *String,
    lastIndex: *String,
    then: *String,
    raw: *String,
    default: *String,
    object: *String,
    function: *String,
    string: *String,
    number: *String,
    boolean: *String,
    symbol: *String,
    bigint: *String,
    @"*": *String,
};
const Symbols = struct {
    iterator: *val.Symbol,
    asyncIterator: *val.Symbol,
    hasInstance: *val.Symbol,
    toPrimitive: *val.Symbol,
    toStringTag: *val.Symbol,
    species: *val.Symbol,
    isConcatSpreadable: *val.Symbol,
    unscopables: *val.Symbol,
    match: *val.Symbol,
    matchAll: *val.Symbol,
    replace: *val.Symbol,
    search: *val.Symbol,
    split: *val.Symbol,
    asyncDispose: *val.Symbol,
    dispose: *val.Symbol,
};
pub const Protos = struct {
    object: *Object,
    function: *Object,
    array: *Object,
    string: *Object,
    number: *Object,
    boolean: *Object,
    symbol: *Object,
    bigint: *Object,
    @"error": *Object,
    TypeError: *Object,
    RangeError: *Object,
    SyntaxError: *Object,
    ReferenceError: *Object,
    URIError: *Object,
    EvalError: *Object,
    iterator: *Object,
    builtin_iterator: *Object,
    map_iterator: *Object,
    set_iterator: *Object,
    string_iterator: *Object,
    async_iterator: *Object,
    generator: *Object,
    async_generator: *Object,
    generator_function: *Object,
    async_generator_function: *Object,
    async_function: *Object,
    promise: *Object,
    regexp: *Object,
    date: *Object,
    map: *Object,
    set: *Object,
    weakmap: *Object,
    buffer: *Object,
    view: *Object,
    typed: *Object,
};
/// Built-in things that are looked for by place, whatever scripts change.
pub const Root = enum(u8) { thrower = 32, array, promise, raw_json };
pub const ErrorKind = enum { Error, TypeError, RangeError, SyntaxError, ReferenceError, URIError, EvalError };

/// What the user of the engine supplies.
pub const Host = struct {
    ctx: ?*anyopaque = null,
    /// Asked now and then while a script runs: true ends it.
    poll: *const fn (ctx: ?*anyopaque) bool = never,
    trace: *const fn (vm: *Vm, ctx: ?*anyopaque) void = noTrace,
    /// The insides of a `host` object.
    trace_object: *const fn (vm: *Vm, o: *Object) void = noTraceObject,
    get: *const fn (vm: *Vm, o: *Object, key: Value) Error!?Value = noGet,
    put: *const fn (vm: *Vm, o: *Object, key: Value, v: Value) Error!bool = noPut,
    delete: *const fn (vm: *Vm, o: *Object, key: Value) Error!bool = noDelete,
    keys: *const fn (vm: *Vm, o: *Object, out: *Object) Error!void = noKeys,
    /// Minutes that local time is ahead of UTC at a UTC time in ms.
    offset: *const fn (ctx: ?*anyopaque, ms: f64) i32 = utc,
    now: *const fn (ctx: ?*anyopaque) f64 = zero,
    random: *const fn (ctx: ?*anyopaque) u64 = noRandom,
    /// import(): the promise of a module.
    import: *const fn (vm: *Vm, name: Value, from: ?*val.Source) Error!Value = noImport,

    fn never(_: ?*anyopaque) bool {
        return false;
    }
    fn noTrace(_: *Vm, _: ?*anyopaque) void {}
    fn noTraceObject(_: *Vm, _: *Object) void {}
    fn noGet(_: *Vm, _: *Object, _: Value) Error!?Value {
        return null;
    }
    fn noPut(_: *Vm, _: *Object, _: Value, _: Value) Error!bool {
        return false;
    }
    fn noDelete(_: *Vm, _: *Object, _: Value) Error!bool {
        return false;
    }
    fn noKeys(_: *Vm, _: *Object, _: *Object) Error!void {}
    fn utc(_: ?*anyopaque, _: f64) i32 {
        return 0;
    }
    fn zero(_: ?*anyopaque) f64 {
        return 0;
    }
    fn noRandom(_: ?*anyopaque) u64 {
        return 0x9E37_79B9_7F4A_7C15;
    }
    fn noImport(vm: *Vm, _: Value, _: ?*val.Source) Error!Value {
        return vm.throw(.TypeError, "Modules are not supported here", .{});
    }
};

pub const Options = struct {
    /// The most memory for objects and strings.
    memory: usize = 512 << 20,
    /// How much of the machine's stack scripts may use.
    native_stack: usize = 6 << 20,
    host: Host = .{},
    /// False: the engine only reads programs, see read.sig. It has no
    /// functions of the language then and must not run anything.
    library: bool = true,
};

const stack_values = 512 << 10;
const atoms_start = 8192;

pub const Vm = struct {
    heap: heap.Heap = .{},
    scratch: heap.Arena = .{},
    atoms_mem: [2]heap.Region = .{ .{}, .{} },
    atoms_at: u1 = 0,
    atoms: []?*String = &.{},
    n_atoms: usize = 0,
    stack_mem: heap.Region = .{},
    stack: [*]Value = undefined,
    sp: usize = 0,
    a: Atoms = undefined,
    sym: Symbols = undefined,
    proto: Protos = undefined,
    singles: [256]?*String = @splat(null),
    empty: *String = undefined,
    global: *Object = undefined,
    /// let, const and class of the scripts' top level: name to Box.
    lexicals: *Object = undefined,
    exception: Value = Value.undef,
    nt: Value = Value.undef,
    callee: *Object = undefined,
    top: ?*run.Run = null,
    /// Promise work: kind, handler, value, target after each other.
    jobs: *Object = undefined,
    jobs_at: u32 = 0,
    rejected: *Object = undefined,
    symbols: *Object = undefined,
    /// The shared next() of all built-in iterators, and Array.prototype.values.
    iter_next: *Object = undefined,
    array_values: *Object = undefined,
    promise_then: *Object = undefined,
    eval_function: *Object = undefined,
    /// Places of what regexp.sig watches in RegExp.prototype.
    regexp_at: [2]u32 = @splat(0),
    /// 0: hasInstance, 1..12: typed arrays, 20..22, 28, 29: src/web, 23..27:
    /// regexp.sig, 31: a module; behind them those of `Root`.
    extra_roots: [40]Value = @splat(Value.undef),
    host: Host = .{},
    ticks: i32 = 10000,
    stopped: bool = false,
    stop_reason: []const u8 = "",
    stack_top: usize = 0,
    stack_low: usize = 0,
    native_stack: usize = 0,
    ready: bool = false,
    /// It only reads programs; what they say need not work here.
    reads: bool = false,
    rng: u64 = 0,
    syntax: struct { message: [200]u8 = undefined, len: usize = 0, line: u32 = 0, column: u32 = 0 } = .{},

    // ── Life ────────────────────────────────────────────────────────────────

    /// `vm` must stay where it is, on the thread that called this.
    pub fn init(vm: *Vm, o: Options) error{ OutOfMemory, Broken }!void {
        vm.* = .{ .host = o.host, .reads = !o.library };
        errdefer vm.deinit();
        try vm.heap.init(o.memory);
        vm.scratch.region = try heap.Region.reserve(o.memory);
        for (&vm.atoms_mem) |*r| r.* = try heap.Region.reserve(64 << 20);
        try vm.atoms_mem[0].need(atoms_start * 8);
        vm.atoms = @as([*]?*String, @ptrCast(@alignCast(vm.atoms_mem[0].base)))[0..atoms_start];
        @memset(vm.atoms, null);
        vm.stack_mem = try heap.Region.reserve(stack_values * 8);
        if (o.library) try vm.stack_mem.need(stack_values * 8);
        vm.stack = @ptrCast(@alignCast(vm.stack_mem.base));
        vm.native_stack = o.native_stack;
        vm.enter();
        vm.heap.hold += 1;
        vm.setup() catch return error.Broken;
        vm.heap.hold -= 1;
        vm.rng = vm.host.random(vm.host.ctx) | 1;
        vm.ready = true;
    }
    pub fn deinit(vm: *Vm) void {
        vm.heap.deinit();
        vm.scratch.region.release();
        for (&vm.atoms_mem) |*r| r.release();
        vm.stack_mem.release();
        vm.ready = false;
    }
    /// To be called at the bottom of the stack that scripts will run on.
    pub fn enter(vm: *Vm) void {
        const here = @frameAddress();
        // Values may also lie in frames above, of those who called.
        vm.stack_top = here + 4096;
        vm.stack_low = here -| vm.native_stack;
        if (builtin.os.tag == .windows) {
            const teb = std.os.windows.teb();
            vm.stack_top = @intFromPtr(teb.NtTib.StackBase);
            // (where the thread's stack ends, whatever was asked for)
            const end: *const usize = @ptrFromInt(@intFromPtr(teb) + 0x1478);
            // (what an error needs, and the largest frames between two checks)
            vm.stack_low = @max(vm.stack_low, end.* + @min(384 << 10, (vm.stack_top - end.*) / 4));
        }
        if (comptime builtin.os.tag == .macos) {
            // pthread.h: the thread's stack grows down from this address.
            const C = struct {
                extern "c" fn pthread_get_stackaddr_np(std.c.pthread_t) *anyopaque;
                extern "c" fn pthread_get_stacksize_np(std.c.pthread_t) usize;
            };
            const me = std.c.pthread_self();
            const size = C.pthread_get_stacksize_np(me);
            vm.stack_top = @intFromPtr(C.pthread_get_stackaddr_np(me));
            vm.stack_low = @max(vm.stack_low, vm.stack_top - size + @min(384 << 10, size / 4));
        }
    }

    fn setup(vm: *Vm) Error!void {
        vm.empty = try strings.alloc8(vm, 0);
        vm.empty = try strings.intern(vm, vm.empty);
        inline for (@typeInfo(Atoms).@"struct".field_names) |n| @field(vm.a, n) = try strings.atom(vm, n);
        inline for (@typeInfo(Symbols).@"struct".field_names) |n| @field(vm.sym, n) = try vm.newSymbol(Value.str(try strings.atom(vm, "Symbol." ++ n)));
        vm.proto.object = try vm.bare(null);
        inline for (@typeInfo(Protos).@"struct".field_names[1..]) |n| @field(vm.proto, n) = try vm.bare(vm.proto.object);
        vm.global = try vm.newObject();
        vm.lexicals = try vm.bare(null);
        vm.symbols = try vm.bare(null);
        vm.jobs = try vm.newArray(0);
        vm.rejected = try vm.newArray(0);
        if (!vm.reads) return builtins.install(vm);
        inline for (.{ &vm.iter_next, &vm.array_values, &vm.promise_then, &vm.eval_function, &vm.callee }) |o| o.* = vm.global;
    }

    // ── Memory ──────────────────────────────────────────────────────────────

    pub fn alloc(vm: *Vm, kind: heap.Kind, size: usize) Error!*val.Cell {
        if (vm.heap.live >= vm.heap.trigger and vm.heap.hold == 0) {
            vm.collect();
            // Native code that only fills memory passes here, too.
            if (vm.host.poll(vm.host.ctx)) return vm.stop("The script ran too long and was stopped");
        }
        if (vm.heap.alloc(kind, size)) |c| return c;
        if (vm.heap.hold == 0) {
            vm.collect();
            if (vm.heap.alloc(kind, size)) |c| return c;
        }
        return vm.outOfMemory();
    }
    pub fn outOfMemory(vm: *Vm) Error {
        return vm.stop("The page used up its memory");
    }
    pub fn stop(vm: *Vm, reason: []const u8) Error {
        if (!vm.stopped) vm.stop_reason = reason;
        vm.stopped = true;
        return error.Stop;
    }

    pub noinline fn collect(vm: *Vm) void {
        // Registers that calls keep go to the stack with this frame.
        var regs: [16]usize = undefined;
        if (builtin.cpu.arch == .x86_64) {
            asm volatile (
                \\ movq %%rbx, 0(%[r])
                \\ movq %%rbp, 8(%[r])
                \\ movq %%r12, 16(%[r])
                \\ movq %%r13, 24(%[r])
                \\ movq %%r14, 32(%[r])
                \\ movq %%r15, 40(%[r])
                \\ movq %%rsi, 48(%[r])
                \\ movq %%rdi, 56(%[r])
                :
                : [r] "r" (&regs),
                : .{ .memory = true });
        } else if (builtin.cpu.arch == .aarch64) {
            asm volatile (
                \\ stp x19, x20, [%[r]]
                \\ stp x21, x22, [%[r], #16]
                \\ stp x23, x24, [%[r], #32]
                \\ stp x25, x26, [%[r], #48]
                \\ stp x27, x28, [%[r], #64]
                :
                : [r] "r" (&regs),
                : .{ .memory = true });
        }
        const h = &vm.heap;
        h.markWords(@min(@intFromPtr(&regs), @frameAddress()), vm.stack_top);
        h.markWords(@intFromPtr(vm.stack), @intFromPtr(vm.stack + vm.sp));
        inline for (.{ &vm.a, &vm.sym, &vm.proto }) |group| {
            const S = @TypeOf(group.*);
            inline for (@typeInfo(S).@"struct".field_names) |n| h.mark(@ptrCast(@field(group.*, n)));
        }
        for (vm.singles) |s| if (s) |x| h.mark(@ptrCast(x));
        h.mark(@ptrCast(vm.empty));
        inline for (.{ vm.global, vm.lexicals, vm.jobs, vm.rejected, vm.symbols, vm.iter_next, vm.array_values, vm.promise_then, vm.eval_function, vm.callee }) |o| {
            if (vm.ready) h.mark(@ptrCast(o));
        }
        vm.markValue(vm.exception);
        vm.markValue(vm.nt);
        for (vm.extra_roots) |v| vm.markValue(v);
        var r = vm.top;
        while (r) |x| : (r = x.up) {
            h.mark(@ptrCast(x.func));
            h.mark(@ptrCast(x.code));
            vm.markValue(x.this);
            vm.markValue(x.new_target);
            vm.markValue(x.value);
        }
        vm.host.trace(vm, vm.host.ctx);
        while (h.next()) |c| vm.trace(c);
        strings.sweepAtoms(vm);
        h.sweep();
    }
    pub inline fn markValue(vm: *Vm, v: Value) void {
        if (v.isCell()) vm.heap.mark(v.asCell());
    }
    pub fn markPtr(vm: *Vm, p: anytype) void {
        if (p) |x| vm.heap.mark(@ptrCast(@alignCast(x)));
    }
    /// The cell whose contents start 8 bytes behind its head.
    pub fn markBody(vm: *Vm, p: anytype) void {
        if (p) |x| vm.heap.mark(@ptrFromInt(@intFromPtr(x) - 8));
    }
    fn markSlice(vm: *Vm, s: []const Value) void {
        for (s) |v| vm.markValue(v);
    }

    fn trace(vm: *Vm, c: *val.Cell) void {
        switch (c.kind) {
            .string => {
                const s: *String = @ptrCast(@alignCast(c));
                if (s.flags.rope) {
                    vm.markPtr(s.left);
                    vm.markPtr(s.right);
                }
            },
            .symbol => vm.markValue(@as(*val.Symbol, @ptrCast(@alignCast(c))).name),
            .box => vm.markValue(@as(*val.Box, @ptrCast(@alignCast(c))).v),
            .props => {
                const p: [*]val.Prop = @ptrFromInt(@intFromPtr(c) + 8);
                for (p[0..c.n]) |x| {
                    vm.markValue(x.key);
                    vm.markValue(x.v);
                }
            },
            .values => {
                const p: [*]Value = @ptrFromInt(@intFromPtr(c) + 8);
                vm.markSlice(p[0..c.n]);
            },
            // Pairs and tables: words that are values or zero.
            .table => {
                const n = vm.heap.sizeOf(c) / 8;
                if (c.a == 1) {
                    const t: *val.TableStore = @ptrCast(@alignCast(c));
                    if (@import("tables.sig").after(t)) |s| vm.markPtr(@as(?*val.TableStore, s));
                    for (t.entries()[0..t.used]) |e| {
                        vm.markValue(e.key);
                        vm.markValue(e.v);
                    }
                } else {
                    const p: [*]Value = @ptrCast(@alignCast(c));
                    vm.markSlice(p[1..n]);
                }
            },
            .frame => {
                const f: *val.Frame = @ptrCast(@alignCast(c));
                vm.heap.mark(@ptrCast(f.func));
                vm.markValue(f.this);
                vm.markValue(f.new_target);
                vm.markSlice(f.values()[0..c.n]);
            },
            .code => {
                if (c.a == 1) {
                    const s: *val.Source = @ptrCast(@alignCast(c));
                    vm.markPtr(@as(?*String, s.text));
                    vm.markPtr(@as(?*String, s.name));
                    vm.markBody(@as(?[*]const u8, s.utf8));
                    return;
                }
                const k: *val.Code = @ptrCast(@alignCast(c));
                vm.markBody(@as(?[*]u8, if (k.len > 0) k.bytes else null));
                vm.markBody(k.consts);
                vm.markBody(k.ups);
                vm.markBody(k.lines);
                vm.markValue(k.name);
                vm.markPtr(k.source);
            },
            .object => vm.traceObject(@ptrCast(@alignCast(c))),
            .free, .raw, .bigint => {},
        }
    }
    fn traceObject(vm: *Vm, o: *Object) void {
        vm.markPtr(o.proto);
        vm.markBody(o.props);
        switch (o.class) {
            .array, .arguments => vm.markBody(o.d.array.items),
            .function => {
                const f = &o.d.function;
                vm.heap.mark(@ptrCast(f.code));
                if (f.ups) |u| {
                    vm.markBody(@as(?[*]*val.Box, u));
                    for (u[0..f.code.n_ups]) |b| if (@intFromPtr(b) != 0) vm.heap.mark(@ptrCast(b));
                }
                vm.markPtr(f.home);
                vm.markPtr(f.fields);
            },
            .native => {
                vm.markValue(o.d.native.data);
                vm.markValue(o.d.native.data2);
            },
            .bound => {
                vm.markValue(o.d.bound.target);
                vm.markValue(o.d.bound.this);
                vm.markBody(o.d.bound.args);
            },
            .boolean, .number, .string, .symbol, .bigint, .date => vm.markValue(o.d.boxed.v),
            .regexp => {
                vm.heap.mark(@ptrCast(o.d.regexp.source));
                vm.markPtr(o.d.regexp.program);
            },
            .map, .set => vm.markPtr(o.d.table.store),
            .iterator => {
                vm.markValue(o.d.iterator.of);
                vm.markValue(o.d.iterator.extra);
            },
            .generator => {
                vm.markPtr(o.d.generator.frame);
                vm.markValue(o.d.generator.link);
            },
            .promise => {
                vm.markValue(o.d.promise.result);
                vm.markValue(o.d.promise.waiting);
            },
            .proxy, .weak => {
                vm.markValue(o.d.proxy.target);
                vm.markValue(o.d.proxy.handler);
            },
            .buffer => vm.markBody(o.d.buffer.data),
            .typed, .view => vm.heap.mark(@ptrCast(o.d.typed.buffer)),
            .host => vm.host.trace_object(vm, o),
            else => {},
        }
    }

    // ── Making things ───────────────────────────────────────────────────────

    pub fn bare(vm: *Vm, p: ?*Object) Error!*Object {
        const o: *Object = @ptrCast(@alignCast(try vm.alloc(.object, @sizeOf(Object))));
        o.proto = p;
        return o;
    }
    pub fn newObject(vm: *Vm) Error!*Object {
        return vm.bare(vm.proto.object);
    }
    pub fn newOf(vm: *Vm, class: val.Class, p: *Object) Error!*Object {
        const o = try vm.bare(p);
        o.class = class;
        return o;
    }
    pub fn newArray(vm: *Vm, room: usize) Error!*Object {
        const o = try vm.newOf(.array, vm.proto.array);
        if (room > 0) try object.roomFor(vm, o, room);
        return o;
    }
    pub fn arrayOf(vm: *Vm, items: []const Value) Error!*Object {
        const o = try vm.newArray(items.len);
        if (items.len > 0) @memcpy(o.d.array.items.?[0..items.len], items);
        o.d.array.used = @intCast(items.len);
        o.d.array.len = @intCast(items.len);
        return o;
    }
    pub fn newSymbol(vm: *Vm, name: Value) Error!*val.Symbol {
        const s: *val.Symbol = @ptrCast(@alignCast(try vm.alloc(.symbol, @sizeOf(val.Symbol))));
        s.name = name;
        return s;
    }
    pub fn newBox(vm: *Vm, v: Value) Error!*val.Box {
        const b: *val.Box = @ptrCast(@alignCast(try vm.alloc(.box, @sizeOf(val.Box))));
        b.v = v;
        return b;
    }
    pub fn native(vm: *Vm, name: []const u8, f: NativeFn, len: u16) Error!*Object {
        return vm.nativeNamed(Value.str(try strings.atom(vm, name)), f, len);
    }
    pub fn nativeNamed(vm: *Vm, name: Value, f: NativeFn, len: u16) Error!*Object {
        const o = try vm.newOf(.native, vm.proto.function);
        o.flags = .{ .callable = true, .lazy = true };
        o.d = .{ .native = .{ .f = @ptrCast(f), .data = Value.undef, .data2 = Value.undef, .magic = 0, .len = len, ._ = 0 } };
        try object.add(vm, o, Value.str(vm.a.name), name, .{ .writable = false, .enumerable = false });
        return o;
    }
    /// An array buffer with room for n bytes.
    pub fn newBuffer(vm: *Vm, n: usize) Error!*Object {
        if (n > 1 << 30) return vm.throw(.RangeError, "Array buffer allocation failed", .{});
        const o = try vm.newOf(.buffer, vm.proto.buffer);
        o.d = .{ .buffer = .{ .data = null, .len = @intCast(n), .room = 0 } };
        const c = try vm.alloc(.raw, 8 + @max(n, 8));
        o.d.buffer.data = @ptrFromInt(@intFromPtr(c) + 8);
        return o;
    }

    pub fn single(vm: *Vm, c: u8) Error!*String {
        if (vm.singles[c]) |s| return s;
        const s = try strings.internChars(vm, .{ .a = &.{c} }, null);
        vm.singles[c] = s;
        return s;
    }
    pub fn str(vm: *Vm, utf8_: []const u8) Error!Value {
        return Value.str(try strings.utf8(vm, utf8_));
    }
    /// The key of a name that is written in the program.
    pub fn key(vm: *Vm, name: []const u8) Error!Value {
        return Value.str(try strings.atom(vm, name));
    }
    pub fn setName(vm: *Vm, o: *Object, name: []const u8, v: Value) Error!void {
        try object.set(vm, o, try vm.key(name), v, .{});
    }
    pub fn setHidden(vm: *Vm, o: *Object, name: []const u8, v: Value) Error!void {
        try object.set(vm, o, try vm.key(name), v, val.PropFlags.hidden);
    }
    pub fn method(vm: *Vm, o: *Object, name: []const u8, f: NativeFn, len: u16) Error!void {
        try vm.setHidden(o, name, Value.obj(try vm.native(name, f, len)));
    }
    pub fn root(vm: *Vm, r: Root) *Value {
        return &vm.extra_roots[@intFromEnum(r)];
    }
    pub fn getter(vm: *Vm, o: *Object, k: Value, name: []const u8, g: ?NativeFn, s: ?NativeFn) Error!void {
        const of = if (std.mem.startsWith(u8, name, "get ")) name[4..] else name;
        var b: [100]u8 = undefined;
        const gv = if (g) |f| Value.obj(try vm.native(std.fmt.bufPrint(&b, "get {s}", .{of}) catch of, f, 0)) else Value.undef;
        const sv = if (s) |f| Value.obj(try vm.native(std.fmt.bufPrint(&b, "set {s}", .{of}) catch of, f, 1)) else Value.undef;
        try object.set(vm, o, k, try object.pair(vm, gv, sv), .{ .accessor = true, .enumerable = false });
    }

    // ── Errors ──────────────────────────────────────────────────────────────

    pub fn throw(vm: *Vm, kind: ErrorKind, comptime fmt: []const u8, args: anytype) Error {
        var buf: [400]u8 = undefined;
        const text_ = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
        // (a character may be cut at the end)
        const m = vm.str(text_) catch |e| return e;
        const e = vm.newError(kind, m) catch |x| return x;
        return vm.throwValue(Value.obj(e));
    }
    pub fn throwValue(vm: *Vm, v: Value) Error {
        vm.exception = v;
        return error.Throw;
    }
    pub fn newError(vm: *Vm, kind: ErrorKind, message: Value) Error!*Object {
        const p = switch (kind) {
            .Error => vm.proto.@"error",
            inline else => |k| @field(vm.proto, @tagName(k)),
        };
        const o = try vm.newOf(.@"error", p);
        if (!message.isUndef()) try object.add(vm, o, Value.str(vm.a.message), message, val.PropFlags.hidden);
        try vm.addStack(o);
        return o;
    }
    /// "Name: message" and the calls that led here.
    pub fn addStack(vm: *Vm, o: *Object) Error!void {
        var b = strings.Builder{ .vm = vm };
        const name = object.get(vm, o, Value.str(vm.a.name), Value.obj(o)) catch Value.undef;
        const msg = object.get(vm, o, Value.str(vm.a.message), Value.obj(o)) catch Value.undef;
        if (name.isString()) try b.str(name.asStr());
        if (msg.isString() and msg.asStr().len > 0) {
            try b.ascii(": ");
            try b.str(msg.asStr());
        }
        var r = vm.top;
        var n: usize = 0;
        while (r) |x| : (r = x.up) {
            if (n == 10) break;
            n += 1;
            try b.ascii("\n    at ");
            const fname = x.code.name;
            const named = fname.isString() and fname.asStr().len > 0;
            if (named) {
                try b.str(fname.asStr());
                try b.ascii(" (");
            }
            const w = vm.place(x);
            if (x.code.source) |s| try b.str(s.name);
            var buf: [40]u8 = undefined;
            try b.ascii(std.fmt.bufPrint(&buf, ":{d}:{d}", .{ w.line, w.column }) catch "");
            if (named) try b.unit(')');
        }
        try object.set(vm, o, Value.str(vm.a.stack), Value.str(try b.done()), val.PropFlags.hidden);
    }

    pub const Place = struct { line: u32, column: u32 };
    pub fn placeOf(src: []const u8, pos: usize, first: u32) Place {
        var line: u32 = first;
        var from: usize = 0;
        for (src[0..@min(pos, src.len)], 0..) |c, i| {
            if (c == '\n') {
                line += 1;
                from = i + 1;
            }
        }
        return .{ .line = line, .column = @intCast(@min(pos, src.len) - from + 1) };
    }
    /// Where a call stands in its source.
    pub fn place(vm: *Vm, r: *const run.Run) Place {
        _ = vm;
        const s = r.code.source orelse return .{ .line = 0, .column = 0 };
        const w = lineAt(r.code, r.pc) orelse return .{ .line = s.line, .column = 0 };
        return placeOf(s.utf8[0..s.len], w[0], s.line);
    }
    fn lineAt(code: *const val.Code, pc: u32) ?[2]u32 {
        const l = code.lines orelse return null;
        var i: usize = 0;
        var best: ?[2]u32 = null;
        while (i < code.n_lines) : (i += 3) {
            if (l[i] > pc) break;
            best = .{ l[i + 1], l[i + 2] };
        }
        return best;
    }
    /// The text that the instruction under way is about: "a.b".
    pub fn subject(vm: *Vm, buf: []u8) []const u8 {
        const r = vm.top orelse return "value";
        const s = r.code.source orelse return "value";
        const w = lineAt(r.code, r.pc) orelse return "value";
        const text_ = s.utf8[0..s.len];
        if (w[1] == 0 or w[0] + w[1] > text_.len) return "value";
        const t = text_[w[0]..][0..w[1]];
        if (std.mem.indexOfScalar(u8, t, '\n') != null or t.len > buf.len) {
            // The end of a long chain says most.
            var i = t.len;
            while (i > 0 and t[i - 1] != '\n' and t.len - i < buf.len - 5) i -= 1;
            const tail = std.mem.trim(u8, t[i..], " \t.");
            return std.fmt.bufPrint(buf, "(...).{s}", .{tail}) catch "value";
        }
        return t;
    }
    pub fn keyText(vm: *Vm, k: Value, buf: []u8) []const u8 {
        if (k.isInt()) return std.fmt.bufPrint(buf, "{d}", .{k.asInt()}) catch "";
        if (k.isSymbol()) {
            const n = k.asSym().name;
            if (!n.isString()) return "Symbol()";
            var small: [64]u8 = undefined;
            const t = strings.toUtf8(n.asStr().chars(), &small);
            if (k.asSym().how == 1) return std.fmt.bufPrint(buf, "{s}", .{t}) catch "";
            return std.fmt.bufPrint(buf, "Symbol({s})", .{t}) catch "";
        }
        if (k.isString()) {
            const f = strings.flat(vm, k.asStr()) catch return "";
            return strings.toUtf8(f.chars(), buf);
        }
        return "";
    }
    /// "[x]" of a symbol for a function's name.
    pub fn symbolName(vm: *Vm, k: Value) Error!Value {
        const n = k.asSym().name;
        if (!n.isString()) return Value.str(vm.empty);
        if (k.asSym().how == 1) return n;
        var b = strings.Builder{ .vm = vm };
        try b.unit('[');
        try b.str(n.asStr());
        try b.unit(']');
        return Value.str(try b.done());
    }

    // ── Properties ──────────────────────────────────────────────────────────

    /// Of any value.
    pub fn get(vm: *Vm, v: Value, k: Value) Error!Value {
        if (v.isObject()) return object.get(vm, v.asObj(), k, v);
        const p = switch (v.tag()) {
            0xFFFC => blk: {
                const s = v.asStr();
                if (k.eql(Value.str(vm.a.length))) return Value.count(s.len);
                if (k.isInt()) {
                    const i: usize = @intCast(k.asInt());
                    if (i >= s.len) return Value.undef;
                    const f = try strings.flat(vm, s);
                    const u = f.chars().at(i);
                    if (u < 256) return Value.str(try vm.single(@intCast(u)));
                    return Value.str(try strings.wide(vm, &.{u}));
                }
                break :blk vm.proto.string;
            },
            0xFFFD => vm.proto.symbol,
            0xFFFE => vm.proto.bigint,
            0xFFFA => if (v.isBool()) vm.proto.boolean else {
                var b1: [100]u8 = undefined;
                return vm.throw(.TypeError, "Cannot read properties of {s} (reading '{s}')", .{ if (v.isNil()) "null" else "undefined", vm.keyText(k, &b1) });
            },
            else => vm.proto.number,
        };
        return object.get(vm, p, k, v);
    }
    pub fn getName(vm: *Vm, v: Value, name: []const u8) Error!Value {
        return vm.get(v, try vm.key(name));
    }
    pub fn getIndex(vm: *Vm, o: *Object, i: usize) Error!Value {
        if (object.hasItems(o) and i < o.d.array.used and !o.d.array.items.?[i].isHole()) return o.d.array.items.?[i];
        return object.get(vm, o, try vm.indexKey(i), Value.obj(o));
    }
    pub fn indexKey(vm: *Vm, i: usize) Error!Value {
        if (i < 0x7FFF_FFFF) return Value.int(@intCast(i));
        return strings.keyOf(vm, Value.count(i));
    }
    pub fn putIndex(vm: *Vm, o: *Object, i: usize, v: Value) Error!void {
        return object.put(vm, o, try vm.indexKey(i), v, Value.obj(o), true);
    }
    pub fn put(vm: *Vm, target: Value, k: Value, v: Value, strict: bool) Error!void {
        if (target.isObject()) return object.put(vm, target.asObj(), k, v, target, strict);
        if (target.isNullish()) {
            var b: [100]u8 = undefined;
            return vm.throw(.TypeError, "Cannot set properties of {s} (setting '{s}')", .{ if (target.isNil()) "null" else "undefined", vm.keyText(k, &b) });
        }
        return object.put(vm, vm.protoOf(target).?, k, v, target, strict);
    }
    pub fn protoOf(vm: *Vm, v: Value) ?*Object {
        return switch (v.tag()) {
            0xFFFB => v.asObj().proto,
            0xFFFC => vm.proto.string,
            0xFFFD => vm.proto.symbol,
            0xFFFE => vm.proto.bigint,
            0xFFFA => if (v.isBool()) vm.proto.boolean else null,
            else => vm.proto.number,
        };
    }
    /// ToLength of the property.
    pub fn lengthOf(vm: *Vm, o: *Object) Error!usize {
        if (o.class == .array) return o.d.array.len;
        if (o.class == .typed) return object.typedLen(o);
        const v = try object.get(vm, o, Value.str(vm.a.length), Value.obj(o));
        if (v.isInt()) return @max(0, v.asInt());
        const n = try vm.toInteger(v);
        return if (n <= 0) 0 else if (n > 9007199254740991) 9007199254740991 else @intFromFloat(n);
    }

    // ── Conversions ─────────────────────────────────────────────────────────

    pub const Hint = enum { default, string, number };
    pub fn toPrimitive(vm: *Vm, v: Value, hint: Hint) Error!Value {
        if (!v.isObject()) return v;
        const f = try vm.get(v, Value.sym(vm.sym.toPrimitive));
        if (!f.isNullish()) {
            const h = switch (hint) {
                .default => vm.a.default,
                .string => vm.a.string,
                .number => vm.a.number,
            };
            const r = try vm.call(f, v, &.{Value.str(h)});
            if (!r.isObject()) return r;
            return vm.throw(.TypeError, "Cannot convert object to primitive value", .{});
        }
        const order = if (hint == .string) [_]*String{ vm.a.toString, vm.a.valueOf } else [_]*String{ vm.a.valueOf, vm.a.toString };
        for (order) |n| {
            const m = try vm.get(v, Value.str(n));
            if (!m.isCallable()) continue;
            const r = try vm.call(m, v, &.{});
            if (!r.isObject()) return r;
        }
        return vm.throw(.TypeError, "Cannot convert object to primitive value", .{});
    }
    pub fn toNumber(vm: *Vm, v: Value) Error!f64 {
        if (v.isNumber()) return v.asNum();
        return switch (v.tag()) {
            0xFFFA => if (v.isUndef()) std.math.nan(f64) else if (v.eql(Value.yes)) 1 else 0,
            0xFFFC => strings.toNumber((try strings.flat(vm, v.asStr())).chars()),
            0xFFFD => vm.throw(.TypeError, "Cannot convert a Symbol value to a number", .{}),
            0xFFFE => vm.throw(.TypeError, "Cannot convert a BigInt value to a number", .{}),
            else => vm.toNumber(try vm.toPrimitive(v, .number)),
        };
    }
    /// A number or a big integer.
    pub fn toNumeric(vm: *Vm, v: Value) Error!Value {
        if (v.isNumber()) return v;
        const p = try vm.toPrimitive(v, .number);
        return if (p.isBig()) p else Value.num(try vm.toNumber(p));
    }
    pub fn toInteger(vm: *Vm, v: Value) Error!f64 {
        if (v.isInt()) return @floatFromInt(v.asInt());
        const x = try vm.toNumber(v);
        return if (x != x) 0 else @trunc(x) + 0;
    }
    pub fn toInt32(vm: *Vm, v: Value) Error!i32 {
        if (v.isInt()) return v.asInt();
        return @bitCast(toU32(try vm.toNumber(v)));
    }
    /// The same in one piece, for reading its characters.
    pub fn toFlat(vm: *Vm, v: Value) Error!*String {
        return strings.flat(vm, try vm.toString(v));
    }
    pub fn toString(vm: *Vm, v: Value) Error!*String {
        return switch (v.tag()) {
            0xFFFC => v.asStr(),
            0xFFF9 => blk: {
                const i = v.asInt();
                if (i >= 0 and i < 10) return vm.single(@intCast('0' + i));
                var buf: [16]u8 = undefined;
                break :blk strings.latin(vm, std.fmt.bufPrint(&buf, "{d}", .{i}) catch unreachable);
            },
            0xFFFA => strings.atom(vm, if (v.isUndef()) "undefined" else if (v.isNil()) "null" else if (v.eql(Value.yes)) "true" else if (v.eql(Value.no)) "false" else ""),
            0xFFFD => vm.throw(.TypeError, "Cannot convert a Symbol value to a string", .{}),
            0xFFFE => bigint.toString(vm, v.asBig(), 10),
            0xFFFB => vm.toString(try vm.toPrimitive(v, .string)),
            0xFFFF => vm.empty,
            else => blk: {
                var buf: [32]u8 = undefined;
                break :blk strings.latin(vm, strings.numberText(v.asNum(), &buf));
            },
        };
    }
    /// A flat string.
    pub fn text(vm: *Vm, v: Value) Error!*String {
        return strings.flat(vm, try vm.toString(v));
    }
    /// As UTF-8 in `buf`, cut when it is longer.
    pub fn utf8(vm: *Vm, v: Value, buf: []u8) Error![]u8 {
        return strings.toUtf8((try vm.text(v)).chars(), buf);
    }
    pub fn toObject(vm: *Vm, v: Value) Error!*Object {
        if (v.isObject()) return v.asObj();
        const class: val.Class = switch (v.tag()) {
            0xFFFC => .string,
            0xFFFD => .symbol,
            0xFFFE => .bigint,
            0xFFFA => if (v.isBool()) .boolean else return vm.throw(.TypeError, "Cannot convert undefined or null to object", .{}),
            else => .number,
        };
        const o = try vm.newOf(class, vm.protoOf(v).?);
        o.d.boxed.v = v;
        if (class == .string) {
            o.flags.exotic = true;
            o.d.boxed.v = Value.str(try strings.flat(vm, v.asStr()));
        }
        return o;
    }

    pub fn typeName(vm: *Vm, v: Value) *String {
        const a = &vm.a;
        return switch (v.tag()) {
            0xFFFA => if (v.isBool()) a.boolean else if (v.isNil()) a.object else a.undefined,
            0xFFFB => if (v.asObj().flags.callable) a.function else a.object,
            0xFFFC => a.string,
            0xFFFD => a.symbol,
            0xFFFE => a.bigint,
            else => a.number,
        };
    }

    pub fn strictEqual(vm: *Vm, a: Value, b: Value) bool {
        _ = vm;
        if (a.isNumber() and b.isNumber()) return a.asNum() == b.asNum();
        return object.sameValue(a, b);
    }
    pub fn looseEqual(vm: *Vm, a0: Value, b0: Value) Error!bool {
        var a = a0;
        var b = b0;
        while (true) {
            if (a.isNumber() and b.isNumber()) return a.asNum() == b.asNum();
            if (a.isNullish() or b.isNullish()) return a.isNullish() and b.isNullish();
            if ((a.isString() and b.isString()) or (a.isObject() and b.isObject()) or a.isSymbol() or b.isSymbol()) {
                if (a.isSymbol() and b.isObject()) {
                    b = try vm.toPrimitive(b, .default);
                    continue;
                }
                if (b.isSymbol() and a.isObject()) {
                    a = try vm.toPrimitive(a, .default);
                    continue;
                }
                return object.sameValue(a, b);
            }
            if (a.isBool()) {
                if (b.isBool()) return a.eql(b);
                a = Value.int(@intFromBool(a.eql(Value.yes)));
                continue;
            }
            if (b.isBool()) {
                b = Value.int(@intFromBool(b.eql(Value.yes)));
                continue;
            }
            if (a.isObject()) {
                a = try vm.toPrimitive(a, .default);
                continue;
            }
            if (b.isObject()) {
                b = try vm.toPrimitive(b, .default);
                continue;
            }
            if (a.isBig() and b.isBig()) return object.sameValue(a, b);
            if (a.isBig() or b.isBig()) {
                const x = if (a.isBig()) a else b;
                const y = if (a.isBig()) b else a;
                if (y.isString()) {
                    const z = try bigint.parse(vm, (try vm.text(y)).chars()) orelse return false;
                    return object.sameValue(x, z);
                }
                return bigint.toF64(x.asBig()) == y.asNum();
            }
            return try vm.toNumber(a) == try vm.toNumber(b);
        }
    }
    pub fn instanceOf(vm: *Vm, v: Value, c: Value) Error!bool {
        if (!c.isObject()) {
            var b: [120]u8 = undefined;
            _ = vm.subject(&b);
            return vm.throw(.TypeError, "Right-hand side of 'instanceof' is not an object", .{});
        }
        const h = try vm.get(c, Value.sym(vm.sym.hasInstance));
        if (!h.isNullish() and !(h.isObject() and h.asObj() == vm.extra_roots[0].object())) return (try vm.call(h, c, &.{v})).truthy();
        if (!c.isCallable()) return vm.throw(.TypeError, "Right-hand side of 'instanceof' is not callable", .{});
        return vm.ordinaryInstance(v, c);
    }
    pub fn ordinaryInstance(vm: *Vm, v: Value, c0: Value) Error!bool {
        var c = c0;
        while (c.as(.bound)) |b| c = b.d.bound.target;
        if (!c.isCallable() or !v.isObject()) return false;
        const p = (try vm.get(c, Value.str(vm.a.prototype))).object() orelse return vm.throw(.TypeError, "Function has non-object prototype in instanceof check", .{});
        var o = try object.getProto(vm, v.asObj());
        while (o) |x| : (o = try object.getProto(vm, x)) if (x == p) return true;
        return false;
    }

    // ── Calls ───────────────────────────────────────────────────────────────

    pub fn tick(vm: *Vm) Error!void {
        vm.ticks = 10000;
        if (vm.stopped) return error.Stop;
        if (vm.host.poll(vm.host.ctx)) return vm.stop("The script ran too long and was stopped");
    }
    pub fn deep(vm: *Vm) Error!void {
        if (@frameAddress() < vm.stack_low) return vm.throw(.RangeError, "Maximum call stack size exceeded", .{});
    }

    pub fn call(vm: *Vm, f: Value, this: Value, args: []const Value) Error!Value {
        if (f.isObject()) {
            const o = f.asObj();
            switch (o.class) {
                .function => return run.callFunction(vm, o, this, args, Value.undef),
                .native => {
                    try vm.deep();
                    vm.nt = Value.undef;
                    vm.callee = o;
                    return @as(NativeFn, @ptrCast(@alignCast(o.d.native.f)))(vm, this, args);
                },
                .bound => {
                    try vm.deep();
                    const b = &o.d.bound;
                    if (b.n == 0) return vm.call(b.target, b.this, args);
                    const all = try vm.arrayOf(b.args.?[0..b.n]);
                    for (args) |x| try object.append(vm, all, x);
                    return vm.call(b.target, b.this, object.itemsOf(all));
                },
                .proxy => if (o.flags.callable) {
                    try vm.deep();
                    const p = try object.proxyParts(vm, o);
                    const trap = try vm.get(p.handler, try vm.key("apply"));
                    if (trap.isNullish()) return vm.call(Value.obj(p.target), this, args);
                    return vm.call(trap, p.handler, &.{ Value.obj(p.target), this, Value.obj(try vm.arrayOf(args)) });
                },
                else => {},
            }
        }
        var b: [160]u8 = undefined;
        return vm.throw(.TypeError, "{s} is not a function", .{vm.subject(&b)});
    }

    pub fn construct(vm: *Vm, f: Value, args: []const Value, nt: Value) Error!Value {
        if (f.isObject() and f.asObj().flags.constructor) {
            const o = f.asObj();
            switch (o.class) {
                .function => return run.constructFunction(vm, o, args, nt),
                .native => {
                    try vm.deep();
                    vm.nt = nt;
                    vm.callee = o;
                    const r = try @as(NativeFn, @ptrCast(@alignCast(o.d.native.f)))(vm, Value.undef, args);
                    vm.nt = Value.undef;
                    return r;
                },
                .bound => {
                    try vm.deep();
                    const b = &o.d.bound;
                    const all = try vm.arrayOf(if (b.n > 0) b.args.?[0..b.n] else &.{});
                    for (args) |x| try object.append(vm, all, x);
                    return vm.construct(b.target, object.itemsOf(all), if (nt.eql(f)) b.target else nt);
                },
                .proxy => {
                    const p = try object.proxyParts(vm, o);
                    const trap = try vm.get(p.handler, try vm.key("construct"));
                    if (trap.isNullish()) return vm.construct(Value.obj(p.target), args, nt);
                    const r = try vm.call(trap, p.handler, &.{ Value.obj(p.target), Value.obj(try vm.arrayOf(args)), nt });
                    if (!r.isObject()) return vm.throw(.TypeError, "proxy [[Construct]] must return an object", .{});
                    return r;
                },
                else => {},
            }
        }
        var b: [160]u8 = undefined;
        return vm.throw(.TypeError, "{s} is not a constructor", .{vm.subject(&b)});
    }
    /// The prototype for what a constructor makes: new.target's, or `p`.
    pub fn protoFor(vm: *Vm, nt: Value, p: *Object) Error!*Object {
        if (!nt.isObject()) return p;
        return (try vm.get(nt, Value.str(vm.a.prototype))).object() orelse p;
    }
    /// Calls the method `name` of v.
    pub fn invoke(vm: *Vm, v: Value, name: []const u8, args: []const Value) Error!Value {
        const f = try vm.getName(v, name);
        if (!f.isCallable()) return vm.throw(.TypeError, "{s} is not a function", .{name});
        return vm.call(f, v, args);
    }

    // ── Programs ────────────────────────────────────────────────────────────

    pub fn compile(vm: *Vm, src: []const u8, name: []const u8, line: u32, kind: parser.Kind, jsx: bool) Error!*val.Code {
        return vm.compileAs(src, name, line, kind, if (jsx) .jsx else .js);
    }
    pub fn compileAs(vm: *Vm, src: []const u8, name: []const u8, line: u32, kind: parser.Kind, lang: parser.Lang) Error!*val.Code {
        return vm.compileIn(src, name, line, kind, lang, null);
    }
    /// `outer`: what a direct eval can see.
    pub fn compileIn(vm: *Vm, src: []const u8, name: []const u8, line: u32, kind: parser.Kind, lang: parser.Lang, outer: ?*Object) Error!*val.Code {
        const mark = vm.scratch.used;
        defer vm.scratch.used = mark;
        vm.heap.hold += 1;
        defer vm.heap.hold -= 1;
        const s: *val.Source = @ptrCast(@alignCast(try vm.alloc(.code, @sizeOf(val.Source))));
        s.cell.a = 1;
        s.name = try strings.utf8(vm, name);
        s.text = vm.empty;
        const copy = try vm.alloc(.raw, 8 + src.len);
        s.utf8 = @ptrFromInt(@intFromPtr(copy) + 8);
        s.len = @intCast(src.len);
        s.line = line;
        @memcpy(@as([*]u8, @constCast(s.utf8))[0..src.len], src);
        var p = parser.Parser.init(vm, s.utf8[0..src.len]);
        p.jsx = lang == .jsx or lang == .tsx;
        p.ts = lang == .ts or lang == .tsx;
        p.outer = outer;
        const made = blk: {
            p.program(kind, false) catch |e| break :blk e;
            if (kind == .module) vm.extra_roots[31] = Value.obj(@import("module.sig").describe(vm, &p) catch |e| break :blk e);
            var c = compiler.Compiler{ .vm = vm, .p = &p, .kind = kind, .source = s, .a = &vm.scratch };
            break :blk c.program();
        };
        return made catch |e| switch (e) {
            error.Syntax => {
                const at = placeOf(src, p.l.fail_at, line);
                vm.syntax.line = at.line;
                vm.syntax.column = at.column;
                vm.syntax.len = p.l.message_len;
                @memcpy(vm.syntax.message[0..p.l.message_len], p.l.message[0..p.l.message_len]);
                const o = try vm.newError(.SyntaxError, try vm.str(p.l.message[0..p.l.message_len]));
                var b: [120]u8 = undefined;
                const st = std.fmt.bufPrint(&b, "\n    at {s}:{d}:{d}", .{ name[0..@min(80, name.len)], at.line, at.column }) catch "";
                const old = try vm.toString(try vm.get(Value.obj(o), Value.str(vm.a.stack)));
                try object.set(vm, o, Value.str(vm.a.stack), Value.str(try strings.concat(vm, old, try strings.utf8(vm, st))), val.PropFlags.hidden);
                return vm.throwValue(Value.obj(o));
            },
            error.OutOfMemory => vm.outOfMemory(),
            error.Throw => error.Throw,
            error.Stop => error.Stop,
        };
    }
    /// A closure over nothing.
    pub fn closure(vm: *Vm, code: *val.Code) Error!*Object {
        return run.newClosure(vm, code, null);
    }
    /// Runs a script's text; the value of its last expression for `eval`.
    pub fn evaluate(vm: *Vm, src: []const u8, name: []const u8, line: u32, kind: parser.Kind) Error!Value {
        const code = try vm.compile(src, name, line, kind, false);
        return run.callFunction(vm, try vm.closure(code), Value.obj(vm.global), &.{}, Value.undef);
    }
    /// Promise reactions, until none is left.
    pub fn runJobs(vm: *Vm) Error!void {
        return promise.runJobs(vm);
    }
};

pub fn toU32(x: f64) u32 {
    if (x >= -2147483648 and x <= 2147483647) return @bitCast(@as(i32, @intFromFloat(x)));
    if (x != x or x == std.math.inf(f64) or x == -std.math.inf(f64)) return 0;
    const m = @mod(@trunc(x), 4294967296.0);
    return @intFromFloat(m);
}
