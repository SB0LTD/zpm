//! CodeView: the records that describe the symbols, types and lines of a program to Windows
//! debuggers. Each function here writes one record into an `Out`; nothing is kept between calls.
//!
//! Facts from Microsoft's published `cvinfo.h` (MIT) and the PDB documentation of the LLVM project.

const std = @import("std");

pub const Error = error{ NoSpace, TooLong };

/// Bytes the caller owns, filled from the front.
pub const Out = struct {
    buf: []u8,
    n: usize = 0,

    pub fn init(buf: []u8) Out {
        return .{ .buf = buf };
    }
    pub fn written(o: *const Out) []u8 {
        return o.buf[0..o.n];
    }
    pub fn take(o: *Out, len: usize) Error![]u8 {
        if (len > o.buf.len - o.n) return error.NoSpace;
        defer o.n += len;
        return o.buf[o.n..][0..len];
    }
    pub fn bytes(o: *Out, x: []const u8) Error!void {
        @memcpy(try o.take(x.len), x);
    }
    pub fn zeros(o: *Out, len: usize) Error!void {
        @memset(try o.take(len), 0);
    }
    pub fn int(o: *Out, comptime T: type, x: T) Error!void {
        std.mem.writeInt(T, (try o.take(@sizeOf(T)))[0..@sizeOf(T)], x, .little);
    }
    pub fn u8_(o: *Out, x: u8) Error!void {
        (try o.take(1))[0] = x;
    }
    pub fn u16_(o: *Out, x: u16) Error!void {
        try o.int(u16, x);
    }
    pub fn u32_(o: *Out, x: u32) Error!void {
        try o.int(u32, x);
    }
    /// A string and its final zero. A zero inside would end it early for the reader.
    pub fn str(o: *Out, x: []const u8) Error!void {
        try o.bytes(x[0 .. std.mem.indexOfScalar(u8, x, 0) orelse x.len]);
        try o.u8_(0);
    }
    pub fn alignZero(o: *Out, to: usize) Error!void {
        try o.zeros((to - (o.n % to)) % to);
    }
    pub fn patch(o: *Out, comptime T: type, at: usize, x: T) void {
        std.mem.writeInt(T, o.buf[at..][0..@sizeOf(T)], x, .little);
    }
};

pub fn get(comptime T: type, bytes: []const u8, at: usize) T {
    return std.mem.readInt(T, bytes[at..][0..@sizeOf(T)], .little);
}
pub fn put(comptime T: type, bytes: []u8, at: usize, x: T) void {
    std.mem.writeInt(T, bytes[at..][0..@sizeOf(T)], x, .little);
}

/// No record is longer, its length field included.
pub const max_record = 0xff00;
/// The longest name a record gets: its other fields and the padding have room next to it.
pub const max_name = 0xf000;

pub fn cut(name: []const u8) []const u8 {
    return name[0..@min(name.len, max_name)];
}

// ── Processors and registers ──

pub const Cpu = enum {
    x86,
    x64,
    arm64,
    /// 32-bit ARM with Thumb-2.
    arm,

    /// CV_CPU_TYPE_e
    pub fn compile3(c: Cpu) u16 {
        return switch (c) {
            .x86 => 0x07,
            .x64 => 0xd0,
            .arm64 => 0xf6,
            .arm => 0xf4,
        };
    }
    /// IMAGE_FILE_MACHINE_*
    pub fn machine(c: Cpu) u16 {
        return switch (c) {
            .x86 => 0x014c,
            .x64 => 0x8664,
            .arm64 => 0xaa64,
            .arm => 0x01c4,
        };
    }
    /// The CodeView number of the lowest `size` bytes of the register with this DWARF number, or of all
    /// of it if they have no name of their own; null: it has none.
    pub fn part(c: Cpu, dwarf: u32, size: u32) ?u16 {
        switch (c) {
            .x64 => if (dwarf < 8) {
                // rax rdx rcx rbx rsi rdi rbp rsp
                const names: [8]u16 = switch (size) {
                    1 => .{ 1, 3, 2, 4, 324, 325, 326, 327 },
                    2 => .{ 9, 11, 10, 12, 15, 16, 14, 13 },
                    4 => .{ 17, 19, 18, 20, 23, 24, 22, 21 },
                    else => return c.register(dwarf),
                };
                return names[dwarf];
            } else if (dwarf < 16) switch (size) {
                1 => return @intCast(344 + dwarf - 8),
                2 => return @intCast(352 + dwarf - 8),
                4 => return @intCast(360 + dwarf - 8),
                else => {},
            },
            .arm64 => if (dwarf < 31) {
                if (size <= 4) return @intCast(10 + dwarf); // w0-w30
            } else if (dwarf >= 64 and dwarf < 96) switch (size) {
                4 => return @intCast(100 + dwarf - 64), // s0-s31
                8 => return @intCast(140 + dwarf - 64), // d0-d31
                else => {},
            },
            .x86, .arm => {},
        }
        return c.register(dwarf);
    }
    /// The CodeView number of the whole register with this DWARF number; null: it has none.
    pub fn register(c: Cpu, dwarf: u32) ?u16 {
        switch (c) {
            .x86 => {
                // eax ecx edx ebx esp ebp esi edi
                if (dwarf < 8) return @intCast(17 + dwarf);
                if (dwarf == 8) return 33; // eip
                if (dwarf >= 21 and dwarf < 29) return @intCast(154 + dwarf - 21);
                return null;
            },
            .x64 => {
                // rax rdx rcx rbx rsi rdi rbp rsp
                const gp = [8]u16{ 328, 331, 330, 329, 332, 333, 334, 335 };
                if (dwarf < 8) return gp[dwarf];
                if (dwarf < 16) return @intCast(336 + dwarf - 8);
                if (dwarf == 16) return 33; // rip
                if (dwarf < 25) return @intCast(154 + dwarf - 17); // xmm0-7
                if (dwarf < 33) return @intCast(252 + dwarf - 25); // xmm8-15
                return null;
            },
            .arm64 => {
                // x0-x28, fp, lr, sp are 50-81
                if (dwarf < 32) return @intCast(50 + dwarf);
                if (dwarf == 32) return 83; // pc
                if (dwarf >= 64 and dwarf < 96) return @intCast(180 + dwarf - 64); // q0-q31
                return null;
            },
            .arm => {
                // r0-r12, sp, lr, pc
                if (dwarf < 16) return @intCast(10 + dwarf);
                if (dwarf >= 256 and dwarf < 288) return @intCast(300 + dwarf - 256); // d0-d31
                return null;
            },
        }
    }
};

// ── Symbols ──

