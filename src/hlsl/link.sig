//! @zpm/hlsl link — Direct3D's shader linking: function libraries (the
//! lib_* targets' containers, as D3DLoadModule reads them) and linking
//! graphs (as ID3D11FunctionLinkingGraph builds them), linked into one
//! shader (as ID3D11Linker::Link makes it) in Shader Model 4's tokens.
//!
//! A library is a DXBC container with a LIBH chunk (its function names) and
//! one LIBF chunk per function, in the same order, each a container of its
//! own: LFS0 (the function's parameters, D3D11_PARAMETER_DESC's fields with
//! the register each lives in; entry 0 is the return value), SHDR (its
//! code, program type 0xFFF0, the parameters in v# and o#), RDEF and STAT.
//! The chunks are read as Microsoft's compiler writes them (Microsoft does
//! not document them; their layout here is what its libraries hold).
//!
//! Linking puts each called function's code in call order: its temps
//! renamed to a range of its own, its v# and o# to temps holding its
//! parameters, its constant buffers, textures and samplers to the slots its
//! module instance binds them to (unbound ones stay where they are:
//! Microsoft documents the Bind methods as rebinding). Each value passed is
//! a mov. The graph's input and output signatures become the shader's v#
//! and o#.
//!
//! Not done yet (Error.Unsupported, with `why` saying which): functions
//! that return before their end, call, or use indexable temps, immediate
//! constant buffers, interfaces or UAVs; matrix parameters (rows > 1);
//! 64-bit immediates and indices; relative indexing of inputs; SV_Depth and
//! SV_Coverage outputs. Level-9 targets (ps_4_0_level_9_3 ...) get the
//! Shader Model 4 code only, which devices of feature level 10_0 and up
//! run; their Aon9 chunk (the Direct3D 9 code a level-9 device needs) is
//! not done yet. The linked shader's RDEF holds no bindings or buffers yet.
//!
//! Pure and allocation-free: fixed tables, slices into the caller's bytes,
//! the caller's output buffer.

const std = @import("std");
const ct = @import("container.sig");

pub const Error = error{ NotLibrary, BadLibrary, NoFunction, TooMany, BadGraph, Unsupported, NoSpace };

// ── Tokens (d3d11TokenizedProgramFormat) ───────────────────────────────────

const OP_CALL: u32 = 4;
const OP_CALLC: u32 = 5;
const OP_LABEL: u32 = 44;
const OP_CUSTOMDATA: u32 = 53;
const OP_MOV: u32 = 54;
const OP_RET: u32 = 62;
const OP_RETC: u32 = 63;
const OP_DCL_RESOURCE: u32 = 88;
const OP_DCL_CONSTANT_BUFFER: u32 = 89;
const OP_DCL_SAMPLER: u32 = 90;
const OP_DCL_INPUT: u32 = 95;
const OP_DCL_INPUT_SGV: u32 = 96;
const OP_DCL_INPUT_PS: u32 = 98;
const OP_DCL_INPUT_PS_SGV: u32 = 99;
const OP_DCL_INPUT_PS_SIV: u32 = 100;
const OP_DCL_OUTPUT: u32 = 101;
const OP_DCL_OUTPUT_SIV: u32 = 103;
const OP_DCL_TEMPS: u32 = 104;
const OP_DCL_GLOBAL_FLAGS: u32 = 106;
/// Shader Model 5's first opcode (its declarations and the rest).
const OP_SM5_FIRST: u32 = 107;

const REG_TEMP: u32 = 0;
const REG_INPUT: u32 = 1;
const REG_OUTPUT: u32 = 2;
const REG_IMM32: u32 = 4;
const REG_IMM64: u32 = 5;
const REG_SAMPLER: u32 = 6;
const REG_RESOURCE: u32 = 7;
const REG_CB: u32 = 8;
const REG_NULL: u32 = 13;

/// The program type of a library function's code.
pub const LIBRARY_PROGRAM: u32 = 0xFFF0;

fn opLen(tok: u32) u32 {
    return (tok >> 24) & 0x7f;
}

// ── Parameters ─────────────────────────────────────────────────────────────

/// D3D_PARAMETER_FLAGS.
pub const PF_IN: u32 = 1;
pub const PF_OUT: u32 = 2;
/// D3D_RETURN_PARAMETER_INDEX: a function's return value.
pub const RETURN: i32 = -1;

/// D3D11_PARAMETER_DESC.
pub const Param = struct {
    name: []const u8 = "",
    semantic: []const u8 = "",
    /// D3D_SHADER_VARIABLE_TYPE (3: float, 2: int, 19: uint, 1: bool)
    ty: u32 = 3,
    /// D3D_SHADER_VARIABLE_CLASS (0: scalar, 1: vector)
    class: u32 = 1,
    rows: u32 = 1,
    cols: u32 = 4,
    /// D3D_INTERPOLATION_MODE
    interp: u32 = 0,
    flags: u32 = 0,
    in_reg: i32 = -1,
    in_comp: i32 = -1,
    out_reg: i32 = -1,
    out_comp: i32 = -1,
};

fn rd(d: []const u8, at: usize) u32 {
    if (at + 4 > d.len) return 0;
    return std.mem.readInt(u32, d[at..][0..4], .little);
}
fn cstr(d: []const u8, at: u32) []const u8 {
    if (at >= d.len) return "";
    return std.mem.sliceTo(d[at..], 0);
}

// ── Libraries ──────────────────────────────────────────────────────────────

