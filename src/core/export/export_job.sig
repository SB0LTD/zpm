//! One export from start to finish: reads a model (and an adapter), plans the
//! output files, writes, checks and names them. Memory is one buffer the
//! caller gives; the model itself is streamed.
const std = @import("std");
const catalog = @import("catalog.sig");
const convert = @import("convert.sig");
const disk = @import("disk.sig");
const experts = @import("experts.sig");
const gguf = @import("gguf_header.sig");
const imatrix = @import("imatrix.sig");
const json = @import("json_view.sig");
const keys = @import("model_keys.sig");
const lora = @import("lora.sig");
const map = @import("model_map.sig");
const mix = @import("mix.sig");
const partial = @import("partial_file.sig");
const quantize = @import("quantize.sig");
const small_formats = @import("small_formats.sig");
const q4nx = @import("q4nx.sig");
const storage = @import("storage.sig");
const db = @import("db_file");
const pull = @import("json_pull");
const Sha256 = @import("sha256").Sha256;
const Out = convert.Out;
const Type = quantize.Type;
pub const Quality = mix.Quality;

/// Raise when the bytes of an output change, so that half-written files from
/// an older version are not continued.
const version = "sbai export 1";

pub const Method = enum {
    /// The whole model as GGUF, an adapter merged in.
    gguf,
    /// The whole model as safetensors in 16 or 32 bits, an adapter merged in.
    merged,
    /// Only the adapter, as GGUF.
    adapter_gguf,
    /// Only the adapter: its files copied.
    adapter,
    /// A GGUF as model.q4nx, for AMD's neural processor.
    npu,
};

pub const Options = struct {
    /// Folder with config.json and safetensors, or a GGUF file.
    source: []const u8,
    adapter: ?[]const u8 = null,
    /// Folder to write into; made when its parent exists.
    output: []const u8,
    /// Start of the file names and the model's name in the file.
    name: []const u8,
    method: Method = .gguf,
    qualities: []const Quality = &.{.q4_k_m},
    /// For `merged`: the number type, or null to keep each tensor's own.
    weights: ?Type = null,
    /// For `merged`, in its place: matrices in 8 or 4 bits, as other programs
    /// read them. Those that are `measured` take the largest input of each
    /// matrix from `importance`, a file that matrix_maker wrote.
    small: ?small_formats.Kind = null,
    importance: ?[]const u8 = null,
    /// Largest size of one file; 0 for a single file (safetensors: 5 GB).
    split_bytes: u64 = 0,
    replace: bool = false,
    @"resume": bool = true,
    verify: bool = true,
    /// Allows making new types from weights that are already rounded, also
    /// from the safetensors in 8 and 4 bits that are written here.
    requantize: bool = false,
    /// Leaves out the extra prediction layers.
    drop_extra: bool = false,
    /// From a model made of experts, GGUF to GGUF or safetensors to
    /// safetensors: so many of 100 are left out of each layer. Every tensor
    /// keeps its type, so nothing is rounded again, and a GGUF has no type in
    /// its name. An importance
    /// matrix of the whole model loses the same experts and is written as
    /// NAME.imatrix.gguf, for making new types from the smaller file later.
    leave_out: u32 = 0,
    /// Which ones: what tools/expert_check.sig wrote. A plan needs none.
    expert_report: ?[]const u8 = null,
    /// Only plan: sizes and types are reported, nothing is written.
    plan_only: bool = false,
    /// With `plan_only`: the importance matrix is made before the export
    /// itself, so that there is none yet is no fault.
    matrix_later: bool = false,
    threads: u32 = 8,
};

pub const Phase = enum { loading, exporting, verifying, complete, failed, cancelled };
pub const Event = struct {
    phase: Phase,
    stage: []const u8 = "",
    /// Output "file" of "files"; a split set counts as one.
    file: u32 = 0,
    files: u32 = 0,
    done: u64 = 0,
    total: u64 = 0,
};
pub const Watcher = struct {
    context: *anyopaque,
    report: *const fn (*anyopaque, *const Event) void,
    /// Something the user should know that does not stop the export.
    note: *const fn (*anyopaque, []const u8) void,
    /// A finished file and its size; `planned` when nothing was written.
    output: *const fn (*anyopaque, path: []const u8, bytes: u64, planned: bool) void,
    stop: *const fn (*anyopaque) bool,
    /// Memory of so many bytes for the one GGUF that is asked for, instead of
    /// a file; `output` is not used then. Null: none, `error.WorkspaceFull`.
    room: ?*const fn (*anyopaque, bytes: u64) ?[]u8 = null,
    /// The source is a GGUF whose experts can be left out: how many a layer
    /// has, and how many a token goes to.
    experts: ?*const fn (*anyopaque, all: u32, used: u32) void = null,
};

pub const Error = error{
    AlreadyQuantized,
    AdapterIntoGguf,
    AdapterNeeded,
    SourceNotModel,
    TypeNotForThis,
    OutputIsSource,
    OutputFolder,
    VerifyFailed,
    EmptyTensor,
    BadName,
    NothingChosen,
    NoExperts,
    TooFewExperts,
    SameName,
    ImportanceOld,
    MeasureNeeded,
    NothingToPack,
    NpuFromGguf,
    NotForNpu,
} || experts.Error || disk.PathError || catalog.Error || convert.Error || gguf.WriteError || imatrix.Error || keys.Error || lora.Error || map.Error;