pub const S = struct {
    pub const end: u16 = 0x0006;
    pub const skip: u16 = 0x0007;
    pub const frameproc: u16 = 0x1012;
    pub const annotation: u16 = 0x1019;
    pub const objname: u16 = 0x1101;
    pub const thunk32: u16 = 0x1102;
    pub const block32: u16 = 0x1103;
    pub const label32: u16 = 0x1105;
    pub const register: u16 = 0x1106;
    pub const constant: u16 = 0x1107;
    pub const udt: u16 = 0x1108;
    pub const coboludt: u16 = 0x1109;
    pub const bprel32: u16 = 0x110b;
    pub const ldata32: u16 = 0x110c;
    pub const gdata32: u16 = 0x110d;
    pub const pub32: u16 = 0x110e;
    pub const lproc32: u16 = 0x110f;
    pub const gproc32: u16 = 0x1110;
    pub const regrel32: u16 = 0x1111;
    pub const lthread32: u16 = 0x1112;
    pub const gthread32: u16 = 0x1113;
    pub const compile2: u16 = 0x1116;
    pub const lmandata: u16 = 0x111c;
    pub const gmandata: u16 = 0x111d;
    pub const unamespace: u16 = 0x1124;
    pub const procref: u16 = 0x1125;
    pub const dataref: u16 = 0x1126;
    pub const lprocref: u16 = 0x1127;
    pub const trampoline: u16 = 0x112c;
    pub const manconstant: u16 = 0x112d;
    pub const sepcode: u16 = 0x1132;
    pub const section: u16 = 0x1136;
    pub const coffgroup: u16 = 0x1137;
    pub const @"export": u16 = 0x1138;
    pub const callsiteinfo: u16 = 0x1139;
    pub const framecookie: u16 = 0x113a;
    pub const compile3: u16 = 0x113c;
    pub const envblock: u16 = 0x113d;
    pub const local: u16 = 0x113e;
    pub const defrange: u16 = 0x113f;
    pub const defrange_subfield: u16 = 0x1140;
    pub const defrange_register: u16 = 0x1141;
    pub const defrange_framepointer_rel: u16 = 0x1142;
    pub const defrange_subfield_register: u16 = 0x1143;
    pub const defrange_framepointer_rel_full_scope: u16 = 0x1144;
    pub const defrange_register_rel: u16 = 0x1145;
    pub const lproc32_id: u16 = 0x1146;
    pub const gproc32_id: u16 = 0x1147;
    pub const buildinfo: u16 = 0x114c;
    pub const inlinesite: u16 = 0x114d;
    pub const inlinesite_end: u16 = 0x114e;
    pub const proc_id_end: u16 = 0x114f;
    pub const filestatic: u16 = 0x1153;
    pub const lproc32_dpc: u16 = 0x1155;
    pub const lproc32_dpc_id: u16 = 0x1156;
    pub const armswitchtable: u16 = 0x1159;
    pub const callees: u16 = 0x115a;
    pub const callers: u16 = 0x115b;
    pub const inlinesite2: u16 = 0x115d;
    pub const heapallocsite: u16 = 0x115e;
    pub const inlinees: u16 = 0x1168;

    pub fn opens(kind: u16) bool {
        return switch (kind) {
            S.gproc32, S.lproc32, S.gproc32_id, S.lproc32_id, S.lproc32_dpc, S.lproc32_dpc_id => true,
            S.thunk32, S.block32, S.sepcode, S.inlinesite, S.inlinesite2 => true,
            else => false,
        };
    }
    pub fn closes(kind: u16) bool {
        return kind == S.end or kind == S.inlinesite_end or kind == S.proc_id_end;
    }
    pub fn isProc(kind: u16) bool {
        return switch (kind) {
            S.gproc32, S.lproc32, S.gproc32_id, S.lproc32_id, S.lproc32_dpc, S.lproc32_dpc_id => true,
            else => false,
        };
    }
};

/// Starts a record; `endSymbol` or `endType` finishes it.
pub fn begin(o: *Out, kind: u16) Error!usize {
    const at = o.n;
    try o.u16_(0);
    try o.u16_(kind);
    return at;
}
fn finish(o: *Out, at: usize) Error!void {
    const len = o.n - at;
    if (len > max_record) return error.TooLong;
    o.patch(u16, at, @intCast(len - 2));
}
pub fn endSymbol(o: *Out, at: usize) Error!void {
    try o.zeros((4 - ((o.n - at) % 4)) % 4);
    try finish(o, at);
}

pub fn compile3(o: *Out, cpu: Cpu, language: u8, version: [4]u16, name: []const u8) Error!void {
    const r = try begin(o, S.compile3);
    try o.u32_(language);
    try o.u16_(cpu.compile3());
    for (version) |x| try o.u16_(x); // front end
    for (version) |x| try o.u16_(x); // back end
    try o.str(cut(name));
    try endSymbol(o, r);
}
pub fn objname(o: *Out, name: []const u8) Error!void {
    const r = try begin(o, S.objname);
    try o.u32_(0);
    try o.str(cut(name));
    try endSymbol(o, r);
}

pub const Proc = struct {
    global: bool,
    /// The type is an LF_FUNC_ID: how object files say it. In a PDB it is an LF_PROCEDURE.
    id: bool = false,
    code_size: u32,
    /// Offsets of the end of the prologue and the start of the epilogue.
    debug_start: u32 = 0,
    debug_end: u32,
    type: u32,
    offset: u32 = 0,
    segment: u16 = 0,
    flags: u8 = 0,
    name: []const u8,

    /// Where `offset` and `segment` are in the record, for relocations.
    pub const offset_at = 32;
    pub const segment_at = 36;
    /// Where `type` is.
    pub const type_at = 28;

    pub const has_frame_pointer = 0x01;
    pub const no_return = 0x08;
    pub const optimized = 0x80;
};
/// The start of a function; its variables, blocks and `end` follow. `linkScopes` fills in the
/// parent and end fields.
pub fn proc(o: *Out, p: Proc) Error!void {
    const r = try begin(o, if (p.global)
        (if (p.id) S.gproc32_id else S.gproc32)
    else
        (if (p.id) S.lproc32_id else S.lproc32));
    try o.zeros(12); // parent, end, next
    try o.u32_(p.code_size);
    try o.u32_(p.debug_start);
    try o.u32_(p.debug_end);
    try o.u32_(p.type);
    try o.u32_(p.offset);
    try o.u16_(p.segment);
    try o.u8_(p.flags);
    try o.str(cut(p.name));
    try endSymbol(o, r);
}
pub fn end(o: *Out, kind: u16) Error!void {
    const r = try begin(o, kind);
    try endSymbol(o, r);
}

/// Which register the variables of a function are relative to.
pub const FrameBase = enum(u2) { none = 0, stack = 1, frame = 2, other = 3 };
pub const FrameProc = struct {
    size: u32,
    saved_registers: u32 = 0,
    locals: FrameBase = .none,
    params: FrameBase = .none,
    flags: u32 = 0,
};
pub fn frameproc(o: *Out, f: FrameProc) Error!void {
    const r = try begin(o, S.frameproc);
    try o.u32_(f.size);
    try o.u32_(0);
    try o.u32_(0);
    try o.u32_(f.saved_registers);
    try o.u32_(0);
    try o.u16_(0);
    try o.u32_(f.flags | (@as(u32, @backingInt(f.locals)) << 14) | (@as(u32, @backingInt(f.params)) << 16));
    try endSymbol(o, r);
}

pub fn block32(o: *Out, size: u32, offset: u32, segment: u16, name: []const u8) Error!void {
    const r = try begin(o, S.block32);
    try o.zeros(8);
    try o.u32_(size);
    try o.u32_(offset);
    try o.u16_(segment);
    try o.str(cut(name));
    try endSymbol(o, r);
}
pub const block_offset_at = 16;
pub const block_segment_at = 20;