/// One function of a library.
pub const Function = struct {
    name: []const u8,
    /// its LFS0 chunk
    lfs: []const u8,
    /// its program: the version token, the length, the rest
    code: []align(1) const u32,

    /// LFS0's entries (the return value first, when there is one).
    pub fn entries(f: Function) u32 {
        return rd(f.lfs, 0);
    }
    /// LFS0's entry i.
    pub fn entry(f: Function, i: u32) ?Param {
        if (i >= f.entries()) return null;
        const at = rd(f.lfs, 4) + i * 48;
        if (at + 48 > f.lfs.len) return null;
        const w = struct {
            fn s(d: []const u8, a: usize) i32 {
                return @bitCast(rd(d, a));
            }
        };
        return .{
            .name = cstr(f.lfs, rd(f.lfs, at)),
            .semantic = if (rd(f.lfs, at + 4) == 0) "" else cstr(f.lfs, rd(f.lfs, at + 4)),
            .ty = rd(f.lfs, at + 8),
            .class = rd(f.lfs, at + 12),
            .rows = rd(f.lfs, at + 16),
            .cols = rd(f.lfs, at + 20),
            .interp = rd(f.lfs, at + 24),
            .flags = rd(f.lfs, at + 28),
            .in_reg = w.s(f.lfs, at + 32),
            .in_comp = w.s(f.lfs, at + 36),
            .out_reg = w.s(f.lfs, at + 40),
            .out_comp = w.s(f.lfs, at + 44),
        };
    }
    /// Whether entry 0 is the return value (named as the function, out only).
    pub fn hasReturn(f: Function) bool {
        const e = f.entry(0) orelse return false;
        return e.flags == PF_OUT and std.mem.eql(u8, e.name, f.name);
    }
    /// The parameter a graph means by `i` (RETURN: the return value).
    pub fn param(f: Function, i: i32) ?Param {
        const ret = f.hasReturn();
        if (i == RETURN) return if (ret) f.entry(0) else null;
        if (i < 0) return null;
        return f.entry(@as(u32, @intCast(i)) + @intFromBool(ret));
    }
    /// The parameters, not counting the return value.
    pub fn paramCount(f: Function) u32 {
        return f.entries() - @intFromBool(f.hasReturn());
    }
};

/// A function library, read in place.
pub const Library = struct {
    bytes: []const u8,
    head: []const u8,
    count: u32,

    pub fn parse(b: []const u8) Error!Library {
        if (b.len < 32 or !std.mem.eql(u8, b[0..4], "DXBC")) return error.NotLibrary;
        const head = ct.findChunk(b, "LIBH") orelse return error.NotLibrary;
        const n = rd(head, 12);
        const table = rd(head, 16);
        if (table + @as(u64, n) * 8 > head.len) return error.BadLibrary;
        return .{ .bytes = b[0..@min(rd(b, 24), @as(u32, @intCast(b.len)))], .head = head, .count = n };
    }

    /// Function i's name (LIBH's table).
    pub fn nameOf(l: *const Library, i: u32) []const u8 {
        if (i >= l.count) return "";
        return cstr(l.head, rd(l.head, rd(l.head, 16) + i * 8 + 4));
    }

    /// Function i: the i-th LIBF chunk.
    pub fn function(l: *const Library, i: u32) Error!Function {
        if (i >= l.count) return error.NoFunction;
        const b = l.bytes;
        const nch = rd(b, 28);
        var seen: u32 = 0;
        var c: u32 = 0;
        while (c < nch) : (c += 1) {
            const off = rd(b, 32 + c * 4);
            if (off + 8 > b.len) return error.BadLibrary;
            const size = rd(b, off + 4);
            if (off + 8 + size > b.len) return error.BadLibrary;
            if (!std.mem.eql(u8, b[off..][0..4], "LIBF")) continue;
            if (seen == i) {
                const inner = b[off + 8 ..][0..size];
                const lfs = ct.findChunk(inner, "LFS0") orelse return error.BadLibrary;
                const shdr = ct.findChunk(inner, "SHDR") orelse ct.findChunk(inner, "SHEX") orelse return error.BadLibrary;
                if (shdr.len < 8) return error.BadLibrary;
                const toks: []align(1) const u32 = @as([*]align(1) const u32, @ptrCast(shdr.ptr))[0 .. shdr.len / 4];
                const len = @min(toks[1], @as(u32, @intCast(toks.len)));
                if (len < 2) return error.BadLibrary;
                return .{ .name = l.nameOf(i), .lfs = lfs, .code = toks[0..len] };
            }
            seen += 1;
        }
        return error.BadLibrary;
    }

    pub fn find(l: *const Library, name: []const u8) Error!Function {
        var i: u32 = 0;
        while (i < l.count) : (i += 1) {
            if (std.mem.eql(u8, l.nameOf(i), name)) return l.function(i);
        }
        return error.NoFunction;
    }
};

// ── Module instances ───────────────────────────────────────────────────────

pub const NAME = 64;
pub const MAX_BINDS = 64;

pub const BindKind = enum(u8) { cb, resource, sampler };
pub const Bind = struct { kind: BindKind, src: u32, dst: u32, count: u32, offset: u32 };

/// A library's instance: its namespace and where its constant buffers,
/// textures and samplers go (ID3D11ModuleInstance's Bind* calls).
pub const Instance = struct {
    lib: ?*const Library = null,
    ns: [NAME]u8 = undefined,
    ns_len: u8 = 0,
    binds: [MAX_BINDS]Bind = undefined,
    nb: u32 = 0,

    pub fn init(lib: ?*const Library, ns: []const u8) Error!Instance {
        var i = Instance{ .lib = lib };
        if (ns.len > NAME) return error.TooMany;
        @memcpy(i.ns[0..ns.len], ns);
        i.ns_len = @intCast(ns.len);
        return i;
    }
    pub fn namespace(i: *const Instance) []const u8 {
        return i.ns[0..i.ns_len];
    }
    /// BindConstantBuffer(src, dst, offset in bytes), BindResource and
    /// BindSampler (src, dst, count).
    pub fn bind(i: *Instance, kind: BindKind, src: u32, dst: u32, count: u32, offset: u32) Error!void {
        // (a later binding of the same source replaces the earlier)
        for (i.binds[0..i.nb]) |*b| if (b.kind == kind and b.src == src) {
            b.* = .{ .kind = kind, .src = src, .dst = dst, .count = @max(count, 1), .offset = offset };
            return;
        };
        if (i.nb >= MAX_BINDS) return error.TooMany;
        i.binds[i.nb] = .{ .kind = kind, .src = src, .dst = dst, .count = @max(count, 1), .offset = offset };
        i.nb += 1;
    }
    const Mapped = struct { slot: u32, offset: u32 };
    fn map(i: *const Instance, kind: BindKind, src: u32) Mapped {
        for (i.binds[0..i.nb]) |b| {
            if (b.kind != kind or src < b.src or src >= b.src + b.count) continue;
            return .{ .slot = b.dst + (src - b.src), .offset = b.offset };
        }
        return .{ .slot = src, .offset = 0 };
    }
};

// ── Graphs ─────────────────────────────────────────────────────────────────

pub const MAX_NODES = 128;
pub const MAX_SIG = 64;
pub const MAX_PASSES = 1024;

pub const Kind = enum(u8) { input, output, call };

const SigEntry = struct {
    p: Param,
    name: [NAME]u8,
    name_len: u8,
    sem: [NAME]u8,
    sem_len: u8,
};

