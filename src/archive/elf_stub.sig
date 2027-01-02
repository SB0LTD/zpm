//! Stub shared objects: ELF files with nothing but a dynamic symbol table, for linking against a
//! C library that is only present on the machine where the program will run. No code, no compiler:
//! the caller names the symbols, their versions, sizes and alignments.
//!
//! The file has the sections a linker reads (`.dynsym`, `.dynstr`, `.gnu.version`,
//! `.gnu.version_d`, `.dynamic`, `.hash`), and `.text`, `.data` and `.tbss` without bytes in the
//! file, which give the symbols an address, an alignment and a segment.
//!
//! `parse` reads the symbols from the few assembler directives the compiler describes its stubs
//! with.

const std = @import("std");

pub const Error = error{
    /// The buffer or the symbol array is too small.
    NoSpaceLeft,
    /// More than 32765 versions, or an offset above 4 GiB.
    TooLarge,
    /// A directive outside of the subset, or one in the wrong place.
    InvalidStub,
    /// A symbol names a version that is not in the list.
    UnknownVersion,
};

pub const Class = enum { elf32, elf64 };

pub const Kind = enum {
    function,
    object,
    tls,
    /// The library itself needs this symbol from the program.
    undefined,
};

pub const Symbol = struct {
    name: []const u8,
    kind: Kind,
    weak: bool = false,
    /// Index into `Options.versions`; null: no version.
    version: ?u16 = null,
    /// `name@@version` rather than `name@version`.
    default: bool = true,
    size: u32 = 0,
    /// Bytes it takes in its section; null: its size. With none the next symbol is at the same
    /// place, as another name of the same thing.
    space: ?u32 = null,
    /// A power of two.
    alignment: u32 = 1,

    fn taken(s: *const Symbol) u32 {
        return s.space orelse @max(s.size, 1);
    }
};

pub const Options = struct {
    class: Class,
    endian: std.lang.Endian,
    /// `e_machine`
    machine: u16,
    /// `e_flags`
    flags: u32 = 0,
    /// `EI_OSABI`
    os_abi: u8 = 0,
    soname: []const u8,
    /// In the order of their numbers.
    versions: []const []const u8 = &.{},
    symbols: []const Symbol,
};

const page = 0x10000;

const Section = enum(u16) { null, dynsym, hash, versym, verdef, dynstr, text, dynamic, data, tbss, shstrtab };
const section_names = [_][]const u8{
    "",      ".dynsym",  ".hash", ".gnu.version", ".gnu.version_d", ".dynstr",
    ".text", ".dynamic", ".data", ".tbss",        ".shstrtab",
};
const section_count = section_names.len;
const shstrtab_len = total: {
    var n: usize = 0;
    for (section_names) |name| n += name.len + 1;
    break :total n;
};

const Range = struct { off: u64 = 0, size: u64 = 0, alignment: u64 = 1 };

const Layout = struct {
    is64: bool,
    word: u64,
    hash_word: u64,
    buckets: u32,
    dynamic_count: u64,
    /// File offsets, which are also the addresses up to `text`.
    at: [section_count]Range,
    text_addr: u64,
    dynamic_addr: u64,
    data_addr: u64,
    tls_addr: u64,
    shoff: u64,
    end: u64,

    fn get(l: *const Layout, s: Section) Range {
        return l.at[@backingInt(s)];
    }
};

