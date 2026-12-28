//! Compares each part of the picture engine with numbers of the reference
//! implementation, in files that a script outside this repository made.
//!
//!   image_check MODEL_FOLDER REFERENCE_FOLDER [--card|--half] [--file NAME] [part ...]
//!
//! Without --card the processor does all the work, with exact products; with
//! --half it rounds what they read as the card does. --file: another file of
//! the picture model, in the model's folder.
//!
//! `builds` wants no model, only what tools/builds_ref.py made: small matrices
//! of 8 bits a weight as other programs store them, and Z-Image's names in
//! large files without numbers.
//!
//! `adapters` wants what tools/adapters_ref.py made: a matrix with a change of
//! each kind that LoRA files hold, merged by LyCORIS and PEFT.
//!
//! Two parts want another model folder and are not among `all`:
//!   image_check BIREFNET_FOLDER REFERENCE_FOLDER cutout
//!   image_check CLIPSEG_FOLDER REFERENCE_FOLDER mask
//! And those of check_sdxl.sig, whose names begin with sdxl.
//! Prints a line for each part, and PASS or FAIL at the end.
const std = @import("std");
const process = @import("sig_process");
const gen = @import("image_gen");
const Pool = @import("task_pool").Pool;
const sdxl = @import("check_sdxl.sig");

const System = gen.System;
pub var io: std.Io = undefined;
pub var pool: Pool = .{};
pub var card: gen.device.Card = .{};
var encoder: gen.text.Encoder = undefined;
var transformer: gen.transformer.Transformer = undefined;
var vae: gen.vae.Vae = undefined;
var beside: gen.control.Control = undefined;
var beside_now: [gen.control.layers]gen.transformer.Turned = undefined;
var now: gen.transformer.Transformer.Time = undefined;
var line: gen.pipeline.Pipeline = undefined;
var argv: [32768]u8 = undefined;
pub var a_buf: [16 << 20]f32 = undefined;
pub var b_buf: [16 << 20]f32 = undefined;
var path_buf: [2048]u8 = undefined;
var folder_bufs: [2][1024]u8 = undefined;
var half = false;
/// Stages that were compared: none is no pass.
var compared: u32 = 0;
pub var failed = false;
var file_buf: [512]u8 = undefined;
/// Another file of the picture model; "": the usual one.
pub var other_file: []const u8 = "";

pub const Part = enum {
    tokens,
    text,
    time,
    blocks,
    step,
    control,
    decode,
    encode,
    walk,
    speed,
    all,
    cutout,
    mask,
    builds,
    adapters,
    sdxl_walk,
    sdxl_text,
    sdxl_unet,
    sdxl_lora,
    sdxl_vae,
    sdxl_run,
    sdxl_int8,
    sdxl_edges,

    fn ofSdxl(p: Part) bool {
        return @intFromEnum(p) >= @intFromEnum(Part.sdxl_walk);
    }
};

pub fn reference(folder: []const u8, name: []const u8, out: []f32) ![]f32 {
    const path = try std.fmt.bufPrint(&path_buf, "{s}/{s}.f32", .{ folder, name });
    const bytes = std.Io.Dir.cwd().readFile(io, path, std.mem.sliceAsBytes(out)) catch |err| {
        std.debug.print("the reference {s}: {t}\n", .{ path, err });
        return err;
    };
    return out[0 .. bytes.len / 4];
}

/// The length of the difference as a part of the length of the reference.
pub fn compare(name: []const u8, got: []const f32, want: []const f32, limit: f64) void {
    if (got.len != want.len) {
        std.debug.print("{s}: {d} numbers, {d} expected\n", .{ name, got.len, want.len });
        failed = true;
        return;
    }
    var off: f64 = 0;
    var whole: f64 = 0;
    var most: f64 = 0;
    for (got, want) |g, w| {
        const d = @as(f64, g) - w;
        off += d * d;
        whole += @as(f64, w) * w;
        most = @max(most, @abs(d));
    }
    compared += 1;
    const part = @sqrt(off / whole);
    const good = part <= limit;
    if (!good) failed = true;
    std.debug.print("{s}: off by {e:.2} (limit {e:.1}), at most {e:.2}: {s}\n", .{ name, part, limit, most, if (good) "ok" else "WRONG" });
}