pub const Node = struct {
    kind: Kind,
    /// a call's function, the library its prototype came from, and the
    /// namespace of the instance it is to come from
    func: Function = undefined,
    lib: ?*const Library = null,
    ns: [NAME]u8 = undefined,
    ns_len: u8 = 0,
    /// a signature's entries
    first: u16 = 0,
    n: u16 = 0,
};

pub const Pass = struct {
    src: u16,
    src_param: i32,
    dst: u16,
    dst_param: i32,
    /// with a swizzle: n components, each source's and destination's
    /// (relative to the parameter's first component); 0: the whole value
    n: u8 = 0,
    src_sw: [4]u8 = .{ 0, 1, 2, 3 },
    dst_sw: [4]u8 = .{ 0, 1, 2, 3 },
};

/// A linking graph: an input signature, an output signature, the calls in
/// the order they are made, and the values passed between them.
pub const Graph = struct {
    nodes: [MAX_NODES]Node = undefined,
    nn: u16 = 0,
    sig: [MAX_SIG]SigEntry = undefined,
    ns: u16 = 0,
    passes: [MAX_PASSES]Pass = undefined,
    np: u32 = 0,
    input: ?u16 = null,
    output: ?u16 = null,

    fn signature(g: *Graph, kind: Kind, params: []const Param) Error!u16 {
        if (g.nn >= MAX_NODES) return error.TooMany;
        if (g.ns + params.len > MAX_SIG) return error.TooMany;
        const first = g.ns;
        for (params) |p| {
            if (p.name.len > NAME or p.semantic.len > NAME) return error.TooMany;
            var e = SigEntry{ .p = p, .name = undefined, .name_len = @intCast(p.name.len), .sem = undefined, .sem_len = @intCast(p.semantic.len) };
            @memcpy(e.name[0..p.name.len], p.name);
            @memcpy(e.sem[0..p.semantic.len], p.semantic);
            g.sig[g.ns] = e;
            g.ns += 1;
        }
        g.nodes[g.nn] = .{ .kind = kind, .first = first, .n = @intCast(params.len) };
        g.nn += 1;
        return g.nn - 1;
    }
    /// SetInputSignature.
    pub fn setInput(g: *Graph, params: []const Param) Error!u16 {
        if (g.input != null) return error.BadGraph;
        const n = try g.signature(.input, params);
        g.input = n;
        return n;
    }
    /// SetOutputSignature.
    pub fn setOutput(g: *Graph, params: []const Param) Error!u16 {
        if (g.output != null) return error.BadGraph;
        const n = try g.signature(.output, params);
        g.output = n;
        return n;
    }
    /// A signature node's parameter i (its names in the graph).
    pub fn sigParam(g: *const Graph, node: u16, i: u32) ?Param {
        const nd = &g.nodes[node];
        if (nd.kind == .call or i >= nd.n) return null;
        const e = &g.sig[nd.first + i];
        var p = e.p;
        p.name = e.name[0..e.name_len];
        p.semantic = e.sem[0..e.sem_len];
        return p;
    }
    /// CallFunction(namespace, module, name).
    pub fn call(g: *Graph, ns: []const u8, lib: *const Library, name: []const u8) Error!u16 {
        if (g.nn >= MAX_NODES) return error.TooMany;
        if (ns.len > NAME) return error.TooMany;
        const f = try lib.find(name);
        var nd = Node{ .kind = .call, .func = f, .lib = lib };
        @memcpy(nd.ns[0..ns.len], ns);
        nd.ns_len = @intCast(ns.len);
        g.nodes[g.nn] = nd;
        g.nn += 1;
        return g.nn - 1;
    }
    /// PassValue.
    pub fn pass(g: *Graph, src: u16, src_param: i32, dst: u16, dst_param: i32) Error!void {
        if (src >= g.nn or dst >= g.nn) return error.BadGraph;
        if (g.np >= MAX_PASSES) return error.TooMany;
        g.passes[g.np] = .{ .src = src, .src_param = src_param, .dst = dst, .dst_param = dst_param };
        g.np += 1;
    }
    /// PassValueWithSwizzle ("xyzw" or "rgba" letters, as many each side;
    /// an empty side means the first components in order, as programs pass
    /// it: "xy" into "" is "xy" into "xy").
    pub fn passSwizzle(g: *Graph, src: u16, src_param: i32, src_sw_in: []const u8, dst: u16, dst_param: i32, dst_sw_in: []const u8) Error!void {
        const src_sw = if (src_sw_in.len == 0) "xyzw"[0..@min(dst_sw_in.len, 4)] else src_sw_in;
        const dst_sw = if (dst_sw_in.len == 0) "xyzw"[0..@min(src_sw_in.len, 4)] else dst_sw_in;
        if (src_sw.len == 0 or src_sw.len > 4 or src_sw.len != dst_sw.len) return error.BadGraph;
        try g.pass(src, src_param, dst, dst_param);
        const p = &g.passes[g.np - 1];
        p.n = @intCast(src_sw.len);
        for (src_sw, dst_sw, 0..) |s, d, k| {
            p.src_sw[k] = letter(s) orelse return error.BadGraph;
            p.dst_sw[k] = letter(d) orelse return error.BadGraph;
        }
    }
};

fn letter(c: u8) ?u8 {
    return switch (c) {
        'x', 'r' => 0,
        'y', 'g' => 1,
        'z', 'b' => 2,
        'w', 'a' => 3,
        else => null,
    };
}

// ── Targets ────────────────────────────────────────────────────────────────

pub const Stage = enum(u16) { pixel = 0, vertex = 1 };
pub const Target = struct { stage: Stage, major: u8, minor: u8, level9: bool = false };

/// "ps_4_0", "vs_4_1", "ps_5_0", and "ps_4_0_level_9_1" ... "_9_3" (their
/// Shader Model 4 code).
pub fn parseTarget(s: []const u8) ?Target {
    if (s.len == 16 and std.mem.startsWith(u8, s[6..], "_level_9_") and std.mem.eql(u8, s[3..6], "4_0") and s[15] >= '1' and s[15] <= '3') {
        var t = parseTarget(s[0..6]) orelse return null;
        t.level9 = true;
        return t;
    }
    if (s.len != 6 or s[2] != '_' or s[4] != '_') return null;
    const stage: Stage = if (std.mem.eql(u8, s[0..2], "ps")) .pixel else if (std.mem.eql(u8, s[0..2], "vs")) .vertex else return null;
    const major = s[3] -% '0';
    const minor = s[5] -% '0';
    if (major < 4 or major > 5 or minor > 1) return null;
    return .{ .stage = stage, .major = major, .minor = minor };
}

// ── System values ──────────────────────────────────────────────────────────

