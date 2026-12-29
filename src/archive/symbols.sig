//! The global symbols an object file defines, for the index of a static library. ELF, COFF (also
//! "big" objects and short import objects), Mach-O (also for several processors) and WebAssembly
//! objects; other files have none.

const std = @import("std");
const universal = @import("universal.sig");

pub const Error = error{
    /// The object file points outside of itself.
    InvalidObject,
    /// LLVM bitcode, for which there is no reader here.
    UnsupportedBitcode,
};

/// A name in parts: import objects define `__imp_NAME` and, for ARM64EC, other forms of the name,
/// which no file spells out.
pub const Name = struct {
    prefix: []const u8 = "",
    name: []const u8,
    /// Between `name` and `rest`.
    middle: []const u8 = "",
    rest: []const u8 = "",

    pub fn len(n: Name) usize {
        return n.prefix.len + n.name.len + n.middle.len + n.rest.len;
    }

    pub fn write(n: Name, out: *std.Io.Writer) std.Io.Writer.Error!void {
        for ([_][]const u8{ n.prefix, n.name, n.middle, n.rest }) |s| try out.writeAll(s);
    }

    pub fn order(a: Name, b: Name) std.math.Order {
        const n = @min(a.len(), b.len());
        for (0..n) |i| {
            const x = a.at(i);
            const y = b.at(i);
            if (x != y) return if (x < y) .lt else .gt;
        }
        return std.math.order(a.len(), b.len());
    }

    fn at(n: Name, i: usize) u8 {
        var left = i;
        for ([_][]const u8{ n.prefix, n.name, n.middle }) |s| {
            if (left < s.len) return s[left];
            left -= s.len;
        }
        return n.rest[left];
    }
};

pub const Kind = enum { elf, coff, coff_import, macho, macho_universal, wasm, other };

/// What a file is, by its first bytes.
pub fn kindOf(data: []const u8) Error!Kind {
    if (data.len >= 20 and std.mem.startsWith(u8, data, "\x7fELF")) return .elf;
    if (std.mem.startsWith(u8, data, "\x00asm")) return .wasm;
    if (std.mem.startsWith(u8, data, "BC\xc0\xde") or std.mem.startsWith(u8, data, "\xde\xc0\x17\x0b"))
        return error.UnsupportedBitcode;
    if (data.len >= 8) switch (std.mem.readInt(u32, data[0..4], .little)) {
        0xfeedface, 0xfeedfacf, 0xcefaedfe, 0xcffaedfe => return .macho,
        0xbebafeca, 0xbfbafeca => return if (universal.is(data)) .macho_universal else .other,
        else => {},
    };
    if (data.len >= 20) {
        const machine = std.mem.readInt(u16, data[0..2], .little);
        const second = std.mem.readInt(u16, data[2..4], .little);
        if (machine == 0 and second == 0xffff) {
            const version = std.mem.readInt(u16, data[4..6], .little);
            if (version == 0) return .coff_import;
            return if (isBigObject(data)) .coff else .other;
        }
        switch (machine) {
            machine_arm64ec, machine_arm64x => return .coff,
            // x86, x86-64, ARM64, ARM, Thumb, ARM (Windows CE)
            0x014c, 0x8664, 0xaa64, 0x01c4, 0x01c2, 0x01c0 => return .coff,
            // RISC-V and LoongArch, 32 and 64 bits
            0x5032, 0x5064, 0x6232, 0x6264 => return .coff,
            else => {},
        }
    }
    return .other;
}

const machine_arm64 = 0xaa64;
const machine_arm64ec = 0xa641;
const machine_arm64x = 0xa64e;

/// The processor of a COFF or import object (`IMAGE_FILE_MACHINE_*`).
pub fn coffMachine(data: []const u8) ?u16 {
    const at: usize = switch (kindOf(data) catch return null) {
        .coff_import => 6,
        // "Big" objects start with 0 and 0xffff, too.
        .coff => if (data[2] == 0xff and data[3] == 0xff and data[0] == 0) 6 else 0,
        else => return null,
    };
    return std.mem.readInt(u16, data[at..][0..2], .little);
}

/// ARM64EC: ARM64 code that calls and is called like x86-64 code. An archive with such an object
/// has two indexes, one for native ARM64 programs and one for the others.
pub fn isArm64Ec(data: []const u8) bool {
    const machine = coffMachine(data) orelse return false;
    return machine == machine_arm64ec or machine == machine_arm64x;
}