pub fn main(init: std.process.Init) !u8 {
    io = init.io;
    var on_card = false;
    var folders: [2][]const u8 = undefined;
    var folder_count: usize = 0;
    var parts: [8]Part = undefined;
    var part_count: usize = 0;
    var arguments = process.Argv_Iterator.init(init.minimal.args.vector, &argv);
    _ = try arguments.next();
    while (try arguments.next()) |arg| {
        if (std.mem.eql(u8, arg, "--card")) {
            on_card = true;
        } else if (std.mem.eql(u8, arg, "--half")) {
            half = true;
        } else if (std.mem.eql(u8, arg, "--file")) {
            const name = (try arguments.next()) orelse return error.MissingFile;
            if (name.len > file_buf.len) return error.PathTooLong;
            @memcpy(file_buf[0..name.len], name);
            other_file = file_buf[0..name.len];
        } else if (folder_count < 2) {
            if (arg.len > folder_bufs[0].len) return error.PathTooLong;
            @memcpy(folder_bufs[folder_count][0..arg.len], arg);
            folders[folder_count] = folder_bufs[folder_count][0..arg.len];
            folder_count += 1;
        } else {
            parts[part_count] = std.meta.stringToEnum(Part, arg) orelse return error.UnknownPart;
            part_count += 1;
        }
    }
    if (folder_count < 2) return error.MissingFolders;
    if (part_count == 0) {
        parts[0] = .all;
        part_count = 1;
    }
    try pool.start(12);
    defer pool.stop();
    for (parts[0..part_count]) |part| {
        if (part == .all) {
            for (std.enums.values(Part)) |p| if (p != .all and p != .speed and p != .cutout and p != .mask and p != .builds and p != .adapters and !p.ofSdxl()) try check(p, on_card, folders[0], folders[1]);
        } else try check(part, on_card, folders[0], folders[1]);
    }
    for (parts[0..part_count]) |part| if (part != .speed and part != .tokens and compared == 0) {
        failed = true;
        std.debug.print("nothing was compared\n", .{});
    };
    std.debug.print("{s}\n", .{if (failed) "FAIL" else "PASS"});
    return @intFromBool(failed);
}

/// One step, measured: time, the clock while it ran, and both multiplied,
/// which says how much work the card had whatever its clock.
const Turn = struct {
    d: *gen.device.Device,
    gauge: *const gen.device.Gauge,
    shape: gen.transformer.Transformer.Shape,
    turned: u64,
    words: u64,
    /// Stays open between the turns, so that its start is not measured.
    blas: ?gen.device.Blas = null,
    kernels: bool = false,
    clocks: u64 = 0,
    samples: u64 = 0,
    asked: u32 = 0,

    const Way = enum { ours, ours_by_rows, cublas };

    fn sample(raw: ?*anyopaque) bool {
        const t: *Turn = @ptrCast(@alignCast(raw.?));
        t.asked += 1;
        if (t.asked % 4 == 0) {
            t.clocks += t.gauge.clock();
            t.samples += 1;
        }
        return false;
    }
    fn run(t: *Turn, way: Way) !void {
        const d = t.d;
        const n = t.shape.tokens() * gen.transformer.patch;
        if (way == .cublas and t.blas == null) return;
        card.blas = if (way == .cublas) t.blas else null;
        defer card.blas = null;
        d.together = if (way == .ours_by_rows) 1 else 8;
        defer d.together = 8;
        t.clocks = 0;
        t.samples = 0;
        t.asked = 0;
        d.stop = .{ .context = t, .requested = &sample };
        defer d.stop = .{};
        var spent: gen.device.Device.Spent = .{};
        d.spent = if (t.kernels) &spent else null;
        defer d.spent = null;
        d.waited = 0;
        const start = gen.device.now();
        try transformer.step(d, a_buf[0..n], t.shape, &now, t.turned, t.words, null, b_buf[0..n]);
        const whole = (gen.device.now() - start) / 1_000_000;
        const mhz = t.clocks / @max(1, t.samples);
        std.debug.print("  {d}x{d} {t}: {d} ms at {d} MHz and {d} C = {d} million clocks; waited for the card {d} ms", .{ t.shape.high * 16, t.shape.wide * 16, way, whole, mhz, t.gauge.heat(), whole * mhz / 1000, d.waited / 1_000_000 });
        if (t.kernels) {
            for (std.enums.values(gen.kernels.Kernel), spent.kernels, spent.calls[0..spent.kernels.len]) |k, ns, calls| if (calls != 0) std.debug.print("; {t} {d}x {d}", .{ k, calls, ns / 1_000_000 });
            for (std.enums.values(gen.kernels.Tile), spent.tiles, spent.calls[spent.kernels.len..]) |k, ns, calls| if (calls != 0) std.debug.print("; {t} {d}x {d}", .{ k, calls, ns / 1_000_000 });
            if (spent.blas_calls != 0) std.debug.print("; cuBLAS {d}x {d}", .{ spent.blas_calls, spent.blas / 1_000_000 });
        }
        std.debug.print("\n", .{});
    }
};