const SysName = struct { s: []const u8, v: u32 };
const sysnames = [_]SysName{
    .{ .s = "SV_POSITION", .v = 1 },
    .{ .s = "SV_CLIPDISTANCE", .v = 2 },
    .{ .s = "SV_CULLDISTANCE", .v = 3 },
    .{ .s = "SV_RENDERTARGETARRAYINDEX", .v = 4 },
    .{ .s = "SV_VIEWPORTARRAYINDEX", .v = 5 },
    .{ .s = "SV_VERTEXID", .v = 6 },
    .{ .s = "SV_PRIMITIVEID", .v = 7 },
    .{ .s = "SV_INSTANCEID", .v = 8 },
    .{ .s = "SV_ISFRONTFACE", .v = 9 },
    .{ .s = "SV_SAMPLEINDEX", .v = 10 },
    .{ .s = "SV_TARGET", .v = 64 },
    .{ .s = "SV_DEPTH", .v = 65 },
    .{ .s = "SV_COVERAGE", .v = 66 },
};

/// A semantic's name and index ("TEXCOORD3": "TEXCOORD", 3).
fn splitSemantic(s: []const u8) struct { name: []const u8, index: u32 } {
    var e = s.len;
    while (e > 0 and std.ascii.isDigit(s[e - 1])) e -= 1;
    const index = std.fmt.parseInt(u32, s[e..], 10) catch 0;
    return .{ .name = s[0..e], .index = index };
}
fn sysValue(name: []const u8) u32 {
    for (sysnames) |n| if (std.ascii.eqlIgnoreCase(name, n.s)) return n.v;
    return 0;
}
/// D3D_REGISTER_COMPONENT_TYPE for a D3D_SHADER_VARIABLE_TYPE.
fn compType(ty: u32) u32 {
    return switch (ty) {
        2 => 2, // int: sint32
        19, 1 => 1, // uint, bool: uint32
        else => 3, // float32
    };
}

// ── The linker ─────────────────────────────────────────────────────────────

pub const MAX_TOKENS = 1 << 16;
const MAX_REGS = 32;
const MAX_DECLS = 128;
const NONE: u32 = 0xFFFF_FFFF;

const NodeRegs = struct {
    inst: ?*const Instance = null,
    tbase: u32 = 0,
    vin: [MAX_REGS]u32 = .{NONE} ** MAX_REGS,
    vout: [MAX_REGS]u32 = .{NONE} ** MAX_REGS,
};

const Decl = struct {
    kind: BindKind,
    slot: u32,
    raw: [8]u32,
    len: u8,
    /// where in `raw` the slot is (and a constant buffer's size after it)
    slot_at: u8,
};

