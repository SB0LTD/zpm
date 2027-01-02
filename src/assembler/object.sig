//! Writes an `Output` as an object file: ELF, COFF, Mach-O or, in wasm_object.sig, WebAssembly.
//!
//! Everything goes into the buffer of the caller; tables that are only needed while writing are at
//! its end. `NoSpace`: call again with a larger one. `Unsupported`: the format cannot say this.

const std = @import("std");
const types = @import("types.sig");
const arm32 = @import("arm.sig");
const wasm_object = @import("wasm_object.sig");

const Error = types.Error;
const Output = types.Output;
const Section = types.Section;
const Symbol = types.Symbol;
const Reloc = types.Reloc;
const Target = types.Target;
const none = types.none;
const eql = std.mem.eql;

/// A buffer that is large enough for `out`.
pub fn sizeFor(out: *const Output) usize {
    var n: usize = 4096 + out.file.len;
    for (out.sections) |*s| n += (if (s.nobits and out.wasm.symbols.len > 0) @as(usize, @intCast(@min(s.size, 1 << 30))) else s.bytes.len) + s.alignment + 2 * s.name.len + s.group.len + 512;
    for (out.symbols) |*s| n += s.name.len * 2 + 128;
    return n + out.relocs.len * 32;
}

pub fn write(out: *const Output, target: Target, buffer: []u8) Error![]const u8 {
    for (out.relocs) |*r| {
        if (r.section >= out.sections.len) return error.Invalid;
        switch (r.target) {
            .none => {},
            .symbol => |i| if (i >= out.symbols.len) return error.Invalid,
            .section => |i| if (i >= out.sections.len) return error.Invalid,
        }
        if (r.minus) |i| if (i >= out.symbols.len) return error.Invalid;
    }
    for (out.symbols) |*s| if (s.place == .section and s.section >= out.sections.len) return error.Invalid;
    for (out.sections) |*s| {
        if (!s.nobits and s.bytes.len != s.size) return error.Invalid;
        if (@as(u64, s.first_reloc) + s.reloc_count > out.relocs.len) return error.Invalid;
        if (!std.math.isPowerOfTwo(@max(s.alignment, 1))) return error.Invalid;
        if (s.link) |i| if (i >= out.sections.len) return error.Invalid;
    }
    var w: Writer = .{ .buf = buffer, .top = buffer.len, .order = if (target.isBig()) .big else .little };
    if (target.arch.isWasm()) {
        if (target.format != .elf) return error.Unsupported;
        try wasm_object.write(out, target, &w);
    } else switch (target.format) {
        .elf => try elf(out, target, &w),
        .coff => try coff(out, target, &w),
        .macho => try macho(out, target, &w),
    }
    return buffer[0..w.pos];
}

pub const List = []align(1) u32;
pub const Writer = struct {
    buf: []u8,
    pos: usize = 0,
    /// From here on the tables for the time of writing.
    top: usize,
    order: std.lang.Endian,

    pub fn skip(w: *Writer, n: usize) Error!usize {
        if (n > w.top - w.pos) return error.NoSpace;
        const at = w.pos;
        w.pos += n;
        return at;
    }
    pub fn zeros(w: *Writer, n: usize) Error!usize {
        const at = try w.skip(n);
        @memset(w.buf[at..][0..n], 0);
        return at;
    }
    pub fn put(w: *Writer, b: []const u8) Error!void {
        const at = try w.skip(b.len);
        @memcpy(w.buf[at..][0..b.len], b);
    }
    fn int(w: *Writer, comptime T: type, v: T) Error!void {
        const at = try w.skip(@sizeOf(T));
        w.set(T, at, v);
    }
    fn set(w: *Writer, comptime T: type, at: usize, v: T) void {
        std.mem.writeInt(T, w.buf[at..][0..@sizeOf(T)], v, w.order);
    }
    fn get(w: *Writer, comptime T: type, at: usize) T {
        return std.mem.readInt(T, w.buf[at..][0..@sizeOf(T)], w.order);
    }
    fn alignTo(w: *Writer, n: usize) Error!void {
        _ = try w.zeros(std.mem.alignForward(usize, w.pos, @max(n, 1)) - w.pos);
    }
    /// A name with a zero after it.
    fn string(w: *Writer, s: []const u8) Error!void {
        try w.put(s);
        try w.put(&.{0});
    }
    /// Numbers that are needed only while writing.
    pub fn list(w: *Writer, n: usize, fill: u32) Error!List {
        const size = std.math.mul(usize, n, 4) catch return error.NoSpace;
        if (size > w.top - w.pos) return error.NoSpace;
        w.top -= size;
        const p: [*]align(1) u32 = @ptrCast(w.buf.ptr + w.top);
        const l = p[0..n];
        @memset(l, fill);
        return l;
    }
    /// Contents and relocated numbers; where they begin.
    fn contents(w: *Writer, s: *const Section) Error!usize {
        const at = w.pos;
        try w.put(s.bytes);
        return at;
    }
    pub fn small(w: *Writer, v: usize) Error!u32 {
        _ = w;
        return if (v < 0xffff_ffff) @intCast(v) else error.Unsupported;
    }
    /// Adds a number to the one that is there.
    fn addTo(w: *Writer, comptime T: type, at: usize, v: i64) Error!void {
        // As a number with a sign or without one.
        if (@bitSizeOf(T) < 64) {
            const half = @as(i64, 1) << (@bitSizeOf(T) - 1);
            if (v < -half or v >= 2 * half) return error.Unsupported;
        }
        w.set(T, at, w.get(T, at) +% @as(T, @truncate(@as(u64, @bitCast(v)))));
    }
};

fn log2(v: u32) u5 {
    return @intCast(@ctz(@max(v, 1)));
}
/// Marks what relocations name: symbols, and sections.
fn used(out: *const Output, w: *Writer, sections: *List) Error!List {
    const l = try w.list(out.symbols.len, 0);
    sections.* = try w.list(out.sections.len, 0);
    for (out.relocs) |*r| {
        switch (r.target) {
            .none => {},
            .symbol => |i| l[i] = 1,
            .section => |i| sections.*[i] = 1,
        }
        if (r.minus) |i| l[i] = 1;
    }
    for (out.symbols) |*s| if (s.fallback) |i| {
        if (i >= out.symbols.len) return error.Invalid;
        l[i] = 1;
    };
    return l;
}
fn offsetOk(s: *const Section, r: *const Reloc, bytes: usize) Error!usize {
    if (r.offset > s.bytes.len or bytes > s.bytes.len - @as(usize, @intCast(r.offset))) return error.Invalid;
    return @intCast(r.offset);
}