pub fn label32(o: *Out, offset: u32, segment: u16, name: []const u8) Error!void {
    const r = try begin(o, S.label32);
    try o.u32_(offset);
    try o.u16_(segment);
    try o.u8_(0);
    try o.str(cut(name));
    try endSymbol(o, r);
}

pub fn regrel32(o: *Out, offset: i32, ty: u32, reg: u16, name: []const u8) Error!void {
    const r = try begin(o, S.regrel32);
    try o.int(i32, offset);
    try o.u32_(ty);
    try o.u16_(reg);
    try o.str(cut(name));
    try endSymbol(o, r);
}

/// S_GDATA32, S_LDATA32, S_GTHREAD32 or S_LTHREAD32.
pub fn data32(o: *Out, kind: u16, ty: u32, offset: u32, segment: u16, name: []const u8) Error!void {
    const r = try begin(o, kind);
    try o.u32_(ty);
    try o.u32_(offset);
    try o.u16_(segment);
    try o.str(cut(name));
    try endSymbol(o, r);
}
pub const data_offset_at = 8;
pub const data_segment_at = 12;

pub fn constant(o: *Out, ty: u32, value: Number, name: []const u8) Error!void {
    const r = try begin(o, S.constant);
    try o.u32_(ty);
    try number(o, value);
    try o.str(cut(name));
    try endSymbol(o, r);
}
pub fn udt(o: *Out, ty: u32, name: []const u8) Error!void {
    const r = try begin(o, S.udt);
    try o.u32_(ty);
    try o.str(cut(name));
    try endSymbol(o, r);
}
pub fn buildinfo(o: *Out, id: u32) Error!void {
    const r = try begin(o, S.buildinfo);
    try o.u32_(id);
    try endSymbol(o, r);
}

pub fn pub32(o: *Out, function: bool, offset: u32, segment: u16, name: []const u8) Error!void {
    const r = try begin(o, S.pub32);
    try o.u32_(if (function) 3 else 0); // code, function
    try o.u32_(offset);
    try o.u16_(segment);
    try o.str(cut(name));
    try endSymbol(o, r);
}
/// S_PROCREF or S_LPROCREF: `offset` of the function's record in the stream of module `module`,
/// counted from 0 here and from 1 in the record.
pub fn procref(o: *Out, global: bool, offset: u32, module: u16, name: []const u8) Error!void {
    const r = try begin(o, if (global) S.procref else S.lprocref);
    try o.u32_(0);
    try o.u32_(offset);
    try o.u16_(module + 1);
    try o.str(cut(name));
    try endSymbol(o, r);
}

pub const Local = struct {
    pub const param = 0x0001;
    pub const optimized_out = 0x0100;
};
/// A variable; the records with its places (`defrange*`) follow.
pub fn local(o: *Out, ty: u32, flags: u16, name: []const u8) Error!void {
    const r = try begin(o, S.local);
    try o.u32_(ty);
    try o.u16_(flags);
    try o.str(cut(name));
    try endSymbol(o, r);
}
/// Code in which a variable is at a place, except for the gaps.
pub const Range = struct {
    offset: u32,
    segment: u16,
    len: u16,
    gaps: []const Gap = &.{},
    pub const Gap = struct { start: u16, len: u16 };

    fn write(x: Range, o: *Out) Error!void {
        try o.u32_(x.offset);
        try o.u16_(x.segment);
        try o.u16_(x.len);
        for (x.gaps) |g| {
            try o.u16_(g.start);
            try o.u16_(g.len);
        }
    }
};
pub fn defrangeRegister(o: *Out, reg: u16, range: Range) Error!void {
    const r = try begin(o, S.defrange_register);
    try o.u16_(reg);
    try o.u16_(0);
    try range.write(o);
    try endSymbol(o, r);
}
/// The part of the variable at `offset_in_variable` (below 4096) is in the register.
pub fn defrangeSubfieldRegister(o: *Out, reg: u16, offset_in_variable: u12, range: Range) Error!void {
    const r = try begin(o, S.defrange_subfield_register);
    try o.u16_(reg);
    try o.u16_(0);
    try o.u32_(offset_in_variable);
    try range.write(o);
    try endSymbol(o, r);
}
pub fn defrangeRegisterRel(o: *Out, reg: u16, offset: i32, range: Range) Error!void {
    const r = try begin(o, S.defrange_register_rel);
    try o.u16_(reg);
    try o.u16_(0);
    try o.int(i32, offset);
    try range.write(o);
    try endSymbol(o, r);
}
/// The part of the variable at `offset_in_variable` is in memory there.
pub fn defrangeRegisterRelPart(o: *Out, reg: u16, offset_in_variable: u12, offset: i32, range: Range) Error!void {
    const r = try begin(o, S.defrange_register_rel);
    try o.u16_(reg);
    try o.u16_((@as(u16, offset_in_variable) << 4) | 1);
    try o.int(i32, offset);
    try range.write(o);
    try endSymbol(o, r);
}
pub fn defrangeFramePointerRel(o: *Out, offset: i32, range: Range) Error!void {
    const r = try begin(o, S.defrange_framepointer_rel);
    try o.int(i32, offset);
    try range.write(o);
    try endSymbol(o, r);
}
pub fn defrangeFramePointerRelFullScope(o: *Out, offset: i32) Error!void {
    const r = try begin(o, S.defrange_framepointer_rel_full_scope);
    try o.int(i32, offset);
    try endSymbol(o, r);
}

/// Where the inlinee's id is in the record.
pub const inlinee_at = 12;
pub fn inlinesite(o: *Out, inlinee: u32, annotations: []const u8) Error!void {
    const r = try begin(o, S.inlinesite);
    try o.zeros(8);
    try o.u32_(inlinee);
    try o.bytes(annotations);
    try endSymbol(o, r);
}

/// Fills in the parent and end fields of the scopes in `symbols`, which starts `base` bytes into
/// the stream. `stack` limits how deep they may go.
pub fn linkScopes(symbols: []u8, base: u32, stack: []u32) error{ Invalid, NoSpace }!void {
    var depth: usize = 0;
    var at: usize = 0;
    while (at < symbols.len) {
        if (symbols.len - at < 4) return error.Invalid;
        const len = @as(usize, get(u16, symbols, at)) + 2;
        if (len < 4 or len > symbols.len - at) return error.Invalid;
        const kind = get(u16, symbols, at + 2);
        if (S.opens(kind)) {
            if (len < 12) return error.Invalid;
            if (depth == stack.len) return error.NoSpace;
            put(u32, symbols, at + 4, if (depth == 0) 0 else stack[depth - 1] + base);
            stack[depth] = @intCast(at);
            depth += 1;
        } else if (S.closes(kind)) {
            if (depth == 0) return error.Invalid;
            depth -= 1;
            put(u32, symbols, stack[depth] + 8, @as(u32, @intCast(at)) + base);
        }
        at += len;
    }
    if (depth != 0) return error.Invalid;
}

// ── Binary annotations: the lines of an inlined function ──