pub const Linker = struct {
    toks: [MAX_TOKENS]u32 = undefined,
    nt: u32 = 0,
    over: bool = false,
    chunk: [1 << 14]u8 = undefined,
    regs: [MAX_NODES]NodeRegs = undefined,
    decls: [MAX_DECLS]Decl = undefined,
    nd: u32 = 0,
    global_flags: u32 = 0,
    temps: u32 = 0,
    why_buf: [200]u8 = undefined,
    why_len: u8 = 0,

    /// What the last failure was, in words.
    pub fn why(k: *const Linker) []const u8 {
        return k.why_buf[0..k.why_len];
    }
    fn fail(k: *Linker, e: Error, comptime fmt: []const u8, args: anytype) Error {
        const s = std.fmt.bufPrint(&k.why_buf, fmt, args) catch k.why_buf[0..0];
        k.why_len = @intCast(s.len);
        return e;
    }
    fn put(k: *Linker, v: u32) void {
        if (k.nt >= MAX_TOKENS) {
            k.over = true;
            return;
        }
        k.toks[k.nt] = v;
        k.nt += 1;
    }

    /// Links graph `g` (its calls' functions from `libs`, matched by the
    /// namespace and library they were called with) into a shader for
    /// `target`, written into `out`; its size.
    pub fn link(k: *Linker, g: *const Graph, libs: []const *const Instance, target: Target, out: []u8) Error!usize {
        k.nt = 0;
        k.over = false;
        k.nd = 0;
        k.global_flags = 0;
        k.temps = 0;
        k.why_len = 0;
        const out_node = g.output orelse return k.fail(error.BadGraph, "the graph has no output signature", .{});

        // each call: its instance, its temps, its parameters' temps
        for (g.nodes[0..g.nn], 0..) |*nd, i| {
            k.regs[i] = .{};
            if (nd.kind != .call) continue;
            const inst = for (libs) |l| {
                if (l.lib == nd.lib and std.mem.eql(u8, l.namespace(), nd.ns[0..nd.ns_len])) break l;
            } else return k.fail(error.BadGraph, "no library instance in namespace '{s}' for {s}", .{ nd.ns[0..nd.ns_len], nd.func.name });
            k.regs[i].inst = inst;
            try k.scan(nd.func, &k.regs[i]);
            var e: u32 = 0;
            while (e < nd.func.entries()) : (e += 1) {
                const p = nd.func.entry(e) orelse return error.BadLibrary;
                if (p.rows > 1) return k.fail(error.Unsupported, "{s}: matrix parameter {s} (not done yet)", .{ nd.func.name, p.name });
                if (p.flags & PF_IN != 0) {
                    if (p.in_reg < 0 or p.in_reg >= MAX_REGS) return error.BadLibrary;
                    const r: usize = @intCast(p.in_reg);
                    if (k.regs[i].vin[r] == NONE) {
                        k.regs[i].vin[r] = k.temps;
                        k.temps += 1;
                    }
                }
                if (p.flags & PF_OUT != 0) {
                    if (p.out_reg < 0 or p.out_reg >= MAX_REGS) return error.BadLibrary;
                    const r: usize = @intCast(p.out_reg);
                    if (k.regs[i].vout[r] == NONE) {
                        k.regs[i].vout[r] = k.temps;
                        k.temps += 1;
                    }
                }
            }
        }

        // the program
        const pixel = target.stage == .pixel;
        k.put((@as(u32, @intFromEnum(target.stage)) << 16) | (@as(u32, target.major) << 4) | target.minor);
        k.put(0);
        if (k.global_flags != 0) k.put(OP_DCL_GLOBAL_FLAGS | (k.global_flags << 11) | (1 << 24));
        for ([_]BindKind{ .cb, .sampler, .resource }) |kind| {
            for (k.decls[0..k.nd]) |d| {
                if (d.kind != kind) continue;
                for (d.raw[0..d.len]) |t| k.put(t);
            }
        }
        // inputs
        if (g.input) |in_node| {
            var i: u32 = 0;
            while (i < g.nodes[in_node].n) : (i += 1) {
                const p = g.sigParam(in_node, i).?;
                if (p.rows > 1) return k.fail(error.Unsupported, "input {s}: matrices are not done yet", .{p.name});
                const mask = maskOf(p);
                const sv = sysValue(splitSemantic(p.semantic).name);
                const opnd = 2 | (mask << 4) | (REG_INPUT << 12) | (1 << 20);
                if (pixel) {
                    if (sv == 1) {
                        k.put(OP_DCL_INPUT_PS_SIV | (4 << 11) | (4 << 24)); // linear noperspective
                        k.put(opnd);
                        k.put(i);
                        k.put(sv);
                    } else if (sv == 7 or sv == 9 or sv == 10) {
                        k.put(OP_DCL_INPUT_PS_SGV | (4 << 24));
                        k.put(opnd);
                        k.put(i);
                        k.put(sv);
                    } else {
                        const mode: u32 = if (p.interp != 0) p.interp else if (compType(p.ty) == 3) 2 else 1;
                        k.put(OP_DCL_INPUT_PS | (mode << 11) | (3 << 24));
                        k.put(opnd);
                        k.put(i);
                    }
                } else if (sv == 6 or sv == 8) {
                    k.put(OP_DCL_INPUT_SGV | (4 << 24));
                    k.put(opnd);
                    k.put(i);
                    k.put(sv);
                } else {
                    k.put(OP_DCL_INPUT | (3 << 24));
                    k.put(opnd);
                    k.put(i);
                }
            }
        }
        // outputs
        {
            var i: u32 = 0;
            while (i < g.nodes[out_node].n) : (i += 1) {
                const p = g.sigParam(out_node, i).?;
                if (p.rows > 1) return k.fail(error.Unsupported, "output {s}: matrices are not done yet", .{p.name});
                const sem = splitSemantic(p.semantic);
                const sv = sysValue(sem.name);
                if (sv == 65 or sv == 66) return k.fail(error.Unsupported, "output {s}: SV_Depth and SV_Coverage are not done yet", .{p.semantic});
                const opnd = 2 | (maskOf(p) << 4) | (REG_OUTPUT << 12) | (1 << 20);
                if (!pixel and sv == 1) {
                    k.put(OP_DCL_OUTPUT_SIV | (4 << 24));
                    k.put(opnd);
                    k.put(outReg(g, out_node, i, pixel));
                    k.put(sv);
                } else {
                    k.put(OP_DCL_OUTPUT | (3 << 24));
                    k.put(opnd);
                    k.put(outReg(g, out_node, i, pixel));
                }
            }
        }
        if (k.temps > 0) {
            k.put(OP_DCL_TEMPS | (2 << 24));
            k.put(k.temps);
        }
        // the calls, each after the values passed into it
        for (g.nodes[0..g.nn], 0..) |*nd, i| {
            if (nd.kind != .call) continue;
            try k.passesInto(g, @intCast(i), pixel);
            try k.body(nd.func, &k.regs[i]);
        }
        try k.passesInto(g, out_node, pixel);
        k.put(OP_RET | (1 << 24));
        if (k.over) return k.fail(error.NoSpace, "the linked shader is too long", .{});
        k.toks[1] = k.nt;

        // the container: RDEF, ISGN, OSGN, SHDR/SHEX
        var w = ct.W{ .buf = &k.chunk };
        const rdef_at = w.n;
        const prog: u32 = (@as(u32, if (pixel) 0xFFFF else 0xFFFE) << 16) | (@as(u32, target.major) << 8) | target.minor;
        w.u32_(0); // constant buffers
        w.u32_(0);
        w.u32_(0); // bindings
        w.u32_(0);
        w.u32_(prog);
        w.u32_(0);
        const creator_at = w.n;
        w.u32_(0);
        if (target.major >= 5) {
            w.bytes("RD11");
            for ([_]u32{ 60, 24, 32, 40, 36, 12 }) |v| w.u32_(v);
            w.u32_(0);
        }
        w.patch(creator_at, @intCast(w.str(CREATOR) - rdef_at));
        w.pad();
        const rdef_end = w.n;
        var elems: [MAX_SIG]ct.SigElem = undefined;
        const isgn_at = w.n;
        var ne: usize = 0;
        if (g.input) |in_node| {
            var i: u32 = 0;
            while (i < g.nodes[in_node].n) : (i += 1) {
                const p = g.sigParam(in_node, i).?;
                const sem = splitSemantic(p.semantic);
                var sv = sysValue(sem.name);
                if (!pixel and sv == 1) sv = 0;
                const m: u8 = @intCast(maskOf(p));
                elems[ne] = .{ .name = sem.name, .index = sem.index, .sys = sv, .comp = compType(p.ty), .reg = i, .mask = m, .rw = m };
                ne += 1;
            }
        }
        ct.signature(&w, elems[0..ne], false);
        const isgn_end = w.n;
        const osgn_at = w.n;
        ne = 0;
        {
            var i: u32 = 0;
            while (i < g.nodes[out_node].n) : (i += 1) {
                const p = g.sigParam(out_node, i).?;
                const sem = splitSemantic(p.semantic);
                // (a pixel shader's outputs carry no system value, as fxc writes them)
                const sv: u32 = if (pixel) 0 else sysValue(sem.name);
                elems[ne] = .{ .name = sem.name, .index = sem.index, .sys = sv, .comp = compType(p.ty), .reg = outReg(g, out_node, i, pixel), .mask = @intCast(maskOf(p)), .rw = 0 };
                ne += 1;
            }
        }
        ct.signature(&w, elems[0..ne], false);
        const osgn_end = w.n;
        if (w.over) return k.fail(error.NoSpace, "the signatures are too long", .{});
        const code = std.mem.sliceAsBytes(k.toks[0..k.nt]);
        const chunks = [_]ct.Chunk{
            .{ .tag = "RDEF", .data = k.chunk[rdef_at..rdef_end] },
            .{ .tag = "ISGN", .data = k.chunk[isgn_at..isgn_end] },
            .{ .tag = "OSGN", .data = k.chunk[osgn_at..osgn_end] },
            .{ .tag = if (target.major >= 5) "SHEX" else "SHDR", .data = code },
        };
        return ct.container(out, &chunks) orelse return k.fail(error.NoSpace, "the output buffer is too small", .{});
    }

    /// A function's declarations: its temps, the constant buffers, samplers
    /// and textures it declares (moved to their bound slots, one
    /// declaration per slot), and what it uses that is not done yet.
    fn scan(k: *Linker, f: Function, r: *NodeRegs) Error!void {
        if (f.code[0] >> 16 != LIBRARY_PROGRAM) return k.fail(error.BadLibrary, "{s} is not a library function", .{f.name});
        const t = f.code;
        var p: usize = 2;
        var temps: u32 = 0;
        while (p < t.len) {
            const tok = t[p];
            const op = tok & 0x7ff;
            if (op == OP_CUSTOMDATA) return k.fail(error.Unsupported, "{s}: immediate constant buffers are not done yet", .{f.name});
            const len = opLen(tok);
            if (len == 0 or p + len > t.len) return error.BadLibrary;
            const raw = t[p..][0..len];
            switch (op) {
                OP_DCL_TEMPS => temps = if (len > 1) raw[1] else 0,
                OP_DCL_GLOBAL_FLAGS => k.global_flags |= (tok >> 11) & 0x1fff,
                OP_DCL_CONSTANT_BUFFER, OP_DCL_SAMPLER, OP_DCL_RESOURCE => try k.declare(f, raw, r),
                OP_DCL_INPUT...OP_DCL_OUTPUT_SIV => {},
                OP_RET => if (p + len != t.len) return k.fail(error.Unsupported, "{s}: returns before its end (not done yet)", .{f.name}),
                OP_RETC, OP_CALL, OP_CALLC, OP_LABEL => return k.fail(error.Unsupported, "{s}: calls and early returns are not done yet", .{f.name}),
                else => if ((op >= OP_DCL_RESOURCE and op <= OP_DCL_GLOBAL_FLAGS) or op >= OP_SM5_FIRST)
                    return k.fail(error.Unsupported, "{s}: opcode {d} is not done yet", .{ f.name, op }),
            }
            p += len;
        }
        r.tbase = k.temps;
        k.temps += temps;
    }

    /// A constant buffer, sampler or texture declaration, at its bound slot.
    fn declare(k: *Linker, f: Function, raw: []align(1) const u32, r: *const NodeRegs) Error!void {
        const op = raw[0] & 0x7ff;
        var q: usize = 1;
        if (raw[0] & 0x8000_0000 != 0) {
            while (q < raw.len and raw[q] & 0x8000_0000 != 0) q += 1;
            q += 1;
        }
        if (q >= raw.len or raw.len > 8) return error.BadLibrary;
        const otok = raw[q];
        q += 1;
        if (otok & 0x8000_0000 != 0) q += 1;
        if (q >= raw.len) return error.BadLibrary;
        const kind: BindKind = switch (op) {
            OP_DCL_CONSTANT_BUFFER => .cb,
            OP_DCL_SAMPLER => .sampler,
            else => .resource,
        };
        const m = r.inst.?.map(kind, raw[q]);
        var d = Decl{ .kind = kind, .slot = m.slot, .raw = undefined, .len = @intCast(raw.len), .slot_at = @intCast(q) };
        for (raw, 0..) |v, i| d.raw[i] = v;
        d.raw[q] = m.slot;
        if (kind == .cb) {
            if (q + 1 >= raw.len) return error.BadLibrary;
            if (m.offset % 16 != 0) return k.fail(error.Unsupported, "{s}: a constant buffer offset of {d} bytes (not a whole register)", .{ f.name, m.offset });
            d.raw[q + 1] = raw[q + 1] + m.offset / 16;
        }
        for (k.decls[0..k.nd]) |*e| {
            if (e.kind != kind or e.slot != m.slot) continue;
            if (kind == .cb) {
                const at = e.slot_at + 1;
                e.raw[at] = @max(e.raw[at], d.raw[q + 1]);
                // (dynamically indexed if any function indexes it so)
                e.raw[0] |= d.raw[0] & (1 << 11);
            }
            return;
        }
        if (k.nd >= MAX_DECLS) return error.TooMany;
        k.decls[k.nd] = d;
        k.nd += 1;
    }

    /// A function's instructions, its registers renamed.
    fn body(k: *Linker, f: Function, r: *const NodeRegs) Error!void {
        const t = f.code;
        var p: usize = 2;
        while (p < t.len) {
            const tok = t[p];
            const op = tok & 0x7ff;
            const len = opLen(tok);
            const end = p + len;
            if ((op >= OP_DCL_RESOURCE and op <= OP_DCL_GLOBAL_FLAGS) or op == OP_RET) {
                p = end;
                continue;
            }
            const at = k.nt;
            k.put(tok);
            var q = p + 1;
            if (tok & 0x8000_0000 != 0) {
                while (q < end) {
                    const e = t[q];
                    k.put(e);
                    q += 1;
                    if (e & 0x8000_0000 == 0) break;
                }
            }
            while (q < end) try k.operand(f, t, &q, end, r);
            if (q != end) return error.BadLibrary;
            const n = k.nt - at;
            if (n > 0x7f) return error.BadLibrary;
            if (at < MAX_TOKENS) k.toks[at] = (tok & ~@as(u32, 0x7f << 24)) | (n << 24);
            p = end;
        }
    }

    /// One operand, renamed.
    fn operand(k: *Linker, f: Function, t: []align(1) const u32, q: *usize, end: usize, r: *const NodeRegs) Error!void {
        if (q.* >= end) return error.BadLibrary;
        var tok = t[q.*];
        q.* += 1;
        const ty = (tok >> 12) & 0xff;
        const at = k.nt;
        k.put(tok);
        if (tok & 0x8000_0000 != 0) {
            while (q.* < end) {
                const e = t[q.*];
                k.put(e);
                q.* += 1;
                if (e & 0x8000_0000 == 0) break;
            }
        }
        const comps: usize = switch (tok & 3) {
            0 => 0,
            1 => 1,
            2 => 4,
            else => return error.BadLibrary,
        };
        if (ty == REG_IMM32) {
            if (q.* + comps > end) return error.BadLibrary;
            for (0..comps) |_| {
                k.put(t[q.*]);
                q.* += 1;
            }
            return;
        }
        if (ty == REG_IMM64) return k.fail(error.Unsupported, "{s}: 64-bit immediates are not done yet", .{f.name});
        var new_ty = ty;
        var cb_src: u32 = 0;
        switch (ty) {
            REG_TEMP, REG_INPUT, REG_OUTPUT, REG_CB, REG_RESOURCE, REG_SAMPLER, REG_NULL => {},
            else => return k.fail(error.Unsupported, "{s}: register type {d} is not done yet", .{ f.name, ty }),
        }
        const dims: u32 = (tok >> 20) & 3;
        var d: u32 = 0;
        while (d < dims) : (d += 1) {
            const shift: u5 = @intCast(22 + d * 3);
            var rep = (tok >> shift) & 7;
            if (rep == 1 or rep > 3) return k.fail(error.Unsupported, "{s}: 64-bit register indices are not done yet", .{f.name});
            if (rep != 0 and (ty == REG_INPUT or ty == REG_OUTPUT)) return k.fail(error.Unsupported, "{s}: relative indexing of inputs and outputs is not done yet", .{f.name});
            var imm: u32 = 0;
            if (rep == 0 or rep == 3) {
                if (q.* >= end) return error.BadLibrary;
                imm = t[q.*];
                q.* += 1;
            }
            var v = imm;
            switch (ty) {
                REG_TEMP => v = imm + r.tbase,
                REG_INPUT, REG_OUTPUT => {
                    if (imm >= MAX_REGS) return error.BadLibrary;
                    v = if (ty == REG_INPUT) r.vin[imm] else r.vout[imm];
                    if (v == NONE) return k.fail(error.BadLibrary, "{s}: {s}{d} is no parameter's", .{ f.name, if (ty == REG_INPUT) "v" else "o", imm });
                    new_ty = REG_TEMP;
                },
                REG_CB => {
                    if (d == 0) {
                        if (rep != 0) return k.fail(error.Unsupported, "{s}: constant buffer arrays are not done yet", .{f.name});
                        cb_src = imm;
                        v = r.inst.?.map(.cb, imm).slot;
                    } else {
                        // (the element: moved by the binding's offset)
                        v = imm + r.inst.?.map(.cb, cb_src).offset / 16;
                    }
                },
                REG_RESOURCE => v = r.inst.?.map(.resource, imm).slot,
                REG_SAMPLER => v = r.inst.?.map(.sampler, imm).slot,
                else => {},
            }
            if (rep == 2 and v != imm) {
                rep = 3;
                tok = (tok & ~(@as(u32, 7) << shift)) | (@as(u32, 3) << shift);
            }
            if (rep == 0 or rep == 3) k.put(v);
            if (rep == 2 or rep == 3) try k.operand(f, t, q, end, r);
        }
        tok = (tok & ~(@as(u32, 0xff) << 12)) | (new_ty << 12);
        if (at < MAX_TOKENS) k.toks[at] = tok;
    }

    /// The values passed into node `dst`, as movs.
    fn passesInto(k: *Linker, g: *const Graph, dst: u16, pixel: bool) Error!void {
        for (g.passes[0..g.np]) |ps| {
            if (ps.dst != dst) continue;
            const s = try k.where(g, ps.src, ps.src_param, false, pixel);
            const d = try k.where(g, ps.dst, ps.dst_param, true, pixel);
            var mask: u32 = 0;
            var sw: [4]u32 = .{ 0, 0, 0, 0 };
            if (ps.n == 0) {
                const n = @min(s.n, d.n);
                for (0..n) |c| {
                    const dc = d.comp + @as(u32, @intCast(c));
                    if (dc > 3) return error.BadGraph;
                    mask |= @as(u32, 1) << @intCast(dc);
                    sw[dc] = @min(s.comp + @as(u32, @intCast(c)), 3);
                }
            } else {
                for (0..ps.n) |c| {
                    const dc = d.comp + ps.dst_sw[c];
                    const sc = s.comp + ps.src_sw[c];
                    if (dc > 3 or sc > 3) return error.BadGraph;
                    mask |= @as(u32, 1) << @intCast(dc);
                    sw[dc] = sc;
                }
            }
            if (mask == 0) continue;
            // (unwritten components read the first written one's source)
            const first: u32 = @ctz(mask);
            for (0..4) |c| {
                if (mask & (@as(u32, 1) << @intCast(c)) == 0) sw[c] = sw[first];
            }
            k.put(OP_MOV | (5 << 24));
            k.put(2 | (mask << 4) | (d.ty << 12) | (1 << 20));
            k.put(d.reg);
            k.put(2 | (1 << 2) | (sw[0] << 4) | (sw[1] << 6) | (sw[2] << 8) | (sw[3] << 10) | (s.ty << 12) | (1 << 20));
            k.put(s.reg);
        }
    }

    const Loc = struct { ty: u32, reg: u32, comp: u32, n: u32 };

    /// Where a node's parameter lives: as a value passed out (`into`
    /// false) or into it.
    fn where(k: *Linker, g: *const Graph, node: u16, param: i32, into: bool, pixel: bool) Error!Loc {
        const nd = &g.nodes[node];
        switch (nd.kind) {
            .input => {
                if (into) return k.fail(error.BadGraph, "a value passed into the input signature", .{});
                if (param < 0) return error.BadGraph;
                const p = g.sigParam(node, @intCast(param)) orelse return k.fail(error.BadGraph, "the input signature has no parameter {d}", .{param});
                return .{ .ty = REG_INPUT, .reg = @intCast(param), .comp = 0, .n = colsOf(p) };
            },
            .output => {
                if (!into) return k.fail(error.BadGraph, "a value passed out of the output signature", .{});
                if (param < 0) return error.BadGraph;
                const p = g.sigParam(node, @intCast(param)) orelse return k.fail(error.BadGraph, "the output signature has no parameter {d}", .{param});
                return .{ .ty = REG_OUTPUT, .reg = outReg(g, node, @intCast(param), pixel), .comp = 0, .n = colsOf(p) };
            },
            .call => {
                const p = nd.func.param(param) orelse return k.fail(error.BadGraph, "{s} has no parameter {d}", .{ nd.func.name, param });
                const r = &k.regs[node];
                if (into) {
                    if (p.flags & PF_IN == 0) return k.fail(error.BadGraph, "{s}: {s} is not an input", .{ nd.func.name, p.name });
                    return .{ .ty = REG_TEMP, .reg = r.vin[@intCast(p.in_reg)], .comp = @intCast(@max(p.in_comp, 0)), .n = colsOf(p) };
                }
                if (p.flags & PF_OUT == 0) return k.fail(error.BadGraph, "{s}: {s} is not an output", .{ nd.func.name, p.name });
                return .{ .ty = REG_TEMP, .reg = r.vout[@intCast(p.out_reg)], .comp = @intCast(@max(p.out_comp, 0)), .n = colsOf(p) };
            },
        }
    }
};