/// Whether the symbols of an object belong into the second index of such an archive.
pub fn isForEcIndex(data: []const u8) bool {
    return (coffMachine(data) orelse return false) != machine_arm64;
}

fn isBigObject(data: []const u8) bool {
    const class_id = "\xc7\xa1\xba\xd1\xee\xba\xa9\x4b\xaf\x20\xfa\xf6\x6a\xa4\xdc\xb8";
    return data.len >= 56 and std.mem.eql(u8, data[12..28], class_id);
}

pub const Iterator = struct {
    data: []const u8,
    kind: Kind,
    endian: std.lang.Endian = .little,
    wide: bool = false,
    big_coff: bool = false,
    /// The next entry, and how many remain; for WebAssembly also the position in the file.
    index: usize = 0,
    count: usize = 0,
    table: usize = 0,
    strings: []const u8 = "",
    pos: usize = 0,
    ec: bool = false,
    slices: ?universal.Iterator = null,

    pub fn init(data: []const u8) Error!Iterator {
        var it: Iterator = .{ .data = data, .kind = try kindOf(data) };
        switch (it.kind) {
            .elf => try it.initElf(),
            .coff => try it.initCoff(),
            .coff_import => {
                it.ec = isArm64Ec(data);
                it.count = if (it.ec) 4 else 2;
            },
            .macho => try it.initMacho(),
            .macho_universal => it.slices = universal.Iterator.init(data) catch return error.InvalidObject,
            .wasm => try it.initWasm(),
            .other => {},
        }
        return it;
    }

    /// The files for the processors one after the other; a name that several define comes again.
    pub fn next(it: *Iterator) Error!?Name {
        if (it.slices == null) return it.nextHere();
        while (true) {
            if (it.kind != .macho_universal) if (try it.nextHere()) |name| return name;
            var slices = it.slices.?;
            const slice = (slices.next() catch return error.InvalidObject) orelse return null;
            if (try kindOf(slice.data) == .macho_universal) return error.InvalidObject;
            it.* = try .init(slice.data);
            it.slices = slices;
        }
    }

    fn nextHere(it: *Iterator) Error!?Name {
        while (it.index < it.count) {
            const found = switch (it.kind) {
                .elf => try it.nextElf(),
                .coff => try it.nextCoff(),
                .coff_import => try it.nextImport(),
                .macho => try it.nextMacho(),
                .wasm => try it.nextWasm(),
                .macho_universal, .other => unreachable,
            };
            if (found) |name| if (name.len() != 0) return name;
        }
        return null;
    }

    fn int(it: *const Iterator, comptime T: type, off: usize) Error!T {
        const bytes = try part(it.data, off, @sizeOf(T));
        return std.mem.readInt(T, bytes[0..@sizeOf(T)], it.endian);
    }

    fn word(it: *const Iterator, off: usize) Error!usize {
        const x = if (it.wide) try it.int(u64, off) else try it.int(u32, off);
        return std.math.cast(usize, x) orelse error.InvalidObject;
    }

    fn string(it: *const Iterator, off: usize) Error![]const u8 {
        if (off >= it.strings.len) return error.InvalidObject;
        const rest = it.strings[off..];
        return rest[0 .. std.mem.indexOfScalar(u8, rest, 0) orelse return error.InvalidObject];
    }

    fn initElf(it: *Iterator) Error!void {
        it.wide = switch (it.data[4]) {
            1 => false,
            2 => true,
            else => return error.InvalidObject,
        };
        it.endian = switch (it.data[5]) {
            1 => .little,
            2 => .big,
            else => return error.InvalidObject,
        };
        const shoff = try it.word(if (it.wide) 40 else 32);
        if (shoff == 0) return;
        const shentsize: usize = try it.int(u16, if (it.wide) 58 else 46);
        var shnum: usize = try it.int(u16, if (it.wide) 60 else 48);
        const h: struct { size: usize, off: usize, len: usize, link: usize } = if (it.wide)
            .{ .size = 64, .off = 24, .len = 32, .link = 40 }
        else
            .{ .size = 40, .off = 16, .len = 20, .link = 24 };
        if (shentsize < h.size or shoff > it.data.len) return error.InvalidObject;
        // Too many sections for 16 bits: the number is in the first header.
        if (shnum == 0) shnum = try it.word(shoff + h.len);
        if (shnum > (it.data.len - shoff) / shentsize) return error.InvalidObject;
        for (0..shnum) |i| {
            const sh = shoff + i * shentsize;
            if (try it.int(u32, sh + 4) != 2) continue; // SHT_SYMTAB
            const link: usize = try it.int(u32, sh + h.link);
            if (link >= shnum) return error.InvalidObject;
            const str = shoff + link * shentsize;
            it.table = try it.word(sh + h.off);
            const symbols = try part(it.data, it.table, try it.word(sh + h.len));
            it.strings = try part(it.data, try it.word(str + h.off), try it.word(str + h.len));
            it.count = symbols.len / @as(usize, if (it.wide) 24 else 16);
            it.index = 1;
            return;
        }
    }

    fn nextElf(it: *Iterator) Error!?Name {
        const at = it.table + it.index * @as(usize, if (it.wide) 24 else 16);
        it.index += 1;
        const info = it.data[at + @as(usize, if (it.wide) 4 else 12)];
        const shndx = try it.int(u16, at + @as(usize, if (it.wide) 6 else 14));
        if (shndx == 0) return null;
        switch (info >> 4) {
            1, 2, 10 => {}, // global, weak, unique
            else => return null,
        }
        switch (info & 0xf) {
            3, 4 => return null, // section, file
            else => {},
        }
        return .{ .name = try it.string(try it.int(u32, at)) };
    }

    fn initCoff(it: *Iterator) Error!void {
        it.big_coff = it.data[2] == 0xff and it.data[3] == 0xff and it.data[0] == 0;
        it.table = try it.int(u32, if (it.big_coff) 48 else 8);
        const count: usize = try it.int(u32, if (it.big_coff) 52 else 12);
        if (it.table == 0 or count == 0) return;
        const symbols = try part(it.data, it.table, try mul(count, it.coffSymbolSize()));
        const strings = it.table + symbols.len;
        // A file without long names may leave the string table out.
        if (it.data.len - strings >= 4)
            it.strings = try part(it.data, strings, try it.int(u32, strings));
        it.count = count;
    }

    fn coffSymbolSize(it: *const Iterator) usize {
        return if (it.big_coff) 20 else 18;
    }

    fn nextCoff(it: *Iterator) Error!?Name {
        const at = it.table + it.index * it.coffSymbolSize();
        const shift: usize = if (it.big_coff) 2 else 0;
        const value = try it.int(u32, at + 8);
        const section: i32 = if (it.big_coff)
            @bitCast(try it.int(u32, at + 12))
        else
            @as(i16, @bitCast(try it.int(u16, at + 12)));
        const class = it.data[at + 16 + shift];
        const aux: usize = it.data[at + 17 + shift];
        it.index += 1 + aux;
        switch (class) {
            // External: defined, absolute, or common (without a section but with a size)
            2 => if ((section == 0 and value == 0) or section < -1) return null,
            // Weak external: an alias of a symbol that must be there defines the name
            105 => if (section == 0) {
                if (aux == 0 or it.index > it.count) return error.InvalidObject;
                if (try it.int(u32, at + it.coffSymbolSize() + 4) != 3) return null;
            },
            else => return null,
        }
        if (try it.int(u32, at) == 0) return .{ .name = try it.string(try it.int(u32, at + 4)) };
        return .{ .name = untilZero(it.data[at..][0..8]) };
    }

    fn nextImport(it: *Iterator) Error!?Name {
        const len: usize = try it.int(u32, 12);
        const strings = try part(it.data, 20, len);
        const name = untilZero(strings);
        if (name.len == strings.len) return error.InvalidObject;
        const i = it.index;
        it.index += 1;
        const is_data = try it.int(u16, 18) & 3 == 1;
        if (!it.ec) {
            if (i == 0) return .{ .prefix = "__imp_", .name = name };
            return if (is_data) null else .{ .name = name };
        }
        if (is_data and i != 0) return null;
        const names = ecNames(name);
        return switch (i) {
            0 => withPrefix("__imp_", names.x86),
            1 => names.x86,
            2 => withPrefix("__imp_aux_", names.x86),
            else => names.ec,
        };
    }

    fn withPrefix(prefix: []const u8, name: Name) Name {
        var n = name;
        n.prefix = prefix;
        return n;
    }

    /// The name of a function as x86-64 code and as ARM64EC code knows it: `f` and `#f`, or for C++
    /// `?f@@YAXXZ` and `?f@@$$hYAXXZ`. The import object has either.
    fn ecNames(name: []const u8) struct { x86: Name, ec: Name } {
        const mark = "$$h";
        if (name.len != 0 and name[0] == '#') return .{ .x86 = .{ .name = name[1..] }, .ec = .{ .name = name } };
        if (name.len == 0 or name[0] != '?') return .{ .x86 = .{ .name = name }, .ec = .{ .prefix = "#", .name = name } };
        if (std.mem.indexOf(u8, name, mark)) |at| return .{
            .x86 = .{ .name = name[0..at], .rest = name[at + mark.len ..] },
            .ec = .{ .name = name },
        };
        // The mark stands behind the qualified name, which ends in two `@`; of three the first
        // belongs to an operator or a template.
        const two = std.mem.indexOf(u8, name, "@@");
        const at = if (two != null and !std.mem.startsWith(u8, name[two.?..], "@@@"))
            two.? + 2
        else if (std.mem.indexOfScalar(u8, name, '@')) |one| one + 1 else name.len;
        return .{
            .x86 = .{ .name = name },
            .ec = .{ .name = name[0..at], .middle = mark, .rest = name[at..] },
        };
    }

    fn initMacho(it: *Iterator) Error!void {
        it.wide = it.data[0] == 0xcf or it.data[3] == 0xcf;
        it.endian = if (it.data[3] == 0xfe) .little else .big;
        const commands: usize = try it.int(u32, 16);
        var at: usize = if (it.wide) 32 else 28;
        for (0..commands) |_| {
            const command = try it.int(u32, at);
            const size: usize = try it.int(u32, at + 4);
            if (size < 8) return error.InvalidObject;
            if (command == 2) { // LC_SYMTAB
                const count: usize = try it.int(u32, at + 12);
                it.table = try it.int(u32, at + 8);
                _ = try part(it.data, it.table, try mul(count, it.nlistSize()));
                it.strings = try part(it.data, try it.int(u32, at + 16), try it.int(u32, at + 20));
                it.count = count;
                return;
            }
            at += size;
        }
    }

    fn nlistSize(it: *const Iterator) usize {
        return if (it.wide) 16 else 12;
    }

    fn nextMacho(it: *Iterator) Error!?Name {
        const at = it.table + it.index * it.nlistSize();
        it.index += 1;
        const kind = it.data[at + 4];
        if (kind & 0xe0 != 0 or kind & 1 == 0) return null; // debugging entry, or local
        if (kind & 0x0e == 0 and try it.word(at + 8) == 0) return null; // undefined; else common
        return .{ .name = try it.string(try it.int(u32, at)) };
    }

    fn initWasm(it: *Iterator) Error!void {
        it.pos = 8;
        while (it.pos < it.data.len) {
            const id = it.data[it.pos];
            it.pos += 1;
            const size = try it.leb();
            const start = it.pos;
            _ = try part(it.data, start, size);
            if (id == 0) {
                const name_len = try it.leb();
                const name = try part(it.data, it.pos, name_len);
                it.pos += name_len;
                if (std.mem.eql(u8, name, "linking")) {
                    _ = try it.leb(); // version
                    while (it.pos < start + size) {
                        const kind = it.data[it.pos];
                        it.pos += 1;
                        const len = try it.leb();
                        _ = try part(it.data, it.pos, len);
                        if (kind == 8) { // the symbol table
                            it.count = try it.leb();
                            return;
                        }
                        it.pos += len;
                    }
                    return;
                }
            }
            it.pos = start + size;
        }
    }

    fn leb(it: *Iterator) Error!usize {
        var x: u64 = 0;
        var shift: u6 = 0;
        while (true) {
            if (it.pos >= it.data.len or shift > 28) return error.InvalidObject;
            const b = it.data[it.pos];
            it.pos += 1;
            x |= @as(u64, b & 0x7f) << shift;
            if (b & 0x80 == 0) break;
            shift += 7;
        }
        if (x > std.math.maxInt(u32)) return error.InvalidObject;
        return @intCast(x);
    }

    fn nextWasm(it: *Iterator) Error!?Name {
        it.index += 1;
        if (it.pos >= it.data.len) return error.InvalidObject;
        const kind = it.data[it.pos];
        it.pos += 1;
        const flags = try it.leb();
        const undefined_symbol = flags & 0x10 != 0;
        const explicit_name = flags & 0x40 != 0;
        var name: []const u8 = "";
        switch (kind) {
            0, 2, 4, 5 => { // function, global, tag, table
                _ = try it.leb();
                if (!undefined_symbol or explicit_name) name = try it.wasmString();
            },
            1 => { // data
                name = try it.wasmString();
                if (!undefined_symbol) for (0..3) |_| {
                    _ = try it.leb();
                };
            },
            3 => _ = try it.leb(), // section
            else => return error.InvalidObject,
        }
        if (undefined_symbol or flags & 3 == 2) return null;
        return .{ .name = name };
    }

    fn wasmString(it: *Iterator) Error![]const u8 {
        const len = try it.leb();
        const s = try part(it.data, it.pos, len);
        it.pos += len;
        return s;
    }
};