/// The lines of one inlined call, as steps from the start of the function around it and from the
/// first line of the inlined function.
pub const Annotations = struct {
    o: Out,
    code: u32 = 0,
    line: i32 = 0,
    file: ?u32 = null,
    open: bool = false,
    full: bool = false,

    /// A row and the end of the last one need at most this.
    const row_room = 32;

    pub fn init(buf: []u8) Annotations {
        // The rest of the record has to fit too.
        return .{ .o = .init(buf[0..@min(buf.len, max_record - 64)]) };
    }
    fn packed_(a: *Annotations, x: u32) Error!void {
        if (x < 0x80) return a.o.u8_(@intCast(x));
        if (x < 0x4000) {
            try a.o.u8_(@intCast(0x80 | (x >> 8)));
            return a.o.u8_(@truncate(x));
        }
        if (x >= 0x2000_0000) return error.TooLong;
        try a.o.int(u32, @byteSwap(x | 0xc000_0000));
    }
    fn signed(x: i32) u32 {
        const m: u32 = @abs(x);
        return (m << 1) | @intFromBool(x < 0);
    }
    /// From `code` on (offset in the function), the line is `line` lines after the start of the
    /// inlined function, in the file whose checksum entry is at `file`. Rows go by ascending code.
    /// Annotations that would outgrow the record are left out from the end.
    pub fn row(a: *Annotations, code: u32, line: i32, file: u32) Error!void {
        if (a.full) return;
        if (a.o.buf.len - a.o.n < row_room) {
            try a.close(code);
            a.full = true;
            return;
        }
        if (a.file != file) {
            try a.packed_(5); // change file
            try a.packed_(file);
            a.file = file;
        }
        const step = code - a.code;
        const steps = signed(line - a.line);
        if (step < 16 and steps < 8) {
            try a.packed_(11); // both
            try a.packed_((steps << 4) | step);
        } else {
            if (line != a.line) {
                try a.packed_(6); // line
                try a.packed_(steps);
            }
            try a.packed_(3); // code
            try a.packed_(step);
        }
        a.code = code;
        a.line = line;
        a.open = true;
    }
    /// The code from here on is not part of the inlined function.
    pub fn close(a: *Annotations, code: u32) Error!void {
        if (!a.open) return;
        a.open = false;
        try a.packed_(4); // length
        try a.packed_(code - a.code);
        a.code = code;
    }
};

// ── Lines and files (C13) ──

pub const Sub = struct {
    pub const symbols: u32 = 0xf1;
    pub const lines: u32 = 0xf2;
    pub const strings: u32 = 0xf3;
    pub const checksums: u32 = 0xf4;
    pub const frame_data: u32 = 0xf5;
    pub const inlinee_lines: u32 = 0xf6;
    pub const ignore: u32 = 0x8000_0000;
};
pub fn beginSub(o: *Out, kind: u32) Error!usize {
    const at = o.n;
    try o.u32_(kind);
    try o.u32_(0);
    return at;
}
/// The length counts the padding: some readers go to the next subsection by it alone.
pub fn endSub(o: *Out, at: usize) Error!void {
    try o.zeros((4 - ((o.n - at) % 4)) % 4);
    o.patch(u32, at + 4, @intCast(o.n - at - 8));
}

/// Bytes of a file's entry without a checksum. The offset of the entry in its subsection is what
/// lines name a file by.
pub const checksum_entry = 8;
pub const ChecksumKind = enum(u8) { none = 0, md5 = 1, sha1 = 2, sha256 = 3 };
/// `name`: offset of the path in the string table.
pub fn fileChecksum(o: *Out, name: u32, kind: ChecksumKind, sum: []const u8) Error!void {
    const at = o.n;
    try o.u32_(name);
    try o.u8_(@intCast(sum.len));
    try o.u8_(@backingInt(kind));
    try o.bytes(sum);
    try o.zeros((4 - ((o.n - at) % 4)) % 4);
}

pub const LineRow = struct {
    /// From the start of the function.
    code: u32,
    /// From 1.
    line: u32,
    /// From 1; 0: not known.
    column: u16 = 0,
    statement: bool = true,
};
/// The lines of a function whose code is all from one file.
pub fn lines(o: *Out, offset: u32, segment: u16, code_size: u32, file: u32, rows: []const LineRow) Error!void {
    var columns = false;
    for (rows) |x| columns = columns or x.column != 0;
    const s = try beginSub(o, Sub.lines);
    try o.u32_(offset);
    try o.u16_(segment);
    try o.u16_(@intFromBool(columns));
    try o.u32_(code_size);
    try o.u32_(file);
    try o.u32_(@intCast(rows.len));
    try o.u32_(@intCast(12 + rows.len * @as(usize, if (columns) 12 else 8)));
    for (rows) |x| {
        try o.u32_(x.code);
        try o.u32_(@min(x.line, 0xff_ffff) | (@as(u32, @intFromBool(x.statement)) << 31));
    }
    if (columns) for (rows) |x| {
        try o.u16_(x.column);
        try o.u16_(0);
    };
    try endSub(o, s);
}
/// In the bytes that `lines` writes, for relocations.
pub const lines_offset_at = 8;
pub const lines_segment_at = 12;
pub fn linesSize(rows: usize) usize {
    return 8 + 12 + 12 + rows * 12;
}

pub const Inlinee = struct { id: u32, file: u32, line: u32 };
pub fn inlineeLines(o: *Out, all: []const Inlinee) Error!void {
    const s = try beginSub(o, Sub.inlinee_lines);
    try o.u32_(0); // without extra files
    for (all) |x| {
        try o.u32_(x.id);
        try o.u32_(x.file);
        try o.u32_(x.line);
    }
    try endSub(o, s);
}

// ── Types ──

pub const LF = struct {
    pub const vtshape: u16 = 0x000a;
    pub const label: u16 = 0x000e;
    pub const endprecomp: u16 = 0x0014;
    pub const modifier: u16 = 0x1001;
    pub const pointer: u16 = 0x1002;
    pub const procedure: u16 = 0x1008;
    pub const mfunction: u16 = 0x1009;
    pub const arglist: u16 = 0x1201;
    pub const fieldlist: u16 = 0x1203;
    pub const bitfield: u16 = 0x1205;
    pub const methodlist: u16 = 0x1206;
    pub const bclass: u16 = 0x1400;
    pub const vbclass: u16 = 0x1401;
    pub const ivbclass: u16 = 0x1402;
    pub const index: u16 = 0x1404;
    pub const vfunctab: u16 = 0x1409;
    pub const enumerate: u16 = 0x1502;
    pub const array: u16 = 0x1503;
    pub const class: u16 = 0x1504;
    pub const structure: u16 = 0x1505;
    pub const @"union": u16 = 0x1506;
    pub const @"enum": u16 = 0x1507;
    pub const precomp: u16 = 0x1509;
    pub const member: u16 = 0x150d;
    pub const stmember: u16 = 0x150e;
    pub const method: u16 = 0x150f;
    pub const nesttype: u16 = 0x1510;
    pub const onemethod: u16 = 0x1511;
    pub const typeserver2: u16 = 0x1515;
    pub const interface: u16 = 0x1519;
    pub const binterface: u16 = 0x151a;
    pub const vftable: u16 = 0x151d;
    pub const func_id: u16 = 0x1601;
    pub const mfunc_id: u16 = 0x1602;
    pub const buildinfo: u16 = 0x1603;
    pub const substr_list: u16 = 0x1604;
    pub const string_id: u16 = 0x1605;
    pub const udt_src_line: u16 = 0x1606;
    pub const udt_mod_src_line: u16 = 0x1607;

    /// Whether the record belongs to the IPI stream, not to the TPI stream.
    pub fn isId(kind: u16) bool {
        return kind >= func_id and kind <= udt_mod_src_line;
    }
};