/// The text the linked shader's RDEF names as its maker.
pub const CREATOR = "Galaxy HLSL Linker (zpm) 1.0";

fn colsOf(p: Param) u32 {
    return if (p.class == 0) 1 else @max(@min(p.cols, 4), 1);
}
fn maskOf(p: Param) u32 {
    return (@as(u32, 1) << @intCast(colsOf(p))) - 1;
}
/// An output parameter's register: a pixel shader's SV_TargetN is oN; the
/// rest are in signature order.
fn outReg(g: *const Graph, node: u16, i: u32, pixel: bool) u32 {
    if (pixel) {
        const p = g.sigParam(node, i).?;
        const sem = splitSemantic(p.semantic);
        if (sysValue(sem.name) == 64) return sem.index;
    }
    return i;
}

// ── Tests ──────────────────────────────────────────────────────────────────
// (a library built here by hand, in the layout Microsoft's compiler writes)

const testing = std.testing;

fn lfsEntry(w: *ct.W, strs: *ct.W, base: u32, name: []const u8, sem: []const u8, flags: u32, in_reg: i32, out_reg: i32) void {
    w.u32_(base + strs.str(name));
    w.u32_(if (sem.len == 0) 0 else base + strs.str(sem));
    for ([_]u32{ 3, 1, 1, 4, 0, flags }) |v| w.u32_(v);
    for ([_]i32{ in_reg, if (in_reg < 0) -1 else 0, out_reg, if (out_reg < 0) -1 else 0 }) |v| w.u32_(@bitCast(v));
}

