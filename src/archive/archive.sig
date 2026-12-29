//! Static libraries: reading and writing `ar` archives without an allocator.
//!
//! Formats: GNU (`/`, `//`, and `/SYM64/` above 4 GiB), GNU thin, BSD and Darwin (`#1/N` names and
//! `__.SYMDEF`), and COFF with both linker members, and a third for ARM64EC. `Reader` goes over the members of any of them;
//! `Writer` writes one, given the members and the symbols each one defines (see `symbols`).
//!
//! Also here: `elf_stub`, shared objects that only have symbols, to link against a C library.

const std = @import("std");

pub const symbols = @import("symbols.sig");
pub const elf_stub = @import("elf_stub.sig");
pub const universal = @import("universal.sig");

pub const magic = "!<arch>\n";
pub const magic_thin = "!<thin>\n";
pub const header_len = 60;

pub const Format = enum { gnu, bsd, darwin, coff };

pub const Error = error{
    /// Not an archive, or a header that makes no sense.
    InvalidArchive,
    /// A member of another archive inside of a thin one.
    UnsupportedNestedThin,
};

/// A member as it is in a file.
pub const Member = struct {
    name: []const u8,
    date: u64,
    uid: u32,
    gid: u32,
    mode: u32,
    size: u64,
    /// Empty when `external`.
    data: []const u8,
    /// The bytes are in the file `name`, relative to the directory of the (thin) archive.
    external: bool,
    /// Where its header is in the archive, as the index refers to it.
    offset: u64,
};

