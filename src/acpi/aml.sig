//! An ACPI Machine Language interpreter (ACPI 6.5, chapters 5, 19 and 20):
//! the DSDT and SSDTs of a machine loaded into a namespace, and their
//! methods run. No allocator: every byte it uses is in the caller's Storage.
//! OS-neutral: hardware is reached only through Host's functions.
//!
//! What bounds it: each evaluation has a step count, a time limit, a nesting
//! limit and a fixed heap. Any error ends that evaluation only; what its
//! methods created is taken back and the namespace stays usable.
//!
//! One thread of control. A Notify goes to the host at once, which must
//! queue it (never evaluate from inside the callback).
//!
//! Integers never use the heap. Strings, buffers and packages do: the heap
//! only grows during an evaluation, and between evaluations what no name
//! holds is dropped by copying the rest to its other half. A value that
//! `call` returns is therefore good until the next `call` or `load`.

const std = @import("std");

pub const Error = error{
    /// The byte code is malformed, or uses something not implemented.
    Bad,
    /// A name that is in no table loaded so far.
    NotFound,
    /// An operand of a type the operator cannot take.
    Type,
    /// An index or a field outside its object or region.
    Range,
    DivideByZero,
    /// The host does not let AML reach this address space or address.
    Refused,
    /// The device behind a region did not answer.
    Io,
    /// The evaluation took too long.
    Timeout,
    /// The evaluation ran too many operations.
    Steps,
    /// Nested too deep.
    Depth,
    /// The caller's heap is full.
    Memory,
    /// The caller's node table is full.
    Nodes,
    /// The firmware's own Fatal operator.
    Fatal,
};

/// OperationRegion address spaces.
pub const Space = enum(u8) {
    memory = 0,
    io = 1,
    pci = 2,
    ec = 3,
    smbus = 4,
    cmos = 5,
    pci_bar = 6,
    ipmi = 7,
    gpio = 8,
    serial = 9,
    pcc = 10,
    _,
};

/// What the interpreter needs from the system. PCI configuration addresses
/// are packed: see pciAddress.
pub const Host = struct {
    ctx: *anyopaque,
    /// `bits` is 8, 16, 32 or 64; the address is a multiple of nothing.
    read: *const fn (ctx: *anyopaque, space: Space, address: u64, bits: u8) Error!u64,
    write: *const fn (ctx: *anyopaque, space: Space, address: u64, bits: u8, value: u64) Error!void,
    now: *const fn (ctx: *anyopaque) u64,
    /// Wait this many microseconds, giving the processor to others.
    sleep: *const fn (ctx: *anyopaque, us: u64) void,
    notify: *const fn (ctx: *anyopaque, node: Id, value: u32) void,
    /// Take (true) or give back (false) the lock shared with the firmware
    /// (the FACS global lock). False: it could not be taken in time.
    global_lock: *const fn (ctx: *anyopaque, take: bool) bool,
    /// Called every few hundred operations: a chance to let others run.
    tick: ?*const fn (ctx: *anyopaque) void = null,
    /// Firmware memory with a table in it, for the Load operator.
    table: ?*const fn (ctx: *anyopaque, address: u64) ?[]const u8 = null,
};

/// segment, bus, device, function and register in the u64 Host gets for
/// Space.pci.
pub fn pciAddress(segment: u16, bus: u8, device: u8, function: u8, register: u16) u64 {
    return (@as(u64, segment) << 32) | (@as(u64, bus) << 24) | (@as(u64, device & 31) << 19) |
        (@as(u64, function & 7) << 16) | register;
}

/// A node of the namespace. The root is 0.
pub const Id = u32;
pub const ROOT: Id = 0;
const NONE: u32 = 0xffff_ffff;

pub const Value = struct {
    kind: Kind = .none,
    /// The heap object, node or slot.
    at: u32 = 0,
    /// The integer, or a reference's index.
    n: u64 = 0,

    pub const Kind = enum(u8) {
        none,
        int,
        str,
        buf,
        pkg,
        /// References: to a named object, a local or argument, an element
        /// of a package, a byte of a buffer.
        node,
        slot,
        pkg_elem,
        buf_elem,
    };

    pub fn integer(v: u64) Value {
        return .{ .kind = .int, .n = v };
    }
};

const Code = struct { table: u32, from: u32, end: u32 };

const Region = struct {
    space: Space,
    ready: bool,
    /// Where its base and length are, until first used.
    code: Code,
    base: u64 = 0,
    len: u64 = 0,
};

const FieldFlags = packed struct(u8) { access: u4 = 0, lock: bool = false, update: u2 = 0, _: u1 = 0 };

const Field = struct {
    /// The region; for an index field, the data register.
    on: Id,
    /// An index field's index register, a bank field's bank register.
    select: Id = NONE,
    bank: u64 = 0,
    kind: enum(u8) { region, index, bank } = .region,
    flags: FieldFlags,
    offset: u32,
    bits: u32,
};

pub const Object = union(enum) {
    /// A name for others to sit under (\_SB, \_GPE).
    scope,
    device,
    processor,
    power,
    thermal,
    /// A Name whose value is still in the table (evaluated when first used).
    lazy: Code,
    name: Value,
    method: struct { code: Code, args: u8 },
    /// _OSI, the one method the interpreter provides.
    osi,
    region: Region,
    field: Field,
    buffer_field: struct { obj: Value, offset: u32, bits: u32 },
    mutex: u32,
    global_mutex: u32,
    event: u32,
    alias: Id,
};

pub const Node = struct {
    name: u32,
    parent: Id,
    next: u32,
    object: Object,
};

const Obj = extern struct { len: u32, moved: u32 };

pub const SLOTS_PER_CALL = 15;

pub const Storage = struct {
    nodes: []Node,
    /// The hash table's heads; a power of two.
    buckets: []u32,
    heap: []align(16) u8,
    /// SLOTS_PER_CALL for each nested call allowed.
    slots: []Value,
};

pub const Limits = struct {
    steps: u32 = 2_000_000,
    us: u64 = 10_000_000,
    /// Nested expressions, blocks and calls together (the C-like stack this
    /// takes is about 1 KiB for each).
    depth: u32 = 160,
};

const Cur = struct { table: u32, code: []const u8, p: usize, end: usize };
const Ctx = struct { scope: Id, slots: u32, module: bool };
const Flow = enum { on, stop, again, back };
const Path = struct { root: bool = false, up: u8 = 0, segs: []const u8 = &.{} };

pub const MAX_TABLES = 64;

