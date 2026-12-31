//! PDB files: what Windows debuggers read about a program, without an allocator.
//!
//! `cv` writes the records about symbols, types and lines. `Table` keeps types and `Names` paths,
//! each once. `merge` takes the records of object files that other compilers made. When everything
//! is there, `Program.layout` says how large the file is and `Program.write` writes it, from
//! front to back.
//!
//! All memory is the caller's. A table that is full answers `error.NoSpace`; `fits` says so before,
//! and `grow` moves the table to larger memory.
//!
//! See `docs/PDB.md` for the streams. A front end that prints assembly fills a `model.Model`, from
//! which `codeview` makes the sections of an object file, and `dwarf` those of other systems.

const std = @import("std");
pub const cv = @import("cv.sig");
pub const msf = @import("msf.sig");
pub const hash = @import("hash.sig");
pub const types = @import("types.sig");
pub const names = @import("names.sig");
pub const gsi = @import("gsi.sig");
pub const merge = @import("merge.sig");
// Debug information of C and C++ as assembly text, of which `dwarf` is that of the other systems.
pub const model = @import("model.sig");
pub const codeview = @import("codeview.sig");
pub const dwarf = @import("dwarf.sig");

pub const Table = types.Table;
pub const Names = names.Names;

/// Part of a section that is one module's.
pub const Contribution = struct {
    /// From 1.
    section: u16,
    offset: u32,
    size: u32,
    characteristics: u32,
    module: u16,

    pub fn before(_: void, a: Contribution, b: Contribution) bool {
        if (a.section != b.section) return a.section < b.section;
        if (a.offset != b.offset) return a.offset < b.offset;
        return a.size < b.size;
    }

    fn write(c: Contribution, w: *msf.Stream) msf.Error!void {
        try w.u16_(c.section);
        try w.u16_(0);
        try w.u32_(c.offset);
        try w.u32_(c.size);
        try w.u32_(c.characteristics);
        try w.u16_(c.module);
        try w.u16_(0);
        try w.u32_(0);
        try w.u32_(0);
    }
    const none: Contribution = .{ .section = 0xffff, .offset = 0, .size = 0, .characteristics = 0, .module = 0xffff };
};

/// An object file as the debugger knows it.
pub const Module = struct {
    name: []const u8,
    /// The file it came from: the object or the library.
    object: []const u8,
    /// Symbol records whose scopes are linked with `cv.linkScopes(…, module_symbols_at, …)`.
    symbols: []const u8 = &.{},
    /// C13 subsections.
    lines: []const u8 = &.{},
    /// The paths of its sources, as offsets in `Program.names`.
    files: []const u32 = &.{},
};
/// Where a module's symbols start in its stream. Offsets of symbols count from the stream's start.
pub const module_symbols_at = 4;

/// The start of the image's debug directory data that names the PDB. The path and a zero follow.
pub fn rsds(guid: [16]u8, age: u32) [24]u8 {
    var x: [24]u8 = undefined;
    x[0..4].* = "RSDS".*;
    x[4..20].* = guid;
    cv.put(u32, &x, 20, age);
    return x;
}

const S = struct {
    // The first five have fixed numbers.
    const old_directory = 0;
    const info = 1;
    const tpi = 2;
    const dbi = 3;
    const ipi = 4;
    const names = 5;
    const tpi_hash = 6;
    const ipi_hash = 7;
    const globals = 8;
    const publics = 9;
    const symbols = 10;
    const sections = 11;
    const link_info = 12;
    const first_module = 13;
};