pub const Reader = struct {
    bytes: []const u8,
    pos: usize,
    thin: bool,
    format: Format,
    long_names: []const u8,
    /// The first index, if there is one.
    index: ?Index,
    /// The symbols for ARM64EC programs, if the archive keeps them apart.
    ec_index: ?Index,

    pub fn init(bytes: []const u8) Error!Reader {
        const thin = std.mem.startsWith(u8, bytes, magic_thin);
        if (!thin and !std.mem.startsWith(u8, bytes, magic)) return error.InvalidArchive;
        var r: Reader = .{
            .bytes = bytes,
            .pos = magic.len,
            .thin = thin,
            .format = .gnu,
            .long_names = "",
            .index = null,
            .ec_index = null,
        };
        var probe = r;
        r.format = try probe.detect();
        r.index = probe.index;
        r.ec_index = probe.ec_index;
        r.long_names = probe.long_names;
        return r;
    }

    fn detect(r: *Reader) Error!Format {
        var linker_members: usize = 0;
        var second: []const u8 = "";
        while (try r.entry()) |e| switch (e.kind) {
            .index => {
                if (r.index == null) r.index = .{ .table = e.data, .kind = .gnu };
                linker_members += 1;
                if (linker_members == 2) second = e.data;
            },
            .index64 => if (r.index == null) {
                r.index = .{ .table = e.data, .kind = .gnu64 };
            },
            .symdef, .symdef64 => {
                r.index = .{ .table = e.data, .kind = if (e.kind == .symdef) .bsd else .bsd64 };
                // The other BSDs have used the GNU format for a long time.
                return .darwin;
            },
            .names => r.long_names = e.data,
            .ec_index => {
                if (second.len < 4) return error.InvalidArchive;
                const n = std.mem.readInt(u32, second[0..4], .little);
                if (n > (second.len - 4) / 4) return error.InvalidArchive;
                r.ec_index = .{ .table = e.data, .kind = .ec, .members = second[4..][0 .. 4 * n] };
            },
            .other_index => {},
            .member => {
                if (linker_members > 1) return .coff;
                return if (e.bsd_name) .bsd else .gnu;
            },
        };
        return if (linker_members > 1) .coff else .gnu;
    }

    /// The next member that is a file; the index and the table of names are passed over.
    pub fn next(r: *Reader) Error!?Member {
        while (try r.entry()) |e| switch (e.kind) {
            .names => r.long_names = e.data,
            .member => return .{
                .name = e.name,
                .date = e.date,
                .uid = e.uid,
                .gid = e.gid,
                .mode = e.mode,
                .size = e.size,
                .data = e.data,
                .external = r.thin,
                .offset = e.offset,
            },
            else => {},
        };
        return null;
    }

    const Entry = struct {
        kind: enum { index, index64, symdef, symdef64, ec_index, other_index, names, member },
        bsd_name: bool = false,
        name: []const u8 = "",
        date: u64,
        uid: u32,
        gid: u32,
        mode: u32,
        size: u64,
        data: []const u8 = "",
        offset: u64,
    };

    fn entry(r: *Reader) Error!?Entry {
        if (r.pos >= r.bytes.len) return null;
        // Some writers pad the end with a line break.
        if (r.bytes.len - r.pos < header_len) {
            if (std.mem.trim(u8, r.bytes[r.pos..], "\n\x00").len == 0) return null;
            return error.InvalidArchive;
        }
        const h = r.bytes[r.pos..][0..header_len];
        if (h[58] != '`' or h[59] != '\n') return error.InvalidArchive;
        const raw = std.mem.trimEnd(u8, h[0..16], " ");
        var e: Entry = .{
            .kind = .member,
            .date = try number(u64, h[16..28], 10),
            .uid = try number(u32, h[28..34], 10),
            .gid = try number(u32, h[34..40], 10),
            .mode = try number(u32, h[40..48], 8),
            .size = try number(u64, h[48..58], 10),
            .offset = r.pos,
        };
        if (std.mem.eql(u8, raw, "/")) {
            e.kind = .index;
        } else if (std.mem.eql(u8, raw, "//")) {
            e.kind = .names;
        } else if (std.mem.eql(u8, raw, "/SYM64/")) {
            e.kind = .index64;
        } else if (std.mem.eql(u8, raw, ec_symbols)) {
            e.kind = .ec_index;
        } else if (raw.len > 2 and raw[0] == '/' and raw[1] == '<') {
            e.kind = .other_index; // /<HYBRIDMAP>/, /<XFGHASHMAP>/
        }
        const start = r.pos + header_len;
        if (e.kind == .member and r.thin) {
            e.name = try r.fileName(raw);
            r.pos = start;
            return e;
        }
        const left = r.bytes.len - start;
        if (e.size > left) return error.InvalidArchive;
        e.data = r.bytes[start..][0..@intCast(e.size)];
        r.pos = @min(r.bytes.len, start + e.data.len + e.data.len % 2);
        if (e.kind != .member) return e;

        if (std.mem.startsWith(u8, raw, "#1/")) {
            const len = try number(usize, raw[3..], 10);
            if (len > e.data.len) return error.InvalidArchive;
            e.name = std.mem.trimEnd(u8, e.data[0..len], "\x00");
            e.data = e.data[len..];
            e.size = e.data.len;
            e.bsd_name = true;
        } else {
            e.name = try r.fileName(raw);
            e.bsd_name = raw.len != 0 and raw[raw.len - 1] != '/' and raw[0] != '/';
        }
        if (std.mem.eql(u8, e.name, "__.SYMDEF") or std.mem.eql(u8, e.name, "__.SYMDEF SORTED"))
            e.kind = .symdef;
        if (std.mem.eql(u8, e.name, "__.SYMDEF_64") or std.mem.eql(u8, e.name, "__.SYMDEF_64 SORTED"))
            e.kind = .symdef64;
        return e;
    }

    fn fileName(r: *const Reader, raw: []const u8) Error![]const u8 {
        if (raw.len == 0) return error.InvalidArchive;
        if (raw[0] == '/') {
            if (std.mem.indexOfScalar(u8, raw, ':') != null) return error.UnsupportedNestedThin;
            const off = try number(usize, raw[1..], 10);
            if (raw.len == 1 or off >= r.long_names.len) return error.InvalidArchive;
            const rest = r.long_names[off..];
            const end = std.mem.indexOfAny(u8, rest, "\n\x00") orelse rest.len;
            const name = rest[0..end];
            return if (std.mem.endsWith(u8, name, "/")) name[0 .. name.len - 1] else name;
        }
        return raw[0 .. std.mem.indexOfScalar(u8, raw, '/') orelse raw.len];
    }
};

/// A blank field is 0.
fn number(comptime T: type, field: []const u8, base: u8) Error!T {
    const digits = std.mem.trim(u8, field, " ");
    if (digits.len == 0) return 0;
    var x: T = 0;
    for (digits) |c| {
        if (c < '0' or c >= '0' + base) return error.InvalidArchive;
        x = std.math.mul(T, x, base) catch return error.InvalidArchive;
        x = std.math.add(T, x, c - '0') catch return error.InvalidArchive;
    }
    return x;
}