fn part(data: []const u8, off: usize, len: usize) Error![]const u8 {
    if (off > data.len or len > data.len - off) return error.InvalidObject;
    return data[off..][0..len];
}

fn mul(a: usize, b: usize) Error!usize {
    return std.math.mul(usize, a, b) catch error.InvalidObject;
}

fn untilZero(s: []const u8) []const u8 {
    return s[0 .. std.mem.indexOfScalar(u8, s, 0) orelse s.len];
}

fn expectNames(data: []const u8, names: []const []const u8) !void {
    var it: Iterator = try .init(data);
    var buf: [64]u8 = undefined;
    for (names) |expected| {
        const name = (try it.next()) orelse return error.TestExpectedEqual;
        var out: std.Io.Writer = .fixed(&buf);
        try name.write(&out);
        try std.testing.expect(std.mem.eql(u8, expected, out.buffered()));
        try std.testing.expectEqual(expected.len, name.len());
    }
    try std.testing.expect(try it.next() == null);
    // No file cut short is read past its end.
    for (0..data.len) |n| {
        var cut = Iterator.init(data[0..n]) catch continue;
        while (cut.next() catch null) |_| {}
    }
}

fn putInts(buf: []u8, off: usize, comptime T: type, values: []const T) void {
    for (values, 0..) |v, i| std.mem.writeInt(T, buf[off + i * @sizeOf(T) ..][0..@sizeOf(T)], v, .little);
}