/// The first index that names a record; those below are types every debugger knows.
pub const first_index = 0x1000;

/// Type indices without a record.
pub const Basic = struct {
    pub const none: u32 = 0x0000;
    pub const void_: u32 = 0x0003;
    pub const hresult: u32 = 0x0008;
    pub const bool8: u32 = 0x0030;
    pub const char: u32 = 0x0010;
    pub const uchar: u32 = 0x0020;
    pub const wchar: u32 = 0x0071;
    /// `char` where it is a type of its own.
    pub const real_char: u32 = 0x0070;
    pub const char8: u32 = 0x007c;
    pub const char16: u32 = 0x007a;
    pub const char32: u32 = 0x007b;
    /// `long` with 4 bytes.
    pub const long: u32 = 0x0012;
    pub const ulong: u32 = 0x0022;
    pub const nullptr: u32 = 0x0103;
    pub const complex32: u32 = 0x0050;
    pub const complex64: u32 = 0x0051;
    pub const complex80: u32 = 0x0052;
    pub const complex128: u32 = 0x0053;
    pub const @"i16": u32 = 0x0072;
    pub const @"u16": u32 = 0x0073;
    pub const @"i32": u32 = 0x0074;
    pub const @"u32": u32 = 0x0075;
    pub const @"i64": u32 = 0x0076;
    pub const @"u64": u32 = 0x0077;
    pub const @"i128": u32 = 0x0078;
    pub const @"u128": u32 = 0x0079;
    pub const @"f16": u32 = 0x0046;
    pub const @"f32": u32 = 0x0040;
    pub const @"f64": u32 = 0x0041;
    pub const @"f80": u32 = 0x0042;
    pub const @"f128": u32 = 0x0043;

    /// An integer of 1, 2, 4, 8 or 16 bytes.
    pub fn integer(bytes: u64, sign: bool) ?u32 {
        return switch (bytes) {
            1 => if (sign) char else uchar,
            2 => if (sign) @"i16" else @"u16",
            4 => if (sign) @"i32" else @"u32",
            8 => if (sign) @"i64" else @"u64",
            16 => if (sign) @"i128" else @"u128",
            else => null,
        };
    }
};

/// Type records end with bytes that say how many they are.
pub fn padType(o: *Out, from: usize) Error!void {
    var left = (4 - ((o.n - from) % 4)) % 4;
    while (left > 0) : (left -= 1) try o.u8_(0xf0 | @as(u8, @intCast(left)));
}
pub fn endType(o: *Out, at: usize) Error!void {
    try padType(o, at);
    try finish(o, at);
}

/// A number of any size, as fields of records hold it.
pub const Number = union(enum) { u: u64, i: i64 };
pub fn number(o: *Out, x: Number) Error!void {
    switch (x) {
        .u => |v| {
            if (v < 0x8000) return o.u16_(@intCast(v));
            if (v <= 0xffff) {
                try o.u16_(0x8002);
                return o.u16_(@intCast(v));
            }
            if (v <= 0xffff_ffff) {
                try o.u16_(0x8004);
                return o.u32_(@intCast(v));
            }
            try o.u16_(0x800a);
            try o.int(u64, v);
        },
        .i => |v| {
            if (v >= 0) return number(o, .{ .u = @intCast(v) });
            if (v >= -0x80) {
                try o.u16_(0x8000);
                return o.int(i8, @intCast(v));
            }
            if (v >= -0x8000) {
                try o.u16_(0x8001);
                return o.int(i16, @intCast(v));
            }
            if (v >= -0x8000_0000) {
                try o.u16_(0x8003);
                return o.int(i32, @intCast(v));
            }
            try o.u16_(0x8009);
            try o.int(i64, v);
        },
    }
}
/// The bytes of the number at the start of `bytes`.
pub fn numberSize(bytes: []const u8) error{Invalid}!usize {
    if (bytes.len < 2) return error.Invalid;
    const leaf = get(u16, bytes, 0);
    const len: usize = if (leaf < 0x8000) 2 else switch (leaf) {
        0x8000 => 3,
        0x8001, 0x8002, 0x801b => 4, // i16, u16, f16
        0x8003, 0x8004, 0x8005 => 6, // i32, u32, f32
        0x8006, 0x8009, 0x800a, 0x8015 => 10, // f64, i64, u64
        0x8007 => 12, // f80
        0x8008, 0x8017, 0x8018 => 18, // f128, i128, u128
        0x800b => 8, // f48
        else => return error.Invalid,
    };
    if (len > bytes.len) return error.Invalid;
    return len;
}
pub fn readNumber(bytes: []const u8) error{Invalid}!Number {
    _ = try numberSize(bytes);
    const leaf = get(u16, bytes, 0);
    return if (leaf < 0x8000) .{ .u = leaf } else switch (leaf) {
        0x8000 => .{ .i = get(i8, bytes, 2) },
        0x8001 => .{ .i = get(i16, bytes, 2) },
        0x8002 => .{ .u = get(u16, bytes, 2) },
        0x8003 => .{ .i = get(i32, bytes, 2) },
        0x8004 => .{ .u = get(u32, bytes, 2) },
        0x8009 => .{ .i = get(i64, bytes, 2) },
        0x800a => .{ .u = get(u64, bytes, 2) },
        else => error.Invalid,
    };
}