fn is(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn alignUp(x: u64, a: u64) u64 {
    return (x + a - 1) & ~(a - 1);
}

fn sameAsPrevious(symbols: []const Symbol, i: usize) bool {
    return i != 0 and std.mem.eql(u8, symbols[i - 1].name, symbols[i].name);
}

fn layout(o: Options) Error!Layout {
    const is64 = o.class == .elf64;
    const word: u64 = if (is64) 8 else 4;
    // The 64-bit ABI of S/390 has 8-byte words in the hash table.
    const hash_word: u64 = if (is64 and o.machine == 22) 8 else 4;
    if (o.versions.len > 0x7ffd) return error.TooLarge;
    const n = o.symbols.len + 1;
    const buckets: u32 = @intCast(@max(1, o.symbols.len / 2));

    var strings: u64 = 1 + o.soname.len + 1;
    for (o.versions) |v| strings += v.len + 1;
    var sizes = [3]u64{ 0, 0, 0 }; // functions, objects, thread-local
    var aligns = [3]u64{ word, word, word };
    for (o.symbols, 0..) |s, i| {
        if (s.version) |v| if (v >= o.versions.len) return error.UnknownVersion;
        if (!std.math.isPowerOfTwo(s.alignment)) return error.InvalidStub;
        if (!sameAsPrevious(o.symbols, i)) strings += s.name.len + 1;
        const slot: usize = switch (s.kind) {
            .function => 0,
            .object => 1,
            .tls => 2,
            .undefined => continue,
        };
        aligns[slot] = @max(aligns[slot], s.alignment);
        sizes[slot] = alignUp(sizes[slot], s.alignment) + s.taken();
    }

    var l: Layout = undefined;
    l.is64 = is64;
    l.word = word;
    l.hash_word = hash_word;
    l.buckets = buckets;
    // SONAME, HASH, STRTAB, SYMTAB, STRSZ, SYMENT and the end; three more for versions
    l.dynamic_count = if (o.versions.len == 0) 7 else 10;
    l.at = @splat(.{});
    const phnum: u64 = 5;
    var pos: u64 = if (is64) 64 + phnum * 56 else 52 + phnum * 32;
    const parts = [_]struct { Section, u64, u64 }{
        .{ .dynsym, n * @as(u64, if (is64) 24 else 16), word },
        .{ .hash, (2 + buckets + n) * hash_word, hash_word },
        .{ .versym, if (o.versions.len == 0) 0 else n * 2, 2 },
        .{ .verdef, if (o.versions.len == 0) 0 else (o.versions.len + 1) * 28, 4 },
        .{ .dynstr, strings, 1 },
    };
    for (parts) |part| {
        pos = alignUp(pos, part[2]);
        l.at[@backingInt(part[0])] = .{ .off = pos, .size = part[1], .alignment = part[2] };
        pos += part[1];
    }
    l.at[@backingInt(Section.text)] = .{ .off = pos, .size = sizes[0], .alignment = aligns[0] };
    l.text_addr = alignUp(alignUp(pos, page), aligns[0]);
    pos = alignUp(pos, word);
    l.at[@backingInt(Section.dynamic)] = .{ .off = pos, .size = l.dynamic_count * 2 * word, .alignment = word };
    // An address and its offset agree modulo the page, as a loader wants it.
    l.dynamic_addr = alignUp(l.text_addr + sizes[0], page) + pos % page;
    pos += l.dynamic_count * 2 * word;
    l.at[@backingInt(Section.data)] = .{ .off = pos, .size = sizes[1], .alignment = aligns[1] };
    l.data_addr = alignUp(l.dynamic_addr + l.dynamic_count * 2 * word, aligns[1]);
    l.at[@backingInt(Section.tbss)] = .{ .off = pos, .size = sizes[2], .alignment = aligns[2] };
    l.tls_addr = alignUp(l.data_addr + sizes[1], aligns[2]);
    l.at[@backingInt(Section.shstrtab)] = .{ .off = pos, .size = shstrtab_len };
    pos = alignUp(pos + shstrtab_len, word);
    l.shoff = pos;
    l.end = pos + section_count * @as(u64, if (is64) 64 else 40);
    if (l.end > std.math.maxInt(u32) or l.tls_addr + sizes[2] > std.math.maxInt(u32)) return error.TooLarge;
    return l;
}

/// The size of the file `write` makes.
pub fn size(o: Options) Error!u64 {
    return (try layout(o)).end;
}

const Out = struct {
    buf: []u8,
    pos: usize = 0,
    endian: std.lang.Endian,
    is64: bool,

    fn int(w: *Out, comptime T: type, x: u64) void {
        std.mem.writeInt(T, w.buf[w.pos..][0..@sizeOf(T)], @intCast(x), w.endian);
        w.pos += @sizeOf(T);
    }

    fn word(w: *Out, x: u64) void {
        if (w.is64) w.int(u64, x) else w.int(u32, x);
    }

    fn bytes(w: *Out, s: []const u8) void {
        @memcpy(w.buf[w.pos..][0..s.len], s);
        w.pos += s.len;
    }

    fn string(w: *Out, s: []const u8) void {
        w.bytes(s);
        w.buf[w.pos] = 0;
        w.pos += 1;
    }
};

fn elfHash(name: []const u8) u32 {
    var h: u32 = 0;
    for (name) |c| {
        h = (h << 4) +% c;
        const g = h & 0xf000_0000;
        if (g != 0) h ^= g >> 24;
        h &= ~g;
    }
    return h;
}

/// Writes the shared object to the start of `buf` and returns that part.
pub fn write(o: Options, buf: []u8) Error![]u8 {
    const l = try layout(o);
    if (buf.len < l.end) return error.NoSpaceLeft;
    const file = buf[0..@intCast(l.end)];
    @memset(file, 0);
    var w: Out = .{ .buf = file, .endian = o.endian, .is64 = l.is64 };
    const has_versions = o.versions.len != 0;

    // File header
    w.bytes("\x7fELF");
    w.int(u8, if (l.is64) 2 else 1);
    w.int(u8, if (o.endian == .little) 1 else 2);
    w.int(u8, 1);
    w.int(u8, o.os_abi);
    w.pos = 16;
    w.int(u16, 3); // ET_DYN
    w.int(u16, o.machine);
    w.int(u32, 1);
    w.word(0);
    w.word(if (l.is64) 64 else 52);
    w.word(l.shoff);
    w.int(u32, o.flags);
    w.int(u16, if (l.is64) 64 else 52);
    w.int(u16, if (l.is64) 56 else 32);
    w.int(u16, 5);
    w.int(u16, if (l.is64) 64 else 40);
    w.int(u16, section_count);
    w.int(u16, @backingInt(Section.shstrtab));

    // Segments
    const text = l.get(.text);
    const dynamic = l.get(.dynamic);
    const data = l.get(.data);
    const tbss = l.get(.tbss);
    const r = 4;
    const rw = 6;
    const rx = 5;
    segment(&w, 1, r, 0, 0, text.off, text.off, page);
    segment(&w, 1, rx, 0, l.text_addr, 0, text.size, page);
    segment(&w, 1, rw, dynamic.off, l.dynamic_addr, dynamic.size, l.data_addr + data.size - l.dynamic_addr, page);
    segment(&w, 2, rw, dynamic.off, l.dynamic_addr, dynamic.size, dynamic.size, l.word);
    // Without thread-local symbols the last one stays PT_NULL.
    segment(&w, if (tbss.size == 0) 0 else 7, r, tbss.off, l.tls_addr, 0, tbss.size, tbss.alignment);

    // Strings: "", soname, versions, then the symbols' names as they come
    const dynstr = l.get(.dynstr).off;
    w.pos = @intCast(dynstr + 1);
    w.string(o.soname);
    for (o.versions) |v| w.string(v);
    var strings_end = w.pos;

    // Symbols
    const symsize: u64 = if (l.is64) 24 else 16;
    var next = [3]u64{ l.text_addr, l.data_addr, 0 };
    const hash = l.get(.hash);
    const chains = hash.off + (2 + l.buckets) * l.hash_word;
    w.pos = @intCast(hash.off);
    putHash(&w, l, l.buckets);
    putHash(&w, l, o.symbols.len + 1);
    var name_off: u64 = 0;
    for (o.symbols, 0..) |s, i| {
        if (!sameAsPrevious(o.symbols, i)) {
            name_off = strings_end - dynstr;
            w.pos = strings_end;
            w.string(s.name);
            strings_end = w.pos;
        }
        const index = i + 1;
        var value: u64 = 0;
        var shndx: Section = .null;
        var kind: u8 = 0;
        const slot: ?usize = switch (s.kind) {
            .function => blk: {
                shndx = .text;
                kind = 2;
                break :blk 0;
            },
            .object => blk: {
                shndx = .data;
                kind = 1;
                break :blk 1;
            },
            .tls => blk: {
                shndx = .tbss;
                kind = 6;
                break :blk 2;
            },
            .undefined => null,
        };
        if (slot) |k| {
            value = alignUp(next[k], s.alignment);
            next[k] = value + s.taken();
        }
        const bind: u8 = if (s.weak) 2 else 1;
        w.pos = @intCast(l.get(.dynsym).off + index * symsize);
        w.int(u32, name_off);
        if (!l.is64) {
            w.int(u32, value);
            w.int(u32, s.size);
        }
        w.int(u8, (bind << 4) | kind);
        w.int(u8, 0);
        w.int(u16, @backingInt(shndx));
        if (l.is64) {
            w.int(u64, value);
            w.int(u64, s.size);
        }

        if (has_versions) {
            w.pos = @intCast(l.get(.versym).off + index * 2);
            const v: u16 = if (s.version) |v| v + 2 else 1;
            w.int(u16, if (s.version != null and !s.default) v | 0x8000 else v);
        }

        // Put it at the head of its chain.
        const bucket = hash.off + (2 + elfHash(s.name) % l.buckets) * l.hash_word;
        const head = getHash(&w, l, bucket);
        w.pos = @intCast(chains + index * l.hash_word);
        putHash(&w, l, head);
        w.pos = @intCast(bucket);
        putHash(&w, l, index);
    }
    if (strings_end != dynstr + l.get(.dynstr).size) unreachable;

    // Versions: the file's own name, then the list
    if (has_versions) {
        w.pos = @intCast(l.get(.verdef).off);
        var str: u64 = 1;
        for (0..o.versions.len + 1) |i| {
            const name = if (i == 0) o.soname else o.versions[i - 1];
            w.int(u16, 1);
            w.int(u16, @intFromBool(i == 0)); // VER_FLG_BASE
            w.int(u16, i + 1);
            w.int(u16, 1);
            w.int(u32, elfHash(name));
            w.int(u32, 20);
            w.int(u32, if (i == o.versions.len) 0 else 28);
            w.int(u32, str);
            w.int(u32, 0);
            str += name.len + 1;
        }
    }

    // Dynamic table
    w.pos = @intCast(dynamic.off);
    w.word(14); // SONAME
    w.word(1);
    w.word(4); // HASH
    w.word(hash.off);
    w.word(5); // STRTAB
    w.word(dynstr);
    w.word(6); // SYMTAB
    w.word(l.get(.dynsym).off);
    w.word(10); // STRSZ
    w.word(l.get(.dynstr).size);
    w.word(11); // SYMENT
    w.word(symsize);
    if (has_versions) {
        w.word(0x6ffffff0); // VERSYM
        w.word(l.get(.versym).off);
        w.word(0x6ffffffc); // VERDEF
        w.word(l.get(.verdef).off);
        w.word(0x6ffffffd); // VERDEFNUM
        w.word(o.versions.len + 1);
    }

    // Section names and headers
    w.pos = @intCast(l.get(.shstrtab).off);
    for (section_names) |name| w.string(name);
    w.pos = @intCast(l.shoff);
    var name_pos: u64 = 0;
    for (section_names, l.at, 0..) |name, at, i| {
        const s: Section = @fromBackingInt(@intCast(i));
        const alloc = 2;
        const strs = @backingInt(Section.dynstr);
        const syms = @backingInt(Section.dynsym);
        // type, flags, address, link, info, entry size
        const h: [6]u64 = switch (s) {
            .null => @splat(0),
            .dynsym => .{ 11, alloc, at.off, strs, 1, symsize },
            .hash => .{ 5, alloc, at.off, syms, 0, l.hash_word },
            // Empty tables are not versions of nothing: without versions they are plain bytes.
            .versym => if (has_versions) .{ 0x6fffffff, alloc, at.off, syms, 0, 2 } else .{ 1, 0, 0, 0, 0, 0 },
            .verdef => if (has_versions) .{ 0x6ffffffd, alloc, at.off, strs, o.versions.len + 1, 0 } else .{ 1, 0, 0, 0, 0, 0 },
            .dynstr => .{ 3, alloc, at.off, 0, 0, 0 },
            .text => .{ 8, alloc | 4, l.text_addr, 0, 0, 0 },
            .dynamic => .{ 6, alloc | 1, l.dynamic_addr, strs, 0, 2 * l.word },
            .data => .{ 8, alloc | 1, l.data_addr, 0, 0, 0 },
            .tbss => .{ 8, alloc | 1 | 0x400, l.tls_addr, 0, 0, 0 },
            .shstrtab => .{ 3, 0, 0, 0, 0, 0 },
        };
        w.int(u32, name_pos);
        w.int(u32, h[0]);
        w.word(h[1]);
        w.word(h[2]);
        w.word(if (s == .null) 0 else at.off);
        w.word(at.size);
        w.int(u32, h[3]);
        w.int(u32, h[4]);
        w.word(if (s == .null) 0 else at.alignment);
        w.word(h[5]);
        name_pos += name.len + 1;
    }
    if (w.pos != file.len) unreachable;
    return file;
}

fn segment(w: *Out, kind: u32, flags: u32, off: u64, addr: u64, filesz: u64, memsz: u64, alignment: u64) void {
    w.int(u32, kind);
    if (w.is64) w.int(u32, flags);
    w.word(off);
    w.word(addr);
    w.word(addr);
    w.word(filesz);
    w.word(memsz);
    if (!w.is64) w.int(u32, flags);
    w.word(alignment);
}

fn putHash(w: *Out, l: Layout, x: u64) void {
    if (l.hash_word == 8) w.int(u64, x) else w.int(u32, x);
}

fn getHash(w: *const Out, l: Layout, off: u64) u64 {
    const at = w.buf[@intCast(off)..];
    return if (l.hash_word == 8)
        std.mem.readInt(u64, at[0..8], w.endian)
    else
        std.mem.readInt(u32, at[0..4], w.endian);
}

/// How many symbols `parse` can find in `text` at most.
pub fn countSymbols(text: []const u8) usize {
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, ".globl ") or std.mem.startsWith(u8, line, ".weak ")) n += 1;
    }
    return n;
}