test "ELF symbols" {
    var f: [64 + 4 * 24 + 16 + 3 * 64]u8 = @splat(0);
    @memcpy(f[0..7], "\x7fELF\x02\x01\x01");
    const strings = 64 + 4 * 24;
    const headers = strings + 16;
    putInts(&f, 40, u64, &.{headers});
    putInts(&f, 58, u16, &.{ 64, 3, 0 });
    @memcpy(f[strings..][0..14], "\x00loc\x00main\x00puts");
    // local, defined, undefined
    const syms = [_]struct { u32, u8, u16 }{ .{ 0, 0, 0 }, .{ 1, 0x02, 1 }, .{ 5, 0x12, 1 }, .{ 10, 0x10, 0 } };
    for (syms, 0..) |s, i| {
        putInts(&f, 64 + i * 24, u32, &.{s[0]});
        f[64 + i * 24 + 4] = s[1];
        putInts(&f, 64 + i * 24 + 6, u16, &.{s[2]});
    }
    putInts(&f, headers + 64 + 4, u32, &.{2});
    putInts(&f, headers + 64 + 24, u64, &.{ 64, 4 * 24 });
    putInts(&f, headers + 64 + 40, u32, &.{2});
    putInts(&f, headers + 128 + 4, u32, &.{3});
    putInts(&f, headers + 128 + 24, u64, &.{ strings, 16 });
    try expectNames(&f, &.{"main"});
}