// -------------------------------------------------------------------- ELF

fn elf(out: *const Output, target: Target, w: *Writer) Error!void {
    const wide = target.arch.is64();
    const rela = switch (target.arch) {
        .x86, .arm, .thumb, .bpfel, .bpfeb => false,
        else => true,
    };
    const machine: u16 = switch (target.arch) {
        .x86_64 => 62,
        .x86 => 3,
        .aarch64 => 183,
        .arm, .thumb => 40,
        .riscv64, .riscv32 => 243,
        .s390x => 22,
        .mips, .mipsel, .mips64, .mips64el => 8,
        .loongarch64, .loongarch32 => 258,
        .powerpc64, .powerpc64le => 21,
        .powerpc, .powerpcle => 20,
        .sparc64 => 43,
        // The other number says that it needs a V9 processor.
        .sparc => if (out.flags & 0x100 != 0) 18 else 2,
        .avr => 83,
        .m68k => 4,
        .bpfel, .bpfeb => 247,
        .wasm32, .wasm64 => return error.Unsupported,
    };
    const word: usize = if (wide) 8 else 4;
    const n = out.sections.len;

    // Groups come first, so that their members are known when they are read.
    const group_of = try w.list(n, none);
    var groups: u32 = 0;
    for (out.sections, 0..) |*s, i| {
        if (s.group.len == 0) continue;
        var k = i;
        while (k > 0) {
            k -= 1;
            const t = &out.sections[k];
            if (t.group.len == s.group.len and eql(u8, t.group, s.group)) {
                group_of[i] = group_of[k];
                break;
            }
        }
        if (group_of[i] == none) {
            group_of[i] = groups;
            groups += 1;
        }
    }
    var with_relocs: usize = 0;
    for (out.sections) |*s| with_relocs += @intFromBool(s.reloc_count != 0);
    const first = 1 + groups;
    const total = first + n + with_relocs + 3;
    if (total >= 0xff00) return error.Unsupported;
    const symtab = total - 3;

    var by_reloc: List = undefined;
    const needed = try used(out, w, &by_reloc);
    const offsets = try w.list(n, 0);
    const reloc_offsets = try w.list(n, 0);

    const header = try w.zeros(if (wide) 64 else 52);
    for (out.sections, 0..) |*s, i| {
        try w.alignTo(if (s.nobits) 1 else s.alignment);
        offsets[i] = try w.small(w.pos);
        _ = try w.contents(s);
    }

    // The symbol table: the file, sections, local ones, signatures without a symbol, the rest.
    const map = try w.list(out.symbols.len, 0);
    const section_symbols = try w.list(n, 0);
    const signature = try w.list(groups, 0);
    try w.alignTo(word);
    const table = w.pos;
    const each: usize = if (wide) 24 else 16;
    var count: u32 = 0;
    var name: u32 = 1;
    _ = try w.zeros(each);
    count += 1;
    if (out.file.len > 0) {
        try elfSymbol(w, wide, name, 4, 0, 0xfff1, 0, 0);
        name += try w.small(out.file.len + 1);
        count += 1;
    }
    for (0..n) |i| if (by_reloc[i] != 0) {
        try elfSymbol(w, wide, 0, 3, 0, @intCast(first + i), 0, 0);
        section_symbols[i] = count;
        count += 1;
    };
    var locals: u32 = undefined;
    for (0..2) |round| {
        for (out.symbols, 0..) |*s, i| {
            const global = s.binding != .local or s.place == .undefined or s.place == .common;
            if (@intFromBool(global) != round or !kept(s, needed[i])) continue;
            map[i] = count;
            count += 1;
            const binding: u8 = switch (s.binding) {
                .local => if (global) 1 else 0,
                .global => 1,
                .weak => 2,
                .unique => 10,
            };
            const kind: u8 = switch (s.kind) {
                .none => 0,
                .object, .common => 1,
                .func => 2,
                .tls => 6,
                .ifunc => 10,
            };
            const other = @as(u8, switch (s.visibility) {
                .default => 0,
                .internal => 1,
                .hidden => 2,
                .protected => 3,
            }) | (s.other & 0xfc);
            const place: u16 = switch (s.place) {
                .undefined => 0,
                .absolute => 0xfff1,
                .common => 0xfff2,
                .section => @intCast(first + s.section),
            };
            const value = switch (s.place) {
                .undefined => 0,
                .common => @as(u64, @max(s.alignment, 1)),
                else => s.value | @intFromBool(s.thumb),
            };
            try elfSymbol(w, wide, name, (binding << 4) | kind, other, place, value, s.size);
            name += try w.small(s.name.len + 1);
        }
        if (round == 0) {
            // A group is known by the name of a symbol; make one if there is none.
            for (out.sections, 0..) |*s, i| {
                const g = group_of[i];
                if (g == none or signature[g] != 0) continue;
                signature[g] = none;
                for (out.symbols, 0..) |*y, k| if (kept(y, needed[k]) and eql(u8, y.name, s.group)) {
                    signature[g] = @intCast(k);
                    break;
                };
                if (signature[g] == none) {
                    try elfSymbol(w, wide, name, 0, 0, @intCast(1 + g), 0, 0);
                    name += try w.small(s.group.len + 1);
                    signature[g] = 0x8000_0000 | count;
                    count += 1;
                } else signature[g] |= 0x4000_0000;
            }
            locals = count;
        }
    }
    for (signature) |*g| g.* = if (g.* & 0x4000_0000 != 0) map[g.* & 0x3fff_ffff] else g.* & 0x3fff_ffff;
    const table_size = w.pos - table;

    // Their names, in the same order.
    const names = w.pos;
    try w.put(&.{0});
    if (out.file.len > 0) try w.string(out.file);
    for (0..2) |round| {
        for (out.symbols, 0..) |*s, i| {
            const global = s.binding != .local or s.place == .undefined or s.place == .common;
            if (@intFromBool(global) != round or !kept(s, needed[i])) continue;
            try w.string(s.name);
        }
        if (round == 0) {
            const seen = try w.list(groups, 0);
            for (out.sections, 0..) |*s, i| {
                const g = group_of[i];
                if (g == none or seen[g] != 0) continue;
                seen[g] = 1;
                for (out.symbols, 0..) |*y, k| {
                    if (kept(y, needed[k]) and eql(u8, y.name, s.group)) break;
                } else try w.string(s.group);
            }
        }
    }
    const names_size = w.pos - names;

    // Relocations.
    for (out.sections, 0..) |*s, i| {
        if (s.reloc_count == 0) continue;
        if (s.nobits) return error.Invalid;
        try w.alignTo(word);
        reloc_offsets[i] = try w.small(w.pos);
        for (out.relocsOf(@intCast(i))) |*r| {
            if (r.special != .none or r.minus != null) return error.Unsupported;
            const at = try offsetOk(s, r, 0);
            const symbol = switch (r.target) {
                .none => 0,
                .symbol => |k| map[k],
                .section => |k| section_symbols[k],
            };
            if (wide) {
                try w.int(u64, r.offset);
                if (target.arch == .mips64el) {
                    // The number of the symbol, one more, and three kinds, the first one last.
                    try w.int(u32, symbol);
                    try w.int(u32, @byteSwap(r.kind));
                } else try w.int(u64, (@as(u64, symbol) << 32) | r.kind);
                if (rela) try w.int(i64, r.addend) else {
                    // BPF. It stands in the instruction, or where the address will be.
                    const place = offsets[i] + at;
                    try @import("bpf.sig").putAddend(r.kind, w.buf[place..][0..@intCast(s.size - r.offset)], r.addend, target.isBig());
                }
            } else {
                if (symbol >= (1 << 24) or r.kind > 255) return error.Unsupported;
                try w.int(u32, try w.small(at));
                try w.int(u32, (symbol << 8) | r.kind);
                if (rela) {
                    try w.int(i32, std.math.cast(i32, r.addend) orelse return error.Unsupported);
                } else if (r.addend != 0) {
                    // It stands where the number will be.
                    const place = offsets[i] + at;
                    if (target.arch.isArm32()) {
                        try arm32.putAddend(r.kind, w.buf[place..][0..@intCast(s.size - r.offset)], r.addend, w.order);
                    } else if (target.arch != .x86) return error.Unsupported else switch (r.kind) {
                        20, 21 => {
                            _ = try offsetOk(s, r, 2);
                            try w.addTo(u16, place, r.addend);
                        },
                        22, 23 => {
                            _ = try offsetOk(s, r, 1);
                            try w.addTo(u8, place, r.addend);
                        },
                        40 => return error.Unsupported,
                        else => {
                            _ = try offsetOk(s, r, 4);
                            try w.addTo(u32, place, r.addend);
                        },
                    }
                }
            }
        }
    }
    // Members of the groups.
    const group_offsets = try w.list(groups, 0);
    const group_sizes = try w.list(groups, 0);
    try w.alignTo(4);
    for (0..groups) |g| {
        group_offsets[g] = try w.small(w.pos);
        const flags = w.pos;
        try w.int(u32, 0);
        var r: usize = 0;
        for (out.sections, 0..) |*s, i| {
            if (group_of[i] == g) {
                if (s.selection != 0) w.set(u32, flags, 1);
                try w.int(u32, @intCast(first + i));
                if (s.reloc_count != 0) try w.int(u32, @intCast(first + n + r));
            }
            r += @intFromBool(s.reloc_count != 0);
        }
        group_sizes[g] = try w.small(w.pos - group_offsets[g]);
    }
    // Names of the sections. The name of one with relocations is the end of `.rela.text`.
    const section_names = w.pos;
    try w.put("\x00.symtab\x00.strtab\x00.shstrtab\x00.group\x00");
    const at_symtab = 1;
    const at_strtab = 9;
    const at_shstrtab = 17;
    const at_group = 27;
    const name_offsets = try w.list(n, 0);
    const prefix: []const u8 = if (rela) ".rela" else ".rel";
    for (out.sections, 0..) |*s, i| {
        if (s.reloc_count != 0) try w.put(prefix);
        name_offsets[i] = try w.small(w.pos - section_names);
        try w.string(s.name);
    }
    const section_names_size = w.pos - section_names;

    // And the table of sections.
    try w.alignTo(word);
    const headers = w.pos;
    _ = try w.zeros(if (wide) 64 else 40);
    for (0..groups) |g| try elfSection(w, wide, .{ .name = at_group, .kind = 17, .offset = group_offsets[g], .size = group_sizes[g], .link = @intCast(symtab), .info = signature[g], .alignment = 4, .entsize = 4 });
    for (out.sections, 0..) |*s, i| try elfSection(w, wide, .{
        .name = name_offsets[i],
        .kind = if (s.kind != 0) s.kind else if (s.nobits) 8 else 1,
        .flags = s.flags | (if (s.group.len > 0) @as(u64, 0x200) else 0),
        .offset = offsets[i],
        .size = s.size,
        .link = if (s.link) |k| @intCast(first + k) else 0,
        .alignment = @max(s.alignment, 1),
        .entsize = s.entsize,
    });
    for (out.sections, 0..) |*s, i| {
        if (s.reloc_count == 0) continue;
        const size: u64 = if (wide) (if (rela) 24 else 16) else if (rela) 12 else 8;
        try elfSection(w, wide, .{
            .name = name_offsets[i] - @as(u32, @intCast(prefix.len)),
            .kind = if (rela) 4 else 9,
            .flags = 0x40 | (if (s.group.len > 0) @as(u64, 0x200) else 0),
            .offset = reloc_offsets[i],
            .size = size * s.reloc_count,
            .link = @intCast(symtab),
            .info = @intCast(first + i),
            .alignment = word,
            .entsize = size,
        });
    }
    try elfSection(w, wide, .{ .name = at_symtab, .kind = 2, .offset = table, .size = table_size, .link = @intCast(symtab + 1), .info = locals, .alignment = word, .entsize = each });
    try elfSection(w, wide, .{ .name = at_strtab, .kind = 3, .offset = names, .size = names_size, .alignment = 1 });
    try elfSection(w, wide, .{ .name = at_shstrtab, .kind = 3, .offset = section_names, .size = section_names_size, .alignment = 1 });

    // The header.
    @memcpy(w.buf[header..][0..7], &[7]u8{ 0x7f, 'E', 'L', 'F', if (wide) 2 else 1, if (target.isBig()) 2 else 1, 1 });
    w.set(u16, header + 16, 1);
    w.set(u16, header + 18, machine);
    w.set(u32, header + 20, 1);
    var at = header + 24 + word * 2;
    if (wide) w.set(u64, at, headers) else w.set(u32, at, try w.small(headers));
    at += word;
    const flags: u32 = switch (target.arch) {
        .arm, .thumb => 0x0500_0000,
        // The second version of the convention, the only one.
        .powerpc64, .powerpc64le => 2,
        else => 0,
    };
    w.set(u32, at, if (out.flags == 0) flags else out.flags);
    w.set(u16, at + 4, if (wide) 64 else 52);
    w.set(u16, at + 10, if (wide) 64 else 40);
    w.set(u16, at + 12, @intCast(total));
    w.set(u16, at + 14, @intCast(total - 1));
}
fn kept(s: *const Symbol, is_used: u32) bool {
    return is_used != 0 or !s.temporary;
}
fn elfSymbol(w: *Writer, wide: bool, name: u32, info: u8, other: u8, place: u16, value: u64, size: u64) Error!void {
    try w.int(u32, name);
    if (!wide) {
        try w.int(u32, @truncate(value));
        try w.int(u32, std.math.cast(u32, size) orelse return error.Unsupported);
    }
    try w.int(u8, info);
    try w.int(u8, other);
    try w.int(u16, place);
    if (wide) {
        try w.int(u64, value);
        try w.int(u64, size);
    }
}
const ElfSection = struct { name: u32, kind: u32, flags: u64 = 0, offset: u64, size: u64, link: u32 = 0, info: u32 = 0, alignment: u64, entsize: u64 = 0 };
fn elfSection(w: *Writer, wide: bool, s: ElfSection) Error!void {
    try w.int(u32, s.name);
    try w.int(u32, s.kind);
    if (wide) {
        try w.int(u64, s.flags);
        try w.int(u64, 0);
        try w.int(u64, s.offset);
        try w.int(u64, s.size);
        try w.int(u32, s.link);
        try w.int(u32, s.info);
        try w.int(u64, s.alignment);
        try w.int(u64, s.entsize);
        return;
    }
    const all = [_]u64{ s.flags, 0, s.offset, s.size, s.link, s.info, s.alignment, s.entsize };
    for (all) |v| try w.int(u32, std.math.cast(u32, v) orelse return error.Unsupported);
}