pub fn modifier(o: *Out, ty: u32, is_const: bool, is_volatile: bool) Error!void {
    const r = try begin(o, LF.modifier);
    try o.u32_(ty);
    try o.u16_(@as(u16, @intFromBool(is_const)) | (@as(u16, @intFromBool(is_volatile)) << 1));
    try endType(o, r);
}
/// A pointer of `size` bytes: 4 or 8.
pub fn pointer(o: *Out, to: u32, size: u8) Error!void {
    try pointerTo(o, to, size, 0);
}
/// The same for what a debugger should show as the thing it points to: a C++ reference. An
/// argument that is passed by its address looks like this.
pub fn reference(o: *Out, to: u32, size: u8) Error!void {
    try pointerTo(o, to, size, 1);
}
fn pointerTo(o: *Out, to: u32, size: u8, mode: u32) Error!void {
    try anyPointer(o, to, .{ .size = size, .mode = @fromBackingInt(@as(u3, @intCast(mode))) });
}
pub const Pointer = struct {
    /// 4 or 8; of a pointer to a member what it takes.
    size: u8,
    mode: Mode = .pointer,
    is_const: bool = false,
    is_volatile: bool = false,
    /// Of a pointer to a member: whether pointers have 8 bytes, the class, and how it is made
    /// (CV_pmtype_e).
    wide: bool = false,
    class: u32 = 0,
    representation: u16 = 0,

    pub const Mode = enum(u3) { pointer = 0, reference = 1, member = 2, member_function = 3, rvalue_reference = 4 };
};
pub fn anyPointer(o: *Out, to: u32, x: Pointer) Error!void {
    const of_member = x.mode == .member or x.mode == .member_function;
    const wide = if (of_member) x.wide else x.size == 8;
    const r = try begin(o, LF.pointer);
    try o.u32_(to);
    try o.u32_(@as(u32, if (wide) 0x0c else 0x0a) | (@as(u32, @backingInt(x.mode)) << 5) |
        (@as(u32, @intFromBool(x.is_volatile)) << 9) | (@as(u32, @intFromBool(x.is_const)) << 10) | (@as(u32, x.size) << 13));
    if (of_member) {
        try o.u32_(x.class);
        try o.u16_(x.representation);
    }
    try endType(o, r);
}
pub fn array(o: *Out, element: u32, index_type: u32, bytes: u64, name: []const u8) Error!void {
    const r = try begin(o, LF.array);
    try o.u32_(element);
    try o.u32_(index_type);
    try number(o, .{ .u = bytes });
    try o.str(cut(name));
    try endType(o, r);
}
pub fn bitfield(o: *Out, ty: u32, bits: u8, position: u8) Error!void {
    const r = try begin(o, LF.bitfield);
    try o.u32_(ty);
    try o.u8_(bits);
    try o.u8_(position);
    try endType(o, r);
}
/// LF_ARGLIST (types) or LF_SUBSTR_LIST (ids).
pub fn list(o: *Out, kind: u16, all: []const u32) Error!void {
    const r = try begin(o, kind);
    try o.u32_(@intCast(all.len));
    for (all) |x| try o.u32_(x);
    try endType(o, r);
}
pub fn procedure(o: *Out, returns: u32, params: u16, arglist: u32) Error!void {
    const r = try begin(o, LF.procedure);
    try o.u32_(returns);
    try o.u8_(0); // the C calling convention
    try o.u8_(0);
    try o.u16_(params);
    try o.u32_(arglist);
    try endType(o, r);
}

/// How a function is called.
pub const Convention = enum(u8) { c = 0x00, fast = 0x04, standard = 0x07, this = 0x0b, vector = 0x18 };
/// The same with another convention than that of C.
pub fn procedureOf(o: *Out, returns: u32, convention: Convention, params: u16, arglist: u32) Error!void {
    const r = try begin(o, LF.procedure);
    try o.u32_(returns);
    try o.u8_(@backingInt(convention));
    try o.u8_(0);
    try o.u16_(params);
    try o.u32_(arglist);
    try endType(o, r);
}
pub const Method = struct {
    returns: u32,
    class: u32,
    /// The type of `this`; none: a static one.
    this: u32 = Basic.none,
    convention: Convention = .c,
    is_constructor: bool = false,
    params: u16,
    arglist: u32,
};
pub fn memberFunction(o: *Out, x: Method) Error!void {
    const r = try begin(o, LF.mfunction);
    try o.u32_(x.returns);
    try o.u32_(x.class);
    try o.u32_(x.this);
    try o.u8_(@backingInt(x.convention));
    try o.u8_(if (x.is_constructor) 2 else 0);
    try o.u16_(x.params);
    try o.u32_(x.arglist);
    try o.u32_(0); // what `this` is moved by
    try endType(o, r);
}
/// The functions of a class with one name. `Fields.methods` refers to the list.
pub const Overload = struct { attributes: u16, type: u32, table_offset: u32 = 0 };
pub fn methodList(o: *Out, all: []const Overload) Error!void {
    const r = try begin(o, LF.methodlist);
    for (all) |x| {
        try o.u16_(x.attributes);
        try o.u16_(0);
        try o.u32_(x.type);
        if (introduces(x.attributes)) try o.u32_(x.table_offset);
    }
    try endType(o, r);
}
/// A table of `n` near pointers to virtual functions.
pub fn tableShape(o: *Out, n: u16) Error!void {
    const r = try begin(o, LF.vtshape);
    try o.u16_(n);
    for (0..(@as(usize, n) + 1) / 2) |_| try o.u8_(0x55);
    try endType(o, r);
}

pub const Property = struct {
    pub const constructor: u16 = 0x0002;
    pub const nested: u16 = 0x0008;
    pub const contains_nested: u16 = 0x0010;
    pub const forward: u16 = 0x0080;
    pub const scoped: u16 = 0x0100;
    pub const unique_name: u16 = 0x0200;
};
/// A class, struct, union or enum with everything. `unique`: what tells types with the same name
/// apart; empty: the name does.
pub const Udt = struct {
    kind: u16,
    members: u16 = 0,
    property: u16 = 0,
    fields: u32 = 0,
    /// Of an enum.
    underlying: u32 = 0,
    shape: u32 = 0,
    size: u64 = 0,
    name: []const u8,
    unique: []const u8 = "",
};
pub fn aggregate(o: *Out, x: Udt) Error!void {
    const r = try begin(o, x.kind);
    try o.u16_(x.members);
    try o.u16_(x.property | if (x.unique.len != 0) Property.unique_name else 0);
    if (x.kind == LF.@"enum") {
        try o.u32_(x.underlying);
        try o.u32_(x.fields);
    } else {
        try o.u32_(x.fields);
        if (x.kind != LF.@"union") {
            try o.u32_(0); // the class it comes from, which nobody writes
            try o.u32_(x.shape);
        }
        try number(o, .{ .u = x.size });
    }
    // Both have to fit.
    const most = max_name / 2;
    try o.str(x.name[0..@min(x.name.len, @as(usize, if (x.unique.len != 0) most else max_name))]);
    if (x.unique.len != 0) try o.str(x.unique[0..@min(x.unique.len, most)]);
    try endType(o, r);
}
/// LF_STRUCTURE or LF_CLASS. A forward reference has the property, no fields and no size.
pub fn structure(o: *Out, kind: u16, members: u16, property: u16, fields: u32, size: u64, name: []const u8) Error!void {
    const r = try begin(o, kind);
    try o.u16_(members);
    try o.u16_(property);
    try o.u32_(fields);
    try o.zeros(8); // base classes, virtual functions
    try number(o, .{ .u = size });
    try o.str(cut(name));
    try endType(o, r);
}
pub fn unionType(o: *Out, members: u16, property: u16, fields: u32, size: u64, name: []const u8) Error!void {
    const r = try begin(o, LF.@"union");
    try o.u16_(members);
    try o.u16_(property);
    try o.u32_(fields);
    try number(o, .{ .u = size });
    try o.str(cut(name));
    try endType(o, r);
}
pub fn enumType(o: *Out, members: u16, property: u16, underlying: u32, fields: u32, name: []const u8) Error!void {
    const r = try begin(o, LF.@"enum");
    try o.u16_(members);
    try o.u16_(property);
    try o.u32_(underlying);
    try o.u32_(fields);
    try o.str(cut(name));
    try endType(o, r);
}