test "COFF symbols" {
    var f: [20 + 6 * 18 + 4 + 18]u8 = @splat(0);
    putInts(&f, 0, u16, &.{0x8664});
    putInts(&f, 8, u32, &.{ 20, 6 });
    const S = struct { []const u8, u32, u16, u8, u8 };
    const syms = [_]?S{
        .{ "short", 0, 1, 2, 0 }, .{ "undef", 0, 0, 2, 0 }, .{ "common", 8, 0, 2, 0 },
        .{ "", 0, 1, 2, 0 },      .{ "weak", 0, 0, 105, 1 }, null,
    };
    for (syms, 0..) |entry, i| {
        const at = 20 + i * 18;
        const s = entry orelse {
            putInts(&f, at, u32, &.{ 0, 3 });
            continue;
        };
        @memcpy(f[at..][0..s[0].len], s[0]);
        if (s[0].len == 0) putInts(&f, at, u32, &.{ 0, 4 });
        putInts(&f, at + 8, u32, &.{s[1]});
        putInts(&f, at + 12, u16, &.{s[2]});
        f[at + 16] = s[3];
        f[at + 17] = s[4];
    }
    putInts(&f, 20 + 6 * 18, u32, &.{22});
    @memcpy(f[20 + 6 * 18 + 4 ..][0..17], "a_long_symbol_nam");
    try expectNames(&f, &.{ "short", "common", "a_long_symbol_nam", "weak" });
}