// -------------------------------------------------------------------- COFF

/// How a number is put into the bytes.
const Put = enum { none, b16, b32, b64, page, add, load, branch26, branch19, branch14, adr };
const CoffReloc = struct { kind: u16, put: Put, adjust: i64 = 0 };

fn coffReloc(arch: types.Arch, r: *const Reloc) Error!CoffReloc {
    switch (r.special) {
        .none => {},
        .secrel32 => return .{ .kind = if (arch == .aarch64) 8 else 11, .put = .b32 },
        .secidx => return .{ .kind = if (arch == .aarch64) 13 else 10, .put = .b16 },
        .imgrel32 => return .{ .kind = switch (arch) {
            .x86_64 => 3,
            .x86 => 7,
            else => 2,
        }, .put = .b32 },
        .secrel_lo12 => return .{ .kind = 9, .put = .add },
        .secrel_hi12 => return .{ .kind = 10, .put = .none },
        .secrel_ldst => return .{ .kind = 11, .put = .load },
        .symidx, .in_place, .tlv, .tlv_page, .tlv_pageoff => return error.Unsupported,
    }
    return switch (arch) {
        .x86_64 => switch (r.kind) {
            1 => .{ .kind = 1, .put = .b64 },
            10, 11 => .{ .kind = 2, .put = .b32 },
            // These count from the end of the four bytes.
            2, 4 => .{ .kind = 4, .put = .b32, .adjust = 4 },
            else => error.Unsupported,
        },
        .x86 => switch (r.kind) {
            1 => .{ .kind = 6, .put = .b32 },
            2, 4 => .{ .kind = 20, .put = .b32, .adjust = 4 },
            else => error.Unsupported,
        },
        .aarch64 => switch (r.kind) {
            257 => .{ .kind = 14, .put = .b64 },
            258 => .{ .kind = 1, .put = .b32 },
            261 => .{ .kind = 17, .put = .b32, .adjust = 4 },
            274 => .{ .kind = 5, .put = .adr },
            275, 276 => .{ .kind = 4, .put = .page },
            277 => .{ .kind = 6, .put = .add },
            278, 284, 285, 286, 299 => .{ .kind = 7, .put = .load },
            279 => .{ .kind = 16, .put = .branch14 },
            280 => .{ .kind = 15, .put = .branch19 },
            282, 283 => .{ .kind = 3, .put = .branch26 },
            else => error.Unsupported,
        },
        else => error.Unsupported,
    };
}
/// Adds the addend to what the bytes hold.
fn store(w: *Writer, s: *const Section, r: *const Reloc, base: usize, how: Put, addend: i64) Error!void {
    const size: usize = switch (how) {
        .none => 4,
        .b16 => 2,
        .b64 => 8,
        else => 4,
    };
    const at = base + try offsetOk(s, r, size);
    if (addend == 0) return;
    switch (how) {
        .none => return error.Unsupported,
        .b16 => return w.addTo(u16, at, addend),
        .b32 => return w.addTo(u32, at, addend),
        .b64 => return w.addTo(u64, at, addend),
        else => {},
    }
    var x = w.get(u32, at);
    const u: u64 = @bitCast(addend);
    const v: u32 = @truncate(u);
    switch (how) {
        .page, .adr => {
            if (addend < -(1 << 20) or addend >= (1 << 20)) return error.Unsupported;
            x |= ((v & 3) << 29) | (((v >> 2) & 0x7_ffff) << 5);
        },
        .add => {
            if (addend < 0 or addend > 0xfff) return error.Unsupported;
            x |= v << 10;
        },
        .load => {
            // The number counts elements. Only vectors have the 16 bytes.
            const log: u5 = if (x & 0x0480_0000 == 0x0480_0000 and x >> 30 == 0) 4 else @intCast(x >> 30);
            if (addend < 0 or v % (@as(u32, 1) << log) != 0 or (v >> log) > 0xfff) return error.Unsupported;
            x |= (v >> log) << 10;
        },
        .branch26, .branch19, .branch14 => {
            const bits: u5 = switch (how) {
                .branch26 => 26,
                .branch19 => 19,
                else => 14,
            };
            const lim = @as(i64, 1) << (bits + 1);
            if (addend & 3 != 0 or addend < -lim or addend >= lim) return error.Unsupported;
            const m = (v >> 2) & ((@as(u32, 1) << bits) - 1);
            x |= if (bits == 26) m else m << 5;
        },
        else => unreachable,
    }
    w.set(u32, at, x);
}