pub fn funcId(o: *Out, scope: u32, ty: u32, name: []const u8) Error!void {
    const r = try begin(o, LF.func_id);
    try o.u32_(scope);
    try o.u32_(ty);
    try o.str(cut(name));
    try endType(o, r);
}
pub fn memberFuncId(o: *Out, class: u32, ty: u32, name: []const u8) Error!void {
    const r = try begin(o, LF.mfunc_id);
    try o.u32_(class);
    try o.u32_(ty);
    try o.str(cut(name));
    try endType(o, r);
}
/// Where a type is in the source; `file`: the id of a string.
pub fn udtSourceLine(o: *Out, ty: u32, file: u32, line: u32) Error!void {
    const r = try begin(o, LF.udt_src_line);
    try o.u32_(ty);
    try o.u32_(file);
    try o.u32_(line);
    try endType(o, r);
}
pub fn stringId(o: *Out, substrings: u32, text: []const u8) Error!void {
    const r = try begin(o, LF.string_id);
    try o.u32_(substrings);
    try o.str(cut(text));
    try endType(o, r);
}
/// Ids of strings: directory, compiler, source file, type server, command line.
pub fn buildInfoId(o: *Out, strings: []const u32) Error!void {
    const r = try begin(o, LF.buildinfo);
    try o.u16_(@intCast(strings.len));
    for (strings) |x| try o.u32_(x);
    try endType(o, r);
}

const public_access: u16 = 3;
pub const Access = enum(u2) { none = 0, private = 1, protected = 2, public = 3 };
/// What a member function is.
pub const MethodKind = enum(u3) { plain = 0, virtual = 1, static = 2, friend = 3, introducing = 4, pure = 5, pure_introducing = 6 };
pub fn methodAttributes(access: Access, kind: MethodKind, artificial: bool) u16 {
    return @as(u16, @backingInt(access)) | (@as(u16, @backingInt(kind)) << 2) | (@as(u16, @intFromBool(artificial)) << 8);
}

/// The fields of a struct, union or enum: one or more records. A record that is full ends with a
/// link to the rest. The rest needs the lower index, so the last record goes out first: `next`.
pub const Fields = struct {
    o: Out,
    count: u32 = 0,

    /// Where a member that is written may still go: a link and the padding have to fit behind it.
    const room = max_record - 16;

    /// `buf`: for the members of the whole list.
    pub fn init(buf: []u8) Fields {
        return .{ .o = .init(buf) };
    }
    pub fn member(f: *Fields, ty: u32, offset: u64, name: []const u8) Error!void {
        const from = f.o.n;
        errdefer f.o.n = from;
        try f.o.u16_(LF.member);
        try f.o.u16_(public_access);
        try f.o.u32_(ty);
        try number(&f.o, .{ .u = offset });
        try f.o.str(cut(name));
        try padType(&f.o, from);
        f.count += 1;
    }
    /// A field with an access of its own.
    pub fn data(f: *Fields, access: Access, ty: u32, offset: u64, name: []const u8) Error!void {
        const from = try f.open(LF.member, @backingInt(access));
        errdefer f.o.n = from;
        try f.o.u32_(ty);
        try number(&f.o, .{ .u = offset });
        try f.o.str(cut(name));
        try f.close(from);
    }
    pub fn base(f: *Fields, access: Access, ty: u32, offset: u64) Error!void {
        const from = try f.open(LF.bclass, @backingInt(access));
        errdefer f.o.n = from;
        try f.o.u32_(ty);
        try number(&f.o, .{ .u = offset });
        try f.close(from);
    }
    /// `table`: the type of the pointer to the table with the offsets of virtual bases, which is
    /// `table_at` bytes into the object; `slot`: which of them. `indirect`: a base of a base.
    pub fn virtualBase(f: *Fields, access: Access, indirect: bool, ty: u32, table: u32, table_at: u64, slot: u64) Error!void {
        const from = try f.open(if (indirect) LF.ivbclass else LF.vbclass, @backingInt(access));
        errdefer f.o.n = from;
        try f.o.u32_(ty);
        try f.o.u32_(table);
        try number(&f.o, .{ .u = table_at });
        try number(&f.o, .{ .u = slot });
        try f.close(from);
    }
    pub fn staticData(f: *Fields, access: Access, ty: u32, name: []const u8) Error!void {
        const from = try f.open(LF.stmember, @backingInt(access));
        errdefer f.o.n = from;
        try f.o.u32_(ty);
        try f.o.str(cut(name));
        try f.close(from);
    }
    /// The only function of its name.
    pub fn method(f: *Fields, x: Overload, name: []const u8) Error!void {
        const from = try f.open(LF.onemethod, x.attributes);
        errdefer f.o.n = from;
        try f.o.u32_(x.type);
        if (introduces(x.attributes)) try f.o.u32_(x.table_offset);
        try f.o.str(cut(name));
        try f.close(from);
    }
    pub fn methods(f: *Fields, count: u16, all: u32, name: []const u8) Error!void {
        const from = try f.open(LF.method, count);
        errdefer f.o.n = from;
        try f.o.u32_(all);
        try f.o.str(cut(name));
        try f.close(from);
        f.count += count - 1;
    }
    pub fn nested(f: *Fields, ty: u32, name: []const u8) Error!void {
        const from = try f.open(LF.nesttype, 0);
        errdefer f.o.n = from;
        try f.o.u32_(ty);
        try f.o.str(cut(name));
        try f.close(from);
    }
    /// The pointer to the virtual functions. `ty`: a pointer to their shape.
    pub fn virtualTable(f: *Fields, ty: u32) Error!void {
        const from = try f.open(LF.vfunctab, 0);
        errdefer f.o.n = from;
        try f.o.u32_(ty);
        try f.close(from);
    }
    fn open(f: *Fields, kind: u16, attributes: u16) Error!usize {
        const from = f.o.n;
        errdefer f.o.n = from;
        try f.o.u16_(kind);
        try f.o.u16_(attributes);
        return from;
    }
    fn close(f: *Fields, from: usize) Error!void {
        try padType(&f.o, from);
        f.count += 1;
    }
    pub fn enumerate(f: *Fields, value: Number, name: []const u8) Error!void {
        const from = f.o.n;
        errdefer f.o.n = from;
        try f.o.u16_(LF.enumerate);
        try f.o.u16_(public_access);
        try number(&f.o, value);
        try f.o.str(cut(name));
        try padType(&f.o, from);
        f.count += 1;
    }
    /// The number of members as records hold it.
    pub fn members(f: *const Fields) u16 {
        return @intCast(@min(f.count, 0xffff));
    }

    pub const Split = struct {
        /// Members not written yet.
        end: usize,
        done: bool = false,
    };
    pub fn split(f: *const Fields) Split {
        return .{ .end = f.o.n };
    }
    /// Writes the next record of the list, starting with the last one. `following`: the index of the
    /// one written before. The last one written is the list. False: there was none left.
    pub fn next(f: *const Fields, s: *Split, o: *Out, following: ?u32) (Error || error{Invalid})!bool {
        if (s.done) return false;
        // Records are filled from the first member on, so go through all of them again.
        var start: usize = 0;
        while (true) {
            var at = start;
            while (at < s.end) {
                const len = try memberSize(f.o.buf[0..s.end], at);
                if (at + len - start > room) break;
                at += len;
            }
            if (at == start and at < s.end) return error.TooLong;
            if (at >= s.end) break;
            start = at;
        }
        const r = try begin(o, LF.fieldlist);
        try o.bytes(f.o.buf[start..s.end]);
        if (following) |x| {
            try o.u16_(LF.index);
            try o.u16_(0);
            try o.u32_(x);
        }
        try endType(o, r);
        s.end = start;
        s.done = start == 0;
        return true;
    }
};