const ec_symbols = "/<ECSYMBOLS>/";

/// The symbols of an archive and the members that define them.
pub const Index = struct {
    table: []const u8,
    kind: enum { gnu, gnu64, bsd, bsd64, ec },
    /// `ec`: the offsets of the members, which the table refers to by number.
    members: []const u8 = "",
    i: usize = 0,
    strings_pos: usize = 0,

    pub const Entry = struct {
        name: []const u8,
        /// `Member.offset`
        offset: u64,
    };

    pub fn next(x: *Index) Error!?Entry {
        const wide = x.kind == .gnu64 or x.kind == .bsd64;
        const word: usize = if (wide) 8 else 4;
        const n = try x.int(0);
        switch (x.kind) {
            .gnu, .gnu64 => {
                if (x.i >= n) return null;
                if (n > x.table.len / word - 1) return error.InvalidArchive;
                if (x.i == 0) x.strings_pos = @intCast((n + 1) * word);
                const offset = try x.int((x.i + 1) * word);
                const name = try stringAt(x.table, x.strings_pos);
                x.strings_pos += name.len + 1;
                x.i += 1;
                return .{ .name = name, .offset = offset };
            },
            .bsd, .bsd64 => {
                if (x.i >= n / (2 * word)) return null;
                if (n > x.table.len - word) return error.InvalidArchive;
                const at = word + x.i * 2 * word;
                const strings: usize = @intCast(2 * word + n);
                const name_off = try x.int(at);
                if (strings > x.table.len or name_off >= x.table.len - strings) return error.InvalidArchive;
                const name = try stringAt(x.table, strings + @as(usize, @intCast(name_off)));
                x.i += 1;
                return .{ .name = name, .offset = try x.int(at + word) };
            },
            .ec => {
                if (x.i >= n) return null;
                if (n > (x.table.len - 4) / 2) return error.InvalidArchive;
                if (x.i == 0) x.strings_pos = @intCast(4 + 2 * n);
                const number_of = std.mem.readInt(u16, x.table[4 + 2 * x.i ..][0..2], .little);
                if (number_of == 0 or number_of > x.members.len / 4) return error.InvalidArchive;
                const name = try stringAt(x.table, x.strings_pos);
                x.strings_pos += name.len + 1;
                x.i += 1;
                return .{
                    .name = name,
                    .offset = std.mem.readInt(u32, x.members[4 * (@as(usize, number_of) - 1) ..][0..4], .little),
                };
            },
        }
    }

    fn int(x: *const Index, off: usize) Error!u64 {
        const wide = x.kind == .gnu64 or x.kind == .bsd64;
        const len: usize = if (wide) 8 else 4;
        if (off > x.table.len or x.table.len - off < len) return error.InvalidArchive;
        const endian: std.lang.Endian = if (x.kind == .gnu or x.kind == .gnu64) .big else .little;
        return if (wide)
            std.mem.readInt(u64, x.table[off..][0..8], endian)
        else
            std.mem.readInt(u32, x.table[off..][0..4], endian);
    }

    fn stringAt(table: []const u8, off: usize) Error![]const u8 {
        if (off >= table.len) return error.InvalidArchive;
        const rest = table[off..];
        return rest[0 .. std.mem.indexOfScalar(u8, rest, 0) orelse return error.InvalidArchive];
    }
};

/// A member to write.
pub const Input = struct {
    /// In a thin archive the path from the archive's directory, otherwise a file name.
    name: []const u8,
    /// 0 for the same archive from the same input, whoever makes it whenever.
    date: u64 = 0,
    uid: u32 = 0,
    gid: u32 = 0,
    mode: u32 = 0o644,
    /// In a thin archive only its length counts.
    data: []const u8,
};

pub const Symbol = struct {
    name: symbols.Name,
    member: u32,
    /// For the index of ARM64EC programs (only COFF): `symbols.isForEcIndex`, in an archive with a
    /// member for which `symbols.isArm64Ec` holds.
    ec: bool = false,
};

pub const Options = struct {
    format: Format,
    thin: bool = false,
    /// Write the index even without symbols: linkers for Darwin and Windows want one, and GNU ld
    /// refuses a library of object files without it.
    index: bool = true,
};

