//! The tensors of a checkpoint on disk: a folder of safetensors files (with
//! or without an index) or a GGUF file (whole or split). Only headers are
//! kept in memory; tensor bytes are read in pieces when asked for.
const std = @import("std");
const db = @import("db_file");
const quantize = @import("quantize.sig");
const storage = @import("storage.sig");
const json = @import("json_view.sig");
const gguf = @import("gguf_header.sig");
const partial = @import("partial_file.sig");
const small = @import("small_formats.sig");

pub const max_dims = 6;
pub const max_files = 1024;
/// Largest safetensors header the format allows.
const max_st_header = 100 << 20;

pub const Error = error{
    NoModelFiles,
    MissingFile,
    MissingTensor,
    DuplicateTensor,
    BadSafetensors,
    BadIndexFile,
    TooManyFiles,
    BadSplitSet,
    FileReadFailed,
} || storage.Error || gguf.ReadError;

pub const Tensor = struct {
    name: []const u8,
    file: u32,
    /// Null for kinds this code cannot turn into numbers (U8, BOOL, ...).
    type: ?quantize.Type,
    kind: []const u8,
    /// Slowest dimension first, as in safetensors.
    shape: [max_dims]u64 = @splat(1),
    n_dims: u8,
    offset: u64,
    bytes: u64,
    /// 1 + the place in `Catalog.packs`: the file holds codes and scales, and
    /// what is read are the numbers they stand for, as F32.
    pack: u32 = 0,

    pub fn cols(t: *const Tensor) u64 {
        return if (t.n_dims == 0) 1 else t.shape[t.n_dims - 1];
    }
    pub fn count(t: *const Tensor) u64 {
        var n: u64 = 1;
        for (t.shape[0..t.n_dims]) |d| n *= d;
        return n;
    }
    pub fn rows(t: *const Tensor) u64 {
        const c = t.cols();
        return if (c == 0) 0 else t.count() / c;
    }
    pub fn dims(t: *const Tensor) []const u64 {
        return t.shape[0..t.n_dims];
    }
};

/// A matrix in 8 or 4 bits.
const Pack = struct { row: small.Row, codes: Tensor, scales: Tensor, global: f32 };