pub const Vm = struct {
    nodes: []Node,
    count: u32 = 0,
    buckets: []u32,
    heap: []align(16) u8,
    /// The half in use, and how much of it.
    half: usize = 0,
    used: usize = 0,
    slots: []Value,
    slots_used: u32 = 0,
    host: Host,
    limits: Limits = .{},
    tables: [MAX_TABLES][]const u8 = undefined,
    table_count: u32 = 0,
    /// Tables a method asked for with Load, taken in after it returns.
    pending: [8][]const u8 = undefined,
    pending_count: u32 = 0,
    /// A DSDT of revision 1 has 32-bit integers, and so has everything else.
    narrow: bool = false,

    steps: u32 = 0,
    depth: u32 = 0,
    deadline: u64 = 0,
    running: bool = false,
    result: Value = .{},
    global_held: u32 = 0,
    /// Module-level terms that could not be run and were passed over.
    skipped: u32 = 0,
    /// Where the first error of the last evaluation was.
    fault: Fault = .{},
    peak_heap: usize = 0,
    /// The deepest nesting and the most stack an evaluation took so far.
    peak_depth: u32 = 0,

    pub const Fault = struct { set: bool = false, err: ?Error = null, table: u32 = 0, at: u32 = 0, name: u32 = 0 };

    pub fn init(storage: Storage, host: Host) Error!Vm {
        std.debug.assert(std.math.isPowerOfTwo(storage.buckets.len));
        var vm = Vm{ .nodes = storage.nodes, .buckets = storage.buckets, .heap = storage.heap, .slots = storage.slots, .host = host };
        @memset(vm.buckets, NONE);
        if (vm.nodes.len == 0) return error.Nodes;
        vm.nodes[0] = .{ .name = seg("\\___"), .parent = NONE, .next = NONE, .object = .scope };
        vm.count = 1;
        for ([_]*const [4]u8{ "_SB_", "_GPE", "_PR_", "_SI_", "_TZ_" }) |n| _ = try vm.make(ROOT, seg(n), .scope);
        _ = try vm.make(ROOT, seg("_REV"), .{ .name = .integer(2) });
        _ = try vm.make(ROOT, seg("_OSI"), .osi);
        _ = try vm.make(ROOT, seg("_GL_"), .{ .global_mutex = 0 });
        _ = try vm.make(ROOT, seg("_OS_"), .{ .name = try vm.newBytes(.str, "Microsoft Windows NT") });
        return vm;
    }

    // ── Tables ──────────────────────────────────────────────────────────

    /// Take in a whole DSDT or SSDT, header included (it must stay where it
    /// is). The DSDT first. Terms that cannot be run are counted in
    /// `skipped` and passed over.
    pub fn load(vm: *Vm, table: []const u8) Error!void {
        if (table.len < 36 or std.mem.readInt(u32, table[4..8], .little) != table.len) return error.Bad;
        var sum: u8 = 0;
        for (table) |b| sum +%= b;
        if (sum != 0) return error.Bad;
        const dsdt = std.mem.eql(u8, table[0..4], "DSDT");
        if (!dsdt and !std.mem.eql(u8, table[0..4], "SSDT") and !std.mem.eql(u8, table[0..4], "PSDT")) return error.Bad;
        if (vm.table_count == MAX_TABLES) return error.Memory;
        if (dsdt) vm.narrow = table[8] < 2;
        const id = vm.table_count;
        vm.tables[id] = table;
        vm.table_count += 1;
        try vm.begin();
        defer vm.finish();
        var c = Cur{ .table = id, .code = table, .p = 36, .end = table.len };
        _ = try vm.block(&c, .{ .scope = ROOT, .slots = NONE, .module = true });
    }

    fn begin(vm: *Vm) Error!void {
        if (vm.running) return error.Bad;
        vm.running = true;
        vm.steps = 0;
        vm.depth = 0;
        vm.fault = .{};
        vm.result = .{};
        vm.deadline = vm.host.now(vm.host.ctx) +| vm.limits.us;
        if (vm.used > vm.heap.len / 4) vm.collect();
    }

    /// Everything an evaluation may leave behind, taken back.
    fn finish(vm: *Vm) void {
        vm.running = false;
        if (vm.global_held != 0) {
            vm.global_held = 0;
            _ = vm.host.global_lock(vm.host.ctx, false);
        }
    }

    fn halfLen(vm: *const Vm) usize {
        return (vm.heap.len / 2) & ~@as(usize, 15);
    }

    // ── The namespace ───────────────────────────────────────────────────

    fn hash(vm: *const Vm, parent: Id, name: u32) usize {
        const h = ((@as(u64, parent) << 32) | name) *% 0x9e37_79b9_7f4a_7c15;
        return @intCast((h >> 32) & (vm.buckets.len - 1));
    }

    fn make(vm: *Vm, parent: Id, name: u32, what: Object) Error!Id {
        if (vm.count >= vm.nodes.len) return error.Nodes;
        const id = vm.count;
        const h = vm.hash(parent, name);
        vm.nodes[id] = .{ .name = name, .parent = parent, .next = vm.buckets[h], .object = what };
        vm.buckets[h] = id;
        vm.count += 1;
        return id;
    }

    /// Take the newest nodes back, newest first (each is its chain's head).
    fn dropTo(vm: *Vm, count: u32) void {
        while (vm.count > count) {
            vm.count -= 1;
            const n = &vm.nodes[vm.count];
            vm.buckets[vm.hash(n.parent, n.name)] = n.next;
        }
    }

    fn childNamed(vm: *const Vm, parent: Id, name: u32) ?Id {
        var i = vm.buckets[vm.hash(parent, name)];
        while (i != NONE) : (i = vm.nodes[i].next) {
            if (vm.nodes[i].name == name and vm.nodes[i].parent == parent) return i;
        }
        return null;
    }

    /// The object `name` ("_STA") directly under `parent`.
    pub fn child(vm: *const Vm, parent: Id, name: *const [4]u8) ?Id {
        return vm.unalias(vm.childNamed(parent, seg(name)) orelse return null);
    }

    fn unalias(vm: *const Vm, id: Id) Id {
        var i = id;
        var n: u32 = 0;
        while (n < 8) : (n += 1) switch (vm.nodes[i].object) {
            .alias => |to| i = to,
            else => return i,
        };
        return i;
    }

    /// A node by its full path as ASL writes it: "\\_SB.PC00.LPCB".
    pub fn find(vm: *const Vm, path: []const u8) ?Id {
        var at: Id = ROOT;
        var it = std.mem.tokenizeScalar(u8, if (path.len > 0 and path[0] == '\\') path[1..] else path, '.');
        while (it.next()) |part| {
            if (part.len > 4) return null;
            var s: [4]u8 = "____".*;
            @memcpy(s[0..part.len], part);
            at = vm.unalias(vm.childNamed(at, seg(&s)) orelse return null);
        }
        return at;
    }

    pub fn object(vm: *const Vm, id: Id) *const Object {
        return &vm.nodes[id].object;
    }

    pub fn nameOf(vm: *const Vm, id: Id) [4]u8 {
        return @bitCast(vm.nodes[id].name);
    }

    pub fn parentOf(vm: *const Vm, id: Id) ?Id {
        return if (id == ROOT or id >= vm.count) null else vm.nodes[id].parent;
    }

    /// `id`'s full path, for a log line.
    pub fn pathText(vm: *const Vm, id: Id, out: []u8) []const u8 {
        var chain: [16]Id = undefined;
        var n: usize = 0;
        var i = id;
        while (i != ROOT and n < chain.len and i < vm.count) : (n += 1) {
            chain[n] = i;
            i = vm.nodes[i].parent;
        }
        var w: usize = 0;
        if (out.len == 0) return out;
        out[0] = '\\';
        w = 1;
        while (n > 0) {
            n -= 1;
            const s: [4]u8 = @bitCast(vm.nodes[chain[n]].name);
            const t = std.mem.trimEnd(u8, &s, "_");
            if (w + t.len + 1 > out.len) break;
            if (w > 1) {
                out[w] = '.';
                w += 1;
            }
            @memcpy(out[w..][0..t.len], t);
            w += t.len;
        }
        return out[0..w];
    }

    fn lookup(vm: *const Vm, scope: Id, path: Path) ?Id {
        var at: Id = if (path.root) ROOT else scope;
        for (0..path.up) |_| {
            if (at == ROOT) return null;
            at = vm.nodes[at].parent;
        }
        if (path.segs.len == 4 and !path.root and path.up == 0) {
            // A lone name is searched for up to the root.
            const name = std.mem.readInt(u32, path.segs[0..4], .little);
            while (true) {
                if (vm.childNamed(at, name)) |i| return vm.unalias(i);
                if (at == ROOT) return null;
                at = vm.nodes[at].parent;
            }
        }
        var i: usize = 0;
        while (i < path.segs.len) : (i += 4) {
            at = vm.unalias(vm.childNamed(at, std.mem.readInt(u32, path.segs[i..][0..4], .little)) orelse return null);
        }
        return at;
    }

    fn resolve(vm: *Vm, c: *const Cur, scope: Id, path: Path) Error!Id {
        return vm.lookup(scope, path) orelse {
            if (!vm.fault.set) vm.fault = .{ .set = true, .err = error.NotFound, .table = c.table, .at = @intCast(c.p), .name = if (path.segs.len >= 4) std.mem.readInt(u32, path.segs[path.segs.len - 4 ..][0..4], .little) else 0 };
            return error.NotFound;
        };
    }

    /// Make a named object. One that a table defines twice keeps its first
    /// definition; inside a method the new one hides it until the return.
    fn define(vm: *Vm, c: *const Cur, x: Ctx, path: Path, obj: Object) Error!Id {
        if (path.segs.len == 0) return error.Bad;
        const parent = try vm.resolve(c, x.scope, .{ .root = path.root or false, .up = path.up, .segs = if (path.segs.len == 4) &.{} else path.segs[0 .. path.segs.len - 4] });
        const name = std.mem.readInt(u32, path.segs[path.segs.len - 4 ..][0..4], .little);
        if (x.module) if (vm.childNamed(parent, name)) |i| return i;
        return vm.make(parent, name, obj);
    }

    // ── The heap ────────────────────────────────────────────────────────

    fn newObject(vm: *Vm, len: usize, size: usize) Error!u32 {
        const at = vm.half + vm.used;
        const need = (@sizeOf(Obj) + (std.math.add(usize, size, 15) catch return error.Memory)) & ~@as(usize, 7);
        if (need > vm.halfLen() - vm.used) return error.Memory;
        vm.used += need;
        vm.peak_heap = @max(vm.peak_heap, vm.used);
        const o: *Obj = @ptrCast(@alignCast(&vm.heap[at]));
        o.* = .{ .len = @intCast(len), .moved = NONE };
        return @intCast(at);
    }

    fn header(vm: *const Vm, at: u32) *Obj {
        return @ptrCast(@alignCast(&vm.heap[at]));
    }

    /// The bytes of a string or buffer.
    pub fn bytes(vm: *const Vm, v: Value) []u8 {
        if (v.kind != .str and v.kind != .buf) return &.{};
        const o = vm.header(v.at);
        return vm.heap[v.at + @sizeOf(Obj) ..][0..o.len];
    }

    /// A package's elements.
    pub fn elements(vm: *const Vm, v: Value) []Value {
        if (v.kind != .pkg) return &.{};
        const o = vm.header(v.at);
        const p: [*]Value = @ptrCast(@alignCast(&vm.heap[v.at + @sizeOf(Obj)]));
        return p[0..o.len];
    }

    fn newZeroed(vm: *Vm, kind: Value.Kind, len: usize) Error!Value {
        const v = Value{ .kind = kind, .at = try vm.newObject(len, len) };
        @memset(vm.bytes(v), 0);
        return v;
    }

    fn newBytes(vm: *Vm, kind: Value.Kind, from: []const u8) Error!Value {
        const v = Value{ .kind = kind, .at = try vm.newObject(from.len, from.len) };
        std.mem.copyForwards(u8, vm.bytes(v), from);
        return v;
    }

    /// A buffer or string to pass to `call`, before it (not kept after).
    pub fn argument(vm: *Vm, kind: Value.Kind, from: []const u8) Error!Value {
        // (room made now: `call` must not collect with this in hand)
        if (vm.used > vm.heap.len / 4) vm.collect();
        return vm.newBytes(kind, from);
    }

    fn newPackage(vm: *Vm, len: usize) Error!Value {
        const v = Value{ .kind = .pkg, .at = try vm.newObject(len, len * @sizeOf(Value)) };
        @memset(vm.elements(v), .{});
        return v;
    }

    fn copy(vm: *Vm, v: Value, depth: u32) Error!Value {
        switch (v.kind) {
            .str, .buf => return vm.newBytes(v.kind, vm.bytes(v)),
            .pkg => {
                if (depth > 12) return error.Depth;
                const n = vm.elements(v).len;
                const to = try vm.newPackage(n);
                for (0..n) |i| vm.elements(to)[i] = try vm.copy(vm.elements(v)[i], depth + 1);
                return to;
            },
            else => return v,
        }
    }

    /// Between evaluations: only what the namespace holds is kept.
    fn collect(vm: *Vm) void {
        const to: usize = if (vm.half == 0) vm.halfLen() else 0;
        vm.half = to;
        vm.used = 0;
        for (vm.nodes[0..vm.count]) |*n| switch (n.object) {
            .name => |*v| v.* = vm.move(v.*, 0),
            .buffer_field => |*f| f.obj = vm.move(f.obj, 0),
            else => {},
        };
    }

    fn move(vm: *Vm, v: Value, depth: u32) Value {
        const is_pkg = switch (v.kind) {
            .str, .buf, .buf_elem => false,
            .pkg, .pkg_elem => true,
            .slot => return .{},
            else => return v,
        };
        if (depth > 40) return .{};
        const o = vm.header(v.at);
        var r = v;
        if (o.moved != NONE) {
            r.at = o.moved;
            return r;
        }
        const size = if (is_pkg) @as(usize, o.len) * @sizeOf(Value) else o.len;
        // (it fits: this half holds no more than the other did)
        r.at = vm.newObject(o.len, size) catch return .{};
        o.moved = r.at;
        std.mem.copyForwards(u8, vm.heap[r.at + @sizeOf(Obj) ..][0..size], vm.heap[v.at + @sizeOf(Obj) ..][0..size]);
        if (is_pkg) {
            const p = Value{ .kind = .pkg, .at = r.at };
            for (0..o.len) |i| vm.elements(p)[i] = vm.move(vm.elements(p)[i], depth + 1);
        }
        return r;
    }

    // ── Evaluating from outside ─────────────────────────────────────────

    /// The value of a named object: a method run with `args`, a name or a
    /// field read.
    pub fn call(vm: *Vm, id: Id, args: []const Value) Error!Value {
        if (args.len > 7) return error.Range;
        var keep = false;
        for (args) |a| keep = keep or a.kind != .int;
        if (keep) {
            // (an argument on the heap: no collection between it and the call)
            const used = vm.used;
            vm.used = 0;
            const r = vm.begin();
            vm.used = used;
            try r;
        } else try vm.begin();
        defer vm.after();
        const c = Cur{ .table = 0, .code = &.{}, .p = 0, .end = 0 };
        const i = vm.unalias(id);
        return switch (vm.nodes[i].object) {
            .method => vm.invoke(&c, i, args),
            else => vm.loadNode(i),
        };
    }

    /// After a method: its nodes went with its frame; now what it loaded.
    fn after(vm: *Vm) void {
        vm.finish();
        if (vm.pending_count == 0) return;
        const n = vm.pending_count;
        vm.pending_count = 0;
        // (values the call returned stay where they are: no collection yet)
        const kept = vm.used;
        for (vm.pending[0..n]) |t| {
            // (loading may collect once the heap is that full)
            if (vm.used > vm.heap.len / 4) vm.skipped += 1 else vm.load(t) catch {
                vm.skipped += 1;
            };
        }
        std.debug.assert(vm.used >= kept);
    }

    /// `call`, its result as an integer.
    pub fn callInt(vm: *Vm, id: Id, args: []const Value) Error!u64 {
        return vm.toInt(try vm.call(id, args));
    }

    /// A package element (references followed), or none.
    pub fn element(vm: *Vm, v: Value, i: usize) Value {
        const e = vm.elements(v);
        if (i >= e.len) return .{};
        return vm.follow(e[i]) catch .{};
    }

    // ── Conversions ─────────────────────────────────────────────────────

    fn mask(vm: *const Vm) u64 {
        return if (vm.narrow) 0xffff_ffff else ~@as(u64, 0);
    }

    fn intBytes(vm: *const Vm) usize {
        return if (vm.narrow) 4 else 8;
    }

    fn boolean(vm: *const Vm, b: bool) Value {
        return .integer(if (b) vm.mask() else 0);
    }

    /// What a reference refers to; any other value as it is.
    fn follow(vm: *Vm, v0: Value) Error!Value {
        var v = v0;
        for (0..8) |_| switch (v.kind) {
            .node => {
                if (v.at >= vm.count) return error.Range;
                const got = try vm.loadNode(v.at);
                if (got.kind == .node and got.at == v.at) return got; // a device
                v = got;
            },
            .slot => {
                if (v.at >= vm.slots_used) return error.Range;
                v = vm.slots[v.at];
            },
            .pkg_elem => {
                const e = vm.elements(.{ .kind = .pkg, .at = v.at });
                if (v.n >= e.len) return error.Range;
                v = e[@intCast(v.n)];
            },
            .buf_elem => {
                const b = vm.bytes(.{ .kind = .buf, .at = v.at });
                if (v.n >= b.len) return error.Range;
                return .integer(b[@intCast(v.n)]);
            },
            else => return v,
        };
        return error.Depth;
    }

    pub fn toInt(vm: *Vm, v0: Value) Error!u64 {
        const v = try vm.follow(v0);
        switch (v.kind) {
            .int => return v.n & vm.mask(),
            .buf => {
                const b = vm.bytes(v);
                if (b.len == 0) return error.Type;
                var r: u64 = 0;
                for (b[0..@min(b.len, vm.intBytes())], 0..) |x, i| r |= @as(u64, x) << @intCast(i * 8);
                return r;
            },
            .str => return parse(vm.bytes(v), 16, vm.intBytes() * 2),
            else => return error.Type,
        }
    }

    fn toBytes(vm: *Vm, v0: Value, kind: Value.Kind) Error!Value {
        const v = try vm.follow(v0);
        if (v.kind == kind) return v;
        switch (v.kind) {
            .int => {
                if (kind == .buf) {
                    var b: [8]u8 = undefined;
                    std.mem.writeInt(u64, &b, v.n, .little);
                    return vm.newBytes(.buf, b[0..vm.intBytes()]);
                }
                var t: [16]u8 = undefined;
                const s = if (vm.narrow)
                    std.fmt.bufPrint(&t, "{X:0>8}", .{v.n & vm.mask()})
                else
                    std.fmt.bufPrint(&t, "{X:0>16}", .{v.n});
                return vm.newBytes(.str, s catch unreachable);
            },
            .str => {
                // (to a buffer with its closing zero, as ACPI has it)
                const n = vm.bytes(v).len;
                const r = try vm.newZeroed(.buf, n + 1);
                @memcpy(vm.bytes(r)[0..n], vm.bytes(v));
                return r;
            },
            .buf => return vm.spell(v, .hex_list),
            else => return error.Type,
        }
    }

    const Spelling = enum { hex_list, hex, decimal };

    /// A value as text: "0x1F", "31", or a buffer's bytes in a list.
    fn spell(vm: *Vm, v: Value, how: Spelling) Error!Value {
        if (v.kind == .str) return v;
        if (v.kind == .int) {
            var t: [24]u8 = undefined;
            const s = (if (how == .decimal) std.fmt.bufPrint(&t, "{d}", .{v.n}) else std.fmt.bufPrint(&t, "0x{X}", .{v.n})) catch unreachable;
            return vm.newBytes(.str, s);
        }
        if (v.kind != .buf) return error.Type;
        const n = vm.bytes(v).len;
        const r = Value{ .kind = .str, .at = try vm.newObject(n * 5, n * 5) };
        var w: usize = 0;
        for (0..n) |i| {
            const b = vm.bytes(v)[i];
            const out = vm.bytes(r)[w..];
            const s = switch (how) {
                .hex_list => std.fmt.bufPrint(out, "{X:0>2}{s}", .{ b, if (i + 1 < n) " " else "" }),
                .hex => std.fmt.bufPrint(out, "0x{X:0>2}{s}", .{ b, if (i + 1 < n) "," else "" }),
                .decimal => std.fmt.bufPrint(out, "{d}{s}", .{ b, if (i + 1 < n) "," else "" }),
            } catch return error.Range;
            w += s.len;
        }
        vm.header(r.at).len = @intCast(w);
        return r;
    }

    // ── Regions and fields ──────────────────────────────────────────────

    fn regionOf(vm: *Vm, id: Id) Error!*Region {
        if (id >= vm.count or vm.nodes[id].object != .region) return error.Type;
        const r = &vm.nodes[id].object.region;
        if (r.ready) return r;
        const code = r.code;
        var c = vm.cursor(code);
        const x = Ctx{ .scope = vm.nodes[id].parent, .slots = NONE, .module = false };
        const base = try vm.toInt(try vm.eval(&c, x));
        const len = try vm.toInt(try vm.eval(&c, x));
        const q = &vm.nodes[id].object.region;
        q.base = base;
        q.len = len;
        try vm.placePci(id);
        q.ready = true;
        return q;
    }

    /// A PCI_Config region's base: which function it is, from the devices
    /// above it.
    fn placePci(vm: *Vm, id: Id) Error!void {
        const r = &vm.nodes[id].object.region;
        if (r.space != .pci) return;
        const at = try vm.pciOf(vm.nodes[id].parent, 0);
        vm.nodes[id].object.region.base = at | (r.base & 0xffff);
    }

    /// The PCI function of the device `id` is in: its _ADR, on the bus of
    /// the bridge above it (its secondary bus number) or of the root (_BBN).
    fn pciOf(vm: *Vm, id0: Id, depth: u32) Error!u64 {
        if (depth > 8) return error.Depth;
        var id = id0;
        while (vm.nodes[id].object != .device or vm.child(id, "_ADR") == null) {
            if (id == ROOT) return error.NotFound;
            if (vm.isRootBridge(id)) return pciAddress(0, try vm.intUnder(id, "_BBN"), 0, 0, 0);
            id = vm.nodes[id].parent;
        }
        const adr = try vm.toInt(try vm.value(vm.child(id, "_ADR").?));
        var bus: u8 = 0;
        var segment: u16 = 0;
        // (the root bridge's own _ADR, when it has one, is on its own bus)
        var up = if (vm.isRootBridge(id)) id else vm.nodes[id].parent;
        while (up != ROOT) : (up = vm.nodes[up].parent) {
            if (vm.isRootBridge(up)) {
                bus = try vm.intUnder(up, "_BBN");
                segment = try vm.intUnder(up, "_SEG");
                break;
            }
            if (vm.nodes[up].object == .device and vm.child(up, "_ADR") != null) {
                const b = try vm.pciOf(up, depth + 1);
                bus = @truncate(try vm.host.read(vm.host.ctx, .pci, b | 0x19, 8));
                segment = @truncate(b >> 32);
                if (bus == 0 or bus == 0xff) return error.Io;
                break;
            }
        }
        return pciAddress(segment, bus, @truncate(adr >> 16), @truncate(adr), 0);
    }

    fn intUnder(vm: *Vm, id: Id, name: *const [4]u8) Error!u8 {
        const n = vm.child(id, name) orelse return 0;
        return @truncate(try vm.toInt(try vm.value(n)));
    }

    /// Read a node, running it when it is a method without arguments.
    fn value(vm: *Vm, id: Id) Error!Value {
        const c = Cur{ .table = 0, .code = &.{}, .p = 0, .end = 0 };
        if (vm.nodes[id].object == .method) return vm.invoke(&c, id, &.{});
        return vm.loadNode(id);
    }

    fn isRootBridge(vm: *Vm, id: Id) bool {
        return vm.hasId(id, "PNP0A08") or vm.hasId(id, "PNP0A03");
    }

    /// A device's _HID or _CID is `want` ("PNP0C0A"). Only identifiers that
    /// are plain names: no method is run for this.
    pub fn hasId(vm: *Vm, id: Id, want: []const u8) bool {
        for ([_]*const [4]u8{ "_HID", "_CID" }) |n| {
            const i = vm.child(id, n) orelse continue;
            switch (vm.nodes[i].object) {
                .lazy, .name => {},
                else => continue,
            }
            const v = vm.loadNode(i) catch continue;
            if (vm.idMatches(v, want)) return true;
            for (0..vm.elements(v).len) |k| if (vm.idMatches(vm.elements(v)[k], want)) return true;
        }
        return false;
    }

    fn idMatches(vm: *Vm, v: Value, want: []const u8) bool {
        if (v.kind == .str) return std.mem.eql(u8, vm.bytes(v), want);
        if (v.kind != .int) return false;
        const text = eisaId(@truncate(v.n));
        return std.mem.eql(u8, &text, want);
    }

    fn unitBits(vm: *Vm, f: Field) Error!u32 {
        const w: u32 = switch (f.flags.access) {
            2 => 16,
            3 => 32,
            4 => 64,
            else => 8, // (any access is by bytes, as ACPICA does)
        };
        if (f.kind == .index) return w;
        const r = try vm.regionOf(f.on);
        if (r.space == .ec) return 8;
        // (a unit past the region's end, which some firmware has: by bytes)
        const units = std.math.divCeil(u64, @as(u64, f.offset) + f.bits, w) catch unreachable;
        if (units * w / 8 > r.len) return 8;
        return if (r.space != .memory) @min(w, 32) else w;
    }

    fn unitRead(vm: *Vm, f: Field, at: u64, w: u32) Error!u64 {
        if (f.kind == .index) {
            try vm.storeNode(f.select, .integer(at));
            return vm.toInt(try vm.loadNode(f.on));
        }
        const r = try vm.regionOf(f.on);
        if (at + w / 8 > r.len) return error.Range;
        return vm.host.read(vm.host.ctx, r.space, r.base +% at, @intCast(w));
    }

    fn unitWrite(vm: *Vm, f: Field, at: u64, w: u32, v: u64) Error!void {
        if (f.kind == .index) {
            try vm.storeNode(f.select, .integer(at));
            return vm.storeNode(f.on, .integer(v));
        }
        const r = try vm.regionOf(f.on);
        if (at + w / 8 > r.len) return error.Range;
        return vm.host.write(vm.host.ctx, r.space, r.base +% at, @intCast(w), v);
    }

    fn globalTake(vm: *Vm) Error!void {
        if (vm.global_held == 0 and !vm.host.global_lock(vm.host.ctx, true)) return error.Timeout;
        vm.global_held += 1;
    }

    fn globalGive(vm: *Vm) void {
        if (vm.global_held == 0) return;
        vm.global_held -= 1;
        if (vm.global_held == 0) _ = vm.host.global_lock(vm.host.ctx, false);
    }

    fn fieldRead(vm: *Vm, f: Field) Error!Value {
        try vm.nest();
        defer vm.depth -= 1;
        if (f.flags.lock) try vm.globalTake();
        defer if (f.flags.lock) vm.globalGive();
        if (f.kind == .bank) try vm.storeNode(f.select, .integer(f.bank));
        const w = try vm.unitBits(f);
        const wide = f.bits > vm.intBytes() * 8;
        const out: Value = if (wide) try vm.newZeroed(.buf, (f.bits + 7) / 8) else .{};
        var small: [8]u8 = @splat(0);
        const first = f.offset / w;
        const last = (f.offset + f.bits - 1) / w;
        var i = first;
        while (i <= last) : (i += 1) {
            try vm.step();
            const p = piece(f, i, w);
            const raw = try vm.unitRead(f, @as(u64, i) * w / 8, w);
            putBits(if (wide) vm.bytes(out) else &small, p.at, p.n, raw >> @intCast(p.shift));
        }
        return if (wide) out else .integer(std.mem.readInt(u64, &small, .little));
    }

    fn fieldWrite(vm: *Vm, f: Field, v0: Value) Error!void {
        try vm.nest();
        defer vm.depth -= 1;
        const v = try vm.follow(v0);
        if (v.kind != .int and v.kind != .str and v.kind != .buf) return error.Type;
        var small: [8]u8 = undefined;
        std.mem.writeInt(u64, &small, v.n, .little);
        if (f.flags.lock) try vm.globalTake();
        defer if (f.flags.lock) vm.globalGive();
        if (f.kind == .bank) try vm.storeNode(f.select, .integer(f.bank));
        const w = try vm.unitBits(f);
        const last = (f.offset + f.bits - 1) / w;
        var i = f.offset / w;
        while (i <= last) : (i += 1) {
            try vm.step();
            const p = piece(f, i, w);
            var raw = getBits(if (v.kind == .int) &small else vm.bytes(v), p.at, p.n) << @intCast(p.shift);
            if (p.n < w) {
                const inside = ones(p.n) << @intCast(p.shift);
                switch (f.flags.update) {
                    0 => raw |= try vm.unitRead(f, @as(u64, i) * w / 8, w) & ~inside,
                    1 => raw |= ones(w) & ~inside,
                    else => {},
                }
            }
            try vm.unitWrite(f, @as(u64, i) * w / 8, w, raw);
        }
    }

    // ── Reading and storing objects ─────────────────────────────────────

    fn loadNode(vm: *Vm, id0: Id) Error!Value {
        const id = vm.unalias(id0);
        switch (vm.nodes[id].object) {
            .name => |v| return v,
            .lazy => |code| {
                var c = vm.cursor(code);
                const v = try vm.eval(&c, .{ .scope = vm.nodes[id].parent, .slots = NONE, .module = true });
                vm.nodes[id].object = .{ .name = v };
                return v;
            },
            .field => |f| return vm.fieldRead(f),
            .buffer_field => |f| {
                const b = vm.bytes(f.obj);
                if ((@as(usize, f.offset) + f.bits + 7) / 8 > b.len) return error.Range;
                if (f.bits <= vm.intBytes() * 8) return .integer(getBits(b, f.offset, f.bits));
                const out = try vm.newZeroed(.buf, (f.bits + 7) / 8);
                var at: u32 = 0;
                while (at < f.bits) : (at += 8) {
                    const n = @min(8, f.bits - at);
                    putBits(vm.bytes(out), at, n, getBits(vm.bytes(f.obj), f.offset + at, n));
                }
                return out;
            },
            else => return .{ .kind = .node, .at = id },
        }
    }

    fn storeNode(vm: *Vm, id0: Id, v0: Value) Error!void {
        const id = vm.unalias(id0);
        if (vm.nodes[id].object == .lazy) _ = try vm.loadNode(id);
        switch (vm.nodes[id].object) {
            .field => |f| return vm.fieldWrite(f, v0),
            .buffer_field => |f| {
                const v = try vm.follow(v0);
                var small: [8]u8 = undefined;
                std.mem.writeInt(u64, &small, v.n, .little);
                if (v.kind != .int and v.kind != .str and v.kind != .buf) return error.Type;
                const from = if (v.kind == .int) &small else vm.bytes(v);
                if ((@as(usize, f.offset) + f.bits + 7) / 8 > vm.bytes(f.obj).len) return error.Range;
                var at: u32 = 0;
                while (at < f.bits) : (at += 8) {
                    const n = @min(8, f.bits - at);
                    putBits(vm.bytes(f.obj), f.offset + at, n, getBits(from, at, n));
                }
            },
            .name => |old| {
                const new: Value = switch (old.kind) {
                    .int => .integer(try vm.toInt(v0)),
                    .str => try vm.copy(try vm.toBytes(v0, .str), 0),
                    .buf => blk: {
                        const v = try vm.toBytes(v0, .buf);
                        const to = vm.bytes(old);
                        if (to.len == 0) break :blk try vm.copy(v, 0);
                        // (a buffer keeps its length and its place: fields
                        // made on it go on seeing it)
                        const from = vm.bytes(v);
                        const n = @min(to.len, from.len);
                        std.mem.copyForwards(u8, to[0..n], from[0..n]);
                        @memset(to[n..], 0);
                        break :blk old;
                    },
                    else => try vm.copy(v0, 0),
                };
                vm.nodes[id].object = .{ .name = new };
            },
            else => return error.Type,
        }
    }

    const Target = union(enum) { none, debug, slot: u32, node: Id, elem: Value };

    fn store(vm: *Vm, t: Target, v: Value) Error!void {
        switch (t) {
            .none, .debug => {},
            .node => |id| try vm.storeNode(id, v),
            .slot => |s| {
                // An argument that holds a reference is written through it.
                const old = vm.slots[s];
                if (s % SLOTS_PER_CALL >= 8) switch (old.kind) {
                    .node, .slot, .pkg_elem, .buf_elem => return vm.storeRef(old, v),
                    else => {},
                };
                vm.slots[s] = try vm.copy(v, 0);
            },
            .elem => |r| try vm.storeRef(r, v),
        }
    }

    fn storeRef(vm: *Vm, r: Value, v: Value) Error!void {
        switch (r.kind) {
            .node => {
                if (r.at >= vm.count) return error.Range;
                try vm.storeNode(r.at, v);
            },
            .slot => {
                if (r.at >= vm.slots_used) return error.Range;
                vm.slots[r.at] = try vm.copy(v, 0);
            },
            .pkg_elem => {
                const new = try vm.copy(v, 0);
                const e = vm.elements(.{ .kind = .pkg, .at = r.at });
                if (r.n >= e.len) return error.Range;
                e[@intCast(r.n)] = new;
            },
            .buf_elem => {
                const n = try vm.toInt(v);
                const b = vm.bytes(.{ .kind = .buf, .at = r.at });
                if (r.n >= b.len) return error.Range;
                b[@intCast(r.n)] = @truncate(n);
            },
            else => return error.Type,
        }
    }

    // ── The byte code ───────────────────────────────────────────────────

    fn cursor(vm: *const Vm, code: Code) Cur {
        return .{ .table = code.table, .code = vm.tables[code.table], .p = code.from, .end = code.end };
    }

    fn step(vm: *Vm) Error!void {
        vm.steps += 1;
        if (vm.steps > vm.limits.steps) return error.Steps;
        if (vm.steps & 255 == 0) {
            if (vm.host.tick) |f| f(vm.host.ctx);
            if (vm.host.now(vm.host.ctx) > vm.deadline) return error.Timeout;
        }
    }

    fn nest(vm: *Vm) Error!void {
        if (vm.depth >= vm.limits.depth) return error.Depth;
        vm.depth += 1;
        vm.peak_depth = @max(vm.peak_depth, vm.depth);
    }

    /// Run a term list to the cursor's end.
    fn block(vm: *Vm, c: *Cur, x: Ctx) Error!Flow {
        try vm.nest();
        defer vm.depth -= 1;
        while (c.p < c.end) {
            const at = c.p;
            const flow = vm.statement(c, x) catch |err| {
                if (!vm.fault.set) vm.fault = .{ .set = true, .err = err, .table = c.table, .at = @intCast(at) };
                if (!x.module) return err;
                switch (err) {
                    error.Memory, error.Nodes, error.Timeout, error.Steps => return err,
                    else => {},
                }
                // A table's own code: this term is left out, the rest goes
                // on (names of a table that is not there, mostly).
                vm.skipped += 1;
                c.p = at;
                vm.skip(c, x.scope) catch {
                    c.p = c.end;
                };
                continue;
            };
            if (flow != .on) return flow;
        }
        return .on;
    }

    fn statement(vm: *Vm, c: *Cur, x: Ctx) Error!Flow {
        try vm.step();
        switch (try peek(c)) {
            0xa0 => return vm.ifElse(c, x),
            0xa1 => { // an Else whose If is gone (skipped)
                c.p += 1;
                c.p = try pkgEnd(c);
            },
            0xa2 => return vm.whileLoop(c, x),
            0x9f => {
                c.p += 1;
                return .again;
            },
            0xa5 => {
                c.p += 1;
                return .stop;
            },
            0xa3, 0xcc => c.p += 1,
            0xa4 => {
                c.p += 1;
                vm.result = try vm.eval(c, x);
                return .back;
            },
            0x06, 0x08, 0x10, 0x14, 0x15 => try vm.declare(c, x),
            0x5b => {
                if (c.p + 1 >= c.end) return error.Bad;
                switch (c.code[c.p + 1]) {
                    0x01, 0x02, 0x80...0x88 => try vm.declareExt(c, x),
                    else => _ = try vm.eval(c, x),
                }
            },
            else => _ = try vm.eval(c, x),
        }
        return .on;
    }

    fn ifElse(vm: *Vm, c: *Cur, x: Ctx) Error!Flow {
        c.p += 1;
        const end = try pkgEnd(c);
        var body = c.*;
        body.end = end;
        const yes = try vm.toInt(try vm.eval(&body, x)) != 0;
        c.p = end;
        var other = c.*;
        var has_else = false;
        if (c.p < c.end and c.code[c.p] == 0xa1) {
            c.p += 1;
            const e = try pkgEnd(c);
            other = c.*;
            other.end = e;
            c.p = e;
            has_else = true;
        }
        if (yes) return vm.block(&body, x);
        return if (has_else) vm.block(&other, x) else .on;
    }

    fn whileLoop(vm: *Vm, c: *Cur, x: Ctx) Error!Flow {
        c.p += 1;
        const end = try pkgEnd(c);
        const start = c.p;
        c.p = end;
        while (true) {
            try vm.step();
            var body = c.*;
            body.p = start;
            body.end = end;
            if (try vm.toInt(try vm.eval(&body, x)) == 0) return .on;
            switch (try vm.block(&body, x)) {
                .stop => return .on,
                .back => return .back,
                .on, .again => {},
            }
        }
    }

    fn codeOf(c: *const Cur, from: usize, end: usize) Code {
        return .{ .table = c.table, .from = @intCast(from), .end = @intCast(end) };
    }

    fn declare(vm: *Vm, c: *Cur, x: Ctx) Error!void {
        const op = try byte(c);
        switch (op) {
            0x06 => {
                const from = try readPath(c);
                const to = try readPath(c);
                const id = try vm.resolve(c, x.scope, from);
                _ = try vm.define(c, x, to, .{ .alias = id });
            },
            0x08 => {
                const path = try readPath(c);
                if (x.module) {
                    const from = c.p;
                    try vm.skip(c, x.scope);
                    _ = try vm.define(c, x, path, .{ .lazy = codeOf(c, from, c.p) });
                } else {
                    const v = try vm.copy(try vm.eval(c, x), 0);
                    _ = try vm.define(c, x, path, .{ .name = v });
                }
            },
            0x10 => {
                const end = try pkgEnd(c);
                var body = c.*;
                body.end = end;
                const path = try readPath(&body);
                c.p = end;
                const id = try vm.resolve(c, x.scope, path);
                _ = try vm.block(&body, .{ .scope = id, .slots = x.slots, .module = x.module });
            },
            0x14 => {
                const end = try pkgEnd(c);
                var body = c.*;
                body.end = end;
                const path = try readPath(&body);
                const flags = try byte(&body);
                c.p = end;
                _ = try vm.define(c, x, path, .{ .method = .{ .code = codeOf(c, body.p, end), .args = flags & 7 } });
            },
            0x15 => {
                _ = try readPath(c);
                _ = try byte(c);
                _ = try byte(c);
            },
            else => return error.Bad,
        }
    }

    fn declareExt(vm: *Vm, c: *Cur, x: Ctx) Error!void {
        c.p += 1;
        const op = try byte(c);
        switch (op) {
            0x01 => {
                const path = try readPath(c);
                _ = try byte(c);
                _ = try vm.define(c, x, path, .{ .mutex = 0 });
            },
            0x02 => _ = try vm.define(c, x, try readPath(c), .{ .event = 0 }),
            0x80 => {
                const path = try readPath(c);
                const space: Space = @fromBackingInt(@intCast(try byte(c)));
                const from = c.p;
                try vm.skip(c, x.scope);
                try vm.skip(c, x.scope);
                const end = c.p;
                const id = try vm.define(c, x, path, .{ .region = .{ .space = space, .ready = false, .code = codeOf(c, from, end) } });
                if (x.module) return;
                // (in a method: its locals are only here now)
                var a = c.*;
                a.p = from;
                a.end = end;
                const base = try vm.toInt(try vm.eval(&a, x));
                const len = try vm.toInt(try vm.eval(&a, x));
                const r = &vm.nodes[id].object.region;
                r.base = base;
                r.len = len;
                try vm.placePci(id);
                vm.nodes[id].object.region.ready = true;
            },
            0x81, 0x86, 0x87 => try vm.fieldList(c, x, op),
            0x82, 0x83, 0x84, 0x85 => {
                const end = try pkgEnd(c);
                var body = c.*;
                body.end = end;
                const path = try readPath(&body);
                c.p = end;
                const skipped: usize = switch (op) {
                    0x83 => 6, // the processor's number and its block
                    0x84 => 3, // the power resource's level and order
                    else => 0,
                };
                if (body.p + skipped > end) return error.Bad;
                body.p += skipped;
                const id = try vm.define(c, x, path, switch (op) {
                    0x82 => .device,
                    0x83 => .processor,
                    0x84 => .power,
                    else => .thermal,
                });
                _ = try vm.block(&body, .{ .scope = id, .slots = x.slots, .module = x.module });
            },
            0x88 => { // DataTableRegion: never reached
                _ = try readPath(c);
                for (0..3) |_| try vm.skip(c, x.scope);
            },
            else => return error.Bad,
        }
    }

    fn fieldList(vm: *Vm, c: *Cur, x: Ctx, op: u8) Error!void {
        const end = try pkgEnd(c);
        var l = c.*;
        l.end = end;
        c.p = end;
        var f = Field{ .on = try vm.resolve(&l, x.scope, try readPath(&l)), .flags = .{}, .offset = 0, .bits = 0 };
        if (op == 0x86) {
            f.kind = .index;
            f.select = f.on;
            f.on = try vm.resolve(&l, x.scope, try readPath(&l));
        } else if (vm.nodes[f.on].object != .region) return error.Type;
        if (op == 0x87) {
            f.kind = .bank;
            f.select = try vm.resolve(&l, x.scope, try readPath(&l));
            f.bank = try vm.toInt(try vm.eval(&l, x));
        }
        f.flags = @bitCast(try byte(&l));
        var at: u32 = 0;
        while (l.p < l.end) {
            try vm.step();
            switch (l.code[l.p]) {
                0x00 => {
                    l.p += 1;
                    at = std.math.add(u32, at, try pkgLength(&l)) catch return error.Bad;
                },
                0x01, 0x03 => |k| {
                    l.p += 1;
                    f.flags.access = @truncate(try byte(&l));
                    _ = try byte(&l);
                    if (k == 3) _ = try byte(&l);
                },
                0x02 => { // a connection (GPIO, serial bus): not reached
                    l.p += 1;
                    if (try peek(&l) == 0x11) try vm.skip(&l, x.scope) else _ = try readPath(&l);
                },
                else => {
                    const path = try readPath(&l);
                    if (path.segs.len != 4) return error.Bad;
                    f.offset = at;
                    f.bits = try pkgLength(&l);
                    at = std.math.add(u32, at, f.bits) catch return error.Bad;
                    if (f.bits != 0) _ = try vm.define(&l, x, path, .{ .field = f });
                },
            }
        }
    }

    // ── Passing over a term without running it ──────────────────────────

    fn skip(vm: *Vm, c: *Cur, scope: Id) Error!void {
        try vm.nest();
        defer vm.depth -= 1;
        const op = try peek(c);
        if (isNameStart(op)) {
            const path = try readPath(c);
            const id = vm.lookup(scope, path) orelse return;
            if (vm.nodes[id].object == .method) {
                for (0..vm.nodes[id].object.method.args) |_| try vm.skip(c, scope);
            } else if (vm.nodes[id].object == .osi) try vm.skip(c, scope);
            return;
        }
        c.p += 1;
        const shape: []const u8 = switch (op) {
            0x00, 0x01, 0xff, 0x60...0x6e, 0x9f, 0xa3, 0xa5, 0xcc => "",
            0x0a => "b",
            0x0b => "bb",
            0x0c => "bbbb",
            0x0e => "bbbbbbbb",
            0x0d => {
                while (try byte(c) != 0) {}
                return;
            },
            0x11, 0x12, 0x13, 0x10, 0x14, 0xa0, 0xa1, 0xa2 => "p",
            0x06 => "nn",
            0x08 => "nt",
            0x15 => "nbb",
            0x70, 0x9d => "ts",
            0x71, 0x75, 0x76, 0x87, 0x8e => "s",
            0x72, 0x73, 0x74, 0x77, 0x79...0x7f, 0x84, 0x85, 0x88, 0x9c => "tts",
            0x78 => "ttss",
            0x80, 0x81, 0x82, 0x96...0x99 => "ts",
            0x83, 0x92, 0xa4 => "t",
            0x86 => "st",
            0x89 => "tbtbtt",
            0x8a...0x8d, 0x8f => "ttn",
            0x90, 0x91, 0x93...0x95 => "tt",
            0x9e => "ttts",
            0x5b => switch (try byte(c)) {
                0x01 => "nb",
                0x02 => "n",
                0x12 => "ss",
                0x13 => "tttn",
                0x1f => "tttttt",
                0x20 => "ns",
                0x21, 0x22 => "t",
                0x23 => "sbb",
                0x24, 0x26, 0x27, 0x2a => "s",
                0x25 => "st",
                0x28, 0x29 => "ts",
                0x30, 0x31, 0x33 => "",
                0x32 => "bbbbbt",
                0x80 => "nbtt",
                0x81...0x87 => "p",
                0x88 => "nttt",
                else => return error.Bad,
            },
            else => return error.Bad,
        };
        for (shape) |s| switch (s) {
            'b' => _ = try byte(c),
            'n' => _ = try readPath(c),
            't' => try vm.skip(c, scope),
            'p' => c.p = try pkgEnd(c),
            else => { // a place to store, or none
                const k = try peek(c);
                if (k == 0) c.p += 1 else if (isNameStart(k)) _ = try readPath(c) else try vm.skip(c, scope);
            },
        };
    }

    // ── Expressions ─────────────────────────────────────────────────────

    fn eval(vm: *Vm, c: *Cur, x: Ctx) Error!Value {
        try vm.nest();
        defer vm.depth -= 1;
        try vm.step();
        const at = c.p;
        return vm.evalOp(c, x) catch |err| {
            if (!vm.fault.set) vm.fault = .{ .set = true, .err = err, .table = c.table, .at = @intCast(at) };
            return err;
        };
    }

    fn intArg(vm: *Vm, c: *Cur, x: Ctx) Error!u64 {
        return vm.toInt(try vm.eval(c, x));
    }

    fn evalOp(vm: *Vm, c: *Cur, x: Ctx) Error!Value {
        const op = try peek(c);
        if (isNameStart(op)) return vm.nameTerm(c, x);
        c.p += 1;
        switch (op) {
            0x00 => return .integer(0),
            0x01 => return .integer(1),
            0xff => return .integer(vm.mask()),
            0x0a => return .integer(try byte(c)),
            0x0b => return .integer(try little(c, 2)),
            0x0c => return .integer(try little(c, 4)),
            0x0e => return .integer(try little(c, 8) & vm.mask()),
            0x0d => {
                const from = c.p;
                while (try byte(c) != 0) {}
                return vm.newBytes(.str, c.code[from .. c.p - 1]);
            },
            0x11 => return vm.bufferTerm(c, x),
            0x12, 0x13 => return vm.packageTerm(c, x, op == 0x13),
            0x60...0x6e => {
                if (x.slots == NONE) return error.Bad;
                return vm.slots[x.slots + op - 0x60];
            },
            0x70 => {
                const v = try vm.eval(c, x);
                if (v.kind == .none) return error.Type;
                try vm.store(try vm.target(c, x), v);
                return v;
            },
            0x9d => return vm.copyObject(c, x),
            0x71 => return vm.reference(try vm.target(c, x)),
            0x72, 0x74, 0x77, 0x79...0x7f, 0x85 => {
                const a = try vm.intArg(c, x);
                const b = try vm.intArg(c, x);
                const r = Value.integer(try math(op, a, b) & vm.mask());
                try vm.store(try vm.target(c, x), r);
                return r;
            },
            0x78 => {
                const a = try vm.intArg(c, x);
                const b = try vm.intArg(c, x);
                const rem = try vm.target(c, x);
                const quot = try vm.target(c, x);
                if (b == 0) return error.DivideByZero;
                try vm.store(rem, .integer(a % b));
                try vm.store(quot, .integer(a / b));
                return .integer(a / b);
            },
            0x75, 0x76 => {
                const t = try vm.target(c, x);
                const old = try vm.toInt(try vm.valueAt(t));
                const r = Value.integer((if (op == 0x75) old +% 1 else old -% 1) & vm.mask());
                try vm.store(t, r);
                return r;
            },
            0x80, 0x81, 0x82 => {
                const a = try vm.intArg(c, x);
                const r = Value.integer(switch (op) {
                    0x80 => ~a & vm.mask(),
                    0x81 => 64 - @as(u64, @clz(a)),
                    else => if (a == 0) 0 else @as(u64, @ctz(a)) + 1,
                });
                try vm.store(try vm.target(c, x), r);
                return r;
            },
            0x83 => {
                const v = try vm.eval(c, x);
                if (v.kind == .str) return vm.loadNode(try vm.textNode(x.scope, vm.bytes(v)));
                return vm.follow(v);
            },
            0x86 => {
                const t = try vm.target(c, x);
                const n = try vm.intArg(c, x);
                const id = switch (t) {
                    .node => |i| i,
                    else => blk: {
                        const v = try vm.valueAt(t);
                        break :blk if (v.kind == .node) v.at else return error.Type;
                    },
                };
                vm.host.notify(vm.host.ctx, id, @truncate(n));
                return .{};
            },
            0x90, 0x91 => {
                const a = try vm.intArg(c, x) != 0;
                const b = try vm.intArg(c, x) != 0;
                return vm.boolean(if (op == 0x90) a and b else a or b);
            },
            0x92 => return vm.boolean(try vm.intArg(c, x) == 0),
            0x93, 0x94, 0x95 => {
                const a = try vm.follow(try vm.eval(c, x));
                const b = try vm.eval(c, x);
                const order = try vm.compare(a, b);
                return vm.boolean(switch (op) {
                    0x93 => order == .eq,
                    0x94 => order == .gt,
                    else => order == .lt,
                });
            },
            0x5b => return vm.evalExt(c, x),
            else => return vm.dataOp(op, c, x),
        }
    }

    /// Operators on strings, buffers and packages.
    fn dataOp(vm: *Vm, op: u8, c: *Cur, x: Ctx) Error!Value {
        switch (op) {
            0x73, 0x84 => {
                const a = try vm.follow(try vm.eval(c, x));
                const b = try vm.eval(c, x);
                const r = try if (op == 0x73) vm.concat(a, b) else vm.concatRes(a, b);
                try vm.store(try vm.target(c, x), r);
                return r;
            },
            0x87 => {
                const v = try vm.follow(try vm.valueAt(try vm.target(c, x)));
                return switch (v.kind) {
                    .str, .buf => .integer(vm.bytes(v).len),
                    .pkg => .integer(vm.elements(v).len),
                    else => error.Type,
                };
            },
            0x88 => {
                const v = try vm.follow(try vm.eval(c, x));
                const i = try vm.intArg(c, x);
                const len = switch (v.kind) {
                    .str, .buf => vm.bytes(v).len,
                    .pkg => vm.elements(v).len,
                    else => return error.Type,
                };
                if (i >= len) return error.Range;
                const r = Value{ .kind = if (v.kind == .pkg) .pkg_elem else .buf_elem, .at = v.at, .n = i };
                try vm.store(try vm.target(c, x), r);
                return r;
            },
            0x89 => return vm.match(c, x),
            0x8a, 0x8b, 0x8c, 0x8d, 0x8f => {
                const bits: u32 = switch (op) {
                    0x8a => 32,
                    0x8b => 16,
                    0x8c => 8,
                    0x8d => 1,
                    else => 64,
                };
                const v = try vm.follow(try vm.eval(c, x));
                const i = try vm.intArg(c, x);
                try vm.createField(c, x, v, if (op == 0x8d) i else i *| 8, bits);
                return .{};
            },
            0x8e => return .integer(try vm.typeOf(try vm.target(c, x))),
            0x96, 0x97, 0x98, 0x99 => {
                const v = try vm.follow(try vm.eval(c, x));
                const r = switch (op) {
                    0x96 => try vm.toBytes(v, .buf),
                    0x97 => try vm.spell(v, .decimal),
                    0x98 => try vm.spell(v, .hex),
                    else => Value.integer(if (v.kind == .str) try parse(vm.bytes(v), 0, 20) & vm.mask() else try vm.toInt(v)),
                };
                try vm.store(try vm.target(c, x), r);
                return r;
            },
            0x9c => {
                const v = try vm.toBytes(try vm.eval(c, x), .buf);
                const most = try vm.intArg(c, x);
                const b = vm.bytes(v);
                var n: usize = 0;
                while (n < b.len and n < most and b[n] != 0) n += 1;
                const r = try vm.newBytes(.str, b[0..n]);
                try vm.store(try vm.target(c, x), r);
                return r;
            },
            0x9e => {
                const v = try vm.follow(try vm.eval(c, x));
                const from = try vm.intArg(c, x);
                const len = try vm.intArg(c, x);
                const s = if (v.kind == .int) try vm.toBytes(v, .buf) else v;
                if (s.kind != .str and s.kind != .buf) return error.Type;
                const b = vm.bytes(s);
                const a: usize = @intCast(@min(from, b.len));
                const r = try vm.newBytes(s.kind, b[a..][0..@intCast(@min(len, b.len - a))]);
                try vm.store(try vm.target(c, x), r);
                return r;
            },
            else => return error.Bad,
        }
    }

    fn evalExt(vm: *Vm, c: *Cur, x: Ctx) Error!Value {
        switch (try byte(c)) {
            0x12 => { // CondRefOf: a name that may not be there
                const k = try peek(c);
                var there = true;
                var v: Value = .{};
                if (isNameStart(k)) {
                    if (vm.lookup(x.scope, try readPath(c))) |id| {
                        v = .{ .kind = .node, .at = id };
                    } else there = false;
                } else v = try vm.reference(try vm.target(c, x));
                const t = try vm.target(c, x);
                if (there) try vm.store(t, v);
                return vm.boolean(there);
            },
            0x13 => {
                const v = try vm.follow(try vm.eval(c, x));
                const at = try vm.intArg(c, x);
                const bits = try vm.intArg(c, x);
                if (bits == 0 or bits > 1 << 20) return error.Range;
                try vm.createField(c, x, v, at, @intCast(bits));
                return .{};
            },
            0x1f => { // LoadTable: a table by its names; none is offered
                for (0..6) |_| _ = try vm.eval(c, x);
                return .integer(0);
            },
            0x20 => return vm.loadTerm(c, x),
            0x21 => {
                const us = try vm.intArg(c, x);
                vm.host.sleep(vm.host.ctx, @min(us, 1000));
                try vm.checkTime();
                return .{};
            },
            0x22 => {
                const ms = try vm.intArg(c, x);
                vm.host.sleep(vm.host.ctx, @as(u64, @min(ms, 2000)) * 1000);
                try vm.checkTime();
                return .{};
            },
            0x23 => {
                const t = try vm.target(c, x);
                _ = try little(c, 2);
                // (one thread runs all AML: a mutex is always free or its own)
                switch ((try vm.sync(t)).*) {
                    .mutex => |*n| n.* += 1,
                    .global_mutex => try vm.globalTake(),
                    else => return error.Type,
                }
                return .integer(0);
            },
            0x27 => {
                switch ((try vm.sync(try vm.target(c, x))).*) {
                    .mutex => |*n| n.* -|= 1,
                    .global_mutex => vm.globalGive(),
                    else => return error.Type,
                }
                return .{};
            },
            0x24, 0x26 => {
                const signal = c.code[c.p - 1] == 0x24;
                switch ((try vm.sync(try vm.target(c, x))).*) {
                    .event => |*n| n.* = if (signal) n.* +| 1 else 0,
                    else => return error.Type,
                }
                return .{};
            },
            0x25 => {
                const t = try vm.target(c, x);
                _ = try vm.intArg(c, x);
                switch ((try vm.sync(t)).*) {
                    .event => |*n| {
                        // (nobody else could signal it while this waits)
                        if (n.* == 0) return .integer(vm.mask());
                        n.* -= 1;
                        return .integer(0);
                    },
                    else => return error.Type,
                }
            },
            0x28, 0x29 => {
                const from = c.code[c.p - 1] == 0x28;
                var a = try vm.intArg(c, x);
                var r: u64 = 0;
                if (from) {
                    var unit: u64 = 1;
                    while (a != 0) : (a >>= 4) {
                        if (a & 15 > 9) return error.Range;
                        r +%= (a & 15) * unit;
                        unit *%= 10;
                    }
                } else {
                    var shift: u32 = 0;
                    while (a != 0) : (a /= 10) {
                        if (shift > 60) return error.Range;
                        r |= (a % 10) << @intCast(shift);
                        shift += 4;
                    }
                }
                try vm.store(try vm.target(c, x), .integer(r & vm.mask()));
                return .integer(r & vm.mask());
            },
            0x2a => {
                _ = try vm.target(c, x);
                return .{};
            },
            0x30 => return .integer(2),
            0x31 => return .{},
            0x32 => return error.Fatal,
            0x33 => return .integer((vm.host.now(vm.host.ctx) *% 10) & vm.mask()),
            else => return error.Bad,
        }
    }

    fn checkTime(vm: *Vm) Error!void {
        if (vm.host.now(vm.host.ctx) > vm.deadline) return error.Timeout;
    }

    fn sync(vm: *Vm, t: Target) Error!*Object {
        const id = switch (t) {
            .node => |i| i,
            else => blk: {
                const v = try vm.valueAt(t);
                break :blk if (v.kind == .node) v.at else return error.Type;
            },
        };
        if (id >= vm.count) return error.Range;
        return &vm.nodes[id].object;
    }

    /// Load (Region, Handle): the table is taken in when the evaluation is
    /// over (its names must outlive the method that asked).
    fn loadTerm(vm: *Vm, c: *Cur, x: Ctx) Error!Value {
        const id = try vm.resolve(c, x.scope, try readPath(c));
        const t = try vm.target(c, x);
        const base = switch (vm.nodes[id].object) {
            .region => blk: {
                const r = try vm.regionOf(id);
                if (r.space != .memory) return error.Refused;
                break :blk r.base;
            },
            else => return error.Type,
        };
        const f = vm.host.table orelse return error.Refused;
        const table = f(vm.host.ctx, base) orelse return error.Refused;
        if (vm.pending_count == vm.pending.len) return error.Memory;
        vm.pending[vm.pending_count] = table;
        vm.pending_count += 1;
        try vm.store(t, .integer(vm.table_count + vm.pending_count));
        return .integer(vm.mask());
    }

    fn copyObject(vm: *Vm, c: *Cur, x: Ctx) Error!Value {
        const v = try vm.eval(c, x);
        if (v.kind == .none) return error.Type;
        switch (try vm.target(c, x)) {
            .node => |id| switch (vm.nodes[id].object) {
                .name, .lazy => vm.nodes[id].object = .{ .name = try vm.copy(v, 0) },
                else => try vm.storeNode(id, v),
            },
            .slot => |s| vm.slots[s] = try vm.copy(v, 0),
            else => |t| try vm.store(t, v),
        }
        return v;
    }

    fn createField(vm: *Vm, c: *Cur, x: Ctx, v: Value, at: u64, bits: u32) Error!void {
        const path = try readPath(c);
        if (v.kind != .buf and v.kind != .str) return error.Type;
        if (at + bits > vm.bytes(v).len * 8) return error.Range;
        _ = try vm.define(c, x, path, .{ .buffer_field = .{ .obj = v, .offset = @intCast(at), .bits = bits } });
    }

    fn match(vm: *Vm, c: *Cur, x: Ctx) Error!Value {
        const p = try vm.follow(try vm.eval(c, x));
        if (p.kind != .pkg) return error.Type;
        const op1 = try byte(c);
        const a = try vm.eval(c, x);
        const op2 = try byte(c);
        const b = try vm.eval(c, x);
        var i = try vm.intArg(c, x);
        while (i < vm.elements(p).len) : (i += 1) {
            try vm.step();
            const e = vm.elements(p)[@intCast(i)];
            if (e.kind == .none) continue;
            if (try vm.matches(e, op1, a) and try vm.matches(e, op2, b)) return .integer(i);
        }
        return .integer(vm.mask());
    }

    fn matches(vm: *Vm, e: Value, op: u8, v: Value) Error!bool {
        if (op == 0) return true;
        const o = vm.compare(try vm.follow(e), v) catch return false;
        return switch (op) {
            1 => o == .eq,
            2 => o != .gt,
            3 => o == .lt,
            4 => o != .lt,
            5 => o == .gt,
            else => error.Bad,
        };
    }

    fn compare(vm: *Vm, a: Value, b: Value) Error!std.math.Order {
        switch (a.kind) {
            .int => return std.math.order(a.n & vm.mask(), try vm.toInt(b)),
            .str, .buf => return std.mem.order(u8, vm.bytes(a), vm.bytes(try vm.toBytes(b, a.kind))),
            else => return error.Type,
        }
    }

    fn concat(vm: *Vm, a: Value, b0: Value) Error!Value {
        const kind: Value.Kind = if (a.kind == .str) .str else .buf;
        const p = try vm.toBytes(a, kind);
        const q = try vm.toBytes(b0, kind);
        const n = vm.bytes(p).len;
        const r = try vm.newZeroed(kind, n + vm.bytes(q).len);
        @memcpy(vm.bytes(r)[0..n], vm.bytes(p));
        @memcpy(vm.bytes(r)[n..], vm.bytes(q));
        return r;
    }

    /// Two resource templates as one: the first without its end tag, the
    /// second, and one end tag (its checksum 0: not checked).
    fn concatRes(vm: *Vm, a: Value, b0: Value) Error!Value {
        const p = try vm.toBytes(a, .buf);
        const q = try vm.toBytes(b0, .buf);
        const n = resourceEnd(vm.bytes(p));
        const m = resourceEnd(vm.bytes(q));
        const r = try vm.newZeroed(.buf, n + m + 2);
        @memcpy(vm.bytes(r)[0..n], vm.bytes(p)[0..n]);
        @memcpy(vm.bytes(r)[n..][0..m], vm.bytes(q)[0..m]);
        vm.bytes(r)[n + m] = 0x79;
        return r;
    }

    fn typeOf(vm: *Vm, t: Target) Error!u64 {
        switch (t) {
            .none => return 0,
            .debug => return 16,
            .node => |id| switch (vm.nodes[id].object) {
                .scope, .osi, .alias => return if (vm.nodes[id].object == .osi) 8 else 0,
                .device => return 6,
                .processor => return 12,
                .power => return 11,
                .thermal => return 13,
                .method => return 8,
                .region => return 10,
                .field => return 5,
                .buffer_field => return 14,
                .mutex, .global_mutex => return 9,
                .event => return 7,
                .lazy, .name => {},
            },
            else => {},
        }
        const v = try vm.valueAt(t);
        switch (v.kind) {
            .none => return 0,
            .int => return 1,
            .str => return 2,
            .buf => return 3,
            .pkg => return 4,
            .buf_elem => return 14,
            .node => return if (v.at < vm.count) vm.typeOf(.{ .node = v.at }) else 0,
            else => return vm.typeOf(.{ .elem = try vm.follow(v) }),
        }
    }

    /// Where a store goes: a SuperName, or nothing (a zero byte).
    fn target(vm: *Vm, c: *Cur, x: Ctx) Error!Target {
        const op = try peek(c);
        if (op == 0) {
            c.p += 1;
            return .none;
        }
        if (isNameStart(op)) return .{ .node = try vm.resolve(c, x.scope, try readPath(c)) };
        if (op >= 0x60 and op <= 0x6e) {
            c.p += 1;
            if (x.slots == NONE) return error.Bad;
            return .{ .slot = x.slots + op - 0x60 };
        }
        if (op == 0x5b and c.p + 1 < c.end and c.code[c.p + 1] == 0x31) {
            c.p += 2;
            return .debug;
        }
        if (op == 0x83) { // DerefOf: what the reference in it refers to
            c.p += 1;
            const v = try vm.eval(c, x);
            return switch (v.kind) {
                .node, .slot, .pkg_elem, .buf_elem => .{ .elem = v },
                .str => .{ .node = try vm.textNode(x.scope, vm.bytes(v)) },
                else => error.Type,
            };
        }
        return .{ .elem = try vm.eval(c, x) };
    }

    fn valueAt(vm: *Vm, t: Target) Error!Value {
        return switch (t) {
            .none, .debug => error.Type,
            .slot => |s| vm.slots[s],
            .node => |id| vm.loadNode(id),
            .elem => |v| v,
        };
    }

    fn reference(vm: *Vm, t: Target) Error!Value {
        _ = vm;
        return switch (t) {
            .none, .debug => error.Type,
            .slot => |s| .{ .kind = .slot, .at = s },
            .node => |id| .{ .kind = .node, .at = id },
            .elem => |v| v,
        };
    }

    fn textNode(vm: *Vm, scope: Id, text: []const u8) Error!Id {
        if (text.len > 0 and text[0] == '\\') return vm.find(text) orelse error.NotFound;
        var at = scope;
        while (true) {
            var i: ?Id = at;
            var it = std.mem.tokenizeScalar(u8, text, '.');
            while (it.next()) |part| {
                if (part.len > 4) return error.NotFound;
                var s: [4]u8 = "____".*;
                @memcpy(s[0..part.len], part);
                i = if (i) |p| vm.childNamed(p, seg(&s)) else null;
            }
            if (i) |id| return vm.unalias(id);
            if (at == ROOT) return error.NotFound;
            at = vm.nodes[at].parent;
        }
    }

    fn bufferTerm(vm: *Vm, c: *Cur, x: Ctx) Error!Value {
        const end = try pkgEnd(c);
        var b = c.*;
        b.end = end;
        c.p = end;
        const len = try vm.intArg(&b, x);
        const given = b.code[b.p..end];
        if (len > 1 << 20) return error.Memory;
        const r = try vm.newZeroed(.buf, @max(@as(usize, @intCast(len)), given.len));
        @memcpy(vm.bytes(r)[0..given.len], given);
        return r;
    }

    fn packageTerm(vm: *Vm, c: *Cur, x: Ctx, variable: bool) Error!Value {
        const end = try pkgEnd(c);
        var b = c.*;
        b.end = end;
        c.p = end;
        const len = if (variable) try vm.intArg(&b, x) else try byte(&b);
        if (len > 1 << 16) return error.Memory;
        const r = try vm.newPackage(@intCast(len));
        var i: usize = 0;
        while (b.p < b.end and i < len) : (i += 1) {
            try vm.step();
            const v = if (isNameStart(try peek(&b))) try vm.packageName(&b, x) else try vm.eval(&b, x);
            vm.elements(r)[i] = if (v.kind == .pkg or v.kind == .buf or v.kind == .str or v.kind == .int) v else if (v.kind == .node) v else .{};
        }
        return r;
    }

    /// A name in a package: a data object's value, a reference to anything
    /// else, or its text while it is in no table.
    fn packageName(vm: *Vm, c: *Cur, x: Ctx) Error!Value {
        const path = try readPath(c);
        const id = vm.lookup(x.scope, path) orelse {
            var t: [5 * 16]u8 = undefined;
            var n: usize = 0;
            if (path.root) {
                t[0] = '\\';
                n = 1;
            }
            var i: usize = 0;
            while (i + 4 <= path.segs.len and n + 5 <= t.len) : (i += 4) {
                if (i > 0) {
                    t[n] = '.';
                    n += 1;
                }
                @memcpy(t[n..][0..4], path.segs[i..][0..4]);
                n += 4;
            }
            return vm.newBytes(.str, t[0..n]);
        };
        return switch (vm.nodes[id].object) {
            .name, .lazy => vm.copy(try vm.loadNode(id), 0),
            else => .{ .kind = .node, .at = id },
        };
    }

    fn nameTerm(vm: *Vm, c: *Cur, x: Ctx) Error!Value {
        const path = try readPath(c);
        const id = try vm.resolve(c, x.scope, path);
        switch (vm.nodes[id].object) {
            .method => |m| {
                var args: [7]Value = @splat(.{});
                for (0..m.args) |i| args[i] = try vm.eval(c, x);
                return vm.invoke(c, id, args[0..m.args]);
            },
            .osi => {
                const v = try vm.toBytes(try vm.eval(c, x), .str);
                return vm.boolean(osiAnswer(vm.bytes(v)));
            },
            else => return vm.loadNode(id),
        }
    }

    fn invoke(vm: *Vm, c: *const Cur, id: Id, args: []const Value) Error!Value {
        _ = c;
        const m = vm.nodes[id].object.method;
        if (vm.slots_used + SLOTS_PER_CALL > vm.slots.len) return error.Depth;
        const base = vm.slots_used;
        const nodes = vm.count;
        const s = vm.slots[base..][0..SLOTS_PER_CALL];
        @memset(s, .{});
        for (args[0..@min(args.len, 7)], 0..) |a, i| s[8 + i] = a;
        vm.slots_used += SLOTS_PER_CALL;
        defer {
            vm.slots_used = base;
            vm.dropTo(nodes);
        }
        var body = vm.cursor(m.code);
        vm.result = .{};
        const flow = try vm.block(&body, .{ .scope = id, .slots = base, .module = false });
        const r = if (flow == .back) vm.result else Value{};
        vm.result = .{};
        // (a reference into this frame, or to a name it made, ends here)
        if (r.kind == .slot or (r.kind == .node and r.at >= nodes)) return vm.follow(r);
        return r;
    }
};