pub const PlanError = error{
    /// COFF counts members in 16 bits.
    TooManyMembers,
    /// COFF and BSD archives have 32-bit offsets; a member may have ten digits.
    TooLarge,
    /// `offsets` or `order` is too short.
    NoSpaceLeft,
    /// Only GNU archives can be thin.
    ThinUnsupported,
    /// A line break or a zero in a name, or no name at all.
    InvalidName,
};

pub const Writer = struct {
    options: Options,
    members: []const Input,
    symbols: []const Symbol,
    /// Offset of every member's header.
    offsets: []const u64,
    /// The symbols the index has, in its order.
    order: []const u32,
    /// The same for ARM64EC programs.
    ec_order: []const u32,
    wide: bool,
    first_size: u64,
    second_size: u64,
    ec_size: u64,
    names_size: u64,
    total: u64,

    /// `offsets` needs an element for each member, `order` one for each symbol. The writer keeps
    /// both, and the other slices.
    pub fn init(
        options: Options,
        members: []const Input,
        defined: []const Symbol,
        offsets: []u64,
        order: []u32,
    ) PlanError!Writer {
        const coff = options.format == .coff;
        if (options.thin and options.format != .gnu) return error.ThinUnsupported;
        if (offsets.len < members.len or order.len < defined.len) return error.NoSpaceLeft;
        if (coff and members.len > std.math.maxInt(u16)) return error.TooManyMembers;
        if (defined.len > std.math.maxInt(u32) or members.len > std.math.maxInt(u32)) return error.TooLarge;
        for (members) |m| {
            if (m.name.len == 0 or std.mem.indexOfAny(u8, m.name, "\n\x00") != null) return error.InvalidName;
            if (m.data.len > 9_999_999_000) return error.TooLarge;
        }

        var used: []const u32 = &.{};
        var used_ec: []const u32 = &.{};
        if (options.index) {
            // From the front, and those for ARM64EC from the back.
            var n: usize = 0;
            var ec_start = defined.len;
            for (defined, 0..) |s, i| {
                if (s.ec and coff) {
                    ec_start -= 1;
                    order[ec_start] = @intCast(i);
                } else {
                    order[n] = @intCast(i);
                    n += 1;
                }
            }
            used = order[0..n];
            if (coff) {
                used = sorted(order[0..n], defined);
                used_ec = sorted(order[ec_start..defined.len], defined);
            }
        }

        var w: Writer = .{
            .options = options,
            .members = members,
            .symbols = defined,
            .offsets = offsets[0..members.len],
            .order = used,
            .ec_order = used_ec,
            .wide = false,
            .first_size = 0,
            .second_size = 0,
            .ec_size = 0,
            .names_size = 0,
            .total = 0,
        };
        w.place(offsets);
        if (w.total > std.math.maxInt(u32)) switch (options.format) {
            .coff => return error.TooLarge,
            .gnu, .darwin, .bsd => {
                w.wide = true;
                w.place(offsets);
            },
        };
        return w;
    }

    /// COFF's second linker member is sorted, for binary search; a name has one entry, of the first
    /// member that defines it.
    fn sorted(order: []u32, defined: []const Symbol) []const u32 {
        std.mem.sortUnstable(u32, order, defined, lessThan);
        var n: usize = 0;
        for (0..order.len) |i| {
            if (n != 0 and defined[order[i]].name.order(defined[order[n - 1]].name) == .eq) continue;
            order[n] = order[i];
            n += 1;
        }
        return order[0..n];
    }

    fn lessThan(defined: []const Symbol, a: u32, b: u32) bool {
        return switch (defined[a].name.order(defined[b].name)) {
            .lt => true,
            .gt => false,
            .eq => defined[a].member < defined[b].member or
                (defined[a].member == defined[b].member and a < b),
        };
    }

    fn bsdLike(w: *const Writer) bool {
        return w.options.format == .bsd or w.options.format == .darwin;
    }

    fn place(w: *Writer, offsets: []u64) void {
        const word: u64 = if (w.wide) 8 else 4;
        const n: u64 = w.order.len;
        var strings: u64 = 0;
        for (w.order) |i| strings += w.symbols[i].name.len() + 1;
        var pos: u64 = magic.len;
        if (w.options.index) {
            w.first_size = if (w.bsdLike())
                std.mem.alignForward(u64, 2 * word + 2 * n * word + strings, 8)
            else
                std.mem.alignForward(u64, word + n * word + strings, if (w.wide) 8 else 2);
            pos += header_len + w.first_size;
            if (w.bsdLike()) pos += bsdNameLen(pos - w.first_size, w.symdefName());
            if (w.options.format == .coff) {
                w.second_size = std.mem.alignForward(u64, 8 + 4 * @as(u64, w.members.len) + 2 * n + strings, 2);
                pos += header_len + w.second_size;
            }
        }
        w.names_size = 0;
        for (w.members) |m| {
            if (w.isLong(m.name)) w.names_size += w.longLen(m.name);
        }
        w.names_size = std.mem.alignForward(u64, w.names_size, 2);
        if (w.names_size != 0) pos += header_len + w.names_size;
        if (w.ec_order.len != 0) {
            w.ec_size = 4 + 2 * @as(u64, w.ec_order.len);
            for (w.ec_order) |i| w.ec_size += w.symbols[i].name.len() + 1;
            w.ec_size = std.mem.alignForward(u64, w.ec_size, 2);
            pos += header_len + w.ec_size;
        }
        for (w.members, offsets[0..w.members.len]) |m, *offset| {
            offset.* = pos;
            pos += header_len;
            if (w.options.thin) continue;
            if (w.bsdLike()) pos += bsdNameLen(pos, m.name);
            pos = std.mem.alignForward(u64, pos + w.paddedSize(m), 2);
        }
        w.total = pos;
    }

    fn symdefName(w: *const Writer) []const u8 {
        return if (w.wide) "__.SYMDEF_64" else "__.SYMDEF";
    }

    fn isLong(w: *const Writer, name: []const u8) bool {
        if (w.bsdLike()) return false;
        return w.options.thin or name.len > 15 or std.mem.indexOfScalar(u8, name, '/') != null;
    }

    fn longLen(w: *const Writer, name: []const u8) u64 {
        return name.len + @as(u64, if (w.options.format == .coff) 1 else 2);
    }

    /// BSD names stand before the data, filled up so that the data is aligned. `pos` is where the
    /// name starts.
    fn bsdNameLen(pos: u64, name: []const u8) u64 {
        return std.mem.alignForward(u64, pos + name.len, 8) - pos;
    }

    /// Darwin's linker wants the members' sizes to be multiples of 8.
    fn paddedSize(w: *const Writer, m: Input) u64 {
        const alignment: u64 = if (w.options.format == .darwin) 8 else 1;
        return std.mem.alignForward(u64, m.data.len, alignment);
    }

    pub fn write(w: *const Writer, out: *std.Io.Writer) std.Io.Writer.Error!void {
        const word: u64 = if (w.wide) 8 else 4;
        const n: u64 = w.order.len;
        const coff = w.options.format == .coff;
        try out.writeAll(if (w.options.thin) magic_thin else magic);
        if (w.options.index) if (w.bsdLike()) {
            const name = w.symdefName();
            const name_len = bsdNameLen(magic.len + header_len, name);
            var strings: u64 = 0;
            for (w.order) |i| strings += w.symbols[i].name.len() + 1;
            try bsdHeader(out, name_len, 0, 0, 0, 0, w.first_size);
            try out.writeAll(name);
            try out.splatByteAll(0, @intCast(name_len - name.len));
            try w.wordLittle(out, 2 * n * word);
            var at: u64 = 0;
            for (w.order) |i| {
                try w.wordLittle(out, at);
                try w.wordLittle(out, w.offsets[w.symbols[i].member]);
                at += w.symbols[i].name.len() + 1;
            }
            try w.wordLittle(out, strings);
            try w.names(out, w.order);
            try out.splatByteAll(0, @intCast(w.first_size - (2 * word + 2 * n * word + strings)));
        } else {
            var written = word + n * word;
            try header(out, if (w.wide) "/SYM64/" else "/", 0, 0, 0, 0, w.first_size);
            try w.wordBig(out, n);
            for (w.order) |i| {
                try w.wordBig(out, w.offsets[w.symbols[i].member]);
                written += w.symbols[i].name.len() + 1;
            }
            try w.names(out, w.order);
            try out.splatByteAll(0, @intCast(w.first_size - written));
            if (coff) {
                written = written - 4 * n - 4 + 8 + 4 * @as(u64, w.members.len) + 2 * n;
                try header(out, "/", 0, 0, 0, 0, w.second_size);
                try out.writeInt(u32, @intCast(w.members.len), .little);
                for (w.offsets) |offset| try out.writeInt(u32, @intCast(offset), .little);
                try out.writeInt(u32, @intCast(n), .little);
                for (w.order) |i| try out.writeInt(u16, @intCast(w.symbols[i].member + 1), .little);
                try w.names(out, w.order);
                try out.splatByteAll(0, @intCast(w.second_size - written));
            }
        };
        if (w.names_size != 0) {
            try field(out, "//", 48);
            try decimal(out, w.names_size, 10);
            try out.writeAll("`\n");
            var written: u64 = 0;
            for (w.members) |m| {
                if (!w.isLong(m.name)) continue;
                try out.writeAll(m.name);
                try out.writeAll(if (coff) "\x00" else "/\n");
                written += w.longLen(m.name);
            }
            try out.splatByteAll('\n', @intCast(w.names_size - written));
        }
        if (w.ec_order.len != 0) {
            try header(out, ec_symbols, 0, 0, 0, 0, w.ec_size);
            try out.writeInt(u32, @intCast(w.ec_order.len), .little);
            var written: u64 = 4 + 2 * @as(u64, w.ec_order.len);
            for (w.ec_order) |i| {
                try out.writeInt(u16, @intCast(w.symbols[i].member + 1), .little);
                written += w.symbols[i].name.len() + 1;
            }
            try w.names(out, w.ec_order);
            try out.splatByteAll(0, @intCast(w.ec_size - written));
        }
        var long: u64 = 0;
        for (w.members, w.offsets) |m, offset| {
            const size = w.paddedSize(m);
            if (w.bsdLike()) {
                const name_len = bsdNameLen(offset + header_len, m.name);
                try bsdHeader(out, name_len, m.date, m.uid, m.gid, m.mode, size);
                try out.writeAll(m.name);
                try out.splatByteAll(0, @intCast(name_len - m.name.len));
            } else {
                var buf: [16]u8 = undefined;
                var name: []const u8 = undefined;
                if (w.isLong(m.name)) {
                    buf[0] = '/';
                    name = buf[0 .. 1 + digits10(long, buf[1..]).len];
                    long += w.longLen(m.name);
                } else {
                    @memcpy(buf[0..m.name.len], m.name);
                    buf[m.name.len] = '/';
                    name = buf[0 .. m.name.len + 1];
                }
                try header(out, name, m.date, m.uid, m.gid, m.mode, size);
            }
            if (w.options.thin) continue;
            try out.writeAll(m.data);
            try out.splatByteAll('\n', @intCast(size - m.data.len + size % 2));
        }
    }

    fn names(w: *const Writer, out: *std.Io.Writer, order: []const u32) std.Io.Writer.Error!void {
        for (order) |i| {
            try w.symbols[i].name.write(out);
            try out.writeByte(0);
        }
    }

    fn wordBig(w: *const Writer, out: *std.Io.Writer, x: u64) std.Io.Writer.Error!void {
        if (w.wide) try out.writeInt(u64, x, .big) else try out.writeInt(u32, @intCast(x), .big);
    }

    fn wordLittle(w: *const Writer, out: *std.Io.Writer, x: u64) std.Io.Writer.Error!void {
        if (w.wide) try out.writeInt(u64, x, .little) else try out.writeInt(u32, @intCast(x), .little);
    }
};