/// Reads stubs described in this subset of assembler, one directive in a line:
/// ```
/// .text  .rodata  .data  .tdata
/// .balign N
/// .globl LABEL  (or .weak)
/// .type LABEL, %function  (or %object, %tls_object)
/// .size LABEL, N
/// .symver LABEL, NAME@@VERSION  (or @; ", remove" may follow)
/// LABEL: .long 0  (or .quad 0, .fill N, 1, 0)
/// .long NAME  (or .quad)
/// ```
/// A symbol starts with `.globl` or `.weak`; one that gets no label is undefined. The names in the
/// result are slices of `text`.
pub fn parse(text: []const u8, versions: []const []const u8, symbols: []Symbol) Error![]Symbol {
    var n: usize = 0;
    var section: Kind = .function;
    var alignment: u32 = 1;
    var label: []const u8 = "";
    var defined = true;
    var typed = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        // A name may start with a dot as well: FreeBSD has `.mcount`.
        const labels = !defined and line.len > label.len and line[label.len] == ':' and
            std.mem.startsWith(u8, line, label);
        if (labels or line[0] != '.') {
            const colon = std.mem.indexOf(u8, line, ": ") orelse return error.InvalidStub;
            if (defined or !std.mem.eql(u8, line[0..colon], label)) return error.InvalidStub;
            defined = true;
            const s = &symbols[n - 1];
            if (s.kind == .undefined) s.kind = section;
            s.space = try dataSize(line[colon + 2 ..]);
            continue;
        }
        const space = std.mem.indexOfScalar(u8, line, ' ') orelse line.len;
        const name = line[0..space];
        const rest = std.mem.trimStart(u8, line[space..], " ");
        if (is(name, ".text") or is(name, ".rodata")) {
            section = .function;
        } else if (is(name, ".data")) {
            section = .object;
        } else if (is(name, ".tdata")) {
            section = .tls;
        } else if (is(name, ".balign")) {
            alignment = std.fmt.parseInt(u32, rest, 10) catch return error.InvalidStub;
        } else if (is(name, ".globl") or is(name, ".weak")) {
            if (n == symbols.len) return error.NoSpaceLeft;
            if (rest.len == 0 or (typed and !defined)) return error.InvalidStub;
            symbols[n] = .{
                .name = rest,
                .kind = .undefined,
                .weak = is(name, ".weak"),
                .alignment = @max(alignment, 1),
            };
            n += 1;
            label = rest;
            defined = false;
            typed = false;
        } else if (is(name, ".long") or is(name, ".quad")) {
            // A reference, which only makes the undefined symbol appear.
        } else {
            const comma = std.mem.indexOf(u8, rest, ", ") orelse return error.InvalidStub;
            if (defined or !std.mem.eql(u8, rest[0..comma], label)) return error.InvalidStub;
            const s = &symbols[n - 1];
            var value = rest[comma + 2 ..];
            if (is(name, ".type")) {
                typed = true;
                s.kind = if (is(value, "%function"))
                    .function
                else if (is(value, "%object"))
                    .object
                else if (is(value, "%tls_object"))
                    .tls
                else
                    return error.InvalidStub;
            } else if (is(name, ".size")) {
                s.size = std.fmt.parseInt(u32, value, 10) catch return error.InvalidStub;
            } else if (is(name, ".symver")) {
                if (std.mem.endsWith(u8, value, ", remove")) value = value[0 .. value.len - ", remove".len];
                const at = std.mem.indexOfScalar(u8, value, '@') orelse return error.InvalidStub;
                s.name = value[0..at];
                s.default = std.mem.startsWith(u8, value[at..], "@@");
                const version = value[at + @as(usize, if (s.default) 2 else 1) ..];
                s.version = for (versions, 0..) |v, i| {
                    if (is(v, version)) break @intCast(i);
                } else return error.UnknownVersion;
            } else return error.InvalidStub;
        }
    }
    // A type without a label is a promise that was not kept.
    if (typed and !defined) return error.InvalidStub;
    return symbols[0..n];
}

