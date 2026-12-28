//! LoRA adapters in the PEFT layout (adapter_config.json and
//! adapter_model.safetensors): which weights they change, by how much, and
//! the changed rows.
//!
//! A layer's weight becomes W + s * B * A, with s = alpha / rank, or
//! alpha / sqrt(rank) for rank-stabilised adapters. DoRA then sets the length
//! of every output row to the trained magnitude. Embedding layers keep the
//! two factors the other way round.
const std = @import("std");
const catalog = @import("catalog.sig");
const json = @import("json_view.sig");
const quantize = @import("quantize.sig");
const storage = @import("storage.sig");
const convert = @import("convert.sig");
const partial = @import("partial_file.sig");

pub const Error = error{
    AdapterConfigBad,
    AdapterKindUnsupported,
    AdapterFeatureUnsupported,
    AdapterTensorUnknown,
    AdapterHalfMissing,
    AdapterShapeWrong,
    AdapterRankWrong,
    AdapterTypeUnreadable,
    AdapterNotForGguf,
} || catalog.Error;

pub const Target = struct {
    base: u32,
    a: u32,
    b: u32,
    magnitude: ?u32,
    /// Factors are stored for the turned weight.
    embedding: bool,
    rank: u32,
    scale: f32,
    /// The rows of the base tensor it is about: all, or those of one expert
    /// where the file keeps many of them below each other.
    first: u64 = 0,
    rows: u64 = 0,
    /// 1 + the next target of the same tensor, or 0.
    next: u32 = 0,
};

pub const Delta = struct {
    rank: usize,
    cols: usize,
    /// rank x cols and rows x rank.
    a: []const f32,
    b: []const f32,
    scale: f32,
    magnitude: ?[]const f32,
    /// The row of the source tensor its own first row is.
    first: u64 = 0,

    /// `row` counts in the source tensor.
    pub fn apply(d: *const Delta, row: u64, x: []f32) void {
        const r: usize = @intCast(row - d.first);
        for (d.b[r * d.rank ..][0..d.rank], 0..) |b, k| {
            const f = d.scale * b;
            if (f == 0) continue;
            for (x, d.a[k * d.cols ..][0..d.cols]) |*o, a| o.* += f * a;
        }
        if (d.magnitude) |m| {
            var sum: f64 = 0;
            for (x) |v| sum += @as(f64, v) * v;
            if (sum == 0) return;
            const f: f32 = @floatCast(m[r] / @sqrt(sum));
            for (x) |*v| v.* *= f;
        }
    }
};