fn header(out: *std.Io.Writer, name: []const u8, date: u64, uid: u32, gid: u32, mode: u32, size: u64) std.Io.Writer.Error!void {
    try field(out, name, 16);
    // What does not fit is of no use to anyone; it must not move the other fields.
    try decimal(out, @min(date, 999_999_999_999), 12);
    try decimal(out, uid % 1_000_000, 6);
    try decimal(out, gid % 1_000_000, 6);
    try octal(out, mode & 0o77777777, 8);
    try decimal(out, size, 10);
    try out.writeAll("`\n");
}

fn bsdHeader(out: *std.Io.Writer, name_len: u64, date: u64, uid: u32, gid: u32, mode: u32, size: u64) std.Io.Writer.Error!void {
    var buf: [16]u8 = undefined;
    @memcpy(buf[0..3], "#1/");
    const digits = digits10(name_len, buf[3..]);
    try header(out, buf[0 .. 3 + digits.len], date, uid, gid, mode, name_len + size);
}

fn field(out: *std.Io.Writer, s: []const u8, width: usize) std.Io.Writer.Error!void {
    try out.writeAll(s);
    try out.splatByteAll(' ', width - s.len);
}

fn decimal(out: *std.Io.Writer, x: u64, width: usize) std.Io.Writer.Error!void {
    var buf: [20]u8 = undefined;
    try field(out, digits10(x, &buf), width);
}