/// Levels and samplers against diffusers' schedulers, for a made-up model
/// that sees sin(3 x + level) as the finished picture. Needs no model file.
fn walk(refs: []const u8) !void {
    const Plan = gen.schedule.Plan;
    for ([_]Plan.Spread{ .karras, .exponential }) |spread| for ([_]Plan{ .{ .steps = 8, .shift = 3 }, .{ .steps = 28, .shift = 6 } }) |plan| {
        var name: [64]u8 = undefined;
        var room: [gen.schedule.max_steps + 1]f32 = undefined;
        var p = plan;
        p.spread = spread;
        const file = try std.fmt.bufPrint(&name, "walk_{t}_{d}", .{ spread, plan.steps });
        compare(file, p.levels(&room), try reference(refs, file, &b_buf), 1e-6);
    };
    var shifts: [5]f32 = undefined;
    for (&shifts, [_]usize{ 256, 1024, 2304, 4096, 6400 }) |*x, tokens| x.* = (Plan{ .shift = @exp(0.5), .shift_large = @exp(1.15) }).sized(tokens).shift;
    compare("shift by size", &shifts, try reference(refs, "walk_shift", &b_buf), 1e-5);

    var levels: [32]f32 = undefined;
    const way_down = try reference(refs, "walk_levels", &levels);
    for ([_]gen.pipeline.Sampler{ .dpm_2m, .dpm_2m_sde, .unipc }) |sampler| {
        const n = 16 * gen.transformer.patch;
        line.shape = .{ .high = 4, .wide = 4, .words = 0 };
        line.wish = .{ .wide = 128, .high = 128, .sampler = sampler, .seed = 7 };
        line.levels = way_down;
        line.redraws = 0;
        line.known = 0;
        gen.schedule.noise(3, line.x[0..n]);
        var name: [64]u8 = undefined;
        const file = try std.fmt.bufPrint(&name, "walk_{t}", .{sampler});
        const want = try reference(refs, file, &b_buf);
        for (way_down[0 .. way_down.len - 1], 0..) |level, i| {
            for (line.way[0..n], line.x[0..n]) |*w, x| w.* = (@sin(3 * x + level) - x) / level;
            line.advance(i);
            @memcpy(a_buf[i * n ..][0..n], line.x[0..n]);
        }
        compare(file, a_buf[0 .. (way_down.len - 1) * n], want, 2e-5);
    }
}

const plain = gen.plain;
var net: plain.File = .{};
var looking_at: []const u8 = "";
var looking_refs: []const u8 = "";

/// Of features the 32 lines at even distances, which is what the scripts keep.
fn stage(name: []const u8, m: plain.Map) void {
    const step = @max(1, m.h / 32);
    var n: usize = 0;
    var y: usize = 0;
    while (y < m.h) : (y += step) {
        const row = m.line(y);
        if (row.len > a_buf.len - n) return std.debug.print("{s} is too large to compare\n", .{name});
        @memcpy(a_buf[n..][0..row.len], row);
        n += row.len;
    }
    var file: [64]u8 = undefined;
    const full = std.fmt.bufPrint(&file, "{s}_{s}", .{ looking_at, name }) catch return;
    compare(full, a_buf[0..n], reference(looking_refs, full, &b_buf) catch {
        failed = true;
        return;
    }, 2e-3);
}
fn readAll(folder: []const u8, name: []const u8, out: []u8) ![]u8 {
    return std.Io.Dir.cwd().readFile(io, try std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ folder, name }), out);
}