fn dataSize(data: []const u8) Error!u32 {
    if (std.mem.startsWith(u8, data, ".long ")) return 4;
    if (std.mem.startsWith(u8, data, ".quad ")) return 8;
    if (std.mem.startsWith(u8, data, ".fill ")) {
        const rest = data[".fill ".len..];
        const comma = std.mem.indexOfScalar(u8, rest, ',') orelse return error.InvalidStub;
        return std.fmt.parseInt(u32, rest[0..comma], 10) catch error.InvalidStub;
    }
    return error.InvalidStub;
}

const test_text =
    \\.text
    \\.balign 8
    \\.globl exit_2_2_5
    \\.type exit_2_2_5, %function
    \\.symver exit_2_2_5, exit@@GLIBC_2.2.5, remove
    \\exit_2_2_5: .quad 0
    \\.balign 8
    \\.weak memcpy_2_2_5
    \\.type memcpy_2_2_5, %function
    \\.symver memcpy_2_2_5, memcpy@GLIBC_2.2.5, remove
    \\memcpy_2_2_5: .quad 0
    \\.balign 8
    \\.globl memcpy_2_14
    \\.type memcpy_2_14, %function
    \\.symver memcpy_2_14, memcpy@@GLIBC_2.14, remove
    \\memcpy_2_14: .quad 0
    \\.rodata
    \\.balign 8
    \\.globl _IO_stdin_used
    \\.quad _IO_stdin_used
    \\.data
    \\.balign 8
    \\.globl environ
    \\.type environ, %object
    \\.size environ, 8
    \\environ: .fill 8, 1, 0
    \\.balign 8
    \\.globl stdin_v
    \\.type stdin_v, %object
    \\.size stdin_v, 12
    \\.symver stdin_v, stdin@@GLIBC_2.2.5
    \\stdin_v: .fill 12, 1, 0
    \\.tdata
    \\.balign 8
    \\.globl errno_v
    \\.type errno_v, %tls_object
    \\.size errno_v, 4
    \\.symver errno_v, errno@@GLIBC_2.14, remove
    \\errno_v: .fill 4, 1, 0
    \\