/// Calls `found` with the position of every type index in the member at `at` of a field list, and
/// gives the size of the member with its padding.
fn walkMember(bytes: []const u8, at: usize, found: anytype) error{Invalid}!usize {
    const m = bytes[at..];
    if (m.len < 4) return error.Invalid;
    var n: usize = 4;
    switch (get(u16, m, 0)) {
        LF.bclass, LF.binterface => {
            try index(m, 4, at, found);
            n = 8 + try numberSize(try rest(m, 8));
        },
        LF.vbclass, LF.ivbclass => {
            try index(m, 4, at, found);
            try index(m, 8, at, found);
            n = 12 + try numberSize(try rest(m, 12));
            n += try numberSize(try rest(m, n));
        },
        LF.enumerate => {
            n += try numberSize(try rest(m, 4));
            n += try stringSize(m, n);
        },
        LF.member => {
            try index(m, 4, at, found);
            n = 8 + try numberSize(try rest(m, 8));
            n += try stringSize(m, n);
        },
        LF.stmember, LF.method, LF.nesttype => {
            try index(m, 4, at, found);
            n = 8 + try stringSize(m, 8);
        },
        LF.onemethod => {
            try index(m, 4, at, found);
            n = if (introduces(get(u16, m, 2))) 12 else 8;
            n += try stringSize(m, n);
        },
        LF.vfunctab, LF.index => {
            try index(m, 4, at, found);
            n = 8;
        },
        else => return error.Invalid,
    }
    // The padding says how long it is.
    while (n < m.len and m[n] > 0xf0) n += 1;
    return n;
}
fn index(m: []const u8, at: usize, from: usize, found: anytype) error{Invalid}!void {
    if (m.len < at + 4) return error.Invalid;
    found.at(from + at);
}
fn rest(m: []const u8, at: usize) error{Invalid}![]const u8 {
    if (at > m.len) return error.Invalid;
    return m[at..];
}
fn stringSize(m: []const u8, at: usize) error{Invalid}!usize {
    const s = try rest(m, at);
    return (std.mem.indexOfScalar(u8, s, 0) orelse return error.Invalid) + 1;
}
/// Whether a method's attributes say that it is a new virtual one, with a place in the table.
fn introduces(attributes: u16) bool {
    const property = (attributes >> 2) & 7;
    return property == 4 or property == 6;
}
const Nowhere = struct {
    fn at(_: Nowhere, _: usize) void {}
};
fn memberSize(bytes: []const u8, at: usize) error{Invalid}!usize {
    return walkMember(bytes, at, Nowhere{});
}

/// Calls `found.at(position)` for every type or id index inside a record (which starts with its
/// length). A record of an unknown kind is an error: its indices would be wrong.
pub fn typeIndices(record: []const u8, found: anytype) error{ Invalid, Unsupported }!void {
    if (record.len < 4) return error.Invalid;
    const fixed: []const u8 = switch (get(u16, record, 2)) {
        LF.modifier, LF.bitfield => &.{4},
        LF.pointer => {
            try index(record, 4, 0, found);
            if (record.len < 12) return error.Invalid;
            const mode = (get(u32, record, 8) >> 5) & 7;
            // To a member: the class follows.
            if (mode == 2 or mode == 3) try index(record, 12, 0, found);
            return;
        },
        LF.procedure => &.{ 4, 12 },
        LF.mfunction => &.{ 4, 8, 12, 20 },
        LF.arglist, LF.substr_list => return counted(record, 8, 4, found),
        LF.buildinfo => return counted(record, 6, 2, found),
        LF.array, LF.vftable, LF.func_id, LF.mfunc_id => &.{ 4, 8 },
        LF.class, LF.structure, LF.interface => &.{ 8, 12, 16 },
        LF.@"union" => &.{8},
        LF.@"enum" => &.{ 8, 12 },
        LF.string_id, LF.udt_mod_src_line => &.{4},
        LF.udt_src_line => &.{ 4, 8 },
        LF.vtshape, LF.label => &.{},
        LF.fieldlist => {
            var at: usize = 4;
            while (at < record.len) at += try walkMember(record, at, found);
            return;
        },
        LF.methodlist => {
            var at: usize = 4;
            while (at + 8 <= record.len) {
                try index(record, at + 4, 0, found);
                at += if (introduces(get(u16, record, at))) 12 else 8;
            }
            return;
        },
        else => return error.Unsupported,
    };
    for (fixed) |at| try index(record, at, 0, found);
}
fn counted(record: []const u8, first: usize, count_size: usize, found: anytype) error{Invalid}!void {
    if (record.len < 4 + count_size) return error.Invalid;
    const n: usize = if (count_size == 4) get(u32, record, 4) else get(u16, record, 4);
    if (n > (record.len - first) / 4) return error.Invalid;
    for (0..n) |i| try index(record, first + 4 * i, 0, found);
}

/// The same for the symbols of an object file; also false for a record that has no place in a PDB
/// or is not known.
pub fn symbolIndices(record: []const u8, found: anytype) error{Invalid}!bool {
    if (record.len < 4) return error.Invalid;
    const fixed: []const u8 = switch (get(u16, record, 2)) {
        S.gproc32, S.lproc32, S.gproc32_id, S.lproc32_id, S.lproc32_dpc, S.lproc32_dpc_id => &.{28},
        S.ldata32, S.gdata32, S.lthread32, S.gthread32, S.lmandata, S.gmandata => &.{4},
        S.local, S.register, S.constant, S.manconstant, S.udt, S.coboludt, S.buildinfo, S.filestatic => &.{4},
        S.regrel32, S.bprel32 => &.{8},
        S.callsiteinfo, S.heapallocsite, S.inlinesite, S.inlinesite2 => &.{12},
        S.callers, S.callees, S.inlinees => {
            try counted(record, 8, 4, found);
            return true;
        },
        S.end,
        S.frameproc,
        S.annotation,
        S.objname,
        S.thunk32,
        S.block32,
        S.label32,
        S.compile2,
        S.compile3,
        S.unamespace,
        S.trampoline,
        S.sepcode,
        S.section,
        S.coffgroup,
        S.@"export",
        S.framecookie,
        S.envblock,
        S.defrange_register,
        S.defrange_framepointer_rel,
        S.defrange_subfield_register,
        S.defrange_framepointer_rel_full_scope,
        S.defrange_register_rel,
        S.inlinesite_end,
        S.proc_id_end,
        S.armswitchtable,
        => &.{},
        else => return false,
    };
    for (fixed) |at| try index(record, at, 0, found);
    return true;
}