/// The nets that look at a picture: from the same pixels, stage by stage.
fn looking(part: Part, models: []const u8, refs: []const u8) !void {
    var opened = try gen.mapFile(io, try std.fmt.bufPrint(&path_buf, "{s}/model.safetensors", .{models}));
    defer opened.destroy(io);
    try net.open(opened.memory);
    const memory = try System.take(gen.cutout.work_bytes + (64 << 20));
    defer System.give(memory);
    var w: plain.Worker = .{ .pool = &pool, .memory = memory, .look = &stage };
    looking_refs = refs;
    looking_at = if (part == .cutout) "cutout" else "mask";
    const side: usize = if (part == .cutout) gen.cutout.side else gen.clipseg.side;
    const bytes = try w.takeOf(u8, side * side * 3);
    const path: []const u8 = if (part == .cutout) "cutout_picture.rgb" else "mask_picture.rgb";
    if ((try readAll(refs, path, bytes)).len != bytes.len) return error.WrongSize;
    const image = try w.map(side, side, 3);
    plain.normalised(bytes, image.x);
    const sure = try w.take(side * side);
    const from = gen.device.now();
    if (part == .cutout) {
        try gen.cutout.run(&w, &net, image, sure);
        std.debug.print("  {d} layers of {d}\n", .{ w.layers_done, gen.cutout.layers });
    } else {
        const seen = try gen.clipseg.see(&w, &net, image);
        // The merges beside the net's numbers: far above any small file.
        const merges = try w.takeOf(u8, 4 << 20);
        const dictionary: gen.clip_words.Words = try .open(&w, try readAll(models, "merges.txt", merges));
        // For each text its length, its bytes, the count of tokens, the tokens.
        var list: [64 << 10]u8 align(4) = undefined;
        var rest: []const u8 = try readAll(refs, "mask_tokens.bin", &list);
        var good: u32 = 0;
        var all: u32 = 0;
        var ids: [gen.clip_words.max_tokens]u32 = undefined;
        var first: [gen.clip_words.max_tokens]u32 = undefined;
        var first_count: usize = 0;
        while (rest.len != 0) : (all += 1) {
            const len = std.mem.readInt(u32, rest[0..4], .little);
            const text = rest[4..][0..len];
            const count = std.mem.readInt(u32, rest[4 + len ..][0..4], .little);
            const want = rest[8 + len ..][0 .. count * 4];
            rest = rest[8 + len + count * 4 ..];
            const got = dictionary.tokens(text, &ids) orelse return error.NoTokens;
            if (std.mem.eql(u8, std.mem.sliceAsBytes(ids[0..got.count]), want)) good += 1 else {
                failed = true;
                std.debug.print("other tokens for: {s}\n", .{text[0..@min(text.len, 60)]});
            }
            if (all == 0) {
                first = ids;
                first_count = got.count;
            }
        }
        std.debug.print("tokens: {d} of {d} texts the same\n", .{ good, all });
        var meaning: gen.clipseg.Meaning = undefined;
        try gen.clipseg.understand(&w, &net, first[0..first_count], &meaning);
        try gen.clipseg.find(&w, &net, &seen, &meaning, sure);
        std.debug.print("  {d} layers of {d}\n", .{ w.layers_done, gen.clipseg.layers(1) });
    }
    std.debug.print("  {t}: {d} ms with the comparing, {d} MB\n", .{ part, (gen.device.now() - from) / 1_000_000, w.peak >> 20 });
}