pub const Adapter = struct {
    files: catalog.Catalog = .{},
    targets: []Target = &.{},
    /// Per base tensor: 0, or 1 + target, or 1 + adapter tensor.
    changed: []u32 = &.{},
    replaced: []u32 = &.{},
    /// Name of the feature or tensor that stopped the reading.
    trouble: []const u8 = "",
    base_name: []const u8 = "",
    alpha: f32 = 0,
    dora: bool = false,
    replacements: u32 = 0,
    /// Numbers needed to hold the biggest pair of factors.
    largest: usize = 0,

    pub fn close(a: *Adapter) void {
        a.files.close();
    }
    pub fn target(a: *const Adapter, tensor: u32) ?*const Target {
        if (tensor >= a.changed.len or a.changed[tensor] == 0) return null;
        return &a.targets[a.changed[tensor] - 1];
    }
    /// The target that a row of a tensor belongs to.
    pub fn targetAt(a: *const Adapter, tensor: u32, row: u64) ?*const Target {
        var t = a.target(tensor) orelse return null;
        while (row < t.first or row - t.first >= t.rows) t = if (t.next == 0) return null else &a.targets[t.next - 1];
        return t;
    }
    /// How many rows from `row` on have the same target, or none.
    pub fn sameRows(a: *const Adapter, tensor: u32, row: u64) u64 {
        if (a.targetAt(tensor, row)) |t| return t.first + t.rows - row;
        var n: u64 = std.math.maxInt(u64);
        var t = a.target(tensor) orelse return n;
        while (true) {
            if (t.first > row) n = @min(n, t.first - row);
            t = if (t.next == 0) return n else &a.targets[t.next - 1];
        }
    }
    pub fn replacement(a: *const Adapter, tensor: u32) ?u32 {
        if (tensor >= a.replaced.len or a.replaced[tensor] == 0) return null;
        return a.replaced[tensor] - 1;
    }

    pub fn open(a: *Adapter, folder: []const u8, base: *const catalog.Catalog, space: *storage.Storage) Error!void {
        a.* = .{};
        const config_path = try space.print("{s}/adapter_config.json", .{folder});
        a.trouble = config_path;
        const config = json.Value.parse(try catalog.readText(config_path, space)) orelse return error.AdapterConfigBad;
        if (config.get("base_model_name_or_path")) |v| a.base_name = v.str(space) catch "";
        const kind = config.get("peft_type") orelse return error.AdapterConfigBad;
        if (!kind.is("LORA")) {
            a.trouble = kind.word() orelse "";
            return error.AdapterKindUnsupported;
        }
        try a.checkFeatures(config);
        const weights = try space.print("{s}/adapter_model.safetensors", .{folder});
        a.trouble = weights;
        errdefer a.files.close();
        // The head that guesses ahead, when it was taught beside the adapter.
        const ahead = try space.print("{s}/mtp.safetensors", .{folder});
        const both = [_][]const u8{ weights, ahead };
        a.files.openList(both[0..if (partial.exists(ahead)) 2 else 1], space) catch |err| {
            a.trouble = a.files.trouble;
            return err;
        };
        a.changed = try space.take(u32, base.tensors.len);
        a.replaced = try space.take(u32, base.tensors.len);
        @memset(a.changed, 0);
        @memset(a.replaced, 0);
        a.targets = try space.take(Target, a.files.tensors.len / 2 + 1);
        var n: usize = 0;
        for (a.files.tensors, 0..) |*t, i| {
            a.trouble = t.name;
            if (t.type == null or t.type.?.quantized()) return error.AdapterTypeUnreadable;
            const module, const part = splitName(t.name);
            const embedding = part == .embedding_a;
            switch (part) {
                .b, .embedding_b, .magnitude => continue,
                .bias => return error.AdapterFeatureUnsupported,
                .whole => {
                    const b = try findBase(base, module, "", space) orelse if (t.file == 1) continue else return error.AdapterTensorUnknown;
                    if (!std.mem.eql(u64, base.tensors[b].dims(), t.dims())) return error.AdapterShapeWrong;
                    a.replaced[b] = @intCast(i + 1);
                    // An adapter without that head is still a whole one.
                    if (t.file == 0) a.replacements += 1;
                    continue;
                },
                .a, .embedding_a => {},
            }
            const b_index = a.partner(t.name, if (embedding) "lora_embedding_A" else "lora_A", if (embedding) "lora_embedding_B" else "lora_B", space) orelse return error.AdapterHalfMissing;
            const expert = expertOf(base, module, space);
            const base_index = if (expert) |x| x.tensor else try findBase(base, module, ".weight", space) orelse return error.AdapterTensorUnknown;
            const magnitude = a.partner(t.name, if (embedding) "lora_embedding_A" else "lora_A", "lora_magnitude_vector", space);
            const w = &base.tensors[base_index];
            const b = &a.files.tensors[b_index];
            if ((expert == null and w.n_dims != 2) or t.n_dims != 2 or b.n_dims != 2) return error.AdapterShapeWrong;
            const rank = t.shape[0];
            const cols = if (expert != null) w.cols() else if (embedding) w.shape[0] else w.shape[1];
            const rows = if (expert) |x| x.rows else if (embedding) w.shape[1] else w.shape[0];
            if (t.shape[1] != cols or b.shape[0] != rows or b.shape[1] != rank or rank == 0) return error.AdapterShapeWrong;
            if (magnitude) |m| if (a.files.tensors[m].count() != (if (expert) |x| x.rows else w.shape[0])) return error.AdapterShapeWrong;
            if (a.dora != (magnitude != null)) return error.AdapterHalfMissing;
            if (a.dora and embedding) {
                a.trouble = "DoRA on an embedding";
                return error.AdapterFeatureUnsupported;
            }
            const want_rank = try pattern(config, "rank_pattern", module) orelse (config.get("r") orelse return error.AdapterConfigBad).float() orelse return error.AdapterConfigBad;
            if (want_rank != @as(f64, @floatFromInt(rank))) return error.AdapterRankWrong;
            const alpha = try pattern(config, "alpha_pattern", module) orelse a.alpha;
            const r: f64 = @floatFromInt(rank);
            const first = if (expert) |x| x.first else 0;
            if (a.changed[base_index] != 0 and (expert == null or a.targetAt(base_index, first) != null)) return error.DuplicateTensor;
            a.targets[n] = .{
                .base = base_index,
                .a = @intCast(i),
                .b = b_index,
                .magnitude = magnitude,
                .embedding = embedding,
                .rank = @intCast(rank),
                .scale = @floatCast(alpha / if (flag(config, "use_rslora")) @sqrt(r) else r),
                .first = first,
                .rows = if (expert) |x| x.rows else w.rows(),
                .next = a.changed[base_index],
            };
            n += 1;
            a.changed[base_index] = @intCast(n);
            a.largest = @max(a.largest, std.math.cast(usize, rank * (rows + cols) + rows + cols) orelse return error.WorkspaceFull);
        }
        a.targets = a.targets[0..n];
        // Every B and magnitude must have been picked up by its A.
        for (a.files.tensors) |*t| {
            _, const part = splitName(t.name);
            const partner_of = switch (part) {
                .b => .{ "lora_B", "lora_A" },
                .embedding_b => .{ "lora_embedding_B", "lora_embedding_A" },
                .magnitude => .{ "lora_magnitude_vector", "lora_A" },
                else => continue,
            };
            a.trouble = t.name;
            if (a.partner(t.name, partner_of[0], partner_of[1], space) == null) return error.AdapterHalfMissing;
        }
        if (n == 0 and a.replacements == 0) return error.AdapterConfigBad;
        for (a.targets) |t| if (a.replaced[t.base] != 0) return error.DuplicateTensor;
        a.trouble = "";
    }

    fn checkFeatures(a: *Adapter, config: json.Value) Error!void {
        a.alpha = @floatCast((config.get("lora_alpha") orelse return error.AdapterConfigBad).float() orelse return error.AdapterConfigBad);
        if (!(a.alpha > 0) or !std.math.isFinite(a.alpha)) return error.AdapterConfigBad;
        a.dora = flag(config, "use_dora");
        for ([_][]const u8{ "fan_in_fan_out", "lora_bias", "use_qalora", "use_bdlora" }) |name| if (flag(config, name)) {
            a.trouble = name;
            return error.AdapterFeatureUnsupported;
        };
        for ([_][]const u8{ "layer_replication", "trainable_token_indices", "target_parameters", "megatron_config", "alora_invocation_tokens", "arrow_config", "corda_config" }) |name| {
            const v = config.get(name) orelse continue;
            if (v.isArray() and v.count() == 0) continue;
            if (v.isObject()) {
                var members = v.members();
                if (members.next() == null) continue;
            }
            a.trouble = name;
            return error.AdapterFeatureUnsupported;
        }
        // These starts change the base weights themselves.
        if (config.get("init_lora_weights")) |v| if (v.word()) |w| {
            for ([_][]const u8{ "pissa", "olora", "corda", "loftq", "lora_ga" }) |name| if (std.mem.startsWith(u8, w, name)) {
                a.trouble = name;
                return error.AdapterFeatureUnsupported;
            };
        };
    }

    /// The tensor whose name differs only in `from` -> `to`; some saves put an
    /// adapter name or ".weight" at the end, some do not.
    fn partner(a: *const Adapter, name: []const u8, from: []const u8, to: []const u8, space: *storage.Storage) ?u32 {
        const at = std.mem.lastIndexOf(u8, name, from) orelse return null;
        const mark = space.mark();
        defer space.release(mark);
        const tail = name[at + from.len ..];
        const exact = space.print("{s}{s}{s}", .{ name[0..at], to, tail }) catch return null;
        if (a.files.find(exact)) |i| return i;
        const bare = if (std.mem.endsWith(u8, tail, ".weight")) tail[0 .. tail.len - 7] else tail;
        const short = space.print("{s}{s}{s}", .{ name[0..at], to, bare }) catch return null;
        if (a.files.find(short)) |i| return i;
        return a.files.find(space.print("{s}{s}{s}.weight", .{ name[0..at], to, bare }) catch return null);
    }

    fn floats(a: *Adapter, tensor: u32, out: []f32) Error!void {
        const kind = a.files.tensors[tensor].type.?;
        const size: usize = @intCast(kind.rowBytes(1) catch return error.AdapterTypeUnreadable);
        var bytes: [32768]u8 = undefined;
        var at: usize = 0;
        while (at < out.len) {
            const n = @min(out.len - at, bytes.len / size);
            try a.files.read(tensor, at * size, bytes[0 .. n * size]);
            quantize.decodeRow(kind, bytes[0 .. n * size], out[at..][0..n]) catch return error.AdapterTypeUnreadable;
            at += n;
        }
        for (out) |v| if (!std.math.isFinite(v)) {
            a.trouble = a.files.tensors[tensor].name;
            return error.AdapterTypeUnreadable;
        };
    }

    /// Reads a target's factors into `room`.
    pub fn load(a: *Adapter, t: *const Target, room: []f32) Error!Delta {
        const fa = &a.files.tensors[t.a];
        const fb = &a.files.tensors[t.b];
        const rank: usize = t.rank;
        const wide: usize = @intCast(fa.shape[1]);
        const tall: usize = @intCast(fb.shape[0]);
        if (room.len < rank * (wide + tall) + wide + tall) return error.WorkspaceFull;
        const one = room[0 .. rank * wide];
        const two = room[one.len..][0 .. rank * tall];
        const extra = room[one.len + two.len ..];
        if (!t.embedding) {
            try a.floats(t.a, one);
            try a.floats(t.b, two);
            var magnitude: ?[]const f32 = null;
            if (t.magnitude) |m| {
                try a.floats(m, extra[0..tall]);
                magnitude = extra[0..tall];
            }
            return .{ .rank = rank, .cols = wide, .a = one, .b = two, .scale = t.scale, .magnitude = magnitude, .first = t.first };
        }
        // Rows are tokens: turn both factors, reading one line at a time.
        const line = extra[0..@max(wide, tall)];
        for (0..rank) |k| {
            try a.floatsAt(t.a, k * wide, line[0..wide]);
            for (line[0..wide], 0..) |v, i| one[i * rank + k] = v;
        }
        for (0..tall) |i| {
            try a.floatsAt(t.b, i * rank, line[0..rank]);
            for (line[0..rank], 0..) |v, k| two[k * tall + i] = v;
        }
        return .{ .rank = rank, .cols = tall, .a = two, .b = one, .scale = t.scale, .magnitude = null };
    }
    fn floatsAt(a: *Adapter, tensor: u32, from: usize, out: []f32) Error!void {
        const kind = a.files.tensors[tensor].type.?;
        const size: usize = @intCast(kind.rowBytes(1) catch return error.AdapterTypeUnreadable);
        var bytes: [32768]u8 = undefined;
        var at: usize = 0;
        while (at < out.len) {
            const n = @min(out.len - at, bytes.len / size);
            try a.files.read(tensor, (from + at) * size, bytes[0 .. n * size]);
            quantize.decodeRow(kind, bytes[0 .. n * size], out[at..][0..n]) catch return error.AdapterTypeUnreadable;
            at += n;
        }
    }

    /// The rank an output's own adapter pair has: the ranks of its pieces
    /// added up. Null when the adapter leaves the output alone.
    pub fn rankOf(a: *Adapter, t: *const convert.Out) Error!?u32 {
        var rank: u32 = 0;
        for (t.pieces) |p| if (a.target(p.tensor)) |x| {
            rank += x.rank;
        };
        if (rank == 0) return null;
        a.trouble = t.name;
        if (t.beside != null or t.n_dims != 2 or t.change != .none) return error.AdapterNotForGguf;
        return rank;
    }

    /// One factor of an output tensor for an adapter file: heads reordered,
    /// stacked weights as blocks, and the scale folded in so that the file's
    /// single alpha is right for every tensor.
    pub fn half(a: *Adapter, first: bool, t: *const convert.Out, room: []f32) Error![]const f32 {
        const rank: usize = @intCast(if (first) blk: {
            const token = a.target(t.pieces[0].tensor);
            break :blk if (token != null and token.?.embedding) t.dims[0] else t.dims[1];
        } else t.dims[0]);
        const total: usize = @intCast(t.count());
        // The factors of one piece are read into the second part of the room.
        if (room.len < total) return error.WorkspaceFull;
        const out = room[0..total];
        @memset(out, 0);
        var k0: usize = 0;
        var row0: usize = 0;
        for (t.pieces) |p| {
            defer row0 += @intCast(p.rows);
            const x = a.target(p.tensor) orelse continue;
            const d = try a.load(x, room[total..]);
            const width = d.cols;
            const factor = x.scale * @as(f32, @floatFromInt(rank)) / a.alpha;
            if (first) {
                if (x.embedding) {
                    // Looked up by token: one row per token.
                    @memcpy(out, d.b);
                } else for (0..d.rank) |k| for (0..width) |c| {
                    out[(k0 + k) * width + c] = d.a[k * width + @as(usize, @intCast(t.columns.from(c)))];
                };
            } else if (x.embedding) {
                for (0..d.rank) |k| for (0..width) |c| {
                    out[c * rank + k] = d.a[k * width + c] * factor;
                };
            } else for (0..@intCast(p.rows)) |i| {
                const from: usize = @intCast(p.first + p.order.from(i));
                for (0..d.rank) |k| out[(row0 + i) * rank + k0 + k] = d.b[from * d.rank + k] * factor;
            }
            k0 += d.rank;
        }
        return out;
    }
};

