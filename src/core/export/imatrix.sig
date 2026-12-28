//! Importance matrices: per input column of a weight, how much it mattered on
//! sample text. Both file forms llama.cpp writes are read: GGUF, and the older
//! ".dat" list.
const std = @import("std");
const db = @import("db_file");
const catalog = @import("catalog.sig");
const partial = @import("partial_file.sig");
const quantize = @import("quantize.sig");
const storage = @import("storage.sig");

pub const Error = error{ ImportanceBad, ImportanceSize, ImportanceNotFinite } || catalog.Error;

const Entry = struct { name: []const u8, offset: u64, count: u32, calls: i32 };

pub const Matrix = struct {
    files: catalog.Catalog = .{},
    old: ?db.File = null,
    entries: []Entry = &.{},
    /// Weights it covers, sample chunks, and the sample text's name.
    count: u32 = 0,
    chunks: ?u32 = null,
    dataset: []const u8 = "",
    trouble: []const u8 = "",

    pub fn close(m: *Matrix) void {
        m.files.close();
        if (m.old) |*f| f.close();
        m.old = null;
    }

    pub fn open(m: *Matrix, path: []const u8, space: *storage.Storage) Error!void {
        m.* = .{ .trouble = path };
        errdefer m.close();
        var file = db.File.openReadShared(path) catch return error.MissingFile;
        var start: [4]u8 = undefined;
        const got = partial.readAll(&file, 0, &start) catch 0;
        if (got == 4 and std.mem.eql(u8, &start, "GGUF")) {
            file.close();
            try m.files.openGguf(path, 256 << 20, space);
            const h = &m.files.gguf.?;
            if (h.find("imatrix.chunk_count")) |k| m.chunks = std.math.cast(u32, k.unsigned() orelse 0);
            if (h.find("imatrix.datasets")) |k| if (k.items()) |list| {
                var it = list;
                m.dataset = it.nextStr() orelse "";
            };
            for (m.files.tensors) |*t| if (std.mem.endsWith(u8, t.name, ".in_sum2")) {
                m.count += 1;
            };
        } else {
            m.old = file;
            try m.readOld(space);
        }
        if (m.count == 0) return error.ImportanceBad;
        m.trouble = "";
    }

    fn readOld(m: *Matrix, space: *storage.Storage) Error!void {
        const file = &m.old.?;
        const size = file.length() catch return error.FileReadFailed;
        var at: u64 = 0;
        const n = try m.int(&at);
        if (n < 1 or n > 1 << 20) return error.ImportanceBad;
        m.entries = try space.take(Entry, @intCast(n));
        for (m.entries) |*e| {
            const len = try m.int(&at);
            if (len < 1 or len > 4096) return error.ImportanceBad;
            const name = try space.take(u8, @intCast(len));
            if ((partial.readAll(file, at, name) catch return error.FileReadFailed) != name.len) return error.ImportanceBad;
            at += name.len;
            const calls = try m.int(&at);
            const count = try m.int(&at);
            if (count < 1) return error.ImportanceBad;
            e.* = .{ .name = name, .offset = at, .count = @intCast(count), .calls = calls };
            at += 4 * @as(u64, e.count);
            if (at > size) return error.ImportanceBad;
        }
        m.count = @intCast(n);
        // Newer files end with the number of chunks and the sample's name.
        if (at + 8 <= size) {
            m.chunks = std.math.cast(u32, try m.int(&at));
            const len = try m.int(&at);
            if (len > 0 and len <= 4096 and @as(u64, @intCast(len)) <= size - at) {
                const name = try space.take(u8, @intCast(len));
                if ((partial.readAll(file, at, name) catch return error.FileReadFailed) == name.len) m.dataset = name;
            }
        }
    }
    fn int(m: *Matrix, at: *u64) Error!i32 {
        var bytes: [4]u8 = undefined;
        if ((partial.readAll(&m.old.?, at.*, &bytes) catch return error.FileReadFailed) != 4) return error.ImportanceBad;
        at.* += 4;
        return std.mem.readInt(i32, &bytes, .little);
    }

    /// Names a weight's inputs may be filed under: matrices with the same
    /// input share their entry, whether they are written as one or as two.
    const same_input = [_][2][]const u8{
        .{ "attn_qkv.weight", "attn_qkv_gate.weight" },           .{ "attn_gate.weight", "attn_qkv_gate.weight" },
        .{ "attn_qkv_gate.weight", "attn_qkv.weight" },           .{ "ssm_alpha.weight", "ssm_beta_alpha.weight" },
        .{ "ssm_beta.weight", "ssm_beta_alpha.weight" },          .{ "ssm_beta_alpha.weight", "ssm_beta.weight" },
        .{ "hc_attn_down_inject.weight", "hc_attn_down.weight" }, .{ "hc_ffn_down_inject.weight", "hc_ffn_down.weight" },
    };

    /// The importance of every column (times experts) of a weight, or null
    /// when the matrix does not cover it. `out` has exactly that many places.
    pub fn get(m: *Matrix, name: []const u8, out: []f32) Error!?[]const f32 {
        if (try m.exact(name, out)) |v| return v;
        for (same_input) |pair| if (std.mem.endsWith(u8, name, pair[0])) {
            const stem = name[0 .. name.len - pair[0].len];
            if (stem.len == 0 or stem[stem.len - 1] != '.') continue;
            var buf: [128]u8 = undefined;
            return m.exact(std.fmt.bufPrint(&buf, "{s}{s}", .{ stem, pair[1] }) catch return null, out);
        };
        return null;
    }

    /// Whether it has the largest inputs too, as src/decoder/inputs.sig writes.
    pub fn hasLargest(m: *const Matrix) bool {
        for (m.files.tensors) |*t| if (std.mem.endsWith(u8, t.name, ".in_max")) return true;
        return false;
    }
    /// The largest number that went into a weight, without its sign: one, or
    /// one for each expert.
    pub fn largest(m: *Matrix, name: []const u8, space: *storage.Storage) Error!?[]const f32 {
        const i = m.files.find(try space.print("{s}.in_max", .{name})) orelse return null;
        const t = &m.files.tensors[i];
        m.trouble = name;
        if (t.type != .f32 or t.count() == 0 or t.count() > 1 << 16) return error.ImportanceBad;
        const out = try space.take(f32, @intCast(t.count()));
        try m.files.read(i, 0, std.mem.sliceAsBytes(out));
        for (out) |v| if (!(v >= 0) or !std.math.isFinite(v)) return error.ImportanceNotFinite;
        m.trouble = "";
        return out;
    }

    fn exact(m: *Matrix, name: []const u8, out: []f32) Error!?[]const f32 {
        m.trouble = name;
        if (m.old) |*file| {
            const e = for (m.entries) |*e| {
                if (std.mem.eql(u8, e.name, name)) break e;
            } else return null;
            if (e.count != out.len) return error.ImportanceSize;
            const bytes = std.mem.sliceAsBytes(out);
            if ((partial.readAll(file, e.offset, bytes) catch return error.FileReadFailed) != bytes.len) return error.FileReadFailed;
            if (e.calls > 0) for (out) |*v| {
                v.* /= @floatFromInt(e.calls);
            };
        } else {
            var buf: [160]u8 = undefined;
            const sums = m.files.find(std.fmt.bufPrint(&buf, "{s}.in_sum2", .{name}) catch return null) orelse return null;
            const counts = m.files.find(std.fmt.bufPrint(&buf, "{s}.counts", .{name}) catch return null) orelse return error.ImportanceBad;
            const s = &m.files.tensors[sums];
            const n = m.files.tensors[counts].count();
            if (s.type != .f32 or m.files.tensors[counts].type != .f32 or n == 0 or s.count() % n != 0) return error.ImportanceBad;
            if (s.count() != out.len) return error.ImportanceSize;
            try m.files.read(sums, 0, std.mem.sliceAsBytes(out));
            const each: usize = @intCast(s.count() / n);
            for (0..@intCast(n)) |i| {
                var c: [1]f32 = undefined;
                try m.files.read(counts, i * 4, std.mem.sliceAsBytes(&c));
                for (out[i * each ..][0..each]) |*v| v.* = if (c[0] > 0) v.* / c[0] else 1;
            }
        }
        for (out) |v| if (!std.math.isFinite(v)) return error.ImportanceNotFinite;
        m.trouble = "";
        return out;
    }
};