pub const Program = struct {
    cpu: cv.Cpu,
    /// The same as in the image.
    guid: [16]u8,
    age: u32 = 1,
    /// A time stamp, or anything that changes with the program.
    signature: u32,
    types: *const Table,
    ids: *const Table,
    names: *const Names,
    modules: []const Module,
    /// In the order of `Contribution.before`.
    contributions: []const Contribution,
    /// The section headers of the image, 40 bytes each.
    section_headers: []const [40]u8,
    /// The records that the two indexes list: S_PROCREF, S_GDATA32, S_UDT, S_PUB32 ...
    symbols: []const u8,
    globals: gsi.Index,
    publics: gsi.Index,

    pub const Error = msf.Error;

    pub fn streams(p: *const Program) usize {
        return S.first_module + p.modules.len;
    }

    /// `sizes` and `firsts`: room for `streams` numbers. The layout keeps pointing at them.
    pub fn layout(p: *const Program, sizes: []u32, firsts: []u32) Error!msf.Layout {
        const n = p.streams();
        if (sizes.len < n) return error.NoSpace;
        if (n >= msf.no_stream) return error.TooLarge;
        sizes[S.old_directory] = 0;
        sizes[S.info] = info_size;
        sizes[S.tpi] = try size32(p.types.streamSize());
        sizes[S.dbi] = try size32(p.dbi().total());
        sizes[S.ipi] = try size32(p.ids.streamSize());
        sizes[S.names] = try size32(p.names.streamSize());
        sizes[S.tpi_hash] = try size32(p.types.hashStreamSize());
        sizes[S.ipi_hash] = try size32(p.ids.hashStreamSize());
        sizes[S.globals] = try size32(p.globals.size());
        sizes[S.publics] = try size32(gsi.publicsSize(&p.publics));
        sizes[S.symbols] = try size32(p.symbols.len);
        sizes[S.sections] = try size32(40 * @as(u64, p.section_headers.len));
        sizes[S.link_info] = 0;
        for (p.modules, sizes[S.first_module..n]) |m, *size| {
            if (m.symbols.len % 4 != 0 or m.lines.len % 4 != 0) return error.Internal;
            size.* = try size32(module_symbols_at + @as(u64, m.symbols.len) + m.lines.len + 4);
        }
        return msf.plan(sizes[0..n], firsts);
    }

    /// Writes `l.fileSize()` bytes, from the first to the last. `scratch`: one number per entry of
    /// `publics`, and at least one per module.
    pub fn write(p: *const Program, l: *const msf.Layout, to: *std.Io.Writer, scratch: []u32) Error!void {
        if (scratch.len < p.modules.len) return error.NoSpace;
        var f: msf.File = try .init(l, to);
        var w = try f.stream(S.old_directory);
        try w.done();
        w = try f.stream(S.info);
        try p.writeInfo(&w);
        w = try f.stream(S.tpi);
        try p.types.write(&w, S.tpi_hash);
        w = try f.stream(S.dbi);
        try p.writeDbi(&w, scratch[0..p.modules.len]);
        w = try f.stream(S.ipi);
        try p.ids.write(&w, S.ipi_hash);
        w = try f.stream(S.names);
        try p.names.write(&w);
        w = try f.stream(S.tpi_hash);
        try p.types.writeHashes(&w);
        w = try f.stream(S.ipi_hash);
        try p.ids.writeHashes(&w);
        w = try f.stream(S.globals);
        try p.globals.write(&w);
        try w.done();
        w = try f.stream(S.publics);
        try gsi.writePublics(&p.publics, p.symbols, @intCast(p.section_headers.len), scratch, &w);
        w = try f.stream(S.symbols);
        try w.bytes(p.symbols);
        try w.done();
        w = try f.stream(S.sections);
        for (p.section_headers) |*h| try w.bytes(h);
        try w.done();
        w = try f.stream(S.link_info);
        try w.done();
        for (p.modules, 0..) |m, i| {
            w = try f.stream(S.first_module + i);
            try w.u32_(4); // the kind of symbols
            try w.bytes(m.symbols);
            try w.bytes(m.lines);
            try w.u32_(0); // references to globals
            try w.done();
        }
        try f.finish();
    }

    // ── The info stream: the PDB's identity and the streams with names ──

    const named = [_]struct { []const u8, u32 }{ .{ "/LinkInfo", S.link_info }, .{ "/names", S.names } };
    const named_bytes = named[0][0].len + named[1][0].len + 2;
    const named_buckets = 8;
    const info_size = 28 + 4 + named_bytes + 4 * 4 + 4 + 8 * named.len + 4 + 4;

    fn writeInfo(p: *const Program, w: *msf.Stream) Error!void {
        try w.u32_(20000404);
        try w.u32_(p.signature);
        try w.u32_(p.age);
        try w.bytes(&p.guid);

        try w.u32_(named_bytes);
        for (named) |x| try w.str(x[0]);
        var table: [named_buckets]?[2]u32 = @splat(null);
        var offset: u32 = 0;
        for (named) |x| {
            var at = @as(u16, @truncate(hash.string(x[0]))) % named_buckets;
            while (table[at] != null) at = (at + 1) % named_buckets;
            table[at] = .{ offset, x[1] };
            offset += @intCast(x[0].len + 1);
        }
        try w.u32_(named.len);
        try w.u32_(named_buckets);
        try w.u32_(1); // words: which buckets are used
        var used: u32 = 0;
        for (table, 0..) |x, i| used |= @as(u32, @intFromBool(x != null)) << @intCast(i);
        try w.u32_(used);
        try w.u32_(0); // words: which are deleted
        for (table) |x| if (x) |pair| for (pair) |v| try w.u32_(v);
        try w.u32_(0);
        try w.u32_(20140508); // there is an IPI stream
        try w.done();
    }

    // ── The DBI stream: modules, what is whose, sections and source files ──

    const Dbi = struct {
        modules: u64,
        contributions: u64,
        section_map: u64,
        files: u64,

        const ec = 28;
        const header = 64;
        const debug_streams = 22;

        fn total(d: Dbi) u64 {
            return header + d.modules + d.contributions + d.section_map + d.files + ec + debug_streams;
        }
    };
    fn dbi(p: *const Program) Dbi {
        var d: Dbi = .{
            .modules = 0,
            .contributions = 4 + 28 * @as(u64, p.contributions.len),
            .section_map = 4 + 20 * (@as(u64, p.section_headers.len) + 1),
            .files = 0,
        };
        for (p.modules) |m| {
            d.modules += pad4(64 + shorter(m.name).len + 1 + shorter(m.object).len + 1);
            d.files += 4 * @as(u64, m.files.len);
        }
        d.files += 4 + 4 * @as(u64, p.modules.len) + pad4(p.names.n);
        return d;
    }
    /// The reader in std takes names of up to 1024 bytes. The end tells more than the start.
    fn shorter(name: []const u8) []const u8 {
        const x = std.mem.sliceTo(name, 0);
        return x[x.len - @min(x.len, 1000) ..];
    }

    fn writeDbi(p: *const Program, w: *msf.Stream, firsts: []u32) Error!void {
        const d = p.dbi();
        try w.u32_(0xffff_ffff);
        try w.u32_(19990903);
        try w.u32_(p.age);
        try w.u16_(S.globals);
        try w.u16_(0x8000 | (14 << 8) | 11); // the version of a linker, new form
        try w.u16_(S.publics);
        try w.u16_(0);
        try w.u16_(S.symbols);
        try w.u16_(0);
        try w.u32_(@intCast(d.modules));
        try w.u32_(@intCast(d.contributions));
        try w.u32_(@intCast(d.section_map));
        try w.u32_(@intCast(d.files));
        try w.u32_(0); // type servers
        try w.u32_(0);
        try w.u32_(Dbi.debug_streams);
        try w.u32_(Dbi.ec);
        try w.u16_(0);
        try w.u16_(p.cpu.machine());
        try w.u32_(0);

        // The first contribution of each module.
        const nothing = 0xffff_ffff;
        @memset(firsts, nothing);
        for (p.contributions, 0..) |c, i| {
            if (c.module < firsts.len and firsts[c.module] == nothing) firsts[c.module] = @intCast(i);
        }
        for (p.modules, 0..) |m, i| {
            try w.u32_(0);
            var first: Contribution = if (firsts[i] == nothing) .none else p.contributions[firsts[i]];
            first.module = @intCast(i);
            try first.write(w);
            try w.u16_(0);
            try w.u16_(@intCast(S.first_module + i));
            try w.u32_(@intCast(module_symbols_at + m.symbols.len));
            try w.u32_(0); // old lines
            try w.u32_(@intCast(m.lines.len));
            try w.u16_(@intCast(@min(m.files.len, 0xffff)));
            try w.u16_(0);
            try w.u32_(0);
            try w.u32_(0);
            try w.u32_(0);
            try w.str(shorter(m.name));
            try w.str(shorter(m.object));
            try w.alignZero(4);
        }

        try w.u32_(0xeffe_0000 + 19970605);
        for (p.contributions) |c| try c.write(w);

        const sections: u16 = @intCast(p.section_headers.len);
        try w.u16_(sections + 1);
        try w.u16_(sections + 1);
        for (p.section_headers, 1..) |*h, number| {
            const c = cv.get(u32, h, 36);
            var flags: u16 = 0x108; // 32-bit addresses, a selector
            if (c & 0x4000_0000 != 0) flags |= 1; // read
            if (c & 0x8000_0000 != 0) flags |= 2; // write
            if (c & 0x2000_0000 != 0) flags |= 4; // execute
            try sectionMap(w, flags, @intCast(number), cv.get(u32, h, 8));
        }
        try sectionMap(w, 0x208, sections + 1, 0xffff_ffff); // absolute addresses

        // Counts are 16 bits; readers add up those of the modules.
        try w.u16_(@intCast(p.modules.len));
        var all: u64 = 0;
        for (p.modules) |m| all += m.files.len;
        try w.u16_(@truncate(all));
        all = 0;
        for (p.modules) |m| {
            try w.u16_(@truncate(all));
            all += m.files.len;
        }
        for (p.modules) |m| try w.u16_(@intCast(@min(m.files.len, 0xffff)));
        for (p.modules) |m| for (m.files) |x| try w.u32_(x);
        try w.bytes(p.names.bytes[0..p.names.n]);
        try w.alignZero(4);

        // Strings of edit and continue: only the empty one.
        try w.u32_(0xeffe_effe);
        try w.u32_(1);
        try w.u32_(4);
        try w.u32_(0);
        try w.u32_(1);
        try w.u32_(0);
        try w.u32_(0);

        const debug_streams: [Dbi.debug_streams / 2]u16 = .{
            msf.no_stream, msf.no_stream, msf.no_stream, msf.no_stream, msf.no_stream,
            S.sections,    msf.no_stream, msf.no_stream, msf.no_stream, msf.no_stream,
            msf.no_stream,
        };
        for (debug_streams) |x| try w.u16_(x);
        try w.done();
    }
    fn sectionMap(w: *msf.Stream, flags: u16, frame: u16, len: u32) Error!void {
        try w.u16_(flags);
        try w.u16_(0);
        try w.u16_(0);
        try w.u16_(frame);
        try w.u16_(0xffff);
        try w.u16_(0xffff);
        try w.u32_(0);
        try w.u32_(len);
    }
};

fn pad4(x: u64) u64 {
    return (x + 3) & ~@as(u64, 3);
}
fn size32(x: u64) msf.Error!u32 {
    return if (x >= 0xffff_ffff) error.TooLarge else @intCast(x);
}

test {
    _ = cv;
    _ = msf;
    _ = hash;
    _ = types;
    _ = names;
    _ = gsi;
    _ = merge;
    _ = model;
    _ = codeview;
    _ = dwarf;
    _ = @import("testing.sig");
}