;
const test_versions = [_][]const u8{ "GLIBC_2.2.5", "GLIBC_2.14" };

test "parse stub directives" {
    var storage: [8]Symbol = undefined;
    try std.testing.expectEqual(@as(usize, 7), countSymbols(test_text));
    const symbols = try parse(test_text, &test_versions, &storage);
    try std.testing.expectEqual(@as(usize, 7), symbols.len);
    try std.testing.expect(std.mem.eql(u8, symbols[1].name, "memcpy"));
    try std.testing.expect(symbols[1].weak and !symbols[1].default and symbols[1].version.? == 0);
    try std.testing.expect(symbols[2].default and symbols[2].version.? == 1);
    try std.testing.expect(symbols[3].kind == .undefined);
    try std.testing.expect(symbols[4].version == null and symbols[4].kind == .object);
    try std.testing.expect(symbols[5].size == 12);
    try std.testing.expect(symbols[6].kind == .tls);

    try std.testing.expectError(error.NoSpaceLeft, parse(test_text, &test_versions, storage[0..3]));
    try std.testing.expectError(error.UnknownVersion, parse(test_text, test_versions[0..1], &storage));
    const dotted = try parse(".globl .mcount\n.type .mcount, %function\n.mcount: .quad 0\n", &.{}, &storage);
    try std.testing.expect(std.mem.eql(u8, dotted[0].name, ".mcount") and dotted[0].kind == .function);
    try std.testing.expectError(error.InvalidStub, parse("foo: .quad 0\n", &.{}, &storage));
    try std.testing.expectError(error.InvalidStub, parse(".globl foo\nfoo: nop\n", &.{}, &storage));
}