/// Matrices of 8 and 4 bits a weight, against numpy.
fn builds(on_card: bool, refs: []const u8) !void {
    const Matrix = gen.nn.Matrix;
    const outputs = 96;
    const inputs = 64;
    var opened = try gen.mapFile(io, try std.fmt.bufPrint(&path_buf, "{s}/builds_small.safetensors", .{refs}));
    defer opened.destroy(io);
    try net.open(opened.memory);
    const memory = if (on_card) null else try System.take(1500 << 20);
    defer if (memory) |m| System.give(m);
    if (on_card) try card.open();
    defer if (on_card) card.close();
    var d = if (on_card) try gen.device.Device.onCard(&pool, &card, 256 << 20) else gen.device.Device.onProcessor(&pool, memory.?);
    defer d.close();
    if (half) d.operand = .bf16;
    // Rounded to bf16 a number is off by a 512th at most.
    const limit: f64 = if (on_card or half) 3e-3 else 1e-6;
    const kind = gen.device.width(d.operand);
    const Do = struct {
        fn compareAll(on: *gen.device.Device, m: *Matrix, from: []const u8, name: []const u8, most: f64) !void {
            const n: usize = @intCast(m.outputs * m.inputs);
            // From the file each time, and as it lies on the device.
            for ([_]bool{ false, true }) |stays| {
                const mark = on.used;
                defer on.used = mark;
                m.place = 0;
                if (stays) try m.keep(on, try on.take(m.bytes()));
                const w = try m.unpack(on);
                const out = try on.take(n * 4);
                try on.run(.convert, n, .{ .p = .{ w, out, 0, 0, 0, 0 }, .n = .{ gen.nn.number(on.operand), gen.nn.number(.f32), 0, 0, 0, 0, 0, 0, 0, 0 } });
                try on.get(std.mem.sliceAsBytes(a_buf[0..n]), out);
                compare(name, a_buf[0..n], try reference(from, name, &b_buf), most);
            }
            m.place = 0;
        }
    };
    for ([_][]const u8{ "rows", "one", "none", "scalar", "e5", "fours", "powers", "normal", "nested", "halves" }) |stem| {
        var name: gen.weights.Name = .{};
        var m: Matrix = .{ .from = try net.any(try name.of("{s}.weight", .{stem}), &.{ outputs, inputs }), .outputs = outputs, .inputs = inputs };
        try m.check(&pool, stem);
        try Do.compareAll(&d, &m, refs, try name.of("builds_{s}", .{stem}), limit);
        // As the processor reads it for the time's part.
        for (a_buf[0..outputs], 0..) |*y, o| y.* = m.from.dot(o * inputs, &@as([inputs]f32, @splat(1)));
        compare("sums of its rows", a_buf[0..outputs], try reference(refs, try name.of("builds_{s}_sums", .{stem}), &b_buf), 1e-5);
    }
    for ([_][]const u8{ "turned", "unknown", "bare" }) |stem| {
        var name: gen.weights.Name = .{};
        if (net.any(try name.of("{s}.weight", .{stem}), &.{ outputs, inputs })) |_| {
            failed = true;
            std.debug.print("{s} was not refused: WRONG\n", .{stem});
        } else |_| std.debug.print("{s} is refused: {s}\n", .{ stem, if (gen.weights.reason.len != 0) gen.weights.reason else gen.weights.misfit });
    }
    {
        const third = [_]u64{ outputs, inputs };
        var m: Matrix = .{ .from = try net.any("q.weight", &third), .rest = .{ try net.any("k.weight", &third), try net.any("v.weight", &third) }, .outputs = 3 * outputs, .inputs = inputs };
        try Do.compareAll(&d, &m, refs, "builds_split", limit);
        // A change that begins within the queries and ends within the values.
        const first = 40;
        const some = 200;
        const line_ = 16;
        const both = a_buf[0 .. (some + inputs) * line_];
        _ = try reference(refs, "builds_change", both);
        const raw = try d.take(both.len * 4);
        const change = try d.take(both.len * kind);
        try d.put(raw, std.mem.sliceAsBytes(both));
        try d.run(.convert, both.len, .{ .p = .{ raw, change, 0, 0, 0, 0 }, .n = .{ gen.nn.number(.f32), gen.nn.number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0 } });
        const changes = [_]gen.nn.Added{.{ .block = 0, .matrix = 0, .first = first, .outputs = some, .line = line_, .up = change, .down = change + some * line_ * kind }};
        m.added = &changes;
        try Do.compareAll(&d, &m, refs, "builds_split_changed", if (on_card or half) 1e-2 else 1e-6);
    }
    if (on_card) return;
    // Whether all of Z-Image is found under other programs' names.
    for ([_][]const u8{ "builds_names_diffusers", "builds_names_own", "builds_names_before" }) |stem| {
        var map = try gen.mapFile(io, try std.fmt.bufPrint(&path_buf, "{s}/{s}.safetensors", .{ refs, stem }));
        defer map.destroy(io);
        transformer = .{};
        d.used = 0;
        try transformer.open(map.memory);
        try transformer.place(&d);
        std.debug.print("{s}: all there, {t} names, {t}, {d} MB of matrices\n", .{ stem, transformer.file.names, transformer.blocks[gen.transformer.blocks - 1].qkv.from.kind, transformer.matrixBytes() >> 20 });
    }
}