/// float4 add1(float4 a) { return a + cb0[0]; }
fn testLibrary(out: []u8) usize {
    var lfs_buf: [512]u8 = undefined;
    var str_buf: [128]u8 = undefined;
    var w = ct.W{ .buf = &lfs_buf };
    var strs = ct.W{ .buf = &str_buf };
    w.u32_(2);
    w.u32_(8);
    const base: u32 = 8 + 2 * 48;
    lfsEntry(&w, &strs, base, "add1", "", PF_OUT, -1, 0);
    lfsEntry(&w, &strs, base, "a", "", PF_IN, 0, -1);
    w.bytes(str_buf[0..strs.n]);
    w.pad();
    const code = [_]u32{
        0xFFF00040,             0,
        0x59 | (4 << 24),       0x208E46, 0, 1, // dcl_constantbuffer cb0[1]
        0x5f | (3 << 24),       0x1010F2, 0, // dcl_input v0
        0x65 | (3 << 24),       0x1020F2, 0, // dcl_output o0
        0x00 | (8 << 24),       0x1020F2, 0, 0x101E46, 0, 0x208E46, 0, 0, // add o0, v0, cb0[0]
        0x3e | (1 << 24),
    };
    var c = code;
    c[1] = c.len;
    var inner: [1024]u8 = undefined;
    const in_n = ct.container(&inner, &[_]ct.Chunk{
        .{ .tag = "LFS0", .data = lfs_buf[0..w.n] },
        .{ .tag = "SHDR", .data = std.mem.sliceAsBytes(&c) },
    }).?;
    var head_buf: [64]u8 = undefined;
    var h = ct.W{ .buf = &head_buf };
    for ([_]u32{ 1, 0, 0, 1, 0x14, 0, 0x1c }) |v| h.u32_(v);
    _ = h.str("add1");
    h.pad();
    return ct.container(out, &[_]ct.Chunk{
        .{ .tag = "LIBF", .data = inner[0..in_n] },
        .{ .tag = "LIBH", .data = head_buf[0..h.n] },
    }).?;
}