fn coff(out: *const Output, target: Target, w: *Writer) Error!void {
    const machine: u16 = switch (target.arch) {
        .x86_64 => 0x8664,
        .x86 => 0x14c,
        .aarch64 => 0xaa64,
        else => return error.Unsupported,
    };
    const n = out.sections.len;
    if (n > 0xfeff) return error.Unsupported;
    var by_reloc: List = undefined;
    const needed = try used(out, w, &by_reloc);
    const offsets = try w.list(n, 0);
    const reloc_offsets = try w.list(n, 0);
    const leader = try w.list(n, none);
    const map = try w.list(out.symbols.len, none);

    const header = try w.zeros(20 + 40 * n);
    for (out.sections, 0..) |*s, i| {
        try w.alignTo(4);
        offsets[i] = try w.small(w.pos);
        _ = try w.contents(s);
    }

    // Numbers of the symbols: the file, two entries for each section, the symbols that stand for
    // COMDAT sections, then the others. A weak symbol with contents needs a second name.
    var count: u32 = 0;
    const file_aux = if (out.file.len > 0) (out.file.len + 17) / 18 else 0;
    if (file_aux > 255) return error.Unsupported;
    if (file_aux > 0) count += 1 + @as(u32, @intCast(file_aux));
    const section_first = count;
    count += 2 * @as(u32, @intCast(n));
    for (out.sections, 0..) |*s, i| {
        if (s.selection == 0 or s.selection == 5) continue;
        for (out.symbols, 0..) |*y, k| {
            if (y.place == .section and y.section == i and eql(u8, y.name, s.group)) {
                leader[i] = @intCast(k);
                map[k] = count;
                count += coffEntries(y);
                break;
            }
        } else if (s.group.len > 0) return error.Unsupported;
    }
    for (out.symbols, 0..) |*y, k| if (map[k] == none and kept(y, needed[k])) {
        map[k] = count;
        count += coffEntries(y);
    };
    // The name that makes the second name of weak symbols different from those of other files.
    const unique: []const u8 = for (out.symbols) |*y| {
        if (y.binding == .global and y.place == .section) break y.name;
    } else "";

    for (out.sections, 0..) |*s, i| {
        if (s.reloc_count == 0) continue;
        if (s.nobits) return error.Invalid;
        var many: usize = 0;
        for (out.relocsOf(@intCast(i))) |*r| many += @intFromBool(r.special != .symidx);
        reloc_offsets[i] = try w.small(w.pos);
        if (many > 0xffff) {
            // The real count stands in the first one.
            try w.int(u32, @intCast(many + 1));
            try w.int(u32, 0);
            try w.int(u16, 0);
        }
        for (out.relocsOf(@intCast(i))) |*r| {
            if (r.minus != null) return error.Unsupported;
            const symbol = switch (r.target) {
                .none => return error.Unsupported,
                .symbol => |k| symbolIndex(&out.symbols[k], map[k]),
                .section => |k| section_first + 2 * k,
            };
            if (r.special == .symidx) {
                w.set(u32, offsets[i] + try offsetOk(s, r, 4), symbol);
                continue;
            }
            const c = try coffReloc(target.arch, r);
            try store(w, s, r, offsets[i], c.put, r.addend + c.adjust);
            try w.int(u32, try w.small(@intCast(r.offset)));
            try w.int(u32, symbol);
            try w.int(u16, c.kind);
        }
    }

    // The symbol table; names of more than 8 letters go behind it.
    const table = w.pos;
    var names: u32 = 4;
    if (file_aux > 0) {
        try w.put(".file\x00\x00\x00");
        try w.int(u32, 0);
        try w.int(i16, -2);
        try w.int(u16, 0);
        try w.int(u8, 103);
        try w.int(u8, @intCast(file_aux));
        const at = try w.zeros(18 * file_aux);
        @memcpy(w.buf[at..][0..out.file.len], out.file);
    }
    for (out.sections, 0..) |*s, i| {
        try coffName(w, s.name, &names);
        try w.int(u32, 0);
        try w.int(u16, @intCast(i + 1));
        try w.int(u16, 0);
        try w.int(u8, 3);
        try w.int(u8, 1);
        try w.int(u32, try w.small(@intCast(s.size)));
        try w.int(u16, @intCast(@min(s.reloc_count, 0xffff)));
        try w.int(u16, 0);
        // The linker compares these for selection 4 only.
        try w.int(u32, if (s.selection != 0) std.hash.crc.@"CRC-32/JAMCRC".hash(s.bytes) else 0);
        const other: usize = if (s.selection == 5) (s.link orelse return error.Unsupported) + 1 else i + 1;
        try w.int(u16, @intCast(other));
        try w.int(u8, s.selection);
        _ = try w.zeros(3);
    }
    // Leaders first, in the order of their numbers.
    for (leader) |k| if (k != none) try coffSymbol(w, out, k, map, &names, unique);
    for (out.symbols, 0..) |*y, k| {
        if (map[k] == none) continue;
        if (y.place == .section and leader[y.section] == k) continue;
        try coffSymbol(w, out, @intCast(k), map, &names, unique);
    }

    // The names, in the same order.
    const strings = w.pos;
    try w.int(u32, 0);
    for (out.sections) |*s| if (s.name.len > 8) try w.string(s.name);
    for (leader) |k| if (k != none) try coffLong(w, &out.symbols[k], unique);
    for (out.symbols, 0..) |*y, k| {
        if (map[k] == none) continue;
        if (y.place == .section and leader[y.section] == k) continue;
        try coffLong(w, y, unique);
    }
    // Section names in the headers use the same strings.
    w.set(u32, strings, try w.small(w.pos - strings));

    w.set(u16, header, machine);
    w.set(u16, header + 2, @intCast(n));
    w.set(u32, header + 8, try w.small(table));
    w.set(u32, header + 12, count);
    var name: u32 = 4;
    for (out.sections, 0..) |*s, i| {
        const at = header + 20 + 40 * i;
        if (s.name.len <= 8) @memcpy(w.buf[at..][0..s.name.len], s.name) else {
            var b: [16]u8 = undefined;
            const t = std.fmt.bufPrint(&b, "/{d}", .{name}) catch unreachable;
            if (t.len > 8) return error.Unsupported;
            @memcpy(w.buf[at..][0..t.len], t);
            name += try w.small(s.name.len + 1);
        }
        w.set(u32, at + 16, try w.small(@intCast(s.size)));
        w.set(u32, at + 20, if (s.nobits or s.size == 0) 0 else offsets[i]);
        var many: usize = 0;
        for (out.relocsOf(@intCast(i))) |*r| many += @intFromBool(r.special != .symidx);
        w.set(u32, at + 24, if (many != 0) reloc_offsets[i] else 0);
        w.set(u16, at + 32, @intCast(@min(many, 0xffff)));
        const log = log2(s.alignment);
        if (log > 13) return error.Unsupported;
        var flags: u32 = @truncate(s.flags & 0xff0f_ffff);
        flags |= (@as(u32, log) + 1) << 20;
        if (many > 0xffff) flags |= 0x0100_0000;
        if (s.selection != 0) flags |= 0x1000;
        w.set(u32, at + 36, flags);
    }
}
fn isWeakDefinition(s: *const Symbol) bool {
    return s.binding == .weak and s.place != .undefined and s.place != .common;
}
/// A weak one that is not defined still needs something to stand for it.
fn needsDefault(s: *const Symbol) bool {
    return s.binding == .weak and s.place != .common and s.fallback == null;
}
fn coffEntries(s: *const Symbol) u32 {
    if (s.binding != .weak or s.place == .common) return 1;
    return if (needsDefault(s)) 3 else 2;
}
fn coffName(w: *Writer, s: []const u8, names: *u32) Error!void {
    if (s.len <= 8) {
        const at = try w.zeros(8);
        @memcpy(w.buf[at..][0..s.len], s);
        return;
    }
    try w.int(u32, 0);
    try w.int(u32, names.*);
    names.* += try w.small(s.len + 1);
}
const weak_start = ".weak.";
const weak_middle = ".default";
fn defaultLen(s: *const Symbol, unique: []const u8) usize {
    return weak_start.len + s.name.len + weak_middle.len + (if (unique.len > 0) 1 + unique.len else 0);
}
fn coffLong(w: *Writer, s: *const Symbol, unique: []const u8) Error!void {
    if (needsDefault(s)) {
        try w.put(weak_start);
        try w.put(s.name);
        try w.put(weak_middle);
        if (unique.len > 0) try w.put(".");
        try w.string(unique);
    }
    if (s.name.len > 8) try w.string(s.name);
}
fn coffSymbol(w: *Writer, out: *const Output, k: u32, map: List, names: *u32, unique: []const u8) Error!void {
    const s = &out.symbols[k];
    const kind: u16 = if (s.coff_type != 0) s.coff_type else if (s.kind == .func) 0x20 else 0;
    const place: u16 = switch (s.place) {
        .undefined, .common => 0,
        .absolute => 0xffff,
        .section => @intCast(s.section + 1),
    };
    const value: u32 = switch (s.place) {
        .undefined => 0,
        .common => try w.small(@intCast(s.size)),
        .absolute => @truncate(s.value),
        .section => try w.small(@intCast(s.value)),
    };
    if (s.binding == .weak and s.place != .common) {
        if (needsDefault(s)) {
            // What it is when nothing better is found: the contents, or the address 0.
            try w.int(u32, 0);
            try w.int(u32, names.*);
            names.* += try w.small(defaultLen(s, unique) + 1);
            try w.int(u32, value);
            try w.int(u16, if (isWeakDefinition(s)) place else 0xffff);
            try w.int(u16, kind);
            // Without a unique name it stays inside of this file.
            try w.int(u8, if (unique.len > 0) 2 else 3);
            try w.int(u8, 0);
        }
        try coffName(w, s.name, names);
        try w.int(u32, 0);
        try w.int(u16, 0);
        try w.int(u16, kind);
        try w.int(u8, 105);
        try w.int(u8, 1);
        const other = if (s.fallback) |f| symbolIndex(&out.symbols[f], map[f]) else map[k];
        if (other == none) return error.Invalid;
        try w.int(u32, other);
        try w.int(u32, if (s.other == 1) 4 else 3);
        _ = try w.zeros(10);
        return;
    }
    try coffName(w, s.name, names);
    try w.int(u32, value);
    try w.int(u16, place);
    try w.int(u16, kind);
    const outside = s.binding != .local or s.place == .undefined or s.place == .common;
    try w.int(u8, if (s.class != 0) s.class else if (outside) 2 else 3);
    try w.int(u8, 0);
}
/// Where the symbol itself stands: behind its default, if it has one.
fn symbolIndex(s: *const Symbol, first: u32) u32 {
    if (first == none) return none;
    return if (needsDefault(s)) first + 1 else first;
}