/// Every kind of change a LoRA file can hold, against LyCORIS and PEFT: as it
/// is worked into a matrix, and as it lies beside one.
fn adapters(on_card: bool, refs: []const u8) !void {
    const outputs = 96;
    const inputs = 64;
    const n = outputs * inputs;
    const parts = gen.lora_part;
    var opened = try gen.mapFile(io, try std.fmt.bufPrint(&path_buf, "{s}/adapters_small.safetensors", .{refs}));
    defer opened.destroy(io);
    const S = struct {
        var base: [n]f32 = undefined;
    };
    if ((try reference(refs, "adapters_base", &S.base)).len != n) return error.WrongReference;
    const memory = if (on_card) null else try System.take(64 << 20);
    defer if (memory) |m| System.give(m);
    if (on_card) try card.open();
    defer if (on_card) card.close();
    var d = if (on_card) try gen.device.Device.onCard(&pool, &card, 64 << 20) else gen.device.Device.onProcessor(&pool, memory.?);
    defer d.close();
    if (half) d.operand = .bf16;
    for ([_][]const u8{ "lora", "lora_rows", "lora_columns", "loha", "loha_rows", "loha_columns", "lokr", "lokr_rows", "lokr_columns", "lokr_whole", "lokr_whole_rows", "lokr_whole_columns", "peft" }) |stem| {
        const p = try parts.ofFile(opened.memory, stem, outputs, inputs);
        for ([_]f32{ 1, 0.7 }, [_]u32{ 10, 7 }) |strength, tenths| {
            // PEFT merges at full strength only.
            if (tenths != 10 and std.mem.eql(u8, stem, "peft")) continue;
            var name: gen.weights.Name = .{};
            const which = try name.of("adapters_{s}_{d}", .{ stem, tenths });
            const want = try reference(refs, which, b_buf[0..n]);
            @memcpy(a_buf[0..n], &S.base);
            p.into(&pool, strength, a_buf[0..n], inputs);
            compare(which, a_buf[0..n], want, 1e-5);
            const mark = d.used;
            defer d.used = mark;
            const at = try d.take(p.bytesOn(d.operand, outputs, inputs));
            const added = [_]gen.nn.Added{(try p.lay(&pool, d.operand, outputs, inputs, strength, parts.On{ .d = &d, .at = at })).moved(at)};
            const m: gen.nn.Matrix = .{ .from = .{ .bytes = std.mem.sliceAsBytes(&S.base), .kind = .f32, .values = n }, .outputs = outputs, .inputs = inputs, .added = &added };
            const w = try m.unpack(&d);
            const out = try d.take(n * 4);
            try d.run(.convert, n, .{ .p = .{ w, out, 0, 0, 0, 0 }, .n = .{ gen.nn.number(d.operand), gen.nn.number(.f32), 0, 0, 0, 0, 0, 0, 0, 0 } });
            try d.get(std.mem.sliceAsBytes(a_buf[0..n]), out);
            compare(which, a_buf[0..n], want, if (on_card or half) 1e-2 else 1e-5);
        }
    }
}