pub const Job = struct {
    options: Options,
    space: *storage.Storage,
    watcher: Watcher,
    base: catalog.Catalog = .{},
    adapter: ?lora.Adapter = null,
    matrix: ?imatrix.Matrix = null,
    tables: *quantize.Tables = undefined,
    config: ?map.Config = null,
    map_result: ?map.Map = null,
    /// Metadata shared by all files of the job.
    prelude: []const u8 = "",
    prelude_keys: u64 = 0,
    /// Experts of a layer that stay; 0: all.
    stay: u32 = 0,
    /// How many there were, and how many a token goes to. Given at the start:
    /// the source is no model but its importance matrix.
    crowd: struct { all: u32 = 0, used: u32 = 0 } = .{},
    /// What an error is about: a tensor, setting or path.
    trouble: []const u8 = "",
    event: Event = .{ .phase = .loading },
    stopped: bool = false,
    /// The source holds matrices of this kind, which are read as numbers.
    unpacked: ?small_formats.Kind = null,

    pub fn init(options: Options, space: *storage.Storage, watcher: Watcher) Job {
        return .{ .options = options, .space = space, .watcher = watcher };
    }

    /// Does the whole export. On an error `describe` tells what went wrong;
    /// unfinished files are gone, files finished before stay.
    pub fn run(j: *Job) Error!void {
        defer j.close();
        j.everything() catch |err| {
            j.event.phase = if (err == error.Cancelled) .cancelled else .failed;
            j.findTrouble();
            return err;
        };
    }
    fn everything(j: *Job) Error!void {
        const o = &j.options;
        for ([_]?[]const u8{ o.source, o.adapter, o.output, o.importance }) |p| if (p) |path| {
            j.trouble = path;
            try disk.checkPath(path);
        };
        if (o.name.len == 0 or o.name.len > 200 or std.mem.indexOfAny(u8, o.name, "/\\:*?\"<>|") != null) {
            j.trouble = o.name;
            return error.BadName;
        }
        for (o.name) |ch| if (ch < 32) return error.BadName;
        j.trouble = "";
        if (o.leave_out != 0) {
            if (o.method != (if (isGguf(o.source)) Method.gguf else Method.merged)) return error.NoExperts;
            if (o.method == .gguf) if (std.ascii.eqlIgnoreCase(o.name, lastPart(o.source)[0 .. lastPart(o.source).len - 5])) return error.SameName;
            // Its types are those of the source.
            o.qualities = &.{.f32};
        }
        j.stage("Reading the model");
        switch (o.method) {
            .gguf => try j.runGguf(),
            .merged => try j.runMerged(),
            .adapter_gguf => try j.runAdapterGguf(),
            .adapter => try j.runAdapterCopy(),
            .npu => try j.runNpu(),
        }
        j.event.phase = .complete;
        j.event.stage = "Done";
        j.watcher.report(j.watcher.context, &j.event);
    }

    fn close(j: *Job) void {
        j.base.close();
        if (j.adapter) |*a| a.close();
        if (j.matrix) |*m| m.close();
    }
    /// The part that failed knows the name.
    fn findTrouble(j: *Job) void {
        if (j.trouble.len != 0) return;
        if (j.adapter) |*a| if (a.trouble.len != 0) {
            j.trouble = a.trouble;
            return;
        };
        if (j.matrix) |*m| if (m.trouble.len != 0) {
            j.trouble = m.trouble;
            return;
        };
        if (j.base.trouble.len != 0) {
            j.trouble = j.base.trouble;
        } else if (j.config) |*c| j.trouble = c.trouble;
    }
    fn stage(j: *Job, text: []const u8) void {
        j.event.stage = text;
        j.watcher.report(j.watcher.context, &j.event);
    }
    fn note(j: *Job, comptime format: []const u8, args: anytype) Error!void {
        const mark = j.space.mark();
        defer j.space.release(mark);
        j.watcher.note(j.watcher.context, try j.space.print(format, args));
    }
    fn checkStop(j: *Job) Error!void {
        if (j.watcher.stop(j.watcher.context)) return error.Cancelled;
    }
    fn step(raw: *anyopaque, bytes: u64) bool {
        const j: *Job = @ptrCast(@alignCast(raw));
        j.event.done += bytes;
        j.watcher.report(j.watcher.context, &j.event);
        return j.watcher.stop(j.watcher.context);
    }

    /// Like `step`, for bytes that are only looked at.
    fn looked(raw: *anyopaque, _: u64) bool {
        const j: *Job = @ptrCast(@alignCast(raw));
        return j.watcher.stop(j.watcher.context);
    }

    // ---- reading ----

    fn isGguf(path: []const u8) bool {
        return path.len > 5 and std.ascii.eqlIgnoreCase(path[path.len - 5 ..], ".gguf");
    }
    fn openCheckpoint(j: *Job) Error!void {
        const o = &j.options;
        if (isGguf(o.source)) return error.SourceNotModel;
        try j.base.openFolder(o.source, j.space);
        try j.unpack();
        if (o.adapter) |folder| {
            j.adapter = .{};
            try j.adapter.?.open(folder, &j.base, j.space);
            const a = &j.adapter.?;
            const mine = lastPart(a.base_name);
            const theirs = lastPart(o.source);
            if (mine.len != 0 and !std.ascii.eqlIgnoreCase(mine, theirs)) try j.note("The adapter was trained on \"{s}\"; it is being applied to \"{s}\". All shapes fit.", .{ mine, theirs });
        }
        try j.checkStop();
    }
    /// Matrices in 8 or 4 bits, as compressed-tensors writes them, are opened
    /// when that was asked for.
    fn unpack(j: *Job) Error!void {
        const text = catalog.readText(try j.space.print("{s}/config.json", .{j.options.source}), j.space) catch return;
        const told = (json.Value.parse(text) orelse return).get("quantization_config") orelse return;
        j.trouble = "quantization_config";
        const kind = small_formats.readConfig(told) orelse return error.ModelQuantized;
        if (!j.options.requantize) return error.ModelQuantized;
        j.trouble = "";
        try j.base.unpack(kind, j.space);
        j.unpacked = kind;
        try j.note("The matrices of this model are in {s} and were rounded once already.", .{kind.label()});
    }
    /// A JSON object with another value for a key, or without it.
    fn edited(j: *Job, text: []const u8, name: []const u8, value: ?[]const u8) Error![]const u8 {
        var w = pull.Writer.init(try j.space.take(u8, text.len + name.len + 16 + if (value) |v| v.len else 0));
        w.beginObject();
        var it = (json.Value.parse(text) orelse return error.ModelConfigBad).members();
        while (it.next()) |m| if (!std.mem.eql(u8, m.key, name)) {
            w.key(m.key);
            w.raw(m.value.raw);
        };
        if (value) |v| {
            w.key(name);
            w.raw(v);
        }
        w.endObject();
        return if (w.overflow) error.WorkspaceFull else w.bytes();
    }
    fn readConfig(j: *Job) Error!void {
        if (j.config != null) return;
        const path = try j.space.print("{s}/config.json", .{j.options.source});
        j.trouble = path;
        const whole = try catalog.readText(path, j.space);
        const text = if (j.unpacked == null) whole else try j.edited(whole, "quantization_config", null);
        j.config = try map.Config.read(text, &j.trouble);
        j.trouble = "";
        j.map_result = try map.build(&j.base, &j.config.?, j.options.drop_extra, &j.trouble, j.space);
    }
    fn lastPart(path: []const u8) []const u8 {
        const p = std.mem.trimEnd(u8, path, "/\\");
        return p[if (std.mem.lastIndexOfAny(u8, p, "/\\")) |i| i + 1 else 0..];
    }

    fn startPrelude(j: *Job) Error!gguf.Builder {
        // Twice what the largest vocabularies need.
        const room = try j.space.take(u8, @min(64 << 20, (j.space.bytes.len - j.space.used) / 4));
        return gguf.Builder.init(room);
    }
    fn endPrelude(j: *Job, b: *gguf.Builder) Error!void {
        if (b.failed) |err| return err;
        j.prelude = b.buf[24..b.len];
        j.prelude_keys = b.keys;
    }

    // ---- GGUF of a model ----

    fn runGguf(j: *Job) Error!void {
        const o = &j.options;
        if (o.qualities.len == 0) return error.NothingChosen;
        var outs: []const Out = &.{};
        var model = mix.Model{ .blocks = 0 };
        var b: gguf.Builder = undefined;
        // (a matrix may have any name)
        const whole = j.crowd.all == 0;
        if (!whole or isGguf(o.source)) {
            if (o.adapter != null) return error.AdapterIntoGguf;
            try j.base.openGguf(o.source, 256 << 20, j.space);
            outs = try j.outsOfGguf(&model);
            // Whether the matrix fits is known before anything is written.
            if (whole and j.stay != 0) if (o.importance) |path| try j.cutMatrix(path, true);
            b = try j.startPrelude();
            for (j.base.gguf.?.keys) |*k| {
                if (j.stay != 0) {
                    if (std.mem.endsWith(u8, k.name, ".expert_count")) b.number(k.name, u32, j.stay) else if (!std.mem.startsWith(u8, k.name, "split.") and !std.mem.eql(u8, k.name, "general.alignment") and !std.mem.eql(u8, k.name, "general.size_label")) b.copyKey(k);
                    continue;
                }
                if (std.mem.eql(u8, k.name, "general.file_type") or std.mem.eql(u8, k.name, "general.quantization_version") or std.mem.eql(u8, k.name, "general.alignment") or std.mem.startsWith(u8, k.name, "split.")) continue;
                if (o.importance != null and std.mem.startsWith(u8, k.name, "quantize.imatrix.")) continue;
                b.copyKey(k);
            }
        } else {
            try j.openCheckpoint();
            if (try j.headConfig()) |text| return j.runHead(text);
            try j.readConfig();
            const c = &j.config.?;
            const m = &j.map_result.?;
            outs = m.tensors;
            const kv = try c.valueHeads();
            model = .{
                .blocks = m.blocks,
                .heads = @intCast(try c.size("num_attention_heads")),
                // The mixing rule looks at the first layer only.
                .kv_heads = if (c.arch == .lfm3 and std.mem.eql(u8, c.layerType(0) orelse "", "conv")) 0 else kv,
                .experts = if (c.any(&.{ "num_local_experts", "num_experts" })) |v| std.math.cast(u32, v.int() orelse 0) orelse 0 else 0,
            };
            const sampling: ?json.Value = if (catalog.readText(try j.space.print("{s}/generation_config.json", .{o.source}), j.space)) |text| json.Value.parse(text) else |_| null;
            b = try j.startPrelude();
            try keys.writeModel(&b, c, m, &j.base, o.name, sampling, j.space);
            j.trouble = "";
            try keys.writeTokenizer(&b, c, o.adapter, o.source, &j.trouble, j.space);
            j.trouble = "";
            // (the name that others give the block of such a model, too)
            var key: [80]u8 = undefined;
            if (keys.blockSize(c, o.source)) |n| b.number(std.fmt.bufPrint(&key, "{s}.block_size", .{c.arch.name()}) catch unreachable, u32, n);
            if (try j.pooling()) |kind| {
                b.number(std.fmt.bufPrint(&key, "{s}.pooling_type", .{c.arch.name()}) catch unreachable, u32, kind);
                try j.note("This model turns texts into vectors. The file is for programs that search with it; the chat has no use for it.", .{});
            }
            if (j.adapter) |*a| {
                const lost = try j.unusedTraining(a, outs);
                if (lost > 0) try j.note("{d} trained tensors belong to parts that this file does not hold, and are left out.", .{lost});
            }
            const window = c.get("sliding_window") != null and (c.arch == .llama or ((c.arch == .qwen2 or c.arch == .qwen3 or c.arch == .qwen3moe) and if (c.get("use_sliding_window")) |v| v.boolean() orelse false else false));
            if (window) try j.note("This model looks back over a limited window. Other programs may let it look back over the whole text.", .{});
            if (m.skipped > 0) try j.note("{d} tensors for pictures, sound or left-out layers are not part of a text model file.", .{m.skipped});
            // The engine of the plain families opens every type (src/decoder).
            const runs: ?[]const u8 = switch (c.arch) {
                .lfm3 => "LFM3",
                .qwen35 => "Qwen3.5",
                .qwen4exp => "Qwen4",
                .llama, .qwen2, .qwen3, .qwen2moe, .qwen3moe, .granite, .granitemoe, .phi3, .gemma2, .gemma3 => null,
            };
            if (runs) |engine| for (o.qualities) |q| switch (q) {
                .q4_k_m, .q4_k_s, .q6_k => if (c.arch == .qwen4exp) try j.note("The built-in Qwen4 engine runs its own mixed files only; {s} files are for other programs.", .{q.label()}),
                else => try j.note("The built-in {s} engine does not read {s} files; they are for other programs.", .{ engine, q.label() }),
            };
        }
        // (without some experts nothing is rounded, so nothing is weighed)
        if (o.importance) |path| if (j.stay == 0) {
            j.matrix = .{};
            try j.matrix.?.open(path, j.space);
            const m = &j.matrix.?;
            b.string("quantize.imatrix.file", lastPart(path));
            if (m.dataset.len != 0) b.string("quantize.imatrix.dataset", lastPart(m.dataset));
            b.number("quantize.imatrix.entries_count", u32, m.count);
            if (m.chunks) |n| b.number("quantize.imatrix.chunks_count", u32, n);
        };
        try j.endPrelude(&b);
        for (outs) |*t| {
            if (std.mem.eql(u8, t.name, "output.weight")) model.tied = false;
            if (mix.isValue(t.name)) model.value_tensors += 1;
        }

        // Plan every file before the first byte is written.
        const types = try j.space.take([]Type, o.qualities.len);
        for (types, o.qualities) |*list, q| list.* = try j.chooseTypes(outs, q, model);
        const mark = j.space.mark();
        try j.writeSet(outs, types, false);
        if (whole and j.stay != 0) if (o.importance) |path| {
            j.space.release(mark);
            try j.cutMatrix(path, false);
        };
    }

    /// The folder holds no model but a head that guesses for one (EAGLE-3 or
    /// DSpark, ../../train/ahead_file.sig): its configuration.
    fn headConfig(j: *Job) Error!?[]const u8 {
        const path = try j.space.print("{s}/config.json", .{j.options.source});
        const text = catalog.readText(path, j.space) catch return null;
        const names = (json.Value.parse(text) orelse return null).get("architectures") orelse return null;
        var it = names.items();
        const name = (it.next() orelse return null).word() orelse return null;
        return if (std.mem.indexOf(u8, name, "Eagle3") != null or std.mem.indexOf(u8, name, "DSpark") != null) text else null;
    }
    /// One file with all of the head: the tensors under their own names and as
    /// they are, the configuration, and the words that it knows.
    fn runHead(j: *Job, text: []const u8) Error!void {
        const o = &j.options;
        if (j.adapter != null) return error.AdapterIntoGguf;
        var b = try j.startPrelude();
        b.string("general.architecture", "drafter-head");
        b.string("general.name", o.name);
        b.string("sbai.head.config", text);
        const outs = try j.space.take(Out, j.base.tensors.len);
        var n: usize = 0;
        for (j.base.tensors, 0..) |*t, i| {
            if (std.mem.eql(u8, t.name, "t2d")) continue;
            j.trouble = t.name;
            if (std.mem.eql(u8, t.name, "d2t")) {
                // How far each word's number is from its place.
                if (t.type != .i64) return error.SourceNotModel;
                const bytes = try j.space.take(u8, std.math.cast(usize, t.bytes) orelse return error.WorkspaceFull);
                try j.base.read(@intCast(i), 0, bytes);
                b.array("sbai.head.words", .u32, bytes.len / 8);
                for (0..bytes.len / 8) |k| b.value(u32, std.math.cast(u32, @as(i64, @intCast(k)) +% std.mem.readInt(i64, bytes[8 * k ..][0..8], .little)) orelse return error.SourceNotModel);
                continue;
            }
            if (t.type == null or t.n_dims == 0 or t.n_dims > 2) return error.SourceNotModel;
            const piece = try j.space.take(convert.Piece, 1);
            piece[0] = .{ .tensor = @intCast(i), .rows = t.rows() };
            outs[n] = .{ .name = t.name, .n_dims = t.n_dims, .pieces = piece };
            for (0..t.n_dims) |d| outs[n].dims[d] = t.shape[t.n_dims - 1 - d];
            n += 1;
        }
        j.trouble = "";
        try j.endPrelude(&b);
        const kinds = try j.space.take(Type, n);
        for (kinds, outs[0..n]) |*kind, *t| kind.* = j.sourceType(t).?;
        const types = try j.space.take([]Type, 1);
        types[0] = kinds;
        // Whatever type was asked for: there is one file, in the numbers it has.
        o.qualities = o.qualities[0..1];
        try j.writeSet(outs[0..n], types, false);
    }

    /// The importance matrix without the rows of the experts that went.
    /// `look`: only finds out whether that can be done.
    fn cutMatrix(j: *Job, path: []const u8, look: bool) Error!void {
        const Silent = struct {
            fn output(_: *anyopaque, _: []const u8, _: u64, _: bool) void {}
        };
        const mark = j.space.mark();
        var o = j.options;
        o.source = path;
        o.name = try j.space.print("{s}.imatrix", .{o.name});
        o.importance = null;
        o.split_bytes = 0;
        var watcher = j.watcher;
        if (look) {
            o.plan_only = true;
            watcher.output = &Silent.output;
        }
        var other = Job.init(o, j.space, watcher);
        other.crowd = j.crowd;
        defer other.close();
        other.runGguf() catch |err| {
            other.findTrouble();
            j.trouble = if (other.trouble.len != 0) other.trouble else path;
            return if (err == error.NotGguf) error.ImportanceOld else err;
        };
        // What it took is read no more; closing only needs the handles.
        j.space.release(mark);
    }

    /// Trained tensors that no output is made from.
    fn unusedTraining(j: *Job, a: *const lora.Adapter, outs: []const Out) Error!u32 {
        const mark = j.space.mark();
        defer j.space.release(mark);
        const used = try j.space.take(bool, j.base.tensors.len);
        @memset(used, false);
        for (outs) |*t| {
            for (t.pieces) |p| used[p.tensor] = true;
            if (t.beside) |b| used[b] = true;
        }
        var n: u32 = 0;
        for (used, a.changed, a.replaced) |u, c, r| if (!u and (c != 0 or r != 0)) {
            n += 1;
        };
        return n;
    }

    fn outsOfGguf(j: *Job, model: *mix.Model) Error![]const Out {
        const h = &j.base.gguf.?;
        const arch = if (h.find("general.architecture")) |k| k.str() orelse "" else "";
        const names = [_][]const u8{ "block_count", "attention.head_count", "attention.head_count_kv", "expert_count", "expert_used_count" };
        var used: u32 = 0;
        const into = [_]*u32{ &model.blocks, &model.heads, &model.kv_heads, &model.experts, &used };
        for (names, into) |name, place| {
            const k = h.find(try j.space.print("{s}.{s}", .{ arch, name })) orelse continue;
            var v = k.unsigned();
            if (k.items()) |list| {
                var it = list;
                v = it.nextUnsigned();
            }
            place.* = std.math.cast(u32, v orelse 0) orelse 0;
        }
        const outs = try j.space.take(Out, j.base.tensors.len);
        for (outs, j.base.tensors, 0..) |*out, *t, i| {
            const piece = try j.space.take(convert.Piece, 1);
            piece[0] = .{ .tensor = @intCast(i), .rows = t.rows() };
            out.* = .{ .name = t.name, .n_dims = t.n_dims, .pieces = piece };
            for (0..t.n_dims) |d| out.dims[d] = t.shape[t.n_dims - 1 - d];
        }
        const a_matrix = j.crowd.all != 0;
        const many = if (a_matrix) j.crowd.all else if (experts.knows(arch)) model.experts else 0;
        if (a_matrix) used = j.crowd.used;
        if (many > 0 and !a_matrix) if (j.watcher.experts) |tell| tell(j.watcher.context, many, used);
        if (j.options.leave_out != 0) try j.leaveOut(outs, many, used);
        std.mem.sortUnstable(Out, outs, {}, struct {
            fn less(_: void, a: Out, b: Out) bool {
                return mix.before(a.name, b.name);
            }
        }.less);
        return outs;
    }

    /// The experts are the last dimension of their tensors and the router has a
    /// row for each, so those that stay are copied as they are, whatever type
    /// they have: a block never holds parts of two rows. An importance matrix
    /// has a row for each expert too, but one for all in front of the router.
    fn leaveOut(j: *Job, outs: []Out, many: u32, used: u32) Error!void {
        const o = &j.options;
        const a_matrix = j.crowd.all != 0;
        if (many == 0) return error.NoExperts;
        const stay = experts.staying(many, used, o.leave_out) orelse return error.TooFewExperts;
        var report: ?experts.Report = null;
        if (o.expert_report) |path| {
            j.trouble = path;
            report = try experts.read(try catalog.readText(path, j.space), j.space);
            var bytes: u64 = 0;
            for (j.base.file_sizes) |s| bytes += s;
            const r = &report.?;
            if (r.experts != many or r.used != used or r.stay != stay or (!a_matrix and r.made.bytes != bytes)) return error.ExpertReport;
        } else if (!o.plan_only) return error.ExpertReport;
        var routers: usize = 0;
        var matrices: usize = 0;
        for (outs) |*t| {
            const part = (if (a_matrix) experts.partOfMatrix(t.name) else experts.partOf(t.name)) orelse continue;
            j.trouble = t.name;
            if (t.n_dims < 2 or t.dims[t.n_dims - 1] != many) return if (a_matrix) error.ImportanceSize else error.NoExperts;
            const kept: ?[]const u32 = if (report) |*r| (r.of(mix.layerOf(t.name)) orelse return error.ExpertReport).kept else null;
            const rows = t.rows() / many;
            const pieces = try j.space.take(convert.Piece, stay);
            for (pieces, 0..) |*p, i| p.* = .{ .tensor = t.pieces[0].tensor, .first = rows * if (kept) |k| k[i] else i, .rows = rows };
            t.pieces = pieces;
            t.dims[t.n_dims - 1] = stay;
            switch (part) {
                .router => routers += 1,
                .experts => matrices += 1,
            }
        }
        j.trouble = "";
        j.stay = @intCast(stay);
        // (it lacks what its texts never came to)
        if (a_matrix) return if (matrices == 0) error.ImportanceSize else {};
        // Old files have a tensor for each expert.
        if (routers == 0 or matrices != 3 * routers) return error.NoExperts;
        j.crowd = .{ .all = many, .used = used };
        try j.note("{d} of {d} experts stay in each of {d} layers.", .{ stay, many, routers });
    }

    fn sourceType(j: *Job, t: *const Out) ?Type {
        if (t.pieces.len == 0) return null;
        return j.base.tensors[t.pieces[0].tensor].type;
    }

    fn chooseTypes(j: *Job, outs: []const Out, q: Quality, model: mix.Model) Error![]Type {
        const from_gguf = j.base.gguf != null;
        const list = try j.space.take(Type, outs.len);
        var mixer = mix.Mixer{ .quality = q, .model = model, .importance = j.matrix != null };
        for (outs, list) |*t, *kind| {
            const source = j.sourceType(t);
            if (j.stay != 0) {
                kind.* = source.?;
                continue;
            }
            const now: Type = if (from_gguf) source.? else if (mix.staysFull(t.name, t.n_dims)) .f32 else if (!q.base().quantized()) q.base() else if (source == .bf16) .bf16 else .f16;
            kind.* = if (now == .f32 and !from_gguf) .f32 else mixer.pick(t.name, t.cols(), if (t.dims[3] > 1) 4 else if (t.dims[2] > 1) 3 else if (t.dims[1] > 1) 2 else 1, now);
            if (from_gguf and kind.* != source.? and source.?.quantized() and !j.options.requantize) {
                j.trouble = t.name;
                return error.AlreadyQuantized;
            }
            if (mix.needsImportance(q, t.name, kind.*) and j.matrix == null and !(j.options.plan_only and j.options.matrix_later)) {
                j.trouble = q.label();
                return error.ImportanceNeeded;
            }
        }
        return list;
    }

    // ---- GGUF of an adapter ----

    fn runAdapterGguf(j: *Job) Error!void {
        const o = &j.options;
        if (o.adapter == null) return error.AdapterNeeded;
        if (o.qualities.len == 0) return error.NothingChosen;
        for (o.qualities) |q| switch (q) {
            .q8_0, .f16, .bf16, .f32 => {},
            else => {
                j.trouble = q.label();
                return error.TypeNotForThis;
            },
        };
        try j.openCheckpoint();
        try j.readConfig();
        const a = &j.adapter.?;
        if (a.dora) {
            a.trouble = "DoRA magnitudes";
            return error.AdapterNotForGguf;
        }
        if (a.replacements > 0) {
            a.trouble = "fully trained modules (modules_to_save)";
            return error.AdapterNotForGguf;
        }
        const outs = try j.space.take(Out, a.targets.len * 2 + 2);
        var n: usize = 0;
        var covered: usize = 0;
        var low: u32 = std.math.maxInt(u32);
        var high: u32 = 0;
        for (j.map_result.?.tensors) |*t| {
            const rank = try a.rankOf(t) orelse continue;
            if (n + 2 > outs.len) return error.AdapterNotForGguf;
            for (t.pieces) |p| if (a.target(p.tensor) != null) {
                covered += 1;
            };
            const turned = if (a.target(t.pieces[0].tensor)) |x| x.embedding else false;
            outs[n] = .{ .name = try j.space.print("{s}.lora_a", .{t.name}), .n_dims = 2, .pieces = t.pieces, .columns = t.columns, .half = .a, .dims = if (turned) .{ rank, t.rows(), 1, 1 } else .{ t.cols(), rank, 1, 1 } };
            outs[n + 1] = .{ .name = try j.space.print("{s}.lora_b", .{t.name}), .n_dims = 2, .pieces = t.pieces, .half = .b, .dims = .{ rank, if (turned) t.cols() else t.rows(), 1, 1 } };
            a.largest = @max(a.largest, std.math.cast(usize, @max(outs[n].count(), outs[n + 1].count())) orelse return error.WorkspaceFull);
            n += 2;
            low = @min(low, rank);
            high = @max(high, rank);
        }
        a.largest *= 2;
        a.trouble = "";
        if (n == 0 or covered != a.targets.len) {
            a.trouble = "layers outside the text model";
            return error.AdapterNotForGguf;
        }
        if (low != high) try j.note("Ranks run from {d} to {d}. Programs that expect one rank for all layers may refuse the file.", .{ low, high });
        var b = try j.startPrelude();
        b.string("general.architecture", j.config.?.arch.name());
        b.string("general.type", "adapter");
        b.string("adapter.type", "lora");
        b.string("general.name", o.name);
        b.number("adapter.lora.alpha", f32, a.alpha);
        try j.endPrelude(&b);
        const types = try j.space.take([]Type, o.qualities.len);
        for (types, o.qualities) |*list, q| {
            list.* = try j.space.take(Type, n);
            for (list.*, outs[0..n]) |*kind, *t| kind.* = if (t.cols() % q.base().blockLen() == 0) q.base() else .f16;
        }
        try j.writeSet(outs[0..n], types, true);
    }

    // ---- writing GGUF ----

    const Part = struct { first: usize, end: usize, header: []const u8, infos: []gguf.TensorInfo, sizes: []u64, bytes: u64, path: []const u8 };

    fn planParts(j: *Job, outs: []const Out, types: []const Type, stem: []const u8, q: Quality) Error![]Part {
        const limit = if (j.options.split_bytes == 0) std.math.maxInt(u64) else j.options.split_bytes;
        // Where each file ends.
        var count: usize = 0;
        var ends: [catalog.max_files]usize = undefined;
        var held: u64 = j.prelude.len;
        var first: usize = 0;
        for (outs, types, 0..) |*t, kind, i| {
            const size = std.mem.alignForward(u64, try kind.rowBytes(t.cols()) * t.rows(), gguf.default_alignment) + t.name.len + 60;
            if (held + size > limit and i > first) {
                if (count + 1 == ends.len) return error.TooManyFiles;
                ends[count] = i;
                count += 1;
                first = i;
                held = 0;
            }
            held += size;
        }
        ends[count] = outs.len;
        count += 1;
        const parts = try j.space.take(Part, count);
        first = 0;
        for (parts, ends[0..count], 0..) |*part, end, no| {
            const infos = try j.space.take(gguf.TensorInfo, end - first);
            const sizes = try j.space.take(u64, end - first + 1);
            var at: u64 = 0;
            for (infos, sizes[1..], outs[first..end], types[first..end]) |*info, *size, *t, kind| {
                info.* = .{ .name = t.name, .dims = t.dims, .n_dims = t.n_dims, .type = kind, .offset = at };
                size.* = std.mem.alignForward(u64, try info.byteSize(), gguf.default_alignment);
                at += size.*;
            }
            var b = gguf.Builder.init(try j.space.take(u8, j.prelude.len + 1024 + 160 * infos.len));
            if (no == 0) {
                b.raw(j.prelude);
                b.keys += j.prelude_keys;
                if (j.stay == 0) {
                    b.number("general.quantization_version", u32, 2);
                    b.number("general.file_type", u32, q.fileType());
                }
            }
            if (count > 1) {
                b.number("split.no", u16, @intCast(no));
                b.number("split.count", u16, @intCast(count));
                b.number("split.tensors.count", i32, @intCast(outs.len));
            }
            for (infos) |*info| {
                j.trouble = info.name;
                b.tensor(info);
                if (b.failed) |err| return err;
            }
            j.trouble = "";
            const header = try b.finish();
            sizes[0] = header.len;
            const path = if (count == 1) try j.space.print("{s}/{s}.gguf", .{ j.options.output, stem }) else try j.space.print("{s}/{s}-{d:0>5}-of-{d:0>5}.gguf", .{ j.options.output, stem, no + 1, count });
            part.* = .{ .first = first, .end = end, .header = header, .infos = infos, .sizes = sizes, .bytes = header.len + at, .path = path };
            first = end;
        }
        return parts;
    }

    fn stemOf(j: *Job, q: Quality, is_adapter: bool) Error![]const u8 {
        if (j.stay != 0) return j.options.name;
        return j.space.print("{s}{s}-{s}", .{ j.options.name, if (is_adapter) "-lora" else "", q.label() });
    }

    fn writeSet(j: *Job, outs: []const Out, types: []const []Type, is_adapter: bool) Error!void {
        const o = &j.options;
        if (outs.len == 0) return error.SourceNotModel;
        const sets = try j.space.take([]Part, types.len);
        var total: u64 = 0;
        for (sets, types, o.qualities) |*parts, list, q| {
            parts.* = try j.planParts(outs, list, try j.stemOf(q, is_adapter), q);
            for (parts.*) |*p| total += p.bytes;
        }
        j.event = .{ .phase = .exporting, .files = @intCast(sets.len), .total = total };
        if (o.plan_only) {
            for (sets) |parts| for (parts) |*p| j.watcher.output(j.watcher.context, p.path, p.bytes, true);
            return;
        }
        var memory: ?[]u8 = null;
        if (j.watcher.room) |room| {
            if (sets.len != 1 or sets[0].len != 1) return error.TypeNotForThis;
            memory = room(j.watcher.context, total) orelse return error.WorkspaceFull;
        } else {
            try j.prepareFolder();
            var have: u64 = 0;
            for (sets) |parts| for (parts) |*p| {
                try j.checkTarget(p.path);
                have += leftBehind(p.path, j.space);
            };
            try j.checkSpace(total -| have);
        }
        var importance_size: u64 = 0;
        var widest: u64 = 0;
        for (outs) |*t| {
            widest = @max(widest, t.cols());
            for (t.pieces) |p| widest = @max(widest, j.base.tensors[p.tensor].cols());
            if (t.dims[1] > 1) importance_size = @max(importance_size, t.dims[0] * t.dims[2] * t.dims[3]);
        }
        j.tables = &(try j.space.take(quantize.Tables, 1))[0];
        j.tables.ready = false;
        for (types) |list| for (list) |kind| if (kind.needsTables() and !j.tables.ready) {
            j.stage("Building search tables");
            j.tables.build();
        };
        var converter = try convert.Converter.init(&j.base, if (j.adapter) |*a| a else null, j.tables, o.threads, widest, j.space);
        const importance = try j.space.take(f32, if (j.matrix == null) 0 else std.math.cast(usize, importance_size) orelse return error.WorkspaceFull);
        for (sets, types, o.qualities, 1..) |parts, list, q, no| {
            j.event.file = @intCast(no);
            j.event.phase = .exporting;
            const mark = j.space.mark();
            defer j.space.release(mark);
            const files = try j.space.take(partial.Partial, parts.len);
            for (files) |*f| f.* = .{};
            errdefer for (files) |*f| f.discard();
            for (files, parts) |*f, *part| {
                var sections: usize = 0;
                if (memory) |whole| f.hold(whole, part.sizes) else {
                    const key = try j.jobKey(part.header, outs[part.first..part.end]);
                    sections = try j.open(f, part.path, &key, part.sizes);
                }
                if (sections == 0) {
                    try f.write(part.header);
                    j.event.done += part.header.len;
                    sections = 1;
                }
                for (outs[part.first..part.end], list[part.first..part.end], part.infos, part.sizes[1..], 1..) |*t, kind, *info, size, section| {
                    if (section < sections) continue;
                    j.stage(t.name);
                    j.trouble = t.name;
                    var weights: ?[]const f32 = null;
                    if (j.matrix) |*m| if (kind.quantized() and t.n_dims >= 2) {
                        const room = importance[0..@intCast(t.dims[0] * t.dims[2] * t.dims[3])];
                        weights = m.get(t.name, room) catch |err| if (err == error.ImportanceSize and std.mem.eql(u8, t.name, "token_embd.weight")) null else return err;
                        if (weights == null and mix.needsImportance(q, t.name, kind)) return error.ImportanceNeeded;
                    };
                    const bytes = try info.byteSize();
                    try converter.write(t, kind, weights, f, @intCast(size - bytes), .{ .context = j, .step = &step });
                    j.trouble = "";
                }
                if (memory != null) {
                    if (!f.complete()) return error.VerifyFailed;
                    return;
                }
                if (o.verify) try j.verifyGguf(f, part);
                try f.seal();
            }
            for (files, parts) |*f, *part| {
                try f.publish();
                f.name_len = .{ 0, 0 };
                j.watcher.output(j.watcher.context, part.path, part.bytes, false);
            }
        }
    }

    fn open(j: *Job, f: *partial.Partial, path: []const u8, key: *const [32]u8, sizes: []const u64) Error!usize {
        const mark = j.space.mark();
        defer j.space.release(mark);
        const scratch = try j.space.take(u8, 1 << 20);
        j.trouble = path;
        const sections = try f.open(path, key, sizes, .{ .replace = j.options.replace, .@"resume" = j.options.@"resume" }, scratch);
        j.trouble = "";
        if (sections > 0) try j.note("Going on with {s}: {d} of {d} parts were already written.", .{ lastPart(path), sections, sizes.len });
        for (sizes[0..sections]) |s| j.event.done += s;
        return sections;
    }

    fn verifyGguf(j: *Job, f: *partial.Partial, part: *const Part) Error!void {
        const phase = j.event.phase;
        j.event.phase = .verifying;
        defer j.event.phase = phase;
        const mark = j.space.mark();
        defer j.space.release(mark);
        j.trouble = part.path;
        const back = try j.space.take(u8, part.header.len);
        try f.readBack(0, back);
        const h = try gguf.read(back, part.bytes, j.space);
        if (h.data != part.header.len or h.tensors.len != part.infos.len) return error.VerifyFailed;
        for (h.tensors, part.infos) |*a, *b| {
            if (!std.mem.eql(u8, a.name, b.name) or a.type != b.type or a.offset != b.offset or !std.mem.eql(u64, &a.dims, &b.dims)) return error.VerifyFailed;
        }
        const room = try j.space.take(u8, 8 << 20);
        var at: u64 = part.header.len;
        for (part.infos, part.sizes[1..], 1..) |*info, size, section| {
            j.stage(info.name);
            j.trouble = info.name;
            const whole = info.type.blockBytes();
            try j.verifySection(f, section, at, size, try info.byteSize(), room[0 .. room.len / whole * whole], info.type);
            at += size;
        }
        j.trouble = "";
    }
    /// Reads one section back: its checksum, and that no block holds broken
    /// numbers.
    fn verifySection(j: *Job, f: *partial.Partial, section: usize, start: u64, size: u64, data: u64, room: []u8, kind: ?Type) Error!void {
        var hash = std.hash.Wyhash.init(0);
        var at: u64 = 0;
        while (at < size) {
            const n: usize = @intCast(@min(room.len, size - at));
            try f.readBack(start + at, room[0..n]);
            hash.update(room[0..n]);
            if (kind) |k| if (at < data) quantize.checkBytes(k, room[0..@intCast(@min(n, data - at))]) catch return error.VerifyFailed;
            at += n;
            try j.checkStop();
        }
        if (hash.final() != try f.sectionHash(section)) return error.VerifyFailed;
    }

    /// A fingerprint of everything that decides the bytes of a file: its
    /// header, and samples of every source tensor, adapter and matrix.
    fn jobKey(j: *Job, header: []const u8, outs: []const Out) Error![32]u8 {
        var h = Sha256.init();
        h.update(version);
        h.update(header);
        for (outs) |*t| {
            if (t.values) |v| h.update(std.mem.sliceAsBytes(v));
            for (t.pieces) |*p| try sample(&h, &j.base, p.tensor, p.first);
            if (t.beside) |b| try sample(&h, &j.base, b, 0);
        }
        if (j.adapter) |*a| {
            for (a.files.tensors, 0..) |_, i| try sample(&h, &a.files, @intCast(i), 0);
            for (a.targets) |*t| h.update(std.mem.asBytes(&t.scale));
        }
        if (j.options.importance) |path| {
            h.update(path);
            var f = db.File.openReadShared(path) catch return error.MissingFile;
            defer f.close();
            const size = f.length() catch return error.FileReadFailed;
            h.update(std.mem.asBytes(&size));
            var bytes: [65536]u8 = undefined;
            for ([_]u64{ 0, size / 2, size -| bytes.len }) |at| h.update(bytes[0 .. partial.readAll(&f, at, &bytes) catch return error.FileReadFailed]);
        }
        return h.final();
    }
    fn sample(h: *Sha256, files: *catalog.Catalog, index: u32, row: u64) Error!void {
        const t = &files.tensors[index];
        h.update(std.mem.asBytes(&t.bytes));
        var bytes: [2048]u8 = undefined;
        const n: usize = @intCast(@min(t.bytes, bytes.len));
        const start = if (t.rows() == 0) 0 else t.bytes / t.rows() * row;
        for ([_]u64{ start, t.bytes / 2 }) |at| {
            try files.read(index, @min(at, t.bytes - n), bytes[0..n]);
            h.update(bytes[0..n]);
        }
    }

    // ---- places ----

    fn prepareFolder(j: *Job) Error!void {
        if (disk.makeFolder(j.options.output)) return;
        j.trouble = j.options.output;
        return error.OutputFolder;
    }
    fn samePath(a: []const u8, b: []const u8) bool {
        if (a.len != b.len) return false;
        for (a, b) |x, y| {
            const p = if (x == '\\') '/' else std.ascii.toLower(x);
            const q = if (y == '\\') '/' else std.ascii.toLower(y);
            if (p != q) return false;
        }
        return true;
    }
    fn checkTarget(j: *Job, path: []const u8) Error!void {
        j.trouble = path;
        for (j.base.file_names) |n| if (samePath(n, path)) return error.OutputIsSource;
        if (j.adapter) |*a| for (a.files.file_names) |n| if (samePath(n, path)) return error.OutputIsSource;
        if (!j.options.replace and partial.exists(path)) return error.OutputExists;
        j.trouble = "";
    }
    fn leftBehind(path: []const u8, space: *storage.Storage) u64 {
        const mark = space.mark();
        defer space.release(mark);
        var f = db.File.openReadShared(space.print("{s}.partial", .{path}) catch return 0) catch return 0;
        defer f.close();
        return f.length() catch 0;
    }
    fn checkSpace(j: *Job, need: u64) Error!void {
        const free = disk.freeSpace(j.options.output) orelse return j.note("The free space on this disk could not be read.", .{});
        if (free >= need + partial.spare) return;
        j.trouble = try j.space.print("{d} MB needed, {d} MB free", .{ (need + partial.spare) >> 20, free >> 20 });
        return error.NotEnoughSpace;
    }

    // ---- safetensors ----

    /// How a tensor of the new files is stored. A matrix in few bits becomes
    /// several of the same source.
    const Face = struct {
        dtype: []const u8,
        shape: [catalog.max_dims]u64 = @splat(1),
        n_dims: u8,
        source: u32,
        /// What stands in it is only known once the matrix was looked at.
        global: bool = false,
    };
    const Files = struct {
        outs: []Out,
        kinds: []Type,
        bytes: []u64,
        faces: []Face,
        n: usize = 0,

        fn add(l: *Files, out: Out, kind: Type, size: u64, face: Face) void {
            l.outs[l.n] = out;
            l.kinds[l.n] = kind;
            l.bytes[l.n] = size;
            l.faces[l.n] = face;
            l.n += 1;
        }
    };
    /// The largest number of a matrix, and of those that other programs join
    /// it with: they must share the scale of all scales. Which, says
    /// llm-compressor's observers/fused_mappings.py (Apache-2.0).
    const Wholes = struct {
        j: *Job,
        converter: *convert.Converter,
        /// By source tensor; below 0: not looked at yet.
        all: []f32,

        const joined = [_][]const []const u8{ &.{ "q_proj", "k_proj", "v_proj" }, &.{ "gate_proj", "up_proj" }, &.{ "w1", "w3" } };
        fn one(l: *Wholes, index: u32) Error!f32 {
            if (l.all[index] >= 0) return l.all[index];
            const t = &l.j.base.tensors[index];
            l.j.stage(t.name);
            l.all[index] = try l.converter.largest(&.{ .name = t.name, .n_dims = 2, .dims = .{ t.cols(), t.rows(), 1, 1 }, .pieces = &.{.{ .tensor = index, .rows = t.rows() }} }, .{ .context = l.j, .step = &looked });
            return l.all[index];
        }
        fn of(l: *Wholes, index: u32, kind: small_formats.Kind) Error!f32 {
            var most = try l.one(index);
            if (kind.scales() != .fp8) return most;
            const full = l.j.base.tensors[index].name;
            const module = small_formats.moduleOf(full, 2) orelse return most;
            const at = (std.mem.lastIndexOfScalar(u8, module, '.') orelse return most) + 1;
            for (joined) |list| for (list) |mine| if (std.mem.eql(u8, mine, module[at..])) {
                for (list) |other| {
                    const mark = l.j.space.mark();
                    defer l.j.space.release(mark);
                    const k = l.j.base.find(try l.j.space.print("{s}{s}.weight", .{ module[0..at], other })) orelse continue;
                    most = @max(most, try l.one(k));
                }
            };
            return most;
        }
    };

    /// The codes, scales and sizes of one matrix.
    fn addPacked(j: *Job, l: *Files, k: small_formats.Kind, name: []const u8, source: u32, most_input: ?f32) Error!void {
        const t = &j.base.tensors[source];
        const cols = t.cols();
        const rows = t.rows();
        const module = name[0 .. name.len - ".weight".len];
        const row: small_formats.Row = .{ .kind = k, .number = switch (t.type.?) {
            .bf16, .f16 => |x| x,
            else => .f32,
        } };
        const piece = try j.space.take(convert.Piece, 1);
        piece[0] = .{ .tensor = source, .rows = rows };
        var out: Out = .{ .name = try j.space.print("{s}.{s}", .{ module, k.codesEnd() }), .n_dims = 2, .dims = .{ cols, rows, 1, 1 }, .pieces = piece, .packed_as = .{ .row = row, .part = .codes } };
        l.add(out, .i8, rows * k.codes().rowBytes(cols), .{ .dtype = k.codes().dtype(), .shape = .{ rows, k.codes().width(cols), 1, 1, 1, 1 }, .n_dims = 2, .source = source });
        const one_scale = k.group() == @as(usize, 0);
        out.name = try j.space.print("{s}.weight_scale", .{module});
        out.packed_as.?.part = .scales;
        if (one_scale) {
            // The scale of any row is that of all: one row is enough.
            out.dims[1] = 1;
            const first = try j.space.take(convert.Piece, 1);
            first[0] = .{ .tensor = source, .rows = 1 };
            out.pieces = first;
        }
        const scale_rows = if (one_scale) 1 else rows;
        l.add(out, .i8, scale_rows * row.scaleBytes(@intCast(cols)), .{
            .dtype = switch (k.scales()) {
                .number => dtypeName(row.number),
                .fp8 => "F8_E4M3",
                .power => "U8",
            },
            .shape = if (one_scale) @splat(1) else .{ rows, row.groups(@intCast(cols)), 1, 1, 1, 1 },
            .n_dims = if (one_scale) 1 else 2,
            .source = source,
        });
        if (k.codes() == .packed4 or k.codes() == .packed8) {
            const sizes = try j.space.take(u8, 16);
            std.mem.writeInt(i64, sizes[0..8], @intCast(rows), .little);
            std.mem.writeInt(i64, sizes[8..16], @intCast(cols), .little);
            l.add(.{ .name = try j.space.print("{s}.weight_shape", .{module}), .n_dims = 1, .given = sizes }, .i64, 16, .{ .dtype = "I64", .shape = .{ 2, 1, 1, 1, 1, 1 }, .n_dims = 1, .source = source });
        }
        if (k.scales() == .fp8) l.add(.{ .name = try j.space.print("{s}.weight_global_scale", .{module}), .n_dims = 1, .given = try j.space.take(u8, 4) }, .f32, 4, .{ .dtype = "F32", .n_dims = 1, .source = source, .global = true });
        if (most_input) |x| {
            const number: Type = if (k == .nvfp4) .f32 else row.number;
            const value: [1]f32 = .{if (k == .nvfp4) (small_formats.Row{ .kind = k, .whole = x }).global() else x / 448};
            const room = try j.space.take(u8, if (number == .f32) 4 else 2);
            try quantize.encodeRow(number, &value, room, null, null);
            l.add(.{ .name = try j.space.print("{s}.{s}", .{ module, if (k == .nvfp4) "input_global_scale" else "input_scale" }), .n_dims = 1, .given = room }, number, room.len, .{ .dtype = dtypeName(number), .n_dims = 1, .source = source });
        }
    }

    /// The largest number that went into each source matrix, by its place in
    /// `base`, from an importance matrix of ours. 0: not known.
    fn inputs(j: *Job) Error![]f32 {
        const path = j.options.importance orelse {
            if (!j.options.plan_only or !j.options.matrix_later) return error.MeasureNeeded;
            // The sizes do not hang on the numbers.
            const any = try j.space.take(f32, j.base.tensors.len);
            @memset(any, 1);
            return any;
        };
        j.trouble = path;
        try j.readConfig();
        const all = try j.space.take(f32, j.base.tensors.len);
        @memset(all, 0);
        var m: imatrix.Matrix = .{};
        defer m.close();
        try m.open(path, j.space);
        if (!m.hasLargest()) return error.MeasureNeeded;
        for (j.map_result.?.tensors) |*t| {
            if (t.pieces.len == 0 or t.n_dims < 2) continue;
            const mark = j.space.mark();
            defer j.space.release(mark);
            const list = try m.largest(t.name, j.space) orelse continue;
            for (t.pieces, 0..) |p, i| {
                // One for each expert, or for all rows together. An expert
                // that saw nothing gets what the others saw.
                const x = if (list.len == t.pieces.len) list[i] else list[0];
                all[p.tensor] = @max(all[p.tensor], if (x > 0) x else std.mem.max(f32, list));
            }
        }
        j.trouble = "";
        return all;
    }

    /// What is left of a tensor when experts go. Null: nothing.
    const Cut = struct { name: []const u8, pieces: ?[]const convert.Piece = null, first: u64 = 0 };
    const Leaving = struct {
        all: u32,
        stay: u32,
        report: ?experts.Report,
        routers: u32 = 0,
        matrices: u32 = 0,

        fn place(l: *const Leaving, layer: u32, expert: u64) Error!?u64 {
            const r = if (l.report) |*r| r else return if (expert < l.stay) expert else null;
            const kept = (r.of(layer) orelse return error.ExpertReport).kept;
            return for (kept, 0..) |e, i| {
                if (e == expert) break i;
            } else null;
        }
    };
    fn cut(j: *Job, l: *Leaving, t: *const catalog.Tensor) Error!?Cut {
        const same: Cut = .{ .name = t.name };
        const mark = "layers.";
        const at = (std.mem.indexOf(u8, t.name, mark) orelse return same) + mark.len;
        const dot = std.mem.indexOfScalarPos(u8, t.name, at, '.') orelse return same;
        const layer = std.fmt.parseInt(u32, t.name[at..dot], 10) catch return same;
        const inside = t.name[dot + 1 ..];
        const list = ".experts.";
        if (std.mem.indexOf(u8, inside, list)) |i| {
            const from = i + list.len;
            const end = std.mem.indexOfScalarPos(u8, inside, from, '.') orelse inside.len;
            if (std.fmt.parseInt(u64, inside[from..end], 10)) |expert| {
                if (expert >= l.all) return error.NoExperts;
                l.matrices += 1;
                const now = try l.place(layer, expert) orelse return null;
                return .{ .name = try j.space.print("{s}{s}{d}{s}", .{ t.name[0 .. dot + 1], inside[0..from], now, inside[end..] }) };
            } else |_| {}
        }
        const router = for ([_][]const u8{ "mlp.gate.weight", "block_sparse_moe.gate.weight", "block_sparse_moe.router.layer.weight" }) |x| {
            if (std.mem.eql(u8, inside, x)) break true;
        } else false;
        // All experts in one tensor, one after the other.
        const together = for ([_][]const u8{ list, "block_sparse_moe.input_linear.weight", "block_sparse_moe.output_linear.weight" }) |x| {
            if (std.mem.indexOf(u8, inside, x) != null) break true;
        } else false;
        if (!router and !together) return same;
        j.trouble = t.name;
        if (t.n_dims != @as(u8, if (router) 2 else 3) or t.shape[0] != l.all) return error.NoExperts;
        j.trouble = "";
        if (router) l.routers += 1 else l.matrices += 1;
        const rows = t.rows() / l.all;
        const pieces = try j.space.take(convert.Piece, l.stay);
        for (0..l.all) |e| if (try l.place(layer, e)) |i| {
            pieces[@intCast(i)] = .{ .tensor = 0, .first = e * rows, .rows = rows };
        };
        return .{ .name = t.name, .pieces = pieces, .first = l.stay };
    }
    /// Whoever plans an export learns that some could go. A model that this
    /// table does not know has none that could.
    fn tellExperts(j: *Job) void {
        const tell = j.watcher.experts orelse return;
        j.readConfig() catch {
            j.config = null;
            j.trouble = "";
            return;
        };
        const c = &j.config.?;
        if (!experts.knows(c.arch.name())) return;
        const many: u32 = if (c.any(&.{ "num_local_experts", "num_experts" })) |v| std.math.cast(u32, v.int() orelse 0) orelse 0 else 0;
        const used: u32 = if (c.get("num_experts_per_tok")) |v| std.math.cast(u32, v.int() orelse 0) orelse 0 else 0;
        if (many > 0 and used > 0) tell(j.watcher.context, many, used);
    }
    /// Whose experts, how many, and which of them.
    fn leaving(j: *Job) Error!Leaving {
        const o = &j.options;
        try j.readConfig();
        const c = &j.config.?;
        const many: u32 = if (c.any(&.{ "num_local_experts", "num_experts" })) |v| std.math.cast(u32, v.int() orelse 0) orelse 0 else 0;
        const used: u32 = if (c.get("num_experts_per_tok")) |v| std.math.cast(u32, v.int() orelse 0) orelse 0 else 0;
        if (many == 0 or !experts.knows(c.arch.name())) return error.NoExperts;
        if (j.watcher.experts) |tell| tell(j.watcher.context, many, used);
        const stay = experts.staying(many, used, o.leave_out) orelse return error.TooFewExperts;
        var l: Leaving = .{ .all = many, .stay = @intCast(stay), .report = null };
        if (o.expert_report) |path| {
            j.trouble = path;
            const r = try experts.read(try catalog.readText(path, j.space), j.space);
            var bytes: u64 = 0;
            for (j.base.file_sizes) |s| bytes += s;
            if (r.experts != many or r.used != used or r.stay != stay or r.made.bytes != bytes) return error.ExpertReport;
            l.report = r;
            j.trouble = "";
        } else if (!o.plan_only) return error.ExpertReport;
        return l;
    }

    fn runMerged(j: *Job) Error!void {
        const o = &j.options;
        if (o.weights) |x| switch (x) {
            .f16, .bf16, .f32 => {},
            else => {
                j.trouble = x.label();
                return error.TypeNotForThis;
            },
        };
        try j.openCheckpoint();
        const config_path = try j.space.print("{s}/config.json", .{o.source});
        const config_text = try catalog.readText(config_path, j.space);
        if (json.Value.parse(config_text) == null) {
            j.trouble = config_path;
            return error.ModelConfigBad;
        }
        // (numbers that were unpacked are F32 only on their way here)
        if (j.unpacked != null and o.weights == null and o.small == null) o.weights = .bf16;
        if (o.leave_out == 0 and o.plan_only and o.adapter == null) j.tellExperts();
        const measured: ?[]const f32 = if (o.small) |k| if (k.measured()) try j.inputs() else null else null;
        var gone: ?Leaving = if (o.leave_out != 0) try j.leaving() else null;
        const n = j.base.tensors.len;
        const order = try j.space.take(u32, n);
        for (order, 0..) |*x, i| x.* = @intCast(i);
        std.mem.sortUnstable(u32, order, j.base.tensors, struct {
            fn less(list: []catalog.Tensor, a: u32, b: u32) bool {
                return if (list[a].file != list[b].file) list[a].file < list[b].file else list[a].offset < list[b].offset;
            }
        }.less);
        const room_for = n * @as(usize, if (o.small != null) 5 else 1);
        var list: Files = .{
            .outs = try j.space.take(Out, room_for),
            .kinds = try j.space.take(Type, room_for),
            .bytes = try j.space.take(u64, room_for),
            .faces = try j.space.take(Face, room_for),
        };
        var ignored = pull.Writer.init(if (o.small == null) &.{} else try j.space.take(u8, 64 + n * 200));
        if (o.small != null) {
            ignored.beginArray();
            ignored.string("lm_head");
        }
        var widest: u64 = 1;
        var narrow: u32 = 0;
        for (order) |index| {
            const t = &j.base.tensors[index];
            if (t.bytes == 0) {
                j.trouble = t.name;
                return error.EmptyTensor;
            }
            widest = @max(widest, t.cols());
            const left: Cut = if (gone) |*l| (try j.cut(l, t) orelse continue) else .{ .name = t.name };
            const number: ?Type = if (t.type) |k| switch (k) {
                .f32, .f16, .bf16, .f64 => k,
                else => null,
            } else null;
            if (o.small) |k| if (number != null and left.pieces == null) if (small_formats.moduleOf(left.name, t.n_dims)) |module| {
                const input: ?f32 = if (measured) |all| all[index] else null;
                if (!small_formats.staysWhole(module) and k.fits(t.cols()) and (input == null or input.? > 0)) {
                    try j.addPacked(&list, k, left.name, index, input);
                    narrow += 1;
                    continue;
                }
                if (!std.mem.eql(u8, module, "lm_head")) ignored.string(module);
            };
            const pieces: []convert.Piece = if (left.pieces) |p| @constCast(p) else try j.space.take(convert.Piece, 1);
            if (left.pieces == null) pieces[0] = .{ .tensor = index, .rows = t.rows() } else for (pieces) |*p| {
                p.tensor = index;
            }
            var face: Face = .{ .dtype = undefined, .shape = t.shape, .n_dims = t.n_dims, .source = index };
            if (left.pieces != null) face.shape[0] = left.first;
            const rows = if (left.pieces != null) t.rows() / t.shape[0] * left.first else t.rows();
            // (what is not a number is copied, whole)
            if (number == null and left.pieces != null) return error.NoExperts;
            const kind: Type = if (number) |k| o.weights orelse if (t.pack != 0) Type.bf16 else k else .i8;
            face.dtype = if (number == null) t.kind else dtypeName(kind);
            list.add(.{ .name = left.name, .n_dims = 2, .dims = .{ t.cols(), rows, 1, 1 }, .pieces = pieces, .raw = number == null }, kind, if (number == null) t.bytes else try kind.rowBytes(t.cols() * rows), face);
        }
        if (gone) |*l| {
            if (l.routers == 0 or l.matrices == 0) return error.NoExperts;
            try j.note("{d} of {d} experts stay in each of {d} layers.", .{ l.stay, l.all, l.routers });
        }
        if (o.small) |k| {
            ignored.endArray();
            if (ignored.overflow) return error.WorkspaceFull;
            if (narrow == 0) {
                j.trouble = k.label();
                return error.NothingToPack;
            }
            try j.note("{d} matrices are written as {s}. Tables of words, norms and the last matrix stay as they are.", .{ narrow, k.label() });
        }
        const outs = list.outs[0..list.n];
        const kinds = list.kinds[0..list.n];
        const bytes = list.bytes[0..list.n];
        const faces = list.faces[0..list.n];
        var total: u64 = 0;
        for (bytes) |size| total += size;
        const limit = if (o.split_bytes == 0) 5_000_000_000 else o.split_bytes;
        var ends: [catalog.max_files]usize = undefined;
        var count: usize = 0;
        var held: u64 = 0;
        for (bytes, 0..) |size, i| {
            // What belongs to one matrix stays together.
            const begins = i == 0 or faces[i].source != faces[i - 1].source;
            var with = size;
            if (begins) for (bytes[i + 1 ..], faces[i + 1 ..]) |more, *face| {
                if (face.source != faces[i].source) break;
                with += more;
            };
            if (begins and held > 0 and held + with > limit) {
                if (count + 1 == ends.len) return error.TooManyFiles;
                ends[count] = i;
                count += 1;
                held = 0;
            }
            held += size;
        }
        ends[count] = outs.len;
        count += 1;

        const files = try j.space.take(partial.Partial, count);
        const paths = try j.space.take([]const u8, count);
        const headers = try j.space.take([]const u8, count);
        const sections = try j.space.take([]u64, count);
        var first: usize = 0;
        var sum_all: u64 = 0;
        var names: usize = 0;
        for (outs) |*t| names += t.name.len * 6 + 200;
        for (files, paths, headers, sections, ends[0..count], 1..) |*f, *path, *header, *sizes, end, no| {
            f.* = .{};
            path.* = if (count == 1) try j.space.print("{s}/model.safetensors", .{o.output}) else try j.space.print("{s}/model-{d:0>5}-of-{d:0>5}.safetensors", .{ o.output, no, count });
            header.* = try j.tensorHeader(outs[first..end], faces[first..end], bytes[first..end], true);
            sizes.* = try j.space.take(u64, end - first + 1);
            sizes.*[0] = header.len;
            @memcpy(sizes.*[1..], bytes[first..end]);
            for (sizes.*) |s| sum_all += s;
            first = end;
        }
        j.event = .{ .phase = .exporting, .files = @intCast(count), .total = sum_all };
        if (o.plan_only) {
            for (paths, sections) |path, sizes| {
                var sum: u64 = 0;
                for (sizes) |s| sum += s;
                j.watcher.output(j.watcher.context, path, sum, true);
            }
            return;
        }
        try j.prepareFolder();
        if (samePath(std.mem.trimEnd(u8, o.output, "/\\"), std.mem.trimEnd(u8, o.source, "/\\"))) {
            j.trouble = o.output;
            return error.OutputIsSource;
        }
        var have: u64 = 0;
        for (paths) |p| {
            try j.checkTarget(p);
            have += leftBehind(p, j.space);
        }
        try j.checkSpace(sum_all -| have);
        j.tables = &(try j.space.take(quantize.Tables, 1))[0];
        j.tables.ready = false;
        var converter = try convert.Converter.init(&j.base, if (j.adapter) |*a| a else null, j.tables, o.threads, widest, j.space);
        var wholes: Wholes = .{ .j = j, .converter = &converter, .all = try j.space.take(f32, if (o.small != null) n else 0) };
        @memset(wholes.all, -1);
        errdefer for (files) |*f| f.discard();
        first = 0;
        for (files, paths, headers, sections, ends[0..count], 1..) |*f, path, header, sizes, end, no| {
            j.event.file = @intCast(no);
            const key = try j.jobKey(header, outs[first..end]);
            var section = try j.open(f, path, &key, sizes);
            if (section == 0) {
                try f.write(header);
                j.event.done += header.len;
                section = 1;
            }
            for (outs[first..end], kinds[first..end], faces[first..end], 1..) |*t, kind, *face, i| {
                if (i < section) continue;
                j.stage(t.name);
                j.trouble = t.name;
                if (t.packed_as) |*p| {
                    if (p.row.needsWhole()) p.row.whole = try wholes.of(face.source, p.row.kind);
                } else if (face.global) {
                    const row: small_formats.Row = .{ .kind = o.small.?, .whole = try wholes.of(face.source, o.small.?) };
                    std.mem.writeInt(u32, @constCast(t.given.?)[0..4], @bitCast(row.global()), .little);
                }
                try converter.write(t, kind, null, f, 0, .{ .context = j, .step = &step });
                j.trouble = "";
            }
            if (o.verify) {
                j.event.phase = .verifying;
                const mark = j.space.mark();
                defer j.space.release(mark);
                const room = try j.space.take(u8, 8 << 20);
                var at: u64 = 0;
                for (sizes, 0..) |size, i| {
                    j.trouble = if (i == 0) path else outs[first + i - 1].name;
                    j.stage(j.trouble);
                    const plain = i > 0 and !outs[first + i - 1].raw and outs[first + i - 1].packed_as == null and outs[first + i - 1].given == null;
                    try j.verifySection(f, i, at, size, size, room, if (plain) kinds[first + i - 1] else null);
                    at += size;
                }
                try f.seal();
                var check: catalog.Catalog = .{};
                defer check.close();
                check.openList(&.{try j.space.print("{s}.partial", .{path})}, j.space) catch return error.VerifyFailed;
                if (check.tensors.len != end - first) return error.VerifyFailed;
                for (outs[first..end], faces[first..end], bytes[first..end]) |*t, *face, size| {
                    const c = &check.tensors[check.find(t.name) orelse return error.VerifyFailed];
                    if (c.bytes != size or !std.mem.eql(u64, c.dims(), face.shape[0..face.n_dims]) or !std.mem.eql(u8, c.kind, face.dtype)) return error.VerifyFailed;
                }
                if (o.small) |k| try j.lookAgain(&check, k, outs[first..end], faces[first..end], &converter);
                j.trouble = "";
                j.event.phase = .exporting;
            } else try f.seal();
            first = end;
        }
        for (files, paths, sections) |*f, path, sizes| {
            try f.publish();
            f.name_len = .{ 0, 0 };
            var sum: u64 = 0;
            for (sizes) |s| sum += s;
            j.watcher.output(j.watcher.context, path, sum, false);
        }
        if (count > 1) {
            const room = try j.space.take(u8, names + 1024);
            var w = pull.Writer.init(room);
            w.beginObject();
            w.key("metadata");
            w.beginObject();
            w.key("total_size");
            w.int(std.math.cast(i64, total) orelse return error.BadIndexFile);
            w.endObject();
            w.key("weight_map");
            w.beginObject();
            first = 0;
            for (paths, ends[0..count]) |path, end| {
                for (outs[first..end]) |*t| w.field(t.name, lastPart(path));
                first = end;
            }
            w.endObject();
            w.endObject();
            if (w.overflow) return error.WorkspaceFull;
            try j.small("model.safetensors.index.json", w.bytes());
        }
        var text = try j.withType(config_text);
        if (j.unpacked != null) text = try j.edited(text, "quantization_config", null);
        if (o.small) |k| {
            var w = pull.Writer.init(try j.space.take(u8, ignored.bytes().len + 4096));
            small_formats.writeConfig(&w, k, ignored.bytes());
            if (w.overflow) return error.WorkspaceFull;
            text = try j.edited(text, "quantization_config", w.bytes());
        }
        if (gone) |*l| for ([_][]const u8{ "num_local_experts", "num_experts" }) |name| if (json.Value.parse(text).?.has(name)) {
            text = try j.edited(text, name, try j.space.print("{d}", .{l.stay}));
        };
        try j.small("config.json", text);
        for (side_files) |name| try j.copySide(name);
        try j.copyVectorFiles();
    }

    // ---- AMD's neural processor ----

    /// The GGUF as model.q4nx (q4nx.sig). Weights in Q4_0 and Q4_1 are carried
    /// over, all others are rounded to 4 bits once.
    fn runNpu(j: *Job) Error!void {
        const o = &j.options;
        if (!isGguf(o.source)) return error.NpuFromGguf;
        if (o.adapter != null) return error.AdapterIntoGguf;
        try j.base.openGguf(o.source, 256 << 20, j.space);
        const h = &j.base.gguf.?;
        const kind = if (h.find("general.architecture")) |k| k.str() orelse "" else "";
        j.trouble = try j.space.copy(kind);
        const family = q4nx.Family.of(kind) orelse return error.NotForNpu;
        const Piece = struct { source: u32, tiles: bool = false, signed: bool = false, head: u64 = 0, shape: [2]u64 = .{ 1, 1 } };
        const all = j.base.tensors;
        const pieces = try j.space.take(Piece, all.len + 1);
        const outs = try j.space.take(Out, all.len + 1);
        const faces = try j.space.take(Face, all.len + 1);
        const sizes = try j.space.take(u64, all.len + 2);
        var n: usize = 0;
        var widest: u64 = 0;
        var again = false;
        const tied = j.base.find("output.weight") == null;
        // A model without a head of its own gets one, made of its table.
        for (0..all.len + 1) |i| {
            const as_head = i == all.len;
            if (as_head and !tied) break;
            const at = if (as_head) j.base.find("token_embd.weight") orelse return error.MissingTensor else @as(u32, @intCast(i));
            const t = &all[at];
            j.trouble = t.name;
            var room: [128]u8 = undefined;
            const new = if (as_head) "lm_head.weight" else family.name(t.name, &room) orelse return error.NotForNpu;
            var p = Piece{ .source = at };
            var f = Face{ .dtype = "BF16", .n_dims = 0, .source = at };
            for (t.dims()) |d| if (d != 1) {
                if (f.n_dims == 2) return error.NotForNpu;
                f.shape[f.n_dims] = d;
                f.n_dims += 1;
            };
            f.n_dims = @max(f.n_dims, 1);
            p.shape = if (f.n_dims == 2) .{ f.shape[0], f.shape[1] } else .{ 1, f.shape[0] };
            widest = @max(widest, p.shape[1] + 512);
            const kept = std.mem.eql(u8, t.name, "token_embd.weight") and !as_head;
            if (f.n_dims == 2 and !kept and !std.mem.endsWith(u8, t.name, "shortconv.conv.weight")) {
                p.tiles = true;
                p.signed = family.signed(as_head);
                p.shape = family.padded(t.name, p.shape);
                if (p.shape[0] % q4nx.rows != 0 or t.cols() % q4nx.group != 0) return error.NotForNpu;
                if (family.swaps(t.name)) {
                    const heads = if (h.find("llama.attention.head_count")) |k| k.unsigned() orelse 0 else 0;
                    const width = if (h.find("llama.embedding_length")) |k| k.unsigned() orelse 0 else 0;
                    p.head = if (h.find("llama.rope.dimension_count")) |k| k.unsigned() orelse 0 else if (heads == 0) 0 else width / heads;
                    if (p.head == 0 or p.head % 2 != 0 or t.rows() % p.head != 0) return error.NotForNpu;
                }
                const was = t.type orelse return error.SourceTypeUnreadable;
                if (was.quantized() and was != .q4_1 and (was != .q4_0)) again = true;
                f = .{ .dtype = "I8", .n_dims = 2, .source = at };
                f.shape[1] = q4nx.tile_bytes;
                f.shape[0] = q4nx.matrixBytes(p.shape) / q4nx.tile_bytes;
            }
            pieces[n] = p;
            faces[n] = f;
            outs[n] = .{ .name = try j.space.copy(new), .dims = @splat(1), .n_dims = 1 };
            sizes[n + 1] = if (p.tiles) q4nx.matrixBytes(p.shape) else 2 * t.count();
            n += 1;
        }
        j.trouble = "";
        const header = try j.tensorHeader(outs[0..n], faces[0..n], sizes[1 .. n + 1], false);
        sizes[0] = header.len;
        var total: u64 = 0;
        for (sizes[0 .. n + 1]) |s| total += s;
        const path = try j.space.print("{s}/model.q4nx", .{o.output});
        j.event = .{ .phase = .exporting, .file = 1, .files = 1, .total = total };
        if (again) try j.note("The weights of this GGUF are rounded already and are rounded to 4 bits once more. Q4_0, Q4_1 and 16 bits lose nothing twice.", .{});
        try j.note("model.q4nx is for FastFlowLM: put it in a copy of its folder of a model with the same sizes, in place of the file with that name there.", .{});
        try j.checkTarget(path);
        if (o.plan_only) return j.watcher.output(j.watcher.context, path, total, true);
        try j.prepareFolder();
        try j.checkSpace(total -| leftBehind(path, j.space));
        var hash = Sha256.init();
        hash.update(version);
        hash.update(header);
        for (0..all.len) |i| try sample(&hash, &j.base, @intCast(i), 0);
        const key = hash.final();
        var f = partial.Partial{};
        errdefer f.discard();
        const done = try j.open(&f, path, &key, sizes[0 .. n + 1]);
        if (done == 0) {
            try f.write(header);
            j.event.done += header.len;
        }
        const wide = std.math.cast(usize, widest) orelse return error.RowTooLong;
        const row = try j.space.take(f32, wide);
        const back = try j.space.take(f32, wide);
        const bytes = try j.space.take(u8, 8 * wide);
        const strip = try j.space.take(u8, (wide / q4nx.cols + 1) * q4nx.tile_bytes);
        for (pieces[0..n], outs[0..n], 1..) |*p, *out, section| {
            if (section < done) continue;
            const t = &all[p.source];
            const from = t.type orelse return error.SourceTypeUnreadable;
            j.trouble = t.name;
            j.stage(out.name);
            const w: usize = @intCast(t.cols());
            const long: usize = @intCast(try from.rowBytes(w));
            const high = t.rows();
            if (!p.tiles) {
                for (0..@intCast(high)) |r| {
                    try j.base.read(p.source, r * long, bytes[0..long]);
                    try quantize.decodeRow(from, bytes[0..long], row[0..w]);
                    try quantize.encodeRow(.bf16, row[0..w], bytes[0 .. 2 * w], null, null);
                    try f.write(bytes[0 .. 2 * w]);
                    if (step(j, 2 * w)) return error.Cancelled;
                }
                continue;
            }
            const tiles = strip[0..@intCast((p.shape[1] + q4nx.cols - 1) / q4nx.cols * q4nx.tile_bytes)];
            var first: u64 = 0;
            while (first < p.shape[0]) : (first += q4nx.rows) {
                @memset(tiles, 0);
                for (0..q4nx.rows) |k| {
                    const r = first + k;
                    if (r >= high) break;
                    try j.base.read(p.source, (if (p.head == 0) r else q4nx.swapped(r, p.head)) * long, bytes[0..long]);
                    try quantize.decodeRow(from, bytes[0..long], row[0..w]);
                    try q4nx.packRow(tiles, k, from, bytes[0..long], row[0..w], p.signed);
                    const most = q4nx.unpackRow(tiles, k, p.signed, back[0..w]);
                    if (o.verify and !q4nx.close(row[0..w], back[0..w], most)) return error.VerifyFailed;
                }
                try f.write(tiles);
                if (step(j, tiles.len)) return error.Cancelled;
            }
        }
        if (o.verify) {
            j.event.phase = .verifying;
            const room = try j.space.take(u8, 8 << 20);
            var at: u64 = 0;
            for (sizes[0 .. n + 1], 0..) |size, i| {
                j.stage(if (i == 0) path else outs[i - 1].name);
                try j.verifySection(&f, i, at, size, size, room, null);
                at += size;
            }
        }
        j.trouble = "";
        try f.seal();
        try f.publish();
        f.name_len = .{ 0, 0 };
        j.watcher.output(j.watcher.context, path, total, false);
    }

    /// Reads the matrices of a new file as another program would and compares
    /// some rows with those they were made of.
    fn lookAgain(j: *Job, check: *catalog.Catalog, k: small_formats.Kind, outs: []const Out, faces: []const Face, converter: *convert.Converter) Error!void {
        check.unpack(k, j.space) catch |err| return if (err == error.WorkspaceFull) err else error.VerifyFailed;
        const wide: usize = @intCast(converter.rows[0].len / 2);
        const back = converter.rows[0][0..wide];
        const here = converter.rows[0][wide..];
        for (outs, faces) |*t, *face| {
            const p = t.packed_as orelse continue;
            if (p.part != .codes) continue;
            const source = &j.base.tensors[face.source];
            j.trouble = t.name;
            // What an adapter adds was seen by the check of the sections.
            if (j.adapter) |*a| if (a.target(face.source) != null or a.replacement(face.source) != null) continue;
            const mark = j.space.mark();
            defer j.space.release(mark);
            const module = t.name[0 .. std.mem.lastIndexOfScalar(u8, t.name, '.') orelse return error.VerifyFailed];
            const index = check.find(try j.space.print("{s}.weight", .{module})) orelse return error.VerifyFailed;
            const cols: usize = @intCast(source.cols());
            const bytes = try j.space.take(u8, @intCast(try source.type.?.rowBytes(cols)));
            for ([_]u64{ 0, source.rows() / 2, source.rows() - 1 }) |r| {
                check.read(index, r * cols * 4, std.mem.sliceAsBytes(back[0..cols])) catch return error.VerifyFailed;
                try j.base.read(face.source, r * bytes.len, bytes);
                try quantize.decodeRow(source.type.?, bytes, here[0..cols]);
                const n = if (p.row.kind.group()) |g| if (g == 0) cols else g else cols;
                var most: f32 = 0;
                for (back[0..cols], here[0..cols], 0..) |x, y, i| {
                    if (i % n == 0) most = try small_formats.largest(here[i..][0..n]);
                    // A quarter is more than the widest step of any kind; a
                    // group far below the matrix's largest is lost in NVFP4.
                    if (!(@abs(x - y) <= 0.3 * most + p.row.whole * 1e-4 + 1e-30)) return error.VerifyFailed;
                }
            }
        }
    }

    const side_files = [_][]const u8{ "generation_config.json", "tokenizer.json", "tokenizer_config.json", "special_tokens_map.json", "added_tokens.json", "vocab.json", "merges.txt", "tokenizer.model", "chat_template.jinja", "chat_template.json", "preprocessor_config.json", "video_preprocessor_config.json", "processor_config.json" };

    fn dtypeName(kind: Type) []const u8 {
        return switch (kind) {
            .f16 => "F16",
            .bf16 => "BF16",
            .f64 => "F64",
            else => "F32",
        };
    }
    /// The size field and JSON list at the start of a safetensors file.
    fn tensorHeader(j: *Job, outs: []const Out, faces: []const Face, bytes: []const u64, told: bool) Error![]const u8 {
        var need: usize = 256;
        for (outs) |*t| need += t.name.len * 6 + 220;
        const room = try j.space.take(u8, need);
        var w = pull.Writer.init(room[8..]);
        w.beginObject();
        if (told) {
            w.key("__metadata__");
            w.beginObject();
            w.field("format", "pt");
            w.endObject();
        }
        var at: u64 = 0;
        for (outs, faces, bytes) |*t, *face, size| {
            w.key(t.name);
            w.beginObject();
            w.field("dtype", face.dtype);
            w.key("shape");
            w.beginArray();
            for (face.shape[0..face.n_dims]) |d| w.int(@intCast(d));
            w.endArray();
            w.key("data_offsets");
            w.beginArray();
            w.int(@intCast(at));
            at += size;
            w.int(@intCast(at));
            w.endArray();
            w.endObject();
        }
        w.endObject();
        if (w.overflow) return error.WorkspaceFull;
        const len = std.mem.alignForward(usize, w.bytes().len, 8);
        if (len + 8 > room.len) return error.WorkspaceFull;
        @memset(room[8 + w.bytes().len ..][0 .. len - w.bytes().len], ' ');
        std.mem.writeInt(u64, room[0..8], len, .little);
        return room[0 .. len + 8];
    }

    /// config.json with the number type the files now have.
    fn withType(j: *Job, text: []const u8) Error![]const u8 {
        const kind = j.options.weights orelse return text;
        const word = switch (kind) {
            .f16 => "float16",
            .bf16 => "bfloat16",
            else => "float32",
        };
        const out = try j.space.take(u8, text.len * 2 + 16);
        var len: usize = 0;
        var i: usize = 0;
        while (i < text.len) {
            const key: usize = if (std.mem.startsWith(u8, text[i..], "\"torch_dtype\"")) 13 else if (std.mem.startsWith(u8, text[i..], "\"dtype\"")) 7 else 0;
            if (key != 0) {
                var k = i + key;
                while (k < text.len and (std.ascii.isWhitespace(text[k]) or text[k] == ':')) k += 1;
                const old = for ([_][]const u8{ "\"float16\"", "\"bfloat16\"", "\"float32\"" }) |v| {
                    if (std.mem.startsWith(u8, text[k..], v)) break v;
                } else "";
                if (old.len != 0) {
                    const piece = std.fmt.bufPrint(out[len..], "{s}\"{s}\"", .{ text[i..k], word }) catch return error.WorkspaceFull;
                    len += piece.len;
                    i = k + old.len;
                    continue;
                }
            }
            if (len == out.len) return error.WorkspaceFull;
            out[len] = text[i];
            len += 1;
            i += 1;
        }
        return out[0..len];
    }

    /// Writes a small file under a temporary name and then puts it in place.
    fn small(j: *Job, name: []const u8, bytes: []const u8) Error!void {
        const path = try j.space.print("{s}/{s}", .{ j.options.output, name });
        try j.checkTarget(path);
        const temp = try j.space.print("{s}.partial", .{path});
        if (partial.exists(temp)) try db.remove(temp);
        var f = try db.File.createExclusive(temp);
        errdefer db.remove(temp) catch {};
        {
            defer f.close();
            try f.appendAll(bytes);
            try f.sync();
        }
        try db.replaceAtomic(temp, path);
        j.watcher.output(j.watcher.context, path, bytes.len, false);
    }
    const pooling_folder = "1_Pooling";
    /// How sentence-transformers makes vectors with a model.
    const vector_files = [_][]const u8{ "modules.json", "config_sentence_transformers.json", "sentence_bert_config.json", pooling_folder ++ "/config.json" };

    /// One of those files, from the adapter or its model.
    fn vectorFile(j: *Job, name: []const u8) Error!?[]const u8 {
        for ([_]?[]const u8{ j.options.adapter, j.options.source }) |folder| {
            return catalog.readText(try j.space.print("{s}/{s}", .{ folder orelse continue, name }), j.space) catch |err| switch (err) {
                error.MissingFile => continue,
                else => return err,
            };
        }
        return null;
    }
    /// How the words of a text become one vector, as GGUF counts the ways:
    /// the mean, the first or the last. Null: the model writes text.
    fn pooling(j: *Job) Error!?u32 {
        const mark = j.space.mark();
        defer j.space.release(mark);
        const how = json.Value.parse(try j.vectorFile(pooling_folder ++ "/config.json") orelse return null) orelse return null;
        for ([_][]const u8{ "pooling_mode_mean_tokens", "pooling_mode_cls_token", "pooling_mode_lasttoken" }, [_][]const u8{ "mean", "cls", "lasttoken" }, 1..) |key, word, kind| {
            if (how.get(key)) |v| if (v.boolean() orelse false) return @intCast(kind);
            if (how.get("pooling_mode")) |v| if (v.is(word)) return @intCast(kind);
        }
        return null;
    }
    fn copyVectorFiles(j: *Job) Error!void {
        for (vector_files) |name| {
            const mark = j.space.mark();
            defer j.space.release(mark);
            const text = try j.vectorFile(name) orelse continue;
            if (std.mem.startsWith(u8, name, pooling_folder)) {
                const folder = try j.space.print("{s}/{s}", .{ j.options.output, pooling_folder });
                if (!disk.makeFolder(folder)) {
                    j.trouble = j.options.output;
                    return error.OutputFolder;
                }
            }
            try j.small(name, text);
        }
        const from = j.options.adapter orelse j.options.source;
        const mark = j.space.mark();
        defer j.space.release(mark);
        const written = catalog.readText(try j.space.print("{s}/{s}", .{ from, keys.decision_note }), j.space) catch |err| return if (err == error.MissingFile) {} else err;
        const template = try catalog.readText(try j.space.print("{s}/{s}", .{ from, keys.decision_template }), j.space);
        if (!disk.makeFolder(try j.space.print("{s}/{s}", .{ j.options.output, keys.decision_folder }))) {
            j.trouble = j.options.output;
            return error.OutputFolder;
        }
        try j.small(keys.decision_template, template);
        try j.small(keys.decision_note, written);
    }

    /// The adapter's own tokenizer files win: training may have added tokens.
    fn copySide(j: *Job, name: []const u8) Error!void {
        const mark = j.space.mark();
        defer j.space.release(mark);
        for ([_]?[]const u8{ j.options.adapter, j.options.source }) |folder| {
            const text = catalog.readText(try j.space.print("{s}/{s}", .{ folder orelse continue, name }), j.space) catch |err| switch (err) {
                error.MissingFile => continue,
                else => return err,
            };
            return j.small(name, text);
        }
    }

    fn runAdapterCopy(j: *Job) Error!void {
        const folder = j.options.adapter orelse return error.AdapterNeeded;
        j.trouble = folder;
        // Opened first so that a broken adapter is not passed on.
        var files: catalog.Catalog = .{};
        defer files.close();
        const weights = try j.space.print("{s}/adapter_model.safetensors", .{folder});
        try files.openList(&.{weights}, j.space);
        const config = try catalog.readText(try j.space.print("{s}/adapter_config.json", .{folder}), j.space);
        if (json.Value.parse(config) == null) return error.AdapterConfigBad;
        const size = files.file_sizes[0];
        const path = try j.space.print("{s}/adapter_model.safetensors", .{j.options.output});
        j.event = .{ .phase = .exporting, .file = 1, .files = 1, .total = size };
        if (j.options.plan_only) return j.watcher.output(j.watcher.context, path, size, true);
        try j.prepareFolder();
        j.trouble = path;
        if (samePath(path, weights)) return error.OutputIsSource;
        try j.checkTarget(path);
        try j.checkSpace(size -| leftBehind(path, j.space));
        var h = Sha256.init();
        h.update(version);
        for (0..files.tensors.len) |i| try sample(&h, &files, @intCast(i), 0);
        const key = h.final();
        const sizes = [_]u64{size};
        var f = partial.Partial{};
        errdefer f.discard();
        if (try j.open(&f, path, &key, &sizes) == 0) {
            const room = try j.space.take(u8, 8 << 20);
            var at: u64 = 0;
            while (at < size) {
                const n: usize = @intCast(@min(room.len, size - at));
                if ((partial.readAll(&files.files[0], at, room[0..n]) catch return error.FileReadFailed) != n) return error.FileReadFailed;
                try f.write(room[0..n]);
                if (step(j, n)) return error.Cancelled;
                at += n;
            }
        }
        if (j.options.verify) {
            const room = try j.space.take(u8, 8 << 20);
            try j.verifySection(&f, 0, 0, size, size, room, null);
        }
        try f.seal();
        try f.publish();
        f.name_len = .{ 0, 0 };
        j.watcher.output(j.watcher.context, path, size, false);
        try j.small("adapter_config.json", config);
        for ([_][]const u8{ "tokenizer.json", "tokenizer_config.json", "special_tokens_map.json", "added_tokens.json", "chat_template.jinja" }) |name| {
            const mark = j.space.mark();
            defer j.space.release(mark);
            const text = catalog.readText(try j.space.print("{s}/{s}", .{ folder, name }), j.space) catch |err| if (err == error.MissingFile) continue else return err;
            try j.small(name, text);
        }
        try j.copyVectorFiles();
    }
};