test "a stub reads back" {
    var storage: [8]Symbol = undefined;
    const symbols = try parse(test_text, &test_versions, &storage);
    var buf: [4096]u8 align(8) = undefined;
    for ([_]Class{ .elf32, .elf64 }) |class| for ([_]std.lang.Endian{ .little, .big }) |endian| {
        const o: Options = .{
            .class = class,
            .endian = endian,
            .machine = 62,
            .soname = "libc.so.6",
            .versions = &test_versions,
            .symbols = symbols,
        };
        const len = try size(o);
        try std.testing.expectError(error.NoSpaceLeft, write(o, buf[0..@intCast(len - 1)]));
        const file = try write(o, &buf);
        try std.testing.expectEqual(len, file.len);
        const R = struct {
            file: []const u8,
            endian: std.lang.Endian,
            is64: bool,
            fn int(r: @This(), comptime T: type, off: usize) usize {
                return @intCast(std.mem.readInt(T, r.file[off..][0..@sizeOf(T)], r.endian));
            }
            fn shdr(r: @This(), i: usize) usize {
                const shoff = if (r.is64) r.int(u64, 40) else r.int(u32, 32);
                return shoff + i * @as(usize, if (r.is64) 64 else 40);
            }
            fn offset(r: @This(), i: usize) usize {
                return if (r.is64) r.int(u64, r.shdr(i) + 24) else r.int(u32, r.shdr(i) + 16);
            }
        };
        const r: R = .{ .file = file, .endian = endian, .is64 = class == .elf64 };
        const dynsym = r.offset(@backingInt(Section.dynsym));
        const dynstr = r.offset(@backingInt(Section.dynstr));
        const versym = r.offset(@backingInt(Section.versym));
        const hash = r.offset(@backingInt(Section.hash));
        const symsize: usize = if (r.is64) 24 else 16;
        // Every symbol is found through the hash table, with the right version.
        for (symbols, 1..) |s, index| {
            var i = r.int(u32, hash + 4 * (2 + elfHash(s.name) % r.int(u32, hash)));
            while (i != index) i = r.int(u32, hash + 4 * (2 + r.int(u32, hash) + i));
            const name = file[dynstr + r.int(u32, dynsym + i * symsize) ..];
            try std.testing.expect(std.mem.startsWith(u8, name, s.name) and name[s.name.len] == 0);
            const version = r.int(u16, versym + 2 * i);
            const expected: usize = if (s.version) |v| (@as(usize, v) + 2) | @as(usize, if (s.default) 0 else 0x8000) else 1;
            try std.testing.expectEqual(expected, version);
            const value = if (r.is64) r.int(u64, dynsym + i * symsize + 8) else r.int(u32, dynsym + i * symsize + 4);
            try std.testing.expect(value % s.alignment == 0);
        }
    };
}