// ── Pieces ──────────────────────────────────────────────────────────────────

fn seg(s: *const [4]u8) u32 {
    return std.mem.readInt(u32, s, .little);
}

fn isNameStart(b: u8) bool {
    return (b >= 'A' and b <= 'Z') or b == '_' or b == '\\' or b == '^' or b == 0x2e or b == 0x2f;
}

fn peek(c: *const Cur) Error!u8 {
    if (c.p >= c.end) return error.Bad;
    return c.code[c.p];
}

fn byte(c: *Cur) Error!u8 {
    if (c.p >= c.end) return error.Bad;
    c.p += 1;
    return c.code[c.p - 1];
}

fn little(c: *Cur, comptime n: usize) Error!u64 {
    if (c.end - c.p < n) return error.Bad;
    defer c.p += n;
    return std.mem.readInt(@Int(.unsigned, n * 8), c.code[c.p..][0..n], .little);
}

/// A PkgLength's number (in a field list: a width in bits).
fn pkgLength(c: *Cur) Error!u32 {
    const lead = try byte(c);
    const more = lead >> 6;
    if (more == 0) return lead & 0x3f;
    var n: u32 = lead & 0x0f;
    for (0..more) |k| n |= @as(u32, try byte(c)) << @intCast(4 + 8 * k);
    return n;
}