/// Size before an export starts: 16 bit size times bits per weight over 16.
pub fn estimate(parameters: u64, q: Quality) u64 {
    return @intFromFloat(@as(f64, @floatFromInt(parameters)) * q.bits() / 8);
}

/// One plain sentence for an error.
pub fn describe(err: Error) []const u8 {
    return switch (err) {
        error.Cancelled => "Cancelled. Unfinished files were removed.",
        error.AlreadyQuantized => "This GGUF is already quantized. Making another type from it rounds rounded numbers again; start from the 16 bit model, or allow requantizing.",
        error.AdapterIntoGguf => "An adapter cannot be merged into a GGUF file here. Quantized weights are already rounded, often more coarsely than the adapter's changes, and would be rounded a second time. Use the 16 bit safetensors model as the base, or export the adapter as its own GGUF.",
        error.ModelQuantized => "The base model is stored quantized. Merging or converting would build on rounded weights; use the 16 bit version of the model. (FP8, INT8, INT4 and FP4 files of compressed-tensors can be opened if requantizing is allowed.)",
        error.AdapterNeeded => "This method needs an adapter.",
        error.AdapterNotForGguf => "This adapter cannot be written as a GGUF adapter; merge it into the model instead.",
        error.AdapterConfigBad => "adapter_config.json is missing a setting or holds a wrong one.",
        error.AdapterKindUnsupported => "Only LoRA adapters can be exported.",
        error.AdapterFeatureUnsupported => "The adapter uses a feature that cannot be merged.",
        error.AdapterTensorUnknown => "The adapter changes a layer this base model does not have. Is it the right base model?",
        error.AdapterHalfMissing => "The adapter file is incomplete: a layer's partner tensor is missing.",
        error.AdapterShapeWrong => "The adapter does not fit this base model: sizes differ.",
        error.AdapterRankWrong => "The adapter's tensors do not have the rank its settings state.",
        error.AdapterTypeUnreadable => "The adapter holds numbers that cannot be used.",
        error.ImportanceNeeded => "This type needs an importance matrix, and there is none for this tensor.",
        error.ImportanceOld => "Experts can be left out of an importance matrix in the GGUF form only. This one is in the old form.",
        error.ImportanceBad => "This is not a readable importance matrix.",
        error.ImportanceSize => "The importance matrix was made for a different model: sizes differ.",
        error.ImportanceNotFinite => "The importance matrix holds broken numbers.",
        error.ModelConfigBad => "A setting is missing or wrong in config.json.",
        error.ModelUnsupported => "Models of this kind cannot be converted yet.",
        error.ModelTensorMissing, error.MissingTensor => "The model files are incomplete: a tensor is missing.",
        error.ModelTensorUnknown => "The model has a tensor this converter does not know, so the result could be wrong.",
        error.ModelShapeWrong => "A tensor does not have the size the settings state.",
        error.TokenizerMissing => "tokenizer.json is missing.",
        error.TokenizerBad => "The tokenizer files cannot be read.",
        error.TokenizerUnsupported => "Tokenizers of this kind cannot be converted yet.",
        error.SourceNotModel, error.NoModelFiles => "No model was found there.",
        error.NoExperts => "Experts can be left out of a Mixtral, Qwen2, Qwen3 or Granite model that is made of them, from GGUF to GGUF or from safetensors to safetensors.",
        error.MeasureNeeded => "This format needs the largest input of every matrix. Make an importance matrix here first: it has them; those of other programs do not.",
        error.NpuFromGguf => "The file for AMD's neural processor is made from a GGUF: export one first, or choose one.",
        error.NotForNpu => "This model cannot be written for AMD's neural processor. Its layout is known for text models of the Llama, Qwen2, Qwen3 and LFM2 families.",
        error.NothingToPack => "This model has no matrix that can be written in this format.",
        error.TooFewExperts => "So many experts can not go: a token would no longer find as many as it is sent to.",
        error.SameName => "The file with fewer experts needs another name than the model.",
        error.ExpertReport => "The report about the experts is missing, damaged, or was made for another model or share.",
        error.NothingChosen => "No type was chosen.",
        error.TypeNotForThis => "This type cannot be used with this export method.",
        error.OutputIsSource => "The output would replace its own source.",
        error.OutputExists => "The output file exists already.",
        error.OutputBusy => "Another program, or another export, has the output file open.",
        error.OutputFolder => "The output folder could not be made.",
        error.NotEnoughSpace => "There is not enough free space.",
        error.VerifyFailed => "The written file did not pass the check and was removed.",
        error.EmptyTensor => "The model has a tensor without numbers.",
        error.NonFiniteWeight => "The weights hold broken numbers (not a number, or endless).",
        error.PathEmpty, error.PathTooLong, error.PathPartTooLong, error.PathHasControl, error.PathGoesUp, error.BadName => "This path or name cannot be used.",
        error.MissingFile => "A file is missing.",
        error.FileReadFailed => "A file could not be read.",
        error.WorkspaceFull, error.HeaderTooLarge, error.RowTooLong => "The model needs more working memory than was given.",
        error.ThreadsFailed => "Worker threads could not be started.",
        error.BadSafetensors, error.BadIndexFile, error.DuplicateTensor => "The safetensors files are damaged.",
        error.NotGguf, error.BadGguf, error.HeaderCut, error.BadSplitSet => "The GGUF file is damaged.",
        error.UnsupportedGgufVersion, error.UnknownTensorType, error.SourceTypeUnreadable => "The file uses a format this version cannot read.",
        else => "The export failed.",
    };
}