test "two names of one variable" {
    const text =
        \\.data
        \\.balign 8
        \\.globl a
        \\.type a, %object
        \\.size a, 8
        \\a: .fill 8, 1, 0
        \\.globl __environ
        \\.type __environ, %object
        \\.size __environ, 8
        \\__environ: .fill 0, 1, 0
        \\.globl environ
        \\.type environ, %object
        \\.size environ, 8
        \\environ: .fill 8, 1, 0
        \\
    ;
    var storage: [3]Symbol = undefined;
    const symbols = try parse(text, &.{}, &storage);
    try std.testing.expectEqual(@as(u32, 8), symbols[0].taken());
    try std.testing.expectEqual(@as(u32, 0), symbols[1].taken());
    var buf: [4096]u8 align(8) = undefined;
    const file = try write(.{
        .class = .elf64,
        .endian = .little,
        .machine = 62,
        .soname = "libc.so.6",
        .versions = &.{},
        .symbols = symbols,
    }, &buf);
    const headers: usize = @intCast(std.mem.readInt(u64, file[40..48], .little));
    const dynsym: usize = @intCast(std.mem.readInt(u64, file[headers + 64 * @as(usize, @backingInt(Section.dynsym)) + 24 ..][0..8], .little));
    var values: [3]u64 = undefined;
    for (&values, 1..) |*value, i| value.* = std.mem.readInt(u64, file[dynsym + 24 * i + 8 ..][0..8], .little);
    try std.testing.expectEqual(values[1], values[2]);
    try std.testing.expectEqual(values[0] + 8, values[1]);
}