fn flag(config: json.Value, name: []const u8) bool {
    return (config.get(name) orelse return false).boolean() orelse false;
}

const Part = enum { a, b, embedding_a, embedding_b, magnitude, bias, whole };
/// The module a tensor belongs to and what it is there.
fn splitName(full: []const u8) struct { []const u8, Part } {
    var name = full;
    if (std.mem.startsWith(u8, name, "base_model.model.")) name = name["base_model.model.".len..];
    for ([_]struct { []const u8, Part }{
        .{ ".lora_embedding_A", .embedding_a },    .{ ".lora_embedding_B", .embedding_b },
        .{ ".lora_magnitude_vector", .magnitude }, .{ ".lora_A", .a },
        .{ ".lora_B", .b },
    }) |x| if (std.mem.indexOf(u8, name, x[0])) |at| {
        if (std.mem.endsWith(u8, name, ".bias")) return .{ name[0..at], .bias };
        return .{ name[0..at], x[1] };
    };
    return .{ name, .whole };
}

fn stripped(name: []const u8) []const u8 {
    var n = name;
    for ([_][]const u8{ "model.", "language_model.", "model.", "lfm." }) |p| if (std.mem.startsWith(u8, n, p)) {
        n = n[p.len..];
    };
    return n;
}
/// Finds the base tensor for a module. Wrapped models carry one prefix more
/// or less than the adapter says.
fn findBase(base: *const catalog.Catalog, module: []const u8, ending: []const u8, space: *storage.Storage) Error!?u32 {
    const mark = space.mark();
    defer space.release(mark);
    var name: []const u8 = module;
    // Fully trained modules: "x.modules_to_save.weight".
    if (std.mem.indexOf(u8, module, ".modules_to_save.")) |at| {
        var tail = module[at + ".modules_to_save.".len ..];
        if (std.mem.startsWith(u8, tail, "default.")) tail = tail["default.".len..];
        name = try space.print("{s}.{s}", .{ module[0..at], tail });
    } else if (std.mem.indexOf(u8, module, ".base_layer.")) |at| {
        name = try space.print("{s}.{s}", .{ module[0..at], module[at + ".base_layer.".len ..] });
    }
    const whole = try space.print("{s}{s}", .{ name, ending });
    if (base.find(whole)) |i| return i;
    var found: ?u32 = null;
    for (base.tensors, 0..) |*t, i| if (std.mem.eql(u8, stripped(t.name), stripped(whole))) {
        if (found != null) return null;
        found = @intCast(i);
    };
    return found;
}