test "export_job: estimate and paths" {
    try std.testing.expectEqual(@as(u64, 8_500_000_000), estimate(8_000_000_000, .q8_0));
    try std.testing.expect(Job.samePath("C:\\A\\b.gguf", "c:/a/B.gguf"));
    try std.testing.expectEqualStrings("Qwen", Job.lastPart("C:/m/Qwen/"));
}

test "export_job: a full disk is found before anything is written" {
    const Quiet = struct {
        fn report(_: *anyopaque, _: *const Event) void {}
        fn note(_: *anyopaque, _: []const u8) void {}
        fn output(_: *anyopaque, _: []const u8, _: u64, _: bool) void {}
        fn stop(_: *anyopaque) bool {
            return false;
        }
    };
    var bytes: [8192]u8 = undefined;
    var space = storage.Storage.init(&bytes);
    var nothing: u8 = 0;
    var j = Job.init(.{ .source = "model", .output = ".", .name = "m" }, &space, .{ .context = &nothing, .report = &Quiet.report, .note = &Quiet.note, .output = &Quiet.output, .stop = &Quiet.stop });
    try std.testing.expectError(error.NotEnoughSpace, j.checkSpace(1 << 60));
    try std.testing.expect(std.mem.indexOf(u8, j.trouble, "MB needed") != null);
}