/// Where the package that starts here ends (its length counts itself).
fn pkgEnd(c: *Cur) Error!usize {
    const from = c.p;
    const n = try pkgLength(c);
    if (from + n < c.p or from + n > c.end) return error.Bad;
    return from + n;
}

fn readPath(c: *Cur) Error!Path {
    var p = Path{};
    if (try peek(c) == '\\') {
        p.root = true;
        c.p += 1;
    } else while (try peek(c) == '^') {
        c.p += 1;
        p.up = std.math.add(u8, p.up, 1) catch return error.Bad;
    }
    const n: usize = switch (try peek(c)) {
        0x00 => {
            c.p += 1;
            return p;
        },
        0x2e => blk: {
            c.p += 1;
            break :blk 2;
        },
        0x2f => blk: {
            c.p += 1;
            break :blk try byte(c);
        },
        else => 1,
    };
    if (c.end - c.p < n * 4) return error.Bad;
    p.segs = c.code[c.p..][0 .. n * 4];
    for (0..n) |i| {
        const s = p.segs[i * 4 ..][0..4];
        for (s, 0..) |b, k| {
            const good = b == '_' or (b >= 'A' and b <= 'Z') or (k > 0 and b >= '0' and b <= '9');
            if (!good) return error.Bad;
        }
    }
    c.p += n * 4;
    return p;
}