// -------------------------------------------------------------------- Mach-O

fn macho(out: *const Output, target: Target, w: *Writer) Error!void {
    const arm = target.arch == .aarch64;
    if (!arm and target.arch != .x86_64) return error.Unsupported;
    const n = out.sections.len;
    if (n > 254) return error.Unsupported;
    var by_reloc: List = undefined;
    const needed = try used(out, w, &by_reloc);

    // Sections without contents come last.
    var order: [254]u8 = undefined;
    var ordinal: [254]u8 = undefined;
    var address: [254]u64 = undefined;
    var k: usize = 0;
    var end: u64 = 0;
    var file_end: u64 = 0;
    var max_align: u32 = 1;
    for (0..2) |round| {
        for (out.sections, 0..) |*s, i| {
            if (@intFromBool(s.nobits) != round) continue;
            const alignment = @max(s.alignment, 1);
            max_align = @max(max_align, alignment);
            end = std.mem.alignForward(u64, end, alignment);
            address[i] = end;
            end = std.math.add(u64, end, s.size) catch return error.Unsupported;
            order[k] = @intCast(i);
            k += 1;
            ordinal[i] = @intCast(k);
        }
        if (round == 0) file_end = end;
    }

    const build = out.platform != 0;
    const segment_size = 72 + 80 * n;
    const commands = segment_size + (if (build) @as(usize, 24) else 0) + 24 + 80;
    const header = try w.zeros(32);
    w.set(u32, header, 0xfeed_facf);
    w.set(u32, header + 4, if (arm) 0x0100_000c else 0x0100_0007);
    w.set(u32, header + 8, if (arm) 0 else 3);
    w.set(u32, header + 12, 1);
    w.set(u32, header + 16, if (build) 4 else 3);
    w.set(u32, header + 20, try w.small(commands));
    w.set(u32, header + 24, if (out.flags & 1 != 0) 0x2000 else 0);

    const segment = try w.zeros(segment_size);
    w.set(u32, segment, 0x19);
    w.set(u32, segment + 4, try w.small(segment_size));
    w.set(u64, segment + 32, end);
    w.set(u64, segment + 48, file_end);
    w.set(u32, segment + 56, 7);
    w.set(u32, segment + 60, 7);
    w.set(u32, segment + 64, @intCast(n));
    if (build) {
        try w.int(u32, 0x32);
        try w.int(u32, 24);
        try w.int(u32, out.platform);
        try w.int(u32, out.min_version);
        try w.int(u32, out.sdk_version);
        try w.int(u32, 0);
    }
    const symtab = try w.zeros(24);
    const dysymtab = try w.zeros(80);

    // The contents, at the distances their addresses have.
    try w.alignTo(@max(8, max_align));
    const start = w.pos;
    w.set(u64, segment + 40, start);
    for (order[0..n]) |i| {
        const s = &out.sections[i];
        if (s.nobits) continue;
        const at = start + @as(usize, @intCast(address[i]));
        _ = try w.zeros(at - w.pos);
        try w.put(s.bytes);
    }

    // Numbers of the symbols: local, defined for others, undefined. A relocation always names a
    // symbol; the start of a section has one when it is needed.
    const map = try w.list(out.symbols.len, 0);
    const starts = try w.list(n, 0);
    var count: u32 = 0;
    for (0..n) |i| if (by_reloc[i] != 0) {
        starts[i] = count;
        count += 1;
    };
    var ends: [3]u32 = undefined;
    for (0..3) |round| {
        for (out.symbols, 0..) |*s, i| if (machoGroup(s) == round and kept(s, needed[i])) {
            map[i] = count;
            count += 1;
        };
        ends[round] = count;
    }

    // Relocations, from the end to the start as other assemblers write them.
    for (0..n) |i| {
        const s = &out.sections[i];
        const h = segment + 72 + 80 * (@as(usize, ordinal[i]) - 1);
        try machoText(w, h, s.name);
        try machoText(w, h + 16, if (s.segment.len > 0) s.segment else "__DATA");
        w.set(u64, h + 32, address[i]);
        w.set(u64, h + 40, s.size);
        w.set(u32, h + 48, if (s.nobits) 0 else try w.small(start + @as(usize, @intCast(address[i]))));
        w.set(u32, h + 52, log2(s.alignment));
        w.set(u32, h + 64, @as(u32, @truncate(s.flags & 0xffff_ff00)) | (s.kind & 0xff));
        w.set(u32, h + 72, s.stub_size);
        if (s.reloc_count == 0) continue;
        if (s.nobits) return error.Invalid;
        try w.alignTo(4);
        const at = w.pos;
        const base = start + @as(usize, @intCast(address[i]));
        const rs = out.relocsOf(@intCast(i));
        var x = rs.len;
        while (x > 0) {
            x -= 1;
            try machoReloc(w, out, s, &rs[x], .{ .arm = arm, .base = base, .place = address[i] +% rs[x].offset, .map = map, .starts = starts, .address = &address });
        }
        const many = (w.pos - at) / 8;
        w.set(u32, h + 56, if (many != 0) try w.small(at) else 0);
        w.set(u32, h + 60, try w.small(many));
    }

    // The symbol table.
    try w.alignTo(8);
    const table = w.pos;
    var name: u32 = 1;
    for (0..n) |i| if (by_reloc[i] != 0) {
        var b: [16]u8 = undefined;
        const t = std.fmt.bufPrint(&b, "ltmp{d}", .{i}) catch unreachable;
        try machoSymbol(w, name, 0xe, ordinal[i], 0, address[i]);
        name += @intCast(t.len + 1);
    };
    for (0..3) |round| for (out.symbols, 0..) |*s, i| {
        if (machoGroup(s) != round or !kept(s, needed[i])) continue;
        var kind: u8 = switch (s.place) {
            .undefined, .common => 0,
            .absolute => 2,
            .section => 0xe,
        };
        if (round > 0) kind |= 1;
        if (round == 1 and (s.visibility == .hidden or s.visibility == .internal)) kind |= 0x10;
        var desc = s.desc;
        if (s.binding == .weak) desc |= if (s.place == .undefined) 0x40 else 0x80;
        if (s.place == .common) desc |= @as(u16, @min(log2(s.alignment), 15)) << 8;
        const value = switch (s.place) {
            .undefined => 0,
            .common => s.size,
            .absolute => s.value,
            .section => address[s.section] +% s.value,
        };
        try machoSymbol(w, name, kind, if (s.place == .section) ordinal[s.section] else 0, desc, value);
        name += try w.small(s.name.len + 1);
    };
    const names = w.pos;
    try w.put(&.{0});
    for (0..n) |i| if (by_reloc[i] != 0) {
        var b: [16]u8 = undefined;
        try w.string(std.fmt.bufPrint(&b, "ltmp{d}", .{i}) catch unreachable);
    };
    for (0..3) |round| for (out.symbols, 0..) |*s, i| {
        if (machoGroup(s) == round and kept(s, needed[i])) try w.string(s.name);
    };
    try w.alignTo(8);

    w.set(u32, symtab, 2);
    w.set(u32, symtab + 4, 24);
    w.set(u32, symtab + 8, try w.small(table));
    w.set(u32, symtab + 12, count);
    w.set(u32, symtab + 16, try w.small(names));
    w.set(u32, symtab + 20, try w.small(w.pos - names));
    w.set(u32, dysymtab, 0xb);
    w.set(u32, dysymtab + 4, 80);
    w.set(u32, dysymtab + 8, 0);
    w.set(u32, dysymtab + 12, ends[0]);
    w.set(u32, dysymtab + 16, ends[0]);
    w.set(u32, dysymtab + 20, ends[1] - ends[0]);
    w.set(u32, dysymtab + 24, ends[1]);
    w.set(u32, dysymtab + 28, ends[2] - ends[1]);
}
fn machoGroup(s: *const Symbol) usize {
    if (s.place == .undefined or s.place == .common) return 2;
    return if (s.binding == .local) 0 else 1;
}
fn machoText(w: *Writer, at: usize, s: []const u8) Error!void {
    if (s.len > 16) return error.Unsupported;
    @memcpy(w.buf[at..][0..s.len], s);
}
fn machoSymbol(w: *Writer, name: u32, kind: u8, section: u8, desc: u16, value: u64) Error!void {
    try w.int(u32, name);
    try w.int(u8, kind);
    try w.int(u8, section);
    try w.int(u16, desc);
    try w.int(u64, value);
}