const Expert = struct { tensor: u32, first: u64, rows: u64 };
/// The rows of one expert, for a file that keeps all of a layer in two
/// matrices, as Granite's do: gate and up of the first expert, then those of
/// the second and so on, and all that lead back. The trainer here names them
/// "block_sparse_moe.experts.3.gate"; PEFT has no names for them.
fn expertOf(base: *const catalog.Catalog, module: []const u8, space: *storage.Storage) ?Expert {
    const mark = ".block_sparse_moe.experts.";
    const at = std.mem.indexOf(u8, module, mark) orelse return null;
    var it = std.mem.splitScalar(u8, module[at + mark.len ..], '.');
    const number = std.fmt.parseInt(u64, it.first(), 10) catch return null;
    const part = std.meta.stringToEnum(enum { gate, up, down }, it.rest()) orelse return null;
    const room = space.mark();
    defer space.release(room);
    const name = space.print("{s}.block_sparse_moe.{s}", .{ module[0..at], if (part == .down) "output_linear" else "input_linear" }) catch return null;
    const tensor = (findBase(base, name, ".weight", space) catch return null) orelse return null;
    const w = &base.tensors[tensor];
    if (w.n_dims != 3 or number >= w.shape[0] or (part != .down and w.shape[1] % 2 != 0)) return null;
    const rows = if (part == .down) w.shape[1] else w.shape[1] / 2;
    return .{ .tensor = tensor, .rows = rows, .first = rows * switch (part) {
        .gate => 2 * number,
        .up => 2 * number + 1,
        .down => number,
    } };
}