fn check(part: Part, on_card: bool, models: []const u8, refs: []const u8) !void {
    (if (part.ofSdxl()) sdxl.check(part, on_card, models, refs) else if (part == .walk) walk(refs) else if (part == .builds) builds(on_card, refs) else if (part == .adapters) adapters(on_card, refs) else if (part == .cutout or part == .mask) looking(part, models, refs) else checkPart(part, on_card, models, refs)) catch |err| {
        const file = if (part.ofSdxl()) gen.weights.file_name else switch (part) {
            .tokens, .text => "text_encoder.gguf",
            .decode, .encode => "vae.safetensors",
            .cutout, .mask => "model.safetensors",
            else => if (other_file.len != 0) other_file else "transformer.gguf",
        };
        std.debug.print("{t}: {t}", .{ part, err });
        if (err == error.WrongModel) std.debug.print(" in {s}/{s}: {s}", .{ models, file, gen.weights.misfit });
        if (err == error.Card or err == error.OutOfMemory) {
            var words: [1400]u8 = undefined;
            std.debug.print(": {s}", .{card.trouble(&words)});
        }
        std.debug.print("\n", .{});
        failed = true;
    };
}
fn checkPart(part: Part, on_card: bool, models: []const u8, refs: []const u8) !void {
    var opened: std.Io.File.MemoryMap = undefined;
    const file = try std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ models, switch (part) {
        .tokens, .text => "text_encoder.gguf",
        .decode, .encode => "vae.safetensors",
        else => if (other_file.len != 0) other_file else "transformer.gguf",
    } });
    opened = try gen.mapFile(io, file);
    defer opened.destroy(io);
    const memory = if (on_card) null else try System.take(1500 << 20);
    defer if (memory) |m| System.give(m);
    var d = if (on_card) blk: {
        try card.open();
        break :blk try gen.device.Device.onCard(&pool, &card, if (part == .blocks or part == .step or part == .speed) (6400 << 20) else (1500 << 20));
    } else gen.device.Device.onProcessor(&pool, memory.?);
    defer if (on_card) {
        d.close();
        card.close();
    };
    const loose = on_card or half;
    const from = std.Io.Clock.awake.now(io);
    defer std.debug.print("  {t}: {d} ms, {d} MB\n", .{ part, from.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds(), d.peak >> 20 });
    if (half) d.operand = .bf16;
    switch (part) {
        .tokens => {
            // For each prompt its length, its bytes, the count of tokens, the tokens.
            encoder = .{};
            try encoder.open(opened.memory);
            const path = try std.fmt.bufPrint(&path_buf, "{s}/tokens.bin", .{refs});
            var bytes: []const u8 = try std.Io.Dir.cwd().readFile(io, path, std.mem.sliceAsBytes(&a_buf));
            var ids: [512]u32 = undefined;
            var good: u32 = 0;
            var all: u32 = 0;
            while (bytes.len != 0) : (all += 1) {
                const len = std.mem.readInt(u32, bytes[0..4], .little);
                const prompt = bytes[4..][0..len];
                const count = std.mem.readInt(u32, bytes[4 + len ..][0..4], .little);
                const want = bytes[8 + len ..][0 .. count * 4];
                bytes = bytes[8 + len + count * 4 ..];
                const got = try encoder.tokens(prompt, &ids);
                if (std.mem.eql(u8, std.mem.sliceAsBytes(ids[0..got.count]), want)) good += 1 else {
                    failed = true;
                    std.debug.print("other tokens for: {s}\n", .{prompt[0..@min(prompt.len, 60)]});
                }
            }
            std.debug.print("tokens: {d} of {d} prompts the same\n", .{ good, all });
        },
        .text => {
            encoder = .{};
            try encoder.open(opened.memory);
            var ids: [512]u32 = undefined;
            const n = (try encoder.tokens("A red fox reading a newspaper under an old oak tree, watercolor, with the headline \"GOOD NEWS\"", &ids)).count;
            const want = try reference(refs, "text", &b_buf);
            const out = try d.take(n * gen.text.width * 4);
            try encoder.run(&d, ids[0..n], out);
            const got = a_buf[0 .. n * gen.text.width];
            try d.get(std.mem.sliceAsBytes(got), out);
            compare("text", got, want, if (loose) 0.05 else 2e-4);
        },
        .speed => {
            if (!on_card) return error.NeedsCard;
            transformer = .{};
            try transformer.open(opened.memory);
            try transformer.time(&pool, 0, &now);
            try transformer.place(&d);
            d.used = transformer.keep(&d, gen.transformer.blocks, 0);
            while (try transformer.load(&d, false)) {}
            std.debug.print("  loaded after {d} ms\n", .{from.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds()});
            const words = try d.take(32 * gen.transformer.width * 4);
            const base = d.used;
            const gauge = gen.device.Gauge.open() orelse return error.NoGauge;
            for ([_][2]usize{ .{ 64, 64 }, .{ 96, 64 } }) |size| {
                const shape: gen.transformer.Transformer.Shape = .{ .high = size[0], .wide = size[1], .words = 32 };
                const n = shape.tokens() * gen.transformer.patch;
                gen.schedule.noise(1, a_buf[0..n]);
                gen.schedule.noise(2, b_buf[0 .. 32 * gen.transformer.width]);
                try d.put(words, std.mem.sliceAsBytes(b_buf[0 .. 32 * gen.transformer.width]));
                d.used = base;
                const turned = try gen.transformer.Transformer.turns(&d, shape);
                var turn: Turn = .{ .d = &d, .gauge = &gauge, .shape = shape, .turned = turned, .words = words };
                if (size[0] != 64) {
                    for (0..2) |_| try turn.run(.ours);
                    continue;
                }
                turn.blas = gen.device.Blas.open(&card);
                if (turn.blas == null) std.debug.print("  no cuBLAS on this computer: ours alone\n", .{});
                defer if (turn.blas) |b| {
                    card.blas = b;
                    card.closeBlas();
                };
                std.debug.print("  to warm up, does not count:\n", .{});
                for (0..3) |i| try turn.run(@enumFromInt(i));
                std.debug.print("  measured:\n", .{});
                // In turns, so that the card's heat meets all of them alike.
                for (0..4) |round| for (0..3) |i| try turn.run(@enumFromInt((i + round) % 3));
                turn.kernels = true;
                for (0..2) |round| for (0..3) |i| try turn.run(@enumFromInt((i + 2 * round) % 3));
            }
        },
        .time, .blocks, .step, .control => {
            transformer = .{};
            try transformer.open(opened.memory);
            const shape: gen.transformer.Transformer.Shape = .{ .high = 16, .wide = 12, .words = (try reference(refs, "text", &b_buf)).len / gen.text.width };
            try transformer.time(&pool, 0, &now);
            if (part == .time) return;
            try transformer.place(&d);
            d.used = transformer.keep(&d, gen.transformer.blocks, 0);
            while (try transformer.load(&d, false)) {}
            const words = try d.take(gen.transformer.padded(shape.words) * gen.transformer.width * 4);
            const raw = try d.take(b_buf[0..shape.words * gen.text.width].len * 4);
            try d.put(raw, std.mem.sliceAsBytes(b_buf[0 .. shape.words * gen.text.width]));
            const turned = try gen.transformer.Transformer.turns(&d, shape);
            try transformer.prompt(&d, raw, shape, turned, words);
            const got_words = a_buf[0 .. gen.transformer.padded(shape.words) * gen.transformer.width];
            try d.get(std.mem.sliceAsBytes(got_words), words);
            compare("prompt refined", got_words, try reference(refs, "dit_context_refiner_1", &b_buf), if (loose) 0.03 else 2e-4);
            if (part == .blocks) return;
            const latent = try reference(refs, "latent", a_buf[0 .. 1 << 20]);
            const out = a_buf[1 << 20 ..][0..latent.len];
            if (part == .control) {
                const path = try std.fmt.bufPrint(&path_buf, "{s}/controlnet/union-lite.safetensors", .{models});
                var map = try gen.mapFile(io, path);
                defer map.destroy(io);
                try beside.open(map.memory);
                gen.transformer.Transformer.turnAll(&pool, &beside.blocks, &now.embedded, null, &beside_now);
                var guide: gen.control.Control.Run = .{ .control = &beside, .latents = try reference(refs, "control_latent", a_buf[2 << 20 ..][0..1 << 20]), .strength = 0.8, .now = &beside_now };
                try transformer.step(&d, latent, shape, &now, turned, words, &guide, out);
                const wanted = try reference(refs, "control_way", &b_buf);
                for (out) |*x| x.* = -x.*;
                return compare("first step with a control picture", out, wanted, if (loose) 0.05 else 1e-3);
            }
            d.peak = 0;
            try transformer.step(&d, latent, shape, &now, turned, words, null, out);
            const want = try reference(refs, "way_0", &b_buf);
            // The reference file holds the way as the scheduler takes it.
            for (out) |*x| x.* = -x.*;
            compare("first step", out, want, if (loose) 0.05 else 1e-3);
            if (loose) return;
            const sigmas = try reference(refs, "sigmas", b_buf[0..64]);
            const s4 = sigmas[4];
            const before = reference(refs, "after_3", a_buf[0 .. 1 << 20]) catch return;
            try transformer.time(&pool, 1 - s4, &now);
            try transformer.step(&d, before, shape, &now, turned, words, null, out);
            for (out) |*x| x.* = -x.*;
            compare("fifth step", out, try reference(refs, "way_4", &b_buf), 2e-3);
        },
        .decode => {
            vae = .{};
            try vae.open(opened.memory);
            const z = try reference(refs, "z", &a_buf);
            const want = try reference(refs, "pixels", &b_buf);
            const high: u64, const wide: u64 = if (z.len == 32 * 24 * 16) .{ 32, 24 } else .{ 20, 28 };
            const out = a_buf[1 << 20 ..][0..want.len];
            try vae.decode(&d, z, high, wide, out);
            compare("decode", out, want, if (loose) 2e-2 else 1e-4);
        },
        .encode => {
            vae = .{};
            try vae.open(opened.memory);
            const pixels = try reference(refs, "pixels", &a_buf);
            for (pixels) |*x| x.* = std.math.clamp(x.*, -1, 1);
            const want = try reference(refs, "encoded", &b_buf);
            const high: u64, const wide: u64 = if (want.len == 32 * 24 * 16) .{ 32, 24 } else .{ 20, 28 };
            const out = a_buf[8 << 20 ..][0..want.len];
            try vae.encode(&d, pixels, high, wide, out);
            compare("encode", out, want, if (loose) 2e-2 else 1e-4);
        },
        .walk, .all, .cutout, .mask, .sdxl_walk, .sdxl_text, .sdxl_unet, .sdxl_lora, .sdxl_vae, .sdxl_run, .sdxl_int8, .sdxl_edges, .builds, .adapters => unreachable,
    }
}