var test_linker: Linker = .{};

test "a library function links into a pixel shader, its buffer moved by its binding" {
    var lib_bytes: [2048]u8 = undefined;
    const lib = try Library.parse(lib_bytes[0..testLibrary(&lib_bytes)]);
    try testing.expectEqual(@as(u32, 1), lib.count);
    const f = try lib.find("add1");
    try testing.expect(f.hasReturn());
    try testing.expectEqual(@as(u32, 1), f.paramCount());
    try testing.expectEqualStrings("a", f.param(0).?.name);

    var inst = try Instance.init(&lib, "");
    try inst.bind(.cb, 0, 2, 1, 32);
    var g: Graph = .{};
    const in = try g.setInput(&.{.{ .name = "uv", .semantic = "TEXCOORD0" }});
    const out = try g.setOutput(&.{.{ .name = "color", .semantic = "SV_Target0" }});
    const call = try g.call("", &lib, "add1");
    try g.pass(in, 0, call, 0);
    try g.passSwizzle(call, RETURN, "xyzw", out, 0, "");

    var blob: [4096]u8 = undefined;
    const n = test_linker.link(&g, &.{&inst}, parseTarget("ps_4_0").?, &blob) catch |e| {
        std.debug.print("link: {s}\n", .{test_linker.why()});
        return e;
    };
    var text: [4096]u8 = undefined;
    const tn = try @import("disasm.sig").disassemble(blob[0..n], &text);
    const t = text[0..tn];
    errdefer std.debug.print("{s}\n", .{t});
    try testing.expect(std.mem.indexOf(u8, t, "ps_4_0") != null);
    try testing.expect(std.mem.indexOf(u8, t, "CB2[3]") != null);
    try testing.expect(std.mem.indexOf(u8, t, "cb2[2]") != null);
    try testing.expect(std.mem.indexOf(u8, t, "SV_Target") != null);
    try testing.expect(std.mem.indexOf(u8, t, "o0") != null);
}

test "targets" {
    try testing.expect(parseTarget("ps_4_0_level_9_3").?.level9);
    try testing.expectEqual(@as(u8, 4), parseTarget("vs_4_0_level_9_1").?.major);
    try testing.expect(parseTarget("ps_4_1_level_9_3") == null);
    try testing.expect(parseTarget("ps_4_0_level_9_4") == null);
    try testing.expect(!parseTarget("ps_5_0").?.level9);
    try testing.expect(parseTarget("ps_2_0") == null);
}

test "an unknown function and a missing instance are refused" {
    var lib_bytes: [2048]u8 = undefined;
    const lib = try Library.parse(lib_bytes[0..testLibrary(&lib_bytes)]);
    var g: Graph = .{};
    try testing.expectError(error.NoFunction, g.call("", &lib, "nope"));
    _ = try g.setOutput(&.{.{ .name = "color", .semantic = "SV_Target0" }});
    _ = try g.call("other", &lib, "add1");
    var blob: [4096]u8 = undefined;
    try testing.expectError(error.BadGraph, test_linker.link(&g, &.{}, parseTarget("ps_4_0").?, &blob));
}
