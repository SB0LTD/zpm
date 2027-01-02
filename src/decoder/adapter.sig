//! LoRA adapters: small pairs of matrices whose product is added to the
//! model's own, more or less of it for each conversation. From a GGUF file or
//! from a folder as PEFT and the trainer here write it.
const std = @import("std");
const exported = @import("model_export");
const page_region = @import("page_region");
const model = @import("model.sig");
const gguf = exported.gguf;
const Matrix = model.Matrix;
const Model = model.Model;

/// How many may be loaded at once.
pub const most = 8;

pub const Adapter = struct {
    name_room: [128]u8 = undefined,
    name_len: usize = 0,
    /// How much of it a conversation gets that does not say.
    strength: f32 = 1,
    /// Matrices it changes.
    count: usize = 0,
    /// Tells it from others in what is kept on the disk.
    print: u64 = 0,
    region: ?page_region.Region = null,
    map: ?std.Io.File.MemoryMap = null,

    pub fn name(a: *const Adapter) []const u8 {
        return a.name_room[0..a.name_len];
    }
    pub fn close(a: *Adapter, io: std.Io) void {
        if (a.map) |*x| x.destroy(io);
        if (a.region) |*x| x.close();
        a.* = .{};
    }

    /// `index`: which of the loaded ones this is. What it holds stays with it.
    pub fn open(a: *Adapter, m: *Model, index: usize, io: std.Io, given: []const u8, strength: f32) !void {
        a.* = .{ .strength = strength };
        const path = std.mem.trimEnd(u8, given, "/\\");
        const folder = if (std.mem.endsWith(u8, path, "adapter_model.safetensors")) exported.disk.parent(path) else path;
        const short = std.fs.path.basename(folder);
        a.name_len = @min(short.len, a.name_room.len);
        @memcpy(a.name_room[0..a.name_len], short[0..a.name_len]);
        errdefer a.close(io);
        if (std.ascii.endsWithIgnoreCase(path, ".gguf")) {
            const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return m.no("the adapter {s} can not be opened", .{a.name()});
            defer file.close(io);
            const size = try file.length(io);
            if (size == 0) return a.broken(m);
            a.map = try file.createMemoryMap(io, .{ .len = @intCast(size), .protection = .{ .read = true, .write = false }, .populate = true });
            try a.reserve(64 << 20);
            try a.readGguf(m, index);
        } else {
            var b: [4096]u8 = undefined;
            const weights = std.fmt.bufPrint(&b, "{s}/adapter_model.safetensors", .{folder}) catch return error.NameTooLong;
            const stat = std.Io.Dir.cwd().statFile(io, weights, .{}) catch return m.no("there is no adapter_model.safetensors in {s}", .{folder[folder.len -| 120..]});
            // Halves become whole numbers, and the largest pair is read apart.
            try a.reserve(@intCast(3 * stat.size + (64 << 20)));
            try a.readFolder(m, index, folder);
        }
        if (a.count == 0) return m.no("the adapter {s} changes nothing that this model has", .{a.name()});
    }
    fn reserve(a: *Adapter, bytes: usize) !void {
        a.region = try page_region.reserve(bytes);
    }
    fn broken(a: *const Adapter, m: *Model) model.Error {
        return m.no("the adapter {s} is damaged or not complete", .{a.name()});
    }

    fn readGguf(a: *Adapter, m: *Model, index: usize) !void {
        var space: exported.Storage = .init(a.region.?.bytes);
        const bytes = a.map.?.memory;
        const h = gguf.read(bytes, bytes.len, &space) catch return a.broken(m);
        const kind = (h.find("adapter.type") orelse return m.no("{s} is not an adapter", .{a.name()})).str() orelse "";
        if (!std.mem.eql(u8, kind, "lora")) return m.no("the adapter {s} is of a kind that is not known here", .{a.name()});
        if (h.find("adapter.alora.invocation_tokens") != null) return m.no("the adapter {s} waits for certain words, which is not known here", .{a.name()});
        const made_for = if (h.find("general.architecture")) |k| k.str() orelse "" else "";
        if (!std.mem.eql(u8, made_for, m.family.name)) return m.no("the adapter {s} was made for a {s} model and this is a {s} model", .{ a.name(), made_for[0..@min(40, made_for.len)], m.family.name });
        const alpha = (h.find("adapter.lora.alpha") orelse return a.broken(m)).float() orelse return a.broken(m);
        for (h.tensors) |*t| {
            const end = ".lora_a";
            if (!std.mem.endsWith(u8, t.name, end)) {
                if (std.mem.endsWith(u8, t.name, ".lora_b")) continue;
                return m.no("the adapter {s} replaces {s}, which is not known here", .{ a.name(), t.name });
            }
            const of = t.name[0 .. t.name.len - end.len];
            const other = for (h.tensors) |*o| {
                if (o.name.len == t.name.len and std.mem.startsWith(u8, o.name, of) and std.mem.endsWith(u8, o.name, ".lora_b")) break o;
            } else return a.broken(m);
            var pair: [2]Matrix = undefined;
            for (&pair, [2]*const gguf.TensorInfo{ t, other }) |*to, info| {
                switch (info.type) {
                    .i8, .i16, .i32, .i64, .f64 => return a.broken(m),
                    else => {},
                }
                const size = info.byteSize() catch return a.broken(m);
                to.* = .{ .type = info.type, .bytes = bytes[@intCast(h.data + info.offset)..][0..@intCast(size)], .out = @intCast(info.rows()), .in = @intCast(info.dims[0]) };
            }
            if (pair[0].out == 0) return a.broken(m);
            try a.hang(m, &space, index, of, pair[0], pair[1], @floatCast(alpha / @as(f64, @floatFromInt(pair[0].out))));
        }
    }

    const Name = struct { theirs: []const u8, ours: []const u8 };
    const plain = [_]Name{
        .{ .theirs = "self_attn.q_proj", .ours = "attn_q" },
        .{ .theirs = "self_attn.k_proj", .ours = "attn_k" },
        .{ .theirs = "self_attn.v_proj", .ours = "attn_v" },
        .{ .theirs = "self_attn.o_proj", .ours = "attn_output" },
        .{ .theirs = "mlp.gate_proj", .ours = "ffn_gate" },
        .{ .theirs = "mlp.up_proj", .ours = "ffn_up" },
        .{ .theirs = "mlp.down_proj", .ours = "ffn_down" },
    };
    const joined = [_]Name{
        .{ .theirs = "self_attn.qkv_proj", .ours = "attn_qkv" },
        .{ .theirs = "self_attn.o_proj", .ours = "attn_output" },
        .{ .theirs = "mlp.gate_up_proj", .ours = "ffn_up" },
        .{ .theirs = "mlp.down_proj", .ours = "ffn_down" },
    };

    const joined_gate = plain[0..4].* ++ joined[2..4].*;

    fn readFolder(a: *Adapter, m: *Model, index: usize, folder: []const u8) !void {
        var space: exported.Storage = .init(a.region.?.bytes);
        // The model as its checkpoint would name it: the reader of adapters
        // asks for that.
        const names: []const Name = if (m.family.joined) &joined else if (m.family.joined_gate) &joined_gate else &plain;
        const all = try space.take(exported.catalog.Tensor, m.layers.len * names.len + 1);
        const ours = try space.take([]const u8, all.len);
        var n: usize = 0;
        for (0..m.layers.len) |i| for (names) |x| {
            ours[n] = try space.print("blk.{d}.{s}.weight", .{ i, x.ours });
            const at = find(m, ours[n]) orelse continue;
            var rows: usize = 0;
            for (at.list()) |t| rows += t.out;
            all[n] = tensorOf(try space.print("model.layers.{d}.{s}.weight", .{ i, x.theirs }), rows, at.list()[0].in);
            n += 1;
        };
        ours[n] = "output.weight";
        all[n] = tensorOf("lm_head.weight", m.out.out, m.out.in);
        const base: exported.catalog.Catalog = .{ .tensors = all[0 .. n + 1] };
        var read: exported.lora.Adapter = .{};
        read.open(folder, &base, &space) catch |err| return a.refused(m, err, read.trouble);
        defer read.close();
        if (read.dora) return m.no("the adapter {s} is a DoRA adapter, which only an export can bake in", .{a.name()});
        if (read.replacements > 0) return m.no("the adapter {s} replaces whole layers, which only an export can bake in", .{a.name()});
        for (read.targets) |*t| {
            const rank: usize = t.rank;
            const base_tensor = &base.tensors[t.base];
            const out: usize = @intCast(base_tensor.shape[0]);
            const in: usize = @intCast(base_tensor.shape[1]);
            const d = read.load(t, try space.take(f32, rank * (in + out) + in + out)) catch |err| return a.refused(m, err, read.trouble);
            const name_of = ours[t.base];
            // Llama's files hold q and k with the two halves of each head
            // folded into neighbours.
            const heads = if (!m.family.folded) 0 else if (std.mem.endsWith(u8, name_of, "attn_q.weight")) m.heads else if (std.mem.endsWith(u8, name_of, "attn_k.weight")) m.groups else 0;
            if (heads > 0) {
                const b: []f32 = @constCast(d.b);
                const size = out / heads;
                const mark = space.mark();
                const old = try space.take(f32, size * rank);
                for (0..heads) |h| {
                    const rows = b[h * size * rank ..][0 .. size * rank];
                    @memcpy(old, rows);
                    for (0..size) |i| @memcpy(rows[i * rank ..][0..rank], old[((i % 2) * (size / 2) + i / 2) * rank ..][0..rank]);
                }
                space.release(mark);
            }
            try a.hang(m, &space, index, name_of, .{ .bytes = std.mem.sliceAsBytes(d.a), .out = rank, .in = in }, .{ .bytes = std.mem.sliceAsBytes(d.b), .out = out, .in = rank }, d.scale);
        }
    }
    fn tensorOf(name_: []const u8, out: usize, in: usize) exported.catalog.Tensor {
        var t: exported.catalog.Tensor = .{ .name = name_, .file = 0, .type = null, .kind = "", .n_dims = 2, .offset = 0, .bytes = 0 };
        t.shape[0] = out;
        t.shape[1] = in;
        return t;
    }
    fn refused(a: *const Adapter, m: *Model, err: anyerror, trouble: []const u8) anyerror {
        const what = trouble[0..@min(trouble.len, 100)];
        return switch (err) {
            error.WorkspaceFull => err,
            error.AdapterTensorUnknown => if (m.experts > 0 and std.mem.indexOf(u8, trouble, ".experts.") != null)
                m.no("the adapter {s} changes single experts, which only an export can bake in", .{a.name()})
            else
                m.no("the adapter {s} does not fit this model: {s}", .{ a.name(), what }),
            error.AdapterShapeWrong => m.no("the adapter {s} does not fit this model: {s}", .{ a.name(), what }),
            error.AdapterFeatureUnsupported, error.AdapterKindUnsupported => m.no("the adapter {s} uses something that is not known here: {s}", .{ a.name(), what }),
            else => m.no("the adapter {s} can not be read: {s}", .{ a.name(), what }),
        };
    }

    /// The matrices that lie, one below the other, in a tensor of the file.
    const Place = struct {
        to: [3]*Matrix,
        count: usize,
        fn list(p: *const Place) []const *Matrix {
            return p.to[0..p.count];
        }
    };
    fn find(m: *Model, name_: []const u8) ?Place {
        if (!std.mem.startsWith(u8, name_, "blk.") or !std.mem.endsWith(u8, name_, ".weight")) return null;
        const rest = name_[4 .. name_.len - 7];
        const dot = std.mem.indexOfScalar(u8, rest, '.') orelse return null;
        const i = std.fmt.parseInt(usize, rest[0..dot], 10) catch return null;
        if (i >= m.layers.len) return null;
        const l = &m.layers[i];
        const part = std.meta.stringToEnum(enum { attn_q, attn_k, attn_v, attn_qkv, attn_output, ffn_gate, ffn_up, ffn_down, attn_gate, ssm_alpha, ssm_beta, ssm_out }, rest[dot + 1 ..]) orelse return null;
        const forward = l.router.out == 0;
        const one: *Matrix = switch (part) {
            .attn_qkv => if (m.family.joined) return .{ .to = .{ &l.q, &l.k, &l.v }, .count = 3 } else &l.mixed,
            .attn_gate => &l.zed,
            .ssm_alpha => &l.alpha,
            .ssm_beta => &l.beta,
            .ssm_out => if (m.carries(i)) &l.o else return null,
            .ffn_up => if (m.family.joined_gate) return .{ .to = .{ &l.gate, &l.up, undefined }, .count = 2 } else if (forward) &l.up else return null,
            .attn_q => &l.q,
            .attn_k => &l.k,
            .attn_v => &l.v,
            .attn_output => if (m.carries(i)) return null else &l.o,
            .ffn_gate => if (forward) &l.gate else return null,
            .ffn_down => if (forward) &l.down else return null,
        };
        // Layers of other kinds do not have it.
        if (one.out == 0) return null;
        return .{ .to = .{ one, undefined, undefined }, .count = 1 };
    }
    fn hang(a: *Adapter, m: *Model, space: *exported.Storage, index: usize, name_: []const u8, down: Matrix, up: Matrix, scale: f32) !void {
        const place = find(m, name_) orelse return m.no("the adapter {s} changes {s}, which can not be changed here", .{ a.name(), name_ });
        var rows: usize = 0;
        for (place.list()) |t| rows += t.out;
        if (down.in != place.to[0].in or up.out != rows or up.in != down.out or down.out > model.most_rank)
            return m.no("the adapter {s} does not fit this model: {s}", .{ a.name(), name_ });
        if (!std.math.isFinite(scale)) return a.broken(m);
        var first: usize = 0;
        for (place.list()) |t| {
            const list = try space.take(model.Added, t.added.len + 1);
            @memcpy(list[0..t.added.len], t.added);
            list[t.added.len] = .{ .adapter = index, .down = down, .up = up.some(first, t.out), .scale = scale };
            t.added = list;
            first += t.out;
        }
        a.count += 1;
        a.print = std.hash.Wyhash.hash(std.hash.Wyhash.hash(a.print, down.bytes), up.bytes) +% @as(u32, @bitCast(scale));
    }
};