test "import objects" {
    const names = "Sleep\x00KERNEL32.dll\x00";
    var f: [20 + names.len]u8 = @splat(0);
    putInts(&f, 0, u16, &.{ 0, 0xffff, 0, 0x8664 });
    putInts(&f, 12, u32, &.{names.len});
    putInts(&f, 18, u16, &.{1 << 2});
    @memcpy(f[20..], names);
    try expectNames(&f, &.{ "__imp_Sleep", "Sleep" });
    putInts(&f, 18, u16, &.{(1 << 2) | 1});
    try expectNames(&f, &.{"__imp_Sleep"});
    putInts(&f, 6, u16, &.{0xa641});
    try expectNames(&f, &.{"__imp_Sleep"});
    putInts(&f, 18, u16, &.{1 << 2});
    try expectNames(&f, &.{ "__imp_Sleep", "Sleep", "__imp_aux_Sleep", "#Sleep" });
    try std.testing.expect(isArm64Ec(&f) and isForEcIndex(&f));
}

test "ARM64EC names of C++" {
    const names = "?f@@YAXXZ\x00a.dll\x00";
    var f: [20 + names.len]u8 = @splat(0);
    putInts(&f, 0, u16, &.{ 0, 0xffff, 0, 0xa641 });
    putInts(&f, 12, u32, &.{names.len});
    putInts(&f, 18, u16, &.{1 << 2});
    @memcpy(f[20..], names);
    try expectNames(&f, &.{ "__imp_?f@@YAXXZ", "?f@@YAXXZ", "__imp_aux_?f@@YAXXZ", "?f@@$$hYAXXZ" });
}

test "Mach-O symbols" {
    var f: [32 + 24 + 3 * 16 + 16]u8 = @splat(0);
    putInts(&f, 0, u32, &.{ 0xfeedfacf, 0x0100000c, 0, 1, 1, 24, 0, 0, 2, 24, 56, 3, 56 + 48, 16 });
    @memcpy(f[56 + 48 ..][0..15], "\x00_main\x00_puts\x00_x");
    const syms = [_]struct { u32, u8 }{ .{ 1, 0x0f }, .{ 7, 0x01 }, .{ 13, 0x0e } };
    for (syms, 0..) |s, i| {
        putInts(&f, 56 + i * 16, u32, &.{s[0]});
        f[56 + i * 16 + 4] = s[1];
    }
    try expectNames(&f, &.{"_main"});

    // The same file twice, for two processors.
    var fat: [8 + 2 * 20 + f.len]u8 = @splat(0);
    for ([_]u32{ 0xcafebabe, 2, 7, 3, 48, f.len, 0, 12, 0, 48, f.len, 0 }, 0..) |x, i|
        std.mem.writeInt(u32, fat[4 * i ..][0..4], x, .big);
    @memcpy(fat[48..], &f);
    try expectNames(&fat, &.{ "_main", "_main" });
}

test "WebAssembly symbols" {
    const f = "\x00asm\x01\x00\x00\x00" ++
        "\x00\x21\x07linking\x02" ++ "\x08\x16\x04" ++
        "\x00\x00\x00\x01f" ++ // a function
        "\x00\x10\x01" ++ // an imported one
        "\x01\x01\x02dw\x00\x00\x04" ++ // weak data
        "\x00\x02\x02\x01l"; // a local function
    try expectNames(f, &.{ "f", "dw" });
}

test "files that are no objects" {
    try expectNames("hello", &.{});
    try expectNames("", &.{});
    try std.testing.expectError(error.UnsupportedBitcode, Iterator.init("BC\xc0\xde"));
}