pub const Catalog = struct {
    files: []db.File = &.{},
    file_sizes: []u64 = &.{},
    file_names: [][]const u8 = &.{},
    tensors: []Tensor = &.{},
    slots: []u32 = &.{},
    packs: []Pack = &.{},
    /// Header of the (first) GGUF file; null for safetensors.
    gguf: ?gguf.Header = null,
    /// What went wrong with which file or tensor, for the message.
    trouble: []const u8 = "",

    pub fn close(c: *Catalog) void {
        for (c.files) |*f| f.close();
        c.files = &.{};
    }
    pub fn find(c: *const Catalog, name: []const u8) ?u32 {
        if (c.slots.len == 0) return null;
        var i: usize = @truncate(std.hash.Wyhash.hash(0, name));
        while (true) : (i += 1) {
            const s = c.slots[i & (c.slots.len - 1)];
            if (s == 0) return null;
            if (std.mem.eql(u8, c.tensors[s - 1].name, name)) return s - 1;
        }
    }
    fn index(c: *Catalog, space: *storage.Storage) Error!void {
        const n = std.math.ceilPowerOfTwo(usize, c.tensors.len * 2 + 2) catch return error.WorkspaceFull;
        c.slots = try space.take(u32, n);
        @memset(c.slots, 0);
        for (c.tensors, 0..) |t, k| {
            var i: usize = @truncate(std.hash.Wyhash.hash(0, t.name));
            while (c.slots[i & (n - 1)] != 0) : (i += 1) {
                if (std.mem.eql(u8, c.tensors[c.slots[i & (n - 1)] - 1].name, t.name)) {
                    c.trouble = t.name;
                    return error.DuplicateTensor;
                }
            }
            c.slots[i & (n - 1)] = @intCast(k + 1);
        }
    }
    /// Reads `out.len` bytes of a tensor's data.
    pub fn read(c: *Catalog, tensor: u32, from: u64, out: []u8) error{FileReadFailed}!void {
        const t = &c.tensors[tensor];
        if (t.pack != 0) return c.unpacked(t, from, out);
        return c.plain(t, from, out);
    }
    fn plain(c: *Catalog, t: *const Tensor, from: u64, out: []u8) error{FileReadFailed}!void {
        if (from > t.bytes or out.len > t.bytes - from) return error.FileReadFailed;
        const got = partial.readAll(&c.files[t.file], t.offset + from, out) catch return error.FileReadFailed;
        if (got != out.len) return error.FileReadFailed;
    }
    fn unpacked(c: *Catalog, t: *const Tensor, from: u64, out: []u8) error{FileReadFailed}!void {
        if (from > t.bytes or out.len > t.bytes - from or from % 4 != 0 or out.len % 4 != 0) return error.FileReadFailed;
        const p = &c.packs[t.pack - 1];
        const wide = t.cols();
        // Every kind has whole groups and whole bytes in so many.
        const least = 256;
        const most = 4096;
        var codes: [most + 4]u8 = undefined;
        var scales: [4 * most / 16]u8 = undefined;
        var numbers: [most]f32 = undefined;
        var done: usize = 0;
        while (done < out.len) {
            const at = (from + done) / 4;
            const row = at / wide;
            const in_row = at % wide;
            const first = in_row - in_row % least;
            const n: usize = @intCast(@min(most, wide - first));
            const how = p.row.kind.codes();
            const code_bytes: usize = @intCast(how.rowBytes(n));
            const scale_bytes = p.row.scaleBytes(n);
            try c.plain(&p.codes, row * how.rowBytes(wide) + how.rowBytes(first), codes[0..code_bytes]);
            const each: u64 = switch (p.row.kind.group() orelse 1) {
                0 => 0,
                1 => row * p.row.scaleBytes(1),
                else => row * p.row.scaleBytes(@intCast(wide)) + if (first == 0) 0 else p.row.scaleBytes(@intCast(first)),
            };
            try c.plain(&p.scales, each, scales[0..scale_bytes]);
            p.row.decode(codes[0..code_bytes], scales[0..scale_bytes], p.global, numbers[0..n]) catch return error.FileReadFailed;
            const skip: usize = @intCast(in_row - first);
            const part = std.mem.sliceAsBytes(numbers[skip..n]);
            const now: usize = @min(part.len, out.len - done);
            @memcpy(out[done..][0..now], part[0..now]);
            done += now;
        }
    }

    /// The files hold matrices of this kind: from now on each is one tensor
    /// of plain numbers, and its scales are no tensors any more.
    pub fn unpack(c: *Catalog, kind: small.Kind, space: *storage.Storage) Error!void {
        const all = try space.take(Tensor, c.tensors.len);
        const packs = try space.take(Pack, c.tensors.len);
        var n: usize = 0;
        var many: u32 = 0;
        const with = kind.codesEnd();
        next: for (c.tensors) |*t| {
            for ([_][]const u8{ ".weight_scale", ".weight_shape", ".weight_global_scale", ".input_scale", ".input_global_scale", ".weight_zero_point", ".input_zero_point" }) |end| if (std.mem.endsWith(u8, t.name, end)) continue :next;
            const dot = std.mem.lastIndexOfScalar(u8, t.name, '.') orelse 0;
            const module = t.name[0..dot];
            all[n] = t.*;
            n += 1;
            if (dot == 0 or !std.mem.eql(u8, t.name[dot + 1 ..], with)) continue;
            const mark = space.mark();
            const scales = c.find(try space.print("{s}.weight_scale", .{module})) orelse {
                space.release(mark);
                if (std.mem.eql(u8, with, "weight")) continue;
                c.trouble = t.name;
                return error.BadSafetensors;
            };
            const s = c.tensors[scales];
            const whole = c.find(try space.print("{s}.weight_global_scale", .{module}));
            space.release(mark);
            c.trouble = t.name;
            if (t.n_dims != 2 or !std.mem.eql(u8, t.kind, kind.codes().dtype()) or c.find(t.name) == null) return error.BadSafetensors;
            var p: Pack = .{ .row = .{ .kind = kind }, .codes = t.*, .scales = s, .global = 1 };
            switch (kind.scales()) {
                .number => p.row.number = switch (s.type orelse return error.BadSafetensors) {
                    .f32, .f16, .bf16 => |x| x,
                    else => return error.BadSafetensors,
                },
                .fp8 => {
                    if (!std.mem.eql(u8, s.kind, "F8_E4M3")) return error.BadSafetensors;
                    const g = whole orelse return error.BadSafetensors;
                    if (c.tensors[g].type != .f32 or c.tensors[g].count() != 1) return error.BadSafetensors;
                    var number: [4]u8 = undefined;
                    try c.plain(&c.tensors[g], 0, &number);
                    p.global = @bitCast(std.mem.readInt(u32, &number, .little));
                    if (!(p.global > 0) or !std.math.isFinite(p.global)) return error.BadSafetensors;
                },
                .power => if (!std.mem.eql(u8, s.kind, "U8")) return error.BadSafetensors,
            }
            const group = kind.group() orelse 1;
            // The scales say how long a row is: packed codes may have a rest.
            const wide = if (group > 1) std.math.mul(u64, s.cols(), group) catch return error.BadSafetensors else t.shape[1];
            const rows = t.shape[0];
            if (wide == 0 or kind.codes().width(wide) != t.shape[1] or s.count() != (if (group > 1) std.math.mul(u64, rows, s.cols()) catch return error.BadSafetensors else if (group == 0) 1 else rows)) return error.BadSafetensors;
            packs[many] = p;
            many += 1;
            const out = &all[n - 1];
            out.name = if (std.mem.eql(u8, with, "weight")) t.name else try space.print("{s}.weight", .{module});
            out.type = .f32;
            out.kind = "F32";
            out.shape[1] = wide;
            out.bytes = std.math.mul(u64, rows, wide * 4) catch return error.BadSafetensors;
            out.pack = many;
        }
        c.tensors = all[0..n];
        c.packs = packs[0..many];
        try c.index(space);
        c.trouble = "";
    }

    fn prepare(c: *Catalog, count: usize, space: *storage.Storage) Error!void {
        const files = try space.take(db.File, count);
        @memset(files, .{});
        c.files = files;
        c.file_sizes = try space.take(u64, count);
        c.file_names = try space.take([]const u8, count);
        @memset(c.file_names, "");
    }
    fn openFile(c: *Catalog, i: usize, path: []const u8) Error!void {
        c.trouble = path;
        c.file_names[i] = path;
        c.files[i] = db.File.openReadShared(path) catch return error.MissingFile;
        c.file_sizes[i] = c.files[i].length() catch return error.FileReadFailed;
    }

    /// Opens every safetensors file of a model folder.
    pub fn openFolder(c: *Catalog, folder: []const u8, space: *storage.Storage) Error!void {
        c.* = .{};
        errdefer c.close();
        const index_path = try space.print("{s}/model.safetensors.index.json", .{folder});
        const whole = try space.print("{s}/model.safetensors", .{folder});
        if (!partial.exists(index_path)) {
            if (!partial.exists(whole)) {
                c.trouble = folder;
                return error.NoModelFiles;
            }
            return c.openList(&.{whole}, space);
        }
        c.trouble = index_path;
        const text = readText(index_path, space) catch |err| return if (err == error.WorkspaceFull) error.WorkspaceFull else error.BadIndexFile;
        const map = (json.Value.parse(text) orelse return error.BadIndexFile).get("weight_map") orelse return error.BadIndexFile;
        const names = try space.take([]const u8, max_files);
        var n: usize = 0;
        var it = map.members();
        next: while (it.next()) |m| {
            const file = m.value.word() orelse return error.BadIndexFile;
            for (names[0..n]) |have| if (std.mem.eql(u8, have, file)) continue :next;
            // The index may only name files beside itself.
            if (file.len == 0 or std.mem.indexOfAny(u8, file, "/\\:") != null) return error.BadIndexFile;
            if (n == max_files) return error.TooManyFiles;
            names[n] = file;
            n += 1;
        }
        if (n == 0) return error.BadIndexFile;
        for (names[0..n]) |*p| p.* = try space.print("{s}/{s}", .{ folder, p.* });
        try c.openList(names[0..n], space);
        it = map.members();
        while (it.next()) |m| {
            const name = if (std.mem.indexOfScalar(u8, m.key, '\\') == null) m.key else (json.Value{ .raw = (m.key.ptr - 1)[0 .. m.key.len + 2] }).str(space) catch |err| return if (err == error.WorkspaceFull) error.WorkspaceFull else error.BadSafetensors;
            if (c.find(name) == null) {
                c.trouble = name;
                return error.MissingTensor;
            }
        }
    }

    /// Opens one or more safetensors files as one set of tensors.
    pub fn openList(c: *Catalog, paths: []const []const u8, space: *storage.Storage) Error!void {
        c.* = .{};
        errdefer c.close();
        try c.prepare(paths.len, space);
        const headers = try space.take([]const u8, paths.len);
        var total: usize = 0;
        for (paths, 0..) |path, i| {
            try c.openFile(i, path);
            var size_bytes: [8]u8 = undefined;
            const got = partial.readAll(&c.files[i], 0, &size_bytes) catch return error.FileReadFailed;
            const size = std.mem.readInt(u64, &size_bytes, .little);
            if (got != 8 or size < 2 or size > max_st_header or size > c.file_sizes[i] - 8) return error.BadSafetensors;
            const text = try space.take(u8, @intCast(size));
            if ((partial.readAll(&c.files[i], 8, text) catch return error.FileReadFailed) != text.len) return error.FileReadFailed;
            headers[i] = text;
            var it = (json.Value.parse(text) orelse return error.BadSafetensors).members();
            while (it.next()) |_| total += 1;
        }
        const all = try space.take(Tensor, total);
        var n: usize = 0;
        for (paths, headers, 0..) |path, text, i| {
            c.trouble = path;
            const data = 8 + @as(u64, text.len);
            var held: u64 = 0;
            var it = json.Value.parse(text).?.members();
            while (it.next()) |m| {
                if (std.mem.eql(u8, m.key, "__metadata__")) continue;
                all[n] = try readEntry(m, @intCast(i), space);
                const t = &all[n];
                if (t.offset > c.file_sizes[i] - data or t.bytes > c.file_sizes[i] - data - t.offset) return error.BadSafetensors;
                t.offset += data;
                held += t.bytes;
                n += 1;
            }
            if (held != c.file_sizes[i] - data) return error.BadSafetensors;
        }
        c.tensors = all[0..n];
        try c.index(space);
        c.trouble = "";
    }

    fn readEntry(m: json.Members.Member, file: u32, space: *storage.Storage) Error!Tensor {
        const kind = (m.value.get("dtype") orelse return error.BadSafetensors).word() orelse return error.BadSafetensors;
        var t = Tensor{
            .name = if (std.mem.indexOfScalar(u8, m.key, '\\') == null) m.key else (json.Value{ .raw = (m.key.ptr - 1)[0 .. m.key.len + 2] }).str(space) catch return error.BadSafetensors,
            .file = file,
            .type = null,
            .kind = kind,
            .n_dims = 0,
            .offset = 0,
            .bytes = 0,
        };
        const known = [_]struct { []const u8, ?quantize.Type, u64 }{
            .{ "F32", .f32, 4 }, .{ "F16", .f16, 2 },     .{ "BF16", .bf16, 2 },   .{ "F64", .f64, 8 },
            .{ "I64", .i64, 8 }, .{ "I32", .i32, 4 },     .{ "I16", .i16, 2 },     .{ "I8", .i8, 1 },
            .{ "U8", null, 1 },  .{ "BOOL", null, 1 },    .{ "U16", null, 2 },     .{ "U32", null, 4 },
            .{ "U64", null, 8 }, .{ "F8_E4M3", null, 1 }, .{ "F8_E5M2", null, 1 }, .{ "F8_E8M0", null, 1 },
            .{ "C64", null, 8 },
        };
        const width = for (known) |k| {
            if (std.mem.eql(u8, k[0], kind)) {
                t.type = k[1];
                break k[2];
            }
        } else 0;
        var count: u64 = 1;
        var it = (m.value.get("shape") orelse return error.BadSafetensors).items();
        while (it.next()) |d| {
            if (t.n_dims == max_dims) return error.BadSafetensors;
            t.shape[t.n_dims] = std.math.cast(u64, d.int() orelse return error.BadSafetensors) orelse return error.BadSafetensors;
            count = std.math.mul(u64, count, t.shape[t.n_dims]) catch return error.BadSafetensors;
            t.n_dims += 1;
        }
        var ends: [2]u64 = undefined;
        it = (m.value.get("data_offsets") orelse return error.BadSafetensors).items();
        for (&ends) |*e| e.* = std.math.cast(u64, (it.next() orelse return error.BadSafetensors).int() orelse return error.BadSafetensors) orelse return error.BadSafetensors;
        if (ends[1] < ends[0]) return error.BadSafetensors;
        t.offset = ends[0];
        t.bytes = ends[1] - ends[0];
        if (width != 0 and t.bytes != (std.math.mul(u64, count, width) catch return error.BadSafetensors)) return error.BadSafetensors;
        return t;
    }

    /// Opens a GGUF file, or every part of a split set when given one part.
    /// `header_room` bytes at most are read of each header.
    pub fn openGguf(c: *Catalog, path: []const u8, header_room: usize, space: *storage.Storage) Error!void {
        c.* = .{};
        errdefer c.close();
        const split = SplitName.of(path);
        const parts = if (split) |s| s.count else 1;
        if (parts > max_files) return error.TooManyFiles;
        try c.prepare(parts, space);
        const headers = try space.take(gguf.Header, parts);
        var total: usize = 0;
        for (0..parts) |i| {
            const part = if (split) |s| try space.print("{s}-{d:0>5}-of-{d:0>5}.gguf", .{ s.stem, i + 1, s.count }) else path;
            try c.openFile(i, part);
            const want: usize = @intCast(@min(c.file_sizes[i], header_room));
            // Try a small piece first; vocabularies need more.
            var size: usize = @min(want, 1 << 20);
            headers[i] = while (true) {
                const mark = space.mark();
                const text = try space.take(u8, size);
                if ((partial.readAll(&c.files[i], 0, text) catch return error.FileReadFailed) != size) return error.FileReadFailed;
                break gguf.read(text, c.file_sizes[i], space) catch |err| {
                    if (err != error.HeaderCut or size == want) return err;
                    space.release(mark);
                    size = @min(want, size * 8);
                    continue;
                };
            };
            total += headers[i].tensors.len;
            if (parts > 1) {
                const no = headers[i].find("split.no") orelse return error.BadSplitSet;
                const count = headers[i].find("split.count") orelse return error.BadSplitSet;
                if (no.unsigned() != i or count.unsigned() != parts) return error.BadSplitSet;
            }
        }
        const all = try space.take(Tensor, total);
        var n: usize = 0;
        for (headers, 0..) |h, i| for (h.tensors) |t| {
            all[n] = .{
                .name = t.name,
                .file = @intCast(i),
                .type = t.type,
                .kind = t.type.label(),
                .n_dims = t.n_dims,
                .offset = h.data + t.offset,
                .bytes = t.byteSize() catch return error.BadGguf,
            };
            for (0..t.n_dims) |d| all[n].shape[d] = t.dims[t.n_dims - 1 - d];
            n += 1;
        };
        c.tensors = all;
        c.gguf = headers[0];
        try c.index(space);
        c.trouble = "";
    }
};