fn octal(out: *std.Io.Writer, x: u32, width: usize) std.Io.Writer.Error!void {
    var buf: [11]u8 = undefined;
    var i: usize = buf.len;
    var rest = x;
    while (true) {
        i -= 1;
        buf[i] = '0' + @as(u8, @intCast(rest % 8));
        rest /= 8;
        if (rest == 0) break;
    }
    try field(out, buf[i..], width);
}

/// Writes `x` to the start of `buf`.
fn digits10(x: u64, buf: []u8) []const u8 {
    var len: usize = 1;
    var rest = x / 10;
    while (rest != 0) : (rest /= 10) len += 1;
    rest = x;
    var i = len;
    while (i != 0) {
        i -= 1;
        buf[i] = '0' + @as(u8, @intCast(rest % 10));
        rest /= 10;
    }
    return buf[0..len];
}

test {
    _ = symbols;
    _ = elf_stub;
    _ = universal;
}

const test_members = [_]Input{
    .{ .name = "a.o", .data = "first", .date = 12, .uid = 1000, .gid = 100, .mode = 0o755 },
    .{ .name = "a_name_with_many_letters.o", .data = "the second" },
    .{ .name = "fifteen_chars.o", .data = "" },
    .{ .name = "another_name_with_many_letters.o", .data = "x" },
};
const test_symbols = [_]Symbol{
    .{ .name = .{ .name = "main" }, .member = 0 },
    .{ .name = .{ .prefix = "__imp_", .name = "f" }, .member = 1 },
    .{ .name = .{ .name = "f" }, .member = 1 },
    .{ .name = .{ .name = "f" }, .member = 3 },
    .{ .name = .{ .name = "z" }, .member = 3 },
};