fn ones(n: u32) u64 {
    return if (n >= 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(n)) - 1;
}

/// The part of field `f` in access unit `i` of `w` bits: where in the
/// field, how many bits, and how far up in the unit.
fn piece(f: Field, i: u32, w: u32) struct { at: u32, n: u32, shift: u32 } {
    const unit = @as(u64, i) * w;
    const lo = @max(f.offset, unit);
    const hi = @min(@as(u64, f.offset) + f.bits, unit + w);
    return .{ .at = @intCast(lo - f.offset), .n = @intCast(hi - lo), .shift = @intCast(lo - unit) };
}

/// Up to 64 bits from bit `at`; past the end they are 0.
fn getBits(b: []const u8, at: u32, n: u32) u64 {
    var v: u64 = 0;
    for (0..n) |k| {
        const i = at + k;
        if (i / 8 >= b.len) break;
        v |= @as(u64, (b[i / 8] >> @intCast(i % 8)) & 1) << @intCast(k);
    }
    return v;
}

fn putBits(b: []u8, at: u32, n: u32, v: u64) void {
    for (0..n) |k| {
        const i = at + k;
        if (i / 8 >= b.len) return;
        const bit = @as(u8, 1) << @intCast(i % 8);
        if ((v >> @intCast(k)) & 1 != 0) b[i / 8] |= bit else b[i / 8] &= ~bit;
    }
}