pub const SplitName = struct {
    stem: []const u8,
    no: u32,
    count: u32,

    /// Splits "stem-00001-of-00003.gguf".
    pub fn of(path: []const u8) ?SplitName {
        const tail = "-00000-of-00000.gguf";
        if (path.len <= tail.len) return null;
        const t = path[path.len - tail.len ..];
        if (t[0] != '-' or !std.mem.eql(u8, t[6..10], "-of-") or !std.mem.eql(u8, t[15..], ".gguf")) return null;
        const no = std.fmt.parseInt(u32, t[1..6], 10) catch return null;
        const count = std.fmt.parseInt(u32, t[10..15], 10) catch return null;
        if (no == 0 or no > count) return null;
        return .{ .stem = path[0 .. path.len - tail.len], .no = no, .count = count };
    }
};

/// A whole small file (configs, vocabularies), kept in `space`.
pub fn readText(path: []const u8, space: *storage.Storage) error{ WorkspaceFull, MissingFile, FileReadFailed }![]const u8 {
    var f = db.File.openReadShared(path) catch return error.MissingFile;
    defer f.close();
    const size = f.length() catch return error.FileReadFailed;
    const out = try space.take(u8, std.math.cast(usize, size) orelse return error.WorkspaceFull);
    const got = partial.readAll(&f, 0, out) catch return error.FileReadFailed;
    if (got != out.len) return error.FileReadFailed;
    return out;
}

test "catalog: split names" {
    const s = SplitName.of("C:/m/a-Q4-00002-of-00012.gguf").?;
    try std.testing.expectEqualStrings("C:/m/a-Q4", s.stem);
    try std.testing.expect(s.no == 2 and s.count == 12);
    try std.testing.expect(SplitName.of("a-00013-of-00012.gguf") == null);
    try std.testing.expect(SplitName.of("a.gguf") == null);
}