fn testWrite(options: Options, wide: bool, buf: []u8) ![]const u8 {
    var offsets: [test_members.len]u64 = undefined;
    var order: [test_symbols.len]u32 = undefined;
    var w: Writer = try .init(options, &test_members, &test_symbols, &offsets, &order);
    if (wide) {
        w.wide = true;
        w.place(&offsets);
    }
    var out: std.Io.Writer = .fixed(buf);
    try w.write(&out);
    try std.testing.expectEqual(w.total, out.buffered().len);
    return out.buffered();
}

test "every format reads back" {
    var buf: [2048]u8 = undefined;
    for ([_]Format{ .gnu, .bsd, .darwin, .coff }) |format| for ([_]bool{ false, true }) |thin| for ([_]bool{ false, true }) |wide| {
        if (thin and format != .gnu) {
            try std.testing.expectError(error.ThinUnsupported, testWrite(.{ .format = format, .thin = true }, false, &buf));
            continue;
        }
        if (wide and format == .coff) continue;
        const file = try testWrite(.{ .format = format, .thin = thin }, wide, &buf);
        var r: Reader = try .init(file);
        try std.testing.expect(r.thin == thin);
        var offsets: [test_members.len]u64 = undefined;
        for (test_members, &offsets) |expected, *offset| {
            const m = (try r.next()).?;
            try std.testing.expect(std.mem.eql(u8, expected.name, m.name));
            try std.testing.expectEqual(expected.date, m.date);
            try std.testing.expectEqual(expected.mode, m.mode);
            try std.testing.expectEqual(expected.uid, m.uid);
            if (thin) {
                try std.testing.expect(m.external and m.size == expected.data.len);
            } else if (format == .darwin) {
                try std.testing.expect(std.mem.startsWith(u8, m.data, expected.data) and m.data.len % 8 == 0);
                try std.testing.expect((@intFromPtr(m.data.ptr) - @intFromPtr(file.ptr)) % 8 == 0);
            } else {
                try std.testing.expect(std.mem.eql(u8, expected.data, m.data));
            }
            offset.* = m.offset;
        }
        try std.testing.expect(try r.next() == null);

        var index = r.index.?;
        const sorted = [_]usize{ 1, 2, 0, 4 };
        const plain = [_]usize{ 0, 1, 2, 3, 4 };
        for (if (format == .coff) @as([]const usize, &sorted) else &plain) |i| {
            const e = (try index.next()).?;
            const s = test_symbols[i];
            try std.testing.expect(std.mem.endsWith(u8, e.name, s.name.name) and e.name.len == s.name.len());
            try std.testing.expectEqual(offsets[s.member], e.offset);
        }
        try std.testing.expect(try index.next() == null);
        // Cut short, it is refused or shorter, never read past its end.
        for (0..file.len) |n| {
            var cut = Reader.init(file[0..n]) catch continue;
            while (cut.next() catch null) |_| {}
            if (cut.index) |*x| while (x.next() catch null) |_| {};
        }
    };
}