const MachoContext = struct {
    arm: bool,
    /// Of the section in the file.
    base: usize,
    /// The address of the relocation.
    place: u64,
    map: List,
    starts: List,
    address: *const [254]u64,

    fn of(c: *const MachoContext, r: types.Ref) Error!u32 {
        return switch (r) {
            .none => error.Unsupported,
            .symbol => |i| c.map[i],
            .section => |i| c.starts[i],
        };
    }
    fn addressOf(c: *const MachoContext, out: *const Output, r: types.Ref) Error!u64 {
        return switch (r) {
            .none => 0,
            .symbol => |i| switch (out.symbols[i].place) {
                .section => c.address[out.symbols[i].section] +% out.symbols[i].value,
                .absolute => out.symbols[i].value,
                else => error.Unsupported,
            },
            .section => |i| c.address[i],
        };
    }
};
fn machoEntry(w: *Writer, offset: u64, symbol: u32, pcrel: bool, log: u2, external: bool, kind: u4) Error!void {
    if (symbol >= (1 << 24)) return error.Unsupported;
    try w.int(u32, try w.small(@intCast(offset)));
    try w.int(u32, symbol | (@as(u32, @intFromBool(pcrel)) << 24) | (@as(u32, log) << 25) | (@as(u32, @intFromBool(external)) << 27) | (@as(u32, kind) << 28));
}