fn math(op: u8, a: u64, b: u64) Error!u64 {
    return switch (op) {
        0x72 => a +% b,
        0x74 => a -% b,
        0x77 => a *% b,
        0x79 => if (b >= 64) 0 else a << @intCast(b),
        0x7a => if (b >= 64) 0 else a >> @intCast(b),
        0x7b => a & b,
        0x7c => ~(a & b),
        0x7d => a | b,
        0x7e => ~(a | b),
        0x7f => a ^ b,
        0x85 => if (b == 0) error.DivideByZero else a % b,
        else => error.Bad,
    };
}

/// Digits up to the first that is none. Base 0: "0x" says hexadecimal.
fn parse(text: []const u8, base0: u8, most: usize) Error!u64 {
    var s = std.mem.trimStart(u8, text, " \t");
    var base = base0;
    const hex = s.len > 1 and s[0] == '0' and (s[1] == 'x' or s[1] == 'X');
    if (hex) s = s[2..];
    if (base == 0) base = if (hex) 16 else 10;
    var v: u64 = 0;
    for (s, 0..) |ch, i| {
        if (i >= most) break;
        const d = std.fmt.charToDigit(ch, base) catch break;
        v = v *% base +% d;
    }
    return v;
}

/// The bytes before a resource template's end tag.
fn resourceEnd(b: []const u8) usize {
    var p: usize = 0;
    while (p < b.len) {
        if (b[p] & 0x80 != 0) {
            if (p + 3 > b.len) return b.len;
            p += 3 + @as(usize, std.mem.readInt(u16, b[p + 1 ..][0..2], .little));
        } else {
            if (b[p] >> 3 == 0x0f) return p;
            p += 1 + (b[p] & 7);
        }
    }
    return b.len;
}