test "the bytes of a small GNU archive" {
    const members = [_]Input{.{ .name = "a.o", .data = "abc" }};
    const defined = [_]Symbol{.{ .name = .{ .name = "main" }, .member = 0 }};
    var offsets: [1]u64 = undefined;
    var order: [1]u32 = undefined;
    const w: Writer = try .init(.{ .format = .gnu }, &members, &defined, &offsets, &order);
    var buf: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try w.write(&out);
    const expected = "!<arch>\n" ++
        "/               0           0     0     0       14        `\n" ++
        "\x00\x00\x00\x01\x00\x00\x00\x52main\x00\x00" ++
        "a.o/            0           0     0     644     3         `\n" ++ "abc\n";
    try std.testing.expect(std.mem.eql(u8, expected, out.buffered()));
}

test "the second linker member of COFF" {
    var buf: [2048]u8 = undefined;
    const file = try testWrite(.{ .format = .coff }, false, &buf);
    const first_size: usize = 4 + 4 * 4 + "__imp_f".len + 1 + 2 + 5 + 2;
    const at = magic.len + header_len + std.mem.alignForward(usize, first_size, 2) + header_len;
    try std.testing.expectEqual(@as(u32, 4), std.mem.readInt(u32, file[at..][0..4], .little));
    const symbols_at = at + 4 + 4 * 4;
    try std.testing.expectEqual(@as(u32, 4), std.mem.readInt(u32, file[symbols_at..][0..4], .little));
    // __imp_f, f, main, z: members counted from 1
    for ([_]u16{ 2, 2, 1, 4 }, 0..) |member, i|
        try std.testing.expectEqual(member, std.mem.readInt(u16, file[symbols_at + 4 + 2 * i ..][0..2], .little));
    try std.testing.expect(std.mem.startsWith(u8, file[symbols_at + 12 ..], "__imp_f\x00f\x00main\x00z\x00"));
}

test "an archive for ARM64 and ARM64EC" {
    const members = [_]Input{ .{ .name = "a.o", .data = "native" }, .{ .name = "b.o", .data = "ec" } };
    const defined = [_]Symbol{
        .{ .name = .{ .name = "f" }, .member = 0 },
        .{ .name = .{ .name = "f" }, .member = 1, .ec = true },
        .{ .name = .{ .prefix = "#", .name = "f" }, .member = 1, .ec = true },
    };
    var offsets: [2]u64 = undefined;
    var order: [3]u32 = undefined;
    const w: Writer = try .init(.{ .format = .coff }, &members, &defined, &offsets, &order);
    var buf: [1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try w.write(&out);
    try std.testing.expectEqual(w.total, out.buffered().len);
    var r: Reader = try .init(out.buffered());
    var index = r.index.?;
    try std.testing.expectEqual(offsets[0], (try index.next()).?.offset);
    try std.testing.expect(try index.next() == null);
    var ec = r.ec_index.?;
    for ([_][]const u8{ "#f", "f" }) |name| {
        const e = (try ec.next()).?;
        try std.testing.expect(std.mem.eql(u8, name, e.name));
        try std.testing.expectEqual(offsets[1], e.offset);
    }
    try std.testing.expect(try ec.next() == null);
    try std.testing.expect(std.mem.eql(u8, "native", (try r.next()).?.data));
}

test "archives that are none" {
    try std.testing.expectError(error.InvalidArchive, Reader.init("hello"));
    try std.testing.expectError(error.InvalidArchive, Reader.init(magic ++ "short"));
    var r: Reader = try .init(magic);
    try std.testing.expect(try r.next() == null);
}