fn machoReloc(w: *Writer, out: *const Output, s: *const Section, r: *const Reloc, c: MachoContext) Error!void {
    if (r.special == .in_place) {
        // Both ends are in this file, so the distance is known.
        const v = try c.addressOf(out, r.target) +% @as(u64, @bitCast(r.addend)) -% c.place;
        if (r.kind == 8) return w.addTo(u64, c.base + try offsetOk(s, r, 8), @bitCast(v));
        return w.addTo(u32, c.base + try offsetOk(s, r, 4), @bitCast(v));
    }
    const symbol = try c.of(r.target);
    if (r.minus) |m| {
        const got = c.arm and r.kind == 315;
        if (got) {
            // x@GOT - . : relative to the place itself.
            const from = try c.addressOf(out, .{ .symbol = m });
            if (r.addend != -@as(i64, @bitCast(c.place -% from))) return error.Unsupported;
            _ = try offsetOk(s, r, 4);
            return machoEntry(w, r.offset, symbol, true, 2, true, 7);
        }
        const wide = r.kind == 1 or r.kind == 257;
        if (!wide and r.kind != 10 and r.kind != 258) return error.Unsupported;
        try store(w, s, r, c.base, if (wide) .b64 else .b32, r.addend);
        const log: u2 = if (wide) 3 else 2;
        try machoEntry(w, r.offset, c.map[m], false, log, true, if (c.arm) 1 else 5);
        return machoEntry(w, r.offset, symbol, false, log, true, 0);
    }
    if (c.arm) {
        const kind: u4 = switch (r.special) {
            .none => switch (r.kind) {
                257 => {
                    try store(w, s, r, c.base, .b64, r.addend);
                    return machoEntry(w, r.offset, symbol, false, 3, true, 0);
                },
                315 => {
                    try store(w, s, r, c.base, .b32, r.addend);
                    return machoEntry(w, r.offset, symbol, true, 2, true, 7);
                },
                282, 283 => 2,
                275 => 3,
                277, 278, 284, 285, 286, 299 => 4,
                311 => 5,
                312 => 6,
                else => return error.Unsupported,
            },
            .tlv_page => 8,
            .tlv_pageoff => 9,
            else => return error.Unsupported,
        };
        _ = try offsetOk(s, r, 4);
        if (r.addend != 0) {
            // It has an entry of its own before the other.
            if (kind > 4 or r.addend < -(1 << 23) or r.addend >= (1 << 23)) return error.Unsupported;
            try machoEntry(w, r.offset, @as(u32, @truncate(@as(u64, @bitCast(r.addend)))) & 0xff_ffff, false, 2, false, 10);
        }
        return machoEntry(w, r.offset, symbol, kind == 2 or kind == 3 or kind == 5 or kind == 8, 2, true, kind);
    }
    if (r.special == .none and r.kind == 1) {
        try store(w, s, r, c.base, .b64, r.addend);
        return machoEntry(w, r.offset, symbol, false, 3, true, 0);
    }
    // The rest counts from the end of four bytes.
    const kind: u4 = switch (r.special) {
        .none => switch (r.kind) {
            2 => switch (r.addend + 4) {
                -1 => 6,
                -2 => 7,
                -4 => 8,
                else => 1,
            },
            4 => 2,
            9, 41, 42 => blk: {
                // mov can become lea in the linker; other instructions cannot.
                const at = try offsetOk(s, r, 4);
                break :blk if (at >= 3 and s.bytes[at - 2] == 0x8b and s.bytes[at - 1] & 0xc7 == 5 and s.bytes[at - 3] & 0xf8 == 0x48) 3 else 4;
            },
            else => return error.Unsupported,
        },
        .tlv => 9,
        else => return error.Unsupported,
    };
    try store(w, s, r, c.base, .b32, r.addend + 4);
    return machoEntry(w, r.offset, symbol, true, 2, true, kind);
}