/// A compressed EISA identifier as text: 0x0A0CD041 is PNP0C0A.
pub fn eisaId(v: u32) [7]u8 {
    const b = @byteSwap(v);
    const hex = "0123456789ABCDEF";
    return .{
        '@' + @as(u8, @intCast((b >> 26) & 31)),
        '@' + @as(u8, @intCast((b >> 21) & 31)),
        '@' + @as(u8, @intCast((b >> 16) & 31)),
        hex[(b >> 12) & 15],
        hex[(b >> 8) & 15],
        hex[(b >> 4) & 15],
        hex[b & 15],
    };
}

/// _OSI: the Windows versions firmware asks about, as every other system
/// answers (firmware is only tested against those), and the features this
/// interpreter has. "Linux" and "Darwin" are no.
fn osiAnswer(s: []const u8) bool {
    if (std.mem.startsWith(u8, s, "Windows ")) {
        const known = [_][]const u8{ "2000", "2001", "2001 SP1", "2001 SP2", "2001.1", "2001.1 SP1", "2006", "2006.1", "2006 SP1", "2006 SP2", "2009", "2012", "2013", "2015", "2016", "2017", "2017.2", "2018", "2018.2", "2019", "2020", "2021", "2022" };
        for (known) |k| if (std.mem.eql(u8, s[8..], k)) return true;
        return false;
    }
    for ([_][]const u8{ "Module Device", "Processor Device" }) |f| if (std.mem.eql(u8, s, f)) return true;
    return false;
}

test {
    _ = @import("aml_test.sig");
}