/// The value of the first pattern that names this module, as a name or the
/// end of one. Real regular expressions are refused.
fn pattern(config: json.Value, name: []const u8, module: []const u8) Error!?f64 {
    var it = (config.get(name) orelse return null).members();
    while (it.next()) |m| {
        if (std.mem.indexOfAny(u8, m.key, "*+?()[]{}|\\^$") != null) return error.AdapterFeatureUnsupported;
        if (!std.mem.endsWith(u8, module, m.key)) continue;
        if (module.len > m.key.len and module[module.len - m.key.len - 1] != '.') continue;
        return m.value.float() orelse error.AdapterConfigBad;
    }
    return null;
}

test "lora: a changed row, with and without a magnitude" {
    const a = [_]f32{ 1, 2, 3, 0, 1, 0 };
    const b = [_]f32{ 1, 0, 2, -1 };
    var d = Delta{ .rank = 2, .cols = 3, .a = &a, .b = &b, .scale = 0.5, .magnitude = null };
    var x = [_]f32{ 1, 1, 1 };
    d.apply(1, &x);
    try std.testing.expectEqualSlices(f32, &.{ 2, 2.5, 4 }, &x);
    d.magnitude = &.{ 0, 10 };
    x = .{ 1, 1, 1 };
    d.apply(1, &x);
    try std.testing.expectApproxEqAbs(@as(f32, 10), @sqrt(x[0] * x[0] + x[1] * x[1] + x[2] * x[2]), 1e-5);
}
test "lora: one expert of many in a matrix" {
    var bytes: [1024]u8 = undefined;
    var space = storage.Storage.init(&bytes);
    var tensors: [2]catalog.Tensor = undefined;
    for (&tensors, [_][]const u8{ "model.layers.1.block_sparse_moe.input_linear.weight", "model.layers.1.block_sparse_moe.output_linear.weight" }, [_][3]u64{ .{ 4, 12, 8 }, .{ 4, 8, 6 } }) |*t, name, shape| {
        t.* = .{ .name = name, .file = 0, .type = null, .kind = "", .n_dims = 3, .offset = 0, .bytes = 0 };
        t.shape[0..3].* = shape;
    }
    const base: catalog.Catalog = .{ .tensors = &tensors };
    try std.testing.expectEqual(Expert{ .tensor = 0, .first = 42, .rows = 6 }, expertOf(&base, "model.layers.1.block_sparse_moe.experts.3.up", &space).?);
    try std.testing.expectEqual(Expert{ .tensor = 1, .first = 16, .rows = 8 }, expertOf(&base, "model.layers.1.block_sparse_moe.experts.2.down", &space).?);
    for ([_][]const u8{ "model.layers.1.block_sparse_moe.experts.4.up", "model.layers.0.block_sparse_moe.experts.0.up", "model.layers.1.block_sparse_moe.experts.0.w1" }) |name| try std.testing.expectEqual(@as(?Expert, null), expertOf(&base, name, &space));
    // A tensor with targets for some of its rows.
    const none: Target = .{ .base = 0, .a = 0, .b = 0, .magnitude = null, .embedding = false, .rank = 1, .scale = 1 };
    var targets = [_]Target{ none, none };
    targets[0].first = 6;
    targets[0].rows = 6;
    targets[1].first = 24;
    targets[1].rows = 6;
    targets[1].next = 1;
    var changed = [_]u32{2};
    const a: Adapter = .{ .targets = &targets, .changed = &changed };
    try std.testing.expectEqual(@as(?*const Target, &targets[0]), a.targetAt(0, 11));
    try std.testing.expectEqual(@as(?*const Target, null), a.targetAt(0, 12));
    try std.testing.expectEqual(@as(u64, 2), a.sameRows(0, 28));
    try std.testing.expectEqual(@as(u64, 12), a.sameRows(0, 12));
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64)), a.sameRows(0, 30));
}
test "lora: names and patterns" {
    const m, const part = splitName("base_model.model.model.layers.0.self_attn.q_proj.lora_A.default.weight");
    try std.testing.expectEqualStrings("model.layers.0.self_attn.q_proj", m);
    try std.testing.expect(part == .a);
    const config = json.Value.parse("{\"rank_pattern\": {\"q_proj\": 4, \"1.self_attn.k_proj\": 2}, \"alpha_pattern\": {\"q.*\": 1}}").?;
    try std.testing.expectEqual(@as(?f64, 4), try pattern(config, "rank_pattern", m));
    try std.testing.expectEqual(@as(?f64, null), try pattern(config, "rank_pattern", "layers.11.self_attn.k_proj"));
    try std.testing.expectEqual(@as(?f64, null), try pattern(config, "rank_pattern", "layers.0.xq_proj"));
    try std.testing.expectError(error.AdapterFeatureUnsupported, pattern(config, "alpha_pattern", m));
}
